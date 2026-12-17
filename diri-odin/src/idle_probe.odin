package diri

import "core:fmt"
import "core:os"
import "core:strconv"
import "../sysport/posix"
import "core:time"

// ── Idle probe: frames and wakeups of an app nobody is touching ──────────────
// The window renders only when something asks: a frame that wants more (animation), a render
// request (data, background job done), a timed wake (caret blink, a relative time turning over),
// the daemon socket or a terminal's output. This runs app_frame under the same rules without a
// window, so a bench or test sees exactly the frames an idle window would draw.
//
// The scheduler watches the platform's counters directly (render requests are counted when made,
// the timed wake's deadline is read back), so it also works on a test thread that never runs the
// main queue. On the main thread (the bench binary) it also services the run loop, which delivers
// background-job completions and socket reads as they happen in the app.
//
// Visible states: focused (key) or unfocused, and occluded (covered or minimized): a covered
// window gets no vsync, so animation frames and timed wakes don't run; data still ticks the app.

Idle_Trigger :: enum {
	Anim, // the previous frame asked for more
	Request, // diri_os_request_render (data, a background job finished)
	Timer, // diri_os_request_render_after came due
	Socket, // daemon socket bytes that changed something on screen
	Pty, // terminal output
}

Idle_Probe :: struct {
	secs:        f64,
	frames:      int,
	by_trigger:  [Idle_Trigger]int,
	loop_wakes:  i32, // main run loop wakeups (main thread only)
	cpu_ms:      f64, // process CPU time, all threads
	idle_wakeups: u64, // kernel package-idle wakeups (top's IDLEW), all threads
	int_wakeups: u64, // kernel interrupt wakeups, all threads
	frame_ms:    f64, // app_frame time summed
	asked:       i32, // wakes the app asked for: render requests plus timed wakes
	thread_cpu_ms: f64, // CPU time of the thread running the frames (the main thread in the app)
}

@(private = "file")
idle_thread_cpu_ms :: proc() -> f64 {
	ts: posix.timespec
	posix.clock_gettime(.THREAD_CPUTIME_ID, &ts)
	return f64(ts.tv_sec) * 1000 + f64(ts.tv_nsec) / 1e6
}

when NATIVE_PLATFORM {
	foreign import idle_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign idle_lib {
		diri_os_headless_live        :: proc(on, occluded, key: bool) ---
		diri_os_headless_wait        :: proc(seconds: f64) -> bool ---
		diri_os_headless_timer_in_ms :: proc() -> f64 ---
		diri_os_headless_take_timer  :: proc() -> bool ---
		diri_os_headless_live_counts :: proc(out_wakes4: ^[4]i32, out_loop_wakes: ^i32) ---
		diri_os_proc_usage           :: proc(out_cpu_ms: ^f64, out_idle_wakeups, out_interrupt_wakeups: ^u64) ---
		diri_os_wake_owner_only      :: proc(on: bool) ---
	}
}

Idle_Frame_Fn :: proc(dt: f32) -> (ms: f64, wants_more: bool)

