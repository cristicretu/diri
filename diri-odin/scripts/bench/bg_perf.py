#!/usr/bin/env python3
"""Zero-focus-stealing background performance harness for Diri Odin.

Runs entirely in the background without stealing focus, moving the mouse,
injecting global keystrokes, or touching the clipboard, ~/.diri-odin, or a
running /Applications/diri.app.

Covers:
  - startup       Cold exec-to-frame time and footprint (--bench startup)
  - long_msgs     2,000-message thread open + 100 scroll frames (--bench long)
  - giant_reply   Single 2,000-line markdown reply open + scroll (ADEMark A11 shape)
  - typing        Typing frame p50/p95 while 5 chats stream (--bench typing)
  - idle          60 s idle render requests & timed wakes (--bench idle)
  - memory        5-thread and 20-thread footprint (--bench memory)
  - firstword     Fake & real Claude CLI first-word latency (scripts/bench/firstword.sh)
  - vt            Terminal VT parser throughput (ascii, unicode, unique_unicode, csi,
                  images, long_escape_codes) with deterministic generated payloads
  - window        Optional real-Metal background window (LSUIElement, strictly behind
                  all user windows, never calls orderFront): real footprint & idle CPU

Usage:
  python3 scripts/bench/bg_perf.py --bin ./build/diri-odin --work /tmp/bg-perf --out /tmp/before.json
  python3 scripts/bench/bg_perf.py --diff /tmp/before.json /tmp/after.json
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))


def parse_json_lines(text):
    out = []
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("{") and line.endswith("}"):
            try:
                out.append(json.loads(line))
            except json.JSONDecodeError:
                pass
    return out


def make_giant_reply_state(out_path, arena):
    """Single 2,000-line markdown assistant reply matching ADEMark's long-2000 fixture."""
    lines = ["## Invoice Audit Report\n"]
    for i in range(1, 2001):
        if i % 40 == 0:
            lines.append(
                f"\n```ts\nexport function checkRow_{i}(total: number, tax: number): boolean {{\n"
                f"  return Math.round((total + tax) * 100) === {i * 100};\n}}\n```\n"
            )
        elif i % 15 == 0:
            lines.append(f"- **Row {i:04d}**: verified `src/invoices.ts:{i}` — subtotal `$1,{i % 900 + 100}.00`, status `ok`.")
        else:
            lines.append(f"Line {i:04d}: invoice `INV-{i:05d}` matches ledger entry with deterministic checksum `0x{i:06x}`.")
    lines.append("\nLONGTHREAD-END. That is every line of src/invoices.ts, and the totals add up.")
    big_text = "\n".join(lines)
    base_ts = 1796700000
    threads = []
    for i in range(5):
        threads.append({
            "id": f"t-bench-{i}",
            "group_idx": 0,
            "model_id": "claude-opus-5-5",
            "title": f"Seed thread {i}",
            "cwd": arena,
            "created_at": base_ts + i,
            "updated_at": base_ts + i,
            "messages": [
                {"from_user": True, "text": "replay:seed", "timestamp": base_ts + i},
                {"from_user": False, "text": "Seeded. This thread is ready.", "timestamp": base_ts + i + 1},
            ],
        })
    threads.append({
        "id": "t-bench-5",
        "group_idx": 0,
        "model_id": "claude-opus-5-5",
        "title": "Long thread",
        "cwd": arena,
        "created_at": base_ts + 10,
        "updated_at": base_ts + 10,
        "messages": [
            {"from_user": True, "text": "replay:long-2000", "timestamp": base_ts + 10},
            {"from_user": False, "text": big_text, "timestamp": base_ts + 11},
        ],
    })
    state = {
        "version": 1,
        "prefs": {
            "onboarding_completed": True,
            "dark_mode": False,
            "theme_preset": 0,
            "tint_surfaces": False,
            "full_width": False,
            "ui_zoom": 1.0,
            "sidebar_side": 0,
            "sidebar_width": 240.0,
            "size_tier": 1,
            "locale": 0,
            "alerts_on": False,
            "sounds_on": False,
            "auto_speak": False,
            "followup_mode": 0,
            "default_model": "claude-opus-5-5",
            "screensaver_off": True,
        },
        "groups": [{"name": "arena", "path": arena, "perm_mode": "full"}],
        "active_thread_id": "t-bench-0",
        "threads": threads,
    }
    with open(out_path, "w") as f:
        json.dump(state, f)


