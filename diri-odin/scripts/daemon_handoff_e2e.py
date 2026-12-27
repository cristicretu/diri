#!/usr/bin/env python3
"""End-to-end checks that agents outlive the app and daemon upgrades.

Runs scratch daemons (own --sock/--state/HOME) with fake `claude` and `codex` executables, so it
never touches ~/.diri-odin or a real account. Each fake agent pauses at markers so the harness can
act at exact points: app gone mid-stream, upgrade with half a JSON line in the pipe, upgrade with a
tool step in flight, upgrade while a question waits for an answer.

Every disrupted run is compared with an undisturbed control run of the same script: the final
message text and steps must match exactly.

usage: daemon_handoff_e2e.py BIN_A BIN_B [--rounds N] [--only NAME] [--legacy OLD_BIN] [--root DIR]
BIN_A and BIN_B must be two different builds (different `--handoff-caps` build ids).
"""

import json
import os
import select
import shutil
import signal
import socket
import subprocess
import sys
import time

FAKE_CLAUDE = r'''#!/usr/bin/env python3
import json, os, sys, time
D = os.environ["FAKE_DIR"]
args = sys.argv[1:]
if "--input-format" not in args:  # title job
    print("Fake title"); sys.exit(0)
first = sys.stdin.readline()
while '"control_request"' in first[:40]: first = sys.stdin.readline()  # Diri's own requests can come before the message
open(os.path.join(D, "agent.pid"), "w").write(str(os.getpid()))
def out(o, raw=None):
    sys.stdout.write(raw if raw is not None else json.dumps(o, separators=(",", ":")) + "\n"); sys.stdout.flush()
def delta(t):
    out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": t}}})
def mark(n, wait=True):
    open(os.path.join(D, "m%d" % n), "w").close()
    if not wait: return
    t0 = time.time()
    while not os.path.exists(os.path.join(D, "g%d" % n)):
        if time.time() - t0 > 60: sys.exit(3)
        time.sleep(0.01)
out({"type": "system", "subtype": "init", "session_id": "sess-e2e"})
if "SCEN_QUIT" in first:
    for i in range(10): delta("w%d " % i)
    mark(1)
    for i in range(10, 30): delta("w%d " % i); time.sleep(0.005)
    mark(2)
    for i in range(30, 40): delta("w%d " % i)
    out({"type": "result", "subtype": "success", "is_error": False, "result": "", "session_id": "sess-e2e"})
elif "SCEN_UPGRADE" in first:
    out({"type": "stream_event", "event": {"type": "message_start"}})
    delta("Hello "); delta("wor")
    line = json.dumps({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "ld"}}}, separators=(",", ":")) + "\n"
    out(None, line[:25])  # half a line sits in the daemon's buffer across the exec
    time.sleep(0.2)
    mark(1)
    out(None, line[25:])
    out({"type": "stream_event", "event": {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "toolu_9", "name": "Bash", "input": {}}}})
    mark(2)  # tool step in flight
    out({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_9", "name": "Bash", "input": {"command": "ls -la"}}]}, "session_id": "sess-e2e"})
    out({"type": "control_request", "request_id": "req-up", "request": {"subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": {"questions": [{"question": "Pick a color?", "header": "Color", "options": [{"label": "Red", "description": "Warm"}, {"label": "Blue", "description": "Cool"}], "multiSelect": False}]}, "tool_use_id": "toolu_q"}})
    mark(3, wait=False)  # question pending; the answer on stdin releases it
    ans = sys.stdin.readline()
    while ans and '"req-up"' not in ans: ans = sys.stdin.readline()  # the daemon asks things of its own too
    open(os.path.join(D, "answer.json"), "w").write(ans)
    picked = "none"
    try:
        picked = json.loads(ans)["response"]["response"]["updatedInput"]["answers"]["Pick a color?"]
    except Exception:
        pass
    out({"type": "stream_event", "event": {"type": "message_start"}})
    for w in ["Answer: ", picked, " done."]: delta(w)
    out({"type": "result", "subtype": "success", "is_error": False, "result": "", "session_id": "sess-e2e"})
else:  # SCEN_SLOW: long stream for stop / exec-failure checks
    for i in range(5): delta("s%d " % i)
    mark(1)
    for i in range(5, 15): delta("s%d " % i)
    out({"type": "result", "subtype": "success", "is_error": False, "result": "", "session_id": "sess-e2e"})
'''

