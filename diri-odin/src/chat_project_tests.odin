package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Two populated projects and one empty one. The state writer escapes every path, including
// backslashes and quotes. All the directories and conversations belong to this test.
project_test_init :: proc(d: ^Daemon, home: string) {
	store_state_init(&d.state)
	d.listen_fd = -1
	d.state.prefs.onboarding_completed = true
	d.state.prefs.dark_mode = true
	d.state.prefs.sidebar_width = 260
	d.state.prefs.alerts_on, d.state.prefs.sounds_on = false, false
	for name in ([]string{"Storefront", "Checkout", "Receipts"}) {
		dir := fmt.aprintf("%s/Projects/%s", home, name)
		_ = os.make_directory_all(dir)
		append(&d.state.groups, Store_Group{name = strings.clone(name), path = dir})
	}
	for name, i in ([]string{"Retry failed payments", "Search suggestions", "Filter out sold items", "Shipping options"}) {
		g := i == 3 ? 1 : 0
		append(&d.state.threads, Store_Thread{
			id = fmt.aprintf("s-%c", 'a' + rune(i)), title = strings.clone(name), named = true,
			group_idx = g, cwd = strings.clone(d.state.groups[g].path), model_id = strings.clone("claude-opus-5-5"),
			updated_at = diri_now_unix() - i64(i) * 1200, last_provider = .Claude,
		})
	}
	th := &d.state.threads[0]
	th.claude_sid = strings.clone("storefront-session")
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("Can a retry charge the same order twice?")})
	append(&th.messages, Store_Message{model_id = strings.clone(th.model_id), text = strings.clone("It can if we send a new payment ID. Reuse the original ID on every retry so the payment service can recognize the order.")})
}

project_test_move :: proc(d: ^Daemon, g: int, want := "") {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "{{\"op\":\"set_thread_group\",\"thread_id\":\"s-a\",\"group_idx\":%d", g)
	if len(want) > 0 {
		strings.write_string(&sb, ",\"group_path\":")
		json_write_str(&sb, want)
	}
	strings.write_byte(&sb, '}')
	daemon_handle_client_line(d, -1, strings.to_string(sb))
}

@(test)
test_chat_project_folder_history_and_replay :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := os.make_directory_temp("", "chat-project-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer os.remove_all(home)
	d: Daemon
	project_test_init(&d, home)
	defer store_state_destroy(&d.state)
	d.state_path = fmt.tprintf("%s/state.json", home)
	jdir := fmt.tprintf("%s/journal", home)
	_ = journal_daemon_boot(&d, jdir)
	defer journal_daemon_close(&d)
	th := &d.state.threads[0]
	th.gemini_sid, th.grok_sid = strings.clone("gemini-old"), strings.clone("grok-old")
	th.acp_agent, th.acp_sid = strings.clone("acp:pi"), strings.clone("pi-old")
	th.fork_from_sid = strings.clone("fork-old")
	th.codex_sid = strings.clone("exec-0001")
	append(&th.messages[1].steps, strings.clone("Checked requests"))
	append(&th.messages[0].attachments, strings.clone("example.png"))
	journal_daemon_turn_begin(&d, th, 0, 1)
	job: Daemon_Job
	journal_daemon_turn_end(&d, th, &job)
	daemon_save_state(&d)
	old, next := d.state.groups[0].path, d.state.groups[1].path
	file := fmt.tprintf("%s/payment.txt", old)
	testing.expect(t, os.write_entire_file(file, "unchanged") == nil)
	project_test_move(&d, 1, path_clean(next)) // as the client read it, even when the daemon has a Windows temp path
	testing.expect_value(t, th.group_idx, 1)
	testing.expect_value(t, th.title, "Retry failed payments")
	testing.expect(t, th.named && len(th.messages) == 2 && th.messages[1].steps[0] == "Checked requests" && th.messages[0].attachments[0] == "example.png")
	testing.expect_value(t, chat_send_cwd(th, old), next)
	testing.expect_value(t, daemon_thread_cwd(&d, th, old), next)
	testing.expect(t, os.exists(file) && !os.exists(fmt.tprintf("%s/payment.txt", next)))
	for p in Agent_Provider {
		sid, fork := thread_resume_sid(th, p)
		testing.expect(t, !fork)
		plan := handoff_build(th, p, "Continue", context.temp_allocator)
		if p == .Codex {
			testing.expect(t, sid == "exec-0001" && plan.is_handoff, "Codex still needs the turns answered by Claude")
			th.last_provider = .Codex
			testing.expect(t, !handoff_build(th, p, "Continue", context.temp_allocator).is_handoff)
			fallback := acp_launch_prepare(th, model_spec_by_id("codex"), "Continue", nil)
			testing.expect(t, strings.contains(fallback, th.messages[1].text))
			th.last_provider = .Claude
		} else {
			testing.expectf(t, len(sid) == 0 && plan.is_handoff, "%v needs a fresh session", p)
			testing.expect(t, strings.contains(plan.prompt, th.messages[0].text) && strings.contains(plan.prompt, th.messages[1].text))
		}
	}
	journal_daemon_close(&d)
	for snapshot in ([2]bool{true, false}) {
		n: Daemon
		defer store_state_destroy(&n.state)
		n.state_path = d.state_path
		if snapshot {
			testing.expect(t, store_state_load(n.state_path, &n.state))
		} else {
			store_state_init(&n.state)
			for &g in d.state.groups do append(&n.state.groups, Store_Group{name = strings.clone(g.name), path = strings.clone(g.path)})
		}
		_ = journal_daemon_boot(&n, jdir)
		defer journal_daemon_close(&n)
		if !testing.expect(t, len(n.state.threads) > 0) do return
		r := &n.state.threads[0]
		testing.expect(t, r.cwd_fixed && r.group_idx == 1 && r.cwd == next && len(r.messages) == 2)
		testing.expect_value(t, r.codex_sid, "exec-0001")
		testing.expect(t, len(r.claude_sid) + len(r.gemini_sid) + len(r.grok_sid) + len(r.acp_sid) == 0)
	}
}

