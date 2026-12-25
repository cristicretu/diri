#!/usr/bin/env python3
"""A/B timing of the accessibility read behind cua_observe, and a check that both sides read the
same tree.

    cd diri-odin/cua && ./build.sh            # builds build/cua_shims.a
    python3 bench/ax_tree_bench.py --base /path/to/other/cua_shims.a

Safe to run while someone uses the Mac: it reads the tree of its own fixture (tests/mail_fixture.m,
off every display, may not be activated, window refuses key) and never captures the screen, sends
input or moves focus. It fails if the fixture ever became key or active.
"""
import argparse, json, os, plistlib, signal, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
CUA = os.path.dirname(HERE)
FRAMEWORKS = ("Cocoa Carbon ApplicationServices CoreAudio CoreGraphics QuartzCore Metal ScreenCaptureKit "
              "Vision ImageIO UniformTypeIdentifiers AVFoundation CoreMedia CoreVideo").split()


def clang(src, out, *extra):
    subprocess.run(["clang", "-O2", "-fobjc-arc", "-mmacosx-version-min=14.0", src, *extra, "-o", out], check=True)


def pct(v, q):
    v = sorted(v)
    return v[min(len(v) - 1, int(len(v) * q))]


def fixture(tmp, name, env):
    app = os.path.join(tmp, name + ".app")
    exe = os.path.join(app, "Contents", "MacOS", "MailFix")
    os.makedirs(os.path.dirname(exe))
    with open(os.path.join(app, "Contents", "Info.plist"), "wb") as f:
        plistlib.dump({"CFBundleIdentifier": "dev.diri.bench.mailfix", "CFBundleName": "MailFix",
                       "CFBundleExecutable": "MailFix", "CFBundlePackageType": "APPL",
                       "LSBackgroundOnly": True}, f)
    os.link(os.path.join(tmp, "MailFix"), exe)
    clean = {k: v for k, v in os.environ.items() if not k.startswith("FIX_")}
    proc = subprocess.Popen([exe], env={**clean, "FIX_LIFE_S": "120", **env},
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    log = app + ".log"
    for _ in range(200):
        if os.path.exists(log):
            for line in open(log):
                if line.startswith("window:"):
                    time.sleep(0.6)  # first layout
                    return proc, int(line.split(":")[1]), log
        time.sleep(0.05)
    proc.kill()
    sys.exit("fixture did not start")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base", required=True, help="cua_shims.a to compare against")
    ap.add_argument("--new", default=os.path.join(CUA, "build", "cua_shims.a"))
    ap.add_argument("--rounds", type=int, default=8)
    ap.add_argument("--reads", type=int, default=12)
    a = ap.parse_args()
    fw = [x for f in FRAMEWORKS for x in ("-framework", f)]
    bad = 0
    with tempfile.TemporaryDirectory(prefix="diri-axbench-") as tmp:
        clang(os.path.join(CUA, "tests", "mail_fixture.m"), os.path.join(tmp, "MailFix"), "-framework", "Cocoa")
        sides = {}
        for side, lib in (("base", a.base), ("new", a.new)):
            sides[side] = os.path.join(tmp, side)
            clang(os.path.join(HERE, "ax_tree_bench.m"), sides[side], lib, *fw)
        cases = [("mail 5000 rows", {}, None), ("mail 50 rows", {"FIX_ROWS": "50"}, None),
                 ("empty list", {"FIX_ROWS": "0"}, None), ("find Invoice, 20 rows", {"FIX_ROWS": "20"}, "Invoice"),
                 ("find Reply|status", {}, "Reply|status"), ("slow controls 2ms", {"FIX_SLOW_US": "2000"}, None)]
        print(f"{'case':<22}{'base p50/p95':>18}{'new p50/p95':>18}  nodes  tree")
        for i, (name, env, find) in enumerate(cases):
            proc, wid, log = fixture(tmp, f"MailFix{i}", env)
            try:
                ms, trees = {"base": [], "new": []}, set()
                for r in range(a.rounds):
                    for side in (("base", "new"), ("new", "base"))[r % 2]:
                        cmd = [sides[side], str(proc.pid), str(wid), str(a.reads)] + ([find] if find else [])
                        head, tree = subprocess.run(cmd, check=True, capture_output=True, text=True).stdout.split("\n", 1)
                        ms[side] += json.loads(head)["ms"][1:]  # the first read finds the window
                        trees.add(tree)
                same = len(trees) == 1 and len(tree) > 0
                took = [l for l in open(log) if l.startswith(("KEY", "ACTIVATED", "mouse", "key:"))]
                bad += (not same) + bool(took)
                col = {s: f"{pct(ms[s], .5):.1f} / {pct(ms[s], .95):.1f}" for s in ms}
                print(f"{name:<22}{col['base']:>18}{col['new']:>18}  {tree.count(chr(10)):>5}  "
                      f"{'same' if same else 'DIFFERENT'}{'  TOOK FOCUS' if took else ''}", flush=True)
            finally:
                proc.send_signal(signal.SIGTERM)
                proc.wait()
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
