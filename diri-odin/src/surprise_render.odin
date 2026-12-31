#+build darwin
package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"

// `diri-odin --render-surprise OUT NAME… [light] [1x] [video] [reduce] [small] [long] [words] [draft] [skinN] [time] [settings]`:
// the sends of surprise.odin, headless, through the real app_frame. HOME is OUT/home. NAME: flood, zero, …, or all.
//   (nothing)  NAME-MMM.png: MMM hundredths of a second after Enter, twelve of them, and NAME-after.png
//   video      every frame instead, 60 per second: NAME-f-0000.png …
//   long       a conversation longer than the window; words: a message of several lines
//   draft      the next message is typed meanwhile
//   time       GPU and CPU ms a frame, no PNGs
//   settings   the switch

@(private = "file")
ur: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	out:   string,
	w, h:  f32,
	live:  bool,
}

@(private = "file")
ur_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", ur.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), ur.qc, ur.w, ur.h, &ur.bg[0]) do fmt.eprintln("render failed:", path)
}

@(private = "file")
ur_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	ur.live = app_frame(raw_data(events), i32(len(events)), ur.w, ur.h, 1.0 / 60, ur.quads, ur.cap, &ur.qc, &ur.bg, &dark, &ime)
}

@(private = "file")
ur_text :: proc(r: rune) {
	buf: [4]u8
	s := fmt.bprint(buf[:], r)
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	ur_frame({ev})
}

@(private = "file")
ur_daemon :: proc() { // one that takes the prompt and never answers
	fds: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &fds) != .OK do return
	flags := posix.fcntl(fds[1], .GETFL)
	posix.fcntl(fds[1], .SETFL, flags | i32(posix.O_Flags{.NONBLOCK}))
	g_app.client.fd = i32(fds[1])
}

@(private = "file")
UR_SHORT := [?]string{"And make the header follow along", "Now do the same for the sign-up page", "Looks right, ship it", "Can you add a test for that?", "Try it on a phone too", "Shorter, please", "What happens when it is offline?", "Keep the old one as a fallback", "Do the footer next", "One more pass over the colours"}
@(private = "file")
UR_WORDS :: "The sign-up page has the same problem: after a wrong password it sends people to the start page and forgets where they came from. Keep the address they asked for, send them there once they are in, and add a test with a wrong password first."