// Runs `settle` seconds (startup work, first scans; not counted), then `measure` seconds counted.
// `frame` renders one frame. The first frame always runs.
idle_probe_run :: proc(frame: Idle_Frame_Fn, settle, measure: f64, occluded := false, key := true) -> (res: Idle_Probe) {
	diri_os_headless_live(true, occluded, key)
	defer diri_os_headless_live(false, false, true)
	g_ca_marks_force = true // a visible window hosts working marks in Core Animation
	defer g_ca_marks_force = false

	req0, after0: i32
	diri_os_wake_counts(&req0, &after0)
	asked0 := req0 + after0
	wakes0: [4]i32
	loop0: i32
	diri_os_headless_live_counts(&wakes0, &loop0)

	t0 := time.tick_now()
	last := t0
	counting := settle <= 0
	cpu0: f64
	iw0, intw0: u64
	tcpu0 := idle_thread_cpu_ms()
	if counting do diri_os_proc_usage(&cpu0, &iw0, &intw0)
	more := true
	trig := Idle_Trigger.Request
	for {
		el := time.duration_seconds(time.tick_since(t0))
		if !counting && el >= settle {
			counting = true
			diri_os_proc_usage(&cpu0, &iw0, &intw0)
			tcpu0 = idle_thread_cpu_ms()
			diri_os_headless_live_counts(&wakes0, &loop0)
			r, a: i32
			diri_os_wake_counts(&r, &a)
			asked0 = r + a
		}
		if el >= settle + measure do break
		due := false
		if more && !occluded {
			// Animation: the display link's next tick at the app's asked rate.
			fps := max(diri_os_anim_fps(), 1)
			idle_probe_wait(1.0 / f64(fps))
			due, trig = true, .Anim
		} else {
			left := settle + measure - el
			if !counting do left = settle - el
			due, trig = idle_probe_wait_for_cause(left, occluded, &req0)
		}
		if !due do continue
		now := time.tick_now()
		dt := f32(time.duration_seconds(time.tick_diff(last, now)))
		last = now
		ms: f64
		ms, more = frame(dt)
		diri_os_wake_counts(&req0, &after0) // requests made during the frame wake the next one
		_ = after0
		if counting {
			res.frames += 1
			res.by_trigger[trig] += 1
			res.frame_ms += ms
		}
	}
	cpu1: f64
	iw1, intw1: u64
	diri_os_proc_usage(&cpu1, &iw1, &intw1)
	wakes1: [4]i32
	loop1: i32
	diri_os_headless_live_counts(&wakes1, &loop1)
	res.secs = measure
	r1, a1: i32
	diri_os_wake_counts(&r1, &a1)
	res.asked = r1 + a1 - asked0
	res.cpu_ms = cpu1 - cpu0
	res.thread_cpu_ms = idle_thread_cpu_ms() - tcpu0
	res.idle_wakeups = iw1 - iw0
	res.int_wakeups = intw1 - intw0
	res.loop_wakes = loop1 - loop0
	return
}

@(private = "file")
idle_probe_wait :: proc(secs: f64) {
	t := time.tick_now()
	_ = diri_os_headless_wait(secs) // a request during an animation wait is drawn by that frame anyway
	if left := secs - time.duration_seconds(time.tick_since(t)); left > 0 do time.sleep(time.Duration(left * f64(time.Second)))
}

// Waits up to `secs` for something that asks for a frame. Requests made since the last frame
// count at once; a due timed wake counts unless the window is occluded.
@(private = "file")
idle_probe_wait_for_cause :: proc(secs: f64, occluded: bool, req_seen: ^i32) -> (bool, Idle_Trigger) {
	deadline := time.tick_now()
	end := secs
	for {
		req, after: i32
		diri_os_wake_counts(&req, &after)
		if req != req_seen^ {
			req_seen^ = req
			return true, .Request
		}
		if diri_os_headless_take_timer() {
			if !occluded do return true, .Timer
			continue
		}
		el := time.duration_seconds(time.tick_since(deadline))
		if el >= end do return false, .Request
		step := end - el
		if tm := diri_os_headless_timer_in_ms(); tm >= 0 do step = min(step, tm / 1000.0 + 0.0005)
		before: [4]i32
		lw: i32
		diri_os_headless_live_counts(&before, &lw)
		t := time.tick_now()
		if diri_os_headless_wait(step) {
			after4: [4]i32
			diri_os_headless_live_counts(&after4, &lw)
			if after4[2] != before[2] do return true, .Socket
			if after4[3] != before[3] do return true, .Pty
			if after4[1] != before[1] && !occluded do return true, .Timer
			continue // a request: picked up by the counter above
		}
		// Off the main thread the run loop has no sources and returns at once: sleep instead.
		if left := step - time.duration_seconds(time.tick_since(t)); left > 0.0005 {
			time.sleep(time.Duration(left * f64(time.Second)))
		}
	}
}

