#+build darwin
package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"

// `diri-odin --render-new-year OUT [light] [1x] [video] [reduce] [small] [morning] [chat] [skinN]`: new_year.odin, headless,
// through the real app_frame. HOME is OUT/home.
//   (nothing)  the evening of the 31st: a new chat, a prompt typed and sent, the ball in its header
//   morning    1 January, 10:00: the guests asleep, one of them woken by typing
//   chat       an open conversation: follow-ups, the pile swept, midnight; then the switch in settings
//   video      every frame instead, 60 per second

@(private = "file")
nr: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	out:   string,
	video: bool,
	n:     int,
	most:  i32,
	w, h:  f32,
}

@(private = "file")
nr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", nr.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), nr.qc, nr.w, nr.h, &nr.bg[0]) do fmt.eprintln("render failed:", path)
}

@(private = "file")
nr_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), nr.w, nr.h, 1.0 / 60, nr.quads, nr.cap, &nr.qc, &nr.bg, &dark, &ime)
	nr.most = max(nr.most, nr.qc)
	if nr.video {
		nr_png(fmt.tprintf("f-%04d", nr.n))
		nr.n += 1
	}
}

@(private = "file")
nr_wait :: proc(n: int, name := "", at: ..int) {
	for f in 1 ..= n {
		nr_frame()
		for a in at do if a == f {
			if nr.video do fmt.printf("%s-%02d f-%04d\n", name, f, nr.n - 1)
			else do nr_png(fmt.tprintf("%s-%02d", name, f))
		}
	}
}

@(private = "file")
nr_type :: proc(text: string) {
	for r in text {
		buf: [4]u8
		s := fmt.bprint(buf[:], r)
		ev := Event{kind = .Text, text_len = i32(len(s))}
		copy(ev.text[:], s)
		nr_frame({ev})
		for _ in 0 ..< (r == ' ' ? 6 : 4) do nr_frame()
	}
}

// A daemon that takes the prompt and never answers.
@(private = "file")
nr_daemon :: proc() {
	fds: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &fds) != .OK do return
	flags := posix.fcntl(fds[1], .GETFL)
	posix.fcntl(fds[1], .SETFL, flags | i32(posix.O_Flags{.NONBLOCK}))
	g_app.client.fd = i32(fds[1])
}

new_year_render_main :: proc(args: []string) -> int {
	nr.out = strings.trim_right(args[0], "/")
	if !strings.has_prefix(nr.out, "/") {
		fmt.eprintln("render-new-year: give an absolute OUT")
		return 2
	}
	nr.w, nr.h = slice.contains(args, "small") ? 760 : 1280, slice.contains(args, "small") ? 560 : 800
	wl_mkdir_all(nr.out)
	home := fmt.aprintf("%s/home", nr.out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	if !diri_os_headless_init(slice.contains(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-new-year: Metal unavailable")
		return 1
	}
	nr.quads = diri_os_headless_quad_buf(&nr.cap)
	g_welcome_headless = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	models_bank_publish(models_fixture_bank(context.allocator)) // the chats need models to have logos
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		for &t, i in g_app.client.state.threads do t.model_id = strings.clone(i % 3 == 1 ? "gpt-6.2-sol" : "claude-opus-5-5")
		sync_app_from_daemon(&g_app)
	}
	nr_daemon()
	g_app.dark_mode = !slice.contains(args, "light")
	g_themes.builtin_auto = false
	if slice.contains(args, "reduce") do g_marks_still, g_marks_still_fixed = true, true
	for a in args do if strings.has_prefix(a, "skin") && len(a) == 5 do g_app.skin = Skin_Id(a[4] - '0')
	morning, chat := slice.contains(args, "morning"), slice.contains(args, "chat")
	g_ny.held, g_ny.day, g_ny.hour = true, morning ? 1 : 31, morning ? 10 : 22.5
	select_agent(&g_app, 0)
	for _ in 0 ..< 10 do nr_frame()
	nr.video = slice.contains(args, "video")
	if chat {
		nr_chat()
		fmt.printf("most quads %d\n", nr.most)
		return 0
	}
	start_new_chat_home(&g_app, 0)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	if morning {
		nr_wait(150, "asleep", 60, 150)
		nr_type("Good mor")
		nr_wait(40, "awake", 1, 20)
		nr_wait(60 * 12, "again", 720)
		fmt.printf("most quads %d, still moving at rest: %v\n", nr.most, g_ny.busy)
		return 0
	}
	nr_wait(100, "come", 24, 34, 50, 100)
	nr_wait(200, "home", 200)
	nr_type("Find out why the login")
	nr_wait(1, "typing", 1)
	nr_type(" page loads slowly")
	nr_wait(1, "typed", 1)
	nr_wait(30)
	nr_frame({Event{kind = .Key_Down, key = .Enter}})
	nr_wait(200, "sent", 2, 6, 12, 20, 30, 45, 70, 110, 200)
	ny_step()
	nr_wait(120, "step", 10, 30, 60, 120)
	fmt.printf("most quads %d\n", nr.most)
	return 0
}

@(private = "file")
nr_reply :: proc(text, name: string) {
	live := app_active_store_thread(&g_app)
	if live == nil do return
	send_instant_forget(&g_app.client, live.id) // as if the daemon had it
	live.running = false
	sync_app_from_daemon(&g_app)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	nr_type(text)
	nr_wait(10)
	nr_daemon()
	nr_frame({Event{kind = .Key_Down, key = .Enter}})
	if live = app_active_store_thread(&g_app); live == nil do return
	live.running = false
	have := false
	for m in live.messages do have |= m.text == text
	if !have do append(&live.messages, Store_Message{from_user = true, text = strings.clone(text)})
	nr_wait(150, name, 4, 10, 18, 30, 60, 150)
}

@(private = "file")
nr_chat :: proc() {
	nr_reply("Now do the same for the sign-up page", "one")
	nr_reply("And add a test", "two")
	nr_reply("Thanks", "three")
	box := g_ny.box
	for f in 0 ..< 40 {
		k := wl_smooth(f32(f) / 39)
		nr_frame({Event{kind = .Mouse_Move, x = box.x + box.w * (0.95 - 0.5 * k), y = box.y - 4}})
		if f == 24 && !nr.video do nr_png("sweep")
	}
	nr_wait(100, "swept", 30, 100)
	nr_frame({Event{kind = .Mouse_Move, x = 5, y = 5}})
	g_ny.day, g_ny.hour = 1, 0
	ny_strike()
	nr_wait(60 * 14, "midnight", 60, 180, 400, 840)
	g_app.settings_tab = .Appearance
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	nr_wait(60, "settings", 60)
}
