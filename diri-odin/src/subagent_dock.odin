package diri

import "core:fmt"
import "core:hash"
import "core:math"
import "core:strings"

// ── Subagent dock ────────────────────────────────────────────────────────────
//
// A thread's subagents live in one place that does not scroll away: a line just above the
// composer with a face per subagent and the counts ("3 working · 1 failed"), which opens a sheet
// listing them. The reply that started them keeps one quiet line that opens the same sheet.
//
// What the line counts: every subagent of the current turn (messages after the last thing the
// person sent), plus any still running from an earlier turn. It shows while one is working,
// failed or stopped; once only finished ones are left it goes when the turn ends (their results
// are in the reply). Failed and stopped ones stay until the person sends the next message.
//
// Faces are one quad each (shader kind 23): a flat disc of two tones in a few big warped bands
// or blobs, both picked from the subagent's id, the tones spread round the model's colour. A
// face's pattern moves on only when its subagent records a step: eased to an end on a shared
// 400 ms grid, so a step costs two frames and faces moving together share them. It flows
// continuously only while the sheet is open. Reduce Motion holds them still. Collapsed and idle
// the dock asks for no frames. While it shows, the replies it covers drop their own line.

SUB_DOCK_H :: f32(28.0)
SUB_DOCK_GAP :: f32(2.0)
SUB_DOCK_FACE :: f32(18.0)
SUB_DOCK_FACE_STEP :: f32(22.0) // 4 pt apart: separate faces, not a pile of coins
SUB_DOCK_MAX_FACES :: 5
SUB_SHEET_W :: f32(460.0)
SUB_SHEET_DETAIL_W :: f32(560.0)
SUB_SHEET_DETAIL_HEAD_H :: f32(46.0)
SUB_SHEET_ROW_H :: f32(54.0)
SUB_SHEET_DONE_ROW_H :: f32(40.0)
SUB_SHEET_FOLD_H :: f32(34.0)
SUB_SHEET_CHILD_H :: f32(20.0)
SUB_SHEET_MAX_CHILDREN :: 8
FACE_EASE_SECS :: 0.6
FACE_EASE_HZ :: f64(2.5) // eases are drawn on one shared 400 ms grid: two frames per step
FACE_EASE_MIN_SECS :: 0.2
FACE_STEP :: f32(0.15) // small enough that each of those two frames moves the pattern under a pixel
SUB_SHEET_OPEN_SECS :: f32(0.2)
SUB_SHEET_CLOSE_SECS :: f32(0.15)

Sub_Dock_Counts :: struct {
	working, failed, stopped, done: int,
}

Sub_Dock_Item :: struct {
	mi, ri: int,
	st:     Subagent_Status,
}

// A face's flow: its pattern moves FACE_STEP per recorded step, eased.
Face_Flow :: struct {
	children: int,
	from, to: f32,
	t0, t1:   f64, // app clock when the current ease began and when it ends
	init:     bool,
}

Sub_Dock_Hit :: struct {
	r:    Rect,
	mi:   int,
	ri:   int, // -1 = the "N done" fold
}

Sub_Dock :: struct {
	thread_key:  u64,
	open:        bool,
	open_t:      f32, // 0 closed .. 1 open (drawn with ease-out)
	src_mi:      int, // -1 = the dock's own set; else the sheet lists that message's subagents
	inspecting:  bool,
	inspect_mi:  int, // detail inspector mode for one subagent row
	inspect_ri:  int,
	back_r:      Rect,
	done_open:   bool,
	flow_t:      f32, // continuous flow clock, runs only while the sheet is open
	last_clock:  f64,
	flows:       map[u64]Face_Flow,
	cover_key:   u64,
	cover_after: int, // messages after this index are on the dock; max(int) = none
	summary_r:   Rect,
	sheet_r:     Rect,
	sheet_vp:    Rect,
	scroll:      Scroll_Area,
	hits:        [48]Sub_Dock_Hit,
	hit_count:   int,
	items:       [dynamic]Sub_Dock_Item,
	reply_hits:  [16]Sub_Dock_Hit, // the quiet lines in replies, set while drawing the chat
	reply_count: int,
}

g_sub_dock: Sub_Dock

// ── Pure rules (tested) ──────────────────────────────────────────────────────

// Index of the last message the person sent, or -1.
sub_dock_last_user :: proc(th: ^Store_Thread) -> int {
	#reverse for &m, i in th.messages do if m.from_user do return i
	return -1
}

// Whether a subagent at message `mi` in state `st` belongs on the dock.
sub_dock_counts_row :: proc(mi, last_user: int, st: Subagent_Status) -> bool {
	return st == .Running || mi > last_user
}

sub_dock_count_add :: proc(c: ^Sub_Dock_Counts, st: Subagent_Status) {
	switch st {
	case .Running: c.working += 1
	case .Failed:  c.failed += 1
	case .Stopped: c.stopped += 1
	case .Done:    c.done += 1
	}
}

// Whether the line shows. Finished-only goes with the turn; anything that needs a look stays.
sub_dock_visible :: proc(c: Sub_Dock_Counts, turn_working: bool) -> bool {
	if c.working > 0 || c.failed > 0 || c.stopped > 0 do return true
	return c.done > 0 && turn_working
}

