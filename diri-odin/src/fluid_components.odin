package diri

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

// ═════════════════════════════════════════════════════════════════════════════
// FLUID FUNCTIONALISM COMPONENT LIBRARY (fluidfunctionalism.com)
// - Button (full pill roundness: radius = h/2, Primary/Secondary/Outline/Ghost)
// - Tabs (full pill gliding active thumb + Fluid_Hover, zero bold!)
// - Banner (dismissible inline bar with pill CTA)
// - Breadcrumb (hierarchical trail)
// - Tooltip (floating elevated capsule with fast spring entrance)
// - CodeBlock (elevated surface + header + Copy pill + monospace body)
// - ThinkingIndicator (animated geometric pulse + cycling phase text)
// - ThinkingSteps (collapsible sequential chain-of-thought steps)
// - AskUserQuestions (qa9aa stepped flow: options, fluid hover, Other input, Skip/Next/Submit)
// - InputMessage (maJBA composer: elevated rounded card, mode pill, circular send)
// ═════════════════════════════════════════════════════════════════════════════

Button_Variant :: enum {
	Primary,
	Secondary,
	Outline,
	Ghost,
}

// Fluid Functionalism Button: full-pill roundness (radius = h * 0.5), zero bold, crisp 0.97 press!
draw_ff_button :: proc(
	dl: ^Draw_List,
	r: Rect,
	label: string,
	variant: Button_Variant,
	th: ^Theme,
	tier: Size_Tier,
	hovered, pressed, focused: bool,
	press_scale: f32 = 1.0,
) {
	sm := size_metrics(tier)
	sr := rect_scale_center(r, press_scale)
	rad := sr.h * 0.5 // Signature Fluid Functionalism full-pill roundness!

	fill := Color{0, 0, 0, 0}
	fg := th.text
	border := Color{0, 0, 0, 0}
	bw: f32 = 0

	switch variant {
	case .Primary:
		fill = th.primary_bg
		fg = th.primary_fg
		if pressed {
			fill = Color{fill[0], fill[1], fill[2], 0.84}
		} else if hovered {
			fill = Color{fill[0], fill[1], fill[2], 0.90}
		}
	case .Secondary:
		fill = pressed ? th.pressed_fill : (hovered ? th.active_fill : th.hover_fill)
		fg = th.text
	case .Outline:
		fill = pressed ? th.pressed_fill : (hovered ? th.hover_fill : Color{0, 0, 0, 0})
		border = hovered ? th.border_strong : th.border
		bw = 1.0
		fg = th.text
	case .Ghost:
		fill = pressed ? th.pressed_fill : (hovered ? th.hover_fill : Color{0, 0, 0, 0})
		fg = hovered ? th.text : th.text_secondary
	}

	if theme_skin(th).button_style != .Flat {
		is_pri := variant == .Primary
		if variant != .Ghost || hovered || pressed || true {
			_ = skin_draw_button(dl, sr, rad, th, is_pri ? .Primary : .Secondary, hovered, pressed, is_pri ? 1.0 : -1.0)
		}
		if focused {
			draw_rect(dl, rect_inset(sr, -2.0), Color{0, 0, 0, 0}, rad + 2.0, th.focus_ring, 2.0)
		}
		if is_pri {
			etch := skin_primary_btn_etch(th)
			if etch[3] > 0.01 {
				draw_text_center(dl, label, Rect{sr.x, sr.y + 0.8, sr.w, sr.h}, sm.body_pt - 1.0, etch, .Regular)
			}
			fstyle: Font_Style = theme_skin(th).button_style == .Classic_3D_Bevel || skin_on_alert(th) ? .Bold : .Regular
			draw_text_center(dl, label, sr, sm.body_pt - 1.0, skin_primary_btn_fg(th), fstyle)
		} else {
			draw_text_center(dl, label, sr, sm.body_pt - 1.0, th.text, skin_on_alert(th) ? .Bold : .Regular)
		}
		return
	}

	if fill[3] > 0.001 || bw > 0 {
		draw_rect(dl, sr, fill, rad, border, bw)
	}
	if focused {
		draw_rect(dl, rect_inset(sr, -1.5), Color{0, 0, 0, 0}, rad + 1.5, th.focus_ring, 1.5)
	}
	draw_text_center(dl, label, r, sm.body_pt - 0.5, fg, .Regular)
}

// Fluid Functionalism Tabs: full-pill container with spring-gliding active pill + Fluid_Hover!
// (Strictly .Regular weight on selected tab — never bold!)
draw_ff_tabs :: proc(
	dl: ^Draw_List,
	r: Rect,
	options: []string,
	active_idx: int,
	thumb_pos: f32,
	fh: ^Fluid_Hover,
	th: ^Theme,
	tier: Size_Tier,
) -> (slot_w: f32) {
	sm := size_metrics(tier)
	n := f32(max(1, len(options)))
	pad: f32 = 3.0
	draw_rect(dl, r, th.hover_fill, r.h * 0.5, th.border, 1.0)

	inner := Rect{r.x + pad, r.y + pad, max(0, r.w - pad * 2), max(0, r.h - pad * 2)}
	slot_w = inner.w / n

	if fh != nil {
		draw_fluid_hover(dl, fh, th.hover_fill, inner.h * 0.5)
	}

	thumb_r := Rect{inner.x + thumb_pos * slot_w, inner.y, slot_w, inner.h}
	thumb_fill := th.dark ? th.surfaces[3] : th.surfaces[1]
	if !th.dark {
		draw_shadow(dl, thumb_r, inner.h * 0.5, 4.0, 1.0, Color{0, 0, 0, 0.05})
	}
	draw_rect(dl, thumb_r, thumb_fill, inner.h * 0.5, th.border, 0.5)

	for opt, i in options {
		cell := Rect{inner.x + f32(i) * slot_w, inner.y, slot_w, inner.h}
		col := (i == active_idx) ? th.text : th.text_secondary
		draw_text_center(dl, opt, cell, sm.cap_pt + 0.5, col, .Regular)
	}
	return slot_w
}

// Inline labeled pill segmented row (used inside Settings Dialog)
draw_ff_segmented_row :: proc(
	dl: ^Draw_List,
	r: Rect,
	label: string,
	options: []string,
	active_idx: int,
	thumb_pos: f32,
	th: ^Theme,
	tier: Size_Tier,
) -> (seg_r: Rect, slot_w: f32) {
	sm := size_metrics(tier)
	n := f32(max(1, len(options)))
	seg_w := min(r.w * 0.58, max(124.0, n * 64.0))
	seg_r = Rect{r.x + r.w - seg_w, r.y + 2, seg_w, r.h - 4}
	label_max := max(0, seg_r.x - r.x - 10)
	draw_text_ellipsized(dl, label, r.x, r, label_max, sm.body_pt - 0.5, th.text_secondary, .Regular)
	slot_w = draw_ff_tabs(dl, seg_r, options, active_idx, thumb_pos, nil, th, tier)
	return seg_r, slot_w
}

// Fluid Functionalism Breadcrumb, static form (no session behind it yet). The live, interactive
// trail with ancestors, collapse and hover is bc_draw in breadcrumb.odin.
draw_ff_breadcrumb :: proc(
	dl: ^Draw_List,
	x, y, h, max_w: f32,
	parent_lbl, current_lbl: string,
	th: ^Theme,
	tier: Size_Tier,
	mx, my: f32,
	blocked: bool,
	dimmed: bool = false,
) -> (parent_r: Rect) {
	return bc_draw_static(dl, x, y, h, max_w, parent_lbl, current_lbl, th, tier, dimmed)
}

