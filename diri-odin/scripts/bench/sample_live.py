#!/usr/bin/env python3
"""Samples CPU and memory of running app processes, read-only (ADEMark A5/A6 style).

usage: sample_live.py <seconds> <label>=<pid>[,<pid>...] ...
CPU = delta of user+sys time over the window, as % of one core (ps cputime).
Memory = phys_footprint from `footprint -p` at the end of the window, summed per label.
"""
import re, subprocess, sys, time


def cputime(pid):
    out = subprocess.run(["ps", "-o", "time=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    if not out:
        return None
    parts = out.replace("-", ":").split(":")
    secs = 0.0
    for p in parts:
        secs = secs * 60 + float(p)
    return secs


def footprint_mb(pid):
    out = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True).stdout
    m = re.search(r"Footprint:\s*([\d.]+)\s*(KB|MB|GB)", out)
    if not m:
        return None
    v = float(m.group(1))
    return v / 1024 if m.group(2) == "KB" else v * 1024 if m.group(2) == "GB" else v


secs = float(sys.argv[1])
groups = {}
for arg in sys.argv[2:]:
    label, pids = arg.split("=", 1)
    groups[label] = [int(p) for p in pids.split(",") if p]
start = {l: [cputime(p) for p in ps] for l, ps in groups.items()}
t0 = time.time()
time.sleep(secs)
wall = time.time() - t0
for label, pids in groups.items():
    end = [cputime(p) for p in pids]
    cpu = sum((e - s) for s, e in zip(start[label], end) if s is not None and e is not None)
    mem = sum(m for m in (footprint_mb(p) for p in pids) if m is not None)
    print(f'{{"label":"{label}","pids":{len(pids)},"window_s":{wall:.0f},"cpu_pct":{100 * cpu / wall:.2f},"footprint_mb":{mem:.1f}}}')
