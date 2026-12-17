package diri

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

// ── Native Metal Message Scroller + Codex-Inspired Preview Rail ──────────────
// Faithful native Metal port of:
//   - https://beui.dev/components/motion/preview-rail
//   - https://beui.dev/components/agents/message-scroller
//
// Features:
//   - Compact right-edge ticks, one per prompt and at most MSG_RAIL_MARKS, with per-tick spring hover pyramid
//     (exact distance falloff: 1.00 / 0.68 / 0.44 / 0.25, right-aligned origin)
//   - Floating destination preview card gliding smoothly along Y (`layoutId` spring)
//     with smart word-boundary truncation (56-char title + 88-char 2-line preview)
//   - Click OR vertical drag-scrubbing to smoothly spring-scroll directly to any prompt
//   - Reader-aware live-edge tracking + instant intent-based release on user scroll
//   - Floating circular Jump-to-Latest (`↓`) pill that rises in when scrolled away

// The rail lists what the person asked, one entry per prompt, and never draws more than
// MSG_RAIL_MARKS ticks: in a longer chat neighbouring prompts share one, so
// the rail stays short and every prompt is still a hover or drag away.
MSG_RAIL_MARKS :: 20
MSG_RAIL_STEP :: f32(14.0)
MSG_RAIL_STEP_MIN :: f32(6.0)
MSG_PREVIEW_TITLE_LIMIT :: 56
MSG_PREVIEW_DESC_LIMIT :: 88
MSG_RAIL_PARSE_LIMIT :: 2048
MSG_RAIL_SPAN_BUDGET :: 256
MSG_FOLLOW_THRESHOLD :: f32(32.0) // about one and a half body lines: within this of the end, the chat follows new output (chat_follow.odin)

Msg_Rail_Item :: struct {
	msg_idx: int,
	y_doc:   f32,
	h_doc:   f32,
	text:    string, // the prompt and its reply: borrowed from the thread, valid in the frame that recorded them
	reply:   string,
}

// The hover card's two lines, built only for the prompt it shows.
Msg_Rail_Preview :: struct {
	label_buf: [128]u8,
	label_len: int,
	desc_buf:  [192]u8,
	desc_len:  int,
}

Message_Scroller_State :: struct {
	items:                [dynamic]Msg_Rail_Item,
	mark_count:           int, // ticks drawn: at most MSG_RAIL_MARKS
	active_idx:           int,
	hovered_idx:          int,
	last_hovered_idx:     int,
	scrubbing:            bool,
	at_live_edge:         bool,
	overflowing:          bool,

	// Programmatic smooth spring scroll (yields instantly on user wheel/trackpad!)
	scroll_target_active: bool,
	scroll_target_y:      f32,
	scroll_anim_sp:       Spring,

	// Motion springs (60 FPS smooth when active, 0 Hz idle when settled!)
	rail_vis_sp:          Spring,
	tick_scale_sp:        [MSG_RAIL_MARKS]Spring,
	ticks_initialized:    bool,
	card_vis_sp:          Spring,
	card_y_sp:            Spring,
	card_y_initialized:   bool,
	jump_vis_sp:          Spring,

	// Computed hit rects for pointer & cursor handling
	rail_rect:            Rect,
	tick_y0:              f32,
	tick_step:            f32,
	jump_btn_r:           Rect,
	jump_hovered:         bool,
	to_end:               bool, // the running spring heads for the end: retarget as content grows
}

msg_scroller_reset :: proc(ms: ^Message_Scroller_State) {
	items := ms.items
	clear(&items)
	ms^ = Message_Scroller_State{
		items            = items,
		hovered_idx      = -1,
		last_hovered_idx = -1,
		at_live_edge     = true,
	}
	for i in 0 ..< MSG_RAIL_MARKS {
		ms.tick_scale_sp[i] = spring_init(0.25)
	}
	ms.ticks_initialized = true
}

msg_scroller_begin_frame :: proc(ms: ^Message_Scroller_State) {
	if !ms.ticks_initialized {
		for i in 0 ..< MSG_RAIL_MARKS {
			ms.tick_scale_sp[i] = spring_init(0.25)
		}
		ms.ticks_initialized = true
		ms.hovered_idx = -1
		ms.last_hovered_idx = -1
		ms.at_live_edge = true
	}
	clear(&ms.items)
}

// Smart UTF-8 & word-boundary truncation matching beui.dev `truncateMessageText`
msg_scroller_truncate :: proc(clean: string, limit: int, out_buf: []u8) -> int {
	if len(clean) == 0 || len(out_buf) == 0 do return 0
	if len(clean) <= limit {
		n := min(len(clean), len(out_buf))
		// Guard UTF-8 boundary if out_buf itself was smaller
		for n > 0 && n < len(clean) && (clean[n] & 0xC0) == 0x80 do n -= 1
		copy(out_buf[:n], clean[:n])
		return n
	}

	cut := min(limit, max(0, len(out_buf) - 3))
	for cut > 0 && (clean[cut] & 0xC0) == 0x80 do cut -= 1
	// Prefer snapping back to last space if past 65% of limit (identical to beui.dev!)
	min_boundary := int(f32(limit) * 0.65)
	boundary := -1
	for k := cut - 1; k >= min_boundary; k -= 1 {
		if clean[k] == ' ' {
			boundary = k
			break
		}
	}
	if boundary > min_boundary {
		cut = boundary
	}
	for cut > 0 && clean[cut - 1] == ' ' do cut -= 1
	copy(out_buf[:cut], clean[:cut])
	// Append UTF-8 horizontal ellipsis "…" (0xE2 0x80 0xA6)
	if cut + 3 <= len(out_buf) {
		out_buf[cut] = 0xE2
		out_buf[cut + 1] = 0x80
		out_buf[cut + 2] = 0xA6
		return cut + 3
	}
	return cut
}

msg_scroller_record_item :: proc(ms: ^Message_Scroller_State, msg_idx: int, y_doc, h_doc: f32, text, reply: string) {
	append(&ms.items, Msg_Rail_Item{msg_idx = msg_idx, y_doc = y_doc, h_doc = h_doc, text = text, reply = reply})
}

// Collapses runs of ASCII whitespace in `src` into single spaces, returning a temp-allocated slice
// only when collapsing actually changes the string.
@(private = "file")
msg_rail_collapse_span_text :: proc(src: string, prev_ws: bool, is_code: bool, allocator: mem.Allocator) -> string {
	if len(src) == 0 do return ""
	if is_code {
		trimmed := strings.trim_space(src)
		if len(trimmed) == 0 do return ""
		needs_fix := false
		for i := 0; i < len(trimmed); i += 1 {
			b := trimmed[i]
			if b == '\t' || b == '\n' || b == '\r' || (b == ' ' && i + 1 < len(trimmed) && trimmed[i + 1] == ' ') {
				needs_fix = true
				break
			}
		}
		if !needs_fix do return trimmed
		sb := strings.builder_make_len_cap(0, len(trimmed), allocator)
		ws := false
		for i := 0; i < len(trimmed); i += 1 {
			b := trimmed[i]
			if b == ' ' || b == '\t' || b == '\n' || b == '\r' {
				if !ws {
					strings.write_byte(&sb, ' ')
					ws = true
				}
			} else {
				strings.write_byte(&sb, b)
				ws = false
			}
		}
		return strings.to_string(sb)
	}

	needs_fix := false
	ws := prev_ws
	for i := 0; i < len(src); i += 1 {
		b := src[i]
		if b == '\t' || b == '\n' || b == '\r' {
			needs_fix = true
			break
		}
		if b == ' ' {
			if ws {
				needs_fix = true
				break
			}
			ws = true
		} else {
			ws = false
		}
	}
	if !needs_fix do return src

	sb := strings.builder_make_len_cap(0, len(src), allocator)
	ws = prev_ws
	for i := 0; i < len(src); i += 1 {
		b := src[i]
		if b == ' ' || b == '\t' || b == '\n' || b == '\r' {
			if !ws {
				strings.write_byte(&sb, ' ')
				ws = true
			}
		} else {
			strings.write_byte(&sb, b)
			ws = false
		}
	}
	return strings.to_string(sb)
}

