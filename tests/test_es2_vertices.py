"""Vertex programs (doc/SPEC_ES2.md §4.1): a square moved and turned by a program, against the same square computed here"""

import struct

from es2_helpers import COPY, Scene, core, S
from pinedra.es2 import f24
from pinedra.es2.host import pack_uniforms, pack_program

A, SC = core.ALU, core.SCL
XXXX, YYYY, ZZZZ, WWWW = ([k] * 4 for k in range(4))
MATRIX = [[0.6, 0.25, 0.0, 0.0], [-0.3, 0.5, 0.0, 0.0], [0.0, 0.0, 0.5, 0.0], [0.1, -0.05, 0.1, 2.0]]  # columns
VIEW = [[32.0, -24.0, 8388607.5, 0.0], [32.0, 24.0, 8388607.5, 0.0]]  # scale and translation
CORNERS = [(-1, -1, 0, 1, 0, 0), (1, -1, 0.5, 0, 1, 0), (1, 1, 0.25, 0, 0, 1), (-1, 1, 0, 1, 1, 1)]
u, r = lambda k, s=core.ID: core.src(0, s, True), core.src


def program():
    """r0 the position, r1 the colour; r2 the clip position, r3 1/w"""
    return [
        core.ins(A, 7, 2, r(0, XXXX), u(0), u=0),
        core.ins(A, 0, 2, r(0, YYYY), u(1), r(2), u=1),
        core.ins(A, 0, 2, r(0, ZZZZ), u(2), r(2), u=2),
        core.ins(A, 0, 2, r(0, WWWW), u(3), r(2), u=3),
        core.ins(SC, 0, 3, r(2, WWWW)),
        core.ins(A, 7, 2, r(2), r(3), wmask=7),
        core.ins(A, 7, 2, r(2), u(4), u=4, wmask=7),
        core.ins(A, 0, 3, r(2), r(2), u(5), u=5, one=True, wmask=7),
        core.ins(A, 2, 0, r(3), r(3), wmask=0),
        core.ins(core.END, 2, 1, r(1), r(1)),
    ]


def scene(gpu):
    s = Scene(64, 48)
    s.clear((9, 9, 9, 255))
    s.shader(COPY)
    s.cw.set_reg(S.VARYING_SIZE, 2)
    if gpu:
        prog = program()
        uni = s.put("programs", pack_uniforms(MATRIX + VIEW), 16)
        at = s.put("programs", pack_program(prog), 16)
        source = s.put("vertices", b"".join(struct.pack("<3I4x3I4x", *map(f24.enc, v)) for v in CORNERS), 8)
        target = s.put("vertices", bytes(4 * 32), 8)
        s.cw.verts(at, len(prog) - 1 | 6 << 10, uni, source, target, 4, [3, 3], 1)
        index = s.put("vertices", struct.pack("<6H", 0, 1, 2, 0, 2, 3), 4)
        s.cw.draw(target, 6, 1, index)
    else:
        v = []
        for x, y, z, *c in CORNERS:
            p = [x * MATRIX[0][k] + y * MATRIX[1][k] + z * MATRIX[2][k] + MATRIX[3][k] for k in range(4)]
            q = [p[k] / p[3] * VIEW[0][k] + VIEW[1][k] for k in range(3)]
            v.append((q[0], q[1], q[2] / 16777215, 1 / p[3], c))
        s.draw(v, [3], [0, 1, 2, 0, 2, 3])
    s.end()
    return s


def test_square():
    a, b = scene(True).pixels(), scene(False).pixels()
    drawn = sum(p[:3] != (9, 9, 9) for row in b for p in row)
    off = [max(abs(x - y) for x, y in zip(p, q)) for ra, rb in zip(a, b) for p, q in zip(ra, rb)]
    assert drawn > 270, drawn  # 288 by its area
    assert max(off) <= 1, f"{sum(o > 1 for o in off)} pixels differ, the most by {max(off)}"
