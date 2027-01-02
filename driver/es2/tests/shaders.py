# SPDX-License-Identifier: GPL-3.0-only
"""What test_compiler.py checks compiled fragment programs with: TGSI dumps read from a file, random programs, and the
comparison of the ES2 profile's Python model (pinedra.es2.core) running a compiled program with tgsi.py's floating-point
interpreter running its TGSI. A pixel is right within 3/255."""

import math, re
import tgsi
from pinedra.es2 import conv, core, f24


def dumps(fn):
    cur, named = None, "@@ BEGIN" in open(fn, errors="replace").read()
    name = None if named else ""
    for l in open(fn, errors="replace"):
        if l.startswith("@@ BEGIN"):
            name = l.split()[2]
        elif l.startswith("@@ END"):
            name = None
        elif l.strip() == "FRAG":
            cur = []
        elif cur is not None:
            cur.append(l)
            if re.match(r"\s*\d+: END\s*$", l):
                if name is not None:
                    yield name, "".join(cur)
                cur = None


LIM = 0x7FFFFFFF / 262144  # S14.18


def tex(samp, s, t, full=0):
    """full: bit per sampler, its texels have alpha 1"""
    f = lambda k: int(255 * (0.5 + 0.5 * math.sin(1.3 * s + (0.7 + 0.4 * k) * t + k + samp)) + 0.5)
    return [f(k) for k in range(3)] + [255 if full >> samp & 1 else f(3)]


def check(P, R, n=12, ones=(), links={}):
    """pixels compared, pixels wrong. ones: the inputs that are 1 in all pixels. links: mf_key.link of inputs, which their
    components keep. P.full: the samplers whose texels have alpha 1. P.no_alpha: the colour's is not compared. The colour
    must keep P.claims, what mf_links() says of it"""
    cmpd = bad = 0
    for _ in range(n):
        cv = {}
        zero = R.random() < 0.3
        const = lambda i, c: cv.setdefault(
            (i, c), R.choice([0.0, 1.0] if zero else [1.0, R.uniform(0.05, 1), R.uniform(0.05, 4)])
        )
        inp = [
            [[1.0 if k in ones else R.uniform(0.01, 1) for _ in range(4)] for k in range(P.sh.inputs)] for _ in range(4)
        ]
        for q in inp:
            for k, l in links.items():
                for x in range(4):
                    c = l >> 3 * x & 7
                    q[k][x] = q[k][x] if c == 0 else q[k][c - 1] if c < 4 else float(c - 4)
        ref = []
        for p in range(4):
            T = lambda s, a, b: [x / 255 for x in tex(s, *(max(-1, min(1, v / LIM)) * LIM for v in (a, b)), P.full)]
            try:
                ref.append(
                    [
                        tgsi.run(
                            P.sh,
                            [[x * (1 + d) for x in v] for v in inp[p]],
                            lambda i, c: const(i, c) * (1 - d),
                            T,
                            5000,
                        )
                        for d in (0, 2e-5, -2e-5)
                    ]
                )
            except RuntimeError:
                return 0, 0, "endless"
        uni = [[0] * 4 for _ in range(256)]
        for k, s in enumerate(P.consts):
            for j, x in enumerate(s):
                uni[k][j] = f24.enc(x[1] if x[0] == "i" else const(x[1], x[2]) * x[3])
        regs = [[[0] * 4 for _ in range(200)] for _ in range(4)]
        for p in range(4):
            for r, parts in P.inputs.items():
                regs[p][r] = [f24.enc(inp[p][k][x]) for k, x in parts]
                regs[p][r] += [f24.enc(77.0)] * (4 - len(regs[p][r]))  # must not be read
        for r, samp, to in P.early:  # a texel in the place of its varying, or behind the inputs (ES2 §3.4)
            for p in range(4):
                s, t = (conv.f24_to_s18(x) / 262144 for x in regs[p][r][:2])
                regs[p][to] = [conv.u8_to_f24(x) for x in tex(samp, s, t, P.full)]
        al, col, st = core.quad(
            P.ins, 0, uni, 0, regs, [True] * 4, lambda samp, st: [tex(samp, s / 262144, t / 262144, P.full) for s, t in st]
        )
        for p in range(4):
            (k, c), *near = ref[p]
            for x in range(3 if P.no_alpha else 4):
                l = P.claims >> 3 * x & 7
                if l and not k and c[x] != (c[l - 1] if l < 4 else l - 4):
                    return cmpd, bad + 1, "links"
            if any(
                n[0] != k
                or not k
                and any(abs(min(1, max(0, x)) - min(1, max(0, y))) > 1 / 255 for x, y in zip(c, n[1]))
                for n in near
            ):
                continue  # decided by rounding
            cmpd += 1
            if k != (not al[p]):
                bad += 1
            elif not k and any(abs(col[p][j] - 255 * min(1, max(0, c[j]))) > 3 for j in range(3 if P.no_alpha else 4)):
                bad += 1
    return cmpd, bad, ""


