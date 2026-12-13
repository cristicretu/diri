---
name: changelog
description: Write Diri's release notes from what shipped between two tags - one or two lead items with a picture each, a short list of smaller changes, a separate Fixes list in symptom language - and adapt that one source to the GitHub release body, the website's releases.json, and the one-line summary. Use whenever you write, rewrite or review release notes, a changelog, a "What's new" entry, or the notes file passed to `diri-odin/scripts/release.sh --notes`.
---

# Writing Diri's release notes

Release notes answer one question for someone who just got an update: what can I do now, and what stopped bothering me? Diri's notes until 2.0.4 didn't answer it. They were PR titles reworded into one flat list: a new feature next to a haptic tweak next to a bug fix, with internal names ("shader moments", "OSC", "cua") and no pictures. `references/example-2.0.4.md` shows the 2.0.4 notes before and after this skill.

The patterns below come from ten changelogs people point to as good (Linear, Raycast, Zed, Ghostty, Cursor, Things, Warp, Vercel, Tailscale, Conductor). `references/research.md` has what each one does.

## 1. Gather what shipped

```sh
git fetch origin --tags
prev=odin-v2.0.3; next=origin/main          # or the tag being released
git log --first-parent --format='%h %s' "$prev..$next"
# every PR number in that range, with its body (the bodies already have visuals from visual-pr):
git log --first-parent --format='%s' "$prev..$next" | grep -oE '#[0-9]+' | tr -d '#' |
  while read -r n; do gh pr view "$n" --repo cristicretu/diri --json number,title,body > "pr-$n.json"; done
```

