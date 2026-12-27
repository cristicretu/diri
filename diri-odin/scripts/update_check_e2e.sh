#!/usr/bin/env bash
# The updater against the real Sparkle and a feed on 127.0.0.1, with no window: what each kind of
# check says, that nothing of Sparkle's own ever appears, that a staged update installs on quit, that
# a small update (make_deltas.sh) is used when it can be and the whole one when not, and that a staged
# app is run once ahead of time.
#
# The app is a stand-in (scripts/update_check/main.m) around the app's own src/sparkle_bridge.m, in
# a scratch folder, with its own bundle id and a signing key made for the run. It is started by
# path, never opened, and never reopens itself. Needs build/sparkle (build.sh --release fetches it).
set -uo pipefail
umask 022 # Sparkle only patches apps with ordinary modes
cd "$(dirname "$0")/.."
[[ -d build/sparkle/Sparkle.framework ]] || { echo "run ./build.sh --release first"; exit 2; }
work="$(mktemp -d "${TMPDIR:-/tmp}/diri-updcheck.XXXXXX")"
work="$(cd "${work}" && pwd -P)"
id="com.diri.updcheck.t$$"
name="updcheck$$"
app="${work}/app/${name}.app"
exe="${app}/Contents/MacOS/updcheck"
port=$((20000 + RANDOM % 20000))
real_home="${HOME}"
server=""
home="${work}/home" # the app's; Sparkle's helper is started by launchd, so it uses the real one
finish() {
    [[ -n "${server}" ]] && kill "${server}" 2>/dev/null
    chmod -R u+w "${work}" 2>/dev/null
    defaults delete "${id}" >/dev/null 2>&1
    rm -rf "${real_home}/Library/Caches/${id}" "${real_home}/Library/HTTPStorages/${id}" "${real_home}/Library/Preferences/${id}.plist" "${work}"
}
trap finish EXIT
bad=0
check() { if [[ "$2" == "$3" ]]; then echo "ok    $1"; else printf 'FAIL  %s\n  got:  %s\n  want: %s\n' "$1" "$2" "$3"; bad=1; fi; }

# A key for this run only.
openssl genpkey -algorithm ed25519 -out "${work}/key.pem" 2>/dev/null
openssl pkey -in "${work}/key.pem" -outform DER | tail -c 32 | base64 > "${work}/key.txt"
pub="$(openssl pkey -in "${work}/key.pem" -pubout -outform DER | tail -c 32 | base64)"

mkdir -p "${work}/app" "${work}/feed" "${work}/home"
clang -O1 -g "-DWARM_LOG=\"${work}/warm.log\"" -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra scripts/update_check/main.m src/sparkle_bridge.m \
    -framework Cocoa -framework Security -o "${work}/updcheck" || exit 1

bundle() { # path build
    mkdir -p "$1/Contents/MacOS" "$1/Contents/Frameworks"
    cp "${work}/updcheck" "$1/Contents/MacOS/updcheck"
    ditto build/sparkle/Sparkle.framework "$1/Contents/Frameworks/Sparkle.framework"
    cat > "$1/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>updcheck</string>
    <key>CFBundleIdentifier</key><string>${id}</string>
    <key>CFBundleName</key><string>${name}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>2.0.$2</string>
    <key>CFBundleVersion</key><string>$2</string>
    <key>LSBackgroundOnly</key><true/>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>SUFeedURL</key><string>http://127.0.0.1:${port}/appcast.xml</string>
    <key>SUPublicEDKey</key><string>${pub}</string>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUAutomaticallyUpdate</key><true/>
    <key>SUAllowsAutomaticUpdates</key><true/>
    <key>SUScheduledCheckInterval</key><integer>21600</integer>
</dict></plist>
PLIST
    codesign --force --deep --sign - "$1" 2>/dev/null
    # An ad hoc signature names only itself. This one names the app, as a Developer ID's does, so
    # the next version counts as signed by the same people.
    [[ -z "${3:-}" ]] || codesign --force --sign - -r="designated => identifier \"${id}\"" "$1" 2>/dev/null
}
fresh() { chmod -R u+w "${work}/app" 2>/dev/null; rm -rf "${app}"; bundle "${app}" 200 "${1:-}"; }
build_of() { /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "${app}/Contents/Info.plist"; }

