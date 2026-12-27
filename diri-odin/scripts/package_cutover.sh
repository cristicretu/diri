#!/usr/bin/env bash
# Builds a Mac release of Odin, bundle id com.dirijor.diri, named diri (docs/cutover.md). Signing
# and packaging are package_beta.sh's.
#
# Diri 1.0's feeds stay on one Odin build (2.0.4, the "hop"), which carries 1.0's last
# Contents/Resources/bin and wake helper so agents 1.0 started keep working; from there Sparkle
# updates it to the newest. So an ordinary release (--odin) is slim: of 1.0's bin/ only the wake
# helper, and a dirijor that says 1.0 was replaced. --everyone builds a new hop, only when the
# one 1.0 installs must change.
#
#   <out>/diri-<version>-mac.zip     what 1.0's updater and Sparkle download
#   <out>/diri-<version>-mac.dmg     first install
#   <out>/<feed>                     the published feed of 1.0 with this build in it
#   <out>/diri-appcast.xml           the Sparkle feed for later Odin updates (NOTARIZE=1 only)
#   <out>/go-back-to-diri-1.sh       the way back, for someone whose Diri won't open
# It publishes nothing; it prints the commands that do, and the ones that take it back.
#
# usage: scripts/package_cutover.sh <version> --odin       an ordinary release: Sparkle, website,
#                                                          Homebrew; 1.0's feeds are not touched
#        scripts/package_cutover.sh <version> --everyone   a new hop for everyone on 1.0 from 0.12 on
#        scripts/package_cutover.sh <version>              a hop for the pilot: only people who
#                                                          picked "Diri 2 beta" in Diri 1.0
# env:   DIRI1_APP            the 1.0 app to take bin/ from (default: the installed diri.app).
#                             Read only; its signature, id and team are checked. This repo no
#                             longer builds 1.0: use a published release (tag v0.12.0 or later).
#        DIRI_CUTOVER_OUT     output dir (default dist/cutover-<version>)
#        DIRI_ARCHS           default "arm64 x86_64"; "arm64" alone leaves Intel Macs on 1.0
#        DIRI_BUILD_NUMBER    CFBundleVersion (default YYYYMMDD01, or one above the newest
#                             published build if that is higher). Must be above 1.0's, or
#                             macOS prefers an old copy of 1.0 that is still on the disk.
#        NOTARIZE=1           submit to Apple. Off by default: without it 1.0's updater refuses
#                             the app (Gatekeeper), which is what a rehearsal expects.
#        DIRI_FEED_BASE       feed to add the row to (default: the published one)
#        SKIP_BUILD=1         reuse build/Diri Odin.app from an earlier run of this script
#        DIRI_BUILT_MARK      file to create once build/Diri Odin.app can be run
#        SKIP_CHANNEL_CHECK=1 offline rehearsal: don't look at the published feeds
set -euo pipefail
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
cd "$(dirname "$0")/.."
BUNDLE_ID="com.dirijor.diri"
TEAM="A56RVNJ69X"
WAKE_PLIST="Contents/Library/LaunchDaemons/com.dirijor.diri.wake.plist"

pl() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"; }
fail() { echo "error: $*" >&2; exit 1; }

diri1_app() {
    if [[ -n "${DIRI1_APP:-}" ]]; then echo "${DIRI1_APP}"; return; fi
    local app
    for app in "/Applications/diri.app" "${HOME}/Applications/diri.app"; do
        if [[ -x "${app}/Contents/Resources/bin/dirijord-rs" ]]; then echo "${app}"; return; fi
    done
}

