---
name: create-plugin
description: Scaffold, build, test, and live-reload a native Diri plugin (tab, skills, or MCP servers) in plain JavaScript with zero WebViews. Use when the user asks to create, build, or edit a Diri plugin.
---

# Creating a Diri plugin

Diri plugins run in an isolated QuickJS-NG process and draw straight onto Diri's native GPU renderer. No build step, no `npm`, no DOM, no HTML/CSS, no `fetch`.

## 1. Scaffold and register

Use `$DIRI_CLI` (already set in Diri's terminals and agent environment):

```sh
"$DIRI_CLI" --plugin new ./my-plugin
"$DIRI_CLI" --plugin add ./my-plugin
```

`--plugin new` writes `manifest.json`, `plugin.js`, `diri.d.ts`, and `jsconfig.json`.
Read `diri.d.ts` in the generated folder for exact TypeScript signatures of every API.

Tell the user to open **Settings › Plugins**, click **Review** → **Allow**, and open the tab beside the chat (`⌘K` then `⇧Return`). After that, every edit you make to `plugin.js` reloads automatically at the end of your turn — approval is only asked again if you add a new permission to `manifest.json`.

## 2. Manifest (`manifest.json`)

```json
{
  "schema_version": 1,
  "id": "my-plugin",
  "name": "My plugin",
  "version": "1.0.0",
  "description": "One short sentence.",
  "icon": "puzzle",
  "entry": "plugin.js",
  "permissions": []
}
```

- `id`: 2–48 lowercase letters, digits, `-` or `_` (must match folder name for `--plugin new`).
- `entry`: optional `.js` file. Omit `entry` for a skills-only or MCP-only plugin.
- `icon`: any `DiriIcon` name in `diri.d.ts`.
- `permissions` (ask only for what you actually call):
  - `threads:read`, `threads:send`, `events:read`, `notes:read`, `schedules:read`
  - `nav`, `url:https` (or `url:slack`, `url:linear`, `url:notion`, `url:figma`, `url:vscode`, `url:cursor`, `url:zed`), `images:https` (for `diri.net.image(url)`)
  - `git:read`, `git:write`
  - `fs:read` (project files, up to 256 KB, secret files and symlinks blocked)
  - `fs:read:~/app-folder` (one named app folder, never `~/Library`, `~/.config`, `AppData`, or secret folders)
  - `exec:<program>` (single binary name; shells, interpreters, `curl`, `ssh`, etc. are banned; `exec:gh` works great)
  - `mcp:<server-slug>` (lowercase `[a-z0-9-]`, never `_diri`)
  - `skills` (required whenever `skills/<name>/SKILL.md` files exist)
- Optional `mcpServers`: map of server slug → `{"url": "https://..."}` or `{"command": "...", "args": [...]}`.

## 3. Runtime rules & constraints

- Export `globalThis.plugin = { init?, render(view), key?(ev), pointer?(ev), wheel?(ev), paneContext?() }`.
- `render(view)` draws the entire tab from scratch every frame using `diri.draw.*` and `diri.ui.*`.
- **Single-line text:** `diri.draw.text(str, x, y, maxW, size, color, style, align)` ellipsizes to one line. Split/wrap multi-line text yourself using `diri.draw.textMeasure`.
- **Scrolling:** call `const scroll = diri.ui.scroll(x, y, w, h, contentH)` immediately before `diri.draw.clipPush(x, y, w, h)`, subtract `scroll` from drawn Y coordinates, then `diri.draw.clipPop()`. Up to 4 scroll areas per tab.
- **User gestures:** `diri.threads.send` (max 3/min, 16 KB, up to 8 images from `diri.fs.image`) and `diri.nav.*` only work right after a click or keypress inside the tab.
- **No dynamic code:** `eval`, `Function`, dynamic `import()`, and `fetch` do not exist. Keep total memory under 64 MB and each frame/handler well under 1s CPU.
- **Live updates:** subscribe in `init()` with `diri.on("git" | "threads" | "events" | "notes" | "schedules" | "files" | "project" | "shown", fn)` instead of polling.
- **Chat handoff:** implement `paneContext()` (up to 1024 chars) so the agent in a split beside your tab always knows what is selected.

## 4. Visual craft (match Diri natively)

- Use theme color names (`"bg"`, `"surface"`, `"border"`, `"text"`, `"secondary"`, `"muted"`, `"good"`, `"warn"`, `"bad"`, `"primary-bg"`) — never hardcoded light/dark hex colors.
- Support narrow split widths (`w < 640`) cleanly alongside a chat (switch from 2-column to single-column with a Back button).
- Keep it restrained: no nested bordered cards, no decorative pills or `(0)` counts, no uppercase monospace eyebrows, no emojis in headings/buttons, and no instructional paragraphs in empty states.

## 5. Validate and debug

```sh
"$DIRI_CLI" --plugin check ./my-plugin   # validate manifest, permissions and static scan
"$DIRI_CLI" --plugin log my-plugin       # read console.log / errors from the live folder plugin
```
