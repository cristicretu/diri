#!/usr/bin/env python3
"""Whether real agents wait for one tagged in the same chat (src/group_wait.odin), and only when asked.

Each case is a scratch daemon with a small project, as in agents_live_check.py: the CLIs run with your own
sign-in, so this uses the account, a few short turns each.

usage: group_wait_live.py <diri-odin executable> [case ...] [--main MODEL] [--tagged MODEL]
"""

import argparse
import concurrent.futures
import json
import os
import shutil
import socket
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from agents_live_check import Chat, Problem  # noqa: E402

CODE = "def mean(xs):\n    return sum(xs) / (len(xs) - 1)\n\n\ndef last(xs):\n    return xs[len(xs)]\n"
REVIEW = "First run `sleep 8` in the shell. Then review calc.py for bugs. Name each one in a line. Change nothing."


class Group(Chat):
    """Chat follows the first session in the list; here it is the one the person is in."""

    threads = ()
    id = "t-1767000000-c1"

    def read(self, seconds):
        end = time.time() + seconds
        while time.time() < end:
            try:
                data = self.client.recv(1 << 20)
            except socket.timeout:
                continue
            if not data:
                raise Problem("the daemon closed the connection")
            *lines, self.buf = (self.buf + data).split(b"\n")
            for line in lines:
                event = json.loads(line) if line.startswith(b"{") else {}
                if event.get("ev") == "state" and event["state"].get("threads"):
                    self.threads = event["state"]["threads"]
                    self.chat = next((t for t in self.threads if t["id"] == self.id), {})
                    return

    def tag(self, prompt, *models):
        self.write(op="tag_agent", parent_session_id=self.id, model_id=models[0], agents=list(models), sender_model_id="user", prompt=prompt, cwd=f"{self.root}/project", group_idx=-1)
        self.wait("no tagged session", lambda: any(t.get("parent_id") == self.id for t in self.threads), 10)

    def say(self, prompt, model):
        self.write(op="send", thread_id=self.id, prompt=prompt, cwd=f"{self.root}/project", model_id=model, group_idx=-1)

    def quiet(self):
        return self.threads and not any(t.get("running") or t.get("waits_on") for t in self.threads)

    def settle(self, seconds=90):
        """Until nobody works or waits, and it stays so."""
        still = 0
        end = time.time() + seconds
        while still < 3:
            if time.time() > end:
                raise Problem("still going after %d s" % seconds)
            self.read(1)
            still = still + 1 if self.quiet() else 0

    def talk(self):
        out = []
        for m in self.chat.get("messages", []):
            who = "You" if m.get("from_user") else m.get("model_id", "?")
            how = m.get("mention", {})
            if how.get("agent_only"):
                continue
            steps = [s for s in m.get("steps", []) if "diri" in s.lower() or "wait" in s.lower()]
            out.append(f"    {who}: {m.get('text', '').strip()[:260]!r}" + (f"  steps={steps}" if steps else ""))
        return "\n".join(out)

    def code(self):
        return open(f"{self.root}/project/calc.py").read()

    def fixed(self):
        scope = {}
        exec(self.code(), scope)
        try:
            return scope["mean"]([2, 4]) == 3 and scope["last"]([1, 2]) == 2
        except Exception:
            return False


def start(g, a):
    """A chat with the main agent, and the other one tagged in it."""
    g.say("Say only: ready", a.main)
    g.wait("no first answer", lambda: len(g.chat.get("messages", [])) > 1 and not g.chat.get("running"))
    g.tag(f"@{a.handle} {REVIEW}", a.tagged)


def case_wait(g, a):
    start(g, a)
    g.say("then wait for the response and fix it", a.main)
    g.settle()
    own = [m for m in g.chat["messages"] if not m.get("from_user") and m.get("model_id") != a.tagged]
    if not g.fixed():
        return "the code is not fixed"
    return None if len(own) == 3 else f"{len(own)} replies of its own, not 3 (ready, waiting, fixed)"


def case_unrelated(g, a):
    start(g, a)
    g.say("meanwhile, what is 17 * 3? Only the number.", a.main)
    g.settle()
    own = [m for m in g.chat["messages"] if not m.get("from_user") and m.get("model_id") != a.tagged]
    if "51" not in own[-1].get("text", ""):
        return "no 51"
    return None if len(own) == 2 else "it took a turn nobody asked for"


def case_both(g, a):
    g.say("Say only: ready", a.main)
    g.wait("no first answer", lambda: len(g.chat.get("messages", [])) > 1 and not g.chat.get("running"))
    g.tag(f"@{a.handle} {REVIEW} @Main then fix what the review finds in calc.py.", a.tagged, g.chat["model_id"])
    g.settle()
    return None if g.fixed() else "the code is not fixed"


def case_never_mind(g, a):
    start(g, a)
    g.say("then wait for the response and fix it", a.main)
    g.wait("it never waited", lambda: g.chat.get("waits_on"), 60)
    g.wait("its turn never ended", lambda: not g.chat.get("running"), 60)
    g.say("never mind the review, don't wait for it. Leave the file as it is and say only: ok", a.main)
    g.settle()
    return None if g.code() == CODE else "it changed the file anyway"


CASES = {n[5:]: f for n, f in list(globals().items()) if n.startswith("case_")}


def run(exe, name, a):
    root = tempfile.mkdtemp(prefix="dgw-", dir="/tmp")
    g = None
    began = time.time()
    try:
        cli = "claude" if "claude" in a.main else "codex"
        g = Group(exe, cli, shutil.which(cli), root)
        other = "claude" if "claude" in a.tagged else "codex"
        if other != cli:
            with open(f"{root}/home/.local/bin/{other}", "w") as f:
                f.write(f'#!/bin/sh\nHOME="$DIRI_CHECK_HOME" exec {shutil.which(other)} "$@"\n')
            os.chmod(f"{root}/home/.local/bin/{other}", 0o755)
        with open(f"{root}/project/calc.py", "w") as f:
            f.write(CODE)
        g.write(op="set_default_perm_mode", mode="full")
        problem = CASES[name](g, a)
    except Problem as e:
        problem = str(e)
    finally:
        if g:
            g.close()
    shown = f"{'FAIL' if problem else 'ok  '} {name} ({time.time() - began:.0f} s){': ' + problem if problem else ''}\n{g.talk() if g else ''}"
    shutil.rmtree(root, ignore_errors=True)
    return problem, shown


def main():
    p = argparse.ArgumentParser()
    p.add_argument("exe")
    p.add_argument("cases", nargs="*", default=[])
    p.add_argument("--main", default="claude-opus-5-6")
    p.add_argument("--tagged", default="claude-haiku-5-5")
    a = p.parse_args()
    a.handle = "Haiku" if "haiku" in a.tagged else "Opus" if "opus" in a.tagged else "Codex"
    names = a.cases or list(CASES)
    with concurrent.futures.ThreadPoolExecutor(len(names)) as pool:
        results = list(pool.map(lambda n: run(os.path.abspath(a.exe), n, a), names))
    for _, shown in results:
        print(shown, flush=True)
    sys.exit(any(problem for problem, _ in results))


if __name__ == "__main__":
    main()
