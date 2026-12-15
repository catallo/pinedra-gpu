"""Records as the hardware stores them (doc/CORE.md §3; ES2 §4)."""

KIND_TRIANGLE, KIND_CLEAR = 0, 1
M48 = (1 << 48) - 1


def record_words(rec, state_index):
    """64-bit words, in whole lines of eight"""
    if not hasattr(rec, "er"):
        return [KIND_CLEAR | 1 << 4 | (rec.mask & 7) << 8 | state_index << 16] + [0] * 7
    comps = [c for v in rec.var for c in v if not isinstance(c, float)]
    n = 15 + 3 * len(comps)
    lines = n + 7 >> 3
    bx0, by0, bx1, by1 = rec.bbox
    tl = sum(bool(t) << e for e, t in enumerate(rec.top_left))
    w = [KIND_TRIANGLE | lines << 4 | tl << 10 | state_index << 16 | bx0 << 32 | by0 << 44]
    w[0] |= rec.front << 56 | len(comps) << 57
    w += [bx1 | by1 << 12, 0]
    w += [e & (1 << 64) - 1 for e in rec.er]
    w += [(x & 0xFFFFFFFF) | (y & 0xFFFFFFFF) << 32 for x, y in zip(rec.dedx, rec.dedy)]
    for plane, e in [(rec.z, 0), (rec.w, rec.ew)] + comps:
        w += [plane.c0 & M48 | (e & 255) << 48, plane.c1 & M48, plane.c2 & M48]
    return w + [0] * (8 * lines - n)
