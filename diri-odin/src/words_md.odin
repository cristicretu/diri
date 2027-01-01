package diri

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "../sysport/posix"
import "core:unicode/utf8"

// ═════════════════════════════════════════════════════════════════════════════
// WORDS_MD — Native Odin Port of @pierre/words (diffs.com/words)
//
// Faithful to Pierre's ultra-fast 2-pass flat-record architecture:
//   Pass 0 (streaming): Repair unfinished trailing syntax on a display copy
//                       (complete.wat) — never flashes raw ** / ` / ``` / ](
//   Pass 1 (block):     Single-pass line scanner -> flat Words_Block records
//                       (block.wat + blockscan.wat) — zero AST heap pointers!
//   Pass 2 (inline):    Fast plain-text short-circuit + CommonMark/GFM inline
//                       delimiter & code-span scanner -> flat Words_Span array
//   Backends:           Direct Metal rich-text layout + syntax-colored code
//                       blocks (GUI) AND ANSI terminal renderer (TUI)
// ═════════════════════════════════════════════════════════════════════════════

Words_Block_Kind :: enum u8 {
	Paragraph,
	Heading,
	Code_Fence,
	Blockquote,
	List_Item,
	Thematic_Break,
	Table,
	Image,
	Math_Block,
	Footnote_Def,
	Visual,
	Mermaid,
	Details,
}

Words_Align :: enum u8 {
	Left,
	Center,
	Right,
}

Words_Inline_Flag :: enum u8 {
	Bold,
	Italic,
	Code,
	Strike,
	Link,
	Kbd,
	Math,
	Footnote,
}

Words_Inline_Flags :: bit_set[Words_Inline_Flag; u8]

Words_Span :: struct {
	text:  string,
	url:   string,
	flags: Words_Inline_Flags,
	item:  u8,  // a table cell's list (words_parse_cell_into): > 0 starts a line indented item - 1 levels
	mark:  i16, // with `item`: -1 a bullet, n > 0 its number, 0 none (text after a list)
}

Words_Block :: struct {
	kind:             Words_Block_Kind,
	level:            u8,   // Heading 1..6, List indent 0..4, or Blockquote nesting depth 1..4
	quote_depth:      u8,   // Blockquote container depth (0 = normal, 1..4 = inside > .. > > > >)
	quote_cont:       u8,   // Bitmask: bit d set if quote bar at depth d+1 continues from previous block
	list_indent:      u8,   // Extra list-body indentation (0 = none, 1..5 = child block inside a list item)
	quote_bar_indent: u8,   // list_indent where the outermost blockquote started (for > inside - vs - inside >)
	item_heading:     u8,   // List_Item: 1..6 if the item line itself starts with an ATX heading (`- ### Title`)
	ordered:          bool, // List_Item: numbered list
	order_num:        int,  // List_Item: starting number (1, 2, ...)
	task_state:       i8,   // List_Item: -1 = normal, 0 = [ ], 1 = [x]
	fence_open:       bool, // Code_Fence: still streaming (unclosed)
	lang:             string, // Code_Fence lang, Image alt, or Footnote label
	url:              string, // Image url or raw Math_Block TeX
	span_start:       int,  // Range inside Words_Doc.spans
	span_count:       int,
	line_start:       int,  // Code_Fence: range inside Words_Doc.code_lines
	line_count:       int,
	at:               int,  // Code_Fence, Visual, Table, Details, Image: where it starts in the text
	table_cols:       int,  // Table: column count
	table_rows:       int,  // Table: total rows (row 0 = header)
	cell_start:       int,  // Table: range inside Words_Doc.table_cells
	align_start:      int,  // Table: range inside Words_Doc.table_aligns
}

// ── Frame-Persistent Zero-Heap Interaction & Text Selection Buffers ──────────

WORDS_MAX_LINKS :: 128
g_words_rest: bool // drawing a split's chat without the focus: file names look like links there too, and are not clicked
WORDS_MAX_COPY  :: 32
WORDS_MAX_RUNS  :: 2048
WORDS_MAX_SEGS  :: 256
WORDS_MAX_WHOLE :: 64

Words_Link_Hit :: struct {
	image: Rect, // full thumbnail bounds for zoom. r is clipped to the chat viewport.
	r:   Rect,
	url: string,
}

Words_Copy_Hit :: struct {
	r:     Rect,
	text:  string,
	key:   u64, // the block, for its "Copied" (words_code.odin)
	y_doc: f32,
}

// Bounds of the table cell a text run belongs to (y1 > y0 when inside a table).
Words_Cell_Box :: struct {
	x0, x1: f32, // screen X bounds (-1e9 / +1e9 on the table's outer left/right edges)
	y0, y1: f32, // doc Y bounds (screen y + scroll_off)
}

// How a run stands to the one before it in its block.
Words_Run_Start :: enum u8 {
	Same, // goes on in the line, or starts one after a line break
	Wrap, // starts a row only because the last one was full
	Open, // the first of its paragraph, heading, item or cell line
}

// The block of a reply a run belongs to: what a copy needs to write it as Markdown (words_copy.odin).
Words_Run_Block :: struct {
	kind:             Words_Block_Kind,
	set:              bool,
	ordered:          bool,
	rule:             bool, // a `---` stands before it
	level:            u8,   // of a heading, or of a list item in its list
	item_heading:     u8,
	quote_depth:      u8,
	quote_bar_indent: u8,
	list_indent:      u8,
	task_state:       i8,
	num:              int,
	cols:             int,    // of a table
	lang:             string, // of a code block, or a footnote's label
	y:                f32,    // its top in the chat: which block it is
}

Words_Text_Run :: struct {
	r:         Rect, // Screen rect at render time
	y_doc:     f32,  // Content-space Y (screen y + scroll_offset) so selection survives scrolling!
	size_pt:   f32,
	text:      string,
	image_paths: string, // one per image token, in order, separated by NUL
	style:     Font_Style,
	vis_x0:    f32, // what shows of it: a wide table or code block hides the rest
	vis_x1:    f32,
	code_line: i32,  // a code block's line, from 1 (0: not code), so a copy keeps its blank lines
	rtl:       bool, // true when glyphs inside this run flow right-to-left
	line_rtl:  bool, // true when the containing line's base reading direction is RTL
	cont:      bool, // the line of the run before it carries on here: wrapped, not broken
	cell_rtl:  bool, // true when columns in the containing table read right-to-left
	hidden:    bool, // scrolled out of a wide table: only a copy takes it
	start:     Words_Run_Start,
	flags:     Words_Inline_Flags,
	align:     Words_Align, // of its table column
	col:       int,         // of a table
	url:       string,      // of a link
	block:     Words_Run_Block,
	cell:      Words_Cell_Box,
}

Words_Selection :: struct {
	active:   bool,
	dragging: bool,
	ax, ay:   f32, // Anchor in (screen_x, content_y)
	fx, fy:   f32, // Focus in (screen_x, content_y)
	px, py:   f32, // where the pointer went down, in the same space
}

// A press on the text at (x, y), in a chat scrolled by `scroll_off`.
words_sel_begin :: proc(s: ^Words_Selection, x, y, scroll_off: f32) {
	s^ = Words_Selection{active = true, dragging = true, ax = x, ay = y + scroll_off, fx = x, fy = y + scroll_off, px = x, py = y + scroll_off}
}

// ⇧ press at (x, y): what is selected, or the last click, now reaches to there. Past either end the
// other end stays, so a word picked by double-click is kept whole; inside, the anchor stays. False when
// there is nothing to extend.
words_sel_extend :: proc(s: ^Words_Selection, wi: ^Words_Interact, x, y, scroll_off: f32) -> bool {
	if !s.active do return false
	before :: proc(wi: ^Words_Interact, ax, ay, bx, by: f32) -> bool {
		return words_same_row(wi, ay, by) ? ax < bx : ay < by
	}
	py := y + scroll_off
	if x0, y0, x1, y1, ok := words_selection_bounds(s); ok {
		if before(wi, x, py, x0, y0) do s.ax, s.ay = x1, y1
		else if before(wi, x1, y1, x, py) do s.ax, s.ay = x0, y0
	}
	s.dragging = true
	s.px, s.py = x, py
	words_sel_drag(s, wi, x, py)
	return true
}

// The pointer holds the far end at (x, y_doc). On the anchor's own line only x counts: a hand a few
// points higher or lower is still on that line.
words_sel_drag :: proc(s: ^Words_Selection, wi: ^Words_Interact, x, y_doc: f32) {
	s.fx, s.fy = x, words_same_row(wi, s.ay, y_doc) ? s.ay : y_doc
}

// Both heights are within one line of the text drawn last.
@(private = "file")
words_same_row :: proc(wi: ^Words_Interact, a, b: f32) -> bool {
	if wi == nil do return false
	lo, hi := min(a, b), max(a, b)
	for &r in wi.runs[:wi.run_count] do if r.y_doc <= lo && hi <= r.y_doc + r.r.h do return true
	return false
}

// Text was added above the selection.
words_sel_shift :: proc(s: ^Words_Selection, dy: f32) {
	if !s.active && !s.dragging do return
	s.ay += dy
	s.fy += dy
	s.py += dy
}

// True once the pointer has left the press point, so holding a click still near the edge of the
// chat selects nothing and scrolls nothing.
words_sel_pulled :: proc(s: ^Words_Selection) -> bool {
	return s.dragging && (abs(s.fx - s.px) > 4.0 || abs(s.fy - s.py) > 4.0)
}

// Where a drawn piece of a long text starts (words_segments.odin): the first run it recorded and
// its byte offset in the text, so find in chat (chat_find.odin) can number what is on screen.
Words_Seg_Mark :: struct {
	run: int,
	pos: int,
}

Words_Wrap_Hit :: struct {
	r:   Rect,
	key: u64, // code_wrap_key (words_code.odin)
}

// A card in a reply (code, a table, a visual) that is answered as one thing (composer_go.odin).
Words_Whole :: struct {
	r:          Rect, // all of it, also what is out of view
	run0, run1: int,
	at:         int, // where it starts in the message's text, from 1
	code:       bool,
	src:        string, // how it begins, on one line
}

Words_Interact :: struct {
	wholes:      [WORDS_MAX_WHOLE]Words_Whole,
	whole_count: int,
	links:      [WORDS_MAX_LINKS]Words_Link_Hit,
	link_count: int,
	copies:     [WORDS_MAX_COPY]Words_Copy_Hit,
	copy_count: int,
	wraps:      [WORDS_MAX_COPY]Words_Wrap_Hit,
	wrap_count: int,
	runs:       [WORDS_MAX_RUNS]Words_Text_Run,
	run_count:  int,
	segs:       [WORDS_MAX_SEGS]Words_Seg_Mark,
	seg_count:  int,
	arena:      [65536]u8,
	arena_len:  int,
	over:       runtime.Arena, // text past `arena`, until the next frame
	scroll_off: f32,
	clip_vp:    Rect,
	cur_cell:     Words_Cell_Box, // active table cell while recording runs
	cur_cell_rtl: bool,
	cur_col:      int,
	cur_align:    Words_Align,
	cur_start:    Words_Run_Start, // of the next run
	cur_flags:    Words_Inline_Flags,
	cur_url:      string,
	cur_block:    Words_Run_Block,
	keep_hidden:  bool, // text scrolled out of a table is recorded too: something is selected
}

words_interact_reset :: proc(wi: ^Words_Interact, scroll_off: f32, clip_vp: Rect) {
	wi.link_count = 0
	wi.whole_count = 0
	wi.copy_count = 0
	wi.wrap_count = 0
	wi.run_count = 0
	wi.seg_count = 0
	wi.arena_len = 0
	if wi.over.total_used > 0 do runtime.arena_free_all(&wi.over)
	wi.scroll_off = scroll_off
	wi.clip_vp = clip_vp
	wi.cur_cell = {}
	wi.cur_cell_rtl = false
	wi.cur_col = 0
	wi.cur_align = .Left
	wi.cur_start = .Same
	wi.cur_flags = {}
	wi.cur_url = ""
	wi.cur_block = {}
	wi.keep_hidden = false
}

words_arena_intern :: proc(wi: ^Words_Interact, s: string) -> string {
	if len(s) == 0 do return ""
	n := len(s)
	if n > len(wi.arena) - wi.arena_len {
		if wi.over.backing_allocator.procedure == nil do wi.over.backing_allocator = runtime.heap_allocator()
		return strings.clone(s, runtime.arena_allocator(&wi.over))
	}
	copy(wi.arena[wi.arena_len:wi.arena_len + n], s[:n])
	out := string(wi.arena[wi.arena_len:wi.arena_len + n])
	wi.arena_len += n
	return out
}

words_record_link :: proc(wi: ^Words_Interact, r: Rect, url: string, image := false) {
	if wi == nil || len(url) == 0 || wi.link_count >= WORDS_MAX_LINKS do return
	vis := rect_intersect(r, wi.clip_vp)
	if vis.w <= 0 || vis.h <= 0 do return
	if image && len(url) > len(wi.arena) do return
	wi.links[wi.link_count] = Words_Link_Hit{r = vis, url = words_arena_intern(wi, url), image = image ? r : Rect{}}
	wi.link_count += 1
}

words_record_copy :: proc(wi: ^Words_Interact, r: Rect, txt: string, key: u64) {
	if wi == nil || len(txt) == 0 || wi.copy_count >= WORDS_MAX_COPY do return
	vis := rect_intersect(r, wi.clip_vp)
	if vis.w <= 0 || vis.h <= 0 do return
	wi.copies[wi.copy_count] = Words_Copy_Hit{r = vis, text = words_arena_intern(wi, txt), key = key, y_doc = r.y + wi.scroll_off}
	wi.copy_count += 1
}

// Everything recorded since run `run0` belongs to the card at `r`. Drawn only: a card out of view has none.
words_record_whole :: proc(wi: ^Words_Interact, r: Rect, run0, at: int, code: bool, src: string) {
	if wi == nil || wi.whole_count >= WORDS_MAX_WHOLE do return
	wi.wholes[wi.whole_count] = {r, run0, wi.run_count, at + 1, code, words_arena_intern(wi, src)}
	wi.whole_count += 1
}

words_record_wrap :: proc(wi: ^Words_Interact, r: Rect, key: u64) {
	if wi == nil || key == 0 || wi.wrap_count >= WORDS_MAX_COPY do return
	vis := rect_intersect(r, wi.clip_vp)
	if vis.w <= 0 || vis.h <= 0 do return
	wi.wraps[wi.wrap_count] = {vis, key}
	wi.wrap_count += 1
}

// The block being laid out at `y`. `rule`: a `---` stands before it.
words_run_block :: proc(wi: ^Words_Interact, b: ^Words_Block, y: f32, rule: bool) {
	if wi == nil do return
	wi.cur_block = {
		kind = b.kind, set = true, ordered = b.ordered, rule = rule, level = b.level, item_heading = b.item_heading,
		quote_depth = b.quote_depth, quote_bar_indent = b.quote_bar_indent, list_indent = b.list_indent,
		task_state = b.kind == .List_Item ? b.task_state : -1, num = b.order_num, cols = b.table_cols, y = y + wi.scroll_off,
	}
	if b.kind == .Code_Fence || b.kind == .Visual || b.kind == .Footnote_Def do wi.cur_block.lang = words_arena_intern(wi, b.lang)
}

// Text laid out on its own (a sent message without Markdown) is a paragraph. True: it was opened here.
words_block_open :: proc(wi: ^Words_Interact, y: f32) -> bool {
	if wi == nil || wi.cur_block.set do return false
	wi.cur_block = {kind = .Paragraph, set = true, task_state = -1, y = y + wi.scroll_off}
	return true
}

words_spans_done :: proc(wi: ^Words_Interact, own_block: bool) {
	if wi == nil do return
	wi.cur_start, wi.cur_flags, wi.cur_url = .Same, {}, ""
	if own_block do wi.cur_block = {}
}

// What the next runs are written with.
words_run_marks :: proc(wi: ^Words_Interact, sp: Words_Span) {
	if wi == nil do return
	wi.cur_flags = sp.flags
	wi.cur_url = .Link in sp.flags ? words_arena_intern(wi, sp.url) : ""
}

words_record_run :: proc(wi: ^Words_Interact, r: Rect, txt: string, size_pt: f32, style: Font_Style, rtl := false, line_rtl := false, code_line: i32 = 0, cont := false) {
	if wi == nil || len(txt) == 0 || wi.run_count >= WORDS_MAX_RUNS do return
	vp := wi.clip_vp
	hidden := vp.w > 0 && (r.x >= vp.x + vp.w || r.x + r.w <= vp.x) // scrolled out of a wide table
	if hidden && !wi.keep_hidden do return
	wi.runs[wi.run_count] = Words_Text_Run{
		r        = r,
		y_doc    = r.y + wi.scroll_off,
		text     = words_arena_intern(wi, txt),
		size_pt  = size_pt,
		style    = style,
		rtl      = rtl,
		line_rtl = line_rtl,
		vis_x0   = hidden ? 0 : vp.w > 0 ? vp.x : -1e9,
		vis_x1   = hidden ? 0 : vp.w > 0 ? vp.x + vp.w : 1e9,
		hidden   = hidden,
		start    = wi.cur_start,
		flags    = wi.cur_flags,
		url      = wi.cur_url,
		col      = wi.cur_col,
		align    = wi.cur_align,
		block    = wi.cur_block,
		code_line = code_line,
		cont     = cont,
		cell_rtl = wi.cur_cell_rtl,
		cell     = wi.cur_cell,
	}
	// The message's attachment numbers are meaningful only in its drawing context.
	if inline_has_tok(txt) {
		paths := strings.builder_make(context.temp_allocator)
		for _, at in txt {
			if key, ok := inline_tok_at(txt, at); ok && key > 0 && key < INLINE_TOK_COMPOSER {
				path := inline_tok_path(key)
				if att_is_image_path(path) do strings.write_string(&paths, path)
				strings.write_byte(&paths, 0)
			}
		}
		wi.runs[wi.run_count].image_paths = words_arena_intern(wi, strings.to_string(paths))
	}
	wi.run_count += 1
}

// Position of (screen_x, doc_y) relative to a table cell in row-major reading order:
// -1 before the cell, 0 inside it, +1 after it.
words_cell_point_order :: proc(cell: Words_Cell_Box, rtl: bool, px, py: f32) -> int {
	if py < cell.y0 do return -1
	if py >= cell.y1 do return 1
	if rtl {
		if px >= cell.x1 do return -1
		if px < cell.x0 do return 1
		return 0
	}
	if px < cell.x0 do return -1
	if px >= cell.x1 do return 1
	return 0
}

// Projects a document selection onto one table cell in row-major reading order, so
// multi-line selection inside a cell stays in that cell instead of bleeding across the row.
words_cell_selection :: proc(cell: Words_Cell_Box, rtl: bool, sel: ^Words_Selection) -> (out: Words_Selection, ok: bool) {
	if sel == nil || !sel.active do return {}, false
	dx := abs(sel.fx - sel.ax)
	dy := abs(sel.fy - sel.ay)
	if dx < 3.0 && dy < 4.0 do return {}, false
	if cell.y1 <= cell.y0 do return sel^, true

	ca := words_cell_point_order(cell, rtl, sel.ax, sel.ay)
	cf := words_cell_point_order(cell, rtl, sel.fx, sel.fy)
	if ca == cf {
		if ca != 0 do return {}, false
		return sel^, true
	}
	if ca != 0 && cf != 0 {
		return Words_Selection{
			active = true,
			ax     = -1e6,
			ay     = cell.y0 - 100.0,
			fx     = 1e6,
			fy     = cell.y1 + 100.0,
		}, true
	}
	px, py, other := sel.ax, sel.ay, cf
	if cf == 0 {
		px, py, other = sel.fx, sel.fy, ca
	}
	if other > 0 {
		return Words_Selection{
			active = true,
			ax     = px,
			ay     = py,
			fx     = 1e6,
			fy     = cell.y1 + 100.0,
		}, true
	}
	return Words_Selection{
		active = true,
		ax     = -1e6,
		ay     = cell.y0 - 100.0,
		fx     = px,
		fy     = py,
	}, true
}

// Table-cell-aware wrapper around words_run_selection_slice for recorded runs.
words_run_sel_slice :: proc(run: ^Words_Text_Run, sel: ^Words_Selection) -> (b0, b1: int, hx0, hx1: f32, hit: bool) {
	use_sel := sel
	cell_sel: Words_Selection
	if run.cell.y1 > run.cell.y0 {
		cs, ok := words_cell_selection(run.cell, run.cell_rtl, sel)
		if !ok do return 0, 0, 0, 0, false
		cell_sel = cs
		use_sel = &cell_sel
	}
	return words_run_selection_slice(run.r, run.y_doc, run.text, run.size_pt, run.style, use_sel, run.rtl, run.line_rtl)
}

// Normalizes selection endpoints into top-to-bottom reading order (x0, y0) -> (x1, y1)
words_selection_bounds :: proc(sel: ^Words_Selection) -> (x0, y0, x1, y1: f32, ok: bool) {
	if sel == nil || !sel.active do return 0, 0, 0, 0, false
	dx := abs(sel.fx - sel.ax)
	dy := abs(sel.fy - sel.ay)
	if dx < 3.0 && dy < 4.0 do return 0, 0, 0, 0, false
	if sel.ay < sel.fy - 6.0 || (abs(sel.ay - sel.fy) <= 6.0 && sel.ax <= sel.fx) {
		return sel.ax, sel.ay, sel.fx, sel.fy, true
	}
	return sel.fx, sel.fy, sel.ax, sel.ay, true
}

// Finds byte index in `s` closest to horizontal offset `target_x`
words_byte_for_x :: proc(s: string, target_x, size_pt: f32, style: Font_Style) -> int {
	if target_x <= 0 || len(s) == 0 do return 0
	best := 0
	prev_w: f32 = 0
	i := 0
	for i < len(s) {
		_, sz := utf8.decode_rune_in_string(s[i:])
		if sz <= 0 do sz = 1
		nxt := i + sz
		w := measure_text(s[:nxt], size_pt, style)
		mid := (prev_w + w) * 0.5
		if target_x < mid do return best
		best = nxt
		prev_w = w
		i = nxt
	}
	return len(s)
}

// Computes selected byte range [b0, b1) and highlight X range [hx0, hx1] for one rendered run
words_run_selection_slice :: proc(
	r: Rect,
	y_doc: f32,
	txt: string,
	size_pt: f32,
	style: Font_Style,
	sel: ^Words_Selection,
	run_rtl := false,
	line_rtl := false,
) -> (b0, b1: int, hx0, hx1: f32, hit: bool) {
	sx0, sy0, sx1, sy1, ok := words_selection_bounds(sel)
	if !ok || len(txt) == 0 do return 0, 0, 0, 0, false

	run_top := y_doc
	run_bot := y_doc + r.h
	if run_bot < sy0 + 2.0 || run_top > sy1 - 2.0 do return 0, 0, 0, 0, false

	first_line := (sy0 >= run_top - 4.0 && sy0 <= run_bot + 4.0)
	last_line := (sy1 >= run_top - 4.0 && sy1 <= run_bot + 4.0)

	if first_line && last_line {
		if r.x + r.w < sx0 || r.x > sx1 do return 0, 0, 0, 0, false
		if run_rtl {
			b0 = (sx1 >= r.x + r.w) ? 0 : words_byte_for_x(txt, (r.x + r.w) - sx1, size_pt, style)
			b1 = (sx0 <= r.x) ? len(txt) : words_byte_for_x(txt, (r.x + r.w) - sx0, size_pt, style)
		} else {
			b0 = (sx0 <= r.x) ? 0 : words_byte_for_x(txt, sx0 - r.x, size_pt, style)
			b1 = (sx1 >= r.x + r.w) ? len(txt) : words_byte_for_x(txt, sx1 - r.x, size_pt, style)
		}
	} else if first_line {
		if line_rtl {
			if r.x > sx0 do return 0, 0, 0, 0, false
			if run_rtl {
				b0 = (sx0 >= r.x + r.w) ? 0 : words_byte_for_x(txt, (r.x + r.w) - sx0, size_pt, style)
				b1 = len(txt)
			} else {
				b0 = 0
				b1 = (sx0 >= r.x + r.w) ? len(txt) : words_byte_for_x(txt, sx0 - r.x, size_pt, style)
			}
		} else {
			if r.x + r.w < sx0 do return 0, 0, 0, 0, false
			if run_rtl {
				b0 = 0
				b1 = (sx0 <= r.x) ? len(txt) : words_byte_for_x(txt, (r.x + r.w) - sx0, size_pt, style)
			} else {
				b0 = (sx0 <= r.x) ? 0 : words_byte_for_x(txt, sx0 - r.x, size_pt, style)
				b1 = len(txt)
			}
		}
	} else if last_line {
		if line_rtl {
			if r.x + r.w < sx1 do return 0, 0, 0, 0, false
			if run_rtl {
				b0 = 0
				b1 = (sx1 <= r.x) ? len(txt) : words_byte_for_x(txt, (r.x + r.w) - sx1, size_pt, style)
			} else {
				b0 = (sx1 <= r.x) ? 0 : words_byte_for_x(txt, sx1 - r.x, size_pt, style)
				b1 = len(txt)
			}
		} else {
			if r.x > sx1 do return 0, 0, 0, 0, false
			if run_rtl {
				b0 = (sx1 >= r.x + r.w) ? 0 : words_byte_for_x(txt, (r.x + r.w) - sx1, size_pt, style)
				b1 = len(txt)
			} else {
				b0 = 0
				b1 = (sx1 >= r.x + r.w) ? len(txt) : words_byte_for_x(txt, sx1 - r.x, size_pt, style)
			}
		}
	} else {
		b0 = 0
		b1 = len(txt)
	}

	if b1 <= b0 do return 0, 0, 0, 0, false
	if run_rtl {
		hx1 = r.x + r.w - (b0 > 0 ? measure_text(txt[:b0], size_pt, style) : 0)
		hx0 = max(r.x, r.x + r.w - measure_text(txt[:b1], size_pt, style))
	} else {
		hx0 = r.x + (b0 > 0 ? measure_text(txt[:b0], size_pt, style) : 0)
		hx1 = r.x + measure_text(txt[:b1], size_pt, style)
	}
	return b0, b1, hx0, hx1, true
}

