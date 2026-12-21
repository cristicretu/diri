package diri

// The Changes pane's selection, driven with real pointer events: the "+" follows the pointer, a drag
// from the "+" comments on a range, a drag in the code selects characters, a double-click a word,
// and a file header copies its path. DIRI_DIFF_SELECT_PNG=<dir> also writes screenshots.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
Ds_F :: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
}

@(private = "file")
DS_W :: f32(1440)
@(private = "file")
DS_H :: f32(720)

@(private = "file")
ds_step :: proc(f: ^Ds_F, events: ..Event) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), DS_W, DS_H, 1.0 / 60, f.quads, f.qcap, &f.qc, &f.bg, &dark, &ime)
}

@(private = "file")
ds_shot :: proc(f: ^Ds_F, name: string) {
	if len(f.png) == 0 do return
	for _ in 0 ..< 3 do ds_step(f)
	b := f.bg
	b[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", f.png, name), f.qc, DS_W, DS_H, &b[0])
}

// The row showing patch line `text` (unified layout), and its middle y on screen.
@(private = "file")
ds_row :: proc(text: string) -> (ri: int, y: f32) {
	v := &g_dv
	for row, i in v.rows {
		if row.kind != .Line || v.res.patch.lines[row.a].text != text do continue
		return i, v.body_r.y + v.row_y[i] - scroll_shown(&v.scroll) + row.h * 0.5
	}
	return -1, 0
}

// The x of display column `col` in the code.
@(private = "file")
ds_col_x :: proc(col: int) -> f32 {
	return g_dv.code_x - g_dv.hscroll + f32(col) * g_dv.mw + 1
}

@(private = "file")
ds_press :: proc(f: ^Ds_F, x, y: f32, clicks := 1) {
	ds_step(f, Event{kind = .Mouse_Move, x = x, y = y})
	ds_step(f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(clicks)})
}

@(private = "file")
ds_drag :: proc(f: ^Ds_F, x, y: f32) {
	ds_step(f, Event{kind = .Mouse_Move, x = x, y = y})
}

@(private = "file")
ds_release :: proc(f: ^Ds_F, x, y: f32) {
	ds_step(f, Event{kind = .Mouse_Up, x = x, y = y})
}

