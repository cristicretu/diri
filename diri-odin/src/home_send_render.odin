#+build darwin
package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"

// `diri-odin --render-home-send OUT [light] [before] [reduce] [video] [click] [1x] [time]`: sending a
// prompt from the new-session home, headless, through the real app_frame. HOME is OUT/home.
//   typed.png        the home with the prompt in it
//   send-NNN.png     NNN ms into the move
//   after.png        the conversation once it has landed
//   before           sending as it was: straight to the conversation
//   reduce           Reduce Motion's cross-fade
//   video            typing then sending, every frame at 60 fps (f-0000.png …), and haptics.txt: the
//                    trackpad taps, against the frame each lands on (haptics.odin)
//   click            video: send with the send button rather than Enter
//   1x               one pixel per point (quicker; the session's clocks are real time)
//   followup         a follow-up in the open conversation (follow-*.png)
//   sling            the send button pulled and let go (slingshot.odin), every frame at 60 fps (f-0000.png …)
//                    and haptics.txt. right, left, top: where it is aimed. With followup: in the open
//                    conversation. cancel: brought back instead.
//   time             GPU ms per frame in a 1728 x 1117 window (3456 x 2234 pixels), no PNGs

HS_PROMPT :: "Find out why the login page sometimes loads without styles"

@(private = "file")
Hr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
	n:     int,
}

@(private = "file")
hr: Hr

@(private = "file")
hr_frame :: proc(events: []Event, dt: f32) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	haptic_render_frame_begin()
	_ = app_frame(raw_data(events), i32(len(events)), hr.w, hr.h, dt, hr.quads, hr.cap, &hr.qc, &hr.bg, &dark, &ime)
	haptic_render_frame_end()
}

@(private = "file")
hr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", hr.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), hr.qc, hr.w, hr.h, &hr.bg[0]) do fmt.eprintln("render failed:", path)
	haptic_render_png(name)
}

@(private = "file")
hr_text :: proc(s: string) -> Event {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	return ev
}

@(private = "file")
hr_type_all :: proc() {
	for r in HS_PROMPT {
		buf: [4]u8
		hr_frame({hr_text(fmt.bprint(buf[:], r))}, 1.0 / 60)
	}
}

home_send_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-home-send: give an absolute OUT")
		return 2
	}
	has :: proc(args: []string, s: string) -> bool { return slice.contains(args, s) }
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	timing := has(args, "time")
	hr.w, hr.h = timing ? 1728 : 1280, timing ? 1117 : 800
	if !diri_os_headless_init(has(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-home-send: Metal unavailable")
		return 1
	}
	hr.quads = diri_os_headless_quad_buf(&hr.cap)
	hr.out = out
	g_welcome_headless = true
	g_home_send_off = has(args, "before")
	reduce := has(args, "reduce")
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	// A daemon that takes the prompt and hasn't answered yet: the session shows as it does at
	// Enter, the prompt and the agent thinking.
	fds: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &fds) == .OK {
		flags := posix.fcntl(fds[1], .GETFL)
		posix.fcntl(fds[1], .SETFL, flags | i32(posix.O_Flags{.NONBLOCK}))
		g_app.client.fd = i32(fds[1])
	}
	g_app.dark_mode = !has(args, "light")
	g_themes.builtin_auto = false
	for _ in 0 ..< 4 do hr_frame(nil, 1.0 / 60)
	start_new_chat_home(&g_app, 0)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	for _ in 0 ..< 30 do hr_frame(nil, 1.0 / 60)
	if timing do return hr_time()

	if has(args, "video") {
		haptic_render_begin(out) // haptics.txt: the taps, against the frames that show them
		png :: proc() {
			hr_png(fmt.tprintf("f-%04d", hr.n))
			hr.n += 1
		}
		for _ in 0 ..< 24 {
			hr_frame(nil, 1.0 / 60)
			png()
		}
		// About 14 characters a second, a word at a time with the odd pause.
		for r, i in HS_PROMPT {
			buf: [4]u8
			hr_frame({hr_text(fmt.bprint(buf[:], r))}, 1.0 / 60)
			png()
			for _ in 0 ..< (r == ' ' ? 5 : 3) + (i % 11 == 0 ? 3 : 0) {
				hr_frame(nil, 1.0 / 60)
				png()
			}
		}
		for _ in 0 ..< 30 {
			hr_frame(nil, 1.0 / 60)
			png()
		}
		if has(args, "click") { // sent with the send button: what its click does, and a tap when it lands
			g_haptic_pointer = true
			submit_prompt(&g_app, field_str(&g_app.composer_field))
			g_haptic_pointer = false
			hr_frame(nil, 1.0 / 60)
		} else {
			hr_frame({Event{kind = .Key_Down, key = .Enter}}, 1.0 / 60)
		}
		if reduce do g_hs.reduce = true
		png()
		for _ in 0 ..< 120 {
			hr_frame(nil, 1.0 / 60)
			png()
			if !home_send_playing() do break
		}
		for _ in 0 ..< 45 {
			hr_frame(nil, 1.0 / 60)
			png()
		}
		return 0
	}

	if has(args, "sling") do return hr_sling(has(args, "followup"), has(args, "left") ? {190, 60} : has(args, "top") ? {30, 200} : {-170, 95}, has(args, "cancel"))
	if has(args, "followup") do return hr_followup(reduce)

	hr_type_all()
	for _ in 0 ..< 40 do hr_frame(nil, 1.0 / 60) // the caret settles
	hr_png("typed")
	hr_frame({Event{kind = .Key_Down, key = .Enter}}, 0)
	if reduce do g_hs.reduce = true
	if !home_send_playing() {
		hr_png("after")
		return 0
	}
	for ms in ([]int{0, 30, 60, 90, 120, 150, 180, 210, 240, 270, 300, 330, 360, 390, 420}) {
		g_hs.t = f32(ms) / 1000
		hr_frame(nil, 0)
		hr_png(fmt.tprintf("send-%03d", ms))
	}
	for _ in 0 ..< 3 do hr_frame(nil, 1.0 / 60)
	if home_send_playing() do fmt.eprintln("render-home-send: still playing")
	hr_png("after")
	return 0
}

