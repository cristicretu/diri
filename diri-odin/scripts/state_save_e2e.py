#!/usr/bin/env python3
"""state.json is written less often, and nothing is lost for it (src/state_save.odin).

  kill   A scratch daemon with stand-in agents works at random and is killed at a random moment. Then
         Diri starts again, and everything the app had been shown must be there: chats, messages,
         finished replies to the letter with their time, titles, waiting messages, session ids,
         answered approvals and their rules, pins, closed and reopened chats.
         --power         a power cut instead: whatever wasn't fsynced is gone too (macOS)
         --upgrade BIN   the daemon also hands over to this build while agents write
         --resume        cut-off turns go on by themselves, as they do by default: once each
         --then BIN      this build starts after the kill, as for someone who goes back a version
  bytes  What the daemon writes for the same scripted hour-in-small, with a history of a real size.

usage: state_save_e2e.py kill BIN [--rounds N] [--jobs N] [--seed N] [--power] [--resume] [--upgrade BIN] [--then BIN]
       state_save_e2e.py bytes BIN [BIN ...] [--runs N] [--secs N]
"""
import collections, concurrent.futures, ctypes, json, os, random, re, shutil, signal, subprocess, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import daemon_handoff_e2e as h  # noqa: E402

MODEL = "claude-opus-5-5"
ROOT = "/tmp/diri-save"

# The prompt says what to do: "<name> n=<words> gap=<s> tool=<0|1> ask=<0|1>". Every word is numbered.
AGENT = r'''#!/usr/bin/env python3
import json, os, re, sys, time
if "--input-format" not in sys.argv: print("Named by the agent"); sys.exit(0)
def out(o): sys.stdout.write(json.dumps(o, separators=(",", ":")) + "\n"); sys.stdout.flush()
def text(o):
    c = o["message"]["content"]
    return c if isinstance(c, str) else " ".join(b.get("text", "") for b in c)
while True:
    line = sys.stdin.readline()
    if not line: sys.exit(0)
    o = json.loads(line)
    if o.get("type") == "user": break
m = re.search(r"(p\d+) n=(\d+) gap=([\d.]+) tool=(\d) ask=(\d)", text(o))
if not m: m = re.match(r"(p)(0)(0)(0)(0)", "p0000")
name, n, gap, tool, ask = m[1], int(m[2]), float(m[3]), m[4] == "1", m[5] == "1"
sid = sys.argv[sys.argv.index("--resume") + 1] if "--resume" in sys.argv else "sess-" + name
out({"type": "system", "subtype": "init", "session_id": sid})
def say(a, b):
    for i in range(a, b):
        out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "%sw%d " % (name, i)}}}); time.sleep(gap)
half = n // 2
out({"type": "stream_event", "event": {"type": "message_start"}})
say(0, half)
if tool or ask:
    out({"type": "stream_event", "event": {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "tu" + name, "name": "Bash", "input": {}}}})
    out({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "tu" + name, "name": "Bash", "input": {"command": "make " + name}}]}, "session_id": sid})
if ask:
    out({"type": "control_request", "request_id": "rq" + name, "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "make " + name}, "tool_use_id": "tu" + name}})
    a = sys.stdin.readline()
    while a and "rq" + name not in a: a = sys.stdin.readline()
if tool or ask:
    out({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "tu" + name, "content": "made"}]}})
    out({"type": "stream_event", "event": {"type": "message_start"}})
say(half, n)
out({"type": "result", "subtype": "success", "is_error": False, "result": "", "session_id": sid})
'''

