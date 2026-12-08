package diri

import "core:fmt"
import "core:math"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// NATIVE METAL BLOCK NOTES EDITOR UI (1-to-1 Notion Editorial Canvas)
//
// Pure Odin + Direct Metal (0 WebView, 0 per-frame heap allocations, 120fps):
//   - Centered 720pt Notion editorial column + subtle Fluid Functionalism toolbar
//   - Live editable 30pt Page Title + emoji icon
//   - All 14 Notion block types with rich inline Markdown, 2D LaTeX, syntax code,
//     interactive Todo checkboxes, collapsible Toggles, Callouts, and Pipe Tables
//   - Left-margin hover handles (`+` insert/slash & `⋮⋮` drag-to-reorder)
//   - Filterable `/` Slash Command Menu (Basic blocks, Lists & Tasks, Media & Advanced)
//   - Live Markdown shortcuts (`# `, `- `, `[] `, `> `, ```, `---`, `$$`, `/callout `)
//   - Debounced atomic auto-save (0.6s) + live external reload on Agent MCP edits
// ═════════════════════════════════════════════════════════════════════════════

MAX_NOTE_SESSIONS :: 16

NOTE_UNTITLED :: "Untitled note"
NOTE_TITLE_PT :: f32(24.0)
NOTE_TITLE_LH :: f32(32.0)

// True for an empty title or any spelling of the placeholder ("Untitled Note", "Untitled").
note_title_is_default :: proc(t: string) -> bool {
	s := strings.trim_space(t)
	return len(s) == 0 || strings.equal_fold(s, NOTE_UNTITLED) || strings.equal_fold(s, "untitled")
}

// What the title field holds while editing: empty for an untitled note, so typing replaces nothing.
note_title_field_text :: proc(t: string) -> string {
	return note_title_is_default(t) ? "" : t
}

Note_Slash_Item :: struct {
	kind:     Note_Block_Kind,
	title:    string,
	shortcut: string,
	keywords: string,
}

// Labels plus the markdown that makes the same block, so the menu teaches the shortcut. Only
// shortcuts `note_try_markdown_shortcut` really accepts are shown. No icons: the shortcut column
// already says what each block is, and generic icons only guessed at it.
NOTE_SLASH_ITEMS := [14]Note_Slash_Item{
	{kind = .Paragraph,     title = "Text",          shortcut = "",    keywords = "text paragraph p body plain"},
	{kind = .Heading_1,     title = "Heading 1",     shortcut = "#",   keywords = "h1 heading title"},
	{kind = .Heading_2,     title = "Heading 2",     shortcut = "##",  keywords = "h2 heading subtitle"},
	{kind = .Heading_3,     title = "Heading 3",     shortcut = "###", keywords = "h3 heading"},
	{kind = .Bulleted_List, title = "Bullet list",   shortcut = "-",   keywords = "bullet ul unordered list"},
	{kind = .Numbered_List, title = "Numbered list", shortcut = "1.",  keywords = "number ol ordered list"},
	{kind = .Todo_Item,     title = "To-do",         shortcut = "[]",  keywords = "todo task checkbox check"},
	{kind = .Toggle,        title = "Toggle",        shortcut = ">>",  keywords = "toggle collapse details"},
	{kind = .Quote,         title = "Quote",         shortcut = ">",   keywords = "quote blockquote cite"},
	{kind = .Code_Block,    title = "Code",          shortcut = "```", keywords = "code snippet fence"},
	{kind = .Divider,       title = "Divider",       shortcut = "---", keywords = "divider hr rule line separator"},
	{kind = .Callout,       title = "Callout",       shortcut = "",    keywords = "callout note tip info"},
	{kind = .Table,         title = "Table",         shortcut = "",    keywords = "table grid columns rows"},
	{kind = .Math_Equation, title = "Equation",      shortcut = "$$",  keywords = "math latex equation formula"},
}

Note_Slash_Menu_State :: struct {
	open:            bool,
	block_idx:       int,
	slash_byte_pos:  int, // byte offset of '/' inside active_field, or -1 when opened from '+' button
	query:           [64]u8,
	query_len:       int,
	selected:        int,
	hovered:         int,
	filtered:        [16]int,
	filtered_count:  int,
	anchor_x:        f32,
	anchor_y:        f32,
	scroll_y:        f32,
	max_scroll_y:    f32,
	scroll_to_sel:   bool,
}

Note_Block_Geom :: struct {
	block, check, handle, copy_code, add_row, add_col, detail: Rect,
	h:   f32, // last laid-out height (valid while `key` matches)
	key: u64, // content + width fingerprint the height was measured for
	tbl: Note_Table_Geom, // .Table only: cached layout, scroll and hover controls (notes_table.odin)
}

Note_Editor_State :: struct {
	loaded:               bool,
	doc:                  Note_Doc,
	scroll:               Scroll_Area,
	editing_title:        bool,
	title_field:          Text_Field,
	active_block_idx:     int, // -1 when editing title or none
	active_field:         Text_Field,
	editing_detail:       bool, // true when editing a .Toggle block's expanded body
	hovered_block_idx:    int,
	drag_active:          bool,
	drag_src_idx:         int,
	drag_drop_idx:        int,
	drag_start_y:         f32,
	slash:                Note_Slash_Menu_State,
	dirty:                bool,
	last_edit_sec:        f32,
	last_disk_check_sec:  f32,
	saved_flash_sec:      f32,
	agent_sync_flash_sec: f32,

	// Cached hit rects from last draw frame (stack-sized, zero per-frame alloc!)
	title_r:              Rect,
	// Per-block hit rects + cached layout height, one entry per block (grown on demand, never per frame).
	geom:                 [dynamic]Note_Block_Geom,
	block_rect_count:     int,
	slash_item_rects:     [16]Rect,
	slash_popup_r:        Rect,
	add_bottom_r:         Rect,
	toolbar_save_r:       Rect,
	toolbar_copy_md_r:    Rect,
	toolbar_export_r:     Rect,

	// Internal zero-heap interaction tracking
	copied_code_idx:      int,
	copied_code_flash:    f32,
	copied_md_flash:      f32,
	export_flash:         f32,
	content_x:            f32,
	content_w:            f32,
	disk_stamp:           u64, // note_doc_stamp at the last external-change check
	blk:                  Note_Block_Ui, // block selection, marquee, group drag, undo (notes_blocks.odin)
}

// ── Internal Field & Document Sync Helpers ───────────────────────────────────

note_set_field_text :: proc(f: ^Text_Field, text: string, cursor_at_end: bool = true) {
	field_clear(f)
	if len(text) > 0 {
		field_append_text(f, text, allow_newlines = true)
	}
	if cursor_at_end {
		f.cursor = f.len
	} else {
		f.cursor = 0
	}
	f.sel_anchor = -1
	f.cursor_active = true
	f.select_all = false
}

note_commit_active_field :: proc(ed: ^Note_Editor_State) {
	if ed == nil || !ed.loaded do return
	if ed.editing_title {
		t := strings.trim_space(field_str(&ed.title_field))
		if note_title_is_default(t) do t = NOTE_UNTITLED
		if t != ed.doc.title {
			cloned := strings.clone(t)
			delete(ed.doc.title)
			ed.doc.title = cloned
		}
		return
	}
	if ed.active_block_idx >= 0 && ed.active_block_idx < len(ed.doc.blocks) {
		b := &ed.doc.blocks[ed.active_block_idx]
		cur := field_str(&ed.active_field)
		if ed.editing_detail && b.kind == .Toggle {
			if cur != b.detail {
				cloned := strings.clone(cur)
				delete(b.detail)
				b.detail = cloned
			}
		} else {
			if cur != b.text {
				cloned := strings.clone(cur)
				delete(b.text)
				b.text = cloned
			}
		}
	}
}

note_focus_block :: proc(ed: ^Note_Editor_State, idx: int, edit_detail: bool = false, cursor_pos: int = -1) {
	if ed == nil || !ed.loaded do return
	note_commit_active_field(ed)
	ed.editing_title = false
	ed.slash.open = false

	if idx < 0 || idx >= len(ed.doc.blocks) {
		ed.active_block_idx = -1
		ed.editing_detail = false
		field_clear(&ed.active_field)
		return
	}

	b := &ed.doc.blocks[idx]
	ed.active_block_idx = idx
	ed.editing_detail = edit_detail && (b.kind == .Toggle)
	src := ed.editing_detail ? b.detail : b.text
	note_set_field_text(&ed.active_field, src, cursor_pos < 0)
	if cursor_pos >= 0 {
		ed.active_field.cursor = clamp(cursor_pos, 0, ed.active_field.len)
		ed.active_field.sel_anchor = -1
		ed.active_field.cursor_active = true
	}
}

note_mark_dirty :: proc(ed: ^Note_Editor_State, elapsed_sec: f32) {
	if ed == nil do return
	ed.dirty = true
	ed.last_edit_sec = elapsed_sec
	if ed.doc.last_editor != "user" {
		cloned := strings.clone("user")
		delete(ed.doc.last_editor)
		ed.doc.last_editor = cloned
	}
}

@(private = "file")
note_save_now :: proc(ed: ^Note_Editor_State) -> bool {
	if ed == nil || !ed.loaded do return false
	note_commit_active_field(ed)
	if ed.doc.last_editor != "user" {
		cloned := strings.clone("user")
		delete(ed.doc.last_editor)
		ed.doc.last_editor = cloned
	}
	if note_doc_save(&ed.doc) {
		ed.dirty = false
		ed.saved_flash_sec = 1.8
		return true
	}
	return false
}

// ── Public Lifecycle & Sync API ──────────────────────────────────────────────

note_editor_open :: proc(ed: ^Note_Editor_State, note_id: string, title_fallback := "Untitled note", project_path := "") {
	if ed == nil do return
	if ed.loaded {
		if ed.dirty do _ = note_save_now(ed)
		note_doc_destroy(&ed.doc)
	}
	note_editor_free_ui(ed)
	ed^ = Note_Editor_State{
		active_block_idx  = -1,
		hovered_block_idx = -1,
		drag_src_idx      = -1,
		drag_drop_idx     = -1,
		copied_code_idx   = -1,
	}

	fresh := false
	if !note_doc_load(note_id, &ed.doc) {
		note_doc_init(&ed.doc, note_id, note_title_is_default(title_fallback) ? NOTE_UNTITLED : title_fallback, project_path)
		_ = note_insert_block(&ed.doc, 0, .Paragraph, "")
		_ = note_doc_save(&ed.doc)
		fresh = true
	}
	if note_title_is_default(ed.doc.title) && ed.doc.title != NOTE_UNTITLED {
		delete(ed.doc.title)
		ed.doc.title = strings.clone(NOTE_UNTITLED)
	}
	if len(ed.doc.blocks) == 0 {
		_ = note_insert_block(&ed.doc, 0, .Paragraph, "")
	}

	note_set_field_text(&ed.title_field, note_title_field_text(ed.doc.title), true)
	ed.loaded = true
	ed.editing_title = false
	note_focus_block(ed, 0, false, -1)
	if fresh && note_title_is_default(ed.doc.title) {
		// A new note starts in its title, like a new document.
		note_commit_active_field(ed)
		ed.active_block_idx = -1
		ed.editing_title = true
	}
}

// Per-block layout caches, selection and undo history.
note_editor_free_ui :: proc(ed: ^Note_Editor_State) {
	for &g in ed.geom do note_table_geom_destroy(&g.tbl)
	delete(ed.geom)
	ed.geom = nil
	note_block_ui_destroy(&ed.blk)
}

note_editor_destroy :: proc(ed: ^Note_Editor_State) {
	if ed == nil do return
	if ed.loaded {
		if ed.dirty do _ = note_save_now(ed)
		note_doc_destroy(&ed.doc)
	}
	note_editor_free_ui(ed)
	ed^ = Note_Editor_State{
		active_block_idx  = -1,
		hovered_block_idx = -1,
		drag_src_idx      = -1,
		drag_drop_idx     = -1,
		copied_code_idx   = -1,
	}
}

