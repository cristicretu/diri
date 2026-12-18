#!/usr/bin/env python3
"""ADEMark's replay server (zqkra/ademark bench/replay/server.ts) ported to stdlib Python, so Track A
runs on Windows without Bun. It answers like the Anthropic Messages API from ADEMark's session files:
no model, no tokens, no network.

usage: replay_server.py --port <n> --sessions <zqkra/ademark>/bench/replay/sessions --log <requests.jsonl>

What matches ADEMark (TESTS.md 1.4, bench/replay/README.md):
- a request selects the session whose `match` equals one of its user texts (every user message,
  joined, then each text block); `replay:stream-N @<s>s` lengthens stream-N by whole paragraphs;
- the turn is the number of assistant messages already in the request; past the end, the last
  turn's text with `end_turn`;
- tool_use inputs recorded under the session `root` are rewritten to the current worktree, read
  from the request (`Primary working directory: ...` and friends);
- `fixed` pacing: the first chunk at once, then one 16-character chunk every 50 ms across blocks;
  `none` pacing writes everything at once (long-2000);
- an unmatched request gets one text block `ok` and counts as `unknown`;
- count_tokens answers ceil(bytes / 4);
- the log has one JSON line per request with `t_ns` from QueryPerformanceCounter
  (time.perf_counter_ns), the clock AdemarkWin reads, and the normalized body SHA-256.

Only the Anthropic side is ported: Diri's Track A agent is Claude Code.
"""
import argparse, hashlib, json, math, os, re, secrets, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CHUNK_CHARS = 16
CHUNK_MS = 50
PACED_CHARS_PER_S = CHUNK_CHARS * 1000 / CHUNK_MS
LONGER_STREAM = re.compile(r"^(replay:stream-[1-5]) @(\d+)s$")
LONGEST_STREAM_S = 600
WORKTREE_PATTERNS = [
    re.compile(r"Primary working directory: (\S+)"),
    re.compile(r"Working directory: (\S+)"),
    re.compile(r"CWD: (\S+)"),
    re.compile(r"<cwd>([^<]+)</cwd>"),
]
DROP_KEYS = {"metadata", "request_id", "user_id", "session_id"}
# ADEMark's path pattern plus Windows drive paths, so a body hashes the same from any folder.
PATH_RE = re.compile(r"/(?:Users|private/var|tmp)/[^\"\s]*|[A-Za-z]:[\\/][^\"\s]*")
UUID_RE = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
TIME_RE = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?")


# ---- sessions --------------------------------------------------------------------------------

def load_sessions(folder):
    sessions = []
    for name in sorted(os.listdir(folder)):
        if not name.endswith(".jsonl"):
            continue
        with open(os.path.join(folder, name), encoding="utf-8") as f:
            lines = [json.loads(line) for line in f if line.strip()]
        header, rows = lines[0], lines[1:]
        if header.get("type") != "session" or not isinstance(header.get("match"), str):
            raise ValueError(f"bad session header in {name}")
        turns = []
        for row in rows:
            turns.append({
                "index": row.get("index", len(turns)),
                "blocks": row["blocks"],
                "stop_reason": row.get("stop_reason", "end_turn"),
                "usage": row.get("usage", {}),
            })
        turns.sort(key=lambda t: t["index"])
        sessions.append({
            "name": header.get("name", name[:-6]),
            "match": header["match"].strip(),
            "root": header.get("root", ""),
            "pacing": header.get("pacing", "fixed"),
            "turns": turns,
        })
    return sessions


def content_blocks(content):
    if isinstance(content, str):
        return [content]
    out = []
    if isinstance(content, list):
        for part in content:
            if isinstance(part, str):
                out.append(part)
            elif isinstance(part, dict) and isinstance(part.get("text"), str):
                out.append(part["text"])
    return out


def user_text_candidates(body):
    out = []
    def push(text):
        text = text.strip()
        if text and text not in out:
            out.append(text)
    for message in (body or {}).get("messages", []) or []:
        if isinstance(message, dict) and message.get("role") == "user":
            blocks = content_blocks(message.get("content"))
            push("".join(blocks))
            for block in blocks:
                push(block)
    return out


