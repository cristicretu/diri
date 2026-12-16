package diri

import "core:math"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// Sending from the home: the prompt carries over.
//
// Enter on the new-session home opens the conversation at once (send_instant.odin). Before that,
// the prompt lifted out of the composer and travels to where it lands as the conversation's
// first message, growing its bubble on the way. While it moves fast its letters leave a short
// smear along the path, red and blue a little apart at the tail (kind 15, shader.metal), like
// light through the welcome wave's lens; at rest there is none. The home fades out under it and the
// conversation is there when the prompt lands.
//
// Nothing else is drawn differently and nothing is captured from the GPU: the home's fading copy
// is last frame's quads for the home (a few hundred), kept on the heap for the 0.42 s of the move.
// Reduce Motion: the prompt fades in where it lands.
//
// Sent with the pointer (the send button), the prompt coming to rest in its bubble is one tap on the
// trackpad (haptics.odin). Enter gets none: the finger on the trackpad didn't send it.
//
// A follow-up in an open conversation makes the same move from the composer to its own bubble at
// the end of the chat. There is no home to fade, and the message only exists once the daemon
// echoes it (a frame or a few), so the move waits for it, holding nothing on screen, and gives up
// after HS_WAIT_MAX. A follow-up that will queue behind a running turn goes to the queue tray, not
// a bubble, so it doesn't move.
// ═════════════════════════════════════════════════════════════════════════════

HS_DUR :: f32(0.42) // the move
HS_REDUCED_DUR :: f32(0.22) // Reduce Motion's cross-fade
HS_GHOST_OUT :: f32(0.16) // the home is gone by then
HS_VEIL_FROM :: f32(0.10) // the conversation comes in from here …
HS_VEIL_TO :: f32(0.36) // … and is all there by here, before the prompt lands
HS_SHUTTER :: f32(1.0 / 240) // the smear is the path covered in this long
HS_SPLIT_AT :: f32(14) // smear (points) at which the colour split is full
HS_SMEAR_MAX :: f32(14) // longest smear, points
HS_WAIT_MAX :: f32(1.0) // a follow-up the daemon hasn't echoed by then lands by itself

Home_Send :: struct {
	// The sheet's contents in this frame's list (home or conversation). A full-sheet home frame
	// leaves rec set for the next frame's events.
	rec:         bool,
	rec_lo:      i32,
	rec_hi:      i32,
	rec_quads:   [^]Quad,
	rec_text:    Rect, // the composer's text area
	rec_text_y:  f32, // its first line's top, scrolled

	// The move.
	on:          bool,
	reduce:      bool,
	pointer:     bool, // sent with the pointer: a tap when it comes to rest
	felt:        bool, // the tap was played
	t:           f32,
	tid_buf:     [96]u8,
	tid_len:     int,
	ghost:       []Quad,
	src_x:       f32, // where the composer's first line starts …
	src_mid:     f32, // … and its middle

	// A follow-up in an open conversation: its bubble is the first at or after want_from whose
	// text is prompt (owned).
	follow:      bool,
	want_from:   int,
	prompt:      string,
	wait:        f32,

	// The landing spot, found while the conversation is drawn this frame.
	found:       bool,
	text:        string,
	atts:        []string, // the message's, for images drawn in its text (inline_images.odin)
	br:          Rect, // the bubble
	tx, ty:      f32, // its text origin
	max_w:       f32,
	fold:        User_Fold, // a long prompt lands short (user_fold.odin)
	pt, lh:      f32,
}

g_hs: Home_Send

// Tests leave it off unless they ask for it, so their frames stay as they were.
g_home_send_tested: bool
// The renderer's "before": sending cuts straight to the conversation, as it used to.
g_home_send_off: bool

home_send_enabled :: proc() -> bool {
	when ODIN_TEST { return g_home_send_tested }
	return !g_home_send_off
}

