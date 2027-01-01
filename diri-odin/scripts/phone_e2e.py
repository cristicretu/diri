#!/usr/bin/env python3
"""End-to-end checks of the iPhone app's API, served by a scratch daemon on 127.0.0.1.

Own --sock/--state/HOME, fake `claude`, a token minted here: never the real daemon, the real
Tailscale address, Diri 1.0's port or its files. `--serve` sets up the same scene and stays up, for
driving the real iOS app in a simulator.

usage: phone_e2e.py BIN_A BIN_B [--only NAME] [--root DIR] [--serve] [--port N]
       phone_e2e.py BIN_A BIN_B --serve-login HOST   HOST: an address of this computer other than localhost
"""

import base64
import html
import http.client
import http.server
import json
import os
import re
import secrets
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import daemon_handoff_e2e as H
import dterm_e2e as T

FAKE = r'''#!/usr/bin/env python3
import json, os, queue, sys, threading, time
args = sys.argv[1:]
store = os.environ.get("CLAUDE_CONFIG_DIR") or os.environ.get("CLAUDE_SECURESTORAGE_CONFIG_DIR") or os.path.expanduser("~")
if args[:2] == ["auth", "login"]:  # as the real one: a page through $BROWSER, the answer on localhost
    import http.server, subprocess, urllib.parse
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(self.path).query))
            self.send_response(200); self.end_headers(); self.wfile.write(b"Signed in")
            json.dump({"oauthAccount": {"emailAddress": q["code"] + "@example.test"}}, open(store + "/.claude.json", "w"))
            open(store + "/.credentials.json", "w").write('{"token":"tok-' + q["code"] + '"}')
        def log_message(self, *a): pass
    s = http.server.HTTPServer(("127.0.0.1", int(os.environ.get("PORT", "0"))), H)
    url = os.environ.get("SIGNIN_AT", "https://claude.example/oauth/authorize") + "?redirect_uri=" + urllib.parse.quote("http://localhost:%d/callback" % int(os.environ.get("SAY_PORT", s.server_port)), safe="") + "&state=st4te"
    if "SAY_PORT" in os.environ: print("test: https://auth.example/?redirect_uri=http://localhost:%d" % s.server_port)  # see serve_login
    print("Opening browser to sign in", flush=True)
    subprocess.run([os.environ["BROWSER"], "--no-fallback", url], check=True)
    s.handle_request()
    print("Login successful."); sys.exit(0)
if "--input-format" not in args:
    print("Fake title"); sys.exit(0)
lock = threading.Lock()
def out(o):
    with lock: sys.stdout.write(json.dumps(o, separators=(",", ":")) + "\n"); sys.stdout.flush()
def side(m):  # /btw: answered beside the turn, also by a process that only resumed the session for it
    q, h = m["request"]["question"], m["request"]["history"]
    open(os.path.join(os.path.expanduser("~"), "side.log"), "a").write(json.dumps([q, len(h), "--resume" in args]) + "\n")
    if "slowly" in q: time.sleep(1.5)
    bad = "fail once" in q and open(os.path.join(os.path.expanduser("~"), "side.log")).read().count("fail once") == 1
    text = "" if bad else "Only dropped connections are retried. A 500 comes back to the caller as it is." if "retry" in q.lower() else "On the side: " + q.strip().split("\n")[-1]
    out({"type": "control_response", "response": {"subtype": "success", "request_id": m["request_id"], "response": {"response": text, "synthetic": False}}})
lines = queue.Queue()
def read():
    for l in sys.stdin:
        m = json.loads(l)
        if m.get("type") == "control_request" and m["request"].get("subtype") == "side_question": threading.Thread(target=side, args=(m,), daemon=True).start()
        else: lines.put(l)
    lines.put("")
threading.Thread(target=read, daemon=True).start()
def delta(t): out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": t}}})
def tool(name, inp, i):
    out({"type": "stream_event", "event": {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "t%d" % i, "name": name, "input": {}}}})
    out({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t%d" % i, "name": name, "input": inp}]}, "session_id": "s"})
def ask(name, inp):
    out({"type": "control_request", "request_id": "r-%d" % time.time_ns(), "request": {"subtype": "can_use_tool", "tool_name": name, "input": inp, "tool_use_id": "tu-%d" % time.time_ns()}})
    while True:
        l = lines.get()
        if not l: sys.exit(1)
        m = json.loads(l)
        if m.get("type") == "control_response": return m["response"]["response"]
first = lines.get()
if not first: sys.exit(0)
content = json.loads(first)["message"]["content"]
text = content if isinstance(content, str) else "".join(c.get("text", "") for c in content)
out({"type": "system", "subtype": "init", "session_id": "s-%d" % os.getpid()})
out({"type": "stream_event", "event": {"type": "message_start"}})
if "voice check" in text: time.sleep(8)
if "NEEDLOGIN" in text and not os.path.exists(store + "/.claude.json"):
    out({"type": "result", "subtype": "success", "is_error": True, "result": "Not logged in \u00b7 Please run /login", "session_id": "s"}); sys.exit(1)
if "WHO" in text: delta("store " + os.path.basename(os.environ.get("CLAUDE_SECURESTORAGE_CONFIG_DIR", "own")) + ". ")
if "SLOW" in text:
    for i in range(400): delta("word%d " % i); time.sleep(0.02)
elif "APPROVE" in text:
    tool("Read", {"file_path": os.getcwd() + "/README.md"}, 1)
    r = ask("Bash", {"command": "rm -rf build", "description": "Remove the old build"})
    out({"type": "stream_event", "event": {"type": "message_start"}})
    delta("The answer was " + r["behavior"] + ".")
elif "ASK" in text:
    r = ask("AskUserQuestion", {"questions": [{"question": "Which color should the button be?", "header": "Color", "options": [{"label": "Red", "description": "Like the old one"}, {"label": "Blue", "description": "Like the links"}], "multiSelect": False}]})
    out({"type": "stream_event", "event": {"type": "message_start"}})
    delta("Picked " + r.get("updatedInput", {}).get("answers", {}).get("Which color should the button be?", "nothing") + ".")
elif "DEMO" in text:
    tool("Read", {"file_path": os.getcwd() + "/src/client.ts"}, 1)
    tool("Edit", {"file_path": os.getcwd() + "/src/client.ts", "old_string": "a", "new_string": "b"}, 2)
    tool("Bash", {"command": "pnpm test"}, 3)
    out({"type": "stream_event", "event": {"type": "message_start"}})
    delta("Moved the retry into the client and added a test.\n\n- `fetchWithRetry` now waits **1 s, 2 s, 4 s**\n- the test covers a dropped connection\n\n```ts\nawait fetchWithRetry(url, { tries: 3 })\n```\n")
else:
    delta("You said: "); time.sleep(0.05); delta(text.strip().split("\n")[-1])
    if "thanks" in text: delta(" (%d)" % os.getpid())
out({"type": "result", "subtype": "success", "is_error": False, "result": "", "session_id": "s"})
'''


class Phone:
    def __init__(self, port, token):
        self.port, self.token = port, token

    def raw(self, method, path, body=None, headers=None, timeout=15):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        h = {"X-Diri-Token": self.token}
        h.update(headers or {})
        if isinstance(body, (dict, list)):
            body = json.dumps(body)
            h["Content-Type"] = "application/json"
        c.request(method, path, body, h)
        r = c.getresponse()
        data = r.read()
        c.close()
        return r.status, data, r

    def __call__(self, method, path, body=None, want=200):
        st, data, _ = self.raw(method, path, body)
        assert st == want, "%s %s: %d, wanted %d: %s" % (method, path, st, want, data[:300])
        return json.loads(data)

    def rows(self):
        return self("GET", "/api/sessions")["sessions"]

    def row(self, sid):
        for r in self.rows():
            if r["id"] == sid:
                return r
        return None

    def stream(self, path, rcvbuf=0):
        return Stream(self, path, rcvbuf)


class Stream:
    """Reads an SSE stream on a thread."""

    def __init__(self, phone, path, rcvbuf=0):
        self.s = socket.socket()
        if rcvbuf:
            self.s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
        self.s.connect(("127.0.0.1", phone.port))
        self.s.sendall(("GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Diri-Token: %s\r\nAccept: text/event-stream\r\n\r\n" % (path, phone.token)).encode())
        self.events, self.head, self.closed, self.lock = [], None, False, threading.Lock()
        if not rcvbuf:
            threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        buf = b""
        try:
            while True:
                b = self.s.recv(65536)
                if not b:
                    break
                buf += b
                if self.head is None and b"\r\n\r\n" in buf:
                    self.head, buf = buf.split(b"\r\n\r\n", 1)
                while self.head is not None and b"\n\n" in buf:
                    f, buf = buf.split(b"\n\n", 1)
                    ev, data = "", ""
                    for l in f.decode().split("\n"):
                        if l.startswith("event: "): ev = l[7:]
                        if l.startswith("data: "): data += l[6:]
                    with self.lock:
                        self.events.append((time.time(), ev, json.loads(data) if data else None))
        except OSError:
            pass
        self.closed = True

    def close(self):
        try: self.s.shutdown(socket.SHUT_RDWR)
        except OSError: pass
        self.s.close()

    def of(self, kind):
        with self.lock:
            return [e[2] for e in self.events if e[1] == kind]


def until(pred, timeout=10, what="condition"):
    end = time.time() + timeout
    while time.time() < end:
        r = pred()
        if r:
            return r
        time.sleep(0.02)
    raise AssertionError("timed out waiting for " + what)


def b64(s):
    return base64.b64encode(s.encode()).decode()


class Scene(H.Env):
    def __init__(self, root, name, bins, port=0):
        super().__init__(root, name, bins)
        p = os.path.join(self.home, ".local", "bin", "claude")
        open(p, "w").write(FAKE)
        for extra in ("ssh",):  # never a real host
            q = os.path.join(self.home, ".local", "bin", extra)
            open(q, "w").write("#!/bin/sh\nexit 255\n")
            os.chmod(q, 0o755)
        open(os.path.join(self.home, ".bashrc"), "w").write("PS1='$ '\n")
        open(os.path.join(self.home, ".bash_profile"), "w").write("PS1='$ '\n")
        self.sup = os.path.join(self.home, "Library", "Application Support", "Dirijor")
        os.makedirs(self.sup, mode=0o700)
        self.token = secrets.token_hex(32)
        fd = os.open(os.path.join(self.sup, "phone-access.token"), os.O_WRONLY | os.O_CREAT, 0o600)
        os.write(fd, self.token.encode())
        os.close(fd)
        if not port:
            s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
        self.port = port
        os.makedirs(os.path.join(self.home, ".diri-odin"), mode=0o700)
        self.env.update(DIRI_PHONE_LOOPBACK=str(port), DIRI_DAEMON_NO_LAUNCHD="1", SHELL="/bin/bash", TERM="xterm-256color",
                        BASH_SILENCE_DEPRECATION_WARNING="1", PATH=os.path.join(self.home, ".local", "bin") + ":/usr/bin:/bin:/usr/sbin:/sbin")
        for k in ("DIRIJOR_APP_SUPPORT", "CLAUDE_CONFIG_DIR", "CODEX_HOME"):
            self.env.pop(k, None)
        self.state = os.path.join(self.home, ".diri-odin", "state.json")
        # The gateway runs only in the daemon of a home's own folder (dlife_is_home_daemon).
        self.sock = os.path.join(self.home, ".diri-odin", "d.sock")
        self.repo = os.path.join(self.work, "harbor")
        os.makedirs(os.path.join(self.repo, "src"))
        g = lambda *a: subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-C", self.repo, *a], check=True, capture_output=True, env=self.env)
        g("init", "-q", "-b", "main")
        open(os.path.join(self.repo, "src", "client.ts"), "w").write("export const tries = 1\n")
        g("add", "."); g("commit", "-qm", "first")
        self.phone = Phone(port, self.token)

    def up(self, binary=None):
        self.start(binary or self.bins[0])
        until(lambda: self.alive_http(), 10, "the gateway")

    def alive_http(self):
        try:
            return self.phone.raw("GET", "/api/health")[0] == 200
        except OSError:
            return False

    def spawn(self, **kw):
        kw.setdefault("cwd", self.repo)
        return self.phone("POST", "/api/spawn", kw)

    def note(self, nid="note-1", title="Release plan"):
        d = os.path.join(self.home, ".diri-odin", "notes")
        os.makedirs(d, exist_ok=True)
        blocks = [{"id": "b-1", "kind": "paragraph", "text": "Ship on Thursday."}, {"id": "b-2", "kind": "todo", "text": "tag the build"},
                  {"id": "b-3", "kind": "heading_2", "text": "After"}, {"id": "b-4", "kind": "paragraph", "text": "Watch the logs for an hour."}]
        json.dump({"id": nid, "title": title, "version": 1, "created_at": int(time.time()), "updated_at": int(time.time()), "blocks": blocks}, open(os.path.join(d, nid + ".json"), "w"))


# ── Checks ───────────────────────────────────────────────────────────────────

def t_auth(env):
    env.up()
    p = env.phone
    bad = Phone(env.port, "0" * 64)
    st, d, _ = bad.raw("GET", "/api/sessions")
    assert st == 401 and json.loads(d)["error"] == "unauthorized", (st, d)
    assert p.raw("POST", "/api/voice", {"readAloud": True}, {"Origin": "http://evil.example"})[0] == 401
    st, _, r = Phone(env.port, "").raw("GET", "/?token=" + env.token)
    assert st == 303 and "diri_web_token=" in r.getheader("Set-Cookie"), (st, r.getheaders())
    h = p("GET", "/api/health")
    assert h["ok"] and h["app"] == "odin" and "messages" in h["features"] and "push" not in h["features"]
    assert env.token not in open(os.path.join(env.root, "daemon.log"), errors="replace").read()


def t_missing(env):
    env.up()
    p = env.phone
    p("GET", "/api/session/nope/grid", want=404)
    p("GET", "/api/nothing", want=404)
    p("POST", "/api/session/nope/input", {"data": b64("x"), "id": "1"}, want=404)
    assert p.raw("DELETE", "/api/sessions")[0] == 405