// Fluid Functionalism ThinkingIndicator: animated matrix dots + the agent's real activity label
// (see agent_activity.odin) and an optional quieter trailing `meta` (elapsed time).
draw_ff_thinking_indicator :: proc(
	dl: ^Draw_List,
	x, y, max_w: f32,
	phase_sec: f64,
	label: string,
	meta: string,
	th: ^Theme,
	tier: Size_Tier,
) -> f32 {
	sm := size_metrics(tier)
	h: f32 = 24.0
	pt := sm.cap_pt + 0.5
	if skin_has_progress_bar(th) {
		bar_w := min(116.0, max(56.0, max_w * 0.34))
		bar_r := Rect{x, y + (h - 12.0) * 0.5, bar_w, 12.0}
		_ = skin_draw_progress_bar(dl, bar_r, th)
		tx := x + bar_w + 10.0
		avail := max(0, max_w - (bar_w + 10.0))
		meta_w := len(meta) > 0 ? measure_text(meta, pt, .Regular) + 6.0 : 0.0
		lbl_w := min(measure_text(label, pt, .Regular), max(0, avail - meta_w))
		draw_text_ellipsized(dl, label, tx, Rect{tx, y, lbl_w + 1, h}, lbl_w + 1, pt, th.text_secondary, .Regular)
		if len(meta) > 0 && meta_w < avail {
			mcol := th.text_muted
			mcol[3] *= 0.85
			draw_text_centered_y(dl, meta, tx + lbl_w + 6.0, Rect{tx + lbl_w + 6.0, y, meta_w, h}, pt, mcol, .Regular)
		}
		return h
	}
	draw_working_mark(dl, x + 7.0, y + h * 0.5, phase_sec, th.text_secondary)
	avail := max(0, max_w - 22)
	meta_w := len(meta) > 0 ? measure_text(meta, pt, .Regular) + 6.0 : 0.0
	lbl_w := min(measure_text(label, pt, .Regular), max(0, avail - meta_w))
	draw_text_ellipsized(dl, label, x + 22, Rect{x + 22, y, lbl_w + 1, h}, lbl_w + 1, pt, th.text_muted, .Regular)
	if len(meta) > 0 && meta_w < avail {
		mcol := th.text_muted
		mcol[3] *= 0.7
		draw_text_centered_y(dl, meta, x + 22 + lbl_w + 6.0, Rect{x + 22 + lbl_w + 6.0, y, meta_w, h}, pt, mcol, .Regular)
	}
	return h
}

// Brand-accurate tint for each official SVG agent & captured-link brand logo
agent_logo_tint :: proc(logo_id: Logo_Kind, th: ^Theme) -> Color {
	switch logo_id {
	case .Claude: return Color{0.85, 0.47, 0.34, 1.0}
	case .Gemini: return Color{0.31, 0.56, 0.98, 1.0}
	case .Slack: return Color{0.88, 0.24, 0.44, 1.0}
	case .Linear: return Color{0.44, 0.50, 0.94, 1.0}
	case .Figma: return Color{0.64, 0.35, 1.00, 1.0}
	case .Sentry: return th.dark ? Color{0.66, 0.58, 0.90, 1.0} : Color{0.21, 0.18, 0.35, 1.0}
	case .Git: return Color{0.94, 0.31, 0.20, 1.0}
	case .None, .Codex, .Pi, .OpenCode, .Cursor, .Amp, .GitHub, .Notion, .Vercel, .Grok: // monochrome
	}
	return th.text
}

// Formats worked duration ("Worked for 10m 10s", "Worked for 42s")
format_worked_duration :: proc(secs: int, buf: []u8) -> string {
	if secs <= 0 do return "Worked"
	if secs < 60 {
		return fmt.bprintf(buf, "Worked for %ds", secs)
	}
	mins := secs / 60
	rem_s := secs % 60
	if mins < 60 {
		if rem_s == 0 do return fmt.bprintf(buf, "Worked for %dm", mins)
		return fmt.bprintf(buf, "Worked for %dm %ds", mins, rem_s)
	}
	hrs := mins / 60
	rem_m := mins % 60
	return fmt.bprintf(buf, "Worked for %dh %dm", hrs, rem_m)
}

classify_step_icon :: proc(step: string) -> (icon: UI_Icon, is_narration: bool) {
	if strings.has_prefix(step, "Denied: ") do return .X_Close, false // a refused tool (gemini_acp.odin)
	if strings.has_prefix(step, "Failed: ") do return .Alert_Circle, false
	if strings.has_prefix(step, "Edited ") || strings.has_prefix(step, "Wrote ") {
		return .Edit_03, false
	}
	if strings.has_prefix(step, "Run ") || strings.has_prefix(step, "Using Bash") {
		return .Terminal_Square, false
	}
	if strings.has_prefix(step, "Read ") {
		return .File_06, false
	}
	if strings.has_prefix(step, "Search ") || strings.has_prefix(step, "Find ") {
		return .Search_Md, false
	}
	if strings.has_prefix(step, "Fetch ") || strings.has_prefix(step, "Web search") || strings.contains(step, " · ") {
		return .Globe_02, false
	}
	if strings.has_prefix(step, "Error") || strings.has_prefix(step, "Failed") {
		return .Alert_Circle, false
	}
	if strings.has_prefix(step, "Updated plan") || strings.has_prefix(step, "Subagent") || strings.has_prefix(step, "Using ") {
		return .Lightbulb_02, false
	}
	return .Info_Circle, true
}

// Neutral Fluid Functionalism Text Input (used in CommandMenu, composer & inline fields)
draw_ff_text_input :: proc(
	dl: ^Draw_List,
	r: Rect,
	field: ^Text_Field,
	placeholder: string,
	focused: bool,
	th: ^Theme,
	out_ime_rect: ^[4]f32,
	radius: f32 = 10.0,
	frameless: bool = false,
	top_aligned: bool = false,
	size: f32 = 0, // 0 = 14.5 frameless, 13 framed
	masked: bool = false,
) {
	if !frameless {
		if !skin_draw_input_well(dl, r, radius, th, focused) {
			bg := th.dark ? th.surfaces[1] : th.surfaces[2]
			border := focused ? th.border_strong : th.border
			draw_rect(dl, r, bg, radius, border, 1.0)
		}
	}

	raw_txt := field_str(field)
	raw_marked := field_marked(field)
	txt := raw_txt
	marked := raw_marked
	c := field_cursor(field)
	sel_lo, sel_hi, has_sel := field_sel_range(field)
	if masked && (len(raw_txt) > 0 || len(raw_marked) > 0) {
		// Replace each UTF-8 rune with '•' visually and remap byte offsets accordingly.
		mask_runes :: proc(s: string, split_a, split_b, split_c: int) -> (out: string, ma, mb, mc: int) {
			sb := strings.builder_make(context.temp_allocator)
			for _, bi in s {
				if bi == split_a do ma = strings.builder_len(sb)
				if bi == split_b do mb = strings.builder_len(sb)
				if bi == split_c do mc = strings.builder_len(sb)
				strings.write_string(&sb, "•")
			}
			if split_a >= len(s) do ma = strings.builder_len(sb)
			if split_b >= len(s) do mb = strings.builder_len(sb)
			if split_c >= len(s) do mc = strings.builder_len(sb)
			return strings.to_string(sb), ma, mb, mc
		}
		txt, c, sel_lo, sel_hi = mask_runes(raw_txt, c, sel_lo, sel_hi)
		if len(raw_marked) > 0 {
			marked, _, _, _ = mask_runes(raw_marked, 0, 0, 0)
		}
	}
	tx := r.x + (frameless ? 0.0 : 12.0)
	caret_col := skin_caret_color(th)
	inner := Rect{r.x + (frameless ? 0.0 : 6.0), r.y, max(0, r.w - (frameless ? 0.0 : 12.0)), max(0, r.h)}
	old := clip_push(dl, inner)
	defer dl.clip = old

	pt: f32 = size > 0 ? size : (frameless ? 14.5 : 13.0)
	line_h: f32 = min(r.h, frameless ? 24.0 : 22.0)
	line_y := top_aligned ? r.y : (r.y + (r.h - line_h) * 0.5)
	line_box := Rect{r.x, line_y, r.w, line_h}
	caret_h: f32 = frameless && size == 0 ? 18.0 : min(16.0, line_h - 4.0)
	caret_y := line_box.y + (line_box.h - caret_h) * 0.5

	if len(txt) == 0 && len(marked) == 0 {
		draw_text_centered_y(dl, placeholder, tx, line_box, pt, th.text_muted, .Regular)
		if focused {
			if caret_visible(tx, caret_y, 1.5, caret_h) do draw_rect(dl, Rect{tx, caret_y, 1.5, caret_h}, caret_col, 0.75)
			out_ime_rect^ = {tx, caret_y, 2, caret_h}
		}
	} else {
		pre_w := measure_text(txt[:c], pt, .Regular)
		mw := len(marked) > 0 ? measure_text(marked, pt, .Regular) : 0.0
		avail := max(30.0, inner.w - 14.0)
		scroll_x := (pre_w + mw) > avail ? (pre_w + mw - avail) : 0.0
		dx := tx - scroll_x
		show_sel := has_sel && focused && len(marked) == 0
		if show_sel {
			// Hugs exact line height cleanly (never a giant tall box!)
			sx0 := dx + measure_text(txt[:sel_lo], pt, .Regular)
			sx1 := dx + measure_text(txt[:sel_hi], pt, .Regular)
			sel_bg := th.skin != .Default ? theme_tok(th, .Selection) : (th.dark ? FF_SEL_DARK : FF_SEL_LIGHT)
			draw_rect(dl, Rect{sx0 - 1, line_box.y + 1, max(4.0, sx1 - sx0 + 2), line_box.h - 2}, sel_bg, th.skin != .Default ? 1.5 : 4.0)
		}
		x := dx
		if c > 0 {
			x += draw_text_centered_y(dl, txt[:c], x, line_box, pt, th.text, .Regular)
		}
		if len(marked) > 0 {
			mw = draw_text_centered_y(dl, marked, x, line_box, pt, th.text, .Regular)
			draw_rect(dl, Rect{x, line_box.y + line_box.h - 2, mw, 1.5}, caret_col)
			x += mw
		}
		if c < len(txt) {
			draw_text_centered_y(dl, txt[c:], x, line_box, pt, th.text, .Regular)
		}
		if focused {
			cx := x + 1.0
			if !show_sel && caret_visible(cx, caret_y, 1.5, caret_h) do draw_rect(dl, Rect{cx, caret_y, 1.5, caret_h}, caret_col, 0.75)
			out_ime_rect^ = {cx, caret_y, 2, caret_h}
		}
	}
}