@(test)
test_diff_review_selection_events :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)

	home := fmt.aprintf("%s/../build/test-homes/diff-select-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_DIFF_SELECT_PNG", context.allocator)
	defer if has_png do delete(png)
	if has_png do _ = os.make_directory_all(png)
	defer {
		diri_os_clipboard_use_private(false)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		diff_find_close(&g_df)
		diff_git_cancel_input()
		diff_git_status_free(&g_dga.status)
		g_dga.cwd_len = 0
		diff_comments_clear(&g_diff_comments)
		clear(&g_dv.collapsed)
		g_dv.sel = {}
		g_dv.editing = false
		g_dv.plus_drag = false
		g_dv.copied_t = 0
		g_dv.mode = .Changes
		g_dv.scope = .Uncommitted
		g_dv.cwd_len = 0
		g_dv.tid_len = 0
		g_dv.res = nil
	}

	diri_os_wake_owner_only(true)
	diri_os_clipboard_use_private(true)
	os.set_env("HOME", home)
	prev_data_dir := g_test_data_dir
	data_dir := fmt.aprintf("%s/.diri-odin", home) // the comments start empty (heap: app_frame frees temp)
	g_test_data_dir = data_dir
	defer {g_test_data_dir = prev_data_dir; delete(data_dir)}

	repo := fmt.aprintf("%s/demo", home)
	defer delete(repo)
	_ = os.make_directory_all(fmt.tprintf("%s/src", repo))
	server_orig := "package demo\n\nimport \"core:fmt\"\n\nPORT :: 8080\nTIMEOUT_MS :: 500\n\nstart_server :: proc() {\n\tfmt.println(\"listening on\", PORT)\n\taccept_loop()\n}\n"
	server_edit := "package demo\n\nimport \"core:fmt\"\n\nPORT :: 9090\nTIMEOUT_MS :: 2_000\nRETRIES :: 3\n\nstart_server :: proc() {\n\tfmt.println(\"listening on\", PORT, \"retries\", RETRIES)\n\taccept_loop(timeout = TIMEOUT_MS)\n}\n"
	_ = os.write_entire_file(fmt.tprintf("%s/src/server.odin", repo), transmute([]u8)server_orig)
	_ = os.write_entire_file(fmt.tprintf("%s/src/config.odin", repo), transmute([]u8)string("package demo\n\nMAX_CONNS :: 32\n"))
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"-c", "user.name=Ada", "-c", "user.email=a@t", "commit", "-q", "-m", "initial"})
	_ = os.write_entire_file(fmt.tprintf("%s/src/server.odin", repo), transmute([]u8)server_edit)
	_ = os.write_entire_file(fmt.tprintf("%s/src/config.odin", repo), transmute([]u8)string("package demo\n\nMAX_CONNS :: 128\n"))

	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	state_path := fmt.tprintf("%s/state.json", dir)
	state_js := fmt.tprintf(`{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-ds"}},"groups":[{{"name":"demo","path":"%s"}}],"threads":[{{"id":"t-ds","group_idx":0,"title":"Retry the server","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"Make the server retry","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","text":"Added RETRIES and a timeout.","steps":[]}}]}}]}}`, repo, repo, diri_now_unix())
	if !testing.expect(t, os.write_entire_file(state_path, transmute([]u8)state_js) == nil, "state written") do return

	app_init()
	if !testing.expect(t, store_state_load(state_path, &g_app.client.state), "state loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.dark_mode = true
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-ds" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	f := Ds_F{png = has_png ? png : ""}
	f.quads = diri_os_headless_quad_buf(&f.qcap)
	for _ in 0 ..< 10 do ds_step(&f)
	diff_view_open(&g_app, repo, false)
	{
		r := new(Diff_Result, runtime.heap_allocator())
		p, lbl, err := diff_load(repo, "t-ds", .Uncommitted, runtime.heap_allocator())
		r.cwd = strings.clone(repo, runtime.heap_allocator())
		r.tid = strings.clone("", runtime.heap_allocator())
		r.scope = .Uncommitted
		r.patch = p
		r.label = strings.clone(lbl, runtime.heap_allocator())
		r.err = strings.clone(err, runtime.heap_allocator())
		diff_cache_install(r)
	}
	diff_git_status_load_now(repo)
	g_dv.layout = .Unified
	g_dv.dirty = true
	for _ in 0 ..< 8 do ds_step(&f)
	v := &g_dv
	if !testing.expect(t, v.res != nil && len(v.rows) > 0, "diff shown") do return

	port_ri, port_y := ds_row("PORT :: 9090")
	retries_ri, retries_y := ds_row("RETRIES :: 3")
	call_ri, call_y := ds_row("\taccept_loop(timeout = TIMEOUT_MS)")
	_, old_y := ds_row("\tfmt.println(\"listening on\", PORT)")
	if !testing.expect(t, port_ri >= 0 && retries_ri > port_ri && call_ri > retries_ri, "rows found") do return

	// 1. With one line selected, the "+" still follows the pointer to another line.
	ds_press(&f, ds_col_x(2), port_y)
	ds_release(&f, ds_col_x(2), port_y)
	testing.expect(t, v.sel.active && !v.sel.text, "a click picks the line")
	ds_drag(&f, ds_col_x(4), retries_y)
	ds_step(&f)
	testing.expect_value(t, v.plus_row, retries_ri)
	testing.expect(t, !v.plus_sel, "the + on another line comments on that line")
	ds_shot(&f, "01-plus-follows-pointer")

	// 2. Press the "+" and drag down: the lines between are taken in; letting go opens the comment.
	px, py := v.plus_r.x + v.plus_r.w * 0.5, v.plus_r.y + v.plus_r.h * 0.5
	ds_step(&f, Event{kind = .Mouse_Down, x = px, y = py, key = Key_Code(1)})
	testing.expect(t, v.plus_drag && v.sel.dragging, "pressing the + starts a drag")
	ds_drag(&f, px, old_y) // across the deleted line
	ds_drag(&f, px, call_y)
	testing.expect_value(t, v.sel.row_lo, retries_ri)
	testing.expect_value(t, v.sel.row_hi, call_ri)
	ds_shot(&f, "02-drag-from-plus")
	ds_release(&f, px, call_y)
	testing.expect(t, v.editing, "letting go opens the comment")
	testing.expect_value(t, v.edit_side, DIFF_SIDE_NEW)
	testing.expect_value(t, v.edit_lo, i32(7))
	testing.expect_value(t, v.edit_hi, i32(11))
	testing.expect(t, strings.contains(string(v.edit_snip[:]), "-\tfmt.println(\"listening on\", PORT)\n"), "the quote keeps the deleted line")
	_ = field_append_text(&v.edit_field, "Retry with a backoff, not a fixed timeout", false)
	ds_shot(&f, "03-range-comment")
	ds_step(&f, Event{kind = .Key_Down, key = .Enter})
	testing.expect_value(t, len(g_diff_comments.comments), 1)
	if len(g_diff_comments.comments) == 1 {
		c := g_diff_comments.comments[0]
		testing.expect_value(t, c.line_start, i32(7))
		testing.expect_value(t, c.line_end, i32(11))
	}
	ds_step(&f)
	_, port_y = ds_row("PORT :: 9090")
	_, call_y = ds_row("\taccept_loop(timeout = TIMEOUT_MS)")
	ds_drag(&f, ds_col_x(40), port_y - 120) // off the lines
	ds_shot(&f, "04-range-comment-saved")

	// 3. Drag inside the code: characters, across lines; a click without a drag stays a line pick.
	ds_press(&f, ds_col_x(8), port_y)
	ds_drag(&f, ds_col_x(10), port_y + 4)
	ds_drag(&f, ds_col_x(16), call_y)
	ds_release(&f, ds_col_x(16), call_y)
	testing.expect(t, v.sel.active && v.sel.text, "a drag in the code selects characters")
	got := diff_view_selection_text(v, false)
	testing.expect(t, strings.has_prefix(got, "9090\n"), "starts mid-line")
	testing.expect(t, strings.has_suffix(got, "\taccept_loop("), "ends mid-line")
	testing.expect(t, strings.contains(got, "-\tfmt") == false, "no diff signs in copied text")
	testing.expect(t, diff_view_copy(v), "copies")
	cb: [256]u8
	n := diri_os_clipboard_get(&cb[0], i32(len(cb)))
	testing.expect_value(t, string(cb[:n]), got)
	ds_drag(&f, ds_col_x(40), port_y - 120)
	ds_shot(&f, "05-text-selection")

	// 4. Double-click a word.
	ds_press(&f, ds_col_x(2), retries_y, 1)
	ds_release(&f, ds_col_x(2), retries_y)
	ds_press(&f, ds_col_x(2), retries_y, 2)
	ds_release(&f, ds_col_x(2), retries_y)
	testing.expect_value(t, diff_view_selection_text(v, false), "RETRIES")
	ds_drag(&f, ds_col_x(40), port_y - 120)
	ds_shot(&f, "06-double-click-word")

	// 5. The file header's copy button puts the path on the clipboard and shows a check.
	hdr := -1
	for row, i in v.rows {
		if row.kind == .File && diff_file_display_path(&v.res.patch.files[row.file]) == "src/server.odin" do hdr = i
	}
	if !testing.expect(t, hdr >= 0, "server header") do return
	hy := v.body_r.y + v.row_y[hdr] - scroll_shown(&v.scroll) + DIFF_ROW_FILE_H * 0.5
	ds_drag(&f, v.body_r.x + 200, hy)
	ds_step(&f)
	copy_r := Rect{}
	for h in v.stage_hits[:v.stage_hit_count] do if h.action == .Copy_Path do copy_r = h.r
	if !testing.expect(t, copy_r.w > 0, "copy button on the hovered header") do return
	cx, cy := copy_r.x + copy_r.w * 0.5, copy_r.y + copy_r.h * 0.5
	ds_drag(&f, cx, cy)
	ds_shot(&f, "07-copy-path-hover")
	ds_step(&f, Event{kind = .Mouse_Down, x = cx, y = cy, key = Key_Code(1)})
	ds_step(&f, Event{kind = .Mouse_Up, x = cx, y = cy})
	n = diri_os_clipboard_get(&cb[0], i32(len(cb)))
	testing.expect_value(t, string(cb[:n]), "src/server.odin")
	testing.expect(t, v.copied_t > 0, "check mark shows")
	testing.expect(t, !v.collapsed[dv_key(v, "src/server.odin")], "the click does not fold the file")
	ds_shot(&f, "08-copy-path-copied")
}
