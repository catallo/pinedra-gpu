#!/usr/bin/env python3
"""How much of a frame's alpha-tested drawing a driver could cut away before the core
draws it (doc/BUDGET.md, "Sprite trimming").

    sprite_trim.py DIR [--top N]

DIR holds a captured frame as the driver's PND_CAPTURE and pndreplay --capture write it
(ring.txt, mem.txt). The frame is drawn by the reference model (model/pinedra, SPEC §9) with
its own coverage, attributes, texture sampling, texture environments, fog and alpha test, but
without the tile buffers (only what the alpha test does matters here).

The idea measured: a texture with transparent margins (a sprite: an explosion, a flame, a
puff of steam) is drawn on a quad that covers the whole texture, and the alpha test throws
the margin's pixels away after the core has issued and textured them. The driver sees every
texture it uploads; it can find the rectangle of texels the alpha test can let through and cut
each triangle that uses the texture down to it (texture coordinates are affine on a triangle in
object space, so the cut is a clip by four planes before the transform). A pixel counts as
trimmable when the alpha test killed it, its texture's alpha alone fails the test there, and its
texture coordinates lie outside that rectangle, widened by one texel of every level its sample
reads (bilinear filtering reaches one texel further). Triangles whose texture coordinates
span more than one period of a repeating texture are left alone.

--blend (2026-11-23, Cave Story through SDL2's renderer, which blends instead of testing alpha):
records blended with SRC_ALPHA, ONE_MINUS_SRC_ALPHA (ADD) count too, a pixel of theirs whose
alpha comes out 0 as "killed" (it leaves the framebuffer as it was), its texture's visible
texels being those of alpha above 0.
"""
import argparse
import os
import struct
import sys
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "model"))
from pinedra import gpu as G                                     # noqa: E402
from pinedra import f32 as F                                     # noqa: E402
from pinedra.memory import Memory                                # noqa: E402
from pinedra.raster import coverage, quads_in_tile, sample_offsets  # noqa: E402
from pinedra.interp import pixel_attributes                      # noqa: E402
from pinedra.texture import (texel_coords, lod_lambda, sample as tex_sample, select_levels,  # noqa: E402
                             level_dims, fetch)
from pinedra.state import WRAP_CLAMP                             # noqa: E402
from pinedra.texenv import texenv_stage, apply_fog, alpha_test, compare  # noqa: E402
from pinedra.setup import setup_triangle                         # noqa: E402
from pinedra.commands import DRAW_TEX0, DRAW_TEX1, DRAW_FLAT     # noqa: E402


class OffMemory(Memory):
    """The captured window of memory, addressed as the core addresses it."""

    def __init__(self, lo, size):
        super().__init__(size)
        self.lo = lo

    def ok(self, a, n):
        return 0 <= a - self.lo and a - self.lo + n <= self.size

    def read32(self, a):
        return super().read32(a - self.lo) if self.ok(a, 4) else 0

    def write32(self, a, v):
        if self.ok(a, 4):
            super().write32(a - self.lo, v)

    def read16(self, a):
        return super().read16(a - self.lo) if self.ok(a, 2) else 0

    def read8(self, a):
        return super().read8(a - self.lo) if self.ok(a, 1) else 0

    def read(self, a, n):
        return super().read(a - self.lo, n) if self.ok(a, n) else bytes(n)

    def write(self, a, blob):
        if self.ok(a, len(blob)):
            super().write(a - self.lo, blob)


def decode_vertex(mem, addr, fmt):
    b = mem.read(addr, 36)
    x, y, zf, rhw_bits, col = struct.unpack_from("<iiIII", b, 0)
    rhw = F.f32(struct.unpack("<f", struct.pack("<I", rhw_bits))[0])
    s0, t0 = struct.unpack_from("<ff", b, 20)
    s1, t1 = struct.unpack_from("<ff", b, 28) if fmt == 1 else (0.0, 0.0)
    return {"x": x, "y": y, "z": zf & 0xFFFFFF, "fog": zf >> 24, "rhw": rhw,
            "r": col & 0xFF, "g": (col >> 8) & 0xFF, "b": (col >> 16) & 0xFF, "a": col >> 24,
            "s": (F.f32(s0), F.f32(s1)), "t": (F.f32(t0), F.f32(t1))}


