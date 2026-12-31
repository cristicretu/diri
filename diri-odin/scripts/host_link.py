"""The remote-host helper's protocol (rproto/rproto.odin) from the app's side, for the checks next to it."""
import queue, struct, subprocess, threading, time

HELLO, HELLO_OK, PING, PONG, LIST, SESSIONS, SPAWN, SPAWNED, ATTACH, ATTACHED, DATA, RESIZE, DETACH, KILL, EXITED, ERROR, REPO_FIND, REPO_FOUND, FG, STATS_REQ, STATS, SYNC_AUTH, AUTH_SYNCED, FOLDER_LIST, FOLDER_LISTED, REPO_LIST, REPO_LISTED = range(1, 28)
RETURN_SHELL, PIPE_STDIN, PLAIN = 1, 2, 4


def s(v): b = v if isinstance(v, bytes) else v.encode(); return struct.pack("<I", len(b)) + b


class Reader:
    def __init__(self, b): self.b, self.at = b, 0
    def get(self, f): v = struct.unpack_from("<" + f, self.b, self.at)[0]; self.at += struct.calcsize("<" + f); return v
    def raw(self): n = self.get("I"); self.at += n; return self.b[self.at - n:self.at]
    def str(self): return self.raw().decode("utf-8", "replace")


class Ended(Exception): pass


class Link:
    """One `serve`: what one ssh connection is."""
    def __init__(self, argv, env=None, cwd=None, minor=5, detail=True):
        self.detail = detail  # False: an error never quotes what a program wrote
        self.p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=None if detail else subprocess.DEVNULL, env=env, cwd=cwd, bufsize=0)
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
        if line != b"DIRI-READY\n":
            self.q.put((None, b""))
            return
        while (h := read(4)) is not None:
            body = read(struct.unpack("<I", h)[0])
            if body is None: break
            self.q.put((body[0], body[1:]))
        self.q.put((None, b""))

    def send(self, t, payload=b""): self.p.stdin.write(struct.pack("<IB", len(payload) + 1, t) + payload)

    def step(self, limit):
        try: t, body = self.q.get(timeout=max(limit, 0.01))
        except queue.Empty: return None, None
        if t is None: raise Ended("serve ended (exit %s)" % self.p.wait(15))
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
            assert time.time() < end, "timed out: %s; output: %r" % (what, {k: v[-600:] if self.detail else len(v) for k, v in self.out.items()})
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

    def folder(self, path):  # what it is, and the folders in it
        self.send(FOLDER_LIST, s(path)); r = self.wait(FOLDER_LISTED)
        assert r.str() == path
        return (r.str(), r.str(), r.str()), [r.str() for _ in range(r.get("I"))]

    def repos(self):
        self.send(REPO_LIST); r = self.wait(REPO_LISTED)
        return [(r.str(), r.str(), r.str()) for _ in range(r.get("I"))]

    def drop(self):  # the connection ends, as when ssh does
        self.p.stdin.close()
        self.p.wait(10)
