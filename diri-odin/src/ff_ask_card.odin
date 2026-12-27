package diri

// Shared Fluid Functionalism `AskUserQuestions` card (`preset=qa9aa`: pill shape, inline options
// with automatic stacking when descriptions wrap, right-aligned numbered chips that morph into a
// circular submit arrow on hover/keyboard focus, gliding Fluid_Hover pill, and minimal chrome).
//
// Used by every approval and question card above the composer:
// - Tool approvals & computer-use browser approvals (approvals_ui.odin)
// - Agent AskUserQuestion flows (ask_ui.odin)
// - Outbound event reply approvals (events_view.odin)

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

FF_ASK_MAX_OPTS :: 9

FF_Ask_Option :: struct {
	title:       string,
	description: string,
	selected:    bool,
}

FF_Ask_Preview_Kind :: enum u8 {
	None,
	Diff, // syntax-highlighted unified diff (Edit / MultiEdit / Write)
	Code, // syntax-highlighted shell command or JSON (Bash / MCP)
}

FF_ASK_PREVIEW_DIFF_COLLAPSED :: 10
FF_ASK_PREVIEW_CODE_COLLAPSED :: 6
FF_ASK_PREVIEW_EXPANDED       :: 24
FF_ASK_PREVIEW_LINE_H         :: f32(17.5)
FF_ASK_PREVIEW_PAD_Y          :: f32(7.0)
FF_ASK_PREVIEW_FOOT_H         :: f32(24.0)

FF_Ask_Spec :: struct {
	header:           string,              // quiet caption above the title (e.g. "Run a command", "Gmail read")
	counter:          string,              // optional right-side progress/queue label ("1 of 3")
	title:            string,              // primary prompt / question
	detail:           string,              // optional body preview (Bash command, diff summary, reply draft)
	detail_mono:      bool,                // monospace detail (Bash commands)
	detail_max:       int,                 // max wrapped lines for detail (0 = default 5)
	preview_kind:     FF_Ask_Preview_Kind, // optional syntax-highlighted diff or code preview well
	preview_text:     string,              // unified diff or full command/JSON
	preview_lang:     Syn_Lang,            // syntax language for diff/code preview
	preview_prefix:   string,              // optional prompt prefix on line 0 of Code preview (e.g. "$ ")
	preview_expanded: bool,                // true = expand up to FF_ASK_PREVIEW_EXPANDED lines
	note:             string,              // optional secondary line under detail (agent reason)
	note_max:         int,                 // max wrapped lines for note (0 = default 2)
	error_line:       string,              // optional error line (only for failed states, e.g. failed send)
	options:          []FF_Ask_Option,
	multi:            bool,                // multi-select: bordered/filled number pills, no hover arrow
	can_dismiss:      bool,                // top-right quiet × button
	dismiss_tip:      string,              // tooltip for × ("Dismiss" / "Deny")
	show_back:        bool,
	back_label:       string,
	show_submit:      bool,
	submit_label:     string,
	submit_ready:     bool,
	submit_key:       string,              // e.g. "⌘↵"
	compact:          bool,                // follows Size_Tier.Compact when true
	wrap_titles:      bool,                // option titles wrap (false: one line, cut with "…")
	max_h:            f32,                 // tallest the card may be: past it the options scroll inside (0 = no limit)
	from_name:        string,              // the agent that asks, named after `header` as a door into its chat (family_ask.odin)
	from_tail:        string,              // after that name
	field:            bool,                // a row under the options for typed words, drawn by the caller at hit.field_r
	dismiss_key:      string,              // what the × tooltip names; "-" = no key (default Esc)
	hide_keys:        bool,                // digits would not pick here (composer has text, another card has the keys): no numbers
}

FF_Ask_Anim :: struct {
	hover:     Fluid_Hover,
	arrow_t:   [FF_ASK_MAX_OPTS]Spring, // 0 = digit, 1 = solid circular submit arrow
	highlight: int,                      // keyboard-highlighted option index, -1 = none
	last_mx:   f32,                      // where the pointer was: rows also move under it while it rests
	last_my:   f32,
	scroll:    Scroll_Area,              // the options, when the card is shorter than they are
	last_off:  f32,                      // where they were last drawn
	reveal:    int,                      // a key moved the highlight: 1 = down, -1 = up, 0 = in view already
}

FF_Ask_Hit :: struct {
	card_r:           Rect,
	list_r:           Rect, // the options' window: what is scrolled out of it is not there to click
	opt_r:            [FF_ASK_MAX_OPTS]Rect,
	chip_r:           [FF_ASK_MAX_OPTS]Rect, // each row's number
	opt_n:            int,
	preview_toggle_r: Rect,
	dismiss_r:        Rect,
	back_r:           Rect,
	submit_r:         Rect,
	from_r:           Rect, // spec.from_name
	field_r:          Rect,
}

// Where the last card drawn put the first line of its code (turn_pages.odin).
g_ff_ask_code_at: [2]f32

ff_ask_anim_reset :: proc(a: ^FF_Ask_Anim) {
	a.hover = {}
	a.arrow_t = {}
	a.highlight = -1
	a.scroll = {}
	a.last_off = 0
	a.reveal = 0
}

// ── Layout metrics (exact qa9aa pill geometry) ───────────────────────────────

FF_ASK_CARD_RADIUS    :: f32(22.0) // matches composer pill card (draw_ff_input_message)
FF_ASK_ROW_RADIUS     :: f32(18.0) // concentric with card radius + 8px inset
FF_ASK_LIST_MIN_H     :: f32(72.0) // a card too tall for its window still shows this much of the options
FF_ASK_ROW_BLEED      :: f32(12.0) // -mx-3 inside px-5 -> 8px inset from card edge

@(private = "file")
ff_ask_pad_x :: proc(compact: bool) -> f32 {
	return compact ? 16.0 : 20.0
}

@(private = "file")
ff_ask_row_inset :: proc(compact: bool) -> f32 {
	return compact ? 6.0 : 8.0
}

@(private = "file")
ff_ask_title_pt :: proc(compact: bool) -> (pt, lh: f32) {
	return compact ? 14.5 : 15.5, compact ? 20.0 : 22.0
}

@(private = "file")
ff_ask_body_pt :: proc(compact: bool) -> f32 {
	return compact ? 12.5 : 13.5
}

@(private = "file")
ff_ask_cap_pt :: proc(compact: bool) -> f32 {
	return compact ? 11.5 : 12.0
}

