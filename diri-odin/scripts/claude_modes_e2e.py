#!/usr/bin/env python3
"""End-to-end checks for Claude's Ultracode and Fast in chats (src/claude_modes.odin).

Default: a scratch daemon (own --sock/--state/HOME) with a fake `claude` that records its argv and
its stdin.
  - a chat started with them passes both in one --settings, together with Code Mode;
  - turning one off reaches the next turn;
  - a process that is still running is told by a control request, before the message;
  - so is one started while the message was typed (daemon_prewarm.odin);
  - a model that can't use Fast isn't asked to;
  - when Claude refuses Fast, the chat stops asking and keeps the reason.
Never touches ~/.diri-odin or an account.

--real: the same daemon with the signed-in `claude` from PATH (see claude_code_mode_e2e.py). One small
workflow of two agents on Haiku, and one turn on Opus with Fast. Uses the account.

usage: claude_modes_e2e.py BIN [--real] [--root DIR] [--keep]
"""

import json
import os
import shutil
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import claude_code_mode_e2e as code_mode  # noqa: E402
from claude_code_mode_e2e import check, failures, settings_of  # noqa: E402

FAKE = r'''#!%s
import json, os, sys
args = sys.argv[1:]
if "--input-format" not in args:
    print("Fake title"); sys.exit(0)
log = open(os.environ["HOME"] + "/argv.log", "a")
def rec(o): log.write(json.dumps(o) + "\n"); log.flush()
rec(args)
def out(**o): sys.stdout.write(json.dumps(o, separators=(",", ":")) + "\n"); sys.stdout.flush()
sid = args[args.index("--resume") + 1] if "--resume" in args else "s-%%d" %% os.getpid()
for line in sys.stdin:
    o = json.loads(line)
    if o["type"] == "control_request":
        rec(o["request"])
        out(type="control_response", response={"subtype": "success", "request_id": o["request_id"], "response": {}})
    if o["type"] != "user": continue
    text = o["message"]["content"][0]["text"]
    rec("message")
    out(type="system", subtype="init", session_id=sid)
    out(type="user", message=o["message"], parent_tool_use_id=None, uuid=o.get("uuid", ""), isReplay=True)
    out(type="stream_event", event={"type": "message_start"}, parent_tool_use_id=None)
    out(type="stream_event", event={"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "done"}}, parent_tool_use_id=None)
    out(type="system", subtype="background_tasks_changed", tasks=[{"task_id": "w1", "task_type": "local_workflow", "description": "two agents"}] if "STAY" in text else [])
    r = {"fast_mode_state": "off", "fast_mode_disabled_reason": "extra_usage_disabled"} if "REFUSE" in text else {}
    out(type="result", subtype="success", is_error=False, result="done", session_id=sid, user_message_uuids=[o.get("uuid", "")], **r)
''' % sys.executable


def models_cache():
    """What Diri keeps of the CLI's answers: the daemon asks a model only for what it can do."""
    levels = ["low", "medium", "high", "xhigh", "max"]
    rows = [("claude-opus-5-5", ["ultracode", "fast", "auto"]), ("claude-haiku-5-5", ["ultracode", "auto"])]
    models = [{"id": i, "label": i, "short": i, "listed": True, "efforts": levels, "supports": s} for i, s in rows]
    return {"version": 2, "fetched_at": 1, "providers": {"claude": {"status": "ok", "models": models}}}


class Env(code_mode.Env):
    model = "claude-opus-5-5"

    def install_agent(self):
        os.makedirs(self.home + "/.diri-odin", exist_ok=True)
        json.dump(models_cache(), open(self.home + "/.diri-odin/model-cache.json", "w"))
        # A process held for a suggestion would take the next message; these checks want a new one each time.
        json.dump({"version": 1, "prefs": {"prompt_suggestions": False}, "groups": [], "threads": []}, open(self.state, "w"))
        super().install_agent()
        if not self.real:
            open(self.home + "/.local/bin/claude", "w").write(FAKE)

    def say(self, text, timeout=20, **fields):
        n = len(self.th()["messages"]) if self.tid else 0
        self.c.send({"op": "send", "thread_id": self.tid, "prompt": text, "model_id": self.model, "cwd": self.work, "group_idx": 0, **fields})
        self.wait(lambda: self.th() and len(self.th()["messages"]) >= n + 2 and not self.th().get("running"), "turn done", timeout)

    def set(self, mode, on):
        self.op("set_claude_mode", mode=mode, on=on)

    def launches(self):
        return [a for a in self.argvs() if isinstance(a, list)]


def modes(argv):
    s = json.loads(settings_of(argv) or "{}")
    return s.get("ultracode", False), s.get("fastMode", False)


