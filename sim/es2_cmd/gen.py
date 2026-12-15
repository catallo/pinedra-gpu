"""Command rings for tb_es2_cmd.sv: gen.py SEED

Writes es2.hex and gl.hex, rings of 32-bit words, es2_draws.hex and gl_draws.hex, the draws that must come out of
them, and info.txt: for each ring its words, packets and draws."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model"))
from pinedra.es2.commands import OP_SET_DEPTH, PACKET_WORDS, CommandWriter, header

R = random.Random(int(sys.argv[1]))
FENCE = 0x31001000


class Words:
    """A texture descriptor of random words"""

    def to_words(self):
        return [R.getrandbits(32) for _ in range(8)]


def depth_address(es2):
    """For the profile's core mostly addresses that look like a packet. The GL core does not know SET_DEPTH: it takes
    the header as a packet of one word, and then the address, here always a NOP, as another"""
    top = R.choice([R.randrange(1, 10), R.randrange(256)]) if es2 else 0
    return top << 24 | R.getrandbits(18) << 6


def ring(es2):
    w, draws = CommandWriter(), []
    w.set_fb(0x20000000, 64, 64, 256)
    for _ in range(600):
        k = R.randrange(10)
        if k < 3:
            w.words += [header(OP_SET_DEPTH, R.randrange(256), R.randrange(65536)), depth_address(es2)]
        elif k < 5:
            w.set_reg(R.randrange(0x20), R.getrandbits(32))
        elif k < 8:
            draws.append((R.getrandbits(32), R.randrange(1, 1 << 32), R.getrandbits(32)))
            w.draw(*draws[-1][:2], 0, draws[-1][2])
        elif k == 8:
            w.bind_texture(R.randrange(2), Words())
        elif R.random() < 0.3:
            w.frame_end()
        else:
            w.nop()
    w.fence(FENCE, 0x600D)
    n = i = 0
    while i < len(w.words):
        op = w.words[i] >> 24
        i += PACKET_WORDS[op]
        n += 1 if es2 or op != OP_SET_DEPTH else 2
    return w.words, n, draws


with open("info.txt", "w") as info:
    for name in ("gl", "es2"):
        words, packets, draws = ring(name == "es2")
        with open(name + ".hex", "w") as f:
            f.writelines("%08x\n" % x for x in words)
        with open(name + "_draws.hex", "w") as f:
            f.writelines("%08x%08x%08x\n" % d for d in draws)
        info.write("%d %d %d\n" % (len(words), packets, len(draws)))