// Advances a face's flow for a subagent with `children` recorded steps at app clock `now`.
// Returns the phase to draw and whether it is still easing (wants frames).
// A step that lands mid-ease joins it: the target moves on, the end stays (at least
// FACE_EASE_MIN_SECS away), so a run of steps is one ease, not one per step.
face_flow_update :: proc(f: ^Face_Flow, children: int, now: f64, still: bool) -> (phase: f32, easing: bool) {
	if !f.init {
		f.init = true
		f.children = children
		f.from = f32(children) * FACE_STEP
		f.to = f.from
		f.t0 = now - FACE_EASE_SECS
		f.t1 = now
	}
	if children > f.children {
		cur, moving := face_flow_at(f, now)
		f.from = cur
		f.to += f32(min(children - f.children, 3)) * FACE_STEP // a burst of steps moves it at most three
		f.children = children
		// Ends land on the shared frame grid, so the last eased frame is exactly the settled one.
		f.t1 = moving ? max(f.t1, face_grid_ceil(now + FACE_EASE_MIN_SECS)) : face_grid_ceil(now + 1.0 / FACE_EASE_HZ) // 400–800 ms, 600 on average
		f.t0 = now
	} else if children < f.children {
		f.children = children // the steps were rebuilt; keep where it is
	}
	if still {
		f.from = f.to
		f.t1 = now
		return f.to, false
	}
	return face_flow_at(f, now)
}

@(private = "file")
face_flow_at :: proc(f: ^Face_Flow, now: f64) -> (phase: f32, easing: bool) {
	if now >= f.t1 - 0.002 do return f.to, false
	u := f32(clamp((now - f.t0) / max(f.t1 - f.t0, 0.001), 0, 1))
	e := 1 - (1 - u) * (1 - u) * (1 - u) // ease-out
	return f.from + (f.to - f.from) * e, true
}

// Seconds until the next shared ease frame: every face eases on one 400 ms grid, so faces
// moving at once share frames.
face_grid_ceil :: proc(t: f64) -> f64 {
	g := 1.0 / FACE_EASE_HZ
	return math.ceil(t / g - 0.001) * g
}

face_ease_next :: proc(now: f64) -> f64 {
	g := 1.0 / FACE_EASE_HZ
	return (math.floor(now / g) + 1) * g - now
}

// A stable 0..1 seed from a subagent's id.
face_seed :: proc(id: string) -> f32 {
	h := hash.fnv32a(transmute([]u8)id)
	return f32(h & 0xFFFF) / 65536.0
}

// The model's tint for faces: Claude's orange, Codex's near-white (slate on light themes), Gemini's blue.
face_hue :: proc(p: Agent_Provider, dark: bool) -> Color {
	switch p {
	case .Claude: return rgba_hex(0xE07A52)
	case .Codex:  return dark ? rgba_hex(0xD9E2EE) : rgba_hex(0x7D8899)
	case .Gemini: return rgba_hex(0x6E9CF2)
	case .Grok:   return dark ? rgba_hex(0xE2E8F0) : rgba_hex(0x475569)
	case .Acp:    return dark ? rgba_hex(0xB9A6E8) : rgba_hex(0x8B76C9)
	}
	return rgba_hex(0xE07A52)
}

sub_error_color :: proc(th: ^Theme) -> Color {
	return th.dark ? rgba_hex(0xF87171) : rgba_hex(0xDC2626)
}

// ── Faces ────────────────────────────────────────────────────────────────────

Face_State :: enum u8 {
	Working = 0,
	Done    = 1,
	Failed  = 2,
}

face_state_for :: proc(st: Subagent_Status) -> Face_State {
	switch st {
	case .Running: return .Working
	case .Failed, .Stopped: return .Failed
	case .Done: return .Done
	}
	return .Done
}

// A face's two tones. Each subagent gets its own pair from its seed: hues spread round the
// model's colour (so Claude's are corals, ambers and roses, not one orange), one light and one
// deep. Done = two greys; failed = greys too, the crack carries the colour.
face_tones :: proc(hue: Color, seed: f32, state: Face_State, dark: bool) -> (a, b: Color) {
	if state != .Working {
		if dark do return oklch_color(0.66, 0.012, 250), oklch_color(0.47, 0.012, 250)
		return oklch_color(0.80, 0.010, 250), oklch_color(0.64, 0.012, 250)
	}
	lab := oklab_from_color(hue)
	C := max(math.sqrt(lab[1] * lab[1] + lab[2] * lab[2]), 0.06)
	h := math.atan2(lab[2], lab[1]) * (180.0 / math.PI)
	s2 := seed * 7.31 - math.floor(seed * 7.31)
	// Hues stay near the model's colour (±25°): the light tone leans warm, the deep one toward
	// red, so Claude's read as peach, coral, rose and terracotta rather than drifting to olive.
	hs := h + (seed - 0.5) * 50
	ha, hb := hs + 14, hs - 22
	la, lb := f32(0.84), f32(0.60)
	if !dark do la, lb = 0.82, 0.58
	if s2 > 0.6 do la, lb = lb + 0.04, la - 0.02 // some are mostly deep with light veins
	return oklch_color(la, C * 0.8, ha), oklch_color(lb, C * 1.05, hb)
}

// One quad: shader.metal / quad.shader kind 23. Colour = tone A, border.rgb = tone B (the crack's
// colour when failed), border.a = state, uv = (phase, seed).
draw_face :: proc(dl: ^Draw_List, cx, cy, d: f32, hue: Color, seed, phase: f32, state: Face_State, err: Color, dark: bool, alpha: f32 = 1) {
	if dl == nil do return
	ta, tb := face_tones(hue, seed, state, dark)
	if state == .Failed do tb = err
	draw_push(dl, Quad{
		x = cx - d * 0.5, y = cy - d * 0.5, w = d, h = d,
		r = ta[0], g = ta[1], b = ta[2], a = alpha,
		border_r = tb[0], border_g = tb[1], border_b = tb[2], border_a = f32(state),
		corner_radius = d * 0.5,
		shadow_blur = dark ? 1 : 0,
		kind = 23,
		u0 = phase, u1 = phase, v0 = seed, v1 = seed,
	})
}

@(private = "file")
dock_flow_key :: proc(thread_key: u64, id: string) -> u64 {
	return thread_key ~ hash.fnv64a(transmute([]u8)id)
}