COMPOSER_FONT_PT    :: f32(15.0)
COMPOSER_LINE_H     :: f32(23.0)
COMPOSER_MAX_TEXT_H :: f32(176.0) // Up to 8 visible lines before vertical scroll kicks in

Composer_Wrapped_Line :: struct {
	start: int,
	end:   int,
}

// Wraps UTF-8 text into visual lines respecting explicit `\n`, soft word boundaries,
// AND pixel-exact hard breaks on unbreakable long tokens (such as URLs!).
composer_wrap_lines :: proc(
	txt: string,
	max_w: f32,
	pt: f32,
	out: ^[dynamic]Composer_Wrapped_Line,
) {
	clear(out)
	if len(txt) == 0 {
		append(out, Composer_Wrapped_Line{0, 0})
		return
	}
	avail := max(40.0, max_w)
	if !wrap_on_main_thread() {
		composer_wrap_fresh(txt, avail, pt, out, nil)
		return
	}
	if composer_wrap_kept_get(txt, avail, pt, out) do return // text_wrap_fit.odin
	reuse := composer_wrap_reuse_begin(txt, avail, pt, out)
	composer_wrap_fresh(txt, avail, pt, out, &reuse)
	composer_wrap_kept_put(txt, avail, pt, out[:])
}

// Wraps from reuse.from (the start without one) and appends to out.
composer_wrap_fresh :: proc(txt: string, avail, pt: f32, out: ^[dynamic]Composer_Wrapped_Line, reuse: ^Composer_Wrap_Reuse) {
	pos := reuse != nil ? reuse.from : 0
	for pos <= len(txt) {
		nl := pos
		for nl < len(txt) && txt[nl] != '\n' {
			nl += 1
		}
		para_end := nl
		if reuse != nil && composer_wrap_reuse_tail(reuse, pos, out) do return
		if pos == para_end {
			append(out, Composer_Wrapped_Line{pos, pos})
		} else {
			cur := pos
			for cur < para_end {
				if reuse != nil && composer_wrap_reuse_tail(reuse, cur, out) do return
				seg := txt[cur:para_end]
				best, _ := text_fit_prefix(seg, avail, pt, .Regular) // text_wrap_fit.odin
				if best >= len(seg) {
					append(out, Composer_Wrapped_Line{cur, para_end})
					cur = para_end
					break
				}
				if best <= 0 {
					_, rw := utf8.decode_rune_in_string(seg)
					best = max(1, rw)
				}
				// Prefer breaking at last space unless the token is unbreakable (like a URL!)
				cut := best
				next_cur := cur + best
				if cur + best < para_end {
					sp := -1
					for k := best; k > 0; k -= 1 {
						if seg[k - 1] == ' ' || seg[k - 1] == '\t' {
							sp = k - 1
							break
						}
					}
					if sp > 0 {
						cut = sp
						next_cur = cur + sp + 1
					}
				}
				append(out, Composer_Wrapped_Line{cur, cur + cut})
				cur = next_cur
			}
		}
		if nl < len(txt) {
			pos = nl + 1
			if pos == len(txt) {
				append(out, Composer_Wrapped_Line{pos, pos})
				break
			}
		} else {
			break
		}
	}
}

COMPOSER_ATT_ITEM_H   :: f32(36.0)
COMPOSER_ATT_GAP      :: f32(8.0)
COMPOSER_ATT_TOP_PAD  :: f32(10.0)
COMPOSER_ATT_STRIP_H  :: COMPOSER_ATT_TOP_PAD + COMPOSER_ATT_ITEM_H // 46.0 (single row)
COMPOSER_ATT_MAX_ROWS :: 3
COMPOSER_ATT_MAX_H    :: COMPOSER_ATT_TOP_PAD + f32(COMPOSER_ATT_MAX_ROWS) * COMPOSER_ATT_ITEM_H + f32(COMPOSER_ATT_MAX_ROWS - 1) * COMPOSER_ATT_GAP

Composer_Attachment_Hit :: struct {
	remove_rects: [COMPOSER_MAX_ATTACHMENTS]Rect,
	att_indices:  [COMPOSER_MAX_ATTACHMENTS]int,
	count:        int,
	strip_r:      Rect,
	max_scroll_y: f32,
}

composer_att_strip_metrics :: proc(attachments: []string, box_w: f32, numbered: bool = false) -> (visible_h, content_h: f32) {
	vis_cnt := min(len(attachments), COMPOSER_MAX_ATTACHMENTS)
	if vis_cnt == 0 do return 0.0, 0.0
	avail_w := max(44.0, box_w - 28.0)
	ax: f32 = 0.0
	rows := 1
	for ai in 0 ..< vis_cnt {
		p := attachments[ai]
		inum := 0
		if numbered {
			if ikey := composer_inline_key_for(p); ikey >= 0 do inum = composer_inline_num(ikey)
		}
		pw := min(composer_att_tile_w(p, inum), avail_w)
		if ax > 0.0 && ax + pw > avail_w {
			rows += 1
			ax = 0.0
		}
		ax += pw + COMPOSER_ATT_GAP
	}
	content_h = f32(rows) * COMPOSER_ATT_ITEM_H + f32(rows - 1) * COMPOSER_ATT_GAP
	visible_h = min(COMPOSER_ATT_TOP_PAD + content_h, COMPOSER_ATT_MAX_H)
	return
}

Composer_Voice_Hit :: struct {
	mic_r:      Rect,
	cancel_r:   Rect, // dictation pill ✕ (composer_voice.odin)
	done_r:     Rect, // dictation pill ✓
	settings_r: Rect, // "Settings" or "Continue" action inside permission pill
}