FAKE_CODEX = r'''#!/usr/bin/env python3
import json, os, sys, time
D = os.environ["FAKE_DIR"]
open(os.path.join(D, "agent.pid"), "w").write(str(os.getpid()))
def out(o, raw=None):
    sys.stdout.write(raw if raw is not None else json.dumps(o, separators=(",", ":")) + "\n"); sys.stdout.flush()
def mark(n, wait=True):
    open(os.path.join(D, "m%d" % n), "w").close()
    if not wait: return
    t0 = time.time()
    while not os.path.exists(os.path.join(D, "g%d" % n)):
        if time.time() - t0 > 60: sys.exit(3)
        time.sleep(0.01)
out({"type": "thread.started", "thread_id": "thr-e2e"})
out({"type": "turn.started"})
out({"type": "item.completed", "item": {"id": "item_0", "type": "reasoning", "text": "Looking at the files"}})
out({"type": "item.started", "item": {"id": "item_1", "type": "command_execution", "command": "ls", "status": "in_progress"}})
line = json.dumps({"type": "item.completed", "item": {"id": "item_1", "type": "command_execution", "command": "ls", "aggregated_output": "a\nb", "exit_code": 0, "status": "completed"}}, separators=(",", ":")) + "\n"
out(None, line[:30])
time.sleep(0.2)
mark(1)
out(None, line[30:])
mark(2)
out({"type": "item.completed", "item": {"id": "item_2", "type": "agent_message", "text": "Two files: a and b."}})
out({"type": "turn.completed", "usage": {"input_tokens": 10, "output_tokens": 5}})
'''

FAKE_AGY = r'''#!/usr/bin/env python3
import json, os, sys, time
if len(sys.argv) > 1 and sys.argv[1] == "models":
    print("gemini-3-pro-high\tGemini 3 Pro"); sys.exit(0)
D = os.environ["FAKE_DIR"]
open(os.path.join(D, "agent.pid"), "w").write(str(os.getpid()))
def out(o): sys.stdout.write(json.dumps(o, separators=(",", ":")) + "\n"); sys.stdout.flush()
out({"type": "init", "session_id": "gem-e2e"})
out({"type": "message", "role": "assistant", "content": "part one ", "delta": True})
open(os.path.join(D, "m1"), "w").close()
t0 = time.time()
while not os.path.exists(os.path.join(D, "g1")):
    if time.time() - t0 > 60: sys.exit(3)
    time.sleep(0.01)
out({"type": "message", "role": "assistant", "content": "part two", "delta": True})
out({"type": "result", "status": "success"})
'''



def now_ms():
    return int(time.time() * 1000)


class Client:
    """A minimal app: applies state / delta / replace_text the way the app's client does."""

    def __init__(self, sock_path):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(sock_path)
        self.s.setblocking(False)
        self.buf = bytearray()  # bytes would be copied whole on every read
        self.closed = False
        self.texts = {}  # (thread_id, msg_idx) -> text as the app would show it
        self.state = None
        self.events = []

    def send(self, obj):
        self.s.setblocking(True)  # a long line is more than the socket takes at once
        self.s.sendall((json.dumps(obj) + "\n").encode())
        self.s.setblocking(False)

    def pump(self, timeout=0.05):
        end = time.time() + timeout
        while True:
            try:
                chunk = self.s.recv(1 << 20)
                if not chunk:
                    self.closed = True
                    return
                self.buf += chunk
            except BlockingIOError:
                left = end - time.time()
                if left <= 0:
                    break
                # Wait on the socket, not the clock: a big state comes 8 KB at a time, and a nap
                # after each would be most of the time measured.
                select.select([self.s], [], [], left)
        while b"\n" in self.buf:
            line, self.buf = self.buf.split(b"\n", 1)
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            self.apply(ev)

    def apply(self, ev):
        self.events.append(ev)
        kind = ev.get("ev")
        if kind == "state":
            self.state = ev["state"]
            for th in self.state.get("threads", []):
                for i, m in enumerate(th.get("messages", [])):
                    self.texts[(th["id"], i)] = m.get("text", "")
        elif kind == "delta":
            k = (ev["thread_id"], ev["msg_idx"])
            self.texts[k] = self.texts.get(k, "") + ev.get("text", "")
        elif kind == "replace_text":
            self.texts[(ev["thread_id"], ev["msg_idx"])] = ev.get("text", "")

    def wait(self, pred, timeout=15, what="condition"):
        end = time.time() + timeout
        while time.time() < end:
            self.pump(0.02)
            r = pred()
            if r:
                return r
            if self.closed:
                raise AssertionError("daemon closed the connection while waiting for " + what)
        raise AssertionError("timed out waiting for " + what)

    def thread(self, tid):
        for th in (self.state or {}).get("threads", []):
            if th["id"] == tid:
                return th
        return None

    def close(self):
        self.s.close()



def refuse_real_daemon(*paths):
    """Scratch only: never the real ~/.diri-odin (the passwd home, whatever HOME says)."""
    import pwd
    real = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, ".diri-odin")
    for p in paths:
        rp = os.path.realpath(p)
        assert rp != real and not rp.startswith(real + os.sep), "refusing to run against the real daemon: %s" % p

