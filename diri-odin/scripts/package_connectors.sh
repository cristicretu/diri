#!/usr/bin/env bash
# The WhatsApp, Telegram, iMessage and Obsidian helpers, which the app downloads when someone adds
# one (src/connectors.odin). They have a release of their own, connectors-N, and Diri only runs the
# files src/connectors_pins.odin names, so a change in their Go sources needs a new N:
#
#   scripts/package_connectors.sh N          build for every system, sign the Mac ones, have Apple
#                                            notarize them, write the .gz files and the pins; prints
#                                            the command that publishes them
#   scripts/package_connectors.sh --check    do the pins match the sources? (release.sh asks)
#   scripts/package_connectors.sh --online   and is every pinned file downloadable? (release.sh asks)
#
# Publish before merging the pins: a release whose pins aren't online can't add a connector.
set -euo pipefail
cd "$(dirname "$0")/.."
PINS=src/connectors_pins.odin
REPO=cristicretu/diri
ID="${DIRI_SIGN_IDENTITY:-Developer ID Application: CRISTIAN EMANUEL CRETU (A56RVNJ69X)}"
CONNECTORS=(whatsapp telegram imessage obsidian)

# What the binaries are made of: tests and the dev build script aren't.
sources() {
    git ls-files -- "${CONNECTORS[@]}" | grep -vE '_test\.go$|build\.sh$' | LC_ALL=C sort | tr '\n' '\0' | xargs -0 shasum -a 256 | shasum -a 256 | cut -c1-64
}
pin() { sed -n "s/^$1 *:: \"\(.*\)\"\$/\1/p" "${PINS}"; }

if [[ "${1:-}" == --check || "${1:-}" == --online ]]; then
    [[ "$(pin CONNECTORS_SOURCES)" == "$(sources)" ]] \
        || { echo "error: the connectors changed since $(pin CONNECTORS_TAG); run scripts/package_connectors.sh <next number>" >&2; exit 1; }
    if [[ "$1" == --online ]]; then
        tag="$(pin CONNECTORS_TAG)"
        gh release view "${tag}" --repo "${REPO}" --json assets,isDraft > "${TMPDIR:-/tmp}/connectors.$$.json" \
            || { echo "error: ${tag} is not released" >&2; exit 1; }
        python3 -I - "${PINS}" "${TMPDIR:-/tmp}/connectors.$$.json" <<'PY'
import json, re, sys
rel = json.load(open(sys.argv[2]))
have = {a["name"]: a for a in rel["assets"]}
pins = re.findall(r'\{"(\w+)", "(\w+)", "(\w+)", "(\w{64})", (\d+), \d+\}', open(sys.argv[1]).read())
bad = ["the release is a draft"] if rel["isDraft"] else []
for key, os_, arch, sha, size in pins:
    name = f"diri-{key}-{os_}-{arch}.gz"
    a = have.get(name)
    if not a or a["size"] != int(size) or a.get("digest") != f"sha256:{sha}":
        bad.append(f"{name} is not the pinned file")
for b in bad:
    print("error:", b, file=sys.stderr)
sys.exit(1 if bad or not pins else 0)
PY
        rm -f "${TMPDIR:-/tmp}/connectors.$$.json"
    fi
    echo "==> Connectors: $(pin CONNECTORS_TAG)"
    exit 0
fi

N="${1:?usage: package_connectors.sh <number> | --check | --online}"
[[ "${N}" =~ ^[0-9]+$ ]] || { echo "error: a number, one above $(pin CONNECTORS_TAG)" >&2; exit 1; }
TAG="connectors-${N}"
! gh release view "${TAG}" --repo "${REPO}" >/dev/null 2>&1 || { echo "error: ${TAG} is released; take the next number" >&2; exit 1; }
OUT="dist/${TAG}"
rm -rf "${OUT}"; mkdir -p "${OUT}/bin"

one() { # connector os arch
    local key="$1" os="$2" arch="$3" goos="$2" goarch="$3" ext=""
    [[ "${os}" != macos ]] || goos=darwin
    [[ "${arch}" != x86_64 ]] || goarch=amd64
    [[ "${os}" != windows ]] || ext=.exe
    (cd "${key}" && CGO_ENABLED=0 GOOS="${goos}" GOARCH="${goarch}" go build -trimpath -buildvcs=false -ldflags="-s -w" -o "../${OUT}/bin/diri-${key}-${os}-${arch}${ext}" .)
}
for key in "${CONNECTORS[@]}"; do
    for sys in "macos arm64" "macos x86_64" "linux x86_64" "linux arm64" "windows x86_64"; do
        [[ "${key}" != imessage || "${sys}" == macos* ]] || continue
        # shellcheck disable=SC2086 # two words
        one "${key}" ${sys}
    done
done
for f in "${OUT}"/bin/*-macos-*; do
    codesign --force --options runtime --timestamp --identifier "com.dirijor.diri.connector" --sign "${ID}" "${f}"
done
if [[ -z "${SKIP_NOTARIZE:-}" ]]; then
    (cd "${OUT}/bin" && zip -q ../notarize.zip ./*-macos-*)
    xcrun notarytool submit "${OUT}/notarize.zip" --keychain-profile "${NOTARY_PROFILE:-dirijor-notary}" --wait | tee "${OUT}/notary.log"
    grep -q 'status: Accepted' "${OUT}/notary.log" || { echo "error: Apple didn't accept them" >&2; exit 1; }
    rm -f "${OUT}/notarize.zip" "${OUT}/notary.log"
fi

{
    echo "package diri"
    echo
    echo "// Written by scripts/package_connectors.sh. Don't edit."
    echo
    echo "CONNECTORS_TAG     :: \"${TAG}\""
    echo "CONNECTORS_SOURCES :: \"$(sources)\""
    echo
    echo "@(rodata)"
    echo "CONNECTOR_ASSETS := [?]Connector_Asset{"
    for f in "${OUT}"/bin/*; do
        base="$(basename "${f}" .exe)"
        IFS=- read -r _ key os arch <<<"${base}"
        gzip -9nc "${f}" > "${OUT}/${base}.gz"
        echo "	{\"${key}\", \"${os}\", \"${arch}\", \"$(shasum -a 256 "${OUT}/${base}.gz" | cut -c1-64)\", $(stat -f %z "${OUT}/${base}.gz"), $(stat -f %z "${f}")},"
    done
    echo "}"
} > "${PINS}"
ls -l "${OUT}"/*.gz | awk '{print $5, $9}'
echo
echo "${PINS} is written. Nothing was published. To publish:"
echo
echo "  gh release create ${TAG} --repo ${REPO} --target <commit> --prerelease --latest=false \\"
echo "    --title \"Connectors ${N}\" --notes \"Files Diri downloads when a connector is added. Not a version of Diri.\" ${PWD}/${OUT}/*.gz"
