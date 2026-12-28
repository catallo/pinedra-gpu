"""What the hardware keeps in memory: records, state snapshots and a binned frame (doc/CORE.md §1 to §4; ES2 §4, §8)."""

import struct

from ..hwimage import MAGIC, TILE, Image, _align
from .commands import DISCARD, KEEP_DEPTH, LOAD_DEPTH

KIND_TRIANGLE, KIND_CLEAR = 0, 1


def record_words(rec, state_index):
    """64-bit words, in whole lines of eight"""
    if not hasattr(rec, "er"):
        return [KIND_CLEAR | 1 << 4 | (rec.mask & 7) << 8 | state_index << 16] + [0] * 7
    comps = [c for v in rec.var for c in v if not isinstance(c, float)]
    n = 12 + 2 * len(comps)
    lines = n + 7 >> 3
    bx0, by0, bx1, by1 = rec.bbox
    tl = sum(bool(t) << e for e, t in enumerate(rec.top_left))
    w = [KIND_TRIANGLE | lines << 4 | tl << 10 | state_index << 16 | bx0 << 32 | by0 << 44]
    w[0] |= rec.front << 56 | len(comps) << 57
    w += [bx1 | by1 << 12]
    w += [e & (1 << 64) - 1 for e in rec.er]
    w += [(x & 0xFFFFFFFF) | (y & 0xFFFFFFFF) << 32 for x, y in zip(rec.dedx, rec.dedy)]
    for plane, e in [(rec.z, 0), (rec.w, rec.ew)] + comps:
        c0, c1, c2 = struct.unpack("<3I", struct.pack("<3f", *plane.f))
        w += [c1 | c2 << 32, c0 | (e & 255) << 32]
    return w + [0] * (8 * lines - n)


def state_words(state):
    """A snapshot: registers 0x00 to 0x1F, texture units 0 and 1, registers 0x40 to 0x47, units 2 to 7"""
    tex = [t.to_words() if t else [0] * 8 for t in state.tex]
    w = list(state.regs[:32]) + tex[0] + tex[1] + list(state.regs[0x40:0x48]) + [0] * 8 + sum(tex[2:], []) + [0] * 16
    return [a | b << 32 for a, b in zip(w[::2], w[1::2])]


def build_image(bins, fb, heap, desc, fence=0, fence_value=0, flags=0, cmap=(0, 0)):
    """The binned frame `bins` (Gpu.bins before the frame ends) as an Image: tables, records and lists from `heap` on,
    the frame descriptor at `desc`"""
    img = Image()
    tx, ty = (fb.width + TILE - 1) // TILE, (fb.height + TILE - 1) // TILE
    at = heap

    def put(words):
        nonlocal at
        here = at = _align(at)
        img.words(at, words)
        at += 8 * len(words)
        return here

    order = [rec for tile in sorted(bins, key=lambda t: (t[1], t[0])) for rec in bins[tile]]
    states = {}
    for rec in order:
        states.setdefault(tuple(state_words(rec.state)), len(states))
    base = put([w for s in states for w in s])
    where = {}
    for rec in order:
        if id(rec) not in where:
            w = record_words(rec, states[tuple(state_words(rec.state))])
            n = 12 + 2 * (w[0] >> 57 & 63) if hasattr(rec, "er") else 4
            where[id(rec)] = put(w) | len(w) // 8 | (len(w) - n) // 2 << 4  # the padding is not read
    table = [0] * (tx * ty + 1 & -2)
    for (x, y), recs in bins.items():
        chunks = [[where[id(r)] for r in recs[k : k + 15]] for k in range(0, len(recs), 15)]
        following = 0
        for c in reversed(chunks):
            c += [0] * (15 - len(c)) + [following]
            following = put([a | b << 32 for a, b in zip(c[::2], c[1::2])])
        table[y * tx + x] = following
    table = put([a | b << 32 for a, b in zip(table[::2], table[1::2])])
    img.words(
        desc,
        [
            MAGIC,
            fb.base | fb.width << 32 | fb.height << 48,
            fb.stride | bool(flags & DISCARD) << 33 | bool(flags & KEEP_DEPTH) << 35 | bool(flags & LOAD_DEPTH) << 36,
            table | tx << 32 | ty << 48,
            base | fb.depth_base << 32,
            fence | fence_value << 32,
            cmap[0] | cmap[1] << 32,
            0,
        ],
    )
    return img
