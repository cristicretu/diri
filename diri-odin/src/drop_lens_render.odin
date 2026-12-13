package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// `diri-odin --render-drop-lens OUT [light] [video] [time]`: a file dragged over a chat, headless,
// through the real app_frame. HOME is OUT/home.
//   before.png, after.png   mid-drag at the same point: the plain overlay (main, Reduce Motion) and the lens
//   video                   drop/f-NNNN.png (in, move, drop, settle) and leave/f-NNNN.png (in, move, out), 60 fps,
//                           and haptics.txt: the trackpad taps, against the frame each lands on (haptics.odin)
//   time                    GPU time per frame and memory, in a 1728 x 1117 window, no PNGs

@(private = "file")
Lr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
	chat:  Rect,
}

@(private = "file")
lr: Lr

@(private = "file")
lr_frame :: proc(events: []Event, dt: f32) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	haptic_render_frame_begin()
	_ = app_frame(raw_data(events), i32(len(events)), lr.w, lr.h, dt, lr.quads, lr.cap, &lr.qc, &lr.bg, &dark, &ime)
	haptic_render_frame_end()
}

@(private = "file")
lr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", lr.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), lr.qc, lr.w, lr.h, &lr.bg[0]) do fmt.eprintln("render failed:", path)
	haptic_render_png(name)
}

@(private = "file")
lr_drag :: proc(x, y: f32) {
	lr_frame({Event{kind = .Drag_Update, x = x, y = y}}, 1.0 / 60)
}

@(private = "file")
lr_leave :: proc() {
	lr_frame({Event{kind = .Drag_Leave}}, 1.0 / 60)
}

// A point in the chat, as fractions of it.
@(private = "file")
lr_at :: proc(fx, fy: f32) -> [2]f32 {
	return {lr.chat.x + lr.chat.w * fx, lr.chat.y + lr.chat.h * fy}
}

// One image, dragged in from outside: the overlay learns the chat's rect on the first frame.
@(private = "file")
lr_enter :: proc(fx, fy: f32) -> [2]f32 {
	g_drop.payload = Drop_Payload{items = 1, images = 1}
	lr_drag(lr.w * 0.6, lr.h * 0.4)
	for sf in g_drop.surfaces[:g_drop.surface_count] do if sf.kind == .Chat do lr.chat = sf.r
	p := lr_at(fx, fy)
	lr_drag(p.x, p.y)
	time.sleep(150 * time.Millisecond) // the lens's pipeline compiles in the background
	return p
}

@(private = "file")
lr_settle :: proc() {
	for _ in 0 ..< 60 do lr_frame(nil, 1.0 / 60)
}

drop_lens_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-drop-lens: give an absolute OUT")
		return 2
	}
	has :: proc(args: []string, s: string) -> bool { return slice.contains(args, s) }
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	drop_lens_fixture(home)
	timing := has(args, "time")
	lr.w, lr.h = timing ? 1728 : 1280, timing ? 1117 : 800
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-drop-lens: Metal unavailable")
		return 1
	}
	lr.quads = diri_os_headless_quad_buf(&lr.cap)
	lr.out = out
	g_welcome_headless = true
	g_drop_lens_motion = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = !has(args, "light")
	g_themes.builtin_auto = false
	for i in 0 ..< g_app.agent_count {
		a := &g_app.agents[i]
		if string(a.id_buf[:a.id_len]) == "t-lens-1" do select_agent(&g_app, i)
	}
	lr_settle()
	if timing do return lr_time()

	if has(args, "video") {
		haptic_render_begin(out) // haptics.txt: the taps, against the frames that show them
		shot := fmt.aprintf("%s/screenshot.png", home) // something real to drop: the window itself
		_ = diri_os_headless_render_png(strings.clone_to_cstring(shot, context.temp_allocator), lr.qc, lr.w, lr.h, &lr.bg[0])
		lr_video_drop(shot)
		lr_video_leave()
		return 0
	}

	// The same point mid-drag, before and after.
	g_drop_lens_off = true
	p := lr_enter(0.42, 0.34)
	for _ in 0 ..< 30 do lr_drag(p.x, p.y)
	lr_png("before")
	lr_leave()
	lr_settle()
	g_drop_lens_off = false
	p = lr_enter(0.42, 0.34)
	for _ in 0 ..< 30 do lr_drag(p.x, p.y)
	lr_png("after")
	when ODIN_OS == .Darwin do fmt.printf("lens holds %.1f MB\n", f64(diri_os_lens_bytes()) / 1048576)
	lr_leave()
	lr_settle()
	when ODIN_OS == .Darwin do fmt.printf("after it relaxed: %d bytes\n", diri_os_lens_bytes())
	return 0
}

