package diri

import "core:sync"
import "core:testing"
import "core:time"

// The frame clock, the steps it hands out, and the queue events wait in (native_shared.inc.h).

FC_30_DAYS :: f64(30 * 24 * 3600)

// After 30 days the app clock still tells one 240 Hz frame from the next. An f32 steps by 0.25 s there.
@(test)
test_frame_clock_after_30_days :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_frame_now and g_loader_clock are the whole app's
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_now, saved_loader := g_frame_now, g_loader_clock
	defer {g_frame_now, g_loader_clock = saved_now, saved_loader}
	app := new(App_State)
	defer free(app)

	start := f64(81234.5)
	frame_clock_begin(app, start)
	testing.expect_value(t, app.elapsed_sec, 0)
	for hz in ([3]f64{60, 120, 240}) {
		frame_clock_begin(app, start + FC_30_DAYS)
		was := app.elapsed_sec
		for i in 1 ..= 8 {
			frame_clock_begin(app, start + FC_30_DAYS + f64(i) / hz)
			step := app.elapsed_sec - was
			testing.expectf(t, abs(step - 1 / hz) < 1e-9, "%v Hz frame %d stepped %.9f s", hz, i, step)
			was = app.elapsed_sec
		}
	}
	testing.expect_value(t, f32(FC_30_DAYS) + f32(1.0 / 240), f32(FC_30_DAYS)) // what it was before
}

// Reading the clock between frames moves nothing: only a frame does.
@(test)
test_app_clock_is_read_only_between_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_now, saved_loader := g_frame_now, g_loader_clock
	defer {g_frame_now, g_loader_clock = saved_now, saved_loader}
	app := new(App_State)
	defer free(app)
	frame_clock_begin(app, diri_os_media_time() - 3)
	frame_clock_begin(app, diri_os_media_time() - 1)
	was := app.elapsed_sec
	now := app_clock_now(app)
	testing.expectf(t, now >= was + 0.9 && now < was + 30, "%.3f s after a frame at %.3f s", now, was)
	testing.expect_value(t, app.elapsed_sec, was)
}

// The first frame after a rest moves an animation one refresh of this display; a running one gets the
// time that passed.
@(test)
test_first_frame_after_idle_is_one_step :: proc(t: ^testing.T) {
	for fps in ([3]i32{60, 120, 240}) {
		step := f32(1.0 / f64(fps))
		for idle in ([6]f64{0.02, 0.05, 0.08, 0.2, 1, 600}) {
			testing.expectf(t, abs(diri_pacing_dt(idle, false, fps) - step) < 1e-6, "%d Hz after %.2f s", fps, idle)
		}
		testing.expect(t, abs(diri_pacing_dt(1.0 / f64(fps), true, fps) - step) < 1e-6, "a steady frame")
		testing.expect(t, abs(diri_pacing_dt(0.03, true, fps) - 0.03) < 1e-6, "a late frame in a running animation catches up")
		testing.expect(t, abs(diri_pacing_dt(-1, true, fps) - step) < 1e-6, "the clock never runs backwards")
	}
	testing.expect(t, diri_pacing_dt(0.001, false, 120) <= 0.0011, "two frames for one event don't move it twice")
}

// However many events wait, they all arrive, in order, with the time they happened.
@(test)
test_event_queue_keeps_a_burst :: proc(t: ^testing.T) {
	q := diri_evq_new()
	defer diri_evq_free(q)
	for i in 0 ..< 1000 do diri_evq_push(q, i32(Event_Kind.Mouse_Move)).x = f32(i)
	n: i32
	evs := diri_evq_take(q, &n)
	if !testing.expect_value(t, n, 1000) do return
	last := f64(0)
	for i in 0 ..< int(n) {
		testing.expect_value(t, evs[i].x, f32(i))
		testing.expect(t, evs[i].timestamp_s >= last && evs[i].timestamp_s > 0)
		last = evs[i].timestamp_s
	}
	// What was taken stays readable while new events come in: a frame that opened a modal is still on it.
	diri_evq_push(q, i32(Event_Kind.Key_Down)).x = -1
	testing.expect_value(t, evs[0].x, 0)
	evs = diri_evq_take(q, &n)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, evs[0].x, -1)
}

