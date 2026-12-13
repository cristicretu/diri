#!/usr/bin/env bash
# Builds a general Odin release for the Mac (docs/cutover.md), bundle id com.dirijor.diri, named
# diri, in two builds of the same app. Signing and packaging are package_beta.sh's.
#
#   <out>/diri-<version>-mac-diri1.zip  what 1.0's updater downloads: 1.0's last
#                                    Contents/Resources/bin inside, so agents 1.0 started keep
#                                    working (about 30 MB more)
#   <out>/diri-<version>-mac.zip     what Sparkle downloads, Odin to Odin: of 1.0's bin/ only the
#                                    wake helper, and a dirijor that says 1.0 was replaced
#   <out>/diri-<version>-mac.dmg     first install (the slim build)
#   <out>/<feed>                     the published feed of 1.0 with the -diri1 build in it
#   <out>/diri-appcast.xml           the Sparkle feed for later Odin updates (NOTARIZE=1 only)
#   <out>/go-back-to-diri-1.sh       the way back, for someone whose Diri won't open
# It publishes nothing; it prints the commands that do, and the ones that take it back.
#
# usage: scripts/package_cutover.sh <version>              the pilot: only people who picked
#                                                          "Diri 2 beta" in Diri 1.0 are offered it
#        scripts/package_cutover.sh <version> --everyone   everyone on 1.0 from 0.12 on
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
# CUTOVER_STAGE=slim carries only the wake helper (its plist names it, and Odin's schedules use it).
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