class Env:
    def __init__(self, root, name, bins):
        self.root = os.path.join(root, name)
        shutil.rmtree(self.root, ignore_errors=True)
        self.home = os.path.join(self.root, "h")
        self.fake = os.path.join(self.root, "m")
        os.makedirs(os.path.join(self.home, ".local", "bin"))
        os.makedirs(self.fake)
        self.work = os.path.join(self.root, "w")
        os.makedirs(self.work)
        for name_, body in (("claude", FAKE_CLAUDE), ("codex", FAKE_CODEX), ("agy", FAKE_AGY)):
            p = os.path.join(self.home, ".local", "bin", name_)
            open(p, "w").write(body)
            os.chmod(p, 0o755)
        self.sock = os.path.join(self.root, "d.sock")
        self.state = os.path.join(self.root, "state.json")
        self.log = open(os.path.join(self.root, "daemon.log"), "ab")
        # Only the fake agents: with the caller's PATH the daemon found the real `claude` first, and with
        # its environment, the real account.
        self.env = {"HOME": self.home, "PATH": os.path.join(self.home, ".local", "bin") + ":/usr/bin:/bin:/usr/sbin:/sbin",
                    "SHELL": "/bin/sh", "TMPDIR": os.environ.get("TMPDIR", "/tmp"), "FAKE_DIR": self.fake, "DIRI_DAEMON_NO_REHOME": "1"}
        refuse_real_daemon(self.sock, self.state, self.home)
        self.bins = bins
        self.proc = None

    def seed_big_state(self, threads=120):
        """A state file the size of a long-used install (~700 KB): the daemon sends all of it to
        every new connection, which once starved the CLI's answer timeout."""
        body = "lorem ipsum dolor sit amet " * 200
        st = {"version": 1, "groups": [], "threads": [
            {"id": "t-old-%d" % i, "group_idx": 0, "title": "old %d" % i, "model_id": "claude-opus-5-5",
             "updated_at": 1700000000 + i,
             "messages": [{"from_user": True, "text": "q %d" % i}, {"from_user": False, "text": body}]}
            for i in range(threads)]}
        json.dump(st, open(self.state, "w"))

    def start(self, binary):
        self.proc = subprocess.Popen(
            [binary, "--daemon", "--sock", self.sock, "--state", self.state],
            env=self.env, stdout=self.log, stderr=self.log, start_new_session=True)
        end = time.time() + 10
        while time.time() < end:
            try:
                s = socket.socket(socket.AF_UNIX)
                s.connect(self.sock)
                s.close()
                return
            except OSError:
                time.sleep(0.02)
        raise AssertionError("daemon did not start")

    def cli(self, binary, *args):
        r = subprocess.run([binary, *args, "--sock", self.sock, "--state", self.state],
                           env=self.env, capture_output=True, text=True, timeout=60)
        return r.returncode, r.stdout + r.stderr

    def marker(self, n, timeout=20):
        p = os.path.join(self.fake, "m%d" % n)
        end = time.time() + timeout
        while not os.path.exists(p):
            if time.time() > end:
                raise AssertionError("agent never reached marker %d" % n)
            time.sleep(0.01)

    def marker_pumping(self, n, c, timeout=20):
        """marker() while the client keeps reading, like a real app."""
        p = os.path.join(self.fake, "m%d" % n)
        end = time.time() + timeout
        while not os.path.exists(p):
            if time.time() > end:
                raise AssertionError("agent never reached marker %d" % n)
            c.pump(0.02)

    def go(self, n):
        open(os.path.join(self.fake, "g%d" % n), "w").close()

    def agent_pid(self):
        return int(open(os.path.join(self.fake, "agent.pid")).read())

    def disk_running(self, tid):
        try:
            st = json.load(open(self.state))
        except (OSError, ValueError):
            return None
        for th in st.get("threads", []):
            if th["id"] == tid:
                return th.get("running")
        return None

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.cli(self.bins[0], "--daemon-stop", "--force")
            try:
                self.proc.wait(5)
            except subprocess.TimeoutExpired:
                os.killpg(self.proc.pid, signal.SIGKILL)
        self.log.close()


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def send_prompt(c, tid, prompt, model="", cwd=""):
    c.send({"op": "send", "thread_id": tid, "prompt": prompt, "model_id": model, "cwd": cwd, "group_idx": 0})


def final_message(c, tid):
    th = c.thread(tid)
    return th["messages"][-1]


def wait_done(c, tid, timeout=20):
    c.wait(lambda: any(e.get("ev") == "done" and e.get("thread_id") == tid for e in c.events), timeout, "done")
    c.send({"op": "get_state"})
    c.events.clear()
    c.wait(lambda: any(e.get("ev") == "state" for e in c.events), 5, "state")


