"""Replay an apitrace capture through the driver model.

Uses `apitrace pickle <file>` (numeric enums, blobs as bytes).  Each pickled
item is (no, threadId, functionName, args, ret, flags) with args as
(name, value) pairs; CALL_FLAG_END_FRAME marks a swap.
"""

import pickle
import subprocess
import sys
import types

# apitrace pickles pointer arguments as instances of `unpickle.Pointer` (a
# class from its own scripts/unpickle.py).  Provide that module so the stream
# loads without apitrace's scripts on the path.
if "unpickle" not in sys.modules:
    _m = types.ModuleType("unpickle")

    class Pointer(int):
        pass

    _m.Pointer = Pointer
    sys.modules["unpickle"] = _m

CALL_FLAG_END_FRAME = 1 << 5

SKIP = {"glXSwapBuffers", "glXMakeCurrent", "glXChooseVisual", "glXCreateContext", "glXDestroyContext",
        "glXGetProcAddress", "glXGetProcAddressARB", "glXQueryExtensionsString", "glXQueryVersion",
        "glXChooseFBConfig", "glXGetVisualFromFBConfig", "glXCreateNewContext", "glXCreateContextAttribsARB",
        "glXGetFBConfigAttrib", "glXSwapIntervalEXT", "glXSwapIntervalMESA", "glXSwapIntervalSGI",
        "glXGetCurrentContext", "glXGetCurrentDisplay", "glXGetCurrentDrawable", "glXQueryDrawable",
        "glXGetClientString", "glXQueryServerString", "glXIsDirect", "glXWaitGL", "glXWaitX",
        "glGetString", "glGetIntegerv", "glGetFloatv", "glGetBooleanv", "glGetError", "glGetTexLevelParameteriv",
        "glGetTexParameteriv", "glGetTexParameterfv", "glIsEnabled", "glGetDoublev", "glGetStringi",
        "glGetTexImage", "glReadBuffer", "glDrawBuffer", "glPixelStoref", "glDebugMessageCallback",
        "glGetTexEnviv", "glGetTexEnvfv", "glGetLightfv", "glGetLightiv", "glGetMaterialfv", "glGetMaterialiv",
        "glGetClipPlane", "glGetColorTableEXT", "glGetColorTableParameterivEXT", "glGetColorTableParameterfvEXT",
        "glDebugMessageControl", "glGetPointerv", "eglSwapBuffers", "eglMakeCurrent", "eglGetDisplay", "eglInitialize",
        "eglChooseConfig", "eglCreateWindowSurface", "eglCreateContext", "eglBindAPI", "eglGetConfigAttrib",
        "eglQueryString", "eglGetProcAddress", "eglSwapInterval", "eglGetCurrentContext", "eglGetCurrentSurface",
        "eglGetCurrentDisplay", "eglQuerySurface", "eglDestroySurface", "eglDestroyContext", "eglTerminate",
        "eglGetError"}


def _item(item):
    # apitrace builds without the thread id in their pickles (the workstation's, 2026-11-29: Ubuntu's
    # for ARM64) give (no, functionName, args, ret, flags): thread 0
    return item if len(item) == 6 else (item[0], 0) + tuple(item[1:])


def pickle_stream(trace_path, apitrace="apitrace", calls=None):
    if trace_path.endswith(".pickle"):
        # `apitrace pickle` output saved to a file (for machines without apitrace)
        with open(trace_path, "rb") as f:
            while True:
                try:
                    yield _item(pickle.load(f))
                except EOFError:
                    break
        return
    cmd = [apitrace, "pickle"]
    if calls:
        cmd.append("--calls=" + calls)
    cmd.append(trace_path)
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE)
    try:
        while True:
            try:
                yield _item(pickle.load(p.stdout))
            except EOFError:
                break
    finally:
        p.stdout.close()
        p.wait()


class Replayer:
    def __init__(self, driver):
        self.driver = driver
        self.frames = []
        self.calls = 0
        self.frame_calls = 0

    def feed(self, item, render=True, on_frame=None):
        no, tid, name, args, ret, flags = item
        self.calls += 1
        self.frame_calls += 1
        if name not in SKIP:
            values = [v for _, v in args]
            if name == "glGenTextures":
                # the generated ids come back through the pointer argument
                values = [values[0], list(values[1]) if isinstance(values[1], (list, tuple)) else []]
            try:
                self.driver.call(name, values)
            except Exception as e:  # keep going: the model must not die on one odd call
                key = "error:%s:%s" % (name, type(e).__name__)
                self.driver.unsupported[key] = self.driver.unsupported.get(key, 0) + 1
        if flags & CALL_FLAG_END_FRAME:
            st = self.driver.end_frame(render=render)
            st["calls"] = self.frame_calls
            self.frame_calls = 0
            self.frames.append(st)
            if on_frame:
                on_frame(st)
            return True
        return False
