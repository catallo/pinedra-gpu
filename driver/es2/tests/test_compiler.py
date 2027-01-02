#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""The ES2 driver's shader compiler (mf_compile.c, through mf_compile_test) against the model: each compiled fragment
program runs on the ES2 profile's Python model and its TGSI on a floating-point interpreter, and the two must agree.

    test_compiler.py RUN [FILE...] [--random=N] [--folds=N] [--products=N] [--dot] [--ones] [--early] [--narrow]
        [--grey] [--pack] [--link] [--alpha]

RUN starts mf_compile_test, for example build/host/mf_compile_test. FILE holds TGSI dumps, each from a line "FRAG" to
"END"; --random=N adds N generated programs, --folds=N others with a * (1 - b), a colour in two parts and pixels
discarded by comparisons, --products=N others with texels times a colour and the alpha from somewhere else. --dot lets
the compiler use the dot product (a core of level 3). --early lets it have texels fetched before the program (level 7).
--narrow is for a core of level 8: the fraction, and the marks of instructions
that take one clock a quad, which must be the model's (core.mark). --grey is for one of level 10: with that of an END
whose r, g and b are one. --link gives varyings equal and constant components
(mf_key.link). --alpha: some programs have samplers whose texels all have alpha 1 (mf_key.full), and of some nothing uses
the colour's alpha (mf_key.no_alpha). What mf_links() says of each program's colour must hold. --ones makes some of each
program's varyings 1 and tells the compiler (mf_key.ones). Ends with status 1 when a program computes a wrong pixel."""

import collections, os, random, re, shlex, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "../../../model"))
import shaders as K, tgsi
from pinedra.es2 import core


def declare(t):
    if "DCL OUT" in t:
        return t
    n = max([int(x) for x in re.findall(r"TEMP\[(\d+)\]", t)] + [0])
    return (
        f"DCL OUT[0], COLOR\nDCL CONST[0][0..15]\nDCL TEMP[0..{n}]\n"
        + "".join(f"DCL SAMP[{k}]\nDCL SVIEW[{k}], 2D, FLOAT\n" for k in range(3))
        + t
    )


class P:
    pass


def own_inputs(t, R):
    """Some of a generated program's texture reads at inputs of their own, up to three"""
    inputs = [int(x) for x in re.findall(r"DCL IN\[(\d+)\]", t)]
    more = []

    def one(m):
        if len(more) == 3 or R.random() < 0.3:
            return m[0]
        more.append(max(inputs + [-1]) + 1 + len(more))
        return f"{m[1]}IN[{more[-1]}].xyyy, SAMP["

    t = re.sub(r"(\bTEX [^,]+, )[^,]+, SAMP\[", one, t)
    dcl = "".join(f"DCL IN[{k}], GENERIC[{20 + k}], PERSPECTIVE\n" for k in more)
    return re.sub(r"(?m)^(?=DCL IN)", dcl, t, count=1) if inputs else t


