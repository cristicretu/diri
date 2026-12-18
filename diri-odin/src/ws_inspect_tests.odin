package diri

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

// Switching chats while the last one is still being scanned: the toolbar must not go on showing the
// last chat's branch and pull request as if they were this one's.
@(test)
test_ws_inspect_switch_during_scan_clears_last_thread :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	app := &g_app
	defer {
		app.agents[0], app.agents[1] = {}, {}
		app.groups[0], app.groups[1] = {}, {}
		app.agent_count, app.group_count, app.active_agent = 0, 0, -1
		app.ws_inspect = {}
		g_ws_cache = {}
		g_bg_ws_in_flight = false
		g_ws_inspect_key_len, g_ws_pf_agent_len = 0, 0
	}
	app.agent_count, app.group_count = 2, 2
	for i in 0 ..< 2 {
		app.agents[i] = Agent_Thread{group = i, id_len = 2}
		app.agents[i].id_buf[0], app.agents[i].id_buf[1] = 't', u8('0' + i)
		app.groups[i].path_len = copy(app.groups[i].path_buf[:], i == 0 ? "/w/shop" : "/w/docs")
	}
	app.active_agent = 0
	cwd, pr := prt_thread_location(app)
	g_ws_inspect_key_len = copy(g_ws_inspect_key[:], cwd)
	g_ws_inspect_key[g_ws_inspect_key_len] = 0
	g_ws_inspect_key_len += 1
	g_ws_inspect_key_len += copy(g_ws_inspect_key[g_ws_inspect_key_len:], pr)
	g_ws_inspect_key[g_ws_inspect_key_len] = 0 // no store thread: an empty id
	g_ws_inspect_key_len += 1
	app.ws_inspect.is_git_repo, app.ws_inspect.has_pr, app.ws_inspect.pr_number = true, true, 1390
	app.ws_inspect.branch_len = copy(app.ws_inspect.branch_buf[:], "fix/cart")
	g_ws_pf_agent_len = copy(g_ws_pf_agent[:], "t0")
	g_bg_ws_in_flight = true // shop's scan is still running

	app.active_agent = 1
	ws_prefetch_tick(false)
	testing.expect(t, !app.ws_inspect.has_pr, "shop's pull request is gone")
	testing.expect_value(t, app.ws_inspect.branch_len, 0)
	testing.expect(t, string(g_ws_pf_agent[:g_ws_pf_agent_len]) == "t0", "docs is still owed its scan")
}