VERSION="${1:?usage: package_cutover.sh <version> [--everyone]}"
EVERYONE=""
case "${2:-}" in "") ;; --everyone) EVERYONE=1 ;; *) fail "unknown option $2" ;; esac
[[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version must be X.Y.Z"
(( ${VERSION%%.*} >= 2 )) || fail "version must be 2.0.0 or later: 1.0's updater only goes up"
OUT="${DIRI_CUTOVER_OUT:-dist/cutover-${VERSION}}"
export DIRI_ARCHS="${DIRI_ARCHS:-arm64 x86_64}"
BASE="diri-${VERSION}-mac"
[[ "${DIRI_ARCHS}" == *" "* ]] || BASE="diri-${VERSION}-${DIRI_ARCHS}"
FULL_BASE="${BASE}-diri1"
# Always odin-v: the Linux and Windows packages are built on odin-v tags (.github/workflows/odin-release.yml).
# The general release also gets a vX.Y.Z release with only the DMG, for Homebrew (docs/cutover.md, rule 4).
TAG="odin-v${VERSION}"
if [[ -n "${EVERYONE}" ]]; then FEED=appcast-v2.json; else FEED=appcast-diri2-beta.json; fi
DIRI1="$(diri1_app)"
[[ -d "${DIRI1}" ]] || fail "no Diri 1.0 app to take bin/ from; set DIRI1_APP"
FEED_URL="${DIRI_UPDATE_FEED_URL:-https://github.com/cristicretu/diri/releases/download/odin-latest/diri-appcast.xml}"
BN="${DIRI_BUILD_NUMBER:-$(date +%Y%m%d)01}"
# Sparkle offers an update only when its build number is higher than the running one, so a second
# release on the same day must not reuse YYYYMMDD01 (2.0.2 nearly shipped as 2.0.1's build).
if [[ -z "${SKIP_CHANNEL_CHECK:-}" ]]; then
    # gh reads the release asset itself; the plain URL can serve a cached, older feed for minutes.
    if [[ -z "${DIRI_UPDATE_FEED_URL:-}" ]]; then
        feed_cmd=(gh release download odin-latest --repo cristicretu/diri -p diri-appcast.xml -O -)
    else
        feed_cmd=(curl -fsSL "${FEED_URL}")
    fi
    PUBLISHED_BN="$("${feed_cmd[@]}" | grep -oE '<sparkle:version>[0-9]+' | grep -oE '[0-9]+$' | sort -n | tail -1)" \
        || fail "could not read the published build numbers from ${FEED_URL}"
    if [[ -n "${PUBLISHED_BN}" ]] && (( BN <= PUBLISHED_BN )); then
        [[ -z "${DIRI_BUILD_NUMBER:-}" ]] || fail "build ${BN} must be above the published ${PUBLISHED_BN}"
        BN=$(( PUBLISHED_BN + 1 ))
    fi
fi

check_channels() {
    [[ -z "${SKIP_CHANNEL_CHECK:-}" ]] || { echo "==> Release channels not checked"; return 0; }
    python3 -I scripts/check_release_channels.py --tag "${TAG}" --asset "${BASE}.zip" --asset "${BASE}.dmg" \
        --asset "${FULL_BASE}.zip" "$@"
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

skip_notarize=1
[[ "${NOTARIZE:-}" == "1" ]] && skip_notarize=""
pkg() {
    DIRI1_APP="${DIRI1}" SKIP_BUILD=1 SKIP_NOTARIZE="${skip_notarize}" \
        DIRI_PKG_VERSION="${VERSION}" DIRI_PKG_LABEL="" DIRI_PKG_APP="diri" \
        DIRI_PKG_VOLUME="diri" DIRI_PKG_FEED="diri-appcast.xml" DIRI_PKG_TAG="${TAG}" DIRI_PKG_NO_STEPS=1 \
        DIRI_PKG_STAGE="${SELF}" scripts/package_beta.sh 0 "${BN}"
}
# The slim build first: package_beta.sh empties its output folder, and the full one goes inside.
# Sparkle's feed names the slim zip; 1.0's feed names the full one.
(export CUTOVER_STAGE=slim DIRI_BETA_OUT="${OUT}" DIRI_PKG_BASE="${BASE}" DIRI_PKG_NO_FEED="${skip_notarize}"; pkg)
(export DIRI_BETA_OUT="${OUT}/diri1" DIRI_PKG_BASE="${FULL_BASE}" DIRI_PKG_NO_FEED=1 DIRI_PKG_NO_DMG=1; pkg)

SLIM_APP="${OUT}/diri.app"
APP="${OUT}/diri1/diri.app"
mv "${OUT}/diri1/${FULL_BASE}.zip" "${OUT}/"
ZIP="${OUT}/${FULL_BASE}.zip"
(cd "${OUT}" && shasum -a 256 "${FULL_BASE}.zip" >> SHA256SUMS)

# What 1.0's updater checks before it installs (diri-updater: install.rs, codesign.rs, lib.rs).
# The slim build must meet it too: Sparkle installs it over the full one, and macOS keeps 1.0's
# permissions only for the same requirement.
requirement="$(codesign -d -r- "${DIRI1}" 2>/dev/null | sed -n 's/^designated => //p')"
[[ -n "${requirement}" ]] || fail "could not read 1.0's signing requirement"
for app in "${APP}" "${SLIM_APP}"; do
    codesign --verify --deep --strict -R="${requirement}" "${app}" || fail "${app} does not meet 1.0's signing requirement"
    [[ "$(codesign -d -r- "${app}" 2>/dev/null | sed -n 's/^designated => //p')" == "${requirement}" ]] \
        || fail "${app}'s own requirement differs from 1.0's, so macOS would ask for permissions again"
    cmp "${DIRI1}/${WAKE_PLIST}" "${app}/${WAKE_PLIST}" || fail "${app}: the wake helper's plist differs from 1.0's"
    cmp "${DIRI1}/Contents/Resources/bin/diri-wake-helper" "${app}/Contents/Resources/bin/diri-wake-helper" \
        || fail "${app}: the wake helper differs from 1.0's"
    cmp scripts/go-back-to-diri-1.sh "${app}/Contents/Resources/go-back-to-diri-1.sh" || fail "${app} has no way back inside"
done
diff -r "${DIRI1}/Contents/Resources/bin" "${APP}/Contents/Resources/bin" >/dev/null || fail "bin/ differs from 1.0's"
[[ "$(ls "${SLIM_APP}/Contents/Resources/bin" | tr '\n' ' ')" == "diri-wake-helper dirijor " ]] \
    || fail "the slim build's bin/ should hold only the wake helper and the dirijor note"
cp scripts/go-back-to-diri-1.sh "${OUT}/"
python3 -I - "${ZIP}" <<'PY'
import os, posixpath, stat, sys, zipfile
path = sys.argv[1]
size = os.path.getsize(path)
assert size <= 512 << 20, f"the zip is {size} bytes; 1.0 takes at most 512 MiB"
with zipfile.ZipFile(path) as archive:
    entries = archive.infolist()
    assert not archive.comment and len(entries) < 65535, "the zip needs ZIP64 or has a comment"
    assert sum(e.file_size for e in entries) <= 1 << 30, "the zip expands past 1 GiB"
    tops = {e.filename.split("/")[0] for e in entries}
    assert tops - {"__MACOSX"} == {"diri.app"}, f"unexpected top level: {tops}"
    links = {}
    for e in entries:
        assert "\\" not in e.filename and ".." not in e.filename.split("/"), e.filename
        if stat.S_ISLNK(e.external_attr >> 16):
            target = archive.read(e).decode()
            full = posixpath.normpath(posixpath.join(posixpath.dirname(e.filename), target))
            assert not target.startswith("/") and full.startswith("diri.app/"), f"{e.filename} -> {target}"
            links[e.filename] = target
    for e in entries:
        parts = e.filename.rstrip("/").split("/")
        for i in range(1, len(parts)):
            assert "/".join(parts[:i]) not in links, f"{e.filename} is written through a link"
print(f"==> Zip passes 1.0's archive checks ({len(entries)} entries, {len(links)} links inside the bundle)")
PY

# 1.0's own feed tool, moved here from 0.12, writes the feed, so both release lines agree on it
# (docs/diri1-updater.md, "Diri 2").
# It starts from the published one: earlier rows, and 1.0's own in appcast-v2.json, stay.
URL="https://github.com/cristicretu/diri/releases/download/${TAG}/${FULL_BASE}.zip"
if [[ -n "${DIRI_FEED_BASE:-}" ]]; then
    cp "${DIRI_FEED_BASE}" "${OUT}/${FEED}"
elif [[ -z "${SKIP_CHANNEL_CHECK:-}" ]]; then
    # --fail: nothing is saved for a 404, which means nothing is published yet.
    code="$(curl -sSL --fail --proto '=https' -o "${OUT}/${FEED}" -w '%{http_code}' "https://github.com/cristicretu/diri/releases/download/updates/${FEED}" 2>/dev/null || true)"
    [[ "${code}" == 200 || "${code}" == 404 ]] || fail "could not read the published ${FEED} (${code})"
fi
row=(--version "${VERSION}" --zip "${ZIP}" --url "${URL}" --architectures "${DIRI_ARCHS// /,}")
if [[ -n "${EVERYONE}" ]]; then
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
if [[ -n "${EVERYONE}" ]]; then who="everyone on Diri 1.0 (0.12 or later) is"; kind="--latest=false"; latest=1; else who="people on the Diri 2 beta channel are"; kind="--prerelease --latest=false"; fi
cat <<EOT
To publish, in this order:

  # created as not latest; it becomes latest below, once it carries 1.0's feeds
  gh release create ${TAG} --repo cristicretu/diri --target ${FULL_SHA} ${kind} \\
    --title "diri ${VERSION}" --notes-file <notes> "${OUT}/${BASE}.dmg" "${OUT}/${BASE}.zip" "${ZIP}" \\
    "${OUT}/SHA256SUMS" "${OUT}/go-back-to-diri-1.sh"
  gh release upload odin-latest --repo cristicretu/diri --clobber "${OUT}/diri-appcast.xml"
EOT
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
cat <<EOT
  # last: this is the moment ${who} offered ${VERSION}
  gh release upload updates --repo cristicretu/diri --clobber "${OUT}/${FEED}"
  scripts/check_release_channels.py --tag ${TAG}
EOT
if [[ -n "${EVERYONE}" ]]; then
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
if [[ -n "${EVERYONE}" ]]; then
    echo "  upload ${FEED} again without the ${VERSION} row"
else
    echo "  python3 ${APPCAST_PY} withdraw-beta ${OUT}/${FEED} --version ${VERSION}"
    echo "  gh release upload updates --repo cristicretu/diri --clobber ${OUT}/${FEED}"
fi
