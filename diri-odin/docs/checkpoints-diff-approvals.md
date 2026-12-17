# Checkpoints, diff pane, approvals and plans

This note covers what exists today and what comes next.

## Checkpoints (`src/checkpoints.odin`)

- Refs live under `refs/diri/checkpoints/<thread>/`. The thread id is made ref-safe.
  - `pre/<N>` is the work tree just before turn N starts.
  - `turn/<N>` is the work tree when turn N ends, whatever the outcome (done, error or Stop).
  - `turn/0` is the baseline. The first `pre/<N>` capture creates `turn/<N-1>` when it is missing,
    and never moves an existing one (`update-ref <ref> <new> ""`).
- How a capture works: copy the real index to `<gitdir>/diri-checkpoint-index-<pid>-<seq>`, then
  run `git add -A -- :/` with `GIT_INDEX_FILE` pointing at the copy, then `write-tree`, then
  `commit-tree` (parent HEAD, author "Diri", gpgsign off), then `update-ref`. The real index, HEAD
  and branches are never written. Ignored files are not captured.
- Hooks live in the daemon, which is where runs live:
  - `daemon_launch_thread_turn` calls `checkpoint_turn_begin` before spawning the CLI.
  - `daemon_finish_job` calls `checkpoint_turn_end`.
  - When a steer supersedes a turn without a finish, the next begin closes it.
  - N is the number of user prompts in the thread.
- Captures run on one worker thread, fed by a mutex-guarded queue in heap memory. The daemon loop
  never blocks on git.
- `checkpoint_restore(cwd, thread, turn)` restores files only. It removes current files
  (tracked, plus untracked that are not ignored) that the checkpoint lacks, then runs
  `git restore --source <c> --worktree -- :/`. The index is untouched, and empty directories are
  left behind.

Known gaps:
- The begin capture is queued, not awaited. If the agent edits files within milliseconds of
  launch, the edit can land in `pre/N`.
- There is no GC of old refs.
- Submodules and nested repos are not excluded.
- Sparse checkouts and skip-worktree entries are not handled.
- There is no restore UI.

## Diff (`src/diff_pane.odin`, `diff_view.odin`, `diff_syntax.odin`, `diff_words.odin`, `diff_comments.odin`)

- Data (`diff_pane.odin`, background only):
  - `diff_parse_patch` turns `git diff --patch` into files, hunks and lines, with old and new line
    numbers, status (added, deleted, renamed), binary files and "\ No newline".
  - Ranges (`diff_resolve_range`): Last turn is `pre/N` (or `turn/N-1`) to `turn/N`. Uncommitted
    is HEAD to the work tree, Branch is `merge-base(HEAD, origin/HEAD | origin/main | main)` to the
    work tree. Work-tree scopes run `git update-index -q --refresh` first (a stale stat cache made
    every diff rehash every file: 320 ms -> 14 ms), then `git diff <from>`, and add untracked files
    read from disk (`ls-files --others --exclude-standard`; embedded repos skipped, 1 MB per file).
    The old snapshot-tree path (`add -A` into a private index) took 0.8-1.5 s warm and 5.5 s cold
    on the main checkout; the new load is about 200 ms there including parsing and highlighting.
  - `diff_enrich`: syntax spans per line (`diff_syntax.odin`, one pass, multi-line state carried),
    del/add pairing and word-level change ranges (`diff_words.odin`, token LCS), and the new-side
    file text for expanding hidden context (work tree read, or one `git cat-file --batch`).
  - Uncommitted has a filter (`Diff_Filter`): Staged is `git diff --cached HEAD` (the empty tree
    before the first commit) with hidden context read from the index, Unstaged is `git diff --ours`
    plus untracked files.
  - Results are cached per (cwd, scope, filter, thread for Last turn), 8 entries LRU. `diff_prefetch_tick`
    loads all three scopes when a thread gains focus or its run ends, so the pane paints the cached
    diff at once and swaps in the refresh.
- UI (`diff_view.odin`): a `Session_Kind.Diff` tab ("Changes") opened as a split pane right of the
  thread from the workspace popover's Changes row. Scope switch in the pane header; toolbar with
  totals, Unified / Split, refresh. File list (wide panes), sticky file headers (click to
  collapse), "N unchanged lines" separators with expand up / down 20 / all, line numbers, syntax
  colors, word highlights.
- Staging (`diff_git_actions.odin`): All / Staged / Unstaged shows only while something is staged,
  and goes back to All when nothing is. Staged offers Unstage per file and hunk. Unstaged offers
  Stage and Discard, and its Discard returns to the staged content, never to HEAD.
- Keys (`diff_nav.odin`): `]` `[` next / previous file, `j` `k` next / previous hunk, `s` stages the
  current file (unstages it in Staged, or when all of it is staged). The current file is the last
  one reached by key, file list or click, until the diff is scrolled; then it is the one on top.
- Comments (`diff_comments.odin`): click or drag lines (shift-click extends), press "+" or Enter,
  write, Enter saves. Stored in `~/.diri-odin/diff-comments/<thread>.json`. "Add N comments to
  prompt" inserts them (path:lines, quoted code, text) into the thread's composer.
- ⌘C copies the selected lines, ⌘A selects the current file (`edit_commands.odin` surfaces
  `Diff` and `Diff_Comment`).
- Frames read a prebuilt row table (rebuilt on change only): 0.5 ms average, under 0.9 ms worst
  while scrolling a 3.9k-row diff, unified or split.

Next steps:
- Per-turn picker. `checkpoint_latest_turn` exists, but there is no list yet.
- Horizontal scroll or wrap. Long lines are clipped, and each line caps at about 236 bytes
  (draw_text shapes 256 glyphs).
- Word-level highlights and syntax colour.
- A "Restore to this turn" action that calls `checkpoint_restore` on a background thread.
- Patches over 16 MB are truncated.

## Agent events (`src/agent_events.odin`)

What each CLI exposes today:
- Claude `-p stream-json`:
  - `TodoWrite`, `ExitPlanMode` and `AskUserQuestion` tool_use inputs on `assistant` lines.
    Subagent calls with `parent_tool_use_id` are skipped.
  - `result.permission_denials`. Print mode has no interactive canUseTool, so a denial after the
    fact is the only permission signal.
- Codex `exec --json`: `todo_list` items, on started, updated and completed. Exec never asks for
  approval and has no plan event. `turn/plan/updated` and `requestApproval` only exist in
  app-server mode.
- Gemini (agy): nothing structured.

Flow:
1. The daemon runs `agent_events_ingest_daemon` on every stream line. It does a substring
   prefilter, then a JSON parse.
2. It keeps per-thread state in `g_agent_events`: latest todos, latest plan markdown, latest
   questions, and the last 16 denials. Each thread has a `version` counter.
3. It forwards the line as `{"ev":"agent_event","thread_id","provider","raw"}`.
4. The GUI client runs the same parser into its own `g_agent_events` and bumps `dirty_version`.
5. Nothing is persisted. A restart loses this state.

Not built yet (TODO):
- Chat rendering: a todo block above the composer, cached on `version`, and a plan card in the
  message list.
- Answering questions and approving tools. This needs an interactive transport:
  - Claude: the stream-json input mode, or the SDK's canUseTool.
  - Codex: app-server `requestApproval`.
  
  In `-p` / `exec` mode a question or a plan ends the turn, and the answer has to go in the next
  prompt.
