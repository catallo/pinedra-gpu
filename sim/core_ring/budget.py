#!/usr/bin/env python3
"""Clock budget of whole-core frames from tb_core_ring's +prof output.

budget.py NAME=prof.txt ...      one column per frame

Prints every clock from the epoch to the fence in one class (the classes sum
to the total), then each unit's floor: the clocks its work takes at its peak
rate, which no change elsewhere can go below, then the texture cache's
clocks: busy (passes, pairs refused after misses) and without a pair to
take, by what the renderer does meanwhile. The target is a frame at 60 Hz
with the 100 MHz design clock. (Profiles of the cache before it looked up in
order count miss steps and full miss entries where these count pairs taking
lines and a full queue.)
"""
import sys

TARGET = 100_000_000 / 60

# (label, keys summed); every key of the partition appears once
PARTITION = [
    ("Front half (serial, before the renderer)", None),
    ("  setup program unit running", ["front_fp"]),
    ("  setup integer part (vertex words, culling)", ["front_int"]),
    ("  setup blocked: binner behind", ["front_slots"]),
    ("  binner draining, tile table", ["front_bin"]),
    ("  command processor, other", ["front_other"]),
    ("Renderer: a quad row issued", None),
    ("  row with two pixels", ["row2"]),
    ("  row with one pixel", ["row1"]),
    ("  row with none (texture LOD)", ["row0"]),
    ("  second stage of a two-stage row", ["em2"]),
    ("Renderer: walker or stepper busy, nothing issued", None),
    ("  empty quads, record starts", ["walk"]),
    ("Renderer: stalled from behind", None),
    ("  texture queue full (cache misses)", ["stall_tex"]),
    ("  credits in the texture path (lane FIFOs short)", ["stall_cred_tex"]),
    ("  credits in the lane FIFOs (lanes behind)", ["stall_cred_lane"]),
    ("Renderer: walker and stepper idle", None),
    ("  record fetch (chunks, records)", ["idle_fetch"]),
    ("  record setup into walker/stepper", ["idle_prep"]),
    ("  state change: waiting for a slot", ["idle_slot"]),
    ("  state change: snapshot, level bases", ["idle_snap"]),
    ("  tile buffer: resolve of the tile before", ["idle_buf"]),
    ("  tile load", ["idle_load"]),
    ("  clears", ["idle_clear"]),
    ("  tile end", ["idle_tend"]),
    ("  frame start", ["idle_start"]),
    ("  frame end: last write-out", ["idle_end"]),
    ("  other", ["idle_other"]),
    ("Fence write", ["tail"]),
]


def load(path):
    d = {}
    for line in open(path):
        if line.startswith("PROF "):
            f = line.split()
            v = [int(x) for x in f[2:] if x.lstrip("-").isdigit()]   # (labelled lines: their numbers)
            d[f[1]] = v if len(v) > 1 else v[0]
    if "stall_cred_tex" not in d and "stall_cred" in d:     # profiles from before the split
        d["stall_cred_tex"], d["stall_cred_lane"] = d["stall_cred"], 0
    return d


def floors(d):
    rd = sum(d[f"beats_{i}"][0] for i in range(8) if f"beats_{i}" in d)
    wr = sum(d[f"beats_{i}"][1] for i in range(8) if f"beats_{i}" in d)
    sc = d["beats_5"][0] / d["total"]
    return [
        ("front half: setup program unit", d["front_fp"]),
        ("stepper: rows and empty quads (1 per clock)",
         d["row2"] + d["row1"] + d["row0"] + d["em2"] + d["quads_empty"]),
        ("lanes: the busier lane's pixels and the resolve reads (1 per clock)",
         max(d["lane_ops"]) + d["resolve_reads"]),
        ("texture cache: passes (1 per clock)", d["cache_passes"]),
        # the cache refuses pairs while it handles misses; the misses are the frame's own
        ("texture cache: passes and the clocks it refuses a pair (misses)", d["cache_passes"] + d["cache_waits"]),
        # the analog scanout (master 5) reads at a fixed rate however long the frame takes:
        # it comes off the port's rates, the rest is the frame's own traffic
        ("DDR port: the frame's traffic at probe 1 rates less the scanout",
         max((rd - d["beats_5"][0]) / (0.995 - sc), wr / 0.98, (rd - d["beats_5"][0] + wr) / (1.33 - sc))),
        ("write-out: framebuffer beats", d["beats_6"][1]),
    ]


