#!/usr/bin/env python3
"""What an agent that works through Diri's MCP server waits for, and what its waiting costs.

A private daemon (own home, socket and state) with --mb of made-up history and a stand-in `claude`
that ends its turn when this script says so. Over stdio (`--mcp`) and HTTP (/mcp/_diri):

  tool NAME     one call of each session tool
  finish KIND   a child ends its turn -> the wait on it returns (chat, one of several, terminal)
  idle KIND xN  CPU of the daemon and the MCP server while N waits wait, in ms per second
  proxy         a call to a shared server through Diri, less the same call made directly
  find          find_tools over 8 servers that each take 50 ms to list their tools, first time

usage: mcp.py [--diri build/diri-odin[,other build]] [--rounds 1] [--mb 8] [--json FILE]
Several builds take turns, a fresh daemon each. A round takes about a minute a build. Nothing of yours is read.
"""
import argparse, collections, ctypes, hashlib, hmac, http.client, json, os, re, shutil, signal, socket, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FAKE = r'''#!/usr/bin/env python3
import json, os, re, select, socket, sys, time
if "--version" in sys.argv: print("2.1.346 (Claude Code)"); sys.exit()
if "text" in sys.argv: print("Bench thread"); sys.exit()
def held(asked, stream=None):
    s = socket.socket(socket.AF_UNIX); s.connect(os.environ["BENCH_FINISH"]); s.sendall((re.findall(r"HOLD:([\w-]+)", asked)[-1] + "\n").encode())
    while stream and not select.select([s], [], [], 0.05)[0]: stream()
    if not s.recv(1): os._exit(0)
    return time.clock_gettime_ns(time.CLOCK_UPTIME_RAW) // 1000
def out(o): sys.stdout.write((o if isinstance(o, str) else json.dumps(o) + "\n")); sys.stdout.flush()
if sys.stdin.isatty():
    import tty
    tty.setraw(0); out("\x1b[?2004h\x1b[2J\x1b[H\r\n\u276f \r\n\x1b]9;4;0\x07")
    b = b""
    while True:
        n = os.read(0, 65536); b += n
        if not n: sys.exit()
        if b.endswith(b"\r"):
            out("\x1b]9;4;3\x07\x1b[H* Working (esc to interrupt)\x1b[K"); t = held(b.decode()); b = b""; out("\x1b[Hfin@%d.\x1b[K\x1b]9;4;0\x07" % t)
line = sys.stdin.readline()
out({"type": "system", "subtype": "init", "session_id": "bench-%d" % os.getpid()})
piece = lambda: out({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "the ledger total is right. "}}})
text = "done"
if "HOLD" in line and "FREE" not in line:  # a tagged agent is given the parent's chat
     text = "fin@%d." % held(line, piece if "STREAM" in line else None)
out({"type": "result", "subtype": "success", "is_error": False, "result": text, "duration_ms": 1})
'''
STDIO_SERVER = r'''import json, sys
for l in sys.stdin:
    m = json.loads(l)
    if "id" not in m: continue
    r = {"initialize": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "f", "version": "1"}}, "tools/list": {"tools": [{"name": "echo", "description": "Echo", "inputSchema": {"type": "object"}}]}}.get(m["method"], {"content": [{"type": "text", "text": "ok"}]})
    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
'''
MODEL = "claude-opus-5-5"
KIDS = 24
lib = ctypes.CDLL("/usr/lib/libproc.dylib")
now_us = lambda: time.clock_gettime_ns(time.CLOCK_UPTIME_RAW) // 1000


def cpu_ms(pid):  # rusage_info_v2: user and system time in mach ticks
    buf = (ctypes.c_uint64 * 64)()
    return (buf[2] + buf[3]) * 125 / 3 / 1e6 if lib.proc_pid_rusage(pid, 2, ctypes.byref(buf)) == 0 else 0


