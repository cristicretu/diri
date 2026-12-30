#!/usr/bin/env bash
# Builds the local Telegram MTProto MCP helper (`diri-telegram`) into
# ../build/telegram/diri-telegram (pure Go, CGO_ENABLED=0).
set -euo pipefail

cd "$(dirname "$0")"
mkdir -p ../build/telegram

if ! command -v go >/dev/null 2>&1; then
    echo "warning: go not found, skipping diri-telegram build" >&2
    exit 0
fi

ldflags="-s -w"
if [[ -n "${DIRI_TELEGRAM_DEFAULT_API_ID:-}" ]]; then
    ldflags+=" -X main.defaultAPIID=${DIRI_TELEGRAM_DEFAULT_API_ID}"
fi
if [[ -n "${DIRI_TELEGRAM_DEFAULT_API_HASH:-}" ]]; then
    ldflags+=" -X main.defaultAPIHash=${DIRI_TELEGRAM_DEFAULT_API_HASH}"
fi

host_os="$(uname -s)"
if [[ "${host_os}" == "Darwin" ]]; then
    archs="${DIRI_ARCHS:-$(uname -m)}"
    slices=()
    for a in ${archs}; do
        goarch="arm64"
        [[ "${a}" == "x86_64" ]] && goarch="amd64"
        mkdir -p "build/${a}"
        CGO_ENABLED=0 GOOS=darwin GOARCH="${goarch}" go build -trimpath -ldflags="${ldflags}" -o "build/${a}/diri-telegram" .
        slices+=("build/${a}/diri-telegram")
    done
    rm -f ../build/telegram/diri-telegram
    if [[ "${#slices[@]}" -eq 1 ]]; then
        cp "${slices[0]}" ../build/telegram/diri-telegram
    else
        lipo -create "${slices[@]}" -output ../build/telegram/diri-telegram
    fi
    chmod 755 ../build/telegram/diri-telegram
else
    CGO_ENABLED=0 go build -trimpath -ldflags="${ldflags}" -o ../build/telegram/diri-telegram .
    chmod 755 ../build/telegram/diri-telegram
fi

size=$(du -h ../build/telegram/diri-telegram | awk '{print $1}')
echo "==> Built ../build/telegram/diri-telegram (${size})"
