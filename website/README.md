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

## App pictures

The home page has no pictures of the app. `home.js` and `home.css` draw its parts in HTML and they work: answer Claude in the window at the top and the headline, the sidebar and the iPhone further down follow. The agent's name in the headline picks the agent. Take colours, shapes, words and behaviour from the app (`diri-odin/src/`), never invent new ones, and use made-up projects only.

The first state of the two chats is also written into `index.html`, so the page is complete before any script runs. When you change `CHATS.address` or `CHATS.receipts` in `home.js`, change the same chat in `index.html`. The dotted scenes from `scene.js` belong to the top and the bottom of the page only, and the top one moves only while an agent works.

Everything in `assets/app/` is the real Mac and iPhone app showing made-up projects, once per theme. Each picture comes in 1x, 2x and larger files named by pixel width, so `srcset` can match the screen. Render the Mac app at 4x, scale down, and encode with `cwebp -near_lossless 60 -z 9`: ordinary lossy WebP washes out coloured text. Never use real session titles, prompts or project names.

## Share video

`assets/share.mp4` plays when someone shares diri.sh in Messages, Slack or Discord (`og:video`); X shows `assets/social-card.jpg` (`npm run og:home` photographs the top of the home page). `npm run og:video` draws the video again from `og/video/` with headless Chrome and `ffmpeg`. The build fingerprints `social-card.jpg`, `share.mp4` and `og/*.jpg` so social caches pick up updates immediately. The page there takes its colours from `style.css`, its parts from `og/video/parts.css` and its landscape from `scene.js`, so run it after changing the top of the home page. `render(t)` in `video.js` draws any moment, the timings are at its top, and anything that has to start over does so behind the phone, so the loop has no jump. To watch it, run `npm run dev` and open http://localhost:4177/og/video/?play in dark mode.

## Downloads

GitHub's `latest` release is the newest Odin release, but it also carries copies of Diri 1.0's update feeds, which installed 1.0 copies read from it. The site still does not use `releases/latest`: it picks the release itself, as below.

`downloads.js` lists `https://api.github.com/repos/cristicretu/diri/releases?per_page=30` and picks the newest release that is published (not a draft or prerelease) and tagged `odin-vX.Y.Z`. The version is the tag without `odin-v`. It shows only these files, and only when the asset is fully uploaded, not empty, and at the expected download URL:

- macOS (Apple silicon and Intel): `diri-<v>-mac.dmg` (the main button), `diri-<v>-mac.zip`
- Linux: `diri_<v>_x86_64.AppImage`, `diri_<v>_amd64.deb`, `diri_<v>_aarch64.AppImage`, `diri_<v>_arm64.deb`
- Windows x86_64: `diri-<v>-windows-x86_64-setup.exe`, `diri-<v>-windows-x86_64.zip`

Without JavaScript, or when no such release is found, the links in the HTML point at the releases page.
