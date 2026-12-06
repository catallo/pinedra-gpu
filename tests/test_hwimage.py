"""Round trip of the bin heap image formats (doc/CORE.md): every golden scene's
binned frame is written as an image, decoded into a fresh memory and rendered
again; the pixels must be identical to the model's own render."""

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "scenes"))

import helpers                                      # noqa: E402
from pinedra import Gpu, Memory                     # noqa: E402
from pinedra.hwimage import build_image, decode_image   # noqa: E402

HEAP = 0x300000
DESC = 0x2FF000


def _roundtrip(scene_fn):
    captured = {}
    orig_run = helpers.Scene.run

    def run(self):
        def cap(bins, fb):
            if "bins" not in captured:
                captured["bins"] = {k: list(v) for k, v in bins.items()}
                captured["fb"] = fb
                captured["mem"] = bytes(self.mem.data)
        self.gpu.capture = cap
        return orig_run(self)

    helpers.Scene.run = run
    try:
        rows = scene_fn()
    finally:
        helpers.Scene.run = orig_run
    img, used = build_image(captured["bins"], captured["fb"], HEAP, DESC, frame=7)
    mem = Memory(8 << 20)
    mem.data[:len(captured["mem"])] = captured["mem"]
    img.to_memory(mem)
    bins, fb = decode_image(mem, DESC)
    assert fb == captured["fb"]
    assert sorted(bins) == sorted(captured["bins"])
    gpu = Gpu(mem)
    gpu.fb = fb
    gpu.render_bins(bins)
    rows2 = gpu.read_framebuffer()
    assert rows2 == rows, "decoded image renders differently"
    return used


def test_image_roundtrip_untextured():
    from scenes import scene_gradients, scene_mesh_seams
    assert _roundtrip(scene_gradients) > 0
    assert _roundtrip(scene_mesh_seams) > 0


def test_image_roundtrip_textured():
    from scenes import scene_textured_cube, scene_blend_alpha_multitex
    assert _roundtrip(scene_textured_cube) > 0
    assert _roundtrip(scene_blend_alpha_multitex) > 0