def t_terminal(env):
    env.up()
    p = env.phone
    s = env.spawn(kind="shell")
    sid = s["id"]
    st = p.stream("/api/session/%s/stream" % sid)
    until(lambda: st.of("snapshot"), what="snapshot")
    p("POST", "/api/session/%s/input" % sid, {"data": b64("echo hi-$((40+2))\r"), "id": "b1"})
    again = p("POST", "/api/session/%s/input" % sid, {"data": b64("echo hi-$((40+2))\r"), "id": "b1"})
    assert again == {"ok": True, "once": True}
    until(lambda: "hi-42" in p("GET", "/api/session/%s/screen" % sid)["text"], what="echo")
    assert p("GET", "/api/session/%s/screen" % sid)["text"].count("\nhi-42") == 1
    p("POST", "/api/session/%s/resize" % sid, {"cols": 48, "rows": 20})
    g = until(lambda: (lambda g: g if g["cols"] == 48 and g["rows"] == 20 else None)(p("GET", "/api/session/%s/grid" % sid)), what="resize")
    p("POST", "/api/session/%s/refit" % sid, {})
    until(lambda: p("GET", "/api/session/%s/grid" % sid)["cols"] == 120, what="hand-back")
    p("POST", "/api/session/%s/send" % sid, {"text": "seq 1 2000", "submit": True})
    h = until(lambda: (lambda h: h if h["historySize"] > 1900 else None)(p("GET", "/api/session/%s/history?limit=1000" % sid)), what="history")
    assert len(h["lines"]) == 1000, (len(h["lines"]), {k: v for k, v in h.items() if k != "lines"})
    p("GET", "/api/session/%s/history?before=abc" % sid, want=400)
    p("POST", "/api/session/%s/input" % sid, {"data": "!!", "id": "z"}, want=400)
    p("POST", "/api/session/%s/key" % sid, {"key": "warp"}, want=400)
    p("POST", "/api/session/%s/key" % sid, {"key": "ctrl-c"})
    p("POST", "/api/session/%s/scroll" % sid, {"up": True, "lines": 3, "col": 1, "row": 1})
    seqs = [e["seq"] for _, k, e in st.events if k in ("snapshot", "diff")]
    assert seqs == sorted(seqs) and len(set(seqs)) == len(seqs), seqs[:20]
    p("POST", "/api/session/%s/kill" % sid, {})
    until(lambda: p.row(sid) is None or p.row(sid).get("archivedAt"), what="closed")
    st.close()


def t_chat(env):
    env.up()
    p = env.phone
    s = env.spawn(kind="claude-code", prompt="hello there", id="u-12345678")
    sid = s["id"]
    assert s["kind"] == {"claudeCode": {}} or s["kind"] == "claude-code" or isinstance(s["kind"], dict), s["kind"]
    assert env.spawn(kind="claude-code", prompt="hello there", id="u-12345678")["id"] == sid
    until(lambda: "You said: hello there" in p("GET", "/api/session/%s/screen" % sid)["text"], what="reply on the grid")
    ms = until(lambda: (lambda m: m if m["messages"] and m["messages"][-1]["state"] == "done" else None)(p("GET", "/api/session/%s/messages" % sid)), what="messages")
    assert [m["role"] for m in ms["messages"]] == ["user", "agent"], ms
    es = p.stream("/api/session/%s/messages/stream?after=%d" % (sid, ms["seq"]))
    time.sleep(0.2)
    a = p("POST", "/api/session/%s/send" % sid, {"text": "second", "id": "msg-0001"})
    b = p("POST", "/api/session/%s/send" % sid, {"text": "second", "id": "msg-0001"})
    assert a["messageId"] == b["messageId"] == "msg-0001", (a, b)
    until(lambda: any(m["state"] == "done" and m["text"] == "You said: second" for m in es.of("message")), what="streamed reply")
    assert len([m for m in p("GET", "/api/session/%s/messages" % sid)["messages"] if m["text"] == "second"]) == 1
    # typed on the phone's keyboard, as the shipped app does
    p("POST", "/api/session/%s/input" % sid, {"data": b64("typed turn"), "id": "k1"})
    until(lambda: "typed turn" in p("GET", "/api/session/%s/screen" % sid)["text"], what="typing shown")
    p("POST", "/api/session/%s/input" % sid, {"data": b64("\r"), "id": "k2"})
    until(lambda: "You said: typed turn" in p("GET", "/api/session/%s/screen" % sid)["text"], what="typed turn sent")
    tr = p("GET", "/api/session/%s/transcript?limit=3" % sid)
    assert tr["available"] and len(tr["turns"]) == 3 and tr["turns"][-1]["text"] == "You said: typed turn", tr
    es.close()
    old = p.stream("/api/session/%s/messages/stream?after=5" % sid)
    until(lambda: old.of("reset") == [{}], what="reset")


def t_asks(env):
    env.up()
    p = env.phone
    ev = p.stream("/api/events")
    until(lambda: ev.of("ready"), what="events")
    a = env.spawn(kind="claude-code", prompt="APPROVE", permMode="ask")["id"]
    r = until(lambda: (lambda r: r if r and r.get("approval") else None)(p.row(a)), what="approval")
    assert "needsInput" in json.dumps(r["status"]), r["status"]
    until(lambda: any(e["params"]["session"]["id"] == a and "approval" in e["params"]["session"] for e in ev.of("session.updated") + ev.of("session.created")), what="the event")
    scr = p("GET", "/api/session/%s/screen" % a)["text"]
    assert "rm -rf build" in scr, scr
    p("POST", "/api/session/%s/approval" % a, {"id": r["approval"]["id"], "decision": "deny", "message": "not yet"})
    p("POST", "/api/session/%s/approval" % a, {"id": r["approval"]["id"], "decision": "allow"}, want=409)
    until(lambda: "The answer was deny." in p("GET", "/api/session/%s/screen" % a)["text"], what="denied")
    q = env.spawn(kind="claude-code", prompt="ASK")["id"]
    r = until(lambda: (lambda r: r if r and r.get("ask") else None)(p.row(q)), what="question")
    time.sleep(0.8)
    p("POST", "/api/session/%s/input" % q, {"data": b64("2"), "id": "d1"})  # the shipped app's banner
    until(lambda: "Picked Blue." in p("GET", "/api/session/%s/screen" % q)["text"], what="answer by digit")
    q = env.spawn(kind="claude-code", prompt="ASK")["id"]
    r = until(lambda: (lambda r: r if r and r.get("ask") else None)(p.row(q)), what="question")
    p("POST", "/api/session/%s/answer" % q, {"id": r["ask"]["id"], "answers": [{"question": r["ask"]["questions"][0]["question"], "labels": ["Red"]}]})
    until(lambda: "Picked Red." in p("GET", "/api/session/%s/screen" % q)["text"], what="answer")
    until(lambda: any(t["sessionID"] == q for t in ev.of("turn_finished")), what="turn_finished")
    slow = env.spawn(kind="claude-code", prompt="SLOW")["id"]
    until(lambda: "word3" in p("GET", "/api/session/%s/screen" % slow)["text"], what="slow started")
    p("POST", "/api/session/%s/stop" % slow, {})
    until(lambda: "working" not in json.dumps(p.row(slow)["status"]), what="stopped")


def t_places(env):
    env.up()
    p = env.phone
    ag = {a["kind"]: a for a in p("GET", "/api/agents")["agents"]}
    assert ag["claude-code"]["path"].endswith("/claude") and ag["amp"]["path"] is None and "shell" in ag, ag
    d = p("GET", "/api/directories?path=" + env.work)
    assert [e["name"] for e in d["entries"]] == ["harbor"] and d["parent"] == env.root, d
    assert p("GET", "/api/hosts") == {"hosts": []}
    p("GET", "/api/agents?host=" + "nohost", want=404)
    p("GET", "/api/models")
    s = env.spawn(kind="shell", worktree=True, base="main", branch="phone/try")
    assert "/worktrees/" in json.dumps(s), s
    e = p("POST", "/api/spawn", {"kind": "shell", "cwd": env.repo, "worktree": True, "base": "nope"}, want=400)
    assert "nope" in e["error"], e
    assert p("GET", "/api/projects")["projects"][0]["root"] == env.repo
    sid = env.spawn(kind="shell")["id"]
    open(os.path.join(env.repo, "src", "client.ts"), "w").write("export const tries = 3\n")
    open(os.path.join(env.repo, "new.txt"), "w").write("one\ntwo\n")
    df = p("GET", "/api/session/%s/diff" % sid)
    assert "+export const tries = 3" in df["patch"] and "+two" in df["patch"] and df["truncated"] is False, df
    ch = {f["path"]: f for f in p("GET", "/api/session/%s/changes" % sid)["files"]}
    assert ch["new.txt"]["status"] == "untracked" and ch["new.txt"]["added"] == 2 and ch["src/client.ts"]["status"] == "modified", ch
    assert "+two" in p("GET", "/api/session/%s/changes/file?path=new.txt" % sid)["patch"]
    assert "tries = 3" in p("GET", "/api/session/%s/changes/file?path=src/client.ts" % sid)["patch"]
    p("GET", "/api/session/%s/changes/file?path=../../x" % sid, want=400)
    p("POST", "/api/session/%s/settle" % sid, {"settled": True})
    until(lambda: p.row(sid)["settled"], what="settled")
    p("POST", "/api/session/%s/settle" % sid, {"settled": False})
    until(lambda: not p.row(sid)["settled"], what="unsettled")
    png = b"\x89PNG\r\n\x1a\n" + b"\0" * 64
    st, b, _ = p.raw("POST", "/api/upload", png, {"Content-Type": "image/png"})
    up = json.loads(b)
    assert st == 200 and p.raw("GET", up["url"])[1] == png
    assert p.raw("POST", "/api/upload", b"#!/bin/sh\n" * 9)[0] == 400
    c = env.spawn(kind="claude-code", prompt="look", attachments=[up["id"]])["id"]
    m = p("GET", "/api/session/%s/messages" % c)["messages"][0]
    assert p.raw("GET", m["attachments"][0]["url"])[1] == png
    p("POST", "/api/spawn", {"kind": "claude-code", "cwd": env.repo, "prompt": "x", "attachments": ["/etc/passwd"]}, want=400)
    # A shared file keeps its name, and only its name.
    st, b, _ = p.raw("POST", "/api/upload?name=..%2F..%2Fnotes%20a%2Bb.csv", b"a,b\n1,2\n", {"Content-Type": "application/octet-stream"})
    up = json.loads(b)
    assert st == 200 and len(up["id"]) == 32, (st, b)
    assert p.raw("POST", "/api/upload?name=x.txt", b"")[0] == 400 == p.raw("POST", "/api/upload?name=..", b"x")[0]
    a = p("POST", "/api/session/%s/send" % c, {"text": "", "id": "share-0001", "attachments": [up["id"]]})
    assert a == p("POST", "/api/session/%s/send" % c, {"text": "", "id": "share-0001", "attachments": [up["id"]]}), a
    with_file = until(lambda: [m for m in p("GET", "/api/session/%s/messages" % c)["messages"] if m["id"] == "share-0001" and m.get("state") != "queued"], what="the shared file sent")
    assert len(with_file) == 1 and with_file[0]["attachments"][0]["name"] == "notes a+b.csv", with_file
    assert p.raw("GET", with_file[0]["attachments"][0]["url"])[1] == b"a,b\n1,2\n"
    p("POST", "/api/session/%s/send" % c, {"text": "x", "id": "share-0002", "attachments": ["0" * 32]}, want=400)
    assert p("POST", "/api/voice", {"readAloud": True}) == {"readAloud": True} == p("GET", "/api/voice")


def t_note(env):
    env.note()
    env.up()
    p = env.phone
    r = until(lambda: p.row("note-1"), what="note row")
    n = p("GET", "/api/session/note-1/note")
    assert n["markdown"].startswith("# Release plan\n\n") and "- [ ] tag the build" in n["markdown"], n
    w = p("PUT", "/api/session/note-1/note", {"markdown": n["markdown"] + "\n\n- [ ] from the phone", "version": n["version"]})
    stale = p("PUT", "/api/session/note-1/note", {"markdown": "gone", "version": n["version"]}, want=409)
    assert "from the phone" in stale["markdown"] and stale["version"] == w["version"], stale
    p("PUT", "/api/session/note-1/note", {"markdown": "x"}, want=400)
    p("GET", "/api/session/note-1/stream", want=404)


def t_newnote(env):
    env.up()
    p = env.phone
    assert "notes" in p("GET", "/api/health")["features"]
    once = "9f1c2a44-0000-4000-8000-000000000001"
    say = {"kind": "note", "cwd": env.repo, "id": once, "markdown": "# Packing list\n\n- [ ] charger\n- [x] passport"}
    n = p("POST", "/api/spawn", say)
    assert n["id"] == "note-" + once and n["title"] == "Packing list" and n["surface"] == "note" and n["projectID"] == env.repo, n
    again = p("POST", "/api/spawn", {**say, "markdown": "# Something else"})
    assert again["id"] == n["id"] and again["title"] == "Packing list", "asking again must not make or change a note"
    assert len([r for r in p.rows() if r.get("noteId")]) == 1
    d = p("GET", "/api/session/%s/note" % n["id"])
    assert d["markdown"] == "# Packing list\n\n- [ ] charger\n- [x] passport", d
    p("PUT", "/api/session/%s/note" % n["id"], {"markdown": "# Packing\n\n- [x] charger", "version": d["version"]})
    until(lambda: p.row(n["id"])["title"] == "Packing", what="the new title")
    # A folder that is gone costs the project, not the note; no id and no words are fine too.
    lost = p("POST", "/api/spawn", {"kind": "note", "cwd": "/nowhere/at/all", "markdown": "keep me"})
    assert lost["projectID"] == "none" and p("GET", "/api/session/%s/note" % lost["id"])["markdown"].strip() == "keep me", lost
    blank = p("POST", "/api/spawn", {"kind": "note", "cwd": env.repo, "title": ""})
    b = p("GET", "/api/session/%s/note" % blank["id"])
    assert p.row(blank["id"]) is None, "a note without a word is listed"
    p("PUT", "/api/session/%s/note" % blank["id"], {"markdown": "now it says something", "version": b["version"]})
    until(lambda: p.row(blank["id"]), what="the row once it has words")
    for bad in ("../x", "a", "x" * 41, "a/b"):
        p("POST", "/api/spawn", {"kind": "note", "id": bad}, want=400)
    p("GET", "/api/session/note-..%2f..%2fstate/note", want=404)


