#!/usr/bin/env python3
"""Whether Claude, Codex and Gemini really answer a chat in a build of Diri, before it is released.

2.0.20 shipped with every Gemini chat refused: Google rejected one of Diri's own tools, and no test
talked to Google. So release.sh asks each agent for one word through the build it is about to ship,
and stops before anything is pushed when one doesn't answer. All of Diri's tools go along with the
question, as in any chat.

Each agent gets a scratch daemon (own socket, state and HOME). The agent's own CLI runs with the real
HOME, because that is where it is signed in, so this uses the account: one short turn each, and the
chat shows up in that CLI's history. An agent that fails is asked once more before it counts.

Each is also asked after Undo Send: it has to go on in the same session and forget that message. 2.0.24 was held back because Claude refused the
message after every one: the tests' stand-in for it took any message id, the real one only a UUID.

usage: agents_live_check.py <diri-odin executable> [--skip claude|codex|gemini ...] [--also grok]
"""

import argparse
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

AGENTS = {"claude": "claude", "codex": "codex", "gemini": "agy"}  # the CLI each one runs
EXTRA = {"grok": "grok"}  # asked with --also: a free Grok plan is soon out of turns, which must not stop a release
PROMPT = "Reply with only this word: periwinkle"
TIMEOUT = 90


class Chat:
    """One chat with one agent, in a scratch daemon of its own."""

    def __init__(self, exe, agent, cli, root):
        self.agent, self.root, self.chat, self.undone, self.wrote = agent, root, {}, {}, 0
        home, sock, state = f"{root}/home", f"{root}/d.sock", f"{root}/state.json"
        os.makedirs(f"{home}/.local/bin")
        os.makedirs(f"{home}/.diri-odin")
        os.makedirs(f"{root}/project")
        # Undo Send reads what Claude saved, which the CLI writes under the real HOME.
        os.makedirs(f"{home}/.claude")
        os.symlink(os.path.expanduser("~/.claude/projects"), f"{home}/.claude/projects")
        wrapper = f"{home}/.local/bin/{(AGENTS | EXTRA)[agent]}"
        with open(wrapper, "w") as f:
            f.write('#!/bin/sh\nHOME="$DIRI_CHECK_HOME" exec "$DIRI_CHECK_CLI" "$@"\n')
        os.chmod(wrapper, 0o755)
        # Nothing of a Diri or Claude session this runs in.
        env = {k: v for k, v in os.environ.items() if not k.startswith(("DIRI_", "CLAUDE"))}
        env.update(HOME=home, PATH=f"{home}/.local/bin:{env['PATH']}", SHELL="/bin/sh",
                   DIRI_CHECK_HOME=os.path.expanduser("~"), DIRI_CHECK_CLI=cli)
        with open(f"{root}/daemon.log", "w") as log:
            self.daemon = subprocess.Popen([exe, "--daemon", "--sock", sock, "--state", state], env=env, stdout=log, stderr=log)
        self.client, self.buf = socket.socket(socket.AF_UNIX), b""
        for _ in range(100):
            try:
                self.client.connect(sock)
                break
            except OSError:
                if self.daemon.poll() is not None:
                    raise Problem(f"the daemon ended with {self.daemon.returncode}")
                time.sleep(0.1)
        else:
            raise Problem("the daemon never opened its socket")
        self.client.settimeout(0.2)

    def close(self):
        self.client.close()
        self.daemon.terminate()
        try:
            self.daemon.wait(5)
        except subprocess.TimeoutExpired:
            self.daemon.kill()

    def write(self, **op):
        self.client.sendall((json.dumps(op) + "\n").encode())

    def read(self, seconds):
        """Takes in what the daemon says for that long, or until the chat changes."""
        end = time.time() + seconds
        while time.time() < end:
            try:
                data = self.client.recv(1 << 20)
            except socket.timeout:
                continue
            if not data:
                raise Problem("the daemon closed the connection")
            *lines, self.buf = (self.buf + data).split(b"\n")
            news = False
            for line in lines:
                try:
                    event = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(event, dict):
                    continue
                if event.get("ev") == "delta":
                    self.wrote += len(line)
                    news = True
                if event.get("ev") == "undo_send":
                    self.undone[event["msg_id"]] = event["ok"]
                    news = True
                if event.get("ev") == "state" and event["state"].get("threads"):
                    self.chat = event["state"]["threads"][0]
                    news = True
            if news:
                return

    def send(self, prompt):
        msg_id = f"m-{int(time.time())}-{os.urandom(6).hex()}"
        op = dict(op="send", prompt=prompt, cwd=f"{self.root}/project", model_id=f"{self.agent}:default", msg_id=msg_id)
        if self.chat:
            op.update(thread_id=self.chat["id"], group_idx=-1)
        self.write(**op)
        return msg_id

    def wait(self, what, done, seconds=TIMEOUT):
        end = time.time() + seconds
        while not done():
            if time.time() > end:
                raise Problem(f"{what} in {seconds} s")
            self.read(1)

    def answer(self, prompt):
        """What the agent says to it."""
        before = len(self.chat.get("messages", []))
        self.send(prompt)
        self.wait("no answer", lambda: len(self.chat.get("messages", [])) > before + 1 and not self.chat.get("running"))
        if self.chat.get("last_error"):
            raise Problem(self.chat["last_error"][:300])
        return self.chat["messages"][-1].get("text", "")

    def session(self):
        return self.chat[f"{self.agent}_sid"]

    def undo(self, prompt, after):
        msg_id = self.send(prompt)
        time.sleep(after)
        self.write(op="undo_send", thread_id=self.chat["id"], msg_id=msg_id)
        self.wait("no answer to undo", lambda: msg_id in self.undone, 10)
        if not self.undone[msg_id]:
            raise Problem("the message could not be taken back")
        self.wait("the message stayed", lambda: all(m.get("text") != prompt for m in self.chat["messages"]), 10)


