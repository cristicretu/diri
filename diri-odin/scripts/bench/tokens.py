#!/usr/bin/env python3
"""ADEMark B1/B2/B3 (tokens) without a model: what one new session sends, counted on a local fake API.

Every request is stored and split the way ADEMark's b2-request-anatomy.ts splits it (system, built-in
tools, MCP tools, injected text, params; chars / 4 rounded up, its own fallback count), plus the rest
of the messages, which ADEMark counts in B1/B3 through the provider's usage. Cached and uncached
input are worked out from the request's own cache_control marks, shared by all sessions of one run.

Own HOME, own daemon, own socket. The API key is a dummy and the base URL is this machine.

usage: tokens.py --work DIR [--diri build/diri-odin] [--arms bare,print,odin,codex,odin-codex] [--test b1|b3] [--reps 3]
       arms: bare      interactive `claude` in a PTY (ADEMark's control)
             print     `claude -p`, stream-json, nothing added
             sdk       the same plus permission prompts, as apps built on the Agent SDK run it (Paseo, bb, MonoCode)
             odin      a chat sent through a private Odin daemon
             codex     `codex exec`, nothing added
             odin-codex  a Codex chat through the daemon
"""
import argparse, hashlib, json, math, os, pty, re, select, shutil, signal, socket, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HELLO = "hi"
REAL = ("Read src/paginate.ts and src/dates.ts. Explain what each function does and list every bug you "
        "find with the line number. Do not change any file.")
MODEL = "claude-opus-5-5"
REQS, LOCK = [], threading.Lock()


