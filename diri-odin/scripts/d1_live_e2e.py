#!/usr/bin/env python3
"""End-to-end checks that a session running in Diri 1.0 is the same live terminal in Diri Odin,
with 1.0's real binaries (dirijord-rs, diri-holder, dirijor) and fake agents.

Everything runs on scratch folders under /tmp/d1r and inside a sandbox that can't write below
/Users, read the real Diri 1.0 folder or any agent login, reach the network, launchd or the
Keychain. Never touches a real Diri, a real account or a visible window.

usage: d1_live_e2e.py D1_BIN ODIN_BIN [ODIN_BIN_B] [--only NAME] [--keep]
D1_BIN: a copy of Diri 1.0's Contents/Resources/bin, outside any cargo target/ folder.
ODIN_BIN_B: another build, for the daemon upgrade (default: ODIN_BIN itself, forced).
"""

import json
import os
import re
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from dterm_e2e import CLOSE, EXIT, INPUT, META, RESIZE, Term  # noqa: E402
import struct  # noqa: E402

R = os.environ.get("D1R_ROOT", "/private/tmp/d1r")  # another script's rig has its own
AS, HOME = R + "/as", R + "/home"
SANDBOX = """(version 1)(allow default)
(deny file-write* (subpath "/Users"))
(deny file-read* (subpath "{h}/Library/Application Support/Dirijor") (subpath "{h}/.codex")
 (subpath "{h}/.claude") (subpath "{h}/.gemini") (subpath "{h}/Library/Keychains") (subpath "{h}/.ssh")
 (subpath "{h}/.diri-odin"))
(deny file* (subpath "/private/tmp/dirijor-holders"))
(deny process-exec (literal "/usr/bin/security") (literal "/usr/bin/ssh") (literal "/bin/launchctl") (literal "/usr/bin/open")
 (regex #"^/(opt/homebrew|usr/local|Users)/.*(codex|claude|gemini)"))
(deny network-outbound (remote ip))
(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.backgroundtaskmanagement"))
"""

FAKE_AGENT = r'''#!/usr/bin/perl
# A full-screen agent: a box at the PTY's size, an input line, ^S prints without pause, ^D quits.
use strict; $|=1;
my $logd=$ENV{FAKE_LOG} || "/private/tmp/d1r/fake";
open(my $A,'>>',"$logd/argv"); print $A "$$ @ARGV\n"; close $A;
for (@ARGV) { exit 0 if /^(--version|app-server|login|mcp|exec|features|debug)$/; }
my $in="$logd/in.$$"; my ($r,$c); my $re=0;
system("stty raw -echo </dev/tty");
$SIG{WINCH}=sub{$re=1}; $SIG{TERM}=sub{ done(143) };
sub done { print "\e[?1049l\e[?1000l\e[?25h"; system("stty sane </dev/tty"); exit $_[0]; }
my ($typed,$n,$stream)=("",0,0);
sub draw { ($r,$c)=split ' ',`stty size </dev/tty`;
 my $s="\e[H\e[2J\e[38;2;240;160;80m+".("-"x($c-2))."+\e[0m";
 $s.=sprintf("\e[%d;1H\e[32m|\e[0m\e[%d;%dH\e[32m|\e[0m",$_,$_,$c) for 2..$r-1;
 $s.=sprintf("\e[%d;1H+%s+",$r,"-"x($c-2));
 $s.="\e[3;4H\e[1mFake agent\e[0m pid $$ size ${c}x$r \x{e6}\x{bc}\x{a2}\x{e5}\x{ad}\x{97}";
 $s.="\e[5;4H\e[44mcount $n\e[0m"; $s.=sprintf("\e[%d;4H> %s",$r-2,$typed); print $s; }
print "\e[?1049h\e[?2004h\e[?1000h\e[?1006h\e]0;fake title\a\e[6n\e[c"; draw();
while(1){ my $rin=''; vec($rin,0,1)=1; my $k=select($rin,undef,undef,$stream?0.002:undef);
 if($re){$re=0;draw();}
 if($k>0){ my $got=sysread(STDIN,my $b,4096); done(1) unless $got;
  open(my $L,'>>',$in);binmode $L;print $L $b;close $L;
  $b=~s/\e\[[0-9;?<>]*[a-zA-Z~]//g; $b=~s/\e\].*?(\a|\e\\)//gs;
  for my $ch (split //,$b){ if($ch eq "\x04"){done(0)} elsif($ch eq "\x13"){$stream=!$stream} elsif($ch eq "\r"){$typed="";} elsif($ch ge ' '){$typed.=$ch;} }
  draw(); }
 if($stream){ $n++; printf("\e[5;4H\e[44mcount %d\e[0m\e[%d;%dH\e[3%dm*\e[0m",$n,7+$n%5,4+$n%($c-8),$n%8); }
}
'''
FAKE_APP = r'''#include <sys/socket.h>
#include <sys/un.h>
#include <string.h>
#include <unistd.h>
int main(int c,char**v){struct sockaddr_un a={0};a.sun_family=AF_UNIX;strcpy(a.sun_path,v[1]);int s=socket(AF_UNIX,SOCK_STREAM,0);if(connect(s,(void*)&a,sizeof a))return 1;char b[4096];while(read(s,b,sizeof b)>0){}return 0;}
'''


