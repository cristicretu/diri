package diri

import "base:runtime"
import "core:math"
import "core:os"
import "core:sync"
import "core:testing"

@(test)
wave_test_timeline :: proc(t: ^testing.T) {
	// The numbers the original gives for the same window, button and click (WaveController.debug).
	w, h := f32(1280), f32(800)
	k := wave_scale(w, h)
	testing.expect(t, abs(k - 1.748774877796442) < 1e-4)
	testing.expect(t, abs(wave_scale(393, 852) - 1) < 1e-6)
	testing.expect_value(t, wave_scale(200, 100), 0.6)
	testing.expect_value(t, wave_scale(6000, 4000), 2.2)
	s := wave_style(.Vertical)
	total := wave_duration(&s)
	testing.expect(t, abs(total - 3.62) < 1e-3)

	src := Rect{64 / k, 724 / k, 112 / k, 36 / k}
	focus := [2]f32{142.4 / k, 742 / k}
	at :: proc(t: f32, src: Rect, k: f32, s: ^Wave_Style, focus: [2]f32) -> Wave_Front {
		return wave_front(t, src, 1280 / k, 800 / k, s, focus)
	}
	start := at(0, src, k, &s, focus)
	testing.expect(t, !start.launched && !start.has_cleared && start.glow == 0 && start.rim == 0, "nothing shows at the start")
	testing.expect(t, !at(0.49, src, k, &s, focus).launched, "half a second of gathering")
	testing.expect(t, at(0.51, src, k, &s, focus).launched)
	clear := f32(0.38900986560800455) * total
	testing.expect(t, !at(clear - 0.002, src, k, &s, focus).has_cleared, "the front is still in the window")
	testing.expect(t, at(clear + 0.002, src, k, &s, focus).has_cleared, "the front has left")
	last := at(total, src, k, &s, focus)
	testing.expect(t, last.energy == 0 && last.glow == 0, "nothing left at the end")
}

@(test)
wave_test_lumps_and_palette :: proc(t: ^testing.T) {
	// rimLumps(1.2, 731.94, 457.463, 9.149, 0), from the original.
	got := wave_lumps(1.2, 731.94, 457.463, 9.149, 0)
	for l, i in got {
		u := f64(i) * 12.9898 + 1.3
		x := math.sin(u) * 43758.5453
		x -= math.floor(x)
		around := f64(4) * ((731.94 / 2 - 9.149) + (457.463 / 2 - 9.149) + 0.5 * math.PI * 9.149)
		v := math.sin(f64(i) * 78.233 + 4.1) * 43758.5453
		v -= math.floor(v)
		testing.expect(t, abs(f64(l[0]) - (around * (f64(i) + 0.35 * x) / 7 + 1.2 * (-22 + 44 * v))) < 0.05, "f32 constants would move every thick spot")
	}
}

@(test)
wave_test_type_follows_the_button :: proc(t: ^testing.T) {
	testing.expect_value(t, wave_type_for({64, 724, 112, 36}, 1280, 800), Wave_Type.Vertical) // Done
	testing.expect_value(t, wave_type_for({1190, 14, 66, 30}, 1280, 800), Wave_Type.Vertical) // Done, top right
	testing.expect_value(t, wave_type_for({0, 100, 60, 500}, 1280, 800), Wave_Type.Horizontal)
	testing.expect_value(t, wave_type_for({600, 380, 40, 40}, 1280, 800), Wave_Type.Center)
}

