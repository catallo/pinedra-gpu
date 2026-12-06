#!/usr/bin/env python3
"""Run a golden scene on the MiSTer through the core's command ring and compare
the framebuffer and the hardware's bins with the reference model.

    run_ring.py SCENE [--host mister-fpga] [--out DIR]
    run_ring.py FRAMEDIR [--host mister-fpga] [--out DIR]

The scene's command words and memory are moved into the FPGA's half of the
SDRAM (sim/core_ring/ring_scene.py), loaded with tools/core/mister_mem.py,
and a new ring epoch is written to the control block (doc/CORE.md §6). After
the scene's fence the framebuffer is compared word for word; the control
block and the bin heap are read back and decoded (sim/core_ring/check.py),
so setup and binning are checked also for textured scenes, which the
untextured renderer cannot draw yet. The Pinedra core must be loaded.

FRAMEDIR is a game frame packed by tools/core/pack_ring_frame.py (its ring
several times in one session). The fence times, taken on the MiSTer's CPU from
the store that starts the session, give the frame period in clocks of the
100 MHz design clock; the framebuffer is compared with the model's.
"""
import argparse
import gzip
import json
import os
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "sim", "core_ring"))
sys.path.insert(0, os.path.join(ROOT, "model"))
import ring_scene as R                            # noqa: E402
import check as C                                 # noqa: E402
from pinedra.image import write_png               # noqa: E402
from run_frame import sh                          # noqa: E402

HEAP_READ = 2 << 20


def blob_of(words):
    blob = bytearray()
    addrs = sorted(words)
    i = 0
    while i < len(addrs):
        j = i
        while j + 1 < len(addrs) and addrs[j + 1] == addrs[j] + 1:
            j += 1
        data = b"".join(struct.pack("<Q", words[addrs[k]]) for k in range(i, j + 1))
        blob += struct.pack("<II", addrs[i] * 8, len(data)) + data
        i = j + 1
    return bytes(blob)


def fetch(host, addr, n, path):
    sh(host, "python3 /tmp/mister_mem.py read 0x%x %d /tmp/pnd_read.raw" % (addr, n))
    subprocess.run(["scp", "-q", "-o", "BatchMode=yes", "%s:/tmp/pnd_read.raw" % host, path], check=True)
    return open(path, "rb").read()


