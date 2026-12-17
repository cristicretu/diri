package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-screensaver OUT [light]`: the screensaver, headless, through the real
// app_frame on a made-up set of chats, on a stepped clock. HOME is OUT/home.
//   app.png          the app, just before the idle time runs out
//   fade-NN.png      NN = percent of the fade to black
//   f-NNNN.png       every 3rd frame of 24 s of bouncing (20 per second)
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
	if !diri_os_headless_init(slice.contains(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-screensaver: Metal unavailable")
		return 1
	}
	sr.quads = diri_os_headless_quad_buf(&sr.cap)
	sr.out = out
	g_ss.fake_clock = true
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
	// Start where it reaches the bottom-right corner 8 s in: the hit everyone waits for, on film.
	room := ss_room(sr.w, sr.h)
	g_ss.pos = {room[0] - 8 * SS_SPEED, room[1] - 8 * SS_SPEED}
	g_ss.vel = {SS_SPEED, SS_SPEED}
	for i in 0 ..< 24 * 60 {
		sr_frame(nil, dt)
		if i % 3 == 0 {
			sr_png(fmt.tprintf("f-%04d", i / 3))
		} else if wave_playing() {
			sr_png("wave-scratch") // the wave takes its pictures while a frame is drawn: draw them all
		}
		if wave_playing() do sr_png(fmt.tprintf("w-%04d", i)) // the corner's wave at 60 fps
	}
	fmt.printf("corner wave ran: %v\n", g_ss.hold_until > 0)
	fmt.printf("24 s: %d bounces, %d corners, word %.0f pt\n", g_ss.bounces, g_ss.corners, ss_word_size(sr.w, sr.h))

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
	ms: [dynamic]f64
	for _ in 0 ..< 240 {
		sr_frame(nil, dt)
		append(&ms, diri_os_headless_frame_gpu_ms(sr.qc, sr.w, sr.h, &sr.bg))
	}
	slice.sort(app_ms[:])
	slice.sort(ms[:])
	fmt.printf("3456 x 2234 px: app frame GPU median %.2f ms; screensaver median %.2f ms, p95 %.2f ms, max %.2f ms, %d quads\n", app_ms[len(app_ms) / 2], ms[len(ms) / 2], ms[len(ms) * 95 / 100], ms[len(ms) - 1], sr.qc)
	return 0
}