def pids_of_rig():
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True).stdout
    all_ = [(int(p), int(pp), cmd) for p, pp, cmd in (l.split(None, 2) for l in out.splitlines() if len(l.split(None, 2)) == 3)]
    parent = {p: pp for p, pp, _ in all_}
    me, up = set(), os.getpid()  # this run and whoever started it, whose command line may name the folder
    while up > 1 and up not in me:
        me.add(up)
        up = parent.get(up, 0)
    # A path at the start of a word: a shell script that only mentions the folder isn't one of ours.
    ours = re.compile(r"(^|\s|=)(/private)?" + re.escape(R.replace("/private", "", 1)) + "/")
    rows = [(p, pp, cmd) for p, pp, cmd in all_ if p not in me and "d1_live_e2e" not in cmd and "shell-snapshots" not in cmd and ours.search(cmd)]
    return rows


def alive(pid):
    s = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(s) and not s.startswith("Z")


def wait(f, t=15, m=""):
    end = time.time() + t
    while time.time() < end:
        r = f()
        if r:
            return r
        time.sleep(0.03)
    raise AssertionError("timed out: " + m)


def norm(text):
    return "\n".join(l.rstrip() for l in text.rstrip("\n").split("\n")).strip("\n")


class Pane(Term):
    """An app pane on a row that came from 1.0."""

    def __init__(self, rig, tid, sid, resume="", cols=100, rows=30, meta="{}"):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(rig.sock + ".term")
        self.s.sendall((json.dumps({"op": "term_attach", "create": True, "id": tid, "agent": "Codex", "cwd": R + "/proj",
                        "resume": resume, "meta": meta, "cols": cols, "rows": rows, "dark": True, "d1": sid}) + "\n").encode())
        self.s.setblocking(False)
        self.buf, self.data = b"", bytearray()
        self.snapshots, self.closed, self.exit, self.infos, self.first = 0, False, None, [], None

    def resize(self, c, r):
        self.send(RESIZE, struct.pack("<HH", c, r))


