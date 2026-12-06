#!/usr/bin/env python3
"""Compares the bins the hardware wrote (dump.txt from tb_core_ring) with the
reference model's bins of the same frame, record by record.

    check.py scene           a golden scene (gen.py)
    check.py bins.pickle     a game frame (gen_trace_ring.py)
"""
import pickle
import struct
import sys
import ring_scene as R
from pinedra.hwimage import decode_image          # noqa: E402
from pinedra.setup import SetupRecord             # noqa: E402


class Sparse:
    def __init__(self, words):
        self.w = words

    def read(self, addr, n):
        out = bytearray()
        a = addr & ~7
        while a < addr + n:
            out += struct.pack("<Q", self.w.get(a // 8, 0))
            a += 8
        s = addr - (addr & ~7)
        return bytes(out[s:s + n])


def plane(p):
    return (p.c0, p.c1, p.c2)


def rec_key(r):
    if not isinstance(r, SetupRecord):
        return ("clear", r.mask)
    k = ("tri", tuple(r.er), tuple(r.dedx), tuple(r.dedy), tuple(bool(t) for t in r.top_left), r.bbox,
         plane(r.z), plane(r.w), r.ew, tuple((plane(p), e) for p, e in r.color), (plane(r.fog[0]), r.fog[1]))
    for s in (0, 1):
        if s in r.tex:
            ps, pt, es, et = r.tex[s]
            k += ((s, plane(ps), plane(pt), es, et),)
    return k


def bin_keys(bins, reloc=None):
    """{tile: [(record key, registers, texture descriptor words)]}; reloc moves the
    model's texture and palette addresses to where the hardware has them."""
    out = {}
    for t, recs in bins.items():
        keys = []
        for r in recs:
            tex = []
            for d in (r.state.tex or (None, None)):
                w = list(d.to_words()) if d else [0] * 8
                if d and reloc:
                    w[0] = reloc(w[0])
                    if w[2]:
                        w[2] = reloc(w[2])
                tex.append(tuple(w))
            keys.append((rec_key(r), tuple(r.state.regs), tuple(tex)))
        out[t] = keys
    return out


def main():
    """check.py scene, or check.py bins.pickle (a game frame from gen_trace_ring.py)"""
    name = sys.argv[1]
    words = {}
    for line in open("dump.txt"):
        a, v = line.split()
        words[int(a, 16)] = int(v, 16)
    if name.endswith(".pickle"):
        with open(name, "rb") as f:
            mkeys = pickle.load(f)
        errors = compare(name, words, mkeys)
    else:
        errors = check(name, words)
    sys.exit(0 if errors == 0 else 1)


def check(name, words):
    """words: {64-bit word address: value} of the memory after the frame. Returns the error count."""
    cap = R.capture(name)
    return compare(name, words, bin_keys(cap["bins"], lambda a: a + R.OFF))


def compare(name, words, mkeys):
    """The hardware bins in `words` against the model's bin keys; returns the error count."""
    hw_bins, fb = decode_image(Sparse(words), R.CTRL + 0x180)
    hkeys = bin_keys(hw_bins)
    errors = 0
    if set(hkeys) != set(mkeys):
        print("ERROR: tiles differ: hardware %d, model %d" % (len(hkeys), len(mkeys)))
        errors += 1
    nrec = 0
    for t in sorted(set(hkeys) & set(mkeys)):
        a, b = hkeys[t], mkeys[t]
        if len(a) != len(b):
            print("ERROR: tile %s: %d records, model %d" % (t, len(a), len(b)))
            errors += 1
            continue
        for i, ((ka, ra, ta), (kb, rb, tb)) in enumerate(zip(a, b)):
            nrec += 1
            if ka != kb:
                if errors < 10:
                    print("ERROR: tile %s record %d differs:\n  hw    %s\n  model %s" % (t, i, ka, kb))
                errors += 1
                continue
            if ra != rb:
                if errors < 10:
                    print("ERROR: tile %s record %d: registers differ" % (t, i))
                errors += 1
            for s in (0, 1):
                if ta[s] != tb[s]:
                    if errors < 10:
                        print("ERROR: tile %s record %d: texture %d descriptor %s, model %s" % (t, i, s, ta[s], tb[s]))
                    errors += 1
    print("%s: %d tiles, %d record references compared, %d errors" % (name, len(hkeys), nrec, errors))
    print("BINS PASS" if errors == 0 else "BINS FAIL")
    return errors


if __name__ == "__main__":
    main()