bundle "${work}/new/${name}.app" 201
ditto -c -k --sequesterRsrc --keepParent "${work}/new/${name}.app" "${work}/feed/201.zip"
sig="$(build/sparkle/bin/sign_update -p --ed-key-file "${work}/key.txt" "${work}/feed/201.zip")"
size="$(stat -f %z "${work}/feed/201.zip")"
feed() { # build signature url extra deltas
    cat > "${work}/feed/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>t</title>
<item><title>t</title><sparkle:version>$1</sparkle:version><sparkle:shortVersionString>2.0.$1</sparkle:shortVersionString>${4:-}
<enclosure url="http://127.0.0.1:${port}/$3" sparkle:edSignature="$2" length="${size}" type="application/octet-stream"/>${5:-}</item>
</channel></rss>
XML
}
serve() {
    python3 -I -m http.server "${port}" --bind 127.0.0.1 --directory "${work}/feed" >>"${work}/server.log" 2>&1 &
    server=$!
    disown "${server}"
    for _ in $(seq 1 50); do curl -fs -o /dev/null "http://127.0.0.1:${port}/" && return; sleep 0.1; done
    echo "no server"; exit 1
}
# The states a run went through, on one line.
run() {
    env -i HOME="${home}" CFFIXED_USER_HOME="${home}" PATH=/usr/bin:/bin TMPDIR="${TMPDIR:-/tmp}" "${exe}" "$@" >"${work}/out.log" 2>"${work}/err.log"
    local code=$?
    { grep -v '^draws' "${work}/out.log"; [[ ${code} == 0 ]] || echo "exit ${code}"; } | paste -sd, - | sed 's/,/, /g'
}

serve
fresh
feed 200 "${sig}" 201.zip
check "up to date" "$(run check)" "idle, checking, up-to-date"
check "checked twice in a row" "$(run check --twice)" "idle, checking, up-to-date, checking, up-to-date"
check "asked before Sparkle settled in, during its own check" "$(run check --now)" "idle, checking, up-to-date"
check "its own check finds nothing: silent" "$(run wait 4)" "idle"
check "  and nothing was drawn for it" "$(grep draws "${work}/out.log")" "draws 0"

feed 201 "${sig}" 201.zip "<sparkle:minimumSystemVersion>99.0</sparkle:minimumSystemVersion>"
check "needs a newer macOS" "$(run check)" "idle, checking, old-macos 2.0.201"
feed 201 "${sig}" missing.zip
check "the download is missing" "$(run check)" "idle, checking, downloading 2.0.201, install-failed 2.0.201"
feed 201 "$(printf 'A%.0s' {1..86})==" 201.zip
check "a signature that isn't ours is refused" "$(run check)" "idle, checking, downloading 2.0.201, install-failed 2.0.201"
sleep 1; check "  and nothing was installed" "$(build_of)" 200
printf 'not a feed' > "${work}/feed/appcast.xml"
check "a broken feed" "$(run check)" "idle, checking, check-failed"
check "a broken feed, its own check: silent" "$(run wait 4)" "idle"
kill "${server}"; server=""; sleep 0.3
check "feed unreachable" "$(run check)" "idle, checking, check-failed"
check "feed unreachable, asked twice" "$(run check --twice)" "idle, checking, check-failed, checking, check-failed"
check "feed unreachable, its own check: silent" "$(run wait 4)" "idle"

serve
feed 201 "${sig}" 201.zip
staged() { # title, args...
    fresh
    check "$1" "$(run check "${@:2}")" "idle, checking, downloading 2.0.201, ready 2.0.201"
    env -i HOME="${work}/home" "${work}/watch" windows 4 >"${work}/w.log" 2>&1; check "  no window while it installs" "$?" 0
    check "  installed on quit" "$(build_of)" 201
    check "  and not reopened" "$(pgrep -f "${exe}" | wc -l | tr -d ' ')" 0
}
cp "${work}/updcheck" "${work}/watch"
staged "found: downloaded, verified, staged"
staged "found, asked during Sparkle's own check" --now
staged "found, a version skipped in the old window" --skip 201
staged "found, background downloads turned off in the old window" --no-auto
fresh
check "its own check, downloads turned off: waits for Install" "$(run wait 6 --no-auto)" "idle, available 2.0.201"
check "  Install: downloaded, verified, staged" "$(run check --now --no-auto --install)" "idle, checking, downloading 2.0.201, ready 2.0.201"
sleep 3
fresh
check "its own check stages quietly" "$(run wait 12)" "idle, downloading 2.0.201, ready 2.0.201"
sleep 3; check "  installed on quit" "$(build_of)" 201

# Needs a password: never asked for one here, so this stops at "Install".
fresh
chmod a-w "${app}" "${app}/Contents"
check "Diri's folder isn't writable: downloaded, then waits for Install" "$(run check)" "idle, checking, downloading 2.0.201, available 2.0.201"
check "  its own check: the same, without a prompt" "$(run wait 12)" "idle, downloading 2.0.201, available 2.0.201"
chmod u+w "${app}" "${app}/Contents"; check "  untouched" "$(build_of)" 200

