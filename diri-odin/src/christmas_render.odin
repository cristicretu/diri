#+build darwin
package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"

// `diri-odin --render-christmas OUT [light] [1x] [video] [reduce] [right] [more]`: the snow and the lights
// (christmas.odin), headless, through the real app_frame. HOME is OUT/home.
//   home-N.png    a new chat, N seconds after it opened; two other chats are working
//   typed.png     a prompt typed through the snow
//   sent-N.png    N frames after Enter
//   chat.png      an open conversation; settings.png: the switch
//   more          instead of all that: the pointer brushes the snow, a prompt with mentions is typed and
//                 sent, two follow-ups are sent, an agent finishes, a chat is closed
//   video         every frame of all that instead, 60 per second

@(private = "file")
xr: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	out:   string,
	video: bool,
	n:     int,
	most:  i32,
}

@(private = "file")
xr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", xr.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), xr.qc, 1280, 800, &xr.bg[0]) do fmt.eprintln("render failed:", path)
}

@(private = "file")
xr_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), 1280, 800, 1.0 / 60, xr.quads, xr.cap, &xr.qc, &xr.bg, &dark, &ime)
	xr.most = max(xr.most, xr.qc)
	if xr.video {
		xr_png(fmt.tprintf("f-%04d", xr.n))
		xr.n += 1
	}
}

@(private = "file")
xr_still :: proc(name: string) {
	if !xr.video do xr_png(name)
	else do fmt.printf("%s f-%04d\n", name, xr.n - 1)
}

// A daemon that takes the prompt and never answers. The app gives up on it after a while.
@(private = "file")
xr_daemon :: proc() {
	fds: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &fds) != .OK do return
	flags := posix.fcntl(fds[1], .GETFL)
	posix.fcntl(fds[1], .SETFL, flags | i32(posix.O_Flags{.NONBLOCK}))
	g_app.client.fd = i32(fds[1])
}