// Parses Markdown into single-line-collapsed inline spans for the preview rail card.
// Block structure (#, -, >, fences, tables, links) is parsed first so raw syntax never leaks.
msg_rail_md_spans :: proc(src: string, allocator := context.temp_allocator) -> []Words_Span {
	if len(src) == 0 do return nil
	prefix := src
	truncated := false
	if len(prefix) > MSG_RAIL_PARSE_LIMIT {
		cut := MSG_RAIL_PARSE_LIMIT
		for cut > 0 && (prefix[cut] & 0xC0) == 0x80 do cut -= 1
		prefix = prefix[:cut]
		truncated = true
	}

	doc := words_parse(prefix, truncated, allocator)
	out := make([dynamic]Words_Span, 0, 16, allocator)
	prev_ws := true
	total_bytes := 0

	push_span :: proc(
		out: ^[dynamic]Words_Span,
		prev_ws: ^bool,
		total_bytes: ^int,
		txt: string,
		flags: Words_Inline_Flags,
		allocator: mem.Allocator,
	) {
		if len(txt) == 0 || total_bytes^ >= MSG_RAIL_SPAN_BUDGET do return
		is_code := (.Code in flags) || (.Kbd in flags)
		clean := msg_rail_collapse_span_text(txt, prev_ws^, is_code, allocator)
		if len(clean) == 0 do return
		if is_code {
			append(out, Words_Span{text = clean, flags = flags})
			prev_ws^ = false
			total_bytes^ += len(clean)
			return
		}
		if clean == " " {
			append(out, Words_Span{text = " "})
			prev_ws^ = true
			total_bytes^ += 1
			return
		}
		append(out, Words_Span{text = clean, flags = flags})
		prev_ws^ = (clean[len(clean) - 1] == ' ')
		total_bytes^ += len(clean)
	}

	push_sep :: proc(out: ^[dynamic]Words_Span, prev_ws: ^bool, total_bytes: ^int) {
		if len(out^) > 0 && !prev_ws^ && total_bytes^ < MSG_RAIL_SPAN_BUDGET {
			append(out, Words_Span{text = " "})
			prev_ws^ = true
			total_bytes^ += 1
		}
	}

	push_spans :: proc(
		out: ^[dynamic]Words_Span,
		prev_ws: ^bool,
		total_bytes: ^int,
		spans: []Words_Span,
		add_flags: Words_Inline_Flags,
		allocator: mem.Allocator,
	) {
		for sp in spans {
			if total_bytes^ >= MSG_RAIL_SPAN_BUDGET do break
			flags := sp.flags + add_flags
			txt := sp.text
			if .Math in flags {
				msb := strings.builder_make(allocator)
				math_to_plain(math_parse(txt, allocator), &msb)
				if strings.builder_len(msb) > 0 do txt = strings.to_string(msb)
				flags = (flags - {.Math}) + {.Italic}
			} else if .Footnote in flags {
				txt = fmt.aprintf("[%s]", txt, allocator = allocator)
			}
			push_span(out, prev_ws, total_bytes, txt, flags, allocator)
		}
	}

	for &blk in doc.blocks {
		if total_bytes >= MSG_RAIL_SPAN_BUDGET do break
		switch blk.kind {
		case .Paragraph, .Blockquote, .Footnote_Def:
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			if len(spans) > 0 {
				push_sep(&out, &prev_ws, &total_bytes)
				push_spans(&out, &prev_ws, &total_bytes, spans, {}, allocator)
			}
		case .Heading:
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			if len(spans) > 0 {
				push_sep(&out, &prev_ws, &total_bytes)
				push_spans(&out, &prev_ws, &total_bytes, spans, {.Bold}, allocator)
			}
		case .List_Item:
			spans := doc.spans[blk.span_start:blk.span_start + blk.span_count]
			if len(spans) > 0 {
				push_sep(&out, &prev_ws, &total_bytes)
				if blk.ordered {
					push_span(&out, &prev_ws, &total_bytes, fmt.aprintf("%d. ", blk.order_num, allocator = allocator), {}, allocator)
				} else {
					push_span(&out, &prev_ws, &total_bytes, "• ", {}, allocator)
				}
				push_spans(&out, &prev_ws, &total_bytes, spans, {}, allocator)
			}
		case .Code_Fence:
			csb := strings.builder_make(allocator)
			for ci in 0 ..< blk.line_count {
				ln := strings.trim_space(doc.code_lines[blk.line_start + ci])
				if len(ln) == 0 do continue
				if strings.builder_len(csb) > 0 do strings.write_byte(&csb, ' ')
				strings.write_string(&csb, ln)
				if strings.builder_len(csb) >= MSG_RAIL_SPAN_BUDGET - total_bytes do break
			}
			if strings.builder_len(csb) > 0 {
				push_sep(&out, &prev_ws, &total_bytes)
				push_span(&out, &prev_ws, &total_bytes, strings.to_string(csb), {.Code}, allocator)
			}
		case .Table:
			for ci in 0 ..< blk.table_cols * blk.table_rows {
				if total_bytes >= MSG_RAIL_SPAN_BUDGET do break
				k := blk.cell_start + ci
				if k >= len(doc.table_cell_spans) do break
				r := doc.table_cell_spans[k]
				if r.count > 0 {
					push_sep(&out, &prev_ws, &total_bytes)
					push_spans(&out, &prev_ws, &total_bytes, doc.spans[r.start:r.start + r.count], {}, allocator)
				}
			}
		case .Visual:
			vd := visual_parse_lines(doc.code_lines[blk.line_start:blk.line_start + blk.line_count], blk.fence_open, context.temp_allocator)
			lbl := len(vd.title) > 0 ? vd.title : "Visual"
			push_sep(&out, &prev_ws, &total_bytes)
			push_span(&out, &prev_ws, &total_bytes, strings.clone(lbl, allocator), {}, allocator)
		case .Mermaid:
			push_sep(&out, &prev_ws, &total_bytes)
			push_span(&out, &prev_ws, &total_bytes, "Diagram", {}, allocator)
		case .Details:
			if len(blk.lang) > 0 {
				push_sep(&out, &prev_ws, &total_bytes)
				push_span(&out, &prev_ws, &total_bytes, blk.lang, {}, allocator)
			}
		case .Image:
			if len(blk.lang) > 0 {
				push_sep(&out, &prev_ws, &total_bytes)
				push_span(&out, &prev_ws, &total_bytes, blk.lang, {}, allocator)
			}
		case .Math_Block:
			msb := strings.builder_make(allocator)
			math_to_plain(math_parse(blk.url, allocator), &msb)
			mtxt := strings.builder_len(msb) > 0 ? strings.to_string(msb) : blk.url
			if len(mtxt) > 0 {
				push_sep(&out, &prev_ws, &total_bytes)
				push_span(&out, &prev_ws, &total_bytes, mtxt, {.Italic}, allocator)
			}
		case .Thematic_Break:
		}
	}

	for len(out) > 0 {
		last := &out[len(out) - 1]
		if .Code in last.flags || .Kbd in last.flags do break
		trimmed := strings.trim_right(last.text, " ")
		if len(trimmed) == 0 {
			pop(&out)
		} else {
			last.text = trimmed
			break
		}
	}
	return out[:]
}

