#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""The driver's vertex programs (mf_compile_vertex(), through mf_compile_test) against the model: random vertex shaders
compiled for a random choice of varyings run on the ES2 profile's Python model (doc/SPEC_ES2.md 4.1) and their TGSI on a
floating-point interpreter; the position in the window and the varyings must agree. What the compiler says of the clip
position (mf_prog.affine, .on) must hold: a matrix times those inputs, plus a constant.

    test_vertex_compiler.py RUN [N]

RUN starts mf_compile_test; N shaders (default 300). Ends with status 1 when one is wrong."""

import collections, os, random, re, shlex, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "../../../model"))
import shaders as K, tgsi
from pinedra.es2 import core, f24

VIEW = {0xFFF0: [160.0, -90.0, 0.5], 0xFFF1: [160.0, 90.0, 0.5]}


def shader(R):
    """A program of shaders.py's made a vertex shader: its colour is output 1; output 2 has three components"""
    t = K.rand_shader(R, R.random() < 0.5)
    t = re.sub(r"TEX (\S+, [^,]+), SAMP\[\d\], 2D", r"MOV \1", t)
    # not the functions the core approximates (test_compiler.py has them): the position amplifies their errors
    t = re.sub(r"(SIN|COS|EX2|LG2)", "FRC", t)
    t = re.sub(r"KILL_IF .*", "MOV TEMP[6].x, IMM[3].xxxx", t)
    t = re.sub(r"(DCL IN\[\d\]).*", r"\1", t).replace("OUT[0]", "OUT[1]")
    if R.random() < 0.3:  # short ones, as most programs' are
        t = re.sub(r"(?m)^ +\d+: (?!MOV TEMP\[\d\], |.*OUT|END$).*\n", "", t)
    L = [l for l in t.splitlines() if not l.endswith(": END")]
    more = [f"MOV OUT[2].xyz, {R.choice(['TEMP[1]', 'IN[1]', 'CONST[0][1]'])}.{R.choice(['xyzw', 'zyxw', 'wwyx'])}"]
    how = R.random()
    if how < 0.7:  # a matrix times input 0 (or what the program made of it)
        p = "IN[0]" if how < 0.55 else "TEMP[0]"
        if R.random() < 0.5:
            more += [f"DP4 OUT[0].{'xyzw'[k]}, {p}, CONST[0][{k}]" for k in range(3)]
            more += ["MAD OUT[0].w, IN[0].zzzz, CONST[0][3].xxxx, IMM[3].yyyy"]
        else:
            more += [f"MUL TEMP[6], CONST[0][0], {p}.xxxx"]
            more += [f"MAD TEMP[6], CONST[0][{k}], {p}.{'xyz'[k] * 4}, TEMP[6]" for k in (1, 2)]
            more += ["ADD OUT[0], TEMP[6], CONST[0][3]"]
    else:
        more += [f"MOV OUT[0].xyz, TEMP[{R.randrange(6)}]", "ADD OUT[0].w, |TEMP[2].xxxx|, IMM[3].yyyy"]
    R.shuffle(more) if how >= 0.7 else None
    n = len([l for l in L if re.match(r" +\d+:", l)])
    L += [f"  {n + k}: {x}" for k, x in enumerate(more + ["END"])]
    top = max(int(x) for x in re.findall(r"TEMP\[(\d+)\]", "\n".join(L)))
    head = "DCL OUT[0], POSITION\nDCL OUT[1], GENERIC[0]\nDCL OUT[2], GENERIC[1]\nDCL CONST[0][0..15]\n"
    return head + f"DCL TEMP[0..{top}]\n" + "\n".join(L)


def key(R):
    if R.random() < 0.3:
        return [[4, 5, 6, 7], [8, 9]]
    return [[R.randrange(4, 12) for _ in range(R.randrange(1, 5))] for _ in range(R.randrange(0, 5))]


