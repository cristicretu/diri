package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/posix"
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

@(private = "file")
wl_r_phone :: proc(state: string) {
	v, _ := json.parse(transmute([]u8)state, allocator = context.temp_allocator)
	phone_settings_event("phone_state", v.(json.Object))
}

// The chats from T3 Code, brought over by a daemon that is only its state, and one of them while T3
// Code's agent is at work on it.
@(private = "file")
wl_r_t3 :: proc(home: string) {
	if g_app.onboarding.active do welcome_close(&g_app)
	d: Daemon
	d.listen_fd = -1
	d.state_path = fmt.aprintf("%s/t3/state.json", wl_r.out)
	wl_mkdir_all(fmt.tprintf("%s/t3", wl_r.out))
	store_state_init(&d.state)
	if !t3_import_begin(&d, fmt.aprintf("%s/.t3", home), home) do return
	for d.t3.job != nil do t3_tick(&d)
	st := &g_app.client.state
	clear(&st.groups)
	clear(&st.threads)
	for g in d.state.groups do append(&st.groups, g)
	for th in d.state.threads do append(&st.threads, th)
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.sidebar_open = true
	at := store_find_thread(st, t3_tid("webhooks"))
	if at < 0 do return
	for i in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[i]) == st.threads[at].id do select_agent(&g_app, i)
	wl_r_settle()
	wl_r_shot("t3-chat")
	st.threads[at].elsewhere = true
	append(&st.threads[at].messages, Store_Message{from_user = true, text = strings.clone("Log each retry too")})
	sync_app_from_daemon(&g_app)
	wl_r_settle()
	wl_r_shot("t3-working")
	append(&st.threads[at].queued, Queued_Message{id = strings.clone("q-1"), prompt = strings.clone("Then open a pull request"), model_id = strings.clone(st.threads[at].model_id)})
	sync_app_from_daemon(&g_app)
	for l in Locale do for dark in ([]bool{true, false}) {
		g_app.locale, g_app.dark_mode = l, dark
		themes_bump()
		wl_r_settle(20)
		wl_r_shot(fmt.tprintf("t3-waits-%v-%s", l, dark ? "dark" : "light"))
	}
	g_app.locale, g_app.dark_mode = .EN, true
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
	// The arrival (welcome_arrive.odin): the ribbon goes to the box as the rows show, frame by frame.
	wl.intro_t = ARRIVE_AT - 1.0 / 60
	for i := 0; i < 400 && (g_app.onboarding.active || g_arrive.on); i += 1 {
		_ = wl_r_frame(nil, 1.0 / 60)
		free_all(context.temp_allocator)
		if g_arrive.on && g_arrive.flying && i % 4 == 0 do wl_r_png(fmt.tprintf("arrive-%03d", int(g_arrive.t * 1000)))
		else if g_arrive.on && !g_arrive.flying && i % 8 == 0 do wl_r_png(fmt.tprintf("arrive-hold-%02d", i))
	}
	wl_r_settle(30)
	wl_r_shot("after-done")

	// The first line: a source pointed at, taken back, brought again; a theme pointed at.
	fl_shot :: proc(kind: First_Line_Hit, v: int, name: string, click := false) {
		for k in 0 ..< g_first.hit_n {
			if g_first.hit_k[k] != kind || g_first.hit_v[k] != v do continue
			r := g_first.hit_r[k]
			_ = wl_r_frame({Event{kind = .Mouse_Move, x = r.x + r.w * 0.5, y = r.y + r.h * 0.5}}, 1.0 / 60)
			if click {
				_ = wl_r_frame({Event{kind = .Mouse_Down, x = r.x + r.w * 0.5, y = r.y + r.h * 0.5}, Event{kind = .Mouse_Up, x = r.x + r.w * 0.5, y = r.y + r.h * 0.5}}, 1.0 / 60)
			}
			wl_r_settle(20)
			wl_r_shot(name)
			return
		}
		fmt.eprintln("render-welcome: no", kind, v, "in the first line")
	}
	fl_shot(.Source, int(Wl_Source.Herdr), "line-point-source")
	fl_shot(.Source, int(Wl_Source.T3), "line-point-t3")
	fl_shot(.Source, int(Wl_Source.Herdr), "line-source-off", click = true)
	fl_shot(.Source, int(Wl_Source.Herdr), "line-source-on", click = true)
	fl_shot(.Theme, int(Theme_Preset.Rose_Pine), "line-point-theme")
	_ = wl_r_frame({Event{kind = .Mouse_Move, x = 10, y = 400}}, 1.0 / 60)
	wl_r_settle(20)
	g_wl_bk.phase = .Preview
	g_wl_bk.manifest = Backup_Manifest{version = BACKUP_VERSION, source_home = "/Users/alice", chat_count = 14, term_count = 6, note_count = 3}
	g_wl_bk.to_home = strings.clone("/Users/bob")
	g_wl_bk.reloc = true
	wl_r_settle(10)
	wl_r_shot("line-backup-preview")
	g_wl_bk = {}
	g_app.dark_mode = false
	themes_bump()
	wl_r_settle(10)
	wl_r_shot("line-light")
	g_app.dark_mode = true
	themes_bump()
	wl_r_settle(10)

	// Settings shows the choices: General (sidebar, language, new sessions), then Appearance.
	_ = wl_r_frame({Event{kind = .Key_Down, key = .Comma, mods = MOD_CMD}}, 1.0 / 60)
	// What a person who has used it for a while always allows.
	for tool in ([]string{"mcp__plugin_slack_slack__slack_get_file_upload_url", "mcp__plugin_slack_slack__slack_read_channel", "mcp__diri-computer-use__cua_open"}) {
		append(&g_app.client.state.approval_rules, Approval_Rule{project = strings.clone("/Users/sam/code/atlas"), tool = strings.clone(tool)})
	}
	wtc_view_fixture(WTC_RENDER_FIXTURE) // worktree_cleanup_ui.odin
	g_app.settings_tab = .General
	g_login.items[.App] = {status = .Off, busy = true} // no main loop here to bring macOS's answer
	wl_r_settle()
	wl_r_shot("settings-general")
	_ = wl_r_frame({Event{kind = .Scroll, x = WL_RENDER_W * 0.5, y = WL_RENDER_H * 0.5, dy = -900}}, 1.0 / 60)
	wl_r_settle()
	wl_r_shot("settings-general-end")
	settings_open_sub(&g_app, .Always_Allowed) // settings_simple.odin
	wl_r_settle()
	wl_r_shot("settings-always-allowed")
	settings_open_sub(&g_app, .Worktrees)
	wl_r_settle()
	wl_r_shot("settings-worktree-cleanup")
	if kr := wtc_view_keep_rect(); kr.w > 0 {
		_ = wtc_settings_click(&g_app, kr.x + 4, kr.y + 4)
		wl_r_shot("settings-worktree-cleanup-menu")
		_ = wtc_settings_click(&g_app, 1, 1)
	}
	settings_open_sub(&g_app, .None)
	g_app.settings_tab = .Appearance
	wl_r_settle()
	wl_r_shot("settings-appearance")
	// Computer use: one permission still off, then everything set up. No real checks here.
	g_app.settings_tab = .Computer_Use
	g_app.computer_use.status = .Ready
	g_cua_set.looking, g_bext.in_flight = true, true
	g_cua_set.ax, g_cua_set.sr, g_bext.status = .Granted, .Denied, .Not_Set_Up
	wl_r_settle()
	wl_r_shot("settings-computer-use")
	g_cua_set.sr, g_bext.status = .Granted, .Connected
	g_bext.browser_len = copy(g_bext.browser_buf[:], "Helium")
	wl_r_settle()
	wl_r_shot("settings-computer-use-ready")
	for sk, i in ([][3]string{{"Weather", "check_city", "verified"}, {"Weather", "set_units", "broken"}, {"Linear", "file_an_issue", "verified"}, {"Linear", "close_cycle", "unverified"}}) {
		append(&g_cua_skills_ui.items, Cua_Skill_Item{bundle_id = strings.clone(sk[0]), app_name = strings.clone(sk[0]), name = strings.clone(sk[1]), goal = strings.clone("Look up a city"), status = strings.clone(sk[2]), version = i + 1})
	}
	g_cua_skills_ui.has_scanned = true
	g_cua_skills_ui.last_scan = time.tick_now()
	_ = wl_r_frame(nil, 1.0 / 60)
	wl_r_shot("settings-computer-use-learned")
	// Phone access: off, the app's code, then a made-up pairing code.
	g_app.settings_tab = .Phone
	wl_r_phone(`{"enabled":false,"state":"off","link":""}`)
	wl_r_settle()
	wl_r_shot("settings-phone-off")
	_ = phone_settings_click(&g_app, g_phone_set.app_r.x + 4, g_phone_set.app_r.y + 4)
	wl_r_settle()
	wl_r_shot("settings-phone-app")
	_ = phone_settings_click(&g_app, g_phone_set.app_r.x + 4, g_phone_set.app_r.y + 4)
	wl_r_phone(`{"enabled":true,"state":"on","link":"http://100.64.0.1:8791/?token=made-up-for-a-screenshot"}`)
	wl_r_settle()
	wl_r_shot("settings-phone-on")
	wl_r_phone(`{"enabled":true,"state":"no_tailscale","link":""}`)
	g_phone_set.has_app = false
	wl_r_settle()
	wl_r_shot("settings-phone-no-tailscale")
	_ = phone_settings_click(&g_app, g_phone_set.custom_r.x + 4, g_phone_set.custom_r.y + 4)
	wl_r_settle()
	wl_r_shot("settings-phone-custom-empty")
	_ = field_append_text(&g_phone_addr_field, "127.0.0.1")
	wl_r_settle()
	wl_r_shot("settings-phone-custom-typed")
	_ = phone_settings_click(&g_app, g_phone_set.save_r.x + 4, g_phone_set.save_r.y + 4)
	wl_r_settle()
	wl_r_shot("settings-phone-custom-bad")
	wl_r_phone(`{"enabled":true,"state":"on","address":"100.64.0.1:7380","link":"http://100.64.0.1:7380/?token=made-up-for-a-screenshot"}`)
	g_phone_set.addr_focus, g_phone_set.addr_bad = false, false
	field_clear(&g_phone_addr_field)
	_ = field_append_text(&g_phone_addr_field, "100.64.0.1:7380")
	for l in Locale {
		g_app.locale = l
		wl_r_settle()
		wl_r_shot(fmt.tprintf("settings-phone-custom-on-%v", l))
	}
	for l in ([]Locale{.ES, .ZH, .JA, .KO}) {
		g_app.locale = l
		g_app.settings_tab = .Computer_Use
		g_cua_set.sr, g_bext.status = .Denied, .Not_Set_Up
		wl_r_settle()
		wl_r_shot(fmt.tprintf("settings-computer-use-%v", l))
		g_app.settings_tab = .Phone
		g_phone_set.show_app = true
		wl_r_settle()
		wl_r_shot(fmt.tprintf("settings-phone-app-%v", l))
	}
	// About in the build that replaced Diri 1.0 (go_back.odin), in each language, light and dark.
	go_back_init(wl_r.out, wl_r.out)
	g_app.settings_tab = .General
	g_app.settings_scroll.offset = 1e6 // the bottom of General
	for l in Locale do for dark in ([]bool{true, false}) {
		g_app.locale, g_app.dark_mode = l, dark
		for p in ([]Go_Back_Phase{.Idle, .Ask, .Offline}) {
			g_go_back.phase = p
			wl_r_settle()
			wl_r_shot(fmt.tprintf("settings-go-back-%v-%v-%s", p, l, dark ? "dark" : "light"))
		}
	}
	g_go_back = {checked = true}
	g_app.locale = .EN
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	wl_r_settle()

	// Help › Welcome to Diri, over the imported app.
	_ = wl_r_frame({Event{kind = .Key_Down, key = .Menu_Welcome}}, 1.0 / 60)
	wl_r_settle()
	wl_r_shot("replay-import")
	if len(os.get_env("DIRI_RENDER_HOME", context.temp_allocator)) == 0 do wl_r_t3(home)

	fmt.printf("rendered into %s (sessions %d, projects %d)\n", out, g_app.agent_count, g_app.group_count)
	return 0
}

