package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The All / Staged / Unstaged filter and the keys of the Changes pane, on a real repository.

@(private = "file")
df_write :: proc(repo, rel, text: string) {
	_ = os.write_entire_file(fmt.tprintf("%s/%s", repo, rel), transmute([]u8)text)
}

@(private = "file")
df_read :: proc(repo, rel: string) -> string {
	b, err := os.read_entire_file(fmt.tprintf("%s/%s", repo, rel), context.temp_allocator)
	return err == nil ? string(b) : ""
}

// 40 numbered lines; the listed ones get " EDIT".
@(private = "file")
df_lines :: proc(edits: ..int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 40 {
		fmt.sbprintf(&b, "line%02d", i)
		for e in edits do if e == i do strings.write_string(&b, " EDIT")
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

@(private = "file")
df_repo :: proc(name: string) -> string {
	repo := fmt.aprintf("%s/../build/test-homes/diff-filter-%s-%d", #directory, name, os.get_pid())
	wl_remove_tree(repo)
	_ = os.make_directory_all(repo)
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	_, _ = cp_git(repo, {"config", "user.name", "Ada"})
	_, _ = cp_git(repo, {"config", "user.email", "ada@example.com"})
	return repo
}

@(private = "file")
df_load :: proc(repo: string, filter: Diff_Filter) -> Diff_Patch {
	p, _, _ := diff_load(repo, "", .Uncommitted, runtime.heap_allocator(), filter)
	return p
}

@(private = "file")
df_names :: proc(p: ^Diff_Patch) -> string {
	b := strings.builder_make(context.temp_allocator)
	for &f, i in p.files {
		if i > 0 do strings.write_byte(&b, ' ')
		strings.write_string(&b, diff_file_display_path(&f))
	}
	return strings.to_string(b)
}

// Puts a freshly loaded diff in the cache, as the background job does.
@(private = "file")
df_install :: proc(repo: string, filter: Diff_Filter) {
	h := runtime.heap_allocator()
	r := new(Diff_Result, h)
	p, label, err := diff_load(repo, "", .Uncommitted, h, filter)
	r.cwd = strings.clone(repo, h)
	r.scope, r.filter, r.patch = .Uncommitted, filter, p
	r.label = strings.clone(label, h)
	r.err = strings.clone(err, h)
	diff_cache_install(r)
}

@(test)
test_diff_filter_staged_unstaged_and_unstage_hunk :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	repo := df_repo("load")
	defer { wl_remove_tree(repo); delete(repo) }
	df_write(repo, "a.txt", df_lines())
	df_write(repo, "b.txt", "beta\n")
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"commit", "-q", "-m", "init"})

	// a.txt: lines 2 and 20 staged, 38 not. new.txt is untracked, b.txt fully staged.
	df_write(repo, "a.txt", df_lines(2, 20))
	df_write(repo, "b.txt", "beta two\n")
	_, _ = cp_git(repo, {"add", "-A"})
	df_write(repo, "a.txt", df_lines(2, 20, 38))
	df_write(repo, "new.txt", "new\n")

	all := df_load(repo, .All)
	defer diff_patch_destroy(&all)
	testing.expect_value(t, df_names(&all), "a.txt b.txt new.txt")
	testing.expect_value(t, all.files[0].hunk_count, 3)

	staged := df_load(repo, .Staged)
	defer diff_patch_destroy(&staged)
	testing.expect_value(t, df_names(&staged), "a.txt b.txt")
	testing.expect_value(t, staged.files[0].hunk_count, 2)
	// Hidden lines come from the index, not from the work tree's newer copy.
	f := &staged.files[0]
	if testing.expect_value(t, f.ctx_n, 40) do testing.expect_value(t, staged.ctx_lines[f.ctx_first + 37].text, "line38")

	unstaged := df_load(repo, .Unstaged)
	defer diff_patch_destroy(&unstaged)
	testing.expect_value(t, df_names(&unstaged), "a.txt new.txt")
	testing.expect_value(t, unstaged.files[0].hunk_count, 1)

	// Unstage hunk takes line 20 out of the index and leaves the work tree alone.
	before := df_read(repo, "a.txt")
	ok, em := diff_git_unstage_hunk_sync(repo, diff_build_hunk_patch(&staged, 0, staged.files[0].first_hunk + 1))
	testing.expectf(t, ok, "unstage hunk: %s", em)
	cached, _ := cp_git(repo, {"diff", "--cached", "--", "a.txt"})
	testing.expect(t, strings.contains(cached, "+line02 EDIT") && !strings.contains(cached, "line20 EDIT"), "only line 2 stays staged")
	testing.expect_value(t, df_read(repo, "a.txt"), before)

	// From Unstaged, a hunk stages and discards against the index.
	un2 := df_load(repo, .Unstaged)
	defer diff_patch_destroy(&un2)
	testing.expect_value(t, un2.files[0].hunk_count, 2)
	ok, em = diff_git_stage_hunk_sync(repo, diff_build_hunk_patch(&un2, 0, un2.files[0].first_hunk))
	testing.expectf(t, ok, "stage hunk: %s", em)
	ok, em = diff_git_discard_hunk_sync(repo, diff_build_hunk_patch(&un2, 0, un2.files[0].first_hunk + 1), staged = false)
	testing.expectf(t, ok, "discard hunk: %s", em)
	testing.expect_value(t, df_read(repo, "a.txt"), df_lines(2, 20))
	cached, _ = cp_git(repo, {"diff", "--cached", "--", "a.txt"})
	testing.expect(t, strings.contains(cached, "+line20 EDIT"), "line 20 staged again")
}

