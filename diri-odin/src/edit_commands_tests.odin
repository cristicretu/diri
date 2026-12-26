package diri

import "core:encoding/base64"
import "core:strings"
import "core:sync"
import "core:testing"

// Every pasteboard call in these tests goes to a private, uniquely named NSPasteboard
// (diri_os_clipboard_use_private), never the user's general pasteboard.

@(private = "file")
type_into :: proc(app: ^App_State, f: ^Text_Field, s: string, t: f64) {
	app.elapsed_sec = t
	edit_observe_event(app, Event{kind = .Text}, {})
	e := Event{kind = .Text}
	copy(e.text[:], s)
	e.text_len = i32(len(s))
	_ = field_handle_event(f, e)
}

@(private = "file")
clip :: proc() -> string {
	buf: [4096]u8
	n := diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf)))
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

@(private = "file")
clip_set :: proc(s: string) {
	diri_os_clipboard_set(raw_data(s), i32(len(s)))
}

@(test)
test_edit_cmd_from_key :: proc(t: ^testing.T) {
	testing.expect_value(t, edit_cmd_from_key(.C, MOD_CMD), Edit_Cmd.Copy)
	testing.expect_value(t, edit_cmd_from_key(.X, MOD_CMD), Edit_Cmd.Cut)
	testing.expect_value(t, edit_cmd_from_key(.V, MOD_CMD), Edit_Cmd.Paste)
	testing.expect_value(t, edit_cmd_from_key(.V, MOD_CMD | MOD_SHIFT), Edit_Cmd.Paste_Inline)
	testing.expect_value(t, edit_cmd_from_key(.A, MOD_CMD), Edit_Cmd.Select_All)
	testing.expect_value(t, edit_cmd_from_key(.Z, MOD_CMD), Edit_Cmd.Undo)
	testing.expect_value(t, edit_cmd_from_key(.Z, MOD_CMD | MOD_SHIFT), Edit_Cmd.Redo)
	// Ctrl+C is SIGINT for the terminal, ⌥⌘C is not copy, plain C is typing.
	testing.expect_value(t, edit_cmd_from_key(.C, MOD_CTRL), Edit_Cmd.None)
	testing.expect_value(t, edit_cmd_from_key(.C, MOD_CMD | MOD_ALT), Edit_Cmd.None)
	testing.expect_value(t, edit_cmd_from_key(.C, 0), Edit_Cmd.None)
	testing.expect_value(t, edit_cmd_from_key(.K, MOD_CMD), Edit_Cmd.None)
}

@(test)
test_edit_route_surface :: proc(t: ^testing.T) {
	base := Edit_Focus_Facts{focused_id = ID_COMPOSER_INPUT}
	testing.expect_value(t, edit_route_surface(base), Edit_Surface.Composer)

	pal := base
	pal.overlay_count = 1
	pal.cmd_menu_open = true
	pal.focused_id = ID_CMD_INPUT
	testing.expect_value(t, edit_route_surface(pal), Edit_Surface.Cmd_Palette)

	mode := base
	mode.overlay_count = 1
	mode.mode_menu_open = true
	testing.expect_value(t, edit_route_surface(mode), Edit_Surface.Model_Line)

	smod := base
	smod.sched_page = true
	smod.sched_model_open = true
	testing.expect_value(t, edit_route_surface(smod), Edit_Surface.Model_Picker)

	tfp := base
	tfp.overlay_count = 1
	tfp.focused_id = ID_TERM_FONT_FILTER
	testing.expect_value(t, edit_route_surface(tfp), Edit_Surface.Term_Font_Filter)

	settings := base
	settings.overlay_count = 1
	testing.expect_value(t, edit_route_surface(settings), Edit_Surface.None)

	term := base
	term.is_term = true
	testing.expect_value(t, edit_route_surface(term), Edit_Surface.Terminal)
	term.overlay_count = 1
	term.cmd_menu_open = true
	term.focused_id = ID_CMD_INPUT
	testing.expect_value(t, edit_route_surface(term), Edit_Surface.Cmd_Palette) // palette over a terminal

	note := base
	note.is_note = true
	testing.expect_value(t, edit_route_surface(note), Edit_Surface.Note)

	br := base
	br.is_browser = true
	testing.expect_value(t, edit_route_surface(br), Edit_Surface.Browser_Page)
	br.browser_editing_url = true
	testing.expect_value(t, edit_route_surface(br), Edit_Surface.Browser_URL)

	appr := base
	appr.approval_editing = true
	testing.expect_value(t, edit_route_surface(appr), Edit_Surface.Approval_Edit)
}

