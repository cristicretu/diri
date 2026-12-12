#!/usr/bin/env bash
# Prints a folder holding Diri 1.0's Rust workspace (`diri/`), for the tests that build 1.0's own
# updater: scripts/rehearse_cutover.sh and scripts/go_back_e2e.py. 1.0's code left this branch;
# it lives on at its release tags.
#
# env: DIRI_UPDATER_SRC  a checkout of the 1.0 repo to use as it is (it must have diri/crates/diri-updater)
#      DIRI_UPDATER_REF  otherwise, the tag to take it from (default v0.12.0, the first with the
#                        Diri 2 beta channel). It is extracted once with `git archive` into
#                        ${TMPDIR:-/tmp}/diri1-src-<ref>; nothing in the checkout changes.
set -euo pipefail
if [[ -n "${DIRI_UPDATER_SRC:-}" ]]; then
    echo "${DIRI_UPDATER_SRC}"
    exit 0
fi
ref="${DIRI_UPDATER_REF:-v0.12.0}"
[[ "${ref}" =~ ^[A-Za-z0-9._/-]+$ ]] || { echo "error: odd DIRI_UPDATER_REF ${ref}" >&2; exit 1; }
root="$(cd "$(dirname "$0")/../.." && pwd)"
out="${TMPDIR:-/tmp}/diri1-src-${ref//\//-}"
if [[ ! -f "${out}/diri/crates/diri-updater/src/lib.rs" ]]; then
    git -C "${root}" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null \
        || { echo "error: no ${ref} here; run git fetch --tags, or set DIRI_UPDATER_SRC" >&2; exit 1; }
    rm -rf "${out}.part" && mkdir -p "${out}.part"
    git -C "${root}" archive "${ref}" diri/Cargo.toml diri/rust-toolchain.toml diri/crates diri/vendor \
        | tar -x -C "${out}.part"
    rm -rf "${out}" && mv "${out}.part" "${out}"
fi
echo "${out}"