def fake(root, binary):
    print("fake claude")
    e = Env(root, "modes", binary)
    try:
        e.say("first", ultracode=True, fast_mode=True, code_mode=True)
        a = e.launches()[-1]
        check(a.count("--settings") == 1 and modes(a) == (True, True) and "env" in json.loads(settings_of(a)), "both go with Code Mode in one --settings")
        check(e.th().get("ultracode") is True and e.th().get("fast_mode") is True, "the chat is saved with them")
        e.set("fast_mode", False)
        e.wait(lambda: not e.th().get("fast_mode"), "fast off", 5)
        e.say("second")
        a = e.launches()[-1]
        check("--resume" in a and modes(a) == (True, False), "turned off, the next turn resumes without it")

        e.say("STAY")
        e.set("ultracode", False)
        e.set("fast_mode", True)
        e.wait(lambda: e.th().get("fast_mode") and not e.th().get("ultracode"), "changed", 5)
        n = len(e.launches())
        e.say("STAY more")
        seen = e.argvs()
        check(len(e.launches()) == n, "a message to a process still at work goes to that process")
        want = {"subtype": "apply_flag_settings", "settings": {"ultracode": False, "fastMode": True}}
        check(want in seen and seen.index(want) == len(seen) - 2 and seen[-1] == "message", "which is told right before the message")
        e.say("bye")
        check(e.argvs()[-2] != want, "and only when something changed")

        e.model = "claude-haiku-5-5"
        e.set("ultracode", True)
        e.wait(lambda: e.th().get("ultracode"), "ultracode on", 5)
        e.wait(lambda: not e.th().get("background"), "the process ended", 10)
        e.say("other model")
        check(modes(e.launches()[-1]) == (True, False) and e.th().get("fast_mode") is True, "a model without Fast isn't asked for it, and the chat keeps the pick")
        e.model = "claude-opus-5-5"
        e.say("REFUSE")
        check(modes(e.launches()[-1]) == (True, True), "back on one that has it, it is asked for")
        check(not e.th().get("fast_mode") and e.th().get("fast_off") == "credits", "refused: off, with the reason")
        e.say("after")
        check(modes(e.launches()[-1]) == (True, False), "and not asked for again")
    finally:
        e.close()

    e = Env(root, "standby", binary)
    try:
        tid = "t-%d-c1abcd" % time.time()
        e.c.send({"op": "prewarm", "thread_id": tid, "group_idx": 0, "model_id": e.model, "cwd": e.work})
        e.wait(lambda: len(e.launches()) == 1, "the standby process", 10)
        e.tid = tid
        e.c.send({"op": "send", "thread_id": tid, "prompt": "hi", "model_id": e.model, "cwd": e.work, "group_idx": 0, "ultracode": True})
        e.wait(lambda: len(e.th()["messages"]) == 2 and not e.th().get("running"), "turn done")
        seen = e.argvs()
        want = {"subtype": "apply_flag_settings", "settings": {"ultracode": True, "fastMode": False}}
        check(len(e.launches()) == 1, "the first message goes to the process started while it was typed")
        check(want in seen and seen.index(want) < seen.index("message"), "which is told before the message")
    finally:
        e.close()


def real(root, binary):
    print("real claude")
    code_mode.Env.real = True
    e = Env(root, "real-workflow", binary)
    e.model = "claude-haiku-5-5"
    try:
        e.say("Run a workflow with exactly two agents, one replying only APPLE and one replying only PEAR. No files. When it is done, answer with both words in one line.", timeout=120, ultracode=True)
        text = lambda: " ".join(t for who, t in e.msgs() if who == "agent")
        steps = lambda: " ".join(s for m in e.th()["messages"] for s in m.get("steps", []))
        e.wait(lambda: not e.th().get("running") and not e.th().get("background"), "workflow over", 120)
        print("       steps: %r\n       reply: %r" % (steps()[:200], text()[-160:]))
        check("workflow" in steps().lower(), "Claude ran a workflow")
        check("APPLE" in text() and "PEAR" in text(), "and its result came back to the chat")
    finally:
        e.close()
    e = Env(root, "real-fast", binary)
    try:
        e.say("Reply with only: ok", timeout=60, fast_mode=True)
        th = e.th()
        print("       fast_mode %s, fast_off %r" % (th.get("fast_mode"), th.get("fast_off")))
        check(bool(th.get("fast_mode")) != bool(th.get("fast_off")), "Fast either ran, or is off with a reason")
    finally:
        e.close()


def main():
    args = sys.argv[1:]
    if not args:
        sys.exit(__doc__)
    binary = os.path.abspath(args[0])
    root = args[args.index("--root") + 1] if "--root" in args else tempfile.mkdtemp(prefix="diri-modes-")
    try:
        fake(root, binary)
        if "--real" in args:
            real(root, binary)
    finally:
        if "--keep" not in args:
            shutil.rmtree(root, ignore_errors=True)
    print("\n%d failed" % len(failures) if failures else "\nall passed")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
