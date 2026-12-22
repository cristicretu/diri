package diri

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// Renaming a session where its name is shown: ⌘R, a double-click on the name, or Rename in the row's
// menu and ⌘K. The text starts selected. Return, Tab and clicking away save, Escape puts the old name
// back, unchanged text ends without saving, and keys that belong to an input method stay with it. An
// emptied name goes back to the automatic one.
//
// A name given here is kept: automatic chat titles, terminal programs and web pages no longer
// change it (Store_Thread.named, Agent_Thread.named).

ID_SESSION_RENAME :: Widget_Id(190)

@(private = "file") RENAME_CAP :: 127 // Agent_Thread.title_buf, one to spare

Session_Rename :: struct {
	on:         bool,
	id_buf:     [64]u8,
	id_len:     int,
	field:      Text_Field,
	store:      [RENAME_CAP]u8, // the field's text
	old:        [128]u8, // the name when editing started
	old_len:    int,
	r:          Rect, // the field as last drawn
	text_x:     f32,  // where its text starts
	seen:       bool, // drawn since the last frame
	missed:     int,  // frames without its row
	drag:       bool,
	back_focus: Widget_Id,
	serial:     i64, // each edit has its own undo
	peeked:     bool, // the hidden sidebar is showing only for this
	ime:        [4]f32,
}

g_rename: Session_Rename

@(private = "file")
rename_id :: proc() -> string {
	return string(g_rename.id_buf[:g_rename.id_len])
}

rename_active :: proc() -> bool {
	return g_rename.on
}

rename_is :: proc(a: ^Agent_Thread) -> bool {
	return g_rename.on && agent_id(a) == rename_id()
}

rename_start :: proc(app: ^App_State, idx: int) -> bool {
	if idx < 0 || idx >= app.agent_count do return false
	a := &app.agents[idx]
	id := agent_id(a)
	s := &g_rename
	if len(id) == 0 || len(id) > len(s.id_buf) do return false
	if rename_is(a) do return true
	if s.on do rename_end(app, true)
	s.on, s.drag, s.seen, s.peeked = true, false, false, false
	s.missed = 0
	s.r = {}
	s.serial += 1
	s.back_focus = app.beh.focused_id
	s.id_len = copy(s.id_buf[:], id)
	s.old_len = copy(s.old[:], agent_title(a, app.locale))
	field_clear(&s.field)
	s.field.ext = s.store[:]
	_ = field_append_text(&s.field, string(s.old[:s.old_len]))
	rename_select_all()
	field_history_sync(field_history_for(&s.field, s.serial), app.elapsed_sec)
	app.beh.focused_id = ID_SESSION_RENAME
	app.sb_drag, app.sb_settle = {}, {}
	if !app.sidebar_open {
		s.peeked = !app.sidebar_peeking
		app.sidebar_peeking = true
		app.peek_sp.target = 1
	}
	sidebar_reveal(app, idx)
	diri_os_focus_take()
	return true
}

@(private = "file")
rename_select_all :: proc() {
	f := &g_rename.field
	_, _ = edit_field_apply(f, .Select_All, false, nil, 0)
}

rename_end :: proc(app: ^App_State, save: bool) {
	s := &g_rename
	if !s.on do return
	text := strings.trim_space(field_str(&s.field))
	if i := find_agent_idx_by_id(app, rename_id()); save && i >= 0 && field_str(&s.field) != string(s.old[:s.old_len]) {
		session_rename(app, i, text)
	}
	s.on = false
	s.drag = false
	if app.beh.focused_id == ID_SESSION_RENAME do app.beh.focused_id = s.back_focus
	if s.peeked {
		app.sidebar_peeking = false
		app.peek_sp.target = 0
	}
	diri_os_focus_return()
}

// ── Events ───────────────────────────────────────────────────────────────────

