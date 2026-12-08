#!/usr/bin/env python3
"""exec -> first composed frame, headless (`--bench startup`), N runs; prints medians.
usage: startup.py <diri-odin binary> <state.json> <home dir> [runs]"""
import json, statistics, subprocess, sys, time
b, state, home = sys.argv[1:4]
runs = int(sys.argv[4]) if len(sys.argv) > 4 else 10
rows = []
for _ in range(runs):
    t = time.perf_counter()
    out = subprocess.run([b, "--bench", "startup", "--state", state], env={"HOME": home, "PATH": "/usr/bin:/bin"}, capture_output=True, text=True).stdout
    wall = (time.perf_counter() - t) * 1000
    r = json.loads(out.strip().splitlines()[-1])
    # exec -> constructor = wall - (process runtime after constructor); process exits right after printing
    r["exec_to_ctor_ms"] = wall - r["ready_ms"]
    r["wall_ms"] = wall
    rows.append(r)
keys = ["wall_ms", "exec_to_ctor_ms", "t_main_ms", "app_init_ms", "state_load_ms", "metal_ms", "first_frame_ms", "ready_ms", "footprint_mb"]
print(json.dumps({"case": "startup", "runs": runs, **{k + "_p50": round(statistics.median(r[k] for r in rows), 2) for k in keys}}))
