#!/usr/bin/env python3
"""End-to-end checks that a terminal is a full session for Diri's MCP tools.

A fake `claude` (a small TUI with a prompt box, and the stream-json chat mode) records its argv and
environment and starts the real `--mcp` server from the --mcp-config it was given. Scratch daemon,
HOME and sockets only, like dterm_e2e.py.

usage: term_family_e2e.py BIN_A BIN_B [--only NAME] [--root DIR]
BIN_A and BIN_B must be two builds with different `--handoff-caps` ids (DIRI_BUILD_TAG).
"""

import json
import os
import re
import signal
import subprocess
import sys
import time
import traceback

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dterm_e2e
from dterm_e2e import Term
from daemon_handoff_e2e import Client

FAKE = r'''#!/usr/bin/env python3
import json, os, re, select, subprocess, sys, termios, time, tty
D = os.environ["FAKE_DIR"]
args = sys.argv[1:]
ENV = {k: v for k, v in os.environ.items() if k.startswith("DIRI")}
chat = "--input-format" in args
def record(kind):
    p = os.path.join(D, "%s-%d.json" % (kind, time.time_ns()))
    json.dump({"argv": args, "env": ENV, "cwd": os.getcwd(), "pid": os.getpid()}, open(p + ".tmp", "w"))
    os.rename(p + ".tmp", p)
def flag(n): return args[args.index(n) + 1] if n in args else ""
def mcp(tool, a):
    cfg = None
    for i, x in enumerate(args):
        if x == "--mcp-config":
            c = json.load(open(args[i + 1])) if os.path.exists(args[i + 1]) else json.loads(args[i + 1])
            cfg = cfg or c["mcpServers"].get("diri")  # not the other servers Diri passes
    if not cfg: return {"error": "no diri mcp"}
    if cfg.get("url"):  # chats: the daemon's own endpoint
        import urllib.request
        body = json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": tool, "arguments": a}}).encode()
        req = urllib.request.Request(cfg["url"], body, {"Content-Type": "application/json", "Accept": "application/json, text/event-stream", **cfg.get("headers", {})})
        return json.load(urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req, timeout=60))
    p = subprocess.Popen([cfg["command"], *cfg["args"]], env=dict(os.environ, **cfg.get("env", {})),
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    def rpc(i, m, pr):
        p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": m, "params": pr}) + "\n"); p.stdin.flush()
        while True:
            l = p.stdout.readline()
            if not l: return {"error": "mcp died"}
            o = json.loads(l)
            if o.get("id") == i: return o
    rpc(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "fake", "version": "1"}})
    r = rpc(2, "tools/call", {"name": tool, "arguments": a})
    p.stdin.close(); p.wait(5)
    return r
def run_mcp(tag, tool, a):
    r = mcp(tool, a)
    p = os.path.join(D, "reply-" + tag + ".json")
    json.dump(r, open(p + ".tmp", "w")); os.rename(p + ".tmp", p)

if chat:
    record("chat")
    first = json.loads(sys.stdin.readline())
    while first.get("type") == "control_request": first = json.loads(sys.stdin.readline())  # Diri's own can come first
    text = json.dumps(first)
    def out(o): sys.stdout.write(json.dumps(o, separators=(",", ":")) + "\n"); sys.stdout.flush()
    out({"type": "system", "subtype": "init", "session_id": "sess-" + str(os.getpid())})
    m = re.search(r"REPORT-(\w+)", text)
    if m: run_mcp("report-" + m.group(1), "diri_report_to_parent", {"summary": "report " + m.group(1), "status": "done"})
    m = re.search(r"SUBMIT-(\w+)", text)
    if m:
        run_mcp("bad-" + m.group(1), "diri_submit_result", {"result": {"word": 3}})
        run_mcp("good-" + m.group(1), "diri_submit_result", {"result": {"word": m.group(1)}})
    m = re.search(r"LIMIT-(\w+)", text)
    paused = os.path.join(D, "paused")
    if m:
        open(paused, "w").write(m.group(1))
        out({"type": "rate_limit_event", "rate_limit_info": {"status": "rejected", "resetsAt": int(time.time()) - 58}})
        out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "half of " + m.group(1)}}})
        out({"type": "result", "subtype": "success", "is_error": True, "result": "Claude AI usage limit reached", "session_id": "sess-x"})
        sys.exit(1)
    m = re.search(r"HOLD-(\w+)", text)
    while m and not os.path.exists(os.path.join(D, "go-" + m.group(1))): time.sleep(0.05)
    m = re.search(r"SAY-(\w+)", text)
    word = m.group(1) if m else "ok"
    if not m and os.path.exists(paused): word = "resumed " + open(paused).read(); os.remove(paused)
    out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "chat says " + word}}})
    out({"type": "result", "subtype": "success", "is_error": False, "result": "", "session_id": "sess-x"})
    sys.exit(0)
if not sys.stdin.isatty():
    print("Fake title"); sys.exit(0)
record("tui")
if os.path.exists(os.path.join(D, "old-cli")) and "--mcp-config" in args:
    print("error: unknown option '--mcp-config'"); sys.exit(1)
sid = flag("--session-id") or flag("--resume")
p = os.path.join(os.environ["HOME"], ".claude", "projects", "-w"); os.makedirs(p, exist_ok=True)
open(os.path.join(p, sid + ".jsonl"), "a").write('{"type":"user"}\n')
tty.setraw(0)
w = lambda s: (sys.stdout.write(s), sys.stdout.flush())
w("\x1b[?2004h\x1b[?1049l")
box, log, mode, until = "", [], "idle", 0
yes, drop = False, True
if os.path.exists(os.path.join(D, "untrusted")):
    # Claude 2.1.345's folder question: "No, exit" first and focused, no numbers; a key that arrives as it appears is lost.
    w("\x1b[c"); time.sleep(0.2)  # its terminal answers this one: not a person typing
    while True:
        w("\x1b[2J\x1b[H" + "─" * 40 + "\r\n Accessing workspace:\r\n\r\n " + os.getcwd() + "\r\n\r\n Security guide\r\n\r\n"
          + (" " if yes else "❯") + " No, exit\r\n" + ("❯" if yes else " ") + " Yes, I trust this folder\r\n\r\n enter to confirm · esc to cancel\r\n")
        k = os.read(0, 64)
        if drop: drop = False; continue
        if k == b"\x1b[B": yes = True
        elif k == b"\x1b[A": yes = False
        elif k == b"\r":
            if not yes: w("\x1b[2J\x1b[H"); sys.exit(1)
            break
        else: open(os.path.join(D, "trust-junk"), "a").write(repr(k) + "\n")
def draw():
    w("\x1b[2J\x1b[H")
    for l in log[-14:]: w(l + "\r\n")
    if mode == "ask":
        w("Do you want to proceed?\r\n❯ 1. Yes\r\n  2. No\r\nEsc to cancel\r\n"); w("\x1b]0;✳ fake\x07"); return
    if mode == "work": w("✻ Thinking… (3s · esc to interrupt)\r\n")
    lines = box.split("\n")
    w("─" * 40 + "\r\n❯\u00a0" + (lines[0] if box else "" if os.path.exists(os.path.join(D, "untrusted")) else "\x1b[2mTry \"fix it\"\x1b[0m") + "\r\n" + "".join("  " + x + "\r\n" for x in lines[1:]) + "─" * 40 + "\r\n")
log.append("FAKE TUI READY " + sid); draw()
def submit(t):
    global mode, until
    with open(os.path.join(D, "got-" + ENV.get("DIRI_SESSION_ID", "none")), "a") as f: f.write(json.dumps(t) + "\n")
    log.extend(("> " + t).split("\n"))
    m = re.match(r"MCP (\S+) (\S+) (.*)", t, re.S)
    if m: run_mcp(m.group(1), m.group(2), json.loads(m.group(3)))
    elif t.startswith("ASK"): mode = "ask"
    elif t.startswith("WORK"): mode, until = "work", time.time() + float(t.split()[1])
    elif t == "QUIT": w("\x1b[?2004l\r\n"); sys.exit(0)
    else: mode, until = "work", time.time() + 0.3
buf = ""
while True:
    r, _, _ = select.select([0], [], [], 0.05)
    if mode == "work" and time.time() > until: mode = "idle"; log.append("● finished"); draw()
    if not r: continue
    chunk = os.read(0, 65536)
    if not chunk: break
    buf += chunk.decode("utf-8", "replace")
    while buf:
        if buf.startswith("\x1b[200~"):
            if "\x1b[201~" not in buf: break
            e = buf.index("\x1b[201~"); box += buf[6:e].replace("\r", "\n"); buf = buf[e + 6:]
            pasted_at = time.time(); continue
        c, buf = buf[0], buf[1:]
        if mode == "ask":
            with open(os.path.join(D, "ask-keys"), "a") as f: f.write(json.dumps(c) + "\n")
            if c == "1": mode = "idle"
            continue
        if c == "\r":
            if box: t, box = box, ""; submit(t)
        elif c == "\x7f": box = box[:-1]
        elif c == "\x15": box = ""
        elif c >= " ": box += c
    draw()
'''