// Before anything else sees the event. True when the name field used it.
rename_event :: proc(app: ^App_State, ev: Event) -> bool {
	s := &g_rename
	if !s.on do return false
	f := &s.field
	h := field_history_for(f, s.serial)
	#partial switch ev.kind {
	case .Text, .IME_Marked:
		if ev.kind == .Text do field_history_sync(h, app.elapsed_sec)
		_ = field_handle_event(f, ev)
		return true
	case .Key_Down:
		if f.marked_len > 0 && (ev.key == .Enter || ev.key == .Tab || ev.key == .Escape) do return true // still composing
		#partial switch ev.key {
		case .Enter, .Tab:
			rename_end(app, true)
			return true
		case .Escape:
			rename_end(app, false)
			return true
		}
		field_history_sync(h, app.elapsed_sec)
		if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
			_, _ = edit_field_apply(f, cmd, false, h, app.elapsed_sec)
			return true
		}
		if (ev.mods & MOD_CMD) != 0 {
			#partial switch ev.key {
			case .R:
				rename_select_all()
				return true
			case .Left, .Right, .Backspace, .Delete, .Home, .End:
			case: // another shortcut: save, then let it run
				rename_end(app, true)
				return false
			}
		}
		_ = field_handle_event(f, ev)
		return true
	case .Mouse_Down:
		if !rect_contains(s.r, ev.x, ev.y) {
			rename_end(app, true)
			return false
		}
		app.mouse_x, app.mouse_y = ev.x, ev.y
		if f.marked_len > 0 do return true
		at := ff_text_index(field_str(f), ev.x - s.text_x, rename_pt(app))
		if n := int(ev.key); n >= 2 {
			lo, hi := text_unit_range(field_str(f), at, n)
			pointer_select(f, lo, hi)
		} else {
			anchor := at
			if (ev.mods & MOD_SHIFT) != 0 do anchor = f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
			pointer_select(f, anchor, at)
			if anchor == at do f.sel_anchor = at // a drag extends from here
			s.drag = true
		}
		return true
	case .Mouse_Move:
		if !s.drag do return false
		app.mouse_x, app.mouse_y = ev.x, ev.y
		anchor := f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
		pointer_select(f, anchor, ff_text_index(field_str(f), ev.x - s.text_x, rename_pt(app)))
		if f.sel_anchor < 0 do f.sel_anchor = anchor
		return true
	case .Mouse_Up:
		if !s.drag do return false
		s.drag = false
		if f.sel_anchor == f.cursor do f.sel_anchor = -1
		app.mouse_down = false
		return true
	case .Right_Mouse_Down, .Middle_Click:
		if rect_contains(s.r, ev.x, ev.y) do return true
		rename_end(app, true)
	}
	return false
}

// A double-click on the name in a row starts editing it. `tx` is where the name starts.
rename_double_click :: proc(app: ^App_State, idx: int, ev: Event, tx, right, pt: f32) -> bool {
	if int(ev.key) != 2 || (ev.mods & (MOD_CMD | MOD_SHIFT)) != 0 || idx < 0 || idx >= app.agent_count do return false
	w := measure_text(agent_title(&app.agents[idx], app.locale), pt, .Regular)
	if ev.x < tx - 2 || ev.x > min(right, tx + w + 2) do return false
	return rename_start(app, idx)
}

// ── Drawing ──────────────────────────────────────────────────────────────────

rename_pt :: proc(app: ^App_State) -> f32 {
	return size_metrics(app.size_tier).body_pt - 0.5
}

// The field in row `r`, its text where the name was.
rename_draw :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, tx: f32, th: ^Theme) {
	s := &g_rename
	s.r = Rect{tx - 7, r.y + 3, max(0, r.x + r.w - 4 - (tx - 7)), r.h - 6}
	ff_field_box(dl, s.r, true, false, th, s.r.h * 0.5)
	s.text_x = ff_line_draw(dl, Rect{tx, r.y, max(0, s.r.x + s.r.w - 8 - tx), r.h}, &s.field, rename_placeholder(app), true, th, &s.ime, rename_pt(app))
	s.seen = true
}

