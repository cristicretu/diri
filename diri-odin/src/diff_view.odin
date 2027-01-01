package diri

// The Changes pane: a split-pane tab next to the chat (Session_Kind.Diff) showing the thread's diff
// natively, modelled on @pierre/diffs (diffs.com): unified or side-by-side layout, syntax colors,
// word-level change highlights, collapsed unchanged context with expand controls, a file list with
// +/- counts, line numbers, and line comments (drag in the gutter, comment, add to the prompt).
//
// Frames only read prebuilt tables: the row table and prefix offsets are rebuilt on change (new
// result, layout, expansion, comments, width), and drawing walks the visible rows only.

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"

DIFF_AGENT_ID :: "diff-changes"

Diff_Layout :: enum u8 {
	Unified,
	Split,
}

// What the pane shows: the diff, or every file with an editor (file_view.odin).
Diff_Mode :: enum u8 {
	Changes,
	Files,
}

Diff_Row_Kind :: enum u8 {
	File,    // file header
	Gap,     // hidden unchanged lines: a = gap index
	Hunk,    // hunk action bar when a multi-hunk file starts at line 1 (no preceding Gap): a = hunk index
	Line,    // unified patch line: a = line index
	Ctx,     // expanded context line: a = ctx line index, b = new no, c = old no
	Split,   // side-by-side: a = left line index, b = right line index (-1 = empty)
	Note,      // binary / too large / no textual changes
	Comment,   // a = comment index
	PR_Thread, // a = PR review thread index (pr_review_threads.odin)
	Editor,    // the comment being written
	Spacer,
}

Diff_Stage_Action :: enum u8 {
	Stage_File,
	Unstage_File,
	Discard_File,
	Confirm_Discard_File,
	Stage_Hunk,
	Unstage_Hunk,
	Discard_Hunk,
	Confirm_Discard_Hunk,
	Cancel_Discard,
	Copy_Path,
}

Diff_Stage_Hit :: struct {
	r:      Rect,
	action: Diff_Stage_Action,
	file:   i32,
	hunk:   i32,
}

Diff_Discard_Confirm_Kind :: enum u8 {
	None,
	File,
	Hunk,
}

Diff_Row :: struct {
	kind: Diff_Row_Kind,
	file: i32,
	a, b, c: i32,
	h:    f32,
}

Diff_Gap :: struct {
	file:    i32,
	k:       i32, // 0 = before the first hunk, hunk_count = after the last
	new_lo:  i32, // hidden range on the new side, inclusive
	new_hi:  i32,
	delta:   i32, // old line = new line + delta
	top:     i32, // lines revealed below the hunk above
	bot:     i32, // lines revealed above the hunk below
	heading: string,
}

// A selection runs from the line where the pointer went down (anchor, on `side`) to the line it
// is over now (head, on `head_side`). Unified rows mix sides, so the two ends may differ; split
// selections stay in one column. `text` selects characters from anchor_col to head_col (display
// columns) instead of whole lines.
Diff_Sel :: struct {
	active:     bool,
	dragging:   bool,
	text:       bool,
	file:       i32,
	side:       u8,
	head_side:  u8,
	anchor:     i32, // line number on `side`
	head:       i32, // line number on `head_side`
	anchor_col: i32,
	head_col:   i32,
	row_lo:     int, // rows covered, recomputed after every rebuild
	row_hi:     int,
	flipped:    bool, // the head is above the anchor
}

// A selection of one whole line.
diff_sel_line :: proc(file: i32, side: u8, no: i32) -> Diff_Sel {
	return Diff_Sel{active = true, file = file, side = side, head_side = side, anchor = no, head = no}
}

DIFF_ROW_LINE_H :: f32(20)
DIFF_ROW_FILE_H :: f32(36)
DIFF_ROW_GAP_H  :: f32(28)
DIFF_ROW_HUNK_H :: f32(24)
DIFF_ROW_NOTE_H :: f32(30)
DIFF_ROW_EDIT_H :: f32(112)
DIFF_ROW_SPACE  :: f32(14)
DIFF_TOOLBAR_H  :: f32(38)
DIFF_LIST_ROW_H :: f32(28)
DIFF_CODE_PT    :: f32(12)
DIFF_NUM_PT     :: f32(11)
DIFF_EXPAND_STEP :: i32(20)

Diff_View :: struct {
	multi: ^Changes_View,
	// Target
	cwd:        [1024]u8,
	cwd_len:    int,
	tid:        [160]u8, // the source thread (agent id)
	tid_len:    int,
	scope:      Diff_Scope,
	filter:     Diff_Filter, // .Uncommitted only; back to .All when nothing is staged
	layout:     Diff_Layout,
	mode:       Diff_Mode,
	res:        ^Diff_Result,
	// Pending file jump (tool_inspector.odin "Changes" button -> scroll directly to file)
	jump_path:     [512]u8,
	jump_path_len: int,
	// The Changes list as a tree (files_tree.odin)
	ctree:        Ftree,
	ctree_serial: u64,
	crows:        [dynamic]Ftree_Row,
	ccollapsed:   map[Path_Key]bool, // folded folders (path_keys.odin)
	crows_dirty:  bool,
	mode_r:       [2]Rect,
	list_hidden:  bool, // the side list is hidden by its toggle (kept in layout.json)
	list_tog_r:   Rect,
	// Row table
	rows:       [dynamic]Diff_Row,
	row_y:      [dynamic]f32,
	file_row:   [dynamic]int,
	stops:      [dynamic]int, // rows J / K step through: each file header, then its later hunks
	gaps:       [dynamic]Diff_Gap,
	expand:     map[Path_Key][2]i32, // a gap -> revealed {top, bot}
	collapsed:  map[Path_Key]bool, // folded files
	dirty:      bool,
	built_w:    f32,
	num_cols:   int,
	total_add:  int,
	total_del:  int,
	// Interaction
	scroll:     Scroll_Area,
	list:       Scroll_Area,
	hscroll:    f32,
	max_cols:   int,
	sel:        Diff_Sel,
	editing:    bool,
	edit_field: Text_Field,
	edit_path:  [512]u8,
	edit_path_len: int,
	edit_side:  u8,
	edit_lo:    i32,
	edit_hi:    i32,
	edit_snip:  [dynamic]u8,
	// Geometry of the last drawn frame (events arrive before this frame's draw)
	pane_r:     Rect,
	body_r:     Rect,
	list_r:     Rect,
	code_x:     f32, // unified: x where code starts; split: left half code x
	half_w:     f32,
	gutter_w:   f32,
	tab_r:      [4]Rect,
	layout_r:   [2]Rect,
	filter_r:   [3]Rect,
	find_btn_r: Rect,
	refresh_r:  Rect,
	send_r:     Rect,
	edit_ok_r:  Rect,
	edit_cancel_r: Rect,
	edit_in_r:  Rect,
	plus_r:     Rect,
	plus_row:   int,
	plus_sel:   bool, // the "+" comments on the selection (else on its own line)
	plus_drag:  bool, // the pointer went down on the "+": release opens the comment
	mw:         f32,  // width of one code column
	copied_file: i32, // the file whose path was just copied
	copied_t:   f32,  // seconds the check mark stays
	drawn:      bool,
	let_go:     bool, // `res` was dropped while the pane was closed (diff_view_let_go): loaded again when it is drawn
	// Per-file & per-hunk staging/discard hits (rebuilt each draw) and two-click discard confirm.
	stage_hits:      [64]Diff_Stage_Hit,
	stage_hit_count: int,
	confirm_kind:    Diff_Discard_Confirm_Kind,
	confirm_file:    i32,
	confirm_hunk:    i32,
	nav:             Diff_Nav, // where the keyboard is (diff_nav.odin)
	anchor:          Diff_Anchor, // what is being read (diff_anchor.odin)
	// Source thread run tracking (refresh when a run ends)
	src_running: bool,
	pf_agent:   [160]u8,
	pf_agent_len: int,
	pf_msgs:    int,
	pf_running: bool,
}

g_dv: Diff_View

diff_view_cwd :: proc() -> string {
	if g_dv.multi != nil do return g_dv.multi.cwd
	return string(g_dv.cwd[:g_dv.cwd_len])
}
diff_view_tid :: proc() -> string { return string(g_dv.tid[:g_dv.tid_len]) }

diff_view_has_active_text_field :: proc() -> bool {
	if g_dv.mode == .Files do return false
	return changes_form_open(&g_dv) || g_dv.editing || (g_df.open && g_df.focused) || g_dv.multi == nil && (pr_review_has_reply_focus() || g_dga.mode != .None)
}

diff_view_active_text_field :: proc() -> (f: ^Text_Field, ctx_key: i64, allow_newlines: bool) {
	if changes_form_open(&g_dv) do return &g_dv.multi.input,-5,false
	if g_dv.multi == nil && g_dga.mode != .None do return &g_dga.input, -5, false
	if g_df.open && g_df.focused do return &g_df.field, -4, false
	if g_dv.multi == nil && pr_review_has_reply_focus() do return pr_review_reply_field()
	return &g_dv.edit_field, -3, true
}

diff_view_shows :: proc(r: ^Diff_Result) -> bool {
	return r != nil && g_dv.res == r
}

// The Changes pane is open: on its own or in a split, also one behind the chat on screen.
diff_view_is_open :: proc(app: ^App_State) -> bool {
	di := diff_agent_idx(app)
	if di < 0 do return false
	if app.active_agent == di do return true
	si, _ := find_split_for_agent(app, di)
	return si >= 0
}

// The closed view's diff leaves the cache: forget it and the rows made from it. The target, scope
// and scroll offset stay, so opening Changes again loads the same diff at the same place.
diff_view_let_go :: proc() {
	v := &g_dv
	v.res = nil
	v.let_go = true
	v.dirty = true
	v.confirm_kind = .None
	v.stage_hit_count = 0
	delete(v.rows)
	delete(v.row_y)
	delete(v.file_row)
	delete(v.stops)
	delete(v.gaps)
	v.rows, v.row_y, v.file_row, v.stops, v.gaps = {}, {}, {}, {}, {}
	diff_find_invalidate(&g_df)
}

// Cache hook: a result for some key was (re)loaded.
diff_view_on_result :: proc(old, r: ^Diff_Result) {
	if g_dv.multi != nil do return
	if g_dv.scope == .Commits do return
	if g_dv.res != nil && g_dv.res == old {
		g_dv.res = r
		g_dv.dirty = true
		g_dv.confirm_kind = .None
		g_dv.stage_hit_count = 0 // last frame's buttons point into the old result
		diff_find_invalidate(&g_df)
		return
	}
	if g_dv.res == nil && r.scope == g_dv.scope && r.filter == g_dv.filter && r.cwd == diff_view_cwd() && r.tid == diff_key_tid(r.scope, diff_view_tid()) {
		g_dv.res = r
		g_dv.dirty = true
		if !g_dv.let_go {
			g_dv.scroll.offset = 0
			g_dv.list.offset = 0
			g_dv.anchor = {}
		}
		g_dv.let_go = false
		diff_find_invalidate(&g_df)
	}
}

// Points the view at (cwd, thread, scope): shows the cached result at once, refreshes behind it.
diff_view_retarget :: proc(cwd, tid: string, scope: Diff_Scope) {
	changes_close(&g_dv)
	if len(cwd) > len(g_dv.cwd) do return
	same := diff_view_cwd() == cwd && diff_view_tid() == tid && g_dv.scope == scope
	ws_set(g_dv.cwd[:], &g_dv.cwd_len, cwd)
	ws_set(g_dv.tid[:], &g_dv.tid_len, tid)
	g_dv.scope = scope
	if !same {
		g_dv.filter = .All
		dv_show_cached()
		kb: [192]u8
		diff_comments_load(&g_diff_comments, diff_comments_key(tid, cwd, kb[:]))
		if g_dv.mode == .Files do fv_index_request(cwd)
	}
	if scope == .Commits {
		diff_commits_request(cwd)
	} else {
		diff_view_refresh()
	}
	diff_git_status_request(cwd)
}

// Shows what the cache has for the current target, from the top.
@(private = "file")
dv_show_cached :: proc() {
	if g_dv.multi != nil do return
	v := &g_dv
	v.let_go = false
	if v.scope == .Commits {
		v.res = string(g_dc.cwd[:g_dc.cwd_len]) == diff_view_cwd() ? g_dc.res : nil
	} else {
		v.res = diff_cache_get(diff_view_cwd(), diff_view_tid(), v.scope, v.filter)
	}
	v.scroll.offset = 0
	v.list.offset = 0
	v.hscroll = 0
	v.sel = {}
	v.nav = {}
	v.anchor = {}
	v.editing = false
	v.confirm_kind = .None
	v.stage_hit_count = 0
	v.dirty = true
	diff_find_invalidate(&g_df)
}

// Reloads the diff on screen (every scope but Commits), and all of Uncommitted behind a filter.
diff_view_refresh :: proc() {
	if g_dv.multi != nil { changes_refresh(&g_dv); return }
	if g_dv.filter != .All do diff_request(diff_view_cwd(), diff_view_tid(), g_dv.scope)
	diff_request(diff_view_cwd(), diff_view_tid(), g_dv.scope, urgent = true, filter = g_dv.filter)
}

diff_view_filter_shown :: proc() -> bool {
	return g_dv.multi == nil && g_dv.scope == .Uncommitted && g_dga.status.staged_count > 0
}

diff_view_set_filter :: proc(filter: Diff_Filter) {
	if g_dv.multi != nil do return
	if filter == g_dv.filter do return
	g_dv.filter = filter
	dv_show_cached()
	diff_view_refresh()
}

// Fresh staging state for the view's work tree. With nothing staged the filter goes back to All;
// otherwise both halves load, so switching to one shows it at once.
diff_view_on_git_status :: proc() {
	if g_dv.multi != nil do return
	if string(g_dga.cwd[:g_dga.cwd_len]) != diff_view_cwd() do return
	pr_review_on_git_status(diff_view_cwd(), diff_view_tid())
	if g_dv.scope != .Uncommitted do return
	if !diff_view_filter_shown() {
		diff_view_set_filter(.All)
		return
	}
	for f in ([2]Diff_Filter{.Staged, .Unstaged}) {
		if f != g_dv.filter || g_dv.res == nil do diff_request(diff_view_cwd(), diff_view_tid(), .Uncommitted, filter = f)
	}
}

diff_view_set_scope :: proc(scope: Diff_Scope) {
	if g_dv.multi != nil do return
	if scope == g_dv.scope do return
	diff_view_retarget(diff_view_cwd(), diff_view_tid(), scope)
}

diff_agent_idx :: proc(app: ^App_State) -> int {
	for i in 0 ..< app.agent_count {
		if row_kind(&app.agents[i]) == .Diff do return i
	}
	return -1
}

// The pane's row, at the top of project `group`. -1 = no room for another session.
diff_agent_alloc :: proc(app: ^App_State, group: int) -> int {
	di := alloc_agent_at_front(app)
	if di < 0 do return -1
	a := &app.agents[di]
	a^ = Agent_Thread{data = Diff_Data{}, group = group, sort_ts = diri_now_unix()}
	ws_set(a.id_buf[:], &a.id_len, DIFF_AGENT_ID)
	ws_set(a.title_buf[:], &a.title_len, diff_pane_title())
	return di
}

// Shows the chat the pane belongs to, so its composer can take a quote or comments. Opened on its
// own (files_open_project) the pane has none: a new chat in its project takes them.
diff_view_show_source :: proc(app: ^App_State) -> (src: int) {
	src = find_agent_idx_by_id(app, diff_view_tid())
	if src >= 0 {
		if si, pi := find_split_for_agent(app, src); si >= 0 {
			focus_split_pane(app, si, pi)
		} else {
			select_agent(app, src)
		}
	} else if di := diff_agent_idx(app); di >= 0 && app.active_agent == di {
		start_new_chat_home(app, app.agents[di].group)
	}
	return
}

// Opens the Changes tab for the active thread as a split pane to its right (or focuses it).
diff_view_open :: proc(app: ^App_State, cwd: string, prefer_branch: bool) {
	clean := strings.trim_right(strings.trim_space(cwd), "/")
	if len(clean) == 0 do return
	src := app.active_agent
	if src < 0 || src >= app.agent_count || row_kind(&app.agents[src]) == .Diff do return
	src_id := strings.clone(agent_id(&app.agents[src]), context.temp_allocator)
	same_target := diff_view_cwd() == clean && diff_view_tid() == src_id
	scope := same_target && (g_dv.res != nil || g_dv.let_go) ? g_dv.scope : (prefer_branch ? Diff_Scope.Branch : Diff_Scope.Uncommitted)
	changes_route(app,clean,src_id,scope)

	di := diff_agent_idx(app)
	if di < 0 {
		di = diff_agent_alloc(app, app.agents[src].group)
		if di < 0 { changes_close(&g_dv); return }
	} else {
		si, _ := find_split_for_agent(app, di)
		ssi, _ := find_split_for_agent(app, find_agent_idx_by_id(app, src_id))
		if si >= 0 && si == ssi {
			_, pi := find_split_for_agent(app, di)
			focus_split_pane(app, si, pi)
			return
		}
		if sa := find_agent_idx_by_id(app, src_id); sa >= 0 do app.agents[di].group = app.agents[sa].group
	}
	if !split_put(app, di, find_agent_idx_by_id(app, src_id), .Right) do select_agent(app, di)
}

