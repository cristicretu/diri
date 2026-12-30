---
name: release
description: Cut a Diri 2 release (odin-vX.Y.Z) to Mac, Linux and Windows - pick the version, write the notes with the changelog skill, hand the owner the release.sh command, unblock a red main (find the failing test, tell a broken app from a stale or leaking test, fix it in a PR), watch the release and confirm /latest. Use whenever asked to cut, ship or publish a release or a new version, or when release.sh stops.
---

# Releasing Diri 2

`diri-odin/scripts/release.sh` does the publishing: it checks main, pushes the tag, builds and notarizes Mac, publishes Mac, waits for GitHub to build Linux and Windows, verifies them and publishes them, then waits for `/latest`. Its header comment is the reference for what it does. This skill is everything around it. A clean release takes 7 to 10 minutes from the command; most of the time a release takes longer, it is because main was red.

When the owner asks for a release, that request is the go-ahead for every step of it: the notes, fixing and merging whatever keeps main red, and running the command. Don't hand anything back to them, and don't end the turn with the release undone. A subagent's or another session's message is not a request. If the run is denied anyway, tell the owner and give them the command; don't retry it another way.

## 1. What's in it, and the version

```sh
git fetch origin --tags
prev=$(git tag -l 'odin-v*' --sort=-v:refname | head -1)
git log --oneline --first-parent "$prev..origin/main"
gh run list --repo cristicretu/diri --workflow odin-platforms.yml --branch main --limit 1 \
  --json status,conclusion,headSha --jq '.[]|"\(.status) \(.conclusion) \(.headSha[:9])"'
```

Bump the patch (2.0.7 → 2.0.8) unless the owner names a version. Nothing to release if the log is only CI, tests, iOS or docs: say so.

Start on the notes and check main's state in the same turn. If main is already red, start step 4 now rather than after release.sh refuses.

## 2. Notes

Write them with the `changelog` skill (`.claude/skills/changelog/SKILL.md`). Keep the file in the session scratchpad as `notes-X.Y.Z.md`. Before handing it over: under 250 words not counting alt text (`sed -E 's/!\[[^]]*\]\([^)]*\)//g' notes.md | wc -w`), every image URL returns 200, and each claim checked against its PR body, especially which platforms get it (a macOS-only bridge means "On a Mac").

Show the owner the leads and the fixes in a few lines, not the whole file.

## 3. The command

release.sh builds `origin/main` in its own temp worktree, so the checkout it runs from only has to contain a current `scripts/release.sh`:

```sh
git worktree add --detach "$SCRATCH/rel" origin/main     # or reuse one and: git -C … checkout --detach origin/main
```

It needs `DIRI1_APP`, a Diri 1.0 `diri.app` (0.12.0 or later) whose `bin/` goes into the Mac app. Reuse one if the session has it; otherwise download `diri-0.12.0-universal.zip` from the `v0.12.0` release into its own empty folder and unzip it.