// The path the pointer takes: in, a gentle arc down and right, a rest.
@(private = "file")
lr_path :: proc(t: f32) -> [2]f32 {
	k := drop_lens_ease(t)
	a, b := lr_at(0.3, 0.22), lr_at(0.52, 0.46)
	return {a.x + (b.x - a.x) * k, a.y + (b.y - a.y) * k + math.sin(k * math.PI) * -26}
}

@(private = "file")
lr_video_drop :: proc(shot: string) {
	dir := fmt.tprintf("%s/drop", lr.out)
	wl_mkdir_all(dir)
	n := 0
	png :: proc(dir: string, n: ^int) {
		lr_png(fmt.tprintf("drop/f-%04d", n^))
		n^ += 1
	}
	for _ in 0 ..< 8 do lr_frame(nil, 1.0 / 60)
	png(dir, &n)
	// lr_enter, with its first frame saved too: the lens comes up there (and the trackpad taps).
	g_drop.payload = Drop_Payload{items = 1, images = 1}
	lr_drag(lr.w * 0.6, lr.h * 0.4)
	png(dir, &n)
	for sf in g_drop.surfaces[:g_drop.surface_count] do if sf.kind == .Chat do lr.chat = sf.r
	p := lr_at(0.3, 0.22)
	lr_drag(p.x, p.y)
	time.sleep(150 * time.Millisecond)
	png(dir, &n)
	for i in 0 ..< 20 { // a rest as it comes up
		lr_drag(p.x, p.y)
		png(dir, &n)
		_ = i
	}
	for i in 1 ..= 48 {
		p = lr_path(f32(i) / 48)
		lr_drag(p.x, p.y)
		png(dir, &n)
	}
	for _ in 0 ..< 14 {
		lr_drag(p.x, p.y)
		png(dir, &n)
	}
	// The drop: AppKit's performDragOperation, then draggingEnded.
	g_app.drag_hover_active = false
	paths := []string{shot}
	ok := drop_deliver(&g_app, p.x, p.y, paths)
	fmt.printf("dropped: %v, %d attached\n", ok, len(g_app.composer_attachments))
	lr_leave()
	png(dir, &n)
	for _ in 0 ..< 54 {
		lr_frame(nil, 1.0 / 60)
		png(dir, &n)
	}
	when ODIN_OS == .Darwin do fmt.printf("drop: %d frames, lens bytes after %d\n", n, diri_os_lens_bytes())
}

@(private = "file")
lr_video_leave :: proc() {
	wl_mkdir_all(fmt.tprintf("%s/leave", lr.out))
	clear(&g_app.composer_attachments)
	lr_settle()
	n := 0
	png :: proc(n: ^int) {
		lr_png(fmt.tprintf("leave/f-%04d", n^))
		n^ += 1
	}
	png(&n)
	p := lr_enter(0.5, 0.3)
	png(&n)
	for _ in 0 ..< 20 {
		lr_drag(p.x, p.y)
		png(&n)
	}
	// Up over the text to the top edge, then out of the window.
	a := p
	b := [2]f32{lr.chat.x + lr.chat.w * 0.36, lr.chat.y + 4}
	for i in 1 ..= 30 {
		k := drop_lens_ease(f32(i) / 30)
		p = a + (b - a) * k
		lr_drag(p.x, p.y)
		png(&n)
	}
	lr_leave()
	png(&n)
	for _ in 0 ..< 36 {
		lr_frame(nil, 1.0 / 60)
		png(&n)
	}
}