class Rig:
    def __init__(self, d1bin, odin, odin_b):
        shutil.rmtree(R, ignore_errors=True)
        for d in ("as", "home/.config/fish", "home/.local/bin", "home/.diri-odin", "tmp", "fake", "proj", "bin", "o"):
            os.makedirs(R + "/" + d)
        self.agent = R + "/bin/codex"
        open(self.agent, "w").write(FAKE_AGENT)
        os.chmod(self.agent, 0o755)
        for link in (R + "/bin/claude", HOME + "/.local/bin/codex", HOME + "/.local/bin/claude"):
            os.symlink(self.agent, link)
        path = R + "/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        open(HOME + "/.config/fish/config.fish", "w").write("set -gx PATH %s\n" % path.replace(":", " "))
        for f in (".zshrc", ".zprofile", ".bash_profile"):
            open(HOME + "/" + f, "w").write("export PATH=%s\n" % path)
        shutil.copytree(d1bin, R + "/d1bin", symlinks=True)
        shutil.copy(odin, R + "/bin/diri-odin-a")
        shutil.copy(odin_b or odin, R + "/bin/diri-odin-b")
        open(R + "/app.c", "w").write(FAKE_APP)
        subprocess.check_call(["clang", "-o", R + "/bin/diri", R + "/app.c"])
        self.force = odin_b is None
        self.sock, self.state = R + "/o/d.sock", R + "/o/state.json"
        self.env = {k: v for k, v in os.environ.items() if k in ("USER", "LOGNAME", "LANG")}
        self.env.update(HOME=HOME, DIRIJOR_APP_SUPPORT=AS, DIRIJOR_AGENT_LAUNCHER="0", DIRI_TELEMETRY="off", PATH=path,
                        SHELL="/bin/zsh", TMPDIR=R + "/tmp", FAKE_LOG=R + "/fake", DIRI_DAEMON_NO_LAUNCHD="1", DIRI_DAEMON_NO_REHOME="1")
        import pwd
        self.prof = SANDBOX.format(h=pwd.getpwuid(os.getuid()).pw_dir)

    def run(self, argv, log):
        return subprocess.Popen(["/usr/bin/sandbox-exec", "-p", self.prof] + argv, env=self.env, stdin=subprocess.DEVNULL,
                                stdout=open(R + "/" + log, "a"), stderr=subprocess.STDOUT, start_new_session=True)

    def start_engine(self):
        self.engine = self.run([R + "/d1bin/dirijord-rs"], "engine.log")
        wait(self.engine_up, 20, "1.0's Engine starts")

    def write_models(self):
        """What the app writes at its first launch: which models the agents have."""
        open(HOME + "/.diri-odin/model-cache.json", "w").write(json.dumps({"version": 2, "fetched_at": int(time.time()), "providers": {
            "codex": {"status": "ok", "models": [{"id": "gpt-fake", "label": "GPT Fake", "short": "GPT", "listed": True}]}}}))

    def engine_up(self):
        s = socket.socket(socket.AF_UNIX)
        try:
            s.connect(AS + "/daemon.sock")
            return True
        except OSError:
            return False
        finally:
            s.close()

    def start_odin(self):
        self.odin = self.run([R + "/bin/diri-odin-a", "--daemon", "--sock", self.sock, "--state", self.state], "odin.log")

        def up():
            try:
                return self.req({"op": "term_list"})
            except OSError:
                return None
        wait(up, 15, "Odin's daemon starts")

    def upgrade(self, which):
        r = subprocess.run([R + "/bin/diri-odin-" + which, "--daemon-upgrade", "--sock", self.sock, "--state", self.state]
                           + (["--force"] if self.force else []), env=self.env, capture_output=True, text=True, timeout=60)
        assert r.returncode == 0, r.stdout + r.stderr
        assert self.odin.poll() is None, "Odin's daemon kept its pid"
        wait(lambda: self.up_again(), 10, "daemon is back")

    def up_again(self):
        try:
            return self.req({"op": "term_list"})
        except (OSError, ValueError):
            return None

    def req(self, o):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(5)
        s.connect(self.sock + ".term")
        s.sendall((json.dumps(o) + "\n").encode())
        b = b""
        while not b.endswith(b"\n"):
            x = s.recv(1 << 20)
            if not x:
                break
            b += x
        s.close()
        return json.loads(b)

    def text(self, tid):
        o = self.req({"op": "term_text", "id": tid})
        return dict(o, text=o.get("screen", o["text"]))

    def term(self, tid):
        return {t["id"]: t for t in self.req({"op": "term_list"})["terms"]}.get(tid)

    def schedules(self):
        """{name: [(due, run id)]} in Odin's daemon."""
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(5)
        s.connect(self.sock)
        s.sendall(b'{"op":"sched_state","runs":20}\n')
        buf = b""
        while True:
            buf += s.recv(1 << 20)
            for l in buf.split(b"\n")[:-1]:
                o = json.loads(l)
                if isinstance(o.get("schedules"), list):
                    s.close()
                    return {x["name"]: [(r["due"], r["rid"]) for r in x.get("runs", [])] for x in o["schedules"]}

    def rpc(self, m, p=None):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(20)
        s.connect(AS + "/daemon.sock")
        s.sendall((json.dumps({"id": 1, "method": m, "params": p or {}}) + "\n").encode())
        b = b""
        while True:
            while b"\n" not in b:
                x = s.recv(1 << 16)
                if not x:
                    raise EOFError(m)
                b += x
            l, b = b.split(b"\n", 1)
            o = json.loads(l)
            if o.get("id") == 1:
                s.close()
                assert "ok" in o, (m, o)
                return o["ok"]

    def holder(self, sid, o):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(10)
        s.connect(AS + "/holders/%s.sock" % sid)
        s.sendall((json.dumps(o) + "\n").encode())
        b = b""
        while b"\n" not in b:
            x = s.recv(65536)
            if not x:
                break
            b += x
        s.close()
        return json.loads(b.split(b"\n")[0]) if b else {}

    def spawn(self, cols=100, rows=30):
        sid = self.rpc("session.spawn", {"kind": {"codex": {}}, "cwd": R + "/proj", "initialCols": cols, "initialRows": rows})["id"]
        t = wait(lambda: re.search(r"Fake agent pid (\d+) size", self.d1_text(sid)), 20, "the fake agent draws in 1.0")
        return sid, int(t.group(1))

    def d1_text(self, sid):
        return self.rpc("session.read_screen", {"sessionID": sid}).get("text") or ""

    def typed(self, pid):
        try:
            return open(R + "/fake/in.%d" % pid, "rb").read()
        except OSError:
            return b""

    def open_app(self):
        self.app = self.run([R + "/bin/diri", AS + "/daemon.sock"], "app.log")

    def close_app(self):
        for p, _, c in pids_of_rig():
            if c.startswith(R + "/bin/diri " + AS):
                os.kill(p, signal.SIGKILL)

    def cleanup(self):
        for _ in range(4):
            for p, _, _ in pids_of_rig():
                try:
                    os.kill(p, signal.SIGKILL)
                except OSError:
                    pass
            time.sleep(0.2)