class Env(dterm_e2e.Env):
    def __init__(self, root, name, bins):
        super().__init__(root, name, bins)
        p = os.path.join(self.home, ".local", "bin", "claude")
        open(p, "w").write(FAKE)
        for k in list(self.env):
            if k.startswith(("DIRI_SESSION", "DIRIJOR_", "DIRI_SOCKET", "CLAUDE")):
                self.env.pop(k)
        self.env["PATH"] = os.path.dirname(p) + ":/usr/bin:/bin:/usr/sbin:/sbin"  # never the real claude
        json.dump({"version": 1, "groups": [{"name": "w", "path": self.work}], "threads": []}, open(self.state, "w"))
        self.client = None

    def app(self):
        self.client = Client(self.sock)
        return self.client

    def runs(self, kind):
        fs = sorted(f for f in os.listdir(self.fake) if f.startswith(kind + "-") and f.endswith(".json"))
        return [json.load(open(os.path.join(self.fake, f))) for f in fs]

    def wait(self, fn, what, timeout=20):
        end = time.time() + timeout
        while time.time() < end:
            if self.client:
                self.client.pump(0.02)
            r = fn()
            if r:
                return r
            time.sleep(0.03)
        raise AssertionError("timed out waiting for " + what)

    def got(self, tid):
        p = os.path.join(self.fake, "got-" + tid)
        return [json.loads(l) for l in open(p)] if os.path.exists(p) else []

    def mcp(self, term, tool, args, expect_error=False):
        """The agent in `term` calls a Diri tool."""
        self.n = getattr(self, "n", 0) + 1
        tag = "c%d" % self.n
        settle(self, term.tid)
        term.type("\x1b[200~MCP %s %s %s\x1b[201~" % (tag, tool, json.dumps(args)))
        time.sleep(0.15)
        term.type("\r")
        p = os.path.join(self.fake, "reply-%s.json" % tag)
        self.wait(lambda: term.pump(0) or os.path.exists(p), "%s reply" % tool, 40)
        return unwrap(json.load(open(p)), tool, expect_error)

    def outside(self, tool, args, session="", expect_error=False):
        """An MCP server started by hand, with or without a known caller."""
        env = {k: v for k, v in self.env.items() if not k.startswith("DIRI")}
        env["DIRI_SOCKET"] = self.sock
        if session:
            env["DIRI_SESSION_ID"] = session
        msgs = [{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05", "capabilities": {}}},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": tool, "arguments": args}}]
        r = subprocess.run([self.bins[0], "--mcp", "--sock", self.sock], input="".join(json.dumps(m) + "\n" for m in msgs),
                           env=env, capture_output=True, text=True, timeout=60)
        rs = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
        return unwrap([x for x in rs if x.get("id") == 2][0], tool, expect_error)

    def term(self, tid):
        return self.terms()[tid]

    def event_rows(self):
        ev = [e for e in self.client.events if e.get("ev") == "terms"]
        return {t["id"]: t for t in ev[-1]["terms"]} if ev else {}


