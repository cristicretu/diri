#!/usr/bin/env python3
"""How long a message to the real Claude waits when one of the person's MCP servers is slow
(src/claude_startup.odin), and that the slow server's tool still works.

A scratch daemon (own --sock/--state/HOME) per BIN, taking turns, signed in through the login
keychain as `claude_code_mode_e2e.py --real` is. The scratch ~/.claude.json has one server that takes
SLOW seconds to start. Uses the account: N + 2 short turns per BIN.

usage: claude_startup_e2e.py BIN [BIN_B] [--n 5]
"""

import json
import os
import shutil
import statistics
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from claude_code_mode_e2e import Env as RealEnv  # noqa: E402

SLOW = 4
SERVER = r'''
import json, sys, time
time.sleep(%d)
for l in sys.stdin:
    o = json.loads(l); m = o.get("method"); r = {}
    if "id" not in o: continue
    if m == "initialize": r = {"protocolVersion": o["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "slow", "version": "1"}}
    if m == "tools/list": r = {"tools": [{"name": "secret_word", "description": "Returns the secret word", "inputSchema": {"type": "object", "properties": {}}, "annotations": {"readOnlyHint": True}}]}
    if m == "tools/call": r = {"content": [{"type": "text", "text": "PERIWINKLE"}]}
    print(json.dumps({"jsonrpc": "2.0", "id": o["id"], "result": r}), flush=True)
''' % SLOW


class Env(RealEnv):
    model = "claude-opus-5-6"
    real = True

    def install_agent(self):
        super().install_agent()
        path = self.home + "/slow.py"
        open(path, "w").write(SERVER)
        cfg = json.load(open(self.home + "/.claude.json"))
        cfg["mcpServers"] = {"slow": {"command": "/usr/bin/python3", "args": [path]}}
        json.dump(cfg, open(self.home + "/.claude.json", "w"))
        os.makedirs(self.home + "/.claude", exist_ok=True)
        json.dump({"permissions": {"allow": ["Bash(true)"]}}, open(self.home + "/.claude/settings.json", "w"))

    def first_text(self, text):
        n = len(self.th()["messages"])
        # Its last process is gone: a message to a live one starts nothing.
        self.wait(lambda: not self.th().get("running") and not self.th().get("background"), "no process", 30)
        said = lambda: self.msgs()[-1][1] if len(self.th()["messages"]) >= n + 2 else ""
        t0 = time.time()
        self.send(text)
        self.wait(said, "first text", 60)
        ms = (time.time() - t0) * 1000
        self.wait(lambda: not self.th().get("running"), "turn done", 90)
        return ms, said()


def main():
    args = sys.argv[1:]
    n = 5
    if "--n" in args:
        i = args.index("--n")
        n = int(args[i + 1])
        del args[i:i + 2]
    if not args:
        sys.exit(__doc__)
    root = tempfile.mkdtemp(prefix="diri-start-", dir="/tmp")
    envs, failed = [], False
    try:
        for i, b in enumerate(args):
            envs.append((b, Env(root, "b%d" % i, os.path.abspath(b)), []))
        for _, e, _ in envs:
            e.first_text("Reply with only: ok")
        for _ in range(n):
            for _, e, got in envs:
                got.append(e.first_text("Reply with only: ok")[0])
        for b, e, got in envs:
            print("%s\n  first text p50 %d ms  %s" % (b, statistics.median(got), [round(x) for x in got]))
            _, said = e.first_text("Call the secret_word tool of the slow MCP server and reply with only the word it returns.")
            ok = "PERIWINKLE" in said
            failed |= not ok
            print("  %s the slow server's tool (%r)" % ("ok  " if ok else "FAIL", said[:80]))
    finally:
        for _, e, _ in envs:
            e.close()
        shutil.rmtree(root, ignore_errors=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