@(private = "file")
msg_rail_spans_tail :: proc(spans: []Words_Span, limit: int, allocator: mem.Allocator) -> []Words_Span {
	total := 0
	for sp in spans do total += len(sp.text)
	if total <= limit do return nil

	// Find a word boundary between 65% and 100% of `limit` across the flattened visible text.
	min_b := (limit * 65) / 100
	cut := limit
	off := 0
	for sp in spans {
		sp_end := off + len(sp.text)
		if sp_end > limit {
			in_sp := limit - off
			for in_sp > 0 && (sp.text[in_sp] & 0xC0) == 0x80 do in_sp -= 1
			cut = off + in_sp
			if (.Code in sp.flags || .Kbd in sp.flags) && off >= min_b {
				cut = off
			}
			break
		}
		off = sp_end
	}
	best_space := -1
	off = 0
	for sp in spans {
		is_code := (.Code in sp.flags) || (.Kbd in sp.flags)
		if !is_code {
			for i := 0; i < len(sp.text); i += 1 {
				pos := off + i
				if pos >= cut do break
				if pos >= min_b && sp.text[i] == ' ' do best_space = pos + 1
			}
		}
		off += len(sp.text)
		if off >= cut do break
	}
	if best_space > 0 do cut = best_space

	tail := make([dynamic]Words_Span, 0, len(spans), allocator)
	off = 0
	trimming := true
	for sp in spans {
		sp_end := off + len(sp.text)
		if sp_end <= cut {
			off = sp_end
			continue
		}
		s := sp.text
		if off < cut do s = s[cut - off:]
		off = sp_end
		if trimming {
			if .Code in sp.flags || .Kbd in sp.flags {
				trimming = false
			} else {
				s = strings.trim_left(s, " ")
				if len(s) == 0 do continue
				trimming = false
			}
		}
		append(&tail, Words_Span{text = s, flags = sp.flags})
	}
	return tail[:]
}

// Inline Markdown spans for the hover card's title and description.
// With no reply yet, a long prompt spills its remainder into `desc`.
msg_rail_item_spans :: proc(it: ^Msg_Rail_Item, allocator := context.temp_allocator) -> (title, desc: []Words_Span) {
	title = msg_rail_md_spans(it.text, allocator)
	if len(title) == 0 {
		fb := make([]Words_Span, 1, allocator)
		fb[0] = Words_Span{text = "Message"}
		title = fb
	}
	desc = msg_rail_md_spans(it.reply, allocator)
	if len(desc) == 0 {
		desc = msg_rail_spans_tail(title, MSG_PREVIEW_TITLE_LIMIT, allocator)
	}
	return
}

// The prompt (cut at a word) over the start of its reply; with no reply yet, over the rest of
// a long prompt.
msg_rail_preview :: proc(it: ^Msg_Rail_Item) -> (p: Msg_Rail_Preview) {
	title_spans, desc_spans := msg_rail_item_spans(it, context.temp_allocator)
	join_into :: proc(spans: []Words_Span, dst: []u8) -> string {
		n := 0
		for sp in spans {
			if n >= len(dst) do break
			k := min(len(sp.text), len(dst) - n)
			copy(dst[n:n + k], sp.text[:k])
			n += k
		}
		return string(dst[:n])
	}
	clean_buf, desc_buf: [512]u8
	clean := join_into(title_spans, clean_buf[:])
	desc := join_into(desc_spans, desc_buf[:])
	p.label_len = msg_scroller_truncate(clean, MSG_PREVIEW_TITLE_LIMIT, p.label_buf[:])
	if len(desc) > 0 {
		p.desc_len = msg_scroller_truncate(desc, MSG_PREVIEW_DESC_LIMIT, p.desc_buf[:])
	}
	return
}

@(private = "file")
Msg_Rail_Tok_Kind :: enum u8 {
	Word,
	Space,
	Code,
}

@(private = "file")
Msg_Rail_Tok :: struct {
	kind:   Msg_Rail_Tok_Kind,
	text:   string,
	flags:  Words_Inline_Flags,
	style:  Font_Style,
	pt:     f32,
	col:    Color,
	w:      f32,
	pill_w: f32,
	pad_x:  f32,
	gap_l:  f32,
}

@(private = "file")
msg_rail_span_style :: proc(
	flags: Words_Inline_Flags,
	size_pt: f32,
	base_style: Font_Style,
	base_col: Color,
	th: ^Theme,
	alpha: f32,
) -> (style: Font_Style, pt: f32, col: Color) {
	is_code := (.Code in flags) || (.Kbd in flags)
	is_bold := .Bold in flags
	is_ital := .Italic in flags
	is_link := .Link in flags

	if is_code {
		style = .Mono
		pt = max(9.5, size_pt - 1.0)
	} else {
		pt = size_pt
		if is_bold && is_ital {
			style = .Bold_Italic
		} else if is_bold {
			style = (base_style == .Medium || base_style == .Semibold || base_style == .Bold) ? .Bold : .Semibold
		} else if is_ital {
			style = .Italic
		} else {
			style = base_style
		}
	}

	col = base_col
	if is_link {
		col = theme_tok(th, .Link)
		col[3] *= alpha
	} else if (is_bold || is_code) && base_style == .Regular {
		col = th.text_secondary
		col[3] *= alpha
	}
	return
}

@(private = "file")
msg_rail_fit_prefix :: proc(s: string, avail_w, size_pt: f32, style: Font_Style) -> int {
	if len(s) == 0 || avail_w <= 0 do return 0
	if measure_text(s, size_pt, style) <= avail_w do return len(s)
	best := 0
	lo, hi := 0, len(s)
	for lo < hi {
		mid := (lo + hi + 1) / 2
		for mid > 0 && mid < len(s) && (s[mid] & 0xC0) == 0x80 do mid -= 1
		if mid <= lo {
			_, sz := utf8.decode_rune_in_string(s[lo:])
			mid = lo + max(1, sz)
			if mid > hi do break
		}
		if measure_text(s[:mid], size_pt, style) <= avail_w {
			lo = mid
			best = mid
		} else {
			hi = mid - 1
			for hi > lo && hi < len(s) && (s[hi] & 0xC0) == 0x80 do hi -= 1
		}
	}
	return best
}

