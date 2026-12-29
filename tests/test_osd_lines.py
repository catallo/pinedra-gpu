"""A game's own lines in MiSTer's OSD (doc/CORE.md section 6, "A program's own OSD lines"): the layout of the
core's string in its two parts (fpga/mkconfstr.py), the SDK's file of the core's own lines behind a game's, the
tool that puts a game's lines into the core (sdk/standalone/pinedra_osd.py), the launcher's part and the driver's
two calls (driver/src/osd.c), each on the host with a stand-in for the core."""
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
MK = os.path.join(ROOT, "fpga", "mkconfstr.py")
sys.path.insert(0, os.path.join(ROOT, "tests", "osd"))
import main_menu  # noqa: E402  (main's two counts of the menu's lines)
HEAD = 96                                          # the string's characters that are the core's alone
ROOM = 1024 - HEAD - 1                             # a program's text, and its zero


def string_of(name, *more):
    with tempfile.TemporaryDirectory() as d:
        out = os.path.join(d, "s.hex")
        subprocess.run([sys.executable, MK, os.path.join(ROOT, "fpga", "confstr", name), out, *more],
                       check=True, stdout=subprocess.DEVNULL, cwd=d)
        b = bytes(int(l, 16) for l in open(out))
        rest = open(os.path.join(d, "rest.txt")).read() if "--rest" in more else None
    return b[:b.index(0)].decode("ascii"), b, rest


VARIANTS = (("pinedra.txt", ()), ("sdk.txt", ()), ("pinedra.txt", ("--es2",)),
            ("pinedra.txt", ("--name", "Pinedra Collection")), ("sdk.txt", ("--name", "Pinedra SDK 100 MHz")))

GAME = """detail = Detail: Low, Medium, High
refresh = Refresh rate: 60 Hz, 50 Hz
-
coin = Insert coin
game = Load game: *.iso, *.zip
[Sound]
music = Music: On, Off
test = Sound test
[Extras]
cheat = Big heads: Off, On
"""


def title(item):
    """What the OSD shows of an item: a file's (SC0,ISO,Label) stands behind its extensions."""
    return item.split(",")[2 if item.startswith("SC") else 1]


def test_the_strings_two_parts():
    for name, more in VARIANTS:
        s, b, _ = string_of(name, *more)
        head, rest = s[:HEAD], s[HEAD:]
        assert head.endswith(";") and rest, name
        items = head.split(";")[2:-1]              # behind the name and the core's own options field
        assert re.fullmatch(r"(?:[Hh].)*-\.*", items[-1]), "%s: the core's part ends with its filled separator" % name
        assert not any(i.lstrip("HhDd0123456789").startswith(("J", "j", "V", "I")) for i in items), name
        tail = rest.split(";")
        assert [i[:2] for i in tail[-3:]] == ["J,", "jn", "V,"], "%s: what main does not draw stands at the end" % name
        assert all(items) and all(tail), "%s: an empty item ends main's reading of the menu" % name
        assert len(rest) <= ROOM and len(b) == 1024 and not any(b[len(s):]), name
        assert main_menu.in_step(s) is None, "%s: %s" % (name, main_menu.in_step(s))


def test_main_takes_the_line_it_draws():
    """Main counts the menu's lines one way when it draws them and another when one is chosen (tests/osd/
    main_menu.py): with a game's lines in the text both must give the same item, on every page."""
    tool = os.path.join(ROOT, "sdk", "standalone", "pinedra_osd.py")
    with tempfile.TemporaryDirectory() as d:
        game = os.path.join(d, "osd.txt")
        open(game, "w").write(GAME)
        for name, more in VARIANTS:
            s, _, _ = string_of(name, *more)
            head, rest = s[:HEAD], s[HEAD:]
            short = "".join(i + ";" for i in rest.split(";") if i and "CRT " not in i)
            open(os.path.join(d, "rest.txt"), "w").write(short.replace(";", ";\n"))
            out = subprocess.run([sys.executable, "-I", tool, "text", game, "--rest", os.path.join(d, "rest.txt")],
                                 check=True, capture_output=True, text=True,
                                 env=dict(os.environ, PND_OSD_MEM=os.devnull)).stdout.split("\n")[0]
            assert out.endswith(short) and "P2,Sound;" in out and "P3,Extras;" in out, name
            whole = head + out
            assert main_menu.in_step(whole) is None, "%s: %s" % (name, main_menu.in_step(whole))
            lines = [i for i, can in main_menu.drawn(whole, 0, 3) if can]
            assert [title(i) for i in lines[-6:]] == ["Detail", "Refresh rate", "Insert coin", "Load game", "Sound", "Extras"] or \
                [title(i) for i in lines[:7]][-7:] == ["Detail", "Refresh rate", "Insert coin", "Load game", "Sound", "Extras", "Video"], \
                "%s: %s" % (name, lines)
            assert [i.split(",")[1] for i, can in main_menu.drawn(whole, 2) if can] == ["Music", "Sound test"], name
    # the layout a first test core had, with the buttons' names, the version and a filling item before the game's
    # lines: main took the item four lines up (seen on the device). The check must find it
    old = ("Pinedra SDK;;-;J,A,B;jn,A,B;V,v1.6.5;I,....;O[26:25],Detail,Low,Medium,High;O[27],Refresh rate,60 Hz,50 Hz;"
           "R[29],Insert coin;P2,Sound;P2O[30],Music,On,Off;P1,Video;P1O[7],Aspect ratio,Original,Full screen;")
    assert main_menu.chosen(old, 4) == "O[26:25],Detail,Low,Medium,High" and main_menu.chosen(old, 0) == "J,A,B"
    assert "page 0, line 0" in main_menu.in_step(old)


