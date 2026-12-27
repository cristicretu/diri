package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-update-rollback OUT [1x]`:
// Renders the quiet transactional-update rollback notice headlessly through real app_frame
// and Metal GPU into OUT:
//   rollback-dark.png          1280×800 dark, left sidebar open, rollback notice above footer
//   rollback-light.png         1280×800 light, left sidebar open, rollback notice above footer
//   rollback-dark-hidden.png   1280×800 dark, sidebar collapsed, rollback notice in toolbar
//   rollback-light-hidden.png  1280×800 light, sidebar collapsed, rollback notice in toolbar

@(private = "file")
Utx_R :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
g_utx_r: Utx_R

@(private = "file")
utx_r_frame :: proc(events: []Event = nil, dt: f32 = 1.0 / 60.0) {
	dark: bool
	ime: [4]f32
	g_un_clock += f64(dt)
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), g_utx_r.w, g_utx_r.h, dt, g_utx_r.quads, g_utx_r.cap, &g_utx_r.qc, &g_utx_r.bg, &dark, &ime)
}

@(private = "file")
utx_r_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", g_utx_r.out, name)
	bg := g_utx_r.bg
	bg[3] = 1
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), g_utx_r.qc, g_utx_r.w, g_utx_r.h, &bg[0]) {
		fmt.eprintln("render-update-rollback failed:", path)
	}
}

update_tx_render_main :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("render-update-rollback: give an absolute OUT directory")
		return 2
	}
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-update-rollback: give an absolute OUT directory")
		return 2
	}
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)

	g_utx_r.w, g_utx_r.h = 1280, 800
	if !diri_os_headless_init(slice.contains(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-update-rollback: Metal unavailable")
		return 1
	}
	g_utx_r.quads = diri_os_headless_quad_buf(&g_utx_r.cap)
	g_utx_r.out = out
	g_un_clock = 0
	g_welcome_headless, g_wave_headless = true, true
	g_ss.fake_clock = true

	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.layout_store.restored = true
	g_app.usage_today.scanned = true
	g_app.usage_today.label_len = copy(g_app.usage_today.label_buf[:], "$11.84 · 8.4M")
	g_app.sidebar_width = 244
	g_app.sidebar_side = .Left
	g_app.sidebar_side_sp = spring_init(0)
	if g_app.agent_count > 0 do g_app.active_agent = 0

	arm_rollback :: proc(dark, sb_open: bool) {
		g_app.dark_mode = dark
		g_app.theme_preset = .Neutral
		g_app.sidebar_open = sb_open
		g_app.sidebar_open_sp = spring_init(sb_open ? 1 : 0)
		g_app.sidebar_peeking = false
		g_app.peek_sp = spring_init(0)
		g_un = {}
		update_note_show_rollback(&g_un, "2.1.0", "2.0.0")
		g_un_clock = 0
		mv := [1]Event{{kind = .Mouse_Move, x = 640, y = 400}}
		utx_r_frame(mv[:], 1.0 / 60.0)
		for _ in 0 ..< 45 do utx_r_frame()
	}

	arm_rollback(true, true)
	utx_r_png("rollback-dark")

	arm_rollback(false, true)
	utx_r_png("rollback-light")

	arm_rollback(true, false)
	utx_r_png("rollback-dark-hidden")

	arm_rollback(false, false)
	utx_r_png("rollback-light-hidden")

	return 0
}