@(private = "file")
ff_ask_chip_slot :: proc(compact: bool) -> f32 {
	return compact ? 24.0 : 28.0
}

// Decides whether option rows stack (title above description) or stay inline (title + description
// on one line, qa9aa default). If any option has a description that would not fit comfortably
// alongside its title on one line, every row in the card switches to stacked for rhythm.
@(private = "file")
ff_ask_use_stacked :: proc(spec: ^FF_Ask_Spec, w: f32) -> bool {
	px := ff_ask_pad_x(spec.compact)
	slot := ff_ask_chip_slot(spec.compact)
	avail := max(40.0, w - px * 2.0 - slot - 16.0)
	bpt := ff_ask_body_pt(spec.compact)
	for o in spec.options {
		if len(o.description) == 0 do continue
		tw := measure_text(o.title, bpt, .Regular)
		dw := measure_text(o.description, bpt - 0.5, .Regular)
		if tw + 8.0 + dw > avail do return true
	}
	return false
}

FF_ASK_OPT_TITLE_LH :: f32(19.0)
FF_ASK_OPT_DESC_LH  :: f32(16.0)

// An option's text has no line limit: measured (dl == nil) or drawn in full. Returns its height.
@(private = "file")
ff_ask_opt_text :: proc(dl: ^Draw_List, text: string, x, y, w, pt, lh: f32, color: Color = {}) -> f32 {
	lines: [256]Wrapped_Line
	n := wrap_text_lines(text, w, pt, .Regular, lines[:])
	if dl != nil {
		for ln, i in lines[:n] {
			draw_text(dl, text[ln.start:ln.end], x, y + (f32(i) + 0.5) * lh + pt * 0.35, pt, color, .Regular)
		}
	}
	return f32(max(n, 1)) * lh
}

// Space between the right end of a row and its number chip.
@(private = "file")
ff_ask_chip_pad :: proc(o: FF_Ask_Option, stacked: bool) -> f32 {
	return stacked && len(o.description) > 0 ? 10.0 : 6.0
}

// Width of an option's text in a card `w` wide: from the card title's left edge to the chip.
@(private = "file")
ff_ask_opt_text_w :: proc(o: FF_Ask_Option, stacked, compact: bool, w: f32) -> f32 {
	rin := ff_ask_row_inset(compact)
	row_w := max(40.0, w - rin * 2.0)
	return max(20.0, row_w - (ff_ask_pad_x(compact) - rin) - ff_ask_chip_pad(o, stacked) - ff_ask_chip_slot(compact) - 10.0)
}

@(private = "file")
ff_ask_opt_h :: proc(spec: ^FF_Ask_Spec, o: FF_Ask_Option, stacked: bool, w: f32) -> f32 {
	tw := ff_ask_opt_text_w(o, stacked, spec.compact, w)
	more: f32 = 0 // title lines after the first
	if spec.wrap_titles do more = ff_ask_opt_text(nil, o.title, 0, 0, tw, ff_ask_body_pt(spec.compact), FF_ASK_OPT_TITLE_LH) - FF_ASK_OPT_TITLE_LH
	if !stacked || len(o.description) == 0 {
		return (spec.compact ? 34.0 : 40.0) + more
	}
	return (spec.compact ? 32.0 : 38.0) + more + ff_ask_opt_text(nil, o.description, 0, 0, tw, spec.compact ? 11.5 : 12.0, FF_ASK_OPT_DESC_LH)
}

// Height of all the options, scrolled out of view or not.
@(private = "file")
ff_ask_list_h :: proc(spec: ^FF_Ask_Spec, w: f32) -> (h: f32) {
	stacked := ff_ask_use_stacked(spec, w)
	for i in 0 ..< min(len(spec.options), FF_ASK_MAX_OPTS) {
		h += ff_ask_opt_h(spec, spec.options[i], stacked, w) + (i > 0 ? 2.0 : 0.0)
	}
	return
}

@(private = "file")
ff_ask_detail_h :: proc(spec: ^FF_Ask_Spec, iw: f32) -> f32 {
	if len(spec.detail) == 0 do return 0
	max_lines := spec.detail_max > 0 ? spec.detail_max : 5
	style: Font_Style = spec.detail_mono ? .Mono : .Regular
	pt: f32 = spec.detail_mono ? 12.5 : (spec.compact ? 12.5 : 13.0)
	lh: f32 = spec.detail_mono ? 18.0 : 18.5
	n, _ := measure_text_wrapped(spec.detail, max(40.0, iw), pt, lh, style)
	return f32(clamp(n, 1, max_lines)) * lh
}

@(private = "file")
ff_ask_note_h :: proc(spec: ^FF_Ask_Spec, iw: f32) -> f32 {
	if len(spec.note) == 0 do return 0
	max_lines := spec.note_max > 0 ? spec.note_max : 2
	n, _ := measure_text_wrapped(spec.note, max(40.0, iw), 12.0, 17.0, .Regular)
	return f32(clamp(n, 1, max_lines)) * 17.0
}

@(private = "file")
ff_ask_has_header :: proc(spec: ^FF_Ask_Spec) -> bool {
	return len(spec.header) > 0 || len(spec.counter) > 0 || spec.can_dismiss
}

@(private = "file")
ff_ask_has_footer :: proc(spec: ^FF_Ask_Spec) -> bool {
	return spec.show_back || spec.show_submit
}

@(private = "file")
ff_ask_preview_counts :: proc(spec: ^FF_Ask_Spec) -> (total, vis: int, has_toggle: bool) {
	if spec.preview_kind == .None || len(spec.preview_text) == 0 do return 0, 0, false
	collapsed_cap := spec.preview_kind == .Diff ? FF_ASK_PREVIEW_DIFF_COLLAPSED : FF_ASK_PREVIEW_CODE_COLLAPSED
	if spec.preview_kind == .Diff {
		dl := tool_build_diff_lines("", "", spec.preview_text, context.temp_allocator)
		total = len(dl)
	} else {
		ls := strings.split_lines(spec.preview_text, context.temp_allocator)
		total = len(ls)
	}
	if total == 0 do return 0, 0, false
	cap_n := spec.preview_expanded ? FF_ASK_PREVIEW_EXPANDED : collapsed_cap
	vis = min(total, cap_n)
	has_toggle = total > collapsed_cap
	return
}