def same_screen(rig, tid, want, msg):
    wait(lambda: norm(rig.text(tid)["text"]) == norm(want), 8, msg + "\n--- want\n%s\n--- got\n%s" % (norm(want), norm(rig.text(tid)["text"])))


def live(rig):
    """(a) (b) (d): one idle and one busy session, side by side with 1.0, through 1.0's Engine
    stopping and Odin's daemon upgrading, with schedules due before and after."""
    rig.start_engine()
    rig.open_app()
    idle, idle_pid = rig.spawn()
    busy, busy_pid = rig.spawn()
    rig.rpc("session.send_text", {"sessionID": idle, "text": "typed in 1.0", "submit": False})
    wait(lambda: "typed in 1.0" in rig.d1_text(idle), 10, "1.0 types")
    # One due while 1.0 still has it, one after its Engine is gone.
    while time.localtime().tm_sec > 25:
        time.sleep(1)
    t_first = int(time.time()) // 60 * 60 + 60
    t_second = t_first + 180

    def once_a_day(title, at):
        m = time.localtime(at)
        return rig.rpc("schedule.create", {"title": title, "when": {"kind": "cron", "expr": "%d %d * * *" % (m.tm_min, m.tm_hour)},
                       "spawn": {"kind": {"codex": {}}, "cwd": R + "/proj", "initialPrompt": title}})["id"]
    first, second = once_a_day("first", t_first), once_a_day("second", t_second)
    before = rig.d1_text(idle)
    asked = len(re.findall(rb"\x1b\[\d+;\d+R", rig.typed(idle_pid)))

    rig.write_models()
    rig.start_odin()
    a = Pane(rig, "dtidle", idle, "conv-idle")
    b = Pane(rig, "dtbusy", busy, "conv-busy")
    same_screen(rig, "dtidle", before, "identical screen")
    print("  identical screen (%d lines), pid %d" % (len(norm(before).split("\n")), idle_pid))
    assert rig.term("dtidle")["running"]
    a.resize(120, 40)
    time.sleep(1)
    a.pump(0.1)
    assert (rig.text("dtidle")["cols"], rig.text("dtidle")["rows"]) == (100, 30), "1.0's app has the size"
    a.type("+odin")
    wait(lambda: "typed in 1.0+odin" in rig.d1_text(idle), 10, "typing here shows in 1.0")
    wait(lambda: "size 120x40" in rig.d1_text(idle), 10, "typing here takes the size")
    same_screen(rig, "dtidle", rig.d1_text(idle), "both show the same")
    b.type("\x13")
    wait(lambda: re.search(r"count [1-9]\d\d", rig.text("dtbusy")["text"]), 15, "the busy one prints")

    time.sleep(13)  # longer than the grace
    assert rig.engine_up(), "1.0's app runs: its Engine is left alone"
    while time.time() < t_first + 5:
        time.sleep(0.5)
    # 1.0 had paused this one to save memory.
    paused, paused_pid = rig.spawn()
    rig.holder(paused, {"op": "signal", "sig": 17})
    stopped = lambda p: subprocess.run(["ps", "-o", "stat=", "-p", str(p)], capture_output=True, text=True).stdout.startswith("T")
    child = rig.holder(paused, {"op": "stat"})["stat"]["childPID"]
    wait(lambda: stopped(child), 5, "paused")

    engine = [p for p, _, c in pids_of_rig() if c.startswith(R + "/d1bin/dirijord-rs")][0]
    holders = sorted(p for p, _, c in pids_of_rig() if "/d1bin/diri-holder" in c)
    t0 = time.time()
    rig.close_app()
    wait(lambda: not alive(engine), 60, "1.0's Engine exits once its app is gone")
    print("  Engine stopped %.1f s after 1.0's app went" % (time.time() - t0))
    assert holders == sorted(p for p, _, c in pids_of_rig() if "/d1bin/diri-holder" in c), "every holder process is still there"
    for p in (idle_pid, busy_pid, paused_pid):
        assert alive(p), "agents keep running"
    wait(lambda: not stopped(child), 5, "the paused agent runs again")
    assert not rig.engine_up()

    a.type("!")
    wait(lambda: "typed in 1.0+odin!" in rig.text("dtidle")["text"], 10, "typing goes on")
    a.pump(0.05)
    for who in ("b", "a"):
        n0 = int(re.search(r"count (\d+)", rig.text("dtbusy")["text"]).group(1))
        shown = rig.text("dtidle")["text"]
        rig.upgrade(who)
        same_screen(rig, "dtidle", shown, "identical after the upgrade")
        a, b = Pane(rig, "dtidle", idle, cols=120, rows=40), Pane(rig, "dtbusy", busy)
        wait(lambda: int(re.search(r"count (\d+)", rig.text("dtbusy")["text"]).group(1)) > n0 + 50, 15, "still printing")
        for tid, sid in (("dtidle", idle), ("dtbusy", busy)):
            assert rig.term(tid)["running"] and rig.term(tid)["pid"] == rig.holder(sid, {"op": "stat"})["stat"]["childPID"]
        a.type(who)
        wait(lambda: rig.text("dtidle")["text"].count("+odin!b") == 1, 10, "typing after the upgrade")
    assert alive(idle_pid) and alive(busy_pid)
    b.type("\x13")
    time.sleep(0.5)
    b.pump(0.2)
    # The busy one's screen, built live through all that, equals a cold read of its whole log.
    c = Pane(rig, "dtcold", busy)
    wait(lambda: "count" in rig.text("dtcold")["text"], 10)
    time.sleep(0.5)
    same_screen(rig, "dtcold", rig.text("dtbusy")["text"], "live and replayed screens agree")
    assert len(re.findall(rb"\x1b\[\d+;\d+R", rig.typed(idle_pid))) == asked, "replayed queries are never answered again"
    c.close()

    # Idle cost.
    cpu = lambda: sum(float(x.split(":")[0]) * 60 + float(x.split(":")[1]) for x in [subprocess.run(
        ["ps", "-o", "time=", "-p", str(odin_pid())], capture_output=True, text=True).stdout.strip()])
    odin_pid = lambda: [p for p, _, cc in pids_of_rig() if cc.startswith(R + "/bin/diri-odin-") and "--daemon" in cc][0]
    time.sleep(8)
    c0 = cpu()
    time.sleep(10)
    print("  Odin's daemon: %.2f s CPU in 10 idle s, 3 sessions attached" % (cpu() - c0))

    # Hooks of agents that still run: no Engine, so they must give up at once.
    for args in (["hook", "PreToolUse"], ["hook", "PreToolUse"], ["notify", '{"type":"agent-turn-complete"}']):
        t1 = time.time()
        r = subprocess.run(["/usr/bin/sandbox-exec", "-p", rig.prof, AS + "/bin/dirijor"] + args, input="{}", capture_output=True, text=True, timeout=20,
                           env=dict(rig.env, DIRIJOR_SESSION_ID=idle, DIRIJOR_SOCKET=AS + "/daemon.sock"))
        print("  dirijor %s: exit %d in %.0f ms, %r" % (args[0], r.returncode, (time.time() - t1) * 1000, r.stdout.strip()[:40]))
        assert r.returncode == 0
    r = subprocess.run(["/usr/bin/sandbox-exec", "-p", rig.prof, AS + "/bin/dirijor-mcp"], input=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "x", "version": "1"}}}) + "\n" + json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "whoami", "arguments": {}}}) + "\n",
                       capture_output=True, text=True, timeout=30, env=dict(rig.env, DIRIJOR_SESSION_ID=idle, DIRIJOR_SOCKET=AS + "/daemon.sock"))
    time.sleep(1)
    assert not rig.engine_up() and not [c for _, _, c in pids_of_rig() if "dirijord-rs" in c and "sandbox" not in c], "nothing started the Engine again"
    print("  dirijor-mcp without an Engine: exit %d, the Engine stays gone" % r.returncode)

    # Each schedule ran once: the first in 1.0, the second here. 1.0 opened again catches up on
    # nothing.
    while time.time() < t_second + 20:
        time.sleep(1)
    rig.start_engine()
    time.sleep(5)
    rec = {x["id"]: x for x in (json.loads(r[0]) for r in sqlite3.connect(AS + "/schedules-v1.sqlite").execute("select record from schedules_v1"))}
    there = {n: [int(x["dueAt"] / 1000) for x in rec[i].get("runs", [])] for n, i in (("first", first), ("second", second))}
    here = rig.schedules()
    print("  first due %d, second due %d; ran in 1.0: %s; here: %s" % (t_first, t_second, there, here))
    assert there == {"first": [t_first], "second": []}, there
    assert [d for d, rid in here["second"]] == [t_second], here
    assert [r for r in here["first"] if not r[1].startswith("d1-")] == [], "the first didn't run again here"
    assert not rec[first]["enabled"] and not rec[second]["enabled"], "off in 1.0"
    assert alive(idle_pid) and alive(busy_pid)

    # Closing a row ends that session and only that one.
    a.send(CLOSE)
    wait(lambda: not alive(idle_pid), 10, "closing the row ends the session")
    assert alive(busy_pid) and alive(paused_pid)


