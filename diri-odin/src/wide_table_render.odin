package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-wide-table OUT [light]`: a reply with a five-column table, headless,
// through the real app_frame. HOME is OUT/home.
//   wide.png         a wide window: the table reaches past the reading column and shows every column
//   narrow.png       a narrow window: the table keeps readable columns and scrolls sideways
//   scrolled.png     the narrow window after a sideways swipe over the table, pointer on it

@(private = "file")
Tr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
tr_r: Tr

@(private = "file")
tr_frame :: proc(events: []Event, dt: f32) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), tr_r.w, tr_r.h, dt, tr_r.quads, tr_r.cap, &tr_r.qc, &tr_r.bg, &dark, &ime)
}

@(private = "file")
tr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", tr_r.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), tr_r.qc, tr_r.w, tr_r.h, &tr_r.bg[0]) do fmt.eprintln("render failed:", path)
}

@(private = "file")
tr_settle :: proc(events: []Event = nil) {
	tr_frame(events, 1.0 / 60)
	for _ in 0 ..< 60 do tr_frame(nil, 1.0 / 60)
}

WIDE_TABLE_REPLY :: "Here is where each fix stands.\n\n| Linear | PR | What it does | Base | Cancel the ticket? |\n|---|---|---|---|---|\n| [PRD-11038](https://example.com/1) Mobile chat input floats | [#15034](https://example.com/p1) | On mobile web the composer stays at the bottom when the keyboard opens and closes. The scroll-to-bottom button no longer covers answer text. | main | No. It closes when the PR merges. Review carefully, because it changes the mobile viewport setting for every page. |\n| [PRD-11011](https://example.com/2) iOS attachments look old | [#15035](https://example.com/p2) | Images and files sent from iOS show as the new attachment cards on web instead of inline. | alpha | No. It needs design sign-off first. |\n| [PRD-11009](https://example.com/3) Sidebar toggle flashes | [#15036](https://example.com/p3) | Opening or closing the sidebar no longer re-renders the whole app: 1,828 → 14 renders. | alpha | No. This PR closes the ticket. |\n\nThe two on `alpha` can merge together."

wide_table_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-wide-table: give an absolute OUT")
		return 2
	}
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wide_table_fixture(home)
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-wide-table: Metal unavailable")
		return 1
	}
	tr_r.quads = diri_os_headless_quad_buf(&tr_r.cap)
	tr_r.out = out
	g_welcome_headless = true
	app_init()
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = !slice.contains(args, "light")
	g_themes.builtin_auto = false
	g_app.sidebar_open = false
	for i in 0 ..< g_app.agent_count {
		a := &g_app.agents[i]
		if string(a.id_buf[:a.id_len]) == "t-table-1" do select_agent(&g_app, i)
	}

	tr_r.w, tr_r.h = 1500, 760
	tr_settle()
	tr_png("wide")

	tr_r.w, tr_r.h = 900, 760
	tr_settle()
	tr_png("narrow")

	at := Event{kind = .Mouse_Move, x = 420, y = 260}
	tr_settle({at})
	for _ in 0 ..< 12 do tr_frame({Event{kind = .Scroll, x = at.x, y = at.y, dx = -40}}, 1.0 / 60)
	tr_settle({at})
	tr_png("scrolled")
	return 0
}

@(private = "file")
wide_table_fixture :: proc(home: string) {
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if os.exists(path) do return
	wave_fixture(home)
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	if !store_state_load(path, &st) do return
	now := now_unix_ms() / 1000
	t := Store_Thread{
		id         = strings.clone("t-table-1"),
		kind       = strings.clone("chat"),
		group_idx  = 1,
		title      = strings.clone("Open fixes"),
		cwd        = fmt.aprintf("%s/code/website", home),
		updated_at = now - 30,
		live_from  = -1,
	}
	append(&t.messages, Store_Message{from_user = true, text = strings.clone("Which of the open fixes can I cancel tickets for?"), started_at = now - 200})
	append(&t.messages, Store_Message{text = strings.clone(WIDE_TABLE_REPLY), started_at = now - 150, worked_secs = 41})
	append(&st.threads, t)
	_ = store_state_save_atomic(path, &st)
}