// Once per frame, before anything is drawn.
home_send_frame_begin :: proc() {
	g_hs.rec = false
	g_hs.found = false
	g_hs.rec_lo, g_hs.rec_hi = 0, 0
}

// The sheet's contents (below its header) lie between these two marks in the frame's list.
home_send_mark_lo :: proc(dl: ^Draw_List) {
	g_hs.rec_lo = dl.count
	g_hs.rec_quads = dl.quads
}

home_send_mark_hi :: proc(dl: ^Draw_List, full_home: bool) {
	g_hs.rec_hi = dl.count
	g_hs.rec = full_home && g_hs.rec_hi > g_hs.rec_lo && g_hs.rec_quads == dl.quads
}

// draw_ff_multiline_input: where the composer's text is.
home_send_note_text :: proc(r: Rect, scroll_y: f32) {
	g_hs.rec_text = r
	g_hs.rec_text_y = r.y - scroll_y
}

// submit_prompt, once the home's prompt became session `tid`. Last frame's quads are still in the
// list: the home's are copied out, less the prompt itself (the composer's text area).
home_send_start :: proc(tid: string) {
	if !home_send_enabled() || !g_hs.rec || len(tid) == 0 do return
	home_send_end()
	n := 0
	for q in g_hs.rec_quads[g_hs.rec_lo:g_hs.rec_hi] do if !hs_in_text(q) do n += 1
	g_hs.ghost = make([]Quad, n)
	i := 0
	for q in g_hs.rec_quads[g_hs.rec_lo:g_hs.rec_hi] {
		if hs_in_text(q) do continue
		g_hs.ghost[i] = q
		i += 1
	}
	g_hs.on = true
	g_hs.pointer = g_haptic_pointer
	g_hs.felt = false
	when ODIN_TEST { g_hs.reduce = false } else { g_hs.reduce = diri_os_reduce_motion() }
	g_hs.t = 0
	g_hs.tid_len = min(len(tid), len(g_hs.tid_buf))
	copy(g_hs.tid_buf[:g_hs.tid_len], tid)
	g_hs.src_x = g_hs.rec_text.x
	g_hs.src_mid = g_hs.rec_text_y + COMPOSER_LINE_H * 0.5
}

@(private = "file")
hs_in_text :: proc(q: Quad) -> bool {
	r := g_hs.rec_text
	return q.x >= r.x - 2 && q.y >= r.y - 2 && q.x + q.w <= r.x + r.w + 2 && q.y + q.h <= r.y + r.h + 2
}

// submit_prompt, once a follow-up went to open conversation `tid`, which had `base` messages.
home_send_follow_start :: proc(tid, prompt: string, base: int) {
	if !home_send_enabled() || len(tid) == 0 || len(prompt) == 0 || g_hs.rec_text.w <= 0 do return
	home_send_end()
	g_hs.on = true
	g_hs.follow = true
	g_hs.pointer = g_haptic_pointer
	g_hs.felt = false
	when ODIN_TEST { g_hs.reduce = false } else { g_hs.reduce = diri_os_reduce_motion() }
	g_hs.t = 0
	g_hs.wait = 0
	g_hs.tid_len = min(len(tid), len(g_hs.tid_buf))
	copy(g_hs.tid_buf[:g_hs.tid_len], tid)
	g_hs.prompt = strings.clone(prompt)
	g_hs.want_from = base
	g_hs.src_x = g_hs.rec_text.x
	g_hs.src_mid = g_hs.rec_text_y + COMPOSER_LINE_H * 0.5
}

home_send_end :: proc() {
	if g_hs.ghost != nil do delete(g_hs.ghost)
	g_hs.ghost = nil
	if len(g_hs.prompt) > 0 do delete(g_hs.prompt)
	g_hs.prompt = ""
	g_hs.follow = false
	g_hs.on = false
}

home_send_playing :: proc() -> bool { return g_hs.on }