// The phase for a row's face this frame; asks for eased frames while it moves.
@(private = "file")
dock_face_phase :: proc(r: ^Subagent_Row, st: Subagent_Status, still: bool) -> (phase: f32, easing: bool) {
	d := &g_sub_dock
	if d.flows == nil do d.flows = make(map[u64]Face_Flow)
	k := dock_flow_key(d.thread_key, r.id)
	f := d.flows[k]
	phase, easing = face_flow_update(&f, len(r.children), g_app.elapsed_sec, still || st != .Running)
	d.flows[k] = f
	if d.open_t > 0 && st == .Running && !still do phase += d.flow_t * 0.45
	return
}

// ── Collecting ───────────────────────────────────────────────────────────────

@(private = "file")
dock_row :: proc(th: ^Store_Thread, it: Sub_Dock_Item) -> ^Subagent_Row {
	if it.mi < 0 || it.mi >= len(th.messages) do return nil
	sm := subagents_for(&th.messages[it.mi], th.id, it.mi)
	if sm == nil || it.ri < 0 || it.ri >= len(sm.rows) do return nil
	return &sm.rows[it.ri]
}

// Fills g_sub_dock.items with what the dock (or the sheet opened from message `src`) lists.
sub_dock_collect :: proc(th: ^Store_Thread, src: int) -> Sub_Dock_Counts {
	d := &g_sub_dock
	clear(&d.items)
	c: Sub_Dock_Counts
	last_user := sub_dock_last_user(th)
	for &m, mi in th.messages {
		if m.from_user || (src >= 0 && mi != src) do continue
		sm := subagents_for(&m, th.id, mi)
		if sm == nil do continue
		live := thread_subagents_live(th, mi)
		for &r, ri in sm.rows {
			st := subagent_display_status(&r, live)
			if src < 0 && !sub_dock_counts_row(mi, last_user, st) do continue
			append(&d.items, Sub_Dock_Item{mi, ri, st})
			sub_dock_count_add(&c, st)
		}
	}
	return c
}

// Height the dock line takes above the composer stack (0 when hidden). Chat layout reserves it.
sub_dock_pad :: proc(th: ^Store_Thread) -> f32 {
	if th == nil do return 0
	c := sub_dock_collect(th, -1)
	vis := sub_dock_visible(c, thread_working(th))
	if !vis && len(th.team_id) > 0 {
		if tline, _, _ := team_visible_status_from_threads(g_app.client.state.threads[:], th.team_id); len(tline) > 0 {
			vis = true
		}
	}
	// While the line shows, it covers this turn's replies: their own line would only repeat it.
	g_sub_dock.cover_key = hash.fnv64a(transmute([]u8)th.id)
	g_sub_dock.cover_after = vis ? sub_dock_last_user(th) : max(int)
	return vis ? SUB_DOCK_H + SUB_DOCK_GAP : 0
}

// Whether message `mi`'s subagents are on the dock right now (its reply line then stays empty).
sub_dock_covers :: proc(thread_id: string, mi: int) -> bool {
	d := &g_sub_dock
	return d.cover_after != max(int) && mi > d.cover_after && d.cover_key == hash.fnv64a(transmute([]u8)thread_id)
}

// ── Summary line ─────────────────────────────────────────────────────────────

// "3 working · 1 failed · 2 done": only the non-zero parts.
sub_dock_summary_parts :: proc(c: Sub_Dock_Counts, loc: Locale, out: ^[4]string) -> int {
	n := 0
	add :: proc(out: ^[4]string, n: ^int, loc: Locale, id: Str_Id, v: int) {
		if v <= 0 do return
		s := tr(loc, id)
		if i := strings.index(s, "%d"); i >= 0 {
			s = fmt.tprintf("%s%d%s", s[:i], v, s[i + 2:])
		}
		out[n^] = s
		n^ += 1
	}
	add(out, &n, loc, .Sub_Dock_Working, c.working)
	add(out, &n, loc, .Sub_Dock_Failed, c.failed)
	add(out, &n, loc, .Sub_Dock_Stopped, c.stopped)
	add(out, &n, loc, .Sub_Dock_Done, c.done)
	return n
}

