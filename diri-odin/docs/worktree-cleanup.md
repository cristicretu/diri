# Worktree cleanup

Sessions started in "New worktree" mode get a linked git worktree under
`~/.diri-odin/worktrees/<repo>-<tag>` on a `diri/<repo>-<tag>` branch (`src/checkout.odin`,
`src/phone_spawn.odin`). Nothing removed them, so they piled up. The home daemon now removes
the ones that are done with, and says why it keeps the rest.

Code: `src/worktree_cleanup.odin` (rules, judging one worktree), `src/worktree_cleanup_daemon.odin`
(when to sweep, the worker thread, the daemon ops), `src/worktree_cleanup_ui.odin` (Settings),
`src/worktree_cleanup_tests.odin` (scratch repositories).

## Rules

Global, with a per-project override (by the project's folder). Stored in
`~/.diri-odin/worktree-cleanup.json`; missing keys keep their defaults.

| Rule | Default |
| --- | --- |
| Remove after its pull request merges | on |
| Remove when its session closes | off |
| Remove after no activity for N days (3, 7, 14, 30) | off |
| Remove if it never changed (HEAD never moved, nothing changed, its session closed, ended or idle a day) | off |
| Keep it while it has: uncommitted changes / any local files (ignored ones too) / changes to tracked files | uncommitted changes |

By default only a merged pull request removes a worktree. With "when its session closes" on,
the branch is kept and the safety checks below hold; reopening that session later (⌘⇧T,
history) finds its folder gone, and a turn then fails with "This session's folder no longer
exists".

### The merge check

A merged pull request counts only if it holds exactly this worktree's work: gh lists merged PRs
whose head branch is this branch, and one of them must have `headRefOid == HEAD`, or have its head
in HEAD with HEAD in `origin/<base>` (a squash or rebase merge after more commits were pushed and
merged). A PR with the same branch name and another head keeps the worktree ("it has commits
after pull request #N merged"). Without gh, or signed out, the rule does nothing.

## What always keeps a worktree

In the order they are checked:

- not a linked worktree Diri made: a link, a main checkout, a folder whose `.git` git doesn't
  point back to, a missing repository; only folders directly under Diri's worktrees folder are looked at
- locked (`git worktree lock`)
- a project folder inside it
- made less than an hour ago (its session may not exist yet)
- a session in it is working, waiting for an answer or approval, has queued messages, or will
  continue after a usage limit
- two or more sessions use it
- a terminal or any other program has its working directory inside it (libproc on macOS,
  `/proc` on Linux; on Windows this can't be checked, so nothing is removed)
- local changes, per the "keep it while it has" rule
- commits that are on no remote and no other branch, unless the exact merged PR above holds them

## Removal

`git worktree remove <path>` from the repository, never `--force` except when the rule is
"changes to tracked files" and git refuses only because of untracked files; then
`git worktree prune`. Branches are never deleted. Each removal is a line in
`~/.diri-odin/worktree-cleanup.log` and the daemon log says how many went.

## When

Only the home daemon sweeps (a test or second daemon doesn't know the person's sessions):
5 minutes after it starts, then hourly, and 10 seconds after a rule changes or the app sees a
tracked pull request turn merged (`pr_tracking.odin` sends `wtc_sweep`). The loop pays one clock
read per turn. The sweep runs on its own thread with a snapshot of sessions, terminals and
projects; git, gh and disk reads never run on the daemon's loop. A quitting daemon lets a
removal in progress finish (up to 10 s) and starts no new one.

## Where it shows

Settings › General › Worktree cleanup (a row that opens its own view): the rules (a project picker switches to that project's
override; "Use the rules for all projects" drops it), then each worktree with the reason it is
kept ("uncommitted changes (4 files)", "inactive for 3 of 7 days", "a terminal or program is
open in it"), then the latest removals with their reason.

## Not done

- Settings copy and the reasons are English only.
- No "Remove now" or per-worktree "Keep" button.
- Sessions closed before this shipped are known only as "not open"; their last activity comes
  from git (reflog, index, HEAD) and the folder.
- Submodules: git refuses to remove a worktree with initialized submodules without `--force`;
  such worktrees stay with git's reason.