def thread_id_for(c, prompt):
    def find():
        for th in (c.state or {}).get("threads", []):
            if th["messages"] and prompt in th["messages"][0].get("text", ""):
                return th["id"]
        return None
    return c.wait(find, 10, "thread for prompt")


# ── Scenarios. Each returns (text, steps) of the final assistant message. ──

def run_claude_upgrade(env, disrupt):
    a, b = env.bins
    env.start(a)
    c = Client(env.sock)
    daemon_pid = env.proc.pid
    send_prompt(c, "", "SCEN_UPGRADE please", cwd=env.work)
    tid = thread_id_for(c, "SCEN_UPGRADE")
    upgrades = 0
    for n, target in ((1, b), (2, a), (3, b)):
        env.marker(n)
        if n == 3:
            c.wait(lambda: (c.thread(tid) or {}).get("pending_ask"), 10, "pending question")
        if disrupt:
            apid = env.agent_pid()
            assert env.disk_running(tid) is True, "state.json says running mid-turn"
            rc, out = env.cli(target, "--daemon-upgrade")
            assert rc == 0, "upgrade %d failed: %s" % (n, out)
            upgrades += 1
            c.wait(lambda: sum(1 for e in c.events if e.get("ev") == "daemon_upgraded") >= upgrades, 10, "daemon_upgraded")
            assert env.proc.poll() is None and env.proc.pid == daemon_pid, "daemon kept its pid"
            assert alive(apid) and env.agent_pid() == apid, "agent kept running"
            rc, out = env.cli(target, "--daemon-status")
            assert rc == 0 and str(apid) in out and "claude" in out, "status lists the agent: " + out
            if n == 3:
                c.send({"op": "get_state"})
                c.wait(lambda: (c.thread(tid) or {}).get("pending_ask", {}).get("id") == "req-up", 5, "question survived upgrade")
        if n < 3:
            env.go(n)
    c.send({"op": "ask_answer", "thread_id": tid, "id": "req-up", "answers": ["Blue"]})
    wait_done(c, tid)
    m = final_message(c, tid)
    assert not c.closed, "app connection survived every upgrade"
    assert c.texts.get((tid, len(c.thread(tid)["messages"]) - 1)) == m["text"], "live text matches daemon"
    assert env.disk_running(tid) is False
    c.close()
    return m["text"], m.get("steps", [])


def run_codex_upgrade(env, disrupt):
    a, b = env.bins
    env.start(a)
    c = Client(env.sock)
    send_prompt(c, "", "SCEN_CODEX list files", model="gpt-5-codex", cwd=env.work)
    tid = thread_id_for(c, "SCEN_CODEX")
    env.marker(1)
    if disrupt:
        apid = env.agent_pid()
        rc, out = env.cli(b, "--daemon-upgrade")
        assert rc == 0, out
        assert alive(apid)
    env.go(1)
    env.marker(2)
    if disrupt:
        rc, out = env.cli(a, "--daemon-upgrade")
        assert rc == 0, out
    env.go(2)
    wait_done(c, tid)
    assert not c.closed
    m = final_message(c, tid)
    c.close()
    return m["text"], m.get("steps", [])


def run_app_quit(env, disrupt, prompt="SCEN_QUIT go", model=""):
    a, _ = env.bins
    env.start(a)
    c = Client(env.sock)
    send_prompt(c, "", prompt, model=model, cwd=env.work)
    tid = thread_id_for(c, prompt.split()[0])
    env.marker(1)
    if disrupt:
        assert env.disk_running(tid) is True, "state.json says running mid-turn"
        c.close()  # the app quits / is killed / crashes: the daemon only sees the socket close
        env.go(1)
        env.marker(2)  # agent produced 20 more chunks with no app attached
        time.sleep(0.1)
        c = Client(env.sock)  # app reopens
        c.send({"op": "get_state"})
        c.wait(lambda: c.thread(tid) is not None, 5, "state after reopen")
        th = c.thread(tid)
        assert th["running"] is True, "reopened app sees the run live"
        if "SCEN_QUIT" in prompt:
            assert "w29 " in th["messages"][-1]["text"], "output from while the app was closed is there"
    else:
        env.go(1)
        env.marker(2)
    env.go(2)
    wait_done(c, tid)
    m = final_message(c, tid)
    if disrupt:
        assert c.texts.get((tid, len(c.thread(tid)["messages"]) - 1)) == m["text"], "live text matches daemon"
    c.close()
    return m["text"], m.get("steps", [])


def run_codex_app_quit(env, disrupt):
    return run_app_quit(env, disrupt, prompt="SCEN_CODEXQ list", model="gpt-5-codex")


