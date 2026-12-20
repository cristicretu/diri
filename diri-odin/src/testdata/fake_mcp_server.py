#!/usr/bin/env python3
# A fake MCP server and OAuth provider for mcpx_tests.odin. Only the standard library; it listens on
# 127.0.0.1 only and prints "PORT <n>" once it does.
#
#   --mode stdio   newline-delimited JSON-RPC on stdin/stdout ($FAKE_ACCOUNT names it)
#   --mode http    Streamable HTTP at /mcp (sessions; --sse answers POSTs as event streams)
#   --mode sse     the older HTTP+SSE transport: GET /sse, then POST /messages?sid=…
#   --oauth        /mcp wants a bearer token from this server's own OAuth endpoints:
#                  protected-resource and authorization-server metadata, /register (RFC 7591),
#                  /authorize (approves at once, PKCE S256 required), /token (code and refresh).
#                  Each sign-in is a new person: user-1, user-2, …
#   --offline      with --oauth: a refresh token only comes with the offline_access scope, and a client
#                  may only ask for it if it registered with it (as Ory Hydra does)
#   --plain-register  /register refuses a request that names scopes
#
# Tools: echo {message}, whoami, ask (asks the client a question back), change_tools (adds one
# and says the list changed).
# /admin/stats, /admin/forget-sessions, /admin/expire-tokens let a test look and break things.
import hashlib
import base64
import json
import os
import queue
import secrets
import sys
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

args = sys.argv[1:]
MODE = args[args.index("--mode") + 1] if "--mode" in args else "http"
OAUTH = "--oauth" in args
SSE_REPLIES = "--sse" in args
OFFLINE = "--offline" in args
PLAIN_REGISTER = "--plain-register" in args
FIXED_CLIENT = args[args.index("--fixed-client") + 1] if "--fixed-client" in args else ""

lock = threading.Lock()
stats = {"initialize": 0, "registrations": 0, "tools_list": 0, "calls": 0, "refreshes": 0}
sessions = set()
clients = {}  # client_id -> redirect uris
client_scopes = {}  # client_id -> the scopes it registered with
asked = {}  # code -> scopes
if FIXED_CLIENT and "|" in FIXED_CLIENT:
    _cid, _redir = FIXED_CLIENT.split("|", 1)
    clients[_cid] = [_redir]
codes = {}  # code -> (challenge, redirect, client, user, resource)
tokens = {}  # access -> user
refresh = {}  # refresh -> user
users = [0]
extra_tools = []
answers = {}  # request id -> (Event, [message])
PORT = [0]

TOOLS = [
    {"name": "echo", "description": "Says the message back", "inputSchema": {"type": "object", "properties": {"message": {"type": "string"}}}},
    {"name": "whoami", "description": "Which account this is", "inputSchema": {"type": "object", "properties": {}}},
    {"name": "ask", "description": "Asks the client a question", "inputSchema": {"type": "object", "properties": {}}},
    {"name": "change_tools", "description": "Adds a tool", "inputSchema": {"type": "object", "properties": {}}},
]


def text(s, err=False):
    return {"content": [{"type": "text", "text": s}], "isError": err}


def handle(msg, who, out):
    """One request; `out(message)` sends something to the client before the answer (server requests,
    notifications). Returns the answer, or None for a notification."""
    method = msg.get("method")
    mid = msg.get("id")
    if mid is None:
        return None
    with lock:
        if method == "initialize":
            stats["initialize"] += 1
        if method == "tools/list":
            stats["tools_list"] += 1
        if method == "tools/call":
            stats["calls"] += 1
    if method == "initialize":
        res = {"protocolVersion": msg["params"].get("protocolVersion", "2025-06-18"), "capabilities": {"tools": {"listChanged": True}}, "serverInfo": {"name": "fake", "version": "1"}}
    elif method == "ping":
        res = {}
    elif method == "tools/list":
        res = {"tools": TOOLS + extra_tools}
    elif method == "tools/call":
        name = msg["params"]["name"]
        a = msg["params"].get("arguments") or {}
        if name == "echo":
            res = text("echo: " + str(a.get("message", "")))
        elif name == "whoami":
            res = text(who)
        elif name == "ask":
            rid = "q-" + secrets.token_hex(4)
            ev = threading.Event()
            box = []
            answers[rid] = (ev, box)
            out({"jsonrpc": "2.0", "id": rid, "method": "elicitation/create", "params": {"message": "Which one?", "requestedSchema": {"type": "object", "properties": {}}}})
            ev.wait(10)
            action = box[0].get("result", {}).get("action", "none") if box else "no answer"
            res = text("answer: " + action)
        elif name == "change_tools":
            if not extra_tools:
                extra_tools.append({"name": "added", "description": "Added later", "inputSchema": {"type": "object"}})
            out({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
            res = text("changed")
        else:
            return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "no such tool"}}
    else:
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "no such method"}}
    return {"jsonrpc": "2.0", "id": mid, "result": res}


