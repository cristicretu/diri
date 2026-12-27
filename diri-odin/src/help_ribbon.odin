package diri

import "core:math"

// ── Settings › Help, the picture ─────────────────────────────────────────────
// diri.sh has one ribbon on its page: open a pane and the ribbon goes there and becomes that pane's
// picture (website/home.js). This is that ribbon. Its seven strands (welcome_ribbon.odin) are always
// the same seven; picking a topic sends every point of them from where it is now to its place in the
// new figure, so a pick in the middle of a move bends it instead of starting over.
//
// A figure is help_fig: where point f (0..1) of strand n is, at p (0..1) of the one thing the
// picture shows happening. It plays once and rests at p = 1, which reads on its own (and is all
// Reduce Motion shows). At rest nothing asks for frames.
//
// What the ribbon goes to or round (a window, an agent, a word) is drawn in the app's own ink:
// help_ink_back under the strands, help_ink_front over them.

HELP_GO   :: f32(0.95) // seconds from one figure to the next, the site's
HELP_P_AT :: f32(0.45) // when the figure's own movement starts
HELP_P_IN :: f32(1.5)  // and how long it takes
HELP_DRAW :: f32(1.1)  // the first figure is drawn in, strand by strand
HELP_INK_OUT :: f32(0.12)
HELP_INK_AT  :: f32(0.42) // the new ink waits for the strands to be nearly there
HELP_INK_IN  :: f32(0.30)

Help_Ribbon :: struct {
	id:      Help_Topic,
	t:       f32, // seconds since it was picked
	drawn:   bool, // the first figure has been drawn in: later ones come from `from`
	ready:   bool, // `now` holds a frame
	now:     [RIB_N][RIB_M + 1][2]f32, // relative to the stage
	from:    [RIB_N][RIB_M + 1][2]f32,
	wd, wd0: [RIB_N]f32,
	col:     [RIB_N]Color,
	col0:    [RIB_N]Color,
	was:     Help_Topic, // whose ink is leaving
	was_p:   f32,
	was_a:   f32,
}

// The stage a figure is laid out on. Sizes are for 200 points of height; z scales them.
@(private = "file")
Hs :: struct {
	r:      Rect,
	z:      f32,
	cx, cy: f32,
	l, e:   f32, // where strands come in and go out: the edges of the pane
	loc:    Locale,
	th:     ^Theme,
}

@(private = "file")
hs_make :: proc(r: Rect, bleed: f32, loc: Locale, th: ^Theme) -> Hs {
	return Hs{r = r, z = min(r.h / 200, r.w / 640), cx = r.x + r.w * 0.5, cy = r.y + r.h * 0.5, l = r.x - bleed, e = r.x + r.w + bleed, loc = loc, th = th}
}

@(private = "file")
hs_box :: proc(s: ^Hs, dx, dy, w, h: f32) -> Rect { // centred at an offset from the middle
	return Rect{s.cx + (dx - w * 0.5) * s.z, s.cy + (dy - h * 0.5) * s.z, w * s.z, h * s.z}
}

@(private = "file")
sm :: proc(x, a, b: f32) -> f32 {return wl_smooth((x - a) / (b - a))}

@(private = "file")
mx2 :: proc(a, b, k: f32) -> f32 {return a + (b - a) * k}

@(private = "file")
bez :: proc(a, b, c, d: [2]f32, t: f32) -> [2]f32 {
	u := 1 - t
	return a * (u * u * u) + b * (3 * u * u * t) + c * (3 * u * t * t) + d * (t * t * t)
}

@(private = "file")
round_at :: proc(r: Rect, q, rad, f: f32) -> [2]f32 {
	return rib_round(r.x - q, r.y - q, r.w + 2 * q, r.h + 2 * q, rad + q, f)
}

// ── Where things are, for the strands and the ink alike ──────────────────────

@(private = "file")
HELP_LANES := [3]f32{-64, 0, 64} // Split_Job
@(private = "file")
HELP_TILE_W :: f32(126)
@(private = "file")
HELP_TILE_H :: f32(62)

@(private = "file")
hs_tile :: proc(s: ^Hs, n: int) -> Rect { // Canvas: four over three
	gap := f32(20)
	top := n < 4
	count := f32(top ? 4 : 3)
	i := f32(top ? n : n - 4)
	dx := (i - (count - 1) * 0.5) * (HELP_TILE_W + gap)
	return hs_box(s, dx, (top ? -0.5 : 0.5) * (HELP_TILE_H + gap), HELP_TILE_W, HELP_TILE_H)
}

@(private = "file")
hs_pane :: proc(s: ^Hs, i: int) -> Rect { // Side_By_Side: a chat, and two beside it
	switch i {
	case 0: return hs_box(s, -112, 0, 208, 164)
	case 1: return hs_box(s, 112, -45, 208, 74)
	}
	return hs_box(s, 112, 45, 208, 74)
}

// The seven strands parted into two, three and two: which part a strand is in, and its place there.
@(private = "file")
HELP_PART := [RIB_N]int{0, 0, 1, 1, 1, 2, 2}
@(private = "file")
HELP_PART_O := [RIB_N]f32{-0.5, 0.5, -1, 0, 1, -0.5, 0.5}
@(private = "file")
HELP_TOOL := [RIB_N]int{0, 0, 1, 1, 2, 3, 3} // and into four, for the tools
@(private = "file")
HELP_TOOL_O := [RIB_N]f32{-0.5, 0.5, -0.5, 0.5, 0, -0.5, 0.5}

@(private = "file")
HELP_TOOL_Y := [4]f32{-66, -22, 22, 66}
@(private = "file")
HELP_AGENT_Y := [3]f32{-52, 0, 52}
@(private = "file")
HELP_SRC_Y := [3]f32{-58, 0, 58}