// Draws (or measures when `dl == nil`) inline Markdown spans into at most `max_lines` wrapped
// rows inside (x, y, max_w), keeping punctuation attached to adjacent inline code/bold spans and
// placing a clean trailing "…" when content overflows.
draw_msg_rail_spans :: proc(
	dl: ^Draw_List,
	spans: []Words_Span,
	x, y, max_w, size_pt, line_h: f32,
	max_lines: int,
	base_style: Font_Style,
	base_col: Color,
	th: ^Theme,
	alpha: f32,
) -> (lines_used: int, truncated: bool) {
	if len(spans) == 0 || max_w <= 0 || max_lines <= 0 do return 0, false

	toks := make([dynamic]Msg_Rail_Tok, 0, 32, context.temp_allocator)
	for sp in spans {
		if len(sp.text) == 0 do continue
		style, pt, col := msg_rail_span_style(sp.flags, size_pt, base_style, base_col, th, alpha)
		if .Code in sp.flags || .Kbd in sp.flags {
			pad_x: f32 = 3.0
			tw := measure_text(sp.text, pt, .Mono)
			pw := tw + pad_x * 2.0
			append(&toks, Msg_Rail_Tok{
				kind   = .Code,
				text   = sp.text,
				flags  = sp.flags,
				style  = .Mono,
				pt     = pt,
				col    = col,
				w      = pw,
				pill_w = pw,
				pad_x  = pad_x,
			})
			continue
		}
		rem := sp.text
		for len(rem) > 0 {
			end := 0
			is_ws := rem[0] == ' '
			if is_ws {
				for end < len(rem) && rem[end] == ' ' do end += 1
			} else {
				for end < len(rem) && rem[end] != ' ' do end += 1
			}
			part := rem[:end]
			rem = rem[end:]
			append(&toks, Msg_Rail_Tok{
				kind  = is_ws ? .Space : .Word,
				text  = part,
				flags = is_ws ? {} : sp.flags,
				style = is_ws ? base_style : style,
				pt    = is_ws ? size_pt : pt,
				col   = col,
				w     = measure_text(part, is_ws ? size_pt : pt, is_ws ? base_style : style),
			})
		}
	}
	if len(toks) == 0 do return 0, false

	// Give inline code pills a hairline gap against adjacent parens/brackets, while keeping
	// trailing punctuation (.,;:!?) tight so it never reads like a stray space.
	is_tight_punct :: proc(s: string) -> bool {
		if len(s) == 0 do return false
		switch s[0] {
		case '.', ',', ';', ':', '!', '?':
			return true
		}
		return false
	}
	for i in 0 ..< len(toks) {
		if toks[i].kind != .Code do continue
		gl: f32 = (i > 0 && toks[i - 1].kind != .Space) ? 0.5 : 0.0
		gr: f32 = (i + 1 < len(toks) && toks[i + 1].kind != .Space && !is_tight_punct(toks[i + 1].text)) ? 0.5 : 0.0
		toks[i].gap_l = gl
		toks[i].w = gl + toks[i].pill_w + gr
	}

	// Keep list bullets ("•") attached to the word after them so a bullet never strands at line end.
	cluster_end :: proc(toks: []Msg_Rail_Tok, start: int) -> int {
		ce := start
		for ce < len(toks) && toks[ce].kind != .Space do ce += 1
		if ce == start + 1 && toks[start].kind == .Word && toks[start].text == "•" && ce + 1 < len(toks) && toks[ce].kind == .Space {
			ce += 1
			for ce < len(toks) && toks[ce].kind != .Space do ce += 1
		}
		return ce
	}

	old_clip: Rect
	if dl != nil {
		old_clip = clip_push(dl, Rect{x, y, max_w, f32(max_lines) * line_h})
	}
	defer if dl != nil {
		dl.clip = old_clip
	}

	draw_tok :: proc(dl: ^Draw_List, tk: Msg_Rail_Tok, tx, ly, line_h, right_limit: f32, th: ^Theme, alpha: f32) {
		if dl == nil || tk.kind == .Space do return
		if tk.kind == .Code {
			pill_h := min(line_h - 1.5, tk.pt + 3.5)
			pill_y := ly + math.round((line_h - pill_h) * 0.5)
			pw := min(tk.pill_w, max(0.0, right_limit - (tx + tk.gap_l)))
			pill_r := Rect{tx + tk.gap_l, pill_y, pw, pill_h}
			pill_bg := Color{th.text[0], th.text[1], th.text[2], (th.dark ? f32(0.11) : f32(0.065)) * alpha}
			draw_rect(dl, pill_r, pill_bg, 3.5)
			inner := max(0.0, pw - tk.pad_x * 2.0)
			if pw < tk.pill_w - 0.5 {
				draw_text_ellipsized(dl, tk.text, pill_r.x + tk.pad_x, pill_r, inner, tk.pt, tk.col, .Mono)
			} else {
				draw_text_centered_y(dl, tk.text, pill_r.x + tk.pad_x, pill_r, tk.pt, tk.col, .Mono)
			}
			return
		}
		avail := max(0.0, right_limit - tx)
		draw_text_centered_y(dl, tk.text, tx, Rect{tx, ly, avail, line_h}, tk.pt, tk.col, tk.style)
		if .Strike in tk.flags {
			scol := tk.col
			scol[3] *= 0.72
			draw_rect(dl, Rect{tx, ly + line_h * 0.54, min(tk.w, avail), 1.0}, scol)
		}
	}

	ti := 0
	right_limit := x + max_w

	// 1. Non-final lines: pack whole space-delimited clusters so punctuation stays attached to spans.
	for line in 0 ..< max_lines - 1 {
		for ti < len(toks) && toks[ti].kind == .Space do ti += 1
		if ti >= len(toks) do return lines_used, false
		lines_used = line + 1
		ly := y + f32(line) * line_h
		cx: f32 = 0

		for ti < len(toks) {
			if toks[ti].kind == .Space {
				ce := cluster_end(toks[:], ti + 1)
				if ce == ti + 1 {
					ti = ce
					break
				}
				cw := toks[ti].w
				for k in ti + 1 ..< ce do cw += toks[k].w
				if cx + cw <= max_w {
					cx += toks[ti].w
					for k in ti + 1 ..< ce {
						draw_tok(dl, toks[k], x + cx, ly, line_h, right_limit, th, alpha)
						cx += toks[k].w
					}
					ti = ce
				} else {
					ti += 1
					break
				}
			} else {
				ce := cluster_end(toks[:], ti)
				cw: f32 = 0
				for k in ti ..< ce do cw += toks[k].w
				if cx + cw <= max_w {
					for k in ti ..< ce {
						tk := toks[k]
						if cx == 0 && tk.kind == .Code && tk.gap_l > 0 {
							tk.w -= tk.gap_l
							tk.gap_l = 0
						}
						draw_tok(dl, tk, x + cx, ly, line_h, right_limit, th, alpha)
						cx += tk.w
					}
					ti = ce
				} else {
					// Single cluster wider than `max_w` at line start: place fitting tokens or split the word.
					for ti < ce {
						tk := &toks[ti]
						if cx == 0 && tk.kind == .Code && tk.gap_l > 0 {
							tk.w -= tk.gap_l
							tk.gap_l = 0
						}
						if cx + tk.w <= max_w {
							draw_tok(dl, tk^, x + cx, ly, line_h, right_limit, th, alpha)
							cx += tk.w
							ti += 1
						} else if cx == 0 {
							if tk.kind == .Code {
								draw_tok(dl, tk^, x, ly, line_h, right_limit, th, alpha)
								ti += 1
							} else {
								cut := msg_rail_fit_prefix(tk.text, max_w, tk.pt, tk.style)
								if cut == 0 {
									_, sz := utf8.decode_rune_in_string(tk.text)
									cut = max(1, sz)
								}
								part := tk^
								part.text = tk.text[:cut]
								part.w = measure_text(part.text, part.pt, part.style)
								draw_tok(dl, part, x, ly, line_h, right_limit, th, alpha)
								tk.text = tk.text[cut:]
								tk.w = measure_text(tk.text, tk.pt, tk.style)
								if len(tk.text) == 0 do ti += 1
							}
							break
						} else {
							break
						}
					}
					break
				}
			}
		}
	}

	// 2. Final line: draw verbatim if all remaining tokens fit; otherwise reserve room for "…".
	for ti < len(toks) && toks[ti].kind == .Space do ti += 1
	if ti >= len(toks) do return lines_used, false

	end_ti := len(toks)
	for end_ti > ti && toks[end_ti - 1].kind == .Space do end_ti -= 1
	if end_ti <= ti do return lines_used, false

	lines_used = max_lines
	ly := y + f32(max_lines - 1) * line_h

	if toks[ti].kind == .Code && toks[ti].gap_l > 0 {
		toks[ti].w -= toks[ti].gap_l
		toks[ti].gap_l = 0
	}

	rem_total: f32 = 0
	for k in ti ..< end_ti do rem_total += toks[k].w

	if rem_total <= max_w {
		cx: f32 = 0
		for k in ti ..< end_ti {
			draw_tok(dl, toks[k], x + cx, ly, line_h, right_limit, th, alpha)
			cx += toks[k].w
		}
		return lines_used, false
	}

	ell :: "…"
	ell_w := measure_text(ell, size_pt, base_style)
	avail := max(0.0, max_w - ell_w)
	cx: f32 = 0
	last_non_ws_x: f32 = 0
	drew_ell := false

	for k in ti ..< end_ti {
		tk := toks[k]
		if tk.kind == .Space {
			if cx + tk.w <= avail {
				cx += tk.w
				continue
			}
			break
		}
		if cx + tk.w <= avail {
			draw_tok(dl, tk, x + cx, ly, line_h, right_limit, th, alpha)
			cx += tk.w
			last_non_ws_x = cx
			continue
		}
		if tk.kind == .Code {
			code_ell_w := measure_text(ell, tk.pt, .Mono)
			inner_budget := max_w - cx - tk.gap_l - tk.pad_x * 2.0 - code_ell_w
			if inner_budget >= 14.0 || last_non_ws_x == 0 {
				cut := msg_rail_fit_prefix(tk.text, max(0.0, inner_budget), tk.pt, .Mono)
				if cut > 0 {
					pref := tk.text[:cut]
					pw := min(max_w - cx - tk.gap_l, measure_text(pref, tk.pt, .Mono) + code_ell_w + tk.pad_x * 2.0)
					if dl != nil {
						pill_h := min(line_h - 1.5, tk.pt + 3.5)
						pill_y := ly + math.round((line_h - pill_h) * 0.5)
						pill_r := Rect{x + cx + tk.gap_l, pill_y, pw, pill_h}
						pill_bg := Color{th.text[0], th.text[1], th.text[2], (th.dark ? f32(0.11) : f32(0.065)) * alpha}
						draw_rect(dl, pill_r, pill_bg, 3.5)
						w1 := draw_text_centered_y(dl, pref, pill_r.x + tk.pad_x, pill_r, tk.pt, tk.col, .Mono)
						draw_text_centered_y(dl, ell, pill_r.x + tk.pad_x + w1, pill_r, tk.pt, tk.col, .Mono)
					}
					drew_ell = true
				}
			}
			break
		}
		rem_w := max(0.0, avail - cx)
		cut := msg_rail_fit_prefix(tk.text, rem_w, tk.pt, tk.style)
		if cut > 0 {
			part := tk
			part.text = tk.text[:cut]
			part.w = measure_text(part.text, part.pt, part.style)
			draw_tok(dl, part, x + cx, ly, line_h, right_limit, th, alpha)
			last_non_ws_x = cx + part.w
		}
		break
	}

	if !drew_ell && dl != nil {
		draw_text_centered_y(dl, ell, x + last_non_ws_x, Rect{x, ly, max_w, line_h}, size_pt, base_col, base_style)
	}
	return lines_used, true
}

