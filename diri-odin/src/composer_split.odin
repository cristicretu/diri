package diri

// The composer's shape: a box for writing and, under it, a quiet row of settings and tools.
//
//   ┌──────────────────────────────────────────────────┐
//   │  draft text …                                [■] │  ← box (comp_r.h - COMPOSER_META_TOTAL)
//   └──────────────────────────────────────────────────┘
//    ✦ Model ▾   Permissions ▾   [schedule]  ── 18% + 🎤 ← meta row
//
// The box is one line tall when empty and grows a line at a time (up to COMPOSER_MAX_TEXT_H, then
// it scrolls). Its height follows a spring so a wrap or a send doesn't jump the chat; the draft is
// laid out at the height it is heading for, so lines slide with the box instead of scrolling.

COMPOSER_RADIUS       :: f32(18)
COMPOSER_PAD          :: f32(8)  // box edge to its buttons
COMPOSER_TEXT_PAD_L   :: f32(16) // clean left inset for the draft inside the box
COMPOSER_META_GAP     :: f32(6)
COMPOSER_META_H       :: f32(24)
COMPOSER_META_TOTAL   :: COMPOSER_META_GAP + COMPOSER_META_H
COMPOSER_META_BTN_GAP :: f32(4)  // gap between "+" and mic on the meta row
COMPOSER_TEXT_GAP     :: f32(6)  // text to the right-hand buttons
COMPOSER_KEY_GAP      :: f32(18) // the same to a keycap skin's Send, whose cell reaches further than its cap
COMPOSER_HEIGHT_DUR   :: f32(0.22)

composer_btn_h :: proc(tier: Size_Tier) -> f32 {return tier == .Compact ? 28.0 : 32.0}

// Box height for `lines` lines of draft (already clamped to COMPOSER_MAX_TEXT_H by the caller).
composer_box_h :: proc(text_h: f32, btn_h: f32) -> f32 {
	min_h := btn_h + COMPOSER_PAD * 2
	return max(min_h, text_h + (min_h - COMPOSER_LINE_H))
}

Composer_Geom :: struct {
	box:    Rect, // the bordered box
	meta:   Rect, // the settings row under it
	attach: Rect,
	send:   Rect,
	model:  Rect,
	model_room: f32, // the most its text may take
	by:     f32, // top of the box's button row
	btn_h:  f32,
}

// One layout for drawing and hit-testing. `r` is the whole composer block (box + meta row).
composer_geom :: proc(r: Rect, tier: Size_Tier, model_label_w: f32, sched_armed := false) -> (g: Composer_Geom) {
	g.btn_h = composer_btn_h(tier)
	g.box = Rect{r.x, r.y, r.w, max(g.btn_h + COMPOSER_PAD * 2, r.h - COMPOSER_META_TOTAL)}
	g.meta = Rect{r.x, g.box.y + g.box.h + COMPOSER_META_GAP, r.w, COMPOSER_META_H}
	g.by = g.box.y + g.box.h - COMPOSER_PAD - g.btn_h
	g.send = Rect{g.box.x + g.box.w - COMPOSER_PAD - g.btn_h, g.by, g.btn_h, g.btn_h}
	// Secondary actions (+ and mic) sit on the right of the meta row, centered under Send.
	mb := COMPOSER_META_H
	send_cx := g.send.x + g.btn_h * 0.5
	right_btn_x := send_cx - mb * 0.5
	voice_w: f32 = HAS_VOICE ? (mb + COMPOSER_META_BTN_GAP) : 0.0
	g.attach = Rect{right_btn_x - voice_w, g.meta.y, mb, mb}
	// The model's logo starts at the draft text's left edge.
	mx := r.x + COMPOSER_TEXT_PAD_L - (COMPOSER_CHIP_LOGO_X - MLN_LOGO * 0.5)
	meta_right := g.attach.x - FOOTER_GAP
	// Past it: the permission in a short word and the schedule's clock, with its ✕ once it is armed.
	max_model_w := max(72.0, min(r.w * 0.55, meta_right - mx - FOOTER_GAP * 3 - PERM_CTRL_ICON_W - (sched_armed ? FOOTER_CHIP_COMPACT_W : SCHED_CHIP_COMPACT_OFF)))
	g.model_room = max_model_w - COMPOSER_CHIP_LABEL_X - COMPOSER_CHIP_CHEV_W
	g.model = Rect{mx, g.meta.y, clamp(COMPOSER_CHIP_LABEL_X + model_label_w + COMPOSER_CHIP_CHEV_W, 72.0, max_model_w), COMPOSER_META_H}
	return
}

