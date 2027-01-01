package diri

import "base:runtime"
import "core:strings"
import "core:fmt"
import "core:sync"

// The source remains a local session in the parent folder. In particular a
// terminal that cd'd to a child is once again an ordinary single repository.
changes_source :: proc(app: ^App_State, ai: int, cwd: string) -> bool {
	if ai < 0 || ai >= app.agent_count || !path_abs(cwd) do return false
	a := &app.agents[ai]
	if remote_agent_is(a) || a.cloud_session || agent_id(a) == "" do return false
	group, actual := a.group, ""
	if row_kind(a) == .Chat {
		st := app_store_thread_for_agent(app, ai)
		if st == nil || st.host != "" do return false
		group, actual = st.group_idx, st.cwd
		if wt := prt_find(st.id); wt != nil && wt.wt_len > 0 && !path_same(prt_str(wt.wt_buf[:], wt.wt_len), cwd) do return false
	} else if row_kind(a) == .Terminal {
		actual = row_cwd(a)
		if ts := app_term_for_agent(app, ai); ts != nil {
			if osc := term_osc_cwd(ts); osc != "" do actual = osc
		}
	} else do return false
	if group < 0 || group >= len(app.client.state.groups) do return false
	project := strings.trim_right(app.client.state.groups[group].path,"/")
	return project != "" && path_same(project, cwd) && path_same(strings.trim_right(actual,"/"), cwd)
}

// Files launched from a project has no thread. Only an explicit project
// can stand in for it. Never reinterpret a missing named session as Files.
changes_target_valid :: proc(app: ^App_State, tid, cwd: string, project: int) -> bool {
	if tid != "" do return changes_source(app, find_agent_idx_by_id(app, tid), cwd)
	if project < 0 || project >= app.group_count || !path_abs(cwd) || strings.has_prefix(cwd, "//") || strings.has_prefix(cwd, "\\\\") do return false
	if !path_same(strings.trim_right(group_path(app, project), "/"), cwd) do return false
	// A newly picked project can precede its daemon echo. In scratch
	// locations only a registered project counts, never a transient cwd.
	if project < len(app.client.state.groups) && path_same(strings.trim_right(app.client.state.groups[project].path, "/"), cwd) do return true
	return !path_is_scratch(cwd)
}

// Rows and groups can move while a job runs. Check the current owner, not
// the focused chat or an index captured when the pane opened.
changes_owner_valid :: proc(app: ^App_State, m: ^Changes_View) -> bool {
	if m.tid != "" do return changes_source(app, find_agent_idx_by_id(app, m.tid), m.cwd)
	di := diff_agent_idx(app)
	return di >= 0 && changes_target_valid(app, "", m.cwd, app.agents[di].group)
}

Changes_View :: struct {
	cwd, tid, wanted: string,
	scope: Diff_Scope,
	snap: ^Changes_Snapshot,
	generation, seq, layout_rev: u64,
	selected, focus, messages, done_idx: int,
	pending_folds: [dynamic]string,
	scanning, loading, retry, narrow_list, tree_focus, stale, suspended, missing: bool,
	started: i64,
	problem: Changes_Error,
	version: Changes_Selection,
	commit, confirm, failed: bool,
	input: Text_Field,
	error: string,
	bar: Changes_Bar,
}

Changes_Job :: struct {
	cwd, tid: string,
	generation, seq: u64,
	preview: bool,
	selected: int,
	snap: ^Changes_Snapshot,
	res: ^Diff_Result,
	problem: Changes_Error,
	version: Changes_Selection,
}

g_changes_seq: u64
g_changes_busy: [2]bool
g_changes_pending: [2]^Changes_Job

changes_token :: proc() -> u64 {
	g_changes_seq += 1
	return g_changes_seq
}

changes_own :: proc(dst: ^string, value: string) {
	if dst^ == value do return
	h := runtime.heap_allocator()
	owned := strings.clone(value, h)
	delete(dst^, h)
	dst^ = owned
}

