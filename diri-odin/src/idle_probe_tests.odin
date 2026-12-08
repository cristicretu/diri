package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Idle app, real frame: a fixture of three projects and nine threads, the app started on it with
// a scratch HOME, then left alone. Once settled the window must draw nothing and ask for no
// wakes, focused, unfocused or covered. A thread working on screen with no output may only move
// its seconds counter: about one frame a second (it was 20).

IDLE_TEST_SETTLE :: 1.5
IDLE_TEST_SECS :: 2.5

@(private = "file")
idle_test_home :: proc(tag: string) -> string {
	h := fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, tag, os.get_pid())
	wl_remove_tree(h)
	_ = os.make_directory_all(h)
	return h
}

@(private = "file")
idle_test_state_json :: proc(home: string, running: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-idle-0"}},"groups":[`)
	for g in 0 ..< 3 {
		if g > 0 do strings.write_string(&b, ",")
		fmt.sbprintf(&b, `{{"name":"project %d","path":"%s"}}`, g, home)
	}
	strings.write_string(&b, `],"threads":[`)
	now := diri_now_unix()
	for i in 0 ..< 9 {
		if i > 0 do strings.write_string(&b, ",")
		run := running && i == 0
		fmt.sbprintf(&b, `{{"id":"t-idle-%d","group_idx":%d,"title":"Thread %d","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":%v,"updated_at":%d,"messages":[`,
			i, i % 3, i, home, run, now - i64(i) * 400)
		fmt.sbprintf(&b, `{{"from_user":true,"model_id":"claude-opus-5-5","text":"Read the README and summarize it.","steps":[]}}`)
		if !run do fmt.sbprintf(&b, `,{{"from_user":false,"model_id":"claude-opus-5-5","text":"The README describes the build and the tests.","steps":["Read README.md"]}}`)
		// Working: its reply has started and it is now in a long tool call (no output arriving).
		if run do fmt.sbprintf(&b, `,{{"from_user":false,"model_id":"claude-opus-5-5","text":"Reading it now.","steps":["Read README.md","Run make test"],"started_at":%d}}`, now - 30)
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

@(private = "file")
g_idle_test: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
}

@(private = "file")
idle_test_frame :: proc(dt: f32) -> (ms: f64, wants_more: bool) {
	bg: [4]f32
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	t := time.tick_now()
	wants_more = app_frame(nil, 0, 1280, 800, dt, g_idle_test.quads, g_idle_test.qcap, &g_idle_test.qc, &bg, &dark, &ime)
	return time.duration_milliseconds(time.tick_since(t)), wants_more
}

@(private = "file")
idle_test_start :: proc(t: ^testing.T, home: string, running: bool) -> bool {
	// The app's state lives across frames, which run in the default context: allocate it there.
	context.allocator = runtime.default_allocator()
	// Other tests run beside this one: only this thread's render requests are the app's. Off in
	// the test's defer.
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	if os.write_entire_file(path, transmute([]u8)idle_test_state_json(home, running)) != nil do return false
	app_init()
	if !store_state_load(path, &g_app.client.state) do return false
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-idle-0" do select_agent(&g_app, ai)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	g_idle_test.quads = diri_os_headless_quad_buf(&g_idle_test.qcap)
	// A caret blinks for CARET_BLINK_STOP_SEC after launch or input, then holds still
	// (caret_blink.odin, tested there). Start the probe as if that had passed.
	_, _ = idle_test_frame(1.0 / 60)
	g_caret.reset_at = caret_clock_now(&g_caret) - CARET_BLINK_STOP_SEC - 1
	return true
}

@(test)
test_idle_app_draws_nothing_once_settled :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	saved, _ := os.lookup_env("HOME", context.temp_allocator)
	defer os.set_env("HOME", saved)
	defer {
		diri_os_wake_owner_only(false)
		context.allocator = runtime.default_allocator()
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	home := idle_test_home("idle")
	defer { wl_remove_tree(home); delete(home) }
	if !testing.expect(t, idle_test_start(t, home, false), "fixture state loads") do return
	testing.expect(t, g_app.agent_count >= 9, "the fixture's threads are in the sidebar")

	focused := idle_probe_run(idle_test_frame, IDLE_TEST_SETTLE, IDLE_TEST_SECS)
	idle_probe_print("fixture focused", focused)
	testing.expectf(t, focused.frames == 0, "focused: %d frames in %.1f s (anim %d, request %d, timer %d)", focused.frames, IDLE_TEST_SECS, focused.by_trigger[.Anim], focused.by_trigger[.Request], focused.by_trigger[.Timer])
	testing.expectf(t, focused.asked == 0, "focused: %d wakes asked", focused.asked)

	unfocused := idle_probe_run(idle_test_frame, 0.3, IDLE_TEST_SECS, key = false)
	idle_probe_print("fixture unfocused", unfocused)
	testing.expectf(t, unfocused.frames == 0, "unfocused: %d frames (anim %d, request %d, timer %d)", unfocused.frames, unfocused.by_trigger[.Anim], unfocused.by_trigger[.Request], unfocused.by_trigger[.Timer])
	testing.expectf(t, unfocused.asked == 0, "unfocused: %d wakes asked", unfocused.asked)

	occluded := idle_probe_run(idle_test_frame, 0.3, IDLE_TEST_SECS, occluded = true)
	idle_probe_print("fixture occluded", occluded)
	testing.expectf(t, occluded.frames == 0, "occluded: %d frames", occluded.frames)
}

@(test)
test_idle_working_thread_ticks_once_a_second :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	saved, _ := os.lookup_env("HOME", context.temp_allocator)
	defer os.set_env("HOME", saved)
	defer {
		diri_os_wake_owner_only(false)
		context.allocator = runtime.default_allocator()
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	home := idle_test_home("idle-working")
	defer { wl_remove_tree(home); delete(home) }
	if !testing.expect(t, idle_test_start(t, home, true), "fixture state loads") do return

	r := idle_probe_run(idle_test_frame, IDLE_TEST_SETTLE, IDLE_TEST_SECS)
	idle_probe_print("fixture working on screen", r)
	// Count only frames this screen schedules itself: other tests running in parallel
	// touch the shared app state and can request a redraw of their own.
	fps := f64(r.by_trigger[.Timer] + r.by_trigger[.Anim]) / IDLE_TEST_SECS
	// One frame per wall-clock second for "Thinking · 4s", plus at most one boundary straddle.
	testing.expectf(t, fps <= 1.0 + 1.0 / IDLE_TEST_SECS + 0.01, "working on screen: %.1f frames/s (anim %d, timer %d, request %d)", fps, r.by_trigger[.Anim], r.by_trigger[.Timer], r.by_trigger[.Request])
	testing.expectf(t, r.by_trigger[.Anim] == 0, "no animation frames: %d", r.by_trigger[.Anim])

	// Settle past one full tick: the on-screen run's next once-a-second redraw may already be due.
	occluded := idle_probe_run(idle_test_frame, 1.1, IDLE_TEST_SECS, occluded = true)
	idle_probe_print("fixture working, covered", occluded)
	self := occluded.by_trigger[.Timer] + occluded.by_trigger[.Anim]
	testing.expectf(t, self == 0, "covered: %d self-scheduled frames", self)
}
