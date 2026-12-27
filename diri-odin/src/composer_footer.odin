package diri

// The composer's settings row, under the box (composer_split.odin):
//   [model ▾] [permissions ▾] [schedule chip] .............. [meter] [+] [🎤]
//
// The model chip, "+" and mic are placed by draw_ff_input_message; the meter sits to the left of
// them, and the items between share the span that is left, giving way in this order when short:
//   1. the schedule chip drops to its short label, then ellipsizes down to its minimum width;
//   2. the permission control shrinks to its mode's icon;
//   3. the context meter goes;
//   4. the chip shrinks to its compact form (clock only when unarmed, clock and ✕ when armed);
//   5. the permission control goes. The chip never does: when armed it shows Return will schedule
//      instead of sending and keeps ✕ reachable; when unarmed it stays available to opt in.

FOOTER_GAP      :: f32(6)
FOOTER_CHIP_MIN :: f32(104)
FOOTER_CHIP_COMPACT_W :: f32(52)

Composer_Footer_State :: struct {
	meta_right_x: f32,  // left edge of the meta row's right-hand tools (+ / mic / dictation)
	attach_r:     Rect, // last drawn "+" rect on the meta row
	text_r:       Rect, // last drawn draft text rect: the wheel scrolls the draft within it
}

g_composer_footer: Composer_Footer_State

Footer_Perm :: enum u8 {
	Hidden,
	Icon,
	Full,
}

Footer_Chip :: enum u8 {
	Hidden,
	Compact, // clock and ✕ only
	Fit,   // ellipsized to the room left
	Short, // cadence only
	Full,  // cadence and next run
}

Footer_In :: struct {
	left, right:  f32, // the free span: after the model pill, before the right-hand controls
	y, h:         f32,
	meter_w:      f32, // 0 = no meter
	perm_w:       f32, // 0 = no permission control
	perm_icon_w:  f32,
	chip_full_w:    f32, // 0 = no chip
	chip_short_w:   f32,
	chip_compact_w: f32, // 0 = FOOTER_CHIP_COMPACT_W
	chip_h:         f32,
}

Footer_Out :: struct {
	meter, perm, chip: Rect,
	perm_mode:         Footer_Perm,
	chip_mode:         Footer_Chip,
}

composer_footer_layout :: proc(in_: Footer_In) -> (out: Footer_Out) {
	Try :: struct {
		meter: bool,
		perm:  Footer_Perm,
		chip:  Footer_Chip,
	}
	@(static, rodata) tries := [?]Try{
		{true, .Full, .Full},
		{true, .Full, .Short},
		{true, .Full, .Fit},
		{true, .Icon, .Fit},
		{false, .Icon, .Fit},
		{false, .Icon, .Compact},
		{false, .Hidden, .Compact},
		{false, .Hidden, .Hidden},
	}
	for tr in tries {
		meter := tr.meter && in_.meter_w > 0
		perm := in_.perm_w > 0 ? tr.perm : .Hidden
		chip := in_.chip_full_w > 0 ? tr.chip : .Hidden
		x := in_.left
		right := in_.right
		m_r, p_r, c_r: Rect
		if meter {
			m_r = Rect{right - in_.meter_w, in_.y, in_.meter_w, in_.h}
			right = m_r.x - FOOTER_GAP * 2
		}
		if perm != .Hidden {
			pw := perm == .Full ? in_.perm_w : in_.perm_icon_w
			p_r = Rect{x, in_.y, pw, in_.h}
			x += pw + FOOTER_GAP
		}
		// x is the next free x; everything must end a gap before the right-hand controls.
		limit := right - FOOTER_GAP
		if (meter || perm != .Hidden) && x - FOOTER_GAP > limit do continue
		room := limit - x
		cw: f32
		switch chip {
		case .Hidden:
		case .Full:  cw = in_.chip_full_w
		case .Short: cw = in_.chip_short_w
		case .Fit:   cw = min(in_.chip_short_w, room)
		case .Compact: cw = in_.chip_compact_w > 0 ? in_.chip_compact_w : FOOTER_CHIP_COMPACT_W
		}
		if chip != .Hidden {
			if cw > room || (chip == .Fit && cw < min(FOOTER_CHIP_MIN, in_.chip_short_w)) do continue
			c_r = Rect{x, in_.y + (in_.h - in_.chip_h) * 0.5, cw, in_.chip_h}
		}
		out = Footer_Out{meter = m_r, perm = p_r, chip = c_r, perm_mode = perm, chip_mode = chip}
		return
	}
	return
}

// Draws the settings row after the model chip. Call right after draw_ff_input_message.
composer_footer_draw :: proc(dl: ^Draw_List, app: ^App_State, mode_r, comp_r: Rect, live: ^Store_Thread, is_home: bool, prov: Agent_Provider, th: ^Theme, mx, my: f32, blocked: bool) {
	if mode_r.w <= 0 {
		g_sched_ui.chip_r = {}
		g_sched_ui.chip_x_r = {}
		g_perm_ui.ctrl_r = {}
		return
	}
	row_th := skin_footer_theme(th, mode_r) // skin_blades.odin
	th := &row_th
	meter_t := is_home ? nil : live
	_, perm_lbl := perm_ui_label(app, live, prov)
	chip_full, chip_short, chip_armed, chip_ok := sched_chip_texts(app)
	meta_right := g_composer_footer.meta_right_x
	if meta_right <= mode_r.x + mode_r.w || meta_right > comp_r.x + comp_r.w {
		meta_right = comp_r.x + comp_r.w - 8
	}
	stash_r: Rect
	if sw := prompt_stash_footer_w(app); sw > 0 && meta_right - sw - FOOTER_GAP > mode_r.x + mode_r.w + PERM_CTRL_ICON_W + 16 {
		stash_r = Rect{meta_right - sw, mode_r.y, sw, mode_r.h}
		meta_right = stash_r.x - FOOTER_GAP
	}
	in_ := Footer_In{
		left        = mode_r.x + mode_r.w + FOOTER_GAP,
		right       = meta_right,
		y           = mode_r.y,
		h           = mode_r.h,
		meter_w     = ctx_meter_w(meter_t),
		perm_w      = perm_ui_control_w(perm_lbl),
		perm_icon_w = PERM_CTRL_ICON_W,
		chip_h      = 22,
	}
	if chip_ok {
		in_.chip_full_w = sched_chip_w(chip_full, chip_armed)
		in_.chip_short_w = sched_chip_w(chip_short, chip_armed)
		in_.chip_compact_w = chip_armed ? FOOTER_CHIP_COMPACT_W : SCHED_CHIP_COMPACT_OFF
	}
	out := composer_footer_layout(in_)
	bare_th := blades_panel_theme(th) // what has no button round it
	prompt_stash_footer_draw(dl, app, stash_r, &bare_th, mx, my, blocked)
	draw_context_meter(dl, out.meter, meter_t, &bare_th, mx, my, blocked)
	perm_ui_draw_control(dl, app, out.perm, out.perm_mode == .Icon, live, prov, th, mx, my, blocked)
	sched_draw_chip(dl, out.chip, out.chip_mode == .Full ? chip_full : chip_short, chip_full, out.chip_mode, chip_armed, &bare_th, mx, my, blocked)
}
