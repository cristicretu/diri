package diri

import "base:runtime"
import "core:fmt"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Tests hold both worker lanes and drive their published requests in order.
// No timing dependence on GCD, a main run loop, or the user's configuration.
changes_test_drain :: proc(app: ^App_State) {
	for _ in 0 ..< 6 {
		slot := g_changes_pending[0] != nil ? 0 : 1
		j := g_changes_pending[slot]
		if j == nil do return
		g_changes_pending[slot] = nil
		if j.preview do j.res, j.problem = changes_preview(j.snap, j.selected, &j.version)
		else do j.snap = changes_discover(j.cwd)
		changes_land(app, j)
		changes_free_job(j)
	}
}

@(test)
test_changes_end_to_end :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	root := changes_fixture(t)
	defer wl_remove_tree(root)
	app := new(App_State)
	defer free(app)
	changes_test_source(app, root)
	old := new(Diff_View)
	defer free(old)
	swap_big(old, &g_dv)
	defer swap_big(old, &g_dv)
	saved := g_changes_busy
	g_changes_busy = {true, true}
	defer g_changes_busy = saved
	store := g_diff_comments
	g_diff_comments = {dir = root}
	defer {diff_comments_clear(&g_diff_comments); delete(g_diff_comments.comments); g_diff_comments = store}
	ftree_build(&g_dv.ctree, {"from/old.ts"})
	g_dv.crows_dirty = true
	ftree_rows(&g_dv.ctree, &g_dv.crows, proc(t: ^Ftree, node: i32, ud: rawptr) -> bool {return true}, nil)
	changes_route(app, root,"t-1559", .Uncommitted)
	testing.expect(t, len(g_dv.crows) == 0 && len(g_dv.ctree.nodes) == 0)
	defer {
		changes_close(&g_dv)
		delete(g_dv.crows)
	}
	changes_test_drain(app)
	m := g_dv.multi
	if !testing.expect(t, m != nil && g_dv.res != nil && len(m.snap.files) == 2) do return
	testing.expect_value(t, m.wanted,"api/src/index.ts")
	testing.expect_value(t, diff_view_cwd(), root)
	changes_select(&g_dv, 1)
	testing.expect(t, g_dv.res == nil && !g_dv.sel.active && !changes_writable(&g_dv))
	changes_select(&g_dv, 0)
	changes_select(&g_dv, 1)
	changes_test_drain(app)
	testing.expect(t, g_dv.res != nil && strings.contains(g_dv.res.patch.text,"'web'"))
	testing.expect(t, changes_writable(&g_dv))
	di := diff_agent_alloc(app, 0)
	app.active_agent = di
	diff_view_build_rows(&g_dv, 640)
	defer {
		delete(g_dv.rows)
		delete(g_dv.row_y)
		delete(g_dv.gaps)
		delete(g_dv.stops)
		delete(g_dv.file_row)
	}
	g_dv.sel = diff_sel_line(0, DIFF_SIDE_NEW, 1)
	diff_view_sel_rows(&g_dv)
	sb := strings.builder_make(context.temp_allocator)
	side_pane_json(app, &sb, di,"right", true)
	pane, err := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	if testing.expect(t, err == nil) {
		obj := pane.(json.Object)
		testing.expect_value(t, json_obj_str(obj,"showing"),"web/src/index.ts")
		testing.expect_value(t, json_obj_str(obj,"root"), root)
		testing.expect_value(t, json_obj_int(obj,"files"), 2)
	}
	testing.expect(t, strings.contains(side_changes_diff().text,"'web'"))
	dv_ctree_refresh(&g_dv)
	changes_activate(app, &g_dv, 0, false)
	b := strings.builder_make(context.temp_allocator)
	layout_write_agent(app, &b, di)
	saved_pane, parse_err := json.parse(transmute([]u8)strings.to_string(b), allocator = context.temp_allocator)
	if !testing.expect(t, parse_err == nil) do return
	changes_close(&g_dv)
	app.agents[0] = app.agents[1]
	app.agent_count, app.active_agent = 1, 0
	id := make_diff(app, saved_pane.(json.Object))
	if !testing.expect(t, id == DIFF_AGENT_ID && g_dv.multi != nil) do return
	changes_test_drain(app)
	m = g_dv.multi
	app.active_agent = diff_agent_idx(app)
	testing.expect(t, m.wanted=="web/src/index.ts" && g_dv.ccollapsed[dv_key(&g_dv,"api")])
	defer delete(g_dv.ccollapsed)
	_ = os.write_entire_file(fmt.tprintf("%s/shared/new.ts", root),"export const count = 1\n")
	fourth := fmt.tprintf("%s/infra", root)
	_ = os.make_directory_all(fourth)
	_, _ = cp_git(fourth, {"init","-q"})
	_ = os.write_entire_file(fmt.tprintf("%s/build.ts", fourth),"export const build = 1\n")
	m.confirm = true
	changes_note_done("t-1559", 4)
	changes_track(app)
	testing.expect(t, !m.confirm && m.scanning && !changes_writable(&g_dv))
	changes_test_drain(app)
	testing.expectf(t, len(m.snap.files) == 4 && len(m.snap.roots) == 4 && m.wanted=="web/src/index.ts","%v", m.snap.issues[:])
	changes_note_done("t-1559", 4)
	for _ in 0 ..< 300 do changes_track(app)
	testing.expect(t, !m.scanning && g_changes_pending[0] == nil && g_changes_pending[1] == nil)

	// The agent finishes while a commit message is being written: words, place and search stay.
	web := fmt.tprintf("%s/web", root)
	_, _ = cp_git(web, {"add", "src/index.ts"})
	changes_refresh(&g_dv)
	changes_test_drain(app)
	m.commit = true
	_ = field_append_text(&m.input, "Fix the login", true)
	g_dv.scroll.offset = 40
	g_df.open = true
	defer diff_find_close(&g_df)
	changes_note_done("t-1559", 5)
	changes_track(app)
	testing.expect(t, m.scanning && !changes_writable(&g_dv) && changes_form_open(&g_dv) && diff_view_has_active_text_field())
	testing.expect(t, changes_bar_key(app, &g_dv, {kind = .Text, text_len = 1, text = {0 = '!'}}))
	changes_test_drain(app)
	testing.expect(t, changes_writable(&g_dv) && m.commit && g_df.open && g_dv.scroll.offset == 40)
	testing.expect_value(t, field_str(&m.input), "Fix the login!")
	// A comment being written is not cut off by a refresh.
	g_dv.editing, m.stale = true, true
	changes_track(app)
	testing.expect(t, g_dv.editing && !m.scanning)
	g_dv.editing = false
}

