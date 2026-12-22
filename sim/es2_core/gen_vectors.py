"""Random programs and quads for rtl/es2/sh_core.sv: gen_vectors.py FOLDER SEED

Writes the program, uniforms, configuration, inputs and expected outputs as hex files into FOLDER."""

import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.es2 import core
from pinedra.es2.core import ALU, BRK, END, ENDLOOP, KILL, LOOP, SCL, TEX, ins, src

OUT = sys.argv[1]
R = random.Random(int(sys.argv[2]))
REGS = 16  # of the program being made
QUADS = 400
MASKS = R.choice([list(range(1, 16)), [1, 2, 4, 8, 3, 6, 9, 12, 7], [1, 2, 4, 8]])  # few written: narrow instructions


def value():
    if R.random() < 0.08:
        return R.choice([0, 0x3F0000, 0xBF0000, 0x3E0000, 0x7FFFFF, 0x400000])
    return R.getrandbits(1) << 23 | R.randint(56, 66) << 16 | R.getrandbits(16)


def vector():
    return [value() for _ in range(4)]


def source():
    swizzle = [R.randrange(4) for _ in range(4)]
    return src(R.randrange(REGS), swizzle, R.random() < 0.25, R.random() < 0.3, R.random() < 0.2)


def instruction(kind=None):
    if kind is None:
        kind = R.choices([ALU, SCL, TEX, KILL], [60, 25, 18, 4])[0]
    if kind == SCL:
        op = R.choice([0, 1, 2, 3, 4, 5, 6, 7, 7])
    else:
        op = R.choice([4, 5]) if kind in (KILL, BRK) else R.choice([0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7])
    return ins(
        kind,
        op,
        dst=R.randrange(REGS),
        a=source(),
        b=source(),
        c=source(),
        u=R.randrange(64),
        sat=kind == END or R.random() < 0.2,
        wmask=R.choice(MASKS) if kind == ALU else R.randrange(1, 16),
        samp=R.randrange(8),
        one=R.random() < 0.2,
        bias=kind == TEX and R.random() < 0.3,
    )


def program():
    p = [instruction() for _ in range(R.randrange(0, 8))]
    for _ in range(R.choice([0, 0, 1, 1, 2])):
        body = [instruction() for _ in range(R.randrange(0, 5))]
        for _ in range(R.choice([0, 1, 1, 2])):
            body.insert(R.randrange(len(body) + 1), instruction(BRK))
        p += [ins(LOOP, u=R.randrange(1, 6))] + body + [ins(ENDLOOP)]
        p += [instruction() for _ in range(R.randrange(0, 5))]
    for op in (core.DDX, core.DDY, core.DP3):  # all in every program, and often one more whose result the colour depends on
        i = instruction(SCL)
        i['op'] = op
        p.insert(R.randrange(len(p) + 1), i)
    end = instruction(END)
    if R.random() < 0.7:
        i = instruction(SCL)
        i.update(op=R.choice([core.DDX, core.DDY, core.DP3]), wmask=15, sat=False)
        p.append(i)
        end['a'] = src(i['dst'], [R.randrange(4) for _ in range(4)], neg=R.random() < 0.5)
    if R.random() < 0.5:  # r, g and b are one: a narrow END
        end['wmask'] = 9
        for k in 'abc':
            un, reg, sw, ng, ab = end[k]
            end[k] = (un, reg, (sw[0],) * 3 + (sw[3],), ng, ab)
    return p + [end]


def texture(slot):
    """The bench's texture unit: texels are a hash of the request"""

    def rows(samp, coords, bias):
        texels = []
        for x, y, z, w in coords:
            h = ((x << 8 | z & 255) * 0x9E3779B1 ^ (y << 8 | z >> 8 & 255) * 0x85EBCA6B ^ (w << 8 | z >> 16) * 0xC2B2AE35)
            h = h + bias * 32 + samp * 4 + slot & 0xFFFFFFFF
            h ^= h >> 15
            texels.append([h >> 8 * k & 255 for k in range(4)])
        return texels

    return rows


def pack(v, bits=24):
    return sum(x << bits * k for k, x in enumerate(v))


def write(name, digits, words):
    with open(os.path.join(OUT, name), "w") as f:
        f.writelines("%0*x\n" % (digits, w) for w in words)


memory, slots, at = [ins(END)] * 1024, [], 0
only_half = R.random() < 0.3
for _ in range(4):
    REGS = R.choice([2, 3, 5, 8] if only_half else [2, 3, 5, 8, 9, 16])
    p = program()
    at += R.randrange(0, 50)
    memory[at : at + len(p)] = p
    half = REGS <= 8 and (only_half or R.random() < 0.8)  # the core may be told, and then a quad takes half the space
    first = core.mark(p)
    if R.random() < 0.1:  # a driver that does not know them
        first = False
        for i in p:
            i['nn'] = False
    slots.append((at, R.randrange(0, 192), REGS, half, first))
    at += len(p)
uniforms = [vector() for _ in range(256)]

inputs, expected, steps = [], [], 0
for _ in range(QUADS):
    slot, coverage = R.randrange(4), R.randrange(1, 16)
    start, first, count, _, _ = slots[slot]
    regs = [[vector() for _ in range(count)] for _ in range(4)]
    writes = [(row, r) for r in range(count) for row in range(2)]
    R.shuffle(writes)
    for n, (row, r) in enumerate(writes):
        last = n == len(writes) - 1
        # the coverage counts with the last write only
        head = ((last << 2 | slot) << 4 | (coverage if last else R.randrange(16))) << 5 | row << 4 | r
        inputs.append(head << 192 | pack(regs[2 * row + 1][r]) << 96 | pack(regs[2 * row][r]))
    covered = [coverage >> p & 1 for p in range(4)]
    alive, colours, n = core.quad(memory, start, uniforms, first, regs, covered, texture(slot), full=True)
    steps += n
    for row in range(2):
        left, right = 2 * row, 2 * row + 1
        head = row << 2 | bool(alive[right]) << 1 | bool(alive[left])
        expected.append(head << 64 | pack(colours[right], 8) << 32 | pack(colours[left], 8))

write("prog.hex", 19, map(core.encode, memory))
write("uni.hex", 24, map(pack, uniforms))
write("cfg.hex", 5, [nn << 19 | half << 18 | start << 8 | first for start, first, _, half, nn in slots])
write("in.hex", 51, inputs)
write("exp.hex", 17, expected)
write("count.hex", 8, [len(inputs), len(expected), steps])
