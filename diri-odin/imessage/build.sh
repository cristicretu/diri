#!/usr/bin/env bash
# Builds the local macOS iMessage MCP helper (`diri-imessage`) into
# ../build/imessage/diri-imessage (pure Go, CGO_ENABLED=0).
set -euo pipefail

cd "$(dirname "$0")"

host_os="$(uname -s)"
if [[ "${host_os}" != "Darwin" ]]; then
    echo "note: diri-imessage is macOS-only, skipping on ${host_os}" >&2
    exit 0
fi

if ! command -v go >/dev/null 2>&1; then
    echo "warning: go not found, skipping diri-imessage build" >&2
    exit 0
fi

mkdir -p ../build/imessage

archs="${DIRI_ARCHS:-$(uname -m)}"
slices=()
for a in ${archs}; do
    goarch="arm64"
    [[ "${a}" == "x86_64" ]] && goarch="amd64"
    mkdir -p "build/${a}"
    CGO_ENABLED=0 GOOS=darwin GOARCH="${goarch}" go build -trimpath -ldflags="-s -w" -o "build/${a}/diri-imessage" .
    slices+=("build/${a}/diri-imessage")
done

rm -f ../build/imessage/diri-imessage
if [[ "${#slices[@]}" -eq 1 ]]; then
    cp "${slices[0]}" ../build/imessage/diri-imessage
else
    lipo -create "${slices[@]}" -output ../build/imessage/diri-imessage
fi
chmod 755 ../build/imessage/diri-imessage

size=$(du -h ../build/imessage/diri-imessage | awk '{print $1}')
echo "==> Built ../build/imessage/diri-imessage (${size})"
