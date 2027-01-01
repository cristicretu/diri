package diri

import "base:runtime"
import "core:fmt"
import "core:strings"

// ── Edit commands: one path for Cut / Copy / Paste / Select All / Undo / Redo ──
//
// ⌘X/⌘C/⌘V/⌘A/⌘Z/⌘⇧Z, the Edit menu and the right-click menu all arrive here as an Edit_Cmd.
// edit_route_surface decides which surface owns keyboard focus (same order the key handler in
// app_frame uses for typing), and edit_dispatch applies the command to that surface: a Text_Field
// (composer, command palette, ask "other", approval edit, browser URL), the terminal, a note, or the
// chat transcript selection. A focused WKWebView never gets here: AppKit sends the Edit menu
// actions straight to it (see diri_key_equivalent_route in platform_macos.m).
//
// Text_Field has no undo of its own, so Field_History watches the focused field between events
// and records coalesced snapshots (typing runs, deletes, pastes) that ⌘Z / ⌘⇧Z walk.

Edit_Cmd :: enum u8 {
	None,
	Copy,
	Cut,
	Paste,
	Paste_Inline, // ⌘⇧V (Ctrl+Shift+V): bypasses large-paste auto-chipping in composer
	Select_All,
	Undo,
	Redo,
}

Edit_Surface :: enum u8 {
	None,             // an overlay without a text field (settings, menus)
	Composer,
	Cmd_Palette,
	Model_Line,       // composer model picker search field (model_line.odin)
	Model_Picker,     // schedule editor model picker search field (model_picker.odin)
	Project_Filter,   // the new-chat project menu (project_picker.odin)
	Term_Font_Filter, // Settings › Terminal font menu (term_font_picker.odin)
	Schedule,         // a field of the schedule editor (sched_editor.odin)
	Approval_Edit,
	Browser_URL,
	Browser_Page,     // browser pane focused in Diri, page itself not focused
	Terminal,
	Note,
	Diff,             // Changes pane: copy the selected lines
	Diff_Comment,     // Changes pane: the line comment being written
	Plugin_Field,     // a text field in a plugin's tab (plugin_page.odin)
	Plugin,           // the rest of it
}

// Everything the routing decision depends on, so it is testable without an App_State.
Edit_Focus_Facts :: struct {
	overlay_count:       int,
	cmd_menu_open:       bool,
	mode_menu_open:      bool,
	sched_model_open:    bool,
	focused_id:          Widget_Id,
	approval_editing:    bool,
	is_term:             bool,
	is_note:             bool,
	is_browser:          bool,
	browser_editing_url: bool,
	is_diff:             bool,
	diff_editing:        bool,
	is_plugin:           bool,
	plugin_editing:      bool,
	sched_page:          bool, // the Scheduled page fills the workspace
	sched_field:         bool, // and one of its text fields has the keyboard
}

// Per-frame view of the active pane, passed from app_frame.
Edit_Env :: struct {
	is_term:    bool,
	is_note:    bool,
	is_browser: bool,
	note_vp:    Rect,
}

Edit_Result :: struct {
	handled:           bool, // the command was consumed; skip the legacy ⌘-key handlers
	cmd_field_changed: bool, // the palette query changed: rebuild its entries
}

edit_cmd_from_key :: proc(key: Key_Code, mods: u32) -> Edit_Cmd {
	if (mods & MOD_CMD) == 0 || (mods & (MOD_CTRL | MOD_ALT)) != 0 do return .None
	shift := (mods & MOD_SHIFT) != 0
	#partial switch key {
	case .C: if !shift do return .Copy
	case .X: if !shift do return .Cut
	case .V: return shift ? .Paste_Inline : .Paste // ⌘⇧V pastes raw text inline (bypasses auto-chip)
	case .A: if !shift do return .Select_All
	case .Z: return shift ? .Redo : .Undo
	}
	return .None
}

edit_route_surface :: proc(f: Edit_Focus_Facts) -> Edit_Surface {
	if f.cmd_menu_open && f.focused_id == ID_CMD_INPUT do return .Cmd_Palette
	if f.mode_menu_open do return .Model_Line
	if f.sched_model_open do return .Model_Picker
	if f.overlay_count > 0 && f.focused_id == ID_PROJECT_FILTER do return .Project_Filter
	if f.overlay_count > 0 && f.focused_id == ID_TERM_FONT_FILTER do return .Term_Font_Filter
	if f.sched_field do return .Schedule // also under its own calendar or list of times
	if f.overlay_count > 0 || f.sched_page do return .None
	if f.approval_editing do return .Approval_Edit
	if f.is_diff do return f.diff_editing ? .Diff_Comment : .Diff
	if f.is_term do return .Terminal
	if f.is_browser do return f.browser_editing_url ? .Browser_URL : .Browser_Page
	if f.is_note do return .Note
	if f.is_plugin do return f.plugin_editing ? .Plugin_Field : .Plugin
	return .Composer
}

