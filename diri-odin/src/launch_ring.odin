package diri

import "core:math"
import "core:testing"
import "core:time"

// ── Hold ⌘T for a launch ring ────────────────────────────────────────────────
// A tap of the New Session key still starts a session, as it always has. Holding it past
// RING_HOLD_SEC opens a radial menu under the pointer (the middle of the window when the pointer is
// elsewhere) with what the home screen offers: New chat at twelve o'clock, the installed agents
// clockwise from it, and Terminal, Notes and Browser together at the bottom. Moving toward a slice
// selects it (the slices reach outward without limit, so a flick is enough) and letting go of the
// key (or its modifier) starts it. Letting go without choosing leaves the ring open to click;
// Escape, a click in the middle or a click away closes it. Arrow keys / Tab also step around slices.
//
// A held key used to repeat into a burst of sessions. One press is now one action: repeats and the
// release of a press that already did something are swallowed.
//
// Only a real key press can hold (Key_Down with KEY_PHASE_HELD, platform.h): a menu item clicked
// with the mouse sends no release, so it acts at once in main.odin as before.
//
// Ring_Press is a pure state machine fed the key's down/up, the clock and the pointer, so the gesture
// is tested without a window. The wheel geometry renders in a single analytical GPU SDF quad
// (shader.metal & plat/quad.shader kind 27) with spring-driven angular momentum and rim tracking.

RING_HOLD_SEC :: 0.23 // past the fastest system key repeat (225 ms); a deliberate tap is well under 150 ms
RING_DEAD_ZONE :: f32(18) // pointer travel from the centre before a slice is chosen
RING_OUTER :: f32(114)
RING_RIM :: f32(5.5) // outer architectural bezel housing the directional rim arc
RING_TRACK_OUTER :: RING_OUTER - RING_RIM
RING_HUB :: f32(44) // recessed centre hub holding the active label
RING_MARK_R :: (RING_TRACK_OUTER + RING_HUB) * 0.5 // optical centre of each wedge
RING_EDGE :: f32(12) // kept clear between the ring and the window edge
RING_STICKY_REACH :: f32(40) // once the key is up, a click this far past the ring is a click away
RING_APPEAR_SEC :: 0.16
RING_LEAVE_SEC :: 0.11
RING_GLIDE_SEC :: 0.10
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
	phase:        Ring_Phase,
	key:          Key_Code, // the key being held
	mods:         u32, // modifier mask when pressed (releasing ⌘/Ctrl before the key commits too)
	down_at:      f64,
	// The open ring
	cx, cy:       f32,
	items:        [RING_MAX]Launcher_Item,
	count:        int,
	group:        int, // where a new session lands
	hovered:      int, // -1 = none
	sticky:       bool, // the key came up with nothing chosen: the ring waits for a click
	opened_at:    f64,
	glide_from:   f32, // lap fraction the highlight glided from; < 0 = fade in
	glide_at:     f64,
	// Spring-driven continuous motion (exact analytical springs from fluid_system.odin)
	open_sp:      Spring, // 0 -> 1 on open, 1 -> 0 on leave
	angle_sp:     Spring, // unwrapped turn for the active wedge (keeps angular momentum across slices)
	rim_sp:       Spring, // unwrapped turn for the outer bezel arc (tracks slice + subtle pointer lead)
	sel_alpha_sp: Spring, // 0 <-> 1 smooth fade-in/fade-out of wedge + rim highlight
	icon_pop:     [RING_MAX]Spring, // subtle per-slot pop when active
	angle_init:   bool,
	ptr_turn:     f32, // live pointer lap fraction for subtle magnetic rim lead
	has_ptr:      bool,
	// The ring on its way out
	leaving:      bool,
	left_at:      f64,
	chosen:       int,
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

// Shortest signed delta in turns from `from` to `to`, in [-0.5, 0.5).
ring_turn_delta :: proc(from, to: f32) -> f32 {
	d := (to - from) - math.floor(to - from)
	if d >= 0.5 do d -= 1
	return d
}