// When even the largest queue is full, a release is never what makes room.
@(test)
test_event_queue_overflow_keeps_releases :: proc(t: ^testing.T) {
	q := diri_evq_new()
	defer diri_evq_free(q)
	diri_evq_push(q, i32(Event_Kind.Mouse_Up)).x = 1
	diri_evq_push(q, i32(Event_Kind.Key_Up)).x = 2
	for i in 0 ..< 40000 do diri_evq_push(q, i32(Event_Kind.Mouse_Move)).x = f32(i)
	diri_evq_push(q, i32(Event_Kind.Mouse_Up)).x = 3
	n: i32
	evs := diri_evq_take(q, &n)
	ups: int
	for e in evs[:n] do if e.kind == .Mouse_Up || e.kind == .Key_Up do ups += 1
	testing.expect_value(t, ups, 3)
	testing.expect_value(t, evs[n - 1].x, 3)
	testing.expect(t, n >= 10000, "and most of the rest is there")
}

when ODIN_OS == .Darwin {

	@(private = "file")
	g_fc: struct {
		kinds: [8]Event_Kind,
		n:     int,
		dt:    f32,
	}

	@(private = "file")
	fc_frame :: proc "c" (events: [^]Event, n: i32, dt: f32) -> bool {
		g_fc.n = int(n)
		g_fc.dt = dt
		for i in 0 ..< min(int(n), len(g_fc.kinds)) do g_fc.kinds[i] = events[i].kind
		return false
	}

	// An open panel runs its own event loop inside the frame that opened it. The release of the click,
	// and whatever else reaches the window until it closes, belongs to the next frame.
	@(private = "file")
	fc_modal_frame :: proc "c" (events: [^]Event, n: i32, dt: f32) -> bool {
		diri_os_test_view_push(i32(Event_Kind.Mouse_Up))
		for _ in 0 ..< 200 do diri_os_test_view_push(i32(Event_Kind.Mouse_Move)) // makes the queue grow
		diri_os_test_view_push(i32(Event_Kind.Key_Up))
		return fc_frame(events, n, dt) // the events this frame was given are still the same ones
	}

	@(test)
	test_events_during_a_modal_reach_the_next_frame :: proc(t: ^testing.T) {
		sync.mutex_lock(&g_dterm_test_mu) // swaps the view's frame proc
		defer sync.mutex_unlock(&g_dterm_test_mu)
		if !testing.expect(t, diri_os_test_view_open(400, 300)) do return
		defer diri_os_test_view_close()

		diri_os_test_view_push(i32(Event_Kind.Mouse_Down))
		diri_os_test_view_frame(fc_modal_frame)
		testing.expect_value(t, g_fc.n, 1)
		testing.expect_value(t, g_fc.kinds[0], Event_Kind.Mouse_Down)
		testing.expect(t, diri_os_test_view_wants_frame(), "a frame is due for what came in")
		diri_os_test_view_frame(fc_frame)
		testing.expect_value(t, g_fc.n, 202)
		testing.expect_value(t, g_fc.kinds[0], Event_Kind.Mouse_Up)
		diri_os_test_view_frame(fc_frame)
		testing.expect_value(t, g_fc.n, 0)
		testing.expect(t, !diri_os_test_view_wants_frame())
	}

	// The view's own path: rest for 120 ms, then wake.
	@(test)
	test_view_wakes_with_one_step :: proc(t: ^testing.T) {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		if !testing.expect(t, diri_os_test_view_open(400, 300)) do return
		defer diri_os_test_view_close()
		diri_os_test_view_frame(fc_frame)
		time.sleep(120 * time.Millisecond)
		diri_os_test_view_push(i32(Event_Kind.Mouse_Down))
		diri_os_test_view_frame(fc_frame)
		testing.expectf(t, g_fc.dt > 0 && g_fc.dt <= 1.0 / 59, "the first frame stepped %.1f ms", g_fc.dt * 1000)
	}
}
