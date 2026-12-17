package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "../sysport/posix"

// Text selection and ⌘D launches in a split, through the real app_frame (headless Metal) with mouse
// events. A scratch HOME; the host is a name with no connection behind it. DIRI_SPLIT_SELECT_PNG=<dir>
// also writes the frames.

SS_W :: f32(1280)
SS_H :: f32(800)

@(private = "file")
g_sel: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
	shots: int,
}

@(private = "file")
sel_frame :: proc(events: ..Event) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), SS_W, SS_H, 1.0 / 60, g_sel.quads, g_sel.qcap, &g_sel.qc, &g_sel.bg, &dark, &ime)
}

@(private = "file")
sel_shot :: proc(name: string) {
	if len(g_sel.png) == 0 do return
	bg := g_sel.bg
	bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", g_sel.png, name), g_sel.qc, SS_W, SS_H, &bg[0])
}

// Press at (x0, y0), drag to (x1, y1) and let go, writing a frame per step.
@(private = "file")
sel_drag :: proc(name: string, x0, y0, x1, y1: f32, release := true) {
	STEPS :: 12
	sel_frame(Event{kind = .Mouse_Move, x = x0, y = y0})
	sel_shot(fmt.tprintf("%s-%02d", name, 0))
	sel_frame(Event{kind = .Mouse_Down, x = x0, y = y0, key = Key_Code(1)})
	for i in 1 ..= STEPS {
		k := f32(i) / STEPS
		sel_frame(Event{kind = .Mouse_Move, x = x0 + (x1 - x0) * k, y = y0 + (y1 - y0) * k})
		sel_shot(fmt.tprintf("%s-%02d", name, i))
	}
	if !release do return
	sel_frame(Event{kind = .Mouse_Up, x = x1, y = y1})
	for _ in 0 ..< 3 do sel_frame()
	sel_shot(fmt.tprintf("%s-%02d", name, STEPS + 1))
}

@(private = "file")
sel_text :: proc() -> string {
	return words_extract_selected_text(&g_app.words_wi, &g_app.words_sel, context.temp_allocator)
}

// The last line on screen with the word `word` in it (the text is drawn word by word).
@(private = "file")
sel_line :: proc(word: string) -> (r: Rect, text: string, ok: bool) {
	wi := &g_app.words_wi
	at := -1
	for i in 0 ..< wi.run_count {
		run := wi.runs[i]
		if run.text == word && run.r.y > wi.clip_vp.y + 60 && run.r.y + run.r.h < wi.clip_vp.y + wi.clip_vp.h - 60 do at = i
	}
	if at < 0 do return
	r = wi.runs[at].r
	b := strings.builder_make() // the caller's: a frame frees the temp allocator
	for i in 0 ..< wi.run_count {
		run := wi.runs[i]
		if abs(run.r.y - r.y) > 1 do continue
		x1 := max(r.x + r.w, run.r.x + run.r.w)
		r.x = min(r.x, run.r.x)
		r.w = x1 - r.x
		strings.write_string(&b, run.text)
	}
	return r, strings.to_string(b), true
}