// The whole run through app_frame, as the window drives it.
@(test)
wave_test_run :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator() // app_frame's: it frees what is opened here
	saved := test_home_save()
	defer test_home_restore(saved)
	defer {
		g_wave_headless = false
		wave_finish()
		welcome_release()
	}
	home := wl_test_home("wave")
	defer { wl_remove_tree(home); delete(home) }
	wl_test_app(home)
	g_app.onboarding_completed = true
	testing.expect(t, diri_os_headless_init(1, 1), "Metal headless")

	Run :: struct {quads: [^]Quad, cap: i32, w, h: f32}
	r := Run{w = 1280, h = 800}
	r.quads = diri_os_headless_quad_buf(&r.cap)
	frame :: proc(r: ^Run, evs: []Event = nil, dt: f32 = 1.0 / 60) {
		qc: i32
		bg, ime: [4]f32
		dark: bool
		_ = app_frame(raw_data(evs), i32(len(evs)), r.w, r.h, dt, r.quads, r.cap, &qc, &bg, &dark, &ime)
		_ = diri_os_headless_frame_gpu_ms(qc, r.w, r.h, &bg)
	}
	press_done :: proc(r: ^Run, key := false, reduce := false) {
		g_wave_headless = true
		welcome_open(&g_app, true)
		wl_set_section(.More)
		for _ in 0 ..< 3 do frame(r)
		wl.reduce = reduce
		b := wl_hit_rect(WL_ID_CONTINUE)
		if key {
			frame(r, {Event{kind = .Key_Down, key = .Enter}})
			return
		}
		x, y := b.x + 20, b.y + 10
		frame(r, {Event{kind = .Mouse_Move, x = x, y = y}})
		frame(r, {Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}})
		frame(r, {Event{kind = .Mouse_Up, x = x, y = y}})
	}

	// To the end: pictures while it needs them, nothing after.
	press_done(&r)
	testing.expect(t, wave_playing() && !g_app.onboarding.active)
	testing.expect(t, g_wave.has_focus && abs(g_wave.focus.x - (g_wave.src.x + 20)) < 0.01, "leans to the click")
	testing.expect(t, diri_os_wave_bytes() > 0)
	frame(&r)
	testing.expect_value(t, g_wave.t, 0)
	testing.expect(t, wave_covers())

	// Meanwhile a click waits and a letter doesn't.
	sidebar := g_app.sidebar_open
	frame(&r, {Event{kind = .Mouse_Move, x = 500, y = 300}, Event{kind = .Mouse_Down, x = 500, y = 300, key = Key_Code(1)}, Event{kind = .Mouse_Up, x = 500, y = 300}})
	testing.expect(t, g_app.mouse_x < 0, "the pointer is not in the app yet")
	frame(&r, {Event{kind = .Key_Down, key = .B, mods = MOD_CMD}})
	testing.expect(t, g_app.sidebar_open != sidebar, "keys reach the app behind the wave")

	for g_wave.t < g_wave.clear_t do frame(&r)
	testing.expect_value(t, g_app.mouse_x, 500)
	for wave_covers() do frame(&r)
	frame(&r)
	testing.expect(t, wave_playing(), "the edge colour goes on")
	// What stays is the 1x1 placeholder texture and the pipelines: a few hundred bytes on Apple
	// GPUs, a 16 KiB page on the paravirtual GPU of a macOS VM. A picture is 4 MB at this size.
	testing.expect(t, diri_os_wave_bytes() <= 64 * 1024, "without the pictures")
	n := 0
	for wave_playing() && n < 400 {
		frame(&r)
		n += 1
	}
	testing.expect(t, n < 400 && !g_wave.prepared, "it ends")
	testing.expect_value(t, diri_os_wave_bytes(), 0)

	// From the keyboard: no click to lean to. A resize ends it.
	press_done(&r, key = true)
	testing.expect(t, wave_playing() && !g_wave.has_focus)
	for _ in 0 ..< 40 do frame(&r)
	testing.expect(t, wave_playing())
	r.w, r.h = 1000, 700
	frame(&r)
	testing.expect(t, !wave_playing())
	testing.expect_value(t, diri_os_wave_bytes(), 0)

	// Nor can it outlive the pictures' scale or the window: the platform lost them.
	press_done(&r)
	for _ in 0 ..< 10 do frame(&r)
	diri_os_wave_drop()
	frame(&r)
	testing.expect(t, !wave_playing() && diri_os_wave_bytes() == 0)

	// The welcome opened again over a wave.
	press_done(&r)
	for _ in 0 ..< 10 do frame(&r)
	welcome_open(&g_app, true)
	testing.expect(t, !wave_playing() && diri_os_wave_bytes() == 0)

	// Closed, not finished: no wave.
	frame(&r)
	welcome_close(&g_app)
	frame(&r)
	testing.expect(t, !wave_playing())

	// Reduce Motion: a fade, over in a third of a second.
	press_done(&r, reduce = true)
	frame(&r)
	testing.expect_value(t, g_wave.phase, Wave_Phase.Fade)
	n = 0
	for wave_playing() && n < 100 {
		frame(&r)
		n += 1
	}
	testing.expect(t, n >= 17 && n <= 20, "0.3 s")
	testing.expect_value(t, diri_os_wave_bytes(), 0)
}
