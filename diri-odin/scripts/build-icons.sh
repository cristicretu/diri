#!/usr/bin/env bash
# Regenerates every committed app-icon artifact from the Icon Composer sources.
#
#   assets/diri.icon      -> assets/Assets.car, assets/icon.icns, assets/icon.png, windows/diri.ico
#   assets/diri-dev.icon  -> assets/dev-Assets.car, assets/dev-icon.icns
#   draw-icon.mjs         -> the layers inside both .icon files, and the website's favicon.svg,
#                            favicon-96.png and apple-touch-icon.png
#
# Assets.car carries the layered icon macOS 26+ renders natively (light, dark,
# tinted, clear). Without it the system re-skins the legacy .icns into a
# generic glass tile. The .icns is the pre-26 fallback; icon.png is a flat
# 1024px copy for Linux and anything else that wants a plain image.
#
# The iPhone app compiles assets/diri.icon itself (ios/project.yml).
#
# The outputs are committed so build.sh and CI need no Xcode 26+;
# rerun this (with Xcode 26 or newer selected) after editing either .icon.
# Icon Composer opens them directly.
set -euo pipefail

workspace_dir="$(cd "$(dirname "$0")/.." && pwd)"
assets="${workspace_dir}/assets"
profiles=/System/Library/ColorSync/Profiles

ictool="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
if [[ ! -x "${ictool}" ]]; then
    echo "error: Icon Composer's ictool not found; select Xcode 26 or newer with xcode-select" >&2
    exit 1
fi

scratch="$(mktemp -d)"
trap 'rm -rf "${scratch}"' EXIT

node "${workspace_dir}/scripts/draw-icon.mjs" "${scratch}/touch.svg"

# build <name> <car destination> <icns destination>
build() {
    local name="$1" source="${assets}/$1.icon" out="${scratch}/$1"
    mkdir -p "${out}/icon.iconset"

    # actool names the app icon after the .icon file, so CFBundleIconName is
    # "diri" for release builds and "diri-dev" for dev builds.
    xcrun actool "${source}" \
        --compile "${out}" \
        --platform macosx \
        --minimum-deployment-target 15.0 \
        --app-icon "${name}" \
        --output-partial-info-plist "${out}/partial.plist" \
        --errors --warnings >/dev/null
    cp "${out}/Assets.car" "$2"

    # actool's own .icns stops at 256px, too small for a Retina Dock on
    # macOS 15, so the fallback is assembled from Icon Composer renders. They
    # come out 16-bit; matching to Display P3 makes them 8-bit and keeps the
    # glow's gamut.
    local size scale suffix png
    for size in 16 32 128 256 512; do
        for scale in 1 2; do
            suffix=""
            [[ ${scale} == 2 ]] && suffix="@2x"
            png="${out}/icon.iconset/icon_${size}x${size}${suffix}.png"
            "${ictool}" "${source}" --export-image --output-file "${png}" --platform macOS \
                --rendition Default --width "${size}" --height "${size}" --scale "${scale}" >/dev/null
            sips --matchTo "${profiles}/Display P3.icc" "${png}" --out "${png}" >/dev/null
        done
    done
    iconutil -c icns "${out}/icon.iconset" -o "$3"
}

build diri "${assets}/Assets.car" "${assets}/icon.icns"
build diri-dev "${assets}/dev-Assets.car" "${assets}/dev-icon.icns"

# Linux desktops assume sRGB.
sips --matchTo "${profiles}/sRGB Profile.icc" "${scratch}/diri/icon.iconset/icon_512x512@2x.png" \
    --out "${assets}/icon.png" >/dev/null

# Windows: one .ico with a picture for each size the taskbar, Explorer and Alt+Tab ask for.
for size in 16 24 32 48 64 256; do
    "${ictool}" "${assets}/diri.icon" --export-image --output-file "${scratch}/${size}.png" --platform macOS \
        --rendition Default --width "${size}" --height "${size}" --scale 1 >/dev/null
    sips --matchTo "${profiles}/sRGB Profile.icc" "${scratch}/${size}.png" --out "${scratch}/${size}.png" >/dev/null
done
python3 -I - "${scratch}" "${workspace_dir}/windows/diri.ico" <<'PY'
import struct, sys
sizes = [256, 64, 48, 32, 24, 16]
pictures = [open(f"{sys.argv[1]}/{s}.png", "rb").read() for s in sizes]
head, at = struct.pack("<HHH", 0, 1, len(sizes)), 6 + 16 * len(sizes)
for s, p in zip(sizes, pictures):
    head += struct.pack("<BBBBHHII", s % 256, s % 256, 0, 0, 1, 32, len(p), at)
    at += len(p)
open(sys.argv[2], "wb").write(head + b"".join(pictures))
PY

# The website.
website="${workspace_dir}/../website"
sips -s format png -z 96 96 "${website}/favicon.svg" --out "${website}/favicon-96.png" >/dev/null
sips -s format png -z 180 180 "${scratch}/touch.svg" --out "${website}/apple-touch-icon.png" >/dev/null

echo "Regenerated icon artifacts in ${assets}, windows/ and website/"
