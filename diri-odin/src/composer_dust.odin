package diri

import "core:math"
import "core:strings"

// ── A deleted draft comes apart ──────────────────────────────────────────────
// ⌘A and ⌫ (or ⌦, ⌘X, ⌘⌫) takes the words out of the message box at once: the field is empty, the
// caret is back at the start and the next key types there. What was on screen comes apart where it
// was. A front crosses it from the left, where the next words go, and each letter it reaches breaks
// into its own pixels, which drift up and on for a moment and are gone.
//
// Only a deletion worth seeing: the whole draft, two words, or CD_MIN_CHARS characters. A single ⌫,
// ⌥⌫, typing over a selection, sending and switching chats stay as they were.
//
// The letters are last frame's own quads (as home_send.odin takes the home's), so they are the words as
// they were shown: hidden ones stay hidden (privacy_mode.odin) and mentions keep their colour. A
// piece of a letter is a quad on its part of the glyph atlas, so there is no shader and nothing is
// captured. Where a piece is follows from its number and the clock; nothing is allocated and nothing
// is kept per piece. Between deletions it costs one compare per frame, and nothing wakes.
//
// A tall box keeps its height until the front has crossed (composer_shown_h), then closes as usual, and
// the last dust stays inside it.
// New words are never drawn over: letters under them are dropped, and only faint dust passes behind.
// Words cut out of the middle lift together, since the rest of the draft moves into their place.
//
// Reduce Motion: the words are just gone.

CD_MIN_CHARS  :: 12
CD_GLYPHS     :: 1024 // letters at once; the box shows about 800 at its tallest and widest
CD_PIECES     :: 5000 // most pieces in the air for one deletion; a long draft breaks into coarser ones, then fewer
CD_QUADS      :: 6000 // most quads in one frame
CD_QUADS_LEFT :: 3000 // and never the last ones of the frame's list
CD_LINES      :: 24

CD_SWEEP_MIN  :: f32(0.11) // the front, over a few words
CD_SWEEP_MAX  :: f32(0.19) // and over a whole line
CD_SWEEP_W    :: f32(560)  // points it takes to be a whole line
CD_SWEEP_MID  :: f32(0.03) // out of the middle: the words after it take the place at once, so no letter waits there
CD_LINE_S     :: f32(0.008) // each line starts this much after the one above
CD_LIFE_MIN   :: f32(0.11)
CD_LIFE_VAR   :: f32(0.09)
CD_BAND       :: f32(30) // points over which the front is ragged
CD_DRAG       :: f32(0.085) // s
CD_BEHIND     :: f32(0.35) // ink of the dust that passes behind new words

Cd_Glyph :: struct {
	x, y, w, h:     f32, // on whole pixels
	u0, v0, u1, v1: f32,
	color:          Color,
	kind:           f32,
	line:           f32, // lines from the first one taken
}

Cd_Cover :: struct { // new words on one line
	y0, y1, x1: f32,
}

Composer_Dust :: struct {
	on:       bool,
	drawn:    bool, // this frame
	armed:    bool, // the key or command being handled deletes
	t:        f32,
	sweep:    f32,
	at_once:  bool, // no front: words cut out of the middle
	lifted:   f32, // the last piece has left
	end:      f32,
	x0, span: f32,
	seed:     u32,
	px:       int, // a piece, in screen pixels
	keep:     f32, // share of the pieces that fly
	hold_h:   f32, // the composer's height when the words went
	ctx_key:  i64,
	atlas:    u32,
	ink_clip: Rect, // the letters, as they were clipped
	air:      Rect, // the pieces: the box, as it is now
	n:        int,
	glyphs:   [CD_GLYPHS]Cd_Glyph,

	// Where the draft's letters are in the last frame's list.
	rec:      Cd_Rec,
	rec_now:  Cd_Rec,
}

Cd_Rec :: struct {
	quads:  [^]Quad,
	q0, q1: i32,
	r:      Rect, // the text's rect, and what it was scrolled by
	scroll: f32,
	clip:   Rect,
}

g_cdust: Composer_Dust
g_composer_dust_tested: bool // tests leave it off unless they ask, so their frames stay as they were
g_composer_dust_off: bool // the renderer's "before"

composer_dust_enabled :: proc() -> bool {
	when ODIN_TEST { return g_composer_dust_tested && !g_composer_dust_off }
	return !g_composer_dust_off
}

// ── What sets it off ─────────────────────────────────────────────────────────