def paragraphs(text):
    out, current, in_fence = [], [], False
    for line in text.split("\n"):
        if line.startswith("```"):
            in_fence = not in_fence
        if not line.strip() and not in_fence:
            if current:
                out.append("\n".join(current))
            current = []
            continue
        current.append(line)
    if current:
        out.append("\n".join(current))
    return out


def find_longer_stream(sessions, text):
    m = LONGER_STREAM.match(text.strip())
    if not m:
        return None
    seconds = int(m.group(2))
    if seconds < 1 or seconds > LONGEST_STREAM_S:
        return None
    session = next((s for s in sessions if s["match"] == m.group(1)), None)
    if not session or session["pacing"] != "fixed" or not session["turns"]:
        return None
    last = session["turns"][-1]
    idx = max((i for i, b in enumerate(last["blocks"]) if b.get("type") == "text"), default=-1)
    if idx < 0:
        return None
    block = last["blocks"][idx]
    target = math.ceil(seconds * PACED_CHARS_PER_S)
    if len(block["text"]) >= target:
        return session
    parts, longer, at = paragraphs(block["text"]), block["text"], 0
    while len(longer) < target:
        longer += "\n\n" + parts[at]
        at = (at + 1) % len(parts)
    blocks = [dict(b, text=longer) if i == idx else b for i, b in enumerate(last["blocks"])]
    usage = dict(last["usage"], output_tokens=math.ceil(len(longer) / 4))
    return dict(session, turns=session["turns"][:-1] + [dict(last, blocks=blocks, usage=usage)])


def match_session(sessions, body):
    for candidate in user_text_candidates(body):
        for session in sessions:
            if session["match"] == candidate:
                return session
        longer = find_longer_stream(sessions, candidate)
        if longer:
            return longer
    return None


def assistant_count(body):
    return sum(1 for m in (body or {}).get("messages", []) or [] if isinstance(m, dict) and m.get("role") == "assistant")


def select_turn(session, index):
    turns = session["turns"]
    if not turns:
        return None
    if 0 <= index < len(turns):
        return turns[index]
    last = turns[-1]
    return {"index": index, "blocks": [b for b in last["blocks"] if b.get("type") == "text"],
            "stop_reason": "end_turn", "usage": last["usage"]}


def walk_strings(value, visit):
    if isinstance(value, str):
        return visit(value)
    if isinstance(value, list):
        return any(walk_strings(v, visit) for v in value)
    if isinstance(value, dict):
        return any(walk_strings(v, visit) for v in value.values())
    return False


def find_cwd_key(value):
    if isinstance(value, list):
        for v in value:
            found = find_cwd_key(v)
            if found:
                return found
    elif isinstance(value, dict):
        if isinstance(value.get("cwd"), str) and value["cwd"].strip():
            return value["cwd"].strip()
        for v in value.values():
            found = find_cwd_key(v)
            if found:
                return found
    return None


def current_worktree(body, env):
    found = []
    def visit(text):
        for pattern in WORKTREE_PATTERNS:
            m = pattern.search(text)
            if m:
                found.append(m.group(1).strip())
                return True
        return False
    walk_strings(body, visit)
    if found:
        return found[0]
    return find_cwd_key(body) or (env.strip() if env and env.strip() else None)


def rewrite_value(value, root, current):
    if isinstance(value, str):
        return value.replace(root, current)
    if isinstance(value, list):
        return [rewrite_value(v, root, current) for v in value]
    if isinstance(value, dict):
        return {k: rewrite_value(v, root, current) for k, v in value.items()}
    return value


# ---- request log -----------------------------------------------------------------------------

def sanitize(text):
    return TIME_RE.sub("<TIME>", UUID_RE.sub("<UUID>", PATH_RE.sub("<PATH>", text)))


def scrub(value):
    if isinstance(value, str):
        return sanitize(value)
    if isinstance(value, list):
        return [scrub(v) for v in value]
    if isinstance(value, dict):
        return {k: scrub(v) for k, v in value.items() if k not in DROP_KEYS}
    return value