// Retargets an unwrapped angular spring along the shortest path around the circle.
ring_spring_retarget_turn :: proc(s: ^Spring, target_turn: f32, snap: bool) {
	if snap {
		s^ = spring_init(target_turn)
		return
	}
	cur := s.value - math.floor(s.value)
	s.target = s.value + ring_turn_delta(cur, target_turn)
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

	// Initialize springs fresh for this opening.
	r.open_sp = Spring{value = 0, target = 1, vel = 0}
	r.sel_alpha_sp = Spring{value = 0, target = r.hovered >= 0 ? 1 : 0, vel = 0}
	r.angle_init = r.hovered >= 0 && r.count > 0
	if r.angle_init {
		t := f32(r.hovered) / f32(r.count)
		r.angle_sp = spring_init(t)
		r.rim_sp = spring_init(t)
	} else {
		r.angle_sp = spring_init(0)
		r.rim_sp = spring_init(0)
	}
	for i in 0 ..< RING_MAX {
		r.icon_pop[i] = Spring{value = 0, target = i == r.hovered ? 1 : 0, vel = 0}
	}
	dx, dy := px - cx, py - cy
	r.has_ptr = dx * dx + dy * dy >= RING_DEAD_ZONE * RING_DEAD_ZONE
	if r.has_ptr do r.ptr_turn = ring_turn_of(dx, dy)
}

// Magnetic rim target: active slice center plus a subtle lead toward the live pointer inside that slice.
@(private = "file")
ring_rim_target :: proc(r: ^Ring_Press, idx: int) -> f32 {
	if idx < 0 || r.count <= 0 do return 0
	base := f32(idx) / f32(r.count)
	if !r.has_ptr do return base
	half := 0.5 / f32(r.count)
	lead := clamp(ring_turn_delta(base, r.ptr_turn), -half, half) * 0.16
	v := base + lead
	return v - math.floor(v)
}

// Moves selection to `next` (-1 = hub), updating springs and returning true on slice change.
@(private = "file")
ring_select :: proc(r: ^Ring_Press, next: int, now: f64, from_pointer: bool) -> bool {
	if next == r.hovered {
		if next >= 0 && r.count > 0 {
			ring_spring_retarget_turn(&r.rim_sp, ring_rim_target(r, next), !r.angle_init)
		}
		return false
	}
	prev := r.hovered
	turn, ok := ring_highlight_turn(r, now)
	r.glide_from = (ok && next >= 0) ? turn : -1
	r.glide_at = now
	r.hovered = next

	if next >= 0 && r.count > 0 {
		target := f32(next) / f32(r.count)
		snap := !r.angle_init || r.sel_alpha_sp.value < 0.05
		ring_spring_retarget_turn(&r.angle_sp, target, snap)
		ring_spring_retarget_turn(&r.rim_sp, ring_rim_target(r, next), snap)
		r.angle_init = true
		r.sel_alpha_sp.target = 1
		// Tactile detent tick on a Force Touch trackpad when sweeping across slices with the pointer.
		if from_pointer && prev != next && !g_marks_still {
			haptic(.Alignment)
		}
	} else {
		r.sel_alpha_sp.target = 0
	}
	for i in 0 ..< r.count {
		r.icon_pop[i].target = i == next ? 1 : 0
	}
	return true
}

// Follows the pointer; true when the selected slice changed.
ring_track :: proc(r: ^Ring_Press, px, py: f32, now: f64) -> bool {
	if r.phase != .Open do return false
	dx, dy := px - r.cx, py - r.cy
	d := math.sqrt(dx * dx + dy * dy)
	reach := r.sticky ? RING_OUTER + RING_STICKY_REACH : f32(0)
	r.has_ptr = d >= RING_DEAD_ZONE && (reach <= 0 || d <= reach)
	if r.has_ptr do r.ptr_turn = ring_turn_of(dx, dy)
	next := ring_slot_at(dx, dy, r.count, reach)
	return ring_select(r, next, now, true)
}

