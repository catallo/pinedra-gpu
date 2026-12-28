"""GPU top level: command processor, binning, tile rendering (SPEC §4.3, 9.1 to 9.13; ES2 §3.3, 4, 7)."""

import struct
from dataclasses import replace

from . import conv, core, f24
from .commands import (
    OP_NOP,
    OP_SET_REG,
    OP_DRAW,
    OP_CLEAR,
    OP_FRAME_END,
    OP_FENCE,
    OP_BIND_TEXTURE,
    OP_SET_FB,
    OP_SET_DEPTH,
    OP_SET_CLEAR_MAP,
    OP_VERTS,
    FORGET,
    SIGS,
    tile_signature,
    PACKET_WORDS,
    VARYINGS,
    DISCARD,
    OFFSCREEN,
    KEEP_DEPTH,
    LOAD_DEPTH,
)
from .state import COLOR_MASK, RESET_VALUES, NUM_REGS, VARYING_SIZE, WINDOW, StateSnapshot, TextureDescriptor, FramebufferConfig
from .setup import setup_triangle
from .raster import coverage, quads_in_tile, tiles_of_bbox, TILE
from .interp import varyings, depth
from .texture import sample_quad
from .tilebuf import Tile, write_pixel, clear_tile
from .. import f32 as F

PROG_BANK, UNI_BANK = 256, 64  # four banks of each; a longer program takes two or all four (ES2 §3.3)


class ClearRecord:
    __slots__ = ("mask", "state")

    def __init__(self, mask, state):
        self.mask, self.state = mask, state


def vertex_bytes(sizes):
    return 16 + (4 * sum(sizes) + 7 & ~7)


def decode_vertex(mem, addr, n):
    x, y, z, rhw = struct.unpack_from("<iiIf", mem.data, addr)
    return {
        "x": x,
        "y": y,
        "z": z & 0xFFFFFF,
        "rhw": F.f32(rhw),
        "var": [F.f32(v) for v in struct.unpack_from("<%df" % n, mem.data, addr + 16)],
    }


class Banks:
    """The shader core's program or uniform memory: four banks, the one unused for longest goes first."""

    def __init__(self, size):
        self.size, self.lru, self.loads, self.items = size, [], 0, 0

    def use(self, addr, n):
        need = 1 if n <= self.size else 2 if n <= 2 * self.size else 4
        assert n <= 4 * self.size
        key = addr, n
        if n == 0:
            return
        for e in self.lru:
            if e[0] == key:
                self.lru.remove(e)
                self.lru.append(e)
                return
        while sum(e[1] for e in self.lru) + need > 4:
            self.lru.pop(0)
        self.lru.append((key, need))
        self.loads += 1
        self.items += n


