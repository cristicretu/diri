#!/usr/bin/env bash
# scripts/helper_manifest.sh on made-up helpers. Appended bytes stand in for codesign, so this runs anywhere.
set -euo pipefail
cd "$(dirname "$0")"
tool=./helper_manifest.sh
dir="$(mktemp -d)"
trap 'rm -rf "${dir}"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

: > "${dir}/manifest.tsv"
for p in darwin-arm64 linux-amd64; do
    echo "helper for ${p}" > "${dir}/host-${p}"
    printf '%s\t0123456789abcdef\t%s\thost-%s\n' "${p}" "$(shasum -a 256 "${dir}/host-${p}" | cut -d' ' -f1)" "${p}" >> "${dir}/manifest.tsv"
done
linux_row="$(grep '^linux' "${dir}/manifest.tsv")"

"${tool}" check "${dir}" || fail "fresh helpers match"
echo signature >> "${dir}/host-darwin-arm64"
"${tool}" check "${dir}" 2>/dev/null && fail "a helper signed after hashing passed the check"
"${tool}" update "${dir}" host-darwin-arm64
"${tool}" check "${dir}" || fail "updated helper matches"
[[ "$(grep '^linux' "${dir}/manifest.tsv")" == "${linux_row}" ]] || fail "update touched another row"
[[ "$(cut -f1,2,4 "${dir}/manifest.tsv" | head -1)" == $'darwin-arm64\t0123456789abcdef\thost-darwin-arm64' ]] || fail "update changed more than the sha256"
"${tool}" update "${dir}" manifest.tsv 2>/dev/null && fail "updated a file the manifest doesn't list"
rm "${dir}/host-linux-amd64"
"${tool}" check "${dir}" 2>/dev/null && fail "a missing helper passed the check"
echo "helper manifest: ok"
