#!/usr/bin/env python3
"""End-to-end checks that a message never waits for background work, and steering never ends it.

Runs a scratch daemon (own --sock/--state/HOME) with a fake `claude` that speaks the stream-json
frames recorded from Claude Code 2.1.341 (src/live_turns.odin). Its subagents are real child
processes, so "keeps running" is checked by pid. Never touches ~/.diri-odin or an account.

usage: claude_live_turns_e2e.py BIN [--upgrade-to BIN_B] [--only NAME] [--root DIR]
BIN_B must be a different build than BIN; without it the upgrade check is skipped.
"""

import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from daemon_handoff_e2e import Client, alive, refuse_real_daemon  # noqa: E402

# Words in a prompt say what to do: BG-5,6 starts two background subagents of 5 and 6 seconds,
# SLOW-3 writes for 3 seconds, TOOLS-2 runs a 2 second command, HI-x says "reply to x".
FAKE_CLAUDE = r'''#!%s
import json, os, queue, re, subprocess, sys, threading, time
if "--input-format" not in sys.argv:  # title job
    print("Fake title"); sys.exit(0)
open(os.path.join(os.environ["HOME"], "argv.log"), "a").write("%%d %%s\n" %% (os.getpid(), json.dumps(sys.argv[1:])))
msgs, subs, eof, ids, background, suggest = [], [], [False], [0], set(), [False]
lock = threading.Lock()
def out(**o): sys.stdout.write(json.dumps(o, separators=(",", ":")) + "\n"); sys.stdout.flush()
def nid(p): ids[0] += 1; return "%%s_%%06d" %% (p, ids[0])
def ev(**e): out(type="stream_event", event=e, parent_tool_use_id=None)
def delta(t): ev(type="content_block_delta", index=0, delta={"type": "text_delta", "text": t})
def assistant(c, parent=None): out(type="assistant", message={"id": nid("msg"), "type": "message", "role": "assistant", "model": "claude-x", "content": [c], "usage": {"input_tokens": 100, "output_tokens": 1}}, parent_tool_use_id=parent, session_id="sess-live")
def tool_result(tid, text): out(type="user", message={"role": "user", "content": [{"tool_use_id": tid, "type": "tool_result", "content": [{"type": "text", "text": text}]}]}, parent_tool_use_id=None)
def read():
    for l in sys.stdin:
        o = json.loads(l)
        with lock:
            if o["type"] == "user": msgs.append((o.get("uuid", ""), o["message"]["content"][0]["text"], o.get("priority", "next")))
            elif o["type"] == "control_request":
                if o["request"].get("promptSuggestions"): suggest[0] = True
                if o["request"]["subtype"] == "background_tasks": background.add(o["request"].get("tool_use_id"))
                out(type="control_response", response={"subtype": "success", "request_id": o["request_id"], "response": {}})
    eof[0] = True
threading.Thread(target=read, daemon=True).start()
def tasks(): out(type="system", subtype="background_tasks_changed", tasks=[{"task_id": s["task"], "task_type": "local_agent", "description": s["name"]} for s in subs])
def say(t):
    ev(type="message_start", message={"role": "assistant", "content": []}); ev(type="content_block_start", index=0, content_block={"type": "text", "text": ""})
    delta(t); assistant({"type": "text", "text": t}); ev(type="message_stop")
def result(uuids, origin=None, error=None):
    o = dict(type="result", subtype="success", is_error=False, result="", session_id="sess-live", user_message_uuids=uuids, duration_ms=10)
    if origin: o["origin"] = {"kind": origin}
    if error: o["terminal_reason"] = error
    out(**o)
    if suggest[0] and not origin and not error: out(type="prompt_suggestion", suggestion="Go on", session_id="sess-live")
def take():
    with lock: return msgs.pop(0) if msgs else None
def replay(m): out(type="user", message={"role": "user", "content": [{"type": "text", "text": m[1]}]}, parent_tool_use_id=None, uuid=m[0], isReplay=True)
def turn(m):
    uuids = []
    while m:
        out(type="system", subtype="init", session_id="sess-live") if not uuids else None
        replay(m); uuids.append(m[0])
        key, text, _ = m; m = None; said = False
        for c, a in re.findall(r"\b(BG|SLOW|TOOLS|HI)-([\w,]+)", text):
            said = True
            if c == "BG":
                for n in a.split(","):
                    s = {"task": nid("task"), "tool": nid("toolu"), "name": "job " + n, "n": n}
                    ev(type="content_block_start", index=0, content_block={"type": "tool_use", "id": s["tool"], "name": "Agent", "input": {}})
                    assistant({"type": "tool_use", "id": s["tool"], "name": "Agent", "input": {"description": s["name"], "subagent_type": "general-purpose", "prompt": "wait", "run_in_background": True}})
                    s["p"] = subprocess.Popen(["perl", "-e", "sleep " + n]); subs.append(s); tasks()
                    out(type="system", subtype="task_started", task_id=s["task"], tool_use_id=s["tool"], description=s["name"], is_backgrounded=True, task_type="local_agent")
                    tool_result(s["tool"], "Async agent launched successfully.\nagentId: " + s["task"])
                say("started")
            if c == "HI": say("reply to " + a)
            if c == "SLOW":
                ev(type="message_start", message={}); ev(type="content_block_start", index=0, content_block={"type": "text", "text": ""}); delta("slow")
                for k in range(int(a) * 10):
                    time.sleep(.1); delta(" w%%d" %% k)
                    if any(x[2] == "now" for x in msgs): return result(uuids, error="aborted_streaming")
                assistant({"type": "text", "text": "slow"}); ev(type="message_stop")
            if c == "TOOLS":
                tid = nid("toolu")
                ev(type="content_block_start", index=0, content_block={"type": "tool_use", "id": tid, "name": "Bash", "input": {}})
                assistant({"type": "tool_use", "id": tid, "name": "Bash", "input": {"command": "sleep " + a}})
                t0 = time.time()
                while time.time() - t0 < int(a) and tid not in background: time.sleep(.02)
                tool_result(tid, "Command running in background" if tid in background else "ok")
                m = take()  # read at the step boundary, in the same turn
                if m: break
                say("tool finished")
        if not said: say("ok")
    result(uuids)
if "--resume" in sys.argv: result([], origin="task-notification")  # as after a Stop that ended subagents
while True:
    m = take()
    if m: turn(m); continue
    ended = [s for s in subs if s["p"].poll() is not None]
    if ended:
        s = ended[0]; subs.remove(s)
        out(type="system", subtype="task_notification", task_id=s["task"], tool_use_id=s["tool"], status="completed", summary="sub %%s finished" %% s["n"], usage={"duration_ms": int(s["n"]) * 1000})
        tasks(); out(type="system", subtype="init", session_id="sess-live")
        say("noted job " + s["n"]); result([], origin="task-notification"); continue
    if eof[0] and not subs: break
    time.sleep(.01)
''' % sys.executable


