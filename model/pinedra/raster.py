"""Rasterization: coverage and traversal (SPEC §9.5)."""

from .setup import SAMPLE_OFFSETS_1X, SAMPLE_OFFSETS_2X

TILE = 32


def sample_offsets(multisample):
    return SAMPLE_OFFSETS_2X if multisample else SAMPLE_OFFSETS_1X


def coverage(rec, px, py, offsets):
    """Coverage mask for pixel (px, py): bit k set iff sample k is covered."""
    bx0, by0, bx1, by1 = rec.bbox
    if not (bx0 <= px < bx1 and by0 <= py < by1):
        return 0
    mask = 0
    for k, (ox, oy) in enumerate(offsets):
        xs = (px << 8) + ox - rec.rx
        ys = (py << 8) + oy - rec.ry
        inside = True
        for e in range(3):
            ee = rec.er[e] + rec.dedx[e] * xs + rec.dedy[e] * ys
            if ee < 0 or (ee == 0 and not rec.top_left[e]):
                inside = False
                break
        if inside:
            mask |= 1 << k
    return mask


def quads_in_tile(rec, tx, ty):
    """Yield (qx, qy) top-left pixel coordinates of the 2x2 quads of tile
    (tx, ty) that intersect the record's bounding box."""
    bx0, by0, bx1, by1 = rec.bbox
    x0 = max(bx0, tx * TILE) & ~1
    y0 = max(by0, ty * TILE) & ~1
    x1 = min(bx1, (tx + 1) * TILE)
    y1 = min(by1, (ty + 1) * TILE)
    for qy in range(y0, y1, 2):
        for qx in range(x0, x1, 2):
            yield qx, qy


def tiles_of_bbox(bbox):
    bx0, by0, bx1, by1 = bbox
    for ty in range(by0 // TILE, (by1 - 1) // TILE + 1):
        for tx in range(bx0 // TILE, (bx1 - 1) // TILE + 1):
            yield tx, ty