// Opens the Changes pane and scrolls directly to `file_path` (relative or absolute).
diff_view_open_changes_file :: proc(app: ^App_State, cwd, file_path: string, scope_opt: Maybe(Diff_Scope) = nil) {
	prefer_branch := false
	if sc, has := scope_opt.?; has do prefer_branch = sc == .Branch
	diff_view_open(app, cwd, prefer_branch)
	if sc, has := scope_opt.?; has && g_dv.scope != sc {
		diff_view_set_scope(sc)
	}
	if len(file_path) == 0 do return
	if m := g_dv.multi; m != nil {
		if !path_same(m.cwd,cwd) do return
		diff_view_set_mode(app,.Changes)
		p := changes_link_path(m.cwd,file_path)
		if m.scanning {
			changes_own(&m.wanted,p)
		} else if idx := changes_find(m.snap,p); idx >= 0 {
			changes_select(&g_dv,idx)
		} else {
			m.missing = true
		}
		return
	}
	rel := td_rel_path(file_path, strings.trim_right(strings.trim_space(cwd), "/"))
	if len(rel) > len(g_dv.jump_path) { g_dv.jump_path_len = 0; return }
	n := len(rel)
	copy(g_dv.jump_path[:n], rel[:n])
	g_dv.jump_path_len = n
	g_dv.mode = .Changes
	dv_apply_pending_jump(&g_dv)
}

@(private = "file")
dv_apply_pending_jump :: proc(v: ^Diff_View) {
	if v.jump_path_len <= 0 || v.res == nil || len(v.res.patch.files) == 0 || len(v.file_row) == 0 do return
	target := string(v.jump_path[:v.jump_path_len])
	files := v.res.patch.files[:]
	best := -1
	for fi in 0 ..< len(files) {
		fp := len(files[fi].new_path) > 0 ? files[fi].new_path : files[fi].old_path
		if fp == target {
			best = fi
			break
		}
		if best < 0 && (strings.has_suffix(fp, target) || strings.has_suffix(target, fp)) {
			best = fi
		}
	}
	if best >= 0 {
		dv_jump_to_file(v, best)
		v.jump_path_len = 0
	}
}

// Prefetch for the focused thread, so opening Changes paints at once. Mirrors ws_prefetch_tick:
// runs when the focused thread changes or a run ends; waits while a run streams.
diff_prefetch_tick :: proc(app: ^App_State, is_home: bool) {
	changes_track(app)
	diff_cache_trim() // the Changes view may have closed or moved on: drop what's off screen past the budget
	if is_home || app.active_agent < 0 || app.active_agent >= app.agent_count do return
	a := &app.agents[app.active_agent]
	if row_kind(a) != .Chat && row_kind(a) != .Terminal {
		// The Changes tab itself: refresh when its source thread's run ends.
		if row_kind(a) == .Diff do diff_view_track_source(app)
		return
	}
	id := agent_id(a)
	msgs, running := len(row_offline_msgs(a)), false
	if st := app_store_thread_for_agent(app, app.active_agent); st != nil {
		msgs, running = len(st.messages), thread_working(st)
	}
	same := id == string(g_dv.pf_agent[:g_dv.pf_agent_len])
	if same && msgs == g_dv.pf_msgs && running == g_dv.pf_running {
		diff_view_track_source(app)
		return
	}
	run_ended := same && g_dv.pf_running && !running
	ws_set(g_dv.pf_agent[:], &g_dv.pf_agent_len, id)
	g_dv.pf_msgs, g_dv.pf_running = msgs, running
	if same && running do return
	cwd, _ := prt_thread_location(app)
	cwd = strings.trim_right(strings.trim_space(cwd), "/")
	if len(cwd) == 0 do return
	if g_dv.multi != nil && g_dv.multi.cwd == cwd do return
	if changes_source(app,app.active_agent,cwd) && !app.ws_inspect.is_git_repo do return
	// The pane's own target refreshes first when it is this thread.
	if run_ended && diff_view_cwd() == cwd do diff_request(cwd, id, g_dv.scope, urgent = true, filter = g_dv.filter)
	diff_request(cwd, id, .Uncommitted)
	diff_request(cwd, id, .Turn)
	diff_request(cwd, id, .Branch)
}

@(private = "file")
diff_view_track_source :: proc(app: ^App_State) {
	if g_dv.multi != nil do return
	if g_dv.tid_len == 0 do return
	si := find_agent_idx_by_id(app, diff_view_tid())
	if si < 0 do return
	running := false
	if st := app_store_thread_for_agent(app, si); st != nil do running = thread_working(st)
	if g_dv.src_running && !running {
		if g_dv.scope == .Commits {
			diff_commits_request(diff_view_cwd())
		} else {
			diff_view_refresh()
		}
		diff_git_status_request(diff_view_cwd())
		if g_dv.mode == .Files do fv_after_files_changed()
	}
	g_dv.src_running = running
}

// ── Row table ────────────────────────────────────────────────────────────────

