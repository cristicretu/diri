#!/usr/bin/env bash
# Rehearses the cut-over on this Mac without touching the installed app or its data: a copy of
# Diri 1.0 in a scratch folder is updated to the Odin build by 1.0's own updater code, then
# Odin's first launch and the daemon are checked. One command, repeatable. The way back has its own:
# scripts/go_back_e2e.py.
#
# usage: scripts/rehearse_cutover.sh [<packaged cut-over dir>]
#        The argument is an output folder of scripts/package_cutover.sh; without it, one is built.
# env:   DIRI1_APP         1.0 app to copy (default: the installed diri.app; read only)
#        DIRI_UPDATER_SRC  a checkout of the 1.0 repo whose updater is used. It must be 0.12's,
#                          the one with the Diri 2 beta channel (default: tag v0.12.0, through
#                          scripts/diri1_updater_src.sh; DIRI_UPDATER_REF picks another tag)
#        KEEP=1            keep the scratch folder
#
# What it never does: open, Finder or `lsregister -f` on a scratch bundle, launchctl, windows,
# notarization, publishing. Nothing is run from a bundle before its signature verifies and it has
# no quarantine mark (runnable), because macOS answers those with an alert on the person's screen.
# What it can't show (permission prompts, Login Items, a real restart) is in docs/cutover.md,
# "By hand, on a second account".
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
VERSION="${DIRI_VERSION:-2.0.0}"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/dcut.XXXXXX")" && pwd -P)"
# Short, because a unix socket's path may have 103 bytes and 1.0's folder holds one.
H="$(cd "$(mktemp -d /tmp/dcut.XXXXXX)" && pwd -P)"; APPS="${WORK}/Applications"; APP="${APPS}/diri.app"; PREV="${APP}.diri-previous"
SOCK="${H}/.diri-odin/d.sock"
mkdir -p "${H}/.diri-odin" "${APPS}" "${WORK}/feed"
chmod 700 "${H}/.diri-odin"
pids=()
failed=0

ok() { echo "ok    $*"; }
bad() { echo "FAIL  $*"; failed=$((failed + 1)); }
check() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then ok "${what}"; else bad "${what}"; fi; }
pl() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null; }
req() { codesign -d -r- "$1" 2>/dev/null | sed -n 's/^designated => //p'; }

# Guard for every launch from a scratch bundle.
runnable() {
    codesign --verify --deep --strict "$1" 2>/dev/null || { echo "refusing to run from $1: broken signature" >&2; exit 1; }
    if xattr -lr "$1" 2>/dev/null | grep -q com.apple.quarantine; then echo "refusing to run from $1: quarantined" >&2; exit 1; fi
}
# A clean environment: no session variables of the Diri this may run in, scratch HOME, no launchd.
D1="${H}/Library/Application Support/Dirijor"
CLEAN=(env -i HOME="${H}" TMPDIR="${TMPDIR:-/tmp}" PATH=/usr/bin:/bin:/usr/sbin:/sbin SHELL=/bin/sh LANG=en_US.UTF-8
    DIRI_OFFSCREEN=1 DIRI_DAEMON_NO_LAUNCHD=1 DIRI_DAEMON_NO_REHOME=1 DIRIJOR_APP_SUPPORT="${D1}" DIRIJOR_SOCKET="${D1}/daemon.sock")
clean() { "${CLEAN[@]}" "$@"; }
snapshot() { (cd "${D1}" && find . -type f ! -name '.DS_Store' -print0 | sort -z | xargs -0 shasum -a 256); }
alive() { kill -0 "$1" 2>/dev/null; }

cleanup() {
    set +e
    local p
    for p in "${pids[@]+"${pids[@]}"}"; do alive "${p}" && kill "${p}" 2>/dev/null; done
    # macOS notes every bundle a program ran from in Launch Services: forget these paths only.
    for p in "${APP}" "${PREV}" "${APPS}/Diri Odin.app" "${WORK}/fixture.app" "${WORK}/odin.app"; do "${LSREGISTER}" -u "${p}" >/dev/null 2>&1; done
    if [[ -n "${KEEP:-}" ]]; then echo "Scratch folders: ${WORK} ${H}"; else rm -rf "${WORK}" "${H}"; fi
    return 0
}
trap cleanup EXIT
trap 'echo "FAIL  the rehearsal stopped at line ${LINENO}" >&2' ERR

# ── Inputs ───────────────────────────────────────────────────────────────────
DIRI1="${DIRI1_APP:-}"
if [[ -z "${DIRI1}" ]]; then
    for a in /Applications/diri.app "${HOME}/Applications/diri.app"; do [[ -x "${a}/Contents/MacOS/diri" ]] && DIRI1="${a}" && break; done
