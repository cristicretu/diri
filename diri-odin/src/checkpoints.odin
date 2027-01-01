package diri

// Per-turn work-tree checkpoints.
//
// At the start of turn N the daemon snapshots the work tree into
//   refs/diri/checkpoints/<thread>/pre/<N>
// and, when the previous turn has no checkpoint yet, also points turn/<N-1> at it (so turn/0 is the
// baseline before the first turn). At the end of turn N it snapshots into
//   refs/diri/checkpoints/<thread>/turn/<N>
//
// A snapshot copies the real index into a private GIT_INDEX_FILE, runs `git add -A` against the
// copy, then write-tree + commit-tree + update-ref. The real index, HEAD and branches are never
// touched. Captures run on one background worker thread so the daemon loop never blocks on git.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

CHECKPOINT_REF_PREFIX :: "refs/diri/checkpoints"

// Ref-safe thread id: keeps [A-Za-z0-9._-], maps everything else to '_', never starts with '.'.
checkpoint_ref_component :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := make([]u8, max(1, len(s)), allocator)
	if len(s) == 0 {
		b[0] = '_'
		return string(b)
	}
	for c, i in transmute([]u8)s {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.'
		b[i] = ok ? c : '_'
	}
	if b[0] == '.' do b[0] = '_'
	// "a..b" and a trailing ".lock" are invalid ref components.
	for i in 1 ..< len(b) {
		if b[i] == '.' && b[i - 1] == '.' do b[i] = '_'
	}
	out := string(b)
	if strings.has_suffix(out, ".lock") do b[len(b) - 5] = '_'
	return out
}

checkpoint_turn_ref :: proc(thread_id: string, turn: int, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/%s/turn/%d", CHECKPOINT_REF_PREFIX, checkpoint_ref_component(thread_id), turn, allocator = allocator)
}

checkpoint_pre_ref :: proc(thread_id: string, turn: int, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/%s/pre/%d", CHECKPOINT_REF_PREFIX, checkpoint_ref_component(thread_id), turn, allocator = allocator)
}

// Turn number of the run being launched: the count of user prompts in the thread.
checkpoint_thread_turn_count :: proc(th: ^Store_Thread) -> int {
	return checkpoint_turn_number(th.messages[:])
}

checkpoint_turn_number :: proc(msgs: []Store_Message) -> int {
	n := 0
	for &m in msgs {
		if m.from_user do n += 1
	}
	return n
}

// ── git plumbing ─────────────────────────────────────────────────────────────

checkpoint_git_bin :: proc() -> string {
	g := workspace_find_bin("git")
	return len(g) > 0 ? g : "git"
}

// Runs git with fixed argv (no shell). Output is in the temp allocator, right-trimmed of newlines.
cp_git :: proc(cwd: string, args: []string, env: []string = nil) -> (string, bool) {
	cmd := make([dynamic]string, 0, len(args) + 7, context.temp_allocator)
	append(&cmd, checkpoint_git_bin(), "-c", "core.quotePath=false", "-c", "commit.gpgsign=false", "-c", "core.fsmonitor=false")
	append(&cmd, ..args)
	st, stdout, _, err := proc_exec(os.Process_Desc{working_dir = cwd, command = cmd[:], env = env}, context.temp_allocator)
	if err != nil || !st.exited || st.exit_code != 0 do return "", false
	return strings.trim_right(string(stdout), "\r\n"), true
}

// The inherited environment with every GIT_* override replaced by `extra` ("K=V" pairs).
@(private = "file")
cp_env_with :: proc(extra: []string) -> []string {
	base, _ := os.environ(context.temp_allocator)
	out := make([dynamic]string, 0, len(base) + len(extra), context.temp_allocator)
	for kv in base {
		if strings.has_prefix(kv, "GIT_INDEX_FILE=") || strings.has_prefix(kv, "GIT_DIR=") || strings.has_prefix(kv, "GIT_WORK_TREE=") ||
		   strings.has_prefix(kv, "GIT_AUTHOR_") || strings.has_prefix(kv, "GIT_COMMITTER_") {
			continue
		}
		append(&out, kv)
	}
	append(&out, ..extra)
	return out[:]
}

