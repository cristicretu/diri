package diri

import "core:encoding/json"
import "core:hash"
import "core:math"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// From the phone to the Mac: what was just sent there arrives here.
//
// A message sent on the phone comes up from the bottom of the chat into its place, the way one sent
// here leaves the composer (home_send.odin), and the welcome wave's rim light (shader.metal, kind 20)
// runs once round its edge from below. An approval or a question answered on the phone keeps its card
// for a moment with the answer marked, so what was picked can be seen before the card goes. Each
// comes with one quiet double knock (notify_synth.odin).
//
// The daemon tells the app just before it does the thing (phone_chat_do), so nothing waits for this:
// the agent has the message or the answer already. A chat that isn't on screen, or a window that is
// covered, gets nothing.
//
// Cost. While something arrives: its own quads moved, one more for the light, every frame for under a
// second. Otherwise a few compares a frame, and no wakes. Reduce Motion: a short fade, no travel, no light.
// ═════════════════════════════════════════════════════════════════════════════

PH_DUR :: f32(0.42) // the way up
PH_DUR_LIGHT :: f32(0.95) // the light has gone by then
PH_LIGHT :: f32(0.8) // at its brightest
PH_DUR_STILL :: f32(0.22) // Reduce Motion's fade
PH_RISE_MIN, PH_RISE_MAX :: f32(28), f32(150) // points it comes up
PH_LATE :: f64(2) // seconds: one the daemon shows later than this is just there
PH_CARD_HOLD :: f32(0.40) // an answered card stays this long …
PH_CARD_OUT :: f32(0.22) // … and is gone after this
PH_CARD_SINK :: f32(8) // points it goes down as it goes
PH_MAX :: 4
PH_KNOCK_GAP :: f64(0.9) // seconds between a knock and any other sound

Phone_Hand :: struct {
	on:    bool,
	tid:   u64,
	jid:   u64, // the message's journal id
	heard: f64, // elapsed_sec when the daemon said so
	shown: bool, // drawn at least once
	seen:  bool, // drawn this frame
	t:     f32, // seconds since first drawn
	rise:  f32, // points, fixed when first drawn
	// This frame:
	lift:   bool, // drawn in its place, not yet moved
	q0:     i32,
	br:     Rect,
	radius: f32,
}

Phone_Card_Kind :: enum u8 {
	Approval,
	Question,
}

// The last card drawn, as it is in the frame's list.
Phone_Card_Rec :: struct {
	tid, id: u64,
	quads:   [^]Quad,
	lo, hi:  i32,
	age:     int, // frames since
	page:    int, // a question's: which one of its card is showing,
	words:   [FF_ASK_MAX_OPTS]u64, // what its options say
	multi:   bool,
}

Phone_Hands :: struct {
	list:    [PH_MAX]Phone_Hand,
	n:       int, // how many are on
	rec:     [Phone_Card_Kind]Phone_Card_Rec,
	// The card that was answered.
	card_on: bool,
	card:    []Quad, // heap
	card_t:  f32,
	card_r:  Rect,
	tid:     u64, // its chat
	drawn:   bool, // this frame
	pick_r:  [FF_ASK_MAX_OPTS]Rect, // the rows that were picked, and where their numbers were
	chip_r:  [FF_ASK_MAX_OPTS]Rect,
	pick_n:  int,
	knocked: f64, // elapsed_sec
}

g_ph: Phone_Hands
// The renderer's "before": what comes from the phone is just there.
g_phone_hand_off: bool

@(private = "file")
ph_key :: proc(s: string) -> u64 {return hash.fnv64a(transmute([]u8)s)}

@(private = "file")
ph_smooth :: proc(x: f32) -> f32 {
	t := clamp(x, 0, 1)
	return t * t * (3 - 2 * t)
}

// ── The daemon's side ────────────────────────────────────────────────────────

// phone_chat_do, before the message or the answer goes in: the app hears of it first.
phone_hand_tell_message :: proc(d: ^Daemon, tid, jid: string) {
	if !phone_app_connected(d) do return
	sb := strings.builder_make(context.temp_allocator)
	phone_row_str(&sb, "msg", jid)
	_ = phone_tell_app(d, "arrived", "id", tid, strings.to_string(sb))
}

phone_hand_tell_answer :: proc(d: ^Daemon, tid, item: string, picks: []string) {
	if !phone_app_connected(d) do return
	sb := strings.builder_make(context.temp_allocator)
	phone_row_str(&sb, "item", item)
	strings.write_string(&sb, `,"picks":[`)
	for p, i in picks {
		if i > 0 do strings.write_byte(&sb, ',')
		phone_json_str(&sb, p)
	}
	strings.write_byte(&sb, ']')
	_ = phone_tell_app(d, "answered", "id", tid, strings.to_string(sb))
}