class Env:
    """One scratch daemon. `agent` says what stands in for the CLI; a subclass can put a real one there."""

    model = "claude-sonnet-4-5"

    def __init__(self, root, name, binary):
        self.root = os.path.join(root, name)
        shutil.rmtree(self.root, ignore_errors=True)
        self.home, self.work = self.root + "/h", self.root + "/w"
        os.makedirs(self.home + "/.local/bin")
        os.makedirs(self.work)
        self.sock, self.state = self.root + "/d.sock", self.root + "/state.json"
        refuse_real_daemon(self.sock, self.state, self.home)
        self.env = {"HOME": self.home, "PATH": "/usr/bin:/bin", "SHELL": "/bin/sh", "TERM": "dumb", "USER": "t", "DIRI_DAEMON_NO_REHOME": "1"}
        self.install_agent()
        self.bin = binary
        self.start()

    def start(self):
        self.log = open(self.root + "/daemon.log", "ab")
        self.proc = subprocess.Popen([self.bin, "--daemon", "--sock", self.sock, "--state", self.state], env=self.env, stdout=self.log, stderr=self.log, start_new_session=True)
        self.c = self.connect()
        self.tid = ""  # the daemon names the chat the first message starts

    def install_agent(self):
        p = self.home + "/.local/bin/claude"
        open(p, "w").write(FAKE_CLAUDE)
        os.chmod(p, 0o755)

    def connect(self):
        end = time.time() + 10
        while True:
            try:
                return Client(self.sock)
            except OSError:
                if time.time() > end:
                    raise
                time.sleep(0.02)

    # ── the app ──
    def send(self, text, mode=None, model=None):
        o = {"op": "send", "thread_id": self.tid, "prompt": text, "model_id": model or self.model, "cwd": self.work, "group_idx": 0}
        if mode:
            o["mode"] = mode
        self.c.send(o)

    def op(self, op, **k):
        self.wait(lambda: self.th() and self.tid, "the chat")
        self.c.send(dict(op=op, thread_id=self.tid, **k))

    def th(self):
        ths = (self.c.state or {}).get("threads", [])
        self.tid = ths[0]["id"] if ths else ""
        return dict({"messages": [], "queued": []}, **(ths[0] if ths else {}))

    def msgs(self):
        """[(who, text)] as the app shows it."""
        ms = self.th()["messages"]
        return [("you" if m["from_user"] else "agent", self.c.texts.get((self.tid, i), "")) for i, m in enumerate(ms)]

    def wait(self, pred, what, timeout=20):
        try:
            return self.c.wait(pred, timeout, what)
        except AssertionError:
            print("   messages:", self.msgs(), "\n   thread:", {k: v for k, v in self.th().items() if k != "messages"})
            raise

    def wait_text(self, text, timeout=20):
        return self.wait(lambda: any(w == "agent" and text in t for w, t in self.msgs()), repr(text), timeout)

    def wait_idle(self, background, timeout=20):
        """The main agent is done; background work goes on, or not."""
        self.wait(lambda: self.th()["messages"] and not self.th().get("running") and bool(self.th().get("background")) == background, "main agent idle, background=%s" % background, timeout)

    # ── processes ──
    def subs(self, *secs):
        """pid of each subagent's `sleep N`, None when it is gone."""
        rows = subprocess.run(["ps", "-axo", "pid,ppid,command"], capture_output=True, text=True).stdout.splitlines()[1:]
        rows = [(int(a), int(b), c) for a, b, c in (r.split(None, 2) for r in rows)]
        mine, grew = {self.proc.pid}, True
        while grew:
            more = {p for p, q, _ in rows if q in mine} - mine
            grew = bool(more)
            mine |= more
        return [next((p for p, _, c in rows if p in mine and re.search(r"perl -e .*sleep %d\D*$" % n, c) and not re.search(r"(^|/)(ba|z)?sh ", c)), None) for n in secs]

    def wait_subs(self, *secs):
        self.wait(lambda: all(self.subs(*secs)), "subagents %s running" % (secs,))
        return self.subs(*secs)

    def agents(self):
        """pids of every agent process the daemon started for a chat, in order."""
        try:
            return [int(l.split()[0]) for l in open(self.home + "/argv.log")]
        except OSError:
            return []

    def close(self):
        self.c.close()
        subprocess.run([self.bin, "--daemon-stop", "--force", "--sock", self.sock, "--state", self.state], env=self.env, capture_output=True, timeout=60)
        try:
            self.proc.wait(5)
        except subprocess.TimeoutExpired:
            os.killpg(self.proc.pid, signal.SIGKILL)
        self.log.close()


