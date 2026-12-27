#!/usr/bin/env python3
"""Whatever happens to the Mac, the next Diri start works.

Each scenario breaks a scratch daemon the way a real Mac does (power cut, SIGKILL from memory
pressure, a crash, two starts at once, files half written), then starts Diri the way the app does
and checks that it answers, every session is still there, and nothing was left wedged.

Uses daemon_handoff_e2e.py's scratch Env (own --sock/--state/HOME, fake `claude`), so it never
touches ~/.diri-odin or a real account.

usage: daemon_chaos_e2e.py BIN [--only NAME] [--root DIR] [--rounds N] [--jobs N]   (N at once)
"""

import concurrent.futures
import glob
import json
import os
import signal
import stat
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import daemon_handoff_e2e as h  # noqa: E402

# How long a start may take before a person would call Diri broken. GitHub's macOS runners are
# shared VMs, so CI gets more room. (On an M-series Mac big_state takes 0.4 s, the rest 0.05 s.)
START_BUDGET_S = 5.0 if os.environ.get("CI") else 2.0


def seed(env, threads=40, running_tid=None):
    body = "lorem ipsum dolor sit amet " * 40
    st = {"version": 1, "groups": [{"name": "w", "path": env.work}], "threads": []}
    for i in range(threads):
        st["threads"].append({
            "id": "t-%d" % i, "group_idx": 0, "title": "session %d" % i, "model_id": "claude-opus-5-5",
            "updated_at": 1797000000 + i, "claude_sid": "sid-%d" % i,
            "messages": [{"from_user": True, "text": "question %d" % i}, {"from_user": False, "text": body}],
        })
    json.dump(st, open(env.state, "w"))
    return ["t-%d" % i for i in range(threads)]


def spawn(env, binary, by="app"):
    return subprocess.Popen(
        [binary, "--daemon", "--sock", env.sock, "--state", env.state, "--started-by", by],
        env=env.env, stdout=env.log, stderr=env.log, start_new_session=True)


def connect_state(env, timeout):
    """Connects like the app and waits for the first state. Returns (client, seconds)."""
    t0 = time.time()
    end = t0 + timeout
    while time.time() < end:
        try:
            c = h.Client(env.sock)
        except OSError:
            time.sleep(0.02)
            continue
        try:
            c.send({"op": "get_state"})
            c.wait(lambda: c.state is not None, max(0.1, end - time.time()), "state")
            return c, time.time() - t0
        except AssertionError:
            c.close()
            time.sleep(0.05)
    raise AssertionError("no daemon answered within %.1fs" % timeout)


def thread_ids(c):
    return {th["id"] for th in (c.state or {}).get("threads", [])}


def kill_tree(pid):
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def daemons(env):
    """pids of daemons serving this scratch socket."""
    out = subprocess.run(["pgrep", "-f", "--", "--sock %s" % env.sock], capture_output=True, text=True).stdout
    return [int(p) for p in out.split()]


def wait_gone(pid, timeout=5):
    end = time.time() + timeout
    while h.alive(pid) and time.time() < end:
        time.sleep(0.02)
    return not h.alive(pid)


def finish(env):
    for p in daemons(env):
        kill_tree(p)
        try:
            os.kill(p, signal.SIGKILL)
        except ProcessLookupError:
            pass
    env.log.close()


def log_text(env):
    if not env.log.closed:
        env.log.flush()
    return open(os.path.join(env.root, "daemon.log"), errors="replace").read()


# ── Scenarios ────────────────────────────────────────────────────────────────

def sc_sigkill_idle(env, b):
    """Memory pressure / force quit SIGKILLs an idle daemon; the next start is clean."""
    tids = seed(env)
    p = spawn(env, b)
    c, _ = connect_state(env, 10)
    c.close()
    os.kill(p.pid, signal.SIGKILL)
    p.wait()
    # The socket file is left behind, exactly as after a real SIGKILL.
    assert os.path.exists(env.sock)
    spawn(env, b, "app-reconnect")
    c, dt = connect_state(env, START_BUDGET_S)
    assert set(tids) <= thread_ids(c), "sessions survived"
    c.close()
    return "restart %.2fs" % dt