fi
[[ -d "${DIRI1}" ]] || { echo "error: no Diri 1.0 app; set DIRI1_APP" >&2; exit 1; }
UPDATER_SRC="$("${HERE}/diri1_updater_src.sh")"
grep -q 'diri2_beta_feed_url' "${UPDATER_SRC}/diri/crates/diri-updater/src/lib.rs" \
    || { echo "error: the updater in ${UPDATER_SRC} has no Diri 2 beta channel; set DIRI_UPDATER_SRC" >&2; exit 1; }
PKG="${1:-}"
if [[ -z "${PKG}" ]]; then
    PKG="${WORK}/package"
    DIRI1_APP="${DIRI1}" DIRI_CUTOVER_OUT="${PKG}" SKIP_CHANNEL_CHECK=1 "${HERE}/package_cutover.sh" "${VERSION}" >"${WORK}/package.log" 2>&1 \
        || { tail -20 "${WORK}/package.log" >&2; exit 1; }
fi
ZIP="$(ls "${PKG}/diri-${VERSION}"-*.zip 2>/dev/null || true)"
[[ -f "${ZIP}" && -f "${PKG}/appcast-diri2-beta.json" ]] || { echo "error: no package in ${PKG}" >&2; exit 1; }

echo "== Diri 1.0 as a person has it"
ditto --noqtn "${DIRI1}" "${APP}"
runnable "${APP}"
OLD_REQ="$(req "${APP}")"; OLD_VERSION="$(pl "${APP}" CFBundleShortVersionString)"; OLD_INODE="$(stat -f %i "${APP}")"
ok "copy of Diri ${OLD_VERSION} at ${APP}"
# 1.0's data: the made-up home the welcome's renders use, plus one agent schedule
# whose next run is far away, so nothing starts an agent here.
ditto --noqtn "${PKG}/diri.app" "${WORK}/fixture.app"
runnable "${WORK}/fixture.app"
clean "${WORK}/fixture.app/Contents/MacOS/diri-odin" --render-welcome "${WORK}/fixture" >"${WORK}/fixture.log" 2>&1
mkdir -p "${H}/Library/Application Support"
ditto "${WORK}/fixture/home/code" "${H}/code"
ditto "${WORK}/fixture/home/Library/Application Support/Dirijor" "${D1}"
LC_ALL=C sed -i '' "s#${WORK}/fixture/home#${H}#g" "${D1}/state.json"
due=$(( ($(date +%s) + 200 * 86400) * 1000 ))
sqlite3 "${D1}/schedules-v1.sqlite" "CREATE TABLE schedules_v1 (id TEXT PRIMARY KEY, record TEXT NOT NULL);
INSERT INTO schedules_v1 VALUES ('sched_r', '{\"id\":\"sched_r\",\"title\":\"Daily\",\"when\":{\"kind\":\"cron\",\"expr\":\"0 9 * * *\"},\"spawn\":{\"kind\":{\"claudeCode\":{}},\"cwd\":\"${H}\",\"initialPrompt\":\"x\"},\"enabled\":true,\"createdAt\":1.0,\"revision\":1,\"nextDue\":${due}.0}');"
snapshot >"${WORK}/data.before"

echo "== 1.0's updater, against a local feed"
mkdir -p "${WORK}/harness/src" "${WORK}/tls"
cp "${HERE}/cutover_rehearsal/main.rs" "${WORK}/harness/src/main.rs"
cp "${UPDATER_SRC}/diri/rust-toolchain.toml" "${WORK}/harness/"
cat >"${WORK}/harness/Cargo.toml" <<TOML
[package]
name = "rehearse"
version = "0.0.0"
edition = "2024"
[dependencies]
diri-updater = { path = "${UPDATER_SRC}/diri/crates/diri-updater" }
[workspace]
TOML
command -v cargo >/dev/null || PATH="${HOME}/.cargo/bin:${PATH}"
export CARGO_TARGET_DIR="${TMPDIR:-/tmp}/diri-cutover-rehearsal-target"
(cd "${WORK}/harness" && cargo build --quiet) 2>"${WORK}/cargo.log" || { tail -20 "${WORK}/cargo.log" >&2; exit 1; }
REHEARSE="${CARGO_TARGET_DIR}/debug/rehearse"

openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost -addext subjectAltName=DNS:localhost \
    -keyout "${WORK}/tls/key.pem" -out "${WORK}/tls/cert.pem" >/dev/null 2>&1
