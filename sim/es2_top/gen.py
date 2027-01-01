"""A scene of several frames for tb_es2_top.sv: gen.py SEED, vertsSEED or meshS

ring.hex: the command words. mem.hex: {address, word} of the memory before them, want.hex: the words that are different
afterwards. info.txt: the number of command words and of frames.

vertsSEED: also VERTS packets (ES2 §4.1), between the draws and before the first: random programs, and the vertices of
about half the draws."""
import importlib.util
import os
import random
import struct
import sys

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("frames", os.path.join(here, "..", "es2_tile", "gen.py"))
frames = importlib.util.module_from_spec(spec)
spec.loader.exec_module(frames)
from es2_helpers import Scene, align, core  # noqa: E402
from pinedra.es2 import f24  # noqa: E402
from pinedra.es2 import state as S  # noqa: E402
from pinedra.es2.commands import DISCARD, KEEP_DEPTH, LOAD_DEPTH, OFFSCREEN  # noqa: E402
from pinedra.es2.host import pack_program, pack_uniforms  # noqa: E402

FENCE = 0x31001000
TARGETS = [(0x100000, 0x180000), (0x140000, 0x1C0000)]  # colour, depth



def out(o, *a):
    """The instruction that writes a program's output `o`: the last of a, b and c is chosen by the op"""
    return core.ins(core.ALU, 2, o, a[0], a[0], wmask=0) if len(a) == 1 else core.ins(core.ALU, v.randrange(8), o, *a, wmask=0)


def vertex_program(inputs, outputs):
    """A random program without texels that reads only what is defined and writes every output"""
    prog = [i for i in frames.program(v, inputs, v.choice([0, 2, 8, 30]), 20) if i["kind"] != core.KILL]
    known, places, loop = set(range(inputs)), [(0, set(range(inputs)))], False
    for k, i in enumerate(prog):
        i["samp"] = i["bias"] = 0
        if i["kind"] == core.TEX:
            i.update(kind=core.ALU, op=v.randrange(8))
        if i["kind"] == core.SCL and i["op"] in (core.DDX, core.DDY):
            i["op"] = core.DP3
        loop = loop and i["kind"] != core.ENDLOOP or i["kind"] == core.LOOP
        if not loop and i["kind"] in (core.ALU, core.SCL):
            known.add(i["dst"])
        if not loop and i["kind"] != core.END:
            places.append((k + 1, set(known)))
    new = []
    for o in [*range(outputs), *(v.randrange(outputs) for _ in range(v.randrange(3)))]:
        at, regs = v.choice(places)
        new.append((at, out(o, *(core.src(v.choice(sorted(regs)), [v.randrange(4) for _ in range(4)], neg=v.random() < 0.3) for _ in range(3)))))
    for at, i in sorted(new, key=lambda n: -n[0]):
        prog.insert(at, i)
    if v.random() < 0.1:  # long
        prog[0:0] = [core.ins(core.ALU, 2, 0, core.src(0), core.src(0)) for _ in range(v.randrange(200, 1000 - len(prog)))]
    prog[-1].update(dst=v.randrange(outputs), wmask=15)
    return prog


def value():
    return v.choice([v.uniform(-2, 2), v.uniform(-2000, 2000), 10 ** v.uniform(-12, 12), 0.0, 1.0])


def random_verts():
    inputs = [v.randrange(1, 5) for _ in range(v.randrange(1, 9))]
    sizes = [v.randrange(1, 5) for _ in range(v.randrange(9))]
    prog = vertex_program(len(inputs), 1 + len(sizes))
    slots = v.choice([20, 20, 64, 127])
    at = s.put("late", pack_program(prog), 16)
    uni = s.put("late", pack_uniforms([[value() for _ in range(4)] for _ in range(slots)]), 16)
    n = v.choice([v.randrange(1, 9), v.randrange(1, 100), v.randrange(100, 400)])
    words = [v.getrandbits(8) << 24 | f24.enc(value()) for _ in range(n * sum(k + 1 & ~1 for k in inputs))]
    source = s.put("late", struct.pack("<%dI" % len(words), *words), 8)
    target = s.put("late", bytes(n * (16 + (4 * sum(sizes) + 7 & ~7))), 8)
    s.cw.set_reg(S.VARYING_SIZE, sum(k - 1 << 2 * j for j, k in enumerate(sizes)))
    s.cw.verts(at, len(prog) - 1 | slots << 10, uni, source, target, 0 if v.random() < 0.05 else n, inputs, len(sizes))


def draw(verts, sizes=(4,), index=None, early=()):
    """Scene.draw, about half the time with vertices that come out of a VERTS"""
    if v.random() < 0.3:
        random_verts()
    if len(sizes) > 7 or v.random() < 0.5:
        return Scene.draw(s, verts, sizes, index, early)
    blob = b""
    for x, y, z, w, *var in verts:
        for reg in (x, y, z * 0xFFFFFF, w), *var:
            blob += b"".join(struct.pack("<I", f24.enc(k)) for k in reg) + bytes(4 * (len(reg) & 1))
    source = s.put("late", blob, 8)
    target = s.put("late", bytes(len(verts) * (16 + (4 * sum(sizes) + 7 & ~7))), 64)
    prog = [out(k + 1, core.src(k + 1)) for k in range(len(sizes))] + [core.ins(core.END, 2, 0, core.src(0), core.src(0))]
    e = sum((64 | 128 * any(t) | u << 3 | k) << 16 + 8 * j for j, (k, u, *t) in enumerate(early))
    s.cw.set_reg(S.VARYING_SIZE, sum(n - 1 << 2 * k for k, n in enumerate(sizes)) | e)
    at = s.put("late", pack_program(prog), 16)
    s.cw.verts(at, len(prog) - 1, 0, source, target, len(verts), [4, *sizes], len(sizes))
    if v.random() < 0.3:
        random_verts()
        s.cw.set_reg(S.VARYING_SIZE, sum(n - 1 << 2 * k for k, n in enumerate(sizes)) | e)
    s.cw.draw(target, len(verts), len(sizes), 0)