# package_beta.sh calls this with the unsigned app. 1.0's files keep their own signatures:
# launchd, the approved wake helper and 1.0's running processes were checked against them.
# CUTOVER_STAGE=slim (--odin) carries only the wake helper: its plist names it, schedules use it.
if [[ "${1:-}" == "--stage" ]]; then
    app="${2:?app}"
    one="$(diri1_app)"
    [[ -d "${one}" ]] || fail "no Diri 1.0 app to take bin/ from; set DIRI1_APP"
    codesign --verify --deep --strict "${one}" || fail "${one} has a broken signature"
    [[ "$(pl "${one}" CFBundleIdentifier)" == "${BUNDLE_ID}" ]] || fail "${one} is not ${BUNDLE_ID}"
    [[ "$(codesign -dv "${one}" 2>&1 || true)" == *"TeamIdentifier=${TEAM}"* ]] || fail "${one} is not signed by ${TEAM}"
    [[ "$(pl "${one}" CFBundleExecutable)" == "diri" ]] || fail "${one} is not a Diri 1.0 app"
    if [[ "${CUTOVER_STAGE:-}" == slim ]]; then
        mkdir -p "${app}/Contents/Resources/bin"
        ditto "${one}/Contents/Resources/bin/diri-wake-helper" "${app}/Contents/Resources/bin/diri-wake-helper"
        cp scripts/diri1-dirijor-stub.sh "${app}/Contents/Resources/bin/dirijor"
        chmod 755 "${app}/Contents/Resources/bin/dirijor"
    else
        ditto "${one}/Contents/Resources/bin" "${app}/Contents/Resources/bin"
    fi
    mkdir -p "${app}/$(dirname "${WAKE_PLIST}")"
    cp "${one}/${WAKE_PLIST}" "${app}/${WAKE_PLIST}"
    # Which 1.0 the carried files come from. For support and bug reports; nothing reads it.
    plutil -replace Diri1Version -string "$(pl "${one}" CFBundleShortVersionString)" "${app}/Contents/Info.plist"
    old="$(pl "${one}" CFBundleVersion)"; new="$(pl "${app}" CFBundleVersion)"
    (( new > ${old%%.*} )) || fail "build ${new} must be above 1.0's ${old}"
    echo "==> Carrying ${CUTOVER_STAGE:-all of} bin/ and the wake helper from Diri $(pl "${one}" CFBundleShortVersionString)"
    exit 0
fi