// Steps selection clockwise (+1) or counter-clockwise (-1) with keyboard navigation.
ring_step :: proc(r: ^Ring_Press, dir: int, now: f64) -> bool {
	if r.phase != .Open || r.count <= 0 do return false
	r.has_ptr = false
	next := 0
	if r.hovered >= 0 {
		next = (r.hovered + dir + r.count) % r.count
	} else if dir < 0 {
		next = r.count - 1
	}
	return ring_select(r, next, now, false)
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
	r.open_sp.target = 0
	if chosen >= 0 && chosen < r.count {
		target := f32(chosen) / f32(r.count)
		ring_spring_retarget_turn(&r.angle_sp, target, !r.angle_init)
		ring_spring_retarget_turn(&r.rim_sp, target, !r.angle_init)
		r.angle_init = true
		r.sel_alpha_sp.target = 1
		if g_haptic_pointer && !g_marks_still do haptic(.Generic)
		return .Launch
	}
	r.sel_alpha_sp.target = 0
	return .Closed
}

ease_out_cubic :: proc(t: f32) -> f32 {
	u := 1 - clamp(t, 0, 1)
	return 1 - u * u * u
}

// Where the highlight is at `now`, as a lap fraction.
ring_highlight_turn :: proc(r: ^Ring_Press, now: f64) -> (f32, bool) {
	idx := r.leaving ? r.chosen : r.hovered
	if idx < 0 || r.count == 0 do return 0, false
	if r.angle_init {
		v := r.angle_sp.value
		return v - math.floor(v), true
	}
	target := f32(idx) / f32(r.count)
	if r.glide_from < 0 || r.leaving do return target, true
	t := ease_out_cubic(f32((now - r.glide_at) / RING_GLIDE_SEC))
	delta := ring_turn_delta(r.glide_from, target)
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
		frame_wake_after(RING_HOLD_SEC + 0.005)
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
	if !ring_hold_due(&g_ring, now) {
		// Re-arm the remaining hold time every frame while waiting: diri_os_request_render_after
		// keeps only the earliest deadline, so an earlier caret/tooltip wake would otherwise drop ours.
		if g_ring.phase == .Held {
			rem := max(0.002, RING_HOLD_SEC - (now - g_ring.down_at) + 0.002)
			frame_wake_after(rem)
		}
		return
	}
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
			g_ring.mods = ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT | MOD_SHIFT)
			ring_apply(app, ring_key_down(&g_ring, ev.key, now))
			return true
		}
		if g_ring.phase != .Open do return false
		#partial switch ev.key {
		case .Escape:
			ring_apply(app, ring_cancel(&g_ring, now))
			return true
		case .Enter, .Space:
			ring_apply(app, ring_close(&g_ring, g_ring.hovered, now))
			return true
		case .Right, .Down:
			_ = ring_step(&g_ring, 1, now)
			return true
		case .Left, .Up:
			_ = ring_step(&g_ring, -1, now)
			return true
		case .Tab:
			_ = ring_step(&g_ring, (ev.mods & MOD_SHIFT) != 0 ? -1 : 1, now)
			return true
		case:
			_ = ring_cancel(&g_ring, now) // any other key: the ring steps aside and the key goes on
			return false
		}
	case .Key_Up:
		if g_ring.phase == .Idle do return false
		mod_rel := (ev.phase & KEY_PHASE_MOD_RELEASE) != 0 && (g_ring.mods & (MOD_CMD | MOD_CTRL)) != 0 && (ev.mods & g_ring.mods & (MOD_CMD | MOD_CTRL)) == 0
		if !mod_rel && ev.key != g_ring.key do return false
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

// Fades and scales about (cx, cy) icon/text quads emitted since `from`.
@(private = "file")
ring_fade :: proc(dl: ^Draw_List, from: i32, alpha, scale, cx, cy: f32) {
	if alpha >= 0.999 && abs(scale - 1.0) <= 0.0005 do return
	for i in from ..< dl.count {
		q := &dl.quads[i]
		q.a *= alpha
		q.border_a *= alpha
		if abs(scale - 1.0) > 0.0005 {
			q.x = cx + (q.x - cx) * scale
			q.y = cy + (q.y - cy) * scale
			q.w *= scale
			q.h *= scale
			q.corner_radius *= scale
		}
	}
}

