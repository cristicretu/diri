#!/usr/bin/env python3
"""The context breakdown and the auto-compact threshold (src/context_usage.odin) with the real `claude`.

A scratch daemon (own --sock/--state/HOME), signed in the way claude_code_mode_e2e.py --real does it.
Uses the account: three small haiku turns in one chat. Everything is under --root and removed at the end.
  - after a reply the chat has Claude's own breakdown, which adds up to its total and to its window;
  - asked in the middle of a turn, it answers before the turn ends;
  - a threshold set between turns is passed as --autocompact and becomes the window;
  - back on Auto, it is Claude's own again.

usage: claude_context_e2e.py BIN [--root DIR]
"""

import json
import os
import shutil
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from claude_code_mode_e2e import Env, check, failures  # noqa: E402


def parts(th):
    total, rows = None, []
    for line in th.get("ctx_parts", "").split("\n"):
        f = line.split("\t")
        if f[0] == "total":
            total = dict(zip(("used", "window", "asked"), map(int, f[1:4])))
        elif len(f) >= 5:
            rows.append((f[0], f[1], int(f[2]), int(f[3])))
    return total, rows


def show(what, e):
    total, rows = parts(e.th())
    print("  %s: %s\n    %s" % (what, total, ", ".join("%s %d%s" % (i, n, " (%d)" % c if c else "") for _, i, n, c in rows)))
    ok = bool(total and rows)
    check(ok, "%s: there is a breakdown" % what)
    if ok:
        check(sum(n for k, _, n, _ in rows if k == "used") == total["used"] == e.th().get("ctx_used"), "%s: the parts add up to the total" % what)
        check(sum(n for k, _, n, _ in rows if k != "deferred") == total["window"] == e.th().get("ctx_window"), "%s: and with the rest to the window" % what)
    return total or {}


def main():
    binary = os.path.abspath(sys.argv[1])
    root = sys.argv[sys.argv.index("--root") + 1] if "--root" in sys.argv else tempfile.mkdtemp(prefix="ctxe2e", dir="/tmp")
    Env.real = True
    e = Env(root, "context", binary)
    try:
        t0 = time.time()
        e.turn("Reply with: ok", timeout=90)
        auto = show("Auto", e)
        check(auto.get("asked") == 0, "Auto passes no threshold")

        e.c.send({"op": "agent_defaults_set", "agent": "claude", "auto_compact": 150000})
        n = len(e.th()["messages"])
        e.send("Run `sleep 4` with Bash, then reply with: ok")
        e.wait(lambda: len(e.th()["messages"]) >= n + 2 and e.th().get("running"), "started", 30)
        mid = None
        while e.th().get("running") and time.time() - t0 < 150:
            seen = len(e.c.events)
            e.c.send({"op": "context_ask", "thread_id": e.tid})
            e.c.pump(0.7)
            for ev in e.c.events[seen:]:
                if ev.get("ev") == "context" and ev.get("parts") and e.th().get("running"):
                    mid = mid or ev
        check(mid is not None and mid["window"] == 150000, "it answers in the middle of a turn")
        e.wait(lambda: not e.th().get("running"), "turn done", 60)
        low = show("150K", e)
        check(low.get("window") == 150000 and low.get("asked") == 150000, "the threshold is the window")
        check(json.load(open(e.home + "/.diri-odin/agent-defaults.json"))["claude"] == {"auto_compact": 150000}, "it is kept with Claude's defaults")

        e.c.send({"op": "agent_defaults_set", "agent": "claude", "auto_compact": 0})
        e.turn("Reply with: ok", timeout=90)
        back = show("Auto again", e)
        check(back.get("window") == auto.get("window") and back.get("asked") == 0, "Auto is Claude's own window again")
    finally:
        e.close()
        if "--root" not in sys.argv:
            shutil.rmtree(root, ignore_errors=True)
    print("%d failed" % len(failures) if failures else "all passed")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