// `diri-odin --render-cua-onboarding OUT`: headless PNGs of the Computer Use onboarding flow,
// Move-to-Applications prompt, updated Settings › Computer use, and Welcome › Computer use
// in both Dark and Light themes.
cua_ob_render_main :: proc(out: string) -> int {
	os.make_directory(out)
	home := fmt.aprintf("%s/home", strings.trim_right(out, "/"))
	if !strings.has_prefix(home, "/") || strings.has_prefix(home, "/tmp") || strings.has_prefix(home, "/private/tmp") {
		fmt.eprintln("render-cua-onboarding: give an absolute OUT outside /tmp")
		return 2
	}
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wl_make_fixture(home)

	if !diri_os_headless_init(2.0, 1.0) {
		fmt.eprintln("render-cua-onboarding: Metal unavailable")
		return 1
	}
	wl_r.quads = diri_os_headless_quad_buf(&wl_r.cap)
	wl_r.out = out
	g_welcome_headless = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	g_app.onboarding_completed = true
	g_app.onboarding.active = false
	g_app.computer_use.status = .Ready
	g_app.locale = .EN

	for dark in ([2]bool{true, false}) {
		tag := dark ? "dark" : "light"
		g_app.dark_mode = dark
		g_themes.builtin_auto = false
		g_themes.selected = -1

		// 1. Move to Applications
		g_cua_ob = {sim = true, bundle_loc = .Downloads}
		cua_onboarding_open(&g_app, .Move_Only, WL_RENDER_W, WL_RENDER_H)
		wl_r_settle(20)
		wl_r_shot(fmt.tprintf("01-move-%s", tag))

		// 2. Intro & Scope choice (Browser + Mac apps)
		g_cua_ob.bundle_loc = .Ok
		cua_onboarding_open(&g_app, .Full, WL_RENDER_W, WL_RENDER_H)
		wl_r_settle(20)
		wl_r_shot(fmt.tprintf("02-intro-%s", tag))

		// 3. Browser setup (Safari default + Chrome & Arc installed, unpacked flow)
		g_bext = {}
		bext_apply_status(&g_bext, `{"connected":false,"set_up":true,"preferred":"Google Chrome","default_browser":"Safari","ext_url":"chrome://extensions","browsers":["Google Chrome","Arc","Brave"]}`)
		g_cua_ob.step = .Browser
		g_cua_ob.browser_opened = false
		cua_ob_set_selected_browser(&g_cua_ob, "Google Chrome")
		wl_r_settle(20)
		wl_r_shot(fmt.tprintf("03-browser-chrome-%s", tag))

		// 4. Browser setup — Safari-only fallback (no Chromium browser installed)
		g_bext = {}
		bext_apply_status(&g_bext, `{"connected":false,"set_up":false,"preferred":"","default_browser":"Safari","browsers":[]}`)
		g_cua_ob.selected_browser_n = 0
		g_cua_ob.step = .Browser
		wl_r_settle(20)
		wl_r_shot(fmt.tprintf("04-browser-safari-only-%s", tag))

		// 5. Mac apps — Accessibility (1 of 2)
		g_cua_ob.want_browser = true
		g_cua_ob.want_desktop = true
		g_cua_ob.ax = .Denied
		g_cua_ob.sr = .Denied
		g_cua_ob.step = .Accessibility
		g_cua_ob.ax_opened = true
		wl_r_settle(20)
		wl_r_shot(fmt.tprintf("05-accessibility-%s", tag))

		// 6. Mac apps — Screen Recording (2 of 2, Quit & Reopen reassurance)
		g_cua_ob.ax = .Granted
		g_cua_ob.sr = .Denied
		g_cua_ob.step = .Screen_Recording
		g_cua_ob.sr_opened = false
		wl_r_settle(20)
		wl_r_shot(fmt.tprintf("06-screen-recording-%s", tag))

		// 7. Ready screen
		g_bext = {}
		bext_apply_status(&g_bext, `{"connected":true,"set_up":true,"browser":"Google Chrome","preferred":"Google Chrome"}`)
		g_cua_ob.ax = .Granted
		g_cua_ob.sr = .Granted
		g_cua_ob.step = .Ready
		wl_r_settle(20)
		wl_r_shot(fmt.tprintf("07-ready-%s", tag))

		// 8. Updated Settings › Computer use (Browser first + Guided setup)
		cua_onboarding_close(&g_app)
		g_bext = {}
		bext_apply_status(&g_bext, `{"connected":false,"set_up":false,"preferred":"Google Chrome"}`)
		g_cua_set.ax = .Denied
		g_cua_set.sr = .Denied
		g_cua_set.looking = true // prevent background spawn during headless capture
		_ = wl_r_frame({Event{kind = .Key_Down, key = .Comma, mods = MOD_CMD}}, 1.0 / 60)
		g_app.settings_tab = .Computer_Use
		wl_r_settle(20)
		wl_r_shot(fmt.tprintf("08-settings-cua-%s", tag))
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		wl_r_settle(10)

		// 9. Voice permission denied capsule (concise + inline Settings button)
		g_cvoice.sim = true
		dict_begin(&g_cvoice.dict, "")
		dict_fail(&g_cvoice.dict, "Microphone is off")
		g_cvoice.dict.denied_perm = 2
		g_cvoice.swap = 1
		wl_r_settle(10)
		wl_r_shot(fmt.tprintf("09-voice-denied-%s", tag))

		// 10. Voice first-time framing pill (before macOS asks for Mic + Speech)
		dict_begin(&g_cvoice.dict, "")
		g_cvoice.dict.phase = .Confirm_Perm
		g_cvoice.swap = 1
		wl_r_settle(10)
		wl_r_shot(fmt.tprintf("10-voice-confirm-%s", tag))
		dict_settle(&g_cvoice.dict)
		g_cvoice.swap = 0
		g_cvoice.sim = false
	}

	fmt.printf("rendered cua onboarding shots into %s\n", out)
	return 0
}

