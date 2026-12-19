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

## The walk

The home page is one walk with the dog, from dawn to night. Scrolling moves a camera along a ridge where Diri's windows stand, and the window you reach plays a recording of the real app from its start. `home.js` holds all of it: the land drawn in dots with WebGL, where the camera stands at each stop (`size`), and what plays (`act`). One recording plays at a time, the next one is fetched once the first is playing, and nothing runs when the walk is off screen, the tab is hidden or someone pressed pause.

With reduced motion, or without scripts, the same sections stand one under the other with a picture each, so every stop needs its heading, its sentence and its picture in `index.html`.

## Recordings and pictures of the app

`media/` makes them from the app's own frames, without opening a window. `npm run media` does everything (about five minutes, and it needs Odin, Xcode's tools, `ffmpeg` and `cwebp`).

- `media/scenes.odin` is what happens: a hand that moves, clicks and types, written down, one scene per recording.
- `media/day.py` is the made-up day the app opens on. Never use real session titles, prompts or project names.
- `media/record.sh shoot <scene> <dark|light> <wide|narrow>` records one scene without loss into `diri-odin/build/media/`.
- `media/encode.sh [scene]` writes `assets/clips/` (an `.mp4`, its first frame as `.webp`, and a `-still.webp` for reduced motion) and the Changes picture in `assets/app/`.

Run it again when the app changes the way it looks. `pages` is recorded at three pixels to a point because the camera goes close to it; its times are in `close` in `home.js`.

Pictures in `assets/app/` come in 1x, 2x and larger files named by pixel width, so `srcset` can match the screen. Encode them with `cwebp -near_lossless 60 -z 9`: ordinary lossy WebP washes out coloured text.

## Share video

`assets/share.mp4` plays when someone shares diri.sh in Messages, Slack or Discord (`og:video`); X shows `assets/social-card.jpg`. Both are the walk itself, filmed by `scripts/share.mjs` with headless Chrome and `ffmpeg`: `npm run og:video` and `npm run og:home`. Run them after changing the home page. The route and its times are at the top of the script, and `--frames 0,3.2 --out dir` saves single moments. The build fingerprints `social-card.jpg`, `share.mp4` and `og/*.jpg` so social caches pick up updates immediately.

## Downloads

GitHub's `latest` release is the newest Odin release, but it also carries copies of Diri 1.0's update feeds, which installed 1.0 copies read from it. The site still does not use `releases/latest`: it picks the release itself, as below.

`downloads.js` lists `https://api.github.com/repos/cristicretu/diri/releases?per_page=30` and picks the newest release that is published (not a draft or prerelease) and tagged `odin-vX.Y.Z`. The version is the tag without `odin-v`. It shows only these files, and only when the asset is fully uploaded, not empty, and at the expected download URL:

- macOS (Apple silicon and Intel): `diri-<v>-mac.dmg` (the main button), `diri-<v>-mac.zip`
- Linux: `diri_<v>_x86_64.AppImage`, `diri_<v>_amd64.deb`, `diri_<v>_aarch64.AppImage`, `diri_<v>_arm64.deb`
- Windows x86_64: `diri-<v>-windows-x86_64-setup.exe`, `diri-<v>-windows-x86_64.zip`

Without JavaScript, or when no such release is found, the links in the HTML point at the releases page.
