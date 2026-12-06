#!/usr/bin/env python3
"""Microcode for the triangle setup unit's binary32 part (SPEC §9.3.5 - §9.3.7;
TIMING.md §3.2).

The setup unit computes the attribute planes of a triangle with one shared
binary32 multiplier (5 stages), one adder (7 stages) and an auxiliary unit
(exponent of a group maximum, exact power-of-two scaling, magnitude
maximum). A float-to-integer quantizer behind the multiplier and the adder
writes plane coefficients straight into the record buffer. Nothing is
decided at run time: this script schedules every operation of the SPEC's
plane formulas statically, cycle by cycle, for each of the eight program
variants (texture stage 0 on/off, stage 1 on/off, polygon offset on/off),
allocates the register-file entries, and writes the ROM the RTL executes.

The same script holds a cycle-accurate executor of the encoded programs:
it reads register-file entries at the edges the hardware reads them and
sees a write only after its write edge. tests/test_setup_ucode.py runs it
against model/pinedra/setup.py, so a wrong latency, a register reused too
early or a reordered operation shows up in Python before any RTL runs.

Register files (one M10K copy per read port; the program addresses them as
bank + index):
  bank 0 IN: values the integer front end loads, double-buffered per
             triangle (layout IN_* below; the hardware swaps the vertex 1
             and vertex 2 regions when the triangle was reordered, §9.3.1)
  bank 1 M:  multiplier results
  bank 2 A:  adder and auxiliary-unit results

Usage: setup_ucode.py [outdir]   writes setup_ucode.hex and setup_ucode_pkg.sv
"""

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "model"))

from pinedra import f32 as F            # noqa: E402

# ---------------------------------------------------------------------------
# Timing of the RTL (rtl/setup/setup_fp.sv). An instruction is "issued" in
# the cycle it sits in the instruction register. Its register-file reads are
# sampled at the end of that cycle (the read edge = the issue cycle number);
# the operands reach the unit two cycles later. A write lands at the end of
# cycle `issue + LW_*`; a read sees it iff its read edge is later.
# ---------------------------------------------------------------------------
LW_MUL = 8          # 2 read + 1 operand register + 5 multiplier stages
LW_ADD = 10         # ... + 7 adder stages
LW_AUX = 5          # ... + 2 auxiliary stages (SCALE, ACC_LAST_V result)
LE_AUX = 4          # ACC_LAST_E writes its E register at the end of issue + 4
LR_E = 3            # SCALE reads its E register at the end of issue + 3
LQ = 3              # quantizer stages after a result appears (mul: issue + 8)
LR_HDR = 1          # a header write composes its word at the end of issue + 1
LW_HDR = 3          # ... and writes it into the record buffer at the end of issue + 3
REC_MUL = LW_MUL + LQ
REC_ADD = LW_ADD + LQ

BANK_IN, BANK_M, BANK_A = 0, 1, 2
NREG = 64

# IN bank layout (per half)
IN_P, IN_Q, IN_Z, IN_RHW, IN_R, IN_G, IN_B, IN_A, IN_FOG, IN_S0, IN_T0, IN_S1, IN_T1 = range(13)
IN_VSTRIDE = 16
IN_INV, IN_POF, IN_POU, IN_ONE, IN_SIXTEEN = 48, 49, 50, 51, 52

# E registers of the auxiliary unit (record fields of SPEC §9.3.5, doc/CORE.md §3.2)
E_W, E_R, E_G, E_B, E_A, E_FOG, E_S0, E_T0, E_S1, E_T1 = range(10)

# auxiliary unit operations
X_NOP, X_ACC_FIRST, X_ACC, X_ACC_LAST_E, X_ACC_LAST_V, X_SCALE = range(6)

# quantizer classes (SPEC §9.3.7): fraction bits 8, 31, and 17 for the screen-linear colors of class A
# (D28), whose slopes saturate at 26 bits instead of 48
QC_Z, QC_31, QC_A, QC_AS = 0, 1, 2, 3
QC_FRAC = {QC_Z: 8, QC_31: 31, QC_A: 17, QC_AS: 17}
QC_BITS = {QC_Z: 48, QC_31: 48, QC_A: 48, QC_AS: 26}