note_editor_sync_disk :: proc(ed: ^Note_Editor_State, elapsed_sec: f32) {
	if ed == nil || !ed.loaded do return

	// 1. Silent debounced atomic auto-save (~0.35s after last user edit)
	if ed.dirty && (elapsed_sec - ed.last_edit_sec) >= 0.35 {
		_ = note_save_now(ed)
		return
	}

	// 2. Live external reload when an Agent MCP call bumps disk version
	if !ed.dirty && (elapsed_sec - ed.last_disk_check_sec) >= 0.75 {
		ed.last_disk_check_sec = elapsed_sec
		stamp := note_doc_stamp(ed.doc.id)
		if stamp == ed.disk_stamp do return // unchanged on disk: no read, no parse
		ed.disk_stamp = stamp
		if disk_ver, ok := note_doc_peek_version(ed.doc.id); ok && disk_ver > ed.doc.version {
			fresh: Note_Doc
			if note_doc_load(ed.doc.id, &fresh) {
				prev_block_id := ""
				if ed.active_block_idx >= 0 && ed.active_block_idx < len(ed.doc.blocks) {
					prev_block_id = strings.clone(ed.doc.blocks[ed.active_block_idx].id, context.temp_allocator)
				}
				was_title := ed.editing_title
				was_detail := ed.editing_detail

				note_doc_destroy(&ed.doc)
				ed.doc = fresh
				note_bsel_clear(ed)
				note_set_field_text(&ed.title_field, note_title_field_text(ed.doc.title), true)

				if was_title {
					ed.editing_title = true
					ed.active_block_idx = -1
				} else if len(prev_block_id) > 0 {
					new_idx := note_find_block(&ed.doc, prev_block_id)
					if new_idx < 0 && len(ed.doc.blocks) > 0 {
						new_idx = clamp(ed.active_block_idx, 0, len(ed.doc.blocks) - 1)
					}
					ed.active_block_idx = -1
					if new_idx >= 0 {
						note_focus_block(ed, new_idx, was_detail, -1)
					}
				} else {
					ed.active_block_idx = -1
				}
				ed.slash.open = false
				ed.agent_sync_flash_sec = 2.8
			} else {
				note_doc_destroy(&fresh)
			}
		}
	}
}

// ── Slash Command Menu Logic ─────────────────────────────────────────────────

@(private = "file")
note_slash_query_str :: proc(sm: ^Note_Slash_Menu_State) -> string {
	if sm == nil || sm.query_len <= 0 do return ""
	return string(sm.query[:sm.query_len])
}

@(private = "file")
note_slash_refresh :: proc(sm: ^Note_Slash_Menu_State) {
	if sm == nil do return
	q := note_slash_query_str(sm)
	sm.filtered_count = 0
	for item, idx in NOTE_SLASH_ITEMS {
		if len(q) == 0 ||
		   contains_ci(item.title, q) ||
		   contains_ci(item.keywords, q) ||
		   contains_ci(item.shortcut, q) {
			if sm.filtered_count < len(sm.filtered) {
				sm.filtered[sm.filtered_count] = idx
				sm.filtered_count += 1
			}
		}
	}
	if sm.filtered_count == 0 {
		sm.selected = 0
	} else {
		sm.selected = clamp(sm.selected, 0, sm.filtered_count - 1)
	}
	sm.hovered = -1
	sm.scroll_y = 0
	sm.scroll_to_sel = true
}

@(private = "file")
note_slash_open :: proc(ed: ^Note_Editor_State, block_idx, slash_byte_pos: int, ax, ay: f32) {
	ed.slash = Note_Slash_Menu_State{
		open           = true,
		block_idx      = block_idx,
		slash_byte_pos = slash_byte_pos,
		selected       = 0,
		hovered        = -1,
		anchor_x       = ax,
		anchor_y       = ay,
	}
	note_slash_refresh(&ed.slash)
}

@(private = "file")
note_slash_apply_selected :: proc(ed: ^Note_Editor_State, elapsed_sec: f32) -> bool {
	if ed == nil || !ed.slash.open || ed.slash.filtered_count <= 0 do return false
	sel := clamp(ed.slash.selected, 0, ed.slash.filtered_count - 1)
	item := NOTE_SLASH_ITEMS[ed.slash.filtered[sel]]
	bi := ed.slash.block_idx
	from_plus := ed.slash.slash_byte_pos < 0

	// Remove `/<query>` from active_field if triggered inline
	if !from_plus && ed.active_block_idx == bi && bi >= 0 && bi < len(ed.doc.blocks) {
		spos := clamp(ed.slash.slash_byte_pos, 0, ed.active_field.len)
		cpos := field_cursor(&ed.active_field)
		if cpos > spos {
			_ = field_delete_range(&ed.active_field, spos, cpos)
		}
		note_commit_active_field(ed)
	} else {
		note_commit_active_field(ed)
	}

	ed.slash.open = false

	target_idx := bi
	insert_new := false
	if from_plus {
		// `+` button: convert current empty paragraph, otherwise insert right below
		if bi >= 0 && bi < len(ed.doc.blocks) && ed.doc.blocks[bi].kind == .Paragraph && len(strings.trim_space(ed.doc.blocks[bi].text)) == 0 {
			target_idx = bi
		} else {
			target_idx = clamp(bi + 1, 0, len(ed.doc.blocks))
			insert_new = true
		}
	} else if bi < 0 || bi >= len(ed.doc.blocks) {
		target_idx = len(ed.doc.blocks)
		insert_new = true
	}

	starter_text := ""
	if item.kind == .Table {
		starter_text = "Column 1 | Column 2\nValue 1 | Value 2"
	}

	if insert_new {
		_ = note_insert_block(
			&ed.doc,
			target_idx,
			item.kind,
			text = starter_text,
			lang = (item.kind == .Code_Block) ? "text" : "",
			icon = (item.kind == .Callout) ? "💡" : "",
		)
		if item.kind == .Toggle {
			ed.doc.blocks[target_idx].collapsed = false
		}
	} else {
		b := &ed.doc.blocks[target_idx]
		b.kind = item.kind
		if item.kind == .Code_Block && len(b.lang) == 0 {
			delete(b.lang)
			b.lang = strings.clone("text")
		}
		if item.kind == .Callout && len(b.icon) == 0 {
			delete(b.icon)
			b.icon = strings.clone("💡")
		}
		if item.kind == .Toggle {
			b.collapsed = false
		}
		if item.kind == .Table && len(strings.trim_space(b.text)) == 0 {
			delete(b.text)
			b.text = strings.clone(starter_text)
		}
		if item.kind == .Divider {
			delete(b.text)
			b.text = strings.clone("")
		}
	}

	if item.kind == .Divider {
		// Ensure a fresh editable paragraph exists right below the divider
		next_i := target_idx + 1
		if next_i >= len(ed.doc.blocks) || ed.doc.blocks[next_i].kind != .Paragraph {
			_ = note_insert_block(&ed.doc, next_i, .Paragraph, "")
		}
		note_focus_block(ed, next_i, false, 0)
	} else {
		note_focus_block(ed, target_idx, false, -1)
	}

	note_mark_dirty(ed, elapsed_sec)
	return true
}

// ── Inline Formatting & Table Helpers ────────────────────────────────────────

@(private = "file")
note_toggle_inline_wrap :: proc(f: ^Text_Field, delim: string) -> bool {
	if f == nil || len(delim) == 0 do return false
	dlen := len(delim)
	lo, hi, has_sel := field_sel_range(f)
	if !has_sel {
		c := field_cursor(f)
		pair_buf: [16]u8
		if dlen * 2 > len(pair_buf) do return false
		copy(pair_buf[:dlen], delim)
		copy(pair_buf[dlen:dlen * 2], delim)
		if !field_append_text(f, string(pair_buf[:dlen * 2]), false) do return false
		field_move_cursor(f, c + dlen, false)
		return true
	}

	s := field_str(f)
	// Case 1: surrounding bytes outside selection are already `delim` -> unwrap
	if lo >= dlen && hi + dlen <= len(s) && s[lo - dlen:lo] == delim && s[hi:hi + dlen] == delim {
		_ = field_delete_range(f, hi, hi + dlen)
		_ = field_delete_range(f, lo - dlen, lo)
		f.sel_anchor = lo - dlen
		f.cursor = hi - dlen
		f.cursor_active = true
		return true
	}
	// Case 2: selection itself starts & ends with `delim` -> unwrap
	if hi - lo >= dlen * 2 && s[lo:lo + dlen] == delim && s[hi - dlen:hi] == delim {
		_ = field_delete_range(f, hi - dlen, hi)
		_ = field_delete_range(f, lo, lo + dlen)
		f.sel_anchor = lo
		f.cursor = hi - dlen * 2
		f.cursor_active = true
		return true
	}
	// Case 3: wrap selection with `delim`
	inner := strings.clone(s[lo:hi], context.temp_allocator)
	wrapped := fmt.tprintf("%s%s%s", delim, inner, delim)
	_ = field_delete_range(f, lo, hi)
	if field_append_text(f, wrapped, true) {
		f.sel_anchor = lo + dlen
		f.cursor = lo + dlen + len(inner)
		f.cursor_active = true
		return true
	}
	return false
}

note_table_add_row :: proc(b: ^Note_Block) {
	if b == nil do return
	cols := note_table_col_count(b.text)
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, b.text)
	if len(b.text) > 0 do strings.write_byte(&sb, '\n')
	for ci in 1 ..< cols do strings.write_string(&sb, " | ")
	cloned := strings.clone(strings.to_string(sb))
	delete(b.text)
	b.text = cloned
}

// Appends an empty column (header and cells). A table that has dragged widths gives it a default.
note_table_add_col :: proc(b: ^Note_Block) {
	if b == nil do return
	cols := note_table_col_count(b.text)
	if cols >= NOTE_TBL_MAX_COLS do return
	lines := strings.split_lines(b.text, context.temp_allocator)
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	if len(strings.trim_space(b.text)) == 0 {
		strings.write_string(&sb, "Column 1 | Column 2\nValue 1 | Value 2")
	} else {
		cells: [NOTE_TBL_MAX_COLS]string
		for ln, ri in lines {
			if ri > 0 do strings.write_byte(&sb, '\n')
			// Pad short rows so the new cell lands in the new column.
			cn := note_table_cells(ln, cells[:cols])
			strings.write_string(&sb, ln)
			for _ in cn ..< cols do strings.write_string(&sb, " | ")
			strings.write_string(&sb, " | ")
		}
		if b.col_widths[0] > 0 do b.col_widths[cols] = 140
	}
	cloned := strings.clone(strings.to_string(sb))
	delete(b.text)
	b.text = cloned
}

// ── Text Wrapping & Hit-Testing Helpers ──────────────────────────────────────

@(private = "file")
note_wrap_lines_with_trailing :: proc(text: string, max_w, size_pt: f32, style: Font_Style, out_lines: []Wrapped_Line) -> int {
	if len(out_lines) == 0 do return 0
	if len(text) == 0 {
		out_lines[0] = Wrapped_Line{0, 0, 0}
		return 1
	}
	n := wrap_text_lines(text, max_w, size_pt, style, out_lines)
	if n == 0 {
		out_lines[0] = Wrapped_Line{0, 0, 0}
		return 1
	}
	if text[len(text) - 1] == '\n' && n < len(out_lines) {
		out_lines[n] = Wrapped_Line{len(text), len(text), 0}
		n += 1
	}
	return n
}

note_block_typography :: proc(kind: Note_Block_Kind, sm: Size_Metrics) -> (size_pt, line_h: f32, style: Font_Style) {
	switch kind {
	case .Heading_1:     return 24.0, 32.0, .Semibold
	case .Heading_2:     return 19.5, 27.0, .Semibold
	case .Heading_3:     return 16.0, 23.0, .Medium
	case .Code_Block:    return 12.5, 19.0, .Mono
	case .Table:         return 12.5, 19.0, .Mono
	case .Math_Equation: return 12.5, 19.0, .Mono
	case .Quote:         return sm.body_pt + 1.0, 22.5, .Italic
	case .Paragraph, .Bulleted_List, .Numbered_List, .Todo_Item, .Toggle, .Callout, .Divider:
		return sm.body_pt + 1.0, 22.5, .Regular
	}
	return sm.body_pt + 1.0, 22.5, .Regular
}

