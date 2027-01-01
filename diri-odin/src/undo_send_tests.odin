package diri

import "base:runtime"
import "core:encoding/json"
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
	at, drop, known := claude_undo_point(th) // no file of Claude's to read: the block seen on the stream
	testing.expect(t, known)
	args := build_provider_argv(model_spec_by_id(th.model_id), sid, "corrected", cl = {resume_at = at, drop_turn = drop})
	found := false
	for a, i in args do if a != nil && string(a) == "--resume-session-at" do found = string(args[i+1]) == "kept-uuid" && claude_is_uuid(string(args[i+3]))
	testing.expect(t, found)
	fork_parent_gone(th, "unknown option --resume-session-at")
	testing.expect(t, len(th.claude_sid) == 0 && len(th.claude_resume_at) == 0)
	p := build_effective_prompt(th, .Claude, "corrected", context.temp_allocator)
	testing.expect(t, strings.contains(p, "First reply") && !strings.contains(p, "second reply"))
}

// What Claude saved decides where the next turn resumes, not what Diri saw on the stream.
@(test)
test_undo_send_resumes_from_what_claude_saved :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := os.make_directory_temp("", "undo-cli-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(dir) > 0) do return
	defer os.remove_all(dir)
	g_bg_compact_claude_dir = dir
	defer g_bg_compact_claude_dir = ""
	proj := fmt.tprintf("%s/projects/project", dir)
	_ = os.make_directory_all(proj)
	path := fmt.tprintf("%s/sess-claude.jsonl", proj)
	row :: proc(kind, uuid, parent: string, content := `"x"`) -> string {
		return fmt.tprintf(`{{"type":"%s","uuid":"%s","parentUuid":"%s","sessionId":"sess-claude","message":{{"content":%s}}}}` + "\n", kind, uuid, parent, content)
	}
	older, latest := claude_msg_uuid("m-older"), claude_msg_uuid("m-latest")
	kept := strings.concatenate({row("user", "first", "root"), row("assistant", "kept", "first")}, context.temp_allocator)
	read := row("user", "read", latest, `[{"type":"tool_result","tool_use_id":"r"}]`)
	Case :: struct {
		name, drop, saved, at, uuid: string,
	}
	for c in ([]Case{
		{"saved", "m-latest", row("user", latest, "kept"), "kept", latest},
		{"it had read a file", "m-latest", strings.concatenate({row("user", latest, "kept"), row("assistant", "a", latest), read}, context.temp_allocator), "kept", latest},
		{"not saved yet", "m-latest", "", "", ""},
		{"gone on without it", "m-latest", strings.concatenate({row("user", latest, "kept"), row("user", "next", "kept")}, context.temp_allocator), "", ""},
		{"two taken back, both saved", "m-latest m-older", strings.concatenate({row("user", older, "kept"), row("user", latest, "kept")}, context.temp_allocator), "kept", latest},
		{"two taken back, the first saved", "m-latest m-older", row("user", older, "kept"), "kept", older},
	}) {
		testing.expect(t, os.write_entire_file(path, strings.concatenate({kept, c.saved}, context.temp_allocator)) == nil)
		// The block seen last was never saved: the turn was stopped.
		th := Store_Thread{claude_sid = "sess-claude", claude_drop_turn = c.drop, claude_resume_at = "never-saved"}
		at, drop, ok := claude_undo_point(&th)
		testing.expectf(t, ok && at == c.at && drop == c.uuid, "%s: %q %q %v", c.name, at, drop, ok)
	}
}

// A reply stopped right after a fresh start leaves no last provider. Its session is still Claude's.
@(test)
test_undo_send_after_a_stopped_reply_keeps_the_session :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for model in ([]string{"claude-opus-5-5", "gemini:default"}) {
		d: Daemon
		th := undo_test_turn(&d)
		defer undo_test_done(&d)
		th.last_provider, th.claude_sid = nil, strings.clone("sess-claude")
		delete(th.messages[1].model_id)
		th.messages[1].model_id = strings.clone(model)
		testing.expect(t, daemon_undo_send(&d, "t-undo", "m-latest"))
		claude := model == "claude-opus-5-5"
		testing.expect_value(t, th.claude_sid, claude ? "sess-claude" : "")
		testing.expect_value(t, th.claude_drop_turn, claude ? "m-latest" : "")
	}
}