@(private = "file")
hr_sling :: proc(followup: bool, pull: [2]f32, cancel: bool) -> int {
	g_marks_still, g_marks_still_fixed = false, true
	g_xm = {held = true} // the same on any day of the year
	haptic_render_begin(hr.out)
	step :: proc(events: []Event = nil) {
		hr_frame(events, 1.0 / 60)
		hr_png(fmt.tprintf("f-%04d", hr.n))
		hr.n += 1
	}
	hr_type_all()
	if followup {
		hr_frame({Event{kind = .Key_Down, key = .Enter}}, 1.0 / 60)
		for _ in 0 ..< 60 do hr_frame(nil, 1.0 / 60)
		live := app_active_store_thread(&g_app)
		if live == nil do return 1
		live.running = false
		append(&live.messages, Store_Message{text = strings.clone("The styles load from a CDN that sometimes times out; the page renders before it answers.")})
		for _ in 0 ..< 20 do hr_frame(nil, 1.0 / 60)
		for r in HS_FOLLOWUP {
			buf: [4]u8
			hr_frame({hr_text(fmt.bprint(buf[:], r))}, 1.0 / 60)
		}
	}
	for _ in 0 ..< 40 do hr_frame(nil, 1.0 / 60)
	btn := g_send_r
	at := [2]f32{btn.x + btn.w * 0.5, btn.y + btn.h * 0.5}
	for _ in 0 ..< 15 do step({Event{kind = .Mouse_Move, x = at.x, y = at.y}})
	step({Event{kind = .Mouse_Down, x = at.x, y = at.y}})
	p := at
	for i in 1 ..= 44 {
		p = at + pull * ease_out_cubic(f32(i) / 44)
		step({Event{kind = .Mouse_Move, x = p.x, y = p.y}})
	}
	fmt.printf("held: f-%04d\n", hr.n - 1)
	for _ in 0 ..< 16 do step()
	if cancel do for i in 1 ..= 20 {
		p = at + pull * (1 - ease_out_cubic(f32(i) / 20))
		step({Event{kind = .Mouse_Move, x = p.x, y = p.y}})
	}
	fmt.printf("let go: f-%04d\n", hr.n)
	step({Event{kind = .Mouse_Up, x = p.x, y = p.y}})
	if followup && !cancel {
		step()
		live := app_active_store_thread(&g_app)
		live.running = false
		append(&live.messages, Store_Message{from_user = true, text = strings.clone(HS_FOLLOWUP)})
	}
	for _ in 0 ..< 100 do step()
	return home_send_playing() ? 1 : 0
}

HS_FOLLOWUP :: "Also check the signup page"