def body_sha256(raw):
    try:
        normalized = json.dumps(scrub(json.loads(raw)), sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    except ValueError:
        normalized = sanitize(raw)
    return hashlib.sha256(normalized.encode("utf-8")).hexdigest()


# ---- Anthropic SSE ---------------------------------------------------------------------------

def chunks(text):
    return [text[i:i + CHUNK_CHARS] for i in range(0, len(text), CHUNK_CHARS)]


def sse(event, data):
    return f"event: {event}\ndata: {json.dumps(data, ensure_ascii=False)}\n\n".encode("utf-8")


def plan_stream(turn, model, input_tokens):
    """A list of ("event", bytes) and ("delta", [bytes...]) steps, as anthropic.ts plans them."""
    usage = {"input_tokens": input_tokens, "output_tokens": 0}
    for key in ("cache_creation_input_tokens", "cache_read_input_tokens"):
        if isinstance(turn["usage"].get(key), int):
            usage[key] = turn["usage"][key]
    steps = [("event", sse("message_start", {"type": "message_start", "message": {
        "id": "msg_" + secrets.token_hex(12), "type": "message", "role": "assistant", "model": model,
        "content": [], "stop_reason": None, "stop_sequence": None, "usage": usage}}))]
    out_chars = 0
    for index, block in enumerate(turn["blocks"]):
        kind = block.get("type")
        if kind == "text":
            start, text, delta = {"type": "text", "text": ""}, block["text"], lambda c: {"type": "text_delta", "text": c}
        elif kind == "tool_use":
            start = {"type": "tool_use", "id": block["id"], "name": block["name"], "input": {}}
            text = json.dumps(block["input"], ensure_ascii=False, separators=(",", ":"))
            delta = lambda c: {"type": "input_json_delta", "partial_json": c}
        else:
            start, text, delta = {"type": "thinking", "thinking": ""}, block.get("thinking", ""), lambda c: {"type": "thinking_delta", "thinking": c}
        out_chars += len(text)
        steps.append(("event", sse("content_block_start", {"type": "content_block_start", "index": index, "content_block": start})))
        parts = chunks(text)
        if parts:
            steps.append(("delta", [sse("content_block_delta", {"type": "content_block_delta", "index": index, "delta": delta(c)}) for c in parts]))
        steps.append(("event", sse("content_block_stop", {"type": "content_block_stop", "index": index})))
    output_tokens = turn["usage"].get("output_tokens", math.ceil(out_chars / 4))
    steps.append(("event", sse("message_delta", {"type": "message_delta",
        "delta": {"stop_reason": turn["stop_reason"], "stop_sequence": None}, "usage": {"output_tokens": output_tokens}})))
    steps.append(("event", sse("message_stop", {"type": "message_stop"})))
    return steps


def message_json(turn, model, input_tokens):
    content = []
    for block in turn["blocks"]:
        if block.get("type") == "text":
            content.append({"type": "text", "text": block["text"]})
        elif block.get("type") == "tool_use":
            content.append({"type": "tool_use", "id": block["id"], "name": block["name"], "input": block["input"]})
        else:
            content.append({"type": "thinking", "thinking": block.get("thinking", ""), "signature": ""})
    return {"id": "msg_" + secrets.token_hex(12), "type": "message", "role": "assistant", "model": model,
            "content": content, "stop_reason": turn["stop_reason"], "stop_sequence": None,
            "usage": {"input_tokens": input_tokens, "output_tokens": turn["usage"].get("output_tokens", 1)}}


# ---- server ----------------------------------------------------------------------------------

OK_TURN = {"index": 0, "blocks": [{"type": "text", "text": "ok"}], "stop_reason": "end_turn", "usage": {}}


class Replay:
    def __init__(self, sessions, log_path, env_worktree):
        self.sessions, self.log_path, self.env_worktree = sessions, log_path, env_worktree
        self.lock = threading.Lock()
        self.reset()

    def reset(self):
        self.stats = {"requests": 0, "by_session": {}, "unknown": 0, "rewrite_misses": 0}

    def log(self, entry):
        if not self.log_path:
            return
        with self.lock, open(self.log_path, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry) + "\n")

    def turn_for(self, session, body):
        if not session:
            return OK_TURN
        turn = select_turn(session, assistant_count(body))
        if not turn:
            return OK_TURN
        root = session["root"]
        needs = root and any(b.get("type") == "tool_use" and root in json.dumps(b["input"]) for b in turn["blocks"])
        if not needs:
            return turn
        current = current_worktree(body, self.env_worktree)
        if not current:
            with self.lock:
                self.stats["rewrite_misses"] += 1
            return turn
        current = current.replace("\\", "/")
        blocks = [dict(b, input=rewrite_value(b["input"], root, current)) if b.get("type") == "tool_use" else b for b in turn["blocks"]]
        return dict(turn, blocks=blocks)


