#!/usr/bin/env bash
# Builds the Odin release that Diri 1.0's updater installs in place of itself (docs/cutover.md):
# bundle id com.dirijor.diri, named diri, with 1.0's last Contents/Resources/bin and wake helper
# inside so agents 1.0 started keep working. Signing and packaging are package_beta.sh's.
#
#   <out>/diri-<version>-arm64.zip   what 1.0's updater and Sparkle download
#   <out>/diri-<version>-arm64.dmg   first install
#   <out>/appcast-v2-entry.json      the row for 1.0's architecture-aware feed
#   <out>/appcast-v2.json            the published feed with that row, once 0.12 has created it
#   <out>/diri-appcast.xml           the Sparkle feed for later Odin updates
# It publishes nothing; it prints the commands that do.
#
# usage: scripts/package_cutover.sh <version>      e.g. 2.0.0
# env:   DIRI1_APP            the 1.0 app to take bin/ from (default: the installed diri.app).
#                             Read only; its signature, id and team are checked.
#        DIRI_CUTOVER_OUT     output dir (default dist/cutover-<version>)
#        DIRI_BUILD_NUMBER    CFBundleVersion (default YYYYMMDD01). Must be above 1.0's, or
#                             macOS prefers an old copy of 1.0 that is still on the disk.
#        NOTARIZE=1           submit to Apple. Off by default: without it 1.0's updater refuses
#                             the app (Gatekeeper), which is what a rehearsal expects.
#        DIRI_FEED_V2_BASE    feed to add the row to (default: the published one)
#        DIRI_APPCAST_PY      1.0's feed tool (default ../diri/scripts/appcast.py, from 0.12 on)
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
if [[ "${1:-}" == "--stage" ]]; then
    app="${2:?app}"
    one="$(diri1_app)"
    [[ -d "${one}" ]] || fail "no Diri 1.0 app to take bin/ from; set DIRI1_APP"
    codesign --verify --deep --strict "${one}" || fail "${one} has a broken signature"
    [[ "$(pl "${one}" CFBundleIdentifier)" == "${BUNDLE_ID}" ]] || fail "${one} is not ${BUNDLE_ID}"
    [[ "$(codesign -dv "${one}" 2>&1 || true)" == *"TeamIdentifier=${TEAM}"* ]] || fail "${one} is not signed by ${TEAM}"
    [[ "$(pl "${one}" CFBundleExecutable)" == "diri" ]] || fail "${one} is not a Diri 1.0 app"
    ditto "${one}/Contents/Resources/bin" "${app}/Contents/Resources/bin"
    mkdir -p "${app}/$(dirname "${WAKE_PLIST}")"
    cp "${one}/${WAKE_PLIST}" "${app}/${WAKE_PLIST}"
    # Which 1.0 the carried files come from. For support and bug reports; nothing reads it.
    plutil -replace Diri1Version -string "$(pl "${one}" CFBundleShortVersionString)" "${app}/Contents/Info.plist"
    old="$(pl "${one}" CFBundleVersion)"; new="$(pl "${app}" CFBundleVersion)"
    (( new > ${old%%.*} )) || fail "build ${new} must be above 1.0's ${old}"
    echo "==> Carrying bin/ and the wake helper from Diri $(pl "${one}" CFBundleShortVersionString)"
    exit 0
fi