def take_answer(msg):
    if "method" not in msg and msg.get("id") in answers:
        ev, box = answers.pop(msg["id"])
        box.append(msg)
        ev.set()
        return True
    return False


# ── stdio ────────────────────────────────────────────────────────────────────

if MODE == "stdio":
    wlock = threading.Lock()

    def send(m):
        with wlock:
            sys.stdout.write(json.dumps(m) + "\n")
            sys.stdout.flush()

    who = "stdio:" + os.environ.get("FAKE_ACCOUNT", "?")

    def work(m):
        r = handle(m, who, send)
        if r is not None:
            send(r)

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        m = json.loads(line)
        if take_answer(m):
            continue
        threading.Thread(target=work, args=(m,), daemon=True).start()
    sys.exit(0)


# ── HTTP ─────────────────────────────────────────────────────────────────────

def b64url(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


sse_streams = {}  # sid -> queue


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def origin(self):
        return "http://127.0.0.1:%d" % PORT[0]

    def send_json(self, code, obj, headers=None):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def empty(self, code, headers=None):
        self.send_response(code)
        self.send_header("Content-Length", "0")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def who(self):
        if not OAUTH:
            return "anyone"
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Bearer "):
            return None
        return tokens.get(auth[7:])

    def need_auth(self):
        meta = self.origin() + "/.well-known/oauth-protected-resource/mcp"
        self.empty(401, {"WWW-Authenticate": 'Bearer resource_metadata="%s", scope="read write"' % meta})

    # GET
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        if u.path.startswith("/.well-known/oauth-protected-resource"):
            return self.send_json(200, {"resource": self.origin() + "/mcp", "authorization_servers": [self.origin()], "scopes_supported": ["read", "write"]})
        if u.path == "/.well-known/oauth-authorization-server":
            o = self.origin()
            meta = {"issuer": o, "authorization_endpoint": o + "/authorize", "token_endpoint": o + "/token", "code_challenge_methods_supported": ["S256"]}
            if not FIXED_CLIENT:
                meta["registration_endpoint"] = o + "/register"
            if OFFLINE:
                meta["scopes_supported"] = ["read", "write", "offline_access"]
            return self.send_json(200, meta)
        if u.path == "/authorize":
            cid = q.get("client_id")
            redirect = q.get("redirect_uri", "")
            ok = (q.get("response_type") == "code" and q.get("code_challenge_method") == "S256" and cid in clients
                  and redirect in clients[cid] and q.get("resource") and q.get("state"))
            if not ok:
                return self.send_json(400, {"error": "invalid_request"})
            scopes = q.get("scope", "").split()
            if OFFLINE and "offline_access" in scopes and "offline_access" not in client_scopes.get(cid, []):
                return self.send_json(400, {"error": "invalid_scope"})
            with lock:
                users[0] += 1
                user = "user-%d" % users[0]
            code = secrets.token_urlsafe(16)
            codes[code] = (q["code_challenge"], redirect, cid, user, q["resource"])
            asked[code] = scopes
            loc = redirect + "?" + urllib.parse.urlencode({"code": code, "state": q["state"]})
            return self.empty(302, {"Location": loc})
        if u.path == "/admin/stats":
            with lock:
                return self.send_json(200, dict(stats, sessions=len(sessions)))
        if u.path == "/sse" and MODE == "sse":
            if OAUTH and self.who() is None:
                return self.need_auth()
            sid = secrets.token_hex(8)
            qq = queue.Queue()
            sse_streams[sid] = qq
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            self.wfile.write(("event: endpoint\ndata: /messages?sid=%s\n\n" % sid).encode())
            self.wfile.flush()
            try:
                while True:
                    try:
                        m = qq.get(timeout=15)
                    except queue.Empty:
                        self.wfile.write(b": ping\n\n")
                        self.wfile.flush()
                        continue
                    if m is None:
                        break
                    self.wfile.write(("event: message\ndata: %s\n\n" % json.dumps(m)).encode())
                    self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            self.close_connection = True
            return
        if u.path == "/mcp":
            return self.empty(405, {"Allow": "POST"})
        self.empty(404)

    def do_POST(self):
        u = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        raw = self.body()
        if u.path == "/register":
            req = json.loads(raw)
            if req.get("token_endpoint_auth_method") != "none" or not req.get("redirect_uris"):
                return self.send_json(400, {"error": "invalid_client_metadata"})
            if PLAIN_REGISTER and "scope" in req:
                return self.send_json(400, {"error": "invalid_client_metadata"})
            cid = "client-" + secrets.token_hex(4)
            client_scopes[cid] = req.get("scope", "").split()
            clients[cid] = list(req["redirect_uris"])
            with lock:
                stats["registrations"] += 1
            return self.send_json(201, {"client_id": cid, "redirect_uris": req["redirect_uris"]})
        if u.path == "/token":
            f = dict(urllib.parse.parse_qsl(raw.decode()))
            lasting = True
            if f.get("grant_type") == "authorization_code":
                lasting = not OFFLINE or "offline_access" in asked.pop(f.get("code", ""), [])
                c = codes.pop(f.get("code", ""), None)
                if not c:
                    return self.send_json(400, {"error": "invalid_grant"})
                challenge, redirect, cid, user, resource = c
                if b64url(hashlib.sha256(f.get("code_verifier", "").encode()).digest()) != challenge or f.get("redirect_uri") != redirect or f.get("client_id") != cid:
                    return self.send_json(400, {"error": "invalid_grant"})
            elif f.get("grant_type") == "refresh_token":
                user = refresh.pop(f.get("refresh_token", ""), None)
                if not user:
                    return self.send_json(400, {"error": "invalid_grant"})
                with lock:
                    stats["refreshes"] += 1
            else:
                return self.send_json(400, {"error": "unsupported_grant_type"})
            at, rt = "at-" + secrets.token_hex(8), "rt-" + secrets.token_hex(8)
            tokens[at] = user
            res = {"access_token": at, "token_type": "Bearer", "expires_in": 3600}
            if lasting:
                refresh[rt] = user
                res["refresh_token"] = rt
            return self.send_json(200, res)
        if u.path == "/admin/forget-sessions":
            sessions.clear()
            return self.empty(204)
        if u.path == "/admin/expire-tokens":
            tokens.clear()
            return self.empty(204)
        if u.path == "/messages" and MODE == "sse":
            qq = sse_streams.get(q.get("sid", ""))
            if qq is None:
                return self.empty(404)
            m = json.loads(raw)
            self.empty(202)
            if take_answer(m):
                return
            who = self.who() or "anyone"

            def work():
                r = handle(m, who, qq.put)
                if r is not None:
                    qq.put(r)
            threading.Thread(target=work, daemon=True).start()
            return
        if u.path != "/mcp" or MODE != "http":
            return self.empty(404)
        who = self.who()
        if who is None:
            return self.need_auth()
        m = json.loads(raw)
        if take_answer(m):
            return self.empty(202)
        sid = self.headers.get("Mcp-Session-Id")
        if m.get("method") == "initialize":
            sid = secrets.token_hex(8)
            sessions.add(sid)
        elif sid not in sessions:
            return self.empty(404 if sid else 400)
        if m.get("id") is None:
            return self.empty(202)
        if SSE_REPLIES:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Mcp-Session-Id", sid)
            self.end_headers()
            wl = threading.Lock()

            def out(x):
                with wl:
                    self.wfile.write(("event: message\ndata: %s\n\n" % json.dumps(x)).encode())
                    self.wfile.flush()
            r = handle(m, who, out)
            out(r)
            self.close_connection = True
            return
        r = handle(m, who, lambda x: None)
        self.send_json(200, r, {"Mcp-Session-Id": sid})


srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
PORT[0] = srv.server_address[1]
print("PORT %d" % PORT[0], flush=True)
srv.serve_forever()
