"""
Real Win32 + UI Automation + Zero-Focus-Steal + PrintWindow + Headless Chromium
end-to-end smoke test for diri-cua.exe on Windows (runs on GitHub Actions windows-2025).
"""

import ctypes
from ctypes import wintypes
import http.server
import json
import os
import socketserver
import subprocess
import sys
import threading
import time


def start_win32_fixture():
    """Creates TWO real Win32 windows on a background thread:
    1. 'Diri Focus Anchor' (stays in the foreground the entire time)
    2. 'Diri Win32 Target' (sits behind it with an EDIT input + BUTTON 'Run Action' + STATIC status)
    """
    state = {
        "anchor_hwnd": 0,
        "target_hwnd": 0,
        "edit_hwnd": 0,
        "status_hwnd": 0,
        "target_tid": 0,
        "anchor_tid": 0,
        "clicked": 0,
        "last_text": "",
        "activated_target": 0,
        "target_ready": threading.Event(),
        "anchor_ready": threading.Event(),
    }

    user32 = ctypes.windll.user32
    kernel32 = ctypes.windll.kernel32
    gdi32 = ctypes.windll.gdi32

    WNDPROC = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM)

    class WNDCLASSW(ctypes.Structure):
        _fields_ = [
            ("style", wintypes.UINT),
            ("lpfnWndProc", WNDPROC),
            ("cbClsExtra", ctypes.c_int),
            ("cbWndExtra", ctypes.c_int),
            ("hInstance", wintypes.HINSTANCE),
            ("hIcon", wintypes.HICON),
            ("hCursor", wintypes.HICON),
            ("hbrBackground", wintypes.HBRUSH),
            ("lpszMenuName", wintypes.LPCWSTR),
            ("lpszClassName", wintypes.LPCWSTR),
        ]

    user32.DefWindowProcW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
    user32.DefWindowProcW.restype = ctypes.c_ssize_t
    user32.CreateWindowExW.argtypes = [
        wintypes.DWORD, wintypes.LPCWSTR, wintypes.LPCWSTR, wintypes.DWORD,
        ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int,
        wintypes.HWND, wintypes.HMENU, wintypes.HINSTANCE, wintypes.LPVOID,
    ]
    user32.CreateWindowExW.restype = wintypes.HWND
    user32.RegisterClassW.argtypes = [ctypes.POINTER(WNDCLASSW)]
    user32.RegisterClassW.restype = wintypes.ATOM
    user32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
    user32.SetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPCWSTR]

    WM_COMMAND = 0x0111
    WM_ACTIVATE = 0x0006
    WM_CLOSE = 0x0010
    WM_DESTROY = 0x0002
    WS_OVERLAPPEDWINDOW = 0x00CF0000
    WS_VISIBLE = 0x10000000
    WS_CHILD = 0x40000000
    WS_BORDER = 0x00800000
    WS_TABSTOP = 0x00010000
    BS_PUSHBUTTON = 0x00000000
    ES_LEFT = 0x0000
    SW_SHOW = 5
    SW_SHOWNOACTIVATE = 4

    BTN_ID = 1001
    EDIT_ID = 1002
    STAT_ID = 1003

    def wnd_proc(hwnd, msg, wparam, lparam):
        if msg == WM_COMMAND and (wparam & 0xFFFF) == BTN_ID:
            buf = ctypes.create_unicode_buffer(256)
            user32.GetWindowTextW(state["edit_hwnd"], buf, 256)
            state["clicked"] += 1
            state["last_text"] = buf.value
            user32.SetWindowTextW(state["status_hwnd"], f"DONE:{buf.value}")
            return 0
        if msg == WM_ACTIVATE and hwnd == state["target_hwnd"] and (wparam & 0xFFFF) != 0:
            state["activated_target"] += 1
        if msg == WM_DESTROY:
            return 0
        return user32.DefWindowProcW(hwnd, msg, wparam, lparam)

    proc_ref = WNDPROC(wnd_proc)

    def target_thread():
        hinst = kernel32.GetModuleHandleW(None)
        wc = WNDCLASSW()
        wc.lpfnWndProc = proc_ref
        wc.hInstance = hinst
        wc.hbrBackground = gdi32.GetStockObject(0)
        wc.lpszClassName = "DiriCuaSmokeTargetClass"
        user32.RegisterClassW(ctypes.byref(wc))

        target = user32.CreateWindowExW(
            0, "DiriCuaSmokeTargetClass", "Diri Win32 Target",
            WS_OVERLAPPEDWINDOW | WS_VISIBLE,
            60, 60, 480, 320, None, None, hinst, None,
        )
        edit = user32.CreateWindowExW(
            0, "EDIT", "",
            WS_CHILD | WS_VISIBLE | WS_BORDER | WS_TABSTOP | ES_LEFT,
            30, 30, 300, 32, target, ctypes.c_void_p(EDIT_ID), hinst, None,
        )
        user32.CreateWindowExW(
            0, "BUTTON", "Run Action",
            WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_PUSHBUTTON,
            30, 80, 140, 36, target, ctypes.c_void_p(BTN_ID), hinst, None,
        )
        stat = user32.CreateWindowExW(
            0, "STATIC", "READY",
            WS_CHILD | WS_VISIBLE,
            30, 140, 300, 28, target, ctypes.c_void_p(STAT_ID), hinst, None,
        )
        user32.ShowWindow(target, SW_SHOWNOACTIVATE)
        user32.UpdateWindow(target)

        state["target_tid"] = kernel32.GetCurrentThreadId()
        state["target_hwnd"] = target
        state["edit_hwnd"] = edit
        state["status_hwnd"] = stat
        state["target_ready"].set()

        msg = wintypes.MSG()
        while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
            user32.TranslateMessage(ctypes.byref(msg))
            user32.DispatchMessageW(ctypes.byref(msg))

        user32.DestroyWindow(target)

    def anchor_thread():
        hinst = kernel32.GetModuleHandleW(None)
        wc = WNDCLASSW()
        wc.lpfnWndProc = proc_ref
        wc.hInstance = hinst
        wc.hbrBackground = gdi32.GetStockObject(0)
        wc.lpszClassName = "DiriCuaSmokeAnchorClass"
        user32.RegisterClassW(ctypes.byref(wc))

        anchor = user32.CreateWindowExW(
            0, "DiriCuaSmokeAnchorClass", "Diri Focus Anchor",
            WS_OVERLAPPEDWINDOW | WS_VISIBLE,
            560, 60, 360, 240, None, None, hinst, None,
        )
        user32.ShowWindow(anchor, SW_SHOW)
        user32.SetForegroundWindow(anchor)
        user32.UpdateWindow(anchor)

        state["anchor_tid"] = kernel32.GetCurrentThreadId()
        state["anchor_hwnd"] = anchor
        state["activated_target"] = 0
        state["anchor_ready"].set()

        msg = wintypes.MSG()
        while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
            user32.TranslateMessage(ctypes.byref(msg))
            user32.DispatchMessageW(ctypes.byref(msg))

        user32.DestroyWindow(anchor)

    th_target = threading.Thread(target=target_thread, daemon=True)
    th_target.start()
    assert state["target_ready"].wait(timeout=5), "Win32 target window failed"
    th_anchor = threading.Thread(target=anchor_thread, daemon=True)
    th_anchor.start()
    assert state["anchor_ready"].wait(timeout=5), "Win32 anchor window failed"
    time.sleep(0.25)
    state["activated_target"] = 0
    return state, (th_target, th_anchor), user32