// What an emptied name goes back to.
@(private = "file")
rename_placeholder :: proc(app: ^App_State) -> string {
	i := find_agent_idx_by_id(app, rename_id())
	if i < 0 do return ""
	a := &app.agents[i]
	switch row_kind(a) {
	case .Terminal:
		if ts := app_term_for_agent(app, i); ts != nil {
			if l := term_row_label(a, ts); len(l) > 0 do return l
		}
		return tui_agent_display_name(row_term_agent(a))
	case .Browser:
		if bt := app_browser_for_agent(app, i); bt != nil {
			buf := make([]u8, 128, context.temp_allocator)
			return browser_tab_display_title(bt, buf)
		}
	case .Phone:
		if pp := app_phone_for_agent(app, i); pp != nil {
			buf := make([]u8, 128, context.temp_allocator)
			return phone_pane_display_title(pp, buf)
		}
		return tr(app.locale, .Launch_Phone)
	case .Note:
		return tr(app.locale, .Launch_Notes)
	case .Diff:
		return diff_pane_title()
	case .Plugin:
		if inst := app_plugin_for_agent(app, i); inst != nil && len(inst.manifest.name) > 0 do return inst.manifest.name
		return row_plugin_id(a)
	case .Chat:
	}
	return string(g_rename.old[:g_rename.old_len])
}

rename_cursor_at :: proc(x, y: f32) -> bool {
	return g_rename.on && rect_contains(g_rename.r, x, y)
}

// End of the frame: the input method's anchor, and letting go when the row is gone.
rename_frame_end :: proc(app: ^App_State, out_ime: ^[4]f32) -> (again: bool) {
	s := &g_rename
	if !s.on do return false
	if s.seen {
		s.missed = 0
		if out_ime != nil do out_ime^ = s.ime
	} else {
		s.missed += 1
		s.r = {}
		again = true
		if s.missed > 30 do rename_end(app, false)
	}
	s.seen = false
	return
}

// ── Names ────────────────────────────────────────────────────────────────────

// Gives session `idx` a name, "" goes back to the automatic one.
session_rename :: proc(app: ^App_State, idx: int, name: string) {
	if idx < 0 || idx >= app.agent_count do return
	a := &app.agents[idx]
	t := strings.trim_space(name)
	n := min(len(t), RENAME_CAP)
	for n > 0 && n < len(t) && !utf8.rune_start(t[n]) do n -= 1
	t = t[:n]
	named := len(t) > 0

	if row_kind(a) == .Note { // the note's own title
		ed := app_note_for_agent(app, idx)
		if ed == nil do return
		if !named do t = NOTE_UNTITLED
		delete(ed.doc.title)
		ed.doc.title = strings.clone(t)
		note_set_field_text(&ed.title_field, note_title_field_text(t), true)
		note_mark_dirty(ed, app.elapsed_sec)
		a.title_len = set_buf(a.title_buf[:], t)
		a.has_key = false
		return
	}

	a.named = named
	if named {
		a.title_len = set_buf(a.title_buf[:], t)
		a.has_key = false
	}
	app.layout_store.dirty = true
	switch row_kind(a) {
	case .Chat:
		if dt := app_store_thread_for_agent(app, idx); dt != nil {
			dt.named = named
			if named && dt.title != t {
				delete(dt.title)
				dt.title = strings.clone(t)
			}
		}
		if daemon_client_connected(&app.client) do rename_send_chat(&app.client, agent_id(a), t)
	case .Terminal:
		row_terminal(a).title_from_diri1 = false
		ts := app_term_for_agent(app, idx)
		if !named {
			if ts != nil {
				ts.tn.synced = false
				term_names_sync_row(app, idx, a, ts)
			} else {
				a.title_len = set_buf(a.title_buf[:], tui_agent_display_name(row_term_agent(a)))
			}
		}
		if remote_rename(a) do return
		term_rename_save(app, a, ts)
	case .Browser:
		if bt := app_browser_for_agent(app, idx); !named && bt != nil {
			buf: [128]u8
			a.title_len = set_buf(a.title_buf[:], browser_tab_display_title(bt, buf[:]))
		}
	case .Phone:
		if pp := app_phone_for_agent(app, idx); !named && pp != nil {
			buf: [128]u8
			a.title_len = set_buf(a.title_buf[:], phone_pane_display_title(pp, buf[:]))
		}
	case .Diff:
		if !named do a.title_len = set_buf(a.title_buf[:], diff_pane_title())
	case .Plugin:
		if inst := app_plugin_for_agent(app, idx); !named && inst != nil && len(inst.manifest.name) > 0 {
			a.title_len = set_buf(a.title_buf[:], inst.manifest.name)
		}
	case .Note: // above
	}
}

