#!/usr/bin/env python3
"""Check that nothing Diri ships pulls in an unreviewed npm package.

The telemetry Worker, its CLI and the update mirror ship only first-party code.
Their devDependencies (wrangler, vitest, TypeScript) are build and test tooling
that is never distributed, so they are not inventoried; a runtime dependency
would be, and must be reviewed and listed in license-policy.json first.
"""

from __future__ import annotations

import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
POLICY_PATH = ROOT / "scripts" / "license-policy.json"


def main() -> int:
    policy = json.loads(POLICY_PATH.read_text())
    reviewed_runtime = {entry["name"].lower() for entry in policy.get("reviewed_npm", [])}
    reviewed_dev = {entry["name"].lower() for entry in policy.get("reviewed_dev_npm", [])}
    failures: list[str] = []
    manifests = sorted((ROOT / "telemetry").glob("*/package.json")) + [ROOT / "updates-mirror" / "package.json"]
    for manifest in manifests:
        data = json.loads(manifest.read_text())
        runtime = data.get("dependencies") or {}
        for name in sorted(runtime):
            if name.lower() not in reviewed_runtime:
                failures.append(
                    f"{manifest.relative_to(ROOT)} adds runtime npm dependency {name}; "
                    "review its license and add it to reviewed_npm in scripts/license-policy.json"
                )
        dev = data.get("devDependencies") or {}
        for name in sorted(dev):
            if name.lower() not in reviewed_dev:
                failures.append(
                    f"{manifest.relative_to(ROOT)} adds devDependency {name}; "
                    "build/test tooling is not distributed, but if promoted to runtime, "
                    "move it to reviewed_npm in scripts/license-policy.json"
                )
    if failures:
        print("dependency license policy failed:", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1
    print(f"dependency license policy passed: {len(manifests)} npm manifests")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