@(test)
test_chat_project_guards_and_idle_process :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := os.make_directory_temp("", "move-idle-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer os.remove_all(home)
	d: Daemon
	project_test_init(&d, home)
	defer store_state_destroy(&d.state)
	defer delete(d.jobs)
	th := &d.state.threads[0]
	project_test_move(&d, -1)
	project_test_move(&d, 5)
	project_test_move(&d, 1, "wrong \"folder\"")
	project_test_move(&d, 1, d.state.groups[2].path) // a real folder, but the wrong project at this index
	daemon_handle_client_line(&d, -1, `{"op":"reorder_thread","thread_id":"s-a","target_thread_id":"s-d"}`)
	testing.expect(t, th.id == "s-a" && th.group_idx == 0)
	for flag in ([]^bool{&th.running, &th.background, &th.elsewhere, &th.gemini_retrying, &th.archived}) {
		flag^ = true
		project_test_move(&d, 1)
		testing.expect_value(t, th.group_idx, 0)
		flag^ = false
	}
	th.host = "forge"
	project_test_move(&d, 1)
	th.host = ""
	th.kind = .Other
	project_test_move(&d, 1)
	th.kind = .Chat
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("s-a"), provider = .Claude, msg_idx = 1, pid = -1, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1})
	project_test_move(&d, 1) // even if the cached running flag was stale
	if !testing.expect(t, len(d.jobs) == 1 && th.group_idx == 0) do return
	d.jobs[0].live.idle, d.jobs[0].live.warm, d.jobs[0].live.bg = true, true, 1
	project_test_move(&d, 1)
	if !testing.expect(t, len(d.jobs) == 1 && th.group_idx == 0 && th.claude_sid == "storefront-session") do return
	d.jobs[0].live.bg = 0
	delete(th.messages[1].text)
	th.messages[1].text = "" // a tools-only reply, not a steered turn
	project_test_move(&d, 1)
	testing.expect(t, th.group_idx == 1 && len(d.jobs) == 0 && th.messages[1].text == "")
}