def game(a):
    d = a.scene.rstrip("/")
    name = os.path.basename(d)
    meta = json.load(open(os.path.join(d, "device.json")))
    fbase, w, h, stride = meta["fb"]
    print("%s: %dx%d, %d ring words (the frame %d times), image %.1f MB"
          % (name, w, h, meta["ring_words"], meta["frames"], meta["image_bytes"] / 1e6))
    blob = "/tmp/pnd_frame.blob.gz"
    subprocess.run(["scp", "-q", "-o", "BatchMode=yes", os.path.join(HERE, "mister_mem.py"), "%s:/tmp/" % a.host],
                   check=True)
    subprocess.run(["scp", "-q", "-o", "BatchMode=yes", os.path.join(d, "device.blob.gz"), "%s:%s" % (a.host, blob)],
                   check=True)
    print(sh(a.host, "python3 /tmp/mister_mem.py load %s; rm -f %s" % (blob, blob)))
    old = int(sh(a.host, "python3 /tmp/mister_mem.py peek 0x%x" % (R.CTRL + 0x30)), 16)
    epoch = (((old >> 20) & 0xFFF) % 0xFFF) + 1
    r = subprocess.run(["ssh", "-o", "BatchMode=yes", a.host, "python3 /tmp/mister_mem.py start 0x%x 0x%x %s 5"
                        % ((epoch << 20) | meta["ring_words"], meta["fence_addr"],
                           ",".join("0x%x" % v for v in meta["fences"]))], capture_output=True, text=True)
    times = [float(l.split()[3]) for l in r.stdout.splitlines() if l.startswith("fence ")]
    if r.returncode:
        print(r.stdout.strip())
    st08 = int(sh(a.host, "python3 /tmp/mister_mem.py peek 0x%x" % (R.CTRL + 0x08)), 16)
    head = int(sh(a.host, "python3 /tmp/mister_mem.py peek 0x%x" % (R.CTRL + 0x38)), 16)
    st18 = int(sh(a.host, "python3 /tmp/mister_mem.py peek 0x%x" % (R.CTRL + 0x18)), 16)
    print("head %d epoch %d | packets %d, overflow %d, bad opcode %d | frame %d since the load, its renderer %d cycles"
          % (head & 0xFFFFFFFF, head >> 32, st18 & 0xFFFFFFFF, (st18 >> 32) & 1, (st18 >> 33) & 1,
             st08 & 0xFFFFFFFF, st08 >> 32))
    # microseconds -> clocks of the 100 MHz design clock
    clk = [round(100 * t) for t in times]
    print("fences after the start: " + ", ".join("{:,}".format(c) for c in clk) + " clocks")
    if len(clk) > 1:
        print("frame period %s clocks (between the last two fences), %.1f fps"
              % ("{:,}".format(clk[-1] - clk[-2]), 1e8 / (clk[-1] - clk[-2])))
    raw = fetch(a.host, fbase, h * stride, os.path.join(a.out, name + "_fb.raw"))
    exp = gzip.open(os.path.join(d, "expect.raw.gz")).read()
    bad = sum(1 for x, y in zip(struct.iter_unpack("<Q", raw), struct.iter_unpack("<Q", exp)) if x != y)

    def rows_of(b):
        return [list(struct.unpack_from("<%dI" % w, b, y * stride)) for y in range(h)]
    write_png(os.path.join(a.out, name + "_device.png"), rows_of(raw))
    if bad:
        write_png(os.path.join(a.out, name + "_model.png"), rows_of(exp))
    print("%d of %d framebuffer words differ from the model" % (bad, len(exp) // 8))
    sys.exit(0 if bad == 0 and r.returncode == 0 else 1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("scene")
    ap.add_argument("--host", default="mister-fpga")
    ap.add_argument("--out", default=".")
    ap.add_argument("--indexed", action="store_true", help="every draw indexed, vertices 4 bytes past a beat")
    a = ap.parse_args()
    if os.path.isdir(a.scene):
        os.makedirs(a.out, exist_ok=True)
        return game(a)
    words, n, exp, (fa, fv), cap = R.ring_image(a.scene, a.indexed)
    fb = cap["fb"]
    # (the framebuffers as the model had them before the first frame and zero fence words: ring_image)
    words[(R.CTRL + 0x20) // 8] = R.RING | (R.ring_size(n) << 32)
    words[(R.CTRL + 0x28) // 8] = R.HEAP | (R.HEAP_SIZE << 32)
    os.makedirs(a.out, exist_ok=True)
    bpath = os.path.join(a.out, a.scene + "_ring.blob")
    open(bpath, "wb").write(blob_of(words))
    recs = sum(len(v) for v in cap["bins"].values())
    print("%s: %dx%d, %d ring words, %d tiles, %d record references" % (a.scene, fb.width, fb.height, n, len(cap["bins"]), recs))
    subprocess.run(["scp", "-q", "-o", "BatchMode=yes", bpath, os.path.join(HERE, "mister_mem.py"), "%s:/tmp/" % a.host],
                   check=True)
    print(sh(a.host, "python3 /tmp/mister_mem.py status"))
    print(sh(a.host, "python3 /tmp/mister_mem.py load /tmp/%s_ring.blob" % a.scene))
    old = int(sh(a.host, "python3 /tmp/mister_mem.py peek 0x%x" % (R.CTRL + 0x30)), 16)
    epoch = (((old >> 20) & 0xFFF) % 0xFFF) + 1
    # epoch and tail share one 32-bit word: one store starts the session (doc/CORE.md §6)
    sh(a.host, "python3 /tmp/mister_mem.py poke 0x%x 0x%x" % (R.CTRL + 0x30, (epoch << 20) | n))
    print("ring: %d words, epoch %d" % (n, epoch))
    print(sh(a.host, "python3 /tmp/mister_mem.py wait 0x%x 0x%x 5" % (fa, fv)))
    print(sh(a.host, "python3 /tmp/mister_mem.py status"))
    head = int(sh(a.host, "python3 /tmp/mister_mem.py peek 0x%x" % (R.CTRL + 0x38)), 16)
    st18 = int(sh(a.host, "python3 /tmp/mister_mem.py peek 0x%x" % (R.CTRL + 0x18)), 16)
    print("head %d epoch %d | packets %d, overflow %d, bad opcode %d"
          % (head & 0xFFFFFFFF, head >> 32, st18 & 0xFFFFFFFF, (st18 >> 32) & 1, (st18 >> 33) & 1))
    # framebuffers (a scene of several frames may use more than one)
    got = {}
    ed = dict(exp)
    for i, f in enumerate(cap["fbs"]):
        fbase = f.base + R.OFF
        sfx = "" if i == 0 else str(i)
        raw = fetch(a.host, fbase, f.height * f.stride, os.path.join(a.out, a.scene + "_ring_fb%s.raw" % sfx))
        for y in range(f.height):
            for x in range(0, f.width, 2):
                got[(fbase + y * f.stride + 4 * x) // 8] = struct.unpack_from("<Q", raw, y * f.stride + 4 * x)[0]

        def rows_of(words_at):
            rows = []
            for y in range(f.height):
                r = []
                for x in range(0, f.width, 2):
                    w = words_at((fbase + y * f.stride + 4 * x) // 8)
                    r += [w & 0xFFFFFFFF, w >> 32]
                rows.append(r)
            return rows
        write_png(os.path.join(a.out, a.scene + "_ring_device%s.png" % sfx), rows_of(lambda ad: got.get(ad, 0)))
        write_png(os.path.join(a.out, a.scene + "_ring_model%s.png" % sfx), rows_of(lambda ad: ed[ad]))
    bad = sum(1 for ad, w in exp if got.get(ad) != w)
    print("%d of %d framebuffer words differ from the model" % (bad, len(exp)))
    # bins
    mem = {}
    # (the core keeps the frames' bins in turn in several parts of the heap: where the last frame's are, its
    # descriptor says, and a scene of several frames may leave them past the first part)
    parts = [(R.CTRL, 0x200, "ctrl"), (R.HEAP, HEAP_READ, "heap")]
    for base, size, tag in parts:
        d = fetch(a.host, base, size, os.path.join(a.out, "%s_ring_%s.raw" % (a.scene, tag)))
        if tag == "ctrl":
            lo = min(struct.unpack_from("<Q", d, 0x180 + 8 * k)[0] & 0xFFFFFFFF for k in (3, 4))
            if lo and not R.HEAP <= lo < R.HEAP + HEAP_READ:
                parts.append((lo & ~0xFFFFF, HEAP_READ, "heap2"))
        for i in range(0, len(d), 8):
            v = struct.unpack_from("<Q", d, i)[0]
            if v:
                mem[(base + i) // 8] = v
    berr = C.check(a.scene, mem)
    sys.exit(0 if berr == 0 and bad == 0 else 1)


if __name__ == "__main__":
    main()