def outputs(sh, inp, const, d=0):
    """d: the number of a small random change to each input and constant, 0 for none"""
    r = random.Random(d)
    by = [[1 + (d and r.choice([-3e-5, 3e-5])) for _ in range(4)] for _ in range(20)]
    inp = [[x * k for x, k in zip(v, b)] for v, b in zip(inp, by)]
    out = tgsi.run(sh, inp, lambda i, c: const(i, c) * by[4 + i][c], None, 5000, whole=True)
    return [out.get(k, [0.0] * 4) for k in range(3)]


def window(o, vkey):
    x, y, z, w = o[0]
    i = tgsi.div(1.0, w)
    p = [v * i * VIEW[0xFFF0][k] + VIEW[0xFFF1][k] for k, v in enumerate((x, y, z))]
    return p[:2] + [p[2] * 16777215, i], [[o[f >> 2][f & 3] for f in v] for v in vkey]


def check(sh, ins, slots, inputs, vkey, affine, on, R):
    bad = cmpd = 0
    for _ in range(4):
        cv = {}
        const = lambda i, c: cv.setdefault((i, c), R.choice([1.0, R.uniform(0.05, 1), R.uniform(0.05, 4)]))
        inp = [[[R.uniform(0.01, 1) for _ in range(4)] for _ in range(3)] for _ in range(4)]
        try:
            ref = [[window(outputs(sh, v, const, d), vkey) for d in range(5)] for v in inp]
        except RuntimeError:
            continue
        uni = [
            [f24.enc(x[1] if x[0] == "i" else (VIEW[x[1]][x[2]] if x[1] in VIEW else const(x[1], x[2])) * x[3]) for x in s]
            for s in slots
        ] or [[0] * 4]
        regs = [[[f24.enc(77.0)] * 4 for _ in range(16)] for _ in range(4)]
        for p in range(4):
            for r, parts in enumerate(inputs):
                for c, (k, x) in enumerate(parts):
                    regs[p][r][c] = f24.enc(inp[p][k][x])
        out = [[[0] * 4 for _ in range(16)] for _ in range(4)]
        core.quad(ins, 0, uni, 0, regs, [True] * 4, None, out=out)
        for p in range(4):
            (pos, var), *near = ref[p]
            if not 1e-6 < abs(pos[3]) < 1e6:
                continue  # no vertex to draw
            flat = lambda a: a[0] + [x for v in a[1] for x in v]
            got = [f24.dec(x) for x in out[p][0]] + [f24.dec(out[p][1 + k][x]) for k, v in enumerate(vkey) for x in range(len(v))]
            for j, (g, w) in enumerate(zip(got, flat(ref[p][0]))):
                if j == 2:  # the core clamps it
                    g, w = (min(16777215, max(0, x)) for x in (g, w))
                tol = (1 / 16 if j < 2 else 4096 if j == 2 else 1 / 255) + 1e-3 * abs(w)
                if any(abs(flat(n)[j] - w) > tol / 4 for n in near) or abs(w) > 1e6 and j != 2:
                    continue  # decided by rounding
                cmpd += 1
                if abs(g - w) > tol and os.environ.get('SAY'):
                    print(f'value {j}: {g} for {w}, near {[flat(n)[j] for n in near]}, 1/w {pos[3]}')
                bad += abs(g - w) > tol
        # the claims, on the interpreter
        a, b = inp[0], inp[1]
        other = [[x if on >> 4 * k + c & 1 else y for c, (x, y) in enumerate(zip(u, v))] for k, (u, v) in enumerate(zip(a, b))]
        fa, fo = outputs(sh, a, const)[0], outputs(sh, other, const)[0]
        if fa != fo:
            bad += 1
            print('value on: ', fa, fo, hex(on)) if os.environ.get('SAY') else None
        if affine:
            fb = outputs(sh, b, const)[0]
            fm = outputs(sh, [[(x + y) / 2 for x, y in zip(u, v)] for u, v in zip(a, b)], const)[0]
            bent = any(abs((x + y) / 2 - m) > 1e-6 * (1 + abs(x) + abs(y)) for x, y, m in zip(fa, fb, fm))
            bad += bent
            print('value affine: ', fa, fb, fm) if bent and os.environ.get('SAY') else None
    return cmpd, bad