// First row whose bottom is below `y` (binary search over prefix offsets).
diff_first_visible_row :: proc(row_y: []f32, y: f32) -> int {
	n := len(row_y) - 1
	if n <= 0 do return 0
	lo, hi := 0, n - 1
	for lo < hi {
		mid := (lo + hi) / 2
		if row_y[mid + 1] <= y {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

dv_key :: proc(v: ^Diff_View, path: string, k: i32 = 0) -> Path_Key {
	if v.multi != nil do return path_key(path_root(v.multi.cwd),path,k)
	return path_key(path_root(string(v.cwd[:v.cwd_len])), path, k)
}

@(private = "file")
dv_line_no :: proc(ln: ^Diff_Line, side: u8) -> i32 {
	return side == DIFF_SIDE_OLD ? ln.old_no : ln.new_no
}

// Side a unified line belongs to for selection and comments.
@(private = "file")
dv_line_side :: proc(ln: ^Diff_Line) -> u8 {
	return ln.kind == .Del ? DIFF_SIDE_OLD : DIFF_SIDE_NEW
}

// Line numbers a row carries on each side (0 = none).
dv_row_nos :: proc(v: ^Diff_View, row: Diff_Row) -> (old_no, new_no: i32) {
	p := &v.res.patch
	switch row.kind {
	case .Line:
		ln := &p.lines[row.a]
		return ln.old_no, ln.new_no
	case .Ctx:
		return row.c, row.b
	case .Split:
		if row.a >= 0 do old_no = p.lines[row.a].old_no
		if row.b >= 0 do new_no = p.lines[row.b].new_no
		if row.a < 0 && row.b >= 0 && p.lines[row.b].kind == .Context do old_no = p.lines[row.b].old_no
		return
	case .File, .Gap, .Hunk, .Note, .Comment, .PR_Thread, .Editor, .Spacer:
	}
	return 0, 0
}

@(private = "file")
dv_comment_h :: proc(text: string, w: f32) -> f32 {
	_, th := measure_text_wrapped(text, max(80, w - 28), 12.5, 18.0, .Regular)
	return th + 46.0
}

@(private = "file")
dv_push_row :: proc(v: ^Diff_View, row: Diff_Row) {
	r := row
	if r.h == 0 {
		switch r.kind {
		case .File:    r.h = DIFF_ROW_FILE_H
		case .Gap:     r.h = DIFF_ROW_GAP_H
		case .Hunk:    r.h = DIFF_ROW_HUNK_H
		case .Line, .Ctx, .Split: r.h = DIFF_ROW_LINE_H
		case .Note:    r.h = DIFF_ROW_NOTE_H
		case .Editor:  r.h = DIFF_ROW_EDIT_H
		case .Spacer:    r.h = DIFF_ROW_SPACE
		case .Comment, .PR_Thread: r.h = DIFF_ROW_LINE_H
		}
	}
	append(&v.rows, r)
}

// After a row carrying (old, new) numbers: the comments that end there, PR review threads, then the editor.
@(private = "file")
dv_after_line :: proc(v: ^Diff_View, fi: i32, path: string, old_no, new_no: i32, comment_w: f32) {
	for &c, ci in g_diff_comments.comments {
		if c.project != (v.multi != nil) || c.path != path do continue
		no := c.side == DIFF_SIDE_OLD ? old_no : new_no
		if no > 0 && no == c.line_end {
			dv_push_row(v, Diff_Row{kind = .Comment, file = fi, a = i32(ci), h = dv_comment_h(c.text, comment_w)})
		}
	}
	if v.multi == nil do pr_review_emit_after_line(v, fi, old_no, new_no, v.built_w)
	if v.editing && dv_edit_path(v) == path {
		no := v.edit_side == DIFF_SIDE_OLD ? old_no : new_no
		if no > 0 && no == v.edit_hi do dv_push_row(v, Diff_Row{kind = .Editor, file = fi})
	}
}

@(private = "file")
dv_push_ctx_lines :: proc(v: ^Diff_View, fi: i32, f: ^Diff_File, lo, hi, delta: i32, path: string, cw: f32) {
	if f.ctx_first < 0 do return
	for n in lo ..= hi {
		if n < 1 || n > f.ctx_n do continue
		ci := f.ctx_first + n - 1
		if v.layout == .Split {
			dv_push_row(v, Diff_Row{kind = .Ctx, file = fi, a = ci, b = n, c = n + delta})
		} else {
			dv_push_row(v, Diff_Row{kind = .Ctx, file = fi, a = ci, b = n, c = n + delta})
		}
		dv_after_line(v, fi, path, n + delta, n, cw)
	}
}

// Emits a gap (revealed lines on both ends, the separator in the middle). Returns true if a Gap row was emitted.
@(private = "file")
dv_emit_gap :: proc(v: ^Diff_View, fi: i32, f: ^Diff_File, g: Diff_Gap, path: string, cw: f32) -> (emitted_gap: bool) {
	total := g.new_hi - g.new_lo + 1
	if total <= 0 do return false
	top := min(g.top, total)
	bot := min(g.bot, total - top)
	if f.ctx_first < 0 {
		top, bot = 0, 0
	} else if total <= 3 {
		top, bot = total, 0 // a separator would be taller than the lines it hides
	}
	if top > 0 do dv_push_ctx_lines(v, fi, f, g.new_lo, g.new_lo + top - 1, g.delta, path, cw)
	if total - top - bot > 0 {
		append(&v.gaps, g)
		dv_push_row(v, Diff_Row{kind = .Gap, file = fi, a = i32(len(v.gaps) - 1), b = total - top - bot})
		emitted_gap = true
	}
	if bot > 0 do dv_push_ctx_lines(v, fi, f, g.new_hi - bot + 1, g.new_hi, g.delta, path, cw)
	return
}

diff_view_build_rows :: proc(v: ^Diff_View, width: f32) {
	nav_y := diff_nav_before_build(v)
	clear(&v.rows)
	clear(&v.row_y)
	clear(&v.file_row)
	clear(&v.stops)
	clear(&v.gaps)
	v.total_add, v.total_del = 0, 0
	v.dirty = false
	v.built_w = width
	if v.res == nil do return
	p := &v.res.patch
	max_no: i32 = 1
	max_len := 0
	for &ln in p.lines {
		max_no = max(max_no, ln.old_no, ln.new_no)
		max_len = max(max_len, len(ln.text))
	}
	for &f in p.files do if f.ctx_first >= 0 do max_no = max(max_no, f.ctx_n)
	v.num_cols = max(2, len(fmt.tprintf("%d", max_no)))
	v.max_cols = max_len
	comment_w := min(width - 40, 680)

	for fi in 0 ..< len(p.files) {
		f := &p.files[fi]
		fi32 := i32(fi)
		v.total_add += f.additions
		v.total_del += f.deletions
		path := diff_file_display_path(f)
		append(&v.file_row, len(v.rows))
		append(&v.stops, len(v.rows))
		dv_push_row(v, Diff_Row{kind = .File, file = fi32})
		if v.collapsed[dv_key(v, path)] {
			dv_push_row(v, Diff_Row{kind = .Spacer, file = fi32, h = 8})
			continue
		}
		if v.multi == nil do pr_review_emit_file_top(v, fi32, width)
		if f.binary || f.too_large || f.hunk_count == 0 {
			h := DIFF_ROW_NOTE_H
			if p.pictures != nil && diff_picture_file(f) do h = diff_picture_height(f.status, width)
			dv_push_row(v, Diff_Row{kind = .Note, file = fi32, h = h})
		}
		for hi in f.first_hunk ..< f.first_hunk + f.hunk_count {
			h := &p.hunks[hi]
			k := i32(hi - f.first_hunk)
			// Hidden lines before this hunk.
			lo: i32 = 1
			if k > 0 {
				ph := &p.hunks[hi - 1]
				lo = ph.new_start + ph.new_count
			}
			gap_shown := false
			stop := -1
			if hi_new := h.new_start - 1; hi_new >= lo && h.new_start > 0 {
				ex := v.expand[dv_key(v, path, k)]
				gap_shown = dv_emit_gap(v, fi32, f, Diff_Gap{
					file = fi32, k = k, new_lo = lo, new_hi = hi_new, delta = h.old_start - h.new_start,
					top = ex[0], bot = ex[1], heading = dv_hunk_heading(h.header),
				}, path, comment_w)
				if gap_shown do for ri := len(v.rows) - 1; ri >= 0 && stop < 0; ri -= 1 do if v.rows[ri].kind == .Gap do stop = ri
			}
			if stop < 0 do stop = len(v.rows) // the action bar, or the hunk's first line
			// The first hunk shares its file header's stop, unless revealed lines push it far below.
			if k > 0 || stop > v.file_row[fi] + 4 do append(&v.stops, stop)
			if !gap_shown && v.scope == .Uncommitted && f.hunk_count > 1 && !f.binary && !f.too_large && f.status == .Modified {
				// No Gap bar immediately precedes this hunk: emit a compact hunk action bar.
				dv_push_row(v, Diff_Row{kind = .Hunk, file = fi32, a = i32(hi)})
			}
			// The hunk's lines.
			first, end := h.first_line, h.first_line + h.line_count
			if v.layout == .Unified {
				for li in first ..< end {
					ln := &p.lines[li]
					dv_push_row(v, Diff_Row{kind = .Line, file = fi32, a = i32(li), b = -1})
					dv_after_line(v, fi32, path, ln.old_no, ln.new_no, comment_w)
				}
			} else {
				li := first
				for li < end {
					ln := &p.lines[li]
					if ln.kind == .Context || ln.kind == .No_Newline {
						if ln.kind == .Context {
							dv_push_row(v, Diff_Row{kind = .Split, file = fi32, a = i32(li), b = i32(li)})
							dv_after_line(v, fi32, path, ln.old_no, ln.new_no, comment_w)
						}
						li += 1
						continue
					}
					d0 := li
					for li < end && (p.lines[li].kind == .Del || p.lines[li].kind == .No_Newline) do li += 1
					a0 := li
					for li < end && (p.lines[li].kind == .Add || p.lines[li].kind == .No_Newline) do li += 1
					dels := make([dynamic]i32, 0, 16, context.temp_allocator)
					adds := make([dynamic]i32, 0, 16, context.temp_allocator)
					for x in d0 ..< a0 do if p.lines[x].kind == .Del do append(&dels, i32(x))
					for x in a0 ..< li do if p.lines[x].kind == .Add do append(&adds, i32(x))
					for r in 0 ..< max(len(dels), len(adds)) {
						l: i32 = r < len(dels) ? dels[r] : -1
						rr: i32 = r < len(adds) ? adds[r] : -1
						dv_push_row(v, Diff_Row{kind = .Split, file = fi32, a = l, b = rr})
						o := l >= 0 ? p.lines[l].old_no : 0
						n := rr >= 0 ? p.lines[rr].new_no : 0
						dv_after_line(v, fi32, path, o, n, comment_w)
					}
				}
			}
		}
		// Hidden lines after the last hunk (known once the file text is loaded).
		if f.hunk_count > 0 && f.ctx_first >= 0 {
			lh := &p.hunks[f.first_hunk + f.hunk_count - 1]
			lo := lh.new_start + lh.new_count
			k := i32(f.hunk_count)
			if lo <= f.ctx_n {
				ex := v.expand[dv_key(v, path, k)]
				_ = dv_emit_gap(v, fi32, f, Diff_Gap{
					file = fi32, k = k, new_lo = lo, new_hi = f.ctx_n, delta = lh.old_start + lh.old_count - lo,
					top = ex[0], bot = ex[1],
				}, path, comment_w)
			}
		}
		dv_push_row(v, Diff_Row{kind = .Spacer, file = fi32})
	}
	y: f32 = 0
	reserve(&v.row_y, len(v.rows) + 1)
	for r in v.rows {
		append(&v.row_y, y)
		y += r.h
	}
	append(&v.row_y, y)
	v.scroll.content_h = y
	diff_view_sel_rows(v)
	if nav_y < 0 || !v.nav.mark do diff_anchor_restore(v) // else the row the keyboard is on keeps its place
	diff_nav_after_build(v, nav_y)
	dv_apply_pending_jump(v)
}

// "@@ -1,3 +1,4 @@ fn main" -> "fn main"
@(private = "file")
dv_hunk_heading :: proc(header: string) -> string {
	if len(header) < 4 do return ""
	end := strings.index(header[3:], "@@")
	if end < 0 do return ""
	return strings.trim_space(header[3 + end + 2:])
}

// Recomputes the rows the selection covers (its line numbers stay fixed across rebuilds).
diff_view_sel_rows :: proc(v: ^Diff_View) {
	s := &v.sel
	if !s.active || v.res == nil || int(s.file) >= len(v.file_row) {
		s.active = s.active && v.res != nil && int(s.file) < len(v.file_row)
		return
	}
	start := v.file_row[s.file]
	end := int(s.file) + 1 < len(v.file_row) ? v.file_row[s.file + 1] : len(v.rows)
	ra, rh := -1, -1
	for ri in start ..< end {
		o, n := dv_row_nos(v, v.rows[ri])
		if ra < 0 && (s.side == DIFF_SIDE_OLD ? o : n) == s.anchor && s.anchor > 0 do ra = ri
		if rh < 0 && (s.head_side == DIFF_SIDE_OLD ? o : n) == s.head && s.head > 0 do rh = ri
	}
	if ra < 0 || rh < 0 {
		s.active = false
		s.row_lo, s.row_hi = -1, -1
		return
	}
	s.row_lo, s.row_hi = min(ra, rh), max(ra, rh)
	s.flipped = rh < ra
}

// The text a row shows in the selection's column (split) or its own (unified).
@(private = "file")
dv_row_text :: proc(v: ^Diff_View, row: Diff_Row, side: u8) -> (text: string, sign: string, ok: bool) {
	p := &v.res.patch
	sign = " "
	#partial switch row.kind {
	case .Line:
		ln := &p.lines[row.a]
		if ln.kind == .No_Newline do return
		if ln.kind == .Add do sign = "+"
		if ln.kind == .Del do sign = "-"
		return ln.text, sign, true
	case .Ctx:
		return p.ctx_lines[row.a].text, sign, true
	case .Split:
		li := side == DIFF_SIDE_OLD ? row.a : row.b
		if li < 0 do return
		ln := &p.lines[li]
		if ln.kind == .No_Newline do return
		if ln.kind == .Add do sign = "+"
		if ln.kind == .Del do sign = "-"
		return ln.text, sign, true
	}
	return
}

// Columns of row `ri` the selection covers: [c0, c1), c1 = -1 for "to the end of the line".
// In split layout only the selection's column is covered.
diff_view_sel_cols :: proc(v: ^Diff_View, ri: int, side: u8) -> (c0, c1: int, ok: bool) {
	s := &v.sel
	if !s.active || ri < s.row_lo || ri > s.row_hi do return
	if v.layout == .Split && side != s.side do return
	if !s.text do return 0, -1, true
	lo_col, hi_col := int(s.anchor_col), int(s.head_col)
	if s.flipped do lo_col, hi_col = hi_col, lo_col
	if s.row_lo == s.row_hi do return min(lo_col, hi_col), max(lo_col, hi_col), true
	c0, c1 = 0, -1
	if ri == s.row_lo do c0 = lo_col
	if ri == s.row_hi do c1 = hi_col
	return c0, c1, true
}

// ── Selection text (copy, comment snippets) ─────────────────────────────────

// The selected text. Whole lines with `signs` (for comment snippets and prompts: unified rows as-is,
// prefixed with +/-, split rows on the selected side); otherwise just the selected characters.
diff_view_selection_text :: proc(v: ^Diff_View, signs: bool, allocator := context.temp_allocator) -> string {
	if !v.sel.active || v.res == nil do return ""
	b := strings.builder_make(allocator)
	partial := v.sel.text && !signs
	for ri in v.sel.row_lo ..= v.sel.row_hi {
		if ri < 0 || ri >= len(v.rows) do continue
		text, sign, ok := dv_row_text(v, v.rows[ri], v.sel.side)
		if !ok do continue
		if partial {
			c0, c1, _ := diff_view_sel_cols(v, ri, v.sel.side)
			b0 := dv_byte_at_col(text, c0)
			b1 := c1 < 0 ? len(text) : dv_byte_at_col(text, c1)
			strings.write_string(&b, text[b0:max(b0, b1)])
			if c1 < 0 do strings.write_byte(&b, '\n')
			continue
		}
		if signs do strings.write_string(&b, sign)
		strings.write_string(&b, text)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

diff_view_copy :: proc(v: ^Diff_View) -> bool {
	txt := diff_view_selection_text(v, false)
	if len(txt) == 0 do return false
	diri_os_clipboard_set(raw_data(txt), i32(len(txt)))
	return true
}

// ⌘A: every line of the file the selection (or the top of the view) is in.
diff_view_select_file :: proc(v: ^Diff_View) {
	if v.res == nil || len(v.file_row) == 0 do return
	fi := v.sel.active ? int(v.sel.file) : int(v.rows[diff_first_visible_row(v.row_y[:], v.scroll.offset)].file)
	f := &v.res.patch.files[fi]
	if f.hunk_count == 0 do return
	h0 := &v.res.patch.hunks[f.first_hunk]
	hl := &v.res.patch.hunks[f.first_hunk + f.hunk_count - 1]
	v.sel = diff_sel_line(i32(fi), DIFF_SIDE_NEW, max(1, h0.new_start))
	v.sel.head = hl.new_start + max(0, hl.new_count - 1)
	if f.status == .Deleted {
		v.sel = diff_sel_line(i32(fi), DIFF_SIDE_OLD, max(1, h0.old_start))
		v.sel.head = hl.old_start + max(0, hl.old_count - 1)
	}
	diff_view_sel_rows(v)
}

// ── Comments ────────────────────────────────────────────────────────────────

// The line range a comment on the selection anchors to. Split: the selected column. Unified: the side
// of the last selected row (so the comment sits right under it), over the rows that have a number
// on that side; the quote still carries every selected row.
diff_view_sel_range :: proc(v: ^Diff_View) -> (side: u8, lo, hi: i32) {
	side = v.sel.side
	if v.layout != .Split && v.sel.row_hi >= 0 && v.sel.row_hi < len(v.rows) {
		row := v.rows[v.sel.row_hi]
		side = DIFF_SIDE_NEW
		if row.kind == .Line && v.res.patch.lines[row.a].kind == .Del do side = DIFF_SIDE_OLD
	}
	lo, hi = max(i32), 0
	for ri in v.sel.row_lo ..= v.sel.row_hi {
		if ri < 0 || ri >= len(v.rows) do continue
		o, n := dv_row_nos(v, v.rows[ri])
		no := side == DIFF_SIDE_OLD ? o : n
		if no <= 0 do continue
		lo, hi = min(lo, no), max(hi, no)
	}
	if hi == 0 do lo, hi = v.sel.anchor, v.sel.anchor
	return
}

@(private = "file")
dv_begin_comment :: proc(v: ^Diff_View) {
	if !v.sel.active || v.res == nil do return
	f := &v.res.patch.files[v.sel.file]
	ws_set(v.edit_path[:], &v.edit_path_len, diff_file_display_path(f))
	v.edit_side, v.edit_lo, v.edit_hi = diff_view_sel_range(v)
	snip := diff_view_selection_text(v, true)
	clear(&v.edit_snip)
	append(&v.edit_snip, ..transmute([]u8)snip)
	field_clear(&v.edit_field)
	v.editing = true
	v.dirty = true
}

dv_edit_path :: proc(v: ^Diff_View) -> string {
	if v.multi != nil do return v.multi.wanted
	return string(v.edit_path[:v.edit_path_len])
}

dv_commit_comment :: proc(v: ^Diff_View) {
	txt := strings.trim_space(field_str(&v.edit_field))
	if len(txt) > 0 {
		diff_comments_add(&g_diff_comments, dv_edit_path(v), v.edit_side, v.edit_lo, v.edit_hi, txt, string(v.edit_snip[:]))
	}
	v.editing = false
	field_clear(&v.edit_field)
	v.sel.active = false
	v.dirty = true
}

dv_cancel_comment :: proc(v: ^Diff_View) {
	v.editing = false
	field_clear(&v.edit_field)
	v.dirty = true
}

// Inserts every unsent comment into the source thread's composer and focuses it.
@(private = "file")
dv_send_comments :: proc(app: ^App_State, v: ^Diff_View) {
	label := v.res != nil ? v.res.label : ""
	prompt := diff_comments_prompt(&g_diff_comments, label)
	if len(prompt) == 0 do return
	src := diff_view_show_source(app)
	// A terminal session has no Diri composer: the agent CLI's own prompt is the composer (#1613).
	if src >= 0 && row_kind(&app.agents[src]) == .Terminal {
		if !diff_comments_to_terminal(app_term_for_agent(app, src), prompt) do return
		diff_comments_mark_sent(&g_diff_comments)
		v.dirty = true
		return
	}
	f := &app.composer_field
	if f.len > 0 && f.buf[f.len - 1] != '\n' do _ = field_append_text(f, "\n\n", true)
	_ = field_append_text(f, prompt, true)
	app.beh.focused_id = ID_COMPOSER_INPUT
	diff_comments_mark_sent(&g_diff_comments)
	v.dirty = true
}

// Types the comments into an agent CLI's prompt as one paste, without pressing Enter. Only when the
// program asked for bracketed paste: in a plain shell each pasted line would run as a command, so
// there the comments go to the clipboard instead and stay unsent.
diff_comments_to_terminal :: proc(ts: ^Term_Session, prompt: string) -> bool {
	if ts != nil && ts.master_fd >= 0 && ts.bracketed_paste {
		return term_write_paste(ts, strings.trim_right_space(prompt))
	}
	if len(prompt) > 0 do diri_os_clipboard_set(raw_data(prompt), i32(len(prompt)))
	return false
}

// ── Drawing ─────────────────────────────────────────────────────────────────

Diff_Colors :: struct {
	add_bg, add_word, add_gutter: Color,
	del_bg, del_word, del_gutter: Color,
	add_fg, del_fg:               Color,
	sel_bg:                       Color,
	kw, str, num, typ, fn, tag:   Color,
}

diff_colors :: proc(th: ^Theme) -> Diff_Colors {
	c: Diff_Colors
	green := th.status_active
	red := skin_danger()
	c.add_bg = Color{green[0], green[1], green[2], th.dark ? 0.11 : 0.10}
	c.add_gutter = Color{green[0], green[1], green[2], th.dark ? 0.17 : 0.16}
	c.add_word = Color{green[0], green[1], green[2], th.dark ? 0.30 : 0.26}
	c.del_bg = Color{red[0], red[1], red[2], th.dark ? 0.12 : 0.08}
	c.del_gutter = Color{red[0], red[1], red[2], th.dark ? 0.19 : 0.14}
	c.del_word = Color{red[0], red[1], red[2], th.dark ? 0.32 : 0.24}
	c.add_fg = green
	c.del_fg = red
	c.sel_bg = th.dark ? Color{0.38, 0.58, 1.0, 0.20} : Color{0.20, 0.45, 0.95, 0.14}
	c.kw = theme_tok(th, .Kw)
	c.str = theme_tok(th, .Str)
	c.num = theme_tok(th, .Num)
	c.typ = theme_tok(th, .Typ)
	c.fn = theme_tok(th, .Fn)
	c.tag = theme_tok(th, .Tag)
	return c
}

dv_class_color :: proc(c: ^Diff_Colors, th: ^Theme, k: Syn_Class, plain: Color) -> Color {
	switch k {
	case .Plain:    return plain
	case .Keyword:  return c.kw
	case .Type:     return c.typ
	case .Func:     return c.fn
	case .String:   return c.str
	case .Comment:  return th.text_muted
	case .Number, .Constant: return c.num
	case .Attr:     return c.typ
	case .Tag:      return c.tag
	case .Heading:  return c.kw
	}
	return plain
}

// Display column of byte `pos` (tabs to 4, UTF-8 continuation bytes take no column).
dv_col_of :: proc(s: string, pos: int) -> int {
	return dv_advance_col(s, 0, min(pos, len(s)), 0)
}

// The byte where display column `col` starts (a column inside a tab rounds to the nearer edge).
dv_byte_at_col :: proc(s: string, col: int) -> int {
	c := 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if (ch & 0xC0) == 0x80 || ch == '\r' do continue
		w := ch == '\t' ? 4 - (c & 3) : 1
		if col < c + w {
			return col - c > w / 2 ? dv_next_char(s, i) : i
		}
		c += w
	}
	return len(s)
}

@(private = "file")
dv_next_char :: proc(s: string, i: int) -> int {
	j := i + 1
	for j < len(s) && (s[j] & 0xC0) == 0x80 do j += 1
	return j
}

// Display columns of the word (letters, digits, _) around column `col`, for double-click.
dv_word_cols :: proc(s: string, col: int) -> (c0, c1: int) {
	is_word :: proc(c: u8) -> bool {
		return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c >= 0x80
	}
	i := dv_byte_at_col(s, col)
	if i >= len(s) || !is_word(s[i]) {
		if i > 0 && is_word(s[i - 1]) {
			i -= 1
		} else if i < len(s) {
			return dv_col_of(s, i), dv_col_of(s, dv_next_char(s, i))
		} else {
			return col, col
		}
	}
	lo, hi := i, i
	for lo > 0 && is_word(s[lo - 1]) do lo -= 1
	for hi < len(s) && is_word(s[hi]) do hi += 1
	return dv_col_of(s, lo), dv_col_of(s, hi)
}

@(private = "file")
dv_advance_col :: #force_inline proc(s: string, from, to, col_in: int) -> int {
	col := col_in
	end := min(to, len(s))
	for i in from ..< end {
		c := s[i]
		if c == '\t' {
			col += 4 - (col & 3)
		} else if (c & 0xC0) != 0x80 && c != '\r' {
			col += 1
		}
	}
	return col
}

// Draws s[lo:hi] starting at display column `col`, returning the column after it. Only the part
// inside [vis_lo, vis_hi) columns is shaped, so long lines never overflow the shaping buffer.
dv_draw_seg :: proc(dl: ^Draw_List, s: string, lo, hi, col_in: int, x0, baseline, mw: f32, vis_lo, vis_hi: int, color: Color) -> int {
	col := col_in
	i := lo
	for i < hi {
		if col >= vis_hi do return col
		c := s[i]
		if c == '\t' {
			col += 4 - (col & 3)
			i += 1
			continue
		}
		if c == '\r' {
			i += 1
			continue
		}
		// A run without tabs.
		j := i
		run_col := col
		start := -1
		start_col := 0
		for j < hi && s[j] != '\t' && s[j] != '\r' {
			if (s[j] & 0xC0) != 0x80 {
				if run_col >= vis_hi do break
				if start < 0 && run_col >= vis_lo {
					start = j
					start_col = run_col
				}
				run_col += 1
			}
			j += 1
		}
		if start >= 0 && j > start {
			draw_text(dl, s[start:j], x0 + f32(start_col) * mw, baseline, DIFF_CODE_PT, color, .Mono)
		}
		if run_col >= vis_hi do return run_col
		col = run_col
		i = j
	}
	return col
}

// The selection on one row: the whole row (`full`) for a line selection, else the selected characters
// of `text`, drawn at x (column 0 before horizontal scroll) and clipped to the code area.
@(private = "file")
dv_draw_sel :: proc(dl: ^Draw_List, v: ^Diff_View, ri: int, side: u8, full: Rect, text: string, x, w, mw: f32, col: Color) {
	c0, c1, ok := diff_view_sel_cols(v, ri, side)
	if !ok do return
	if !v.sel.text {
		draw_rect(dl, full, col)
		return
	}
	end := c1 < 0 ? dv_col_of(text, len(text)) + 1 : c1 // a whole line shows its newline as one cell
	if end <= c0 do return
	x0 := x - v.hscroll
	l := max(x, x0 + f32(c0) * mw)
	r := min(x + w, x0 + f32(end) * mw)
	if r > l do draw_rect(dl, Rect{l, full.y, r - l, full.h}, col)
}

// One line of code: change-word backgrounds, then syntax-colored text.
dv_draw_code :: proc(dl: ^Draw_List, th: ^Theme, dc: ^Diff_Colors, text: string, toks: []Syn_Span, words: []Diff_Range, word_bg: Color, x, y, w, h, hscroll, mw: f32, plain: Color) {
	if len(text) == 0 do return
	old := clip_push(dl, Rect{x, y, w, h})
	defer dl.clip = old
	x0 := x - hscroll
	if len(words) > 0 {
		wpos, wcol := 0, 0
		for r in words {
			rs := min(int(r.start), len(text))
			re := min(int(r.start + r.len), len(text))
			if rs < wpos {
				wpos, wcol = 0, 0
			}
			wcol = dv_advance_col(text, wpos, rs, wcol)
			c0 := wcol
			wcol = dv_advance_col(text, rs, re, wcol)
			wpos = re
			if wcol > c0 do draw_rect(dl, Rect{x0 + f32(c0) * mw, y + 2, f32(wcol - c0) * mw, h - 4}, word_bg, 3)
		}
	}
	vis_lo := max(0, int(hscroll / mw) - 1)
	vis_hi := vis_lo + int(w / mw) + 3
	baseline := y + h * 0.5 + DIFF_CODE_PT * 0.35
	col := 0
	pos := 0
	for t in toks {
		ts := int(t.start)
		te := min(len(text), int(t.start + t.len))
		if ts > pos do col = dv_draw_seg(dl, text, pos, ts, col, x0, baseline, mw, vis_lo, vis_hi, plain)
		if col >= vis_hi do return
		col = dv_draw_seg(dl, text, ts, te, col, x0, baseline, mw, vis_lo, vis_hi, dv_class_color(dc, th, t.class, plain))
		pos = te
	}
	if pos < len(text) do dv_draw_seg(dl, text, pos, len(text), col, x0, baseline, mw, vis_lo, vis_hi, plain)
}

@(private = "file")
dv_line_spans :: proc(p: ^Diff_Patch, ln: ^Diff_Line) -> (toks: []Syn_Span, words: []Diff_Range) {
	if ln.tok_n > 0 && int(ln.tok_first + ln.tok_n) <= len(p.toks) do toks = p.toks[ln.tok_first:][:ln.tok_n]
	if ln.wd_n > 0 && int(ln.wd_first + ln.wd_n) <= len(p.words) do words = p.words[ln.wd_first:][:ln.wd_n]
	return
}

@(private = "file")
dv_draw_num :: proc(dl: ^Draw_List, no: i32, right_x: f32, y, h, num_w: f32, col: Color) {
	if no <= 0 do return
	nb: [16]u8 = ---
	k := len(nb)
	v := no
	for v > 0 {
		k -= 1
		nb[k] = u8('0' + v % 10)
		v /= 10
	}
	s := string(nb[k:])
	w := f32(len(s)) * num_w
	draw_text(dl, s, right_x - w, y + h * 0.5 + DIFF_NUM_PT * 0.35, DIFF_NUM_PT, col, .Mono)
}

@(private = "file")
dv_status_letter :: proc(f: ^Diff_File) -> string {
	switch f.status {
	case .Added:    return "A"
	case .Deleted:  return "D"
	case .Renamed:  return "R"
	case .Modified: return "M"
	}
	return "M"
}

// Pane header controls (scope switch), right-aligned ending at `right`. Returns their left edge.
diff_view_draw_header :: proc(dl: ^Draw_List, th: ^Theme, right, y, h, mx, my: f32, blocked: bool) -> f32 {
	v := &g_dv
	if v.mode == .Files || v.multi != nil {
		v.tab_r = {}
		return right
	}
	tabs := [4]string{"Last turn", "Uncommitted", "Branch", "Commits"}
	pad: f32 = 3
	ws: [4]f32
	total: f32 = pad * 2
	for i in 0 ..< 4 {
		ws[i] = measure_text(tabs[i], 12.0, .Regular) + 16
		total += ws[i]
	}
	ch: f32 = 26
	r := Rect{right - total, y + (h - ch) * 0.5, total, ch}
	seg_sk := skin_draw_segmented_bar(dl, r, th)
	if !seg_sk do draw_rect(dl, r, th.hover_fill, ch * 0.5, th.border, 1.0)
	x := r.x + pad
	for i in 0 ..< 4 {
		tr := Rect{x, r.y + pad, ws[i], ch - pad * 2}
		v.tab_r[i] = tr
		sel := Diff_Scope(i) == v.scope
		hov := !blocked && rect_contains(tr, mx, my)
		if seg_sk {
			_ = skin_draw_segment(dl, r, tr, i == 0, i == 3, sel, hov, th)
		} else if sel {
			draw_rect(dl, tr, th.dark ? th.surfaces[3] : th.surfaces[1], tr.h * 0.5, th.border, 0.5)
		} else if hov {
			draw_rect(dl, tr, th.hover_fill, tr.h * 0.5)
		}
		draw_text_center(dl, tabs[i], tr, 12.0, skin_tab_fg(th, sel, hov, sel ? th.text : th.text_secondary), .Regular)
		tip(tr, tip_tr(DIFF_SCOPE_TIPS[i]), "", 0, blocked)
		x += ws[i]
	}
	return r.x
}

// Width of the side list in a pane of width `w`: 0 when hidden. `fits` is false in a pane too
// narrow for a list at all, which has no toggle either.
dv_side_w :: proc(v: ^Diff_View, w: f32) -> (side_w: f32, fits: bool) {
	if v.mode == .Changes && v.multi != nil && w < 720 do return v.multi.narrow_list ? w : 0, true
	fits = w >= (v.mode == .Files ? 560 : 720)
	if !fits || v.list_hidden do return 0, fits
	// The minimum holds the toggle and both tabs with a three-digit count.
	if v.mode == .Files do return clamp(math.floor(w * 0.28), 228, 320), true
	return clamp(math.floor(w * 0.26), 228, 300), true
}

diff_view_toggle_list :: proc(v: ^Diff_View) {
	if v.mode == .Changes && v.multi != nil {
		changes_cancel_form(v.multi)
		v.multi.tree_focus = false
		if v.pane_r.w < 720 {
			v.multi.narrow_list = !v.multi.narrow_list
			v.multi.bar = {}
			v.multi.tree_focus = v.multi.narrow_list
			return
		}
	}
	v.list_hidden = !v.list_hidden
	// Keys must not keep going to a list that is no longer there.
	if v.list_hidden && (g_fv.focus == .Filter || g_fv.focus == .Tree) {
		g_fv.focus = g_fv.doc != nil && g_fv.doc.kind == .Text ? .Editor : .Tree
	}
}

// The list toggle (when the pane has room for a list), then the mode tabs ("Changes 5",
// "All files") in `r`, left-aligned. Records their rects for clicks.
dv_draw_mode_tabs :: proc(dl: ^Draw_List, th: ^Theme, v: ^Diff_View, r: Rect, mx, my: f32, blocked: bool, changes: int, toggle: bool) -> f32 {
	x := r.x + 8
	if toggle {
		v.list_tog_r = Rect{x, r.y + (r.h - 26) * 0.5, 26, 26}
		hov := !blocked && rect_contains(v.list_tog_r, mx, my)
		tog_sk := skin_draw_button(dl, v.list_tog_r, 5.0, th, .Toolbar_Icon, hov, false, -1.0)
		if !tog_sk && hov do draw_rect(dl, v.list_tog_r, th.hover_fill, 7)
		draw_ui_icon(dl, .Layout_Left, x + 13, r.y + r.h * 0.5, 13, (hov || tog_sk) ? th.text : th.text_muted)
		tip_hov(hov, v.list_tog_r, tip_tr(v.list_hidden ? .Tip_List_Show : .Tip_List_Hide))
		x += 30
	}
	cnt: [16]u8
	for i in 0 ..< 2 {
		lbl := i == 0 ? "Changes" : "All files"
		num := ""
		if i == 0 && changes > 0 do num = fmt.bprintf(cnt[:], "%d", changes)
		w := measure_text(lbl, 12.5, .Regular) + 20
		nw: f32 = 0
		if len(num) > 0 {
			nw = measure_text(num, 11, .Regular) + 10
			w += nw + 4
		}
		tr := Rect{x, r.y + (r.h - 26) * 0.5, w, 26}
		v.mode_r[i] = tr
		on := Diff_Mode(i) == v.mode
		hov := !blocked && rect_contains(tr, mx, my)
		tab_sk := skin_draw_tab(dl, tr, on, hov, th, tr.h * 0.5)
		if !tab_sk {
			if on {
				draw_rect(dl, tr, th.dark ? th.surfaces[3] : th.surfaces[1], 7, th.border, 0.5)
			} else if hov {
				draw_rect(dl, tr, th.hover_fill, 7)
			}
		}
		draw_text_centered_y(dl, lbl, tr.x + 10, tr, 12.5, skin_tab_fg(th, on, hov, on || hov ? th.text : th.text_secondary), .Regular)
		if len(num) > 0 {
			nr := Rect{tr.x + tr.w - 10 - nw, tr.y + 5, nw, tr.h - 10}
			dark_tab := tab_sk && on && skin_selection_is_dark_bg(th)
			badge_bg := dark_tab ? Color{1, 1, 1, 0.24} : ((tab_sk && on) ? Color{0.10, 0.34, 0.56, 0.14} : th.hover_fill)
			badge_fg := (tab_sk && on) ? skin_primary_btn_fg(th) : th.text_secondary
			draw_rect(dl, nr, badge_bg, skin_input_radius(th, nr.h * 0.5))
			draw_text_center(dl, num, nr, 11, badge_fg, .Regular)
		}
		tip(tr, tip_tr(i == 0 ? .Tip_Files_Changes : .Tip_Files_All), "", 0, blocked)
		x += w + 4
	}
	return x - r.x
}

diff_view_set_mode :: proc(app: ^App_State, mode: Diff_Mode) {
	v := &g_dv
	if v.mode == mode do return
	v.mode = mode
	if v.multi != nil { changes_cancel_form(v.multi); v.multi.layout_rev += 1 }
	if mode == .Files && diff_view_cwd() != "" {
		if v.multi != nil do fv_parent_target(v.multi.cwd)
		fv_index_request(diff_view_cwd()) // status may have moved on since it was last shown
		if g_fv.doc == nil do g_fv.focus = .Tree
	}
	diff_title_sync(app)
}

// What the pane's row and header say: the file that is open, else which side of the pane shows.
diff_pane_title :: proc() -> string {
	if g_dv.mode != .Files do return "Changes"
	if g_fv.doc == nil do return "Files"
	rel := fv_rel(g_fv.doc)
	return rel[strings.last_index_byte(rel, '/') + 1:]
}

// The same three states as a glyph: a file, the folder, or the branch's changes.
diff_pane_icon :: proc() -> UI_Icon {
	if g_dv.mode != .Files do return .Git_Branch_02
	return g_fv.doc != nil ? .File_06 : .Folder
}

// Another file or side is showing. A name the person gave the row stays.
diff_title_sync :: proc(app: ^App_State) {
	di := diff_agent_idx(app)
	if di < 0 || app.agents[di].named do return
	a := &app.agents[di]
	ws_set(a.title_buf[:], &a.title_len, diff_pane_title())
}

@(private = "file")
dv_ctree_open :: proc(t: ^Ftree, node: i32, ud: rawptr) -> bool {
	return !g_dv.ccollapsed[dv_key(&g_dv, t.nodes[node].path)]
}

// The Changes list as a tree, rebuilt when a new result lands or a folder toggles.
dv_ctree_refresh :: proc(v: ^Diff_View) {
	if v.multi != nil {
		if !v.crows_dirty do return
		v.crows_dirty = false
		ftree_rows(&v.ctree,&v.crows,dv_ctree_open,nil,keep_root = true)
		return
	}
	if v.res == nil do return
	if v.ctree_serial != v.res.serial {
		v.ctree_serial = v.res.serial
		ftree_destroy(&v.ctree)
		paths := make([]string, len(v.res.patch.files), context.temp_allocator)
		for &f, i in v.res.patch.files do paths[i] = diff_file_display_path(&f)
		ftree_build(&v.ctree, paths)
		v.crows_dirty = true
	}
	if !v.crows_dirty do return
	v.crows_dirty = false
	ftree_rows(&v.ctree, &v.crows, dv_ctree_open, nil)
}

@(private = "file")
dv_status_byte :: proc(f: ^Diff_File) -> u8 {
	switch f.status {
	case .Added:    return 'A'
	case .Deleted:  return 'D'
	case .Renamed:  return 'R'
	case .Modified: return 'M'
	}
	return 'M'
}

// The Files mode of the pane: tree on the left, the open file on the right.
@(private = "file")
dv_draw_files :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, pane: Rect, mx, my: f32, focused, blocked: bool, dt: f32, out_ime_rect: ^[4]f32) -> (anim: bool) {
	v := &g_dv
	fv := &g_fv
	nchanges := 0
	if m := v.multi; m != nil {
		if m.snap != nil do nchanges = len(m.snap.files)
	} else if r := diff_cache_get(diff_view_cwd(), diff_view_tid(), .Uncommitted); r != nil do nchanges = len(r.patch.files)
	if g_fv.idx == nil && !fv_index_loading() && diff_view_cwd() != "" do fv_index_request(diff_view_cwd())
	side_w, fits := dv_side_w(v, pane.w)
	no_file := fv.doc == nil && fv.want_rel_len == 0
	if fits && v.list_hidden && !no_file && focused && fv.focus == .Filter {
		// Finding a file (⌘F without a text file, or typing a name) needs the list back.
		v.list_hidden = false
		side_w, _ = dv_side_w(v, pane.w)
	}
	has_side := side_w > 0
	show_tree := !has_side && (no_file || (!fits && fv.tree_only))
	right := Rect{pane.x + side_w + (has_side ? 1 : 0), pane.y, pane.w - side_w - (has_side ? 1 : 0), pane.h}
	fv.side_r, fv.filter_r = {}, {}
	if has_side {
		sr := Rect{pane.x, pane.y, side_w, pane.h}
		fv.side_r = sr
		draw_rect(dl, Rect{sr.x + sr.w, sr.y, 1, sr.h}, theme_skin(th).chrome_material != .Flat ? theme_skin(th).divider : th.border)
		if !skin_draw_toolbar_strip(dl, Rect{sr.x, sr.y, sr.w, DIFF_TOOLBAR_H}, th) {
			draw_rect(dl, Rect{sr.x, sr.y + DIFF_TOOLBAR_H - 1, sr.w, 1}, th.border)
		}
		_ = dv_draw_mode_tabs(dl, th, v, Rect{sr.x, sr.y, sr.w, DIFF_TOOLBAR_H}, mx, my, blocked, nchanges, true)
		anim |= fv_draw_side(dl, th, app, Rect{sr.x, sr.y + DIFF_TOOLBAR_H, sr.w, sr.h - DIFF_TOOLBAR_H}, mx, my, focused, blocked, dt)
	}
	tb := Rect{right.x, right.y, right.w, DIFF_TOOLBAR_H}
	if !skin_draw_toolbar_strip(dl, tb, th) {
		draw_rect(dl, Rect{tb.x, tb.y + tb.h - 1, tb.w, 1}, th.border)
	}
	if !has_side {
		tw := dv_draw_mode_tabs(dl, th, v, tb, mx, my, blocked, nchanges, fits)
		fv_draw_toolbar(dl, th, Rect{tb.x + tw, tb.y, tb.w - tw, tb.h}, mx, my, blocked, !fits)
		if fits do fv.path_r = {} // only a narrow pane's path switches to the tree
	} else {
		fv_draw_toolbar(dl, th, tb, mx, my, blocked, false)
	}
	body := Rect{right.x, right.y + DIFF_TOOLBAR_H, right.w, max(0, right.h - DIFF_TOOLBAR_H)}
	if show_tree {
		fv.side_r = body
		fv.body_r = {}
		fv.text_r = {}
		anim |= fv_draw_side(dl, th, app, body, mx, my, focused, blocked, dt)
		return
	}
	anim |= fv_draw_body(dl, th, app, body, mx, my, focused, blocked, dt, out_ime_rect)
	return
}

diff_view_draw :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, pane: Rect, mx, my: f32, focused, blocked: bool, dt: f32, out_ime_rect: ^[4]f32) -> bool {
	v := &g_dv
	anim := false
	v.drawn = true
	v.pane_r = pane
	if v.multi != nil && pane.w >= 720 do v.multi.narrow_list = false
	v.stage_hit_count = 0
	pr_review_begin_frame()
	if pane.w < 40 || pane.h < 40 do return false
	old_clip := clip_push(dl, pane)
	defer dl.clip = old_clip

	// Pick up a result that landed for the current key.
	if v.scope == .Commits {
		if v.res == nil && g_dc.res != nil && g_dc.res.cwd == diff_view_cwd() {
			v.res = g_dc.res
			v.dirty = true
		}
	} else if v.multi == nil && v.res == nil && v.cwd_len > 0 {
		if r := diff_cache_get(diff_view_cwd(), diff_view_tid(), v.scope, v.filter); r != nil {
			v.res = r
			v.dirty = true
			v.let_go = false
		} else if v.let_go {
			diff_request(diff_view_cwd(), diff_view_tid(), v.scope, filter = v.filter) // one at a time, however often this asks
		}
	}
	v.mode_r, v.list_tog_r = {}, {}
	if v.mode == .Files {
		v.list_r, v.body_r, v.refresh_r, v.find_btn_r, v.send_r, v.plus_r = {}, {}, {}, {}, {}, {}
		v.layout_r, v.filter_r = {}, {}
		g_dc.list_r, g_dc.bar_prev_r, g_dc.bar_next_r = {}, {}, {}
		g_dga.bar_r = {}
		return dv_draw_files(dl, th, app, pane, mx, my, focused, blocked, dt, out_ime_rect)
	}
	v.filter_r = {}
	fv_clear_geometry()
	if v.multi == nil do pr_review_tick(diff_view_cwd(), diff_view_tid())
	loading := v.cwd_len > 0 && (v.scope == .Commits ? diff_commits_loading() : diff_is_loading(diff_view_cwd(), diff_view_tid(), v.scope, v.filter))
	nfiles := v.res != nil && len(v.res.err) == 0 ? len(v.res.patch.files) : 0
	if m := v.multi; m != nil {
		loading = m.scanning || m.loading
		if m.snap != nil do nfiles = len(m.snap.files)
	}
	if v.filter != .All { // the tab counts every change, whatever the filter
		if r := diff_cache_get(diff_view_cwd(), diff_view_tid(), v.scope); r != nil do nfiles = len(r.patch.files)
	}

	// Side list (when there is room and it is not hidden), full height with the mode tabs on top.
	list_w, list_fits := dv_side_w(v, pane.w)
	right := Rect{pane.x + list_w + (list_w > 0 ? 1 : 0), pane.y, pane.w - list_w - (list_w > 0 ? 1 : 0), pane.h}
	v.list_r = {}
	g_dc.list_r, g_dc.bar_prev_r, g_dc.bar_next_r = {}, {}, {}
	if list_w > 0 {
		sr := Rect{pane.x, pane.y, list_w, pane.h}
		draw_rect(dl, Rect{sr.x + sr.w, sr.y, 1, sr.h}, theme_skin(th).chrome_material != .Flat ? theme_skin(th).divider : th.border)
		if !skin_draw_toolbar_strip(dl, Rect{sr.x, sr.y, sr.w, DIFF_TOOLBAR_H}, th) {
			draw_rect(dl, Rect{sr.x, sr.y + DIFF_TOOLBAR_H - 1, sr.w, 1}, th.border)
		}
		_ = dv_draw_mode_tabs(dl, th, v, Rect{sr.x, sr.y, sr.w, DIFF_TOOLBAR_H}, mx, my, blocked, nfiles, true)
		if v.scope == .Commits {
			lr := Rect{pane.x, pane.y + DIFF_TOOLBAR_H + 4, list_w, max(0, pane.h - DIFF_TOOLBAR_H - 10)}
			anim |= diff_commits_draw_list(dl, th, lr, mx, my, blocked, dt)
		}
	}

	cur_file := -1
	if v.multi != nil do cur_file = v.multi.selected
	else if v.res != nil do cur_file = diff_nav_file(v)
	if list_w > 0 && v.scope != .Commits && (v.multi != nil || v.res != nil && len(v.res.patch.files)>0) {
		lr := Rect{pane.x, pane.y + DIFF_TOOLBAR_H + 4, list_w, pane.h - DIFF_TOOLBAR_H - 10}
		v.list_r = lr
		dv_ctree_refresh(v)
		v.list.content_h = f32(len(v.crows)) * FV_ROW_H + 8
		scroll_area_clamp(&v.list, lr.h)
		anim |= scroll_area_step(&v.list, lr.h, dt)
		hov_list := !blocked && rect_contains(lr, mx, my)
		lold := clip_push(dl, lr)
		first := max(0, int(scroll_shown(&v.list) / FV_ROW_H) - 1)
		last := min(len(v.crows), first + int(lr.h / FV_ROW_H) + 3)
		for i in first ..< last {
			row := v.crows[i]
			n := &v.ctree.nodes[row.node]
			r := Rect{lr.x, lr.y + f32(i) * FV_ROW_H - scroll_shown(&v.list), list_w, FV_ROW_H}
			if m := v.multi; m != nil && m.tree_focus && i == m.focus do draw_rect(dl,Rect{r.x+2,r.y+3,2,r.h-6},th.text_secondary)
			if n.entry < 0 {
				fv_draw_tree_row(dl, th, r, row.depth, row.name, "", true, !v.ccollapsed[dv_key(v, n.path)], 0, 0, 0, false, false, hov_list && rect_contains(r, mx, my), hov_list)
				continue
			}
			if m := v.multi; m != nil {
				if m.snap == nil || int(n.entry) >= len(m.snap.files) do continue
				f := &m.snap.files[n.entry]
				name := row.name
				if f.old != "" do name = fmt.tprintf("%s ← %s", name, f.old)
				fv_draw_tree_row(dl,th,r,row.depth,name,"",false,false,f.status,i32(f.add),i32(f.del),false,int(n.entry)==cur_file,hov_list && rect_contains(r,mx,my),hov_list)
				tip_hov(hov_list && rect_contains(r,mx,my),r,f.project)
				continue
			}
			f := &v.res.patch.files[n.entry]
			name := row.name
			nb: [1024]u8
			if f.status == .Renamed do name = fmt.bprintf(nb[:], "%s ← %s", row.name, f.old_path)
			fv_draw_tree_row(dl, th, r, row.depth, name, "", false, false, dv_status_byte(f), i32(f.additions), i32(f.deletions),
				false, int(n.entry) == cur_file, hov_list && rect_contains(r, mx, my), hov_list)
		}
		dl.clip = lold
		anim |= draw_overlay_scrollbar(dl, lr, &v.list, mx, my, th, dt)
	}
	if v.multi != nil && list_w == pane.w {
		v.body_r, v.refresh_r, v.find_btn_r, v.layout_r, v.send_r, v.plus_r = {}, {}, {}, {}, {}, {}
		if nfiles == 0 do draw_text_center(dl,changes_message(v.multi),v.list_r,12.5,th.text_muted)
		return anim
	}

	// Toolbar
	tb := Rect{right.x, right.y, right.w, DIFF_TOOLBAR_H}
	if !skin_draw_toolbar_strip(dl, tb, th) {
		draw_rect(dl, Rect{tb.x, tb.y + tb.h - 1, tb.w, 1}, th.border)
	}
	// Right side: refresh, find, layout switch, send comments.
	rx := right.x + right.w - 12
	v.refresh_r = Rect{rx - 26, tb.y + (tb.h - 26) * 0.5, 26, 26}
	rx -= 26
	if loading {
		draw_matrix_loader(dl, v.refresh_r.x + 13, v.refresh_r.y + 13, app.elapsed_sec, th.text_muted)
		anim = true
	} else {
		hov := !blocked && rect_contains(v.refresh_r, mx, my)
		rsk := skin_draw_button(dl, v.refresh_r, 5.0, th, .Toolbar_Icon, hov, false, -1.0)
		if !rsk && hov do draw_rect(dl, v.refresh_r, th.hover_fill, 7)
		draw_ui_icon(dl, .Refresh_Cw_01, v.refresh_r.x + 13, v.refresh_r.y + 13, 13, (hov || rsk) ? th.text : th.text_muted)
		tip_hov(hov, v.refresh_r, tip_tr(.Tip_Refresh))
	}
	rx -= 4
	v.find_btn_r = Rect{rx - 26, tb.y + (tb.h - 26) * 0.5, 26, 26}
	rx -= 26
	{
		fhov := !blocked && rect_contains(v.find_btn_r, mx, my)
		fsk := skin_draw_button(dl, v.find_btn_r, 5.0, th, g_df.open ? .Primary : .Toolbar_Icon, fhov, false, -1.0)
		if !fsk && (g_df.open || fhov) do draw_rect(dl, v.find_btn_r, g_df.open ? th.active_fill : th.hover_fill, 7)
		draw_ui_icon(dl, .Search_Md, v.find_btn_r.x + 13, v.find_btn_r.y + 13, 13, (fsk && g_df.open) ? skin_primary_btn_fg(th) : ((g_df.open || fhov || fsk) ? th.text : th.text_muted))
		tip_hov(fhov, v.find_btn_r, tip_tr(.Tip_Diff_Find), "⌘F")
	}
	rx -= 8
	v.layout_r = {}
	if v.multi == nil || list_w > 0 || pane.w >= 444 && (pane.w >= 610 || diff_comments_unsent(&g_diff_comments) == 0) {
		lbls := [2]string{"Unified", "Split"}
		lw: [2]f32
		for i in 0 ..< 2 do lw[i] = measure_text(lbls[i], 12.0, .Regular) + 16
		seg := Rect{rx - (lw[0] + lw[1] + 6), tb.y + (tb.h - 26) * 0.5, lw[0] + lw[1] + 6, 26}
		lseg_sk := skin_draw_segmented_bar(dl, seg, th)
		if !lseg_sk do draw_rect(dl, seg, th.hover_fill, 13, th.border, 1.0)
		sx := seg.x + 3
		for i in 0 ..< 2 {
			r := Rect{sx, seg.y + 3, lw[i], seg.h - 6}
			v.layout_r[i] = r
			on := Diff_Layout(i) == v.layout
			lhov := !blocked && rect_contains(r, mx, my)
			if lseg_sk {
				_ = skin_draw_segment(dl, seg, r, i == 0, i == 1, on, lhov, th)
			} else if on {
				draw_rect(dl, r, th.dark ? th.surfaces[3] : th.surfaces[1], r.h * 0.5, th.border, 0.5)
			}
			draw_text_center(dl, lbls[i], r, 12.0, skin_tab_fg(th, on, lhov, on ? th.text : th.text_secondary), .Regular)
			tip(r, tip_tr(i == 0 ? .Tip_Diff_Unified : .Tip_Diff_Split), "", 0, blocked)
			sx += lw[i]
		}
		rx = seg.x - 8
	}
	tx := right.x + 14
	if list_w == 0 do tx = right.x + dv_draw_mode_tabs(dl, th, v, tb, mx, my, blocked, nfiles, list_fits) + 8
	// All / Staged / Unstaged, only while something is staged: first in the toolbar, or in a row of
	// its own when the pane is too narrow.
	filter_on := diff_view_filter_shown()
	filter_row := false
	if filter_on {
		if fw := dv_filter_width(); rx - 2 - tx >= fw {
			dv_draw_filter(dl, th, v, tx - 4, tb, mx, my, blocked)
			tx += fw + 8
		} else {
			filter_row = true
		}
	}
	v.send_r = {}
	if unsent := diff_comments_unsent(&g_diff_comments); unsent > 0 && rx - (v.multi != nil || filter_on && !filter_row ? tx : right.x) > (v.multi != nil ? 112 : 330) {
		sb: [64]u8
		lbl := fmt.bprintf(sb[:], "Add %d %s to prompt", unsent, unsent == 1 ? "comment" : "comments")
		if v.multi != nil && rx-tx < 200 do lbl = "Add to prompt"
		w := measure_text(lbl, 12.0, .Regular) + 22
		v.send_r = Rect{rx - w, tb.y + (tb.h - 26) * 0.5, w, 26}
		hov := !blocked && rect_contains(v.send_r, mx, my)
		if skin_draw_button(dl, v.send_r, 13, th, .Primary, hov, false, 1.0) {
			draw_text_center(dl, lbl, v.send_r, 12.0, skin_primary_btn_fg(th), .Regular)
		} else {
			draw_rect(dl, v.send_r, hov ? Color{th.primary_bg[0], th.primary_bg[1], th.primary_bg[2], 0.9} : th.primary_bg, 13)
			draw_text_center(dl, lbl, v.send_r, 12.0, th.primary_fg, .Regular)
		}
	}

	if v.send_r.w > 0 do rx = v.send_r.x - 8
	if v.multi == nil && rx - (filter_on && !filter_row ? tx : right.x) > 220 {
		rx = pr_review_draw_toolbar_toggle(dl, th, rx, tb.y, tb.h, mx, my, blocked)
	}

	left_limit := rx - 2
	lold_tb := clip_push(dl, Rect{tx, tb.y, max(0, left_limit - tx), tb.h})
	if v.multi != nil {
		if list_w > 0 do draw_text_ellipsized(dl,"Uncommitted",tx,tb,max(0,left_limit-tx),12,th.text_secondary,.Regular)
	} else if v.res != nil && len(v.res.err) == 0 && len(v.res.patch.files) > 0 {
		nb: [64]u8
		if list_w > 0 {
			files := fmt.bprintf(nb[:], "%d %s", len(v.res.patch.files), len(v.res.patch.files) == 1 ? "file" : "files")
			fw := draw_text_ellipsized(dl, files, tx, tb, 120, 12.0, th.text_secondary, .Regular)
			if len(v.res.patch.files) > 1 do tip(Rect{tx - 4, tb.y + 6, min(fw + 8, left_limit - tx + 4), tb.h - 12}, tip_tr(.Tip_Diff_Files_Keys), "] [", 0, blocked)
			tx += fw + 10
		}
		if v.res.patch.pictures == nil || v.total_add+v.total_del > 0 {
			ab, db: [24]u8
			astr := fmt.bprintf(ab[:], "+%d", v.total_add)
			dstr := fmt.bprintf(db[:], "-%d", v.total_del)
			tx += draw_text_ellipsized(dl, astr, tx, tb, 80, 12.0, th.status_active, .Mono) + 6
			tx += draw_text_ellipsized(dl, dstr, tx, tb, 80, 12.0, skin_danger(), .Mono) + 10
		}
		if len(v.res.label) > 0 && !filter_on do tx += draw_text_ellipsized(dl, v.res.label, tx, tb, max(0, left_limit - tx), 12.0, th.text_muted, .Regular) + 10
	}
	dl.clip = lold_tb

	git_h := v.multi != nil ? changes_bar_height(v,right.w) : diff_git_bar_height(diff_view_tid())
	git_r := Rect{right.x, right.y + right.h - git_h, right.w, git_h}
	content_y := right.y + DIFF_TOOLBAR_H
	if v.scope == .Commits && list_w == 0 && g_dc.log != nil && len(g_dc.log.commits) > 0 {
		cb_r := Rect{right.x, content_y, right.w, DIFF_COMMIT_BAR_H}
		diff_commits_draw_narrow_bar(dl, th, cb_r, mx, my, blocked)
		content_y += DIFF_COMMIT_BAR_H
	}
	if filter_row {
		fr := Rect{right.x, content_y, right.w, DIFF_TOOLBAR_H}
		dv_draw_filter(dl, th, v, fr.x + 10, fr, mx, my, blocked)
		draw_rect(dl, Rect{fr.x, fr.y + fr.h - 1, fr.w, 1}, th.border)
		content_y += fr.h
	}
	if m := v.multi; m != nil {
		if issue := changes_notice(m); issue != "" {
			band := Rect{right.x,content_y,right.w,28}
			draw_text_ellipsized(dl,issue,band.x+14,band,band.w-28,12,th.text_secondary,.Regular)
			tip_hov(!blocked && rect_contains(band,mx,my),band,issue)
			content_y += band.h
		}
	}
	content := Rect{right.x, content_y, right.w, max(0, right.y + right.h - git_h - content_y)}
	if v.res == nil && v.multi != nil {
		m := v.multi
		v.body_r = {}
		if m.wanted != "" && m.snap != nil && len(m.snap.files) > 0 {
			band := Rect{content.x,content.y,content.w,32}
			draw_text_ellipsized(dl,m.wanted,band.x+14,band,band.w-28,12,th.text,.Mono)
		}
		draw_text_center(dl,changes_message(m),content,12.5,th.text_muted)
		if git_h > 0 do anim |= changes_draw_bar(dl,th,v,git_r,mx,my,focused,blocked,out_ime_rect)
		return anim
	}
	if v.res == nil {
		msg := v.cwd_len == 0 ? "No work tree" : "Loading…"
		if v.scope == .Commits && g_dc.log != nil && !diff_commits_loading() {
			msg = len(g_dc.log.err) > 0 ? g_dc.log.err : (len(g_dc.log.commits) == 0 ? "No commits yet" : "Select a commit")
		}
		draw_text_center(dl, msg, content, 12.5, th.text_muted)
		if git_h > 0 do anim |= diff_git_draw_bar(dl, th, app, git_r, diff_view_tid(), mx, my, focused, blocked, out_ime_rect)
		else do g_dga.bar_r = {}
		return anim
	}
	if len(v.res.err) > 0 || len(v.res.patch.files) == 0 {
		if v.dirty do diff_view_build_rows(v, content.w) // no rows left over from the last diff to click
		v.body_r, v.plus_r = {}, {}
		none := v.filter == .Unstaged ? "Everything is staged" : "No changes"
		draw_text_center(dl, len(v.res.err) > 0 ? v.res.err : none, content, 12.5, th.text_muted)
		if git_h > 0 do anim |= diff_git_draw_bar(dl, th, app, git_r, diff_view_tid(), mx, my, focused, blocked, out_ime_rect)
		else do g_dga.bar_r = {}
		return anim
	}

	body := content
	if v.dirty || abs(v.built_w - body.w) > 0.5 do diff_view_build_rows(v, body.w)
	v.body_r = body
	diff_find_refresh(&g_df, v)
	anim |= diff_nav_step(v, dt)
	if v.copied_t > 0 do v.copied_t = max(0, v.copied_t - dt)
	p := &v.res.patch
	anim |= scroll_area_step(&v.scroll, body.h, dt)
	first_vis := diff_first_visible_row(v.row_y[:], scroll_shown(&v.scroll))

	// Body
	v.scroll.offset = scroll_anchor_clamp(&v.anchor.at, v.scroll.offset, v.scroll.content_h - body.h) // after a resize
	bold := clip_push(dl, body)
	dc := diff_colors(th)
	mw := measure_text("0", DIFF_CODE_PT, .Mono)
	num_w := measure_text("0", DIFF_NUM_PT, .Mono)
	nw := num_w * f32(v.num_cols)
	split := v.layout == .Split
	half := split ? math.floor(body.w * 0.5) : body.w
	// Unified: [old no][new no][sign] code.  Split: per half [no][sign] code.
	gutter := split ? nw + 16 : nw * 2 + 26
	v.gutter_w = gutter
	v.half_w = half
	sign_w: f32 = 14
	code_x := body.x + gutter + sign_w
	v.code_x = code_x
	v.mw = mw
	code_w := (split ? half : body.w) - gutter - sign_w - 8
	max_h := max(0, f32(v.max_cols) * mw - code_w + 24)
	v.hscroll = clamp(v.hscroll, 0, max_h)
	hover_row := -1
	if !blocked && rect_contains(body, mx, my) {
		hover_row = diff_first_visible_row(v.row_y[:], scroll_shown(&v.scroll) + (my - body.y))
	}
	v.plus_r = {}
	v.plus_row = -1
	v.edit_ok_r, v.edit_cancel_r, v.edit_in_r = {}, {}, {}

	i := first_vis
	bottom := scroll_shown(&v.scroll) + body.h
	for ; i < len(v.rows) && v.row_y[i] < bottom; i += 1 {
		row := v.rows[i]
		y := body.y + v.row_y[i] - scroll_shown(&v.scroll)
		rh := row.h
		r := Rect{body.x, y, body.w, rh}
		f := &p.files[row.file]
		switch row.kind {
		case .File:
			anim |= dv_draw_file_header(dl, th, v, row.file, f, r, mx, my, blocked)
		case .Spacer:
		case .Note:
			if p.pictures != nil && diff_picture_file(f) {
				diff_picture_draw(dl, th, p, row.file, r)
				continue
			}
			msg := "No textual changes"
			if f.binary do msg = "Binary file not shown"
			if f.too_large do msg = "File too large to show"
			draw_text_ellipsized(dl, msg, body.x + gutter + sign_w, r, body.w - gutter, 12.0, th.text_muted)
		case .Hunk:
			draw_rect(dl, r, th.hover_fill)
			h := &p.hunks[row.a]
			act_left := r.x + r.w - 10
			if v.multi == nil && v.scope == .Uncommitted && g_dga.status.loaded && g_dga.status.is_repo && g_dga.busy_op == .None {
				act_left = dv_draw_hunk_actions(dl, th, v, row.file, row.a, r, mx, my, blocked)
			}
			lx := body.x + gutter + sign_w
			hdr_txt := dv_hunk_heading(h.header)
			if len(hdr_txt) == 0 do hdr_txt = h.header
			draw_text_ellipsized(dl, hdr_txt, lx, r, max(0, act_left - lx - 10), 11.0, th.text_muted, .Mono)
		case .Gap:
			g := v.gaps[row.a]
			draw_rect(dl, r, th.hover_fill)
			can := f.ctx_first >= 0
			bx := body.x + 8
			cy := y + rh * 0.5
			hov_row := hover_row == i
			if can {
				// ↑ reveals lines above the hunk below; ↓ reveals lines below the hunk above.
				if int(g.k) < f.hunk_count {
					draw_ui_icon(dl, .Arrow_Up, bx + 10, cy, 12, hov_row && mx < bx + 20 ? th.text : th.text_muted)
				}
				if g.k > 0 {
					draw_ui_icon(dl, .Arrow_Down, bx + 30, cy, 12, hov_row && mx >= bx + 20 && mx < bx + 40 ? th.text : th.text_muted)
				}
			}
			act_left := r.x + r.w - 10
			if v.multi == nil && v.scope == .Uncommitted && g_dga.status.loaded && g_dga.status.is_repo && g_dga.busy_op == .None &&
				f.hunk_count > 1 && int(g.k) < f.hunk_count && !f.binary && !f.too_large && f.status == .Modified {
				hunk_idx := i32(f.first_hunk) + g.k
				act_left = dv_draw_hunk_actions(dl, th, v, row.file, hunk_idx, r, mx, my, blocked)
			}
			lb: [64]u8
			lbl := fmt.bprintf(lb[:], "%d unchanged %s", row.b, row.b == 1 ? "line" : "lines")
			lx := body.x + gutter + sign_w
			lwid := draw_text_ellipsized(dl, lbl, lx, r, max(0, act_left - lx - 10), 11.5, hov_row && can && mx >= bx + 40 && mx < act_left ? th.text : th.text_muted, .Regular)
			if len(g.heading) > 0 && act_left > lx + lwid + 24 {
				draw_text_ellipsized(dl, g.heading, lx + lwid + 14, r, max(0, act_left - (lx + lwid + 14) - 10), 11.0, th.text_muted, .Mono)
			}
		case .Line:
			ln := &p.lines[row.a]
			bg, gbg := Color{}, Color{}
			sign := ""
			sign_col := th.text_muted
			word_bg := Color{}
			#partial switch ln.kind {
			case .Add:
				bg, gbg, sign, sign_col, word_bg = dc.add_bg, dc.add_gutter, "+", dc.add_fg, dc.add_word
			case .Del:
				bg, gbg, sign, sign_col, word_bg = dc.del_bg, dc.del_gutter, "-", dc.del_fg, dc.del_word
			}
			if bg[3] > 0 {
				draw_rect(dl, Rect{body.x + gutter, y, body.w - gutter, rh}, bg)
				draw_rect(dl, Rect{body.x, y, gutter, rh}, gbg)
			}
			dv_draw_sel(dl, v, i, dv_line_side(ln), r, ln.text, code_x, code_w, mw, dc.sel_bg)
			dv_draw_num(dl, ln.old_no, body.x + 8 + nw, y, rh, num_w, th.text_muted)
			dv_draw_num(dl, ln.new_no, body.x + 18 + nw * 2, y, rh, num_w, th.text_muted)
			if ln.kind == .No_Newline {
				draw_text_ellipsized(dl, "No newline at end of file", code_x, r, code_w, 11.0, th.text_muted, .Regular)
			} else {
				if len(sign) > 0 do draw_text(dl, sign, body.x + gutter + 2, y + rh * 0.5 + DIFF_CODE_PT * 0.35, DIFF_CODE_PT, sign_col, .Mono)
				if g_df.open do diff_find_draw_line_hits(dl, &g_df, row.a, ln.text, code_x, y, code_w, rh, v.hscroll, mw)
				toks, words := dv_line_spans(p, ln)
				dv_draw_code(dl, th, &dc, ln.text, toks, words, word_bg, code_x, y, code_w, rh, v.hscroll, mw, th.text)
			}
		case .Ctx:
			cl := p.ctx_lines[row.a]
			toks: []Syn_Span
			if cl.tok_n > 0 do toks = p.toks[cl.tok_first:][:cl.tok_n]
			if split {
				for side in 0 ..< 2 {
					hx := body.x + f32(side) * half
					dv_draw_sel(dl, v, i, u8(side), Rect{hx, y, half, rh}, cl.text, hx + gutter + sign_w, half - gutter - sign_w - 8, mw, dc.sel_bg)
					dv_draw_num(dl, side == 0 ? row.c : row.b, hx + 8 + nw, y, rh, num_w, th.text_muted)
					dv_draw_code(dl, th, &dc, cl.text, toks, nil, {}, hx + gutter + sign_w, y, half - gutter - sign_w - 8, rh, v.hscroll, mw, th.text)
				}
				draw_rect(dl, Rect{body.x + half, y, 1, rh}, th.border)
			} else {
				dv_draw_sel(dl, v, i, DIFF_SIDE_NEW, r, cl.text, code_x, code_w, mw, dc.sel_bg)
				dv_draw_num(dl, row.c, body.x + 8 + nw, y, rh, num_w, th.text_muted)
				dv_draw_num(dl, row.b, body.x + 18 + nw * 2, y, rh, num_w, th.text_muted)
				dv_draw_code(dl, th, &dc, cl.text, toks, nil, {}, code_x, y, code_w, rh, v.hscroll, mw, th.text)
			}
		case .Split:
			for side in 0 ..< 2 {
				li := side == 0 ? row.a : row.b
				hx := body.x + f32(side) * half
				hr := Rect{hx, y, half, rh}
				if li < 0 {
					// Empty side: a quiet hatch-free fill.
					draw_rect(dl, hr, th.hover_fill)
					continue
				}
				ln := &p.lines[li]
				bg, gbg, word_bg := Color{}, Color{}, Color{}
				sign := ""
				sign_col := th.text_muted
				#partial switch ln.kind {
				case .Add:
					bg, gbg, sign, sign_col, word_bg = dc.add_bg, dc.add_gutter, "+", dc.add_fg, dc.add_word
				case .Del:
					bg, gbg, sign, sign_col, word_bg = dc.del_bg, dc.del_gutter, "-", dc.del_fg, dc.del_word
				}
				if bg[3] > 0 {
					draw_rect(dl, Rect{hx + gutter, y, half - gutter, rh}, bg)
					draw_rect(dl, Rect{hx, y, gutter, rh}, gbg)
				}
				dv_draw_sel(dl, v, i, u8(side), hr, ln.text, hx + gutter + sign_w, half - gutter - sign_w - 8, mw, dc.sel_bg)
				dv_draw_num(dl, side == 0 ? ln.old_no : ln.new_no, hx + 8 + nw, y, rh, num_w, th.text_muted)
				if len(sign) > 0 do draw_text(dl, sign, hx + gutter + 2, y + rh * 0.5 + DIFF_CODE_PT * 0.35, DIFF_CODE_PT, sign_col, .Mono)
				if g_df.open do diff_find_draw_line_hits(dl, &g_df, li, ln.text, hx + gutter + sign_w, y, half - gutter - sign_w - 8, rh, v.hscroll, mw)
				toks, words := dv_line_spans(p, ln)
				dv_draw_code(dl, th, &dc, ln.text, toks, words, word_bg, hx + gutter + sign_w, y, half - gutter - sign_w - 8, rh, v.hscroll, mw, th.text)
			}
			draw_rect(dl, Rect{body.x + half, y, 1, rh}, th.border)
		case .Comment:
			c := &g_diff_comments.comments[row.a]
			cw := min(body.w - gutter - 24, 680)
			cr := Rect{body.x + gutter + 8, y + 6, cw, rh - 12}
			draw_rect(dl, cr, th.dark ? th.surfaces[2] : th.surfaces[1], 10, th.border, 1)
			hb: [96]u8
			loc := c.line_start == c.line_end ? fmt.bprintf(hb[:], "Line %d", c.line_start) : fmt.bprintf(hb[:], "Lines %d-%d", c.line_start, c.line_end)
			draw_text_ellipsized(dl, loc, cr.x + 12, Rect{cr.x, cr.y + 4, cr.w, 18}, cr.w - 80, 11.0, th.text_muted, .Regular)
			if c.sent do draw_text_right(dl, "Added to prompt", Rect{cr.x, cr.y + 4, cr.w - 30, 18}, 4, 11.0, th.text_muted, .Regular)
			xr := Rect{cr.x + cr.w - 26, cr.y + 4, 20, 20}
			xh := !blocked && rect_contains(xr, mx, my)
			if xh do draw_rect(dl, xr, th.hover_fill, 6)
			draw_close_icon(dl, xr.x + 10, xr.y + 10, xh ? th.text : th.text_muted)
			draw_text_wrapped(dl, c.text, cr.x + 12, cr.y + 26, cr.w - 28, 12.5, 18.0, th.text, .Regular)
		case .PR_Thread:
			anim |= pr_review_draw_row(dl, th, app, v, int(row.a), r, gutter, mx, my, focused, blocked, out_ime_rect)
		case .Editor:
			cw := min(body.w - gutter - 24, 680)
			cr := Rect{body.x + gutter + 8, y + 6, cw, rh - 12}
			draw_rect(dl, cr, th.dark ? th.surfaces[2] : th.surfaces[1], 10, th.border_strong, 1)
			in_r := Rect{cr.x + 10, cr.y + 8, cr.w - 20, cr.h - 50}
			v.edit_in_r = in_r
			prev_f, prev_r := g_edit.hit_field, g_edit.hit_r
			draw_ff_multiline_input(dl, in_r, &v.edit_field, "Leave a comment", focused && !blocked, th, focused ? out_ime_rect : nil)
			g_edit.hit_field, g_edit.hit_r = prev_f, prev_r // keep the composer's pointer target
			ok_w := measure_text("Comment", 12.0, .Regular) + 24
			v.edit_ok_r = Rect{cr.x + cr.w - 10 - ok_w, cr.y + cr.h - 36, ok_w, 26}
			ca_w := measure_text("Cancel", 12.0, .Regular) + 24
			v.edit_cancel_r = Rect{v.edit_ok_r.x - 6 - ca_w, v.edit_ok_r.y, ca_w, 26}
			has_txt := len(strings.trim_space(field_str(&v.edit_field))) > 0
			oh := !blocked && rect_contains(v.edit_ok_r, mx, my)
			if has_txt && skin_draw_button(dl, v.edit_ok_r, 13, th, .Primary, oh, false, -1.0) {
				draw_text_center(dl, "Comment", v.edit_ok_r, 12.0, skin_primary_btn_fg(th), .Regular)
			} else if !has_txt && skin_draw_button(dl, v.edit_ok_r, 13, th, .Secondary, false, false, -1.0) {
				draw_text_center(dl, "Comment", v.edit_ok_r, 12.0, th.text_muted, .Regular)
			} else {
				draw_rect(dl, v.edit_ok_r, has_txt ? th.primary_bg : th.hover_fill, 13)
				draw_text_center(dl, "Comment", v.edit_ok_r, 12.0, has_txt ? th.primary_fg : th.text_muted, .Regular)
			}
			ch := !blocked && rect_contains(v.edit_cancel_r, mx, my)
			csk := skin_draw_button(dl, v.edit_cancel_r, 13, th, .Secondary, ch, false, -1.0)
			if !csk && ch do draw_rect(dl, v.edit_cancel_r, th.hover_fill, 13)
			draw_text_center(dl, "Cancel", v.edit_cancel_r, 12.0, (csk || ch) ? th.text : th.text_secondary, .Regular)
		}
		// Where the last key landed: near the end of a diff that row can't reach the top.
		if v.nav.mark && i == v.nav.row && diff_nav_live(v) do draw_rect(dl, Rect{r.x, r.y, 2, r.h - 1}, th.text_secondary)
	}
	// The "+" comment affordance follows the pointer: on the hovered line, or on the selection's last
	// row while the pointer is over the selection (or off the lines).
	if !v.editing && !v.sel.dragging {
		pr := -1
		pr_sel := false
		hover_side := u8(split && mx > body.x + half ? DIFF_SIDE_NEW : DIFF_SIDE_OLD)
		if hover_row >= 0 && hover_row < len(v.rows) {
			k := v.rows[hover_row].kind
			if k == .Line || k == .Ctx || k == .Split {
				_, _, in_sel := diff_view_sel_cols(v, hover_row, hover_side)
				if v.sel.active && in_sel {
					pr, pr_sel = v.sel.row_hi, true
				} else {
					pr = hover_row
				}
			}
		}
		if pr < 0 && v.sel.active do pr, pr_sel = v.sel.row_hi, true
		if pr >= 0 && pr < len(v.rows) {
			py := body.y + v.row_y[pr] - scroll_shown(&v.scroll)
			px := body.x + gutter + 7
			if split && (pr_sel ? v.sel.side == DIFF_SIDE_NEW : hover_side == DIFF_SIDE_NEW) do px += half
			v.plus_r = Rect{px - 9, py + 1, 18, 18}
			v.plus_row = pr
			v.plus_sel = pr_sel
			ph := !blocked && rect_contains(v.plus_r, mx, my)
			draw_rect(dl, v.plus_r, ph ? th.primary_bg : Color{dc.sel_bg[0], dc.sel_bg[1], dc.sel_bg[2], 0.9}, 5)
			draw_plus_icon(dl, v.plus_r.x + 9, v.plus_r.y + 9, ph ? th.primary_fg : th.text, 4.0)
			many := pr_sel && v.sel.row_hi > v.sel.row_lo
			tip_hov(ph, v.plus_r, tip_tr(many ? .Tip_Comment_Lines : .Tip_Comment_Line))
		}
	}
	// Sticky header for the file under the top edge.
	if len(v.rows) > 0 && v.rows[first_vis].kind != .File {
		fi := v.rows[first_vis].file
		hr := Rect{body.x, body.y, body.w, DIFF_ROW_FILE_H}
		// Push it up as the next file's header arrives.
		if nf := int(fi) + 1; nf < len(v.file_row) {
			next_y := body.y + v.row_y[v.file_row[nf]] - scroll_shown(&v.scroll)
			if next_y < hr.y + hr.h do hr.y = next_y - hr.h
		}
		anim |= dv_draw_file_header(dl, th, v, fi, &p.files[fi], hr, mx, my, blocked)
	}
	dl.clip = bold
	if p.truncated {
		draw_text_right(dl, "Diff cut off at 16 MB", Rect{body.x, body.y + body.h - 22, body.w, 20}, 24, 11.0, th.text_muted)
	}
	if g_df.open do diff_find_draw_bar(dl, th, app, &g_df, body, mx, my, focused, blocked, out_ime_rect)
	diff_anchor_frame(v)
	anim |= draw_overlay_scrollbar(dl, body, &v.scroll, mx, my, th, dt)
	if v.multi != nil {
		if git_h > 0 do anim |= changes_draw_bar(dl,th,v,git_r,mx,my,focused,blocked,out_ime_rect)
	} else if git_h > 0 do anim |= diff_git_draw_bar(dl, th, app, git_r, diff_view_tid(), mx, my, focused, blocked, out_ime_rect)
	else do g_dga.bar_r = {}
	return anim
}

