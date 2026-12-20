package diri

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
	msg_edit_begin(app, "t-edit", 0, "Fix the login test and the logout test")
	_ = ac_drain(peer)

	st.running = true
	submit_prompt(app, field_str(&app.composer_field))
	testing.expect_value(t, ac_drain(peer), "")
	testing.expect_value(t, field_str(&app.composer_field), "Fix the login test and the logout test")
	testing.expect_value(t, g_msg_act.edit_mi, 0)

	st.running = false
	// The edit goes out with the message's own attachments: a file added to it is named by its path.
	FILE :: #directory + "main.odin"
	defer delete(app.composer_attachments)
	defer composer_clear_attachments(app)
	_ = field_append_text(&app.composer_field, " as in ", true)
	testing.expect(t, composer_add_attachment(app, FILE))
	submit_prompt(app, field_str(&app.composer_field))
	sent := ac_drain(peer)
	testing.expect(t, strings.contains(sent, "main.odin") && !strings.contains(sent, "[File 1]"), sent)
	testing.expectf(t, strings.contains(sent, "Fix the login test and the logout test"), "sent: %s", sent)
	testing.expect(t, !strings.contains(sent, "an older draft"))
	testing.expect_value(t, g_msg_act.edit_mi, -1)
}