def unwrap(r, tool, expect_error):
    assert "result" in r, "%s: %r" % (tool, r)
    text = r["result"]["content"][0]["text"]
    assert bool(r["result"].get("isError")) == expect_error, "%s: %s" % (tool, text)
    try:
        return json.loads(text)
    except ValueError:
        return text


def open_term(env, tid, agent="Claude", resume="", wait=True, meta=None):
    t = Term(env, tid, agent=agent, cwd=env.work, resume=resume, meta=meta)
    t.tid = tid
    if wait:
        wait_screen(env, tid, "FAKE TUI READY")
    return t


def wait_screen(env, tid, needle):
    env.wait(lambda: needle in env.text(tid), "%r in %s" % (needle, tid))


def settle(env, tid):
    env.wait(lambda: env.term(tid)["status"] in ("idle", "done") and not env.term(tid)["busy"], "%s idle" % tid)


A, B = "dt00000000000000aa", "dt00000000000000bb"


def family(env, a, label):
    """`a` opens a chat and a terminal, and messages travel both ways. Returns (chat, terminal)."""
    me = env.mcp(a, "diri_whoami", {})["session"]
    assert me["session_id"] == a.tid and me["kind"] == "terminal", me
    chat = env.mcp(a, "diri_open_session", {"prompt": "SAY-%s please" % label, "title": "helper " + label})
    cid = chat["session_id"]
    th = env.wait(lambda: env.client.thread(cid), "chat %s in the state" % cid)
    assert th["parent_id"] == a.tid, th
    # The chat's reply is typed into the terminal.
    env.wait(lambda: any("chat says " + label in m and cid in m for m in env.got(a.tid)), "the chat's reply in the terminal")
    term = env.mcp(a, "diri_open_session", {"kind": "claude", "prompt": "hello from %s" % label})
    tid = term["session_id"]
    assert env.term(tid)["parent"] == a.tid and env.term(tid)["running"], env.term(tid)
    env.wait(lambda: any("hello from %s" % label in m and a.tid in m for m in env.got(tid)), "first prompt in the new terminal")
    env.wait(lambda: env.event_rows().get(tid, {}).get("parent") == a.tid, "the app told about the new row")
    kids = env.mcp(a, "diri_list_children", {})
    ids = {c["session_id"] for c in (kids["children"] if isinstance(kids, dict) else kids)}
    assert {cid, tid} <= ids, kids
    # Child to parent, parent to child, and a report from each kind of child.
    r = env.outside("diri_send_message", {"session_id": a.tid, "prompt": "line one\nline two " + label}, session=tid)
    assert r["ok"], r
    env.wait(lambda: any(m.endswith("line one\nline two " + label) and tid in m for m in env.got(a.tid)), "child's message, whole, once")
    assert sum(("line two " + label) in m for m in env.got(a.tid)) == 1
    env.mcp(a, "diri_send_message", {"session_id": tid, "prompt": "down " + label})
    env.wait(lambda: any("down " + label in m for m in env.got(tid)), "parent's message")
    env.outside("diri_report_to_parent", {"summary": "all good " + label, "status": "done", "details": "two files"}, session=tid)
    env.wait(lambda: any("all good " + label in m and "two files" in m for m in env.got(a.tid)), "terminal child's report")
    env.mcp(a, "diri_send_message", {"session_id": cid, "prompt": "REPORT-%s" % label})
    env.wait(lambda: any("report " + label in m and cid in m for m in env.got(a.tid)), "chat child's report")
    w = env.mcp(a, "diri_wait_for_session", {"session_id": tid, "timeout_s": 20})
    assert w["settled"] and "down " + label in w["screen"], w
    rd = env.mcp(a, "diri_read_session", {"session_id": tid})
    assert "hello from " + label in rd["screen"] or "down " + label in rd["screen"], rd
    return cid, tid


