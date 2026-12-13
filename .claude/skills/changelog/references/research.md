# How good changelogs are written

Research done 2026-12-13. I read ten changelogs, looking at one or two recent entries on each. Everything below is what I saw on the fetched page. A summarizing fetcher read the pages, so I checked media counts against the raw HTML where I could (Linear, Raycast, Cursor). Cursor's page is rendered client-side, so its media could not be counted. Things' support-article URL was wrong (a 404 and a URL-scheme page), so I used its real release-notes page. Warp's index page has no entries, so I used the 2026 archive. Conductor's index lists headlines only, so I read one entry page.

## Per changelog

| Changelog | URL fetched, entry date | Structure and what leads | Fixes and small changes | Visuals | Dating |
|---|---|---|---|---|---|
| Linear | linear.app/changelog, Dec 3 and Nov 12 2026 | One headline feature per entry (Linear Documents, BYOK). A short intro paragraph, then bolded lead-in bullets ("Product context stays with the work."). Up to two smaller features follow under the same date, each with its own subheading. | One "Fixes" list per entry. Each line starts with a product-area tag (Agent, Loops, GitHub, Settings). Most lines state the new behaviour ("Screen readers now announce errors in settings forms"). Some start with "Fixed". | 3 images in the Dec 3 entry. The page has 13 images and 3 videos in total. | Date only, no version |
| Raycast | raycast.com/changelog, v2.16 Dec 11 and v2.15 Dec 3 2026 | A hero image and one headline feature ("Introducing Widgets, the biggest change to Root Search since we built it!"). Then three fixed sections: New, Improvements, Fixes. | Each bullet opens with a bold component name and a colon. Fix lines start with "Fixed" ("Fixed action panels and dropdowns opening partly off screen near the edge of a display"). Improvement lines describe the difference ("Stopping a dictation no longer waits for the microphone to shut down, which could take several seconds"). | 1 or 2 images per entry. No video. | Version plus date |
| Zed | zed.dev/releases/stable, 1.32.0 Dec 9 2026 | A one-paragraph summary, then "Features" grouped by area (Git, AI, Vim / Helix, Windows, Other), then "Bug Fixes". | One sentence per item, starting with a fixed verb: Added, Improved or Fixed. Each item links its PR and thanks outside contributors. "Fixed programs launched from Zed hanging when they crash on macOS." | None | Version first, then date |
| Ghostty | ghostty.org/docs/install/release-notes/1-4-0, Oct 27 2026 | Long and hand-written, by maintainers in the first person. Sections in order: Security, Highlights, System Requirements, Breaking Changes (with Deprecations), Full Changelog, Libghostty, Financial Update, Roadmap. Each highlight gets an H3 and prose paragraphs, with key numbers in bold. | The Full Changelog is long and grouped by area (Terminal Capabilities, Shell Integration, macOS, GTK, Localization), with fixes and features mixed together. "Fix a crash when closing a tab, most easily triggered with `undo-timeout = 0`." | None in the body | Version page with the date in the opening line |
| Cursor | cursor.com/changelog, Dec 7 and Nov 6 2026 | Each entry is a short post on one theme ("Multiplayer Agents Everywhere you Work", "Voice Chat with Agents"). It uses task-shaped subheadings ("Start a call", "Talk while the agent works") and has a "Behavior changes to keep in mind" section. | No fixes section in these entries. | None in the fetched text (the page is rendered client-side) | Date only |
| Things (Cultured Code) | culturedcode.com/things/releasenotes/, Mac 3.25 Nov 24 2026 and 3.24.2 | A version heading, a date and an OS requirement line. Large releases are grouped by topic (Swipe, Drag and drop, Other refinements). Small releases are one flat list. | No section labels. Fixes are recognisable from their wording: "Fixed a crash that could occur when repeatedly deleting checklist items with ⌘ Cmd Delete." Regressions are written as "Restored ...". | None | Version plus date |
| Warp | docs.warp.dev/changelog/2026/, 2026.12.10 and 2026.12.03 | A weekly entry with up to three headings: Improvements, Bug fixes, Oz updates. No headline. | One sentence per item, with a PR link. "Fixed multiline prompts being corrupted when starting or resuming Codex in PowerShell." | None | Date first, build number in parentheses |
| Vercel | vercel.com/changelog, three entries of Dec 11 2026 | One entry per change. A sentence-case title that states the change ("GPT-6.3 Astra now available on AI Gateway"), a one- or two-sentence summary, the authors' names, and "Learn more". | No fixes in the entries I read. | None in the fetched text | Day and month |
| Tailscale | tailscale.com/changelog, Dec 11 2026 (v1.106.5) and Dec 8 2026 | A client release is split by platform (All Platforms, Windows, macOS). A feature update is a single block. A filter bar above the list offers All, Client, Service and Other. | A strict template: "An issue where a node could route traffic as a connector without enforcing Tailnet Lock signing checks is resolved." Removals are stated plainly. | None | Date, then product and version |
| Conductor | conductor.build/changelog/0.105.0-gpt-6-3-astra, Dec 11 2026 | A one-line announcement and a banner image, then "Other fixes and improvements" with the subsections Improvements, Fixes and Misc. | Improvements are addressed to the reader ("You can keep chatting while a workspace is being unarchived. Messages you send wait until it's ready."). Fixes name the symptom: "Fixed Claude Code showing "CLI not authenticated" after a successful login." Misc: "Removed the experimental menu bar icon." | 1 image | Version plus headline, then date |

