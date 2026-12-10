#!/usr/bin/env bash
# Keeps a release executable's debug symbols and takes them out of what ships.
#
#   build/symbols/<UUID>/diri-odin.dSYM   every release build
#   $DIRI_SYMBOLS_DIR/<UUID>/…            packaged builds too (DIRI_UPDATES=1), since build/ is
#                                         thrown away; default ~/Library/Developer/diri-symbols
#
# The UUID is the executable's LC_UUID. Stripping and signing don't change it, so a crash report's
# "uuid" finds the symbols: scripts/symbolicate.sh <report>.
#
# usage: scripts/dsym.sh <executable>      (built with -debug; run before signing)
set -euo pipefail
cd "$(dirname "$0")/.."
bin="${1:?usage: dsym.sh <executable>}"

uuid_of() { dwarfdump --uuid "$1" | awk 'NR==1 {print $2}'; }
uuid="$(uuid_of "${bin}")"
[[ "${uuid}" =~ ^[0-9A-F-]{36}$ ]] || { echo "dsym.sh: no UUID in ${bin}" >&2; exit 1; }

# odin -debug already ran dsymutil; run it only when that one isn't there or isn't this build's.
made="${bin}.dSYM"
if [[ ! -d "${made}" || "$(uuid_of "${made}")" != "${uuid}" ]]; then
    rm -rf "${made}"
    dsymutil "${bin}" -o "${made}"
fi
dwarf="${made}/Contents/Resources/DWARF/$(basename "${bin}")"
grep -qa 'main\.odin' "${dwarf}" || { echo "dsym.sh: ${made} has no line tables; build with -debug" >&2; exit 1; }

dest="build/symbols/${uuid}"
rm -rf "${dest}"
mkdir -p "${dest}"
mv "${made}" "${dest}/diri-odin.dSYM"
if [[ "${DIRI_UPDATES:-}" == "1" ]]; then
    keep="${DIRI_SYMBOLS_DIR:-${HOME}/Library/Developer/diri-symbols}/${uuid}"
    rm -rf "${keep}"
    mkdir -p "${keep}"
    cp -Rc "${dest}/diri-odin.dSYM" "${keep}/" 2>/dev/null || cp -R "${dest}/diri-odin.dSYM" "${keep}/"
    echo "==> Symbols for ${uuid} kept in ${keep}"
fi

strip "${bin}"
if [[ "$(uuid_of "${bin}")" != "${uuid}" ]]; then
    echo "dsym.sh: stripping changed the UUID" >&2
    exit 1
fi