@(private = "file")
note_block_is_multiline_enter :: proc(b: ^Note_Block, editing_detail: bool) -> bool {
	if b == nil do return false
	if editing_detail && b.kind == .Toggle do return true
	return b.kind == .Code_Block || b.kind == .Table || b.kind == .Math_Equation
}

@(private = "file")
note_key_char_lower :: proc(ev: Event) -> u8 {
	if ev.text_len <= 0 do return 0
	ch := ev.text[0]
	if ch >= 'A' && ch <= 'Z' do ch += 32
	return ch
}

// ── Interactive Event Handler ────────────────────────────────────────────────

note_editor_handle_event :: proc(
	ed: ^Note_Editor_State,
	ev: Event,
	vp: Rect,
	elapsed_sec: f32,
) -> (consumed: bool, title_changed: bool) {
	if ed == nil || !ed.loaded do return false, false

	body_vp := vp

	// 1. Scrollbar drag & wheel (slash menu wheel takes priority when open & hovered!)
	#partial switch ev.kind {
	case .Scroll:
		if ed.slash.open && rect_contains(ed.slash_popup_r, ev.x, ev.y) {
			if ed.slash.max_scroll_y > 0.5 {
				ed.slash.scroll_y = clamp(ed.slash.scroll_y - ev.dy, 0.0, ed.slash.max_scroll_y)
			}
			ed.slash.scroll_to_sel = false
			return true, false
		}
		if rect_contains(vp, ev.x, ev.y) {
			if note_table_scroll(ed, ev) do return true, false
			scroll_area_wheel(&ed.scroll, ev.dy, body_vp.h)
			return true, false
		}
		return false, false

	case .Mouse_Move:
		if scroll_area_pointer_move(&ed.scroll, body_vp, ev.y) {
			return true, false
		}
		if note_table_mouse_move(ed, ev.x, ev.y) do return true, false
		if note_press_move(ed, ev.x, ev.y) do return true, false
		if ed.drag_active {
			cnt := min(ed.block_rect_count, len(ed.doc.blocks))
			drop_idx := cnt - 1
			for i in 0 ..< cnt {
				br := ed.geom[i].block
				if ev.y < br.y + br.h * 0.5 {
					drop_idx = i
					break
				}
			}
			ed.drag_drop_idx = clamp(drop_idx, 0, max(0, cnt - 1))
			return true, false
		}
		if ed.slash.open && rect_contains(ed.slash_popup_r, ev.x, ev.y) {
			ed.slash.hovered = -1
			for i in 0 ..< ed.slash.filtered_count {
				if rect_contains(ed.slash_item_rects[i], ev.x, ev.y) {
					ed.slash.hovered = i
					ed.slash.selected = i
					break
				}
			}
			return true, false
		}
		return false, false

	case .Mouse_Up:
		scroll_area_pointer_up(&ed.scroll)
		if note_table_mouse_up(ed, elapsed_sec) do return true, false
		if ed.drag_active {
			lo, hi := ed.blk.drag_lo, ed.blk.drag_hi
			dst := ed.drag_drop_idx
			group := ed.blk.sel_active
			ed.drag_active = false
			ed.drag_src_idx = -1
			ed.drag_drop_idx = -1
			ed.blk.drag_lo, ed.blk.drag_hi = -1, -1
			if lo >= 0 && hi < len(ed.doc.blocks) && dst >= 0 && dst < len(ed.doc.blocks) {
				if new_lo := note_group_drop_target(lo, hi, dst); new_lo >= 0 {
					_ = note_bsel_move_to(ed, lo, hi, new_lo, group, elapsed_sec)
				}
			}
			return true, false
		}
		switch note_press_end(ed) {
		case .None:
		case .Block:
			return true, false
		case .Empty:
			note_click_empty(ed, ev.x, ev.y, elapsed_sec)
			return true, false
		}
		return false, false

	case .Mouse_Down:
		if !rect_contains(vp, ev.x, ev.y) {
			if ed.slash.open {
				ed.slash.open = false
			}
			return false, false
		}

		// Slash menu click takes priority over everything underneath
		if ed.slash.open {
			if rect_contains(ed.slash_popup_r, ev.x, ev.y) {
				for i in 0 ..< ed.slash.filtered_count {
					if rect_contains(ed.slash_item_rects[i], ev.x, ev.y) {
						ed.slash.selected = i
						_ = note_slash_apply_selected(ed, elapsed_sec)
						return true, false
					}
				}
				return true, false
			}
			ed.slash.open = false
		}

		// Scrollbar click/drag
		if scroll_area_pointer_down(&ed.scroll, body_vp, ev.x, ev.y) {
			return true, false
		}

		// Editable Page Title click
		if rect_contains(ed.title_r, ev.x, ev.y) {
			note_commit_active_field(ed)
			ed.active_block_idx = -1
			ed.editing_detail = false
			ed.editing_title = true
			note_set_field_text(&ed.title_field, note_title_field_text(ed.doc.title), true)
			// Place caret at clicked X position
			rel_x := ev.x - ed.title_r.x
			if rel_x >= 0 {
				pos := words_byte_for_x(field_str(&ed.title_field), rel_x, NOTE_TITLE_PT, .Semibold)
				field_move_cursor(&ed.title_field, pos, false)
			}
			return true, false
		}

		// Block-level controls & content clicks
		cnt := min(ed.block_rect_count, len(ed.doc.blocks))

		// Shift-click extends a block selection (or starts one from the block being edited).
		if (ev.mods & MOD_SHIFT) != 0 {
			if hit := note_block_at_y(ed, ev.y); hit >= 0 {
				anchor := hit
				if ed.blk.sel_active {
					anchor = ed.blk.sel_anchor
				} else if ed.active_block_idx >= 0 && ed.active_block_idx < len(ed.doc.blocks) && ed.active_block_idx != hit {
					anchor = ed.active_block_idx
				}
				if anchor != hit || ed.blk.sel_active {
					note_bsel_set(ed, anchor, hit)
					return true, false
				}
			}
		}

		for i in 0 ..< cnt {
			// Left-margin grip -> drag to reorder (every selected block when this one is selected)
			if ed.geom[i].handle.w > 0 && rect_contains(ed.geom[i].handle, ev.x, ev.y) {
				note_commit_active_field(ed)
				if lo, hi, ok := note_bsel_range(ed); ok && i >= lo && i <= hi {
					ed.blk.drag_lo, ed.blk.drag_hi = lo, hi
				} else {
					note_bsel_clear(ed)
					ed.blk.drag_lo, ed.blk.drag_hi = i, i
				}
				ed.drag_active = true
				ed.drag_src_idx = i
				ed.drag_drop_idx = i
				ed.drag_start_y = ev.y
				return true, false
			}
		}
		note_bsel_clear(ed)

		for i in 0 ..< cnt {
			// Todo checkbox OR Toggle chevron
			if ed.geom[i].check.w > 0 && rect_contains(ed.geom[i].check, ev.x, ev.y) {
				b := &ed.doc.blocks[i]
				if b.kind == .Todo_Item {
					b.checked = !b.checked
					note_mark_dirty(ed, elapsed_sec)
					return true, false
				}
				if b.kind == .Toggle {
					if ed.active_block_idx == i && ed.editing_detail {
						note_commit_active_field(ed)
					}
					b.collapsed = !b.collapsed
					if b.collapsed && ed.active_block_idx == i && ed.editing_detail {
						note_focus_block(ed, i, false, -1)
					}
					note_mark_dirty(ed, elapsed_sec)
					return true, false
				}
			}
			// Code block Copy button
			if ed.geom[i].copy_code.w > 0 && rect_contains(ed.geom[i].copy_code, ev.x, ev.y) {
				if ed.active_block_idx == i do note_commit_active_field(ed)
				txt := ed.doc.blocks[i].text
				when ODIN_OS == .Darwin {
					if len(txt) > 0 {
						diri_os_clipboard_set(raw_data(txt), i32(len(txt)))
					}
				}
				ed.copied_code_idx = i
				ed.copied_code_flash = 1.6
				return true, false
			}
			// Table edges, grips and column borders
			if note_table_mouse_down(ed, i, ev, elapsed_sec) do return true, false
			// Toggle expanded detail body click
			if ed.geom[i].detail.w > 0 && rect_contains(ed.geom[i].detail, ev.x, ev.y) {
				note_focus_block(ed, i, true, -1)
				return true, false
			}
			// Main block body click
			if rect_contains(ed.geom[i].block, ev.x, ev.y) {
				b := &ed.doc.blocks[i]
				note_focus_block(ed, i, false, -1)
				// Approximate horizontal caret placement for single-line text blocks
				if b.kind != .Code_Block && b.kind != .Table && b.kind != .Math_Equation && b.kind != .Divider {
					sm_def := size_metrics(.Default)
					pt, _, st := note_block_typography(b.kind, sm_def)
					indent_px := f32(clamp(b.indent, 0, 4)) * 22.0
					left_pad: f32 = 4.0
					if b.kind == .Bulleted_List || b.kind == .Numbered_List || b.kind == .Todo_Item || b.kind == .Toggle {
						left_pad = 24.0 + indent_px
					} else if b.kind == .Quote {
						left_pad = 16.0
					} else if b.kind == .Callout {
						left_pad = 40.0
					}
					rel_x := ev.x - (ed.geom[i].block.x + left_pad)
					if rel_x >= 0 && strings.index_byte(b.text, '\n') < 0 {
						pos := words_byte_for_x(field_str(&ed.active_field), rel_x, pt, st)
						field_move_cursor(&ed.active_field, pos, false)
					}
				}
				note_press_begin(ed, .Block, i, ev.x, ev.y)
				return true, false
			}
		}

		// Open space (margins, gaps, below the last block): a click acts on release, a drag
		// draws a selection rectangle.
		if rect_contains(ed.add_bottom_r, ev.x, ev.y) || rect_contains(body_vp, ev.x, ev.y) {
			note_press_begin(ed, .Empty, -1, ev.x, ev.y)
			return true, false
		}
		return false, false
	}

	// 2. Keyboard / Text / IME editing
	if ev.kind != .Key_Down && ev.kind != .Text && ev.kind != .IME_Marked {
		return false, false
	}

	// Selected blocks (and Esc / ⌘A from text into a block selection)
	if note_bsel_handle_key(ed, ev, elapsed_sec) do return true, false

	// Handle Slash Command Menu keyboard navigation first
	if ed.slash.open {
		if ev.kind == .Key_Down {
			#partial switch ev.key {
			case .Escape:
				ed.slash.open = false
				return true, false
			case .Up:
				if ed.slash.filtered_count > 0 {
					ed.slash.selected = (ed.slash.selected + ed.slash.filtered_count - 1) % ed.slash.filtered_count
					ed.slash.scroll_to_sel = true
				}
				return true, false
			case .Down:
				if ed.slash.filtered_count > 0 {
					ed.slash.selected = (ed.slash.selected + 1) % ed.slash.filtered_count
					ed.slash.scroll_to_sel = true
				}
				return true, false
			case .Enter, .Tab:
				if ed.slash.filtered_count > 0 {
					_ = note_slash_apply_selected(ed, elapsed_sec)
					return true, false
				}
				ed.slash.open = false
				return true, false
			case .Backspace:
				if ed.slash.slash_byte_pos < 0 {
					if ed.slash.query_len > 0 {
						pop_utf8_rune(ed.slash.query[:], &ed.slash.query_len)
						note_slash_refresh(&ed.slash)
					} else {
						ed.slash.open = false
					}
					return true, false
				}
				// Inline `/` mode: delete char in active_field and resync query
				_ = field_handle_event(&ed.active_field, ev)
				note_commit_active_field(ed)
				note_mark_dirty(ed, elapsed_sec)
				c := field_cursor(&ed.active_field)
				if c <= ed.slash.slash_byte_pos || ed.slash.slash_byte_pos >= ed.active_field.len || ed.active_field.buf[ed.slash.slash_byte_pos] != '/' {
					ed.slash.open = false
				} else {
					q := string(ed.active_field.buf[ed.slash.slash_byte_pos + 1:c])
					qn := min(len(q), len(ed.slash.query))
					copy(ed.slash.query[:qn], q[:qn])
					ed.slash.query_len = qn
					note_slash_refresh(&ed.slash)
				}
				return true, false
			}
		} else if ev.kind == .Text {
			ev_local := ev
			n := int(ev_local.text_len)
			if n > 0 {
				txt := string(ev_local.text[:n])
				if ed.slash.slash_byte_pos < 0 {
					// Opened via `+` button: type straight into menu filter query
					avail := len(ed.slash.query) - ed.slash.query_len
					ins := min(len(txt), avail)
					if ins > 0 {
						copy(ed.slash.query[ed.slash.query_len:ed.slash.query_len + ins], txt[:ins])
						ed.slash.query_len += ins
						note_slash_refresh(&ed.slash)
					}
					return true, false
				}
				// Inline `/` mode: append to field & filter
				_ = field_append_text(&ed.active_field, txt, false)
				note_commit_active_field(ed)
				note_mark_dirty(ed, elapsed_sec)
				c := field_cursor(&ed.active_field)
				if c > ed.slash.slash_byte_pos {
					q := string(ed.active_field.buf[ed.slash.slash_byte_pos + 1:c])
					// Allow `/callout ` shortcut to pass through seamlessly
					if txt == " " {
						if k, rest, chk, lang, matched := note_try_markdown_shortcut(field_str(&ed.active_field)); matched {
							ed.slash.open = false
							b := &ed.doc.blocks[ed.active_block_idx]
							b.kind = k
							b.checked = chk
							if len(lang) > 0 {
								delete(b.lang)
								b.lang = strings.clone(lang)
							}
							if k == .Callout && len(b.icon) == 0 {
								delete(b.icon)
								b.icon = strings.clone("💡")
							}
							note_set_field_text(&ed.active_field, rest, true)
							note_commit_active_field(ed)
							return true, false
						}
					}
					qn := min(len(q), len(ed.slash.query))
					copy(ed.slash.query[:qn], q[:qn])
					ed.slash.query_len = qn
					note_slash_refresh(&ed.slash)
					if ed.slash.filtered_count == 0 && (txt == " " || len(q) > 18) {
						ed.slash.open = false
					}
				} else {
					ed.slash.open = false
				}
				return true, false
			}
		}
	}

	// Global Note Editor Cmd shortcuts (`⌘S`, `⌘⇧↑`, `⌘⇧↓`, `⌘B`, `⌘I`, `⌘E`, `⌘C`, `⌘X`, `⌘V`)
	if ev.kind == .Key_Down {
		has_cmd := (ev.mods & MOD_CMD) != 0
		has_shift := (ev.mods & MOD_SHIFT) != 0
		has_alt := (ev.mods & MOD_ALT) != 0
		ch := note_key_char_lower(ev)

		// ⌘S: Immediate atomic save
		if has_cmd && !has_alt && ch == 's' {
			_ = note_save_now(ed)
			return true, false
		}

		// ⌘⇧↑ / ⌘⇧↓: Move active block up / down
		if has_cmd && has_shift && !ed.editing_title && ed.active_block_idx >= 0 && ed.active_block_idx < len(ed.doc.blocks) {
			if ev.key == .Up && ed.active_block_idx > 0 {
				note_commit_active_field(ed)
				if note_move_block(&ed.doc, ed.active_block_idx, ed.active_block_idx - 1) {
					ed.active_block_idx -= 1
					note_mark_dirty(ed, elapsed_sec)
				}
				return true, false
			}
			if ev.key == .Down && ed.active_block_idx + 1 < len(ed.doc.blocks) {
				note_commit_active_field(ed)
				if note_move_block(&ed.doc, ed.active_block_idx, ed.active_block_idx + 1) {
					ed.active_block_idx += 1
					note_mark_dirty(ed, elapsed_sec)
				}
				return true, false
			}
		}

		// Inline Markdown formatting: ⌘B (`**bold**`), ⌘I (`*italic*`), ⌘E (`` `code` ``)
		if has_cmd && !has_alt && !ed.editing_title && ed.active_block_idx >= 0 && ed.active_block_idx < len(ed.doc.blocks) {
			if ev.key == .B || ch == 'b' {
				if note_toggle_inline_wrap(&ed.active_field, "**") {
					note_commit_active_field(ed)
					note_mark_dirty(ed, elapsed_sec)
				}
				return true, false
			}
			if ch == 'i' {
				if note_toggle_inline_wrap(&ed.active_field, "*") {
					note_commit_active_field(ed)
					note_mark_dirty(ed, elapsed_sec)
				}
				return true, false
			}
			if ch == 'e' {
				if note_toggle_inline_wrap(&ed.active_field, "`") {
					note_commit_active_field(ed)
					note_mark_dirty(ed, elapsed_sec)
				}
				return true, false
			}
		}

		// Native macOS Clipboard Copy / Cut / Paste on active Text_Field
		when ODIN_OS == .Darwin {
			if has_cmd && !has_alt {
				target_f: ^Text_Field = nil
				if ed.editing_title {
					target_f = &ed.title_field
				} else if ed.active_block_idx >= 0 {
					target_f = &ed.active_field
				}
				if target_f != nil {
					if ev.key == .C {
						sel_txt := field_selected_text(target_f)
						payload := len(sel_txt) > 0 ? sel_txt : field_str(target_f)
						if len(payload) > 0 {
							diri_os_clipboard_set(raw_data(payload), i32(len(payload)))
						}
						return true, false
					}
					if ev.key == .X {
						sel_txt := field_selected_text(target_f)
						if len(sel_txt) > 0 {
							diri_os_clipboard_set(raw_data(sel_txt), i32(len(sel_txt)))
							_ = field_delete_selection(target_f)
							note_commit_active_field(ed)
							note_mark_dirty(ed, elapsed_sec)
							return true, ed.editing_title
						}
						return true, false
					}
					if ev.key == .V {
						pbuf: [4096]u8
						pn := int(diri_os_clipboard_get(raw_data(pbuf[:]), i32(len(pbuf))))
						if pn > 0 {
							allow_nl := !ed.editing_title && ed.active_block_idx >= 0 && ed.active_block_idx < len(ed.doc.blocks) &&
								note_block_is_multiline_enter(&ed.doc.blocks[ed.active_block_idx], ed.editing_detail)
							if field_append_text(target_f, string(pbuf[:pn]), allow_newlines = allow_nl) {
								note_commit_active_field(ed)
								note_mark_dirty(ed, elapsed_sec)
								return true, ed.editing_title
							}
						}
						return true, false
					}
				}
			}
		}
	}

	// 3. Title Editing Events
	if ed.editing_title {
		if ev.kind == .Key_Down {
			if ev.key == .Enter || ev.key == .Down {
				note_commit_active_field(ed)
				if len(ed.doc.blocks) == 0 {
					_ = note_insert_block(&ed.doc, 0, .Paragraph, "")
				}
				note_focus_block(ed, 0, false, 0)
				return true, true
			}
			if ev.key == .Escape {
				note_commit_active_field(ed)
				ed.editing_title = false
				return true, true
			}
		}
		if field_handle_event(&ed.title_field, ev) {
			note_commit_active_field(ed)
			note_mark_dirty(ed, elapsed_sec)
			return true, true
		}
		return false, false
	}

	// Ensure a block is focused if user begins typing directly
	if ed.active_block_idx < 0 || ed.active_block_idx >= len(ed.doc.blocks) {
		if ev.kind == .Text {
			if len(ed.doc.blocks) == 0 {
				_ = note_insert_block(&ed.doc, 0, .Paragraph, "")
			}
			note_focus_block(ed, len(ed.doc.blocks) - 1, false, -1)
		} else {
			return false, false
		}
	}

	b := &ed.doc.blocks[ed.active_block_idx]

	// 4. Block-Specific Key Handling (Enter, Backspace, Tab, Up/Down)
	if ev.kind == .Key_Down {
		has_shift := (ev.mods & MOD_SHIFT) != 0
		has_cmd := (ev.mods & MOD_CMD) != 0
		has_alt := (ev.mods & MOD_ALT) != 0

		// Tab / Shift+Tab: indent/outdent lists & todos, or 2-space tab inside code blocks
		if ev.key == .Tab && !has_cmd {
			if b.kind == .Bulleted_List || b.kind == .Numbered_List || b.kind == .Todo_Item {
				new_ind := has_shift ? max(0, b.indent - 1) : min(4, b.indent + 1)
				if new_ind != b.indent {
					b.indent = new_ind
					note_mark_dirty(ed, elapsed_sec)
				}
				return true, false
			}
			if b.kind == .Code_Block && !has_shift {
				if field_append_text(&ed.active_field, "  ", true) {
					note_commit_active_field(ed)
					note_mark_dirty(ed, elapsed_sec)
				}
				return true, false
			}
			return true, false
		}

		// Enter: newline in code/table/math or Shift+Enter; otherwise split block or continue list
		if ev.key == .Enter {
			// Cmd+Enter exits code/table/math/toggle-detail straight into a new paragraph below
			if has_cmd {
				note_commit_active_field(ed)
				next_i := ed.active_block_idx + 1
				_ = note_insert_block(&ed.doc, next_i, .Paragraph, "")
				note_focus_block(ed, next_i, false, 0)
				note_mark_dirty(ed, elapsed_sec)
				return true, false
			}
			if has_shift || note_block_is_multiline_enter(b, ed.editing_detail) {
				if field_append_text(&ed.active_field, "\n", allow_newlines = true) {
					note_commit_active_field(ed)
					note_mark_dirty(ed, elapsed_sec)
				}
				return true, false
			}

			// Toggle header Enter -> open toggle & move into detail body if empty detail, else new paragraph
			if b.kind == .Toggle && !ed.editing_detail {
				note_commit_active_field(ed)
				if !b.collapsed {
					note_focus_block(ed, ed.active_block_idx, true, 0)
					return true, false
				}
			}

			// Empty list/todo item Enter -> outdent or revert to paragraph (classic Notion UX!)
			if (b.kind == .Bulleted_List || b.kind == .Numbered_List || b.kind == .Todo_Item) && ed.active_field.len == 0 {
				if b.indent > 0 {
					b.indent -= 1
				} else {
					b.kind = .Paragraph
					b.checked = false
				}
				note_mark_dirty(ed, elapsed_sec)
				return true, false
			}

			// Split current block text at caret into [left] and [right]
			_ = field_delete_selection(&ed.active_field)
			c := field_cursor(&ed.active_field)
			full := field_str(&ed.active_field)
			left := strings.clone(full[:c], context.temp_allocator)
			right := strings.clone(full[c:], context.temp_allocator)

			next_kind: Note_Block_Kind = .Paragraph
			next_indent := 0
			if b.kind == .Bulleted_List || b.kind == .Numbered_List || b.kind == .Todo_Item {
				next_kind = b.kind
				next_indent = b.indent
			}

			note_set_field_text(&ed.active_field, left, true)
			note_commit_active_field(ed)

			next_i := ed.active_block_idx + 1
			_ = note_insert_block(&ed.doc, next_i, next_kind, text = right, indent = next_indent)
			note_focus_block(ed, next_i, false, 0)
			note_mark_dirty(ed, elapsed_sec)
			return true, false
		}

		// Backspace at start of block: outdent, revert to paragraph, or merge with previous block
		if ev.key == .Backspace && !has_cmd && !has_alt {
			_, _, has_sel := field_sel_range(&ed.active_field)
			if !has_sel && field_cursor(&ed.active_field) == 0 {
				if ed.editing_detail {
					if ed.active_field.len == 0 {
						note_focus_block(ed, ed.active_block_idx, false, -1)
						return true, false
					}
					return true, false
				}
				if b.indent > 0 {
					b.indent -= 1
					note_mark_dirty(ed, elapsed_sec)
					return true, false
				}
				if b.kind != .Paragraph {
					note_commit_active_field(ed)
					if b.kind == .Divider && len(ed.doc.blocks) > 1 {
						del_idx := ed.active_block_idx
						_ = note_delete_block(&ed.doc, b.id)
						note_focus_block(ed, max(0, del_idx - 1), false, -1)
					} else {
						b.kind = .Paragraph
						b.checked = false
					}
					note_mark_dirty(ed, elapsed_sec)
					return true, false
				}
				if ed.active_block_idx > 0 {
					prev_i := ed.active_block_idx - 1
					prev_b := &ed.doc.blocks[prev_i]
					if prev_b.kind == .Divider {
						_ = note_delete_block(&ed.doc, prev_b.id)
						ed.active_block_idx = prev_i
						note_mark_dirty(ed, elapsed_sec)
						return true, false
					}
					// Merge current paragraph tail onto end of previous block
					tail := strings.clone(field_str(&ed.active_field), context.temp_allocator)
					join_pos := len(prev_b.text)
					if len(tail) > 0 {
						merged := fmt.aprintf("%s%s", prev_b.text, tail)
						delete(prev_b.text)
						prev_b.text = merged
					}
					cur_id := strings.clone(b.id, context.temp_allocator)
					ed.active_block_idx = -1
					_ = note_delete_block(&ed.doc, cur_id)
					note_focus_block(ed, prev_i, false, join_pos)
					note_mark_dirty(ed, elapsed_sec)
					return true, false
				}
				return true, false
			}
		}

		// Up / Down block navigation when on first / last line of active_field
		if ev.key == .Up && !has_cmd && !has_alt && !has_shift {
			s := field_str(&ed.active_field)
			c := field_cursor(&ed.active_field)
			on_first_line := strings.index_byte(s[:c], '\n') < 0
			if on_first_line {
				if ed.editing_detail {
					note_focus_block(ed, ed.active_block_idx, false, -1)
					return true, false
				}
				if ed.active_block_idx > 0 {
					note_focus_block(ed, ed.active_block_idx - 1, false, -1)
					return true, false
				}
				// Move up into editable Page Title
				note_commit_active_field(ed)
				ed.active_block_idx = -1
				ed.editing_title = true
				note_set_field_text(&ed.title_field, note_title_field_text(ed.doc.title), true)
				return true, false
			}
		}
		if ev.key == .Down && !has_cmd && !has_alt && !has_shift {
			s := field_str(&ed.active_field)
			c := field_cursor(&ed.active_field)
			on_last_line := strings.index_byte(s[c:], '\n') < 0
			if on_last_line {
				if b.kind == .Toggle && !b.collapsed && !ed.editing_detail {
					note_focus_block(ed, ed.active_block_idx, true, 0)
					return true, false
				}
				if ed.active_block_idx + 1 < len(ed.doc.blocks) {
					note_focus_block(ed, ed.active_block_idx + 1, false, 0)
					return true, false
				}
			}
		}
	}

	// 5. Normal Text / IME / Cursor Handling inside Active Block
	if ev.kind == .Text && b.kind == .Divider {
		next_i := ed.active_block_idx + 1
		_ = note_insert_block(&ed.doc, next_i, .Paragraph, "")
		note_focus_block(ed, next_i, false, 0)
	}
	if field_handle_event(&ed.active_field, ev) {
		note_commit_active_field(ed)
		note_mark_dirty(ed, elapsed_sec)

		if ev.kind == .Text && !ed.editing_detail && ed.active_block_idx >= 0 && ed.active_block_idx < len(ed.doc.blocks) {
			ev_local := ev
			cur_b := &ed.doc.blocks[ed.active_block_idx]
			typed := string(ev_local.text[:int(ev_local.text_len)])

			// Trigger `/` Slash Command Menu at start of line or after whitespace
			if typed == "/" && cur_b.kind != .Code_Block && cur_b.kind != .Table && cur_b.kind != .Math_Equation {
				c := field_cursor(&ed.active_field)
				slash_pos := c - 1
				at_word_start := (slash_pos == 0) || (slash_pos > 0 && (ed.active_field.buf[slash_pos - 1] == ' ' || ed.active_field.buf[slash_pos - 1] == '\n'))
				if at_word_start {
					br := (ed.active_block_idx < ed.block_rect_count) ? ed.geom[ed.active_block_idx].block : Rect{vp.x + 80, vp.y + 120, 300, 28}
					note_slash_open(ed, ed.active_block_idx, slash_pos, br.x + 12.0, br.y + br.h + 4.0)
					return true, false
				}
			}

			// Live Notion Markdown Auto-Shortcuts on Paragraph blocks
			if cur_b.kind == .Paragraph {
				if k, rest, chk, lang, matched := note_try_markdown_shortcut(field_str(&ed.active_field)); matched {
					cur_b.kind = k
					cur_b.checked = chk
					if len(lang) > 0 {
						delete(cur_b.lang)
						cur_b.lang = strings.clone(lang)
					}
					if k == .Callout && len(cur_b.icon) == 0 {
						delete(cur_b.icon)
						cur_b.icon = strings.clone("💡")
					}
					if k == .Toggle {
						cur_b.collapsed = false
					}
					note_set_field_text(&ed.active_field, rest, true)
					note_commit_active_field(ed)

					if k == .Divider {
						next_i := ed.active_block_idx + 1
						_ = note_insert_block(&ed.doc, next_i, .Paragraph, "")
						note_focus_block(ed, next_i, false, 0)
					}
				}
			}
		}
		return true, false
	}

	return false, false
}