surprise_render_main :: proc(args: []string) -> int {
	ur.out = strings.trim_right(args[0], "/")
	if !strings.has_prefix(ur.out, "/") {
		fmt.eprintln("render-surprise: give an absolute OUT")
		return 2
	}
	has :: proc(args: []string, s: string) -> bool { return slice.contains(args, s) }
	ur.w, ur.h = has(args, "small") ? 760 : 1280, has(args, "small") ? 560 : 800
	wl_mkdir_all(ur.out)
	home := fmt.aprintf("%s/home", ur.out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	if !diri_os_headless_init(has(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-surprise: Metal unavailable")
		return 1
	}
	ur.quads = diri_os_headless_quad_buf(&ur.cap)
	g_welcome_headless = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	models_bank_publish(models_fixture_bank(context.allocator))
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	ur_daemon()
	g_app.dark_mode = !has(args, "light")
	g_themes.builtin_auto = false
	g_marks_still, g_marks_still_fixed = has(args, "reduce"), true
	g_xm = {held = true} // the same on any day of the year
	g_ny.off = true
	for a in args do if strings.has_prefix(a, "skin") && len(a) > 4 {
		n := 0
		for c in a[4:] do n = n * 10 + int(c - '0')
		g_app.skin = Skin_Id(n)
	}
	if has(args, "settings") {
		g_app.settings_tab = .Appearance
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
		for _ in 0 ..< 60 do ur_frame()
		ur_png("settings")
		return 0
	}
	bad := 0
	for name, k in SUR_NAMES do if has(args, name) || has(args, "all") do bad += ur_one(k, name, args)
	return bad
}

@(private = "file")
ur_one :: proc(k: Sur_Kind, name: string, args: []string) -> int {
	has :: proc(args: []string, s: string) -> bool { return slice.contains(args, s) }
	select_agent(&g_app, find_agent_idx_by_id(&g_app, fmt.tprintf("t-wave-%d", int(k) % 6 + 1)))
	live := app_active_store_thread(&g_app)
	if live == nil do return 1
	for m in live.messages[2:] do delete(m.text)
	resize(&live.messages, 2)
	if has(args, "long") do for i in 0 ..< 7 {
		append(&live.messages, Store_Message{from_user = true, text = strings.clone(UR_SHORT[i])})
		append(&live.messages, Store_Message{text = strings.clone("Done. The change is small: the same rule now covers both places, and there is a test for each. I also removed an old copy of it that nothing used any more.")})
	}
	send_instant_forget(&g_app.client, live.id) // as if the daemon had the last one
	live.running = false
	sync_app_from_daemon(&g_app)
	ur_daemon()
	sur_end()
	g_sur.always, g_sur.fixed, g_sur.next, g_sur.wait, g_sur.rolled = true, true, k, 0, true
	g_sur.seed = 77 + u32(k)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	for _ in 0 ..< 40 do ur_frame()
	text := has(args, "words") ? UR_WORDS : UR_SHORT[int(k)]
	for r in text do ur_text(r)
	t0 := time.tick_now()
	for !diri_os_surprise_ready() && time.duration_seconds(time.tick_since(t0)) < 20 do time.sleep(2 * time.Millisecond)
	made := time.duration_milliseconds(time.tick_since(t0))
	for _ in 0 ..< 20 do ur_frame()
	ur_frame({Event{kind = .Key_Down, key = .Enter}})
	live = app_active_store_thread(&g_app)
	if live == nil do return 1
	live.running = false
	have := false
	for m in live.messages do have |= m.text == text
	if !have do append(&live.messages, Store_Message{from_user = true, text = strings.clone(text)})

	frames := int(sur_dur_of(k) * 60) + 2
	gpu, cpu: [dynamic]f64
	defer delete(gpu)
	defer delete(cpu)
	draft := "and then the settings page too, thanks"
	began, bytes, most := false, i32(0), 0
	for f in 0 ..< frames {
		s := time.tick_now()
		if has(args, "draft") && f > 20 && f % 5 == 0 && f / 5 - 5 < 30 do ur_text(rune(draft[f / 5 - 5]))
		else do ur_frame()
		append(&cpu, time.duration_milliseconds(time.tick_since(s)))
		began |= g_sur.on
		if has(args, "time") {
			append(&gpu, diri_os_headless_frame_gpu_ms(ur.qc, ur.w, ur.h, &ur.bg))
			bytes = max(bytes, diri_os_surprise_bytes())
			most = max(most, len(g_sur.inst) * 4)
		} else if has(args, "video") do ur_png(fmt.tprintf("%s-f-%04d", name, f))
		else if f % (frames / 12) == frames / 24 do ur_png(fmt.tprintf("%s-%03d", name, f * 100 / 60))
	}
	for _ in 0 ..< 4 do ur_frame()
	if !has(args, "time") do ur_png(fmt.tprintf("%s-after", name))
	if has(args, "time") {
		slice.sort(gpu[:])
		slice.sort(cpu[:])
		n := len(gpu)
		fmt.printf("%-8s GPU ms: median %.2f p95 %.2f max %.2f   CPU ms: median %.2f p95 %.2f max %.2f   pictures %.1f MB, particles %d KB, programs waited for %.0f ms\n", name, gpu[n / 2], gpu[n * 95 / 100], gpu[n - 1], cpu[n / 2], cpu[n * 95 / 100], cpu[n - 1], f64(bytes) / 1e6, most / 1024, made)
	}
	left := diri_os_surprise_bytes()
	fmt.printf("%s: %s, afterwards on %v, held %d bytes\n", name, began ? "played" : "DID NOT PLAY", g_sur.on, left)
	return began && !g_sur.on && left == 0 || !began && g_marks_still ? 0 : 1
}