edit_facts :: proc(app: ^App_State, env: Edit_Env) -> Edit_Focus_Facts {
	top, has_top := behavior_top_overlay(&app.beh)
	f := Edit_Focus_Facts{
		overlay_count    = int(app.beh.overlay_count),
		cmd_menu_open    = behavior_is_open(&app.beh, ID_CMD_MENU),
		mode_menu_open   = has_top && top.id == ID_MODE_MENU,
		focused_id       = app.beh.focused_id,
		approval_editing = app.events_view.editing_appr_n > 0,
		is_term          = env.is_term,
		is_note          = env.is_note,
		is_browser       = env.is_browser,
	}
	f.sched_page = sched_page_active(app)
	f.sched_model_open = f.sched_page && !has_top && g_sched_ui.page == .Edit && g_sched_ed.open && g_sched_ed.pop == .Model
	f.sched_field = f.sched_page && sched_ed_takes_text(app)
	if env.is_browser {
		if bt := app_browser_for_agent(app, app.active_agent); bt != nil do f.browser_editing_url = bt.editing_url
	}
	if app.active_agent >= 0 && app.active_agent < app.agent_count && row_kind(&app.agents[app.active_agent]) == .Diff {
		f.is_diff = true
		f.diff_editing = diff_view_has_active_text_field()
	}
	if app.active_agent >= 0 && app.active_agent < app.agent_count && row_kind(&app.agents[app.active_agent]) == .Plugin {
		field, _ := plugin_focus_field(app, app.active_agent)
		f.is_plugin, f.plugin_editing = true, field != nil
	}
	return f
}

// ── Selection ownership: the most recent pointer selection (chat transcript) vs keyboard one (field)

Edit_Sel_Owner :: enum u8 {
	Field,
	Pointer,
}

Field_Snap :: struct {
	text:   string,
	cursor: int,
}

FIELD_HISTORY_MAX :: 100
FIELD_HISTORY_COALESCE_SEC :: 1.5

Field_History :: struct {
	field:       ^Text_Field,
	ctx_key:     i64, // e.g. which note block the shared field is editing; history resets when it changes
	seen_buf:    [dynamic]u8, // reusable buffer: updated in place on coalesced edits without 60 KB malloc/free
	seen_cursor: int,
	has_seen:    bool,
	undo:        [dynamic]Field_Snap,
	redo:        [dynamic]Field_Snap,
	last_kind:   int, // +1 typing, -1 deleting, 0 anything else (never coalesced)
	last_t:      f64,
	last_cursor: int,
	sync_t:      f64, // when the field was last looked at: a change found now happened after it
}

Edit_State :: struct {
	owner:         Edit_Sel_Owner,
	hist:          [8]Field_History,
	hist_n:        int,
	hit_field:     ^Text_Field, // multiline input drawn last frame, and its text rect
	hit_r:         Rect,
	drag_field:    ^Text_Field, // pointer drag-selecting inside hit_field
	passive_ok:    bool,        // last observed event in this frame was passive (Mouse_Move / Scroll)
	passive_field: ^Text_Field,
	passive_len:   int,
	passive_t:     f64,
}

g_edit: Edit_State

@(private = "file")
edit_alloc :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

@(private = "file")
snap_free :: proc(s: ^Field_Snap) {
	if len(s.text) > 0 do delete(s.text, edit_alloc())
	s^ = {}
}

@(private = "file")
snap_take :: proc(f: ^Text_Field) -> Field_Snap {
	return Field_Snap{text = strings.clone(field_str(f), edit_alloc()), cursor = field_cursor(f)}
}

@(private = "file")
snap_restore :: proc(f: ^Text_Field, s: Field_Snap) {
	field_reserve(f, len(s.text))
	b := field_bytes(f)
	n := min(len(s.text), len(b))
	copy(b[:n], s.text[:n])
	f.len = n
	f.cursor = clamp(s.cursor, 0, n)
	f.sel_anchor = -1
	f.cursor_active = true
	f.marked_len = 0
	f.stick_bottom = (f.cursor == f.len)
	f.shown_caret = -1 // the view goes to the caret
	if f == &g_app.composer_field do composer_dust_end() // the words are back (composer_dust.odin)
}

