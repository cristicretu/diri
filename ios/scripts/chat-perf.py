#!/usr/bin/env python3
"""Sums up what the app logged under `-perfLog YES` during ChatScrollTests.

    scripts/chat-perf.py <simulator udid> [--last 15m]

For each phase the test marked (fling, stream, earlier) it prints how long the
chat's sync() and layout passes took, and how many frames came late: more
than 1.5 frame intervals after the one before, at 60 Hz in the simulator.
Scroll frames are those while the chat is dragged or gliding.
"""

import argparse
import json
import statistics
import subprocess


def entries(udid, last):
    out = subprocess.run(
        ["xcrun", "simctl", "spawn", udid, "log", "show", "--last", last, "--style", "ndjson",
         "--predicate", 'subsystem == "dev.dirijor.perf"'],
        check=True, capture_output=True, text=True).stdout
    for line in out.splitlines():
        try:
            item = json.loads(line)
        except ValueError:
            continue
        if "eventMessage" in item:
            yield item["eventMessage"]


def summary(values):
    if not values:
        return "n=0"
    ordered = sorted(values)
    pick = lambda q: ordered[min(len(ordered) - 1, int(q * len(ordered)))]
    return (f"n={len(values)} total={sum(values):.1f}ms p50={statistics.median(values):.2f} "
            f"p95={pick(0.95):.2f} max={ordered[-1]:.2f}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("udid")
    parser.add_argument("--last", default="15m")
    options = parser.parse_args()
    phases, current = {}, None
    for message in entries(options.udid, options.last):
        words = message.split()
        if words[0] == "mark":
            name, edge = words[1].rsplit("-", 1)
            # A phase run twice keeps the last run.
            if edge == "start":
                current = name
                phases[name] = {}
            else:
                current = None
            continue
        if current and len(words) == 2:
            phases[current].setdefault(words[0], []).append(float(words[1]))
    for name, samples in phases.items():
        print(f"== {name}")
        for kind in ("sync", "layout", "tile"):
            print(f"  {kind:7} {summary(samples.get(kind, []))}")
        for kind in ("scroll-frame", "frame"):
            frames = samples.get(kind, [])
            if frames:
                late = [f for f in frames if f > 16.67 * 1.5]
                print(f"  {kind}s n={len(frames)} late={len(late)} ({100 * len(late) / len(frames):.1f}%) "
                      f"late-time={sum(f - 16.67 for f in late):.0f}ms worst={max(frames):.0f}ms")
        print(f"  earlier-requests {len(samples.get('earlier', []))}")


if __name__ == "__main__":
    main()
