"""Bin heap images in the formats of doc/CORE.md.

`build_image` turns the reference model's binned frame (what Gpu.capture
receives at FRAME_END) into the bytes the tile renderer reads: frame
descriptor, tile table, list chunks, records and state snapshots.
`decode_image` reads such an image back into model records, so that
rendering the decoded bins reproduces the frame exactly; the round trip is
the executable definition of the formats.
"""

import struct

from .setup import SetupRecord, Plane
from .state import StateSnapshot, TextureDescriptor, FramebufferConfig, NUM_REGS, FB_CONFIG

MAGIC = 0x46524D50
TILE = 32
LINE = 64
KIND_TRIANGLE, KIND_CLEAR = 0, 1
M64 = (1 << 64) - 1


def _u8(v):
    return v & 0xFF


def _s8(v):
    return v - 256 if v & 0x80 else v


def _s64(v):
    return v - (1 << 64) if v & (1 << 63) else v


def _s32(v):
    return v - (1 << 32) if v & (1 << 31) else v


class Image:
    """Sparse little-endian memory image: {address: bytes}, 64-byte aligned blocks."""

    def __init__(self):
        self.blocks = []

    def put(self, addr, data):
        self.blocks.append((addr, bytes(data)))

    def words(self, addr, words):
        self.put(addr, b"".join(struct.pack("<Q", w & M64) for w in words))

    def to_memory(self, mem):
        for addr, data in self.blocks:
            mem.write(addr, data)

    def size(self):
        return sum(len(d) for _, d in self.blocks)


def _align(a):
    return (a + LINE - 1) & ~(LINE - 1)


def _state_words(st, tex_offset=0):
    w = []
    regs = list(st.regs) + [0] * (32 - len(st.regs))
    for i in range(16):
        w.append((regs[2 * i] & 0xFFFFFFFF) | ((regs[2 * i + 1] & 0xFFFFFFFF) << 32))
    for stage in range(2):
        d = st.tex[stage] if st.tex else None
        dw = list(d.to_words()) if d is not None else [0] * 8
        if d is not None:
            dw[0] += tex_offset                        # texture base
            if dw[2]:
                dw[2] += tex_offset                    # palette
        for i in range(4):
            w.append((dw[2 * i] & 0xFFFFFFFF) | ((dw[2 * i + 1] & 0xFFFFFFFF) << 32))
    w += [0] * 8
    return w


def _state_key(st):
    tex = tuple(tuple(d.to_words()) if d is not None else None for d in (st.tex or (None, None)))
    return (tuple(st.regs), tex)


def _record_words(rec, state_index):
    if not isinstance(rec, SetupRecord):              # clear record
        hdr = KIND_CLEAR | (1 << 4) | ((rec.mask & 7) << 8) | (state_index << 16)
        return [hdr] + [0] * 7
    tex0, tex1 = 0 in rec.tex, 1 in rec.tex
    planes = [rec.z, rec.w] + [p for p, _ in rec.color] + [rec.fog[0]]
    exps_c = [e for _, e in rec.color] + [rec.fog[1]]
    es = [0, 0, 0, 0]
    for stage in (0, 1):
        if stage in rec.tex:
            ps, pt, e_s, e_t = rec.tex[stage]
            planes += [ps, pt]
            es[2 * stage], es[2 * stage + 1] = e_s, e_t
    n = 9 + 3 * len(planes)
    lines = (n + 7) // 8
    bx0, by0, bx1, by1 = rec.bbox
    tl = sum(int(t) << e for e, t in enumerate(rec.top_left))
    hdr = (KIND_TRIANGLE | (lines << 4) | (int(tex0) << 8) | (int(tex1) << 9) | (tl << 10) |
           (state_index << 16) | (bx0 << 32) | (by0 << 44))
    assert rec.rx == bx0 << 8 and rec.ry == by0 << 8
    w1 = bx1 | (by1 << 12) | (_u8(rec.ew) << 24)
    for i, e in enumerate(exps_c[:4]):
        w1 |= _u8(e) << (32 + 8 * i)
    w2 = _u8(exps_c[4]) | (_u8(es[0]) << 8) | (_u8(es[1]) << 16) | (_u8(es[2]) << 24) | (_u8(es[3]) << 32)
    w = [hdr, w1, w2] + [rec.er[e] for e in range(3)]
    for e in range(3):
        w.append((rec.dedx[e] & 0xFFFFFFFF) | ((rec.dedy[e] & 0xFFFFFFFF) << 32))
    for p in planes:
        w += [p.c0, p.c1, p.c2]
    return w + [0] * (8 * lines - len(w))