def test_the_builder_and_the_tool_refuse_an_order_main_gets_wrong():
    tool = os.path.join(ROOT, "sdk", "standalone", "pinedra_osd.py")
    with tempfile.TemporaryDirectory() as d:
        for text, why in (("Pinedra X;;-;\n@lines\nJ,A;\nO[1],A,B,C;\n", "does not draw"),
                          ("Pinedra X;;-;\nJ,A;\n@lines\nO[1],A,B,C;\n", "separator"),
                          ("Pinedra X;;O[1],A,B,C;\n@lines\nJ,A;\n", "separator")):
            src = os.path.join(d, "bad.txt")
            open(src, "w").write(text)
            r = subprocess.run([sys.executable, MK, src, os.path.join(d, "bad.hex")], capture_output=True, text=True, cwd=d)
            assert r.returncode != 0 and why in r.stderr, (text, r.stderr)
        game = os.path.join(d, "osd.txt")
        open(game, "w").write(GAME)
        open(os.path.join(d, "rest.txt"), "w").write("J,A,B;\nP1,Video;\nP1O[7],Aspect ratio,Original,Full screen;\n")
        r = subprocess.run([sys.executable, "-I", tool, "text", game, "--rest", os.path.join(d, "rest.txt")],
                           capture_output=True, text=True, env=dict(os.environ, PND_OSD_MEM=os.devnull))
        assert r.returncode != 0 and "stands at the end" in r.stderr, r.stderr


def test_the_sdks_video_lines_are_the_cores():
    s, _, rest = string_of("sdk.txt", "--rest", "rest.txt")
    committed = open(os.path.join(ROOT, "sdk", "standalone", "osd_video.txt")).read()
    assert rest == committed, "sdk/standalone/osd_video.txt: write it again with fpga/mkconfstr.py --rest"
    lines = "".join(l.strip() for l in committed.splitlines() if l.strip() and not l.startswith("#"))
    assert lines.rstrip(";") == s[HEAD:].rstrip(";")


def run_script(name):
    r = subprocess.run(["bash", os.path.join(ROOT, "tests", "osd", name), ROOT], capture_output=True, text=True)
    bad = [l for l in r.stdout.splitlines() if l.startswith("NOT OK")]
    assert r.returncode == 0 and not bad, "%s: %s %s" % (name, bad or r.stdout[-300:], r.stderr[-300:])


def test_the_tool():
    run_script("tool_test.sh")


def test_the_launcher():
    run_script("launcher_test.sh")


def test_the_drivers_calls():
    cc = shutil.which("cc") or shutil.which("gcc")
    if not cc:
        print("  (no C compiler: skipped)")
        return
    with tempfile.TemporaryDirectory() as d:
        exe = os.path.join(d, "osdtest")
        subprocess.run([cc, "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-pthread", "-o", exe,
                        os.path.join(ROOT, "driver", "tools", "osdtest.c"),
                        os.path.join(ROOT, "driver", "src", "osd.c")], check=True)
        r = subprocess.run([exe], capture_output=True, text=True)
        assert r.returncode == 0 and r.stdout.strip().endswith("PASS"), r.stdout


def test_the_drivers_calls_without_the_core():
    cc = shutil.which("cc") or shutil.which("gcc")
    if not cc:
        print("  (no C compiler: skipped)")
        return
    with tempfile.TemporaryDirectory() as d:
        exe = os.path.join(d, "osdlosttest")
        subprocess.run([cc, "-std=gnu11", "-O1", "-pthread", "-o", exe,
                        os.path.join(ROOT, "driver", "tools", "osdlosttest.c"),
                        os.path.join(ROOT, "driver", "src", "osd.c")], check=True)
        r = subprocess.run([exe], capture_output=True, text=True)
        assert r.returncode == 0 and r.stdout.count("PASS") == 3, r.stdout + r.stderr