# Instruction fields: name -> (lsb, width)
FIELDS = [
    ("mv", 1), ("ma", 8), ("mb", 8), ("md", 6), ("mw", 1), ("mq", 1), ("mqc", 2), ("mqs", 6),
    ("av", 1), ("asub", 1), ("aa", 8), ("ab", 8), ("ad", 6), ("aw", 1), ("aq", 1), ("aqc", 2), ("aqs", 6),
    ("xo", 3), ("xa", 8), ("xe", 4), ("xd", 6), ("xw", 1),
    ("hv", 1), ("hk", 1),
    ("end", 1),
]
FIELD_POS = {}
_p = 0
for _n, _w in FIELDS:
    FIELD_POS[_n] = (_p, _w)
    _p += _w
UWIDTH = _p


def variant_index(tex0, tex1, off):
    return int(tex0) | (int(tex1) << 1) | (int(off) << 2)


# ---------------------------------------------------------------------------
# Dataflow graph
# ---------------------------------------------------------------------------
class In:
    """A value in the IN bank."""
    __slots__ = ("idx",)

    def __init__(self, idx):
        self.idx = idx


class Op:
    __slots__ = ("kind", "args", "deps", "sub", "quant", "ek", "readers", "succ", "nid",
                 "t", "wedge", "reg", "prio")

    def __init__(self, kind, args, deps=(), sub=False, quant=None, ek=None):
        self.kind = kind            # 'mul', 'add', 'scale', 'emax', 'vmax', 'hdr'
        self.args = list(args)      # operands, read from the register files
        self.deps = list(deps)      # ordering only: the E register of an emax group
        self.sub = sub
        self.quant = quant          # (slot, class) or None
        self.ek = ek                # E register (emax: written, scale: read); hdr: word index
        self.readers = []           # (op, read cycle offset) that read this value
        self.succ = []
        self.t = None
        self.wedge = None
        self.reg = None
        self.prio = 0

    def read_offset(self, j):
        """Cycle offset, from the op's issue cycle, at which operand j is read."""
        return j if self.kind in ("emax", "vmax") else 0


class Graph:
    def __init__(self):
        self.ops = []

    def op(self, *a, **k):
        o = Op(*a, **k)
        o.nid = len(self.ops)
        self.ops.append(o)
        for j, x in enumerate(o.args):
            if isinstance(x, Op):
                x.readers.append((o, o.read_offset(j)))
                x.succ.append(o)
        for x in o.deps:
            x.succ.append(o)
        return o

    def mul(self, a, b, quant=None):
        return self.op("mul", (a, b), quant=quant)

    def add(self, a, b, quant=None):
        return self.op("add", (a, b), quant=quant)

    def sub(self, a, b, quant=None):
        return self.op("add", (a, b), sub=True, quant=quant)


def vin(v, field):
    return In(IN_VSTRIDE * v + field)


