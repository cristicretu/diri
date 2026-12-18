#!/usr/bin/env python3
"""Drives a built remote-host helper over its own protocol, as the app does at the far end of ssh:
terminals, agents that quit into a shell, a dropped link, chats on pipes, and facts about the host.
Runs on macOS, Linux and Windows with a home folder of its own; no ssh and no other machine.
usage: host_helper_e2e.py HELPER [--ssh USER@HOST]
--ssh starts it through an SSH server on this same computer (opt-in; CI does it on Windows, where that
server decides what outlives a connection). Then it uses the account's real home folder, and leaves
~/.diri-odin-host behind."""
import os, queue, shutil, struct, subprocess, sys, tempfile, threading, time

WIN = os.name == "nt"
helper = os.path.abspath(sys.argv[1])
ssh = sys.argv[3] if sys.argv[2:3] == ["--ssh"] else None
HELLO, HELLO_OK, PING, PONG, LIST, SESSIONS, SPAWN, SPAWNED, ATTACH, ATTACHED, DATA, RESIZE, DETACH, KILL, EXITED, ERROR, REPO_FIND, REPO_FOUND, FG, STATS_REQ, STATS = range(1, 22)
RETURN_SHELL, PIPE_STDIN, PLAIN = 1, 2, 4


def s(v): b = v if isinstance(v, bytes) else v.encode(); return struct.pack("<I", len(b)) + b


class Reader:
    def __init__(self, b): self.b, self.at = b, 0
    def get(self, f): v = struct.unpack_from("<" + f, self.b, self.at)[0]; self.at += struct.calcsize("<" + f); return v
    def raw(self): n = self.get("I"); self.at += n; return self.b[self.at - n:self.at]
    def str(self): return self.raw().decode("utf-8", "replace")


class Link:
    """One `serve`: what one ssh connection is."""
    def __init__(self, home, minor=5):
        env = dict(os.environ, HOME=home, USERPROFILE=home)
        argv = ["ssh", "-T", "-o", "BatchMode=yes", "--", ssh, '"%s" serve ready' % helper] if ssh else [helper, "serve", "ready"]
        self.p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=None if ssh else env, cwd=home, bufsize=0)
        self.q, self.out, self.start, self.exits, self.fg = queue.Queue(), {}, {}, {}, {}
        threading.Thread(target=self.pump, daemon=True).start()
        self.send(HELLO, struct.pack("<IHH", 0x49524944, 1, minor) + s("e2e"))
        r = self.wait(HELLO_OK)
        r.get("H"); self.minor = r.get("H"); self.build, self.os, self.arch, self.home = r.str(), r.str(), r.str(), r.str()

    def pump(self):
        def read(n):
            b = b""
            while len(b) < n:
                got = self.p.stdout.read(n - len(b))
                if not got: return None
                b += got
            return b
        line = b""
        while line[-1:] != b"\n" and (b := read(1)): line += b
        assert line == b"DIRI-READY\n", line
        while (h := read(4)) is not None:
            body = read(struct.unpack("<I", h)[0])
            if body is None: break
            self.q.put((body[0], body[1:]))
        self.q.put((None, b""))

    def send(self, t, payload=b""): self.p.stdin.write(struct.pack("<IB", len(payload) + 1, t) + payload)

    def step(self, limit):
        try: t, body = self.q.get(timeout=max(limit, 0.01))
        except queue.Empty: return None, None
        if t is None: raise SystemExit("FAIL: serve ended (exit %s)" % self.p.wait(5))
        r = Reader(body)
        if t == DATA:
            sid, seq, b = r.str(), r.get("Q"), r.raw()
            have = self.start[sid] + len(self.out[sid])
            assert seq == have, "bytes out of order: got %d, expected %d" % (seq, have)
            self.out[sid] += b
            if b"\x1b[6n" in b: self.type(sid, "\x1b[1;1R")  # where the cursor is: a terminal answers
        elif t == ATTACHED:
            sid, ok, at, err = r.str(), r.get("B"), r.get("Q"), r.str()
            assert ok, "attach: " + err
            self.start[sid], self.out[sid] = at, b""
        elif t == EXITED: sid = r.str(); self.exits[sid] = r.get("i")
        elif t == FG: sid, pid = r.str(), r.get("i"); self.fg[sid] = r.str()
        return t, Reader(body)

    def wait(self, want, limit=30):
        end = time.time() + limit
        while time.time() < end:
            t, r = self.step(end - time.time())
            if t == want: return r
        raise AssertionError("no message %d" % want)

    def until(self, what, test, limit=40):
        end = time.time() + limit
        while not test():
            assert time.time() < end, "timed out: %s; output: %r" % (what, {k: v[-600:] for k, v in self.out.items()})
            self.step(0.2)

    def spawn(self, sid, argv=(), flags=0, env=(), cwd="", attach=True, cols=100, rows=30):
        self.send(SPAWN, struct.pack("<I", 7) + s(sid) + s("Shell") + s("e2e") + struct.pack("<H", len(argv)) + b"".join(map(s, argv)) + s(cwd)
                  + struct.pack("<H", len(env)) + b"".join(map(s, env)) + struct.pack("<HHB", cols, rows, flags) + s(""))
        r = self.wait(SPAWNED, 60)
        r.get("I"); r.str(); ok, err = r.get("B"), r.str()
        if ok and attach: self.attach(sid)
        return err if not ok else ""

    def attach(self, sid, at=0, cols=100, rows=30): self.send(ATTACH, s(sid) + struct.pack("<QHH", at, cols, rows)); self.wait(ATTACHED)
    def type(self, sid, text): self.send(DATA, s(sid) + struct.pack("<Q", 0) + s(text))
    def sees(self, sid, text, limit=40): self.until("%r in %s" % (text, sid), lambda: text.encode() in self.out[sid], limit)

    def sessions(self):
        self.send(LIST)
        r, out = self.wait(SESSIONS), {}
        for _ in range(r.get("I")):
            sid = r.str(); r.str(); r.str(); cwd = r.str(); r.str(); r.get("q")
            out[sid] = dict(cwd=cwd, alive=r.get("B") == 1, code=r.get("i"), build=r.str())
        return out

    def drop(self):  # the connection ends, as when ssh does
        self.p.stdin.close()
        self.p.wait(10)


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
            link.type("shell1", "echo sum=$((40+2))" + CR); link.sees("shell1", "sum=42")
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
        code = "import sys, json\nprint('in', len(sys.stdin.read()) if not sys.stdin.isatty() else 'tty', flush=True)\nprint(json.dumps({'t': 'word ' * 4000}), flush=True)\nsys.stderr.write('on stderr\\n')"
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

    @check("ending a session ends its programs")
    def _():
        mark = os.path.join(home, "beat")
        code = "import time,sys\nwhile True: open(sys.argv[1],'a').write('.'); time.sleep(.1)"
        assert link.spawn("beat1", py(code) + [mark]) == ""
        link.until("beats", lambda: os.path.exists(mark) and os.path.getsize(mark) > 2)
        link.send(KILL, s("beat1")); time.sleep(2)
        size = os.path.getsize(mark); time.sleep(1)
        assert os.path.getsize(mark) == size, "still running"

    print("%d checks passed on %s %s" % (len(passed), link.os, link.arch))
finally:
    try:
        for sid in link.sessions(): link.send(KILL, s(sid))
        time.sleep(1); link.drop()
    except (Exception, SystemExit) as e: print("cleaning up:", e)
    shutil.rmtree(home, ignore_errors=True)