COMPOSER_CHIP_LOGO_X  :: f32(12) // model chip: logo centre from its left edge
COMPOSER_CHIP_LABEL_X :: f32(26) // model chip: label start from its left edge
COMPOSER_CHIP_CHEV_W  :: f32(5)  // model chip: room after the label

// Left edge of the draft, from the box's left edge.
composer_text_inset_l :: proc(btn_h: f32) -> f32 {
	_ = btn_h
	return COMPOSER_TEXT_PAD_L
}

// Room the right-hand button inside the box takes, from the box's right edge: Send, Stop, or
// Queue/Steer all share the one slot, so the draft's width never shifts when a turn starts or ends.
composer_text_inset_r :: proc(btn_h: f32) -> f32 {
	return COMPOSER_PAD + btn_h + composer_text_gap()
}

composer_text_gap :: proc() -> f32 {
	return skin_spec(g_app.skin).button_style == .Keycap ? COMPOSER_KEY_GAP : COMPOSER_TEXT_GAP
}

// Width the draft wraps at in a composer `col_w` wide: the box sizes itself with this, so it must
// match what draw_ff_multiline_input wraps at in the text rect it is given.
composer_text_w :: proc(col_w: f32) -> f32 {
	btn_h := composer_btn_h(g_app.size_tier)
	return composer_wrap_w(max(40.0, col_w - composer_text_inset_l(btn_h) - composer_text_inset_r(btn_h)))
}

// Width the draft wraps at inside a text rect `rect_w` wide, keeping room for the caret after the
// last glyph. Measuring, drawing and hit-testing the draft all wrap at this.
composer_wrap_w :: proc(rect_w: f32) -> f32 {return max(40.0, rect_w - 4.0)}

// ── Height spring ────────────────────────────────────────────────────────────

Composer_Height_Anim :: struct {
	sp:       Spring,
	key:      int, // which composer the spring is following: a switch snaps instead of animating
	live:     bool,
	target_h: f32, // the block height being headed for (drawing lays the draft out at it)
}

g_composer_h: Composer_Height_Anim
g_composer_h_motion: bool // tests: animate like the app (they snap by default)

// The height to lay the composer block out at this frame, heading for `target`. `key` names the
// composer on screen (chat, home, split pane); when it changes the box snaps to size, since that
// change came from switching chats, not from typing.
composer_shown_h :: proc(target: f32, key: int) -> f32 {
	a := &g_composer_h
	target := composer_dust_hold(target) // composer_dust.odin: until the front has crossed a deleted draft
	a.target_h = target
	snap := !a.live || a.key != key
	if !snap && target != a.sp.target {
		when ODIN_TEST { snap = !g_composer_h_motion } else { snap = diri_os_reduce_motion() }
	}
	if snap {
		a.sp = spring_init(target)
		a.key = key
		a.live = true
		return target
	}
	a.sp.target = target
	return a.sp.value
}

// Advances the spring once per frame; true while it is still moving.
composer_height_step :: proc(dt: f32) -> bool {
	if !g_composer_h.live do return false
	return spring_step(&g_composer_h.sp, dt, COMPOSER_HEIGHT_DUR, eps = SPRING_EPS_PX)
}

// The key for composer_shown_h: the agent on screen, or the home / a split draft.
composer_h_key :: proc(is_home: bool, active_agent: int, split_idx: int) -> int {
	if is_home do return -1 - max(0, split_idx + 1)
	return active_agent * 64 + max(0, split_idx + 1)
}