def check(ok, what):
    if not ok:
        raise AssertionError(what)


def order(e, *texts):
    """Each text is in its own message, in this order."""
    got = [t for _, t in e.msgs()]
    at = -1
    for t in texts:
        nxt = next((i for i in range(at + 1, len(got)) if t in got[i]), -1)
        check(nxt > at, "%r not after message %d in %r" % (t, at, got))
        at = nxt


# ── Checks ───────────────────────────────────────────────────────────────────

def idle_send(e):
    """Main agent idle, two subagents running: plain Enter starts a turn at once, same process."""
    e.send("BG-8,9")
    pids = e.wait_subs(8, 9)
    e.wait_idle(True)
    t0 = time.time()
    e.send("HI-one")
    e.wait_text("reply to one", 4)
    check(time.time() - t0 < 4, "took %.1f s" % (time.time() - t0))
    check(not e.th()["queued"], "it was queued")
    check(e.subs(8, 9) == pids, "a subagent was restarted or ended")
    e.wait_idle(True)
    e.wait_idle(False, 25)
    check(len(e.agents()) == 1, "another process was started: %s" % e.agents())
    order(e, "BG-8,9", "HI-one", "reply to one")
    agent = e.agents()[0]
    e.wait(lambda: not alive(agent), "the agent to exit", 8)
    # Both results sit under the first reply, where the subagents started.
    steps = [len([s for s in m.get("steps", []) if s.startswith("\x1eR")]) for m in e.th()["messages"]]
    check(steps[1] == 2 and sum(steps) == 2, "subagent results per message: %s" % steps)