def t_icons(env):
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="#0a7"/></svg>'
    open(os.path.join(env.repo, "favicon.svg"), "w").write(svg)
    subprocess.run(["git", "-C", env.repo, "add", "favicon.svg"], check=True)
    env.up()
    p = env.phone
    plain = os.path.join(env.home, "plain"); os.makedirs(plain)
    for d in (env.repo, plain): p("POST", "/api/spawn", {"kind": "note", "cwd": d, "markdown": "x"})
    tile = lambda root: next(q for q in p("GET", "/api/sessions")["projects"] if q["root"] == root)
    ask = lambda root: p.raw("GET", "/api/project/icon?id=" + urllib.parse.quote(root, safe=""))
    assert tile(env.repo)["icon"] == "0" and tile(plain)["icon"] == "0"
    st, png, h = ask(env.repo)
    assert st == 200 and png[:8] == b"\x89PNG\r\n\x1a\n", (st, png[:80])
    assert ask(plain)[0] == 404 and ask("/etc")[0] == 404 and ask("")[0] == 404
    assert tile(env.repo)["icon"] != "0" and "icon" not in tile(plain)
    json.dump({"version": 1, "projects": {env.repo: {"icon": "rocket", "color": "blue"}, plain: {"icon": "\"},{", "color": "teal"}}},
              open(os.path.join(env.home, ".diri-odin", "project-style.json"), "w"))
    assert tile(env.repo)["style"] == {"icon": "rocket", "color": "blue"} and "icon" not in tile(env.repo)
    assert tile(plain)["style"] == {"icon": "", "color": "teal"}


def t_folders(env):
    """Every row's folder is among the projects: named, and with its icon when it is on this Mac."""
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="#07a"/></svg>'
    far = os.path.join(env.work, "lighthouse")
    os.makedirs(far)
    open(os.path.join(far, "favicon.svg"), "w").write(svg)
    env.up()
    p = env.phone
    d1_rows(env, {"sid": "far", "resume": "conv-far-1", "project": far, "cwd": os.path.join(far, "worktrees", "fix-light")},
            {"sid": "box", "resume": "conv-box-1", "project": "/srv/api", "cwd": "/srv/api", "host": "build-box"})
    until(lambda: len(p.rows()) == 2, what="Diri 1.0's rows")
    by = {q["id"]: q for q in p("GET", "/api/sessions")["projects"]}
    assert set(by) >= {far, "/srv/api", "none"}, list(by)
    assert by[far]["name"] == "lighthouse" and by[far]["root"] == far and by[far].get("icon") == "0", by[far]
    assert by["/srv/api"]["host"] == "build-box" and "icon" not in by["/srv/api"], by["/srv/api"]
    ask = lambda root: p.raw("GET", "/api/project/icon?id=" + urllib.parse.quote(root, safe=""))
    st, png, _ = ask(far)
    assert st == 200 and png[:8] == b"\x89PNG\r\n\x1a\n", (st, png[:80])
    assert ask("/srv/api")[0] == 404 and ask(env.home)[0] == 404, "only folders the list names"
    assert p("GET", "/api/sessions")["projects"][0]["id"] in by


def t_staleicon(env):
    """A project that had no icon is looked at again once that look is old, like the Mac's own sidebar does."""
    env.up()
    p = env.phone
    plain = os.path.join(env.work, "plain")
    os.makedirs(plain)
    p("POST", "/api/spawn", {"kind": "note", "cwd": plain, "markdown": "x"})
    tile = lambda: next(q for q in p("GET", "/api/sessions")["projects"] if q["root"] == plain)
    ask = lambda: p.raw("GET", "/api/project/icon?id=" + urllib.parse.quote(plain, safe=""))
    assert ask()[0] == 404 and "icon" not in tile(), tile()
    h = 0xcbf29ce484222325
    for b in plain.encode(): h = (h ^ b) * 0x100000001b3 & (1 << 64) - 1
    meta = os.path.join(env.home, ".diri-odin", "favicons", "projects", "%016x.png.meta" % h)
    old = int(time.time()) - 4 * 86400
    assert open(meta).read().startswith("\n"), "the look found nothing"
    open(meta, "w").write("\n0\n%d\n" % old)  # as written four days ago
    os.utime(meta, (old, old))
    assert tile().get("icon") == "0", tile()
    open(os.path.join(plain, "favicon.svg"), "w").write('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="#a70"/></svg>')
    assert ask()[0] == 200 and tile()["icon"] != "0", tile()


def t_model(env):
    """The phone changes a chat's model the way the Mac's picker does, and the list follows."""
    env.up()
    p = env.phone
    assert "chatModel" in p("GET", "/api/health")["features"]
    s = env.spawn(kind="claude-code", prompt="hello there", id="u-87654321")
    sid = s["id"]
    until(lambda: (lambda m: m["messages"] and m["messages"][-1]["state"] == "done")(p("GET", "/api/session/%s/messages" % sid)), what="first reply")
    row = lambda: next(r for r in p("GET", "/api/sessions")["sessions"] if r["id"] == sid)
    now = row()["model"]["id"]
    # The app finishes its first probe after the daemon has already served the picker.
    want = {"id": "gpt-test", "label": "GPT Test", "listed": True}
    assert all(m["id"] != want["id"] for m in p("GET", "/api/models")["models"])
    with open(os.path.join(env.home, ".diri-odin", "model-cache.json"), "w") as cache:
        json.dump({"version": 2, "providers": {"codex": {"status": "ok", "models": [want]}}}, cache)
    models = p("GET", "/api/models")["models"]
    assert any(m["id"] == want["id"] and m.get("available") for m in models), "new model missing after refresh"
    assert p("POST", "/api/session/%s/model" % sid, {"model": want["id"]}) == {"ok": True}
    until(lambda: row()["model"]["id"] == want["id"], what="the list shows the new model")
    p("POST", "/api/session/%s/model" % sid, {"model": "not-a-model"}, want=400)
    p("POST", "/api/session/%s/model" % sid, {"model": now}, want=400)  # no longer the chat's, and not listed here
    t = env.spawn(kind="shell")
    p("POST", "/api/session/%s/model" % t["id"], {"model": want["id"]}, want=400)


def done(p, sid, n=0):
    m = p("GET", "/api/session/%s/messages" % sid)["messages"]
    return m if len(m) >= n and m and m[-1]["role"] == "agent" and m[-1]["state"] == "done" else None


def t_side(env):
    """Side chats: asked while the agent works, kept while the phone is away, asked once, carried over."""
    env.up()
    p = env.phone
    assert "sideChat" in p("GET", "/api/health")["features"]
    log = lambda: [json.loads(l) for l in open(os.path.join(env.home, "side.log"))] if os.path.exists(os.path.join(env.home, "side.log")) else []
    shell = env.spawn(kind="shell")["id"]
    p("GET", "/api/session/%s/side" % shell, want=404)
    sid = env.spawn(kind="claude-code", prompt="SLOW")["id"]
    until(lambda: (p.row(sid) or {}).get("sideChat"), what="the row saying it can be asked")
    assert "sideChat" not in p.row(shell)
    url = "/api/session/%s/side" % sid
    assert p("GET", url)["items"] == []
    follow = lambda: p.stream("/api/session/%s/messages/stream?after=%d" % (sid, p("GET", "/api/session/%s/messages" % sid)["seq"]))
    es = follow()
    until(lambda: es.of("side") and es.of("side")[0]["items"] == [], what="that there is none yet")
    until(lambda: any("word3 " in m["text"] for m in es.of("message")), what="the turn's words")
    a = p("POST", url + "/ask", {"id": "q-1", "question": "slowly, why?", "quote": "word1 word2"})
    assert [i["state"] for i in a["items"]] == ["waiting"] and a["items"][0]["quote"] == "word1 word2", a
    p("POST", url + "/ask", {"id": "q-1", "question": "slowly, why?", "quote": "word1 word2"})  # sent again: the same question
    p("POST", url + "/ask", {"id": "q-2", "question": "and?"}, want=409)  # one at a time, as on the Mac
    es.close()  # the phone goes away while it is answered
    r = until(lambda: (lambda s: s if s["items"][0]["state"] == "done" else None)(p("GET", url)), what="the answer")
    assert r["items"][0]["answer"].startswith("On the side:"), r
    m = p("GET", "/api/session/%s/messages" % sid)["messages"]
    assert len(m) == 2 and m[-1]["state"] != "done" and "On the side" not in m[-1]["text"], "the turn goes on without it"
    es = follow()
    until(lambda: es.of("side") and es.of("side")[-1]["items"][0]["state"] == "done", what="the side chat on connecting")
    p("POST", url + "/ask", {"id": "q-2", "question": "and?"})
    until(lambda: [i["state"] for i in es.of("side")[-1]["items"]] == ["done", "done"], what="the next answer, pushed")
    p("POST", url + "/ask", {"id": "q-3", "question": "fail once"})
    until(lambda: es.of("side")[-1]["items"][-1]["state"] == "failed", what="a failed one")
    assert es.of("side")[-1]["items"][-1]["error"], es.of("side")[-1]
    p("POST", url + "/ask", {"id": "q-4", "question": "fail once", "again": "q-3"})
    r = until(lambda: (lambda s: s if s["items"][-1]["state"] == "done" else None)(es.of("side")[-1]), what="asked again")
    assert [i["id"] for i in r["items"]] == ["q-1", "q-2", "q-4"], r
    assert [(l[1], l[2]) for l in log()] == [(0, False), (1, False), (2, False), (2, False)], log()  # each once, by the turn's own process
    p("POST", url + "/ask", {"id": "x", "question": "and?"}, want=400)
    p("POST", url + "/ask", {"id": "q-9", "question": "  "}, want=400)
    p("POST", url + "/model", {"model": "--nope"}, want=400)
    p("POST", url + "/model", {"effort": "bogus"}, want=400)
    p("POST", url + "/model", {"model": "acp:opencode"}, want=400)  # listed, but it can't be asked
    code, txt = env.cli(env.bins[1], "--daemon-upgrade")
    assert code == 0, txt
    until(env.alive_http, 10, "the gateway after the upgrade")
    n = p("GET", url)
    assert n["items"] == r["items"] and n["seq"] > r["seq"], n
    until(lambda: done(p, sid), 20, "the turn ending")
    p("POST", url + "/ask", {"id": "q-5", "question": "later?"})  # nothing runs now: a process of its own
    until(lambda: p("GET", url)["items"][-1]["state"] == "done", what="asked between turns")
    assert log()[-1] == ["later?", 3, True], log()
    assert len(p("GET", "/api/session/%s/messages" % sid)["messages"]) == 2
    es.close()


def t_branch(env):
    """Fork, retry and edit, each once however often it is sent."""
    env.up()
    p = env.phone
    assert "branch" in p("GET", "/api/health")["features"]
    up = json.loads(p.raw("POST", "/api/upload", b"\x89PNG\r\n\x1a\n" + b"0" * 64, {"Content-Type": "image/png"})[1])
    sid = env.spawn(kind="claude-code", prompt="first thing", title="Retry in the client")["id"]
    until(lambda: done(p, sid), what="the first reply")
    p("POST", "/api/session/%s/send" % sid, {"text": "second thing", "id": "msg-0002", "attachments": [up["id"]]})
    m = until(lambda: done(p, sid, 4), what="the second reply")
    post = lambda what, body, want=200, s=sid: p("POST", "/api/session/%s/%s" % (s, what), body, want)
    whole = post("fork", {"id": "f-1"})
    assert whole["id"] != sid and whole["title"] == "Retry in the client (fork)" and post("fork", {"id": "f-1"})["id"] == whole["id"], whole
    assert whole.get("parentId") == p.row(sid).get("parentId")
    texts = lambda s: [x["text"] for x in p("GET", "/api/session/%s/messages" % s)["messages"]]
    assert texts(whole["id"]) == [x["text"] for x in m]
    assert texts(post("fork", {"id": "f-2", "message": m[1]["id"]})["id"]) == ["first thing", "You said: first thing"]
    assert len(texts(post("fork", {"id": "f-3", "message": m[2]["id"]})["id"])) == 2  # a prompt: up to it
    p("POST", "/api/session/%s/send" % whole["id"], {"text": "in the fork", "id": "msg-f"})
    until(lambda: "You said: in the fork" in texts(whole["id"]), what="the fork answering")
    assert texts(sid) == [x["text"] for x in m], "the chat it came from stays as it was"
    assert len(p.rows()) == 4, [r["title"] for r in p.rows()]
    att = m[2]["attachments"][0]["url"]
    post("edit", {"id": "e-1", "message": m[2]["id"], "text": "second, better", "attachments": [att]})
    post("edit", {"id": "e-1", "message": m[2]["id"], "text": "second, better", "attachments": [att]})
    n = until(lambda: done(p, sid, 4), what="the answer to the edit")
    assert [x["text"] for x in n][2:] == ["second, better", n[3]["text"]] and len(n[2]["attachments"]) == 1, n
    post("edit", {"id": "e-2", "message": m[2]["id"], "text": "x"}, 409)  # it isn't in the chat any more
    post("edit", {"id": "e-3", "message": n[3]["id"], "text": "x"}, 409)  # not theirs to write
    post("edit", {"id": "e-4", "message": n[2]["id"], "text": " "}, 400)
    post("edit", {"id": "e-5", "message": n[2]["id"], "text": "x", "attachments": ["/etc/passwd"]}, 409)
    post("retry", {"id": "r-0"}, 400)
    post("retry", {"id": "r-1", "message": n[3]["id"]})
    r = until(lambda: (lambda x: x if x and x[2]["id"] != n[2]["id"] else None)(done(p, sid, 4)), what="the retry")
    assert [x["text"] for x in r] == [x["text"] for x in n] and len(r[2]["attachments"]) == 1, r
    p("POST", "/api/session/%s/send" % sid, {"text": "SLOW", "id": "msg-0003"})
    until(lambda: len(texts(sid)) == 6, what="working")
    for what in ("fork", "retry", "edit"):
        post(what, {"id": "w-1", "message": r[1]["id"], "text": "x"}, 409)
    p("POST", "/api/session/%s/stop" % sid, {})