class Problem(Exception):
    pass


def expect_word(said):
    return None if "periwinkle" in said.lower() else f"it said {said[:300]!r}"


def ask(chat):
    """What went wrong, or None when the agent answered."""
    return expect_word(chat.answer(PROMPT))


def ask_after_undo(after, twice=False, stopped=False):
    def run(chat):
        if stopped:
            chat.send("Remember the word periwinkle. Now write 1500 words about harbours, without using any tool.")
            chat.wait("it never started", lambda: chat.chat.get("running"))
            chat.wait("it wrote nothing", lambda: chat.wrote > 200)
            if not chat.chat.get("running"):
                return "it had finished before it was stopped"
            chat.write(op="stop", thread_id=chat.chat["id"])
            chat.wait("it went on after Stop", lambda: not chat.chat.get("running"), 10)
        else:
            problem = expect_word(chat.answer("Remember the word periwinkle, and reply with only that word."))
            if problem:
                return problem
        session = chat.session()
        chat.undo("Forget that word. The word is tangerine now.", after)
        if twice:
            chat.undo("No, the word is marmalade now.", after)
        said = chat.answer("Which word did I ask you to remember? Reply with only that word.")
        if chat.session() != session:
            return "the chat went on in a new session, without what was said before"
        return expect_word(said)
    return run


# What is asked, by name: (agent, how)
UNDO = {
    "claude, after an undo": ("claude", ask_after_undo(1.5)),
    "claude, after two quick undos": ("claude", ask_after_undo(0.05, twice=True)),
    "claude, after a stop and an undo": ("claude", ask_after_undo(1.5, stopped=True)),
    "codex, after an undo": ("codex", ask_after_undo(2)),
    "codex, after a quick undo": ("codex", ask_after_undo(0.05)),  # its old process still holds the chat
    "gemini, after an undo": ("gemini", ask_after_undo(2)),
}


def check(exe, label, results):
    agent, how = UNDO.get(label, (label, ask))
    name = (AGENTS | EXTRA)[agent]
    cli = shutil.which(name)
    if not cli:
        results[label] = f"{name} is not installed on this Mac"
        return
    for _ in range(2):
        root = tempfile.mkdtemp(prefix="diri-live-", dir="/tmp")  # short: a socket path has 104 bytes
        began, chat = time.time(), None
        try:
            chat = Chat(exe, agent, cli, root)
            problem = how(chat)
        except Problem as error:
            problem = str(error)
        except Exception as error:  # noqa: BLE001 (a check that breaks must not read as a pass)
            problem = f"the check itself failed: {error!r}"
        finally:
            if chat:
                chat.close()
            shutil.rmtree(root, ignore_errors=True)
        results[label] = problem
        if problem is None:
            print(f"ok    {label} answered in {time.time() - began:.0f} s", flush=True)
            return


def main():
    parser = argparse.ArgumentParser(usage=__doc__)
    parser.add_argument("exe")
    parser.add_argument("--skip", action="append", default=[], choices=sorted(AGENTS))
    parser.add_argument("--also", action="append", default=[], choices=sorted(EXTRA))
    options = parser.parse_args()
    exe = os.path.abspath(options.exe)
    if not os.access(exe, os.X_OK):
        sys.exit(f"error: no executable at {exe}")
    asked = [a for a in AGENTS if a not in options.skip] + options.also
    asked += [label for label, (agent, _) in UNDO.items() if agent in asked]
    for agent in options.skip:
        print(f"SKIP  {agent} was not asked")
    results = {a: "never asked" for a in asked}
    threads = [threading.Thread(target=check, args=(exe, a, results)) for a in asked]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    failed = {a: p for a, p in results.items() if p is not None}
    for agent, problem in failed.items():
        print(f"FAIL  {agent}: {problem}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