def run_exec_failure(env, disrupt):
    a, _ = env.bins
    env.start(a)
    c = Client(env.sock)
    send_prompt(c, "", "SCEN_SLOW go", cwd=env.work)
    tid = thread_id_for(c, "SCEN_SLOW")
    env.marker(1)
    if disrupt:
        apid = env.agent_pid()
        bad = os.path.join(env.root, "not-diri")
        open(bad, "w").write("#!/bin/sh\nexit 1\n")
        os.chmod(bad, 0o755)
        for exe in ("/nonexistent/diri-odin", bad):
            c.send({"op": "daemon_upgrade", "exe": exe})
            r = c.wait(lambda: next((e for e in c.events if e.get("ev") == "daemon_upgrade"), None), 15, "upgrade reply")
            c.events.remove(r)
            assert r["ok"] is False and r["error"], r
            assert alive(apid) and env.proc.poll() is None
    env.go(1)
    wait_done(c, tid)
    m = final_message(c, tid)
    c.close()
    return m["text"], m.get("steps", [])


def run_stop_refusal(env, disrupt):
    a, _ = env.bins
    env.start(a)
    c = Client(env.sock)
    send_prompt(c, "", "SCEN_SLOW go", cwd=env.work)
    tid = thread_id_for(c, "SCEN_SLOW")
    env.marker(1)
    apid = env.agent_pid()
    if disrupt:
        rc, out = env.cli(a, "--daemon-stop")
        assert rc == 1 and str(apid) in out and "claude" in out, "stop refused and listed: %d %s" % (rc, out)
        c.send({"op": "shutdown"})  # an old install script's stop: also refused
        r = c.wait(lambda: next((e for e in c.events if e.get("ev") == "shutdown"), None), 5, "shutdown reply")
        assert r["ok"] is False
        time.sleep(0.2)
        assert alive(apid) and env.proc.poll() is None, "agent and daemon still running"
        rc, out = env.cli(a, "--daemon-stop", "--force")
        assert rc == 0, out
        env.proc.wait(5)
        end = time.time() + 5
        while alive(apid) and time.time() < end:
            time.sleep(0.05)
        assert not alive(apid), "forced stop ends the agent"
        return "stopped", []
    env.go(1)
    wait_done(c, tid)
    rc, out = env.cli(a, "--daemon-stop")
    assert rc == 0, "idle stop works: " + out
    env.proc.wait(5)
    return "stopped", []