// `followup`: the first prompt lands, its turn ends, then a follow-up is sent from the composer and
// the daemon echoes it a few frames later. follow-typed.png, follow-NNN.png, follow-after.png.
@(private = "file")
hr_followup :: proc(reduce: bool) -> int {
	hr_type_all()
	hr_frame({Event{kind = .Key_Down, key = .Enter}}, 1.0 / 60)
	for _ in 0 ..< 60 do hr_frame(nil, 1.0 / 60)
	live := app_active_store_thread(&g_app)
	if live == nil {
		fmt.eprintln("render-home-send: no conversation")
		return 1
	}
	live.running = false
	append(&live.messages, Store_Message{text = strings.clone("The styles load from a CDN that sometimes times out; the page renders before it answers.")})
	for _ in 0 ..< 20 do hr_frame(nil, 1.0 / 60)
	for r in HS_FOLLOWUP {
		buf: [4]u8
		hr_frame({hr_text(fmt.bprint(buf[:], r))}, 1.0 / 60)
	}
	for _ in 0 ..< 40 do hr_frame(nil, 1.0 / 60)
	hr_png("follow-typed")
	hr_frame({Event{kind = .Key_Down, key = .Enter}}, 0)
	if reduce do g_hs.reduce = true
	if !home_send_playing() && !g_home_send_off {
		fmt.eprintln("render-home-send: the follow-up didn't move")
		return 1
	}
	for _ in 0 ..< 3 do hr_frame(nil, 1.0 / 60) // the daemon hasn't echoed yet
	hr_png("follow-wait")
	live = app_active_store_thread(&g_app)
	live.running = false
	append(&live.messages, Store_Message{from_user = true, text = strings.clone(HS_FOLLOWUP)})
	hr_frame(nil, 0)
	for ms in ([]int{0, 30, 60, 90, 120, 150, 180, 210, 240, 270, 300, 330, 360, 390, 420}) {
		g_hs.t = f32(ms) / 1000
		hr_frame(nil, 0)
		hr_png(fmt.tprintf("follow-%03d", ms))
	}
	for _ in 0 ..< 3 do hr_frame(nil, 1.0 / 60)
	if home_send_playing() do fmt.eprintln("render-home-send: still playing")
	hr_png("follow-after")
	return 0
}

@(private = "file")
hr_median :: proc(v: []f64) -> f64 {
	slice.sort(v)
	return v[len(v) / 2]
}

// The home at rest, then sends at a paced 120 Hz: GPU per frame of the move against the frames
// after it (the same conversation, nothing moving).
@(private = "file")
hr_time :: proc() -> int {
	rest: [dynamic]f64
	defer delete(rest)
	hr_type_all()
	for _ in 0 ..< 60 {
		hr_frame(nil, 1.0 / 120)
		append(&rest, diri_os_headless_frame_gpu_ms(hr.qc, hr.w, hr.h, &hr.bg))
	}
	fmt.printf("window 3456 x 2234, home with the prompt: GPU median %.3f ms\n", hr_median(rest[:]))
	moving, landed: [dynamic]f64
	defer delete(moving)
	defer delete(landed)
	over := 0
	for round in 0 ..< 8 {
		if round > 0 {
			start_new_chat_home(&g_app, 0)
			g_app.beh.focused_id = ID_COMPOSER_INPUT
			for _ in 0 ..< 4 do hr_frame(nil, 1.0 / 60)
			hr_type_all()
			for _ in 0 ..< 4 do hr_frame(nil, 1.0 / 60)
		}
		hr_frame({Event{kind = .Key_Down, key = .Enter}}, 1.0 / 120)
		_ = diri_os_headless_frame_gpu_ms(hr.qc, hr.w, hr.h, &hr.bg)
		for {
			t0 := time.tick_now()
			hr_frame(nil, 1.0 / 120)
			if !home_send_playing() do break
			gpu := diri_os_headless_frame_gpu_ms(hr.qc, hr.w, hr.h, &hr.bg)
			append(&moving, gpu)
			if gpu > 1000.0 / 120 do over += 1
			if left := 1000.0 / 120 - time.duration_milliseconds(time.tick_since(t0)); left > 0 do time.sleep(time.Duration(left * f64(time.Millisecond)))
		}
		for _ in 0 ..< 20 {
			hr_frame(nil, 1.0 / 120)
			append(&landed, diri_os_headless_frame_gpu_ms(hr.qc, hr.w, hr.h, &hr.bg))
			time.sleep(6 * time.Millisecond)
		}
	}
	report :: proc(name: string, p: []f64) {
		sum: f64
		for v in p do sum += v
		slice.sort(p)
		fmt.printf("%s %4d frames, GPU mean %.3f  median %.3f  p95 %.3f  max %.3f ms\n", name, len(p), sum / f64(len(p)), p[len(p) / 2], p[min(len(p) - 1, int(math.ceil(f64(len(p)) * 0.95)))], p[len(p) - 1])
	}
	report("moving", moving[:])
	report("landed", landed[:])
	fmt.printf("frames over 8.33 ms: %d, memory %.1f MB\n", over, diri_os_footprint_mb())
	return 0
}