// ── The app's side ───────────────────────────────────────────────────────────

// phone_app_apply, for row `idx`.
phone_hand_apply :: proc(app: ^App_State, idx: int, o: json.Object) {
	if g_phone_hand_off || idx < 0 || !is_agent_visible(app, idx) || !phone_hand_watched() do return
	tid := agent_id(&app.agents[idx])
	if msg := json_obj_str(o, "msg", ""); len(msg) > 0 {
		phone_hand_message(app, tid, msg)
		return
	}
	picks: [dynamic]string
	picks.allocator = context.temp_allocator
	arr, _ := o["picks"].(json.Array)
	for v in arr do if s, ok := v.(json.String); ok do append(&picks, string(s))
	if phone_hand_answered(tid, json_obj_str(o, "item", ""), picks[:]) do phone_hand_knock(app, idx)
}

// Whether the window can be seen at all.
@(private = "file")
phone_hand_watched :: proc() -> bool {
	br := alert_bridge(&g_alerts)
	return !g_ss.on && (br.window_seen == nil || br.window_seen())
}

phone_hand_message :: proc(app: ^App_State, tid, jid: string) {
	at := 0
	for h, i in g_ph.list {
		if !h.on {
			at = i
			break
		}
		if h.heard < g_ph.list[at].heard do at = i // full: the oldest is just there
	}
	if !g_ph.list[at].on do g_ph.n += 1
	g_ph.list[at] = {on = true, tid = ph_key(tid), jid = ph_key(jid), heard = app.elapsed_sec}
}

// The chat asks for each of the person's messages before drawing it. nil: draw it as it is.
phone_hand_for :: proc(app: ^App_State, tid, jid: string) -> ^Phone_Hand {
	if g_ph.n == 0 || len(jid) == 0 do return nil
	k := ph_key(jid)
	for &h in g_ph.list {
		if !h.on || h.jid != k || h.tid != ph_key(tid) do continue
		if !h.shown && app.elapsed_sec - h.heard > PH_LATE do return nil
		return &h
	}
	return nil
}

// Where it is at `t`: points below its place, and how much of it is there.
phone_hand_pose :: proc(t, rise: f32, still: bool) -> (dy, alpha: f32) {
	if still do return 0, ph_smooth(t / PH_DUR_STILL)
	p := wave_bezier(0.25, 0.8, 0.25, 1.0, clamp(t / PH_DUR, 0, 1))
	return rise * (1 - p), ph_smooth(t / (PH_DUR * 0.4))
}

// The rim light at `t`: up as it lands, then out.
phone_hand_light :: proc(t: f32) -> f32 {
	return ph_smooth((t - 0.06) / 0.24) * (1 - ph_smooth((t - 0.38) / (PH_DUR_LIGHT - 0.38)))
}

// The message was drawn in its place, from quad `q0` on, its bubble at `br`. `view`: the chat's viewport.
phone_hand_note :: proc(app: ^App_State, h: ^Phone_Hand, tid: string, q0: i32, br: Rect, radius: f32, view: Rect) {
	if h.seen do return // a chat drawn twice: once is enough
	if !h.shown {
		if br.y >= view.y + view.h || br.y + br.h <= view.y do return // scrolled away
		h.shown = true
		h.rise = clamp(view.y + view.h - br.y, PH_RISE_MIN, PH_RISE_MAX)
		phone_hand_knock(app, find_agent_idx_by_id(app, tid))
	}
	h.seen, h.lift = true, true
	h.q0, h.br, h.radius = q0, br, radius
}

// The chat is drawn: the message goes where it is now, and what is under it with it, so that it doesn't
// pass through the reply that is starting there.
phone_hand_lift :: proc(dl: ^Draw_List, th: ^Theme) {
	if g_ph.n == 0 do return
	for &h in g_ph.list {
		if !h.on || !h.lift do continue
		h.lift = false
		dy, alpha := phone_hand_pose(h.t, h.rise, g_marks_still)
		if dy > 0.01 || alpha < 0.999 {
			for &q in dl.quads[h.q0:dl.count] do phone_hand_shift(&q, dy, alpha, dl.clip, dl.fade)
			h.br.y += dy
			for &o in g_ph.list do if o.on && o.lift && o.q0 > h.q0 do o.br.y += dy
		}
		if !g_marks_still do phone_hand_rim(dl, h.br, h.radius, h.t, th)
	}
}