// Around the handling of a key in the message box: only what that key deletes comes apart.
composer_dust_arm_key :: proc(f: ^Text_Field, ev: Event) {
	g_cdust.armed = false
	if ev.kind != .Key_Down do return
	_, _, sel := field_sel_range(f)
	#partial switch ev.key {
	case .Backspace, .Delete:
		g_cdust.armed = sel || ev.mods & MOD_CMD != 0
	case:
		if ev.mods & MOD_CTRL == 0 || ev.mods & (MOD_CMD | MOD_ALT) != 0 do return
		ch := ev.text_len > 0 ? ev.text[0] | 0x20 : 0
		g_cdust.armed = ch == 'u' || ch == 'k' || ev.key == .K || sel && (ch == 'w' || ch == 'd' || ch == 'h' || ev.key == .W || ev.key == .D)
	}
}

composer_dust_disarm :: proc() {
	g_cdust.armed = false
}

// Is deleting txt[lo:hi] worth seeing?
composer_dust_worth :: proc(txt: string, lo, hi: int) -> bool {
	if lo < 0 || hi > len(txt) || lo >= hi do return false
	chars, words := 0, 0
	in_word := false
	for r in txt[lo:hi] {
		if r == ' ' || r == '\n' || r == '\t' {
			in_word = false
			if chars > 0 do chars += 1
			continue
		}
		chars += 1
		if !in_word do words += 1
		in_word = true
	}
	if words == 0 do return false
	return chars >= CD_MIN_CHARS || words >= 2 || (lo == 0 && hi == len(txt))
}

// field_delete_range, before the bytes go.
composer_dust_take :: proc(f: ^Text_Field, lo, hi: int) {
	c := &g_cdust
	if !c.armed || f != &g_app.composer_field do return
	c.armed = false
	if !composer_dust_enabled() || composer_smooth_reduce_motion() || c.rec.quads == nil || f.marked_len > 0 do return
	if !composer_dust_worth(field_str(f), lo, hi) do return
	if !cd_take_glyphs(c, f, lo, hi) do return
	if g_haptic_pointer do haptic(.Alignment) // Cut from a menu (haptics.odin)
}

@(private = "file")
cd_take_glyphs :: proc(c: ^Composer_Dust, f: ^Text_Field, lo, hi: int) -> bool {
	full := field_str(f)
	lo, hi := lo, hi
	if privacy_mode_active() do full, _, lo, hi = privacy_redact_composer_display(full, 0, lo, hi, context.temp_allocator)
	rec := c.rec
	avail := composer_wrap_w(rec.r.w)
	scratch: [dynamic]Composer_Wrapped_Line
	scratch.allocator = context.temp_allocator
	lines := composer_wrap_slice_for_field(f, full, avail, COMPOSER_FONT_PT, &scratch)
	if len(lines) == 0 do return false
	rows := composer_rows(f, full, lines, avail)

	scale := max(diri_os_pixel_scale(), 0.5)
	c.n = 0
	x0, x1 := max(f32), min(f32)
	area: f32
	first := -1
	last := -1
	sx0, sx1: f32
	for q in rec.quads[rec.q0:rec.q1] {
		if c.n == CD_GLYPHS do break
		if !(q.kind > 0.5 && q.kind < 1.5) && !(q.kind > 2.5 && q.kind < 3.5) do continue // a letter, an emoji
		if q.a < 0.02 || q.w <= 0 || q.h <= 0 do continue
		mx, my := q.x + q.w * 0.5, q.y + q.h * 0.5
		if my < rec.clip.y || my > rec.clip.y + rec.clip.h do continue
		li := composer_rows_at(&rows, my - rec.r.y + rec.scroll)
		if li != last { // which part of this line goes
			last = li
			ln := lines[li]
			a, b := max(ln.start, lo), min(ln.end, hi)
			sx0, sx1 = 1, 0
			if composer_rows_block(&rows, li) != nil {
				if lo <= ln.start && hi >= ln.end do sx0, sx1 = min(f32), max(f32)
			} else if b > a {
				sx0 = a > ln.start ? rec.r.x + composer_line_x_at(f, full, ln.start, a, COMPOSER_FONT_PT) : min(f32)
				sx1 = b < ln.end ? rec.r.x + composer_line_x_at(f, full, ln.start, b, COMPOSER_FONT_PT) : max(f32)
			}
		}
		if mx < sx0 || mx >= sx1 do continue
		if first < 0 do first = li
		g := Cd_Glyph{
			x = math.floor(q.x * scale + 0.502) / scale, y = math.floor(q.y * scale + 0.502) / scale, // as the shader places it
			w = q.w, h = q.h, u0 = q.u0, v0 = q.v0, u1 = q.u1, v1 = q.v1,
			color = {q.r, q.g, q.b, q.a}, kind = q.kind, line = f32(li - first),
		}
		c.glyphs[c.n] = g
		c.n += 1
		x0, x1 = min(x0, g.x), max(x1, g.x + g.w)
		area += g.w * g.h * scale * scale
	}
	if c.n == 0 do return false

	c.on, c.drawn = true, false
	c.t = 0
	c.x0, c.span = x0, max(x1 - x0, 1)
	c.sweep = CD_SWEEP_MIN + (CD_SWEEP_MAX - CD_SWEEP_MIN) * clamp(c.span / CD_SWEEP_W, 0, 1)
	c.lifted = c.sweep + c.glyphs[c.n - 1].line * CD_LINE_S
	c.at_once = len(strings.trim_space(full[hi:])) > 0
	if c.at_once do c.t, c.sweep, c.lifted = CD_SWEEP_MID * 0.4, CD_SWEEP_MID, CD_SWEEP_MID // some have left already in the first frame
	c.end = c.lifted + CD_LIFE_MIN + CD_LIFE_VAR
	c.seed = c.seed * 747796405 + 2891336453
	// As fine as the letters allow: a point, up to two for a long draft.
	lo_px, hi_px := max(1, int(math.round(scale))), max(2, int(math.round(scale * 2)))
	c.px = clamp(int(math.ceil(math.sqrt(area / CD_PIECES))), lo_px, hi_px)
	c.keep = min(1, CD_PIECES * f32(c.px * c.px) / area)
	c.hold_h = g_composer_h.live ? g_composer_h.target_h : 0
	c.ctx_key = composer_smooth_ctx_key(&g_app)
	c.atlas = diri_os_atlas_gen()
	c.ink_clip = rec.clip
	return true
}

