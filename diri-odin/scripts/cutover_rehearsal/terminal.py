"""Opens a terminal in a scratch daemon the way open_handler.odin does: one argv, once.

usage: terminal.py <daemon.sock> <id> [argv...]     no argv: attach to one that exists
"""
import json
import socket
import sys
import time

sock, ident, argv = sys.argv[1], sys.argv[2], sys.argv[3:]
line = {"op": "term_attach", "create": bool(argv), "id": ident, "agent": "Shell", "cwd": "/tmp",
        "resume": "", "meta": "", "cols": 80, "rows": 24, "dark": True}
if argv:
    line["argv"] = argv
s = socket.socket(socket.AF_UNIX)
s.connect(sock + ".term")
s.sendall((json.dumps(line) + "\n").encode())
s.settimeout(3)
time.sleep(0.5)
sys.exit(0 if s.recv(65536) else 1)
