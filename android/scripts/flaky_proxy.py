#!/usr/bin/env python3
"""A bad network to test against: 127.0.0.1:FROM -> 127.0.0.1:TO.

Commands on stdin: `down` drops every connection and refuses new ones, `up` goes back to normal,
`freeze` keeps connections but passes nothing on, `refuse` answers every send with the Mac's own kind of error.
`/api/models` always gets a made-up list.
usage: flaky_proxy.py FROM TO
"""
import json, socket, sys, threading

SRC, DST = int(sys.argv[1]), int(sys.argv[2])
mode, conns, lock = "up", set(), threading.Lock()
# A scratch Diri has no signed-in agents to ask, so the list of models is made up.
MODELS = json.dumps({"default": "claude-opus-5-5", "models": [{"id": i, "label": l, "provider": p, "available": True, "efforts": []} for i, l, p in [
    ("claude-opus-5-5", "Opus 5.5", "claude"), ("claude-haiku-4-5", "Haiku 4.5", "claude"), ("gpt-5.6", "GPT-5.6", "codex"),
    ("gemini-3-pro", "Gemini 3 Pro", "gemini"), ("acp:opencode", "OpenCode", "acp")]]}).encode()
moving = threading.Event(); moving.set()


def canned(c, data):
    line = data.split(b"\r\n")[0]
    if mode == "refuse" and line.startswith(b"POST ") and b"/send " in line: code, body = "409 Conflict", b'{"error":"This session has ended"}'
    elif line.startswith(b"GET /api/models "): code, body = "200 OK", MODELS
    else: return False
    c.sendall(b"HTTP/1.1 %s\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: %d\r\n\r\n%s" % (code.encode(), len(body), body))
    return True


def pump(a, b, data=b""):
    try:
        data = data or a.recv(65536)
        while data:
            moving.wait()
            if canned(a, data): break
            b.sendall(data)
            data = a.recv(65536)
    except OSError:
        pass
    for s in (a, b):
        try: s.shutdown(socket.SHUT_RDWR)
        except OSError: pass
        with lock: conns.discard(s)


def handle(c):
    if mode == "down":
        c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, b"\x01\0\0\0\0\0\0\0")
        c.close()
        return
    head = c.recv(65536)
    d = socket.create_connection(("127.0.0.1", DST))
    with lock: conns.update((c, d))
    threading.Thread(target=pump, args=(c, d, head), daemon=True).start()
    threading.Thread(target=pump, args=(d, c), daemon=True).start()


def serve():
    s = socket.create_server(("127.0.0.1", SRC))
    while True:
        c, _ = s.accept()
        threading.Thread(target=handle, args=(c,), daemon=True).start()


threading.Thread(target=serve, daemon=True).start()
for line in sys.stdin:
    mode = line.strip()
    moving.clear() if mode == "freeze" else moving.set()
    if mode == "down":
        with lock: all_ = list(conns)
        for s in all_:
            try: s.shutdown(socket.SHUT_RDWR)
            except OSError: pass
    print(mode, flush=True)
