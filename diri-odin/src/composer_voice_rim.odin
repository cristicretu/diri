package diri

// The composer's edge while you dictate, and the words settling when you keep them.
//
// Dictating, the box's own hairline swells where your voice passes. What it shows is dict.wave, the
// level history the bars by the timer show: each step of it leaves the edge above the mic and runs
// both ways round the box, fading as it goes. In silence the edge is a plain line, a little stronger
// than the box's border. Words not kept yet are in lighter ink, since ✕ would take them out again.
//
// ✓ closes the edge inward to the text (never over it) while a soft front brings those words to full ink. ✕ fades
// the edge out; Esc takes it away at once.
//
// Shader: shader.metal / plat/quad.shader kind 31. Two quads while dictating (the swell's fill, then
// the line). The words use the streaming Soft Mask's glyph, kind 25.
//
// Cost: dictating redraws every frame already (the timer and the bars). ✓ asks for VOICE_KEEP_SEC
// more; after that nothing is drawn and nothing wakes. Reduce Motion: a still line, and plain fades.

VOICE_RIM_KIND :: f32(31)
VOICE_RIM_STEPS :: 16 // of DICT_WAVE_STEP each; the shader holds as many
VOICE_RIM_SWELL :: f32(4) // points the edge moves out at full level
VOICE_RIM_MARGIN :: f32(8) // the quad's room outside the box
VOICE_RIM_RISE :: f32(0.18)
VOICE_RIM_LEAVE :: f32(0.14) // with the pill (DICT_SWAP_SECS)
VOICE_RIM_CLOSE :: f32(0.34) // the edge closing on the text
VOICE_KEEP_SEC :: f32(0.42) // the words coming to full ink
VOICE_DRAFT_INK :: f32(0.6) // of the text colour, for words not kept yet
VOICE_LEVEL_FLOOR :: f32(0.18) // a quiet room's level (voice_bridge.m maps -55..-10 dB to 0..1)

Voice_Rim_Phase :: enum u8 {
	Off,
	Live,
	Keeping, // ✓
	Leaving, // ✕, or an error
}

Voice_Rim :: struct {
	phase:          Voice_Rim_Phase,
	show:           f32, // 0..1, how much of the edge is there
	t:              f32, // seconds since ✓
	levels:         [VOICE_RIM_STEPS]f32, // newest first; held once dictation ends
	lag:            f32, // 0..1, how far into the next step
	ink_lo, ink_hi: int, // this frame's words in lighter ink, bytes of the drawn text
}

// The level that moves the edge: nothing for the room, then gently up.
voice_rim_level :: proc(level: f32) -> f32 {
	x := clamp((level - VOICE_LEVEL_FLOOR) / (1 - VOICE_LEVEL_FLOOR), 0, 1)
	return x * (0.4 + 0.6 * x)
}

// Once per frame, from cvoice_tick. True while the edge or the words are moving.
voice_rim_tick :: proc(r: ^Voice_Rim, d: ^Dictation, dt: f32) -> bool {
	if d.phase == .Recording || d.phase == .Transcribing {
		if r.phase != .Live do r^ = {phase = .Live}
		r.show = min(1, r.show + dt / VOICE_RIM_RISE)
		for &l, i in r.levels do l = voice_rim_level(d.wave[DICT_WAVE_BARS - 1 - i])
		r.lag = clamp(d.wave_acc / DICT_WAVE_STEP, 0, 1)
		return true
	}
	switch r.phase {
	case .Off:
		return false
	case .Live:
		r.phase = .Leaving
	case .Keeping:
		r.t += dt
		if r.t >= VOICE_KEEP_SEC do r^ = {}
	case .Leaving:
	}
	if r.phase == .Leaving {
		r.show -= dt / VOICE_RIM_LEAVE
		if r.show <= 0 do r^ = {}
	}
	return r.phase != .Off
}

// ✓, or the recognizer ending on its own: the words stay.
voice_rim_keep :: proc(r: ^Voice_Rim) {
	if r.phase == .Live do r.phase, r.t = .Keeping, 0
}

// 0..1, how far the edge has closed on the text.
voice_rim_closed :: proc(r: ^Voice_Rim) -> f32 {
	return r.phase == .Keeping ? clamp(r.t / VOICE_RIM_CLOSE, 0, 1) : 0
}

// How much of the box's own border the edge stands in for.
voice_rim_cover :: proc(r: ^Voice_Rim) -> f32 {
	return r.phase == .Off ? 0 : r.show * (1 - voice_rim_closed(r))
}

// The levels as the shader reads them: five bits each, four to a number.
voice_rim_pack :: proc(levels: [VOICE_RIM_STEPS]f32) -> (out: [4]f32) {
	for l, i in levels {
		out[i / 4] += f32(int(clamp(l, 0, 1) * 31 + 0.5) << uint(5 * (i % 4)))
	}
	return
}

// Where on the edge of `box` the voice comes in, above `x`: a fraction of the way round, clockwise from
// the top middle (edge_s in the shaders).
voice_rim_source :: proc(box: Rect, radius, x: f32) -> f32 {
	rr := min(radius, box.w * 0.5, box.h * 0.5)
	ex, ey, qa := box.w * 0.5 - rr, box.h * 0.5 - rr, 1.57079633 * rr
	px := clamp(x - (box.x + box.w * 0.5), -ex, ex)
	return (ex + 2 * qa + 2 * ey + (ex - px)) / (4 * (ex + ey + qa))
}

