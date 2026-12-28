"""Command rings for tb_es2_cmd.sv: gen.py SEED

For each core (gl, es2): NAME.hex, a ring of 32-bit words; NAME_draws.hex, the draws that must come out of it, with
the index of their state snapshot and the state that setup takes; NAME_desc.hex, what each frame's descriptor must
say of the target (words 1 and 2, the depth's address); NAME_state.hex, the snapshots of the last frame,
of 32 words or, for es2, 64, and one of the reset state. info.txt has for each core the number of words, packets, draws and snapshots.
The last draw and snapshot are those of a second session, which the bench writes: one draw without any state."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra import state as gl_state
from pinedra.es2 import state
from pinedra.es2.commands import OP_DRAW, OP_SET_CLEAR_MAP, OP_SET_DEPTH, OP_VERTS, PACKET_WORDS, CommandWriter, header

R = random.Random(int(sys.argv[1]))
FENCE = 0x31001000
VERTS = []  # the words of each and VARYING_SIZE, the last first
SETUP = [state.SCISSOR_MIN, state.SCISSOR_MAX, state.CULL, state.POLY_OFFSET_FACTOR, state.POLY_OFFSET_UNITS]


class Words:
    """A texture descriptor of given words"""

    def __init__(self, words):
        self.words = words

    def to_words(self):
        return self.words


def depth_address(es2):
    """For the profile's core mostly addresses that look like a packet. The GL core does not know SET_DEPTH: it takes
    the header as a packet of one word, and then the address, here always a NOP, as another"""
    top = R.choice([R.randrange(1, 10), R.randrange(256)]) if es2 else 0
    return top << 24 | R.getrandbits(18) << 6


def register():
    """Any register number: the GL core's, the profile's, and some that neither has"""
    return R.choice([R.randrange(0x20), R.randrange(0x40, 0x48), R.randrange(0x20, 0x60), R.getrandbits(16)])


class State:
    """What the core keeps: a snapshot's 64 or 128 words of 32 bits"""

    def __init__(self, es2):
        self.es2 = es2
        self.words = [0] * (128 if es2 else 64)
        for i, v in (state if es2 else gl_state).RESET_VALUES.items():
            self.words[self.place(i)] = v
        # the GL core's registers that the profile reserves keep the GL core's reset values
        for i in set(gl_state.RESET_VALUES) - set(state.RESET_VALUES):
            self.words[i] = gl_state.RESET_VALUES[i]

    def place(self, register):
        if register < 0x20:
            return register
        return 48 + register - 0x40 if self.es2 and 0x40 <= register < state.NUM_REGS else None


def ring(es2):
    w, draws, snaps, s, dirty = CommandWriter(), [], [], State(es2), True
    descs, depth, cmap = [], 0, (0, 0)  # the clear map: word 1 (address, FORGET), colour
    w.set_fb(0x20000000, 64, 64, 256)
    for n in range(700):
        k = R.randrange(10)
        if k < 2:
            depth = depth_address(es2)
            w.words += [header(OP_SET_DEPTH, R.randrange(256), R.randrange(65536)), depth]
        elif k < 5:
            r, v = register(), R.getrandbits(32)
            w.set_reg(r, v)
            if s.place(r) is not None:
                s.words[s.place(r)], dirty = v, True
        elif k < 8:
            if dirty:
                snaps.append(list(s.words))
                dirty = False
            a, count, i = R.getrandbits(32), R.randrange(1, 1 << 32), R.getrandbits(32)
            # field A: the number of varyings, whose components the core adds up; the GL core's vertex format
            nv = R.randrange(9) if es2 else R.randrange(2)
            size = s.words[s.place(state.VARYING_SIZE)] if es2 else 0
            comps = sum((size >> 2 * v & 3) + 1 for v in range(nv)) if es2 else nv
            w.words += [header(OP_DRAW, 0x10 + nv if es2 else nv), a, count, i]
            draws.append([a, count, i, comps << 16 | len(snaps) - 1] + [s.words[x] for x in SETUP])
        elif k == 8 and es2 and R.random() < 0.4:  # the clear map (ES2 §7); SET_FB drops it
            if R.random() < 0.3:
                w.set_fb(0x20000000, 64, 64, 256)
                cmap = 0, cmap[1]
            else:
                cmap = R.getrandbits(29) << 3 | R.randrange(2), R.getrandbits(32)
                w.words += [header(OP_SET_CLEAR_MAP, R.randrange(256), R.randrange(65536)), *cmap]
        elif k == 8 and es2 and R.random() < 0.5:  # one of no vertices is only counted
            p = [header(OP_VERTS, R.randrange(256), R.randrange(65536))] + [R.getrandbits(32) for _ in range(5)] + [R.choice([0, 1, R.getrandbits(17)])]
            w.words += p
            if p[6]:
                VERTS.append([s.words[s.place(state.VARYING_SIZE)] & 0xFFFF] + p[::-1])
        elif k == 8:
            unit, words = R.randrange(8 if es2 else 2), [R.getrandbits(32) for _ in range(8)]
            at = 32 + 8 * unit if unit < 2 else 48 + 8 * unit
            w.bind_texture(unit, Words(words))
            s.words[at : at + 8], dirty = words, True
        elif R.random() < 0.3 and n < 400:
            flags = R.randrange(16)
            w.frame_end(flags)
            flags = (flags & 3) << 1 | (flags >> 2) << 3 if es2 else (flags & 3) << 1
            descs.append((*cmap[::-1], depth if es2 else 0, flags, 256, 64 << 16 | 64, 0x20000000))
            cmap = cmap[0] & ~1, cmap[1]  # FORGET is for one frame
            snaps, dirty = [], True
        else:
            w.nop()
    w.fence(FENCE, 0x600D)
    n = i = 0
    while i < len(w.words):
        op = w.words[i] >> 24
        i += PACKET_WORDS[op]
        n += 1 if es2 or op != OP_SET_DEPTH else 2
    return w.words, n, draws, snaps, descs


def write(name, lines):
    with open(name, "w") as f:
        f.writelines("".join("%08x" % x for x in line) + "\n" for line in lines)


with open("info.txt", "w") as info:
    for name in ("gl", "es2"):
        words, packets, draws, snaps, descs = ring(name == "es2")
        fresh = State(name == "es2").words
        draws.append([1, 2, 3, 8 << 16 if name == "es2" else 0] + [fresh[x] for x in SETUP])
        write(name + ".hex", ([x] for x in words))
        write(name + "_draws.hex", draws)
        write(name + "_desc.hex", descs)
        write(name + "_state.hex", ((s[i + 1], s[i]) for s in snaps + [fresh] for i in range(0, len(s), 2)))
        info.write("%d %d %d %d %d\n" % (len(words), packets, len(draws), len(snaps), len(descs)))
    write("es2_verts.hex", VERTS)
    info.write("%d\n" % len(VERTS))
