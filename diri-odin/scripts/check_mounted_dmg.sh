#!/usr/bin/env bash
# dmgbuild can change a signed app after the ZIP and the pre-layout checks.
# Verify the app a first-time user actually drags out of the finished image.
set -euo pipefail
image="${1:?DMG path}"
app_name="${2:?app basename, including .app}"
archive="${3:-}" # The release path supplies the companion ZIP.
version="${4:-}"
build="${5:-}"
case "${app_name}" in */*) exit 2 ;; *.app) ;; *) exit 2 ;; esac
[[ -f "${image}" ]] || { echo "error: missing image: ${image}" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/diri-dmg.XXXXXX")"
mp="${work}/image"
mounted=0
cleanup() {
    if [[ "${mounted}" == 1 ]]; then
        # A scanner may still be reading the app. Never force an eject.
        for delay in 0 1 2 3; do
            sleep "${delay}"
            if hdiutil detach "${mp}" >/dev/null; then mounted=0; break; fi
        done
        [[ "${mounted}" == 0 ]] || { echo "error: could not detach ${mp}" >&2; exit 1; }
    fi
    if [[ -d "${mp}" ]]; then rmdir "${mp}"; fi
    rm -rf -- "${work}/copy" "${work}/unpacked"
    rmdir "${work}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
mkdir "${mp}"
hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "${mp}" "${image}" >/dev/null
mounted=1
app="${mp}/${app_name}"
verify_app() {
    local target="$1"
    [[ -d "${target}" && ! -L "${target}" ]] || { echo "error: missing app: ${target}" >&2; exit 1; }
    local path mode
    # Signing alone does not ensure the copied helper can execute. A
    # private build umask once left the installed app owner-only.
    for path in Contents/MacOS/diri-odin Contents/Resources/cua/diri-cua; do
        mode="$(stat -f '%Lp' "${target}/${path}")"
        (( (8#${mode} & 0555) == 0555 )) || { echo "error: expected a readable executable: ${target}/${path} (${mode})" >&2; exit 1; }
    done
    codesign --verify --deep --strict --verbose=2 "${target}"
    if [[ -z "${SKIP_NOTARIZE:-}" ]]; then
        spctl --assess --type execute -vv "${target}"
        xcrun stapler validate "${target}"
    fi
}
verify_app "${app}"
# A matched pair may still be the wrong release.
plist="${app}/Contents/Info.plist"
if [[ -n "${version}" && "$(plutil -extract CFBundleShortVersionString raw -o - "${plist}")" != "${version}" ]]; then
    echo "error: expected app version ${version}" >&2; exit 1
fi
if [[ -n "${build}" && "$(plutil -extract CFBundleVersion raw -o - "${plist}")" != "${build}" ]]; then
    echo "error: expected app build ${build}" >&2; exit 1
fi

# Preserve the metadata a user's drag to Applications would copy, without
# touching an installed app. Check the update ZIP against the same payload.
copy="${work}/copy/${app_name}"
mkdir "${work}/copy"
ditto "${app}" "${copy}"
verify_app "${copy}"
if [[ -n "${archive}" ]]; then
    ditto -x -k "${archive}" "${work}/unpacked"
    zipped="${work}/unpacked/${app_name}"
    verify_app "${zipped}"
    for path in Contents/Info.plist Contents/MacOS/diri-odin Contents/Resources/cua/diri-cua; do
        cmp "${app}/${path}" "${copy}/${path}"
        cmp "${app}/${path}" "${zipped}/${path}"
    done
fi