@(private = "file")
ff_ask_preview_h :: proc(spec: ^FF_Ask_Spec) -> f32 {
	total, vis, has_toggle := ff_ask_preview_counts(spec)
	if total == 0 do return 0
	h := FF_ASK_PREVIEW_PAD_Y * 2.0 + f32(vis) * FF_ASK_PREVIEW_LINE_H
	if has_toggle do h += 1.0 + FF_ASK_PREVIEW_FOOT_H
	return h
}

@(private = "file")
ff_ask_syn_color :: proc(th: ^Theme, k: Syn_Class, plain: Color) -> Color {
	#partial switch k {
	case .Keyword:  return theme_tok(th, .Kw)
	case .String:   return theme_tok(th, .Str)
	case .Comment:  return th.text_muted
	case .Number, .Constant: return theme_tok(th, .Num)
	case .Type:     return theme_tok(th, .Typ)
	case .Func:     return theme_tok(th, .Fn)
	case .Tag, .Attr, .Heading: return theme_tok(th, .Tag)
	}
	return plain
}

@(private = "file")
ff_ask_draw_syn_line :: proc(dl: ^Draw_List, text: string, lang: Syn_Lang, state_in: Syn_State, x, bl, pt, max_w: f32, plain: Color, th: ^Theme) -> Syn_State {
	if len(text) == 0 || max_w <= 2 do return state_in
	old_clip := clip_push(dl, rect_intersect(Rect{x, bl - pt * 1.25, max_w, pt * 1.65}, dl.clip))
	defer dl.clip = old_clip
	if lang == .None {
		draw_text_ellipsized(dl, text, x, Rect{x, bl - pt, max_w, pt * 1.4}, max_w, pt, plain, .Mono)
		return state_in
	}
	spans := make([dynamic]Syn_Span, 0, 16, context.temp_allocator)
	state_out := syn_tokenize_line(lang, text, state_in, &spans)
	cx := x
	pos := 0
	limit := x + max_w
	for sp in spans {
		if cx >= limit do break
		s0 := clamp(int(sp.start), pos, len(text))
		s1 := clamp(int(sp.start + sp.len), s0, len(text))
		if s0 > pos {
			cx += draw_text(dl, text[pos:s0], cx, bl, pt, plain, .Mono)
		}
		if s1 > s0 && cx < limit {
			cx += draw_text(dl, text[s0:s1], cx, bl, pt, ff_ask_syn_color(th, sp.class, plain), .Mono)
		}
		pos = s1
	}
	if pos < len(text) && cx < limit {
		draw_text(dl, text[pos:], cx, bl, pt, plain, .Mono)
	}
	return state_out
}

@(private = "file")
ff_ask_draw_preview :: proc(dl: ^Draw_List, spec: ^FF_Ask_Spec, box: Rect, th: ^Theme, mx, my: f32, blocked: bool) -> (toggle_r: Rect) {
	total, vis, has_toggle := ff_ask_preview_counts(spec)
	if total == 0 do return {}

	bg := surface_color(th, th.dark ? 1 : 2)
	draw_rect(dl, box, bg, 10.0, th.border, 1.0)
	bclip := clip_push(dl, rect_intersect(box, dl.clip))
	defer dl.clip = bclip

	code_pt: f32 = spec.compact ? 11.5 : 12.0
	cap_pt: f32 = spec.compact ? 11.0 : 11.5
	pad_x: f32 = 10.0
	inner_x := box.x + pad_x
	inner_w := max(40.0, box.w - pad_x * 2.0)
	ly := box.y + FF_ASK_PREVIEW_PAD_Y

	if spec.preview_kind == .Diff {
		lines := tool_build_diff_lines("", "", spec.preview_text, context.temp_allocator)
		green, red := wl_counts_colors(th)
		add_bg := th.dark ? Color{0.22, 0.56, 0.34, 0.16} : Color{0.18, 0.58, 0.32, 0.12}
		del_bg := th.dark ? Color{0.76, 0.28, 0.30, 0.16} : Color{0.72, 0.24, 0.26, 0.11}
		num_w: f32 = 28.0
		sign_w: f32 = 12.0
		state := Syn_State.None
		for i in 0 ..< min(vis, len(lines)) {
			ln := lines[i]
			#partial switch ln.kind {
			case .Add: draw_rect(dl, Rect{box.x + 1, ly, box.w - 2, FF_ASK_PREVIEW_LINE_H}, add_bg)
			case .Del: draw_rect(dl, Rect{box.x + 1, ly, box.w - 2, FF_ASK_PREVIEW_LINE_H}, del_bg)
			}
			lbl := ly + FF_ASK_PREVIEW_LINE_H * 0.5 + code_pt * 0.35
			if ln.kind == .Hunk {
				draw_text_ellipsized(dl, ln.text, inner_x, Rect{inner_x, ly, inner_w, FF_ASK_PREVIEW_LINE_H}, inner_w, cap_pt, th.text_muted, .Mono)
			} else {
				lno := ln.kind == .Del ? ln.old_no : (ln.new_no > 0 ? ln.new_no : ln.old_no)
				if lno > 0 {
					ns := fmt.tprintf("%d", lno)
					nw := measure_text(ns, cap_pt, .Mono)
					draw_text(dl, ns, inner_x + num_w - 6.0 - nw, lbl, cap_pt, th.text_muted, .Mono)
				}
				switch ln.kind {
				case .Add: draw_text(dl, "+", inner_x + num_w, lbl, code_pt, green, .Mono)
				case .Del: draw_text(dl, "−", inner_x + num_w, lbl, code_pt, red, .Mono)
				case .Context, .Hunk:
				}
				cx := inner_x + num_w + sign_w
				cw := max(30.0, inner_x + inner_w - cx)
				state = ff_ask_draw_syn_line(dl, ln.text, spec.preview_lang, state, cx, lbl, code_pt, cw, th.text, th)
			}
			ly += FF_ASK_PREVIEW_LINE_H
		}
	} else {
		ls := strings.split_lines(spec.preview_text, context.temp_allocator)
		state := Syn_State.None
		for i in 0 ..< min(vis, len(ls)) {
			lbl := ly + FF_ASK_PREVIEW_LINE_H * 0.5 + code_pt * 0.35
			cx := inner_x
			if i == 0 do g_ff_ask_code_at = {cx, lbl}
			if i == 0 && len(spec.preview_prefix) > 0 {
				cx += draw_text(dl, spec.preview_prefix, cx, lbl, code_pt, th.text_muted, .Mono)
			}
			cw := max(30.0, inner_x + inner_w - cx)
			state = ff_ask_draw_syn_line(dl, ls[i], spec.preview_lang, state, cx, lbl, code_pt, cw, th.text, th)
			ly += FF_ASK_PREVIEW_LINE_H
		}
	}

	if has_toggle {
		fy := box.y + FF_ASK_PREVIEW_PAD_Y * 2.0 + f32(vis) * FF_ASK_PREVIEW_LINE_H
		draw_rect(dl, Rect{box.x + 1, fy, box.w - 2, 1.0}, th.border)
		fy += 1.0
		lbl := spec.preview_expanded ? "Show less" : fmt.tprintf("Show all %d lines", total)
		if spec.preview_expanded && total > FF_ASK_PREVIEW_EXPANDED {
			lbl = fmt.tprintf("Show less (%d of %d lines)", vis, total)
		}
		lw := measure_text(lbl, cap_pt, .Regular)
		tr_r := Rect{box.x + 1, fy, box.w - 2, FF_ASK_PREVIEW_FOOT_H}
		hov := !blocked && rect_contains(tr_r, mx, my)
		if hov do draw_rect(dl, tr_r, th.hover_fill, 0)
		fbl := fy + FF_ASK_PREVIEW_FOOT_H * 0.5 + cap_pt * 0.35
		draw_text(dl, lbl, inner_x, fbl, cap_pt, hov ? th.text : th.text_muted, .Regular)
		draw_ui_icon(dl, spec.preview_expanded ? .Chevron_Up : .Chevron_Down, inner_x + lw + 10.0, fy + FF_ASK_PREVIEW_FOOT_H * 0.5, 10.0, hov ? th.text : th.text_muted)
		toggle_r = tr_r
	}
	return toggle_r
}

