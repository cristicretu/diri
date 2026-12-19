#!/usr/bin/env python3
"""Checks a real Windows PC as a Diri host, one stage at a time, stopping at the first failure.

    DIRI_WINDOWS_HOST=pc scripts/windows_host_check.py [STAGE...] [--tests BINARY]

DIRI_WINDOWS_HOST is an ssh target that `ssh` reaches without asking anything. Without it nothing runs.
Stages, in order (all but the last three when none is named):
  local     this computer only: ssh finds the target's settings with the HOME the check uses
  probe     read-only on the PC: the app's PowerShell question through its SSH server
  install   the app's own way in: the helper goes to %USERPROFILE%\\.diri-odin-host\\bin, checksum checked
  sessions  terminals, resizing, dropped links, programs on pipes, over the helper's protocol
  scripts   what the phone and the setup page ask: agents, folders, the network address
  app       the app without a window: a host, a terminal, one chat turn with the PC's own `claude`
  left      read-only: what is on the PC now
  agents    installs Claude Code on the PC if it isn't there, as the app's button does, then one chat signed in
            as this Mac is: it SENDS this account's Claude sign-in to the PC
  wake      the PC is OFF: sends the packet, then waits for it as the app does (up to 5 minutes).
            DIRI_WINDOWS_WAKE_ADDR and _PORT: the router's. DIRI_WINDOWS_WAKE_MAC unless `scripts` found it.
  remove    deletes .diri-odin-host on the PC (refused while sessions run), with any sign-in sent there, and
            the check's folder here. Claude Code stays; it says where

BINARY is the app's tests, built in diri-odin/ after ./build.sh with:
  odin test src -define:ODIN_TEST_NAMES=diri.test_remote_windows_real_host -keep-executable -out:BINARY ...
(the other flags are in .github/workflows/odin-platforms.yml).

It prints markers, exit codes, sizes and timings, and never names, addresses, folders or what a program
wrote. No sign-in of this computer is sent but by `agents`: the check has a HOME of its own, and `app`
is set to the PC's logins. ssh itself still reads the account's real ~/.ssh, and isn't allowed to add to it
(UpdateHostKeys=no)."""
import base64, json, os, re, shutil, stat, struct, subprocess, sys, time

sys.dont_write_bytecode = True
import host_link
from host_link import KILL, PIPE_STDIN, PLAIN, RESIZE, RETURN_SHELL, STATS, STATS_REQ, s

STAGES = ["local", "probe", "install", "sessions", "scripts", "app", "left", "agents", "wake", "remove"]
ROOT = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
HERE = "/tmp/diri-windows-check-%d" % os.getuid() if hasattr(os, "getuid") else os.path.join(os.environ["TEMP"], "diri-windows-check")
HOME = os.path.join(HERE, "home")
SSH = os.path.join(HERE, "ssh")
SID = "wchk%06x" % (int(time.time()) & 0xFFFFFF)  # this run's sessions
FOLDER = r'"%USERPROFILE%\.diri-odin-host"'
target = os.environ.get("DIRI_WINDOWS_HOST", "")


class Failed(Exception): pass


def need(ok, what):
    if not ok: raise Failed(what)


def say(stage, text): print("%-8s %s" % (stage, text), flush=True)


