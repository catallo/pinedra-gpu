#!/usr/bin/env python3
"""Summarize per-frame statistics written by replay_trace.py --stats.

  trace_summary.py stats.json [--fps 60] [--record-bytes 200]

Prints averages, medians and maxima of the quantities that size the
hardware, plus the derived rates at the given frame rate.
"""

import argparse
import json
import statistics as st


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("stats", nargs="+")
    ap.add_argument("--fps", type=float, default=60.0)
    ap.add_argument("--record-bytes", type=int, default=200, help="bin record size assumed (SPEC §9.4)")
    ap.add_argument("--skip-empty", action="store_true", help="ignore frames without geometry")
    args = ap.parse_args()
    for path in args.stats:
        fr = json.load(open(path))
        if args.skip_empty:
            fr = [f for f in fr if f["triangles_out"] > 0]
        print("==== %s: %d frames" % (path, len(fr)))

        def row(label, v, unit=""):
            print("  %-22s avg %10.0f  p50 %10.0f  p95 %10.0f  max %10.0f %s"
                  % (label, st.mean(v), st.median(v), sorted(v)[int(len(v) * 0.95)], max(v), unit))

        keys = [("GL calls", "calls"), ("triangles in", "triangles_in"), ("triangles to GPU", "triangles_out"),
                ("  clipped (host)", "clipped"), ("  discarded (GPU)", "gpu_culled"), ("points", "points"),
                ("lines", "lines"), ("DRAW packets", "draws"), ("state packets", "state_packets"),
                ("command words", "command_words"), ("vertex bytes", "vertices_bytes"),
                ("texture uploads", "tex_uploads"), ("texture upload bytes", "tex_upload_bytes")]
        for label, k in keys:
            row(label, [f.get(k, 0) for f in fr])
        for label, k in (("bins: tiles touched", "tiles"), ("bins: records", "records"), ("bins: max per tile", "max_per_tile")):
            row(label, [f["bins"].get(k, 0) for f in fr])
        tri = [f["triangles_out"] for f in fr]
        rec = [f["bins"].get("records", 0) for f in fr]
        print("  tiles per triangle      %.2f" % (sum(rec) / max(1, sum(tri))))
        print("  at %.0f fps: setup %.0f k tri/s (peak %.0f k), vertex writes %.1f MB/s, bin heap peak %.1f MB"
              % (args.fps, st.mean(tri) * args.fps / 1e3, max(tri) * args.fps / 1e3,
                 st.mean([f["vertices_bytes"] for f in fr]) * args.fps / 1e6,
                 max(rec) * args.record_bytes / 1e6))


if __name__ == "__main__":
    main()