// Double-click: selects the exact word under (mx, my)!
words_select_word_at :: proc(wi: ^Words_Interact, sel: ^Words_Selection, mx, my: f32) -> bool {
	if wi == nil || sel == nil do return false
	for i in 0 ..< wi.run_count {
		run := wi.runs[i]
		if run.hidden do continue
		if !rect_contains(Rect{run.r.x - 2.0, run.r.y - 2.0, run.r.w + 4.0, run.r.h + 4.0}, mx, my) do continue
		s := run.text
		if len(s) == 0 do continue
		idx := run.rtl ? words_byte_for_x(s, (run.r.x + run.r.w) - mx, run.size_pt, run.style) : words_byte_for_x(s, mx - run.r.x, run.size_pt, run.style)
		if idx >= len(s) do idx = len(s) - 1
		is_word_byte :: proc(b: u8) -> bool {
			return is_ascii_alnum(b) || b == '_' || b == '-' || b >= 0x80
		}
		b0 := idx
		b1 := idx
		if is_word_byte(s[idx]) {
			for b0 > 0 && is_word_byte(s[b0 - 1]) do b0 -= 1
			for b1 < len(s) && is_word_byte(s[b1]) do b1 += 1
		} else {
			b1 = min(len(s), b0 + 1)
		}
		x0, x1: f32
		if run.rtl {
			x1 = run.r.x + run.r.w - (b0 > 0 ? measure_text(s[:b0], run.size_pt, run.style) : 0)
			x0 = max(run.r.x, run.r.x + run.r.w - measure_text(s[:b1], run.size_pt, run.style))
		} else {
			x0 = run.r.x + (b0 > 0 ? measure_text(s[:b0], run.size_pt, run.style) : 0)
			x1 = run.r.x + measure_text(s[:b1], run.size_pt, run.style)
		}
		// A word too long for its row of a wrapped code block carries on in the rows around it.
		ay, fy := run.y_doc, run.y_doc
		if is_word_byte(s[idx]) {
			for k := i; b0 == 0 && k > 0 && wi.runs[k].cont; k -= 1 {
				p := wi.runs[k - 1]
				n := 0
				for n < len(p.text) && is_word_byte(p.text[len(p.text) - 1 - n]) do n += 1
				if n == 0 do break
				x0, ay = p.r.x + measure_text(p.text[:len(p.text) - n], p.size_pt, p.style), p.y_doc
				if n < len(p.text) do break
			}
			for k := i; b1 == len(s) && k + 1 < wi.run_count && wi.runs[k + 1].cont; k += 1 {
				nx := wi.runs[k + 1]
				n := 0
				for n < len(nx.text) && is_word_byte(nx.text[n]) do n += 1
				if n == 0 do break
				x1, fy = nx.r.x + measure_text(nx.text[:n], nx.size_pt, nx.style), nx.y_doc
				if n < len(nx.text) do break
			}
		}
		sel^ = Words_Selection{
			active   = true,
			dragging = false,
			ax       = x0,
			ay       = ay + 2.0,
			fx       = x1,
			fy       = fy + run.r.h - 2.0,
		}
		return true
	}
	return false
}

// Triple-click: selects the entire line containing (mx, my), or the clicked cell inside a table!
words_select_line_at :: proc(wi: ^Words_Interact, sel: ^Words_Selection, mx, my: f32) -> bool {
	if wi == nil || sel == nil do return false
	my_doc := my + wi.scroll_off
	for i in 0 ..< wi.run_count {
		cell := wi.runs[i].cell
		if cell.y1 <= cell.y0 do continue
		if words_cell_point_order(cell, wi.runs[i].cell_rtl, mx, my_doc) != 0 do continue
		first_y: f32 = 1e9
		last_y: f32 = -1e9
		last_h: f32 = 20.0
		first_rtl := false
		for j in 0 ..< wi.run_count {
			r := wi.runs[j]
			if r.cell != cell || r.hidden do continue
			if r.y_doc < first_y {
				first_y = r.y_doc
				first_rtl = r.line_rtl
			}
			if r.y_doc > last_y {
				last_y = r.y_doc
				last_h = r.r.h
			}
		}
		if last_y < first_y do return false
		first_min_x, first_max_x: f32 = 1e9, -1e9
		last_min_x, last_max_x: f32 = 1e9, -1e9
		for j in 0 ..< wi.run_count {
			r := wi.runs[j]
			if r.cell != cell || r.hidden do continue
			if abs(r.y_doc - first_y) <= 8.0 {
				first_min_x = min(first_min_x, r.r.x)
				first_max_x = max(first_max_x, r.r.x + r.r.w)
			}
			if abs(r.y_doc - last_y) <= 8.0 {
				last_min_x = min(last_min_x, r.r.x)
				last_max_x = max(last_max_x, r.r.x + r.r.w)
			}
		}
		if first_max_x <= first_min_x || last_max_x <= last_min_x do return false
		single_line := abs(last_y - first_y) <= 8.0
		ax := (!single_line && first_rtl) ? first_max_x : first_min_x
		fx := (!single_line && first_rtl) ? last_min_x : last_max_x
		if cell.x0 > -1e8 {
			ax = max(ax, cell.x0 + 0.01)
			fx = max(fx, cell.x0 + 0.01)
		}
		if cell.x1 < 1e8 {
			ax = min(ax, cell.x1 - 0.01)
			fx = min(fx, cell.x1 - 0.01)
		}
		sel^ = Words_Selection{
			active   = true,
			dragging = false,
			ax       = ax,
			ay       = first_y + 2.0,
			fx       = fx,
			fy       = last_y + last_h - 2.0,
		}
		return true
	}

	hit_y_doc: f32 = 0
	hit_h: f32 = 20.0
	hit := -1
	for i in 0 ..< wi.run_count {
		run := wi.runs[i]
		if run.cell.y1 > run.cell.y0 do continue
		if my >= run.r.y - 2.0 && my <= run.r.y + run.r.h + 2.0 {
			hit_y_doc = run.y_doc
			hit_h = run.r.h
			hit = i
			if mx >= run.r.x - 4.0 && mx <= run.r.x + run.r.w + 4.0 do break
		}
	}
	if hit < 0 do return false
	// A wrapped line of a code block: all of its rows.
	lo, hi := hit, hit
	for lo > 0 && wi.runs[lo].cont do lo -= 1
	for hi + 1 < wi.run_count && wi.runs[hi + 1].cont do hi += 1
	if hi > lo {
		a, b := wi.runs[lo], wi.runs[hi]
		sel^ = Words_Selection{active = true, ax = a.r.x, ay = a.y_doc + 2.0, fx = b.r.x + b.r.w, fy = b.y_doc + b.r.h - 2.0}
		return true
	}
	min_x: f32 = 1e9
	max_x: f32 = -1e9
	for i in 0 ..< wi.run_count {
		run := wi.runs[i]
		if run.cell.y1 > run.cell.y0 do continue
		if abs(run.y_doc - hit_y_doc) <= 8.0 {
			min_x = min(min_x, run.r.x)
			max_x = max(max_x, run.r.x + run.r.w)
		}
	}
	if max_x <= min_x do return false
	sel^ = Words_Selection{
		active   = true,
		dragging = false,
		ax       = min_x,
		ay       = hit_y_doc + 2.0,
		fx       = max_x,
		fy       = hit_y_doc + hit_h - 2.0,
	}
	return true
}

// The selected text of the runs drawn last. The chat copies with chat_selected_text (words_keep.odin).
words_extract_selected_text :: proc(wi: ^Words_Interact, sel: ^Words_Selection, allocator := context.temp_allocator) -> string {
	if wi == nil do return ""
	return words_extract_runs(wi.runs[:wi.run_count], sel, allocator)
}

words_extract_runs :: proc(runs: []Words_Text_Run, sel: ^Words_Selection, allocator := context.temp_allocator) -> string {
	if sel == nil || !sel.active do return ""
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	last_y: f32 = -1e9
	last_line: i32
	last_cell: Words_Cell_Box
	has_any := false
	for &run in runs {
		b0, b1, _, _, hit := words_run_sel_slice(&run, sel)
		if !hit do continue
		in_cell := run.cell.y1 > run.cell.y0
		last_in_cell := last_cell.y1 > last_cell.y0
		if has_any {
			if in_cell != last_in_cell {
				strings.write_byte(&sb, '\n')
			} else if in_cell && run.cell != last_cell {
				if abs(run.cell.y0 - last_cell.y0) < 1.0 && abs(run.cell.y1 - last_cell.y1) < 1.0 {
					strings.write_byte(&sb, '\t')
				} else {
					strings.write_byte(&sb, '\n')
				}
			} else if abs(run.y_doc - last_y) > 8.0 && !run.cont && run.start != .Wrap {
				// A code block's blank lines record no run: the line numbers bring them back.
				n := 1
				if d := run.code_line - last_line; last_line > 0 && d > 1 && abs(run.y_doc - last_y - f32(d) * run.r.h) < 1.0 do n = int(d)
				for _ in 0 ..< n do strings.write_byte(&sb, '\n')
			}
		}
		strings.write_string(&sb, run.text[b0:b1])
		last_y = run.y_doc
		last_line = run.code_line
		last_cell = run.cell
		has_any = true
	}
	return strings.to_string(sb)
}

Words_Span_Range :: struct {
	start: int,
	count: int,
}

Words_Doc :: struct {
	blocks:           [dynamic]Words_Block,
	spans:            [dynamic]Words_Span,
	code_lines:       [dynamic]string,
	table_cells:      [dynamic]string,
	table_cell_spans: [dynamic]Words_Span_Range,
	table_aligns:     [dynamic]Words_Align,
}

// ── Pass 0: Streaming Incomplete-Markdown Repair (port of complete.wat) ──────

// Returns a repaired display string (allocated in `allocator` ONLY if repair is needed;
// otherwise returns `src` directly with zero copy!).
words_repair_streaming :: proc(src: string, streaming: bool, allocator := context.temp_allocator) -> string {
	if !streaming || len(src) == 0 do return src

	// Check whether we are currently inside an unclosed fenced code block
	in_fence := false
	fence_ch: u8 = 0
	fence_len := 0
	last_block_start := 0

	i := 0
	for i < len(src) {
		ls := i
		for i < len(src) && src[i] != '\n' do i += 1
		le := i
		if i < len(src) && src[i] == '\n' do i += 1

		line := src[ls:le]
		trimmed := strings.trim_left_space(line)
		// Strip leading blockquote markers so fenced code blocks and blank lines inside `>` are recognized.
		for len(trimmed) > 0 && trimmed[0] == '>' {
			trimmed = strings.trim_left_space(trimmed[1:])
		}
		if !in_fence {
			if len(trimmed) == 0 {
				last_block_start = i
			} else if (trimmed[0] == '`' || trimmed[0] == '~') {
				ch := trimmed[0]
				cnt := 0
				for cnt < len(trimmed) && trimmed[cnt] == ch do cnt += 1
				if cnt >= 3 && (ch == '~' || strings.index_byte(trimmed[cnt:], '`') < 0) {
					in_fence = true
					fence_ch = ch
					fence_len = cnt
				}
			}
		} else {
			if len(trimmed) >= fence_len && trimmed[0] == fence_ch {
				cnt := 0
				for cnt < len(trimmed) && trimmed[cnt] == fence_ch do cnt += 1
				rest := strings.trim_space(trimmed[cnt:])
				if cnt >= fence_len && len(rest) == 0 {
					in_fence = false
					last_block_start = i
				}
			}
		}
	}

	// Inside an open code fence: pass 1 handles open fences directly without raw backticks!
	if in_fence do return src
	if last_block_start >= len(src) do return src

	// Inspect ONLY the last active block for unclosed inline spans (`code`, **, *, ~~, [text](url)
	tail := src[last_block_start:]

	// Track open inline code backtick run or delimiter stack (bounded 64, matching complete.wat)
	in_code_ticks := 0
	code_has_body := false
	Delim :: struct {
		ch:       u8,
		count:    int,
		has_body: bool,
	}
	stack: [64]Delim
	sp := 0

	// Check for unclosed link `[label](partial_url` at the very end
	trim_end := len(src)
	in_link_url := false
	link_url_open_idx := -1

	p := 0
	for p < len(tail) {
		b := tail[p]
		if b == '\\' && p + 1 < len(tail) {
			if in_code_ticks > 0 do code_has_body = true
			if sp > 0 do stack[sp - 1].has_body = true
			p += 2
			continue
		}
		if b == '`' {
			cnt := 0
			for p + cnt < len(tail) && tail[p + cnt] == '`' do cnt += 1
			if in_code_ticks == 0 {
				in_code_ticks = cnt
				code_has_body = false
			} else if cnt == in_code_ticks {
				in_code_ticks = 0
				code_has_body = false
			} else {
				code_has_body = true
			}
			p += cnt
			continue
		}
		if in_code_ticks > 0 {
			if b != ' ' && b != '\t' do code_has_body = true
			p += 1
			continue
		}
		if b == ']' && p + 1 < len(tail) && tail[p + 1] == '(' {
			in_link_url = true
			link_url_open_idx = last_block_start + p + 1
			p += 2
			continue
		}
		if in_link_url {
			if b == ')' || b == '\n' {
				in_link_url = false
				link_url_open_idx = -1
			}
			p += 1
			continue
		}
		if b == '*' || b == '~' {
			cnt := 0
			for p + cnt < len(tail) && tail[p + cnt] == b do cnt += 1
			if b == '~' && cnt != 2 {
				if sp > 0 do stack[sp - 1].has_body = true
				p += cnt
				continue
			}
			if cnt > 3 do cnt = 3
			// Try to match top of stack
			closes := p > 0 && !is_ascii_space(tail[p - 1])
			if sp > 0 && stack[sp - 1].ch == b && stack[sp - 1].count == cnt {
				sp -= 1
			} else if closes && cnt == 3 && sp > 1 && stack[sp - 1].ch == b && stack[sp - 2].ch == b && stack[sp - 1].count + stack[sp - 2].count == 3 {
				sp -= 2 // `**a *b***` closes both
			} else if closes && cnt < 3 && sp > 0 && stack[sp - 1].ch == b && stack[sp - 1].count == 3 {
				stack[sp - 1].count -= cnt // `***a* b**` closes one, the other stays open
			} else if sp < len(stack) {
				// A mark before a space opens nothing: a list bullet `* `, or `2 * 3`.
				if p + cnt >= len(tail) || !is_ascii_space(tail[p + cnt]) {
					stack[sp] = Delim{ch = b, count = cnt, has_body = false}
					sp += 1
				}
			}
			p += cnt
			continue
		}
		if b != ' ' && b != '\t' && b != '\r' && b != '\n' {
			if sp > 0 do stack[sp - 1].has_body = true
		}
		p += 1
	}

	need_close_code := in_code_ticks > 0 && code_has_body
	need_close_delims := false
	for k in 0 ..< sp {
		if stack[k].has_body {
			need_close_delims = true
			break
		}
	}
	if in_link_url && link_url_open_idx > 0 {
		trim_end = link_url_open_idx // Hide half-streamed `(https://...` until `)` arrives
	}
	if !need_close_code && !need_close_delims && trim_end == len(src) {
		return src
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, src[:trim_end])
	if in_link_url && link_url_open_idx > 0 {
		strings.write_string(&sb, "(#)")
	}
	if need_close_code {
		for _ in 0 ..< in_code_ticks do strings.write_byte(&sb, '`')
	}
	for k := sp - 1; k >= 0; k -= 1 {
		if stack[k].has_body {
			for _ in 0 ..< stack[k].count do strings.write_byte(&sb, stack[k].ch)
		}
	}
	return strings.to_string(sb)
}

// ── Pass 2: Fast Inline Scanner + Delimiter Resolution (port of inline.wat) ──

is_ascii_alnum :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
}

is_ascii_space :: proc(b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r'
}

is_ascii_punct :: proc(b: u8) -> bool {
	return (b >= '!' && b <= '/') || (b >= ':' && b <= '@') || (b >= '[' && b <= '`') || (b >= '{' && b <= '~')
}

// Skips a backtick code span starting at `s[j] == '`'`; returns index right after closing ticks (or after opening run if unclosed).
@(private = "file")
skip_inline_code_span :: proc(s: string, j_in: int) -> int {
	j := j_in
	tc := 0
	for j + tc < len(s) && s[j + tc] == '`' do tc += 1
	k := j + tc
	for k < len(s) {
		if s[k] == '`' {
			tc2 := 0
			for k + tc2 < len(s) && s[k + tc2] == '`' do tc2 += 1
			if tc2 == tc do return k + tc2
			k += tc2
		} else {
			k += 1
		}
	}
	return j + tc
}

CODEX_FILE_CITATION :: ":codex-file-citation{"

// Length of the `:codex-file-citation{...}` directive at the start of `s` and its `path` value.
// Only `key="value"` pairs separated by spaces count; anything else (or no `}`) gives 0.
codex_file_citation :: proc(s: string) -> (end: int, path: string) {
	if !strings.has_prefix(s, CODEX_FILE_CITATION) do return 0, ""
	i := len(CODEX_FILE_CITATION)
	for i < len(s) {
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') do i += 1
		if i < len(s) && s[i] == '}' do return i + 1, path
		k := i
		for i < len(s) && ((s[i] >= 'a' && s[i] <= 'z') || (s[i] >= 'A' && s[i] <= 'Z') || s[i] == '_' || s[i] == '-') do i += 1
		if i == k || i + 1 >= len(s) || s[i] != '=' || s[i + 1] != '"' do return 0, ""
		q := strings.index_byte(s[i + 2:], '"')
		if q < 0 do return 0, ""
		value := s[i + 2:i + 2 + q]
		if strings.index_any(value, "\r\n") >= 0 do return 0, ""
		if s[k:i] == "path" do path = value
		i += 2 + q + 1
		if i < len(s) && s[i] != ' ' && s[i] != '\t' && s[i] != '}' do return 0, ""
	}
	return 0, ""
}

// Tight byte scan: true if slice contains NO Markdown inline trigger bytes
is_plain_inline_fast :: proc(s: string) -> bool {
	n := len(s)
	for i := 0; i < n; i += 1 {
		switch s[i] {
		case '*', '_', '~', '`', '[', '!', '<', '$', '\\':
			return false
		case ':':
			if strings.has_prefix(s[i:], CODEX_FILE_CITATION) do return false
		case 'h':
			if i + 7 < n && s[i + 1] == 't' && s[i + 2] == 't' && s[i + 3] == 'p' &&
			   (s[i + 4] == ':' || (s[i + 4] == 's' && s[i + 5] == ':')) {
				return false
			}
		}
	}
	return true
}

// True when a single-line trimmed slice cannot open any block construct and has no inline syntax.
@(private = "file")
is_plain_single_para :: proc(trimmed: string) -> bool {
	if len(trimmed) == 0 do return false
	switch trimmed[0] {
	case '#', '`', '~', '$', '\\', '<', '!', '[', '-', '*', '_', '>', '+', '0' ..= '9':
		return false
	}
	return is_plain_inline_fast(trimmed)
}

words_push_span :: proc(doc: ^Words_Doc, text: string, flags: Words_Inline_Flags, url: string = "") {
	if len(text) == 0 do return
	// Coalesce adjacent spans with identical flags & url
	if len(doc.spans) > 0 {
		// Note: only coalesce if caller explicitly wants; slices are zero-copy so keep separate cleanly
	}
	append(&doc.spans, Words_Span{text = text, url = url, flags = flags})
}

// Where the `run` marks opening at `open` close, or -1. Spans opened inside close first, so in
// `**a *b***` the first `*` of the last three ends the italic and the other two the bold.
// `loose` also takes the first long enough run when an inner mark never closes (`**all *.odin**`).
words_emphasis_close :: proc(s: string, open, run: int, loose := true) -> int {
	b := s[open]
	inner: [16]int // marks still open inside
	depth := 0
	first := -1
	j := open + run
	for j < len(s) {
		if s[j] == '\\' && j + 1 < len(s) {
			j += 2
			continue
		}
		if s[j] == '`' {
			tc := 0
			for j + tc < len(s) && s[j + tc] == '`' do tc += 1
			j += tc
			for j < len(s) {
				if s[j] == '`' {
					tc2 := 0
					for j + tc2 < len(s) && s[j + tc2] == '`' do tc2 += 1
					j += tc2
					if tc2 == tc do break
				} else {
					j += 1
				}
			}
			continue
		}
		if s[j] != b {
			j += 1
			continue
		}
		crun := 0
		for j + crun < len(s) && s[j + crun] == b do crun += 1
		end := j + crun
		prev_sp := is_ascii_space(s[j - 1])
		next_sp := end >= len(s) || is_ascii_space(s[end])
		closes := !prev_sp && !(b == '_' && !next_sp && is_ascii_alnum(s[end])) && j > open + run
		opens := !next_sp && !(b == '_' && is_ascii_alnum(s[j - 1])) && (is_ascii_alnum(s[end]) || s[end] >= 0x80 || !is_ascii_alnum(s[j - 1]))
		if closes {
			if first < 0 && crun >= run do first = j
			// The outer pair closes over a stray inner mark: `**all *.odin**`.
			if loose && crun == run && depth > 0 && inner[depth - 1] != crun && !opens do return j
			left := crun
			for depth > 0 && left > 0 {
				n := min(left, inner[depth - 1])
				left -= n
				inner[depth - 1] -= n
				if inner[depth - 1] == 0 do depth -= 1
			}
			// CommonMark's rule of three: in `*a**b**c*` the `**` opens a span, it does not close the `*`.
			if depth == 0 && left >= run && !(opens && (run + crun) % 3 == 0) do return end - left
			if left < crun {
				j = end
				continue
			}
		}
		if opens && depth < len(inner) {
			inner[depth] = crun
			depth += 1
		}
		j = end
	}
	return loose ? first : -1
}