def build_graph(tex0, tex1, off):
    """The operations of setup.py's plane construction, in the SPEC's order."""
    g = Graph()
    p = [vin(v, IN_P) for v in range(3)]
    q = [vin(v, IN_Q) for v in range(3)]
    inv = In(IN_INV)
    dq1, dq2 = g.sub(q[1], q[0]), g.sub(q[2], q[0])
    dp1, dp2 = g.sub(p[1], p[0]), g.sub(p[2], p[0])

    def plane(u, slot=None, cls=QC_31, c0_needed=True, cls_slope=None):
        du1 = g.sub(u[1], u[0])
        du2 = g.sub(u[2], u[0])
        m1 = g.mul(du1, dq2)
        m2 = g.mul(du2, dq1)
        m3 = g.mul(du2, dp1)
        m4 = g.mul(du1, dp2)
        t1 = g.sub(m1, m2)
        t2 = g.sub(m3, m4)
        cs = cls if cls_slope is None else cls_slope
        qa = (lambda j: (slot + j, cls if j == 0 else cs)) if slot is not None else (lambda j: None)
        c1 = g.mul(t1, inv, quant=qa(1))
        c2 = g.mul(t2, inv, quant=qa(2))
        if not c0_needed:
            return None, c1, c2
        m5 = g.mul(c1, p[0])
        m6 = g.mul(c2, q[0])
        s = g.add(m5, m6)
        c0 = g.sub(u[0], s, quant=qa(0))
        return c0, c1, c2

    def emax_scale(vals, ek):
        e = g.op("emax", vals, ek=ek)
        return [g.op("scale", (v,), deps=(e,), ek=ek) for v in vals]

    slot = 9
    # Z, with the polygon offset of §9.3.6
    uz = [vin(v, IN_Z) for v in range(3)]
    if off:
        _, cz1, cz2 = plane(uz, c0_needed=False)
        m = g.mul(g.op("vmax", (cz1, cz2)), In(IN_SIXTEEN))
        offset = g.add(g.mul(In(IN_POF), m), g.mul(In(IN_POU), In(IN_ONE)))
        uz = [g.add(z, offset) for z in uz]
    plane(uz, slot, QC_Z)
    slot += 3
    # W
    rhw = [vin(v, IN_RHW) for v in range(3)]
    plane(emax_scale(rhw, E_W), slot)
    slot += 3
    # colors: the planes of the vertex values themselves, screen-linear (class A, D28); their E
    # fields stay 0
    for field in (IN_R, IN_G, IN_B, IN_A):
        plane([vin(v, field) for v in range(3)], slot, QC_A, cls_slope=QC_AS)
        slot += 3
    # fog: (f * rhw) scaled by the group exponent (class C, perspective-correct)
    cw = [g.mul(vin(v, IN_FOG), rhw[v]) for v in range(3)]
    plane(emax_scale(cw, E_FOG), slot)
    slot += 3
    # texture coordinates
    for stage, en in ((0, tex0), (1, tex1)):
        if not en:
            continue
        for field, ek in (((IN_S0, E_S0), (IN_T0, E_T0)), ((IN_S1, E_S1), (IN_T1, E_T1)))[stage]:
            sw = [g.mul(vin(v, field), rhw[v]) for v in range(3)]
            plane(emax_scale(sw, ek), slot)
            slot += 3
    # header words 1 and 2 carry the E fields (the integer front end writes words
    # 0 and 3..8 and the integer part of word 1 into its own header memory)
    emaxes = [o for o in g.ops if o.kind == "emax"]
    for k in (1, 2):
        g.op("hdr", (), deps=emaxes, ek=k)
    return g, slot




# ---------------------------------------------------------------------------
# Scheduler
# ---------------------------------------------------------------------------
def _ready(x):
    """First issue cycle at which an op sees operand x."""
    if isinstance(x, In):
        return 0
    return x.wedge + 1


def _e_edge(e):
    """Edge at which an emax group writes its E register (its last slot is t + 2)."""
    return e.t + 2 + LE_AUX


def _deps_ready(o):
    if o.kind == "scale":
        return max(_e_edge(e) + 1 - LR_E for e in o.deps)
    if o.kind == "hdr" and o.deps:
        return max(_e_edge(e) + 1 - LR_HDR for e in o.deps)
    return 0


def _latency(o):
    return {"mul": REC_MUL if o.quant else LW_MUL + 1, "add": REC_ADD if o.quant else LW_ADD + 1,
            "scale": LW_AUX + 1, "vmax": LW_AUX + 2, "emax": 2 + LE_AUX, "hdr": LW_HDR}[o.kind]