// One run at a paced 120 Hz: the app alone, the lens at rest, the lens moving, the ripple.
@(private = "file")
lr_time :: proc() -> int {
	median :: proc(v: ^[dynamic]f64) -> f64 {
		slice.sort(v[:])
		return v[len(v) / 2]
	}
	p95 :: proc(v: ^[dynamic]f64) -> f64 {
		slice.sort(v[:])
		return v[min(len(v) - 1, int(math.ceil(f64(len(v)) * 0.95)))]
	}
	sample :: proc(into: ^[dynamic]f64) {
		append(into, diri_os_headless_frame_gpu_ms(lr.qc, lr.w, lr.h, &lr.bg))
		time.sleep(6 * time.Millisecond)
	}
	plain, overlay, rest, moving, ripple: [dynamic]f64
	for _ in 0 ..< 90 {
		lr_frame(nil, 1.0 / 120)
		sample(&plain)
	}
	fmt.printf("window 3456 x 2234\n")
	fmt.printf("memory before        %.1f MB\n", diri_os_footprint_mb())
	g_drop_lens_off = true // the same drag with the plain overlay: what the lens adds
	p := lr_enter(0.4, 0.3)
	for _ in 0 ..< 90 {
		lr_drag(p.x, p.y)
		sample(&overlay)
	}
	g_drop_lens_off = false
	for _ in 0 ..< 30 do lr_drag(p.x, p.y)
	time.sleep(150 * time.Millisecond)
	for _ in 0 ..< 90 {
		lr_drag(p.x, p.y)
		sample(&rest)
	}
	when ODIN_OS == .Darwin do fmt.printf("memory, lens out     %.1f MB (lens %.1f MB)\n", diri_os_footprint_mb(), f64(diri_os_lens_bytes()) / 1048576)
	for i in 0 ..< 90 {
		q := p + {f32(i) * 2, f32(i)}
		lr_drag(q.x, q.y)
		sample(&moving)
	}
	_ = drop_deliver(&g_app, p.x, p.y, []string{"/nonexistent-but-counted.png"})
	g_drop_lens.phase = .Settle // the timing run wants the ripple even if the file isn't real
	g_drop_lens.t = 0
	g_drop_lens.from = 1
	lr_leave()
	for drop_lens_busy() {
		lr_frame(nil, 1.0 / 120)
		sample(&ripple)
	}
	fmt.printf("app alone      %3d frames, GPU median %.2f  p95 %.2f ms\n", len(plain), median(&plain), p95(&plain))
	fmt.printf("plain overlay  %3d frames, GPU median %.2f  p95 %.2f ms\n", len(overlay), median(&overlay), p95(&overlay))
	fmt.printf("lens at rest   %3d frames, GPU median %.2f  p95 %.2f ms\n", len(rest), median(&rest), p95(&rest))
	fmt.printf("lens moving    %3d frames, GPU median %.2f  p95 %.2f ms\n", len(moving), median(&moving), p95(&moving))
	fmt.printf("ripple         %3d frames, GPU median %.2f  p95 %.2f ms\n", len(ripple), median(&ripple), p95(&ripple))
	for _ in 0 ..< 30 do lr_frame(nil, 1.0 / 120)
	when ODIN_OS == .Darwin do fmt.printf("memory, after        %.1f MB (lens %d bytes)\n", diri_os_footprint_mb(), diri_os_lens_bytes())
	return 0
}

// A chat with enough of a conversation to bend.
drop_lens_fixture :: proc(home: string) {
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if os.exists(path) do return
	wave_fixture(home)
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	if !store_state_load(path, &st) do return
	now := now_unix_ms() / 1000
	t := Store_Thread{
		id         = strings.clone("t-lens-1"),
		kind       = strings.clone("chat"),
		group_idx  = 1,
		title      = strings.clone("Hero image on small phones"),
		cwd        = fmt.aprintf("%s/code/website", home),
		updated_at = now - 30,
		live_from  = -1,
	}
	turns := []struct {
		user: bool,
		text: string,
	}{
		{true, "The hero image is cut off on small phones. The headline sits on top of the photo and the button falls below the fold."},
		{false, "The hero uses a fixed height of 640 px, so on a 667 px screen the button ends up under the browser bar.\n\nI changed it to fill the screen minus the header, capped at 640 px, and moved the photo behind the text with object-position so the face stays in view. The button is now 24 px above the bottom edge on an iPhone SE.\n\nTwo things to check: the headline wraps to three lines in Spanish, and the photo crop on tablets is tighter than before."},
		{true, "Spanish is fine at three lines. Can you show me the tablet crop?"},
		{false, "Here it is at 768 and 1024 px wide. At 768 the crop loses the top of the window behind her; at 1024 it matches the old layout. If you send the uncropped photo I can set a focal point instead of a fixed position."},
	}
	for turn, i in turns {
		at := now - 600 + i64(i) * 90
		append(&t.messages, Store_Message{from_user = turn.user, text = strings.clone(turn.text), started_at = at, worked_secs = turn.user ? 0 : 38})
	}
	append(&st.threads, t)
	_ = store_state_save_atomic(path, &st)
}
