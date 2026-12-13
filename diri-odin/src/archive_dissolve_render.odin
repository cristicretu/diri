package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "../sysport/posix"

// `diri-odin --render-archive-dissolve OUT [light] [time]`: sessions settled from the sidebar,
// headless, through the real app_frame. HOME is OUT/home.
//   before.png, after.png   the same moment, 0.16 s after Settle: today's move and the dissolve
//   one/f-NNNN.png          one row settled from its hover button, 60 fps
//   three/f-NNNN.png        three selected rows settled with ⌫, 60 fps
//   slow/f-NN.png           one row every 1/30 s, for a frame strip
//   haptics.txt             the trackpad taps, against the frame each lands on (haptics.odin)
//   time                    GPU time per frame in a 1728 x 1117 window, no PNGs

@(private = "file")
Ar :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
	mx, my: f32,
}

@(private = "file")
ar: Ar

@(private = "file")
ar_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	haptic_render_frame_begin()
	_ = app_frame(raw_data(events), i32(len(events)), ar.w, ar.h, 1.0 / 60, ar.quads, ar.cap, &ar.qc, &ar.bg, &dark, &ime)
	haptic_render_frame_end()
}

@(private = "file")
ar_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", ar.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), ar.qc, ar.w, ar.h, &ar.bg[0]) do fmt.eprintln("render failed:", path)
	haptic_render_png(name)
}

@(private = "file")
ar_idx :: proc(id: string) -> int {
	for i in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[i]) == id do return i
	return -1
}

// The row's rect as the sidebar lays it out now.
@(private = "file")
ar_row :: proc(idx: int) -> Rect {
	lay := compute_shell_layout(ar.w, ar.h, g_app.sidebar_side, g_app.sidebar_width, 1.0, g_app.sidebar_side == .Right ? 1.0 : 0.0)
	sg := compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, ar.h, lay.sidebar_clip_r)
	for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .Agent && sg.rows[ri].agent_idx == idx do return sg.rows[ri].r
	return {}
}

@(private = "file")
ar_hover :: proc(x, y: f32) {
	ar.mx, ar.my = x, y
	ar_frame({Event{kind = .Mouse_Move, x = x, y = y}})
}

@(private = "file")
ar_click :: proc(x, y: f32) {
	ar_frame({Event{kind = .Mouse_Down, x = x, y = y}, Event{kind = .Mouse_Up, x = x, y = y}})
}

@(private = "file")
ar_idle :: proc(n: int) {
	for _ in 0 ..< n do ar_frame()
}

// A fresh home: the fixture, three sessions settled already.
@(private = "file")
ar_boot :: proc(home: string, dark: bool) {
	archive_dissolve_fixture(home)
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = dark
	g_themes.builtin_auto = false
	if i := ar_idx("t-ad-1"); i >= 0 do select_agent(&g_app, i)
	ar_idle(20)
	g_ad_off = true
	for id in ([]string{"t-ad-old-1", "t-ad-old-2", "t-ad-old-3"}) {
		if i := ar_idx(id); i >= 0 do sbg_settle(&g_app, i, false)
	}
	ar_idle(60)
	g_ad_off = false
}

