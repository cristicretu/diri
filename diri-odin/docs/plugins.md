# Plugins

A plugin is a folder with a `manifest.json` and any of these:

- a tab of its own, written in JavaScript (`plugin.js`)
- skills for every agent (`skills/<name>/SKILL.md`)
- MCP servers for every agent

Agenda and Git graph, which come with Diri, are plugins too: `plugins/agenda`, `plugins/git-graph`.

## Making one

In a terminal inside Diri, `"$DIRI_CLI"` is the program to run. Elsewhere it is `diri-odin`.

```sh
"$DIRI_CLI" --plugin new my-plugin     # a small one that works, with types for your editor
"$DIRI_CLI" --plugin add ./my-plugin   # then allow it in Settings > Plugins
"$DIRI_CLI" --plugin check ./my-plugin # what it asks for, and mistakes in it
"$DIRI_CLI" --plugin log my-plugin     # what it printed with console.log
```

A plugin added from a folder runs from that folder. Its tab starts over by itself when an agent
finishes a turn, when you come back to Diri from another app, and with ⌘⇧R (Ctrl+Shift+R on Linux
and Windows). So you can ask an agent to write one and watch it change. An agent can add a plugin,
but only you can allow it.

## manifest.json

```json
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

`id`, `name` and `version` are required. Leave `entry` out when there is no tab. Icon names are in
`plugins/diri.d.ts`.

| Permission | What it allows |
| --- | --- |
| `threads:read` | Titles, folders, state and the start of the last message of chats |
| `threads:send` | Messages to agents, after a click, three a minute, marked as from the plugin |
| `events:read` `notes:read` `schedules:read` | The event log, the names of notes, scheduled tasks |
| `nav` | Opening chats, notes, files and changes in Diri, after a click |
| `git:read` | The project's log, status and branches |
| `git:write` | `exec("git", …)` with commands that change things |
| `fs:read` | Text files of the project, except those that hold keys |
| `exec:<program>` | Running that program. Shells, interpreters and download tools can't be named |
| `mcp:<server>` | Calling the tools of an MCP server that is on in Diri |
| `url:https`, `url:<app>` | Opening links, after a click. Apps: slack, linear, notion, figma, vscode, cursor, zed |
| `skills` | Giving agents the skills in the folder |

Each server in `mcpServers` is asked about like a permission, with its address or command shown.
Storage and drawing need no permission.

## The tab

`plugins/diri.d.ts` lists everything a tab can use. The shape of one:

```js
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

- `render` draws the whole tab each time. Diri calls it when something happened: a click, a key, an
  answer, an event, a timer, a new size. There is nothing to subscribe to and no elements to keep.
- Everything that asks Diri for something returns a promise. A frame follows the answer.
- Use `diri.on` to hear about changes instead of asking on a timer.
- Use names for colours ("text", "muted", "good"), and the tab follows the person's theme.
- Calls that act outside the tab work within five seconds of a click in it, one call for each click.
- `paneContext()` tells the agent in the pane beside the tab what is on screen. The agent is told
  that the text comes from a plugin.
- An error that nothing catches in `init` or `render` stops the plugin. The tab shows the error and
  where it happened.

What a tab may use up:

| | Limit |
| --- | --- |
| Processor time for one event, timer or frame | 1 second |
| Processor time to start | 5 seconds |
| Memory | 64 MB |
| Commands in a frame | 20,000 |
| Storage | 2,000 keys, 64 KB each, 10 MB in all |
| Files | 128, 4 MB each, 16 MB in all |

Waiting for an answer doesn't count. A plugin that goes over is stopped, with a button to start it
again. The window never waits for a plugin, so nothing else slows down.

## Skills

Each `skills/<name>/SKILL.md` is a skill in the usual format. A `name` in it has to be the same as
the folder's. The folder can hold other files that the skill mentions.

| Agent | How it gets them | In the "/" menu |
| --- | --- | --- |
| Claude, Codex | They load them with their own skills, and pick one by themselves when it fits | `/release-flow:tag` |
| Pi | The same | `/skill:tag` |
| Others | Diri adds the skill's text to a message that names it | `/release-flow:tag` |

