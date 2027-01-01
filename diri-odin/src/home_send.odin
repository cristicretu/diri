package diri

import "core:math"
import "core:math/linalg"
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
// after HS_WAIT_MAX. One that has to wait for the agent lands as an outline under the working line
// (queue_chat.odin), and makes the move again, from there into the chat, when the agent takes it.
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

Hs_Move :: struct {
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
	q_skip:      int, // waiting messages with the same words that were there before it
	q_seen:      int,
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
	raw:         string, // the message as stored, quotes and all
	wait_look:   bool, // it lands as a waiting message: an outline (queue_chat.odin)

	// From a waiting message to the agent: the bubble it leaves.
	from_pt:     f32, // 0: it comes out of the composer
	from_filled: bool,
	now:         Rect, // where it was last drawn
	now_x:       f32,
	now_y:       f32,
	snowed:      bool, // it landed in the snow (christmas.odin)
	thrown:      bool, // it goes as a snowball instead
	world:       bool, // or as one of the surprises (surprise.odin)
	hit:         int, // which one it was
	queued:      bool, // it lands among the messages waiting for the agent
	view:        Rect, // the chat's viewport
	sling:       Sling_Flight, // launched by pulling the send button (slingshot.odin)
}

Home_Send :: struct {
	// The sheet's contents in this frame's list (home or conversation). A full-sheet home frame
	// leaves rec set for the next frame's events.
	rec:         bool,
	rec_lo:      i32,
	rec_hi:      i32,
	rec_quads:   [^]Quad,
	rec_text:    Rect, // the composer's text area
	rec_text_y:  f32, // its first line's top, scrolled

	using move:  Hs_Move,
}

g_hs: Home_Send
g_hs_more: [3]Hs_Move // others at the same time: several steered at once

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
	g_hs.found, g_hs.q_seen = false, 0
	for &m in g_hs_more do m.found, m.q_seen = false, 0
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
	g_hs.felt, g_hs.snowed, g_hs.world = false, false, false
	when ODIN_TEST { g_hs.reduce = false } else { g_hs.reduce = diri_os_reduce_motion() }
	g_hs.t = 0
	g_hs.sling = g_sling.next
	g_hs.tid_len = min(len(tid), len(g_hs.tid_buf))
	copy(g_hs.tid_buf[:g_hs.tid_len], tid)
	g_hs.src_x = g_hs.rec_text.x
	g_hs.src_mid = g_hs.rec_text_y + COMPOSER_LINE_H * 0.5
}

@(private = "file")
hs_in_text :: proc(q: Quad) -> bool {
	if q.kind == XM_DRESS_KIND do return true // a mention's hat or bow, standing out of the text (christmas.odin)
	r := g_hs.rec_text
	return q.x >= r.x - 2 && q.y >= r.y - 2 && q.x + q.w <= r.x + r.w + 2 && q.y + q.h <= r.y + r.h + 2
}

// submit_prompt, once a follow-up went to open conversation `tid`, which had `base` messages. It lands
// in the chat, or among the messages waiting for the agent, whichever the daemon shows first.
home_send_follow_start :: proc(tid, prompt: string, base: int, q_skip := 0) {
	if !home_send_enabled() || len(tid) == 0 || len(prompt) == 0 || g_hs.rec_text.w <= 0 do return
	m := hs_follow(tid, prompt, base)
	m.q_skip = q_skip
	m.pointer = g_haptic_pointer
	m.sling = g_sling.next
	m.src_x = g_hs.rec_text.x
	m.src_mid = g_hs.rec_text_y + COMPOSER_LINE_H * 0.5
}

// A waiting message the agent just took: from its bubble `r`, whose text starts at (x, y), to its place
// in the chat. One still on its way to that bubble goes on from where it is.
home_send_taken :: proc(tid, prompt: string, base: int, r: Rect, x, y, pt, lh: f32, filled: bool) {
	if !home_send_enabled() do return
	r, x, y := r, x, y
	for i in 0 ..= len(g_hs_more) {
		o := i == 0 ? &g_hs.move : &g_hs_more[i - 1]
		if !o.on || !o.follow || o.prompt != prompt || tid != string(o.tid_buf[:o.tid_len]) do continue
		if o.t == 0 do return // not on screen yet: it finds the chat by itself
		r, x, y = o.now, o.now_x, o.now_y
		hs_end(o)
		break
	}
	m := hs_follow(tid, prompt, base)
	m.q_skip = max(int)
	m.from_pt, m.from_filled = pt, filled
	m.now, m.now_x, m.now_y = r, x, y
	m.src_x, m.src_mid = x, y + lh * 0.5
}

