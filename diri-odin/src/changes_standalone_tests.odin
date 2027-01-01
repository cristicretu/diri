package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Follow the Files launcher, including the empty src it writes to a saved
// window. The test owns the Git queue and drains it after each interaction.
@(test)
test_changes_standalone :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/diri-standalone-%d", TEST_TMP, os.get_pid())
	defer {wl_remove_tree(home); delete(home)}
	_ = os.make_directory_all(home)
	os.set_env("HOME", home)
	root := strings.clone(changes_fixture(t))
	defer {wl_remove_tree(root); delete(root)}
	png := os.get_env("DIRI_STANDALONE_PNG", context.allocator)
	defer delete(png)
	if png != "" do _ = os.make_directory_all(png)
	diri_os_wake_owner_only(true)
	defer diri_os_wake_owner_only(false)
	app_init()
	app := &g_app
	prev_files := new(Files_View)
	defer free(prev_files)
	swap_big(prev_files, &g_fv)
	defer {
		for doc in g_fv.docs do fd_destroy(doc)
		delete(g_fv.docs)
		delete(g_fv.rows)
		delete(g_fv.expanded)
		files_index_free(g_fv.idx)
		swap_big(prev_files, &g_fv)
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"alerts_on":false,"sounds_on":false},"groups":[{"name":"Demo","path":`)
	json_write_str(&sb, root)
	strings.write_string(&sb, `}],"threads":[{"id":"t-hi","group_idx":0,"title":"hi","cwd":`)
	json_write_str(&sb, root)
	strings.write_string(&sb, `,"model_id":"claude-opus-5-5","messages":[]}]}`)
	path := fmt.tprintf("%s/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, sb.buf[:]) == nil && store_state_load(path, &app.client.state)) do return
	app.client.has_state = true
	sync_app_from_daemon(app)
	app.onboarding.active = false
	old := new(Diff_View)
	defer free(old)
	swap_big(old, &g_dv)
	defer swap_big(old, &g_dv)
	busy := g_changes_busy
	g_changes_busy = {true, true}
	defer g_changes_busy = busy
	old_rev := g_dga.done_rev
	defer g_dga.done_rev = old_rev
	store := g_diff_comments
	g_diff_comments = {dir = home}
	defer {
		changes_close(&g_dv)
		delete(g_dv.crows)
		delete(g_dv.rows)
		delete(g_dv.row_y)
		delete(g_dv.gaps)
		delete(g_dv.stops)
		delete(g_dv.file_row)
		delete(g_dv.ccollapsed)
		diff_comments_clear(&g_diff_comments)
		delete(g_diff_comments.comments)
		g_diff_comments = store
		store_state_destroy(&app.client.state)
		app.client.state = {}
		app.client.has_state = false
		app.agent_count, app.active_agent = 0, -1
		app.splits = {}
		app.home_drafts = {}
		field_clear(&app.composer_field)
	}
	if !testing.expect(t, diri_os_headless_init(2, 1)) do return
	frame :: proc(t: ^testing.T, dir, name: string) {
		qcap, qc: i32
		quads := diri_os_headless_quad_buf(&qcap)
		bg, ime: [4]f32
		dark: bool
		for _ in 0 ..< 12 {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, 1280, 720, 1.0/60, quads, qcap, &qc, &bg, &dark, &ime)
		}
		if dir != "" {
			bg[3] = 1
			path := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", dir, name), context.temp_allocator)
			testing.expect(t, diri_os_headless_render_png(path, qc, 1280, 720, &bg[0]))
		}
	}
	click :: proc(t: ^testing.T, app: ^App_State, r: Rect) {
		testing.expect(t, r.w > 0 && diff_view_event(app, {kind = .Mouse_Down, x = r.x + r.w/2, y = r.y + r.h/2}))
		_ = diff_view_event(app, {kind = .Mouse_Up, x = r.x + r.w/2, y = r.y + r.h/2})
		app.mouse_down = false
		app.mouse_x, app.mouse_y = -1, -1
	}
	start_new_chat_home(app, 0)
	execute_launcher_item(app, Launcher_Item{kind = .Files, id = "files"}, 0)
	di := diff_agent_idx(app)
	if !testing.expect(t, di >= 0 && app.active_agent == di && diff_view_tid() == "" && g_dv.mode == .Files) do return
	if !testing.expect(t, g_dv.multi != nil && g_dv.multi.scanning, "a project without a source chat starts discovery") do return
	fv_index_load_now(root)
	changes_test_drain(app)
	frame(t, png, "01-files")
	click(t, app, g_dv.mode_r[int(Diff_Mode.Changes)])
	frame(t, png, "02-api")
	m := g_dv.multi
	if !testing.expect(t, m != nil && m.snap != nil && len(m.snap.files) == 2 && g_dv.res != nil) do return
	dv_ctree_refresh(&g_dv)
	testing.expect(t, len(g_dv.crows) == 6 && g_dv.crows[0].name == "api" && g_dv.crows[3].name == "web")
	testing.expect(t, m.wanted == "api/src/index.ts" && len(g_dv.res.patch.files) == 1 && changes_writable(&g_dv))
	testing.expect(t, g_dv.list_r.w > 0 && g_dv.body_r.w > 0 && m.bar.stage.w > 0)
	app.agents[di].group = -1
	testing.expect(t, changes_prepare_write(app, &g_dv, .Stage_File) == nil)
	app.agents[di].group = 0
	testing.expect(t, !changes_target_valid(app, "missing", root, 0))
	testing.expect(t, !changes_target_valid(app, "", root, -1))
	testing.expect(t, !changes_target_valid(app, "", fmt.tprintf("%s/api", root), 0))
	click(t, app, Rect{g_dv.list_r.x, g_dv.list_r.y + 5 * FV_ROW_H, g_dv.list_r.w, FV_ROW_H})
	changes_test_drain(app)
	frame(t, png, "03-web")
	testing.expect(t, g_dv.res != nil && m.wanted == "web/src/index.ts" && strings.contains(g_dv.res.patch.text, "'web'"))

	// Leaving the standalone row detaches its preview. Re-entering must
	// reload it, not route through the newly focused chat.
	select_agent(app, find_agent_idx_by_id(app, "t-hi"))
	changes_track(app)
	testing.expect(t, m.suspended && !changes_writable(&g_dv))
	select_agent(app, diff_agent_idx(app))
	changes_track(app)
	changes_test_drain(app)
	testing.expect(t, g_dv.res != nil && m.wanted == "web/src/index.ts" && diff_view_tid() == "")

	diff_view_set_mode(app, .Files)
	fv_open("web/src/index.ts", sync = true)
	if !testing.expect(t, g_fv.doc != nil) do return
	fd_insert(g_fv.doc, "// Review web\n")
	testing.expect(t, fv_save() && m.scanning)
	diff_view_set_mode(app, .Changes)
	changes_test_drain(app)
	testing.expect(t, g_dv.res != nil && strings.contains(g_dv.res.patch.text, "Review web"))

	restore :: proc(t: ^testing.T, app: ^App_State) {
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		layout_serialize(app, &b)
		testing.expect(t, strings.contains(strings.to_string(b), `"src":""`))
		changes_close(&g_dv)
		app.splits = {}
		app.agent_count = 0
		_ = app_set_active(app, -1)
		sync_app_from_daemon(app)
		layout_restore_from_bytes(app, b.buf[:])
		changes_test_drain(app)
	}
	diff_view_set_mode(app, .Files)
	restore(t, app)
	if !testing.expect(t, g_dv.mode == .Files && g_fv.doc != nil && fv_rel(g_fv.doc) == "web/src/index.ts") do return
	diff_view_set_mode(app, .Changes)
	restore(t, app)
	m = g_dv.multi
	if !testing.expect(t, m != nil && g_dv.res != nil && m.wanted == "web/src/index.ts" && diff_view_tid() == "") do return
	testing.expect(t, split_active_index(app) == -1)
	frame(t, png, "04-restored")
	// Standalone comments and quotes go to this project's new chat draft.
	diff_comments_add(&g_diff_comments, m.wanted, DIFF_SIDE_NEW, 1, 1, "Review this", "")
	g_dv.dirty = true
	frame(t, png, "04-comment")
	click(t, app, g_dv.send_r)
	testing.expect(t, app.active_agent == -1 && app.new_chat_group == 0)
	testing.expect(t, strings.contains(field_str(&app.composer_field), "web/src/index.ts:1"))
	select_agent(app, diff_agent_idx(app))
	testing.expect(t, fv_send_quote_to_composer(app, m.wanted, 1, 1, "Review web", ""))
	testing.expect(t, app.active_agent == -1 && app.new_chat_group == 0)
	select_agent(app, diff_agent_idx(app))
	testing.expect(t, split_put(app, diff_agent_idx(app), find_agent_idx_by_id(app, "t-hi"), .Right))
	restore(t, app)
	m = g_dv.multi
	if !testing.expect(t, split_active_index(app) >= 0 && m != nil && g_dv.res != nil && diff_view_tid() == "") do return
	frame(t, png, "05-split")
	testing.expect(t, g_dv.pane_r.w < 720 && g_dv.list_tog_r.w > 0)
	diff_view_toggle_list(&g_dv)
	frame(t, png, "06-tree")
	testing.expect(t, g_dv.list_r.w == g_dv.pane_r.w && m.narrow_list)
	changes_activate(app, &g_dv, 5, false)
	testing.expect(t, !m.narrow_list)

	// Run exactly the request that the footer would enqueue, with no
	// background main queue in this headless test.
	write :: proc(t: ^testing.T, app: ^App_State, op: Diff_Git_Op) {
		j := changes_prepare_write(app, &g_dv, op)
		if !testing.expect(t, j != nil) do return
		testing.expect_value(t, j.tid, "")
		j.ok = changes_execute(j)
		testing.expectf(t, j.ok, "%v on %s", op, g_dv.multi.wanted)
		changes_write_done(j)
		changes_track(app)
		changes_test_drain(app)
	}
	write(t, app, .Stage_File)
	write(t, app, .Unstage_File)
	write(t, app, .Stage_File)
	m.commit = true
	_ = field_append_text(&m.input, "Review web", true)
	// A refused commit keeps the words and says why, even when a refresh came in between.
	hooks := fmt.aprintf("%s/web/.git/hooks", root)
	defer delete(hooks)
	_ = os.make_directory_all(hooks)
	_ = os.write_entire_file(fmt.tprintf("%s/pre-commit", hooks), "#!/usr/bin/env sh\necho 'lint: 2 problems' >&2\nexit 1\n")
	when ODIN_OS != .Windows do _ = os.chmod(fmt.tprintf("%s/pre-commit", hooks), os.perm(0o755))
	refused := changes_prepare_write(app, &g_dv, .Commit)
	if !testing.expect(t, refused != nil) do return
	refused.ok = changes_execute(refused)
	changes_refresh(&g_dv)
	frame(t, png, "06-refreshing")
	changes_test_drain(app)
	changes_write_done(refused)
	frame(t, png, "06-refused")
	testing.expect(t, m.failed && m.commit && m.error == "lint: 2 problems" && field_str(&m.input) == "Review web")
	_ = os.remove(fmt.tprintf("%s/pre-commit", hooks))
	write(t, app, .Commit)
	testing.expect(t, !m.commit && !m.failed && field_str(&m.input) == "")
	api := fmt.tprintf("%s/api", root)
	web := fmt.tprintf("%s/web", root)
	log, _ := cp_git(web, {"log", "-1", "--format=%s"})
	testing.expect_value(t, log, "Review web")
	log, _ = cp_git(api, {"log", "-1", "--format=%s"})
	testing.expect_value(t, log, "initial")
	testing.expect_value(t, m.wanted, "api/src/index.ts")
	m.confirm = true
	write(t, app, .Discard_File)
	testing.expect(t, len(m.snap.files) == 0 && m.snap.kind == .Parent && !changes_writable(&g_dv))
	files_open_project(app, 0, "")
	diff_view_set_mode(app, .Changes)
	frame(t, png, "07-clean")
	testing.expect(t, g_dv.res == nil && changes_notice(m) == "" && changes_message(m) == "No uncommitted changes")
	for repo in ([]string{"api", "web", "shared"}) do wl_remove_tree(fmt.tprintf("%s/%s", root, repo))
	click(t, app, g_dv.refresh_r)
	changes_test_drain(app)
	frame(t, png, "08-empty")
	testing.expect(t, m.snap.kind == .Empty && changes_message(m) == "No repositories found")
}