@(private = "file")
hs_chat_box :: proc(s: ^Hs) -> Rect {return hs_box(s, 0, 0, 316, 52)}
@(private = "file")
hs_card :: proc(s: ^Hs) -> Rect {return hs_box(s, 0, 0, 268, 104)}
@(private = "file")
hs_page :: proc(s: ^Hs) -> Rect {return hs_box(s, 0, 0, 340, 172)}
@(private = "file")
hs_page_btn :: proc(s: ^Hs) -> Rect {return hs_box(s, -58, 36, 96, 30)}
@(private = "file")
hs_app_btn :: proc(s: ^Hs) -> Rect {return hs_box(s, 96, 34, 96, 32)}
@(private = "file")
hs_here :: proc(s: ^Hs) -> Rect {return hs_box(s, -190, 0, 112, 72)}
@(private = "file")
hs_there :: proc(s: ^Hs) -> Rect {return hs_box(s, 150, 0, 112, 72)}
@(private = "file")
hs_phone :: proc(s: ^Hs) -> Rect {return hs_box(s, 0, 0, 62, 112)}
@(private = "file")
hs_day_y :: proc(s: ^Hs, n: int) -> f32 {return s.cy + (f32(n - 3) * 24 + 12) * s.z}
@(private = "file")
hs_rule_y :: proc(s: ^Hs, n: int) -> f32 {return s.cy + (f32(n - 3) * 27 + 12) * s.z}

// Where the pointer of Use_Apps is: a field first, then the button.
@(private = "file")
hs_pointer :: proc(s: ^Hs, p: f32) -> [2]f32 {
	b := hs_app_btn(s)
	a := [2]f32{s.cx - 70 * s.z, s.cy - 18 * s.z}
	k := sm(p, 0.3, 0.75)
	return a + ([2]f32{b.x + b.w * 0.58, b.y + b.h * 0.6} - a) * k
}

// ── The figures ──────────────────────────────────────────────────────────────