def t_handoff(env):
    env.up()
    p = env.phone
    sid = env.spawn(kind="shell")["id"]
    chat = env.spawn(kind="claude-code", prompt="SLOW")["id"]
    st = p.stream("/api/session/%s/stream" % sid)
    until(lambda: st.of("snapshot"), what="snapshot")
    p("POST", "/api/session/%s/input" % sid, {"data": b64("echo before-up\r"), "id": "h1"})
    until(lambda: "\nbefore-up" in p("GET", "/api/session/%s/screen" % sid)["text"], what="echo")
    last = max(e["seq"] for _, k, e in st.events if k in ("snapshot", "diff"))
    pid = env.proc.pid
    t0 = time.time()
    code, txt = env.cli(env.bins[1], "--daemon-upgrade")
    assert code == 0, txt
    until(env.alive_http, 10, "the gateway after the upgrade")
    gap = time.time() - t0
    assert env.proc.poll() is None and env.proc.pid == pid
    until(lambda: st.closed, what="the old stream ending")
    st2 = p.stream("/api/session/%s/stream" % sid)
    snap = until(lambda: st2.of("snapshot"), what="snapshot after")[0]
    assert snap["seq"] > last, (snap["seq"], last)
    p("POST", "/api/session/%s/input" % sid, {"data": b64("echo before-up\r"), "id": "h1"})  # a resend across the upgrade
    p("POST", "/api/session/%s/input" % sid, {"data": b64("echo after-up\r"), "id": "h2"})
    until(lambda: "\nafter-up" in p("GET", "/api/session/%s/screen" % sid)["text"], what="echo after")
    assert p("GET", "/api/session/%s/screen" % sid)["text"].count("\nbefore-up") == 1
    until(lambda: "word399" in p("GET", "/api/session/%s/messages" % chat)["messages"][-1]["text"], 20, "the chat finishing")
    return "gateway back %.0f ms after the upgrade began" % (gap * 1000)


def t_hostile(env):
    env.up()
    p = env.phone

    def poke(data, wait=2.0):
        s = socket.create_connection(("127.0.0.1", env.port), 5)
        s.settimeout(wait)
        try:
            s.sendall(data)
            return s.recv(4096)
        except (socket.timeout, OSError):
            return b""
        finally:
            s.close()
    tok = ("X-Diri-Token: %s\r\n" % env.token).encode()
    poke(b"GET / HTTP/1.1\r\nA: " + b"x" * 70000)
    assert b" 400 " in poke(b"POST /api/voice HTTP/1.1\r\nHost: x\r\n" + tok + b"Content-Length: 99999999999\r\n\r\n")
    assert b" 400 " in poke(b"\x16\x03\x01garbage\r\n\r\n")
    assert b" 413 " in poke(b"POST /api/voice HTTP/1.1\r\nHost: x\r\n" + tok + b"Content-Length: 5000000\r\n\r\n")
    assert b" 400 " in poke(b"POST /api/voice HTTP/1.1\r\nHost: x\r\n" + tok + b"Content-Length: -4\r\n\r\n")
    poke(b"POST /api/voice HTTP/1.1\r\nHost: x\r\n" + tok + b"Content-Length: 4\r\nContent-Length: 9\r\n\r\nabcd")
    poke(b"POST /api/voice HTTP/1.1\r\nHost: x\r\n" + tok + b"Transfer-Encoding: chunked\r\n\r\nzz\r\n")
    deep = b"[" * 100000
    assert b" 400 " in poke(b"POST /api/voice HTTP/1.1\r\nHost: x\r\n" + tok + b"Content-Length: %d\r\n\r\n" % len(deep) + deep)
    poke(b"GET /api/session/..%2f..%2fetc%2fpasswd/note HTTP/1.1\r\nHost: x\r\n" + tok + b"\r\n")
    poke(b"GET /api/session/%00%ff%zz/grid HTTP/1.1\r\nHost: x\r\n" + tok + b"\r\n")
    import random
    rnd = random.Random(7)
    base = b"POST /api/session/a/input HTTP/1.1\r\nHost: x\r\n" + tok + b"Content-Length: 20\r\n\r\n" + b'{"data":"YQ==","id":1}'
    for _ in range(300):
        b = bytearray(base)
        for _ in range(rnd.randrange(1, 8)):
            b[rnd.randrange(len(b))] = rnd.randrange(256)
        poke(bytes(b[:rnd.randrange(1, len(b))]), 0.01)
    # A pile of idle connections can't lock the phone out for long, or grow without limit.
    idle = []
    for _ in range(120):
        try: idle.append(socket.create_connection(("127.0.0.1", env.port), 1))
        except OSError: break
    for s in idle: s.close()
    until(env.alive_http, 10, "recovery after the pile")


def t_slow(env):
    """A phone that stops reading must not hold up the terminal, the daemon or another phone."""
    env.up()
    p = env.phone
    sid = env.spawn(kind="shell")["id"]
    stuck = [p.stream("/api/session/%s/stream" % sid, rcvbuf=2048) for _ in range(4)]
    time.sleep(0.3)
    t0 = time.time()
    p("POST", "/api/session/%s/send" % sid, {"text": "for i in $(seq 1 60000); do echo \"line $i xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"; done; echo all-$((1+1))", "submit": True})
    worst = 0
    while time.time() - t0 < 30:
        a = time.time()
        p("GET", "/api/sessions")
        worst = max(worst, time.time() - a)
        if "\nall-2" in p("GET", "/api/session/%s/screen" % sid)["text"]:
            break
    else:
        raise AssertionError("the terminal stalled")
    assert worst < 0.5, worst
    rss = int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(env.proc.pid)]))
    for s in stuck: s.close()
    return "60k lines in %.1f s with 4 stuck phones; slowest list %.0f ms; %d MB" % (time.time() - t0, worst * 1000, rss // 1024)


def t_idle(env):
    env.up()
    p = env.phone
    sid = env.spawn(kind="shell")["id"]
    cpu = lambda: [float(x) for x in subprocess.check_output(["ps", "-o", "time=", "-p", str(env.proc.pid)]).decode().strip().replace(":", " ").split()]
    secs = lambda: sum(v * m for v, m in zip(reversed(cpu()), (1, 60, 3600)))
    st = p.stream("/api/session/%s/stream" % sid)
    ev = p.stream("/api/events")
    until(lambda: st.of("snapshot"), what="snapshot")
    time.sleep(2)
    n, a = len(st.events), secs()
    time.sleep(20)
    used = secs() - a
    assert len(st.events) - n <= 1, "an idle terminal sent %d frames" % (len(st.events) - n)
    assert used < 0.25, used
    time.sleep(12)  # past two heartbeats, each with its own auth check
    p("POST", "/api/session/%s/input" % sid, {"data": b64("echo still-here\r"), "id": "s1"})
    n2 = len(ev.events)
    until(lambda: any("still-here" in json.dumps(e) for e in st.of("diff")), what="a stream that lasts")
    assert not st.closed and not ev.closed
    st.close(); ev.close()
    # Connections come and go without leaving memory or descriptors behind.
    fds = lambda: int(subprocess.check_output("lsof -p %d | wc -l" % env.proc.pid, shell=True))
    for _ in range(30): p("GET", "/api/sessions")
    f0 = fds()
    for i in range(1500): p("GET", "/api/session/%s/grid" % sid)
    r0 = int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(env.proc.pid)]))
    for i in range(3000): p("GET", "/api/session/%s/grid" % sid)
    r1 = int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(env.proc.pid)]))
    time.sleep(0.5)
    assert fds() <= f0 + 2, (f0, fds())
    assert r1 - r0 < 3000, "grew %d KB in 3000 requests" % (r1 - r0)
    return "%.2f s CPU in 20 s with two idle streams; memory %+d KB over 3000 requests" % (used, r1 - r0)


def t_settings(env):
    """The Settings page's requests, and waiting for Diri 1.0 to let go of the port."""
    env.env["DIRI_PHONE_AWAKE"] = "1"
    awake = lambda: subprocess.run(["pgrep", "-P", str(env.proc.pid), "caffeinate"], capture_output=True, text=True).stdout.split()
    busy = socket.socket()
    busy.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    busy.bind(("127.0.0.1", env.port)); busy.listen(1)
    env.start(env.bins[0])
    c = H.Client(env.sock)
    c.send({"op": "phone_set", "enabled": False})  # no hello: an agent's tool, not the app
    c.pump(0.5)
    assert not [e for e in c.events if e.get("ev") == "phone_state"]
    c.close()
    c = H.Client(env.sock)
    c.send({"op": "hello", "app": True})

    def op(**kw):
        c.pump(0.05)
        del c.events[:]
        c.send(kw)
        c.wait(lambda: any(e.get("ev") == "phone_state" for e in c.events), what=kw["op"])
        return [e for e in c.events if e.get("ev") == "phone_state"][-1]
    until(lambda: op(op="phone_state")["state"] == "port_busy", what="seeing the port taken")
    assert op(op="phone_state")["enabled"] and op(op="phone_state")["link"] == ""  # on, as in 1.0
    assert not awake()  # nothing to stay awake for yet
    busy.close()
    t0 = time.time()
    c.wait(lambda: any(e.get("ev") == "phone_changed" for e in c.events), what="the page hearing of it")
    until(env.alive_http, 10, "the takeover")
    took = time.time() - t0
    kept = until(awake, what="keeping the Mac awake")
    assert len(kept) == 1
    st = op(op="phone_state")
    assert st["state"] == "on" and st["link"] == "http://127.0.0.1:%d/?token=%s" % (env.port, env.token), st["state"]
    ev = env.phone.stream("/api/events")
    until(lambda: ev.of("ready"), what="events")
    new = op(op="phone_rotate")["link"].split("token=")[1]
    assert new != env.token
    until(lambda: ev.closed, 5, "the old stream ending")
    assert env.phone.raw("GET", "/api/sessions")[0] == 401
    env.phone.token = new
    env.phone.rows()
    c.close()
    code, txt = env.cli(env.bins[1], "--daemon-upgrade")
    assert code == 0, txt
    until(env.alive_http, 10, "the gateway after the upgrade")
    assert awake() == kept, (awake(), kept)  # the same one, not a second
    c = H.Client(env.sock)
    c.send({"op": "hello", "app": True})
    off = op(op="phone_set", enabled=False)
    until(lambda: not awake(), 5, "letting the Mac sleep")
    assert off["state"] == "off" and not off["enabled"] and off["link"] == "" and not env.alive_http()
    c.close()
    env.proc.terminate(); env.proc.wait(10)
    env.start(env.bins[0])
    time.sleep(1)
    assert not env.alive_http(), "came back on by itself"
    c = H.Client(env.sock)
    c.send({"op": "hello", "app": True})
    op(op="phone_set", enabled=True)
    until(env.alive_http, 10, "turning on")
    env.phone.rows()
    return "port taken over in %.1f s" % took



def t_address(env):
    """A custom address: what the link says, where the gateway listens, and who gets in."""
    def client():
        c = H.Client(env.sock)
        c.send({"op": "hello", "app": True})
        return c

    def op(c, **kw):
        c.pump(0.05)
        del c.events[:]
        c.send(kw)
        c.wait(lambda: any(e.get("ev") == "phone_state" for e in c.events), what=kw["op"])
        return [e for e in c.events if e.get("ev") == "phone_state"][-1]
    env.up()
    c = client()
    assert op(c, op="phone_state")["address"] == ""
    assert op(c, op="phone_set", address="127.0.0.1:7380")["address"] == ""  # an iPhone can't use it
    ev = env.phone.stream("/api/events")
    until(lambda: ev.of("ready"), what="events")
    assert op(c, op="phone_set", address="100.64.0.1")["address"] == "100.64.0.1:7380"
    until(lambda: ev.closed, 5, "the old socket's stream ending")
    until(lambda: op(c, op="phone_state")["state"] == "on", what="listening again")
    assert op(c, op="phone_state")["link"] == "http://100.64.0.1:7380/?token=" + env.token
    st = op(c, op="phone_set", address="https://mac.example")  # only the words of the link change
    assert st["state"] == "on" and st["link"] == "https://mac.example/?token=" + env.token
    st = op(c, op="phone_set", tailnet=True)  # callers can't be told apart: still the shared code
    assert not st["tailnet"] and st["link"].endswith(env.token)
    env.phone.rows()
    op(c, op="phone_set", tailnet=False)
    until(lambda: op(c, op="phone_set", address="")["link"] == "http://127.0.0.1:%d/?token=%s" % (env.port, env.token), what="the way back")
    # From one-by-one pairing it takes a new code. When that can't be written nothing changes: the old one may be a removed iPhone's.
    assert op(c, op="phone_set", tailnet=True)["tailnet"]
    os.chmod(env.sup, 0o500)
    try:
        st = op(c, op="phone_set", address="100.64.0.1")
    finally:
        os.chmod(env.sup, 0o700)
    assert st.get("address_failed") and st["address"] == "" and st["tailnet"] and env.token not in st["link"], st
    st = op(c, op="phone_set", address="100.64.0.1")
    assert "address_failed" not in st and st["address"] == "100.64.0.1:7380" and not st["tailnet"]
    until(lambda: op(c, op="phone_state")["state"] == "on", what="listening with the new code")
    new = op(c, op="phone_state")["link"].split("token=")[1]
    assert new != env.token and env.phone.raw("GET", "/api/sessions")[0] == 401
    env.token = env.phone.token = new
    env.phone.rows()
    op(c, op="phone_set", tailnet=False)
    c.close()
    env.proc.terminate(); env.proc.wait(10)

    # As on a person's Mac: the real port, no test switch. The address is kept, so Tailscale's is never looked at.
    probe = socket.socket()
    probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        probe.bind(("127.0.0.1", 7380)); probe.listen(1)
    except OSError:
        return "127.0.0.1:7380 is in use here: the real port was not tried"
    finally:
        probe.close()
    del env.env["DIRI_PHONE_LOOPBACK"]
    env.phone.port = 7380
    env.up()
    heard = subprocess.run(["lsof", "-nP", "-a", "-p", str(env.proc.pid), "-iTCP", "-sTCP:LISTEN", "-Fn"], capture_output=True, text=True).stdout
    assert [l[1:] for l in heard.splitlines() if l.endswith(":7380")] == ["127.0.0.1:7380"], heard
    vpn = socket.socket(); vpn.bind(("127.0.0.1", 0)); vpn.listen(8)  # the VPN app, carrying the iPhone's connections

    def pump(a, b):
        try:
            while d := a.recv(65536): b.sendall(d)
        except OSError: pass
        for s in (a, b):
            try: s.shutdown(socket.SHUT_RDWR)
            except OSError: pass

    def carry():
        while True:
            a, _ = vpn.accept()
            b = socket.create_connection(("127.0.0.1", 7380))
            for x, y in ((a, b), (b, a)): threading.Thread(target=pump, args=(x, y), daemon=True).start()
    threading.Thread(target=carry, daemon=True).start()
    far = Phone(vpn.getsockname()[1], env.token)
    far.rows()
    ev = far.stream("/api/events")
    until(lambda: ev.of("ready"), what="events through the VPN")
    for bad in ("", "wrong", env.token[:-1]):
        assert Phone(far.port, bad).raw("GET", "/api/sessions")[0] == 401
    c = client()
    op(c, op="phone_rotate")
    until(lambda: ev.closed, 5, "the disconnected iPhone's stream ending")
    assert far.raw("GET", "/api/sessions")[0] == 401
    c.close()
    return "listens on 127.0.0.1:7380 only"


