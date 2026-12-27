package diri

// `diri-odin --render-resource-doctor OUT`: headless Metal PNGs of the quiet per-session
// Process Resource Monitor in the workspace inspector popover (normal + runaway, dark + light).
// HOME is pointed at OUT/home first so nothing touches the user's real state or daemon.

import "core:fmt"
import "core:os"
import "core:strings"

@(private = "file")
PRR_W :: f32(1280)
@(private = "file")
PRR_H :: f32(800)

@(private = "file")
Prr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	out:   string,
}

@(private = "file")
prr: Prr

@(private = "file")
prr_frame :: proc(events: []Event, dt: f32) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), PRR_W, PRR_H, dt, prr.quads, prr.cap, &prr.qc, &prr.bg, &dark, &ime)
}

@(private = "file")
prr_seed_ws :: proc() {
	wi := &g_app.ws_inspect
	wi.cwd_len = copy(wi.cwd_buf[:], "/Users/dev/code/diri")
	wi.is_git_repo = true
	wi.branch_len = copy(wi.branch_buf[:], "odin/t3-w2-10-resource-doctor")
	wi.base_len = copy(wi.base_buf[:], "main")
	wi.additions = 318
	wi.deletions = 19
	wi.changed_files = 6
	wi.changes_vs_base = false
	wi.editor_label_len = copy(wi.editor_label_buf[:], "Open in Zed")
	wi.editor_app_len = copy(wi.editor_app_buf[:], "Zed")
	wi.editor_id_len = copy(wi.editor_id_buf[:], "zed")
	wi.loading = false

	// Prevent background ws_prefetch_tick from clearing our fixture.
	cwd, pr := prt_thread_location(&g_app)
	g_ws_inspect_key_len = copy(g_ws_inspect_key[:], cwd)
	g_ws_inspect_key[g_ws_inspect_key_len] = 0
	g_ws_inspect_key_len += 1
	g_ws_inspect_key_len += copy(g_ws_inspect_key[g_ws_inspect_key_len:], pr)
	g_ws_inspect_key[g_ws_inspect_key_len] = 0
	g_ws_inspect_key_len += 1
	g_ws_inspect_key_len += copy(g_ws_inspect_key[g_ws_inspect_key_len:], "t-res-1")
	g_ws_pf_agent_len = copy(g_ws_pf_agent[:], "t-res-1")
}

@(private = "file")
prr_settle :: proc(n := 36) {
	for _ in 0 ..< n {
		prr_seed_ws()
		prr_frame(nil, 1.0 / 60)
	}
	free_all(context.temp_allocator)
}

@(private = "file")
prr_shot :: proc(name_tmp: string) {
	name := strings.clone(name_tmp)
	defer delete(name)
	prr_seed_ws()
	prr_frame(nil, 0.0001)
	path := fmt.tprintf("%s/%s.png", prr.out, name)
	bg := prr.bg
	bg[3] = 1
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), prr.qc, PRR_W, PRR_H, &bg[0]) {
		fmt.eprintln("render failed:", path)
	}
	free_all(context.temp_allocator)
}

@(private = "file")
prr_open_ws_popover :: proc() {
	if behavior_is_open(&g_app.beh, ID_WORKSPACE_POPOVER) do return
	prr_seed_ws()
	ws_btn := toolbar_branch_rect(&g_app, PRR_W - 14.0, 26.0, 420.0)
	if ws_btn.w <= 0 do return
	ws_pop_x := clamp(ws_btn.x + ws_btn.w - WS_POP_W, 12.0, max(12.0, PRR_W - WS_POP_W - 12.0))
	ws_pop_y := f32(54.0)
	wp := ws_pop_build(&g_app, ws_pop_x, ws_pop_y, 0, 0)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{
		id             = ID_WORKSPACE_POPOVER,
		kind           = .Popover,
		bounds         = Rect{ws_pop_x, ws_pop_y, WS_POP_W, wp.h},
		trigger_bounds = ws_btn,
	})
	trigger_overlay_entrance(&g_app)
}

PRR_STATE_LINE :: `{"ev":"state","state":{"version":1,"groups":[{"name":"diri","path":"/Users/dev/code/diri"}],"threads":[` +
	`{"id":"t-res-1","group_idx":0,"title":"Audit worker memory & CLI doctor","cwd":"/Users/dev/code/diri","model_id":"claude-opus-4-6","running":true,"live_pid":4821,"updated_at":1798377990,"messages":[` +
	`{"from_user":true,"text":"Profile the running worker subtree and add self-diagnostics to diri doctor."},` +
	`{"from_user":false,"text":"Sampling the live process tree on a 3 s background tick and wiring the checks into diri doctor. Running the full test suite now to verify memory usage stays flat."}` +
	`]},` +
	`{"id":"t-res-2","group_idx":0,"title":"Refactor metal text atlas","cwd":"/Users/dev/code/diri","model_id":"gpt-5.4","running":false,"updated_at":1798377200,"messages":[` +
	`{"from_user":true,"text":"Check atlas eviction under 4K zoom."},` +
	`{"from_user":false,"text":"Eviction stays bounded at 16 MB across zoom transitions."}` +
	`]}]}}`

resource_doctor_render_main :: proc(out_in: string) -> int {
	out := strings.trim_right(out_in, "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-resource-doctor: give an absolute OUT")
		return 2
	}
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-resource-doctor: Metal unavailable")
		return 1
	}
	prr.quads = diri_os_headless_quad_buf(&prr.cap)
	prr.out = out
	g_welcome_headless = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	g_app.dark_mode = true
	g_themes.builtin_auto = false
	if g_app.onboarding.active do welcome_close(&g_app)

	_ = daemon_client_apply_line(&g_app.client, PRR_STATE_LINE)
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.layout_store.restored = true
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = spring_init(1)
	g_app.sidebar_side = .Left
	g_app.sidebar_side_sp = spring_init(0)
	if g_app.agent_count > 0 do select_agent(&g_app, 0)
	prr_settle(12)

	// 1. Normal running session: workspace popover open showing quiet Process row (zero header noise).
	_ = daemon_client_apply_line(&g_app.client, `{"ev":"proc_resources","threads":[{"id":"t-res-1","pid":4821,"rss_bytes":358612992,"cpu_pct":18.4,"proc_count":3,"runaway":false,"runaway_kind":0}]}`)
	prr_open_ws_popover()
	prr_settle()
	prr_shot("ws-popover-normal-dark")

	g_app.dark_mode = false
	prr_settle()
	prr_shot("ws-popover-normal-light")

	// 2. Runaway session (> 2 GiB RSS + high CPU): quiet static cue in header + warning & Stop process in popover.
	g_app.dark_mode = true
	_ = daemon_client_apply_line(&g_app.client, `{"ev":"proc_resources","threads":[{"id":"t-res-1","pid":4821,"rss_bytes":2576980377,"cpu_pct":312.0,"proc_count":6,"runaway":true,"runaway_kind":3}]}`)
	prr_settle()
	prr_shot("ws-popover-runaway-dark")

	g_app.dark_mode = false
	prr_settle()
	prr_shot("ws-popover-runaway-light")

	return 0
}