// `keep`: the same file is being read again, so the commit form, the search and the scroll position stay.
changes_clear_preview :: proc(v: ^Diff_View, keep := false) {
	m := v.multi
	if j := g_changes_write; j != nil && j.seq == m.seq do sync.atomic_store(&j.cancelled, true)
	if keep do m.bar, m.confirm = {}, false
	else do changes_cancel_form(m)
	m.seq = changes_token()
	m.problem, m.loading, m.version = .None, false, {}
	if v.editing do dv_commit_comment(v)
	r := v.res
	v.res = nil
	v.dirty, v.plus_drag, v.confirm_kind, v.stage_hit_count = true, false, .None, 0
	v.sel, v.nav, v.copied_t = {}, {}, 0
	if !keep do v.anchor, v.scroll, v.hscroll = {}, {}, 0
	v.body_r, v.plus_r, v.send_r, v.edit_in_r, v.edit_cancel_r, v.edit_ok_r = {}, {}, {}, {}, {}, {}
	clear(&v.rows)
	clear(&v.row_y)
	clear(&v.stops)
	clear(&v.file_row)
	clear(&v.gaps)
	clear(&g_df.hits)
	g_df.cur = -1
	if !keep {
		diff_find_close(&g_df)
		field_clear(&g_df.field)
		g_df.q_len = 0
	}
	diff_find_invalidate(&g_df)
	diff_result_free(r)
}

changes_close :: proc(v: ^Diff_View) {
	m := v.multi
	if m == nil do return
	changes_clear_preview(v)
	clear(&v.crows)
	ftree_destroy(&v.ctree)
	v.ctree_serial, v.list_r = 0, {}
	changes_release(m.snap)
	for &j in g_changes_pending {
		changes_free_job(j)
		j = nil
	}
	h := runtime.heap_allocator()
	delete(m.tid, h)
	delete(m.cwd, h)
	delete(m.wanted, h)
	delete(m.error, h)
	for fold in m.pending_folds do delete(fold, h)
	delete(m.pending_folds)
	free(m, h)
	v.multi = nil
	g_diff_comments.project = false
	v.cwd_len, v.tid_len = 0, 0
}

changes_checkout :: proc(cwd: string) -> bool {
	marker, err := changes_info(fmt.tprintf("%s/.git", cwd))
	if err != nil || marker.type != .Directory do return false
	head, e := changes_info(fmt.tprintf("%s/.git/HEAD", cwd))
	return e == nil && head.type == .Regular
}

changes_route :: proc(app: ^App_State, cwd, tid: string, scope: Diff_Scope, project := -1) {
	v := &g_dv
	// An ordinary checkout already has its own HEAD. Preserve the synchronous
	// cache handoff on open, without probing child folders or invoking Git.
	if !changes_target_valid(app, tid, cwd, project) || changes_checkout(cwd) {
		diff_view_retarget(cwd, tid, scope)
		return
	}
	if v.multi != nil && v.multi.tid == tid && v.multi.cwd == cwd {
		if v.multi.suspended || v.multi.stale { v.multi.suspended = false; changes_refresh(v) }
		return
	}
	changes_close(v)
	if v.editing do dv_commit_comment(v)
	dga_detach_view()
	// The single-repository tree borrows paths from its cache. None of its
	// rows may be drawn or clicked against the incoming snapshot.
	clear(&v.crows)
	ftree_destroy(&v.ctree)
	v.list_r, v.ctree_serial, v.crows_dirty = {}, 0, true
	v.res = nil
	v.scope, v.filter, v.jump_path_len = .Uncommitted, .All, 0
	h := runtime.heap_allocator()
	m := new(Changes_View, h)
	v.multi = m
	m.cwd, m.tid, m.scope = strings.clone(cwd, h), strings.clone(tid, h), scope
	m.selected, m.focus, m.messages, m.done_idx = -1, -1, -1, -1
	ws_set(v.tid[:], &v.tid_len, tid)
	v.cwd_len = 0
	v.src_running = false
	v.list = {}
	kb: [192]u8
	g_diff_comments.project = true
	diff_comments_load(&g_diff_comments, diff_comments_key(tid, cwd, kb[:]))
	if v.mode == .Files { fv_parent_target(cwd); fv_index_request(cwd) }
	changes_refresh(v)
}