// Recursive single-pass inline parser writing flat Words_Span records into `doc.spans`
words_parse_inline_into :: proc(doc: ^Words_Doc, s: string, base_flags: Words_Inline_Flags, link_url: string = "") {
	if len(s) == 0 do return
	if is_plain_inline_fast(s) {
		words_push_span(doc, s, base_flags, link_url)
		return
	}

	i := 0
	lit_start := 0
	flush_lit :: proc(doc: ^Words_Doc, s: string, start, end: int, flags: Words_Inline_Flags, url: string) {
		if end > start {
			words_push_span(doc, s[start:end], flags, url)
		}
	}

	for i < len(s) {
		b := s[i]

		// 1. Backslash escape OR LaTeX inline `\(...\)`
		if b == '\\' && i + 1 < len(s) {
			nxt := s[i + 1]
			if nxt == '(' {
				if close_idx := strings.index(s[i + 2:], "\\)"); close_idx > 0 {
					flush_lit(doc, s, lit_start, i, base_flags, link_url)
					words_push_span(doc, strings.trim_space(s[i + 2:i + 2 + close_idx]), base_flags + {.Math}, link_url)
					i = i + 2 + close_idx + 2
					lit_start = i
					continue
				}
			}
			if is_ascii_punct(nxt) {
				flush_lit(doc, s, lit_start, i, base_flags, link_url)
				words_push_span(doc, s[i + 1:i + 2], base_flags, link_url)
				i += 2
				lit_start = i
				continue
			}
		}

		// 1b. Inline HTML `<kbd>...</kbd>` keycap and `<https://...>` autolinks
		if b == '<' {
			if strings.has_prefix(s[i:], "<kbd>") || strings.has_prefix(s[i:], "<KBD>") {
				rest := s[i + 5:]
				close_idx := strings.index(rest, "</kbd>")
				if close_idx < 0 do close_idx = strings.index(rest, "</KBD>")
				if close_idx > 0 {
					flush_lit(doc, s, lit_start, i, base_flags, link_url)
					words_push_span(doc, rest[:close_idx], base_flags + {.Kbd}, link_url)
					i = i + 5 + close_idx + 6
					lit_start = i
					continue
				}
			}
			// Angle-bracket autolink `<https://...>` or `<http://...>` without showing literal `<` `>`
			if .Link not_in base_flags && (strings.has_prefix(s[i + 1:], "https://") || strings.has_prefix(s[i + 1:], "http://")) {
				k := i + 1
				for k < len(s) && !is_ascii_space(s[k]) && s[k] != '>' && s[k] != '<' do k += 1
				if k > i + 9 && k < len(s) && s[k] == '>' {
					flush_lit(doc, s, lit_start, i, base_flags, link_url)
					url := s[i + 1:k]
					words_push_span(doc, url, base_flags + {.Link}, url)
					i = k + 1
					lit_start = i
					continue
				}
			}
		}

		// 1c. Inline LaTeX math `$E = mc^2$` (not `$$` and not `$100` currency with trailing space).
		// A `$` followed by a digit starts a price, it never closes math: "$790/mo ... saves ~$425".
		if b == '$' && (i + 1 < len(s) && s[i + 1] != '$' && !is_ascii_space(s[i + 1])) {
			j := i + 1
			found := -1
			for j < len(s) {
				if s[j] == '\\' && j + 1 < len(s) {
					j += 2
					continue
				}
				if s[j] == '$' {
					next_is_digit := j + 1 < len(s) && s[j + 1] >= '0' && s[j + 1] <= '9'
					if j > i + 1 && !is_ascii_space(s[j - 1]) && !next_is_digit {
						found = j
					}
					break
				}
				j += 1
			}
			if found > i + 1 {
				flush_lit(doc, s, lit_start, i, base_flags, link_url)
				words_push_span(doc, s[i + 1:found], base_flags + {.Math}, link_url)
				i = found + 1
				lit_start = i
				continue
			}
		}

		// 1d. Inline image `![alt](url)` inside prose -> crisp clickable link without stray `!`
		if b == '!' && i + 1 < len(s) && s[i + 1] == '[' {
			j := i + 2
			depth := 1
			for j < len(s) && depth > 0 {
				if s[j] == '\\' && j + 1 < len(s) {
					j += 2
					continue
				}
				if s[j] == '`' {
					j = skip_inline_code_span(s, j)
					continue
				}
				if s[j] == '[' do depth += 1
				else if s[j] == ']' do depth -= 1
				if depth > 0 do j += 1
			}
			if depth == 0 && j + 1 < len(s) && s[j + 1] == '(' {
				k := j + 2
				pdepth := 1
				for k < len(s) && pdepth > 0 {
					if s[k] == '(' do pdepth += 1
					else if s[k] == ')' do pdepth -= 1
					if pdepth > 0 do k += 1
				}
				if pdepth == 0 {
					flush_lit(doc, s, lit_start, i, base_flags, link_url)
					alt := strings.trim_space(s[i + 2:j])
					url := strings.trim_space(s[j + 2:k])
					words_push_span(doc, len(alt) > 0 ? alt : "Image", base_flags + {.Link}, url)
					i = k + 1
					lit_start = i
					continue
				}
			}
		}

		// 1e. Inline footnote reference `[^1]`
		if b == '[' && i + 2 < len(s) && s[i + 1] == '^' {
			j := i + 2
			for j < len(s) && s[j] != ']' && !is_ascii_space(s[j]) do j += 1
			if j > i + 2 && j < len(s) && s[j] == ']' && (j + 1 >= len(s) || s[j + 1] != ':') {
				flush_lit(doc, s, lit_start, i, base_flags, link_url)
				words_push_span(doc, s[i + 2:j], base_flags + {.Footnote}, link_url)
				i = j + 1
				lit_start = i
				continue
			}
		}

		// 2. Inline code span (`code` or ``code with ` tick``)
		if b == '`' {
			ticks := 0
			for i + ticks < len(s) && s[i + ticks] == '`' do ticks += 1
			// Find exact matching closing run of `ticks` backticks
			j := i + ticks
			found := -1
			for j < len(s) {
				if s[j] == '`' {
					c := 0
					for j + c < len(s) && s[j + c] == '`' do c += 1
					if c == ticks {
						found = j
						break
					}
					j += c
				} else {
					j += 1
				}
			}
			if found >= 0 {
				flush_lit(doc, s, lit_start, i, base_flags, link_url)
				inner := s[i + ticks:found]
				// CommonMark: strip single leading+trailing space if non-empty and not all spaces
				if len(inner) >= 2 && inner[0] == ' ' && inner[len(inner) - 1] == ' ' && len(strings.trim_space(inner)) > 0 {
					inner = inner[1:len(inner) - 1]
				}
				words_push_span(doc, inner, base_flags + {.Code}, link_url)
				i = found + ticks
				lit_start = i
				continue
			}
			i += ticks
			continue
		}

		// 2b. Codex's file citation `:codex-file-citation{path="/a/b.pdf" purpose="output"}` -> a link
		// named after the file. Without a closing `}` it stays text.
		if b == ':' && .Link not_in base_flags && strings.has_prefix(s[i:], CODEX_FILE_CITATION) {
			if end, path := codex_file_citation(s[i:]); end > 0 {
				flush_lit(doc, s, lit_start, i, base_flags, link_url)
				if len(strings.trim_space(path)) > 0 {
					name := path[strings.last_index_any(path, "/\\") + 1:]
					words_push_span(doc, len(name) > 0 ? name : path, base_flags + {.Link}, path)
				}
				i += end
				lit_start = i
				continue
			}
		}

		// 3. Inline link `[label](url)`
		if b == '[' && .Link not_in base_flags {
			// Find matching `]` (skipping escaped chars and inline code spans)
			depth := 1
			j := i + 1
			for j < len(s) && depth > 0 {
				if s[j] == '\\' && j + 1 < len(s) {
					j += 2
					continue
				}
				if s[j] == '`' {
					j = skip_inline_code_span(s, j)
					continue
				}
				if s[j] == '[' do depth += 1
				else if s[j] == ']' do depth -= 1
				if depth > 0 do j += 1
			}
			if depth == 0 && j + 1 < len(s) && s[j + 1] == '(' {
				k := j + 2
				pdepth := 1
				// CommonMark `[a](<path (1).png>)`: parentheses inside `<...>` don't count.
				angle_dest := false
				for k < len(s) && (s[k] == ' ' || s[k] == '\t') do k += 1
				if k < len(s) && s[k] == '<' {
					if gt := strings.index_byte(s[k:], '>'); gt > 0 && strings.index_any(s[k + 1:k + gt], "<\r\n") < 0 {
						e := k + gt + 1
						for e < len(s) && (s[e] == ' ' || s[e] == '\t') do e += 1
						if e < len(s) && s[e] == ')' {
							k = e // the `>` must end the destination
							angle_dest = true
						}
					}
				}
				for k < len(s) && pdepth > 0 {
					if s[k] == '(' do pdepth += 1
					else if s[k] == ')' do pdepth -= 1
					if pdepth > 0 do k += 1
				}
				if pdepth == 0 {
					flush_lit(doc, s, lit_start, i, base_flags, link_url)
					label := s[i + 1:j]
					url := strings.trim_space(s[j + 2:k])
					// CommonMark `[a](<path with spaces.png>)`: the brackets are not part of the target.
					if angle_dest && len(url) >= 2 && url[0] == '<' && url[len(url) - 1] == '>' do url = url[1:len(url) - 1]
					words_parse_inline_into(doc, label, base_flags + {.Link}, url)
					i = k + 1
					lit_start = i
					continue
				}
			}
		}

		// 4. GFM autolink `https://...` or `http://...`
		if b == 'h' && .Link not_in base_flags && (strings.has_prefix(s[i:], "https://") || strings.has_prefix(s[i:], "http://")) {
			prev_ok := (i == 0 || is_ascii_space(s[i - 1]) || s[i - 1] == '(' || s[i - 1] == '<')
			if prev_ok {
				if end := web_link_end(s, i); end > 0 { // web_links.odin
					flush_lit(doc, s, lit_start, i, base_flags, link_url)
					url := s[i:end]
					words_push_span(doc, url, base_flags + {.Link}, url)
					i = end
					lit_start = i
					continue
				}
			}
		}

		// 5. GFM Strikethrough `~~deleted~~` (skipping code spans)
		if b == '~' && i + 1 < len(s) && s[i + 1] == '~' && (i + 2 < len(s) && !is_ascii_space(s[i + 2])) {
			j := i + 2
			found := -1
			for j < len(s) {
				if s[j] == '\\' && j + 1 < len(s) {
					j += 2
					continue
				}
				if s[j] == '`' {
					j = skip_inline_code_span(s, j)
					continue
				}
				if s[j] == '~' && j + 1 < len(s) && s[j + 1] == '~' && j > i + 2 && !is_ascii_space(s[j - 1]) {
					found = j
					break
				}
				j += 1
			}
			if found > i + 2 {
				flush_lit(doc, s, lit_start, i, base_flags, link_url)
				inner := s[i + 2:found]
				words_parse_inline_into(doc, inner, base_flags + {.Strike}, link_url)
				i = found + 2
				lit_start = i
				continue
			}
		}

		// 6. Emphasis & Strong Emphasis (`***`, `**`, `*`, `__`, `_`) with intraword `_` guard!
		if b == '*' || b == '_' {
			run := 0
			for i + run < len(s) && s[i + run] == b do run += 1
			if run > 3 do run = 3

			// CommonMark intraword guard: `claude_haiku_4_5` must NEVER italicize!
			prev_alnum := i > 0 && is_ascii_alnum(s[i - 1])
			next_ok := i + run < len(s) && !is_ascii_space(s[i + run])
			can_open := next_ok && !(b == '_' && prev_alnum)

			if can_open {
				found := words_emphasis_close(s, i, run)
				// `***a* b**`: the three marks open two spans that close apart.
				for n := run - 1; found < 0 && run == 3 && n > 0; n -= 1 {
					if found = words_emphasis_close(s, i, n, false); found > 0 do run = n
				}
				if found > i + run {
					flush_lit(doc, s, lit_start, i, base_flags, link_url)
					add_flags: Words_Inline_Flags
					switch run {
					case 1: add_flags = {.Italic}
					case 2: add_flags = {.Bold}
					case 3: add_flags = {.Bold, .Italic}
					}
					inner := s[i + run:found]
					words_parse_inline_into(doc, inner, base_flags + add_flags, link_url)
					i = found + run
					lit_start = i
					continue
				}
			}
			i += run
			continue
		}

		i += 1
	}

	flush_lit(doc, s, lit_start, len(s), base_flags, link_url)
}

// ── Pass 1: Single-Pass Flat Block Scanner (port of block.wat + blockscan.wat) ─

is_thematic_break :: proc(trimmed: string) -> bool {
	if len(trimmed) < 3 do return false
	ch := trimmed[0]
	if ch != '-' && ch != '*' && ch != '_' do return false
	cnt := 0
	for i := 0; i < len(trimmed); i += 1 {
		b := trimmed[i]
		if b == ch {
			cnt += 1
		} else if b != ' ' && b != '\t' {
			return false
		}
	}
	return cnt >= 3
}

parse_heading_line :: proc(trimmed: string) -> (level: u8, text: string, ok: bool) {
	if len(trimmed) == 0 || trimmed[0] != '#' do return 0, "", false
	n := 0
	for n < len(trimmed) && n < 6 && trimmed[n] == '#' do n += 1
	if n == 0 || (n < len(trimmed) && trimmed[n] != ' ' && trimmed[n] != '\t') do return 0, "", false
	body := strings.trim_space(trimmed[n:])
	// Strip optional trailing `#`s preceded by space
	for len(body) > 0 && body[len(body) - 1] == '#' {
		k := len(body) - 1
		for k >= 0 && body[k] == '#' do k -= 1
		if k < 0 || body[k] == ' ' || body[k] == '\t' {
			body = strings.trim_right_space(body[:max(0, k + 1)])
		} else {
			break
		}
	}
	return u8(n), body, true
}

@(private = "file")
line_leading_cols :: proc(line: string) -> (cols: int, byte_idx: int) {
	i := 0
	for i < len(line) {
		if line[i] == ' ' {
			cols += 1
			i += 1
		} else if line[i] == '\t' {
			cols += 2
			i += 1
		} else {
			break
		}
	}
	return cols, i
}

@(private = "file")
strip_leading_cols :: proc(line: string, max_cols: int) -> string {
	cols := 0
	i := 0
	for i < len(line) && cols < max_cols {
		if line[i] == ' ' {
			cols += 1
			i += 1
		} else if line[i] == '\t' {
			cols += 2
			i += 1
		} else {
			break
		}
	}
	return line[i:]
}

// Strips one blockquote marker (`>` preceded by optional whitespace, followed by at most one space)
// while preserving deeper indentation for nested lists and indented code inside fences.
@(private = "file")
strip_quote_prefix :: proc(line: string) -> (rest: string, ok: bool) {
	_, i := line_leading_cols(line)
	if i >= len(line) || line[i] != '>' do return "", false
	r := line[i + 1:]
	if len(r) > 0 && r[0] == ' ' do r = r[1:]
	return r, true
}

parse_list_item_line :: proc(line: string) -> (indent_lvl: u8, lead_cols: int, content_cols: int, ordered: bool, num: int, task: i8, body: string, ok: bool) {
	i: int
	lead_cols, i = line_leading_cols(line)
	rest := line[i:]
	if len(rest) < 2 do return 0, 0, 0, false, 0, -1, "", false
	indent_lvl = u8(min(lead_cols / 2, 4))

	// Unordered: `- `, `* `, `+ `
	if (rest[0] == '-' || rest[0] == '*' || rest[0] == '+') && (rest[1] == ' ' || rest[1] == '\t') {
		sp_cols, sp_i := line_leading_cols(rest[1:])
		content_cols = lead_cols + 1 + max(1, sp_cols)
		b := rest[1 + sp_i:]
		task = -1
		if strings.has_prefix(b, "[ ] ") {
			task = 0
			b = b[4:]
		} else if b == "[ ]" {
			task = 0
			b = ""
		} else if strings.has_prefix(b, "[x] ") || strings.has_prefix(b, "[X] ") {
			task = 1
			b = b[4:]
		} else if b == "[x]" || b == "[X]" {
			task = 1
			b = ""
		}
		return indent_lvl, lead_cols, content_cols, false, 0, task, b, true
	}

	// Ordered: `1. ` or `1) `
	if rest[0] >= '0' && rest[0] <= '9' {
		d := 0
		val := 0
		for d < len(rest) && d < 9 && rest[d] >= '0' && rest[d] <= '9' {
			val = val * 10 + int(rest[d] - '0')
			d += 1
		}
		if d > 0 && d + 1 < len(rest) && (rest[d] == '.' || rest[d] == ')') && (rest[d + 1] == ' ' || rest[d + 1] == '\t') {
			sp_cols, sp_i := line_leading_cols(rest[d + 1:])
			content_cols = lead_cols + d + 1 + max(1, sp_cols)
			return indent_lvl, lead_cols, content_cols, true, val, -1, rest[d + 1 + sp_i:], true
		}
	}
	return 0, 0, 0, false, 0, -1, "", false
}

// Parse GFM pipe table separator row `|---|:---:|---:|`
parse_table_sep :: proc(line: string, out_aligns: ^[dynamic]Words_Align) -> (cols: int, ok: bool) {
	trimmed := strings.trim_space(line)
	if strings.index_byte(trimmed, '|') < 0 || strings.index_byte(trimmed, '-') < 0 do return 0, false
	if strings.has_prefix(trimmed, "|") do trimmed = trimmed[1:]
	if strings.has_suffix(trimmed, "|") do trimmed = trimmed[:len(trimmed) - 1]
	if len(trimmed) == 0 do return 0, false

	start_len := len(out_aligns^)
	rem := trimmed
	count := 0
	for {
		bar := strings.index_byte(rem, '|')
		cell := strings.trim_space(bar >= 0 ? rem[:bar] : rem)
		if len(cell) == 0 {
			resize(out_aligns, start_len)
			return 0, false
		}
		left_c := cell[0] == ':'
		right_c := cell[len(cell) - 1] == ':'
		dashes := 0
		for ci := 0; ci < len(cell); ci += 1 {
			c := cell[ci]
			if c == '-' {
				dashes += 1
			} else if !(c == ':' && (ci == 0 || ci == len(cell) - 1)) {
				resize(out_aligns, start_len)
				return 0, false
			}
		}
		if dashes < 1 {
			resize(out_aligns, start_len)
			return 0, false
		}
		al := Words_Align.Left
		if left_c && right_c do al = .Center
		else if right_c do al = .Right
		append(out_aligns, al)
		count += 1
		if bar < 0 do break
		rem = rem[bar + 1:]
	}
	return count, count > 0
}

// Finds next unescaped `|` outside backtick code spans (so `\|` and `` `a | b` `` stay intact inside cells!)
@(private = "file")
find_table_cell_bar :: proc(s: string) -> int {
	in_code := false
	code_ticks := 0
	i := 0
	for i < len(s) {
		b := s[i]
		if !in_code && b == '\\' && i + 1 < len(s) {
			i += 2
			continue
		}
		if b == '`' {
			tc := 0
			for i + tc < len(s) && s[i + tc] == '`' do tc += 1
			if !in_code {
				in_code = true
				code_ticks = tc
			} else if tc == code_ticks {
				in_code = false
				code_ticks = 0
			}
			i += tc
			continue
		}
		if !in_code && b == '|' {
			return i
		}
		i += 1
	}
	return -1
}

// A table cell is one line, so a list or a line break inside one is written as inline HTML:
// `<ul><li>a</li><li>b</li></ul>`, `<ol start="3">`, `<br>`. Those tags, in any case, become
// line breaks and list items (a span with `item` set, laid out by words_layout_or_draw_cell).
// Any other tag, and these inside code, stay text. `streaming_tail`: the cell ends the reply so
// far, so a tag still arriving at its end is hidden instead of flashing as text.
WORDS_CELL_LIST_DEPTH :: 3

Words_Cell_Tag :: enum u8 {
	None,
	Br,
	List,
	List_End,
	Item,
	Item_End,
}

// The tag at s[0] == '<' if it is one of those, its length, whether a list is numbered and the
// number it starts at.
words_cell_tag :: proc(s: string) -> (tag: Words_Cell_Tag, n: int, ordered: bool, start: int) {
	gt := strings.index_byte(s, '>')
	if gt < 2 || strings.index_byte(s[1:gt], '<') >= 0 do return
	body := strings.trim_space(s[1:gt])
	closing := len(body) > 0 && body[0] == '/'
	if closing do body = strings.trim_space(body[1:])
	self_closing := !closing && len(body) > 0 && body[len(body) - 1] == '/'
	if self_closing do body = strings.trim_space(body[:len(body) - 1])
	name, attrs := body, ""
	for c, k in transmute([]u8)body {
		if is_ascii_space(c) {
			name, attrs = body[:k], body[k + 1:]
			break
		}
	}
	start = 1
	switch {
	case strings.equal_fold(name, "br"):
		tag = .Br
	case closing && len(attrs) > 0, self_closing:
		return
	case strings.equal_fold(name, "ul"), strings.equal_fold(name, "ol"):
		tag = closing ? .List_End : .List
		ordered = strings.equal_fold(name, "ol")
		// `start="3"`, `start=3` or `start='3'`
		for k := 0; ordered && k + 6 <= len(attrs); k += 1 {
			if !strings.equal_fold(attrs[k:k + 6], "start=") do continue
			v := strings.trim_left(attrs[k + 6:], "\"'")
			num, digits := 0, 0
			for digits < len(v) && digits < 4 && v[digits] >= '0' && v[digits] <= '9' {
				num = num * 10 + int(v[digits] - '0')
				digits += 1
			}
			if digits > 0 do start = num
			break
		}
	case strings.equal_fold(name, "li"):
		tag = closing ? .Item_End : .Item
	case:
		return
	}
	return tag, gt + 1, ordered, start
}

// Cuts a tag still arriving at the end of a streaming cell: `<`, `<u`, `</li`, `<ol start="2`.
words_cell_trim_partial_tag :: proc(s: string) -> string {
	lt := strings.last_index_byte(s, '<')
	if lt < 0 do return s
	tail := s[lt:]
	if strings.index_byte(tail, '>') >= 0 do return s
	for t in ([]string{"<br />", "<br/>", "</br>", "<ul>", "<ol>", "<li>", "</ul>", "</ol>", "</li>"}) {
		if len(tail) <= len(t) && strings.equal_fold(tail, t[:len(tail)]) do return s[:lt]
	}
	for t in ([]string{"<br ", "<ul ", "<ol ", "<li "}) {
		if len(tail) > len(t) && strings.equal_fold(tail[:len(t)], t) do return s[:lt]
	}
	return s
}

// A cell's text between two list tags, parsed whole so emphasis and links can run across a `<br>`.
// Breaks arrive as '\n' in `sb` (unused without one) and become spans of their own.
words_cell_flush :: proc(doc: ^Words_Doc, sb: ^strings.Builder, rest: string, after: ^int, list_next: bool) {
	t := strings.trim_space(rest)
	broken := strings.builder_len(sb^) > 0
	if broken {
		words_cell_add_piece(sb, t)
		t = strings.to_string(sb^)
		sb^ = {} // the spans keep its bytes
		// A break right before a list tag only ends the line it is on.
		if list_next && t[len(t) - 1] == '\n' && len(strings.trim(t, "\n")) > 0 do t = t[:len(t) - 1]
	}
	if len(t) == 0 do return
	if after^ >= 0 && len(strings.trim(t, "\n")) > 0 {
		append(&doc.spans, Words_Span{text = "\n", item = u8(after^ + 1)})
		after^ = -1
	}
	s0 := len(doc.spans)
	words_parse_inline_into(doc, t, {})
	if !broken do return
	parsed := make([]Words_Span, len(doc.spans) - s0, context.temp_allocator)
	copy(parsed, doc.spans[s0:])
	resize(&doc.spans, s0)
	for sp in parsed {
		piece := sp
		for {
			nl := strings.index_byte(piece.text, '\n')
			if nl < 0 do break
			words_push_span(doc, piece.text[:nl], sp.flags, sp.url)
			append(&doc.spans, Words_Span{text = "\n"})
			piece.text = piece.text[nl + 1:]
		}
		words_push_span(doc, piece.text, sp.flags, sp.url)
	}
}

// Adds the text next to a `<br>`. A closing `**` right after the break (`**a<br>**`) goes before
// it: the inline parser does not close emphasis after white space.
words_cell_add_piece :: proc(sb: ^strings.Builder, piece: string) {
	t := strings.trim_space(piece)
	so_far := strings.to_string(sb^)
	if len(t) > 0 && len(so_far) > 0 && (t[0] == '*' || t[0] == '_' || t[0] == '~') {
		run := 1
		for run < len(t) && t[run] == t[0] do run += 1
		closes := run == len(t) || (run > 1 && is_ascii_space(t[run]))
		text := strings.trim_right(so_far, "\n")
		if closes && strings.contains(text, t[:run]) {
			breaks := len(so_far) - len(text)
			resize(&sb.buf, len(text))
			strings.write_string(sb, t[:run])
			for _ in 0 ..< breaks do strings.write_byte(sb, '\n')
			t = strings.trim_space(t[run:])
		}
	}
	strings.write_string(sb, t)
}

