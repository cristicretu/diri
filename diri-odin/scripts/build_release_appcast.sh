#!/usr/bin/env bash
# Writes Diri Odin's Sparkle feed (odin-appcast.xml) with a signed entry for one update zip.
#
# The zip is a signed, notarized, stapled "Diri Odin.app" (scripts/package_beta.sh makes it). Its
# EdDSA signature comes from Sparkle's sign_update, which reads the private key from the login
# keychain: item "https://sparkle-project.org", account "ed25519" (the key the Swift Dirijor app
# shipped with; its public half is scripts/sparkle_ed_public_key.txt). The key is never printed or
# copied. The signature is verified against the committed public key before the feed is written.
#
# Earlier entries are kept from the published feed (or DIRI_APPCAST_BASE), so testers on any older
# build see the newest. The feed is Odin's own and never mixes with Diri 1.0's appcast.json.
#
# Usage: scripts/build_release_appcast.sh <app> <zip> <out.xml>
# Env:   DIRI_RELEASE_TAG          release holding the zip (default odin-v<short version>)
#        DIRI_DOWNLOAD_URL_PREFIX  default https://github.com/cristicretu/diri/releases/download/<tag>/
#        DIRI_APPCAST_BASE         feed file to extend (default: download the published feed)
#        DIRI_DELTAS_XML           <enclosure> lines of the small updates (make_deltas.sh)
#        DIRI_FEED_URL             published feed (default: the app's SUFeedURL)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:?usage: build_release_appcast.sh <app> <zip> <out.xml>}"
ZIP="${2:?zip}"
OUT="${3:?out.xml}"
SIGN_UPDATE="${ROOT_DIR}/build/sparkle/bin/sign_update"
[[ -x "${SIGN_UPDATE}" ]] || "${ROOT_DIR}/scripts/fetch_sparkle.sh"

plist="${APP}/Contents/Info.plist"
pl() { /usr/libexec/PlistBuddy -c "Print :$1" "${plist}" 2>/dev/null || true; }
build="$(pl CFBundleVersion)"
short="$(pl CFBundleShortVersionString)"
label="$(pl DiriBuildLabel)"
min_os="$(pl LSMinimumSystemVersion)"
feed_url="${DIRI_FEED_URL:-$(pl SUFeedURL)}"
app_key="$(pl SUPublicEDKey)"
pub_key="$(tr -d '[:space:]' < "${ROOT_DIR}/scripts/sparkle_ed_public_key.txt")"
[[ "${build}" =~ ^[0-9]+$ ]] || { echo "error: CFBundleVersion '${build}' is not an integer" >&2; exit 1; }
[[ -n "${feed_url}" ]] || { echo "error: ${APP} has no SUFeedURL (build with DIRI_UPDATES=1)" >&2; exit 1; }
[[ "${app_key}" == "${pub_key}" ]] || { echo "error: the app's SUPublicEDKey is not scripts/sparkle_ed_public_key.txt" >&2; exit 1; }

tag="${DIRI_RELEASE_TAG:-odin-v${short}}"
prefix="${DIRI_DOWNLOAD_URL_PREFIX:-https://github.com/cristicretu/diri/releases/download/${tag}/}"
zip_name="$(basename "${ZIP}")"

# "sparkle:edSignature="…" length="…"" from the keychain key.
sig_attrs="$("${SIGN_UPDATE}" "${ZIP}")"
sig="$(printf '%s' "${sig_attrs}" | sed -E 's/.*sparkle:edSignature="([^"]+)".*/\1/')"
len="$(printf '%s' "${sig_attrs}" | sed -E 's/.*length="([0-9]+)".*/\1/')"
[[ "${len}" == "$(stat -f %z "${ZIP}")" ]] || { echo "error: sign_update length mismatch" >&2; exit 1; }
# The keychain key must be the one every installed build trusts (SUPublicEDKey), and the
# signature must verify with it.
keychain_pub="$("${ROOT_DIR}/build/sparkle/bin/generate_keys" -p 2>/dev/null | tr -d '[:space:]')"
[[ "${keychain_pub}" == "${pub_key}" ]] || { echo "error: the keychain's Sparkle key is not scripts/sparkle_ed_public_key.txt" >&2; exit 1; }
"${SIGN_UPDATE}" --verify "${ZIP}" "${sig}" >/dev/null
echo "==> EdDSA signature verifies with SUPublicEDKey"

base="${DIRI_APPCAST_BASE:-}"
tmp_base=""
if [[ -z "${base}" ]]; then
    tmp_base="$(mktemp "${TMPDIR:-/tmp}/odin-appcast.XXXXXX")"
    if curl -fsSL --proto '=https' "${feed_url}" -o "${tmp_base}" 2>/dev/null; then
        base="${tmp_base}"
    else
        echo "==> No published feed at ${feed_url}; starting a new one"
    fi
fi

name="$(pl CFBundleName)"
title="${name} ${short}"
# Every beta is 2.0.0 to macOS; people see which one it is.
[[ "${label}" == beta* ]] && short="${short} ${label%% (*}" && title="${name} ${short}"
python3 -I - "${OUT}" "${base}" "${build}" "${short}" "${title}" "${min_os}" "${prefix}${zip_name}" "${sig}" "${len}" "${DIRI_DELTAS_XML:-}" <<'PY'
import sys, re, datetime
from xml.sax.saxutils import escape, quoteattr
out, base, build, short, title, min_os, url, sig, length, deltas = sys.argv[1:]
items = []
if base:
    xml = open(base, encoding="utf-8").read()
    for it in re.findall(r"<item>.*?</item>", xml, re.S):
        v = re.search(r"<sparkle:version>(\d+)</sparkle:version>", it)
        if v and v.group(1) != build:
            # Only the newest entry is installed, so only it needs its small updates.
            items.append((int(v.group(1)), re.sub(r"\s*<sparkle:deltas>.*?</sparkle:deltas>", "", it, flags=re.S)))
date = datetime.datetime.now(datetime.timezone.utc).strftime("%a, %d %b %Y %H:%M:%S +0000")
small = open(deltas, encoding="utf-8").read().rstrip() if deltas else ""
if small:
    small = f"\n      <sparkle:deltas>\n{small}\n      </sparkle:deltas>"
new = f"""<item>
      <title>{escape(title)}</title>
      <pubDate>{date}</pubDate>
      <sparkle:version>{build}</sparkle:version>
      <sparkle:shortVersionString>{escape(short)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{escape(min_os)}</sparkle:minimumSystemVersion>
      <enclosure url={quoteattr(url)} sparkle:edSignature={quoteattr(sig)} length="{length}" type="application/octet-stream"/>{small}
    </item>"""
items.append((int(build), new))
items.sort(key=lambda x: -x[0])
items = items[:10]  # the newest is what Sparkle installs; a few more keep the history readable
body = "\n    ".join(it for _, it in items)
open(out, "w", encoding="utf-8").write(f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Diri Odin</title>
    {body}
  </channel>
</rss>
""")
PY
[[ -n "${tmp_base}" ]] && rm -f "${tmp_base}"
plutil -lint "${OUT}" >/dev/null 2>&1 || xmllint --noout "${OUT}"
echo "==> ${OUT}: build ${build} -> ${prefix}${zip_name}"