// The row for typed words, and the gap over it.
ff_ask_field_h :: proc(spec: ^FF_Ask_Spec) -> f32 {return (spec.compact ? 34.0 : 40.0) + (len(spec.options) > 0 ? 2.0 : 8.0)}

ff_ask_card_height :: proc(spec: ^FF_Ask_Spec, w: f32) -> f32 {
	if spec == nil do return 0
	h := ff_ask_full_height(spec, w)
	if spec.max_h <= 0 || h <= spec.max_h do return h
	list_h := ff_ask_list_h(spec, w)
	return max(spec.max_h, h - list_h + min(list_h, FF_ASK_LIST_MIN_H))
}

// The card with every option in view.
@(private = "file")
ff_ask_full_height :: proc(spec: ^FF_Ask_Spec, w: f32) -> f32 {
	px := ff_ask_pad_x(spec.compact)
	iw := max(40.0, w - px * 2.0)
	h: f32 = spec.compact ? 12.0 : 14.0

	if ff_ask_has_header(spec) {
		h += 18.0 + (spec.compact ? 4.0 : 6.0)
	}
	if len(spec.title) > 0 {
		tpt, tlh := ff_ask_title_pt(spec.compact)
		_, th := measure_text_wrapped(spec.title, iw, tpt, tlh, .Medium)
		h += th
	}
	if len(spec.error_line) > 0 {
		h += 4.0 + 17.0
	}
	if dh := ff_ask_detail_h(spec, iw); dh > 0 {
		h += (len(spec.title) > 0 ? 6.0 : 0.0) + dh
	}
	if ph := ff_ask_preview_h(spec); ph > 0 {
		h += 8.0 + ph
	}
	if nh := ff_ask_note_h(spec, iw); nh > 0 {
		h += 6.0 + nh
	}

	n := min(len(spec.options), FF_ASK_MAX_OPTS)
	if n > 0 {
		h += spec.compact ? 8.0 : 10.0
		h += ff_ask_list_h(spec, w)
	}
	if spec.field do h += ff_ask_field_h(spec)

	if ff_ask_has_footer(spec) {
		h += (spec.compact ? 8.0 : 10.0) + 32.0 + (spec.compact ? 10.0 : 12.0)
	} else {
		h += spec.compact ? 10.0 : 12.0
	}
	return h
}

// Draws the card surface (opaque elevated pill card matching composer) and returns the inner card rect.
ff_ask_draw_surface :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) {
	level := th.dark ? 2 : 3
	s := surface_color(th, level)
	bg := Color{s[0], s[1], s[2], 0.99}
	if skin_is_blades(th) {
		blades_draw_box(dl, r, theme_skin(th).card_radius, bg, th)
		return
	}
	if th.dark {
		draw_shadow(dl, r, FF_ASK_CARD_RADIUS, 10.0, 2.0, Color{0, 0, 0, 0.12})
	} else {
		draw_shadow(dl, r, FF_ASK_CARD_RADIUS, 14.0, 3.0, Color{0, 0, 0, 0.045})
		draw_shadow(dl, r, FF_ASK_CARD_RADIUS, 3.0, 1.0, Color{0, 0, 0, 0.025})
	}
	draw_rect(dl, r, bg, FF_ASK_CARD_RADIUS, th.border, 1.0)
}