def schedule(g):
    ops = g.ops
    # priority: longest latency-weighted path to the end
    for o in reversed(ops):
        o.prio = _latency(o) + max((c.prio for c in o.succ), default=0)
    pending = set(o.nid for o in ops)
    bank_a_w = set()
    rec_w = set()
    aux_busy_until = -1                 # an emax/vmax group holds the aux unit for 3/2 slots
    aux_slots = {}                      # cycle -> (op, position in group)
    issued = {"mul": {}, "add": {}, "hdr": {}}
    t = 0
    while pending:
        cand = sorted((ops[i] for i in pending), key=lambda o: (-o.prio, o.nid))

        def ready(o, at):
            if any(isinstance(a, Op) and a.t is None for a in o.args + o.deps):
                return False
            return all(_ready(a) <= at + o.read_offset(j) for j, a in enumerate(o.args)) and \
                _deps_ready(o) <= at

        # multiplier
        for o in cand:
            if o.kind != "mul" or not ready(o, t):
                continue
            if o.quant and t + REC_MUL in rec_w:
                continue
            o.t, o.wedge = t, t + LW_MUL
            if o.quant:
                rec_w.add(t + REC_MUL)
            issued["mul"][t] = o
            pending.discard(o.nid)
            break
        # adder
        for o in cand:
            if o.kind != "add" or not ready(o, t):
                continue
            if o.readers and t + LW_ADD in bank_a_w:
                continue
            if o.quant and t + REC_ADD in rec_w:
                continue
            o.t, o.wedge = t, t + LW_ADD
            if o.readers:
                bank_a_w.add(t + LW_ADD)
            if o.quant:
                rec_w.add(t + REC_ADD)
            issued["add"][t] = o
            pending.discard(o.nid)
            break
        # auxiliary unit
        if t > aux_busy_until:
            for o in cand:
                if o.kind not in ("scale", "emax", "vmax") or not ready(o, t):
                    continue
                if o.kind == "scale":
                    if t + LW_AUX in bank_a_w:
                        continue
                    o.t, o.wedge = t, t + LW_AUX
                    bank_a_w.add(o.wedge)
                    aux_slots[t] = (o, 0)
                elif o.kind == "emax":
                    o.t = t
                    for j in range(3):
                        aux_slots[t + j] = (o, j)
                    aux_busy_until = t + 2
                else:
                    if t + 1 + LW_AUX in bank_a_w:
                        continue
                    o.t, o.wedge = t, t + 1 + LW_AUX
                    bank_a_w.add(o.wedge)
                    for j in range(2):
                        aux_slots[t + j] = (o, j)
                    aux_busy_until = t + 1
                pending.discard(o.nid)
                break
        # header writes
        for o in cand:
            if o.kind != "hdr" or not ready(o, t) or t + LW_HDR in rec_w:
                continue
            o.t = t
            rec_w.add(t + LW_HDR)
            issued["hdr"][t] = o
            pending.discard(o.nid)
            break
        t += 1
    last = max([o.wedge for o in ops if o.wedge is not None] + list(rec_w))
    return issued, aux_slots, last


def allocate(g):
    """Linear scan per bank: a register is reused once its last reader has read it."""
    for bank, kinds in ((BANK_M, ("mul",)), (BANK_A, ("add", "scale", "vmax"))):
        vals = sorted((o for o in g.ops if o.kind in kinds and o.readers), key=lambda o: o.wedge)
        free_at = [-1] * NREG               # last read edge of the current occupant
        for o in vals:
            last_read = max(c.t + off for c, off in o.readers)
            for r in range(NREG):
                if free_at[r] < o.wedge:
                    o.reg = r
                    free_at[r] = last_read
                    break
            else:
                raise RuntimeError("register bank %d full" % bank)


def _src(x):
    if isinstance(x, In):
        return (BANK_IN << 6) | x.idx
    bank = BANK_M if x.kind == "mul" else BANK_A
    return (bank << 6) | x.reg


def assemble(g):
    issued, aux_slots, last = schedule(g)
    allocate(g)
    n = last + 1
    prog = [dict() for _ in range(n)]
    for t, o in issued["mul"].items():
        ins = prog[t]
        ins.update(mv=1, ma=_src(o.args[0]), mb=_src(o.args[1]), md=o.reg or 0, mw=int(bool(o.readers)))
        if o.quant:
            ins.update(mq=1, mqs=o.quant[0], mqc=o.quant[1])
    for t, o in issued["add"].items():
        ins = prog[t]
        ins.update(av=1, asub=int(o.sub), aa=_src(o.args[0]), ab=_src(o.args[1]), ad=o.reg or 0,
                   aw=int(bool(o.readers)))
        if o.quant:
            ins.update(aq=1, aqs=o.quant[0], aqc=o.quant[1])
    for t, (o, j) in aux_slots.items():
        ins = prog[t]
        if o.kind == "scale":
            ins.update(xo=X_SCALE, xa=_src(o.args[0]), xe=o.ek, xd=o.reg or 0, xw=int(bool(o.readers)))
        elif o.kind == "emax":
            ins.update(xo=(X_ACC_FIRST, X_ACC, X_ACC_LAST_E)[j], xa=_src(o.args[j]), xe=o.ek)
        else:
            ins.update(xo=(X_ACC_FIRST, X_ACC_LAST_V)[j], xa=_src(o.args[j]), xd=o.reg or 0,
                       xw=int(j == 1 and bool(o.readers)))
    for t, o in issued["hdr"].items():
        prog[t].update(hv=1, hk=o.ek - 1)
    prog[-1]["end"] = 1
    return prog


