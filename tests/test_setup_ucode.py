"""The setup unit's microcode (rtl/setup/setup_ucode.py), run in its
cycle-accurate executor, must produce exactly the planes and exponents of the
reference model's triangle setup (SPEC §9.3.5 - §9.3.7) for every program
variant: texture stages, polygon offset, flat shading, swapped and clipped
triangles."""

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "rtl", "setup"))
sys.path.insert(0, os.path.join(HERE, "..", "sim", "setup"))

import setup_ucode as U                 # noqa: E402
import vectors as V                     # noqa: E402

_PROGS = None
M64 = (1 << 64) - 1


def _progs():
    global _PROGS
    if _PROGS is None:
        _PROGS = U.build_all()
    return _PROGS


def _check(tri):
    rec, words = V.model_setup(tri)
    if rec is None:
        return False
    off = tri["regs"][0x04] != 0 or tri["regs"][0x05] != 0
    var = U.variant_index(0 in rec.tex, 1 in rec.tex, off)
    prog, nwords = _progs()[var]
    out, hdr, end = U.execute(prog, V.in_bank(tri, rec))
    exp = words
    for k in range(9, nwords):
        assert out.get(k) == exp[k] & M64, "variant %d word %d: got %r expected %#x" % (var, k, out.get(k), exp[k] & M64)
    for k in (1, 2):
        assert out.get(k) == ("hdr", k), "header word %d not written" % k
    # exponents as the header words 1 and 2 compose them
    e = {**hdr[1], **hdr[2]}
    ec = [ex for _, ex in rec.color]
    want = {U.E_W: rec.ew, U.E_R: ec[0], U.E_G: ec[1], U.E_B: ec[2], U.E_A: ec[3], U.E_FOG: rec.fog[1]}
    for stage in (0, 1):
        if stage in rec.tex:
            want[U.E_S0 + 2 * stage] = rec.tex[stage][2]
            want[U.E_T0 + 2 * stage] = rec.tex[stage][3]
    for k, v in want.items():
        assert e.get(k) == v, "E%d: got %r expected %d" % (k, e.get(k), v)
    return True


def test_programs_fit():
    progs = _progs()
    for v in range(8):
        words, _ = progs[v]
        assert len(words) <= 200


def test_random_triangles():
    rng = V.rngs(1)
    done = 0
    for _ in range(3000):
        if _check(V.random_triangle(rng)):
            done += 1
    assert done > 1000, done


def test_every_variant():
    rng = V.rngs(2)
    seen = set()
    n = 0
    while len(seen) < 8 or n < 400:
        tri = V.random_triangle(rng)
        rec, _ = V.model_setup(tri)
        if rec is None:
            continue
        off = tri["regs"][0x04] != 0 or tri["regs"][0x05] != 0
        seen.add(U.variant_index(0 in rec.tex, 1 in rec.tex, off))
        assert _check(tri)
        n += 1


def test_aux_scale_rounding_corner():
    """scale2 into the subnormal range: only an all-ones significand one exponent
    below the smallest normal survives (it rounds up to 2^-126)."""
    from pinedra import f32 as F
    for bits in (0x3F7FFFFF, 0x3F800000, 0xBF7FFFFF, 0x3FFFFFFF, 0x00800000, 0x3E800001):
        v = U.bits_f32(bits)
        for e in range(-3, 140):
            exp = F.scale2(v, -e)
            got = U.bits_f32(U.aux_scale(bits, e))
            assert got == exp, (hex(bits), e, got, exp)


def test_rom_is_current():
    """rtl/setup/setup_ucode.hex and setup_ucode_pkg.sv are generated; the checked-in
    copies must match the generator (run rtl/setup/setup_ucode.py after a change)."""
    import tempfile
    d = tempfile.mkdtemp()
    U.write_outputs(d)
    for name in ("setup_ucode.hex", "setup_ucode_pkg.sv"):
        new = open(os.path.join(d, name)).read()
        old = open(os.path.join(HERE, "..", "rtl", "setup", name)).read()
        assert new == old, "%s is stale: run python3 rtl/setup/setup_ucode.py" % name