def est(s):  # JS string length / 4, as ADEMark's estimateTokens
    return math.ceil(len(s.encode("utf-16-le")) // 2 / 4) if s else 0


def js(v):
    return json.dumps(v, ensure_ascii=False, separators=(",", ":"))


def texts(c):
    if isinstance(c, str): return [c]
    return [b["text"] for b in c or [] if isinstance(b, dict) and b.get("type", "text") in ("text", "input_text", "output_text") and b.get("text")]


def anatomy(b, prompt):
    tools = b.get("tools") or []
    is_mcp = lambda t: str(t.get("name", "")).startswith("mcp__") or t.get("type") == "namespace"
    mcp, own = [t for t in tools if is_mcp(t)], [t for t in tools if not is_mcp(t)]
    sysv = b.get("system")
    system = sysv if isinstance(sysv, str) else "\n\n".join(texts(sysv)) if sysv else b.get("instructions") or ""
    msgs = b.get("messages") or (b.get("input") if isinstance(b.get("input"), list) else [])
    first = next((texts(m.get("content")) for m in msgs if m.get("role") == "user"), [])
    inj = []
    for t in first:
        s = t.strip()
        if not s or s == prompt: continue
        if s.endswith(prompt):
            s = s[:-len(prompt)].strip()
            if s: inj.append(s)
        else: inj.append(t)
    params = {k: v for k, v in b.items() if k not in ("messages", "input", "system", "instructions", "tools")}
    alltext = "".join(js(m.get("content") if "content" in m else m) for m in msgs)
    r = {"system": est(system), "tools": est(js(own)) if own else 0, "mcp-tools": est(js(mcp)) if mcp else 0,
         "injected": est("\n\n".join(inj)), "params": est(js(params))}
    r["other-messages"] = max(0, est(alltext) - r["injected"])
    r["input"] = r["system"] + r["tools"] + r["mcp-tools"] + est(alltext)
    r["tool_names"], r["mcp_names"] = [t.get("name") for t in own], [t.get("name") for t in mcp]
    return r


class Cache:
    """Anthropic prompt caching: prefixes written at cache_control marks, read by later requests."""
    def __init__(self): self.seen = set()

    def use(self, b):
        strip = lambda v: ({k: strip(x) for k, x in v.items() if k != "cache_control"} if isinstance(v, dict)
                           else [strip(x) for x in v] if isinstance(v, list) else v)
        blocks = list(b.get("tools") or [])
        s = b.get("system")
        blocks += s if isinstance(s, list) else [{"text": s}] if s else []
        for m in b.get("messages") or []:
            c = m.get("content")
            blocks += [dict(x, _r=m["role"]) for x in c] if isinstance(c, list) else [{"type": "text", "text": c, "_r": m["role"]}]  # the API reads a string as one text block
        if "input" in b:  # OpenAI caches any prefix on its own: count every block as marked
            blocks = [dict(x, cache_control=1) for x in [*blocks, *b["input"]]]
        h, size, read, last, marks = hashlib.sha256(str(b.get("model")).encode()), 0, 0, 0, []
        for x in blocks:
            t = js(strip(x)); h.update(t.encode()); size += est(t); d = h.hexdigest()
            if d in self.seen: read = size
            if "cache_control" in x: last = size; marks.append(d)
        self.seen.update(marks)
        return {"cache_read": min(read, last), "cache_write": max(0, last - read), "uncached": size - last}


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass

    def _json(self, o, code=200):
        d = json.dumps(o).encode()
        self.send_response(code); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(d))); self.end_headers(); self.wfile.write(d)

    def do_GET(self): self._json({"data": [], "models": [], "has_more": False})
    def do_HEAD(self): self.send_response(200); self.send_header("content-length", "0"); self.end_headers()

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        path = self.path.split("?")[0]
        try: b = json.loads(body)
        except Exception: b = {}
        if path.endswith("count_tokens"): return self._json({"input_tokens": est(js(b))})
        if not (path.endswith("/messages") or path.endswith("/responses")): return self._json({})
        with LOCK: REQS.append({"t": time.time(), "path": path, "body": b})
        (self.reply_codex if path.endswith("/responses") else self.reply_claude)(b)

    def stream(self, evs):
        self.send_response(200); self.send_header("content-type", "text/event-stream")
        self.send_header("connection", "close"); self.end_headers()
        for e in evs: self.wfile.write(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n".encode())
        self.wfile.flush(); self.close_connection = True

    # B3 reads the two files one after the other, then answers: 3 requests, as ADEMark measured.
    def next_read(self, blob):
        if not self.server.read_files or REAL[:40] not in blob: return None
        for f in ("src/paginate.ts", "src/dates.ts"):
            if f'"{os.path.join(self.server.cwd, f)}"' not in blob: return os.path.join(self.server.cwd, f)

    def reply_claude(self, b):
        msgs = b.get("messages") or []
        names = [t.get("name") for t in b.get("tools") or []]
        f = self.next_read(js(msgs)) if "Read" in names else None
        content = {"type": "tool_use", "id": f"toolu_{time.time_ns()}", "name": "Read", "input": {}} if f else {"type": "text", "text": ""}
        delta = {"type": "input_json_delta", "partial_json": json.dumps({"file_path": f})} if f else {"type": "text_delta", "text": "Hello.\nledger-ok"}
        msg = {"id": f"msg_{time.time_ns()}", "type": "message", "role": "assistant", "model": b.get("model"), "content": [],
               "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}
        stop = "tool_use" if f else "end_turn"
        if not b.get("stream"):
            c = dict(content, **({"input": {"file_path": f}} if f else {"text": "Hello"}))
            return self._json(dict(msg, content=[c], stop_reason=stop))
        self.stream([{"type": "message_start", "message": msg}, {"type": "content_block_start", "index": 0, "content_block": content},
                     {"type": "content_block_delta", "index": 0, "delta": delta}, {"type": "content_block_stop", "index": 0},
                     {"type": "message_delta", "delta": {"stop_reason": stop, "stop_sequence": None}, "usage": {"output_tokens": 5}},
                     {"type": "message_stop"}])

    def reply_codex(self, b):
        rid = f"resp_{time.time_ns()}"
        item = {"type": "message", "id": "m1", "role": "assistant", "status": "completed", "content": [{"type": "output_text", "text": "Hello.", "annotations": []}]}
        use = {"input_tokens": 1, "input_tokens_details": {"cached_tokens": 0}, "output_tokens": 1, "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 2}
        self.stream([{"type": "response.created", "response": {"id": rid, "status": "in_progress", "output": []}},
                     {"type": "response.output_item.added", "output_index": 0, "item": dict(item, content=[], status="in_progress")},
                     {"type": "response.output_text.delta", "item_id": "m1", "output_index": 0, "content_index": 0, "delta": "Hello."},
                     {"type": "response.output_item.done", "output_index": 0, "item": item},
                     {"type": "response.completed", "response": {"id": rid, "status": "completed", "output": [item], "usage": use}}])


def quiet(sec, cap=60):
    """Until no request for `sec` seconds (side calls come late)."""
    t0 = time.time()
    while time.time() - t0 < cap:
        last = REQS[-1]["t"] if REQS else t0
        if time.time() - max(last, t0) > sec: return
        time.sleep(0.1)


def run_bare(a, env, prompt):
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(a.arena)
        os.execvpe(a.claude, ["claude", "--model", MODEL, "--effort", "high", "--dangerously-skip-permissions"], dict(env, TERM="xterm-256color"))
    import fcntl, struct, termios
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 140, 0, 0))
    out = b""
    def drain(s):
        nonlocal out
        end = time.time() + s
        while time.time() < end:
            if select.select([fd], [], [], 0.05)[0]:
                try: out += os.read(fd, 65536)
                except OSError: return
    drain(5); os.write(fd, prompt.encode()); drain(0.6); os.write(fd, b"\r"); drain(a.settle)
    open(f"{a.work}/bare-screen.txt", "wb").write(out)
    os.kill(pid, signal.SIGTERM); drain(.5); os.close(fd)  # a closed master first: macOS holds an exiting PTY leader until it drains
    try: os.kill(pid, signal.SIGKILL)
    except ProcessLookupError: pass
    os.waitpid(pid, 0)


def run_print(a, env, prompt, extra=()):
    line = js({"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": prompt}]}}) + "\n"
    subprocess.run([a.claude, "-p", "--output-format", "stream-json", "--input-format", "stream-json", "--verbose", "--model", MODEL,
                    "--effort", "high", "--permission-mode", "bypassPermissions", *extra], input=line.encode(), cwd=a.arena, env=env, capture_output=True, timeout=90)


