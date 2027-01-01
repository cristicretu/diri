package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
undo_test_turn :: proc(d: ^Daemon, first := false) -> ^Store_Thread {
	store_state_init(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-undo"), title = strings.clone("Retry"), running = true, group_idx = -1})
	th := &d.state.threads[0]
	if !first {
		append(&th.messages, Store_Message{from_user = true, text = strings.clone("retry")})
		append(&th.messages, Store_Message{text = strings.clone("First reply")})
	}
	d.journal.pending_jid = strings.clone("m-latest")
	i := daemon_append_turn(d, th, model_spec_by_id("claude-opus-5-5"), "retry", "", nil, {}, true)
	undo_send_started(th, "m-latest", first, time.tick_now())
	store_message_append_text(&th.messages[i], "The second reply so far")
	append(&d.jobs, Daemon_Job{thread_id = strings.clone(th.id), msg_idx = i, provider = .Claude, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1})
	return th
}

@(private = "file")
undo_test_done :: proc(d: ^Daemon) {
	for &job in d.jobs do daemon_job_destroy(&job)
	delete(d.jobs)
	store_state_destroy(&d.state)
}

@(test)
test_undo_send_stops_and_cuts_only_the_last_turn :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	th := undo_test_turn(&d)
	defer undo_test_done(&d)
	msg_step_append(&th.messages[3], "Read retry.go", {kind = .Read})
	testing.expect(t, !daemon_undo_send(&d, "t-undo", "m-old"), "identical words, different send")
	testing.expect(t, daemon_undo_send(&d, "t-undo", "m-latest"))
	testing.expect(t, !th.running && len(d.jobs) == 0 && len(d.closed_undo) == 0)
	if testing.expect_value(t, len(th.messages), 2) do testing.expect_value(t, th.messages[1].text, "First reply")
	testing.expect(t, !daemon_undo_send(&d, "t-undo", "m-latest"), "an old key repeat cannot cut another turn")
}

@(test)
test_undo_send_deadline_edits_and_commands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for kind in ([]Step_Kind{.Unknown, .Edit, .Command}) {
		d: Daemon
		th := undo_test_turn(&d)
		defer undo_test_done(&d)
		reply := &th.messages[3]
		if kind == .Unknown {
			reply.undo_since._nsec -= i64(UNDO_SEND_WINDOW)
		} else {
			msg_step_append(reply, "Update tests", {kind = kind, status = .Running})
			testing.expect(t, !undo_send_safe(reply))
		}
		testing.expect(t, !daemon_undo_send(&d, "t-undo", "m-latest"))
		testing.expect(t, th.running && len(d.jobs) == 1 && len(th.messages) == 4)
	}
}

@(test)
test_undo_send_first_message_does_not_reappear_on_replay :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := os.make_directory_temp("", "undo-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(dir) > 0) do return
	defer os.remove_all(dir)
	d: Daemon
	journal_daemon_boot(&d, dir)
	_ = undo_test_turn(&d, true)
	defer undo_test_done(&d)
	testing.expect(t, daemon_undo_send(&d, "t-undo", "m-latest"))
	testing.expect_value(t, len(d.state.threads), 0)
	journal_daemon_close(&d)
	journal_daemon_boot(&d, dir)
	defer journal_daemon_close(&d)
	testing.expect_value(t, len(d.state.threads), 0)
}

@(test)
test_undo_send_queue_keeps_the_running_turn :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	th := undo_test_turn(&d)
	defer undo_test_done(&d)
	for jid in ([]string{"m-wait", "m-last"}) {
		d.journal.pending_jid = strings.clone(jid)
		_ = daemon_enqueue_message(&d, 0, model_spec_by_id(th.model_id), jid, "", nil)
	}
	testing.expect(t, !daemon_undo_send(&d, "t-undo", "m-wait"))
	testing.expect(t, daemon_undo_send(&d, "t-undo", "m-last"))
	testing.expect(t, th.running && len(d.jobs) == 1 && len(th.messages) == 4)
	if testing.expect_value(t, len(th.queued), 1) do testing.expect_value(t, th.queued[0].jid, "m-wait")
}