// Ticks for `n` prompts in a rail `avail_h` tall.
msg_rail_mark_count :: proc(n: int, avail_h: f32) -> int {
	if n <= 1 do return n
	return min(n, MSG_RAIL_MARKS, max(2, int(avail_h / MSG_RAIL_STEP_MIN)))
}

// The tick nearest the prompt's own place on the rail, and back.
msg_rail_mark_of_item :: proc(item, n, marks: int) -> int {
	if item < 0 || marks >= n || n <= 1 do return item
	return int(math.round(f32(item) / f32(n - 1) * f32(marks - 1)))
}

// Exact beui.dev hover pyramid scale falloff by index distance from displayed tick
msg_rail_tick_target_scale :: proc(idx, displayed_idx: int) -> f32 {
	if displayed_idx < 0 do return 0.25
	d := abs(idx - displayed_idx)
	switch d {
	case 0: return 1.00
	case 1: return 0.68
	case 2: return 0.44
	case:   return 0.25
	}
}

// The prompt being read: the first one in view, else the one whose reply fills the view.
msg_scroller_compute_active :: proc(ms: ^Message_Scroller_State, scroll_off, content_h, vp_h: f32) -> int {
	if len(ms.items) == 0 do return -1
	if scroll_off <= MSG_FOLLOW_THRESHOLD do return 0
	if content_h - scroll_off - vp_h <= MSG_FOLLOW_THRESHOLD do return len(ms.items) - 1
	before := 0
	for it, i in ms.items {
		if it.y_doc >= scroll_off - 1.0 do return it.y_doc < scroll_off + vp_h ? i : before
		before = i
	}
	return before
}

// Programmatic jump to a specific rail item (smooth critically-damped spring scroll!)
msg_scroller_jump_to_item :: proc(
	ms: ^Message_Scroller_State,
	item_idx: int,
	cur_scroll_off, content_h, vp_h: f32,
	auto_scroll: ^bool,
) {
	if item_idx < 0 || item_idx >= len(ms.items) do return
	max_off := max(0.0, content_h - vp_h)
	target := clamp(ms.items[item_idx].y_doc - 16.0, 0.0, max_off)
	at_end := target >= max_off - 0.5 // the prompt is on the last screen
	ms.active_idx = item_idx
	ms.scroll_anim_sp = Spring{value = cur_scroll_off, target = target, vel = ms.scroll_target_active ? ms.scroll_anim_sp.vel : 0}
	ms.scroll_target_active = true
	ms.scroll_target_y = target
	ms.at_live_edge = at_end
	ms.to_end = at_end
	if auto_scroll != nil {
		auto_scroll^ = at_end
	}
}

msg_scroller_jump_to_latest :: proc(
	ms: ^Message_Scroller_State,
	cur_scroll_off, content_h, vp_h: f32,
	auto_scroll: ^bool,
) {
	max_off := max(0.0, content_h - vp_h)
	ms.scroll_anim_sp = Spring{value = cur_scroll_off, target = max_off, vel = ms.scroll_target_active ? ms.scroll_anim_sp.vel : 0}
	ms.scroll_target_active = true
	ms.scroll_target_y = max_off
	ms.at_live_edge = true
	ms.to_end = true
	if len(ms.items) > 0 do ms.active_idx = len(ms.items) - 1
	if auto_scroll != nil {
		auto_scroll^ = true
	}
}

