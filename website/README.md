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
- `npm run docs` rebuilds the generated pages from `docs-src/` and `scripts/`. `npm run og` redraws share cards; raise `CARD_DESIGN` in `scripts/site.mjs` when their design changes.

## App pictures

The home page shows the whole Mac window once, at the top. Every other feature gets a form of its own instead of another screenshot: `scene.js` draws the dotted scenes, `home.js` runs the phone, terminal, conversation and note.

Everything in `assets/app/` is the real Mac and iPhone app showing made-up projects, once per theme. Each picture comes in 1x, 2x and larger files named by pixel width, so `srcset` can match the screen. Render the Mac app at 4x, scale down, and encode with `cwebp -near_lossless 60 -z 9`: ordinary lossy WebP washes out coloured text. Never use real session titles, prompts or project names. On a narrow screen `style.css` shows one pane of each Mac window, because a whole window would be unreadable there.

## Downloads

The main button points to `releases/latest` and `downloads.js` swaps in the current macOS DMG. `diri-odin/docs/cutover.md` covers what has to change here on the day Diri 2.0 replaces 1.0.
