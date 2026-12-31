#!/usr/bin/env bash
# Releases Diri X.Y.Z to everyone, Mac first, then Linux and Windows (docs/cutover.md, "Everyone";
# docs/releasing.md). One command for what was done by hand for 2.0.2 to 2.0.4.
#
#   scripts/release.sh X.Y.Z --notes <file>        the whole release
#                                                  <file> is the GitHub release body; write it with the
#                                                  changelog skill (.claude/skills/changelog/SKILL.md)
#   scripts/release.sh X.Y.Z --desktop-only        finish Linux and Windows after a failed build
#   scripts/release.sh X.Y.Z --notes <file> --resume
#                                                  the tag is pushed but the Mac half failed: build
#                                                  the tag's commit and release it
#   scripts/release.sh X.Y.Z --notes <file> --hold  everything up to the first public step, then stop:
#                                                  the notarized app is there to be tried by hand, and
#                                                  Linux and Windows wait in a draft
#   scripts/release.sh X.Y.Z --publish [--notes <file>]
#                                                  release what --hold left, the same files, nothing
#                                                  built again
# options: --dry-run    check and build everything locally, print every publishing command, run none
#          --allow-red  release even if the Odin checks on main failed (prints a warning)
#          --skip-agent claude|codex|gemini
#                       release although that agent wasn't asked (its service is down, or this Mac
#                       isn't signed in to it); never because it failed
# env:     DIRI1_APP    a published Diri 1.0 diri.app (0.12 or later); its bin/ goes into the Mac app.
#                       Required except with --desktop-only.
#          SKIP_BUILD=1 with --dry-run: don't build the Mac app, only print the command
#          DIRI_RELEASE_WORK  where the build checkout and packages go (default $TMPDIR/diri-release-X.Y.Z)
#
# What happens, in order:
#  1. Checks: gh signed in, notes, 1.0 app, version above the newest odin-v release, neither
#     odin-vX.Y.Z nor vX.Y.Z exists, and the Odin checks (linux, macos, windows) passed on the
#     commit being built; pending checks are waited for.
#  2. A new worktree of origin/main at that fixed commit, in a temp folder (never your checkout). This
#     Mac starts to build, sign and notarize there (~4 min, package_cutover.sh --odin: the slim build;
#     Diri 1.0 stays pinned to 2.0.4 and Sparkle takes it on from there, docs/cutover.md) while the
#     checks above finish. As soon as it is built, Claude, Codex and Gemini each answer one message in
#     it (agents_live_check.py). Nothing leaves this Mac but Apple's notarization until both passed.
#  3. Once they have, the odin-vX.Y.Z tag is pushed to that commit, so odin-release.yml builds Linux
#     and Windows (~7 min).
#  4. Mac, as soon as it is notarized: every copy that is out, those of a release that was taken back
#     (withdrawn.xml) too, must be offered it (check_update_offer.py). Then the odin-vX.Y.Z release
#     (or the draft the workflow made, if it was first), 1.0's feeds copied forward and the release
#     made GitHub's latest, diri-appcast.xml on odin-latest (the moment Mac installs are offered it),
#     the vX.Y.Z release for Homebrew, check_release_channels.py. appcast-v2.json (Diri 1.0's offer) is never touched.
#  5. Linux and Windows: waits for the workflow, checks every file odin-release.json names against
#     the release (size, SHA-256, URL) and SHA256SUMS-linux-windows, then uploads odin-release.json
#     to odin-latest. If the workflow failed, the Mac release stays, odin-release.json is not
#     uploaded (installed Linux and Windows copies stay where they are), and it prints what failed
#     and the command that finishes the release.
#  6. Asks https://telemetry.diri.sh/latest until it reports the new version.
set -euo pipefail
# All of it in one block, which bash reads before running: a checkout that changes under a
# running release (git pull, an edit) can't make it run half of two versions.
{
REPO="cristicretu/diri"
LATEST_URL="https://telemetry.diri.sh/latest"
REQUIRED_CHECKS="linux macos windows" # jobs of .github/workflows/odin-platforms.yml

fail() { echo "error: $*" >&2; exit 1; }
say() { echo "==> $*"; }
usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

VERSION=""; NOTES=""; DRY=""; HOLD=""; ALLOW_RED=""; SKIP_AGENTS=(); MODE=full
while [[ $# -gt 0 ]]; do
    case "$1" in
        --notes) NOTES="${2:?--notes needs a file}"; shift ;;
        --dry-run) DRY=1 ;;
        --allow-red) ALLOW_RED=1 ;;
        --skip-agent) SKIP_AGENTS+=(--skip "${2:?--skip-agent needs claude, codex or gemini}"); shift ;;
        --desktop-only) MODE=desktop ;;
        --resume) MODE=resume ;;
        --hold) HOLD=1 ;;
        --publish) MODE=publish ;;
        -h|--help) usage ;;
        -*) fail "unknown option $1" ;;
        *) [[ -z "${VERSION}" ]] || fail "one version only"; VERSION="$1" ;;
    esac
    shift
