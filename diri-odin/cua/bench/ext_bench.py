#!/usr/bin/env python3
"""A/B benchmark of the browser extension path on a page that behaves like a real web app.

Each build is a folder with `diri-cua` and `browser-extension/`, as cua/build.sh leaves in
build/cua. Every build gets its own headless browser with a scratch profile; calls alternate
between them, so other work on the machine hits both alike.

  DIRI_CUA_TEST_CHROME=".../Google Chrome for Testing" \\
    python3 bench/ext_bench.py --build base=/path/base --build new=../build/cua --rounds 7

Only 127.0.0.1 pages. Nothing touches the person's browsers, profiles or ~/.diri-odin.
Each step's result is checked, so a build cannot win by answering before the page is done.
"""

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "tests"))
import ext_e2e as E  # noqa: E402

BUSY = "app.html?rows=1500&ticker=100&poll=900&img=30"


class Build:
    """One diri-cua with its extension in its own headless browser."""

    def __init__(self, name, folder, chrome, tmp, page):
        self.name = name
        self.times = {}
        self.split = {}
        binary = os.path.abspath(os.path.join(folder, "diri-cua"))
        home, apps, bridge, prof = (f"{tmp}/{name}/{x}" for x in ("home", "apps", "b", "prof"))
        os.makedirs(f"{apps}/Google Chrome.app")
        os.makedirs(home)
        os.makedirs(f"{prof}/NativeMessagingHosts")
        self.traces = f"{tmp}/{name}/t"
        env = dict(os.environ, HOME=home, DIRI_CUA_SETUP_HOME=home, DIRI_CUA_APPS_DIRS=apps, DIRI_CUA_BRIDGE_DIR=bridge,
                   DIRI_CUA_COORD_DIR=f"{tmp}/{name}/c", DIRI_CUA_NO_CURSOR="1", DIRI_CUA_TRACE_DIR=self.traces,
                   DIRI_REFLEX_SOCKET=f"{tmp}/rx.sock", DIRI_REFLEX_BIN=f"{tmp}/no-reflex")
        for k in ("DIRI_SOCKET", "DIRIJOR_SOCKET", "DIRI_SESSION_ID", "DIRIJOR_SESSION_ID", "DIRI_CUA_LIVE_DIR",
                  "DIRI_CUA_BROWSER", "DIRI_CUA_BROWSER_PROFILE", "DIRI_CUA_CDP_PORT"):
            env.pop(k, None)
        res = json.loads(subprocess.run([binary, "browser-setup"], env=env, capture_output=True, text=True, timeout=30).stdout)
        shutil.copy(f"{home}/Library/Application Support/Google/Chrome/NativeMessagingHosts/dev.diri.odin.json", f"{prof}/NativeMessagingHosts/")
        self.chrome = subprocess.Popen(
            [chrome, "--headless=new", f"--user-data-dir={prof}", f"--load-extension={res['extension_dir']}", "--remote-debugging-port=0",
             "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", "--password-store=basic", page],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env, start_new_session=True)
        socks = lambda: os.path.isdir(bridge) and [f for f in os.listdir(bridge) if f.endswith(".sock")]
        host = E.Host(f"{bridge}/{E.wait_for('the native host', socks, timeout=30)[0]}")
        E.wait_for("the extension's hello", lambda: host.call("status").get("connected"))
        host.s.close()
        self.mcp = E.Mcp(binary, dict(env, DIRI_SESSION_ID=f"lane-{name}", DIRI_CUA_LABEL="Bench", DIRI_CUA_AGENT="Claude", DIRI_CUA_TINT="D97857"))

    def call(self, label, want, tool, **args):
        text, err, ms = self.mcp.tool(tool, **args)
        ok = not err and all(w in text for w in want)
        self.times.setdefault(label, []).append((ms, ok))
        self.split.setdefault(label, []).append(self.last_phases())
        if not ok:
            print(f"  {self.name} {label}: wanted {want}, got: {text[:300]!r}", file=sys.stderr)
        return text

    def last_phases(self):
        f = sorted(os.listdir(self.traces))[-1]
        with open(f"{self.traces}/{f}") as fh:
            return json.loads(fh.read().splitlines()[-1])["ph"]

    def stop(self):
        self.mcp.close()
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(self.chrome.pid, sig)
                self.chrome.wait(3)
            except (ProcessLookupError, PermissionError, subprocess.TimeoutExpired):
                pass


# ── What an agent does ──

