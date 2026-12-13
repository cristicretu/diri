# Where release notes show up

Checked against the code on 2026-12-13. If a surface below changes, update this file.

## GitHub release body

- Written by `diri-odin/scripts/release.sh X.Y.Z --notes <file>`, which passes the file to `gh release create --notes-file` for the `odin-vX.Y.Z` release (and to the draft the Linux/Windows workflow made, if that came first). The release title is set by the script: `diri X.Y.Z`.
- GitHub-flavoured Markdown. Headings, lists, tables, `<details>`, and images by URL. The body limit is 125,000 characters, far above anything we write.
- Images: `gh release` has no `--attach` like `gh pr`, so a picture must already have a URL. Use the merged PR's attachment URL (`github.com/user-attachments/assets/<id>`; it works for anyone because the repo is public) or a raw URL pinned to the merge commit (`raw.githubusercontent.com/cristicretu/diri/<sha>/<path>`). Don't attach images as release assets: they land in the download list next to the installers.
- GIFs play inline. MP4 plays inline only when uploaded through the web editor (a user-attachments URL); a bare `.mp4` link shows as a link. Stick to GIF for loops.
- Who reads it: anyone browsing Releases; Homebrew users; and Linux `.deb` and Windows zip users, whose Settings › General "Download X.Y.Z" row opens this page (`page` in `odin-release.json`).
- The `vX.Y.Z` release (Homebrew) has the fixed body "Same app as odin-vX.Y.Z, named for Homebrew." Don't put notes there.

## Website: diri.sh/whats-new

- Source: `website/whats-new-src/releases.json`, newest first. `website/scripts/pages.mjs` (`buildReleases`) turns each entry into `/whats-new/<version>/` and a section of `/whats-new/`, plus a share card and an llms.txt entry.
- Fields: `version`, `date` ("December 13, 2026"), `headline`, `summary`, `items[]` of `title` and `text`. Optional per item: `clip`, `width`, `height`, `alt` (the build fails if a clip lacks any of the three).
- Everything is HTML-escaped: no Markdown, no links, no inline code. Write `op55`, not `` `op55` ``.
- The page title is `Diri <version>: <headline>`; `summary` is the lead paragraph, the meta description and the JSON-LD description.
- Clips are `<img>` tags, so animated WebP (or a still). Existing clips are 1280–1440 px wide and 220–340 KB in `website/assets/whats-new/`. Keep new ones under 450 KB.
- Known trap: each release page links "full release notes" to `releases/tag/v<version>`. For Diri 2 that's the Homebrew release, whose body is one line. Until `pages.mjs` links `odin-v<version>`, mention it when adding a 2.x entry.
- The website is live on push to main (Cloudflare). Adding an entry is a PR like any other; the notes skill only prepares it.

## In the app

- Diri 2 (`diri-odin`) shows no notes. After an update the sidebar says "Updated to X.Y.Z" and "Your sessions are still running." (`update_ready.odin`, `i18n.odin` `.Update_Done`), gone after a few seconds or a click. Before the restart it says "Update ready" and "Your sessions keep running while Diri restarts."
- The Mac Sparkle feed (`diri-appcast.xml` on `odin-latest`) has no `<description>` or `sparkle:releaseNotesLink`. The updater can parse both (`updater.odin`), but nothing draws them, so there is no one-liner to write for it today.
- Diri 1.0 had a What's New sheet (PR #623): a quiet footer line, then a sheet with one clip, a title and one sentence per page, clips recorded from the real window. 1.0 is frozen at 0.12.0 and that sheet won't show 2.x notes. If Diri 2 grows an in-app What's New, that is the shape to copy: the lead items only, one clip and one sentence each.

## Linux and Windows feed

`odin-release.json` carries versions, files and the release page URL, no text. Linux and Windows users see notes only on the GitHub release page.
