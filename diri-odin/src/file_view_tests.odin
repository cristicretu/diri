package diri

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The Files pane and file links, through the real app_frame (headless Metal) on a fixture chat
// whose folder is a scratch git repository. DIRI_FILES_PNG=<dir> also writes the frames.

FVT_W :: f32(1840)
FVT_H :: f32(860)

@(private = "file")
g_fvt_ext_buf: []u8
@(private = "file")
g_fvt_ext_len: ^int

@(private = "file")
g_fvt: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
}

@(private = "file")
fvt_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), FVT_W, FVT_H, 1.0 / 60, g_fvt.quads, g_fvt.qcap, &g_fvt.qc, &g_fvt.bg, &dark, &ime)
}

@(private = "file")
fvt_settle :: proc(n := 12) {
	for _ in 0 ..< n do fvt_frame()
}

@(private = "file")
fvt_key :: proc(key: Key_Code, mods: u32 = 0) {
	ev := [1]Event{{kind = .Key_Down, key = key, mods = mods}}
	fvt_frame(ev[:])
	fvt_settle(3)
}

@(private = "file")
fvt_type :: proc(s: string) {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	evs := [1]Event{ev}
	fvt_frame(evs[:])
	fvt_settle(3)
}

@(private = "file")
fvt_click :: proc(x, y: f32, mods: u32 = 0, clicks := 1) {
	mv := [1]Event{{kind = .Mouse_Move, x = x, y = y}}
	fvt_frame(mv[:])
	dn := [1]Event{{kind = .Mouse_Down, x = x, y = y, mods = mods, key = Key_Code(clicks)}}
	fvt_frame(dn[:])
	up := [1]Event{{kind = .Mouse_Up, x = x, y = y, mods = mods}}
	fvt_frame(up[:])
	fvt_settle(6)
}

@(private = "file")
fvt_shot :: proc(name: string) {
	if len(g_fvt.png) == 0 do return
	path := fmt.aprintf("%s/%s.png", g_fvt.png, name)
	defer delete(path)
	fvt_frame()
	bg := g_fvt.bg
	bg[3] = 1
	cp := strings.clone_to_cstring(path)
	defer delete(cp)
	_ = diri_os_headless_render_png(cp, g_fvt.qc, FVT_W, FVT_H, &bg[0])
}

@(private = "file")
FVT_PARSER :: `package table

// Parses a pipe table into rows of cells.
Table :: struct {
	header: []string,
	rows:   [][]string,
}

parse_table :: proc(lines: []string) -> (t: Table, ok: bool) {
	if len(lines) < 2 do return {}, false
	t.header = split_cells(lines[0])
	rows := len(lines) - 2
	for i in 0 ..< rows - 1 {
		append(&t.rows, split_cells(lines[i + 2]))
	}
	return t, true
}

/* Cells are trimmed; escaped pipes stay
   inside their cell. */
split_cells :: proc(line: string) -> []string {
	out := make([dynamic]string)
	for cell in strings.split_iterator(&line, "|") {
		append(&out, strings.trim_space(cell))
	}
	return out[:]
}
`

