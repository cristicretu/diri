#!/usr/bin/env python3
"""Drives a built remote-host helper over its own protocol, as the app does at the far end of ssh:
terminals, agents that quit into a shell, a dropped link, chats on pipes, and facts about the host.
Runs on macOS, Linux and Windows with a home folder of its own; no ssh and no other machine.
usage: host_helper_e2e.py HELPER [--ssh USER@HOST]
--ssh starts it through an SSH server on this same computer (opt-in; CI does it on Windows, where that
server decides what outlives a connection). Then it uses the account's real home folder, and leaves
~/.diri-odin-host behind."""
import os, shutil, signal, struct, subprocess, sys, tempfile, time
import host_link
from host_link import *

WIN = os.name == "nt"
helper = os.path.abspath(sys.argv[1])
ssh = sys.argv[3] if sys.argv[2:3] == ["--ssh"] else None


def Link(home, minor=5):
    """One `serve`: what one ssh connection is."""
    if ssh: return host_link.Link(["ssh", "-T", "-o", "BatchMode=yes", "--", ssh, '"%s" serve ready' % helper], cwd=home, minor=minor)
    return host_link.Link([helper, "serve", "ready"], env=dict(os.environ, HOME=home, USERPROFILE=home, DIRI_HOST_TEST_OWNER=str(os.getpid())), cwd=home, minor=minor)


def py(code): return [sys.executable, "-u", "-c", code]
CR = "\r"
passed = []


def check(name):
    def run(f):
        t = time.time()
        f()
        passed.append(name)
        print("ok   %s (%.1f s)" % (name, time.time() - t), flush=True)
    return run