@(private = "file")
dv_record_stage_hit :: proc(v: ^Diff_View, r: Rect, action: Diff_Stage_Action, file, hunk: i32) {
	if v.stage_hit_count >= len(v.stage_hits) do return
	v.stage_hits[v.stage_hit_count] = Diff_Stage_Hit{r = r, action = action, file = file, hunk = hunk}
	v.stage_hit_count += 1
}

@(private = "file")
dv_draw_stage_btn :: proc(dl: ^Draw_List, th: ^Theme, v: ^Diff_View, right_x, row_y, row_h: f32, label: string, action: Diff_Stage_Action, file, hunk: i32, destructive, filled: bool, mx, my: f32, blocked: bool) -> f32 {
	bh := f32(20)
	bw := measure_text(label, 11.0, .Regular) + 14
	br := Rect{right_x - bw, row_y + (row_h - bh) * 0.5, bw, bh}
	dv_record_stage_hit(v, br, action, file, hunk)
	hov := !blocked && rect_contains(br, mx, my)
	red := skin_danger()
	if filled && destructive {
		bg := Color{red[0], red[1], red[2], hov ? (th.dark ? 0.28 : 0.20) : (th.dark ? 0.20 : 0.14)}
		bdr := Color{red[0], red[1], red[2], 0.45}
		skin_btn := skin_draw_button(dl, br, br.h * 0.5, th, .Primary, hov, false, -1.0)
		if !skin_btn {
			draw_rect(dl, br, bg, 6, bdr, 1.0)
		}
		draw_text_center(dl, label, br, 11.0, skin_btn ? skin_primary_btn_fg(th) : red, .Regular)
	} else {
		skin_btn := skin_draw_button(dl, br, br.h * 0.5, th, .Secondary, hov, false, -1.0)
		if !skin_btn {
			if hov {
				bg := destructive ? Color{red[0], red[1], red[2], th.dark ? 0.16 : 0.10} : th.active_fill
				draw_rect(dl, br, bg, 6)
			} else {
				draw_rect(dl, br, Color{}, 6, th.border, 1.0)
			}
		}
		fg := destructive ? (hov ? red : th.text_muted) : (skin_btn ? th.text : (hov ? th.text : th.text_secondary))
		draw_text_center(dl, label, br, 11.0, fg, .Regular)
	}
	return br.x - 6
}