@(private = "file")
hs_follow :: proc(tid, prompt: string, base: int) -> ^Hs_Move {
	m := &g_hs.move
	if m.on do for &o in g_hs_more do if !o.on {
		m = &o
		break
	}
	hs_end(m)
	m^ = {on = true, follow = true, want_from = base, prompt = strings.clone(prompt)}
	when !ODIN_TEST { m.reduce = diri_os_reduce_motion() }
	m.tid_len = min(len(tid), len(m.tid_buf))
	copy(m.tid_buf[:m.tid_len], tid)
	return m
}

@(private = "file")
hs_end :: proc(m: ^Hs_Move) {
	if m.ghost != nil do delete(m.ghost)
	if len(m.prompt) > 0 do delete(m.prompt)
	m.ghost, m.prompt = nil, ""
	m.follow, m.on = false, false
	m.from_pt = 0
	m.sling = {}
}

home_send_end :: proc() {
	hs_end(&g_hs.move)
	for &m in g_hs_more do hs_end(&m)
}

home_send_playing :: proc() -> bool {
	for &m in g_hs_more do if m.on do return true
	return g_hs.on
}

// The home's prompt was sent, and its conversation is being drawn for the first time.
home_send_fresh :: proc() -> bool { return g_hs.on && !g_hs.follow && g_hs.t == 0 }

// The chat loop asks before drawing a user bubble: the first message of the session being
// carried over (or the follow-up just sent) is drawn by the move instead, until it lands.
// `text`: as stored. `shown`: as the bubble draws it (images in place), when it differs.
// `queued`: the bubble is one of the waiting messages. `view`: the chat's viewport.
home_send_take_bubble :: proc(thread_id: string, mi: int, text: string, br: Rect, tx, ty, max_w, pt, lh: f32, shown := "", atts: []string = nil, fold := User_Fold{}, queued := false, filled := true, view := Rect{}) -> bool {
	if canvas_live_is_small() do return false // the chat is a tile now: it isn't where the move would draw it
	if hs_take(&g_hs.move, thread_id, mi, text, br, tx, ty, max_w, pt, lh, shown, atts, fold, queued, filled, view) do return true
	for &m in g_hs_more do if hs_take(&m, thread_id, mi, text, br, tx, ty, max_w, pt, lh, shown, atts, fold, queued, filled, view) do return true
	return false
}

@(private = "file")
hs_take :: proc(m: ^Hs_Move, thread_id: string, mi: int, text: string, br: Rect, tx, ty, max_w, pt, lh: f32, shown: string, atts: []string, fold: User_Fold, queued, filled: bool, view: Rect) -> bool {
	if !m.on || m.found || m.t >= hs_dur(m) || thread_id != string(m.tid_buf[:m.tid_len]) do return false
	if queued {
		if !m.follow || text != m.prompt do return false
		m.q_seen += 1
		if m.q_seen <= m.q_skip do return false
	} else if m.follow {
		if mi < m.want_from || text != m.prompt do return false
	} else if mi != 0 do return false
	m.found = true
	m.raw = text
	m.text = len(shown) > 0 ? shown : text
	m.atts = atts
	m.br = br
	m.tx, m.ty = tx, ty
	m.max_w = max_w
	m.fold = fold
	m.pt, m.lh = pt, lh
	m.wait_look = !filled
	m.queued, m.view = queued, view
	return true
}

@(private = "file")
hs_dur :: proc(m: ^Hs_Move) -> f32 {
	if m.world do return g_sur.on ? sur_dur() : 0 // over: its bubble draws itself
	return m.reduce ? HS_REDUCED_DUR : m.sling.on ? sling_dur(&m.sling) : m.thrown ? XM_THROW_DUR : HS_DUR
}