def m(x):
    return "%.2f" % (x / 1e6)


def summary(frames):
    """One row per frame: the classes grouped, and the floors."""
    print("Clocks in millions; target %.2f M\n" % (TARGET / 1e6))
    print("| Frame | Total | fps | Front half | Rows | Second stage | Empty quads, starts | Stalls | "
          "Record fetch | State changes | Clears | Other idle | Floor: rows | Floor: texture | Floor: lanes | Floor: DDR |")
    print("|---|" + "---:|" * 15)
    for n, d in frames:
        g = lambda *k: sum(d[x] for x in k)
        front = g("front_fp", "front_int", "front_slots", "front_bin", "front_other")
        rows = g("row2", "row1", "row0")
        idle_all = g(*[k for k in d if k.startswith("idle_")])
        other = idle_all - g("idle_fetch", "idle_slot", "idle_snap", "idle_clear") + d["tail"]
        fl = dict(floors(d))
        cells = [d["total"], None, front, rows, d["em2"], d["walk"], g("stall_tex", "stall_cred"),
                 g("idle_fetch", "idle_prep"), g("idle_slot", "idle_snap"), d["idle_clear"], other - d["idle_prep"],
                 rows + d["em2"], d["cache_passes"] + d["cache_waits"], fl["lanes: the busier lane's pixels and the resolve reads (1 per clock)"],
                 fl["DDR port: the frame's traffic at probe 1 rates less the scanout"]]
        out = []
        for i, c in enumerate(cells):
            out.append("%.1f" % (1e8 / d["total"]) if c is None else m(c))
        print("| " + n + " | " + " | ".join(out) + " |")