// Over the box, under its text. `fill` is the box's own, for the part that swells out of it; none over glass.
voice_rim_draw :: proc(dl: ^Draw_List, r: ^Voice_Rim, box: Rect, radius, mic_x: f32, fill: Color, th: ^Theme) {
	level, closed := r.show, voice_rim_closed(r)
	if r.phase == .Off || level <= 0.002 || closed >= 1 || box.w < 2 || box.h < 2 do return
	levels, swell := r.levels, VOICE_RIM_SWELL * r.show
	if xm_on() do swell *= 0.5 // it stays under the snow on the box (christmas.odin)
	if g_marks_still {
		levels, swell = {}, 0
		level *= 1 - closed
		closed = 0
	}
	m := VOICE_RIM_MARGIN
	at := voice_rim_source(box, radius, mic_x)
	h := voice_rim_pack(levels)
	step := f32(int(r.lag * 255)) + 0.01 + 0.98 * closed // two numbers in one: the whole part is `lag`
	q := Quad{
		x = box.x - m, y = box.y - m, w = box.w + 2 * m, h = box.h + 2 * m,
		r = th.text[0], g = th.text[1], b = th.text[2], a = level,
		border_r = h[0], border_g = h[1], border_b = h[2], border_a = h[3],
		corner_radius = min(radius, box.w * 0.5, box.h * 0.5), border_width = swell, shadow_blur = m,
		kind = VOICE_RIM_KIND,
		u0 = at, u1 = at, v0 = step, v1 = step,
	}
	if fill[3] > 0 && swell > 0 {
		f := q
		f.r, f.g, f.b, f.a = fill[0], fill[1], fill[2], fill[3]
		f.u0, f.u1 = at + 2, at + 2
		draw_push(dl, f)
	}
	draw_push(dl, q)
}

// ── The words ────────────────────────────────────────────────────────────────

// Before the draft's lines are drawn: which of `full` was dictated and isn't settled yet. None once
// the draft was changed by hand.
voice_ink_begin :: proc(r: ^Voice_Rim, d: ^Dictation, field: ^Text_Field, full: string) {
	if field != &g_app.composer_field do return
	r.ink_lo, r.ink_hi = 0, 0
	if r.phase != .Live && r.phase != .Keeping do return
	if d.written_len <= d.base_len || full != string(d.written[:d.written_len]) do return
	r.ink_lo, r.ink_hi = d.base_len, d.written_len
}

// 0..1, how far a glyph `behind` points behind the front has settled (kind 25's own curve).
voice_ink_settled :: proc(behind, mask: f32) -> f32 {
	u := 1 - clamp(behind / mask, 0, 1)
	return 1 - u * u * u
}

// Inks the glyphs of line `li`, full[ls:le], drawn as dl.quads[q0:dl.count] from `x`. The front runs
// through the lines from `first`, the first one in view, in reading order.
voice_ink_line :: proc(dl: ^Draw_List, q0: i32, r: ^Voice_Rim, field: ^Text_Field, full: string, lines: []Composer_Wrapped_Line, first, li: int, x, w, pt: f32) {
	if r.ink_hi <= r.ink_lo || field != &g_app.composer_field do return
	ls, le := lines[li].start, lines[li].end
	s0, s1 := max(r.ink_lo, ls), min(r.ink_hi, le)
	if s1 <= s0 do return
	a := composer_line_x_at(field, full, ls, s0, pt)
	b := composer_line_x_at(field, full, ls, s1, pt)
	x0, x1 := x + min(a, b), x + max(a, b)

	sweep := r.phase == .Keeping && !g_marks_still
	head, mask: f32
	if sweep {
		// Lines are taken as `w` long each; the last ends where its text does.
		lo, hi := -1, li
		for ln, i in lines[first:] {
			if ln.end <= r.ink_lo do continue
			if ln.start >= r.ink_hi do break
			if lo < 0 do lo = first + i
			hi = first + i
		}
		from := lines[lo].start < r.ink_lo ? composer_line_x_at(field, full, lines[lo].start, r.ink_lo, pt) : 0
		to := f32(hi - lo) * w + composer_line_x_at(field, full, lines[hi].start, min(lines[hi].end, r.ink_hi), pt)
		mask = max(SM_MASK_W, (to - from) * 0.15)
		p := clamp(r.t / VOICE_KEEP_SEC, 0, 1)
		head = x + from + (to - from + mask) * p * (2 - p) - f32(li - lo) * w
	}
	ink := VOICE_DRAFT_INK
	if r.phase == .Keeping && g_marks_still do ink += (1 - ink) * clamp(r.t / VOICE_KEEP_SEC, 0, 1)

	for i in q0 ..< dl.count {
		q := dl.quads[i]
		glyph := q.kind > 0.5 && q.kind < 1.5
		if !glyph && !(q.kind > 2.5 && q.kind < 3.5) do continue // text, color emoji
		mid := q.x + q.w * 0.5
		if mid < x0 || mid >= x1 do continue
		if !sweep {
			dl.quads[i].a *= ink
			continue
		}
		k := voice_ink_settled(head - mid, mask)
		if !glyph {
			dl.quads[i].a *= ink + (1 - ink) * k
			continue
		}
		if q.x + q.w <= head - mask do continue // settled
		dl.quads[i].a *= ink * (1 - k)
		if q.x >= head do continue
		q.kind, q.border_r, q.border_g, q.shadow_blur = 25, head, mask, SM_BLUR_PT
		draw_push(dl, q)
	}
}