def make_vt_payloads(vt_dir):
    """Deterministic synthetic VT workloads matching bench_vt's 6 payload names."""
    os.makedirs(vt_dir, exist_ok=True)
    # 1. ascii.bin (~1 MiB)
    ascii_line = b"2026-12-14T20:00:00Z INFO worker=04 latency_ms=1.24 status=200 path=/v1/messages bytes=53731\r\n"
    with open(os.path.join(vt_dir, "ascii.bin"), "wb") as f:
        f.write(ascii_line * 11000)

    # 2. unicode.bin (~1 MiB of common 2/3-byte UTF-8: Latin-1, box drawing, CJK, arrows)
    uni_line = "├─ café résumé naïve — 日本語テスト → ✓ ✗ • 日本語ログ 1234567890\r\n".encode("utf-8")
    with open(os.path.join(vt_dir, "unicode.bin"), "wb") as f:
        f.write(uni_line * 14000)

    # 3. unique_unicode.bin (wide sweep of BMP + emoji codepoints)
    chars = []
    for cp in range(0x00A0, 0x0500):
        chars.append(chr(cp))
    for cp in range(0x2500, 0x2700):
        chars.append(chr(cp))
    for cp in range(0x4E00, 0x5600):
        chars.append(chr(cp))
    chunk = ("".join(chars) + "\r\n").encode("utf-8")
    with open(os.path.join(vt_dir, "unique_unicode.bin"), "wb") as f:
        f.write(chunk * 120)

    # 4. csi.bin (~1 MiB heavy SGR + cursor positioning like htop/vim/git diff)
    csi_line = (
        b"\x1b[38;5;208;1m+func\x1b[0m \x1b[32mhandle_frame\x1b[0m(\x1b[36mx\x1b[0m: f32) "
        b"\x1b[1;34m// redraw\x1b[0m\x1b[K\r\n"
        b"\x1b[38;2;120;180;255m  status\x1b[0m \x1b[2;37m[ok]\x1b[0m \x1b[10;1H\x1b[2K"
        b"\x1b[48;5;236;38;5;255m bar \x1b[0m\r\n"
    )
    with open(os.path.join(vt_dir, "csi.bin"), "wb") as f:
        f.write(csi_line * 6500)

    # 5. images.bin (APC Kitty graphics chunks)
    payload = b"A" * 4096
    img_seq = b"\x1b_Ga=T,f=32,s=1,v=1;" + payload + b"\x1b\\"
    with open(os.path.join(vt_dir, "images.bin"), "wb") as f:
        f.write(img_seq * 256)

    # 6. long_escape_codes.bin (long OSC title / hyperlink sequences)
    osc = b"\x1b]8;;https://example.com/" + (b"segment/" * 64) + b"\x07link\x1b]8;;\x07\r\n"
    with open(os.path.join(vt_dir, "long_escape_codes.bin"), "wb") as f:
        f.write(osc * 2000)


def run_bench(bin_path, home, args, timeout=180):
    env = os.environ.copy()
    env["HOME"] = home
    env["DIRI_TELEMETRY"] = "0"
    env["DO_NOT_TRACK"] = "1"
    proc = subprocess.run([bin_path, "--bench", *args], env=env, capture_output=True, text=True, timeout=timeout)
    return parse_json_lines(proc.stdout), proc.stderr


