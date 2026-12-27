#!/usr/bin/env bash
# Repository checks that need no Odin, Xcode or simulator: shell syntax, the
# release-feed tool and the dependency-license policy. The app's own builds and
# tests run per platform in diri-odin/ (see CONTRIBUTING.md).

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

case "${1:-}" in
    "") ;;
    -h|--help)
        echo "usage: ./scripts/check.sh"
        exit 0
        ;;
    *)
        echo "error: unknown option: $1" >&2
        echo "usage: ./scripts/check.sh" >&2
        exit 2
        ;;
esac

for tool in bash python3; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        echo "error: ${tool} is required; see CONTRIBUTING.md" >&2
        exit 1
    fi
done

echo "==> Shell syntax"
bash -n "${root}"/scripts/*.sh "${root}"/diri-odin/*.sh "${root}"/diri-odin/scripts/*.sh

echo "==> Release feeds and simulator setup"
python3 "${root}/diri-odin/scripts/test_appcast.py"
python3 "${root}/diri-odin/scripts/check_update_offer.py" --self-test
python3 "${root}/ios/scripts/test-prepare-simulator.py"

echo "==> Remote helper checksums"
"${root}/diri-odin/scripts/test_helper_manifest.sh"

echo "==> Dependency license policy"
python3 "${root}/scripts/check-licenses.py"

echo "All contributor checks passed."
