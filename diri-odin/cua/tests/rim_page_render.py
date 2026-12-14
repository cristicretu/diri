#!/usr/bin/env python3
"""Renders the browser edge light (pageCursor / pageRelease in ../chrome-ext/background.js) on a
local fixture page in headless Chrome, and checks it costs nothing once the agent lets go.

  python3 tests/rim_page_render.py --out /tmp/rim-page [--chrome PATH] [--frames]

Writes before.png / after.png (light and dark pages), multi.png (three agents, three tabs side by
side), and with --frames f-NNNN.png at 30 fps: the light arriving, moving, and leaving. Time is
driven by hand (every animation paused and stepped), so frames are exact.

Checks, in real time: the lumps stop moving 8 s after the last action; after release the cursor
host is gone and the page has no animations left. Stepped: a lump passes every corner without
jumping (what it lights moves only as far as the lump does).

Uses a scratch profile in a temp dir; Chrome runs headless (no window) and is killed at the end.
"""

import argparse
import base64
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from ext_e2e import WS, cdp_targets  # noqa: E402

CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
FAILS = []


def page_fn(src, name):
    m = re.search(r"^function " + name + r"\(.*?^}\n", src, re.S | re.M)
    if not m:
        sys.exit(f"{name} not found in background.js")
    return m.group(0)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    if not ok:
        FAILS.append(what)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--chrome", default=os.environ.get("DIRI_CUA_TEST_CHROME", CHROME))
    ap.add_argument("--frames", action="store_true")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    src = open(os.path.join(HERE, "..", "chrome-ext", "background.js")).read()
    fns = page_fn(src, "pageCursor") + page_fn(src, "pageRelease")
    fixture = "file://" + os.path.join(HERE, "rim_fixture.html")

    tmp = tempfile.mkdtemp(prefix="diri-rim-")
    port = free_port()
    chrome = subprocess.Popen([a.chrome, "--headless=new", f"--remote-debugging-port={port}", f"--user-data-dir={tmp}",
                               "--no-first-run", "--no-default-browser-check", "--window-size=960,620",
                               "--force-device-scale-factor=2", "--hide-scrollbars", "about:blank"],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        for _ in range(100):
            try:
                pages = [t for t in cdp_targets(port) if t["type"] == "page"]
                if pages:
                    break
            except OSError:
                pass
            time.sleep(0.1)
        ws = WS(pages[0]["webSocketDebuggerUrl"])
        ws.send("Page.enable")

        def load(dark):
            url = fixture + ("?dark" if dark else "")
            ws.send("Page.navigate", {"url": "about:blank"})
            ws.send("Page.navigate", {"url": url})
            for _ in range(100):
                if ws.eval("location.href + ' ' + document.readyState") == url + " complete":
                    break
                time.sleep(0.05)
            ws.eval(fns + "; window.pageCursor = pageCursor; window.pageRelease = pageRelease; true")

        def shot(name):
            r = ws.send("Page.captureScreenshot", {"format": "png"})
            open(os.path.join(a.out, name + ".png"), "wb").write(base64.b64decode(r["result"]["data"]))

        # The agent clicks "Place order"; every animation is then paused and stepped by hand.
        def act(tint, who):
            ws.eval(f"""(() => {{
              pageCursor('#go', .5, .5, '{tint}', '{who}', true, 'arrow', '', '', 0, {{x: 640, y: 120}});
              const sh = document.getElementById('__diri_cursor').__sh;
              window.__anims = sh.getAnimations({{subtree: true}}).map((x) => (x.pause(), [x, x.currentTime]));
              return window.__anims.length; }})()""")

        def at(ms, no_rim=False):
            ws.eval(f"""(() => {{
              for (const [x, base] of window.__anims) x.currentTime = Math.max(0, (base || 0) + {ms} - (x.__from || 0));
              const sh = document.getElementById('__diri_cursor') && document.getElementById('__diri_cursor').__sh;
              if (sh && {str(no_rim).lower()}) sh.querySelector('.rim').style.display = 'none';
              return true; }})()""")

        def release(ms_now):
            ws.eval(f"""(() => {{
              pageRelease();
              const h = document.getElementById('__diri_cursor');
              for (const x of h.__sh.getAnimations({{subtree: true}})) {{
                if (window.__anims.some(([y]) => y === x)) continue;
                x.pause(); x.__from = {ms_now}; window.__anims.push([x, 0]);
              }}
              return true; }})()""")

        for dark in (False, True):
            sfx = "-dark" if dark else ""
            load(dark)
            act("D97857", "")
            at(1500, no_rim=True)
            shot("before" + sfx)
            load(dark)
            act("D97857", "")
            at(4200)
            shot("after" + sfx)

        for i, (tint, who) in enumerate((("D97857", "Claude"), ("4F8FFA", "Gemini"), ("059669", "Codex"))):
            load(True)
            act(tint, who)
            at(4200 + i * 9000)
            shot(f"multi-{i}")

        if a.frames:
            load(True)
            act("D97857", "")
            n, t, live, released = 0, 0, 4000, False
            while t <= live + 700 + 400:
                if t > live and not released:
                    release(t)
                    released = True
                at(t)
                shot(f"f-{n:04d}")
                n += 1
                t = round(n * 1000 / 30)

        # Stepped: one lump through each corner. Where each edge's copy of it lands on screen (its box,
        # clipped to the page) moves a few pixels for a few pixels of travel, never jumps to the
        # next edge.
        load(True)
        act("D97857", "")
        corners = """(() => {
          const sh = document.getElementById('__diri_cursor').__sh, W = innerWidth, H = innerHeight, P = 2 * (W + H);
          const els = [...sh.querySelectorAll('.rim i')].filter((e, n) => n % 5 === 0); // lump 0: 64 s round, clockwise
          const seen = (s) => els.map((el) => {
            el.getAnimations()[0].currentTime = 64000 * (((s % P) + P) % P) / P;
            const r = el.getBoundingClientRect(), x0 = Math.max(r.left, 0), y0 = Math.max(r.top, 0);
            const x1 = Math.min(r.right, W), y1 = Math.min(r.bottom, H);
            return +getComputedStyle(el).opacity > 0 && x1 > x0 && y1 > y0 ? [x0, y0, x1, y1] : null;
          });
          let worst = 0;
          // At a corner, the copies on both its edges sit on it.
          [[W, W, 0], [W + H, W, H], [2 * W + H, 0, H], [P, 0, 0]].forEach(([c, x, y]) => {
            seen(c);
            const on = els.filter((el) => { const r = el.getBoundingClientRect(); return Math.hypot((r.left + r.right) / 2 - x, (r.top + r.bottom) / 2 - y) < 1.5; });
            if (on.length !== 2) worst = Math.max(worst, 1e3);
          });
          for (const c of [W, W + H, 2 * W + H, P]) for (const d of [-60, -3, 0, 3]) {
            const a = seen(c + d), b = seen(c + d + 3);
            a.forEach((ra, k) => {
              const rb = b[k];
              if (!ra !== !rb) worst = Math.max(worst, 1e3);
              else if (ra) worst = Math.max(worst, ...ra.map((v, j) => Math.abs(v - rb[j])));
            });
          }
          return worst; })()"""
        worst = ws.eval(corners)
        check(worst <= 4, f"a lump turns every corner without jumping (largest move {worst:.1f} px for 3 px of travel)")
        ws.send("Emulation.setDeviceMetricsOverride", {"width": 700, "height": 430, "deviceScaleFactor": 2, "mobile": False})
        time.sleep(0.2)
        worst = ws.eval(corners)
        ws.send("Emulation.clearDeviceMetricsOverride")
        check(worst <= 4, f"... and still does after the tab is resized ({worst:.1f} px)")

        # Real time: rests after 8 s, and nothing is left once the agent lets go.
        load(False)
        ws.eval("pageCursor('#go', .5, .5, 'D97857', '', true, 'arrow', '', '', 0, null); true")
        time.sleep(0.5)
        moving = ws.eval("[...document.getElementById('__diri_cursor').__sh.querySelectorAll('.rim i')].map((e) => e.getAnimations()[0].playState).join()")
        check(moving == ",".join(["running"] * 20), f"lumps move while the agent acts ({moving})")
        time.sleep(8.2)
        rest = ws.eval("[...document.getElementById('__diri_cursor').__sh.querySelectorAll('.rim i')].map((e) => e.getAnimations()[0].playState).join()")
        check(rest == ",".join(["paused"] * 20), f"lumps rest 8 s after the last action ({rest})")
        lay = ws.eval("(() => { const r = document.getElementById('go').getBoundingClientRect(); return [r.x, r.y, document.documentElement.scrollWidth, document.documentElement.scrollHeight].join(); })()")
        ws.eval("document.getElementById('__diri_cursor').remove(); true")
        bare = ws.eval("(() => { const r = document.getElementById('go').getBoundingClientRect(); return [r.x, r.y, document.documentElement.scrollWidth, document.documentElement.scrollHeight].join(); })()")
        check(lay == bare, f"no layout shift ({lay} vs {bare})")
        ws.eval("pageCursor('#go', .5, .5, 'D97857', '', true, 'arrow', '', '', 0, null); true")
        pe = ws.eval("getComputedStyle(document.getElementById('__diri_cursor')).pointerEvents")
        check(pe == "none", "the overlay takes no pointer events")
        hit = ws.eval("(() => { const r = document.getElementById('go').getBoundingClientRect(); return document.elementFromPoint(r.x + 4, r.y + 4).id; })()")
        check(hit == "go", f"clicks reach the page under the light ({hit})")
        ws.eval("pageRelease(); true")
        time.sleep(1.0)
        gone = ws.eval("[!!document.getElementById('__diri_cursor'), document.getAnimations().length].join()")
        check(gone == "false,0", f"released: host removed, no animations left ({gone})")
    finally:
        chrome.kill()
        chrome.wait()
        shutil.rmtree(tmp, ignore_errors=True)
    print("FAILED: " + "; ".join(FAILS) if FAILS else "all checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
