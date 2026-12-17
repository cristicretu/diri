package diri

import "core:math"
import "core:testing"
import "core:time"

// ── Hold ⌘T for a launch ring ────────────────────────────────────────────────
// A tap of the New Session key still starts a session, as it always has. Holding it past
// RING_HOLD_SEC opens a ring under the pointer (the middle of the window when the pointer is
// elsewhere) with what the home screen offers: New chat at twelve o'clock, the installed agents
// clockwise from it, and Terminal, Notes and Browser together at the bottom. Moving toward a slice
// selects it (the slices reach outward without limit, so a flick is enough) and letting go of the
// key starts it. Letting go without choosing leaves the ring open to click; Escape, a click in the
// middle or a click away closes it.
//
// A held key used to repeat into a burst of sessions. One press is now one action: repeats and the
// release of a press that already did something are swallowed.
//
// Only a real key press can hold (Key_Down with KEY_PHASE_HELD, platform.h): a menu item clicked
// with the mouse sends no release, so it acts at once in main.odin as before.
//
// Ring_Press is a pure state machine fed the key's down/up, the clock and the pointer, so the gesture
// is tested without a window. Drawing is a function of the ring and the time.

RING_HOLD_SEC :: 0.23 // past the fastest system key repeat (225 ms); a deliberate tap is well under 150 ms
RING_DEAD_ZONE :: f32(18) // pointer travel from the centre before a slice is chosen
RING_OUTER :: f32(108)
RING_HUB :: f32(42) // the middle, which holds the label
RING_MARK_R :: (RING_OUTER + RING_HUB) / 2 + 1
RING_HIGHLIGHT :: f32(19)
RING_EDGE :: f32(12) // kept clear between the ring and the window edge
RING_STICKY_REACH :: f32(36) // once the key is up, a click this far past the ring is a click away
RING_APPEAR_SEC :: 0.15
RING_LEAVE_SEC :: 0.12
RING_GLIDE_SEC :: 0.11
RING_MAX :: 12

Ring_Phase :: enum u8 {
	Idle,
	Held, // the key is down and the hold timer is running
	Open,
	Spent, // the press already acted while its key is still down: repeats and release are swallowed
}

Ring_Effect :: enum u8 {
	None,
	Arm, // the hold timer starts: wake the frame loop when it is due
	Tap, // what a press of the key always did
	Launch, // start items[chosen]
	Closed,
	Redraw,
}

Ring_Press :: struct {
	phase:      Ring_Phase,
	key:        Key_Code, // the key being held
	down_at:    f64,
	// The open ring
	cx, cy:     f32,
	items:      [RING_MAX]Launcher_Item,
	count:      int,
	group:      int, // where a new session lands
	hovered:    int, // -1 = none
	sticky:     bool, // the key came up with nothing chosen: the ring waits for a click
	opened_at:  f64,
	glide_from: f32, // lap fraction the highlight glides from; < 0 = no glide (fade in)
	glide_at:   f64,
	// The ring on its way out
	leaving:    bool,
	left_at:    f64,
	chosen:     int,
}

g_ring := Ring_Press{hovered = -1, chosen = -1}
g_ring_clock: time.Tick
g_ring_clock_set: bool

ring_now :: proc() -> f64 {
	if !g_ring_clock_set {
		g_ring_clock = time.tick_now()
		g_ring_clock_set = true
	}
	return time.duration_seconds(time.tick_since(g_ring_clock))
}

ring_is_open :: proc() -> bool {
	return g_ring.phase == .Open
}

// ── Geometry (pure) ──────────────────────────────────────────────────────────

// Fraction of a clockwise lap from twelve o'clock to (dx, dy).
ring_turn_of :: proc(dx, dy: f32) -> f32 {
	turn := math.atan2(dx, -dy) / math.TAU
	return turn < 0 ? turn + 1 : turn
}

