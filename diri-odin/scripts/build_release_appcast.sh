#!/usr/bin/env bash
# Package build/Diri.app with Sparkle.framework embedded, sign inside-out,
# create dist/Diri-<version>-arm64.zip, and generate/update dist/appcast.xml.
#
# Usage:
#   ./scripts/build_release_appcast.sh [version] [build_number]
#
# Env overrides:
#   DIRI_VERSION                  Marketing version (default: 2.0.0)
#   DIRI_BUILD_NUMBER             Monotonic CFBundleVersion (default: 200)
#   GH_REPO                       GitHub repo (default: cristicretu/diri)
#   DIRI_BUNDLE_ID                CFBundleIdentifier (default: com.dirijor.diri)
#   DIRI_APPCAST_URL              SUFeedURL (default: GitHub latest appcast.xml)
#   DIRI_DOWNLOAD_URL_PREFIX      Prefix for enclosure URLs in appcast.xml
#   DIRI_SPARKLE_PUBLIC_ED_KEY    Base64 EdDSA public key for SUPublicEDKey
#   DIRI_SPARKLE_KEY_FILE         Optional EdDSA private key file for CI
#   DIRI_SIGN_IDENTITY            "Developer ID Application: ..." (auto-detected)
#   APPLE_NOTARIZATION_KEYCHAIN_PROFILE / NOTARY_PROFILE
#                                 Optional notarytool profile to notarize & staple
#   DIRI_MIN_MACOS                LSMinimumSystemVersion (default: 13.0)
#   DIRI_DIST_DIR                 Output dir (default: ./dist)
#   SKIP_BUILD=1                  Reuse existing build/Diri.app binary
#   ALLOW_UNSIGNED_APPCAST=1      Allow dry-run packaging without an EdDSA key
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

VERSION="${1:-${DIRI_VERSION:-2.0.0}}"
BUILD_NUM="${2:-${DIRI_BUILD_NUMBER:-200}}"

if ! [[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.]+)?$ ]]; then
    echo "error: invalid version '${VERSION}' (expected SemVer e.g. 2.0.0)" >&2
    exit 2
fi
if ! [[ "${BUILD_NUM}" =~ ^[0-9]+$ ]]; then
    echo "error: invalid build number '${BUILD_NUM}' (expected integer e.g. 200)" >&2
    exit 2
fi

GH_REPO="${GH_REPO:-cristicretu/diri}"
TAG="v${VERSION}"
BUNDLE_ID="${DIRI_BUNDLE_ID:-com.dirijor.diri}"
APPCAST_URL="${DIRI_APPCAST_URL:-https://github.com/${GH_REPO}/releases/latest/download/appcast.xml}"
DOWNLOAD_URL_PREFIX="${DIRI_DOWNLOAD_URL_PREFIX:-https://github.com/${GH_REPO}/releases/download/${TAG}/}"
MIN_MACOS="${DIRI_MIN_MACOS:-13.0}"

VENDOR_FW="${ROOT_DIR}/vendor/Sparkle.framework"
SPARKLE_BIN="${ROOT_DIR}/vendor/sparkle-bin"
APP_DIR="${ROOT_DIR}/build/Diri.app"
DIST_DIR="${DIRI_DIST_DIR:-${ROOT_DIR}/dist}"
ZIP_NAME="Diri-${VERSION}-arm64.zip"
ZIP_PATH="${DIST_DIR}/${ZIP_NAME}"
APPCAST_PATH="${DIST_DIR}/appcast.xml"

if [[ ! -d "${VENDOR_FW}" ]]; then
    echo "error: ${VENDOR_FW} not found. Run ./scripts/fetch_sparkle.sh first." >&2
    exit 1
fi

# Resolve SUPublicEDKey from env or macOS Keychain via generate_keys -p
PUBLIC_ED_KEY="${DIRI_SPARKLE_PUBLIC_ED_KEY:-}"
if [[ -z "${PUBLIC_ED_KEY}" && -x "${SPARKLE_BIN}/generate_keys" ]]; then
    PUBLIC_ED_KEY="$("${SPARKLE_BIN}/generate_keys" -p 2>/dev/null | tr -d '[:space:]' || true)"
fi
if [[ -z "${PUBLIC_ED_KEY}" ]]; then
    if [[ "${ALLOW_UNSIGNED_APPCAST:-0}" == "1" ]]; then
        echo "warning: SUPublicEDKey is empty (ALLOW_UNSIGNED_APPCAST=1 dry run)" >&2
    else
        cat >&2 <<EOF