// Intent-based release: user scroll immediately cancels programmatic spring scroll so we never fight the user!
msg_scroller_on_user_scroll :: proc(ms: ^Message_Scroller_State) {
	ms.scroll_target_active = false
	ms.scrubbing = false
}

// Advances programmatic spring scroll if active; returns true while animating.
msg_scroller_step_scroll :: proc(
	ms: ^Message_Scroller_State,
	sa: ^Scroll_Area,
	vp_h, dt: f32,
) -> bool {
	if !ms.scroll_target_active do return false
	max_off := max(0.0, sa.content_h - vp_h)
	if ms.to_end do ms.scroll_target_y = max_off
	ms.scroll_target_y = clamp(ms.scroll_target_y, 0.0, max_off)
	ms.scroll_anim_sp.target = ms.scroll_target_y
	moving := spring_step(&ms.scroll_anim_sp, dt, 0.14, eps = SPRING_EPS_PX)
	sa.offset = clamp(ms.scroll_anim_sp.value, 0.0, max_off)
	if !moving {
		sa.offset = ms.scroll_target_y
		ms.scroll_target_active = false
		return false
	}
	return true
}

// Computes exact right-edge rail geometry inside `vp`
msg_scroller_layout :: proc(ms: ^Message_Scroller_State, vp: Rect, content_h: f32) {
	ms.overflowing = (content_h > vp.h + 1.0) && (len(ms.items) > 1)
	avail_h := max(40.0, vp.h - 64.0)
	ms.mark_count = msg_rail_mark_count(len(ms.items), avail_h)
	if ms.mark_count <= 0 {
		ms.rail_rect = {}
		ms.tick_step = MSG_RAIL_STEP
		ms.tick_y0 = vp.y + vp.h * 0.5
	} else {
		step := clamp(avail_h / f32(ms.mark_count), MSG_RAIL_STEP_MIN, MSG_RAIL_STEP)
		total_h := f32(ms.mark_count) * step
		y0 := vp.y + (vp.h - total_h) * 0.5
		ms.tick_step = step
		ms.tick_y0 = y0
		// A 30 pt wide column to aim at, against the right edge of the chat
		ms.rail_rect = Rect{vp.x + vp.w - 32.0, y0 - 8.0, 30.0, total_h + 16.0}
	}

	// Floating circular 32x32 Jump-to-Latest button centered at bottom of chat viewport!
	btn_sz: f32 = 32.0
	ms.jump_btn_r = Rect{
		vp.x + (vp.w - btn_sz) * 0.5,
		vp.y + vp.h - btn_sz - 4.0, // just above the floating composer stack (vp ends 12 pt above it)
		btn_sz,
		btn_sz,
	}
}

// The prompt at pointer Y. Ticks that stand for several prompts split their height between them.
msg_scroller_item_at_y :: proc(ms: ^Message_Scroller_State, my: f32) -> int {
	n := len(ms.items)
	if n == 0 || ms.tick_step <= 0.1 do return -1
	pos := (my - ms.tick_y0) / ms.tick_step
	if ms.mark_count >= n do return clamp(int(math.floor(pos)), 0, n - 1)
	prog := (pos - 0.5) / f32(ms.mark_count - 1)
	return clamp(int(math.round(prog * f32(n - 1))), 0, n - 1)
}

// Handles pointer down / move / up on Preview Rail & Jump-to-Latest button.
// Returns true if the event was consumed (preventing text selection start underneath).
msg_scroller_handle_event :: proc(
	ms: ^Message_Scroller_State,
	ev: Event,
	vp: Rect,
	sa: ^Scroll_Area,
	auto_scroll: ^bool,
	blocked: bool,
) -> bool {
	if blocked {
		ms.scrubbing = false
		return false
	}
	msg_scroller_layout(ms, vp, sa.content_h)

	if ev.kind == .Mouse_Down {
		// 1. Jump-to-Latest circular button
		if ms.jump_vis_sp.value > 0.2 && rect_contains(ms.jump_btn_r, ev.x, ev.y) {
			msg_scroller_jump_to_latest(ms, sa.offset, sa.content_h, vp.h, auto_scroll)
			return true
		}
		// 2. Preview Rail tick click / start scrub!
		if ms.overflowing && rect_contains(ms.rail_rect, ev.x, ev.y) {
			idx := msg_scroller_item_at_y(ms, ev.y)
			if idx >= 0 {
				ms.hovered_idx = idx
				ms.last_hovered_idx = idx
				ms.scrubbing = true
				msg_scroller_jump_to_item(ms, idx, sa.offset, sa.content_h, vp.h, auto_scroll)
				return true
			}
		}
	} else if ev.kind == .Mouse_Move {
		if ms.scrubbing && ms.overflowing {
			idx := msg_scroller_item_at_y(ms, ev.y)
			if idx >= 0 && idx != ms.hovered_idx {
				ms.hovered_idx = idx
				ms.last_hovered_idx = idx
				msg_scroller_jump_to_item(ms, idx, sa.offset, sa.content_h, vp.h, auto_scroll)
			}
			return true
		}
	} else if ev.kind == .Mouse_Up {
		if ms.scrubbing {
			ms.scrubbing = false
			return true
		}
	}
	return false
}

