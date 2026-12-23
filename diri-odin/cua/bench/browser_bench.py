#!/usr/bin/env python3
"""Browser-task benchmark for diri-cua (stdlib only, fixture pages, headless only).

Task 1 "find":   open the fixture home page in a new background tab, find the
                 post from 2025, report its title.
Task 2 "search": open the page, type "odin" into the search box, submit, read
                 the result line.

Each run drives `diri-cua mcp` over stdio like an agent would, with a fixed
scripted policy instead of a model, and records per-call wall time and
payload size. The fixture is served on 127.0.0.1; every browser is headless
with a scratch profile and is killed at the end. Nothing touches the user's
browsers, profiles or ~/.diri-odin.

Usage:
  browser_bench.py --bin path/to/diri-cua [--mode new|old] [--runs 7]
  browser_bench.py --agent-browser            # Vercel agent-browser CLI
"""

import argparse
import functools
import http.server
import json
import os
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURE = os.path.join(HERE, "fixture")
CHROME_CANDIDATES = [
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
]
ANSWER = "Shipping a terminal in Odin"


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):
        pass


def serve_fixture():
    handler = functools.partial(QuietHandler, directory=FIXTURE)
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"http://127.0.0.1:{srv.server_address[1]}"


def find_chrome():
    env = os.environ.get("DIRI_CUA_BROWSER")
    if env and os.path.exists(env):
        return env
    for c in CHROME_CANDIDATES:
        if os.path.exists(c):
            return c
    sys.exit("no Chromium-family browser found")


def launch_headless_chrome(profile):
    """Only for the old binary, which needs an existing CDP port."""
    port_file = os.path.join(profile, "DevToolsActivePort")
    proc = subprocess.Popen(
        [find_chrome(), "--headless=new", "--remote-debugging-port=0", f"--user-data-dir={profile}",
         "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", "--password-store=basic",
         "--disable-extensions", "--disable-sync", "--mute-audio", "about:blank"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    for _ in range(400):
        if os.path.exists(port_file):
            txt = open(port_file).read().split()
            if txt:
                return proc, int(txt[0])
        time.sleep(0.02)
    proc.kill()
    sys.exit("headless chrome did not publish DevToolsActivePort")


class Mcp:
    def __init__(self, binary, env):
        self.p = subprocess.Popen([binary, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, env=env, text=True, bufsize=1)
        self.next_id = 1
        self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "bench"}})
        self.calls = []

    def rpc(self, method, params):
        i = self.next_id
        self.next_id += 1
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}) + "\n")
        self.p.stdin.flush()
        line = self.p.stdout.readline()
        return json.loads(line)

    def call(self, tool, args):
        t0 = time.perf_counter()
        resp = self.rpc("tools/call", {"name": tool, "arguments": args})
        ms = (time.perf_counter() - t0) * 1000.0
        res = resp.get("result", {})
        text = "".join(c.get("text", "") for c in res.get("content", []) if c.get("type") == "text")
        images = sum(len(c.get("data", "")) for c in res.get("content", []) if c.get("type") == "image")
        self.calls.append({"tool": tool, "ms": ms, "bytes": len(text.encode()) + images, "err": bool(res.get("isError"))})
        return text, bool(res.get("isError"))

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(timeout=5)
        except Exception:
            self.p.kill()


def surface_from(text):
    m = re.search(r"\b(tab:[A-Za-z0-9]+)", text)
    return m.group(1) if m else ""


# ── Scripted agent policies ─────────────────────────────────────────────────

def task_find_old(m, url):
    text, err = m.call("cua_lease", {"action": "spawn_tab", "url": url})
    sid = surface_from(text)
    if err or not sid:
        return False
    for _ in range(4):  # a model re-observes until the text shows up
        text, err = m.call("cua_observe", {"surface": sid, "mode": "tree"})
        if ANSWER in text and "2025" in text:
            return True
    return False


def task_search_old(m, url):
    text, err = m.call("cua_lease", {"action": "spawn_tab", "url": url})
    sid = surface_from(text)
    if err or not sid:
        return False
    text, _ = m.call("cua_observe", {"surface": sid, "mode": "tree"})
    ref = re.search(r"@(\d+)\s+input\s+\"Search", text)
    if not ref:
        return False
    m.call("cua_act", {"surface": sid, "actions": [
        {"op": "fill", "ref": int(ref.group(1)), "text": "odin", "submit": True},
        {"op": "wait", "duration_ms": 500}]})
    text, _ = m.call("cua_observe", {"surface": sid, "mode": "tree"})
    return "Results for" in text


def task_find_new(m, url):
    text, err = m.call("cua_open", {"url": url, "find": "2025"})
    return not err and ANSWER in text and "2025" in text


def task_search_new(m, url):
    text, err = m.call("cua_open", {"url": url, "find": "search"})
    sid = surface_from(text)
    ref = re.search(r"@(e\d+)\s+\S+\s+\"Search", text)
    if err or not sid or not ref:
        return False
    text, err = m.call("cua_act", {"surface": sid, "find": "results", "actions": [
        {"op": "fill", "ref": ref.group(1), "text": "odin"}, {"op": "key", "key": "Enter"}]})
    return not err and "Results for" in text