// Public entry point for Help's live Launch Ring preview (help_settings.odin).
ring_draw_wheel_sdf :: proc(
	dl: ^Draw_List,
	cx, cy, r_outer, r_hub, rim_w: f32,
	track_rgb: Color,
	alpha: f32,
	count: int,
	sel_turn, sel_alpha, rim_turn: f32,
	dark, glass: bool,
) {
	draw_radial_ring_sdf(dl, cx, cy, r_outer, r_hub, rim_w, track_rgb, alpha, count, sel_turn, sel_alpha, rim_turn, dark, glass)
}

// Emits the single analytical GPU SDF radial wheel quad (shader.metal & plat/quad.shader kind 27).
@(private = "file")
draw_radial_ring_sdf :: proc(
	dl: ^Draw_List,
	cx, cy, r_outer, r_hub, rim_w: f32,
	track_rgb: Color,
	alpha: f32,
	count: int,
	sel_turn, sel_alpha, rim_turn: f32,
	dark, glass: bool,
) {
	if dl.count >= dl.cap || alpha <= 0.002 || r_outer < 4 do return
	flags: f32 = (dark ? 1.0 : 0.0) + (glass ? 2.0 : 0.0)
	dl.quads[dl.count] = Quad{
		x             = cx - r_outer,
		y             = cy - r_outer,
		w             = r_outer * 2,
		h             = r_outer * 2,
		r             = track_rgb[0],
		g             = track_rgb[1],
		b             = track_rgb[2],
		a             = alpha,
		border_r      = f32(max(count, 1)),
		border_g      = sel_turn,
		border_b      = clamp(sel_alpha, 0, 1),
		border_a      = rim_turn,
		corner_radius = r_outer,
		border_width  = r_hub,
		shadow_blur   = flags,
		kind          = 27,
		u0            = 0,
		v0            = rim_w,
		u1            = 0,
		v1            = rim_w,
		clip_x        = dl.clip.x,
		clip_y        = dl.clip.y,
		clip_w        = dl.clip.w,
		clip_h        = dl.clip.h,
	}
	dl.count += 1
}

