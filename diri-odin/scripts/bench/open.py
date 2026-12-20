#!/usr/bin/env python3
"""What opening Diri and an agent's tool call cost when there is a lot of history.

A private daemon with made-up chats (--mb of them), then, --runs times each:
  open      connect as the app does, until the newest messages have all arrived
  tool      one agent asking Diri for the list of sessions (a new MCP server each time)
  schedules one agent asking for the list of schedules
  status    --daemon-status

usage: open.py --work DIR [--diri build/diri-odin] [--mb 8] [--chats 60] [--runs 7] [--json FILE]
Nothing of yours is read or written.
"""
import argparse, json, os, shutil, socket, subprocess, time

ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument("--work", required=True); ap.add_argument("--diri", default="build/diri-odin")
ap.add_argument("--mb", type=float, default=8); ap.add_argument("--chats", type=int, default=60)
ap.add_argument("--runs", type=int, default=7); ap.add_argument("--json")
a = ap.parse_args()
a.diri = os.path.abspath(a.diri); a.work = os.path.realpath(a.work)
shutil.rmtree(a.work, ignore_errors=True); os.makedirs(f"{a.work}/home")
MODEL = "claude-opus-5-5"; per = 40; size = int(a.mb * 1e6 / a.chats / per)
text = lambda k: (f"Message {k}. " + "The parser keeps the cursor where it was and reads the next line. " * (size // 66 + 1))[:size]
state = {"version": 1, "prefs": {}, "groups": [{"name": "work", "path": a.work}], "threads": [
    {"id": f"t-open-{i}", "group_idx": 0, "title": f"Chat {i}", "cwd": a.work, "model_id": MODEL, "last_provider": "claude", "claude_sid": "",
     "messages": [{"from_user": k % 2 == 0, "text": text(k), "model_id": MODEL, "started_at": 1766000000 + k} for k in range(per)]} for i in range(a.chats)]}
json.dump(state, open(f"{a.work}/state.json", "w"))
sockp = f"/tmp/open-{os.getpid()}.sock"
env = {"HOME": f"{a.work}/home", "PATH": "/usr/bin:/bin", "TMPDIR": f"{a.work}/", "DIRI_SOCKET": sockp}
daemon = subprocess.Popen([a.diri, "--daemon", "--sock", sockp, "--state", f"{a.work}/state.json"], env=env, stdout=open(f"{a.work}/daemon.out", "w"), stderr=subprocess.STDOUT)
ms = lambda t: (time.perf_counter() - t) * 1000
out = {"mb": a.mb, "chats": a.chats}


def open_app():
    s = socket.socket(socket.AF_UNIX); s.settimeout(30); t = time.perf_counter(); s.connect(sockp); s.sendall(b'{"op":"get_state","tail":true}\n')
    n, line = 0, []  # pieces of the line so far: joining them at every read would be what we measure
    while True:
        b = s.recv(1 << 20)
        if not b: raise SystemExit("the daemon hung up")
        n += len(b); *ends, rest = b.split(b"\n")
        for e in ends:
            l = b"".join(line + [e]); line = []
            if l.startswith(b'{"ev":"state"') and b'"msg_all"' in l: s.close(); return ms(t), n
        line.append(rest)


def tool(name, args):
    p = subprocess.Popen([a.diri, "--mcp", "--sock", sockp], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    def call(i, m, pr):
        p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": i, "method": m, "params": pr}) + "\n").encode()); p.stdin.flush()
        return p.stdout.readline()
    call(1, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "bench", "version": "1"}})
    t = time.perf_counter(); r = call(2, "tools/call", {"name": name, "arguments": args}); d = ms(t)
    p.kill(); p.wait(); return d, r


try:
    for _ in range(400):
        if os.path.exists(sockp): break
        time.sleep(0.02)
    time.sleep(1.5); open_app()
    med = lambda v: round(sorted(v)[len(v) // 2], 1)
    o = [open_app() for _ in range(a.runs)]; out["open_ms"] = med([x[0] for x in o]); out["open_mb"] = round(o[0][1] / 1e6, 2)
    for key, name in (("tool", "diri_list_sessions"), ("schedules", "diri_list_schedules")):
        r = [tool(name, {}) for _ in range(a.runs)]; out[key + "_ms"] = med([x[0] for x in r]); out[key + "_ok"] = all(b'"result"' in x[1] and b'"isError":true' not in x[1] for x in r)
        if not out[key + "_ok"]: out[key + "_said"] = r[0][1][:300].decode(errors="replace")
    v = []
    for _ in range(a.runs):
        t = time.perf_counter(); r = subprocess.run([a.diri, "--daemon-status", "--sock", sockp], env=env, capture_output=True, timeout=60); v.append(ms(t)); out["status_ok"] = r.returncode == 0
    out["status_ms"] = med(v)
finally:
    print(json.dumps(out, indent=1))
    if a.json: json.dump(out, open(a.json, "w"))
    subprocess.run([a.diri, "--daemon-stop", "--sock", sockp], env=env, capture_output=True, timeout=20)
    try: daemon.wait(5)
    except Exception: daemon.kill()
