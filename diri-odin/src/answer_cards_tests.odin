package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import "../sysport/posix"

// The cards an agent waits on (ask_ui.odin questions, approvals_ui.odin tool approvals) driven
// through the real app_frame (headless Metal) with the keys a person presses. The app's daemon
// connection is a socketpair: cards arrive as `state` lines, and the test reads the answer lines
// the app writes, the same lines the daemon tests (ask_user_tests.odin) feed to fake agents.
// DIRI_CARDS_PNG=<dir> also writes the frames.

// Connects a client to one end of a socketpair; returns the "daemon" end.
ac_connect :: proc(c: ^Daemon_Client) -> i32 {
	sv: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &sv) != .OK do return -1
	diri_fd_set_blocking(i32(sv[0]), 0)
	diri_fd_set_blocking(i32(sv[1]), 0)
	c.fd = i32(sv[0])
	return i32(sv[1])
}

ac_disconnect :: proc(c: ^Daemon_Client, peer: i32) {
	daemon_client_disconnect(c)
	if peer >= 0 do posix.close(posix.FD(peer))
}

// Every line the app wrote since the last call. Temp-allocated.
ac_drain :: proc(peer: i32) -> string {
	b := strings.builder_make(context.temp_allocator)
	buf: [4096]u8
	for {
		n := diri_fd_read_nonblock(peer, raw_data(buf[:]), i32(len(buf)))
		if n <= 0 do break
		strings.write_string(&b, string(buf[:n]))
	}
	return strings.to_string(b)
}

