package diri

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// NATIVE METAL BLOCK NOTES EDITOR UI (Fluid Functionalism Typography)
//
// Pure Odin + Direct Metal (0 WebView, 0 per-frame heap allocations, 120fps):
//   - Centered editorial column following fluidfunctionalism.com/docs/typography:
//     5 roles (Display 28/34, Title 16/22, Subtitle 14/20, Body 13/20, Caption 12/16),
//     compact step (24/30, 15/20, 13/18, 12/18, 11/14), 3 weights (Regular/Semibold/Bold),
//     2 solid text colors (foreground & muted), space only above blocks, tabular tables
//   - All 14 block types with inline Markdown, 2D LaTeX, syntax code,
//     interactive Todo checkboxes, collapsible Toggles, Callouts, and Pipe Tables
//   - Left-margin hover drag grip, block selection, and `/` Slash Command Menu
//   - Live Markdown shortcuts (`# `, `- `, `[] `, `> `, ```, `---`, `$$`, `/callout `)
//   - Debounced atomic auto-save + live external reload on Agent MCP edits
// ═════════════════════════════════════════════════════════════════════════════

MAX_NOTE_SESSIONS :: 16

NOTE_UNTITLED :: "Untitled note"

// Fluid Functionalism .typeset / .typeset-compact metrics (fluidfunctionalism.com/docs/typography).
// Every size, leading, and vertical gap is a whole pixel; space only goes above blocks.
Note_Typeset :: struct {
	display_pt,  display_lh:  f32, // Page title & H1 (Bold)
	title_pt,    title_lh:    f32, // H2 (Semibold)
	subtitle_pt, subtitle_lh: f32, // H3 (Semibold)
	body_pt,     body_lh:     f32, // Paragraphs, lists, to-dos, quotes, tables (Regular)
	caption_pt,  caption_lh:  f32, // Code blocks, inline code, kbd, captions (Regular / Mono)

	space_section:    f32, // Above H1 / H2
	space_subsection: f32, // Above H3
	space_heading:    f32, // Below Display / Title / Subtitle (and above caption)
	space_block:      f32, // Between body blocks
	space_item:       f32, // Between list / to-do items
	space_rule:       f32, // Above and below a Divider (hr)

	indent:       f32, // First-level list / to-do text inset
	sub_indent:   f32, // Additional inset per nested list level
	check_sz:     f32, // To-do checkbox box size
	check_radius: f32, // To-do checkbox corner radius
	check_gap:    f32, // Gap between checkbox and text
}

note_is_compact :: proc(sm: Size_Metrics) -> bool {
	return sm.control_h <= 30.0
}

note_typeset :: proc(compact: bool) -> Note_Typeset {
	if compact {
		return Note_Typeset{
			display_pt = 24.0, display_lh = 30.0,
			title_pt = 15.0, title_lh = 20.0,
			subtitle_pt = 13.0, subtitle_lh = 18.0,
			body_pt = 12.0, body_lh = 18.0,
			caption_pt = 11.0, caption_lh = 14.0,
			space_section = 16.0, space_subsection = 12.0, space_heading = 4.0,
			space_block = 8.0, space_item = 4.0, space_rule = 16.0,
			indent = 18.0, sub_indent = 16.0,
			check_sz = 14.0, check_radius = 4.0, check_gap = 4.0,
		}
	}
	return Note_Typeset{
		display_pt = 28.0, display_lh = 34.0,
		title_pt = 16.0, title_lh = 22.0,
		subtitle_pt = 14.0, subtitle_lh = 20.0,
		body_pt = 13.0, body_lh = 20.0,
		caption_pt = 12.0, caption_lh = 16.0,
		space_section = 24.0, space_subsection = 20.0, space_heading = 8.0,
		space_block = 12.0, space_item = 4.0, space_rule = 24.0,
		indent = 24.0, sub_indent = 20.0,
		check_sz = 16.0, check_radius = 5.0, check_gap = 8.0,
	}
}

note_typeset_from_sm :: proc(sm: Size_Metrics) -> Note_Typeset {
	return note_typeset(note_is_compact(sm))
}

// The second of the two text colors (foreground = th.text, muted = 65% foreground over canvas).
// Solid opaque color (never a translucent text opacity step), calibrated to work on every theme.
note_muted_color :: proc(th: ^Theme) -> Color {
	return mix_rgb(th.text, surface_color(th, 1), 0.35, 1.0)
}

// Fluid Functionalism .typeset border token: color-mix(in oklab, foreground 14%, transparent).
note_border_color :: proc(th: ^Theme) -> Color {
	return Color{th.text[0], th.text[1], th.text[2], 0.14}
}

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
	action: Rect,
	action_id: u64,
	action_offset: f32,
	lamp: f32, // while its note asks an agent: -1 stays out, 1 goes along (notes_chat_ui.odin)
	agent: [48]u8, // the chat drawn at it, zero = none (notes_agent.odin)
	said: u64, // what its agent last said, hashed
	said_t: f32, // 0..1: how far that has come in
	line: f32, // 0..1: how much of the line to its agent is there
	line_on: bool,
	under: f32, // how tall what is open under it was
	end: f32, // where its words end, on their last row
	name, badge: Rect, // its agent's, in the margin's layout
	block, check, handle, copy_code, add_row, add_col, detail: Rect,
	h:   f32, // last laid-out height (valid while `key` matches)
	key: u64, // content + width fingerprint the height was measured for
	tbl: Note_Table_Geom, // .Table only: cached layout, scroll and hover controls (notes_table.odin)
}

Note_Editor_State :: struct {
	loaded:               bool,
	doc:                  Note_Doc,
	scroll:               Scroll_Area,
	reveal_chat:          Note_Chat_Link,
	anchor:               Scroll_Anchor, // notes_anchor.odin; id: the block's, hashed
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
	last_edit_sec:        f64,
	last_disk_check_sec:  f64,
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
	view_w:               f32, // the pane's
	side:                 bool, // its agents stand beside the text (notes_agent.odin)
	slide:                Spring, // how far the text has moved over for them
	slide_w:              f32,
	badge_press:          int, // 1 + the to-do whose agent is pressed: a click, unless it is dragged
	answer_open:          [48]u8, // the chat whose answer is open in the note
	hits:                 [48]Note_Card_Hit,
	hit_n:                int,
	hits_offset:          f32,
	title_lamp:           f32,
	last_compact:         bool,
	theirs_sec:           f64, // when someone else's edit last changed what the box would send (note_chat_send)
	disk_stamp:           u64, // note_doc_stamp of the file as last read or written here
	base:                 Note_Doc, // the note as last read or written here (notes_merge.odin)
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
	ed.active_field.grow = true // a block cut to the field would be saved cut
	note_set_field_text(&ed.active_field, src, cursor_pos < 0)
	if cursor_pos >= 0 {
		ed.active_field.cursor = clamp(cursor_pos, 0, ed.active_field.len)
		ed.active_field.sel_anchor = -1
		ed.active_field.cursor_active = true
	}
}