// The slice the pointer at (dx, dy) from the centre selects, -1 inside the dead zone or past `reach`
// (0 = no limit).
ring_slot_at :: proc(dx, dy: f32, count: int, reach: f32 = 0) -> int {
	if count <= 0 do return -1
	d := math.sqrt(dx * dx + dy * dy)
	if d < RING_DEAD_ZONE || (reach > 0 && d > reach) do return -1
	return int(math.round(ring_turn_of(dx, dy) * f32(count))) % count
}

// Centre for a ring opened at the pointer, whole inside the window; the middle when the pointer is
// outside it.
ring_place :: proc(px, py, w, h: f32) -> (f32, f32) {
	x, y := px, py
	if !(px > 0 && py > 0 && px < w && py < h) do x, y = w * 0.5, h * 0.5
	fit :: proc(v, extent: f32) -> f32 {
		lo := RING_OUTER + RING_EDGE
		hi := extent - RING_OUTER - RING_EDGE
		return lo > hi ? extent * 0.5 : clamp(v, lo, hi)
	}
	return fit(x, w), fit(y, h)
}

// Lays the items out so the hand can learn them: `first` at twelve o'clock, the rest of `lead`
// clockwise from it, and `tools` together at the bottom wherever the count leaves them.
ring_arrange :: proc(lead: []Launcher_Item, tools: []Launcher_Item, out: ^[RING_MAX]Launcher_Item) -> int {
	count := min(len(lead) + len(tools), RING_MAX)
	if count == 0 do return 0
	if len(lead) == 0 {
		for i in 0 ..< count do out[i] = tools[i]
		return count
	}
	used: [RING_MAX]bool
	nt := min(len(tools), count - 1)
	bottom := min(count / 2, count - nt) // never wraps onto twelve o'clock
	for i in 0 ..< nt {
		out[bottom + i] = tools[i]
		used[bottom + i] = true
	}
	li := 0
	for slot in 0 ..< count {
		if used[slot] do continue
		out[slot] = lead[li]
		li += 1
	}
	return count
}

// ── Gesture (pure) ───────────────────────────────────────────────────────────

// The key went down. Repeats of a held key land here too; a press while the ring waits for a click
// closes it.
ring_key_down :: proc(r: ^Ring_Press, key: Key_Code, now: f64) -> Ring_Effect {
	switch r.phase {
	case .Idle:
		r.phase = .Held
		r.key = key
		r.down_at = now
		return .Arm
	case .Held, .Spent:
		return .None
	case .Open:
		if r.sticky {
			r.key = key
			return ring_close(r, -1, now)
		}
	}
	return .None
}

// The held key came up.
ring_key_up :: proc(r: ^Ring_Press, now: f64) -> Ring_Effect {
	switch r.phase {
	case .Idle:
	case .Spent:
		r.phase = .Idle
	case .Held:
		r.phase = .Idle
		return .Tap
	case .Open:
		if r.sticky do return .None
		r.sticky = true
		if r.hovered >= 0 do return ring_close(r, r.hovered, now)
		return .Redraw
	}
	return .None
}

ring_hold_due :: proc(r: ^Ring_Press, now: f64) -> bool {
	return r.phase == .Held && now - r.down_at >= RING_HOLD_SEC - 0.002
}

ring_open :: proc(r: ^Ring_Press, cx, cy: f32, items: []Launcher_Item, group: int, px, py: f32, now: f64) {
	r.phase = .Open
	r.cx, r.cy = cx, cy
	r.count = min(len(items), RING_MAX)
	for i in 0 ..< r.count do r.items[i] = items[i]
	r.group = group
	r.sticky = false
	r.opened_at = now
	r.leaving = false
	r.hovered = ring_slot_at(px - cx, py - cy, r.count)
	r.glide_from = -1
	r.glide_at = now
}

// Follows the pointer; true when the selected slice changed.
ring_track :: proc(r: ^Ring_Press, px, py: f32, now: f64) -> bool {
	if r.phase != .Open do return false
	next := ring_slot_at(px - r.cx, py - r.cy, r.count, r.sticky ? RING_OUTER + RING_STICKY_REACH : 0)
	if next == r.hovered do return false
	turn, ok := ring_highlight_turn(r, now)
	r.glide_from = (ok && next >= 0) ? turn : -1
	r.glide_at = now
	r.hovered = next
	return true
}