// `atts`: the attachments of a field that isn't the live composer.
composer_desired_height :: proc(field: ^Text_Field, col_w: f32, is_home: bool, att_count: int = 0, atts: []string = nil) -> f32 {
	_ = is_home
	att_h: f32 = 0.0
	if att_count > 0 {
		if field == &g_app.composer_field && len(g_app.composer_attachments) > 0 {
			att_h, _ = composer_att_strip_metrics(g_app.composer_attachments[:], col_w, true)
		} else if len(atts) > 0 {
			att_h, _ = composer_att_strip_metrics(atts, col_w, composer_has_parts(field))
		} else {
			att_h = COMPOSER_ATT_STRIP_H
		}
	}
	if composer_has_parts(field) {
		att_h += composer_paste_chips_area_h(col_w) // composer_paste.odin
		att_h += composer_secrets_area_h(col_w) // composer_secrets.odin
	}
	// composer_split.odin: one line when empty so the prompt and button row share a centerline.
	btn_h := composer_btn_h(g_app.size_tier)
	text_h := COMPOSER_LINE_H
	if field != nil && (field.len > 0 || field.marked_len > 0) {
		full := composer_live_text(field) // composer_blocks.odin
		if field == &g_app.composer_field && privacy_mode_active() && field.marked_len == 0 {
			full = privacy_redact_text(full, context.temp_allocator)
		}
		scratch: [dynamic]Composer_Wrapped_Line
		scratch.allocator = context.temp_allocator
		lines := composer_wrap_slice_for_field(field, full, composer_text_w(col_w), COMPOSER_FONT_PT, &scratch)
		rows := composer_rows(field, full, lines, composer_text_w(col_w))
		text_h = min(composer_rows_h(&rows), COMPOSER_MAX_TEXT_H)
	}
	return att_h + composer_box_h(text_h, btn_h) + COMPOSER_META_TOTAL
}

composer_max_scroll_y :: proc(field: ^Text_Field, input_r: Rect) -> f32 {
	if field == nil || input_r.h <= 0 do return 0
	full := composer_live_text(field)
	scratch: [dynamic]Composer_Wrapped_Line
	scratch.allocator = context.temp_allocator
	lines := composer_wrap_slice_for_field(field, full, composer_wrap_w(input_r.w), COMPOSER_FONT_PT, &scratch)
	rows := composer_rows(field, full, lines, composer_wrap_w(input_r.w))
	return max(0.0, composer_rows_h(&rows) - input_r.h)
}

draw_ff_multiline_input :: proc(
	dl: ^Draw_List,
	r: Rect,
	field: ^Text_Field,
	placeholder: string,
	focused: bool,
	th: ^Theme,
	out_ime_rect: ^[4]f32,
) {
	edit_register_text_hit(field, r) // pointer caret placement & selection (edit_commands.odin)
	if field == &g_app.composer_field do composer_mention_hits_reset() // inline token × hit rects (mention_tokens.odin)
	txt := field_str(field)
	marked := field_marked(field)
	pt := COMPOSER_FONT_PT
	line_h := COMPOSER_LINE_H
	caret_col := skin_caret_color(th)
	caret_h: f32 = 18.0

	old := clip_push(dl, composer_text_clip(field, r))
	defer dl.clip = old

	if len(txt) == 0 && len(marked) == 0 {
		field.scroll_y = 0
		snap_caret := composer_smooth_sync_text(field, "", 0, false, focused)
		ny_typed(field, "", 0, focused) // new_year.odin
		_ = composer_smooth_scroll_y(field, 0.0, false)
		line_box := Rect{r.x, r.y, r.w, line_h}
		caret_local_y := (line_h - caret_h) * 0.5
		composer_dust_draw(dl, field, old, nil) // composer_dust.odin
		draw_text_centered_y(dl, placeholder, r.x, line_box, pt, composer_dust_hint(field, th.text_muted), .Regular)
		if focused {
			composer_smooth_draw_caret(dl, field, r, 0.0, 0.0, caret_local_y, caret_h, caret_col, out_ime_rect, snap_caret)
		}
		return
	}

	cur_pos := field_cursor(field)
	mark_start := cur_pos
	mark_end := cur_pos + len(marked)
	full := (len(marked) > 0) ? fmt.tprintf("%s%s%s", txt[:cur_pos], marked, txt[cur_pos:]) : txt
	sel_lo, sel_hi, has_sel := field_sel_range(field)
	if field == &g_app.composer_field && privacy_mode_active() && len(marked) == 0 {
		full, mark_end, sel_lo, sel_hi = privacy_redact_composer_display(full, mark_end, sel_lo, sel_hi, context.temp_allocator)
		mark_start = mark_end
	}
	snap_caret := composer_smooth_sync_text(field, full, mark_end, len(marked) > 0, focused)
	ny_typed(field, full, mark_end, len(marked) == 0 && focused) // new_year.odin
	scratch: [dynamic]Composer_Wrapped_Line
	scratch.allocator = context.temp_allocator
	avail_w := composer_wrap_w(r.w)
	lines := composer_wrap_slice_for_field(field, full, avail_w, pt, &scratch)

	// Locate exact line index for the live caret (`mark_end` in `full`) in O(log N)
	caret_full_pos := mark_end
	caret_line_idx := max(0, len(lines) - 1)
	{
		lo, hi := 0, len(lines) - 1
		for lo <= hi {
			mid := (lo + hi) / 2
			ln := lines[mid]
			if caret_full_pos < ln.start {
				hi = mid - 1
			} else if caret_full_pos > ln.end {
				lo = mid + 1
			} else {
				caret_line_idx = mid
				// If caret sits right at a soft-wrapped space boundary, prefer start of next line if next line starts at caret_full_pos
				if caret_full_pos == ln.end && mid + 1 < len(lines) && lines[mid + 1].start == caret_full_pos {
					caret_line_idx = mid + 1
				}
				break
			}
		}
	}

	// Quotes are blocks between the lines, each as high as it needs (composer_blocks.odin).
	rows := composer_rows(field, full, lines, avail_w)
	caret_line_idx = composer_rows_caret_line(&rows, lines, caret_line_idx, caret_full_pos)

	content_h := composer_rows_h(&rows)
	max_scroll := max(0.0, content_h - r.h)
	// Follow the caret only when it moved or the text changed, so the wheel can scroll away from it.
	caret_moved := caret_full_pos != field.shown_caret || len(full) != field.shown_len
	field.shown_caret, field.shown_len = caret_full_pos, len(full)
	caret_top := composer_rows_top(&rows, caret_line_idx)
	caret_bot := caret_top + line_h
	if caret_moved do field.stick_bottom = caret_full_pos == len(full) // whatever moved it: the end holds only while it is there
	// A new width wraps the draft anew and moves the caret's line: a caret that was in view stays there.
	refit := field == &g_app.composer_field && g_cq.caret_seen && g_cq.view != {r.w, r.h} && g_cq.hold == 0
	if field.stick_bottom || max_scroll <= 0 {
		field.scroll_y = max_scroll
	} else if !caret_moved && !refit {
		if rows.n > 0 do composer_quotes_hold(&rows, &field.scroll_y, r.h, caret_top, caret_bot) // one was just opened or closed
		field.scroll_y = clamp(field.scroll_y, 0.0, max_scroll)
	} else {
		// Keep active caret line smoothly inside the visible composer viewport!
		if caret_top < field.scroll_y {
			field.scroll_y = caret_top
		} else if caret_bot > field.scroll_y + r.h {
			field.scroll_y = caret_bot - r.h
		}
		field.scroll_y = clamp(field.scroll_y, 0.0, max_scroll)
	}
	if field == &g_app.composer_field {
		g_cq.hold = 0
		g_cq.view = {r.w, r.h}
		g_cq.caret_seen = caret_top >= field.scroll_y - 0.5 && caret_bot <= field.scroll_y + r.h + 0.5
	}
	shown_scroll_y := composer_smooth_scroll_y(field, max_scroll, caret_moved)

	if field == &g_app.composer_field do home_send_note_text(r, shown_scroll_y) // home_send.odin
	sel_col := th.skin != .Default ? theme_tok(th, .Selection) : (th.dark ? Color{0.28, 0.56, 0.98, 0.36} : Color{0.20, 0.50, 0.96, 0.24})

	caret_local_x := f32(0.0)
	caret_local_y := (line_h - caret_h) * 0.5

	// Iterate only the visible line range instead of all 1,000+ wrapped lines.
	first_vis := composer_rows_at(&rows, max(0, shown_scroll_y - 2.0))
	last_vis := min(len(lines), composer_rows_at(&rows, shown_scroll_y + r.h + 2.0) + 2)
	voice_ink_begin(&g_cvoice.rim, &g_cvoice.dict, field, full) // composer_voice_rim.odin
	if g_cdust.on && field == &g_app.composer_field { // composer_dust.odin: behind these words
		cover: [CD_LINES]Cd_Cover
		cn := 0
		for li in first_vis ..< min(last_vis, first_vis + CD_LINES) {
			ln := lines[li]
			y := r.y + composer_rows_top(&rows, li) - shown_scroll_y
			b := composer_rows_block(&rows, li)
			cover[cn] = {y, y + (b != nil ? b.h : line_h), b != nil ? max(f32) : r.x + (ln.end > ln.start ? composer_line_x_at(field, full, ln.start, ln.end, pt) : 0)}
			cn += 1
		}
		composer_dust_draw(dl, field, old, cover[:cn])
	}
	ink_q0 := dl.count
	for li in first_vis ..< last_vis {
		ln := lines[li]
		ly := r.y + composer_rows_top(&rows, li) - shown_scroll_y
		if b := composer_rows_block(&rows, li); b != nil {
			if ly > r.y + r.h + 2.0 || ly + b.h < r.y - 2.0 do continue
			tint: Maybe(Color)
			if has_sel && focused && sel_lo <= ln.start && sel_hi >= ln.end do tint = sel_col
			composer_block_draw(dl, b.key, Rect{r.x, ly, avail_w, b.h}, ly - r.y, th, tint)
			continue
		}
		if ly + line_h < r.y - 2.0 || ly > r.y + r.h + 2.0 do continue
		line_box := Rect{r.x, ly, r.w, line_h}
		seg := full[ln.start:ln.end]

		// Continuous rectangular selection highlight for [sel_lo, sel_hi)
		if has_sel && len(marked) == 0 && focused {
			s0 := max(ln.start, sel_lo)
			s1 := min(ln.end, sel_hi)
			if s1 > s0 || (sel_lo <= ln.start && sel_hi > ln.end) {
				hx0 := r.x + ((s0 > ln.start) ? composer_line_x_at(field, full, ln.start, s0, pt) : 0.0)
				hx1 := r.x + ((s1 > ln.start) ? composer_line_x_at(field, full, ln.start, s1, pt) : 6.0)
				if s1 == s0 do hx1 = hx0 + 6.0
				draw_rect(dl, Rect{hx0, ly + 1.0, min(r.w - (hx0 - r.x), max(4.0, hx1 - hx0)), line_h - 2.0}, sel_col, 2.5)
			}
		}

		// Each standalone "/goal" word on this line wears a small beam of its own (goal_beam.odin).
		if field == &g_app.composer_field && g_goal_beam.fade > 0.002 {
			draw_goal_words_on_line(dl, full, ln.start, ln.end, r.x, line_box, pt, th, nil, field)
		}

		// Render prefix text, optional IME marked text with underline, and suffix text
		end_x := r.x
		if len(marked) == 0 {
			q0 := dl.count
			if len(seg) > 0 && !composer_draw_line_with_mentions(dl, field, full, ln.start, ln.end, end_x, line_box, pt, th.text, th) { // mention_tokens.odin
				end_x += draw_text_centered_y(dl, seg, end_x, line_box, pt, th.text, .Regular)
			}
			composer_smooth_line_reveals(dl, q0, field, full, ln.start, ln.end, r.x, pt)
			ny_line(dl, q0, field, full, ln.start, ln.end, r.x, line_box, pt, th) // new_year.odin
			voice_ink_line(dl, q0, &g_cvoice.rim, field, full, lines, first_vis, li, r.x, avail_w, pt)
		} else {
			// Prefix before IME marked range
			if ln.start < mark_start {
				p_end := min(ln.end, mark_start)
				if p_end > ln.start {
					end_x += draw_text_centered_y(dl, full[ln.start:p_end], end_x, line_box, pt, th.text, .Regular)
				}
			}
			// IME marked range (underlined)
			m0 := max(ln.start, mark_start)
			m1 := min(ln.end, mark_end)
			if m1 > m0 {
				mw := draw_text_centered_y(dl, full[m0:m1], end_x, line_box, pt, th.text, .Regular)
				draw_rect(dl, Rect{end_x, ly + line_h - 2, mw, 1.5}, caret_col)
				end_x += mw
			}
			// Suffix after IME marked range
			if ln.end > mark_end {
				s_start := max(ln.start, mark_end)
				if ln.end > s_start {
					end_x += draw_text_centered_y(dl, full[s_start:ln.end], end_x, line_box, pt, th.text, .Regular)
				}
			}
		}

		// A selected attachment is tinted like selected text, over its chip (inline_images.odin).
		if has_sel && len(marked) == 0 && focused && inline_has_tok(seg) {
			baseline := line_box.y + line_h * 0.5 + pt * 0.35
			for p := max(ln.start, sel_lo); p < min(ln.end, sel_hi); p += 1 {
				if _, ok := inline_tok_at(full, p); !ok do continue
				tx := r.x + (p > ln.start ? measure_text(full[ln.start:p], pt, .Regular) : 0.0)
				draw_rect(dl, inline_tok_rect(tx, baseline, pt), sel_col, INLINE_TOK_R)
			}
		}
	}

	composer_dust_note(dl, field, ink_q0, r, shown_scroll_y) // composer_dust.odin: two indices, in case these words are deleted next

	if caret_line_idx >= 0 && caret_line_idx < len(lines) {
		ln := lines[caret_line_idx]
		c_in_line := clamp(caret_full_pos, ln.start, ln.end)
		cw := (c_in_line > ln.start) ? composer_line_x_at(field, full, ln.start, c_in_line, pt) : 0.0
		caret_local_x = min(max(0.0, r.w - 2.0), cw + (c_in_line > ln.start ? 0.5 : 0.0))
		caret_local_y = composer_rows_top(&rows, caret_line_idx) + (line_h - caret_h) * 0.5
		if composer_rows_block(&rows, caret_line_idx) != nil { // beside the quote, level with its number
			caret_local_x = -CQ_CARET_OUT + 1.0
			caret_local_y += CQ_BLOCK_PAD + 1.5 + (inline_tok_h(pt) - line_h) * 0.5
		}
	}

	if focused && !has_sel {
		composer_smooth_draw_caret(dl, field, r, shown_scroll_y, caret_local_x, caret_local_y, caret_h, caret_col, out_ime_rect, snap_caret)
	}

	if max_scroll > 1.0 && content_h > 1.0 {
		frac := clamp(r.h / content_h, 0.14, 1.0)
		th_h := max(18.0, r.h * frac)
		ty := r.y + (shown_scroll_y / max_scroll) * (r.h - th_h)
		sb_col := th.dark ? Color{1, 1, 1, 0.22} : Color{0, 0, 0, 0.18}
		draw_rect(dl, Rect{r.x + r.w - 3.0, ty, 3.0, th_h}, sb_col, 1.5)
	}
}