done
[[ -n "${VERSION}" ]] || usage
[[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version must be X.Y.Z"
(( ${VERSION%%.*} >= 2 )) || fail "version must be 2.0.0 or later"
[[ -z "${HOLD}" || "${MODE}" == full || "${MODE}" == resume ]] || fail "--hold goes with a release that is still to be built"
TAG="odin-v${VERSION}"
BREW_TAG="v${VERSION}"
BASE="diri-${VERSION}-mac"

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(git -C "${SCRIPTS}" rev-parse --show-toplevel)"
WORK="${DIRI_RELEASE_WORK:-${TMPDIR:-/tmp}/diri-release-${VERSION}}"
WORK="${WORK%/}"
SRC="${WORK}/src"
OUT="${WORK}/out"
HELD="${WORK}/held" # what --hold leaves for --publish: the commit, the notes and the files' checksums
mkdir -p "${WORK}"
exec > >(tee -a "${WORK}/release.log") 2>&1
START=$(date +%s)
MAC_BUILD="" # the Mac build's process, while it runs
BUILT_MARK="" # the file it leaves once the app can be run
stamp() { local s=$(( $(date +%s) - START )); printf '%d:%02d' $((s / 60)) $((s % 60)); }

# Publishing goes through here: with --dry-run it is printed, never run.
publish() {
    if [[ -n "${DRY}" ]]; then
        printf '  would run:'; printf ' %q' "$@"; printf '\n'
    else
        printf '  [%s]' "$(stamp)"; printf ' %q' "$@"; printf '\n'
        "$@"
    fi
}

ver_gt() { python3 -I -c 'import sys; a, b = (tuple(map(int, v.split("."))) for v in sys.argv[1:]); sys.exit(0 if a > b else 1)' "$1" "$2"; }
remote_tag_sha() { git -C "${REPO_DIR}" ls-remote origin "refs/tags/$1" | awk '{print $1}' | head -1; }
release_json() { gh release view "$1" --repo "${REPO}" --json "$2" -q "$3" 2>/dev/null; }

# --- 1. Checks ---------------------------------------------------------------------------------

gh auth status >/dev/null 2>&1 || fail "gh is not signed in (gh auth login)"
export GH_TOKEN="${GH_TOKEN:-$(gh auth token)}" # the checks below also ask GitHub without gh: 60 an hour otherwise

desktop_published() {
    gh release download odin-latest --repo "${REPO}" -p odin-release.json -O - 2>/dev/null \
        | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["version"])'
}

if [[ "${MODE}" == publish ]]; then
    [[ -s "${HELD}/commit" ]] || fail "nothing is held for ${VERSION} in ${WORK}; start with --hold"
    [[ -n "${NOTES}" ]] || NOTES="${HELD}/notes.md"
    (cd "${OUT}" && shasum -a 256 -c "${HELD}/SHA256SUMS") || fail "the packages in ${OUT} are not the ones that were held (above)"
fi
if [[ "${MODE}" != desktop ]]; then
    [[ -n "${NOTES}" ]] || fail "--notes <file> is required: the release notes"
    [[ -s "${NOTES}" ]] || fail "notes file ${NOTES} is missing or empty"
    NOTES="$(cd "$(dirname "${NOTES}")" && pwd)/$(basename "${NOTES}")"
    if [[ "${MODE}" != publish ]]; then
        [[ -n "${DIRI1_APP:-}" ]] || fail "set DIRI1_APP to a published Diri 1.0 diri.app (0.12 or later, from the v0.12.0 release): its bin/ ships inside the Mac app"
        DIRI1_APP="$(cd "${DIRI1_APP}" 2>/dev/null && pwd || echo "${DIRI1_APP}")"
        [[ -x "${DIRI1_APP}/Contents/Resources/bin/dirijord-rs" ]] || fail "DIRI1_APP=${DIRI1_APP} is not a Diri 1.0 app (no Contents/Resources/bin/dirijord-rs)"
        one_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${DIRI1_APP}/Contents/Info.plist")"
        [[ "${one_id}" == com.dirijor.diri ]] || fail "DIRI1_APP is ${one_id}, not com.dirijor.diri"
    fi

    # Newest odin-vX.Y.Z that is out (drafts don't count).
    PUBLISHED="$(gh release list --repo "${REPO}" --limit 200 --json tagName,isDraft \
        -q '.[] | select(.isDraft | not) | .tagName' | sed -n 's/^odin-v\([0-9]*\.[0-9]*\.[0-9]*\)$/\1/p' \
        | python3 -I -c 'import sys; v = sorted((tuple(map(int, l.split("."))) for l in sys.stdin.read().split()), reverse=True); print(".".join(map(str, v[0])) if v else "0.0.0")')"
    ver_gt "${VERSION}" "${PUBLISHED}" || fail "${VERSION} is not above the published ${PUBLISHED}"
    say "${VERSION} is above the published ${PUBLISHED}"
    # A release that was taken back has left the feed, but not the Macs that run it.
    gh release download odin-latest --repo "${REPO}" -p diri-appcast.xml -O "${WORK}/published.xml" --clobber \
        || fail "could not read diri-appcast.xml on odin-latest"

    [[ -z "$(remote_tag_sha "${BREW_TAG}")" ]] || fail "tag ${BREW_TAG} already exists"
    tag_sha="$(remote_tag_sha "${TAG}")"
    if [[ "${MODE}" == full ]]; then
        [[ -z "${tag_sha}" ]] || fail "tag ${TAG} already exists (${tag_sha:0:12}); if an earlier run pushed it, use --resume"
        git -C "${REPO_DIR}" fetch -q origin main
        SHA="$(git -C "${REPO_DIR}" rev-parse origin/main)"
        say "Building origin/main at ${SHA:0:12}"
    else
        [[ -n "${tag_sha}" ]] || fail "--${MODE} needs the tag ${TAG}, and it doesn't exist"
        if [[ "$(release_json "${TAG}" isDraft .isDraft || true)" == false ]]; then
            fail "${TAG} is already released; for Linux and Windows use --desktop-only"
        fi
        git -C "${REPO_DIR}" fetch -q origin "refs/tags/${TAG}"
        SHA="$(git -C "${REPO_DIR}" rev-parse "FETCH_HEAD^{commit}")"
        [[ "${MODE}" != publish || "${SHA}" == "$(cat "${HELD}/commit")" ]] || fail "${TAG} is not the commit that was held"
        if [[ "${MODE}" == publish ]]; then say "Releasing the held ${TAG} at ${SHA:0:12}"; else say "Resuming ${TAG} at ${SHA:0:12}"; fi
    fi
fi

# The Odin checks (linux, macos, windows) on the newest commit at or before SHA that the Odin
# workflow ran for: it runs on main only when diri-odin/ or the workflow changed.
check_main_green() {
    local csha run id="" status conclusion jobs line red pending waited=0
    csha="$(git -C "${REPO_DIR}" log -1 --format=%H "${SHA}" -- diri-odin .github/workflows/odin-platforms.yml .github/actions/odin)"
    [[ "${csha}" == "${SHA}" ]] || say "Odin checks: ${SHA:0:12} changes nothing in diri-odin/; using ${csha:0:12}, the last commit that did"
    while :; do
        red=""; pending=""
        run="$(gh run list --repo "${REPO}" --workflow odin-platforms.yml --commit "${csha}" --limit 1 \
            --json databaseId,status,conclusion -q '.[0] | "\(.databaseId) \(.status)"' 2>/dev/null || true)"
        if [[ -z "${run}" || "${run}" == null* ]]; then
            red="no Odin workflow run for ${csha:0:12}"
        else
            read -r id status <<<"${run}"
            jobs="$(gh run view "${id}" --repo "${REPO}" --json jobs -q '.jobs[] | "\(.name) \(.status) \(.conclusion)"')"
            for check in ${REQUIRED_CHECKS}; do
                line="$(grep "^${check} " <<<"${jobs}" || true)"
                if [[ -z "${line}" ]]; then
                    if [[ "${status}" == completed ]]; then red="${red:+${red}, }${check} never ran"; else pending=1; fi
                    continue
                fi
                read -r _ status_j conclusion <<<"${line}"
                if [[ "${status_j}" != completed ]]; then pending=1
                elif [[ "${conclusion}" != success ]]; then red="${red:+${red}, }${check} ${conclusion}"
                fi
            done
        fi
        if [[ -z "${red}" && -z "${pending}" ]]; then
            say "Odin checks passed on ${csha:0:12}: linux, macos, windows (https://github.com/${REPO}/actions/runs/${id})"
            return 0
        fi
        if [[ -z "${red}" && -z "${DRY}" && "${waited}" -lt 3600 ]]; then
            [[ "${waited}" -gt 0 ]] || say "Odin checks on ${csha:0:12} are still running (https://github.com/${REPO}/actions/runs/${id}); waiting"
            if [[ -n "${MAC_BUILD}" ]] && ! kill -0 "${MAC_BUILD}" 2>/dev/null; then # no need to wait for a build that failed
                wait "${MAC_BUILD}" || mac_failed
                MAC_BUILD=""
            fi
            sleep 10; waited=$(( waited + 10 )); continue
        fi
        [[ -n "${red}" ]] || red="still running after ${waited} s"
        if [[ -n "${ALLOW_RED}" ]]; then
            echo "WARNING: main is not green at ${csha:0:12} (${red}). Releasing anyway because of --allow-red." >&2
            return 0
        fi
        if [[ -n "${DRY}" ]]; then
            if [[ -n "${pending}" && "${red}" == still* ]]; then echo "NOTE: Odin checks on ${csha:0:12} are still running; a real run would wait for them." >&2
            else echo "WARNING: main is not green at ${csha:0:12} (${red}); a real run would stop here." >&2; fi
            return 0
        fi
        fail "main is not green at ${csha:0:12}: ${red}. Fix main, or pass --allow-red to release anyway"
    done
}

# --- 5. Linux and Windows ----------------------------------------------------------------------

workflow_run() { # newest odin-release.yml run on the tag's commit: "<id> <status> <conclusion>". A tag pushed
    # again after a held build was dropped still has the old commit's runs.
    gh run list --repo "${REPO}" --workflow odin-release.yml --branch "${TAG}" --commit "$(remote_tag_sha "${TAG}")" --limit 1 \
        --json databaseId,status,conclusion -q '.[0] | "\(.databaseId) \(.status) \(.conclusion)"' 2>/dev/null || true
}

desktop_failed() {
    local id="$1" why="$2"
    echo
    if [[ -n "${HOLD}" ]]; then
        echo "Linux and Windows are not ready: ${why}"
        [[ -z "${id}" ]] || echo "For a flaky job, or a signature nobody approved in time: gh run rerun ${id} --repo ${REPO} --failed"
        echo "Nothing is released. The Mac app is held in ${OUT}; --publish releases it and then waits for Linux and Windows."
        exit 3
    fi
    echo "Linux and Windows are NOT released: ${why}"
    if [[ -n "${id}" ]]; then
        echo "Failed jobs (https://github.com/${REPO}/actions/runs/${id}):"
        gh run view "${id}" --repo "${REPO}" --json jobs \
            -q '.jobs[] | select(.conclusion != "success" and .conclusion != "skipped") | "  \(.name): \(.conclusion)"' || true
    fi
    echo "The Mac release stays. odin-release.json was not uploaded: Linux and Windows copies stay on $(desktop_published || echo 'the previous version')."
    echo "Once it's fixed (for a flaky job: gh run rerun ${id:-<run>} --repo ${REPO} --failed), finish with:"
    echo
    echo "  scripts/release.sh ${VERSION} --desktop-only"
    exit 3
}

release_desktop() {
    say "[$(stamp)] Linux and Windows: waiting for odin-release.yml on ${TAG}"
    local run id status conclusion waited=0
    if [[ -n "${DRY}" && -z "$(remote_tag_sha "${TAG}")" ]]; then
        echo "  would wait for odin-release.yml on ${TAG}, check odin-release.json against the release, then:"
        publish gh release upload odin-latest --repo "${REPO}" --clobber "<checked odin-release.json of ${TAG}>"
        return 0
    fi
    while :; do
        run="$(workflow_run)"
        if [[ -n "${run}" && "${run}" != "null"* ]]; then
            read -r id status conclusion <<<"${run}"
            [[ "${status}" != completed ]] || break
            [[ "${waited}" -gt 0 ]] || echo "  run https://github.com/${REPO}/actions/runs/${id}"
        elif [[ "${waited}" -ge 300 ]]; then
            desktop_failed "" "odin-release.yml never started for ${TAG}. Start it: gh workflow run odin-release.yml --repo ${REPO} --ref ${TAG}"
        fi
        [[ -z "${DRY}" ]] || { echo "  run ${id:-?} is ${status:-not started}; a real run would wait for it"; return 0; }
        [[ "${waited}" -lt 3600 ]] || desktop_failed "${id:-}" "odin-release.yml did not finish within an hour"
        sleep 10; waited=$(( waited + 10 ))
    done
    [[ "${conclusion}" == success ]] || desktop_failed "${id}" "odin-release.yml ended in ${conclusion}"
    say "[$(stamp)] odin-release.yml passed (run ${id})"

    local dir="${WORK}/desktop"
    rm -rf "${dir}"; mkdir -p "${dir}"
    gh release download "${TAG}" --repo "${REPO}" -D "${dir}" -p odin-release.json -p SHA256SUMS-linux-windows \
        || desktop_failed "${id}" "${TAG} has no odin-release.json or SHA256SUMS-linux-windows"
    gh release view "${TAG}" --repo "${REPO}" --json assets,isDraft > "${dir}/release.json"
    python3 -I - "${dir}" "${VERSION}" "${TAG}" "${REPO}" "${HOLD}" <<'PY' || desktop_failed "${id}" "the files on ${TAG} don't match odin-release.json (above)"
import json, os, sys
folder, version, tag, repo, hold = sys.argv[1:]
feed = json.load(open(os.path.join(folder, "odin-release.json")))
release = json.load(open(os.path.join(folder, "release.json")))
assets = {a["name"]: a for a in release["assets"]}
problems = []
if release["isDraft"] and not hold:
    problems.append(f"{tag} is still a draft: its downloads are not public")
if feed.get("version") != version or feed.get("tag") != tag or feed.get("product") != "diri":
    problems.append(f"odin-release.json is for {feed.get('product')} {feed.get('version')} ({feed.get('tag')})")
builds = feed.get("builds", [])
if len(builds) != 6:
    problems.append(f"odin-release.json names {len(builds)} packages, not 6")
sums = {}
for line in open(os.path.join(folder, "SHA256SUMS-linux-windows")):
    digest, name = line.split()
    sums[name] = digest
for b in builds:
    name = b["file"]
    asset = assets.get(name)
    if b["url"] != f"https://github.com/{repo}/releases/download/{tag}/{name}":
        problems.append(f"{name}: url {b['url']} is not on {tag}")
    if asset is None or asset.get("state") != "uploaded":
        problems.append(f"{name}: not attached to {tag}")
        continue
    if asset["size"] != b["size"]:
        problems.append(f"{name}: {asset['size']} bytes on the release, {b['size']} in the feed")
    if asset.get("digest") != f"sha256:{b['sha256']}":
        problems.append(f"{name}: SHA-256 on the release is {asset.get('digest')}, the feed says {b['sha256']}")
    if sums.get(name) != b["sha256"]:
        problems.append(f"{name}: SHA256SUMS-linux-windows says {sums.get(name)}")
    print(f"  ok  {name:42} {b['size']:>10}  {b['sha256'][:16]}")
if set(sums) != {b["file"] for b in builds}:
    problems.append("SHA256SUMS-linux-windows lists other files than odin-release.json")
for p in problems:
    print(f"  error: {p}", file=sys.stderr)
sys.exit(1 if problems else 0)
PY
    say "Every package in odin-release.json matches ${TAG}"
    [[ -z "${HOLD}" ]] || return 0
    publish gh release upload odin-latest --repo "${REPO}" --clobber "${dir}/odin-release.json"
    DESKTOP_DONE=1
}

summary() {
    local mac="$1" desktop="$2"
    echo
    echo "Summary [$(stamp)]"
    echo "  Mac:           ${mac}"
    echo "  Linux/Windows: ${desktop}"
    [[ -z "${DRY}" ]] || { echo "  (dry run: nothing was published)"; echo "  ${LATEST_URL} now: $(curl -fsS --max-time 10 "${LATEST_URL}" || echo unreachable)"; return 0; }
    local want_desktop="${3:-}" latest="" _i
    for _i in $(seq 1 18); do # the Worker caches for a minute
        latest="$(curl -fsS --max-time 10 "${LATEST_URL}" || true)"
        [[ -n "${latest}" ]] || latest='{}'
        if python3 -I -c 'import json,sys; d = json.loads(sys.argv[1]); sys.exit(0 if d.get("version") == sys.argv[2] and (not sys.argv[3] or d.get("desktop") == sys.argv[2]) else 1)' \
            "${latest}" "${VERSION}" "${want_desktop}" 2>/dev/null; then break; fi
        sleep 10
    done
    echo "  ${LATEST_URL}: ${latest:-unreachable}"
}

if [[ "${MODE}" == desktop ]]; then
    draft="$(release_json "${TAG}" isDraft .isDraft || true)"
    [[ "${draft}" == false ]] || fail "${TAG} is not released yet (${draft:-no release}); release the Mac half first"
    ! grep -qF "<sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>" "${SCRIPTS}/withdrawn.xml" \
        || fail "${VERSION} was taken back (scripts/withdrawn.xml); release the next version instead"
    current="$(desktop_published || echo 0.0.0)"
    if ! ver_gt "${VERSION}" "${current}"; then
        [[ -n "${DRY}" ]] || fail "Linux and Windows are already on ${current}"
        echo "WARNING: Linux and Windows are already on ${current}; a real run would stop here." >&2
    fi
    DESKTOP_DONE=""
    release_desktop
    summary "unchanged (${TAG})" "${VERSION} (odin-release.json on odin-latest)" 1
    exit 0
fi

# --- 2. The checkout ---------------------------------------------------------------------------

# One left by a run that stopped. Asking `worktree list | grep -q` first missed it: grep leaves at the match,
# git dies of the closed pipe, and pipefail makes that a "no".
git -C "${REPO_DIR}" worktree remove --force "${SRC}" 2>/dev/null || true
rm -rf "${SRC}"
git -C "${REPO_DIR}" worktree add -q --detach "${SRC}" "${SHA}"
cleanup() { git -C "${REPO_DIR}" worktree remove --force "${SRC}" 2>/dev/null || true; }
say "Clean checkout of ${SHA:0:12} in ${SRC}"
for f in withdrawn.xml check_update_offer.py agents_live_check.py; do
    [[ -f "${SRC}/diri-odin/scripts/${f}" ]] || fail "${SHA:0:12} has no scripts/${f}"
done
[[ "${PUBLISHED}" == 0.0.0 ]] || python3 -I "${SRC}/diri-odin/scripts/check_update_offer.py" --known "${PUBLISHED}" "${WORK}/published.xml" \
    || fail "${PUBLISHED} is released, but it is neither in the Mac feed nor in scripts/withdrawn.xml at ${SHA:0:12}, so Macs on it might never be offered ${VERSION}. Add it (docs/releasing.md, \"Taking a release back\")"

# WhatsApp and the like are downloaded when someone adds them: this build must be able to.
"${SRC}/diri-odin/scripts/package_connectors.sh" --online || fail "the connectors this build downloads aren't ready (above); nothing is released"

TAGGED=""; [[ "${MODE}" == full ]] || TAGGED=1
mac_failed() {
    echo
    echo "The Mac build failed; nothing is released. The log is ${WORK}/release.log, the checkout ${SRC}."
    if [[ -n "${TAGGED}" ]]; then
        echo "${TAG} is pushed, so Linux and Windows keep building into a draft (invisible until published)."
        echo "Fix it, then: scripts/release.sh ${VERSION} --notes ${NOTES} --resume"
    else
        echo "${TAG} isn't pushed. Fix it, then run the same command again."
    fi
    exit 1
}

# The Mac app builds while the checks finish. It has a process group of its own, so that checks that
# fail, or Ctrl+C, end all of it.

DMG="${OUT}/${BASE}.dmg"; ZIP="${OUT}/${BASE}.zip"
if [[ "${MODE}" == publish ]]; then
    : # built, notarized and checked by --hold
elif [[ -n "${DRY}" && -n "${SKIP_BUILD:-}" ]]; then
    say "SKIP_BUILD: not building the Mac app. Would run in ${SRC}/diri-odin:"
    printf '  NOTARIZE=1 DIRI1_APP=%q DIRI_CUTOVER_OUT=%q scripts/package_cutover.sh %s --odin\n' "${DIRI1_APP}" "${OUT}" "${VERSION}"
else
    say "[$(stamp)] Building, signing and notarizing the Mac app (package_cutover.sh ${VERSION} --odin)"
    notarize=1; [[ -z "${DRY}" ]] || notarize="" # a dry run signs but doesn't notarize
    BUILT_MARK="${WORK}/built"; rm -f "${BUILT_MARK}"
    set -m
    (cd "${SRC}/diri-odin" && DIRI_BUILT_MARK="${BUILT_MARK}" NOTARIZE="${notarize}" DIRI1_APP="${DIRI1_APP}" DIRI_CUTOVER_OUT="${OUT}" \
        exec scripts/package_cutover.sh "${VERSION}" --odin) </dev/null &
    MAC_BUILD=$!
    set +m
    trap '[[ -z "${MAC_BUILD}" ]] || kill -- "-${MAC_BUILD}" 2>/dev/null || true' EXIT
    trap 'exit 130' INT TERM HUP
fi

[[ "${MODE}" == publish ]] || check_main_green

# 2.0.20 went out with every Gemini chat refused by Google; no test talks to the real thing.
if [[ -n "${BUILT_MARK}" ]]; then
    while [[ ! -f "${BUILT_MARK}" ]]; do
        [[ -n "${MAC_BUILD}" ]] && kill -0 "${MAC_BUILD}" 2>/dev/null || mac_failed
        sleep 2
    done
    say "[$(stamp)] Asking Claude, Codex and Gemini in the new build"
    python3 -I "${SRC}/diri-odin/scripts/agents_live_check.py" "${SRC}/diri-odin/build/Diri Odin.app/Contents/MacOS/diri-odin" \
        "${SKIP_AGENTS[@]+"${SKIP_AGENTS[@]}"}" \
        || fail "an agent doesn't answer in this build (above); nothing is released. Fix it in main and run this again"
fi

# --- 3. The tag: Linux and Windows start building now ------------------------------------------

if [[ "${MODE}" == full ]]; then
    say "[$(stamp)] Pushing ${TAG} at ${SHA:0:12}: odin-release.yml builds Linux and Windows meanwhile"
    publish git -C "${REPO_DIR}" push -q origin "${SHA}:refs/tags/${TAG}"
    [[ -n "${DRY}" ]] || TAGGED=1
fi

# --- 4. Mac ------------------------------------------------------------------------------------

if [[ -z "${DRY}" || -z "${SKIP_BUILD:-}" ]]; then
    if [[ -n "${MAC_BUILD}" ]]; then
        wait "${MAC_BUILD}" || mac_failed
        MAC_BUILD=""
    fi
    need=("${DMG}" "${ZIP}" "${OUT}/SHA256SUMS" "${OUT}/go-back-to-diri-1.sh")
    [[ -n "${DRY}" ]] || need+=("${OUT}/diri-appcast.xml")
    for f in "${need[@]}"; do [[ -s "${f}" ]] || { echo "error: package_cutover.sh left out ${f}" >&2; mac_failed; }; done
    say "[$(stamp)] Mac packages are in ${OUT}"
    if [[ -s "${OUT}/diri-appcast.xml" ]]; then
        python3 -I "${SRC}/diri-odin/scripts/check_update_offer.py" "${OUT}/diri-appcast.xml" --version "${VERSION}" \
            || { echo "error: some copies would not be offered ${VERSION} (above)" >&2; mac_failed; }
    fi
fi

if [[ -n "${HOLD}" ]]; then
    if [[ -n "${DRY}" ]]; then say "Would hold here: nothing public until --publish"; cleanup; exit 0; fi
    rm -rf "${HELD}"; mkdir -p "${HELD}"
    cp "${NOTES}" "${HELD}/notes.md"
    (cd "${OUT}" && find . -maxdepth 1 -type f -exec shasum -a 256 {} + > "${HELD}/SHA256SUMS")
    echo "${SHA}" > "${HELD}/commit"
    say "[$(stamp)] The Mac app is ready to try: ${DMG}"
    release_desktop
    cleanup
    say "[$(stamp)] Held: nobody is offered ${VERSION} yet. To release these files:"
    echo
    echo "  scripts/release.sh ${VERSION} --publish"
    exit 0
fi

say "[$(stamp)] Releasing the Mac app"
mac_files=("${DMG}" "${ZIP}" "${OUT}/SHA256SUMS" "${OUT}/go-back-to-diri-1.sh")
for f in "${OUT}"/*.delta; do [[ ! -f "${f}" ]] || mac_files+=("${f}"); done # small updates (make_deltas.sh); the feed names them
state="$(release_json "${TAG}" isDraft .isDraft || true)"
if [[ -z "${state}" ]] && ! publish gh release create "${TAG}" --repo "${REPO}" --verify-tag --latest=false \
        --title "diri ${VERSION}" --notes-file "${NOTES}" "${mac_files[@]}"; then
    state="$(release_json "${TAG}" isDraft .isDraft || true)" # the workflow created it just now
    [[ "${state}" == true ]] || fail "could not create the ${TAG} release"
fi
if [[ "${state}" == true ]]; then
    # odin-release.yml finished first and left a draft: add the Mac files, then publish it.
    publish gh release upload "${TAG}" --repo "${REPO}" --clobber "${mac_files[@]}"
    publish gh release edit "${TAG}" --repo "${REPO}" --draft=false --prerelease=false --latest=false \
        --title "diri ${VERSION}" --notes-file "${NOTES}"
elif [[ "${state}" == false ]]; then
    fail "${TAG} is already published; nothing was changed"
fi
# GitHub's latest (docs/cutover.md, rule 1): 1.0 before 0.12 reads releases/latest/download/appcast.json,
# so 1.0's feeds are copied forward unchanged from the current latest before ${TAG} takes the badge.
FEEDS="$(mktemp -d)"
publish gh release download --repo "${REPO}" -D "${FEEDS}" -p appcast.json -p linux-release.json -p linux-release.json.sigstore.json
if [[ -z "${DRY}" ]]; then
    for f in appcast.json linux-release.json linux-release.json.sigstore.json; do
        [[ -s "${FEEDS}/${f}" ]] || fail "the current latest release has no ${f}; not moving latest"
    done
fi
publish gh release upload "${TAG}" --repo "${REPO}" --clobber "${FEEDS}/appcast.json" "${FEEDS}/linux-release.json" "${FEEDS}/linux-release.json.sigstore.json"
publish gh release edit "${TAG}" --repo "${REPO}" --latest
# Sparkle's feed last: this is the moment every Mac install of Diri 2 is offered ${VERSION}.
# Diri 1.0's appcast-v2.json stays on its pinned build (package_cutover.sh --everyone changes it).
publish gh release upload odin-latest --repo "${REPO}" --clobber "${OUT}/diri-appcast.xml"
# Homebrew: BrewTestBot bumps the cask from this release.
BREW_DMG="${OUT}/diri-${VERSION}-universal.dmg"
[[ -n "${DRY}" && ! -f "${DMG}" ]] || cp "${DMG}" "${BREW_DMG}"
publish gh release create "${BREW_TAG}" --repo "${REPO}" --target "${SHA}" --latest=false \
    --title "diri ${VERSION} (Homebrew)" --notes "Same app as ${TAG}, named for Homebrew." "${BREW_DMG}"
if [[ -z "${DRY}" ]]; then
    python3 -I "${SRC}/diri-odin/scripts/check_release_channels.py" --tag "${TAG}" \
        || fail "the release channels are unsafe (above). To take it back: docs/releasing.md, \"Taking a release back\""
else
    publish python3 -I scripts/check_release_channels.py --tag "${TAG}"
fi
MAC_AT="$(stamp)"
if [[ -n "${DRY}" ]]; then say "[${MAC_AT}] Mac ${VERSION} would be live now"; else say "[${MAC_AT}] Mac ${VERSION} is live"; fi

# --- 5. and 6. ---------------------------------------------------------------------------------

DESKTOP_DONE=""
release_desktop
cleanup
if [[ -n "${DESKTOP_DONE}" ]]; then
    summary "${VERSION} (${TAG}, Sparkle feed, latest, Homebrew ${BREW_TAG}) at ${MAC_AT}" \
        "${VERSION} (odin-release.json on odin-latest) at $(stamp)" 1
else
    summary "${VERSION} (${TAG}, Sparkle feed, latest, Homebrew ${BREW_TAG})" \
        "not yet (dry run)"
fi
exit 0
}