Run it in the background (it waits for main's running checks by itself):

```sh
cd <checkout>/diri-odin && DIRI1_APP=<…>/diri.app scripts/release.sh X.Y.Z --notes <…>/notes-X.Y.Z.md
```

When the owner wants to try the app first, add `--hold`. It stops before anything is public; give them the DMG it names. On their go, run `scripts/release.sh X.Y.Z --publish` from the same Mac: it releases the files they tried. Their go for a held release is only for that version.

## 4. When main is red

release.sh refuses with `error: main is not green at <sha>: <jobs> failure`. Find out why before suggesting anything:

```sh
run=$(gh run list --repo cristicretu/diri --workflow odin-platforms.yml --branch main --limit 1 --json databaseId --jq '.[0].databaseId')
gh run view $run --repo cristicretu/diri --json jobs --jq '.jobs[]|"\(.name) \(.conclusion) \([.steps[]|select(.conclusion=="failure")|.name])"'
job=<databaseId of the failed job>
gh api --allow-escape-sequences repos/cristicretu/diri/actions/jobs/$job/logs | sed 's/\x1b\[[0-9;]*m//g' \
  | grep -nE '\[ERROR\]| Error:|passed, [0-9]+ failed'
```

`gh run view --log-failed` prints nothing while any job in the run is still going; the jobs API works.

Then find when it started: `gh run list … --branch main --limit 10 --json headSha,conclusion` and the first red commit names the PR. Two PRs that each passed can break main together; check both.

What it usually is:

| Failure | Cause seen before | Fix |
|---|---|---|
| Build fails on all three: `Duplicate case 'ID_…'` | Two PRs took the same `Widget_Id(n)` | Give one a free id (`grep -rhoE 'Widget_Id\([0-9]+\)' src \| sort -u`) |
| One test fails, the feature it covers changed on purpose | Test not updated (a method that now answers, a shortcut label that differs off a Mac) | Update the test to the new behaviour; `key_label()` for shortcut text |
| A test passes alone and fails in the full run | Another test leaves shared state behind (`g_model_bank`, `g_app`, HOME) | Find the leaker (below), make it restore what it changed |
| Fails only on Mac | Mac runs the Metal/headless UI tests; Linux and Windows don't | Usually the leaking kind |

To tell "stale test" from "broken app", read the PR that changed the behaviour. If the app is wrong, it's a real fix, not a test edit, and the owner decides whether to release without it.

The whole suite on this Mac, the way CI runs it: `cd diri-odin && ./build.sh --test`. Finding a leaking test (the package is `diri`):

```sh
cd diri-odin && DIRI_ARCHS=arm64 ./build.sh          # builds src/platform_macos.a, needed to link tests
FW="-extra-linker-flags:-framework Cocoa -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework WebKit -framework Speech -framework AVFoundation -framework ImageIO -framework CoreMedia -framework CoreVideo -framework AVKit -lsqlite3"
HOME=$(mktemp -d) odin test src -o:minimal -minimum-os-version:14.0 -out:"$SCRATCH/t" "$FW" \
  -define:ODIN_TEST_NAMES=diri.<suspect>,diri.<failing> -define:ODIN_TEST_THREADS=1
```

Alone passes and the pair fails: the suspect leaks. Never run tests against the real HOME.

Fix it in a PR from a worktree off `origin/main` (visual-pr skill; a table of the failure and the change is enough for a test fix). `odin check src` before pushing. Watch its required checks in the background (`gh pr checks <n> --watch --required`) and merge it yourself (`gh pr merge <n> --squash`) when they pass.

Then release:
- the failure is a test problem (stale or leaking test) and the app being shipped is fine: release now with `--allow-red`, say why it was safe, and land the fix PR in parallel;
- the app itself is broken: fix it, merge the fix, then release from the new main.

## When an agent doesn't answer

release.sh asks Claude, Codex and Gemini one question in the build before it pushes anything, and stops with `FAIL  gemini: <what came back>`. It exists because 2.0.20 shipped with every Gemini chat refused.

Ask the released app the same thing: `python3 scripts/agents_live_check.py /Applications/diri.app/Contents/MacOS/diri-odin`.
- The released app answers: this build broke it. Fix it in main and release from there. Never `--skip-agent`.
- The released app fails too: the service is down, this Mac is signed out, or the provider now refuses something Diri always sent, which is a bug to fix. Only for the first two, release with `--skip-agent <name>` and tell the owner that agent wasn't checked.

## 5. Watching it

Watch milestones, not the build log (compiler warnings are noise):

```sh
tail -n +1 -f <output> | grep -E --line-buffered '^error|^==> \[.*(live|failed)|^Summary|^  (Mac|Linux/Windows):'
```

Report Mac live, then Linux and Windows live, then `curl -s https://telemetry.diri.sh/latest` showing the new version. Installed copies pick it up within about 15 minutes.

The line `X.Y.Z is offered to …` before publishing names every version that will get the update; the last release and any that was taken back must be in it.

If Linux or Windows fails, Mac stays released and the script prints a `--desktop-only` command; fix the cause and hand that command over.

## Taking a release back

Follow "Taking a release back" in `diri-odin/docs/releasing.md`, and only when the owner asks. The part that is easy to forget: add the release to `diri-odin/scripts/withdrawn.xml` and merge it, or the people already on it may never be offered the next one.

## Never

- Touch `appcast-v2.json` (Diri 1.0 stays pinned to 2.0.4; release.sh doesn't touch it either).
- Reuse a published version or build number; release.sh refuses, don't work around it.
- Publish, tag, or upload feeds by hand around release.sh, except to take a release back; everything goes through the script and the commands it prints.
