package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The error card (chat_error_card.odin) through the real app_frame (headless Metal): the app's daemon
// connection is a socketpair, so the test pushes `state` lines and reads the ops a click writes.
// DIRI_CHAT_ERROR_PNG=<dir> also writes the frames.

@(private = "file")
CE_LONG :: "Error: EACCES: permission denied, mkdir '/Users/dev/.claude/session-env/7f3c21aa-5b0e-4d7e-9d41-2f6c0f1f9a77'\n" +
	"    at Object.mkdirSync (node:fs:1364:26)\n" +
	"    at ensureSessionDir (/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js:214:11)\n" +
	"    at startSession (/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js:988:5)\n" +
	"    at async main (/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js:1402:3) {\n" +
	"  errno: -13,\n  code: 'EACCES',\n  syscall: 'mkdir',\n" +
	"  path: '/Users/dev/.claude/session-env/7f3c21aa-5b0e-4d7e-9d41-2f6c0f1f9a77'\n}\n" +
	"The folder belongs to root. Give it back with: chown -R dev ~/.claude"
@(private = "file")
CE_AUTH :: "Invalid API key · Please run /login"
@(private = "file")
CE_MISSING :: "Install the Codex CLI (npm install -g @openai/codex) to chat with Codex."
@(private = "file")
CE_FLAG :: "error: unknown option '--max-turn' (Did you mean --max-turns?)"

