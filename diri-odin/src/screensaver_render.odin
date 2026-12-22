package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// `diri-odin --render-screensaver OUT [light]`: the screensaver, headless, through the real
// app_frame on a made-up set of chats, on a stepped clock. HOME is OUT/home.
//   app.png          the app, just before the idle time runs out
//   fade-NN.png      NN = percent of the fade to black
//   f-NNNN.png       every 3rd frame of 60 s of it (20 per second): more than one lap; all of them with `60fps`, 180 s with `180s`
//   `narrow`: a 500 x 900 window
//   `christmas`: as it is that week; `ice`: only the frames with ice in the window, 10 per second (30 with `60fps`)
//   wake.png         the frame after a click on the black: the app, and the click went nowhere
//   settings.png     Settings › Appearance with its row
// `time` instead: GPU time per screensaver frame in a 1728 x 1117 window at 2x, no PNGs.

@(private = "file")
Sr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
sr: Sr

@(private = "file")
sr_frame :: proc(events: []Event, dt: f32) {
	dark: bool
	ime: [4]f32
	g_ss.fake_now += f64(dt)
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), sr.w, sr.h, dt, sr.quads, sr.cap, &sr.qc, &sr.bg, &dark, &ime)
}

@(private = "file")
sr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", sr.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), sr.qc, sr.w, sr.h, &sr.bg[0]) do fmt.eprintln("render failed:", path)
}

screensaver_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-screensaver: give an absolute OUT")
		return 2
	}
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	sr.w, sr.h = 1280, 800
	if slice.contains(args, "narrow") do sr.w, sr.h = 500, 900
	if !diri_os_headless_init(slice.contains(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-screensaver: Metal unavailable")
		return 1
	}
	sr.quads = diri_os_headless_quad_buf(&sr.cap)
	sr.out = out
	g_ss.fake_clock = true
	g_ss.fake_christmas = slice.contains(args, "christmas")
	g_welcome_headless, g_wave_headless = true, true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = !slice.contains(args, "light")
	g_themes.builtin_auto = false
	if g_app.agent_count > 0 do select_agent(&g_app, 0)
	if slice.contains(args, "time") do return sr_time()
	dt := f32(1.0 / 60)
	for _ in 0 ..< 30 do sr_frame(nil, dt)

	// Idle until just before the wait runs out.
	g_ss.fake_now = g_ss.last_input + SS_IDLE_SEC - 0.5
	sr_frame(nil, dt)
	sr_png("app")
	fmt.printf("before the wait ran out: on=%v\n", g_ss.on)
	for !g_ss.on do sr_frame(nil, dt)
	start := g_ss.since
	for pct in ([]int{25, 50, 75}) {
		for g_ss.fake_now - start < SS_FADE_SEC * f64(pct) / 100 do sr_frame(nil, dt)
		sr_png(fmt.tprintf("fade-%02d", pct))
	}
	for g_ss.fake_now - start < SS_FADE_SEC + 0.05 do sr_frame(nil, dt)
	every := slice.contains(args, "60fps") ? 1 : 3
	secs := slice.contains(args, "180s") ? 180 : 60 // long enough for every ride and moment
	ride: Sr_Ride
	moment: bool
	for i in 0 ..< secs * 60 {
		sr_frame(nil, dt)
		if g_sr.cam.chase > 0 && (g_sr.ride != ride || i == 0) do fmt.printf("%5.1f s  ride %v\n", f32(i) / 60, g_sr.ride)
		if g_sr.cam.chase > 0 do ride = g_sr.ride
		if g_sm.on && !moment do fmt.printf("%5.1f s  moment %v\n", f32(i) / 60, g_sm.kind)
		moment = g_sm.on
		if slice.contains(args, "ice") {
			if g_sx.on && i % (every * 2) == 0 do sr_png(fmt.tprintf("i-%04d", i / (every * 2)))
		} else if i % every == 0 do sr_png(fmt.tprintf("f-%04d", i / every))
	}

	// A click on the sidebar's first row wakes it; the row underneath must not take it.
	active_before := g_app.active_agent
	cx, cy := f32(110), f32(222) // "Update the API docs"
	sr_frame({Event{kind = .Mouse_Move, x = cx, y = cy}, Event{kind = .Mouse_Down, x = cx, y = cy, key = Key_Code(1)}}, dt)
	sr_frame({Event{kind = .Mouse_Up, x = cx, y = cy}}, dt)
	sr_frame(nil, dt)
	sr_png("wake")
	fmt.printf("after the click: on=%v, active session unchanged=%v\n", g_ss.on, g_app.active_agent == active_before)

	g_app.settings_tab = .Appearance
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	for _ in 0 ..< 60 do sr_frame(nil, dt)
	sr_png("settings")
	return 0
}

@(private = "file")
sr_time :: proc() -> int {
	sr.w, sr.h = 1728, 1117
	dt := f32(1.0 / 60)
	for _ in 0 ..< 30 do sr_frame(nil, dt)
	app_ms: [dynamic]f64
	for _ in 0 ..< 60 {
		sr_frame(nil, dt)
		append(&app_ms, diri_os_headless_frame_gpu_ms(sr.qc, sr.w, sr.h, &sr.bg))
	}
	ss_start(&g_ss, g_ss.fake_now, sr.w, sr.h)
	g_ss.since -= SS_FADE_SEC + 1
	ms, cpu: [dynamic]f64
	most: i32
	for _ in 0 ..< 60 * 60 { // over a lap: from above, the ride, and the d standing
		from := time.tick_now()
		sr_frame(nil, dt)
		append(&cpu, time.duration_milliseconds(time.tick_since(from)))
		most = max(most, sr.qc)
		append(&ms, diri_os_headless_frame_gpu_ms(sr.qc, sr.w, sr.h, &sr.bg))
	}
	for kind in Sm_Kind { // each moment at its height, over the same flight
		fx_ms: [dynamic]f64
		for i in 0 ..< 120 {
			g_sm.on, g_sm.kind, g_sm.t = true, kind, kind == .Ice ? f32(i) / 60 : SM_SEC / 2 // ice grows by the clock
			sr_frame(nil, dt)
			append(&fx_ms, diri_os_headless_frame_gpu_ms(sr.qc, sr.w, sr.h, &sr.bg))
		}
		slice.sort(fx_ms[:])
		fmt.printf("moment %v: GPU median %.2f ms, p95 %.2f ms\n", kind, fx_ms[60], fx_ms[114])
	}
	slice.sort(cpu[:])
	slice.sort(app_ms[:])
	slice.sort(ms[:])
	fmt.printf("3456 x 2234 px: app frame GPU median %.2f ms; screensaver GPU median %.2f ms, p95 %.2f ms, max %.2f ms; CPU median %.2f ms, p95 %.2f ms; most quads %d\n", app_ms[len(app_ms) / 2], ms[len(ms) / 2], ms[len(ms) * 95 / 100], ms[len(ms) - 1], cpu[len(cpu) / 2], cpu[len(cpu) * 95 / 100], most)
	return 0
}