@(private = "file")
help_fig :: proc(s: ^Hs, id: Help_Topic, n: int, f, p: f32) -> [2]f32 {
	z := s.z
	o := f32(n - 3)
	band := o * 5.6 * z // the strands of a ribbon side by side
	along := mx2(s.l, s.e, f)
	switch id {
	case .Chat: // rings open out from the box you write in
		q := (8 + f32(n) * 8.4) * z * mx2(0.55, 1, sm(p, 0, 0.6))
		return round_at(hs_chat_box(s), q, 26 * z, f)

	case .Ask_Another: // three strands leave for the other agent
		x := mx2(s.l, s.cx + 176 * z, f)
		y := s.cy - 34 * z + band
		if n >= 4 do y = mx2(y, s.cy + 44 * z + (f32(n) - 5) * 5.6 * z, sm(f, 0.42, 0.74) * sm(p, 0, 0.7))
		return {x, y}

	case .Split_Job: // one comes in, three run, one goes out
		k := sm(f, 0.14, 0.3) * (1 - sm(f, 0.76, 0.92)) * sm(p, 0, 0.6)
		return {along, s.cy + 10 * z + mx2(band, (HELP_LANES[HELP_PART[n]] + HELP_PART_O[n] * 5.6) * z, k)}

	case .Permission: // it stops at the question, and goes on once allowed
		stop := s.cx - 60 * z
		return {mx2(s.l, mx2(stop, s.e, sm(p, 0.5, 1)), f), s.cy + band}

	case .Changes: // seven lines of a file, one taken out, one put in
		in_ := [RIB_N]f32{0, 20, 20, 20, 40, 20, 0}
		len_ := [RIB_N]f32{190, 268, 236, 300, 168, 214, 96}
		grow := n == 3 ? sm(p, 0.05, 0.6) : 1
		x := s.cx + (-196 + in_[n]) * z
		return {x + f * len_[n] * grow * z, s.cy + o * 25 * z}

	case .Undo: // out along the turn, round, and back to the message it began with
		R := (36 + o * 5.6) * z
		x2 := s.cx + 178 * z
		xb := s.cx - 96 * z
		a, c, b := x2 - s.l, math.PI * R, x2 - xb
		d := f * mx2(a, a + c + b, sm(p, 0, 0.8))
		if d <= a do return {s.l + d, s.cy + R}
		d -= a
		if d <= c do return {x2 + math.sin(d / R) * R, s.cy + math.cos(d / R) * R}
		return {x2 - (d - c), s.cy - R}

	case .Canvas: // one window becomes all of them
		k := sm(p, 0.05, 0.65)
		q := -f32(n) * 5 * z
		big := hs_box(s, 0, 0, 340, 176)
		big = Rect{big.x - q, big.y - q, big.w + 2 * q, big.h + 2 * q}
		t := hs_tile(s, n)
		return rib_round(mx2(big.x, t.x, k), mx2(big.y, t.y, k), mx2(big.w, t.w, k), mx2(big.h, t.h, k), 14 * z, f)

	case .Side_By_Side: // the same window, parted
		k := sm(p, 0.05, 0.6)
		pane := n < 3 ? 0 : n < 5 ? 1 : 2
		at := f32(n < 3 ? n : n < 5 ? n - 3 : n - 5)
		t := hs_pane(s, pane)
		b := hs_box(s, 0, 0, 432, 164)
		q0, q1 := f32(n) * 5 * z, at * 5 * z
		q := mx2(q0, q1, k)
		return rib_round(mx2(b.x, t.x, k) + q, mx2(b.y, t.y, k) + q, mx2(b.w, t.w, k) - 2 * q, mx2(b.h, t.h, k) - 2 * q, 16 * z - q * 0.6, f)

	case .Ring: // it bulges toward the pick
		ang := f * math.TAU
		d := ang - help_ring_pick(p)
		d -= math.TAU * math.floor(d / math.TAU + 0.5)
		R := (76 + o * 3.4 + 9 * math.exp(-d * d * 7) * sm(p, 0, 0.3)) * z
		return {s.cx + math.sin(ang) * R, s.cy - math.cos(ang) * R}

	case .Terminal: // the prompt
		tip := [2]f32{s.cx + (-150 + f32(n) * 12) * z, s.cy}
		k := abs(f * 2 - 1)
		return {tip[0] - k * 34 * z, tip[1] + (f * 2 - 1) * 42 * z}

	case .Notes: // ruled paper
		return {s.cx + mx2(-176, 176, f) * z, hs_rule_y(s, n)}

	case .Mark_Up: // a loop drawn round the thing to change
		b := hs_page_btn(s)
		c := [2]f32{b.x + b.w * 0.5, b.y + b.h * 0.5}
		rx, ry := b.w * 0.5 + (26 + o * 3.4) * z, b.h * 0.5 + (19 + o * 3.4) * z
		u := f * mx2(0.3, 1, sm(p, 0, 0.75))
		IN :: f32(0.34)
		if u < IN {
			at := [2]f32{c[0] + rx, c[1]}
			return bez({s.e, s.cy + 8 * z + band}, {s.e - 90 * z, s.cy - 40 * z + band}, {at[0] + (20 - o * 2) * z, at[1] - 64 * z}, at, u / IN)
		}
		g := (u - IN) / (1 - IN) * math.TAU * 1.04
		return {c[0] + math.cos(g) * rx, c[1] + math.sin(g) * ry}

	case .Schedule: // a line a day, with a loop at nine on the days it runs
		x0, x1 := s.cx - 150 * z, s.cx + 250 * z
		y := hs_day_y(s, n)
		if n > 4 do return {mx2(x0, x1, f), y}
		AT, SP :: f32(0.375), f32(0.03)
		if f < 0.3 do return {mx2(x0, x1, f / 0.3 * (AT - SP)), y}
		if f > 0.7 do return {mx2(x0, x1, mx2(AT + SP, 1, (f - 0.7) / 0.3)), y}
		k := (f - 0.3) / 0.4
		g := k * math.TAU
		R := 8.6 * z * sm(p, f32(n) * 0.09, 0.45 + f32(n) * 0.09)
		return {mx2(x0, x1, AT - SP + 2 * SP * k) + math.sin(g) * R * 1.25, y - (1 - math.cos(g)) * R}

	case .Events: // three things can start it
		u := f * mx2(0.4, 1, sm(p, 0, 0.7))
		y0 := (HELP_SRC_Y[HELP_PART[n]] + HELP_PART_O[n] * 5.6) * z
		return {mx2(s.cx - 108 * z, s.cx + 150 * z, u), s.cy + mx2(y0, band, sm(u, 0.08, 0.6))}

	case .Computer: // over to the other one, and round it
		a, b := hs_here(s), hs_there(s)
		q := (9 + f32(n) * 5.6) * z
		foot := [2]f32{b.x + b.w * 0.5, b.y + b.h + q}
		u := f * mx2(0.34, 1, sm(p, 0, 0.8))
		IN :: f32(0.36)
		if u < IN {
			st := [2]f32{a.x + a.w + 8 * z, s.cy + band}
			return bez(st, {st[0] + 90 * z, st[1]}, {foot[0] - 150 * z, foot[1]}, foot, u / IN)
		}
		return round_at(b, q, 12 * z, 1 - (u - IN) / (1 - IN) * 0.8) // short of its own way in

	case .Use_Apps: // where the agent's pointer has been
		at := hs_pointer(s, clamp(p - f32(6 - n) * 0.02, 0, 1))
		tip := [2]f32{at[0] + 5 * z, at[1] + 9 * z}
		y0 := s.cy + 62 * z + band
		return bez({s.l, y0}, {s.cx - 150 * z, y0}, {tip[0] - (70 - o * 6) * z, tip[1] + (52 + o * 6) * z}, tip, f)

	case .Tools: // every tool, one plug, every agent
		tight := sm(p, 0, 0.6)
		y := mx2((HELP_TOOL_Y[HELP_TOOL[n]] + HELP_TOOL_O[n] * 5.6) * z, band, sm(f, 0.06, 0.44) * tight)
		if tight > 0 do y = mx2(y, (HELP_AGENT_Y[HELP_PART[n]] + HELP_PART_O[n] * 5.6) * z, sm(f, 0.56, 0.94))
		return {mx2(s.cx - 150 * z, s.cx + 150 * z, f), s.cy + y}

	case .Phone: // rings, as from something that rings
		q := (7 + f32(n) * 5.6) * z * mx2(0.5, 1, sm(p, 0, 0.6))
		return round_at(hs_phone(s), q, 13 * z, f)
	}
	return {}
}

// Which way the ring points: from the top to the third place round.
@(private = "file")
help_ring_pick :: proc(p: f32) -> f32 {return math.TAU / 6 * 2 * sm(p, 0.35, 0.8)}

@(private = "file")
help_fig_width :: proc(s: ^Hs, id: Help_Topic, n: int) -> f32 {
	#partial switch id {
	case .Chat, .Phone:         return mx2(3.8, 1.3, f32(n) / (RIB_N - 1)) * s.z
	case .Changes:              return 7 * s.z
	case .Canvas:               return 2.2 * s.z
	case .Side_By_Side:         return 2.4 * s.z
	case .Ring, .Mark_Up:       return 2.4 * s.z
	case .Terminal:             return 5.4 * s.z
	case .Notes:                return 1.6 * s.z
	case .Schedule:             return 3 * s.z
	}
	return 3.6 * s.z
}

@(private = "file")
help_fig_color :: proc(s: ^Hs, id: Help_Topic, n: int) -> Color {
	th := s.th
	quiet := mix_rgb(surface_color(th, th.dark ? 2 : 3), th.text_muted, 0.45, 1)
	#partial switch id {
	case .Changes: // the one place where the colors mean something else
		if n == 2 do return sbg_failed_color(th)
		if n == 3 do return th.status_active
		return quiet
	case .Schedule:
		if n > 4 do return quiet
	}
	return RIB_EMBER[n]
}