@(test)
test_key_equivalent_route :: proc(t: ^testing.T) {
	// Diri-wide shortcuts always reach the app, even with a web page focused.
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Num_1), MOD_CMD, '1', false), 1)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Num_1), MOD_CMD, '1', true), 1)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.W), MOD_CMD, 'w', false), 1)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.W), MOD_CMD, 'w', true), 1)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.W), MOD_CMD | MOD_SHIFT, 'w', true), 1)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.W), 0, 'w', true), 0)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Equal), MOD_CMD, '=', true), 1)
	// ⌘↑/⌘↓ and ⌘⌥↑/⌘⌥↓ switch sessions, even from a web page.
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Down), MOD_CMD, 0, true), 1)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Up), MOD_CMD | MOD_ALT, 0, true), 1)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Down), MOD_CMD | MOD_ALT, 0, false), 1)
	// ⌘. brings the active sessions up, and is not left to macOS as Cancel. On Dvorak that key pastes.
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Period), MOD_CMD, '.', false), 1)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Period), MOD_CMD, '.', true), 1)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Period), MOD_CMD, 'v', false), 0)
	// ⌘←/⌘⌫/⌘↩ edit Diri's own fields, but belong to the page when it has focus.
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Left), MOD_CMD, 0, false), 1)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Left), MOD_CMD, 0, true), 0)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Backspace), MOD_CMD, 0, true), 0)
	// ⌘C/⌘V/⌘X/⌘A/⌘Z are never intercepted: the Edit menu sends them to the first responder.
	for k in ([]Key_Code{.C, .V, .X, .A, .Z}) {
		testing.expect_value(t, diri_key_equivalent_route(i32(k), MOD_CMD, 0, false), 0)
		testing.expect_value(t, diri_key_equivalent_route(i32(k), MOD_CMD, 0, true), 0)
	}
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Left), 0, 0, false), 0)
}

@(test)
test_osc52_large_payload_reaches_clipboard :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	for i in 0 ..< 400 do strings.write_string(&sb, "line of copied text\n")
	text := strings.to_string(sb) // 8 000 bytes: far beyond the 2 KiB OSC buffer once base64-encoded
	enc, _ := base64.encode(transmute([]u8)text, allocator = context.temp_allocator)

	// Exercise the accumulator directly (term_feed would also write the clipboard).
	term_osc_reset(ts)
	for b in transmute([]u8)strings.concatenate({"52;c;", enc}, context.temp_allocator) do term_osc_push_byte(ts, b)
	payload := term_osc_payload(ts)
	testing.expect_value(t, len(payload), len(enc) + 5)
	testing.expect(t, strings.has_suffix(payload, enc[len(enc) - 16:]), "payload tail survives")

	// Other OSCs keep the fixed buffer and truncate as before.
	term_osc_reset(ts)
	for _ in 0 ..< 5000 do term_osc_push_byte(ts, 'x')
	testing.expect_value(t, len(term_osc_payload(ts)), len(ts.osc_buf) - 1)
}

// Held while the private pasteboard is on: turned off early, a copy would land on the person's own.
g_clip_test_mu: sync.Mutex