// Draws the line and, when open, the sheet. `stack_top` is the top of what already sits above the
// composer. Returns whether it needs another frame now.
sub_dock_draw :: proc(dl: ^Draw_List, th: ^Store_Thread, comp_r: Rect, stack_top: f32, top_limit: f32, provider: Agent_Provider, tm: ^Theme, mx, my: f32, blocked: bool) -> bool {
	d := &g_sub_dock
	d.hit_count = 0
	now := g_app.elapsed_sec
	dt := f32(clamp(now - d.last_clock, 0, 0.05))
	d.last_clock = now
	key := hash.fnv64a(transmute([]u8)th.id)
	if key != d.thread_key {
		d.thread_key = key
		d.open = false
		d.open_t = 0
		d.src_mi = -1
		d.inspecting = false
		d.inspect_mi = -1
		d.inspect_ri = -1
		d.done_open = false
		d.scroll = {}
	}
	still := sub_dock_still()
	c := sub_dock_collect(th, -1)
	vis := sub_dock_visible(c, thread_working(th))
	team_line := ""
	team_working := 0
	if len(th.team_id) > 0 {
		team_line, team_working, _ = team_visible_status_from_threads(g_app.client.state.threads[:], th.team_id)
		if !vis && len(team_line) > 0 do vis = true
	}
	anim := false
	d.summary_r = {}
	if !vis && d.src_mi < 0 {
		d.open = false
		d.open_t = 0
	}

	sm := size_metrics(g_app.size_tier)
	pt := sm.cap_pt + 0.5
	hue := face_hue(provider, tm.dark)
	err := sub_error_color(tm)
	ease_frames := false

	if vis {
		y := stack_top - SUB_DOCK_H
		x := comp_r.x + 16
		mid := y + SUB_DOCK_H * 0.5
		// Faces: the ones that need a look first, else the finished ones, at most five.
		nf := 0
		for pass in 0 ..< 2 {
			for it in d.items {
				if nf >= SUB_DOCK_MAX_FACES do break
				live := it.st != .Done
				if (pass == 0) != live do continue
				if pass == 1 && nf > 0 do break
				nf += 1
			}
		}
		parts: [4]string
		np := sub_dock_summary_parts(c, g_app.locale, &parts)
		team_only := false
		if np == 0 && len(team_line) > 0 {
			parts[0] = team_line
			np = 1
			team_only = true
		}
		tw: f32 = 0
		for p, i in parts[:np] do tw += measure_text(p, pt) + (i > 0 ? measure_text(" · ", pt) : 0)
		faces_w := nf > 0 ? SUB_DOCK_FACE + f32(nf - 1) * SUB_DOCK_FACE_STEP + 8 : 0
		hit := Rect{x - 8, y + 2, faces_w + tw + (team_only ? 16 : 32), SUB_DOCK_H - 4}
		if !team_only do d.summary_r = hit
		hov := !team_only && !blocked && rect_contains(hit, mx, my)
		// The window's own colour behind it, so chat text running under the stack never shows through.
		bg := tm.surfaces[0]
		bg[3] = 1
		draw_rect(dl, hit, bg, 10)
		if hov || (!team_only && d.open) do draw_rect(dl, hit, tm.hover_fill, 10)
		fi := 0
		for pass in 0 ..< 2 {
			for it in d.items {
				if fi >= nf do break
				live := it.st != .Done
				if (pass == 0) != live do continue
				if pass == 1 && fi > 0 do break
				r := dock_row(th, it)
				if r == nil do continue
				fx := x + SUB_DOCK_FACE * 0.5 + f32(fi) * SUB_DOCK_FACE_STEP
				ph, easing := dock_face_phase(r, it.st, still)
				if easing do ease_frames = true
				draw_face(dl, fx, mid, SUB_DOCK_FACE, hue, face_seed(r.id), ph, face_state_for(it.st), err, tm.dark)
				fi += 1
			}
		}
		tx := x + faces_w
		bl := mid + pt * 0.35
		for p, i in parts[:np] {
			if i > 0 do tx += draw_text(dl, " · ", tx, bl, pt, tm.text_muted)
			col := hov ? tm.text : tm.text_secondary
			if team_only {
				col = team_working > 0 ? tm.text_secondary : tm.text_muted
			} else {
				if p == parts[0] && c.working == 0 && c.failed == 0 && c.stopped == 0 do col = tm.text_muted
				if c.failed > 0 && i == (c.working > 0 ? 1 : 0) do col = err
			}
			tx += draw_text(dl, p, tx, bl, pt, col)
		}
		if !team_only {
			draw_ui_icon(dl, d.open ? .Chevron_Down : .Chevron_Up, tx + 10, mid, 10.5, hov ? tm.text : tm.text_muted)
		}
	}

	// Sheet: eases in over SUB_SHEET_OPEN_SECS, out over SUB_SHEET_CLOSE_SECS.
	target: f32 = d.open ? 1 : 0
	if d.open_t != target {
		step := dt / (d.open ? SUB_SHEET_OPEN_SECS : SUB_SHEET_CLOSE_SECS)
		if still do step = 1
		d.open_t = d.open ? min(1, d.open_t + step) : max(0, d.open_t - step)
		anim = true
	}
	if d.open_t > 0 {
		if d.open && !still do d.flow_t += dt
		anchor_y := vis ? stack_top - SUB_DOCK_H - 4 : stack_top - 6
		if sub_sheet_draw(dl, th, comp_r, anchor_y, top_limit, hue, err, tm, mx, my, blocked, still) do anim = true
	} else {
		d.sheet_r = {}
	}
	if ease_frames && !anim do diri_os_request_render_after(f64(face_ease_next(now)) * 1000.0 + 1)
	return anim
}

@(private = "file")
sub_dock_still :: proc() -> bool {
	when ODIN_TEST {
		return false
	} else {
		return diri_os_reduce_motion()
	}
}

// ── Sheet ────────────────────────────────────────────────────────────────────

@(private = "file")
sub_sheet_row_h :: proc(r: ^Subagent_Row, st: Subagent_Status, w: f32, tm: ^Theme) -> f32 {
	h := st == .Done ? SUB_SHEET_DONE_ROW_H : SUB_SHEET_ROW_H
	if !r.expanded do return h
	n := min(len(r.children), SUB_SHEET_MAX_CHILDREN)
	h += f32(n) * SUB_SHEET_CHILD_H
	if sub_report_adds(r, st) {
		smx := size_metrics(g_app.size_tier)
		h += 8 + words_layout_or_draw_metal(nil, r.report, false, 0, 0, max(40, w), smx, tm, false, "", "", 0, 0, true)
	}
	return h + 10
}

