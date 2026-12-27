package diri

import "core:math"

// ── Help demonstrations: Diri Fluid Functionalism primitives & state ─────────
// Built to feel like Diri itself: spacious 1:1 scale components sitting directly
// on the Settings pane with generous negative space, single-layer surfaces (zero
// nested box-in-box clutter), real draw_ff_tabs / draw_ff_ask_card / Launch Ring
// SDF / RIB_EMBER trails, and calm Reduce Motion resting states.

HELP_TYPE_EACH :: f32(0.042)

Help_Topic_Id :: enum u8 {
	Chats,
	Approvals,
	Agents,
	Splits,
	Canvas,
	Launch_Ring,
	Terminals,
	Changes,
	Notes,
	Browser,
	Computer_Use,
	Automations,
	Mcp,
	Remote,
	Privacy,
}

// All interactive playground states and hit rects for Settings › Help.
// Passed by pointer everywhere so there are no large stack copies.
Help_State :: struct {
	elapsed:          f64,
	reduce:           bool,
	initialized:      bool,

	// Topic jump targets (content-space Y offsets)
	topic_y:          [Help_Topic_Id]f32,
	jump_r:           [Help_Topic_Id]Rect,

	// 1. Chats & 1:1 Composer playground
	comp_target:      int,  // 0 Local, 1 New worktree, 2 Sandbox
	comp_agent:       int,  // 0 Claude Opus, 1 Codex, 2 Gemini
	comp_effort:      int,  // 0 Low, 1 Medium, 2 High, 3 Max
	comp_perm:        int,  // 0 Auto, 1 Ask first, 2 Plan, 3 Full access
	comp_queue:       bool, // true Queue, false Steer
	comp_dictating:   bool,
	comp_target_r:    Rect,
	comp_model_r:     Rect,
	comp_effort_r:    [4]Rect,
	comp_perm_r:      Rect,
	comp_followup_r:  Rect,
	comp_mic_r:       Rect,

	// 2. Real Approval Card (draw_ff_ask_card)
	ask_anim:         FF_Ask_Anim,
	ask_hit:          FF_Ask_Hit,
	ask_choice:       int,  // 0 Pending, 1 Allow once, 2 Always allow, 3 Deny
	ask_reset_r:      Rect,

	// 3. Agents & multi-agent work
	agent_pick:       int,  // 0..5
	agent_tree_open:  bool,
	agent_chip_r:     [6]Rect,
	agent_fold_r:     Rect,

	// 4. Sessions & splits
	split_mode:       int,  // 0 Single, 1 Side by side, 2 Three panes, 3 Maximize
	split_tab_sp:     Spring,
	split_tabs_r:     Rect,
	row_state:        int,  // 0 Working, 1 Needs you, 2 Done, 3 Snoozed, 4 Settled
	row_tab_sp:       Spring,
	row_tabs_r:       Rect,

	// 5. Canvas
	canvas_out:       bool,
	canvas_focus:     int,  // 0..3
	canvas_zoom_sp:   Spring,
	canvas_toggle_r:  Rect,
	canvas_tile_r:    [4]Rect,

	// 6. Launch Ring (real analytical GPU SDF at app scale)
	ring_center:      [2]f32,
	ring_radius:      f32,
	ring_locked:      int,  // -1 = auto/hover, 0..5 = clicked slice
	ring_angle_sp:    Spring,
	ring_angle_init:  bool,
	ring_disc_r:      Rect,

	// 8. Changes, worktrees & PRs
	diff_scope:       int,  // 0 Last turn, 1 Uncommitted, 2 Branch
	diff_tab_sp:      Spring,
	diff_tabs_r:      Rect,
	diff_staged:      bool,
	diff_comment:     bool,
	diff_in_prompt:   bool,
	diff_stage_r:     Rect,
	diff_plus_r:      Rect,
	diff_add_r:       Rect,

	// 9. Notes
	note_checks:      [3]bool,
	note_slash_open:  bool,
	note_check_r:     [3]Rect,
	note_slash_r:     Rect,

	// 10. Browser & page markup
	markup_tool:      int,  // 0 Pick, 1 Box, 2 Arrow, 3 Clear
	markup_sent:      bool,
	markup_btn_r:     [4]Rect,
	markup_add_r:     Rect,

	// 12. Schedules & events
	event_src:        int,  // 0 Schedule, 1 GitHub, 2 Slack, 3 Folder
	event_tab_sp:     Spring,
	event_tabs_r:     Rect,
	event_reply:      int,  // 0 Pending, 1 Approved, 2 Dismissed
	event_reply_r:    [3]Rect,

	// 13. MCP servers
	mcp_compact:      bool,
	mcp_switch_r:     Rect,

	// 14. Remote, Cloud & Sandboxes
	env_pick:         int,  // 0 This Mac, 1 Remote host, 2 Cloud, 3 Sandbox
	env_tab_sp:       Spring,
	env_tabs_r:       Rect,
	sandbox_offline:  bool,
	sandbox_net_r:    Rect,

	// 15. Privacy, accounts & iPhone
	privacy_on:       bool,
	secret_revealed:  bool,
	privacy_switch_r: Rect,
	privacy_pill_r:   Rect,
	secret_chip_r:    Rect,

	// Go further quick links
	after_keys_r:      Rect,
	after_whats_new_r: Rect,
	after_welcome_r:   Rect,
	after_docs_r:      Rect,

	// Last viewport for hit clipping
	vp:               Rect,
	pane:             Rect,
}