- **Check which platforms got the previous release.** `gh release view <prev-tag> --json assets`. If a release went out for one platform only (2.0.3 was Mac only), the next one is the first time the other platforms get those changes, and the notes must say so in their own section.
- **Read each PR's first paragraphs and its "Not in this PR".** That's where the user-facing symptom is, and where platform gaps hide (2.0.3's settle animation is Mac only; its PR says Linux and Windows keep the old move).
- **Leave out** everything a user can't notice: CI, tests, refactors, flake fixes, release tooling, build numbers, README and website changes, ImgBot, dependency bumps. Also leave out iPhone app changes: the iPhone app ships through TestFlight on its own schedule.
- **Sort what's left** into: things a user can now do (new), things that work differently (changed), and things that were broken and aren't (fixed). A PR can produce one line in each, or none.

## 2. Pick the lead

The lead is the change most users will notice in their first minute after the update, not the PR that took the most work. Ask: if someone opened Diri right after updating, what would they see that's different? One lead, two at most. A release with nothing worth leading (only fixes) has no lead section; it opens with the list.

Each lead gets a `###` heading that says what the user can do or see, in sentence case, under 8 words: "See which agents are done, waiting or working", not "State edges" and not "Introducing state-aware session borders". Under it, two to four sentences on what changed and where, then one picture.

## 3. Structure

```
### <Lead: what you can now do or see>
<2–4 sentences>
![alt](media)

### <Second lead, only if it is as big>        (optional)

### New on Linux and Windows                    (only when a platform gets an earlier release's changes for the first time)

### Other changes
- one line each

### Fixes
- one line each, symptom first

<platform note, one line, only if it matters: unsigned Windows builds>
```

- **Length cap: 250 words of text for the GitHub body** (not counting alt text), plus about 120 for a catch-up platform section; at most 3 pictures; at most 6 lines in any list. If there's more, the smallest items go: a user doesn't need every change, and the PRs hold the rest.
- **Section names stay the same every release** ("Other changes", "Fixes") so a returning reader knows where to look. Leave a section out when it would be empty.
- **No "Fixed:" prefix inside Fixes**, and no fixes anywhere else. A changed behaviour that could surprise someone (something removed, a default changed) gets its own line in Other changes that says so plainly.
- **No version in headings.** GitHub titles the release "diri X.Y.Z" already.

## 4. Voice

Follow the `anti-slop` skill. On top of it:

- **Write what the person sees or does, with the screen as the subject.** "The model picker is one list you can search", not "Reworked the model picker".
- **Fixes in symptom language**: "X no longer Y" or "X works again when Y". Name the condition so a reader can tell whether it was their bug: "An idle Claude started from fish no longer flickers between working and finished".
- **Use the words on the screen.** Name menu items, buttons and keys exactly as Diri shows them (Settings › Keyboard, Ctrl+Alt+0, Settled). Off macOS, ⌘ is Ctrl; write the keys for the platform the line is about.
- **No internal names**: no PR names, code names, protocol names (OSC, ACP, MCP unless the UI says MCP), "cua" (say computer use), "shader", "Holder", "daemon". If the only way to describe a change is with an internal name, it probably isn't user-facing.
- **No marketing verbs or adjectives**: introducing, new and improved, seamless, powerful, supercharge, effortless, blazing. No exclamation marks. No "we".
- **One sentence per bullet, two at most.** Bullets don't start with the same word three times in a row.
- **Platform scope at the start of the line** when a change is only on some systems: "On a Mac with a Force Touch trackpad, …".

## 5. Pictures

A picture is for the lead, never for a fix or a small change. Use a still when the change is a state you can see (a new layout, a menu). Use a short loop when the change is motion or a sequence (an animation, a state changing over time). The question a picture answers is "what does it look like?", so it shows the feature in use, not a before/after: the reader never saw the "before" as a comparison.

- **Start from the merged PRs.** Their bodies already have stills and GIFs made with the `visual-pr` skill from synthetic fixtures. Pick ones without burned-in labels ("main", "this branch"), frame strips, or debug overlays. Look at every candidate with the image tool, at full size, including a few frames of each GIF (`ffmpeg -i x.gif -vf "select='not(mod(n\,20))',scale=480:-1,tile=4x2" -frames:v 1 sheet.png`). Reject anything with fixture junk a user would notice (a "2971w" age, a username, truncated words).
- **When no PR picture works**, render a new one with the visual-pr recipes (`~/.claude/skills/visual-pr/references/capture.md`) and Diri's headless renderers (`diri-odin/src/*_render.odin`, the `--render-*` flags the PRs mention). Never screen-record the real app or open a visible window.
- **Budgets.** GitHub body: still ≤ 500 KB, loop ≤ 3 MB and ≤ 6 s, about 800–1300 px wide. Website clip: animated WebP ≤ 450 KB (`img2webp -loop 0 -d 50 -lossy -q 60 -m 6 frames/*.png`, frames from `ffmpeg -i x.gif -vf fps=20`). Don't commit media to the repo for notes; reference the PR's attachment URL (`https://github.com/user-attachments/assets/…`) or the merged commit's raw URL (`https://raw.githubusercontent.com/cristicretu/diri/<merge-sha>/<path>`), which never change.
- **Alt text** says what the picture shows in one or two plain sentences, as if describing it to someone who can't see it: "Sessions as tiles on the canvas. Working ones have dotted edges, ones waiting for an answer glow amber, finished ones keep a green ring." Not "screenshot" or "demo".

## 6. One source, per surface

Write the GitHub body first; the other surfaces are cut from it. What each surface renders and its limits are in `references/surfaces.md`.

| Surface | What goes there |
|---|---|
| GitHub release body (`--notes` file for `release.sh`) | The full notes above. Markdown, images by URL. It is also what Linux `.deb` and Windows zip users read: the update row opens the release page. |
| Website, `website/whats-new-src/releases.json` | `headline` (the lead heading), `summary` (one sentence, below), 2–5 `items` of `title` + `text` (plain text, no Markdown, no links), a `clip` (WebP, with `width`, `height`, `alt`) on the lead item only. Fixes collapse into at most one item. |
| One-line summary | The website `summary`, also used as the page's meta description: "Diri X.Y.Z <does the lead>, <second thing>, and <the fix people hit most>." Under 35 words. |
| In the app | Nothing to write today: Diri 2 shows only "Updated to X.Y.Z · Your sessions are still running." The Mac appcast (`diri-appcast.xml`) carries no description. |

## 7. Before publishing

- [ ] Every line is something a user can notice, on the platforms the release reaches.
- [ ] Each line checked against its PR: the behaviour, the key names, the platforms (read "Not in this PR").
- [ ] Lead heading says what you can do or see; one to two leads; each has one picture with alt text.
- [ ] Fixes are only in Fixes, written as symptoms; nothing starts with "Fixed:".
- [ ] No internal names, no marketing words, no exclamation marks, no emoji (grep for them).
- [ ] Under the word cap (250, plus 120 for a catch-up section), 3 pictures, no list over 6 lines.
- [ ] Looked at every picture at full size and a contact sheet of every GIF.
- [ ] Rendered the body as GitHub would (`gh api markdown -f text=@notes.md -f mode=gfm`) and read it once top to bottom.
- [ ] Website entry and summary cut from the same body, and the JSON parses.

## Reference files

| File | Read it when |
|---|---|
| `references/research.md` | You want the reasons behind a rule, or a model for a case these rules don't cover |
| `references/surfaces.md` | Writing for a surface other than the GitHub body, or checking a size or format limit |
| `references/example-2.0.4.md` | You want to see the whole process applied: the old 2.0.4 notes, the rewrite, and why each line changed |