def encode(ins):
    w = 0
    for name, val in ins.items():
        lsb, width = FIELD_POS[name]
        assert 0 <= val < (1 << width), (name, val)
        w |= val << lsb
    return w


def decode(w):
    return {name: (w >> lsb) & ((1 << width) - 1) for name, (lsb, width) in FIELD_POS.items()}


def build_all(graph=None):
    """{variant: (program words, record words written)} of a program set, build_graph's unless another is given"""
    out = {}
    for v in range(8):
        tex0, tex1, off = bool(v & 1), bool(v & 2), bool(v & 4)
        g, nwords = (graph or build_graph)(tex0, tex1, off)
        prog = assemble(g)
        out[v] = ([encode(i) for i in prog], nwords)
    return out


# ---------------------------------------------------------------------------
# Auxiliary-unit and quantizer semantics, as the RTL implements them
# ---------------------------------------------------------------------------
def f32_bits(x):
    import struct
    return struct.unpack("<I", struct.pack("<f", x))[0]


def bits_f32(b):
    import struct
    return struct.unpack("<f", struct.pack("<I", b & 0xFFFFFFFF))[0]


def aux_exponent(mag_bits):
    """E of SPEC §9.3.5 from the bit pattern of the group's largest magnitude (0 if zero)."""
    if mag_bits == 0:
        return 0
    return ((mag_bits >> 23) & 0xFF) - 126


def aux_scale(bits, e):
    """scale2(v, -E) with FTZ, on bit patterns (the RTL's rule): exact while the
    result stays normal; one exponent below, an all-ones significand rounds up to
    the smallest normal (RNE of the subnormal), everything else flushes to +0."""
    ex = (bits >> 23) & 0xFF
    if ex == 0:
        return 0
    ne = ex - e
    if ne >= 1:
        return (bits & 0x807FFFFF) | (ne << 23)
    if ne == 0 and (bits & 0x7FFFFF) == 0x7FFFFF:
        return (bits & 0x80000000) | (1 << 23)
    return 0


# ---------------------------------------------------------------------------
# Cycle-accurate executor
# ---------------------------------------------------------------------------
def _quant(v, cls):
    from pinedra.fixed import quantize
    return quantize(v, QC_FRAC[cls], QC_BITS[cls]) & ((1 << 64) - 1)


def execute(words, inb, color_e=False):
    """Run one program. inb: {IN index: float} (vertex regions already in
    post-swap order). Returns ({record word index: value}, {E index: E}). color_e: the colours' E fields kept
    (for a program set with perspective-correct colours)."""
    prog = [decode(w) for w in words]
    rf = {BANK_IN: dict(inb), BANK_M: {}, BANK_A: {}}
    pend = []                       # (edge, kind, target, value)
    ereg = {}
    e_pend = []
    rec = {}
    acc = 0
    hdr_words = {}
    t = 0
    end = None
    for t in range(len(prog) + 40):
        # writes with an edge before this read edge become visible
        for wr in [w for w in pend if w[0] < t]:
            pend.remove(wr)
            _, kind, tgt, val = wr
            if kind == "rf":
                rf[tgt[0]][tgt[1]] = val
            else:
                rec[tgt] = val
        if t >= len(prog):
            continue
        ins = prog[t]

        def rd(src):
            bank, idx = src >> 6, src & 63
            v = rf[bank].get(idx)
            assert v is not None, "read of an unwritten register %d.%d at %d" % (bank, idx, t)
            return v

        if ins["mv"]:
            r = F.mul(rd(ins["ma"]), rd(ins["mb"]))
            if ins["mw"]:
                pend.append((t + LW_MUL, "rf", (BANK_M, ins["md"]), r))
            if ins["mq"]:
                pend.append((t + REC_MUL, "rec", ins["mqs"], _quant(r, ins["mqc"])))
        if ins["av"]:
            a, b = rd(ins["aa"]), rd(ins["ab"])
            r = F.sub(a, b) if ins["asub"] else F.add(a, b)
            if ins["aw"]:
                pend.append((t + LW_ADD, "rf", (BANK_A, ins["ad"]), r))
            if ins["aq"]:
                pend.append((t + REC_ADD, "rec", ins["aqs"], _quant(r, ins["aqc"])))
        xo = ins["xo"]
        if xo != X_NOP:
            v = f32_bits(rd(ins["xa"]))
            if xo == X_SCALE:
                # the E register is read at t + LR_E
                visible = [(edge, val) for (edge, k, val) in e_pend if k == ins["xe"] and edge < t + LR_E]
                assert visible, "SCALE before its E register is written"
                e = max(visible)[1]
                pend.append((t + LW_AUX, "rf", (BANK_A, ins["xd"]), bits_f32(aux_scale(v, e))))
            else:
                mag = v & 0x7FFFFFFF
                acc = mag if xo == X_ACC_FIRST else max(acc, mag)
                if xo == X_ACC_LAST_E:
                    e_pend.append((t + LE_AUX, ins["xe"], aux_exponent(acc)))
                elif xo == X_ACC_LAST_V and ins["xw"]:
                    pend.append((t + LW_AUX, "rf", (BANK_A, ins["xd"]), bits_f32(acc)))
        if ins["hv"]:
            k = ins["hk"] + 1
            snap = {}
            for (edge, ek, val) in e_pend:
                if edge < t + LR_HDR:
                    snap[ek] = val
            if k == 1 and not color_e:
                # the colors' fields are 0: class A has no exponent (D28; setup_fp.sv composes them so)
                for ek in (E_R, E_G, E_B, E_A):
                    snap[ek] = 0
            hdr_words[k] = snap
            pend.append((t + LW_HDR, "rec", k, ("hdr", k)))
        if ins["end"]:
            end = t
    assert not pend, "writes after the end of the program"
    return rec, hdr_words, end