@(test)
test_chat_project_worktree_boundaries :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := os.make_directory_temp("", "move-tree-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer os.remove_all(home)
	d: Daemon
	project_test_init(&d, home)
	defer store_state_destroy(&d.state)
	th := &d.state.threads[0]
	// A linked checkout, its subfolder, the main repository and an unrelated repository.
	admin := fmt.tprintf("%s/.git/worktrees/retry", d.state.groups[1].path)
	wt := fmt.tprintf("%s/retry", home)
	_ = os.make_directory_all(admin)
	when ODIN_OS == .Windows do admin = win_path_long(admin) // Git's spelling can differ from TEMP's
	_ = os.make_directory_all(fmt.tprintf("%s/src", wt))
	_ = os.make_directory_all(fmt.tprintf("%s/.git", d.state.groups[2].path))
	_ = os.write_entire_file(fmt.tprintf("%s/commondir", admin), "../..\n")
	_ = os.write_entire_file(fmt.tprintf("%s/.git", wt), fmt.tprintf("gitdir: %s\n", admin))
	delete(th.cwd)
	th.cwd = fmt.aprintf("%s/src", wt)
	repo, ok := chat_project_bound_repo(&d.state, th)
	testing.expect(t, ok && len(repo) > 0)
	testing.expect(t, !chat_project_target(&d.state, th, 2, repo) && chat_project_target(&d.state, th, 1, repo))
	project_test_move(&d, 2)
	testing.expect(t, th.group_idx == 0 && th.claude_sid == "storefront-session")
	project_test_move(&d, 1)
	testing.expect(t, th.group_idx == 1 && th.cwd == d.state.groups[1].path && th.worktree_repo == repo)
	project_test_move(&d, 2)
	testing.expect(t, th.group_idx == 1, "a second move cannot escape the repository")
	folder := fmt.tprintf("%s/src", path_clean(wt))
	testing.expect(t, chat_project_takes_folder(folder, repo) && !chat_project_takes_folder(d.state.groups[2].path, repo) && !chat_project_takes_folder(home, repo))
	groups := len(d.state.groups)
	daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"set_thread_group","thread_id":"s-a","cwd":"%s"}}`, path_clean(d.state.groups[2].path)))
	testing.expect(t, th.cwd == d.state.groups[1].path && len(d.state.groups) == groups)
	state := fmt.tprintf("%s/state.json", home)
	testing.expect(t, store_state_save_atomic(state, &d.state))
	reopened: Store_State
	defer store_state_destroy(&reopened)
	if !testing.expect(t, store_state_load(state, &reopened) && len(reopened.threads) > 0) do return
	testing.expect_value(t, reopened.threads[0].worktree_repo, repo)
}

// Apply only the move operation from a real GUI socket. The real daemon sends the state and
// notice back down the same connection. No account, agent process or developer state is used.
@(private = "file")
project_test_deliver :: proc(t: ^testing.T, d: ^Daemon, peer: i32, want: int) {
	n := 0
	rest := ac_drain(peer)
	for line in strings.split_lines_iterator(&rest) {
		testing.expect(t, !strings.contains(line, `"op":"reorder_thread"`))
		if !strings.contains(line, `"op":"set_thread_group"`) do continue
		daemon_handle_client_line(d, peer, line)
		n += 1
	}
	testing.expect_value(t, n, 1)
	sc_settle(32)
	testing.expect_value(t, d.state.threads[0].group_idx, want)
	testing.expect_value(t, sc_open(), "a")
	testing.expect_value(t, g_app.agents[g_app.active_agent].group, want)
	testing.expect_value(t, active_session_cwd(&g_app), d.state.groups[want].path)
	testing.expect_value(t, field_str(&g_app.composer_field), "Add a test for a lost response.")
	testing.expect(t, strings.contains(g_move_notice.text, d.state.groups[want].name))
}

@(private = "file")
project_test_click :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(16)
}

// DIRI_CHAT_PROJECT_PNG=<dir> saves the headless Metal frames.
@(test)
test_chat_project_sidebar_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved, data := test_home_save(), g_test_data_dir
	defer test_home_restore(saved)
	home := os.make_directory_temp("", "project-ui-*", context.allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer {os.remove_all(home); delete(home)}
	g_test_data_dir = fmt.aprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(g_test_data_dir)
	defer {delete(g_test_data_dir); g_test_data_dir = data}
	os.set_env("HOME", home)
	g_sc.png = os.get_env("DIRI_CHAT_PROJECT_PNG", context.allocator)
	defer {delete(g_sc.png); g_sc.png = ""}
	diri_os_wake_owner_only(true)
	defer diri_os_wake_owner_only(false)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !testing.expect(t, diri_os_headless_init(2, 1)) do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	d: Daemon
	project_test_init(&d, home)
	defer store_state_destroy(&d.state)
	s := strings.builder_make(context.temp_allocator)
	store_state_write_json(&s, &d.state)
	if !sc_load(t, home, strings.to_string(s), "s-a") do return
	defer {
		delete(g_move_notice.text)
		g_move_notice = {}
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.sb_drag, g_app.ctx_menu = {}, {}
		g_app.beh.overlay_count = 0
	}
	peer := ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0) do return
	defer ac_disconnect(&g_app.client, peer)
	append(&d.clients, Daemon_Client_Conn{fd = peer})
	defer delete(d.clients)
	testing.expect(t, !chat_project_offered(&g_app, g_app.active_agent), "older daemon only changes a row")
	daemon_broadcast_state(&d)
	sc_settle(3)
	sc_text("Add a test for a lost response.")

	// Right-click an open chat, then pick the project with no rows.
	x, y := sc_at("s-a")
	sc_frame(Event{kind = .Right_Mouse_Down, x = x, y = y})
	sc_settle(16)
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	n := build_ctx_menu_items(&g_app, &items)
	at := -1
	for item, i in items[:n] do if item.action == .Move_To_Project do at = i
	if !testing.expect(t, at >= 0 && behavior_is_open(&g_app.beh, ID_CONTEXT_MENU)) do return
	my := y + 20 + 30 * f32(at)
	sc_frame(Event{kind = .Mouse_Move, x = x + 70, y = my})
	sc_shot("01-menu")
	project_test_click(x + 70, my)
	m := &g_app.sbg.menu
	if !testing.expect(t, m.kind == .Chat_Project && behavior_is_open(&g_app.beh, ID_SBG_MENU)) do return
	testing.expect(t, m.count == 3 && m.grps[0] == 1 && m.grps[1] == 2)
	sc_shot("02-projects")
	r := m.rect
	project_test_click(r.x + 52, r.y + 5 + SBG_MENU_ROW * 1.5)
	project_test_deliver(t, &d, peer, 2)

	// Drag it back onto a populated folder. Leaving the header clears the preview.
	sc_settle(310)
	sg := sc_geom()
	dst := sg.group_hdr_r[1]
	tx, ty := dst.x + 80, dst.y + dst.h * 0.5
	x, y = sc_at("s-a")
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Move, x = tx, y = ty})
	testing.expect_value(t, g_app.sb_drag.src_group, 1)
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	testing.expect_value(t, g_app.sb_drag.src_group, 2)
	sc_frame(Event{kind = .Mouse_Move, x = tx, y = ty})
	sc_settle(20)
	testing.expect_value(t, g_app.sb_drag.src_group, 1)
	testing.expect_value(t, g_app.agents[g_app.active_agent].group, 2)
	sc_shot("03-drag")
	sc_frame(Event{kind = .Mouse_Up, x = tx, y = ty})
	project_test_deliver(t, &d, peer, 1)
	sc_shot("04-moved")
	sc_click("s-b")
	sc_click("s-a")
	testing.expect_value(t, field_str(&g_app.composer_field), "Add a test for a lost response.")

	// A terminal row must never be treated as a chat, even if its key matches one.
	idx := g_app.active_agent
	g_app.agents[idx].data = Terminal_Data{}
	testing.expect(t, !chat_project_offered(&g_app, idx) && !chat_project_can_move(&g_app, idx, 2))
	g_app.agents[idx].data = Chat_Data{}

	// An empty project is a target too. If a turn starts before release the move is refused.
	sg = sc_geom()
	dst = sg.sbg.quiet_r[2]
	tx, ty = dst.x + 80, dst.y + dst.h * 0.5
	x, y = sc_at("s-a")
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Move, x = tx, y = ty})
	testing.expect_value(t, g_app.sb_drag.src_group, 2)
	g_app.client.state.threads[0].running = true
	sc_frame(Event{kind = .Mouse_Up, x = tx, y = ty})
	sc_settle(40)
	testing.expect(t, !strings.contains(ac_drain(peer), "set_thread_group"))

	// A busy, remote or repository-bound chat can't be sent to a different repository.
	for i in 0 ..< 3 {
		th := &g_app.client.state.threads[0]
		th.running = i == 0
		if i == 1 do th.host = strings.clone("forge")
		if i == 2 {
			delete(th.host)
			th.host = ""
			th.worktree_repo = strings.clone("another-repo/.git")
		}
		g_app.ctx_menu = {target_kind = .Agent, target_idx = g_app.active_agent}
		count := build_ctx_menu_items(&g_app, &items)
		label := ""
		for item in items[:count] do if item.action == .Move_To_Project do label = item.label
		testing.expect_value(t, label, i == 2 ? CHAT_FOLDER_LABEL[.EN] : "") // another folder of its repository is still fine
		g_app.ctx_menu = {}
		sg = sc_geom()
		dst = sg.sbg.quiet_r[2]
		testing.expect(t, dst.w > 0)
		x, y = sc_at("s-a")
		tx, ty = dst.x + 80, dst.y + dst.h * 0.5
		sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		sc_frame(Event{kind = .Mouse_Move, x = tx, y = ty})
		testing.expect(t, sb_drag_lifted(&g_app.sb_drag) && g_app.sb_drag.src_group == 1)
		sc_frame(Event{kind = .Mouse_Up, x = tx, y = ty})
		sc_settle(40)
		testing.expect(t, !strings.contains(ac_drain(peer), "set_thread_group"))
	}

	// Dragging a closed chat reopens it, also when it lands on another project's name.
	th := &g_app.client.state.threads[0]
	delete(th.worktree_repo)
	th.worktree_repo = ""
	sg = sc_geom()
	dst = sg.sbg.quiet_r[2]
	ai := g_app.active_agent
	g_app.sb_drag = {phase = Sidebar_Drag_Lifted{}, kind = .Agent, src_idx = ai, orig_idx = ai, src_group = 1, orig_group = 1}
	g, _ := chat_project_hit(&g_app, &sg, dst.x + 80, dst.y + dst.h * 0.5)
	testing.expect_value(t, g, 2)
	g_app.agents[ai].archived = true
	g, _ = chat_project_hit(&g_app, &sg, dst.x + 80, dst.y + dst.h * 0.5)
	testing.expect_value(t, g, -1)
	g_app.agents[ai].archived = false
	g_app.sb_drag = {}

	// Any folder, from the last row of the same menu.
	picked := strings.clone(path_clean(fmt.tprintf("%s/src", d.state.groups[2].path))) // as the daemon keeps it on Windows
	defer delete(picked)
	_ = os.make_directory_all(picked)
	choose :: proc(t: ^testing.T, d: ^Daemon, peer: i32, dir, shot: string) -> (sent: int) {
		g_test_picked_folder = dir
		defer g_test_picked_folder = ""
		sbg_open_chat_projects(&g_app, g_app.active_agent)
		sc_settle(16)
		m := &g_app.sbg.menu
		if !testing.expect(t, m.kind == .Chat_Project) do return
		r := sbg_menu_item_rect(m, m.count - 1)
		sc_frame(Event{kind = .Mouse_Move, x = r.x + 40, y = r.y + 12})
		if len(shot) > 0 do sc_shot(shot)
		project_test_click(r.x + 40, r.y + 12)
		rest := ac_drain(peer)
		for line in strings.split_lines_iterator(&rest) do if strings.contains(line, `"op":"set_thread_group"`) {
			daemon_handle_client_line(d, peer, line)
			sent += 1
		}
		sc_settle(32)
		return
	}
	testing.expect_value(t, choose(t, &d, peer, "", "05-choose-folder"), 0) // backed out
	testing.expect_value(t, choose(t, &d, peer, picked, ""), 1)
	sc_shot("06-in-folder")
	testing.expect(t, d.state.threads[0].group_idx == 2 && d.state.threads[0].cwd == picked && len(d.state.groups) == 3)
	testing.expect_value(t, active_session_cwd(&g_app), picked)
	testing.expect(t, strings.contains(g_move_notice.text, "Receipts/src"))
	// Its own project takes it back to the main folder.
	testing.expect(t, chat_project_can_move(&g_app, g_app.active_agent, 2))
	// A worktree's chat with no project to go to picks a folder at once, and says why it can't be that one.
	g_app.client.state.threads[0].worktree_repo = strings.clone("another-repo/.git")
	g_test_picked_folder = d.state.groups[0].path
	sbg_open_chat_projects(&g_app, g_app.active_agent)
	g_test_picked_folder = ""
	testing.expect(t, g_app.sbg.menu.kind == .None && !strings.contains(ac_drain(peer), "set_thread_group"))
	sc_settle(16)
	testing.expect_value(t, g_move_notice.text, CHAT_FOLDER_REPO[.EN])
	sc_shot("07-other-repository")
}

@(test)
test_chat_project_any_folder :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := os.make_directory_temp("", "move-folder-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer os.remove_all(home)
	home = path_clean(home)
	d: Daemon
	project_test_init(&d, home)
	defer store_state_destroy(&d.state)
	d.state_path = fmt.tprintf("%s/state.json", home)
	jdir := fmt.tprintf("%s/journal", home)
	_ = journal_daemon_boot(&d, jdir)
	defer journal_daemon_close(&d)
	to :: proc(d: ^Daemon, dir: string) {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"set_thread_group","thread_id":"s-a","cwd":`)
		json_write_str(&sb, dir)
		strings.write_byte(&sb, '}')
		daemon_handle_client_line(d, -1, strings.to_string(sb))
	}
	th := &d.state.threads[0]
	job: Daemon_Job
	journal_daemon_turn_begin(&d, th, 0, 1)
	journal_daemon_turn_end(&d, th, &job)
	a, b := path_clean(d.state.groups[0].path), path_clean(d.state.groups[1].path)
	x, y, z := fmt.tprintf("%s/x", a), fmt.tprintf("%s/y", a), fmt.tprintf("%s/deep/z", b)
	for dir in ([]string{x, y, z}) do _ = os.make_directory_all(dir)

	// From one folder of a project to another, then to one in another project.
	th.claude_resume_at, th.claude_drop_turn = strings.clone("kept-block"), strings.clone("taken-back") // after Undo Send
	to(&d, x)
	testing.expect(t, th.group_idx == 0 && th.cwd == x && th.cwd_fixed && len(th.claude_sid) == 0)
	testing.expect(t, len(th.claude_resume_at) == 0 && len(th.claude_drop_turn) == 0, "no resume point without its session")
	to(&d, y)
	testing.expect(t, th.group_idx == 0 && daemon_thread_cwd(&d, th, a) == y)
	to(&d, fmt.tprintf("%s/", z))
	testing.expect(t, th.group_idx == 1 && th.cwd == z && len(d.state.groups) == 3)
	delete(th.claude_sid)
	th.claude_sid = strings.clone("kept")
	to(&d, z)
	testing.expect_value(t, th.claude_sid, "kept") // already there
	project_test_move(&d, 1)
	testing.expect(t, th.group_idx == 1 && path_clean(th.cwd) == b, "back to its project's main folder")
	to(&d, fmt.tprintf("%s/gone", a))
	th.running = true
	to(&d, x)
	th.running = false
	testing.expect(t, th.group_idx == 1 && path_clean(th.cwd) == b)

	// A project inside another one is the closer match. A folder in none becomes a project.
	append(&d.state.groups, Store_Group{name = strings.clone("Deep"), path = fmt.aprintf("%s/deep", b)})
	to(&d, z)
	testing.expect_value(t, th.group_idx, 3)
	loose := fmt.tprintf("%s/loose", home)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", loose)) // a repository of its own, whatever the temp folder is in
	to(&d, loose)
	testing.expect(t, th.group_idx == 4 && len(d.state.groups) == 5 && d.state.groups[4].name == "loose" && th.cwd == loose)

	// Without state.json, the journal still has both the folder and its project.
	to(&d, y)
	journal_daemon_close(&d)
	n: Daemon
	defer store_state_destroy(&n.state)
	store_state_init(&n.state)
	for &g in d.state.groups do append(&n.state.groups, Store_Group{name = strings.clone(g.name), path = strings.clone(g.path)})
	_ = journal_daemon_boot(&n, jdir)
	defer journal_daemon_close(&n)
	if !testing.expect(t, len(n.state.threads) > 0) do return
	testing.expect(t, n.state.threads[0].group_idx == 0 && n.state.threads[0].cwd == y && n.state.threads[0].cwd_fixed)
}