error: DIRI_SPARKLE_PUBLIC_ED_KEY is not set and no Sparkle EdDSA key was found in Keychain.

  Run:
    ${SPARKLE_BIN}/generate_keys
  Then export DIRI_SPARKLE_PUBLIC_ED_KEY="<printed-key>" (or set ALLOW_UNSIGNED_APPCAST=1 for a local dry run).
EOF
        exit 1
    fi
fi

# 1. Build optimized release binary + skeleton Diri.app
if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
    echo "==> Building Diri ${VERSION} (${BUILD_NUM}) via ./build.sh --release"
    ./build.sh --release
fi

EXE_PATH="${APP_DIR}/Contents/MacOS/diri-odin"
if [[ ! -x "${EXE_PATH}" ]]; then
    echo "error: expected executable at ${EXE_PATH}" >&2
    exit 1
fi

# 2. Embed Sparkle.framework in Contents/Frameworks/ (ditto preserves symlinks!)
echo "==> Embedding Sparkle.framework into ${APP_DIR}/Contents/Frameworks/"
mkdir -p "${APP_DIR}/Contents/Frameworks"
rm -rf "${APP_DIR}/Contents/Frameworks/Sparkle.framework"
ditto "${VENDOR_FW}" "${APP_DIR}/Contents/Frameworks/Sparkle.framework"

# 3. Ensure @executable_path/../Frameworks is present in LC_RPATH
if ! otool -l "${EXE_PATH}" | grep -q '@executable_path/../Frameworks'; then
    echo "==> Adding @executable_path/../Frameworks rpath to ${EXE_PATH}"
    install_name_tool -add_rpath "@executable_path/../Frameworks" "${EXE_PATH}"
fi

# 4. Write release Info.plist with Sparkle 2 keys
echo "==> Writing ${APP_DIR}/Contents/Info.plist (bundle=${BUNDLE_ID}, v${VERSION} build ${BUILD_NUM})"
cat > "${APP_DIR}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Diri</string>
    <key>CFBundleExecutable</key>
    <string>diri-odin</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Diri</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUM}</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS}</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>SUFeedURL</key>
    <string>${APPCAST_URL}</string>
    <key>SUPublicEDKey</key>
    <string>${PUBLIC_ED_KEY}</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
    <key>SUAllowsAutomaticUpdates</key>
    <true/>
    <key>SUScheduledCheckInterval</key>
    <integer>21600</integer>
</dict>
</plist>
PLIST
plutil -lint "${APP_DIR}/Contents/Info.plist"

# 5. Inside-out code signing (Sparkle 2 hardened-runtime order; never --deep!)
if [[ -z "${DIRI_SIGN_IDENTITY:-}" ]]; then
    DIRI_SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | grep "Developer ID Application" | head -1 \
        | sed -E 's/.*"(.*)".*/\1/' || true)"
fi
SIGN_ID="${DIRI_SIGN_IDENTITY:--}"
SIGN_FLAGS=(--force)
if [[ "${SIGN_ID}" == "-" ]]; then
    SIGN_FLAGS+=(--timestamp=none)
    echo "==> No Developer ID found; applying ad-hoc signature"
else
    SIGN_FLAGS+=(--options runtime --timestamp)
    echo "==> Signing inside-out with: ${SIGN_ID}"
fi

EMBED_FW="${APP_DIR}/Contents/Frameworks/Sparkle.framework"
SPARKLE_VER="${EMBED_FW}/Versions/B"
for nested in \
    "${SPARKLE_VER}/XPCServices/Installer.xpc" \
    "${SPARKLE_VER}/XPCServices/Downloader.xpc" \
    "${SPARKLE_VER}/Autoupdate" \
    "${SPARKLE_VER}/Updater.app"; do
    if [[ -e "${nested}" ]]; then
        codesign "${SIGN_FLAGS[@]}" --sign "${SIGN_ID}" "${nested}"
    fi
done
codesign "${SIGN_FLAGS[@]}" --sign "${SIGN_ID}" "${EMBED_FW}"

ENTITLEMENTS_ARGS=()
REPO_ENTITLEMENTS="${ROOT_DIR}/../diri/assets/diri.entitlements"
if [[ -f "${REPO_ENTITLEMENTS}" && "${SIGN_ID}" != "-" ]]; then
    ENTITLEMENTS_ARGS=(--entitlements "${REPO_ENTITLEMENTS}")
