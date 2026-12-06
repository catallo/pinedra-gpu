#!/usr/bin/env python3
"""How much of a frame's shading a depth pass per tile would save (doc/BUDGET.md, "Hidden pixels").

    hidden_pixels.py DUMP [DUMP...]

DUMP is what sim/core_ring/tb_core_ring.sv writes with +fragdump=FILE for the first frame of a
run: the state slots (S), the tile buffers' generations and start values (T), the lanes' direct
and pixel writes of their banks (D, W), every quad row the stepper issues (R) and the walker's
records (Q).

A depth pass would draw each tile's depth first, then shade only what is in front. The question
here is how many of the quads the core shades today lie behind the tile's final depth, so that
such a pass would let the walker reject them (one clock, as its depth test does now) instead of
issuing their rows. Two final depths:

  occluders   the depth the tile ends with if only the records a depth pass can draw ahead are
              drawn: depth test LESS or LEQUAL with depth writes, no stencil test, no alpha test,
              no blending, no logic op, every color channel written. What a depth pass could know.
  all         the depth the tile ends with (the lanes' last writes): an upper bound.

A pixel of a record whose depth test is LESS, LEQUAL, EQUAL or NEVER is hidden when every
sample it covers fails that test against the final depth; a quad is hidden when every pixel it
covers is. Tiles in which a record can raise the depth (a test GREATER, NOTEQUAL, GEQUAL or
ALWAYS with depth writes) or a clear writes the buffers after the first quad are left out. The
rule ignores one case: a hidden pixel under a blended, depth-writing record drawn after it and
before the occluder (the blend would have shown it); counted as hidden anyway.
"""
import sys
from collections import defaultdict

NEVER, LESS, EQUAL, LEQUAL, GREATER, NOTEQUAL, GEQUAL, ALWAYS = range(8)


def passes(f, z, d):
    lt, eq = z < d, z == d
    return (False, lt, eq, lt or eq, not (lt or eq), not eq, not lt, True)[f]


class Slot:
    def __init__(self, depth, sten, alpha, blend, logic, cmask):
        self.zt = depth & 1
        self.zf = (depth >> 1) & 7
        self.zw = (depth >> 4) & 1
        self.sten = sten & 1
        self.alpha = alpha & 1
        # blending ONE, ZERO, ADD replaces the color as no blending does (Descent's engines draw
        # their opaque walls so)
        bs, bd, be = (blend >> 1) & 15, (blend >> 5) & 15, (blend >> 9) & 3
        self.blend = (blend & 1) and not (bs == 1 and bd == 0 and be == 0)
        self.bf = "%d/%d" % (bs, bd)
        self.logic = logic & 1
        self.cmask = cmask
        self.occluder = (self.zt and self.zw and self.zf in (LESS, LEQUAL) and not self.sten and not self.alpha
                         and not self.blend and not self.logic and self.cmask == 0xF)
        self.raises = self.zt and self.zw and self.zf in (GREATER, NOTEQUAL, GEQUAL, ALWAYS)
        self.removable = self.zt and self.zf in (NEVER, LESS, EQUAL, LEQUAL)
        if self.occluder:
            self.kind = "occluder"
        elif self.alpha:
            self.kind = "alpha tested"
        elif self.blend:
            self.kind = "blended " + self.bf + (" zw" if self.zw else "")
        elif not self.zt:
            self.kind = "no depth test"
        elif not self.zw:
            self.kind = "no depth write"
        elif self.sten:
            self.kind = "stencil"
        elif self.cmask != 0xF:
            self.kind = "color mask"
        else:
            self.kind = "depth func %d" % self.zf


class Quad:
    __slots__ = ("slot", "qx", "qy", "rows", "pix", "row1")

    def __init__(self, slot, qx, qy):
        self.slot, self.qx, self.qy, self.rows, self.pix, self.row1 = slot, qx, qy, 0, [], False


class Tile:
    def __init__(self, gen, start):
        self.gen = gen
        self.start = start & 0xFFFFFF
        self.init = {}                      # pixel -> [4 depths] from direct writes before the first quad
        self.zp = {}                        # occluder-only running depth, pixel -> [4]
        self.zt = {}                        # the lanes' last write, pixel -> [4]
        self.quads = []
        self.cur = None
        self.bad = None

    def depth0(self, p):
        return self.init.get(p) or [self.start] * 4


def zs4(h):
    v = int(h, 16)
    return [(v >> (32 * k)) & 0xFFFFFF for k in range(4)]


def z4(h):
    v = int(h, 16)
    return [(v >> (24 * k)) & 0xFFFFFF for k in range(4)]


