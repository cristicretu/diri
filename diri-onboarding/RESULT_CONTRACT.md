# Diri Onboarding → Diri Odin: `result.json`

Diri Onboarding is a separate program. It never writes Odin's state. When the person
presses **Done**, it writes one file, and Odin applies that file the next time it starts.
Odin does not read this file yet. This document describes the format and how Odin should
apply it.

## Where it writes

- `~/.diri-onboarding/result.json` (the folder is `0700`; the file is written to a temporary
  file and then renamed into place).
- `~/.diri-onboarding/sandbox/`: the program sets `HOME` to this folder after it starts,
  because `platform_macos.m` writes `$HOME/.diri-odin/window.json` whenever the window
  moves. As a result nothing is ever created under the real `~/.diri-odin`.
- Closing the window without pressing Done writes nothing.
- Imports are only scanned. Nothing is copied, moved or changed.

`test_writes_only_under_onboarding_dir` checks all of this against a scratch HOME. It runs
every section and scene, commits the theme editor and writes the result. It then compares
every file in the home before and after.

## Schema (version 1)

```jsonc
{
  "version": 1,
  "written_at": 1765000000,            // unix seconds
  "completed": true,                   // pressed Done
  "prefs": {                           // exactly Odin's Store_Prefs keys and ranges
    "theme_preset": 0,                 // 0 Neutral, 1 Rosé Pine, 2 Catppuccin, 3 Tokyo Night, 4 Nord, 5 Gruvbox
    "theme_auto": true,                // built-in preset that follows the system appearance
    "dark_mode": false,
    "theme_id": "",                    // id of custom_theme when it is the chosen theme, else ""
    "sidebar_side": 0,                 // 0 left, 1 right
    "size_tier": 0,                    // 0 comfortable, 1 compact
    "locale": 0                        // 0 English, 1 Español, 2 中文
  },
  "appearance": "auto",                // "auto" | "light" | "dark" (also for custom themes)
  "custom_theme": null,                // or one entry exactly as Odin's themes.json writes it
  "start_in": "chat",                  // "chat" | "terminal": what a new session opens as
  "computer_use": "",                  // "" untouched | "set_up" | "not_now"
  "import": {                          // only sources found AND left checked
    "diri1": {
      "dir": ".../Library/Application Support/Dirijor",
      "projects": [{"name", "path"}],
      "sessions": [{"id", "title", "cwd", "project_path", "agent", "resume_id", "archived"}],
      "hosts": ["user@host"],          // ssh targets from hosts.json
      "notes": ["/abs/path/note.md"]
    },
    "history": {                       // Claude Code / Codex / Pi conversations, grouped by repo
      "projects": [{"name", "path", "sources": ["claude","codex","pi"], "conversations", "last_active"}]
    },
    "herdr": {
      "dir": "~/.config/herdr",
      "panes": [{"workspace", "cwd", "label", "agent", "resume_id"}]
    }
  }
}
```

The `prefs` object is parsed by Odin's own `store_prefs_from_json`. The tests run that
parser on it, and also run `themes_parse` on `custom_theme`.

## How Odin should apply it (not wired)

On launch, if `~/.diri-onboarding/result.json` exists, `completed` is true and the file is
newer than the last time Odin applied it:

1. Merge `prefs` into `Store_Prefs` using `store_prefs_from_json`, then persist it. Set
   `onboarding_completed = true` so the old stepped onboarding (`onboarding.odin`) does not
   show.
2. If `custom_theme` is present, upsert it into the theme store with `themes_upsert`, keeping
   its `id`. If `prefs.theme_id` names it, select it.
3. `start_in`: Odin does not have this preference yet. It needs a default for what ⌘T opens
   (chat or terminal).
4. `computer_use == "set_up"`: start the existing Cua driver setup flow. `"not_now"`: leave it
   alone.
5. `import`:
   - `diri1`: run the existing `diri1_scan_dir` import for those sessions. It is idempotent
     on `id`.
   - `hosts`: add them to Settings › Hosts.
   - `notes`: copy them into Odin's notes.
   - `history`: mark those projects as selected in discovery.
   - `herdr`: open one session per pane. Resume `claude` panes with `resume_id`.
6. Record that the result has been applied (for example, store `written_at`). Leave the
   file in place, because `--replay` reads it to start from the last answers.

Replay needs a **Help › Welcome to Diri** menu item in Odin that launches
`Diri Onboarding.app --replay`. The page already says to look for it there.

## What is shared with Diri Odin

Nothing is copied. The program imports `diri-odin/src` read-only as an Odin package. That
package provides drawing, themes, the theme editor, discovery, the Diri 1.0 scan and the
Metal platform layer. `build.sh` builds `platform_macos.a` from Odin's own `.m` and `.c`
sources into `build/obj/`. It places that build at `diri-odin/src/platform_macos.a` only
when that file is missing or out of date, because the package's `foreign import` points
there. That path is git-ignored by `diri-odin/.gitignore`.