def main():
    exe = os.path.abspath(os.path.join("..", "build", "cua", "diri-cua.exe"))
    assert os.path.exists(exe), f"missing {exe}"

    # 1. CLI basics
    ver = subprocess.check_output([exe, "--version"], text=True).strip()
    print("Version:", ver)
    assert ver.startswith("diri-cua ")
    tools_out = subprocess.check_output([exe, "list-tools"], text=True)
    assert "cua_open" in tools_out

    # 2. Real Win32 + UIA + Zero-Focus-Steal + PrintWindow WIC JPEG test
    fx, th, user32 = start_win32_fixture()
    fg_before = user32.GetForegroundWindow()
    print(f"Win32 fixture ready: target={fx['target_hwnd']} anchor={fx['anchor_hwnd']} fg_before={fg_before}")

    p = subprocess.Popen([exe, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def rpc(obj):
        p.stdin.write(json.dumps(obj) + "\n")
        p.stdin.flush()
        line = p.stdout.readline()
        assert line, "diri-cua mcp closed unexpectedly"
        return json.loads(line)

    try:
        r_init = rpc({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "win-ci", "version": "1"}}})
        assert "result" in r_init, r_init

        r_perm = rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "check_permissions", "arguments": {}}})
        perm_txt = r_perm["result"]["content"][0]["text"]
        print("check_permissions:", perm_txt)
        assert '"accessibility":true' in perm_txt and '"skylight":true' in perm_txt, perm_txt

        r_list = rpc({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "cua_list_surfaces", "arguments": {"filter": "Diri Win32 Target"}}})
        list_txt = r_list["result"]["content"][0]["text"]
        print("cua_list_surfaces:", list_txt)
        target_sid = f"win:{fx['target_hwnd']}"
        assert target_sid in list_txt, f"expected {target_sid} in {list_txt}"

        r_obs = rpc({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "cua_observe", "arguments": {"surface": target_sid, "mode": "tree"}}})
        obs_txt = r_obs["result"]["content"][0]["text"]
        print("cua_observe (UIA tree):\n" + obs_txt)
        assert not r_obs["result"].get("isError"), obs_txt
        assert "Run Action" in obs_txt, obs_txt
        assert "READY" in obs_txt, obs_txt

        # Fill the Win32 EDIT control and click 'Run Action' in the background (0 focus steals!)
        r_act = rpc({"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "cua_act", "arguments": {
            "surface": target_sid,
            "actions": [
                {"op": "fill", "role": "input", "text": "hello windows"},
                {"op": "click", "role": "button", "name": "Run Action"},
            ],
        }}})
        act_txt = r_act["result"]["content"][0]["text"]
        print("cua_act result:\n" + act_txt)
        assert not r_act["result"].get("isError"), act_txt
        time.sleep(0.15)
        assert fx["clicked"] >= 1, f"expected button click on Win32 target, got {fx}"
        assert fx["last_text"] == "hello windows", f"expected 'hello windows', got {fx['last_text']!r}"
        assert fx["activated_target"] == 0, f"target window stole focus! activated_target={fx['activated_target']}"
        assert user32.GetForegroundWindow() == fg_before, "foreground window changed during background UIA action!"
        print("Win32 UIA background fill + click + 0 focus steals PASSED")

        # Background screenshot via PrintWindow + WIC JPEG
        r_shot = rpc({"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "cua_observe", "arguments": {"surface": target_sid, "mode": "screenshot"}}})
        assert not r_shot["result"].get("isError"), r_shot
        imgs = [c for c in r_shot["result"]["content"] if c.get("type") == "image"]
        assert imgs and len(imgs[0]["data"]) > 500, r_shot
        print(f"Win32 PrintWindow + WIC JPEG screenshot PASSED (b64_len={len(imgs[0]['data'])})")

        # 3. Headless Chromium / Edge MCP test on Windows
        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = (
                    b"<html><head><title>Windows CUA Smoke</title></head>"
                    b"<body><h1>Windows CUA OK</h1>"
                    b"<button id='b' onclick=\"document.getElementById('out').textContent='WIN_CLICKED'\">Go</button>"
                    b"<div id='out'>READY</div></body></html>"
                )
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass

        srv = socketserver.TCPServer(("127.0.0.1", 0), H)
        port = srv.server_address[1]
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            for _ in range(2):  # about one start of Chrome in ten on these machines never opens its port
                r_open = rpc({"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "cua_open", "arguments": {"url": f"http://127.0.0.1:{port}/"}}})
                open_txt = r_open["result"]["content"][0]["text"]
                if "did not start within" not in open_txt:
                    break
                print("::warning::" + open_txt)
            print("Windows headless browser cua_open:\n" + open_txt)
            assert not r_open["result"].get("isError"), open_txt
            assert "Windows CUA OK" in open_txt, open_txt

            r_wact = rpc({"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "cua_act", "arguments": {"actions": [{"op": "click", "role": "button", "name": "Go"}]}}})
            wact_txt = r_wact["result"]["content"][0]["text"]
            print("Windows headless browser cua_act:\n" + wact_txt)
            assert not r_wact["result"].get("isError"), wact_txt
            assert "WIN_CLICKED" in wact_txt, wact_txt

            r_close = rpc({"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "cua_close", "arguments": {}}})
            assert not r_close["result"].get("isError"), r_close
            print("Windows headless Chromium/Edge MCP smoke test PASSED")
        finally:
            srv.shutdown()
    finally:
        WM_QUIT = 0x0012
        if fx["target_tid"]:
            user32.PostThreadMessageW(fx["target_tid"], WM_QUIT, 0, 0)
        if fx["anchor_tid"]:
            user32.PostThreadMessageW(fx["anchor_tid"], WM_QUIT, 0, 0)
        p.stdin.close()
        p.wait(timeout=15)
        for t in th:
            t.join(timeout=3)

    print("ALL WINDOWS CUA SMOKE CHECKS PASSED")


if __name__ == "__main__":
    main()
