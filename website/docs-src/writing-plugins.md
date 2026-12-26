---
title: Write a plugin
description: Make a Diri plugin with a tab, skills or MCP servers. How to start one, its manifest and permissions, and everything its JavaScript can use.
lead: A plugin is a folder with a manifest and, if it has a tab, one JavaScript file. There is nothing to install and nothing to build.
---
## Start one

Run this in a terminal inside Diri:

```sh
"$DIRI_CLI" --plugin new release-notes
"$DIRI_CLI" --plugin add ./release-notes
```

Then allow it in **Settings › Plugins**. The first command makes a small plugin that works, with types so that your editor can complete names and find mistakes. In a terminal outside Diri, use `diri-odin` in place of `"$DIRI_CLI"`.

The plugin runs from your folder. Its tab starts over with the new code when an agent finishes a turn, when you come back to Diri from another app, and when you press <kbd>⇧</kbd><kbd>⌘</kbd><kbd>R</kbd> in it (<kbd>Ctrl</kbd><kbd>Shift</kbd><kbd>R</kbd> on Linux and Windows). So you can put the tab beside a chat, ask an agent for a change and watch it arrive.

| Command | What it does |
| --- | --- |
| `--plugin new <folder>` | Makes a plugin. The folder's name becomes its id |
| `--plugin add <folder>` | Adds it to Diri, also from GitHub as `owner/repo`. It runs once you allow it |
| `--plugin check <folder>` | Says what it asks for and points out mistakes in the manifest |
| `--plugin log <id>` | Shows what it printed with `console.log`, and its errors |
| `--plugin list` | Lists the plugins you have |
| `--plugin remove <id>` | Removes one, and what it saved |

## What is in the folder

```text
release-flow/
  manifest.json
  plugin.js            the tab
  skills/
    tag/SKILL.md       a skill for agents
```

Only `manifest.json` has to be there. A plugin can be just a tab, just skills, just MCP servers, or any mix.

## The manifest

```json manifest.json
{
  "schema_version": 1,
  "id": "release-flow",
  "name": "Release flow",
  "version": "1.0.0",
  "description": "Cuts a tagged release and tells the team.",
  "author": "Acme",
  "icon": "package",
  "entry": "plugin.js",
  "permissions": ["git:read", "nav", "skills"],
  "mcpServers": {
    "tracker": { "url": "https://mcp.acme.example/releases" },
    "files": { "command": "npx", "args": ["-y", "acme-files"] }
  }
}
```

| Field | What it is |
| --- | --- |
| `schema_version` | `1` |
| `id` | Required. 2 to 48 lowercase letters, digits, `-` or `_`. Don't change it later: it is how Diri knows the plugin |
| `name` | Required. What people see |
| `version` | Required, such as `1.0.0` |
| `description`, `author` | Shown when someone reviews the plugin |
| `icon` | One of the names in `diri.d.ts` |
| `entry` | The JavaScript file of the tab. Leave it out when there is no tab |
| `permissions` | What the plugin may do |
| `mcpServers` | Up to 8 servers for agents |

## Permissions

People read these as sentences before they allow the plugin, so ask only for what it uses.

| Permission | What it allows |
| --- | --- |
| `threads:read` | The titles, folders and state of chats, and the start of the last message |
| `threads:send` | Sending messages to agents, after a click. Three a minute at most, marked as from the plugin |
| `events:read` | Events from Slack, GitHub and other apps |
| `notes:read` | The names of notes |
| `schedules:read` | Scheduled tasks |
| `nav` | Opening chats, notes, files and changes in Diri, after a click |
| `git:read` | The project's log, status and branches |
| `git:write` | Running Git commands that change things |
| `fs:read` | Reading files in the project, except those that hold keys |
| `fs:read:~/<folder>` | Reading files in that folder, such as `fs:read:~/notes`. It has to be the folder of one program, not one like `~/Library` |
| `exec:<program>` | Running that program. Shells, interpreters and download tools aren't possible |
| `mcp:<server>` | Using an MCP server that is on in Diri |
| `url:https` | Opening web pages, after a click |
| `images:https` | Loading images from the web |
| `url:<app>` | Opening links in `slack`, `linear`, `notion`, `figma`, `vscode`, `cursor` or `zed`, after a click |
| `skills` | Giving agents the skills in the folder |

Drawing the tab and saving its own data need no permission. Each MCP server is asked about by itself, with its address or command.

## The tab

`plugin.js` sets `globalThis.plugin`. This one lists the project's commits, and a click on one opens its changes. It needs `git:read` and `nav`.

```js plugin.js
let commits = [];

async function read() {
  commits = await diri.git.log({ limit: 50 });
}

globalThis.plugin = {
  init() {
    diri.on("git", read);
    return read();
  },

  render({ w, h }) {
    const top = 12 - diri.ui.scroll(0, 0, w, h, commits.length * 34 + 24);
    commits.forEach((c, i) => {
      const y = top + i * 34;
      if (diri.ui.row(c.sha, 12, y, w - 24, 34) & 1) diri.nav.openDiff(c.sha);
      diri.draw.text(c.subject, 24, y + 9, w - 48);
    });
  },
};
```