def run_family(env):
    """Nested sessions and messages, then the same after a relaunch, an upgrade and a resume."""
    a_bin, b_bin = env.bins
    env.start(a_bin)
    env.app()
    a = open_term(env, A)
    run = env.runs("tui")[0]
    assert run["env"]["DIRI_SESSION_ID"] == A and run["env"]["DIRI_SOCKET"] == env.sock, run["env"]
    assert run["argv"][0] == "--session-id" and "--mcp-config" in run["argv"], run["argv"]
    cid, tid = family(env, a, "one")
    # Relaunch: the app goes away and comes back.
    a.close()
    env.client.close()
    time.sleep(0.3)
    env.app()
    a = open_term(env, A, wait=False)
    env.wait(lambda: env.event_rows().get(tid, {}).get("parent") == A, "nesting after relaunch")
    family(env, a, "two")
    # Upgrade: same processes, same nesting.
    pid, before = env.term(A)["pid"], env.term(A)
    rc, out = env.cli(b_bin, "--daemon-upgrade")
    assert rc == 0, out
    time.sleep(0.3)
    env.app()
    a = open_term(env, A, wait=False)
    now = env.terms()
    assert now[A]["pid"] == pid and now[tid]["parent"] == A, now
    assert now[A]["active_at"] >= before["active_at"], "activity survives the upgrade"
    family(env, a, "three")
    # The daemon stops and starts: terminals resume, with the tools.
    resume = env.term(A)["resume"]
    a.close()
    env.client.close()
    env.cli(b_bin, "--daemon-stop", "--force")
    env.proc.wait(10)
    n = len(env.runs("tui"))
    env.start(b_bin)
    env.app()
    assert env.term(tid)["parent"] == A, "nesting after a restart"
    a = open_term(env, A, resume=resume)
    env.wait(lambda: len(env.runs("tui")) > n, "resume")
    run = env.runs("tui")[-1]
    assert run["argv"][:2] == ["--resume", resume] and "--mcp-config" in run["argv"], run["argv"]
    assert run["env"]["DIRI_SESSION_ID"] == A
    family(env, a, "four")
    assert not os.path.exists(os.path.join(env.home, ".claude.json")) and not os.path.exists(os.path.join(env.home, ".claude", "settings.json"))


def run_hold(env):
    """Nothing is typed over a question, a draft, or into a shell; it goes in afterwards."""
    env.start(env.bins[0])
    env.app()
    a = open_term(env, A)
    send = lambda text, **k: env.outside("diri_send_message", {"session_id": A, "prompt": text}, **k)
    a.type("ASK\r")
    env.wait(lambda: env.term(A)["status"] == "needs_input", "the question")
    r = send("held one")
    assert r["delivery"] == "queued" and "question" in r["waiting_for"], r
    w = env.outside("diri_wait_for_session", {"session_id": A, "timeout_s": 20})
    assert not w["settled"] and w["status"] == "needs_input", w
    time.sleep(2.5)
    assert not os.path.exists(os.path.join(env.fake, "ask-keys")), "keys reached the question"
    a.type("1")
    env.wait(lambda: any("held one" in m for m in env.got(A)), "delivery after the answer")
    settle(env, A)
    a.type("my draft")
    time.sleep(0.5)
    r = send("held two")
    assert r["delivery"] == "queued", r
    time.sleep(4)
    assert not any("held two" in m for m in env.got(A)), "typed over a draft"
    a.type("\r")
    env.wait(lambda: any("held two" in m for m in env.got(A)), "delivery after the draft was sent")
    assert "my draft" in env.got(A), env.got(A)
    # A queued message survives a daemon restart.
    settle(env, A)
    a.type("ASK\r")
    env.wait(lambda: env.term(A)["status"] == "needs_input", "the second question")
    assert send("held three")["delivery"] == "queued"
    time.sleep(0.3)
    resume = env.term(A)["resume"]
    a.close()
    env.client.close()
    env.cli(env.bins[0], "--daemon-stop", "--force")
    env.proc.wait(10)
    env.start(env.bins[0])
    env.app()
    a = open_term(env, A, resume=resume)
    env.wait(lambda: any("held three" in m for m in env.got(A)), "queued message after a restart")
    sh = open_term(env, B, agent="Shell", wait=False)
    sh.type("echo rea''dy\n")
    sh.wait_data("ready")
    r = env.outside("diri_send_message", {"session_id": B, "prompt": "rm -rf nothing"}, expect_error=True)
    assert "no agent" in r, r
    assert "rm -rf" not in env.text(B)


def run_parents(env):
    """diri_set_parent, its refusals, callers without an id, and closing a parent."""
    env.start(env.bins[0])
    c = env.app()
    a, b = open_term(env, A), open_term(env, B)
    r = env.outside("diri_set_parent", {"session_id": B, "parent_session_id": A})
    assert r["ok"] and env.term(B)["parent"] == A, r
    for args in ({"session_id": A, "parent_session_id": A}, {"session_id": A, "parent_session_id": B},
                 {"session_id": "dtffffffffffffffff", "parent_session_id": A}, {"session_id": A, "parent_session_id": "nope"}):
        env.outside("diri_set_parent", args, expect_error=True)
    assert env.term(A)["parent"] == "" and env.term(B)["parent"] == A
    lone = env.outside("diri_open_session", {"prompt": "SAY-lone", "cwd": env.work})["session_id"]
    env.wait(lambda: c.thread(lone), "chat")
    assert not c.thread(lone).get("parent_id"), "no known caller: top level"
    who = env.outside("diri_whoami", {})
    assert who["hosted"] is False, who
    # A chat moves under a terminal, a terminal under a chat, and a cycle across both is refused.
    env.outside("diri_set_parent", {"session_id": lone, "parent_session_id": B})
    env.wait(lambda: c.thread(lone).get("parent_id") == B, "chat nested under a terminal")
    env.outside("diri_set_parent", {"session_id": A, "parent_session_id": lone}, expect_error=True)
    explicit = env.mcp(a, "diri_open_session", {"kind": "terminal", "parent_session_id": B})["session_id"]
    assert env.term(explicit)["parent"] == B, "an explicit parent wins"
    assert env.mcp(b, "diri_set_parent", {"parent_session_id": ""})["ok"] and env.term(B)["parent"] == ""
    env.outside("diri_set_parent", {"session_id": B, "parent_session_id": A})
    # Closing the parent keeps its children running.
    pid = env.term(explicit)["pid"]
    env.outside("diri_close_session", {"session_id": B})
    env.wait(lambda: B not in env.terms(), "closed")
    ev = env.wait(lambda: [e for e in c.events if e.get("ev") == "terms" and B in e["closed"]], "app told")
    assert ev and env.term(explicit)["running"] and env.term(explicit)["pid"] == pid and c.thread(lone)


