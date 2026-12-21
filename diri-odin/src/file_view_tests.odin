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

	// HTML and video files open externally on click instead of replacing the right pane;
	// Option-clicking an HTML file still opens its source in the editor.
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
			testing.expect(t, strings.has_suffix(string(ext_buf[:ext_len]), "/assets/demo.mp4"), "clicking mp4 launches externally")
			testing.expect_value(t, g_fv.doc.rel, "src/parser.odin")
		}
		if ry, ok := find_row_y("assets/demo.html"); testing.expect(t, ok, "demo.html row visible") {
			rx := g_fv.tree_r.x + g_fv.tree_r.w * 0.5
			ext_len = 0
			fvt_click(rx, ry)
			testing.expect(t, strings.has_suffix(string(ext_buf[:ext_len]), "/assets/demo.html"), "clicking html launches externally")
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
