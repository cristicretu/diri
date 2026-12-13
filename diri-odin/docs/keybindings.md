# Keyboard shortcuts

Every app command that has a shortcut has a stable id and default keys in one table
(`src/keybindings.odin`). Key handling in `app_frame` asks that table which command a key runs, then
runs it. People change keys in Settings › Keyboard or in `~/.diri-odin/keybindings.json`.

## The file

A list of entries, read as JSON5 (comments and trailing commas are fine):

```json5
[
  { "key": "cmd+shift+k", "command": "palette.open" },   // add a key
  { "key": "cmd+k", "command": "-palette.open" },        // take a key away from a command
  { "command": "-session.goTo9" },                       // take all its keys away
  { "key": "cmd+j", "command": null },                   // nothing on this key
  { "key": "cmd+e", "command": "chat.find", "when": "chatFocus && !dialogOpen" }
]
```

- Keys: `cmd`, `ctrl`, `alt`, `shift` joined with `+`, then one key: a character (`k`, `1`, `[`,
  `/`) or `up down left right enter escape tab backspace delete home end pageup pagedown space`.
  Off macOS `cmd` is Ctrl, as everywhere else in the app (`platform_keys.odin`).
- Every key needs `cmd` or `ctrl`, so a shortcut never eats typing. `cmd` with `a c v x z` is kept
  for copy, paste and undo.
- `when`: `terminalFocus`, `noteFocus`, `browserFocus`, `chatFocus`, `dialogOpen`, each optionally
  with `!`, joined by `&&`.
- Later entries win. When an entry takes a key another command still has (same key, same `when`),
  the earlier one loses it and Settings says so.

Command ids are listed in Settings › Keyboard (hover a row) and in `KEY_CMD_ID`. Ids never change;
a renamed command gets a new id.

## Loading

Defaults first, then the file's entries in order. An entry that is wrong (unknown command or key,
no modifier, unknown condition) is skipped and the rest apply. A file that isn't readable as a list
of entries leaves all the defaults, and Settings won't rewrite it until it is fixed. Each problem is
reported once with its line: briefly at the top of the window after the load, and for as long as it
lasts at the top of Settings › Keyboard.

The file is checked at most every half second while frames are drawn (one `stat`), so an edit shows
up the next time the window does anything: there is no watcher thread and nothing runs while idle.

Settings rewrites the file when a key is changed there, keeping every entry that isn't about the
changed command. Comments in the file are not kept.

## Matching

A key matches a binding when the key is the same and its modifiers are the binding's. The defaults
keep the slack the old hard-coded checks had: ⌘J fires with ⌥ or ⌃ held (⌘⇧J is its own command), ⌘P
only without ⇧, ⌘⇧T was separate from ⌘T. That slack is `ignore` on a default; keys from the file are exact. Of
several matches the one with more modifiers of its own wins, then an exact match, then the later one.
`test_keys_defaults_match_old_checks` runs every key and modifier combination through the table and
through a copy of the old checks.

Keys no command has go on exactly as before (fields, menus, the terminal), so a terminal still gets
every key the app doesn't bind.

⌘↑, ⌘↓ and ⌘R are checked before open menus and fields see the key, and only with nothing open, as
they were. Everything else is checked after the text-editing keys.

## Menus

The macOS menu items (File › New Tab, View › Toggle Sidebar…) show the key their command has now.
A menu item still sends the key it was made with, marked as coming from the menu; `keys_frame_begin`
turns that into the command's current key, or runs the command directly when it has none.

## Hold for the launch ring

A key bound to `session.new` (⌘T, ⌘N) starts a session when tapped. Held past 230 ms it opens a
ring of what the home screen offers instead (`launch_ring.odin`): point toward one and let go to
start it, or let go first and click. A menu item clicked with the mouse has no release to wait for,
so it starts a session at once. Repeats of a held key are swallowed: one press is one action.

## Find

`chat.find` (⌘F) opens the find bar from the late `switch` in `app_frame`. With nothing to search
(a web page, a note, an open dialog) the key passes on. ⌘G and ⇧⌘G, and the bar's own keys, stay in
`chat_find_event`.