changes_refresh :: proc(v: ^Diff_View, retry := false) {
	m := v.multi
	if m == nil || m.suspended do return
	changes_clear_preview(v, keep = true)
	changes_set_error(m, false)
	m.generation, m.scanning, m.stale, m.retry = changes_token(), true, false, retry
	m.started = dterm_now_ms()
	changes_enqueue(m, false)
}

changes_find :: proc(s: ^Changes_Snapshot, rel: string) -> int {
	if s == nil || rel == "" do return -1
	for f, i in s.files do if f.project == rel do return i
	for f, i in s.files do if f.previous == rel do return i
	return -1
}

changes_select :: proc(v: ^Diff_View, i: int, keep := false) {
	m := v.multi
	if m == nil || m.snap == nil || m.scanning || m.suspended || i < 0 || i >= len(m.snap.files) do return
	m.narrow_list = false
	if m.selected == i && (m.loading || v.res != nil) { m.missing = false; return }
	changes_clear_preview(v, keep)
	f := &m.snap.files[i]
	m.selected, m.started, m.missing = i, dterm_now_ms(), false
	changes_own(&m.wanted, f.project)
	m.layout_rev += 1
	m.problem = f.problem
	if m.commit && (m.problem != .None || !m.snap.roots[f.root].staged) do changes_cancel_form(m)
	if m.problem == .None {
		m.loading = true
		changes_enqueue(m, true)
	}
}

changes_free_job :: proc(j: ^Changes_Job) {
	if j == nil do return
	h := runtime.heap_allocator()
	delete(j.tid, h)
	delete(j.cwd, h)
	diff_result_free(j.res)
	changes_release(j.snap)
	free(j, h)
}

// One scan and one preview may run. A newer intent replaces the waiting
// job in its own lane, without touching either worker's inputs.
changes_enqueue :: proc(m: ^Changes_View, preview: bool) {
	h := runtime.heap_allocator()
	j := new(Changes_Job, h)
	j.tid, j.cwd = strings.clone(m.tid, h), strings.clone(m.cwd, h)
	j.generation, j.seq, j.preview = m.generation, m.seq, preview
	if preview {
		j.snap, j.selected = m.snap, m.selected
		j.snap.refs += 1
	}
	slot := int(preview)
	changes_free_job(g_changes_pending[slot])
	g_changes_pending[slot] = j
	changes_pump(slot)
}

changes_pump :: proc(slot: int) {
	if g_changes_busy[slot] || g_changes_pending[slot] == nil do return
	j := g_changes_pending[slot]
	g_changes_pending[slot], g_changes_busy[slot] = nil, true
	diri_os_dispatch_async_bg(changes_work, changes_done, j)
}

changes_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^Changes_Job)(p)
	if j.preview do j.res, j.problem = changes_preview(j.snap, j.selected, &j.version)
	else do j.snap = changes_discover(j.cwd)
}

changes_current :: proc(m: ^Changes_View, j: ^Changes_Job) -> bool {
	return m != nil && !m.suspended && m.generation == j.generation && m.cwd == j.cwd && m.tid == j.tid &&
	       (!j.preview || m.seq == j.seq && m.selected == j.selected && m.snap == j.snap)
}

changes_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^Changes_Job)(p)
	defer changes_free_job(j)
	slot := int(j.preview)
	g_changes_busy[slot] = false
	defer changes_pump(slot)
	changes_land(&g_app, j)
}

