#!/usr/bin/env python3
"""Dependency-free test runner: runs every test_* function in tests/test_*.py.
`pytest tests/` works too when pytest is installed."""

import importlib.util
import os
import sys
import time
import traceback
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "model"))
sys.path.insert(0, HERE)


def main():
    files = sorted(f for f in os.listdir(HERE) if f.startswith("test_") and f.endswith(".py"))
    if len(sys.argv) > 1:
        files = [f for f in files if any(k in f for k in sys.argv[1:])]
    passed = failed = skipped = 0
    t0 = time.time()
    for fn in files:
        spec = importlib.util.spec_from_file_location(fn[:-3], os.path.join(HERE, fn))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        for name in sorted(dir(mod)):
            if not name.startswith("test_"):
                continue
            fnobj = getattr(mod, name)
            if not callable(fnobj):
                continue
            t = time.time()
            try:
                fnobj()
                passed += 1
                print("PASS %-50s %.2fs" % (fn[:-3] + "::" + name, time.time() - t))
            except unittest.SkipTest as e:
                skipped += 1
                print("SKIP %-50s %s" % (fn[:-3] + "::" + name, e))
            except Exception:
                failed += 1
                print("FAIL %s" % (fn[:-3] + "::" + name))
                traceback.print_exc()
    print("%d passed, %d failed%s in %.1fs" % (passed, failed, ", %d skipped" % skipped if skipped else "", time.time() - t0))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
