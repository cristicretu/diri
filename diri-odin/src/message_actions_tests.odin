package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
sel_bar_app :: proc() -> ^App_State {
	app := new(App_State)
	app.words_sel = Words_Selection{active = true, ax = 10, ay = 10, fx = 120, fy = 10}
	return app
}

@(private = "file")
text_ev :: proc(c: u8, mods: u32 = 0) -> Event {
	ev := Event{kind = .Text, mods = mods, text_len = 1}
	ev.text[0] = c
	return ev
}

@(test)
test_sel_bar_escape_clears_selection :: proc(t: ^testing.T) {
	app := sel_bar_app()
	defer free(app)
	testing.expect(t, msg_sel_bar_key(app, Event{kind = .Key_Down, key = .Escape}), "Esc is taken")
	testing.expect(t, !app.words_sel.active, "selection cleared")
	testing.expect(t, !msg_sel_bar_key(app, Event{kind = .Key_Down, key = .Escape}), "no selection: Esc passes on")
}

@(test)
test_sel_bar_other_text_drops_selection :: proc(t: ^testing.T) {
	app := sel_bar_app()
	defer free(app)
	testing.expect(t, !msg_sel_bar_key(app, text_ev('x')), "other letters reach the composer")
	testing.expect(t, !app.words_sel.active, "and drop the selection")
	testing.expect(t, !msg_sel_bar_key(app, text_ev('c')), "so a later c is text")
}

@(test)
test_sel_bar_ignores_modified_and_hidden :: proc(t: ^testing.T) {
	app := sel_bar_app()
	defer free(app)
	testing.expect(t, !msg_sel_bar_key(app, text_ev('c', MOD_CMD)), "⌘C is not the bar's C")
	testing.expect(t, app.words_sel.active, "selection kept")
	app.words_sel.dragging = true
	testing.expect(t, !msg_sel_bar_key(app, text_ev('q')), "mid-drag the bar is hidden")
	testing.expect(t, !msg_sel_bar_key(app, Event{kind = .Key_Down, key = .Escape}), "Esc too")
}

// A schedule, the phone or another agent can start the session while a sent message is being edited.
// Return must neither send the older draft in its place nor lose the edit.
@(test)
test_msg_edit_waits_for_a_running_turn :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	app := new(App_State)
	defer free(app)
	defer thread_drafts_destroy(app)
	peer := ac_connect(&app.client)
	defer ac_disconnect(&app.client, peer)
	defer g_msg_act.edit_mi = -1

	app.client.has_state = true
	append(&app.client.state.threads, Store_Thread{id = "t-edit", model_id = "claude-opus-5-5"})
	st := &app.client.state.threads[0]
	append(&st.messages,
		Store_Message{from_user = true, text = "Fix the login test"},
		Store_Message{text = "Fixed."},
	)
	defer {
		delete(st.messages)
		delete(app.client.state.threads)
	}
	app.agent_count = 1
	app.agents[0] = Agent_Thread{group = -1, id_len = 6}
	copy(app.agents[0].id_buf[:], "t-edit")
	app.prev_active_agent, app.new_chat_group, app.split_vis.resizing_div = -1, -1, -1
	app_set_active_thread_id(app, "t-edit")
	thread_draft_bind(app)

	_ = field_append_text(&app.composer_field, "an older draft", true)
	msg_edit_begin(app, "t-edit", 0, "Fix the login test and the logout test", nil)
	_ = ac_drain(peer)

	st.running = true
	submit_prompt(app, field_str(&app.composer_field))
	testing.expect_value(t, ac_drain(peer), "")
	testing.expect_value(t, field_str(&app.composer_field), "Fix the login test and the logout test")
	testing.expect_value(t, g_msg_act.edit_mi, 0)

	st.running = false
	// A file added to the edit goes out with it.
	FILE :: #directory + "main.odin"
	defer delete(app.composer_attachments)
	defer composer_clear_attachments(app)
	_ = field_append_text(&app.composer_field, " as in ", true)
	testing.expect(t, composer_add_attachment(app, FILE))
	submit_prompt(app, field_str(&app.composer_field))
	sent := ac_drain(peer)
	testing.expect(t, strings.contains(sent, "main.odin\"]") && strings.contains(sent, "as in [File 1]"), sent)
	testing.expectf(t, strings.contains(sent, "Fix the login test and the logout test"), "sent: %s", sent)
	testing.expect(t, !strings.contains(sent, "an older draft"))
	testing.expect_value(t, g_msg_act.edit_mi, -1)
}