def summarize(label, runs):
    calls = [len(r["calls"]) for r in runs]
    per_call = [c["ms"] for r in runs for c in r["calls"]]
    task_ms = [sum(c["ms"] for c in r["calls"]) for r in runs]
    bytes_ = [sum(c["bytes"] for c in r["calls"]) for r in runs]
    ok = sum(1 for r in runs if r["ok"])
    per_call.sort()
    p90 = per_call[min(len(per_call) - 1, int(len(per_call) * 0.9))] if per_call else 0
    out = {
        "label": label, "runs": len(runs), "succeeded": ok,
        "calls_median": statistics.median(calls),
        "call_ms_median": round(statistics.median(per_call), 1) if per_call else 0,
        "call_ms_p90": round(p90, 1),
        "task_tool_ms_median": round(statistics.median(task_ms), 1),
        "payload_bytes_median": int(statistics.median(bytes_)),
        "payload_tokens_est": int(statistics.median(bytes_) / 4),
        "by_tool": {},
    }
    tools = {}
    for r in runs:
        for c in r["calls"]:
            tools.setdefault(c["tool"], []).append(c)
    for t, cs in tools.items():
        out["by_tool"][t] = {"n": len(cs), "ms_median": round(statistics.median(c["ms"] for c in cs), 1),
                             "bytes_median": int(statistics.median(c["bytes"] for c in cs))}
    return out


def run_cua(args, url, scratch):
    results = []
    env = dict(os.environ, DIRI_CUA_NO_CURSOR="1", DIRI_CUA_TRACE_DIR=os.path.join(scratch, "traces"),
               DIRI_REFLEX_SOCKET=os.path.join(scratch, "rx.sock"), DIRI_REFLEX_BIN=os.path.join(scratch, "no-reflex"))
    chrome = None
    profile = os.path.join(scratch, "profile")
    if args.mode == "old":
        chrome, port = launch_headless_chrome(profile)
        env["DIRI_CUA_CDP_PORT"] = str(port)
    else:
        env["DIRI_CUA_BROWSER_PROFILE"] = profile
        env["DIRI_CUA_BRIDGE_DIR"] = os.path.join(scratch, "no-bridge")
        env["DIRI_CUA_COORD_DIR"] = os.path.join(scratch, "coord")
        env.pop("DIRI_CUA_CDP_PORT", None)
    try:
        for task in ("find", "search"):
            fn = {"old": {"find": task_find_old, "search": task_search_old},
                  "new": {"find": task_find_new, "search": task_search_new}}[args.mode][task]
            # One agent session (one `diri-cua mcp`) repeats the task; the first
            # repetition pays the browser launch and is reported as cold.
            runs = []
            cold = None
            m = Mcp(args.bin, env)
            try:
                for i in range(args.runs + 1):
                    m.calls = []
                    ok = fn(m, url + "/index.html")
                    if i == 0:
                        cold = {"ok": ok, "calls": m.calls}
                        continue
                    runs.append({"ok": ok, "calls": m.calls})
            finally:
                m.close()
            s = summarize(f"{args.mode}:{task}", runs)
            s["cold_first_call_ms"] = round(cold["calls"][0]["ms"], 1) if cold and cold["calls"] else None
            results.append(s)
    finally:
        if chrome:
            chrome.terminate()
        # Kill any agent browser this run launched (its profile path is unique to the run).
        subprocess.run(["pkill", "-f", profile], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if chrome:
            try:
                chrome.wait(timeout=5)
            except Exception:
                chrome.kill()
    return results


def run_agent_browser(args, url, scratch):
    """Vercel agent-browser: open + snapshot (+ fill/press/snapshot for search)."""
    ab = shutil.which("agent-browser")
    if not ab:
        return [{"label": "agent-browser", "error": "not installed"}]
    session = f"cuafast-bench-{os.getpid()}"
    base = [ab, "--session", session]

    def cli(*a):
        t0 = time.perf_counter()
        p = subprocess.run(base + list(a), capture_output=True, text=True, timeout=60)
        return p.stdout, (time.perf_counter() - t0) * 1000.0

    out = []
    try:
        for task in ("find", "search"):
            runs = []
            for i in range(args.runs + 1):
                calls = []
                txt, ms = cli("open", url + "/index.html")
                calls.append({"tool": "open", "ms": ms, "bytes": len(txt.encode())})
                txt, ms = cli("snapshot")
                calls.append({"tool": "snapshot", "ms": ms, "bytes": len(txt.encode())})
                ok = ANSWER in txt and "2025" in txt
                if task == "search":
                    ref = re.search(r"\[ref=(e\d+)\]", txt[txt.find("Search"):]) if "Search" in txt else None
                    ok = False
                    if ref:
                        t2, ms = cli("fill", "@" + ref.group(1), "odin")
                        calls.append({"tool": "fill", "ms": ms, "bytes": len(t2.encode())})
                        t2, ms = cli("press", "Enter")
                        calls.append({"tool": "press", "ms": ms, "bytes": len(t2.encode())})
                        t2, ms = cli("snapshot")
                        calls.append({"tool": "snapshot", "ms": ms, "bytes": len(t2.encode())})
                        ok = "Results for" in t2
                if i == 0:
                    continue
                runs.append({"ok": ok, "calls": calls})
            out.append(summarize(f"agent-browser:{task}", runs))
    finally:
        subprocess.run(base + ["close"], capture_output=True, timeout=30)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin")
    ap.add_argument("--mode", choices=["new", "old"], default="new")
    ap.add_argument("--runs", type=int, default=7)
    ap.add_argument("--agent-browser", action="store_true")
    args = ap.parse_args()

    srv, url = serve_fixture()
    scratch = tempfile.mkdtemp(prefix="cuab-", dir=os.environ.get("TMPDIR", "/tmp"))
    try:
        res = run_agent_browser(args, url, scratch) if args.agent_browser else run_cua(args, url, scratch)
        print(json.dumps(res, indent=1))
    finally:
        srv.shutdown()
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    signal.signal(signal.SIGINT, signal.default_int_handler)
    main()