// Two checkouts of one repository share their checkpoints. Revert must never put the files of the
// one a chat left into the one it works in now.
@(test)
test_chat_project_revert_keeps_to_its_checkout :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := os.make_directory_temp("", "move-revert-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer os.remove_all(home)
	repo := cp_test_make_repo("move-revert")
	if !testing.expect(t, len(repo) > 0) do return
	defer os.remove_all(repo)
	wt := fmt.tprintf("%s/retry", home)
	_, added := cp_git(repo, {"worktree", "add", "-q", "-b", "retry", wt})
	if !testing.expect(t, added) do return
	testing.expect(t, checkpoint_worktree(repo) == "/" && checkpoint_worktree(wt) == "retry")
	d: Daemon
	project_test_init(&d, home)
	defer store_state_destroy(&d.state)
	defer {
		for &u in d.closed_undo do store_thread_destroy(&u.thread)
		delete(d.closed_undo)
	}
	delete(d.state.groups[1].path)
	d.state.groups[1].path = strings.clone(repo)
	th := &d.state.threads[0]
	delete(th.cwd)
	th.cwd = strings.clone(wt)
	say :: proc(th: ^Store_Thread) {
		append(&th.messages, Store_Message{from_user = true, text = strings.clone("Go on")})
		append(&th.messages, Store_Message{model_id = strings.clone(th.model_id), text = strings.clone("Done")})
	}
	turn :: proc(th: ^Store_Thread, n: int, text: string) {
		checkpoint_turn_begin(th.id, th.cwd, n)
		checkpoint_flush()
		_ = os.write_entire_file(fmt.tprintf("%s/a.txt", th.cwd), text)
		checkpoint_turn_end(th.id)
		checkpoint_flush()
	}
	a, mine := fmt.tprintf("%s/a.txt", repo), fmt.tprintf("%s/mine.txt", repo)
	revert :: proc(d: ^Daemon, keep: int) {
		daemon_handle_client_line(d, -1, fmt.tprintf(`{{"op":"branch_thread","thread_id":"s-a","mode":"rewind","keep":%d,"restore_files":true}}`, keep))
	}

	turn(th, 1, "retry 1\n")
	say(th)
	turn(th, 2, "retry 2\n")
	_ = os.write_entire_file(mine, "unfinished\n")
	_ = os.write_entire_file(a, "my edit\n")
	project_test_move(&d, 1)
	if !testing.expect(t, th.group_idx == 1 && th.cwd == repo) do return

	// The first message after the move: back to this checkout as it was before it.
	say(th)
	turn(th, 3, "main 3\n")
	testing.expect_value(t, cp_test_read(a), "main 3\n")
	revert(&d, 4)
	testing.expect_value(t, len(th.last_error), 0)
	testing.expect_value(t, cp_test_read(a), "my edit\n")
	testing.expect_value(t, cp_test_read(mine), "unfinished\n")

	// One from before the move: its files are in the other checkout. Nothing here changes.
	revert(&d, 2)
	testing.expect_value(t, th.last_error, CHAT_ERROR_NOT_RESTORED)
	testing.expect_value(t, chat_error_retry_index(th), -1)
	testing.expect_value(t, cp_test_read(a), "my edit\n")
	testing.expect_value(t, cp_test_read(mine), "unfinished\n")
	testing.expect_value(t, cp_test_read(fmt.tprintf("%s/a.txt", wt)), "retry 2\n")

	// A checkpoint from before they said where they're from is refused only once a chat has moved.
	c, _ := cp_resolve_commit(repo, "HEAD")
	_, _ = cp_git(repo, {"update-ref", checkpoint_turn_ref("s-old", 1), c})
	testing.expect(t, !checkpoint_restore(repo, "s-old", 1, true) && cp_test_read(a) == "my edit\n")
	testing.expect(t, checkpoint_restore(repo, "s-old", 1) && cp_test_read(a) == "one\ntwo\nthree\n")
}

