#!/usr/bin/env python3
"""
Live end-to-end verification for `diri-cua` Live Window Streamer (`cua_stream`).

Zero third-party dependencies (pure Python 3 stdlib HTTP + RFC 6455 WebSocket client).

Tests:
  1. Tier 2 (Headless CDP Browser `tab:`):
     - Opens an isolated local file:// HTML page via `cua_open` (never touches live user browser)
     - Starts `cua_stream(action="start", surface=tab, bind="local", interactive=True)`
     - Verifies HTTP 401 on missing token and wrong token, HTTP 200 on valid token
     - Connects raw RFC 6455 WebSocket with valid token
     - Verifies first live JPEG frame (`0x04` + `\xff\xd8\xff`) arrives in <200 ms
     - Verifies 0 idle frames arrive over 1.2s while the page is static (0 KB/s idle)
     - Sends an interactive click JSON over WS onto a centered button
     - Verifies a fresh JPEG frame arrives AND DOM updated (`clicked: true`)
     - Verifies `cua_stream(action="status")` and `cua_stream(action="stop")`
  2. Tier 1 (`diri-reflex` VideoToolbox H.264 — optional if daemon exposes `reflex.stream_start`):
     - Checks `~/.diri-odin/reflex.sock` non-destructively (never touches user windows or iPhone).
"""

import argparse
import base64
import hashlib
import json
import os
import select
import socket
import struct
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlparse


WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