class Upstream(BaseHTTPRequestHandler):  # a shared MCP server over HTTP
    protocol_version = "HTTP/1.1"; disable_nagle_algorithm = True
    def log_message(self, *a): pass
    def do_POST(self):
        m = json.loads(self.rfile.read(int(self.headers["Content-Length"]))); k = m.get("method")
        if "id" not in m: self.send_response(202); self.send_header("Content-Length", "0"); self.end_headers(); return
        if k == "tools/list": time.sleep(self.server.list_s)
        r = {"initialize": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "f", "version": "1"}},
             "tools/list": {"tools": [{"name": f"tool_{i}", "description": "Look something up", "inputSchema": {"type": "object"}} for i in range(20)]}}.get(k, {"content": [{"type": "text", "text": "ok"}]})
        b = json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)


class Stdio:
    def __init__(self, b, sid):
        self.p = subprocess.Popen([b.diri, "--mcp", "--sock", b.sock], env=b.env | {"DIRI_SESSION_ID": sid}, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.pid, self.n, self.lock, self.got = self.p.pid, 0, threading.Lock(), {}
        threading.Thread(target=self.read, daemon=True).start()
    def read(self):
        for l in self.p.stdout:
            t = now_us(); m = json.loads(l); w = self.got.get(m["id"])
            if w: w[1:] = [t, m]; w[0].set()
    def rpc(self, method, params, timeout=60):
        w = [threading.Event()]
        with self.lock:
            self.n += 1; i = self.n; self.got[i] = w
            t = now_us(); self.p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}) + "\n").encode()); self.p.stdin.flush()
        if not w[0].wait(timeout): raise SystemExit(f"no answer to {method} {params}")
        return t, w[1], w[2]
    def close(self): self.p.kill(); self.p.wait()


class Http:  # Claude's way: a connection that stays open, one more for each call in flight
    def __init__(self, b, sid, path="/mcp/_diri"):
        key = bytes.fromhex(open(f"{b.dir}/mcp-gateway.key").read().strip()); tag = hmac.new(key, f"mcpx1 {sid}".encode(), hashlib.sha256).hexdigest()[:32]
        self.port = json.load(open(f"{b.dir}/mcp-gateway.json"))["port"]; self.h = {"Authorization": f"Bearer dmcp1.{sid}.{tag}", "Content-Type": "application/json"}
        self.path, self.free, self.pid = path, [], 0
    def rpc(self, method, params, timeout=60):
        c = self.free.pop() if self.free else http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        if c.sock is None: c.connect(); c.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        t = now_us(); c.request("POST", self.path, json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}), self.h)
        r = c.getresponse(); b = r.read(); e = now_us(); self.free.append(c)
        return t, e, json.loads(b)
    def close(self): [c.close() for c in self.free]