W, FAR = "TEMP[0].wwww", "IMM[0].xxxy"
ENDS = [  # how a program ends, and what the compiler says: a matrix where w is not 0 (guard), a matrix (affine)
    ("the select on w", [f"SNE TEMP[1].x, {W}, IMM[0].xxxx", f"CMP OUT[0], -TEMP[1].xxxx, TEMP[0], {FAR}"], 1, 1),
    ("the other way round", [f"SEQ TEMP[1].x, {W}, IMM[0].xxxx", f"CMP OUT[0], -TEMP[1].xxxx, {FAR}, TEMP[0]"], 1, 1),
    ("a branch", [f"SNE TEMP[1].x, {W}, IMM[0].xxxx", "IF TEMP[1].xxxx :0", "MOV TEMP[2], TEMP[0]", "ELSE :0", f"MOV TEMP[2], {FAR}", "ENDIF", "MOV OUT[0], TEMP[2]"], None, None),
    ("no select", ["MOV OUT[0], TEMP[0]"], 0, 1),
    ("a test of x", ["SNE TEMP[1].x, TEMP[0].xxxx, IMM[0].xxxx", f"CMP OUT[0], -TEMP[1].xxxx, TEMP[0], {FAR}"], 0, 0),
    ("a test of an input", ["SNE TEMP[1].x, IN[1].wwww, IMM[0].xxxx", f"CMP OUT[0], -TEMP[1].xxxx, TEMP[0], {FAR}"], 0, 0),
    ("w against 1", [f"SNE TEMP[1].x, {W}, IMM[0].zzzz", f"CMP OUT[0], -TEMP[1].xxxx, TEMP[0], {FAR}"], 0, 0),
    ("w more than 0", [f"SLT TEMP[1].x, IMM[0].xxxx, {W}", f"CMP OUT[0], -TEMP[1].xxxx, TEMP[0], {FAR}"], 0, 0),
    ("the arms exchanged", [f"SNE TEMP[1].x, {W}, IMM[0].xxxx", f"CMP OUT[0], -TEMP[1].xxxx, {FAR}, TEMP[0]"], 0, 0),
    ("a point in front", [f"SNE TEMP[1].x, {W}, IMM[0].xxxx", "CMP OUT[0], -TEMP[1].xxxx, TEMP[0], IMM[0].xxxz"], 0, 0),
    ("a point aside", [f"SNE TEMP[1].x, {W}, IMM[0].xxxx", "CMP OUT[0], -TEMP[1].xxxx, TEMP[0], IMM[0].zxxy"], 0, 0),
    ("a uniform", [f"SNE TEMP[1].x, {W}, IMM[0].xxxx", "CMP OUT[0], -TEMP[1].xxxx, TEMP[0], CONST[0][5]"], 0, 0),
    ("another w", [f"SNE TEMP[1].x, {W}, IMM[0].xxxx", f"CMP TEMP[2], -TEMP[1].xxxx, TEMP[0], {FAR}", "MOV OUT[0].xyz, TEMP[2]", "MOV OUT[0].w, IN[1].xxxx"], 0, 0),
    ("w changed after the test", [f"SNE TEMP[1].x, {W}, IMM[0].xxxx", "ADD TEMP[0].w, TEMP[0], IMM[0].zzzz", f"CMP OUT[0], -TEMP[1].xxxx, TEMP[0], {FAR}"], 0, 0),
    ("a square of an input", [f"SNE TEMP[1].x, {W}, IMM[0].xxxx", "MUL TEMP[0].x, IN[0].xxxx, IN[0].yyyy", f"CMP OUT[0], -TEMP[1].xxxx, TEMP[0], {FAR}"], 1, 0),
]

