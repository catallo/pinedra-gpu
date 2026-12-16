#!/usr/bin/env python3
"""Run the random scenes of sim/es2_top on a MiSTer and compare the memory with the model's.

    run_es2.py HOST SEED...          HOST: an ssh target with key login; a core of the ES2 profile must be loaded

A scene's commands and memory are moved into the FPGA's half of the SDRAM, like run_ring.py does it for the GL core.
After the fence every word of the scene's 8 MB has to be what the model has there: targets, depth, and all around them.
"""
import gzip
import os
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")
sys.path[:0] = [HERE, os.path.join(ROOT, "sim", "core_ring"), os.path.join(ROOT, "model")]
import ring_scene as R  # noqa: E402
from pinedra.es2 import state as S  # noqa: E402
from pinedra.es2.commands import PACKET_WORDS  # noqa: E402
from run_frame import sh  # noqa: E402

LO, HI = 0x10000, 0x800000  # the scene's memory; below it are the control block and the fence
FENCE, VALUE = R.CTRL + 0x1000, 0x600D


def relocate(words):
    """The addresses in the packets, R.OFF up; the last fence's is where it belongs already."""
    out = list(words)
    i = 0
    while i < len(out):
        op = out[i] >> 24
        at = {0x02: [1, 3], 0x06: [1, 3], 0x07: [1], 0x08: [1]}.get(op, [])
        if op == 0x01 and out[i] & 0xFFFF in (S.SHADER_PROG, S.SHADER_UNI):
            at = [1]
        for k in at:
            if out[i + k] or k == 1:
                out[i + k] += R.OFF
        i += PACKET_WORDS[op]
    return out


def image(path):
    d = bytearray(HI)
    for line in open(path):
        struct.pack_into("<Q", d, int(line[:6], 16) * 8, int(line[6:], 16))
    return d


def run(host, seed, d):
    subprocess.run([sys.executable, os.path.join(ROOT, "sim", "es2_top", "gen.py"), str(seed)], cwd=d, check=True)
    ring = relocate([int(w, 16) for w in open(os.path.join(d, "ring.hex"))])
    before = image(os.path.join(d, "mem.hex"))
    want = bytearray(before)
    for line in open(os.path.join(d, "want.hex")):
        struct.pack_into("<Q", want, int(line[:6], 16) * 8, int(line[6:], 16))
    parts = [
        (R.OFF + LO, bytes(before[LO:])),
        (R.RING, struct.pack("<%dI" % len(ring), *ring)),
        (R.CTRL + 0x20, struct.pack("<4I", R.RING, 262144, R.HEAP, 32 << 20)),
        (FENCE, bytes(8)),
    ]
    blob = os.path.join(d, "es2.blob.gz")
    with gzip.open(blob, "wb", 1) as f:
        for at, data in parts:
            f.write(struct.pack("<II", at, len(data)) + data)
    subprocess.run(["scp", "-q", "-o", "BatchMode=yes", blob, "%s:/tmp/" % host], check=True)
    sh(host, "python3 /tmp/mister_mem.py load /tmp/es2.blob.gz")
    old = int(sh(host, "python3 /tmp/mister_mem.py peek 0x%x" % (R.CTRL + 0x30)), 16)
    epoch = (((old >> 20) & 0xFFF) % 0xFFF) + 1
    start = "python3 /tmp/mister_mem.py start 0x%x 0x%x 0x%x 10" % ((epoch << 20) | len(ring), FENCE, VALUE)
    r = subprocess.run(["ssh", "-o", "BatchMode=yes", host, start], capture_output=True, text=True)
    sh(host, "python3 /tmp/mister_mem.py read 0x%x %d /tmp/es2.raw && gzip -1f /tmp/es2.raw" % (R.OFF + LO, HI - LO))
    subprocess.run(["scp", "-q", "-o", "BatchMode=yes", "%s:/tmp/es2.raw.gz" % host, d], check=True)
    got = gzip.open(os.path.join(d, "es2.raw.gz")).read()
    bad = [LO + a for a in range(0, HI - LO, 8) if got[a:a + 8] != want[LO + a:LO + a + 8]]
    changed = sum(before[a:a + 8] != want[a:a + 8] for a in range(LO, HI, 8))
    print("seed %d: %d command words, %s; %d words to change, %d wrong%s"
          % (seed, len(ring), r.stdout.strip().replace("\n", ", "), changed, len(bad),
             " from %06x to %06x" % (bad[0], bad[-1]) if bad else ""), flush=True)
    return not bad and r.returncode == 0


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    host = sys.argv[1]
    subprocess.run(["scp", "-q", "-o", "BatchMode=yes", os.path.join(HERE, "mister_mem.py"), "%s:/tmp/" % host], check=True)
    ident = int(sh(host, "python3 /tmp/mister_mem.py peek 0x%x" % (R.CTRL + 0x10)), 16)
    if ident & 0xFFFFFFFF != 0x32534550:
        sys.exit("the core's identity is %016x, not that of the ES2 profile" % ident)
    with tempfile.TemporaryDirectory() as d:
        good = [run(host, int(s), d) for s in sys.argv[2:]]
    print("%d of %d scenes match the model" % (sum(good), len(good)))
    sys.exit(not all(good))


if __name__ == "__main__":
    main()
