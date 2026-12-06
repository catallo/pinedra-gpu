"""GPU top level: command processor, binning, tile rendering (SPEC §4.3, §9.1–9.13)."""

import struct

from .commands import (OP_NOP, OP_SET_REG, OP_DRAW, OP_CLEAR, OP_FRAME_END, OP_FENCE,
                       OP_BIND_TEXTURE, OP_SET_FB, PACKET_WORDS, DRAW_TEX0, DRAW_TEX1, DRAW_FLAT)
from .state import (RESET_VALUES, NUM_REGS, StateSnapshot, TextureDescriptor, FramebufferConfig)
from .setup import setup_triangle
from .raster import coverage, quads_in_tile, tiles_of_bbox, sample_offsets, TILE
from .interp import pixel_attributes, sample_depths
from .texture import texel_coords, lod_lambda, sample as tex_sample, tap_lines
from .texcache import TexCacheStats, stat_keys as texcache_keys
from .texenv import texenv_stage, apply_fog, alpha_test, compare
from .tilebuf import Tile, write_pixel, clear_tile, resolve_pixel
from . import f32 as F


class ClearRecord:
    __slots__ = ("mask", "state")

    def __init__(self, mask, state):
        self.mask, self.state = mask, state


def decode_vertex(mem, addr, fmt):
    x, y, zf, rhw_bits, col = struct.unpack_from("<iiIII", mem.data, addr)
    rhw = F.f32(struct.unpack("<f", struct.pack("<I", rhw_bits))[0])
    s0, t0 = struct.unpack_from("<ff", mem.data, addr + 20)
    if fmt == 1:
        s1, t1 = struct.unpack_from("<ff", mem.data, addr + 28)
    else:
        s1 = t1 = 0.0
    return {
        "x": x, "y": y, "z": zf & 0xFFFFFF, "fog": zf >> 24, "rhw": rhw,
        "r": col & 0xFF, "g": (col >> 8) & 0xFF, "b": (col >> 16) & 0xFF, "a": col >> 24,
        "s": (F.f32(s0), F.f32(s1)), "t": (F.f32(t0), F.f32(t1)),
    }