// What the quad is cut to moves along, but never past `clip`.
@(private = "file")
phone_hand_shift :: proc(q: ^Quad, dy, alpha: f32, clip: Rect, fade: Scroll_Fade) {
	q.y += dy
	q.a *= alpha
	q.border_a *= alpha
	if q.clip_w > 0 && (q.clip_y != clip.y || q.clip_h != clip.h) {
		y0, y1 := q.clip_y + dy, q.clip_y + q.clip_h + dy
		if clip.h > 0 do y0, y1 = max(y0, clip.y), min(y1, clip.y + clip.h)
		q.clip_y, q.clip_h = y0, y1 - y0
		if y1 <= y0 do q.a, q.border_a, q.clip_h = 0, 0, 1 // all of it is still under the edge
	}
	if q.fade_size > 0 && q.fade_y1 != fade.y1 do q.fade_y1 += dy // a long message's own (user_fold.odin)
}

// The light comes in at the bottom edge and goes up round the sides.
@(private = "file")
phone_hand_rim :: proc(dl: ^Draw_List, r: Rect, radius, t: f32, th: ^Theme) {
	level := phone_hand_light(t) * PH_LIGHT
	if level <= 0.002 || r.w < 1 || r.h < 1 do return
	up := ph_smooth((t - 0.10) / 0.40)
	m := BREATH_MARGIN
	tint := th.text
	draw_push(dl, Quad{
		x = r.x - m, y = r.y - m, w = r.w + 2 * m, h = r.h + 2 * m,
		r = tint[0], g = tint[1], b = tint[2], a = level,
		border_g = r.h * (0.5 - up), border_b = max(r.w, r.h) * (0.12 + 0.68 * up),
		corner_radius = min(radius, r.h * 0.5), border_width = 4, shadow_blur = m,
		kind = BREATH_KIND,
		u0 = t, u1 = t,
		v0 = th.dark ? 1 : 0, v1 = th.dark ? 1 : 0,
	})
}

// ── The answered card ────────────────────────────────────────────────────────

// The card asking `id` was just drawn, from quad `lo` on. A question's `page` and options are kept too:
// they are gone from the state by the time its answer is heard of.
phone_hand_card_rec :: proc(dl: ^Draw_List, kind: Phone_Card_Kind, tid, id: string, lo: i32, page := 0, spec: ^FF_Ask_Spec = nil) {
	r := &g_ph.rec[kind]
	r^ = {tid = ph_key(tid), id = ph_key(id), quads = dl.quads, lo = lo, hi = dl.count, page = page}
	if spec == nil do return
	r.multi = spec.multi
	for o, i in spec.options do if i < len(r.words) do r.words[i] = ph_key(o.title)
}

// Last frame's list still has the card: it is copied out before the state without it is drawn.
@(private = "file")
phone_hand_answered :: proc(tid, id: string, picks: []string) -> bool {
	kind: Phone_Card_Kind
	rec: Phone_Card_Rec
	for r, k in g_ph.rec do if r.age == 1 && r.hi > r.lo && r.tid == ph_key(tid) && r.id == ph_key(id) do kind, rec = k, r
	if rec.age == 0 do return false
	hit := kind == .Approval ? &g_perm_ui.card_hit : &g_ask_ui.hit
	if hit.card_r.w <= 0 do return false
	phone_hand_card_end()
	g_ph.card_on, g_ph.card_t = true, 0
	g_ph.card_r, g_ph.tid = hit.card_r, rec.tid
	for i in 0 ..< hit.opt_n {
		if !phone_hand_picked(&rec, kind, i, hit.opt_n, picks) do continue
		if hit.opt_r[i].y < hit.list_r.y - 1 || hit.opt_r[i].y + hit.opt_r[i].h > hit.list_r.y + hit.list_r.h + 1 do continue // scrolled out of the card
		g_ph.pick_r[g_ph.pick_n], g_ph.chip_r[g_ph.pick_n] = hit.opt_r[i], hit.chip_r[i]
		g_ph.pick_n += 1
	}
	g_ph.card = make([]Quad, int(rec.hi - rec.lo))
	copy(g_ph.card, rec.quads[rec.lo:rec.hi])
	g_ph.rec[kind] = {}
	return true
}

// Whether the card's row `i` of `n` is what was answered: an approval's decision, or the words of an
// option of the question it shows.
@(private = "file")
phone_hand_picked :: proc(rec: ^Phone_Card_Rec, kind: Phone_Card_Kind, i, n: int, picks: []string) -> bool {
	if rec.page >= len(picks) do return false
	pick := picks[rec.page]
	if kind == .Approval {
		switch pick {
		case "allow":  return i == 0
		case "always": return i == 1 && n == 3
		case "deny":   return i == n - 1
		}
		return false
	}
	if ph_key(pick) == rec.words[i] do return true
	if rec.multi do for part in strings.split_iterator(&pick, ", ") do if ph_key(part) == rec.words[i] do return true
	return false
}

phone_hand_card_end :: proc() {
	delete(g_ph.card)
	g_ph.card = nil
	g_ph.card_on, g_ph.pick_n = false, 0
}