G.decode_vertex = decode_vertex


def load(d):
    words = [int(l, 16) for l in open(os.path.join(d, "ring.txt")) if l.strip()]
    pairs = []
    for l in open(os.path.join(d, "mem.txt")):
        a, v = l.split()
        pairs.append((int(a, 16) * 8, int(v, 16)))
    lo = min(a for a, _ in pairs) & ~0xFFFFF
    hi = max(a for a, _ in pairs) + 8
    mem = OffMemory(lo, hi - lo)
    for a, v in pairs:
        struct.pack_into("<Q", mem.data, a - lo, v)
    return words, mem


class Trim(G.Gpu):
    def __init__(self, mem, blend_mode=False):
        super().__init__(mem)
        self.blend_mode = blend_mode
        self.ndraw = 0
        self.draw_info = {}
        self.vis_cache = {}
        self.tot = defaultdict(int)
        self.per_draw = defaultdict(lambda: defaultdict(int))
        self.recinfo = {}                   # id(record) -> (draw, period of its stage-0 texture)

    def draw(self, fmt, flags, vbase, count, ibase):
        state = self.snapshot()
        stride = 40 if fmt == 1 else 32
        tex_enabled = (bool(flags & DRAW_TEX0), bool(flags & DRAW_TEX1))
        nd = self.ndraw
        self.ndraw += 1
        self.draw_info[nd] = (state, flags, count // 3)
        for t in range(count // 3):
            verts = []
            for j in range(3):
                idx = 3 * t + j
                if ibase:
                    idx = self.mem.read16(ibase + 2 * idx)
                verts.append(decode_vertex(self.mem, vbase + idx * stride, fmt))
            if flags & DRAW_FLAT:
                for j in range(2):
                    for key in ("r", "g", "b", "a", "fog"):
                        verts[j][key] = verts[2][key]
            self.stats["triangles"] += 1
            rec = setup_triangle(verts, state, self.fb.width, self.fb.height, flags, tex_enabled)
            if rec is None:
                continue
            # one period of the stage-0 texture: the period the triangle's coordinates lie in
            period = None
            if 0 in rec.tex:
                desc = state.tex[0]
                ss = [v["s"][0] for v in verts]
                ts = [v["t"][0] for v in verts]
                ks, kt = int(min(ss) // 1), int(min(ts) // 1)
                if (max(ss) <= ks + 1 and max(ts) <= kt + 1) or (desc.wrap_s == WRAP_CLAMP and desc.wrap_t == WRAP_CLAMP):
                    period = (ks, kt)
            self.recinfo[id(rec)] = (nd, period)
            for tile in G.tiles_of_bbox(rec.bbox):
                self.bins.setdefault(tile, []).append(rec)

    def render_bins(self, bins, discard=False):
        for (tx, ty) in sorted(bins):
            records = bins[(tx, ty)]
            msaa = bool(self.fb_multisample(records))
            offsets = sample_offsets(msaa)
            for rec in records:
                if not isinstance(rec, G.ClearRecord) and (rec.state.alpha_test()[0] or self.alpha_blend(rec.state)):
                    self.trim_record(rec, tx, ty, offsets)

    def alpha_blend(self, state):
        """--blend: blended so that a source alpha of 0 changes nothing (no alpha test)"""
        if not self.blend_mode:
            return False
        on, src, dst, eq = state.blend()
        return bool(on) and src == 6 and dst == 7 and eq == 0

    def visible(self, desc, func, ref, level):
        """The level's texels whose alpha passes the test: their bounding box in level-0 texels,
        widened by one texel of the level (bilinear filtering); None if there is none."""
        key = (desc.base, desc.fmt, desc.log2w, desc.log2h, desc.palette, func, ref, level)
        if key not in self.vis_cache:
            w, h = level_dims(desc, level)
            box = None
            for j in range(h):
                for i in range(w):
                    if compare(func, fetch(self.mem, desc, level, i, j)[3], ref):
                        if box is None:
                            box = [i, j, i, j]
                        else:
                            box = [min(box[0], i), min(box[1], j), max(box[2], i), max(box[3], j)]
            if box is not None:
                k = 1 << level
                box = ((box[0] - 1) * k, (box[1] - 1) * k, (box[2] + 2) * k, (box[3] + 2) * k)
            self.vis_cache[key] = box
        return self.vis_cache[key]

    GRIDS = (8, 16)

    def cells(self, desc, func, ref, level, g):
        """The g x g cells of the level-0 texture that a sample of the level can see: every cell
        that the widened footprint of a texel passing the test touches (a repeating texture's
        footprints wrap around)."""
        key = (desc.base, desc.fmt, desc.log2w, desc.log2h, desc.palette, desc.wrap_s, desc.wrap_t, func, ref, level, g)
        if key not in self.vis_cache:
            w, h = level_dims(desc, level)
            W, H = 1 << desc.log2w, 1 << desc.log2h
            cw, ch = max(W // g, 1), max(H // g, 1)
            gx, gy = W // cw, H // ch
            k = 1 << level
            vis = set()
            for j in range(h):
                for i in range(w):
                    if not compare(func, fetch(self.mem, desc, level, i, j)[3], ref):
                        continue
                    for x in range((i - 1) * k, (i + 2) * k, cw):
                        for y in range((j - 1) * k, (j + 2) * k, ch):
                            cx = (x % W) // cw if desc.wrap_s != WRAP_CLAMP else min(max(x, 0), W - 1) // cw
                            cy = (y % H) // ch if desc.wrap_t != WRAP_CLAMP else min(max(y, 0), H - 1) // ch
                            vis.add((cx, cy))
                    # the far ends of the footprint (the steps above may stop short of them)
                    for x in ((i + 2) * k - 1,):
                        for y in ((j - 1) * k, (j + 2) * k - 1):
                            cx = (x % W) // cw if desc.wrap_s != WRAP_CLAMP else min(max(x, 0), W - 1) // cw
                            cy = (y % H) // ch if desc.wrap_t != WRAP_CLAMP else min(max(y, 0), H - 1) // ch
                            vis.add((cx, cy))
            self.vis_cache[key] = (vis, cw, ch)
        return self.vis_cache[key]

    def trim_record(self, rec, tx, ty, offsets):
        state = rec.state
        mem = self.mem
        aon, afunc, aref = state.alpha_test()
        blended = not aon                    # (render_bins: then alpha_blend holds)
        if blended:
            afunc, aref = 4, 0               # GREATER 0: the texels that show
        draw_id, period = self.recinfo[id(rec)]
        pd = self.per_draw[draw_id]
        stages = len(rec.tex) or 1
        for qx, qy in quads_in_tile(rec, tx, ty):
            pix = ((qx, qy), (qx + 1, qy), (qx, qy + 1), (qx + 1, qy + 1))
            covs = [coverage(rec, px, py, offsets) for px, py in pix]
            if not any(covs):
                continue
            attrs = [pixel_attributes(rec, px, py) for px, py in pix]
            texel = [[None, None] for _ in range(4)]
            uvs = lam0 = None
            for stage in (0, 1):
                if stage not in rec.tex:
                    continue
                desc = state.tex[stage]
                uv = [texel_coords(desc, *attrs[i][2][stage]) for i in range(4)]
                lam = lod_lambda(desc, uv)
                if stage == 0:
                    uvs, lam0 = uv, lam
                for i in range(4):
                    texel[i][stage] = tex_sample(mem, desc, uv[i][0], uv[i][1], lam)
            ncov = nkill = ntrim = 0
            ngrid = {g: 0 for g in self.GRIDS}
            for i in range(4):
                if not covs[i]:
                    continue
                ncov += 1
                color, fog, _ = attrs[i]
                cp = color
                for stage in (0, 1):
                    if stage in rec.tex:
                        cp = texenv_stage(state, stage, state.tex[stage], cp, texel[i][stage], color)
                cp = apply_fog(state, cp, fog)
                if (cp[3] != 0) if blended else alpha_test(state, cp[3]):
                    continue
                nkill += 1
                if uvs is None or period is None or compare(afunc, texel[i][0][3], aref):
                    continue
                desc = state.tex[0]
                l0, l1, _, _ = select_levels(desc, lam0)
                pu = (uvs[i][0] >> 16) - (period[0] << desc.log2w)
                pv = (uvs[i][1] >> 16) - (period[1] << desc.log2h)
                inside = False
                for lv in {l0, l1}:
                    box = self.visible(desc, afunc, aref, lv)
                    if box is not None and box[0] <= pu < box[2] and box[1] <= pv < box[3]:
                        inside = True
                if not inside:
                    ntrim += 1
                W, H = 1 << desc.log2w, 1 << desc.log2h
                cu, cv = min(max(pu, 0), W - 1), min(max(pv, 0), H - 1)
                for g in self.GRIDS:
                    seen = False
                    for lv in {l0, l1}:
                        vis, cw, ch = self.cells(desc, afunc, aref, lv, g)
                        if (cu // cw, cv // ch) in vis:
                            seen = True
                    if not seen:
                        ngrid[g] += 1
            self.tot["quads"] += 1
            self.tot["pixels"] += ncov
            self.tot["killed"] += nkill
            self.tot["trimmable"] += ntrim
            self.tot["rows"] += 2 * stages
            pd["quads"] += 1
            pd["pixels"] += ncov
            pd["killed"] += nkill
            pd["trimmable"] += ntrim
            if ntrim == ncov:
                self.tot["trimmable quads"] += 1
                self.tot["trimmable rows"] += 2 * stages
                pd["trimmable quads"] += 1
            for g in self.GRIDS:
                self.tot["grid%d" % g] += ngrid[g]
                pd["grid%d" % g] += ngrid[g]
                if ngrid[g] == ncov:
                    self.tot["grid%d quads" % g] += 1
                    self.tot["grid%d rows" % g] += 2 * stages
            if nkill == ncov:
                self.tot["killed quads"] += 1
                self.tot["killed rows"] += 2 * stages


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dir")
    ap.add_argument("--top", type=int, default=12)
    ap.add_argument("--blend", action="store_true", help="also records blended SRC_ALPHA, ONE_MINUS_SRC_ALPHA")
    a = ap.parse_args()
    words, mem = load(a.dir)
    g = Trim(mem, a.blend)
    g.execute(words)
    t = g.tot
    print("==", a.dir, "(alpha-tested%s records only)" % (" and alpha-blended" if a.blend else ""))
    print("quads %d (rows %d), covered pixels %d" % (t["quads"], t["rows"], t["pixels"]))
    print("killed by the alpha test: pixels %d (%.1f %%), quads all killed %d, their rows %d" % (
        t["killed"], 100 * t["killed"] / max(t["pixels"], 1), t["killed quads"], t["killed rows"]))
    print("trimmable: pixels %d (%.1f %% of the killed), quads all trimmable %d, their rows %d" % (
        t["trimmable"], 100 * t["trimmable"] / max(t["killed"], 1), t["trimmable quads"], t["trimmable rows"]))
    for n in Trim.GRIDS:
        print("trimmable by a %dx%d grid of cells: pixels %d (%.1f %% of the killed), quads all trimmable %d, their rows %d" % (
            n, n, t["grid%d" % n], 100 * t["grid%d" % n] / max(t["killed"], 1), t["grid%d quads" % n], t["grid%d rows" % n]))
    print("draws with the most trimmable pixels:")
    for nd, pd in sorted(g.per_draw.items(), key=lambda kv: -kv[1]["trimmable"])[:a.top]:
        state, flags, ntri = g.draw_info[nd]
        desc = state.tex[0] if flags & DRAW_TEX0 else None
        tx = "%dx%d fmt %d" % (1 << desc.log2w, 1 << desc.log2h, desc.fmt) if desc else "untextured"
        print("  draw %4d: %4d triangles, texture %-14s alpha %s blend %s: pixels %7d, killed %7d, trimmable %7d (grid 8: %7d, 16: %7d), quads %6d (%d all trimmable)" % (
            nd, ntri, tx, state.alpha_test(), state.blend()[:3], pd["pixels"], pd["killed"], pd["trimmable"],
            pd["grid8"], pd["grid16"], pd["quads"], pd["trimmable quads"]))


if __name__ == "__main__":
    main()