// The app's answer lines only (it may also ask the daemon for history and the like).
ac_answers :: proc(peer: i32) -> string {
	b := strings.builder_make(context.temp_allocator)
	rest := ac_drain(peer)
	for line in strings.split_lines_iterator(&rest) {
		if strings.contains(line, `"op":"ask_`) || strings.contains(line, `"op":"approval_decide"`) || strings.contains(line, `"op":"events_approve_action"`) {
			if strings.builder_len(b) > 0 do strings.write_byte(&b, '\n')
			strings.write_string(&b, line)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
AC_GMAIL :: `{"question":"gwscli needs approval to read Gmail. Which access should it get?","header":"Gmail read","multiSelect":false,"options":[{"label":"Allow all reads (Recommended)","description":"Search, list and open messages"},{"label":"Allow search only","description":"Find messages without opening them"},{"label":"Deny","description":"Do it another way"}]}`
@(private = "file")
AC_CHECKS :: `{"question":"Which checks should run before the release?","header":"Checks","multiSelect":true,"options":[{"label":"Lint"},{"label":"Tests","description":"Unit and integration"},{"label":"Typecheck"},{"label":"Build"}]}`
@(private = "file")
AC_WHEN :: `{"question":"When should it ship?","header":"Release","multiSelect":false,"options":[{"label":"Today"},{"label":"Tomorrow"}]}`
AC_BASH :: `{"id":"ap-@N@","tool":"Bash","title":"Run a command","detail":"npm test -- --watch=false","reason":"Runs the test suite","rule":"Always allow npm test …","msg_idx":1,"at":1}`

@(private = "file")
AC_OUTBOUND :: `{"id":"pa-1","thread_id":"s-a","source_name":"Slack","action_kind":"slack_reply","target_label":"Reply in #releases","draft_text":"Ship moved to tomorrow: the typecheck is still red.","status":"pending","created_ms":1}`

ac_bash :: proc(n: int) -> string {
	out, _ := strings.replace_all(AC_BASH, "@N@", fmt.tprintf("%d", n), context.temp_allocator)
	return out
}

// Sends the chat as the daemon would: `ask` is the pending question's questions array ("" = none),
// `approvals` the tool_approvals array ("" = none).
ac_push :: proc(peer: i32, home, ask_id, ask, approvals: string, outbound := "", other := false) {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"ev":"state","state":{{"groups":[{{"name":"mail","path":"%s/mail"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Gmail triage","cwd":"%s/mail","model_id":"claude-opus-5-5","last_provider":"claude","running":true,"updated_at":%d,"messages":[{{"from_user":true,"text":"Summarise my unread mail"}},{{"text":"I need to read your Gmail first."}}]`, home, home, diri_now_unix())
	if len(ask) > 0 do fmt.sbprintf(&b, `,"pending_ask":{{"id":"%s","provider":"claude","tool_use_id":"tu","msg_idx":1,"questions":[%s]}}`, ask_id, ask)
	if len(approvals) > 0 do fmt.sbprintf(&b, `,"tool_approvals":[%s]`, approvals)
	strings.write_byte(&b, '}')
	if other do fmt.sbprintf(&b, `,{{"id":"s-b","group_idx":0,"title":"Release notes","cwd":"%s/mail","model_id":"claude-opus-5-5","last_provider":"claude","updated_at":%d,"messages":[]}}`, home, diri_now_unix() - 60)
	strings.write_byte(&b, ']')
	if len(outbound) > 0 do fmt.sbprintf(&b, `,"pending_approvals":[%s]`, outbound)
	strings.write_string(&b, "}}\n")
	s := strings.to_string(b)
	posix.write(posix.FD(peer), raw_data(s), uint(len(s)))
	sc_settle(4)
}

ac_type :: proc(s: string) {
	for r in s {
		ev := Event{kind = .Text}
		buf, n := utf8.encode_rune(r)
		copy(ev.text[:], buf[:n])
		ev.text_len = i32(n)
		sc_frame(ev)
	}
	sc_settle(3)
}

// A single choice moves on 200 ms after the pick (ASK_UI_ADVANCE_DELAY, wall clock).
@(private = "file")
ac_wait_advance :: proc() {
	time.sleep(350 * time.Millisecond)
	sc_settle(3)
}

ac_composer :: proc() -> string {return field_str(&g_app.composer_field)}

@(test)
test_answer_cards_keys_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/answer-cards-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/mail", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_CARDS_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	peer: i32 = -1
	defer {
		ac_disconnect(&g_app.client, peer)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.dark_mode = true
		field_clear(&g_app.composer_field)
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	peer = ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0, "socketpair") do return
	ac_push(peer, home, "", "", "")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle()
	if !testing.expect_value(t, app_active_thread_id(&g_app), "s-a") do return
	_ = ac_drain(peer)

	// A completed Codex turn offers an editable draft. The next state restores the card fixture.
	_ = daemon_client_apply_line(&g_app.client, `{"ev":"state","state":{"threads":[{"id":"s-a","group_idx":0,"title":"Gmail triage","model_id":"codex","messages":[{"from_user":true,"text":"Summarise my unread mail"},{"text":"You have three urgent messages and five newsletters."}]}]}}`)
	model_select_id(&g_app, "codex")
	hint := `{"ev":"prompt_suggestion","thread_id":"s-a","msg_idx":1,"text":"Show only the urgent messages"}`
	testing.expect(t, daemon_client_apply_line(&g_app.client, hint))
	sc_settle()
	sc_shot("00-suggestion")
	sc_key(.Tab)
	testing.expect_value(t, ac_composer(), "Show only the urgent messages")
	field_clear(&g_app.composer_field)
	testing.expect(t, daemon_client_apply_line(&g_app.client, hint))
	ac_type("draft")
	sc_key(.Tab)
	testing.expect_value(t, ac_composer(), "draft")
	field_clear(&g_app.composer_field)
	sc_key(.Escape)
	testing.expect_value(t, app_active_store_thread(&g_app).suggestion, "")
	testing.expect_value(t, ac_composer(), "")

	model_select_id(&g_app, "claude-opus-5-5")
	// 1. The reported card: "1" with an empty composer answers option 1, and nothing is typed.
	ac_push(peer, home, "r-1", AC_GMAIL, "")
	sc_shot("01-single-dark")
	testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.Question) // numbers show
	ac_type("1")
	testing.expect_value(t, ac_composer(), "")
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-1","answers":["Allow all reads (Recommended)"]}`)
	_, gone := ask_ui_pending(&g_app)
	testing.expect(t, gone == nil, "the card goes away once answered")
	sc_shot("02-single-answered")

	// 2. A card arriving while the person is typing: digits stay text, badges hide.
	ac_push(peer, home, "", "", "")
	ac_type("re")
	ac_push(peer, home, "r-2", AC_GMAIL, "")
	ac_type("1")
	testing.expect_value(t, ac_composer(), "re1")
	testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.None) // no numbers while there is text
	sc_shot("03-typing-no-badges")
	testing.expect_value(t, ac_answers(peer), "")
	field_clear(&g_app.composer_field)
	// A digit no option shows is text too.
	ac_type("7")
	testing.expect_value(t, ac_composer(), "7")
	field_clear(&g_app.composer_field)
	sc_settle(3)
	// Arrows + Enter.
	sc_key(.Down)
	sc_key(.Down)
	sc_shot("04-arrow-highlight")
	sc_key(.Enter)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-2","answers":["Allow search only"]}`)

	// 3. Two questions, the first multiple choice: digits toggle, Enter moves on, a digit answers.
	ac_push(peer, home, "r-3", AC_CHECKS + "," + AC_WHEN, "")
	sc_shot("05-multi-dark")
	ac_type("1")
	ac_type("3")
	ac_type("2")
	ac_type("2") // toggled back off
	testing.expect_value(t, ac_composer(), "")
	sc_shot("06-multi-picked")
	testing.expect_value(t, ac_answers(peer), "")
	sc_key(.Enter)
	testing.expect_value(t, g_ask_ui.q_index, 1)
	sc_shot("07-multi-second")
	ac_type("2")
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-3","answers":["Lint, Typecheck","Tomorrow"]}`)

	// Space toggles the highlighted row; Enter submits the last multiple-choice question.
	ac_push(peer, home, "r-4", AC_CHECKS, "")
	sc_key(.Down)
	sc_key(.Down)
	ac_type(" ")
	testing.expect_value(t, ac_composer(), "")
	sc_key(.Enter)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-4","answers":["Tests"]}`)

	// 4. A typed answer ("Other"): the composer text answers the question.
	ac_push(peer, home, "r-5", AC_GMAIL, "")
	ac_type("Only the newsletters label")
	sc_key(.Enter)
	testing.expect_value(t, ac_composer(), "")
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-5","answers":["Only the newsletters label"]}`)

	// 5. Esc dismisses.
	ac_push(peer, home, "r-6", AC_GMAIL, "")
	sc_key(.Escape)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_dismiss","thread_id":"s-a","id":"r-6"}`)

	// 6. A tool approval: 1 Allow once, 2 Always, 3 Deny; Enter allows once.
	ac_push(peer, home, "", "", ac_bash(1))
	sc_shot("08-approval-dark")
	testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.Approval)
	ac_type("3")
	testing.expect_value(t, ac_composer(), "")
	testing.expect_value(t, ac_answers(peer), `{"op":"approval_decide","thread_id":"s-a","id":"ap-1","decision":"deny"}`)
	ac_push(peer, home, "", "", ac_bash(11))
	ac_type("x1") // with text in the composer digits are text
	testing.expect_value(t, ac_composer(), "x1")
	testing.expect_value(t, ac_answers(peer), "")
	field_clear(&g_app.composer_field)
	sc_settle(3)
	sc_key(.Enter)
	testing.expect_value(t, ac_answers(peer), `{"op":"approval_decide","thread_id":"s-a","id":"ap-11","decision":"allow"}`)

	// 7. Both at once: the approval nearest the composer owns the keys and alone shows numbers;
	// once it is answered, the question takes them.
	ac_push(peer, home, "r-7", AC_GMAIL, ac_bash(2))
	sc_shot("09-both-dark")
	testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.Approval)
	ac_type("1")
	testing.expect_value(t, ac_answers(peer), `{"op":"approval_decide","thread_id":"s-a","id":"ap-2","decision":"allow"}`)
	testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.Question)
	ac_type("3")
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-7","answers":["Deny"]}`)

	// 8. The chat reloads with the same card (daemon restart, reconnect): it can still be answered.
	ac_push(peer, home, "r-8", AC_GMAIL, "")
	ac_push(peer, home, "r-8", AC_GMAIL, "")
	ac_type("2")
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-8","answers":["Allow search only"]}`)

	// 9. Offline: the pick cannot be sent, so the card stays up to be answered again.
	ac_push(peer, home, "r-9", AC_GMAIL, "")
	online := g_app.client.fd
	g_app.client.fd = nil
	ac_type("1")
	ac_wait_advance()
	_, still := ask_ui_pending(&g_app)
	testing.expect(t, still != nil, "offline: the card stays")
	g_app.client.fd = online

	// Light theme.
	g_app.dark_mode = false
	ac_push(peer, home, "r-10", AC_GMAIL, "")
	sc_shot("10-single-light")
	ac_push(peer, home, "r-11", AC_CHECKS + "," + AC_WHEN, "")
	ac_type("2")
	sc_shot("11-multi-light")
	ac_push(peer, home, "r-12", AC_GMAIL, ac_bash(3))
	sc_shot("12-both-light")
	ac_push(peer, home, "", "", ac_bash(4))
	sc_shot("13-approval-light")

	g_app.dark_mode = true

	// 10. An outbound message waiting for approval (events): 1 Approve and send, 2 Edit, 3 Dismiss.
	ac_push(peer, home, "", "", "", AC_OUTBOUND)
	sc_shot("14-outbound-dark")
	testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.Outbound)
	ac_type("1")
	testing.expect_value(t, ac_composer(), "")
	testing.expect(t, strings.contains(ac_answers(peer), `"op":"events_approve_action","approval_id":"pa-1"`), "1 approves and sends")
	ac_push(peer, home, "r-13", AC_GMAIL, ac_bash(5), AC_OUTBOUND)
	sc_shot("15-all-three-dark")
	testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.Approval)
	ac_push(peer, home, "r-14", AC_GMAIL, "", AC_OUTBOUND)
	testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.Question) // the question before the outbound card
	ac_type("2")
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-14","answers":["Allow search only"]}`)

	// 11. The "/" menu over a waiting question: it owns arrows, Tab, Enter and Esc; digits typed
	// after "/" are text; with the composer empty again the card has its keys back.
	ac_push(peer, home, "r-15", AC_CHECKS, "")
	ac_type("/")
	req := ac_drain(peer)
	ac_cmds := ""
	for line in strings.split_lines_iterator(&req) {
		if !strings.contains(line, `"op":"commands_get"`) do continue
		ac_cmds = strings.concatenate({`{"ev":"commands"`, line[len(`{"op":"commands_get"`):len(line) - 1], `,"items":[{"name":"compact","desc":"Summarise the conversation"},{"name":"review","desc":"Review a pull request"}]}`, "\n"}, context.temp_allocator)
	}
	if testing.expect(t, len(ac_cmds) > 0, "the menu asks for the agent's commands") {
		posix.write(posix.FD(peer), raw_data(ac_cmds), uint(len(ac_cmds)))
		sc_settle(4)
		testing.expect(t, g_app.mention_popup.open, "the / menu opens over the card")
		testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.None)
		sc_shot("16-slash-over-card")
		sc_key(.Down)
		testing.expect_value(t, g_app.mention_popup.selected, 1)
		testing.expect_value(t, g_ask_ui.anim.highlight, -1) // the card's highlight did not move
		sc_key(.Escape)
		testing.expect(t, !g_app.mention_popup.open, "Esc closes the menu")
		_, still_up := ask_ui_pending(&g_app)
		testing.expect(t, still_up != nil, "and leaves the question up")
		ac_type("re")
		testing.expect(t, g_app.mention_popup.open)
		sc_key(.Tab)
		testing.expect_value(t, ac_composer(), "/review ")
		ac_type("1")
		testing.expect_value(t, ac_composer(), "/review 1") // text, not an option
		testing.expect_value(t, ac_answers(peer), "")
		field_clear(&g_app.composer_field)
		sc_settle(3)
		ac_type("2")
		sc_key(.Enter)
		testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-15","answers":["Tests"]}`)
	}

	// 12. Three questions. An answer typed on one shows again in the composer when you go back to it.
	ac_push(peer, home, "r-16", AC_GMAIL + "," + AC_CHECKS + "," + AC_WHEN, "")
	ac_type("Only the newsletters label")
	sc_key(.Enter)
	testing.expect_value(t, g_ask_ui.q_index, 1)
	testing.expect_value(t, ac_composer(), "")
	sc_key(.Left)
	testing.expect_value(t, g_ask_ui.q_index, 0)
	testing.expect_value(t, ac_composer(), "Only the newsletters label")
	sc_shot("17-back-shows-typed-answer")
	sc_key(.Enter) // unchanged: kept, and on to the next question
	testing.expect_value(t, g_ask_ui.q_index, 1)
	testing.expect_value(t, ac_composer(), "")
	ac_type("1")
	ac_type("3")
	sc_key(.Enter)
	testing.expect_value(t, g_ask_ui.q_index, 2)
	ac_type("Fri") // not sent: stays with this question
	ac_click(g_ask_ui.hit.back_r)
	testing.expect_value(t, g_ask_ui.q_index, 1)
	testing.expect_value(t, ac_composer(), "") // picked options, nothing typed
	testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.Question)
	sc_shot("18-back-keeps-picks")
	sc_key(.Left)
	testing.expect_value(t, g_ask_ui.q_index, 0)
	testing.expect_value(t, ac_composer(), "Only the newsletters label")
	sc_key(.Enter)
	sc_key(.Enter)
	testing.expect_value(t, g_ask_ui.q_index, 2)
	testing.expect_value(t, ac_composer(), "Fri") // what was typed here comes back, not yet an answer
	testing.expect_value(t, ac_answers(peer), "")
	ac_type("day")
	sc_key(.Enter)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-16","answers":["Only the newsletters label","Lint, Typecheck","Friday"]}`)
	testing.expect_value(t, ac_composer(), "")
	ac_back_keeps_answer(t, peer, home)
}

