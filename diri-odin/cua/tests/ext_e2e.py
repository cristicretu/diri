#!/usr/bin/env python3
"""End-to-end tests and benchmark for the Diri browser extension bridge (opt-in).

Needs Chrome for Testing or Chromium (branded Chrome ignores --load-extension):

  DIRI_CUA_TEST_CHROME="/path/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing" \
    python3 tests/ext_e2e.py --bin ../build/cua/diri-cua [--png-dir DIR] [--runs 15]

Everything runs in a fresh temp dir under /tmp (short paths for Unix sockets): a fake HOME
and app folder for `browser-setup`, a scratch headless browser profile with the native host
manifest in <profile>/NativeMessagingHosts, a fake Diri daemon socket for approval cards.
HOME points into that dir too, so traces, live frames and leases stay there. Every process
started here is killed at the end and the temp dir removed. Nothing touches the person's
browsers, profiles or ~/.diri-odin.

Every wait has a deadline: a step that gets no answer fails with the step's name instead of
hanging.

Covers: native host protocol, background-only tabs, tab groups, tab ownership, the approval
path for the person's tabs, DOM vs debugger input, recordings, the idle state, and the headless
fallback.
"""

import argparse
import base64
import functools
import http.server
import json
import os
import re
import select
import shutil
import socket
import statistics
import struct
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURE = os.path.join(HERE, "..", "bench", "fixture")
EXT_VERSION = json.load(open(os.path.join(HERE, "..", "chrome-ext", "manifest.json")))["version"]
CALL_TIMEOUT = 30  # seconds for one host, CDP or MCP round trip
DETACH_IDLE_S = 15  # DETACH_IDLE_MS in chrome-ext/background.js
FAILS = []


class Stuck(Exception):
    """A step got no answer before its deadline."""


def wait_for(what, fn, timeout=10, every=0.05):
    """Polls fn() until it returns something truthy; raises Stuck after `timeout` seconds."""
    end = time.monotonic() + timeout
    while True:
        v = fn()
        if v:
            return v
        if time.monotonic() > end:
            raise Stuck(f"{what}: nothing after {timeout} s")
        time.sleep(every)


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + ("" if cond else f"  -- {detail}"), flush=True)
    if not cond:
        FAILS.append(name)


class Quiet(http.server.SimpleHTTPRequestHandler):
    """The fixture folder, plus /slow/<ms>/<name>: a small answer that takes <ms>
    (?body=MS: and its body that much after its headers)."""

    def log_message(self, *a):
        pass

    def slow(self):
        m = re.match(r"/slow/(\d+)/([\w.]+)", self.path)
        if not m:
            return False
        time.sleep(int(m.group(1)) / 1000)
        svg = m.group(2).endswith(".svg")
        body = b'<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40"/>' if svg else b"{}"
        if m.group(2).endswith(".js"):
            body = b"window.late && window.late();"
        self.send_response(200)
        self.send_header("Content-Type", "image/svg+xml" if svg else "text/javascript" if m.group(2).endswith(".js") else "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        gap = re.search(r"[?&]body=(\d+)", self.path)
        if gap:
            self.wfile.flush()
            time.sleep(int(gap.group(1)) / 1000)
        self.wfile.write(body)
        return True

    def do_GET(self):
        try:
            if not self.slow():
                super().do_GET()
        except (BrokenPipeError, ConnectionResetError):
            pass  # the page went away first

    do_POST = do_GET


def serve():
    # The page reads its files over many connections; the default backlog of 5 drops some.
    http.server.ThreadingHTTPServer.request_queue_size = 64
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=FIXTURE))
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"http://127.0.0.1:{srv.server_address[1]}"


# ── Native host socket client ──

class Host:
    def __init__(self, path):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.settimeout(CALL_TIMEOUT)
        self.s.connect(path)
        self.buf = b""

    def call(self, op, lane="lane-A", **kw):
        try:
            return self._call(op, lane, **kw)
        except socket.timeout:
            raise Stuck(f"native host: no reply to {op!r} after {CALL_TIMEOUT} s") from None

    def _call(self, op, lane, **kw):
        msg = dict(op=op, lane=lane, label=kw.pop("label", "Test chat"), tint=kw.pop("tint", "D97857"), who="Claude", **kw)
        b = json.dumps(msg).encode()
        self.s.sendall(struct.pack("<I", len(b)) + b)
        while True:
            if len(self.buf) >= 4:
                n = struct.unpack("<I", self.buf[:4])[0]
                if len(self.buf) >= 4 + n:
                    out = self.buf[4:4 + n]
                    self.buf = self.buf[4 + n:]
                    return json.loads(out)
            chunk = self.s.recv(65536)
            if not chunk:
                raise RuntimeError("host closed")
            self.buf += chunk