@(test)
test_undo_send_claude_resume_boundary_survives_restart :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	th := undo_test_turn(&d)
	defer undo_test_done(&d)
	th.last_provider = .Claude
	th.claude_sid = strings.clone("sess-claude")
	// The message's UUID is the resume point, not the API message id or the journal id.
	ev, ok := parse_provider_stream_line(.Claude, `{"type":"assistant","uuid":"kept-uuid","message":{"id":"msg-1","content":[{"type":"text","text":"First reply"}]}}`, context.temp_allocator)
	testing.expect(t, ok)
	th.messages[1].claude_uuid = strings.clone(ev.claude_uuid)
	if !testing.expect(t, daemon_undo_send(&d, "t-undo", "m-latest")) do return
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &d.state)
	s: Store_State
	defer store_state_destroy(&s)
	if !testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &s)) do return
	th = &s.threads[0]
	sid, fork := thread_resume_sid(th, .Claude)
	testing.expect_value(t, sid, "sess-claude")
	testing.expect(t, !fork && len(fork_native_sid(th, 2)) == 0, "a fork must not inherit the discarded tail")
	testing.expect_value(t, th.claude_resume_at, "kept-uuid")
	testing.expect_value(t, build_effective_prompt(th, .Claude, "corrected", context.temp_allocator), "corrected")
	testing.expect_value(t, th.claude_drop_turn, "m-latest")
	args := build_provider_argv(model_spec_by_id(th.model_id), sid, "corrected", cl = {resume_at = th.claude_resume_at, drop_turn = th.claude_drop_turn})
	found := false
	for a, i in args do if a != nil && string(a) == "--resume-session-at" do found = string(args[i+1]) == "kept-uuid"
	testing.expect(t, found)
	fork_parent_gone(th, "unknown option --resume-session-at")
	testing.expect(t, len(th.claude_sid) == 0 && len(th.claude_resume_at) == 0)
	p := build_effective_prompt(th, .Claude, "corrected", context.temp_allocator)
	testing.expect(t, strings.contains(p, "First reply") && !strings.contains(p, "second reply"))
}

@(test)
test_undo_send_older_claude_chat_uses_the_prompts_parent :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := os.make_directory_temp("", "undo-cli-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(dir) > 0) do return
	defer os.remove_all(dir)
	g_bg_compact_claude_dir = dir
	defer g_bg_compact_claude_dir = ""
	d: Daemon
	th := undo_test_turn(&d)
	defer undo_test_done(&d)
	th.last_provider, th.claude_sid = .Claude, strings.clone("sess-claude")
	testing.expect(t, claude_undo_anchor(th, 2) == "", "no safe boundary")
	proj := fmt.tprintf("%s/projects/project", dir)
	_ = os.make_directory_all(proj)
	path := fmt.tprintf("%s/sess-claude.jsonl", proj)
	data := `{"type":"user","uuid":"m-latest","parentUuid":"prior-block","sessionId":"sess-claude"}
{"type":"assistant","uuid":"different","parentUuid":"m-latest"}`
	testing.expect(t, os.write_entire_file(path, data) == nil)
	testing.expect(t, daemon_undo_send(&d, "t-undo", "m-latest"))
	testing.expect_value(t, th.claude_sid, "sess-claude")
	testing.expect_value(t, th.claude_resume_at, "prior-block")
}

@(test)
test_undo_send_before_claude_launch_keeps_untouched_session :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	th := undo_test_turn(&d)
	defer undo_test_done(&d)
	th.last_provider, th.claude_sid = .Claude, strings.clone("sess-untouched")
	daemon_job_destroy(&d.jobs[0])
	clear(&d.jobs)
	append(&d.refresh_gate.pending, Claude_Pending_Launch{kind = .Turn, thread_id = strings.clone(th.id), msg_idx = 3})
	defer delete(d.refresh_gate.pending)
	testing.expect(t, daemon_undo_send(&d, "t-undo", "m-latest"))
	testing.expect(t, !th.running && len(th.messages) == 2 && len(d.refresh_gate.pending) == 0)
	testing.expect_value(t, th.claude_sid, "sess-untouched")
	testing.expect_value(t, th.claude_resume_at, "")
}