// Discard in the Unstaged view never reaches what is staged.
@(test)
test_diff_discard_unstaged_keeps_staged :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	repo := df_repo("discard")
	defer { wl_remove_tree(repo); delete(repo) }
	df_write(repo, "a.txt", "one\n")
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"commit", "-q", "-m", "init"})
	df_write(repo, "a.txt", "staged\n")
	df_write(repo, "added.txt", "staged new\n")
	_, _ = cp_git(repo, {"add", "-A"})
	df_write(repo, "a.txt", "staged\nthen more\n")
	df_write(repo, "added.txt", "staged new\nthen more\n")
	df_write(repo, "scratch.txt", "scratch\n")

	for rel in ([3]string{"a.txt", "added.txt", "scratch.txt"}) {
		ok, em := diff_git_discard_unstaged_sync(repo, rel)
		testing.expectf(t, ok, "discard %s: %s", rel, em)
	}
	testing.expect_value(t, df_read(repo, "a.txt"), "staged\n")
	testing.expect_value(t, df_read(repo, "added.txt"), "staged new\n")
	testing.expect(t, !os.exists(fmt.tprintf("%s/scratch.txt", repo)), "untracked file removed")
	names, _ := cp_git(repo, {"diff", "--cached", "--name-only"})
	testing.expect_value(t, names, "a.txt\nadded.txt")
}

@(test)
test_diff_filter_before_first_commit_and_in_a_conflict :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	repo := df_repo("unborn")
	defer { wl_remove_tree(repo); delete(repo) }
	df_write(repo, "a.txt", "one\ntwo\n")
	_, _ = cp_git(repo, {"add", "-A"})
	df_write(repo, "a.txt", "one\nTWO\n")
	{
		staged := df_load(repo, .Staged)
		defer diff_patch_destroy(&staged)
		testing.expect_value(t, df_names(&staged), "a.txt")
		testing.expect_value(t, staged.files[0].status, Diff_File_Status.Added)
		testing.expect_value(t, staged.files[0].additions, 2)
		unstaged := df_load(repo, .Unstaged)
		defer diff_patch_destroy(&unstaged)
		testing.expect_value(t, unstaged.files[0].additions, 1)
	}
	// A conflicted file reads as an ordinary diff against our side.
	_, _ = cp_git(repo, {"commit", "-q", "-a", "-m", "init"})
	_, _ = cp_git(repo, {"checkout", "-q", "-b", "other"})
	df_write(repo, "a.txt", "one\ntheirs\n")
	_, _ = cp_git(repo, {"commit", "-q", "-a", "-m", "theirs"})
	_, _ = cp_git(repo, {"checkout", "-q", "main"})
	df_write(repo, "a.txt", "one\nours\n")
	_, _ = cp_git(repo, {"commit", "-q", "-a", "-m", "ours"})
	_, _ = cp_git(repo, {"merge", "other"})
	unstaged := df_load(repo, .Unstaged)
	defer diff_patch_destroy(&unstaged)
	if testing.expect_value(t, df_names(&unstaged), "a.txt") do testing.expect_value(t, unstaged.files[0].additions, 4)
}

@(private = "file")
df_key :: proc(app: ^App_State, s: string, phase: i32 = 0) {
	ev := Event{kind = .Text, text_len = i32(len(s)), phase = phase}
	copy(ev.text[:], s)
	_ = diff_view_event(app, ev)
}