// ── Ink ──────────────────────────────────────────────────────────────────────

@(private = "file")
L :: proc(s: ^Hs, en, es, zh, ja, ko: string) -> string {
	switch s.loc {
	case .EN: return en
	case .ES: return es
	case .ZH: return zh
	case .JA: return ja
	case .KO: return ko
	}
	return en
}

@(private = "file")
ha :: proc(c: Color, a: f32) -> Color {return Color{c[0], c[1], c[2], c[3] * clamp(a, 0, 1)}}

@(private = "file")
g_ink_pt: f32 = 13 // the labels', scaled down on a small stage

@(private = "file")
ink_scale :: proc(s: ^Hs) -> f32 {return clamp(s.z, 0.62, 1)}

@(private = "file")
ink_w :: proc(text: string) -> f32 {return measure_text(text, g_ink_pt)}

@(private = "file")
ink_fit_pt :: proc(text: string, max_w: f32, style: Font_Style = .Regular, base: f32 = 13) -> f32 {
	actual := base * g_ink_pt / 13
	w := measure_text(text, actual, style)
	if max_w <= 0 || w <= max_w do return base
	return max(base * (max_w / w), 6 * 13 / max(g_ink_pt, 1))
}

@(private = "file")
ink_text :: proc(dl: ^Draw_List, text: string, x, cy: f32, c: Color, style: Font_Style = .Regular, pt: f32 = 0) {
	pt := pt > 0 ? pt * g_ink_pt / 13 : g_ink_pt
	draw_text(dl, text, x, cy + pt * 0.35, pt, c, style)
}

@(private = "file")
ink_center :: proc(dl: ^Draw_List, text: string, cx, cy: f32, c: Color, style: Font_Style = .Regular, pt: f32 = 0) {
	ink_text(dl, text, cx - measure_text(text, pt > 0 ? pt * g_ink_pt / 13 : g_ink_pt, style) * 0.5, cy, c, style, pt)
}

@(private = "file")
ink_logo :: proc(dl: ^Draw_List, s: ^Hs, logo: Logo_Kind, name: string, x, cy, a: f32, max_w: f32 = 0) { // logo, then its name
	sc := ink_scale(s)
	ls := 15 * sc
	gap := ls + 8 * sc
	pt := max_w > 0 ? ink_fit_pt(name, max(24, max_w - gap)) : 13
	draw_agent_logo(dl, logo, x + ls * 0.5 + 0.5 * sc, cy, ls, ha(agent_logo_tint(logo, s.th), a))
	ink_text(dl, name, x + gap, cy, ha(s.th.text, a), pt = pt)
}

@(private = "file")
ink_logo_left :: proc(dl: ^Draw_List, s: ^Hs, logo: Logo_Kind, name: string, x, cy, a: f32, max_w: f32 = 0) { // ending at x
	sc := ink_scale(s)
	gap := 23 * sc
	pt := max_w > 0 ? ink_fit_pt(name, max(24, max_w - gap)) : 13
	w := measure_text(name, pt * g_ink_pt / 13) + gap
	ink_logo(dl, s, logo, name, x - w, cy, a, max_w)
}

// A window or a card of the app's: its own surface and hairline.
@(private = "file")
ink_card :: proc(dl: ^Draw_List, s: ^Hs, r: Rect, rad, a: f32) {
	th := s.th
	draw_rect(dl, r, ha(surface_color(th, th.dark ? 3 : 4), a), rad, ha(th.border_strong, a), 1)
}

@(private = "file")
ink_button :: proc(dl: ^Draw_List, s: ^Hs, r: Rect, label: string, primary: bool, a: f32) {
	th := s.th
	draw_rect(dl, r, ha(primary ? th.primary_bg : th.hover_fill, a), r.h * 0.5)
	pt := ink_fit_pt(label, max(16, r.w - 8 * ink_scale(s)))
	ink_center(dl, label, r.x + r.w * 0.5, r.y + r.h * 0.5, ha(primary ? th.primary_fg : th.text, a), pt = pt)
}

@(private = "file")
ink_bar :: proc(dl: ^Draw_List, s: ^Hs, x, y, w, a: f32) { // a line of somebody's page
	draw_rect(dl, Rect{x, y, w, 5 * s.z}, ha(s.th.text_muted, a * 0.32), 2.5 * s.z)
}

@(private = "file")
ink_pointer :: proc(dl: ^Draw_List, tip: [2]f32, size, rim: f32, c: Color) { // an arrow, filled, and its tail
	ax := [2]f32{0.42, 0.907} // which way it lies
	draw_line_piece(dl, tip - ax * rim * 1.8, tip + ax * (size + rim), 0, size * 0.86 + rim * 2.6, 0, 0, 0, c)
	draw_line_piece(dl, tip + ax * size * 0.8, tip + ax * (size * 1.42 + rim), size * 0.24 + rim * 2, size * 0.24 + rim * 2, 0, 0, 0, c)
}

@(private = "file")
ink_typed :: proc(text: string, k: f32) -> string { // the first part of it, whole letters only
	n := 0
	for _ in text do n += 1
	want := int(math.round(clamp(k, 0, 1) * f32(n)))
	i := 0
	for _, at in text {
		if i == want do return text[:at]
		i += 1
	}
	return text
}