def product_shader(R):
    """texels times a colour or each other, and the alpha from somewhere else, as OpenGL's fixed functions have it"""
    n, L = [0], []

    def put(t):
        L.append(f"  {n[0]}: {t}")
        n[0] += 1

    def reg(names, sw):
        r = f"{R.choice(names)}.{sw}"
        r = f"|{r}|" if R.random() < 0.08 else r
        return "-" + r if R.random() < 0.08 else r

    texels = [f"TEMP[{k}]" for k in range(R.choice([1, 1, 2]))]
    for k, t in enumerate(texels):
        put(f"TEX {t}, IN[{k}], SAMP[{k}], 2D")
    other = ["IN[2]", "CONST[0][0]", "CONST[0][1]", "IMM[0]", "IMM[3]"]
    rgb = lambda names: reg(names, R.choice(["xyzz", "xyzz", "xyzw", "xxxx", "zyxx"]))
    last, m = R.choice(["xyz w", "xyz w", "xyz w", "yzw x", "xyw z", "xy zw"]).split()
    out = R.choice(["OUT[0]", "OUT[0]", "TEMP[3]"])  # the output in two parts, or a register that is copied to it
    if R.random() < 0.2:
        put(f"MUL {texels[0]}.{R.choice(['xyz', 'xyz', 'w'])}, {rgb(texels)}, {rgb(other)}")
    o = R.random()
    if o < 0.6:
        put(f"MUL{R.choice(['', '', '_SAT'])} {out}.{last}, {', '.join(R.sample([rgb(texels), rgb(texels + other * 2)], 2))}")
    elif o < 0.8:
        put(f"MOV {out}.{last}, {rgb(texels)}")
    else:
        put(f"MAD {out}.{last}, {rgb(texels)}, {rgb(other)}, {rgb(texels + other * 2)}")
    if R.random() < 0.2:
        put(f"KILL_IF {reg(texels + other + [out] * (out[0] == 'T'), R.choice([last[0], 'x']) * 4)}")
    put(f"MOV{R.choice(['', '', '_SAT'])} {out}.{m}, {reg(texels + other * 2, R.choice(['wwww', 'wwww', 'xxxx', 'xyzw']))}")
    if out[0] == "T":
        put("MOV OUT[0], TEMP[3]")
    put("END")
    imm = [[0.5, -1.0, 2.0, R.uniform(0, 1)], [0] * 4, [0] * 4, [0, 1, 2, 3]]
    return "\n".join(
        [f"DCL IN[{k}], GENERIC[{k}], PERSPECTIVE" for k in range(3)]
        + ["IMM[%d] FLT32 {%s}" % (k, ", ".join("%.4f" % x for x in v)) for k, v in enumerate(imm)]
        + L
    )