// One test owns g_edit so nothing races on it.
@(test)
test_edit_commands_fields_terminal_and_undo :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_clip_test_mu)
	defer sync.mutex_unlock(&g_clip_test_mu)
	diri_os_clipboard_use_private(true)
	defer diri_os_clipboard_use_private(false)
	defer edit_history_reset_all()
	edit_history_reset_all()

	app := new(App_State)
	defer free(app)
	app.active_agent = -1
	app.beh.focused_id = ID_COMPOSER_INPUT
	f := &app.composer_field

	// Composer: type, select all, copy, paste back.
	type_into(app, f, "hello world", 1.0)
	testing.expect(t, edit_dispatch(app, .Select_All, {}).handled)
	testing.expect(t, edit_dispatch(app, .Copy, {}).handled)
	testing.expect_value(t, clip(), "hello world")
	_ = field_handle_event(f, Event{kind = .Key_Down, key = .Right})
	testing.expect(t, edit_dispatch(app, .Paste, {}).handled)
	testing.expect_value(t, field_str(f), "hello worldhello world")

	// Undo removes the paste; a second undo removes the typing run; redo walks forward.
	app.elapsed_sec = 2.0
	testing.expect(t, edit_dispatch(app, .Undo, {}).handled)
	testing.expect_value(t, field_str(f), "hello world")
	testing.expect(t, edit_dispatch(app, .Undo, {}).handled)
	testing.expect_value(t, field_str(f), "")
	testing.expect(t, edit_dispatch(app, .Redo, {}).handled)
	testing.expect_value(t, field_str(f), "hello world")

	// Cut a keyboard selection.
	_ = field_handle_event(f, Event{kind = .Key_Down, key = .Left, mods = MOD_ALT | MOD_SHIFT})
	testing.expect(t, edit_dispatch(app, .Cut, {}).handled)
	testing.expect_value(t, clip(), "world")
	testing.expect_value(t, field_str(f), "hello ")

	// A sent prompt (field_clear) starts a fresh history: ⌘Z then falls through to the
	// legacy "reopen closed tab" handler.
	field_clear(f)
	edit_observe_event(app, Event{kind = .Key_Down, key = .Z, mods = MOD_CMD}, {})
	testing.expect(t, !edit_dispatch(app, .Undo, {}).handled)

	// Typing pauses split undo groups.
	type_into(app, f, "a", 10.0)
	type_into(app, f, "b", 10.2)
	type_into(app, f, "c", 20.0)
	edit_observe_event(app, Event{kind = .Key_Down}, {})
	testing.expect(t, edit_dispatch(app, .Undo, {}).handled)
	testing.expect_value(t, field_str(f), "ab")

	// Command palette: ⌘C used to copy nothing there.
	app.beh.overlay_count = 1
	app.beh.overlays[0] = Overlay_Layer{id = ID_CMD_MENU, kind = .Modal}
	app.beh.focused_id = ID_CMD_INPUT
	type_into(app, &app.cmd_field, "open notes", 30.0)
	_ = edit_dispatch(app, .Select_All, {})
	testing.expect(t, edit_dispatch(app, .Copy, {}).handled)
	testing.expect_value(t, clip(), "open notes")
	clip_set("terminal")
	res := edit_dispatch(app, .Paste, {})
	testing.expect(t, res.handled && res.cmd_field_changed)
	testing.expect_value(t, field_str(&app.cmd_field), "terminal")
	app.beh.overlay_count = 0
	app.beh.focused_id = ID_COMPOSER_INPUT

	// Terminal: ⌘A selects the grid, ⌘C copies it.
	ts := term_session_create(40, 4, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string("first line\r\nsecond line"), 1.0)
	term_select_all(ts)
	testing.expect_value(t, term_extract_selected_text(ts, context.temp_allocator), "first line\nsecond line")

	// Terminal font picker: ⌘A/⌘C/⌘X/⌘V/⌘Z all work on its filter field.
	field_clear(&g_tfp.field)
	app.beh.overlay_count = 1
	app.beh.overlays[0] = Overlay_Layer{id = ID_TERM_FONT_MENU, kind = .Dropdown}
	app.beh.focused_id = ID_TERM_FONT_FILTER
	type_into(app, &g_tfp.field, "JetBrains", 40.0)
	testing.expect(t, edit_dispatch(app, .Select_All, {}).handled)
	testing.expect(t, edit_dispatch(app, .Cut, {}).handled)
	testing.expect_value(t, clip(), "JetBrains")
	testing.expect_value(t, field_str(&g_tfp.field), "")
	testing.expect(t, edit_dispatch(app, .Undo, {}).handled)
	testing.expect_value(t, field_str(&g_tfp.field), "JetBrains")
	clip_set("Fira Code")
	testing.expect(t, edit_dispatch(app, .Select_All, {}).handled)
	testing.expect(t, edit_dispatch(app, .Paste, {}).handled)
	testing.expect_value(t, field_str(&g_tfp.field), "Fira Code")
	field_clear(&g_tfp.field)
	app.beh.overlay_count = 0
	app.beh.focused_id = ID_COMPOSER_INPUT

	// ⌘Y History palette: ⌘A/⌘C/⌘X/⌘V/⌘Z/⌘⇧Z work on its search field.
	g_hist.open = true
	g_hist.serial += 1
	field_clear(&g_hist.field)
	app.elapsed_sec = 50.0
	hev := Event{kind = .Text, text_len = 5}
	copy(hev.text[:], "hello")
	_ = history_event(app, hev)
	testing.expect_value(t, field_str(&g_hist.field), "hello")
	_ = history_event(app, Event{kind = .Key_Down, key = .A, mods = MOD_CMD})
	_ = history_event(app, Event{kind = .Key_Down, key = .X, mods = MOD_CMD})
	testing.expect_value(t, clip(), "hello")
	testing.expect_value(t, field_str(&g_hist.field), "")
	app.elapsed_sec = 52.0
	_ = history_event(app, Event{kind = .Key_Down, key = .Z, mods = MOD_CMD})
	testing.expect_value(t, field_str(&g_hist.field), "hello")
	_ = history_event(app, Event{kind = .Key_Down, key = .Z, mods = MOD_CMD | MOD_SHIFT})
	testing.expect_value(t, field_str(&g_hist.field), "")
	_ = history_event(app, Event{kind = .Key_Down, key = .V, mods = MOD_CMD})
	testing.expect_value(t, field_str(&g_hist.field), "hello")
	g_hist.open = false
	field_clear(&g_hist.field)

	// Diff find: ⌘← and ⌘⌫ reach the field instead of being dropped.
	df := Diff_Find{open = true, focused = true}
	dv := Diff_View{}
	_ = field_append_text(&df.field, "alpha beta", false)
	testing.expect(t, diff_find_handle_key(&df, &dv, Event{kind = .Key_Down, key = .Left, mods = MOD_CMD}))
	testing.expect_value(t, field_cursor(&df.field), 0)
	testing.expect(t, diff_find_handle_key(&df, &dv, Event{kind = .Key_Down, key = .Right, mods = MOD_CMD}))
	testing.expect(t, diff_find_handle_key(&df, &dv, Event{kind = .Key_Down, key = .Backspace, mods = MOD_CMD}))
	testing.expect_value(t, field_str(&df.field), "")
}