def queue_drains(e):
    """A queued message goes out when the main agent's turn ends, with subagents still running."""
    e.send("BG-9 SLOW-3")
    pids = e.wait_subs(9)
    e.wait(lambda: "w1" in "".join(t for _, t in e.msgs()) or "slow" in "".join(t for _, t in e.msgs()), "text")
    e.send("HI-later", "queue")
    e.wait(lambda: len(e.th()["queued"]) == 1, "queued")
    e.wait_text("reply to later", 10)
    check(e.subs(9) == pids, "the subagent ended")
    check(len(e.agents()) == 1, "another process was started")
    order(e, "BG-9", "HI-later", "reply to later")


def steer(e):
    """Steering while text streams, and while a command runs: at once, subagent untouched."""
    e.send("BG-14")
    pids = e.wait_subs(14)
    e.wait_idle(True)
    e.send("SLOW-9")
    e.wait_text("slow")
    t0 = time.time()
    e.send("HI-turn", "steer")
    e.wait_text("reply to turn", 4)
    check(e.subs(14) == pids, "steering text ended the subagent")
    e.wait_idle(True)
    e.send("TOOLS-9")
    e.wait(lambda: any("sleep" in s for s in e.th()["messages"][-1].get("steps", [])), "the command")
    e.send("HI-tool", "steer")
    e.wait_text("reply to tool", 8)
    check(time.time() - t0 < 13, "waited for the work it was to interrupt")
    check(e.subs(14) == pids, "steering a command ended the subagent")
    check(len(e.agents()) == 1, "another process was started")
    order(e, "SLOW-9", "slow", "HI-turn", "reply to turn", "TOOLS-9", "HI-tool", "reply to tool")


def stop(e):
    """Stop ends everything: the agent and its subagents, mid-turn or with only background work left.
    The process after it resumes the conversation and works the same."""
    for mid in (True, False):
        e.send("BG-40 SLOW-9" if mid else "BG-41")
        n = 40 if mid else 41
        pid = e.wait_subs(n)[0]
        if not mid:
            e.wait_idle(True)
        e.op("stop")
        e.wait(lambda: not alive(pid), "subagent %d to end" % n, 10)
        e.wait_idle(False)
        agent = e.agents()[-1]
        e.wait(lambda: not alive(agent), "the agent to end", 8)


def two_quick(e):
    """Two messages sent one after the other while subagents run."""
    e.send("BG-7")
    e.wait_subs(7)
    e.wait_idle(True)
    e.send("HI-a SLOW-1")
    e.send("HI-b")
    e.wait_text("reply to b", 8)
    e.wait(lambda: not e.th()["queued"], "nothing queued")
    check(len(e.agents()) == 1, "another process was started")
    order(e, "HI-a", "reply to a", "HI-b", "reply to b")


def ends_during_turn(e):
    """A subagent finishes while the agent answers the person: its word comes after that reply."""
    e.send("BG-6")
    e.wait_subs(6)
    e.wait_idle(True)
    time.sleep(2)
    e.send("SLOW-7")
    e.wait_text("noted", 25)
    e.wait_idle(False, 15)
    order(e, "BG-6", "SLOW-7", "slow", "noted")
    check(e.msgs()[-2][0] == "agent" and e.msgs()[-1][0] == "agent", "its own words are their own message")
    check(len(e.agents()) == 1, "another process was started")


def upgrade(e):
    """The daemon is replaced while a subagent runs; then a message is sent."""
    e.send("BG-14")
    pids = e.wait_subs(14)
    e.wait_idle(True)
    r = subprocess.run([e.upgrade_to, "--daemon-upgrade", "--sock", e.sock, "--state", e.state], env=e.env, capture_output=True, text=True, timeout=60)
    check(r.returncode == 0, "upgrade: " + r.stdout + r.stderr)
    e.c.close()
    e.c = e.connect()
    e.c.send({"op": "get_state"})
    e.wait_idle(True)
    e.send("HI-new")
    e.wait_text("reply to new", 5)
    check(e.subs(14) == pids, "the subagent ended")
    e.wait_text("noted", 25)
    e.wait_idle(False, 15)
    check(len(e.agents()) == 1, "another process was started")
    order(e, "BG-14", "HI-new", "reply to new", "noted")