FAKE_SSH = r'''#!/bin/sh
# No network: drops ssh's options and runs the command here, with a HOME of its own.
while [ $# -gt 0 ]; do
  case "$1" in -o|-p|-l|-i|-F|-J) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac
done
host="$1"; shift
[ "$host" = box ] || { echo "ssh: no route to $host" >&2; exit 255; }
HOME=@HOME@; export HOME; cd "$HOME"
exec /bin/sh -c "$*"
'''


def t_host(env):
    """A session on another machine, over a fake ssh and the real helper."""
    far = os.path.join("/tmp", "dphh%d" % os.getpid())  # short: the helper's socket path has to fit
    os.makedirs(os.path.join(far, "work", "api"))
    ssh = os.path.join(far, "ssh")
    open(ssh, "w").write(FAKE_SSH.replace("@HOME@", far)); os.chmod(ssh, 0o755)
    env.env["DIRI_PHONE_SSH"] = ssh
    json.dump({"hosts": [{"name": "box", "target": "box"}, {"name": "gone", "target": "gone"}]}, open(os.path.join(env.home, ".diri-odin", "hosts.json"), "w"))
    env.up()
    p = env.phone
    sid = None
    try:
        hosts = p("GET", "/api/hosts")["hosts"]
        assert len(hosts) == 2, hosts
        d = p("GET", "/api/directories?host=box&path=~/work")
        assert [e["name"] for e in d["entries"]] == ["api"], d
        assert any(a["kind"] == "shell" for a in p("GET", "/api/agents?host=box")["agents"])
        t0 = time.time()
        p("GET", "/api/directories?host=gone&path=~", want=502)
        s = p("POST", "/api/spawn", {"kind": "shell", "cwd": far + "/work", "host": "box"})
        sid = s["id"]
        assert p.row(sid) and s.get("host") == "box", s
        st = p.stream("/api/session/%s/stream" % sid)
        until(lambda: st.of("snapshot"), 20, what="snapshot")
        p("POST", "/api/session/%s/resize" % sid, {"cols": 50, "rows": 18})
        p("POST", "/api/session/%s/input" % sid, {"data": b64("echo far-$((6*7)); pwd\r"), "id": "r1"})
        p("POST", "/api/session/%s/input" % sid, {"data": b64("echo far-$((6*7)); pwd\r"), "id": "r1"})
        t = until(lambda: (lambda t: t if "\nfar-42" in t else None)(p("GET", "/api/session/%s/screen" % sid)["text"]), 20, what="the host's answer")
        assert t.count("\nfar-42") == 1 and "dphh" in t, t
        assert p("GET", "/api/session/%s/grid" % sid)["cols"] == 50
        p("GET", "/api/session/%s/diff" % sid, want=404)
        st.close()
        # One from Diri 1.0 starts there when it is opened, as on the Mac.
        far1 = "r:" + d1_rows(env, {"sid": "onhost", "agent": "Shell", "host": "box", "cwd": far + "/work", "project": "", "launch": {"sid": "onhost"}})["onhost"]
        until(lambda: p.row(far1), what="1.0's session on the host")
        p("POST", "/api/session/%s/resize" % far1, {"cols": 60, "rows": 20})
        p("POST", "/api/session/%s/input" % far1, {"data": b64("echo moved-$((6*7)); pwd\r"), "id": "r2"})
        t = until(lambda: (lambda t: t if "\nmoved-42" in t else None)(p("GET", "/api/session/%s/screen" % far1)["text"]), 20, what="1.0's session on the host answering")
        p("POST", "/api/session/%s/kill" % far1, {})
        until(lambda: p.row(far1) is None, what="closed for good")
        time.sleep(7)  # let go of; the session keeps running there
        assert "\nfar-42" in p("GET", "/api/session/%s/screen" % sid)["text"]
    finally:
        if sid: p("POST", "/api/session/%s/kill" % sid, {})
        time.sleep(1)
        shutil.rmtree(far, ignore_errors=True)
    until(lambda: p.row(sid) is None or p.row(sid).get("archivedAt"), what="closed")


def t_nohelper(env):
    """The app's helper files are missing: hosts say so at once instead of timing out."""
    bare = os.path.join(env.root, "bare")
    os.makedirs(bare)
    shutil.copy(env.bins[0], bare)
    json.dump({"hosts": [{"name": "box", "target": "box"}]}, open(os.path.join(env.home, ".diri-odin", "hosts.json"), "w"))
    json.dump({"sessions": [{"sid": "0123456789abcdef", "host": "box", "agent": "Shell", "title": "far"}]}, open(os.path.join(env.home, ".diri-odin", "remote-sessions.json"), "w"))
    env.up(os.path.join(bare, os.path.basename(env.bins[0])))
    p = env.phone
    t0 = time.time()
    e = p("POST", "/api/spawn", {"kind": "shell", "cwd": "/tmp", "host": "box"}, want=502)
    assert "missing the files" in e["error"], e
    sid = "r:0123456789abcdef"
    for what in ("grid", "screen", "history"):
        assert "missing the files" in p("GET", "/api/session/%s/%s" % (sid, what), want=502)["error"]
    p("POST", "/api/session/%s/send" % sid, {"text": "x"}, want=502)
    st = p.stream("/api/session/%s/stream" % sid)
    until(lambda: st.of("snapshot"), what="the sentence")
    assert "Reinstall" in json.dumps(st.of("snapshot")[0])
    assert p.row(sid)["host"] == "box"
    took = time.time() - t0
    assert took < 2, took
    return "answered in %.0f ms" % (took * 1000)


def t_mac(env):
    """The same terminal open on the Mac and the phone: sizes, and typing on either."""
    env.up()
    p = env.phone
    sid = env.spawn(kind="shell")["id"]
    m = T.Term(env, sid, cwd=env.repo, cols=120, rows=40)
    size = lambda: (lambda g: (g["cols"], g["rows"]))(p("GET", "/api/session/%s/grid" % sid))
    until(lambda: size() == (120, 40), what="the Mac's size")
    p("POST", "/api/session/%s/resize" % sid, {"cols": 48, "rows": 20})
    until(lambda: size() == (48, 20), what="the phone's size")
    p("POST", "/api/session/%s/input" % sid, {"data": b64("echo from-phone\r"), "id": "m1"})
    m.wait_data("from-phone")
    p("POST", "/api/session/%s/refit" % sid, {})
    until(lambda: size() == (120, 40), what="the hand-back")
    p("POST", "/api/session/%s/resize" % sid, {"cols": 48, "rows": 20})
    m.type("echo from-mac\r")  # typing on the Mac takes the size back
    until(lambda: size() == (120, 40), what="the Mac's size after typing")
    until(lambda: "\nfrom-mac" in p("GET", "/api/session/%s/screen" % sid)["text"], what="the Mac's typing")
    p("POST", "/api/session/%s/resize" % sid, {"cols": 48, "rows": 20})
    m.send(T.RESIZE, struct.pack("<HH", 100, 30))  # the Mac's window changed meanwhile
    until(lambda: size() == (100, 30), what="the Mac's new size")
    p("POST", "/api/session/%s/refit" % sid, {})
    time.sleep(0.2)
    assert size() == (100, 30), size()
    m.close()


FAKE_CODEX = r"""#!/usr/bin/env python3
import os, sys
if sys.argv[1:2] and sys.argv[1] in ("--version", "app-server", "login", "mcp", "exec", "features"): sys.exit(0)
open(os.environ["HOME"] + "/codex.log", "a").write("%d %s\n" % (os.getpid(), " ".join(sys.argv[1:])))
print("fake codex", " ".join(sys.argv[1:]), flush=True)
for l in sys.stdin: print("got", l.strip(), flush=True)
"""


def d1_id(sid):
    h = 0xcbf29ce484222325
    for b in sid.encode(): h = (h ^ b) * 0x100000001b3 & (1 << 64) - 1
    return "d1%016x" % h


def d1_rows(env, *rows):
    out = []
    for i, r in enumerate(rows):
        e = {"agent": "Codex", "cwd": env.repo, "project": env.repo, "title": r["sid"], "ts": 1790000000 + i}
        e.update(r)
        e.setdefault("launch", {"sid": r["sid"], "bin": "codex", "args": ["--model", "m1"]})
        out.append(e)
    path = os.path.join(env.home, ".diri-odin", "diri1_rows.json")
    open(path + ".new", "w").write(json.dumps({"version": 1, "tabs": [], "rows": out}))
    os.rename(path + ".new", path)
    return {r["sid"]: d1_id(r["sid"]) for r in rows}