# Notes what reached the disk: a file's size when it was fsynced, and renames.
DURABLE = r'''
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
static void note(const char *kind, long long n, const char *a, const char *b) {
    static int fd = -1;
    const char *to = getenv("DURABLE_LOG");
    if (!to) return;
    if (fd < 0) fd = open(to, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    char s[4096]; int len = snprintf(s, sizeof s, "%s\t%lld\t%s\t%s\n", kind, n, a, b);
    if (len > 0 && len < (int)sizeof s) (void)write(fd, s, (size_t)len);
}
static void sized(int fd) { char p[1024]; struct stat st; if (fcntl(fd, F_GETPATH, p) == 0 && fstat(fd, &st) == 0) note("sync", st.st_size, p, ""); }
static int my_fsync(int fd) { struct stat st; char p[1024]; int have = fcntl(fd, F_GETPATH, p) == 0 && fstat(fd, &st) == 0; int r = fsync(fd); if (r == 0 && have) note("sync", st.st_size, p, ""); return r; }
static int my_rename(const char *a, const char *b) { int r = rename(a, b); if (r == 0) note("rename", 0, a, b); return r; }
static int my_fcntl(int fd, int cmd, long arg) { int r = fcntl(fd, cmd, arg); if (r == 0 && cmd == F_FULLFSYNC) sized(fd); return r; }
#define OVER(n, o) __attribute__((used, section("__DATA,__interpose"))) static struct { const void *a, *b; } i_##o = {(const void *)n, (const void *)o}
OVER(my_fsync, fsync); OVER(my_rename, rename);
'''


def build_durable():
    os.makedirs(ROOT, exist_ok=True)
    src, lib = "%s/durable-%d.c" % (ROOT, os.getpid()), "%s/durable-%d.dylib" % (ROOT, os.getpid())
    open(src, "w").write(DURABLE.replace("static int my_fcntl", "__attribute__((unused)) static int my_fcntl"))
    subprocess.run(["clang", "-dynamiclib", "-O1", "-w", "-o", lib, src], check=True)
    return lib


def cut_power(env, log):
    """Leaves the files as a power cut would at worst: only what was fsynced."""
    size = {}
    for line in open(log, errors="replace"):
        kind, n, a, b = line.rstrip("\n").split("\t")
        if kind == "sync":
            size[os.path.realpath(a)] = int(n)
        else:
            size.pop(os.path.realpath(b), None)
            if os.path.realpath(a) in size:
                size[os.path.realpath(b)] = size.pop(os.path.realpath(a))
    for name in ("threads.jsonl", "stream.jsonl", "closed.jsonl"):
        p = os.path.realpath(os.path.join(os.path.dirname(env.state), "journal", name))
        if os.path.exists(p):
            keep = size.get(p, 0)
            os.truncate(p, min(keep, os.path.getsize(p)))


def make_env(name, agent=AGENT):
    env = h.Env(ROOT, name, ())
    open(os.path.join(env.home, ".local", "bin", "claude"), "w").write(agent)
    env.env.update({"DIRI_DAEMON_NO_LAUNCHD": "1", "DIRI_NO_LOGIN_SHELL": "1", "DIRI_TELEMETRY": "0", "DO_NOT_TRACK": "1"})
    return env


def spawn(env, binary):
    p = subprocess.Popen([binary, "--daemon", "--sock", env.sock, "--state", env.state], env=env.env, stdout=env.log, stderr=env.log, start_new_session=True)
    end = time.time() + 15
    while time.time() < end:
        try:
            c = h.Client(env.sock)
            c.state = None
            c.send({"op": "get_state"})
            c.wait(lambda: c.state is not None, 10, "the first state")
            return p, c
        except OSError:
            time.sleep(0.01)
    raise AssertionError("the daemon didn't start")


def kill_all(env, pids=()):
    for p in pids:
        try:
            os.kill(p, signal.SIGKILL)
        except ProcessLookupError:
            pass
    subprocess.run(["pkill", "-9", "-f", env.root + "/"], capture_output=True)


class Watch:
    """What the app has been shown, and what was asked for but not shown yet."""

    def __init__(self, c):
        self.c, self.seen, self.live, self.asked = c, 0, {}, []

    def look(self):
        self.c.pump(0.01)
        now = time.time()
        for ev in self.c.events:
            if ev.get("ev") == "state":
                self.seen += 1
        self.c.events.clear()
        for (tid, i), t in self.c.texts.items():
            w = re.findall(r"(p\d+)w(\d+) ", t)
            if w:
                last = self.live.setdefault((tid, i), [])
                n = (w[-1][0], int(w[-1][1]))
                if not last or last[-1][1] != n:
                    last.append((now, n))

    def ask(self, op, **k):
        """`k`: the fields it sets, which may or may not have been taken when the daemon dies."""
        self.c.send(op)
        self.asked.append([op.get("thread_id"), k, self.seen])