class McpClient:
    def __init__(self, bin_path: str):
        self.proc = subprocess.Popen(
            [bin_path, "mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        self.next_id = 1
        self._rpc("initialize", {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "live_stream_e2e", "version": "1.0"},
        })

    def _rpc(self, method: str, params: dict) -> dict:
        req_id = self.next_id
        self.next_id += 1
        line = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()
        while True:
            raw = self.proc.stdout.readline()
            if not raw:
                err = self.proc.stderr.read() if self.proc.stderr else ""
                raise RuntimeError(f"diri-cua mcp exited unexpectedly: {err}")
            msg = json.loads(raw)
            if msg.get("id") == req_id:
                return msg

    def call(self, name: str, arguments: dict) -> tuple[str, bool, dict]:
        resp = self._rpc("tools/call", {"name": name, "arguments": arguments})
        res = resp.get("result", {})
        is_err = bool(res.get("isError", False))
        texts = [c.get("text", "") for c in res.get("content", []) if c.get("type") == "text"]
        return "\n".join(texts), is_err, res.get("_meta", {})

    def close(self):
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()
            self.proc.wait(timeout=2)


def http_get_raw(url: str, headers: dict | None = None, timeout: float = 3.0) -> tuple[int, str]:
    u = urlparse(url)
    host = u.hostname or "127.0.0.1"
    port = u.port or 80
    path = u.path or "/"
    if u.query:
        path += "?" + u.query

    with socket.create_connection((host, port), timeout=timeout) as s:
        s.settimeout(timeout)
        hdrs = f"GET {path} HTTP/1.1\r\nHost: {host}:{port}\r\nConnection: close\r\n"
        if headers:
            for k, v in headers.items():
                hdrs += f"{k}: {v}\r\n"
        hdrs += "\r\n"
        s.sendall(hdrs.encode("utf-8"))
        chunks = []
        while True:
            try:
                data = s.recv(65536)
                if not data:
                    break
                chunks.append(data)
            except socket.timeout:
                break
    raw = b"".join(chunks).decode("utf-8", errors="replace")
    head, _, body = raw.partition("\r\n\r\n")
    status = int(head.splitlines()[0].split()[1]) if head else 0
    return status, body


class RawWsClient:
    def __init__(self, ws_url: str, timeout: float = 3.0):
        u = urlparse(ws_url)
        host = u.hostname or "127.0.0.1"
        port = u.port or 80
        path = u.path or "/ws"
        if u.query:
            path += "?" + u.query

        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.settimeout(timeout)
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        expected = base64.b64encode(hashlib.sha1((key + WS_GUID).encode("ascii")).digest()).decode("ascii")
        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            f"Upgrade: websocket\r\n"
            f"Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            f"Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self.sock.sendall(req.encode("ascii"))

        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise RuntimeError("EOF during WS handshake")
            buf += chunk
        hdr_raw, _, rem = buf.partition(b"\r\n\r\n")
        hdr = hdr_raw.decode("utf-8", errors="replace")
        if " 101 " not in hdr.splitlines()[0]:
            raise RuntimeError(f"WS upgrade rejected: {hdr.splitlines()[0]}")
        if expected not in hdr:
            raise RuntimeError(f"WS Sec-WebSocket-Accept mismatch: expected {expected}")
        self.buf = bytearray(rem)

    def _read_exact(self, n: int, deadline: float) -> bytes | None:
        while len(self.buf) < n:
            rem_t = deadline - time.monotonic()
            if rem_t <= 0:
                return None
            r, _, _ = select.select([self.sock], [], [], rem_t)
            if not r:
                return None
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError("WS connection closed")
            self.buf.extend(chunk)
        out = bytes(self.buf[:n])
        del self.buf[:n]
        return out

    def recv_frame(self, timeout: float = 1.0) -> tuple[int, bytes] | None:
        deadline = time.monotonic() + timeout
        hdr = self._read_exact(2, deadline)
        if hdr is None:
            return None
        opcode = hdr[0] & 0x0F
        masked = (hdr[1] & 0x80) != 0
        plen = hdr[1] & 0x7F
        if plen == 126:
            ext = self._read_exact(2, deadline)
            if ext is None:
                return None
            plen = struct.unpack("!H", ext)[0]
        elif plen == 127:
            ext = self._read_exact(8, deadline)
            if ext is None:
                return None
            plen = struct.unpack("!Q", ext)[0]
        mask_key = self._read_exact(4, deadline) if masked else None
        payload = self._read_exact(plen, deadline) if plen > 0 else b""
        if payload is None:
            return None
        if masked and mask_key:
            payload = bytes(b ^ mask_key[i & 3] for i, b in enumerate(payload))
        return opcode, payload

    def send_text(self, text: str):
        data = text.encode("utf-8")
        mask_key = os.urandom(4)
        out = bytearray()
        out.append(0x81)
        plen = len(data)
        if plen < 126:
            out.append(0x80 | plen)
        elif plen <= 65535:
            out.append(0x80 | 126)
            out.extend(struct.pack("!H", plen))
        else:
            out.append(0x80 | 127)
            out.extend(struct.pack("!Q", plen))
        out.extend(mask_key)
        out.extend(b ^ mask_key[i & 3] for i, b in enumerate(data))
        self.sock.sendall(bytes(out))

    def close(self):
        try:
            self.sock.close()
        except Exception:
            pass


def check_reflex_stream_capability() -> tuple[bool, str]:
    sock_path = os.path.expanduser("~/.diri-odin/reflex.sock")
    if not os.path.exists(sock_path):
        return False, "reflex.sock not present"
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(1.5)
        s.connect(sock_path)
        s.sendall(b'{"jsonrpc":"2.0","id":1,"method":"reflex.stream_status","params":{}}\n')
        raw = s.recv(4096).decode("utf-8", errors="replace").strip()
        s.close()
        msg = json.loads(raw)
        if "error" in msg:
            return False, f"reflex returned error {msg['error'].get('code')}: {msg['error'].get('message')}"
        return True, raw
    except Exception as e:
        return False, str(e)


def run_e2e(bin_path: str) -> dict:
    # Write a deterministic self-contained interactive HTML page to a temp file:// URL
    # so `cua_open` always uses the isolated headless CDP browser (never touching live user browsers).
    html_doc = """<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>Diri Stream E2E Fixture</title>
<style>
  html, body {
    margin: 0; padding: 0; width: 100vw; height: 100vh;
    background: #10141c; color: #f5f7fa;
    display: flex; flex-direction: column; align-items: center; justify-content: center;
    font-family: -apple-system, sans-serif;
  }
  #btn {
    width: 480px; height: 220px; font-size: 32px; font-weight: 600;
    background: #2563eb; color: #fff; border: 0; border-radius: 16px; cursor: pointer;
  }
  #state { margin-top: 24px; font-size: 28px; }
</style>
</head>
<body>
  <button id="btn">Tap To Confirm</button>
  <div id="state">clicked: false</div>
  <script>
    window.__clicked = false;
    document.getElementById('btn').addEventListener('click', () => {
      window.__clicked = true;
      document.body.style.background = '#064e3b';
      document.getElementById('btn').style.background = '#10b981';
      document.getElementById('btn').textContent = 'Confirmed';
      document.getElementById('state').textContent = 'clicked: true';
    });
  </script>
</body>
</html>
"""
    fd, html_path = tempfile.mkstemp(prefix="diri-cua-stream-e2e-", suffix=".html")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(html_doc)

    mcp = McpClient(bin_path)
    tab_id = ""
    stream_id = ""
    results = {}
    try:
        # 1. Open isolated headless CDP tab
        open_txt, open_err, _ = mcp.call("cua_open", {"url": f"file://{html_path}"})
        if open_err:
            raise AssertionError(f"cua_open failed: {open_txt}")
        # Extract `[tab:...]`
        for line in open_txt.splitlines():
            s = line.strip()
            if s.startswith("[tab:") and "]" in s:
                tab_id = s[1:s.index("]")]
                break
        if not tab_id:
            raise AssertionError(f"could not find tab: id in cua_open output: {open_txt[:300]}")
        results["tab_id"] = tab_id

        # 2. Start live CDP stream
        t_start = time.monotonic()
        st_txt, st_err, _ = mcp.call("cua_stream", {
            "action": "start",
            "surface": tab_id,
            "bind": "local",
            "max_fps": 15,
            "interactive": True,
        })
        start_ms = (time.monotonic() - t_start) * 1000.0
        if st_err:
            raise AssertionError(f"cua_stream start failed: {st_txt}")
        st_obj = json.loads(st_txt)
        assert st_obj["ok"] is True
        assert st_obj["backend"] == "cdp_mjpeg"
        assert st_obj["codec"] == "jpeg"
        assert st_obj["interactive"] is True
        assert len(st_obj["token"]) == 32
        stream_id = st_obj["stream_id"]
        url = st_obj["url"]
        ws_url = st_obj["ws_url"]
        port = st_obj["port"]
        results["stream_id"] = stream_id
        results["start_ms"] = round(start_ms, 2)
        results["resolution"] = f"{st_obj['width']}x{st_obj['height']}"

        # 3. Verify 401 on missing / wrong token and 200 on valid token
        code_no_tok, _ = http_get_raw(f"http://127.0.0.1:{port}/")
        assert code_no_tok == 401, f"expected 401 without token, got {code_no_tok}"
        code_bad_tok, _ = http_get_raw(f"http://127.0.0.1:{port}/?token=00000000000000000000000000000000")
        assert code_bad_tok == 401, f"expected 401 with bad token, got {code_bad_tok}"
        code_ok, html_body = http_get_raw(url)
        assert code_ok == 200 and "<canvas" in html_body, f"expected 200 HTML viewer, got {code_ok}"
        results["auth_401_verified"] = True

        # 4. Connect WS and measure time to first live JPEG frame (< 200 ms)
        t_ws0 = time.monotonic()
        ws = RawWsClient(ws_url, timeout=3.0)
        first_jpeg = None
        first_jpeg_ms = None
        try:
            while time.monotonic() - t_ws0 < 2.0:
                frame = ws.recv_frame(timeout=0.5)
                if frame is None:
                    continue
                op, payload = frame
                if op == 0x2 and len(payload) > 4 and payload[0] == 0x04:
                    first_jpeg = payload[1:]
                    first_jpeg_ms = (time.monotonic() - t_ws0) * 1000.0
                    break
            assert first_jpeg is not None, "no JPEG binary frame arrived over WS"
            assert first_jpeg[:3] == b"\xff\xd8\xff", f"invalid JPEG magic: {first_jpeg[:4]!r}"
            assert first_jpeg_ms < 200.0, f"first JPEG took {first_jpeg_ms:.1f} ms (gate < 200 ms)"
            results["first_jpeg_ms"] = round(first_jpeg_ms, 2)
            results["first_jpeg_bytes"] = len(first_jpeg)

            # 5. Verify 0 idle frames when page is static over 1.2s
            idle_frames = 0
            t_idle_end = time.monotonic() + 1.2
            while time.monotonic() < t_idle_end:
                rem = max(0.01, t_idle_end - time.monotonic())
                frame = ws.recv_frame(timeout=rem)
                if frame is None:
                    break
                op, payload = frame
                if op == 0x2:
                    idle_frames += 1
            assert idle_frames == 0, f"expected 0 idle frames on static page, got {idle_frames}"
            results["idle_frames_1200ms"] = idle_frames

            # 6. Interactive click over WS onto centered button (0.5, 0.45) -> verify new JPEG + DOM updated
            t_click0 = time.monotonic()
            ws.send_text(json.dumps({"type": "click", "x": 0.5, "y": 0.45, "button": "left"}))
            post_click_jpeg = None
            post_click_ms = None
            while time.monotonic() - t_click0 < 2.0:
                frame = ws.recv_frame(timeout=0.5)
                if frame is None:
                    continue
                op, payload = frame
                if op == 0x2 and len(payload) > 4 and payload[0] == 0x04:
                    post_click_jpeg = payload[1:]
                    post_click_ms = (time.monotonic() - t_click0) * 1000.0
                    break
            assert post_click_jpeg is not None, "no updated JPEG frame arrived after interactive click"
            assert post_click_jpeg != first_jpeg, "post-click JPEG should differ from pre-click JPEG"
            results["post_click_frame_ms"] = round(post_click_ms, 2)
        finally:
            ws.close()

        # Verify DOM actually updated (`clicked: true`)
        obs_txt, obs_err, _ = mcp.call("cua_observe", {"surface": tab_id, "mode": "snapshot"})
        assert not obs_err and "clicked: true" in obs_txt, f"expected clicked: true in DOM, got:\n{obs_txt}"
        results["dom_clicked_true"] = True

        # 7. Status + Stop
        stat_txt, stat_err, _ = mcp.call("cua_stream", {"action": "status", "stream_id": stream_id})
        assert not stat_err
        stat_obj = json.loads(stat_txt)
        assert stat_obj["ok"] is True and stat_obj["count"] == 1
        assert stat_obj["streams"][0]["frames_sent"] >= 2
        results["frames_sent"] = stat_obj["streams"][0]["frames_sent"]

        stop_txt, stop_err, _ = mcp.call("cua_stream", {"action": "stop", "stream_id": stream_id})
        assert not stop_err
        stop_obj = json.loads(stop_txt)
        assert stop_obj["ok"] is True and stop_obj["stopped"] == 1
        stream_id = ""
        results["stopped"] = True

        # 8. Optional Reflex H.264 capability probe (non-destructive)
        has_reflex_stream, reflex_note = check_reflex_stream_capability()
        results["reflex_h264_probe"] = "available" if has_reflex_stream else f"skipped ({reflex_note})"

    finally:
        if stream_id:
            try:
                mcp.call("cua_stream", {"action": "stop", "stream_id": stream_id})
            except Exception:
                pass
        if tab_id:
            try:
                mcp.call("cua_close", {"surface": tab_id})
            except Exception:
                pass
        mcp.close()
        try:
            os.remove(html_path)
        except OSError:
            pass

    return results


def main():
    parser = argparse.ArgumentParser(description="Live E2E test for diri-cua cua_stream")
    default_bin = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "build", "cua", "diri-cua"))
    parser.add_argument("--bin", default=default_bin, help="Path to diri-cua binary")
    args = parser.parse_args()

    if not os.path.exists(args.bin):
        print(f"ERROR: diri-cua binary not found at {args.bin}", file=sys.stderr)
        sys.exit(2)

    res = run_e2e(args.bin)
    print(json.dumps({"ok": True, **res}, indent=2))


if __name__ == "__main__":
    main()