# ── Minimal CDP websocket client (test inspection only) ──

class WS:
    def __init__(self, url):
        m = re.match(r"ws://([^:/]+):(\d+)(/.*)", url)
        self.s = socket.create_connection((m.group(1), int(m.group(2))), timeout=CALL_TIMEOUT)
        key = base64.b64encode(os.urandom(16)).decode()
        self.s.sendall((f"GET {m.group(3)} HTTP/1.1\r\nHost: {m.group(1)}:{m.group(2)}\r\nUpgrade: websocket\r\n"
                        f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        resp = b""
        while b"\r\n\r\n" not in resp:
            resp += self.s.recv(1)
        self.buf = b""
        self.n = 0

    def _recv(self, k):
        while len(self.buf) < k:
            chunk = self.s.recv(1 << 20)
            if not chunk:
                raise Stuck("devtools: connection closed")
            self.buf += chunk
        out, self.buf = self.buf[:k], self.buf[k:]
        return out

    def send(self, method, params=None):
        try:
            return self._send(method, params)
        except socket.timeout:
            raise Stuck(f"devtools: no reply to {method} after {CALL_TIMEOUT} s") from None

    def _send(self, method, params):
        self.n += 1
        payload = json.dumps({"id": self.n, "method": method, "params": params or {}}).encode()
        mask = os.urandom(4)
        hdr = bytes([0x81])
        ln = len(payload)
        if ln < 126:
            hdr += bytes([0x80 | ln])
        elif ln < 65536:
            hdr += bytes([0x80 | 126]) + struct.pack(">H", ln)
        else:
            hdr += bytes([0x80 | 127]) + struct.pack(">Q", ln)
        self.s.sendall(hdr + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))
        while True:
            b0, b1 = self._recv(2)
            ln = b1 & 0x7F
            if ln == 126:
                ln = struct.unpack(">H", self._recv(2))[0]
            elif ln == 127:
                ln = struct.unpack(">Q", self._recv(8))[0]
            data = self._recv(ln)
            if b0 & 0x0F != 1:
                continue
            msg = json.loads(data)
            if msg.get("id") == self.n:
                return msg

    def eval(self, expr):
        r = self.send("Runtime.evaluate", {"expression": expr, "awaitPromise": True, "returnByValue": True})
        return r.get("result", {}).get("result", {}).get("value")


def cdp_targets(port):
    import urllib.request
    return json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=CALL_TIMEOUT))


# ── diri-cua mcp over stdio ──

class Mcp:
    def __init__(self, binary, env):
        self.p = subprocess.Popen([binary, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, env=env, start_new_session=True)
        self.n = 0
        self.buf = b""
        self.req("initialize", {})

    def _line(self, what):
        end = time.monotonic() + CALL_TIMEOUT
        fd = self.p.stdout.fileno()
        while b"\n" not in self.buf:
            left = end - time.monotonic()
            if left <= 0:
                raise Stuck(f"diri-cua mcp: no reply to {what} after {CALL_TIMEOUT} s")
            if not select.select([fd], [], [], left)[0]:
                continue
            chunk = os.read(fd, 1 << 20)
            if not chunk:
                raise Stuck(f"diri-cua mcp exited during {what} (code {self.p.poll()})")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return line

    def req(self, method, params):
        self.n += 1
        self.p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params}) + "\n").encode())
        self.p.stdin.flush()
        what = params.get("name", method)
        return json.loads(self._line(what))

    def tool(self, name, **args):
        t0 = time.perf_counter()
        r = self.req("tools/call", {"name": name, "arguments": args})["result"]
        ms = (time.perf_counter() - t0) * 1000
        return r["content"][0]["text"], r["isError"], ms

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(10)
        except Exception:
            self.p.kill()