def sc_power_cut_midturn(env, b):
    """Power cut while an agent streams: daemon and agent vanish at once."""
    seed(env, 5)
    p = spawn(env, b)
    c, _ = connect_state(env, 10)
    h.send_prompt(c, "", "SCEN_QUIT go", cwd=env.work)
    tid = h.thread_id_for(c, "SCEN_QUIT")
    env.marker(1)
    apid = env.agent_pid()
    c.close()
    os.kill(apid, signal.SIGKILL)
    os.kill(p.pid, signal.SIGKILL)
    p.wait()
    spawn(env, b)
    c, dt = connect_state(env, START_BUDGET_S)
    th = c.thread(tid)
    assert th is not None, "the interrupted session is still there"
    # Not stuck "running" with nothing behind it: either resumed (a new agent runs) or offered.
    def settled():
        c.pump(0.05)
        t = c.thread(tid) or {}
        if not t.get("running"):
            return True
        try:
            return os.path.exists(os.path.join(env.fake, "agent.pid")) and env.agent_pid() != apid and h.alive(env.agent_pid())
        except (OSError, ValueError):
            return False
    c.send({"op": "get_state"})
    c.wait(settled, 10, "turn resumed or stopped, not a ghost")
    env.go(1)
    env.go(2)
    c.close()
    return "restart %.2fs" % dt


def sc_orphan_agent(env, b):
    """Only the daemon dies (SIGKILL); its agent keeps going. The new daemon must not leave two
    agents on one conversation."""
    seed(env, 3)
    p = spawn(env, b)
    c, _ = connect_state(env, 10)
    h.send_prompt(c, "", "SCEN_QUIT go", cwd=env.work)
    tid = h.thread_id_for(c, "SCEN_QUIT")
    env.marker(1)
    apid = env.agent_pid()
    c.close()
    os.kill(p.pid, signal.SIGKILL)
    p.wait()
    spawn(env, b)
    c, dt = connect_state(env, START_BUDGET_S)
    time.sleep(3)  # let any auto-resume start
    c.pump(0.1)
    env.go(1)
    env.go(2)
    live = [pid for pid in {apid, env.agent_pid()} if h.alive(pid)]
    assert len(live) <= 1, "two agents on one conversation: %s" % live
    c.close()
    return "restart %.2fs, live agents %d" % (dt, len(live))


def replace_file(path, data):
    """How a save that a power cut interrupted looks: a new file renamed over the old one, with
    its data never reaching the disk. Diri never writes a saved file in place."""
    tmp = path + ".chaos"
    open(tmp, "wb").write(data)
    os.rename(tmp, path)


def corrupt_case(fn):
    def run(env, b):
        tids = seed(env)
        p = spawn(env, b)
        c, _ = connect_state(env, 10)
        c.close()
        os.kill(p.pid, signal.SIGKILL)
        p.wait()
        note = fn(env)
        spawn(env, b)
        c, dt = connect_state(env, START_BUDGET_S)
        got = thread_ids(c)
        missing = [t for t in tids if t not in got]
        assert not missing, "%d of %d sessions gone after %s" % (len(missing), len(tids), note)
        c.close()
        return "%s: restart %.2fs" % (note, dt)
    run.__doc__ = fn.__doc__
    return run


@corrupt_case
def sc_state_zeroed(env):
    """Power cut: APFS left state.json with its length but no data (all zero bytes)."""
    replace_file(env.state, b"\0" * os.path.getsize(env.state))
    return "zeroed state.json"


@corrupt_case
def sc_state_empty(env):
    """Power cut: state.json is empty."""
    replace_file(env.state, b"")
    return "empty state.json"