@(private = "file")
sel_state_json :: proc(home: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	now := diri_now_unix()
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"parser","path":"%s/parser"}}],"threads":[`, home)
	for title, ti in ([3]string{"Fix the table parser", "Cache the wrapped heights", "Release notes"}) {
		if ti > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"sel-%d","group_idx":0,"title":"%s","cwd":"%s/parser","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, ti, title, home, now - i64(ti) * 60)
		for k in 0 ..< 9 {
			if k > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, `{"from_user":true,"model_id":"claude-opus-5-5","text":"Why does the last row go missing?","steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":`)
			json_write_str(&b, "The parser keeps a table of open blocks and closes them when the indentation drops.\n\nA file without a newline at the end never closes its last block, so the final row is read and then thrown away.\n\nClosing every open block at the end of the file keeps it.")
			strings.write_string(&b, `,"steps":[]}`)
		}
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

@(test)
test_split_select_and_host_launch :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/split-select-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/parser", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)

	saved_remote := g_remote
	g_remote = {no_persist = true, booted = true}
	cn := new(Remote_Conn)
	cn.state = .Online
	wake: [2]posix.FD
	if !testing.expect(t, posix.pipe(&wake) == .OK) do return
	cn.wake_r, cn.wake_w = wake[0], wake[1]
	append(&g_remote.hosts, Remote_Host_Entry{name = "devbox"})
	append(&g_remote.conns, cn)
	append(&g_remote.list_seen, 0)
	defer {
		for i in 0 ..< MAX_TERM_SESSIONS {
			if g_app.terms[i] == nil do continue
			term_session_destroy(g_app.terms[i])
			g_app.terms[i] = nil
		}
		g_app.agent_count = 0
		g_app.active_agent = -1
		g_app.split_home_draft = 0
		g_app.splits = {}
		g_app.words_sel = {}
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for &c in g_split_h_cache {
			chat_height_cache_destroy(&c)
			c = {}
		}
		for c in cn.cmds do if c.kind == .Attach do posix.close(posix.FD(c.mux_fd))
		posix.close(wake[0])
		posix.close(wake[1])
		g_remote = saved_remote
		diri_os_wake_owner_only(false)
	}
	g_sel.png = os.get_env("DIRI_SPLIT_SELECT_PNG", context.allocator)
	defer {delete(g_sel.png); g_sel.png = ""}

	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)sel_state_json(home)) == nil) do return
	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sel.quads = diri_os_headless_quad_buf(&g_sel.qcap)

	// A chat beside a shell on the host, the chat focused and read at its end.
	shell := remote_spawn(&g_app, 0, .Shell, 0)
	if !testing.expect(t, shell >= 0) do return
	shell_id := strings.clone(agent_id(&g_app.agents[shell]))
	defer delete(shell_id)
	ts := app_term_for_agent(&g_app, shell)
	if !testing.expect(t, ts != nil, "shell attached") do return
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "sel-0"))
	testing.expect(t, split_put(&g_app, find_agent_idx_by_id(&g_app, shell_id), g_app.active_agent, .Right))
	si := split_active_index(&g_app)
	if !testing.expect(t, si >= 0) do return
	for _ in 0 ..< 10 do sel_frame()
	term_feed(ts, transmute([]u8)string("\x1b[32mdev@devbox\x1b[0m:~/parser$ make test\r\n41 passed, 1 failed\r\n\x1b[32mdev@devbox\x1b[0m:~/parser$ "))
	focus_split_pane(&g_app, si, 0)
	for _ in 0 ..< 20 do sel_frame()
	sc := &g_app.split_vis.pane_scrolls[0]
	testing.expect(t, sc.offset > 300, "the chat is scrolled")

	// 1. A drag selects the words under it.
	line, text, ok := sel_line("newline")
	defer delete(text)
	if !testing.expect(t, ok, "paragraph on screen") do return
	y := line.y + line.h * 0.5
	sel_drag("chat", line.x - 2, y, line.x + line.w + 2, y)
	testing.expect_value(t, sel_text(), text)
	testing.expect(t, g_msg_act.hit_count > 0, "Quote / Copy / Read aloud is up")

	// 2. Holding the drag at the top edge scrolls this pane and keeps selecting.
	vp := g_app.split_vis.pane_vp_rects[0]
	off := sc.offset
	sel_drag("edge", line.x + 40, y, line.x + 40, vp.y + 4, release = false)
	for _ in 0 ..< 30 do sel_frame()
	testing.expectf(t, sc.offset < off - 60, "scrolled up (%.0f -> %.0f)", off, sc.offset)
	testing.expect(t, len(sel_text()) > len(text) * 2, "selected more on the way")
	sel_frame(Event{kind = .Mouse_Up, x = line.x + 40, y = vp.y + 4})

	// 3. The other pane is focused: one drag focuses it and selects.
	tpr := g_app.split_vis.pane_rects[1]
	tm := term_compute_viewport_metrics(Rect{tpr.x, tpr.y + 44, tpr.w, tpr.h - 44})
	tx := tpr.x + 14
	ty := tm.oy + 1.5 * tm.cell_h // the second row, whatever the font's line height
	sel_drag("term", tx, ty, tx + 110, ty)
	testing.expect_value(t, g_app.active_agent, find_agent_idx_by_id(&g_app, shell_id))
	tsel := term_extract_selected_text(ts, context.temp_allocator)
	testing.expectf(t, strings.contains(tsel, "passed"), "terminal text selected (%q)", tsel)
	focus_split_pane(&g_app, si, 0) // a chat says where its words are while it is the focused pane
	sc.offset = max(0, sc.content_h - vp.h)
	for _ in 0 ..< 2 do sel_frame()
	line2, text2, ok2 := sel_line("newline")
	focus_split_pane(&g_app, si, 1)
	for _ in 0 ..< 2 do sel_frame()
	defer delete(text2)
	if !testing.expect(t, ok2, "paragraph on screen") do return
	sel_drag("back", line2.x - 2, line2.y + line2.h * 0.5, line2.x + line2.w + 2, line2.y + line2.h * 0.5)
	testing.expect_value(t, g_app.active_agent, find_agent_idx_by_id(&g_app, "sel-0"))
	testing.expect(t, len(sel_text()) > 20, "one drag into the chat selects")

	// 4. ⌘D, then Terminal with the host chosen: the shell takes the empty pane.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "sel-1"))
	testing.expect(t, split_open_draft(&g_app, .Row))
	g_remote.machine = 1
	for _ in 0 ..< 20 do sel_frame()
	sel_shot("launch-0")
	dsi := split_active_index(&g_app)
	count := g_app.agent_count
	execute_launcher_item(&g_app, Launcher_Item{kind = .Terminal, id = "tool:terminal"}, g_app.new_chat_group, false)
	nt := app_term_for_agent(&g_app, g_app.active_agent)
	for _ in 0 ..< 3 do sel_frame()
	if nt != nil do term_feed(nt, transmute([]u8)string("\x1b[32mdev@devbox\x1b[0m:~/parser$ "))
	for _ in 0 ..< 20 do sel_frame()
	sel_shot("launch-1")
	testing.expect_value(t, g_app.agent_count, count + 1)
	testing.expect_value(t, split_active_index(&g_app), dsi)
	sp := &g_app.splits[dsi]
	testing.expect_value(t, sp.pane_count, 2)
	testing.expect(t, !split_is_draft(sp, 1), "the pane holds the shell")
	testing.expect_value(t, sp.panes[1], g_app.active_agent)
	testing.expect(t, remote_agent_is(&g_app.agents[g_app.active_agent]), "on the host")

	// 5. Asked for in a split from a chat on its own: beside it, on the host too.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "sel-2"))
	execute_launcher_item(&g_app, Launcher_Item{kind = .Terminal, id = "tool:terminal"}, 0, true)
	ssi := split_active_index(&g_app)
	if testing.expect(t, ssi >= 0, "opened in a split") {
		testing.expect_value(t, g_app.splits[ssi].panes[0], find_agent_idx_by_id(&g_app, "sel-2"))
	}
}
