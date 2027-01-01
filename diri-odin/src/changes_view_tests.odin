package diri

import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"

changes_test_source :: proc(app: ^App_State, cwd: string) {
	app.agent_count, app.group_count, app.active_agent = 1, 1, 0
	a := &app.agents[0]
	a.id_len = copy(a.id_buf[:],"t-1559")
	app.client.has_state = true
	app.client.state.threads = make([dynamic]Store_Thread, context.temp_allocator)
	app.client.state.groups = make([dynamic]Store_Group, context.temp_allocator)
	append(&app.client.state.groups, Store_Group{path = cwd})
	append(&app.client.state.threads, Store_Thread{id="t-1559", cwd = cwd})
}

@(test)
test_changes_tree_and_preview :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	changes_test_source(app,"/work")
	app.ws_inspect.changes = .Parent
	p := ws_pop_build(app, 0, 0, 0, 0)
	testing.expect(t, p.plan.changes && !p.plan.git && p.changes_r.y == 6 && p.pr_r.h == 0 && p.fi_r.y == 6+WS_ROW_H+WS_POP_GAP)
	app.client.state.threads[0].host = "remote"
	testing.expect(t, !changes_source(app, 0,"/work"))
	app.client.state.threads[0].host = ""
	testing.expect(t, !changes_source(app, 0,"/work/sub"))
	app.client.state.threads[0].group_idx = -1
	testing.expect(t, !changes_source(app, 0,"/work"))
	v := new(Diff_View)
	defer free(v)
	v.multi = new(Changes_View, context.temp_allocator)
	ftree_build(&v.ctree, {"api/src/index.ts","web/src/index.ts"}, context.temp_allocator)
	v.crows = make([dynamic]Ftree_Row, context.temp_allocator)
	v.crows_dirty = true
	dv_ctree_refresh(v)
	if testing.expect_value(t, len(v.crows), 6) {
		testing.expect_value(t, v.crows[0].name,"api")
		testing.expect_value(t, v.crows[3].name,"web")
		testing.expect_value(t, v.ctree.nodes[v.crows[5].node].entry, i32(1))
	}
	v.pane_r.w = 719
	diff_view_toggle_list(v)
	w, fits := dv_side_w(v, 719)
	testing.expect(t, fits && w == 719)
	testing.expect(t, changes_key(app, v, {kind = .Key_Down, key = .Escape}) && !v.multi.narrow_list)
	w, fits = dv_side_w(v, 720)
	testing.expect(t, fits && w > 0 && w < 720)
}

@(test)
test_changes_races :: proc(t: ^testing.T) {
	m := Changes_View{cwd="/work", tid="t", generation = 1, seq = 1}
	old := Changes_Job{cwd = m.cwd, tid = m.tid, generation = 1, seq = 1, preview = true}
	testing.expect(t, changes_current(&m, &old))
	m.seq, m.selected = 2, 1
	testing.expect(t, !changes_current(&m, &old))
	m.seq, m.selected = 3, 0
	testing.expect(t, !changes_current(&m, &old))
	old.preview = false
	m.generation += 1
	testing.expect(t, !changes_current(&m, &old) && !changes_current(nil, &old))
	old.generation = m.generation
	m.suspended = true
	testing.expect(t, !changes_current(&m, &old))
}

@(test)
test_changes_no_git_actions :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	m := Changes_View{cwd="/work", scanning = true}
	old := g_dv.multi
	g_dv.multi = &m
	defer g_dv.multi = old
	before := g_dga.busy_op
	for op in Diff_Git_Op do dga_start(op,"/work","t","x")
	testing.expect_value(t, g_dga.busy_op, before)
	testing.expect(t, !diff_git_handle_key("/work","t", {kind = .Key_Down, key = .Enter}))
	testing.expect(t, !diff_git_mouse_down("/work","t", 0, 0))
	testing.expect_value(t, diff_git_bar_height("t"), f32(0))
	testing.expect(t, !strings.contains(diff_view_cwd(),"api"))
}

@(test)
test_changes_layout_roundtrip :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	root := "/work"
	when ODIN_OS == .Windows do root = "C:/dev/work"
	changes_test_source(app, root)
	di := diff_agent_alloc(app, 0)
	if !testing.expect(t, di >= 0) do return
	saved := new(Diff_View)
	defer free(saved)
	swap_big(saved, &g_dv)
	defer swap_big(saved, &g_dv)
	m := Changes_View{cwd = root, tid="t-1559", wanted="web/src/index.ts"}
	g_dv.multi = &m
	defer g_dv.multi = nil
	g_dv.scope = .Uncommitted
	g_dv.tid_len = copy(g_dv.tid[:], m.tid)
	m.pending_folds = make([dynamic]string, context.temp_allocator)
	append(&m.pending_folds,"api")
	old := layout_signature(app)
	m.layout_rev += 1
	testing.expect(t, old != layout_signature(app))
	b := strings.builder_make(context.temp_allocator)
	layout_write_agent(app, &b, di)
	s := strings.to_string(b)
	testing.expect(t, strings.contains(s,`"changes_file":"web/src/index.ts"`) && strings.contains(s,`"changes_folds":["api"]`), s)
	testing.expect(t, strings.contains(s,`"src":"t-1559"`))
	testing.expect(t, changes_source(app, find_agent_idx_by_id(app, m.tid), root))
	app.client.state.threads[0].cwd = "/other"
	testing.expect(t, !changes_source(app, find_agent_idx_by_id(app, m.tid), root))
}

@(test)
test_changes_link_identity :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	s := changes_snapshot()
	defer changes_release(s)
	append(&s.files, Changes_File{project="a/src/index.ts", previous="a/src/old.ts"}, Changes_File{project="b/src/index.ts"})
	testing.expect_value(t, changes_find(s, changes_link_path("/work","diri-file:a/src/index.ts:10")), 0)
	testing.expect_value(t, changes_find(s, changes_link_path("/work","/work/b/src/index.ts#L3")), 1)
	testing.expect_value(t, changes_find(s, changes_link_path("/work","a/src/old.ts")), 0)
	for bad in ([]string{"index.ts","src/index.ts","/work2/b/src/index.ts","../a/src/index.ts"}) do testing.expect_value(t, changes_find(s, changes_link_path("/work", bad)), -1)
	d := File_Doc{path="/work/b/src/index.ts", rel="src/index.ts"}
	old := g_dv.multi
	m := Changes_View{cwd="/work"}
	g_dv.multi = &m
	defer g_dv.multi = old
	testing.expect_value(t, fv_rel(&d),"b/src/index.ts")
	testing.expect_value(t, d.rel,"src/index.ts")
}

// A chat whose agent works in its own worktree: its record is read after the window is restored.
@(test)
test_changes_restore_worktree_pane :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	changes_test_source(app, "/work")
	saved := new(Diff_View)
	defer free(saved)
	swap_big(saved, &g_dv)
	defer swap_big(saved, &g_dv)
	pane, err := json.parse(transmute([]u8)string(`{"k":"diff","cwd":"/wt/feature","src":"t-1559","scope":0}`), allocator = context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	testing.expect(t, prt_find("t-1559") == nil)
	testing.expect_value(t, make_diff(app, pane.(json.Object)), DIFF_AGENT_ID)
	testing.expect(t, g_dv.multi == nil && diff_view_cwd() == "/wt/feature")
}