composer_att_remove_hovered :: proc(hit: ^Composer_Attachment_Hit, mx, my: f32) -> bool {
	if hit == nil do return false
	for i in 0 ..< hit.count {
		if rect_contains(hit.remove_rects[i], mx, my) do return true
	}
	return false
}

// A tile in the composer's attachment strip: a thumbnail, or a file's icon and name.
composer_att_tile_w :: proc(p: string, num: int) -> f32 {
	if attachment_is_image(p) do return 44.0
	if attachment_is_video(p) do return 52.0
	return clamp(measure_text(att_base_name(p), 11.5, .Regular) + 46.0 + att_num_w(num), 72.0, 168.0)
}

// Fluid Functionalism InputMessage (maJBA chat composer with attachments strip, multiline wrap,
// Model Switcher, Voice Mic/TTS controls & Stop button)
// The box travels through the chat without the settings row (composer_go.odin).
Composer_Part :: enum {All, Box, Row}

draw_ff_input_message :: proc(
	dl: ^Draw_List,
	r: Rect,
	field: ^Text_Field,
	placeholder: string,
	mode_label: string,
	model_logo_id: Logo_Kind,
	is_running: bool,
	focused: bool,
	mode_open: bool,
	send_scale: f32,
	th: ^Theme,
	tier: Size_Tier,
	mx, my: f32,
	blocked: bool,
	out_ime_rect: ^[4]f32,
	attachments: []string = nil,
	out_att_hit: ^Composer_Attachment_Hit = nil,
	voice: ^Voice_State = nil,
	out_voice_hit: ^Composer_Voice_Hit = nil,
	solid_over_blur: bool = false,
	chip: Model_Chip = {}, // the model with its levels (model_line.odin); else mode_label alone
	part: Composer_Part = .All,
) -> (input_r, attach_r, mode_r, send_r: Rect) {
	// composer_split.odin: the box for writing, and the settings row under it
	g := len(chip.spec.label) > 0 ? composer_geom_chip(r, tier, chip) : composer_geom(r, tier, measure_text(mode_label, 12.5, .Regular))
	box := g.box
	btn_h := g.btn_h
	send_r = g.send
	if part != .Row {
		level := th.dark ? 2 : 3
		rad := COMPOSER_RADIUS
		use_glass := part == .All && glass_enabled() && !glass_workspace_covered() && field == &g_app.composer_field
		glass_tok: Glass_Token
		if use_glass {
			glass_tok = glass_surface_begin(dl, GLASS_ID_COMPOSER, box, rad, interactive = true, merge_group = 1)
		} else if !skin_draw_input_well(dl, box, rad, th, focused) {
			if th.dark {
				draw_shadow(dl, box, rad, 10.0, 2.0, Color{0, 0, 0, 0.14})
			} else {
				draw_shadow(dl, box, rad, 14.0, 3.0, Color{0, 0, 0, 0.045})
				draw_shadow(dl, box, rad, 3.0, 1.0, Color{0, 0, 0, 0.025})
			}
			border := composer_box_border(th, focused, solid_over_blur)
			if field == &g_app.composer_field do border[3] *= 1 - voice_rim_cover(&g_cvoice.rim)
			draw_rect(dl, box, composer_box_fill(th, solid_over_blur), rad, border, 1.0)
		}
		if field == &g_app.composer_field {
			eff_rad := skin_input_radius(th, rad)
			voice_rim_draw(dl, &g_cvoice.rim, box, eff_rad, send_r.x + btn_h * 0.5, use_glass ? {} : composer_box_fill(th, solid_over_blur), th) // composer_voice_rim.odin
			goal_beam_frame(field) // goal_beam.odin: a draft that contains "/goal"
			goal_beam_draw(dl, box, eff_rad, .Md, th)
			// Attachments in the text (inline_images.odin): in step with the list, drawn with this theme.
			composer_inline_sync(&g_app)
			composer_inline_frame(mx, my, blocked)
		}
		old_ictx := inline_ctx_set(inline_ctx_make(th))
		defer inline_ctx_restore(old_ictx)
		// While its height animates, everything inside stays inside.
		box_clip := clip_push(dl, box)

		// Optional Attachment Preview Strip at top of composer (thumbnails for images, crisp pills for files)
		att_offset: f32 = 0.0
		numbered := composer_has_parts(field)
		if numbered {
			g_cq.hit_n = 0
			g_cq.mx, g_cq.my = blocked ? -1e6 : mx, my // for the quotes in the text (composer_quotes.odin)
			att_offset += composer_paste_chips_draw(dl, box, att_offset, th, mx, my, blocked) // Large paste chips
			att_offset += composer_secrets_draw(dl, box, att_offset, th, mx, my, blocked) // Pasted API key / secret chips
		}
		if out_att_hit != nil do out_att_hit^ = {}
		if len(attachments) > 0 {
			strip_x := box.x + 14.0
			strip_y := box.y + COMPOSER_ATT_TOP_PAD + att_offset
			avail_w := max(44.0, box.w - 28.0)
			max_x := strip_x + avail_w
			vis_cnt := min(len(attachments), COMPOSER_MAX_ATTACHMENTS)
			is_comp := field == &g_app.composer_field
			vis_h, content_h := composer_att_strip_metrics(attachments, box.w, numbered)
			vp_h := max(COMPOSER_ATT_ITEM_H, vis_h - COMPOSER_ATT_TOP_PAD)
			max_scroll := max(f32(0.0), content_h - vp_h)
			att_offset += vis_h
			scroll_y: f32 = numbered ? max_scroll : 0.0 // where the live one starts when it gets a draft
			if is_comp {
				scroll_y = max_scroll > 0.5 ? clamp(g_app.composer_att_scroll_y, 0.0, max_scroll) : 0.0
				g_app.composer_att_scroll_y = scroll_y
			}
			strip_r := Rect{box.x + 10.0, strip_y - 3.0, max(20.0, box.w - 20.0), vp_h + 6.0}
			if out_att_hit != nil {
				out_att_hit.strip_r = strip_r
				out_att_hit.max_scroll_y = max_scroll
			}
			in_strip := max_scroll <= 0.5 || rect_contains(strip_r, mx, my)
			// Pre-pass: count the placed tiles and pick up strip hover before drawing so
			// sibling dimming and highlight are in sync on the same frame.
			placed_n := 0
			if is_comp {
				pax := strip_x
				pay := strip_y - scroll_y
				for ai in 0 ..< vis_cnt {
					p := attachments[ai]
					ikey := composer_inline_key_for(p)
					inum := ikey >= 0 ? composer_inline_num(ikey) : 0
					pw := min(composer_att_tile_w(p, inum), avail_w)
					if pax > strip_x && pax + pw > max_x {
						pax = strip_x
						pay += COMPOSER_ATT_ITEM_H + COMPOSER_ATT_GAP
					}
					pr := Rect{pax, pay, pw, COMPOSER_ATT_ITEM_H}
					pax += pw + COMPOSER_ATT_GAP
					if ikey >= 0 {
						placed_n += 1
						if !blocked && in_strip && rect_contains(pr, mx, my) do g_cinline.hover_key = ikey
					}
				}
			}
			any_linked := is_comp && g_cinline.hover_key >= INLINE_TOK_COMPOSER && placed_n + g_cq.n > 1
			prev_att_clip := dl.clip
			if max_scroll > 0.5 do prev_att_clip = clip_push(dl, strip_r)
			ax := strip_x
			ay := strip_y - scroll_y
			for ai in 0 ..< vis_cnt {
				p := attachments[ai]
				is_img := attachment_is_image(p)
				is_vid := !is_img && attachment_is_video(p)
				is_media := is_img || is_vid
				ikey := numbered ? composer_inline_key_for(p) : -1
				inum := ikey >= 0 ? composer_inline_num(ikey) : 0
				pill_w := min(composer_att_tile_w(p, inum), avail_w)
				if ax > strip_x && ax + pill_w > max_x {
					ax = strip_x
					ay += COMPOSER_ATT_ITEM_H + COMPOSER_ATT_GAP
				}
				pr := Rect{ax, ay, pill_w, COMPOSER_ATT_ITEM_H}
				ax += pill_w + COMPOSER_ATT_GAP
				if max_scroll > 0.5 && (pr.y + pr.h < strip_r.y || pr.y > strip_r.y + strip_r.h) do continue
				// One with a place in the text lights up with it: pointer on either one (no vertical shift).
				linked := ikey >= 0 && ikey == g_cinline.hover_key
				vid_hov := is_vid && !blocked && in_strip && rect_contains(pr, mx, my)
				dimmed := any_linked && !linked && ikey >= 0
				bcol := (linked || vid_hov) ? th.border_strong : th.border
				draw_rect(dl, pr, th.surfaces[1], 10.0, bcol, 1.0)
				if linked do draw_rect(dl, rect_inset(pr, -2.0), Color{0, 0, 0, 0}, 12.0, th.focus_ring, 1.5)

				// Remove 'x' badge
				rem_r := is_media ? Rect{pr.x + pr.w - 13.0, pr.y - 3.0, 16.0, 16.0} : Rect{pr.x + pr.w - 20.0, pr.y + 10.0, 16.0, 16.0}
				lifted := false
				img_alpha: f32 = dimmed ? 0.48 : 1.0

				if is_media {
					ir := rect_inset(pr, 1.0)
					iw, ih, u0, v0, u1, v1: f32
					cp := strings.clone_to_cstring(p, context.temp_allocator)
					st := diri_os_image_slot(cp, &iw, &ih, &u0, &v0, &u1, &v1)
					lifted = is_comp && clip_peek_tile(p, ir, st != 0) // clip_peek.odin: its picture is on the way here
					lifted ||= is_comp && zoom_thumb(dl, ir, p, ZOOM_KEY_COMPOSER | u64(ai), true, 9.0, rem_r, is_vid)
					if lifted {
						// attachment_zoom.odin: open full-window; its slot stays empty
					} else if st == 1 {
						cu0, cv0, cu1, cv1 := zoom_cover_uv_for(ir, iw, ih, u0, v0, u1, v1) // fill, not stretch
						draw_image_rect(dl, ir, cu0, cv0, cu1, cv1, 9.0, alpha = img_alpha)
						if is_vid do zoom_draw_play_badge(dl, ir, true, img_alpha)
					} else if is_vid {
						draw_rect(dl, ir, th.surfaces[2], 9.0)
						zoom_draw_play_badge(dl, ir, true, img_alpha)
					} else {
						ic := th.text_muted
						ic[3] *= img_alpha
						draw_ui_icon(dl, .File_06, pr.x + pr.w * 0.5, pr.y + pr.h * 0.5, 13.0, ic)
					}
				} else {
					num_w := att_num_w(inum)
					ic, tc := th.text_muted, linked ? th.text : th.text_secondary
					ic[3] *= img_alpha
					tc[3] *= img_alpha
					icr := Rect{pr.x + 14.0 + num_w - 8, pr.y + 10.0, 16, 16}
					if !is_comp || !audio_tile_draw(dl, pr, icr, p, 10.0, ic, th, rem_r) do draw_ui_icon(dl, att_icon(p), icr.x + 8, icr.y + 8, 12.5, ic) // audio_player.odin
					draw_text_ellipsized(dl, att_base_name(p), pr.x + 24.0 + num_w, pr, max(12.0, pr.w - 44.0 - num_w), 11.5, tc, .Regular)
				}
				// Corner index badge matching the inline numeric anchor in the text.
				if ikey >= 0 && !lifted do inline_draw_thumb_badge(dl, pr, inum, true, dimmed ? 0.65 : 1.0)

				rem_hit := max_scroll > 0.5 ? rect_intersect(rem_r, strip_r) : rem_r
				if !lifted {
					rhov := !blocked && rem_hit.w > 0 && rem_hit.h > 0 && rect_contains(rem_hit, mx, my)
					badge := is_media && skin_draw_remove_badge(dl, rem_r, rhov, th)
					if !badge && (is_media || rhov) {
						rbg := rhov ? th.primary_bg : th.surfaces[3]
						draw_rect(dl, rem_r, rbg, 8.0, th.border, 1.0)
					}
					if !badge do draw_ui_icon(dl, .X_Close, rem_r.x + 8.0, rem_r.y + 8.0, 9.5, rhov ? th.primary_fg : th.text_muted)
				}
				if out_att_hit != nil && rem_hit.w > 0 && rem_hit.h > 0 && out_att_hit.count < len(out_att_hit.remove_rects) {
					out_att_hit.remove_rects[out_att_hit.count] = rem_hit
					out_att_hit.att_indices[out_att_hit.count] = ai
					out_att_hit.count += 1
				}
			}
			if max_scroll > 0.5 {
				dl.clip = prev_att_clip
				frac := clamp(vp_h / content_h, 0.16, 1.0)
				th_h := max(18.0, vp_h * frac)
				ty := strip_y + (scroll_y / max_scroll) * (vp_h - th_h)
				sb_col := th.dark ? Color{1, 1, 1, 0.22} : Color{0, 0, 0, 0.18}
				draw_rect(dl, Rect{box.x + box.w - 7.0, ty, 3.0, th_h}, sb_col, 1.5)
			}
		}

		// Single right-hand button inside the box: Send (idle), Stop (running + empty), or
		// Steer/Queue (running + draft). Keeping one slot means drafts never rewrap when a turn starts or ends.
		has_text := field.len > 0 || field.marked_len > 0 || len(attachments) > 0 || (numbered && (g_paste_chips.n > 0 || g_secret_chips.n > 0))
		left_edge_x := send_r.x
		text_x := box.x + composer_text_inset_l(btn_h)

		// The draft: its first line centred on the buttons when it is one line, growing upwards from there.
		// Laid out at the height the box is heading for, so a growing box slides the lines up rather than
		// scrolling them (composer_split.odin).
		text_y := box.y + att_offset + COMPOSER_PAD + (btn_h - COMPOSER_LINE_H) * 0.5
		text_h := (box.y + box.h - COMPOSER_PAD - (btn_h - COMPOSER_LINE_H) * 0.5) - text_y
		vis_h := text_h
		if field == &g_app.composer_field && g_composer_h.live && abs(r.h - g_composer_h.sp.value) < 0.5 {
			text_h = max(text_h, text_h + g_composer_h.target_h - r.h)
		}
		input_r = Rect{text_x, text_y, max(40, left_edge_x - COMPOSER_TEXT_GAP - text_x), max(COMPOSER_LINE_H, text_h)}
		if field == &g_app.composer_field do g_composer_footer.text_r = input_r
		if text_h > vis_h + 0.5 {
			// Growing: the line on its way in rises out of a soft edge rather than from under the border.
			vis := composer_text_clip(field, Rect{input_r.x, text_y, input_r.w, box.y + box.h - 4.0 - text_y})
			grow_clip := clip_push(dl, vis)
			grow_fade := dl.fade
			dl.fade = Scroll_Fade{vis.y, vis.y + vis.h, min(18.0, vis.h * 0.5), 255}
			draw_ff_multiline_input(dl, input_r, field, placeholder, focused, th, out_ime_rect)
			dl.fade = grow_fade
			dl.clip = grow_clip
		} else {
			draw_ff_multiline_input(dl, input_r, field, placeholder, focused, th, out_ime_rect)
		}

		// Single right-hand button: Stop while running with an empty draft (in ink so it stays calm
		// across the turn; Esc stops even with a draft), else Send.
		s_hov := !blocked && rect_contains(send_r, mx, my)
		sr := rect_scale_center(send_r, send_scale > 0.05 ? send_scale : 1.0)
		if field == &g_app.composer_field && sling_button_away() { // slingshot.odin
			draw_rect(dl, send_r, th.hover_fill, send_r.h * 0.5)
		} else if is_running && !has_text {
			if skin_draw_go(dl, sr, .Stop, s_hov, th) {
			} else if skin_draw_button(dl, sr, sr.h * 0.5, th, .Secondary, s_hov, false, -1.0) {
				sq: f32 = 9.0
				draw_rect(dl, Rect{send_r.x + (btn_h - sq) * 0.5, send_r.y + (btn_h - sq) * 0.5, sq, sq}, rgba_hex(0x222222), 1.5)
			} else {
				s_bg := s_hov ? mix_rgb(th.text, surface_color(th, level), 0.12, 1.0) : th.text
				draw_rect(dl, sr, s_bg, sr.h * 0.5)
				sq: f32 = 9.0
				draw_rect(dl, Rect{send_r.x + (btn_h - sq) * 0.5, send_r.y + (btn_h - sq) * 0.5, sq, sq}, surface_color(th, level), 2.0)
			}
		} else if has_text && field == &g_app.composer_field && sched_composer_is_armed(&g_app) {
			if skin_draw_go(dl, sr, .None, s_hov, th) {
				draw_ui_icon(dl, .Clock, send_r.x + btn_h * 0.5, send_r.y + btn_h * 0.5, 15.0, Color{1, 1, 1, 1})
			} else if skin_draw_button(dl, sr, sr.h * 0.5, th, .Primary, s_hov, false, 1.0) {
				draw_ui_icon(dl, .Clock, send_r.x + btn_h * 0.5, send_r.y + btn_h * 0.5, 15.0, skin_primary_btn_fg(th))
			} else {
				draw_rect(dl, sr, th.primary_bg, sr.h * 0.5)
				draw_ui_icon(dl, .Clock, send_r.x + btn_h * 0.5, send_r.y + btn_h * 0.5, 15.0, th.primary_fg)
			}
		} else {
			if skin_draw_go(dl, sr, .Up, s_hov, th) {
			} else if skin_draw_button(dl, sr, sr.h * 0.5, th, .Primary, s_hov, false, has_text ? 1.0 : 0.65) {
				cx, cy := send_r.x + btn_h * 0.5, send_r.y + btn_h * 0.5
				if theme_skin(th).button_style == .Classic_3D_Bevel {
					draw_arrow_up_icon(dl, cx, cy, has_text ? th.text : th.text_muted)
				} else {
					etch := skin_primary_btn_etch(th)
					if etch[3] > 0.01 do draw_arrow_up_icon(dl, cx, cy + 0.9, etch)
					draw_arrow_up_icon(dl, cx, cy, skin_primary_btn_fg(th))
				}
			} else {
				s_bg := has_text ? th.primary_bg : (s_hov ? th.active_fill : th.hover_fill)
				s_fg := has_text ? th.primary_fg : th.text_muted
				draw_rect(dl, sr, s_bg, sr.h * 0.5)
				draw_arrow_up_icon(dl, send_r.x + btn_h * 0.5, send_r.y + btn_h * 0.5, s_fg)
			}
		}
		dl.clip = box_clip
		if use_glass do glass_surface_end(dl, glass_tok)
	}
	if part == .Box do return
	row_th := skin_footer_theme(th, g.model) // skin_blades.odin
	th := &row_th

	// Settings row under the box: model chip on the left, "+" and mic/dictation on the right;
	// composer_footer_draw fills the span between them (permissions, schedule, context meter).
	mode_r = g.model
	m_hov := !blocked && rect_contains(mode_r, mx, my)
	mcy := mode_r.y + mode_r.h * 0.5
	label_x := mode_r.x + COMPOSER_CHIP_LABEL_X
	if len(chip.spec.label) > 0 {
		draw_model_chip(dl, mode_r, chip, m_hov || mode_open, th) // model_line.odin
	} else {
		draw_agent_logo(dl, model_logo_id, mode_r.x + COMPOSER_CHIP_LOGO_X, mcy, 12.5, agent_logo_tint(model_logo_id, th))
		draw_text_ellipsized(dl, mode_label, label_x, mode_r, max(0, mode_r.x + mode_r.w - COMPOSER_CHIP_CHEV_W - label_x), 12.5, (m_hov || mode_open) ? th.text : th.text_secondary, .Regular)
	}

	mb := COMPOSER_META_H
	mic_slot := Rect{send_r.x + btn_h * 0.5 - mb * 0.5, g.meta.y, mb, mb}
	has_voice_slot := HAS_VOICE && voice != nil && out_voice_hit != nil
	voice_left := mic_slot.x + mic_slot.w
	if out_voice_hit != nil do out_voice_hit^ = {}
	if voice != nil && out_voice_hit != nil {
		// Mic, or [✕] + level track + [✓] while dictating (composer_voice.odin)
		voice_left = draw_composer_voice(dl, out_voice_hit, mic_slot, mode_r.x + mode_r.w + FOOTER_GAP, th, mx, my, blocked, g_app.elapsed_sec)
	}
	attach_r = has_voice_slot ? Rect{mic_slot.x - COMPOSER_META_BTN_GAP - mb, g.meta.y, mb, mb} : mic_slot
	if voice_a := has_voice_slot ? cvoice_plus_alpha() : 1; voice_a > 0.001 {
		a_hov := !blocked && voice_a > 0.999 && rect_contains(attach_r, mx, my)
		if !skin_draw_button(dl, rect_inset(attach_r, 1.0), (mb - 2.0) * 0.5, th, .Secondary, a_hov, false, -1.0) {
			if a_hov do draw_rect(dl, attach_r, th.hover_fill, mb * 0.5)
		}
		a_col := (a_hov || theme_skin(th).button_style != .Flat) ? th.text : th.text_secondary
		draw_ui_icon(dl, .Plus, attach_r.x + mb * 0.5, attach_r.y + mb * 0.5, 13.5 * (0.85 + 0.15 * voice_a), Color{a_col[0], a_col[1], a_col[2], a_col[3] * voice_a})
	}
	if field == &g_app.composer_field {
		g_composer_footer.attach_r = attach_r
		g_composer_footer.meta_right_x = min(voice_left, attach_r.x) - FOOTER_GAP
	}
	return input_r, attach_r, mode_r, send_r
}