@(private = "file")
history_seen_set :: proc(h: ^Field_History, cur: string, cursor: int) {
	if h.seen_buf == nil {
		h.seen_buf = make([dynamic]u8, 0, max(256, len(cur)), edit_alloc())
	}
	old_len := len(h.seen_buf)
	if len(cur) > old_len && old_len > 0 && bytes_equal_fast(string(h.seen_buf[:]), cur[:old_len]) {
		append(&h.seen_buf, cur[old_len:])
	} else if len(cur) < old_len && bytes_equal_fast(string(h.seen_buf[:len(cur)]), cur) {
		resize(&h.seen_buf, len(cur))
	} else {
		resize(&h.seen_buf, len(cur))
		if len(cur) > 0 do copy(h.seen_buf[:], cur)
	}
	h.seen_cursor = cursor
}

@(private = "file")
history_seen_clone :: proc(h: ^Field_History) -> Field_Snap {
	return Field_Snap{
		text   = len(h.seen_buf) > 0 ? strings.clone(string(h.seen_buf[:]), edit_alloc()) : "",
		cursor = h.seen_cursor,
	}
}

@(private = "file")
history_clear_stacks :: proc(h: ^Field_History) {
	for &s in h.undo do snap_free(&s)
	for &s in h.redo do snap_free(&s)
	clear(&h.undo)
	clear(&h.redo)
	h.last_kind = 0
}

field_history_for :: proc(f: ^Text_Field, ctx_key: i64 = 0) -> ^Field_History {
	if f == nil do return nil
	for i in 0 ..< g_edit.hist_n {
		h := &g_edit.hist[i]
		if h.field != f do continue
		if h.ctx_key != ctx_key {
			history_clear_stacks(h)
			clear(&h.seen_buf)
			h.seen_cursor = 0
			h.has_seen = false
			h.ctx_key = ctx_key
		}
		return h
	}
	idx := g_edit.hist_n
	if idx >= len(g_edit.hist) {
		// Evict the oldest tracked field.
		field_history_drop(&g_edit.hist[0])
		copy(g_edit.hist[0:len(g_edit.hist) - 1], g_edit.hist[1:])
		idx = len(g_edit.hist) - 1
	} else {
		g_edit.hist_n += 1
	}
	g_edit.hist[idx] = Field_History{
		field   = f,
		ctx_key = ctx_key,
		undo    = make([dynamic]Field_Snap, 0, 8, edit_alloc()),
		redo    = make([dynamic]Field_Snap, 0, 4, edit_alloc()),
	}
	return &g_edit.hist[idx]
}

@(private = "file")
field_history_drop :: proc(h: ^Field_History) {
	history_clear_stacks(h)
	delete(h.undo)
	delete(h.redo)
	delete(h.seen_buf)
	h^ = {}
}

// Frees every history (tests, and nothing else needs it: histories live as long as the app).
edit_history_reset_all :: proc() {
	for i in 0 ..< g_edit.hist_n do field_history_drop(&g_edit.hist[i])
	g_edit = {}
}

// Classifies the change from `old` to `new_s`: +1 a short insertion, -1 a short deletion, 0 other.
@(private = "file")
change_kind :: proc(old_len, new_len: int) -> int {
	d := new_len - old_len
	if d > 0 && d <= 4 do return 1
	if d < 0 && d >= -4 do return -1
	return 0
}

// Records the field's current content if it changed since the last look. Called before every event,
// so each event's edit is captured by the next one; ⌘Z syncs first so nothing is lost.
field_history_sync :: proc(h: ^Field_History, now: f64) {
	if h == nil || h.field == nil do return
	f := h.field
	cur := field_str(f)
	if !h.has_seen {
		history_seen_set(h, cur, field_cursor(f))
		h.has_seen = true
		h.sync_t = now
		return
	}
	t_change := h.sync_t
	h.sync_t = now
	if bytes_equal_fast(cur, string(h.seen_buf[:])) {
		h.seen_cursor = field_cursor(f)
		return
	}
	// field_clear (prompt sent, conversation switched) leaves the caret inactive: a fresh start,
	// so the empty composer's ⌘Z can take back a send or reopen the last closed tab.
	if f.len == 0 && !f.cursor_active {
		history_clear_stacks(h)
		clear(&h.seen_buf)
		h.seen_cursor = 0
		return
	}
	kind := change_kind(len(h.seen_buf), len(cur))
	c := field_cursor(f)
	coalesce := kind != 0 && kind == h.last_kind && t_change - h.last_t < FIELD_HISTORY_COALESCE_SEC && abs(c - h.last_cursor) <= 4
	if !coalesce {
		if len(h.undo) >= FIELD_HISTORY_MAX {
			snap_free(&h.undo[0])
			ordered_remove(&h.undo, 0)
		}
		append(&h.undo, history_seen_clone(h))
	}
	if len(h.redo) > 0 {
		for &s in h.redo do snap_free(&s)
		clear(&h.redo)
	}
	history_seen_set(h, cur, c)
	h.last_kind = kind
	h.last_t = t_change
	h.last_cursor = c
}