// The chat loop asks before drawing a user bubble: the first message of the session being
// carried over (or the follow-up just sent) is drawn by the move instead, until it lands.
// `shown`: the text as the bubble draws it (images in place), when it differs from `text`.
home_send_take_bubble :: proc(thread_id: string, mi: int, text: string, br: Rect, tx, ty, max_w, pt, lh: f32, shown := "", atts: []string = nil, fold := User_Fold{}) -> bool {
	if !g_hs.on || g_hs.t >= (g_hs.reduce ? HS_REDUCED_DUR : HS_DUR) || thread_id != string(g_hs.tid_buf[:g_hs.tid_len]) do return false
	if g_hs.follow {
		if mi < g_hs.want_from || text != g_hs.prompt do return false
	} else if mi != 0 do return false
	g_hs.found = true
	g_hs.text = len(shown) > 0 ? shown : text
	g_hs.atts = atts
	g_hs.br = br
	g_hs.tx, g_hs.ty = tx, ty
	g_hs.max_w = max_w
	g_hs.fold = fold
	g_hs.pt, g_hs.lh = pt, lh
	return true
}

// The move's shape at time t: where the bubble's text origin is, and its scale.
@(private = "file")
hs_pose :: proc(t: f32) -> (x, y, s: f32) {
	p := wave_bezier(0.25, 0.8, 0.25, 1.0, clamp(t / HS_DUR, 0, 1))
	s0 := COMPOSER_FONT_PT / g_hs.pt
	sx := g_hs.src_x
	sy := g_hs.src_mid - g_hs.lh * 0.5 * s0 // the composer's first line on the bubble's
	return sx + (g_hs.tx - sx) * p, sy + (g_hs.ty - sy) * p, s0 + (1 - s0) * p
}