// Fluid Functionalism Full-Pill Select Trigger (exact Settings dropdown trigger from screenshot!)
draw_ff_select_trigger :: proc(
	dl: ^Draw_List,
	r: Rect,
	value_label: string,
	open, hovered, focused: bool,
	th: ^Theme,
) {
	if skin_draw_button(dl, r, min(r.h * 0.5, 5.5), th, .Select_Cap, hovered, open, -1.0) {
		draw_text_ellipsized(dl, value_label, r.x + 11, r, max(0, r.w - 34), 13.0, th.text, .Regular)
		if !skin_draw_select_arrow(dl, r, th) do draw_chevron_down(dl, r.x + r.w - 11, r.y + r.h * 0.5, rgba_hex(0x0B1F3A), open)
		return
	}
	rad := r.h * 0.5
	fill := open ? th.hover_fill : (hovered ? th.hover_fill : Color{0, 0, 0, 0})
	border := (open || hovered || focused) ? th.border_strong : th.border
	draw_rect(dl, r, fill, rad, border, 1.0)
	draw_text_ellipsized(dl, value_label, r.x + 14, r, max(0, r.w - 36), 13.0, th.text, .Regular)
	draw_chevron_down(dl, r.x + r.w - 15, r.y + r.h * 0.5, th.text_muted, open)
}