def t_d1(env):
    """Sessions from Diri 1.0 that nobody opened in Odin yet, with the app quit."""
    q = os.path.join(env.home, ".local", "bin", "codex")
    open(q, "w").write(FAKE_CODEX); os.chmod(q, 0o755)
    for rc in (".bashrc", ".bash_profile"):  # a login shell's own PATH would put a real codex first
        open(os.path.join(env.home, rc), "a").write("export PATH=%s\n" % env.env["PATH"])
    log = os.path.join(env.home, "codex.log")
    starts = lambda conv: [l for l in (open(log).read() if os.path.exists(log) else "").splitlines() if l.endswith("resume " + conv) or " resume %s " % conv in l]
    env.up()
    p = env.phone
    assert p.rows() == []
    ev = p.stream("/api/events")
    until(lambda: ev.of("ready"), what="events")
    ids = d1_rows(env,
        {"sid": "boss", "resume": "conv-boss-1", "title": "Plan the\nrelease"},
        {"sid": "child", "resume": "conv-child-1", "parent": "boss", "pinned": True},
        {"sid": "old", "resume": "conv-old-0001", "archived": 1780000000},
        {"sid": "pane", "agent": "Shell", "parent": "boss", "launch": {"sid": "pane"}},
        {"sid": "closed", "resume": "conv-closed-1", "closed": True},
        {"sid": "taken", "resume": "conv-taken-1", "taken": True, "row": "t-1"},
        {"sid": "twin", "resume": "conv-child-1"},
        {"sid": "ext", "resume": "conv-ext-00001"},
        {"sid": "quiet", "resume": "conv-quiet-1"},
        {"sid": "far", "host": "box", "title": "On a host", "parent": "boss"})
    until(lambda: len(ev.of("session.created")) >= 7, what="the rows arriving by event")
    rows = {r["id"]: r for r in p.rows()}
    boss, child, old, pane = (rows[ids[k]] for k in ("boss", "child", "old", "pane"))
    assert boss["title"] == "Plan the release" and boss["kind"] == {"codex": {}} and boss["projectID"] == env.repo and boss["gitBranch"] == "main", boss
    assert child["parent"] == child["parentID"] == ids["boss"] and child["pinned"] and "parent" not in boss, child
    assert old["settled"] and old["archivedAt"] == 1780000000000 and not boss["settled"], old
    assert "parent" not in pane and pane["parentID"] == ids["boss"], pane  # the shipped app hides a shell with a parent
    assert rows["r:" + ids["far"]]["host"] == "box" and rows["r:" + ids["far"]]["parent"] == ids["boss"]
    assert ids["closed"] not in rows and ids["taken"] not in rows
    # Looking starts nothing.
    for what in ("grid", "screen", "history", "transcript", "changes"):
        p("GET", "/api/session/%s/%s" % (ids["boss"], what))
    p("POST", "/api/session/%s/seen" % ids["boss"], {})
    p("POST", "/api/session/%s/settle" % ids["old"], {"settled": False})
    until(lambda: not p.row(ids["old"])["settled"], what="unsettled")
    p("POST", "/api/session/%s/settle" % ids["old"], {"settled": True})
    until(lambda: p.row(ids["old"])["settled"], what="settled")
    time.sleep(0.5)
    assert not os.path.exists(log), open(log).read()
    # Opened by four requests at once: one process, with 1.0's settings, under the same id.
    sts = [p.stream("/api/session/%s/stream" % ids["boss"]) for _ in range(3)]
    p("POST", "/api/session/%s/resize" % ids["boss"], {"cols": 50, "rows": 20})
    until(lambda: "fake codex" in p("GET", "/api/session/%s/screen" % ids["boss"])["text"], what="the resumed agent")
    until(lambda: all(s.of("snapshot") for s in sts), what="streams")
    time.sleep(0.5)
    runs = starts("conv-boss-1")
    assert len(runs) == 1 and "--model m1" in runs[0], open(log).read()
    p("POST", "/api/session/%s/send" % ids["boss"], {"text": "hello", "submit": True})
    until(lambda: "got hello" in p("GET", "/api/session/%s/screen" % ids["boss"])["text"], what="typing")
    for s in sts: s.close()
    # Its child keeps its place, and the same conversation can't be opened twice.
    p("POST", "/api/session/%s/send" % ids["child"], {"text": "hi", "submit": True})
    until(lambda: starts("conv-child-1"), what="the child")
    assert until(lambda: (p.row(ids["child"]) or {}).get("parent"), what="the child's row") == ids["boss"]
    assert p.row(ids["twin"]) is None
    e = p("POST", "/api/session/%s/send" % ids["twin"], {"text": "hi"}, want=409)
    assert "already open" in e["error"], e
    # Running in another app: nothing starts, and the phone is told why.
    other = subprocess.Popen([sys.executable, q, "resume", "conv-ext-00001"], env=env.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        until(lambda: starts("conv-ext-00001"), what="the other app's agent")
        e = p("POST", "/api/session/%s/input" % ids["ext"], {"data": b64("x"), "id": "e1"}, want=409)
        assert "on your Mac" in e["error"], e
        st = p.stream("/api/session/%s/stream" % ids["ext"])
        snap = until(lambda: st.of("snapshot"), what="the sentence")[0]
        assert "This conversation is running in" in json.dumps(snap), snap
        st.close()
    finally:
        other.kill(); other.wait()
    p("POST", "/api/session/%s/resize" % ids["ext"], {"cols": 60, "rows": 20})
    until(lambda: len(starts("conv-ext-00001")) == 2, what="opening it once it ended there")
    # Closed on the phone, opened or not: gone for the app too, and after a restart.
    for k in ("boss", "quiet"):
        p("POST", "/api/session/%s/kill" % ids[k], {})
        until(lambda: p.row(ids[k]) is None, what="closed " + k)
    saved = {r["sid"]: r for r in json.load(open(os.path.join(env.home, ".diri-odin", "diri1_rows.json")))["rows"]}
    assert saved["boss"]["closed"] and saved["quiet"]["closed"] and not saved["old"].get("closed") and saved["old"]["launch"]["args"] == ["--model", "m1"], saved
    assert not starts("conv-quiet-1")
    p("POST", "/api/session/%s/input" % ids["boss"], {"data": b64("x"), "id": "e2"}, want=404)
    env.proc.terminate(); env.proc.wait(10); env.start(env.bins[0])
    until(env.alive_http, 10, "the gateway again")
    rows = {r["id"]: r for r in p.rows()}
    assert ids["boss"] not in rows and ids["quiet"] not in rows and rows[ids["child"]]["parent"] == ids["boss"], rows.keys()
    # A terminal saved across that restart, whose conversation another app picked up meanwhile.
    n = len(starts("conv-child-1"))
    other = subprocess.Popen([sys.executable, q, "resume", "conv-child-1"], env=env.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        until(lambda: len(starts("conv-child-1")) == n + 1, what="the other app's agent")
        p("POST", "/api/session/%s/input" % ids["child"], {"data": b64("x"), "id": "c1"}, want=409)
        time.sleep(0.5)
        assert len(starts("conv-child-1")) == n + 1
    finally:
        other.kill(); other.wait()
    p("POST", "/api/session/%s/input" % ids["child"], {"data": b64("x"), "id": "c2"})
    until(lambda: len(starts("conv-child-1")) == n + 2, what="resuming it after that")
    # A thousand of them.
    d1_rows(env, *[{"sid": "s%04d" % i, "resume": "conv-many-%04d" % i, "archived": 1780000000 if i > 100 else 0} for i in range(1500)])
    until(lambda: len(p.rows()) >= 1500, what="many rows")
    t0 = time.time()
    for _ in range(5): p.rows()
    ms = (time.time() - t0) * 200
    assert ms < 400, ms
    return "1500 rows listed in %.0f ms" % ms


def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
    return port


def tunnel(env, sid, port, request, token=None, route="preview"):
    """One preview tunnel: the upgrade, then `request` as raw bytes; returns the reply head and all
    the bytes after it (the server closes: http.server speaks HTTP/1.0)."""
    s = socket.create_connection(("127.0.0.1", env.port), timeout=10)
    s.sendall(("GET /api/session/%s/%s/%d HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Diri-Token: %s\r\nUpgrade: diri-preview\r\nConnection: Upgrade\r\n\r\n"
               % (sid, route, port, token or env.token)).encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        b = s.recv(4096)
        if not b:
            break
        buf += b
    head, rest = buf.split(b"\r\n\r\n", 1) if b"\r\n\r\n" in buf else (buf, b"")
    status = int(head.split(b" ")[1]) if head else 0
    if status != 101:
        s.close()
        return status, head, rest
    s.sendall(request)
    while True:
        b = s.recv(65536)
        if not b:
            break
        rest += b
    s.close()
    h, body = rest.split(b"\r\n\r\n", 1)
    return int(h.split(b" ")[1]), h, body


def t_preview(env):
    env.up()
    p = env.phone
    site = os.path.join(env.repo, "site")
    os.makedirs(os.path.join(site, "docs"))
    open(os.path.join(site, "index.html"), "w").write('<!doctype html><title>Harbor &amp; tide</title><link rel="stylesheet" href="/style.css"><a href="/docs/">Docs</a>')
    open(os.path.join(site, "style.css"), "w").write("body{color:#123}" + "x" * 300000)
    open(os.path.join(site, "docs", "index.html"), "w").write("<title>Docs</title>")
    s = env.spawn(kind="shell")
    sid = s["id"]
    assert p("GET", "/api/session/%s/preview" % sid) == {"servers": []}
    until(lambda: "$" in p("GET", "/api/session/%s/screen" % sid)["text"], what="the prompt")
    port = free_port()
    p("POST", "/api/session/%s/send" % sid, {"text": "cd site && python3 -m http.server %d --bind 127.0.0.1" % port, "submit": True})
    found = until(lambda: p("GET", "/api/session/%s/preview" % sid)["servers"], 15, "the server found")
    assert found == [{"port": port, "title": "Harbor & tide", "everywhere": False}], found
    st, h, body = tunnel(env, sid, port, b"GET / HTTP/1.1\r\nHost: localhost:%d\r\n\r\n" % port)
    assert st == 200 and b"Harbor &amp; tide" in body, (st, h)
    st, h, body = tunnel(env, sid, port, b"GET /style.css HTTP/1.1\r\nHost: localhost:%d\r\n\r\n" % port)
    assert st == 200 and len(body) == 300016 and b"text/css" in h, (st, h, len(body))
    st, h, body = tunnel(env, sid, port, b"GET /docs HTTP/1.1\r\nHost: localhost:%d\r\n\r\n" % port)
    assert st == 301 and b"Location: /docs/" in h, (st, h)
    # A chat in the same folder sees it too: an agent's server outlives the turn that started it.
    chat = env.spawn(kind="claude-code", prompt="hello")["id"]
    assert [x["port"] for x in p("GET", "/api/session/%s/preview" % chat)["servers"]] == [port]
    st, _, body = tunnel(env, chat, port, b"GET /docs/ HTTP/1.1\r\n\r\n")
    assert st == 200 and b"<title>Docs</title>" in body, (st, body)
    # A server no session started, even one that serves a page: not listed, not reachable.
    other = os.path.join(env.root, "elsewhere")
    os.makedirs(other)
    open(os.path.join(other, "index.html"), "w").write("<title>Private</title>")
    stray_port = free_port()
    stray = subprocess.Popen([sys.executable, "-m", "http.server", str(stray_port), "--bind", "127.0.0.1"], cwd=other, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        def answers():
            try:
                socket.create_connection(("127.0.0.1", stray_port), timeout=1).close()
                return True
            except OSError:
                return False
        until(answers, what="the stray server")
        assert [x["port"] for x in p("GET", "/api/session/%s/preview" % sid)["servers"]] == [port]
        st, _, _ = tunnel(env, sid, stray_port, b"GET / HTTP/1.1\r\n\r\n")
        assert st == 403, st
        st, _, _ = tunnel(env, sid, env.port, b"GET / HTTP/1.1\r\n\r\n")
        assert st == 403, st
    finally:
        stray.kill()
        stray.wait()
    st, _, _ = tunnel(env, sid, port, b"GET / HTTP/1.1\r\n\r\n", token="0" * 64)
    assert st == 401, st
    st, _, _ = tunnel(env, "nope", port, b"GET / HTTP/1.1\r\n\r\n")
    assert st == 404, st
    st, _, _ = p.raw("GET", "/api/session/%s/preview/%d" % (sid, port))
    assert st == 400, st
    assert "preview" in p("GET", "/api/health")["features"]
    # Stopped: gone from the list, and the tunnel says so.
    p("POST", "/api/session/%s/key" % sid, {"key": "ctrl-c"})
    until(lambda: p("GET", "/api/session/%s/preview" % sid)["servers"] == [], what="the server gone")
    st, _, body = tunnel(env, sid, port, b"GET / HTTP/1.1\r\n\r\n")
    assert st in (403, 502), (st, body)


def git_scene(env, branch="feat/retry"):
    """A worktree of the repo on its own branch, GitHub as a bare repository, and gh as scripts/fake_gh.py."""
    here = os.path.dirname(os.path.abspath(__file__))
    bare, state = os.path.join(env.work, "origin.git"), os.path.join(env.work, "gh.json")
    gh = os.path.join(env.home, ".local", "bin", "gh")
    open(gh, "w").write("#!/bin/sh\nexec /usr/bin/python3 '%s/fake_gh.py' '%s' \"$@\"\n" % (here, state))
    os.chmod(gh, 0o755)
    json.dump({"signed_in": True, "viewer": "dock", "origin": bare, "prs": [],
               "repo": {"mergeCommitAllowed": True, "squashMergeAllowed": True, "rebaseMergeAllowed": False, "viewerDefaultMergeMethod": "SQUASH", "viewerPermission": "WRITE"}}, open(state, "w"))
    tree = os.path.join(env.work, "retry")
    def g(*a, cwd=env.repo):
        return subprocess.run(["git", "-C", cwd, *a], check=True, capture_output=True, text=True, env=env.env).stdout.strip()
    g("init", "-q", "--bare", "-b", "main", bare)
    url = "https://github.com/acme/harbor.git"
    for k, v in (("user.name", "Diri Test"), ("user.email", "test@example.com"), ("commit.gpgsign", "false"), ("url.%s.pushInsteadOf" % bare, url)):
        g("config", k, v)
    g("remote", "add", "origin", url)
    g("push", "-q", "-u", "origin", "main")
    g("worktree", "add", "-q", "-b", branch, tree, "origin/main")
    open(os.path.join(tree, "src", "client.ts"), "w").write("export const tries = 3\nexport const waits = [1, 2, 4]\n")
    open(os.path.join(tree, "src", "client.test.ts"), "w").write("test('a dropped connection is tried again', () => {})\n")
    return tree, bare, state, g


def t_ship(env):
    tree, bare, state, g = git_scene(env)
    env.up()
    p = env.phone
    assert {"gitActions", "pullRequest"} <= set(p("GET", "/api/health")["features"])
    sid = env.spawn(kind="claude-code", prompt="hello", cwd=tree)["id"]
    at = "/api/session/%s/" % sid
    s = p("GET", at + "git")
    assert s["actions"] == ["commit"] and s["branch"] == "feat/retry" and s["dirty"] == 2 and s["remote"] is True, s
    req = {"id": "ship-0001", "branch": s["branch"], "head": s["head"], "staged": False, "message": "Retry a dropped connection", "push": True}
    # Two taps on the wire at once, and one after: one commit, pushed once, main left alone.
    got = []
    ts = [threading.Thread(target=lambda: got.append(p.raw("POST", at + "git/commit", req, timeout=60)[0])) for _ in range(2)]
    for t in ts: t.start()
    for t in ts: t.join()
    assert got == [200, 200], got
    assert p("POST", at + "git/commit", req) == {"ok": True, "once": True}
    assert g("rev-list", "--count", "feat/retry", cwd=bare) == "2" and g("rev-list", "--count", "main", cwd=bare) == "1"
    s = p("GET", at + "git")
    assert s["actions"] == ["openPR"] and s["fill"]["title"] == "Retry a dropped connection", s
    pr = p("POST", at + "git/pr", {"id": "ship-0002", "branch": s["branch"], "head": s["head"], "title": "Retry a dropped connection", "body": "Three tries."})
    # The sidebar's row carries it at once.
    row = until(lambda: (lambda r: r if r and r.get("pr") else None)(p.row(sid)), what="the row's pull request")
    assert row["pr"]["number"] == 42 and row["pr"]["state"] == "open" and row["pr"]["url"] == pr["url"], row["pr"]
    page = p("GET", at + "pr")["pullRequest"]
    assert page["title"] == "Retry a dropped connection" and page["methods"][0] == "squash" and page["headOid"] == s["head"], page
    m = {"id": "ship-0003", "url": pr["url"], "method": "squash", "head": "0" * 40, "base": "main"}
    st, d, _ = p.raw("POST", at + "pr/merge", m)
    assert st == 409 and json.loads(d)["stale"], (st, d)
    p("POST", at + "pr/merge", dict(m, head=page["headOid"]))
    p("POST", at + "pr/merge", dict(m, head=page["headOid"]))
    assert len([a for a in json.load(open(state))["log"] if a[:2] == ["pr", "merge"]]) == 1
    until(lambda: (p.row(sid).get("pr") or {}).get("state") == "merged", 40, "the row to say merged")
    # A session outside a repository, and one on a host, have none of this.
    out = env.spawn(kind="shell", cwd=env.home)["id"]
    p("GET", "/api/session/%s/git" % out, want=404)


def ship_scene(env, state, g):
    """A pull request to read on the phone: a failed check, a review that wants changes, two threads."""
    tree = os.path.join(env.work, "timeout")
    g("worktree", "add", "-q", "-b", "fix/timeout", tree, "origin/main")
    open(os.path.join(tree, "src", "client.ts"), "w").write("export const tries = 1\nexport const timeout = 5000\n")
    g("add", ".", cwd=tree); g("commit", "-qm", "Give up after five seconds", cwd=tree); g("push", "-q", "-u", "origin", "fix/timeout", cwd=tree)
    S = json.load(open(state))
    ago = lambda h: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - h * 3600))
    who = lambda n: {"login": n}
    run = lambda name, end, h=2: {"name": name, "workflowName": "CI", "status": "COMPLETED" if end else "IN_PROGRESS", "conclusion": end, "startedAt": ago(h), "detailsUrl": "https://github.com/acme/harbor/actions/runs/1"}
    say = lambda i, n, text, h: {"id": i, "body": text, "createdAt": ago(h), "author": who(n), "viewerDidAuthor": n == S["viewer"], "replyTo": None}
    review = {"author": who("ana"), "state": "CHANGES_REQUESTED", "body": "The timeout is right, the default isn't. See the comment on `client.ts`.", "submittedAt": ago(3)}
    S["prs"].append({
        "number": 41, "url": "https://github.com/acme/harbor/pull/41", "title": "Give up after five seconds", "state": "OPEN", "isDraft": False, "author": who("mira"),
        "body": "A request to a dead host used to hang the page.\n\n- `timeout` is **5 s** for every call\n- a caller can still pass its own\n\nFixes #38.",
        "headRefName": "fix/timeout", "baseRefName": "main", "mergeable": "MERGEABLE", "mergeStateStatus": "UNSTABLE", "reviewDecision": "CHANGES_REQUESTED",
        "statusCheckRollup": [run("test", "SUCCESS"), run("lint", "FAILURE"), run("build (macos)", ""), run("build (linux)", "SUCCESS")],
        "latestReviews": [review], "reviews": [review], "additions": 1, "deletions": 0, "changedFiles": 1,
        "threads": [
            {"id": "PRRT_1", "path": "src/client.ts", "line": 2, "hunk": "@@ -1 +1,2 @@\n export const tries = 1\n+export const timeout = 5000",
             "comments": [say("c1", "ana", "Uploads take longer than this. Can `upload()` keep its own limit?", 3), say("c2", "dock", "It can. I'll add one.", 2)]},
            {"id": "PRRT_2", "path": "src/client.ts", "line": 1, "isResolved": True, "hunk": "@@ -1 +1,2 @@\n export const tries = 1", "comments": [say("c3", "ana", "Is one try enough?", 5)]}]})
    json.dump(S, open(state, "w"))
    return tree


def far_repo(env):
    """A repository behind a pretend ssh: ok.test serves it, no.test refuses the key, slow.test never ends."""
    subprocess.run(["git", "clone", "-q", "--bare", env.repo, os.path.join(env.root, "far.git")], check=True, env=env.env)
    core = subprocess.run(["git", "--exec-path"], check=True, capture_output=True, text=True).stdout.strip()
    q = os.path.join(env.home, ".local", "bin", "ssh")
    open(q, "w").write("""#!/bin/sh
echo "$@" >> '%s/ssh.log'
case "$*" in
  *ok.test*) exec '%s/git-upload-pack' '%s/far.git';;
  *slow.test*) echo "Receiving objects:  12%% (1/9)" >&2; sleep 600;;
  *) echo "git@no.test: Permission denied (publickey)." >&2; exit 255;;
esac
""" % (env.root, core, env.root))
    os.chmod(q, 0o755)


# The fake `claude` answers for it. Without a model a schedule takes the Mac's default, which can be a real agent installed here.
FAKE_MODEL = "claude:default"


def t_schedules(env):
    env.up()
    p = env.phone
    assert {"schedules", "newProject"} <= set(p("GET", "/api/health")["features"])
    assert p("GET", "/api/schedules")["schedules"] == []
    p("POST", "/api/folders/open", {"path": env.repo})
    new = {"id": "ph-1", "prompt": "Check the build", "model": FAKE_MODEL, "project": env.repo, "when": {"repeat": "daily", "minute": 540}}
    for _ in range(2):
        l = p("POST", "/api/schedules", new)["schedules"]
        assert len(l) == 1, l
    assert l[0]["name"] == "Check the build" and l[0]["rule"] == "Every day at 9:00" and l[0]["next"] and l[0]["project"] == "harbor", l
    p("POST", "/api/schedules", dict(new, id="ph-2", when={"repeat": "once", "day": "2020-01-01", "minute": 1}), want=400)
    # One tap, sent twice, and once more after an upgrade of the daemon: one run, one session.
    a = p("POST", "/api/schedules/ph-1/run", {"run": "tap-1"})["session"]
    assert p("POST", "/api/schedules/ph-1/run", {"run": "tap-1"})["session"] == a
    done = lambda: (lambda r: r if r and r["state"] == "done" else None)((p("GET", "/api/schedules")["schedules"][0]["runs"] or [None])[0])
    r = until(done, what="the run")
    assert r["session"] == a and "You said: Check the build" in p("GET", "/api/session/%s/screen" % a)["text"], r
    code, txt = env.cli(env.bins[1], "--daemon-upgrade")
    assert code == 0, txt
    until(env.alive_http, 10, "the gateway after the upgrade")
    assert p("POST", "/api/schedules/ph-1/run", {"run": "tap-1"})["session"] == a
    s = p("GET", "/api/schedules")["schedules"][0]
    assert len(s["runs"]) == 1 and s["runs"][0]["id"] == "tap-1", s["runs"]
    s = p("POST", "/api/schedules/ph-1/set", {"paused": True})["schedules"][0]
    assert s["paused"] and "next" not in s, s
    p("POST", "/api/schedules/ph-1/delete", {})
    assert p("POST", "/api/schedules/ph-1/delete", {})["schedules"] == []
    assert p.row(a), "the run's session stays"


def t_newproject(env):
    far_repo(env)
    env.up()
    p = env.phone
    job = lambda i: next(j for j in p("GET", "/api/projects/new")["jobs"] if j["id"] == i)
    end = lambda i: until(lambda: (lambda j: j if j["state"] != "running" else None)(job(i)), what=i)
    ask = lambda i, want=200, **kw: p("POST", "/api/projects/new", dict({"id": i, "kind": "clone", "parent": env.work}, **kw), want=want)
    ask("n-1", kind="empty", name="fresh")
    assert end("n-1")["state"] == "done" and os.path.isdir(os.path.join(env.work, "fresh", ".git")), job("n-1")
    ask("n-2", url="git@ok.test:me/site.git"); ask("n-2", url="git@ok.test:me/site.git")
    j = end("n-2")
    assert j["state"] == "done" and j["path"] == os.path.join(env.work, "site") and os.path.isfile(os.path.join(j["path"], "src", "client.ts")), j
    assert {q["root"] for q in p("GET", "/api/projects")["projects"]} >= {j["path"], os.path.join(env.work, "fresh")}
    s = env.spawn(kind="claude-code", cwd=j["path"], prompt="hello")
    assert s["cwd"] == j["path"], s
    assert "BatchMode=yes" in open(os.path.join(env.root, "ssh.log")).read()
    ask("n-3", 409, url="git@ok.test:me/site.git")
    for bad in ("ext::sh -c id", "file:///etc", "--upload-pack=id", "ssh://-oProxyCommand=id/x", "https://me:hunter2@ok.test/a/b"):
        e = ask("n-4", 400, url=bad)["error"]
        assert "hunter2" not in e, e
    ask("n-5", url="git@no.test:me/no.git")
    j = end("n-5")
    assert j["state"] == "failed" and j["error"] == "no.test didn't accept your Mac's SSH key." and not os.path.exists(j["path"]), j
    ask("n-6", url="git@slow.test:me/slow.git")
    until(lambda: job("n-6").get("percent") == 12, what="progress")
    p("POST", "/api/projects/new/n-6/cancel", {})
    j = end("n-6")
    assert j["state"] == "cancelled" and not os.path.exists(j["path"]), j
    # Cut off by an upgrade of the daemon: said, and cleared up.
    ask("n-7", url="git@slow.test:me/slow.git")
    until(lambda: job("n-7").get("percent") == 12, what="progress")
    code, txt = env.cli(env.bins[1], "--daemon-upgrade")
    assert code == 0, txt
    until(env.alive_http, 10, "the gateway after the upgrade")
    until(lambda: not os.path.exists(os.path.join(env.work, "slow")), what="the half clone going")
    until(lambda: not subprocess.run(["pgrep", "-f", os.path.join(env.work, "slow")], capture_output=True).stdout, what="git ending")
    log = open(os.path.join(env.root, "daemon.log"), errors="replace").read()
    assert "hunter2" not in log


# A tool that signs in through the browser: it opens the page with $BROWSER, then takes exactly one
# request on localhost, the way `gcloud auth login` does.
SIGNIN = r'''#!/usr/bin/env python3
import http.server, os, subprocess, sys, urllib.parse
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(self.path).query))
        self.send_response(200); self.send_header("Content-Type", "text/html"); self.end_headers()
        self.wfile.write(b"<title>Signed in</title>You can close this page.")
        ok = q.get("state") == "st4te"
        print("signed in with", q["code"]) if ok else print("failed", self.path)
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", int(os.environ.get("PORT", "0"))), H)
url = os.environ.get("SIGNIN_AT", "https://auth.example/authorize") + "?client_id=x&redirect_uri=" + urllib.parse.quote("http://localhost:%d/callback" % int(os.environ.get("SAY_PORT", s.server_port)), safe="") + "&state=st4te"
print("If the browser didn't open, visit:"); print(url, flush=True)
subprocess.run([os.environ["BROWSER"], "--no-fallback", url], check=True)  # never this computer's own browser
if "SAY_PORT" in os.environ: print("test: https://auth.example/?redirect_uri=http://localhost:%d" % s.server_port)  # so that Diri knows this port too
print("waiting", flush=True)
s.handle_request()
'''


def t_login(env):
    env.up()
    p = env.phone
    tool = os.path.join(env.home, ".local", "bin", "signin")
    open(tool, "w").write(SIGNIN)
    os.chmod(tool, 0o755)
    assert "login" in p("GET", "/api/health")["features"]
    sid = env.spawn(kind="shell")["id"]
    screen = lambda: p("GET", "/api/session/%s/screen" % sid)["text"]
    until(lambda: "$" in screen(), what="the prompt")
    n = [0]

    def type_(text):
        n[0] += 1
        p("POST", "/api/session/%s/input" % sid, {"data": b64(text), "id": "k%d" % n[0]})

    st = p.stream("/api/session/%s/stream?pages=1" % sid)
    until(lambda: st.of("snapshot"), what="snapshot")
    type_("signin\r")
    page = until(lambda: st.of("open"), what="the page on the phone")[0]
    assert page["url"].startswith("https://auth.example/authorize?") and page["id"] > 0, page
    port = int(urllib.parse.urlsplit(dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(page["url"]).query))["redirect_uri"]).port)
    until(lambda: "waiting" in screen(), what="the tool waiting")
    t0 = time.time()
    code, _, body = tunnel(env, sid, port, b"GET /callback?code=c0de&state=st4te HTTP/1.1\r\nHost: localhost\r\n\r\n", route="login")
    took = time.time() - t0
    assert code == 200 and b"Signed in" in body, (code, body)
    until(lambda: "signed in with c0de" in screen(), what="the tool signed in")
    assert len(st.of("open")) == 1
    # A port no process of the session waits on, the gateway's own, a bad token.
    for bad, tok, want in ((free_port(), None, 403), (env.port, None, 403), (port, "0" * 64, 401)):
        code, _, _ = tunnel(env, sid, bad, b"GET / HTTP/1.1\r\n\r\n", token=tok, route="login")
        assert code == want, (bad, code, want)
    st.close()
    # The app looks for dev servers as soon as the title changes. The tool takes one request, so that
    # look must not be it: here all Diri has to go on is the link on the screen, as with gcloud.
    type_("clear; BROWSER=true signin\r")
    until(lambda: "client_id" in screen(), what="the link")
    for _ in range(2): assert p("GET", "/api/session/%s/preview" % sid)["servers"] == [], "a sign-in offered as a page"
    link = re.sub(r"\s", "", screen())
    port = int(re.search(r"localhost%3A(\d+)%2F", link).group(1))
    code, _, body = tunnel(env, sid, port, b"GET /callback?code=c1de&state=st4te HTTP/1.1\r\nHost: localhost\r\n\r\n", route="login")
    assert code == 200 and b"Signed in" in body, (code, body)
    until(lambda: "signed in with c1de" in screen(), what="the tool signed in after a look at the servers")
    return "answer back in %d ms" % (took * 1000)