@(test)
test_text_unit_range_and_composer_hit :: proc(t: ^testing.T) {
	s := "fix the parser\nthen ship it"
	lo, hi := text_unit_range(s, 9, 2)
	testing.expect_value(t, s[lo:hi], "parser")
	lo, hi = text_unit_range(s, 3, 2) // on the space: selects the whitespace run
	testing.expect_value(t, s[lo:hi], " ")
	lo, hi = text_unit_range(s, 18, 3)
	testing.expect_value(t, s[lo:hi], "then ship it")
	lo, hi = text_unit_range(s, len(s), 2)
	testing.expect_value(t, s[lo:hi], "it")

	f: Text_Field
	_ = field_append_text(&f, "hello world\nsecond", true)
	r := Rect{100, 50, 400, 120}
	testing.expect_value(t, composer_index_at_point(&f, r, 90, 55), 0)
	testing.expect_value(t, composer_index_at_point(&f, r, 499, 55), 11)              // end of line 1
	testing.expect_value(t, composer_index_at_point(&f, r, 90, 50 + COMPOSER_LINE_H + 4), 12) // start of line 2
	mid := composer_index_at_point(&f, r, 100 + measure_text("hello wo", COMPOSER_FONT_PT, .Regular) + 1, 55)
	testing.expect_value(t, mid, 8)
}