@(private = "file")
dv_draw_hunk_actions :: proc(dl: ^Draw_List, th: ^Theme, v: ^Diff_View, fi, hunk_idx: i32, r: Rect, mx, my: f32, blocked: bool) -> f32 {
	rx := r.x + r.w - 10
	confirming := v.confirm_kind == .Hunk && v.confirm_file == fi && v.confirm_hunk == hunk_idx
	if confirming {
		rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Cancel", .Cancel_Discard, fi, hunk_idx, false, false, mx, my, blocked)
		rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Confirm discard", .Confirm_Discard_Hunk, fi, hunk_idx, true, true, mx, my, blocked)
		return rx
	}
	if v.filter == .Staged do return dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Unstage hunk", .Unstage_Hunk, fi, hunk_idx, false, false, mx, my, blocked)
	rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Discard", .Discard_Hunk, fi, hunk_idx, true, false, mx, my, blocked)
	rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Stage hunk", .Stage_Hunk, fi, hunk_idx, false, false, mx, my, blocked)
	return rx
}

@(private = "file")
dv_draw_file_header :: proc(dl: ^Draw_List, th: ^Theme, v: ^Diff_View, fi: i32, f: ^Diff_File, r: Rect, mx, my: f32, blocked: bool) -> bool {
	// Opaque: the sticky copy sits over scrolled code.
	bg := th.dark ? th.surfaces[2] : th.surfaces[1]
	bg[3] = 1
	draw_rect(dl, r, bg)
	draw_rect(dl, Rect{r.x, r.y + r.h - 1, r.w, 1}, th.border)
	path := diff_file_display_path(f)
	collapsed := v.collapsed[dv_key(v, path)]
	hov := !blocked && rect_contains(r, mx, my)
	if collapsed {
		draw_ui_icon(dl, .Chevron_Right, r.x + 16, r.y + r.h * 0.5, 12, hov ? th.text : th.text_muted)
	} else {
		draw_chevron_down(dl, r.x + 16, r.y + r.h * 0.5, hov ? th.text : th.text_muted, false)
	}
	disp := path
	pb: [1024]u8
	if f.status == .Renamed do disp = fmt.bprintf(pb[:], "%s → %s", f.old_path, f.new_path)
	if v.multi != nil && f.status == .Renamed do disp = fmt.tprintf("%s → %s",f.old_path,f.new_path)
	rx := r.x + r.w - 14
	if !diff_picture_file(f) {
		ab, db: [24]u8
		dstr := fmt.bprintf(db[:], "-%d", f.deletions)
		astr := fmt.bprintf(ab[:], "+%d", f.additions)
		dw := measure_text(dstr, 11.0, .Mono)
		aw := measure_text(astr, 11.0, .Mono)
		draw_text_right(dl, dstr, r, 14, 11.0, skin_danger(), .Mono)
		draw_text_right(dl, astr, r, 20 + dw, 11.0, th.status_active, .Mono)
		rx -= 14 + dw + aw
	}
	// Per-file Stage / Unstage / Discard actions (Uncommitted scope only).
	can_stage := dv_can_stage(v, f, r.w)
	fst := can_stage ? diff_git_file_stage(path) : Diff_File_Stage.None
	if can_stage {
		confirming := v.confirm_kind == .File && v.confirm_file == fi
		if confirming {
			rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Cancel", .Cancel_Discard, fi, -1, false, false, mx, my, blocked)
			rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Confirm discard", .Confirm_Discard_File, fi, -1, true, true, mx, my, blocked)
		} else if v.filter == .Staged {
			rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Unstage", .Unstage_File, fi, -1, false, false, mx, my, blocked)
		} else {
			rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Discard", .Discard_File, fi, -1, true, false, mx, my, blocked)
			switch v.filter == .Unstaged ? Diff_File_Stage.Unstaged : fst {
			case .Staged:
				rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Unstage", .Unstage_File, fi, -1, false, false, mx, my, blocked)
			case .Partial:
				rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Unstage", .Unstage_File, fi, -1, false, false, mx, my, blocked)
				rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Stage", .Stage_File, fi, -1, false, false, mx, my, blocked)
			case .Unstaged, .Untracked, .None:
				rx = dv_draw_stage_btn(dl, th, v, rx, r.y, r.h, "Stage", .Stage_File, fi, -1, false, false, mx, my, blocked)
			}
		}
		if !confirming && int(fi) == diff_nav_file(v) { // the button S presses
			unstage := dv_key_unstages(v, fst)
			for h in v.stage_hits[:v.stage_hit_count] {
				if h.file != fi || h.action != (unstage ? Diff_Stage_Action.Unstage_File : .Stage_File) do continue
				tip(h.r, tip_tr(unstage ? .Tip_Diff_Unstage_File : .Tip_Diff_Stage_File), "S", 0, blocked)
			}
		}
		// Quiet status indicator only when staged or partially staged (the Staged filter says the first).
		if (fst == .Staged && v.filter == .All) || fst == .Partial {
			slbl := fst == .Staged ? "Staged" : "Partial"
			sw := measure_text(slbl, 11.0, .Regular) + 12
			sr := Rect{rx - sw, r.y + (r.h - 20) * 0.5, sw, 20}
			if fst == .Staged {
				green := th.status_active
				draw_rect(dl, sr, Color{green[0], green[1], green[2], th.dark ? 0.16 : 0.12}, 10)
				draw_text_center(dl, slbl, sr, 11.0, green, .Regular)
			} else {
				draw_rect(dl, sr, th.hover_fill, 10)
				draw_text_center(dl, slbl, sr, 11.0, th.text_secondary, .Regular)
			}
			rx = sr.x - 6
		}
	}

	tag := ""
	switch f.status {
	case .Added:    tag = "Added"
	case .Deleted:  tag = "Deleted"
	case .Renamed:  tag = "Renamed"
	case .Modified:
	}
	if len(tag) > 0 {
		tw := measure_text(tag, 11.0, .Regular) + 12
		tr := Rect{rx - tw, r.y + (r.h - 20) * 0.5, tw, 20}
		draw_rect(dl, tr, th.hover_fill, 10)
		draw_text_center(dl, tag, tr, 11.0, th.text_secondary, .Regular)
		rx = tr.x - 6
	}
	// Copy path: beside the name while the header is hovered; a check for a moment after a click.
	avail := max(0, rx - (r.x + 30) - 8 - 26)
	if v.multi != nil && measure_text(disp,12,.Mono) > avail {
		tip_hov(hov,r,disp)
		first, last := strings.index_byte(path,'/'), strings.last_index_byte(path,'/')
		if first > 0 && last > first do disp = fmt.tprintf("%s/…/%s",path[:first],path[last+1:])
	}
	tw := draw_text_ellipsized(dl, disp, r.x + 30, r, avail, 12.0, th.text, .Mono)
	copied := v.copied_t > 0 && v.copied_file == fi
	if hov || copied {
		cr := Rect{r.x + 30 + tw + 4, r.y + (r.h - 22) * 0.5, 22, 22}
		dv_record_stage_hit(v, cr, .Copy_Path, fi, -1)
		ch := !blocked && rect_contains(cr, mx, my)
		if ch do draw_rect(dl, cr, th.hover_fill, 6)
		if copied {
			draw_ui_icon(dl, .Check, cr.x + 11, cr.y + 11, 13.5, th.text_secondary)
		} else {
			draw_copy_icon(dl, cr.x + 11, cr.y + 11, ch ? th.text : th.text_muted)
			tip_hov(ch, cr, tip_tr(.Tip_Copy_Path))
		}
	}
	return copied
}