// The main checkout is parked on a branch whose PR merged, with other sessions' uncommitted edits in
// it. A session there must not be shown that PR, that branch's commits, or those edits as its own.
@(test)
test_ws_shared_checkout_shows_only_this_session :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // scans run gh, which writes to HOME: not while another test swaps it
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	dir := cp_test_make_repo("ws-shared")
	if len(dir) == 0 do return
	defer os.remove_all(dir)
	put :: proc(dir, name, text: string) { _ = os.write_entire_file(fmt.tprintf("%s/%s", dir, name), transmute([]u8)text) }
	_, _ = cp_git(dir, {"checkout", "-q", "-b", "polish/old"})
	put(dir, "a.txt", "one\ntwo\nthree\nfour\n")
	_, ok := cp_git(dir, {"-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-am", "four"})
	testing.expect(t, ok, "branch commit")
	head, _ := cp_git(dir, {"rev-parse", "HEAD"})
	// This session's first turn ran in a worktree on a commit this branch does not have.
	away := fmt.tprintf("%s-away", dir)
	defer os.remove_all(away)
	_, _ = cp_git(dir, {"worktree", "add", "-q", "-b", "away", away, "main"})
	put(away, "keep.txt", "away\n")
	_, _ = cp_git(away, {"-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-am", "away"})
	_, ok = checkpoint_capture(away, checkpoint_pre_ref("t-me", 1))
	testing.expect(t, ok, "checkpoint in the worktree")
	// Somebody else's edits, there before this session's first turn.
	put(dir, "a.txt", "other\n")
	put(dir, "theirs.txt", "x\n")
	_, ok = checkpoint_capture(dir, checkpoint_pre_ref("t-me", 2))
	testing.expect(t, ok, "first checkpoint")

	scan :: proc(dir, head, pr_url, tid: string) -> (w: Workspace_Inspect_State) {
		workspace_inspect_cwd_bg(dir, &w)
		w.has_pr, w.pr_number, w.pr_state, w.pr_checks_failed = true, 187, .Merged, 2
		ws_set(w.pr_url_buf[:], &w.pr_url_len, "https://github.com/a/b/pull/187")
		ws_set(w.pr_head_oid_buf[:], &w.pr_head_oid_len, head)
		workspace_scope_shared(pr_url, tid, &w)
		return
	}
	w := scan(dir, head, "", "t-me")
	testing.expect(t, w.shared, "main checkout")
	testing.expect(t, !w.has_pr, "a merged PR of the parked branch is not this session's")
	testing.expect_value(t, w.pr_checks_failed, 0)
	testing.expect_value(t, w.additions + w.deletions, 0)
	testing.expect_value(t, w.untracked, 0)
	testing.expect(t, w.session_only && !w.can_create_pr, "nothing to open a PR for")

	// Its own edit and its own new file count; the rest still does not.
	put(dir, "keep.txt", "keep\nmine\n")
	put(dir, "mine.txt", "x\n")
	w = scan(dir, head, "", "t-me")
	testing.expect_value(t, w.changed_files, 1)
	testing.expect_value(t, w.additions, 1)
	testing.expect_value(t, w.deletions, 0)
	testing.expect_value(t, w.untracked, 1)

	// So does a file it deleted.
	_ = os.remove(fmt.tprintf("%s/keep.txt", dir))
	w = scan(dir, head, "", "t-me")
	testing.expect_value(t, w.changed_files, 1)
	testing.expect_value(t, w.additions, 0)
	testing.expect_value(t, w.deletions, 1)
	put(dir, "keep.txt", "keep\nmine\n")

	// No checkpoint to go by (a terminal): everything uncommitted, but not the merged commits.
	w = scan(dir, head, "", "")
	testing.expect(t, !w.session_only && !w.changes_vs_base, "the folder's uncommitted edits")
	testing.expect_value(t, w.changed_files, 2)

	// GitHub could not say the branch is merged: still only this session's file.
	workspace_inspect_cwd_bg(dir, &w)
	w.has_pr = false
	workspace_scope_shared("", "t-me", &w)
	testing.expect_value(t, w.changed_files, 1)
	testing.expect_value(t, w.additions, 1)

	// An open PR is about the branch as it stands: shown, with the branch's changes.
	workspace_inspect_cwd_bg(dir, &w)
	before := w.additions + w.deletions
	w.has_pr, w.pr_number, w.pr_state = true, 188, .Open
	workspace_scope_shared("", "t-me", &w)
	testing.expect(t, w.has_pr && w.changes_vs_base, "open PR stays")
	testing.expect_value(t, w.additions + w.deletions, before)

	// A linked worktree is one session's own.
	wt := fmt.tprintf("%s-wt", dir)
	defer os.remove_all(wt)
	_, _ = cp_git(dir, {"worktree", "add", "-q", "-b", "feat/x", wt})
	workspace_inspect_cwd_bg(wt, &w)
	testing.expect(t, !w.shared, "worktree")
}

// Read-only, opt-in: DIRI_WS_REAL=<folder> prints what a session with no PR of its own shows there.
// DIRI_WS_REAL_TID picks the session.
@(test)
test_ws_inspect_real_folder :: proc(t: ^testing.T) {
	dir, ok := os.lookup_env("DIRI_WS_REAL", context.temp_allocator)
	if !ok do return
	w: Workspace_Inspect_State
	workspace_inspect_cwd_bg(dir, &w)
	fmt.printfln("folder:  %s +%d -%d #%d", string(w.branch_buf[:w.branch_len]), w.additions, w.deletions, w.has_pr ? w.pr_number : 0)
	t0 := time.tick_now()
	workspace_inspect_session_bg(dir, "", os.get_env("DIRI_WS_REAL_TID", context.temp_allocator), &w)
	fmt.printfln("session: %s +%d -%d #%d session_only=%v untracked=%d (%v)", string(w.branch_buf[:w.branch_len]), w.additions, w.deletions, w.has_pr ? w.pr_number : 0, w.session_only, w.untracked, time.tick_since(t0))
}

@(test)
test_chat_send_cwd_stays_in_its_worktree :: proc(t: ^testing.T) {
	here := #directory
	testing.expect_value(t, chat_send_cwd(nil, "/w/shop"), "/w/shop")
	st := Store_Thread{cwd = here}
	testing.expect_value(t, chat_send_cwd(&st, "/w/shop"), here)
	st.cwd = "/no/such/worktree"
	testing.expect_value(t, chat_send_cwd(&st, "/w/shop"), "/w/shop")
	st.cwd = ""
	testing.expect_value(t, chat_send_cwd(&st, "/w/shop"), "/w/shop")
}