def ssh_argv(command):
    return ["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "UpdateHostKeys=no", "--", target, command]


def encoded(script): return base64.b64encode(("$ProgressPreference='SilentlyContinue'\n" + script).encode("utf-16-le")).decode()
def ps(script): return ["powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded(script)]


def ask(script, limit=90):
    """One PowerShell script on the PC, over a connection of its own."""
    r = subprocess.run(ssh_argv("powershell -NoProfile -NonInteractive -InputFormat None -OutputFormat Text -EncodedCommand " + encoded(script)),
                       stdin=subprocess.DEVNULL, capture_output=True, timeout=limit)
    return r.returncode, r.stdout.decode("utf-8", "replace")


def tests(stage):
    """A stage that is the app's own code (src/remote_win_real_host_tests.odin)."""
    need(binary and os.path.exists(binary), "needs --tests BINARY (see --help)")
    env = dict(os.environ, HOME=HOME, DIRI_WINDOWS_HOST=target, DIRI_WINDOWS_HOST_STAGE=stage, DIRI_WINDOWS_HOST_SSH=SSH)
    p = subprocess.Popen([binary], cwd=ROOT, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    lines = []
    for line in p.stdout:
        if line.startswith("WIN "): say(stage, line[4:].rstrip())
        lines += re.findall(r"remote_win_real_host_tests\.odin:(\d+)", line)
    code = p.wait()
    need(code == 0, "exit %d, remote_win_real_host_tests.odin line %s" % (code, ", ".join(dict.fromkeys(lines)) or "?"))


def local():
    def seen(home): return subprocess.run(["ssh", "-G", "--", target], env=dict(os.environ, HOME=home), capture_output=True).stdout
    a, b = seen(os.environ["HOME"]), seen(HOME)
    need(a and a == b, "ssh reads other settings with another HOME")
    name = re.search(rb"^hostname (.*)$", a, re.M).group(1).decode()
    say("local", "same_ssh_settings=True alias_known=%s" % (name != target))


def link():
    with open(os.path.join(ROOT, "build/host/manifest.tsv")) as f: build = next(l.split("\t")[1] for l in f if l.startswith("windows-amd64\t"))
    at = time.time()
    l = host_link.Link(ssh_argv(r'"%%USERPROFILE%%\.diri-odin-host\bin\diri-odin-host-%s.exe" serve ready' % build), detail=False)
    need(l.build == build and l.os == "windows", "another helper answered")
    l.took = time.time() - at
    return l


def sessions():
    l = link()
    say("sessions", "link arch=%s minor=%d (%.1f s)" % (l.arch, l.minor, l.took))

    def step(name, f):
        at = time.time()
        try: f()
        except KeyError as e: raise Failed("%s: KeyError" % name) from None
        except Exception as e: raise Failed("%s: %s: %s" % (name, type(e).__name__, e if isinstance(e, (Failed, host_link.Ended, AssertionError)) else "")) from None
        say("sessions", "ok %s (%.1f s)" % (name, time.time() - at))

    def start(name, argv=(), flags=0, **kw):
        err = l.spawn(SID + name, argv, flags, **kw)
        need(not err, "didn't start (%d bytes of reason)" % len(err))
        return SID + name

    def wrote(sid): return l.out[sid].replace(b"\r", b"")

    def shell():
        a = start("a")
        l.type(a, "echo ('sum=' + (40+2))\r"); l.sees(a, "sum=42", 120)
        l.send(RESIZE, s(a) + struct.pack("<HH", 133, 41)); time.sleep(1.5)
        l.type(a, "echo ('w=' + [Console]::WindowWidth)\r"); l.sees(a, "w=133")

    def front():
        l.until("the shell's name", lambda: l.fg.get(SID + "a", "").lower().rsplit("/", 1)[-1] in ("pwsh", "powershell"))

    def ticker(): start("b", ps("0..3000|%{\"tick $_.\";Start-Sleep -Milliseconds 100}")); l.sees(SID + "b", "tick 3.", 120)

    def dropped(hard):
        def f():
            nonlocal l
            b = SID + "b"
            at = l.start[b] + len(l.out[b])
            if hard: l.p.kill(); l.p.wait(10)
            else: l.drop()
            time.sleep(4)
            l = link()
            have = l.sessions()
            need(have.get(b, {}).get("alive"), "the program ended with the connection")
            need(have.get(SID + "a", {}).get("alive"), "the shell ended with the connection")
            l.attach(b, at)
            need(l.start[b] == at, "output was lost: %d bytes" % (l.start[b] - at))
            l.until("more output", lambda: len(re.findall(rb"tick \d+\.", l.out[b])) >= 30)
            n = [int(x) for x in re.findall(rb"tick (\d+)\.", l.out[b])]
            need(n == list(range(n[0], n[0] + len(n))), "a gap or a repeat in %d lines" % len(n))
            l.attach(SID + "a", 0)
            l.type(SID + "a", "echo ('back=' + (50+%d))\r" % hard); l.sees(SID + "a", "back=%d" % (50 + hard))
        return f

    def how():
        code, out = ask("""$r=@{};try{foreach($p in Get-CimInstance Win32_Process -Filter "Name LIKE 'diri-odin-host-%'"){if($p.CommandLine -notmatch ' holder '){continue}
$q=(Get-CimInstance Win32_Process -Filter "ProcessId=$($p.ParentProcessId)").Name;$k='apart';if($q -eq 'WmiPrvSE.exe'){$k='wmi'};$r[$k]=1+$r[$k]}
"HOW apart=$(0+$r['apart']) wmi=$(0+$r['wmi'])"}catch{'HOW not allowed to look'}""")
        m = re.search(r"HOW (apart=\d+ wmi=\d+|not allowed to look)", out)
        say("sessions", "holders started: %s" % (m.group(1) if m else "unknown (exit %d)" % code))

    def ended():
        c = start("c", ps("'x'*3000;'last-words';exit 7"))
        l.until("its end", lambda: c in l.exits, 90)
        need(l.exits[c] == 7, "exit code %d" % l.exits[c])
        need(b"last-words" in wrote(c).replace(b"\n", b""), "the last output is missing")

    def agent():
        d = start("d", ps("'agent-done'"), RETURN_SHELL)
        l.sees(d, "agent-done", 90); time.sleep(2)
        l.type(d, "echo ('sh' + 'ell-here')\r"); l.sees(d, "shell-here", 90)

    def given():
        odd = "two  words; quo\"te; per%PATH%cent; ^&|<>; back\\; \u00fcn\u00ef"
        code = "$b=[Text.Encoding]::UTF8.GetBytes('%s');\"HEX$([BitConverter]::ToString($b))END E=$env:DIRI_CHECK; H=$($pwd.Path -eq $env:USERPROFILE);\"" % odd
        e = start("e", ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", code], PLAIN, env=["DIRI_CHECK=a=b c"])
        l.until("its end", lambda: e in l.exits, 90)
        got = re.search(rb"HEX([0-9A-F-]*)END", wrote(e))
        need(got and bytes.fromhex(got.group(1).decode().replace("-", "")) == odd.encode(), "the argument changed on the way")
        need(b"E=a=b c;" in wrote(e), "the environment is missing")
        need(b"H=True;" in wrote(e), "it didn't start in the user folder")

    def fed():
        c = start("f", ps("[Console]::Out.WriteLine('ready');while(($x=[Console]::In.ReadLine()) -ne $null){[Console]::Out.WriteLine(\"got $($x.Length)\")};'eof'"), PIPE_STDIN)
        l.sees(c, "ready", 90)
        l.type(c, '{"a":1}\n'); l.sees(c, "got 7")
        l.type(c, "y" * 70000 + "\n"); l.sees(c, "got 70000", 60)
        need(b"\x1b" not in l.out[c], "a console is in between")

    def whole():
        g = start("g", ps("[Console]::Out.WriteLine('{\"t\":\"'+('word '*8000)+'\"}');[Console]::Error.WriteLine('on stderr')"), PLAIN)
        l.until("its end", lambda: g in l.exits, 90)
        line = next((x for x in wrote(g).split(b"\n") if x.startswith(b'{"t"')), b"")
        need(len(line) == 40008 and json.loads(line)["t"] == "word " * 8000, "a line of %d bytes" % len(line))
        need(b"on stderr" in wrote(g), "its errors are missing")

    def missing():
        err = l.spawn(SID + "h", ["no-such-program-here"])
        need("no-such-program-here" in err, "%d bytes of reason" % len(err))

    def facts():
        l.send(STATS_REQ); r = l.wait(STATS)
        cores, _, total, avail = r.get("H"), r.get("I"), r.get("Q"), r.get("Q")
        need(cores and total and 0 < avail <= total, "cores=%d" % cores)

    def killed():
        i = start("i", ps("$n=New-Object Diagnostics.ProcessStartInfo 'ping.exe','-n 600 127.0.0.1';$n.UseShellExecute=$false;$p=[Diagnostics.Process]::Start($n);\"PID=$($p.Id).\";Start-Sleep 600"))
        l.until("its child", lambda: re.search(rb"PID=\d+\.", l.out[i]), 90)
        pid = int(re.search(rb"PID=(\d+)\.", l.out[i]).group(1))
        alive = lambda: ask("\"N=$(@(Get-Process -Id %d -ErrorAction SilentlyContinue).Count)\"" % pid)[1].strip()
        need(alive() == "N=1", "its child isn't there")
        l.send(KILL, s(i)); time.sleep(3)
        need(alive() == "N=0", "its child still runs")

    def none_left():
        end = time.time() + 20
        while mine := [x for x in l.sessions() if x.startswith(SID)]:
            need(time.time() < end, "still there: " + " ".join(x[len(SID):] for x in mine))
            for sid in mine: l.send(KILL, s(sid))
            time.sleep(2)

    broke = None
    try:
        for name, f in (("a terminal answers and takes a new size", shell), ("the program in front has a name", front), ("a program runs", ticker),
                        ("it outlives a closed connection, nothing missed", dropped(0)), ("and one that breaks", dropped(1)), ("how it was started", how),
                        ("an exit code, after the last output", ended), ("an agent that quits leaves a shell", agent),
                        ("arguments, environment and folder arrive as given", given), ("a chat reads from a pipe", fed),
                        ("a 40 KB line arrives whole", whole), ("a missing program is named", missing), ("facts about the PC", facts),
                        ("ending a session ends what it started", killed)): step(name, f)
    except Failed as e: broke = e
    try:
        if l.p.poll() is not None: l = link()
        step("the check's own sessions are ended", none_left)
        l.drop()
    except Exception as e: broke = Failed("%s%s" % ("%s; and then " % broke if broke else "", e if isinstance(e, Failed) else "cleaning up: " + type(e).__name__))
    if broke: raise broke


def left():
    code, out = ask("""$d="$env:USERPROFILE\\.diri-odin-host";$n=0;$b=0;if(Test-Path $d){foreach($f in Get-ChildItem $d -Recurse -Force -File){$n++;$b+=$f.Length}}
"LEFT folder=$(Test-Path $d) files=$n bytes=$b processes=$(@(Get-Process -Name 'diri-odin-host-*' -ErrorAction SilentlyContinue).Count)\"""")
    m = re.search(r"LEFT (folder=\w+ files=\d+ bytes=\d+ processes=(\d+))", out)
    need(code == 0 and m, "no answer (exit %d)" % code)
    say("left", m.group(1))
    code, out = ask("""$f="$env:USERPROFILE\\.local\\bin\\claude.exe"
if(Test-Path $f){"CLAUDE version=$((& $f --version) -replace ' .*') bytes=$((Get-Item $f).Length)"}else{'CLAUDE none'}""")
    c = re.search(r"CLAUDE (none|version=[\w.-]* bytes=\d+)", out)
    say("left", "Claude Code: %s" % ("unknown" if not c else "none" if c.group(1) == "none" else "%USERPROFILE%\\.local\\bin\\claude.exe " + c.group(1)))
    return int(m.group(2))


def remove():
    need(left() == 0, "sessions still run there")
    r = subprocess.run(ssh_argv("rmdir /s /q " + FOLDER), stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
    say("remove", "exit=%d" % r.returncode)
    left()
    shutil.rmtree(HERE)


args, binary = sys.argv[1:], ""
if "--tests" in args:
    i = args.index("--tests"); binary = os.path.abspath(args[i + 1]); del args[i:i + 2]
if "--help" in args or [a for a in args if a not in STAGES]: sys.exit(__doc__)
if not target: sys.exit("DIRI_WINDOWS_HOST is not set: nothing to check.")
if not re.fullmatch(r"[A-Za-z0-9_.@:][A-Za-z0-9_.@:-]*", target): sys.exit("DIRI_WINDOWS_HOST isn't an ssh target")
if os.path.lexists(HERE):  # only ever a folder this account made, closed to others
    st = os.lstat(HERE)
    if not stat.S_ISDIR(st.st_mode) or (hasattr(os, "getuid") and (st.st_uid != os.getuid() or st.st_mode & 0o077)): sys.exit("the check's folder isn't its own")
os.makedirs(HERE, 0o700, exist_ok=True)
os.makedirs(os.path.join(HOME, ".diri-odin"), 0o700, exist_ok=True)
with open(SSH, "w") as f: f.write('#!/bin/sh\nexec /usr/bin/ssh -o UpdateHostKeys=no "$@"\n')
os.chmod(SSH, 0o700)
for stage in [x for x in STAGES if x in args] if args else STAGES[:7]:
    at = time.time()
    try:
        if stage in ("probe", "install", "scripts", "app", "agents", "wake"): tests(stage)
        else: globals()[stage]()
    except (Failed, host_link.Ended) as e: sys.exit("%-8s FAILED: %s" % (stage, e))
    except subprocess.TimeoutExpired: sys.exit("%-8s FAILED: no answer in time" % stage)
    say(stage, "done (%.1f s)" % (time.time() - at))