// Draws a Fluid Functionalism AskUserQuestions (`qa9aa`) card at `r`.
// Returns hit rects and whether any spring animation needs another frame.
draw_ff_ask_card :: proc(
	dl: ^Draw_List,
	r: Rect,
	spec: ^FF_Ask_Spec,
	anim_st: ^FF_Ask_Anim,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	dt: f32,
	tip_base: int = 0,
) -> (hit: FF_Ask_Hit, animating: bool) {
	hit.card_r = r
	ff_ask_draw_surface(dl, r, th)
	old := clip_push(dl, r)
	defer dl.clip = old

	px := ff_ask_pad_x(spec.compact)
	rin := ff_ask_row_inset(spec.compact)
	x := r.x + px
	iw := max(40.0, r.w - px * 2.0)
	y := r.y + (spec.compact ? 12.0 : 14.0)
	cap_pt := ff_ask_cap_pt(spec.compact)

	// ── Header row: quiet caption · counter · dismiss × ──────────────────────
	if ff_ask_has_header(spec) {
		right := r.x + r.w - px
		if spec.can_dismiss {
			hit.dismiss_r = Rect{r.x + r.w - rin - 24.0, y - 3.0, 24.0, 24.0}
			d_hov := !blocked && rect_contains(hit.dismiss_r, mx, my)
			if d_hov do draw_rect(dl, hit.dismiss_r, th.hover_fill, 12.0)
			draw_ui_icon(dl, .X_Close, hit.dismiss_r.x + 12.0, hit.dismiss_r.y + 12.0, 11.5, d_hov ? th.text : th.text_muted)
			if len(spec.dismiss_tip) > 0 {
				tip(hit.dismiss_r, spec.dismiss_tip, spec.dismiss_key == "-" ? "" : "Esc", tip_base + 19, blocked)
			}
			right = hit.dismiss_r.x - 8.0
		}
		if len(spec.counter) > 0 {
			cw := measure_text(spec.counter, cap_pt, .Regular)
			draw_text_ellipsized(dl, spec.counter, right - cw, Rect{right - cw, y, cw + 2.0, 18.0}, cw + 2.0, cap_pt, th.text_muted, .Regular)
			right -= cw + 10.0
		}
		if len(spec.header) > 0 {
			draw_text_ellipsized(dl, spec.header, x, Rect{x, y, max(0, right - x), 18.0}, max(0, right - x), cap_pt, th.text_muted, .Regular)
			if len(spec.from_name) > 0 {
				nx := x + measure_text(spec.header, cap_pt, .Regular)
				tw := measure_text(spec.from_tail, cap_pt, .Regular)
				nw := measure_text(spec.from_name, cap_pt, .Medium)
				if nw + tw > right - nx do tw = 0 // the name matters more than where it sits
				nw = clamp(right - nx - tw, 0, nw)
				hit.from_r = Rect{nx - 3.0, y - 2.0, nw + 6.0, 22.0}
				f_hov := !blocked && rect_contains(hit.from_r, mx, my)
				draw_text_ellipsized(dl, spec.from_name, nx, Rect{nx, y, nw + 2.0, 18.0}, nw + 2.0, cap_pt, f_hov ? mix_rgb(th.status_waiting, th.text, 0.35, 1) : th.status_waiting, .Medium)
				if tw > 0 do draw_text_centered_y(dl, spec.from_tail, nx + nw, Rect{nx, y, right - nx, 18.0}, cap_pt, th.text_muted, .Regular)
			}
		}
		y += 18.0 + (spec.compact ? 4.0 : 6.0)
	}

	// ── Title (question / prompt) ────────────────────────────────────────────
	if len(spec.title) > 0 {
		tpt, tlh := ff_ask_title_pt(spec.compact)
		th_h := draw_text_wrapped(dl, spec.title, x, y, iw, tpt, tlh, th.text, .Medium)
		y += th_h
	}

	// ── Optional error line (only for exceptional failure states) ────────────
	if len(spec.error_line) > 0 {
		y += 4.0
		err_col := skin_danger()
		draw_text_ellipsized(dl, spec.error_line, x, Rect{x, y, iw, 17.0}, iw, 12.0, err_col, .Regular)
		y += 17.0
	}

	// ── Optional detail block (command / file diff / draft preview) ──────────
	if dh := ff_ask_detail_h(spec, iw); dh > 0 {
		if len(spec.title) > 0 do y += 6.0
		style: Font_Style = spec.detail_mono ? .Mono : .Regular
		pt: f32 = spec.detail_mono ? 12.5 : (spec.compact ? 12.5 : 13.0)
		lh: f32 = spec.detail_mono ? 18.0 : 18.5
		dold := clip_push(dl, Rect{x, y, iw, dh})
		dcol := spec.detail_mono ? th.text : th.text_secondary
		_ = draw_text_wrapped(dl, spec.detail, x, y, iw, pt, lh, dcol, style)
		dl.clip = dold
		y += dh
	}

	// ── Optional syntax-highlighted diff or code preview well ────────────────
	if ph := ff_ask_preview_h(spec); ph > 0 {
		y += 8.0
		hit.preview_toggle_r = ff_ask_draw_preview(dl, spec, Rect{x, y, iw, ph}, th, mx, my, blocked)
		y += ph
	}

	// ── Optional secondary note (agent's own reason) ─────────────────────────
	if nh := ff_ask_note_h(spec, iw); nh > 0 {
		y += 6.0
		nold := clip_push(dl, Rect{x, y, iw, nh})
		_ = draw_text_wrapped(dl, spec.note, x, y, iw, 12.0, 17.0, th.text_muted, .Regular)
		dl.clip = nold
		y += nh
	}

	// ── Option rows with Fluid_Hover + right-side chip/arrow morph ───────────
	n := min(len(spec.options), FF_ASK_MAX_OPTS)
	hit.opt_n = n
	if n > 0 {
		y += spec.compact ? 8.0 : 10.0
		stacked := ff_ask_use_stacked(spec, r.w)
		slot := ff_ask_chip_slot(spec.compact)
		bpt := ff_ask_body_pt(spec.compact)
		step_dt := clamp(dt, 0.001, 0.05)

		// Precompute row rects so Fluid_Hover targets the active row before rows draw.
		row_w := max(40.0, r.w - rin * 2.0)
		ry: f32 = 0
		for i in 0 ..< n {
			rh := ff_ask_opt_h(spec, spec.options[i], stacked, r.w)
			hit.opt_r[i] = Rect{r.x + rin, ry, row_w, rh}
			ry += rh + 2.0
		}
		list_h := ry - 2.0
		hit.list_r = Rect{r.x + rin, y, row_w, list_h - max(0, ff_ask_full_height(spec, r.w) - r.h)}
		scrolls := list_h > hit.list_r.h + 1.0
		off: f32 = 0
		if anim_st != nil {
			sa := &anim_st.scroll
			sa.content_h = list_h
			if anim_st.reveal != 0 && anim_st.highlight >= 0 && anim_st.highlight < n {
				ff_ask_reveal(sa, hit.opt_r[anim_st.highlight], hit.list_r.h, anim_st.reveal)
			}
			anim_st.reveal = 0
			scroll_area_clamp(sa, hit.list_r.h)
			animating |= scroll_area_step(sa, hit.list_r.h, step_dt) // scroll_physics.odin
			off = scroll_shown(sa)
			anim_st.hover.y.value -= off - anim_st.last_off // the pill scrolls with its row
			anim_st.last_off = off
		}
		hov_idx := -1
		for i in 0 ..< n {
			hit.opt_r[i].y += y - off
			if !blocked && rect_contains(hit.list_r, mx, my) && rect_contains(hit.opt_r[i], mx, my) do hov_idx = i
		}
		list_clip, list_fade := dl.clip, dl.fade
		if scrolls {
			_ = clip_push(dl, hit.list_r)
			_ = scroll_fade_push(dl, hit.list_r, off, list_h) // scroll_fade.odin
		}

		// Unified active index: the pointer or the keyboard, whichever moved last, drives the same
		// gliding pill and arrow. Rows that scroll under a resting pointer are not a pointer move.
		active_idx := hov_idx
		if anim_st != nil {
			if hov_idx >= 0 && hov_idx != anim_st.highlight && (mx != anim_st.last_mx || my != anim_st.last_my) do anim_st.highlight = -1
			if anim_st.highlight >= 0 && anim_st.highlight < n do active_idx = anim_st.highlight
			anim_st.last_mx, anim_st.last_my = mx, my

			if active_idx >= 0 {
				fluid_hover_target(&anim_st.hover, hit.opt_r[active_idx], true)
			} else {
				fluid_hover_target(&anim_st.hover, {}, false)
			}
			animating |= fluid_hover_step(&anim_st.hover, step_dt)
			// Draw single gliding hover pill under selected pills and row content.
			rad := min(FF_ASK_ROW_RADIUS, anim_st.hover.h.value * 0.5)
			draw_fluid_hover(dl, &anim_st.hover, th.hover_fill, rad)
		} else if active_idx >= 0 {
			row := hit.opt_r[active_idx]
			draw_rect(dl, row, th.hover_fill, min(FF_ASK_ROW_RADIUS, row.h * 0.5))
		}

		// Draw each option row.
		text_pad_l := px - rin // keeps option text optically flush with card title!
		for i in 0 ..< n {
			o := spec.options[i]
			row := hit.opt_r[i]
			is_active := active_idx == i
			rad := min(FF_ASK_ROW_RADIUS, row.h * 0.5)

			if o.selected {
				draw_rect(dl, row, th.active_fill, rad)
			}

			// Single-select hover/focus arrow spring (0 = digit, 1 = solid circular arrow).
			arrow_v: f32 = 0.0
			if !spec.multi {
				target: f32 = is_active ? 1.0 : 0.0
				if anim_st != nil {
					anim_st.arrow_t[i].target = target
					animating |= spring_step(&anim_st.arrow_t[i], clamp(dt, 0.001, 0.05), 0.14)
					arrow_v = clamp(anim_st.arrow_t[i].value, 0.0, 1.0)
				} else {
					arrow_v = target
				}
			}

			// Right-side chip slot (28x28 default, 24x24 compact).
			// Centered in the row so concentric spacing matches top, bottom, and right edges evenly.
			chip_x := row.x + row.w - ff_ask_chip_pad(o, stacked) - slot
			chip_cy := row.y + row.h * 0.5
			chip_r := Rect{chip_x, chip_cy - slot * 0.5, slot, slot}
			hit.chip_r[i] = chip_r

			// Option text body.
			tx := row.x + text_pad_l
			max_tw := ff_ask_opt_text_w(o, stacked, spec.compact, r.w)
			fg := (o.selected || is_active) ? th.text : th.text_secondary

			if stacked && len(o.description) > 0 {
				line1 := Rect{tx, row.y + (spec.compact ? 7.0 : 9.0), max_tw, 20.0}
				dy := line1.y + FF_ASK_OPT_TITLE_LH
				if spec.wrap_titles {
					dy = line1.y + ff_ask_opt_text(dl, o.title, tx, line1.y + 0.5, max_tw, bpt, FF_ASK_OPT_TITLE_LH, fg)
				} else {
					draw_text_ellipsized(dl, o.title, tx, line1, max_tw, bpt, fg, .Regular)
				}
				_ = ff_ask_opt_text(dl, o.description, tx, dy, max_tw, spec.compact ? 11.5 : 12.0, FF_ASK_OPT_DESC_LH, th.text_muted)
			} else if spec.wrap_titles && len(o.description) == 0 {
				th_h := ff_ask_opt_text(nil, o.title, 0, 0, max_tw, bpt, FF_ASK_OPT_TITLE_LH)
				_ = ff_ask_opt_text(dl, o.title, tx, row.y + (row.h - th_h) * 0.5, max_tw, bpt, FF_ASK_OPT_TITLE_LH, fg)
			} else {
				tw := measure_text(o.title, bpt, .Regular)
				if len(o.description) > 0 && tw + 16.0 < max_tw {
					draw_text_ellipsized(dl, o.title, tx, row, min(tw + 2.0, max_tw), bpt, fg, .Regular)
					dx := tx + tw + 8.0
					rem := max(0.0, tx + max_tw - dx)
					if rem > 16.0 {
						draw_text_ellipsized(dl, o.description, dx, row, rem, bpt - 0.5, th.text_muted, .Regular)
					}
				} else {
					draw_text_ellipsized(dl, o.title, tx, row, max_tw, bpt, fg, .Regular)
				}
			}

			// Right-side numbered chip (1..9) + single-select circular submit arrow overlay.
			num_s := fmt.tprintf("%d", i + 1)
			if spec.multi {
				bsz: f32 = spec.compact ? 18.0 : 20.0
				br := Rect{chip_r.x + (slot - bsz) * 0.5, chip_r.y + (slot - bsz) * 0.5, bsz, bsz}
				if o.selected {
					draw_rect(dl, br, th.primary_bg, bsz * 0.5)
					if spec.hide_keys do draw_ui_icon(dl, .Check, br.x + br.w * 0.5, br.y + br.h * 0.5, 11.0, th.primary_fg)
					else do draw_text_center(dl, num_s, br, 11.0, th.primary_fg, .Regular)
				} else {
					draw_rect(dl, br, Color{0, 0, 0, 0}, bsz * 0.5, th.border_strong, 1.0)
					if !spec.hide_keys do draw_text_center(dl, num_s, br, 11.0, th.text_muted, .Regular)
				}
			} else {
				// Quiet muted number at rest (no heavy outline box), fading out as arrow scales in.
				num_alpha := 1.0 - arrow_v
				if num_alpha > 0.02 && !spec.hide_keys {
					ncol := o.selected ? th.text : th.text_muted
					ncol[3] *= num_alpha
					draw_text_center(dl, num_s, chip_r, 11.5, ncol, .Regular)
				}
				if arrow_v > 0.02 {
					sc := 0.6 + 0.4 * arrow_v
					ar := rect_scale_center(chip_r, sc)
					abg := Color{th.primary_bg[0], th.primary_bg[1], th.primary_bg[2], th.primary_bg[3] * arrow_v}
					afg := Color{th.primary_fg[0], th.primary_fg[1], th.primary_fg[2], th.primary_fg[3] * arrow_v}
					draw_rect(dl, ar, abg, ar.h * 0.5)
					draw_ui_icon(dl, .Arrow_Right, ar.x + ar.w * 0.5, ar.y + ar.h * 0.5, (spec.compact ? 11.5 : 13.0) * sc, afg)
				}
			}
		}
		dl.clip, dl.fade = list_clip, list_fade
		if scrolls && anim_st != nil { // in the gap between the rows and the card's edge
			animating |= draw_overlay_scrollbar(dl, Rect{r.x, y, r.w, hit.list_r.h}, &anim_st.scroll, mx, my, th, step_dt)
		}
		y += hit.list_r.h
	}

	if spec.field {
		fh := ff_ask_field_h(spec)
		rh: f32 = spec.compact ? 34.0 : 40.0
		hit.field_r = Rect{r.x + rin, y + fh - rh, max(40.0, r.w - rin * 2.0), rh}
		y += fh
	}

	// ── Footer (only when Back or multi-select Continue/Finish is needed) ────
	if ff_ask_has_footer(spec) {
		fy := y + (spec.compact ? 8.0 : 10.0)
		bh: f32 = 30.0
		if spec.show_back {
			blbl := len(spec.back_label) > 0 ? spec.back_label : "Back"
			bw := max(68.0, measure_text(blbl, 12.5, .Regular) + 32.0)
			hit.back_r = Rect{r.x + rin, fy, bw, bh}
			bhov := !blocked && rect_contains(hit.back_r, mx, my)
			if bhov do draw_rect(dl, hit.back_r, th.hover_fill, bh * 0.5)
			col := bhov ? th.text : th.text_secondary
			draw_ui_icon(dl, .Arrow_Left, hit.back_r.x + 14.0, hit.back_r.y + bh * 0.5, 11.5, col)
			draw_text_centered_y(dl, blbl, hit.back_r.x + 24.0, hit.back_r, 12.5, col, .Regular)
		}
		if spec.show_submit {
			slbl := len(spec.submit_label) > 0 ? spec.submit_label : "Continue"
			key_w: f32 = len(spec.submit_key) > 0 ? (measure_text(spec.submit_key, 10.5, .Regular) + 14.0) : 0.0
			sw := max(82.0, measure_text(slbl, 12.5, .Regular) + 28.0 + key_w)
			hit.submit_r = Rect{r.x + r.w - rin - sw, fy, sw, bh}
			shov := spec.submit_ready && !blocked && rect_contains(hit.submit_r, mx, my)
			if spec.submit_ready {
				fill := th.primary_bg
				if shov do fill[3] *= 0.90
				draw_rect(dl, hit.submit_r, fill, bh * 0.5)
				fg := th.primary_fg
				tx := hit.submit_r.x + 14.0
				draw_text_centered_y(dl, slbl, tx, hit.submit_r, 12.5, fg, .Regular)
				if len(spec.submit_key) > 0 {
					kr := Rect{hit.submit_r.x + hit.submit_r.w - key_w - 6.0, hit.submit_r.y + (bh - 18.0) * 0.5, key_w, 18.0}
					kbg := Color{fg[0], fg[1], fg[2], 0.16}
					draw_rect(dl, kr, kbg, 5.0)
					draw_text_center(dl, spec.submit_key, kr, 10.5, fg, .Regular)
				}
			} else {
				draw_rect(dl, hit.submit_r, th.hover_fill, bh * 0.5, th.border, 1.0)
				tx := hit.submit_r.x + 14.0
				draw_text_centered_y(dl, slbl, tx, hit.submit_r, 12.5, th.text_muted, .Regular)
				if len(spec.submit_key) > 0 {
					kr := Rect{hit.submit_r.x + hit.submit_r.w - key_w - 6.0, hit.submit_r.y + (bh - 18.0) * 0.5, key_w, 18.0}
					draw_rect(dl, kr, Color{0, 0, 0, 0}, 5.0, th.border, 1.0)
					draw_text_center(dl, spec.submit_key, kr, 10.5, th.text_muted, .Regular)
				}
			}
		}
	}
	return
}

