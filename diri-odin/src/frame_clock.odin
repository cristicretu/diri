package diri

// One clock for a frame. The platform stamps every frame with the time its vsync fired (or the
// time it began, when input or a timer drove it) and every event with the time the OS saw it, on
// the same monotonic clock. app_frame reads the frame's stamp once, here, and everything a frame
// draws or times takes it from g_frame_now or App_State.elapsed_sec: two marks drawn in the same
// frame never disagree about what time it is, and "0.4 s since the click" compares like with like.

FRAME_DT_MAX :: f32(0.05) // a frame that took longer moves springs this much and no further

g_cursor_now: Cursor_Kind // the pointer's shape this frame
g_frame_now: f64 // this frame's time in seconds, on diri_os_frame_time's clock

// Headless frames follow each other in under a millisecond. A test of what the pointer's speed does
// sets this, and each frame is that long.
g_frame_test_dt: f64 // tests only

frame_time_now :: proc() -> f64 {
	when ODIN_TEST do if g_frame_test_dt > 0 do return g_frame_now + g_frame_test_dt
	return diri_os_frame_time()
}

frame_clock_begin :: proc(app: ^App_State, now: f64) {
	g_frame_now = now
	g_frame_wake_s = 0
	if !app.clock_started {
		app.clock_start_s = now
		app.clock_started = true
	}
	app.elapsed_sec = now - app.clock_start_s // the platform never hands a frame an older time than the last one
	g_loader_clock = now // ca_marks.odin: working marks' phase clock
}

// Seconds since the app's first frame, read between frames (term_pump.odin). Writes nothing: only
// a frame moves App_State.elapsed_sec.
app_clock_now :: proc(app: ^App_State) -> f64 {
	if !app.clock_started do return app.elapsed_sec
	return diri_os_media_time() - app.clock_start_s
}

// When an event happened. An event with no stamp (tests, synthetic events) happened now.
event_time :: proc(ev: Event) -> f64 {
	return ev.timestamp_s > 0 ? ev.timestamp_s : g_frame_now
}

// Timed redraws the parts of a frame ask for while it is built: the platform hears of the earliest,
// once, when the frame is done.
g_frame_wake_s: f64 // seconds from this frame, 0: none

frame_wake_after :: proc(s: f64) {
	if g_frame_wake_s <= 0 || s < g_frame_wake_s do g_frame_wake_s = s
}

frame_wake_flush :: proc() {
	if g_frame_wake_s > 0 do diri_os_request_render_after(g_frame_wake_s * 1000.0)
	g_frame_wake_s = 0
}