def run_fallback(env):
    """A claude that doesn't know --mcp-config still resumes, without it."""
    env.start(env.bins[0])
    open(os.path.join(env.fake, "old-cli"), "w").close()
    projects = os.path.join(env.home, ".claude", "projects", "-w")
    os.makedirs(projects)
    open(os.path.join(projects, "11111111-2222-4333-8444-555555555555.jsonl"), "w").write('{"type":"user"}\n')
    open_term(env, A, resume="11111111-2222-4333-8444-555555555555")
    runs = env.runs("tui")
    assert len(runs) == 2, [r["argv"] for r in runs]
    assert "--mcp-config" in runs[0]["argv"] and runs[1]["argv"] == ["--resume", "11111111-2222-4333-8444-555555555555"], runs
    assert runs[1]["env"]["DIRI_SESSION_ID"] == A


def run_activity(env):
    """Age follows messages and finished turns, not output; a working resumed Claude says so."""
    env.start(env.bins[0])
    env.app()
    a = open_term(env, A)
    t0 = env.term(A)["active_at"]
    time.sleep(1.2)
    a.type("WORK 3\r")
    env.wait(lambda: env.term(A)["status"] == "working", "working")
    t1 = env.term(A)["active_at"]
    assert t1 > t0, (t0, t1)
    env.wait(lambda: env.term(A)["status"] == "done", "done")
    t2 = env.term(A)["active_at"]
    assert t2 >= t1 + 2, (t1, t2)
    time.sleep(2.5)
    idx = json.load(open(os.path.join(os.path.dirname(env.state), "terms", "index.json"))) if os.path.exists(os.path.join(os.path.dirname(env.state), "terms", "index.json")) else None
    if idx:
        assert [t for t in idx["terms"] if t["id"] == A][0]["active_at"] == t2


def run_origin(env):
    """A chat's reply is typed into the terminal above it only when that terminal started the turn."""
    models = [{"id": "claude-opus-5-5", "label": "Claude Opus 5.5", "short": "Opus", "listed": True}, {"id": "claude-haiku-4-5", "label": "Claude Haiku 4.5", "short": "Haiku", "listed": True}]
    os.makedirs(os.path.join(env.home, ".diri-odin"), exist_ok=True)
    json.dump({"version": 2, "fetched_at": int(time.time()), "providers": {"claude": {"status": "ok", "models": models}}}, open(os.path.join(env.home, ".diri-odin", "model-cache.json"), "w"))
    env.start(env.bins[0])
    env.app()
    a = open_term(env, A)
    person = lambda cid, text, mode="auto": env.client.send({"op": "send", "thread_id": cid, "group_idx": 0, "model_id": env.client.thread(cid)["model_id"], "prompt": text, "cwd": "", "mode": mode})
    go = lambda w: open(os.path.join(env.fake, "go-" + w), "w").close()
    said = lambda cid, w: any("chat says " + w in m["text"] for m in env.client.thread(cid)["messages"])
    typed = lambda w: sum("chat says " + w in m for m in env.got(A))
    running = lambda cid: env.client.thread(cid)["running"]
    queued = lambda cid, n: len(env.client.thread(cid).get("queued") or []) == n

    def kept(cid, w):
        env.wait(lambda: said(cid, w) and not running(cid), "the reply " + w)
        time.sleep(2)
        settle(env, A)
        assert typed(w) == 0, "%s was typed into the terminal" % w

    def delivered(w):
        env.wait(lambda: typed(w) == 1, w + " in the terminal")

    # Started by the terminal: the opening prompt, a message, a tag.
    cid = env.mcp(a, "diri_open_session", {"prompt": "SAY-open"})["session_id"]
    delivered("open")
    env.mcp(a, "diri_send_message", {"session_id": cid, "prompt": "SAY-sent"})
    delivered("sent")
    env.mcp(a, "diri_tag_agent", {"agent": "@Opus", "prompt": "SAY-tag"})
    delivered("tag")
    # The person's own conversation with it, and one opened for this terminal by someone else.
    person(cid, "SAY-mine")
    kept(cid, "mine")
    other = env.outside("diri_open_session", {"prompt": "SAY-other", "parent_session_id": A})["session_id"]
    env.wait(lambda: env.client.thread(other), "the other chat")
    kept(other, "other")
    # A report always arrives, whoever started the turn.
    person(cid, "REPORT-any SAY-anyway")
    env.wait(lambda: any("report any" in m for m in env.got(A)), "the report")
    kept(cid, "anyway")
    # The person's message queued behind the terminal's, and the other way round.
    env.mcp(a, "diri_send_message", {"session_id": cid, "prompt": "HOLD-q1 SAY-q1"})
    env.wait(lambda: running(cid), "q1 running")
    person(cid, "HOLD-q2 SAY-q2", "queue")
    env.wait(lambda: queued(cid, 1), "q2 queued")
    env.mcp(a, "diri_send_message", {"session_id": cid, "prompt": "SAY-q3", "mode": "queue"})
    env.wait(lambda: queued(cid, 2), "q3 queued")
    go("q1")
    delivered("q1")
    # Who queued what outlives the daemon's upgrade and its restart.
    env.wait(lambda: queued(cid, 1) and running(cid), "q2 running")
    rc, out = env.cli(env.bins[1], "--daemon-upgrade")
    assert rc == 0, out
    env.app()
    a = open_term(env, A, wait=False)
    env.wait(lambda: env.client.thread(cid), "the state after the upgrade")
    go("q2")
    delivered("q3")
    assert said(cid, "q2") and typed("q2") == 0, "the person's queued message was typed into the terminal"
    env.mcp(a, "diri_send_message", {"session_id": cid, "prompt": "HOLD-up SAY-up"})
    env.wait(lambda: running(cid), "up running")
    rc, out = env.cli(env.bins[0], "--daemon-upgrade")
    assert rc == 0, out
    env.app()
    a = open_term(env, A, wait=False)
    go("up")
    delivered("up")
    # Steering goes on with the running turn: the terminal's stays the terminal's.
    env.wait(lambda: env.client.thread(cid) and not running(cid), "idle")
    env.mcp(a, "diri_send_message", {"session_id": cid, "prompt": "HOLD-s1 SAY-s1"})
    env.wait(lambda: running(cid), "s1 running")
    person(cid, "SAY-s2", "steer")
    delivered("s2")
    env.wait(lambda: not running(cid), "idle")
    person(cid, "HOLD-s3 SAY-s3")
    env.wait(lambda: running(cid), "s3 running")
    person(cid, "SAY-s4", "steer")
    kept(cid, "s4")
    # A tag while the same chat works for the person waits its turn.
    tid = [t for t in env.client.state["threads"] if t.get("parent_id") == A and any("SAY-tag" in m["text"] for m in t["messages"])][0]["id"]
    person(tid, "HOLD-t1 SAY-t1")
    env.wait(lambda: running(tid), "t1 running")
    env.mcp(a, "diri_tag_agent", {"agent": "@Opus", "prompt": "SAY-t2"})
    env.wait(lambda: queued(tid, 1), "t2 queued")
    go("t1")
    delivered("t2")
    assert said(tid, "t1") and typed("t1") == 0
    # A usage limit: half a reply isn't delivered, the resumed turn's is, to whoever started it.
    env.mcp(a, "diri_send_message", {"session_id": cid, "prompt": "LIMIT-l1"})
    env.wait(lambda: any("chat says resumed l1" in m for m in env.got(A)), "the resumed reply", 40)
    assert not any("half of l1" in m for m in env.got(A)), env.got(A)
    env.wait(lambda: not running(cid), "idle")
    person(cid, "LIMIT-l2")
    env.wait(lambda: said(cid, "resumed l2"), "the person's resumed reply", 40)
    kept(cid, "resumed l2")
    for w in ("s1", "s3"):
        assert typed(w) == 0
    # The daemon stops for good while the chat waits in line: the line keeps its owners.
    person(cid, "HOLD-r1 SAY-r1")
    env.wait(lambda: running(cid), "r1 running")
    env.mcp(a, "diri_send_message", {"session_id": cid, "prompt": "SAY-r2", "mode": "queue"})
    env.wait(lambda: queued(cid, 1), "r2 queued")
    time.sleep(0.5)
    resume = env.term(A)["resume"]
    a.close()
    env.client.close()
    env.cli(env.bins[0], "--daemon-stop", "--force")
    th = [t for t in json.load(open(env.state))["threads"] if t["id"] == cid][0]
    assert th["queued"][0]["by"] == A and not th.get("turn_by"), (th["queued"], th.get("turn_by"))
    time.sleep(1)
    env.start(env.bins[0])
    env.app()
    a = open_term(env, A, resume=resume)
    env.wait(lambda: env.client.thread(cid), "the state after the restart")
    if queued(cid, 1):
        env.client.send({"op": "steer_queued", "thread_id": cid, "queue_id": ""})
    delivered("r2")
    assert typed("r1") == 0