// After the sheet's contents: the home fading, the conversation showing, the prompt on its way.
// Returns whether it needs another frame.
home_send_draw :: proc(dl: ^Draw_List, th: ^Theme, dt: f32) -> bool {
	if !g_hs.on do return false
	if !g_hs.found && g_hs.follow && g_hs.t == 0 { // the follow-up isn't in the conversation yet
		g_hs.wait += min(dt, 0.05)
		if g_hs.wait < HS_WAIT_MAX do return true
		home_send_end()
		return false
	}
	if !g_hs.found { // the conversation isn't the one on screen (closed, switched away): let it go
		home_send_end()
		return false
	}
	t := g_hs.t
	dur := g_hs.reduce ? HS_REDUCED_DUR : HS_DUR
	if t >= dur {
		hs_rest() // not yet felt: the bubble draws itself in this frame
		home_send_end()
		return false
	}
	g_hs.t += min(dt, 0.05)

	// The conversation, already drawn this frame, comes in: its own quads, faded. (A cover in the
	// sheet's colour would show: the sheet is glass.)
	vf := g_hs.reduce ? 0 : HS_VEIL_FROM
	vt := g_hs.reduce ? dur : HS_VEIL_TO
	reveal := hs_smooth(clamp((t - vf) / (vt - vf), 0, 1))
	if !g_hs.follow && reveal < 0.999 && g_hs.rec_quads == dl.quads && g_hs.rec_hi <= dl.count {
		for &q in dl.quads[g_hs.rec_lo:g_hs.rec_hi] {
			q.a *= reveal
			q.border_a *= reveal
		}
	}
	// The home, as it was in the frame Enter was pressed, fading.
	gk := 1 - clamp(t / (g_hs.reduce ? dur : HS_GHOST_OUT), 0, 1)
	ga := gk * gk // quick to go, then gently out
	if ga > 0.002 {
		for q in g_hs.ghost {
			if dl.count >= dl.cap do break
			g := q
			g.a *= ga
			g.border_a *= ga
			dl.quads[dl.count] = g
			dl.count += 1
		}
	}

	x, y, s: f32
	smear: [2]f32
	alpha: f32 = 1
	if g_hs.reduce {
		x, y, s = g_hs.tx, g_hs.ty, 1
		alpha = hs_smooth(clamp(t / dur, 0, 1))
	} else {
		x, y, s = hs_pose(t)
		// At rest: within half a Retina pixel of where it lands, and of its bubble's size.
		if math.hypot(x - g_hs.tx, y - g_hs.ty) < 0.25 && abs(1 - s) * max(g_hs.br.w, g_hs.br.h) < 0.25 do hs_rest()
		px, py, _ := hs_pose(max(0, t - HS_SHUTTER))
		smear = {x - px, y - py}
		if l := math.hypot(smear.x, smear.y); l > HS_SMEAR_MAX do smear *= HS_SMEAR_MAX / l
	}
	// The bubble, grown from nothing round the prompt's own letters.
	k := g_hs.reduce ? 1 : clamp(t / (HS_DUR * 0.55), 0, 1)
	box_a := g_hs.reduce ? alpha : hs_smooth(k)
	b := g_hs.br
	box := Rect{x + (b.x - g_hs.tx) * s, y + (b.y - g_hs.ty) * s, b.w * s, b.h * s}
	fill := surface_color(th, 2)
	fill[3] *= box_a
	bord := th.border
	bord[3] *= box_a
	old_clip := dl.clip
	dl.clip = {}
	if box_a > 0.002 do draw_rect(dl, box, fill, 22 + (USER_BUBBLE_R - 22) * hs_smooth(k), bord, 1)

	// The words: laid out as they land, then scaled and moved with the bubble.
	n0 := dl.count
	ink := th.text
	ink[3] *= alpha
	ictx := inline_ctx_set(inline_ctx_make(th, g_hs.atts))
	user_text_layout(dl, g_hs.text, g_hs.tx, g_hs.ty, g_hs.max_w, g_hs.pt, g_hs.lh, ink, th)
	inline_ctx_restore(ictx)
	if g_hs.fold.shown_h < g_hs.fold.full_h { // a long one lands short (user_fold.odin)
		f := user_fold_fade({}, g_hs.ty + g_hs.fold.shown_h)
		n := n0
		for q in dl.quads[n0:dl.count] {
			if q.y + q.h * 0.5 >= f.y1 do continue
			dl.quads[n] = q
			dl.quads[n].a *= scroll_fade_alpha_at(q.y + q.h * 0.5, f)
			n += 1
		}
		dl.count = n
		row := th.text_muted
		row[3] *= alpha
		user_fold_row_draw(dl, g_hs.tx, f.y1, false, -1e6, -1e6, row, row)
	}
	dl.clip = old_clip
	streak := math.hypot(smear.x, smear.y) > 0.05
	split := clamp(math.hypot(smear.x, smear.y) / HS_SPLIT_AT, 0, 1)
	for &q in dl.quads[n0:dl.count] {
		q.x = x + (q.x - g_hs.tx) * s
		q.y = y + (q.y - g_hs.ty) * s
		q.w *= s
		q.h *= s
		q.clip_x, q.clip_y, q.clip_w, q.clip_h = 0, 0, 0, 0
		q.fade_y0, q.fade_y1, q.fade_size, q.fade_ab = 0, 0, 0, 0
		when ODIN_OS == .Darwin {
			if streak && q.kind == 1 {
				// Kind 15: a glyph and its smear. The smear (points, the way it moves) rides in
				// corner_radius / border_width, the split in shadow_blur.
				q.kind = 15
				q.corner_radius, q.border_width = smear.x, smear.y
				q.shadow_blur = split
			}
		}
	}
	return true
}

// The prompt has come to rest in its bubble: one tap, if the pointer sent it.
@(private = "file")
hs_rest :: proc() {
	if g_hs.felt || g_hs.reduce || !g_hs.pointer do return
	g_hs.felt = true
	haptic(.Generic)
}

@(private = "file")
hs_smooth :: proc(x: f32) -> f32 { return x * x * (3 - 2 * x) }