archive_dissolve_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-archive-dissolve: give an absolute OUT")
		return 2
	}
	has :: proc(args: []string, s: string) -> bool {return slice.contains(args, s)}
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	timing := has(args, "time")
	ar.w, ar.h = timing ? 1728 : 1100, timing ? 1117 : 720
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-archive-dissolve: Metal unavailable")
		return 1
	}
	ar.quads = diri_os_headless_quad_buf(&ar.cap)
	ar.out = out
	g_welcome_headless = true
	g_ad_motion = true
	ar_boot(home, !has(args, "light"))
	if timing do return ar_time()
	haptic_render_begin(out) // haptics.txt: the taps, against the frames that show them

	// The same moment with and without: hover the row, Settle, 0.16 s later.
	one := ar_idx("t-ad-3")
	settle_one :: proc(idx: int) {
		r := ar_row(idx)
		ar_hover(r.x + r.w - 20, r.y + r.h * 0.5)
		ar_idle(8)
		ar_click(r.x + r.w - 20, r.y + r.h * 0.5) // the row's Settle button
	}
	unsettle :: proc(ids: []string) {
		ar_hover(900, 400)
		g_ad_off = true
		for id in ids do if i := ar_idx(id); i >= 0 do sbg_unsettle(&g_app, i, false)
		ar_idle(60)
		g_ad_off = false
	}
	g_ad_off = true
	settle_one(one)
	for _ in 0 ..< 10 do ar_frame()
	ar_png("before")
	unsettle({"t-ad-3"})
	settle_one(one)
	for _ in 0 ..< 10 do ar_frame()
	ar_png("after")
	ar_idle(60)
	unsettle({"t-ad-3"})

	// One row.
	wl_mkdir_all(fmt.tprintf("%s/one", out))
	n := 0
	r := ar_row(one)
	ar_hover(r.x + r.w * 0.5, r.y - 40)
	for _ in 0 ..< 6 {
		ar_png(fmt.tprintf("one/f-%04d", n)); n += 1
		ar_frame()
	}
	ar_hover(r.x + r.w - 20, r.y + r.h * 0.5)
	for _ in 0 ..< 14 {
		ar_png(fmt.tprintf("one/f-%04d", n)); n += 1
		ar_frame()
	}
	ar_click(r.x + r.w - 20, r.y + r.h * 0.5)
	for _ in 0 ..< 66 {
		ar_frame()
		ar_png(fmt.tprintf("one/f-%04d", n)); n += 1
	}
	fmt.printf("one: %d frames\n", n)
	unsettle({"t-ad-3"})

	// Slow: every other frame of the same, for a strip.
	wl_mkdir_all(fmt.tprintf("%s/slow", out))
	r = ar_row(one)
	ar_hover(r.x + r.w - 20, r.y + r.h * 0.5)
	ar_idle(10)
	ar_click(r.x + r.w - 20, r.y + r.h * 0.5)
	for i in 0 ..< 22 {
		ar_frame()
		ar_frame()
		ar_png(fmt.tprintf("slow/f-%02d", i))
	}
	ar_idle(30)
	unsettle({"t-ad-3"})

	// Three, selected and settled together with ⌫.
	wl_mkdir_all(fmt.tprintf("%s/three", out))
	n = 0
	ids := []string{"t-ad-2", "t-ad-4", "t-ad-5"}
	ar_hover(900, 400)
	for id, i in ids do sbsel_id_set(&g_app.sbsel.ids[i], id)
	g_app.sbsel.count = len(ids)
	g_app.sbsel.units = len(ids)
	g_app.sbsel.ver += 1
	for _ in 0 ..< 18 {
		ar_frame()
		ar_png(fmt.tprintf("three/f-%04d", n)); n += 1
	}
	sel: [3]Sbsel_Id
	for id, i in ids do sbsel_id_set(&sel[i], id)
	_ = sbsel_bulk_archive(&g_app, sel[:])
	for _ in 0 ..< 76 {
		ar_frame()
		ar_png(fmt.tprintf("three/f-%04d", n)); n += 1
	}
	fmt.printf("three: %d frames\n", n)
	return 0
}