g_cp_index_seq: int

// Snapshots the full work tree (tracked + untracked, honouring .gitignore) as a tree object.
// Uses a private copy of the index; the real index is only read.
checkpoint_snapshot_tree :: proc(cwd: string) -> (tree: string, ok: bool) {
	if len(cwd) == 0 || !os.exists(cwd) do return "", false
	git_dir, gok := cp_git(cwd, {"rev-parse", "--absolute-git-dir"})
	if !gok || len(git_dir) == 0 do return "", false

	real_index, iok := cp_git(cwd, {"rev-parse", "--path-format=absolute", "--git-path", "index"})
	if !iok || len(real_index) == 0 do real_index = fmt.tprintf("%s/index", git_dir)

	seq := sync.atomic_add(&g_cp_index_seq, 1)
	tmp_index := fmt.tprintf("%s/diri-checkpoint-index-%d-%d", git_dir, os.get_pid(), seq)
	defer os.remove(tmp_index)
	// Seed with the real index so `add -A` reuses its stat cache instead of rehashing everything.
	if os.exists(real_index) {
		if os.copy_file(tmp_index, real_index) != nil do return "", false
	}

	env := cp_env_with({fmt.tprintf("GIT_INDEX_FILE=%s", tmp_index)})
	if _, aok := cp_git(cwd, {"add", "-A", "--ignore-errors", "--", ":/"}, env); !aok do return "", false
	t, tok := cp_git(cwd, {"write-tree"}, env)
	if !tok || len(t) == 0 do return "", false
	return t, true
}

cp_resolve_commit :: proc(cwd, rev: string) -> (string, bool) {
	out, ok := cp_git(cwd, {"rev-parse", "--verify", "--quiet", strings.concatenate({rev, "^{commit}"}, context.temp_allocator)})
	if !ok || len(out) == 0 do return "", false
	return out, true
}

// Which of a repository's checkouts `cwd` is in: a linked worktree's name, "/" for the main one.
// Worktrees share their refs, so a checkpoint has to say whose files it holds.
checkpoint_worktree :: proc(cwd: string) -> string {
	dir, ok := cp_git(cwd, {"rev-parse", "--absolute-git-dir"})
	if !ok do return ""
	at := strings.last_index(dir, "/worktrees/")
	if at < 0 do return "/"
	name := dir[at + len("/worktrees/"):]
	return strings.contains(name, "/") ? "/" : name // a main checkout inside a folder called worktrees
}

@(private = "file")
CHECKPOINT_WORKTREE :: "Worktree: "

// "" = taken before checkpoints said so.
@(private = "file")
checkpoint_taken_in :: proc(cwd, commit: string) -> string {
	out, ok := cp_git(cwd, {"show", "-s", "--format=%B", commit})
	if !ok do return ""
	for line in strings.split_lines_iterator(&out) {
		if strings.has_prefix(line, CHECKPOINT_WORKTREE) do return strings.trim_space(line[len(CHECKPOINT_WORKTREE):])
	}
	return ""
}