# ---------------------------------------------------------------------------
# ROM and package
# ---------------------------------------------------------------------------
def write_outputs(outdir):
    sets = {}
    kinds = [(False, None, "setup_ucode.hex")]
    for alt, graph, name in kinds:
        progs = build_all(graph)
        rom, starts = [], []
        for v in range(8):
            starts.append(len(rom))
            rom += progs[v][0]
        depth = 1 << (len(rom) - 1).bit_length()
        with open(os.path.join(outdir, name), "w") as f:
            for w in rom + [0] * (depth - len(rom)):
                f.write("%0*x\n" % ((UWIDTH + 3) // 4, w))
        sets[alt] = (progs, starts, depth)
    with open(os.path.join(outdir, "setup_ucode_pkg.sv"), "w") as f:
        f.write("// Generated by rtl/setup/setup_ucode.py - do not edit.\n")
        f.write("package setup_ucode_pkg;\n")
        f.write("    localparam int UWIDTH = %d;\n" % UWIDTH)
        for name, (lsb, width) in FIELD_POS.items():
            f.write("    localparam int F_%s = %d, W_%s = %d;\n" % (name.upper(), lsb, name.upper(), width))
        # the program set's table
        for alt in sorted(sets, reverse=True):
            progs, starts, depth = sets[alt]
            f.write("    localparam int UDEPTH = %d;\n" % depth)
            f.write("    localparam int UAW = %d;\n" % (depth - 1).bit_length())
            f.write("    localparam logic [%d:0] START [8] = '{%s};\n"
                    % ((depth - 1).bit_length() - 1, ", ".join(str(s) for s in starts)))
            f.write("    localparam int PLEN [8] = '{%s};\n" % ", ".join(str(len(progs[v][0])) for v in range(8)))
        progs, starts, depth = sets[False]
        for name, val in (("LW_MUL", LW_MUL), ("LW_ADD", LW_ADD), ("LW_AUX", LW_AUX), ("LE_AUX", LE_AUX),
                          ("LR_E", LR_E), ("LQ", LQ), ("LR_HDR", LR_HDR), ("LW_HDR", LW_HDR)):
            f.write("    localparam int %s = %d;\n" % (name, val))
        f.write("endpackage\n")
    return progs, starts


def main():
    outdir = sys.argv[1] if len(sys.argv) > 1 else HERE
    progs, starts = write_outputs(outdir)
    for v in range(8):
        words, nrec = progs[v]
        print("variant %d (tex0 %d, tex1 %d, offset %d): %3d instructions, %2d record words"
              % (v, v & 1, (v >> 1) & 1, (v >> 2) & 1, len(words), nrec))
    print("%d-bit instructions, %d words" % (UWIDTH, sum(len(p[0]) for p in progs.values())))


if __name__ == "__main__":
    main()