| Part | When Diri calls it |
| --- | --- |
| `render(view)` | Draws the whole tab: after a click, a key, an answer, an event, a timer or a new size. `view` has `w`, `h`, `dark`, and the pointer as `mx` and `my` |
| `init()` | Once, before the first `render`. It can be `async` |
| `key(event)` | For keys that no text field took. Without it, the arrow and page keys scroll |
| `pointer(event)` | For a press outside your controls, and where it is dragged. `event` has `type` (`down`, `move` or `up`), `x`, `y` and, on `down`, the `ui.hit` area as `hit` |
| `wheel(event)` | For scrolling and pinching outside your scroll areas. Add `dx` and `dy` to where you draw, and multiply your scale by `Math.exp(event.zoom)` |
| `paneContext()` | Returns up to 1,024 characters that tell the agent in the chat beside the tab what is on screen |

Only `render` is required.

- **Draw everything, every time.** There are no elements to keep or update. Keep your data in variables and draw from them.
- **Controls answer where you draw them.** `ui.button` returns `true` in the `render` after a click.
- **Everything that asks Diri for something returns a promise.** When the answer comes, Diri draws again.
- **Use `diri.on` to hear about changes,** and read again in it. There is no need to check on a timer.
- **Use the names of colours,** such as `"text"`, `"muted"` and `"good"`. The tab then follows the person's theme.
- **Acting outside the tab needs a click or a key.** Opening something or writing to an agent works within five seconds of one in the tab, one thing for each.

It is plain JavaScript and not a web page: there is no `document`, no `fetch`, and no `import` of other files. To use a library, bundle it into `plugin.js`.

## Reference

`diri.d.ts`, in the folder that `--plugin new` makes, has the exact types. Positions and sizes are in points from the top left of the tab.

### Drawing

| Call | What it does |
| --- | --- |
| `draw.text(text, x, y, maxWidth, size, color, style, align)` | Draws one line of text |
| `draw.textMeasure(text, size, style)` | Returns how wide the text would be |
| `draw.rect(x, y, w, h, fill, radius, border, borderWidth)` | Draws a rectangle |
| `draw.line(x1, y1, x2, y2, width, color)` | Draws a straight line |
| `draw.curve(x1, y1, cx1, cy1, cx2, cy2, x2, y2, width, color)` | Draws a curved line |
| `draw.icon(x, y, size, name, color)` | Draws an icon, by its name in `diri.d.ts` |
| `draw.image(image, x, y, w, h, radius)` | Draws a picture from `fs.image` or `net.image`, as large as fits. Without `h`, its height follows from its width |
| `draw.clipPush(x, y, w, h)`, `draw.clipPop()` | Limit what is drawn between them to that area |

A click on a picture opens it large, unless your plugin put something there that can be clicked. About six large pictures fit in view at once.

Text longer than `maxWidth` ends in “…”. `style` is `regular`, `medium`, `semibold`, `mono` or `tabular`, and `align` is `left`, `center` or `right`.

Colours are a name, `"#rrggbb"` or `"#rrggbbaa"`. The names are `bg`, `surface`, `elevated`, `border`, `border-strong`, `text`, `secondary`, `muted`, `accent`, `good`, `warn`, `bad`, `hover`, `active`, `primary-bg`, `primary-fg`, and `series-0` to `series-7` for charts.

### Controls

`id` is a name of your own, different for each thing on screen.

| Call | What it does |
| --- | --- |
| `ui.button(id, label, x, y, w, h, variant, disabled)` | Returns `true` after a click. `variant` is `primary`, `secondary`, `outline` or `ghost` |
| `ui.tab(id, label, x, y, w, h, active)` | Returns `true` after a click |
| `ui.row(id, x, y, w, h, selected)` | Returns `1` when clicked, `2` under the pointer, `3` for both |
| `ui.hit(id, x, y, w, h)` | An area with no look of its own. Returns `true` after a click |
| `ui.hovered(id)` | Returns `true` while the pointer is on it |
| `ui.checkbox(id, label, x, y, checked)` | Returns `true` after a click |
| `ui.input(id, placeholder, x, y, w, h)` | Returns `{ value, changed, submitted }`. Diri keeps what is typed |
| `ui.setInput(id, value)` | Changes what is in a text field |
| `ui.scroll(x, y, w, h, contentHeight)` | Returns how far the area is scrolled. Subtract it from what you draw there. Up to 4 in a tab |
| `ui.scrollTo(offset, area)` | Scrolls an area |
| `ui.pill(text, x, y, h, tone)` | Draws a small label and returns its width |
| `ui.metric(label, value, delta, x, y, w, h, tone)` | Draws a number with its name and how it changed |
| `ui.surface(x, y, w, h, level, radius)`, `ui.divider(x, y, w)` | Draw a panel, and a thin line |
| `ui.setCursor(cursor)` | Changes the pointer |