christmas_render_main :: proc(args: []string) -> int {
	xr.out = strings.trim_right(args[0], "/")
	if !strings.has_prefix(xr.out, "/") {
		fmt.eprintln("render-christmas: give an absolute OUT")
		return 2
	}
	wl_mkdir_all(xr.out)
	home := fmt.aprintf("%s/home", xr.out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	if !diri_os_headless_init(slice.contains(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-christmas: Metal unavailable")
		return 1
	}
	xr.quads = diri_os_headless_quad_buf(&xr.cap)
	g_welcome_headless = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	xr_daemon()
	g_app.dark_mode = !slice.contains(args, "light")
	g_themes.builtin_auto = false
	if slice.contains(args, "reduce") do g_marks_still, g_marks_still_fixed = true, true
	if slice.contains(args, "right") do g_app.sidebar_side, g_app.sidebar_side_sp = .Right, spring_init(1)
	g_xm.held, g_xm.on = true, true
	if g_marks_still do xm_snowed()
	select_agent(&g_app, 0)
	for _ in 0 ..< 10 do xr_frame()
	xr.video = slice.contains(args, "video")

	start_new_chat_home(&g_app, 0)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	if slice.contains(args, "more") do return xr_more()
	for f in 0 ..< 60 * 9 {
		if f == 60 do xr_work(1)
		if f == 60 * 3 do xr_work(4)
		xr_frame()
		if f == 20 do xr_still("home-0")
		if f == 60 * 3 + 40 do xr_still("home-3")
	}
	xr_still("home-9")
	xr_type("Find out why the login page sometimes loads without styles", 30)
	for _ in 0 ..< 40 do xr_frame()
	xr_still("typed")
	xr_frame({Event{kind = .Key_Down, key = .Enter}})
	for f in 1 ..= 80 {
		xr_frame()
		if f == 6 || f == 14 || f == 24 || f == 36 || f == 80 do xr_still(fmt.tprintf("sent-%02d", f))
	}
	if xr.video do return 0
	select_agent(&g_app, 0)
	xm_snowed()
	for _ in 0 ..< 60 do xr_frame()
	xr_still("chat")
	g_app.settings_tab = .Appearance
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	for _ in 0 ..< 60 do xr_frame()
	xr_still("settings")
	fmt.printf("most quads %d\n", xr.most)
	return 0
}

@(private = "file")
xr_type :: proc(text: string, still_at := -1) {
	for r, i in text {
		buf: [4]u8
		s := fmt.bprint(buf[:], r)
		ev := Event{kind = .Text, text_len = i32(len(s))}
		copy(ev.text[:], s)
		xr_frame({ev})
		for _ in 0 ..< (r == ' ' ? 5 : 3) do xr_frame()
		if i == still_at do xr_still("typing")
	}
}

@(private = "file")
xr_wait :: proc(n: int, name := "", at: ..int) {
	for f in 1 ..= n {
		xr_frame()
		for a in at do if a == f do xr_still(fmt.tprintf("%s-%02d", name, f))
	}
}

@(private = "file")
xr_more :: proc() -> int {
	models_bank_publish(models_fixture_bank(context.allocator)) // a mention needs a model to name
	xm_snowed()
	xr_work(1)
	xr_work(4)
	xr_wait(100)
	box := g_xm.box
	for f in 0 ..< 46 { // across, faster in the middle
		k := wl_smooth(f32(f) / 45)
		xr_frame({Event{kind = .Mouse_Move, x = box.x + box.w * (0.62 + 0.30 * k), y = box.y - 3 - 30 * wl_smooth((f32(f) - 40) / 5)}})
		if f == 24 do xr_still("brush")
	}
	xr_wait(50)
	xr_type("Ask @codex")
	xr_type(" ")
	xr_wait(40, "hat", 1, 6, 10, 14, 20, 30)
	xr_type("to read @src/login.ts ")
	xr_wait(50, "bow", 1, 6, 10, 16, 40)
	xr_type("with ")
	xr_type(composer_context_attach_thread("t-wave-2", "Update the API docs", context.allocator))
	xr_type(" ")
	xr_wait(50, "chat", 1, 40)
	field_clear(&g_app.composer_field) // with an agent in it, it would go to that agent
	xr_wait(20)
	xr_type("Read @src/login.ts and fix the redirect")
	xr_wait(30)
	xr_frame({Event{kind = .Key_Down, key = .Enter}})
	xr_wait(100, "throw", 2, 4, 6, 8, 12, 16, 20, 24, 27, 28, 30, 33, 38, 44, 52, 70)
	xr_reply("Now do the same for the sign-up page", "reply")
	xr_reply("The sign-up page has the same problem: after a wrong password it sends people to the start page and forgets where they came from. Keep the address they asked for, send them there once they are in, and add a test that goes through both pages with a wrong password first.", "long")
	if len(g_app.client.state.threads) > 2 {
		for &th in g_app.client.state.threads do if th.id == "t-wave-2" do th.running = false
		sync_app_from_daemon(&g_app)
	}
	xr_wait(110, "run", 10, 20, 30, 40, 55, 80)
	if i := find_agent_idx_by_id(&g_app, "t-wave-4"); i >= 0 do sbg_settle(&g_app, i, true)
	xr_wait(110, "drop", 6, 14, 22, 30, 60)
	return 0
}

// A follow-up in the open chat, which takes it at once.
@(private = "file")
xr_reply :: proc(text, name: string) {
	live := app_active_store_thread(&g_app)
	if live == nil do return
	send_instant_forget(&g_app.client, live.id) // as if the daemon had it: else a slow film times it out
	live.running = false
	sync_app_from_daemon(&g_app)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	video := xr.video
	xr.video = false // the typing isn't the point
	xr_type(text)
	xr.video = video
	xm_snowed()
	xr_wait(20)
	xr_daemon()
	xr_frame({Event{kind = .Key_Down, key = .Enter}})
	if live = app_active_store_thread(&g_app); live == nil do return
	live.running = false
	append(&live.messages, Store_Message{from_user = true, text = strings.clone(text)})
	xr_wait(90, name, 2, 4, 8, 14, 20, 26, 28, 30, 36, 48, 60)
}

@(private = "file")
xr_work :: proc(i: int) {
	if i >= len(g_app.client.state.threads) do return
	g_app.client.state.threads[i].running = true
	sync_app_from_daemon(&g_app)
}
