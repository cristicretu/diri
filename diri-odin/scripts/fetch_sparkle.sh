#!/usr/bin/env bash
# Download and verify an official Sparkle 2 release into vendor/Sparkle.framework
# and vendor/sparkle-bin/ (for generate_keys, generate_appcast, sign_update).
#
# Usage:
#   ./scripts/fetch_sparkle.sh [version]
#
# Env overrides:
#   SPARKLE_VERSION   Sparkle 2 release tag (default: 2.7.0)
#   SPARKLE_SHA256    Optional expected SHA-256 of Sparkle-<version>.tar.xz
#                     (auto-checked against GitHub Release asset digest when unset)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPARKLE_VERSION="${1:-${SPARKLE_VERSION:-2.7.0}}"
ARCHIVE_NAME="Sparkle-${SPARKLE_VERSION}.tar.xz"
DOWNLOAD_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/${ARCHIVE_NAME}"
API_URL="https://api.github.com/repos/sparkle-project/Sparkle/releases/tags/${SPARKLE_VERSION}"

VENDOR_DIR="${ROOT_DIR}/vendor"
FRAMEWORK_DST="${VENDOR_DIR}/Sparkle.framework"
TOOLS_DST="${VENDOR_DIR}/sparkle-bin"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/diri-sparkle.XXXXXX")"
cleanup() {
    rm -rf "${tmp_dir}"
}
trap cleanup EXIT

archive_path="${tmp_dir}/${ARCHIVE_NAME}"

echo "==> Fetching Sparkle ${SPARKLE_VERSION}"
echo "    URL: ${DOWNLOAD_URL}"
curl -fL --retry 3 --retry-delay 2 --proto '=https' --tlsv1.2 \
    -o "${archive_path}" "${DOWNLOAD_URL}"

actual_sha256="$(shasum -a 256 "${archive_path}" | awk '{print $1}')"
echo "    SHA-256: ${actual_sha256}"

expected_sha256="${SPARKLE_SHA256:-}"
if [[ -z "${expected_sha256}" ]]; then
    expected_sha256="$(curl -fsSL --proto '=https' --tlsv1.2 "${API_URL}" 2>/dev/null \
        | python3 -c '
import json, sys
name = sys.argv[1]
try:
    rel = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for asset in rel.get("assets", []):
    if asset.get("name") == name:
        digest = asset.get("digest") or ""
        if digest.startswith("sha256:"):
            print(digest.split(":", 1)[1].strip().lower())
            break
' "${ARCHIVE_NAME}" || true)"
fi

if [[ -n "${expected_sha256}" ]]; then
    expected_lower="$(printf '%s' "${expected_sha256}" | tr '[:upper:]' '[:lower:]')"
    if [[ "${actual_sha256}" != "${expected_lower}" ]]; then
        echo "error: SHA-256 mismatch for ${ARCHIVE_NAME}" >&2
        echo "  expected: ${expected_lower}" >&2
        echo "  actual:   ${actual_sha256}" >&2
        exit 1
    fi
    echo "==> Verified archive SHA-256 digest"
else
    echo "note: GitHub API digest unavailable; relying on HTTPS + Apple Developer ID codesign verification"
fi

echo "==> Extracting ${ARCHIVE_NAME}"
extract_dir="${tmp_dir}/extract"
mkdir -p "${extract_dir}"
tar -xJf "${archive_path}" -C "${extract_dir}"

if [[ ! -d "${extract_dir}/Sparkle.framework" ]]; then
    echo "error: Sparkle.framework not found inside ${ARCHIVE_NAME}" >&2
    exit 1
fi

echo "==> Verifying Sparkle.framework code signature and architecture"
codesign --verify --deep --strict "${extract_dir}/Sparkle.framework"
archs="$(lipo -archs "${extract_dir}/Sparkle.framework/Versions/B/Sparkle")"
echo "    Architectures: ${archs}"
if [[ "${archs}" != *"arm64"* ]]; then
    echo "error: extracted Sparkle.framework is missing arm64 slice (${archs})" >&2
    exit 1
fi

mkdir -p "${VENDOR_DIR}" "${TOOLS_DST}"
# Keep vendored Sparkle binaries out of git even before root .gitignore is updated.
if [[ ! -f "${VENDOR_DIR}/.gitignore" ]]; then
    printf '*\n' > "${VENDOR_DIR}/.gitignore"
fi

# Always use ditto (never plain cp -r) so macOS .framework symlinks remain intact!
rm -rf "${FRAMEWORK_DST}"
ditto "${extract_dir}/Sparkle.framework" "${FRAMEWORK_DST}"

for tool in generate_appcast generate_keys sign_update; do
    if [[ -x "${extract_dir}/bin/${tool}" ]]; then
        cp "${extract_dir}/bin/${tool}" "${TOOLS_DST}/${tool}"
        chmod +x "${TOOLS_DST}/${tool}"
    fi
done

cat <<EOF

============================================================
  Sparkle ${SPARKLE_VERSION} installed
============================================================
  Framework : ${FRAMEWORK_DST}
  CLI tools : ${TOOLS_DST}

  One-time EdDSA keypair setup (for SUPublicEDKey):
    1. Generate or inspect your Sparkle EdDSA key in macOS Keychain:
         ${TOOLS_DST}/generate_keys
    2. Copy the printed SUPublicEDKey value and pass it via env:
         export DIRI_SPARKLE_PUBLIC_ED_KEY="<base64-public-key>"
    3. Back up the private key securely (or export for CI):
         ${TOOLS_DST}/generate_keys -x sparkle_eddsa_private.key
       Store it in your password manager / CI secret — losing this key
       strands existing Sparkle installs until manual re-download.

  Next step:
    ./scripts/build_release_appcast.sh 2.0.0 200
============================================================
EOF