// Moves keyboard highlight up/down across `n` options.
ff_ask_move_highlight :: proc(a: ^FF_Ask_Anim, n: int, down: bool) {
	if n <= 0 do return
	if a.highlight < 0 {
		a.highlight = down ? 0 : n - 1
	} else {
		a.highlight = (a.highlight + (down ? 1 : n - 1)) % n
	}
	a.reveal = down ? 1 : -1
}

// Scrolls `row` (its y counted from the top of the list) into a `view` tall window, clear of the
// faded edges. A row taller than that shows the end it was reached from.
@(private = "file")
ff_ask_reveal :: proc(sa: ^Scroll_Area, row: Rect, view: f32, dir: int) {
	scroll_area_still(sa)
	if row.h > view {
		sa.offset = dir > 0 ? row.y : row.y + row.h - view
		return
	}
	gap := min(SCROLL_FADE_SIZE, (view - row.h) * 0.5)
	sa.offset = clamp(sa.offset, row.y + row.h + gap - view, row.y - gap)
}

// Up and Down read through a highlighted option taller than the list before they leave it.
ff_ask_scroll_in_row :: proc(a: ^FF_Ask_Anim, hit: ^FF_Ask_Hit, down: bool) -> bool {
	if a.highlight < 0 || a.highlight >= hit.opt_n do return false
	row, list := hit.opt_r[a.highlight], hit.list_r
	if row.h <= list.h do return false
	rest := down ? row.y + row.h - list.y - list.h : list.y - row.y
	if rest <= 1.0 do return false
	was := a.scroll.offset
	scroll_area_still(&a.scroll)
	step := min(rest + SCROLL_FADE_SIZE, list.h - FF_ASK_OPT_DESC_LH * 2.0)
	a.scroll.offset += down ? step : -step
	scroll_area_clamp(&a.scroll, list.h)
	ff_ask_rows_moved(hit, a.scroll.offset - was)
	return true
}

