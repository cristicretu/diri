#!/usr/bin/env bash
# Download the pinned Sparkle 2 release into build/sparkle/ (gitignored):
#   build/sparkle/Sparkle.framework   bundled into release builds by build.sh --release
#   build/sparkle/bin/                sign_update, generate_keys, generate_appcast
#   build/sparkle/VERSION             "<version> <sha256>"; build.sh refetches when it changes
#
# The version and the archive's SHA-256 are pinned here. A mismatch fails the build; there is no
# unpinned fallback. To move to a new Sparkle: change both values, from the release's asset digest
# (https://api.github.com/repos/sparkle-project/Sparkle/releases/tags/<version>).
#
# Usage: scripts/fetch_sparkle.sh            (no-op when the pinned version is already there)
#        scripts/fetch_sparkle.sh --force
set -euo pipefail

SPARKLE_VERSION="2.10.1"
SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DST="${ROOT_DIR}/build/sparkle"
STAMP="${SPARKLE_VERSION} ${SPARKLE_SHA256}"

if [[ "${1:-}" != "--force" && -f "${DST}/VERSION" && "$(cat "${DST}/VERSION")" == "${STAMP}" && -d "${DST}/Sparkle.framework" && -x "${DST}/bin/BinaryDelta" ]]; then
    exit 0
fi

ARCHIVE="Sparkle-${SPARKLE_VERSION}.tar.xz"
URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/${ARCHIVE}"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/diri-sparkle.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT

echo "==> Fetching Sparkle ${SPARKLE_VERSION}"
curl -fsSL --retry 3 --retry-delay 2 --proto '=https' --tlsv1.2 -o "${tmp}/${ARCHIVE}" "${URL}"
actual="$(shasum -a 256 "${tmp}/${ARCHIVE}" | awk '{print $1}')"
if [[ "${actual}" != "${SPARKLE_SHA256}" ]]; then
    echo "error: SHA-256 mismatch for ${ARCHIVE}: expected ${SPARKLE_SHA256}, got ${actual}" >&2
    exit 1
fi

mkdir -p "${tmp}/x"
tar -xJf "${tmp}/${ARCHIVE}" -C "${tmp}/x"
fw="${tmp}/x/Sparkle.framework"
[[ -d "${fw}" ]] || { echo "error: no Sparkle.framework in ${ARCHIVE}" >&2; exit 1; }
codesign --verify --deep --strict "${fw}"
[[ "$(lipo -archs "${fw}/Versions/B/Sparkle")" == *arm64* ]] || { echo "error: Sparkle has no arm64 slice" >&2; exit 1; }

rm -rf "${DST}"
mkdir -p "${DST}/bin"
ditto "${fw}" "${DST}/Sparkle.framework" # ditto keeps the framework's symlinks
for tool in sign_update generate_keys generate_appcast BinaryDelta; do
    [[ -x "${tmp}/x/bin/${tool}" ]] && cp "${tmp}/x/bin/${tool}" "${DST}/bin/${tool}"
done
printf '%s\n' "${STAMP}" > "${DST}/VERSION"
echo "==> Sparkle ${SPARKLE_VERSION} in ${DST}"