// ── Input ───────────────────────────────────────────────────────────────────

// Row and side under a point in the body (side by half in split, by line kind in unified).
@(private = "file")
dv_hit_line :: proc(v: ^Diff_View, x, y: f32) -> (row: int, side: u8, no: i32, ok: bool) {
	if v.res == nil || len(v.rows) == 0 do return
	ri := diff_first_visible_row(v.row_y[:], scroll_shown(&v.scroll) + (y - v.body_r.y))
	if ri < 0 || ri >= len(v.rows) do return
	r := v.rows[ri]
	o, n := dv_row_nos(v, r)
	switch r.kind {
	case .Line:
		ln := &v.res.patch.lines[r.a]
		if ln.kind == .No_Newline do return
		side = dv_line_side(ln)
	case .Ctx:
		side = DIFF_SIDE_NEW
		if v.layout == .Split && x < v.body_r.x + v.half_w do side = DIFF_SIDE_OLD
	case .Split:
		side = x < v.body_r.x + v.half_w ? DIFF_SIDE_OLD : DIFF_SIDE_NEW
		if side == DIFF_SIDE_OLD && r.a < 0 do return
		if side == DIFF_SIDE_NEW && r.b < 0 do return
	case .File, .Gap, .Hunk, .Note, .Comment, .PR_Thread, .Editor, .Spacer:
		return
	}
	no = side == DIFF_SIDE_OLD ? o : n
	if no <= 0 do return
	return ri, side, no, true
}