# Small updates, made by the script a release uses. The zip of build 200 stands in for the last release.
fresh
ditto -c -k --sequesterRsrc --keepParent "${app}" "${work}/feed/200.zip"
cat > "${work}/before.xml" <<XML
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
<sparkle:version>200</sparkle:version><sparkle:shortVersionString>2.0.200</sparkle:shortVersionString>
<enclosure url="http://127.0.0.1:${port}/200.zip" sparkle:edSignature="$(build/sparkle/bin/sign_update -p --ed-key-file "${work}/key.txt" "${work}/feed/200.zip")" length="1"/></item></channel></rss>
XML
DIRI_SPARKLE_KEY_FILE="${work}/key.txt" DIRI_DOWNLOAD_URL_PREFIX="http://127.0.0.1:${port}/" \
    scripts/make_deltas.sh "${work}/new/${name}.app" "${work}/before.xml" "${work}/deltas" >"${work}/deltas.log" 2>&1 || cat "${work}/deltas.log"
small="diri-2.0.201-from-2.0.200.delta"
check "a small update is made for the last release" "$(ls "${work}/deltas" | paste -sd' ' -)" "deltas.xml ${small}"
printf '<rss><channel/></rss>' > "${work}/empty.xml"
DIRI_WITHDRAWN="${work}/before.xml" DIRI_SPARKLE_KEY_FILE="${work}/key.txt" DIRI_DOWNLOAD_URL_PREFIX="http://127.0.0.1:${port}/" \
    scripts/make_deltas.sh "${work}/new/${name}.app" "${work}/empty.xml" "${work}/deltas2" >"${work}/deltas2.log" 2>&1 || cat "${work}/deltas2.log"
check "  and for one that was taken back" "$(ls "${work}/deltas2" | paste -sd' ' -)" "deltas.xml ${small}"
cp "${work}/deltas/${small}" "${work}/feed/"
lines="<sparkle:deltas>$(cat "${work}/deltas/deltas.xml")</sparkle:deltas>"
fetched() { grep -oE 'GET /[^ ]+' "${work}/server.log" | grep -v appcast | sed 's|GET /||' | paste -sd' ' -; }
small_update() { # title, what is downloaded
    : > "${work}/server.log"
    check "$1" "$(run check)" "idle, checking, downloading 2.0.201, ready 2.0.201"
    sleep 3; check "  installed on quit" "$(build_of)" 201
    codesign --verify --deep --strict "${app}" 2>/dev/null; check "  its signature holds" "$?" 0
    check "  downloaded" "$(fetched)" "$2"
}
feed 201 "${sig}" 201.zip "" "${lines}"
small_update "a small update: downloaded, verified, staged" "${small}"
fresh; echo changed > "${app}/Contents/Resources.txt"
small_update "the app was changed on disk: the whole one instead" "${small} 201.zip"
fresh; feed 201 "${sig}" 201.zip "" "$(sed -E 's/(deltaFrom="200" sparkle:edSignature=")[^"]{8}/\1AAAAAAAA/' <<<"${lines}")"
small_update "the small update isn't signed by us: the whole one instead" "${small} 201.zip"
fresh; chmod 700 "${app}/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"; feed 201 "${sig}" 201.zip "" "${lines}"
small_update "a release with private files (2.0.17 and before): the whole one" "201.zip"

# The staged app's first run. Every update above was signed by "someone else": none was run.
feed 201 "${sig}" 201.zip
check "a staged app somebody else signed is never run" "$(cat "${work}/warm.log" 2>/dev/null)" ""
fresh named
home="${real_home}" # it looks where the helper staged the app, under this run's own bundle id
check "one we signed is run once while it waits" "$(run check)" "idle, checking, downloading 2.0.201, ready 2.0.201"
sleep 3
check "  from where it was staged" "$(sed -E 's|.*/(org.sparkle-project.Sparkle/Installation)/[^/]+/[^/]+/|\1/*/*/|' "${work}/warm.log" 2>/dev/null | sort -u)" \
    "org.sparkle-project.Sparkle/Installation/*/*/${name}.app/Contents/MacOS/updcheck"
check "  installed on quit" "$(build_of)" 201

sleep 1
check "no helper left running" "$(pgrep -f "${id}|${work}/app" | wc -l | tr -d ' ')" 0
check "no launchd job left" "$(launchctl list | grep -c "${id}")" 0
[[ ${bad} == 0 ]] && echo "all good"
exit ${bad}