// Captures the work tree into a commit pointed at by `ref`. If `if_missing_ref` is set and does not
// exist yet, it is created at the same commit (the previous turn's baseline).
checkpoint_capture :: proc(cwd, ref: string, if_missing_ref: string = "") -> (commit: string, ok: bool) {
	tree, tok := checkpoint_snapshot_tree(cwd)
	if !tok do return "", false

	args := make([dynamic]string, 0, 8, context.temp_allocator)
	append(&args, "commit-tree", tree)
	if head, hok := cp_resolve_commit(cwd, "HEAD"); hok {
		append(&args, "-p", head)
	}
	append(&args, "-m", fmt.tprintf("diri checkpoint %s", ref))
	if wt := checkpoint_worktree(cwd); len(wt) > 0 do append(&args, "-m", fmt.tprintf("%s%s", CHECKPOINT_WORKTREE, wt))
	env := cp_env_with({
		"GIT_AUTHOR_NAME=Diri", "GIT_AUTHOR_EMAIL=diri@users.noreply.local",
		"GIT_COMMITTER_NAME=Diri", "GIT_COMMITTER_EMAIL=diri@users.noreply.local",
	})
	c, cok := cp_git(cwd, args[:], env)
	if !cok || len(c) == 0 do return "", false
	if _, uok := cp_git(cwd, {"update-ref", "-m", "diri checkpoint", ref, c}); !uok do return "", false
	if len(if_missing_ref) > 0 {
		// Empty old value: only create, never move an existing checkpoint.
		_, _ = cp_git(cwd, {"update-ref", "-m", "diri checkpoint", if_missing_ref, c, ""})
	}
	return c, true
}

// Restores the work tree's FILES to a checkpoint: content of every captured path, removal of paths
// the checkpoint did not have. The index, HEAD and branches are left alone; ignored files too.
checkpoint_restore_ref :: proc(cwd, ref: string) -> bool {
	commit, cok := cp_resolve_commit(cwd, ref)
	if !cok do return false
	top, tok := cp_git(cwd, {"rev-parse", "--show-toplevel"})
	if !tok || len(top) == 0 do return false

	in_cp := make(map[string]bool, 256, context.temp_allocator)
	cp_files, lok := cp_git(top, {"ls-tree", "-r", "-z", "--name-only", "--full-tree", commit})
	if !lok do return false
	rest := cp_files
	for p in strings.split_iterator(&rest, "\x00") {
		if len(p) > 0 do in_cp[p] = true
	}

	// Files present now (tracked or untracked-not-ignored) that the checkpoint lacks are removed.
	now_files, nok := cp_git(top, {"ls-files", "-z", "--full-name", "--cached", "--others", "--exclude-standard"})
	if !nok do return false
	rest = now_files
	for p in strings.split_iterator(&rest, "\x00") {
		if len(p) == 0 || in_cp[p] do continue
		full := fmt.tprintf("%s/%s", top, p)
		if os.exists(full) && !os.is_dir(full) do _ = os.remove(full)
	}

	if len(in_cp) == 0 do return true
	_, rok := cp_git(top, {"restore", "--source", commit, "--worktree", "--", ":/"})
	return rok
}

// The files as they were after `turn`, never another checkout's: a chat can move between two of the
// same repository (chat_project.odin). Its first turn after that starts from pre/<turn+1>, as
// turn/<turn> is the folder it left. `moved`: a checkpoint that doesn't say where it's from won't do.
checkpoint_restore :: proc(cwd, thread_id: string, turn: int, moved := false) -> bool {
	here := checkpoint_worktree(cwd)
	if len(here) == 0 do return false
	if c, ok := cp_resolve_commit(cwd, checkpoint_turn_ref(thread_id, turn)); ok {
		from := checkpoint_taken_in(cwd, c)
		if from == here || len(from) == 0 && !moved do return checkpoint_restore_ref(cwd, c)
	}
	if c, ok := cp_resolve_commit(cwd, checkpoint_pre_ref(thread_id, turn + 1)); ok {
		if checkpoint_taken_in(cwd, c) == here do return checkpoint_restore_ref(cwd, c)
	}
	return false
}

// Highest completed turn with a checkpoint for this thread, or -1.
checkpoint_latest_turn :: proc(cwd, thread_id: string) -> int {
	prefix := fmt.tprintf("%s/%s/turn/", CHECKPOINT_REF_PREFIX, checkpoint_ref_component(thread_id))
	out, ok := cp_git(cwd, {"for-each-ref", "--format=%(refname)", prefix})
	if !ok do return -1
	best := -1
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, prefix) do continue
		if n, nok := strconv.parse_int(line[len(prefix):]); nok && n > best do best = n
	}
	return best
}