def run_migrated(env):
    """Rows that came from Diri 1.0 (diri1_rows.odin) resume their own conversation, with 1.0's
    arguments and account folder, and are full sessions: what they open nests under them."""
    conv, kid = "11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"
    cfg = os.path.join(env.home, "work-login")
    os.makedirs(os.path.join(cfg, "projects", "-w"))
    for c in (conv, kid):
        open(os.path.join(cfg, "projects", "-w", c + ".jsonl"), "w").write('{"type":"user"}\n')
    env.start(env.bins[0])
    env.app()
    p, c = "d1a1a1a1a1a1a1a1a1", "d1b2b2b2b2b2b2b2b2"
    launch = {"bin": "claude", "cfg": cfg, "args": ["--model", "opus"]}
    a = open_term(env, p, resume=conv, meta={"d1": dict(launch, sid="s1")})
    b = open_term(env, c, resume=kid, meta={"d1": dict(launch, sid="s2"), "d1_parent": p})
    for run, tid, want in zip(env.runs("tui"), (p, c), (conv, kid)):
        assert run["argv"][:4] == ["--resume", want, "--model", "opus"] and "--mcp-config" in run["argv"], run["argv"]
        assert run["env"]["DIRI_SESSION_ID"] == tid and run["env"]["DIRI_SOCKET"] == env.sock, run["env"]
    assert env.term(c)["parent"] == p and env.term(p)["parent"] == "", "1.0's parent"
    family(env, a, "moved")
    # Quitting the agent leaves the login shell in the same tab.
    settle(env, c)
    b.type("QUIT\r")
    env.wait(lambda: b.pump(0) or env.term(c)["agent"] == "Shell", "the shell")
    b.type("echo still-''here\n")
    env.wait(lambda: "still-here" in env.text(c), "the shell works")