field_history_undo :: proc(h: ^Field_History, now: f64) -> bool {
	if h == nil || h.field == nil do return false
	field_history_sync(h, now)
	if len(h.undo) == 0 do return false
	prev := pop(&h.undo)
	append(&h.redo, history_seen_clone(h))
	snap_restore(h.field, prev)
	history_seen_set(h, prev.text, prev.cursor)
	snap_free(&prev)
	if h.field == &g_app.composer_field do composer_inline_baseline(h.field) // restored exactly, spaces too (inline_images.odin)
	h.last_kind = 0
	return true
}

field_history_redo :: proc(h: ^Field_History, now: f64) -> bool {
	if h == nil || h.field == nil do return false
	field_history_sync(h, now)
	if len(h.redo) == 0 do return false
	next := pop(&h.redo)
	append(&h.undo, history_seen_clone(h))
	snap_restore(h.field, next)
	history_seen_set(h, next.text, next.cursor)
	snap_free(&next)
	if h.field == &g_app.composer_field do composer_inline_baseline(h.field) // restored exactly, spaces too (inline_images.odin)
	h.last_kind = 0
	return true
}

// ── Text_Field commands ──────────────────────────────────────────────────────

field_copy_text :: proc(f: ^Text_Field, text: string) {
	if f == &g_app.composer_field {
		_ = composer_inline_copy(text)
	} else {
		diri_os_clipboard_set(raw_data(text), i32(len(text)))
	}
}

// Applies `cmd` to a plain Text_Field. Copy/Cut return handled=false when there is no selection so
// callers can fall back (the composer falls back to the chat selection).
edit_field_apply :: proc(f: ^Text_Field, cmd: Edit_Cmd, allow_newlines: bool, h: ^Field_History, now: f64) -> (handled, changed: bool) {
	if f == nil do return false, false
	#partial switch cmd {
	case .Copy, .Cut:
		sel := field_selected_text(f)
		if len(sel) == 0 do return false, false
		field_copy_text(f, sel)
		if cmd == .Copy do return true, false
		g_cdust.armed = true // composer_dust.odin
		_ = field_delete_selection(f)
		composer_dust_disarm()
		return true, true
	case .Paste, .Paste_Inline:
		buf := make([]u8, max(FIELD_CAP, len(f.ext)), context.temp_allocator)
		n := int(diri_os_clipboard_get(raw_data(buf), i32(len(buf))))
		if n <= 0 do return true, false
		clip := string(buf[:n])
		if f == &g_app.composer_field do clip = composer_inline_paste(clip) // plain text never makes an image (inline_images.odin)
		return true, field_append_text(f, clip, allow_newlines)
	case .Select_All:
		field_select_all(f)
		return true, false
	case .Undo:
		ok := field_history_undo(h, now)
		return ok, ok
	case .Redo:
		ok := field_history_redo(h, now)
		return ok, ok
	}
	return false, false
}

// The field that receives typing on `surface`, and the history context it belongs to.
edit_surface_field :: proc(app: ^App_State, surface: Edit_Surface) -> (f: ^Text_Field, ctx_key: i64, allow_newlines: bool) {
	#partial switch surface {
	case .Composer:         return &app.composer_field, thread_draft_undo_key(app), true
	case .Cmd_Palette:      return &app.cmd_field, 0, false
	case .Model_Line:
		mf, mkey := model_line_field()
		return mf, mkey, false
	case .Model_Picker:
		mf, mkey := model_picker_field()
		return mf, mkey, false
	case .Project_Filter:   return &g_pp.field, 0, false
	case .Term_Font_Filter: return &g_tfp.field, 0, false
	case .Schedule:         return sched_ed_focus_field()
	case .Approval_Edit: return &app.events_view.edit_field, 0, true
	case .Browser_URL:
		if bt := app_browser_for_agent(app, app.active_agent); bt != nil do return &bt.url_field, 0, false
	case .Diff_Comment:
		return diff_view_active_text_field()
	case .Plugin_Field:
		pf, run := plugin_focus_field(app, app.active_agent)
		return pf, run, false
	case .Note:
		if ed := app_note_for_agent(app, app.active_agent); ed != nil {
			if note_ask_on(ed) do return &g_note_chat.prompt, g_note_chat_seq, true
			if ed.editing_title do return &ed.title_field, -2, false
			if ed.active_block_idx >= 0 && ed.active_block_idx < len(ed.doc.blocks) {
				id := ed.doc.blocks[ed.active_block_idx].id
				h := u64(0xcbf29ce484222325)
				for i in 0 ..< len(id) do h = (h ~ u64(id[i])) * 0x100000001b3
				if ed.editing_detail do h = (h ~ 1) * 0x100000001b3
				return &ed.active_field, i64(h & 0x7fff_ffff_ffff_ffff), true
			}
		}
	}
	return nil, 0, false
}

