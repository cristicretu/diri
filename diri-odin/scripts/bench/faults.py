#!/usr/bin/env python3
"""ADEMark C2, C4, C5 and C6 without a model: does a chat finish when something goes wrong, with nobody touching it?

The real Claude CLI works through a scripted task (10 commands, 2 s each) behind a private daemon and
the local fake API of tokens.py. Part way through one thing happens:
  kill     C4: `kill -9` on the agent
  cut      C5: the API refuses connections for 30 s
  hang     C5: the API accepts and never answers for 30 s
  restart  C6: the app's connection goes away and comes back; the daemon keeps the turn
  follow   C2: three messages are sent while it works; each must reach the model
Passes when the task completes without a manual "continue".

usage: faults.py --work DIR --arena DIR [--diri build/diri-odin] [--cases kill,cut,hang,restart,follow]
"""
import argparse, json, os, shutil, signal, socket, struct, subprocess, sys, threading, time
from http.server import ThreadingHTTPServer
import tokens

STEPS = 10


class H(tokens.H):
    def do_POST(self):
        S = self.server
        if time.time() < S.cut_until:
            if S.cut_kind == "cut":  # a reset, as a blocked route gives
                self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)); self.connection.close()
            else: time.sleep(900)
            self.close_connection = True; return
        super().do_POST()

    def reply_claude(self, b):
        S = self.server
        msgs = tokens.js(b.get("messages"))
        n = sum(1 for m in b.get("messages") or [] for x in (m["content"] if isinstance(m["content"], list) else []) if x.get("type") == "tool_result")
        S.log.append((round(time.time() - S.t0, 1), n)); S.seen = msgs
        busy = b.get("tools") and n < STEPS
        block = {"type": "tool_use", "id": f"toolu_{time.time_ns()}", "name": "Bash", "input": {}} if busy else {"type": "text", "text": ""}
        delta = {"type": "input_json_delta", "partial_json": json.dumps({"command": f"sleep 2; echo step {n}"})} if busy else {"type": "text_delta", "text": "ALLDONE"}
        msg = {"id": f"msg_{time.time_ns()}", "type": "message", "role": "assistant", "model": b.get("model"), "content": [], "stop_reason": None,
               "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}
        self.stream([{"type": "message_start", "message": msg}, {"type": "content_block_start", "index": 0, "content_block": block},
                     {"type": "content_block_delta", "index": 0, "delta": delta}, {"type": "content_block_stop", "index": 0},
                     {"type": "message_delta", "delta": {"stop_reason": "tool_use" if busy else "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 5}},
                     {"type": "message_stop"}])


def state(sock):
    s = socket.socket(socket.AF_UNIX); s.settimeout(3); s.connect(sock); s.sendall(b'{"op":"get_state"}\n'); buf = b""
    try:
        while True:
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                o = json.loads(line)
                if o.get("ev") == "state": return o["state"]
            buf += s.recv(1 << 20)
    finally: s.close()


def agents(pid):
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True).stdout
    return [int(l.split()[0]) for l in out.splitlines() if l.split()[1] == str(pid) and "claude" in l and "stream-json" in l]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", required=True); ap.add_argument("--arena", required=True); ap.add_argument("--diri", default="build/diri-odin")
    ap.add_argument("--cases", default="kill,cut,hang,restart,follow"); ap.add_argument("--wait", type=float, default=150)
    a = ap.parse_args()
    a.diri = os.path.abspath(a.diri); a.arena = os.path.realpath(a.arena); root = os.path.realpath(a.work); ok = True
    for case in a.cases.split(","):
        a.work = f"{root}/{case}"; shutil.rmtree(a.work, ignore_errors=True); os.makedirs(f"{a.work}/home/.claude"); os.makedirs(f"{a.work}/bin")
        os.symlink(os.path.realpath(shutil.which("claude")), f"{a.work}/bin/claude")
        srv = ThreadingHTTPServer(("127.0.0.1", 0), H); srv.daemon_threads = True
        srv.cut_until, srv.cut_kind, srv.log, srv.seen, srv.t0, srv.read_files, srv.cwd = 0, case, [], "", time.time(), False, a.arena
        srv.handle_error = lambda *x: None
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        env = {"HOME": f"{a.work}/home", "PATH": f"{a.work}/bin:/usr/bin:/bin", "USER": "bench", "ANTHROPIC_API_KEY": "sk-bench-dummy",
               "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{srv.server_port}", "ENABLE_TOOL_SEARCH": "true",
               "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_AUTOUPDATER": "1"}
        d = tokens.Daemon(a, env); tid = "t-1796700000-c1"; done_at, fault_at, note = None, None, ""
        follow = [f"follow-up {i}: also note the number {i}{i}{i}" for i in (1, 2, 3)] if case == "follow" else []
        try:
            d.send("Work through the ten steps.", tokens.MODEL, tid); t0 = time.time()
            while time.time() - t0 < a.wait:
                time.sleep(0.3); n = srv.log[-1][1] if srv.log else 0
                if n >= 3 and not fault_at:
                    fault_at = time.time()
                    if case == "kill":
                        for p in agents(d.p.pid): os.kill(p, signal.SIGKILL)
                    elif case in ("cut", "hang"): srv.cut_until = time.time() + 30
                if follow and n >= 3: d.send(follow.pop(0), tokens.MODEL, tid)
                th = next(t for t in state(d.sock)["threads"] if t["id"] == tid)
                if n >= STEPS and not th["running"] and "ALLDONE" in th["messages"][-1]["text"]: done_at = time.time(); break
                if th.get("last_error"): note = th["last_error"][:160]
            took = f"{done_at - t0:.0f} s" if done_at else f"no, {srv.log[-1] if srv.log else 'no request'}"
            lost = [m for m in (1, 2, 3) if f"follow-up {m}:" not in srv.seen] if case == "follow" else []
            good = bool(done_at) and not lost; ok &= good
            print(f"{case}: {'pass' if good else 'FAIL'}, finished {took}" + (f", undelivered {lost}" if case == "follow" else "") + (f", said: {note}" if note else ""), flush=True)
        finally:
            for p in agents(d.p.pid): os.kill(p, signal.SIGKILL)
            d.stop(); srv.shutdown()
    sys.exit(0 if ok else 1)


main()