def main():
    run = shlex.split(sys.argv[1])
    R = K.R = random.Random(1)
    T = {}
    tot = collections.Counter()
    for a in sys.argv[2:]:
        if a in ("--dot", "--ones", "--early", "--narrow", "--grey", "--pack", "--link", "--alpha"):
            continue
        if a.startswith("--random="):
            T.update({f"random {k}": K.rand_shader(R) for k in range(int(a[9:]))})
        elif a.startswith("--products="):
            T.update({f"products random {k}": K.product_shader(R) for k in range(int(a[11:]))})
        elif a.startswith("--folds="):
            T.update({f"folds random {k}": K.rand_shader(R, True) for k in range(int(a[8:]))})
        else:
            T.update({f"{n or a} {k}": t for k, (n, t) in enumerate(K.dumps(a))})
    if "--early" in sys.argv:
        T = {n: own_inputs(t, R) if "random" in n and "DCL IN" in t else t for n, t in T.items()}
    ones = [random.Random(k).randrange(1, 8) if "--ones" in sys.argv else 0 for k in range(len(T))]
    alpha = [(0, 0)] * len(T)  # mf_key.full, mf_key.no_alpha
    if "--alpha" in sys.argv:
        alpha = [random.Random(k).choice([(0, 0), (7, 0), (5, 0), (0, 1), (3, 1)]) for k in range(len(T))]
    links = [{}] * len(T)
    if "--link" in sys.argv:
        L = [random.Random(k) for k in range(len(T))]
        links = [{k: r.choice([0o1110, 0o5110, 0o5000, 0o5144, 0o4000, 0o3010, 0o0100, 0o5555, 0]) for k in range(8)} for r in L]
    # immediates are declared in front of CONST etc. in the generated text: order does not matter to Mesa
    o = subprocess.run(
        run,
        input="DOT 1\n" * ("--dot" in sys.argv)
        + "EARLY 1\n" * ("--early" in sys.argv)
        + ("NARROW 2\n" if "--grey" in sys.argv else "NARROW 1\n" * ("--narrow" in sys.argv))
        + "PACK 1\n" * ("--pack" in sys.argv)
        + "".join(
            f"FULL {a[0]}\nNOALPHA {a[1]}\nONES {o}\nLINK {' '.join('%x' % l.get(k, 0) for k in range(8))}\n"
            f"FRAG\n{declare(t).rstrip()}\n"
            for a, o, l, t in zip(alpha, ones, links, T.values())
        ),
        capture_output=True,
        text=True,
    )
    L = o.stdout.splitlines()
    assert len(L) == len(T), (len(L), len(T), o.stderr[-500:])
    for (name, t), l, one, link, (full, no_alpha) in zip(T.items(), L, ones, links, alpha):
        f = l.split()
        if f[0] != "ok":
            tot[l[:46]] += 1
            print(name[:60], l) if "random" in name else None
            continue
        p = P()
        p.full, p.no_alpha = full, no_alpha
        n, ns, p.regs = map(int, f[1:4])
        p.sh = tgsi.Shader(t)
        p.ins = [core.decode(int(x, 16)) for x in f[8 : 8 + n]]
        cls = {
            int(a): 1 if b == "POSITION" else 2 if b == "FACE" else 0
            for a, b in re.findall(r"DCL IN\[(\d+)\](?:\.\w+)?, (\w+)", t)
        }
        at = f.index("from")
        order = sorted(range(p.sh.inputs), key=lambda k: (cls[k], k))
        v = [x for x in f[at + 1 :] if x[0] not in "ENL"]
        # each register's components: (input, component)
        p.inputs = {
            r: [(order[int(x[k])], int(x[k + 1])) for k in range(1, len(x), 2)]
            if x[0] == ":"
            else [(order[-1] if x == "F" else order[int(x)], c) for c in range(4)]
            for r, x in enumerate(v)
        }
        p.claims = int(([x[1:] for x in f[at + 1 :] if x[0] == "L"] + ["0"])[0], 16)
        tot["components sent"] += sum(len(x) // 2 for x in v if x[0] == ":")
        tot["colours with equal components"] += p.claims != 0
        e = [int(x[1:]) for x in f[at + 1 :] if x[0] == "E"]
        p.early = [(x & 7, x >> 3 & 7, len(v) + (x >> 8) if x >> 7 & 1 else x & 7) for x in e]
        tot["varyings that stay"] += sum(x >> 7 & 1 for x in e)
        tot["registers of inputs"] += len(v)
        tot["texels before the program"] += len(p.early)
        tot["inputs left out"] += p.sh.inputs - len({k for x in p.inputs.values() for k, _ in x})
        s = f[8 + n : at]
        p.consts = [
            [
                ("i", float(x[1:])) if x[0] == "i" else ("c", *map(int, x[1:].split("*")[0].split(".")), float(x.split("*")[1]))
                for x in s[4 * k : 4 * k + 4]
            ]
            for k in range(ns)
        ]
        assert len(s) == 4 * ns
        by = {k: link.get(x, 0) for x, k in enumerate(order) if not cls.get(k)}
        a, bad, why = K.check(p, R, links=by, ones={k for x, k in enumerate(order) if one >> x & 1 and not cls.get(k)})
        tot["compiled"] += 1
        tot["pixels compared"] += a
        tot["pixels wrong"] += bad
        tot["instructions"] += n
        marked = [dict(i) for i in p.ins]
        first = core.mark(marked)
        if "--narrow" in sys.argv or "--grey" in sys.argv:
            assert marked == p.ins and first == ("N" in f[at + 1 :]), name
        tot["of one clock"] += sum(map(core.narrow, p.ins))
        tot["past 8 registers"] += p.regs > 8  # half as many quads of it in the core
        if bad:
            tot["wrong"] += 1
            print(f"{name[:70]:70s} wrong {bad}/{a} {why}")
    print(dict(tot))
    sys.exit(tot["wrong"] > 0)


if __name__ == "__main__":
    main()