Codex in a terminal and agents on another computer don't get them yet.

## MCP servers

A plugin's servers join the list in Settings > MCP servers and go to every agent the same way
(`docs/mcp-proxy.md`). They are on while the plugin is on. Each can be turned off there by itself,
but it leaves the list only with the plugin.

- A server the person already has is not added a second time.
- Keys don't belong in a manifest. A server that needs one gets it from the person: "Set API key" or
  "Set environment" in its menu in Settings.
- When an update changes a server's address or command, the sign-in and keys of the old one are
  deleted.

## Sharing one

Put the folder in a public GitHub repository. People add `owner/repo` in Settings > Plugins,
`owner/repo:folder` when it isn't at the top, and `owner/repo@v1.2.0` for one version. The address
of a repository or a folder on github.com works too.

Diri copies the files and shows what the plugin asks for, along with anything in them worth a second
look. What the person allows is that exact copy, so an update is asked about again, and so is a copy
with one byte changed. A plugin that runs from a folder is only asked about again when it wants more
than before.

## Inside Diri

| File | What it does |
| --- | --- |
| `src/plugin_manifest.odin` | Reads `manifest.json`, and says permissions in words |
| `src/plugin_install.odin` | Adding, allowing, removing, `plugins/lock.json`, `--plugin` |
| `src/plugin_security.odin` | Checks on paths, programs and links, the digest of the files, the scan before allowing |
| `src/plugin_host.odin` | A plugin's process (`--plugin-host`): runs its JavaScript and collects a frame |
| `src/plugin_qjs.c`, `src/plugin_api.js` | The JavaScript engine (QuickJS-NG, `src/vendor/quickjs`) and the `diri` object |
| `src/plugin_sandbox.c` | Closes that process off, and ends it when it runs too long |
| `src/plugin_wire.odin` | The messages between the two processes |
| `src/plugin_proc.odin` | Diri's side of the process: starting, reading, stopping |
| `src/plugin_calls.odin` | What a plugin can ask for, the permission each call needs, and the thread it runs on |
| `src/plugin_view.odin`, `src/plugin_page.odin` | Drawing a frame, and the tab around it |
| `src/plugin_agents.odin` | Skills and MCP servers for agents |
| `src/plugin_settings.odin` | Settings > Plugins |

### One frame

1. The window sends its plugin what happened, such as a click or a new size.
2. The plugin's process runs the code and sends back a list of drawing commands.
3. The window draws the newest list it has, in every frame, whether or not a new one came.

The window sends and never waits. A list from a plugin is checked before it is drawn: counts, text
positions, colours and icons all have to be in range. Text fields and scrolling belong to the window,
so typing and scrolling stay immediate even when the plugin is slow.

### What closes a plugin off

The process has no way to reach files, the network or other programs, so all it can do is ask Diri,
which checks the permission each time.

| System | How |
| --- | --- |
| macOS | The system sandbox, with nothing allowed |
| Linux | A list of allowed system calls. None of them opens a file or a connection |
| Windows | No child processes, no generated code, low integrity. It can't change the person's files, but code that broke out of the JavaScript engine could read them |

If the system won't close the process off, the plugin doesn't start.

A program allowed with `exec:`, and a server that runs here, are not closed off. They can do what the
person can, which is why Diri marks them as high risk. Agents run as the same user as Diri, so
one that sets out to edit `lock.json` could. "Only the person can allow a plugin" raises the bar, but
is not a hard boundary.

### Skills for agents

`plugin_agents.odin` copies the skills of each plugin that is on to
`~/.diri-odin/plugin-skills/<id>-<digest>/`, with a small `.claude-plugin/plugin.json`. Agents get
that folder and never the plugin's own, because they would also load hooks and commands from it that
nobody was asked about. A folder never changes after it is written. The ones that are no longer used
go when the daemon starts.

### Tests

`src/plugin_tests.odin` starts real plugin processes. `test_plugin_that_hangs_leaves_the_window_alone`
measures the window's frames while a plugin loops for ever, and
`test_plugin_process_is_closed_off` tries to read, write, connect and start a program from inside.
Set `DIRI_PLUGIN_PNG=<folder>` to save pictures of the tabs and the settings page.