changes_land :: proc(app: ^App_State, j: ^Changes_Job) {
	v, m := &g_dv, g_dv.multi
	if !changes_current(m, j) do return
	if !changes_owner_valid(app, m) {
		changes_clear_preview(v)
		m.suspended, m.stale, m.scanning = true, true, false
		return
	}
	defer diri_os_request_render()
	if j.preview {
		m.loading, m.problem, m.version = false, j.problem, j.version
		if j.problem == .Changed && !m.retry {
			changes_refresh(v, true)
			return
		}
		if m.problem != .None || !m.version.writable do changes_cancel_form(m)
		v.res, j.res, v.dirty = j.res, nil, true
		if v.res != nil do v.res.serial = changes_token()
		return
	}
	if j.snap.kind == .Single {
		want := strings.clone(m.wanted, context.temp_allocator)
		diff_view_retarget(j.cwd, j.tid, m.scope)
		if want != "" && len(want) <= len(v.jump_path) do ws_set(v.jump_path[:], &v.jump_path_len, want)
		return
	}
	clear(&v.crows)
	ftree_destroy(&v.ctree)
	v.list_r = {}
	changes_release(m.snap)
	m.snap, j.snap = j.snap, nil
	m.scanning, m.selected, m.focus = false, -1, -1
	v.crows_dirty = true
	paths := make([]string, len(m.snap.files), context.temp_allocator)
	for f, i in m.snap.files do paths[i] = f.project
	ftree_build(&v.ctree, paths, runtime.heap_allocator())
	for fold in m.pending_folds {
		if idx := ftree_find(&v.ctree, fold); idx >= 0 && v.ctree.nodes[idx].entry < 0 do path_keys_set(&v.ccollapsed, dv_key(v, fold), true)
		delete(fold, runtime.heap_allocator())
	}
	clear(&m.pending_folds)
	m.missing = false
	if len(paths) == 0 {
		changes_cancel_form(m)
		return
	}
	idx := changes_find(m.snap, m.wanted)
	missing := idx < 0 && m.wanted != ""
	if idx < 0 {
		idx = 0
		if k := strings.index_byte(m.wanted,'/'); k > 0 {
			for f, i in m.snap.files {
				if m.snap.roots[f.root].prefix == m.wanted[:k] {
					idx = i
					if ftree_path_cmp(f.project, m.wanted) >= 0 do break
				}
			}
		}
	}
	f := &m.snap.files[idx]
	same := f.project == m.wanted
	form := m.commit && strings.has_prefix(m.wanted, fmt.tprintf("%s/", m.snap.roots[f.root].prefix))
	changes_select(v, idx, keep = same || form)
	if !same do v.anchor, v.scroll, v.hscroll = {}, {}, 0
	m.missing = missing
}

changes_note_done :: proc(tid: string, idx: int) {
	if tid == "" do return
	if m := g_dv.multi; m != nil && m.tid == tid && (idx < 0 || m.done_idx != idx || g_dv.src_running) {
		m.done_idx, m.stale = idx, true
	}
	suffix := strings.concatenate({"\x00", tid}, context.temp_allocator)
	for &e in g_ws_cache {
		if e.key_len > 0 && strings.has_suffix(string(e.key_buf[:e.key_len]), suffix) do e.state.scanned_at_sec = 0
	}
	if ws_inspect_thread_id() == tid {
		g_app.ws_inspect.scanned_at_sec = 0
		g_ws_pf_agent_len = 0
	}
}

changes_track :: proc(app: ^App_State) {
	v, m := &g_dv, g_dv.multi
	if m == nil do return
	if !changes_owner_valid(app, m) || !diff_view_is_open(app) {
		if !m.suspended {
			changes_clear_preview(v)
			m.suspended, m.stale = true, true
			m.scanning = false
			m.generation = changes_token()
		}
		return
	}
	m.suspended = false
	if st := app_store_thread_for_agent(app, find_agent_idx_by_id(app, m.tid)); st != nil {
		running := thread_working(st)
		if !running && (v.src_running || m.messages >= 0 && m.messages != len(st.messages)) do m.stale = true
		v.src_running, m.messages = running, len(st.messages)
		if running do return
	}
	if m.stale && !v.editing { // a comment being written is finished first
		changes_refresh(v)
		if v.mode == .Files do fv_index_request(m.cwd)
	}
}