def rand_shader(R, folds=False):
    """a random program in TGSI text: every operation, partial writes, modifiers, nested branches, a loop now and then"""
    NT = 6
    n, L, depth, fresh = [0], [], 0, set()
    imm = [[R.choice([0.0, 1.0, 0.5, 2.0, -1.0, R.uniform(-2, 2)]) for _ in range(4)] for _ in range(3)]

    def put(t):
        L.append(f"  {n[0]}: {t}")
        n[0] += 1

    def sw(k=4):
        return "".join(R.choice("xyzw") for _ in range(k))

    def src():
        f = R.choices(
            [
                "TEMP[%d]" % R.randrange(NT),
                "IN[%d]" % R.randrange(3),
                "CONST[0][%d]" % R.randrange(4),
                "IMM[%d]" % R.randrange(3),
            ],
            [5, 2, 2, 2],
        )[0]
        t = f + "." + sw()
        if R.random() < 0.15:
            t = "|" + t + "|"
        return "-" + t if R.random() < 0.3 else t

    def mask():
        return "".join(c for c in "xyzw" if R.random() < 0.6) or "x"

    def some(k):
        for _ in range(k):
            if (
                folds and R.random() < 0.15
            ):  # a value, then a copy of it, and its register used again; in between now and then a use of either register, or a write
                r, q, e = R.sample(range(NT), 3)
                m = mask()
                v = lambda: "".join(R.choice(m) for _ in range(4))
                put(
                    R.choice(
                        [
                            f'{R.choice(["ADD", "MUL", "MIN", "DP3"])} TEMP[{r}].{m}, {src()}, {src()}',
                            f"RCP_SAT TEMP[{r}].{m}, {src()}",
                            f"TEX TEMP[{r}].{m}, {src()}, SAMP[{R.randrange(3)}], 2D",
                        ]
                    )
                )
                for x in (q, r):
                    if R.random() < 0.25:
                        put(f"ADD TEMP[{e}].{mask()}, TEMP[{x}].{sw()}, {src()}")
                if R.random() < 0.15:
                    put(f"MOV TEMP[{R.choice([q, r])}].{mask()}, {src()}")
                put(f'MOV{R.choice(["", "", "_SAT"])} TEMP[{q}].{mask()}, TEMP[{r}].{R.choice(["xyzw", v(), v()])}')
                if R.random() < 0.8:
                    put(f'MUL TEMP[{r}]{R.choice(["", "." + m])}, {src()}, {src()}')
                put(f"MAD TEMP[{e}].{mask()}, TEMP[{q}], {src()}, TEMP[{e}]")
            if folds and R.random() < 0.1:  # a square root, mostly of a square, something changed in between now and then
                q, r, e = R.sample(range(NT), 3)
                c, x, y = (R.choice("xyzw") for _ in range(3))
                v = lambda: f"{R.choice(['', '-'])}TEMP[{q}].{x * 4}"
                m = "".join(k for k in "xyzw" if k == y or R.random() < 0.3)
                put(f"MUL TEMP[{r}].{m}, {v()}, {v() if R.random() < 0.8 else src()}")
                if R.random() < 0.2:
                    put(f"MOV TEMP[{R.choice([q, r, e])}].{mask()}, {src()}")
                put(f"RSQ TEMP[{R.choice([r, e])}].{c}, {R.choice(['', '-'])}TEMP[{r}].{y * 4}")
                if R.random() < 0.2:
                    put(f"MOV TEMP[{R.choice([q, r])}].{mask()}, {src()}")
                put(f"RCP{R.choice(['', '_SAT'])} TEMP[{R.randrange(NT)}].{mask()}, TEMP[{R.choice([r, e])}].{c * 4}")
            if folds and R.random() < 0.08:  # (x * literal) * (y * uniform + uniform), or a selection between two such results
                r, q, e = R.sample(range(NT), 3)
                x, y = R.choice("xyzw"), R.choice("xyzw")
                uni = lambda: R.choice(["CONST[0][%d]" % R.randrange(4), "IMM[%d]" % R.randrange(3)]) + "." + R.choice("xyzw") * 4
                if R.random() < 0.5:
                    a = [f"{src()}", f"{R.choice(['', '-'])}IMM[{R.randrange(3)}].{sw()}"]
                    R.shuffle(a)
                    put(f"MUL TEMP[{r}].{x}, {a[0]}, {a[1]}")
                    put(f"MAD TEMP[{q}].{y}, {src()}, {uni()}, {R.choice(['', '-'])}{uni()}" if R.random() < 0.7 else f"MUL TEMP[{q}].{y}, {src()}, {uni()}")
                    if R.random() < 0.2:
                        put(f"MOV TEMP[{R.randrange(NT)}].{mask()}, {src()}")
                    put(f"MUL TEMP[{e}].{mask()}, {R.choice(['', '-'])}TEMP[{r}].{x * 4}, TEMP[{q}].{y * 4}")
                else:
                    o, a, b = R.choice(["MUL", "ADD", "MAX"]), src(), R.random() < 0.3
                    for t, c in ((r, x), (q, y)):
                        put(f"{o} TEMP[{t}].{c}, {a}, {uni()}")
                    if b:
                        put(f"FRC TEMP[{r}].{x}, TEMP[{r}].{x * 4}")
                        put(f"FRC TEMP[{q}].{y}, TEMP[{q}].{y * 4}")
                    put(f"CMP TEMP[{e}].{mask()}, {src()}, TEMP[{r}].{x * 4}, TEMP[{q}].{y * 4}")
            if folds and R.random() < 0.08:  # a pixel discarded by a comparison, or by its "not", its sources changed after it now and then
                r, c = R.randrange(NT), R.choice("xyzw")
                put(f'{R.choice(["SLT", "SGE"])} TEMP[{r}].{c}, {src()}, {src()}')
                if R.random() < 0.4:
                    put(f"SEQ TEMP[{R.choice([r, (r + 1) % NT])}].{c}, TEMP[{r}].{c * 4}, IMM[3].xxxx")
                    r = R.choice([r, r, (r + 1) % NT])
                if R.random() < 0.3:
                    put(f"MOV TEMP[{R.randrange(NT)}].{mask()}, {src()}")
                put(f"KILL_IF -TEMP[{r}].{c * 4}")
            d = "TEMP[%d].%s" % (R.randrange(NT), mask())
            sat = "_SAT" if R.random() < 0.2 else ""
            o = R.random()
            if o < 0.25:
                put(f"MOV{sat} {d}, {src()}")
            elif o < 0.5:
                put(
                    f"{R.choice(['ADD', 'MUL', 'MIN', 'MAX', 'SLT', 'SGE', 'SEQ', 'SNE', 'DP2', 'DP3', 'DP4'])}{sat} {d}, {src()}, {src()}"
                )
            elif o < 0.65:
                put(f"{R.choice(['MAD', 'CMP', 'LRP'])}{sat} {d}, {src()}, {src()}, {src()}")
            elif o < 0.78:
                put(
                    f"{R.choice(['FLR', 'FRC', 'CEIL', 'TRUNC', 'ROUND', 'SSG', 'SIN', 'COS', 'EX2'])}{sat} {d}, {src()}"
                )
            elif o < 0.84:
                put(f"{R.choice(['RCP', 'RSQ', 'SQRT', 'LG2'])}_SAT {d}, {src()}")
            elif o < 0.87:  # a coordinate worked out just before, with its sources changed in between now and then
                r, q = R.sample(range(NT), 2)
                put(f"{R.choice(['ADD', 'MUL'])} TEMP[{r}].xy, TEMP[{q}].{sw()}, {src()}")
                if R.random() < 0.6:
                    put(f"MOV TEMP[{q}].{mask()}, {src()}")
                put(f'TEX {d}, TEMP[{r}].{R.choice(["xyyy", "yxxx"])}, SAMP[{R.randrange(3)}], 2D')
            elif o < 0.9:
                put(f"TEX {d}, {src()}, SAMP[{R.randrange(3)}], 2D")
            elif (
                folds and o < 0.97
            ):  # a * (1 - b), with b changed in between now and then, and only a part of it worked out
                r, q = R.sample(range(NT), 2)
                one = "IMM[3].yyyy"
                b = R.choice(["", "-"]) + f"TEMP[{q}].{sw()}"
                put(
                    f"ADD{R.choice(['', '', '', '_SAT'])} TEMP[{r}].{R.choice(['xyzw', 'xyz', 'x', mask()])}, {', '.join(R.sample([one, b], 2))}"
                )
                if R.random() < 0.3:
                    put(f"MOV TEMP[{R.choice([q, r])}].{mask()}, {src()}")
                put(
                    f"MUL{sat} {d}, {', '.join(R.sample([R.choice(['', '-']) + f'TEMP[{r}].{R.choice([sw(), chr(120) * 4])}', src()], 2))}"
                )
            elif o < 0.91:
                put(f"KILL_IF {src()}")
            elif k < 8:
                put(f"MUL {d}, {src()}, {src()}")
            else:
                put(f"SLT TEMP[7].x, {src()}, {src()}")
                put("UIF TEMP[7].xxxx :0")
                some(R.randrange(1, 5))
                if R.random() < 0.5:
                    put("ELSE :0")
                    some(R.randrange(1, 5))
                put("ENDIF")

    for t in range(NT):
        put(
            f'MOV TEMP[{t}], {src().replace("TEMP", "IN").replace("IN[3]", "IN[0]").replace("IN[4]", "IN[1]").replace("IN[5]", "IN[2]")}'
        )
    some(R.randrange(8, 20))
    if R.random() < 0.3:
        put("MOV TEMP[8].x, IMM[3].xxxx")
        put("BGNLOOP :0")
        put(f'SGE TEMP[9].x, TEMP[8].xxxx, IMM[3].{R.choice("yzw") * 4}')
        put("UIF TEMP[9].xxxx :0")
        some(R.randrange(0, 3))
        put("BRK")
        put("ENDIF")
        some(R.randrange(1, 6))
        put("ADD TEMP[8].x, TEMP[8].xxxx, IMM[3].yyyy")
        put("ENDLOOP :0")
    if folds and R.random() < 0.7:  # the colour in two parts, one of them a copy
        m = R.choice(["xyz w", "w xyz", "xy zw", "yzw x", "xz yw"]).split()
        w = [
            f"{R.choice(['MUL', 'ADD', 'MIN'])}{R.choice(['', '_SAT'])} OUT[0].{m[0]}, {src()}, {src()}",
            f'MOV{R.choice(["", "", "", "_SAT"])} OUT[0].{m[1]}, {src()}',
        ]
        R.shuffle(w)
        put(w[0])
        if R.random() < 0.3:
            put(f"MOV TEMP[{R.randrange(NT)}].{mask()}, {src()}")
        put(w[1])
    else:
        (
            put(f"MOV_SAT OUT[0], {src()}")
            if R.random() < 0.5
            else (put(f"MUL_SAT OUT[0].xyz, {src()}, {src()}"), put(f"MOV_SAT OUT[0].w, {src()}"))
        )
    put("END")
    return "\n".join(
        [f"DCL IN[{k}], GENERIC[{k}], PERSPECTIVE" for k in range(3)]
        + ["IMM[%d] FLT32 {%s}" % (k, ", ".join("%.4f" % x for x in v)) for k, v in enumerate(imm + [[0, 1, 2, 3]])]
        + L
    )