@(test)
test_undo_send_codex_keeps_native_revert :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	th := undo_test_turn(&d)
	defer undo_test_done(&d)
	th.last_provider, th.codex_sid = .Codex, strings.clone("codex-thread")
	th.messages[1].codex_turn_id = strings.clone("turn-one")
	delete(th.messages[3].model_id)
	th.messages[3].model_id = strings.clone("codex")
	testing.expect(t, daemon_undo_send(&d, "t-undo", "m-latest"))
	testing.expect_value(t, th.codex_sid, "codex-thread")
	testing.expect_value(t, th.codex_revert_to_turn_id, "turn-one")
	testing.expect_value(t, th.codex_revert_turns, 1)
}

@(test)
test_undo_send_pending_and_new_drafts_have_separate_lifetimes :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	c := &app.client
	daemon_client_init(c, "", "", "")
	defer daemon_client_destroy(c)
	peer := ac_connect(c)
	defer ac_disconnect(c, peer)
	if !testing.expect(t, peer >= 0) do return
	c.has_state = true
	append(&c.state.threads, Store_Thread{id = strings.clone("t")})
	append(&c.state.threads[0].queued, Queued_Message{jid = strings.clone("m-queue"), prompt = strings.clone("waiting")})
	app_set_active_thread_id(app, "t")
	testing.expect(t, c.last_send == nil && c.undo_pending == nil)
	if !testing.expect(t, undo_send_key(app) && c.undo_pending != nil) do return
	draft := Prompt_Stash_Entry{text = strings.clone("newer", runtime.heap_allocator())}
	undo_send_arm(c, "t", "m-next", &draft, false)
	testing.expect_value(t, c.undo_pending.draft.text, "waiting")
	daemon_client_disconnect(c)
	undo_send_tick(app)
	if !testing.expect(t, c.undo_pending == nil && c.last_send != nil) do return
	testing.expect_value(t, c.last_send.draft.text, "newer")
	c.last_send.at._nsec -= i64(UNDO_SEND_WINDOW)
	undo_send_tick(app)
	testing.expect(t, c.last_send == nil)
}

