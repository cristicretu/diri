package diri

import "core:strings"
import "core:sync"
import "core:testing"

changes_test_source :: proc(app: ^App_State, cwd: string) {
	app.agent_count, app.group_count, app.active_agent = 1,1,0
	a := &app.agents[0]
	a.id_len = copy(a.id_buf[:],"t-1559")
	app.client.has_state = true
	app.client.state.threads = make([dynamic]Store_Thread,context.temp_allocator)
	app.client.state.groups = make([dynamic]Store_Group,context.temp_allocator)
	append(&app.client.state.groups,Store_Group{path=cwd})
	append(&app.client.state.threads,Store_Thread{id="t-1559",cwd=cwd})
}

@(test)
test_changes_tree_and_preview :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	changes_test_source(app,"/work")
	app.ws_inspect.changes = .Parent
	p := ws_pop_build(app,0,0,0,0)
	testing.expect(t,p.plan.changes && !p.plan.git && p.changes_r.y == 6 && p.pr_r.h == 0 && p.fi_r.y == 6+WS_ROW_H+WS_POP_GAP)
	app.client.state.threads[0].host = "remote"
	testing.expect(t,!changes_source(app,0,"/work"))
	app.client.state.threads[0].host = ""
	testing.expect(t,!changes_source(app,0,"/work/sub"))
	app.client.state.threads[0].group_idx = -1
	testing.expect(t,!changes_source(app,0,"/work"))
	v := new(Diff_View)
	defer free(v)
	v.multi = new(Changes_View,context.temp_allocator)
	ftree_build(&v.ctree,{"api/src/index.ts","web/src/index.ts"},context.temp_allocator)
	v.crows = make([dynamic]Ftree_Row,context.temp_allocator)
	v.crows_dirty = true
	dv_ctree_refresh(v)
	if testing.expect_value(t,len(v.crows),6) {
		testing.expect_value(t,v.crows[0].name,"api")
		testing.expect_value(t,v.crows[3].name,"web")
		testing.expect_value(t,v.ctree.nodes[v.crows[5].node].entry,i32(1))
	}
	v.pane_r.w = 719
	diff_view_toggle_list(v)
	w, fits := dv_side_w(v,719)
	testing.expect(t, fits && w == 719)
	testing.expect(t,changes_key(app,v,{kind=.Key_Down,key=.Escape}) && !v.multi.narrow_list)
	w, fits = dv_side_w(v,720)
	testing.expect(t,fits && w > 0 && w < 720)
}

@(test)
test_changes_races :: proc(t: ^testing.T) {
	m := Changes_View{cwd="/work",tid="t",generation=1,seq=1}
	old := Changes_Job{cwd=m.cwd,tid=m.tid,generation=1,seq=1,preview=true}
	testing.expect(t,changes_current(&m,&old))
	m.seq, m.selected = 2,1
	testing.expect(t,!changes_current(&m,&old))
	m.seq, m.selected = 3,0
	testing.expect(t,!changes_current(&m,&old))
	old.preview = false
	m.generation += 1
	testing.expect(t,!changes_current(&m,&old) && !changes_current(nil,&old))
	old.generation = m.generation
	m.suspended = true
	testing.expect(t,!changes_current(&m,&old))
}

@(test)
test_changes_no_git_actions :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	m := Changes_View{cwd="/work",scanning=true}
	old := g_dv.multi
	g_dv.multi = &m
	defer g_dv.multi = old
	before := g_dga.busy_op
	for op in Diff_Git_Op do dga_start(op,"/work","t","x")
	testing.expect_value(t,g_dga.busy_op,before)
	testing.expect(t,!diff_git_handle_key("/work","t",{kind=.Key_Down,key=.Enter}))
	testing.expect(t,!diff_git_mouse_down("/work","t",0,0))
	testing.expect_value(t,diff_git_bar_height("t"),f32(0))
	testing.expect(t,!strings.contains(diff_view_cwd(),"api"))
}