@(private = "file")
hs_lines :: proc(m: ^Hs_Move) -> f32 { return (m.br.h - (m.ty - m.br.y) * 2) / max(m.lh, 1) }

// The move's shape at time t: where the bubble's text origin is, and its scale.
@(private = "file")
hs_pose :: proc(m: ^Hs_Move, t: f32) -> (x, y, s: f32) {
	p := wave_bezier(0.25, 0.8, 0.25, 1.0, clamp(t / HS_DUR, 0, 1))
	s0 := (m.from_pt > 0 ? m.from_pt : COMPOSER_FONT_PT) / m.pt
	sx := m.src_x
	sy := m.src_mid - m.lh * 0.5 * s0 // the composer's first line on the bubble's
	return sx + (m.tx - sx) * p, sy + (m.ty - sy) * p, s0 + (1 - s0) * p
}

// After the sheet's contents: the home fading, the conversation showing, the prompt on its way.
// Returns whether it needs another frame.
home_send_draw :: proc(dl: ^Draw_List, th: ^Theme, dt: f32) -> (anim: bool) {
	anim = hs_draw(&g_hs.move, dl, th, dt)
	for &m in g_hs_more do anim |= hs_draw(&m, dl, th, dt)
	return
}

@(private = "file")
hs_draw :: proc(m: ^Hs_Move, dl: ^Draw_List, th: ^Theme, dt: f32) -> bool {
	if !m.on do return false
	if !m.found && m.follow && m.sling.on && !m.reduce && !m.sling.seen && m.t < SLING_SNAP + m.sling.air {
		return hs_sling_ahead(m, dl, th, dt) // in the air already, its bubble yet to come
	}
	if !m.found && m.follow && m.t == 0 { // the follow-up isn't in the conversation yet
		m.wait += min(dt, 0.05)
		if m.wait < HS_WAIT_MAX do return true
		hs_end(m)
		return false
	}
	if !m.found { // the conversation isn't the one on screen (closed, switched away): let it go
		if !m.follow && m.t == 0 && g_sur.stay do sur_begin(string(m.tid_buf[:m.tid_len]), false, 1, {}, {}) // or it is only pictures, with no words to carry: what was on the home leaves
		hs_end(m)
		return false
	}
	t := m.t
	if t == 0 do m.thrown = !m.reduce && !m.sling.on && m.from_pt == 0 && !m.queued && xm_throws()
	if t == 0 && !m.world && !m.follow { // every one from the home counts towards the next surprise; only some can be one
		plain := !m.reduce && !m.sling.on && !m.queued && !m.thrown && m.fold.shown_h >= m.fold.full_h && user_bubble_plain(m.raw)
		m.world = sur_begin(string(m.tid_buf[:m.tid_len]), plain, hs_lines(m), m.br, m.view)
	}
	dur := hs_dur(m)
	if t >= dur {
		hs_rest(m) // not yet felt: the bubble draws itself in this frame
		hs_end(m)
		return false
	}
	m.t += min(dt, 0.05)

	// The conversation, already drawn this frame, comes in: its own quads, faded. (A cover in the
	// sheet's colour would show: the sheet is glass.)
	vf := m.reduce ? 0 : HS_VEIL_FROM
	vt := m.reduce ? dur : HS_VEIL_TO
	reveal := hs_smooth(clamp((t - vf) / (vt - vf), 0, 1))
	if !m.follow && reveal < 0.999 && g_hs.rec_quads == dl.quads && g_hs.rec_hi <= dl.count {
		for &q, i in dl.quads[g_hs.rec_lo:g_hs.rec_hi] {
			if sur_brings() && sur_has(g_hs.rec_lo + i32(i)) do continue // the composer is there already: it comes down from the home
			q.a *= reveal
			if q.kind != XM_KIND && q.kind != VOICE_RIM_KIND do q.border_a *= reveal // the snow's depth, there (christmas.odin), or the voice's levels
		}
	}
	// The home, as it was in the frame Enter was pressed, fading.
	gk := 1 - clamp(t / (m.reduce ? dur : HS_GHOST_OUT), 0, 1)
	ga := gk * gk // quick to go, then gently out
	if ga > 0.002 {
		for q in m.ghost {
			if dl.count >= dl.cap do break
			if sur_brings() && rect_contains(g_sur.home_r, q.x + q.w * 0.5, q.y + q.h * 0.5) && q.h <= g_sur.home_r.h + 4 do continue
			g := q
			g.a *= ga
			if g.kind != XM_KIND && g.kind != VOICE_RIM_KIND do g.border_a *= ga
			dl.quads[dl.count] = g
			dl.count += 1
		}
	}

	x, y, s: f32
	smear: [2]f32
	alpha: f32 = 1
	veil: f32 = 1 // over everything the words are drawn with
	slung := m.sling.on && !m.reduce
	home: f32 = 1 // slung: how far it is from the air into its bubble
	sq := [2]f32{1, 1} // and what the walls leave of its width and height
	if slung {
		x, y, s, home, sq, smear = hs_slung(m, t)
		m.sling.seen = true
		if t > SLING_OPEN * 0.5 do m.sling.words = min(m.sling.words + min(dt, 0.05) / 0.07, 1)
		veil = hs_smooth(m.sling.words)
		if home >= 0.999 || linalg.length([2]f32{x - m.tx, y - m.ty}) < 0.25 && abs(1 - s) * max(m.br.w, m.br.h) < 0.25 do hs_rest(m)
		sling_draw_hits(dl, &m.sling, t, th)
	} else if m.world { // drawn where it belongs: surprise.odin moves its picture
		x, y, s = m.tx, m.ty, 1
		if sur_age() >= SUR_TIMES[g_sur.kind].hit do hs_rest(m)
	} else if m.thrown { // christmas.odin
		from, to, r := hs_throw(m)
		if t < XM_HIT {
			old_clip := dl.clip
			dl.clip = {}
			defer dl.clip = old_clip
			_, _, s0 := hs_pose(m, 0)
			k := hs_smooth(clamp(t / XM_PACK, 0, 1))
			s = s0 * (1 - 0.8 * k)
			mid := from + {0, 5 * k}
			x, y = mid.x - (from.x - m.src_x) / s0 * s, mid.y - (from.y - m.src_mid + m.lh * 0.5 * s0) / s0 * s
			m.now, m.now_x, m.now_y = {x + (m.br.x - m.tx) * s, y + (m.br.y - m.ty) * s, m.br.w * s, m.br.h * s}, x, y
			xm_throw(dl, from, to, r, t, th, dt)
			if k >= 1 do return true
			veil = 1 - k
		} else {
			if !m.snowed {
				m.snowed = true
				m.hit = xm_hit(from, to, m.br)
				hs_rest(m)
			}
			x, y, s = hs_open(m, from, to, t - XM_HIT)
		}
	} else if m.reduce {
		x, y, s = m.tx, m.ty, 1
		alpha = hs_smooth(clamp(t / dur, 0, 1))
	} else {
		x, y, s = hs_pose(m, t)
		// At rest: within half a Retina pixel of where it lands, and of its bubble's size.
		if math.hypot(x - m.tx, y - m.ty) < 0.25 && abs(1 - s) * max(m.br.w, m.br.h) < 0.25 do hs_rest(m)
		px, py, _ := hs_pose(m, max(0, t - HS_SHUTTER))
		smear = {x - px, y - py}
		if l := math.hypot(smear.x, smear.y); l > HS_SMEAR_MAX do smear *= HS_SMEAR_MAX / l
	}
	// The bubble, grown from nothing round the prompt's own letters; a waiting message has its own already.
	k := m.reduce ? 1 : clamp(t / (HS_DUR * 0.55), 0, 1)
	waited := m.from_pt > 0
	if m.thrown do k = t < XM_HIT ? 0 : 1 // the ball, then the bubble
	if m.world do k = 1
	box_a := m.world ? sur_bubble_a(hs_lines(m)) : m.reduce ? alpha : waited ? 1 : hs_smooth(k)
	wait_fill := theme_skin(th).id != .Default ? SKIN_WAIT_FILL : 0 // a waiting one's own (skin.odin)
	fill_a := m.world ? box_a : m.reduce ? alpha : waited && m.from_filled ? 1 : waited ? wait_fill + (1 - wait_fill) * hs_smooth(k) : hs_smooth(k)
	b := m.br
	box := Rect{x + (b.x - m.tx) * s * sq.x, y + (b.y - m.ty) * s * sq.y, b.w * s * sq.x, b.h * s * sq.y}
	if slung {
		whole := box
		box, box_a, fill_a = hs_slung_box(m, t, whole), 1, 1
		open := [2]f32{box.w / max(whole.w, 1), box.h / max(whole.h, 1)} // the words open out with it
		mid := [2]f32{whole.x + whole.w * 0.5, whole.y + whole.h * 0.5}
		x, y = mid.x + (x - mid.x) * open.x, mid.y + (y - mid.y) * open.y
		sq *= open
	}
	if !m.reduce && !slung && !m.thrown && !m.world && !m.snowed {
		lx, ly, _ := hs_pose(m, max(0, t - min(dt, 0.05)))
		m.snowed = math.hypot(x - m.tx, y - m.ty) < 8
		xm_carry(box, {x - lx, y - ly}, m.snowed)
	}
	m.now, m.now_x, m.now_y = box, x, y
	skin_fill, skin_bord, skin_rad := hs_bubble_style(th)
	bord := skin_bord
	ink := th.text
	dashed := waited && !m.from_filled && !m.reduce ? 1 - hs_smooth(k) : 0 // it waited in dashes (queue_chat.odin)
	if m.wait_look { // over the chat it is solid; a dashed outline once it is in its place
		set := m.reduce ? 1 : hs_smooth(clamp((slung ? home : t / HS_DUR) * 2 - 1, 0, 1))
		fill_a *= 1 - set * (1 - wait_fill)
		dashed = set
		bord = th.border_strong
		quiet := skin_waiting_ink(th)
		ink = mix_rgb(th.text, quiet, set, th.text[3] + (quiet[3] - th.text[3]) * set)
	}
	fill := skin_fill
	if slung do fill = hs_slung_fill(t, home, th)
	fill[3] *= fill_a
	bord[3] *= box_a
	sp := theme_skin(th)
	wait_r := skin_bubble_radius(th, SPLIT_BUBBLE_R)
	r0 := waited ? wait_r : (sp.id != .Default ? min(sp.input_radius, f32(22)) : f32(22))
	old_clip := dl.clip
	clip := m.thrown && t >= XM_HIT ? m.view : Rect{} // it is in its place: under the header and the composer
	if m.thrown && t >= XM_HIT {
		over := box.y > clip.y ? max(clip.y - box.y + XM_SPLAT, 0) : 0 // the snow, not cut off flat over the chat's first message
		dl.clip = {clip.x, clip.y - over, clip.w, clip.h + over}
		xm_splat(dl, box, skin_rad, t - XM_HIT, m.hit, th)
	}
	dl.clip = clip
	lo := dl.count
	if box_a > 0.002 {
		if slung do r0 = min(box.h * 0.5, r0)
		rad := r0 + ((m.wait_look ? wait_r : skin_rad) - r0) * (slung ? home : hs_smooth(k))
		dash := qchat_edge(th)
		dash[3] *= box_a * dashed
		bord[3] *= 1 - dashed
		draw_rect(dl, box, fill, rad, bord, 1)
		draw_dashed_outline(dl, box, rad, dash)
	}
	if slung do hs_slung_arrow(m, dl, box, t, th)

	// The words: laid out as they land, then scaled and moved with the bubble.
	n0 := dl.count
	ink[3] *= alpha
	if !user_bubble_plain(m.raw) { // with what it quotes
		look := th^
		look.text = ink
		user_bubble_draw_content(dl, m.br, m.raw, m.text, m.atts, 0, m.tx, m.ty, m.max_w, m.pt, m.lh, m.fold, &look)
		if alpha < 1 do for &q in dl.quads[n0:dl.count] do q.a = min(q.a, alpha)
	} else {
		ictx := inline_ctx_set(inline_ctx_make(th, m.atts))
		user_text_layout(dl, m.text, m.tx, m.ty, m.max_w, m.pt, m.lh, ink, th)
		inline_ctx_restore(ictx)
	}
	if m.fold.shown_h < m.fold.full_h { // a long one lands short (user_fold.odin)
		f := user_fold_fade({}, m.ty + m.fold.shown_h)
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
		user_fold_row_draw(dl, m.tx, f.y1, false, -1e6, -1e6, row, row)
	}
	dl.clip = old_clip
	streak := math.hypot(smear.x, smear.y) > 0.05
	split := clamp(math.hypot(smear.x, smear.y) / HS_SPLIT_AT, 0, 1)
	for &q in dl.quads[n0:dl.count] {
		q.x = x + (q.x - m.tx) * s * sq.x
		q.y = y + (q.y - m.ty) * s * sq.y
		q.w *= s * sq.x
		q.h *= s * sq.y
		q.a *= veil
		q.border_a *= veil
		q.clip_x, q.clip_y, q.clip_w, q.clip_h = clip.x, clip.y, clip.w, clip.h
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
	if m.world {
		_, _, s0 := hs_pose(m, 0)
		inner := [2]f32{b.w - (m.tx - b.x) * 2, b.h - (m.ty - b.y) * 2}
		from := [2]f32{m.src_x + inner.x * 0.5 * s0, m.src_mid + (inner.y - m.lh) * 0.5 * s0}
		sur_note(dl, lo, n0, b, from, m.tx, m.ty, m.lh, skin_rad)
	}
	return true
}

// Launched from the send button (slingshot.odin): the bubble, small, along the way it was aimed.
@(private = "file")
hs_slung :: proc(m: ^Hs_Move, t: f32) -> (x, y, s, home: f32, sq, smear: [2]f32) {
	f := &m.sling
	to := [2]f32{m.br.x + m.br.w * 0.5, m.br.y + m.br.h * 0.5}
	c: [2]f32
	c, home = sling_at(f, t, to)
	s = sling_scale({m.br.w, m.br.h})
	s += (1 - s) * home
	sq = sling_squash(f, c, {m.br.w, m.br.h} * s * 0.5)
	sq += (1 - sq) * home
	was, _ := sling_at(f, max(0, t - HS_SHUTTER), to)
	smear = c - was
	far := HS_SMEAR_MAX * 0.3 * s // short on small words, or a flat stretch of the way strikes them through
	if l := linalg.length(smear); l > far do smear *= far / l
	hs_slung_hits(m, t)
	return c.x + (m.tx - to.x) * s * sq.x, c.y + (m.ty - to.y) * s * sq.y, s, home, sq, smear
}

// One tap for each wall, on the frame it is hit.
@(private = "file")
hs_slung_hits :: proc(m: ^Hs_Move, t: f32) {
	f := &m.sling
	for f.hits < f.leg_n - 1 && t >= SLING_SNAP + f.legs[f.hits + 1].t {
		f.hits += 1
		if m.pointer do haptic(.Generic)
	}
}

// It leaves as the button and opens out into the bubble on its way.
SLING_OPEN :: f32(0.11)

@(private = "file")
hs_slung_box :: proc(m: ^Hs_Move, t: f32, box: Rect) -> Rect {
	k := hs_smooth(clamp(t / SLING_OPEN, 0, 1))
	c := [2]f32{box.x + box.w * 0.5, box.y + box.h * 0.5}
	d := composer_btn_h(g_app.size_tier)
	w, h := d + (box.w - d) * k, d + (box.h - d) * k
	return {c.x - w * 0.5, c.y - h * 0.5, w, h}
}

// Matches the resting user bubble color, border, and radius in chat_stream.odin across all skins
// so the send flight never snaps/replaces its fill or corner radius on landing.
@(private = "file")
hs_bubble_style :: proc(th: ^Theme) -> (fill, bord: Color, rad: f32) {
	if sp := theme_skin(th); sp.id != .Default {
		return sp.user_bubble_bg, sp.user_bubble_border, skin_bubble_radius(th, USER_BUBBLE_R)
	}
	return surface_color(th, 2), th.border, USER_BUBBLE_R
}

@(private = "file")
hs_slung_fill :: proc(t, home: f32, th: ^Theme) -> Color { // solid in the air: it passes over words
	s, _, _ := hs_bubble_style(th)
	return mix_rgb(th.primary_bg, s, hs_smooth(clamp(t / SLING_OPEN * 1.4, 0, 1)), 1 + (s[3] - 1) * home * home * home * home)
}

// The button's arrow, gone by the time it is a bubble.
@(private = "file")
hs_slung_arrow :: proc(m: ^Hs_Move, dl: ^Draw_List, box: Rect, t: f32, th: ^Theme) {
	k := hs_smooth(clamp(t / SLING_OPEN * 1.6, 0, 1))
	if k >= 1 do return
	ink := th.primary_fg
	ink[3] *= 1 - k
	v := m.sling.legs[0].v
	sling_draw_arrow(dl, {box.x + box.w * 0.5, box.y + box.h * 0.5}, math.atan2(v.x, -v.y), ink)
}

// A follow-up in the air before the daemon has shown its message: the same bubble without its words.
@(private = "file")
hs_sling_ahead :: proc(m: ^Hs_Move, dl: ^Draw_List, th: ^Theme, dt: f32) -> bool {
	f, t := &m.sling, m.t
	m.t += min(dt, 0.05)
	c, _ := sling_at(f, t, {})
	half := f.size * sling_scale(f.size) * 0.5
	half *= sling_squash(f, c, half)
	box := hs_slung_box(m, t, {c.x - half.x, c.y - half.y, half.x * 2, half.y * 2})
	hs_slung_hits(m, t)
	sling_draw_hits(dl, f, t, th)
	left := hs_smooth(clamp((SLING_SNAP + f.air - t) / 0.1, 0, 1)) // nothing to land in: it goes
	_, skin_bord, skin_rad := hs_bubble_style(th)
	fill, bord := hs_slung_fill(t, 0, th), skin_bord
	fill[3] *= left
	bord[3] *= left
	draw_rect(dl, box, fill, min(box.h * 0.5, skin_rad), bord, 1)
	hs_slung_arrow(m, dl, box, t, th)
	return true
}

// A thrown message (christmas.odin): the ball starts at the middle of its words in the composer and
// hits the middle of its bubble; r: its size.
@(private = "file")
hs_throw :: proc(m: ^Hs_Move) -> (from, to: [2]f32, r: f32) {
	_, _, s0 := hs_pose(m, 0)
	w, h := m.br.w - (m.tx - m.br.x) * 2, m.br.h - (m.ty - m.br.y) * 2
	from = {m.src_x + clamp(w * 0.5 * s0, 6, 240), m.src_mid + clamp((h - m.lh) * 0.5 * s0, 0, 60)}
	to = {m.br.x + m.br.w * 0.5, m.br.y + m.br.h * 0.5}
	return from, to, clamp(9 + math.sqrt(max(w * h, 0)) * 0.035, 11, 17)
}

// It hit `e` seconds ago: the bubble springs open and is knocked the way it was going.
@(private = "file")
hs_open :: proc(m: ^Hs_Move, from, to: [2]f32, e: f32) -> (x, y, s: f32) {
	small := min(0.45, 90 / max(m.br.w, 1))
	s = 1 - small * math.exp(-e * 17) * math.cos(e * 22)
	way: f32 = to.x < from.x ? -1 : 1
	knock := 7 * math.exp(-e * 13) * math.sin(e * 24)
	return to.x + (m.tx - to.x) * s + way * knock * 0.7, to.y + (m.ty - to.y) * s + knock, s
}

// The prompt has come to rest in its bubble: one tap, if the pointer sent it.
@(private = "file")
hs_rest :: proc(m: ^Hs_Move) {
	if m.felt || m.reduce || !m.pointer do return
	m.felt = true
	haptic(.Generic)
}

@(private = "file")
hs_smooth :: proc(x: f32) -> f32 { return x * x * (3 - 2 * x) }
