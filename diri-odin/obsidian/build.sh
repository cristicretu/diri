#!/usr/bin/env bash
# Builds the local Obsidian vault MCP helper (`diri-obsidian`) into
# ../build/obsidian/diri-obsidian (pure Go stdlib, CGO_ENABLED=0).
set -euo pipefail

cd "$(dirname "$0")"
mkdir -p ../build/obsidian

if ! command -v go >/dev/null 2>&1; then
    echo "warning: go not found, skipping diri-obsidian build" >&2
    exit 0
fi

host_os="$(uname -s)"
if [[ "${host_os}" == "Darwin" ]]; then
    archs="${DIRI_ARCHS:-$(uname -m)}"
    slices=()
    for a in ${archs}; do
        goarch="arm64"
        [[ "${a}" == "x86_64" ]] && goarch="amd64"
        mkdir -p "build/${a}"
        CGO_ENABLED=0 GOOS=darwin GOARCH="${goarch}" go build -trimpath -ldflags="-s -w" -o "build/${a}/diri-obsidian" .
        slices+=("build/${a}/diri-obsidian")
    done
    rm -f ../build/obsidian/diri-obsidian
    if [[ "${#slices[@]}" -eq 1 ]]; then
        cp "${slices[0]}" ../build/obsidian/diri-obsidian
    else
        lipo -create "${slices[@]}" -output ../build/obsidian/diri-obsidian
    fi
    chmod 755 ../build/obsidian/diri-obsidian
else
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o ../build/obsidian/diri-obsidian .
    chmod 755 ../build/obsidian/diri-obsidian
fi

size=$(du -h ../build/obsidian/diri-obsidian | awk '{print $1}')
echo "==> Built ../build/obsidian/diri-obsidian (${size})"