// ── Background worker (daemon side) ──────────────────────────────────────────

Checkpoint_Job :: struct {
	cwd:            string,
	ref:            string,
	if_missing_ref: string,
}

Checkpoint_Turn :: struct {
	cwd:  string,
	turn: int,
}

@(private = "file") g_cp_mu:      sync.Mutex
@(private = "file") g_cp_sema:    sync.Sema
@(private = "file") g_cp_queue:   [dynamic]Checkpoint_Job
@(private = "file") g_cp_busy:    int
@(private = "file") g_cp_thread:  ^thread.Thread
@(private = "file") g_cp_turns:   map[string]Checkpoint_Turn // daemon loop only

@(private = "file")
cp_heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

@(private = "file")
cp_worker :: proc() {
	context.allocator = cp_heap()
	for {
		sync.sema_wait(&g_cp_sema)
		sync.mutex_lock(&g_cp_mu)
		if len(g_cp_queue) == 0 {
			sync.mutex_unlock(&g_cp_mu)
			continue
		}
		job := g_cp_queue[0]
		ordered_remove(&g_cp_queue, 0)
		sync.atomic_add(&g_cp_busy, 1)
		sync.mutex_unlock(&g_cp_mu)

		if _, ok := checkpoint_capture(job.cwd, job.ref, job.if_missing_ref); !ok {
			// Not a git repo, or git failed: checkpoints are best effort and never block a turn.
		}
		delete(job.cwd, cp_heap())
		delete(job.ref, cp_heap())
		delete(job.if_missing_ref, cp_heap())
		free_all(context.temp_allocator)
		sync.atomic_sub(&g_cp_busy, 1)
	}
}

checkpoint_enqueue :: proc(cwd, ref: string, if_missing_ref: string = "") {
	if len(cwd) == 0 || len(ref) == 0 do return
	sync.mutex_lock(&g_cp_mu)
	if g_cp_queue == nil do g_cp_queue = make([dynamic]Checkpoint_Job, 0, 8, cp_heap())
	append(&g_cp_queue, Checkpoint_Job{
		cwd            = strings.clone(cwd, cp_heap()),
		ref            = strings.clone(ref, cp_heap()),
		if_missing_ref = strings.clone(if_missing_ref, cp_heap()),
	})
	if g_cp_thread == nil {
		context.allocator = cp_heap()
		g_cp_thread = thread.create_and_start(cp_worker, init_context = runtime.default_context())
	}
	sync.mutex_unlock(&g_cp_mu)
	sync.sema_post(&g_cp_sema)
}

// Blocks until the worker has drained the queue (tests only).
checkpoint_flush :: proc(timeout_ms := 20000) {
	waited := 0
	for waited < timeout_ms {
		sync.mutex_lock(&g_cp_mu)
		idle := len(g_cp_queue) == 0 && sync.atomic_load(&g_cp_busy) == 0
		sync.mutex_unlock(&g_cp_mu)
		if idle do return
		diri_sleep_ms(10)
		waited += 10
	}
}

// Hook: an agent turn is about to run in `cwd`.
checkpoint_turn_begin :: proc(thread_id, cwd: string, turn: int) {
	if len(thread_id) == 0 || len(cwd) == 0 || turn <= 0 do return
	if g_cp_turns == nil do g_cp_turns = make(map[string]Checkpoint_Turn, 16, cp_heap())
	if old, ok := g_cp_turns[thread_id]; ok {
		// A steer superseded the running turn without a finish: close that turn first.
		if old.turn < turn do checkpoint_enqueue(old.cwd, checkpoint_turn_ref(thread_id, old.turn))
		delete(old.cwd, cp_heap())
		g_cp_turns[thread_id] = Checkpoint_Turn{cwd = strings.clone(cwd, cp_heap()), turn = turn}
	} else {
		g_cp_turns[strings.clone(thread_id, cp_heap())] = Checkpoint_Turn{cwd = strings.clone(cwd, cp_heap()), turn = turn}
	}
	checkpoint_enqueue(cwd, checkpoint_pre_ref(thread_id, turn), checkpoint_turn_ref(thread_id, turn - 1))
}