@(private = "file")
ce_push :: proc(peer: i32, home, error: string, model := "claude-opus-5-5", running := false) {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"ev":"state","state":{{"groups":[{{"name":"parser","path":"%s/parser"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Fix the login race","cwd":"%s/parser","model_id":"%s","last_provider":"claude","running":%v,"updated_at":%d,"last_error":`, home, home, model, running, diri_now_unix())
	json_write_str(&b, error)
	fmt.sbprintf(&b, `,"messages":[{{"from_user":true,"text":"Why does signing in twice at once log the first person out?"}},{{"model_id":"%s","worked_secs":42,"text":"Both requests refresh the same session row. The second one replaces the token the first has just been given, so the first person's next request is refused.\n\nThe refresh needs to take the row lock before it reads the token. I can make that change in `+"`src/session.ts`"+` and add a test with two sign-ins at once."}},{{"from_user":true,"text":"Do it, and run the suite"}},{{"model_id":"%s","text":""}}]}}]}}}}`, model, model)
	strings.write_byte(&b, '\n')
	ce_write(peer, strings.to_string(b))
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 640}) // off the last button clicked
	sc_settle(6)
}

@(private = "file")
ce_write :: proc(peer: i32, s: string) {
	s := transmute([]u8)s
	_ = diri_fd_write_all(peer, raw_data(s), i32(len(s)))
}

@(private = "file")
ce_click :: proc(t: ^testing.T, act: Chat_Error_Act, loc := #caller_location) -> bool {
	r, ok := chat_error_hit(act)
	if !testing.expectf(t, ok, "%v is on screen", act, loc = loc) do return false
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(3)
	return true
}

@(private = "file")
ce_has :: proc(act: Chat_Error_Act) -> bool {
	_, ok := chat_error_hit(act)
	return ok
}

// The line the app wrote for `op`, "" when it wrote none.
@(private = "file")
ce_op :: proc(peer: i32, op: string) -> string {
	rest := ac_drain(peer)
	want := fmt.tprintf(`"op":"%s"`, op)
	for line in strings.split_lines_iterator(&rest) do if strings.contains(line, want) do return line
	return ""
}

// The chat column's width, from the reply just drawn in it.
@(private = "file")
ce_col_w :: proc() -> f32 {
	for r in g_msg_act.rows[:g_msg_act.row_count] do if !r.from_user do return r.r.w + g_app.reply_inset
	return 0
}

// measure_chat_content_height and the frame just drawn, which must be the same number.
@(private = "file")
ce_parity :: proc(t: ^testing.T, what: string, loc := #caller_location) {
	live := app_active_store_thread(&g_app)
	th := theme_build(.Neutral, true, false)
	got := measure_chat_content_height(&g_app, &g_app.agents[g_app.active_agent], live, ce_col_w(), size_metrics_chat(g_app.size_tier), &th, false, g_app.reply_inset)
	testing.expectf(t, abs(got - g_app.chat_scroll.content_h) < 0.5, "%s: measured %.1f, drew %.1f", what, got, g_app.chat_scroll.content_h, loc = loc)
}

@(test)
test_chat_error_needs_setup :: proc(t: ^testing.T) {
	yes := [?]struct {s: string, p: Agent_Provider}{
		{CE_AUTH, .Claude},
		{"Not logged in · Please run /login", .Claude},
		{"API Error: 401 {\"type\":\"error\",\"error\":{\"type\":\"authentication_error\"}}", .Claude},
		{"OAuth token has expired", .Claude},
		{"Sign in to Codex in its own CLI first (codex login), then send again.", .Codex},
		{"zsh: command not found: claude", .Claude},
		{"env: /opt/homebrew/bin/codex: No such file or directory", .Codex},
		{"spawn /usr/local/bin/claude ENOENT", .Claude},
		{"env: node: No such file or directory", .Claude},
		{"Agent exited with code 127", .Claude},
		{"Failed to launch Claude Opus 5.5 CLI", .Claude},
		{CE_MISSING, .Codex},
		{"Install the Antigravity CLI (agy) to chat with Gemini.", .Gemini},
		{"MCP server linear failed to start\nInvalid API key · Please run /login", .Claude}, // its own line
	}
	for c in yes do testing.expectf(t, chat_error_needs_setup(c.s, c.p), "setup: %s", c.s)
	no := [?]struct {s: string, p: Agent_Provider}{
		{CE_LONG, .Claude},
		{CE_FLAG, .Claude},
		{"API Error: 529 overloaded_error", .Claude},
		{"Agent exited with code 1", .Claude},
		{JOURNAL_INTERRUPTED, .Claude},
		{"ENOENT: no such file or directory, open '/Users/dev/.claude/settings.json'", .Claude},
		{"zsh: command not found: jq", .Claude},
		{"MCP server linear: authentication required", .Claude},
		{"fatal: Authentication failed for 'https://example.com/parser.git'", .Codex},
		{"This session's folder no longer exists: /Users/dev/parser", .Claude},
		{"Devin is not installed. Install it with: curl https://example.com | sh", .Acp}, // Agents has no field for it
		{"", .Claude},
	}
	for c in no do testing.expectf(t, !chat_error_needs_setup(c.s, c.p), "not setup: %s", c.s)
	free_all(context.temp_allocator)
}

@(test)
test_chat_error_clean :: proc(t: ^testing.T) {
	testing.expect_value(t, chat_error_clean("\x1b[31mError:\x1b[0m no\r\n\tat main\n\n"), "Error: no\n    at main")
	free_all(context.temp_allocator)
}

@(test)
test_chat_error_retry_index :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	msgs := make([dynamic]Store_Message, context.temp_allocator)
	live := Store_Thread{id = "t", last_error = "boom", messages = msgs}
	testing.expect_value(t, chat_error_retry_index(&live), -1) // nothing was asked
	append(&live.messages, Store_Message{from_user = true, text = "one"}, Store_Message{text = "a"}, Store_Message{from_user = true, text = "two"}, Store_Message{})
	testing.expect_value(t, chat_error_retry_index(&live), 2)
	live.running = true
	testing.expect_value(t, chat_error_retry_index(&live), -1)
	live.running, live.background = false, true
	testing.expect_value(t, chat_error_retry_index(&live), -1)
	live.background = false
	live.last_error = CHAT_ERROR_NOT_RESTORED // that turn went fine; the revert didn't
	testing.expect_value(t, chat_error_retry_index(&live), -1)
}

// The daemon keeps the whole of what the CLI printed, and forgets an error once it is dismissed.
@(test)
test_chat_error_daemon_keeps_and_dismisses :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator() // app-wide maps outlive this test
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("%s/diri-chat-error-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	d: Daemon
	d.listen_fd = -1
	d.state_path = fmt.tprintf("%s/state.json", dir)
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	th := Store_Thread{id = strings.clone("t-ce"), title = strings.clone("Error"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1, running = true}
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("go")}, Store_Message{text = strings.clone(""), model_id = strings.clone("claude-opus-5-5")})
	append(&d.state.threads, th)
	job := Daemon_Job{thread_id = strings.clone("t-ce"), msg_idx = 1, exit_code = 1, provider = .Claude, stdout_fd = -1, stderr_fd = -1, pid = -1}
	append(&job.err_buf, ..transmute([]u8)string("\x1b[31m" + CE_LONG + "\x1b[0m\n"))
	defer daemon_job_destroy(&job)
	_ = daemon_finish_job(&d, &job)
	testing.expect_value(t, d.state.threads[0].last_error, CE_LONG) // was cut at 220 bytes

	op :: proc(d: ^Daemon, error: string) {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"dismiss_error","thread_id":"t-ce","error":`)
		json_write_str(&sb, error)
		strings.write_byte(&sb, '}')
		daemon_handle_client_line(d, -1, strings.to_string(sb))
	}
	op(&d, "an older error")
	testing.expect(t, len(d.state.threads[0].last_error) > 0, "a newer error stays")
	op(&d, CE_LONG)
	testing.expect_value(t, d.state.threads[0].last_error, "")
	testing.expect_value(t, len(d.state.threads[0].messages), 2)
	raw, _ := os.read_entire_file(d.state_path, context.temp_allocator)
	testing.expect(t, len(raw) > 0 && !strings.contains(string(raw), "EACCES"), "and after a restart")
}

@(test)
test_chat_error_card_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/chat-error-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/parser", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_CHAT_ERROR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	peer: i32 = -1
	defer {
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_set_gen.sub = .None
		g_app.splits = {}
		ac_disconnect(&g_app.client, peer)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.dark_mode = true
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		chat_height_cache_destroy(&g_app.chat_h_cache)
		g_app.chat_h_cache = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	peer = ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0, "socketpair") do return
	ce_push(peer, home, "")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle()
	if !testing.expect_value(t, app_active_thread_id(&g_app), "s-a") do return
	_ = ac_drain(peer)
	live := proc() -> ^Store_Thread {return app_active_store_thread(&g_app)}
	card :: proc() -> Chat_Error_Layout {return chat_error_layout(&g_app, app_active_store_thread(&g_app), ce_col_w() - g_app.reply_inset, size_metrics_chat(g_app.size_tier).body_pt)}
	bare_h := g_app.chat_scroll.content_h
	testing.expect_value(t, card().h, 0)
	testing.expect(t, !ce_has(.Copy))

	// 1. Long: three lines and a way to the rest. The card adds exactly its own height.
	ce_push(peer, home, CE_LONG)
	testing.expect_value(t, len(card().lines), CHAT_ERROR_LINES)
	testing.expect(t, abs(g_app.chat_scroll.content_h - bare_h - chat_notice_head_h(live()) - card().h - CHAT_ERROR_GAP) < 0.5, "adds its height")
	testing.expect(t, ce_has(.Toggle) && ce_has(.Retry) && ce_has(.Copy) && ce_has(.Dismiss))
	testing.expect(t, !ce_has(.Agents), "a permission error is not a sign-in")
	ce_parity(t, "folded")
	sc_shot("01-long-dark")
	g_app.dark_mode = false
	sc_settle()
	sc_shot("02-long-light")
	g_app.dark_mode = true
	sc_settle()
	folded := card().h
	if !ce_click(t, .Toggle) do return
	testing.expect(t, len(card().lines) > CHAT_ERROR_LINES && card().h > folded)
	testing.expect_value(t, card().lines[len(card().lines) - 1].end, len(CE_LONG)) // to the last byte
	ce_parity(t, "open")
	testing.expect(t, chat_following(&g_app.chat_follow) && ce_has(.Dismiss) && ce_has(.Retry), "all of it on screen")
	testing.expect(t, strings.has_prefix(live().last_error[card().lines[2].start:], "    at Object"), "indent kept")
	sc_shot("03-open-dark")
	g_app.dark_mode = false
	sc_settle()
	sc_shot("04-open-light")
	g_app.dark_mode = true
	if !ce_click(t, .Toggle) do return
	testing.expect_value(t, card().h, folded)
	ce_parity(t, "folded again")

	// 2. Copy: all of it, with the width held while it says so.
	before, _ := chat_error_hit(.Copy)
	buf: [4096]u8
	n: i32
	{
		sync.mutex_lock(&g_clip_test_mu)
		defer sync.mutex_unlock(&g_clip_test_mu)
		diri_os_clipboard_use_private(true)
		defer diri_os_clipboard_use_private(false)
		if !ce_click(t, .Copy) do return
		n = diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf)))
	}
	testing.expect_value(t, string(buf[:n]), CE_LONG)
	l := card()
	said := false
	for b in l.btns[:l.btn_n] do said |= b.label == "Copied"
	testing.expect(t, said)
	after, _ := chat_error_hit(.Copy)
	testing.expect(t, abs(after.x - before.x) < 0.01, "Copy stays by Retry")
	sc_shot("05-copied-dark")

	// 3. Retry: the failed prompt, in place of the failed turn.
	_ = ac_drain(peer)
	if !ce_click(t, .Retry) do return
	op := ce_op(peer, "branch_thread")
	testing.expect(t, strings.contains(op, `"mode":"rewind","keep":2,"prompt":"Do it, and run the suite"`), op)

	// 4. Dismiss: gone here at once, told to the daemon, messages kept.
	if !ce_click(t, .Dismiss) do return
	op = ce_op(peer, "dismiss_error")
	testing.expect(t, strings.contains(op, `"thread_id":"s-a"`) && strings.contains(op, "EACCES"), op)
	testing.expect_value(t, live().last_error, "")
	testing.expect_value(t, len(live().messages), 4)
	testing.expect(t, abs(g_app.chat_scroll.content_h - bare_h) < 0.5, "and its height with it")
	testing.expect(t, !ce_has(.Dismiss))

	// 5. A lost sign-in: one row, and the way to Settings › General › Agents.
	ce_push(peer, home, CE_AUTH)
	testing.expect_value(t, len(card().lines), 1)
	ce_parity(t, "one row")
	sc_settle()
	sc_shot("06-auth-dark")
	g_app.dark_mode = false
	sc_settle()
	sc_shot("07-auth-light")
	g_app.dark_mode = true
	if !ce_click(t, .Agents) do return
	testing.expect(t, behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG))
	testing.expect_value(t, g_app.settings_tab, Settings_Tab.General)
	testing.expect_value(t, g_set_gen.sub, Settings_Sub.Agents)
	sc_settle()
	sc_shot("08-agents-dark")
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	sc_settle()

	// 6. A missing CLI, and a short error that is neither.
	ce_push(peer, home, CE_MISSING, "gpt-6.2-sol")
	testing.expect(t, ce_has(.Agents))
	ce_parity(t, "missing")
	sc_shot("09-missing-dark")
	ce_push(peer, home, CE_FLAG)
	testing.expect(t, !ce_has(.Agents) && ce_has(.Retry))
	ce_parity(t, "flag")
	sc_shot("10-flag-dark")

	// 7. While it works again there is nothing to retry; on a limit, the limit's own line speaks.
	ce_push(peer, home, CE_FLAG, running = true)
	testing.expect(t, !ce_has(.Retry))
	ce_parity(t, "running")
	ce_push(peer, home, CE_FLAG)
	live().limit.resume_at = diri_now_unix() + 3600
	sc_settle(2)
	testing.expect(t, !ce_has(.Copy) && card().h == 0)
	ce_parity(t, "limit")
	live().limit.resume_at = 0

	// 8. On a host, its CLI is there: Agents here can't help.
	ce_push(peer, home, CE_AUTH)
	live().host = strings.clone("forge")
	testing.expect(t, card().h > 0)
	h := card()
	for b in h.btns[:h.btn_n] do testing.expect(t, b.act != .Agents)

	// 9. In every language, at any width, the actions stay inside the card and off each other.
	ce_push(peer, home, CE_MISSING + "\n" + CE_LONG, "gpt-6.2-sol")
	defer g_app.locale = .EN
	for loc in Locale {
		g_app.locale = loc
		for w := f32(190); w <= 900; w += 35 {
			l := chat_error_layout(&g_app, live(), w, 14)
			for a, i in l.btns[:l.btn_n] {
				testing.expectf(t, a.r.x >= -TP_OUT && a.r.x + a.r.w <= w + TP_OUT && a.r.y >= 0 && a.r.y + a.r.h <= l.h, "%v %v at %.0f: %v in %.0f", loc, a.act, w, a.r, l.h)
				for b in l.btns[i + 1:l.btn_n] {
					o := rect_intersect(a.r, b.r)
					testing.expectf(t, o.w <= 0.5 || o.h <= 0.5, "%v %v over %v at %.0f", loc, a.act, b.act, w)
				}
			}
		}
	}
	g_app.locale = .EN

	// 10. A split pane shows it too, at the height it was measured for.
	ce_push(peer, home, CE_LONG + "\n")
	testing.expect(t, split_open_draft(&g_app, .Row), "split")
	sc_settle()
	testing.expect(t, ce_has(.Retry) && ce_has(.Toggle), "in a split")
	pa := &g_app.agents[g_app.splits[0].panes[0]]
	th := theme_build(.Neutral, true, false)
	p_live := app_store_thread_for_agent(&g_app, g_app.splits[0].panes[0])
	// Measured the way the pane is placed (main.odin): its column, its reply indent, its room for tables.
	got := measure_chat_content_height(&g_app, pa, p_live, g_app.split_vis.pane_body_w[0], size_metrics_chat(g_app.size_tier), &th, true, split_pane_inset(&g_app.split_vis, 0), nil, chat_table_room(g_app.split_vis.pane_rects[0]))
	testing.expectf(t, abs(got - g_app.split_vis.pane_scrolls[0].content_h) < 0.5, "split: measured %.1f, drew %.1f", got, g_app.split_vis.pane_scrolls[0].content_h)
	sc_shot("11-split-dark")
	_ = ac_drain(peer)
	if !ce_click(t, .Retry) do return // beside a new-session draft that has the focus
	op = ce_op(peer, "branch_thread")
	testing.expect(t, strings.contains(op, `"thread_id":"s-a"`), op)
}

// A session that never started: Retry sends the first prompt again, Dismiss survives the next snapshot.
@(test)
test_chat_error_unsent_session :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator() // app-wide maps outlive this test
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	c := &app.client
	daemon_client_init(c, "", "", "")
	defer daemon_client_destroy(c)
	id := strings.clone(send_instant_begin(c, 0, "claude-haiku-4-5", "hello", "", nil, .Default, false), context.temp_allocator) // not connected
	at :: proc(c: ^Daemon_Client, id: string) -> ^Store_Thread {return &c.state.threads[store_find_thread(&c.state, id)]}
	testing.expect(t, len(at(c, id).last_error) > 0)

	chat_error_run(app, at(c, id), .Dismiss)
	testing.expect_value(t, at(c, id).last_error, "")
	_ = daemon_client_apply_line(c, `{"ev":"state","state":{"version":1,"groups":[{"name":"a","path":"/tmp/a"}],"threads":[]}}`)
	testing.expect_value(t, at(c, id).last_error, "")
	testing.expect_value(t, at(c, id).messages[0].text, "hello")

	p := send_instant_find(c, id)
	send_instant_retry(c, p) // still offline: it fails again, and says so again
	testing.expect(t, p.phase == .Failed && len(at(c, id).last_error) > 0)

	peer := ac_connect(c)
	if !testing.expect(t, peer >= 0, "socketpair") do return
	defer ac_disconnect(c, peer)
	chat_error_run(app, at(c, id), .Retry)
	testing.expect(t, send_instant_find(c, id).phase == .Sent && at(c, id).running)
	testing.expect_value(t, at(c, id).last_error, "")
	sent := ce_op(peer, "send")
	testing.expect(t, strings.contains(sent, id) && strings.contains(sent, "hello"), sent)
}