@(private = "file")
help_ink_back :: proc(dl: ^Draw_List, s: ^Hs, id: Help_Topic, p, a: f32) {
	th, z := s.th, s.z
	#partial switch id {
	case .Mark_Up:
		r := hs_page(s)
		ink_card(dl, s, r, 14 * z, a)
		ink_text(dl, "localhost:3000", r.x + 20 * z, r.y + 20 * z, ha(th.text_muted, a), .Regular, 12)
		ink_bar(dl, s, r.x + 20 * z, r.y + 44 * z, 150 * z, a * 1.6)
		ink_bar(dl, s, r.x + 20 * z, r.y + 60 * z, 210 * z, a)
		ink_button(dl, s, hs_page_btn(s), L(s, "Pay now", "Pagar", "付款", "支払う", "결제"), true, a)
	case .Use_Apps:
		r := hs_box(s, 0, 0, 340, 172)
		ink_card(dl, s, r, 14 * z, a)
		for i in 0 ..< 3 do draw_rect(dl, Rect{r.x + (18 + f32(i) * 14) * z, r.y + 16 * z, 8 * z, 8 * z}, ha(th.text_muted, a * 0.4), 4 * z)
		field := hs_box(s, -40, -22, 212, 30)
		draw_rect(dl, field, Color{}, 8 * z, ha(th.border_strong, a), 1)
		word := ink_typed(L(s, "Invoice 214", "Factura 214", "发票 214", "請求書 214", "청구서 214"), sm(p, 0, 0.3))
		ink_text(dl, word, field.x + 12 * z, field.y + field.h * 0.5, ha(th.text, a), pt = ink_fit_pt(word, max(24, field.w - 20 * z)))
		ink_button(dl, s, hs_app_btn(s), L(s, "Send", "Enviar", "发送", "送信", "보내기"), p > 0.75, a)
	}
}