def run_legacy(env, disrupt, legacy_bin):
    """A daemon from before handoff: --daemon-upgrade must not stop it while agents run."""
    a, _ = env.bins
    env.start(legacy_bin)
    c = Client(env.sock)
    send_prompt(c, "", "SCEN_SLOW go", cwd=env.work)
    tid = thread_id_for(c, "SCEN_SLOW")
    env.marker(1)
    apid = env.agent_pid()
    rc, out = env.cli(a, "--daemon-upgrade")
    assert rc == 2 and "too old" in out, "%d %s" % (rc, out)
    assert alive(apid)
    p = subprocess.Popen([a, "--daemon-upgrade", "--wait", "--sock", env.sock, "--state", env.state],
                         env=env.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    time.sleep(1.0)
    assert p.poll() is None and alive(apid), "--wait waits for the agent"
    env.go(1)
    wait_done(c, tid)
    out, _ = p.communicate(timeout=30)
    assert p.returncode == 0 and "Replaced" in out, out
    rc, out = env.cli(a, "--daemon-status")
    assert rc == 0, out
    env.proc = None  # the replacement daemon is detached; stop it through the socket
    env.cli(a, "--daemon-stop", "--force")
    return "ok", []


def run_hello_upgrade(env, disrupt):
    """A newer app installed over the daemon's own binary upgrades it when it connects."""
    a, b = env.bins
    installed = os.path.join(env.root, "app-bin")
    shutil.copy(a, installed)
    env.start(installed)
    c = Client(env.sock)
    send_prompt(c, "", "SCEN_SLOW go", cwd=env.work)
    tid = thread_id_for(c, "SCEN_SLOW")
    env.marker(1)
    if disrupt:
        apid = env.agent_pid()
        new_build = subprocess.run([b, "--handoff-caps"], capture_output=True, text=True).stdout.split()[2]
        # A dev build elsewhere must not trigger it.
        c.send({"op": "hello", "build": new_build, "exe": b})
        c.pump(0.5)
        assert not any(e.get("ev") == "daemon_upgraded" for e in c.events), "app at another path left it alone"
        os.remove(installed)  # install = new file at the same path (never overwrite a running binary)
        shutil.copy(b, installed)
        app = Client(env.sock)
        app.send({"op": "get_state"})
        app.send({"op": "hello", "build": new_build, "exe": os.path.realpath(installed)})
        r = app.wait(lambda: next((e for e in app.events if e.get("ev") == "daemon_upgraded"), None), 15, "auto upgrade")
        assert r["build"] == new_build and r["agents"] == 1, r
        assert alive(apid) and env.proc.poll() is None
        app.close()
    env.go(1)
    wait_done(c, tid)
    m = final_message(c, tid)
    c.close()
    return m["text"], m.get("steps", [])


def caps_build(binary):
    return subprocess.run([binary, "--handoff-caps"], capture_output=True, text=True).stdout.split()[2]


def run_install_sequence(env, disrupt):
    """The owner's install on 2026-12-08: a Gemini chat running, a big state file, the app quits,
    the bundle is swapped, `--daemon-upgrade` runs, the app reopens. Every step must keep the
    agent, and nothing may ever take the "replace" path while it runs."""
    a, b = env.bins
    installed = os.path.join(env.root, "app-bin")
    shutil.copy(a, installed)
    env.seed_big_state()
    env.start(installed)
    daemon_pid = env.proc.pid
    app = Client(env.sock)
    app.send({"op": "hello", "build": caps_build(a), "exe": os.path.realpath(installed)})
    tid = "t-1796730000-c1e2e"
    send_prompt(app, tid, "INSTALL_SEQ go", model="gemini-3-pro-high", cwd=env.work)
    env.marker_pumping(1, app)
    apid = env.agent_pid()
    if disrupt:
        app.close()  # install.sh quits the app
        for nxt in (b, a, b):  # N -> N+1 -> N+2 (builds alternate; each is a different build)
            os.remove(installed)
            shutil.copy(nxt, installed)
            rc, out = env.cli(installed, "--daemon-upgrade")
            assert rc == 0 and "now runs build " + caps_build(nxt) in out, "upgrade execs in place: %d %s" % (rc, out)
            assert "Replaced" not in out and "too old" not in out, out
            assert env.proc.poll() is None and alive(apid), "same daemon process, agent alive"
            rc, out = env.cli(installed, "--daemon-status")
            assert rc == 0 and str(apid) in out and "gemini" in out, "status lists the adopted agent: " + out
            rc, out = env.cli(installed, "--daemon-stop")
            assert rc == 1 and alive(apid), "stop refused while it runs: " + out
        app = Client(env.sock)  # install.sh reopens the app: same build now, nothing to do
        app.send({"op": "get_state"})
        app.send({"op": "hello", "build": caps_build(b), "exe": os.path.realpath(installed)})
        app.pump(0.5)
        assert not any(e.get("ev") == "daemon_upgraded" for e in app.events)
        assert env.proc.pid == daemon_pid and alive(apid)
        assert env.disk_running(tid) is True, "the record is on disk, marked running"
    env.go(1)
    wait_done(app, tid)
    m = final_message(app, tid)
    app.close()
    return m["text"], m.get("steps", [])


def run_stalled_client(env, disrupt):
    """A connection that never reads while state broadcasts fill its socket: the daemon drops it
    and keeps serving (it used to index a removed client and crash, taking the agents' pipes)."""
    a, _ = env.bins
    env.seed_big_state()
    env.start(a)
    stalled = []
    if disrupt:
        for _ in range(3):
            s_ = socket.socket(socket.AF_UNIX)
            s_.connect(env.sock)
            s_.send(b'{"op":"get_state"}\n{"op":"get_state"}\n{"op":"get_state"}\n')
            stalled.append(s_)
    c = Client(env.sock)
    send_prompt(c, "", "SCEN_SLOW go", cwd=env.work)
    tid = thread_id_for(c, "SCEN_SLOW")
    env.marker_pumping(1, c)
    for _ in range(4):
        c.send({"op": "set_thread_flags", "thread_id": tid, "pinned": True})
        c.pump(0.3)
    assert env.proc.poll() is None, "daemon still running"
    env.go(1)
    wait_done(c, tid)
    m = final_message(c, tid)
    for s_ in stalled:
        s_.close()
    c.close()
    return m["text"], m.get("steps", [])


def run_closed_survives_upgrade(env, disrupt):
    """A closed session can be reopened (⌘⇧T) after the daemon switched builds."""
    a, b = env.bins
    env.start(a)
    c = Client(env.sock)
    send_prompt(c, "", "SCEN_QUIT go", cwd=env.work)
    tid = thread_id_for(c, "SCEN_QUIT")
    env.marker(1)
    env.go(1)
    env.marker(2)
    env.go(2)
    wait_done(c, tid)
    want = final_message(c, tid)
    c.send({"op": "delete_thread", "thread_id": tid})
    c.wait(lambda: c.thread(tid) is None, 5, "thread closed")
    if disrupt:
        c.send({"op": "daemon_upgrade", "exe": b})
        c.wait(lambda: any(e.get("ev") == "daemon_upgraded" for e in c.events), 15, "upgraded")
    c.send({"op": "restore_closed"})
    c.wait(lambda: c.thread(tid) is not None, 5, "thread reopened")
    m = final_message(c, tid)
    assert m["text"] == want["text"], "reopened with its messages"
    c.close()
    return m["text"], m.get("steps", [])


INSTALL_SH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "install.sh")