@(test)
test_diff_filter_reset_and_keys :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	repo := df_repo("keys")
	saved := g_dv
	g_dv = {}
	app := new(App_State)
	defer {
		diff_find_close(&g_df)
		diff_git_cancel_input()
		diff_git_status_free(&g_dga.status)
		g_dga.cwd_len = 0
		g_dga.busy_op = .None
		delete(g_dv.rows)
		delete(g_dv.row_y)
		delete(g_dv.file_row)
		delete(g_dv.stops)
		delete(g_dv.gaps)
		g_dv = saved
		g_dv.res = nil
		free(app)
		wl_remove_tree(repo)
		delete(repo)
	}
	for n in ([4]string{"a.txt", "b.txt", "c.txt", "d.txt"}) do df_write(repo, n, df_lines())
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"commit", "-q", "-m", "init"})
	df_write(repo, "a.txt", df_lines(5, 30))
	df_write(repo, "b.txt", df_lines(5))
	_, _ = cp_git(repo, {"add", "b.txt"})
	df_write(repo, "c.txt", df_lines(5, 20))
	df_write(repo, "d.txt", df_lines(20))

	v := &g_dv
	v.scope = .Uncommitted
	ws_set(v.cwd[:], &v.cwd_len, repo)
	diff_git_status_load_now(repo)
	df_install(repo, .All)
	df_install(repo, .Staged)
	df_install(repo, .Unstaged)
	testing.expect(t, diff_view_filter_shown(), "shown while something is staged")

	app.agent_count = 1
	app.agents[0].data = Diff_Data{}
	v.drawn = true
	v.pane_r = {0, 0, 800, 400}
	v.body_r = {0, 0, 800, 300}
	diff_view_build_rows(v, 800)
	a, b, c, d := v.file_row[0], v.file_row[1], v.file_row[2], v.file_row[3]

	// ] [ step through files and stop at the ends.
	df_key(app, "]")
	testing.expect_value(t, v.nav.row, b)
	testing.expect_value(t, v.scroll.offset, v.row_y[b])
	df_key(app, "]")
	df_key(app, "]")
	df_key(app, "]")
	testing.expect_value(t, v.nav.row, d)
	testing.expect_value(t, diff_nav_file(v), 3) // reached, though it is too short to scroll to the top
	testing.expect(t, v.scroll.offset < v.row_y[d], "the last file can't reach the top")
	df_key(app, "[")
	testing.expect_value(t, v.nav.row, c)
	// J K also stop at the later hunks, under the sticky file header.
	df_key(app, "j")
	testing.expect_value(t, v.rows[v.nav.row].kind, Diff_Row_Kind.Gap)
	testing.expect_value(t, int(v.rows[v.nav.row].file), 2)
	df_key(app, "j")
	testing.expect_value(t, v.nav.row, d)
	for _ in 0 ..< 3 do df_key(app, "k") // c's hunk, c, b
	testing.expect_value(t, v.nav.row, b)
	df_key(app, "k")
	testing.expect_value(t, int(v.rows[v.nav.row].file), 0)
	testing.expect_value(t, v.scroll.offset, v.row_y[v.nav.row] - DIFF_ROW_FILE_H)
	// Scrolling lets go: from inside a file, [ goes to its own top first.
	_ = diff_view_event(app, Event{kind = .Key_Down, key = .Down})
	testing.expect(t, !diff_nav_live(v), "arrows still scroll")
	df_key(app, "[")
	testing.expect_value(t, v.nav.row, a)
	testing.expect_value(t, v.scroll.offset, 0)

	// Typing in find, a comment or the commit box is text, not a command.
	_ = diff_view_event(app, Event{kind = .Key_Down, key = .F, mods = MOD_CMD})
	df_key(app, "s")
	df_key(app, "]")
	testing.expect_value(t, field_str(&g_df.field), "s]")
	testing.expect_value(t, v.nav.row, a)
	_ = diff_view_event(app, Event{kind = .Key_Down, key = .Escape})
	testing.expect(t, !g_df.open, "Esc closes find")
	diff_git_open_input(.Commit)
	df_key(app, "s")
	testing.expect_value(t, field_str(&g_dga.input), "s")
	diff_git_cancel_input()
	v.editing = true
	df_key(app, "s")
	testing.expect_value(t, field_str(&v.edit_field), "s")
	v.editing = false
	v.dirty = true
	testing.expect_value(t, g_dga.busy_op, Diff_Git_Op.None)

	// Unstaged: S stages the current file (held, it does nothing). No main loop runs here, so wait
	// for git and reload by hand.
	diff_view_set_filter(.Unstaged)
	testing.expect_value(t, df_names(&v.res.patch), "a.txt c.txt d.txt")
	diff_view_build_rows(v, 800)
	df_key(app, "]")
	df_key(app, "s", KEY_PHASE_REPEAT)
	testing.expect_value(t, g_dga.busy_op, Diff_Git_Op.None)
	df_key(app, "s")
	testing.expect_value(t, g_dga.busy_op, Diff_Git_Op.Stage_File)
	names := ""
	for _ in 0 ..< 200 {
		names, _ = cp_git(repo, {"diff", "--cached", "--name-only"})
		if names == "b.txt\nc.txt" do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect_value(t, names, "b.txt\nc.txt")
	g_dga.busy_op = .None
	diff_git_status_load_now(repo)
	df_install(repo, .Unstaged)
	diff_view_build_rows(v, 800)
	testing.expect_value(t, df_names(&v.res.patch), "a.txt d.txt")
	testing.expect_value(t, diff_nav_file(v), 1) // the next file took its place
	testing.expect(t, diff_nav_live(v), "still on it")

	// Back to All when nothing is staged any more.
	diff_view_set_filter(.Staged)
	diff_view_on_git_status()
	testing.expect_value(t, v.filter, Diff_Filter.Staged)
	_, _ = cp_git(repo, {"commit", "-q", "-m", "staged ones"})
	diff_git_status_load_now(repo)
	diff_view_on_git_status()
	testing.expect_value(t, v.filter, Diff_Filter.All)
	testing.expect(t, !diff_view_filter_shown(), "and the filter is gone")
	testing.expect(t, v.res != nil && v.res.filter == .All, "showing everything")
}