// Where column 0 of `side` sits, before horizontal scroll.
@(private = "file")
dv_code_left :: proc(v: ^Diff_View, side: u8) -> f32 {
	return v.code_x + (v.layout == .Split && side == DIFF_SIDE_NEW ? v.half_w : 0)
}

// The text column under x on row `ri`, clamped to the line.
@(private = "file")
dv_hit_col :: proc(v: ^Diff_View, ri: int, side: u8, x: f32) -> int {
	text, _, ok := dv_row_text(v, v.rows[ri], side)
	if !ok || v.mw <= 0 do return 0
	col := int(math.floor((x - dv_code_left(v, side) + v.hscroll) / v.mw + 0.5))
	return clamp(col, 0, dv_col_of(text, len(text)))
}

@(private = "file")
dv_jump_to_file :: proc(v: ^Diff_View, fi: int) {
	if fi < 0 || fi >= len(v.file_row) do return
	diff_nav_to(v, v.file_row[fi], false)
}

@(private = "file")
dv_can_stage :: proc(v: ^Diff_View, f: ^Diff_File, w: f32) -> bool {
	return v.multi == nil && v.scope == .Uncommitted && g_dga.status.loaded && g_dga.status.is_repo && !f.too_large && g_dga.busy_op == .None && w >= 360
}

@(private = "file")
dv_key_unstages :: proc(v: ^Diff_View, st: Diff_File_Stage) -> bool {
	return v.filter == .Staged || (v.filter == .All && st == .Staged)
}

// S: stages the current file, or unstages it when all of it is staged.
@(private = "file")
dv_stage_current_file :: proc(v: ^Diff_View) {
	if v.res == nil || len(v.rows) == 0 do return
	f := &v.res.patch.files[diff_nav_file(v)]
	if !dv_can_stage(v, f, v.body_r.w) do return
	v.confirm_kind = .None
	path := diff_file_display_path(f)
	if dv_key_unstages(v, diff_git_file_stage(path)) {
		diff_git_unstage_file(diff_view_cwd(), diff_view_tid(), path)
	} else {
		diff_git_stage_file(diff_view_cwd(), diff_view_tid(), path)
	}
}

DV_FILTER_LABELS := [Diff_Filter]string{.All = "All", .Staged = "Staged", .Unstaged = "Unstaged"}

@(private = "file")
dv_filter_width :: proc() -> f32 {
	w: f32 = 6
	for l in DV_FILTER_LABELS do w += measure_text(l, 12.0, .Regular) + 16
	return w
}

// All / Staged / Unstaged, at `x` in the bar `band`.
@(private = "file")
dv_draw_filter :: proc(dl: ^Draw_List, th: ^Theme, v: ^Diff_View, x: f32, band: Rect, mx, my: f32, blocked: bool) {
	seg := Rect{x, band.y + (band.h - 26) * 0.5, dv_filter_width(), 26}
	draw_rect(dl, seg, th.hover_fill, 13, th.border, 1.0)
	sx := seg.x + 3
	for l, f in DV_FILTER_LABELS {
		r := Rect{sx, seg.y + 3, measure_text(l, 12.0, .Regular) + 16, seg.h - 6}
		v.filter_r[int(f)] = r
		on := f == v.filter
		hov := !blocked && rect_contains(r, mx, my)
		if on do draw_rect(dl, r, th.dark ? th.surfaces[3] : th.surfaces[1], r.h * 0.5, th.border, 0.5)
		draw_text_center(dl, l, r, 12.0, on || hov ? th.text : th.text_secondary, .Regular)
		sx += r.w
	}
}

