#+build darwin
package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-message-note OUT [light]`: a note from selected text (message_note.odin), headless,
// through the real app_frame with a real drag and a real click on Note. HOME is OUT/home.
// 1-selected.png, 2-hover.png, 3-note.png, 4-named.png (typed over its title).

@(private = "file")
MN_REPLY :: "The retry now waits longer after each failure, with a little randomness so clients don't all come back at once.\n\n## Before you ship it\n\nThree things are **not** covered by the tests, so check them by hand:\n\n- Stop the queue while a job sleeps. It should end within a second.\n- Send a bad key. `retry()` must give up at once, see [the error list](https://example.com/errors).\n- Watch the log for a minute under load.\n\n```ts\nawait retry(sync, { tries: 5 })\n```\n\nFive attempts take about eight seconds at worst."

@(private = "file")
MN_W :: f32(1240)
@(private = "file")
MN_H :: f32(760)

@(private = "file")
mn: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	out:   string,
}

@(private = "file")
mn_frame :: proc(events: ..Event) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	g_app.clock_start_s = diri_os_frame_time() - g_app.elapsed_sec - 1.0 / 120
	_ = app_frame(raw_data(events), i32(len(events)), MN_W, MN_H, 1.0 / 120, mn.quads, mn.cap, &mn.qc, &mn.bg, &dark, &ime)
}

@(private = "file")
mn_settle :: proc(n := 90) {for _ in 0 ..< n do mn_frame()}

@(private = "file")
mn_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", mn.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), mn.qc, MN_W, MN_H, &mn.bg[0]) do fmt.eprintln("render failed:", path)
}

@(private = "file")
mn_run :: proc(word: string) -> Rect {
	wi := &g_app.words_wi
	for r in wi.runs[:wi.run_count] do if strings.contains(r.text, word) do return r.r
	fmt.eprintln("render-message-note: not on screen:", word)
	return {}
}

message_note_render_main :: proc(args: []string) -> int {
	mn.out = strings.trim_right(args[0], "/")
	if !strings.has_prefix(mn.out, "/") {
		fmt.eprintln("render-message-note: give an absolute OUT")
		return 2
	}
	home := fmt.aprintf("%s/home", mn.out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-message-note: Metal unavailable")
		return 1
	}
	diri_os_clipboard_use_private(true)
	defer diri_os_clipboard_use_private(false)
	mn.quads = diri_os_headless_quad_buf(&mn.cap)
	g_welcome_headless = true
	app_init()
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		for &t in g_app.client.state.threads do if t.id == "t-wave-3" {
			t.title = strings.clone("Retry with backoff")
			t.messages[0].text = strings.clone("Make the job retry back off.")
			t.messages[1].text = strings.clone(MN_REPLY)
		}
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = !slice.contains(args, "light")
	g_themes.builtin_auto = false
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-wave-3"))
	mn_settle(120)

	a, b := mn_run("Before"), mn_run("minute")
	x0, y0, x1, y1 := a.x + 1, a.y + 8, MN_W - 30, b.y + 8
	mn_frame(Event{kind = .Mouse_Move, x = x0, y = y0})
	mn_frame(Event{kind = .Mouse_Down, x = x0, y = y0, key = Key_Code(1)})
	for i in 1 ..= 6 do mn_frame(Event{kind = .Mouse_Move, x = x0 + (x1 - x0) * f32(i) / 6, y = y0 + (y1 - y0) * f32(i) / 6})
	mn_frame(Event{kind = .Mouse_Up, x = x1, y = y1})
	mn_settle()
	mn_png("1-selected")
	r: Rect
	for h in g_msg_act.hits[:g_msg_act.hit_count] do if h.act == .Sel_Note do r = h.r
	if r.w <= 0 {
		fmt.eprintln("render-message-note: no Note in the bar")
		return 1
	}
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	mn_frame(Event{kind = .Mouse_Move, x = x, y = y})
	mn_settle(30)
	mn_png("2-hover")
	mn_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}, Event{kind = .Mouse_Up, x = x, y = y})
	mn_settle()
	mn_png("3-note")
	for c in "Check" do mn_frame(Event{kind = .Text, text_len = 1, text = {0 = u8(c)}})
	mn_settle()
	mn_png("4-named")
	return 0
}