@(private = "file")
sub_sheet_draw_detail :: proc(dl: ^Draw_List, th: ^Store_Thread, it: Sub_Dock_Item, r: ^Subagent_Row, comp_r: Rect, bottom, top_limit: f32, hue, err: Color, tm: ^Theme, mx, my: f32, blocked, still: bool) -> bool {
	d := &g_sub_dock
	smx := size_metrics(g_app.size_tier)
	pt := smx.cap_pt + 0.5
	w := min(SUB_SHEET_DETAIL_W, comp_r.w - 12)
	pad_x: f32 = 16.0
	inner_w := max(80.0, w - pad_x * 2.0)

	// Measure scrollable body: all child steps (uncapped) + full markdown report.
	body_h: f32 = 10.0
	if len(r.children) > 0 {
		body_h += f32(len(r.children)) * SUB_SHEET_CHILD_H + 6.0
	}
	has_report := len(strings.trim_space(r.report)) > 0
	if has_report {
		if len(r.children) > 0 do body_h += 10.0
		body_h += words_layout_or_draw_metal(nil, r.report, false, 0, 0, inner_w, smx, tm, false, "", "", 0, 0, true)
	}
	if len(r.children) == 0 && !has_report {
		body_h += 24.0
	}
	body_h += 10.0

	max_h := max(160.0, bottom - top_limit)
	total_h := min(SUB_SHEET_DETAIL_HEAD_H + 1.0 + body_h, max_h)
	sr := Rect{comp_r.x + 8, bottom - total_h, w, total_h}
	vp := Rect{sr.x, sr.y + SUB_SHEET_DETAIL_HEAD_H + 1.0, sr.w, max(40.0, sr.h - SUB_SHEET_DETAIL_HEAD_H - 1.0)}
	d.sheet_r = sr
	d.sheet_vp = vp
	d.scroll.content_h = body_h
	scroll_area_clamp(&d.scroll, vp.h)
	moving := scroll_area_step(&d.scroll, vp.h, g_subagents.dt)

	first := dl.count
	under := tm.surfaces[0]
	under[3] = 1
	draw_rect(dl, sr, under, 14)
	draw_surface(dl, sr, 2, 14, tm, 2)
	old := clip_push(dl, sr)

	// Sticky header: back arrow + face + title + role/elapsed
	hy := sr.y
	d.back_r = Rect{sr.x + 8, hy + 10, 26, 26}
	bhov := !blocked && rect_contains(d.back_r, mx, my)
	if bhov do draw_rect(dl, d.back_r, tm.hover_fill, 7.0)
	draw_ui_icon(dl, .Chevron_Left, d.back_r.x + 13, d.back_r.y + 13, 12.0, bhov ? tm.text : tm.text_secondary)

	ph, _ := dock_face_phase(r, it.st, still)
	draw_face(dl, sr.x + 50, hy + SUB_SHEET_DETAIL_HEAD_H * 0.5, 22, hue, face_seed(r.id), ph, face_state_for(it.st), err, tm.dark)

	now := diri_now_unix()
	ebuf: [32]u8
	secs: i64 = -1
	if it.st == .Running && r.started > 0 do secs = max(0, now - r.started)
	else if r.duration_ms > 0 do secs = r.duration_ms / 1000
	el := secs >= 0 ? subagent_format_secs(secs, ebuf[:]) : ""
	if it.st == .Running && len(el) > 0 do idle_label_tick_seconds()

	meta := el
	if len(r.typ) > 0 {
		meta = len(el) > 0 ? fmt.tprintf("%s · %s", r.typ, el) : r.typ
	}
	if it.st == .Failed do meta = len(meta) > 0 ? fmt.tprintf("Failed · %s", meta) : "Failed"
	else if it.st == .Stopped do meta = len(meta) > 0 ? fmt.tprintf("Stopped · %s", meta) : "Stopped"
	else if it.st == .Running do meta = len(meta) > 0 ? fmt.tprintf("Working · %s", meta) : "Working"

	mw := len(meta) > 0 ? measure_text(meta, pt - 0.5) : 0
	tx := sr.x + 68
	title_w := max(40.0, sr.x + sr.w - 16 - mw - (mw > 0 ? 10 : 0) - tx)
	draw_text_ellipsized(dl, subagent_title(r), tx, Rect{tx, hy, title_w, SUB_SHEET_DETAIL_HEAD_H}, title_w, pt, tm.text, .Medium)
	if len(meta) > 0 {
		mcol := it.st == .Failed ? err : tm.text_muted
		draw_text(dl, meta, sr.x + sr.w - 16 - mw, hy + SUB_SHEET_DETAIL_HEAD_H * 0.5 + (pt - 0.5) * 0.35, pt - 0.5, mcol)
	}

	draw_rect(dl, Rect{sr.x + 1, hy + SUB_SHEET_DETAIL_HEAD_H, sr.w - 2, 1.0}, tm.border)

	// Scrollable body: all child steps + full markdown report
	vclip := clip_push(dl, vp)
	cy := vp.y + 10.0 - scroll_shown(&d.scroll)
	bx := sr.x + pad_x
	for c in r.children {
		if cy + SUB_SHEET_CHILD_H >= vp.y - 4 && cy <= vp.y + vp.h + 4 {
			m := Step_Meta{kind = step_kind_guess(c)}
			icon, is_err := wl_step_icon(m, c)
			draw_ui_icon(dl, icon, bx + 6, cy + SUB_SHEET_CHILD_H * 0.5, 10.5, is_err ? err : tm.text_muted)
			draw_text_ellipsized(dl, c, bx + 18, Rect{bx + 18, cy, max(40, inner_w - 18), SUB_SHEET_CHILD_H}, max(40, inner_w - 18), smx.cap_pt - 0.5, tm.text_secondary)
		}
		cy += SUB_SHEET_CHILD_H
	}
	if len(r.children) > 0 do cy += 6.0
	if has_report {
		if len(r.children) > 0 {
			draw_rect(dl, Rect{bx, cy, inner_w, 1.0}, tm.border)
			cy += 10.0
		}
		rth := tm^
		rth.text = tm.text_secondary
		cy += words_layout_or_draw_metal(dl, r.report, false, bx, cy, inner_w, smx, &rth, false, tr(g_app.locale, .Copy_Code), tr(g_app.locale, .Copied_Code), mx, my, blocked || !rect_contains(vp, mx, my), nil, nil)
	} else if len(r.children) == 0 {
		msg := it.st == .Running ? "Working…" : "No activity recorded."
		draw_text(dl, msg, bx, cy + 12, smx.cap_pt, tm.text_muted)
	}
	dl.clip = vclip
	dl.clip = old
	anim := draw_overlay_scrollbar(dl, vp, &d.scroll, mx, my, tm, g_subagents.dt) || moving

	k := d.open_t
	e := 1 - (1 - k) * (1 - k) * (1 - k)
	if e < 1 do sub_quads_settle(dl, first, (1 - e) * 6, e)
	return anim || (d.open && it.st == .Running && !still)
}

