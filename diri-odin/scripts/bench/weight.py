#!/usr/bin/env python3
"""ADEMark A7 and A9 without a window: what the daemon and 5 working agents weigh, and what stays after quitting.

A7  five chats stream for --secs at 80 tokens/s through the real Claude CLI and the fake API of tokens.py.
    Every process under the daemon is summed with phys_footprint, 2 times a second, p95 reported.
    The app's own window is not in it: add the app's live footprint.
A9  an app connection opens and closes; the footprint 60 s later.

usage: weight.py --work DIR --arena DIR [--diri build/diri-odin] [--secs 60]
"""
import argparse, collections, ctypes, json, os, shutil, socket, subprocess, sys, threading, time
from http.server import ThreadingHTTPServer
import tokens

lib = ctypes.CDLL("/usr/lib/libproc.dylib")


def footprint(pid):  # rusage_info_v2: ri_phys_footprint is the 9th u64 after the 16-byte uuid
    buf = (ctypes.c_uint64 * 64)()
    return buf[2 + 7] / 1e6 if lib.proc_pid_rusage(pid, 2, ctypes.byref(buf)) == 0 else 0


def tree(root):
    rows = [l.split(None, 2) for l in subprocess.run(["ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True).stdout.splitlines()]
    kids = collections.defaultdict(list); cmd = {}
    for p, pp, *c in rows: kids[int(pp)].append(int(p)); cmd[int(p)] = c[0] if c else ""
    out, todo = [], [root]
    while todo:
        p = todo.pop(); out.append((p, cmd.get(p, ""))); todo += kids[p]
    return out


class H(tokens.H):
    def reply_claude(self, b):
        S = self.server
        msg = {"id": f"msg_{time.time_ns()}", "type": "message", "role": "assistant", "model": b.get("model"), "content": [], "stop_reason": None,
               "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}
        self.send_response(200); self.send_header("content-type", "text/event-stream"); self.send_header("connection", "close"); self.end_headers()
        def ev(e): self.wfile.write(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n".encode()); self.wfile.flush()
        ev({"type": "message_start", "message": msg}); ev({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
        end = time.time() + (S.secs if b.get("tools") else 0); n = 0
        while time.time() < end:
            t = "the parser reads a token and " if n % 12 else "\n\n```ts\nconst x = read(line);\n```\n\n"
            ev({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": t}}); n += 1; time.sleep(0.08)
        ev({"type": "content_block_stop", "index": 0}); ev({"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 5}})
        ev({"type": "message_stop"}); self.close_connection = True


ap = argparse.ArgumentParser()
ap.add_argument("--work", required=True); ap.add_argument("--arena", required=True); ap.add_argument("--diri", default="build/diri-odin")
ap.add_argument("--secs", type=float, default=60)
a = ap.parse_args()
a.diri = os.path.abspath(a.diri); a.arena = os.path.realpath(a.arena); a.work = os.path.realpath(a.work)
shutil.rmtree(a.work, ignore_errors=True); os.makedirs(f"{a.work}/home/.claude"); os.makedirs(f"{a.work}/bin")
os.symlink(os.path.realpath(shutil.which("claude")), f"{a.work}/bin/claude")
srv = ThreadingHTTPServer(("127.0.0.1", 0), H); srv.daemon_threads = True; srv.read_files, srv.cwd, srv.secs = False, a.arena, a.secs; srv.handle_error = lambda *x: None
threading.Thread(target=srv.serve_forever, daemon=True).start()
env = {"HOME": f"{a.work}/home", "PATH": f"{a.work}/bin:/usr/bin:/bin", "USER": "bench", "ANTHROPIC_API_KEY": "sk-bench-dummy",
       "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{srv.server_port}", "ENABLE_TOOL_SEARCH": "true", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_AUTOUPDATER": "1"}
d = tokens.Daemon(a, env)
app = socket.socket(socket.AF_UNIX); app.connect(d.sock)
threading.Thread(target=lambda: [None for _ in iter(lambda: app.recv(1 << 16), b"")], daemon=True).start()
try:
    time.sleep(2); print(f"daemon at rest: {footprint(d.p.pid):.1f} MB")
    for i in range(5): d.send(f"replay stream {i}", tokens.MODEL, f"t-1796700000-c{i}")
    time.sleep(4); total, by = [], {}
    t0 = time.time()
    while time.time() - t0 < a.secs - 12:
        ps = [(footprint(p), c) for p, c in tree(d.p.pid)]; total.append(sum(x for x, _ in ps))
        g = collections.defaultdict(list)
        for x, c in ps: g["daemon" if "--daemon" in c else "diri mcp" if "--mcp " in c else "computer use" if "diri-cua" in c else "claude" if "claude" in c else c[:40]].append(x)
        by = {k: f"{len(v)} x {sum(v) / len(v):.1f} MB" for k, v in g.items()}; time.sleep(0.5)
    total.sort(); print(f"A7 with 5 streams, without the app: p95 {total[int(len(total) * .95)]:.0f} MB; {by}")
    time.sleep(16); app.shutdown(socket.SHUT_RDWR); app.close(); time.sleep(60)
    left = [(round(footprint(p), 1), c[:60]) for p, c in tree(d.p.pid) if c and "<defunct>" not in c] if d.p.poll() is None else []
    print(f"A9 60 s after quitting: {sum(x for x, _ in left):.1f} MB {left}")
    print(open(f"{a.work}/daemon.out").read()[-200:])
finally: d.stop()
