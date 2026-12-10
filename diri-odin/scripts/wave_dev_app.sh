#!/usr/bin/env bash
# Builds "Diri Wave Dev.app" into build/wavedev/: the welcome's closing wave, to try by hand.
#
#   scripts/wave_dev_app.sh          build it (stops the copy built before, if it runs)
#   scripts/wave_dev_app.sh stop     stop its background service
#   scripts/wave_dev_app.sh reset    stop it and start over with fresh made-up projects
#
# It opens on the welcome's last chapter. ⌘⇧A goes back there, Help > Welcome to Diri starts from the
# first one. Everything it keeps is in build/wavedev/home: the binary points HOME there itself, from
# where it lies, and refuses to run anywhere else (src/wave_dev.odin). No update feed.
set -euo pipefail
cd "$(dirname "$0")/.."

root="$(pwd)/build/wavedev"
app="${root}/Diri Wave Dev.app"
bin="${app}/Contents/MacOS/diri-wave-dev"
home="${root}/home"

stop() {
    pkill -f "^${bin}$" 2>/dev/null || true
    if [[ -x "${bin}" && -S "${home}/.diri-odin/daemon.sock" ]]; then "${bin}" --daemon-stop >/dev/null 2>&1 || true; fi
}

case "${1:-}" in
    stop) stop; exit 0 ;;
    reset) stop; rm -rf "${home}" ;;
    "") stop ;;
    *) echo "usage: $0 [stop|reset]" >&2; exit 2 ;;
esac

./build.sh # the platform library and shaders
rm -rf "${app}"
mkdir -p "${app}/Contents/MacOS" "${app}/Contents/Resources" "${home}/tmp"
odin build src -o:speed -define:DIRI_RELEASE=false -define:DIRI_WAVE_DEV=true -define:DIRI_BUILD_TAG=wavedev \
    -minimum-os-version:14.0 "-out:${bin}" \
    -extra-linker-flags:"-framework Cocoa -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework WebKit -framework Speech -framework AVFoundation -framework ImageIO -lsqlite3"
cp ../diri/assets/dev-Assets.car "${app}/Contents/Resources/Assets.car"
cp ../diri/assets/dev-icon.icns "${app}/Contents/Resources/AppIcon.icns"
cat > "${app}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleDisplayName</key><string>Diri Wave Dev</string>
    <key>CFBundleExecutable</key><string>diri-wave-dev</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>diri-dev</string>
    <key>CFBundleIdentifier</key><string>com.diri.odin.wavedev</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>Diri Wave Dev</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>DiriBuildLabel</key><string>wave dev</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>LSEnvironment</key>
    <dict>
        <key>HOME</key><string>${home}</string>
        <key>CFFIXED_USER_HOME</key><string>${home}</string>
        <key>TMPDIR</key><string>${home}/tmp</string>
    </dict>
</dict>
</plist>
PLIST
codesign --force --sign - "${app}" >/dev/null 2>&1
echo "==> ${app}"
