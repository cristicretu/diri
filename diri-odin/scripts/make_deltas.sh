#!/usr/bin/env bash
# Small updates: one Sparkle delta from each recent release to a new one, so an installed copy
# downloads what changed (about 2 MB from the release before) instead of the whole app (22 MB).
#
# The published feed says which builds are out, and withdrawn.xml which ones were taken back but still
# run on some Macs. Each one's zip is downloaded and its EdDSA signature checked with the key every
# copy trusts. Every delta is applied here first and the result compared with the new app, signature
# included; one that doesn't give exactly that app stops the release.
#
# A copy that can't use a delta (older than the last ${DIRI_DELTAS} releases, or changed on disk)
# downloads the zip, as before: Sparkle falls back by itself. A release whose files aren't readable
# by everyone gets no delta, because Sparkle refuses to patch it; 2.0.17 and earlier are like that.
#
# Usage: scripts/make_deltas.sh <app> <feed.xml> <out-dir>
#        writes <out-dir>/diri-<new>-from-<old>.delta and <out-dir>/deltas.xml, the feed's
#        <enclosure> lines, which build_release_appcast.sh puts in the new entry (DIRI_DELTAS_XML)
# Env:   DIRI_DELTAS                how many releases back (default 5; 0 = none)
#        DIRI_DOWNLOAD_URL_PREFIX   where the deltas will be downloaded from (required)
#        DIRI_WITHDRAWN             tests: another file than scripts/withdrawn.xml
#        DIRI_SPARKLE_KEY_FILE      tests: sign and verify with this key instead of the keychain's
set -euo pipefail
umask 022 # unpacked apps keep the modes they were released with

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$(cd "${1:?usage: make_deltas.sh <app> <feed.xml> <out-dir>}" && pwd -P)"
FEED="${2:?feed.xml}"
OUT="${3:?out-dir}"
COUNT="${DIRI_DELTAS:-5}"
PREFIX="${DIRI_DOWNLOAD_URL_PREFIX:?set DIRI_DOWNLOAD_URL_PREFIX}"
TOOLS="${ROOT_DIR}/build/sparkle/bin"
[[ -x "${TOOLS}/BinaryDelta" ]] || "${ROOT_DIR}/scripts/fetch_sparkle.sh"
KEY=(); [[ -z "${DIRI_SPARKLE_KEY_FILE:-}" ]] || KEY=(--ed-key-file "${DIRI_SPARKLE_KEY_FILE}")
mkdir -p "${OUT}"
OUT="$(cd "${OUT}" && pwd -P)"
: > "${OUT}/deltas.xml"

pl() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"; }
new_build="$(pl "${APP}" CFBundleVersion)"
new_short="$(pl "${APP}" CFBundleShortVersionString)"
work="$(mktemp -d "${TMPDIR:-/tmp}/diri-deltas.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

# "<build> <version> <signature> <url>" for the newest releases before this one.
python3 -I - "${FEED}" "${DIRI_WITHDRAWN:-${ROOT_DIR}/scripts/withdrawn.xml}" "${new_build}" "${COUNT}" > "${work}/from" <<'PY'
import sys
import xml.etree.ElementTree as ET
feeds, new, count = sys.argv[1:3], int(sys.argv[3]), int(sys.argv[4])
S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
rows = set()
for item in (i for feed in feeds for i in ET.parse(feed).getroot().iter("item")):
    full = item.find("enclosure")
    build, short = item.findtext(S + "version", ""), item.findtext(S + "shortVersionString", "")
    if full is None or not build.isdigit() or int(build) >= new or " " in short:
        continue
    rows.add((int(build), short, full.get(S + "edSignature"), full.get("url")))
for row in sorted(rows, reverse=True)[:count]:
    print(*row)
PY

one() { # build version signature url
    local build="$1" short="$2" sig="$3" url="$4" dir="${work}/$1" name="diri-${new_short}-from-$2.delta" old sp
    mkdir -p "${dir}/old"
    curl -fsSL --retry 3 -o "${dir}/old.zip" "${url}" || { echo "error: could not download ${url}" >&2; return 1; }
    "${TOOLS}/sign_update" --verify "${KEY[@]+"${KEY[@]}"}" "${dir}/old.zip" "${sig}" >/dev/null \
        || { echo "error: ${url} doesn't match its signature in the feed" >&2; return 1; }
    ditto -x -k "${dir}/old.zip" "${dir}/old"
    old="$(find "${dir}/old" -maxdepth 1 -name '*.app' | head -1)"
    [[ -n "${old}" && "$(pl "${old}" CFBundleVersion)" == "${build}" ]] || { echo "error: ${url} is not build ${build}" >&2; return 1; }
    sp="${old}/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
    if [[ "$(stat -f %Lp "${sp}")" != 755 ]]; then
        echo "==> No delta from ${short}: its files aren't readable by everyone, and Sparkle won't patch that"
        return 0
    fi
    "${TOOLS}/BinaryDelta" create "${old}" "${APP}" "${dir}/${name}"
    "${TOOLS}/BinaryDelta" apply "${old}" "${dir}/patched.app" "${dir}/${name}"
    diff -r "${APP}" "${dir}/patched.app" >/dev/null || { echo "error: the delta from ${short} gives another app" >&2; return 1; }
    codesign --verify --deep --strict "${dir}/patched.app" || { echo "error: the delta from ${short} breaks the signature" >&2; return 1; }
    sig="$("${TOOLS}/sign_update" -p "${KEY[@]+"${KEY[@]}"}" "${dir}/${name}")"
    printf '        <enclosure url="%s%s" sparkle:deltaFrom="%s" sparkle:edSignature="%s" length="%s" type="application/octet-stream"/>\n' \
        "${PREFIX}" "${name}" "${build}" "${sig}" "$(stat -f %z "${dir}/${name}")" > "${dir}/line"
    mv "${dir}/${name}" "${OUT}/${name}"
    echo "==> From ${short}: $(( $(stat -f %z "${OUT}/${name}") / 1000 )) KB instead of $(( $(stat -f %z "${dir}/old.zip") / 1000 )) KB"
}

# Side by side: each is one core for about half a minute.
pids=()
while read -r build short sig url; do
    one "${build}" "${short}" "${sig}" "${url}" & pids+=($!)
done < "${work}/from"
bad=0
for p in "${pids[@]+"${pids[@]}"}"; do wait "${p}" || bad=1; done
[[ "${bad}" == 0 ]] || exit 1
while read -r build _; do
    [[ ! -f "${work}/${build}/line" ]] || cat "${work}/${build}/line" >> "${OUT}/deltas.xml"
done < "${work}/from"
