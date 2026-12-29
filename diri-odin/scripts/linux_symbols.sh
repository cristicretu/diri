#!/usr/bin/env bash
# dsym.sh for Linux: keeps a release executable's debug symbols and takes them out of what ships.
#
#   build/symbols/<UUID>/diri-odin.debug   every release build
#
# The UUID is the first 16 bytes of the executable's build id, written as a Mac's is (plat_crash.c does
# the same), so a crash report's "uuid" finds the symbols: scripts/symbolicate.sh <report>.
#
# usage: scripts/linux_symbols.sh <executable>      (built with -debug)
set -euo pipefail
cd "$(dirname "$0")/.."
bin="${1:?usage: linux_symbols.sh <executable>}"

id="$(readelf -n "$bin" | sed -n 's/.*Build ID: *//p' | tr a-f A-F)"
[[ "$id" =~ ^[0-9A-F]{32,}$ ]] || { echo "linux_symbols.sh: no build id in $bin" >&2; exit 1; }
readelf -SW "$bin" | grep -q ' \.debug_line ' || { echo "linux_symbols.sh: $bin has no line tables; build with -debug" >&2; exit 1; }
dest="build/symbols/${id:0:8}-${id:8:4}-${id:12:4}-${id:16:4}-${id:20:12}"
rm -rf "$dest"
mkdir -p "$dest"
objcopy --only-keep-debug --compress-debug-sections=zlib "$bin" "$dest/diri-odin.debug"
strip "$bin"
echo "==> Symbols in $dest"