@(test)
test_chat_project_tagged_agent_follows :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := os.make_directory_temp("", "move-tagged-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer os.remove_all(home)
	d: Daemon
	project_test_init(&d, home)
	defer store_state_destroy(&d.state)
	child := &d.state.threads[1]
	child.parent_id = strings.clone("s-a")
	child.claude_sid = strings.clone("child-session")
	from, to := d.state.groups[0].path, d.state.groups[1].path
	chat_project_follow_parent(&d, child, from)
	testing.expect(t, child.group_idx == 0 && child.claude_sid == "child-session", "its chat has not moved")
	project_test_move(&d, 1)
	chat_project_follow_parent(&d, child, from)
	testing.expect(t, child.group_idx == 0 && child.cwd == from, "a message for its own folder")
	chat_project_follow_parent(&d, child, to)
	testing.expect(t, child.group_idx == 1 && child.cwd == to && len(child.claude_sid) == 0)
	project_test_move(&d, 2)
	chat_project_follow_parent(&d, child, d.state.groups[2].path)
	testing.expect(t, child.group_idx == 2 && child.cwd == d.state.groups[2].path, "and again")
	child.cwd_fixed = true // the person moved it
	project_test_move(&d, 0)
	chat_project_follow_parent(&d, child, from)
	testing.expect_value(t, child.group_idx, 2)
}