def ref_of(text, needle):
    for line in text.splitlines():
        if needle in line:
            m = re.search(r"@(e\d+)", line)
            if m:
                return m.group(1)
    raise AssertionError(f"no ref for {needle!r} in:\n{text}")


# ── Fake Diri daemon: answers cua_ask after a large unrelated broadcast ──
#
# diri-cua opens one connection per message: {"op":"cua_ask"} waits for its answer,
# {"op":"cua_live"} (the Computer review frame after a tool call) is sent and closed.

class FakeDaemon:
    def __init__(self, path, answers):
        self.path = path
        self.answers = answers  # list of bools, one per question
        self.asked = []
        self.live = []
        self.errors = []
        self.srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.srv.bind(path)
        self.srv.listen(16)
        threading.Thread(target=self.loop, daemon=True).start()

    def loop(self):
        while True:
            try:
                c, _ = self.srv.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(c,), daemon=True).start()

    def serve(self, c):
        try:
            c.settimeout(CALL_TIMEOUT)
            try:
                c.sendall(b'{"ev":"state","state":{"pad":"' + b"x" * 200000 + b'"}}\n')
            except OSError:
                pass  # a fire-and-forget sender may already have closed; its line is still readable
            line = b""
            while not line.endswith(b"\n"):
                chunk = c.recv(4096)
                if not chunk:
                    break
                line += chunk
            if not line.strip():
                return
            q = json.loads(line)
            if q.get("op") == "cua_live":
                self.live.append(q)
            elif q.get("op") == "cua_ask":
                self.asked.append(q)
                allow = self.answers.pop(0) if self.answers else False
                c.sendall((json.dumps({"ev": "cua_answer", "request_id": q["request_id"], "allow": allow}, separators=(",", ":")) + "\n").encode())
            else:
                self.errors.append(f"unexpected op {q.get('op')!r}")
        except Exception as e:
            self.errors.append(repr(e))
        finally:
            c.close()

    def close(self):
        self.srv.close()