def ends(rig):
    """(c): quitting lands in the shell; a session that ended resumes here by itself."""
    rig.start_engine()
    quit_, quit_pid = rig.spawn()
    kill, kill_pid = rig.spawn()
    rig.start_odin()
    a, b = Pane(rig, "dtquit", quit_, "conv-quit"), Pane(rig, "dtkill", kill, "conv-kill")
    wait(lambda: "Fake agent" in rig.text("dtquit")["text"] and "Fake agent" in rig.text("dtkill")["text"])
    wait(lambda: not rig.engine_up(), 60, "no app: the Engine stops")
    a.type("\x04")
    wait(lambda: rig.term("dtquit")["agent"] == "Shell", 10, "quitting: the tab is a shell")
    a.type("echo in-the-''shell\r")
    wait(lambda: "in-the-shell" in rig.text("dtquit")["text"], 15, "and it works")
    assert not alive(quit_pid) and rig.term("dtquit")["running"]
    print("  quit: same tab, login shell in 1.0's holder")
    rig.holder(kill, {"op": "kill-tree"})
    wait(lambda: "resume conv-kill" in open(R + "/fake/argv").read(), 15, "ended from outside: resumed here")
    wait(lambda: rig.term("dtkill")["running"] and "Fake agent pid" in rig.text("dtkill")["text"], 10)
    new = int(re.findall(r"^(\d+) .*resume conv-kill", open(R + "/fake/argv").read(), re.M)[-1])
    assert new != kill_pid and not alive(kill_pid) and alive(new)
    assert open(R + "/fake/argv").read().count("resume conv-kill") == 1, "started once"
    print("  killed: resumed here as `%s`" % [c for p, _, c in pids_of_rig() if p == new][0].split("codex", 1)[1].strip()[:60])
    # A row opened after its session ended: an ordinary resume at once.
    c = Pane(rig, "dtgone", kill, "conv-gone")
    wait(lambda: "resume conv-gone" in open(R + "/fake/argv").read(), 15, "gone: resumes at once")
    c.close()


