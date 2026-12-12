#!/usr/bin/env python3
"""Diri 1.0 -> Diri 2 beta -> back -> again, with the real programs of both apps: 1.0's updater,
Engine and holders, Odin's app and daemon, and scripts/go-back-to-diri-1.sh. Agents are fakes that
keep a conversation the way Claude Code and Codex do, and that notice when one conversation is open
in two processes.

Everything runs on scratch copies and a scratch home under /tmp/gbk, offscreen, in the sandbox of
d1_live_e2e.py. Nothing is opened through Launch Services, no launchd job is made, and no real Diri,
account or login is read. The feeds are local.

usage: go_back_e2e.py DIRI1_APP PACKAGE [--only NAME] [--keep]
DIRI1_APP  a signed Diri 1.0 (0.12 or later, the one that takes a hand-back). Copied, never run in place.
PACKAGE    the output folder of scripts/package_cutover.sh, made with DIRI1_APP=<the same app>
env: DIRI_UPDATER_SRC  checkout with that 1.0's updater (default: tag v0.12.0, extracted by
                       scripts/diri1_updater_src.sh; DIRI_UPDATER_REF picks another tag)
"""

import hashlib
import json
import os
import plistlib
import re
import shutil
import socket
import signal
import sqlite3
import subprocess
import sys
import threading
import time

os.environ["D1R_ROOT"] = "/private/tmp/gbk"
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import d1_live_e2e as L  # noqa: E402
from d1_live_e2e import AS, HOME, R, alive, pids_of_rig, wait  # noqa: E402
from daemon_handoff_e2e import Client  # noqa: E402

OD = HOME + "/.diri-odin"
APPS = R + "/Applications"
APP, PREV = APPS + "/diri.app", APPS + "/diri.app.diri-previous"
DAILY = "0 %d * * *" % ((time.localtime().tm_hour + 12) % 24)  # not due while this runs
LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# The same file is `claude` and `codex`. A conversation is a file that grows; a lock on its id shows
# when a second process has it open.
FAKE = r'''#!%s
import fcntl, json, os, re, select, subprocess, sys, termios, time, tty, uuid
D, HOME, args = "%s", os.environ["HOME"], sys.argv[1:]
codex = os.path.basename(sys.argv[0]) == "codex"
if any(a in ("--version", "app-server", "login", "mcp", "exec", "features", "debug", "--help", "update", "doctor", "auth", "-p", "--print") for a in args) and "--input-format" not in args: sys.exit(0)
def flag(n): return args[args.index(n) + 1] if n in args else ""
conv = flag("resume") if codex else (flag("--resume") or flag("--session-id"))
resumed = "resume" in args or "--resume" in args
locks = []
def note(**k):
    with open(D + "/starts", "a") as f: f.write(json.dumps(dict(k, pid=os.getpid(), agent="codex" if codex else "claude", conv=conv, t=time.time())) + "\n")
def take(c):
    f = open(D + "/lock-" + c, "a"); locks.append(f)
    try: fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError: open(D + "/DOUBLE", "a").write("%%s %%d\n" %% (c, os.getpid()))
def path(c):
    if codex:
        import glob
        old = glob.glob(HOME + "/.codex/sessions/*/*/*/rollout-*-" + c + ".jsonl")
        if old: return old[0]
        d = HOME + "/.codex/sessions/2026/12/11"; os.makedirs(d, exist_ok=True)
        return d + "/rollout-2026-12-11T09-00-00-" + c + ".jsonl"
    d = HOME + "/.claude/projects/" + re.sub("[^A-Za-z0-9]", "-", os.getcwd()); os.makedirs(d, exist_ok=True)
    return d + "/" + c + ".jsonl"
def said(c):
    try: return [json.loads(l)["text"] for l in open(path(c)) if '"text"' in l]
    except OSError: return []
def say(t):
    with open(path(conv), "a") as f: f.write(json.dumps({"type": "user", "sessionId": conv, "cwd": os.getcwd(), "timestamp": time.strftime("%%Y-%%m-%%dT%%H:%%M:%%S.000Z", time.gmtime()), "message": {"role": "user", "content": t}, "text": t, "app": "odin" if os.environ.get("DIRI_SESSION_ID") else "one"}) + "\n")
if not conv: conv = str(uuid.uuid4())
if resumed and not os.path.exists(path(conv)):
    note(missing=True); print("No conversation found with session ID: " + conv); sys.exit(1)
take(conv); note(resumed=resumed, chat="--input-format" in args, had=len(said(conv)), argv=args[:40], odin=bool(os.environ.get("DIRI_SESSION_ID")))
if "--input-format" in args:
    def out(o): sys.stdout.write(json.dumps(o, separators=(",", ":")) + "\n"); sys.stdout.flush()
    started = False
    for line in sys.stdin:
        try: o = json.loads(line)
        except ValueError: continue
        if o.get("type") == "control_request":
            out({"type": "control_response", "response": {"subtype": "success", "request_id": o.get("request_id"), "response": {}}}); continue
        if o.get("type") != "user": continue
        c = o["message"]["content"]; text = c if isinstance(c, str) else " ".join(x.get("text", "") for x in c)
        if not started: out({"type": "system", "subtype": "init", "session_id": conv}); started = True
        say(text.strip())
        a = "Heard message %%d." %% len(said(conv))
        out({"type": "assistant", "session_id": conv, "message": {"role": "assistant", "content": [{"type": "text", "text": a}]}})
        out({"type": "result", "subtype": "success", "is_error": False, "result": a, "session_id": conv})
    sys.exit(0)
if not sys.stdin.isatty(): sys.exit(0)
def mine():
    if codex: return
    os.makedirs(HOME + "/.claude/sessions", exist_ok=True)
    json.dump({"pid": os.getpid(), "sessionId": conv, "cwd": os.getcwd(), "startedAt": int(born * 1000)}, open(HOME + "/.claude/sessions/%%d.json" %% os.getpid(), "w"))
born = time.time(); mine()
def rollout():
    f = open(path(conv), "a")
    if f.tell() == 0: f.write(json.dumps({"type": "session_meta", "payload": {"id": conv, "cwd": os.getcwd()}}) + "\n"); f.flush()
    return f
held = rollout() if codex else None
old = termios.tcgetattr(0); tty.setraw(0)
w = lambda s: (sys.stdout.write(s), sys.stdout.flush())
w("\x1b[?2004h")
box, work = "", 0
def draw():
    w("\x1b[2J\x1b[H" + ("Codex" if codex else "Claude") + " fake " + conv + "\r\n")
    for t in said(conv)[-12:]: w("> " + t + "\r\n")
    if work: w("* Working (1s - esc to interrupt)\r\n")
    w("-" * 40 + "\r\n❯ " + box + "\r\n" + "-" * 40 + "\r\n")
def told():
    """What Codex runs after a turn: 1.0 learns the conversation from it."""
    for i, a in enumerate(args):
        m = re.match(r"notify=(\[.*\])$", a)
        if codex and m: subprocess.run(json.loads(m.group(1)) + [json.dumps({"type": "agent-turn-complete", "thread-id": conv, "turn-id": "1", "cwd": os.getcwd(), "input-messages": ["x"], "last-assistant-message": "ok"})], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def bye(c): termios.tcsetattr(0, termios.TCSANOW, old); w("\x1b[?2004l\r\n"); sys.exit(c)
draw(); buf = ""
while True:
    r, _, _ = select.select([0], [], [], 0.05)
    if work and time.time() > work: work = 0; told(); draw()
    if not r: continue
    b = os.read(0, 65536)
    if not b: break
    buf += b.decode("utf-8", "replace"); buf = re.sub(r"\x1b\[(20[01]~|[0-9;?<>]*[a-zA-Z])|\x1b\].*?(\x07|\x1b\\)", "", buf)
    for c in buf:
        if c == "\x04": bye(0)
        if c == "\r" and box:
            t, box = box, ""
            if t == "/clear":
                conv = str(uuid.uuid4()); take(conv); mine(); note(cleared=True)
                if codex: held.close(); held = rollout()
            else: say(t); work = time.time() + 0.4
        elif c >= " ": box += c
    buf = ""; draw()
'''