def words(m):
    return max([int(n) for n in re.findall(r"p\d+w(\d+)", m.get("text", "") + " " + " ".join(m.get("steps", [])))] or [-1])


def compare(w, before, after, killed_at, power, old, resume=False):
    """Problems, as text. `before`: the last state the app got."""
    bad = []
    A = {t["id"]: t for t in after["threads"]}
    B = {t["id"]: t for t in before["threads"]}
    late = collections.defaultdict(dict)
    for tid, k, seen in w.asked:
        for f, v in k.items():
            late[tid].setdefault(f, []).append(v)
    for tid, t in B.items():
        a = A.get(tid)
        if a is None:
            if "closed" not in late[tid]:
                bad.append("chat gone: %s" % tid)
            continue
        for f in ("title", "pinned", "claude_sid", "perm_mode", "group_idx", "parent_id", "cwd", "named"):
            if a.get(f) != t.get(f) and a.get(f) not in late[tid].get(f, []) and not (f == "claude_sid" and not t.get(f)) and not (f == "title" and "Named by" in str(a.get(f))):
                bad.append("%s of %s: %r, was %r" % (f, tid, a.get(f), t.get(f)))
        am = a["messages"]
        said = [m["text"] for m in am if m["from_user"]]
        waits = [q["prompt"] for q in a.get("queued", [])]
        for m in t["messages"]:
            if m["from_user"] and said.count(m["text"]) != 1:
                bad.append("a message is there %d times in %s" % (said.count(m["text"]), tid))
        for q in t.get("queued", []):
            n = said.count(q["prompt"]) + waits.count(q["prompt"])
            if n != 1 and q["prompt"] not in late[tid].get("unqueued", []):
                bad.append("a waiting message is there %d times in %s" % (n, tid))
        for q in waits:
            if q in [m["text"] for m in t["messages"] if m["from_user"]]:
                bad.append("a message that was sent waits again in %s" % tid)
        order = [m["text"] for m in t["messages"] if m["from_user"]]
        if [x for x in said if x in order] != order:
            bad.append("messages in another order in %s" % tid)
        by_id = {m.get("jid"): m for m in am if m.get("jid")}
        for i, m in enumerate(t["messages"]):
            if m["from_user"]:
                continue
            n = by_id.get(m.get("jid")) if m.get("jid") else (am[i] if i < len(am) else None)
            if n is None:
                shown = [x[1][1] for x in w.live.get((tid, i), []) if x[0] < killed_at - 0.5]
                if resume and not m.get("worked_secs") and not shown and not m["steps"]:
                    continue  # nothing in it yet: going on by itself starts a new one
                bad.append("a reply is gone in %s (finished: %s, words shown: %s)" % (tid, bool(m.get("worked_secs")), shown[-1:]))
                continue
            if m.get("worked_secs"):  # finished
                for f in ("text", "steps", "step_meta", "worked_secs", "asked", "model_id"):
                    if old and f in ("worked_secs", "step_meta"):
                        continue
                    if m.get(f) != n.get(f):
                        bad.append("%s of a finished reply in %s: %r, was %r" % (f, tid, n.get(f), m.get(f)))
            else:
                if m.get("asked") and m.get("asked") != n.get("asked"):
                    bad.append("an answered question in %s" % tid)
                if not power:
                    shown = [x[1][1] for x in w.live.get((tid, i), []) if x[0] < killed_at - 0.5]
                    # Diri shortens text before a tool call for its step: then it is as the app last had it.
                    if shown and words(n) < shown[-1] and (n["text"], n["steps"]) != (m["text"], m["steps"]):
                        bad.append("a reply in %s stops at word %d, the app had %d" % (tid, words(n), shown[-1]))
    for tid in A:
        if tid not in B and not late[tid] and not any(k.get("new") for _, k, _ in w.asked) and tid.startswith("t-"):
            bad.append("a closed chat is back: %s" % tid)
    rules = lambda s: [(r["project"], r["tool"], r["pattern"]) for r in s.get("approval_rules", [])]
    for r in rules(before):
        if r not in rules(after):
            bad.append("an approval rule is gone: %r" % (r,))
    if [g["path"] for g in before["groups"]] != [g["path"] for g in after["groups"]]:
        bad.append("the projects changed")
    if after.get("perm_default") != before.get("perm_default"):
        bad.append("perm_default")
    return bad