@(test)
test_composer_multiline_wrap_urls_and_newlines :: proc(t: ^testing.T) {
	// 1. Long unbreakable Slack URL must wrap cleanly into multiple lines without dropping a byte!
	url := "https://anaralabsteam.slack.com/archives/C0CG7L2MYPL/p1796232681237159"
	lines := make([dynamic]Composer_Wrapped_Line, 0, 8, context.temp_allocator)
	composer_wrap_lines(url, 220.0, COMPOSER_FONT_PT, &lines)
	testing.expect(t, len(lines) >= 2, "unbreakable URL must wrap across multiple lines")
	rejoined: strings.Builder
	strings.builder_init(&rejoined, context.temp_allocator)
	for ln in lines {
		testing.expect(t, ln.end > ln.start, "each wrapped URL chunk must be non-empty")
		strings.write_string(&rejoined, url[ln.start:ln.end])
	}
	testing.expect_value(t, strings.to_string(rejoined), url)

	// 2. Explicit newlines (Shift+Enter) and trailing newline create separate visual lines
	multi := "line 1\nline 2\n"
	composer_wrap_lines(multi, 500.0, COMPOSER_FONT_PT, &lines)
	testing.expect_value(t, len(lines), 3)
	testing.expect_value(t, multi[lines[0].start:lines[0].end], "line 1")
	testing.expect_value(t, multi[lines[1].start:lines[1].end], "line 2")
	testing.expect_value(t, multi[lines[2].start:lines[2].end], "")

	// 3. Desired composer height grows with lines and clamps cleanly at 8 lines max!
	f: Text_Field
	h0 := composer_desired_height(&f, 520.0, true)
	testing.expect_value(t, h0, composer_box_h(COMPOSER_LINE_H, composer_btn_h(g_app.size_tier)) + COMPOSER_META_TOTAL) // home: one line
	_ = field_append_text(&f, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk", true)
	h_max := composer_desired_height(&f, 520.0, true)
	testing.expect_value(t, h_max, composer_box_h(COMPOSER_MAX_TEXT_H, composer_btn_h(g_app.size_tier)) + COMPOSER_META_TOTAL)
}

@(test)
test_composer_attachment_strip_wraps_and_caps_height :: proc(t: ^testing.T) {
	// Single row stays identical to COMPOSER_ATT_STRIP_H (46pt)
	one := [1]string{"/tmp/a.png"}
	vh1, ch1 := composer_att_strip_metrics(one[:], 520.0)
	testing.expect_value(t, vh1, COMPOSER_ATT_STRIP_H)
	testing.expect_value(t, ch1, COMPOSER_ATT_ITEM_H)

	// Wrapping past 1 row grows visible height; wrapping past 3 rows caps at COMPOSER_ATT_MAX_H
	many: [30]string
	for i in 0 ..< len(many) do many[i] = "/tmp/long-attachment-filename.txt"
	vh_many, ch_many := composer_att_strip_metrics(many[:], 420.0)
	testing.expect_value(t, vh_many, COMPOSER_ATT_MAX_H)
	testing.expect(t, ch_many > COMPOSER_ATT_MAX_H, "content height must exceed capped visible height so strip scrolls")
}