@(private = "file")
fvt_repo :: proc(home: string) -> string {
	repo := fmt.aprintf("%s/table", home)
	_ = os.make_directory_all(fmt.tprintf("%s/src/cells/edge/pipes", repo))
	_ = os.make_directory_all(fmt.tprintf("%s/docs", repo))
	_ = os.make_directory_all(fmt.tprintf("%s/assets", repo))
	w :: proc(repo, rel, text: string) {
		_ = os.write_entire_file(fmt.tprintf("%s/%s", repo, rel), transmute([]u8)text)
	}
	w(repo, "src/parser.odin", FVT_PARSER)
	w(repo, "src/render.odin", "package table\n\nrender :: proc(t: Table) {\n\tfor r in t.rows do print_row(r)\n}\n")
	w(repo, "src/cells/edge/pipes/escape.odin", "package table\n\n// \\| stays in the cell\nunescape :: proc(s: string) -> string {\n\treturn s\n}\n")
	w(repo, "docs/README.md", "# Table\n\nParses Markdown pipe tables.\n")
	w(repo, "Makefile", "test:\n\todin test src\n")
	w(repo, ".gitignore", "build/\n")
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "init"})
	// The work in progress: the parser fix, a new file, an image and a binary.
	fixed, _ := strings.replace_all(FVT_PARSER, "rows - 1", "rows", context.temp_allocator)
	w(repo, "src/parser.odin", fixed)
	w(repo, "src/cells/width.odin", "package table\n\n// Display width of a cell (tabs count 4).\ncell_width :: proc(s: string) -> int {\n\tn := 0\n\tfor c in s do n += c == '\\t' ? 4 : 1\n\treturn n\n}\n")
	w(repo, "assets/demo.html", "<!doctype html>\n<html><body><h1>Preview</h1></body></html>\n")
	_ = os.write_entire_file(fmt.tprintf("%s/assets/demo.mp4", repo), []u8{0, 0, 0, 0x18, 'f', 't', 'y', 'p', 'i', 's', 'o', 'm'})
	icon, _ := os.read_entire_file(fmt.tprintf("%s/../assets/icon.png", #directory), context.temp_allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/assets/logo.png", repo), icon)
	_ = os.write_entire_file(fmt.tprintf("%s/assets/table.bin", repo), []u8{0x7F, 'E', 'L', 'F', 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0x3E, 0, 1, 0, 0, 0, 'h', 'e', 'l', 'l', 'o', 0, 0xFF, 0xFE})
	return repo
}

@(private = "file")
fvt_state_json :: proc(home, repo: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-files"}},"groups":[{{"name":"table","path":"%s"}}],"threads":[`, repo)
	fmt.sbprintf(&b, `{{"id":"t-files","group_idx":0,"title":"Table parser","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, repo, diri_now_unix())
	msg :: proc(b: ^strings.Builder, user: bool, text: string, first := false) {
		if !first do strings.write_byte(b, ',')
		fmt.sbprintf(b, `{{"from_user":%v,"model_id":"claude-opus-5-5","text":`, user)
		json_write_str(b, text)
		strings.write_string(b, `,"steps":[]}`)
	}
	msg(&b, true, "Why does the table parser drop the last row?", true)
	msg(&b, false, "The loop in `src/parser.odin:13` stops one row early: `rows - 1` is the bound, so the last row is never parsed.\n\nI changed it to `rows` and added a width helper in src/cells/width.odin:4 for the renderer. Escaped pipes are handled in `escape.odin` (unchanged).")
	strings.write_string(&b, "]}]}")
	return strings.to_string(b)
}

@(test)
test_files_pane_through_app_frame :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/files-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_dv.mode = .Changes
		g_dv.list_hidden = false
	}
	png, has_png := os.lookup_env("DIRI_FILES_PNG", context.allocator)
	g_fvt.png = has_png ? png : ""
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	repo := fvt_repo(home)
	defer delete(repo)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)fvt_state_json(home, repo)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-files" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_fvt.quads = diri_os_headless_quad_buf(&g_fvt.qcap)
	fvt_settle(30)

	// Both references in the reply are links: inline code and prose with a line number.
	links := 0
	link_r: Rect
	for lk in g_app.words_wi.links[:g_app.words_wi.link_count] {
		if strings.has_prefix(lk.url, FILE_LINK_SCHEME) {
			links += 1
			if strings.contains(lk.url, "parser.odin:13") do link_r = lk.r
		}
	}
	testing.expectf(t, links >= 3, "file links recorded (%d)", links) // parser.odin:13, width.odin:4, escape.odin
	fvt_shot("chat-links-dark")
	if !testing.expect(t, link_r.w > 0, "the parser link is on screen") do return

	// Clicking it opens Files beside the chat, at line 13.
	g_fl_inline = true
	defer g_fl_inline = false
	fvt_click(link_r.x + link_r.w * 0.5, link_r.y + link_r.h * 0.5)
	// Background jobs finish on the main queue, which this test thread does not run: load the
	// index and the diff here, through the same install paths.
	fv_index_load_now(diff_view_cwd())
	{
		r := new(Diff_Result)
		p, label, err := diff_load(diff_view_cwd(), diff_view_tid(), .Uncommitted, runtime.heap_allocator())
		r.cwd = strings.clone(diff_view_cwd(), runtime.heap_allocator())
		r.tid = strings.clone(diff_key_tid(.Uncommitted, diff_view_tid()), runtime.heap_allocator())
		r.scope = .Uncommitted
		r.patch = p
		r.label = strings.clone(label, runtime.heap_allocator())
		r.err = strings.clone(err, runtime.heap_allocator())
		diff_cache_install(r)
	}
	fvt_settle(10)
	testing.expect_value(t, g_dv.mode, Diff_Mode.Files)
	if !testing.expect(t, g_fv.doc != nil, "a file is open") do return
	testing.expect_value(t, g_fv.doc.rel, "src/parser.odin")
	testing.expect_value(t, g_fv.doc.cur.line, i32(12))
	testing.expect(t, g_fv.idx != nil && g_fv.idx.git, "the repository index loaded")
	fvt_settle(4)
	testing.expect(t, len(g_fv.marks) > 0, "changed lines are marked in the gutter")
	fvt_shot("files-open-dark")

	// Drag-to-select across lines in the editor through app_frame.
	{
		y_line :: proc(li: i32) -> f32 {
			return g_fv.text_r.y + FV_TEXT_PAD + f32(li) * FV_LINE_H - scroll_shown(&g_fv.scroll) + FV_LINE_H * 0.5
		}
		x_col :: proc(col: int) -> f32 {
			return g_fv.code_x + f32(col) * g_fv.mw - g_fv.hscroll
		}
		// Single-click drag from 0-based line 20 ("split_cells :: proc(line: string) -> []string {") into line 22.
		sx, sy := x_col(0), y_line(20)
		ex, ey := x_col(16), y_line(22)
		fvt_frame([]Event{{kind = .Mouse_Move, x = sx, y = sy}})
		fvt_frame([]Event{{kind = .Mouse_Down, x = sx, y = sy, key = Key_Code(1)}})
		testing.expect(t, g_app.mouse_down, "mouse_down tracked during Files drag")
		testing.expect(t, g_fv.dragging, "Files editor starts dragging on Mouse_Down")
		fvt_frame([]Event{{kind = .Mouse_Move, x = ex, y = ey}})
		fvt_shot("files-drag-select-dark")
		fvt_frame([]Event{{kind = .Mouse_Up, x = ex, y = ey}})
		testing.expect(t, !g_app.mouse_down, "mouse_down cleared on Mouse_Up")
		testing.expect(t, !g_fv.dragging, "Files editor stops dragging on Mouse_Up")
		lo, hi, has := fd_sel(g_fv.doc)
		testing.expect(t, has, "drag created a selection")
		testing.expect_value(t, lo, Fd_Pos{20, 0})
		testing.expect_value(t, hi.line, i32(22))
		testing.expect(t, hi.col > 0, "drag end column > 0")
		sel_txt := fd_text_range(g_fv.doc, lo, hi, context.temp_allocator)
		testing.expect(t, strings.has_prefix(sel_txt, "split_cells :: proc("), "selected text starts at drag anchor")

		// Double-click word selection survives pointer jitter and extends word-by-word.
		wx, wy := x_col(3), y_line(20) // inside "split_cells"
		fvt_frame([]Event{{kind = .Mouse_Down, x = wx, y = wy, key = Key_Code(2)}})
		fvt_frame([]Event{{kind = .Mouse_Move, x = wx + 2, y = wy}})
		lo, hi, has = fd_sel(g_fv.doc)
		testing.expect(t, has, "double-click keeps word selected on jitter")
		testing.expect_value(t, fd_text_range(g_fv.doc, lo, hi, context.temp_allocator), "split_cells")
		fvt_frame([]Event{{kind = .Mouse_Move, x = x_col(16), y = wy}}) // inside "proc"
		fvt_frame([]Event{{kind = .Mouse_Up, x = x_col(16), y = wy}})
		lo, hi, has = fd_sel(g_fv.doc)
		testing.expect_value(t, fd_text_range(g_fv.doc, lo, hi, context.temp_allocator), "split_cells :: proc")

		// Triple-click line selection survives jitter and extends line-by-line.
		fvt_frame([]Event{{kind = .Mouse_Down, x = x_col(4), y = y_line(20), key = Key_Code(3)}})
		fvt_frame([]Event{{kind = .Mouse_Move, x = x_col(6), y = y_line(20)}})
		lo, hi, has = fd_sel(g_fv.doc)
		testing.expect(t, has && lo == Fd_Pos{20, 0} && hi == Fd_Pos{21, 0}, "triple-click keeps full line on jitter")
		fvt_frame([]Event{{kind = .Mouse_Move, x = x_col(2), y = y_line(21)}})
		fvt_frame([]Event{{kind = .Mouse_Up, x = x_col(2), y = y_line(21)}})
		lo, hi, has = fd_sel(g_fv.doc)
		testing.expect(t, has && lo == Fd_Pos{20, 0} && hi == Fd_Pos{22, 0}, "triple-click drag extends by line")

		// Restore caret to line 12 for the edit test below.
		fv_open("src/parser.odin", 13)
		fvt_settle(2)
	}

	// Edit: type at the caret, Return keeps the indentation; ⌘S writes the file.
	fvt_key(.End)
	fvt_key(.Enter)
	fvt_type("// keep the last row")
	testing.expect(t, fd_dirty(g_fv.doc), "edited")
	fvt_shot("files-edited-dark")
	fvt_key(.S, MOD_CMD)
	testing.expect(t, !fd_dirty(g_fv.doc), "saved")
	saved_text, _ := os.read_entire_file(fmt.tprintf("%s/src/parser.odin", repo), context.temp_allocator)
	testing.expect(t, strings.contains(string(saved_text), "\tfor i in 0 ..< rows {\n\t\t// keep the last row\n"), "the edit is on disk, indented")
	// ⌘Z undoes it.
	fvt_key(.Z, MOD_CMD)
	testing.expect(t, fd_dirty(g_fv.doc), "undo makes it differ from disk")
	fvt_key(.Z, MOD_CMD | MOD_SHIFT)
	testing.expect(t, !fd_dirty(g_fv.doc), "redo brings it back")

	// Find in the file.
	fvt_key(.F, MOD_CMD)
	testing.expect(t, g_fv.find_open && g_fv.focus == .Find, "⌘F opens find")
	fvt_type("cells")
	testing.expectf(t, len(g_fv.find_hits) >= 4, "find hits (%d)", len(g_fv.find_hits))
	fvt_key(.Enter)
	fvt_shot("files-find-dark")
	fvt_key(.Escape)
	testing.expect(t, !g_fv.find_open, "Escape closes find")

	// An agent edits the open file: it reloads (no unsaved edits).
	_ = os.write_entire_file(fmt.tprintf("%s/src/render.odin", repo), transmute([]u8)string("package table\n\nrender :: proc(t: Table) {}\n"))
	fv_open("src/render.odin")
	fvt_settle(2)
	_ = os.write_entire_file(fmt.tprintf("%s/src/render.odin", repo), transmute([]u8)string("package table\n\n// changed by the agent\nrender :: proc(t: Table) {}\n"))
	time.sleep(20 * time.Millisecond)
	g_fv.poll_t = -100
	fvt_settle(3)
	testing.expect_value(t, fd_line(g_fv.doc, 2), "// changed by the agent")

	// The tree: filter by typing; folders flatten ("cells/edge" is one row).
	fv_open("src/parser.odin")
	fvt_settle(3)
	fv_reveal("src/cells/edge/pipes/escape.odin")
	fvt_settle(3)
	flat := false
	for r in g_fv.rows do if r.name == "edge/pipes" do flat = true
	testing.expect(t, flat, "the edge/pipes chain is one row")
	fvt_shot("files-tree-dark")

	// Image and binary previews.
	fv_open("assets/logo.png")
	for _ in 0 ..< 100 {
		fvt_settle(1)
		iw, ih, u0, v0, u1, v1: f32
		if diri_os_image_slot(strings.clone_to_cstring(g_fv.doc.path, context.temp_allocator), &iw, &ih, &u0, &v0, &u1, &v1) == 1 do break
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, g_fv.doc.kind, File_Doc_Kind.Image)
	fvt_shot("files-image-dark")
	fv_open("assets/table.bin")
	fvt_settle(3)
	testing.expect_value(t, g_fv.doc.kind, File_Doc_Kind.Bytes)
	fvt_shot("files-binary-dark")

	// A video opens over the window and a page in a browser pane instead of replacing the file (with
	// no browser: in the default app); Option-clicking a page still opens its source in the editor.
	fv_open("src/parser.odin", 9)
	fv_reveal("assets/demo.mp4")
	fvt_settle(3)
	{
		ext_buf: [1024]u8
		ext_len := 0
		g_fvt_ext_buf = ext_buf[:]
		g_fvt_ext_len = &ext_len
		prev_hook := file_open_external_hook
		file_open_external_hook = proc(abs_path: string) {
			g_fvt_ext_len^ = copy(g_fvt_ext_buf, abs_path)
		}
		defer {
			file_open_external_hook = prev_hook
			g_fvt_ext_buf = nil
			g_fvt_ext_len = nil
		}

		find_row_y :: proc(path: string) -> (f32, bool) {
			x := g_fv.idx
			if x == nil do return 0, false
			for r, i in g_fv.rows {
				if x.tree.nodes[r.node].path == path {
					return g_fv.tree_r.y + 4 + f32(i) * FV_ROW_H - g_fv.tree_scroll.offset + FV_ROW_H * 0.5, true
				}
			}
			return 0, false
		}

		if ry, ok := find_row_y("assets/demo.mp4"); testing.expect(t, ok, "demo.mp4 row visible") {
			rx := g_fv.tree_r.x + g_fv.tree_r.w * 0.5
			fvt_frame([]Event{{kind = .Mouse_Move, x = rx, y = ry}})
			fvt_shot("files-external-hover-dark")
			ext_len = 0
			fvt_click(rx, ry)
			if file_is_playable_video("assets/demo.mp4") { // a Mac, or Linux with ffmpeg
				testing.expect(t, zoom_is_open() && strings.has_suffix(g_zoom.path, "/assets/demo.mp4"), "clicking a video opens it over the window")
				fvt_key(.Escape)
				for _ in 0 ..< 120 do if g_zoom.active do fvt_frame()
			} else {
				testing.expect(t, strings.has_suffix(string(ext_buf[:ext_len]), "/assets/demo.mp4"), "clicking a video opens the default app")
			}
			testing.expect_value(t, g_fv.doc.rel, "src/parser.odin")
		}
		if y, ok := find_row_y("assets/demo.html"); testing.expect(t, ok, "demo.html row visible") {
			ry := y
			rx := g_fv.tree_r.x + g_fv.tree_r.w * 0.5
			ext_len = 0
			n := g_app.agent_count
			fvt_click(rx, ry)
			if HAS_BROWSER {
				testing.expect_value(t, g_app.agent_count, n + 1)
				for i in 0 ..< g_app.agent_count do if row_kind(&g_app.agents[i]) == .Browser {
					close_session_at(&g_app, i)
					break
				}
				fvt_settle(20)
				ry = find_row_y("assets/demo.html") or_else ry
			} else {
				testing.expect(t, strings.has_suffix(string(ext_buf[:ext_len]), "/assets/demo.html"), "clicking a page opens the default app")
			}
			testing.expect_value(t, g_fv.doc.rel, "src/parser.odin")

			ext_len = 0
			fvt_click(rx, ry, MOD_ALT)
			testing.expect_value(t, ext_len, 0)
			testing.expect_value(t, g_fv.doc.rel, "assets/demo.html")
			testing.expect_value(t, g_fv.doc.kind, File_Doc_Kind.Text)
			fvt_shot("files-html-alt-editor-dark")

			// Light theme hover cue on an external-opening HTML row.
			fv_open("src/parser.odin", 9)
			toggle_dark_mode(&g_app)
			fvt_settle(10)
			fvt_frame([]Event{{kind = .Mouse_Move, x = rx, y = ry}})
			fvt_shot("files-external-hover-light")
			toggle_dark_mode(&g_app)
			fvt_settle(4)
		}
	}

	// Changes as a tree, with counts.
	fv_open("src/parser.odin", 9)
	fvt_settle(3)
	g_fv.focus = .Editor
	diff_view_set_mode(&g_app, .Changes)
	fvt_settle(10)
	testing.expect(t, len(g_dv.crows) >= 2, "changes tree rows")
	fvt_shot("changes-tree-dark")
	diff_view_set_mode(&g_app, .Files)
	fvt_settle(10)

	// The list hides and comes back from the same button, in both modes, and a relaunch keeps it.
	{
		click_toggle :: proc() {
			r := g_dv.list_tog_r
			fvt_click(r.x + r.w * 0.5, r.y + r.h * 0.5)
		}
		tog, body_w := g_dv.list_tog_r, g_fv.body_r.w
		testing.expect(t, tog.w > 0 && g_fv.side_r.w > 0, "the list and its toggle show")
		g_fv.focus = .Filter
		click_toggle()
		testing.expect(t, g_dv.list_hidden && g_fv.side_r.w == 0 && g_fv.filter_r.w == 0, "the list is hidden")
		testing.expect(t, g_fv.body_r.w > body_w + 200, "the file takes its room")
		testing.expect_value(t, g_dv.list_tog_r, tog)
		testing.expect_value(t, g_fv.focus, Fv_Focus.Editor)
		fvt_shot("files-list-hidden-dark")
		diff_view_set_mode(&g_app, .Changes)
		fvt_settle(6)
		testing.expect(t, g_dv.list_r.w == 0 && g_dv.body_r.w > 0, "Changes follows")
		fvt_shot("changes-list-hidden-dark")
		sb := strings.builder_make(context.temp_allocator)
		layout_serialize(&g_app, &sb)
		testing.expect(t, strings.contains(strings.to_string(sb), `"files_list_hidden":true`), "saved")
		g_dv.list_hidden = false
		layout_restore_from_bytes(&g_app, sb.buf[:])
		testing.expect(t, g_dv.list_hidden, "restored")
		fvt_settle(6)
		click_toggle()
		testing.expect(t, !g_dv.list_hidden && g_dv.list_r.w > 0, "the Changes list is back")
		diff_view_set_mode(&g_app, .Files)
		fvt_settle(6)
		// Looking for a file while the list is hidden brings it back.
		click_toggle()
		g_fv.focus = .Tree
		fvt_type("w")
		testing.expect(t, !g_dv.list_hidden && g_fv.side_r.w > 0, "typing a file name shows the list")
		fvt_key(.Escape)
		g_fv.focus = .Editor
		fvt_settle(3)
		fvt_shot("files-list-shown-dark")
	}

	// Frame time while scrolling a 20k-line file.
	big := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 20000 do fmt.sbprintf(&big, "\tvalue_%d := compute(%d, \"row %d\") // keep it busy\n", i, i * 7, i)
	_ = os.write_entire_file(fmt.tprintf("%s/src/big.odin", repo), transmute([]u8)strings.to_string(big))
	fv_open("src/big.odin", sync = true)
	if testing.expect(t, g_fv.doc != nil && g_fv.doc.rel == "src/big.odin", "big file open") {
		fvt_settle(5)
		N :: 240
		t0 := time.tick_now()
		for i in 0 ..< N {
			ev := [1]Event{{kind = .Scroll, x = FVT_W - 300, y = FVT_H * 0.5, dy = i % 120 < 60 ? -40 : 40}}
			fvt_frame(ev[:])
		}
		ms := time.duration_milliseconds(time.tick_since(t0)) / N
		log.infof("Files pane: %.2f ms per frame scrolling a 20k-line file", ms)
		testing.expectf(t, ms < 8.3, "frames fit 120 Hz (%.2f ms)", ms)
		// Typing in it.
		g_fv.doc.cur = Fd_Pos{10000, 3}
		g_fv.doc.anc = g_fv.doc.cur
		fv_ensure_visible(center = true)
		t1 := time.tick_now()
		for _ in 0 ..< 60 do fvt_type("x")
		tms := time.duration_milliseconds(time.tick_since(t1)) / (60 * 4)
		log.infof("Files pane: %.2f ms per frame while typing in it", tms)
		testing.expectf(t, tms < 8.3, "typing frames fit 120 Hz (%.2f ms)", tms)
	}

	// Light theme.
	fv_open("src/parser.odin", 13)
	fvt_settle(3)
	toggle_dark_mode(&g_app)
	fvt_settle(10)
	fvt_shot("files-open-light")
	diff_view_set_mode(&g_app, .Changes)
	fvt_settle(10)
	fvt_shot("changes-tree-light")
	toggle_dark_mode(&g_app)
	diff_view_set_mode(&g_app, .Files)
	fvt_settle(4)
}

// The home screen's Files launcher: the pane on its own, beside a chat, and back after a relaunch.
@(private = "file")
FVT_README :: `---
name: table
---

# Table

Parses Markdown pipe tables into rows. Start with [the parser](../src/parser.odin:9), then
[the notes](notes.md#cells).

![Before and after](../assets/logo.png)

![The whole run](../assets/demo.mp4)

## Cells

| Cell | Kept as |
|:--|:--|
| Escaped pipe | the pipe |
| Empty | an empty string |

- [x] The last row
- [ ] Merged cells

` + "```odin\nt, ok := parse_table(lines)\n```\n"

// Every kind of file, clicked in a chat (file_open.odin), and what Files does with a picture and a
// Markdown file.
@(test)
test_files_open_by_kind :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/files-kind-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	defer {
		if g_zoom.active do zoom_close()
		for _ in 0 ..< 120 do if g_zoom.active do fvt_frame()
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_dv.mode = .Changes
		g_dv.list_hidden = false
	}
	png, has_png := os.lookup_env("DIRI_FILES_PNG", context.allocator)
	g_fvt.png = has_png ? png : ""
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	repo := fvt_repo(home)
	defer delete(repo)
	copy_in :: proc(repo, from, to: string) {
		data, _ := os.read_entire_file(fmt.tprintf("%s/../../%s", #directory, from), context.temp_allocator)
		_ = os.write_entire_file(fmt.tprintf("%s/%s", repo, to), data)
	}
	copy_in(repo, "docs/images/diri-agent-lineup.png", "assets/lineup.png")
	copy_in(repo, "website/assets/clips/family-dark-wide.mp4", "assets/demo.mp4")
	_ = os.write_entire_file(fmt.tprintf("%s/docs/README.md", repo), transmute([]u8)string(FVT_README))
	_ = os.write_entire_file(fmt.tprintf("%s/docs/notes.md", repo), transmute([]u8)string("# Notes\n"))

	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-files"}},"groups":[{{"name":"table","path":"%s"}}],"threads":[`, repo)
	fmt.sbprintf(&b, `{{"id":"t-files","group_idx":0,"title":"Table preview","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"text":"Make a preview of the table parser.","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","text":`, repo, diri_now_unix())
	json_write_str(&b, fmt.tprintf("The preview is in assets/demo.html and runs at http://localhost:4173/table. I recorded it in assets/demo.mp4, and docs/README.md explains the cells.\n\nThe lineup is assets/lineup.png:\n\n![Lineup](%s/assets/lineup.png)\n\n![Logo](%s/assets/logo.png)", repo, repo))
	strings.write_string(&b, `,"steps":[]}]}]}`)
	if !testing.expect(t, os.write_entire_file(path, b.buf[:]) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-files" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_fvt.quads = diri_os_headless_quad_buf(&g_fvt.qcap)
	diri_os_clipboard_use_private(true)
	defer diri_os_clipboard_use_private(false)
	g_fl_inline = true
	defer g_fl_inline = false
	for _ in 0 ..< 60 { // the pictures load
		fvt_settle(1)
		time.sleep(2 * time.Millisecond)
	}

	@(static) went: struct { buf: [1024]u8, n: int }
	hook :: proc(abs: string) {went.n = copy(went.buf[:], abs)}
	prev_open, prev_reveal := file_open_external_hook, file_reveal_hook
	file_open_external_hook, file_reveal_hook = hook, hook
	defer file_open_external_hook, file_reveal_hook = prev_open, prev_reveal
	went_to :: proc(suffix: string) -> bool {
		ok := strings.has_suffix(string(went.buf[:went.n]), suffix)
		went.n = 0
		return ok
	}
	chat_link :: proc(has: string, image := false) -> (r: Rect) {
		for lk in g_app.words_wi.links[:g_app.words_wi.link_count] do if (lk.image.w > 0) == image && strings.contains(lk.url, has) do return lk.r
		return
	}
	mid :: proc(r: Rect) -> (f32, f32) {return r.x + r.w * 0.5, r.y + r.h * 0.5}
	rest :: proc() {for _ in 0 ..< 200 do if g_zoom.active && !g_zoom.open || g_zoom.t.value < 0.999 && g_zoom.open do fvt_frame()}

	// A picture's name opens it over the chat, growing out of the name.
	name := chat_link("lineup.png")
	if !testing.expect(t, name.w > 0, "the picture's name is a link") do return
	x, y := mid(name)
	fvt_click(x, y)
	testing.expect(t, zoom_is_open() && strings.has_suffix(g_zoom.path, "/assets/lineup.png"), "a picture's name opens the picture")
	testing.expect(t, diff_agent_idx(&g_app) < 0, "and nothing on the right")
	rest()
	fvt_settle(10)
	testing.expect_value(t, len(g_zoom.list), 2)
	fvt_shot("view-picture")
	fit := g_zoom.pic.fit
	// It zooms at the pointer, and a click puts it back.
	fvt_frame([]Event{{kind = .Magnify, x = fit.x + fit.w * 0.3, y = fit.y + fit.h * 0.45, dx = 0.9}})
	fvt_frame([]Event{{kind = .Magnify, x = fit.x + fit.w * 0.3, y = fit.y + fit.h * 0.45, dx = 0.6}})
	fvt_settle(10)
	testing.expectf(t, g_zoom.pic.zoom > 2.5, "pinching zooms (%v)", g_zoom.pic.zoom)
	fvt_shot("view-picture-zoomed")
	fvt_click(fit.x + fit.w * 0.5, fit.y + fit.h * 0.5)
	testing.expect_value(t, g_zoom.pic.zoom, f32(1))
	testing.expect(t, zoom_is_open(), "a click on the picture is not a click beside it")
	// The chat's next picture, and round again.
	fvt_key(.Right)
	testing.expect(t, strings.has_suffix(g_zoom.path, "/assets/logo.png"), "→ shows the next picture")
	fvt_settle(10)
	fvt_shot("view-next")
	x, y = mid(g_zoom.next_r)
	fvt_click(x, y)
	testing.expect(t, zoom_is_open() && strings.has_suffix(g_zoom.path, "/assets/lineup.png"), "and › goes round")
	when HAS_COPY_PICTURE {
		fvt_key(.C, MOD_CMD)
		testing.expect(t, diri_os_clipboard_has_content() && diri_os_clipboard_text_len() == 0, "⌘C takes the picture")
		x, y = mid(g_zoom.reveal_r)
		fvt_click(x, y)
		testing.expect(t, went_to("/assets/lineup.png"), "its folder")
	}
	fvt_key(.Escape)
	rest()
	testing.expect(t, !g_zoom.active && len(g_zoom.list) == 0, "Esc goes back to the chat")

	// A video plays over the chat too.
	x, y = mid(chat_link("demo.mp4"))
	fvt_click(x, y)
	if file_is_playable_video("assets/demo.mp4") {
		testing.expect(t, zoom_is_open() && g_zoom.is_video, "a video's name plays it")
		for _ in 0 ..< 80 {
			fvt_frame()
			time.sleep(5 * time.Millisecond)
		}
		fvt_shot("view-video")
		fvt_key(.Escape)
		rest()
	} else {
		testing.expect(t, went_to("/assets/demo.mp4"), "no player here: the default app")
	}

	// ⌘ opens outside, a right click lists what else.
	x, y = mid(chat_link("lineup.png"))
	fvt_click(x, y, MOD_CMD)
	testing.expect(t, !zoom_is_open() && went_to("/assets/lineup.png"), "⌘-click is the default app")
	fvt_frame([]Event{{kind = .Mouse_Move, x = x, y = y}, {kind = .Right_Mouse_Down, x = x, y = y}})
	fvt_settle(20)
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	testing.expect_value(t, build_ctx_menu_items(&g_app, &items), 3) // no diff is loaded yet, so no "Open in diff"
	fvt_shot("menu-file")
	execute_ctx_action(&g_app, .File_Reveal)
	testing.expect(t, went_to("/assets/lineup.png"), "Show in Finder")
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	fvt_settle(10)

	// A page and what runs on this computer share one pane on the right.
	if HAS_BROWSER {
		n := g_app.agent_count
		x, y = mid(chat_link("demo.html"))
		fvt_click(x, y)
		testing.expect_value(t, g_app.agent_count, n + 1)
		testing.expect_value(t, agent_id(&g_app.agents[g_app.active_agent]), "t-files")
		fvt_settle(20)
		x, y = mid(chat_link("localhost"))
		fvt_click(x, y)
		testing.expect_value(t, g_app.agent_count, n + 1)
		bi := -1
		for i in 0 ..< g_app.agent_count do if row_kind(&g_app.agents[i]) == .Browser do bi = i
		if testing.expect(t, bi >= 0 && is_agent_visible(&g_app, bi), "the page is beside the chat") {
			testing.expect_value(t, browser_tab_url(app_browser_for_agent(&g_app, bi)), "http://localhost:4173/table")
			close_session_at(&g_app, bi)
			fvt_settle(20)
		}
	}

	// Markdown opens on the right, formatted.
	x, y = mid(chat_link("README.md"))
	fvt_click(x, y)
	fv_index_load_now(diff_view_cwd())
	for _ in 0 ..< 40 {
		fvt_settle(1)
		time.sleep(2 * time.Millisecond)
	}
	if !testing.expect(t, g_fv.doc != nil && g_fv.doc.rel == "docs/README.md", "the README is in Files") do return
	testing.expect(t, fv_reading(g_fv.doc), "formatted")
	fvt_shot("files-markdown")
	// Its pictures and videos are looked for from its own folder, and open over the chat.
	for name in ([]string{"logo.png", "demo.mp4"}) {
		if name == "demo.mp4" && !file_is_playable_video(name) do break // a link there
		px, py := g_fv.text_r.x + g_fv.text_r.w * 0.5 - 200, f32(0)
		for y := g_fv.text_r.y; y < g_fv.text_r.y + g_fv.text_r.h && py == 0; y += 6 {
			if !fr_ctx_file(px, y) do continue
			if p := string(g_ctx_file.url[:g_ctx_file.url_len]); path_abs(p) && strings.has_suffix(p, name) do py = y
		}
		g_ctx_file = {}
		if !testing.expectf(t, py > 0, "%s is shown", name) do continue
		fvt_click(px, py)
		testing.expectf(t, zoom_is_open() && strings.has_suffix(g_zoom.path, name) && g_zoom.is_video == (name == "demo.mp4"), "a click opens %s over the chat", name)
		testing.expect(t, !g_ivid.open, "nothing plays in Files itself")
		rest()
		fvt_shot(fmt.tprintf("files-markdown-%s", name))
		fvt_key(.Escape)
		rest()
	}
	r := g_fv.text_r
	fvt_type("x")
	testing.expect(t, !fd_dirty(g_fv.doc), "typing changes nothing there")
	// Dragging over the title selects it.
	fvt_frame([]Event{{kind = .Mouse_Down, x = g_fv.text_r.x + 10, y = r.y + 4, key = Key_Code(1)}})
	fvt_frame([]Event{{kind = .Mouse_Move, x = r.x + r.w - 30, y = r.y + 200}})
	fvt_frame([]Event{{kind = .Mouse_Up, x = r.x + r.w - 30, y = r.y + 200}})
	g_fv.scroll.offset = 1e6 // copied also when it is out of view
	fvt_settle(30)
	fvt_key(.C, MOD_CMD)
	clip: [4096]u8
	got := string(clip[:max(0, diri_os_clipboard_get(raw_data(clip[:]), len(clip)))])
	testing.expectf(t, strings.contains(got, "\n# Table\n"), "the selected text, as Markdown: %q", got)
	g_fv.scroll.offset = 0
	fvt_settle(30)
	// A click, then a ⇧ click, selects the same.
	fvt_click(r.x + 10, r.y + 4)
	fvt_click(r.x + r.w - 30, r.y + 200, MOD_SHIFT)
	fvt_key(.C, MOD_CMD)
	clip2: [4096]u8
	testing.expect_value(t, string(clip2[:max(0, diri_os_clipboard_get(raw_data(clip2[:]), len(clip2)))]), got)
	// ⌘F looks in the source; the button brings the formatted text back.
	fvt_key(.F, MOD_CMD)
	testing.expect(t, g_fv.find_open && fv_editing(g_fv.doc), "⌘F shows the source")
	fvt_key(.Escape)
	x, y = mid(g_fv.tb_read_r)
	fvt_click(x, y)
	testing.expect(t, fv_reading(g_fv.doc), "back to formatted")
	toggle_dark_mode(&g_app)
	fvt_settle(10)
	fvt_shot("files-markdown-light")
	toggle_dark_mode(&g_app)
	fv_open("docs/README.md", 5)
	testing.expect(t, fv_editing(g_fv.doc), "a link to a line shows the line")

	// A picture in Files zooms where it is.
	fv_open("assets/lineup.png")
	for _ in 0 ..< 40 {
		fvt_settle(1)
		time.sleep(2 * time.Millisecond)
	}
	vp := g_fv.pic.vp
	fvt_frame([]Event{{kind = .Mouse_Move, x = vp.x + vp.w * 0.5, y = vp.y + vp.h * 0.5}})
	for _ in 0 ..< 4 do fvt_frame([]Event{{kind = .Magnify, x = vp.x + vp.w * 0.5, y = vp.y + vp.h * 0.5, dx = 0.5}})
	for _ in 0 ..< 40 {
		fvt_settle(1)
		time.sleep(2 * time.Millisecond)
	}
	testing.expectf(t, g_fv.pic.zoom > 4, "it zooms (%v)", g_fv.pic.zoom)
	if ODIN_OS != .Windows do testing.expect(t, g_fv.hires_held, "from the full-size picture")
	fvt_shot("files-picture-zoomed")
	was := g_fv.pic.off
	fvt_frame([]Event{{kind = .Mouse_Down, x = vp.x + 200, y = vp.y + 200}})
	fvt_frame([]Event{{kind = .Mouse_Move, x = vp.x + 260, y = vp.y + 200}})
	fvt_frame([]Event{{kind = .Mouse_Up, x = vp.x + 260, y = vp.y + 200}})
	testing.expect_value(t, g_fv.pic.off.x, was.x + 60)
	fvt_key(.Num_0, MOD_CMD)
	fvt_settle(40)
	testing.expect_value(t, g_fv.pic.shown, f32(1))
	testing.expect(t, g_app.ui_zoom == 1, "⌘0 was the picture's, not the window's")
	x, y = mid(g_fv.pic_in_r)
	fvt_click(x, y)
	testing.expect_value(t, g_fv.pic.zoom, PIC_STEP)
	fv_open("src/parser.odin")
	fvt_settle(2)
	testing.expect(t, !g_fv.hires_held, "let go once another file shows")
}

@(test)
test_files_launcher :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/files-launch-%d", strings.trim_right(#directory, "/\\"), os.get_pid()) // Windows ends #directory with a slash, and the app collapses "//"
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.agent_count = 0
		g_app.active_agent = -1
		g_app.splits = {}
		g_app.home_drafts = {}
		field_clear(&g_app.composer_field)
		g_dv.mode = .Changes
	}
	png, has_png := os.lookup_env("DIRI_FILES_PNG", context.allocator)
	g_fvt.png = has_png ? png : ""
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	repo := fvt_repo(home)
	defer delete(repo)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)fvt_state_json(home, repo)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_fvt.quads = diri_os_headless_quad_buf(&g_fvt.qcap)

	picker: [MAX_PICKER_ITEMS]Launcher_Item
	n := launchers_build_project_picker(&g_app.launchers, .EN, &picker)
	files: Launcher_Item
	for it in picker[:n] do if it.kind == .Files do files = it
	if !testing.expect(t, files.kind == .Files, "Files is a launcher") do return

	// From home, on its own, on the project's folder. What was typed stays with the draft.
	start_new_chat_home(&g_app, 0)
	fvt_type("half a thought")
	fvt_settle(20)
	fvt_shot("home-files-chip")
	execute_launcher_item(&g_app, files, 0)
	fv_index_load_now(diff_view_cwd()) // the test thread runs no main queue
	fvt_settle(20)
	fvt_shot("files-launched-alone")
	di := diff_agent_idx(&g_app)
	if !testing.expect(t, di >= 0, "the pane exists") do return
	testing.expect_value(t, g_app.active_agent, di)
	testing.expect_value(t, g_app.agents[di].group, 0)
	testing.expect_value(t, g_dv.mode, Diff_Mode.Files)
	testing.expect_value(t, diff_view_cwd(), repo)
	testing.expect_value(t, diff_view_tid(), "")
	testing.expect_value(t, split_active_index(&g_app), -1)
	testing.expect(t, g_fv.idx != nil && len(g_fv.idx.paths) > 0 && g_fv.side_r.w > 0, "the tree is up")
	draft := home_draft_find(&g_app, 0)
	if testing.expect(t, draft >= 0, "the draft is kept") {
		d := &g_app.home_drafts.d[draft]
		testing.expect_value(t, string(d.text_buf[:d.text_len]), "half a thought")
	}

	// The row carries the open file's name; a name the person gave it stays.
	title :: proc() -> string {
		a := &g_app.agents[diff_agent_idx(&g_app)]
		return string(a.title_buf[:a.title_len])
	}
	testing.expect_value(t, title(), "Files")
	testing.expect_value(t, diff_pane_icon(), UI_Icon.Folder)
	fv_open("src/parser.odin")
	fvt_settle(20)
	fvt_shot("files-title-file")
	testing.expect_value(t, title(), "parser.odin")
	testing.expect_value(t, diff_pane_icon(), UI_Icon.File_06)
	fv_open("Makefile")
	testing.expect_value(t, title(), "Makefile")
	diff_view_set_mode(&g_app, .Changes)
	testing.expect_value(t, title(), "Changes")
	testing.expect_value(t, diff_pane_icon(), UI_Icon.Git_Branch_02)
	diff_view_set_mode(&g_app, .Files)
	testing.expect_value(t, title(), "Makefile")
	g_app.agents[di].named = true
	fv_open("src/parser.odin")
	testing.expect_value(t, title(), "Makefile")
	g_app.agents[di].named = false
	diff_title_sync(&g_app)

	// A relaunch brings it back, though no chat goes with it.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	layout_serialize(&g_app, &sb)
	g_app.agent_count = 0
	_ = app_set_active(&g_app, -1)
	sync_app_from_daemon(&g_app)
	testing.expect_value(t, diff_agent_idx(&g_app), -1)
	layout_restore_from_bytes(&g_app, sb.buf[:])
	di = diff_agent_idx(&g_app)
	if !testing.expect(t, di >= 0, "restored") do return
	testing.expect_value(t, g_app.active_agent, di)
	testing.expect_value(t, g_app.agents[di].group, 0)
	testing.expect_value(t, title(), "parser.odin")

	// A quote from it goes to a new chat in the project.
	testing.expect(t, fv_send_quote_to_composer(&g_app, "src/parser.odin", 13, 13, "for i in 0 ..< rows {", ""), "quoted")
	testing.expect_value(t, g_app.active_agent, -1)
	testing.expect_value(t, g_app.new_chat_group, 0)

	// With ⇧, beside the chat; there is still one pane.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-files"))
	execute_launcher_item(&g_app, files, 0, true)
	fv_index_load_now(diff_view_cwd())
	fvt_settle(20)
	fvt_shot("files-launched-beside")
	si := split_active_index(&g_app)
	if testing.expect(t, si >= 0, "in a split") {
		testing.expect_value(t, g_app.splits[si].pane_count, 2)
		testing.expect_value(t, g_app.splits[si].panes[1], diff_agent_idx(&g_app))
	}
	testing.expect_value(t, diff_view_tid(), "t-files")

	// From home again: it leaves that split.
	start_new_chat_home(&g_app, 0)
	execute_launcher_item(&g_app, files, 0)
	testing.expect_value(t, g_app.active_agent, diff_agent_idx(&g_app))
	testing.expect_value(t, split_active_index(&g_app), -1)

	// Another project's file opens from there while the list is still this one's.
	other := fmt.aprintf("%s/other", home)
	defer delete(other)
	_ = os.make_directory_all(other)
	_ = os.write_entire_file(fmt.tprintf("%s/notes.md", other), transmute([]u8)string("# Notes\n"))
	_, _ = cp_git(other, {"init", "-q", "-b", "main"})
	other_g := add_or_select_project_folder(&g_app, other)
	files_open_project(&g_app, other_g, "")
	testing.expect_value(t, g_fv.idx.cwd, repo)
	fv_index_load_now(other)
	testing.expect_value(t, title(), "Files") // the last project's file is gone
	fv_index_load_now(repo)
	fv_open("notes.md")
	fv_index_load_now(other)
	testing.expect_value(t, title(), "notes.md")
	if testing.expect(t, g_fv.doc != nil, "it stays open once the list lands") {
		testing.expect(t, strings.has_suffix(g_fv.doc.path, "/other/notes.md"), "from its own project")
	}

	// A link to a file in another folder than the list on screen: one click opens it, and names the row.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-files"))
	fv_index_load_now(repo)
	made := fmt.tprintf("%s/made.md", other)
	_ = os.write_entire_file(made, transmute([]u8)string("# Made\n"))
	testing.expect(t, diff_view_open_file(&g_app, other, made, 0, 0), "the link opens")
	fv_index_load_now(other)
	testing.expect_value(t, title(), "made.md")
	testing.expect(t, g_fv.doc != nil && g_fv.doc.kind == .Text, "the file shows after one click")

	// The list is read again only for a file it doesn't have.
	fv_index_request(other) // stays busy: the test thread runs no main queue
	late := fmt.tprintf("%s/late.md", other)
	_ = os.write_entire_file(late, transmute([]u8)string("# Late\n"))
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-files"))
	g_fx_again = false
	_ = diff_view_open_file(&g_app, other, made, 0, 0)
	testing.expect(t, !g_fx_again, "a listed file leaves the list alone")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-files"))
	_ = diff_view_open_file(&g_app, other, late, 0, 0)
	testing.expect(t, g_fx_again, "a new file refreshes the list")
	fv_index_load_now(other)
	fvt_settle(20)
	fvt_shot("files-link-new-file")
	testing.expect_value(t, title(), "late.md")
	if testing.expect(t, g_fv.tree_cur < len(g_fv.rows), "a row is marked") {
		testing.expect_value(t, g_fv.idx.tree.nodes[g_fv.rows[g_fv.tree_cur].node].path, "late.md")
	}

	// ⌘D, then Files: it takes the empty pane.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-files"))
	testing.expect(t, split_open_draft(&g_app, .Row))
	execute_launcher_item(&g_app, files, 0)
	si = split_active_index(&g_app)
	if testing.expect(t, si >= 0, "the split stays") {
		testing.expect_value(t, g_app.splits[si].panes[1], diff_agent_idx(&g_app))
	}
}

@(test)
test_terminal_word_is_file_ref :: proc(t: ^testing.T) {
	ts := term_session_create(80, 6)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string("src/main.odin(379:48) Error: Cannot assign\r\n"))
	w := term_word_at_cell(ts, 5, 0)
	testing.expect_value(t, w, "src/main.odin(379:48)")
	r, ok := file_ref_parse(w, true)
	testing.expect(t, ok, "parses")
	testing.expect_value(t, r.line, i32(379))
	testing.expect_value(t, r.col, i32(48))
}