class Server:
    """One MCP server, as an agent keeps it: several calls may be open at once."""
    def __init__(self, env, session=""):
        e = {k: v for k, v in env.env.items() if not k.startswith("DIRI")}
        e["DIRI_SOCKET"] = env.sock
        if session:
            e["DIRI_SESSION_ID"] = session
        self.p = subprocess.Popen([env.bins[1], "--mcp", "--sock", env.sock], env=e, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        os.set_blocking(self.p.stdout.fileno(), False)
        self.buf, self.replies, self.n = b"", {}, 0

    def send(self, tool, args):
        self.n += 1
        self.raw({"jsonrpc": "2.0", "id": self.n, "method": "tools/call", "params": {"name": tool, "arguments": args}})
        return self.n

    def raw(self, o):
        self.p.stdin.write(json.dumps(o).encode() + b"\n")
        self.p.stdin.flush()

    def poll(self, i):
        self.buf += self.p.stdout.read() or b""
        while b"\n" in self.buf:
            l, self.buf = self.buf.split(b"\n", 1)
            o = json.loads(l)
            assert o["id"] not in self.replies, "two replies to %r" % o["id"]
            self.replies[o["id"]] = o
        return self.replies.get(i)

    def result(self, i, timeout=10):
        end = time.time() + timeout
        while time.time() < end:
            if self.poll(i):
                return unwrap(self.replies[i], "call %d" % i, False)
            time.sleep(0.02)
        raise AssertionError("no reply to call %d in %ss" % (i, timeout))


def run_trust(env):
    """First run in a folder: an opened agent gets past the question to its message; one nobody gave a
    message waits for the person, and says so."""
    env.start(env.bins[1])
    env.app()
    open(os.path.join(env.fake, "untrusted"), "w").close()
    s = Server(env)
    t0 = time.time()
    r = s.result(s.send("diri_open_session", {"kind": "claude", "cwd": env.work, "title": "pfa-dashboard", "prompt": "build it"}))
    tid = r["session_id"]
    env.wait(lambda: env.event_rows().get(tid, {}).get("title") == "pfa-dashboard", "the row, under the title it was given")
    w = s.result(s.send("diri_wait_for_session", {"session_id": tid, "timeout_s": 3600}), 20)
    assert w["settled"] and "build it" in w["screen"], w
    assert env.got(tid) == ["build it"], env.got(tid)
    assert not os.path.exists(os.path.join(env.fake, "trust-junk"))
    assert env.event_rows()[tid]["title"] == "pfa-dashboard" and env.event_rows()[tid]["project"] == env.work, env.event_rows()[tid]
    r = s.result(s.send("diri_open_session", {"kind": "claude", "cwd": env.work}))
    w = s.result(s.send("diri_wait_for_session", {"session_id": r["session_id"], "timeout_s": 3600}), 15)
    q = env.wait(lambda: env.event_rows().get(r["session_id"], {}).get("status") == "needs_input", "the row asks for the person")
    time.sleep(1.5)
    assert "❯ No, exit" in env.text(r["session_id"]), "nobody answered for the person"
    assert env.term(r["session_id"])["running"]


def run_keys(env):
    """An agent looking after another one answers its permission prompt: a message would only wait
    behind the prompt, so it presses the key. A message sent by mistake can be taken back."""
    env.start(env.bins[1])
    env.app()
    a = open_term(env, A)
    me = "t-looking-after"
    a.type("ASK\r")
    env.wait(lambda: env.term(A)["status"] == "needs_input", "the permission prompt")
    r = env.outside("diri_send_message", {"session_id": A, "prompt": "1"}, session=me)
    assert r["delivery"] == "queued" and "diri_send_keys" in r["note"] and "unqueue" in r["note"], r
    u = env.outside("diri_send_message", {"session_id": A, "unqueue": True}, session=me)
    assert u["removed"] == 1 and u["typed_already"] == 0, u
    assert env.outside("diri_send_message", {"session_id": A, "unqueue": True}, session="someone-else")["removed"] == 0
    # Arrows follow the program's cursor-key mode; this one is in normal mode.
    k = env.outside("diri_send_keys", {"session_id": A, "keys": ["down", "enter"]}, session=me)
    assert k["ok"] and k["pressed"] == 2, k
    env.wait(lambda: os.path.exists(os.path.join(env.fake, "ask-keys")) and len(open(os.path.join(env.fake, "ask-keys")).read().split()) >= 4, "keys at the prompt")
    assert [json.loads(x) for x in open(os.path.join(env.fake, "ask-keys")).read().split()] == ["\u001b", "[", "B", "\r"]
    env.outside("diri_send_keys", {"session_id": A, "keys": ["1"]}, session=me)
    env.wait(lambda: env.term(A)["status"] != "needs_input", "the prompt answered")
    settle(env, A)
    time.sleep(1.5)
    assert not any(m.endswith("\n\n1") for m in env.got(A)), "the taken-back message was never typed: %r" % env.got(A)
    # Typed text and Return: a prompt that wants words.
    env.outside("diri_send_keys", {"session_id": A, "keys": ["SAY hi", "enter"]}, session=me)
    env.wait(lambda: "SAY hi" in env.got(A), "text then Return")
    # What it refuses.
    for args, why in (({"session_id": A, "keys": ["\x1b[A"]}, "control character"),
                      ({"session_id": A, "keys": []}, "keys"),
                      ({"session_id": "t-a-chat", "keys": ["enter"]}, "diri_send_message")):
        assert why in env.outside("diri_send_keys", args, session=me, expect_error=True), args
    assert "calling session" in env.outside("diri_send_keys", {"session_id": A, "keys": ["enter"]}, session=A, expect_error=True)


def run_waits(env):
    """A waiting call doesn't hold up the others; a cancelled one ends."""
    env.start(env.bins[1])
    env.app()
    s = Server(env)
    tid = s.result(s.send("diri_open_session", {"kind": "claude", "cwd": env.work, "prompt": "WORK 600"}))["session_id"]
    env.wait(lambda: env.term(tid)["status"] == "working", "it works")
    cid = s.result(s.send("diri_open_session", {"prompt": "HOLD-x SAY-later", "cwd": env.work}))["session_id"]
    w1 = s.send("diri_wait_for_session", {"session_id": tid, "timeout_s": 3600})
    w2 = s.send("diri_wait_for_session", {"session_id": cid, "timeout_s": 3600})
    w3 = s.send("diri_wait_for_session", {"session_id": tid, "timeout_s": 3600})
    time.sleep(1)
    for tool, a in (("diri_list_sessions", {"project": "w"}), ("diri_read_session", {"session_id": tid}), ("diri_whoami", {})):
        t0 = time.time()
        s.result(s.send(tool, a), 5)
        assert time.time() - t0 < 2, "%s took %.1fs" % (tool, time.time() - t0)
    s.raw({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": w3}})
    open(os.path.join(env.fake, "go-x"), "w").close()
    assert "chat says later" in json.dumps(s.result(w2, 15))
    assert not s.poll(w1) and not s.poll(w3)
    s.result(s.send("diri_close_session", {"session_id": tid, "force": True}), 5)
    env.wait(lambda: s.poll(w1), "the wait on a closed session ends")
    time.sleep(0.5)
    assert not s.poll(w3), "a cancelled call gets no reply"
    s.p.stdin.close()
    s.p.wait(5)


def run_results(env):
    """Typed results: asked for, refused, fixed, waited for and relayed; and waiting for the first of several."""
    env.start(env.bins[1])
    env.app()
    open_term(env, A)
    call = lambda tool, a, **k: env.outside(tool, a, session=A, **k)
    schema = {"type": "object", "required": ["word"], "properties": {"word": {"type": "string"}}, "additionalProperties": False}
    e = call("diri_open_session", {"prompt": "x", "result_schema": {"type": "string", "pattern": "a"}}, expect_error=True)
    assert "pattern" in e, e
    e = call("diri_open_session", {"kind": "claude", "prompt": "x", "result_schema": schema}, expect_error=True)
    assert "chats" in e, e

    opened = call("diri_open_sessions", {"result_schema": schema, "sessions": [
        {"prompt": "HOLD-slow SUBMIT-slow SAY-slow"}, {"prompt": "SUBMIT-quick SAY-quick"}, {"prompt": "HOLD-lazy SAY-lazy"}]})["sessions"]
    slow, quick, lazy = [s["session_id"] for s in opened]
    term = call("diri_open_session", {"kind": "claude", "prompt": "WORK 600"})["session_id"]
    w = call("diri_wait_for_session", {"session_ids": [slow, quick, lazy, term], "timeout_s": 20})
    assert [f["session_id"] for f in w["finished"]] == [quick] and w["remaining"] == [slow, lazy, term], w
    assert w["finished"][0]["result"] == {"word": "quick"} and "chat says quick" in w["finished"][0]["response"], w
    bad = json.load(open(os.path.join(env.fake, "reply-bad-quick.json")))["result"]
    assert bad["isError"] and 'result.word must be "string", got integer' in bad["content"][0]["text"], bad

    open(os.path.join(env.fake, "go-lazy"), "w").close()
    w = call("diri_wait_for_session", {"session_ids": w["remaining"], "timeout_s": 20})
    assert [f["session_id"] for f in w["finished"]] == [lazy] and "without submitting" in w["finished"][0]["result_error"], w
    w = call("diri_wait_for_session", {"session_ids": w["remaining"], "timeout_s": 1})
    assert w["timed_out"] and not w["finished"] and w["remaining"] == [slow, term], w

    # Nobody waits for this one: the parent is told, with the result.
    open(os.path.join(env.fake, "go-slow"), "w").close()
    env.wait(lambda: any('"word":"slow"' in m and "chat says slow" in m and slow in m for m in env.got(A)), "the result in the parent's terminal")
    assert call("diri_read_session", {"session_id": slow})["result"] == {"word": "slow"}

    # More work from the parent: the old result doesn't pass for the new one.
    call("diri_send_message", {"session_id": slow, "prompt": "SAY-again"})
    env.wait(lambda: any("chat says again" in m and "No result" in m for m in env.got(A)), "no result for the second task")
    assert "result" not in call("diri_read_session", {"session_id": slow})

    call("diri_close_session", {"session_id": term, "force": True})
    w = call("diri_wait_for_session", {"session_ids": [term], "timeout_s": 20})
    assert w["finished"][0]["error"], w


SCENARIOS = {"results": run_results, "keys": run_keys, "trust": run_trust, "waits": run_waits, "migrated": run_migrated, "family": run_family, "origin": run_origin, "hold": run_hold, "parents": run_parents, "fallback": run_fallback, "activity": run_activity}


def main():
    args, only, bins = sys.argv[1:], None, []
    root = os.environ.get("TMPDIR", "/tmp").rstrip("/") + "/tfam"
    i = 0
    while i < len(args):
        if args[i] in ("--only", "--root"):
            if args[i] == "--only":
                only = args[i + 1]
            else:
                root = args[i + 1]
            i += 2
        else:
            bins.append(os.path.abspath(args[i]))
            i += 1
    assert len(bins) == 2, __doc__
    failed = 0
    for name, fn in SCENARIOS.items():
        if only and name != only:
            continue
        env = Env(root, name, bins)
        t0 = time.time()
        try:
            fn(env)
            print("ok   %-10s (%.1fs)" % (name, time.time() - t0), flush=True)
        except Exception as e:
            failed += 1
            print("FAIL %-10s %s: %s" % (name, type(e).__name__, e), flush=True)
            traceback.print_exc(limit=-2)
        finally:
            env.stop()
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
