#!/usr/bin/env bash
# Builds the diri-odin-host helper for every supported remote platform into build/host/:
#   diri-odin-host-darwin-arm64   native (also what the deterministic tests run)
#   diri-odin-host-linux-amd64    odin -target:linux_amd64 object + `zig cc` static musl link
#   diri-odin-host-linux-arm64    same for aarch64
#   manifest.tsv                  platform, build id, sha256, file (read by the app's bootstrap)
# The build id is a hash of the helper + protocol sources and of everything else that changes the
# bytes (compiler flags, deployment target, toolchain versions), so an unchanged helper keeps its id
# and hosts never re-upload it, and two different binaries never share an id (a host keeps one
# file per id; two Diri builds disagreeing on its bytes would replace each other's helper on every
# connect). Requires: odin, zig (brew install zig). Linux targets are skipped
# with a warning when zig is missing.
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/host
mkdir -p "$out"
flags="-o:size -source-code-locations:filename"
macos_min="-minimum-os-version:14.0"
zig_ver=$(command -v zig >/dev/null 2>&1 && zig version || echo none)
# Off macOS (the Linux and Windows packages) the build machine is in the id too: zig there may not
# give the same bytes as zig on a Mac, and one id must never name two different files.
host_os=$(uname -s)
build_id=$({ cat host/*.odin rproto/rproto.odin move/*.odin; echo "$flags $macos_min"; odin version | awk '{print $NF}'; echo "zig $zig_ver"; [[ "$host_os" == Darwin ]] || echo "built on $host_os"; } | shasum -a 256 | cut -c1-16)
# File names only in source locations: the same sources give the same bytes from any checkout, so
# two Diri builds with one build id never replace each other's helper on a host.
def="-define:BUILD_ID=${build_id} $flags"
manifest="$out/manifest.tsv.tmp"
: > "$manifest"

add() { # platform file
    local sha
    sha=$(shasum -a 256 "$out/$2" | cut -d' ' -f1)
    printf '%s\t%s\t%s\t%s\n' "$1" "$build_id" "$sha" "$2" >> "$manifest"
}

# The macOS helper needs Apple's linker, so only a Mac builds it. Linux and Windows copies of Diri
# then have no helper for macOS hosts, and connecting to one fails with a message saying so.
if [[ "$host_os" == Darwin ]]; then
    odin build host $def $macos_min -out:"$out/diri-odin-host-darwin-arm64"
    add darwin-arm64 diri-odin-host-darwin-arm64
fi

if command -v zig >/dev/null 2>&1; then
    for pair in "amd64 x86_64" "arm64 aarch64"; do
        set -- $pair
        odin build host $def -target:linux_$1 -build-mode:obj -out:"$out/host-linux-$1.o"
        zig cc -target "$2-linux-musl" -static -s -o "$out/diri-odin-host-linux-$1" "$out/host-linux-$1.o"
        rm -f "$out/host-linux-$1.o"
        add "linux-$1" "diri-odin-host-linux-$1"
    done
else
    [[ "$host_os" == Darwin ]] || { echo "error: zig is required for the Linux helpers" >&2; exit 1; }
    echo "warning: zig not found, Linux helpers not built" >&2
fi
mv "$manifest" "$out/manifest.tsv"
echo "==> diri-odin-host ${build_id} -> $out"