// Run the real keyboard, composer, sidebar and client socket. The daemon accepts the optimistic
// message pair here without starting an external agent. DIRI_UNDO_PNG also captures the frames.
@(test)
test_undo_send_composer_and_sidebar_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := os.make_directory_temp("", "undo-frames-*", context.allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer delete(home)
	defer os.remove_all(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer diri_os_wake_owner_only(false)
	if !testing.expect(t, diri_os_headless_init(2, 1)) do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	g_sc.png = os.get_env("DIRI_UNDO_PNG", context.allocator)
	defer {delete(g_sc.png); g_sc.png = ""}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"default_model":"claude-opus-5-5"},"groups":[{"name":"Website","path":`)
	json_write_str(&b, home)
	strings.write_string(&b, `}],"threads":[{"id":"s-old","group_idx":0,"title":"Fix the login race","model_id":"claude-opus-5-5","messages":[{"from_user":true,"text":"Why does the second request fail?"},{"text":"Both requests refresh the same token. The first one replaces it before the second one reaches the server."}]}]}`)
	if !sc_load(t, home, strings.to_string(b), "s-old") do return
	app := &g_app
	c := &app.client
	peer := ac_connect(c)
	defer {
		ac_disconnect(c, peer)
		composer_empty(app)
		daemon_client_destroy(c)
		for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(app.ui_view.entries)
		app.ui_view = {}
	}
	if !testing.expect(t, peer >= 0) do return
	for first in ([]bool{false, true}) {
		if first do start_new_chat_home(app, 0)
		sc_settle()
		f := &app.composer_field
		if !first do testing.expect(t, composer_quote_add("Both requests refresh the same token.", "Claude", true, app = app))
		_ = field_append_text(f, first ? "Check the sign-in icon in " : "  Compare the two requests in ", true)
		testing.expect(t, composer_add_attachment(app, #directory + "../assets/icon.png"))
		_ = field_append_text(f, " and ", true)
		testing.expect(t, composer_add_attachment(app, #directory + "main.odin"))
		_ = field_append_text(f, "  ", true)
		sc_settle()
		before := strings.clone(composer_inline_export(app, field_str(f)))
		defer delete(before)
		_ = ac_drain(peer)
		sc_key(.Enter)
		if !testing.expect(t, strings.contains(ac_drain(peer), `"op":"send"`), "sent immediately") do return
		snapshot := c.last_send
		if !testing.expect(t, snapshot != nil && c.undo_pending == nil) do return
		tid := strings.clone(app_active_thread_id(app))
		defer delete(tid)
		testing.expect_value(t, f.len, 0)
		testing.expect_value(t, app.beh.focused_id, ID_COMPOSER_INPUT)
		testing.expect_value(t, app.agent_count, first ? 2 : 1)
		live := app_active_store_thread(app)
		if !testing.expect(t, live != nil && live.running) do return
		store_message_append_text(&live.messages[len(live.messages)-1], first ? "I’ll check how the icon appears on the sign-in screen." : "I’ll compare the two requests.")
		sc_settle(12)
		sc_shot(first ? "03-first-sent" : "01-sent")

		if !first {
			sc_text("x")
			sc_key(.Z, MOD_CMD)
			testing.expect_value(t, f.len, 0)
			testing.expect(t, !strings.contains(ac_drain(peer), "undo_send"), "typing comes first")
			app.beh.focused_id = 0 // same key outside the box, with the chat still active
		}
		sc_key(.Z, MOD_CMD)
		req := ac_drain(peer)
		if !testing.expect(t, strings.contains(req, `"op":"undo_send"`), "undo requested") do return
		if !testing.expect(t, c.last_send == nil && c.undo_pending == snapshot) do return
		testing.expect(t, f.len == 0, "wait for acceptance")
		d: Daemon
		defer store_state_destroy(&d.state)
		sb := strings.builder_make(context.temp_allocator)
		store_state_write_json(&sb, &c.state)
		if !testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &d.state)) do return
		ti := store_find_thread(&d.state, tid)
		if !testing.expect(t, ti >= 0) do return
		th := &d.state.threads[ti]
		reply := &th.messages[len(th.messages)-1]
		undo_send_started(th, c.undo_pending.jid, first, time.tick_now())
		if len(reply.jid) == 0 do reply.jid = fmt.aprintf("%s.a", c.undo_pending.jid)
		for line in strings.split_lines_iterator(&req) do if strings.contains(line, `"op":"undo_send"`) do daemon_handle_client_line(&d, peer, line)
		testing.expect(t, daemon_send_line(peer, daemon_build_state_event(&d)))
		sc_settle()
		testing.expect(t, c.last_send == nil && c.undo_pending == nil)
		testing.expect_value(t, app.agent_count, 1)
		if first {
			testing.expect_value(t, find_agent_idx_by_id(app, tid), -1)
			testing.expect(t, hd_on_home(app) && hd_current(app) >= 0)
		}
		testing.expect_value(t, app_active_thread_id(app), first ? "" : "s-old")
		testing.expect_value(t, len(c.state.threads[0].messages), 2)
		testing.expect_value(t, composer_inline_export(app, field_str(f)), before)
		testing.expect_value(t, len(app.composer_attachments), 2)
		testing.expect_value(t, field_cursor(f), f.len)
		testing.expect_value(t, app.beh.focused_id, ID_COMPOSER_INPUT)
		sc_shot(first ? "04-new-chat" : "02-restored")
		if first do home_draft_remove(app, hd_current(app))
		composer_empty(app)
	}

	// Empty ⌘Z falls through to the normal reopen command once time or a tool closes the window.
	select_agent(app, find_agent_idx_by_id(app, "s-old"))
	sc_settle()
	sc_text("Run the tests")
	sc_key(.Enter)
	_ = ac_drain(peer)
	live := app_active_store_thread(app)
	if !testing.expect(t, live != nil && len(live.messages) == 4) do return
	for expiry in ([]bool{false, true}) {
		if expiry {
			c.last_send.at._nsec -= i64(UNDO_SEND_WINDOW)
		} else {
			msg_step_append(&live.messages[3], "Run tests", {kind = .Command})
		}
		sc_key(.Z, MOD_CMD)
		req := ac_drain(peer)
		testing.expect(t, strings.contains(req, `"op":"restore_closed"`) && !strings.contains(req, "undo_send"))
	}

	// Long after the turn started, only the newest waiting message comes back.
	d: Daemon
	defer store_state_destroy(&d.state)
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &c.state)
	if !testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &d.state)) do return
	for text in ([]string{"Check the server response", "Show the failing assertion"}) {
		_ = daemon_enqueue_message(&d, 0, model_spec_by_id("claude-opus-5-5"), text, "", nil)
	}
	testing.expect(t, daemon_send_line(peer, daemon_build_state_event(&d)))
	sc_settle()
	sc_shot("05-queued")
	sc_key(.Z, MOD_CMD)
	req := ac_drain(peer)
	for line in strings.split_lines_iterator(&req) do if strings.contains(line, `"op":"undo_send"`) do daemon_handle_client_line(&d, peer, line)
	testing.expect(t, daemon_send_line(peer, daemon_build_state_event(&d)))
	sc_settle()
	live = app_active_store_thread(app)
	testing.expect(t, live != nil && live.running && len(live.queued) == 1)
	testing.expect_value(t, field_str(&app.composer_field), "Show the failing assertion")
	sc_shot("06-queue-restored")
}

// A review is displayed like a command before anything runs, and a real shell command
// can look like a file read. Exercise both directions through the app-server parser.
@(test)
test_undo_send_codex_status_before_action :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for action in ([]string{"", "commandExecution", "fileChange"}) {
		d: Daemon
		th := undo_test_turn(&d)
		defer undo_test_done(&d)
		job := &d.jobs[0]
		job.provider = .Codex
		job.codex = new(Codex_Run)
		job.codex.phase, job.codex.thought_step = .Turn, -1
		job.codex.thread_id = strings.clone("parent")
		m := &th.messages[3]
		delete(m.model_id)
		m.model_id = strings.clone("codex")
		for line in ([]string{
			`{"method":"thread/status/changed","params":{"status":{"type":"active"}}}`,
			`{"method":"item/reasoning/summaryTextDelta","params":{"itemId":"thought","delta":"Checking the layout"}}`,
			`{"method":"item/started","params":{"item":{"id":"view","type":"imageView","path":"mock.png"}}}`,
			`{"method":"item/agentMessage/delta","params":{"itemId":"reply","delta":"Checking"}}`,
			`{"method":"item/autoApprovalReview/started","params":{"reviewId":"network","action":{"type":"networkAccess","host":"example.invalid"},"review":{"status":"inProgress"}}}`,
			`{"method":"item/autoApprovalReview/started","params":{"reviewId":"review","targetItemId":"call","action":{"type":"command","command":"ls"},"review":{"status":"inProgress"}}}`,
			`{"method":"item/started","params":{"item":{"id":"child","type":"collabAgentToolCall","description":"Look at the docs"}}}`,
		}) {
			codex_server_job_line(&d, job, line)
			testing.expect(t, undo_send_pair(th, "m-latest"), "status before execution")
		}
		if len(action) > 0 {
			tid := action == "fileChange" ? "child" : "parent"
			codex_server_job_line(&d, job, fmt.tprintf(`{{"method":"item/started","params":{{"threadId":"%s","item":{{"id":"real","type":"%s","command":"cat example","commandActions":[{{"type":"read","path":"example"}}]}}}}}}`, tid, action))
			undo_send_started(th, "m-latest", false, time.tick_now()) // prewarm can drain output before arming
		}
		testing.expect_value(t, daemon_undo_send(&d, "t-undo", "m-latest"), len(action) == 0)
	}
}

@(test)
test_undo_send_claude_subagent_activity :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for tool in ([]string{"Read", "Edit", "Bash"}) {
		d: Daemon
		th := undo_test_turn(&d)
		defer undo_test_done(&d)
		job := &d.jobs[0]
		daemon_process_job_line(&d, job, `{"type":"assistant","parent_tool_use_id":"child","message":{"content":[{"type":"thinking","thinking":"Looking"}]}}`)
		testing.expect(t, undo_send_pair(th, "m-latest"), "thinking is not a command")
		daemon_process_job_line(&d, job, fmt.tprintf(`{{"type":"assistant","parent_tool_use_id":"child","message":{{"content":[{{"type":"tool_use","id":"call","name":"%s","input":{{"file_path":"sample.txt","description":"Checking the example."}}}}]}}}}`, tool))
		testing.expect_value(t, daemon_undo_send(&d, "t-undo", "m-latest"), tool == "Read")
	}
}