@(test)
test_claude_msg_uuid :: proc(t: ^testing.T) {
	a := claude_msg_uuid("m-1798820583-153f900097a2a")
	testing.expect(t, claude_is_uuid(a) && a == claude_msg_uuid("m-1798820583-153f900097a2a") && a != claude_msg_uuid("m-1798820583-153f900097a2b"))
	testing.expect_value(t, claude_msg_uuid(a), a)
	testing.expect(t, !claude_is_uuid("m-1798820583-153f900097a2a") && !claude_is_uuid(""))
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
	saved := test_home_save()
	defer test_home_restore(saved)
	home := os.make_directory_temp("", "undo-stash-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer os.remove_all(home)
	os.set_env("HOME", home)
	stash := g_stash
	g_stash = {loaded = true}
	defer {
		for &e in g_stash.entries do stash_entry_free(&e)
		delete(g_stash.entries)
		g_stash = stash
	}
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
	// The daemon may have taken the message out already: its words are not lost with the answer.
	if testing.expect_value(t, len(g_stash.entries), 1) do testing.expect_value(t, g_stash.entries[0].text, "waiting")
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
		if first do g_claude_modes_draft = {.Ultracode}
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
			testing.expect_value(t, g_claude_modes_draft, Claude_Modes{.Ultracode})
			g_claude_modes_draft = {}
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

// A second message, sent the way the daemon takes one from the app.
@(private = "file")
undo_test_send :: proc(d: ^Daemon, jid: string) {
	th := &d.state.threads[0]
	delete(d.journal.pending_jid)
	d.journal.pending_jid = strings.clone(jid)
	spec := model_spec_by_id("claude-opus-5-5")
	i := daemon_append_turn(d, th, spec, jid, "", nil, {}, true)
	th.running = true
	undo_send_started(th, jid, false, time.tick_now())
	append(&d.jobs, Daemon_Job{thread_id = strings.clone(th.id), msg_idx = i, provider = .Claude, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1})
	live_begin(&d.jobs[len(d.jobs)-1], jid, spec)
}

// A follow-up runs in the process that still has an earlier turn's dev server or subagent.
@(test)
test_undo_send_leaves_earlier_background_work :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	th := undo_test_turn(&d)
	defer undo_test_done(&d)
	job := &d.jobs[0]
	testing.expect(t, !undo_send_open(&d, th), "a steer into a turn is no turn of its own")
	th.running, job.live.idle = false, true
	testing.expect(t, undo_send_open(&d, th))
	job.live.bg = 1
	testing.expect(t, !undo_send_open(&d, th), "ending the process would end what it left running")
	th.messages[3].undo_since = {} // so it was never armed
	testing.expect(t, !daemon_undo_send(&d, "t-undo", "m-latest") && len(d.jobs) == 1)
}

@(test)
test_undo_send_closes_on_tools_that_act_elsewhere :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for tool in ([]string{"Grep", "ToolSearch", "TodoWrite", "Agent", "mcp__slack__send_message", "CronCreate"}) {
		for parent in ([]string{"null", `"child"`}) {
			d: Daemon
			_ = undo_test_turn(&d)
			defer undo_test_done(&d)
			daemon_process_job_line(&d, &d.jobs[0], fmt.tprintf(`{{"type":"assistant","parent_tool_use_id":%s,"message":{{"content":[{{"type":"tool_use","id":"call","name":"%s","input":{{"description":"x"}}}}]}}}}`, parent, tool))
			acts := strings.has_prefix(tool, "mcp__") || tool == "CronCreate"
			testing.expectf(t, daemon_undo_send(&d, "t-undo", "m-latest") == !acts, "%s, parent %s", tool, parent)
		}
	}
	// Of the other agents' tools only the kind is known.
	for kind in ([]Step_Kind{.Read, .Other}) {
		d: Daemon
		th := undo_test_turn(&d)
		defer undo_test_done(&d)
		d.jobs[0].provider = .Gemini
		daemon_record_or_upgrade_tool_step(&d, th, &d.jobs[0], &th.messages[3], {id = "call", label = "Post a message", meta = {kind = kind}})
		testing.expect_value(t, daemon_undo_send(&d, "t-undo", "m-latest"), kind == .Read)
	}
}