def migrated(rig):
    """The row the import makes (diri1_rows.odin): while the session runs in 1.0 it is that terminal,
    never a second process; once it ended there it resumes with 1.0's own launch settings."""
    rig.start_engine()
    sid, pid = rig.spawn()
    rig.start_odin()
    before = open(R + "/fake/argv").read()
    tid = "d1c3c3c3c3c3c3c3c3"
    pane = Pane(rig, tid, sid, "conv-moved", meta=json.dumps({"project": R + "/proj", "d1": {"sid": sid, "bin": "codex", "args": ["--model", "m1"]}}))
    same_screen(rig, tid, rig.d1_text(sid), "the same terminal")
    time.sleep(1)
    assert alive(pid) and open(R + "/fake/argv").read() == before, "nothing was started"
    rig.holder(sid, {"op": "kill-tree"})
    wait(lambda: "resume conv-moved" in open(R + "/fake/argv").read(), 15, "ended there: resumed here")
    runs = [l for l in open(R + "/fake/argv") if "resume conv-moved" in l]
    assert len(runs) == 1 and "--model m1" in runs[0], runs
    pane.close()
    print("  resumed as `%s`" % runs[0].split(" ", 1)[1].strip()[:80])


def phone(rig):
    """The iPhone app on sessions that run in 1.0's holders, some not opened in Odin yet, with
    Odin's app quit: the same screen, typing, sizes and closing, and never a second process."""
    import base64
    import phone_e2e as P
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    token = os.urandom(32).hex()
    os.makedirs(AS, exist_ok=True)
    fd = os.open(AS + "/phone-access.token", os.O_WRONLY | os.O_CREAT, 0o600)
    os.write(fd, token.encode())
    os.close(fd)
    rig.env["DIRI_PHONE_LOOPBACK"] = str(port)
    rig.start_engine()
    one, one_pid = rig.spawn()
    two, two_pid = rig.spawn()
    three, three_pid = rig.spawn()
    rig.rpc("session.send_text", {"sessionID": one, "text": "typed in 1.0", "submit": False})
    wait(lambda: "typed in 1.0" in rig.d1_text(one), 10, "1.0 types")
    shown = rig.d1_text(one)
    started = open(R + "/fake/argv").read()
    entry = lambda sid, n, **kw: dict({"sid": sid, "agent": "Codex", "cwd": R + "/proj", "project": R + "/proj", "title": n, "resume": "conv-" + n,
                                       "ts": 1790000000, "launch": {"sid": sid, "bin": "codex", "args": ["--model", "m1"]}}, **kw)
    open(HOME + "/.diri-odin/diri1_rows.json", "w").write(json.dumps({"version": 1, "tabs": [], "rows": [
        entry(one, "one-0001"), entry(two, "two-0001", parent=one), entry(three, "three-01")]}))
    rig.start_odin()
    p = P.Phone(port, token)

    def up():
        try:
            return p.raw("GET", "/api/health")[0] == 200
        except OSError:
            return False
    wait(up, 10, "the gateway")
    a, b, c = P.d1_id(one), P.d1_id(two), P.d1_id(three)
    assert {a, b, c} == {r["id"] for r in p.rows()} and p.row(b)["parent"] == a
    screen = lambda t: p("GET", "/api/session/%s/screen" % t)["text"]
    grid = lambda t: p("GET", "/api/session/%s/grid" % t)
    key = lambda t, s: p("POST", "/api/session/%s/input" % t, {"data": base64.b64encode(s.encode()).decode(), "id": os.urandom(4).hex()})
    st = p.stream("/api/session/%s/stream" % a)
    wait(lambda: st.of("snapshot"), 10, "a stream")
    wait(lambda: norm(screen(a)) == norm(shown), 8, "the same screen\n%s" % screen(a))
    key(a, "+phone")
    wait(lambda: "typed in 1.0+phone" in rig.d1_text(one), 10, "typing on the phone shows in 1.0")
    wait(lambda: "typed in 1.0+phone" in screen(a), 10, "and on the phone")
    p("POST", "/api/session/%s/resize" % a, {"cols": 50, "rows": 20})
    wait(lambda: "size 50x20" in screen(a) and grid(a)["cols"] == 50, 10, "the phone's size")
    p("POST", "/api/session/%s/refit" % a, {})
    wait(lambda: "size 100x30" in screen(a) and grid(a)["cols"] == 100, 10, "the size from before")
    key(a, "\x13")
    wait(lambda: any("count" in json.dumps(e) for e in st.of("diff")), 10, "its output streams")
    key(a, "\x13")
    # The Mac opens the row the phone opened: the same terminal.
    pane = Pane(rig, a, one, "conv-one-0001")
    wait(lambda: pane.pump(0.05) or pane.snapshots, 10, "the Mac's pane")
    assert rig.term(a)["pid"] == rig.holder(one, {"op": "stat"})["stat"]["childPID"]
    pane.close()
    st.close()
    # Nothing was started, also after 1.0's Engine left and Odin's daemon was replaced.
    wait(lambda: not rig.engine_up(), 60, "no app: the Engine stops")
    key(a, "!")
    wait(lambda: "+phone!" in screen(a), 10, "typing with no Engine")
    rig.upgrade("b")
    wait(up, 10, "the gateway after the upgrade")
    key(a, "?")
    wait(lambda: "+phone!?" in screen(a), 10, "typing after the upgrade")
    assert open(R + "/fake/argv").read() == started, "nothing was started"
    # Closing ends that session and only that one, opened here or not.
    p("POST", "/api/session/%s/kill" % a, {})
    wait(lambda: not alive(one_pid), 10, "closed on the phone: the session ends")
    assert alive(two_pid) and alive(three_pid)
    p("POST", "/api/session/%s/kill" % b, {})
    wait(lambda: not alive(two_pid), 10, "closed without opening it: the session ends")
    wait(lambda: [r["id"] for r in p.rows()] == [c], 10, "both rows are gone")
    assert alive(three_pid) and open(R + "/fake/argv").read() == started
    # Ended from outside while the phone shows it: it goes on here, resumed with 1.0's settings.
    st = p.stream("/api/session/%s/stream" % c)
    wait(lambda: "Fake agent pid %d" % three_pid in screen(c), 10, "the third one's screen")
    rig.holder(three, {"op": "kill-tree"})
    wait(lambda: "resume conv-three-01" in open(R + "/fake/argv").read(), 15, "resumed")
    wait(lambda: "Fake agent pid" in screen(c) and "pid %d" % three_pid not in screen(c), 10, "and on the phone")
    assert not alive(three_pid) and not st.closed and not st.of("exit")
    runs = [l for l in open(R + "/fake/argv") if "resume conv-three-01" in l]
    assert len(runs) == 1 and "--model m1" in runs[0], runs


