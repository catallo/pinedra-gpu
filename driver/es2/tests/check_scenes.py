#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""The scenes the ES2 driver drew on the C model of the core, against their recorded SHA-256 (goldens.json):

    check_scenes.py DIR [--update]

DIR holds scenes.c's pictures (NAME.rgba). Every scene must be there with its recorded hash; --update records the
pictures in DIR instead, after a change to the driver or the model that changes them on purpose. On a MiSTer the core
draws the same pictures byte for byte (on a core of the newest level)."""
import glob
import hashlib
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
GOLDENS = os.path.join(HERE, "goldens.json")

d = sys.argv[1]
now = {}
for f in sorted(glob.glob(os.path.join(d, "*.rgba"))):
    now[os.path.basename(f)[:-5]] = hashlib.sha256(open(f, "rb").read()).hexdigest()
if "--update" in sys.argv:
    with open(GOLDENS, "w") as f:
        json.dump(now, f, indent=1, sort_keys=True)
        f.write("\n")
    print(f"{len(now)} scenes recorded in {GOLDENS}")
    sys.exit(0)
want = json.load(open(GOLDENS))
bad = 0
for n in sorted(set(want) | set(now)):
    if n not in now:
        print(f"{n}: not drawn")
    elif n not in want:
        print(f"{n}: no golden (check_scenes.py DIR --update records it)")
    elif now[n] != want[n]:
        print(f"{n}: differs from its golden")
    else:
        continue
    bad += 1
print(f"{len(want)} goldens, {len(now)} scenes drawn, {bad} wrong")
sys.exit(bad > 0)