# No network: drops ssh's options and runs the command here, with a HOME of its own.
FAKE_SSH = r'''#!/bin/sh
while [ $# -gt 0 ]; do
  case "$1" in -o|-p|-l|-i|-F|-J) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac
done
shift
HOME=@HOME@; PATH=$HOME/.local/bin:/usr/bin:/bin; export HOME PATH; cd "$HOME"
exec /bin/sh -c "$*"
'''


def on_host(e):
    """A chat on another machine, over a fake ssh and the real helper: its subagents outlive the turn too."""
    far = os.path.join("/tmp", "dlth%d" % os.getpid())  # short: the helper's socket path has to fit
    os.makedirs(far + "/.local/bin")
    os.makedirs(far + "/work")
    shutil.copy(e.home + "/.local/bin/claude", far + "/.local/bin/claude")
    open(far + "/ssh", "w").write(FAKE_SSH.replace("@HOME@", far))
    os.chmod(far + "/ssh", 0o755)
    e.close()
    os.makedirs(e.home + "/.diri-odin", exist_ok=True)
    json.dump({"hosts": [{"name": "box", "target": "box"}]}, open(e.home + "/.diri-odin/hosts.json", "w"))
    e.env.update(DIRI_PHONE_LOOPBACK="0", DIRI_PHONE_SSH=far + "/ssh")  # the daemon takes a stand-in ssh only with both
    e.start()
    try:
        e.c.send({"op": "send", "thread_id": "", "prompt": "BG-12", "model_id": e.model, "cwd": e.work, "group_idx": 0, "host": "box", "remote_cwd": far + "/work"})
        e.wait_text("started", 30)
        e.wait_idle(True, 15)
        e.send("HI-one")
        e.wait_text("reply to one", 8)
        e.send("SLOW-9")
        e.wait_text("slow")
        e.send("HI-turn", "steer")
        e.wait_text("reply to turn", 8)
        check(not e.th()["queued"], "it was queued")
        e.wait_text("noted", 20)
        e.wait_idle(False, 15)
        agents = open(far + "/argv.log").read().split("\n")
        check(len([a for a in agents if a]) == 1, "another process was started")
        order(e, "BG-12", "HI-one", "reply to one", "HI-turn", "reply to turn")
    finally:
        e.op("stop")
        time.sleep(1)
        shutil.rmtree(far, ignore_errors=True)


def child_reply(e):
    """A chat opens a child chat. The person keeps talking to the parent meanwhile, and nothing waits;
    the child's reply is posted in the parent and starts the parent's next turn by itself."""
    e.send("HI-parent")
    e.wait_text("reply to parent")
    e.wait_idle(False)
    parent = e.tid

    def th(tid):
        return next((dict({"messages": [], "queued": []}, **t) for t in (e.c.state or {}).get("threads", []) if t["id"] == tid), None)

    def msgs(tid):
        return [("you" if m["from_user"] else "agent", e.c.texts.get((tid, i), "") or m.get("text", "")) for i, m in enumerate(th(tid)["messages"])]

    # What diri_open_session sends for an agent in the parent chat.
    e.c.send({"op": "open_session", "kind": "chat", "model_id": e.model, "group_idx": 0, "cwd": e.work, "title": "Kid",
              "prompt": "SLOW-2", "parent_id": parent, "caller_session_id": parent, "split": "none"})
    e.wait(lambda: any(t.get("parent_id") == parent and t.get("running") for t in e.c.state.get("threads", [])), "the child working")
    kid = next(t["id"] for t in e.c.state["threads"] if t.get("parent_id") == parent)

    t0 = time.time()
    e.c.send({"op": "send", "thread_id": parent, "prompt": "HI-mid", "model_id": e.model, "cwd": e.work, "group_idx": 0})
    e.wait(lambda: any("reply to mid" in t for _, t in msgs(parent)), "the parent answering while the child works", 4)
    check(time.time() - t0 < 4 and th(kid)["running"], "the parent waited for the child")
    check(not th(parent)["queued"], "the person's message was queued")

    e.wait(lambda: not th(kid)["running"], "the child to finish", 15)
    e.wait(lambda: len(msgs(parent)) >= 6 and not th(parent).get("running"), "the parent's turn on the reply", 15)
    got = msgs(parent)
    check([w for w, _ in got] == ["you", "agent", "you", "agent", "agent", "agent"], "parent chat: %r" % got)
    check("slow" in got[4][1], "the child's reply is posted: %r" % got)
    check(got[5][1].strip() == "ok", "the parent answered the reply: %r" % got)
    last = open(e.home + "/argv.log").read().splitlines()[-1]
    check("--resume" in last and ("-%s.json" % parent) in last, "the turn on the reply resumes the parent's conversation: %s" % last)
    time.sleep(1)
    check(len(msgs(parent)) == 6, "a second turn on the same reply: %r" % msgs(parent))