// Claude refuses to drop the undone turn once another message follows the kept block, so the pin
// goes as soon as it says it has that message, not when it first answers.
@(test)
test_undo_send_pin_ends_when_claude_has_the_next_message :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for read in ([]bool{false, true}) {
		d: Daemon
		th := undo_test_turn(&d)
		defer undo_test_done(&d)
		th.last_provider, th.claude_sid = .Claude, strings.clone("sess")
		th.messages[1].claude_uuid = strings.clone("kept-uuid")
		testing.expect(t, daemon_undo_send(&d, "t-undo", "m-latest"))
		testing.expect_value(t, th.claude_drop_turn, "m-latest")
		undo_test_send(&d, "m-next")
		if read {
			daemon_process_job_line(&d, &d.jobs[0], `{"type":"user","message":{"role":"user","content":[{"type":"text","text":"x"}]},"parent_tool_use_id":null,"uuid":"m-next","isReplay":true}`)
			testing.expect_value(t, th.claude_resume_at, "")
			fork_parent_gone(th, "Error: rate limited")
			testing.expect_value(t, th.claude_sid, "sess") // not that resume's fault
		}
		testing.expect(t, daemon_undo_send(&d, "t-undo", "m-next"))
		// Not read yet, it may not be in the session: then the one before it is still the end.
		testing.expect_value(t, th.claude_sid, "sess")
		testing.expect_value(t, th.claude_drop_turn, read ? "m-next" : "m-next m-latest")
	}
}

// A block id from before a compaction is not in the session that replaced it.
@(test)
test_undo_send_block_ids_stay_with_their_session :: proc(t: ^testing.T) {
	th: Store_Thread
	defer store_thread_destroy(&th)
	append(&th.messages, Store_Message{claude_uuid = strings.clone("kept-uuid")})
	thread_set_provider_sid(&th, .Claude, "sess-compacted")
	testing.expect_value(t, th.messages[0].claude_uuid, "")
}

@(test)
test_undo_send_before_codex_has_the_message :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for phase in ([]Codex_Phase{.Resume, .Turn}) {
		d: Daemon
		th := undo_test_turn(&d)
		defer undo_test_done(&d)
		th.last_provider, th.codex_sid = .Codex, strings.clone("codex-thread") // no turn ids: an older chat
		for i in ([]int{1, 3}) {
			delete(th.messages[i].model_id)
			th.messages[i].model_id = strings.clone("codex")
		}
		d.jobs[0].provider = .Codex
		d.jobs[0].codex = new(Codex_Run)
		d.jobs[0].codex.phase = phase
		testing.expect(t, daemon_undo_send(&d, "t-undo", "m-latest"))
		testing.expect_value(t, th.codex_sid, "codex-thread")
		testing.expect_value(t, th.codex_revert_turns, phase == .Turn ? 1 : 0)
	}
}

@(test)
test_undo_send_takes_the_tool_details_along :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	dir := os.make_directory_temp("", "undo-details-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(dir) > 0) do return
	defer os.remove_all(dir)
	saved := g_tool_details_dir_override
	g_tool_details_dir_override = dir
	defer g_tool_details_dir_override = saved
	defer tool_details_clear_thread("t-undo")
	d: Daemon
	_ = undo_test_turn(&d)
	defer undo_test_done(&d)
	tool_detail_upsert("t-undo", {msg_idx = 1, step_idx = 0, tool_id = "kept", file_path = "/kept.go"})
	tool_detail_upsert("t-undo", {msg_idx = 3, step_idx = 0, tool_id = "gone", file_path = "/a.go", output = "package a"}, true)
	testing.expect(t, daemon_undo_send(&d, "t-undo", "m-latest"))
	for again in 0 ..< 2 {
		_, gone := tool_detail_get("t-undo", 3, 0)
		kept, has := tool_detail_get("t-undo", 1, 0)
		testing.expect(t, !gone && has && kept.file_path == "/kept.go")
		tool_details_clear_thread("t-undo") // and on disk
	}
	// The app keeps its own copy, and hears of the next call in the same place.
	for id in ([]string{"first", "second"}) {
		val, _ := json.parse_string(fmt.tprintf(`{{"thread_id":"t-undo","d":{{"mi":3,"si":0,"id":"%s","%s":"x"}}}}`, id, id == "first" ? "fp" : "pat"), allocator = context.temp_allocator)
		testing.expect(t, tool_detail_ingest_wire(val.(json.Object)))
	}
	now, _ := tool_detail_get("t-undo", 3, 0)
	testing.expect_value(t, now.file_path, "")
	testing.expect_value(t, now.pattern, "x")
}

