#!/usr/bin/env bash
# Builds, signs, notarizes and packages Diri Odin beta <n> with CFBundleVersion <build>:
#   <out>/Diri-Odin-2.0.0-beta.<n>.dmg   first install (drag to Applications)
#   <out>/Diri-Odin-2.0.0-beta.<n>.zip   the update Sparkle downloads
#   <out>/odin-appcast.xml               the feed, with a signed entry for the zip
# It publishes nothing; it prints the commands that do.
#
# usage: scripts/package_beta.sh <n> <build-number>      (from diri-odin/)
# env:   DIRI_BETA_OUT     output dir (default dist/beta<n>)
#        DIRI_SIGN_IDENTITY, NOTARY_PROFILE (default dirijor-notary)
#        SKIP_BUILD=1      reuse build/Diri Odin.app (it must be a DIRI_UPDATES=1 build)
#        SKIP_NOTARIZE=1   local rehearsal: sign only
#        DIRI_APPCAST_BASE feed to extend (default: the published one)
# scripts/package_cutover.sh drives the same steps for the release that replaces Diri 1.0, with
# env:   DIRI_PKG_VERSION DIRI_PKG_LABEL DIRI_PKG_APP DIRI_PKG_BASE DIRI_PKG_VOLUME DIRI_PKG_FEED
#        DIRI_PKG_TAG      the release tag (default odin-v<version>)
#        DIRI_PKG_STAGE    command run with the unsigned app's path, to add files before signing
#        DIRI_PKG_NO_STEPS set: don't print the publishing steps
#        DIRI_PKG_NO_FEED  set: no Sparkle feed, so the key that signs it is not used
set -euo pipefail
umask 022 # what everyone downloads is readable by everyone, whatever this Mac's own umask
cd "$(dirname "$0")/.."
N="${1:?usage: package_beta.sh <n> <build-number>}"
BN="${2:?build number}"
[[ "${BN}" =~ ^[0-9]+$ ]] || { echo "build number must be an integer" >&2; exit 1; }
OUT="${DIRI_BETA_OUT:-dist/beta${N}}"
ID="${DIRI_SIGN_IDENTITY:-Developer ID Application: CRISTIAN EMANUEL CRETU (A56RVNJ69X)}"
NOTARY="${NOTARY_PROFILE:-dirijor-notary}"
ARCHS="${DIRI_ARCHS:-arm64 x86_64}" # one app for Apple silicon and Intel
SHA="$(git rev-parse --short HEAD)"
FULL_SHA="$(git rev-parse HEAD)"
VERSION="${DIRI_PKG_VERSION:-2.0.0-beta.${N}}"
LABEL="${DIRI_PKG_LABEL-beta ${N} (${SHA})}"
APP_NAME="${DIRI_PKG_APP:-Diri Odin}"
BASE="${DIRI_PKG_BASE:-Diri-Odin-${VERSION}}"
VOLUME="${DIRI_PKG_VOLUME:-Diri Odin}"
FEED="${DIRI_PKG_FEED:-odin-appcast.xml}"
TAG="${DIRI_PKG_TAG:-odin-v${VERSION}}"

if [[ -z "${SKIP_BUILD:-}" ]]; then
    DIRI_ARCHS="${ARCHS}" DIRI_UPDATES=1 DIRI_BUILD_NUMBER="${BN}" ./build.sh --release
fi

rm -rf "${OUT}"; mkdir -p "${OUT}"
APP="${OUT}/${APP_NAME}.app"
ditto "build/Diri Odin.app" "${APP}"
P="${APP}/Contents/Info.plist"
plutil -replace CFBundleVersion -string "${BN}" "${P}"
plutil -replace DiriBuildLabel -string "${LABEL}" "${P}"
/usr/libexec/PlistBuddy -c "Print :SUFeedURL" "${P}" >/dev/null 2>&1 || { echo "error: no SUFeedURL; build with DIRI_UPDATES=1" >&2; exit 1; }

[[ -z "${DIRI_PKG_STAGE:-}" ]] || "${DIRI_PKG_STAGE}" --stage "${APP}"

# Built under a private umask (077), files came out as 0700: another account on the Mac can't open
# such an app, and Sparkle won't patch it, so every update was the whole download.
chmod -R u=rwX,go=rX "${APP}"