def round_(binary, i, seed, power=None, upgrade=None, then=None, resume=False):
    rnd = random.Random(seed * 100003 + i)
    env = make_env("k%d-%d" % (os.getpid() % 10000, i))
    log = env.root + "/durable.log"
    if power:
        env.env.update({"DYLD_INSERT_LIBRARIES": power, "DURABLE_LOG": log})
    json.dump({"version": 1, "prefs": {"onboarding_completed": True, "default_model": MODEL, "auto_resume_turns": resume},
               "groups": [{"name": "w", "path": env.work}],
               "threads": [{"id": "t-%d" % n, "group_idx": 0, "title": "chat %d" % n, "model_id": MODEL, "cwd": env.work, "updated_at": 1797000000 + n, "perm_mode": "ask",
                            "messages": [{"from_user": True, "model_id": MODEL, "text": "old question %d" % n, "steps": []}, {"from_user": False, "model_id": MODEL, "text": "old answer %d" % n, "steps": [], "worked_secs": 3}]} for n in range(8)]},
              open(env.state, "w"))
    quiet = rnd.random() < 0.5  # only turns and looks at other chats: what waits
    p, c = spawn(env, binary)
    w = Watch(c)
    start, stop, n, closed = time.time(), rnd.uniform(0.3, 7), 0, []
    handed = False
    try:
        while time.time() - start < stop:
            w.look()
            if c.closed:
                raise AssertionError("the daemon went away by itself")
            st = c.state
            ids = [t["id"] for t in st["threads"]]
            for t in st["threads"]:
                for a in t.get("tool_approvals", []):
                    if rnd.random() < 0.2:
                        w.ask({"op": "approval_decide", "thread_id": t["id"], "id": a["id"], "decision": rnd.choice(["allow", "always", "deny"])})
            if ids and rnd.random() < 0.10:
                n += 1
                tid = rnd.choice(ids)
                prompt = "p%d n=%d gap=%.3f tool=%d ask=%d" % (n * 1000 + i, rnd.choice([4, 20, 60]), rnd.choice([0, 0.01, 0.03]), rnd.random() < 0.5, not quiet and rnd.random() < 0.3)
                if rnd.random() < 0.1 and not quiet:
                    w.ask({"op": "send", "thread_id": "", "prompt": prompt, "model_id": MODEL, "cwd": env.work, "group_idx": 0, "perm_mode": "ask"}, new=True)
                else:
                    w.ask({"op": "send", "thread_id": tid, "prompt": prompt, "model_id": MODEL, "cwd": env.work, "group_idx": 0, "mode": "queue"}, sent=prompt)
            if ids and rnd.random() < 0.05:
                w.ask({"op": "save_prefs", "prefs": {"last_active_thread_id": rnd.choice(ids), "auto_resume_turns": resume}})
            if ids and not quiet and rnd.random() < 0.04:
                tid = rnd.choice(ids)
                t = c.thread(tid)
                what = rnd.choice(["title", "pin", "close", "reopen", "perm", "unqueue"])
                if what == "title":
                    v = "renamed %d" % n
                    w.ask({"op": "set_thread_flags", "thread_id": tid, "title": v, "named": True}, title=v, named=True)
                elif what == "pin":
                    w.ask({"op": "set_thread_flags", "thread_id": tid, "pinned": not t["pinned"]}, pinned=not t["pinned"])
                elif what == "close" and len(ids) > 4:
                    w.ask({"op": "delete_thread", "thread_id": tid}, closed=True)
                    closed.append(tid)
                elif what == "reopen" and closed:
                    x = closed.pop()
                    w.ask({"op": "journal_reopen", "thread_id": x}, closed=True)
                elif what == "perm":
                    v = rnd.choice(["ask", "full", "plan"])
                    w.ask({"op": "set_perm_mode", "thread_id": tid, "mode": v}, perm_mode=v)
                elif what == "unqueue" and t.get("queued"):
                    q = rnd.choice(t["queued"])
                    w.ask({"op": "remove_queued", "thread_id": tid, "queue_id": q["id"]}, unqueued=q["prompt"])
            if upgrade and not handed and time.time() - start > stop / 2:
                handed = True
                w.ask({"op": "daemon_upgrade", "exe": upgrade, "force": True})
        # A state event says what is saved; ops sent just now may or may not have been taken.
        os.kill(p.pid, signal.SIGKILL)
        killed = time.time()
        p.wait()
        c.pump(0.05)  # what it had sent already
        for ev in c.events:
            w.seen += ev.get("ev") == "state"
        before = c.state
        c.close()
        kill_all(env)
        time.sleep(0.05)
        behind = is_behind(env, before)
        if power:
            cut_power(env, log)
        env.env.pop("DYLD_INSERT_LIBRARIES", None)
        p, c = spawn(env, then or (upgrade if handed else binary))
        if resume:
            end = time.time() + 3
            while time.time() < end:
                c.pump(0.1)
        after = c.state
        bad = compare(w, before, after, killed, bool(power) or resume, bool(then), resume)
        os.kill(p.pid, signal.SIGKILL)
        p.wait()
        c.close()
        return bad, n, behind
    except AssertionError as e:
        return ["%s" % e], n, False
    finally:
        kill_all(env, [p.pid])
        env.log.close()