VERSION="${1:?usage: package_cutover.sh <version> [--odin|--everyone]}"
EVERYONE=""; ODIN=""
case "${2:-}" in "") ;; --everyone) EVERYONE=1 ;; --odin) ODIN=1 ;; *) fail "unknown option $2" ;; esac
[[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version must be X.Y.Z"
(( ${VERSION%%.*} >= 2 )) || fail "version must be 2.0.0 or later: 1.0's updater only goes up"
OUT="${DIRI_CUTOVER_OUT:-dist/cutover-${VERSION}}"
export DIRI_ARCHS="${DIRI_ARCHS:-arm64 x86_64}"
BASE="diri-${VERSION}-mac"
[[ "${DIRI_ARCHS}" == *" "* ]] || BASE="diri-${VERSION}-${DIRI_ARCHS}"
# Always odin-v: the Linux and Windows packages are built on odin-v tags (.github/workflows/odin-release.yml).
# The general release also gets a vX.Y.Z release with only the DMG, for Homebrew (docs/cutover.md, rule 4).
TAG="odin-v${VERSION}"
if [[ -n "${EVERYONE}" ]]; then FEED=appcast-v2.json; else FEED=appcast-diri2-beta.json; fi
if [[ -n "${ODIN}" ]]; then FEED=""; export CUTOVER_STAGE=slim; fi
DIRI1="$(diri1_app)"
[[ -d "${DIRI1}" ]] || fail "no Diri 1.0 app to take bin/ from; set DIRI1_APP"
FEED_URL="${DIRI_UPDATE_FEED_URL:-https://github.com/cristicretu/diri/releases/download/odin-latest/diri-appcast.xml}"
BN="${DIRI_BUILD_NUMBER:-$(date +%Y%m%d)01}"
# Sparkle offers an update only when its build number is higher than the running one, so a second
# release on the same day must not reuse YYYYMMDD01 (2.0.2 nearly shipped as 2.0.1's build). A release
# taken back is gone from the feed but not from the Macs that run it, so withdrawn.xml counts too.
if [[ -z "${SKIP_CHANNEL_CHECK:-}" ]]; then
    # gh reads the release asset itself; the plain URL can serve a cached, older feed for minutes.
    if [[ -z "${DIRI_UPDATE_FEED_URL:-}" ]]; then
        feed_cmd=(gh release download odin-latest --repo cristicretu/diri -p diri-appcast.xml -O -)
    else
        feed_cmd=(curl -fsSL "${FEED_URL}")
    fi
    PUBLISHED_BN="$({ "${feed_cmd[@]}" && cat scripts/withdrawn.xml; } | grep -oE '<sparkle:version>[0-9]+' | grep -oE '[0-9]+$' | sort -n | tail -1)" \
        || fail "could not read the published build numbers from ${FEED_URL}"
    if [[ -n "${PUBLISHED_BN}" ]] && (( BN <= PUBLISHED_BN )); then
        [[ -z "${DIRI_BUILD_NUMBER:-}" ]] || fail "build ${BN} must be above the published ${PUBLISHED_BN}"
        BN=$(( PUBLISHED_BN + 1 ))
    fi
fi

check_channels() {
    [[ -z "${SKIP_CHANNEL_CHECK:-}" ]] || { echo "==> Release channels not checked"; return 0; }
    python3 -I scripts/check_release_channels.py --tag "${TAG}" --asset "${BASE}.zip" --asset "${BASE}.dmg" "$@"
}
check_channels
APPCAST_PY=scripts/appcast.py

if [[ -z "${SKIP_BUILD:-}" ]]; then
    DIRI_BUNDLE_ID="${BUNDLE_ID}" DIRI_VERSION="${VERSION}" DIRI_UPDATES=1 \
        DIRI_UPDATE_FEED_URL="${FEED_URL}" DIRI_BUILD_NUMBER="${BN}" ./build.sh --release
fi
BUILT="build/Diri Odin.app"
[[ "$(pl "${BUILT}" CFBundleIdentifier)" == "${BUNDLE_ID}" ]] || fail "${BUILT} was not built as ${BUNDLE_ID}"
[[ "$(pl "${BUILT}" CFBundleShortVersionString)" == "${VERSION}" ]] || fail "${BUILT} is not ${VERSION}"
[[ -z "${DIRI_BUILT_MARK:-}" ]] || touch "${DIRI_BUILT_MARK}" # release.sh tries this build while it is signed

skip_notarize=1
[[ "${NOTARIZE:-}" == "1" ]] && skip_notarize=""
DIRI1_APP="${DIRI1}" DIRI_BETA_OUT="${OUT}" SKIP_BUILD=1 SKIP_NOTARIZE="${skip_notarize}" \
    DIRI_PKG_VERSION="${VERSION}" DIRI_PKG_LABEL="" DIRI_PKG_APP="diri" DIRI_PKG_BASE="${BASE}" \
    DIRI_PKG_VOLUME="diri" DIRI_PKG_FEED="diri-appcast.xml" DIRI_PKG_TAG="${TAG}" DIRI_PKG_NO_STEPS=1 \
    DIRI_PKG_NO_FEED="${skip_notarize}" \
    DIRI_PKG_STAGE="${SELF}" scripts/package_beta.sh 0 "${BN}"

APP="${OUT}/diri.app"
ZIP="${OUT}/${BASE}.zip"

# What 1.0's updater checks before it installs (diri-updater: install.rs, codesign.rs, lib.rs).
requirement="$(codesign -d -r- "${DIRI1}" 2>/dev/null | sed -n 's/^designated => //p')"
[[ -n "${requirement}" ]] || fail "could not read 1.0's signing requirement"
codesign --verify --deep --strict -R="${requirement}" "${APP}" || fail "the app does not meet 1.0's signing requirement"
[[ "$(codesign -d -r- "${APP}" 2>/dev/null | sed -n 's/^designated => //p')" == "${requirement}" ]] \
    || fail "the app's own requirement differs from 1.0's, so macOS would ask for permissions again"
if [[ -n "${ODIN}" ]]; then
    [[ "$(ls "${APP}/Contents/Resources/bin" | tr '\n' ' ')" == "diri-wake-helper dirijor " ]] \
        || fail "the slim build's bin/ should hold only the wake helper and the dirijor note"
    cmp "${DIRI1}/Contents/Resources/bin/diri-wake-helper" "${APP}/Contents/Resources/bin/diri-wake-helper" \
        || fail "the wake helper differs from 1.0's"
else
    diff -r "${DIRI1}/Contents/Resources/bin" "${APP}/Contents/Resources/bin" >/dev/null || fail "bin/ differs from 1.0's"
fi
cmp "${DIRI1}/${WAKE_PLIST}" "${APP}/${WAKE_PLIST}" || fail "the wake helper's plist differs from 1.0's"
cmp scripts/go-back-to-diri-1.sh "${APP}/Contents/Resources/go-back-to-diri-1.sh" || fail "the app has no way back inside"
cp scripts/go-back-to-diri-1.sh "${OUT}/"
python3 -I - "${ZIP}" <<'PY'
import os, posixpath, stat, sys, zipfile
path = sys.argv[1]
size = os.path.getsize(path)
if not size <= 512 << 20:
    sys.exit(f"the zip is {size} bytes; 1.0 takes at most 512 MiB")
with zipfile.ZipFile(path) as archive:
    entries = archive.infolist()
    if archive.comment or len(entries) >= 65535:
        sys.exit("the zip needs ZIP64 or has a comment")
    if not sum(e.file_size for e in entries) <= 1 << 30:
        sys.exit("the zip expands past 1 GiB")
    tops = {e.filename.split("/")[0] for e in entries}
    if tops - {"__MACOSX"} != {"diri.app"}:
        sys.exit(f"unexpected top level: {tops}")
    links = {}
    for e in entries:
        if "\\" in e.filename or ".." in e.filename.split("/"):
            sys.exit(e.filename)
        if stat.S_ISLNK(e.external_attr >> 16):
            target = archive.read(e).decode()
            full = posixpath.normpath(posixpath.join(posixpath.dirname(e.filename), target))
            if target.startswith("/") or not full.startswith("diri.app/"):
                sys.exit(f"{e.filename} -> {target}")
            links[e.filename] = target
    for e in entries:
        parts = e.filename.rstrip("/").split("/")
        for i in range(1, len(parts)):
            if "/".join(parts[:i]) in links:
                sys.exit(f"{e.filename} is written through a link")
print(f"==> Zip passes 1.0's archive checks ({len(entries)} entries, {len(links)} links inside the bundle)")
PY

# 1.0's own feed tool, moved here from 0.12, writes the feed, so both release lines agree on it
# (docs/diri1-updater.md, "Diri 2").
# It starts from the published one: earlier rows, and 1.0's own in appcast-v2.json, stay.
URL="https://github.com/cristicretu/diri/releases/download/${TAG}/${BASE}.zip"
if [[ -n "${ODIN}" ]]; then
    : # 1.0's feeds keep offering the hop
elif [[ -n "${DIRI_FEED_BASE:-}" ]]; then
    cp "${DIRI_FEED_BASE}" "${OUT}/${FEED}"
elif [[ -z "${SKIP_CHANNEL_CHECK:-}" ]]; then
    # --fail: nothing is saved for a 404, which means nothing is published yet.
    code="$(curl -sSL --fail --proto '=https' -o "${OUT}/${FEED}" -w '%{http_code}' "https://github.com/cristicretu/diri/releases/download/updates/${FEED}" 2>/dev/null || true)"
    [[ "${code}" == 200 || "${code}" == 404 ]] || fail "could not read the published ${FEED} (${code})"
fi
row=(--version "${VERSION}" --zip "${ZIP}" --url "${URL}" --architectures "${DIRI_ARCHS// /,}")
if [[ -n "${ODIN}" ]]; then
    check_channels
elif [[ -n "${EVERYONE}" ]]; then
    [[ -f "${OUT}/${FEED}" ]] || fail "--everyone needs the published ${FEED}: release 1.0's 0.12 first, or set DIRI_FEED_BASE"
    python3 -I "${APPCAST_PY}" add-v2 "${OUT}/${FEED}" "${row[@]}" --everyone
    check_channels --v2-feed "${OUT}/${FEED}"
else
    python3 -I "${APPCAST_PY}" add-beta "${OUT}/${FEED}" "${row[@]}"
    check_channels --beta-feed "${OUT}/${FEED}"
fi

FULL_SHA="$(git rev-parse HEAD)"
echo
echo "diri ${VERSION} (build ${BN}) is in ${OUT}. Nothing was published."
if [[ -n "${skip_notarize}" ]]; then
    echo "It is NOT notarized: Gatekeeper and 1.0's updater refuse it. Run again with NOTARIZE=1 to release."
    exit 0
fi
latest=""
if [[ -n "${ODIN}" ]]; then who="Odin installs are"; kind="--latest=false"; latest=1
elif [[ -n "${EVERYONE}" ]]; then who="everyone on Diri 1.0 (0.12 or later) is"; kind="--latest=false"; latest=1; else who="people on the Diri 2 beta channel are"; kind="--prerelease --latest=false"; fi
cat <<EOT
To publish, in this order:

  # created as not latest; it becomes latest below, once it carries 1.0's feeds
  gh release create ${TAG} --repo cristicretu/diri --target ${FULL_SHA} ${kind} \\
    --title "diri ${VERSION}" --notes-file <notes> "${OUT}/${BASE}.dmg" "${ZIP}" "${OUT}/SHA256SUMS" "${OUT}/go-back-to-diri-1.sh"
EOT
# --odin: Sparkle's feed is the offer, so it goes last
[[ -n "${ODIN}" ]] || echo "  gh release upload odin-latest --repo cristicretu/diri --clobber \"${OUT}/diri-appcast.xml\""
if [[ -n "${latest}" ]]; then
    cat <<EOT
  # 1.0 before 0.12 reads releases/latest/download/appcast.json: copy 1.0's feeds from the
  # current latest release, unchanged, then make ${TAG} latest (docs/cutover.md, rule 1)
  feeds="\$(mktemp -d)"
  gh release download --repo cristicretu/diri -D "\$feeds" -p appcast.json -p linux-release.json -p linux-release.json.sigstore.json
  gh release upload ${TAG} --repo cristicretu/diri "\$feeds"/*
  gh release edit ${TAG} --repo cristicretu/diri --latest
EOT
fi
if [[ -n "${ODIN}" ]]; then last="gh release upload odin-latest --repo cristicretu/diri --clobber \"${OUT}/diri-appcast.xml\""
else last="gh release upload updates --repo cristicretu/diri --clobber \"${OUT}/${FEED}\""; fi
cat <<EOT
  # last: this is the moment ${who} offered ${VERSION}
  ${last}
  scripts/check_release_channels.py --tag ${TAG}
EOT
if [[ -n "${EVERYONE}${ODIN}" ]]; then
    cat <<EOT
  # Homebrew: BrewTestBot bumps the cask from this within hours
  cp "${OUT}/${BASE}.dmg" "${OUT}/diri-${VERSION}-universal.dmg"
  gh release create v${VERSION} --repo cristicretu/diri --target ${FULL_SHA} --latest=false \\
    --title "diri ${VERSION} (Homebrew)" --notes "Same app as ${TAG}, named for Homebrew." "${OUT}/diri-${VERSION}-universal.dmg"
EOT
fi
cat <<EOT

To withdraw the offer:

EOT
if [[ -n "${ODIN}" ]]; then
    echo "  upload the previous release's diri-appcast.xml to odin-latest again"
elif [[ -n "${EVERYONE}" ]]; then
    echo "  upload ${FEED} again without the ${VERSION} row"
else
    echo "  python3 ${APPCAST_PY} withdraw-beta ${OUT}/${FEED} --version ${VERSION}"
    echo "  gh release upload updates --repo cristicretu/diri --clobber ${OUT}/${FEED}"
fi
