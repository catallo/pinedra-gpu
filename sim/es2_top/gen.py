"""A scene of several frames for tb_es2_top.sv: gen.py SEED or meshS

ring.hex: the command words. mem.hex: {address, word} of the memory before them, want.hex: the words that are different
afterwards. info.txt: the number of command words and of frames."""
import importlib.util
import os
import random
import struct
import sys

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("frames", os.path.join(here, "..", "es2_tile", "gen.py"))
frames = importlib.util.module_from_spec(spec)
spec.loader.exec_module(frames)
from es2_helpers import Scene, align  # noqa: E402
from pinedra.es2 import state as S  # noqa: E402
from pinedra.es2.commands import DISCARD, KEEP_DEPTH, LOAD_DEPTH, OFFSCREEN  # noqa: E402

FENCE = 0x31001000
TARGETS = [(0x100000, 0x180000), (0x140000, 0x1C0000)]  # colour, depth

mesh = sys.argv[1].removeprefix("mesh") if sys.argv[1].startswith("mesh") else None
r = random.Random(int(sys.argv[1]) if mesh is None else 1)
s = Scene(1, 1)
s.cw.words.clear()
for a in range(0x100000, 0x200000, 1 << 16):
    s.mem.write(a, r.randbytes(1 << 16))
textures = frames.random_textures(r, s)
shaders = [frames.Shader(r, s, r.random() < 0.3) for _ in range(r.choice([2, 5, 9]))]
count = r.choice([2, 3, 5]) if mesh is None else 4
targets = [(*t, r.randrange(1, 170), r.randrange(1, 130)) for t in TARGETS]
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
