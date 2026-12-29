# Plugins

How plugins work inside Diri. Two pages of the user documentation cover the rest:

- `website/docs-src/plugins.md`: adding, allowing and removing one
- `website/docs-src/writing-plugins.md`: writing one, with the manifest, the permissions, everything
  a tab can call, and the limits

`plugins/diri.d.ts` has the types. A change to what a plugin can do belongs in all three places: the
code, the types and the guide. GitHub inbox and Create a plugin, which come with Diri, are plugins like any
other: `plugins/github-inbox`, `plugins/create-plugin`. `plugins/starter.js` is what `--plugin new` writes.

To try a change to the API, make a plugin in a terminal inside Diri, where `"$DIRI_CLI"` is the
program that is running:

```sh
"$DIRI_CLI" --plugin new my-plugin
"$DIRI_CLI" --plugin add ./my-plugin   # then allow it in Settings > Plugins
```

## The files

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
| `src/plugin_watch.c` | Says when a folder it may read changes |
| `src/plugin_view.odin`, `src/plugin_page.odin` | Drawing a frame, and the tab around it |
| `src/plugin_agents.odin` | Skills and MCP servers for agents |
| `src/plugin_storage.odin` | What plugins save |
| `src/plugin_builtins.odin` | The plugins that come with Diri |
| `src/plugin_settings.odin` | Settings > Plugins |
| `src/skin_plugin.odin` | Declarative OS skin plugins (`manifest.json` `"skin": "skin.json"`) |

## One frame

1. The window sends its plugin what happened, such as a click or a new size.
2. The plugin's process runs the code and sends back a list of drawing commands.
3. The window draws the newest list it has, in every frame, whether or not a new one came.

The window sends and never waits. A list from a plugin is checked before it is drawn: counts, text
positions, colours and icons all have to be in range. Text fields and scrolling belong to the window,
so typing and scrolling stay immediate even when the plugin is slow.

## Pictures

A plugin never gets what is in a picture. `fs.image` answers with a number and a size, and the
number stands for the file in `draw.image` and `threads.send`. The window reads the file itself, so
the plugin can only name one that was checked. The pictures of all of Diri share one texture, so a
frame draws at most half of it (`PLUGIN_IMAGE_ROOM`) and leaves the others grey.

## What closes a plugin off

The process has no way to reach files, the network or other programs, so all it can do is ask Diri,
which checks the permission each time.

| System | How |
| --- | --- |
| macOS | The system sandbox, with nothing allowed |
| Linux | A list of allowed system calls. None of them opens a file or a connection |
| Windows | No child processes, no generated code, low integrity. It can't change the person's files, but code that broke out of the JavaScript engine could read them and use the network |

If the system won't close the process off, the plugin doesn't start.

A program allowed with `exec:`, and a server that runs here, are not closed off. They can do what the
person can, which is why Diri marks them as high risk. Agents run as the same user as Diri, so
one that sets out to edit `lock.json` could. "Only the person can allow a plugin" raises the bar, but
is not a hard boundary.

## Skills for agents

`plugin_agents.odin` copies the skills of each plugin that is on to
`~/.diri-odin/plugin-skills/<id>-<digest>/`, with a small `.claude-plugin/plugin.json`. Agents get
that folder and never the plugin's own, because they would also load hooks and commands from it that
nobody was asked about. A folder never changes after it is written. The ones that are no longer used
go when the daemon starts.

## What is stored

| Where | What |
| --- | --- |
| `~/.diri-odin/plugins/lock.json` | Each plugin: where it came from, the version, the digest and permissions that were allowed, and whether it is on |
| `~/.diri-odin/plugins/` | The copies of the plugins that came from GitHub |
| `~/.diri-odin/plugins/storage.sqlite` | What plugins saved with `diri.storage` |
| `~/.diri-odin/plugin-skills/` | The skills agents read |
| `mcp-servers.json` | A plugin's servers, with `plugin`, `plugin_off` and `plugin_was_on` beside the usual fields |
| The window's layout | A tab of the kind `plugin`, with its `plugin_id` |

A Diri from before plugins opens all of these. It leaves plugin tabs out of the window, and shows the
servers of a plugin as ordinary ones that can be removed.

`plugins_changed` is the one message that was added between the app and the daemon. The app sends it
when a plugin is allowed, turned off or removed, and the daemon reads `lock.json` again.

## Declarative OS skins