// ── Pointer editing in the multiline composer ───────────────────────────────

edit_register_text_hit :: proc(f: ^Text_Field, r: Rect) {
	g_edit.hit_field = f
	g_edit.hit_r = r
}

// Byte index in `f` closest to (x, y) inside the multiline input drawn at `r` (same wrapping and
// scroll as draw_ff_multiline_input).
composer_index_at_point :: proc(f: ^Text_Field, r: Rect, x, y: f32) -> int {
	txt := field_str(f)
	if len(txt) == 0 do return 0
	scratch: [dynamic]Composer_Wrapped_Line
	scratch.allocator = context.temp_allocator
	lines := composer_wrap_slice_for_field(f, txt, composer_wrap_w(r.w), COMPOSER_FONT_PT, &scratch)
	rows := composer_rows(f, txt, lines, composer_wrap_w(r.w)) // composer_blocks.odin
	li := composer_rows_at(&rows, y - r.y + f.scroll_y)
	ln := lines[li]
	if y < r.y - f.scroll_y do return 0
	lx := x - r.x
	if composer_rows_block(&rows, li) != nil do return lx < composer_wrap_w(r.w) * 0.5 ? ln.start : ln.end // beside the quote
	if lx <= 0 do return ln.start
	prev_w: f32 = 0
	i := ln.start
	for i < ln.end {
		n := i + 1
		for n < ln.end && (txt[n] & 0xC0) == 0x80 do n += 1
		w := composer_line_x_at(f, txt, ln.start, n, COMPOSER_FONT_PT)
		if lx < (prev_w + w) * 0.5 do return i
		prev_w = w
		i = n
	}
	return ln.end
}

@(private = "file")
is_word_byte :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b >= 0x80
}

// Word (double click) or paragraph (triple click) around byte index `i`.
text_unit_range :: proc(s: string, i: int, clicks: int) -> (lo, hi: int) {
	p := clamp(i, 0, len(s))
	if clicks >= 3 {
		lo, hi = p, p
		for lo > 0 && s[lo - 1] != '\n' && !quote_tok_at(s, lo - 4) do lo -= 1
		for hi < len(s) && s[hi] != '\n' && !quote_tok_at(s, hi) do hi += 1
		return
	}
	if len(s) == 0 do return 0, 0
	if quote_tok_at(s, p) || p == len(s) || s[p] == '\n' { // past the end of the line's words
		if p == 0 || s[p - 1] == '\n' || quote_tok_at(s, p - 4) do return p, p
		p -= 1
	}
	word := is_word_byte(s[p])
	lo, hi = p, p
	for lo > 0 && is_word_byte(s[lo - 1]) == word && s[lo - 1] != '\n' && !quote_tok_at(s, lo - 4) do lo -= 1
	for hi < len(s) && is_word_byte(s[hi]) == word && s[hi] != '\n' && !quote_tok_at(s, hi) do hi += 1
	return
}

pointer_select :: proc(f: ^Text_Field, anchor, head: int) {
	field_sync_cursor(f)
	f.sel_anchor = clamp(anchor, 0, f.len)
	f.cursor = clamp(head, 0, f.len)
	if f.sel_anchor == f.cursor do f.sel_anchor = -1
	f.stick_bottom = (f.cursor == f.len)
}