### Asking Diri

| Call | What you get | Needs |
| --- | --- | --- |
| `threads.list()`, `threads.active()` | Chats, or the one beside the tab | `threads:read` |
| `threads.send(id, message, { images })` | The message is in the chat, with up to 8 pictures from `fs.image` or `net.image`. Write `[Image 1]` where the first belongs | `threads:send` and a click |
| `events.list()` | The last 100, newest first | `events:read` |
| `notes.list()` | Names and when they changed | `notes:read` |
| `schedules.list()` | Names and when they run next | `schedules:read` |
| `git.log({ limit })` | Commits of every branch, 100 unless you say, 1,000 at most | `git:read` |
| `git.status()` | `{ branch, dirty, cwd }`, or `null` outside a repository | `git:read` |
| `git.branches()` | Each with `name`, `sha` and `current` | `git:read` |
| `fs.read(path)` | A text file, up to 256 KB | `fs:read`, or `fs:read:~/<folder>` |
| `fs.image(path)` | A PNG, JPEG or GIF to draw or send, with its size as `w` and `h` | The same |
| `net.image(url)` | Downloads an `https://` PNG, JPEG or GIF (and WebP on Mac), cached locally, to draw or send | `images:https` |
| `exec(program, args)` | `{ code, stdout, stderr }`. It fails with “isn't installed” when there is no such program | `exec:<program>`, or `git:write` for `git` |
| `mcp.call(server, tool, args)` | What the tool answers | `mcp:<server>` |
| `nav.openThread(id)`, `nav.openNote(id)` | It opens in Diri | `nav` and a click |
| `nav.openDiff(sha)` | The project's changes open, or those of one commit | `nav` and a click |
| `nav.openFile(path, line)` | The file opens, at that line | `nav` and a click |
| `nav.openUrl(url)` | The link opens in its own app | `url:https` or `url:<app>`, and a click |
| `storage.get`, `set`, `del`, `list` | What was saved. Anything JSON can hold, kept on this computer | No permission |

`storage` takes an optional last argument that keeps the same names apart, for example a project's folder.

`diri.on(name, fn)` runs `fn` when something changed, and returns a function that stops it. The names are `threads`, `events`, `notes`, `schedules`, `git`, `files` (something changed in a folder of an `fs:read:~/<folder>` permission), `project` (the tab is in another project) and `shown` (the tab came into view, or the person came back to Diri with it open). Another app may have changed something in the meantime, so `shown` is the time to look again.

Paths are those in the project, such as `src/app.ts`. A file in another folder you asked for starts with it: `~/notes/today.md`.

`setTimeout`, `setInterval`, `requestAnimationFrame` and `console` work as in a browser. While nobody sees the tab, timers run at most once a second.

### Limits

| What | At most |
| --- | --- |
| Processor time to start | 5 seconds |
| Processor time for one event, timer or frame | 1 second |
| Memory | 64 MB |
| Things drawn in a frame | 20,000 |
| Saved data | 2,000 names, 64 KB each, 10 MB in all |
| Files | 128, 4 MB each, 16 MB in all |

Waiting for an answer doesn't count. A plugin that goes over a limit is stopped. The window never waits for it, so nothing else slows down.

An error that nothing catches in `init` or `render` stops the plugin too, and its tab shows the error with the line it came from. An error in an event, a key or a timer only goes to the log.

## Skills

Put each skill in `skills/<name>/SKILL.md` and add the `skills` permission.

```markdown skills/tag/SKILL.md
---
name: tag
description: Tag a release and write its notes. Use when someone asks to ship a version.
---
1. Read the commits since the last tag.
2. Suggest a version number and wait for an answer.
3. Tag it, and write the notes from the commits.
```

`name` has to be the same as the folder's. The folder can hold other files that the skill mentions. People type `/release-flow:tag`, and Claude, Codex and Pi also pick a skill by its `description`, so say when it is useful.

Skills reach agents on this computer: all of them in chats, and Claude Code and Pi in terminals.

## MCP servers

A server has a `url` that starts with `https://`, or a `command` with `args`. It joins the person's list in **Settings › MCP servers** and is on while the plugin is.

- Don't put keys in the manifest. The person enters them in the server's menu, with **Set API key** or **Set environment**.
- A server the person already has isn't added twice.
- If an update changes a server's address or command, its saved sign-in and keys are deleted.

## Share it

Put the folder in a public GitHub repository. People add it as `owner/repo`, or `owner/repo:folder` when it isn't at the top. A tag such as `v1.2.0` lets them stay on one version with `owner/repo@v1.2.0`.

What a person allows is that exact copy of the files. Every update is reviewed again, so say in your release what changed and why it needs a new permission.
