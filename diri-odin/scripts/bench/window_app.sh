#!/usr/bin/env bash
# Builds "Diri Bench.app": the real app plus src/window_bench.inc.m, which drives its window and times
# every frame by when the display showed it. Own bundle id, never activates, no Dock icon. Run it
# with scripts/bench/window.py, which gives it its own home, daemon and fake model API.
#
#   scripts/bench/window_app.sh <out dir> [source dir]   a source dir measures another checkout
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$1"; src="${2:-$(pwd)}"
tree="${out}/tree"; app="${out}/Diri Bench.app"
mkdir -p "${tree}" "${app}/Contents/MacOS" "${app}/Contents/Resources"
# A copy of the sources: the bench's platform library must not end up in the real build.
rsync -a --delete --exclude platform_macos.a --exclude /build --exclude /dist --exclude /cua/build --exclude node_modules "${src}/" "${tree}/"
mkdir -p "${tree}/build"
sed -i '' 's/clang -O2 -g/clang -DDIRI_WINDOW_BENCH -O2 -g/' "${tree}/build.sh"
(cd "${tree}" && DIRI_PLATFORM_ONLY=1 ./build.sh >build/log 2>&1 || true)
test -f "${tree}/src/platform_macos.a" || { tail -20 "${tree}/build/log"; exit 1; }
odin build "${tree}/src" -o:speed -debug -define:DIRI_RELEASE=false -define:DIRI_BUILD_TAG=bench -define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144 -minimum-os-version:14.0 \
    "-out:${app}/Contents/MacOS/diri-odin" \
    -extra-linker-flags:"-framework Cocoa -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework WebKit -framework Speech -framework AVFoundation -framework ImageIO -framework CoreMedia -framework CoreVideo -framework AVKit -lsqlite3" >"${tree}/build/odin.log" 2>&1 || { grep -A5 Error "${tree}/build/odin.log"; exit 1; }
cat > "${app}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>diri-odin</string>
    <key>CFBundleIdentifier</key><string>com.diri.odin.bench</string>
    <key>CFBundleName</key><string>Diri Bench</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "${app}" >/dev/null 2>&1
echo "${app}"
