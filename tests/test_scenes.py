"""Golden scenes (SPEC §11): any change in a hash must be explained in the commit."""

import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "scenes"))

from scenes import SCENES                               # noqa: E402
from render import rows_hash                            # noqa: E402


def test_scene_goldens():
    goldens = json.load(open(os.path.join(HERE, "scenes", "goldens.json")))
    for name, fn in SCENES:
        assert rows_hash(fn()) == goldens[name], name


def test_mesh_seams_exactly_one_hit_inside_disc():
    rows = dict(SCENES)["mesh_seams"]()
    import math
    cx, cy, r = 128.3, 96.7, 88
    for y in range(len(rows)):
        for x in range(len(rows[0])):
            v = rows[y][x] & 0xFF
            d = math.hypot(x + 0.5 - cx, y + 0.5 - cy)
            assert v <= 1, (x, y, v)                                    # never a double hit
            if d < r - 1.5:
                assert v == 1, (x, y, v)                                # never a gap inside
            if d > r + 1.5:
                assert v == 0, (x, y, v)