// ── Live Multi-Line Text_Field Renderer (Selection + IME + Crisp Caret) ──────

draw_note_editable_field :: proc(
	dl: ^Draw_List,
	f: ^Text_Field,
	x, y, max_w: f32,
	size_pt, line_h: f32,
	style: Font_Style,
	text_col: Color,
	placeholder: string,
	th: ^Theme,
	draw_caret: bool,
	out_ime_rect: ^[4]f32,
) -> f32 {
	txt := field_str(f)
	marked := field_marked(f)
	lines: [64]Wrapped_Line
	n := note_wrap_lines_with_trailing(txt, max_w, size_pt, style, lines[:])
	total_h := f32(max(1, n)) * line_h

	if dl == nil do return total_h

	sel_lo, sel_hi, has_sel := field_sel_range(f)
	sel_col := th.dark ? Color{0.28, 0.56, 0.98, 0.34} : Color{0.20, 0.50, 0.96, 0.22}

	cur := field_cursor(f)
	caret_line := n - 1
	for i in 0 ..< n {
		ln := lines[i]
		// Prefer next line when cursor is directly after an explicit newline
		if cur >= ln.start && cur <= ln.end {
			if cur == ln.end && i + 1 < n && lines[i + 1].start == cur {
				continue
			}
			caret_line = i
			break
		}
	}

	if len(txt) == 0 && len(marked) == 0 && len(placeholder) > 0 {
		draw_text_ellipsized(dl, placeholder, x, Rect{x, y, max_w, line_h}, max_w, size_pt, th.text_muted, style)
	}

	for i in 0 ..< n {
		ln := lines[i]
		ly := y + f32(i) * line_h
		line_s := txt[ln.start:ln.end]

		// Selection highlight behind glyphs
		if has_sel && sel_hi > ln.start && sel_lo < ln.end {
			a := max(sel_lo, ln.start)
			b := min(sel_hi, ln.end)
			if b > a {
				x0 := x + (a > ln.start ? measure_text(txt[ln.start:a], size_pt, style) : 0)
				x1 := x + measure_text(txt[ln.start:b], size_pt, style)
				draw_rect(dl, Rect{x0, ly + 1.0, max(2.0, x1 - x0), line_h - 2.0}, sel_col, 3.0)
			}
		}

		baseline := ly + line_h * 0.5 + size_pt * 0.35
		if i == caret_line && len(marked) > 0 {
			split := clamp(cur - ln.start, 0, len(line_s))
			pre := line_s[:split]
			post := line_s[split:]
			pw := draw_text(dl, pre, x, baseline, size_pt, text_col, style)
			mw := draw_text(dl, marked, x + pw, baseline, size_pt, text_col, style)
			draw_rect(dl, Rect{x + pw, ly + line_h - 3.0, mw, 1.0}, th.text_secondary)
			_ = draw_text(dl, post, x + pw + mw, baseline, size_pt, text_col, style)
		} else if len(line_s) > 0 {
			_ = draw_text(dl, line_s, x, baseline, size_pt, text_col, style)
		}

		if draw_caret && i == caret_line {
			split := clamp(cur - ln.start, 0, len(line_s))
			cx := x + (split > 0 ? measure_text(line_s[:split], size_pt, style) : 0)
			if len(marked) > 0 {
				cx += measure_text(marked, size_pt, style)
			}
			cx = clamp(cx, x, x + max_w)
			cy_c := ly + 2.5
			ch_c := max(10.0, line_h - 5.0)
			if caret_visible(cx, cy_c, 1.6, ch_c) do draw_rect(dl, Rect{cx, cy_c, 1.6, ch_c}, th.text, 0.8)
			if out_ime_rect != nil {
				out_ime_rect^ = {cx, cy_c, 2.0, ch_c}
			}
		}
	}

	return total_h
}

