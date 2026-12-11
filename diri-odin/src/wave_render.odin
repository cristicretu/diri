package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// `diri-odin --render-wave OUT [light] [1x] [video] [top] [clear] [seams] [time]`: the closing wave, headless,
// through the real app_frame: Done is clicked, then PNGs at set points of the run. HOME is OUT/home.
//   wave-NN.png      NN = percent of the run (reference frames use the same points)
//   live.png         the app without the wave, for comparing the end
//   seams            the frames on either side of every hand-over
//   video            every frame at 60 fps instead (f-0001.png …)
//   time             GPU time per frame and memory, in a 1728 x 1117 window, no PNGs

@(private = "file")
Wr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
wr: Wr

@(private = "file")
wr_frame :: proc(events: []Event, dt: f32) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), wr.w, wr.h, dt, wr.quads, wr.cap, &wr.qc, &wr.bg, &dark, &ime)
}

@(private = "file")
wr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", wr.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), wr.qc, wr.w, wr.h, &wr.bg[0]) do fmt.eprintln("render failed:", path)
}

// Opens the welcome on its last chapter and clicks Done at 70% of the button's width. The frame it
// was clicked in is built but not drawn yet.
@(private = "file")
wr_click_done :: proc(top: bool) {
	wave_dev_last_chapter(&g_app)
	if top do wl_set_section(.Remote)
	for _ in 0 ..< 90 do wr_frame(nil, 1.0 / 60)
	r := wl_hit_rect(top ? WL_ID_DONE : WL_ID_CONTINUE)
	x, y := r.x + r.w * 0.7, r.y + r.h * 0.5
	wr_frame({Event{kind = .Mouse_Move, x = x, y = y}}, 1.0 / 60)
	_ = diri_os_headless_frame_gpu_ms(wr.qc, wr.w, wr.h, &wr.bg)
	wr_frame({Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}}, 1.0 / 60)
	wr_frame({Event{kind = .Mouse_Up, x = x, y = y}}, 1.0 / 60)
}

wave_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-wave: give an absolute OUT")
		return 2
	}
	has :: proc(args: []string, s: string) -> bool { return slice.contains(args, s) }
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	timing := has(args, "time")
	wr.w, wr.h = timing ? 1728 : 1280, timing ? 1117 : 800
	if !diri_os_headless_init(has(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-wave: Metal unavailable")
		return 1
	}
	wr.quads = diri_os_headless_quad_buf(&wr.cap)
	wr.out = out
	g_welcome_headless, g_wave_headless = true, true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = !has(args, "light")
	g_themes.builtin_auto = false
	if has(args, "clear") { // a translucent theme, with the window's real alpha in the PNGs
		diri_os_headless_keep_alpha(true)
		seed := theme_preset_seed(int(g_app.theme_preset), g_app.dark_mode ? .Dark : .Light)
		wl_look_slider_defaults(&seed)
		seed.clear = 0.8
		g_themes.selected = themes_upsert(&g_themes, -1, "Clear", seed, true)
		themes_bump()
	}
	for _ in 0 ..< 30 do wr_frame(nil, 1.0 / 60)

	fmt.printf("window alpha %.2f, theme %d\n", wr.bg[3], g_themes.selected)
	if timing do return wr_time()

	wr_click_done(has(args, "top"))
	if has(args, "video") {
		wr_png("f-0000")
		for i in 1 ..< 400 {
			wr_frame(nil, 1.0 / 60)
			wr_png(fmt.tprintf("f-%04d", i))
			if !wave_playing() do break
		}
		return 0
	}
	wr_png("wave-00")
	wr_frame(nil, 0)
	g_wave.held = true
	s := wave_style(g_wave.type)
	total := wave_duration(&s)
	fmt.printf("type %v, total %.3f s, pointer back %.3f s, pictures freed %.3f s\n", g_wave.type, total, g_wave.clear_t, g_wave.settle_t)
	fmt.printf(`{{"type":"%s","src":[%f,%f,%f,%f],"focus":[%f,%f],"w":%f,"h":%f,"corner":%f}}`+"\n", strings.to_lower(fmt.tprint(g_wave.type), context.temp_allocator), g_wave.src.x, g_wave.src.y, g_wave.src.w, g_wave.src.h, g_wave.focus.x, g_wave.focus.y, wr.w, wr.h, diri_os_window_corner())
	if has(args, "seams") { // the frames on either side of every hand-over; each pair should match
		for at in ([]struct {name: string, t: f32}{{"seam-first", 0}, {"seam-freed-a", g_wave.settle_t - 1e-4}, {"seam-freed-b", g_wave.settle_t + 1e-4}, {"seam-last", total - 1e-4}}) {
			g_wave.t = at.t
			wr_frame(nil, 0)
			wr_png(at.name)
		}
		wave_finish()
		wr_frame(nil, 0)
		wr_png("seam-live")
		return 0
	}
	for pct in ([]f32{5, 10, 15, 20, 25, 30, 35, 40, 45, 50, 60, 70, 80, 90}) {
		g_wave.t = total * pct / 100
		wr_frame(nil, 1.0 / 60)
		wr_png(fmt.tprintf("wave-%02d", int(pct)))
	}
	wave_finish()
	wr_frame(nil, 1.0 / 60)
	wr_png("live")
	return 0
}

