#!/usr/bin/env python3
"""End-to-end tests for computer use in the person's browser: waits, screenshots, custom
checkboxes, clicks in screenshot pixels, and clicks a page ignores (opt-in).

Needs Chrome for Testing or Chromium, like ext_e2e.py:

  DIRI_CUA_TEST_CHROME="/path/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing" \
    python3 tests/papercuts_e2e.py [--bin ../build/cua/diri-cua] [--png-dir DIR]

The browser is headless with a scratch profile, next to a second extension that behaves like a
password manager (papercuts/autofill-ext). HOME is a scratch folder too. Everything started here
is stopped at the end.
"""

import argparse
import base64
import functools
import http.server
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time

from ext_e2e import CALL_TIMEOUT, FAILS, HERE, Mcp, Stuck, WS, cdp_targets, check, wait_for

PAGES = os.path.join(HERE, "papercuts")
CHECKBOXES = ["Push notifications", "Maps", "Weather data", "Music catalog", "Shared calendars",
              "Family sharing", "Background refresh", "Health records", "Home devices", "I agree to the terms"]


class Pages(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/ping":
            self.send_response(204)
            self.end_headers()
            return
        super().do_GET()

    def log_message(self, *a):
        pass


def jpeg_size(b64):
    d = base64.b64decode(b64)
    i = 2
    while i < len(d):
        marker, size = d[i + 1], struct.unpack(">H", d[i + 2:i + 4])[0]
        if 0xC0 <= marker <= 0xC3:
            h, w = struct.unpack(">HH", d[i + 5:i + 9])
            return w, h
        i += 2 + size
    raise AssertionError("not a JPEG")


class Browser:
    """A headless browser with the Diri extension and the autofill fixture, and one diri-cua mcp."""

    def __init__(self, binary, chrome, scale=1, size=(1280, 900), headless_only=False):
        self.tmp = tempfile.mkdtemp(prefix="dp", dir="/tmp")
        self.procs = []
        tmp = self.tmp
        self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Pages, directory=PAGES))
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.srv.server_address[1]}"
        home, apps, bridge = f"{tmp}/home", f"{tmp}/apps", f"{tmp}/b"
        os.makedirs(f"{apps}/Google Chrome.app")
        os.makedirs(home)
        env = dict(os.environ, HOME=home, DIRI_CUA_SETUP_HOME=home, DIRI_CUA_APPS_DIRS=apps, DIRI_CUA_BRIDGE_DIR=bridge,
                   DIRI_CUA_COORD_DIR=f"{tmp}/c", DIRI_CUA_NO_CURSOR="1",
                   DIRI_REFLEX_SOCKET=f"{tmp}/rx.sock", DIRI_REFLEX_BIN=f"{tmp}/no-reflex")
        for k in ("DIRI_SOCKET", "DIRIJOR_SOCKET", "DIRI_SESSION_ID", "DIRIJOR_SESSION_ID", "DIRI_CUA_TRACE_DIR",
                  "DIRI_CUA_LIVE_DIR", "DIRI_CUA_BROWSER", "DIRI_CUA_BROWSER_PROFILE", "DIRI_CUA_CDP_PORT"):
            env.pop(k, None)
        if headless_only:  # no extension: Diri's own browser
            os.makedirs(bridge)
            env.update(DIRI_CUA_BROWSER=chrome, DIRI_CUA_BROWSER_PROFILE=f"{tmp}/abprof")
        else:
            out = subprocess.run([binary, "browser-setup"], env=env, capture_output=True, text=True, timeout=CALL_TIMEOUT)
            ext_dir = json.loads(out.stdout)["extension_dir"]
            prof = f"{tmp}/prof"
            os.makedirs(f"{prof}/NativeMessagingHosts")
            shutil.copy(f"{home}/Library/Application Support/Google/Chrome/NativeMessagingHosts/dev.diri.odin.json", f"{prof}/NativeMessagingHosts/")
            self.procs.append(subprocess.Popen(
                [chrome, "--headless=new", f"--user-data-dir={prof}", f"--load-extension={ext_dir},{PAGES}/autofill-ext",
                 "--remote-debugging-port=0", "--no-first-run", "--no-default-browser-check", "--use-mock-keychain",
                 "--password-store=basic", f"--force-device-scale-factor={scale}", f"--window-size={size[0]},{size[1]}", "about:blank"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env, start_new_session=True))
            wait_for("the browser starting the native host",
                     lambda: os.path.isdir(bridge) and [f for f in os.listdir(bridge) if f.endswith(".sock")], timeout=CALL_TIMEOUT)
            self.port = int(open(f"{prof}/DevToolsActivePort").read().split()[0])
            time.sleep(0.5)
        self.m = Mcp(binary, dict(env, DIRI_SESSION_ID="lane-A", DIRI_CUA_LABEL="Papercuts", DIRI_CUA_AGENT="Claude", DIRI_CUA_TINT="D97857"))
        self.procs.append(self.m.p)

    def open(self, page="form.html"):
        text, err, _ = self.m.tool("cua_open", url=f"{self.base}/{page}")
        assert not err, text
        self.surface = re.search(r"\[(tab:[\w-]+)\]", text).group(1)
        return text

    def act(self, *steps, **kw):
        return self.m.tool("cua_act", surface=self.surface, actions=list(steps), **kw)

    def raw(self, name, **args):
        return self.m.req("tools/call", {"name": name, "arguments": dict(args, surface=self.surface)})["result"]["content"]

    def page(self):
        """Devtools on the newest fixture page, to read what really happened in it."""
        return WS(next(t for t in cdp_targets(self.port) if t["type"] == "page" and "form.html" in t["url"])["webSocketDebuggerUrl"])

    def worker(self):
        return WS(next(t for t in cdp_targets(self.port) if t["type"] == "service_worker" and "fndhaeiakdmekljjlcpiphapgffeieha" in t["url"])["webSocketDebuggerUrl"])

    def close(self):
        self.m.close()
        for p in self.procs:
            try:
                os.killpg(p.pid, 9)
                p.wait(5)
            except Exception:
                pass
        self.srv.shutdown()
        subprocess.run(["pkill", "-9", "-f", self.tmp], capture_output=True)
        shutil.rmtree(self.tmp, ignore_errors=True)


def extension_tests(b, png_dir):
    text = b.open()
    main_lines = [ln for ln in text.splitlines() if re.match(r"@e\d+ (checkbox|switch) ", ln)]
    missing = [n for n in CHECKBOXES if not any(json.dumps(n) in ln for ln in main_lines)]
    check("snapshot: all ten checkboxes are listed by the label a person reads", not missing and len(main_lines) == 10, (missing, text))
    page = b.page()
    hits = lambda: json.loads(page.eval("JSON.stringify(hits)"))
    state = "['c1','c2','c3','c4','c5','c6','c7','c8','c10'].map(i=>document.getElementById(i)).map(e=>e.checked||e.getAttribute('aria-checked')==='true').concat(document.getElementById('c9').shadowRoot.querySelector('input').checked)"
    marks = [c for c in b.raw("cua_observe", mode="screenshot", annotate=True) if "data" in c]
    if png_dir:
        os.makedirs(png_dir, exist_ok=True)
        open(os.path.join(png_dir, "marks.jpg"), "wb").write(base64.b64decode(marks[0]["data"]))

    # 1. Waits
    for key in ("duration_ms", "ms", "timeout_ms"):
        _, _, ms = b.act({"op": "wait", key: 700})
        check(f"wait: {key} is honoured", 690 <= ms < 1400, ms)
    text, _, _ = b.act({"op": "click", "name": "Start"}, {"op": "wait", "ms": 3500}, {"op": "click", "name": "Continue"})
    check("wait: a late button is pressed once it is enabled", "Continued" in text, text)
    text, _, ms = b.act({"op": "wait", "text": "never there", "ms": 400})
    check("wait: a text wait gives up after ms", "within 400 ms" in text and ms < 1500, (ms, text))

    # 3a. Checkboxes by name
    text, err, _ = b.act(*[{"op": "click", "role": "switch" if n == "Background refresh" else "checkbox", "name": n} for n in CHECKBOXES])
    check("click: every checkbox by name, each toggled once", "10/10" in text and "note:" not in text and page.eval(state) == [True] * 10, (page.eval(state), text))
    text, err, _ = b.act(*[{"op": "click", "name": n, "trusted": True} for n in CHECKBOXES])
    check("click: the same with real input, and not on the link inside a label", page.eval(state) == [False] * 10 and "#terms" not in page.eval("location.href"), (page.eval(state), text))
    text, _, _ = b.act({"op": "click", "role": "checkbox", "name": "c3"})
    check("click: an input's own id still finds it", page.eval("c3.checked") is True, text)
    ref = re.search(r"@(e\d+) checkbox \"Weather data\"", b.m.tool("cua_observe", surface=b.surface)[0]).group(1)
    text, _, _ = b.m.tool("cua_observe", surface=b.surface, ref=ref)
    check("read: a label's ref reads as its checkbox", "checkbox" in text and "Weather data" in text and " checked" in text, text)

    # 3b. Clicks in screenshot pixels
    img = b.raw("cua_observe", mode="screenshot")
    iw, ih = jpeg_size(img[1]["data"])
    factor = page.eval("innerWidth") / iw
    check("screenshot: the header gives the image's real size", f"screenshot {iw}x{ih} jpeg" in img[0]["text"], img[0]["text"])
    check("screenshot: and the factor to page pixels", f"x {factor:.4g}".rstrip("0").rstrip(".") in img[0]["text"], (factor, img[0]["text"]))
    x, y = page.eval("(r=>[r.left+r.width/2,r.top+r.height/2])(c1.getBoundingClientRect())")
    b.act({"op": "click", "x": x / factor, "y": y / factor, "coord_space": "screenshot"})
    check("click: image pixels with coord_space land on the box", page.eval("c1.checked") is True)
    b.act({"op": "click", "x": x, "y": y})
    check("click: page pixels still work without it", page.eval("c1.checked") is False)
    text, err, _ = b.act({"op": "click", "x": iw + 50, "y": 10, "coord_space": "screenshot"})
    check("click: a point outside the image is refused", err and "outside" in text, text)
    out = b.raw("cua_act", actions=[{"op": "wait", "ms": 20}], screenshot=True)
    check("cua_act screenshot:true attaches the picture", len(out) == 2 and "] screenshot " in out[0]["text"], out[0])
    out = b.raw("cua_act", actions=[{"op": "wait", "ms": 20}, {"op": "assert", "text": "Request form"}], screenshot=True)
    check("cua_act screenshot:true in a script keeps its JSON whole", len(out) == 2 and "] screenshot " in json.loads(out[0]["text"])["screenshot"], out[0])

    # 4. Clicks the page ignores
    before = hits()
    for name, want in (("Send", "Sent"), ("Remind me later", "Reminder set")):
        text, _, ms = b.act({"op": "click", "name": name})
        check(f"dead click: {name!r} is repeated once as real input, with a note", want in text and f'note: the click on "{name}" changed nothing, so it was repeated once as real input' in text, text)
        print(f"     {ms:.0f} ms")
    check("dead click: exactly two clicks each", hits()["send"] == before.get("send", 0) + 2 and hits()["later"] == 2, hits())
    text, _, _ = b.act({"op": "click", "name": "Send", "trusted": False})
    check("dead click: trusted:false is never repeated", hits()["send"] == before.get("send", 0) + 3 and "note:" not in text, text)
    text, _, _ = b.act({"op": "click", "name": "Dead"})
    check("dead click: says when real input did nothing either", "also when repeated as real input" in text and hits()["dead"] == 2, text)
    for name, key, why in (("Save draft", "slow", None), ("Sync", "ping", "started a request or a timer"), ("Style only", "socket", "only changed how it looks")):
        text, _, _ = b.act({"op": "click", "name": name})
        check(f"one click only: {name!r}", hits()[key] == 1 and (why in text if why else "note:" not in text), (hits(), text))
    page.eval("document.getElementById('go').disabled = true")
    text, _, _ = b.act({"op": "click", "name": "Continue"})
    check("dead click: a disabled button is named as that", '"Continue" did nothing: it is disabled' in text, text)
    text, _, _ = b.act({"op": "click", "name": "Send"}, {"op": "assert", "text": "Sent"}, {"op": "wait", "ms": 10})
    check("dead click: the note survives in a script", "changed nothing, so" in json.loads(text).get("notes", [""])[0], text)
    # An effect that waits for a frame in a background tab: the first click did work.
    w = b.worker()
    wait_for("the debugger to let go", lambda: w.eval("__diriIdle().attached") == 0, timeout=25, every=0.5)
    text, _, _ = b.act({"op": "click", "name": "Count once"})
    check("one click only: an effect that waits for the tab to draw", hits()["once"] == 1 and "Counted 1" in text, (hits(), text))
    text, _, _ = b.act({"op": "click", "name": "Forums Setup"})
    check("names: plain text is not taken for a control that shares a word", "no element matches" in text and "#forums" not in page.eval("location.href"), text)

    # 2. Another extension's frame next to the focused field
    b.act({"op": "click", "role": "textbox", "name": "Email"})
    wait_for("the autofill menu", lambda: page.eval("!!document.querySelector('autofill-menu')"))
    time.sleep(0.5)
    for i in (1, 2):
        out = b.raw("cua_observe", mode="screenshot")
        check(f"autofill menu: screenshot {i} of a background tab works", len(out) == 2 and "] screenshot " in out[0]["text"], out[0])
    check("autofill menu: the field keeps its focus and the menu stays", page.eval("document.activeElement.id + !!document.querySelector('autofill-menu')") == "emailtrue")
    n = hits()["send"]
    page.eval("document.getElementById('log').textContent = 'Nothing pressed'")
    text, _, _ = b.act({"op": "click", "name": "Send"})
    check("autofill menu: a dead click is still repeated as real input", "Sent" in text and "repeated once as real input" in text and hits()["send"] == n + 2, text)
    text, _, _ = b.act({"op": "fill", "role": "textbox", "name": "Email", "text": "ada@example.com", "trusted": True})
    check("autofill menu: real typing works", page.eval("email.value") == "ada@example.com", text)

    # The tab in front is captured as the window shows it: nothing leaves the page.
    tab = int(b.surface.split(":b")[1])
    w.eval(f"chrome.tabs.update({tab}, {{active: true}})")
    b.act({"op": "click", "role": "textbox", "name": "Email"})
    time.sleep(0.5)
    page.eval("window.moved = 0; new MutationObserver(r => { moved += r.filter(x => x.type === 'childList').length; }).observe(document, {subtree: true, childList: true})")
    wait_for("the debugger to let go", lambda: w.eval("__diriIdle().attached") == 0, timeout=25, every=0.5)
    real = page.eval("innerWidth")
    out = b.raw("cua_observe", mode="screenshot")
    check("autofill menu: the tab in front is captured without touching it", len(out) == 2 and w.eval("__diriIdle().attached") == 0 and page.eval("moved") == 0 and real == page.eval("innerWidth"), out[0])


def headless_tests(b):
    text = b.open()
    found = [n for n in CHECKBOXES if re.search(rf"@e\d+ (checkbox|switch) {re.escape(json.dumps(n))}", text)]
    check("Diri's own browser: all ten checkboxes too", found == CHECKBOXES, text)
    text, _, _ = b.act(*[{"op": "click", "name": n} for n in CHECKBOXES])
    text, _, _ = b.m.tool("cua_observe", surface=b.surface, mode="snapshot")
    on = len(re.findall(r"@e\d+ (?:checkbox|switch) .* checked", text))
    check("Diri's own browser: each one toggles by name", on == 10 and "#terms" not in text.splitlines()[0], text)
    text, _, _ = b.act({"op": "click", "name": "Forums Setup"})
    check("Diri's own browser: plain text is not taken for a control", "stopped:" in text and "#forums" not in text, text)
    out = b.raw("cua_act", actions=[{"op": "wait", "ms": 20}], screenshot=True)
    iw, ih = jpeg_size(out[1]["data"])
    check("Diri's own browser: screenshot header states size and factor", f"screenshot {iw}x{ih} jpeg" in out[0]["text"] and "click x/y" in out[0]["text"], out[0])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=os.path.join(HERE, "..", "..", "build", "cua", "diri-cua"))
    ap.add_argument("--png-dir", default="")
    a = ap.parse_args()
    chrome = os.environ.get("DIRI_CUA_TEST_CHROME", "")
    if not chrome or not os.path.exists(chrome):
        print("SKIP: set DIRI_CUA_TEST_CHROME to Chrome for Testing or Chromium")
        return 0
    binary = os.path.abspath(a.bin)
    # A wide window on a retina screen, where the image, the page and the header all differ.
    for run, kw in ((lambda b: extension_tests(b, a.png_dir), dict(scale=2, size=(2048, 1200))), (headless_tests, dict(headless_only=True))):
        b = Browser(binary, chrome, **kw)
        try:
            run(b)
        except Stuck as e:
            check("finished without getting stuck", False, str(e))
        finally:
            b.close()
    print(f"{len(FAILS)} failed" if FAILS else "all passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