cp "${ZIP}" "${WORK}/feed/"
python3 -I "${HERE}/cutover_rehearsal/feed_server.py" "${WORK}/feed" "${WORK}/tls/cert.pem" "${WORK}/tls/key.pem" "${WORK}/port" >/dev/null 2>&1 &
pids+=($!); disown
for _ in $(seq 1 100); do [[ -s "${WORK}/port" ]] && break; sleep 0.05; done
HOST="localhost:$(cat "${WORK}/port")"
python3 -I - "${PKG}/appcast-diri2-beta.json" "${WORK}/feed" "${HOST}" "${OLD_VERSION}" <<'PY'
import json, sys
beta, feed, host, old = sys.argv[1:]
row = json.load(open(beta))["releases"][0]
row["url"] = f"https://{host}/" + row["url"].rsplit("/", 1)[1]
one = {"version": old, "url": f"https://{host}/diri-{old}-universal.zip", "size": 1, "sha256": "0" * 64, "minimum_system_version": "15.0"}
json.dump({"feed_version": 1, "releases": [one]}, open(f"{feed}/appcast.json", "w"))
# The beta's row in everyone's feed too, as if by mistake: without its "everyone" mark it reaches no one.
json.dump({"feed_version": 1, "releases": [row, dict(one, architectures=["arm64", "x86_64"])]}, open(f"{feed}/appcast-v2.json", "w"))
json.dump({"feed_version": 1, "releases": [row]}, open(f"{feed}/appcast-diri2-beta.json", "w"))
print(" ".join(row["architectures"]), file=open(f"{feed}/../archs", "w"))
json.dump({"feed_version": 1, "releases": []}, open(f"{feed}/nightly.json", "w"))
PY
CACHE="${H}/Library/Caches/diri/updates"
up() { CURL_CA_BUNDLE="${WORK}/tls/cert.pem" "${REHEARSE}" "$@"; }
offered() { up check "${APP}" "${HOST}" "${CACHE}" "$1" "$2"; }
check "Stable is offered nothing" test "$(offered stable arm64)" = none
check "Nightly is offered nothing" test "$(offered nightly arm64)" = none
for cpu in arm64 x86_64; do
    want=none; [[ " $(cat "${WORK}/archs") " == *" ${cpu} "* ]] && want="${VERSION}"
    check "the Diri 2 beta channel on ${cpu} is offered: ${want}" test "$(offered diri2_beta "${cpu}")" = "${want}"
done

# Gatekeeper, on its own: the same question 1.0 asks.
notarized=0
spctl --assess --type execute "${PKG}/diri.app" >/dev/null 2>&1 && notarized=1
verdict="$(up stage "${APP}" "${HOST}" "${CACHE}" diri2_beta || true)"
if [[ "${notarized}" -eq 1 ]]; then
    [[ "${verdict}" == accepted* ]] && ok "1.0 accepts the notarized build" || bad "1.0 refused the notarized build: ${verdict}"
else
    if [[ "${verdict}" == *"Gatekeeper rejected the download"* && "${verdict}" == *"Unnotarized Developer ID"* ]]; then
        ok "1.0 refuses this build, and only because it is NOT NOTARIZED (a release build must be: NOTARIZE=1)"
    else
        bad "expected only Gatekeeper's notarization refusal, got: ${verdict}"
    fi
fi
check "nothing changed while it was refused" test "$(stat -f %i "${APP}")" = "${OLD_INODE}"