def rounds_of(b, base):
    """One call per yield, so builds can take turns call by call."""
    tab = lambda text: re.search(r"\[(tab:b\d+)\]", text).group(1)
    ref = E.ref_of

    text = b.call("open plain page", ["Archive", "Message number 19"], "cua_open", url=f"{base}/app.html"); yield
    b.mcp.tool("cua_close", surface=tab(text)); yield
    text = b.call("open, pictures take 1.5 s", ["Message number 19"], "cua_open", url=f"{base}/app.html?img=1500"); yield
    b.mcp.tool("cua_close", surface=tab(text)); yield
    text = b.call("open, built by 10 timers", ["All parts are in"], "cua_open", url=f"{base}/app.html?parts=10&img=900"); yield
    b.mcp.tool("cua_close", surface=tab(text)); yield
    text = b.call("open, list takes 200 ms", ["Message number 19"], "cua_open", url=f"{base}/app.html?api=200"); yield
    b.mcp.tool("cua_close", surface=tab(text)); yield
    text = b.call("open busy app", ["Message number 19"], "cua_open", url=f"{base}/{BUSY}", max_chars=60000); yield

    s = tab(text)
    act = lambda label, want, *steps: b.call(label, want, "cua_act", surface=s, actions=list(steps), max_chars=4000)
    click = lambda name: {"op": "click", "ref": ref(text, f'button "{name}"')}
    act("busy app: click, shows at once", ["Menu is open"], click("Open menu")); yield
    act("busy app: click, 250 ms request", ["More rows loaded"], click("Load more")); yield
    act("busy app: click, 120 ms timer", ["Draft saved"], click("Save draft")); yield
    act("busy app: click, only a request", ["1/1 steps"], click("Like")); yield
    act("busy app: fill", ["Searching plan"], {"op": "fill", "ref": ref(text, 'searchbox "Search"'), "text": "plan"}); yield
    act("busy app: fill and Enter", ["Results for odin"], {"op": "fill", "ref": ref(text, 'searchbox "Search"'), "text": "odin", "submit": True}); yield
    act("busy app: write in the editor", ["Reply: Thanks"], {"op": "fill", "ref": ref(text, 'textbox "Reply"'), "text": "Thanks"}); yield
    act("busy app: hover", ["1/1 steps"], {"op": "hover", "ref": ref(text, 'button "Open menu"')}); yield
    act("busy app: scroll", ["1/1 steps"], {"op": "scroll", "dy": 600}); yield
    act("busy app: wait 300 ms", ["1/1 steps"], {"op": "wait", "ms": 300}); yield
    b.call("busy app: screenshot", [], "cua_observe", surface=s, mode="screenshot"); yield
    b.mcp.tool("cua_close", surface=s); yield

    text = b.call("open app with a stream", ["Message number 19"], "cua_open", url=f"{base}/app.html?stream=1"); yield
    s = tab(text)
    act("stream app: click, shows at once", ["Menu is open"], click("Open menu")); yield
    act("stream app: click, only a request", ["1/1 steps"], click("Like")); yield
    act("stream app: click, 250 ms request", ["More rows loaded"], click("Load more")); yield
    b.mcp.tool("cua_close", surface=s); yield

    text = b.call("open quiet app", ["Message number 19"], "cua_open", url=f"{base}/app.html"); yield
    s = tab(text)
    act("quiet app: click, shows at once", ["Menu is open"], click("Open menu")); yield
    act("quiet app: click, 250 ms request", ["More rows loaded"], click("Load more")); yield
    act("quiet app: click, needs a frame", ["Panel is open"], click("Show panel")); yield
    act("quiet app: click, dead button", ["changed nothing"], click("Nothing here")); yield
    act("quiet app: click, real input only", ["Trusted clicks: "], click("Real clicks only")); yield
    act("quiet app: 3 steps", ["Reply: Hi", "Menu is open"], click("Open menu"), {"op": "fill", "ref": ref(text, 'searchbox "Search"'), "text": "a"},
        {"op": "fill", "ref": ref(text, 'textbox "Reply"'), "text": "Hi"}); yield
    act("quiet app: link, pictures take 1.5 s", ["Message number 19", "img=1500"], {"op": "click", "ref": re.search(r"\[Reports\]\(@(e\d+)\)", text).group(1)}); yield
    b.mcp.tool("cua_close", surface=s); yield


def pc(v, q):
    v = sorted(v)
    return v[min(len(v) - 1, int(q * len(v)))]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--build", action="append", required=True, help="name=folder with diri-cua and browser-extension/")
    ap.add_argument("--rounds", type=int, default=7)
    ap.add_argument("--phases", action="store_true", help="also print where the time went (median ms per phase)")
    ap.add_argument("--json", default="")
    a = ap.parse_args()
    chrome = os.environ.get("DIRI_CUA_TEST_CHROME", "")
    if not os.path.exists(chrome):
        sys.exit("set DIRI_CUA_TEST_CHROME to Chrome for Testing or Chromium")
    tmp = tempfile.mkdtemp(prefix="dxb", dir="/tmp")
    srv, base = E.serve()
    builds = []
    try:
        for spec in a.build:
            name, folder = spec.split("=", 1)
            builds.append(Build(name, folder, chrome, tmp, f"{base}/writing.html"))
        for r in range(a.rounds + 1):  # the first round warms up and is not counted
            order = builds if r % 2 == 0 else builds[::-1]
            runs = [rounds_of(b, base) for b in order]
            while runs:
                runs = [g for g in runs if next(g, "end") != "end"]
            if r == 0:
                for b in builds:
                    b.times, b.split = {}, {}
        width = max(len(k) for k in builds[0].times)
        print(f"{a.rounds} rounds, ms p50/p95".ljust(width) + "".join(f"{b.name:>18}" for b in builds))
        for k in builds[0].times:
            row = k.ljust(width)
            for b in builds:
                ms = [x for x, _ in b.times[k]]
                bad = sum(not ok for _, ok in b.times[k])
                row += f"{pc(ms, .5):9.0f}/{pc(ms, .95):<6.0f}" + (f"!{bad}" if bad else "  ")
            print(row)
            if a.phases:
                for b in builds:
                    keys = sorted({p for s in b.split[k] for p in s})
                    print("   ", b.name, " ".join(f"{p}={pc([s.get(p, 0) for s in b.split[k]], .5):.0f}" for p in keys if p != "queue"))
        if a.json:
            json.dump({b.name: {k: v for k, v in b.times.items()} for b in builds}, open(a.json, "w"))
        return 1 if any(not ok for b in builds for v in b.times.values() for _, ok in v) else 0
    finally:
        for b in builds:
            b.stop()
        srv.shutdown()
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