def build_image(bins, fb, heap_base, desc_addr, frame=0, fence_addr=0, fence_value=0, discard=False,
                tex_offset=0):
    """Image of one binned frame. bins: {(tx, ty): [records]} as Gpu.capture receives it;
    discard: the frame's FRAME_END carried DISCARD (SPEC §4.3); tex_offset: added to the
    texture and palette addresses of the state snapshots (textures placed elsewhere than
    in the model's memory)."""
    img = Image()
    tiles_x = (fb.width + TILE - 1) // TILE
    tiles_y = (fb.height + TILE - 1) // TILE
    msaa = 0
    for recs in bins.values():
        msaa = recs[0].state.regs[FB_CONFIG] & 1
        break
    # allocation: tile table, state table, records, chunks
    ptr = _align(heap_base)
    table = ptr
    ptr = _align(ptr + 4 * tiles_x * tiles_y)
    states, state_list = {}, []
    for (tx, ty) in sorted(bins):
        for rec in bins[(tx, ty)]:
            k = _state_key(rec.state)
            if k not in states:
                states[k] = len(state_list)
                state_list.append(rec.state)
    state_base = ptr
    for st in state_list:
        img.words(ptr, _state_words(st, tex_offset))
        ptr += 256
    rec_addr = {}                                   # list entry: address | length in lines
    for (tx, ty) in sorted(bins):
        for rec in bins[(tx, ty)]:
            if id(rec) in rec_addr:
                continue
            w = _record_words(rec, states[_state_key(rec.state)])
            img.words(ptr, w)
            rec_addr[id(rec)] = ptr | (len(w) // 8)
            ptr += 8 * len(w)
    entries = [0] * (tiles_x * tiles_y)
    for (tx, ty) in sorted(bins):
        addrs = [rec_addr[id(r)] for r in bins[(tx, ty)]]
        first = 0
        chunks = [addrs[i:i + 15] for i in range(0, len(addrs), 15)]
        chunk_addrs = []
        for _ in chunks:
            chunk_addrs.append(ptr)
            ptr += LINE
        for i, ch in enumerate(chunks):
            nxt = chunk_addrs[i + 1] if i + 1 < len(chunks) else 0
            e = ch + [0] * (15 - len(ch)) + [nxt]
            img.put(chunk_addrs[i], struct.pack("<16I", *e))
        if chunk_addrs:
            first = chunk_addrs[0]
        entries[ty * tiles_x + tx] = first
    img.put(table, struct.pack("<%dI" % len(entries), *entries))
    desc = [MAGIC | (frame << 32),
            fb.base | (fb.width << 32) | (fb.height << 48),
            fb.stride | (msaa << 32) | ((1 if discard else 0) << 33),
            table | (tiles_x << 32) | (tiles_y << 48),
            state_base,
            fence_addr | (fence_value << 32),
            0, 0]
    img.words(desc_addr, desc)
    return img, ptr - heap_base


def decode_image(mem, desc_addr):
    """Read an image back into (bins, fb) of model records (doc/CORE.md).
    `mem` needs only read(addr, n) (a model Memory, or a sparse dump of DDR)."""
    rd = lambda a: struct.unpack("<Q", mem.read(a, 8))[0]           # noqa: E731
    d = [rd(desc_addr + 8 * i) for i in range(8)]
    assert d[0] & 0xFFFFFFFF == MAGIC, "bad frame descriptor"
    fb = FramebufferConfig(base=d[1] & 0xFFFFFFFF, width=(d[1] >> 32) & 0xFFFF,
                           height=(d[1] >> 48) & 0xFFFF, stride=d[2] & 0xFFFFFFFF)
    table, tiles_x, tiles_y = d[3] & 0xFFFFFFFF, (d[3] >> 32) & 0xFFFF, (d[3] >> 48) & 0xFFFF
    state_base = d[4] & 0xFFFFFFFF
    snap_cache, rec_cache = {}, {}

    def snapshot(i):
        if i not in snap_cache:
            w = [rd(state_base + 256 * i + 8 * k) for k in range(24)]
            regs = []
            for k in range(16):
                regs += [w[k] & 0xFFFFFFFF, w[k] >> 32]
            tex = []
            for stage in range(2):
                dw = []
                for k in range(4):
                    dw += [w[16 + 4 * stage + k] & 0xFFFFFFFF, w[16 + 4 * stage + k] >> 32]
                tex.append(TextureDescriptor.from_words(dw) if any(dw) else None)
            snap_cache[i] = StateSnapshot(regs[:NUM_REGS], tex, fb)
        return snap_cache[i]

    def record(a):
        if a in rec_cache:
            return rec_cache[a]
        from .gpu import ClearRecord
        h = rd(a)
        kind, st = h & 0xF, snapshot((h >> 16) & 0xFFFF)
        if kind == KIND_CLEAR:
            r = ClearRecord((h >> 8) & 7, st)
        else:
            lines = (h >> 4) & 0xF
            w = [rd(a + 8 * i) for i in range(8 * lines)]
            r = SetupRecord()
            bx0, by0 = (h >> 32) & 0xFFF, (h >> 44) & 0xFFF
            r.bbox = (bx0, by0, w[1] & 0xFFF, (w[1] >> 12) & 0xFFF)
            r.rx, r.ry = bx0 << 8, by0 << 8
            r.top_left = [bool((h >> (10 + e)) & 1) for e in range(3)]
            r.ew = _s8((w[1] >> 24) & 0xFF)
            ec = [_s8((w[1] >> (32 + 8 * i)) & 0xFF) for i in range(4)] + [_s8(w[2] & 0xFF)]
            es = [_s8((w[2] >> (8 + 8 * i)) & 0xFF) for i in range(4)]
            r.er = [_s64(w[3 + e]) for e in range(3)]
            r.dedx = [_s32(w[6 + e] & 0xFFFFFFFF) for e in range(3)]
            r.dedy = [_s32(w[6 + e] >> 32) for e in range(3)]
            planes = [Plane(_s64(w[9 + 3 * p]), _s64(w[10 + 3 * p]), _s64(w[11 + 3 * p]))
                      for p in range((len(w) - 9) // 3)]
            r.z, r.w = planes[0], planes[1]
            r.color = [(planes[2 + i], ec[i]) for i in range(4)]
            r.fog = (planes[6], ec[4])
            r.tex = {}
            p = 7
            for stage in (0, 1):
                if (h >> (8 + stage)) & 1:
                    r.tex[stage] = (planes[p], planes[p + 1], es[2 * stage], es[2 * stage + 1])
                    p += 2
            r.state, r.flags = st, 0
        rec_cache[a] = r
        return r

    bins = {}
    for ty in range(tiles_y):
        for tx in range(tiles_x):
            c = struct.unpack("<I", mem.read(table + 4 * (ty * tiles_x + tx), 4))[0]
            recs = []
            while c:
                e = struct.unpack("<16I", mem.read(c, 64))
                for a in e[:15]:
                    if a == 0:
                        break
                    r = record(a & ~0x3F)
                    assert a & 0x3F == (rd(a & ~0x3F) >> 4) & 0xF, "list entry %08x: length differs from the header" % a
                    recs.append(r)
                c = e[15]
            if recs:
                bins[(tx, ty)] = recs
    return bins, fb