note_mark_dirty :: proc(ed: ^Note_Editor_State, elapsed_sec: f64) {
	if ed == nil do return
	ed.dirty = true
	ed.last_edit_sec = elapsed_sec
	if ed.doc.last_editor != "user" {
		cloned := strings.clone("user")
		delete(ed.doc.last_editor)
		ed.doc.last_editor = cloned
	}
}

note_save_now :: proc(ed: ^Note_Editor_State, merge := true) -> bool {
	if ed == nil || !ed.loaded do return false
	note_commit_active_field(ed)
	if ed.doc.last_editor != "user" {
		cloned := strings.clone("user")
		delete(ed.doc.last_editor)
		ed.doc.last_editor = cloned
	}
	if merge && note_take_disk(ed) do ed.agent_sync_flash_sec = 2.8 // keep what was written since (notes_merge.odin)
	if note_doc_save(&ed.doc) {
		note_base_set(ed)
		ed.dirty = false
		ed.saved_flash_sec = 1.8
		return true
	}
	ed.disk_stamp = 0 // re-read before retrying a contested write
	return false
}

// ── Public Lifecycle & Sync API ──────────────────────────────────────────────

note_editor_open :: proc(ed: ^Note_Editor_State, note_id: string, title_fallback := "Untitled note", project_path := "") {
	if ed == nil do return
	if ed.loaded {
		if ed.dirty && !note_save_now(ed) do note_doc_keep(&ed.doc, &ed.base, ed.disk_stamp)
		note_doc_destroy(&ed.doc)
	}
	note_editor_free_ui(ed)
	if ed.active_field.grow do delete(ed.active_field.ext, runtime.heap_allocator())
	ed^ = Note_Editor_State{
		active_block_idx  = -1,
		hovered_block_idx = -1,
		drag_src_idx      = -1,
		drag_drop_idx     = -1,
		copied_code_idx   = -1,
	}

	fresh := false
	kept: Kept_Base
	if !note_doc_load(note_id, &ed.doc, base = &kept) {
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

	note_base_set(ed)
	if kept.kept { // not on the disk yet: still an edit, to be saved before anything is built on it
		note_doc_destroy(&ed.base)
		_ = note_doc_parse_json(transmute([]u8)kept.body, &ed.base)
		ed.disk_stamp = kept.stamp
		ed.dirty = true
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
	note_doc_destroy(&ed.base)
}

note_editor_destroy :: proc(ed: ^Note_Editor_State) {
	if ed == nil do return
	if ed.loaded {
		if ed.dirty && !note_save_now(ed) do note_doc_keep(&ed.doc, &ed.base, ed.disk_stamp)
		note_doc_destroy(&ed.doc)
	}
	note_editor_free_ui(ed)
	if ed.active_field.grow do delete(ed.active_field.ext, runtime.heap_allocator())
	ed^ = Note_Editor_State{
		active_block_idx  = -1,
		hovered_block_idx = -1,
		drag_src_idx      = -1,
		drag_drop_idx     = -1,
		copied_code_idx   = -1,
	}
}

note_editor_sync_disk :: proc(ed: ^Note_Editor_State, elapsed_sec: f64) {
	if ed == nil || !ed.loaded do return
	// Blocks stay put under a drag.
	if ed.drag_active || ed.blk.press != .None || ed.blk.tbl_op.kind != .None do return

	// Saves ~0.35s after the last edit.
	if ed.dirty {
		if elapsed_sec - ed.last_edit_sec < 0.35 do return
		if !note_save_now(ed) do ed.last_edit_sec = elapsed_sec + 2 // a full disk: try again in a while
		return
	}

	// Follows what an agent or the phone writes.
	if elapsed_sec - ed.last_disk_check_sec < 0.75 do return
	ed.last_disk_check_sec = elapsed_sec
	if note_take_disk(ed) do ed.agent_sync_flash_sec = 2.8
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
note_slash_apply_selected :: proc(ed: ^Note_Editor_State, elapsed_sec: f64) -> bool {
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
			icon = "",
		)
		if item.kind == .Toggle {
			ed.doc.blocks[target_idx].collapsed = false
		}
	} else {
		b := &ed.doc.blocks[target_idx]
		b.kind = item.kind
		if b.kind != .Todo_Item do b.chat = {}
		if item.kind == .Code_Block && len(b.lang) == 0 {
			delete(b.lang)
			b.lang = strings.clone("text")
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
	ts := note_typeset_from_sm(sm)
	switch kind {
	case .Heading_1:     return ts.display_pt, ts.display_lh, .Bold
	case .Heading_2:     return ts.title_pt, ts.title_lh, .Semibold
	case .Heading_3:     return ts.subtitle_pt, ts.subtitle_lh, .Semibold
	case .Code_Block:    return ts.caption_pt, ts.caption_lh, .Mono
	case .Table:         return ts.caption_pt, ts.caption_lh, .Mono
	case .Math_Equation: return ts.caption_pt, ts.caption_lh, .Mono
	case .Toggle:        return ts.body_pt, ts.body_lh, .Semibold
	case .Quote, .Paragraph, .Bulleted_List, .Numbered_List, .Todo_Item, .Callout, .Divider:
		return ts.body_pt, ts.body_lh, .Regular
	}
	return ts.body_pt, ts.body_lh, .Regular
}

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
	elapsed_sec: f64,
) -> (consumed: bool, title_changed: bool) {
	if ed == nil || !ed.loaded do return false, false

	body_vp := vp
	if note_ask_on(ed) && note_ask_event(&g_app, ed, ev, vp) do return true, false // notes_chat_ui.odin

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
			scroll_area_wheel(&ed.scroll, ev.dy, body_vp.h, ev.phase)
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
		if at := ed.badge_press - 1; at >= 0 {
			ed.badge_press = 0
			if ed.drag_active && at < len(ed.doc.blocks) && ed.drag_drop_idx == ed.drag_src_idx && abs(ev.y - ed.drag_start_y) <= 4 {
				ed.drag_active, ed.drag_src_idx, ed.drag_drop_idx = false, -1, -1
				ed.blk.drag_lo, ed.blk.drag_hi = -1, -1
				note_agent_press(&g_app, ed, at)
				return true, false
			}
		}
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
				ts := note_typeset(ed.last_compact)
				pos := words_byte_for_x(field_str(&ed.title_field), rel_x, ts.display_pt, .Bold)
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

		if note_card_press(&g_app, ed, ev.x, ev.y, int(ev.key)) do return true, false // notes_agent.odin
		ed.badge_press = 0
		for i in 0 ..< cnt {
			// Left-margin grip -> drag to reorder (every selected block when this one is selected)
			if ed.geom[i].handle.w > 0 && rect_contains(ed.geom[i].handle, ev.x, ev.y) {
				if ed.geom[i].badge.w > 0 {
					if (ev.mods & MOD_ALT) != 0 {
						note_chat_unlink(ed, i, elapsed_sec)
						return true, false
					}
					ed.badge_press = i + 1
				}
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
			g := &ed.geom[i]
			if g.action.w > 0 && rect_contains(g.action, ev.x, ev.y) {
				if g.action_id == text_hash(ed.doc.blocks[i].id) && g.action_offset == scroll_shown(&ed.scroll) && (ev.mods & MOD_SHIFT) == 0 {
					if (ev.mods & MOD_ALT) != 0 do note_chat_unlink(ed, i, elapsed_sec)
					else if g.agent != {} do note_agent_press(&g_app, ed, i)
					else do note_chat_open(&g_app, ed, i)
				}
				return true, false
			}
			// Todo checkbox OR Toggle chevron
			if ed.geom[i].check.w > 0 && rect_contains(ed.geom[i].check, ev.x, ev.y) {
				b := &ed.doc.blocks[i]
				if b.kind == .Todo_Item {
					if b.chat.n > 0 do note_fold_from(ed, i, note_under_h(ed, i, note_typeset(ed.last_compact)))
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
				if len(txt) > 0 {
					diri_os_clipboard_set(raw_data(txt), i32(len(txt)))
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
					sm_cur := size_metrics(ed.last_compact ? .Compact : .Default)
					ts := note_typeset(ed.last_compact)
					pt, _, st := note_block_typography(b.kind, sm_cur)
					indent_px := f32(clamp(b.indent, 0, 4)) * ts.sub_indent
					left_pad: f32 = 0.0
					if b.kind == .Bulleted_List || b.kind == .Numbered_List || b.kind == .Todo_Item {
						left_pad = ts.indent + indent_px
					} else if b.kind == .Toggle {
						left_pad = ts.indent
					} else if b.kind == .Quote {
						left_pad = ts.body_pt
					} else if b.kind == .Callout {
						has_icon := len(b.icon) > 0 && b.icon != "💡"
						left_pad = has_icon ? 36.0 : 12.0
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
				if c <= ed.slash.slash_byte_pos || ed.slash.slash_byte_pos >= ed.active_field.len || field_bytes(&ed.active_field)[ed.slash.slash_byte_pos] != '/' {
					ed.slash.open = false
				} else {
					q := string(field_bytes(&ed.active_field)[ed.slash.slash_byte_pos + 1:c])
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
					q := string(field_bytes(&ed.active_field)[ed.slash.slash_byte_pos + 1:c])
					// Allow `/callout ` shortcut to pass through seamlessly
					if txt == " " {
						if k, rest, chk, lang, matched := note_try_markdown_shortcut(field_str(&ed.active_field)); matched {
							ed.slash.open = false
							b := &ed.doc.blocks[ed.active_block_idx]
							b.kind = k
							if b.kind != .Todo_Item do b.chat = {}
							b.checked = chk
							if len(lang) > 0 {
								delete(b.lang)
								b.lang = strings.clone(lang)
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

		// An empty or ticked to-do has nothing to ask: ⌘⏎ leaves the list, as in any other block.
		if has_cmd && !has_shift && ev.key == .Enter && !ed.editing_title && !ed.slash.open {
			note_commit_active_field(ed)
			if note_chat_ready(&ed.doc, ed.active_block_idx) {
				if has_alt do note_chat_unlink(ed, ed.active_block_idx, elapsed_sec)
				else do note_chat_open(&g_app, ed, ed.active_block_idx)
				return true, false
			}
		}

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

		// Clipboard Copy / Cut / Paste (macOS, Linux, Windows)
		if has_cmd && !has_alt {
			target_f: ^Text_Field = nil
			if ed.editing_title {
				target_f = &ed.title_field
			} else if ed.active_block_idx >= 0 && ed.active_block_idx < len(ed.doc.blocks) {
				target_f = &ed.active_field
			}
			if target_f != nil {
				if ev.key == .C && !has_shift {
					sel_txt := field_selected_text(target_f)
					payload := len(sel_txt) > 0 ? sel_txt : field_str(target_f)
					if len(payload) > 0 {
						diri_os_clipboard_set(raw_data(payload), i32(len(payload)))
					}
					return true, false
				}
				if ev.key == .X && !has_shift {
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
					clip := note_clipboard_text(context.temp_allocator)
					if len(clip) > 0 {
						allow_nl := !ed.editing_title && ed.active_block_idx >= 0 && ed.active_block_idx < len(ed.doc.blocks) &&
							note_block_is_multiline_enter(&ed.doc.blocks[ed.active_block_idx], ed.editing_detail)
						if !ed.editing_title && !allow_nl && !has_shift && strings.contains_any(clip, "\r\n") {
							_ = note_paste_multiline_into_block(ed, clip, elapsed_sec)
							return true, false
						}
						if field_append_text(target_f, clip, allow_newlines = allow_nl) {
							note_commit_active_field(ed)
							note_mark_dirty(ed, elapsed_sec)
							return true, ed.editing_title
						}
					}
					return true, false
				}
			} else if ev.key == .V {
				clip := note_clipboard_text(context.temp_allocator)
				if len(clip) > 0 do _ = note_paste_unfocused(ed, clip, has_shift, elapsed_sec)
				return true, false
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
					b.chat = {}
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

			// At the start of an item the room is made above it: the words keep their block, and with it
			// their tick and their chat.
			if len(left) == 0 && len(right) > 0 && next_kind == b.kind && note_is_list_kind(b.kind) {
				note_commit_active_field(ed)
				at := ed.active_block_idx
				_ = note_insert_block(&ed.doc, at, next_kind, indent = next_indent)
				ed.active_block_idx = at + 1
				note_focus_block(ed, at + 1, false, 0)
				note_mark_dirty(ed, elapsed_sec)
				return true, false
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
						b.chat = {}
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
				at_word_start := (slash_pos == 0) || (slash_pos > 0 && (field_bytes(&ed.active_field)[slash_pos - 1] == ' ' || field_bytes(&ed.active_field)[slash_pos - 1] == '\n'))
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
					if cur_b.kind != .Todo_Item do cur_b.chat = {}
					cur_b.checked = chk
					if len(lang) > 0 {
						delete(cur_b.lang)
						cur_b.lang = strings.clone(lang)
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
	lines := make([]Wrapped_Line, 64, context.temp_allocator)
	n := note_wrap_lines_with_trailing(txt, max_w, size_pt, style, lines)
	for n == len(lines) { // every line of a long block, not the first ones
		lines = make([]Wrapped_Line, len(lines) * 4, context.temp_allocator)
		n = note_wrap_lines_with_trailing(txt, max_w, size_pt, style, lines)
	}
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
		draw_text_ellipsized(dl, placeholder, x, Rect{x, y, max_w, line_h}, max_w, size_pt, note_muted_color(th), style)
	}

	for i in 0 ..< n {
		ln := lines[i]
		ly := y + f32(i) * line_h
		if i != caret_line && (ly + line_h < dl.clip.y || ly > dl.clip.y + dl.clip.h) do continue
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
	caption_pt: f32 = 12.0,
	out_end: ^f32 = nil,
) -> f32 {
	if len(text) == 0 do return line_h
	wdoc: Words_Doc
	wdoc.spans = make([dynamic]Words_Span, 0, 8, context.temp_allocator)
	base_flags: Words_Inline_Flags = strike ? {.Strike} : {}
	words_parse_inline_into(&wdoc, text, base_flags)
	if len(wdoc.spans) == 0 do return line_h
	return words_layout_or_draw_spans(
		dl, wdoc.spans[:], x, y, max_w, size_pt, line_h, style, col, th,
		typeset = true, caption_pt = caption_pt, out_end_x = out_end,
	)
}

// Where the last row of what is being written ends.
@(private = "file")
note_field_end :: proc(f: ^Text_Field, x, max_w, size_pt: f32) -> f32 {
	txt := field_str(f)
	lines := make([]Wrapped_Line, 64, context.temp_allocator)
	n := note_wrap_lines_with_trailing(txt, max_w, size_pt, .Regular, lines)
	if n == 0 || n == len(lines) do return x + max_w
	return x + measure_text(txt[lines[n - 1].start:lines[n - 1].end], size_pt, .Regular)
}

// Ordered list marker matching Fluid Functionalism .typeset ol nesting:
// level 0 = decimal (1.), level 1 = lower-alpha (a.), level 2 = lower-roman (i.), cycling.
note_ordered_marker :: proc(buf: []u8, num, indent: int) -> string {
	n := max(1, num)
	switch clamp(indent, 0, 4) % 3 {
	case 0:
		return fmt.bprintf(buf, "%d.", n)
	case 1:
		v := n - 1
		if v < 26 {
			return fmt.bprintf(buf, "%c.", u8('a' + v))
		}
		hi := (v / 26) - 1
		lo := v % 26
		if hi < 26 {
			return fmt.bprintf(buf, "%c%c.", u8('a' + hi), u8('a' + lo))
		}
		return fmt.bprintf(buf, "%d.", n)
	case 2:
		if n <= 39 {
			rom_tens := [4]string{"", "x", "xx", "xxx"}
			rom_ones := [10]string{"", "i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix"}
			return fmt.bprintf(buf, "%s%s.", rom_tens[n / 10], rom_ones[n % 10])
		}
		return fmt.bprintf(buf, "%d.", n)
	}
	return fmt.bprintf(buf, "%d.", n)
}

// ── Block Renderer (All 14 Block Types, Fluid Functionalism .typeset) ────────

// Space only goes above a block (zero bottom margin), matching .typeset CSS cascade 1-to-1.
note_is_list_kind :: proc(k: Note_Block_Kind) -> bool {
	return k == .Bulleted_List || k == .Numbered_List || k == .Todo_Item
}

note_block_gap_before :: proc(
	prev_kind: Note_Block_Kind,
	has_prev: bool,
	kind: Note_Block_Kind,
	ts: Note_Typeset,
	prev_indent: int = 0,
	indent: int = 0,
) -> f32 {
	if kind == .Divider do return ts.space_rule
	if !has_prev do return ts.space_heading // immediately below the Display page title (h1)
	if prev_kind == .Divider do return ts.space_rule
	if prev_kind == .Heading_1 || prev_kind == .Heading_2 || prev_kind == .Heading_3 {
		return ts.space_heading
	}
	if note_is_list_kind(kind) && note_is_list_kind(prev_kind) && (prev_kind == kind || indent > 0 || prev_indent > 0) {
		return ts.space_item
	}
	if kind == .Heading_1 || kind == .Heading_2 do return ts.space_section
	if kind == .Heading_3 do return ts.space_subsection
	return ts.space_block
}

// Measures or draws a single block at `(col_x, y)` with width `col_w`, returning rendered height.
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
	ts := note_typeset_from_sm(sm)
	fg := th.text
	muted := note_muted_color(th)
	bdr_col := note_border_color(th)
	tint_bg := Color{fg[0], fg[1], fg[2], 0.07}
	is_active := focused && !ed.editing_title && ed.active_block_idx == idx
	is_active_main := is_active && !ed.editing_detail
	is_active_detail := is_active && ed.editing_detail
	pt, lh, fstyle := note_block_typography(b.kind, sm)
	indent_lvl := clamp(b.indent, 0, 4)
	indent_px := f32(indent_lvl) * ts.sub_indent
	dim_drag := ed.drag_active && idx >= ed.blk.drag_lo && idx <= ed.blk.drag_hi
	heading_col := dim_drag ? muted : fg
	body_col := idx < len(ed.geom) ? mln_mix(muted, fg, max(0, ed.geom[idx].lamp)) : muted

	switch b.kind {
	case .Paragraph, .Heading_1, .Heading_2, .Heading_3:
		is_heading := b.kind != .Paragraph
		txt_col := is_heading ? heading_col : body_col
		ph := ""
		if b.kind == .Paragraph && is_active_main && len(ed.doc.blocks) == 1 do ph = "Type / for blocks"
		else if b.kind == .Heading_1 do ph = "Heading 1"
		else if b.kind == .Heading_2 do ph = "Heading 2"
		else if b.kind == .Heading_3 do ph = "Heading 3"

		tw := max(40.0, col_w)
		if is_active_main {
			return draw_note_editable_field(dl, &ed.active_field, col_x, y, tw, pt, lh, fstyle, txt_col, ph, th, true, out_ime_rect)
		}
		if len(b.text) == 0 {
			if dl != nil && len(ph) > 0 {
				draw_text_ellipsized(dl, ph, col_x, Rect{col_x, y, tw, lh}, tw, pt, muted, fstyle)
			}
			return lh
		}
		return draw_note_rich_text(dl, b.text, col_x, y, tw, pt, lh, fstyle, txt_col, th, caption_pt = ts.caption_pt)

	case .Bulleted_List:
		tx := col_x + ts.indent + indent_px
		tw := max(40.0, col_x + col_w - tx)
		if dl != nil {
			cy := y + lh * 0.5
			dot: f32 = 4.5
			// Marker sits cleanly inside the indent, 4px before the text.
			dx := tx - 4.0 - dot - 4.0
			if indent_lvl == 0 {
				draw_rect(dl, Rect{dx, cy - dot * 0.5, dot, dot}, muted, dot * 0.5)
			} else {
				draw_rect(dl, Rect{dx, cy - dot * 0.5, dot, dot}, Color{0, 0, 0, 0}, dot * 0.5, muted, 1.1)
			}
		}
		if is_active_main {
			return draw_note_editable_field(dl, &ed.active_field, tx, y, tw, pt, lh, .Regular, body_col, "List item", th, true, out_ime_rect)
		}
		return draw_note_rich_text(dl, b.text, tx, y, tw, pt, lh, .Regular, body_col, th, caption_pt = ts.caption_pt)

	case .Numbered_List:
		tx := col_x + ts.indent + indent_px
		tw := max(40.0, col_x + col_w - tx)
		if dl != nil {
			nbuf: [16]u8
			nlbl := note_ordered_marker(nbuf[:], num_label, indent_lvl)
			nw := measure_text(nlbl, pt, .Tabular)
			nx := max(col_x + indent_px, tx - 4.0 - nw)
			draw_text_centered_y(dl, nlbl, nx, Rect{nx, y, nw + 2.0, lh}, pt, muted, .Tabular)
		}
		if is_active_main {
			return draw_note_editable_field(dl, &ed.active_field, tx, y, tw, pt, lh, .Regular, body_col, "List item", th, true, out_ime_rect)
		}
		return draw_note_rich_text(dl, b.text, tx, y, tw, pt, lh, .Regular, body_col, th, caption_pt = ts.caption_pt)

	case .Todo_Item:
		bx := col_x + indent_px
		tx := bx + ts.check_sz + ts.check_gap
		tw := max(40.0, col_x + col_w - tx)
		chk_r := Rect{bx, y + math.round((lh - ts.check_sz) * 0.5), ts.check_sz, ts.check_sz}
		if dl != nil {
			if idx < len(ed.geom) do ed.geom[idx].check = chk_r
			chk_hov := !blocked && rect_contains(chk_r, mx, my)
			hov_bdr := Color{fg[0], fg[1], fg[2], 0.40}
			// Fluid Functionalism CheckboxItem: outline steps aside for the tick alone when checked,
			// never a filled box; on hover, the outline darkens (and returns around a checked tick).
			if b.checked {
				if chk_hov {
					draw_rect(dl, chk_r, Color{0, 0, 0, 0}, ts.check_radius, hov_bdr, 1.5)
				}
				draw_ui_icon(dl, .Check, chk_r.x + chk_r.w * 0.5, chk_r.y + chk_r.h * 0.5, ts.check_sz - 2.0, fg)
			} else {
				bdr := chk_hov ? hov_bdr : bdr_col
				draw_rect(dl, chk_r, Color{0, 0, 0, 0}, ts.check_radius, bdr, 1.5)
			}
		}
		h, end := f32(0), tx + tw
		if is_active_main {
			h = draw_note_editable_field(dl, &ed.active_field, tx, y, tw, pt, lh, .Regular, body_col, "To-do", th, true, out_ime_rect)
			if b.chat.n > 0 do end = note_field_end(&ed.active_field, tx, tw, pt)
		} else do h = draw_note_rich_text(dl, b.text, tx, y, tw, pt, lh, .Regular, body_col, th, strike = b.checked, caption_pt = ts.caption_pt, out_end = &end)
		if idx < len(ed.geom) {
			ed.geom[idx].end = end
			h = note_agent_name_place(ed, idx, tx, y, tw, h, end, ts) // notes_agent.odin
		}
		return h

	case .Toggle:
		chev_sz := ts.check_sz
		chev_r := Rect{col_x, y + math.round((lh - chev_sz) * 0.5), chev_sz, chev_sz}
		tx := col_x + ts.indent
		tw := max(40.0, col_w - ts.indent)
		if dl != nil {
			if idx < len(ed.geom) do ed.geom[idx].check = chev_r
			chev_hov := !blocked && rect_contains(chev_r, mx, my)
			if chev_hov do draw_rect(dl, chev_r, th.hover_fill, 4.0)
			ic: UI_Icon = b.collapsed ? .Chevron_Right : .Chevron_Down
			draw_ui_icon(dl, ic, chev_r.x + chev_r.w * 0.5, chev_r.y + chev_r.h * 0.5, chev_sz - 3.0, chev_hov ? fg : muted)
		}
		hdr_h: f32
		if is_active_main {
			hdr_h = draw_note_editable_field(dl, &ed.active_field, tx, y, tw, pt, lh, .Semibold, heading_col, "Toggle", th, true, out_ime_rect)
		} else if len(b.text) == 0 {
			if dl != nil do draw_text_ellipsized(dl, "Toggle", tx, Rect{tx, y, tw, lh}, tw, pt, muted, .Semibold)
			hdr_h = lh
		} else {
			hdr_h = draw_note_rich_text(dl, b.text, tx, y, tw, pt, lh, .Semibold, heading_col, th, caption_pt = ts.caption_pt)
		}

		if b.collapsed do return hdr_h

		// Expanded collapsible body
		det_gap := ts.space_item
		det_y := y + hdr_h + det_gap
		det_x := tx
		det_w := tw
		det_h: f32
		if is_active_detail {
			det_h = draw_note_editable_field(dl, &ed.active_field, det_x, det_y, det_w, ts.body_pt, ts.body_lh, .Regular, body_col, "Details", th, true, out_ime_rect)
		} else if len(b.detail) == 0 {
			// Empty body: a quiet placeholder only while the pointer is on this toggle.
			if dl != nil && ed.hovered_block_idx == idx {
				draw_text_ellipsized(dl, "Details", det_x, Rect{det_x, det_y, det_w, ts.body_lh}, det_w, ts.body_pt, muted, .Regular)
			}
			det_h = ts.body_lh
		} else {
			det_h = draw_note_rich_text(dl, b.detail, det_x, det_y, det_w, ts.body_pt, ts.body_lh, .Regular, body_col, th, caption_pt = ts.caption_pt)
		}
		if dl != nil {
			draw_rect(dl, Rect{col_x + math.round(chev_sz * 0.5) - 1.0, det_y + 2.0, 2.0, max(12.0, det_h - 4.0)}, bdr_col, 1.0)
			if idx < len(ed.geom) {
				ed.geom[idx].detail = Rect{det_x - 4.0, det_y - 2.0, det_w + 8.0, det_h + 4.0}
			}
		}
		return hdr_h + det_gap + det_h

	case .Quote:
		// .typeset blockquote: 1em left padding, 2px solid border, muted Regular body.
		tx := col_x + ts.body_pt
		tw := max(40.0, col_w - ts.body_pt)
		h: f32
		if is_active_main {
			h = draw_note_editable_field(dl, &ed.active_field, tx, y, tw, pt, lh, .Regular, body_col, "Quote", th, true, out_ime_rect)
		} else if len(b.text) == 0 {
			if dl != nil do draw_text_ellipsized(dl, "Quote", tx, Rect{tx, y, tw, lh}, tw, pt, muted, .Regular)
			h = lh
		} else {
			h = draw_note_rich_text(dl, b.text, tx, y, tw, pt, lh, .Regular, body_col, th, caption_pt = ts.caption_pt)
		}
		if dl != nil {
			draw_rect(dl, Rect{col_x, y + 1.0, 2.0, max(14.0, h - 2.0)}, bdr_col)
		}
		return h

	case .Callout:
		pad_y: f32 = note_is_compact(sm) ? 8.0 : 10.0
		pad_x: f32 = note_is_compact(sm) ? 10.0 : 12.0
		has_icon := len(b.icon) > 0 && b.icon != "💡" // default mark is decoration, not content
		tx := col_x + (has_icon ? 36.0 : pad_x)
		tw := max(40.0, col_x + col_w - pad_x - tx)
		body_h: f32
		if is_active_main {
			body_h = draw_note_editable_field(nil, &ed.active_field, tx, y + pad_y, tw, pt, lh, .Regular, body_col, "Callout", th, false, nil)
		} else if len(b.text) == 0 {
			body_h = lh
		} else {
			body_h = draw_note_rich_text(nil, b.text, tx, y + pad_y, tw, pt, lh, .Regular, body_col, th, caption_pt = ts.caption_pt)
		}
		card_h := body_h + pad_y * 2.0
		if dl != nil {
			cr := Rect{col_x, y, col_w, card_h}
			draw_rect(dl, cr, tint_bg, 8.0)
			if has_icon do draw_text_centered_y(dl, b.icon, col_x + pad_x, Rect{col_x + pad_x, y + pad_y, 20.0, lh}, ts.subtitle_pt, fg, .Regular)
			if is_active_main {
				_ = draw_note_editable_field(dl, &ed.active_field, tx, y + pad_y, tw, pt, lh, .Regular, body_col, "Callout", th, true, out_ime_rect)
			} else if len(b.text) == 0 {
				draw_text_ellipsized(dl, "Callout", tx, Rect{tx, y + pad_y, tw, lh}, tw, pt, muted, .Regular)
			} else {
				_ = draw_note_rich_text(dl, b.text, tx, y + pad_y, tw, pt, lh, .Regular, body_col, th, caption_pt = ts.caption_pt)
			}
		}
		return card_h

	case .Code_Block:
		// .typeset pre: caption size/leading (12/16, compact 11/14), 7% tint, 8px radius, 0.75em 1em pad.
		pad_y: f32 = math.round(pt * 0.75)
		pad_x: f32 = pt
		code_x := col_x + pad_x
		code_w := max(40.0, col_w - pad_x * 2.0)
		body_h: f32
		if is_active_main {
			body_h = draw_note_editable_field(nil, &ed.active_field, code_x, y + pad_y, code_w, pt, lh, .Mono, fg, "Code", th, false, nil)
		} else {
			clines := strings.split_lines(b.text, context.temp_allocator)
			body_h = f32(max(1, len(clines))) * lh
		}
		card_h := pad_y * 2.0 + max(lh, body_h)
		if dl != nil {
			cr := Rect{col_x, y, col_w, card_h}
			draw_rect(dl, cr, tint_bg, 8.0)
			if is_active_main {
				draw_rect(dl, cr, Color{0, 0, 0, 0}, 8.0, th.focus_ring, 1.0)
			}
			old := clip_push(dl, cr)
			defer dl.clip = old

			body_y := cr.y + pad_y
			if is_active_main {
				_ = draw_note_editable_field(dl, &ed.active_field, code_x, body_y, code_w, pt, lh, .Mono, fg, "Code", th, true, out_ime_rect)
			} else if len(b.text) == 0 {
				draw_text_ellipsized(dl, "Code", code_x, Rect{code_x, body_y, code_w, lh}, code_w, pt, muted, .Mono)
			} else {
				clines := strings.split_lines(b.text, context.temp_allocator)
				cy := body_y
				for cl in clines {
					if len(cl) > 0 {
						draw_text_ellipsized(dl, cl, code_x, Rect{code_x, cy, code_w, lh}, code_w, pt, fg, .Mono)
					}
					cy += lh
				}
			}

			is_copied := ed.copied_code_idx == idx && ed.copied_code_flash > 0
			if is_copied || ed.hovered_block_idx == idx {
				clbl := is_copied ? "Copied" : "Copy"
				bw := measure_text(clbl, ts.caption_pt, .Regular) + 16.0
				cbtn := Rect{cr.x + cr.w - bw - 6.0, cr.y + 5.0, bw, ts.caption_lh + 6.0}
				if idx < len(ed.geom) do ed.geom[idx].copy_code = cbtn
				chov := !blocked && rect_contains(cbtn, mx, my)
				draw_rect(dl, cbtn, chov ? th.active_fill : surface_color(th, 2), 5.0)
				draw_text_centered_y(dl, clbl, cbtn.x + 8.0, cbtn, ts.caption_pt, chov ? fg : muted, .Regular)
			}
		}
		return card_h

	case .Divider:
		// .typeset hr: 1px solid border; 24px (16px compact) rhythm comes from note_block_gap_before.
		if dl != nil {
			line_col := (is_active || ed.hovered_block_idx == idx) ? th.border_strong : bdr_col
			draw_rect(dl, Rect{col_x, y, col_w, 1.0}, line_col)
		}
		return 1.0

	case .Table:
		return draw_note_table(dl, ed, idx, col_x, y, col_w, th, sm, mx, my, blocked, is_active_main, out_ime_rect)

	case .Math_Equation:
		tex := is_active_main ? field_str(&ed.active_field) : b.text
		mpt: f32 = note_is_compact(sm) ? 16.0 : 18.0
		mw, masc, mdesc, mroot := words_math_measure(len(tex) > 0 ? tex : " ", mpt)
		preview_h := max(52.0, masc + mdesc + 24.0)
		edit_h: f32 = 0.0
		if is_active_main {
			edit_h = draw_note_editable_field(nil, &ed.active_field, col_x + 12.0, y + preview_h + 8.0, max(40.0, col_w - 24.0), pt, lh, .Mono, fg, "LaTeX", th, false, nil) + 18.0
		}
		total_h := preview_h + edit_h

		if dl != nil {
			mr := Rect{col_x, y, col_w, preview_h}
			draw_rect(dl, mr, tint_bg, 8.0)
			if is_active_main {
				draw_rect(dl, mr, Color{0, 0, 0, 0}, 8.0, th.focus_ring, 1.0)
			}
			old := clip_push(dl, mr)
			mx_draw := mr.x + max(16.0, (mr.w - mw) * 0.5)
			base_y := mr.y + (mr.h - (masc + mdesc)) * 0.5 + masc
			if len(tex) > 0 {
				math_draw_node(dl, mroot, mx_draw, base_y, mpt, fg)
			} else {
				draw_text_center(dl, "Equation", mr, ts.body_pt, muted, .Regular)
			}
			dl.clip = old

			if is_active_main {
				er := Rect{col_x, y + preview_h + 4.0, col_w, edit_h - 4.0}
				draw_rect(dl, er, tint_bg, 8.0)
				_ = draw_note_editable_field(dl, &ed.active_field, er.x + 12.0, er.y + 7.0, max(40.0, er.w - 24.0), pt, lh, .Mono, fg, "LaTeX", th, true, out_ime_rect)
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
	h = (h ~ note_agent_layout_bits(b)) * 0x100000001b3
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

	ts := note_typeset_from_sm(sm)
	muted := note_muted_color(th)
	pop_w: f32 = min(220.0, max(180.0, vp.w - 32.0))
	q := note_slash_query_str(&ed.slash)
	show_hdr := (ed.slash.slash_byte_pos < 0 && len(q) > 0)
	hdr_h: f32 = show_hdr ? 28.0 : 0.0
	item_h: f32 = note_is_compact(sm) ? 28.0 : 32.0
	pad: f32 = 4.0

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

	ns_glass := glass_enabled() && !glass_workspace_covered()
	ns_tok: Glass_Token
	if ns_glass {
		ns_tok = glass_surface_begin(dl, GLASS_ID_POPOVER, pr, 12.0)
	} else {
		draw_surface(dl, pr, 4, 12.0, th, 2)
	}
	defer if ns_glass do glass_surface_end(dl, ns_tok)
	old := clip_push(dl, pr)
	defer dl.clip = old

	if show_hdr {
		hdr_r := Rect{pr.x, pr.y, pr.w, hdr_h}
		draw_rect(dl, Rect{pr.x, pr.y + hdr_h, pr.w, 1.0}, th.border)
		qbuf: [80]u8
		hdr_txt := fmt.bprintf(qbuf[:], "/%s", q)
		draw_text_ellipsized(dl, hdr_txt, pr.x + 12.0, hdr_r, max(40.0, pr.w - 24.0), ts.caption_pt, th.text, .Regular)
	}

	list_clip := Rect{pr.x, pr.y + hdr_h, pr.w, max(0, pr.h - hdr_h)}
	list_old := clip_push(dl, list_clip)
	defer dl.clip = list_old

	cy := list_clip.y + pad - ed.slash.scroll_y
	if ed.slash.filtered_count == 0 {
		draw_text_center(dl, "No matches", Rect{pr.x, cy, pr.w, 34.0}, ts.caption_pt, muted, .Regular)
		return false
	}

	for i in 0 ..< ed.slash.filtered_count {
		item := NOTE_SLASH_ITEMS[ed.slash.filtered[i]]
		ir := Rect{pr.x + 4.0, cy, pr.w - 8.0, item_h}
		if i < len(ed.slash_item_rects) {
			// Only expose hit rect while visible inside the scroll clip!
			ed.slash_item_rects[i] = (ir.y + ir.h >= list_clip.y && ir.y <= list_clip.y + list_clip.h) ? ir : Rect{}
		}

		hov := !blocked && rect_contains(list_clip, mx, my) && rect_contains(ir, mx, my)
		if hov do over_item = true
		is_sel := (i == ed.slash.selected)
		if is_sel {
			if !skin_draw_selection_row(dl, ir, 8.0, th) do draw_rect(dl, ir, th.active_fill, 8.0)
		} else if hov {
			if !skin_draw_hover_row(dl, ir, 8.0, th) do draw_rect(dl, ir, th.hover_fill, 8.0)
		}

		tx := ir.x + 8.0
		sc_w := len(item.shortcut) > 0 ? (measure_text(item.shortcut, ts.caption_pt, .Mono) + 8.0) : 0.0
		avail_w := max(40.0, (ir.x + ir.w - sc_w - 6.0) - tx)
		title_col := skin_selection_fg(th, is_sel, th.text)
		draw_text_ellipsized(dl, item.title, tx, ir, avail_w, ts.body_pt, title_col, is_sel ? .Semibold : .Regular)

		if len(item.shortcut) > 0 {
			sr := Rect{ir.x + ir.w - sc_w - 4.0, ir.y, sc_w, ir.h}
			sc_col := skin_selection_sub_fg(th, is_sel, muted)
			draw_text_centered_y(dl, item.shortcut, sr.x + 4.0, sr, ts.caption_pt, sc_col, .Mono)
		}

		cy += item_h
	}

	// Scrollbar thumb when scrollable (skin-aware thumb or minimal overlay thumb)
	if ed.slash.max_scroll_y > 1.0 && list_content_h > 1.0 {
		frac := clamp(list_vis_h / list_content_h, 0.16, 1.0)
		th_h := max(22.0, (list_vis_h - 12.0) * frac)
		ty := list_clip.y + 6.0 + (ed.slash.scroll_y / ed.slash.max_scroll_y) * (list_vis_h - 12.0 - th_h)
		if !skin_draw_scrollbar_thumb(dl, Rect{pr.x + pr.w - 7.0, ty, 5.0, th_h}, th) {
			sb_col := th.dark ? Color{1, 1, 1, 0.18} : Color{0, 0, 0, 0.16}
			draw_rect(dl, Rect{pr.x + pr.w - 4.5, ty, 2.5, th_h}, sb_col, 1.25)
		}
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
	if !skin_draw_canvas(dl, vp, th) do draw_rect(dl, vp, surface_color(th, 1), 0)

	if !ed.loaded {
		ts0 := note_typeset_from_sm(sm)
		draw_text_center(dl, "No note open", vp, ts0.body_pt, note_muted_color(th), .Regular)
		return anim, .Arrow
	}

	ts := note_typeset_from_sm(sm)
	muted := note_muted_color(th)
	ed.last_compact = note_is_compact(sm)

	// ── 1. Clean Minimal Editorial Column (zero toolbar bloat, silent auto-save!) ─
	ed.toolbar_save_r = {}
	ed.toolbar_copy_md_r = {}
	ed.toolbar_export_r = {}
	body_vp := vp
	if body_vp.h <= 1 do return anim, cursor

	gutter_w: f32 = 48.0
	col_x, col_w, sliding := note_column(ed, body_vp, dt) // notes_agent.odin
	anim |= sliding
	ed.content_x = col_x
	ed.content_w = col_w
	ed.view_w = vp.w
	asking := note_ask_on(ed)
	is_blocked, blocked := blocked, blocked || asking // the note's own controls rest while it asks

	// Reset cached hit rects for this frame (heights stay cached).
	ed.block_rect_count = 0
	if len(ed.geom) < len(ed.doc.blocks) do resize(&ed.geom, len(ed.doc.blocks))
	for i in 0 ..< len(ed.doc.blocks) {
		ed.geom[i].check = {}
		ed.geom[i].action = {}
		ed.geom[i].badge = {}
		ed.geom[i].handle = {}
		ed.geom[i].copy_code = {}
		ed.geom[i].add_row = {}
		ed.geom[i].add_col = {}
		ed.geom[i].detail = {}
		ed.geom[i].tbl.vis = {}
		ed.geom[i].tbl.row_handle = {}
		ed.geom[i].tbl.col_handle = {}
	}

	note_agents_step(ed, ts)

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

	compact_bit: u64 = ed.last_compact ? 1 : 0
	width_bits := u64(transmute(u32)col_w) | (u64(transmute(u32)ts.body_pt) << 32) ~ (compact_bit << 63) ~ (ed.side ? 1 << 62 : 0) ~ (u64(text_fonts_gen()) * 0x9E3779B97F4A7C15)
	anim |= scroll_area_step(&ed.scroll, body_vp.h, dt)
	if !ed.editing_title {
		untitled := note_title_is_default(ed.doc.title)
		_, t_h := measure_text_wrapped(untitled ? NOTE_UNTITLED : ed.doc.title, max(80.0, col_w), ts.display_pt, ts.display_lh, .Bold)
		note_anchor_frame(ed, 44.0 + max(ts.display_lh, t_h), col_x, col_w, width_bits, body_vp, th, sm, focused)
	}
	start_y := body_vp.y + 44.0 - scroll_shown(&ed.scroll)
	y := start_y

	// ── 2. Display Page Title (28/34 Bold, compact 24/30 Bold) ──────────────
	title_x := col_x
	title_w := max(80.0, col_w)
	title_h: f32
	title_from := dl.count
	if ed.editing_title && focused {
		title_h = draw_note_editable_field(dl, &ed.title_field, title_x, y, title_w, ts.display_pt, ts.display_lh, .Bold, th.text, NOTE_UNTITLED, th, true, out_ime_rect)
	} else {
		untitled := note_title_is_default(ed.doc.title)
		disp_title := untitled ? NOTE_UNTITLED : ed.doc.title
		title_h = max(ts.display_lh, draw_text_wrapped(dl, disp_title, title_x, y, title_w, ts.display_pt, ts.display_lh, untitled ? muted : th.text, .Bold))
	}

	ed.title_r = Rect{col_x, y, col_w, max(ts.display_lh, title_h)}
	over_note := !is_blocked && rect_contains(body_vp, mx, my)
	named := !note_title_is_default(ed.doc.title)
	anim |= note_lamp_step(&ed.title_lamp, asking, named && !g_note_chat.title_off, named && over_note && rect_contains(ed.title_r, mx, my), dt)
	mln_fade(dl, title_from, note_lamp_alpha(ed.title_lamp), 0)
	if !blocked && rect_contains(body_vp, mx, my) && rect_contains(ed.title_r, mx, my) && !ed.slash.open {
		cursor = .IBeam
	}

	y += ed.title_r.h

	// ── 4. Render All Blocks + Left-Margin Hover Drag Grip ──────────────────
	new_hovered := -1
	num_counters: [5]int
	max_draw_blocks := len(ed.doc.blocks)
	ed.block_rect_count = max_draw_blocks
	// Blocks outside this band are laid out from their cached height and never drawn, so a long
	// note costs the same per frame as a short one (the active block is always measured live).
	vis_top := body_vp.y - 40.0
	vis_bot := body_vp.y + body_vp.h + 40.0

	prev_kind: Note_Block_Kind
	prev_indent := 0
	anchored := false
	under := NOTE_UNDER_NONE
	for i in 0 ..< max_draw_blocks {
		b := &ed.doc.blocks[i]
		y += note_block_gap_before(prev_kind, i > 0, b.kind, ts, prev_indent, b.indent)
		prev_kind = b.kind
		prev_indent = b.indent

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
		blk_from := dl.count
		anim |= note_lamp_step(&g.lamp, asking, asking && note_chat_is_lit(&g_note_chat, b), over_note && ed.hovered_block_idx == i, dt)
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
			mln_fade(dl, blk_from, note_lamp_alpha(g.lamp), 0)
		}
		br := Rect{col_x, y, col_w, b.kind == .Divider ? 1.0 : max(ts.body_lh, blk_h)}
		ed.geom[i].block = br
		note_anchor_note(ed, i, br.y, br.h, body_vp, &anchored)

		// Hover row band includes left-margin handle gutter so moving mouse onto grip never flickers.
		band_pad: f32 = b.kind == .Divider ? 8.0 : 2.0
		hover_band := Rect{col_x - gutter_w, y - band_pad, col_w + gutter_w + (b.kind == .Table ? 24.0 : 0.0), br.h + band_pad * 2.0}
		if !is_blocked && !ed.slash.open && rect_contains(body_vp, mx, my) && rect_contains(hover_band, mx, my) {
			new_hovered = i
		}

		if br.y + br.h >= body_vp.y && br.y <= body_vp.y + body_vp.h {
			note_chat_action(dl, ed, i, ts, th, mx, my, blocked, new_hovered == i || is_live)
			anim |= note_agent_draw(dl, ed, i, body_vp, ts, th, mx, my, dt, is_blocked)
		}

		// One drag grip in the margin, only under the pointer (or while dragging). Inserting a block
		// is `/` or Enter, so there is no separate `+` button.
		show_handles := (new_hovered == i && !ed.blk.marquee && !asking) || (ed.drag_active && ed.drag_src_idx == i)
		if ed.geom[i].badge.w > 0 do show_handles = false // its agent is the grip
		if show_handles && br.y + br.h >= body_vp.y && br.y <= body_vp.y + body_vp.h {
			_, lh0, _ := note_block_typography(b.kind, sm)
			hy := b.kind == .Divider ? (br.y - 9.5) : (br.y + min(lh0, br.h) * 0.5 - 10.0)
			if b.kind == .Callout || b.kind == .Code_Block || b.kind == .Math_Equation do hy = br.y + 4.0
			hand_r := Rect{col_x - 24.0, hy, 18.0, 20.0}
			ed.geom[i].handle = hand_r
			h_hov := !blocked && !ed.slash.open && rect_contains(hand_r, mx, my)
			if h_hov || (ed.drag_active && ed.drag_src_idx == i) {
				draw_rect(dl, hand_r, th.hover_fill, 4.0)
				cursor = .Pointer
			}
			draw_note_grip(dl, hand_r.x + hand_r.w * 0.5, hand_r.y + hand_r.h * 0.5, h_hov ? th.text : muted)
		}

		// Cursor feedback for interactive targets inside block
		if !blocked && !ed.slash.open && rect_contains(body_vp, mx, my) {
			if tc, on := note_table_cursor(ed, i, mx, my); on && b.kind == .Table {
				cursor = tc
			} else if g.action.w > 0 && (rect_contains(g.action, mx, my) || rect_contains(g.badge, mx, my)) {
				cursor = .Pointer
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

		y += br.h
		if at := note_under_step(ed, &under, i); at >= 0 {
			under_h, moving := note_under_draw(dl, ed, at, y, body_vp, ts, th, mx, my, dt, is_blocked, focused, out_ime_rect)
			anim |= moving
			if over_note && !blocked && note_card_over(ed, mx, my) do cursor = .Pointer
			y += under_h
		}
	}
	if asking {
		if ed.hovered_block_idx != new_hovered do anim = true // it brightens from the next frame on
		if !is_blocked do cursor = note_ask_cursor(ed, body_vp, mx, my)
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
	if link := ed.reveal_chat; link.n > 0 {
		ed.reveal_chat = {}
		if i := ed.active_block_idx; i >= 0 && i < len(ed.doc.blocks) && ed.doc.blocks[i].chat == link {
			y := ed.geom[i].block.y - body_vp.y
			if y < 0 || y + ts.body_lh > body_vp.h {
				ed.anchor = {}
				to := clamp(ed.scroll.offset + y - body_vp.h * 0.3, 0, max(0, ed.scroll.content_h - body_vp.h))
				if g_marks_still do ed.scroll.offset = to
				else do ed.scroll.coast = to - ed.scroll.offset
				anim = true
			}
		}
	}
	if to := scroll_anchor_clamp(&ed.anchor, ed.scroll.offset, ed.scroll.content_h - body_vp.h); to != ed.scroll.offset {
		ed.scroll.offset = to
		anim = true
	}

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
note_click_empty :: proc(ed: ^Note_Editor_State, x, y: f32, elapsed_sec: f64) {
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
note_editor_after_external_edit :: proc(ed: ^Note_Editor_State, elapsed_sec: f64) {
	note_commit_active_field(ed)
	note_mark_dirty(ed, elapsed_sec)
}