@(private = "file")
help_ink_front :: proc(dl: ^Draw_List, s: ^Hs, id: Help_Topic, p, a: f32) {
	th, z := s.th, s.z
	sc := ink_scale(s)
	switch id {
	case .Chat:
		r := hs_chat_box(s)
		ink_card(dl, s, r, 26 * z, a)
		d := 32 * z
		b := Rect{r.x + r.w - d - 10 * z, r.y + (r.h - d) * 0.5, d, d}
		ask := L(s, "Fix the login test", "Arregla la prueba de inicio", "修复登录测试", "ログインのテストを直す", "로그인 테스트 고치기")
		pt := ink_fit_pt(ask, max(40, b.x - (r.x + 22 * z) - 8 * z), .Regular, 14)
		ink_text(dl, ink_typed(ask, sm(p, 0.1, 0.9)), r.x + 22 * z, r.y + r.h * 0.5, ha(th.text, a), .Regular, pt)
		draw_rect(dl, b, ha(th.primary_bg, a), d * 0.5)
		draw_arrow_up_icon(dl, b.x + d * 0.5, b.y + d * 0.5, ha(th.primary_fg, a))

	case .Ask_Another:
		x := s.cx + 190 * z
		rw := max(40, s.r.x + s.r.w - x)
		ink_logo(dl, s, .Claude, "Claude", x, s.cy - 34 * z, a, rw)
		ink_logo(dl, s, .Codex, "Codex", x, s.cy + 44 * z, a * sm(p, 0.5, 0.75), rw)
		ink_center(dl, "@Codex", mx2(s.l, s.cx + 176 * z, 0.42), s.cy - 72 * z, ha(th.text, a), .Medium)

	case .Split_Job:
		jobs := [3]string{L(s, "Fix the bug", "Arreglar el error", "修复错误", "バグを直す", "버그 고치기"), L(s, "Write the tests", "Escribir las pruebas", "编写测试", "テストを書く", "테스트 쓰기"), L(s, "Update the docs", "Actualizar la guía", "更新文档", "ドキュメントを更新", "문서 업데이트")}
		logos := [3]Logo_Kind{.Claude, .Codex, .Gemini}
		k := a * sm(p, 0.35, 0.6)
		jx := mx2(s.l, s.e, 0.34)
		for j, i in jobs do ink_logo(dl, s, logos[i], j, jx, s.cy + (HELP_LANES[i] - 14) * z - 4 * sc, k, max(40, s.r.x + s.r.w - jx))

	case .Permission:
		r := hs_card(s)
		ink_card(dl, s, r, 18 * z, a)
		title := L(s, "Run a command", "Ejecutar un comando", "运行命令", "コマンドを実行", "명령 실행")
		cmd := "npm run deploy"
		max_cw := max(40, r.w - 36 * z)
		ink_text(dl, title, r.x + 20 * z, r.y + 24 * z, ha(th.text_muted, a), .Regular, ink_fit_pt(title, max_cw, .Regular, 12))
		ink_text(dl, cmd, r.x + 20 * z, r.y + 44 * z, ha(th.text, a), .Mono, ink_fit_pt(cmd, max_cw, .Mono, 13))
		press := sm(p, 0.36, 0.44) * (1 - sm(p, 0.5, 0.6))
		yes := Rect{r.x + 18 * z, r.y + r.h - 40 * z, 116 * z, 28 * z}
		no := Rect{yes.x + yes.w + 8 * z, yes.y, 84 * z, yes.h}
		ink_button(dl, s, rect_scale_center(yes, 1 - 0.05 * press), L(s, "Allow once", "Permitir", "允许一次", "一度だけ許可", "한 번 허용"), true, a)
		ink_button(dl, s, no, L(s, "Deny", "Rechazar", "拒绝", "拒否", "거부"), false, a)

	case .Changes:
		x := s.cx - 214 * z
		ink_center(dl, "−", x, s.cy - 25 * z, ha(sbg_failed_color(th), a), .Medium, 15)
		ink_center(dl, "+", x, s.cy, ha(th.status_active, a), .Medium, 15)
		k := sm(p, 0.6, 0.85)
		note := L(s, "Use the shared helper", "Usa la función común", "使用公共函数", "共通の関数を使って", "공용 함수를 써 줘")
		ph := 30 * sc
		pad := 14 * sc
		px := s.cx + 142 * z
		pt := ink_fit_pt(note, max(40, s.r.x + s.r.w - px - pad * 2))
		nw := measure_text(note, pt * g_ink_pt / 13)
		r := Rect{px, s.cy - ph * 0.5, nw + pad * 2, ph}
		ink_card(dl, s, r, ph * 0.5, a * k)
		ink_text(dl, note, r.x + pad, s.cy, ha(th.text, a * k), pt = pt)

	case .Undo:
		msg := L(s, "Try a bigger header", "Prueba un título mayor", "试试更大的标题", "見出しを大きくして", "제목을 더 크게 해 줘")
		ph := 32 * sc
		pad := 14 * sc
		rx := s.cx - 108 * z
		pt := ink_fit_pt(msg, max(40, rx - s.r.x - pad * 2))
		w := measure_text(msg, pt * g_ink_pt / 13) + pad * 2
		draw_rect(dl, Rect{rx - w, s.cy - 36 * z - ph * 0.5, w, ph}, ha(th.active_fill, a), ph * 0.5)
		ink_text(dl, msg, rx - w + pad, s.cy - 36 * z, ha(th.text, a), pt = pt)

	case .Canvas:
		names := [RIB_N]string {
			L(s, "Fix login", "Arreglar login", "修复登录", "ログイン修正", "로그인 수정"), L(s, "Checkout", "Pago", "结账", "購入画面", "결제 화면"), L(s, "Dev server", "Servidor", "开发服务器", "開発サーバー", "개발 서버"), L(s, "To do", "Pendiente", "待办", "やること", "할 일"),
			L(s, "Auth tests", "Pruebas", "认证测试", "認証テスト", "인증 테스트"), L(s, "Docs", "Guía", "文档", "ドキュメント", "문서"), "API",
		}
		logos := [RIB_N]Logo_Kind{.Claude, .Codex, .None, .None, .Codex, .Gemini, .Claude}
		icons := [RIB_N]UI_Icon{.Folder, .Folder, .Terminal_Square, .File_06, .Folder, .Folder, .Folder}
		k := a * sm(p, 0.5, 0.8)
		ic := 14 * sc
		gap := ic + 7 * sc
		for name, n in names {
			r := hs_tile(s, n)
			x, y := r.x + 14 * z, r.y + r.h * 0.5
			if logos[n] != .None {
				draw_agent_logo(dl, logos[n], x + ic * 0.5, y, ic, ha(agent_logo_tint(logos[n], th), k))
			} else {
				draw_ui_icon(dl, icons[n], x + ic * 0.5, y, ic, ha(th.text_secondary, k))
			}
			draw_text_ellipsized(dl, name, x + gap, r, max(0, r.w - gap - 24 * z), max(7, g_ink_pt - 0.5), ha(th.text, k))
		}

	case .Side_By_Side:
		names := [3]string{L(s, "Chat", "Chat", "对话", "チャット", "채팅"), L(s, "Terminal", "Terminal", "终端", "ターミナル", "터미널"), L(s, "Note", "Nota", "笔记", "メモ", "메모")}
		icons := [3]UI_Icon{.Message_Chat_Circle, .Terminal_Square, .File_06}
		k := a * sm(p, 0.4, 0.7)
		ic := 14 * sc
		gap := ic + 8 * sc
		for name, i in names {
			r := hs_pane(s, i)
			pt := ink_fit_pt(name, max(24, r.w - gap - 16 * z))
			w := measure_text(name, pt * g_ink_pt / 13) + gap
			x, y := r.x + (r.w - w) * 0.5, r.y + r.h * 0.5
			draw_ui_icon(dl, icons[i], x + ic * 0.5, y, ic, ha(th.text_secondary, k))
			ink_text(dl, name, x + gap, y, ha(th.text, k), pt = pt)
		}

	case .Ring:
		names := [6]string{L(s, "Chat", "Chat", "对话", "チャット", "채팅"), "Claude", L(s, "Terminal", "Terminal", "终端", "ターミナル", "터미널"), L(s, "Note", "Nota", "笔记", "メモ", "메모"), "Codex", "Gemini"}
		logos := [6]Logo_Kind{.None, .Claude, .None, .None, .Codex, .Gemini}
		icons := [6]UI_Icon{.Message_Chat_Circle, .Folder, .Terminal_Square, .File_06, .Folder, .Folder}
		at := help_ring_pick(p)
		pick := int(math.round(at / (math.TAU / 6))) % 6
		ic := 16 * sc
		for i in 0 ..< 6 {
			g := f32(i) * math.TAU / 6
			x, y := s.cx + math.sin(g) * 48 * z, s.cy - math.cos(g) * 48 * z
			k := a * (i == pick ? 1 : 0.6)
			if logos[i] != .None do draw_agent_logo(dl, logos[i], x, y, ic, ha(agent_logo_tint(logos[i], th), k))
			else do draw_ui_icon(dl, icons[i], x, y, ic, ha(th.text, k))
		}
		ink_center(dl, names[pick], s.cx, s.cy, ha(th.text, a), .Medium, ink_fit_pt(names[pick], max(24, 62 * z), .Medium, 12))

	case .Terminal:
		x := s.cx - 48 * z
		ink_text(dl, ink_typed("npm test", sm(p, 0, 0.55)), x, s.cy - 14 * z, ha(th.text, a), .Mono, 20)
		ink_text(dl, L(s, "14 passed", "14 correctas", "14 项通过", "14 件成功", "14개 통과"), x, s.cy + 18 * z, ha(th.text_secondary, a * sm(p, 0.75, 0.9)), .Mono, 14)

	case .Notes:
		x := s.cx - 172 * z
		up := 13 * z
		max_w := max(40, s.cx + 150 * z - x)
		hdr := L(s, "Before we ship", "Antes de publicar", "发布之前", "公開する前に", "배포하기 전에")
		ink_text(dl, hdr, x, hs_rule_y(s, 1) - up, ha(th.text, a), .Medium, ink_fit_pt(hdr, max_w, .Medium, 14))
		items := [3]string{L(s, "Fix the login test", "Arreglar la prueba", "修复登录测试", "ログインのテストを直す", "로그인 테스트 고치기"), L(s, "Update the docs", "Actualizar la guía", "更新文档", "ドキュメントを更新", "문서 업데이트"), L(s, "Try it on Windows", "Probarlo en Windows", "在 Windows 上试用", "Windows で試す", "Windows에서 써 보기")}
		cb := 14 * sc
		gap := cb + 9 * sc
		for it, i in items {
			k := a * (i == 2 ? sm(p, 0.6, 0.85) : 1) // the agent's own line comes last
			y := hs_rule_y(s, i + 2) - up
			box := Rect{x, y - cb * 0.5, cb, cb}
			done := i == 0 && p > 0.4
			draw_rect(dl, box, done ? ha(th.primary_bg, k) : Color{}, 4 * sc, ha(done ? th.primary_bg : th.border_strong, k), 1)
			if done do draw_check_icon(dl, x + cb * 0.5, y, ha(th.primary_fg, k))
			ink_text(dl, it, x + gap, y, ha(done ? th.text_muted : th.text, k), pt = ink_fit_pt(it, max(40, max_w - gap)))
			if i == 2 do draw_agent_logo(dl, .Claude, s.cx + 164 * z, y, 14 * sc, ha(agent_logo_tint(.Claude, th), k))
		}

	case .Mark_Up:

	case .Schedule:
		days := [Locale][RIB_N]string {
			.EN = {"Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"},
			.ES = {"Lunes", "Martes", "Miércoles", "Jueves", "Viernes", "Sábado", "Domingo"},
			.ZH = {"星期一", "星期二", "星期三", "星期四", "星期五", "星期六", "星期日"},
			.JA = {"月曜日", "火曜日", "水曜日", "木曜日", "金曜日", "土曜日", "日曜日"},
			.KO = {"월요일", "화요일", "수요일", "목요일", "금요일", "토요일", "일요일"},
		}
		day_pt := f32(13)
		for n in 0 ..< RIB_N do day_pt = min(day_pt, ink_fit_pt(days[s.loc][n], 92 * z))
		for n in 0 ..< RIB_N do ink_text(dl, days[s.loc][n], s.cx - 250 * z, hs_day_y(s, n), ha(n > 4 ? th.text_muted : th.text, a), pt = day_pt)
		ink_center(dl, "9:00", mx2(s.cx - 150 * z, s.cx + 250 * z, 0.375), hs_day_y(s, 0) - 27 * z, ha(th.text, a * sm(p, 0.2, 0.45)), .Medium)

	case .Events:
		x := s.cx - 122 * z
		lw := max(40, x - s.r.x)
		ic := 14 * sc
		gap := 23 * sc
		if HAS_SLACK {
			ink_logo_left(dl, s, .Slack, "Slack", x, s.cy + HELP_SRC_Y[0] * z, a, lw)
		} else {
			name := L(s, "A webhook", "Un webhook", "Webhook", "Webhook", "웹훅")
			pt := ink_fit_pt(name, max(24, lw - gap))
			w := measure_text(name, pt * g_ink_pt / 13) + gap
			draw_ui_icon(dl, .Globe_02, x - w + 8 * sc, s.cy + HELP_SRC_Y[0] * z, ic, ha(th.text_secondary, a))
			ink_text(dl, name, x - w + gap, s.cy + HELP_SRC_Y[0] * z, ha(th.text, a), pt = pt)
		}
		ink_logo_left(dl, s, .GitHub, "GitHub", x, s.cy + HELP_SRC_Y[1] * z, a, lw)
		name := L(s, "A new file", "Un archivo", "新文件", "新しいファイル", "새 파일")
		pt := ink_fit_pt(name, max(24, lw - gap))
		w := measure_text(name, pt * g_ink_pt / 13) + gap
		draw_ui_icon(dl, .File_06, x - w + 8 * sc, s.cy + HELP_SRC_Y[2] * z, ic, ha(th.text_secondary, a))
		ink_text(dl, name, x - w + gap, s.cy + HELP_SRC_Y[2] * z, ha(th.text, a), pt = pt)
		rx := s.cx + 164 * z
		ink_logo(dl, s, .Claude, "Claude", rx, s.cy, a * sm(p, 0.55, 0.8), max(40, s.r.x + s.r.w - rx))

	case .Computer:
		here, there := hs_here(s), hs_there(s)
		dim := 1 - 0.55 * sm(p, 0.55, 0.9) // this one goes to sleep
		draw_rect(dl, here, Color{}, 12 * z, ha(th.border_strong, a * dim), 1)
		ink_card(dl, s, there, 12 * z, a)
		me := ODIN_OS == .Darwin ? L(s, "This Mac", "Este Mac", "这台 Mac", "この Mac", "이 Mac") : L(s, "This one", "Este", "这台", "この PC", "이 컴퓨터")
		it := L(s, "Your server", "Tu servidor", "你的服务器", "あなたのサーバー", "내 서버")
		pt := min(ink_fit_pt(me, there.w - 12 * sc), ink_fit_pt(it, there.w - 12 * sc)) // both fit in a small window
		ink_center(dl, me, here.x + here.w * 0.5, here.y + here.h * 0.5, ha(th.text, a * dim), pt = pt)
		ink_center(dl, it, there.x + there.w * 0.5, there.y + there.h * 0.5, ha(th.text, a), pt = pt)

	case .Use_Apps:
		at := hs_pointer(s, p)
		ink_pointer(dl, at, 15 * sc, 1.4 * sc, ha(surface_color(th, th.dark ? 0 : 7), a))
		ink_pointer(dl, at, 15 * sc, 0, ha(th.text, a))

	case .Tools:
		tools := [4]Logo_Kind{.GitHub, .Linear, .Slack, .Notion}
		names := [4]string{"GitHub", "Linear", "Slack", "Notion"}
		lx := s.cx - 164 * z
		lw := max(40, lx - s.r.x)
		for t, i in tools do ink_logo_left(dl, s, t, names[i], lx, s.cy + HELP_TOOL_Y[i] * z, a, lw)
		ags := [3]Logo_Kind{.Claude, .Codex, .Gemini}
		an := [3]string{"Claude", "Codex", "Gemini"}
		rx := s.cx + 164 * z
		rw := max(40, s.r.x + s.r.w - rx)
		for g, i in ags do ink_logo(dl, s, g, an[i], rx, s.cy + HELP_AGENT_Y[i] * z, a * sm(p, 0.3, 0.6), rw)

	case .Phone:
		r := hs_phone(s)
		ink_card(dl, s, r, 13 * z, a)
		for i in 0 ..< 3 {
			y := r.y + (20 + f32(i) * 17) * z
			on := i == 1
			draw_rect(dl, Rect{r.x + 9 * z, y - 1 * z, 6 * z, 6 * z}, ha(on ? th.status_waiting : th.text_muted, a * (on ? 1 : 0.4)), 3 * z)
			ink_bar(dl, s, r.x + 20 * z, y - 0.5 * z, (on ? 32 : 26) * z, a * (on ? 2 : 1))
		}
		b := Rect{r.x + 9 * z, r.y + r.h - 32 * z, r.w - 18 * z, 20 * z}
		draw_rect(dl, b, ha(th.primary_bg, a), b.h * 0.5)
		draw_check_icon(dl, b.x + b.w * 0.5, b.y + b.h * 0.5, ha(th.primary_fg, a))
	}
}