class Gpu:
    def __init__(self, mem):
        self.mem = mem
        self.regs = [RESET_VALUES.get(i, 0) for i in range(NUM_REGS)]
        self.tex = [None, None]
        self.fb = FramebufferConfig()
        self.bins = {}          # (tx, ty) -> list of records
        self.stats = {"triangles": 0, "culled": 0, "quads": 0, "pixels": 0, "frames": 0,
                      "zkill_pixels": 0, "zkill_quads": 0,   # early-Z statistics (informative)
                      "samples": 0, "px_blend": 0, "px_blend_split": 0}
        self.render_enabled = True       # False: bin only (statistics), skip rasterization
        self.texcache = None             # TexCacheStats: texture cache simulation (statistics only)
        self.capture = None              # callable(bins, fb) at FRAME_END, before rendering (doc/CORE.md images)
        self.discard = False             # the last FRAME_END carried DISCARD
        self.last_bin_stats = {}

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
            pkt = words[i:i + length]
            if op == OP_NOP:
                pass
            elif op == OP_SET_REG:
                assert b < NUM_REGS
                self.regs[b] = pkt[1] & 0xFFFFFFFF
            elif op == OP_DRAW:
                self.draw(fmt=a, flags=b, vbase=pkt[1], count=pkt[2], ibase=pkt[3])
            elif op == OP_CLEAR:
                self.bin_clear(a)
            elif op == OP_FRAME_END:
                self.frame_end(discard=bool(a & 1), offscreen=bool(a & 2))
            elif op == OP_FENCE:
                self.mem.write32(pkt[1], pkt[2])
            elif op == OP_BIND_TEXTURE:
                self.tex[a] = TextureDescriptor.from_words(pkt[1:9])
            elif op == OP_SET_FB:
                self.fb = FramebufferConfig(base=pkt[1], width=pkt[2] & 0xFFFF,
                                            height=pkt[2] >> 16, stride=pkt[3])
            else:
                raise ValueError("bad opcode")
            i += length

    def snapshot(self):
        return StateSnapshot(self.regs, self.tex, self.fb)

    # --- draw (§9.2, §9.3, §9.4) ----------------------------------------
    def draw(self, fmt, flags, vbase, count, ibase):
        state = self.snapshot()
        stride = 40 if fmt == 1 else 32
        tex_enabled = (bool(flags & DRAW_TEX0), bool(flags & DRAW_TEX1))
        if tex_enabled[1]:
            assert fmt == 1, "stage 1 requires vertex format 1"
        for stage in range(2):
            if tex_enabled[stage]:
                assert self.tex[stage] is not None, "texture stage enabled without descriptor"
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
                self.stats["culled"] += 1
                continue
            for tile in tiles_of_bbox(rec.bbox):
                self.bins.setdefault(tile, []).append(rec)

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

    # --- frame end (§9.5 – §9.12) ---------------------------------------
    def frame_end(self, discard=False, offscreen=False):
        self.stats["frames"] += 1
        self.discard = discard           # read by capture hooks (the descriptor's discard bit)
        self.offscreen = offscreen       # not shown (§4.3): the model has no screen, the picture is the same
        counts = [len(v) for v in self.bins.values()]
        self.last_bin_stats = {"tiles": len(counts), "records": sum(counts),
                               "max_per_tile": max(counts) if counts else 0}
        if self.capture is not None:
            self.capture(self.bins, self.fb)
        if not self.render_enabled:
            self.bins = {}
            return
        self.render_bins(self.bins, discard)
        self.bins = {}

    def render_bins(self, bins, discard=False):
        """Render binned records into the framebuffer (§9.5 – §9.12). With discard the
        tiles keep the fresh tile's color 0 instead of loading the framebuffer (§4.3)."""
        for (tx, ty) in sorted(bins):
            records = bins[(tx, ty)]
            msaa = bool(self.fb_multisample(records))
            tile = Tile(2 if msaa else 1)             # two samples a pixel (D29)
            if not discard:
                self.load_tile(tile, tx, ty)
            offsets = sample_offsets(msaa)
            for rec in records:
                if isinstance(rec, ClearRecord):
                    clear_tile(tile, rec.state, tx, ty, rec.mask)
                else:
                    self.render_record(tile, rec, tx, ty, offsets, msaa)
            self.write_tile(tile, tx, ty)        # every binned tile is touched (§9.11)

    @staticmethod
    def fb_multisample(records):
        # The multisample mode is a framebuffer property: taken from the first record's state.
        return records[0].state.multisample

    def render_record(self, tile, rec, tx, ty, offsets, msaa):
        state = rec.state
        mem = self.mem
        for qx, qy in quads_in_tile(rec, tx, ty):
            pix = ((qx, qy), (qx + 1, qy), (qx, qy + 1), (qx + 1, qy + 1))
            covs = [coverage(rec, px, py, offsets) for px, py in pix]
            if not any(covs):
                continue
            self.stats["quads"] += 1
            # Statistics only: pixels whose covered samples all fail the depth test against
            # the tile as it stands could be rejected before shading ("early Z", SPEC §10).
            # The semantics are unchanged; depth is still tested per sample in write_pixel.
            d_en, d_func, _ = state.depth()
            st_en, _, _, _, _, op_sfail, op_dpfail, _ = state.stencil()
            zdepths = [sample_depths(rec, px, py, offsets) if covs[i] else None
                       for i, (px, py) in enumerate(pix)]
            zkilled = False
            # a sample failing the depth test may fail the stencil test first (sfail): both KEEP (D20)
            if d_en and (not st_en or (op_sfail == 0 and op_dpfail == 0)):      # 0 = KEEP
                live = 0
                for i, (px, py) in enumerate(pix):
                    if not covs[i]:
                        continue
                    lx, ly = px - tx * TILE, py - ty * TILE
                    if any((covs[i] >> k) & 1 and compare(d_func, zdepths[i][k], tile.depth[tile.index(lx, ly, k)])
                           for k in range(tile.samples)):
                        live += 1
                    else:
                        self.stats["zkill_pixels"] += 1
                if live == 0:
                    self.stats["zkill_quads"] += 1
                    zkilled = True
            attrs = [pixel_attributes(rec, px, py) for px, py in pix]
            # texturing per stage, with per-quad LOD (§9.8)
            texel = [[None, None] for _ in range(4)]
            for stage in (0, 1):
                if stage not in rec.tex:
                    continue
                desc = state.tex[stage]
                uv = [texel_coords(desc, *attrs[i][2][stage]) for i in range(4)]
                lam = lod_lambda(desc, uv)
                for i in range(4):
                    texel[i][stage] = tex_sample(mem, desc, uv[i][0], uv[i][1], lam)
                if self.texcache is not None and not zkilled:
                    lines = set()
                    for i in range(4):
                        lines |= tap_lines(desc, uv[i][0], uv[i][1], lam)
                    self.texcache.quad(lines, self.stats)
            for i, (px, py) in enumerate(pix):
                cov = covs[i]
                if cov == 0:
                    continue                       # helper pixel
                color, fog, _ = attrs[i]
                cf = color
                cp = cf
                for stage in (0, 1):
                    if stage in rec.tex:
                        cp = texenv_stage(state, stage, state.tex[stage], cp, texel[i][stage], cf)
                cp = apply_fog(state, cp, fog)
                if not alpha_test(state, cp[3]):
                    continue
                depths = zdepths[i]
                self.stats["pixels"] += 1
                # Statistics only (tile-buffer organization, TIMING.md §3.7): covered samples,
                # and blended pixels whose covered samples hold different colors, the only
                # pixels that need more than one blend when blending is done per pixel.
                self.stats["samples"] += bin(cov).count("1")
                if state.blend()[0] or state.logic_op()[0]:
                    self.stats["px_blend"] += 1
                    lx, ly = px - tx * TILE, py - ty * TILE
                    dsts = {tile.color[tile.index(lx, ly, k)] for k in range(tile.samples) if (cov >> k) & 1}
                    if len(dsts) > 1:
                        self.stats["px_blend_split"] += 1
                write_pixel(tile, state, px - tx * TILE, py - ty * TILE, cov, cp, depths, msaa)

    def load_tile(self, tile, tx, ty):
        """§4.3: color samples start as the framebuffer's current pixels."""
        fb = self.fb
        for ly in range(TILE):
            py = ty * TILE + ly
            if py >= fb.height:
                break
            for lx in range(TILE):
                px = tx * TILE + lx
                if px >= fb.width:
                    break
                w = self.mem.read32(fb.base + py * fb.stride + px * 4)
                c = ((w >> 16) & 0xFF, (w >> 8) & 0xFF, w & 0xFF, w >> 24)
                for k in range(tile.samples):
                    tile.color[tile.index(lx, ly, k)] = c

    def write_tile(self, tile, tx, ty):
        fb = self.fb
        for ly in range(TILE):
            py = ty * TILE + ly
            if py >= fb.height:
                break
            for lx in range(TILE):
                px = tx * TILE + lx
                if px >= fb.width:
                    break
                self.mem.write32(fb.base + py * fb.stride + px * 4, resolve_pixel(tile, lx, ly))

    # --- convenience ------------------------------------------------------
    def read_framebuffer(self):
        """Return rows of 0xAARRGGBB words."""
        fb = self.fb
        rows = []
        for py in range(fb.height):
            base = fb.base + py * fb.stride
            rows.append([self.mem.read32(base + 4 * px) for px in range(fb.width)])
        return rows
