#+build darwin
package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// `diri-odin --render-clip-peek OUT SHOT.png [light] [reduce] [home] [suggest] [split] [esc]`: the copied
// picture over the message box (clip_peek.odin), headless, through the real app_frame, on a clipboard
// of its own that holds SHOT.png as a screenshot would. HOME is OUT/home. One frame per 1/120 s:
// before.png, in-NN.png, up.png, hover.png, then the click: land-NN.png and attached.png; with `esc`,
// Esc instead: out-NN.png.

@(private = "file")
CPR_W :: f32(1000)
@(private = "file")
CPR_H :: f32(700)

@(private = "file")
cpr: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	out:   string,
}

@(private = "file")
cpr_frame :: proc(events: ..Event) -> bool {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	g_app.clock_start_s = diri_os_frame_time() - g_app.elapsed_sec - 1.0 / 120
	return app_frame(raw_data(events), i32(len(events)), CPR_W, CPR_H, 1.0 / 120, cpr.quads, cpr.cap, &cpr.qc, &cpr.bg, &dark, &ime)
}

@(private = "file")
cpr_png :: proc(name: string) {
	path := fmt.ctprintf("%s/%s.png", cpr.out, name)
	if !diri_os_headless_render_png(path, cpr.qc, CPR_W, CPR_H, &cpr.bg[0]) do fmt.eprintln("render failed:", path)
}

@(private = "file")
cpr_settle :: proc(n := 60) {for _ in 0 ..< n do _ = cpr_frame()}

clip_peek_render_main :: proc(args: []string) -> int {
	if len(args) < 2 || !strings.has_prefix(args[0], "/") || !strings.has_prefix(args[1], "/") {
		fmt.eprintln("render-clip-peek: give an absolute OUT and an absolute SHOT.png")
		return 2
	}
	cpr.out = strings.trim_right(args[0], "/")
	home := fmt.aprintf("%s/home", cpr.out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-clip-peek: Metal unavailable")
		return 1
	}
	diri_os_clipboard_use_private(true)
	defer diri_os_clipboard_use_private(false)
	cpr.quads = diri_os_headless_quad_buf(&cpr.cap)
	g_welcome_headless = true
	app_init()
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		for &t in g_app.client.state.threads do if t.id == "t-wave-3" {
			t.title = strings.clone("Checkout button")
			t.messages[0].text = strings.clone("Move the total above the pay button on small screens.")
			t.messages[1].text = strings.clone("Done. Below 480 px the total now sits above the button, and the button takes the full width.\n\nThe summary keeps its own scroll, so a long cart no longer pushes the button off the screen. The change is in `CheckoutSummary.tsx`, and the snapshot for the small layout is updated.\n\nCan you check it on a real phone? The simulator rounds the safe area differently.")
			if slice.contains(args, "suggest") do t.suggestion = strings.clone("Also check it in landscape")
		}
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = !slice.contains(args, "light")
	g_themes.builtin_auto = false
	g_app.sidebar_open = false
	g_marks_still, g_marks_still_fixed = slice.contains(args, "reduce"), true
	if slice.contains(args, "home") do start_new_session_default(&g_app, 0)
	else do select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-wave-3"))
	if slice.contains(args, "split") do _ = split_open_draft(&g_app, .Row)
	cpr_settle(120)
	_ = cpr_frame(Event{kind = .Mouse_Move, x = 700, y = 120})

	// Away, a screenshot, and back.
	diri_os_headless_live(false, false, false)
	cpr_settle(2)
	if !diri_os_clipboard_set_picture(fmt.ctprintf("file://%s", args[1])) {
		fmt.eprintln("render-clip-peek: not a picture:", args[1])
		return 1
	}
	diri_os_headless_live(false, false, true)
	cpr_settle(1)
	cpr_png("before")
	n := 0
	for ; g_clip_peek.phase == .Loading && n < 400; n += 1 {
		time.sleep(time.Millisecond)
		_ = cpr_frame()
	}
	if g_clip_peek.phase != .Up {
		fmt.eprintln("render-clip-peek: it never came up")
		return 1
	}
	for i in 0 ..< 30 {
		cpr_png(fmt.tprintf("in-%02d", i))
		_ = cpr_frame()
	}
	cpr_settle(20)
	cpr_png("up")
	fmt.printf("up after %d ms, moving %v, r %v\n", n, cpr_frame(), g_clip_peek.r)
	if slice.contains(args, "esc") {
		for i in 0 ..< 24 {
			_ = i == 0 ? cpr_frame(Event{kind = .Key_Down, key = .Escape}) : cpr_frame()
			cpr_png(fmt.tprintf("out-%02d", i))
		}
		return 0
	}
	r := g_clip_peek.r
	x, y := r.x + r.w * 0.6, r.y + r.h * 0.5
	_ = cpr_frame(Event{kind = .Mouse_Move, x = x, y = y})
	cpr_settle(4)
	cpr_png("hover")
	_ = cpr_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	for i in 0 ..< 48 {
		cpr_png(fmt.tprintf("land-%02d", i))
		if i == 1 do _ = cpr_frame(Event{kind = .Mouse_Up, x = x, y = y})
		else do _ = cpr_frame()
		diri_os_headless_run_loop(0.004)
	}
	_ = cpr_frame(Event{kind = .Mouse_Move, x = 700, y = 120})
	for _ in 0 ..< 60 {
		diri_os_headless_run_loop(0.004)
		_ = cpr_frame()
	}
	cpr_png("attached")
	fmt.printf("attached %d, phase %v\n", len(g_app.composer_attachments), g_clip_peek.phase)
	return 0
}
