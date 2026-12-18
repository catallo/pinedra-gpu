#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""The ES2 driver's shader compiler (mf_compile.c, through mf_compile_test) against the model: each compiled fragment
program runs on the ES2 profile's Python model and its TGSI on a floating-point interpreter, and the two must agree.

    test_compiler.py RUN [FILE...] [--random=N] [--folds=N] [--dot] [--ones]

RUN starts mf_compile_test, for example build/host/mf_compile_test. FILE holds TGSI dumps, each from a line "FRAG" to
"END"; --random=N adds N generated programs, --folds=N others with a * (1 - b), a colour in two parts and pixels
discarded by comparisons. --dot lets the compiler use the dot product (a core of level 3). --ones makes some of each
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


def main():
    run = shlex.split(sys.argv[1])
    R = K.R = random.Random(1)
    T = {}
    tot = collections.Counter()
    for a in sys.argv[2:]:
        if a in ("--dot", "--ones"):
            continue
        if a.startswith("--random="):
            T.update({f"random {k}": K.rand_shader(R) for k in range(int(a[9:]))})
        elif a.startswith("--folds="):
            T.update({f"folds random {k}": K.rand_shader(R, True) for k in range(int(a[8:]))})
        else:
            T.update({f"{n or a} {k}": t for k, (n, t) in enumerate(K.dumps(a))})
    ones = [random.Random(k).randrange(1, 8) if "--ones" in sys.argv else 0 for k in range(len(T))]
    # immediates are declared in front of CONST etc. in the generated text: order does not matter to Mesa
    o = subprocess.run(
        run,
        input="DOT 1\n" * ("--dot" in sys.argv)
        + "".join(f"ONES {o}\nFRAG\n{declare(t).rstrip()}\n" for o, t in zip(ones, T.values())),
        capture_output=True,
        text=True,
    )
    L = o.stdout.splitlines()
    assert len(L) == len(T), (len(L), len(T), o.stderr[-500:])
    for (name, t), l, one in zip(T.items(), L, ones):
        f = l.split()
        if f[0] != "ok":
            tot[l[:46]] += 1
            print(name[:60], l) if "random" in name else None
            continue
        p = P()
        n, ns, p.regs = map(int, f[1:4])
        p.sh = tgsi.Shader(t)
        p.ins = [core.decode(int(x, 16)) for x in f[8 : 8 + n]]
        cls = {
            int(a): 1 if b == "POSITION" else 2 if b == "FACE" else 0
            for a, b in re.findall(r"DCL IN\[(\d+)\](?:\.\w+)?, (\w+)", t)
        }
        at = f.index("from")
        order = sorted(range(p.sh.inputs), key=lambda k: (cls[k], k))
        p.inputs = {order[-1] if x == "F" else order[int(x)]: r for r, x in enumerate(f[at + 1 :])}
        tot["inputs left out"] += p.sh.inputs - len(p.inputs)
        s = f[8 + n : at]
        p.consts = [
            [("i", float(x[1:])) if x[0] == "i" else ("c", *map(int, x[1:].split("."))) for x in s[4 * k : 4 * k + 4]]
            for k in range(ns)
        ]
        assert len(s) == 4 * ns
        a, bad, why = K.check(p, R, ones={k for x, k in enumerate(order) if one >> x & 1 and not cls.get(k)})
        tot["compiled"] += 1
        tot["pixels compared"] += a
        tot["pixels wrong"] += bad
        tot["instructions"] += n
        tot["past 8 registers"] += p.regs > 8  # half as many quads of it in the core
        if bad:
            tot["wrong"] += 1
            print(f"{name[:70]:70s} wrong {bad}/{a}")
    print(dict(tot))
    sys.exit(tot["wrong"] > 0)


if __name__ == "__main__":
    main()