// The wheel over a card whose options do not all fit. False: nothing to scroll here.
ff_ask_wheel :: proc(a: ^FF_Ask_Anim, hit: ^FF_Ask_Hit, x, y, dy: f32, phase: i32) -> bool {
	if hit.card_r.w <= 0 || !rect_contains(hit.card_r, x, y) || a.scroll.content_h <= hit.list_r.h + 1.0 do return false
	was := scroll_shown(&a.scroll)
	scroll_area_wheel(&a.scroll, dy, hit.list_r.h, phase)
	if d := scroll_shown(&a.scroll) - was; d != 0 {
		ff_ask_rows_moved(hit, d)
		a.highlight = -1 // Enter must not pick an option that went out of view
	}
	return true
}

// A click later in the same frame finds the rows where they are now.
@(private = "file")
ff_ask_rows_moved :: proc(hit: ^FF_Ask_Hit, d: f32) {
	for &o in hit.opt_r[:hit.opt_n] do o.y -= d
}

// Extracts a 0-based option index from a single-character digit Text event ('1'..'9').
ff_ask_digit_from_text :: proc(ev: Event) -> (idx: int, ok: bool) {
	if ev.kind != .Text || ev.text_len != 1 do return -1, false
	c := ev.text[0]
	if c < '1' || c > '9' do return -1, false
	return int(c - '1'), true
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_ff_ask_card_layout_and_navigation :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_ask_ui / g_perm_ui are app-wide: test_answer_cards_keys_frames drives them too
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	opts := [3]FF_Ask_Option{
		{title = "Allow once"},
		{title = "Always allow git status …"},
		{title = "Deny"},
	}
	spec := FF_Ask_Spec{
		header  = "Run a command",
		title   = "git status --short",
		options = opts[:],
	}
	h := ff_ask_card_height(&spec, 520)
	testing.expect(t, h > 160 && h < 260, fmt.tprintf("unexpected height %f", h))

	// Adding a footer grows the card by the footer height + gap.
	spec_f := spec
	spec_f.show_submit = true
	hf := ff_ask_card_height(&spec_f, 520)
	testing.expect(t, hf > h + 30.0)

	// Long descriptions switch from inline to stacked layout automatically.
	long_opts := [2]FF_Ask_Option{
		{title = "Allow all reads (Recommended)", description = "ALLOW_ONCE for the search plus reading the oldest unread Olivia thread"},
		{title = "Deny", description = "Don't read Gmail"},
	}
	spec_l := FF_Ask_Spec{header = "Gmail read", title = "Allow these reads?", options = long_opts[:]}
	testing.expect(t, ff_ask_use_stacked(&spec_l, 520))
	testing.expect(t, !ff_ask_use_stacked(&spec, 520))

	// A row is as tall as its text: 1, 2 and 4 line descriptions, and a label that wraps.
	for d, i in ([3]string{"a", "a\nb", "a\nb\nc\nd"}) {
		lines := [3]f32{1, 2, 4}
		testing.expect_value(t, ff_ask_opt_h(&spec_l, {title = "Deny", description = d}, true, 520), 38 + lines[i] * 16)
	}
	spec_w := spec_l
	spec_w.wrap_titles = true
	testing.expect_value(t, ff_ask_opt_h(&spec_w, {title = "One\nTwo", description = "a"}, true, 520), f32(38 + 19 + 16))
	testing.expect_value(t, ff_ask_opt_h(&spec_l, {title = "One\nTwo", description = "a"}, true, 520), f32(38 + 16))
	// Past max_h the options give way, down to FF_ASK_LIST_MIN_H; a card that fits is not changed.
	full := ff_ask_card_height(&spec_l, 520)
	spec_l.max_h = full + 1
	testing.expect_value(t, ff_ask_card_height(&spec_l, 520), full)
	spec_l.max_h = full - 20
	testing.expect_value(t, ff_ask_card_height(&spec_l, 520), full - 20)
	spec_l.max_h = 1
	testing.expect_value(t, ff_ask_card_height(&spec_l, 520), full - ff_ask_list_h(&spec_l, 520) + FF_ASK_LIST_MIN_H)

	// Keyboard highlight wraps cleanly up and down.
	anim: FF_Ask_Anim
	ff_ask_anim_reset(&anim)
	ff_ask_move_highlight(&anim, 3, true)
	testing.expect_value(t, anim.highlight, 0)
	ff_ask_move_highlight(&anim, 3, true)
	testing.expect_value(t, anim.highlight, 1)
	ff_ask_move_highlight(&anim, 3, false)
	testing.expect_value(t, anim.highlight, 0)
	ff_ask_move_highlight(&anim, 3, false)
	testing.expect_value(t, anim.highlight, 2)

	// Digit extraction from Text events (macOS IME sends Text, not Key_Down, for '1'..'9').
	ev := Event{kind = .Text, text_len = 1}
	ev.text[0] = '2'
	idx, ok := ff_ask_digit_from_text(ev)
	testing.expect(t, ok && idx == 1)
	ev.text[0] = 'a'
	_, ok2 := ff_ask_digit_from_text(ev)
	testing.expect(t, !ok2)

	// Tool approval card keyboard navigation: Up/Down highlight and macOS Text digit pick.
	app := new(App_State)
	defer free(app)
	app.client.has_state = true
	app.active_agent = 0
	peer := ac_connect(&app.client) // answer_cards_tests.odin: the card hides once its answer is sent
	defer ac_disconnect(&app.client, peer)
	th := Store_Thread{id = strings.clone("t-appr")}
	defer store_thread_destroy(&th)
	append(&th.tool_approvals, Tool_Approval{
		id = strings.clone("ta-1"), tool = strings.clone("Bash"),
		title = strings.clone("Run a command"), detail = strings.clone("git status"),
		rule_label = strings.clone("Always allow git status …"),
	})
	append(&app.client.state.threads, th)
	defer delete(app.client.state.threads)
	g_perm_ui.sent_len = 0
	g_perm_ui.bound_len = 0
	testing.expect(t, approval_ui_handle_key(app, Event{kind = .Key_Down, key = .Down}))
	testing.expect_value(t, g_perm_ui.card_anim.highlight, 0)
	testing.expect(t, approval_ui_handle_key(app, Event{kind = .Key_Down, key = .Down}))
	testing.expect_value(t, g_perm_ui.card_anim.highlight, 1)
	// Digit '2' via .Text picks "Always allow..." and records sent id.
	ev.text[0] = '2'
	testing.expect(t, ask_ui_handle_text(app, ev)) // the approval owns the keys (ask_keys_owner)
	testing.expect_value(t, string(g_perm_ui.sent_buf[:g_perm_ui.sent_len]), "ta-1")
	testing.expect(t, strings.contains(ac_drain(peer), `"decision":"always"`))
	g_perm_ui.sent_len = 0
	g_perm_ui.bound_len = 0
	ff_ask_anim_reset(&g_perm_ui.card_anim)
}