def run(path):
    slots = [Slot(0, 0, 0, 0, 0, 0xF)] * 4
    tiles = [None, None]
    tot = defaultdict(int)
    by_kind = defaultdict(lambda: defaultdict(int))
    msaa_seen = [False]

    def finish(t):
        if t is None or not t.quads:
            return
        tot["tiles"] += 1
        if t.bad:
            tot["tiles left out: " + t.bad] += 1
        for q in t.quads:
            s = q.slot
            k = by_kind[s.kind]
            k["quads"] += 1
            k["rows"] += q.rows
            k["pixels"] += len(q.pix)
            tot["quads"] += 1
            tot["rows"] += q.rows
            tot["pixels"] += len(q.pix)
            if t.bad or not s.removable or not q.pix:
                continue
            for name, fin in (("occ", t.zp), ("all", t.zt)):
                hidden_px = 0
                for p, cov, z in q.pix:
                    d = fin.get(p) or t.depth0(p)
                    if all(not passes(s.zf, z[k2], d[k2]) for k2 in range(4) if cov >> k2 & 1):
                        hidden_px += 1
                k[name + " pixels"] += hidden_px
                tot[name + " pixels"] += hidden_px
                if hidden_px == len(q.pix):
                    k[name + " quads"] += 1
                    k[name + " rows"] += q.rows
                    tot[name + " quads"] += 1
                    tot[name + " rows"] += q.rows

    for line in open(path):
        f = line.split()
        c = f[0]
        if c == "R":
            sl, row, stg, lst, v0, v1 = (int(x) for x in f[1:7])
            x, y = int(f[7], 16), int(f[8], 16)
            cov = (int(f[9], 16), int(f[10], 16))
            zz = (z4(f[11]), z4(f[12]))
            b = sl >> 2
            t = tiles[b]
            if t is None:
                continue
            s = slots[sl & 3]
            qx, qy = x & ~1, y & ~1
            q = t.cur
            if q is None or q.slot is not s or q.qx != qx or q.qy != qy or (row == 0 and q.row1):
                q = Quad(s, qx, qy)
                t.quads.append(q)
                t.cur = q
            q.rows += 1
            if row == 1:
                q.row1 = True
            if s.raises and not t.bad:
                t.bad = "a depth function that raises the depth"
            if not lst:
                continue
            for l, v in enumerate((v0, v1)):
                if not v or not cov[l]:
                    continue
                if cov[l] & 0xE:
                    msaa_seen[0] = True
                p = ((y & 31) << 5) | ((x + l) & 31)
                q.pix.append((p, cov[l], zz[l]))
                if s.occluder:
                    d = t.zp.get(p)
                    if d is None:
                        d = list(t.depth0(p))
                        t.zp[p] = d
                    for k2 in range(4):
                        if cov[l] >> k2 & 1 and passes(s.zf, zz[l][k2], d[k2]):
                            d[k2] = zz[l][k2]
        elif c == "W" or c == "D":
            l, addr, gen = int(f[1]), int(f[2], 16), int(f[3])
            b = addr >> 9
            t = tiles[b]
            if t is None or gen != t.gen:
                continue
            p = (((addr >> 4) & 31) << 5) | ((((addr & 15) << 1) | l) & 31)
            zs = zs4(f[4])
            if c == "W":
                t.zt[p] = zs
            elif t.quads:
                if not t.bad:
                    t.bad = "a clear inside the tile"
                t.zt[p] = zs
            else:
                t.init[p] = zs
                t.zt[p] = zs
        elif c == "T":
            b, gen, sv = int(f[1]), int(f[2]), int(f[3], 16)
            t = tiles[b]
            if t is not None and t.gen == gen:
                if not t.quads:
                    t.start = sv & 0xFFFFFF          # a clear folded into the start value
                elif not t.bad:
                    t.bad = "a clear inside the tile"
                continue
            finish(t)
            tiles[b] = Tile(gen, sv)
        elif c == "S":
            slots = list(slots)
            slots[int(f[1])] = Slot(*(int(x, 16) for x in f[2:8]))
        elif c == "Q":
            sl, nc, nz, ne = (int(x) for x in f[1:5])
            s = slots[sl & 3]
            k = by_kind[s.kind]
            k["records"] += 1
            k["walker covered"] += nc
            k["walker hidden"] += nz
            k["walker outside"] += ne
    for t in tiles:
        finish(t)
    return tot, by_kind, msaa_seen[0]


def main():
    for path in sys.argv[1:]:
        tot, by_kind, ms = run(path)
        print("==", path, "(4 samples a pixel)" if ms else "(one sample a pixel)")
        print("tiles %d" % tot["tiles"] + "".join("; %s %d" % (k[len("tiles left out: "):], v)
                                                for k, v in sorted(tot.items()) if k.startswith("tiles left out: ")))
        print("shaded: %d quads, %d rows issued, %d pixels" % (tot["quads"], tot["rows"], tot["pixels"]))
        for name, lab in (("occ", "behind the occluders' final depth"), ("all", "behind the final depth")):
            print("  %-36s quads %7d (%4.1f %%)  rows %8d (%4.1f %%)  pixels %8d (%4.1f %%)" % (
                lab, tot[name + " quads"], 100 * tot[name + " quads"] / max(tot["quads"], 1),
                tot[name + " rows"], 100 * tot[name + " rows"] / max(tot["rows"], 1),
                tot[name + " pixels"], 100 * tot[name + " pixels"] / max(tot["pixels"], 1)))
        print("  by the records' state:")
        print("    %-14s %8s %8s %9s | %9s %9s %9s | %8s %9s %9s %9s" % (
            "", "records", "quads", "rows", "occ quads", "occ rows", "all rows",
            "walker:", "covered", "hidden", "outside"))
        for kind, k in sorted(by_kind.items(), key=lambda kv: -kv[1]["rows"]):
            print("    %-14s %8d %8d %9d | %9d %9d %9d | %8s %9d %9d %9d" % (
                kind, k["records"], k["quads"], k["rows"], k["occ quads"], k["occ rows"], k["all rows"], "",
                k["walker covered"], k["walker hidden"], k["walker outside"]))


if __name__ == "__main__":
    main()
