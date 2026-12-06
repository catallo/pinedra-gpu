#!/usr/bin/env python3
"""Render the demo scenes, write PNGs to tests/scenes/out/, and check (or with
--update, record) the SHA-256 goldens in tests/scenes/goldens.json."""

import hashlib
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "..", "model"))

from scenes import SCENES                    # noqa: E402
from pinedra.image import write_png          # noqa: E402

GOLDENS = os.path.join(HERE, "goldens.json")


def rows_hash(rows):
    h = hashlib.sha256()
    for r in rows:
        h.update(bytes(b for p in r for b in ((p >> 16) & 255, (p >> 8) & 255, p & 255)))
    return h.hexdigest()


def main():
    update = "--update" in sys.argv
    only = [a for a in sys.argv[1:] if not a.startswith("--")]
    goldens = json.load(open(GOLDENS)) if os.path.exists(GOLDENS) else {}
    os.makedirs(os.path.join(HERE, "out"), exist_ok=True)
    ok = True
    new = False
    for name, fn in SCENES:
        if only and name not in only:
            continue
        t = time.time()
        rows = fn()
        digest = rows_hash(rows)
        out = os.path.join(HERE, "out", name + ".png")
        if name == "mesh_seams":
            # hits are 0/1/2 per channel; amplify for viewing: 1 -> grey, 2 -> red
            vis = [[(0xFF000000 | 0x808080) if (p & 0xFF) == 1 else (0xFFFF0000 if (p & 0xFF) >= 2 else 0xFF000000) for p in r] for r in rows]
            write_png(out, vis)
        else:
            write_png(out, rows)
        status = "new"
        if name in goldens:
            status = "PASS" if goldens[name] == digest else "FAIL"
            if status == "FAIL":
                ok = False
        if update or name not in goldens:
            new = new or name not in goldens
            goldens[name] = digest
        print("%-24s %s  %s  %.1fs" % (name, digest[:16], status, time.time() - t))
    if update or new:
        json.dump(goldens, open(GOLDENS, "w"), indent=2, sort_keys=True)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