words_parse_cell_into :: proc(doc: ^Words_Doc, cell: string, streaming_tail := false) {
	if strings.index_byte(cell, '<') < 0 {
		words_parse_inline_into(doc, cell, {})
		return
	}
	s := streaming_tail ? words_cell_trim_partial_tag(cell) : cell
	s0 := len(doc.spans)
	lists: [WORDS_CELL_LIST_DEPTH]struct {
		ordered: bool,
		next:    int,
	}
	open := 0     // lists open now; past WORDS_CELL_LIST_DEPTH they share the deepest level
	after := -1   // a list just closed: text after it starts a new line, this many levels in
	push_item :: proc(doc: ^Words_Doc, depth, mark: int) {
		append(&doc.spans, Words_Span{text = "\n", item = u8(depth + 1), mark = i16(clamp(mark, -1, 9999))})
	}
	sb: strings.Builder // the text since the last list tag, once it has a break in it
	chunk := 0
	i := 0
	for i < len(s) {
		b := s[i]
		if b == '\\' && i + 1 < len(s) {
			i += 2
			continue
		}
		// Code: the same matching as words_parse_inline_into, so a tag in `code` stays literal.
		if b == '`' {
			ticks := 0
			for i + ticks < len(s) && s[i + ticks] == '`' do ticks += 1
			j := i + ticks
			for j < len(s) {
				if s[j] != '`' {
					j += 1
					continue
				}
				c := 0
				for j + c < len(s) && s[j + c] == '`' do c += 1
				if c == ticks do break
				j += c
			}
			i = j < len(s) ? j + ticks : i + ticks
			continue
		}
		tag: Words_Cell_Tag
		n, start: int
		ordered: bool
		if b == '<' do tag, n, ordered, start = words_cell_tag(s[i:])
		if tag == .None {
			i += 1
			continue
		}
		if tag == .Br {
			if sb.buf.allocator.procedure == nil do sb = strings.builder_make(doc.spans.allocator)
			words_cell_add_piece(&sb, s[chunk:i])
			strings.write_byte(&sb, '\n')
			i += n
			chunk = i
			continue
		}
		words_cell_flush(doc, &sb, s[chunk:i], &after, true)
		switch tag {
		case .None, .Br, .Item_End:
		case .List:
			if open < WORDS_CELL_LIST_DEPTH do lists[open] = {ordered, start}
			open += 1
		case .List_End:
			if open > 0 {
				open -= 1
				after = min(open, WORDS_CELL_LIST_DEPTH)
			}
		case .Item:
			// An item outside any list is a bullet.
			depth := clamp(open, 1, WORDS_CELL_LIST_DEPTH)
			mark := -1
			if open > 0 && lists[depth - 1].ordered {
				mark = lists[depth - 1].next
				lists[depth - 1].next += 1
			}
			push_item(doc, depth, mark)
			after = -1
		}
		i += n
		chunk = i
	}
	words_cell_flush(doc, &sb, s[chunk:], &after, false)
	// A break at the end of a cell adds nothing.
	for len(doc.spans) > s0 && doc.spans[len(doc.spans) - 1].text == "\n" && doc.spans[len(doc.spans) - 1].item == 0 do pop(&doc.spans)
}

append_table_row_cells :: proc(doc: ^Words_Doc, line: string, cols: int, streaming_tail := false) {
	trimmed := strings.trim_space(line)
	if strings.has_prefix(trimmed, "|") do trimmed = trimmed[1:]
	if len(trimmed) > 0 && trimmed[len(trimmed) - 1] == '|' && !(len(trimmed) >= 2 && trimmed[len(trimmed) - 2] == '\\') {
		trimmed = trimmed[:len(trimmed) - 1]
	}
	rem := trimmed
	added := 0
	for added < cols {
		if len(rem) == 0 {
			append(&doc.table_cells, "")
			append(&doc.table_cell_spans, Words_Span_Range{start = len(doc.spans), count = 0})
			added += 1
			continue
		}
		bar := find_table_cell_bar(rem)
		cell := strings.trim_space(bar >= 0 ? rem[:bar] : rem)
		append(&doc.table_cells, cell)
		s0 := len(doc.spans)
		words_parse_cell_into(doc, cell, streaming_tail && bar < 0)
		append(&doc.table_cell_spans, Words_Span_Range{start = s0, count = len(doc.spans) - s0})
		added += 1
		if bar < 0 {
			rem = ""
		} else {
			rem = rem[bar + 1:]
		}
	}
}

@(private = "file")
words_is_fence_open :: proc(trimmed: string) -> (ch: u8, cnt: int, ok: bool) {
	if len(trimmed) < 3 || (trimmed[0] != '`' && trimmed[0] != '~') do return 0, 0, false
	ch = trimmed[0]
	for cnt < len(trimmed) && trimmed[cnt] == ch do cnt += 1
	if cnt >= 3 && (ch == '~' || strings.index_byte(trimmed[cnt:], '`') < 0) {
		return ch, cnt, true
	}
	return 0, 0, false
}

@(private = "file")
words_is_fence_close :: proc(trimmed: string, ch: u8, min_cnt: int) -> bool {
	if len(trimmed) < min_cnt || trimmed[0] != ch do return false
	cc := 0
	for cc < len(trimmed) && trimmed[cc] == ch do cc += 1
	return cc >= min_cnt && len(strings.trim_space(trimmed[cc:])) == 0
}

@(private = "file")
words_src_offset :: proc(src, slice: string) -> int {
	if len(slice) == 0 || len(src) == 0 do return 0
	base := uintptr(raw_data(src))
	p := uintptr(raw_data(slice))
	if p >= base && p <= base + uintptr(len(src)) {
		return int(p - base)
	}
	return 0
}

// True if `trimmed` begins a new Markdown block (so list-item / footnote continuation stops before it).
@(private = "file")
words_line_starts_block :: proc(lines: []string, li: int, raw_line, trimmed: string) -> bool {
	if len(trimmed) == 0 do return true
	if _, _, is_f := words_is_fence_open(trimmed); is_f do return true
	if strings.has_prefix(trimmed, "$$") || strings.has_prefix(trimmed, "\\[") do return true
	if len(trimmed) >= 8 && trimmed[0] == '<' && (trimmed[1] == 'd' || trimmed[1] == 'D') &&
	   strings.has_prefix(strings.to_lower(trimmed, context.temp_allocator), "<details") && strings.index_byte(trimmed, '>') >= 0 {
		return true
	}
	if strings.has_prefix(trimmed, "![") && strings.has_suffix(trimmed, ")") {
		if _, _, _, ok := media_md_at(trimmed); ok do return true
	}
	if strings.has_prefix(trimmed, "[^") && strings.index(trimmed, "]:") > 2 do return true
	if _, _, is_h := parse_heading_line(trimmed); is_h do return true
	if is_thematic_break(trimmed) do return true
	if trimmed[0] == '>' do return true
	if _, _, _, _, _, _, _, is_li := parse_list_item_line(raw_line); is_li do return true
	if strings.index_byte(trimmed, '|') >= 0 && li + 1 < len(lines) {
		tmp_al := make([dynamic]Words_Align, 0, 4, context.temp_allocator)
		if _, is_tbl := parse_table_sep(lines[li + 1], &tmp_al); is_tbl do return true
	}
	return false
}

// Trims a CommonMark hard line break suffix (two+ trailing spaces or unescaped trailing `\`)
// and reports whether the next line should start after `\n` instead of `' '`.
@(private = "file")
words_strip_hard_break :: proc(line: string, hard_breaks: bool) -> (out: string, is_hard: bool) {
	if hard_breaks do return line, true
	if len(line) >= 2 && line[len(line) - 1] == ' ' && line[len(line) - 2] == ' ' {
		return strings.trim_right(line, " "), true
	}
	if len(line) >= 1 && line[len(line) - 1] == '\\' {
		bs := 0
		for bs < len(line) && line[len(line) - 1 - bs] == '\\' do bs += 1
		if bs % 2 == 1 do return line[:len(line) - 1], true
	}
	return line, false
}

// Recursive block parser for top-level documents, blockquotes (`>`), and list-item child blocks (`-`, `1.`).
@(private = "file")
words_parse_lines_into :: proc(
	doc: ^Words_Doc,
	src: string,
	lines: []string,
	streaming: bool,
	allocator: mem.Allocator,
	hard_breaks: bool,
	quote_depth: u8,
	list_indent: u8,
	quote_bar_indent: u8,
) {
	li := 0
	para_first := ""
	para_has := false
	para_multi := false
	para_hard := false
	para_sb: strings.Builder

	flush_para :: proc(
		doc: ^Words_Doc,
		first: ^string,
		has, multi, p_hard: ^bool,
		sb: ^strings.Builder,
		allocator: mem.Allocator,
		quote_depth, list_indent, quote_bar_indent: u8,
	) {
		p_hard^ = false
		if !has^ do return
		txt: string
		if multi^ {
			txt = strings.clone(strings.trim_space(strings.to_string(sb^)), allocator)
			strings.builder_reset(sb)
			multi^ = false
		} else {
			txt = strings.trim_space(first^)
		}
		first^ = ""
		has^ = false
		if len(txt) == 0 do return
		s0 := len(doc.spans)
		words_parse_inline_into(doc, txt, {})
		append(&doc.blocks, Words_Block{
			kind             = quote_depth > 0 ? .Blockquote : .Paragraph,
			level            = quote_depth,
			quote_depth      = quote_depth,
			list_indent      = list_indent,
			quote_bar_indent = quote_bar_indent,
			span_start       = s0,
			span_count       = len(doc.spans) - s0,
		})
	}

	for li < len(lines) {
		line := lines[li]
		trimmed := strings.trim_space(line)

		// Blank line closes paragraph
		if len(trimmed) == 0 {
			flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
			li += 1
			continue
		}

		// 1. Fenced code block (``` or ~~~)
		if ch, cnt, is_f := words_is_fence_open(trimmed); is_f {
			flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
			lang := strings.trim_space(trimmed[cnt:])
			// First word of info string is language
			if sp := strings.index_byte(lang, ' '); sp >= 0 do lang = lang[:sp]
			l0 := len(doc.code_lines)
			li += 1
			closed := false
			for li < len(lines) {
				ct := strings.trim_space(lines[li])
				if words_is_fence_close(ct, ch, cnt) {
					closed = true
					li += 1
					break
				}
				append(&doc.code_lines, lines[li])
				li += 1
			}
			// Fenced ```latex / ```math / ```tex blocks render as real 2D Math_Block!
			is_math_fence := (lang == "latex" || lang == "math" || lang == "tex")
			is_visual_fence := (lang == "visual" || lang == "diri-visual")
			is_mermaid_fence := (lang == "mermaid")
			if is_math_fence {
				msb: strings.Builder
				strings.builder_init(&msb, allocator)
				for ci in l0 ..< len(doc.code_lines) {
					if ci > l0 do strings.write_byte(&msb, ' ')
					strings.write_string(&msb, strings.trim_space(doc.code_lines[ci]))
				}
				append(&doc.blocks, Words_Block{
					kind             = .Math_Block,
					quote_depth      = quote_depth,
					list_indent      = list_indent,
					quote_bar_indent = quote_bar_indent,
					lang             = lang,
					url              = strings.to_string(msb),
				})
			} else if is_visual_fence {
				append(&doc.blocks, Words_Block{
					kind             = .Visual,
					quote_depth      = quote_depth,
					list_indent      = list_indent,
					quote_bar_indent = quote_bar_indent,
					lang             = lang,
					fence_open       = !closed,
					line_start       = l0,
					line_count       = len(doc.code_lines) - l0,
					at               = words_src_offset(src, trimmed),
				})
			} else if is_mermaid_fence {
				append(&doc.blocks, Words_Block{
					kind             = .Mermaid,
					quote_depth      = quote_depth,
					list_indent      = list_indent,
					quote_bar_indent = quote_bar_indent,
					lang             = lang,
					fence_open       = !closed,
					line_start       = l0,
					line_count       = len(doc.code_lines) - l0,
				})
			} else {
				append(&doc.blocks, Words_Block{
					kind             = .Code_Fence,
					quote_depth      = quote_depth,
					list_indent      = list_indent,
					quote_bar_indent = quote_bar_indent,
					lang             = lang,
					fence_open       = !closed,
					line_start       = l0,
					line_count       = len(doc.code_lines) - l0,
					at               = words_src_offset(src, trimmed),
				})
			}
			continue
		}

		// 1b. Display Math Block (`$$ ... $$` single-line or multi-line, or `\[ ... \]`)
		if strings.has_prefix(trimmed, "$$") || strings.has_prefix(trimmed, "\\[") {
			is_bracket := strings.has_prefix(trimmed, "\\[")
			close_tok := is_bracket ? "\\]" : "$$"
			rest := strings.trim_space(trimmed[2:])
			if len(rest) > 0 && strings.has_suffix(rest, close_tok) {
				flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
				tex := strings.trim_space(rest[:len(rest) - 2])
				append(&doc.blocks, Words_Block{
					kind             = .Math_Block,
					quote_depth      = quote_depth,
					list_indent      = list_indent,
					quote_bar_indent = quote_bar_indent,
					lang             = "latex",
					url              = tex,
				})
				li += 1
				continue
			}
			// Multi-line math block
			flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
			msb: strings.Builder
			strings.builder_init(&msb, allocator)
			if len(rest) > 0 do strings.write_string(&msb, rest)
			li += 1
			for li < len(lines) {
				lt := strings.trim_space(lines[li])
				if strings.has_suffix(lt, close_tok) {
					before := strings.trim_space(lt[:len(lt) - 2])
					if len(before) > 0 {
						if strings.builder_len(msb) > 0 do strings.write_byte(&msb, ' ')
						strings.write_string(&msb, before)
					}
					li += 1
					break
				}
				if len(lt) > 0 {
					if strings.builder_len(msb) > 0 do strings.write_byte(&msb, ' ')
					strings.write_string(&msb, lt)
				}
				li += 1
			}
			append(&doc.blocks, Words_Block{
				kind             = .Math_Block,
				quote_depth      = quote_depth,
				list_indent      = list_indent,
				quote_bar_indent = quote_bar_indent,
				lang             = "latex",
				url              = strings.to_string(msb),
			})
			continue
		}

		// 1b-det. Collapsible HTML `<details><summary>...</summary>...</details>` block
		if len(trimmed) >= 8 && trimmed[0] == '<' && (trimmed[1] == 'd' || trimmed[1] == 'D') &&
		   strings.has_prefix(strings.to_lower(trimmed, context.temp_allocator), "<details") && strings.index_byte(trimmed, '>') >= 0 {
			flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
			summary_txt := "Details"
			default_open := strings.contains(strings.to_lower(trimmed, context.temp_allocator), "open")
			body_sb := strings.builder_make(allocator)
			// Check if <summary>...</summary> appears on the same line or subsequent lines.
			li += 1
			for li < len(lines) {
				lt := strings.trim_space(lines[li])
				low_lt := strings.to_lower(lt, context.temp_allocator)
				if strings.has_prefix(low_lt, "</details") {
					li += 1
					break
				}
				if strings.has_prefix(low_lt, "<summary") {
					if gt := strings.index_byte(lt, '>'); gt >= 0 {
						rest_s := lt[gt + 1:]
						if end_s := strings.index(strings.to_lower(rest_s, context.temp_allocator), "</summary"); end_s >= 0 {
							if s := strings.trim_space(rest_s[:end_s]); len(s) > 0 do summary_txt = strings.clone(s, allocator)
						} else if s := strings.trim_space(rest_s); len(s) > 0 {
							summary_txt = strings.clone(s, allocator)
						}
					}
					li += 1
					continue
				}
				if strings.builder_len(body_sb) > 0 do strings.write_byte(&body_sb, '\n')
				strings.write_string(&body_sb, lines[li])
				li += 1
			}
			append(&doc.blocks, Words_Block{
				kind             = .Details,
				quote_depth      = quote_depth,
				list_indent      = list_indent,
				quote_bar_indent = quote_bar_indent,
				lang             = summary_txt,
				url              = strings.trim_space(strings.to_string(body_sb)),
				fence_open       = default_open,
				at               = words_src_offset(src, trimmed),
			})
			continue
		}

		// 1c. A line of nothing but `![alt](url)`, one or several (media_paths.odin)
		if strings.has_prefix(trimmed, "![") && strings.has_suffix(trimmed, ")") {
			only := true
			for rest := trimmed; len(rest) > 0; {
				_, _, end := media_md_at(rest) or_break
				rest = strings.trim_left_space(rest[end:])
				only = len(rest) == 0
			}
			if _, _, _, ok := media_md_at(trimmed); ok && only {
				flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
				for rest := trimmed; len(rest) > 0; {
					alt, url, end := media_md_at(rest) or_break
					append(&doc.blocks, Words_Block{
						kind             = .Image,
						quote_depth      = quote_depth,
						list_indent      = list_indent,
						quote_bar_indent = quote_bar_indent,
						lang             = alt,
						url              = url,
						at               = words_src_offset(src, rest),
					})
					rest = strings.trim_left_space(rest[end:])
				}
				li += 1
				continue
			}
		}

		// 1d. Footnote definition `[^1]: This is the footnote text.` (with indented continuation lines)
		if strings.has_prefix(trimmed, "[^") {
			if cl := strings.index(trimmed, "]:"); cl > 2 {
				flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
				lbl := trimmed[2:cl]
				fsb: strings.Builder
				strings.builder_init(&fsb, allocator)
				first_fn, fn_hard := words_strip_hard_break(strings.trim_space(trimmed[cl + 2:]), hard_breaks)
				strings.write_string(&fsb, first_fn)
				li += 1
				for li < len(lines) {
					c, ci := line_leading_cols(lines[li])
					sub := strings.trim_space(lines[li][ci:])
					if c < 2 || len(sub) == 0 || words_line_starts_block(lines, li, lines[li], sub) do break
					if strings.builder_len(fsb) > 0 do strings.write_byte(&fsb, fn_hard ? '\n' : ' ')
					piece, next_hard := words_strip_hard_break(sub, hard_breaks)
					strings.write_string(&fsb, piece)
					fn_hard = next_hard
					li += 1
				}
				body := strings.to_string(fsb)
				s0 := len(doc.spans)
				words_parse_inline_into(doc, body, {})
				append(&doc.blocks, Words_Block{
					kind             = .Footnote_Def,
					quote_depth      = quote_depth,
					list_indent      = list_indent,
					quote_bar_indent = quote_bar_indent,
					lang             = lbl,
					span_start       = s0,
					span_count       = len(doc.spans) - s0,
				})
				continue
			}
		}

		// 2. ATX Heading (`#` .. `######`)
		if lvl, htxt, is_h := parse_heading_line(trimmed); is_h {
			flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
			s0 := len(doc.spans)
			words_parse_inline_into(doc, htxt, {})
			append(&doc.blocks, Words_Block{
				kind             = .Heading,
				level            = lvl,
				quote_depth      = quote_depth,
				list_indent      = list_indent,
				quote_bar_indent = quote_bar_indent,
				span_start       = s0,
				span_count       = len(doc.spans) - s0,
			})
			li += 1
			continue
		}

		// 3. Thematic Break (`---`, `***`, `___`)
		if is_thematic_break(trimmed) {
			flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
			append(&doc.blocks, Words_Block{
				kind             = .Thematic_Break,
				quote_depth      = quote_depth,
				list_indent      = list_indent,
				quote_bar_indent = quote_bar_indent,
			})
			li += 1
			continue
		}

		// 4. Blockquote (`> ...`): container block — recursively parses all inner Markdown blocks!
		if _, is_q := strip_quote_prefix(line); is_q {
			flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
			inner_lines := make([dynamic]string, 0, 8, allocator)
			for li < len(lines) {
				rest, ok := strip_quote_prefix(lines[li])
				if !ok do break
				// Clamp depth at 4: strip extra leading `>` markers instead of recursing forever.
				if quote_depth >= 4 {
					for {
						r2, ok2 := strip_quote_prefix(rest)
						if !ok2 do break
						rest = r2
					}
				}
				append(&inner_lines, rest)
				li += 1
			}
			b0 := len(doc.blocks)
			next_depth := min(u8(4), quote_depth + 1)
			next_bar_indent := quote_depth == 0 ? list_indent : quote_bar_indent
			words_parse_lines_into(doc, src, inner_lines[:], streaming && li == len(lines), allocator, hard_breaks, next_depth, list_indent, next_bar_indent)
			if quote_depth < 4 {
				bit := u8(1) << quote_depth
				for bi in b0 + 1 ..< len(doc.blocks) {
					doc.blocks[bi].quote_cont |= bit
				}
			}
			continue
		}

		// 5. GFM Pipe Table (header line + `|---|` separator on next line)
		if strings.index_byte(trimmed, '|') >= 0 && li + 1 < len(lines) {
			a0 := len(doc.table_aligns)
			if cols, is_tbl := parse_table_sep(lines[li + 1], &doc.table_aligns); is_tbl {
				flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
				c0 := len(doc.table_cells)
				append_table_row_cells(doc, line, cols)
				rows := 1
				li += 2
				for li < len(lines) {
					rt := strings.trim_space(lines[li])
					if len(rt) == 0 || strings.index_byte(rt, '|') < 0 do break
					append_table_row_cells(doc, lines[li], cols, streaming && li == len(lines) - 1)
					rows += 1
					li += 1
				}
				append(&doc.blocks, Words_Block{
					kind             = .Table,
					quote_depth      = quote_depth,
					list_indent      = list_indent,
					quote_bar_indent = quote_bar_indent,
					table_cols       = cols,
					table_rows       = rows,
					cell_start       = c0,
					align_start      = a0,
					at               = words_src_offset(src, trimmed),
				})
				continue
			}
		}

		// 6. List Item (unordered / ordered / GFM task list), with wrapped continuations & indented child blocks!
		if ind, lead_cols, content_cols, ord, num, task, body, is_li := parse_list_item_line(line); is_li {
			flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
			min_cont := lead_cols + 2
			item_heading: u8 = 0
			item_body := body
			if h_lvl, h_txt, is_h := parse_heading_line(strings.trim_space(body)); is_h {
				item_heading = h_lvl
				item_body = h_txt
			}

			li += 1
			item_txt := item_body
			item_first, item_hard := words_strip_hard_break(item_body, hard_breaks)
			item_multi := false
			item_sb: strings.Builder

			// Phase A: wrapped continuation lines of the list item's first paragraph
			if item_heading == 0 && len(item_body) > 0 {
				for li < len(lines) {
					cl := lines[li]
					c, ci := line_leading_cols(cl)
					sub := strings.trim_space(cl[ci:])
					if len(sub) == 0 || c < min_cont || words_line_starts_block(lines, li, cl, sub) do break
					if !item_multi {
						strings.builder_init(&item_sb, allocator)
						strings.write_string(&item_sb, item_first)
						item_multi = true
					}
					strings.write_byte(&item_sb, item_hard ? '\n' : ' ')
					piece, next_hard := words_strip_hard_break(sub, hard_breaks)
					strings.write_string(&item_sb, piece)
					item_hard = next_hard
					li += 1
				}
			}
			if item_multi do item_txt = strings.to_string(item_sb)

			s0 := len(doc.spans)
			words_parse_inline_into(doc, item_txt, {})
			append(&doc.blocks, Words_Block{
				kind             = .List_Item,
				level            = ind,
				quote_depth      = quote_depth,
				list_indent      = list_indent,
				quote_bar_indent = quote_bar_indent,
				item_heading     = item_heading,
				ordered          = ord,
				order_num        = num,
				task_state       = task,
				span_start       = s0,
				span_count       = len(doc.spans) - s0,
			})

			// Phase B: indented child blocks (code fences, blockquotes, tables, continuation paragraphs, etc.)
			// Nested list items (`  - sub`) stop Phase B so the outer loop parses them at their natural `level`.
			if list_indent < 5 {
				child_lines: [dynamic]string
				in_fence := false
				fence_ch: u8 = 0
				fence_len := 0
				math_close := ""
				strip_cols := content_cols
				have_strip := false

				for li < len(lines) {
					cl := lines[li]
					if in_fence {
						stripped := strip_leading_cols(cl, strip_cols)
						append(&child_lines, stripped)
						if words_is_fence_close(strings.trim_space(stripped), fence_ch, fence_len) {
							in_fence = false
						}
						li += 1
						continue
					}
					if len(math_close) > 0 {
						stripped := strip_leading_cols(cl, strip_cols)
						append(&child_lines, stripped)
						if strings.has_suffix(strings.trim_space(stripped), math_close) {
							math_close = ""
						}
						li += 1
						continue
					}
					ct := strings.trim_space(cl)
					if len(ct) == 0 {
						pk := li + 1
						for pk < len(lines) && len(strings.trim_space(lines[pk])) == 0 do pk += 1
						if pk >= len(lines) do break
						pc, _ := line_leading_cols(lines[pk])
						if pc < min_cont do break
						if _, _, _, _, _, _, _, is_sub_li := parse_list_item_line(lines[pk]); is_sub_li do break
						if child_lines == nil do child_lines = make([dynamic]string, 0, 8, allocator)
						append(&child_lines, "")
						li += 1
						continue
					}
					c, _ := line_leading_cols(cl)
					if c < min_cont do break
					if _, _, _, _, _, _, _, is_sub_li := parse_list_item_line(cl); is_sub_li do break
					if child_lines == nil do child_lines = make([dynamic]string, 0, 8, allocator)
					if !have_strip {
						strip_cols = min(c, content_cols)
						have_strip = true
					}
					stripped := strip_leading_cols(cl, strip_cols)
					st := strings.trim_space(stripped)
					if fch, fcnt, is_f := words_is_fence_open(st); is_f {
						in_fence, fence_ch, fence_len = true, fch, fcnt
					} else if strings.has_prefix(st, "$$") || strings.has_prefix(st, "\\[") {
						close_tok := st[0] == '$' ? "$$" : "\\]"
						rest_m := strings.trim_space(st[2:])
						if !(len(rest_m) > 0 && strings.has_suffix(rest_m, close_tok)) {
							math_close = close_tok
						}
					}
					append(&child_lines, stripped)
					li += 1
				}

				if len(child_lines) > 0 {
					child_li := min(u8(5), list_indent + ind + 1)
					words_parse_lines_into(doc, src, child_lines[:], streaming && li == len(lines), allocator, hard_breaks, quote_depth, child_li, quote_bar_indent)
				}
			}
			continue
		}

		// 7. Paragraph line (collects consecutive plain lines; single-line fast-path!)
		if !para_has {
			piece, next_hard := words_strip_hard_break(line, hard_breaks)
			para_first = piece
			para_has = true
			para_hard = next_hard
		} else {
			if !para_multi {
				if para_sb.buf == nil do strings.builder_init(&para_sb, allocator)
				strings.write_string(&para_sb, para_first)
				para_multi = true
			}
			strings.write_byte(&para_sb, para_hard ? '\n' : ' ')
			piece, next_hard := words_strip_hard_break(line, hard_breaks)
			strings.write_string(&para_sb, piece)
			para_hard = next_hard
		}
		li += 1
	}

	flush_para(doc, &para_first, &para_has, &para_multi, &para_hard, &para_sb, allocator, quote_depth, list_indent, quote_bar_indent)
}