g_help: Help_State
g_help_clock: f64 = -1     // >= 0 in tests / headless renders
g_help_force_reduce: bool  // tests / headless renders

help_state_init :: proc(h: ^Help_State) {
	if h.initialized do return
	h.initialized = true
	h.comp_target = 1      // New worktree
	h.comp_effort = 2      // High
	h.comp_queue = true    // Queue
	h.ask_anim.highlight = -1
	h.agent_tree_open = true
	h.split_mode = 1       // Side by side
	h.split_tab_sp = spring_init(1.0)
	h.row_state = 1        // Needs you
	h.row_tab_sp = spring_init(1.0)
	h.canvas_out = true
	h.canvas_zoom_sp = spring_init(1.0)
	h.ring_locked = -1
	h.diff_tab_sp = spring_init(0.0)
	h.diff_comment = true
	h.note_checks = {true, false, false}
	h.note_slash_open = true
	h.markup_tool = 0      // Pick
	h.event_tab_sp = spring_init(0.0)
	h.env_tab_sp = spring_init(0.0)
	h.sandbox_offline = true
}

help_settings_on_open :: proc() {
	help_state_init(&g_help)
}

help_reduce_motion :: proc() -> bool {
	if g_help_force_reduce do return true
	if g_help_clock >= 0 do return false
	when ODIN_TEST {
		return false
	} else {
		return diri_os_reduce_motion()
	}
}

// ── Math & color helpers ─────────────────────────────────────────────────────

help_ease_out :: proc(t: f32) -> f32 {
	x := clamp(t, 0, 1)
	u := 1.0 - x
	return 1.0 - u * u * u
}

help_ease_in_out :: proc(t: f32) -> f32 {
	x := clamp(t, 0, 1)
	if x < 0.5 do return 4.0 * x * x * x
	u := -2.0 * x + 2.0
	return 1.0 - (u * u * u) * 0.5
}

help_mix :: proc(a, b, t: f32) -> f32 {
	return a + (b - a) * t
}

help_alpha :: proc(c: Color, a: f32) -> Color {
	return Color{c[0], c[1], c[2], c[3] * clamp(a, 0, 1)}
}

help_rect_intersects :: proc(a, b: Rect) -> bool {
	return a.x < b.x + b.w && a.x + a.w > b.x && a.y < b.y + b.h && a.y + a.h > b.y
}

help_typed_prefix :: proc(text: string, held: f32) -> string {
	if len(text) == 0 do return ""
	n := int(held / HELP_TYPE_EACH)
	if n <= 0 do return ""
	if n >= len(text) do return text
	return text[:n]
}

help_key :: proc(c: Key_Cmd, fallback: string) -> string {
	s := keys_label(c)
	return len(s) > 0 ? s : fallback
}

// ── Fluid Functionalism shared showcase primitives ───────────────────────────