## Tone and length

- Bullets are almost always one sentence of roughly 10 to 25 words. Raycast's are mostly under 15.
- Feature introductions run two to four sentences in second person ("You can now ...").
- Only Raycast ("the biggest change ... since we built it!") and Ghostty ("painstakingly and lovingly hand-crafted") show any enthusiasm. Zed, Things, Warp and Tailscale are neutral and factual. No page used marketing adjectives in its fix lines.

## What leads

When an entry has a headline, it is a single thing the user can now do: Widgets, Linear Documents, BYOK, voice chat, a new model. Size or engineering effort does not decide it. Developer tools with a fast cadence (Zed, Warp) have no headline at all and rely on consistent sections. Conductor and Vercel lead with whatever a user would ask about first, such as a new model being available.

## What they leave out

- Internal refactors, dependency bumps and test work. None of these appeared as user-facing lines on any page.
- Ticket-speak. Even Zed and Warp, which link PRs, write the line for a user, and the PR number is only a trailing link.
- Apologies and hedging. Fixes are stated once and the line ends.
- Most of them skip visuals for fixes. Images or video appear only on headline features, and never more than three per entry.

## Patterns that make them good

1. **One lead, the rest below it.** At most one headline feature, with its single image or video. Every other change goes into a short, predictable set of sections (New / Improvements / Fixes, or Features / Bug Fixes) that keeps the same names from release to release.
2. **The line describes what the user sees.** "Commands that exactly match your search now rank above an issue with the same title." The subject is the thing on screen and the verb is what changed.
3. **A fix names the symptom and when it happened.** "Fixed X when Y" (Zed, Warp, Things, Conductor), or Tailscale's "An issue where X is resolved". The reader can tell whether it was their bug.
4. **One sentence per bullet, starting with a consistent verb.** Added, Improved, Fixed, Removed, Restored. A list that starts every line the same way is easy to scan.
5. **Labels for where the change is.** Linear's area tags, Raycast's bold component names, and the per-area groups in Zed, Ghostty and Tailscale.
6. **Behaviour changes and removals get their own label.** Examples: Cursor's "Behavior changes to keep in mind", Ghostty's "Breaking Changes", and "Removed the experimental menu bar icon".
7. **Each entry has a stable date and version, and links out for depth.** A docs or "Learn more" link keeps the entry short.

## Anti-patterns

1. **No visible order of importance.** A flat dump where a new feature sits between a typo fix and a dependency bump. Even Ghostty only gets away with its long mixed Full Changelog because Highlights come first.
2. **Vague fixes.** "Bug fixes and performance improvements", or "Fixed an issue with tabs", which names no symptom and no condition.
3. **Implementation language.** Crate names, internal type names and "refactored X". None of the ten do this in user-facing lines.
4. **Hype.** Superlatives, exclamation marks on every line, "we're thrilled". The most a good page allows is one enthusiastic sentence for the headline.
5. **Media on every item, or decorative media.** The good pages use one to three images per entry, each showing the headline feature in use.
6. **Hiding behaviour changes inside Improvements**, so users find out only when a workflow breaks.
7. **Grammar that changes from line to line.** Linear's "Fixed workspace admins can now transfer ..." shows the cost: mixing "Fixed" with a description of the new behaviour produces lines that misread. Pick one form per section.