// Hook: the agent process for this thread finished (any outcome, including Stop).
checkpoint_turn_end :: proc(thread_id: string) {
	if g_cp_turns == nil do return
	cur, ok := g_cp_turns[thread_id]
	if !ok do return
	checkpoint_enqueue(cur.cwd, checkpoint_turn_ref(thread_id, cur.turn))
	key, _ := delete_key(&g_cp_turns, thread_id)
	delete(cur.cwd, cp_heap())
	delete(key, cp_heap())
}

// The session's earliest start-of-turn checkpoint taken in this checkout, "" when there is none. A
// session that ran in another worktree first has checkpoints of that one's files too: those sit on
// commits this checkout's HEAD does not contain.
checkpoint_first_here :: proc(cwd, thread_id: string) -> string {
	if len(thread_id) == 0 do return ""
	prefix := fmt.tprintf("%s/%s/pre", CHECKPOINT_REF_PREFIX, checkpoint_ref_component(thread_id))
	out, ok := cp_git(cwd, {"for-each-ref", "--sort=version:refname", "--format=%(refname) %(parent)", prefix})
	if !ok do return ""
	last := "" // turns share a commit: ask once
	for line in strings.split_lines_iterator(&out) {
		sp := strings.index_byte(line, ' ')
		if sp <= 0 || sp + 1 >= len(line) || line[sp + 1:] == last do continue
		last = line[sp + 1:]
		if _, here := cp_git(cwd, {"merge-base", "--is-ancestor", last, "HEAD"}); here do return line[:sp]
	}
	return ""
}

// ── Tests ────────────────────────────────────────────────────────────────────

// Creates a throwaway repo with one commit. Returns its path ("" when git is unavailable).
cp_test_make_repo :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/diri-cp-test-%s-%d-%d", os.get_env("TMPDIR", context.temp_allocator), name, os.get_pid(), diri_now_unix())
	dir, _ = strings.replace_all(dir, "//", "/", context.temp_allocator)
	_ = os.make_directory_all(dir)
	if _, ok := cp_git(dir, {"init", "-q", "-b", "main"}); !ok do return ""
	_, _ = cp_git(dir, {"config", "core.autocrlf", "false"}) // Git for Windows turns it on
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", dir), transmute([]u8)string("one\ntwo\nthree\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/keep.txt", dir), transmute([]u8)string("keep\n"))
	_, _ = cp_git(dir, {"add", "-A"})
	_, cok := cp_git(dir, {"-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "init"})
	if !cok do return ""
	return dir
}

cp_test_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return "<missing>"
	return string(data)
}