bins=("${APP}/Contents/MacOS/diri-odin" "${APP}/Contents/Resources/cua/diri-cua" "${APP}/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle")
[[ ! -f "${APP}/Contents/Resources/whatsapp/diri-whatsapp" ]] || bins+=("${APP}/Contents/Resources/whatsapp/diri-whatsapp")
[[ ! -f "${APP}/Contents/Resources/imessage/diri-imessage" ]] || bins+=("${APP}/Contents/Resources/imessage/diri-imessage")
[[ ! -f "${APP}/Contents/Resources/telegram/diri-telegram" ]] || bins+=("${APP}/Contents/Resources/telegram/diri-telegram")
[[ ! -f "${APP}/Contents/Resources/obsidian/diri-obsidian" ]] || bins+=("${APP}/Contents/Resources/obsidian/diri-obsidian")
for f in "${bins[@]}"; do
    for a in ${ARCHS}; do # one per call: lipo takes the rest for input files
        lipo "${f}" -verify_arch "${a}" || { echo "error: ${f} has no ${a}" >&2; exit 1; }
    done
done

# Inside out, hardened runtime, secure timestamp; never --deep (it drops nested entitlements).
sign() { codesign --force --options runtime --timestamp --sign "${ID}" "$@"; }
FW="${APP}/Contents/Frameworks/Sparkle.framework"
[[ -d "${FW}" ]] || { echo "error: no Sparkle.framework in the app" >&2; exit 1; }
B="${FW}/Versions/B"
sign "${B}/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "${B}/XPCServices/Downloader.xpc"
sign "${B}/Autoupdate"
sign "${B}/Updater.app"
sign "${FW}"
# Bundled executables: remote host helpers (only the Mach-O ones; the Linux ones are data here),
# Computer use and the browser extension's native messaging host (both diri-cua), and the local
# WhatsApp companion-device helper (diri-whatsapp).
for f in "${APP}"/Contents/Resources/host/* "${APP}/Contents/Resources/cua/diri-cua"; do
    if file -b "${f}" | grep -q '^Mach-O'; then
        sign "${f}"
        # Before the app is signed: its signature covers the manifest too.
        scripts/helper_manifest.sh update "$(dirname "${f}")" "$(basename "${f}")"
    fi
done
if [[ -f "${APP}/Contents/Resources/whatsapp/diri-whatsapp" ]] && file -b "${APP}/Contents/Resources/whatsapp/diri-whatsapp" | grep -q '^Mach-O'; then
    sign "${APP}/Contents/Resources/whatsapp/diri-whatsapp"
fi
if [[ -f "${APP}/Contents/Resources/imessage/diri-imessage" ]] && file -b "${APP}/Contents/Resources/imessage/diri-imessage" | grep -q '^Mach-O'; then
    sign "${APP}/Contents/Resources/imessage/diri-imessage"
fi
if [[ -f "${APP}/Contents/Resources/telegram/diri-telegram" ]] && file -b "${APP}/Contents/Resources/telegram/diri-telegram" | grep -q '^Mach-O'; then
    sign "${APP}/Contents/Resources/telegram/diri-telegram"
fi
if [[ -f "${APP}/Contents/Resources/obsidian/diri-obsidian" ]] && file -b "${APP}/Contents/Resources/obsidian/diri-obsidian" | grep -q '^Mach-O'; then
    sign "${APP}/Contents/Resources/obsidian/diri-obsidian"
fi
sign --entitlements assets/diri.entitlements "${APP}"
codesign --verify --deep --strict "${APP}"
scripts/helper_manifest.sh check "${APP}/Contents/Resources/host" "${APP}/Contents/Resources/cua"

if [[ -z "${SKIP_NOTARIZE:-}" ]]; then
    ditto -c -k --keepParent "${APP}" "${OUT}/notarize.zip"
    xcrun notarytool submit "${OUT}/notarize.zip" --keychain-profile "${NOTARY}" --wait
    rm -f "${OUT}/notarize.zip"
    xcrun stapler staple "${APP}"
    spctl -a -t exec -v "${APP}"
fi

# The update: the stapled app, zipped the way Sparkle expects (ditto keeps symlinks and xattrs).
ZIP="${OUT}/${BASE}.zip"
private="$(find "${APP}" ! -type l \( ! -perm -044 -o -type d ! -perm -055 \) | head -3)"
[[ -z "${private}" ]] || { echo "error: not readable by everyone: ${private}" >&2; exit 1; }
ditto -c -k --sequesterRsrc --keepParent "${APP}" "${ZIP}"

# The small updates from the last releases (make_deltas.sh), while Apple notarizes the DMG below.
DELTAS=""
if [[ -z "${DIRI_PKG_NO_FEED:-}" ]]; then
    export DIRI_DOWNLOAD_URL_PREFIX="${DIRI_DOWNLOAD_URL_PREFIX:-https://github.com/cristicretu/diri/releases/download/${TAG}/}"
    base="${DIRI_APPCAST_BASE:-}"
    if [[ -z "${base}" ]]; then
        base="$(mktemp "${TMPDIR:-/tmp}/diri-feed.XXXXXX")"
        curl -fsSL --proto '=https' "$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "${P}")" -o "${base}" 2>/dev/null || { echo "==> No published feed, so no small updates"; : > "${base}"; }
    fi
    if [[ -s "${base}" ]]; then scripts/make_deltas.sh "${APP}" "${base}" "${OUT}" & DELTAS=$!; fi
fi

DMG="${OUT}/${BASE}.dmg"
# The drag-to-Applications window: background and icon places live in packaging/dmg. dmgbuild
# writes the window layout without opening Finder; pinned so a release can't pick up a new one.
uvx --quiet --from dmgbuild==2.0.0 dmgbuild -s packaging/dmg/settings.py \
    -D app="${APP}" -D here=packaging/dmg "${VOLUME}" "${DMG}" >/dev/null
codesign --force --timestamp --sign "${ID}" "${DMG}"
if [[ -z "${SKIP_NOTARIZE:-}" ]]; then
    xcrun notarytool submit "${DMG}" --keychain-profile "${NOTARY}" --wait
    xcrun stapler staple "${DMG}"
    spctl -a -t open --context context:primary-signature -v "${DMG}"
fi

sums=("$(basename "${DMG}")" "$(basename "${ZIP}")")
if [[ -z "${DIRI_PKG_NO_FEED:-}" ]]; then
    [[ -z "${DELTAS}" ]] || { wait "${DELTAS}" || { echo "error: the small updates failed (above); DIRI_DELTAS=0 releases without them" >&2; exit 1; }; }
    [[ ! -s "${OUT}/deltas.xml" ]] || export DIRI_DELTAS_XML="${OUT}/deltas.xml"
    DIRI_RELEASE_TAG="${TAG}" scripts/build_release_appcast.sh "${APP}" "${ZIP}" "${OUT}/${FEED}"
    [[ "${FEED}" != odin-appcast.xml ]] || cp "${OUT}/${FEED}" "${OUT}/appcast.xml"
    sums+=("${FEED}")
fi
(cd "${OUT}" && shasum -a 256 "${sums[@]}" > SHA256SUMS)
[[ -z "${DIRI_PKG_NO_STEPS:-}" ]] || exit 0

cat <<EOF

Diri Odin ${VERSION} (build ${BN}) is in ${OUT}. Nothing was published. To publish:

  # once: the fixed release that holds the feed (prerelease, never "latest": Diri 1.0 owns latest)
  gh release view odin-latest --repo cristicretu/diri >/dev/null 2>&1 || \\
    gh release create odin-latest --repo cristicretu/diri --prerelease --latest=false \\
      --title "Diri Odin updates" --notes "Update feed for Diri Odin betas."
  # the tag goes on the built commit (${SHA}); push it first: git push origin ${FULL_SHA}:refs/heads/odin/beta-${N}
  gh release create ${TAG} --repo cristicretu/diri --target ${FULL_SHA} --prerelease --latest=false \\
    --title "Diri Odin ${VERSION}" --notes "Diri Odin beta ${N}." \\
    "${DMG}" "${ZIP}" "${OUT}/SHA256SUMS"
  # last, so the feed never names a file that isn't there yet
  gh release upload odin-latest --repo cristicretu/diri --clobber "${OUT}/odin-appcast.xml"
EOF