// Single clean elevated surface directly on the Settings pane (zero box-in-box nesting).
help_surface :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, rad: f32 = 14.0, alpha: f32 = 1.0) {
	bg := th.dark ? surface_color(th, 1) : surface_color(th, 3)
	if !th.dark && alpha > 0.1 {
		draw_shadow(dl, r, rad, 10.0, 2.0, Color{0, 0, 0, 0.04 * alpha})
	}
	draw_rect(dl, r, help_alpha(bg, alpha), rad, help_alpha(th.border, alpha), 1.0)
}

// Measures a Fluid Functionalism .Compact button (draws at 13.0pt).
help_btn_w :: proc(label: string) -> f32 {
	return measure_text(label, 13.0, .Regular) + 28.0
}

// Gliding Fluid Functionalism segmented control (`draw_ff_tabs`) with spring thumb.
help_draw_segmented :: proc(
	dl: ^Draw_List,
	r: Rect,
	options: []string,
	active: int,
	sp: ^Spring,
	reduce, visible: bool,
	dt: f32,
	th: ^Theme,
) -> (anim: bool) {
	sp.target = f32(active)
	if reduce {
		sp^ = spring_init(sp.target)
	} else if visible {
		anim = spring_step(sp, dt, 0.16)
	}
	_ = draw_ff_tabs(dl, r, options, active, sp.value, nil, th, .Compact)
	return anim
}

// Hit tests a `draw_ff_tabs` segmented control and returns the clicked slot index.
help_segmented_hit :: proc(r: Rect, n: int, x, y: f32) -> (idx: int, ok: bool) {
	if n <= 0 || r.w <= 0 || !rect_contains(r, x, y) do return 0, false
	inner_x := r.x + 3.0
	inner_w := max(1.0, r.w - 6.0)
	slot := int((x - inner_x) / (inner_w / f32(n)))
	return clamp(slot, 0, n - 1), true
}

// Calm toggle pill chip matching Diri's home/toolbar controls.
help_draw_pill :: proc(dl: ^Draw_List, r: Rect, label: string, selected, hovered: bool, th: ^Theme, icon: UI_Icon = UI_Icon(-1)) {
	fill := selected ? th.active_fill : (hovered ? th.hover_fill : Color{})
	border := selected ? th.border_strong : th.border
	draw_rect(dl, r, fill, r.h * 0.5, border, 1.0)
	col := (selected || hovered) ? th.text : th.text_secondary
	if i32(icon) >= 0 {
		draw_ui_icon(dl, icon, r.x + 15.0, r.y + r.h * 0.5, 13.0, col)
		draw_text_ellipsized(dl, label, r.x + 28.0, r, max(0, r.w - 38.0), 12.5, col, .Regular)
	} else {
		draw_text_center(dl, label, r, 12.5, col, .Regular)
	}
}

// Status tag with semantic dot + high-contrast text colour (never colored small text on white).
help_status_tag :: proc(dl: ^Draw_List, x, y: f32, label: string, dot_col: Color, th: ^Theme) -> f32 {
	tw := measure_text(label, 12.0, .Regular)
	w := tw + 26.0
	r := Rect{x, y, w, 24.0}
	draw_rect(dl, r, help_alpha(dot_col, 0.14), 12.0)
	draw_status_circle(dl, x + 11.0, y + 12.0, true, dot_col)
	draw_text_centered_y(dl, label, x + 20.0, r, 12.0, th.text, .Regular)
	return w
}

