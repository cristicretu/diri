package diri

// The window that opens after Restart (update_ready.odin) arrives with a wave: the welcome's
// (wave.odin), but a ring out of the "Updated" note in the colours of the app's icon, so the new
// version comes in from the place the person asked for it.
//
// There is nothing to keep from before the restart: that app has quit. So the wave leaves an empty
// window, the theme's own background with nothing drawn on it, which is what a window is before an
// app fills it. That window is shown from the first frame until the app has heard from the daemon
// (or UW_WAIT_MAX), so its sessions don't pop in under the wave; then the frame it starts in is
// kept as that empty picture and the app is carried in from the note.
//
// Once per update: only when update.json says the window was in front at Restart, and the launch
// after it says "Updated". Never on an ordinary launch, and never when the new window opens hidden
// (the platform drops a wave nobody sees). Reduce Motion: the empty window fades into the app.

UW_WAIT_MAX :: f32(1.0) // the longest the empty window waits for the daemon

Update_Wave :: struct {
	waiting: bool, // the empty window is up, the wave not yet
	since:   f64, // g_frame_now of its first frame, 0: none yet
	waited:  f32, // by the clock: it wakes a few times a second, so its frames' steps don't add up to the time
	mouse:   [2]f32, // where the pointer went meanwhile
	moved:   bool,
}

g_uw: Update_Wave
g_uw_ready: bool // headless renders: the daemon has answered
g_uw_force_reduce: bool // headless renders

// update_note_init, once: is this the launch after a Restart that asked for it?
update_wave_init :: proc() {
	if !g_un.back_due || !g_un.back_wave do return
	g_un.back_wave = false
	g_uw = {waiting = true}
}

// The empty window is up: nothing in the app is shown, hovered or clicked yet.
update_wave_waiting :: proc() -> bool {return g_uw.waiting}

// app_frame, before any event is handled.
update_wave_frame_begin :: proc(events: []Event) {
	if !g_uw.waiting do return
	wave_prepare() // compiled in the background while the window waits (the window has a GPU by now)
	if g_uw.since == 0 do g_uw.since = g_frame_now
	g_uw.waited = f32(g_frame_now - g_uw.since)
	for &ev in events {
		#partial switch ev.kind {
		case .Mouse_Move:
			g_uw.mouse, g_uw.moved = {ev.x, ev.y}, true
			ev.kind = .None
		case .Mouse_Down, .Mouse_Up, .Right_Mouse_Down, .Middle_Click, .Scroll:
			ev.kind = .None
		}
	}
	g_app.mouse_x, g_app.mouse_y = -1000, -1000
}

// app_frame, once the frame is built. While waiting the window gets none of it, only its
// background; the frame the wave starts in is that same empty window, kept as the wave's picture.
update_wave_frame_end :: proc(app: ^App_State, quad_count: ^i32, w, h: f32) {
	if !g_uw.waiting do return
	quad_count^ = 0
	ready := g_uw_ready || (daemon_client_connected(&app.client) && app.layout_store.restored && app.client.terms_version > 0)
	if !ready && g_uw.waited < UW_WAIT_MAX {
		diri_os_request_render_after(f64(min(UW_WAIT_MAX - g_uw.waited, 0.1)) * 1000 + 1)
		return
	}
	g_uw.waiting = false
	src := g_un.back_r
	// Nowhere to come from (the note had no room this frame): the plain fade.
	reduce := (g_uw_ready ? g_uw_force_reduce : diri_os_reduce_motion()) || src.w < 1
	if src.w < 1 do src = Rect{w * 0.5 - 1, h * 0.5 - 1, 2, 2}
	wave_start(src, nil, w, h, reduce, .Update)
	// The pointer is given back where it went, when the wave lets go of it.
	g_wave.mouse, g_wave.mouse_seen = g_uw.mouse, g_uw.moved
	if !wave_playing() && g_uw.moved do g_app.mouse_x, g_app.mouse_y = g_uw.mouse.x, g_uw.mouse.y
}