@(private = "file")
sub_sheet_draw :: proc(dl: ^Draw_List, th: ^Store_Thread, comp_r: Rect, bottom, top_limit: f32, hue, err: Color, tm: ^Theme, mx, my: f32, blocked, still: bool) -> bool {
	d := &g_sub_dock
	d.back_r = {}
	_ = sub_dock_collect(th, d.src_mi)
	if d.inspecting && d.inspect_mi >= 0 && d.inspect_ri >= 0 {
		for it in d.items {
			if it.mi == d.inspect_mi && it.ri == d.inspect_ri {
				if r := dock_row(th, it); r != nil {
					return sub_sheet_draw_detail(dl, th, it, r, comp_r, bottom, top_limit, hue, err, tm, mx, my, blocked, still)
				}
			}
		}
		d.inspecting = false
		d.inspect_mi = -1
		d.inspect_ri = -1
	}
	smx := size_metrics(g_app.size_tier)
	pt := smx.cap_pt + 0.5
	w := min(SUB_SHEET_W, comp_r.w - 12)
	inner_w := w - 58 - 18
	// Rows: what needs a look, then the fold of finished ones.
	content_h: f32 = 8
	n_done := 0
	for it in d.items {
		r := dock_row(th, it)
		if r == nil do continue
		if it.st == .Done {
			n_done += 1
			if d.done_open do content_h += sub_sheet_row_h(r, it.st, inner_w, tm)
			continue
		}
		content_h += sub_sheet_row_h(r, it.st, inner_w, tm)
	}
	if n_done > 0 do content_h += SUB_SHEET_FOLD_H
	content_h += 8
	h := min(content_h, max(120, bottom - top_limit))
	sr := Rect{comp_r.x + 8, bottom - h, w, h} // left edge with the line and the queue tray
	d.sheet_r = sr
	d.sheet_vp = sr
	d.scroll.content_h = content_h
	scroll_area_clamp(&d.scroll, h)
	moving := scroll_area_step(&d.scroll, h, g_subagents.dt)

	first := dl.count
	under := tm.surfaces[0]
	under[3] = 1
	draw_rect(dl, sr, under, 14) // the chat runs on behind the stack; the sheet must not show it
	draw_surface(dl, sr, 2, 14, tm, 2)
	old := clip_push(dl, sr)
	now := diri_now_unix()
	y := sr.y + 8 - scroll_shown(&d.scroll)
	running_any := false
	draw_one :: proc(dl: ^Draw_List, d: ^Sub_Dock, th: ^Store_Thread, it: Sub_Dock_Item, r: ^Subagent_Row, sr: Rect, y: f32, inner_w, pt: f32, hue, err: Color, tm: ^Theme, mx, my: f32, blocked, still: bool, now: i64) -> f32 {
		smx := size_metrics(g_app.size_tier)
		rh := sub_sheet_row_h(r, it.st, inner_w, tm)
		head_h := it.st == .Done ? SUB_SHEET_DONE_ROW_H : SUB_SHEET_ROW_H
		row_r := Rect{sr.x + 6, y, sr.w - 12, head_h}
		hov := !blocked && rect_contains(row_r, mx, my) && rect_contains(sr, mx, my)
		if hov || r.expanded do draw_rect(dl, row_r, tm.hover_fill, 10)
		fd := it.st == .Done ? f32(20) : f32(28)
		ph, _ := dock_face_phase(r, it.st, still)
		draw_face(dl, sr.x + 30, y + head_h * 0.5, fd, hue, face_seed(r.id), ph, face_state_for(it.st), err, tm.dark)
		tx := sr.x + 58
		// Elapsed: live while running, the recorded duration once settled.
		ebuf: [32]u8
		secs: i64 = -1
		if it.st == .Running && r.started > 0 do secs = max(0, now - r.started)
		else if r.duration_ms > 0 do secs = r.duration_ms / 1000
		el := secs >= 0 ? subagent_format_secs(secs, ebuf[:]) : ""
		ew := len(el) > 0 ? measure_text(el, pt - 0.5) : 0
		ex := sr.x + sr.w - 20 - ew
		if it.st == .Running && len(el) > 0 do idle_label_tick_seconds()
		dbuf: [ACTIVITY_LABEL_CAP]u8
		detail := subagent_detail(r, it.st, dbuf[:])
		if it.st == .Done {
			bl := y + head_h * 0.5 + pt * 0.35
			tw := draw_text_ellipsized(dl, subagent_title(r), tx, Rect{tx, y, ex - tx - 10, head_h}, ex - tx - 10, pt, tm.text_secondary)
			if len(detail) > 0 && ex - (tx + tw + 12) > 40 {
				draw_text_ellipsized(dl, detail, tx + tw + 12, Rect{tx + tw + 12, y, ex - (tx + tw + 22), head_h}, ex - (tx + tw + 22), pt - 0.5, tm.text_muted)
			}
			if len(el) > 0 do draw_text(dl, el, ex, bl, pt - 0.5, tm.text_muted)
		} else {
			draw_text_ellipsized(dl, subagent_title(r), tx, Rect{tx, y + 7, ex - tx - 10, 20}, ex - tx - 10, pt, tm.text)
			if len(el) > 0 do draw_text(dl, el, ex, y + 17 + pt * 0.35, pt - 0.5, tm.text_muted)
			lr := Rect{tx, y + 27, sr.x + sr.w - 20 - tx, 20}
			switch it.st {
			case .Running:
				lc := clip_push(dl, lr)
				sub_shimmer_text(dl, detail, tx, lr.y + 10 + (pt - 0.5) * 0.35, pt - 0.5, tm.text_muted, tm.text, g_app.elapsed_sec, still)
				dl.clip = lc
			case .Failed:
				draw_text_ellipsized(dl, detail, tx, lr, lr.w, pt - 0.5, err)
			case .Stopped, .Done:
				draw_text_ellipsized(dl, detail, tx, lr, lr.w, pt - 0.5, tm.text_muted)
			}
		}
		if d.hit_count < len(d.hits) {
			d.hits[d.hit_count] = Sub_Dock_Hit{row_r, it.mi, it.ri}
			d.hit_count += 1
		}
		cy := y + head_h
		if r.expanded {
			n := len(r.children)
			for c in r.children[max(0, n - SUB_SHEET_MAX_CHILDREN):] {
				draw_text_ellipsized(dl, c, tx, Rect{tx, cy, inner_w, SUB_SHEET_CHILD_H}, inner_w, smx.cap_pt - 0.5, tm.text_muted)
				cy += SUB_SHEET_CHILD_H
			}
			if sub_report_adds(r, it.st) {
				cy += 8
				rth := tm^
				rth.text = tm.text_secondary
				cy += words_layout_or_draw_metal(dl, r.report, false, tx, cy, max(40, inner_w), smx, &rth, false, tr(g_app.locale, .Copy_Code), tr(g_app.locale, .Copied_Code), mx, my, blocked, nil, nil)
			}
		}
		return rh
	}
	for it in d.items {
		if it.st == .Done do continue
		r := dock_row(th, it)
		if r == nil do continue
		if it.st == .Running do running_any = true
		y += draw_one(dl, d, th, it, r, sr, y, inner_w, pt, hue, err, tm, mx, my, blocked, still, now)
	}
	if n_done > 0 {
		fr := Rect{sr.x + 6, y, sr.w - 12, SUB_SHEET_FOLD_H}
		hov := !blocked && rect_contains(fr, mx, my) && rect_contains(sr, mx, my)
		if hov do draw_rect(dl, fr, tm.hover_fill, 10)
		if !d.done_open {
			// Their faces, small and grey, so the fold reads as the same people.
			nfd := 0
			for it in d.items {
				if it.st != .Done || nfd >= 3 do continue
				r := dock_row(th, it)
				if r == nil do continue
				fx := sr.x + 22 + f32(nfd) * 16
				draw_face(dl, fx, y + SUB_SHEET_FOLD_H * 0.5, 13, hue, face_seed(r.id), f32(len(r.children)) * FACE_STEP, .Done, err, tm.dark)
				nfd += 1
			}
		}
		lbl := sub_dock_fmt(tr(g_app.locale, .Sub_Dock_Done), n_done)
		bl := y + SUB_SHEET_FOLD_H * 0.5 + pt * 0.35
		lw := draw_text(dl, lbl, sr.x + 58, bl, pt, hov ? tm.text : tm.text_muted)
		draw_ui_icon(dl, d.done_open ? .Chevron_Down : .Chevron_Right, sr.x + 58 + lw + 10, y + SUB_SHEET_FOLD_H * 0.5, 10.5, tm.text_muted)
		if d.hit_count < len(d.hits) {
			d.hits[d.hit_count] = Sub_Dock_Hit{fr, -1, -1}
			d.hit_count += 1
		}
		y += SUB_SHEET_FOLD_H
		if d.done_open {
			for it in d.items {
				if it.st != .Done do continue
				r := dock_row(th, it)
				if r == nil do continue
				y += draw_one(dl, d, th, it, r, sr, y, inner_w, pt, hue, err, tm, mx, my, blocked, still, now)
			}
		}
	}
	dl.clip = old
	anim := draw_overlay_scrollbar(dl, sr, &d.scroll, mx, my, tm, g_subagents.dt) || moving

	// Opening: rises 6 pt from the line and fades in, ease-out; closing reverses faster.
	k := d.open_t
	e := 1 - (1 - k) * (1 - k) * (1 - k)
	if e < 1 do sub_quads_settle(dl, first, (1 - e) * 6, e)
	return anim || (d.open && running_any && !still)
}