// Entry point: parses complete or streaming GFM Markdown into flat zero-DOM Words_Doc
// `hard_breaks`: a single newline inside a paragraph or quote is a line break, not a space.
// Sent prompts are typed, so their line breaks are meant (bubble_text.odin).
words_parse :: proc(raw_src: string, streaming: bool = false, allocator := context.temp_allocator, hard_breaks := false) -> Words_Doc {
	doc := Words_Doc{
		blocks = make([dynamic]Words_Block, 0, 8, allocator),
		spans  = make([dynamic]Words_Span, 0, 16, allocator),
	}
	doc.code_lines.allocator = allocator
	doc.table_cells.allocator = allocator
	doc.table_cell_spans.allocator = allocator
	doc.table_aligns.allocator = allocator
	if len(raw_src) == 0 do return doc

	src := words_repair_streaming(raw_src, streaming, allocator)

	// Split lines cleanly as slices into `src` (zero copy!)
	lines := make([dynamic]string, 0, 16, allocator)
	{
		pos := 0
		for pos < len(src) {
			ls := pos
			if nl := strings.index_byte(src[pos:], '\n'); nl >= 0 {
				pos += nl
			} else {
				pos = len(src)
			}
			le := pos
			if le > ls && src[le - 1] == '\r' do le -= 1
			append(&lines, src[ls:le])
			if pos < len(src) && src[pos] == '\n' do pos += 1
		}
	}

	words_parse_lines_into(&doc, src, lines[:], streaming, allocator, hard_breaks, 0, 0, 0)
	return doc
}

// ── Native Metal Rich-Text Layout & Syntax-Colored Renderer ──────────────────

words_span_font :: proc(flags: Words_Inline_Flags, base_style: Font_Style) -> Font_Style {
	if .Code in flags do return .Mono
	bold := (.Bold in flags) || base_style == .Semibold || base_style == .Bold
	ital := .Italic in flags
	if bold && ital do return .Bold_Italic
	if bold do return base_style == .Bold ? .Bold : .Semibold
	if ital do return .Italic
	return base_style
}

// Draws single-line text when its measured width `tw` is already known, avoiding
// draw_text_ellipsized's redundant measure_text and g_text_fit thrashing when it fits.
@(private = "file")
words_draw_tok_fit :: #force_inline proc(
	dl: ^Draw_List,
	text: string,
	tw, x, y, max_w, box_h, size_pt: f32,
	color: Color,
	style: Font_Style,
) {
	if len(text) == 0 || max_w <= 0 do return
	if tw <= max_w {
		old := clip_push(dl, Rect{x, y, max_w, box_h})
		draw_text(dl, text, x, y + box_h * 0.5 + size_pt * 0.35, size_pt, color, style)
		dl.clip = old
		return
	}
	draw_text_ellipsized(dl, text, x, Rect{x, y, max_w, box_h}, max_w, size_pt, color, style)
}

// How much of inline code goes on a row `w` wide: up to `end`, of which the spaces after `vis` are
// not drawn (they stay in the text, so a copy is exact). Breaks between words, or inside one that is
// longer than the row.
words_code_piece :: proc(s: string, w, pt: f32) -> (end, vis: int) {
	if measure_text(s, pt, .Mono) <= w do return len(s), len(s)
	fit, _ := text_fit_prefix(s, w, pt, .Mono)
	if fit >= len(s) do return len(s), len(s)
	if fit == 0 { // not even one character fits
		_, n := utf8.decode_rune_in_string(s)
		return n, n
	}
	vis = fit
	if s[fit] != ' ' do for vis > 0 && s[vis - 1] != ' ' do vis -= 1
	for vis > 0 && s[vis - 1] == ' ' do vis -= 1
	if vis == 0 do return fit, fit
	end = vis
	for end < len(s) && s[end] == ' ' do end += 1
	return end, vis
}

// Word-wraps & optionally draws mixed-style Words_Span runs seamlessly across lines!
// Records clickable link rects & selectable text runs into `wi`, and draws native text selection highlights!
words_layout_or_draw_spans :: proc(
	dl: ^Draw_List, // nil = measure only!
	spans: []Words_Span,
	x, start_y, max_w: f32,
	size_pt, line_h: f32,
	base_style: Font_Style,
	base_col: Color,
	th: ^Theme,
	wi: ^Words_Interact = nil,
	sel: ^Words_Selection = nil,
	out_used_w: ^f32 = nil, // widest line, without trailing spaces (bubble_text.odin)
	typeset: bool = false,  // Fluid Functionalism .typeset inline rules (notes)
	caption_pt: f32 = 0,    // Caption role size for inline code/kbd when `typeset` is true
	rtl: bool = false,
	align_right: bool = false,
	align_w: f32 = 0,
	out_end_x: ^f32 = nil, // where the last line ends; left alone when it isn't known
) -> f32 {
	if len(spans) == 0 || max_w <= 10 do return 0
	if rtl || align_right || words_spans_has_rtl_candidate(spans) {
		return words_layout_or_draw_spans_bidi(
			dl, spans, x, start_y, max_w, size_pt, line_h, base_style, base_col, th, wi, sel,
			out_used_w, typeset, caption_pt, rtl, align_right, align_w,
		)
	}
	used_w: f32 = 0
	defer if out_used_w != nil do out_used_w^ = min(used_w, max_w)
	after_break := false // a hard line break keeps the next line's leading indent
	run_start := Words_Run_Start.Open
	own_block := words_block_open(wi, start_y)
	defer words_spans_done(wi, own_block)

	cx := x
	cy := start_y
	line_count := 1
	sel_col := theme_tok(th, .Selection)

	// Merge contiguous selection hits on each visual line into ONE seamless rectangle
	// drawn behind the line's glyphs (eliminates scalloped per-word rounded boxes & gaps!).
	_, _, _, _, sel_ok := words_selection_bounds(sel)
	can_sel := dl != nil && sel_ok
	sel_slot: i32 = -1
	line_has_sel := false
	line_sel_x0: f32 = 0
	line_sel_x1: f32 = 0

	reserve_sel_slot :: proc(dl: ^Draw_List, can_sel: bool) -> i32 {
		if !can_sel || dl.count >= dl.cap || dl.clip.w < 0 || dl.clip.h < 0 do return -1
		idx := dl.count
		dl.quads[idx] = {}
		dl.count += 1
		return idx
	}

	flush_sel_slot :: proc(dl: ^Draw_List, slot: i32, has_sel: bool, x0, x1, y, h: f32, col: Color) {
		if dl == nil || slot < 0 || !has_sel do return
		rw := max(2.0, x1 - x0)
		q := Quad{
			x = x0, y = y, w = rw, h = h,
			r = col[0], g = col[1], b = col[2], a = col[3],
			corner_radius = 2.0,
			kind = 0,
		}
		if dl.clip.w > 0 && dl.clip.h > 0 {
			if q.x + q.w < dl.clip.x || q.x > dl.clip.x + dl.clip.w ||
			   q.y + q.h < dl.clip.y || q.y > dl.clip.y + dl.clip.h {
				return
			}
			q.clip_x = dl.clip.x
			q.clip_y = dl.clip.y
			q.clip_w = dl.clip.w
			q.clip_h = dl.clip.h
		}
		dl.quads[slot] = q
	}

	sel_slot = reserve_sel_slot(dl, can_sel)
	has_vclip := dl != nil && dl.clip.w > 0 && dl.clip.h > 0
	clip_y0: f32 = has_vclip ? dl.clip.y - 4.0 : 0.0
	clip_y1: f32 = has_vclip ? dl.clip.y + dl.clip.h + 4.0 : 0.0

	for sp in spans {
		is_code := .Code in sp.flags
		is_kbd := .Kbd in sp.flags
		is_math := .Math in sp.flags
		is_fn := .Footnote in sp.flags
		is_link := .Link in sp.flags
		is_strike := .Strike in sp.flags
		words_run_marks(wi, sp)
		fstyle := words_span_font(sp.flags, base_style)
		ts_cap := caption_pt > 0 ? caption_pt : max(11.0, size_pt - 1.0)
		in_heading := typeset && size_pt > ts_cap + 2.0
		fpt := is_code ? (typeset ? (in_heading ? math.round(size_pt * 0.875) : ts_cap) : max(11.0, size_pt - 1.0)) : size_pt
		link_url := sp.url
		// `src/app.ts:42` in inline code opens the file (file_links.odin). Only where clicks are
		// recorded (the chat), so other text never looks like a link it is not.
		if !is_link && is_code && (wi != nil || g_words_rest) {
			if u := file_ref_url(sp.text, true); len(u) > 0 {
				is_link = true
				link_url = u
			}
		}
		col := base_col
		if is_link do col = typeset ? th.text : theme_tok(th, .Link)
		else if is_strike do col = typeset ? base_col : th.text_muted

		// 1. <kbd>Keycap</kbd> pill (subtle elevated surface + hairline + bottom bevel!)
		if is_kbd {
			kpt := typeset ? (in_heading ? math.round(size_pt * 0.875) : ts_cap) : max(11.0, size_pt - 1.5)
			kstyle: Font_Style = typeset ? .Regular : .Medium
			tw := measure_text(sp.text, kpt, kstyle)
			pw := min(max_w, max(typeset ? 18.0 : 20.0, tw + (typeset ? 10.0 : 12.0)))
			if cx > x && (cx - x) + pw > max_w {
				flush_sel_slot(dl, sel_slot, line_has_sel, line_sel_x0, line_sel_x1, cy, line_h, sel_col)
				line_has_sel = false
				cx = x
				cy += line_h
				run_start = .Wrap
				line_count += 1
				sel_slot = reserve_sel_slot(dl, can_sel)
			}
			if dl != nil && (!has_vclip || (cy + line_h >= clip_y0 && cy <= clip_y1)) {
				kh := max(typeset ? 16.0 : 18.0, line_h - 2.0)
				ky := cy + (line_h - kh) * 0.5 - 0.5
				kr := Rect{cx, ky, pw, kh}
				if can_sel {
					if _, _, hx0, hx1, hit := words_run_selection_slice(Rect{cx, cy, pw, line_h}, cy + (wi != nil ? wi.scroll_off : 0), sp.text, kpt, kstyle, sel); hit {
						if !line_has_sel {
							line_sel_x0 = hx0
							line_sel_x1 = hx1
							line_has_sel = true
						} else {
							line_sel_x0 = min(line_sel_x0, hx0)
							line_sel_x1 = max(line_sel_x1, hx1)
						}
					}
				}
				b_th := blades_box_theme(th)
				if typeset {
					draw_rect(dl, Rect{kr.x, kr.y + 1.0, kr.w, kr.h}, b_th.border, 4.0)
					draw_rect(dl, kr, surface_color(&b_th, 1), 4.0, b_th.border, 1.0)
				} else {
					draw_rect(dl, Rect{kr.x, kr.y + 1.0, kr.w, kr.h}, b_th.border_strong, 5.5)
					draw_rect(dl, kr, surface_color(&b_th, b_th.dark ? 3 : 2), 5.5, b_th.border_strong, 1.0)
				}
				draw_text_center(dl, sp.text, kr, kpt, b_th.text, kstyle)
				if wi != nil do wi.cur_start = run_start
				words_record_run(wi, kr, sp.text, kpt, kstyle)
			}
			cx += pw + 2.0
			used_w = max(used_w, cx - x)
			run_start = .Same
			after_break = false
			continue
		}

		// 2. Inline 2D LaTeX math `$E = mc^2$`
		if is_math {
			mpt := size_pt + 0.5
			mw, _, _, mroot := words_math_measure(sp.text, mpt)
			pw := min(max_w, mw + 4.0)
			if cx > x && (cx - x) + pw > max_w {
				flush_sel_slot(dl, sel_slot, line_has_sel, line_sel_x0, line_sel_x1, cy, line_h, sel_col)
				line_has_sel = false
				cx = x
				cy += line_h
				run_start = .Wrap
				line_count += 1
				sel_slot = reserve_sel_slot(dl, can_sel)
			}
			if dl != nil && (!has_vclip || (cy + line_h >= clip_y0 && cy <= clip_y1)) {
				mr := Rect{cx, cy, pw, line_h}
				if can_sel {
					if _, _, hx0, hx1, hit := words_run_selection_slice(mr, cy + (wi != nil ? wi.scroll_off : 0), sp.text, mpt, .Italic, sel); hit {
						if !line_has_sel {
							line_sel_x0 = hx0
							line_sel_x1 = hx1
							line_has_sel = true
						} else {
							line_sel_x0 = min(line_sel_x0, hx0)
							line_sel_x1 = max(line_sel_x1, hx1)
						}
					}
				}
				base_y := cy + line_h * 0.5 + mpt * 0.34
				math_draw_node(dl, mroot, cx + 2.0, base_y, mpt, th.text)
				if wi != nil do wi.cur_start = run_start
				words_record_run(wi, mr, sp.text, mpt, .Italic)
			}
			cx += pw + 1.0
			used_w = max(used_w, cx - x)
			run_start = .Same
			after_break = false
			continue
		}

		// 3. Inline Footnote superscript badge `[^1]`
		if is_fn {
			fn_pt := max(9.5, size_pt - 3.5)
			tw := measure_text(sp.text, fn_pt, .Medium)
			pw := max(14.0, tw + 8.0)
			if cx > x && (cx - x) + pw > max_w {
				flush_sel_slot(dl, sel_slot, line_has_sel, line_sel_x0, line_sel_x1, cy, line_h, sel_col)
				line_has_sel = false
				cx = x
				cy += line_h
				run_start = .Wrap
				line_count += 1
				sel_slot = reserve_sel_slot(dl, can_sel)
			}
			if dl != nil && (!has_vclip || (cy + line_h >= clip_y0 && cy <= clip_y1)) {
				fr := Rect{cx + 1.0, cy + 1.0, pw, 13.0}
				draw_rect(dl, fr, th.hover_fill, 6.5, th.border, 1.0)
				fn_col := theme_tok(th, .Link)
				draw_text_center(dl, sp.text, fr, fn_pt, fn_col, .Medium)
			}
			cx += pw + 2.0
			used_w = max(used_w, cx - x)
			run_start = .Same
			after_break = false
			continue
		}

		// 4. Inline code pill `` `code` ``, one pill a row when it is wider than a line
		if is_code {
			tw := measure_text(sp.text, fpt, .Mono)
			pad_x: f32 = typeset ? max(3.0, math.round(fpt * 0.3)) : 3.5
			wrap_now := cx > x && (cx - x) + min(max_w, tw + pad_x * 2.0) > max_w
			rest := sp.text
			for cont := false; len(rest) > 0; cont = true {
				if wrap_now || cont {
					flush_sel_slot(dl, sel_slot, line_has_sel, line_sel_x0, line_sel_x1, cy, line_h, sel_col)
					line_has_sel = false
					cx = x
					cy += line_h
					run_start = .Wrap
					line_count += 1
					sel_slot = reserve_sel_slot(dl, can_sel)
					wrap_now = false
				}
				end, vis := words_code_piece(rest, max_w - pad_x * 2.0, fpt)
				piece, shown := rest[:end], rest[:vis]
				rest = rest[end:]
				if len(shown) < len(sp.text) do tw = measure_text(shown, fpt, .Mono)
				pw := min(max_w, tw + pad_x * 2.0)
				if dl != nil && (!has_vclip || (cy + line_h >= clip_y0 && cy <= clip_y1)) {
					pill_h := typeset ? min(line_h - 2.0, fpt + max(2.0, math.round(fpt * 0.2))) : max(17.0, line_h - 3.0)
					pill_y := cy + math.round((line_h - pill_h) * 0.5)
					pill_r := Rect{cx, pill_y, pw, pill_h}
					if typeset {
						code_bg := Color{th.text[0], th.text[1], th.text[2], 0.07}
						draw_rect(dl, pill_r, code_bg, 4.0)
					} else {
						draw_rect(dl, pill_r, th.hover_fill, 4.5, th.border, 1.0)
					}
					code_inner_w := max(0, pw - pad_x * 2.0)
					if can_sel {
						if b0, b1, hx0, hx1, hit := words_run_selection_slice(Rect{cx + pad_x, cy, code_inner_w, line_h}, cy + (wi != nil ? wi.scroll_off : 0), piece, fpt, .Mono, sel); hit {
							// Expand to full pill edges when selection reaches the pill boundary so no 3.5px gap forms!
							sx_l := (b0 == 0) ? cx : hx0
							sx_r := (b1 >= len(shown)) ? (cx + pw) : hx1
							if !line_has_sel {
								line_sel_x0 = sx_l
								line_sel_x1 = sx_r
								line_has_sel = true
							} else {
								line_sel_x0 = min(line_sel_x0, sx_l)
								line_sel_x1 = max(line_sel_x1, sx_r)
							}
						}
					}
					words_draw_tok_fit(dl, shown, tw, cx + pad_x, pill_r.y, code_inner_w, pill_r.h, fpt, is_link ? col : th.text, .Mono)
					if is_link {
						// Typeset links share the text colour; the underline is what says "click me".
						if typeset do draw_rect(dl, Rect{cx + pad_x, pill_r.y + pill_r.h - 2.0, max(0, min(tw, code_inner_w)), 1.0}, Color{col.r, col.g, col.b, 0.35})
						words_record_link(wi, pill_r, link_url)
					}
					if wi != nil do wi.cur_start = run_start
					words_record_run(wi, Rect{cx + pad_x, cy, code_inner_w, line_h}, piece, fpt, .Mono, cont = cont)
				}
				cx += pw
				used_w = max(used_w, cx - x)
				run_start = .Same
			}
			after_break = false
			continue
		}

		// 5. Stream prose tokens (whitespace + words) across wrapped lines
		rem := sp.text
		for len(rem) > 0 {
			// Hard line break: "\n", "\r\n" or a lone "\r" (bubble_text.odin)
			if rem[0] == '\n' || rem[0] == '\r' {
				rem = rem[(rem[0] == '\r' && len(rem) > 1 && rem[1] == '\n') ? 2 : 1:]
				flush_sel_slot(dl, sel_slot, line_has_sel, line_sel_x0, line_sel_x1, cy, line_h, sel_col)
				line_has_sel = false
				cx = x
				cy += line_h
				run_start = .Same
				line_count += 1
				sel_slot = reserve_sel_slot(dl, can_sel)
				after_break = true
				continue
			}
			end := 0
			is_ws := rem[0] == ' ' || rem[0] == '\t'
			if is_ws {
				for end < len(rem) && (rem[end] == ' ' || rem[end] == '\t') do end += 1
			} else {
				for end < len(rem) && rem[end] != ' ' && rem[end] != '\t' && rem[end] != '\n' && rem[end] != '\r' do end += 1
			}
			// The source is one selectable run, even in a narrow split. The
			// section after it wraps like the rest of the message.
			title := g_note_run.title
			in_note := len(title) > 0 && raw_data(rem) == raw_data(title) && len(rem) >= len(title)
			if in_note do end = len(title)
			tok := rem[:end]
			rem = rem[end:]

			if is_ws && cx == x && !after_break do continue
			if !is_ws do after_break = false

			is_cmd := !in_note && !is_ws && words_is_cmd(tok, sp.flags) // command_pill.odin
			pill := is_cmd || in_note
			tw := is_cmd ? min(max_w, cmd_pill_w(tok, fpt)) : measure_text(tok, fpt, fstyle)
			lead: f32
			if in_note {
				lead = measure_text(note_chat_words(.From), fpt, .Regular) + 7 + NOTE_ICON_INSET
				tw = min(max_w, lead + tw + NOTE_PILL_END)
			}
			if !is_ws && cx > x && (cx - x) + tw > max_w {
				flush_sel_slot(dl, sel_slot, line_has_sel, line_sel_x0, line_sel_x1, cy, line_h, sel_col)
				line_has_sel = false
				cx = x
				cy += line_h
				run_start = .Wrap
				line_count += 1
				sel_slot = reserve_sel_slot(dl, can_sel)
			}
			if dl != nil && (!has_vclip || (cy + line_h >= clip_y0 && cy <= clip_y1)) {
				avail := max(0, x + max_w - cx)
				tr_r := Rect{cx, cy, min(tw + 2.0, avail), line_h}
				if is_ws do tr_r.x = min(cx, x + max_w) // after a word longer than the row: still in the chat, so a copy has it
				tok_pt, tok_style := fpt, fstyle
				if in_note do tr_r = note_pill_draw(dl, Rect{cx, cy, tw, line_h}, lead, fpt, th)
				if is_cmd {
					cmd_pill_draw(dl, Rect{cx, cy, tw, line_h}, tok, fpt, base_col[3], th)
					tr_r = Rect{cx + CMD_PILL_PAD_X, cy, max(0, tw - CMD_PILL_PAD_X * 2.0), line_h}
					tok_pt, tok_style = mention_pill_font_pt(fpt), CMD_PILL_STYLE
				}
				if can_sel {
					if b0, b1, sx0, sx1, hit := words_run_selection_slice(tr_r, cy + (wi != nil ? wi.scroll_off : 0), tok, tok_pt, tok_style, sel); hit {
						hx0 := is_cmd && b0 == 0 ? cx : sx0 // a badge's ends go with its letters
						hx1 := is_cmd && b1 == len(tok) ? cx + tw : sx1
						if !line_has_sel {
							line_sel_x0 = hx0
							line_sel_x1 = hx1
							line_has_sel = true
						} else {
							line_sel_x0 = min(line_sel_x0, hx0)
							line_sel_x1 = max(line_sel_x1, hx1)
						}
					}
				}
				// A path with a line number in prose ("Foo.m:23", "src/a.ts:4") is a file link.
				tok_link, tok_url, tok_col := is_link, link_url, col
				// A web address in a sent message, without the punctuation around it (web_links.odin).
				la, lb, is_web := 0, len(tok), false
				if g_words_cmds && !is_link && !is_ws && !pill {
					if a, b, ok := web_link_in_word(tok); ok {
						la, lb, is_web = a, b, true
						tok_link, tok_url, tok_col = true, tok[a:b], theme_tok(th, .Link)
					}
				}
				if !tok_link && !is_ws && (wi != nil || g_words_rest) && !is_code && !pill && len(tok) > 3 {
					if u := file_ref_url(tok, false); len(u) > 0 {
						tok_link, tok_url = true, u
						tok_col = typeset ? th.text : theme_tok(th, .Link)
					}
				}
				// Spaces draw nothing; at a line's right edge an ellipsized space would draw a stray dot.
				link_x, link_w := cx, min(tw, avail)
				if is_web && tw <= avail + 2.0 && (la > 0 || lb < len(tok)) {
					x0, x1 := measure_text(tok[:la], fpt, fstyle), measure_text(tok[:lb], fpt, fstyle)
					link_x, link_w = cx + x0, x1 - x0
					words_draw_tok_fit(dl, tok[:la], x0, cx, tr_r.y, avail + 2.0, tr_r.h, fpt, col, fstyle)
					words_draw_tok_fit(dl, tok[la:lb], link_w, link_x, tr_r.y, avail + 2.0 - x0, tr_r.h, fpt, tok_col, fstyle)
					words_draw_tok_fit(dl, tok[lb:], tw - x1, cx + x1, tr_r.y, avail + 2.0 - x1, tr_r.h, fpt, col, fstyle)
				} else if !is_ws && !pill {
					words_draw_tok_fit(dl, tok, tw, cx, tr_r.y, avail + 2.0, tr_r.h, fpt, tok_col, fstyle)
				}
				if tok_link {
					u_alpha: f32 = typeset ? 0.35 : 0.48
					u_y := typeset ? (cy + line_h - 2.0) : (cy + line_h - 3.0)
					draw_rect(dl, Rect{link_x, u_y, link_w, 1.0}, Color{tok_col.r, tok_col.g, tok_col.b, u_alpha})
					words_record_link(wi, is_web ? Rect{link_x, cy, link_w, line_h} : tr_r, tok_url)
				}
				if is_strike {
					s_y := typeset ? (cy + line_h * 0.56) : (cy + line_h * 0.52)
					draw_rect(dl, Rect{cx, s_y, min(tw, avail), 1.0}, typeset ? base_col : th.text_muted)
				}
				if wi != nil do wi.cur_start = run_start
				words_record_run(wi, tr_r, tok, tok_pt, tok_style)
			}
			cx += tw
			if !is_ws do used_w = max(used_w, cx - x)
			run_start = .Same
		}
	}

	flush_sel_slot(dl, sel_slot, line_has_sel, line_sel_x0, line_sel_x1, cy, line_h, sel_col)
	if out_end_x != nil do out_end_x^ = cx

	return f32(line_count) * line_h
}