def median(xs):
    return statistics.median(xs) if xs else float("nan")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=os.path.join(HERE, "..", "..", "build", "cua", "diri-cua"))
    ap.add_argument("--png-dir", default="")
    ap.add_argument("--runs", type=int, default=15)
    a = ap.parse_args()
    chrome = os.environ.get("DIRI_CUA_TEST_CHROME", "")
    if not chrome or not os.path.exists(chrome):
        print("SKIP: set DIRI_CUA_TEST_CHROME to Chrome for Testing or Chromium")
        return 0
    binary = os.path.abspath(a.bin)
    tmp = tempfile.mkdtemp(prefix="dx", dir="/tmp")
    procs = []
    srv, base = serve()
    try:
        home, apps, bridge = f"{tmp}/home", f"{tmp}/apps", f"{tmp}/b"
        os.makedirs(f"{apps}/Google Chrome.app")
        os.makedirs(home)
        env = dict(os.environ, HOME=home, DIRI_CUA_SETUP_HOME=home, DIRI_CUA_APPS_DIRS=apps, DIRI_CUA_BRIDGE_DIR=bridge,
                   DIRI_CUA_COORD_DIR=f"{tmp}/c", DIRI_CUA_NO_CURSOR="1",
                   DIRI_REFLEX_SOCKET=f"{tmp}/rx.sock", DIRI_REFLEX_BIN=f"{tmp}/no-reflex")
        for k in ("DIRI_SOCKET", "DIRIJOR_SOCKET", "DIRI_SESSION_ID", "DIRIJOR_SESSION_ID", "DIRI_CUA_TRACE_DIR",
                  "DIRI_CUA_LIVE_DIR", "DIRI_CUA_BROWSER", "DIRI_CUA_BROWSER_PROFILE", "DIRI_CUA_CDP_PORT"):
            env.pop(k, None)

        # Setup writes the host manifest for the installed browser only, and copies the extension.
        out = subprocess.run([binary, "browser-setup"], env=env, capture_output=True, text=True, timeout=CALL_TIMEOUT)
        res = json.loads(out.stdout)
        man_path = f"{home}/Library/Application Support/Google/Chrome/NativeMessagingHosts/dev.diri.odin.json"
        check("setup: host manifest written for the installed browser", res["ok"] and os.path.exists(man_path), out.stdout)
        man = json.load(open(man_path))
        check("setup: manifest points at diri-cua, extension id only", man["path"] == binary and man["allowed_origins"] == ["chrome-extension://fndhaeiakdmekljjlcpiphapgffeieha/"], man)
        check("setup: nothing written for browsers that are not installed", not os.path.exists(f"{home}/Library/Application Support/BraveSoftware"))
        ext_dir = res["extension_dir"]

        prof = f"{tmp}/prof"
        os.makedirs(f"{prof}/NativeMessagingHosts")
        shutil.copy(man_path, f"{prof}/NativeMessagingHosts/dev.diri.odin.json")
        person_url = f"{base}/writing.html"
        t_launch = time.perf_counter()
        cp = subprocess.Popen([chrome, "--headless=new", f"--user-data-dir={prof}", f"--load-extension={ext_dir}",
                               "--remote-debugging-port=0", "--no-first-run", "--no-default-browser-check",
                               "--use-mock-keychain", "--password-store=basic", person_url],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env, start_new_session=True)
        procs.append(cp)
        socks = lambda: os.path.isdir(bridge) and [f for f in os.listdir(bridge) if f.endswith(".sock")]
        sock = f"{bridge}/{wait_for('the browser starting the native host', socks, timeout=CALL_TIMEOUT)[0]}"
        check("host: the browser started the native host", True)
        check("host: socket is owner-only", (os.stat(sock).st_mode & 0o777) == 0o600, oct(os.stat(sock).st_mode))
        host = Host(sock)
        st = wait_for("the extension's hello", lambda: (lambda r: r if r.get("connected") else None)(host.call("status")))
        check(f"host: status after the extension's hello (version {EXT_VERSION})", st.get("version") == EXT_VERSION, st)
        print(f"     cold: browser launch to extension connected {((time.perf_counter() - t_launch) * 1000):.0f} ms")

        port = int(open(f"{prof}/DevToolsActivePort").read().split()[0])
        sw = wait_for("the extension's service worker in devtools",
                      lambda: next((t for t in cdp_targets(port) if t["type"] == "service_worker" and "fndhaeiakdmekljjlcpiphapgffeieha" in t["url"]), None))
        w = WS(sw["webSocketDebuggerUrl"])
        active = lambda: w.eval("chrome.tabs.query({active:true}).then(t=>t.map(x=>x.url))")
        windows = lambda: w.eval("chrome.windows.getAll().then(w=>w.length)")
        before_active, before_windows = active(), windows()
        check("fixture: the person's tab is active", before_active == [person_url], before_active)

        # ── Agent tabs through diri-cua mcp ──
        menv = dict(env, DIRI_SESSION_ID="lane-A", DIRI_CUA_LABEL="Check posts", DIRI_CUA_AGENT="Claude", DIRI_CUA_TINT="D97857")
        m = Mcp(binary, menv)
        procs.append(m.p)
        text, err, ms_open = m.tool("cua_open", url=f"{base}/index.html")
        check("open: page text with refs", not err and "Shipping a terminal in Odin" in text and "[tab:b" in text, text[:400])
        print(f"     cold: first cua_open in the person's browser {ms_open:.0f} ms")
        surf = re.search(r"\[(tab:b\d+)\]", text).group(1)
        check("background: the person's active tab did not change", active() == before_active, active())
        check("background: no window opened", windows() == before_windows)
        groups = w.eval("chrome.tabGroups.query({}).then(g=>g.map(x=>[x.title,x.color]))")
        check("group: named after the chat, coloured like the agent", groups == [["Check posts", "orange"]], groups)

        text, err, _ = m.tool("cua_open", url=f"{base}/form.html")
        form = re.search(r"\[(tab:b\d+)\]", text).group(1)
        groups2 = w.eval("chrome.tabs.query({}).then(t=>t.filter(x=>x.groupId>=0).length)")
        check("group: the chat's second tab joins the same group", groups2 == 2 and len(w.eval("chrome.tabGroups.query({})")) == 1, groups2)

        name_ref = ref_of(text, 'textbox "Your name"')
        add_ref = ref_of(text, 'button "Add one"')
        real_ref = ref_of(text, 'button "Real clicks only"')
        notes_ref = ref_of(text, 'textbox "Notes"')
        text, err, _ = m.tool("cua_act", surface=form, actions=[{"op": "fill", "ref": name_ref, "text": "Ada"}, {"op": "click", "ref": add_ref}, {"op": "click", "ref": add_ref}, {"op": "fill", "ref": notes_ref, "text": "buy milk"}])
        check("act: fill, click, click, rich text in a background tab", not err and "Hello, Ada" in text and "Count: 2" in text and "Notes: buy milk" in text, text)
        check("background: still the person's tab after acting", active() == before_active)
        text, err, _ = m.tool("cua_act", surface=form, actions=[{"op": "click", "ref": real_ref, "trusted": False}])
        check("act: scripted click is untrusted (page ignores it)", not err and "Trusted clicks: 1" not in text, text)
        text, err, _ = m.tool("cua_act", surface=form, actions=[{"op": "click", "ref": real_ref, "trusted": True}])
        check("act: trusted step goes through the debugger", "Trusted clicks: 1" in text, text)
        # The debugger stays attached between batches so the infobar does not flicker, then
        # detaches after DETACH_IDLE_MS; the idle check at the end waits for that.
        check("debugger: stays attached between batches", w.eval("__diriIdle().attached") == 1, w.eval("__diriIdle()"))
        text, err, _ = m.tool("cua_act", surface=surf, actions=[{"op": "fill", "ref": ref_of(m.tool("cua_observe", surface=surf)[0], "searchbox"), "text": "odin", "submit": True}])
        check("act: submit navigates and the new page is read", "search" in text.lower() and not err, text[:300])

        # ── Pages that are never quite done ──
        def app(query, *steps):
            """Opens app.html, runs one act per (button, expected text), returns [(text, ms)], open first."""
            text, err, ms = m.tool("cua_open", url=f"{base}/app.html?{query}", max_chars=20000)
            tab, out = re.search(r"\[(tab:b\d+)\]", text).group(1), [(text, ms)]
            for name in steps:
                r, _, ms = m.tool("cua_act", surface=tab, actions=[{"op": "click", "ref": ref_of(text, f'button "{name}"')}])
                out.append((r, ms))
            m.tool("cua_close", surface=tab)
            return out

        opened, menu, draft, more = app("ticker=100&poll=900", "Open menu", "Save draft", "Load more")
        check("busy page: a click is over long before the 5 s limit", menu[1] < 2500 and "Menu is open" in menu[0], menu)
        check("busy page: what a click's own timer does is still caught", draft[1] < 2500 and "Draft saved" in draft[0], draft)
        check("busy page: what a click's own request brings is still caught", more[1] < 2500 and "More rows loaded" in more[0], more)
        check("busy page: the open reads the list", "Message number 19" in opened[0], opened[0][:300])
        for kind, query in (("quiet", ""), ("busy", "&ticker=100&poll=900")):
            _, late = app("body=150" + query, "Load more")
            check(f"{kind} page: an answer whose body comes after its headers is still caught", late[1] < 2500 and "More rows loaded" in late[0], late)
        news, = app("refresh=1&ticker=100")  # it keeps changing, or the wait ends for that reason
        check("a request that comes back once a minute is a refresh, not a poll", "News is in" in news[0], news[0][:300])
        _, like = app("stream=1", "Like")
        check("open stream: a click that only sends a request does not wait for the stream", like[1] < 1500 and "started a request" in like[0], like)
        # Ten turns of a 50 ms timer are over before the 900 ms pictures, unless a hidden page's timers run once a second.
        built, = app("parts=10&img=900")
        check("loading: the page's timers run on time", built[1] < 1350 and "All parts are in" in built[0], built[1])

        # ── Recording: a background tab is video, not one still per tool call ──
        text, err, _ = m.tool("cua_open", url=f"{base}/motion.html")
        motion = re.search(r"\[(tab:b\d+)\]", text).group(1)
        run_ref = ref_of(text, 'button "Run"')

        def record(title, secs, before=None):
            m.tool("cua_record", action="start", title=title, surface=motion)
            if before:
                before()
                m.tool("cua_observe", surface=motion)
            m.tool("cua_act", surface=motion, actions=[{"op": "click", "ref": run_ref}])
            time.sleep(secs)
            return json.loads(m.tool("cua_record", action="stop")[0])

        def smooth(r, secs):
            return r["frames"] >= secs * 10 and r["duration_ms"] >= secs * 900

        rec = record("Motion", 3)
        check("record: motion in a background tab is captured as video", smooth(rec, 3), rec)
        rec = record("Detached", 3, before=lambda: host.call("release", tab=int(motion.split(":b")[1])))
        check("record: capture starts again after the debugger detaches", smooth(rec, 3), rec)
        # Longer than the extension's own frame buffer, with no tool call to collect it.
        rec = record("Between calls", 20)
        check("record: motion between two tool calls is kept", smooth(rec, 20), rec)
        if a.png_dir:
            os.makedirs(a.png_dir, exist_ok=True)
            shutil.copy(rec["video"], os.path.join(a.png_dir, "recording.mp4"))
        check("background: recording did not switch tabs", active() == before_active, active())
        m.tool("cua_close", surface=motion)

        if a.png_dir:
            os.makedirs(a.png_dir, exist_ok=True)
            m.tool("cua_act", surface=form, actions=[{"op": "click", "ref": add_ref}])
            page = next(t for t in cdp_targets(port) if t["type"] == "page" and t["url"].endswith("/form.html"))
            pw = WS(page["webSocketDebuggerUrl"])
            shot = pw.send("Page.captureScreenshot", {"format": "png"})["result"]["data"]
            open(os.path.join(a.png_dir, "fixture-agent-cursor.png"), "wb").write(base64.b64decode(shot))
            print(f"     wrote {os.path.join(a.png_dir, 'fixture-agent-cursor.png')}")

        # ── Ownership ──
        tabs = host.call("tabs")["tabs"]
        person = next(t for t in tabs if t["url"] == person_url)
        form_id = int(form.split(":b")[1])
        r = host.call("snapshot", lane="lane-B", tab=form_id)
        check("ownership: another chat cannot read this chat's tab", not r["ok"] and r["code"] == "not_agent_tab", r)
        r = host.call("snapshot", lane="lane-A", tab=person["tab"])
        check("ownership: the person's tab is refused without approval", not r["ok"] and r["code"] == "not_agent_tab", r)
        r = host.call("act", lane="lane-A", tab=person["tab"], steps=[{"op": "click", "x": 0.5, "y": 0.5}])
        check("ownership: acting on the person's tab is refused too", not r["ok"] and r["code"] == "not_agent_tab", r)
        r = host.call("close", lane="lane-A", tab=person["tab"])
        check("ownership: the person's tab cannot be closed", not r["ok"], r)
        r = host.call("snapshot")
        check("ownership: a command with no tab is refused", not r["ok"], r)
        m.close()

        # ── Approval for the person's tab ──
        dsock = f"{tmp}/d.sock"
        daemon = FakeDaemon(dsock, [True, False])
        m2 = Mcp(binary, dict(menv, DIRI_SOCKET=dsock))
        procs.append(m2.p)
        listing, _, _ = m2.tool("cua_list_surfaces", filter="writing")
        check("approval: the person's tab is listed as ask", '"access":"ask"' in listing and f'tab:b{person["tab"]}' in listing, listing)
        text, err, _ = m2.tool("cua_observe", surface=f"tab:b{person['tab']}")
        q = daemon.asked[0] if daemon.asked else {}
        check("approval: Diri is asked for this tab in this chat", q.get("kind") == "tab" and q.get("thread_id") == "lane-A" and "Writing" in q.get("tab_title", ""), q)
        check("approval: allowed, the tab is read", not err and "Writing" in text, text[:200])
        check("background: approval did not switch tabs", active() == before_active)
        check("live: tool calls in a Diri chat send Computer review frames", any(x.get("thread_id") == "lane-A" for x in daemon.live), daemon.live)
        m2.close()
        m3 = Mcp(binary, dict(menv, DIRI_SOCKET=dsock, DIRI_SESSION_ID="lane-C"))
        procs.append(m3.p)
        text, err, _ = m3.tool("cua_observe", surface=f"tab:b{person['tab']}")
        check("approval: denied in another chat, nothing is read", err and "did not allow" in text, text)
        check("approval: the fake daemon saw only asks and frames", not daemon.errors, daemon.errors)
        m3.close()
        daemon.close()

        # ── Benchmark: scripts vs debugger, through the host socket ──
        runs = a.runs
        snap, dom_click, cdp_click, dom_fill, cdp_fill = [], [], [], [], []
        host.call("snapshot", tab=form_id)
        for i in range(runs):
            t0 = time.perf_counter(); host.call("snapshot", tab=form_id); snap.append((time.perf_counter() - t0) * 1000)
            t0 = time.perf_counter(); host.call("act", tab=form_id, steps=[{"op": "click", "ref": add_ref}]); dom_click.append((time.perf_counter() - t0) * 1000)
            t0 = time.perf_counter(); host.call("act", tab=form_id, via="cdp", steps=[{"op": "click", "ref": add_ref}]); cdp_click.append((time.perf_counter() - t0) * 1000)
            t0 = time.perf_counter(); host.call("act", tab=form_id, steps=[{"op": "fill", "ref": name_ref, "text": f"n{i}"}]); dom_fill.append((time.perf_counter() - t0) * 1000)
            t0 = time.perf_counter(); host.call("act", tab=form_id, via="cdp", steps=[{"op": "fill", "ref": name_ref, "text": f"c{i}"}]); cdp_fill.append((time.perf_counter() - t0) * 1000)
        print(f"     bench ({runs} runs, ms median/max): snapshot {median(snap):.1f}/{max(snap):.1f}  "
              f"click scripts {median(dom_click):.1f}/{max(dom_click):.1f} debugger {median(cdp_click):.1f}/{max(cdp_click):.1f}  "
              f"fill scripts {median(dom_fill):.1f}/{max(dom_fill):.1f} debugger {median(cdp_fill):.1f}/{max(cdp_fill):.1f}")
        m4 = Mcp(binary, menv)
        procs.append(m4.p)
        obs, act = [], []
        for i in range(runs):
            obs.append(m4.tool("cua_observe", surface=form)[2])
            act.append(m4.tool("cua_act", surface=form, actions=[{"op": "click", "ref": add_ref}])[2])
        print(f"     tool calls ({runs} runs, ms median/max): cua_observe {median(obs):.1f}/{max(obs):.1f}  cua_act {median(act):.1f}/{max(act):.1f}")
        check("perf: median cua_observe and cua_act <= 150 ms", median(obs) <= 150 and median(act) <= 150)
        m4.close()

        # ── Idle ──
        # Waits out DETACH_IDLE_MS since the last debugger step (the bench uses the debugger).
        want = {"timers": 0, "inflight": 0, "attached": 0, "connected": True}
        try:
            idle = wait_for("idle", lambda: (lambda v: v if v == want else None)(w.eval("__diriIdle()")), timeout=DETACH_IDLE_S + 10, every=0.5)
        except Stuck:
            idle = w.eval("__diriIdle()")
        check("idle: no timers, no commands, debugger detached, port open", idle == {"timers": 0, "inflight": 0, "attached": 0, "connected": True}, idle)

        # ── Fallback: no extension ──
        empty = f"{tmp}/none"
        os.makedirs(empty)
        fenv = dict(env, DIRI_CUA_BRIDGE_DIR=empty, DIRI_CUA_BROWSER=chrome, DIRI_CUA_BROWSER_PROFILE=f"{tmp}/abprof")
        m5 = Mcp(binary, fenv)
        procs.append(m5.p)
        text, err, _ = m5.tool("cua_open", url=f"{base}/index.html")
        check("fallback: headless browser, model told it is signed out", not err and text.startswith("This page is in Diri's own browser, which is signed in to nothing.") and "Shipping a terminal in Odin" in text, text[:300])
        m5.close()
    except Stuck as e:
        check("finished without getting stuck", False, str(e))
    finally:
        for p in procs:
            try:
                os.killpg(p.pid, 9)
            except Exception:
                pass
        for p in procs:
            try:
                p.wait(5)
            except Exception:
                pass
        srv.shutdown()
        # The headless fallback browser runs in its own session; stop anything still using our dir.
        subprocess.run(["pkill", "-9", "-f", tmp], capture_output=True)
        shutil.rmtree(tmp, ignore_errors=True)
    print(f"{len(FAILS)} failed" if FAILS else "all passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
