#!/usr/bin/env python3
"""Whether Claude, Codex and Gemini really answer a chat in a build of Diri, before it is released.

2.0.20 shipped with every Gemini chat refused: Google rejected one of Diri's own tools, and no test
talked to Google. So release.sh asks each agent for one word through the build it is about to ship,
and stops before anything is pushed when one doesn't answer. All of Diri's tools go along with the
question, as in any chat.

Each agent gets a scratch daemon (own socket, state and HOME). The agent's own CLI runs with the real
HOME, because that is where it is signed in, so this uses the account: one short turn each, and the
chat shows up in that CLI's history. An agent that fails is asked once more before it counts.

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


def ask(exe, agent, cli, root):
    """What went wrong, or None when the agent answered."""
    home, sock, state = f"{root}/home", f"{root}/d.sock", f"{root}/state.json"
    os.makedirs(f"{home}/.local/bin")
    os.makedirs(f"{home}/.diri-odin")
    os.makedirs(f"{root}/project")
    wrapper = f"{home}/.local/bin/{(AGENTS | EXTRA)[agent]}"
    with open(wrapper, "w") as f:
        f.write('#!/bin/sh\nHOME="$DIRI_CHECK_HOME" exec "$DIRI_CHECK_CLI" "$@"\n')
    os.chmod(wrapper, 0o755)
    # Nothing of a Diri or Claude session this runs in.
    env = {k: v for k, v in os.environ.items() if not k.startswith(("DIRI_", "CLAUDE"))}
    env.update(HOME=home, PATH=f"{home}/.local/bin:{env['PATH']}", SHELL="/bin/sh",
               DIRI_CHECK_HOME=os.path.expanduser("~"), DIRI_CHECK_CLI=cli)
    with open(f"{root}/daemon.log", "w") as log:
        daemon = subprocess.Popen([exe, "--daemon", "--sock", sock, "--state", state], env=env, stdout=log, stderr=log)
    client = socket.socket(socket.AF_UNIX)
    try:
        for _ in range(100):
            try:
                client.connect(sock)
                break
            except OSError:
                if daemon.poll() is not None:
                    return f"the daemon ended with {daemon.returncode}"
                time.sleep(0.1)
        else:
            return "the daemon never opened its socket"
        send = {"op": "send", "prompt": PROMPT, "cwd": f"{root}/project", "model_id": f"{agent}:default"}
        client.sendall((json.dumps(send) + "\n").encode())
        client.settimeout(1)
        end, buf, ran = time.time() + TIMEOUT, b"", False
        while time.time() < end:
            try:
                data = client.recv(1 << 20)
            except socket.timeout:
                continue
            if not data:
                return "the daemon closed the connection"
            *lines, buf = (buf + data).split(b"\n")
            for line in lines:
                try:
                    event = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(event, dict) or event.get("ev") != "state" or not event["state"].get("threads"):
                    continue
                chat = event["state"]["threads"][0]
                if chat.get("running"):
                    ran = True
                elif ran:
                    said = " ".join(m.get("text", "") for m in chat["messages"] if not m.get("from_user"))
                    if chat.get("last_error"):
                        return chat["last_error"][:300]
                    return None if "periwinkle" in said.lower() else f"it said {said[:300]!r}"
        return f"no answer in {TIMEOUT} s"
    finally:
        client.close()
        daemon.terminate()
        try:
            daemon.wait(5)
        except subprocess.TimeoutExpired:
            daemon.kill()


def check(exe, agent, results):
    name = (AGENTS | EXTRA)[agent]
    cli = shutil.which(name)
    if not cli:
        results[agent] = f"{name} is not installed on this Mac"
        return
    for _ in range(2):
        root = tempfile.mkdtemp(prefix="diri-live-", dir="/tmp")  # short: a socket path has 104 bytes
        began = time.time()
        try:
            problem = ask(exe, agent, cli, root)
        except Exception as error:  # noqa: BLE001 (a check that breaks must not read as a pass)
            problem = f"the check itself failed: {error!r}"
        finally:
            shutil.rmtree(root, ignore_errors=True)
        results[agent] = problem
        if problem is None:
            print(f"ok    {agent} answered in {time.time() - began:.0f} s", flush=True)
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