// The box holds a sent message's pictures while it is edited: they can go and others can come, and the
// draft that was there keeps its own.
@(test)
test_msg_edit_has_the_messages_pictures :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	pics: [4]string
	for &p, i in pics {
		p = fmt.tprintf("%s/diri-edit-%d-%d.png", os.get_env("TMPDIR", context.temp_allocator), os.get_pid(), i)
		testing.expect(t, os.write_entire_file(p, []u8{0x89, 'P', 'N', 'G'}) == nil)
	}
	defer for p in pics do os.remove(p)

	app := &g_app
	box_empty :: proc() {
		field_clear(&g_app.composer_field)
		composer_clear_attachments(&g_app)
		composer_quotes_clear()
		composer_paste_clear()
	}
	box_empty()
	defer box_empty()
	saved, had := app.client.state, app.client.has_state
	active, count, agent := app.active_agent, app.agent_count, app.agents[0]
	tid := strings.clone(app_active_thread_id(app), context.temp_allocator)
	peer := ac_connect(&app.client)
	defer {
		ac_disconnect(&app.client, peer)
		app.client.state, app.client.has_state = saved, had
		app.active_agent, app.agent_count, app.agents[0] = active, count, agent
		app_set_active_thread_id(app, tid)
		g_msg_act.edit_mi = -1
	}
	app.client.state, app.client.has_state = {}, true
	SENT :: "Make [Image 1] look like [Image 2]"
	m := Store_Message{from_user = true, text = SENT, att_refs = ATT_REFS_LATEST}
	append(&m.attachments, pics[0], pics[1])
	th := Store_Thread{id = "t-pics"}
	append(&th.messages, m)
	append(&app.client.state.threads, th)
	defer {delete(m.attachments); delete(th.messages); delete(app.client.state.threads)}
	app.agents[0] = {data = Chat_Data{}}
	app.agents[0].id_len = copy(app.agents[0].id_buf[:], "t-pics")
	app.agent_count, app.active_agent = 1, 0
	app_set_active_thread_id(app, "t-pics")

	out :: proc() -> string {
		composer_inline_sync(&g_app)
		return composer_inline_export(&g_app, field_str(&g_app.composer_field))
	}
	// A draft with a picture of its own.
	_ = field_append_text(&app.composer_field, "see ", true)
	testing.expect(t, composer_add_attachment(app, pics[3]))

	msg_actions_run(app, .Edit, 0)
	testing.expect_value(t, out(), SENT)
	if testing.expect_value(t, len(app.composer_attachments), 2) {
		testing.expect_value(t, app.composer_attachments[0], pics[0])
		testing.expect_value(t, app.composer_attachments[1], pics[1])
	}
	msg_edit_cancel(app)
	testing.expect_value(t, out(), "see [Image 1]")
	if testing.expect_value(t, len(app.composer_attachments), 1) do testing.expect_value(t, app.composer_attachments[0], pics[3])

	// One goes, another comes.
	msg_actions_run(app, .Edit, 0)
	composer_remove_attachment(app, 0)
	testing.expect_value(t, out(), "Make look like [Image 1]")
	_ = field_append_text(&app.composer_field, " and ", true)
	testing.expect(t, composer_add_attachment(app, pics[2]))
	_ = ac_drain(peer)
	submit_prompt(app, field_str(&app.composer_field))
	sent := ac_drain(peer)
	testing.expectf(t, strings.contains(sent, "Make look like [Image 1] and [Image 2]"), "sent: %s", sent)
	testing.expectf(t, strings.contains(sent, fmt.tprintf(`"attachments":["%s","%s"]`, pics[1], pics[2])), "sent: %s", sent)
	testing.expect(t, strings.contains(sent, `"mode":"rewind"`), sent)
	testing.expect_value(t, out(), "see [Image 1]")

	// Pictures and no words is still an edit, not a new message.
	msg_edit_begin(app, "t-pics", 0, "", pics[:1])
	_ = ac_drain(peer)
	submit_prompt(app, field_str(&app.composer_field))
	sent = ac_drain(peer)
	testing.expect(t, strings.contains(sent, `"mode":"rewind"`) && strings.contains(sent, pics[0]), sent)
	testing.expect_value(t, g_msg_act.edit_mi, -1)

	// Forked from: the prompt waits in the new chat with its pictures.
	msg_actions_run(app, .Fork, 0)
	fork := strings.clone(string(g_msg_act.pend_tid[:g_msg_act.pend_tid_len]), context.temp_allocator)
	append(&app.client.state.threads, Store_Thread{id = fork})
	was_second := app.agents[1]
	defer app.agents[1] = was_second
	app.agents[1] = {data = Chat_Data{}}
	app.agents[1].id_len = copy(app.agents[1].id_buf[:], fork)
	app.agent_count = 2
	_ = msg_actions_tick(app, 0.016)
	testing.expect_value(t, g_msg_act.pend_tid_len, 0)
	testing.expect_value(t, out(), SENT)
	if testing.expect_value(t, len(app.composer_attachments), 2) do testing.expect_value(t, app.composer_attachments[1], pics[1])
}