draw_note_rich_text :: proc(
	dl: ^Draw_List,
	text: string,
	x, y, max_w: f32,
	size_pt, line_h: f32,
	style: Font_Style,
	col: Color,
	th: ^Theme,
	strike: bool = false,
) -> f32 {
	if len(text) == 0 do return line_h
	wdoc: Words_Doc
	wdoc.spans = make([dynamic]Words_Span, 0, 8, context.temp_allocator)
	base_flags: Words_Inline_Flags = strike ? {.Strike} : {}
	words_parse_inline_into(&wdoc, text, base_flags)
	if len(wdoc.spans) == 0 do return line_h
	return words_layout_or_draw_spans(dl, wdoc.spans[:], x, y, max_w, size_pt, line_h, style, col, th)
}

// ── Block Renderer (All 14 Notion Block Types) ───────────────────────────────

note_block_top_gap :: proc(k: Note_Block_Kind, idx: int) -> f32 {
	if idx == 0 do return 0
	#partial switch k {
	case .Heading_1: return 14.0
	case .Heading_2: return 10.0
	case .Heading_3: return 6.0
	case .Code_Block, .Table, .Math_Equation, .Callout: return 6.0
	case .Divider: return 4.0
	}
	return 2.0
}

note_block_bottom_gap :: proc(k: Note_Block_Kind) -> f32 {
	#partial switch k {
	case .Heading_1, .Heading_2: return 4.0
	case .Code_Block, .Table, .Math_Equation, .Callout: return 6.0
	case .Divider: return 4.0
	}
	return 3.0
}