fi
codesign "${SIGN_FLAGS[@]}" "${ENTITLEMENTS_ARGS[@]}" \
    --identifier "${BUNDLE_ID}" \
    --sign "${SIGN_ID}" \
    "${APP_DIR}"
codesign --verify --deep --strict "${APP_DIR}"

# 6. Optional notarization & stapling (matches diri/scripts/package.sh)
NOTARY_PROFILE="${APPLE_NOTARIZATION_KEYCHAIN_PROFILE:-${APPLE_KEYCHAIN_PROFILE:-${NOTARY_PROFILE:-}}}"
if [[ -n "${NOTARY_PROFILE}" ]]; then
    if [[ "${SIGN_ID}" == "-" ]]; then
        echo "error: notarization requires a Developer ID Application signing identity" >&2
        exit 1
    fi
    echo "==> Notarizing ${APP_DIR} with keychain profile '${NOTARY_PROFILE}'"
    notary_tmp="$(mktemp -d "${TMPDIR:-/tmp}/diri-notary.XXXXXX")"
    notary_zip="${notary_tmp}/Diri-notarize.zip"
    ditto -c -k --sequesterRsrc --keepParent "${APP_DIR}" "${notary_zip}"
    xcrun notarytool submit "${notary_zip}" --keychain-profile "${NOTARY_PROFILE}" --wait
    rm -rf "${notary_tmp}"
    xcrun stapler staple "${APP_DIR}"
    xcrun stapler validate "${APP_DIR}"
fi

# 7. Package Sparkle update archive (Diri-<version>-arm64.zip)
mkdir -p "${DIST_DIR}"
rm -f "${ZIP_PATH}"
echo "==> Archiving ${ZIP_PATH}"
ditto -c -k --sequesterRsrc --keepParent "${APP_DIR}" "${ZIP_PATH}"

# 8. Generate/update appcast.xml via Sparkle's generate_appcast
if [[ -x "${SPARKLE_BIN}/generate_appcast" ]]; then
    if [[ -n "${PUBLIC_ED_KEY}" ]]; then
        echo "==> Generating ${APPCAST_PATH} via generate_appcast"
        # Seed from currently published appcast.xml if local copy doesn't exist yet
        if [[ ! -f "${APPCAST_PATH}" ]]; then
            curl -fsSL "${APPCAST_URL}" -o "${APPCAST_PATH}" 2>/dev/null || rm -f "${APPCAST_PATH}"
        fi
        GEN_ARGS=(
            --download-url-prefix "${DOWNLOAD_URL_PREFIX}"
            -o "${APPCAST_PATH}"
        )
        if [[ -n "${DIRI_SPARKLE_KEY_FILE:-}" ]]; then
            GEN_ARGS+=(--ed-key-file "${DIRI_SPARKLE_KEY_FILE}")
        fi
        "${SPARKLE_BIN}/generate_appcast" "${GEN_ARGS[@]}" "${DIST_DIR}"
    else
        echo "==> Skipping generate_appcast (no EdDSA key configured)"
    fi
else
    echo "warning: ${SPARKLE_BIN}/generate_appcast not found; skipping appcast generation" >&2
fi

# 9. Emit SHA256SUMS for release verification
(
    cd "${DIST_DIR}"
    files=("${ZIP_NAME}")
    [[ -f "appcast.xml" ]] && files+=("appcast.xml")
    shasum -a 256 "${files[@]}" > SHA256SUMS
    shasum -a 256 -c SHA256SUMS
)

ZIP_SIZE="$(du -h "${ZIP_PATH}" | awk '{print $1}')"
cat <<EOF

============================================================
  Diri ${VERSION} (build ${BUILD_NUM}) Sparkle release ready
============================================================
  App bundle : ${APP_DIR}
  Archive    : ${ZIP_PATH} (${ZIP_SIZE})
  Appcast    : ${APPCAST_PATH}
  Feed URL   : ${APPCAST_URL}
  Bundle ID  : ${BUNDLE_ID}

  Publish to GitHub Releases:
    gh release create ${TAG} \\
      "${ZIP_PATH}" \\
      "${APPCAST_PATH}" \\
      "${DIST_DIR}/SHA256SUMS" \\
      --repo "${GH_REPO}" \\
      --title "Diri ${VERSION}"
============================================================
EOF