def sign_in(env, start, code):
    """What the app does: shows the terminal, has the login typed, carries the page's answer back."""
    p = env.phone
    sid = p("POST", "/api/accounts/signin", start)["id"]
    st = p.stream("/api/session/%s/stream?pages=1" % sid)
    until(lambda: st.of("snapshot"), what="the sign-in's terminal")
    p("POST", "/api/accounts/signin/run", {"session": sid})
    p("POST", "/api/accounts/signin/run", {"session": sid})  # a resend types nothing more
    page = until(lambda: st.of("open"), what="the sign-in page")[0]
    if code:
        port = int(re.search(r"localhost%3A(\d+)%2F", page["url"]).group(1))
        st_, _, body = tunnel(env, sid, port, ("GET /callback?code=%s&state=st4te HTTP/1.1\r\nHost: localhost\r\n\r\n" % code).encode(), route="login")
        assert st_ == 200 and b"Signed in" in body, (st_, body)
        until(lambda: st.of("exit"), what="the sign-in's terminal closing")
    assert len(st.of("open")) == 1
    st.close()
    after = p("POST", "/api/accounts/signin/end", {"session": sid})
    p("POST", "/api/session/%s/kill" % sid, {})
    until(lambda: p.row(sid) is None, what="the terminal gone")
    return after


def t_accounts(env):
    env.up()
    p = env.phone
    assert "accounts" in p("GET", "/api/health")["features"]
    a = p("GET", "/api/accounts")
    assert a["accounts"] == [] and a["rotate"] is False, a
    has = {x["id"]: x["installed"] for x in a["agents"]}  # Homebrew's folder is searched too: only `claude` is ours
    assert list(has) == ["claude", "codex", "gemini", "grok"] and has["claude"], a["agents"]
    last = lambda sid: p("GET", "/api/session/%s/messages" % sid)["messages"][-1]

    # Signed out: the chat says who to sign in to. Then it goes on.
    chat = env.spawn(kind="claude-code", prompt="NEEDLOGIN then hello")["id"]
    m = until(lambda: (lambda m: m if m["state"] == "failed" else None)(last(chat)), what="the turn failing")
    assert m["signIn"] == {"agent": "claude", "name": "Claude"}, m
    sign_in(env, {"agent": "claude"}, "me")
    p("POST", "/api/session/%s/try-again" % chat, {})
    m = until(lambda: (lambda m: m if m["state"] == "done" and m["role"] == "agent" else None)(last(chat)), what="the turn sent again")
    assert m["text"] == "You said: NEEDLOGIN then hello" and "signIn" not in m, m
    assert len([m for m in p("GET", "/api/session/%s/messages" % chat)["messages"] if m["role"] == "user"]) == 1
    p("POST", "/api/session/%s/try-again" % chat, {}, want=409)

    # Another account. One given up on leaves nothing behind.
    a = sign_in(env, {"agent": "claude", "add": True}, None)
    assert [(x["name"], x["active"], x["signedIn"], x["removable"]) for x in a["accounts"]] == [("me@example.test", True, True, False)], a
    a = sign_in(env, {"agent": "claude", "add": True, "cols": 60}, "work")
    own, work = a["accounts"]
    assert (work["name"], work["active"], work["signedIn"], work["removable"]) == ("work@example.test", False, True, True), a

    # Switching lets a running turn finish on its account; the next one is on the new one.
    slow = env.spawn(kind="claude-code", prompt="WHO SLOW")["id"]
    until(lambda: "word3" in last(slow)["text"], what="a turn running")
    a = p("POST", "/api/accounts/use", {"id": work["id"]})
    assert [x["id"] for x in a["accounts"] if x["active"]] == [work["id"]], a
    m = until(lambda: (lambda m: m if m["state"] == "done" else None)(last(slow)), 30, "the running turn")
    assert m["text"].startswith("store own. ") and "word399" in m["text"], m["text"][:80]
    p("POST", "/api/session/%s/send" % slow, {"text": "WHO now"})
    until(lambda: last(slow)["text"].startswith("store " + work["id"]), what="the next turn on the other account")

    assert p("POST", "/api/accounts/rotate", {"on": True})["rotate"] is True
    p("POST", "/api/accounts/rotate", {}, want=400)
    for bad in ("nope", "", "../../x"): p("POST", "/api/accounts/use", {"id": bad}, want=404)
    for agent, there in has.items():
        if not there: p("POST", "/api/accounts/signin", {"agent": agent}, want=409)
    p("POST", "/api/accounts/signin", {"agent": "--help"}, want=400)
    p("POST", "/api/accounts/signin", {}, want=400)
    p("POST", "/api/accounts/signin/run", {"session": slow}, want=409)
    p("POST", "/api/accounts/remove", {"id": own["id"]}, want=409)
    a = p("POST", "/api/accounts/remove", {"id": work["id"]})
    assert [(x["id"], x["active"]) for x in a["accounts"]] == [(own["id"], True)], a
    p("POST", "/api/accounts/remove", {"id": work["id"]}, want=404)
    # What the login files hold stays in them.
    seen = json.dumps([p("GET", "/api/accounts"), p.rows(), p("GET", "/api/session/%s/messages" % chat)])
    assert "tok-" not in seen and "st4te" not in seen
    for root, _, names in os.walk(os.path.join(env.home, ".diri-odin")):
        for n in names:
            if n != ".credentials.json" and os.path.isfile(os.path.join(root, n)):
                data = open(os.path.join(root, n), "rb").read()
                assert b"tok-" not in data and b"st4te" not in data, os.path.join(root, n)