// The words came back (⌘Z), or are no longer what is on screen.
composer_dust_end :: proc() {
	g_cdust.on = false
}

// ── The frame ────────────────────────────────────────────────────────────────

composer_dust_frame_begin :: proc(dt: f32) {
	c := &g_cdust
	c.rec, c.rec_now = c.rec_now, {}
	if !c.on do return
	c.t += min(dt, 0.05)
	if !c.drawn || c.t >= c.end || c.atlas != diri_os_atlas_gen() do c.on = false
	c.drawn = false
}

// True while pieces are in the air: it wants every frame, then none.
composer_dust_frame_end :: proc() -> bool {
	return g_cdust.on
}

// The height for the message box this frame: `target`, or what it was while its lines come apart.
composer_dust_hold :: proc(target: f32) -> f32 {
	c := &g_cdust
	if !c.on || c.t >= c.lifted || c.ctx_key != composer_smooth_ctx_key(&g_app) do return target
	return max(target, c.hold_h)
}

// The hint comes back once the letters are off it.
composer_dust_hint :: proc(f: ^Text_Field, col: Color) -> Color {
	c := &g_cdust
	if !c.on || f != &g_app.composer_field do return col
	return {col[0], col[1], col[2], col[3] * clamp((c.t - c.lifted * 0.8) / 0.1, 0, 1)}
}

// draw_ff_multiline_input, after the draft: these are its quads, if the next frame needs them.
composer_dust_note :: proc(dl: ^Draw_List, f: ^Text_Field, q0: i32, r: Rect, scroll: f32) {
	if f != &g_app.composer_field || g_caret_hidden do return
	g_cdust.rec_now = {dl.quads, q0, dl.count, r, scroll, dl.clip}
}

// draw_ff_multiline_input, before the draft. `air` is the box, `cover` the new words' lines.
composer_dust_draw :: proc(dl: ^Draw_List, f: ^Text_Field, air: Rect, cover: []Cd_Cover) {
	c := &g_cdust
	if !c.on || f != &g_app.composer_field || g_caret_hidden do return
	if c.ctx_key != composer_smooth_ctx_key(&g_app) { // another draft
		c.on = false
		return
	}
	c.air, c.drawn = air, true
	old := dl.clip
	defer dl.clip = old
	room := min(dl.count + CD_QUADS, dl.cap - CD_QUADS_LEFT)
	for i in 0 ..< c.n {
		if dl.count >= room do return
		g := &c.glyphs[i]
		covered := false
		cx, cy := g.x + g.w * 0.5, g.y + g.h * 0.5
		for b in cover do if cy >= b.y0 && cy < b.y1 && cx < b.x1 {
			covered = true
			break
		}
		cd_draw_glyph(dl, c, i, covered, room)
	}
}