// `diri-odin --render-backup-flow OUT`: headless PNGs of the full Mac-to-Mac transfer flow
// across Welcome onboarding and Settings › General › Transfer & backup (dark & light).
backup_flow_render_main :: proc(out: string) -> int {
	os.make_directory(out)
	home := fmt.aprintf("%s/home", strings.trim_right(out, "/"))
	if !strings.has_prefix(home, "/") || strings.has_prefix(home, "/tmp") || strings.has_prefix(home, "/private/tmp") {
		fmt.eprintln("render-backup-flow: give an absolute OUT outside /tmp")
		return 2
	}
	wl_mkdir_all(home)
	os.set_env("HOME", home)

	if !diri_os_headless_init(2.0, 1.0) {
		fmt.eprintln("render-backup-flow: Metal unavailable")
		return 1
	}
	wl_r.quads = diri_os_headless_quad_buf(&wl_r.cap)
	wl_r.out = out
	g_welcome_headless = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	g_app.locale = .EN
	g_app.dark_mode = true
	g_themes.builtin_auto = false
	g_themes.selected = -1

	sample := Backup_Manifest{
		version          = BACKUP_VERSION,
		source_home      = "/Users/alice",
		source_os        = "darwin",
		app_version      = DEFAULT_APP_VERSION,
		chat_count       = 14,
		term_count       = 6,
		note_count       = 3,
		schedule_count   = 2,
		transcript_count = 12,
		worktree_count   = 2,
		phone_included   = true,
	}

	// ── Part 1: New Mac — the first line under the new-chat page (empty Mac, no local installs) ──
	welcome_open(&g_app, false)
	wl.intro_on = false
	wl_r_settle(120)
	wl_r_shot("01-onboarding-fresh-mac-dark")

	// Backup chosen with renamed home (/Users/alice -> /Users/bob)
	g_wl_bk.phase = .Preview
	g_wl_bk.manifest = sample
	g_wl_bk.manifest.source_home = strings.clone(sample.source_home)
	g_wl_bk.to_home = strings.clone("/Users/bob")
	g_wl_bk.reloc = true
	wl_r_settle()
	wl_r_shot("02-onboarding-backup-preview-reloc-dark")

	// Restored state with waiting worktrees notice
	g_wl_bk.phase = .Restored
	g_wl_bk.pending_wt = 2
	wl_r_settle()
	wl_r_shot("03-onboarding-backup-restored-dark")

	// Light, with local sources found too, and the backup preview
	wl_make_fixture(home)
	wl_plan_destroy(&wl.plan)
	wl.plan = wl_plan_scan(home)
	wl.plan_ready = true
	g_app.dark_mode = false
	themes_bump()
	g_wl_bk.phase = .Preview
	wl_r_settle()
	wl_r_shot("04-onboarding-backup-preview-light")
	g_wl_bk.phase = .Idle
	wl_r_settle()
	wl_r_shot("04b-onboarding-sources-light")

	// Open Settings › General
	first_line_end(&g_app)
	g_app.onboarding_completed = true
	g_app.dark_mode = true
	wl_r_settle()
	_ = wl_r_frame({Event{kind = .Key_Down, key = .Comma, mods = MOD_CMD}}, 1.0 / 60)
	g_app.settings_tab = .General
	g_app.settings_scroll.offset = 1e6
	wl_r_settle()
	wl_r_shot("05-settings-general-row-dark")

	// Settings › General › Transfer & backup — Exported state (Old Mac)
	settings_open_sub(&g_app, .Backup)
	backup_ui_set_render_state(false, {}, "", 0, "Saved backup (412 KB) — 14 chats, 6 terminals, 3 notes, 2 schedules, 12 transcripts, 2 worktrees", false)
	wl_r_settle()
	wl_r_shot("06-settings-export-done-dark")

	// Settings › General › Transfer & backup — Import preview + relocation + waiting worktrees (Dark + Light)
	backup_ui_set_render_state(true, sample, "/Users/bob", 2, "", false)
	wl_r_settle()
	wl_r_shot("07-settings-import-reloc-dark")

	g_app.dark_mode = false
	wl_r_settle()
	wl_r_shot("08-settings-import-reloc-light")

	fmt.printf("rendered backup flow into %s\n", out)
	return 0
}