@(test)
test_checkpoint_round_trip :: proc(t: ^testing.T) {
	repo := cp_test_make_repo("rt")
	if len(repo) == 0 {
		testing.expect(t, false, "git repo setup failed")
		return
	}
	defer os.remove_all(repo)
	head_before, _ := cp_resolve_commit(repo, "HEAD")

	// Stage something in the REAL index: a capture must leave it exactly as it was.
	_ = os.write_entire_file(fmt.tprintf("%s/staged.txt", repo), transmute([]u8)string("staged\n"))
	_, _ = cp_git(repo, {"add", "staged.txt"})
	cached_before, _ := cp_git(repo, {"diff", "--cached", "--name-status"})

	tid := "t-123/odd id"
	_, ok0 := checkpoint_capture(repo, checkpoint_pre_ref(tid, 1), checkpoint_turn_ref(tid, 0))
	testing.expect(t, ok0, "baseline capture")

	// The "agent" edits a tracked file, deletes one, and adds an untracked file.
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", repo), transmute([]u8)string("one\nTWO\nthree\nfour\n"))
	_ = os.remove(fmt.tprintf("%s/keep.txt", repo))
	_ = os.make_directory_all(fmt.tprintf("%s/sub", repo))
	_ = os.write_entire_file(fmt.tprintf("%s/sub/new.txt", repo), transmute([]u8)string("new\n"))
	_, ok1 := checkpoint_capture(repo, checkpoint_turn_ref(tid, 1))
	testing.expect(t, ok1, "turn 1 capture")

	head_after, _ := cp_resolve_commit(repo, "HEAD")
	cached_after, _ := cp_git(repo, {"diff", "--cached", "--name-status"})
	testing.expect_value(t, head_after, head_before)
	testing.expect_value(t, cached_after, cached_before)
	testing.expect_value(t, checkpoint_latest_turn(repo, tid), 1)

	// The per-turn diff sees exactly the agent's three changes.
	names, _ := cp_git(repo, {"diff", "--name-status", checkpoint_pre_ref(tid, 1), checkpoint_turn_ref(tid, 1)})
	testing.expect(t, strings.contains(names, "M\ta.txt"), "turn diff has modified a.txt")
	testing.expect(t, strings.contains(names, "D\tkeep.txt"), "turn diff has deleted keep.txt")
	testing.expect(t, strings.contains(names, "A\tsub/new.txt"), "turn diff has added sub/new.txt")

	// Restore turn 0: files return to the baseline, the untracked agent file is gone.
	testing.expect(t, checkpoint_restore(repo, tid, 0), "restore turn 0")
	testing.expect_value(t, cp_test_read(fmt.tprintf("%s/a.txt", repo)), "one\ntwo\nthree\n")
	testing.expect_value(t, cp_test_read(fmt.tprintf("%s/keep.txt", repo)), "keep\n")
	testing.expect(t, !os.exists(fmt.tprintf("%s/sub/new.txt", repo)), "agent file removed")
	testing.expect_value(t, cp_test_read(fmt.tprintf("%s/staged.txt", repo)), "staged\n")

	// Restore turn 1 again: the agent's state comes back.
	testing.expect(t, checkpoint_restore(repo, tid, 1), "restore turn 1")
	testing.expect_value(t, cp_test_read(fmt.tprintf("%s/a.txt", repo)), "one\nTWO\nthree\nfour\n")
	testing.expect(t, !os.exists(fmt.tprintf("%s/keep.txt", repo)), "deleted file stays deleted")
	testing.expect_value(t, cp_test_read(fmt.tprintf("%s/sub/new.txt", repo)), "new\n")

	cached_final, _ := cp_git(repo, {"diff", "--cached", "--name-status"})
	testing.expect_value(t, cached_final, cached_before)
	testing.expect(t, !checkpoint_restore(repo, tid, 7), "missing turn fails closed")
}

@(test)
test_checkpoint_worker_hooks :: proc(t: ^testing.T) {
	repo := cp_test_make_repo("hooks")
	if len(repo) == 0 {
		testing.expect(t, false, "git repo setup failed")
		return
	}
	defer os.remove_all(repo)
	tid := "t-worker"
	checkpoint_turn_begin(tid, repo, 1)
	checkpoint_flush()
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", repo), transmute([]u8)string("changed\n"))
	checkpoint_turn_end(tid)
	checkpoint_flush()
	_, has0 := cp_resolve_commit(repo, checkpoint_turn_ref(tid, 0))
	_, has_pre := cp_resolve_commit(repo, checkpoint_pre_ref(tid, 1))
	_, has1 := cp_resolve_commit(repo, checkpoint_turn_ref(tid, 1))
	testing.expect(t, has0 && has_pre && has1, "begin/end hooks wrote turn/0, pre/1, turn/1")
	testing.expect_value(t, checkpoint_ref_component("a/b..c.lock"), "a_b._c_lock")
}
