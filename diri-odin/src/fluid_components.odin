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

// Fluid Functionalism Banner: clean dismissible top strip with optional pill action button
draw_ff_banner :: proc(
	dl: ^Draw_List,
	r: Rect,
	message: string,
	action_label: string,
	th: ^Theme,
	tier: Size_Tier,
	mx, my: f32,
	blocked: bool,
) -> (action_r: Rect, dismiss_r: Rect) {
	sm := size_metrics(tier)
	draw_rect(dl, r, th.banner_bg, 12.0, th.banner_border, 1.0)

	dismiss_r = Rect{r.x + r.w - 30, r.y + (r.h - 24) * 0.5, 24, 24}
	d_hov := !blocked && rect_contains(dismiss_r, mx, my)
	if d_hov do draw_rect(dl, dismiss_r, th.hover_fill, 12.0)
	draw_close_icon(dl, dismiss_r.x + 12, dismiss_r.y + 12, d_hov ? th.text : th.text_muted)

	right_edge := dismiss_r.x - 6
	if len(action_label) > 0 {
		aw := max(64.0, measure_text(action_label, sm.cap_pt, .Regular) + 22.0)
		action_r = Rect{right_edge - aw, r.y + (r.h - 26) * 0.5, aw, 26}
		draw_ff_button(dl, action_r, action_label, .Outline, th, .Compact, !blocked && rect_contains(action_r, mx, my), false, false)
		right_edge = action_r.x - 10
	}

	draw_status_circle(dl, r.x + 16, r.y + r.h * 0.5, true, th.status_active)
	msg_x := r.x + 28
	draw_text_ellipsized(dl, message, msg_x, r, max(0, right_edge - msg_x), sm.cap_pt + 0.5, th.text_secondary, .Regular)
	return action_r, dismiss_r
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

// Fluid Functionalism Tooltip: elevated dark/high-contrast capsule with fast spring entrance
Tooltip_State :: struct {
	text:      string,
	anchor:    Rect,
	active:    bool,
	vis:       Spring,
}

draw_ff_tooltip :: proc(dl: ^Draw_List, tt: ^Tooltip_State, vp_w, vp_h: f32, th: ^Theme) {
	if tt.vis.value <= 0.02 || len(tt.text) == 0 do return
	tw := measure_text(tt.text, 11.5, .Regular) + 18.0
	th_h: f32 = 26.0
	x := clamp(tt.anchor.x + (tt.anchor.w - tw) * 0.5, 8.0, max(8.0, vp_w - tw - 8.0))
	y := tt.anchor.y + tt.anchor.h + 6.0
	if y + th_h > vp_h - 8.0 {
		y = max(8.0, tt.anchor.y - th_h - 6.0)
	}
	sc := 0.94 + 0.06 * tt.vis.value
	r := rect_scale_center(Rect{x, y, tw, th_h}, sc)
	bg := Color{th.tooltip_bg[0], th.tooltip_bg[1], th.tooltip_bg[2], th.tooltip_bg[3] * tt.vis.value}
	fg := Color{th.tooltip_fg[0], th.tooltip_fg[1], th.tooltip_fg[2], th.tooltip_fg[3] * tt.vis.value}
	draw_shadow(dl, r, 8.0, 12.0, 4.0, Color{0, 0, 0, (th.dark ? 0.35 : 0.14) * tt.vis.value})
	draw_rect(dl, r, bg, 8.0, th.border, 0.5)
	draw_text_center(dl, tt.text, r, 11.5, fg, .Regular)
}

// Fluid Functionalism CodeBlock: elevated surface + header + interactive Copy pill + monospace body
measure_ff_code_block :: proc(lines: []string) -> f32 {
	return 36.0 + f32(len(lines)) * 19.0 + 20.0
}

draw_ff_code_block :: proc(
	dl: ^Draw_List,
	r: Rect,
	lang: string,
	lines: []string,
	copied: bool,
	copy_lbl, copied_lbl: string,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
) -> (copy_r: Rect) {
	draw_surface(dl, r, 2, 12.0, th, 0)
	old := clip_push(dl, r)
	defer dl.clip = old

	// Header strip
	hdr_h: f32 = 34.0
	draw_rect(dl, Rect{r.x, r.y + hdr_h, r.w, 1}, th.border)
	draw_text_centered_y(dl, lang, r.x + 14, Rect{r.x, r.y, r.w * 0.5, hdr_h}, 11.5, th.text_muted, .Mono)

	lbl := copied ? copied_lbl : copy_lbl
	bw := max(58.0, measure_text(lbl, 11.5, .Regular) + 28.0)
	copy_r = Rect{r.x + r.w - bw - 8, r.y + 5, bw, 24}
	c_hov := !blocked && rect_contains(copy_r, mx, my)
	if c_hov || copied {
		draw_rect(dl, copy_r, th.hover_fill, 12.0)
	}
	draw_copy_icon(dl, copy_r.x + 13, copy_r.y + 12, copied ? th.text : th.text_muted)
	draw_text_centered_y(dl, lbl, copy_r.x + 23, copy_r, 11.5, copied ? th.text : th.text_secondary, .Regular)

	// Monospace code body
	cy := r.y + hdr_h + 10.0
	for ln in lines {
		draw_text_ellipsized(dl, ln, r.x + 14, Rect{r.x + 14, cy, max(0, r.w - 28), 19.0}, max(0, r.w - 28), 12.0, th.text, .Mono)
		cy += 19.0
	}
	return copy_r
}

// Fluid Functionalism ThinkingIndicator: animated matrix dots + the agent's real activity label
// (see agent_activity.odin) and an optional quieter trailing `meta` (elapsed time).
draw_ff_thinking_indicator :: proc(
	dl: ^Draw_List,
	x, y, max_w: f32,
	phase_sec: f32,
	label: string,
	meta: string,
	th: ^Theme,
	tier: Size_Tier,
) -> f32 {
	sm := size_metrics(tier)
	h: f32 = 24.0
	pt := sm.cap_pt + 0.5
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

// Fluid Functionalism ThinkingSteps: collapsible chain-of-thought step disclosure
Thinking_Step :: struct {
	label: Str_Id,
	done:  bool,
}

measure_ff_thinking_steps :: proc(expanded: bool, step_count: int) -> f32 {
	if !expanded do return 34.0
	return 34.0 + f32(step_count) * 24.0 + 10.0
}

draw_ff_thinking_steps :: proc(
	dl: ^Draw_List,
	r: Rect,
	header_lbl: string,
	steps: []Thinking_Step,
	expanded: bool,
	loc: Locale,
	th: ^Theme,
	tier: Size_Tier,
	mx, my: f32,
	blocked: bool,
) -> (toggle_r: Rect) {
	sm := size_metrics(tier)
	draw_surface(dl, r, 2, 12.0, th, 0)
	old := clip_push(dl, r)
	defer dl.clip = old

	toggle_r = Rect{r.x, r.y, r.w, 34.0}
	hov := !blocked && rect_contains(toggle_r, mx, my)
	if hov {
		draw_rect(dl, rect_inset(toggle_r, 3), th.hover_fill, 9.0)
	}
	draw_status_circle(dl, r.x + 16, r.y + 17, true, th.status_active)
	draw_text_ellipsized(dl, header_lbl, r.x + 28, toggle_r, max(0, r.w - 56), sm.cap_pt + 0.5, hov ? th.text : th.text_secondary, .Regular)
	draw_chevron_down(dl, r.x + r.w - 16, r.y + 17, th.text_muted, expanded)

	if expanded {
		draw_rect(dl, Rect{r.x + 12, r.y + 34, max(0, r.w - 24), 1}, th.border)
		sy := r.y + 40.0
		for st, i in steps {
			sr := Rect{r.x + 14, sy, max(0, r.w - 28), 24.0}
			// Vertical connector line between steps
			if i < len(steps) - 1 {
				draw_rect(dl, Rect{r.x + 15.5, sy + 16, 1.0, 12.0}, th.border_strong)
			}
			draw_status_circle(dl, r.x + 16, sy + 12, st.done, st.done ? th.text_secondary : th.text_muted)
			draw_text_ellipsized(dl, tr(loc, st.label), r.x + 28, sr, max(0, r.w - 42), sm.cap_pt, st.done ? th.text_secondary : th.text_muted, .Regular)
			sy += 24.0
		}
	}
	return toggle_r
}

// Brand-accurate tint for each official SVG agent & captured-link brand logo
// 0=Claude, 1=Codex, 2=Pi, 3=Gemini, 4=OpenCode, 5=Aider, 6=Amp
// 7=GitHub, 8=Slack, 9=Linear, 10=Notion, 11=Figma, 12=Vercel
agent_logo_tint :: proc(logo_id: i32, th: ^Theme) -> Color {
	switch logo_id {
	case 0:  return Color{0.85, 0.47, 0.34, 1.0} // Claude coral (#D97757)
	case 3:  return Color{0.31, 0.56, 0.98, 1.0} // Google Gemini blue
	case 7:  return th.text                       // GitHub monochrome
	case 8:  return Color{0.88, 0.24, 0.44, 1.0} // Slack magenta-rose
	case 9:  return Color{0.44, 0.50, 0.94, 1.0} // Linear indigo (#5E6AD2)
	case 10: return th.text                       // Notion monochrome
	case 11: return Color{0.64, 0.35, 1.00, 1.0} // Figma violet (#A259FF)
	case 12: return th.text                       // Vercel monochrome
	case 13: return th.dark ? Color{0.66, 0.58, 0.90, 1.0} : Color{0.21, 0.18, 0.35, 1.0} // Sentry (#362D59, lifted on dark)
	case 14: return Color{0.94, 0.31, 0.20, 1.0} // Git orange (#F05032)
	}
	return th.text
}

// Formats T3 Code worked duration ("Worked for 10m 10s", "Worked for 42s")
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

THINKING_STEPS_MAX_LIST_H :: f32(312.0)
THINKING_STEPS_ROW_H      :: f32(23.0)

measure_ff_thinking_steps_live :: proc(expanded: bool, step_count: int) -> (total_h: f32, content_h: f32) {
	if !expanded || step_count <= 0 do return 26.0, 0
	content_h = f32(step_count) * THINKING_STEPS_ROW_H + 8.0
	vis_h := min(content_h, THINKING_STEPS_MAX_LIST_H)
	return 26.0 + 4.0 + vis_h, content_h
}

// Fluid Functionalism ThinkingSteps + T3 Code "Worked for Xm Ys >" disclosure:
// Borderless inline w-fit trigger, vertical 1px timeline rail, @untitledui/icons@0.0.23
// step icons, and bounded 312px scroll viewport for long multi-step agent runs.
draw_ff_thinking_steps_live :: proc(
	dl: ^Draw_List,
	r: Rect,
	worked_secs: int,
	steps: []string,
	running: bool,
	expanded: bool,
	scroll_y: f32,
	phase_sec: f32,
	th: ^Theme,
	tier: Size_Tier,
	mx, my: f32,
	blocked: bool,
	live_label: string = "", // current activity while running (agent_activity.odin)
	live_meta: string = "",  // elapsed run time while running
	show_loader := true,     // false when the reply logo already sits beside it (msg_header.odin)
	sa: ^Scroll_Area = nil,  // list scroll state for the shared overlay scrollbar (subagents.odin steps_list_follow)
) -> (toggle_r: Rect, list_r: Rect, max_scroll_y: f32) {
	sm := size_metrics(tier)
	pt := sm.cap_pt + 0.5

	// Inline w-fit trigger label (live activity while streaming, "Worked for 10m 10s" when done)
	lbuf: [48]u8
	mbuf: [48]u8
	label := running ? (len(live_label) > 0 ? live_label : "Working") : format_worked_duration(worked_secs, lbuf[:])
	meta := ""
	if running && len(live_meta) > 0 {
		meta = fmt.bprintf(mbuf[:], "· %s", live_meta)
	} else if len(steps) == 1 {
		meta = "· 1 step"
	} else if len(steps) > 1 {
		meta = fmt.bprintf(mbuf[:], "· %d steps", len(steps))
	}

	mw := len(meta) > 0 ? (measure_text(meta, pt - 0.5, .Regular) + 6.0) : 0.0
	lead_w: f32 = running && show_loader ? 18.0 : 0.0
	lw := min(measure_text(label, pt, .Regular), max(0, r.w - lead_w - mw - 22.0))
	trig_w := min(r.w, lead_w + lw + mw + 22.0)
	toggle_r = Rect{r.x, r.y, max(44.0, trig_w), 26.0}
	hov := !blocked && rect_contains(toggle_r, mx, my)

	// Subtle hover text brighten only (ZERO heavy box border, exact Fluid Functionalism restraint!)
	tx := r.x
	if running && show_loader {
		draw_working_mark(dl, tx + 6.0, toggle_r.y + toggle_r.h * 0.5, phase_sec, th.text_secondary)
		tx += 18.0
	}

	// Steady while running: the loader beside it is the motion. A pulsing label kept the whole
	// window drawing at 20 Hz for as long as an agent worked (idle_ticks.odin).
	lbl_col := hov ? th.text : th.text_secondary
	draw_text_ellipsized(dl, label, tx, toggle_r, lw + 1.0, pt, lbl_col, .Regular)
	cx := tx + lw + 6.0
	if len(meta) > 0 {
		mcol := th.text_muted
		if !hov do mcol[3] *= 0.85
		draw_text_centered_y(dl, meta, cx, toggle_r, pt - 0.5, mcol, .Regular)
		cx += mw
	}
	// Right chevron when collapsed, down chevron when expanded
	chev_icon: UI_Icon = expanded ? .Chevron_Down : .Chevron_Right
	draw_ui_icon(dl, chev_icon, cx + 6.0, toggle_r.y + toggle_r.h * 0.5, 11.5, hov ? th.text : th.text_muted)

	if expanded && len(steps) > 0 {
		content_h := f32(len(steps)) * THINKING_STEPS_ROW_H + 8.0
		vis_h := min(content_h, THINKING_STEPS_MAX_LIST_H)
		max_scroll_y = max(0.0, content_h - vis_h)
		clamped_sy := clamp(scroll_y, 0.0, max_scroll_y)

		list_r = Rect{r.x, r.y + 30.0, r.w, vis_h}
		old := clip_push(dl, list_r)
		defer dl.clip = old
		// Edges fade only where more rows sit beyond them (scroll_fade.odin), never a hard cut.
		old_fade := scroll_fade_push(dl, list_r, clamped_sy, content_h)
		defer dl.fade = old_fade

		// Continuous 1px vertical timeline rail along the left icon column
		rail_x := r.x + 7.0
		rail_col := th.border_strong
		rail_col[3] *= 0.72
		rail_top := list_r.y + 8.0 - clamped_sy
		rail_bot := list_r.y + content_h - 14.0 - clamped_sy
		if rail_bot > rail_top {
			draw_rect(dl, Rect{rail_x, rail_top, 1.0, rail_bot - rail_top}, rail_col)
		}

		for st, i in steps {
			sy := list_r.y + 4.0 + f32(i) * THINKING_STEPS_ROW_H - clamped_sy
			if sy + THINKING_STEPS_ROW_H < list_r.y - 4.0 || sy > list_r.y + list_r.h + 4.0 {
				continue
			}
			sr := Rect{r.x, sy, max(0, r.w - 8.0), THINKING_STEPS_ROW_H}
			is_last_live := running && (i == len(steps) - 1)
			icon, is_narr := classify_step_icon(st)
			ic_y := sy + THINKING_STEPS_ROW_H * 0.5

			if is_narr {
				// Clean muted timeline dot for pre-tool agent narrations
				dcol := is_last_live ? th.status_active : th.text_muted
				draw_rect(dl, Rect{rail_x - 2.0, ic_y - 2.5, 5.0, 5.0}, dcol, 2.5)
			} else {
				// Official @untitledui/icons@0.0.23 step icon cleanly sitting on the rail
				bg_mask := th.surfaces[1]
				draw_rect(dl, Rect{rail_x - 6.5, ic_y - 6.5, 14.0, 14.0}, bg_mask, 7.0)
				icol := is_last_live ? th.text : th.text_muted
				if icon == .Alert_Circle do icol = rgba_hex(0xEF4444)
				draw_ui_icon(dl, icon, rail_x + 0.5, ic_y, 11.5, icol)
			}

			tcol := is_last_live ? th.text : (is_narr ? th.text_muted : th.text_secondary)
			draw_text_ellipsized(dl, st, r.x + 22.0, sr, max(0, sr.w - 26.0), sm.cap_pt, tcol, .Regular)
		}

		if sa != nil {
			dl.fade = old_fade // the scrollbar stays crisp
			sa.offset = clamped_sy
			sa.content_h = content_h
			if draw_overlay_scrollbar(dl, list_r, sa, mx, my, th, g_subagents.dt) do diri_os_request_render_after(16)
		} else if max_scroll_y > 1.0 && content_h > 1.0 {
			// Subtle scrollbar thumb when steps exceed 312px viewport
			frac := clamp(list_r.h / content_h, 0.12, 1.0)
			th_h := max(20.0, list_r.h * frac)
			ty := list_r.y + (clamped_sy / max_scroll_y) * (list_r.h - th_h)
			sb_col := th.dark ? Color{1, 1, 1, 0.18} : Color{0, 0, 0, 0.16}
			draw_rect(dl, Rect{list_r.x + list_r.w - 3.0, ty, 3.0, th_h}, sb_col, 1.5)
		}
	}
	return toggle_r, list_r, max_scroll_y
}

// Fluid Functionalism AskUserQuestions (qa9aa stepped flow — sample/demo chat)
Ask_Questions_State :: struct {
	step:        int, // 0 or 1
	selected:    [2]int, // -1 unselected, 0..2 option, 3 other
	submitted:   bool,
	other_field: Text_Field,
	hover:       Fluid_Hover,
}

Ask_Questions_Hit :: struct {
	option_rects: [3]Rect,
	other_rect:   Rect,
	skip_rect:    Rect,
	back_rect:    Rect,
	next_rect:    Rect,
}

measure_ff_ask_questions :: proc(st: ^Ask_Questions_State) -> f32 {
	if st.submitted do return 46.0
	return 236.0
}

draw_ff_ask_questions :: proc(
	dl: ^Draw_List,
	r: Rect,
	st: ^Ask_Questions_State,
	step_badge: string,
	question: string,
	options: [3]string,
	other_placeholder: string,
	skip_lbl, back_lbl, next_lbl, submit_lbl, done_lbl: string,
	other_focused: bool,
	th: ^Theme,
	tier: Size_Tier,
	mx, my: f32,
	blocked: bool,
	out_ime_rect: ^[4]f32,
) -> Ask_Questions_Hit {
	hit: Ask_Questions_Hit
	sm := size_metrics(tier)
	ff_ask_draw_surface(dl, r, th)
	old := clip_push(dl, r)
	defer dl.clip = old

	if st.submitted {
		draw_status_circle(dl, r.x + 20, r.y + r.h * 0.5, true, th.status_active)
		draw_text_ellipsized(dl, done_lbl, r.x + 34, r, max(0, r.w - 50), sm.body_pt - 0.5, th.text_secondary, .Regular)
		return hit
	}

	pad: f32 = 20.0
	rin: f32 = 8.0
	// Quiet step caption ("Question 1 of 2")
	draw_text_ellipsized(dl, step_badge, r.x + pad, Rect{r.x + pad, r.y + 14, r.w - pad * 2, 18}, r.w - pad * 2, 12.0, th.text_muted, .Regular)

	// Question title
	draw_text_ellipsized(dl, question, r.x + pad, Rect{r.x + pad, r.y + 36, r.w - pad * 2, 22}, r.w - pad * 2, 15.5, th.text, .Medium)

	// Option rows + Fluid Hover + right-side numbered chip / circular submit arrow
	draw_fluid_hover(dl, &st.hover, th.hover_fill, 18.0)
	oy := r.y + 66.0
	sel := st.selected[st.step]
	for i in 0 ..< 3 {
		orr := Rect{r.x + rin, oy + f32(i) * 38.0, r.w - rin * 2, 36.0}
		hit.option_rects[i] = orr
		is_sel := (sel == i)
		hov := !blocked && rect_contains(orr, mx, my)
		if is_sel {
			draw_rect(dl, orr, th.active_fill, 18.0)
		}
		chip_r := Rect{orr.x + orr.w - 6.0 - 26.0, orr.y + 5.0, 26.0, 26.0}
		draw_text_ellipsized(dl, options[i], r.x + pad, orr, max(0, chip_r.x - 10.0 - (r.x + pad)), 13.5, (is_sel || hov) ? th.text : th.text_secondary, .Regular)
		if hov {
			draw_rect(dl, chip_r, th.primary_bg, 13.0)
			draw_ui_icon(dl, .Arrow_Right, chip_r.x + 13.0, chip_r.y + 13.0, 12.0, th.primary_fg)
		} else {
			draw_text_center(dl, fmt.tprintf("%d", i + 1), chip_r, 11.5, is_sel ? th.text : th.text_muted, .Regular)
		}
	}

	// Footer actions: Skip / Other / Back / Next or Submit (all full-pill Fluid Functionalism buttons!)
	fy := r.y + r.h - 42.0
	skip_w: f32 = 58.0
	hit.skip_rect = Rect{r.x + rin, fy, skip_w, 30}
	draw_ff_button(dl, hit.skip_rect, skip_lbl, .Ghost, th, .Compact, !blocked && rect_contains(hit.skip_rect, mx, my), false, false)

	primary_lbl := (st.step == 0) ? next_lbl : submit_lbl
	next_w := max(72.0, measure_text(primary_lbl, 12.5, .Regular) + 28.0)
	hit.next_rect = Rect{r.x + r.w - rin - next_w, fy, next_w, 30}
	draw_ff_button(dl, hit.next_rect, primary_lbl, .Primary, th, .Compact, !blocked && rect_contains(hit.next_rect, mx, my), false, false)

	if st.step > 0 {
		back_w: f32 = 64.0
		hit.back_rect = Rect{hit.next_rect.x - back_w - 6, fy, back_w, 30}
		draw_ff_button(dl, hit.back_rect, back_lbl, .Ghost, th, .Compact, !blocked && rect_contains(hit.back_rect, mx, my), false, false)
	}

	hit.other_rect = Rect{r.x + rin + skip_w + 8, fy, max(40, (st.step > 0 ? hit.back_rect.x : hit.next_rect.x) - (r.x + rin + skip_w + 16)), 30}
	if hit.other_rect.w >= 96 {
		draw_ff_text_input(dl, hit.other_rect, &st.other_field, other_placeholder, other_focused, th, out_ime_rect, 15.0)
	}
	return hit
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
) {
	if !frameless {
		bg := th.dark ? th.surfaces[1] : th.surfaces[2]
		border := focused ? th.border_strong : th.border
		draw_rect(dl, r, bg, radius, border, 1.0)
	}

	txt := field_str(field)
	marked := field_marked(field)
	tx := r.x + (frameless ? 0.0 : 12.0)
	caret_col := Color{th.text[0], th.text[1], th.text[2], 0.80}
	inner := Rect{r.x + (frameless ? 0.0 : 6.0), r.y, max(0, r.w - (frameless ? 0.0 : 12.0)), max(0, r.h)}
	old := clip_push(dl, inner)
	defer dl.clip = old

	pt: f32 = frameless ? 14.5 : 13.0
	line_h: f32 = min(r.h, frameless ? 24.0 : 22.0)
	line_y := top_aligned ? r.y : (r.y + (r.h - line_h) * 0.5)
	line_box := Rect{r.x, line_y, r.w, line_h}
	caret_h: f32 = frameless ? 18.0 : min(16.0, line_h - 4.0)
	caret_y := line_box.y + (line_box.h - caret_h) * 0.5

	if len(txt) == 0 && len(marked) == 0 {
		if focused {
			if caret_visible(tx, caret_y, 1.5, caret_h) do draw_rect(dl, Rect{tx, caret_y, 1.5, caret_h}, caret_col, 0.75)
			out_ime_rect^ = {tx, caret_y, 2, caret_h}
			draw_text_centered_y(dl, placeholder, tx + 5.0, line_box, pt, th.text_muted, .Regular)
		} else {
			draw_text_centered_y(dl, placeholder, tx, line_box, pt, th.text_muted, .Regular)
		}
	} else {
		w := measure_text(txt, pt, .Regular)
		avail := max(30.0, inner.w - 14.0)
		scroll_x := w > avail ? (w - avail) : 0.0
		dx := tx - scroll_x
		if field.select_all && focused {
			// Hugs exact line height cleanly (never a giant tall box!)
			draw_rect(dl, Rect{dx - 2, line_box.y + 1, w + 4, line_box.h - 2}, th.active_fill, 5.0)
		}
		if len(txt) > 0 {
			draw_text_centered_y(dl, txt, dx, line_box, pt, th.text, .Regular)
		}
		mw: f32 = 0
		if len(marked) > 0 {
			mw = draw_text_centered_y(dl, marked, dx + w, line_box, pt, th.text, .Regular)
			draw_rect(dl, Rect{dx + w, line_box.y + line_box.h - 2, mw, 1.5}, caret_col)
		}
		if focused && !field.select_all {
			cx := dx + w + mw + 1.5
			if caret_visible(cx, caret_y, 1.5, caret_h) do draw_rect(dl, Rect{cx, caret_y, 1.5, caret_h}, caret_col, 0.75)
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

COMPOSER_ATT_STRIP_H :: f32(46.0)

Composer_Attachment_Hit :: struct {
	remove_rects: [8]Rect,
	count:        int,
}

Composer_Voice_Hit :: struct {
	mic_r:    Rect,
	cancel_r: Rect, // dictation pill ✕ (composer_voice.odin)
	done_r:   Rect, // dictation pill ✓
}

MAX_VISIBLE_QUEUED :: 4

Composer_Queue_Row_Hit :: struct {
	queue_idx: int,
	row_r:     Rect,
	steer_r:   Rect,
	edit_r:    Rect,
	remove_r:  Rect,
}

Composer_Followup_Hit :: struct {
	followup_r:    Rect, // Queue / Steer icon button beside Stop when running with draft text
	tray_r:        Rect, // Queued messages tray docked directly above composer
	rows:          [MAX_VISIBLE_QUEUED]Composer_Queue_Row_Hit,
	row_count:     int,
}

composer_queue_tray_height :: proc(queued_count: int) -> f32 {
	if queued_count <= 0 do return 0.0
	vis := min(queued_count, MAX_VISIBLE_QUEUED)
	extra: f32 = (queued_count > MAX_VISIBLE_QUEUED) ? 18.0 : 0.0
	return 8.0 + f32(vis) * 30.0 + extra
}

// Minimal, solid-surface Queued Messages Tray docked cleanly above the composer!
draw_composer_queue_tray :: proc(
	dl: ^Draw_List,
	comp_r: Rect,
	queued: []Queued_Message,
	comp: Composer_Send,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	out_hit: ^Composer_Followup_Hit,
) {
	if out_hit != nil {
		out_hit.tray_r = {}
		out_hit.row_count = 0
	}
	if len(queued) == 0 do return

	tray_h := composer_queue_tray_height(len(queued))
	tray_r := Rect{comp_r.x + 8.0, comp_r.y - tray_h - 6.0, max(120.0, comp_r.w - 16.0), tray_h}
	if out_hit != nil do out_hit.tray_r = tray_r

	// Solid opaque elevated surface so underlying chat text can never bleed through!
	s_base := th.surfaces[2]
	bg := Color{s_base[0], s_base[1], s_base[2], 0.99}
	draw_rect(dl, tray_r, bg, 12.0, th.border, 1.0)

	vis := min(len(queued), MAX_VISIBLE_QUEUED)
	ry := tray_r.y + 4.0
	for i in 0 ..< vis {
		q := queued[i]
		row_r := Rect{tray_r.x + 4.0, ry, max(40.0, tray_r.w - 8.0), 30.0}
		rhov := !blocked && rect_contains(row_r, mx, my)
		if rhov {
			draw_rect(dl, row_r, th.hover_fill, 8.0)
		}

		// Right-side quiet controls: [Steer] [Edit (hover)] [×]
		rem_r := Rect{row_r.x + row_r.w - 24.0, row_r.y + 4.0, 22.0, 22.0}
		edit_r := Rect{rem_r.x - 24.0, row_r.y + 4.0, 22.0, 22.0}
		steer_lbl := comp.busy ? "Steer" : "Send"
		steer_w := comp.no_steer ? 0 : measure_text(steer_lbl, 11.5, .Regular) + 14.0 // not offered when it could only wait
		steer_r := Rect{(rhov ? edit_r.x : rem_r.x) - 4.0 - steer_w, row_r.y + 4.0, steer_w, 22.0}

		shov := !blocked && rect_contains(steer_r, mx, my)
		ehov := rhov && rect_contains(edit_r, mx, my)
		xhov := !blocked && rect_contains(rem_r, mx, my)

		// Subtle leading indicator (clean muted dot or quiet index when multiple items)
		txt_x := row_r.x + 24.0
		if len(queued) > 1 {
			idx_s := fmt.tprintf("%d", i + 1)
			iw := measure_text(idx_s, 11.0, .Regular)
			draw_text_centered_y(dl, idx_s, row_r.x + 12.0 - iw * 0.5, row_r, 11.0, th.text_muted, .Regular)
		} else {
			draw_rect(dl, Rect{row_r.x + 10.0, row_r.y + (row_r.h - 5.0) * 0.5, 5.0, 5.0}, th.text_muted, 2.5)
		}

		// 1-line clean prompt preview
		pv := q.prompt
		if nl := strings.index_byte(pv, '\n'); nl >= 0 {
			pv = strings.trim_space(pv[:nl])
		}
		if len(q.attachments) > 0 {
			pv = fmt.tprintf("%s  +%d", pv, len(q.attachments))
		}
		txt_max := max(20.0, steer_r.x - 10.0 - txt_x)
		draw_text_ellipsized(dl, pv, txt_x, row_r, txt_max, 12.5, rhov ? th.text : th.text_secondary, .Regular)

		// Quiet ghost Steer/Send action (highlights cleanly on hover, no heavy border clutter)
		if !comp.no_steer {
			if shov {
				draw_rect(dl, steer_r, th.primary_bg, 6.0)
			} else if rhov {
				draw_rect(dl, steer_r, th.active_fill, 6.0)
			}
			s_fg := shov ? th.primary_fg : (rhov ? th.text : th.text_muted)
			sw := measure_text(steer_lbl, 11.5, .Regular)
			draw_text_centered_y(dl, steer_lbl, steer_r.x + (steer_r.w - sw) * 0.5, steer_r, 11.5, s_fg, .Regular)
		}

		// Edit icon (shown cleanly on row hover; clicking row text also edits)
		if rhov {
			if ehov do draw_rect(dl, edit_r, th.active_fill, 6.0)
			draw_ui_icon(dl, .Edit_03, edit_r.x + edit_r.w * 0.5, edit_r.y + edit_r.h * 0.5, 11.5, ehov ? th.text : th.text_muted)
		}

		// Remove '×' button
		if xhov do draw_rect(dl, rem_r, th.active_fill, 6.0)
		draw_ui_icon(dl, .X_Close, rem_r.x + rem_r.w * 0.5, rem_r.y + rem_r.h * 0.5, 11.0, xhov ? th.text : th.text_muted)

		if out_hit != nil && out_hit.row_count < MAX_VISIBLE_QUEUED {
			out_hit.rows[out_hit.row_count] = Composer_Queue_Row_Hit{
				queue_idx = i,
				row_r     = row_r,
				steer_r   = steer_r,
				edit_r    = rhov ? edit_r : Rect{},
				remove_r  = rem_r,
			}
			out_hit.row_count += 1
		}
		ry += 30.0
	}

	if len(queued) > MAX_VISIBLE_QUEUED {
		more_s := fmt.tprintf("+%d more", len(queued) - MAX_VISIBLE_QUEUED)
		draw_text_ellipsized(dl, more_s, tray_r.x + 14.0, Rect{tray_r.x + 14.0, ry, tray_r.w - 28.0, 16.0}, tray_r.w - 28.0, 11.0, th.text_muted, .Regular)
	}
}

composer_desired_height :: proc(field: ^Text_Field, col_w: f32, is_home: bool, att_count: int = 0) -> f32 {
	att_h: f32 = att_count > 0 ? COMPOSER_ATT_STRIP_H : 0.0
	if field == &g_app.composer_field do att_h += composer_quotes_area_h(col_w) // composer_quotes.odin
	// composer_split.odin: one line when empty (two on the home, where it is the page's prompt)
	btn_h := composer_btn_h(g_app.size_tier)
	min_lines := is_home ? 2 : 1
	n_lines := min_lines
	if field != nil && (field.len > 0 || field.marked_len > 0) {
		txt := field_str(field)
		marked := field_marked(field)
		full := (len(marked) > 0) ? fmt.tprintf("%s%s", txt, marked) : txt
		lines := make([dynamic]Composer_Wrapped_Line, 0, 16, context.temp_allocator)
		composer_wrap_lines(full, composer_text_w(col_w), COMPOSER_FONT_PT, &lines)
		n_lines = max(min_lines, len(lines))
	}
	text_h := min(f32(n_lines) * COMPOSER_LINE_H, COMPOSER_MAX_TEXT_H)
	return att_h + composer_box_h(text_h, btn_h) + COMPOSER_META_TOTAL
}

composer_max_scroll_y :: proc(field: ^Text_Field, input_r: Rect) -> f32 {
	if field == nil || input_r.h <= 0 do return 0
	txt := field_str(field)
	marked := field_marked(field)
	full := (len(marked) > 0) ? fmt.tprintf("%s%s", txt, marked) : txt
	lines := make([dynamic]Composer_Wrapped_Line, 0, 16, context.temp_allocator)
	composer_wrap_lines(full, max(40.0, input_r.w - 4.0), COMPOSER_FONT_PT, &lines)
	content_h := f32(max(1, len(lines))) * COMPOSER_LINE_H
	return max(0.0, content_h - input_r.h)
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
	txt := field_str(field)
	marked := field_marked(field)
	pt := COMPOSER_FONT_PT
	line_h := COMPOSER_LINE_H
	caret_col := Color{th.text[0], th.text[1], th.text[2], 0.80}
	caret_h: f32 = 18.0

	old := clip_push(dl, r)
	defer dl.clip = old

	if len(txt) == 0 && len(marked) == 0 {
		field.scroll_y = 0
		line_box := Rect{r.x, r.y, r.w, line_h}
		caret_y := line_box.y + (line_box.h - caret_h) * 0.5
		if focused {
			if caret_visible(r.x, caret_y, 1.5, caret_h) do draw_rect(dl, Rect{r.x, caret_y, 1.5, caret_h}, caret_col, 0.75)
			out_ime_rect^ = {r.x, caret_y, 2, caret_h}
			draw_text_centered_y(dl, placeholder, r.x + 5.0, line_box, pt, th.text_muted, .Regular)
		} else {
			draw_text_centered_y(dl, placeholder, r.x, line_box, pt, th.text_muted, .Regular)
		}
		return
	}

	cur_pos := field_cursor(field)
	mark_start := cur_pos
	mark_end := cur_pos + len(marked)
	full := (len(marked) > 0) ? fmt.tprintf("%s%s%s", txt[:cur_pos], marked, txt[cur_pos:]) : txt
	lines := make([dynamic]Composer_Wrapped_Line, 0, 16, context.temp_allocator)
	avail_w := max(40.0, r.w - 4.0)
	composer_wrap_lines(full, avail_w, pt, &lines)

	// Locate exact line index for the live caret (`mark_end` in `full`)
	caret_full_pos := mark_end
	caret_line_idx := max(0, len(lines) - 1)
	for ln, li in lines {
		if caret_full_pos >= ln.start && caret_full_pos <= ln.end {
			caret_line_idx = li
			// If caret sits right at a soft-wrapped space boundary, prefer start of next line if next line starts at caret_full_pos
			if caret_full_pos == ln.end && li + 1 < len(lines) && lines[li + 1].start == caret_full_pos {
				caret_line_idx = li + 1
			}
			break
		}
	}

	content_h := f32(len(lines)) * line_h
	max_scroll := max(0.0, content_h - r.h)
	if field.stick_bottom || max_scroll <= 0 {
		field.scroll_y = max_scroll
	} else {
		// Keep active caret line smoothly inside the visible composer viewport!
		caret_top := f32(caret_line_idx) * line_h
		caret_bot := caret_top + line_h
		if caret_top < field.scroll_y {
			field.scroll_y = caret_top
		} else if caret_bot > field.scroll_y + r.h {
			field.scroll_y = caret_bot - r.h
		}
		field.scroll_y = clamp(field.scroll_y, 0.0, max_scroll)
	}

	if field == &g_app.composer_field do home_send_note_text(r, field.scroll_y) // home_send.odin
	sel_lo, sel_hi, has_sel := field_sel_range(field)
	sel_col := th.dark ? Color{0.28, 0.56, 0.98, 0.36} : Color{0.20, 0.50, 0.96, 0.24}

	caret_x := r.x
	caret_y := r.y + (line_h - caret_h) * 0.5

	for ln, li in lines {
		ly := r.y + f32(li) * line_h - field.scroll_y
		line_box := Rect{r.x, ly, r.w, line_h}
		seg := full[ln.start:ln.end]
		visible := (ly + line_h >= r.y - 2.0 && ly <= r.y + r.h + 2.0)

		// Continuous rectangular selection highlight for [sel_lo, sel_hi)
		if has_sel && len(marked) == 0 && focused && visible {
			s0 := max(ln.start, sel_lo)
			s1 := min(ln.end, sel_hi)
			if s1 > s0 || (sel_lo <= ln.start && sel_hi > ln.end) {
				hx0 := r.x + ((s0 > ln.start) ? measure_text(full[ln.start:s0], pt, .Regular) : 0.0)
				hx1 := r.x + ((s1 > ln.start) ? measure_text(full[ln.start:s1], pt, .Regular) : 6.0)
				if s1 == s0 do hx1 = hx0 + 6.0
				draw_rect(dl, Rect{hx0, ly + 1.0, min(r.w - (hx0 - r.x), max(4.0, hx1 - hx0)), line_h - 2.0}, sel_col, 2.5)
			}
		}

		// The "/goal" word wears a small beam of its own (goal_beam.odin).
		if visible && ln.start == 0 && field == &g_app.composer_field && g_goal_beam.fade > 0.002 && goal_beam_starts_goal(full) {
			draw_goal_word_beam(dl, r.x, measure_text(GOAL_BEAM_WORD, pt, .Regular), line_box, pt, th)
		}

		// Render prefix text, optional IME marked text with underline, and suffix text
		end_x := r.x
		if visible {
			if len(marked) == 0 {
				if len(seg) > 0 && !composer_draw_line_with_mentions(dl, field, full, ln.start, ln.end, end_x, line_box, pt, th.text, th) { // mention_tokens.odin
					end_x += draw_text_centered_y(dl, seg, end_x, line_box, pt, th.text, .Regular)
				}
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
		}

		if li == caret_line_idx {
			c_in_line := clamp(caret_full_pos, ln.start, ln.end)
			cw := (c_in_line > ln.start) ? measure_text(full[ln.start:c_in_line], pt, .Regular) : 0.0
			caret_x = min(r.x + r.w - 2.0, r.x + cw + (c_in_line > ln.start ? 0.5 : 0.0))
			caret_y = ly + (line_h - caret_h) * 0.5
		}
	}

	if focused && !has_sel {
		if caret_visible(caret_x, caret_y, 1.5, caret_h) do draw_rect(dl, Rect{caret_x, caret_y, 1.5, caret_h}, caret_col, 0.75)
		out_ime_rect^ = {caret_x, caret_y, 2, caret_h}
	}

	if max_scroll > 1.0 && content_h > 1.0 {
		frac := clamp(r.h / content_h, 0.14, 1.0)
		th_h := max(18.0, r.h * frac)
		ty := r.y + (field.scroll_y / max_scroll) * (r.h - th_h)
		sb_col := th.dark ? Color{1, 1, 1, 0.22} : Color{0, 0, 0, 0.18}
		draw_rect(dl, Rect{r.x + r.w - 3.0, ty, 3.0, th_h}, sb_col, 1.5)
	}
}

// Fluid Functionalism InputMessage (maJBA chat composer with attachments strip, multiline wrap,
// Model Switcher, Voice Mic/TTS controls & Stop button)
draw_ff_input_message :: proc(
	dl: ^Draw_List,
	r: Rect,
	field: ^Text_Field,
	placeholder: string,
	mode_label: string,
	model_logo_id: i32,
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
	followup_mode: Followup_Mode = .Queue,
	queued_count: int = 0,
	out_followup_hit: ^Composer_Followup_Hit = nil,
	no_steer: bool = false,
) -> (input_r, attach_r, mode_r, send_r: Rect) {
	// composer_split.odin: the box for writing, and the settings row under it
	g := composer_geom(r, tier, measure_text(mode_label, 12.5, .Regular))
	box := g.box
	btn_h := g.btn_h
	by := g.by
	level := th.dark ? 2 : 3
	rad := COMPOSER_RADIUS
	if th.dark {
		draw_shadow(dl, box, rad, 10.0, 2.0, Color{0, 0, 0, 0.12})
	} else {
		draw_shadow(dl, box, rad, 14.0, 3.0, Color{0, 0, 0, 0.045})
		draw_shadow(dl, box, rad, 3.0, 1.0, Color{0, 0, 0, 0.025})
	}
	border := focused ? (th.dark ? Color{1, 1, 1, 0.13} : Color{0, 0, 0, 0.12}) : th.border
	draw_rect(dl, box, surface_color(th, level), rad, border, 1.0)
	if field == &g_app.composer_field {
		goal_beam_frame(field) // goal_beam.odin: a draft that starts with "/goal"
		goal_beam_draw(dl, box, rad, .Md, th)
	}
	// While its height animates, everything inside stays inside.
	box_clip := clip_push(dl, box)

	// Optional Attachment Preview Strip at top of composer (thumbnails for images, crisp pills for files)
	att_offset: f32 = 0.0
	if field == &g_app.composer_field do att_offset = composer_quotes_draw(dl, box, th, mx, my, blocked) // Reply / Quote cards
	if out_att_hit != nil do out_att_hit^ = {}
	if len(attachments) > 0 {
		ax := box.x + 14.0
		ay := box.y + 10.0 + att_offset
		att_offset += COMPOSER_ATT_STRIP_H
		max_x := box.x + box.w - 14.0
		vis_cnt := min(len(attachments), 8)
		for ai in 0 ..< vis_cnt {
			p := attachments[ai]
			base := p
			if sl := strings.last_index_byte(p, '/'); sl >= 0 && sl + 1 < len(p) {
				base = p[sl + 1:]
			}
			is_img := attachment_is_image(p)
			pill_w: f32 = is_img ? 40.0 : clamp(measure_text(base, 11.5, .Regular) + 46.0, 72.0, 168.0)
			if ax + pill_w > max_x do break
			pr := Rect{ax, ay, pill_w, 36.0}
			draw_rect(dl, pr, th.surfaces[1], 10.0, th.border, 1.0)

			// Remove 'x' badge
			rem_r := is_img ? Rect{pr.x + pr.w - 13.0, pr.y - 3.0, 16.0, 16.0} : Rect{pr.x + pr.w - 20.0, pr.y + 10.0, 16.0, 16.0}

			if is_img {
				ir := rect_inset(pr, 1.0)
				iw, ih, u0, v0, u1, v1: f32
				cp := strings.clone_to_cstring(p, context.temp_allocator)
				st := diri_os_image_slot(cp, &iw, &ih, &u0, &v0, &u1, &v1)
				if field == &g_app.composer_field && zoom_thumb(dl, ir, p, ZOOM_KEY_COMPOSER | u64(ai), true, 9.0, rem_r) {
					// attachment_zoom.odin: open full-window; its slot stays empty
				} else if st == 1 {
					cu0, cv0, cu1, cv1 := zoom_cover_uv_for(ir, iw, ih, u0, v0, u1, v1) // fill, not stretch
					draw_image_rect(dl, ir, cu0, cv0, cu1, cv1, 9.0)
				} else {
					draw_ui_icon(dl, .File_06, pr.x + pr.w * 0.5, pr.y + pr.h * 0.5, 13.0, th.text_muted)
				}
			} else {
				draw_ui_icon(dl, .File_06, pr.x + 14.0, pr.y + 18.0, 12.5, th.text_muted)
				draw_text_ellipsized(dl, base, pr.x + 24.0, pr, max(12.0, pr.w - 44.0), 11.5, th.text_secondary, .Regular)
			}

			rhov := !blocked && rect_contains(rem_r, mx, my)
			if is_img || rhov {
				rbg := rhov ? th.primary_bg : th.surfaces[3]
				draw_rect(dl, rem_r, rbg, 8.0, th.border, 1.0)
			}
			draw_ui_icon(dl, .X_Close, rem_r.x + 8.0, rem_r.y + 8.0, 9.5, rhov ? th.primary_fg : th.text_muted)
			if out_att_hit != nil && out_att_hit.count < len(out_att_hit.remove_rects) {
				out_att_hit.remove_rects[out_att_hit.count] = rem_r
				out_att_hit.count += 1
			}
			ax += pill_w + 8.0
		}
	}

	// Right-hand buttons first: the draft ends where they begin.
	has_text := field.len > 0 || field.marked_len > 0 || len(attachments) > 0
	attach_r = g.attach
	send_r = g.send
	left_edge_x := send_r.x
	text_x := box.x + composer_text_inset_l(btn_h)

	if out_followup_hit != nil {
		out_followup_hit.followup_r = {}
	}
	if is_running && out_followup_hit != nil && has_text {
		// Round icon button beside Stop, as in T3 Code: what Enter does with the draft (⌘-click does the other).
		f_r := Rect{left_edge_x - 6.0 - btn_h, by, btn_h, btn_h}
		out_followup_hit.followup_r = f_r
		f_hov := !blocked && rect_contains(f_r, mx, my)
		draw_rect(dl, f_r, f_hov ? th.active_fill : th.hover_fill, btn_h * 0.5)
		draw_ui_icon(dl, followup_mode == .Steer ? .Corner_Up_Right : .List_Plus, f_r.x + btn_h * 0.5, f_r.y + btn_h * 0.5, 15.0, f_hov ? th.text : th.text_secondary)
		left_edge_x = f_r.x
	}

	if out_voice_hit != nil do out_voice_hit^ = {}
	if voice != nil && out_voice_hit != nil {
		// Mic, or ✓ and the level track while dictating, with ✕ over "+" (composer_voice.odin)
		left_edge_x = draw_composer_voice(dl, out_voice_hit, left_edge_x, by, btn_h, g.attach, th, mx, my, blocked, g_app.elapsed_sec)
	}
	if field == &g_app.composer_field do g_composer_footer.right_inset = box.x + box.w - left_edge_x + COMPOSER_TEXT_GAP // composer_split.odin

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
	if text_h > vis_h + 0.5 {
		// Growing: the line on its way in rises out of a soft edge rather than from under the border.
		vis := Rect{input_r.x, text_y, input_r.w, box.y + box.h - 4.0 - text_y}
		grow_clip := clip_push(dl, vis)
		grow_fade := dl.fade
		dl.fade = Scroll_Fade{vis.y, vis.y + vis.h, min(18.0, vis.h * 0.5), 255}
		draw_ff_multiline_input(dl, input_r, field, placeholder, focused, th, out_ime_rect)
		dl.fade = grow_fade
		dl.clip = grow_clip
	} else {
		draw_ff_multiline_input(dl, input_r, field, placeholder, focused, th, out_ime_rect)
	}

	// "+" gives its place to dictation's ✕ (composer_voice.odin).
	if voice_a := HAS_VOICE && voice != nil && out_voice_hit != nil ? cvoice_plus_alpha() : 1; voice_a > 0.001 {
		a_hov := !blocked && voice_a > 0.999 && rect_contains(attach_r, mx, my)
		if a_hov do draw_rect(dl, attach_r, th.hover_fill, btn_h * 0.5)
		a_col := a_hov ? th.text : th.text_secondary
		draw_ui_icon(dl, .Plus, attach_r.x + btn_h * 0.5, attach_r.y + btn_h * 0.5, 14.0 * (0.85 + 0.15 * voice_a), Color{a_col[0], a_col[1], a_col[2], a_col[3] * voice_a})
	}

	// Send, or Stop while the agent runs: Stop is in ink, not the accent; it is on screen for the
	// whole turn and shouldn't be the loudest thing in the window.
	s_hov := !blocked && rect_contains(send_r, mx, my)
	sr := rect_scale_center(send_r, send_scale)
	if is_running {
		s_bg := s_hov ? mix_rgb(th.text, surface_color(th, level), 0.12, 1.0) : th.text
		draw_rect(dl, sr, s_bg, sr.h * 0.5)
		sq: f32 = 9.0
		draw_rect(dl, Rect{send_r.x + (btn_h - sq) * 0.5, send_r.y + (btn_h - sq) * 0.5, sq, sq}, surface_color(th, level), 2.0)
	} else {
		s_bg := has_text ? th.primary_bg : (s_hov ? th.active_fill : th.hover_fill)
		s_fg := has_text ? th.primary_fg : th.text_muted
		draw_rect(dl, sr, s_bg, sr.h * 0.5)
		draw_arrow_up_icon(dl, send_r.x + btn_h * 0.5, send_r.y + btn_h * 0.5, s_fg)
	}
	dl.clip = box_clip

	// Settings row: the model chip; composer_footer_draw fills in the rest.
	mode_r = g.model
	m_hov := !blocked && rect_contains(mode_r, mx, my)
	if m_hov || mode_open do draw_rect(dl, mode_r, th.hover_fill, 7.0)
	mcy := mode_r.y + mode_r.h * 0.5
	draw_agent_logo(dl, model_logo_id, mode_r.x + COMPOSER_CHIP_LOGO_X, mcy, 12.5, agent_logo_tint(model_logo_id, th))
	draw_text_ellipsized(dl, mode_label, text_x, mode_r, max(0, mode_r.x + mode_r.w - COMPOSER_CHIP_CHEV_W - text_x), 12.5, (m_hov || mode_open) ? th.text : th.text_secondary, .Regular)
	draw_chevron_down(dl, mode_r.x + mode_r.w - 11, mcy, th.text_muted, mode_open)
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
	rad := r.h * 0.5
	fill := open ? th.hover_fill : (hovered ? th.hover_fill : Color{0, 0, 0, 0})
	border := (open || hovered || focused) ? th.border_strong : th.border
	draw_rect(dl, r, fill, rad, border, 1.0)
	draw_text_ellipsized(dl, value_label, r.x + 14, r, max(0, r.w - 36), 13.0, th.text, .Regular)
	draw_chevron_down(dl, r.x + r.w - 15, r.y + r.h * 0.5, th.text_muted, open)
}

// Helper for formatted step badge ("Question 1 of 2" / "Pregunta 1 de 2" / "问题 1 / 2")
format_step_badge :: proc(buf: []u8, loc: Locale, step: int) -> string {
	switch loc {
	case .EN: return fmt.bprintf(buf, "Question %d of 2", step + 1)
	case .ES: return fmt.bprintf(buf, "Pregunta %d de 2", step + 1)
	case .ZH: return fmt.bprintf(buf, "问题 %d / 2", step + 1)
	}
	return fmt.bprintf(buf, "Question %d of 2", step + 1)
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
	testing.expect_value(t, h0, composer_box_h(2 * COMPOSER_LINE_H, composer_btn_h(g_app.size_tier)) + COMPOSER_META_TOTAL) // home: two lines
	_ = field_append_text(&f, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk", true)
	h_max := composer_desired_height(&f, 520.0, true)
	testing.expect_value(t, h_max, composer_box_h(COMPOSER_MAX_TEXT_H, composer_btn_h(g_app.size_tier)) + COMPOSER_META_TOTAL)
}
