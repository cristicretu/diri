#!/usr/bin/env bash
# Builds the local WhatsApp companion-device MCP helper (`diri-whatsapp`) into
# ../build/whatsapp/diri-whatsapp (pure Go, CGO_ENABLED=0).
set -euo pipefail

cd "$(dirname "$0")"
mkdir -p ../build/whatsapp

if ! command -v go >/dev/null 2>&1; then
    echo "warning: go not found, skipping diri-whatsapp build" >&2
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
        CGO_ENABLED=0 GOOS=darwin GOARCH="${goarch}" go build -trimpath -ldflags="-s -w" -o "build/${a}/diri-whatsapp" .
        slices+=("build/${a}/diri-whatsapp")
    done
    rm -f ../build/whatsapp/diri-whatsapp
    if [[ "${#slices[@]}" -eq 1 ]]; then
        cp "${slices[0]}" ../build/whatsapp/diri-whatsapp
    else
        lipo -create "${slices[@]}" -output ../build/whatsapp/diri-whatsapp
    fi
    chmod 755 ../build/whatsapp/diri-whatsapp
else
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o ../build/whatsapp/diri-whatsapp .
    chmod 755 ../build/whatsapp/diri-whatsapp
fi

size=$(du -h ../build/whatsapp/diri-whatsapp | awk '{print $1}')
echo "==> Built ../build/whatsapp/diri-whatsapp (${size})"