// Where a table cell line's text starts: a list item's text sits right of its marker's gutter, a
// nested one a level further in.
WORDS_CELL_GUTTER :: f32(20.0)
WORDS_CELL_LEVEL :: f32(16.0)

words_cell_indent :: proc(item: u8, gutter: f32) -> f32 {
	return item <= 1 ? 0 : gutter + f32(item - 2) * WORDS_CELL_LEVEL
}

// A cell's marker gutter: wider than usual when a number needs it ("100.").
words_cell_gutter :: proc(spans: []Words_Span, size_pt: f32) -> f32 {
	top: i16 = 0
	for sp in spans do if sp.item > 0 do top = max(top, sp.mark)
	if top < 10 do return WORDS_CELL_GUTTER
	nb: [16]u8
	return max(WORDS_CELL_GUTTER, math.ceil(measure_text(fmt.bprintf(nb[:], "%d.", top), size_pt - 0.5, .Regular)) + 2.0)
}

// A table cell's spans: one run of wrapped text, or, with a list in it (words_parse_cell_into),
// a line per item with its bullet or number in a gutter and its text wrapping under itself, as a
// list does in a reply. Markers are drawn, not recorded: a copy gives the items' text a line each.
words_layout_or_draw_cell :: proc(
	dl: ^Draw_List, // nil = measure only
	spans: []Words_Span,
	x, y, w: f32,
	size_pt, line_h: f32,
	style: Font_Style,
	col: Color,
	th: ^Theme,
	wi: ^Words_Interact,
	sel: ^Words_Selection,
	rtl, align_right: bool,
) -> f32 {
	has_items := false
	for sp in spans do if sp.item > 0 {
		has_items = true
		break
	}
	if !has_items do return words_layout_or_draw_spans(dl, spans, x, y, w, size_pt, line_h, style, col, th, wi, sel, nil, false, 0, rtl, align_right)
	gutter := words_cell_gutter(spans, size_pt)
	cy := y
	i := 0
	for i < len(spans) {
		head := spans[i]
		j := head.item > 0 ? i + 1 : i
		k := j
		for k < len(spans) && spans[k].item == 0 do k += 1
		body := spans[j:k]
		i = k
		has_mark := head.item > 0 && head.mark != 0
		if len(body) == 0 && !has_mark do continue
		if cy > y do cy += 2.0
		ind := words_cell_indent(head.item, gutter)
		h: f32 = 0
		if len(body) > 0 do h = words_layout_or_draw_spans(dl, body, rtl ? x : x + ind, cy, max(20.0, w - ind), size_pt, line_h, style, col, th, wi, sel, nil, false, 0, rtl, align_right)
		if has_mark {
			h = max(h, line_h)
			if dl != nil {
				zx := rtl ? x + w - ind : x + ind - gutter
				if head.mark < 0 {
					draw_rect(dl, Rect{rtl ? zx + gutter - 10.5 : zx + 6.5, cy + line_h * 0.5 - 2.0, 4.0, 4.0}, th.text_muted, 2.0)
				} else {
					nb: [16]u8
					// Right to left, the period sits left of the digits, as in a reply's list.
					ns := rtl ? fmt.bprintf(nb[:], ".%d", head.mark) : fmt.bprintf(nb[:], "%d.", head.mark)
					npt := size_pt - 0.5
					nx := rtl ? zx + gutter - measure_text(ns, npt, .Regular) - 2.0 : zx
					draw_text_ellipsized(dl, ns, nx, Rect{zx, cy, gutter, line_h}, gutter, npt, th.text_muted, .Regular)
				}
			}
		}
		cy += h
	}
	return cy - y
}

// A code block: header with its language and Copy, then the rows (words_code.odin).
draw_words_code_block :: proc(
	dl: ^Draw_List,
	r: Rect,
	lang: string,
	lines: []string,
	open_stream: bool,
	copied: bool,
	copy_lbl, copied_lbl: string,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	code_pt: f32 = 12.0,
	wi: ^Words_Interact = nil,
	sel: ^Words_Selection = nil,
	nth: int = 0, // which block of the text: blocks that start alike scroll on their own
	wkey: u64 = 0, // code_wrap_key (words_code.odin); 0 = no Wrap
) -> (copy_btn_r: Rect) {
	b_th := blades_box_theme(th)
	th := &b_th
	draw_surface(dl, r, 2, 12.0, th, 0)
	old := clip_push(dl, r)
	defer dl.clip = old

	hdr_h: f32 = 34.0
	if theme_skin(th).chrome_material != .Flat {
		_ = skin_draw_chrome_backdrop(dl, Rect{r.x + 1.0, r.y + 1.0, max(0, r.w - 2.0), hdr_h - 1.0}, th)
	}
	draw_rect(dl, Rect{r.x, r.y + hdr_h, r.w, 1}, th.border)
	key := visual_block_key(lines)
	over := words_code_rows(dl, Rect{r.x, r.y + hdr_h + 10.0, r.w, max(0, r.h - hdr_h - 18.0)}, lang, lines, code_pt, code_pt + 6.0, th, mx, my, blocked, wi, sel, key ~ u64(nth) * 0x9E3779B97F4A7C15, wkey)

	lbl := copied || words_is_copied(wi, key, r.y + 5) ? copied_lbl : copy_lbl
	if len(lbl) > 0 { // no label: a read-only preview (composer quote)
		bw := max(56.0, measure_text(lbl, 11.5, .Regular) + 20.0)
		copy_btn_r = Rect{r.x + r.w - bw - 8, r.y + 5, bw, 24}
		hov := !blocked && rect_contains(copy_btn_r, mx, my)
		draw_ff_button(dl, copy_btn_r, lbl, .Ghost, th, .Compact, hov, false, false)
	}

	if wi != nil && copy_btn_r.w > 0 do words_record_copy(wi, copy_btn_r, strings.join(lines, "\n", context.temp_allocator), key)

	// Wrap, while the pointer is over a block with a line too long for it.
	lbl_w := max(0, r.w - 108)
	if wi != nil && copy_btn_r.w > 0 && wkey != 0 && over > 0.5 && !blocked && rect_contains(r, mx, my) {
		wl := tr(g_app.locale, .Wrap_Code)
		ww := max(52.0, measure_text(wl, 11.5, .Regular) + 18.0)
		wrap_r := Rect{copy_btn_r.x - ww - 4.0, r.y + 5.0, ww, 24.0}
		draw_ff_button(dl, wrap_r, wl, .Ghost, th, .Compact, rect_contains(wrap_r, mx, my), code_wrap_on(wkey), false)
		words_record_wrap(wi, wrap_r, wkey)
		lbl_w = max(0, lbl_w - ww - 4.0)
	}
	hdr_lbl := len(lang) > 0 ? lang : "code"
	if open_stream {
		hdr_lbl = fmt.tprintf("%s · streaming", hdr_lbl)
	}
	draw_text_ellipsized(dl, hdr_lbl, r.x + 14, Rect{r.x + 14, r.y, lbl_w, hdr_h}, lbl_w, 11.5, th.text_muted, .Mono)
	copy_sheen_card(dl, wi, r, 12.0, key, r.y + 5, th) // copy_sheen.odin
	return copy_btn_r
}

// Sent-bubble mode for words_layout_or_draw_whole (bubble_text.odin): line breaks are kept,
// and `used_w` gets the widest line so the bubble can hug short text. Code, tables, math,
// images and rules take the full width.
Words_Bubble :: struct {
	used_w:  f32,
	align_w: f32, // when > 0, RTL lines right-align to x + align_w (shrink-wrapped bubble width)
}

@(private = "file")
words_list_indent_px :: proc(list_indent: u8) -> f32 {
	if list_indent == 0 do return 0
	return 20.0 + f32(list_indent - 1) * 16.0
}

@(private = "file")
words_heading_metrics :: proc(level: u8) -> (pt, lh: f32) {
	switch level {
	case 1: return 18.5, 26.0
	case 2: return 16.0, 24.0
	case 3: return 14.5, 22.0
	case:   return 13.5, 21.0
	}
}