// One run at a paced 120 Hz, as a display would ask for it.
@(private = "file")
wr_time :: proc() -> int {
	plain: [dynamic]f64
	for _ in 0 ..< 60 {
		wr_frame(nil, 1.0 / 120)
		append(&plain, diri_os_headless_frame_gpu_ms(wr.qc, wr.w, wr.h, &wr.bg))
		time.sleep(6 * time.Millisecond)
	}
	slice.sort(plain[:])
	fmt.printf("window 3456 x 2234, app frame GPU median %.2f ms\n", plain[len(plain) / 2])
	fmt.printf("memory before           %.1f MB (wave %d)\n", diri_os_footprint_mb(), diri_os_wave_bytes())
	wr_click_done(false)
	fmt.printf("memory, Done pressed    %.1f MB\n", diri_os_footprint_mb())
	_ = diri_os_headless_frame_gpu_ms(wr.qc, wr.w, wr.h, &wr.bg)
	fmt.printf("memory, wave starting   %.1f MB (wave textures %.1f MB)\n", diri_os_footprint_mb(), f64(diri_os_wave_bytes()) / 1048576)
	by_part: [3][dynamic]f64
	over := 0
	freed := false
	for {
		t0 := time.tick_now()
		wr_frame(nil, 1.0 / 120)
		if !wave_playing() do break
		gpu := diri_os_headless_frame_gpu_ms(wr.qc, wr.w, wr.h, &wr.bg)
		part := g_wave.t < 0.5 ? 0 : (g_wave.t < g_wave.settle_t ? 1 : 2)
		append(&by_part[part], gpu)
		if gpu > 1000.0 / 120 do over += 1
		if part == 2 && !freed {
			freed = true
			fmt.printf("memory, pictures freed  %.1f MB (wave textures %.1f MB)\n", diri_os_footprint_mb(), f64(diri_os_wave_bytes()) / 1048576)
		}
		if left := 1000.0 / 120 - time.duration_milliseconds(time.tick_since(t0)); left > 0 do time.sleep(time.Duration(left * f64(time.Millisecond)))
	}
	names := [3]string{"gathering", "pictures ", "colour   "}
	for &p, i in by_part {
		if len(p) == 0 do continue
		sum: f64
		for v in p do sum += v
		slice.sort(p[:])
		fmt.printf("%s %4d frames, GPU mean %.2f  median %.2f  p95 %.2f  max %.2f ms\n", names[i], len(p), sum / f64(len(p)), p[len(p) / 2], p[min(len(p) - 1, int(math.ceil(f64(len(p)) * 0.95)))], p[len(p) - 1])
	}
	fmt.printf("frames over 8.33 ms: %d\n", over)
	for _ in 0 ..< 120 {
		wr_frame(nil, 1.0 / 120)
		_ = diri_os_headless_frame_gpu_ms(wr.qc, wr.w, wr.h, &wr.bg)
		time.sleep(8 * time.Millisecond)
	}
	fmt.printf("memory, 1 s after       %.1f MB (wave %d)\n", diri_os_footprint_mb(), diri_os_wave_bytes())
	return 0
}