class Bench:
    def __init__(self, diri, mb):
        self.diri, self.dir = os.path.abspath(diri), f"/tmp/mcpb-{os.getpid()}"; w = self.dir
        shutil.rmtree(w, ignore_errors=True); [os.makedirs(f"{w}/{x}") for x in ("home/.claude", "home/tmp", "bin", "arena")]
        open(f"{w}/bin/claude", "w").write(FAKE); os.chmod(f"{w}/bin/claude", 0o755); open(f"{w}/server.py", "w").write(STDIO_SERVER)
        subprocess.run(["git", "init", "-q", f"{w}/arena"], check=True)
        per, chats = 40, 60; size = int(mb * 1e6 / chats / per)
        text = lambda k: (f"Message {k}. " + "The parser keeps the cursor where it was and reads the next line. " * (size // 66 + 1))[:size]
        chat = lambda i, n, **k: {"id": i, "group_idx": 0, "title": i, "cwd": f"{w}/arena", "model_id": MODEL, "last_provider": "claude", "claude_sid": "", "updated_at": 1766000000,
                                  "messages": [{"from_user": j % 2 == 0, "text": text(j), "model_id": MODEL, "started_at": 1766000000 + j} for j in range(n)]} | k
        st = {"version": 1, "prefs": {"onboarding_completed": True, "default_model": MODEL}, "groups": [{"name": "arena", "path": f"{w}/arena"}],
              "threads": [chat("t-parent", 2)] + [chat(f"t-kid-{i}", 2, parent_id="t-parent") for i in range(KIDS)] + [chat(f"t-old-{i}", per) for i in range(chats)]}
        json.dump(st, open(f"{w}/state.json", "w"))
        self.up = [self.upstream(0)] + [self.upstream(0.05) for _ in range(8)]
        srv = lambda i, **k: {"id": f"s{i}", "name": f"fake{i}", "slug": f"fake{i}", "enabled": True, "auth": "none"} | k
        json.dump({"version": 1, "servers": [srv(i, url=f"http://127.0.0.1:{u.server_port}/mcp") for i, u in enumerate(self.up)] + [srv(9, command=sys.executable, args=[f"{w}/server.py"])]}, open(f"{w}/mcp-servers.json", "w"))
        os.chmod(f"{w}/mcp-servers.json", 0o600)
        self.sock, self.waiting, self.cv = f"{w}/d.sock", {}, threading.Condition()
        self.env = {"HOME": f"{w}/home", "TMPDIR": f"{w}/home/tmp", "PATH": f"{w}/bin:/usr/bin:/bin", "USER": "bench", "SHELL": "/bin/sh", "DIRI_DAEMON_NO_LAUNCHD": "1", "DIRI_TELEMETRY": "0",
                    "DO_NOT_TRACK": "1", "ANTHROPIC_API_KEY": "sk-bench-dummy", "BENCH_FINISH": f"{w}/fin.sock"}
        self.fin = socket.socket(socket.AF_UNIX); self.fin.bind(f"{w}/fin.sock"); self.fin.listen(64); threading.Thread(target=self.hold, daemon=True).start()
        self.d = subprocess.Popen([self.diri, "--daemon", "--sock", self.sock, "--state", f"{w}/state.json"], env=self.env, stdout=open(f"{w}/daemon.out", "w"), stderr=subprocess.STDOUT)
        for _ in range(400):
            if os.path.exists(self.sock) and os.path.exists(f"{w}/mcp-gateway.json"): break
            time.sleep(0.02)
        time.sleep(1)

    def upstream(self, list_s):
        s = ThreadingHTTPServer(("127.0.0.1", 0), Upstream); s.list_s = list_s; s.daemon_threads = True
        threading.Thread(target=s.serve_forever, daemon=True).start(); return s

    def hold(self):  # agents that wait to be told to finish
        while True:
            try: c, _ = self.fin.accept()
            except OSError: return
            i = c.makefile().readline().strip()
            with self.cv: self.waiting[i] = c; self.cv.notify_all()

    def until_held(self, i):
        with self.cv:
            if not self.cv.wait_for(lambda: i in self.waiting, 20): raise SystemExit(f"{i} never started; holding {list(self.waiting)}")

    def finish(self, i):
        with self.cv: c = self.waiting.pop(i)
        c.sendall(b"x"); c.close()

    def op(self, o):
        s = socket.socket(socket.AF_UNIX); s.connect(self.sock); s.sendall(b'{"op":"greet","state":false}\n' + json.dumps(o).encode() + b"\n"); time.sleep(0.05); s.close()

    def stop(self):
        subprocess.run([self.diri, "--daemon-stop", "--force", "--sock", self.sock], env=self.env, capture_output=True, timeout=20)
        for c in self.waiting.values(): c.close()
        try: self.d.wait(5)
        except subprocess.TimeoutExpired: self.d.kill(); self.d.wait()
        self.fin.close(); [u.shutdown() for u in self.up]; [u.server_close() for u in self.up]; shutil.rmtree(self.dir, ignore_errors=True)


def run(diri, mb, res, parts):
    b = Bench(diri, mb)
    def call(c, name, args, key=None, bad_ok=False):
        t, e, m = c.rpc("tools/call", {"name": name, "arguments": args}); r = m.get("result") or {}; text = (r.get("content") or [{}])[0].get("text", "")
        if (r.get("isError") or "error" in m) and not bad_ok: raise SystemExit(f"{name} {args}: {json.dumps(m)[:400]}")
        if key: res[key].append((e - t) / 1000)
        return e, text
    fin_us = lambda text: int(re.findall(r"fin@(\d+)\.", text)[-1])
    try:
        ways = [("stdio", Stdio(b, "t-parent")), ("http", Http(b, "t-parent"))]
        b.op({"op": "send", "thread_id": "t-parent", "group_idx": 0, "model_id": MODEL, "mode": "auto", "perm_mode": "full", "prompt": "HOLD:t-parent", "cwd": f"{b.dir}/arena"}); b.until_held("t-parent")
        for way, c in ways:
            if "tools" in parts:
                kid = Stdio(b, "t-kid-0") if way == "stdio" else Http(b, "t-kid-0")
                for k in range(5):
                    tool = lambda n, a={}, who=c, **kw: call(who, n, a, f"{way} tool {n}", **kw)[1]
                    for n in ("diri_whoami", "diri_list_sessions", "diri_list_children", "diri_list_schedules", "diri_list_event_sources", "diri_list_routes", "diri_events_log", "diri_notes_list", "diri_agent_defaults", "diri_list_hosts"): tool(n)
                    tool("diri_read_session", {"session_id": "t-old-3"})
                    new = json.loads(tool("diri_open_session", {"kind": "chat", "prompt": "hi", "title": "New"}))["session_id"]
                    tool("diri_wait_for_session", {"session_id": new})  # it answers at once: the whole of a tiny turn
                    tool("diri_send_message", {"session_id": new, "prompt": "more"}); call(c, "diri_wait_for_session", {"session_id": new})
                    tool("diri_split_pane", {"direction": "right", "session_id": new}); tool("diri_set_parent", {"session_id": new, "parent_session_id": ""})
                    tool("diri_close_session", {"session_id": new})
                    tag = json.loads(tool("diri_tag_agent", {"agent": "claude:default", "prompt": "FREE"}))["child_session_id"]; call(c, "diri_wait_for_session", {"session_id": tag}); call(c, "diri_close_session", {"session_id": tag})
                    tool("diri_report_to_parent", {"summary": "half way", "status": "update"}, kid)
                    note = json.loads(tool("diri_notes_create", {"title": "n", "markdown": "# One\n\ntwo", "open_in_split": "none"})); nid = note.get("note_id") or note.get("id")
                    tool("diri_notes_append", {"note_id": nid, "markdown": "three"}); tool("diri_notes_read", {"note_id": nid})
                    tool("diri_open_browser", {"url": "http://127.0.0.1:9/", "split": "none"})
                    term = json.loads(tool("diri_open_session", {"kind": "shell", "title": "sh"}, ))["session_id"]
                    call(c, "diri_send_keys", {"session_id": term, "keys": ["true", "enter"]}, f"{way} tool diri_send_keys"); call(c, "diri_read_session", {"session_id": term}, f"{way} tool diri_read_session (terminal)")
                    call(c, "diri_close_session", {"session_id": term}, f"{way} tool diri_close_session (terminal)")
                kid.close()
            kids = [f"t-kid-{i}" for i in range(1, 21)]
            def begin(i, stream=False): call(c, "diri_send_message", {"session_id": i, "prompt": f"HOLD:{i}" + (" STREAM" if stream else "")}); b.until_held(i)
            def wait_on(args, sink): th = threading.Thread(target=lambda: sink.append(call(c, "diri_wait_for_session", args | {"timeout_s": 60}))); th.start(); return th
            if "finish" in parts:
                [begin(i) for i in kids[10:14]]  # others still at work
                for k in range(6):
                    for kind, args in (("chat", {"session_id": kids[0]}), ("chat of 5", {"session_ids": [kids[0]] + kids[10:14]})):
                        begin(kids[0]); got = []; th = wait_on(args, got); time.sleep(0.35 + 0.037 * k); b.finish(kids[0]); th.join(); res[f"{way} finish {kind}"].append((got[0][0] - fin_us(got[0][1])) / 1000)
                [b.finish(i) for i in kids[10:14]]
                term = json.loads(call(c, "diri_open_session", {"kind": "claude", "title": "tui", "prompt": "HOLD:tui"})[1])["session_id"]
                for k in range(6):
                    if k: call(c, "diri_send_message", {"session_id": term, "prompt": "HOLD:tui"})
                    b.until_held("tui"); got = []; th = wait_on({"session_id": term} if k % 2 else {"session_ids": [term]}, got); time.sleep(0.6 + 0.037 * k); b.finish("tui"); th.join()
                    res[f"{way} finish terminal"].append((got[0][0] - fin_us(got[0][1])) / 1000)
                call(c, "diri_close_session", {"session_id": term})
            if "idle" in parts:
                def idle(name, targets, stream):
                    got = []; [begin(i, stream) for i in targets if i.startswith("t-")]; time.sleep(0.3)
                    pids = [b.d.pid] + ([c.pid] if c.pid else []); bare = [0, 0]
                    if stream: q = [cpu_ms(p) for p in pids]; t = now_us(); time.sleep(2); s = (now_us() - t) / 1e6; bare = [(cpu_ms(p) - x) / s for p, x in zip(pids, q)]
                    ths = [wait_on({"session_id": i}, got) for i in targets]; time.sleep(0.7)
                    q = [cpu_ms(p) for p in pids]; t = now_us(); time.sleep(2); s = (now_us() - t) / 1e6; r = [(cpu_ms(p) - x) / s for p, x in zip(pids, q)]
                    for who, x, y in zip(("daemon", "mcp"), r, bare): res[f"{way} idle {name} x{len(targets)}: {who} (less {'same without waits' if stream else 'nothing'})"].append(x - (y if stream else 0))
                    [b.finish(i if i.startswith("t-") else f"tui-{k}") for k, i in enumerate(targets)]; [th.join() for th in ths]
                idle("chat", kids[:1], False); idle("chat", kids, False); idle("chat, writing", kids, True)
                terms = [json.loads(call(c, "diri_open_session", {"kind": "claude", "title": "tui", "prompt": f"HOLD:tui-{i}"})[1])["session_id"] for i in range(20)]; [b.until_held(f"tui-{i}") for i in range(20)]; time.sleep(1.2)
                idle("terminal", terms, False); [call(c, "diri_close_session", {"session_id": i}) for i in terms]
        if "proxy" in parts:
            direct = http.client.HTTPConnection("127.0.0.1", b.up[0].server_port); direct.connect(); direct.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1); body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "tool_1", "arguments": {}}})
            for _ in range(60): t = now_us(); direct.request("POST", "/mcp", body, {"Content-Type": "application/json"}); direct.getresponse().read(); res["proxy direct"].append((now_us() - t) / 1000)
            for name, path in (("http server", "/mcp/fake0"), ("local server", "/mcp/fake9")):
                h = Http(b, "t-parent", path); h.rpc("initialize", {"protocolVersion": "2025-06-18"}); t, e, _ = h.rpc("tools/call", {"name": "tool_1", "arguments": {}}); res[f"proxy {name}, first call"].append((e - t) / 1000)
                for _ in range(60): t, e, m = h.rpc("tools/call", {"name": "tool_1", "arguments": {}}); assert "result" in m, m; res[f"proxy {name}"].append((e - t) / 1000)
                h.close()
            h = Http(b, "t-parent", "/mcp")
            for k in range(4): t, e, m = h.rpc("tools/call", {"name": "find_tools", "arguments": {"query": "tool_19"}}); assert "fake8" in json.dumps(m), m; res["find, first time" if k == 0 else "find, again"].append((e - t) / 1000)
            h.close()
        [c.close() for _, c in ways]
    finally: b.stop()


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--diri", default="build/diri-odin"); ap.add_argument("--rounds", type=int, default=1); ap.add_argument("--mb", type=float, default=8)
    ap.add_argument("--parts", default="tools,finish,idle,proxy"); ap.add_argument("--json"); a = ap.parse_args()
    builds = a.diri.split(","); res = [collections.defaultdict(list) for _ in builds]
    for r in range(a.rounds):
        for i in (range(len(builds)) if r % 2 == 0 else reversed(range(len(builds)))): run(builds[i], a.mb, res[i], a.parts.split(","))
    pct = lambda v, p: sorted(v)[min(len(v) - 1, int(len(v) * p))] if v else float("nan")
    print(f"{'ms: p50 / p95':64}" + "".join(f"{os.path.basename(b)[-20:]:>22}" for b in builds))
    for k in res[0]: print(f"{k:64}" + "".join(f"{pct(x[k], .5):>12.2f} /{pct(x[k], .95):>8.2f}" for x in res) + f"   n={len(res[0][k])}")
    if a.json: json.dump([dict(x) for x in res], open(a.json, "w"))