// Over everything but the tooltips; returns whether it is still moving.
ring_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, dt: f32) -> bool {
	r := &g_ring
	if r.phase != .Open && !r.leaving do return false
	now := ring_now()
	still := g_marks_still // Reduce Motion: fades only, zero spring bounce
	anim := false

	// Step analytical springs when driven by the live frame loop (dt > 0).
	// When dt <= 0 (deterministic snapshot tests), evaluate from elapsed timestamps cleanly.
	if dt > 0 {
		if r.leaving {
			r.open_sp.target = 0
			anim |= spring_step(&r.open_sp, dt, RING_LEAVE_SEC, 0)
			if r.open_sp.value <= 0.008 && !anim {
				r.leaving = false
				return false
			}
			if r.open_sp.value <= 0.008 {
				r.leaving = false
				return false
			}
		} else {
			r.open_sp.target = 1
			anim |= spring_step(&r.open_sp, dt, still ? 0.12 : RING_APPEAR_SEC, still ? 0 : 0.14)
		}
		anim |= spring_step(&r.sel_alpha_sp, dt, 0.08, 0)
		if r.angle_init {
			anim |= spring_step(&r.angle_sp, dt, still ? 0.08 : RING_GLIDE_SEC, still ? 0 : 0.05)
			anim |= spring_step(&r.rim_sp, dt, still ? 0.06 : 0.075, 0)
		}
		for i in 0 ..< r.count {
			anim |= spring_step(&r.icon_pop[i], dt, still ? 0.08 : 0.11, still ? 0 : 0.08)
		}
	} else {
		// Deterministic evaluation for headless PNG snapshot tests (`dt == 0`).
		if r.leaving {
			t := f32((now - r.left_at) / RING_LEAVE_SEC)
			if t >= 1 {
				r.leaving = false
				return false
			}
			r.open_sp = spring_init(1 - ease_out_cubic(t))
			anim = true
		} else {
			elapsed := f64(max(0.0, now - r.opened_at))
			if elapsed >= 0.8 {
				r.open_sp = spring_init(1)
			} else {
				om, ze := spring_params(still ? 0.12 : RING_APPEAR_SEC, still ? 0 : 0.14)
				d, _ := spring_solve(-1.0, 0.0, f64(om), f64(ze), elapsed)
				r.open_sp = spring_init(f32(1.0 + d))
				anim = true
			}
		}
		sel_now := r.leaving ? r.chosen : r.hovered
		if sel_now >= 0 && sel_now < r.count {
			ge := f64(max(0.0, now - r.glide_at))
			r.sel_alpha_sp = spring_init(ge >= 0.5 ? 1.0 : ease_out_cubic(f32(ge / 0.08)))
			target := f32(sel_now) / f32(r.count)
			if r.glide_from >= 0 && ge < 0.5 {
				om, ze := spring_params(still ? 0.08 : RING_GLIDE_SEC, still ? 0 : 0.05)
				delta := ring_turn_delta(r.glide_from, target)
				d, _ := spring_solve(f64(-delta), 0.0, f64(om), f64(ze), ge)
				cur := target + f32(d)
				r.angle_sp = spring_init(cur - math.floor(cur))
				r.rim_sp = spring_init(ring_rim_target(r, sel_now))
			} else {
				r.angle_sp = spring_init(target)
				r.rim_sp = spring_init(ring_rim_target(r, sel_now))
			}
			r.angle_init = true
			for i in 0 ..< r.count {
				r.icon_pop[i] = spring_init(i == sel_now ? 1 : 0)
			}
		} else {
			r.sel_alpha_sp = spring_init(0)
			for i in 0 ..< r.count do r.icon_pop[i] = spring_init(0)
		}
	}

	open_v := r.open_sp.value
	alpha := clamp(open_v, 0, 1)
	if alpha <= 0.002 {
		if r.leaving do r.leaving = false
		return anim
	}
	scale: f32 = still ? 1.0 : (r.leaving ? (0.94 + 0.06 * open_v) : (0.88 + 0.12 * open_v))

	cx, cy := r.cx, r.cy
	r_out := RING_OUTER * scale
	r_hub := RING_HUB * scale
	rim_w := RING_RIM * scale
	disc := Rect{cx - r_out, cy - r_out, r_out * 2, r_out * 2}

	ring_glass := glass_enabled()
	ring_tok: Glass_Token
	if ring_glass {
		ring_tok = glass_surface_begin(dl, GLASS_ID_LAUNCH_RING, disc, r_out, alpha = alpha, interactive = true)
	} else {
		// Calibrated grounded elevation shadow (two soft analytical passes, matching draw_surface tier 2).
		if th.dark {
			draw_shadow(dl, disc, r_out, 24.0, 10.0, Color{0, 0, 0, 0.48 * alpha})
			draw_shadow(dl, disc, r_out, 5.0, 2.0, Color{0, 0, 0, 0.24 * alpha})
		} else {
			draw_shadow(dl, disc, r_out, 24.0, 8.0, Color{0, 0, 0, 0.10 * alpha})
			draw_shadow(dl, disc, r_out, 5.0, 2.0, Color{0, 0, 0, 0.05 * alpha})
		}
	}
	defer if ring_glass do glass_surface_end(dl, ring_tok)

	sel := r.leaving ? r.chosen : r.hovered
	sel_turn := r.angle_sp.value - math.floor(r.angle_sp.value)
	rim_turn := r.rim_sp.value - math.floor(r.rim_sp.value)
	sel_alpha := clamp(r.sel_alpha_sp.value, 0, 1)

	// Deep architectural neutral base (Rauno dark charcoal #202023 / crisp light #FFFFFF).
	track_col := th.dark ? surface_color(th, 2) : surface_color(th, 5)
	draw_radial_ring_sdf(dl, cx, cy, r_out, r_hub, rim_w, track_col, alpha, r.count, sel_turn, sel_alpha, rim_turn, th.dark, ring_glass)

	// Icons & centre label (faded + scaled cleanly about the ring centre).
	from := dl.count
	for i in 0 ..< r.count {
		ang := f32(i) / f32(r.count) * math.TAU
		pop := clamp(r.icon_pop[i].value, 0, 1.15)
		rad := RING_MARK_R + (still ? 0 : pop * 1.4)
		mx := cx + rad * math.sin(ang)
		my := cy - rad * math.cos(ang)
		ic := i == sel ? th.text : th.text_secondary
		icon_sz := f32(17.5) * (still ? 1.0 : (1.0 + pop * 0.10))
		q0 := dl.count
		draw_launcher_item_icon(dl, r.items[i], mx, my, ic, th, icon_sz)
		// Dim inactive slice icons uniformly (including brand logos) so the active wedge leads cleanly.
		icon_dim := clamp(0.68 + 0.32 * pop, 0.68, 1.0)
		if icon_dim < 0.999 {
			for qi in q0 ..< dl.count {
				dl.quads[qi].a *= icon_dim
				dl.quads[qi].border_a *= icon_dim
			}
		}
	}

	// The centre hub names the active choice, or where the session will land while nothing is chosen.
	label_box := Rect{cx - RING_HUB + 5, cy - 10, (RING_HUB - 5) * 2, 20}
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

@(test)
test_ring_hold_rearms_wake_under_timer_contention :: proc(t: ^testing.T) {
	saved_ring := g_ring
	saved_wake := g_frame_wake_s
	defer {
		g_ring = saved_ring
		g_frame_wake_s = saved_wake
	}
	g_ring = Ring_Press{hovered = -1, chosen = -1}
	now := ring_now()
	g_ring.phase = .Held
	g_ring.key = .T
	g_ring.down_at = now - 0.05 // 50ms into the 230ms hold (e.g. caret blink fired)
	g_frame_wake_s = 0
	ring_frame_tick(&g_app, 1280, 800)
	testing.expect(t, g_frame_wake_s > 0 && g_frame_wake_s <= RING_HOLD_SEC, "ring_frame_tick must re-arm remaining hold wake")
}

@(test)
test_ring_keyboard_step_mod_release_and_haptics :: proc(t: ^testing.T) {
	saved_still := g_marks_still
	g_marks_still = false
	defer g_marks_still = saved_still

	haptic_test_begin()
	defer haptic_test_end()

	r := Ring_Press{hovered = -1, chosen = -1}
	items := [6]Launcher_Item{
		{id = "chat"}, {id = "claude"}, {id = "codex"},
		{id = "terminal"}, {id = "notes"}, {id = "browser"},
	}
	ring_open(&r, 200, 200, items[:], 0, 200, 200, 1.0)
	// Keyboard stepping: no trackpad haptics, wraps cleanly around 6 slices.
	testing.expect(t, ring_step(&r, 1, 1.05))
	testing.expect_value(t, r.hovered, 0)
	testing.expect(t, ring_step(&r, -1, 1.10))
	testing.expect_value(t, r.hovered, 5)
	testing.expect_value(t, len(g_haptic_taps), 0)

	// Shortest-path angular wrap across 12 o'clock: slot 5 (5/6) -> slot 0 (0) goes +1/6, not -5/6.
	r.angle_sp = spring_init(5.0 / 6.0)
	r.sel_alpha_sp = spring_init(1.0)
	r.angle_init = true
	testing.expect(t, ring_track(&r, 200, 130, 1.15)) // 12 o'clock -> slot 0
	testing.expect_value(t, r.hovered, 0)
	testing.expect(t, abs(r.angle_sp.target - 1.0) < 0.01, "short path across 12 o'clock goes to +1.0")
	testing.expect_value(t, len(g_haptic_taps), 1)
	testing.expect_value(t, g_haptic_taps[0].h, Haptic.Alignment)

	// Crossing to slot 1 emits one more alignment tap; staying in slot 1 emits none.
	testing.expect(t, ring_track(&r, 260, 170, 1.20)) // 2 o'clock -> slot 1
	testing.expect_value(t, r.hovered, 1)
	testing.expect(t, !ring_track(&r, 262, 172, 1.21))
	testing.expect_value(t, len(g_haptic_taps), 2)
}