mesh = sys.argv[1].removeprefix("mesh") if sys.argv[1].startswith("mesh") else None
r = random.Random(int(sys.argv[1].removeprefix("verts")) if mesh is None else 1)
s = Scene(1, 1)
v = random.Random(sys.argv[1])
if sys.argv[1].startswith("verts"):
    s.draw = draw
    s.next["late"] = 0x400000  # behind the textures
s.cw.words.clear()
for a in range(0x100000, 0x200000, 1 << 16):
    s.mem.write(a, r.randbytes(1 << 16))
textures = frames.random_textures(r, s)
shaders = [frames.Shader(r, s, r.random() < 0.3) for _ in range(r.choice([2, 5, 9]))]
count = r.choice([2, 3, 5]) if mesh is None else 4
targets = [(*t, r.randrange(1, 170), r.randrange(1, 130)) for t in TARGETS]
if "late" in s.next and v.random() < 0.75:  # the vertices are the point: mostly small pictures
    targets = [(c, d, 1 + w % 40, 1 + h % 40) for c, d, w, h in targets]
# a target as a texture: what one frame draws, a later one reads (SPEC §8.2, format 8)
rows = [
    S.TextureDescriptor(base=c, width=align(w, 16), height=h, fmt=8, wrap_s=1, wrap_t=1, min_filter=0, mag_filter=0)
    for c, _, w, h in targets
]
size = 0
for n in range(count if mesh else 0):  # meshS: 4 pictures of small triangles (es2_tile/gen.py), for +prof
    s.target(TARGETS[0][0], 320, 240, TARGETS[0][1])
    frames.mesh_draw(s, int(mesh))
    s.cw.frame_end(DISCARD)
for n in range(0 if mesh else count):
    k = r.randrange(2)
    color, depth, w, h = targets[k]
    s.target(color, w, h, depth)
    s.cw.bind_texture(r.randrange(8), rows[1 - k])
    if r.random() < 0.6:
        s.cw.set_reg(S.DEPTH, 0x1F)
        s.clear([r.randrange(256) for _ in range(4)], r.choice([0xFFFFFF, r.getrandbits(24)]), r.randrange(256))
    frames.random_draws(r, s, w, h, shaders, textures + [rows[1 - k]] * 3, r.choice([1, 3, 8, 20]))
    for unit in range(8):  # a frame must not read the target it draws to: the next one may draw to the other
        s.cw.bind_texture(unit, r.choice(textures))
    s.cw.frame_end(sum(bit * r.randrange(2) for bit in (DISCARD, OFFSCREEN, KEEP_DEPTH, LOAD_DEPTH)))
words = list(s.cw.words)
assert s.next.get("late", 0) < len(s.mem.data)
# the core's vertex fetch takes draws with indices only (SPEC_ES2 §4). Those without get some: a count up, or vertices in any
# order, about half of them used shortly before (the fetch keeps 16 and compares with 8)
TABLE, LENGTH = len(s.mem.data) - 0x20000, {1: 2, 2: 4, 5: 3, 6: 9, 7: 4, 8: 2, 9: 3, 10: 7}
at, index, x = 0, [], random.Random("index" + sys.argv[1])
while at < len(words):
    if words[at] >> 24 == 2 and not words[at + 3]:
        n, words[at + 3], first = words[at + 2], TABLE + 2 * len(index), len(index)
        anyhow = mesh is None and x.random() < 0.75
        for k in range(n):
            last = index[max(first, len(index) - 20) :]
            index.append(k if not anyhow else x.choice(last) if last and x.random() < 0.5 else x.randrange(n))
    at += LENGTH.get(words[at] >> 24, 1)
assert len(index) <= 65536 and not any(s.mem.data[TABLE:])
struct.pack_into("<%dH" % len(index), s.mem.data, TABLE, *index)
before = bytes(s.mem.data)
s.gpu.execute(words)
after = s.mem.data
s.cw.words.clear()
s.cw.fence(FENCE, 0x600D)
words += s.cw.words
with open("ring.hex", "w") as f:
    f.writelines("%08x\n" % x for x in words)
word = lambda m, a: struct.unpack_from("<Q", m, a)[0]
with open("mem.hex", "w") as f, open("want.hex", "w") as g:
    for a in range(0, len(before), 8):
        if word(before, a):
            f.write("%06x%016x\n" % (a >> 3, word(before, a)))
        if word(before, a) != word(after, a):
            g.write("%06x%016x\n" % (a >> 3, word(after, a)))
with open("info.txt", "w") as f:
    f.write("%d %d\n" % (len(words), count))
