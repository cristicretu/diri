# Diri website

A static site in the app’s own look: the same surfaces, hairlines and system type, in light and dark. The theme follows the visitor’s system; there is no switch. All colours are tokens at the top of `style.css`.

## Preview

```sh
npm run dev
```

Open http://localhost:4177. Requires Node.js; there is nothing to install. Set `PORT` for another port. `npm run verify` checks syntax and generated pages, builds the Cloudflare output and validates it.

## Files

- `index.html` and `style.css`: the home page, plus the header, footer and buttons every page shares.
- `guides.css`, `docs.css`: guides, docs, agents, comparisons and release pages. They use the tokens from `style.css` and add no colours of their own.
- `npm run docs` rebuilds the generated pages from `docs-src/` and `scripts/`. `docs-src/` is Diri 2.0 and `docs-src/1.0/` keeps the Diri 1.0 docs.
- `docs-src/mcp-tools.json` is the 2.0 app’s own `tools/list` reply. Refresh it when the tools change, and describe new ones in `scripts/mcp-words.mjs`; the build fails until you do. `npm run og` redraws share cards; raise `CARD_DESIGN` in `scripts/site.mjs` when their design changes.

## Moving between pages

`nav.js` runs before the first paint and fetches a page when you hover its link. `scripts/inline-icons.mjs` puts the icons inside the CSS and HTML, and holds the cache times and the rules that let Chrome draw a page ahead. Keep anything in the header or sidebar from arriving after the first paint.

## The home page

`index.html` holds eleven panes: the words, link and picture of each. `home.js` arranges them on a wall two screens tall, and opens the one you press while the others make room. One ribbon of seven strands is drawn on a canvas above them. It travels to the pane that is open and becomes its picture (`FIG`, one shape per pane). Left alone, the page goes through the panes by itself (`SEQ`).

Keep it fast: a pane and its recording are sheets as big as the window that are moved, scaled and clipped, never resized, so the browser does no layout while things move. `write` places an open pane's words once per window size, `paint` draws a pane whose size changed, and a pane that has arrived is skipped. A new pane needs a section in `index.html` and an entry in `CARDS`, `FIG`, `SEQ` and the layouts (`ENDS`, `TEND`), in the same order.

Left alone, the page opens each pane once, nine seconds apart, and then stays on the wall. The first press, scroll or key ends that for good. On the wall one recording plays at a time: the one under the pointer, or the first in view.

In a tall window an open pane's picture goes under its button (`tall` in `home.js`). Below 375 × 740, or 1000 × 560 in a wide window, the page is laid out at that size and scaled down.

With reduced motion nothing plays by itself and panes open at once. Without scripts, or if `home.js` doesn't load, the panes stand one under the other, so each needs its heading, sentence and picture in the HTML.

## Recordings and pictures of the app

`media/` makes them from the app's own frames, without opening a window. `npm run media` does everything (it needs Odin, Xcode's tools, `ffmpeg` and `cwebp`).

- `media/scenes.odin` is what happens: a hand that moves, clicks and types, written down, one scene per recording.
- `media/day.py` is the made-up day the app opens on. Never use real session titles, prompts or project names.
- `media/record.sh shoot <scene> <dark|light> <wide|narrow>` records one scene without loss into `diri-odin/build/media/`.
- `media/encode.sh [scene]` writes `assets/clips/` (an `.mp4`, its first frame as `.webp`, and a `-still.webp` for reduced motion) and the Changes picture in `assets/app/`.

Run it again when the app changes the way it looks. When the buttons in the `computer` recording move, change `HITS` in `home.js`: it is where the ribbon's pointer goes, and when.

`media/phone.mjs` draws the iPhone around a picture of the app (`assets/app/phone-frame.webp`).

Pictures in `assets/app/` are named by pixel width. Encode them with `cwebp -near_lossless 60 -z 9`: ordinary lossy WebP washes out coloured text.

## Share video

`assets/share.mp4` plays when someone shares diri.sh in Messages, Slack or Discord (`og:video`); X shows `assets/social-card.jpg`. Both are the home page itself, filmed by `scripts/share.mjs` with headless Chrome and `ffmpeg`: `npm run og:video` and `npm run og:home`. Run them after changing the home page. The panes it opens and their times are at the top of the script, and `--frames 0,3.2 --out dir` saves single moments. The build fingerprints `social-card.jpg`, `share.mp4` and `og/*.jpg` so social caches pick up updates immediately.

## Downloads

GitHub's `latest` release is the newest Odin release, but it also carries copies of Diri 1.0's update feeds, which installed 1.0 copies read from it. The site still does not use `releases/latest`: it picks the release itself, as below.

`downloads.js` lists `https://api.github.com/repos/cristicretu/diri/releases?per_page=30` and picks the newest release that is published (not a draft or prerelease) and tagged `odin-vX.Y.Z`. The version is the tag without `odin-v`. It shows only these files, and only when the asset is fully uploaded, not empty, and at the expected download URL:

- macOS (Apple silicon and Intel): `diri-<v>-mac.dmg`, `diri-<v>-mac.zip`
- Linux: `diri_<v>_x86_64.AppImage`, `diri_<v>_amd64.deb`, `diri_<v>_aarch64.AppImage`, `diri_<v>_arm64.deb`
- Windows x86_64: `diri-<v>-windows-x86_64-setup.exe`, `diri-<v>-windows-x86_64.zip`

The button offers the file for the visitor's own system: the DMG, the Windows installer, or the AppImage for their processor. **Other downloads** goes to the install page.

Without JavaScript, on a phone, or when no such release is found, the links in the HTML point at the releases page.