def t_mentions(env):
    """"@": files, folders and agents, only from the session's own folder, and what tagging one sends."""
    w = lambda rel, text="x\n": (os.makedirs(os.path.dirname(os.path.join(env.repo, rel)), exist_ok=True), open(os.path.join(env.repo, rel), "w").write(text))
    w(".gitignore", "dist/\n")
    w("dist/client.js")
    w("src/net/retry.ts")
    open(os.path.join(env.work, "client-private.ts"), "w").write("x")
    os.symlink(env.work, os.path.join(env.repo, "up"))
    entry = lambda i, l: {"id": i, "label": l, "short": l, "listed": True, "supports": []}
    lists = {"claude": {"status": "ok", "models": [entry("claude-opus-5-5", "Opus 5.5"), entry("claude-sonnet-4-6", "Sonnet 4.6"), entry("claude-haiku-4-5", "Haiku 4.5")]},
             "codex": {"status": "unavailable", "models": [entry("gpt-6.2-sol", "GPT-6.2 Sol")]}}
    json.dump({"version": 2, "fetched_at": int(time.time()), "providers": lists}, open(os.path.join(env.home, ".diri-odin", "model-cache.json"), "w"))
    env.up()
    p = env.phone
    assert "mentions" in p("GET", "/api/health")["features"]

    def ask(path, q):
        url = "%s%sq=%s" % (path, "&" if "?" in path else "?", urllib.parse.quote(q))
        return until(lambda: (lambda r: None if r["indexing"] else r)(p("GET", url)), what="the list")["items"]
    paths = lambda items: [i["path"] for i in items if i["kind"] != "agent"]
    new = "/api/mentions?cwd=" + urllib.parse.quote(env.repo)
    assert ask(new, "client") == [{"kind": "file", "path": "src/client.ts"}], ask(new, "client")
    assert paths(ask(new, "")) == ["src/", ".gitignore", "up"], ask(new, "")
    p("GET", "/api/mentions?cwd=relative&q=a", want=400)

    sid = env.spawn(kind="claude-code", prompt="hello there")["id"]
    chat = "/api/session/%s/mentions" % sid
    assert paths(ask(chat, "retry")) == ["src/net/retry.ts"]
    first = ask(chat, "")
    assert [i["name"] for i in first if i["kind"] == "agent"][0] == "@Claude" and "src/" in paths(first), first
    assert len([i for i in first if i["kind"] == "agent"]) == 4, first
    assert ask(chat, "sonnet")[0] == {"kind": "agent", "name": "@Sonnet", "detail": "Sonnet 4.6", "provider": "claude"}, ask(chat, "sonnet")
    assert not [i for i in ask(chat, "sol") if i["kind"] == "agent"], ask(chat, "sol")  # Codex isn't on this Mac
    shell = env.spawn(kind="shell")["id"]
    assert [i["kind"] for i in ask("/api/session/%s/mentions" % shell, "client")] == ["file"]
    p("GET", "/api/session/nope/mentions?q=a", want=404)

    # A file is only its path. An agent gets the message in the chat, under the phone's own id.
    done = lambda sid: until(lambda: (lambda m: m if m and all(x["state"] == "done" for x in m) else None)(p("GET", "/api/session/%s/messages" % sid)["messages"]), what="replies")
    done(sid)
    p("POST", "/api/session/%s/send" % sid, {"text": "read @src/client.ts", "typed": "read @src/client.ts", "id": "msg-0001"})
    ms = done(sid)
    assert ms[-1]["text"] == "You said: read @src/client.ts" and len(ms) == 4, ms
    tag = {"text": "> @haiku\n\n@sonnet what is this", "typed": "@sonnet what is this", "id": "msg-0002"}
    p("POST", "/api/session/%s/send" % sid, tag)
    p("POST", "/api/session/%s/send" % sid, tag)
    ms = until(lambda: (lambda m: m if len(m) == 6 and m[-1]["state"] == "done" and m[-1]["text"] else None)(p("GET", "/api/session/%s/messages" % sid)["messages"]), what="the tagged reply")
    assert ms[4]["id"] == "msg-0002" and ms[4]["text"] == tag["text"] and "what is this" in ms[5]["text"], ms
    assert "Sonnet" in ms[5]["model"], ms[5]
    # Without the phone's word for it (an older app), a message is only a message.
    p("POST", "/api/session/%s/send" % sid, {"text": "@sonnet again", "id": "msg-0003"})
    ms = until(lambda: (lambda m: m if len(m) == 8 and m[-1]["state"] == "done" else None)(p("GET", "/api/session/%s/messages" % sid)["messages"]), what="the plain reply")
    assert ms[-1]["model"] == ms[1]["model"], ms


def t_comments(env):
    """Comments on diff lines go to a chat as any message, and into a terminal only as one paste."""
    env.up()
    p = env.phone
    assert "diffComments" in p("GET", "/api/health")["features"]
    block = "Review comments on the diff (Uncommitted, vs HEAD):\n\nsrc/client.ts:1\n> +export const tries = 3\nWhy three?\n"
    sid = env.spawn(kind="claude-code", prompt="hello there")["id"]
    until(lambda: p("GET", "/api/session/%s/messages" % sid)["messages"][-1]["state"] == "done", what="the first reply")
    p("POST", "/api/session/%s/send" % sid, {"text": block, "id": "msg-0001"})
    ms = until(lambda: (lambda m: m if len(m) == 4 and m[-1]["state"] == "done" else None)(p("GET", "/api/session/%s/messages" % sid)["messages"]), what="the reply")
    assert ms[2]["text"].strip() == block.strip() and ms[3]["text"] == "You said: Why three?", ms
    sh = env.spawn(kind="shell")["id"]
    text = lambda: p("GET", "/api/session/%s/screen" % sh)["text"]
    until(lambda: "$" in text(), what="the prompt")
    assert "pastes" not in text()
    p("POST", "/api/session/%s/send" % sh, {"text": block, "paste": True, "id": "msg-0002"}, want=409)
    time.sleep(0.2)
    assert "tries" not in text(), text()  # not a word of it reached the shell
    p("POST", "/api/session/%s/send" % sh, {"text": "printf '\\033[?2004h'; stty raw -echo; cat -v"})
    until(lambda: "stty" in text(), what="the reader")
    time.sleep(0.3)
    p("POST", "/api/session/%s/send" % sh, {"text": block, "paste": True, "id": "msg-0003"})
    until(lambda: "^[[200~Review comments" in text() and "Why three?" in text(), what="the paste")


TESTS = [t_auth, t_missing, t_terminal, t_chat, t_asks, t_places, t_note, t_newnote, t_icons, t_folders, t_staleicon, t_model, t_handoff, t_hostile, t_slow, t_settings, t_address, t_mac, t_d1, t_host, t_nohelper, t_idle, t_preview, t_ship, t_schedules, t_newproject, t_accounts, t_login, t_mentions, t_comments, t_side, t_branch]


def serve(env):
    tree, _, state, g = git_scene(env)
    fix = ship_scene(env, state, g)
    env.note()
    far_repo(env)
    env.up()
    p = env.phone
    p("POST", "/api/folders/open", {"path": env.repo})
    day = {"repeat": "weekdays", "minute": 540}
    p("POST", "/api/schedules", {"id": "s-ci", "name": "Morning CI check", "prompt": "Look at the failing checks on main and fix the flaky ones.", "model": FAKE_MODEL, "project": env.repo, "when": day})
    p("POST", "/api/schedules/s-ci/run", {"run": "r-1"})
    p("POST", "/api/schedules", {"id": "s-deps", "prompt": "Audit the dependencies for known advisories.", "model": FAKE_MODEL, "project": env.repo, "when": {"repeat": "chosen", "days": 2, "minute": 600}})
    p("POST", "/api/schedules/s-deps/set", {"paused": True})
    ids = {}
    ids["shell"] = env.spawn(kind="shell", title="Dev server")["id"]
    until(lambda: "$" in p("GET", "/api/session/%s/screen" % ids["shell"])["text"], what="the prompt")
    p("POST", "/api/session/%s/send" % ids["shell"], {"text": "seq 1 1500 | sed 's|^|request |'; for c in 31 32 33 34 35 36; do printf '\\033[%sm  color %s  \\033[0m\\n' $c $c; done", "submit": True})
    ids["chat"] = env.spawn(kind="claude-code", prompt="DEMO Move the retry logic into the client", title="Retry in the client")["id"]
    ids["approval"] = env.spawn(kind="claude-code", prompt="APPROVE the cleanup", permMode="ask", title="Clean the build")["id"]
    ids["ask"] = env.spawn(kind="claude-code", prompt="ASK about the button", title="Button color")["id"]
    ids["slow"] = env.spawn(kind="claude-code", prompt="hello", title="Long answer")["id"]
    ids["changes"] = env.spawn(kind="claude-code", prompt="DEMO Retry a dropped connection", title="Retry a dropped connection", cwd=tree)["id"]
    ids["pr"] = env.spawn(kind="claude-code", prompt="DEMO Give up after five seconds", title="Give up after five seconds", cwd=fix)["id"]
    p("GET", "/api/session/%s/git" % ids["pr"])
    ids["note"] = "note-1"
    json.dump({"url": "http://127.0.0.1:%d/?token=%s" % (env.port, env.token), "cwd": env.repo, "pid": env.proc.pid, "ids": ids}, open(os.path.join(env.root, "scene.json"), "w"))
    print("serving; scene in", os.path.join(env.root, "scene.json"), flush=True)
    signal.sigwait([signal.SIGTERM, signal.SIGINT])


def serve_login(env, auth_host):
    """For DiriPhoneUITests' TerminalSignInTests and AccountsTests. A simulator shares this computer's localhost, so a
    sign-in there could work without the phone's relay. Here the tool says it waits on SAY_PORT and
    really waits on another port; only the relay's tunnel is led from the one to the other."""
    say, real, auth_port, front = free_port(), free_port(), free_port(), free_port()

    class Site(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(self.path).query))
            back = q.get("redirect_uri", "") + "?code=c0de&state=" + q.get("state", "")
            page = '<!doctype html><meta name=viewport content="width=device-width"><title>Example ID</title><body style="font:17px -apple-system;padding:24px"><h2>Allow signin?</h2><a href="%s">Allow</a>' % html.escape(back)
            self.send_response(200); self.send_header("Content-Type", "text/html"); self.end_headers()
            self.wfile.write(page.encode())

        def log_message(self, *a): pass

    site = http.server.ThreadingHTTPServer((auth_host, auth_port), Site)
    threading.Thread(target=site.serve_forever, daemon=True).start()

    def copy(a, b):
        try:
            while True:
                d = a.recv(65536)
                if not d: break
                b.sendall(d)
            b.shutdown(socket.SHUT_WR)
        except OSError:
            pass

    def carry(c):
        d = c.recv(65536).replace(b"/login/%d " % say, b"/login/%d " % real, 1)
        u = socket.create_connection(("127.0.0.1", env.port))
        u.sendall(d)
        threading.Thread(target=copy, args=(c, u), daemon=True).start()
        copy(u, c)

    def gate():
        l = socket.create_server(("127.0.0.1", front), backlog=64)
        while True:
            threading.Thread(target=carry, args=(l.accept()[0],), daemon=True).start()

    threading.Thread(target=gate, daemon=True).start()
    env.env.update(PORT=str(real), SAY_PORT=str(say), SIGNIN_AT="http://%s:%d/authorize" % (auth_host, auth_port))
    env.up()
    tool = os.path.join(env.home, ".local", "bin", "signin")
    open(tool, "w").write(SIGNIN)
    os.chmod(tool, 0o755)
    sid = env.spawn(kind="shell", title="Sign in")["id"]
    chat = env.spawn(kind="claude-code", prompt="NEEDLOGIN then hello", title="Signed out")["id"]
    print(json.dumps({"url": "http://127.0.0.1:%d/?token=%s" % (front, env.token), "session": sid, "chat": chat}), flush=True)
    signal.sigwait([signal.SIGTERM, signal.SIGINT])


def main():
    a = sys.argv[1:]
    opt = lambda n, d=None: a[a.index(n) + 1] if n in a else d
    bins = a[:2]
    root = os.path.realpath(opt("--root", "/tmp/dph-%d" % os.getpid()))
    if "--serve" in a:
        env = Scene(root, "serve", bins, int(opt("--port", "0")))
        try: serve(env)
        finally: env.stop()
        return 0
    if "--serve-login" in a:
        env = Scene(root, "login", bins)
        try: serve_login(env, opt("--serve-login"))
        finally: env.stop()
        return 0
    bad = 0
    for t in TESTS:
        if opt("--only") and opt("--only") != t.__name__[2:]:
            continue
        env = Scene(root, t.__name__[2:], bins)
        t0 = time.time()
        try:
            note = t(env) or ""
            assert env.proc.poll() is None, "the daemon died"
            print("ok    %-9s %.1fs  %s" % (t.__name__[2:], time.time() - t0, note), flush=True)
        except Exception as e:
            bad += 1
            import traceback
            print("FAIL  %s: %s %s" % (t.__name__[2:], type(e).__name__, str(e)[:1500]), flush=True)
            traceback.print_exc(limit=-2)
        finally:
            env.stop()
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