@(test)
test_changes_visual_png :: proc(t: ^testing.T) {
	dir := os.get_env("DIRI_CHANGES_PNG", context.temp_allocator)
	if dir == "" do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	_ = os.make_directory_all(dir)
	diri_os_wake_owner_only(true)
	defer diri_os_wake_owner_only(false)
	root := changes_fixture(t)
	defer wl_remove_tree(root)
	app := new(App_State)
	defer free(app)
	changes_test_source(app, root)
	app.ws_inspect.changes = .Parent
	app.ws_inspect.editor_label_len = copy(app.ws_inspect.editor_label_buf[:],"Open in Xcode")
	app.ws_inspect.editor_id_len = copy(app.ws_inspect.editor_id_buf[:],"xcode")
	app.voice.speak_mode = .Off
	if !testing.expect(t, diri_os_headless_init(2, 1),"Metal headless") do return
	api, web := fmt.tprintf("%s/api", root), fmt.tprintf("%s/web", root)
	_ = os.write_entire_file(fmt.tprintf("%s/src/index.ts", api),"export const version = 2\n\nexport function health() {\n  return { version, status: 'ok' }\n}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/src/index.ts", web),"export const version = 2\n\nexport async function getProjects() {\n  const response = await fetch('/api/projects')\n  if (!response.ok) throw new Error('Projects unavailable')\n  return response.json()\n}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/src/theme.ts", web),"export const gap = 12\n")
	_ = os.write_entire_file(fmt.tprintf("%s/README.md", api),"# Projects\n")
	_, _ = cp_git(web, {"add","src/theme.ts"})
	old := new(Diff_View)
	defer free(old)
	swap_big(old, &g_dv)
	defer swap_big(old, &g_dv)
	saved := g_changes_busy
	g_changes_busy = {true, true}
	defer g_changes_busy = saved
	store := g_diff_comments
	g_diff_comments = {dir = root}
	defer {diff_comments_clear(&g_diff_comments); delete(g_diff_comments.comments); g_diff_comments = store}
	changes_route(app, root,"t-1559", .Uncommitted)
	defer {changes_close(&g_dv); delete(g_dv.crows)}
	changes_test_drain(app)
	m := g_dv.multi
	if !testing.expect(t, m != nil && g_dv.res != nil) do return
	shot :: proc(t: ^testing.T, app: ^App_State, dir, name: string, w: f32, dark := true, menu := false, classic := false) {
		qcap:i32
		q := diri_os_headless_quad_buf(&qcap)
		h := f32(456)
		if menu do h = 200
		th := theme_build(.Neutral, dark, false)
		if classic do skin_apply_theme(&th, .Mac_OS_X_Aqua)
		b := th.surfaces[1]
		b[3] = 1
		for i in 0 ..< 3 {
			diri_os_headless_frame_tick()
			pane := Rect{0, 0, w, h}
			dl := Draw_List{quads = q, cap = qcap, clip = pane}
			draw_rect(&dl, pane, b)
			im: [4]f32
			if menu {
				p := ws_pop_build(app, 16, 16, 0, 0)
				r := Rect{16, 16, WS_POP_W, p.h}
				draw_surface(&dl, r, 3, 10, &th, 1)
				ws_pop_draw(&dl, app, &p, r, nil, &th, -1, -1)
			} else {
				_ = diff_view_draw(&dl, &th, app, pane, -1, -1, true, false, 1.0/60, &im)
			}
			if i == 2 {
				path := fmt.tprintf("%s/%s.png", dir, name)
				testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &b[0]), name)
			}
		}
	}
	shot(t, app, dir,"01-workspace", WS_POP_W + 32, false, true)
	shot(t, app, dir,"02-api", 960)
	changes_select(&g_dv, changes_find(m.snap,"web/src/index.ts"))
	changes_test_drain(app)
	shot(t, app, dir,"03-web", 960, false)
	{
		files := new(Files_View)
		defer free(files)
		swap_big(&g_fv, files)
		defer swap_big(&g_fv, files)
		g_dv.mode = .Files
		fv_index_load_now(root)
		fv_open(m.wanted, 4, 1, sync = true)
		testing.expect(t, g_fv.doc != nil && fv_rel(g_fv.doc) == m.wanted)
		shot(t, app, dir,"03-web-files", 960, false)
		g_dv.mode = .Changes
		for d in g_fv.docs do fd_destroy(d)
		delete(g_fv.docs)
		delete(g_fv.rows)
		delete(g_fv.expanded)
		files_index_free(g_fv.idx)
	}
	shot(t, app, dir,"04-narrow-preview", 480)
	diff_view_toggle_list(&g_dv)
	shot(t, app, dir,"05-narrow-tree", 480)
	shot(t, app, dir,"06-tree-719", 719, false)
	diff_view_toggle_list(&g_dv)
	shot(t, app, dir,"07-preview-720", 720, false)
	m.commit = true
	_ = field_append_text(&m.input,"Use project spacing", true)
	shot(t, app, dir,"08-commit-staged", 960)
	changes_cancel_form(m)
	m.confirm = true
	shot(t, app, dir,"09-discard", 960, false)
	changes_cancel_form(m)
	diff_comments_add(&g_diff_comments, m.wanted, DIFF_SIDE_NEW, 4, 4,"Handle an empty project list here.","+  const response = await fetch('/api/projects')")
	g_dv.dirty = true
	shot(t, app, dir,"10-comment", 960)
	shot(t, app, dir,"10-comment-narrow", 480, false)
	changes_activate(app, &g_dv, 0, false)
	shot(t, app, dir,"10-fold", 960)
	changes_activate(app, &g_dv, 0, false)
	shot(t, app, dir,"11-comment-classic", 960, false, false, true)
	_ = os.make_directory_all(fmt.tprintf("%s/broken", root))
	_ = os.write_entire_file(fmt.tprintf("%s/broken/.git", root),"gitdir: ../missing\n")
	changes_refresh(&g_dv)
	changes_test_drain(app)
	shot(t, app, dir,"12-partial", 960, false)
	_ = os.write_entire_file(fmt.tprintf("%s/diagram.bin", api),"bin\x00data")
	changes_refresh(&g_dv)
	changes_test_drain(app)
	changes_select(&g_dv, changes_find(m.snap,"api/diagram.bin"))
	changes_test_drain(app)
	shot(t, app, dir,"12-binary", 960)
	_ = os.remove(fmt.tprintf("%s/diagram.bin", api))
	wl_remove_tree(fmt.tprintf("%s/broken", root))
	for repo in ([]string{api, web}) {
		_, _ = cp_git(repo, {"restore","--source=HEAD","--worktree","--staged","--","."})
		_ = os.remove(fmt.tprintf("%s/README.md", repo))
	}
	changes_refresh(&g_dv)
	changes_test_drain(app)
	shot(t, app, dir,"13-clean", 960)
	for repo in ([]string{api, web, fmt.tprintf("%s/shared", root)}) do wl_remove_tree(repo)
	changes_refresh(&g_dv)
	changes_test_drain(app)
	shot(t, app, dir,"14-empty", 960, false)
	testing.expect(t, len(m.snap.files) == 0 && len(m.snap.issues) == 0)
}