// Too late for the message: the key was for it, so no closed session comes back instead.
@(test)
test_undo_send_refused_opens_nothing :: proc(t: ^testing.T) {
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
	if !testing.expect(t, undo_send_key(app)) do return
	_ = ac_drain(peer)
	val, _ := json.parse_string(`{"ev":"undo_send","msg_id":"m-queue","ok":false}`, allocator = context.temp_allocator)
	testing.expect(t, undo_send_answer(c, val.(json.Object)))
	undo_send_tick(app)
	testing.expect_value(t, ac_drain(peer), "")
	testing.expect(t, c.undo_pending == nil)
}

@(test)
test_undo_send_worktree_is_used_again :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := os.make_directory_temp("", "undo-wt-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(dir) > 0) do return
	defer os.remove_all(dir)
	_ = os.write_entire_file(fmt.tprintf("%s/.git", dir), "gitdir: x")
	c: Daemon_Client
	defer undo_worktree_clear(&c.undo_worktree)
	for made_first in ([]bool{true, false}) {
		c.undo_worktree = {tid = strings.clone("t-gone"), base = strings.clone("/repo"), branch = strings.clone("main"), at = time.tick_now()}
		if !made_first do testing.expect_value(t, undo_worktree_take(&c, "/repo", "main"), "") // still being made
		undo_worktree_made(&c, "t-other", "/elsewhere")
		undo_worktree_made(&c, "t-gone", dir)
		testing.expect_value(t, undo_worktree_take(&c, "/repo", "release"), "")
		path := undo_worktree_take(&c, "/repo", "main")
		defer delete(path)
		testing.expect_value(t, path, dir)
		testing.expect_value(t, undo_worktree_take(&c, "/repo", "main"), "") // once
	}
}

// Gemini, Grok and the other ACP agents can't go back in a session. It goes on, and when the agent
// has the message that was taken back, the next one says so once.
@(test)
test_undo_send_keeps_the_sessions_of_acp_agents :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Case :: struct {
		model:    string,
		provider: Agent_Provider,
		before:   string, // the model of the reply that stays
		asked:    bool,
		kept:     bool,
	}
	for c in ([]Case{
		{"gemini:default", .Gemini, "gemini:default", true, true},
		{"gemini:default", .Gemini, "gemini:default", false, true},
		{"grok:default", .Grok, "grok:default", true, true},
		{"acp:opencode", .Acp, "acp:opencode/opencode/big-pickle", true, true},
		{"gemini:default", .Gemini, "claude-opus-5-5", true, false}, // nothing of Gemini's to go on from
	}) {
		d: Daemon
		th := undo_test_turn(&d)
		defer undo_test_done(&d)
		delete(th.messages[1].model_id)
		th.messages[1].model_id = strings.clone(c.before)
		for i in 2 ..= 3 {
			delete(th.messages[i].model_id)
			th.messages[i].model_id = strings.clone(c.model)
		}
		th.acp_agent = strings.clone("acp:opencode")
		thread_set_provider_sid(th, c.provider, "sess-1")
		job := &d.jobs[0]
		job.provider, job.acp = c.provider, new(Acp_Run)
		job.acp.phase = c.asked ? Acp_Phase(Acp_Prompt{id = 4}) : Acp_Phase(Acp_Init{id = 1})
		testing.expect(t, daemon_undo_send(&d, "t-undo", "m-latest"))
		testing.expectf(t, thread_provider_sid(th, c.provider) == (c.kept ? "sess-1" : ""), "%v", c)
		told := c.kept && c.asked
		testing.expectf(t, th.undone_sid == (told ? "sess-1" : ""), "%v %q", c, th.undone_sid)
		testing.expectf(t, undone_note(th, "sess-1", "go on") == (told ? UNDONE_NOTE : ""), "%v", c)
		testing.expect_value(t, undone_note(th, "sess-1", "/compact"), "") // a command starts its message
		testing.expect_value(t, undone_note(th, "sess-2", "go on"), "")
		if told do testing.expect_value(t, undone_note(th, "sess-1", "/Users/me/a.png what is this"), UNDONE_NOTE)
	}
}

@(test)
test_undo_send_note_is_given_once :: proc(t: ^testing.T) {
	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("t"), undone_sid = strings.clone("sess-1")})
	r := Acp_Run{session_id = "sess-1", prompt = UNDONE_NOTE + "go on", phase = Acp_Init{}}
	job := Daemon_Job{thread_id = "t", acp = &r}
	undone_said(&d, &job)
	testing.expect_value(t, d.state.threads[0].undone_sid, "sess-1") // not sent yet
	r.phase = Acp_Prompt{id = 4}
	undone_said(&d, &job)
	testing.expect_value(t, d.state.threads[0].undone_sid, "")
}
