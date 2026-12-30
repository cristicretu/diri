#!/usr/bin/env bash
# Builds Diri's Linux packages for this machine's architecture into dist/linux/ (run it on Linux):
#   diri_<version>_<amd64|arm64>.deb           installs /usr/lib/diri, /usr/bin/diri, the menu entry
#   diri_<version>_<x86_64|aarch64>.AppImage   one file that runs without installing
# Diri 1.0's packages had the same names and places, so installing the .deb upgrades 1.0's.
# It publishes nothing.
#
# usage: scripts/package_linux.sh <version>        (from diri-odin/; e.g. 2.0.1 or 2.0.1-beta.3)
# needs: build_linux.sh's tools, zig (the remote host helpers), dpkg-dev, squashfs-tools, curl,
#        imagemagick
# env:   DIRI_BUILD_TAG   names the build (default g<short sha>)
#        SKIP_BUILD=1     package build/linux, build/cua-linux and build/host as they are
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:?usage: package_linux.sh <version>}"
[[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || { echo "version must be X.Y.Z or X.Y.Z-pre" >&2; exit 1; }
[[ "$(uname -s)" == Linux ]] || { echo "error: build the Linux packages on Linux" >&2; exit 1; }
case "$(uname -m)" in
    x86_64) ARCH=x86_64 DEB_ARCH=amd64 ;;
    aarch64) ARCH=aarch64 DEB_ARCH=arm64 ;;
    *) echo "error: $(uname -m) is not a supported architecture" >&2; exit 1 ;;
esac
for tool in dpkg-deb dpkg-shlibdeps mksquashfs curl convert sha256sum; do
    command -v "${tool}" >/dev/null || { echo "error: ${tool} is required" >&2; exit 1; }
done
export DIRI_BUILD_TAG="${DIRI_BUILD_TAG:-g$(git rev-parse --short HEAD)}"
DEB_VERSION="${VERSION/-/\~}" # 2.0.1~beta.3 sorts before 2.0.1, as the prerelease should
OUT=dist/linux
WORK="build/package-linux"

# AppImage's runtime: the ELF that mounts the image and starts AppRun. Pinned by checksum.
RUNTIME_TAG=20251108
case "${ARCH}" in
    x86_64) RUNTIME_SHA=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d ;;
    aarch64) RUNTIME_SHA=00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444 ;;
esac

if [[ -z "${SKIP_BUILD:-}" ]]; then
    DIRI_VERSION="${VERSION}" ./build_linux.sh --release
    cua/build.sh --release --linux-helpers-only
    rm -rf build/host
    host/build.sh
fi
[[ -x build/linux/diri-odin && -f build/host/manifest.tsv ]] || { echo "error: no build to package" >&2; exit 1; }
cua_src=build/linux/cua
cua_helpers=build/cua-linux
[[ -x "${cua_src}/diri-cua" && -f "${cua_src}/browser-extension/manifest.json" ]] ||
    { echo "error: no computer-use engine to package" >&2; exit 1; }
scripts/helper_manifest.sh check "${cua_helpers}"
for p in linux-amd64 linux-arm64 windows-amd64; do
    grep -q "^${p}	" build/host/manifest.tsv || { echo "error: no ${p} host helper" >&2; exit 1; }
done

rm -rf "${WORK}"; mkdir -p "${WORK}" "${OUT}"

# One tree, the .deb's; the AppImage is the same tree plus AppRun.
root="${WORK}/root"
lib="${root}/usr/lib/diri"
install -d -m 0755 "${lib}/host" "${lib}/licenses" "${root}/usr/bin" "${root}/usr/share/applications" "${root}/usr/share/doc/diri"
install -m 0755 build/linux/diri-odin "${lib}/diri-odin"
while IFS=$'\t' read -r _ _ _ file; do
    install -m 0755 "build/host/${file}" "${lib}/host/${file}"
done < build/host/manifest.tsv
install -m 0644 build/host/manifest.tsv "${lib}/host/manifest.tsv"
install -Dm0755 "${cua_src}/diri-cua" "${lib}/cua/diri-cua"
install -m 0755 -t "${lib}/cua" "${cua_helpers}"/diri-cua-linux-{amd64,arm64}
install -m 0644 "${cua_helpers}/manifest.tsv" "${lib}/cua/manifest.tsv"
cp -R "${cua_src}/browser-extension" "${lib}/cua/"
find "${lib}/cua/browser-extension" -type d -exec chmod 0755 {} +
find "${lib}/cua/browser-extension" -type f -exec chmod 0644 {} +
if [[ -x build/whatsapp/diri-whatsapp ]]; then
    install -d -m 0755 "${lib}/whatsapp"
    install -m 0755 build/whatsapp/diri-whatsapp "${lib}/whatsapp/diri-whatsapp"