def install_with_script(env, new_bin, dest):
    bundle = os.path.join(env.root, "new.app")
    shutil.rmtree(bundle, ignore_errors=True)
    os.makedirs(os.path.join(bundle, "Contents", "MacOS"))
    shutil.copy(new_bin, os.path.join(bundle, "Contents", "MacOS", "diri-odin"))
    e = dict(env.env, DIRI_INSTALL_DEST=dest, DIRI_INSTALL_NO_GUI="1", DIRI_INSTALL_SKIP_BUILD="1",
             DIRI_INSTALL_BUNDLE=bundle, DIRI_DAEMON_ARGS="--sock %s --state %s" % (env.sock, env.state))
    r = subprocess.run(["bash", INSTALL_SH], env=e, capture_output=True, text=True, timeout=120)
    return r.returncode, r.stdout + r.stderr


def daemon_exe(env):
    c = Client(env.sock)
    c.send({"op": "daemon_status"})
    r = c.wait(lambda: next((e for e in c.events if e.get("ev") == "daemon_status"), None), 10, "status")
    c.close()
    return r["exe"], r["build"]


def run_install_script(env, disrupt):
    """scripts/install.sh with an agent running: the daemon moves to the installed path, keeps
    the agent, and the next install at that path still upgrades in place."""
    a, b = env.bins
    dest = os.path.join(env.root, "Diri Odin.app")
    os.makedirs(os.path.join(dest, "Contents", "MacOS"))
    installed = os.path.join(dest, "Contents", "MacOS", "diri-odin")
    shutil.copy(a, installed)
    env.start(installed)
    c = Client(env.sock)
    send_prompt(c, "", "SCEN_SLOW go", cwd=env.work)
    tid = thread_id_for(c, "SCEN_SLOW")
    env.marker_pumping(1, c)
    apid = env.agent_pid()
    if disrupt:
        for nxt in (b, a):
            rc, out = install_with_script(env, nxt, dest)
            assert rc == 0, "install: %d %s" % (rc, out)
            exe, build = daemon_exe(env)
            assert build == caps_build(nxt) and os.path.realpath(exe) == os.path.realpath(installed), (exe, build, out)
            assert env.proc.poll() is None and alive(apid), "same daemon, agent alive"
            assert not os.path.exists(dest[:-4] + ".installing.app") and not os.path.exists(dest[:-4] + ".replaced.app")
            c.pump(0.1)
    env.go(1)
    wait_done(c, tid)
    m = final_message(c, tid)
    c.close()
    return m["text"], m.get("steps", [])


def run_install_script_legacy(env, legacy_bin):
    """install.sh over a daemon that can't hand over, with an agent running: changes nothing."""
    a, _ = env.bins
    dest = os.path.join(env.root, "Diri Odin.app")
    os.makedirs(os.path.join(dest, "Contents", "MacOS"))
    installed = os.path.join(dest, "Contents", "MacOS", "diri-odin")
    shutil.copy(legacy_bin, installed)
    before = open(installed, "rb").read()
    env.start(installed)
    c = Client(env.sock)
    send_prompt(c, "", "SCEN_SLOW go", cwd=env.work)
    tid = thread_id_for(c, "SCEN_SLOW")
    env.marker_pumping(1, c)
    apid = env.agent_pid()
    rc, out = install_with_script(env, a, dest)
    assert rc == 2 and "Nothing was installed" in out, "%d %s" % (rc, out)
    assert open(installed, "rb").read() == before, "installed bundle untouched"
    assert not os.path.exists(dest[:-4] + ".installing.app")
    assert env.proc.poll() is None and alive(apid)
    env.go(1)
    wait_done(c, tid)
    c.close()


def sparkle_swap(staged, dest):
    """What Sparkle's installer does once the app has quit: one atomic swap of the staged bundle
    with the installed one (renamex_np RENAME_SWAP, so the path is never empty), then the old
    bundle, now at the staging path, is deleted."""
    import ctypes
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renamex_np(staged.encode(), dest.encode(), 0x2) != 0:
        raise OSError(ctypes.get_errno(), "renamex_np")
    shutil.rmtree(staged)