@(private = "file")
rename_send_chat :: proc(c: ^Daemon_Client, tid, title: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"set_thread_flags","thread_id":`)
	json_write_str(&sb, tid)
	fmt.sbprintf(&sb, `,"named":%v,"title":`, len(title) > 0)
	json_write_str(&sb, title)
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(c, strings.to_string(sb))
}

// The terminal service keeps the name with the terminal: other windows, the phone and the next launch
// show it.
@(private = "file")
term_rename_save :: proc(app: ^App_State, a: ^Agent_Thread, ts: ^Term_Session) {
	if len(row_dterm_id(a)) == 0 || len(g_dterm_sock) == 0 do return // not started yet: goes along when it starts
	sb := strings.builder_make(context.temp_allocator)
	attached := ts != nil && ts.dterm
	if attached {
		strings.write_string(&sb, `{"meta":`)
	} else {
		strings.write_string(&sb, `{"op":"term_meta","id":`)
		json_write_str(&sb, row_dterm_id(a))
		strings.write_string(&sb, `,"meta":`)
	}
	json_write_str(&sb, dterm_row_meta(app, a))
	strings.write_byte(&sb, '}')
	if attached {
		dterm_client_meta(ts, strings.to_string(sb))
	} else {
		_ = dterm_request(g_dterm_sock, strings.to_string(sb), context.temp_allocator)
	}
}

// ── Previous / next session ──────────────────────────────────────────────────

// Scrolls the sidebar so row `idx` is in view once it has been laid out again.
sidebar_reveal :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	app.sb_reveal = 2
	app.sb_reveal_idx = idx
}

// True when the list moved and has to be laid out again.
sidebar_reveal_step :: proc(app: ^App_State, sg: ^Sidebar_Geom) -> bool {
	if app.sb_reveal <= 0 do return false
	app.sb_reveal -= 1
	r: Rect
	for row in sg.rows[:sg.row_count] {
		hit := row.kind == .Agent && row.agent_idx == app.sb_reveal_idx
		if hit do r = row.r
	}
	if r.h <= 0 do return false
	vp := sg.list_vp_r
	off := app.sidebar_scroll.offset
	if r.y < vp.y + 4 {
		off -= vp.y + 4 - r.y
	} else if r.y + r.h > vp.y + vp.h - 4 {
		off += r.y + r.h - (vp.y + vp.h - 4)
	}
	off = clamp(off, 0, max(0, sg.content_h - vp.h))
	if off == app.sidebar_scroll.offset do return false
	app.sidebar_scroll.offset = off
	return true
}

// ── Middle click outside the sidebar ─────────────────────────────────────────

// In a terminal: the program, when it uses the mouse, else the link under the pointer.
term_middle_click :: proc(ts: ^Term_Session, vp: Rect, ev: Event) -> bool {
	if ts == nil do return false
	col, row, inside := term_pos_to_cell(ts, vp, ev.x, ev.y)
	if !inside do return false
	if ts.mouse_tracking != .Off && (ev.mods & (MOD_SHIFT | MOD_CMD)) == 0 && ts.scroll_offset == 0 {
		for act in ([2]Term_Mouse_Action{.Press, .Release}) {
			buf: [48]u8
			seq := term_encode_mouse_event(ts.mouse_tracking, ts.mouse_sgr, act, .Middle, ev.mods, col, row, buf[:])
			if len(seq) > 0 do term_write_bytes(ts, seq)
		}
		return true
	}
	if url, ok := term_link_at_cell(ts, col, row, context.temp_allocator); ok {
		diri_os_open_url(strings.clone_to_cstring(url, context.temp_allocator))
		return true
	}
	return false
}

// Links middle-clicked in a web page open in their own tab, behind the one being read.
browser_links_tick :: proc(app: ^App_State) {
	buf: [2048]u8
	for _ in 0 ..< 4 {
		n := int(diri_os_browser_take_link(raw_data(buf[:]), i32(len(buf))))
		if n <= 0 do return
		was := app.active_agent >= 0 && app.active_agent < app.agent_count ? strings.clone(agent_id(&app.agents[app.active_agent]), context.temp_allocator) : ""
		if create_browser_session(app, -2, string(buf[:n])) < 0 do return
		if i := find_agent_idx_by_id(app, was); len(was) > 0 && i >= 0 do select_agent(app, i)
	}
}