def gone(rig):
    """1.0's updater quit: the Engine refuses to leave while a session runs. Then it is dead before
    Odin starts (killed with the app): the sessions attach and the schedule moves all the same."""
    rig.start_engine()
    sid, pid = rig.spawn()
    sched = rig.rpc("schedule.create", {"title": "t", "when": {"kind": "cron", "expr": "0 9 * * *"},
                    "spawn": {"kind": {"codex": {}}, "cwd": R + "/proj", "initialPrompt": "go"}})["id"]
    s = socket.socket(socket.AF_UNIX)
    s.settimeout(5)
    s.connect(AS + "/daemon.sock")
    s.sendall(b'{"id":1,"method":"daemon.shutdown_if_idle","params":{}}\n')
    print("  shutdown_if_idle with a session: %s" % s.recv(4096).decode().strip()[:160])
    s.close()
    time.sleep(1)
    assert rig.engine_up() and alive(pid)
    shown = rig.d1_text(sid)
    for p, _, c in pids_of_rig():
        if c.startswith(R + "/d1bin/dirijord-rs"):
            os.kill(p, signal.SIGKILL)
    wait(lambda: not rig.engine_up(), 5)
    rig.start_odin()
    a = Pane(rig, "dt1", sid, "conv")
    same_screen(rig, "dt1", shown, "identical screen with no Engine")
    a.type("hello")
    wait(lambda: "hello" in rig.text("dt1")["text"], 10)
    assert alive(pid)
    rec = lambda: [x for x in (json.loads(r[0]) for r in sqlite3.connect(AS + "/schedules-v1.sqlite").execute("select record from schedules_v1")) if x["id"] == sched][0]
    time.sleep(1)
    assert rec()["enabled"], "Odin doesn't know its agent's models yet: it isn't lost, it waits"
    rig.write_models()
    wait(lambda: not rec()["enabled"], 70, "the schedule moved")
    # 1.0 is opened again: its Engine adopts the same session and leaves the schedule off.
    rig.start_engine()
    wait(lambda: "hello" in rig.d1_text(sid), 10, "1.0 shows the same terminal again")
    assert alive(pid) and not rec()["enabled"] and rig.term("dt1")["running"]


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    only = sys.argv[sys.argv.index("--only") + 1] if "--only" in sys.argv else None
    if only:
        args.remove(only)
    for f in (migrated, ends, gone, phone, live):
        if only and f.__name__ != only:
            continue
        rig = Rig(args[0], args[1], args[2] if len(args) > 2 else None)
        print(f.__name__)
        try:
            f(rig)
            print("  ok")
        finally:
            rig.cleanup()
            if "--keep" not in sys.argv:
                shutil.rmtree(R, ignore_errors=True)


if __name__ == "__main__":
    main()
