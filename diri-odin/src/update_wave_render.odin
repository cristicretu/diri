package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// `diri-odin --render-update-wave OUT [light] [1x] [reduce] [bar] [plain] [time]`: the window that
// opens after Restart (update_wave.odin), headless, through the real app_frame. HOME is OUT/home,
// with an update.json that says Restart was asked for from another build, window in front.
//   f-NNNN.png   every frame at 60 fps, from the first frame of the new window until the wave is gone
//   live.png     the app after it
//   bar          the sidebar hidden: the note is a line in the toolbar
//   plain        update.json without "wave": the launch as it was before (no wave)
//   time         GPU time per frame and memory, in a 1728 x 1117 window, no PNGs

@(private = "file")
Uwr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
uwr: Uwr

@(private = "file")
uwr_frame :: proc(dt: f32) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	g_un_clock += f64(dt)
	_ = app_frame(nil, 0, uwr.w, uwr.h, dt, uwr.quads, uwr.cap, &uwr.qc, &uwr.bg, &dark, &ime)
}

@(private = "file")
uwr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", uwr.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), uwr.qc, uwr.w, uwr.h, &uwr.bg[0]) do fmt.eprintln("render failed:", path)
}

update_wave_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-update-wave: give an absolute OUT")
		return 2
	}
	has :: proc(args: []string, s: string) -> bool {return slice.contains(args, s)}
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	// The app before quit wrote this at Restart: another build, a moment ago, the window in front.
	upd := fmt.tprintf(`{{"shown":"2.0.2","restarting":"render-old","at":%d%s}}`, diri_now_unix(), has(args, "plain") ? "" : `,"wave":true`)
	_ = os.write_entire_file(fmt.tprintf("%s/.diri-odin/update.json", home), transmute([]u8)upd)

	timing := has(args, "time")
	uwr.w, uwr.h = timing ? 1728 : 1280, timing ? 1117 : 800
	if !diri_os_headless_init(has(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-update-wave: Metal unavailable")
		return 1
	}
	uwr.quads = diri_os_headless_quad_buf(&uwr.cap)
	uwr.out = out
	g_welcome_headless, g_wave_headless = true, true
	g_uw_force_reduce = has(args, "reduce")
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = !has(args, "light")
	g_themes.builtin_auto = false
	g_app.sidebar_open = !has(args, "bar")
	updater_set_display_label(&g_app.updater, "v2.0.2")
	g_un_clock = 0
	update_note_init()

	// The daemon answers a little after the window opens.
	for i in 0 ..< 12 {
		uwr_frame(1.0 / 60)
		if !timing do uwr_png(fmt.tprintf("f-%04d", i))
	}
	g_uw_ready = true
	g_un.back_due, g_un.back_alive = false, true
	un_enter(&g_un, .Back, g_un_clock)
	if timing do return uwr_time()
	i := 12
	for ; i < 600; i += 1 {
		uwr_frame(1.0 / 60)
		uwr_png(fmt.tprintf("f-%04d", i))
		if !wave_playing() && i > 20 do break
	}
	fmt.printf("%d frames, look %v type %v, pointer back %.3f s, pictures freed %.3f s\n", i + 1, g_wave.look, g_wave.type, g_wave.clear_t, g_wave.settle_t)
	uwr_frame(1.0 / 60)
	uwr_png("live")
	return 0
}

// One run at a paced 120 Hz, as a display would ask for it.
@(private = "file")
uwr_time :: proc() -> int {
	fmt.printf("memory, empty window    %.1f MB (wave %d)\n", diri_os_footprint_mb(), diri_os_wave_bytes())
	by_part: [3][dynamic]f64
	over := 0
	for {
		t0 := time.tick_now()
		uwr_frame(1.0 / 120)
		if !wave_playing() do break
		gpu := diri_os_headless_frame_gpu_ms(uwr.qc, uwr.w, uwr.h, &uwr.bg)
		s := wave_look_style(g_wave.look, g_wave.type)
		part := g_wave.t < s.anticipation ? 0 : (g_wave.t < g_wave.settle_t ? 1 : 2)
		append(&by_part[part], gpu)
		if gpu > 1000.0 / 120 do over += 1
		if left := 1000.0 / 120 - time.duration_milliseconds(time.tick_since(t0)); left > 0 do time.sleep(time.Duration(left * f64(time.Millisecond)))
	}
	names := [3]string{"gathering", "pictures ", "colour   "}
	for &p, i in by_part {
		if len(p) == 0 do continue
		sum: f64
		for v in p do sum += v
		slice.sort(p[:])
		fmt.printf("%s %4d frames, GPU mean %.2f  median %.2f  p95 %.2f  max %.2f ms\n", names[i], len(p), sum / f64(len(p)), p[len(p) / 2], p[min(len(p) - 1, int(f64(len(p)) * 0.95))], p[len(p) - 1])
	}
	fmt.printf("frames over 8.33 ms: %d\n", over)
	for _ in 0 ..< 60 do uwr_frame(1.0 / 120)
	fmt.printf("memory, after           %.1f MB (wave %d)\n", diri_os_footprint_mb(), diri_os_wave_bytes())
	return 0
}