// GPU time per frame: the app alone, then three rows crumbling.
@(private = "file")
ar_time :: proc() -> int {
	median :: proc(v: ^[dynamic]f64) -> f64 {
		slice.sort(v[:])
		return v[len(v) / 2]
	}
	p95 :: proc(v: ^[dynamic]f64) -> f64 {
		slice.sort(v[:])
		return v[min(len(v) - 1, int(math.ceil(f64(len(v)) * 0.95)))]
	}
	plain, dis: [dynamic]f64
	for _ in 0 ..< 60 {
		ar_frame()
		append(&plain, diri_os_headless_frame_gpu_ms(ar.qc, ar.w, ar.h, &ar.bg))
	}
	for round in 0 ..< 3 {
		ids := []string{"t-ad-2", "t-ad-3", "t-ad-4"}
		for id in ids do if i := ar_idx(id); i >= 0 do sbg_settle(&g_app, i, true)
		for g_ad.n > 0 {
			ar_frame()
			append(&dis, diri_os_headless_frame_gpu_ms(ar.qc, ar.w, ar.h, &ar.bg))
		}
		g_ad_off = true
		for id in ids do if i := ar_idx(id); i >= 0 do sbg_unsettle(&g_app, i, false)
		ar_idle(30)
		g_ad_off = false
		_ = round
	}
	fmt.printf("window 3456 x 2234\n")
	fmt.printf("app alone        %3d frames, GPU median %.2f  p95 %.2f ms\n", len(plain), median(&plain), p95(&plain))
	fmt.printf("three dissolving %3d frames, GPU median %.2f  p95 %.2f ms\n", len(dis), median(&dis), p95(&dis))
	return 0
}

// Three projects with a few sessions each, and three older ones to settle before the shots.
archive_dissolve_fixture :: proc(home: string) {
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if os.exists(path) do return
	wl_mkdir_all(fmt.tprintf("%s/.diri-odin", home))
	posix.chmod(strings.clone_to_cstring(fmt.tprintf("%s/.diri-odin", home), context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	st.prefs.onboarding_completed = true
	now := now_unix_ms() / 1000
	names := [3]string{"diri", "website", "api"}
	for name in names {
		dir := fmt.tprintf("%s/code/%s", home, name)
		wl_mkdir_all(fmt.tprintf("%s/.git", dir))
		append(&st.groups, Store_Group{name = strings.clone(name), path = strings.clone(dir)})
	}
	Chat :: struct {
		id:       string,
		group:    int,
		title:    string,
		ask, say: string,
		ago:      i64,
	}
	chats := []Chat{
		{"t-ad-1", 0, "Fix the login redirect", "Signing in sends people back to the start page.", "The return address was dropped when the session cookie expired. It is kept in the sign-in link now.", 300},
		{"t-ad-2", 0, "Update the API docs", "The docs still show the old pagination.", "All nine pages now show cursor pagination.", 1500},
		{"t-ad-3", 0, "Flaky upload test on CI", "test_upload_resume fails one run in ten.", "It raced the temp file cleanup. Fixed, and 500 runs pass.", 2400},
		{"t-ad-4", 0, "Rename settings keys", "Use the new names everywhere.", "Done in 14 files; old keys are still read once.", 4000},
		{"t-ad-5", 1, "Tighten the pricing page copy", "Shorter, please.", "Cut from 310 words to 140.", 5200},
		{"t-ad-6", 1, "Compress the hero images", "They are 4 MB on a phone.", "Now 380 KB as AVIF.", 9000},
		{"t-ad-7", 2, "Add rate limiting", "100 requests a minute per key.", "Done, with the limit in the response headers.", 12000},
		{"t-ad-8", 2, "Why is the health check slow?", "It takes two seconds.", "It uses the pool now and answers in 12 ms.", 20000},
		{"t-ad-old-1", 0, "Bump the Node version", "To 24.", "Done.", 90000},
		{"t-ad-old-2", 1, "Fix the footer links", "Two are dead.", "Fixed.", 95000},
		{"t-ad-old-3", 2, "Log slow queries", "Over 200 ms.", "Logged with the plan.", 99000},
	}
	for c in chats {
		at := now - c.ago
		t := Store_Thread{
			id         = strings.clone(c.id),
			kind       = strings.clone("chat"),
			group_idx  = c.group,
			title      = strings.clone(c.title),
			cwd        = fmt.aprintf("%s/code/%s", home, names[c.group]),
			updated_at = at,
			live_from  = -1,
		}
		append(&t.messages, Store_Message{from_user = true, text = strings.clone(c.ask), started_at = at - 60})
		append(&t.messages, Store_Message{text = strings.clone(c.say), started_at = at - 50, worked_secs = 42})
		append(&st.threads, t)
	}
	_ = store_state_save_atomic(path, &st)
}
