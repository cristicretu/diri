package diri

import "core:sync"
import "core:testing"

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
		app.agents[i] = Agent_Thread{group = i, id_len = 2, term_slot = -1, browser_slot = -1, note_slot = -1}
		app.agents[i].id_buf[0], app.agents[i].id_buf[1] = 't', u8('0' + i)
		app.groups[i].path_len = copy(app.groups[i].path_buf[:], i == 0 ? "/w/shop" : "/w/docs")
	}
	app.active_agent = 0
	cwd, pr := prt_thread_location(app)
	g_ws_inspect_key_len = copy(g_ws_inspect_key[:], cwd)
	g_ws_inspect_key[g_ws_inspect_key_len] = 0
	g_ws_inspect_key_len += 1
	g_ws_inspect_key_len += copy(g_ws_inspect_key[g_ws_inspect_key_len:], pr)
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
