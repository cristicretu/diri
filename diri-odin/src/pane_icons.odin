package diri

import "core:testing"

// One glyph per session, chosen from that session's own kind. Split pills and the mini tab
// preview draw several sessions side by side, so each pane must resolve its own icon: a note
// beside a Claude chat shows the note glyph, never the chat's provider logo.
Pane_Icon_Kind :: enum u8 {
	Chat,     // chat whose model is not known yet
	Provider, // chat with a known model, or a terminal running a recognised agent CLI
	Terminal, // plain terminal: program icon or terminal glyph (terminal_names.odin)
	Note,
	Browser,  // favicon, else globe (favicons.odin)
	Diff,
	Plugin,
}

pane_icon_for :: proc(app: ^App_State, idx: int) -> (kind: Pane_Icon_Kind, logo: i32) {
	if idx < 0 || idx >= app.agent_count do return .Chat, -1
	a := &app.agents[idx]
	switch a.kind {
	case .Note:
		return .Note, -1
	case .Browser:
		return .Browser, -1
	case .Diff:
		return .Diff, -1
	case .Plugin:
		return .Plugin, -1
	case .Terminal:
		if lid := tui_agent_logo_id(a.term_agent); lid >= 0 do return .Provider, lid
		return .Terminal, -1
	case .Chat:
		if st := app_store_thread_for_agent(app, idx); st != nil && len(st.model_id) > 0 {
			return .Provider, model_spec_by_id(st.model_id).logo_id
		}
		return .Chat, -1
	}
	return .Chat, -1
}

draw_pane_icon :: proc(dl: ^Draw_List, app: ^App_State, idx: int, cx, cy, size: f32, emph: bool, th: ^Theme) {
	kind, lid := pane_icon_for(app, idx)
	col := emph ? th.text : th.text_muted
	switch kind {
	case .Provider:
		draw_agent_logo(dl, lid, cx, cy, size - 0.5, agent_logo_tint(lid, th))
	case .Terminal:
		term_row_draw_icon(dl, app, idx, cx, cy, col, 1.0, th)
	case .Note:
		draw_notes_icon(dl, cx, cy, col, size)
	case .Browser:
		draw_browser_agent_icon(dl, app, &app.agents[idx], cx, cy, emph ? th.text : th.status_active, size)
	case .Diff:
		draw_ui_icon(dl, .Git_Branch_02, cx, cy, size, col)
	case .Plugin:
		draw_ui_icon(dl, plugin_ui_icon(plugin_agent_id_str(&app.agents[idx])), cx, cy, size, col)
	case .Chat:
		draw_ui_icon(dl, .Message_Chat_Circle, cx, cy, size, col)
	}
}

@(test)
test_pane_icon_each_kind_uses_its_own_icon :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.agent_count = 7
	kinds := [7]Session_Kind{.Chat, .Note, .Terminal, .Terminal, .Browser, .Diff, .Plugin}
	for k, i in kinds {
		app.agents[i] = Agent_Thread{kind = k, id_len = 2, term_slot = -1, browser_slot = -1, note_slot = -1}
		app.agents[i].id_buf[0] = 't'
		app.agents[i].id_buf[1] = u8('0' + i)
	}
	app.agents[3].term_agent = .Codex
	// The split from the report: a Claude chat (left) beside a note (right).
	app.client.has_state = true
	append(&app.client.state.threads, Store_Thread{id = "t0", model_id = "claude-opus-5-5"})
	defer delete(app.client.state.threads)
	app.splits[0] = Split_Tab{active = true, pane_count = 2}
	app.splits[0].panes[0] = 0
	app.splits[0].panes[1] = 1

	k, lid := pane_icon_for(app, 0)
	testing.expect_value(t, k, Pane_Icon_Kind.Provider)
	testing.expect_value(t, lid, model_spec_by_id("claude-opus-5-5").logo_id)

	k, lid = pane_icon_for(app, 1)
	testing.expect_value(t, k, Pane_Icon_Kind.Note) // never the chat's logo
	testing.expect_value(t, lid, -1)

	k, _ = pane_icon_for(app, 2)
	testing.expect_value(t, k, Pane_Icon_Kind.Terminal)

	k, lid = pane_icon_for(app, 3)
	testing.expect_value(t, k, Pane_Icon_Kind.Provider)
	testing.expect_value(t, lid, tui_agent_logo_id(.Codex))

	k, _ = pane_icon_for(app, 4)
	testing.expect_value(t, k, Pane_Icon_Kind.Browser)

	k, _ = pane_icon_for(app, 5)
	testing.expect_value(t, k, Pane_Icon_Kind.Diff)

	k, _ = pane_icon_for(app, 6)
	testing.expect_value(t, k, Pane_Icon_Kind.Plugin)

	// A chat with no known model gets the plain chat glyph, not the default model's logo.
	clear(&app.client.state.threads)
	k, _ = pane_icon_for(app, 0)
	testing.expect_value(t, k, Pane_Icon_Kind.Chat)
}