fi
if [[ -x build/telegram/diri-telegram ]]; then
    install -d -m 0755 "${lib}/telegram"
    install -m 0755 build/telegram/diri-telegram "${lib}/telegram/diri-telegram"
fi
if [[ -x build/obsidian/diri-obsidian ]]; then
    install -d -m 0755 "${lib}/obsidian"
    install -m 0755 build/obsidian/diri-obsidian "${lib}/obsidian/diri-obsidian"
fi
install -m 0644 ../LICENSE ../NOTICE ../docs/third-party/*.txt "${lib}/licenses/"
install -m 0644 ../LICENSE "${root}/usr/share/doc/diri/copyright"
printf '%s-%s\n' "${VERSION}" "${DIRI_BUILD_TAG}" > "${lib}/build-id"
chmod 0644 "${lib}/build-id"
ln -s ../lib/diri/diri-odin "${root}/usr/bin/diri"
install -m 0644 packaging/linux/diri.desktop "${root}/usr/share/applications/diri.desktop"
for s in 16 32 48 64 128 256 512; do
    d="${root}/usr/share/icons/hicolor/${s}x${s}/apps"
    install -d -m 0755 "${d}"
    convert assets/icon.png -resize "${s}x${s}" "${d}/diri.png"
    chmod 0644 "${d}/diri.png"
done

# ── .deb ──────────────────────────────────────────────────────────────────────
# The libraries it links, with the versions this machine's glibc and friends require.
mkdir -p "${WORK}/shlibs/debian"
printf 'Source: diri\n\nPackage: diri\nArchitecture: any\n' > "${WORK}/shlibs/debian/control"
depends="$(cd "${WORK}/shlibs" && dpkg-shlibdeps -O \
    -e"${OLDPWD}/${lib}/diri-odin" -e"${OLDPWD}/${lib}/cua/diri-cua" | sed -n 's/^shlibs:Depends=//p')"
[[ -n "${depends}" ]] || { echo "error: dpkg-shlibdeps found no dependencies" >&2; exit 1; }
deb_root="${WORK}/deb"
cp -a "${root}" "${deb_root}"
install -d -m 0755 "${deb_root}/DEBIAN"
cat > "${deb_root}/DEBIAN/control" <<EOF
Package: diri
Version: ${DEB_VERSION}
Architecture: ${DEB_ARCH}
Maintainer: Cristi Cretu
Installed-Size: $(du -sk --exclude=DEBIAN "${deb_root}" | cut -f1)
Depends: ${depends}
Recommends: curl, git, xdg-utils, ffmpeg, pulseaudio-utils | pipewire-bin | alsa-utils, python3-gi, gir1.2-atspi-2.0, tesseract-ocr
Section: devel
Priority: optional
Homepage: https://github.com/cristicretu/diri
Description: Run and watch coding agents
 Diri runs coding agents such as Claude Code and Codex in chats and
 terminals that keep running when the window closes.
EOF
DEB="${OUT}/diri_${VERSION}_${DEB_ARCH}.deb"
dpkg-deb --root-owner-group -Zxz --build "${deb_root}" "${DEB}"

# ── AppImage ──────────────────────────────────────────────────────────────────
appdir="${WORK}/Diri.AppDir"
cp -a "${root}" "${appdir}"
install -m 0755 packaging/linux/AppRun "${appdir}/AppRun"
cp packaging/linux/diri.desktop "${appdir}/diri.desktop"
cp "${root}/usr/share/icons/hicolor/256x256/apps/diri.png" "${appdir}/diri.png"
ln -s diri.png "${appdir}/.DirIcon"
runtime="${WORK}/runtime"
curl -fsSL -o "${runtime}" "https://github.com/AppImage/type2-runtime/releases/download/${RUNTIME_TAG}/runtime-${ARCH}"
echo "${RUNTIME_SHA}  ${runtime}" | sha256sum -c --quiet
mksquashfs "${appdir}" "${WORK}/image.squashfs" -root-owned -noappend -comp zstd -quiet
APPIMAGE="${OUT}/diri_${VERSION}_${ARCH}.AppImage"
cat "${runtime}" "${WORK}/image.squashfs" > "${APPIMAGE}"
chmod 0755 "${APPIMAGE}"

ls -l "${DEB}" "${APPIMAGE}"