@(test)
test_field_history_sync_in_place_coalesce_and_parity :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_clip_test_mu)
	defer sync.mutex_unlock(&g_clip_test_mu)
	defer edit_history_reset_all()
	edit_history_reset_all()

	f := new(Text_Field)
	defer free(f)
	h := field_history_for(f, 77)

	// 1. Initial sync captures empty baseline.
	field_history_sync(h, 1.0)
	testing.expect_value(t, len(h.undo), 0)

	// 2. Coalesced typing run at end of field reuses seen_buf in place and creates one undo checkpoint.
	// Note: edit_observe_event calls field_history_sync BEFORE each event, so t_change is the previous
	// sync_t — sync before each edit phase to match real app timing.
	for ch, i in ([]string{"h", "e", "l", "l", "o"}) {
		field_history_sync(h, 1.0 + f64(i) * 0.1)
		_ = field_append_text(f, ch, true)
	}
	field_history_sync(h, 1.5)
	testing.expect_value(t, field_str(f), "hello")
	testing.expect_value(t, len(h.undo), 1)
	testing.expect_value(t, h.undo[0].text, "")

	// 3. Pause past coalesce window starts a new undo group (word break / second phrase).
	for ch, i in ([]string{" ", "w", "o", "r", "l", "d"}) {
		field_history_sync(h, 5.0 + f64(i) * 0.1)
		_ = field_append_text(f, ch, true)
	}
	field_history_sync(h, 5.6)
	testing.expect_value(t, field_str(f), "hello world")
	testing.expect_value(t, len(h.undo), 2)
	testing.expect_value(t, h.undo[1].text, "hello")

	// 4. Coalesced tail backspace starts a delete group (direction change) and collapses into one step.
	for i in 0 ..< 3 {
		field_history_sync(h, 5.8 + f64(i) * 0.1)
		_ = field_handle_event(f, Event{kind = .Key_Down, key = .Backspace})
	}
	field_history_sync(h, 6.1)
	testing.expect_value(t, field_str(f), "hello wo")
	testing.expect_value(t, len(h.undo), 3)
	testing.expect_value(t, h.undo[2].text, "hello world")

	// 5. Large paste (delta > 4) always pushes a new undo checkpoint.
	field_history_sync(h, 6.2)
	_ = field_append_text(f, "rld pasted chunk", true)
	field_history_sync(h, 6.25)
	testing.expect_value(t, field_str(f), "hello world pasted chunk")
	testing.expect_value(t, len(h.undo), 4)
	testing.expect_value(t, h.undo[3].text, "hello wo")

	// 6. Same-length in-place byte replacement must be detected and create an undo checkpoint.
	field_history_sync(h, 6.3)
	b := field_bytes(f)
	copy(b[0:5], "HELLO")
	field_history_sync(h, 6.35)
	testing.expect_value(t, field_str(f), "HELLO world pasted chunk")
	testing.expect_value(t, len(h.undo), 5)
	testing.expect_value(t, h.undo[4].text, "hello world pasted chunk")

	// 7. Full undo/redo walk verifies exact parity across every checkpoint.
	testing.expect(t, field_history_undo(h, 6.4))
	testing.expect_value(t, field_str(f), "hello world pasted chunk")
	testing.expect(t, field_history_undo(h, 6.5))
	testing.expect_value(t, field_str(f), "hello wo")
	testing.expect(t, field_history_undo(h, 6.6))
	testing.expect_value(t, field_str(f), "hello world")
	testing.expect(t, field_history_undo(h, 6.7))
	testing.expect_value(t, field_str(f), "hello")
	testing.expect(t, field_history_undo(h, 6.8))
	testing.expect_value(t, field_str(f), "")
	testing.expect(t, !field_history_undo(h, 6.9))

	testing.expect(t, field_history_redo(h, 7.0))
	testing.expect_value(t, field_str(f), "hello")
	testing.expect(t, field_history_redo(h, 7.1))
	testing.expect_value(t, field_str(f), "hello world")
	testing.expect(t, field_history_redo(h, 7.2))
	testing.expect_value(t, field_str(f), "hello wo")
	testing.expect(t, field_history_redo(h, 7.3))
	testing.expect_value(t, field_str(f), "hello world pasted chunk")
	testing.expect(t, field_history_redo(h, 7.4))
	testing.expect_value(t, field_str(f), "HELLO world pasted chunk")
	testing.expect(t, !field_history_redo(h, 7.5))
}
