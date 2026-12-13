package diri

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