def is_behind(env, before):
    """state.json lacks a message or a finished reply the app had been shown: the journal has to bring it."""
    disk = {t["id"]: t for t in json.load(open(env.state))["threads"]}
    for t in before["threads"]:
        have = disk.get(t["id"], {}).get("messages", [])
        if len(have) < len(t["messages"]) or any(m.get("worked_secs") and m["text"] != n["text"] for m, n in zip(t["messages"], have)):
            return True
    return False


def kill(args):
    binary = os.path.abspath(args.pop(0))
    opt = lambda k, d: type(d)(args[args.index(k) + 1]) if k in args else d
    rounds, jobs, seed = opt("--rounds", 40), opt("--jobs", 8), opt("--seed", 1)
    power = build_durable() if "--power" in args else None
    path = lambda k: os.path.abspath(opt(k, "")) if k in args else None
    up, then = path("--upgrade"), path("--then")
    kinds, failed, sent, late = collections.Counter(), 0, 0, 0
    os.makedirs(ROOT, exist_ok=True)
    with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
        for i, (bad, n, behind) in enumerate(pool.map(lambda i: round_(binary, i, seed, power, up, then, "--resume" in args), range(rounds))):
            sent += n
            failed += bool(bad)
            late += behind
            for b in bad:
                kinds[re.sub(r"(t-[\w-]+|%r|\d+)" % "", "_", b)[:60]] += 1
            for b in bad[:3]:
                print("round %d: %s" % (i, b[:300]), flush=True)
            if not bad and "--keep" not in args:
                shutil.rmtree(os.path.join(ROOT, "k%d-%d" % (os.getpid() % 10000, i)), ignore_errors=True)
    print("%d of %d kills lost something; %d messages sent; state.json was behind at %d of the kills" % (failed, rounds, sent, late))
    for k, v in kinds.most_common(12):
        print("  %4d  %s" % (v, k))
    return 1 if failed else 0


class Usage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(n, ctypes.c_uint64) for n in "user sys pkgidle intwk pageins wired rss foot start exit cu cs cpi cint cpag cel br bw".split()]


def usage(pid):
    r = Usage()
    assert ctypes.CDLL("/usr/lib/libproc.dylib").proc_pid_rusage(pid, 2, ctypes.byref(r)) == 0
    return r


