#!/usr/bin/env python3
"""A call stream for the check of alpha's own blend factors (tools/blendseptest.sh, driver 0.5.86, SPEC D58),
as a saved `apitrace pickle` stream that canon_log.py (the model) and trace_to_calls.py (pndreplay, the C
driver) read:

    blendsepstream.py SEP.pickle

Over a background cleared to alpha 0.25, rectangles blended with glBlendFuncSeparate: one color pair and
alpha pairs that are the color's (no register write for alpha), another pair, and factors that mean
something else for alpha (GL_SRC_ALPHA_SATURATE); glBlendFunc after them, which ends alpha's own pair.
Frame 1: the same inside a display list, with the blend state pushed and popped around a pair of its own.
Both drivers must give the same packets.
"""
import os
import pickle
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "model"))
from pinedra.gl.glconst import *    # noqa: E402,F401,F403
from pinedra.gl.trace import CALL_FLAG_END_FRAME   # noqa: E402

W, H = 160, 120
# (color source, color destination, alpha source, alpha destination)
QUADS = [(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA),      # alpha as the color
         (GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA),            # what a layer kept for later wants
         (GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ZERO, GL_ONE),                           # the alpha stored stays
         (GL_ONE, GL_ONE, GL_ONE, GL_ZERO),
         (GL_DST_COLOR, GL_ZERO, GL_SRC_ALPHA_SATURATE, GL_ONE_MINUS_DST_ALPHA),
         (GL_SRC_ALPHA, GL_ONE, GL_DST_ALPHA, GL_ONE_MINUS_SRC_ALPHA)]


class Stream:
    def __init__(self, f):
        self.f = f
        self.no = 0

    def call(self, name, *args, flags=0):
        pickle.dump((self.no, 0, name, [("a%d" % i, v) for i, v in enumerate(args)], None, flags), self.f)
        self.no += 1

    def swap(self):
        self.call("eglSwapBuffers", 0, 0, flags=CALL_FLAG_END_FRAME)


def rects(c):
    for i, q in enumerate(QUADS):
        c("glBlendFuncSeparate", *q)
        c("glColor4f", 1.0, 0.75, 0.5, 0.5)
        c("glRectf", float(i * 25 + 2), 30.0, float(i * 25 + 22), 110.0)
    c("glBlendFunc", GL_ONE, GL_ONE_MINUS_SRC_ALPHA)       # one pair for both again
    c("glRectf", 2.0, 12.0, float(W - 2), 26.0)


def main():
    S = Stream(open(sys.argv[1], "wb"))
    c = S.call
    c("glViewport", 0, 0, W, H)
    c("glMatrixMode", GL_PROJECTION)
    c("glLoadIdentity")
    c("glOrtho", 0.0, float(W), 0.0, float(H), -1.0, 1.0)
    c("glMatrixMode", GL_MODELVIEW)
    c("glLoadIdentity")
    c("glClearColor", 0.25, 0.25, 0.25, 0.25)
    # frame 0: each quadruple straight
    c("glClear", GL_COLOR_BUFFER_BIT)
    c("glEnable", GL_BLEND)
    rects(c)
    S.swap()
    # frame 1: from a display list, the blend state pushed and popped around a quadruple of its own
    c("glClear", GL_COLOR_BUFFER_BIT)
    c("glNewList", 1, GL_COMPILE)
    rects(c)
    c("glEndList")
    c("glBlendFuncSeparate", GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE)
    c("glPushAttrib", GL_COLOR_BUFFER_BIT)
    c("glBlendFuncSeparate", GL_ONE, GL_ZERO, GL_ZERO, GL_ONE)
    c("glRectf", 0.0, 0.0, float(W), 8.0)
    c("glPopAttrib")
    c("glRectf", 0.0, 112.0, float(W), 120.0)              # with the quadruple from before the push
    c("glCallList", 1)
    S.swap()
    S.f.close()


if __name__ == "__main__":
    main()
