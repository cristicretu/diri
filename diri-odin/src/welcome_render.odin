package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

// `diri-odin --render-welcome OUT`: headless PNGs of the first run, through the real app_frame.
// HOME is pointed at OUT/home, a made-up home with something from every import source, before
// anything reads it, so ~/.diri-odin and the person's own files are never touched.
//
//   intro-*.png        the intro at a few moments
//   chapter-NN-*.png   every chapter, as a first run sees it
//   look-*.png         a preset, then "Your theme" with its editor
//   after-done.png     the app right after Done (imports in, the choices applied)
//   settings-*.png     Settings after Done
//   replay-*.png       Help › Welcome to Diri on top of that
//
// DIRI_RENDER_HOME=<folder> uses that home as it is instead of the made-up one, to see what a
// first launch makes of it (scripts/rehearse_cutover.sh). Never the person's own home.

WL_RENDER_W :: f32(1280)
WL_RENDER_H :: f32(800)

@(private = "file")
WL_R :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	out:   string,
}

@(private = "file")
wl_r: WL_R

@(private = "file")
wl_r_frame :: proc(events: []Event, dt: f32) -> bool {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	return app_frame(raw_data(events), i32(len(events)), WL_RENDER_W, WL_RENDER_H, dt, wl_r.quads, wl_r.cap, &wl_r.qc, &wl_r.bg, &dark, &ime)
}

@(private = "file")
wl_r_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", wl_r.out, name)
	bg := wl_r.bg
	bg[3] = 1
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), wl_r.qc, WL_RENDER_W, WL_RENDER_H, &bg[0]) {
		fmt.eprintln("render failed:", path)
	}
}

@(private = "file")
wl_r_settle :: proc(n := 60) {
	for _ in 0 ..< n do _ = wl_r_frame(nil, 1.0 / 60)
	free_all(context.temp_allocator)
}

@(private = "file")
wl_r_shot :: proc(name_tmp: string) {
	name := strings.clone(name_tmp) // app_frame frees the temp allocator
	defer delete(name)
	_ = wl_r_frame(nil, 0.0001)
	wl_r_png(name)
	free_all(context.temp_allocator)
}

wl_render_main :: proc(out: string) -> int {
	os.make_directory(out)
	home := fmt.aprintf("%s/home", strings.trim_right(out, "/"))
	if !strings.has_prefix(home, "/") || strings.has_prefix(home, "/tmp") || strings.has_prefix(home, "/private/tmp") {
		fmt.eprintln("render-welcome: give an absolute OUT outside /tmp (history discovery skips /tmp)")
		return 2
	}
	if given := strings.trim_right(os.get_env("DIRI_RENDER_HOME", context.temp_allocator), "/"); len(given) > 0 {
		pw := posix.getpwuid(posix.getuid())
		if given[0] != '/' || pw == nil || given == strings.trim_right(string(pw.pw_dir), "/") {
			fmt.eprintln("render-welcome: DIRI_RENDER_HOME must be a scratch folder")
			return 2
		}
		home = strings.clone(given)
		os.set_env("HOME", home)
	} else {
		wl_mkdir_all(home)
		os.set_env("HOME", home)
		wl_make_fixture(home)
	}

	if !diri_os_headless_init(2.0, 1.0) {
		fmt.eprintln("render-welcome: Metal unavailable")
		return 1
	}
	wl_r.quads = diri_os_headless_quad_buf(&wl_r.cap)
	wl_r.out = out
	g_welcome_headless = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())

	// A first run: no saved state, so the welcome opens from frame 0 with the intro.
	welcome_open(&g_app, false)
	for t in ([4]f32{0.5, 1.4, 2.4, WL_INTRO_LOCK + 0.9}) {
		wl.intro_t = t
		wl_r_shot(fmt.tprintf("intro-%.1fs", t))
	}
	wl.intro_on = false
	wl_r_settle()

	for s in Wl_Section {
		wl_set_section(s)
		wl_r_settle()
		sc := wl_scene_for(s)
		wl.scene_t = WL_SCENE_LEN[sc] > 0 ? WL_SCENE_KEYS[sc][2] : 3
		wl.fade_t = 10
		wl_r_shot(fmt.tprintf("chapter-%02d-%s", int(s) + 1, WL_SECTION_NAME[s]))
	}

	// Look: a preset, then "Your theme".
	wl_set_section(.Look)
	wl_look_pick_preset(.Rose_Pine)
	wl_r_settle()
	wl_r_shot("look-preset-rose-pine")
	wl_activate(WL_ID_SWATCH_CUSTOM)
	wl_r_settle()
	wl_r_shot("look-your-theme")
	wl_look_pick_preset(.Tokyo_Night)
	wl.choices.mode = .Dark
	wl.choices.sidebar_right = true
	wl.choices.start_in = .Chat
	wl_r_settle()

	// Done: the app takes over, the imports run.
	wl_activate(WL_ID_DONE)
	wl_r_settle(90)
	wl_r_shot("after-done")

	// Settings shows the choices: General (sidebar, language, new sessions), then Appearance.
	_ = wl_r_frame({Event{kind = .Key_Down, key = .Comma, mods = MOD_CMD}}, 1.0 / 60)
	// The rows a person who has used it for a while sees: their browser, and what they always allow.
	for tool in ([]string{"mcp__plugin_slack_slack__slack_get_file_upload_url", "mcp__plugin_slack_slack__slack_read_channel", "mcp__diri-computer-use__cua_open"}) {
		append(&g_app.client.state.approval_rules, Approval_Rule{project = strings.clone("/Users/sam/code/atlas"), tool = strings.clone(tool)})
	}
	g_bext.status, g_bext.last_draw = .Connected, time.tick_now()
	g_bext.browser_len = copy(g_bext.browser_buf[:], "Helium")
	g_app.settings_tab = 0
	g_login.items[.App] = {status = .Off, busy = true} // no main loop here to bring macOS's answer
	wl_r_settle()
	wl_r_shot("settings-general")
	_ = wl_r_frame({Event{kind = .Scroll, x = WL_RENDER_W * 0.5, y = WL_RENDER_H * 0.5, dy = -900}}, 1.0 / 60)
	wl_r_settle()
	wl_r_shot("settings-general-end")
	g_app.settings_tab = 1
	wl_r_settle()
	wl_r_shot("settings-appearance")
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	wl_r_settle()

	// Help › Welcome to Diri, over the imported app.
	_ = wl_r_frame({Event{kind = .Key_Down, key = .Menu_Welcome}}, 1.0 / 60)
	wl_r_settle()
	wl_r_shot("replay-import")

	fmt.printf("rendered into %s (sessions %d, projects %d)\n", out, g_app.agent_count, g_app.group_count)
	return 0
}