class Gpu:
    def __init__(self, mem):
        self.mem = mem
        self.regs = [RESET_VALUES.get(i, 0) for i in range(NUM_REGS)]
        self.tex = [None] * 8
        self.fb = FramebufferConfig()
        self.bins = {}  # (tx, ty) -> list of records
        self.cmap = 0, 0  # the clear map (ES2 §7): word 1 (address, FORGET), colour; none at 0
        self.banks = Banks(PROG_BANK), Banks(UNI_BANK)
        self.stats = dict(triangles=0, culled=0, quads=0, pixels=0, frames=0, instructions=0, killed=0, kept=0, same=0, vertices=0)

    # --- command processor (§9.1) ---------------------------------------
    def execute(self, words):
        i = 0
        n = len(words)
        while i < n:
            h = words[i]
            op = h >> 24
            a = (h >> 16) & 0xFF
            b = h & 0xFFFF
            length = PACKET_WORDS[op]
            assert i + length <= n, "truncated packet"
            pkt = words[i : i + length]
            if op == OP_NOP:
                pass
            elif op == OP_SET_REG:
                assert b < 0x20 or 0x40 <= b < NUM_REGS
                self.regs[b] = pkt[1] & 0xFFFFFFFF
            elif op == OP_DRAW:
                assert VARYINGS <= a <= VARYINGS + 8
                self.draw(a - VARYINGS, vbase=pkt[1], count=pkt[2], ibase=pkt[3])
            elif op == OP_CLEAR:
                self.bin_clear(a)
            elif op == OP_FRAME_END:
                self.frame_end(a)
            elif op == OP_FENCE:
                self.mem.write32(pkt[1], pkt[2])
            elif op == OP_BIND_TEXTURE:
                self.tex[a] = TextureDescriptor.from_words(pkt[1:9])
            elif op == OP_SET_FB:
                self.fb = FramebufferConfig(
                    base=pkt[1],
                    width=pkt[2] & 0xFFFF,
                    height=pkt[2] >> 16,
                    stride=pkt[3],
                    depth_base=self.fb.depth_base,
                )
                self.cmap = 0, 0
                assert (self.fb.width + 31 >> 5) * (self.fb.height + 31 >> 5) <= 2048 and max(
                    self.fb.width, self.fb.height
                ) <= 2048, "ES2 §7"
            elif op == OP_SET_DEPTH:
                self.fb = replace(self.fb, depth_base=pkt[1])
            elif op == OP_SET_CLEAR_MAP:
                self.cmap = pkt[1], pkt[2]
            elif op == OP_VERTS:
                self.verts([((a << 8 | b >> 8) >> 2 * k & 3) + 1 for k in range((b >> 4 & 7) + 1)], b & 15, *pkt[1:])
            else:
                raise ValueError("bad opcode")
            i += length

    def snapshot(self):
        return StateSnapshot(self.regs, self.tex, self.fb)

    # --- draw (SPEC §9.2, 9.3, 9.4; ES2 §4) -----------------------------------
    def draw(self, nvar, vbase, count, ibase):
        state = self.snapshot()
        sizes = [(state.r(VARYING_SIZE) >> 2 * k & 3) + 1 for k in range(nvar)]
        stride = vertex_bytes(sizes)
        for t in range(count // 3):
            idx = [self.mem.read16(ibase + 2 * k) if ibase else k for k in range(3 * t, 3 * t + 3)]
            self.stats["triangles"] += 1
            rec = setup_triangle(
                [decode_vertex(self.mem, vbase + k * stride, sum(sizes)) for k in idx],
                state,
                self.fb.width,
                self.fb.height,
                sizes,
            )
            if rec is None:
                self.stats["culled"] += 1
                continue
            for tile in tiles_of_bbox(rec.bbox):
                self.bins.setdefault(tile, []).append(rec)

    def verts(self, inputs, varyings, prog, size, uniforms, source, target, count):
        """Vertices through a program, written as DRAW reads them (ES2 §4.1)"""
        assert varyings <= 8
        sizes = [(self.regs[VARYING_SIZE] >> 2 * k & 3) + 1 for k in range(varyings)]
        word = self.mem.read32
        ins = [core.decode(sum(word(prog + 16 * k + 4 * j) << 32 * j for j in range(4))) for k in range((size & 1023) + 1)]
        uni = [[word(uniforms + 16 * k + 4 * c) & 0xFFFFFF for c in range(4)] for k in range(size >> 10 & 127)]
        uni += [[0] * 4] * (256 - len(uni))
        step, stride = 8 * sum(n + 1 >> 1 for n in inputs), vertex_bytes(sizes)
        for first in range(0, count, 4):
            regs = [[[0] * 4 for _ in range(16)] for _ in range(4)]
            for p in range(min(4, count - first)):
                at = source + (first + p) * step
                for r, n in enumerate(inputs):
                    regs[p][r] = [word(at + 4 * c) & 0xFFFFFF for c in range(n)] + [0, 0, 0, f24.ONE][n:]
                    at += 8 * (n + 1 >> 1)
            out = [[[0] * 4 for _ in range(16)] for _ in range(4)]
            self.stats["instructions"] += core.quad(ins, 0, uni, 0, regs, [True] * 4, None, out=out)[2]
            for p in range(min(4, count - first)):
                (x, y, z, w), at = out[p][0], target + (first + p) * stride
                fields = [conv.f24_to_fixed(v, 8, 0x1FFFFF) for v in (x, y)]
                fields += [max(0, conv.f24_to_fixed(z, 0, 0xFFFFFF)), conv.f24_to_f32(w)]
                fields += [conv.f24_to_f32(v) for k, n in enumerate(sizes) for v in out[p][1 + k][:n]]
                for k, v in enumerate(fields + [0] * (len(fields) & 1)):
                    self.mem.write32(at + 4 * k, v & 0xFFFFFFFF)
                self.stats["vertices"] += 1

    def bin_clear(self, mask):
        state = self.snapshot()
        sx0, sy0, sx1, sy1 = state.scissor
        x0, y0 = max(sx0, 0), max(sy0, 0)
        x1, y1 = min(sx1, self.fb.width), min(sy1, self.fb.height)
        if x1 <= x0 or y1 <= y0:
            return
        rec = ClearRecord(mask, state)
        for tile in tiles_of_bbox((x0, y0, x1, y1)):
            self.bins.setdefault(tile, []).append(rec)

    # --- frame end (SPEC §9.5 to 9.12; ES2 §7) --------------------------------
    def frame_end(self, flags):
        self.stats["frames"] += 1
        self.offscreen = bool(flags & OFFSCREEN)  # no effect here: the model has no screen
        self.programs = {}  # read at the end of the frame, as textures are
        word, color = self.cmap
        addr, forget = word & ~7, word & FORGET
        self.cmap = word & ~FORGET, color
        nx = self.fb.width + TILE - 1 >> 5
        bits = 0 if not addr or forget else sum(self.mem.read32(addr + 4 * k) << 32 * k for k in range(64))
        ny = self.fb.height + TILE - 1 >> 5
        nsig = min(nx * ny, 2048) + 1 >> 1 << 1  # signatures loaded and written back: whole words
        sigs = addr and word & SIGS
        sig = [0 if forget else self.mem.read32(addr + 256 + 4 * k) for k in range(nsig)] if sigs else []
        for tx, ty in sorted(self.bins):
            tile = Tile()
            t = ty * nx + tx
            kept = addr and bits >> t & 1  # memory holds the map's colour: a load is a fill with it
            plain = self.plain(self.bins[tx, ty], tx, ty, flags, kept)
            if kept and not flags & DISCARD:
                tile.color = [(color >> 16 & 255, color >> 8 & 255, color & 255, color >> 24)] * (TILE * TILE)
            elif not flags & DISCARD:
                self.move_tile(tile, tx, ty, color="load")
            if flags & LOAD_DEPTH:
                self.move_tile(tile, tx, ty, depth="load")
            for rec in self.bins[tx, ty]:
                if isinstance(rec, ClearRecord):
                    clear_tile(tile, rec.state, tx, ty, rec.mask)
                else:
                    self.render_record(tile, rec, tx, ty)
            if addr:
                r, g, b, a = tile.color[0]
                plain = plain and (a << 24 | r << 16 | g << 8 | b) == color
                was, bits = bits >> t & 1, bits & ~(1 << t) | plain << t
                if plain and was and not flags & KEEP_DEPTH:
                    self.stats["kept"] += 1  # its colour is in memory already: not written
                    continue
            if sigs:
                w, h = min(TILE, self.fb.width - tx * TILE), min(TILE, self.fb.height - ty * TILE)
                px = [(a << 24 | r << 16 | g << 8 | b) for r, g, b, a in tile.color]
                s, sig[t] = sig[t], tile_signature([px[y * TILE : y * TILE + w] for y in range(h)])
                if s == sig[t]:
                    self.stats["same"] += 1  # the signature in the map: memory holds this already
                else:
                    self.move_tile(tile, tx, ty, color="store")
            else:
                self.move_tile(tile, tx, ty, color="store")
            if flags & KEEP_DEPTH:
                self.move_tile(tile, tx, ty, depth="store")
        if addr:
            for k in range(64):
                self.mem.write32(addr + 4 * k, bits >> 32 * k & 0xFFFFFFFF)
            for k, v in enumerate(sig):
                self.mem.write32(addr + 256 + 4 * k, v)
        self.bins = {}

    def plain(self, recs, tx, ty, flags, kept=False):
        """The tile starts without a load and has nothing but clears of the whole tile (tile_renderer.sv: pristine)"""
        w, h = min(TILE, self.fb.width - tx * TILE), min(TILE, self.fb.height - ty * TILE)

        def whole(rec):
            if not isinstance(rec, ClearRecord):
                return False
            sx0, sy0, sx1, sy1 = rec.state.scissor
            return sx0 <= tx * TILE and sy0 <= ty * TILE and sx1 >= tx * TILE + w and sy1 >= ty * TILE + h

        first = recs[0]
        load_c = not flags & DISCARD and not kept and not (
            whole(first) and first.mask & 1 and first.state.r(COLOR_MASK) & 15 == 15
        )
        load_z = flags & LOAD_DEPTH and not (
            whole(first) and first.mask & 6 == 6 and first.state.depth()[2] and first.state.stencil()[4] == 0xFF
        )
        return not load_c and not load_z and all(whole(r) for r in recs)

    def program(self, sh):
        """Instructions and uniform slots from memory (ES2 §3.3)"""
        key = sh["prog"], sh["n"], sh["uni"], sh["slots"]
        if key not in self.programs:
            rd = lambda a: [self.mem.read32(a + 4 * k) for k in range(4)]
            prog = [
                core.decode(sum(w << 32 * k for k, w in enumerate(rd(sh["prog"] + 16 * n)))) for n in range(sh["n"])
            ]
            self.programs[key] = prog, [[w & 0xFFFFFF for w in rd(sh["uni"] + 16 * n)] for n in range(sh["slots"])] + [
                [0] * 4
            ] * (256 - sh["slots"])
        return self.programs[key]

    def render_record(self, tile, rec, tx, ty):
        state = rec.state
        sh = state.shader()
        prog, uni = self.program(sh)
        fresh = True

        def texture(samp, res, bias):
            return sample_quad(self.mem, state.tex[samp], res, bias)

        for qx, qy in quads_in_tile(rec, tx, ty):
            pix = ((qx, qy), (qx + 1, qy), (qx, qy + 1), (qx + 1, qy + 1))
            cov = [coverage(rec, *p) for p in pix]
            if not any(cov):
                continue
            if fresh:
                fresh = False
                self.banks[0].use(sh["prog"], sh["n"])
                self.banks[1].use(sh["uni"], sh["slots"])
            self.stats["quads"] += 1
            regs = [varyings(rec, *p, sh["coord"], sh["face"], state.regs[WINDOW]) for p in pix]
            behind = len(regs[0])
            regs = [(r + [[0] * 4] * 16)[:16] for r in regs]
            regs = [[list(v) for v in r] for r in regs]
            for var, unit, stays in state.early():
                if var < len(rec.var):
                    texels = texture(unit, [regs[p][var][:3] + [0] for p in range(4)], False)
                    for p in range(4):
                        regs[p][var if stays is None else behind + stays] = [conv.u8_to_f24(x) for x in texels[p]]
            alive, color, steps = core.quad(prog, 0, uni, 0, regs, cov, texture, full=True)
            self.stats["instructions"] += steps
            for i, (px, py) in enumerate(pix):
                if not alive[i]:
                    self.stats["killed"] += cov[i]
                    continue
                self.stats["pixels"] += 1
                write_pixel(
                    tile,
                    state,
                    (py - ty * TILE) * TILE + px - tx * TILE,
                    tuple(color[i]),
                    depth(rec, px, py),
                    rec.front,
                )

    def move_tile(self, tile, tx, ty, color=None, depth=None):
        """A tile's pixels inside the target, between the tile and memory. Depth is in [23:0], stencil in [31:24]."""
        fb, mem = self.fb, self.mem
        for ly in range(min(TILE, fb.height - ty * TILE)):
            for lx in range(min(TILE, fb.width - tx * TILE)):
                at = (ty * TILE + ly) * fb.stride + (tx * TILE + lx) * 4
                k = ly * TILE + lx
                if color == "load":
                    w = mem.read32(fb.base + at)
                    tile.color[k] = (w >> 16 & 255, w >> 8 & 255, w & 255, w >> 24)
                if color == "store":
                    r, g, b, a = tile.color[k]
                    mem.write32(fb.base + at, a << 24 | r << 16 | g << 8 | b)
                if depth == "load":
                    w = mem.read32(fb.depth_base + at)
                    tile.depth[k], tile.stencil[k] = w & 0xFFFFFF, w >> 24
                if depth == "store":
                    mem.write32(fb.depth_base + at, tile.stencil[k] << 24 | tile.depth[k])

    # --- convenience ------------------------------------------------------
    def read_framebuffer(self):
        """Return rows of 0xAARRGGBB words."""
        fb = self.fb
        rows = []
        for py in range(fb.height):
            base = fb.base + py * fb.stride
            rows.append([self.mem.read32(base + 4 * px) for px in range(fb.width)])
        return rows