A plugin can ship a complete OS skin with `"skin": "skin.json"` in `manifest.json` and no JavaScript
entry or permissions. Diri audits `skin.json` at install time, verifies its SHA-256 digest through
`lock.json`, and loads it directly into the native `Skin_Spec` + palette renderer with zero QuickJS
processes. Enabled skin plugins appear automatically in **Settings > Appearance > Skin** alongside
Diri's built-in skins (and can be toggled on/off in **Settings > Plugins**).

The materials a skin names in `"materials"`:

| Key | Values |
| --- | --- |
| `chrome` | `flat`, `aqua_pinstripe`, `classic_bevel`, `aero_glass`, `ios6_linen`, `blades`, `luna` |
| `button` | `flat`, `aqua_gel`, `classic_3d_bevel`, `aero_split`, `ios6_bezel`, `blades_gloss`, `luna_push` |
| `input` | `flat`, `inset_bevel`, `classic_sunken`, `aero_box`, `ios6_field`, `blades_field`, `luna_box` |
| `progress` | `matrix_dots`, `aqua_barber_pole`, `classic_blocks`, `aero_green_sweep`, `blades_tube`, `luna_blocks` |
| `scrollbar` | `overlay`, `aqua_gel_track`, `classic_3d_track`, `aero_track`, `luna_track` |
| `selection` | `pill`, `full_row_gloss`, `classic_solid`, `aero_glass_row`, `blades_light` |
| `traffic` | `native_os`, `aqua_orb`, `classic_win95`, `aero_caption`, `blades_orb`, `luna_caption` |
| `bubble` | `flat`, `balloon`: messages and replies on glossy balloons with tails |
| `list` | `inset`, `ruled`: sidebar rows the full width of the list, with rules and section bands |

`"centered_titles": true` centres pane titles. `balloon` takes `reply_bubble_bg` and
`reply_bubble_border`, `ruled` takes `section_top` and `section_bot`, and `title_fg` colours the
titles. `active_fill` is the fill behind small active controls (`selection_bot` when it is left out).

A skin can bring its own fonts: `"fonts"` lists up to four `.ttf` or `.otf` files in the plugin's folder,
and `ui_font` names their family. `ui_font` can also list families, best first (`"Monda, Trebuchet MS"`):
the first one that came with the skin or is installed is used. Only macOS loads a skin's fonts; elsewhere
the last family in the list is asked for. `title_font` is a second list for the window's caption and the
sidebar's headings.

`colors.danger` is the ink for errors and for what removes something. A skin that leaves it out keeps the
usual red. The same goes for every other key: what is left out has a default.

### Blades

`"chrome": "blades"` (`src/skin_blades.odin`, kind 37 in the shaders) draws one coloured panel across
the window between silver blades. The blades on the left are the projects: the one on screen is the tab
in the panel's colour, and a click on another opens its newest session. It goes with
`blades_gloss` (button), `blades_field` (input), `blades_tube` (progress), `blades_light` (selection) and
`blades_orb` (traffic).

### Luna

`"chrome": "luna"` (`src/skin_luna.odin`, modes 30 to 33 of the skin quad in the shaders) draws a blue
caption bar and frame around the window and puts the sidebar's groups in boxes on a blue ground. It
goes with `luna_push` (button), `luna_box` (input), `luna_track` (scrollbar), `luna_blocks` (progress)
and `luna_caption` (traffic), and needs `"caption_bar_height": 30` in `metrics`. The caption, frame and
buttons keep their own colours; `colors` sets the rest.

| Key | What it is |
|---|---|
| `metrics.frame_left`, `metrics.frame_right` | Room at the window's sides for the blades. Narrow windows get fewer |
| `metrics.footer_band` | Height of the band along the bottom, which holds the sidebar's footer and the composer's settings row |
| `colors.canvas_bg` | The panel |
| `colors.titlebar_right`, `colors.titlebar_fg` | The header and the footer band, and the ink on them |
| `colors.chrome_bg` | The silver of the blades |
| `colors.selection_top` | The light on a selected row |

A terminal, a note, a diff or a web page gets a page of its own on the panel, in `surface_card`'s colour.

## Tests

`src/plugin_tests.odin` starts real plugin processes. `test_plugin_that_hangs_leaves_the_window_alone`
measures the window's frames while a plugin loops for ever, and
`test_plugin_process_is_closed_off` tries to read, write, connect and start a program from inside.
Set `DIRI_PLUGIN_PNG=<folder>` to save pictures of the tabs and the settings page.