// Opt-in: DIRI_DIFF_FILTER_PNG=<dir> renders the filter (dark and light), the narrow pane, the empty
// Unstaged view, and the frames of a keyboard run.
@(test)
test_diff_filter_visual_png :: proc(t: ^testing.T) {
	png, has_png := os.lookup_env("DIRI_DIFF_FILTER_PNG", context.allocator)
	if !has_png do return
	defer delete(png)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/diff-filter-png-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/demo/src", home))
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(png)
	defer { wl_remove_tree(home); delete(home) }
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		diff_git_status_free(&g_dga.status)
		g_dga.cwd_len = 0
		g_dv.filter, g_dv.nav = .All, {}
		g_dv.cwd_len, g_dv.tid_len, g_dv.res = 0, 0, nil
		g_diff_nav_motion = false
	}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)

	repo := fmt.aprintf("%s/demo", home)
	defer delete(repo)
	server :: proc(port, log, stop: string) -> string {
		return fmt.tprintf("package demo\n\nimport \"core:fmt\"\n\nPORT :: %s\n\nstart_server :: proc() {{\n\tfmt.println(\"listening on\", PORT)\n}}\n\n" +
			"// Accepts one connection and hands it to a worker.\naccept :: proc(s: ^Server) {{\n\tconn := net_accept(s.sock)\n\tif conn == nil do return\n\tqueue_push(&s.work, conn)\n}}\n\n" +
			"log_request :: proc(r: Request) {{\n\tfmt.println(%s)\n}}\n\n" +
			"find_route :: proc(path: string) -> Handler {{\n\tfor r in routes {{\n\t\tif r.path == path do return r.handler\n\t}}\n\treturn not_found\n}}\n\n" +
			"stop_server :: proc() {{\n\t%s\n}}\n", port, log, stop)
	}
	old := [3]string{"8080", "r.path", "fmt.println(\"stopping\")"}
	df_write(repo, "src/server.odin", server(old[0], old[1], old[2]))
	df_write(repo, "src/config.odin", "package demo\n\nMAX_CONNS :: 32\nTIMEOUT_S :: 30\n")
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	_, _ = cp_git(repo, {"config", "user.name", "Ada"})
	_, _ = cp_git(repo, {"config", "user.email", "ada@example.com"})
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"commit", "-q", "-m", "initial"})
	_, _ = cp_git(repo, {"checkout", "-q", "-b", "feat/server-port"})
	df_write(repo, "src/config.odin", "package demo\n\nMAX_CONNS :: 128\nTIMEOUT_S :: 30\n")
	df_write(repo, "src/server.odin", server("9090", "r.method, r.path", old[2]))
	_, _ = cp_git(repo, {"add", "-A"})
	df_write(repo, "src/server.odin", server("9090", "r.method, r.path", "drain(&workers)"))
	df_write(repo, "src/workers.odin", "package demo\n\n// Waits for running requests before the process exits.\ndrain :: proc(w: ^Workers) {\n\tfor w.busy > 0 do wait(w)\n}\n")

	state_path := fmt.tprintf("%s/.diri-odin/state.json", home)
	df_write(home, ".diri-odin/state.json", fmt.tprintf(`{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-st"}},"groups":[{{"name":"demo","path":"%s"}}],"threads":[{{"id":"t-st","group_idx":0,"title":"Move the server to 9090","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"Move the server to port 9090 and drain requests on shutdown","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","text":"Done. The port and connection limit changed, requests log their method, and shutdown waits for running requests.","steps":[]}}]}}]}}`, repo, repo, diri_now_unix()))
	app_init()
	if !testing.expect(t, store_state_load(state_path, &g_app.client.state), "state loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-st" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	Shot :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
		png:   string,
	}
	s := Shot{w = 1840, h = 860, png = png}
	s.quads = diri_os_headless_quad_buf(&s.cap)
	step :: proc(s: ^Shot, text := "") {
		dark: bool
		ime: [4]f32
		ev := [1]Event{{kind = .Text, text_len = i32(len(text))}}
		copy(ev[0].text[:], text)
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(ev[:]), len(text) > 0 ? 1 : 0, s.w, s.h, 1.0 / 60, s.quads, s.cap, &s.qc, &s.bg, &dark, &ime)
	}
	save :: proc(s: ^Shot, name: string) {
		b := s.bg
		b[3] = 1
		_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/%s.png", s.png, name), context.temp_allocator), s.qc, s.w, s.h, &b[0])
	}
	pair :: proc(s: ^Shot, name: string) {
		for _ in 0 ..< 8 do step(s)
		save(s, fmt.tprintf("%s-dark", name))
		toggle_dark_mode(&g_app)
		for _ in 0 ..< 10 do step(s)
		save(s, fmt.tprintf("%s-light", name))
		toggle_dark_mode(&g_app)
		for _ in 0 ..< 10 do step(s)
	}
	reload :: proc(repo: string) {
		for f in Diff_Filter do df_install(repo, f)
		diff_git_status_load_now(repo)
	}

	for _ in 0 ..< 10 do step(&s)
	diff_view_open(&g_app, repo, false)
	if di := diff_agent_idx(&g_app); di >= 0 do if si, pi := find_split_for_agent(&g_app, di); si >= 0 do focus_split_pane(&g_app, si, pi)
	reload(repo)
	testing.expect_value(t, g_dga.status.staged_count, 2)
	pair(&s, "all")
	diff_view_set_filter(.Staged)
	pair(&s, "staged")
	testing.expect(t, g_dv.filter_r[1].w > 0 && g_dv.stage_hit_count > 0, "filter and actions drawn")
	for h in g_dv.stage_hits[:g_dv.stage_hit_count] do testing.expect(t, h.action == .Unstage_File || h.action == .Unstage_Hunk, "Staged only offers unstaging")
	diff_view_set_filter(.Unstaged)
	pair(&s, "unstaged")
	for h in g_dv.stage_hits[:g_dv.stage_hit_count] { // the key in the button's tooltip
		if h.action != .Stage_File || h.file != 0 do continue
		g_app.mouse_x, g_app.mouse_y = h.r.x + 8, h.r.y + 8
		break
	}
	for _ in 0 ..< 90 { // tooltips wait on the wall clock
		step(&s)
		time.sleep(10 * time.Millisecond)
	}
	save(&s, "tooltip")
	g_app.mouse_x, g_app.mouse_y = 0, 0

	// The keys, one frame per 1/60 s, with the diff taller than the pane.
	diff_view_set_filter(.All)
	s.h = 560
	g_diff_nav_motion = true
	for _ in 0 ..< 20 do step(&s)
	n := 0
	for k in ([5]string{"]", "j", "j", "]", "["}) {
		step(&s, k)
		for _ in 0 ..< 14 {
			save(&s, fmt.tprintf("keys-%03d", n))
			n += 1
			step(&s)
		}
	}
	s.h = 860

	// Too narrow for the toolbar: a row of its own.
	s.w = 1180
	diff_view_set_filter(.Staged)
	pair(&s, "narrow")
	s.w = 1840

	// Everything staged.
	_, _ = cp_git(repo, {"add", "-A"})
	diff_view_set_filter(.Unstaged)
	reload(repo)
	pair(&s, "all-staged")

	// Nothing staged: no filter.
	_, _ = cp_git(repo, {"reset", "-q"})
	reload(repo)
	diff_view_on_git_status()
	pair(&s, "none-staged")
	testing.expect_value(t, g_dv.filter, Diff_Filter.All)
	testing.expect_value(t, g_dv.filter_r[0].w, 0)
}