// Measures or draws a single block at `(col_x, y)` with width `col_w`, returning rendered height.
@(private = "file")
draw_or_measure_note_block :: proc(
	dl: ^Draw_List,
	ed: ^Note_Editor_State,
	idx: int,
	num_label: int,
	col_x, y, col_w: f32,
	th: ^Theme,
	sm: Size_Metrics,
	mx, my: f32,
	blocked: bool,
	focused: bool,
	out_ime_rect: ^[4]f32,
) -> f32 {
	b := &ed.doc.blocks[idx]
	is_active := focused && !ed.editing_title && ed.active_block_idx == idx
	is_active_main := is_active && !ed.editing_detail
	is_active_detail := is_active && ed.editing_detail
	pt, lh, fstyle := note_block_typography(b.kind, sm)
	indent_px := f32(clamp(b.indent, 0, 4)) * 22.0
	dim_drag := ed.drag_active && idx >= ed.blk.drag_lo && idx <= ed.blk.drag_hi
	txt_col := dim_drag ? th.text_muted : th.text

	switch b.kind {
	case .Paragraph, .Heading_1, .Heading_2, .Heading_3:
		ph := ""
		if b.kind == .Paragraph && is_active_main && len(ed.doc.blocks) == 1 do ph = "Type / for blocks"
		else if b.kind == .Heading_1 do ph = "Heading 1"
		else if b.kind == .Heading_2 do ph = "Heading 2"
		else if b.kind == .Heading_3 do ph = "Heading 3"

		if is_active_main {
			return draw_note_editable_field(dl, &ed.active_field, col_x + 4.0, y, max(40.0, col_w - 8.0), pt, lh, fstyle, txt_col, ph, th, true, out_ime_rect)
		}
		if len(b.text) == 0 {
			if dl != nil && len(ph) > 0 {
				draw_text_ellipsized(dl, ph, col_x + 4.0, Rect{col_x + 4.0, y, max(40.0, col_w - 8.0), lh}, max(40.0, col_w - 8.0), pt, th.text_muted, fstyle)
			}
			return lh
		}
		return draw_note_rich_text(dl, b.text, col_x + 4.0, y, max(40.0, col_w - 8.0), pt, lh, fstyle, txt_col, th)

	case .Bulleted_List:
		bx := col_x + 4.0 + indent_px
		tx := bx + 20.0
		tw := max(40.0, col_x + col_w - tx - 4.0)
		if dl != nil {
			cy := y + lh * 0.5
			if b.indent == 0 {
				draw_rect(dl, Rect{bx + 6.0, cy - 2.6, 5.2, 5.2}, th.text_secondary, 2.6)
			} else if b.indent == 1 {
				draw_rect(dl, Rect{bx + 6.0, cy - 2.6, 5.2, 5.2}, Color{0, 0, 0, 0}, 2.6, th.text_secondary, 1.2)
			} else {
				draw_rect(dl, Rect{bx + 6.2, cy - 2.3, 4.6, 4.6}, th.text_muted, 1.0)
			}
		}
		if is_active_main {
			return draw_note_editable_field(dl, &ed.active_field, tx, y, tw, pt, lh, .Regular, txt_col, "List item", th, true, out_ime_rect)
		}
		return draw_note_rich_text(dl, b.text, tx, y, tw, pt, lh, .Regular, txt_col, th)

	case .Numbered_List:
		bx := col_x + 4.0 + indent_px
		tx := bx + 24.0
		tw := max(40.0, col_x + col_w - tx - 4.0)
		if dl != nil {
			nbuf: [16]u8
			nlbl := fmt.bprintf(nbuf[:], "%d.", max(1, num_label))
			draw_text_centered_y(dl, nlbl, bx + 2.0, Rect{bx, y, 22.0, lh}, pt - 0.5, th.text_muted, .Regular)
		}
		if is_active_main {
			return draw_note_editable_field(dl, &ed.active_field, tx, y, tw, pt, lh, .Regular, txt_col, "List item", th, true, out_ime_rect)
		}
		return draw_note_rich_text(dl, b.text, tx, y, tw, pt, lh, .Regular, txt_col, th)

	case .Todo_Item:
		bx := col_x + 4.0 + indent_px
		tx := bx + 24.0
		tw := max(40.0, col_x + col_w - tx - 4.0)
		chk_r := Rect{bx + 2.0, y + (lh - 16.0) * 0.5, 16.0, 16.0}
		if dl != nil {
			if idx < len(ed.geom) do ed.geom[idx].check = chk_r
			chk_hov := !blocked && rect_contains(chk_r, mx, my)
			if b.checked {
				draw_rect(dl, chk_r, th.primary_bg, 4.5)
				draw_ui_icon(dl, .Check, chk_r.x + 8.0, chk_r.y + 8.0, 11.5, th.primary_fg)
			} else {
				fill := chk_hov ? th.hover_fill : Color{0, 0, 0, 0}
				bdr := chk_hov ? th.text_secondary : th.border_strong
				draw_rect(dl, chk_r, fill, 4.5, bdr, 1.25)
			}
		}
		item_col := b.checked ? th.text_muted : txt_col
		if is_active_main {
			return draw_note_editable_field(dl, &ed.active_field, tx, y, tw, pt, lh, .Regular, item_col, "To-do", th, true, out_ime_rect)
		}
		return draw_note_rich_text(dl, b.text, tx, y, tw, pt, lh, .Regular, item_col, th, strike = b.checked)

	case .Toggle:
		chev_r := Rect{col_x + 2.0, y + (lh - 20.0) * 0.5, 20.0, 20.0}
		tx := col_x + 26.0
		tw := max(40.0, col_w - 30.0)
		if dl != nil {
			if idx < len(ed.geom) do ed.geom[idx].check = chev_r
			chev_hov := !blocked && rect_contains(chev_r, mx, my)
			if chev_hov do draw_rect(dl, chev_r, th.hover_fill, 5.0)
			ic: UI_Icon = b.collapsed ? .Chevron_Right : .Chevron_Down
			draw_ui_icon(dl, ic, chev_r.x + 10.0, chev_r.y + 10.0, 13.0, chev_hov ? th.text : th.text_secondary)
		}
		hdr_h: f32
		if is_active_main {
			hdr_h = draw_note_editable_field(dl, &ed.active_field, tx, y, tw, pt, lh, .Medium, txt_col, "Toggle", th, true, out_ime_rect)
		} else if len(b.text) == 0 {
			if dl != nil do draw_text_ellipsized(dl, "Toggle", tx, Rect{tx, y, tw, lh}, tw, pt, th.text_muted, .Medium)
			hdr_h = lh
		} else {
			hdr_h = draw_note_rich_text(dl, b.text, tx, y, tw, pt, lh, .Medium, txt_col, th)
		}

		if b.collapsed do return hdr_h

		// Expanded collapsible body
		det_y := y + hdr_h + 4.0
		det_x := tx + 4.0
		det_w := max(40.0, tw - 8.0)
		det_h: f32
		if is_active_detail {
			det_h = draw_note_editable_field(dl, &ed.active_field, det_x, det_y, det_w, sm.body_pt + 0.5, 21.0, .Regular, th.text_secondary, "Details", th, true, out_ime_rect)
		} else if len(b.detail) == 0 {
			// Empty body: a quiet placeholder only while the pointer is on this toggle.
			if dl != nil && ed.hovered_block_idx == idx {
				draw_text_ellipsized(dl, "Details", det_x, Rect{det_x, det_y, det_w, 21.0}, det_w, sm.body_pt, th.text_muted, .Regular)
			}
			det_h = 21.0
		} else {
			det_h = draw_note_rich_text(dl, b.detail, det_x, det_y, det_w, sm.body_pt + 0.5, 21.0, .Regular, th.text_secondary, th)
		}
		if dl != nil {
			draw_rect(dl, Rect{col_x + 11.5, det_y + 2.0, 1.5, max(12.0, det_h - 4.0)}, th.border_strong, 0.75)
			if idx < len(ed.geom) {
				ed.geom[idx].detail = Rect{det_x - 4.0, det_y - 2.0, det_w + 8.0, det_h + 4.0}
			}
		}
		return hdr_h + 4.0 + det_h + 4.0

	case .Quote:
		tx := col_x + 18.0
		tw := max(40.0, col_w - 22.0)
		h: f32
		if is_active_main {
			h = draw_note_editable_field(dl, &ed.active_field, tx, y + 2.0, tw, pt, lh, .Italic, th.text_secondary, "Quote", th, true, out_ime_rect)
		} else if len(b.text) == 0 {
			if dl != nil do draw_text_ellipsized(dl, "Quote", tx, Rect{tx, y + 2.0, tw, lh}, tw, pt, th.text_muted, .Italic)
			h = lh
		} else {
			h = draw_note_rich_text(dl, b.text, tx, y + 2.0, tw, pt, lh, .Italic, th.text_secondary, th)
		}
		total_h := h + 4.0
		if dl != nil {
			draw_rect(dl, Rect{col_x + 4.0, y + 2.0, 3.0, max(16.0, total_h - 4.0)}, th.border_strong, 1.5)
		}
		return total_h

	case .Callout:
		pad_y: f32 = 12.0
		has_icon := len(b.icon) > 0 && b.icon != "💡" // the old default mark is decoration, not content
		tx := col_x + (has_icon ? 42.0 : 16.0)
		tw := max(40.0, col_x + col_w - 14.0 - tx)
		// Measure text height first so we can draw the card background behind it
		body_h: f32
		if is_active_main {
			body_h = draw_note_editable_field(nil, &ed.active_field, tx, y + pad_y, tw, pt, lh, .Regular, txt_col, "Callout", th, false, nil)
		} else if len(b.text) == 0 {
			body_h = lh
		} else {
			body_h = draw_note_rich_text(nil, b.text, tx, y + pad_y, tw, pt, lh, .Regular, txt_col, th)
		}
		card_h := max(46.0, body_h + pad_y * 2.0)
		if dl != nil {
			cr := Rect{col_x, y, col_w, card_h}
			draw_rect(dl, cr, th.hover_fill, 8.0)
			if has_icon do draw_text_centered_y(dl, b.icon, col_x + 14.0, Rect{col_x + 10.0, y + pad_y, 24.0, lh}, 16.5, th.text, .Regular)
			if is_active_main {
				_ = draw_note_editable_field(dl, &ed.active_field, tx, y + pad_y, tw, pt, lh, .Regular, txt_col, "Callout", th, true, out_ime_rect)
			} else if len(b.text) == 0 {
				draw_text_ellipsized(dl, "Callout", tx, Rect{tx, y + pad_y, tw, lh}, tw, pt, th.text_muted, .Regular)
			} else {
				_ = draw_note_rich_text(dl, b.text, tx, y + pad_y, tw, pt, lh, .Regular, txt_col, th)
			}
		}
		return card_h

	case .Code_Block:
		hdr_h: f32 = (len(b.lang) > 0 && b.lang != "text") ? 22.0 : 4.0
		pad_y: f32 = 8.0
		code_x := col_x + 14.0
		code_w := max(40.0, col_w - 28.0)
		body_h: f32
		if is_active_main {
			body_h = draw_note_editable_field(nil, &ed.active_field, code_x, y + hdr_h + pad_y, code_w, pt, lh, .Mono, txt_col, "Code", th, false, nil)
		} else {
			clines := strings.split_lines(b.text, context.temp_allocator)
			body_h = f32(max(1, len(clines))) * lh
		}
		card_h := hdr_h + pad_y * 2.0 + max(lh, body_h)
		if dl != nil {
			cr := Rect{col_x, y, col_w, card_h}
			draw_surface(dl, cr, 2, 10.0, th, 0)
			if is_active_main {
				draw_rect(dl, cr, Color{0, 0, 0, 0}, 10.0, th.focus_ring, 1.0)
			}
			old := clip_push(dl, cr)
			defer dl.clip = old

			// Header line: the language when one is set, and Copy only while the pointer is on the block.
			lang_lbl := (len(b.lang) > 0 && b.lang != "text") ? b.lang : ""
			if len(lang_lbl) > 0 {
				draw_text_ellipsized(dl, lang_lbl, cr.x + 14.0, Rect{cr.x + 14.0, cr.y + 2.0, max(40.0, cr.w - 110.0), hdr_h}, max(40.0, cr.w - 110.0), 11.0, th.text_muted, .Mono)
			}
			is_copied := ed.copied_code_idx == idx && ed.copied_code_flash > 0
			if is_copied || ed.hovered_block_idx == idx {
				clbl := is_copied ? "Copied" : "Copy"
				bw := measure_text(clbl, 11.0, .Regular) + 18.0
				cbtn := Rect{cr.x + cr.w - bw - 6.0, cr.y + 5.0, bw, 22.0}
				if idx < len(ed.geom) do ed.geom[idx].copy_code = cbtn
				chov := !blocked && rect_contains(cbtn, mx, my)
				if chov do draw_rect(dl, cbtn, th.hover_fill, 6.0)
				draw_text_centered_y(dl, clbl, cbtn.x + 9.0, cbtn, 11.0, chov ? th.text : th.text_secondary, .Regular)
			}

			// Body
			if is_active_main {
				_ = draw_note_editable_field(dl, &ed.active_field, code_x, cr.y + hdr_h + pad_y, code_w, pt, lh, .Mono, txt_col, "Code", th, true, out_ime_rect)
			} else if len(b.text) == 0 {
				draw_text_ellipsized(dl, "Code", code_x, Rect{code_x, cr.y + hdr_h + pad_y, code_w, lh}, code_w, pt, th.text_muted, .Mono)
			} else {
				clines := strings.split_lines(b.text, context.temp_allocator)
				cy := cr.y + hdr_h + pad_y
				for cl in clines {
					draw_syntax_code_line(dl, cl, code_x, cy, code_w, th)
					cy += lh
				}
			}
		}
		return card_h

	case .Divider:
		div_h: f32 = 20.0
		if dl != nil {
			line_col := (is_active || ed.hovered_block_idx == idx) ? th.border_strong : th.border
			draw_rect(dl, Rect{col_x, y + div_h * 0.5, col_w, 1.0}, line_col)
		}
		return div_h

	case .Table:
		return draw_note_table(dl, ed, idx, col_x, y, col_w, th, sm, mx, my, blocked, is_active_main, out_ime_rect)

	case .Math_Equation:
		tex := is_active_main ? field_str(&ed.active_field) : b.text
		mpt: f32 = 19.0
		mw, masc, mdesc, mroot := words_math_measure(len(tex) > 0 ? tex : " ", mpt)
		preview_h := max(58.0, masc + mdesc + 30.0)
		edit_h: f32 = 0.0
		if is_active_main {
			edit_h = draw_note_editable_field(nil, &ed.active_field, col_x + 12.0, y + preview_h + 8.0, max(40.0, col_w - 24.0), pt, lh, .Mono, th.text, "LaTeX", th, false, nil) + 18.0
		}
		total_h := preview_h + edit_h

		if dl != nil {
			mr := Rect{col_x, y, col_w, preview_h}
			draw_surface(dl, mr, 2, 10.0, th, 0)
			if is_active_main {
				draw_rect(dl, mr, Color{0, 0, 0, 0}, 10.0, th.focus_ring, 1.0)
			}
			old := clip_push(dl, mr)
			mx_draw := mr.x + max(16.0, (mr.w - mw) * 0.5)
			base_y := mr.y + (mr.h - (masc + mdesc)) * 0.5 + masc
			if len(tex) > 0 {
				math_draw_node(dl, mroot, mx_draw, base_y, mpt, th.text)
			} else {
				draw_text_center(dl, "Equation", mr, sm.body_pt, th.text_muted, .Regular)
			}
			dl.clip = old

			if is_active_main {
				er := Rect{col_x, y + preview_h + 4.0, col_w, edit_h - 4.0}
				draw_surface(dl, er, 2, 8.0, th, 0)
				_ = draw_note_editable_field(dl, &ed.active_field, er.x + 12.0, er.y + 7.0, max(40.0, er.w - 24.0), pt, lh, .Mono, th.text, "LaTeX", th, true, out_ime_rect)
			}
		}
		return total_h
	}
	return lh
}

