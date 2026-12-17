"""One quad through a program: model of rtl/sh_core.sv. Instructions are dicts, see ins()."""

from . import f24, scalar, conv

ALU, SCL, TEX, KILL, LOOP, BRK, ENDLOOP, END = range(8)
ID = (0, 1, 2, 3)


def src(r=0, swz=ID, uni=False, neg=False, abs_=False):
    return (uni, r, tuple(swz), neg, abs_)


def ins(kind=ALU, op=0, dst=0, a=src(), b=src(), c=src(), u=0, sat=False, wmask=15, samp=0, one=False, bias=False):
    return dict(kind=kind, op=op, dst=dst, a=a, b=b, c=c, u=u, sat=sat, wmask=wmask, samp=samp, one=one, bias=bias)


def encode(i):
    w = i.get('bias', False) << 7 | i['kind'] << 4 | i['one'] << 3 | i['samp']
    w = w << 3 | i['op']
    w = w << 1 | i['sat']
    w = w << 4 | i['dst']
    w = w << 4 | i['wmask']
    w = w << 8 | i['u']
    for un, r, sw, ng, ab in (i['c'], i['b'], i['a']):
        w = w << 1 | un
        w = w << 4 | r
        w = w << 8 | sum(s << 2 * k for k, s in enumerate(sw))
        w = w << 2 | ng << 1 | ab
    return w


def decode(w):
    """An instruction word as a dict"""
    s = []
    for k in range(3):
        v = w >> 15 * k & 0x7FFF
        s.append(
            src(v >> 10 & 15, [v >> 2 + 2 * c & 3 for c in range(4)], bool(v >> 14), bool(v >> 1 & 1), bool(v & 1))
        )
    return ins(
        w >> 69 & 7,
        w >> 62 & 7,
        w >> 57 & 15,
        *s,
        u=w >> 45 & 255,
        sat=bool(w >> 61 & 1),
        wmask=w >> 53 & 15,
        samp=w >> 65 & 7,
        one=bool(w >> 68 & 1),
        bias=bool(w >> 72 & 1)
    )


DDX, DDY, DP3 = 4, 5, 6  # SCL


def result(i, regs, uni, ubase, p=0):
    """The result for pixel p. regs: all four pixels' registers"""
    ops, at = [], [p, p, p]
    derivative = i['kind'] == SCL and i['op'] in (DDX, DDY)
    if derivative:
        bit = 2 if i['op'] & 1 else 1  # the right or lower pixel for a, the left or upper one for c
        at = [p | bit, p, p & ~bit]
    for q, (un, r, sw, ng, ab) in zip(at, (i['a'], i['b'], i['c'])):
        v = uni[(i['u'] + ubase) & 255] if un else regs[q][r]
        ops.append([((v[s] & 0x7FFFFF) if ab else v[s]) ^ (ng << 23) for s in sw])
    if i['one']:
        ops[1] = [f24.ONE] * 4
    if derivative:
        return [f24.lane(f24.MAD, i['sat'], ops[0][k], ops[1][k], ops[2][k]) for k in range(4)]
    if i['kind'] == SCL:
        r = f24.dot3(ops[0], ops[1]) if i['op'] == DP3 else scalar.scalar(i['op'], ops[0][0])
        return [f24.saturate(r) if i['sat'] else r] * 4
    return [f24.lane(i['op'], i['sat'], ops[0][k], ops[1][k], ops[2][k]) for k in range(4)]


def quad(prog, pc, uni, ubase, regs, cov, texture, full=False):
    """Run a program for four pixels. Returns (alive, colours, instructions run).

    regs: 4 pixels x 16 registers x 4, changed in place.
    texture: called as texture(samp, [(s, t)] * 4), returns 4 x 4 bytes.
    full: called as texture(samp, the four results, bias) instead, for cube maps and level bias (ES2 §5)."""
    run, alive, cnt, lpc, steps = [True] * 4, list(cov), 0, 0, 0
    while True:
        i = prog[pc]
        k = i['kind']
        pc += 1
        steps += 1
        if k == LOOP:
            cnt, lpc = (i['u'] - 1) & 255, pc
            continue
        if k == ENDLOOP:
            if cnt and any(run):
                pc = lpc
            else:
                run = [True] * 4
            cnt = (cnt - 1) & 255
            continue
        res = [result(i, regs, uni, ubase, p) for p in range(4)]
        if k == TEX and full:
            res = [[conv.u8_to_f24(x) for x in t] for t in texture(i['samp'], res, i['bias'])]
        elif k == TEX:
            res = [
                [conv.u8_to_f24(x) for x in t]
                for t in texture(i['samp'], [(conv.f24_to_s18(v[0]), conv.f24_to_s18(v[1])) for v in res])
            ]
        if k in (ALU, SCL, TEX):
            for p in range(4):
                if run[p]:
                    for c in range(4):
                        if i['wmask'] >> c & 1:
                            regs[p][i['dst']][c] = res[p][c]
        if k == KILL:
            alive = [a and not (run[p] and res[p][0] >> 16 & 127) for p, a in enumerate(alive)]
        if k == BRK:
            run = [a and not res[p][0] >> 16 & 127 for p, a in enumerate(run)]
        if k == END:
            return alive, [[conv.f24_to_u8(x) for x in v] for v in res], steps
