"""The C model (pnd_es2.h) with the interface of pinedra.es2.Gpu. Builds it when it is not there yet."""

import ctypes, os, subprocess
from pinedra.es2.commands import OP_SET_FB, PACKET_WORDS

HERE = os.path.dirname(os.path.abspath(__file__))
LIB = os.path.join(HERE, "build/libpnd_es2.so")
STATS = "triangles culled quads pixels killed instructions frames kept same vertices".split()
_l = None


def lib():
    global _l
    if not _l:
        subprocess.run(["make", "-s", "-C", HERE], check=True)
        _l = ctypes.CDLL(LIB)
        _l.pnd_es2_new.restype = ctypes.c_void_p
        _l.pnd_es2_new.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
        _l.pnd_es2_free.argtypes = [ctypes.c_void_p]
        _l.pnd_es2_run.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t]
        _l.pnd_es2_get_stats.restype = ctypes.POINTER(ctypes.c_uint64)
        _l.pnd_es2_get_stats.argtypes = [ctypes.c_void_p]
    return _l


class Gpu:
    def __init__(self, mem):
        self.mem = mem
        self.buf = (ctypes.c_char * len(mem.data)).from_buffer(mem.data)
        self.g = lib().pnd_es2_new(self.buf, len(mem.data))
        self.fb = None

    def __del__(self):
        lib().pnd_es2_free(self.g)

    def run(self, words):
        return lib().pnd_es2_run(self.g, (ctypes.c_uint32 * len(words))(*words), len(words))

    def execute(self, words):
        i = 0
        while i < len(words):  # remember the target for read_framebuffer
            op = words[i] >> 24
            if op == OP_SET_FB:
                self.fb = words[i + 1 : i + 4]
            i += PACKET_WORDS[op]
        e = self.run(words)
        assert e == 0, f"error {e}"

    @property
    def stats(self):
        s = lib().pnd_es2_get_stats(self.g)
        return {n: s[i] for i, n in enumerate(STATS)}

    def read_framebuffer(self):
        b, wh, st = self.fb
        return [[self.mem.read32(b + y * st + 4 * x) for x in range(wh & 0xFFFF)] for y in range(wh >> 16)]