// Complete Metal measure + draw pass for a parsed Words_Doc!
words_layout_or_draw_whole :: proc(
	dl: ^Draw_List, // nil = measure only!
	raw_src: string,
	streaming: bool,
	x, start_y, w: f32,
	sm: Size_Metrics,
	th: ^Theme,
	copied: bool,
	copy_lbl, copied_lbl: string,
	mx, my: f32,
	blocked: bool,
	wi: ^Words_Interact = nil,
	sel: ^Words_Selection = nil,
	first := true, // false: a later piece of a longer text (words_segments.odin)
	bubble: ^Words_Bubble = nil,
	wide: Words_Wide = {}, // words_table_scroll.odin: room a table wider than `w` may take before it scrolls
	doc_rtl_override: i8 = -1, // -1: auto-detect from raw_src, 0: LTR, 1: RTL
	at := 0, // where raw_src starts in the whole text (words_segments.odin)
) -> f32 {
	if len(raw_src) == 0 do return 0
	// Zero-alloc fast path for single-line plain paragraphs (no newlines, no block/inline syntax).
	if strings.index_byte(raw_src, '\n') < 0 && strings.index_byte(raw_src, '\r') < 0 {
		trimmed := strings.trim_space(raw_src)
		if len(trimmed) == 0 do return 0
		if is_plain_single_para(trimmed) {
			doc_rtl := doc_rtl_override >= 0 ? (doc_rtl_override != 0) : words_doc_is_rtl(trimmed)
			sp := [1]Words_Span{{text = trimmed}}
			rtl := words_spans_is_rtl(sp[:], doc_rtl)
			uw: f32 = w
			bw_out: ^f32 = bubble != nil ? &uw : nil
			bub_align_w := bubble != nil ? bubble.align_w : f32(0)
			h := words_layout_or_draw_spans(dl, sp[:], x, start_y, w, sm.body_pt, 21.0, .Regular, th.text, th, wi, sel, bw_out, false, 0, rtl, rtl, bub_align_w)
			if bubble != nil do bubble.used_w = max(bubble.used_w, min(w, uw))
			return max(0, h + 10.0)
		}
	}
	doc := words_parse(raw_src, streaming, context.temp_allocator, bubble != nil)
	doc_rtl := doc_rtl_override >= 0 ? (doc_rtl_override != 0) : words_doc_is_rtl(raw_src)
	bub_align_w := bubble != nil ? bubble.align_w : f32(0)
	blk_cull := dl != nil && dl.clip.w > 0 && dl.clip.h > 0
	uw: f32 // widest line of the block just laid out
	bw_out: ^f32 = bubble != nil ? &uw : nil

	// Track continuous vertical blockquote bars per nesting depth (0..3) and flush each bar
	// as a single quad when its quote run ends — zero seams/alpha overlaps across inner blocks,
	// and clipped cleanly even when scrolled halfway down a tall blockquote.
	Bar_Run :: struct {
		active:    bool,
		x, y0, y1: f32,
	}
	bars: [4]Bar_Run
	flush_bar :: proc(dl: ^Draw_List, b: ^Bar_Run, col: Color) {
		if !b.active do return
		if dl != nil {
			draw_rect(dl, Rect{b.x, b.y0, 2.5, max(16.0, b.y1 - b.y0)}, col, 1.25)
		}
		b.active = false
	}

	outer_block: Words_Run_Block
	if wi != nil do outer_block = wi.cur_block
	defer if wi != nil do wi.cur_block = outer_block

	y := start_y
	for &blk, bi in doc.blocks {
		uw = w
		if dl != nil do words_run_block(wi, &blk, y, bi > 0 && doc.blocks[bi - 1].kind == .Thematic_Break)
		defer if bubble != nil do bubble.used_w = max(bubble.used_w, min(w, uw))

		q_depth := int(min(blk.quote_depth, 4))
		if blk.kind == .Blockquote && q_depth == 0 do q_depth = max(int(blk.level), 1)
		for d in 0 ..< 4 {
			if d >= q_depth || (blk.quote_cont & (u8(1) << u8(d))) == 0 {
				flush_bar(dl, &bars[d], th.border_strong)
			}
		}

		q_indent := f32(q_depth) * 14.0
		l_indent := words_list_indent_px(blk.list_indent)
		total_indent := q_indent + l_indent
		in_quote := q_depth > 0
		body_col := in_quote ? th.text_secondary : th.text

		// Direction of this block's container (used to place quote bar and container indent).
		blk_rtl := doc_rtl
		if blk.span_count > 0 {
			blk_rtl = words_spans_is_rtl(doc.spans[blk.span_start:blk.span_start + blk.span_count], doc_rtl)
		} else if blk.kind == .Details {
			blk_rtl = words_text_is_rtl(blk.lang, doc_rtl)
		}
		// Multi-block quotes keep the bar on one consistent side across all children.
		q_rtl := (blk.quote_cont != 0) ? doc_rtl : blk_rtl
		if q_depth > 0 && bi + 1 < len(doc.blocks) && (doc.blocks[bi + 1].quote_cont & 1) != 0 {
			q_rtl = doc_rtl
		}

		bx := q_rtl ? x : (x + total_indent)
		bw := max(40.0, w - total_indent)
		b_align := bub_align_w > 0 ? max(40.0, bub_align_w - total_indent) : f32(0)

		y_content_start := y
		y_content_end := y

		switch blk.kind {
		case .Paragraph:
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			rtl := words_spans_is_rtl(spans, doc_rtl)
			h := words_layout_or_draw_spans(dl, spans, bx, y, bw, sm.body_pt, 21.0, .Regular, body_col, th, wi, sel, bw_out, false, 0, rtl, rtl, b_align)
			if bw_out != nil do uw += total_indent
			y_content_end = y + h
			y += h + 10.0

		case .Heading:
			if bi > 0 || !first do y += 6.0
			y_content_start = y
			h_pt, h_lh := words_heading_metrics(blk.level)
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			rtl := words_spans_is_rtl(spans, doc_rtl)
			h := words_layout_or_draw_spans(dl, spans, bx, y, bw, h_pt, h_lh, .Semibold, body_col, th, wi, sel, bw_out, false, 0, rtl, rtl, b_align)
			if bw_out != nil do uw += total_indent
			y_content_end = y + h
			y += h + 8.0

		case .Code_Fence:
			clines := doc.code_lines[blk.line_start:blk.line_start + blk.line_count]
			cpt: f32 = sm.code_pt > 0 ? sm.code_pt : 12.0 // 0 = default size
			clh := cpt + 6.0
			wkey := code_wrap_key(at + blk.at)
			cb_h := 34.0 + 18.0 + f32(max(1, code_block_rows(wkey, clines, cpt, bw))) * clh
			if dl != nil && (!blk_cull || (y + cb_h >= dl.clip.y - 4.0 && y <= dl.clip.y + dl.clip.h + 4.0)) {
				run0 := wi != nil ? wi.run_count : 0
				draw_words_code_block(dl, Rect{bx, y, bw, cb_h}, blk.lang, clines, blk.fence_open, copied, copy_lbl, copied_lbl, th, mx, my, blocked, cpt, wi, sel, bi, wkey)
				if wi != nil do words_record_whole(wi, Rect{bx, y, bw, cb_h}, run0, at + blk.at, true, cgo_begins(clines))
			}
			y_content_end = y + cb_h
			y += cb_h + 12.0

		case .Visual:
			clines := doc.code_lines[blk.line_start:blk.line_start + blk.line_count]
			run0 := wi != nil ? wi.run_count : 0
			v_wide := (in_quote || blk.list_indent > 0) ? Words_Wide{left = bx, right = wide.right} : wide
			v_opens := (first && bi == 0) || in_quote || blk.list_indent > 0
			b_th := blades_box_theme(th)
			vh := visual_layout_or_draw(dl, clines, blk.fence_open, bx, y, bw, sm, &b_th, copied, copy_lbl, copied_lbl, mx, my, blocked, wi, sel, v_wide, v_opens)
			if dl != nil && wi != nil && wi.run_count > run0 do words_record_whole(wi, Rect{bx, y, bw, vh - 12.0}, run0, at + blk.at, false, "")
			y_content_end = y + vh
			y += vh

		case .Mermaid:
			clines := doc.code_lines[blk.line_start:blk.line_start + blk.line_count]
			b_th := blades_box_theme(th)
			mh := mermaid_layout_or_draw(dl, clines, blk.fence_open, bx, y, bw, sm, &b_th, copied, copy_lbl, copied_lbl, mx, my, blocked, wi)
			y_content_end = y + mh
			y += mh

		case .Details:
			det_lines := [2]string{blk.lang, blk.url}
			dkey := visual_block_key(det_lines[:]) ~ 0x44455441494C53
			toggled := visual_show_source_get(dkey)
			is_open := blk.fence_open ? !toggled : toggled
			det_rtl := words_text_is_rtl(blk.lang, doc_rtl)
			hdr_h: f32 = 28.0
			cap_pt := max(12.0, sm.body_pt - 1.0)
			if dl != nil {
				hr := Rect{bx, y, bw, hdr_h}
				hov := !blocked && rect_contains(hr, mx, my)
				if hov do draw_rect(dl, hr, th.hover_fill, 6.0)
				if det_rtl {
					draw_ui_icon(dl, is_open ? .Chevron_Down : .Chevron_Left, bx + bw - 8.0, y + hdr_h * 0.5, 11.0, hov ? th.text : th.text_muted)
					det_sp := [1]Words_Span{{text = blk.lang}}
					lbl_w := max(40.0, bw - 26.0)
					_ = words_layout_or_draw_spans(dl, det_sp[:], bx + 4.0, y + (hdr_h - 20.0) * 0.5, lbl_w, cap_pt, 20.0, .Medium, hov || is_open ? th.text : th.text_secondary, th, nil, nil, nil, false, 0, true, true, lbl_w)
				} else {
					draw_ui_icon(dl, is_open ? .Chevron_Down : .Chevron_Right, bx + 8.0, y + hdr_h * 0.5, 11.0, hov ? th.text : th.text_muted)
					draw_text_ellipsized(dl, blk.lang, bx + 22.0, Rect{bx + 22.0, y, max(40.0, bw - 26.0), hdr_h}, max(40.0, bw - 26.0), cap_pt, hov || is_open ? th.text : th.text_secondary, .Medium)
				}
				visual_record_toggle_hit(dl, hr, dkey)
			}
			y += hdr_h + 2.0
			if is_open && len(blk.url) > 0 {
				body_x := det_rtl ? bx : (bx + 16.0)
				body_w := max(80.0, bw - 16.0)
				by0 := y
				outer := g_code_wrap_text // the body is a text of its own: its code blocks get their own Wrap (words_code.odin)
				if outer != 0 do g_code_wrap_text = (outer ~ u64(at + blk.at + 1) * 0xC2B2AE3D27D4EB4F) | 1
				bh := words_layout_or_draw_metal(dl, blk.url, false, body_x, y + 4.0, body_w, sm, th, copied, copy_lbl, copied_lbl, mx, my, blocked, wi, sel, wide)
				g_code_wrap_text = outer
				if dl != nil {
					bar_x := det_rtl ? (bx + bw - 8.0) : (bx + 6.0)
					draw_rect(dl, Rect{bar_x, by0 + 2.0, 2.0, max(12.0, bh)}, th.border, 1.0)
				}
				y_content_end = y + bh + 4.0
				y += bh + 8.0
			} else {
				y_content_end = y
				y += 4.0
			}

		case .Math_Block:
			mpt: f32 = 18.5
			mw, masc, mdesc, mroot := words_math_measure(blk.url, mpt)
			box_h := max(58.0, masc + mdesc + 32.0)
			if dl != nil {
				mr := Rect{bx, y, bw, box_h}
				b_th := blades_box_theme(th)
				draw_surface(dl, mr, 2, 12.0, &b_th, 0)
				old := clip_push(dl, mr)
				// Center the 2D rendered LaTeX equation cleanly inside the card!
				mx_draw := bx + max(16.0, (bw - mw) * 0.5)
				base_y := y + (box_h - (masc + mdesc)) * 0.5 + masc
				math_draw_node(dl, mroot, mx_draw, base_y, mpt, b_th.text)
				// Subtle Copy LaTeX button in top-right corner
				mkey := visual_block_key({blk.url})
				lbl := copied || words_is_copied(wi, mkey, y + 6.0) ? copied_lbl : copy_lbl
				btn_w := max(48.0, measure_text(lbl, 11.0, .Regular) + 16.0)
				cbtn := Rect{bx + bw - btn_w - 8.0, y + 6.0, btn_w, 22.0}
				hov := !blocked && rect_contains(cbtn, mx, my)
				draw_ff_button(dl, cbtn, lbl, .Ghost, &b_th, .Compact, hov, false, false)
				words_record_copy(wi, cbtn, blk.url, mkey)
				words_record_run(wi, Rect{mx_draw, y + 10.0, mw, box_h - 20.0}, blk.url, 13.0, .Regular)
				copy_sheen_card(dl, wi, mr, 12.0, mkey, y + 6.0, &b_th) // copy_sheen.odin
				dl.clip = old
			}
			y_content_end = y + box_h
			y += box_h + 12.0

		case .Image:
			if cua_rec_is_url(blk.url) {
				ch := cua_rec_draw_inline_card(dl, blk.url, blk.lang, bx, y, bw, th, wi, mx, my, blocked)
				y_content_end = y + ch
				y += ch
			} else if path, found := media_path(blk.url); found && audio_is(blk.url) && !media_is_web(path) {
				if ar := (Rect{bx, y, min(bw, AUD_MAX_W), AUD_CARD_H}); dl != nil {
					audio_card_draw(dl, ar, path, len(blk.lang) > 0 ? blk.lang : audio_name(path), th, blocked ? -1e6 : mx, blocked ? -1e6 : my) // audio_player.odin
					words_record_link(wi, ar, path) // for the other clicks; outside a chat, all of them
				}
				y_content_end = y + AUD_CARD_H
				y += AUD_CARD_H + 12.0
			} else {
				nat_w, nat_h, u0, v0, u1, v1: f32
				st: i32 = -1
				path, found := media_path(blk.url) // media_paths.odin
				audio := audio_is(blk.url)
				if found && !audio do st = diri_os_image_slot(strings.clone_to_cstring(path, context.temp_allocator), &nat_w, &nat_h, &u0, &v0, &u1, &v1)
				if st != 1 && !audio do g_words_img_waits += 1
				alt_lbl := len(blk.lang) > 0 ? blk.lang : blk.url
				video := media_is_video(blk.url)
				if video && st == 0 do nat_w, nat_h = 1920, 1080 // its place, until the first frame is read
				if nat_w > 0 && nat_h > 0 && (st == 1 || video) {
					dw, dh := media_fit(nat_w, nat_h, bw)
					ir := Rect{bx, y, dw, dh}
					if dl != nil && video {
						uv := [4]f32{u0, v0, u1, v1}
						plays := ivid_draw(dl, ir, path, code_wrap_key(at + blk.at), st == 1 ? &uv : nil, th, blocked ? -1e6 : mx, blocked ? -1e6 : my) // inline_video.odin
						if !plays do _ = zoom_reply_thumb(dl, wi, ir, path, at + blk.at, video = true)
						words_record_link(wi, ir, path, image = !plays) // for the other clicks; where it can't play in place (Files), all of them
					} else if dl != nil {
						// Keep the link for right and middle clicks.
						if !zoom_reply_thumb(dl, wi, ir, path, at + blk.at) {
							draw_image_rect(dl, ir, u0, v0, u1, v1, 10.0, th.border, 1.0, 1.0)
							if in_view := rect_intersect(ir, g_media.vp); in_view.w > 0 && in_view.h > 0 do media_gif_step(path)
						}
						words_record_link(wi, ir, path, image = true)
					}
					if dl != nil {
						if len(blk.lang) > 0 {
							draw_text_ellipsized(dl, blk.lang, bx, Rect{bx, y + dh + 4.0, bw, 16.0}, bw, 11.5, th.text_muted, .Regular)
						}
					}
					y_content_end = y + dh + (len(blk.lang) > 0 ? 20.0 : 0.0)
					y += dh + (len(blk.lang) > 0 ? 28.0 : 12.0)
				} else {
					card_h: f32 = 42.0
					cr := Rect{bx, y, bw, card_h}
					if dl != nil {
						b_th := blades_box_theme(th)
						draw_surface(dl, cr, 2, 10.0, &b_th, 0)
						lcol := theme_tok(&b_th, .Link)
						tag := (st == 0) ? "Loading image…" : video ? "Video ↗" : audio ? "Audio ↗" : "Image ↗"
						draw_text_ellipsized(dl, tag, bx + 12.0, cr, 104.0, 11.5, (st == 0) ? b_th.text_muted : lcol, .Medium)
						draw_text_ellipsized(dl, alt_lbl, bx + 114.0, cr, max(40.0, bw - 126.0), 12.0, b_th.text_secondary, .Regular)
						// A browser recording can still be dragged when there is no poster.
						if video && found && path_abs(path) do _ = zoom_reply_thumb(dl, wi, cr, path, at + blk.at, video = true)
						words_record_link(wi, cr, blk.url)
					}
					y_content_end = y + card_h
					y += card_h + 10.0
				}
			}

		case .Footnote_Def:
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			rtl := words_spans_is_rtl(spans, doc_rtl)
			fx := rtl ? bx : (bx + 22.0)
			fw := max(40.0, bw - 22.0)
			if dl != nil {
				fr := Rect{rtl ? (bx + bw - 16.0) : bx, y + 3.0, 16.0, 15.0}
				draw_rect(dl, fr, th.hover_fill, 7.5, th.border, 1.0)
				draw_text_center(dl, blk.lang, fr, 10.0, th.text_muted, .Medium)
			}
			h := words_layout_or_draw_spans(dl, spans, fx, y, fw, sm.body_pt - 1.0, 19.0, .Regular, th.text_muted, th, wi, sel, nil, false, 0, rtl, rtl)
			y_content_end = y + h
			y += h + 6.0

		case .Thematic_Break:
			if dl != nil {
				draw_rect(dl, Rect{bx, y + 7.0, bw, 1.0}, th.border)
			}
			y_content_end = y + 16.0
			y += 16.0

		case .Blockquote:
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			rtl := words_spans_is_rtl(spans, doc_rtl)
			h := words_layout_or_draw_spans(dl, spans, bx, y, bw, sm.body_pt, 21.0, .Regular, th.text_secondary, th, wi, sel, bw_out, false, 0, rtl, rtl, b_align)
			if bw_out != nil do uw += total_indent
			y_content_end = y + h
			y += h + 10.0

		case .List_Item:
			indent := f32(blk.level) * 16.0
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			rtl := words_spans_is_rtl(spans, doc_rtl)
			marker_w: f32 = 20.0
			nb: [16]u8
			ns := ""
			if blk.ordered && blk.task_state < 0 {
				ns = rtl ? fmt.bprintf(nb[:], ".%d", blk.order_num) : fmt.bprintf(nb[:], "%d.", blk.order_num)
				if blk.order_num >= 10 {
					marker_w = max(20.0, math.ceil(measure_text(ns, sm.body_pt - 0.5, .Regular)) + 6.0)
				}
			}
			li_gutter := indent + marker_w
			lx := rtl ? bx : (bx + li_gutter)
			lw := max(40.0, bw - li_gutter)
			li_align := b_align > 0 ? max(40.0, b_align - li_gutter) : f32(0)
			item_pt := sm.body_pt
			item_lh: f32 = 21.0
			item_style := Font_Style.Regular
			if blk.item_heading > 0 {
				item_pt, item_lh = words_heading_metrics(blk.item_heading)
				item_style = .Semibold
			}
			if dl != nil {
				li_right := (b_align > 0 ? (bx + min(bw, b_align)) : (bx + bw)) - indent
				if blk.task_state >= 0 {
					cr := Rect{rtl ? (li_right - 15.0) : (bx + indent + 2.0), y + (item_lh - 13.0) * 0.5 - 0.5, 13.0, 13.0}
					if blk.task_state == 1 {
						draw_rect(dl, cr, th.primary_bg, 4.0)
						draw_check_icon(dl, cr.x + 6.5, cr.y + 6.5, th.primary_fg)
					} else {
						draw_rect(dl, cr, Color{0, 0, 0, 0}, 4.0, th.border_strong, 1.2)
					}
				} else if blk.ordered {
					if rtl {
						nw := measure_text(ns, sm.body_pt - 0.5, .Regular)
						nx := max(bx + lw, li_right - nw)
						draw_text_ellipsized(dl, ns, nx, Rect{li_right - (marker_w - 2.0), y, marker_w - 2.0, item_lh}, marker_w - 2.0, sm.body_pt - 0.5, th.text_muted, .Regular)
					} else {
						draw_text_ellipsized(dl, ns, bx + indent, Rect{bx + indent, y, marker_w - 2.0, item_lh}, marker_w - 2.0, sm.body_pt - 0.5, th.text_muted, .Regular)
					}
				} else {
					dot_x := rtl ? (li_right - 10.5) : (bx + indent + 6.5)
					draw_rect(dl, Rect{dot_x, y + (item_lh - 4.0) * 0.5, 4.0, 4.0}, th.text_muted, 2.0)
				}
			}
			h := words_layout_or_draw_spans(dl, spans, lx, y, lw, item_pt, item_lh, item_style, body_col, th, wi, sel, bw_out, false, 0, rtl, rtl, li_align)
			if len(spans) == 0 do h = item_lh // its number/checkbox is there, its words are still coming or empty
			if bw_out != nil do uw += total_indent + li_gutter
			y_content_end = y + h
			next_is_list := (bi + 1 < len(doc.blocks) && doc.blocks[bi + 1].kind == .List_Item && doc.blocks[bi + 1].quote_depth == blk.quote_depth)
			y += h + (next_is_list ? 4.0 : 10.0)

		case .Table:
			cols := max(1, blk.table_cols)
			rows := max(1, blk.table_rows)
			cell_pt := sm.body_pt - 0.5
			cell_lh := max(19.0, cell_pt + 6.0)
			pad_x: f32 = 12.0
			pad_y: f32 = 8.0

			// 1. Column widths come from the content alone: each column asks for its longest line,
			// capped so a long description wraps instead of running on. A table that fits the
			// column stretches to fill it; a wider one keeps those widths and may reach past the
			// column (into `wide`) and then scroll sideways. Its height never depends on how
			// much room it gets, so measured and drawn heights stay equal.
			col_ws := make([]f32, cols, context.temp_allocator)
			col_xs := make([]f32, cols, context.temp_allocator)
			total_w: f32 = 0.0
			{
				cap_w := clamp(bw * 0.5, 220.0, 340.0)
				for c_i in 0 ..< cols {
					max_cw: f32 = 48.0
					for r_i in 0 ..< rows {
						ci := blk.cell_start + r_i * cols + c_i
						st := (r_i == 0) ? Font_Style.Semibold : Font_Style.Regular
						cw_est: f32 = 0.0
						if ci < len(doc.table_cell_spans) {
							sr := doc.table_cell_spans[ci]
							csp := doc.spans[sr.start:sr.start + sr.count]
							// The longest line: a list item or a break starts a new one.
							line_w, ind: f32
							gutter := words_cell_gutter(csp, cell_pt)
							for sp in csp {
								if sp.item > 0 || sp.text == "\n" {
									if sp.item > 0 do ind = words_cell_indent(sp.item, gutter)
									cw_est = max(cw_est, line_w)
									line_w = ind
									continue
								}
								fnt := words_span_font(sp.flags, st)
								pt := (.Code in sp.flags) ? max(10.5, cell_pt - 0.8) : cell_pt
								line_w += measure_text(sp.text, pt, fnt) + ((.Code in sp.flags) ? 10.0 : 0.0)
							}
							cw_est = max(cw_est, line_w)
						} else if ci < len(doc.table_cells) {
							cw_est = measure_text(doc.table_cells[ci], cell_pt, st)
						}
						max_cw = max(max_cw, min(math.ceil(cw_est) + pad_x * 2.0 + 2.0, cap_w))
					}
					col_ws[c_i] = max_cw
					total_w += max_cw
				}
				if total_w < bw {
					scale := bw / total_w
					for &cw in col_ws do cw *= scale
					total_w = bw
				}
			}
			tbl_wide := (in_quote || blk.list_indent > 0) ? Words_Wide{left = bx, right = wide.right} : wide
			tbl_opens := (first && bi == 0) || in_quote || blk.list_indent > 0
			tbl_x, vis_w := words_table_place(bx, bw, total_w, tbl_wide, tbl_opens)
			over := max(0, total_w - vis_w)
			tbl_key: u64 = 0
			scroll_x: f32 = 0.0
			if over > 0.5 {
				tbl_key = words_table_key(&doc, &blk)
				scroll_x = clamp(words_table_scroll_get(tbl_key), 0, over)
			}
			tbl_rtl := false
			{
				tbl_rtl_n, tbl_ltr_n := 0, 0
				for r_i in 0 ..< rows {
					for c_i in 0 ..< cols {
						ci := blk.cell_start + r_i * cols + c_i
						if ci < len(doc.table_cell_spans) {
							sr := doc.table_cell_spans[ci]
							csp := doc.spans[sr.start:sr.start + sr.count]
							for sp in csp {
								if (.Code in sp.flags) || (.Kbd in sp.flags) || (.Math in sp.flags) || (.Footnote in sp.flags) do continue
								for ch in sp.text {
									k := bidi_rune_kind(ch)
									if k == .RTL do tbl_rtl_n += 1
									else if k == .LTR do tbl_ltr_n += 1
								}
							}
						}
					}
				}
				if tbl_rtl_n > 0 {
					tbl_rtl = tbl_rtl_n >= tbl_ltr_n
				} else if tbl_ltr_n == 0 {
					tbl_rtl = doc_rtl
				}
			}
			{
				if tbl_rtl {
					cur_x := tbl_x + vis_w + scroll_x
					for c_i in 0 ..< cols {
						cur_x -= col_ws[c_i]
						col_xs[c_i] = cur_x
					}
				} else {
					cur_x := tbl_x - scroll_x
					for c_i in 0 ..< cols {
						col_xs[c_i] = cur_x
						cur_x += col_ws[c_i]
					}
				}
			}

			// 2. Measure true wrapped multi-line height for every row (full inline Markdown!)
			row_hs := make([]f32, rows, context.temp_allocator)
			tbl_h: f32 = 2.0
			for r_i in 0 ..< rows {
				max_rh := cell_lh
				st := (r_i == 0) ? Font_Style.Semibold : Font_Style.Regular
				cl := (r_i == 0) ? body_col : th.text_secondary
				for c_i in 0 ..< cols {
					ci := blk.cell_start + r_i * cols + c_i
					inner_w := max(20.0, col_ws[c_i] - pad_x * 2.0)
					ch: f32 = cell_lh
					if ci < len(doc.table_cell_spans) {
						sr := doc.table_cell_spans[ci]
						if sr.count > 0 {
							csp := doc.spans[sr.start:sr.start + sr.count]
							cell_rtl := words_spans_is_rtl(csp, tbl_rtl)
							ch = words_layout_or_draw_cell(nil, csp, col_xs[c_i] + pad_x, 0, inner_w, cell_pt, cell_lh, st, cl, th, nil, nil, cell_rtl, tbl_rtl || cell_rtl)
						}
					}
					if ch > max_rh do max_rh = ch
				}
				rh := max(32.0, max_rh + pad_y * 2.0)
				row_hs[r_i] = rh
				tbl_h += rh
			}

			// 3. Draw rounded table surface, header tint, crisp grid hairlines, and rich inline spans!
			if dl != nil {
				t_th := blades_box_theme(th)
				tth := &t_th
				tr := Rect{tbl_x, y, vis_w, tbl_h}
				run0 := wi != nil ? wi.run_count : 0
				defer if wi != nil && wi.run_count > run0 do words_record_whole(wi, tr, run0, at + blk.at, false, cgo_begins(doc.table_cells[blk.cell_start:min(len(doc.table_cells), blk.cell_start + rows * cols)]))
				if skin_is_blades(tth) {
					draw_surface(dl, tr, 2, 10.0, tth, 0)
				} else {
					draw_rect(dl, tr, surface_color(tth, 2), 10.0)
				}
				inner_tr := rect_inset(tr, 1.0)
				old := clip_push(dl, inner_tr)
				// Links and selectable text scrolled out of the table can't be hit.
				old_vp: Rect
				if wi != nil {
					old_vp = wi.clip_vp
					if old_vp.w > 0 && old_vp.h > 0 do wi.clip_vp = rect_intersect(old_vp, inner_tr)
				}
				if hdr_h := max(0, row_hs[0] - 1.0); hdr_h > 0 {
					hdr_old := clip_push(dl, Rect{inner_tr.x, inner_tr.y, inner_tr.w, hdr_h})
					hdr_tint := skin_is_blades(tth) ? Color{0x2D / 255.0, 0x6B / 255.0, 0x24 / 255.0, 0.16} : tth.hover_fill
					draw_rect(dl, Rect{inner_tr.x, inner_tr.y, inner_tr.w, hdr_h + 10.0}, hdr_tint, 9.0)
					dl.clip = hdr_old
				}
				// Vertical column dividers spanning full table height
				if tbl_rtl {
					for c_i in 0 ..< cols - 1 {
						draw_rect(dl, Rect{col_xs[c_i], y, 1.0, tbl_h}, tth.border)
					}
				} else {
					for c_i in 1 ..< cols {
						draw_rect(dl, Rect{col_xs[c_i], y, 1.0, tbl_h}, tth.border)
					}
				}
				scroll_off := wi != nil ? wi.scroll_off : 0
				if wi != nil && over > 0.5 do _, _, _, _, wi.keep_hidden = words_selection_bounds(sel)
				ry := y
				for r_i in 0 ..< rows {
					rh := row_hs[r_i]
					if r_i > 0 {
						draw_rect(dl, Rect{tbl_x, ry, vis_w, 1.0}, tth.border)
					}
					st := (r_i == 0) ? Font_Style.Semibold : Font_Style.Regular
					cl := (r_i == 0) ? tth.text : tth.text_secondary
					row_y0 := ry + scroll_off
					row_y1 := (r_i == rows - 1 ? y + tbl_h : ry + rh) + scroll_off
					for c_i in 0 ..< cols {
						out := col_xs[c_i] >= tbl_x + vis_w || col_xs[c_i] + col_ws[c_i] <= tbl_x // scrolled out
						if out && (wi == nil || !wi.keep_hidden) do continue
						ci := blk.cell_start + r_i * cols + c_i
						inner_x := col_xs[c_i] + pad_x
						inner_w := max(20.0, col_ws[c_i] - pad_x * 2.0)
						if ci < len(doc.table_cell_spans) {
							sr := doc.table_cell_spans[ci]
							if sr.count > 0 {
								csp := doc.spans[sr.start:sr.start + sr.count]
								cell_rtl := words_spans_is_rtl(csp, tbl_rtl)
								is_left_edge := tbl_rtl ? (c_i == cols - 1) : (c_i == 0)
								is_right_edge := tbl_rtl ? (c_i == 0) : (c_i == cols - 1)
								cell_box := Words_Cell_Box{
									x0 = is_left_edge ? -1e9 : col_xs[c_i],
									x1 = is_right_edge ? 1e9 : col_xs[c_i] + col_ws[c_i],
									y0 = row_y0,
									y1 = row_y1,
								}
								cell_sel: Words_Selection
								cell_sel_ptr: ^Words_Selection = nil
								if sel != nil {
									if cs, ok := words_cell_selection(cell_box, tbl_rtl, sel); ok {
										cell_sel = cs
										cell_sel_ptr = &cell_sel
									}
								}
								if wi != nil {
									wi.cur_cell = cell_box
									wi.cur_cell_rtl = tbl_rtl
									wi.cur_col = c_i
									wi.cur_align = blk.align_start + c_i < len(doc.table_aligns) ? doc.table_aligns[blk.align_start + c_i] : .Left
								}
								_ = words_layout_or_draw_cell(dl, csp, inner_x, ry + pad_y, inner_w, cell_pt, cell_lh, st, cl, tth, wi, cell_sel_ptr, cell_rtl, tbl_rtl || cell_rtl)
							}
						}
					}
					ry += rh
				}
				if wi != nil {
					wi.cur_cell = {}
					wi.cur_cell_rtl = false
					wi.cur_col = 0
					wi.cur_align = .Left
					wi.keep_hidden = false
					wi.clip_vp = old_vp
				}
				dl.clip = old
				if !skin_is_blades(tth) do draw_rect(dl, tr, Color{0, 0, 0, 0}, 10.0, tth.border, 1.0)
				if over > 0.5 {
					// Sideways wheel target, and where the table sits in its own width while the pointer is on it.
					hit_r := wi != nil && old_vp.w > 0 && old_vp.h > 0 ? rect_intersect(tr, old_vp) : tr
					words_table_record_hit(dl, hit_r, tbl_key, over, sel != nil && !tbl_rtl)
					if !blocked && rect_contains(hit_r, mx, my) {
						words_table_thumb(dl, tr, tbl_rtl ? over - scroll_x : scroll_x, over, tth)
					}
				}
			}
			y_content_end = y + tbl_h
			y += tbl_h + 12.0
		}

		if q_depth > 0 {
			q_bar_ind := words_list_indent_px(blk.quote_bar_indent)
			q_right := (bub_align_w > 0 ? (x + min(w, bub_align_w)) : (x + w)) - q_bar_ind
			for d in 0 ..< q_depth {
				bar_x := q_rtl ? (q_right - 4.5 - f32(d) * 14.0) : (x + q_bar_ind + 2.0 + f32(d) * 14.0)
				if bars[d].active && abs(bars[d].x - bar_x) > 0.5 {
					flush_bar(dl, &bars[d], th.border_strong)
				}
				if !bars[d].active {
					bars[d] = Bar_Run{
						active = true,
						x      = bar_x,
						y0     = y_content_start + 2.0,
						y1     = y_content_end - 2.0,
					}
				} else {
					bars[d].y1 = max(bars[d].y1, y_content_end - 2.0)
				}
			}
		}
	}

	for d in 0 ..< 4 {
		flush_bar(dl, &bars[d], th.border_strong)
	}

	return max(0, y - start_y)
}

// ── Native TUI ANSI Backend (port of ansi.wat) ───────────────────────────────

words_spans_to_ansi :: proc(spans: []Words_Span, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for sp in spans {
		txt := sp.text
		if txt == "\n" {
			strings.write_byte(&sb, ' ')
			continue
		}
		if .Code in sp.flags {
			strings.write_string(&sb, "\x1b[36m")
			strings.write_string(&sb, txt)
			strings.write_string(&sb, "\x1b[0m")
		} else {
			styled := false
			if .Bold in sp.flags { strings.write_string(&sb, "\x1b[1m"); styled = true }
			if .Italic in sp.flags { strings.write_string(&sb, "\x1b[3m"); styled = true }
			if .Strike in sp.flags { strings.write_string(&sb, "\x1b[9m"); styled = true }
			if .Link in sp.flags { strings.write_string(&sb, "\x1b[4;34m"); styled = true }
			strings.write_string(&sb, txt)
			if styled do strings.write_string(&sb, "\x1b[0m")
		}
	}
	return strings.to_string(sb)
}

words_append_ansi_lines :: proc(raw_src: string, streaming: bool, max_cols: int, out_lines: ^[dynamic]string, allocator := context.temp_allocator) {
	doc := words_parse(raw_src, streaming, allocator)
	for &blk in doc.blocks {
		q_depth := int(blk.quote_depth)
		if blk.kind == .Blockquote && q_depth == 0 do q_depth = max(int(blk.level), 1)
		pfx_sb: strings.Builder
		strings.builder_init(&pfx_sb, allocator)
		strings.write_string(&pfx_sb, "  ")
		for _ in 0 ..< int(blk.quote_bar_indent) do strings.write_string(&pfx_sb, "  ")
		for _ in 0 ..< q_depth do strings.write_string(&pfx_sb, "\x1b[2m│\x1b[0m ")
		extra_list := int(blk.list_indent) - int(blk.quote_bar_indent)
		for _ in 0 ..< max(0, extra_list) do strings.write_string(&pfx_sb, "  ")
		lead := strings.to_string(pfx_sb)

		switch blk.kind {
		case .Paragraph, .Blockquote:
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			append(out_lines, fmt.tprintf("%s%s", lead, words_spans_to_ansi(spans, allocator)))
		case .Heading:
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			append(out_lines, fmt.tprintf("%s\x1b[1;4m%s\x1b[0m", lead, words_spans_to_ansi(spans, allocator)))
		case .Code_Fence:
			append(out_lines, fmt.tprintf("%s\x1b[2m─── %s ───\x1b[0m", lead, len(blk.lang) > 0 ? blk.lang : "code"))
			for ci in 0 ..< blk.line_count {
				l := doc.code_lines[blk.line_start + ci]
				if len(l) > max(12, max_cols - 6) do l = l[:max(12, max_cols - 6)]
				append(out_lines, fmt.tprintf("%s\x1b[36m│ %s\x1b[0m", lead, l))
			}
		case .List_Item:
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			ind_sb: strings.Builder
			strings.builder_init(&ind_sb, allocator)
			for _ in 0 ..< int(blk.level) do strings.write_string(&ind_sb, "  ")
			pfx := "•"
			if blk.task_state == 1 do pfx = "☑"
			else if blk.task_state == 0 do pfx = "☐"
			else if blk.ordered do pfx = fmt.tprintf("%d.", blk.order_num)
			if blk.item_heading > 0 {
				append(out_lines, fmt.tprintf("%s%s%s \x1b[1;4m%s\x1b[0m", lead, strings.to_string(ind_sb), pfx, words_spans_to_ansi(spans, allocator)))
			} else {
				append(out_lines, fmt.tprintf("%s%s%s %s", lead, strings.to_string(ind_sb), pfx, words_spans_to_ansi(spans, allocator)))
			}
		case .Thematic_Break:
			append(out_lines, fmt.tprintf("%s\x1b[2m────────────────────────\x1b[0m", lead))
		case .Table:
			cols := max(1, blk.table_cols)
			for r_i in 0 ..< blk.table_rows {
				rsb: strings.Builder
				strings.builder_init(&rsb, allocator)
				strings.write_string(&rsb, lead)
				strings.write_string(&rsb, "│ ")
				for c_i in 0 ..< cols {
					if c_i > 0 do strings.write_string(&rsb, " │ ")
					strings.write_string(&rsb, doc.table_cells[blk.cell_start + r_i * cols + c_i])
				}
				strings.write_string(&rsb, " │")
				append(out_lines, strings.to_string(rsb))
			}
		case .Image:
			append(out_lines, fmt.tprintf("%s\x1b[34m[Image: %s]\x1b[0m (%s)", lead, len(blk.lang) > 0 ? blk.lang : "image", blk.url))
		case .Math_Block:
			msb: strings.Builder
			strings.builder_init(&msb, allocator)
			math_to_plain(math_parse(blk.url, allocator), &msb)
			append(out_lines, fmt.tprintf("%s\x1b[35m%s\x1b[0m", lead, strings.to_string(msb)))
		case .Footnote_Def:
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			append(out_lines, fmt.tprintf("%s\x1b[2m[%s] %s\x1b[0m", lead, blk.lang, words_spans_to_ansi(spans, allocator)))
		case .Visual:
			clines := doc.code_lines[blk.line_start:blk.line_start + blk.line_count]
			visual_append_ansi_lines(clines, blk.fence_open, max_cols, out_lines, allocator)
		case .Mermaid:
			append(out_lines, fmt.tprintf("%s\x1b[2m[Mermaid diagram]\x1b[0m", lead))
		case .Details:
			append(out_lines, fmt.tprintf("%s\x1b[1m▸ %s\x1b[0m", lead, blk.lang))
		}
	}
}

// ── Unit Tests & Throughput Proof ────────────────────────────────────────────

when ODIN_OS == .Darwin {
	// Italic inside bold keeps the bold's weight: a heavier face is wider than plain italic.
	@(test)
	test_bold_italic_keeps_weight :: proc(t: ^testing.T) {
		s := "I just don't see how it works"
		testing.expect(t, measure_text(s, 14, .Bold_Italic) > measure_text(s, 14, .Italic) + 1, "bold italic is drawn heavier than italic")
	}
}