// Fingerprint of everything a block's height depends on: content, kind, nesting, fold state and
// column width. FNV over the text, so a reused string allocation can never alias a stale height.
note_block_layout_key :: proc(b: ^Note_Block, width_bits: u64) -> u64 {
	h := u64(0xcbf29ce484222325)
	for i in 0 ..< len(b.text) do h = (h ~ u64(b.text[i])) * 0x100000001b3
	h = (h ~ 0xff) * 0x100000001b3
	if b.kind == .Toggle && !b.collapsed {
		for i in 0 ..< len(b.detail) do h = (h ~ u64(b.detail[i])) * 0x100000001b3
	}
	h = (h ~ (u64(b.kind) | u64(b.indent) << 8 | u64(b.collapsed) << 16)) * 0x100000001b3
	if b.kind == .Table {
		for w in b.col_widths do h = (h ~ u64(w)) * 0x100000001b3
	}
	h = (h ~ width_bits) * 0x100000001b3
	return h | 1 // never 0 (0 means "no cached height")
}

// ── Floating `/` Slash Command Menu Renderer ─────────────────────────────────

// Six-dot drag grip (2 columns x 3 rows), the conventional "drag to move" mark.
draw_note_grip :: proc(dl: ^Draw_List, cx, cy: f32, col: Color) {
	d: f32 = 2.4
	for r in 0 ..< 3 {
		for c in 0 ..< 2 {
			x := math.round(cx - 3.0 + f32(c) * 4.5 - d * 0.5 + 0.75)
			y := math.round(cy - 4.5 + f32(r) * 4.5 - d * 0.5)
			draw_rect(dl, Rect{x, y, d, d}, col, d * 0.5)
		}
	}
}

@(private = "file")
draw_note_slash_menu :: proc(
	dl: ^Draw_List,
	ed: ^Note_Editor_State,
	vp: Rect,
	th: ^Theme,
	sm: Size_Metrics,
	mx, my: f32,
	blocked: bool,
) -> (over_item: bool) {
	if !ed.slash.open do return false

	pop_w: f32 = min(220.0, max(180.0, vp.w - 32.0))
	q := note_slash_query_str(&ed.slash)
	show_hdr := (ed.slash.slash_byte_pos < 0 && len(q) > 0)
	hdr_h: f32 = show_hdr ? 28.0 : 0.0
	item_h: f32 = 28.0
	pad: f32 = 5.0

	// Content height & per-item top Y (for keyboard scroll-into-view).
	item_tops: [16]f32
	list_content_h: f32 = pad
	for i in 0 ..< ed.slash.filtered_count {
		if i < len(item_tops) do item_tops[i] = list_content_h
		list_content_h += item_h
	}
	if ed.slash.filtered_count == 0 {
		list_content_h += 34.0
	}
	list_content_h += pad

	total_h := hdr_h + list_content_h
	max_h := min(320.0, max(130.0, vp.h - 32.0))
	pop_h := min(total_h, max_h)
	list_vis_h := max(40.0, pop_h - hdr_h)
	ed.slash.max_scroll_y = max(0.0, list_content_h - list_vis_h)

	// Keep keyboard-selected item smoothly inside scroll window without fighting mouse wheel!
	if ed.slash.scroll_to_sel && ed.slash.filtered_count > 0 {
		sel := clamp(ed.slash.selected, 0, ed.slash.filtered_count - 1)
		sel_top := item_tops[sel]
		sel_bot := sel_top + item_h + pad
		if sel_top < ed.slash.scroll_y + pad {
			ed.slash.scroll_y = max(0.0, sel_top - pad)
		} else if sel_bot > ed.slash.scroll_y + list_vis_h {
			ed.slash.scroll_y = sel_bot - list_vis_h
		}
		ed.slash.scroll_to_sel = false
	}
	ed.slash.scroll_y = clamp(ed.slash.scroll_y, 0.0, ed.slash.max_scroll_y)

	px := clamp(ed.slash.anchor_x, vp.x + 12.0, max(vp.x + 12.0, vp.x + vp.w - pop_w - 12.0))
	py := ed.slash.anchor_y
	if py + pop_h > vp.y + vp.h - 12.0 {
		py = max(vp.y + 12.0, ed.slash.anchor_y - pop_h - 28.0)
	}
	pr := Rect{px, py, pop_w, pop_h}
	ed.slash_popup_r = pr

	draw_surface(dl, pr, 4, 12.0, th, 2)
	old := clip_push(dl, pr)
	defer dl.clip = old

	if show_hdr {
		hdr_r := Rect{pr.x, pr.y, pr.w, hdr_h}
		draw_rect(dl, Rect{pr.x, pr.y + hdr_h, pr.w, 1.0}, th.border)
		qbuf: [80]u8
		hdr_txt := fmt.bprintf(qbuf[:], "/%s", q)
		draw_text_ellipsized(dl, hdr_txt, pr.x + 12.0, hdr_r, max(40.0, pr.w - 24.0), 12.0, th.text, .Regular)
	}

	list_clip := Rect{pr.x, pr.y + hdr_h, pr.w, max(0, pr.h - hdr_h)}
	list_old := clip_push(dl, list_clip)
	defer dl.clip = list_old

	cy := list_clip.y + pad - ed.slash.scroll_y
	if ed.slash.filtered_count == 0 {
		draw_text_center(dl, "No matches", Rect{pr.x, cy, pr.w, 34.0}, 12.0, th.text_muted, .Regular)
		return false
	}

	for i in 0 ..< ed.slash.filtered_count {
		item := NOTE_SLASH_ITEMS[ed.slash.filtered[i]]
		ir := Rect{pr.x + 5.0, cy, pr.w - 10.0, item_h}
		if i < len(ed.slash_item_rects) {
			// Only expose hit rect while visible inside the scroll clip!
			ed.slash_item_rects[i] = (ir.y + ir.h >= list_clip.y && ir.y <= list_clip.y + list_clip.h) ? ir : Rect{}
		}

		hov := !blocked && rect_contains(list_clip, mx, my) && rect_contains(ir, mx, my)
		if hov do over_item = true
		is_sel := (i == ed.slash.selected)
		if is_sel {
			draw_rect(dl, ir, th.active_fill, 7.0)
		} else if hov {
			draw_rect(dl, ir, th.hover_fill, 7.0)
		}

		tx := ir.x + 10.0
		sc_w := len(item.shortcut) > 0 ? (measure_text(item.shortcut, 10.5, .Mono) + 8.0) : 0.0
		avail_w := max(40.0, (ir.x + ir.w - sc_w - 6.0) - tx)
		draw_text_ellipsized(dl, item.title, tx, ir, avail_w, 12.5, th.text, .Regular)

		if len(item.shortcut) > 0 {
			sr := Rect{ir.x + ir.w - sc_w - 4.0, ir.y, sc_w, ir.h}
			draw_text_centered_y(dl, item.shortcut, sr.x + 4.0, sr, 10.5, th.text_muted, .Mono)
		}

		cy += item_h
	}

	// Subtle minimal scrollbar thumb when scrollable
	if ed.slash.max_scroll_y > 1.0 && list_content_h > 1.0 {
		frac := clamp(list_vis_h / list_content_h, 0.16, 1.0)
		th_h := max(22.0, (list_vis_h - 12.0) * frac)
		ty := list_clip.y + 6.0 + (ed.slash.scroll_y / ed.slash.max_scroll_y) * (list_vis_h - 12.0 - th_h)
		sb_col := th.dark ? Color{1, 1, 1, 0.18} : Color{0, 0, 0, 0.16}
		draw_rect(dl, Rect{pr.x + pr.w - 4.5, ty, 2.5, th_h}, sb_col, 1.25)
	}
	return over_item
}

// ── Main Editorial Canvas Metal Renderer ─────────────────────────────────────

