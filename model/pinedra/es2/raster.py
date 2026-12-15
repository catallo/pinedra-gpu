"""Rasterization: coverage and traversal (SPEC §9.5)."""

from ..raster import TILE, quads_in_tile, tiles_of_bbox


def coverage(rec, px, py):
    """Is the centre of pixel (px, py) inside?"""
    bx0, by0, bx1, by1 = rec.bbox
    if not (bx0 <= px < bx1 and by0 <= py < by1):
        return False
    xs, ys = (px << 8) + 128 - rec.rx, (py << 8) + 128 - rec.ry
    for e in range(3):
        ee = rec.er[e] + rec.dedx[e] * xs + rec.dedy[e] * ys
        if ee < 0 or (ee == 0 and not rec.top_left[e]):
            return False
    return True
