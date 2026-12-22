#!/usr/bin/env bash
# Runs damage_access_test.m against shims/ (after ./build.sh, which leaves the other objects).
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "${out}"' EXIT
fw=()
for f in Cocoa Carbon ApplicationServices CoreAudio CoreGraphics QuartzCore Metal ScreenCaptureKit \
    Vision ImageIO UniformTypeIdentifiers AVFoundation CoreMedia CoreVideo; do fw+=(-framework "${f}"); done
def=()
grep -q cua_damage_access shims/macos_cua_shim.m && def=(-DHAS_ACCESS_CACHE)
clang -O2 -mmacosx-version-min=14.0 -fobjc-arc "${def[@]+"${def[@]}"}" tests/damage_access_test.m \
    build/macos_cua_{skylight,overlay,rim,recorder}.o build/sim_cua_shim.o build/llama_cua_shim.o \
    "${fw[@]}" -o "${out}/t"
"${out}/t"