// Routes one event to the Changes pane when it is visible and owns it. Returns true if consumed.
diff_view_event :: proc(app: ^App_State, ev: Event) -> (consumed: bool) {
	defer if consumed {
		#partial switch ev.kind {
		case .Mouse_Down:
			app.mouse_x, app.mouse_y = ev.x, ev.y
			app.mouse_down = true
		case .Mouse_Move:
			app.mouse_x, app.mouse_y = ev.x, ev.y
		case .Mouse_Up:
			app.mouse_x, app.mouse_y = ev.x, ev.y
			app.mouse_down = false
		}
	}
	v := &g_dv
	if app.beh.overlay_count > 0 do return false
	di := diff_agent_idx(app)
	if di < 0 || !is_agent_visible(app, di) || !v.drawn do return false
	focused := app.active_agent == di
	in_pane := rect_contains(v.pane_r, ev.x, ev.y)

	if ev.kind == .Mouse_Down {
		if rect_contains(v.list_tog_r, ev.x, ev.y) {
			if !focused do diff_view_focus(app, di)
			diff_view_toggle_list(v)
			return true
		}
		for r, i in v.mode_r {
			if rect_contains(r, ev.x, ev.y) {
				if !focused do diff_view_focus(app, di)
				diff_view_set_mode(app, Diff_Mode(i))
				return true
			}
		}
	}
	if v.mode == .Files {
		if ev.kind == .Mouse_Down && in_pane && !focused {
			diff_view_focus(app, di)
			focused = true
		}
		if fv_event(app, ev, focused) do return true
		return ev.kind == .Mouse_Down && in_pane
	}

	// A result that landed since the last frame: never read the old rows against it.
	if v.dirty && v.res != nil && v.built_w > 0 do diff_view_build_rows(v, v.built_w)

	#partial switch ev.kind {
	case .Scroll:
		if !in_pane do return false
		if v.scope == .Commits && g_dc.list_r.w > 0 && rect_contains(g_dc.list_r, ev.x, ev.y) {
			scroll_area_wheel(&g_dc.scroll, ev.dy, g_dc.list_r.h, ev.phase)
		} else if rect_contains(v.list_r, ev.x, ev.y) {
			scroll_area_wheel(&v.list, ev.dy, v.list_r.h, ev.phase)
		} else {
			scroll_area_wheel(&v.scroll, ev.dy, v.body_r.h, ev.phase)
			if abs(ev.dx) > 0.01 do v.hscroll = max(0, v.hscroll - ev.dx)
		}
		return true

	case .Mouse_Down:
		// Header scope switch (the header strip sits above pane_r).
		for r, i in v.tab_r {
			if rect_contains(r, ev.x, ev.y) {
				if !focused do diff_view_focus(app, di)
				diff_view_set_scope(Diff_Scope(i))
				return true
			}
		}
		if !in_pane do return false
		if !focused {
			diff_view_focus(app, di)
		}
		if v.multi != nil && changes_bar_click(app,v,ev.x,ev.y) do return true
		if diff_git_mouse_down(diff_view_cwd(), diff_view_tid(), ev.x, ev.y) {
			g_df.focused = false
			return true
		}
		if diff_find_mouse_down(&g_df, v, ev.x, ev.y) do return true
		if scroll_area_pointer_down(&v.scroll, v.body_r, ev.x, ev.y) do return true
		if v.list_r.w > 0 && scroll_area_pointer_down(&v.list, v.list_r, ev.x, ev.y) do return true
		if v.scope == .Commits && g_dc.list_r.w > 0 && scroll_area_pointer_down(&g_dc.scroll, g_dc.list_r, ev.x, ev.y) do return true
		if rect_contains(v.refresh_r, ev.x, ev.y) {
			if v.scope == .Commits {
				diff_commits_request(diff_view_cwd())
			} else {
				diff_view_refresh()
			}
			diff_git_status_request(diff_view_cwd())
			if v.multi == nil do pr_review_refresh(diff_view_cwd(), diff_view_tid())
			return true
		}
		if v.find_btn_r.w > 0 && rect_contains(v.find_btn_r, ev.x, ev.y) {
			if g_df.open do diff_find_close(&g_df)
			else do diff_find_open(&g_df, v)
			return true
		}
		for r, i in v.filter_r {
			if rect_contains(r, ev.x, ev.y) {
				diff_view_set_filter(Diff_Filter(i))
				return true
			}
		}
		for r, i in v.layout_r {
			if rect_contains(r, ev.x, ev.y) {
				if Diff_Layout(i) != v.layout {
					v.layout = Diff_Layout(i)
					v.dirty = true
				}
				return true
			}
		}
		if v.send_r.w > 0 && rect_contains(v.send_r, ev.x, ev.y) {
			dv_send_comments(app, v)
			return true
		}
		if v.multi == nil && g_pr_rev.toggle_r.w > 0 && rect_contains(g_pr_rev.toggle_r, ev.x, ev.y) {
			return pr_review_mouse_down(app, v, ev.x, ev.y)
		}
		if v.scope == .Commits {
			if diff_commits_click_list(ev.x, ev.y) do return true
			if diff_commits_click_narrow_bar(ev.x, ev.y) do return true
		}
		if m := v.multi; m != nil {
			m.tree_focus = v.list_r.w > 0 && rect_contains(v.list_r,ev.x,ev.y)
			if m.tree_focus {
				g_df.focused = false
				i := int((ev.y - v.list_r.y + scroll_shown(&v.list))/FV_ROW_H)
				changes_activate(app,v,i,int(ev.key) >= 2)
				return true
			}
		}
		if v.res == nil do return true
		g_df.focused = false
		if v.list_r.w > 0 && rect_contains(v.list_r, ev.x, ev.y) {
			dv_ctree_refresh(v)
			i := int((ev.y - v.list_r.y + scroll_shown(&v.list)) / FV_ROW_H)
			if i >= 0 && i < len(v.crows) {
				n := &v.ctree.nodes[v.crows[i].node]
				if n.entry < 0 {
					path_keys_toggle(&v.ccollapsed, dv_key(v, n.path))
					v.crows_dirty = true
				} else if int(ev.key) >= 2 {
					// Double-click: open the file itself.
					dv_open_in_files(app, diff_file_display_path(&v.res.patch.files[n.entry]), 0)
				} else {
					dv_jump_to_file(v, int(n.entry))
				}
			}
			return true
		}
		if !rect_contains(v.body_r, ev.x, ev.y) do return true
		// Check per-file & per-hunk Stage / Unstage / Discard buttons first (reverse order so sticky header wins).
		for hi := v.stage_hit_count - 1; hi >= 0; hi -= 1 {
			hit := v.stage_hits[hi]
			if !rect_contains(hit.r, ev.x, ev.y) do continue
			if v.multi != nil && hit.action != .Copy_Path do return true
			p := &v.res.patch
			if hit.file < 0 || int(hit.file) >= len(p.files) do return true
			path := diff_file_display_path(&p.files[hit.file])
			switch hit.action {
			case .Stage_File:
				v.confirm_kind = .None
				diff_git_stage_file(diff_view_cwd(), diff_view_tid(), path)
			case .Unstage_File:
				v.confirm_kind = .None
				diff_git_unstage_file(diff_view_cwd(), diff_view_tid(), path)
			case .Discard_File:
				v.confirm_kind = .File
				v.confirm_file = hit.file
				v.confirm_hunk = -1
			case .Confirm_Discard_File:
				v.confirm_kind = .None
				diff_git_discard_file(diff_view_cwd(), diff_view_tid(), path, keep_staged = v.filter == .Unstaged)
			case .Stage_Hunk:
				v.confirm_kind = .None
				diff_git_stage_hunk(diff_view_cwd(), diff_view_tid(), p, int(hit.file), int(hit.hunk))
			case .Unstage_Hunk:
				v.confirm_kind = .None
				diff_git_unstage_hunk(diff_view_cwd(), diff_view_tid(), p, int(hit.file), int(hit.hunk))
			case .Discard_Hunk:
				v.confirm_kind = .Hunk
				v.confirm_file = hit.file
				v.confirm_hunk = hit.hunk
			case .Confirm_Discard_Hunk:
				v.confirm_kind = .None
				diff_git_discard_hunk(diff_view_cwd(), diff_view_tid(), p, int(hit.file), int(hit.hunk), unstaged = v.filter == .Unstaged)
			case .Cancel_Discard:
				v.confirm_kind = .None
			case .Copy_Path:
				diri_os_clipboard_set(raw_data(path), i32(len(path)))
				v.copied_file, v.copied_t = hit.file, 1.4
			}
			return true
		}
		v.confirm_kind = .None
		if v.multi == nil && pr_review_mouse_down(app, v, ev.x, ev.y) do return true
		if v.editing {
			if rect_contains(v.edit_ok_r, ev.x, ev.y) {
				dv_commit_comment(v)
				return true
			}
			if rect_contains(v.edit_cancel_r, ev.x, ev.y) {
				dv_cancel_comment(v)
				return true
			}
			if rect_contains(v.edit_in_r, ev.x, ev.y) do return true
		}
		if v.plus_r.w > 0 && rect_contains(v.plus_r, ev.x, ev.y) {
			if v.plus_sel && v.sel.active {
				dv_begin_comment(v)
				return true
			}
			// Press on a line's "+": that line, or drag to take in more before letting go.
			row_y := v.body_r.y + v.row_y[v.plus_row] - scroll_shown(&v.scroll) + 2
			if ri, side, no, ok := dv_hit_line(v, ev.x, row_y); ok {
				v.sel = diff_sel_line(v.rows[ri].file, side, no)
				diff_view_sel_rows(v)
				v.sel.dragging = true
				v.plus_drag = true
			}
			return true
		}
		ri := diff_first_visible_row(v.row_y[:], scroll_shown(&v.scroll) + (ev.y - v.body_r.y))
		if ri < 0 || ri >= len(v.rows) do return true
		row := v.rows[ri]
		p := &v.res.patch
		diff_nav_here(v, ri)
		#partial switch row.kind {
		case .File:
			path_keys_toggle(&v.collapsed, dv_key(v, diff_file_display_path(&p.files[row.file])))
			v.dirty = true
			return true
		case .Gap:
			g := v.gaps[row.a]
			f := &p.files[row.file]
			if f.ctx_first < 0 do return true
			key := dv_key(v, diff_file_display_path(f), g.k)
			ex := v.expand[key]
			bx := v.body_r.x + 8
			up := ev.x < bx + 20 && int(g.k) < f.hunk_count
			diff_anchor_hold_gap(v, ri, up)
			switch {
			case up:
				ex[1] += DIFF_EXPAND_STEP
			case ev.x >= bx + 20 && ev.x < bx + 40 && g.k > 0:
				ex[0] += DIFF_EXPAND_STEP
			case:
				ex[0] = g.new_hi - g.new_lo + 1
			}
			path_keys_set(&v.expand, key, ex)
			v.dirty = true
			return true
		case .Comment:
			c := &g_diff_comments.comments[row.a]
			_ = c
			cw := min(v.body_r.w - v.gutter_w - 24, 680)
			xr := Rect{v.body_r.x + v.gutter_w + 8 + cw - 26, v.body_r.y + v.row_y[ri] - scroll_shown(&v.scroll) + 10, 20, 20}
			if rect_contains(xr, ev.x, ev.y) {
				diff_comments_remove(&g_diff_comments, int(row.a))
				v.dirty = true
			}
			return true
		}
		if _, side, no, ok := dv_hit_line(v, ev.x, ev.y); ok && (ev.mods & MOD_CMD) != 0 && side == DIFF_SIDE_NEW {
			dv_open_in_files(app, diff_file_display_path(&p.files[row.file]), no)
			return true
		}
		if hri, side, no, ok := dv_hit_line(v, ev.x, ev.y); ok {
			// In the code: characters (double-click a word, triple-click the line). In the gutter: lines.
			in_code := ev.x >= dv_code_left(v, side) - 4
			col := dv_hit_col(v, hri, side, ev.x)
			if (ev.mods & MOD_SHIFT) != 0 && v.sel.active && v.sel.file == row.file && (v.layout != .Split || v.sel.side == side) {
				v.sel.head, v.sel.head_side, v.sel.head_col = no, side, i32(col)
				v.sel.dragging = true
			} else {
				v.sel = diff_sel_line(row.file, side, no)
				v.sel.text = in_code && int(ev.key) < 3
				v.sel.anchor_col, v.sel.head_col = i32(col), i32(col)
				v.sel.dragging = int(ev.key) < 2
				if in_code && int(ev.key) == 2 {
					text, _, _ := dv_row_text(v, row, side)
					c0, c1 := dv_word_cols(text, col)
					v.sel.anchor_col, v.sel.head_col = i32(c0), i32(c1)
				}
			}
			if v.editing do dv_cancel_comment(v)
			diff_view_sel_rows(v)
		} else {
			v.sel.active = false
		}
		return true

	case .Mouse_Move:
		if v.scroll.dragging {
			_ = scroll_area_pointer_move(&v.scroll, v.body_r, ev.y)
			return true
		}
		if v.list.dragging {
			_ = scroll_area_pointer_move(&v.list, v.list_r, ev.y)
			return true
		}
		if g_dc.scroll.dragging {
			_ = scroll_area_pointer_move(&g_dc.scroll, g_dc.list_r, ev.y)
			return true
		}
		if v.sel.dragging && app.mouse_down {
			y := clamp(ev.y, v.body_r.y + 1, v.body_r.y + v.body_r.h - 1)
			x := v.layout == .Split ? (v.sel.side == DIFF_SIDE_OLD ? v.body_r.x + 4 : v.body_r.x + v.half_w + 4) : ev.x
			if ri, side, no, ok := dv_hit_line(v, x, y); ok && (v.layout != .Split || side == v.sel.side) && v.rows[ri].file == v.sel.file {
				col := i32(v.sel.text ? dv_hit_col(v, ri, side, ev.x) : 0)
				if no != v.sel.head || side != v.sel.head_side || col != v.sel.head_col {
					v.sel.head, v.sel.head_side, v.sel.head_col = no, side, col
					diff_view_sel_rows(v)
				}
			}
			return true
		}
		return false

	case .Mouse_Up:
		was := v.sel.dragging || v.scroll.dragging || v.list.dragging || g_dc.scroll.dragging
		s := &v.sel
		if s.dragging && s.text && s.anchor == s.head && s.side == s.head_side && s.anchor_col == s.head_col {
			s.text = false // a click without a drag picks the line
		}
		s.dragging = false
		if v.plus_drag {
			v.plus_drag = false
			if s.active do dv_begin_comment(v)
		}
		scroll_area_pointer_up(&v.scroll)
		scroll_area_pointer_up(&v.list)
		scroll_area_pointer_up(&g_dc.scroll)
		return was

	case .Key_Down, .Text, .IME_Marked:
		if !focused do return false
		cmd := (ev.mods & MOD_CMD) != 0
		shift := (ev.mods & MOD_SHIFT) != 0
		if v.multi != nil && changes_bar_key(app,v,ev) do return true
		if v.multi == nil && g_dga.mode != .None {
			return diff_git_handle_key(diff_view_cwd(), diff_view_tid(), ev)
		}
		if g_df.open && g_df.focused {
			return diff_find_handle_key(&g_df, v, ev)
		}
		if v.multi == nil && pr_review_has_reply_focus() {
			return pr_review_handle_key(v, ev)
		}
		if v.editing {
			if ev.kind == .Key_Down && ev.key == .Escape {
				dv_cancel_comment(v)
				return true
			}
			if ev.kind == .Key_Down && ev.key == .Enter && !shift && v.edit_field.marked_len == 0 {
				dv_commit_comment(v)
				return true
			}
			if ev.kind == .Key_Down && ev.key == .Enter && shift {
				_ = field_append_text(&v.edit_field, "\n", true)
				return true
			}
			if cmd && ev.kind == .Key_Down {
				#partial switch ev.key {
				case .Left, .Right, .Up, .Down, .Backspace, .Delete, .Home, .End:
					_ = field_handle_event(&v.edit_field, ev)
					return true
				}
				return false // ⌘C/⌘V/⌘A/⌘Z go through edit_dispatch
			}
			_ = field_handle_event(&v.edit_field, ev)
			return true
		}
		if v.multi != nil && !cmd && changes_key(app,v,ev) do return true
		if cmd {
			if ev.kind == .Key_Down && (ev.mods & (MOD_CTRL | MOD_ALT)) == 0 {
				#partial switch ev.key {
				case .F:
					if !shift {
						diff_find_open(&g_df, v)
						return true
					}
				case .G:
					if !g_df.open do diff_find_open(&g_df, v)
					diff_find_go(&g_df, v, shift ? -1 : 1)
					return true
				}
			}
			return false
		}
		if ev.kind == .Key_Down {
			#partial switch ev.key {
			case .Escape:
				if v.confirm_kind != .None {
					v.confirm_kind = .None
				} else if g_df.open {
					diff_find_close(&g_df)
				} else {
					v.sel.active = false
				}
			case .Enter:
				if v.sel.active do dv_begin_comment(v)
			case .Down:
				scroll_area_wheel(&v.scroll, -DIFF_ROW_LINE_H * 3, v.body_r.h)
			case .Up:
				scroll_area_wheel(&v.scroll, DIFF_ROW_LINE_H * 3, v.body_r.h)
			}
		} else if ev.kind == .Text && ev.text_len == 1 {
			switch ev.text[0] {
			case ']': diff_nav_go(v, 1, v.file_row[:])
			case '[': diff_nav_go(v, -1, v.file_row[:])
			case 'j': diff_nav_go(v, 1, v.stops[:])
			case 'k': diff_nav_go(v, -1, v.stops[:])
			case 's':
				if ev.phase & KEY_PHASE_REPEAT == 0 do dv_stage_current_file(v) // held, it would toggle or sweep on
			}
		}
		return true // typing never leaks into the hidden composer
	}
	return false
}

// Switches to Files and opens `rel` (relative to the repository top, as in the diff) at `line`.
// What Files doesn't show opens where it does elsewhere (file_open.odin).
dv_open_in_files :: proc(app: ^App_State, rel: string, line: i32) {
	if m := g_dv.multi; m != nil {
		i := changes_find(m.snap,rel)
		if i < 0 || m.scanning do return
		f := &m.snap.files[i]
		r := &m.snap.roots[f.root]
		id, valid := changes_identity(r.id.top)
		if !valid || id != r.id || f.status == 'D' do return
		if _, ok := changes_versions(r,f); !ok do return
		diff_view_set_mode(app,.Files)
		fv_open(f.project,line)
		return
	}
	if as := file_open_as(rel, line, listed = true); as != .Files {
		root := diff_view_cwd()
		if len(root) > 0 {
			if t, ok := cp_git(root, {"rev-parse", "--show-toplevel"}); ok && len(t) > 0 do root = t
			if fv_open_elsewhere(app, fmt.tprintf("%s/%s", root, rel), as) do return
		}
	}
	r := strings.clone(rel, context.temp_allocator)
	diff_view_set_mode(app, .Files)
	fv_open(r, line, 0)
}

@(private = "file")
diff_view_focus :: proc(app: ^App_State, di: int) {
	if si, pi := find_split_for_agent(app, di); si >= 0 {
		focus_split_pane(app, si, pi)
	} else {
		select_agent(app, di)
	}
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_diff_view_rows_and_selection :: proc(t: ^testing.T) {
	p := diff_parse_patch(DIFF_TEST_PATCH)
	diff_enrich(&p, nil)
	r := Diff_Result{patch = p}
	v: Diff_View
	v.res = &r
	defer {
		delete(v.rows)
		delete(v.row_y)
		delete(v.file_row)
		delete(v.stops)
		delete(v.gaps)
		delete(v.expand)
		delete(v.collapsed)
		delete(v.edit_snip)
		diff_patch_destroy(&r.patch)
	}
	diff_view_build_rows(&v, 800)
	testing.expect_value(t, len(v.file_row), 5)
	testing.expect_value(t, v.total_add, 4)
	testing.expect_value(t, v.total_del, 2)
	testing.expect_value(t, diff_first_visible_row(v.row_y[:], 0), 0)
	testing.expect_value(t, diff_first_visible_row(v.row_y[:], DIFF_ROW_FILE_H + 1), 1)
	testing.expect_value(t, diff_first_visible_row(v.row_y[:], v.row_y[len(v.row_y) - 1] - 1), len(v.rows) - 1)
	// "-two" and "+TWO" are paired; the word ranges cover the changed word.
	a := &r.patch.files[0]
	h := r.patch.hunks[a.first_hunk]
	del := r.patch.lines[h.first_line + 1]
	add := r.patch.lines[h.first_line + 2]
	testing.expect_value(t, del.pair, i32(h.first_line + 2))
	testing.expect_value(t, add.pair, i32(h.first_line + 1))

	// Select new lines 2..4 of src/a.txt and copy them.
	v.sel = diff_sel_line(0, DIFF_SIDE_NEW, 2)
	v.sel.head = 4
	diff_view_sel_rows(&v)
	testing.expect(t, v.sel.active, "selection maps to rows")
	testing.expect_value(t, diff_view_selection_text(&v, false), "TWO\nthree\nfour\n")
	testing.expect_value(t, diff_view_selection_text(&v, true), "+TWO\n three\n+four\n")

	// Unified: a drag from a deleted line down to an added one takes every row between.
	v.sel = diff_sel_line(0, DIFF_SIDE_OLD, 2)
	v.sel.head, v.sel.head_side = 4, DIFF_SIDE_NEW
	diff_view_sel_rows(&v)
	testing.expect_value(t, diff_view_selection_text(&v, true), "-two\n+TWO\n three\n+four\n")
	side, lo, hi := diff_view_sel_range(&v)
	testing.expect_value(t, side, DIFF_SIDE_NEW) // the last row is an addition: the comment sits under it
	testing.expect_value(t, lo, i32(2))
	testing.expect_value(t, hi, i32(4))
	v.sel.head, v.sel.head_side = 1, DIFF_SIDE_NEW // and upwards, ending on the deleted line's side
	v.sel.side, v.sel.anchor = DIFF_SIDE_OLD, 2
	diff_view_sel_rows(&v)
	testing.expect_value(t, diff_view_selection_text(&v, true), " one\n-two\n")
	side, lo, hi = diff_view_sel_range(&v)
	testing.expect_value(t, side, DIFF_SIDE_OLD)
	testing.expect_value(t, lo, i32(1))
	testing.expect_value(t, hi, i32(2))

	// Characters: from column 1 of "one" to column 3 of "three", in either direction; a comment still
	// quotes whole lines.
	v.sel = diff_sel_line(0, DIFF_SIDE_NEW, 1)
	v.sel.text, v.sel.anchor_col, v.sel.head, v.sel.head_col = true, 1, 3, 3
	diff_view_sel_rows(&v)
	testing.expect_value(t, diff_view_selection_text(&v, false), "ne\ntwo\nTWO\nthr")
	testing.expect_value(t, diff_view_selection_text(&v, true), " one\n-two\n+TWO\n three\n")
	v.sel = diff_sel_line(0, DIFF_SIDE_NEW, 3)
	v.sel.text, v.sel.anchor_col, v.sel.head, v.sel.head_col = true, 3, 1, 1
	diff_view_sel_rows(&v)
	testing.expect(t, v.sel.flipped, "head above anchor")
	testing.expect_value(t, diff_view_selection_text(&v, false), "ne\ntwo\nTWO\nthr")
	v.sel = diff_sel_line(0, DIFF_SIDE_NEW, 3)
	v.sel.text, v.sel.anchor_col, v.sel.head_col = true, 3, 1
	diff_view_sel_rows(&v)
	testing.expect_value(t, diff_view_selection_text(&v, false), "hr")

	v.sel = diff_sel_line(0, DIFF_SIDE_NEW, 2)
	v.sel.head = 4
	diff_view_sel_rows(&v)

	// Split layout pairs the deletion with the addition on one row.
	v.layout = .Split
	diff_view_build_rows(&v, 800)
	found := false
	for row in v.rows {
		if row.kind == .Split && row.a == i32(h.first_line + 1) && row.b == i32(h.first_line + 2) do found = true
	}
	testing.expect(t, found, "split row pairs -two with +TWO")
	diff_view_sel_rows(&v)
	testing.expect_value(t, diff_view_selection_text(&v, false), "TWO\nthree\nfour\n")

	// ⌘C / ⌘A route to the pane; while a comment is being written they edit its field.
	testing.expect_value(t, edit_route_surface(Edit_Focus_Facts{is_diff = true}), Edit_Surface.Diff)
	testing.expect_value(t, edit_route_surface(Edit_Focus_Facts{is_diff = true, diff_editing = true}), Edit_Surface.Diff_Comment)

	// Column math: tabs expand to 4, UTF-8 continuation bytes take no column.
	testing.expect_value(t, dv_col_of("\tab", 2), 5)
	testing.expect_value(t, dv_col_of("é!", 3), 2)
	testing.expect_value(t, dv_byte_at_col("\tab", 1), 0) // inside the tab, nearer its start
	testing.expect_value(t, dv_byte_at_col("\tab", 3), 1)
	testing.expect_value(t, dv_byte_at_col("é!", 1), 2)
	testing.expect_value(t, dv_byte_at_col("ab", 9), 2)
	c0, c1 := dv_word_cols("foo.bar_baz(x)", 5)
	testing.expect_value(t, c0, 4)
	testing.expect_value(t, c1, 11)
	c0, c1 = dv_word_cols("foo.bar", 3) // on the dot: the word before it
	testing.expect_value(t, c0, 0)
	testing.expect_value(t, c1, 3)
	c0, c1 = dv_word_cols("a  b", 2) // between spaces: one cell
	testing.expect_value(t, c0, 2)
	testing.expect_value(t, c1, 3)
}