def pl(app, key):
    try:
        with open(app + "/Contents/Info.plist", "rb") as f:
            return plistlib.load(f).get(key)
    except OSError:
        return None


def sha(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def lines(path):
    return [json.loads(l) for l in open(path)] if os.path.exists(path) else []


class Rig(L.Rig):
    def __init__(self, one, package):
        self.one, self.package = one, package
        # Short paths, its own folders; the binaries come from the app bundle, not d1bin.
        shutil.rmtree(R, ignore_errors=True)
        for d in ("as", "home/.config/fish", "home/.local/bin", "home/.diri-odin", "tmp", "fake", "proj", "other", "bin", "Applications", "feed"):
            os.makedirs(R + "/" + d)
        os.chmod(OD, 0o700)
        for name in ("claude", "codex"):
            p = R + "/bin/" + name
            open(p, "w").write(FAKE % (sys.executable, R + "/fake"))
            os.chmod(p, 0o755)
            os.symlink(p, HOME + "/.local/bin/" + name)
        path = R + "/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        for f in (".zshrc", ".zprofile", ".bash_profile"):
            open(HOME + "/" + f, "w").write("export PATH=%s\n" % path)
        open(R + "/app.c", "w").write(L.FAKE_APP)
        subprocess.check_call(["clang", "-o", R + "/bin/diri", R + "/app.c"])
        self.sock, self.state = OD + "/daemon.sock", OD + "/state.json"
        self.env = {k: v for k, v in os.environ.items() if k in ("USER", "LOGNAME", "LANG")}
        self.env.update(HOME=HOME, DIRIJOR_APP_SUPPORT=AS, DIRI2_STATE_DIR=OD, DIRIJOR_AGENT_LAUNCHER="0", DIRI_TELEMETRY="off", PATH=path,
                        SHELL="/bin/zsh", TMPDIR=R + "/tmp", DIRI_OFFSCREEN="1", DIRI_DAEMON_NO_LAUNCHD="1", DIRI_DAEMON_NO_REHOME="1",
                        GO_BACK_NO_OPEN="1", GO_BACK_NO_GATEKEEPER="1")
        import pwd
        real = pwd.getpwuid(os.getuid()).pw_dir
        assert real != HOME and HOME.startswith("/private/tmp/")
        # The local feed is the only address anything may reach.
        self.prof = L.SANDBOX.format(h=real) + '(allow network-outbound (remote ip "localhost:*"))\n(deny file-read* file-write* (subpath "/Applications"))\n'
        for p in (real + "/.diri-odin", real + "/Library/Application Support/Dirijor", "/private/tmp/dirijor-holders"):
            r = subprocess.run(["/usr/bin/sandbox-exec", "-p", self.prof, "/bin/ls", p], capture_output=True, text=True)
            assert r.returncode != 0, "the sandbox doesn't hold for " + p
        self.apps_put(one, APP)

    def apps_put(self, src, dst):
        subprocess.check_call(["ditto", "--noqtn", src, dst])
        subprocess.check_call(["codesign", "--verify", "--deep", "--strict", dst])

    # ── 1.0 ──
    def start_engine(self):
        assert pl(APP, "CFBundleExecutable") == "diri", "1.0 is installed"
        self.engine = self.run([APP + "/Contents/Resources/bin/dirijord-rs"], "engine.log")
        wait(self.engine_up, 20, "1.0's Engine starts")

    def stop_engine(self):
        for p, _, c in pids_of_rig():
            if "dirijord-rs" in c and "sandbox-exec" not in c:
                os.kill(p, signal.SIGTERM)
        wait(lambda: not self.engine_up(), 20, "1.0's Engine stops")

    def spawn1(self, kind, cwd=R + "/proj", **kw):
        """kind: claudeCode, codex or shell. Returns (session id, conversation)."""
        n = len(lines(R + "/fake/starts"))
        sid = self.rpc("session.spawn", dict({"kind": {kind: {}}, "cwd": cwd, "initialCols": 100, "initialRows": 30}, **kw))["id"]
        if kind == "shell":
            return sid, ""
        s = wait(lambda: lines(R + "/fake/starts")[n:], 20, "the fake agent starts in 1.0")[0]
        return sid, s["conv"]

    def say1(self, sid, text):
        self.rpc("session.send_text", {"sessionID": sid, "text": text, "submit": True})
        wait(lambda: "> " + text in self.d1_text(sid), 15, "1.0 says " + text)

    def list1(self):
        r = self.rpc("session.list")
        return {s["id"]: s for s in (r if isinstance(r, list) else r["sessions"])}

    def resume1(self, sid):
        n = len(lines(R + "/fake/starts"))
        self.rpc("session.resume", {"sessionID": sid})
        return wait(lambda: lines(R + "/fake/starts")[n:], 20, "1.0 resumes " + sid)[0]

    def schedules1(self):
        db = sqlite3.connect("file:%s/schedules-v1.sqlite?mode=ro" % AS, uri=True)
        try:
            return {x["title"]: x for x in (json.loads(r[0]) for r in db.execute("select record from schedules_v1"))}
        finally:
            db.close()

    # ── the updater ──
    @property
    def version(self):
        """The version of the package under test, as its beta feed row names it."""
        return json.load(open(self.package + "/appcast-diri2-beta.json"))["releases"][0]["version"]

    def feeds(self, stable_everyone=False):
        src = json.load(open(self.package + "/appcast-diri2-beta.json"))["releases"][0]
        zip_ = [f for f in os.listdir(self.package) if f.endswith(".zip")][0]
        if not os.path.exists(R + "/feed/" + zip_):
            os.link(self.package + "/" + zip_, R + "/feed/" + zip_) if os.stat(self.package).st_dev == os.stat(R).st_dev else shutil.copy(self.package + "/" + zip_, R + "/feed/")
        row = dict(src, url="https://%s/%s" % (self.host, zip_))
        old = {"version": "0.11.6", "url": "https://%s/diri-0.11.6-universal.zip" % self.host, "size": 1, "sha256": "0" * 64, "minimum_system_version": "15.0"}
        put = lambda n, rows: json.dump({"feed_version": 1, "releases": rows}, open(R + "/feed/" + n, "w"))
        put("appcast.json", [old])
        put("appcast-v2.json", ([dict(row)] if stable_everyone else []) + [dict(old, architectures=["arm64", "x86_64"])])
        put("nightly.json", [])
        put("appcast-diri2-beta.json", [row])

    def serve(self):
        os.makedirs(R + "/tls")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                        "-keyout", R + "/tls/key.pem", "-out", R + "/tls/cert.pem"], check=True, capture_output=True)
        self.server = subprocess.Popen([sys.executable, "-I", HERE + "/cutover_rehearsal/feed_server.py", R + "/feed", R + "/tls/cert.pem", R + "/tls/key.pem", R + "/tls/port"],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        wait(lambda: os.path.exists(R + "/tls/port") and open(R + "/tls/port").read(), 10, "the feed server")
        self.host = "localhost:" + open(R + "/tls/port").read()
        self.env["CURL_CA_BUNDLE"] = R + "/tls/cert.pem"
        self.env["GO_BACK_FEED"] = "https://%s/appcast.json" % self.host
        self.feeds()

    def up(self, *a):
        r = subprocess.run([REHEARSE, a[0], APP, self.host, HOME + "/Library/Caches/diri/updates"] + list(a[1:]), env=self.env, capture_output=True, text=True)
        assert r.returncode == 0, r.stdout + r.stderr
        return r.stdout.strip()

    def update(self):
        """What 1.0 does with the beta picked: download, check, and swap once the app is gone."""
        assert self.up("check", "diri2_beta", "arm64") == self.version
        self.close_app()
        self.up("install", "diri2_beta")
        wait(lambda: pl(APP, "CFBundleExecutable") == "diri-odin", 40, "the swap")
        wait(lambda: pl(PREV, "CFBundleExecutable") == "diri", 10, "1.0 is kept beside it")

    # ── Odin ──
    def odin_pids(self, what=""):
        return [p for p, _, c in pids_of_rig() if "/Contents/MacOS/diri-odin" in c and "sandbox-exec" not in c and what in c]

    def gui(self):
        return [p for p, _, c in pids_of_rig() if c == APP + "/Contents/MacOS/diri-odin"]

    def start_app(self, **env):
        keep, self.env = self.env, dict(self.env, **env)
        self.write_models()
        try:
            app = self.run([APP + "/Contents/MacOS/diri-odin"], "odin.log")
            threading.Thread(target=app.wait, daemon=True).start()  # reaped like launchd does, so its pid goes away
        finally:
            self.env = keep
        wait(self.gui, 10, "Odin's app starts")
        wait(self.up_again, 30, "and its daemon")

    def quit_app(self):
        for p in self.gui():
            os.kill(p, signal.SIGTERM)
        wait(lambda: not self.gui(), 10, "Odin's app quits")

    def pane(self, tid, agent="Claude", resume="", cwd=R + "/proj", title="", named=False, d1=None, sid=""):
        meta = {"project": cwd, "title": title, "ts": int(time.time())}
        if named:
            meta["named"] = True
        if d1:
            meta["d1"] = d1
        return TermPane(self, tid, agent, cwd, resume, meta, sid)

    def odin_say(self, pane, text):
        pane.type(text)
        time.sleep(0.15)
        pane.type("\r")
        if text != "/clear":
            wait(lambda: "> " + text in self.text(pane.tid)["text"], 15, "Odin says " + text)
        time.sleep(0.9)  # the turn ends

    def rows(self):
        try:
            return {r["sid"]: r for r in json.load(open(OD + "/diri1_rows.json"))["rows"]}
        except (OSError, ValueError):
            return {}

    def sched(self, **op):
        c = Client(self.sock)
        c.send(op)
        time.sleep(0.5)
        c.close()

    # ── back ──
    def go_back(self, *args, stop_at="", script="", env=None, ok=True, timeout=120):
        e = dict(self.env, **(env or {}))
        if stop_at:
            e["GO_BACK_STOP_AT"] = stop_at
        r = subprocess.run(["/usr/bin/sandbox-exec", "-p", self.prof, "/bin/sh", script or R + "/go-back-to-diri-1.sh", "--app", APP, *args], env=e,
                           capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)
        if ok and not stop_at:
            assert r.returncode == 0, "going back: %s\n%s" % (r.stdout, r.stderr)
        return r

    def back_is_right(self):
        assert pl(APP, "CFBundleExecutable") == "diri", "1.0 is at its path"
        subprocess.check_call(["codesign", "--verify", "--deep", "--strict", APP])
        assert subprocess.run(["diff", "-r", self.one, APP]).returncode == 0, "and it is the same 1.0"
        assert pl(PREV, "CFBundleExecutable") == "diri-odin", "Odin is beside it"
        assert not os.path.exists(APP + ".diri-two") and not os.path.exists(APP + ".diri-one")
        left = [x for x in pids_of_rig() if x[0] in self.odin_pids()]
        assert not left, "nothing of Odin's runs: %s" % left
        assert not os.path.exists(OD + "/go-back/lock")
        assert open(OD + "/go-back/status").read() == "done\n"

    def no_double(self):
        assert not os.path.exists(R + "/fake/DOUBLE"), "one conversation was open twice: " + open(R + "/fake/DOUBLE").read()
        assert not [s for s in lines(R + "/fake/starts") if s.get("missing")], "a conversation that doesn't exist was resumed"

    def cleanup(self):
        if getattr(self, "server", None):
            self.server.kill()
        super().cleanup()
        for p in (APP, PREV, APP + ".diri-one", APP + ".diri-two"):
            subprocess.run([LSREGISTER, "-u", p], capture_output=True)


class TermPane(L.Pane):
    def type(self, text):
        # A terminal has one viewer, the newest: the hidden app may open the same one right after us.
        for _ in range(4):
            self.pump()
            if not self.closed:
                try:
                    return super().type(text)
                except BrokenPipeError:
                    pass
            time.sleep(0.3)
            self.again()
        raise AssertionError("can't type into " + self.tid)

    def __init__(self, rig, tid, agent, cwd, resume, meta, sid):
        self.tid = tid
        self.again = lambda: self.__init__(rig, tid, agent, cwd, resume, meta, sid)
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(rig.sock + ".term")
        o = {"op": "term_attach", "create": True, "id": tid, "agent": agent, "cwd": cwd, "resume": resume, "meta": json.dumps(meta), "cols": 100, "rows": 30, "dark": True}
        if sid:
            o["d1"] = sid
        self.s.sendall((json.dumps(o) + "\n").encode())
        self.s.setblocking(False)
        self.buf, self.data = b"", bytearray()
        self.snapshots, self.closed, self.exit, self.infos, self.first = 0, False, None, [], None


def d1_id(sid):
    h = 0xCBF29CE484222325
    for b in sid.encode():
        h = (h ^ b) * 0x100000001B3 & (1 << 64) - 1
    return "d1%016x" % h


def data1():
    """Everything in 1.0's folder that is the person's: {path: hash}, and the records themselves."""
    skip = re.compile(r"^(logs|bin|holders|holder-|telemetry|run|tmp|caches?)(/|$)|\.(sock|lock|pid|log)$|-(wal|shm)$")
    files = {}
    for d, _, names in os.walk(AS):
        for n in names:
            p = os.path.join(d, n)
            rel = os.path.relpath(p, AS)
            if not skip.search(rel) and os.path.isfile(p):
                files[rel] = sha(p)
    st = json.load(open(AS + "/state.json"))
    return files, {s["id"]: s for s in st["sessions"]}, {p["id"]: p for p in st.get("projects", [])}


def person(rig):
    """A person's Diri 1.0: sessions that run, that ended, and schedules on and off."""
    P = {}
    rig.start_engine()
    rig.open_app()
    P["runs"], P["runs_c"] = rig.spawn1("claudeCode")
    rig.say1(P["runs"], "alpha one")
    P["ended"], P["ended_c"] = rig.spawn1("claudeCode", cwd=R + "/other")
    rig.say1(P["ended"], "beta one")
    P["codex"], _ = rig.spawn1("codex")
    rig.say1(P["codex"], "gamma one")
    P["codex_c"] = wait(lambda: rig.list1()[P["codex"]].get("agentSessionID"), 15, "1.0 learns Codex's conversation")
    P["untouched"], P["untouched_c"] = rig.spawn1("claudeCode")
    rig.say1(P["untouched"], "delta one")
    P["shell"], _ = rig.spawn1("shell")
    rig.rpc("session.rename", {"sessionID": P["untouched"], "title": "Never opened in Odin"})
    for k in ("ended", "untouched"):
        rig.holder(P[k], {"op": "kill-tree"})
        wait(lambda: not rig.list1()[P[k]]["status"].get("running") and "exited" in json.dumps(rig.list1()[P[k]]["status"]), 20, k + " ends")
    for title in ("on", "off before", "off in Odin"):
        spec = {"title": title, "when": {"kind": "cron", "expr": DAILY}, "spawn": {"kind": {"codex": {}}, "cwd": R + "/proj", "initialPrompt": "say hello"}}
        s = rig.rpc("schedule.create", spec)
        if title == "off before":
            rig.rpc("schedule.update", dict(spec, id=s["id"], enabled=False))
    assert {t: s["enabled"] for t, s in rig.schedules1().items()} == {"on": True, "off before": False, "off in Odin": True}
    P["pids"] = {s["conv"]: s["pid"] for s in lines(R + "/fake/starts") if alive(s["pid"])}
    time.sleep(1)
    P["data"] = data1()
    return P


def odin_took_over(rig, P):
    """Odin's app and daemon have 1.0's sessions and schedules, and 1.0's Engine has stopped."""
    wait(lambda: {P["runs"], P["ended"], P["codex"], P["untouched"], P["shell"]} <= set(rig.rows()), 40, "Odin lists 1.0's sessions")
    wait(lambda: not rig.engine_up(), 60, "1.0's Engine stops")
    wait(lambda: not any(s["enabled"] for s in rig.schedules1().values()), 60, "Odin takes the schedules: %s" % rig.schedules1())


def trip(rig):
    """The whole way: Stable, the beta, work in Odin, back, again, back again."""
    P = person(rig)
    runs_pid, codex_pid = P["pids"][P["runs_c"]], P["pids"][P["codex_c"]]
    # Who is offered what.
    rig.serve()
    got = {c: rig.up("check", c, a) for c, a in (("stable", "arm64"), ("nightly", "arm64"), ("diri2_beta", "arm64"))}
    assert got == {"stable": "none", "nightly": "none", "diri2_beta": rig.version}, got
    listed = json.load(open(rig.package + "/appcast-diri2-beta.json"))["releases"][0]["architectures"]
    assert rig.up("check", "diri2_beta", "x86_64") == (rig.version if "x86_64" in listed else "none")
    rig.feeds(stable_everyone=True)  # put into everyone's feed by mistake
    assert rig.up("check", "stable", "arm64") == "none" and rig.up("check", "nightly", "arm64") == "none"
    rig.feeds()
    print("  Stable and Nightly are offered nothing, also with Odin in everyone's feed by mistake; the beta channel %s" % rig.version)

    rig.update()
    assert alive(runs_pid) and alive(codex_pid), "agents run through the update"
    rig.start_app()
    odin_took_over(rig, P)
    print("  updated with 2 agents running; Odin has the sessions and schedules")

    # Work in Odin.
    r = rig.rows()
    a = rig.pane(d1_id(P["runs"]), resume=P["runs_c"], d1=r[P["runs"]].get("launch"), sid=P["runs"])
    wait(lambda: "alpha one" in rig.text(a.tid)["text"], 15, "the running one is the same terminal")
    rig.odin_say(a, "alpha two")
    assert alive(runs_pid)
    b = rig.pane(d1_id(P["ended"]), resume=P["ended_c"], cwd=R + "/other", d1=r[P["ended"]].get("launch"), sid=P["ended"])
    wait(lambda: "beta one" in rig.text(b.tid)["text"], 15, "the ended one resumes in Odin")
    rig.odin_say(b, "beta two")
    n1 = rig.pane("dt00000000000000a1", title="New in Odin", named=True)
    wait(lambda: "fake" in rig.text(n1.tid)["text"], 15)
    rig.odin_say(n1, "/clear")
    rig.odin_say(n1, "new one")
    n2 = rig.pane("dt00000000000000a2", agent="Codex", cwd=R + "/other", title="New Codex")
    wait(lambda: "fake" in rig.text(n2.tid)["text"], 15)
    rig.odin_say(n2, "codex one")
    c = Client(rig.sock)
    c.send({"op": "send", "thread_id": "", "prompt": "chat one", "model_id": "", "cwd": R + "/proj", "group_idx": 0})
    th = c.wait(lambda: next((t for t in (c.state or {}).get("threads", []) if any("chat one" in m.get("text", "") for m in t.get("messages", []))), None), 20, "the chat")
    c.wait(lambda: any(e.get("ev") == "done" for e in c.events), 20, "its reply")
    chat = th["id"]
    starts = lines(R + "/fake/starts")
    conv = {"n1": [s for s in starts if s.get("cleared")][-1]["conv"], "n2": [s for s in starts if s["agent"] == "codex"][-1]["conv"], "chat": [s for s in starts if s.get("chat")][-1]["conv"]}
    c.close()
    off = rig.schedules1()["off in Odin"]["id"]
    odin_sched = [s for s in sched_state(rig) if s["name"] == "off in Odin"][0]
    rig.sched(op="sched_set", id=odin_sched["id"], paused=True)
    wait(lambda: [s for s in sched_state(rig) if s["name"] == "off in Odin"][0]["paused"], 10, "paused in Odin")
    started_here = {s["pid"] for s in lines(R + "/fake/starts") if s.get("odin") and alive(s["pid"])}
    print("  in Odin: 2 old sessions went on, 1 new chat, 2 new terminals, 1 schedule turned off")

    # Back, from the app itself.
    rig.quit_app()
    rig.start_app(DIRI_GO_BACK="1")
    wait(lambda: os.path.exists(OD + "/go-back/status") and open(OD + "/go-back/status").read() in ("done\n",), 90, "the app goes back by itself")
    wait(lambda: not os.path.exists(OD + "/go-back/lock"), 10)
    rig.back_is_right()
    assert not [p for p in started_here if alive(p)], "what Odin started has stopped"
    assert alive(runs_pid) and alive(codex_pid), "1.0's own agents run on"
    print("  went back from Odin's own button; 1.0's 2 agents never stopped")

    rig.start_engine()
    S = rig.list1()
    ids = {"n1": "odin-" + n1.tid, "n2": "odin-" + n2.tid, "chat": "odin-" + chat}
    assert set(S) == {P[k] for k in ("runs", "ended", "codex", "untouched", "shell")} | set(ids.values()), sorted(S)
    for k, i in ids.items():
        assert S[i]["agentSessionID"] == conv[k], (k, S[i])
    assert S[ids["n1"]]["title"] == "New in Odin" and S[ids["n1"]]["cwd"] == R + "/proj" and S[ids["n2"]]["cwd"] == R + "/other"
    assert [list(S[ids[k]]["kind"])[0] if isinstance(S[ids[k]]["kind"], dict) else S[ids[k]]["kind"] for k in ("n1", "n2", "chat")] == ["claudeCode", "codex", "claudeCode"], S[ids["n1"]]["kind"]
    sch = rig.schedules1()
    assert {t: s["enabled"] for t, s in sch.items()} == {"on": True, "off before": False, "off in Odin": False}, sch
    print("  1.0 lists its 5 sessions and Odin's 3; schedules as the person left them")
    explain(P["data"], data1(), set(ids.values()), {P["runs"], P["ended"], P["codex"]})

    for k in ("n1", "n2", "chat"):
        s = rig.resume1(ids[k])
        assert s["resumed"] and s["conv"] == conv[k] and s["had"] == 1, (k, s)
    s = rig.resume1(P["ended"])
    assert s["conv"] == P["ended_c"] and s["had"] == 2, "the one that went on in Odin resumes with both messages: %s" % s
    wait(lambda: "beta two" in rig.d1_text(P["ended"]), 15)
    assert "alpha two" in rig.d1_text(P["runs"])
    rig.no_double()
    print("  each resumes its own conversation in 1.0, with the messages from Odin")
    assert rig.up("check", "stable", "arm64") == "none", "and Stable, where 1.0 is put back, offers nothing"

    # Go on in 1.0, then to Odin again.
    rig.say1(ids["n1"], "new two")
    rig.rpc("session.remove", {"sessionID": ids["chat"]})
    rig.holder(P["ended"], {"op": "kill-tree"})
    time.sleep(1)
    n1_pid = [s for s in lines(R + "/fake/starts") if s["conv"] == conv["n1"]][-1]["pid"]
    rig.open_app()
    rig.update()
    assert alive(n1_pid)
    rig.start_app()
    wait(lambda: not rig.engine_up(), 60, "1.0's Engine stops again")
    wait(lambda: not rig.schedules1()["on"]["enabled"], 60, "Odin has the schedule again")
    rig.rows()
    time.sleep(5)
    rows = rig.rows()
    shown = [x for x in rows.values() if x["sid"].startswith("odin-") and not x.get("taken") and not x.get("closed")]
    n1 = rig.pane(n1.tid, resume=conv["n1"], title="New in Odin", named=True)
    wait(lambda: "new two" in rig.text(n1.tid)["text"], 15, "the one that went on in 1.0 shows its newest message")
    assert alive(n1_pid), "as the same process"
    rig.no_double()
    terms = {t["id"] for t in rig.req({"op": "term_list"})["terms"]}
    print("  Odin again: rows from 1.0 not matched to one here: %s; terminals: %d" % ([x["sid"] for x in shown], len(terms)))
    assert not shown, "a session shows twice"
    assert {s["name"]: s["paused"] for s in sched_state(rig)} == {"on": False, "off before": True, "off in Odin": True}, sched_state(rig)
    rig.odin_say(n1, "new three")

    # And back a second time, from Terminal.
    rig.go_back()
    rig.back_is_right()
    rig.start_engine()
    S2 = rig.list1()
    assert set(S2) == set(S) - {ids["chat"]}, "the same sessions, and the deleted one stays deleted: %s" % (set(S2) ^ set(S))
    assert {t: s["enabled"] for t, s in rig.schedules1().items()} == {"on": True, "off before": False, "off in Odin": False}
    assert S2[ids["n1"]]["agentSessionID"] == conv["n1"]
    wait(lambda: "new three" in rig.d1_text(ids["n1"]), 15, "1.0 shows the newest message again")
    assert alive(runs_pid) and alive(codex_pid) and alive(n1_pid)
    rig.no_double()
    print("  back a second time: no session twice, none lost, the deleted one stays deleted")


def sched_state(rig):
    c = Client(rig.sock)
    try:
        c.send({"op": "sched_state", "runs": 1})
        return c.wait(lambda: next((e["schedules"] for e in reversed(c.events) if isinstance(e.get("schedules"), list)), None), 10, "the schedules")
    finally:
        c.close()


def explain(before, after, new, carried):
    """Every difference in 1.0's data, and nothing unexpected."""
    (f0, s0, p0), (f1, s1, p1) = before, after
    changed = sorted(k for k in set(f0) | set(f1) if f0.get(k) != f1.get(k))
    print("  1.0's files that differ: " + ", ".join(changed))
    known = re.compile(r"^(state\.json|schedules-v1\.sqlite|diri2-hand-back\.json|sessions/|notifications|operations|activity|message-receipts|usage|engine|completed-terminals/|layout|tasks|prefs|state\.json\.)")
    assert all(known.match(k) for k in changed), "unexpected: %s" % [k for k in changed if not known.match(k)]
    assert set(s1) - set(s0) == new and not set(s0) - set(s1), "records"
    fields = {}
    for sid, rec in s0.items():
        for k in set(rec) | set(s1[sid]):
            if rec.get(k) != s1[sid].get(k):
                fields.setdefault(k, set()).add("carried" if sid in carried else "other")
                if k == "createdAt":
                    print("    createdAt of %s: %r -> %r" % (sid, rec.get(k), s1[sid].get(k)))
                    assert abs(rec[k] - s1[sid][k]) < 1, "only 1.0's own rounding, less than a millisecond"
    print("  fields of 1.0's own records that differ: " + json.dumps({k: sorted(v) for k, v in sorted(fields.items())}))
    for sid in s0:
        for k in ("agentSessionID", "cwd", "projectID", "kind", "title", "parent", "archivedAt", "pinned"):
            assert s0[sid].get(k) == s1[sid].get(k), (sid, k, s0[sid].get(k), s1[sid].get(k))
    assert all(p1.get(k) == v or k in p1 for k, v in p0.items()), "projects"


def small(rig):
    """One session that runs in 1.0, one new in Odin, one schedule. For the runs that are about the way back."""
    rig.start_engine()
    rig.open_app()
    sid, conv = rig.spawn1("claudeCode")
    rig.say1(sid, "one")
    rig.rpc("schedule.create", {"title": "on", "when": {"kind": "cron", "expr": DAILY}, "spawn": {"kind": {"codex": {}}, "cwd": R + "/proj", "initialPrompt": "say hello"}})
    rig.serve()
    rig.update()
    rig.start_app()
    wait(lambda: sid in rig.rows(), 40, "Odin lists it")
    wait(lambda: not rig.engine_up(), 60)
    wait(lambda: not rig.schedules1()["on"]["enabled"], 60)
    t = rig.pane("dt00000000000000b1", title="From Odin")
    wait(lambda: "fake" in rig.text(t.tid)["text"], 15)
    rig.odin_say(t, "two")
    new = [s for s in lines(R + "/fake/starts") if s.get("odin")][-1]
    return {"sid": sid, "conv": conv, "new": "odin-" + t.tid, "new_c": new["conv"], "new_pid": new["pid"], "pid": [s for s in lines(R + "/fake/starts") if s["conv"] == conv][0]["pid"]}


def in_one(rig, P, listed=True):
    rig.back_is_right()
    rig.start_engine()
    S = rig.list1()
    assert set(S) == ({P["sid"], P["new"]} if listed else {P["sid"]}), sorted(S)
    assert rig.schedules1()["on"]["enabled"], "its schedule is on"
    assert alive(P["pid"]) and not alive(P["new_pid"])
    if listed:
        s = rig.resume1(P["new"])
        assert s["conv"] == P["new_c"] and s["had"] == 1, s
    rig.no_double()


def interrupted(rig):
    """Killed at each step, then run again."""
    P = small(rig)
    for n, step in enumerate(("ready", "quit", "stopped", "written", "middle", "swapped")):
        r = rig.go_back(stop_at=step)
        assert r.returncode == -9 or r.returncode == 137, (step, r)
        at = pl(APP, "CFBundleExecutable")
        assert at == {"middle": None, "swapped": "diri"}.get(step, "diri-odin"), (step, at)
        # The copy it left is what a person whose app is gone can still run.
        rig.go_back(script=OD + "/go-back/run.sh" if step in ("middle", "swapped") else "", env={"GO_BACK_COPY": ""})
        rig.back_is_right()
        rig.start_engine()
        S = rig.list1()
        assert set(S) == {P["sid"], P["new"]}, (step, sorted(S))
        assert S[P["new"]]["agentSessionID"] == P["new_c"]
        assert rig.schedules1()["on"]["enabled"], step
        assert alive(P["pid"])
        rig.no_double()
        print("  killed at %-8s then run again: back, 2 sessions, schedule on" % step)
        rig.open_app()
        time.sleep(0.5)
        rig.update()
        rig.start_app()
        wait(lambda: not rig.engine_up(), 60)
        wait(lambda: not rig.schedules1()["on"]["enabled"], 60, "Odin has the schedule again")
    # Left half done, and the person opens the app that is there instead of running it again.
    rig.go_back(stop_at="written")
    rig.start_app()
    wait(lambda: rig.term(P["new"][5:]) is not None, 20, "Odin goes on")
    assert not rig.schedules1()["on"]["enabled"], "its schedule stays Odin's"
    rig.quit_app()
    rig.go_back(stop_at="swapped")
    rig.start_engine()
    assert set(rig.list1()) == {P["sid"], P["new"]} and rig.schedules1()["on"]["enabled"]
    print("  half done and the app opened instead: each of the two works")


def broken(rig):
    """Odin doesn't start at all, or hangs, or never ran."""
    P = small(rig)
    exe = APP + "/Contents/MacOS/diri-odin"
    rig.quit_app()
    daemon = rig.odin_pids("--daemon")
    assert daemon
    # Its daemon has stopped cleanly once; since then it crashes at launch while an old daemon is stuck.
    r = subprocess.run(["/usr/bin/sandbox-exec", "-p", rig.prof, exe, "--daemon-stop", "--force"], env=rig.env, capture_output=True, text=True)
    wait(lambda: not rig.odin_pids(), 15)
    assert os.path.exists(OD + "/hand-back.json"), "left at a clean stop: " + r.stdout + r.stderr
    good = open(exe, "rb").read()

    def swap_exe(src):
        os.unlink(exe)
        shutil.copy(src, exe)
        subprocess.run(["codesign", "--force", "--sign", "-", exe], capture_output=True, check=True)
    open(R + "/crash.c", "w").write("#include <stdlib.h>\nint main(){abort();}\n")
    open(R + "/hang.c", "w").write("#include <unistd.h>\nint main(){for(;;)pause();}\n")
    for n in ("crash", "hang"):
        subprocess.check_call(["clang", "-o", R + "/bin/" + n, R + "/" + n + ".c"])
    swap_exe(R + "/bin/crash")
    r = rig.go_back(script=APP + "/Contents/Resources/go-back-to-diri-1.sh")
    assert "as they were when it last closed" in r.stdout, r.stdout
    in_one(rig, P)
    print("  crashes at launch: back with every session from its last clean stop")

    # Again with one that hangs.
    rig.holder(P["new"], {"op": "kill-tree"})
    time.sleep(1)
    rig.open_app()
    rig.update()
    rig.start_app()
    wait(lambda: not rig.engine_up(), 60)
    wait(lambda: not rig.schedules1()["on"]["enabled"], 60)
    stuck = rig.odin_pids("--daemon")[0]
    # Somebody else's daemon, on its own socket: going back never touches it.
    os.makedirs(R + "/else", exist_ok=True)
    open(R + "/else.c", "w").write("""#include <sys/socket.h>
#include <sys/un.h>
#include <string.h>
#include <unistd.h>
int main(int c,char**v){struct sockaddr_un a={.sun_family=AF_UNIX};strcpy(a.sun_path,v[3]);int s=socket(AF_UNIX,SOCK_STREAM,0);if(bind(s,(void*)&a,sizeof a)||listen(s,1))return 1;for(;;)pause();}
""")
    subprocess.check_call(["clang", "-o", R + "/else/diri-odin", R + "/else.c"])
    other = rig.run([R + "/else/diri-odin", "--daemon", "--sock", R + "/else/d.sock"], "else.log")
    wait(lambda: os.path.exists(R + "/else/d.sock"), 10)
    for p in rig.gui():
        os.kill(p, signal.SIGKILL)
    swap_exe(R + "/bin/hang")
    t0 = time.time()
    rig.go_back(timeout=200)
    assert not alive(stuck), "its daemon is gone too"
    assert other.poll() is None, "another daemon was stopped"
    other.kill()
    other.wait()
    rig.back_is_right()
    rig.start_engine()
    assert set(rig.list1()) == {P["sid"], P["new"]} and rig.schedules1()["on"]["enabled"] and alive(P["pid"])
    rig.no_double()
    print("  hangs at launch, its old daemon still up: back in %.0f s" % (time.time() - t0))

    # Never ran: it took nothing.
    rig.open_app()
    rig.update()
    shutil.rmtree(OD)
    os.makedirs(OD, 0o700)
    swap_exe(R + "/bin/crash")
    rig.stop_engine()
    rig.go_back()
    rig.back_is_right()
    rig.start_engine()
    assert set(rig.list1()) == {P["sid"], P["new"]} and rig.schedules1()["on"]["enabled"]
    print("  never ran: back, nothing changed")


def download(rig):
    """No Diri 1.0 left on the disk; no connection; no room."""
    P = small(rig)
    L_ = lambda: sorted(os.listdir(APPS))
    shutil.rmtree(PREV)
    with_one = [e for e in os.listdir(R + "/feed")]
    r = rig.go_back(env={"GO_BACK_FEED": "https://localhost:1/appcast.json"}, ok=False)
    assert r.returncode == 1 and open(OD + "/go-back/status").read() == "failed offline\n", r.stdout + r.stderr
    assert rig.gui() and rig.up_again() and alive(P["new_pid"]) and L_() == ["diri.app"], "offline: Odin is untouched and still open"
    print("  offline: %r; Odin still open" % r.stderr.strip())
    subprocess.check_call(["ditto", "-c", "-k", "--keepParent", rig.one, R + "/feed/diri-0.12.0-universal.zip"])
    row = lambda v, f: {"version": v, "url": "https://%s/%s" % (rig.host, f), "size": 1, "sha256": sha(R + "/feed/diri-0.12.0-universal.zip"), "minimum_system_version": "15.0"}
    feed = lambda s=None: json.dump({"feed_version": 1, "releases": [dict(row("0.12.0", "diri-0.12.0-universal.zip"), **(s or {})), row("0.11.6", "old.zip"), row("2.0.0", "two.zip")]}, open(R + "/feed/appcast.json", "w"))
    feed({"sha256": "0" * 64})
    r = rig.go_back(ok=False)
    assert r.returncode == 1 and "damaged" in r.stderr and rig.gui() and L_() == ["diri.app"], r.stderr
    feed()
    # No room next to the app.
    subprocess.check_call(["hdiutil", "create", "-quiet", "-size", "60m", "-fs", "APFS", "-volname", "gbk", R + "/tiny.dmg"])
    os.makedirs(OD + "/go-back", exist_ok=True)
    tiny = OD + "/go-back/get"
    r = None
    os.makedirs(tiny, exist_ok=True)
    subprocess.check_call(["hdiutil", "attach", "-quiet", "-nobrowse", "-noautoopen", "-mountpoint", tiny, R + "/tiny.dmg"])
    try:
        r = rig.go_back(ok=False)
    finally:
        subprocess.check_call(["hdiutil", "detach", "-quiet", "-force", tiny])
    assert r.returncode == 1 and rig.gui() and alive(P["new_pid"]) and L_() == ["diri.app"], r.stdout + r.stderr
    print("  damaged download and no room: %r; Odin still open" % r.stderr.strip().split("\n")[-1])
    rig.go_back()
    in_one(rig, P)
    print("  downloaded 0.12.0 (not 2.0.0 or 0.11.6) and went back")


def main():
    global REHEARSE
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    only = sys.argv[sys.argv.index("--only") + 1] if "--only" in sys.argv else None
    if only:
        args.remove(only)
    one, package = (os.path.abspath(a) for a in args)
    src = subprocess.check_output([HERE + "/diri1_updater_src.sh"], text=True).strip()
    build = "/private/tmp/gbk-harness"
    os.makedirs(build + "/src", exist_ok=True)
    shutil.copy(HERE + "/cutover_rehearsal/main.rs", build + "/src/main.rs")
    shutil.copy(src + "/diri/rust-toolchain.toml", build)
    open(build + "/Cargo.toml", "w").write('[package]\nname = "rehearse"\nversion = "0.0.0"\nedition = "2024"\n[dependencies]\ndiri-updater = { path = "%s/diri/crates/diri-updater" }\n[workspace]\n' % src)
    subprocess.check_call(["cargo", "build", "--quiet"], cwd=build, env=dict(os.environ, CARGO_TARGET_DIR=build + "/target"))
    REHEARSE = build + "/target/debug/rehearse"
    for f in (trip, interrupted, broken, download):
        if only and f.__name__ != only:
            continue
        rig = Rig(one, package)
        shutil.copy(package + "/go-back-to-diri-1.sh", R)
        print(f.__name__, flush=True)
        done = False
        try:
            f(rig)
            done = True
            print("  ok", flush=True)
        finally:
            rig.cleanup()
            if "--keep" not in sys.argv and done:
                shutil.rmtree(R, ignore_errors=True)


if __name__ == "__main__":
    main()
