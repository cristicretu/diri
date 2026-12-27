#!/usr/bin/env python3
"""End-to-end checks for Claude Code Mode in chats (src/code_mode.odin).

Default: a scratch daemon (own --sock/--state/HOME) with a fake `claude` that records its argv.
  - a chat started with Code Mode passes it in --settings, on its first turn and on the resume;
  - a chat started without it passes nothing;
  - set_code_mode after Claude has a session changes nothing (Claude would ignore it, or leave
    Code Mode for good).
Never touches ~/.diri-odin or an account.

--real: the same daemon, with the real `claude` from PATH, signed in through the login keychain
(the scratch HOME links ~/Library/Keychains and copies the signed-in account's id from
~/.claude.json; nothing else). Checks Claude's own session file: a Code
Mode session starts with {"type":"repl-mode","replMode":true} and Claude runs a REPL call. Uses
the account (one small haiku turn per chat). Everything is under --root and removed at the end.

usage: claude_code_mode_e2e.py BIN [--real] [--root DIR] [--keep]
"""

import glob
import json
import os
import shutil
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from claude_live_turns_e2e import Env as LiveEnv  # noqa: E402

FAKE = r'''#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
if "--input-format" not in args:
    print("Fake title"); sys.exit(0)
open(os.environ["HOME"] + "/argv.log", "a").write(json.dumps(args) + "\n")
def out(o): sys.stdout.write(json.dumps(o, separators=(",", ":")) + "\n"); sys.stdout.flush()
first = sys.stdin.readline()
while '"control_request"' in first[:40]: first = sys.stdin.readline()  # Diri's own requests can come before the message
sid = args[args.index("--resume") + 1] if "--resume" in args else "s-%d" % os.getpid()
out({"type": "system", "subtype": "init", "session_id": sid})
out({"type": "stream_event", "event": {"type": "message_start"}})
out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "done"}}})
out({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": sid})
'''

SETTINGS = '{"env":{"CLAUDE_CODE_EXPERIMENTAL_CODE_MODE":"1"}}'
failures = []


def check(ok, what):
    print(("  ok   " if ok else "  FAIL ") + what)
    if not ok:
        failures.append(what)


class Env(LiveEnv):
    model = "claude-haiku-5-5"
    real = False

    def install_agent(self):
        if self.real:
            os.makedirs(self.home + "/Library")
            os.symlink(os.path.expanduser("~/Library/Keychains"), self.home + "/Library/Keychains")
            real = shutil.which("claude")
            assert real, "--real needs claude on PATH"
            os.symlink(real, self.home + "/.local/bin/claude")
            self.env["USER"] = os.environ.get("USER", "")  # the keychain item is the person's
            # Who is signed in, and that onboarding is done; nothing else of ~/.claude.json.
            cfg = json.load(open(os.path.expanduser("~/.claude.json")))
            keep = {k: cfg[k] for k in ("hasCompletedOnboarding", "lastOnboardingVersion", "oauthAccount", "userID") if k in cfg}
            json.dump(keep, open(self.home + "/.claude.json", "w"))
            self.env["PATH"] = self.home + "/.local/bin:/usr/bin:/bin"
            return
        p = self.home + "/.local/bin/claude"
        open(p, "w").write(FAKE)
        os.chmod(p, 0o755)
        self.env["PATH"] = self.home + "/.local/bin:/usr/bin:/bin"

    def send(self, text, code_mode=None):
        o = {"op": "send", "thread_id": self.tid, "prompt": text, "model_id": self.model, "cwd": self.work, "group_idx": 0}
        if code_mode is not None:
            o["code_mode"] = code_mode
        self.c.send(o)

    def turn(self, text, code_mode=None, timeout=20):
        n = len(self.th()["messages"])
        self.send(text, code_mode)
        self.wait(lambda: len(self.th()["messages"]) >= n + 2 and not self.th().get("running"), "turn done", timeout)

    def argvs(self):
        try:
            return [json.loads(l) for l in open(self.home + "/argv.log")]
        except OSError:
            return []


def settings_of(argv):
    return argv[argv.index("--settings") + 1] if "--settings" in argv else None


def fake(root, binary):
    print("fake claude")
    e = Env(root, "on", binary)
    try:
        e.turn("first", code_mode=True)
        check(e.th().get("code_mode") is True, "the chat is saved with Code Mode on")
        e.turn("second")
        a = e.argvs()
        check(len(a) == 2, "two turns ran")
        check(all(settings_of(x) == SETTINGS for x in a), "both turns pass --settings with the flag")
        check("--resume" in a[-1], "the second turn resumes the session")
        e.op("set_code_mode", on=False)
        e.turn("third")
        check(e.th().get("code_mode") is True, "turning it off after the session started is ignored")
        check(settings_of(e.argvs()[-1]) == SETTINGS, "the third turn still passes it")
    finally:
        e.close()

    e = Env(root, "off", binary)
    try:
        e.turn("first")
        e.turn("second")
        check(not e.th().get("code_mode"), "a chat started without it stays off")
        check(all(settings_of(x) is None for x in e.argvs()), "no --settings on its turns")
    finally:
        e.close()


def real(root, binary):
    print("real claude")
    Env.real = True
    prompt = "Run `echo one` and `echo two`, then answer in one line."
    for name, on in (("real-on", True), ("real-off", False)):
        e = Env(root, name, binary)
        try:
            e.turn(prompt, code_mode=on, timeout=180)
            sid = e.th().get("claude_sid", "")
            files = glob.glob(e.home + "/.claude/projects/*/%s.jsonl" % sid) if sid else []
            check(len(files) == 1, "%s: Claude wrote its session file" % name)
            recs = [json.loads(l) for l in open(files[0])] if files else []
            repl = [r for r in recs if r.get("type") == "repl-mode"]
            tools = [c.get("name") for r in recs if r.get("type") == "assistant" for c in r.get("message", {}).get("content", []) if c.get("type") == "tool_use"]
            if on:
                check(bool(recs) and recs[0].get("type") == "repl-mode" and recs[0].get("replMode") is True, "real-on: the session starts in Code Mode")
                check("REPL" in tools, "real-on: Claude ran code (%s)" % ", ".join(tools))
            else:
                check(not repl, "real-off: no Code Mode record")
                check("Bash" in tools and "REPL" not in tools, "real-off: ordinary tools (%s)" % ", ".join(tools))
        finally:
            e.close()


def main():
    args = sys.argv[1:]
    if not args:
        sys.exit(__doc__)
    binary = os.path.abspath(args[0])
    root = args[args.index("--root") + 1] if "--root" in args else tempfile.mkdtemp(prefix="diri-codemode-")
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