@(test)
test_words_md_blocks_inline_and_streaming :: proc(t: ^testing.T) {
	// 1. Exact screenshot example: **Model:** Claude Haiku 4.5 (`claude-haiku-4-5`)
	sample := "**Model:** Claude Haiku 4.5 (`claude-haiku-4-5`)\n\n**Directory:** `/Users/giga/fun/anara`\n"
	doc := words_parse(sample, false)
	testing.expect_value(t, len(doc.blocks), 2)
	testing.expect_value(t, doc.blocks[0].kind, Words_Block_Kind.Paragraph)
	s0 := doc.spans[doc.blocks[0].span_start:doc.blocks[0].span_start + doc.blocks[0].span_count]
	testing.expect(t, len(s0) >= 4, "bold + prose + inline code + paren")
	testing.expect_value(t, s0[0].text, "Model:")
	testing.expect(t, .Bold in s0[0].flags, "Model: must be bold")
	testing.expect_value(t, s0[2].text, "claude-haiku-4-5")
	testing.expect(t, .Code in s0[2].flags, "model id must be inline code")

	// 2. Intraword underscores MUST stay literal (never italic!)
	u_doc := words_parse("Set claude_haiku_4_5 and snake_case_var", false)
	us := u_doc.spans[u_doc.blocks[0].span_start:u_doc.blocks[0].span_start + u_doc.blocks[0].span_count]
	for sp in us {
		testing.expect(t, .Italic not_in sp.flags, "intraword underscores must not italicize")
	}

	// 2b. Bold and italic inside each other, whichever closes first. [b] bold, [i] italic, [bi] both.
	nested := [?][2]string{
		{`**A fear-based *"it works"*** → go`, `[b]A fear-based [bi]"it works"[] → go`},
		{`**A *b* c** d`, `[b]A [bi]b[b] c[] d`},
		{`**A *b***: c`, `[b]A [bi]b[]: c`},
		{`*a **b***`, `[i]a [bi]b`},
		{`*a **b** c*`, `[i]a [bi]b[i] c`},
		{`*a**b**c*`, `[i]a[bi]b[i]c`},
		{`***a* b** c`, `[bi]a[b] b[] c`},
		{`***a** b* c`, `[bi]a[i] b[] c`},
		{`***a*** b`, `[bi]a[] b`},
		{`__a _b___ c`, `[b]a [bi]b[] c`},
		{`**all *.odin** and **c**`, `[b]all *.odin[] and [b]c`},
		{`**2 * 3** x`, `[b]2 * 3[] x`},
		{`2 * 3 * 4`, `[]2 * 3 * 4`},
	}
	for c in nested {
		for streaming in ([]bool{false, true}) {
			nd := words_parse(c[0], streaming)
			sb := strings.builder_make(context.temp_allocator)
			last := Words_Inline_Flags{.Link}
			for sp in nd.spans[nd.blocks[0].span_start:][:nd.blocks[0].span_count] {
				f := sp.flags & {.Bold, .Italic}
				if f != last {
					strings.write_string(&sb, f == {} ? "[]" : f == {.Bold} ? "[b]" : f == {.Italic} ? "[i]" : "[bi]")
				}
				last = f
				strings.write_string(&sb, sp.text)
			}
			// The unclosed `*` of `*.odin` is only settled once the message is whole.
			if streaming && strings.contains(c[0], ".odin") do continue
			testing.expect_value(t, strings.to_string(sb), c[1])
		}
	}

	// 3. Streaming incomplete-Markdown repair (complete.wat behavior!)
	st_doc := words_parse("Here is **streaming bold and `inline_co", true)
	ss := st_doc.spans[st_doc.blocks[0].span_start:st_doc.blocks[0].span_start + st_doc.blocks[0].span_count]
	found_bold := false
	found_code := false
	for sp in ss {
		if .Bold in sp.flags do found_bold = true
		if .Code in sp.flags && sp.text == "inline_co" do found_code = true
	}
	testing.expect(t, found_bold, "unclosed ** repaired during streaming")
	testing.expect(t, found_code, "unclosed ` repaired during streaming")

	// 4. Bare trailing `*` or `**` does NOT emit bogus closing marker
	bare := words_repair_streaming("Hello **", true)
	testing.expect_value(t, bare, "Hello **")

	// 5. GFM blocks: Heading, Task list, Blockquote, Table, Code fence
	gfm := "# Title\n\n> Quoted *note*\n\n- [x] Done\n- [ ] Todo\n\n| A | B |\n|---|---:|\n| 1 | 2 |\n\n```odin\nmain :: proc() {}\n```\n"
	gdoc := words_parse(gfm, false)
	testing.expect_value(t, len(gdoc.blocks), 6)
	testing.expect_value(t, gdoc.blocks[0].kind, Words_Block_Kind.Heading)
	testing.expect_value(t, gdoc.blocks[1].kind, Words_Block_Kind.Blockquote)
	testing.expect_value(t, gdoc.blocks[2].kind, Words_Block_Kind.List_Item)
	testing.expect_value(t, gdoc.blocks[2].task_state, i8(1))
	testing.expect_value(t, gdoc.blocks[3].task_state, i8(0))
	testing.expect_value(t, gdoc.blocks[4].kind, Words_Block_Kind.Table)
	testing.expect_value(t, gdoc.blocks[4].table_cols, 2)
	testing.expect_value(t, gdoc.blocks[4].table_rows, 2)
	testing.expect_value(t, gdoc.blocks[5].kind, Words_Block_Kind.Code_Fence)
	testing.expect_value(t, gdoc.blocks[5].lang, "odin")

	// 6. Rich features: <kbd>, ![alt](url), footnotes, nested blockquotes, inline & block LaTeX, clip sentinel!
	rich := "Press <kbd>⌘</kbd> + <kbd>K</kbd> for $E = mc^2$.[^1]\n\n![Logo](https://example.com/a.png)\n\n> Outer\n> > Inner\n\n[^1]: Note text.\n\n```latex\n\\int_0^1 x^2 \\, dx = \\frac{1}{3}\n```\n"
	rdoc := words_parse(rich, false)
	has_kbd := false
	has_math := false
	has_fn := false
	for sp in rdoc.spans {
		if .Kbd in sp.flags && sp.text == "K" do has_kbd = true
		if .Math in sp.flags && sp.text == "E = mc^2" do has_math = true
		if .Footnote in sp.flags && sp.text == "1" do has_fn = true
	}
	testing.expect(t, has_kbd, "<kbd> must parse as Kbd span")
	testing.expect(t, has_math, "$E = mc^2$ must parse as Math span")
	testing.expect(t, has_fn, "[^1] must parse as Footnote span")

	// 6b. Two prices on one line stay prose: the second `$` opens a price, it does not close math.
	prices := "gives about $790/mo over the last 7 days, so the \"100→50 docs saves ~$425\" figure, $5-$10 and $x$."
	pdoc := words_parse(prices, false)
	math_spans := 0
	for sp in pdoc.spans {
		if .Math in sp.flags {
			math_spans += 1
			testing.expect_value(t, sp.text, "x")
		}
	}
	testing.expect_value(t, math_spans, 1)

	// 6c. Codex's reply: a file citation becomes a link named after the file, and `<...>` link
	// targets (paths with spaces) lose their brackets so the click opens the file.
	codex := "Print this sheet.\n\n:codex-file-citation{path=\"/Users/me/Barbut/output/pdf/Barbut-markers.pdf\" purpose=\"output\"}\n\n[Open tracker](http://127.0.0.1:8786/) · [Setup preview](</Users/me/Barbut/Board setup.png>) · [Live tracking preview](</Users/me/Barbut/Board tracking.png>)\n\nNot closed :codex-file-citation{path=\"/a/b.pdf\"\n"
	cdoc := words_parse(codex, false)
	links: [dynamic]string
	defer delete(links)
	raw_left := 0
	for sp in cdoc.spans {
		if .Link in sp.flags do append(&links, fmt.tprintf("%s=%s", sp.text, sp.url))
		if strings.contains(sp.text, "codex-file-citation{path=\"/Users") do raw_left += 1
	}
	testing.expect_value(t, len(links), 4)
	if len(links) == 4 {
		testing.expect_value(t, links[0], "Barbut-markers.pdf=/Users/me/Barbut/output/pdf/Barbut-markers.pdf")
		testing.expect_value(t, links[1], "Open tracker=http://127.0.0.1:8786/")
		testing.expect_value(t, links[2], "Setup preview=/Users/me/Barbut/Board setup.png")
		testing.expect_value(t, links[3], "Live tracking preview=/Users/me/Barbut/Board tracking.png")
	}
	paren := words_parse("[Step](</tmp/Step 1) Setup.png>) and :codex-file-citation{path=\"C:\\Users\\me\\report.pdf\"}", false)
	got_paren, got_win := false, false
	for sp in paren.spans {
		if .Link in sp.flags && sp.text == "Step" && sp.url == "/tmp/Step 1) Setup.png" do got_paren = true
		if .Link in sp.flags && sp.text == "report.pdf" && sp.url == "C:\\Users\\me\\report.pdf" do got_win = true
	}
	testing.expect(t, got_paren, "a `)` inside <...> stays in the link target")
	testing.expect(t, got_win, "a Windows citation is named after the file")
	edge := words_parse(":codex-file-citation{path=\"/tmp/report.pdf\"\nUse {draft} here. [Draft](<unfinished) and [Report](</tmp/report.pdf>) and [Late](/tmp/late.pdf) (score > 0) and [Step]( </tmp/Step 1) Setup.png>)", false)
	edge_links: [dynamic]string
	defer delete(edge_links)
	for sp in edge.spans do if .Link in sp.flags do append(&edge_links, fmt.tprintf("%s=%s", sp.text, sp.url))
	edge_report, edge_step, edge_late := false, false, false
	for l in edge_links {
		testing.expect(t, !strings.has_prefix(l, "/tmp/report.pdf"), "an unclosed citation is not a link")
		if l == "Report=/tmp/report.pdf" do edge_report = true
		if l == "Late=/tmp/late.pdf" do edge_late = true
		if l == "Step=/tmp/Step 1) Setup.png" do edge_step = true
	}
	testing.expect(t, edge_report, "an unclosed `<` does not swallow the next link")
	testing.expect(t, edge_step, "a space before `<` keeps the `)` in the target")
	testing.expect(t, edge_late, "a later `>` in prose does not close an unclosed `<`")
	edge_text := false
	for sp in edge.spans do if strings.contains(sp.text, "Use {draft} here.") do edge_text = true
	testing.expect(t, edge_text, "an unclosed citation leaves the next line as text")
	testing.expect_value(t, raw_left, 0)
	unclosed := false
	for sp in cdoc.spans do if strings.contains(sp.text, ":codex-file-citation{path=\"/a/b.pdf\"") do unclosed = true
	testing.expect(t, unclosed, "an unclosed citation stays text")

	// Strict attribute spacing, empty/blank path, and malformed `<...>` destinations.
	strict := words_parse(":codex-file-citation{path=\"/a/b.pdf\"purpose=\"output\"} :codex-file-citation{path=\"\"} :codex-file-citation{path=\"   \"} :codex-file-citation{path=\"/tmp/dir/\"} [Bad](</tmp/a>b>)", false)
	strict_no_space_text := false
	strict_dir_link := false
	strict_bad_angle := false
	strict_link_count := 0
	for sp in strict.spans {
		if .Link in sp.flags {
			strict_link_count += 1
			if sp.text == "/tmp/dir/" && sp.url == "/tmp/dir/" do strict_dir_link = true
			if sp.text == "Bad" && sp.url == "</tmp/a>b>" do strict_bad_angle = true
		} else if strings.contains(sp.text, ":codex-file-citation{path=\"/a/b.pdf\"purpose=\"output\"}") {
			strict_no_space_text = true
		}
	}
	testing.expect(t, strict_no_space_text, "missing space between citation attributes stays text")
	testing.expect(t, strict_dir_link, "trailing-slash citation falls back to full path")
	testing.expect(t, strict_bad_angle, "malformed <...> destination is not unwrapped")
	testing.expect_value(t, strict_link_count, 2)

	has_img := false
	has_nested_q := false
	has_fn_def := false
	has_math_blk := false
	for b in rdoc.blocks {
		if b.kind == .Image && b.url == "https://example.com/a.png" do has_img = true
		if b.kind == .Blockquote && b.level == 2 do has_nested_q = true
		if b.kind == .Footnote_Def && b.lang == "1" do has_fn_def = true
		if b.kind == .Math_Block && strings.contains(b.url, "\\frac{1}{3}") do has_math_blk = true
	}
	testing.expect(t, has_img, "![Logo](url) must parse as Image block")
	testing.expect(t, has_nested_q, "> > Inner must parse as depth-2 Blockquote")
	testing.expect(t, has_fn_def, "[^1]: must parse as Footnote_Def block")
	testing.expect(t, has_math_blk, "```latex must parse as Math_Block")

	// 7. Empty clip intersection sentinel MUST drop quads instead of rendering unclipped!
	quads: [4]Quad
	dl := Draw_List{quads = raw_data(quads[:]), cap = 4}
	_ = clip_push(&dl, Rect{0, 50, 500, 400})
	_ = clip_push(&dl, Rect{0, 10, 100, 20}) // completely above clip viewport!
	draw_rect(&dl, Rect{0, 10, 100, 20}, Color{1, 1, 1, 1})
	testing.expect_value(t, dl.count, i32(0))
}

@(test)
test_words_md_throughput_benchmark :: proc(t: ^testing.T) {
	// Verify native Odin throughput on a realistic ~5.4 KiB AI code review document
	chunk := "## Review Summary\n\nChecked `src/daemon.odin` and **verified** zero leaks in `claude_haiku_4_5` streaming.\n\n- [x] Atomic `state.json` write\n- [x] Mid-thread switch to [Codex](https://openai.com)\n\n```odin\nfor i in 0 ..< n {\n    // Fast zero-allocation pass\n    sum += items[i].count\n}\n```\n\n| Metric | Value |\n|---|---:|\n| Latency | 0.4ms |\n\n"
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< 16 do strings.write_string(&sb, chunk) // ~5.4 KiB
	doc_str := strings.to_string(sb)

	// This thread's CPU time, best of five rounds: wall time counts whatever else the runner does
	// in parallel (on a 3-core CI Mac a whole round can be preempted and the rate halves).
	cpu_s :: proc() -> f64 {
		ts: posix.timespec
		posix.clock_gettime(.THREAD_CPUTIME_ID, &ts)
		return f64(ts.tv_sec) + f64(ts.tv_nsec) / 1e9
	}
	iters := 40
	best := max(f64)
	for _ in 0 ..< 5 {
		t0 := cpu_s()
		for _ in 0 ..< iters {
			_ = words_parse(doc_str, false, context.temp_allocator)
			free_all(context.temp_allocator)
		}
		best = min(best, cpu_s() - t0)
	}
	total_mib := f64(len(doc_str) * iters) / (1024.0 * 1024.0)
	mib_per_s := total_mib / max(best, 1e-6)
	testing.expectf(t, mib_per_s > 20.0, "expected fast native markdown parse, got %.1f MiB/s", mib_per_s)
}

@(test)
test_words_md_table_inline_markdown_and_code_pipes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	md := "| Phase | Effort | Notes |\n|---|---|---|\n| **1. `wss://stream.zotero.org` + v3** | **Zero** | Works in *both* directions with `a | b` |\n"
	doc := words_parse(md, false, context.temp_allocator)
	testing.expect_value(t, len(doc.blocks), 1)
	blk := doc.blocks[0]
	testing.expect_value(t, blk.kind, Words_Block_Kind.Table)
	testing.expect_value(t, blk.table_cols, 3)
	testing.expect_value(t, blk.table_rows, 2)
	testing.expect_value(t, len(doc.table_cell_spans), 6)

	// Row 1, Col 0: **1. `wss://stream.zotero.org` + v3** -> has .Bold AND .Code spans!
	sr0 := doc.table_cell_spans[3]
	sp0 := doc.spans[sr0.start:sr0.start + sr0.count]
	has_bold := false
	has_code := false
	for sp in sp0 {
		if .Bold in sp.flags && strings.contains(sp.text, "1.") do has_bold = true
		if .Code in sp.flags && sp.text == "wss://stream.zotero.org" do has_code = true
	}
	testing.expect(t, has_bold, "table cell must parse **bold**")
	testing.expect(t, has_code, "table cell must parse inline `code` inside **bold**")

	// Row 1, Col 2: *both* and `a | b` (pipe inside code span must NOT split cell!)
	sr2 := doc.table_cell_spans[5]
	sp2 := doc.spans[sr2.start:sr2.start + sr2.count]
	has_ital := false
	has_pipe_code := false
	for sp in sp2 {
		if .Italic in sp.flags && sp.text == "both" do has_ital = true
		if .Code in sp.flags && sp.text == "a | b" do has_pipe_code = true
	}
	testing.expect(t, has_ital, "table cell must parse *italic*")
	testing.expect(t, has_pipe_code, "pipe inside inline code span must not break table columns")
}

@(test)
test_words_md_blockquote_nested_blocks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	md := `> - Migrated worker to **zero-copy** (` + "`frame_ring`" + `)
>
> ---
>
> ### Release 2.4
>
> First paragraph inside quote.
>
> Second paragraph inside quote.
>
> - Bullet one
>   - Nested bullet
> - Bullet two
>
> ` + "```odin" + `
> main :: proc() {
>     x := 1
> }
> ` + "```" + `
>
> | A | B |
> |---|---|
> | 1 | 2 |
>
> > Nested quote heading:
> > #### Inner H4
>
> Back to outer quote.
`
	doc := words_parse(md, false, context.temp_allocator)
	want := [?]Words_Block_Kind{
		.List_Item,      // Migrated worker
		.Thematic_Break, // ---
		.Heading,        // ### Release 2.4
		.Blockquote,     // First paragraph
		.Blockquote,     // Second paragraph
		.List_Item,      // Bullet one
		.List_Item,      // Nested bullet (level 1!)
		.List_Item,      // Bullet two
		.Code_Fence,     // odin code block
		.Table,          // | A | B |
		.Blockquote,     // Nested quote heading (depth 2)
		.Heading,        // #### Inner H4 (depth 2)
		.Blockquote,     // Back to outer quote (depth 1)
	}
	testing.expect_value(t, len(doc.blocks), len(want))
	if len(doc.blocks) == len(want) {
		for w, idx in want {
			testing.expectf(t, doc.blocks[idx].kind == w, "block %d: got %v, want %v", idx, doc.blocks[idx].kind, w)
		}
		testing.expect_value(t, doc.blocks[0].quote_depth, u8(1))
		testing.expect_value(t, doc.blocks[0].quote_cont, u8(0))
		for idx in 1 ..< len(doc.blocks) {
			testing.expectf(t, (doc.blocks[idx].quote_cont & 1) == 1, "block %d continues outer quote bar", idx)
		}
		testing.expect_value(t, doc.blocks[6].level, u8(1))
		cf := doc.blocks[8]
		testing.expect_value(t, cf.line_count, 3)
		testing.expect_value(t, doc.code_lines[cf.line_start + 1], "    x := 1")
		testing.expect(t, cf.at > 0, "quoted code fence preserves source byte offset")
		testing.expect_value(t, doc.blocks[10].quote_depth, u8(2))
		testing.expect_value(t, doc.blocks[10].quote_cont, u8(0b01))
		testing.expect_value(t, doc.blocks[11].quote_depth, u8(2))
		testing.expect_value(t, doc.blocks[11].level, u8(4))
		testing.expect_value(t, doc.blocks[11].quote_cont, u8(0b11))
		testing.expect_value(t, doc.blocks[12].quote_depth, u8(1))
		testing.expect_value(t, doc.blocks[12].quote_cont, u8(0b01))
	}

	// Two separate blockquotes separated by a blank line must NOT merge their bars.
	sep := words_parse("> First quote\n\n> Second quote\n", false, context.temp_allocator)
	testing.expect_value(t, len(sep.blocks), 2)
	testing.expect_value(t, sep.blocks[0].quote_cont, u8(0))
	testing.expect_value(t, sep.blocks[1].quote_cont, u8(0))
}

@(test)
test_words_md_list_containers_and_continuations :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	md := `- Wrapped item line one
  line two stays in same item

  Second paragraph indented under item.

  ` + "```sh" + `
  echo hello
      indented
  ` + "```" + `

  > Quoted note inside list
  > - Nested bullet in quote

  | K | V |
  |---|---|
  | a | 1 |

- ### Heading item
	- Tab-indented subitem
- [ ]
- [x]
10. Tenth item
`
	doc := words_parse(md, false, context.temp_allocator)
	want := [?]Words_Block_Kind{
		.List_Item,  // Wrapped item line one line two stays in same item
		.Paragraph,  // Second paragraph indented under item (list_indent = 1)
		.Code_Fence, // echo hello (list_indent = 1, leading list spaces stripped!)
		.Blockquote, // Quoted note inside list (list_indent = 1, quote_depth = 1, quote_bar_indent = 1)
		.List_Item,  // Nested bullet in quote (list_indent = 1, quote_depth = 1, quote_bar_indent = 1)
		.Table,      // | K | V | (list_indent = 1)
		.List_Item,  // Heading item (item_heading = 3)
		.List_Item,  // Tab-indented subitem (level = 1)
		.List_Item,  // Empty unchecked task (task_state = 0)
		.List_Item,  // Empty checked task (task_state = 1)
		.List_Item,  // 10. Tenth item (ordered = true, order_num = 10)
	}
	testing.expect_value(t, len(doc.blocks), len(want))
	if len(doc.blocks) == len(want) {
		for w, idx in want {
			testing.expectf(t, doc.blocks[idx].kind == w, "block %d: got %v, want %v", idx, doc.blocks[idx].kind, w)
		}
		sp0 := doc.spans[doc.blocks[0].span_start:doc.blocks[0].span_start + doc.blocks[0].span_count]
		testing.expect_value(t, sp0[0].text, "Wrapped item line one line two stays in same item")
		testing.expect_value(t, doc.blocks[1].list_indent, u8(1))
		testing.expect_value(t, doc.blocks[2].list_indent, u8(1))
		testing.expect_value(t, doc.code_lines[doc.blocks[2].line_start], "echo hello")
		testing.expect_value(t, doc.code_lines[doc.blocks[2].line_start + 1], "    indented")
		testing.expect_value(t, doc.blocks[3].quote_depth, u8(1))
		testing.expect_value(t, doc.blocks[3].list_indent, u8(1))
		testing.expect_value(t, doc.blocks[3].quote_bar_indent, u8(1))
		testing.expect_value(t, doc.blocks[4].quote_depth, u8(1))
		testing.expect_value(t, doc.blocks[4].quote_cont, u8(1))
		testing.expect_value(t, doc.blocks[5].list_indent, u8(1))
		testing.expect_value(t, doc.blocks[6].item_heading, u8(3))
		testing.expect_value(t, doc.blocks[7].level, u8(1))
		testing.expect_value(t, doc.blocks[8].task_state, i8(0))
		testing.expect_value(t, doc.blocks[9].task_state, i8(1))
		testing.expect_value(t, doc.blocks[10].ordered, true)
		testing.expect_value(t, doc.blocks[10].order_num, 10)
	}
}

@(test)
test_words_md_inline_escapes_autolinks_and_quoted_streaming :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Escaped pipe `\|` in table cells and `<https://...>` autolinks
	{
		md := "| Expr | Info |\n|---|---|\n| a \\| b | <https://diri.sh> |\n"
		doc := words_parse(md, false, context.temp_allocator)
		testing.expect_value(t, len(doc.blocks), 1)
		r0 := doc.table_cell_spans[2]
		sb0: strings.Builder
		strings.builder_init(&sb0, context.temp_allocator)
		for sp in doc.spans[r0.start:r0.start + r0.count] do strings.write_string(&sb0, sp.text)
		testing.expect_value(t, strings.to_string(sb0), "a | b")

		r1 := doc.table_cell_spans[3]
		has_link := false
		for sp in doc.spans[r1.start:r1.start + r1.count] {
			if .Link in sp.flags && sp.text == "https://diri.sh" && sp.url == "https://diri.sh" do has_link = true
			testing.expect(t, !strings.contains(sp.text, "<") && !strings.contains(sp.text, ">"), "angle brackets stripped from autolink")
		}
		testing.expect(t, has_link, "<https://...> parsed as link without angle brackets")
	}

	// 2. Hard line breaks via two trailing spaces or trailing backslash
	{
		doc := words_parse("line one  \nline two\\\nline three", false, context.temp_allocator)
		testing.expect_value(t, len(doc.blocks), 1)
		testing.expect_value(t, doc.spans[0].text, "line one\nline two\nline three")
	}

	// 3. Streaming repair inside quoted code fence does not append closing `**`
	{
		q_fence := "> ```odin\n> x := **unclosed"
		testing.expect_value(t, words_repair_streaming(q_fence, true), q_fence)
	}

	// 4. Code span containing `]` inside inline link label and `~~` inside strikethrough
	{
		doc := words_parse("[`arr[0]` and `]`](https://example.com) and ~~a `~~` b~~", false, context.temp_allocator)
		has_link := false
		has_strike_code := false
		for sp in doc.spans {
			if .Link in sp.flags && sp.url == "https://example.com" do has_link = true
			if .Strike in sp.flags && .Code in sp.flags && sp.text == "~~" do has_strike_code = true
		}
		testing.expect(t, has_link, "link with code-span brackets parses cleanly")
		testing.expect(t, has_strike_code, "strikethrough skips code spans containing ~~")
	}
}