@corrupt_case
def sc_state_truncated(env):
    """Disk full / power cut: state.json cut off half way."""
    data = open(env.state, "rb").read()
    replace_file(env.state, data[: len(data) // 2])
    return "truncated state.json"


@corrupt_case
def sc_state_missing(env):
    """state.json gone (deleted, or a rename lost on power cut)."""
    os.remove(env.state)
    return "missing state.json"


@corrupt_case
def sc_leftover_tmp(env):
    """A save was cut off: its temp file is left next to state.json."""
    open(env.state + ".tmp.999.0", "wb").write(b'{"version":1,"threads":[{"id":')
    return "leftover tmp"


def sc_stale_marker_reused_pid(env, b):
    """After a reboot the old daemon's pid now belongs to something else (here: launchd, pid 1)."""
    tids = seed(env)
    open(os.path.join(env.root, "daemon.life"), "w").write("pid=1 build=old started=1797000000 by=app\n")
    open(env.sock, "w").close()  # a stale socket file from before the reboot
    spawn(env, b)
    c, dt = connect_state(env, START_BUDGET_S)
    assert set(tids) <= thread_ids(c)
    c.close()
    return "restart %.2fs" % dt


def sc_stale_handoff_file(env, b):
    """An update's handoff was cut off by a reboot: its file is left and the pid is reused."""
    tids = seed(env)
    left = env.state + ".handoff-1.json"
    open(left, "w").write('{"handoff":1,"listen_fd":5,"jobs":[{"pid":1,"stdout_fd":7}]}')
    spawn(env, b)
    c, dt = connect_state(env, START_BUDGET_S)
    assert set(tids) <= thread_ids(c)
    assert not os.path.exists(left), "the dead update's handoff file is cleaned up"
    c.close()
    return "restart %.2fs" % dt


def sc_double_start(env, b):
    """The app and a reconnect (or two app windows, or the phone gateway) start a daemon at the
    same moment. Exactly one must serve, and a client of it must never lose it."""
    seed(env, 60)
    rounds = 4
    for r in range(rounds):
        procs = [spawn(env, b, "race-%d" % i) for i in range(4)]
        c, _ = connect_state(env, 10)
        # The others wait up to 3 s for the lock, then leave. A slow runner reaches the lock late,
        # so wait for them to go rather than a fixed 4 s, and never accept fewer than one.
        deadline = time.time() + 12
        live = [p for p in procs if p.poll() is None]
        while len(live) > 1 and time.time() < deadline:
            time.sleep(0.2)
            live = [p for p in procs if p.poll() is None]
        assert len(live) == 1, "round %d: %d daemons running" % (r, len(live))
        # The client must still be talking to the one that serves.
        c.send({"op": "get_state"})
        c.state = None
        c.wait(lambda: c.state is not None, 3, "state from the survivor")
        c2, _ = connect_state(env, 3)
        c2.close()
        c.close()
        kill_tree(live[0].pid)
        live[0].wait()
    return "%d rounds of 4 racing starts" % rounds


def sc_slow_disk_big_state(env, b):
    """A long-used install (big state.json) right after a reboot: how long until the app sees it."""
    h.Env.seed_big_state(env, threads=1500)
    t0 = time.time()
    spawn(env, b)
    c, dt = connect_state(env, 30)
    n = len(thread_ids(c))
    c.close()
    assert dt < START_BUDGET_S, "first state after %.2fs" % dt
    return "%d sessions, %.1f MB, first state %.2fs" % (n, os.path.getsize(env.state) / 1e6, dt)


def sc_crash_on_start_loop(env, b):
    """A daemon that dies right after starting, again and again, must not take the sessions with it."""
    tids = seed(env)
    for i in range(3):
        p = spawn(env, b)
        connect_state(env, 10)[0].close()
        os.kill(p.pid, signal.SIGKILL)
        p.wait()
    spawn(env, b)
    c, dt = connect_state(env, START_BUDGET_S)
    assert set(tids) <= thread_ids(c)
    c.close()
    return "restart %.2fs" % dt


def sc_sigterm_logout(env, b):
    """Logout / restart sends SIGTERM: state saved, socket released, next start clean."""
    tids = seed(env)
    p = spawn(env, b)
    connect_state(env, 10)[0].close()
    os.kill(p.pid, signal.SIGTERM)
    assert p.wait(10) is not None
    spawn(env, b)
    c, dt = connect_state(env, START_BUDGET_S)
    assert set(tids) <= thread_ids(c)
    c.close()
    return "restart %.2fs" % dt


def sc_sigstop_hung(env, b):
    """A frozen daemon (stopped, as a stuck syscall would leave it) must not be mistaken for a live
    one forever by whoever starts next."""
    seed(env)
    p = spawn(env, b)
    connect_state(env, 10)[0].close()
    os.kill(p.pid, signal.SIGSTOP)
    try:
        t0 = time.time()
        try:
            c, dt = connect_state(env, 4)
            c.close()
            return "UNEXPECTED: a stopped daemon answered in %.2fs" % dt
        except AssertionError:
            pass
        # Starting another daemon must not steal the socket from under the frozen one either.
        q = spawn(env, b, "app-reconnect")
        time.sleep(4)
        status = "second daemon %s" % ("exited" if q.poll() is not None else "running")
    finally:
        os.kill(p.pid, signal.SIGCONT)
    c, dt = connect_state(env, START_BUDGET_S)
    c.close()
    return "%s; after SIGCONT answered in %.2fs" % (status, dt)


def sc_ping(env, b):
    """The app's watchdog: a running daemon answers a ping with its pid; a frozen one doesn't."""
    seed(env, 3)
    p = spawn(env, b)
    c, _ = connect_state(env, 10)
    c.send({"op": "ping"})
    pong = c.wait(lambda: next((e for e in c.events if e.get("ev") == "pong"), None), 3, "pong")
    assert pong["pid"] == p.pid and pong["start_us"] > 0, pong
    os.kill(p.pid, signal.SIGSTOP)
    try:
        c.events.clear()
        c.send({"op": "ping"})
        try:
            c.wait(lambda: any(e.get("ev") == "pong" for e in c.events), 2, "pong")
            raise AssertionError("a stopped daemon answered")
        except AssertionError as e:
            if "answered" in str(e):
                raise
    finally:
        os.kill(p.pid, signal.SIGCONT)
    c.wait(lambda: any(e.get("ev") == "pong" for e in c.events), 3, "pong after SIGCONT")
    c.close()
    return "pong pid %d" % p.pid


# ── A disk that fills up ─────────────────────────────────────────────────────
#
# HOME, the state and the journal are on a small disk image of their own, so the real disk is
# never filled. The stand-in agent's marker files and the log stay off it.

class SmallDisk:
    def __init__(self, env, mb=24):
        self.env = env
        self.img = env.root + ".dmg"
        self.mnt = os.path.join(env.root, "disk")
        if os.path.exists(self.img):
            os.remove(self.img)
        subprocess.run(["hdiutil", "create", "-quiet", "-size", "%dm" % mb, "-fs", "APFS", "-volname", "diri-chaos", self.img], check=True)
        os.mkdir(self.mnt)
        subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-owners", "on", "-mountpoint", self.mnt, self.img], check=True)
        os.rename(env.home, env.home + ".off")
        home = os.path.join(self.mnt, "h")
        subprocess.run(["cp", "-R", env.home + ".off", home], check=True)
        env.home = home
        env.state = os.path.join(self.mnt, "d", "state.json")
        os.mkdir(os.path.dirname(env.state))
        env.env["HOME"] = home
        env.env["PATH"] = os.path.join(home, ".local", "bin") + ":/usr/bin:/bin:/usr/sbin:/sbin"
        h.refuse_real_daemon(env.state, env.home)

    def fill(self):
        """Leaves no room at all: big pieces first, then down to single bytes."""
        f = os.open(os.path.join(self.mnt, "filler"), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        n = 1 << 20
        while n:
            try:
                os.write(f, b"x" * n)
                os.fsync(f)
            except OSError:
                n //= 2
        os.close(f)
        try:
            with open(os.path.join(self.mnt, "probe"), "wb") as p:
                p.write(b"y" * 65536)
                p.flush()
                os.fsync(p.fileno())
        except OSError:
            return
        finally:
            try:
                os.remove(os.path.join(self.mnt, "probe"))
            except OSError:
                pass
        raise AssertionError("the test disk isn't full")

    def free(self):
        os.remove(os.path.join(self.mnt, "filler"))

    def gone(self):
        for _ in range(20):
            if subprocess.run(["hdiutil", "detach", "-quiet", "-force", self.mnt]).returncode == 0:
                break
            time.sleep(0.5)
        os.remove(self.img)


def on_small_disk(fn):
    def run(env, b):
        disk = SmallDisk(env)
        try:
            return fn(env, b, disk)
        finally:
            finish(env)
            disk.gone()
    run.__doc__ = fn.__doc__
    return run


def disk_json(env):
    try:
        return json.load(open(env.state))
    except (OSError, ValueError):
        return None


def told(c):
    """Whether the app was told that changes aren't being saved."""
    for ev in reversed(c.events):
        if ev.get("ev") == "state":
            return bool(ev.get("unsaved"))
    return False
# ── The agent can't reach its model ──────────────────────────────────────────

# Answers every message while FAKE_DIR/offline isn't there. While it is, it fails the way the real
# CLI does once its own retries are used up.
OFFLINE_CLAUDE = r'''#!/usr/bin/env python3
import json, os, sys, time
D = os.environ["FAKE_DIR"]
if "--input-format" not in sys.argv: print("Fake title"); sys.exit(0)
first = json.loads(sys.stdin.readline())
while first.get("type") == "control_request": first = json.loads(sys.stdin.readline())  # Diri's own can come first
text = first["message"]["content"]
if not isinstance(text, str): text = " ".join(b.get("text", "") for b in text)
word = text.split("\n")[-1].strip()[:60]
open(os.path.join(D, "asked"), "a").write(word + "\n")
def out(o): sys.stdout.write(json.dumps(o, separators=(",", ":")) + "\n"); sys.stdout.flush()
out({"type": "system", "subtype": "init", "session_id": "sess-off"})
time.sleep(0.3)
if os.path.exists(os.path.join(D, "offline")):
    say = open(os.path.join(D, "offline")).read()
    out({"type": "assistant", "message": {"model": "<synthetic>", "role": "assistant", "content": [{"type": "text", "text": say}]}, "session_id": "sess-off"})
    out({"type": "result", "subtype": "success", "is_error": True, "result": say, "session_id": "sess-off"})
    if os.path.exists(os.path.join(D, "lingers")): time.sleep(6)  # its reply is over, its process isn't
    sys.exit(1)
out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "answer to " + word}}})
out({"type": "result", "subtype": "success", "is_error": False, "result": "", "session_id": "sess-off"})
'''


def asked(env):
    try:
        return open(os.path.join(env.fake, "asked")).read().splitlines()
    except OSError:
        return []


def sc_outage_agent_lingers(env, b):
    open(os.path.join(env.fake, "lingers"), "w").close()
    return sc_outage_keeps_the_queue(env, b)


def sc_outage_daemon_killed(env, b):
    """The daemon dies during the wait: the next one goes on with it."""
    seed(env, 2)
    open(os.path.join(env.home, ".local", "bin", "claude"), "w").write(OFFLINE_CLAUDE)
    off = os.path.join(env.fake, "offline")
    open(off, "w").write("API Error: Unable to connect to API (ENOTFOUND)")
    env.env["DIRI_TEST_NETWORK_RETRY_S"] = "3"
    p = spawn(env, b)
    c, _ = connect_state(env, 10)
    h.send_prompt(c, "", "first", cwd=env.work)
    tid = h.thread_id_for(c, "first")
    c.send({"op": "send", "thread_id": tid, "prompt": "second", "model_id": "", "cwd": env.work, "group_idx": 0, "queue": True})
    c.wait(lambda: "Diri continues" in (c.thread(tid) or {}).get("last_error", ""), 10, "it says it goes on by itself")
    c.close()
    os.kill(p.pid, signal.SIGKILL)
    p.wait()
    os.remove(off)
    spawn(env, b)
    c, _ = connect_state(env, 10)
    def answered():
        c.send({"op": "get_state"})
        c.pump(0.2)
        return any("answer to second" in t for t in texts(c, tid))
    c.wait(answered, 20, "the waiting message answered")
    assert asked(env).count("second") == 1, "sent twice: %s" % asked(env)
    c.close()


def sc_outage_close_reopen(env, b):
    """Closed while it waits for the connection: it doesn't go on, not even after a restart, and not
    when it is opened again either."""
    seed(env, 2)
    open(os.path.join(env.home, ".local", "bin", "claude"), "w").write(OFFLINE_CLAUDE)
    open(os.path.join(env.fake, "offline"), "w").write("API Error: Unable to connect to API (ENOTFOUND)")
    env.env["DIRI_TEST_NETWORK_RETRY_S"] = "2"
    spawn(env, b)
    c, _ = connect_state(env, 10)
    h.send_prompt(c, "", "first", cwd=env.work)
    tid = h.thread_id_for(c, "first")
    c.wait(lambda: "Diri continues" in (c.thread(tid) or {}).get("last_error", ""), 10, "it says it goes on by itself")
    c.send({"op": "delete_thread", "thread_id": tid})
    c.wait(lambda: c.thread(tid) is None, 5, "closed")
    n = len(asked(env))
    c.send({"op": "journal_reopen", "thread_id": tid})
    c.wait(lambda: c.thread(tid) is not None, 5, "open again")
    end = time.time() + 4
    while time.time() < end:
        c.pump(0.2)
    assert len(asked(env)) == n, "it went on though it was closed"
    assert "Diri continues" not in c.thread(tid).get("last_error", ""), "it still says it goes on"
    c.close()


def sc_outage_keeps_the_queue(env, b):
    """The connection goes while messages wait their turn. They keep waiting, the chat goes on by
    itself when the connection is back, and each message is then answered once, in order."""
    seed(env, 2)
    open(os.path.join(env.home, ".local", "bin", "claude"), "w").write(OFFLINE_CLAUDE)
    off = os.path.join(env.fake, "offline")
    open(off, "w").write("API Error: Unable to connect to API (ENOTFOUND)")
    env.env["DIRI_TEST_NETWORK_RETRY_S"] = "2"
    spawn(env, b)
    c, _ = connect_state(env, 10)
    h.send_prompt(c, "", "first", cwd=env.work)
    tid = h.thread_id_for(c, "first")
    for w in ("second", "third", "fourth"):
        c.send({"op": "send", "thread_id": tid, "prompt": w, "model_id": "", "cwd": env.work, "group_idx": 0, "queue": True})
    end = time.time() + (11 if os.path.exists(os.path.join(env.fake, "lingers")) else 5)
    while time.time() < end:
        c.pump(0.2)
        if "fourth" in asked(env):
            break
    burned = [w for w in asked(env) if w in ("second", "third", "fourth")]
    assert not burned, "sent into the outage, never answered: %s" % ", ".join(burned)
    os.remove(off)
    def answered():
        c.send({"op": "get_state"})
        c.pump(0.2)
        return all(any("answer to " + w in t for t in texts(c, tid)) for w in ("second", "third", "fourth"))
    c.wait(answered, 20, "every waiting message answered")
    order = [w for w in asked(env) if w in ("second", "third", "fourth")]
    assert order == ["second", "third", "fourth"], "once each, in order: %s" % order
    c.close()
    return "%d tries" % len(asked(env))


def texts(c, tid):
    return [m.get("text", "") for m in (c.thread(tid) or {}).get("messages", [])]


def wait_saved(env, tid, want, timeout, what):
    """state.json on disk holds `want` in that chat, with nobody doing anything."""
    end = time.time() + timeout
    while time.time() < end:
        st = disk_json(env)
        for th in (st or {}).get("threads", []):
            if th["id"] == tid and any(want in m.get("text", "") for m in th.get("messages", [])):
                return
        time.sleep(0.05)
    raise AssertionError("%s: not on the disk %gs later" % (what, timeout))


WHOLE = "".join("w%d " % i for i in range(40))


@on_small_disk
def sc_disk_fills_midturn(env, b, disk):
    """The disk fills while a reply streams. The old state stays whole, the app is told, and once
    there is room again the reply is saved with nobody doing anything."""
    tids = seed(env, 5)
    p = spawn(env, b)
    c, _ = connect_state(env, 10)
    h.send_prompt(c, "", "SCEN_QUIT go", cwd=env.work)
    tid = h.thread_id_for(c, "SCEN_QUIT")
    env.marker(1)
    disk.fill()
    env.go(1)
    env.go(2)
    h.wait_done(c, tid)
    st = disk_json(env)
    assert st and set(tids) <= {t["id"] for t in st["threads"]}, "the save on disk is still whole"
    c.wait(lambda: told(c), 5, "word that nothing is being saved")
    disk.free()
    wait_saved(env, tid, WHOLE, 10, "the finished reply, once there was room")
    c.wait(lambda: not told(c), 5, "word that saving works again")
    c.close()
    os.kill(p.pid, signal.SIGKILL)
    p.wait()
    spawn(env, b)
    c, dt = connect_state(env, START_BUDGET_S)
    assert WHOLE in texts(c, tid), "the reply survived: %r" % texts(c, tid)
    assert set(tids) <= thread_ids(c)
    c.close()
    return "restart %.2fs" % dt


@on_small_disk
def sc_disk_full_before_start(env, b, disk):
    """Diri starts with no room at all. It works, keeps the old chats, and saves later."""
    tids = seed(env, 5)
    before = open(env.state, "rb").read()
    disk.fill()
    p = spawn(env, b)
    c, _ = connect_state(env, 10)
    assert set(tids) <= thread_ids(c)
    env.go(1)
    env.go(2)
    h.send_prompt(c, "", "SCEN_QUIT go", cwd=env.work)
    tid = h.thread_id_for(c, "SCEN_QUIT")
    h.wait_done(c, tid)
    assert open(env.state, "rb").read() == before, "a full disk changed the saved state"
    disk.free()
    wait_saved(env, tid, WHOLE, 10, "the chat, once there was room")
    # And what is written from here on is kept by the journal too.
    h.send_prompt(c, "", "SCEN_QUIT again", cwd=env.work)
    tid2 = h.thread_id_for(c, "SCEN_QUIT again")
    h.wait_done(c, tid2)
    c.close()
    os.kill(p.pid, signal.SIGKILL)
    p.wait()
    log = open(os.path.join(os.path.dirname(env.state), "journal", "threads.jsonl")).read()
    assert "SCEN_QUIT again" in log, "the journal works again without a restart"
    spawn(env, b)
    c, dt = connect_state(env, START_BUDGET_S)
    assert WHOLE in texts(c, tid) and WHOLE in texts(c, tid2)
    c.close()
    return "restart %.2fs" % dt


@on_small_disk
def sc_disk_full_journal(env, b, disk):
    """The journal's records are whole after the disk was full: a piece of one must not swallow the
    next, and what couldn't be written while it was full comes later."""
    seed(env, 3)
    p = spawn(env, b)
    c, _ = connect_state(env, 10)
    disk.fill()
    env.go(1)
    env.go(2)
    sent = []
    for i in range(6):
        h.send_prompt(c, "", "SCEN_QUIT full %d " % i + "long " * (300 * (i + 1)), cwd=env.work)
        sent.append(h.thread_id_for(c, "SCEN_QUIT full %d " % i))
        h.wait_done(c, sent[-1])
    disk.free()
    h.send_prompt(c, "", "SCEN_QUIT after", cwd=env.work)
    after = h.thread_id_for(c, "SCEN_QUIT after")
    h.wait_done(c, after)
    time.sleep(2)
    c.close()
    os.kill(p.pid, signal.SIGKILL)
    p.wait()
    jdir = os.path.join(os.path.dirname(env.state), "journal")
    for name in ("threads.jsonl", "stream.jsonl"):
        for n, line in enumerate(open(os.path.join(jdir, name)).read().splitlines()):
            try:
                json.loads(line)
            except ValueError:
                raise AssertionError("%s line %d is cut short, or two records in one: %.60r" % (name, n + 1, line))
    # The worst case: the state files are lost and only the journal is left.
    for f in (env.state, env.state + ".prev"):
        if os.path.exists(f):
            os.remove(f)
    spawn(env, b)
    c, dt = connect_state(env, START_BUDGET_S)
    for tid in sent + [after]:
        assert WHOLE in texts(c, tid), "a chat from the journal alone: %s" % tid
    c.close()
    return "restart %.2fs" % dt


def sc_folder_read_only(env, b):
    """Diri's folder can't be written for a while. Same promises as a full disk."""
    tids = seed(env, 5)
    os.makedirs(os.path.join(env.root, "d"))
    old, env.state = env.state, os.path.join(env.root, "d", "state.json")
    os.rename(old, env.state)
    p = spawn(env, b)
    c, _ = connect_state(env, 10)
    d = os.path.dirname(env.state)
    os.chflags(d, stat.UF_IMMUTABLE)  # Diri puts back the folder's own permissions, but not this
    try:
        env.go(1)
        env.go(2)
        h.send_prompt(c, "", "SCEN_QUIT go", cwd=env.work)
        tid = h.thread_id_for(c, "SCEN_QUIT")
        h.wait_done(c, tid)
        c.wait(lambda: told(c), 5, "word that nothing is being saved")
    finally:
        os.chflags(d, 0)
    wait_saved(env, tid, WHOLE, 10, "the chat, once the folder could be written")
    c.close()
    os.kill(p.pid, signal.SIGKILL)
    p.wait()
    spawn(env, b)
    c, dt = connect_state(env, START_BUDGET_S)
    assert WHOLE in texts(c, tid) and set(tids) <= thread_ids(c)
    c.close()
    return "restart %.2fs" % dt


SCENARIOS = [
    ("ping", sc_ping),
    ("sigkill_idle", sc_sigkill_idle),
    ("power_cut_midturn", sc_power_cut_midturn),
    ("orphan_agent", sc_orphan_agent),
    ("state_zeroed", sc_state_zeroed),
    ("state_empty", sc_state_empty),
    ("state_truncated", sc_state_truncated),
    ("state_missing", sc_state_missing),
    ("leftover_tmp", sc_leftover_tmp),
    ("stale_marker_reused_pid", sc_stale_marker_reused_pid),
    ("stale_handoff_file", sc_stale_handoff_file),
    ("double_start", sc_double_start),
    ("double_start_2", sc_double_start),
    ("big_state", sc_slow_disk_big_state),
    ("crash_loop", sc_crash_on_start_loop),
    ("sigterm_logout", sc_sigterm_logout),
    ("sigstop_hung", sc_sigstop_hung),
    ("disk_fills_midturn", sc_disk_fills_midturn),
    ("disk_full_before_start", sc_disk_full_before_start),
    ("disk_full_journal", sc_disk_full_journal),
    ("folder_read_only", sc_folder_read_only),
    ("outage_keeps_the_queue", sc_outage_keeps_the_queue),
    ("outage_agent_lingers", sc_outage_agent_lingers),
    ("outage_close_reopen", sc_outage_close_reopen),
    ("outage_daemon_killed", sc_outage_daemon_killed),
]


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        return 2
    b = os.path.abspath(args[0])
    only = args[args.index("--only") + 1].split(",") if "--only" in args else None
    root = args[args.index("--root") + 1] if "--root" in args else "/tmp/diri-chaos"
    rounds = int(args[args.index("--rounds") + 1]) if "--rounds" in args else 1
    jobs = int(args[args.index("--jobs") + 1]) if "--jobs" in args else 1

    def run(job):
        name, fn = job
        failed = 0
        env = h.Env(root, name, (b, b))
        env.env["DIRI_DAEMON_NO_LAUNCHD"] = "1"
        # Only the fake agents: the real ones on this Mac's PATH must never run here.
        env.env["PATH"] = os.path.join(env.home, ".local", "bin") + ":/usr/bin:/bin:/usr/sbin:/sbin"
        env.env["DIRI_NO_LOGIN_SHELL"] = "1"
        t0 = time.time()
        try:
            note = fn(env, b)
            print("ok    %-26s %5.1fs  %s" % (name, time.time() - t0, note or ""), flush=True)
        except AssertionError as e:
            failed += 1
            print("FAIL  %-26s %5.1fs  %s" % (name, time.time() - t0, e), flush=True)
            tail = log_text(env).strip().splitlines()[-6:]
            for line in tail:
                print("        | " + line[:200])
        except (OSError, subprocess.CalledProcessError) as e:
            failed += 1
            print("FAIL  %-26s %5.1fs  %r" % (name, time.time() - t0, e), flush=True)
        finally:
            finish(env)
        return failed

    todo = [(n, f) for n, f in SCENARIOS if not only or n in only]
    # The longest first, so that nothing waits for it at the end.
    todo.sort(key=lambda job: not job[0].startswith("double_start"))
    alone = [job for job in todo if job[0] == "big_state"]  # it is timed: nothing may run beside it
    todo = [job for job in todo if job not in alone]
    with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
        failed = sum(sum(map(run, alone)) + sum(pool.map(run, todo)) for _ in range(rounds))
    print("%d failed" % failed)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