// Whether an expanded row's report says more than its one-line summary.
@(private = "file")
sub_report_adds :: proc(r: ^Subagent_Row, st: Subagent_Status) -> bool {
	if st == .Running || len(r.report) == 0 do return false
	return strings.trim_space(r.report) != string(r.summary[:r.summary_len])
}

// Moves the quads drawn since `first` down by `dy` and scales their opacity by `k`.
@(private = "file")
sub_quads_settle :: proc(dl: ^Draw_List, first: i32, dy, k: f32) {
	for i in first ..< dl.count {
		q := &dl.quads[i]
		q.y += dy
		if q.clip_w > 0 do q.clip_y += dy
		q.a *= k
		q.border_a *= q.kind > 22.5 && q.kind < 23.5 ? 1 : k // a face keeps its state there
	}
}

sub_dock_fmt :: proc(s: string, v: int) -> string {
	if i := strings.index(s, "%d"); i >= 0 do return fmt.tprintf("%s%d%s", s[:i], v, s[i + 2:])
	return s
}

// The live line of a running subagent: a soft bright band sweeps across it (once every 2 s).
sub_shimmer_text :: proc(dl: ^Draw_List, text: string, x, bl, pt: f32, base, hi: Color, clock: f64, still: bool) {
	w := draw_text(dl, text, x, bl, pt, base)
	if still || w <= 0 do return
	band: f32 = 90
	phase := f32(math.mod(clock, 2.0) / 2.0)
	cx := x - band + (w + band * 2) * phase
	SL :: 18
	old := dl.clip
	for i in 0 ..< SL {
		t := (f32(i) + 0.5) / SL
		sx := cx - band * 0.5 + band * f32(i) / SL
		a := 0.8 * math.exp(-((t - 0.5) * (t - 0.5)) / 0.05)
		r := Rect{sx, bl - pt * 1.2, band / SL + 0.05, pt * 1.6}
		if old.w > 0 {
			x0, y0 := max(r.x, old.x), max(r.y, old.y)
			x1, y1 := min(r.x + r.w, old.x + old.w), min(r.y + r.h, old.y + old.h)
			if x1 <= x0 || y1 <= y0 do continue
			r = Rect{x0, y0, x1 - x0, y1 - y0}
		}
		dl.clip = r
		c := Color{base[0] + (hi[0] - base[0]) * a, base[1] + (hi[1] - base[1]) * a, base[2] + (hi[2] - base[2]) * a, base[3] + (hi[3] - base[3]) * a}
		draw_text(dl, text, x, bl, pt, c)
	}
	dl.clip = old
}