// Renders Preview Rail (hover pyramid ticks + gliding floating destination preview card)
// AND the floating Jump-to-Latest (`↓`) button! Returns true while springs are in motion.
draw_message_scroller_overlay :: proc(
	dl: ^Draw_List,
	ms: ^Message_Scroller_State,
	vp: Rect,
	sa: ^Scroll_Area,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	dt: f32,
) -> (anim: bool, cursor_pointer: bool) {
	msg_scroller_layout(ms, vp, sa.content_h)

	max_off := max(0.0, sa.content_h - vp.h)
	dist_end := max(0.0, max_off - sa.offset)
	ms.at_live_edge = (dist_end <= MSG_FOLLOW_THRESHOLD)
	if !ms.scroll_target_active {
		ms.active_idx = msg_scroller_compute_active(ms, sa.offset, sa.content_h, vp.h)
	}

	// Detect hover over rail ticks & jump button
	if !blocked && ms.overflowing && (ms.scrubbing || rect_contains(ms.rail_rect, mx, my)) {
		idx := msg_scroller_item_at_y(ms, my)
		ms.hovered_idx = idx
		if idx >= 0 {
			ms.last_hovered_idx = idx
			cursor_pointer = true
		}
	} else if !ms.scrubbing {
		ms.hovered_idx = -1
	}

	show_jump := (max_off > MSG_FOLLOW_THRESHOLD) && !ms.at_live_edge
	ms.jump_vis_sp.target = show_jump ? 1.0 : 0.0
	anim |= spring_step(&ms.jump_vis_sp, dt, 0.14)

	ms.jump_hovered = !blocked && ms.jump_vis_sp.value > 0.25 && rect_contains(ms.jump_btn_r, mx, my)
	if ms.jump_hovered do cursor_pointer = true

	ms.rail_vis_sp.target = ms.overflowing ? 1.0 : 0.0
	anim |= spring_step(&ms.rail_vis_sp, dt, 0.16)

	// 1. Codex-style Preview Rail (right-edge hover pyramid + gliding preview card!)
	rail_alpha := clamp(ms.rail_vis_sp.value, 0.0, 1.0)
	if rail_alpha > 0.01 && len(ms.items) > 1 {
		n_items := len(ms.items)
		active_mark := msg_rail_mark_of_item(ms.active_idx, n_items, ms.mark_count)
		shown_mark := ms.hovered_idx >= 0 ? msg_rail_mark_of_item(ms.hovered_idx, n_items, ms.mark_count) : active_mark
		max_tick_w: f32 = 18.0
		tick_right_x := vp.x + vp.w - 10.0

		for i in 0 ..< ms.mark_count {
			ms.tick_scale_sp[i].target = msg_rail_tick_target_scale(i, shown_mark)
			anim |= spring_step(&ms.tick_scale_sp[i], dt, 0.14)

			sc := clamp(ms.tick_scale_sp[i].value, 0.20, 1.05)
			tw := max(3.5, max_tick_w * sc)
			ty := ms.tick_y0 + (f32(i) + 0.5) * ms.tick_step
			is_hi := (i == shown_mark)
			is_act := (i == active_mark)

			// Smooth color interpolation from muted resting tick to bright foreground on active/hovered peak!
			t_bright := clamp((sc - 0.25) / 0.75, 0.0, 1.0)
			if is_hi do t_bright = 1.0
			else if is_act do t_bright = max(t_bright, 0.55)

			base_c := th.text_muted
			hi_c := th.text
			col := Color{
				base_c[0] + (hi_c[0] - base_c[0]) * t_bright,
				base_c[1] + (hi_c[1] - base_c[1]) * t_bright,
				base_c[2] + (hi_c[2] - base_c[2]) * t_bright,
				(0.38 + 0.62 * t_bright) * rail_alpha,
			}
			tick_h: f32 = is_hi ? 2.0 : 1.5
			draw_rect(dl, Rect{tick_right_x - tw, math.round(ty - tick_h * 0.5), tw, tick_h}, col, tick_h * 0.5)
		}

		// Floating Destination Preview Card (glides smoothly along Y beside hovered tick!)
		card_show := (ms.hovered_idx >= 0)
		ms.card_vis_sp.target = card_show ? 1.0 : 0.0
		anim |= spring_step(&ms.card_vis_sp, dt, 0.13)

		card_alpha := clamp(ms.card_vis_sp.value, 0.0, 1.0) * rail_alpha
		show_idx := (ms.hovered_idx >= 0) ? ms.hovered_idx : ms.last_hovered_idx
		if card_alpha > 0.01 && show_idx >= 0 && show_idx < len(ms.items) {
			title_spans, desc_spans := msg_rail_item_spans(&ms.items[show_idx], context.temp_allocator)
			card_w := min(f32(260.0), max(160.0, vp.w - 64.0))
			has_desc := len(desc_spans) > 0
			card_h: f32 = has_desc ? 78.0 : 36.0

			tick_cy := ms.tick_y0 + (f32(msg_rail_mark_of_item(show_idx, n_items, ms.mark_count)) + 0.5) * ms.tick_step
			desired_y := clamp(tick_cy - card_h * 0.5, vp.y + 8.0, max(vp.y + 8.0, vp.y + vp.h - card_h - 8.0))
			if !ms.card_y_initialized || ms.card_vis_sp.value < 0.05 {
				ms.card_y_sp = spring_init(desired_y)
				ms.card_y_initialized = true
			}
			ms.card_y_sp.target = desired_y
			anim |= spring_step(&ms.card_y_sp, dt, 0.14, eps = SPRING_EPS_PX)

			slide_x := (1.0 - card_alpha) * 6.0
			card_r := Rect{
				vp.x + vp.w - 36.0 - card_w + slide_x,
				ms.card_y_sp.value,
				card_w,
				card_h,
			}

			// Elevated translucent floating card (`bg-card border-border rounded-2xl shadow-sm`)
			sh_a := (th.dark ? f32(0.42) : f32(0.11)) * card_alpha
			draw_shadow(dl, card_r, 14.0, 22.0, 7.0, Color{0, 0, 0, sh_a})
			card_fill := surface_color(th, th.dark ? 3 : 2)
			card_fill[3] = card_alpha // opaque: it sits over chat text
			bdr_col := th.border_strong
			bdr_col[3] *= card_alpha
			draw_rect(dl, card_r, card_fill, 14.0, bdr_col, 1.0)

			// Which prompt this is, top right ("3 / 12")
			idx_buf: [24]u8
			idx_str := fmt.bprintf(idx_buf[:], "%d / %d", show_idx + 1, len(ms.items))
			idx_w := measure_text(idx_str, 10.5, .Mono)

			title_col := th.text
			title_col[3] *= card_alpha
			idx_col := th.text_muted
			idx_col[3] *= 0.78 * card_alpha

			inner_x := card_r.x + 12.0
			inner_w := max(40.0, card_r.w - 24.0)
			title_w := max(40.0, inner_w - idx_w - 10.0)
			_, _ = draw_msg_rail_spans(dl, title_spans, inner_x, card_r.y + 10.0, title_w, 12.0, 16.0, 1, .Medium, title_col, th, card_alpha)
			draw_text_right(dl, idx_str, Rect{inner_x, card_r.y + 10.0, inner_w, 16.0}, 0.0, 10.5, idx_col, .Mono)

			if has_desc {
				desc_col := th.text_muted
				desc_col[3] *= card_alpha
				_, _ = draw_msg_rail_spans(dl, desc_spans, inner_x, card_r.y + 32.0, inner_w, 11.5, 16.0, 2, .Regular, desc_col, th, card_alpha)
			}
		}
	} else {
		ms.card_vis_sp.target = 0.0
		anim |= spring_step(&ms.card_vis_sp, dt, 0.13)
	}

	// 2. Floating Jump-to-Latest circular button (`size-8 rounded-full`, rises in from bottom edge!)
	jump_a := clamp(ms.jump_vis_sp.value, 0.0, 1.0)
	if jump_a > 0.01 {
		rise_y := (1.0 - jump_a) * 8.0
		sc := 0.95 + 0.05 * jump_a
		bw := ms.jump_btn_r.w * sc
		bh := ms.jump_btn_r.h * sc
		br := Rect{
			ms.jump_btn_r.x + (ms.jump_btn_r.w - bw) * 0.5,
			ms.jump_btn_r.y + (ms.jump_btn_r.h - bh) * 0.5 + rise_y,
			bw,
			bh,
		}
		rad := bw * 0.5
		tip_hov(ms.jump_hovered, ms.jump_btn_r, tr(g_app.locale, .Tip_Jump_Latest))

		sh_a := (th.dark ? f32(0.22) : f32(0.08)) * jump_a
		draw_shadow(dl, br, rad, 8.0, 2.0, Color{0, 0, 0, sh_a})
		btn_fill := surface_color(th, ms.jump_hovered ? 4 : 3)
		btn_fill[3] = min(1.0, max(btn_fill[3], th.dark ? f32(0.95) : f32(0.98))) * jump_a
		btn_bdr := th.border_strong
		btn_bdr[3] *= jump_a
		draw_rect(dl, br, btn_fill, rad, btn_bdr, 1.0)

		ico_col := ms.jump_hovered ? th.text : th.text_secondary
		ico_col[3] *= jump_a
		draw_ui_icon(dl, .Arrow_Down, br.x + br.w * 0.5, br.y + br.h * 0.5, 14.5, ico_col)
	}

	return anim, cursor_pointer
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

@(test)
test_preview_rail_pyramid_and_active_message_tracking :: proc(t: ^testing.T) {
	// 1. Exact beui.dev pyramid scale falloff (1.00 / 0.68 / 0.44 / 0.25)
	testing.expect_value(t, msg_rail_tick_target_scale(3, 3), f32(1.00))
	testing.expect_value(t, msg_rail_tick_target_scale(2, 3), f32(0.68))
	testing.expect_value(t, msg_rail_tick_target_scale(4, 3), f32(0.68))
	testing.expect_value(t, msg_rail_tick_target_scale(1, 3), f32(0.44))
	testing.expect_value(t, msg_rail_tick_target_scale(5, 3), f32(0.44))
	testing.expect_value(t, msg_rail_tick_target_scale(0, 3), f32(0.25))
	testing.expect_value(t, msg_rail_tick_target_scale(6, 3), f32(0.25))

	// 2. Preview: the prompt over its reply
	ms: Message_Scroller_State
	defer delete(ms.items)
	msg_scroller_reset(&ms)
	msg_scroller_begin_frame(&ms)
	msg_scroller_record_item(&ms, 0, 10, 60, "Fix the scrollbar gutter bug", "I removed scrollbar-gutter: stable from Sidebar.tsx so it hides cleanly.")
	msg_scroller_record_item(&ms, 2, 360, 50, "Verify it on Safari", "Looks clean on Safari!")
	pv := msg_rail_preview(&ms.items[0])
	testing.expect_value(t, string(pv.label_buf[:pv.label_len]), "Fix the scrollbar gutter bug")
	testing.expect(t, strings.contains(string(pv.desc_buf[:pv.desc_len]), "scrollbar-gutter"), "the reply is the second line")

	// 3. The prompt being read: top, a long reply filling the view, the next prompt in view, the end
	testing.expect_value(t, msg_scroller_compute_active(&ms, 0, 1200, 200), 0)
	testing.expect_value(t, msg_scroller_compute_active(&ms, 120, 1200, 200), 0)
	testing.expect_value(t, msg_scroller_compute_active(&ms, 200, 1200, 200), 1)
	testing.expect_value(t, msg_scroller_compute_active(&ms, 1000, 1200, 200), 1)

	// 4. Jump to item + instant intent-based release on user scroll
	auto_s := true
	msg_scroller_jump_to_item(&ms, 1, 900, 1200, 200, &auto_s)
	testing.expect(t, ms.scroll_target_active, "jump activates smooth spring scroll")
	testing.expect_value(t, ms.scroll_target_y, f32(344.0)) // y_doc(360) - 16
	testing.expect(t, !auto_s, "jumping up releases live-edge follow")

	msg_scroller_on_user_scroll(&ms)
	testing.expect(t, !ms.scroll_target_active, "user wheel immediately releases programmatic scroll")
}

// A long chat never grows the rail past MSG_RAIL_MARKS ticks, and every prompt stays reachable.
@(test)
test_preview_rail_is_limited :: proc(t: ^testing.T) {
	ms: Message_Scroller_State
	defer delete(ms.items)
	vp := Rect{0, 0, 900, 700}
	for n in ([?]int{2, 19, 20, 21, 90, 130}) {
		msg_scroller_reset(&ms)
		for i in 0 ..< n do msg_scroller_record_item(&ms, i * 2, f32(i) * 400, 50, "q", "a")
		msg_scroller_layout(&ms, vp, f32(n) * 400)
		testing.expect_value(t, ms.mark_count, min(n, MSG_RAIL_MARKS))
		testing.expect(t, ms.rail_rect.h <= f32(MSG_RAIL_MARKS) * MSG_RAIL_STEP + 16.5, "the rail stays short")
		seen := 0
		last := -1
		for y := ms.rail_rect.y; y <= ms.rail_rect.y + ms.rail_rect.h; y += 0.5 {
			it := msg_scroller_item_at_y(&ms, y)
			testing.expect(t, it >= last, "moving down never goes back")
			if it != last do seen += 1
			last = it
		}
		testing.expectf(t, seen == n, "%d prompts: %d reachable", n, seen)
		for m in 0 ..< ms.mark_count {
			it := msg_scroller_item_at_y(&ms, ms.tick_y0 + (f32(m) + 0.5) * ms.tick_step)
			testing.expect_value(t, msg_rail_mark_of_item(it, n, ms.mark_count), m) // the tick under the pointer lights up
		}
	}
	// A short window draws fewer ticks rather than cramming or overflowing.
	msg_scroller_layout(&ms, Rect{0, 0, 900, 130}, 4000)
	testing.expect_value(t, ms.mark_count, 11)
	testing.expect(t, ms.rail_rect.h <= 130, "fits")
}

@(test)
test_text_field_macos_editing_shortcuts :: proc(t: ^testing.T) {
	f: Text_Field
	_ = field_append_text(&f, "hello world foo bar", true)
	testing.expect_value(t, field_str(&f), "hello world foo bar")

	// Option+Backspace deletes previous word ("bar")
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Backspace, mods = MOD_ALT})
	testing.expect_value(t, field_str(&f), "hello world foo ")

	// Option+Left jumps over "foo " -> inserts "baz " right before "foo"
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Left, mods = MOD_ALT})
	_ = field_append_text(&f, "baz ", false)
	testing.expect_value(t, field_str(&f), "hello world baz foo ")

	// Shift+Option+Left selects "baz " and Backspace deletes only the selection!
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Left, mods = MOD_ALT | MOD_SHIFT})
	testing.expect_value(t, field_selected_text(&f), "baz ")
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Backspace})
	testing.expect_value(t, field_str(&f), "hello world foo ")

	// Cmd+Right jumps to end, then Cmd+Backspace deletes current line cleanly
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Right, mods = MOD_CMD})
	_ = field_append_text(&f, "\nsecond line here", true)
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Backspace, mods = MOD_CMD})
	testing.expect_value(t, field_str(&f), "hello world foo \n")

	// Cmd+Left jumps to line start; Forward Delete + Option+Delete work cleanly
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Up})
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Left, mods = MOD_CMD})
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Delete, mods = MOD_ALT})
	testing.expect_value(t, field_str(&f), " world foo \n")
}

// "All selected" is read off the selection, so it can't disagree with it.
@(test)
test_text_field_select_all_is_the_selection :: proc(t: ^testing.T) {
	f: Text_Field
	field_select_all(&f)
	testing.expect(t, !field_all_selected(&f), "an empty field has nothing to select")
	_ = field_append_text(&f, "hello world", false)
	testing.expect(t, !field_all_selected(&f))
	field_select_all(&f)
	testing.expect(t, field_all_selected(&f))
	testing.expect_value(t, field_selected_text(&f), "hello world")

	// One character less, from either end, is not all of it.
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Left, mods = MOD_SHIFT})
	testing.expect(t, !field_all_selected(&f))
	testing.expect_value(t, field_selected_text(&f), "hello worl")

	// Selected backwards counts too.
	f.sel_anchor, f.cursor, f.cursor_active = f.len, 0, true
	testing.expect(t, field_all_selected(&f))

	// Typing over it leaves a caret after what was typed.
	_ = field_append_text(&f, "x", false)
	testing.expect_value(t, field_str(&f), "x")
	testing.expect(t, !field_all_selected(&f))
}