def run_suite(a):
    work = os.path.abspath(a.work)
    home = os.path.join(work, "home")
    arena = os.path.join(work, "arena")
    states = os.path.join(work, "states")
    vt_dir = os.path.join(work, "vt")
    bin_path = os.path.abspath(a.bin)

    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(home, exist_ok=True)
    os.makedirs(arena, exist_ok=True)
    subprocess.run([sys.executable, os.path.join(HERE, "make_states.py"), states, arena], check=True)
    giant_state = os.path.join(states, "giant_reply.json")
    make_giant_reply_state(giant_state, arena)
    make_vt_payloads(vt_dir)

    want = set(a.cases.split(","))
    results = {"meta": {"bin": bin_path, "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S")}}

    if "startup" in want:
        print("==> startup (5 reps)", flush=True)
        reps = []
        for _ in range(5):
            rows, _ = run_bench(bin_path, home, ["startup", "--state", os.path.join(states, "seeded.json")])
            if rows:
                reps.append(rows[0])
        if reps:
            med = lambda k: sorted(r[k] for r in reps if k in r)[len(reps) // 2]
            results["startup"] = {
                "ready_ms_p50": round(med("ready_ms"), 2),
                "app_init_ms_p50": round(med("app_init_ms"), 2),
                "first_frame_ms_p50": round(med("first_frame_ms"), 2),
                "first_frame_ms_min": round(min(r["first_frame_ms"] for r in reps if "first_frame_ms" in r), 2),
                "footprint_mb_p50": round(med("footprint_mb"), 1),
            }
            print(" ", results["startup"], flush=True)

    if "long_msgs" in want:
        print("==> long_msgs (2,000 short messages)", flush=True)
        rows, _ = run_bench(bin_path, home, ["long", "--state", os.path.join(states, "long.json")])
        if rows:
            results["long_msgs"] = rows[0]
            print(" ", results["long_msgs"], flush=True)

    if "giant_reply" in want:
        print("==> giant_reply (1x 2,000-line markdown reply, ADEMark A11 shape)", flush=True)
        rows, _ = run_bench(bin_path, home, ["long", "--state", giant_state])
        if rows:
            results["giant_reply"] = rows[0]
            print(" ", results["giant_reply"], flush=True)

    if "typing" in want:
        print("==> typing (5 streams active)", flush=True)
        rows, _ = run_bench(bin_path, home, ["typing", "--state", os.path.join(states, "streams.json")])
        if rows:
            results["typing"] = rows[0]
            print(" ", results["typing"], flush=True)

    if "idle" in want:
        print("==> idle", flush=True)
        rows, _ = run_bench(bin_path, home, ["idle", "--state", os.path.join(states, "seeded.json")])
        if rows:
            results["idle"] = rows[0]
            print(" ", results["idle"], flush=True)

    if "memory" in want:
        print("==> memory (5 & 20 threads)", flush=True)
        r5, _ = run_bench(bin_path, home, ["memory", "--state", os.path.join(states, "seeded.json")])
        r20, _ = run_bench(bin_path, home, ["memory", "--state", os.path.join(states, "scale20.json")])
        results["memory"] = {"threads_5": r5[0] if r5 else None, "threads_20": r20[0] if r20 else None}
        print(" ", results["memory"], flush=True)

    if "firstword" in want:
        print("==> firstword (fake + real Claude CLI, headless)", flush=True)
        fw = {}
        for mode in ("fake", "real"):
            if mode == "real" and not shutil.which("claude"):
                continue
            proc = subprocess.run(
                [os.path.join(HERE, "firstword.sh"), bin_path, f"/tmp/diri-bgfw-{os.getpid()}-{mode}", mode],
                capture_output=True, text=True, timeout=180,
            )
            shutil.rmtree(f"/tmp/diri-bgfw-{os.getpid()}-{mode}", ignore_errors=True)
            rows = parse_json_lines(proc.stdout)
            if rows:
                fw[mode] = rows[0]
        results["firstword"] = fw
        print(" ", results["firstword"], flush=True)

    if "vt" in want:
        print("==> vt (6 terminal parser workloads)", flush=True)
        rows, _ = run_bench(bin_path, home, ["vt", "--dir", vt_dir], timeout=240)
        results["vt"] = {r["workload"]: r for r in rows if "workload" in r}
        for name, r in results["vt"].items():
            print(f"  {name:18s} p50={r.get('mb_s_p50')} MB/s (min={r.get('mb_s_min')}, max={r.get('mb_s_max')})", flush=True)

    if "window" in want:
        print("==> window (real Metal window strictly behind all windows, zero focus)", flush=True)
        win_out = f"/tmp/diri-bgwin-{os.getpid()}"
        win_work = f"/tmp/diri-bgwin-run-{os.getpid()}"
        try:
            app_path = subprocess.check_output(
                [os.path.join(HERE, "window_app.sh"), win_out], text=True
            ).strip().splitlines()[-1]
            proc = subprocess.run(
                [
                    sys.executable, os.path.join(HERE, "window.py"),
                    "--app", app_path, "--work", win_work, "--arena", arena,
                    "--state", os.path.join(states, "seeded.json"),
                    "--cases", "start,rest", "--no-front",
                ],
                capture_output=True, text=True, timeout=180,
            )
            results["window_raw"] = proc.stdout.strip().splitlines()
            for line in results["window_raw"]:
                print(" ", line, flush=True)
        finally:
            shutil.rmtree(win_out, ignore_errors=True)
            shutil.rmtree(win_work, ignore_errors=True)

    if a.out:
        with open(a.out, "w") as f:
            json.dump(results, f, indent=2)
        print(f"\nWrote {a.out}")
    return results


def flatten(d, prefix=""):
    out = {}
    if isinstance(d, dict):
        for k, v in d.items():
            if k == "meta":
                continue
            p = f"{prefix}.{k}" if prefix else k
            if isinstance(v, (int, float)):
                out[p] = v
            elif isinstance(v, dict):
                out.update(flatten(v, p))
    return out


def diff_results(before_path, after_path):
    b = flatten(json.load(open(before_path)))
    a = flatten(json.load(open(after_path)))
    keys = sorted(set(b) & set(a))
    print(f"{'Metric':<45} {'Before':>10} {'After':>10} {'Delta':>12}")
    print("-" * 81)
    for k in keys:
        bv, av = b[k], a[k]
        if bv == av:
            continue
        pct = ((av - bv) / bv * 100.0) if bv != 0 else 0.0
        print(f"{k:<45} {bv:>10.2f} {av:>10.2f} {pct:>+10.1f}%")


# Calibrated frontier performance budgets (arm64 --release) for `--assert-budgets`.
# Each entry is (op, threshold): "<=" means lower is better, ">=" means higher is better.
DEFAULT_BUDGETS = {
    "startup.first_frame_ms_p50": ("<=", 11.0),
    "startup.footprint_mb_p50": ("<=", 15.5),
    "long_msgs.open_first_frame_p50_ms": ("<=", 4.5),
    "long_msgs.scroll_p95_ms": ("<=", 0.50),
    "long_msgs.scroll_over_8ms": ("<=", 0.0),
    "long_msgs.footprint_mb": ("<=", 28.0),
    "giant_reply.open_first_frame_p50_ms": ("<=", 0.50),
    "giant_reply.scroll_p95_ms": ("<=", 0.40),
    "giant_reply.scroll_over_8ms": ("<=", 0.0),
    "giant_reply.footprint_mb": ("<=", 21.0),
    "typing.key_frame_p95_ms": ("<=", 0.50),
    "typing.stream_frame_p99_ms": ("<=", 0.50),
    "typing.footprint_mb": ("<=", 18.0),
    "idle.frames_wanting_more": ("<=", 0.0),
    "memory.threads_5.footprint_mb": ("<=", 16.0),
    "memory.threads_20.footprint_mb": ("<=", 17.0),
    "vt.ascii.mb_s_p50": (">=", 1100.0),
    "vt.unicode.mb_s_p50": (">=", 650.0),
    "vt.unique_unicode.mb_s_p50": (">=", 950.0),
    "vt.csi.mb_s_p50": (">=", 500.0),
    "vt.images.mb_s_p50": (">=", 20000.0),
    "vt.long_escape_codes.mb_s_p50": (">=", 3500.0),
    "firstword.fake.first_word_p50_ms": ("<=", 20.0),
    "firstword.real.first_word_p50_ms": ("<=", 220.0),
}


# Relaxed thresholds calibrated to GitHub's virtualized `macos-15` runner (`--ci`):
# preserves exact 0-drop / 0-wake invariants and tight RAM caps while giving ~30%
# headroom for shared M1 VM timing and single-core VT throughput.
# Other VMs on the same host only ever add time, so a start counts by its best run, not its median:
# the median read 15 to 89 ms for one build, and failed a third of all runs.
CI_BUDGET_OVERRIDES = {
    "startup.first_frame_ms_p50": None,
    "startup.first_frame_ms_min": ("<=", 25.0),
    "startup.footprint_mb_p50": ("<=", 20.0),
    "long_msgs.open_first_frame_p50_ms": ("<=", 15.0),
    "long_msgs.scroll_p95_ms": ("<=", 2.00),
    "long_msgs.footprint_mb": ("<=", 32.0),
    "giant_reply.open_first_frame_p50_ms": ("<=", 1.50),
    "giant_reply.scroll_p95_ms": ("<=", 1.50),
    "giant_reply.footprint_mb": ("<=", 26.0),
    "typing.key_frame_p95_ms": ("<=", 1.80),
    "typing.stream_frame_p99_ms": ("<=", 1.80),
    "typing.footprint_mb": ("<=", 22.0),
    "memory.threads_5.footprint_mb": ("<=", 20.0),
    "memory.threads_20.footprint_mb": ("<=", 22.0),
    "vt.ascii.mb_s_p50": (">=", 450.0),
    "vt.unicode.mb_s_p50": (">=", 200.0),
    "vt.unique_unicode.mb_s_p50": (">=", 280.0),
    "vt.csi.mb_s_p50": (">=", 170.0),
    "vt.images.mb_s_p50": (">=", 8000.0),
    "vt.long_escape_codes.mb_s_p50": (">=", 1300.0),
}

# The Linux and Windows runners have no graphics card, so their driver draws in software: the first
# frame and the footprint hold that driver too. Same headroom as above over what they measured.
PLATFORM_CI_OVERRIDES = {
    "linux": {
        "startup.first_frame_ms_min": ("<=", 45.0),
        # 50.0 until the OS skins (#1742, #1764, #1766): their code and tables add ~0.3 MB at launch after
        # #1770 moved their shader out of the default GL program; before that it sat at 49.6-50.0 already.
        "startup.footprint_mb_p50": ("<=", 50.5),
        "long_msgs.footprint_mb": ("<=", 56.0),
        "giant_reply.footprint_mb": ("<=", 54.0),
        "typing.footprint_mb": ("<=", 51.0),
        "memory.threads_5.footprint_mb": ("<=", 51.0),
        "memory.threads_20.footprint_mb": ("<=", 52.0),
    },
    "win32": {
        "startup.first_frame_ms_min": ("<=", 75.0),
        "startup.footprint_mb_p50": ("<=", 43.0),
        "long_msgs.open_first_frame_p50_ms": ("<=", 20.0),
        "long_msgs.footprint_mb": ("<=", 45.0),
        "giant_reply.footprint_mb": ("<=", 44.0),
        "typing.footprint_mb": ("<=", 43.0),
        "memory.threads_5.footprint_mb": ("<=", 43.0),
        "memory.threads_20.footprint_mb": ("<=", 44.0),
    },
}


def check_budgets(results, budgets_path=None, ci=False):
    budgets = dict(DEFAULT_BUDGETS)
    if ci:
        budgets.update(CI_BUDGET_OVERRIDES)
        budgets.update(PLATFORM_CI_OVERRIDES.get(sys.platform, {}))
    if budgets_path:
        custom = json.load(open(budgets_path))
        for k, v in custom.items():
            budgets[k] = (v[0], float(v[1]))
    flat = flatten(results)
    failures = []
    checked = 0
    print(f"\n{'Budget Metric':<45} {'Actual':>10} {'Limit':>12} {'Status':>8}")
    print("-" * 79)
    for k, budget in sorted(budgets.items()):
        if k not in flat or budget is None:
            continue
        op, limit = budget
        checked += 1
        val = float(flat[k])
        ok = (val <= limit) if op == "<=" else (val >= limit)
        status = "PASS" if ok else "FAIL"
        print(f"{k:<45} {val:>10.2f} {op + ' ' + f'{limit:.2f}':>12} {status:>8}")
        if not ok:
            failures.append((k, val, op, limit))
    print(f"\nBudget check: {checked - len(failures)}/{checked} passed")
    return failures


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", help="Path to diri-odin binary (e.g. ./build/diri-odin)")
    ap.add_argument("--work", default="/tmp/diri-bg-perf", help="Scratch work directory")
    ap.add_argument(
        "--cases",
        default="startup,long_msgs,giant_reply,typing,idle,memory,firstword,vt",
        help="Comma-separated cases (add 'window' for background Metal window rest/start)",
    )
    ap.add_argument("--out", help="Write JSON results to path")
    ap.add_argument("--diff", nargs=2, metavar=("BEFORE", "AFTER"), help="Compare two JSON outputs")
    ap.add_argument("--assert-budgets", action="store_true", help="Fail non-zero if any measured metric breaches its budget")
    ap.add_argument("--ci", action="store_true", help="Use virtualized CI-runner budget overrides with --assert-budgets")
    ap.add_argument("--budgets", help="Optional JSON file overriding DEFAULT_BUDGETS ({metric: [op, limit]})")
    a = ap.parse_args()
    if a.diff:
        diff_results(a.diff[0], a.diff[1])
        return
    if not a.bin:
        ap.error("--bin is required unless --diff is used")
    results = run_suite(a)
    if a.assert_budgets:
        failures = check_budgets(results, a.budgets, ci=a.ci)
        silent = [c for c in a.cases.split(",") if not any(k.startswith(c + ".") for k in flatten(results))]
        if silent:
            sys.exit(f"measured nothing: {', '.join(silent)}")
        # A slower build is slower every time; a busy runner is not. Only what fails three times in a row
        # fails. An idle app that asks for frames has no such excuse.
        for _ in range(2 if a.ci else 0):
            if not failures or any(k.startswith("idle.") for k, *_ in failures):
                break
            missed = {k for k, *_ in failures}
            print(f"\nMeasuring again: {', '.join(sorted(missed))}", flush=True)
            time.sleep(5)
            # Startup first, as in the whole run: the first process in a fresh folder compiles the software
            # driver's shaders, which alone takes it from 48 to 77 MB on Linux. Later ones read them back.
            a.cases = ",".join(["startup"] + sorted({k.split(".")[0] for k in missed} - {"startup"}))
            results = run_suite(a)
            failures = [f for f in check_budgets(results, a.budgets, ci=True) if f[0] in missed]
            failures += [(k, "not measured", "", "") for k in missed - set(flatten(results))]
        if failures:
            sys.exit(1)


if __name__ == "__main__":
    main()