BONE = lambda x, i, n: [f"ADD TEMP[1].x, TEMP[2].{x}, {i}", "ARL ADDR[0].x, TEMP[1].xxxx", f"MOV TEMP[{n}], CONST[0][ADDR[0].x]"]
NUMBER = "MAD TEMP[2].xy, IN[1].xyyy, CONST[0][4].wwww, IMM[0].wwww"
SKINS = [  # programs with uniforms that an address picks: the addresses the compiler finds, NULL: it must refuse
    ("a number of an input", [NUMBER, "FLR TEMP[2].xy, TEMP[2].xyyy", "TRUNC TEMP[2].xy, TEMP[2].xyyy"] + BONE("xxxx", "IMM[1].xxxx", 0), 1),
    ("two of them", [NUMBER, "FLR TEMP[2].xy, TEMP[2].xyyy"] + BONE("xxxx", "IMM[1].xxxx", 0) + BONE("yyyy", "IMM[1].xxxx", 1) + ["ADD TEMP[0], TEMP[0], TEMP[1]"], 2),
    ("a sum of two inputs", ["ADD TEMP[2].xy, IN[1].xyyy, IN[1].yxxx", "FLR TEMP[2].xy, TEMP[2].xyyy"] + BONE("xxxx", "IMM[1].xxxx", 0), None),
    ("a rounded product", ["TRUNC TEMP[2].xy, IN[1].xyyy"] + BONE("xxxx", "IMM[1].xxxx", 0), None),
    ("half a row", ["FLR TEMP[2].xy, IN[1].xyyy"] + BONE("xxxx", "IMM[0].wwww", 0), None),
    ("a number from a branch", [NUMBER, "FLR TEMP[2].xy, TEMP[2].xyyy", "IF IN[1].zzzz :0", "MOV TEMP[2].x, IMM[0].zzzz", "ENDIF"] + BONE("xxxx", "IMM[1].xxxx", 0), None),
    ("three of them", [NUMBER, "FLR TEMP[2].xy, TEMP[2].xyyy"] + BONE("xxxx", "IMM[1].xxxx", 0) + BONE("yyyy", "IMM[1].xxxx", 1)
     + ["ADD TEMP[0], TEMP[0], TEMP[1]", "FLR TEMP[2].x, IN[1].zzzz"] + BONE("xxxx", "IMM[1].xxxx", 1) + ["ADD TEMP[0], TEMP[0], TEMP[1]"], None),
]


def skins(run):
    """The uniforms that a program takes by an address: 0xE000 + 1024 * the address + what is added"""
    head = "VERT\nDCL IN[0]\nDCL IN[1]\nDCL OUT[0], POSITION\nDCL OUT[1], GENERIC[0]\nDCL CONST[0][0..31]\nDCL TEMP[0..2]\nDCL ADDR[0]\n"
    head += "IMM[0] FLT32 { 0.0000, -1.0000, 1.0000, 0.5000}\nIMM[1] FLT32 { 7.0000, 8.0000, 9.0000, 0.0000}\n"
    text = "DOT 1\nNARROW 2\nVKEY 0 1 4 4 5 6 7\n"
    for _, e, _ in SKINS:
        text += head + "".join(f"  {n}: {x}\n" for n, x in enumerate(e + ["ADD OUT[0], TEMP[0], IN[0]", "MOV OUT[1], IN[0]", "END"]))
    o = subprocess.run(shlex.split(run), input=text, capture_output=True, text=True)
    L, bad = o.stdout.splitlines(), 0
    assert len(L) == len(SKINS), (len(L), o.returncode, o.stderr[-500:], o.stdout[-500:])
    for (name, _, want), l in zip(SKINS, L):
        got = {int(x) for x in re.findall(r" c(\d+)\.", l) if 0xE000 <= int(x) < 0xF000}
        if (l.startswith("ok"), got) != (want is not None, {0xE000 + 1024 * k + 7 for k in range(want or 0)}):
            bad += 1
            print(f"wrong: {name}: {sorted(got)}: {l[:80]}")
    print(len(SKINS), "programs with addresses,", bad, "wrong")
    return bad