def main():
    if sys.argv[1] == "--summary":
        summary([(a.split("=", 1)[0], load(a.split("=", 1)[1])) for a in sys.argv[2:]])
        return
    frames = []
    for a in sys.argv[1:]:
        name, path = a.split("=", 1)
        frames.append((name, load(path)))
    names = [n for n, _ in frames]
    w = 48
    print("Clocks in millions; target %.2f M (60 Hz at 100 MHz)\n" % (TARGET / 1e6))
    print("| Class | " + " | ".join(names) + " |")
    print("|---|" + "---:|" * len(names))
    used = set()
    group = None
    rows = []
    for label, keys in PARTITION:
        if keys is None:
            group = label
            # the group's sum: the keys of the lines below it up to the next group
            gkeys = []
            for l2, k2 in PARTITION[PARTITION.index((label, keys)) + 1:]:
                if k2 is None:
                    break
                gkeys += k2
            rows.append(("**" + label + "**", [sum(d[k] for k in gkeys) for _, d in frames], True))
        else:
            used.update(keys)
            rows.append((label, [sum(d[k] for k in keys) for _, d in frames], False))
    for label, vals, bold in rows:
        cells = [("**%s**" % m(v)) if bold else m(v) for v in vals]
        print("| " + label + " | " + " | ".join(cells) + " |")
    tot = [d["total"] for _, d in frames]
    print("| **Total, epoch to fence** | " + " | ".join("**%s**" % m(t) for t in tot) + " |")
    print("| frames per second | " + " | ".join("%.1f" % (1e8 / t) for t in tot) + " |")
    for (n, d), t in zip(frames, tot):
        s = sum(d[k] for k in used)
        if s != t:
            print(f"WARNING: {n}: the classes sum to {s}, the total is {t}")
    print("\nFloors (the clocks each unit's work takes at its peak rate)\n")
    print("| Unit | " + " | ".join(names) + " |")
    print("|---|" + "---:|" * len(names))
    fl = [floors(d) for _, d in frames]
    for i in range(len(fl[0])):
        print("| " + fl[0][i][0] + " | " + " | ".join(m(f[i][1]) for f in fl) + " |")
    if "tex_idle_front" in frames[0][1]:
        print("\nTexture cache (every clock from the epoch to the fence once, the fence write aside)\n")
        print("| | " + " | ".join(names) + " |")
        print("|---|" + "---:|" * len(names))
        tex = [
            ("**busy**", lambda d: d["cache_passes"] + d["cache_waits"], True),
            ("  passes", lambda d: d["cache_passes"], False),
            ("  pair refused: a pair taking its lines", lambda d: d["cache_waits_steps"], False),
            ("  pair refused: the queue full (its head waits for lines)", lambda d: d["cache_waits_full"], False),
            ("  pair refused: other (lookups catching up)",
             lambda d: d["cache_waits"] - d["cache_waits_steps"] - d["cache_waits_full"], False),
            ("**no pair to take**", lambda d: sum(d[k] for k in d if k.startswith("tex_idle_")), True),
            ("  front half", lambda d: d["tex_idle_front"], False),
            ("  record fetch, record setup", lambda d: d["tex_idle_fetch"], False),
            ("  state change: waiting for a slot", lambda d: d["tex_idle_slot"], False),
            ("  state change: snapshot, level bases", lambda d: d["tex_idle_snap"], False),
            ("  clears", lambda d: d["tex_idle_clear"], False),
            ("  other idle (tile load, tile end, frame end)", lambda d: d["tex_idle_idle"], False),
            ("  renderer stalled", lambda d: d["tex_idle_stall"], False),
            ("  rows issued (pipeline filling)", lambda d: d["tex_idle_rows"], False),
            ("  empty quads, record starts", lambda d: d["tex_idle_walk"], False),
        ]
        for label, f, bold in tex:
            cells = [("**%s**" % m(f(d))) if bold else m(f(d)) for _, d in frames]
            print("| " + label + " | " + " | ".join(cells) + " |")
    print("\nWork\n")
    print("| | " + " | ".join(names) + " |")
    print("|---|" + "---:|" * len(names))
    work = [
        ("triangles in / culled", lambda d: "%d / %d" % (d["triangles"], d["discarded"])),
        ("tile references", lambda d: "%d" % d["tile_refs"]),
        ("state snapshots loaded", lambda d: "%d" % d["snapshots"]),
        ("quads covered / empty", lambda d: "%d / %d" % (d["quads_covered"], d["quads_empty"])),
        ("pixels written", lambda d: "%d" % d["pixels"]),
        ("lane operations (both lanes)", lambda d: "%d" % sum(d["lane_ops"])),
        ("clocks a lane refused a pixel", lambda d: "%d / %d" % tuple(d["lane_waits"])),
        ("texture cache passes / misses", lambda d: "%d / %d" % (d["cache_passes"], d["cache_misses"])),
        ("DDR beats read / written (M)", lambda d: "%.2f / %.2f" % (
            sum(d[f"beats_{i}"][0] for i in range(8) if f"beats_{i}" in d) / 1e6, sum(d[f"beats_{i}"][1] for i in range(8) if f"beats_{i}" in d) / 1e6)),
        ("front clocks per surviving triangle", lambda d: "%.0f" % (
            sum(d[k] for k in ("front_fp", "front_int", "front_slots", "front_bin", "front_other"))
            / max(d["triangles"] - d["discarded"], 1))),
        # early depth rejection, measured: quads none of whose pixels passes the depth test as it
        # stands in the lanes when the stepper emits them, and their emissions (with the walker's
        # own rejection in the RTL, what it leaves)
        ("early Z: quads / in states it can use", lambda d: "%d / %d" % tuple(d["ez_quads"]) if "ez_quads" in d else "-"),
        ("early Z: quads rejected / their emissions", lambda d: "%d / %d (%.1f %%)" % (
            d["ez_stale"][0], d["ez_stale"][1], 100 * d["ez_stale"][1] / max(d["ez_emissions"], 1)) if "ez_stale" in d else "-"),
        ("early Z, depth in order: emissions", lambda d: "%d" % d["ez_inorder"][1] if "ez_inorder" in d else "-"),
        ("early Z: quads the walker rejected", lambda d: "%d" % d["ez_rtl"] if "ez_rtl" in d else "-"),
    ]
    for label, f in work:
        print("| " + label + " | " + " | ".join(f(d) for _, d in frames) + " |")


if __name__ == "__main__":
    main()