draw_note_editor :: proc(
	dl: ^Draw_List,
	ed: ^Note_Editor_State,
	vp: Rect,
	th: ^Theme,
	sm: Size_Metrics,
	mx, my: f32,
	blocked: bool,
	focused: bool,
	dt: f32,
	out_ime_rect: ^[4]f32,
) -> (anim: bool, cursor: Cursor_Kind) {
	cursor = .Arrow
	if dl == nil || ed == nil || vp.w <= 1 || vp.h <= 1 do return false, .Arrow

	// Decay transient UI flashes cleanly to 0 (0 Hz idle once settled!)
	// Saved / agent-sync flashes are not drawn, so they decay without requesting frames.
	ed.saved_flash_sec = max(0.0, ed.saved_flash_sec - dt)
	ed.agent_sync_flash_sec = max(0.0, ed.agent_sync_flash_sec - dt)
	if ed.copied_code_flash > 0 {
		ed.copied_code_flash = max(0.0, ed.copied_code_flash - dt)
		anim = true
	}
	ed.copied_md_flash = max(0.0, ed.copied_md_flash - dt)
	ed.export_flash = max(0.0, ed.export_flash - dt)

	old_vp_clip := clip_push(dl, vp)
	defer dl.clip = old_vp_clip

	// Clean workspace surface canvas
	draw_rect(dl, vp, surface_color(th, 1), 0)

	if !ed.loaded {
		draw_text_center(dl, "No note open", vp, sm.body_pt, th.text_muted, .Regular)
		return anim, .Arrow
	}

	// ── 1. Clean Minimal Editorial Column (zero toolbar bloat, silent auto-save!) ─
	ed.toolbar_save_r = {}
	ed.toolbar_copy_md_r = {}
	ed.toolbar_export_r = {}
	body_vp := vp
	if body_vp.h <= 1 do return anim, cursor

	gutter_w: f32 = 48.0
	col_w := min(700.0, max(220.0, body_vp.w - gutter_w * 2.0 - 24.0))
	col_x := math.floor(body_vp.x + (body_vp.w - col_w) * 0.5)
	if col_x < body_vp.x + gutter_w + 6.0 {
		col_x = body_vp.x + gutter_w + 6.0
		col_w = max(180.0, body_vp.x + body_vp.w - col_x - 18.0)
	}
	ed.content_x = col_x
	ed.content_w = col_w

	// Reset cached hit rects for this frame (heights stay cached).
	ed.block_rect_count = 0
	if len(ed.geom) < len(ed.doc.blocks) do resize(&ed.geom, len(ed.doc.blocks))
	for i in 0 ..< len(ed.doc.blocks) {
		ed.geom[i].check = {}
		ed.geom[i].handle = {}
		ed.geom[i].copy_code = {}
		ed.geom[i].add_row = {}
		ed.geom[i].add_col = {}
		ed.geom[i].detail = {}
		ed.geom[i].tbl.vis = {}
		ed.geom[i].tbl.row_handle = {}
		ed.geom[i].tbl.col_handle = {}
	}

	// Selection drag near the top or bottom edge scrolls the note under it.
	if ed.blk.marquee {
		edge: f32 = 28.0
		v: f32 = 0
		if my < body_vp.y + edge do v = -(body_vp.y + edge - my)
		if my > body_vp.y + body_vp.h - edge do v = my - (body_vp.y + body_vp.h - edge)
		if v != 0 {
			max_s := max(0, ed.scroll.content_h - body_vp.h)
			prev := ed.scroll.offset
			ed.scroll.offset = clamp(ed.scroll.offset + clamp(v, -40, 40) * 14.0 * dt, 0, max_s)
			if ed.scroll.offset != prev do anim = true
		}
	}

	body_clip_old := clip_push(dl, body_vp)

	start_y := body_vp.y + 44.0 - ed.scroll.offset
	y := start_y

	// ── 2. Serene Page Title (pure typography, no emoji/divider clutter!) ────
	title_x := col_x
	title_w := max(80.0, col_w)
	title_h: f32
	if ed.editing_title && focused {
		title_h = draw_note_editable_field(dl, &ed.title_field, title_x, y, title_w, NOTE_TITLE_PT, NOTE_TITLE_LH, .Semibold, th.text, NOTE_UNTITLED, th, true, out_ime_rect)
	} else {
		untitled := note_title_is_default(ed.doc.title)
		disp_title := untitled ? NOTE_UNTITLED : ed.doc.title
		title_h = max(NOTE_TITLE_LH, draw_text_wrapped(dl, disp_title, title_x, y, title_w, NOTE_TITLE_PT, NOTE_TITLE_LH, untitled ? th.text_muted : th.text, .Semibold))
	}

	ed.title_r = Rect{col_x, y, col_w, max(NOTE_TITLE_LH, title_h)}
	if !blocked && rect_contains(body_vp, mx, my) && rect_contains(ed.title_r, mx, my) && !ed.slash.open {
		cursor = .IBeam
	}

	y += ed.title_r.h + 14.0

	// ── 4. Render All Blocks + Left-Margin Notion Hover Handles ──────────────
	new_hovered := -1
	num_counters: [5]int
	max_draw_blocks := len(ed.doc.blocks)
	ed.block_rect_count = max_draw_blocks
	width_bits := u64(transmute(u32)col_w) | u64(transmute(u32)sm.body_pt) << 32
	// Blocks outside this band are laid out from their cached height and never drawn, so a long
	// note costs the same per frame as a short one (the active block is always measured live).
	vis_top := body_vp.y - 40.0
	vis_bot := body_vp.y + body_vp.h + 40.0

	for i in 0 ..< max_draw_blocks {
		b := &ed.doc.blocks[i]
		y += note_block_top_gap(b.kind, i)

		if b.kind == .Numbered_List {
			ind := clamp(b.indent, 0, 4)
			for k := ind + 1; k < len(num_counters); k += 1 do num_counters[k] = 0
			num_counters[ind] += 1
		} else {
			num_counters = {}
		}
		num_lbl := (b.kind == .Numbered_List) ? num_counters[clamp(b.indent, 0, 4)] : 1

		g := &ed.geom[i]
		is_live := focused && !ed.editing_title && ed.active_block_idx == i
		blk_h: f32
		if !is_live && g.key != 0 && (y > vis_bot || y + g.h < vis_top) && g.key == note_block_layout_key(b, width_bits) {
			blk_h = g.h
		} else if !is_live && (y > vis_bot) {
			// Offscreen below: measure once without drawing.
			blk_h = draw_or_measure_note_block(nil, ed, i, num_lbl, col_x, y, col_w, th, sm, mx, my, true, focused, nil)
			g.h, g.key = blk_h, note_block_layout_key(b, width_bits)
		} else {
			blk_h = draw_or_measure_note_block(dl, ed, i, num_lbl, col_x, y, col_w, th, sm, mx, my, blocked || ed.slash.open, focused, out_ime_rect)
			if is_live {
				g.key = 0
			} else {
				g.h, g.key = blk_h, note_block_layout_key(b, width_bits)
			}
		}
		br := Rect{col_x, y, col_w, max(20.0, blk_h)}
		ed.geom[i].block = br

		// Hover row band includes left-margin handle gutter so moving mouse onto `+` / `⋮⋮` never flickers!
		hover_band := Rect{col_x - gutter_w, y - 2.0, col_w + gutter_w + (b.kind == .Table ? 24.0 : 0.0), br.h + 4.0}
		if !blocked && !ed.slash.open && rect_contains(body_vp, mx, my) && rect_contains(hover_band, mx, my) {
			new_hovered = i
		}

		// One drag grip in the margin, only under the pointer (or while dragging). Inserting a block
		// is `/` or Enter, so there is no separate `+` button.
		show_handles := (new_hovered == i && !ed.blk.marquee) || (ed.drag_active && ed.drag_src_idx == i)
		if show_handles && br.y + br.h >= body_vp.y && br.y <= body_vp.y + body_vp.h {
			pt0, lh0, _ := note_block_typography(b.kind, sm)
			_ = pt0
			hy := br.y + min(lh0, br.h) * 0.5 - 10.0
			if b.kind == .Callout || b.kind == .Code_Block || b.kind == .Math_Equation do hy = br.y + 4.0
			hand_r := Rect{col_x - 24.0, hy, 18.0, 20.0}
			ed.geom[i].handle = hand_r
			h_hov := !blocked && !ed.slash.open && rect_contains(hand_r, mx, my)
			if h_hov || (ed.drag_active && ed.drag_src_idx == i) {
				draw_rect(dl, hand_r, th.hover_fill, 4.0)
				cursor = .Pointer
			}
			draw_note_grip(dl, hand_r.x + hand_r.w * 0.5, hand_r.y + hand_r.h * 0.5, h_hov ? th.text_secondary : th.text_muted)
		}

		// Cursor feedback for interactive targets inside block
		if !blocked && !ed.slash.open && rect_contains(body_vp, mx, my) {
			if tc, on := note_table_cursor(ed, i, mx, my); on && b.kind == .Table {
				cursor = tc
			} else if ed.geom[i].check.w > 0 && rect_contains(ed.geom[i].check, mx, my) {
				cursor = .Pointer
			} else if ed.geom[i].copy_code.w > 0 && rect_contains(ed.geom[i].copy_code, mx, my) {
				cursor = .Pointer
			} else if ed.geom[i].add_row.w > 0 && rect_contains(ed.geom[i].add_row, mx, my) {
				cursor = .Pointer
			} else if ed.geom[i].add_col.w > 0 && rect_contains(ed.geom[i].add_col, mx, my) {
				cursor = .Pointer
			} else if b.kind != .Divider && rect_contains(br, mx, my) {
				cursor = .IBeam
			}
		}

		y += br.h + note_block_bottom_gap(b.kind)
	}
	ed.hovered_block_idx = new_hovered

	// Selected blocks: one tinted region over the whole range.
	if ed.blk.marquee do note_marquee_update(ed)
	if slo, shi, sok := note_bsel_range(ed); sok && shi < ed.block_rect_count {
		top := ed.geom[slo].block
		bot := ed.geom[shi].block
		sel_r := Rect{col_x - 6.0, top.y - 3.0, col_w + 12.0, bot.y + bot.h - top.y + 6.0}
		tint := theme_tok(th, .Selection)
		tint[3] *= 0.55
		draw_rect(dl, sel_r, tint, 5.0)
	}
	if ed.blk.marquee {
		mr := note_marquee_rect(ed)
		fill := theme_tok(th, .Selection)
		fill[3] *= 0.45
		draw_rect(dl, mr, fill, 2.0)
	}

	// Drag-to-reorder drop indicator line (the dragged range stays put when dropped on itself)
	if ed.drag_active && ed.drag_drop_idx >= 0 && ed.drag_drop_idx < ed.block_rect_count {
		dr := ed.geom[ed.drag_drop_idx].block
		if note_group_drop_target(ed.blk.drag_lo, ed.blk.drag_hi, ed.drag_drop_idx) >= 0 {
			line_y := (ed.drag_drop_idx > ed.blk.drag_hi) ? (dr.y + dr.h + 1.0) : (dr.y - 2.0)
			accent := th.focus_ring
			draw_rect(dl, Rect{col_x, line_y, col_w, 2.0}, accent, 1.0)
			draw_rect(dl, Rect{col_x - 3.0, line_y - 2.5, 7.0, 7.0}, accent, 3.5)
		}
		cursor = .Pointer
	}
	if ed.blk.tbl_op.kind == .Resize do cursor = .EW_Resize

	// Generous click-to-add breathing zone below last block
	ed.add_bottom_r = Rect{col_x, y, col_w, 120.0}
	y += 120.0

	// Update scroll content height
	ed.scroll.content_h = max(0.0, (y - start_y) + 48.0)

	dl.clip = body_clip_old

	// Overlay scrollbar inside body_vp
	anim |= draw_overlay_scrollbar(dl, body_vp, &ed.scroll, mx, my, th, dt)

	// Floating `/` Slash Command Menu (above body_vp clip, strictly within vp!)
	if ed.slash.open {
		if draw_note_slash_menu(dl, ed, vp, th, sm, mx, my, blocked) {
			cursor = .Pointer
		}
	}

	return anim, cursor
}

// Block whose vertical band (including half the gap around it) contains y, or -1.
note_block_at_y :: proc(ed: ^Note_Editor_State, y: f32) -> int {
	cnt := min(ed.block_rect_count, len(ed.doc.blocks), len(ed.geom))
	for i in 0 ..< cnt {
		br := ed.geom[i].block
		if y >= br.y - 4.0 && y <= br.y + br.h + 4.0 do return i
	}
	return -1
}

// A click (no drag) in open space: beside a block focuses that block; below the last block focuses
// a trailing empty paragraph, adding one when needed.
note_click_empty :: proc(ed: ^Note_Editor_State, x, y: f32, elapsed_sec: f32) {
	if hit := note_block_at_y(ed, y); hit >= 0 {
		if ed.doc.blocks[hit].kind != .Divider do note_focus_block(ed, hit, false, -1)
		return
	}
	cnt := min(ed.block_rect_count, len(ed.doc.blocks), len(ed.geom))
	if cnt > 0 && y < ed.geom[cnt - 1].block.y do return
	note_commit_active_field(ed)
	n := len(ed.doc.blocks)
	if n > 0 && ed.doc.blocks[n - 1].kind == .Paragraph && len(ed.doc.blocks[n - 1].text) == 0 {
		note_focus_block(ed, n - 1, false, 0)
	} else {
		_ = note_insert_block(&ed.doc, n, .Paragraph, "")
		note_focus_block(ed, len(ed.doc.blocks) - 1, false, 0)
		note_mark_dirty(ed, elapsed_sec)
	}
}

// Commits the active field after an edit made outside the editor (undo/redo from edit_commands.odin).
note_editor_after_external_edit :: proc(ed: ^Note_Editor_State, elapsed_sec: f32) {
	note_commit_active_field(ed)
	note_mark_dirty(ed, elapsed_sec)
}
