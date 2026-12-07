# Checkpoints, diff pane, approvals and plans

This note covers what exists today and what comes next. The model is T3 Code: `vcs/GitVcsDriver.ts`,
`checkpointing/*`, `ClaudeAdapterV2.ts` and `ProposedPlanCard.tsx`.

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
- Submodules and nested repos are not excluded. T3 excludes them.
- Sparse checkouts and skip-worktree entries are not handled.
- There is no restore UI.

## Diff (`src/diff_pane.odin`)

- Data:
  - `diff_parse_patch` turns `git diff --patch` into files, hunks and lines, with old and new line
    numbers, status (added, deleted, renamed), binary files and "\ No newline".
  - `diff_parse_numstat` parses `--numstat -z`, including the rename form.
- Ranges (`diff_resolve_range`):
  - Last turn: `pre/N` (or `turn/N-1`) to `turn/N`.
  - Uncommitted: HEAD to a snapshot tree. The snapshot uses the private-index path, so untracked
    files show up.
  - Branch: `merge-base(HEAD, origin/HEAD | origin/main | main)` to the same snapshot tree.
- UI: a modal sheet (`ID_DIFF_SHEET`), opened from the "Changes" row of the workspace popover.
  - Left side: a file list with status letter and +/- counts. Click a file to jump to it.
  - Right side: unified hunks in mono, with add and remove tints and two line-number gutters.
  - Header: scope tabs (Last turn, Uncommitted, Branch) and a close button.
- Git runs off the main thread (`diri_os_dispatch_async_bg`). A generation counter drops stale
  results.
- Each load builds a flat row table with prefix offsets. A frame does a binary search plus the
  visible rows. Headless probe: 658 rows, average 0.6 ms per full frame while scrolling, worst
  1.1 ms.

Next steps:
- Split pane instead of a modal.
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