def run_codex(a, env, prompt):
    r = subprocess.run([a.codex, "exec", "--skip-git-repo-check", "--json", "--", prompt], cwd=a.arena, env=env, capture_output=True, timeout=90, stdin=subprocess.DEVNULL)
    open(f"{a.work}/codex.out", "wb").write(r.stdout + r.stderr)


class StreamH(H):
    """Answers every chat with about 80 tokens a second of prose and code, for server.secs seconds."""
    def reply_claude(self, b):
        S = self.server
        msg = {"id": f"msg_{time.time_ns()}", "type": "message", "role": "assistant", "model": b.get("model"), "content": [], "stop_reason": None,
               "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}
        self.send_response(200); self.send_header("content-type", "text/event-stream"); self.send_header("connection", "close"); self.end_headers()
        def ev(e): self.wfile.write(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n".encode()); self.wfile.flush()
        ev({"type": "message_start", "message": msg}); ev({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
        if b.get("tools"): time.sleep(getattr(S, "think", 0))
        end = time.time() + (S.secs if b.get("tools") else 0); n = 0
        while time.time() < end:
            t = "the parser reads a token and " if n % 12 else "\n\n```ts\nconst x = read(line);\n```\n\n"
            ev({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": t}}); n += 1; time.sleep(0.08)
        ev({"type": "content_block_stop", "index": 0}); ev({"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 5}})
        ev({"type": "message_stop"}); self.close_connection = True


class Daemon:
    def __init__(self, a, env):
        self.a, self.sock = a, f"{a.work}/d.sock"
        here = os.path.dirname(os.path.abspath(__file__))
        subprocess.run([sys.executable, f"{here}/make_states.py", f"{a.work}/states", a.arena], check=True, capture_output=True)
        shutil.copy(f"{a.work}/states/seeded.json", f"{a.work}/state.json")
        self.p = subprocess.Popen([a.diri, "--daemon", "--sock", self.sock, "--state", f"{a.work}/state.json"], env=env,
                                  stdout=open(f"{a.work}/daemon.out", "w"), stderr=subprocess.STDOUT)
        for _ in range(100):
            if os.path.exists(self.sock): break
            time.sleep(0.05)

    def send(self, prompt, model, tid=""):
        s = socket.socket(socket.AF_UNIX); s.connect(self.sock)
        s.sendall((js({"op": "send", "thread_id": tid, "group_idx": 0, "model_id": model, "effort": "high", "mode": "auto",
                       "perm_mode": "full", "prompt": prompt, "cwd": self.a.arena}) + "\n").encode())
        time.sleep(1); s.close()

    def stop(self):
        self.p.send_signal(signal.SIGTERM)
        try: self.p.wait(5)
        except subprocess.TimeoutExpired: self.p.kill()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", required=True); ap.add_argument("--arena", required=True, help="a git checkout the agent works in")
    ap.add_argument("--diri", default="build/diri-odin"); ap.add_argument("--arms", default="bare,print,odin")
    ap.add_argument("--test", default="b1", choices=["b1", "b3"]); ap.add_argument("--reps", type=int, default=3)
    ap.add_argument("--settle", type=float, default=8); ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--turns", type=int, default=1, help="odin: follow-ups in the same chat; each is reported on its own line")
    a = ap.parse_args()
    a.diri = os.path.abspath(a.diri); a.arena = os.path.realpath(a.arena); root = os.path.realpath(a.work)
    a.claude = os.path.realpath(shutil.which("claude")); a.codex = os.path.realpath(shutil.which("codex") or "codex")
    srv = ThreadingHTTPServer(("127.0.0.1", a.port), H); srv.read_files = a.test == "b3"; srv.cwd = a.arena
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    prompt = HELLO if a.test == "b1" else REAL
    report = {}
    for arm in a.arms.split(","):
        a.work = f"{root}/{a.test}-{arm}"; shutil.rmtree(a.work, ignore_errors=True)
        os.makedirs(f"{a.work}/home/.claude"); os.makedirs(f"{a.work}/bin"); os.makedirs(f"{a.work}/home/.codex")
        os.symlink(a.claude, f"{a.work}/bin/claude")
        if os.path.exists(a.codex): os.symlink(a.codex, f"{a.work}/bin/codex")
        url = f"http://127.0.0.1:{srv.server_port}"
        json.dump({"hasCompletedOnboarding": True, "theme": "dark", "bypassPermissionsModeAccepted": True,
                   "customApiKeyResponses": {"approved": ["sk-bench-dummy"], "rejected": []},
                   "projects": {a.arena: {"hasTrustDialogAccepted": True, "hasCompletedProjectOnboarding": True}}},
                  open(f"{a.work}/home/.claude.json", "w"))
        json.dump({"skipDangerousModePermissionPrompt": True}, open(f"{a.work}/home/.claude/settings.json", "w"))
        open(f"{a.work}/home/.codex/config.toml", "w").write(
            f'model = "gpt-5.5"\nmodel_provider = "fake"\n[model_providers.fake]\nname = "fake"\nbase_url = "{url}/v1"\nenv_key = "OPENAI_API_KEY"\nwire_api = "responses"\n'
            f'[projects."{a.arena}"]\ntrust_level = "trusted"\n')
        env = {"HOME": f"{a.work}/home", "PATH": f"{a.work}/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "USER": "bench", "TMPDIR": "/tmp",
               "ANTHROPIC_API_KEY": "sk-bench-dummy", "ANTHROPIC_BASE_URL": url, "OPENAI_API_KEY": "sk-bench-dummy",
               # A custom base URL turns tool search off; signed-in use has it on.
               "ENABLE_TOOL_SEARCH": "true", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_AUTOUPDATER": "1"}
        d = Daemon(a, env) if arm.startswith("odin") else None
        cache, reps = Cache(), []
        try:
            for rep, turn in ((r, t) for r in range(a.reps) for t in range(a.turns if d else 1)):
                REQS.clear()
                if d:
                    d.send(prompt if turn == 0 else f"{prompt} again {turn}", "codex" if arm == "odin-codex" else MODEL, f"t-1796700000-c{rep}"); quiet(4)
                elif arm == "bare": run_bare(a, env, prompt)
                elif arm == "codex": run_codex(a, env, prompt)
                else: run_print(a, env, prompt, ("--permission-prompt-tool", "stdio") if arm == "sdk" else ())
                quiet(1.5)
                main_t, side, n_main, first = {"cache_read": 0, "cache_write": 0, "uncached": 0}, 0, 0, None
                for i, r in enumerate(list(REQS)):
                    b = r["body"]
                    json.dump(b, open(f"{a.work}/r{rep}-t{turn}-{i}.json", "w"), indent=1)
                    an = anatomy(b, prompt)
                    blob = js(b.get("messages") or b.get("input") or "")
                    is_main = len(b.get("tools") or []) > 0 and prompt in blob and "<message>" not in blob and "haiku" not in str(b.get("model"))
                    use = cache.use(b)
                    if is_main:
                        n_main += 1; first = first or an
                        for k in main_t: main_t[k] += use[k]
                    else: side += an["input"]
                reps.append(dict({"turn": turn + 1} if a.turns > 1 else {}, **main_t, requests=n_main, side=side, total=sum(main_t.values()) + side, first=first))
        finally:
            if d: d.stop()
        report[arm] = reps
        f = reps[0]["first"] or {}
        print(f"\n{a.test} {arm}")
        print("  first request:", {k: f.get(k) for k in ("system", "tools", "mcp-tools", "injected", "params", "other-messages", "input")})
        for r in reps: print("  ", {k: v for k, v in r.items() if k != "first"})
    json.dump(report, open(f"{root}/{a.test}.json", "w"), indent=1)


if __name__ == "__main__":
    main()