idle_probe_print :: proc(label: string, r: Idle_Probe) {
	s := max(r.secs, 0.001)
	fmt.printf(
		`{{"case":"idlewake","view":"%s","secs":%.0f,"frames_per_s":%.2f,"wakes_asked_per_s":%.2f,"anim":%d,"request":%d,"timer":%d,"socket":%d,"pty":%d,"cpu_pct":%.2f,"frame_thread_cpu_pct":%.3f,"frame_ms_per_s":%.2f,"main_loop_wakes_per_s":%.2f,"idle_wakeups_per_s":%.2f,"interrupt_wakeups_per_s":%.2f}}` + "\n",
		label, r.secs, f64(r.frames) / s, f64(r.asked) / s, r.by_trigger[.Anim], r.by_trigger[.Request], r.by_trigger[.Timer], r.by_trigger[.Socket], r.by_trigger[.Pty],
		r.cpu_ms / (s * 10.0), r.thread_cpu_ms / (s * 10.0), r.frame_ms / s, f64(r.loop_wakes) / s, f64(r.idle_wakeups) / s, f64(r.int_wakeups) / s,
	)
}

// ── `--bench idlewake [--state f] [--sock s] [--secs n]` ─────────────────────
// The app's own startup (main), headless: views and layout restored, the after-first-frame jobs
// (usage scan, model refresh, launcher scan), and the daemon at --sock when one answers (else
// the state file, as when no daemon runs). Settles 10 s, then counts --secs seconds focused,
// unfocused and occluded. Run with HOME at a scratch copy: it reads and writes under ~/.diri-odin.
@(private = "file")
g_idle_bench: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
}

@(private = "file")
idle_bench_frame :: proc(dt: f32) -> (ms: f64, wants_more: bool) {
	bg: [4]f32
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	t := time.tick_now()
	wants_more = app_frame(nil, 0, 1280, 800, dt, g_idle_bench.quads, g_idle_bench.qcap, &g_idle_bench.qc, &bg, &dark, &ime)
	return time.duration_milliseconds(time.tick_since(t)), wants_more
}

bench_idlewake :: proc(state_path, sock, secs_s: string) -> int {
	if !diri_os_headless_init(2.0, 1.0) do return 1
	g_idle_bench.quads = diri_os_headless_quad_buf(&g_idle_bench.qcap)
	secs := 20.0
	if n, ok := strconv.parse_f64(secs_s); ok && n > 0 do secs = n
	app_init()
	ui_view_enable(&g_app, ui_view_default_path())
	g_app.layout_store.path = layout_default_path()
	themes_store_init(themes_default_path())
	updater_init(&g_app.updater, DEFAULT_APP_VERSION, DEFAULT_APP_BUILD, DEFAULT_APPCAST_URL, false)
	voice_init(&g_app.voice)
	computer_use_init(&g_app.computer_use, true)
	state := len(state_path) > 0 ? state_path : diri_default_state_path()
	daemon_client_init(&g_app.client, sock, state, diri_default_log_path())
	dterm_client_set_daemon_sock(sock)
	connected := len(sock) > 0 && daemon_client_try_connect_fast(&g_app.client, 500)
	if connected {
		daemon_client_send_hello(&g_app.client)
		diri_os_watch_fd(g_app.client.fd.? or_else -1)
		if g_app.client.has_state {
			g_app.daemon_sync_ver = g_app.client.roster_version
			g_app.daemon_stream_ver = g_app.client.dirty_version
			sync_app_from_daemon(&g_app)
		}
	} else if store_state_load(state, &g_app.client.state) {
		store_state_clear_running(&g_app.client.state)
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	} else {
		fmt.eprintf("bench idlewake: no daemon at %q and no state at %q\n", sock, state)
		return 1
	}
	g_app.onboarding.active = false
	perf_init(replay = true)
	diri_os_set_pump_fn(app_daemon_pump)
	diri_os_headless_live(true, false, true) // the fd watch attaches only in live mode
	diri_os_watch_fd(g_app.client.fd.? or_else -1)
	_, _ = idle_bench_frame(1.0 / 60)
	on_after_first_frame(nil)
	fmt.eprintf("bench idlewake: pid %d, daemon %v, %d threads\n", os.get_pid(), connected, g_app.agent_count)
	idle_probe_print("focused", idle_probe_run(idle_bench_frame, 10, secs))
	idle_probe_print("unfocused", idle_probe_run(idle_bench_frame, 1, secs, key = false))
	idle_probe_print("occluded", idle_probe_run(idle_bench_frame, 1, secs, occluded = true))
	return 0
}