// A click while the ring is open: the slice under it, or away.
ring_click :: proc(r: ^Ring_Press, px, py: f32, now: f64) -> Ring_Effect {
	if r.phase != .Open do return .None
	r.sticky = true
	_ = ring_track(r, px, py, now)
	return ring_close(r, r.hovered, now)
}

// Escape, a lost window: ends the gesture without a choice. A held press is forgotten, not tapped.
ring_cancel :: proc(r: ^Ring_Press, now: f64) -> Ring_Effect {
	#partial switch r.phase {
	case .Held:
		r.phase = .Spent
		return .Closed
	case .Open:
		return ring_close(r, -1, now)
	}
	return .None
}

// The window lost key: the release goes to another app, so nothing waits for it.
ring_reset :: proc(r: ^Ring_Press, now: f64) -> Ring_Effect {
	e := ring_cancel(r, now)
	r.phase = .Idle
	return e
}

ring_close :: proc(r: ^Ring_Press, chosen: int, now: f64) -> Ring_Effect {
	if r.phase != .Open do return .None
	r.phase = r.sticky ? .Idle : .Spent
	r.leaving = true
	r.left_at = now
	r.chosen = chosen
	return chosen >= 0 && chosen < r.count ? .Launch : .Closed
}

ease_out_cubic :: proc(t: f32) -> f32 {
	u := 1 - clamp(t, 0, 1)
	return 1 - u * u * u
}

// Where the highlight is at `now`, as a lap fraction.
ring_highlight_turn :: proc(r: ^Ring_Press, now: f64) -> (f32, bool) {
	idx := r.leaving ? r.chosen : r.hovered
	if idx < 0 || r.count == 0 do return 0, false
	target := f32(idx) / f32(r.count)
	if r.glide_from < 0 || r.leaving do return target, true
	t := ease_out_cubic(f32((now - r.glide_at) / RING_GLIDE_SEC))
	delta := target - r.glide_from // the short way round
	if delta > 0.5 do delta -= 1
	if delta < -0.5 do delta += 1
	v := r.glide_from + delta * t
	return v - math.floor(v), true
}

// ── App glue ─────────────────────────────────────────────────────────────────

// The group a new session lands in, as ⌘T has always chosen it.
ring_group :: proc(app: ^App_State) -> int {
	if app.active_agent >= 0 && app.active_agent < app.agent_count do return app.agents[app.active_agent].group
	return app.new_chat_group
}

// What a tap does: the key's command, as main.odin runs it for a press that cannot hold.
ring_tap :: proc(app: ^App_State) {
	feature_tips_note_new_tap()
	for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	start_new_session_default(app, ring_group(app))
}

// The home screen's launchers, in the ring's order (launchers.odin).
ring_build_items :: proc(app: ^App_State, out: ^[RING_MAX]Launcher_Item) -> int {
	picker: [MAX_PICKER_ITEMS]Launcher_Item
	n := launchers_build_project_picker(&app.launchers, app.locale, &picker)
	lead: [RING_MAX]Launcher_Item
	tools: [RING_MAX]Launcher_Item
	nl, nt := 0, 0
	for it in picker[:n] {
		if it.soon do continue
		#partial switch it.kind {
		case .Gui_Chat, .Tui_Agent:
			if nl < len(lead) { lead[nl] = it; nl += 1 }
		case:
			if nt < len(tools) { tools[nt] = it; nt += 1 }
		}
	}
	return ring_arrange(lead[:nl], tools[:nt], out)
}

ring_apply :: proc(app: ^App_State, e: Ring_Effect) {
	switch e {
	case .None, .Closed:
	case .Redraw:
		diri_os_request_render()
	case .Arm:
		diri_os_request_render_after(RING_HOLD_SEC * 1000 + 5)
	case .Tap:
		ring_tap(app)
	case .Launch:
		item := g_ring.items[g_ring.chosen]
		for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
		execute_launcher_item(app, item, g_ring.group, false)
	}
}

