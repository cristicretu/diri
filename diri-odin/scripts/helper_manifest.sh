#!/usr/bin/env bash
# Keeps manifest.tsv (platform, build id, sha256, file) true to the helpers next to it. The app
# refuses to put a helper on a host when its bytes don't match, and signing changes the bytes.
#
# usage: scripts/helper_manifest.sh update <dir> <file>   after signing <file>: write its new sha256
#        scripts/helper_manifest.sh check <dir>...        fail unless every listed helper matches
set -euo pipefail

fail() { echo "error: $*" >&2; exit 1; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

case "${1:-}" in
update)
    dir="${2:?dir}"; file="${3:?file}"
    manifest="${dir}/manifest.tsv"
    new="$(sha "${dir}/${file}")"
    tmp="$(mktemp)"
    trap 'rm -f "${tmp}"' EXIT
    awk -F'\t' -v OFS='\t' -v file="${file}" -v sha="${new}" \
        '$4 == file { $3 = sha; n++ } { print } END { exit n ? 0 : 1 }' "${manifest}" > "${tmp}" \
        || fail "${manifest} doesn't list ${file}"
    cat "${tmp}" > "${manifest}" # keeps the file's mode
    ;;
check)
    shift
    [[ $# -gt 0 ]] || fail "check needs a folder"
    for dir in "$@"; do
        manifest="${dir}/manifest.tsv"
        [[ -s "${manifest}" ]] || fail "no ${manifest}"
        while IFS=$'\t' read -r platform _ want file || [[ -n "${platform}" ]]; do
            [[ -n "${file}" && -f "${dir}/${file}" ]] || fail "${manifest}: no file for ${platform}"
            got="$(sha "${dir}/${file}")"
            [[ "${got}" == "${want}" ]] || fail "${dir}/${file} doesn't match manifest.tsv (${got}, listed as ${want})"
        done < "${manifest}"
    done
    ;;
*)
    fail "usage: helper_manifest.sh update <dir> <file> | check <dir>..."
    ;;
esac