echo "== The swap, with a 1.0 program running from the old bundle"
mkfifo "${WORK}/mcp.in"
# Not through clean(): $! must be the program itself, not a subshell around it.
"${CLEAN[@]}" "${APP}/Contents/Resources/bin/dirijor-mcp" <"${WORK}/mcp.in" >"${WORK}/mcp.out" 2>/dev/null &
MCP=$!; pids+=("${MCP}"); disown
exec 7>"${WORK}/mcp.in"
sleep 0.5
check "a 1.0 helper runs from the old bundle" alive "${MCP}"
log="$(up install "${APP}" "${HOST}" "${CACHE}" diri2_beta)"
for _ in $(seq 1 200); do [[ "$(pl "${APP}" CFBundleExecutable || true)" == "diri-odin" ]] && break; sleep 0.1; done
sleep 0.5
if [[ "$(pl "${APP}" CFBundleExecutable)" != "diri-odin" ]]; then bad "the swap happened"; cat "${log}" >&2; exit 1; fi
ok "swapped in place at ${APP}"
runnable "${APP}"
check "version ${VERSION}" test "$(pl "${APP}" CFBundleShortVersionString)" = "${VERSION}"
check "bundle id com.dirijor.diri" test "$(pl "${APP}" CFBundleIdentifier)" = com.dirijor.diri
check "meets 1.0's signing requirement" codesign --verify --deep --strict -R="${OLD_REQ}" "${APP}"
check "has the same requirement itself, which macOS keys permissions to" test "$(req "${APP}")" = "${OLD_REQ}"
check "higher CFBundleVersion than 1.0" python3 -c 'import sys; v=lambda s:[int(x) for x in s.split(".")]; sys.exit(v(sys.argv[1])<=v(sys.argv[2]))' "$(pl "${APP}" CFBundleVersion)" "$(pl "${DIRI1}" CFBundleVersion)"
check "1.0's bin/ is inside, byte for byte" diff -r "${DIRI1}/Contents/Resources/bin" "${APP}/Contents/Resources/bin"
check "the wake helper's plist is inside, byte for byte" cmp "${DIRI1}/Contents/Library/LaunchDaemons/com.dirijor.diri.wake.plist" "${APP}/Contents/Library/LaunchDaemons/com.dirijor.diri.wake.plist"
check "the wake helper keeps 1.0's signature" test "$(codesign -dvvv "${APP}/Contents/Resources/bin/diri-wake-helper" 2>&1 | grep ^CDHash=)" = "$(codesign -dvvv "${DIRI1}/Contents/Resources/bin/diri-wake-helper" 2>&1 | grep ^CDHash=)"
for key in NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription NSUserNotificationUsageDescription; do
    check "declares ${key}" test -n "$(pl "${APP}" "${key}")"
done
check "declares the same links and documents" test "$(plutil -extract CFBundleURLTypes json -o - "${APP}/Contents/Info.plist" | python3 -c 'import json,sys;print(json.dumps(json.load(sys.stdin),sort_keys=True))')$(plutil -extract CFBundleDocumentTypes json -o - "${APP}/Contents/Info.plist" | python3 -c 'import json,sys;print(json.dumps(json.load(sys.stdin),sort_keys=True))')" \
    = "$(plutil -extract CFBundleURLTypes json -o - "${DIRI1}/Contents/Info.plist" | python3 -c 'import json,sys;print(json.dumps(json.load(sys.stdin),sort_keys=True))')$(plutil -extract CFBundleDocumentTypes json -o - "${DIRI1}/Contents/Info.plist" | python3 -c 'import json,sys;print(json.dumps(json.load(sys.stdin),sort_keys=True))')"
ent() { codesign -d --entitlements - --xml "$1" 2>/dev/null | plutil -convert json -o - - ; }
check "the same entitlements" test "$(ent "${APP}")" = "$(ent "${DIRI1}")"
check "the old bundle waits at diri.app.diri-previous" test "$(pl "${PREV}" CFBundleShortVersionString)" = "${OLD_VERSION}"
check "the 1.0 helper is still running" alive "${MCP}"
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"rehearsal","version":"1"}}}'
echo "${INIT}" >&7
for _ in $(seq 1 50); do [[ -s "${WORK}/mcp.out" ]] && break; sleep 0.1; done
check "and answers" grep -q '"result"' "${WORK}/mcp.out"
exec 7>&-
check "the same path starts 1.0's helper from the new bundle" grep -q '"result"' <(echo "${INIT}" | clean "${APP}/Contents/Resources/bin/dirijor-mcp" 2>/dev/null)
clean "${APP}/Contents/Resources/bin/dirijor" list >"${WORK}/cli.out" 2>&1 || true
if pgrep -f "${WORK}.*dirijord-rs" >/dev/null; then bad "dirijor started 1.0's Engine"; else ok "dirijor with no Engine fails and does not start one"; fi

echo "== First launch of Odin on 1.0's data"
clean DIRI_RENDER_HOME="${H}" "${APP}/Contents/MacOS/diri-odin" --render-welcome "${WORK}/first" >"${WORK}/first.log" 2>&1 || true
line="$(grep -a '^rendered into' "${WORK}/first.log" || true)"
if [[ "${line}" =~ sessions\ ([0-9]+),\ projects\ ([0-9]+) ]] && (( BASH_REMATCH[1] > 0 && BASH_REMATCH[2] > 0 )); then
    ok "the welcome runs and brings over ${BASH_REMATCH[1]} sessions in ${BASH_REMATCH[2]} projects"
else
    bad "the first launch brought nothing over"; tail -5 "${WORK}/first.log" >&2
fi
snapshot >"${WORK}/data.app"
check "1.0's data is unchanged, byte for byte, after the app" cmp "${WORK}/data.before" "${WORK}/data.app"