// A typed answer shown again: edited, replaced by a pick, cleared, and how it leaves with the card.
@(private = "file")
ac_back_keeps_answer :: proc(t: ^testing.T, peer: i32, home: string) {
	ac_push(peer, home, "r-17", AC_GMAIL + "," + AC_WHEN + "," + AC_CHECKS, "")
	ac_type("Only starred mail")
	sc_key(.Enter)
	ac_type("Next week")
	sc_key(.Enter)
	testing.expect_value(t, g_ask_ui.q_index, 2)
	ac_click(g_ask_ui.hit.back_r)
	testing.expect_value(t, ac_composer(), "Next week")
	for _ in 0 ..< 4 do sc_key(.Backspace)
	ac_type("month")
	sc_key(.Enter) // edited: replaces the answer
	testing.expect_value(t, g_ask_ui.q_index, 2)
	testing.expect_value(t, ac_composer(), "")
	// Back through all three with the button while the composer has text.
	ac_click(g_ask_ui.hit.back_r)
	testing.expect_value(t, ac_composer(), "Next month")
	sc_shot("19-back-edited-answer")
	ac_click(g_ask_ui.hit.back_r)
	testing.expect_value(t, g_ask_ui.q_index, 0)
	testing.expect_value(t, ac_composer(), "Only starred mail")
	// A pick replaces the typed answer and takes it out of the composer.
	ac_click(g_ask_ui.hit.opt_r[1])
	ac_wait_advance()
	testing.expect_value(t, g_ask_ui.q_index, 1)
	testing.expect_value(t, ac_composer(), "Next month") // this question's own answer, not the last one's
	// Emptied by hand: the answer is withdrawn, so it cannot be sent unseen.
	for _ in 0 ..< len("Next month") do sc_key(.Backspace)
	testing.expect_value(t, ask_keys_owner(&g_app), Ask_Keys_Owner.Question)
	sc_key(.Enter)
	testing.expect_value(t, g_ask_ui.q_index, 1)
	sc_shot("20-cleared-answer")
	ac_type("2")
	ac_wait_advance()
	testing.expect_value(t, g_ask_ui.q_index, 2)
	// Words typed next to a pick come back with it, and ⌘↵ sends both.
	ac_type("1")
	ac_type("Only lint")
	ac_click(g_ask_ui.hit.back_r)
	sc_key(.Enter)
	testing.expect_value(t, ac_composer(), "Only lint")
	sc_key(.Enter, MOD_CMD)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-17","answers":["Allow search only","Tomorrow","Lint, Only lint"]}`)
	testing.expect_value(t, ac_composer(), "")

	// Multiple choice: picks show again, and a typed answer comes back like any other.
	ac_push(peer, home, "r-18", AC_CHECKS + "," + AC_WHEN, "")
	ac_type("1")
	ac_type("4")
	sc_key(.Enter)
	sc_key(.Left)
	testing.expect_value(t, g_ask_ui.selected[0], u32(0b1001))
	testing.expect_value(t, ac_composer(), "")
	ac_type("Everything")
	sc_key(.Enter)
	sc_key(.Left)
	testing.expect_value(t, ac_composer(), "Everything")
	// Esc: the card and its text go.
	sc_key(.Escape)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_dismiss","thread_id":"s-a","id":"r-18"}`)
	testing.expect_value(t, ac_composer(), "")

	// An edited typed answer on a multiple-choice question: Next and ⌘↵ send what is in the box.
	ac_push(peer, home, "r-18b", AC_CHECKS + "," + AC_CHECKS + "," + AC_WHEN, "")
	ac_type("Everything")
	sc_key(.Enter)
	ac_type("Only tests")
	sc_key(.Enter)
	ac_click(g_ask_ui.hit.back_r)
	ac_type(" and lint")
	ac_click(g_ask_ui.hit.submit_r)
	testing.expect_value(t, g_ask_ui.q_index, 2)
	ac_click(g_ask_ui.hit.back_r)
	testing.expect_value(t, ac_composer(), "Only tests and lint")
	ac_click(g_ask_ui.hit.back_r)
	ac_type(" but lint")
	sc_key(.Enter, MOD_CMD)
	testing.expect_value(t, ac_composer(), "Only tests and lint")
	sc_key(.Enter, MOD_CMD)
	ac_type("2")
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-18b","answers":["Everything but lint","Only tests and lint","Tomorrow"]}`)

	// Keyboard only: Left from the start of the card's text goes back; a held Left stops at the start.
	ac_push(peer, home, "r-18c", AC_GMAIL + "," + AC_WHEN + "," + AC_CHECKS, "")
	ac_type("Starred")
	sc_key(.Enter)
	ac_type("Next week")
	sc_key(.Enter)
	sc_key(.Left)
	testing.expect_value(t, ac_composer(), "Next week")
	for _ in 0 ..< 20 do sc_frame(Event{kind = .Key_Down, key = .Left, phase = KEY_PHASE_HELD | KEY_PHASE_REPEAT})
	sc_settle(3)
	testing.expect_value(t, g_ask_ui.q_index, 1)
	testing.expect_value(t, field_cursor(&g_app.composer_field), 0)
	sc_key(.Left)
	testing.expect_value(t, g_ask_ui.q_index, 0)
	testing.expect_value(t, ac_composer(), "Starred")
	sc_key(.Escape)
	_ = ac_answers(peer)

	// Offline, the last typed answer cannot be sent: the card stays with the words in the box.
	ac_push(peer, home, "r-18d", AC_GMAIL, "")
	online := g_app.client.fd
	g_app.client.fd = nil
	ac_type("Starred")
	sc_key(.Enter)
	g_app.client.fd = online
	_, offline := ask_ui_pending(&g_app)
	testing.expect(t, offline != nil, "offline: the card stays")
	testing.expect_value(t, ac_composer(), "Starred")
	sc_key(.Enter)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-18d","answers":["Starred"]}`)
	testing.expect_value(t, ac_composer(), "")

	// The dismiss button.
	ac_push(peer, home, "r-19", AC_GMAIL + "," + AC_WHEN, "")
	ac_type("Starred")
	sc_key(.Enter)
	sc_key(.Left)
	ac_click(g_ask_ui.hit.dismiss_r)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_dismiss","thread_id":"s-a","id":"r-19"}`)
	testing.expect_value(t, ac_composer(), "")

	// The question goes away without the app (withdrawn, answered on the phone, the turn stopped).
	ac_push(peer, home, "r-20", AC_GMAIL + "," + AC_WHEN, "")
	ac_type("Starred")
	sc_key(.Enter)
	sc_key(.Left)
	ac_push(peer, home, "", "", "")
	testing.expect_value(t, ac_composer(), "")
	// Or another question takes its place.
	ac_push(peer, home, "r-21", AC_GMAIL + "," + AC_WHEN, "")
	ac_type("Starred")
	sc_key(.Enter)
	sc_key(.Left)
	ac_push(peer, home, "r-22", AC_GMAIL, "")
	testing.expect_value(t, ac_composer(), "")
	testing.expect_value(t, g_ask_ui.q_index, 0)
	sc_key(.Escape)
	_ = ac_answers(peer)

	// Another chat and back: the text is not that chat's draft, and comes back with the card.
	ac_push(peer, home, "r-23", AC_GMAIL + "," + AC_WHEN, "", other = true)
	ac_type("Starred")
	sc_key(.Enter)
	sc_key(.Left)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-b"))
	sc_settle(3)
	testing.expect_value(t, app_active_thread_id(&g_app), "s-b")
	testing.expect_value(t, ac_composer(), "")
	testing.expect_value(t, thread_draft_preview(&g_app, td_key_make("s-a")), "")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(3)
	testing.expect_value(t, g_ask_ui.q_index, 0)
	testing.expect_value(t, ac_composer(), "Starred")
	ac_type("!") // edits come back too
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-b"))
	sc_settle(3)
	testing.expect_value(t, thread_draft_preview(&g_app, td_key_make("s-a")), "")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(3)
	testing.expect_value(t, ac_composer(), "Starred!")
	sc_key(.Enter)
	ac_type("1")
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-23","answers":["Starred!","Today"]}`)
	// Answered elsewhere while another chat is shown: nothing is left behind.
	ac_push(peer, home, "r-24", AC_GMAIL + "," + AC_WHEN, "", other = true)
	ac_type("Starred")
	sc_key(.Enter)
	sc_key(.Left)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-b"))
	sc_settle(3)
	ac_push(peer, home, "", "", "", other = true)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(3)
	testing.expect_value(t, ac_composer(), "")

	// Text in the composer before the card came is the person's: picks and answers leave it.
	ac_type("Also check spam")
	ac_push(peer, home, "r-25", AC_GMAIL + "," + AC_WHEN, "")
	ac_click(g_ask_ui.hit.opt_r[0])
	ac_wait_advance()
	testing.expect_value(t, g_ask_ui.q_index, 1)
	testing.expect_value(t, ac_composer(), "Also check spam")
	for _ in 0 ..< 20 do sc_key(.Left) // not the card's text: Left stays in it
	testing.expect_value(t, g_ask_ui.q_index, 1)
	ac_click(g_ask_ui.hit.back_r)
	testing.expect_value(t, ac_composer(), "Also check spam")
	ac_click(g_ask_ui.hit.opt_r[0])
	ac_wait_advance()
	ac_click(g_ask_ui.hit.opt_r[0])
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-25","answers":["Allow all reads (Recommended)","Today"]}`)
	testing.expect_value(t, ac_composer(), "Also check spam")
	field_clear(&g_app.composer_field)
	sc_settle(3)

	// A pasted image stays scoped to the question it was attached for, with its words.
	img := fmt.aprintf("%s/../../docs/images/status-diagnostics.png", #directory)
	defer delete(img)
	ac_push(peer, home, "r-26", AC_GMAIL + "," + AC_WHEN, "")
	ac_type("Starred")
	sc_key(.Enter)
	ac_type("See ")
	testing.expect(t, composer_add_attachment(&g_app, img))
	sc_settle(3)
	raw := strings.clone(ac_composer()) // a frame frees temp memory
	defer delete(raw)
	ac_click(g_ask_ui.hit.back_r)
	testing.expect_value(t, g_ask_ui.q_index, 0)
	testing.expect_value(t, ac_composer(), "Starred")
	testing.expect_value(t, len(g_app.composer_attachments), 0)
	sc_key(.Enter)
	testing.expect_value(t, g_ask_ui.q_index, 1)
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	testing.expect_value(t, g_app.composer_attachments[0], img)
	testing.expect(t, strings.has_prefix(ac_composer(), "See "), "words came back with the image")
	composer_clear_attachments(&g_app)
	field_clear(&g_app.composer_field)
	sc_key(.Escape)
	_ = ac_answers(peer)
	ac_words_are_kept(t, peer, home)
}

// Words in the box are never dropped: sent with the picks, carried to the question they were typed
// for, or left in the composer.
@(private = "file")
ac_words_are_kept :: proc(t: ^testing.T, peer: i32, home: string) {
	// Multiple choice, ticks and words: Next sends both, and going back shows both.
	ac_push(peer, home, "r-30", AC_CHECKS + "," + AC_WHEN, "")
	ac_type("1")
	ac_type("also e2e")
	ac_click(g_ask_ui.hit.submit_r)
	testing.expect_value(t, g_ask_ui.q_index, 1)
	testing.expect_value(t, ac_composer(), "")
	ac_click(g_ask_ui.hit.back_r)
	testing.expect_value(t, ac_composer(), "Lint, also e2e")
	ac_click(g_ask_ui.hit.submit_r)
	ac_type("1")
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-30","answers":["Lint, also e2e","Today"]}`)
	testing.expect_value(t, ac_composer(), "")

	// Words and no tick: Next sends them. Ticking more keeps unsent words in the box.
	ac_push(peer, home, "r-31", AC_CHECKS + "," + AC_CHECKS, "")
	ac_type("Only smoke tests")
	ac_click(g_ask_ui.hit.submit_r)
	testing.expect_value(t, g_ask_ui.q_index, 1)
	ac_type("also e2e")
	ac_click(g_ask_ui.hit.back_r)
	sc_key(.Enter)
	testing.expect_value(t, ac_composer(), "also e2e")
	ac_click(g_ask_ui.hit.opt_r[0])
	testing.expect_value(t, ac_composer(), "also e2e")
	// Offline the whole answer stays in the box.
	online := g_app.client.fd
	g_app.client.fd = nil
	sc_key(.Enter, MOD_CMD)
	g_app.client.fd = online
	testing.expect_value(t, ac_composer(), "Lint, also e2e")
	sc_key(.Enter, MOD_CMD)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-31","answers":["Only smoke tests","Lint, also e2e"]}`)
	testing.expect_value(t, ac_composer(), "")

	// Typed right after a pick, before the card moves on: it is the next question's.
	ac_push(peer, home, "r-32", AC_GMAIL + "," + AC_WHEN, "")
	ac_type("1")
	ac_type("Fr")
	testing.expect_value(t, g_ask_ui.q_index, 0)
	ac_wait_advance()
	testing.expect_value(t, g_ask_ui.q_index, 1)
	ac_type("iday")
	testing.expect_value(t, ac_composer(), "Friday")
	// And after what that question already has.
	ac_click(g_ask_ui.hit.back_r)
	ac_type("1")
	ac_type("!")
	ac_wait_advance()
	testing.expect_value(t, ac_composer(), "Friday!")
	sc_key(.Enter)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-32","answers":["Allow all reads (Recommended)","Friday!"]}`)

	// Words passed over for a pick were not sent: they are in the composer again after the card.
	ac_push(peer, home, "r-33", AC_GMAIL + "," + AC_WHEN, "")
	ac_type("Ask Ana first")
	ac_click(g_ask_ui.hit.opt_r[0])
	ac_wait_advance()
	testing.expect_value(t, ac_composer(), "")
	ac_type("1")
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-33","answers":["Allow all reads (Recommended)","Today"]}`)
	testing.expect_value(t, ac_composer(), "Ask Ana first")
	field_clear(&g_app.composer_field)

	// A queued message opened for editing is out of the queue: the card never moves or deletes it.
	ac_push(peer, home, "r-34", AC_GMAIL + "," + AC_WHEN, "")
	ac_type("Starred")
	sc_key(.Enter)
	sc_key(.Left)
	live := app_active_store_thread(&g_app)
	append(&live.queued, Queued_Message{id = strings.clone("q-1"), prompt = strings.clone("Rename the branch")})
	testing.expect(t, edit_queued_message_in_composer(&g_app, "s-a", 0))
	sc_settle(3)
	testing.expect_value(t, ac_composer(), "Rename the branch")
	ac_click(g_ask_ui.hit.opt_r[0])
	ac_wait_advance()
	testing.expect_value(t, g_ask_ui.q_index, 1)
	testing.expect_value(t, ac_composer(), "Rename the branch")
	ac_click(g_ask_ui.hit.opt_r[0])
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-34","answers":["Allow all reads (Recommended)","Today"]}`)
	testing.expect_value(t, ac_composer(), "Rename the branch")
	field_clear(&g_app.composer_field)

	// A tool approval takes the composer: the typed answer is not its deny note, and comes back after.
	ac_push(peer, home, "r-35", AC_GMAIL + "," + AC_WHEN, "")
	ac_type("Starred")
	sc_key(.Enter)
	sc_key(.Left)
	ac_type("!")
	ac_push(peer, home, "r-35", AC_GMAIL + "," + AC_WHEN, ac_bash(35))
	testing.expect_value(t, ac_composer(), "")
	ac_type("Use pnpm")
	sc_key(.Enter)
	testing.expect_value(t, ac_answers(peer), `{"op":"approval_decide","thread_id":"s-a","id":"ap-35","decision":"deny","note":"Use pnpm"}`)
	testing.expect_value(t, ac_composer(), "Starred!")
	sc_key(.Enter)
	ac_type("1")
	ac_wait_advance()
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"r-35","answers":["Starred!","Today"]}`)
	testing.expect_value(t, ac_composer(), "")
}

@(private = "file")
ac_click :: proc(r: Rect) {
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(3)
}