// How much of the answered card is there at `t`, and how far down it is.
phone_hand_card_pose :: proc(t: f32, still: bool) -> (dy, alpha: f32) {
	out := ph_smooth((t - PH_CARD_HOLD) / PH_CARD_OUT)
	return still ? 0 : PH_CARD_SINK * out, 1 - out
}

// After the cards of the chat `tid`. `next`: another one is waiting in its place, so this one goes at once.
phone_hand_card_draw :: proc(dl: ^Draw_List, tid: string, next: bool, th: ^Theme, dt: f32) -> bool {
	if !g_ph.card_on do return false
	if next do g_ph.card_t = max(g_ph.card_t, PH_CARD_HOLD)
	t := g_ph.card_t
	if t >= PH_CARD_HOLD + PH_CARD_OUT || ph_key(tid) != g_ph.tid {
		phone_hand_card_end()
		return false
	}
	g_ph.card_t += dt
	g_ph.drawn = true
	dy, alpha := phone_hand_card_pose(t, g_marks_still)
	mark := g_marks_still ? 1 : ph_smooth(t / 0.12)
	q0 := dl.count
	old_clip, old_fade := dl.clip, dl.fade
	dl.clip, dl.fade = {}, {}
	for q, i in g_ph.card {
		if dl.count >= dl.cap do break
		q := q
		for c in g_ph.chip_r[:g_ph.pick_n] do if i > 0 && rect_contains(c, q.x + q.w * 0.5, q.y + q.h * 0.5) && q.w <= c.w + 4 { // the row's number gives way to the mark
			q.a *= 1 - mark
			q.border_a *= 1 - mark
		}
		dl.quads[dl.count] = q
		dl.count += 1
	}
	for k in 0 ..< g_ph.pick_n {
		row, chip := g_ph.pick_r[k], g_ph.chip_r[k]
		fill, disc, ink := th.active_fill, th.primary_bg, th.primary_fg
		fill[3] *= mark
		disc[3] *= mark
		ink[3] *= mark
		draw_rect(dl, row, fill, min(FF_ASK_ROW_RADIUS, row.h * 0.5))
		d := min(chip.w, 20) * (g_marks_still ? 1 : 0.7 + 0.3 * mark)
		dot := Rect{chip.x + (chip.w - d) * 0.5, chip.y + (chip.h - d) * 0.5, d, d}
		draw_rect(dl, dot, disc, d * 0.5)
		draw_ui_icon(dl, .Check, dot.x + d * 0.5, dot.y + d * 0.5, 11, ink)
	}
	if !g_marks_still do phone_hand_rim(dl, g_ph.card_r, FF_ASK_CARD_RADIUS, t, th)
	for &q in dl.quads[q0:dl.count] {
		q.y += dy
		if q.clip_w > 0 do q.clip_y += dy
		q.a *= alpha
		q.border_a *= alpha
	}
	dl.clip, dl.fade = old_clip, old_fade
	return true
}

// ── The knock ────────────────────────────────────────────────────────────────

phone_hand_knock :: proc(app: ^App_State, idx: int) {
	if !app.alerts_on || notify_quiet_now(app.notify.quiet) do return
	br := alert_bridge(&g_alerts)
	choice := app.notify.sounds[notify_event_slot(.Finished)]
	if choice == 0 || br.sound_off() || (app.notify.bg_only && br.app_active()) do return
	if g_ph.knocked > 0 && app.elapsed_sec - g_ph.knocked < PH_KNOCK_GAP do return
	g_ph.knocked = app.elapsed_sec
	name := notify_sound_name(choice)
	if _, ours := notify_sound_voice(choice); !ours do name = NOTIFY_SOUND_NAMES[Notify_Voice.Rosewood] // one of macOS's: it can't knock
	notify_bridge_play_cue(br, {name = name, knock = true, pan = agent_stereo_pan(app, idx)})
}

// End of app_frame. Returns whether something is still on its way.
phone_hand_frame_end :: proc(app: ^App_State, dt: f32) -> (anim: bool) {
	for &r in g_ph.rec do r.age = min(r.age + 1, 2)
	if g_ph.card_on && !g_ph.drawn do phone_hand_card_end() // its chat is off screen
	g_ph.drawn = false
	if g_ph.n == 0 do return false
	for &h in g_ph.list {
		if !h.on do continue
		if h.seen {
			h.seen = false
			h.t += dt
			if h.t < (g_marks_still ? PH_DUR_STILL : PH_DUR_LIGHT) {
				anim = true
				continue
			}
		} else if !h.shown && app.elapsed_sec - h.heard <= PH_LATE do continue // the state with it is on its way, and wakes us
		h.on = false
		g_ph.n -= 1
	}
	return
}

phone_hand_reset :: proc() {
	phone_hand_card_end()
	g_ph = {}
}