@(private = "file")
composer_pointer_event :: proc(app: ^App_State, ev: Event, surface: Edit_Surface) {
	f := g_edit.hit_field
	if f == nil || f != &app.composer_field || surface != .Composer || f.marked_len > 0 {
		g_edit.drag_field = nil
		return
	}
	if ev.kind == .Mouse_Move && (g_edit.drag_field != f || !app.mouse_down) {
		return
	}
	mt_prev := field_cursor(f)
	defer composer_mentions_after(f, mt_prev) // caret never rests inside an @ token (mention_tokens.odin)
	#partial switch ev.kind {
	case .Mouse_Down:
		if !rect_contains(g_edit.hit_r, ev.x, ev.y) {
			g_edit.drag_field = nil
			return
		}
		if composer_quotes_button_hovered(ev.x, ev.y) { // a quote's ✕ or chevron: the caret stays where it is
			g_edit.drag_field = nil
			return
		}
		idx := composer_index_at_point(f, g_edit.hit_r, ev.x, ev.y)
		clicks := int(ev.key)
		if at := clicks >= 2 ? composer_block_at_point(f, g_edit.hit_r, ev.y) : -1; at >= 0 {
			pointer_select(f, at, at + 4)
			g_edit.drag_field = nil
		} else if clicks >= 2 {
			lo, hi := text_unit_range(field_str(f), idx, clicks)
			pointer_select(f, lo, hi)
			g_edit.drag_field = nil
		} else if (ev.mods & MOD_SHIFT) != 0 {
			lo, _, has := field_sel_range(f)
			anchor := has ? (f.sel_anchor >= 0 ? f.sel_anchor : lo) : field_cursor(f)
			pointer_select(f, anchor, idx)
			g_edit.drag_field = f
		} else {
			field_move_cursor(f, idx, false)
			f.sel_anchor = idx // drag extends from here
			g_edit.drag_field = f
		}
		g_edit.owner = .Field
	case .Mouse_Move:
		if g_edit.drag_field == f && app.mouse_down {
			anchor := f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
			pointer_select(f, anchor, composer_index_at_point(f, g_edit.hit_r, ev.x, ev.y))
		}
	case .Mouse_Up:
		if g_edit.drag_field == f && f.sel_anchor == f.cursor do f.sel_anchor = -1
		g_edit.drag_field = nil
	}
}

// Called for every event before app_frame handles it: tracks who owns the selection and records the
// focused field's edits for undo.
edit_observe_event :: proc(app: ^App_State, ev: Event, env: Edit_Env) {
	#partial switch ev.kind {
	case .Mouse_Down:
		g_edit.owner = .Pointer
	case .Text:
		g_edit.owner = .Field
	case .Key_Down:
		if (ev.mods & MOD_SHIFT) != 0 || ((ev.mods & MOD_CMD) != 0 && ev.key == .A) {
			g_edit.owner = .Field
		}
	}
	surface := edit_route_surface(edit_facts(app, env))
	is_passive := ev.kind == .Mouse_Move || ev.kind == .Scroll
	if f, key, _ := edit_surface_field(app, surface); f != nil {
		if !(is_passive && g_edit.passive_ok && g_edit.passive_field == f && g_edit.passive_len == f.len && g_edit.passive_t == app.elapsed_sec) {
			field_history_sync(field_history_for(f, key), app.elapsed_sec)
		}
		if is_passive {
			g_edit.passive_ok = true
			g_edit.passive_field = f
			g_edit.passive_len = f.len
			g_edit.passive_t = app.elapsed_sec
		} else {
			g_edit.passive_ok = false
		}
	} else {
		g_edit.passive_ok = false
	}
	if ev.kind == .Mouse_Down || ev.kind == .Mouse_Move || ev.kind == .Mouse_Up {
		composer_pointer_event(app, ev, surface)
	}
}

@(private = "file")
chat_selection_text :: proc(app: ^App_State) -> string {
	return chat_selected_text(app) // words_keep.odin
}

term_select_all :: proc(ts: ^Term_Session) {
	if ts == nil do return
	sb_cnt := ts.use_alt ? 0 : len(ts.sb_lines)
	sc := term_active_screen(ts)
	if sc == nil || sc.rows <= 0 do return
	// End at the last row with any text, so trailing blank grid rows are not copied.
	last := i64(sb_cnt + sc.rows - 1)
	for last > 0 {
		blank := true
		for cell in term_row_cells_at_abs(ts, last) {
			if cell.ch != 0 && cell.ch != ' ' { blank = false; break }
		}
		if !blank do break
		last -= 1
	}
	ts.selection = Term_Selection{
		active = true,
		anchor = Term_Sel_Point{row = 0, col = 0},
		head   = Term_Sel_Point{row = last, col = sc.cols},
	}
}