def ends(run):
    """What the compiler says of the ends above. A branch may be taken or not, but only with the guard"""
    head = "VERT\nDCL IN[0]\nDCL IN[1]\nDCL OUT[0], POSITION\nDCL OUT[1], GENERIC[0]\nDCL CONST[0][0..5]\nDCL TEMP[0..2]\n"
    head += "IMM[0] FLT32 { 0.0000, -1.0000, 1.0000, 0.5000}\n"
    body = ["MUL TEMP[0], CONST[0][0], IN[0].xxxx"] + [f"MAD TEMP[0], CONST[0][{k}], IN[0].{'xyz'[k] * 4}, TEMP[0]" for k in (1, 2)]
    body += ["ADD TEMP[0], TEMP[0], CONST[0][3]"]
    text = "DOT 1\nNARROW 2\nVKEY 0 1 4 4 5 6 7\n"
    for _, e, *_ in ENDS:
        text += head + "".join(f"  {n}: {x}\n" for n, x in enumerate(body + e + ["MOV OUT[1], IN[1]", "END"]))
    o = subprocess.run(shlex.split(run), input=text, capture_output=True, text=True)
    L, bad = o.stdout.splitlines(), 0
    assert len(L) == len(ENDS), (len(L), o.returncode, o.stderr[-500:], o.stdout[-500:])
    for (name, _, guard, affine), l in zip(ENDS, L):
        f = l.split()
        g, a = (int(f[-3][1:]), int(f[-2][1:])) if f[0] == "ok" else (None, None)
        if (g, a) != (guard, affine) and not (guard is None and f[0] == "ok" and g >= a):
            bad += 1
            print(f"wrong: {name}: guard {g}, affine {a}, not {guard}, {affine}: {l[:80]}")
    print(len(ENDS), "ends of programs,", bad, "wrong")
    return bad


def main():
    R = K.R = random.Random(5)
    wrong = ends(sys.argv[1]) + skins(sys.argv[1])
    n = int(sys.argv[2]) if len(sys.argv) > 2 else 300
    T, keys, tot = [shader(R) for _ in range(n)], [key(R) for _ in range(n)], collections.Counter()
    say = lambda v: f"VKEY 0 {len(v)} " + " ".join(f"{len(x)} {' '.join(map(str, x))}" for x in v)
    text = "DOT 1\nNARROW 2\n" + "".join(f"{say(k)}\nVERT\n{t}\n" for t, k in zip(T, keys))
    o = subprocess.run(shlex.split(sys.argv[1]), input=text, capture_output=True, text=True)
    L = o.stdout.splitlines()
    assert len(L) == n, (len(L), n, o.returncode, o.stderr[-500:])
    for t, k, l in zip(T, keys, L):
        f = l.split()
        if f[0] != "ok":
            tot[l] += 1
            continue
        m, ns = int(f[1]), int(f[2])
        ins = [core.decode(int(x, 16)) for x in f[8 : 8 + m]]
        marked = [dict(i) for i in ins]
        first = core.mark(marked)
        s = f[8 + m : f.index("from")]
        slots = [("i", 0, 0, float(x[1:])) if x[0] == "i" else ("c", *map(int, re.split(r"[.*]", x[1:], maxsplit=2)[:2]), float(x.split("*")[1])) for x in s]
        slots = [[("i", x[3]) if x[0] == "i" else x for x in slots[4 * j : 4 * j + 4]] for j in range(ns)]
        inputs = [[(int(x[j]), int(x[j + 1])) for j in range(1, len(x), 2)] for x in f if x[0] == ":"]
        affine, on = int(f[-2][1:]), int(f[-1], 16)
        a, bad = check(tgsi.Shader(t), ins, slots, inputs, k, affine, on, random.Random(m))
        if marked != ins or first != ("N" in f):
            bad += 1
            print('value marks: ', [(x['kind'], x['wmask'], x['nn'], y['nn']) for x, y in zip(ins, marked) if x != y], first) if os.environ.get('SAY') else None
        tot.update({"compiled": 1, "values compared": a, "affine": affine, "instructions": m, "wrong": bad > 0})
        if bad:
            print(f"wrong: {bad} of {a}\n{t}\n{say(k)}\n{l}") if tot["wrong"] < 3 else None
    print(dict(tot))
    sys.exit(wrong > 0 or tot["wrong"] > 0 or tot["compiled"] < n / 2)


main()