// When the front reaches x on a line, before the raggedness; and the last it can be.
@(private = "file")
cd_front :: proc(c: ^Composer_Dust, x, line, ragged: f32) -> f32 {
	if c.at_once do return c.sweep * ragged
	return line * CD_LINE_S + c.sweep * clamp((x - c.x0 + ragged * CD_BAND) / (c.span + CD_BAND), 0, 1)
}

@(private = "file")
cd_draw_glyph :: proc(dl: ^Draw_List, c: ^Composer_Dust, gi: int, covered: bool, room: i32) {
	g := &c.glyphs[gi]
	ink := Quad{r = g.color[0], g = g.color[1], b = g.color[2], a = g.color[3], kind = g.kind}
	if c.t <= cd_front(c, g.x, g.line, 0) { // not yet: the letter as it was
		if covered do return
		ink.x, ink.y, ink.w, ink.h = g.x, g.y, g.w, g.h
		ink.u0, ink.v0, ink.u1, ink.v1 = g.u0, g.v0, g.u1, g.v1
		dl.clip = c.ink_clip
		draw_push(dl, ink)
		return
	}
	if c.t >= cd_front(c, g.x + g.w, g.line, 1) + CD_LIFE_MIN + CD_LIFE_VAR do return
	scale := max(diri_os_pixel_scale(), 0.5)
	px := f32(c.px) / scale
	nx, ny := int(math.ceil(g.w / px - 0.01)), int(math.ceil(g.h / px - 0.01))
	du, dv := (g.u1 - g.u0) / g.w, (g.v1 - g.v0) / g.h
	for ty in 0 ..< ny do for tx in 0 ..< nx {
		if dl.count >= room do return
		ox, oy := f32(tx) * px, f32(ty) * px
		w, h := min(px, g.w - ox), min(px, g.h - oy)
		p := cd_piece(c, gi, ty * nx + tx, g.x + ox, g.y + oy, g.line)
		if p.gone do continue
		q := ink
		if !p.flying {
			if covered do continue
			dl.clip = c.ink_clip
		} else {
			dl.clip = c.air
			q.a *= p.alpha * (covered ? CD_BEHIND : 1)
			// It wears down to a single pixel.
			s := max(1, math.round(f32(c.px) * p.size)) / scale
			if s < w do ox, w = ox + math.floor((w - s) * 0.5 * scale) / scale, s
			if s < h do oy, h = oy + math.floor((h - s) * 0.5 * scale) / scale, s
		}
		q.x, q.y, q.w, q.h = g.x + ox + p.dx, g.y + oy + p.dy, w, h
		q.u0, q.v0 = g.u0 + ox * du, g.v0 + oy * dv
		q.u1, q.v1 = q.u0 + w * du, q.v0 + h * dv
		draw_push(dl, q)
	}
}

Cd_Piece :: struct {
	flying, gone: bool,
	dx, dy:       f32,
	alpha, size:  f32,
}

// Piece `k` of letter `gi`, which sat at (x, y), now.
cd_piece :: proc(c: ^Composer_Dust, gi, k: int, x, y, line: f32) -> (p: Cd_Piece) {
	h := hash_u32(c.seed ~ (u32(gi) * 0x9e3779b9) ~ (u32(k) * 0x85ebca6b))
	n0, n1, n2, n3 := f32(h & 0xff) / 255, f32(h >> 8 & 0xff) / 255, f32(h >> 16 & 0xff) / 255, f32(h >> 24) / 255
	age := c.t - cd_front(c, x, line, n0)
	if age <= 0 do return
	life := CD_LIFE_MIN + CD_LIFE_VAR * n1
	u := age / life
	p.flying = true
	if u >= 1 || (c.keep < 1 && f32(hash_u32(h) & 0xffff) / 65536 >= c.keep) {
		p.gone = true
		return
	}
	// Neighbours go the same way, so it moves as one breath rather than as noise; each at its own speed.
	ph := f32(c.seed & 0xff) * 0.0245
	bend := math.sin(x * 0.045 + ph) + math.sin(y * 0.11 - x * 0.019 + ph * 1.7)
	go := (1 - math.exp(-age / CD_DRAG)) * CD_DRAG
	vx := 34 + 88 * n2 * n2 + 26 * bend
	vy := -(26 + 96 * n3 * n3) + 20 * bend
	curl := 34 * bend * age * u
	p.dx = vx * go - curl * 0.5
	p.dy = vy * go - abs(curl)
	p.alpha = 1 - u * u * (3 - 2 * u)
	p.size = 1 - 0.75 * u
	return
}