home = os.path.realpath(tempfile.mkdtemp(prefix="dh", dir=None if WIN else "/tmp"))
if WIN: os.makedirs(os.path.join(home, "AppData", "Roaming"), exist_ok=True)
link = Link(home)
try:
    @check("says what it is")
    def _():
        assert link.os == {"nt": "windows"}.get(os.name, sys.platform if sys.platform != "win32" else "windows"), link.os
        assert ssh or os.path.realpath(link.home) == home, (link.home, home)
        line = subprocess.run([helper, "probe"], capture_output=True, text=True).stdout
        assert line.startswith("diri-odin-host " + link.build), line

    @check("a login shell runs commands and takes a new size")
    def _():
        assert link.spawn("shell1") == ""
        if WIN:
            link.type("shell1", "echo ('sum=' + (40+2))" + CR); link.sees("shell1", "sum=42", 90)
            link.send(RESIZE, s("shell1") + struct.pack("<HH", 133, 41)); time.sleep(1)
            link.type("shell1", "echo ('w=' + [Console]::WindowWidth)" + CR); link.sees("shell1", "w=133")
        else:
            link.type("shell1", "echo sum''=42" + CR); link.sees("shell1", "sum=42")
            link.send(RESIZE, s("shell1") + struct.pack("<HH", 133, 41))
            link.type("shell1", "stty size" + CR); link.sees("shell1", "41 133")

    @check("says which program is in front")
    def _():
        link.until("the shell's name", lambda: any(n in link.fg.get("shell1", "").lower() for n in ("sh", "pwsh", "powershell")))
        assert not link.fg["shell1"].lower().endswith(".exe"), link.fg

    @check("a session outlives the connection, and comes back with what was missed")
    def _():
        global link
        assert link.spawn("ticker", py("import time\nfor i in range(400): print('tick', i, flush=True); time.sleep(.1)")) == ""
        link.sees("ticker", "tick 3")
        at = link.start["ticker"] + len(link.out["ticker"])
        link.drop(); time.sleep(2)
        link = Link(home)
        have = link.sessions()
        assert have["ticker"]["alive"] and have["shell1"]["alive"], have
        link.attach("ticker", at)
        assert link.start["ticker"] == at, "bytes were lost"
        seen = [0]
        link.sees("ticker", "tick 25")
        link.send(KILL, s("ticker")); time.sleep(1.5)
        assert "ticker" not in link.sessions()

    @check("an exit code arrives, with the last output before it")
    def _():
        assert link.spawn("exits", py("print('x' * 3000 + 'last-words', flush=True); raise SystemExit(7)")) == ""
        link.until("exit", lambda: "exits" in link.exits)
        assert link.exits["exits"] == 7, link.exits
        assert b"last-words" in link.out["exits"].replace(b"\r\n", b""), link.out["exits"][-300:]
        assert not link.sessions()["exits"]["alive"]

    @check("an agent that quits leaves a shell")
    def _():
        assert link.spawn("agent1", py("print('agent-done', flush=True)"), RETURN_SHELL) == ""
        link.sees("agent1", "agent-done")
        time.sleep(1)
        link.type("agent1", ("echo ('sh' + 'ell-here')" if WIN else "echo sh''ell-here") + CR); link.sees("agent1", "shell-here", 90)
        assert "agent1" not in link.exits

    @check("arguments, environment and folder reach the program as given")
    def _():
        d = os.path.join(home, "a folder é"); os.makedirs(d)
        odd = ['two words', 'quo"te', 'per%PATH%cent', 'caret^&|<>', 'back\\slash\\', 'ünï']
        code = "import os,sys,json; print('ARGS' + json.dumps([sys.argv[1:], os.environ['E2E_V'], os.getcwd()]) + 'END', flush=True); sys.stdin.read()"
        assert link.spawn("args1", py(code) + odd, PIPE_STDIN, ["E2E_V=a=b c"], d.replace("\\", "/")) == ""
        link.sees("args1", "END")
        import json
        got = json.loads(link.out["args1"].split(b"ARGS")[1].split(b"END")[0].replace(b"\r\n", b""))
        assert got[0] == odd and got[1] == "a=b c" and os.path.realpath(got[2]) == os.path.realpath(d), got

    @check("a chat reads its input from a pipe")
    def _():
        code = "import sys\nprint('tty', sys.stdin.isatty(), flush=True)\nfor l in sys.stdin: print('got', len(l), l[:20].strip(), flush=True)"
        assert link.spawn("chat1", py(code), PIPE_STDIN, attach=False) == ""
        link.attach("chat1")
        link.sees("chat1", "tty False")
        link.type("chat1", '{"a":1}\n'); link.sees("chat1", 'got 8 {"a":1}')
        link.type("chat1", "y" * 70000 + "\n"); link.sees("chat1", "got 70001")
        if WIN:
            assert b"\x1b" not in link.out["chat1"], "a console is in between"

    @check("long lines of a chat arrive whole")
    def _():
        # Windows calls the empty input a terminal too, so there it is read either way.
        code = "import sys, json, os\nprint('in', len(sys.stdin.read()) if os.name == 'nt' or not sys.stdin.isatty() else 'tty', flush=True)\nprint(json.dumps({'t': 'word ' * 4000}), flush=True)\nsys.stderr.write('on stderr\\n')"
        assert link.spawn("plain1", py(code), PLAIN) == ""
        link.until("exit", lambda: "plain1" in link.exits)
        out = link.out["plain1"].replace(b"\r\n", b"\n")
        assert (b"in 0\n" if WIN else b"in tty\n") in out, out[:200]
        assert b'{"t": "' + b"word " * 4000 + b'"}\n' in out, (len(out), out[:300])
        assert b"on stderr\n" in out and link.exits["plain1"] == 0

    @check("an app from before this helper still works with it")
    def _():
        old = Link(home, minor=3)
        code = "import sys\nfor l in sys.stdin: print('got', l.strip(), flush=True)"
        assert old.spawn("old1", py(code), PIPE_STDIN) == ""
        old.type("old1", "hello\n"); old.sees("old1", "got hello")
        old.send(KILL, s("old1")); time.sleep(0.5); old.drop()

    @check("a program that isn't there is an answer, not a hang")
    def _():
        err = link.spawn("nope1", ["no-such-program-here"])
        if WIN: assert "no-such-program-here" in err, err
        else: link.until("exit", lambda: link.exits.get("nope1") == 127)

    @check("facts about the host")
    def _():
        link.send(STATS_REQ); r = link.wait(STATS)
        cores, load, total, avail = r.get("H"), r.get("I"), r.get("Q"), r.get("Q")
        assert cores > 0 and total > 0 and (avail > 0 or sys.platform == "darwin"), (cores, total, avail)  # macOS: unknown

    @check("stats, list, and another serve do not kick an attached session")
    def _():
        assert link.spawn("stream1", py("import time\nfor i in range(400): print('beat', i, flush=True); time.sleep(.1)")) == ""
        link.sees("stream1", "beat 2")
        if not ssh: os.makedirs(os.path.join(home, ".diri-odin-host", "bin"), exist_ok=True)
        link.send(STATS_REQ)
        link.send(LIST)
        other = Link(home)
        assert other.sessions()["stream1"]["alive"]
        other.send(STATS_REQ); other.wait(STATS)
        other.drop()
        got_stats, got_list = False, False
        end = time.time() + 15
        while time.time() < end:
            t, r = link.step(0.2)
            assert t != DETACH, "holder_alive kicked an attached session: %r" % (r.str(),)
            if t == STATS: got_stats = True
            if t == SESSIONS: got_list = True
            if got_stats and got_list and b"beat 12" in link.out["stream1"]: break
        assert got_stats and got_list and b"beat 12" in link.out["stream1"], (got_stats, got_list)
        link.send(KILL, s("stream1")); time.sleep(0.5)

    if not ssh:  # these write in the home folder
        @check("an agent installed meanwhile is found when asked again")
        def _():
            def agents(again=False):
                link.send(STATS_REQ, b"\x01" if again else b"")
                end = time.time() + 40
                while True:
                    r = link.wait(STATS); r.b, r.at = r.b, r.at + struct.calcsize("<HIQQQQQI")
                    found, ready = r.str(), r.get("B")
                    if ready: return found
                    assert time.time() < end, "never ready"
                    time.sleep(.5); link.send(STATS_REQ)
            was = agents()
            d = os.path.join(home, ".local", "bin"); os.makedirs(d, exist_ok=True)
            exe = os.path.join(d, "codex.cmd" if WIN else "codex")
            with open(exe, "w") as f: f.write("@echo codex-cli 9.8.7\r\n" if WIN else "#!/bin/sh\necho codex-cli 9.8.7\n")
            os.chmod(exe, 0o700)
            assert agents() == was, "looked without being asked"
            now = agents(True)
            assert "codex" in now and (was and "codex" in was or "codex 9.8.7" in now), now

        @check("a sign-in is written for this account only")
        def _():
            body = b'{"claudeAiOauth":{"accessToken":"made-up"}}'
            link.send(SYNC_AUTH, struct.pack("<I", 9) + s("claude") + s("e2e") + s(body)); r = link.wait(AUTH_SYNCED)
            assert r.get("I") == 9 and r.get("B") == 1, r.str()
            path = os.path.join(home, ".diri-odin-host", "auth", "claude", "e2e", ".credentials.json")
            with open(path, "rb") as f: assert f.read() == body
            if WIN:
                # Started from PowerShell 7, it would look for its modules among that one's.
                env = {k: v for k, v in os.environ.items() if k.lower() != "psmodulepath"}
                acl = subprocess.run(["powershell", "-NoProfile", "-Command", "$a=Get-Acl -LiteralPath '%s';$a.AreAccessRulesProtected;$a.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|%%{$_.IdentityReference.Value}" % path], env=env, capture_output=True, text=True).stdout.split()
                me = subprocess.run(["powershell", "-NoProfile", "-Command", "[Security.Principal.WindowsIdentity]::GetCurrent().User.Value"], env=env, capture_output=True, text=True).stdout.strip()
                assert acl[0] == "True" and set(acl[1:]) == {me, "S-1-5-18", "S-1-5-32-544"}, "%d entries" % len(acl)
            else: assert os.stat(path).st_mode & 0o777 == 0o600

        @check("folders to start in: the repositories, and what a path holds")
        def _():
            at = link.home.replace("\\", "/")
            def repo(name, url=None):
                d = os.path.join(home, *name.split("/")); os.makedirs(os.path.join(d, ".git"))
                with open(os.path.join(d, ".git", "HEAD"), "w") as f: f.write("ref: refs/heads/main\n")
                with open(os.path.join(d, ".git", "config"), "w") as f: f.write('[remote "origin"]\n\turl = %s\n' % url if url else "")
            repo("src/api", "git@github.com:acme/api.git"); repo("src/api/vendored"); repo("site"); repo("node_modules/dep"); repo("a/b/c/toodeep")
            open(os.path.join(home, "src", "a file"), "w").close(); os.makedirs(os.path.join(home, "src", ".hidden"))
            got = link.repos()
            assert got == [(at + "/site", "", "main"), (at + "/src/api", "github.com/acme/api", "main")], got
            for asked in ("~/src", "~/src/", at + "/src") + ((at.replace("/", "\\") + "\\src",) if WIN else ()):
                me, names = link.folder(asked)
                assert me == (at + "/src", "", "") and sorted(names) == [".hidden", "api"], (asked, me, names)
            assert link.folder("~/src/api")[0] == (at + "/src/api", "github.com/acme/api", "main")
            for missing in ("~/nope", "~/src/a file", "src", "", "~root"):
                assert link.folder(missing) == (("", "", ""), []), missing
            if not WIN:
                os.symlink(os.path.join(home, "src"), os.path.join(home, "site", "link"))
                assert "link" in link.folder("~/site")[1]
                assert link.folder("/")[0][0] == "/" and len(link.folder("/")[1]) > 3
            assert link.spawn("there1", py("import os; print('AT' + os.getcwd() + 'END', flush=True)"), cwd=at + "/src/api") == ""
            link.sees("there1", "api" + "END")

    @check("ending a session ends its programs")
    def _():
        mark = os.path.join(home, "beat")
        code = "import time,sys\nwhile True: open(sys.argv[1],'a').write('.'); time.sleep(.1)"
        assert link.spawn("beat1", py(code) + [mark]) == ""
        link.until("beats", lambda: os.path.exists(mark) and os.path.getsize(mark) > 2)
        link.send(KILL, s("beat1")); time.sleep(2)
        size = os.path.getsize(mark); time.sleep(1)
        assert os.path.getsize(mark) == size, "still running"

    if not WIN and not ssh:  # host/orphan.odin
        def pid_of(sid): return int(open(os.path.join(home, ".diri-odin-host", "s", sid + ".meta")).read().split("\npid=")[1].split()[0])
        def sock(sid): return os.path.join(home, ".diri-odin-host", "s", sid + ".sock")
        def alive(pid):
            try: os.kill(pid, 0); return True
            except ProcessLookupError: return False
        def gone(pid, limit=15):
            end = time.time() + limit
            while alive(pid) and time.time() < end: time.sleep(.1)
            return not alive(pid)

        @check("a holder nobody can reach again ends, any other stays")
        def _():
            l = Link(home)
            for sid, code in (("orph1", "print('bye')"), ("orph2", "print('bye')"), ("orph3", "import time; print('up', flush=True); time.sleep(600)")):
                assert l.spawn(sid, py(code)) == ""
            l.until("two ended", lambda: "orph1" in l.exits and "orph2" in l.exits); l.sees("orph3", "up")
            ended, kept, running = map(pid_of, ("orph1", "orph2", "orph3"))
            l.drop()
            os.unlink(sock("orph1")); os.unlink(sock("orph3"))
            try:
                assert gone(ended), "ended, no socket: still there"
                time.sleep(3)
                assert alive(kept), "its last output can still be asked for"
                assert alive(running), "a running program was ended"
            finally: os.kill(running, signal.SIGTERM)

        @check("a test's holders end with the test")
        def _():
            owner = subprocess.Popen(["sleep", "600"])
            l = host_link.Link([helper, "serve", "ready"], env=dict(os.environ, HOME=home, DIRI_HOST_TEST_OWNER=str(owner.pid)), cwd=home)
            mark = os.path.join(home, "child")
            assert l.spawn("owned1", py("import os,sys,time; open(sys.argv[1],'w').write(str(os.getpid())); print('up', flush=True); time.sleep(600)") + [mark]) == ""
            l.sees("owned1", "up")
            pid, child = pid_of("owned1"), int(open(mark).read())
            l.drop(); time.sleep(3)
            assert alive(pid), "ended before its owner"
            owner.kill(); owner.wait()
            assert gone(pid) and gone(child), "left behind"

    print("%d checks passed on %s %s" % (len(passed), link.os, link.arch))
finally:
    try:
        for sid in link.sessions(): link.send(KILL, s(sid))
        time.sleep(1); link.drop()
    except Exception as e: print("cleaning up:", e)
    shutil.rmtree(home, ignore_errors=True)