def make_handler(replay):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def reply_json(self, value, status=200):
            out = json.dumps(value).encode("utf-8")
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)

        def do_GET(self):
            path = self.path.split("?")[0]
            if path == "/_ademark/health":
                return self.reply_json({"ok": True})
            if path == "/_ademark/stats":
                return self.reply_json(replay.stats)
            self.reply_json({"error": "not_found"}, 404)

        def do_POST(self):
            t_ns = time.perf_counter_ns()
            path = self.path.split("?")[0]
            raw = self.rfile.read(int(self.headers.get("content-length", 0) or 0))
            if path == "/_ademark/reset":
                replay.reset()
                return self.reply_json(replay.stats)
            text = raw.decode("utf-8", "replace")
            try:
                body = json.loads(text)
                body = body if isinstance(body, dict) else None
            except ValueError:
                body = None
            session = match_session(replay.sessions, body)
            entry = {"t_ns": t_ns, "api": "anthropic", "path": path, "bytes": len(raw),
                     "body_sha256": body_sha256(text), "session": session["name"] if session else None,
                     "user_agent": self.headers.get("user-agent")}
            if path == "/v1/messages/count_tokens":
                with replay.lock:
                    replay.stats["requests"] += 1
                replay.log(entry)
                return self.reply_json({"input_tokens": math.ceil(len(raw) / 4)})
            if path != "/v1/messages":
                return self.reply_json({"error": "not_found"}, 404)
            with replay.lock:
                replay.stats["requests"] += 1
                if session:
                    replay.stats["by_session"][session["name"]] = replay.stats["by_session"].get(session["name"], 0) + 1
                else:
                    replay.stats["unknown"] += 1
            replay.log(entry)
            turn = replay.turn_for(session, body)
            model = body.get("model", "unknown") if body else "unknown"
            input_tokens = turn["usage"].get("input_tokens", math.ceil(len(raw) / 4))
            if not (body and body.get("stream") is True):
                return self.reply_json(message_json(turn, model, input_tokens))
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("cache-control", "no-cache")
            self.send_header("connection", "close")
            self.end_headers()
            self.close_connection = True
            paced = (session["pacing"] if session else "fixed") == "fixed"
            last_delta = None
            try:
                for kind, payload in plan_stream(turn, model, input_tokens):
                    if kind == "event":
                        self.wfile.write(payload)
                        self.wfile.flush()
                        continue
                    for chunk in payload:
                        if paced and last_delta is not None:
                            wait = last_delta + CHUNK_MS / 1000 - time.perf_counter()
                            if wait > 0:
                                time.sleep(wait)
                        self.wfile.write(chunk)
                        if paced:
                            self.wfile.flush()
                            last_delta = time.perf_counter()
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
                pass
    return Handler


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--sessions", required=True)
    ap.add_argument("--log")
    args = ap.parse_args()
    replay = Replay(load_sessions(args.sessions), args.log, os.environ.get("ADEMARK_WORKTREE"))
    if args.log:
        os.makedirs(os.path.dirname(os.path.abspath(args.log)), exist_ok=True)
    server = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(replay))
    server.daemon_threads = True
    print(f"ademark-replay listening on http://127.0.0.1:{server.server_address[1]}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    sys.exit(main())