// ── The ribbon itself ────────────────────────────────────────────────────────

@(private = "file")
help_ribbon_p :: proc(rb: ^Help_Ribbon) -> f32 {return clamp((rb.t - HELP_P_AT) / HELP_P_IN, 0, 1)}

@(private = "file")
help_ink_alpha :: proc(rb: ^Help_Ribbon) -> f32 {return sm(rb.t, HELP_INK_AT, HELP_INK_AT + HELP_INK_IN)}

help_ribbon_resting :: proc(rb: ^Help_Ribbon) -> bool {
	return rb.t >= max(HELP_P_AT + HELP_P_IN, HELP_GO, HELP_DRAW)
}

// Straight to the still frame.
help_ribbon_rest :: proc(rb: ^Help_Ribbon) {
	rb.t = HELP_P_AT + HELP_P_IN + HELP_DRAW
	rb.drawn = true
	rb.was_a = 0
}

// Sends the ribbon to a topic's figure. The same topic again plays it once more.
help_ribbon_pick :: proc(rb: ^Help_Ribbon, id: Help_Topic) {
	if rb.ready {
		rb.from = rb.now // a line of its own: see swap_big.odin
		rb.wd0, rb.col0 = rb.wd, rb.col
		rb.was, rb.was_p, rb.was_a = rb.id, help_ribbon_p(rb), help_ink_alpha(rb)
		rb.drawn = true
	}
	rb.id = id
	rb.t = 0
}

