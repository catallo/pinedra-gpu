# SPDX-License-Identifier: GPL-3.0-only
"""Mesa's TGSI text, as tgsi_dump prints it: parser, and a floating-point interpreter to check compiled programs
against.

Shaders must come from a driver without integers (PIPE_SHADER_CAP_INTEGERS 0, GLSL feature level 120): booleans are
0.0 and 1.0.
"""

import re, math

XYZW = "xyzw"


class Shader:
    def __init__(s, text):
        s.code, s.imm, s.inputs, s.kinds = [], {}, 0, {}
        for l in text.splitlines():
            l = l.strip()
            m = re.match(r"IMM\[(\d+)\] (\w+) \{(.*)\}", l)
            if m:
                v = [float(x) for x in m.group(3).split(",")]
                if m.group(2) != "FLT32":
                    raise NotImplementedError("integer constants")
                s.imm[int(m.group(1))] = v
                continue
            m = re.match(r"DCL IN\[(\d+)\](?:\.[xyzw]+)?, (\w+)", l)
            if m:
                s.inputs = max(s.inputs, int(m.group(1)) + 1)
                s.kinds[int(m.group(1))] = m.group(2)
                continue
            m = re.match(r"\d+:\s+(\w+)\s*(.*)", l)
            if not m:
                continue
            op, rest = m.groups()
            args = [a for a in re.split(r",\s*(?![^\[]*\])", re.sub(r"\s*:\d+$", "", rest)) if a]
            sat = op.endswith("_SAT")
            op = op[:-4] if sat else op
            nodst = op in ("IF", "UIF", "KILL_IF", "KILL", "ELSE", "ENDIF", "BGNLOOP", "ENDLOOP", "BRK", "END", "CONT")
            samp = target = None
            if op[:2] == "TX" or op[:3] == "TEX":
                target = args.pop()
                samp = int(re.match(r"SAMP\[(\d+)\]", args.pop()).group(1))
            dst = None if nodst else s.dst(args.pop(0))
            s.code.append((op, sat, dst, [s.src(a) for a in args], samp, target))

    def dst(s, t):
        m = re.fullmatch(r"(\w+)\[(\d+)\](?:\.(\w+))?", t)
        return m.group(1), int(m.group(2)), [XYZW.index(c) for c in m.group(3) or XYZW]

    def src(s, t):
        """(file, index, four components, negate, absolute)"""
        neg = t[0] == "-"
        t = t.lstrip("-")
        ab = t[0] == "|"
        t = t.strip("|")
        m = re.fullmatch(r"(\w+)(?:\[(\d+)\])?\[(\d+)\](?:\.(\w+))?", t)
        if not m:
            raise NotImplementedError("operand " + t)
        f, d, i, sw = m.groups()
        sw = sw or XYZW
        return f, int(i) + 1000 * int(d or 0), [XYZW.index(c) for c in sw], neg, ab


def div(a, b):
    return a / b if b else math.copysign(1.8e19, a)


def run(sh, inp, const, texture, maxsteps=200000, whole=False):
    """One pixel. inp: input vectors; const(index, component); texture(samp, s, t) -> 4 floats. Returns (killed, colour); whole:
    all outputs by number"""
    T, O, pc, steps = {}, {0: [0.0] * 4}, 0, 0
    code = sh.code
    stack = []
    match = {}
    for i, c in enumerate(code):
        if c[0] in ("IF", "UIF", "BGNLOOP"):
            stack.append(i)
        elif c[0] == "ELSE":
            match[stack[-1]] = i
            stack[-1] = i
        elif c[0] in ("ENDIF", "ENDLOOP"):
            match[stack.pop()] = i
    loops = []

    def rd(a):
        f, i, sw, neg, ab = a
        v = [
            (
                T.setdefault(i, [0.0] * 4)[k]
                if f == "TEMP"
                else inp[i][k] if f == "IN" else sh.imm[i][k] if f == "IMM" else const(i, k)
            )
            for k in sw
        ]
        if ab:
            v = [abs(x) for x in v]
        return [-x for x in v] if neg else v

    b = lambda x: 1.0 if x else 0.0
    # f24's range: the largest value for more, 0 for less than its smallest
    big = lambda x: max(-1.8e19, min(1.8e19, x)) if abs(x) >= 2.0**-62 else 0.0
    F = dict(
        MOV=lambda a: a,
        ADD=lambda a, b: a + b,
        MUL=lambda a, b: a * b,
        MAD=lambda a, b, c: a * b + c,
        MIN=min,
        MAX=max,
        SLT=lambda x, y: b(x < y),
        SGE=lambda x, y: b(x >= y),
        SEQ=lambda x, y: b(x == y),
        SNE=lambda x, y: b(x != y),
        CMP=lambda a, b, c: b if a < 0 else c,
        LRP=lambda a, b, c: a * b + (1 - a) * c,
        FLR=math.floor,
        FRC=lambda a: a - math.floor(a),
        CEIL=math.ceil,
        TRUNC=math.trunc,
        ROUND=lambda a: math.floor(a + 0.5),
        SSG=lambda a: b(a > 0) - b(a < 0),
        DIV=div,
    )
    S = dict(
        RCP=lambda a: div(1, a),
        RSQ=lambda a: 1 / math.sqrt(abs(a)) if a else 1.8e19,
        SQRT=lambda a: math.sqrt(abs(a)),
        EX2=lambda a: 2.0 ** max(-63, min(63, a)),
        LG2=lambda a: math.log2(abs(a)) if a else -1.8e19,
        SIN=math.sin,
        COS=math.cos,
    )
    while True:
        op, sat, dst, src, samp, tg = code[pc]
        steps += 1
        if steps > maxsteps:
            raise RuntimeError("endless loop")
        pc += 1
        if op == "END":
            return O if whole else (False, O[0])
        if op in ("IF", "UIF"):
            if not rd(src[0])[0]:
                pc = match[pc - 1] + 1
            continue
        if op == "ELSE":
            pc = match[pc - 1]
            continue
        if op == "ENDIF":
            continue
        if op == "BGNLOOP":
            loops.append(pc)
            continue
        if op == "ENDLOOP":
            pc = loops[-1]
            continue
        if op == "BRK":
            l = loops.pop() - 1
            pc = match[l] + 1
            continue
        if op == "KILL":
            return True, None
        if op == "KILL_IF":
            if min(rd(src[0])) < 0:
                return True, None
            continue
        a = [rd(x) for x in src]
        if op in F:
            r = [F[op](*(v[k] for v in a)) for k in range(4)]
        elif op in S:
            r = [S[op](a[0][0])] * 4
        elif op == "POW":
            r = [0.0 if not a[0][0] else 2.0 ** max(-63, min(63, a[1][0] * math.log2(abs(a[0][0]))))] * 4
        elif op in ("DP2", "DP3", "DP4"):
            r = [sum(a[0][k] * a[1][k] for k in range(int(op[2])))] * 4
        elif op == "TXP":
            r = texture(samp, div(a[0][0], a[0][3]), div(a[0][1], a[0][3]))
        elif samp is not None:
            r = texture(samp, a[0][0], a[0][1])
        else:
            raise NotImplementedError(op)
        r = [big(float(x)) for x in r]
        if sat:
            r = [min(1.0, max(0.0, x)) for x in r]
        f = T if dst[0] == "TEMP" else O
        v = f.setdefault(dst[1], [0.0] * 4)
        for k in dst[2]:
            v[k] = r[k]