@(private = "file")
note_forward_key :: proc(app: ^App_State, ed: ^Note_Editor_State, key: Key_Code, vp: Rect, mods: u32 = MOD_CMD) {
	_, tchg := note_editor_handle_event(ed, Event{kind = .Key_Down, key = key, mods = mods}, vp, app.elapsed_sec)
	if tchg do edit_sync_note_title(app, ed)
}

edit_sync_note_title :: proc(app: ^App_State, ed: ^Note_Editor_State) {
	if len(ed.doc.title) == 0 || app.active_agent < 0 || app.active_agent >= app.agent_count do return
	a := &app.agents[app.active_agent]
	tn := min(len(ed.doc.title), len(a.title_buf))
	copy(a.title_buf[:tn], ed.doc.title[:tn])
	a.title_len = tn
}

edit_dispatch :: proc(app: ^App_State, cmd: Edit_Cmd, env: Edit_Env) -> (res: Edit_Result) {
	if cmd == .None do return
	now := app.elapsed_sec
	surface := edit_route_surface(edit_facts(app, env))
	#partial switch surface {
	case .Terminal:
		ts := app_term_for_agent(app, app.active_agent)
		#partial switch cmd {
		case .Copy, .Cut:
			_ = term_copy_selection(ts)
			res.handled = true
		case .Paste, .Paste_Inline:
			_ = term_paste_clipboard(ts)
			res.handled = true
		case .Select_All:
			term_select_all(ts)
			res.handled = true
		}
		return // ⌘Z / ⌘⇧Z: the legacy handler (reopen / redo closed tab)

	case .Note:
		ed := app_note_for_agent(app, app.active_agent)
		if ed == nil do return
		if note_ask_on(ed) { // the message under the to-do has the keys, ⌘Z too, even with nothing left to undo
			f := &g_note_chat.prompt
			h := field_history_for(f, g_note_chat_seq)
			field_history_sync(h, now)
			if ok, _ := edit_field_apply(f, cmd, true, h, now); ok do g_note_chat.focus = .Message
			res.handled = true
			return
		}
		#partial switch cmd {
		case .Copy:         note_forward_key(app, ed, .C, env.note_vp)
		case .Cut:          note_forward_key(app, ed, .X, env.note_vp)
		case .Paste:        note_forward_key(app, ed, .V, env.note_vp)
		case .Paste_Inline: note_forward_key(app, ed, .V, env.note_vp, MOD_CMD | MOD_SHIFT)
		case .Select_All:   note_forward_key(app, ed, .A, env.note_vp)
		case .Undo, .Redo:
			// Block edits (delete, duplicate, move, indent, table changes) undo as one step each;
			// text being typed undoes first and falls back to them (notes_blocks.odin).
			if note_editor_undo_first(ed) && note_editor_undo(ed, cmd == .Redo, now) {
				res.handled = true
				return
			}
			f, key, _ := edit_surface_field(app, .Note)
			ok := false
			if f != nil {
				h := field_history_for(f, key)
				ok = cmd == .Undo ? field_history_undo(h, now) : field_history_redo(h, now)
			}
			if !ok {
				res.handled = note_editor_undo(ed, cmd == .Redo, now)
				return
			}
			note_editor_after_external_edit(ed, now)
			if ed.editing_title do edit_sync_note_title(app, ed)
		}
		res.handled = true
		return

	case .Diff:
		#partial switch cmd {
		case .Copy, .Cut:
			_ = diff_view_copy(&g_dv)
		case .Select_All:
			diff_view_select_file(&g_dv)
		}
		res.handled = cmd != .Undo && cmd != .Redo
		return

	case .Browser_Page, .Plugin:
		// The page is not focused (Diri chrome is): nothing to edit; leave ⌘Z to the legacy handler.
		res.handled = cmd != .Undo && cmd != .Redo
		return

	case .None:
		// An overlay without a text field (settings, menus) is up: never edit the composer under it.
		if cmd == .Copy do _ = chat_copy_selection(app)
		res.handled = cmd != .Undo && cmd != .Redo
		return
	}

	f, key, allow_nl := edit_surface_field(app, surface)
	if f == nil do return
	h := field_history_for(f, key)
	field_history_sync(h, now)

	if surface == .Composer {
		#partial switch cmd {
		case .Copy, .Cut:
			chat := chat_selection_text(app)
			if g_edit.owner == .Pointer && len(chat) > 0 {
				res.handled = chat_copy_selection(app) // copy_sheen.odin
				return
			}
			if ok, _ := edit_field_apply(f, cmd, allow_nl, h, now); ok {
				res.handled = true
			} else {
				_ = chat_copy_selection(app)
				res.handled = true
			}
			return
		case .Paste:
			// Finder files and screenshots on the pasteboard become attachments, large text becomes a chip.
			if composer_paste_files(app) { // composer_paste.odin
				res.handled = true
				return
			}
			if f == &app.composer_field && composer_paste_as_file(app, false) {
				app.beh.focused_id = ID_COMPOSER_INPUT
				res.handled = true
				return
			}
		case .Paste_Inline:
			// ⌘⇧V / Ctrl+Shift+V: the text goes in as it is, unless the box can't hold it.
			if f == &app.composer_field && composer_paste_as_file(app, true) {
				app.beh.focused_id = ID_COMPOSER_INPUT
				res.handled = true
				return
			}
		case .Undo, .Redo:
			ok, _ := edit_field_apply(f, cmd, allow_nl, h, now)
			if ok {
				composer_context_prune(field_str(f))
				mention_popup_sync(&app.mention_popup, field_str(f), field_cursor(f))
			}
			res.handled = ok // nothing to undo: the legacy handler reopens the last closed tab
			return
		}
	}

	ok, changed := edit_field_apply(f, cmd, allow_nl, h, now)
	res.handled = ok || cmd == .Copy || cmd == .Cut
	if (cmd == .Undo || cmd == .Redo) && !ok do res.handled = false
	if changed {
		field_history_sync(h, now)
		if surface == .Cmd_Palette do res.cmd_field_changed = true
		if surface == .Model_Line do model_line_after_edit(model_catalog_slice())
		if surface == .Model_Picker do model_picker_after_edit(model_catalog_slice())
		if surface == .Diff_Comment && g_df.open && g_df.focused do diff_find_refresh(&g_df, &g_dv)
		if surface == .Composer {
			app.beh.focused_id = ID_COMPOSER_INPUT
			composer_context_prune(field_str(f))
			mention_popup_sync(&app.mention_popup, field_str(f), field_cursor(f))
		}
	}
	return
}

