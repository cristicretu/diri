#!/usr/bin/env python3
"""Summarize Diri Odin frame-drop logs (~/.diri-odin/perf/frames-*.jsonl).

  scripts/perf_report.py                 # today's log
  scripts/perf_report.py --all           # every day on disk
  scripts/perf_report.py path/to/log.jsonl --top 20

Prints drop rate per 10 s window, where drops happen (view, trigger, dominant phase), the
worst frames, and a ready-to-run headless replay command for each that has a snapshot.
"""
import collections
import glob
import json
import os
import sys

APP = "/Applications/Diri Odin.app/Contents/MacOS/diri-odin"
PERF = os.path.expanduser("~/.diri-odin/perf")


def load(paths):
    for p in paths:
        with open(p, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    r = json.loads(line)
                except ValueError:
                    continue
                r["_log"] = p
                yield r


def dominant_phase(r):
    ph = r.get("phases") or {}
    if not ph:
        return "?"
    name, ms = max(ph.items(), key=lambda kv: kv[1])
    # Native-side causes the Odin phases can't see.
    if r.get("wait_ms", 0) > ms:
        return "drawable_wait"
    if r.get("app_ms", 0) < r.get("cpu_ms", 0) * 0.5 and r.get("encode_ms", 0) > ms:
        return "encode"
    if r.get("missed", 0) > 0 and r.get("cpu_ms", 0) < r.get("budget_ms", 8.33):
        return "scheduling"  # cheap frame still missed vsync: main thread busy elsewhere
    return name


def main(argv):
    top = 12
    paths = []
    all_days = False
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--top":
            top = int(argv[i + 1]); i += 1
        elif a == "--all":
            all_days = True
        else:
            paths.append(a)
        i += 1
    if not paths:
        files = sorted(glob.glob(os.path.join(PERF, "frames-*.jsonl")))
        paths = files if all_days else files[-1:]
    if not paths:
        print("no perf logs yet in", PERF)
        return 1

    recs = list(load(paths))
    summaries = [r for r in recs if r.get("kind") == "summary"]
    frames = [r for r in recs if r.get("kind") in ("drop", "slow")]
    drops = [r for r in frames if r.get("kind") == "drop"]

    print(f"logs: {', '.join(os.path.basename(p) for p in paths)}")
    if summaries:
        tot = sum(s["frames"] for s in summaries)
        cont = sum(s["continuous"] for s in summaries)
        dr = sum(s["drops"] for s in summaries)
        missed = sum(s["missed_vsyncs"] for s in summaries)
        p95s = sorted(s["work_p95"] for s in summaries)
        print(f"frames {tot}  (in motion {cont})  drops {dr}  missed vsyncs {missed}  "
              f"drop rate {100.0 * dr / max(1, cont):.2f}% of motion frames")
        print(f"cpu p95 per window: median {p95s[len(p95s) // 2]:.2f} ms, worst {p95s[-1]:.2f} ms  "
              f"(headroom ~{1000 / max(0.01, p95s[len(p95s) // 2]):.0f} fps)")
    # One skipped refresh around a frame that did little: counted in the summaries, not recorded.
    light = sum(s.get("light", 0) for s in summaries)
    print(f"logged drop records {len(drops)}, slow records {len(frames) - len(drops)}"
          + (f", counted only {light}" if light else ""))

    def table(title, key, counted=None):
        c = collections.Counter(key(r) for r in frames)
        for s in summaries:
            c.update(counted(s) if counted else {})
        if c:
            print(f"\n{title}:")
            for k, n in c.most_common(10):
                print(f"  {n:6d}  {k}")

    table("by view", lambda r: r.get("view", "?") + (" +overlay" if r.get("overlay") else ""),
          lambda s: s.get("light_views", {}))
    table("by trigger", lambda r: r.get("trigger", "?"), lambda s: s.get("light_triggers", {}))
    table("by dominant cost", dominant_phase, lambda s: {"one skipped refresh, light frame": s["light"]} if "light" in s else {})

    worst = sorted(frames, key=lambda r: max(r.get("interval_ms", 0) if r.get("missed", 0) else 0, r.get("cpu_ms", 0)), reverse=True)[:top]
    if worst:
        print(f"\nworst {len(worst)}:")
    for r in worst:
        ph = r.get("phases") or {}
        hot = ", ".join(f"{k} {v:.1f}" for k, v in sorted(ph.items(), key=lambda kv: -kv[1])[:3])
        print(f"  {r['t']}  {r['kind']:4s} serial {r['serial']}  interval {r.get('interval_ms', 0):.1f} ms  "
              f"missed {r.get('missed', 0)}  cpu {r.get('cpu_ms', 0):.2f}  wait {r.get('wait_ms', 0):.2f}  "
              f"gpu {r.get('gpu_ms', 0):.2f}  [{r.get('view')}] {hot}")
        snap = r.get("snapshot")
        if snap and os.path.exists(os.path.join(os.path.dirname(r["_log"]), snap)):
            print(f"      replay: '{APP}' --perf-replay '{r['_log']}' --serial {r['serial']} --png /tmp/frame-{r['serial']}.png")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
