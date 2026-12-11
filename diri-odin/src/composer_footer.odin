package diri

// The composer's bottom row: [+] [model ▾] [meter] [permissions ▾] ......... [schedule chip ✕] [mic] [send].
//
// Every item gets its own measured slot, so none is ever drawn over another. The model pill and
// the right-hand controls (mic, Queue/Steer, send) are placed by draw_ff_input_message; the
// items between them share the span that is left, and give way in this order when it runs short:
//   1. the schedule chip drops "· next …", then ellipsizes down to its minimum width;
//   2. the permission control shrinks to its mode's icon;
//   3. the context meter goes;
//   4. the chip shrinks to its clock and ✕ (the tooltip says the rest);
//   5. the permission control goes. The chip never does: it is what says Return schedules
//      instead of sending, and its ✕ is the way out.
// The model label only ellipsizes when even the permission icon and the compact chip wouldn't fit
// beside it (composer_model_pill_w).

FOOTER_GAP      :: f32(6)
FOOTER_CHIP_MIN :: f32(104)
FOOTER_CHIP_COMPACT_W :: f32(52)

Composer_Footer_State :: struct {
	right_x: f32, // left edge of the right-hand controls, from the last draw_ff_input_message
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
	chip_full_w:  f32, // 0 = no chip
	chip_short_w: f32,
	chip_h:       f32,
}

Footer_Out :: struct {
	meter, perm, chip: Rect,
	perm_mode:         Footer_Perm,
	chip_mode:         Footer_Chip,
}

// Width of the model pill: its label in full unless that would leave no room for the
// permission icon and the compact schedule chip between it and the right-hand controls.
composer_model_pill_w :: proc(label_w, comp_w, btn_h: f32, right_extra: f32 = 0) -> f32 {
	want := max(96.0, label_w + 52.0)
	left := 12 + btn_h + 4                      // "+" button
	right := 12 + btn_h + 6 + btn_h + right_extra // send, mic, Queue/Steer
	room := comp_w - left - right - FOOTER_GAP * 3 - PERM_CTRL_ICON_W - FOOTER_CHIP_COMPACT_W - 2
	return max(min(want, room), 56.0)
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
		m_r, p_r, c_r: Rect
		if meter {
			m_r = Rect{x, in_.y, in_.meter_w, in_.h}
			x += in_.meter_w + FOOTER_GAP
		}
		if perm != .Hidden {
			pw := perm == .Full ? in_.perm_w : in_.perm_icon_w
			p_r = Rect{x, in_.y, pw, in_.h}
			x += pw + FOOTER_GAP
		}
		// x is the next free x; everything must end a gap before the right-hand controls.
		limit := in_.right - FOOTER_GAP
		if (meter || perm != .Hidden) && x - FOOTER_GAP > limit do continue
		room := limit - x
		cw: f32
		switch chip {
		case .Hidden:
		case .Full:  cw = in_.chip_full_w
		case .Short: cw = in_.chip_short_w
		case .Fit:   cw = min(in_.chip_short_w, room)
		case .Compact: cw = FOOTER_CHIP_COMPACT_W
		}
		if chip != .Hidden {
			if cw > room || (chip == .Fit && cw < min(FOOTER_CHIP_MIN, in_.chip_short_w)) do continue
			c_r = Rect{in_.right - FOOTER_GAP - cw, in_.y + (in_.h - in_.chip_h) * 0.5, cw, in_.chip_h}
		}
		out = Footer_Out{meter = m_r, perm = p_r, chip = c_r, perm_mode = perm, chip_mode = chip}
		return
	}
	return
}

// Draws the items between the model pill and the right-hand controls. Call right after
// draw_ff_input_message.
composer_footer_draw :: proc(dl: ^Draw_List, app: ^App_State, mode_r, comp_r: Rect, live: ^Store_Thread, is_home: bool, prov: Agent_Provider, th: ^Theme, mx, my: f32, blocked: bool) {
	if mode_r.w <= 0 {
		g_sched_ui.chip_r = {}
		g_sched_ui.chip_x_r = {}
		g_perm_ui.ctrl_r = {}
		return
	}
	meter_t := is_home ? nil : live
	_, perm_lbl := perm_ui_label(app, live, prov)
	chip_full, chip_short, chip_ok := sched_chip_texts(app)
	right := g_composer_footer.right_x
	if right <= 0 || right > comp_r.x + comp_r.w do right = comp_r.x + comp_r.w - 12
	in_ := Footer_In{
		left        = mode_r.x + mode_r.w + FOOTER_GAP,
		right       = right,
		y           = mode_r.y,
		h           = mode_r.h,
		meter_w     = ctx_meter_w(meter_t),
		perm_w      = perm_ui_control_w(perm_lbl),
		perm_icon_w = PERM_CTRL_ICON_W,
		chip_h      = 26,
	}
	if chip_ok {
		in_.chip_full_w = sched_chip_w(chip_full)
		in_.chip_short_w = sched_chip_w(chip_short)
	}
	out := composer_footer_layout(in_)
	draw_context_meter(dl, out.meter, meter_t, th)
	perm_ui_draw_control(dl, app, out.perm, out.perm_mode == .Icon, live, prov, th, mx, my, blocked)
	sched_draw_chip(dl, out.chip, out.chip_mode == .Full ? chip_full : chip_short, out.chip_mode == .Compact, th, mx, my, blocked)
}
