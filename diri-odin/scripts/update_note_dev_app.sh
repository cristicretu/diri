#!/usr/bin/env bash
# Builds "Diri Update Dev.app" into build/updatedev/, to try the update note by hand.
#
# A pretend update is ready two seconds after launch. "Restart" quits and reopens this app; the
# made-up agent in its sidebar keeps working. Diri Update Dev > Pretend an Update Is Ready
# (Option-Command-U) brings the note back.
#
# It has its own bundle id, and its own home, state, socket and daemon in
# /private/tmp/diri-update-dev. It has no update feed and never touches ~/.diri-odin, the installed
# Diri or Diri 1.0. Run this again to rebuild and start from scratch. Nothing is opened.
set -euo pipefail
cd "$(dirname "$0")/.."
out="build/updatedev"
app="${out}/Diri Update Dev.app"
home="/private/tmp/diri-update-dev"
mkdir -p "${out}"

./build.sh # the platform library, the host helper and the icon sources

clang -O2 -g -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -c src/update_note_dev.m -o "${out}/update_note_dev.o"
rm -f "${out}/update_note_dev.a"
ar rcs "${out}/update_note_dev.a" "${out}/update_note_dev.o"
odin build src -o:speed -define:DIRI_RELEASE=false -define:UPDATE_NOTE_DEV=true "-define:DIRI_BUILD_TAG=updatedev" \
    -minimum-os-version:14.0 -out:"${out}/diri-odin" \
    -extra-linker-flags:"-framework Cocoa -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework WebKit -framework Speech -framework AVFoundation -framework ImageIO -lsqlite3"

# An earlier run's daemon (its socket is in ${home}, never the real one), then a clean slate.
if [[ -S "${home}/.diri-odin/daemon.sock" ]]; then "${out}/diri-odin" --daemon-stop --force >/dev/null 2>&1 || true; fi
rm -rf "${home}" "${app}"

mkdir -p "${app}/Contents/MacOS" "${app}/Contents/Resources"
cp "${out}/diri-odin" "${app}/Contents/MacOS/diri-odin"
cp -R build/host "${app}/Contents/Resources/host"
cp ../diri/assets/dev-Assets.car "${app}/Contents/Resources/Assets.car"
cp ../diri/assets/dev-icon.icns "${app}/Contents/Resources/AppIcon.icns"
cat > "${app}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleDisplayName</key><string>Diri Update Dev</string>
    <key>CFBundleName</key><string>Diri Update Dev</string>
    <key>CFBundleExecutable</key><string>diri-odin</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>diri-dev</string>
    <key>CFBundleIdentifier</key><string>com.diri.odin.updatedev</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>DiriBuildLabel</key><string>update dev</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
codesign --force --deep --sign - "${app}" >/dev/null 2>&1
echo "Built ${PWD}/${app}"