// Full-scale Diri sidebar row (36pt pill height, real Needs you amber label + subtle rim).
help_draw_sidebar_row :: proc(
	dl: ^Draw_List,
	r: Rect,
	label: string,
	logo: Logo_Kind,
	icon: UI_Icon,
	selected: bool,
	status: int, // 0 idle, 1 working, 2 needs you, 3 done, 4 snoozed, 5 settled
	elapsed: f64,
	th: ^Theme,
	alpha: f32 = 1.0,
) {
	rad := r.h * 0.5
	if status == 2 {
		// Subtle warm Needs you glow matching approval-breath/after.png
		draw_rect(dl, r, help_alpha(th.status_waiting, (th.dark ? 0.11 : 0.09) * alpha), rad, help_alpha(th.status_waiting, 0.35 * alpha), 1.0)
	} else if selected {
		draw_rect(dl, r, help_alpha(th.active_fill, alpha), rad)
	}

	cy := r.y + r.h * 0.5
	ic_x := r.x + 18.0
	dim := status == 4 || status == 5
	txt_col := help_alpha((selected || status == 2) ? th.text : (dim ? th.text_muted : th.text_secondary), alpha)
	if logo != .None {
		c := dim ? th.text_muted : agent_logo_tint(logo, th)
		draw_agent_logo(dl, logo, ic_x, cy, 13.5, help_alpha(c, alpha))
	} else {
		draw_ui_icon(dl, icon, ic_x, cy, 13.5, txt_col)
	}

	right_w: f32 = 28.0
	if status == 2 {
		right_w = measure_text("Needs you", 12.5, .Medium) + 22.0
		draw_text_right(dl, "Needs you", r, 14.0, 12.5, help_alpha(th.status_waiting, alpha), .Medium)
	} else if status == 4 {
		right_w = measure_text("2h", 12.0, .Regular) + 34.0
		draw_ui_icon(dl, .Clock, r.x + r.w - right_w + 10.0, cy, 12.5, help_alpha(th.text_muted, alpha))
		draw_text_right(dl, "2h", r, 14.0, 12.0, help_alpha(th.text_muted, alpha), .Regular)
	} else if status == 5 {
		right_w = measure_text("Settled", 12.0, .Regular) + 22.0
		draw_text_right(dl, "Settled", r, 14.0, 12.0, help_alpha(th.text_muted, alpha), .Regular)
	} else if status == 1 {
		draw_working_mark(dl, r.x + r.w - 18.0, cy, elapsed, help_alpha(th.text_secondary, alpha), 1.0, false)
	} else if status == 3 {
		draw_status_circle(dl, r.x + r.w - 18.0, cy, true, help_alpha(th.status_active, alpha))
	}

	draw_text_ellipsized(dl, label, r.x + 34.0, r, max(0, r.w - 34.0 - right_w), 13.5, txt_col, .Regular)
}

// Reasoning effort line (4 stops: Low, Medium, High, Max), matching model_line.odin.
help_draw_effort_line :: proc(dl: ^Draw_List, r: Rect, level: int, th: ^Theme, hit_out: ^[4]Rect = nil) {
	n :: 4
	cell := r.w / f32(n)
	cy := math.round(r.y + r.h * 0.5)
	x0 := r.x + cell * 0.5
	x_end := x0 + f32(n - 1) * cell
	draw_rect(dl, Rect{x0, cy - 1, x_end - x0, 2}, help_alpha(th.text_muted, 0.35), 1)
	for i in 0 ..< n {
		sx := x0 + f32(i) * cell
		draw_rect(dl, Rect{sx - 2, cy - 2, 4, 4}, mix_rgb(th.text_muted, surface_color(th, 1), 0.3, 1), 2)
		if hit_out != nil {
			hit_out[i] = Rect{r.x + f32(i) * cell, r.y, cell, r.h}
		}
	}
	k := clamp(level, 0, n - 1)
	if k > 0 {
		draw_rect(dl, Rect{x0, cy - 1, f32(k) * cell, 2}, th.text, 1)
	}
	kx := x0 + f32(k) * cell
	draw_rect(dl, Rect{kx - 5.5, cy - 5.5, 11, 11}, th.text, 5.5)
}

// Calm live microphone waveform inside the 1:1 composer.
help_draw_voice_wave :: proc(dl: ^Draw_List, r: Rect, t: f64, reduce: bool, th: ^Theme) {
	bars :: 18
	gap: f32 = 3.5
	bw: f32 = 2.5
	total_w := f32(bars) * bw + f32(bars - 1) * gap
	x0 := r.x + (r.w - total_w) * 0.5
	cy := r.y + r.h * 0.5
	col := th.text
	for i in 0 ..< bars {
		fi := f32(i)
		env := 1.0 - math.abs(fi - f32(bars - 1) * 0.5) / (f32(bars) * 0.55)
		phase := reduce ? f32(0.55 + 0.35 * math.sin(fi * 1.1)) : f32(0.28 + 0.72 * math.abs(math.sin(f32(t) * 5.2 + fi * 0.65) * math.cos(f32(t) * 2.3 + fi * 0.4)))
		bh := clamp(4.0 + 16.0 * env * phase, 3.0, r.h - 4.0)
		draw_rect(dl, Rect{x0 + fi * (bw + gap), cy - bh * 0.5, bw, bh}, help_alpha(col, 0.78), bw * 0.5)
	}
}
