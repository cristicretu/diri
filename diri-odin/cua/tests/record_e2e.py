#!/usr/bin/env python3
"""Records a real macOS app with cua_record and checks the video (opt-in, macOS only).

  DIRI_CUA_TEST_RECORD=1 python3 tests/record_e2e.py [--bin ../build/cua/diri-cua] [--keep DIR]

Needs Screen Recording and Accessibility for the terminal, and ffmpeg. Builds
tests/record_fixture.m in a temp folder; its window opens behind every other window and never
comes to the front. Everything started here is stopped and removed at the end.
"""

import argparse
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time

from ext_e2e import FAILS, HERE, Mcp, Stuck, check, wait_for

W, H = 64, 36  # videos are read back at this size


def read(video):
    """Frame times, and the frames as rows of RGB bytes."""
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v", "-show_entries", "frame=pts_time",
                          "-of", "csv=p=0", video], capture_output=True, text=True, check=True).stdout.split()
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", video, "-fps_mode", "passthrough", "-vf", f"scale={W}:{H}",
                          "-f", "rawvideo", "-pix_fmt", "rgb24", "-"], capture_output=True, check=True).stdout
    n = W * H * 3
    return [float(x.strip(",")) for x in out], [raw[i:i + n] for i in range(0, len(raw), n)]


def share(frame, rgb):
    """How much of a frame is close to one of pure red, green or blue."""
    hit = 0
    for i in range(0, len(frame), 3):
        p = frame[i:i + 3]
        hit += p[rgb] > 150 and all(p[c] < 110 for c in range(3) if c != rgb)
    return hit / (W * H)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=os.path.join(HERE, "..", "..", "build", "cua", "diri-cua"))
    ap.add_argument("--keep", default="", help="copy the videos here")
    a = ap.parse_args()
    if sys.platform != "darwin" or os.environ.get("DIRI_CUA_TEST_RECORD") != "1":
        print("SKIP: set DIRI_CUA_TEST_RECORD=1 on macOS")
        return 0
    tmp = tempfile.mkdtemp(prefix="dr", dir="/tmp")
    app = m = None
    try:
        macos = f"{tmp}/RecordFixture.app/Contents/MacOS"
        os.makedirs(macos)
        with open(f"{tmp}/RecordFixture.app/Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleIdentifier": "dev.diri.cua-record-fixture", "CFBundleExecutable": "RecordFixture",
                           "CFBundleName": "RecordFixture", "CFBundlePackageType": "APPL", "LSUIElement": True}, f)
        subprocess.run(["/usr/bin/clang", "-fobjc-arc", "-framework", "Cocoa", os.path.join(HERE, "record_fixture.m"),
                        "-o", f"{macos}/RecordFixture"], check=True)
        app = subprocess.Popen([f"{macos}/RecordFixture"], stderr=subprocess.DEVNULL)

        env = dict(os.environ, DIRI_CUA_RECORDINGS_DIR=f"{tmp}/rec", DIRI_CUA_COORD_DIR=f"{tmp}/c", DIRI_CUA_TRACE_DIR=f"{tmp}/t",
                   DIRI_CUA_LABEL="Record test", DIRI_CUA_AGENT="Claude")
        for k in ("DIRI_SOCKET", "DIRIJOR_SOCKET", "DIRI_SESSION_ID", "DIRIJOR_SESSION_ID"):
            env.pop(k, None)
        m = Mcp(os.path.abspath(a.bin), env)
        perms = json.loads(m.tool("check_permissions")[0])
        if not (perms["accessibility"] and perms["screen_recording"]):
            print("SKIP: this terminal needs Screen Recording and Accessibility")
            return 0
        surface = wait_for("the fixture's window", lambda: re.search(r"win:\d+", m.tool("cua_list_surfaces", filter="Record One")[0])).group(0)
        m.tool("cua_observe", surface=surface)

        def record(title, button, secs):
            m.tool("cua_record", action="start", title=title, surface=surface)
            text, err, _ = m.tool("cua_act", surface=surface, actions=[{"op": "click", "name": button}])
            check(f"{title}: clicked {button}", not err, text)
            time.sleep(secs)
            video = json.loads(m.tool("cua_record", action="stop")[0])["video"]
            if a.keep:
                os.makedirs(a.keep, exist_ok=True)
                shutil.copy(video, os.path.join(a.keep, f"{title}.mp4"))
            return read(video)

        times, frames = record("motion", "Animate", 3.5)
        fps = len(times) / times[-1]
        check("motion: at least 15 frames a second", fps >= 15, f"{fps:.1f} fps")
        check("motion: the moving box is in the video", max(share(f, 2) for f in frames) > 0.005)

        _, frames = record("sheet", "Sheet", 3)
        reds = [share(f, 0) for f in frames]
        check("sheet: an attached sheet is in the video", max(reds) > 0.03, max(reds))
        check("sheet: it is gone once dismissed", reds[-1] < 0.01, reds[-1])

        _, frames = record("replace", "Replace", 2)
        greens = [share(f, 1) for f in frames]
        check("replace: the new window takes over", greens[0] < 0.01 and greens[-1] > 0.2, (greens[0], greens[-1]))
    except Stuck as e:
        check("finished without getting stuck", False, str(e))
    finally:
        if m:
            m.close()
        if app:
            app.kill()
            app.wait()
        shutil.rmtree(tmp, ignore_errors=True)
    print(f"{len(FAILS)} failed" if FAILS else "all passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
