package diri

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// `diri-odin --render-whats-new OUT ASSETS [light] [bar]`: What's New, headless, through the real
// app_frame, in a made-up home at OUT/home. ASSETS holds releases.json (GitHub's answer, as in
// src/testdata/whats_new_releases.json) and the pictures it names, each under the last part of its
// URL; nothing is fetched.
//   note.png          "Updated to v2.0.4" after an update
//   open-NN.png       the click on it, and the sheet opening, a frame at 60 fps
//   sheet.png         the sheet at 2.0.4
//   gif-NN.png        the same, ten frames a second for three seconds: the GIF playing
//   scrolled.png      further down, the second picture and 2.0.3
//   reduce.png        Reduce Motion: the GIF holds its first frame
//   offline.png       nothing kept and no network
//   bar               the sidebar hidden: "Updated" is a line in the toolbar

@(private = "file")
Wnr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
wnr: Wnr

@(private = "file")
wnr_frame :: proc(events: []Event = nil, dt: f32 = 1.0 / 60) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	g_un_clock += f64(dt)
	g_wn_clock += f64(dt)
	_ = app_frame(raw_data(events), i32(len(events)), wnr.w, wnr.h, dt, wnr.quads, wnr.cap, &wnr.qc, &wnr.bg, &dark, &ime)
}

@(private = "file")
wnr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", wnr.out, name)
	bg := wnr.bg
	bg[3] = 1
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), wnr.qc, wnr.w, wnr.h, &bg[0]) do fmt.eprintln("render failed:", path)
}

@(private = "file")
wnr_run :: proc(n: int) {for _ in 0 ..< n do wnr_frame()}

@(private = "file")
wnr_assets: string

@(private = "file")
wnr_get :: proc(url: string) -> (string, bool) {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s", wnr_assets, filepath.base(url)), context.allocator)
	if err != nil do return "", false
	return string(data), true
}

whats_new_render_main :: proc(args: []string) -> int {
	if len(args) < 2 {
		fmt.eprintln("render-whats-new: OUT ASSETS [light] [bar]")
		return 2
	}
	out := strings.trim_right(args[0], "/")
	wnr_assets = strings.trim_right(args[1], "/")
	if !strings.has_prefix(out, "/") || !strings.has_prefix(wnr_assets, "/") {
		fmt.eprintln("render-whats-new: give absolute paths")
		return 2
	}
	has :: proc(args: []string, s: string) -> bool {return slice.contains(args, s)}
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)

	// What a fetch would have kept.
	api, err := os.read_entire_file_from_path(fmt.tprintf("%s/releases.json", wnr_assets), context.allocator)
	if err != nil {
		fmt.eprintln("render-whats-new: no releases.json in", wnr_assets)
		return 2
	}
	rels, ok := wn_parse_api(api)
	if !ok || len(rels) == 0 do return 2
	dir := wn_dir()
	_ = wn_cache_write(dir, diri_now_unix(), rels[:])
	imgs := wn_sync_images(dir, wn_image_urls(rels[:])[:], wnr_get, context.allocator)
	fmt.printf("%d releases, %d pictures kept\n", len(rels), len(imgs))

	wnr.w, wnr.h = 1280, 800
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-whats-new: Metal unavailable")
		return 1
	}
	wnr.quads = diri_os_headless_quad_buf(&wnr.cap)
	wnr.out = out
	g_welcome_headless = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.layout_store.restored = true
	g_app.dark_mode = !has(args, "light")
	g_themes.builtin_auto = false
	g_app.sidebar_open = !has(args, "bar")
	g_app.sidebar_open_sp = spring_init(g_app.sidebar_open ? 1 : 0)
	updater_set_display_label(&g_app.updater, "v2.0.4")
	g_app.updater.current_version_len = copy(g_app.updater.current_version_buf[:], "2.0.4")
	g_un_clock, g_wn_clock = 0, 0
	g_wn_no_fetch = true // nothing reaches the network

	// The app after an update: "Updated to v2.0.4".
	wnr_frame({Event{kind = .Mouse_Move, x = wnr.w * 0.6, y = wnr.h * 0.5}})
	wnr_run(20)
	g_un.back_alive = true
	un_enter(&g_un, .Back, g_un_clock)
	wnr_run(50)
	wnr_png("note")

	// Pointer onto it, click: the sheet opens at 2.0.4.
	r := g_un.back_r
	cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
	steps := 12
	for k in 1 ..= steps {
		t := f32(k) / f32(steps)
		wnr_frame({Event{kind = .Mouse_Move, x = wnr.w * 0.6 + (cx - wnr.w * 0.6) * t, y = wnr.h * 0.5 + (cy - wnr.h * 0.5) * t}})
		wnr_png(fmt.tprintf("open-%02d", k - 1))
	}
	wnr_frame({Event{kind = .Mouse_Down, x = cx, y = cy}})
	wnr_png(fmt.tprintf("open-%02d", steps))
	wnr_frame({Event{kind = .Mouse_Up, x = cx, y = cy}})
	for k in 0 ..< 18 {
		wnr_png(fmt.tprintf("open-%02d", steps + 1 + k))
		wnr_frame()
	}
	if !whats_new_is_open() do fmt.eprintln("render-whats-new: the click didn't open What's New")
	wnr_frame({Event{kind = .Mouse_Move, x = wnr.w - 30, y = wnr.h - 30}})
	wnr_run(10)
	wnr_png("sheet")
	for k in 0 ..< 30 {
		wnr_run(6)
		wnr_png(fmt.tprintf("gif-%02d", k))
	}

	// Down the column with the keyboard.
	for _ in 0 ..< 10 do wnr_frame({Event{kind = .Key_Down, key = .Down}})
	wnr_run(4)
	wnr_png("scrolled")
	for _ in 0 ..< 3 do wnr_frame({Event{kind = .Key_Down, key = .Page_Down}})
	wnr_run(4)
	wnr_png("scrolled-more")
	wnr_frame({Event{kind = .Key_Down, key = .Escape}})
	wnr_run(4)
	if whats_new_is_open() do fmt.eprintln("render-whats-new: Esc didn't close it")
	wnr_png("closed")

	// Reduce Motion: the GIF stays on its first frame.
	whats_new_open(&g_app, "2.0.4")
	g_wn.reduce = true
	g_wn.scale = spring_init(1)
	wnr_run(90)
	wnr_png("reduce")
	whats_new_close()

	// Nothing kept, nothing reachable.
	g_wn.releases = nil
	g_wn.images = nil
	g_wn.failed = true
	whats_new_open(&g_app, "2.0.4")
	g_wn.releases = nil
	g_wn.failed, g_wn.busy, g_wn.tried = true, false, true
	wnr_run(20)
	wnr_png("offline")
	return 0
}