// Draws it on `stage`, strands reaching `bleed` past its sides. True while it moves.
help_ribbon_draw :: proc(dl: ^Draw_List, rb: ^Help_Ribbon, stage: Rect, bleed: f32, loc: Locale, th: ^Theme, reduce: bool, dt: f32) -> (anim: bool) {
	if reduce do help_ribbon_rest(rb)
	else if !help_ribbon_resting(rb) do rb.t += clamp(dt, 0, 0.05)
	s := hs_make(stage, bleed, loc, th)
	g_ink_pt = 13 * ink_scale(&s)
	p := help_ribbon_p(rb)
	go := rb.drawn ? clamp(rb.t / HELP_GO, 0, 1) : 1
	leaving := rb.was_a * (1 - clamp(rb.t / HELP_INK_OUT, 0, 1))
	coming := help_ink_alpha(rb)

	if leaving > 0.01 do help_ink_back(dl, &s, rb.was, rb.was_p, leaving)
	if coming > 0.01 do help_ink_back(dl, &s, rb.id, p, coming)

	for n in 0 ..< RIB_N {
		k := wl_smooth(go)
		wd, col := help_fig_width(&s, rb.id, n), help_fig_color(&s, rb.id, n)
		if go < 1 {
			wd = mx2(rb.wd0[n], wd, k)
			col = mix_rgb(rb.col0[n], col, k, 1)
		}
		rb.wd[n], rb.col[n] = wd, col
		head := f32(1)
		if !rb.drawn do head = ease_out_cubic(clamp((rb.t - f32(n) * 0.035) / (HELP_DRAW - 0.22), 0, 1)) // the first one is written in
		org := [2]f32{stage.x, stage.y}
		pts: [RIB_M + 1][2]f32
		for i in 0 ..= RIB_M {
			f := f32(i) / RIB_M
			at := help_fig(&s, rb.id, n, f, p) - org
			if go < 1 { // the site's: along each strand, and one strand after another
				q := wl_smooth(go * 1.55 - f * 0.42 - f32(n) * 0.022)
				at = rb.from[n][i] + (at - rb.from[n][i]) * q
			}
			rb.now[n][i] = at
			pts[i] = at + org
		}
		rib_stroke(dl, pts[:], 0, head * RIB_M, wd, col, 1e6, 1e6)
	}
	rb.ready = true

	if leaving > 0.01 do help_ink_front(dl, &s, rb.was, rb.was_p, leaving)
	if coming > 0.01 do help_ink_front(dl, &s, rb.id, p, coming)
	if help_ribbon_resting(rb) do rb.drawn = true
	return !help_ribbon_resting(rb)
}
