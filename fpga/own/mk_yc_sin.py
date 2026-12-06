#!/usr/bin/env python3
"""mk_yc_sin.py OUT - the quarter wave of the colour carrier's sine, the content of the two
memory blocks in fpga/own/yc_enc.sv (yc_sin_rom): 1024 words of 10 bits, word i =
round(1023 * sin((i + 1/2) * pi / 2048)). The half step makes the wave's mirror image the
address with every bit turned round. An OUT ending in .mif is the memory initialization file
Quartus reads (fpga/own/build.sh makes yc_sin.mif before a compile, as it makes cfgstr.mif);
one ending in .hex has the same words one a line for $readmemh (the simulation; the benches'
Makefiles make it). sim/own_yc compares every word with the formula."""
import math
import sys

WORDS = 1024
FULL = 1023


def table():
    return [int(math.floor(FULL * math.sin((i + 0.5) * math.pi / (2 * WORDS)) + 0.5)) for i in range(WORDS)]


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    out = sys.argv[1]
    t = table()
    assert min(t) >= 0 and max(t) == FULL
    with open(out, 'w') as f:
        if out.endswith('.hex'):
            f.writelines('%03x\n' % v for v in t)
        else:
            f.write('WIDTH=10;\nDEPTH=%d;\nADDRESS_RADIX=HEX;\nDATA_RADIX=HEX;\nCONTENT BEGIN\n' % WORDS)
            f.writelines('%x : %03x;\n' % (i, v) for i, v in enumerate(t))
            f.write('END;\n')


if __name__ == '__main__':
    main()