def child_asks(e):
    """A child asks its parent something mid-task: the parent's answer goes back down to the child,
    the child carries on and its result comes back up, and then everything stops (no ping-pong)."""
    e.send("HI-parent")
    e.wait_text("reply to parent")
    e.wait_idle(False)
    parent = e.tid

    def th(tid):
        return next((dict({"messages": [], "queued": []}, **t) for t in (e.c.state or {}).get("threads", []) if t["id"] == tid), None)

    def texts(tid):
        return [e.c.texts.get((tid, i), "") or m.get("text", "") for i, m in enumerate(th(tid)["messages"])]

    def busy():
        return any(t.get("running") for t in e.c.state.get("threads", []))

    e.c.send({"op": "open_session", "kind": "chat", "model_id": e.model, "group_idx": 0, "cwd": e.work, "title": "Kid",
              "prompt": "go", "parent_id": parent, "caller_session_id": parent, "split": "none"})
    e.wait(lambda: any(t.get("parent_id") == parent for t in e.c.state.get("threads", [])), "the child")
    kid = next(t["id"] for t in e.c.state["threads"] if t.get("parent_id") == parent)
    e.wait(lambda: not busy() and len(th(parent)["messages"]) >= 4, "the child's first answer handled", 15)
    before = len(th(parent)["messages"])

    # What the child's diri_send_message to its parent sends.
    e.c.send({"op": "send", "thread_id": parent, "prompt": "HI-q", "model_id": e.model, "cwd": e.work, "group_idx": 0, "sender_session_id": kid})
    e.wait(lambda: any("reply to q" in x for x in texts(kid)), "the parent's answer posted in the child", 15)
    e.wait(lambda: not busy() and len(th(parent)["messages"]) >= before + 3, "the child's result back up", 15)
    n_parent, n_kid = len(th(parent)["messages"]), len(th(kid)["messages"])
    time.sleep(2)
    check(not busy() and len(th(parent)["messages"]) == n_parent and len(th(kid)["messages"]) == n_kid,
          "it kept going: parent %r / kid %r" % (texts(parent), texts(kid)))
    log = open(e.home + "/argv.log").read()
    check(log.count("\n") <= 8, "too many turns: %d" % log.count("\n"))
    if os.environ.get("E2E_SHOW"):
        for tid in (parent, kid):
            print("  ", tid, [("you" if m["from_user"] else "agent", x[:70]) for m, x in zip(th(tid)["messages"], texts(tid))])


CHECKS = [idle_send, queue_drains, steer, stop, two_quick, ends_during_turn, on_host, upgrade, child_reply, child_asks]


def main(env_class=Env, checks=CHECKS):
    args = sys.argv[1:]

    def opt(name):
        if name not in args:
            return None
        i = args.index(name)
        v = args[i + 1]
        del args[i:i + 2]
        return v

    other, only, root = opt("--upgrade-to"), opt("--only"), opt("--root")
    root = root or tempfile.mkdtemp(prefix="dlt", dir="/tmp")  # short: a socket path has a limit
    binary = os.path.abspath(args[0])
    failed = 0
    for f in checks:
        if only and f.__name__ != only:
            continue
        if f is upgrade and not other:
            print("skip upgrade (no --upgrade-to)")
            continue
        e = env_class(root, f.__name__, binary)
        e.upgrade_to = other and os.path.abspath(other)
        t0 = time.time()
        try:
            f(e)
            print("ok   %-17s %.1f s" % (f.__name__, time.time() - t0), flush=True)
        except Exception as x:
            failed += 1
            print("FAIL %-17s %s: %s  (%s)" % (f.__name__, type(x).__name__, x, e.root), flush=True)
        finally:
            e.close()
    if not failed:
        shutil.rmtree(root, ignore_errors=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