VERSION="${1:?usage: package_cutover.sh <version>}"
[[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version must be X.Y.Z"
(( ${VERSION%%.*} >= 2 )) || fail "version must be 2.0.0 or later: 1.0's updater only goes up"
OUT="${DIRI_CUTOVER_OUT:-dist/cutover-${VERSION}}"
BN="${DIRI_BUILD_NUMBER:-$(date +%Y%m%d)01}"
TAG="v${VERSION}"
BASE="diri-${VERSION}-arm64"
export DIRI_ARCHS=arm64 # docs/cutover.md: Intel Macs stay on 1.0 for now
DIRI1="$(diri1_app)"
[[ -d "${DIRI1}" ]] || fail "no Diri 1.0 app to take bin/ from; set DIRI1_APP"
FEED_URL="${DIRI_UPDATE_FEED_URL:-https://github.com/cristicretu/diri/releases/download/odin-latest/diri-appcast.xml}"

check_channels() {
    [[ -z "${SKIP_CHANNEL_CHECK:-}" ]] || { echo "==> Release channels not checked"; return 0; }
    python3 -I scripts/check_release_channels.py --tag "${TAG}" --asset "${BASE}.zip" --asset "${BASE}.dmg" "$@"
}
check_channels

if [[ -z "${SKIP_BUILD:-}" ]]; then
    DIRI_BUNDLE_ID="${BUNDLE_ID}" DIRI_VERSION="${VERSION}" DIRI_UPDATES=1 \
        DIRI_UPDATE_FEED_URL="${FEED_URL}" DIRI_BUILD_NUMBER="${BN}" ./build.sh --release
fi
BUILT="build/Diri Odin.app"
[[ "$(pl "${BUILT}" CFBundleIdentifier)" == "${BUNDLE_ID}" ]] || fail "${BUILT} was not built as ${BUNDLE_ID}"
[[ "$(pl "${BUILT}" CFBundleShortVersionString)" == "${VERSION}" ]] || fail "${BUILT} is not ${VERSION}"

skip_notarize=1
[[ "${NOTARIZE:-}" == "1" ]] && skip_notarize=""
DIRI1_APP="${DIRI1}" DIRI_BETA_OUT="${OUT}" SKIP_BUILD=1 SKIP_NOTARIZE="${skip_notarize}" \
    DIRI_PKG_VERSION="${VERSION}" DIRI_PKG_LABEL="" DIRI_PKG_APP="diri" DIRI_PKG_BASE="${BASE}" \
    DIRI_PKG_VOLUME="diri" DIRI_PKG_FEED="diri-appcast.xml" DIRI_PKG_TAG="${TAG}" DIRI_PKG_NO_STEPS=1 \
    DIRI_PKG_STAGE="${SELF}" scripts/package_beta.sh 0 "${BN}"

APP="${OUT}/diri.app"
ZIP="${OUT}/${BASE}.zip"

# What 1.0's updater checks before it installs (diri-updater: install.rs, codesign.rs, lib.rs).
requirement="$(codesign -d -r- "${DIRI1}" 2>/dev/null | sed -n 's/^designated => //p')"
[[ -n "${requirement}" ]] || fail "could not read 1.0's signing requirement"
codesign --verify --deep --strict -R="${requirement}" "${APP}" || fail "the app does not meet 1.0's signing requirement"
[[ "$(codesign -d -r- "${APP}" 2>/dev/null | sed -n 's/^designated => //p')" == "${requirement}" ]] \
    || fail "the app's own requirement differs from 1.0's, so macOS would ask for permissions again"
diff -r "${DIRI1}/Contents/Resources/bin" "${APP}/Contents/Resources/bin" >/dev/null || fail "bin/ differs from 1.0's"
cmp "${DIRI1}/${WAKE_PLIST}" "${APP}/${WAKE_PLIST}" || fail "the wake helper's plist differs from 1.0's"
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

base="${DIRI_FEED_V2_BASE:-}"
if [[ -z "${base}" && -z "${SKIP_CHANNEL_CHECK:-}" ]]; then
    if curl -fsSL --proto '=https' "https://github.com/cristicretu/diri/releases/download/updates/appcast-v2.json" \
        -o "${OUT}/published-v2.json" 2>/dev/null; then base="${OUT}/published-v2.json"; fi
fi
URL="https://github.com/cristicretu/diri/releases/download/${TAG}/${BASE}.zip"
python3 -I - "${OUT}/appcast-v2-entry.json" "${VERSION}" "${ZIP}" "${URL}" <<'PY'
import datetime, hashlib, json, os, sys
out, version, archive, url = sys.argv[1:]
with open(archive, "rb") as f:
    digest = hashlib.sha256(f.read()).hexdigest()
row = {
    "version": version,
    "url": url,
    "size": os.path.getsize(archive),
    "sha256": digest,
    "minimum_system_version": "15.0",
    "architectures": ["arm64"],
    "published": datetime.date.today().isoformat(),
}
with open(out, "w", encoding="utf-8") as f:
    json.dump(row, f, indent=2)
    f.write("\n")
PY
# 1.0's own tool writes the feed, so both release lines agree on it (diri/UPDATING.md, "Two
# feeds"). Intel Macs read this feed too: it always starts from the published one.
if [[ -n "${base}" ]]; then
    APPCAST_PY="${DIRI_APPCAST_PY:-../diri/scripts/appcast.py}"
    [[ -f "${APPCAST_PY}" ]] || fail "no ${APPCAST_PY}: it comes with 1.0's 0.12; or set DIRI_APPCAST_PY"
    cp "${base}" "${OUT}/appcast-v2.json"
    python3 -I "${APPCAST_PY}" add-v2 "${OUT}/appcast-v2.json" --version "${VERSION}" \
        --zip "${ZIP}" --url "${URL}" --architectures arm64
fi
rm -f "${OUT}/published-v2.json" "${OUT}/appcast.xml"
if [[ -f "${OUT}/appcast-v2.json" ]]; then check_channels --v2-feed "${OUT}/appcast-v2.json"; fi

FULL_SHA="$(git rev-parse HEAD)"
echo
echo "diri ${VERSION} (build ${BN}) is in ${OUT}. Nothing was published."
if [[ -n "${skip_notarize}" ]]; then
    echo "It is NOT notarized: Gatekeeper and 1.0's updater refuse it. Run again with NOTARIZE=1 to release."
    exit 0
fi
cat <<EOT
To publish, in this order:

  # "latest" must stay on the 1.0 line: 1.0 finds its feeds there
  gh release create ${TAG} --repo cristicretu/diri --target ${FULL_SHA} --latest=false \\
    --title "diri ${VERSION}" --notes-file <notes> "${OUT}/${BASE}.dmg" "${ZIP}" "${OUT}/SHA256SUMS"
  gh release upload odin-latest --repo cristicretu/diri --clobber "${OUT}/diri-appcast.xml"
  # last: this is the moment 0.12 on Apple silicon is offered ${VERSION}
  gh release upload updates --repo cristicretu/diri --clobber "${OUT}/appcast-v2.json"
  scripts/check_release_channels.py --tag ${TAG}

To withdraw the offer, upload appcast-v2.json again without the ${VERSION} row.
EOT
[[ -f "${OUT}/appcast-v2.json" ]] || echo "appcast-v2.json is not published yet: release 1.0's 0.12 first (it creates the feed)."
