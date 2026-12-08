#!/usr/bin/env bash
# Builds Diri Onboarding: a separate program that imports Diri Odin's source package
# (../diri-odin/src) read-only for its renderer, themes, theme editor, fonts, icons and
# importers. Nothing under ../diri-odin is edited; the only file this script may create
# there is the gitignored platform archive (src/platform_macos.a) that Odin's foreign
# import resolves next to the package, built from the same .m/.c sources diri-odin uses.
#
#   ./build.sh            build/diri-onboarding (debug-ish, -o:minimal)
#   ./build.sh --app      also build/Diri Onboarding.app
#   ./build.sh --test     run the tests with a scratch HOME
set -euo pipefail

cd "$(dirname "$0")"
here="$(pwd)"
odin_src="$(cd ../diri-odin/src && pwd)"
mkdir -p build/obj

frameworks="-framework Cocoa -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework WebKit -framework Speech -framework AVFoundation -framework ImageIO -lsqlite3"

# ── Platform layer (same sources and flags as diri-odin/build.sh) ────────────
stale=0
[[ -f "${odin_src}/platform_macos.a" ]] || stale=1
for f in platform_macos.m sparkle_bridge.m browser_bridge.m voice_bridge.m events_bridge.m daemon_posix.c platform.h shader.metal; do
    if [[ -f "${odin_src}/platform_macos.a" && "${odin_src}/${f}" -nt "${odin_src}/platform_macos.a" ]]; then stale=1; fi
done
if [[ "${stale}" -eq 1 ]]; then
    obj="${here}/build/obj"
    # platform_macos.m includes the shader as build/shader_src.h relative to the .m file.
    hdr_dir="$(mktemp -d)"
    mkdir -p "${hdr_dir}/build" "${hdr_dir}/inc"
    xcrun -sdk macosx metal -O2 -c "${odin_src}/shader.metal" -o "${obj}/shader.air"
    xcrun -sdk macosx metallib "${obj}/shader.air" -o "${obj}/shader.metallib"
    python3 - "${obj}/shader.metallib" "${hdr_dir}/build/shader_src.h" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
hex_bytes = ", ".join(f"0x{b:02x}" for b in data)
open(sys.argv[2], "w").write(f"static const unsigned char DIRI_SHADER_METALLIB[] = {{{hex_bytes}}};\nstatic const unsigned int DIRI_SHADER_METALLIB_LEN = {len(data)};\n")
PY
    for m in platform_macos sparkle_bridge browser_bridge voice_bridge events_bridge; do
        clang -O2 -mmacosx-version-min=14.0 -fobjc-arc -I"${hdr_dir}/inc" -c "${odin_src}/${m}.m" -o "${obj}/${m}.o"
    done
    clang -O2 -mmacosx-version-min=14.0 -c "${odin_src}/daemon_posix.c" -o "${obj}/daemon_posix.o"
    rm -f "${obj}/platform_macos.a"
    ar rcs "${obj}/platform_macos.a" "${obj}"/platform_macos.o "${obj}"/sparkle_bridge.o "${obj}"/browser_bridge.o "${obj}"/voice_bridge.o "${obj}"/events_bridge.o "${obj}"/daemon_posix.o
    cp "${obj}/platform_macos.a" "${odin_src}/platform_macos.a"
    rm -rf "${hdr_dir}"
fi

# This program's own native bits (reduce motion, quit).
if [[ ! -f build/obj/native.a || src/native.m -nt build/obj/native.a ]]; then
    clang -O2 -mmacosx-version-min=14.0 -fobjc-arc -c src/native.m -o build/obj/native.o
    rm -f build/obj/native.a
    ar rcs build/obj/native.a build/obj/native.o
fi

opt="-o:minimal"
app=0
test=0
for arg in "$@"; do
    case "${arg}" in
        --app) opt="-o:speed"; app=1 ;;
        --test) test=1 ;;
    esac
done

if [[ "${test}" -eq 1 ]]; then
    scratch="$(cd "$(mktemp -d)" && pwd -P)"
    mkdir -p "${scratch}/home"
    HOME="${scratch}/home" odin test src -o:minimal -define:ODIN_TEST_THREADS=1 -minimum-os-version:14.0 \
        -out:"${here}/build/onboarding-tests" -extra-linker-flags:"${frameworks}"
    rm -rf "${scratch}"
    exit 0
fi

odin build src "${opt}" -minimum-os-version:14.0 -out:build/diri-onboarding -extra-linker-flags:"${frameworks}"

if [[ "${app}" -eq 1 ]]; then
    app_dir="build/Diri Onboarding.app"
    rm -rf "${app_dir}"
    mkdir -p "${app_dir}/Contents/MacOS" "${app_dir}/Contents/Resources"
    cp build/diri-onboarding "${app_dir}/Contents/MacOS/diri-onboarding"
    cat > "${app_dir}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDisplayName</key><string>Diri Onboarding</string>
    <key>CFBundleName</key><string>Diri Onboarding</string>
    <key>CFBundleExecutable</key><string>diri-onboarding</string>
    <key>CFBundleIdentifier</key><string>com.diri.onboarding</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
    codesign --force --deep --sign - "${app_dir}" >/dev/null 2>&1 || true
    echo "==> Built ${app_dir}"
else
    echo "==> Built build/diri-onboarding"
fi