echo "== The daemon, shared with a beta"
BETA="${APPS}/Diri Odin.app" # stands in for com.diri.odin: another path, the same daemon folder
ditto --noqtn "${APP}" "${BETA}"
runnable "${BETA}"
"${CLEAN[@]}" "${BETA}/Contents/MacOS/diri-odin" --daemon --sock "${SOCK}" --state "${H}/.diri-odin/state.json" >"${WORK}/daemon.log" 2>&1 &
DAEMON=$!; pids+=("${DAEMON}"); disown
for _ in $(seq 1 100); do [[ -S "${SOCK}.term" ]] && break; sleep 0.05; done
check "a terminal started by a link runs its argv" python3 -I "${HERE}/cutover_rehearsal/terminal.py" "${SOCK}" dtrehearsal /bin/sh -c 'echo "$1" >>"$0"; exec sleep 600' "${WORK}/ran" 'a;b $(c)'
sleep 0.5
check "with every character as given" test "$(cat "${WORK}/ran" 2>/dev/null)" = 'a;b $(c)'
clean "${APP}/Contents/MacOS/diri-odin" --daemon-upgrade --force --sock "${SOCK}" --state "${H}/.diri-odin/state.json" >"${WORK}/upgrade.log" 2>&1 || true
"${LSREGISTER}" -u "${BETA}" >/dev/null 2>&1 || true
rm -rf "${BETA}"
exe_of() { python3 -I - "${SOCK}" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.settimeout(5)
s.sendall(b'{"op":"daemon_status"}\n')
buf = b""
while True:
    buf += s.recv(65536)
    for line in buf.split(b"\n")[:-1]:
        o = json.loads(line)
        if o.get("ev") == "daemon_status": print(o["pid"], o["exe"]); sys.exit()
PY
}
check "the daemon moved to the new copy, same process" test "$(exe_of)" = "${DAEMON} ${APP}/Contents/MacOS/diri-odin"
check "its terminal kept running, and the link did not run again" test "$(wc -l <"${WORK}/ran" | tr -d ' ')" = 1
check "attaching again reaches it with the old copy deleted" python3 -I "${HERE}/cutover_rehearsal/terminal.py" "${SOCK}" dtrehearsal

sleep 1
snapshot >"${WORK}/data.daemon"
changed="$({ diff "${WORK}/data.before" "${WORK}/data.daemon" || true; } | sed -n 's/^[<>] [0-9a-f]*  //p' | sort -u)"
record="$(sqlite3 -readonly "${D1}/schedules-v1.sqlite" 'SELECT record FROM schedules_v1')"
if [[ "${changed}" == "./schedules-v1.sqlite" && "${record}" == *'"enabled":false'* && "${record}" == *takenByDiriOdin* ]]; then
    ok "the daemon changed one file of 1.0's: its schedules are off there because they run here now"
elif [[ -z "${changed}" ]]; then
    bad "the daemon did not take over 1.0's schedule"
else
    bad "the daemon changed more than 1.0's schedules: ${changed}"
fi
clean "${APP}/Contents/MacOS/diri-odin" --daemon-stop --force --sock "${SOCK}" >/dev/null 2>&1 || true
"${CLEAN[@]}" "${APP}/Contents/MacOS/diri-odin" --daemon --sock "${SOCK}" --state "${H}/.diri-odin/state.json" >>"${WORK}/daemon.log" 2>&1 &
pids+=($!); disown
sleep 1
check "after a restart the terminal comes back" python3 -I "${HERE}/cutover_rehearsal/terminal.py" "${SOCK}" dtrehearsal
sleep 0.5
check "as a plain shell: the link's command does not run again" test "$(wc -l <"${WORK}/ran" | tr -d ' ')" = 1
clean "${APP}/Contents/MacOS/diri-odin" --daemon-stop --force --sock "${SOCK}" >/dev/null 2>&1 || true

echo "== Going back to 1.0"
mv "${APP}" "${WORK}/odin.app" && mv "${PREV}" "${APP}"
runnable "${APP}"
check "Diri ${OLD_VERSION} is back by one rename, whole and signed" test "$(pl "${APP}" CFBundleShortVersionString)/$(pl "${APP}" CFBundleExecutable)/$(req "${APP}")" = "${OLD_VERSION}/diri/${OLD_REQ}"
check "and byte for byte the app it was" diff -r "${DIRI1}" "${APP}"

echo
if (( failed )); then echo "${failed} check(s) failed"; KEEP="${KEEP:-1}"; exit 1; fi
echo "Every check passed."
[[ "${notarized}" -eq 1 ]] || echo "Not covered: this build is not notarized, so 1.0 would refuse it as it is. Its Gatekeeper step was skipped for the swap only."
echo "Still to check by hand on a second macOS account: docs/cutover.md."
