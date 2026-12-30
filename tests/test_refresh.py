"""The driver's refresh times (driver/src/refresh.c) against a made up screen: driver/tools/refreshtest.c."""
import os
import shutil
import subprocess
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def test_the_refresh_times():
    cc = shutil.which("cc") or shutil.which("gcc")
    if not cc:
        print("  (no C compiler: skipped)")
        return
    with tempfile.TemporaryDirectory() as d:
        exe = os.path.join(d, "refreshtest")
        subprocess.run([cc, "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror", "-pthread", "-o", exe,
                        os.path.join(ROOT, "driver", "tools", "refreshtest.c"),
                        os.path.join(ROOT, "driver", "src", "refresh.c"), "-lm"], check=True)
        # real time: a busy machine may hold the test up, so it has three tries
        for _ in range(3):
            r = subprocess.run([exe], capture_output=True, text=True)
            if r.returncode == 0:
                break
        assert r.returncode == 0 and r.stdout.strip().endswith("PASS"), r.stdout + r.stderr