def run_sparkle_update(env, disrupt):
    """A Sparkle update with an agent running: the app quits, Sparkle swaps the bundle, the new
    app opens and its hello makes the daemon exec the new binary (the --daemon-upgrade handoff).
    Same daemon process, agent alive throughout, and the next update works the same way."""
    a, b = env.bins
    dest = os.path.join(env.root, "Diri Odin.app")
    os.makedirs(os.path.join(dest, "Contents", "MacOS"))
    installed = os.path.join(dest, "Contents", "MacOS", "diri-odin")
    shutil.copy(a, installed)
    env.start(installed)
    daemon_pid = env.proc.pid
    app = Client(env.sock)
    app.send({"op": "hello", "build": caps_build(a), "exe": os.path.realpath(installed)})
    send_prompt(app, "", "SCEN_SLOW go", cwd=env.work)
    tid = thread_id_for(app, "SCEN_SLOW")
    env.marker_pumping(1, app)
    apid = env.agent_pid()
    if disrupt:
        for nxt in (b, a):  # two updates in a row
            app.close()  # install on quit / "Restart to update": the app quits first
            staged = os.path.join(env.root, "Installation", "Diri Odin.app")
            os.makedirs(os.path.join(staged, "Contents", "MacOS"))
            shutil.copy(nxt, os.path.join(staged, "Contents", "MacOS", "diri-odin"))
            sparkle_swap(staged, dest)
            assert env.proc.poll() is None and alive(apid), "the swap leaves daemon and agent alone"
            exe, build = daemon_exe(env)
            assert build != caps_build(nxt), "no app yet: the daemon still runs the old build"
            app = Client(env.sock)  # Sparkle reopens the app (or the person does)
            app.send({"op": "get_state"})
            app.send({"op": "hello", "build": caps_build(nxt), "exe": os.path.realpath(installed)})
            r = app.wait(lambda: next((e for e in app.events if e.get("ev") == "daemon_upgraded"), None), 15, "handoff")
            assert r["build"] == caps_build(nxt) and r["agents"] == 1 and r["pid"] == daemon_pid, r
            exe, build = daemon_exe(env)
            assert build == caps_build(nxt) and os.path.realpath(exe) == os.path.realpath(installed), (exe, build)
            assert env.proc.poll() is None and alive(apid), "same daemon process, agent alive"
    env.go(1)
    wait_done(app, tid)
    m = final_message(app, tid)
    app.close()
    return m["text"], m.get("steps", [])


SCENARIOS = {
    "hello_upgrade": run_hello_upgrade,
    "app_quit_claude": run_app_quit,
    "app_quit_codex": run_codex_app_quit,
    "upgrade_claude": run_claude_upgrade,
    "upgrade_codex": run_codex_upgrade,
    "exec_failure": run_exec_failure,
    "stop_refusal": run_stop_refusal,
    "install_sequence": run_install_sequence,
    "stalled_client": run_stalled_client,
    "closed_survives_upgrade": run_closed_survives_upgrade,
    "install_script": run_install_script,
    "sparkle_update": run_sparkle_update,
}


def main():
    args = sys.argv[1:]
    rounds, only, legacy, root = 3, None, None, None
    pos = []
    i = 0
    while i < len(args):
        if args[i] == "--rounds":
            rounds = int(args[i + 1]); i += 2
        elif args[i] == "--only":
            only = args[i + 1]; i += 2
        elif args[i] == "--legacy":
            legacy = args[i + 1]; i += 2
        elif args[i] == "--root":
            root = args[i + 1]; i += 2
        else:
            pos.append(args[i]); i += 1
    if len(pos) != 2:
        print(__doc__)
        return 2
    bins = [os.path.abspath(p) for p in pos]
    root = root or os.path.join(os.environ.get("TMPDIR", "/tmp"), "dh-e2e")
    os.makedirs(root, exist_ok=True)
    failures = 0
    names = [n for n in SCENARIOS if not only or n == only]
    for name in names:
        fn = SCENARIOS[name]
        control_env = Env(root, name + "-c", bins)
        try:
            control = fn(control_env, False)
        finally:
            control_env.stop()
        for r in range(rounds):
            env = Env(root, "%s-%d" % (name, r), bins)
            t0 = time.time()
            try:
                got = fn(env, True)
                if name != "stop_refusal":
                    assert got == control, "differs from undisturbed run:\n  got     %r\n  control %r" % (got, control)
                print("PASS %-16s round %d  (%.1fs)  text=%r steps=%d" % (name, r + 1, time.time() - t0, got[0][:60], len(got[1])))
            except AssertionError as e:
                failures += 1
                print("FAIL %-16s round %d: %s" % (name, r + 1, e))
            finally:
                env.stop()
    if legacy and (not only or only == "legacy"):
        for r in range(rounds):
            env = Env(root, "legacy-%d" % r, bins)
            try:
                run_legacy(env, True, os.path.abspath(legacy))
                print("PASS %-16s round %d" % ("legacy_daemon", r + 1))
                env2 = Env(root, "legacy-install-%d" % r, bins)
                try:
                    run_install_script_legacy(env2, os.path.abspath(legacy))
                    print("PASS %-16s round %d" % ("legacy_install", r + 1))
                finally:
                    env2.stop()
            except AssertionError as e:
                failures += 1
                print("FAIL %-16s round %d: %s" % ("legacy_daemon", r + 1, e))
            finally:
                env.stop()
    print("%d failure(s)" % failures)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