// ── Input ────────────────────────────────────────────────────────────────────

sub_dock_open_from :: proc(src_mi: int) {
	d := &g_sub_dock
	if d.open && d.src_mi == src_mi {
		d.open = false
		return
	}
	d.open = true
	d.src_mi = src_mi
	d.inspecting = false
	d.inspect_mi = -1
	d.inspect_ri = -1
	d.scroll.offset = 0
}

// A press: toggles from the line, acts inside the sheet, closes it from outside (and takes the press).
sub_dock_mouse_down :: proc(th: ^Store_Thread, x, y: f32) -> bool {
	d := &g_sub_dock
	if d.open {
		if rect_contains(d.sheet_r, x, y) {
			if d.inspecting && d.back_r.w > 0 && rect_contains(d.back_r, x, y) {
				d.inspecting = false
				d.inspect_mi = -1
				d.inspect_ri = -1
				d.scroll.offset = 0
				return true
			}
			for i in 0 ..< d.hit_count {
				h := d.hits[i]
				if !rect_contains(h.r, x, y) do continue
				if h.ri < 0 {
					d.done_open = !d.done_open
				} else if th != nil {
					d.inspecting = true
					d.inspect_mi = h.mi
					d.inspect_ri = h.ri
					d.scroll.offset = 0
				}
				return true
			}
			return true
		}
		d.open = false
		return rect_contains(d.summary_r, x, y) || true
	}
	if d.summary_r.w > 0 && rect_contains(d.summary_r, x, y) {
		sub_dock_open_from(-1)
		return true
	}
	return false
}

sub_dock_escape :: proc() -> bool {
	d := &g_sub_dock
	if !d.open do return false
	if d.inspecting {
		d.inspecting = false
		d.inspect_mi = -1
		d.inspect_ri = -1
		d.scroll.offset = 0
		return true
	}
	d.open = false
	return true
}

sub_dock_scroll :: proc(x, y, dy: f32, phase: i32 = 0) -> bool {
	d := &g_sub_dock
	if !d.open || !rect_contains(d.sheet_r, x, y) do return false
	scroll_area_wheel(&d.scroll, dy, d.sheet_vp.h, phase)
	return true
}

// ── The quiet line in a reply ────────────────────────────────────────────────

// "3 subagents ›" with their faces, where the reply started them. Opens the sheet for that message.
sub_reply_line_draw :: proc(dl: ^Draw_List, sm: ^Subagent_Msg, th_id: string, mi: int, x, y, w: f32, live: bool, provider: Agent_Provider, tm: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	if dl == nil do return SUB_ROW_H + 6
	smx := size_metrics(g_app.size_tier)
	pt := smx.cap_pt + 0.5
	n := len(sm.rows)
	c: Sub_Dock_Counts
	for &r in sm.rows do sub_dock_count_add(&c, subagent_display_status(&r, live))
	lbl := n == 1 ? tr(g_app.locale, .Sub_Dock_One) : sub_dock_fmt(tr(g_app.locale, .Sub_Dock_Many), n)
	mid := y + SUB_ROW_H * 0.5
	hue := face_hue(provider, tm.dark)
	err := sub_error_color(tm)
	nf := min(n, 4)
	fd: f32 = 14
	tx := x + fd * 0.5
	for i in 0 ..< nf {
		r := &sm.rows[i]
		st := subagent_display_status(r, live)
		fx := x + fd * 0.5 + f32(i) * (fd + 3)
		f := g_sub_dock.flows[dock_flow_key(hash.fnv64a(transmute([]u8)th_id), r.id)]
		draw_face(dl, fx, mid, fd, hue, face_seed(r.id), f.init ? f.to : f32(len(r.children)) * FACE_STEP, face_state_for(st), err, tm.dark)
		tx = fx + fd * 0.5
	}
	tx += 8
	hit := Rect{x - 4, y, 0, SUB_ROW_H}
	tw := measure_text(lbl, pt)
	hit.w = tx + tw + 24 - hit.x
	hov := !blocked && rect_contains(hit, mx, my)
	tx += draw_text(dl, lbl, tx, mid + pt * 0.35, pt, hov ? tm.text : tm.text_secondary)
	if c.failed > 0 {
		tx += draw_text(dl, " · ", tx, mid + pt * 0.35, pt, tm.text_muted)
		tx += draw_text(dl, sub_dock_fmt(tr(g_app.locale, .Sub_Dock_Failed), c.failed), tx, mid + pt * 0.35, pt, err)
		hit.w = tx + 20 - hit.x
	}
	draw_ui_icon(dl, .Chevron_Right, tx + 9, mid, 10.5, hov ? tm.text : tm.text_muted)
	d := &g_sub_dock
	if d.reply_count < len(d.reply_hits) {
		d.reply_hits[d.reply_count] = Sub_Dock_Hit{hit, mi, -1}
		d.reply_count += 1
	}
	return SUB_ROW_H + 6
}