// ── Right-click edit menu ────────────────────────────────────────────────────

EDIT_MENU_HAS_SELECTION :: i32(1)
EDIT_MENU_EDITABLE :: i32(2)
EDIT_MENU_SELECT_ALL :: i32(4)

edit_context_menu_flags :: proc(app: ^App_State, env: Edit_Env) -> (flags: i32, ok: bool) {
	surface := edit_route_surface(edit_facts(app, env))
	#partial switch surface {
	case .Terminal:
		ts := app_term_for_agent(app, app.active_agent)
		if ts == nil || ts.mouse_tracking != .Off do return 0, false // the TUI owns right-click
		flags = EDIT_MENU_EDITABLE | EDIT_MENU_SELECT_ALL
		if term_has_selection(ts) do flags |= EDIT_MENU_HAS_SELECTION
		return flags, true
	case .Browser_Page, .Plugin, .None:
		return 0, false
	case .Diff:
		if g_dv.mode == .Files {
			d := g_fv.doc
			if d == nil || d.kind != .Text do return 0, false
			flags = EDIT_MENU_SELECT_ALL
			if d.reading {
				if fr_has_selection() do flags |= EDIT_MENU_HAS_SELECTION
				return flags, true
			}
			if !d.read_only do flags |= EDIT_MENU_EDITABLE
			if _, _, has := fd_sel(d); has do flags |= EDIT_MENU_HAS_SELECTION
			return flags, true
		}
		flags = EDIT_MENU_SELECT_ALL
		if g_dv.sel.active do flags |= EDIT_MENU_HAS_SELECTION
		return flags, true
	}
	f, _, _ := edit_surface_field(app, surface)
	flags = EDIT_MENU_EDITABLE | EDIT_MENU_SELECT_ALL
	if f != nil && len(field_selected_text(f)) > 0 do flags |= EDIT_MENU_HAS_SELECTION
	if surface == .Composer && len(chat_selection_text(app)) > 0 do flags |= EDIT_MENU_HAS_SELECTION
	if surface == .Note {
		if ed := app_note_for_agent(app, app.active_agent); ed != nil && ed.blk.sel_active {
			flags |= EDIT_MENU_HAS_SELECTION
		}
	}
	return flags, true
}

// Opens the native Cut/Copy/Paste/Select All menu at (x, y) when the focused surface is editable.
edit_open_context_menu :: proc(app: ^App_State, x, y: f32, env: Edit_Env) -> bool {
	flags, ok := edit_context_menu_flags(app, env)
	if !ok do return false
	diri_os_popup_edit_menu(x, y, flags)
	return true
}