// Top of the frame: open the ring once the hold is due; drop the gesture when the window is no
// longer key (its key up goes elsewhere).
ring_frame_tick :: proc(app: ^App_State, w, h: f32) {
	if g_ring.phase == .Idle do return
	now := ring_now()
	when !ODIN_TEST {
		if !diri_os_window_is_key() {
			_ = ring_reset(&g_ring, now)
			return
		}
	}
	if !ring_hold_due(&g_ring, now) do return
	items: [RING_MAX]Launcher_Item
	n := ring_build_items(app, &items)
	if n == 0 {
		g_ring.phase = .Idle
		ring_tap(app)
		return
	}
	for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	cx, cy := ring_place(app.mouse_x, app.mouse_y, w, h)
	ring_open(&g_ring, cx, cy, items[:n], ring_group(app), app.mouse_x, app.mouse_y, now)
	feature_tips_mark_used(.Launch_Ring)
}

// The event loop: true when the event belongs to the gesture.
ring_event :: proc(app: ^App_State, ev: Event) -> bool {
	now := ring_now()
	#partial switch ev.kind {
	case .Key_Down:
		if g_ring.phase != .Idle && ev.key == g_ring.key && ev.phase & KEY_PHASE_REPEAT != 0 do return true
		if keys_resolve(&g_keys, ev, keys_app_ctx(app)) == .Session_New && ev.phase & KEY_PHASE_HELD != 0 {
			ring_apply(app, ring_key_down(&g_ring, ev.key, now))
			return true
		}
		if g_ring.phase != .Open do return false
		#partial switch ev.key {
		case .Escape:
			ring_apply(app, ring_cancel(&g_ring, now))
			return true
		case .Enter:
			ring_apply(app, ring_close(&g_ring, g_ring.hovered, now))
			return true
		case:
			_ = ring_cancel(&g_ring, now) // any other key: the ring steps aside and the key goes on
			return false
		}
	case .Key_Up:
		if g_ring.phase == .Idle || ev.key != g_ring.key do return false
		ring_apply(app, ring_key_up(&g_ring, now))
		return true
	case .Mouse_Move, .Drag_Update:
		if g_ring.phase != .Open do return false
		app.mouse_x, app.mouse_y = ev.x, ev.y
		_ = ring_track(&g_ring, ev.x, ev.y, now)
		return true
	case .Mouse_Down, .Right_Mouse_Down:
		if g_ring.phase != .Open do return false
		app.mouse_x, app.mouse_y = ev.x, ev.y
		ring_apply(app, ring_click(&g_ring, ev.x, ev.y, now))
		return true
	case .Mouse_Up, .Scroll, .Middle_Click, .Magnify:
		return g_ring.phase == .Open
	}
	return false
}

// ── Drawing ──────────────────────────────────────────────────────────────────

// Fades and scales about (cx, cy) what was drawn since `from`.
@(private = "file")
ring_fade :: proc(dl: ^Draw_List, from: i32, alpha, scale, cx, cy: f32) {
	if alpha >= 0.999 && scale >= 0.999 do return
	for i in from ..< dl.count {
		q := &dl.quads[i]
		q.a *= alpha
		q.border_a *= alpha
		if scale < 0.999 {
			q.x = cx + (q.x - cx) * scale
			q.y = cy + (q.y - cy) * scale
			q.w *= scale
			q.h *= scale
			q.corner_radius *= scale
		}
	}
}