def measure(binary, name, secs):
    """223 chats, 10.7 MB. Every 40 s a message whose reply takes 8 s, and a look at another chat; one pin."""
    env = make_env(name)
    rnd = random.Random(7)
    word = lambda: "".join(rnd.choice("abcdefghijklmnopqrstuvwxyz") for _ in range(rnd.randint(2, 9)))
    body = " ".join(word() for _ in range(400))
    threads = [{"id": "t-%d" % i, "group_idx": 0, "title": "chat %d" % i, "model_id": MODEL, "cwd": env.work, "updated_at": 1797000000 - i, "claude_sid": "s%d" % i, "last_provider": "claude",
                "messages": [{"from_user": k % 2 == 0, "model_id": MODEL, "text": body[k * 7 : k * 7 + 1500], "steps": ["Read src/%s.odin" % word()] * 12 if k % 2 else [], "worked_secs": 9 * (k % 2)} for k in range(26)]} for i in range(223)]
    json.dump({"version": 1, "prefs": {"onboarding_completed": True, "default_model": MODEL}, "groups": [{"name": "w", "path": env.work}], "threads": threads}, open(env.state, "w"))
    size = os.path.getsize(env.state)
    p, c = spawn(env, binary)
    try:
        for _ in range(30):  # past the first saves
            c.pump(0.1)
        a, writes, ino, t0 = usage(p.pid), 0, os.stat(env.state).st_ino, time.time()
        due = sorted([(5 + 40 * k, "send", k) for k in range(secs // 40)] + [(25 + 40 * k, "look", k) for k in range(secs // 40)] + [(secs * 0.4, "pin", 0)])
        while time.time() - t0 < secs:
            c.pump(0.02)
            c.events.clear()
            at = os.stat(env.state).st_ino
            writes += at != ino
            ino = at
            if due and time.time() - t0 >= due[0][0]:
                _, what, k = due.pop(0)
                if what == "send":
                    c.send({"op": "send", "thread_id": "t-%d" % (k % 14), "prompt": "p%d n=160 gap=0.05 tool=1 ask=0" % k, "model_id": MODEL, "cwd": env.work, "group_idx": 0})
                elif what == "look":
                    c.send({"op": "save_prefs", "prefs": {"last_active_thread_id": "t-%d" % (k % 14)}})
                else:
                    c.send({"op": "set_thread_flags", "thread_id": "t-3", "pinned": True})
        b = usage(p.pid)
        return {"state_mb": size / 1e6, "writes": writes, "mb": (b.bw - a.bw) / 1e6, "gb_h": (b.bw - a.bw) / 1e9 / secs * 3600, "cpu_s": (b.user + b.sys - a.user - a.sys) * 125 / 3 / 1e9}
    finally:
        c.close()
        kill_all(env, [p.pid])
        env.log.close()


def bytes_(args):
    runs = int(args[args.index("--runs") + 1]) if "--runs" in args else 5
    secs = int(args[args.index("--secs") + 1]) if "--secs" in args else 360
    bins = [os.path.abspath(b) for b in args if os.path.exists(b)]
    # Side by side, so that whatever else the machine does meets them all.
    with concurrent.futures.ThreadPoolExecutor(len(bins) * runs) as pool:
        jobs = [(bi, pool.submit(measure, b, "b%d-%d" % (bi, r), secs)) for r in range(runs) for bi, b in enumerate(bins)]
        got = [(bi, j.result()) for bi, j in jobs]
    for bi, b in enumerate(bins):
        v = [r for x, r in got if x == bi]
        mid = lambda k: sorted(r[k] for r in v)[len(v) // 2]
        print("%s\n  state.json %.1f MB; in %d s: %d writes of it, %.1f MB written (%.1f to %.1f), %.2f GB an hour, %.2f s CPU; %d runs" % (
            b, mid("state_mb"), secs, mid("writes"), mid("mb"), min(r["mb"] for r in v), max(r["mb"] for r in v), mid("gb_h"), mid("cpu_s"), len(v)))
    return 0


if __name__ == "__main__":
    if len(sys.argv) < 3 or sys.argv[1] not in ("kill", "bytes"):
        print(__doc__)
        sys.exit(2)
    sys.exit((kill if sys.argv[1] == "kill" else bytes_)(sys.argv[2:]))