// Over everything but the tooltips; returns whether it is still moving.
ring_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, dt: f32) -> bool {
	r := &g_ring
	if r.phase != .Open && !r.leaving do return false
	now := ring_now()
	still := g_marks_still // Reduce Motion: fades only
	alpha, scale: f32 = 1, 1
	anim := false
	if r.leaving {
		t := f32((now - r.left_at) / RING_LEAVE_SEC)
		if t >= 1 {
			r.leaving = false
			return false
		}
		alpha = 1 - ease_out_cubic(t)
		if !still do scale = 1 - 0.04 * ease_out_cubic(t)
		anim = true
	} else {
		t := f32((now - r.opened_at) / RING_APPEAR_SEC)
		if t < 1 {
			e := ease_out_cubic(t)
			alpha = e
			if !still do scale = 0.92 + 0.08 * e
			anim = true
		}
	}
	from := dl.count
	cx, cy := r.cx, r.cy
	disc := Rect{cx - RING_OUTER, cy - RING_OUTER, RING_OUTER * 2, RING_OUTER * 2}
	ring_glass := glass_enabled()
	ring_tok: Glass_Token
	if ring_glass {
		scaled_disc := rect_scale_center(disc, scale)
		ring_tok = glass_surface_begin(dl, GLASS_ID_LAUNCH_RING, scaled_disc, RING_OUTER * scale, alpha = alpha, interactive = true)
	} else {
		draw_surface(dl, disc, 4, RING_OUTER, th, 2)
	}
	defer if ring_glass do glass_surface_end(dl, ring_tok)
	hub := Rect{cx - RING_HUB, cy - RING_HUB, RING_HUB * 2, RING_HUB * 2}
	draw_rect(dl, hub, Color{0, 0, 0, 0}, RING_HUB, th.border, 1)

	sel := r.leaving ? r.chosen : r.hovered
	if turn, ok := ring_highlight_turn(r, now); ok {
		ha: f32 = 1
		if r.glide_from < 0 && !r.leaving {
			ha = ease_out_cubic(f32((now - r.glide_at) / RING_GLIDE_SEC))
		}
		if now - r.glide_at < RING_GLIDE_SEC do anim = true
		ang := turn * math.TAU
		hx := cx + RING_MARK_R * math.sin(ang)
		hy := cy - RING_MARK_R * math.cos(ang)
		fill := th.active_fill
		fill[3] *= ha
		draw_rect(dl, Rect{hx - RING_HIGHLIGHT, hy - RING_HIGHLIGHT, RING_HIGHLIGHT * 2, RING_HIGHLIGHT * 2}, fill, RING_HIGHLIGHT)
	}
	for i in 0 ..< r.count {
		ang := f32(i) / f32(r.count) * math.TAU
		mx := cx + RING_MARK_R * math.sin(ang)
		my := cy - RING_MARK_R * math.cos(ang)
		draw_launcher_item_icon(dl, r.items[i], mx, my, i == sel ? th.text : th.text_secondary, th, 17)
	}

	// The middle names the choice, or where the session will land while nothing is chosen.
	label_box := Rect{cx - RING_HUB + 4, cy - 10, (RING_HUB - 4) * 2, 20}
	if sel >= 0 && sel < r.count {
		draw_text_center(dl, r.items[sel].label, label_box, 12, th.text, .Medium)
	} else if r.group >= 0 && r.group < app.group_count {
		draw_text_center(dl, group_label(&app.groups[r.group], app.locale), label_box, 11.5, th.text_muted)
	}
	ring_fade(dl, from, alpha, scale, cx, cy)
	return anim
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_ring_tap_and_hold :: proc(t: ^testing.T) {
	r := Ring_Press{hovered = -1, chosen = -1}
	testing.expect_value(t, ring_key_down(&r, .T, 0), Ring_Effect.Arm)
	testing.expect_value(t, ring_key_up(&r, 0.08), Ring_Effect.Tap)
	testing.expect_value(t, r.phase, Ring_Phase.Idle)

	// A hold opens; repeats do nothing; a flick right picks the slice at three o'clock.
	testing.expect_value(t, ring_key_down(&r, .T, 1), Ring_Effect.Arm)
	testing.expect(t, !ring_hold_due(&r, 1.1))
	testing.expect_value(t, ring_key_down(&r, .T, 1.15), Ring_Effect.None)
	testing.expect(t, ring_hold_due(&r, 1.23))
	items := [4]Launcher_Item{{kind = .Gui_Chat}, {kind = .Tui_Agent}, {kind = .Terminal}, {kind = .Notes}}
	ring_open(&r, 200, 200, items[:], 0, 200, 200, 1.23)
	testing.expect_value(t, r.hovered, -1)
	testing.expect(t, ring_track(&r, 260, 202, 1.3))
	testing.expect_value(t, r.hovered, 1)
	testing.expect_value(t, ring_key_up(&r, 1.4), Ring_Effect.Launch)
	testing.expect_value(t, r.chosen, 1)
	testing.expect_value(t, r.phase, Ring_Phase.Idle) // the key is already up
}

@(test)
test_ring_release_without_choice_waits_for_click :: proc(t: ^testing.T) {
	r := Ring_Press{hovered = -1, chosen = -1}
	_ = ring_key_down(&r, .T, 0)
	items := [3]Launcher_Item{{kind = .Gui_Chat}, {kind = .Terminal}, {kind = .Notes}}
	ring_open(&r, 200, 200, items[:], 0, 200, 200, 0.23)
	testing.expect_value(t, ring_key_up(&r, 0.5), Ring_Effect.Redraw)
	testing.expect(t, r.sticky)
	testing.expect_value(t, r.phase, Ring_Phase.Open)
	// Far past the ring is a click away.
	testing.expect_value(t, ring_click(&r, 200, 600, 0.6), Ring_Effect.Closed)
	testing.expect_value(t, r.phase, Ring_Phase.Idle)

	_ = ring_key_down(&r, .T, 1)
	ring_open(&r, 200, 200, items[:], 0, 200, 200, 1.23)
	_ = ring_key_up(&r, 1.3)
	testing.expect_value(t, ring_click(&r, 200, 130, 1.4), Ring_Effect.Launch) // twelve o'clock
	testing.expect_value(t, r.chosen, 0)
}

@(test)
test_ring_cancel_swallows_release :: proc(t: ^testing.T) {
	r := Ring_Press{hovered = -1, chosen = -1}
	_ = ring_key_down(&r, .T, 0)
	testing.expect_value(t, ring_cancel(&r, 0.1), Ring_Effect.Closed)
	testing.expect_value(t, ring_key_up(&r, 0.2), Ring_Effect.None) // no tap after Escape
	testing.expect_value(t, r.phase, Ring_Phase.Idle)
}

@(test)
test_ring_geometry :: proc(t: ^testing.T) {
	testing.expect_value(t, ring_slot_at(0, -5, 4), -1) // dead zone
	testing.expect_value(t, ring_slot_at(0, -50, 4), 0)
	testing.expect_value(t, ring_slot_at(50, 0, 4), 1)
	testing.expect_value(t, ring_slot_at(0, 50, 4), 2)
	testing.expect_value(t, ring_slot_at(-50, 0, 4), 3)
	testing.expect_value(t, ring_slot_at(-50, 0, 4, 40), -1) // past the reach
	x, y := ring_place(5, 5, 800, 600)
	testing.expect_value(t, x, RING_OUTER + RING_EDGE)
	testing.expect_value(t, y, RING_OUTER + RING_EDGE)
	x, y = ring_place(-1, 300, 800, 600) // outside the window: the middle
	testing.expect_value(t, x, f32(400))

	lead := [3]Launcher_Item{{id = "chat"}, {id = "claude"}, {id = "codex"}}
	tools := [3]Launcher_Item{{id = "terminal"}, {id = "notes"}, {id = "browser"}}
	out: [RING_MAX]Launcher_Item
	n := ring_arrange(lead[:], tools[:], &out)
	testing.expect_value(t, n, 6)
	testing.expect_value(t, out[0].id, "chat")
	testing.expect_value(t, out[1].id, "claude")
	testing.expect_value(t, out[2].id, "codex")
	testing.expect_value(t, out[3].id, "terminal") // six o'clock
	testing.expect_value(t, out[4].id, "notes")
	testing.expect_value(t, out[5].id, "browser")

	n = ring_arrange(lead[:1], tools[:], &out) // no agents installed: chat stays on top
	testing.expect_value(t, n, 4)
	testing.expect_value(t, out[0].id, "chat")
	testing.expect_value(t, out[1].id, "terminal")
}
