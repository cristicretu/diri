package diri

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// ⌘Y SESSION HISTORY PALETTE
//
// A modal list in the ⌘K palette's style. Main thread work happens only on change
// (open, typing, roster change, a finished background job); frames only draw the
// visible rows. Transcript rows and full-text hits come from background jobs over
// the search index (~/.diri-odin/search.sqlite).
// ═════════════════════════════════════════════════════════════════════════════

History_State :: struct {
	open:          bool,
	field:         Text_Field,
	serial:        i64,
	sel:           int,
	scroll:        f32,
	hover:         Fluid_Hover,
	scale:         Spring,
	win_w, win_h:  f32,
	home:          string,
	last_mx:       f32,
	last_my:       f32,

	// On-disk sessions (background snapshot)
	tr_arena:       ^virtual.Arena,
	tr_rows:        [dynamic]Hist_Row,
	tr_loaded:      bool,
	load_in_flight: bool,
	load_again:     bool,
	load_db:        Sqlite3,
	job_arena:      ^virtual.Arena,
	job_rows:       [dynamic]Hist_Row,
	job_stats:      Hist_Load_Stats,
	job_ms:         f64,
	load_stats:     Hist_Load_Stats,
	load_ms:        f64,
	seen_ready:     bool,
	scan_was_busy:  bool,

	// Diri rows (rebuilt on open and on roster changes while open)
	diri_arena:     ^virtual.Arena,
	diri_rows:      [dynamic]Hist_Row,
	diri_roster:    u64,
	diri_agents:    int,

	// Merged rows + the visible list
	rows:           [dynamic]Hist_Row,
	view:           Hist_View,
	query_buf:      [256]u8,
	query_len:      int,
	view_dirty:     bool, // query changed: rebuild once, not per keystroke event

	// Full-text hits (background)
	fts_db:         Sqlite3,
	fts_in_flight:  bool,
	fts_want_buf:   [256]u8,
	fts_want_len:   int,
	fts_job_buf:    [256]u8,
	fts_job_len:    int,
	fts_job_arena:  ^virtual.Arena,
	fts_job_keys:   [dynamic]string,
	fts_arena:      ^virtual.Arena,
	fts_keys:       [dynamic]string,
	fts_for_buf:    [256]u8, // query the keys answer
	fts_for_len:    int,

	// Measurements (reported, never shown)
	open_build_ms:  f64,
	first_draw_ms:  f64,
	measure_draw:   bool,
}

g_hist: History_State

HIST_MAX_FTS    :: 400

history_is_open :: proc() -> bool {
	return g_hist.open
}

hist_arena_new :: proc() -> ^virtual.Arena {
	a := new(virtual.Arena)
	_ = virtual.arena_init_growing(a)
	return a
}

hist_arena_free :: proc(a: ^virtual.Arena) {
	if a == nil do return
	virtual.arena_destroy(a)
	free(a)
}

// ── Per-frame upkeep (O(1) unless something changed) ──────────────────────────

history_frame_tick :: proc(app: ^App_State, width, height: f32) {
	g_hist.win_w, g_hist.win_h = width, height
	when ODIN_TEST do return // tests drive loading directly, never the user's ~/.diri-odin
	if len(g_hist.home) == 0 do g_hist.home = strings.clone(os.get_env("HOME", context.temp_allocator))

	// Warm the cache as soon as the index opens, so ⌘Y never waits on disk.
	if g_search.ready && !g_hist.seen_ready {
		g_hist.seen_ready = true
		history_kick_load()
	}
	// A transcript pass finished: reload when it found anything new.
	if g_hist.scan_was_busy && !g_search.scan_in_flight {
		if g_search.scan_stats.files_parsed > 0 || !g_hist.tr_loaded do history_kick_load()
	}
	g_hist.scan_was_busy = g_search.scan_in_flight

	if !g_hist.open do return
	if app.client.roster_version != g_hist.diri_roster || app.agent_count != g_hist.diri_agents {
		history_refresh(app, true)
	}
}

// ── Background: transcript rows ───────────────────────────────────────────────

history_kick_load :: proc() {
	if !g_search.ready do return
	if g_hist.load_in_flight {
		g_hist.load_again = true
		return
	}
	g_hist.load_in_flight = true
	diri_os_dispatch_async_bg(history_bg_load_work, history_bg_load_done, nil)
}

history_open_db_ro :: proc(path: string) -> Sqlite3 {
	if db, ok := search_db_open(path, read_only = true); ok do return db
	return nil
}

history_bg_load_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	t0 := time.tick_now()
	if g_hist.load_db == nil do g_hist.load_db = history_open_db_ro(g_search.db_path)
	g_hist.job_arena = hist_arena_new()
	g_hist.job_rows = make([dynamic]Hist_Row, 0, 1024)
	g_hist.job_stats = history_load_transcript_rows(g_hist.load_db, g_search.writer, &g_search.writer_mu, &g_hist.job_rows, virtual.arena_allocator(g_hist.job_arena))
	journal_history_rows(journal_default_dir(), &g_hist.job_rows, virtual.arena_allocator(g_hist.job_arena)) // every Diri conversation ever started
	g_hist.job_ms = time.duration_milliseconds(time.tick_since(t0))
}

history_bg_load_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	history_finish_load(&g_app)
	diri_os_request_render()
}

// Main thread: adopts the finished background snapshot without invalidating the selected key
// before it is read.
history_finish_load :: proc(app: ^App_State) {
	sel_key := g_hist.open ? history_selected_key(context.temp_allocator) : ""
	history_adopt_job()
	g_hist.load_in_flight = false
	if g_hist.load_again {
		g_hist.load_again = false
		history_kick_load()
	}
	if g_hist.open do history_refresh(app, false, sel_key)
}

// Main thread: the finished job's rows become the snapshot. Clears merged rows/view first so
// nothing can keep borrowed slices into the destroyed `tr_arena`.
history_adopt_job :: proc() {
	history_clear_view_state()
	delete(g_hist.tr_rows)
	hist_arena_free(g_hist.tr_arena)
	g_hist.tr_rows = g_hist.job_rows
	g_hist.tr_arena = g_hist.job_arena
	g_hist.job_rows = nil
	g_hist.job_arena = nil
	g_hist.load_stats = g_hist.job_stats
	g_hist.load_ms = g_hist.job_ms
	g_hist.tr_loaded = true
}

// ── Rows and view ─────────────────────────────────────────────────────────────

history_selected_key :: proc(allocator := context.temp_allocator) -> string {
	if g_hist.sel < 0 || g_hist.sel >= len(g_hist.view.items) do return ""
	ri := int(g_hist.view.items[g_hist.sel].row)
	if ri < 0 || ri >= len(g_hist.rows) do return ""
	return strings.clone(g_hist.rows[ri].key, allocator)
}

history_clear_view_state :: proc() {
	clear(&g_hist.rows)
	clear(&g_hist.view.items)
	clear(&g_hist.view.item_y)
	clear(&g_hist.view.hdr_y)
	clear(&g_hist.view.hdr_sec)
	g_hist.view.content_h = 0
	g_hist.view_dirty = false
}

history_rebuild_diri :: proc(app: ^App_State) {
	delete(g_hist.diri_rows)
	hist_arena_free(g_hist.diri_arena)
	g_hist.diri_arena = hist_arena_new()
	g_hist.diri_rows = make([dynamic]Hist_Row, 0, app.agent_count + len(app.client.state.threads))
	history_collect_diri_rows(app, &g_hist.diri_rows, virtual.arena_allocator(g_hist.diri_arena))
	g_hist.diri_roster = app.client.roster_version
	g_hist.diri_agents = app.agent_count
}

// Re-merges and re-filters, keeping the selected session selected.
history_refresh :: proc(app: ^App_State, diri_changed: bool, preserved_key := "") {
	sel_key := preserved_key
	if len(sel_key) == 0 do sel_key = history_selected_key(context.temp_allocator)
	if diri_changed {
		history_clear_view_state()
		history_rebuild_diri(app)
	}
	if g_hist.rows == nil do g_hist.rows = make([dynamic]Hist_Row, 0, 1024)
	history_merge(g_hist.diri_rows[:], g_hist.tr_rows[:], &g_hist.rows)
	history_rebuild_view()
	if len(sel_key) > 0 {
		for it, i in g_hist.view.items {
			if g_hist.rows[it.row].key == sel_key {
				g_hist.sel = i
				return
			}
		}
	}
	g_hist.sel = clamp(g_hist.sel, 0, max(0, len(g_hist.view.items) - 1))
}

history_ensure_view :: proc() {
	if g_hist.view_dirty do history_rebuild_view()
}

history_rebuild_view :: proc() {
	g_hist.view_dirty = false
	q := string(g_hist.query_buf[:g_hist.query_len])
	keys: []string
	if g_hist.fts_for_len > 0 && string(g_hist.fts_for_buf[:g_hist.fts_for_len]) == q do keys = g_hist.fts_keys[:]
	history_build_view(g_hist.rows[:], q, keys, diri_os_local_day_start_unix(), diri_now_unix(), &g_hist.view)
}

history_set_query :: proc(q_in: string) {
	q := strings.trim_space(q_in)
	if q == string(g_hist.query_buf[:g_hist.query_len]) do return
	g_hist.query_len = set_buf(g_hist.query_buf[:], q)
	g_hist.view_dirty = true
	g_hist.sel = 0
	g_hist.scroll = 0
	history_request_fts(q)
}

// ── Background: full-text hits ────────────────────────────────────────────────

history_request_fts :: proc(q: string) {
	g_hist.fts_want_len = set_buf(g_hist.fts_want_buf[:], q)
	toks := search_tokenize(q)
	if toks.long_count == 0 || !g_search.ready do return
	if !g_hist.fts_in_flight do history_dispatch_fts()
}

history_dispatch_fts :: proc() {
	g_hist.fts_job_len = g_hist.fts_want_len
	copy(g_hist.fts_job_buf[:g_hist.fts_job_len], g_hist.fts_want_buf[:g_hist.fts_want_len])
	g_hist.fts_in_flight = true
	diri_os_dispatch_async_bg(history_bg_fts_work, history_bg_fts_done, nil)
}

history_bg_fts_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	if g_hist.fts_db == nil do g_hist.fts_db = history_open_db_ro(g_search.db_path)
	g_hist.fts_job_arena = hist_arena_new()
	g_hist.fts_job_keys = make([dynamic]string, 0, 64)
	history_fts_keys(g_hist.fts_db, string(g_hist.fts_job_buf[:g_hist.fts_job_len]), &g_hist.fts_job_keys, virtual.arena_allocator(g_hist.fts_job_arena))
}

// Thread ids / session ids whose indexed text matches `query`, newest first.
history_fts_keys :: proc(db: Sqlite3, query: string, out: ^[dynamic]string, allocator := context.allocator) {
	toks := search_tokenize(query)
	if toks.long_count == 0 || db == nil do return
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "SELECT d.key FROM fts JOIN docs d ON d.id = fts.rowid WHERE fts MATCH ?")
	for _ in 0 ..< toks.short_count do strings.write_string(&sb, " AND fts.body LIKE ? ESCAPE '\\'")
	fmt.sbprintf(&sb, " ORDER BY d.ts DESC LIMIT %d", SEARCH_CANDIDATES * 2)
	st := sq_prepare(db, strings.to_string(sb))
	if st == nil do return
	defer sqlite3_finalize(st)
	sq_bind_str(st, 1, search_fts_match_expr(&toks))
	for i in 0 ..< toks.short_count do sq_bind_str(st, 2 + i, search_like_pattern(toks.short[i]))
	seen := make(map[string]bool, 64, context.temp_allocator)
	for sqlite3_step(st) == SQLITE_ROW {
		k := sq_col_str(st, 0)
		if seen[k] do continue
		kc := strings.clone(k, allocator)
		seen[kc] = true
		append(out, kc)
		if len(out) >= HIST_MAX_FTS do break
	}
}

history_bg_fts_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_hist.fts_in_flight = false
	delete(g_hist.fts_keys)
	hist_arena_free(g_hist.fts_arena)
	g_hist.fts_keys = g_hist.fts_job_keys
	g_hist.fts_arena = g_hist.fts_job_arena
	g_hist.fts_job_keys = nil
	g_hist.fts_job_arena = nil
	g_hist.fts_for_len = g_hist.fts_job_len
	copy(g_hist.fts_for_buf[:g_hist.fts_for_len], g_hist.fts_job_buf[:g_hist.fts_job_len])
	want := string(g_hist.fts_want_buf[:g_hist.fts_want_len])
	if want != string(g_hist.fts_job_buf[:g_hist.fts_job_len]) {
		if search_tokenize(want).long_count > 0 do history_dispatch_fts()
	}
	if g_hist.open && string(g_hist.fts_for_buf[:g_hist.fts_for_len]) == string(g_hist.query_buf[:g_hist.query_len]) {
		history_refresh(&g_app, false)
		diri_os_request_render()
	}
}

// ── Open / close ──────────────────────────────────────────────────────────────

history_open :: proc(app: ^App_State) {
	t0 := time.tick_now()
	for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	app.sidebar_peeking = false
	app.peek_sp.target = 0
	g_hist.open = true
	g_hist.serial += 1
	field_clear(&g_hist.field)
	field_history_sync(field_history_for(&g_hist.field, g_hist.serial), app.elapsed_sec)
	g_hist.query_len = 0
	g_hist.sel = 0
	g_hist.scroll = 0
	g_hist.hover = {}
	g_hist.scale = spring_init(0.968)
	g_hist.scale.target = 1.0
	g_hist.last_mx, g_hist.last_my = app.mouse_x, app.mouse_y
	history_clear_view_state()
	history_refresh(app, true)
	if !g_hist.tr_loaded && !g_hist.load_in_flight do history_kick_load()
	search_start_transcript_scan(app.elapsed_sec) // cheap mtime pass, rate-limited
	g_hist.open_build_ms = time.duration_milliseconds(time.tick_since(t0))
	g_hist.measure_draw = true
}

history_close :: proc() {
	g_hist.open = false
	field_clear(&g_hist.field)
	g_hist.query_len = 0
	history_clear_view_state()
}

// ── Geometry ──────────────────────────────────────────────────────────────────

Hist_Geom :: struct {
	panel:  Rect,
	input:  Rect,
	list:   Rect, // visible list viewport
	list_h: f32,
}

history_geom :: proc(width, height: f32) -> Hist_Geom {
	g: Hist_Geom
	w := min(width - 40, 600.0)
	top := max(56.0, height * 0.14)
	max_list := clamp(height - top - 96, HIST_ROW_H * 3, 11 * HIST_ROW_H + 2 * HIST_HDR_H)
	g.list_h = len(g_hist.view.items) == 0 ? (active_skin_spec().list_style == .Ruled ? 68.0 : 44.0) : min(g_hist.view.content_h, max_list)
	h := skin_palette_list_top() + g.list_h + 10.0
	g.panel = Rect{(width - w) * 0.5, top, w, h}
	g.input = skin_palette_input_rect(g.panel)
	g.list = Rect{g.panel.x, g.panel.y + skin_palette_list_top(), g.panel.w, g.list_h}
	return g
}

history_row_rect :: proc(g: ^Hist_Geom, i: int) -> Rect {
	y := g.list.y + g_hist.view.item_y[i] - g_hist.scroll
	if active_skin_spec().list_style == .Ruled do y += 1 // the middle of its band
	return Rect{g.panel.x + 8, y, g.panel.w - 16, HIST_ROW_H - 2}
}

history_clamp_scroll :: proc(g: ^Hist_Geom) {
	g_hist.scroll = clamp(g_hist.scroll, 0, max(0, g_hist.view.content_h - g.list_h))
}

// Keeps the selection (and its section header when it opens one) in view.
history_follow_sel :: proc(g: ^Hist_Geom) {
	v := &g_hist.view
	if g_hist.sel < 0 || g_hist.sel >= len(v.items) do return
	top := v.item_y[g_hist.sel]
	if g_hist.sel == 0 || v.items[g_hist.sel].section != v.items[g_hist.sel - 1].section do top -= HIST_HDR_H
	bot := v.item_y[g_hist.sel] + HIST_ROW_H
	if top < g_hist.scroll do g_hist.scroll = top
	if bot > g_hist.scroll + g.list_h do g_hist.scroll = bot - g.list_h
	history_clamp_scroll(g)
}

history_item_at :: proc(g: ^Hist_Geom, x, y: f32) -> int {
	if !rect_contains(g.list, x, y) do return -1
	cy := y - g.list.y + g_hist.scroll
	v := &g_hist.view
	// item_y is ascending: binary search the last row starting at or above cy.
	lo, hi := 0, len(v.item_y) - 1
	found := -1
	for lo <= hi {
		mid := (lo + hi) / 2
		if v.item_y[mid] <= cy {
			found = mid
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	if found >= 0 && cy < v.item_y[found] + HIST_ROW_H do return found
	return -1
}

// ── Opening a row ─────────────────────────────────────────────────────────────

history_activate :: proc(app: ^App_State, item_idx: int, alt: bool) {
	if item_idx < 0 || item_idx >= len(g_hist.view.items) do return
	r := g_hist.rows[g_hist.view.items[item_idx].row] // copy: strings stay valid until the next refresh
	act := history_action_for(&r, alt)
	key := strings.clone(r.key, context.temp_allocator)
	history_close()
	switch act {
	case .None:
	case .Select, .Unarchive:
		idx := find_agent_idx_by_id(app, key)
		if idx < 0 do return
		if act == .Unarchive && app.agents[idx].archived do toggle_archive_session(app, idx)
		expand_project_if_valid(app, app.agents[idx].group)
		select_agent(app, idx)
	case .Resume_Terminal:
		history_resume_in_terminal(app, &r)
	case .Resume_Chat:
		if r.resumable && history_resume_argv(&r) != nil && dup_resume_live_any(r.sid) { // dup_resume.odin: it runs somewhere
			history_resume_in_terminal(app, &r)
			break
		}
		h := history_hit_for_row(&r)
		search_resume_hit(app, &h)
	case .Reopen:
		journal_gui_reopen(app, key) // thread_journal.odin
	}
	diri_os_request_render()
}

// Project of a folder: the longest sidebar project path containing it.
history_group_for_path :: proc(app: ^App_State, path: string) -> int {
	p := strings.trim_right(path, "/")
	best, best_len := -1, 0
	for gi in 0 ..< app.group_count {
		g := &app.groups[gi]
		gp := strings.trim_right(string(g.path_buf[:g.path_len]), "/")
		if len(gp) == 0 || len(gp) <= best_len do continue
		if p == gp || (strings.has_prefix(p, gp) && p[len(gp)] == '/') {
			best, best_len = gi, len(gp)
		}
	}
	return best
}

// Opens the session's CLI in a new agent terminal: `claude --resume <id>` / `codex resume <id>`
// in the folder it ran in (spawned lazily by select_agent -> ensure_terminal_spawned).
history_resume_in_terminal :: proc(app: ^App_State, r: ^Hist_Row) {
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if row_kind(a) == .Terminal && !row_dup_hidden(a) && len(row_resume_id(a)) > 0 && row_resume_id(a) == r.sid {
			if a.archived do toggle_archive_session(app, i)
			select_agent(app, i)
			return
		}
	}
	if d1_open_conversation(app, r.sid) do return // diri1_rows.odin
	if history_resume_argv(r) == nil {
		h := history_hit_for_row(r)
		search_resume_hit(app, &h)
		return
	}
	idx := history_add_resume_terminal(app, r)
	if idx < 0 do return
	expand_project_if_valid(app, app.agents[idx].group)
	select_agent(app, idx)
}

// The lazy terminal row itself (no PTY until it is selected). Returns its index or -1.
history_add_resume_terminal :: proc(app: ^App_State, r: ^Hist_Row) -> int {
	cwd := r.cwd
	if len(cwd) > 0 && !os.is_dir(cwd) do cwd = "" // folder is gone: the shell's home instead
	gidx := history_group_for_path(app, cwd)
	idx := alloc_agent_at_front(app)
	if idx < 0 do return -1
	a := &app.agents[idx]
	a^ = Agent_Thread{
		data    = Terminal_Data{agent = r.agent},
		group   = gidx,
		sort_ts = diri_now_unix(),
	}
	_ = term_row_new_id(a) // term_family_app.odin
	a.title_len = set_buf(a.title_buf[:], history_row_title(r))
	td := row_terminal(a)
	td.cwd_len = set_buf(td.cwd_buf[:], cwd)
	if gidx >= 0 {
		g := &app.groups[gidx]
		a.project_path_len = set_buf(a.project_path_buf[:], string(g.path_buf[:g.path_len]))
	}
	td.resume_len = set_buf(td.resume_buf[:], r.sid)
	return idx
}

// ── Events ────────────────────────────────────────────────────────────────────

// ⌘Y unless keybindings.json gives history.open another key (keybindings.odin).
history_is_toggle_key :: proc(ev: Event) -> bool {
	return ev.kind == .Key_Down && keys_resolve(&g_keys, ev, keys_app_ctx(&g_app)) == .History_Open
}

// Returns true when the event was consumed. While open, the palette is modal.
history_event :: proc(app: ^App_State, ev: Event) -> bool {
	if !g_hist.open {
		if history_is_toggle_key(ev) {
			history_open(app)
			return true
		}
		return false
	}
	editing := ev.kind == .Text || ev.kind == .IME_Marked || (ev.kind == .Key_Down && (ev.key == .Backspace || ev.key == .Delete || ev.key == .Left || ev.key == .Right))
	if !editing do history_ensure_view()
	g := history_geom(g_hist.win_w, g_hist.win_h)
	n := len(g_hist.view.items)
	#partial switch ev.kind {
	case .Key_Down:
		if history_is_toggle_key(ev) || ev.key == .Escape {
			history_close()
			return true
		}
		ctrl := (ev.mods & MOD_CTRL) != 0
		ch := ev.text_len > 0 ? ev.text[0] : 0
		switch {
		case ev.key == .Enter:
			history_activate(app, g_hist.sel, (ev.mods & MOD_ALT) != 0)
			return true
		case ev.key == .Down || (ctrl && ch == 'n'):
			if n > 0 do g_hist.sel = min(n - 1, g_hist.sel + 1)
			history_follow_sel(&g)
			return true
		case ev.key == .Up || (ctrl && ch == 'p'):
			if n > 0 do g_hist.sel = max(0, g_hist.sel - 1)
			history_follow_sel(&g)
			return true
		}
		h := field_history_for(&g_hist.field, g_hist.serial)
		field_history_sync(h, app.elapsed_sec)
		if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
			if _, changed := edit_field_apply(&g_hist.field, cmd, false, h, app.elapsed_sec); changed {
				field_history_sync(h, app.elapsed_sec)
				history_set_query(field_str(&g_hist.field))
			}
			return true
		}
		if field_handle_event(&g_hist.field, ev) do history_set_query(field_str(&g_hist.field))
		return true
	case .Text, .IME_Marked:
		if ev.kind == .Text do field_history_sync(field_history_for(&g_hist.field, g_hist.serial), app.elapsed_sec)
		if field_handle_event(&g_hist.field, ev) do history_set_query(field_str(&g_hist.field))
		return true
	case .Mouse_Move:
		app.mouse_x, app.mouse_y = ev.x, ev.y
		moved := abs(ev.x - g_hist.last_mx) + abs(ev.y - g_hist.last_my) > 0.5
		g_hist.last_mx, g_hist.last_my = ev.x, ev.y
		if moved {
			if i := history_item_at(&g, ev.x, ev.y); i >= 0 do g_hist.sel = i
		}
		return true
	case .Mouse_Down:
		app.mouse_x, app.mouse_y = ev.x, ev.y
		if !rect_contains(g.panel, ev.x, ev.y) {
			history_close()
			return true
		}
		if i := history_item_at(&g, ev.x, ev.y); i >= 0 {
			g_hist.sel = i
			history_activate(app, i, (ev.mods & MOD_ALT) != 0)
		}
		return true
	case .Scroll:
		if rect_contains(g.panel, ev.x, ev.y) {
			g_hist.scroll -= ev.dy
			history_clamp_scroll(&g)
			if i := history_item_at(&g, ev.x, ev.y); i >= 0 do g_hist.sel = i
		}
		return true
	case .Mouse_Up, .Right_Mouse_Down, .Drag_Update, .Drag_Leave:
		return true
	}
	return false
}

// ── Drawing ───────────────────────────────────────────────────────────────────

history_section_label :: proc(sec: Hist_Section, loc: Locale) -> string {
	switch sec {
	case .Today:       return tr(loc, .History_Today)
	case .Yesterday:   return tr(loc, .History_Yesterday)
	case .This_Week:   return tr(loc, .History_This_Week)
	case .Older:       return tr(loc, .History_Older)
	case .Matches:     return tr(loc, .History_Matches)
	case .In_Messages: return tr(loc, .History_In_Messages)
	}
	return ""
}

history_action_label :: proc(act: Hist_Action, loc: Locale) -> string {
	#partial switch act {
	case .Select, .Reopen: return tr(loc, .History_Act_Open)
	case .Unarchive:       return tr(loc, .History_Act_Unarchive)
	case .Resume_Terminal: return tr(loc, .History_Act_Resume_Terminal)
	case .Resume_Chat:     return tr(loc, .History_Act_Resume_Chat)
	}
	return ""
}

// "~/fun/diri · Terminal · not in Diri"
history_subtitle :: proc(r: ^Hist_Row, home: string, loc: Locale, buf: []u8) -> string {
	pbuf: [256]u8
	proj := history_home_relative(r.project, home, pbuf[:])
	surface := r.origin == .Gui ? tr(loc, .History_Chat) : tr(loc, .History_Terminal)
	b := strings.builder_from_bytes(buf)
	if len(proj) > 0 {
		strings.write_string(&b, proj)
		strings.write_string(&b, "  ·  ")
	}
	strings.write_string(&b, surface)
	if r.archived {
		strings.write_string(&b, "  ·  ")
		strings.write_string(&b, tr(loc, .History_Archived))
	} else if r.kind == .Transcript {
		strings.write_string(&b, "  ·  ")
		strings.write_string(&b, tr(loc, .History_Not_In_Diri))
	} else if r.journal && (r.closed || r.working) {
		strings.write_string(&b, "  ·  ")
		strings.write_string(&b, tr(loc, r.working ? .History_Still_Working : .History_Closed))
	}
	return strings.to_string(b)
}

history_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, width, height, dt: f32, out_ime_rect: ^[4]f32) -> bool {
	if !g_hist.open do return false
	t0 := time.tick_now()
	history_ensure_view()
	anim := spring_step(&g_hist.scale, dt, 0.13)
	g := history_geom(width, height)
	history_clamp_scroll(&g)
	loc := app.locale

	draw_rect(dl, Rect{0, 0, width, height}, th.backdrop)
	pr := rect_scale_center(g.panel, g_hist.scale.value)
	h_glass := glass_enabled()
	h_tok: Glass_Token
	if h_glass {
		h_tok = glass_surface_begin(dl, GLASS_ID_HISTORY, pr, 16.0)
	} else {
		draw_surface(dl, pr, 5, 16.0, th, 3)
	}
	defer if h_glass do glass_surface_end(dl, h_tok)
	old := clip_push(dl, pr)
	defer dl.clip = old
	if skin_has_dialog_header(th) {
		skin_draw_dialog_white_body(dl, pr, Rect{g.panel.x, g.panel.y + 50.0, g.panel.w, max(0, g.panel.h - 50.0)}, th)
		skin_draw_dialog_header(dl, pr, 50.0, th)
		_ = skin_draw_search_pill(dl, Rect{g.panel.x + 12, g.panel.y + 12, max(80, g.panel.w - 64), 26}, th, true)
	}

	draw_search_icon(dl, g.panel.x + 22, g.panel.y + 25, skin_search_icon_color(th))
	draw_ff_text_input(dl, g.input, &g_hist.field, tr(loc, .History_Placeholder), true, th, out_ime_rect, 0, true)
	esc_r := Rect{g.panel.x + g.panel.w - 46, g.panel.y + 12, 34, 26}
	if !skin_draw_button(dl, esc_r, esc_r.h * 0.5, th, .Secondary, false, false, -1.0) {
		draw_rect(dl, esc_r, th.hover_fill, 11.0, th.border, 1.0)
	}
	draw_text_center(dl, "Esc", esc_r, 10.5, theme_skin(th).button_style != .Flat ? th.text : th.text_muted, .Regular)
	tip(esc_r, tr(loc, .Tip_Close), "Esc")
	if !skin_has_dialog_header(th) {
		draw_rect(dl, Rect{g.panel.x, g.panel.y + 50, g.panel.w, 1}, th.border)
	}

	v := &g_hist.view
	if len(v.items) == 0 {
		msg := tr(loc, .History_Empty)
		if g_hist.query_len > 0 {
			msg = tr(loc, .No_Matches)
		} else if !g_hist.tr_loaded {
			msg = tr(loc, .History_Loading)
		}
		er := Rect{g.panel.x + 20, g.list.y + 2, g.panel.w - 40, 30}
		skin_draw_palette_empty(dl, msg, g.panel, er, th)
		fluid_hover_target(&g_hist.hover, {}, false)
		anim |= fluid_hover_step(&g_hist.hover, dt)
		return anim
	}

	list_clip := clip_push(dl, skin_palette_clip(g.list))
	defer dl.clip = list_clip
	hist_fade := skin_palette_fade_push(dl, g.list, g_hist.scroll, g_hist.view.content_h, th)
	defer dl.fade = hist_fade

	// Section headers
	for hi in 0 ..< len(v.hdr_y) {
		y := g.list.y + v.hdr_y[hi] - g_hist.scroll
		if y + HIST_HDR_H < g.list.y || y > g.list.y + g.list.h do continue
		hr := Rect{g.panel.x + 20, y + 2, g.panel.w - 40, HIST_HDR_H - 4}
		skin_draw_palette_section(dl, history_section_label(v.hdr_sec[hi], loc), Rect{g.panel.x, y, g.panel.w, HIST_HDR_H}, hr, th)
	}

	// Selection pill
	sel_ok := g_hist.sel >= 0 && g_hist.sel < len(v.items)
	if sel_ok {
		fluid_hover_target(&g_hist.hover, history_row_rect(&g, g_hist.sel), true)
	} else {
		fluid_hover_target(&g_hist.hover, {}, false)
	}
	anim |= fluid_hover_step(&g_hist.hover, dt)
	if !skin_selection_is_dark_bg(th) do draw_fluid_hover(dl, &g_hist.hover, th.active_fill, 16.0)

	// Visible rows only
	first := max(0, history_item_at(&g, g.list.x + 10, g.list.y))
	if first == 0 {
		// The top of the viewport may sit on a header: start at the first row below it.
		for first < len(v.items) && v.item_y[first] + HIST_ROW_H < g_hist.scroll do first += 1
	}
	now := diri_now_unix()
	for i in first ..< len(v.items) {
		ir := history_row_rect(&g, i)
		if ir.y > g.list.y + g.list.h do break
		history_draw_row(dl, app, &g_hist.rows[v.items[i].row], &v.items[i], ir, i == g_hist.sel, skin_palette_row(dl, ir, 8.0, i == g_hist.sel, th), now)
	}

	if g_hist.measure_draw {
		g_hist.measure_draw = false
		g_hist.first_draw_ms = time.duration_milliseconds(time.tick_since(t0))
	}
	return anim
}

history_draw_row :: proc(dl: ^Draw_List, app: ^App_State, r: ^Hist_Row, it: ^Hist_Item, ir: Rect, sel: bool, th: ^Theme, now: i64) {
	loc := app.locale
	cx, cy := ir.x + 16, ir.y + ir.h * 0.5
	lid := tui_agent_logo_id(r.agent)
	if lid != .None {
		draw_agent_logo(dl, lid, cx, cy, 12.5, skin_palette_logo_tint(lid, sel, th))
	} else if r.origin == .Gui {
		draw_chat_icon(dl, cx, cy, sel ? th.text : th.text_muted, 13.0)
	} else {
		draw_terminal_icon(dl, cx, cy, sel ? th.text : th.text_muted, 13.0)
	}

	// Right: age; the selected row also says what Enter does.
	age_buf: [16]u8
	age := format_relative_age(age_buf[:], now, r.ts)
	right := f32(12)
	if len(age) > 0 {
		draw_text_right(dl, age, ir, 12, 11.0, th.text_muted, .Regular)
		right += measure_text(age, 11.0, .Regular) + 12
	}
	if sel {
		act := history_action_label(history_action_for(r, false), loc)
		if len(act) > 0 {
			aw := measure_text(act, 11.0, .Regular)
			if aw < ir.w * 0.3 {
				draw_text_right(dl, act, ir, right, 11.0, th.text_secondary, .Regular)
				right += aw + 14
			}
		}
	}

	x := ir.x + 32
	avail := max(0, ir.w - (x - ir.x) - right)
	title := history_row_title(r)
	if len(title) == 0 do title = tr(loc, .History_Untitled)
	title = history_one_line(title, 160)
	title_w := min(measure_text(title, 13.0, .Regular), avail * 0.64)
	hl := it.hl[:it.hl_count]
	if len(history_row_title(r)) == 0 || len(title) != len(history_row_title(r)) do hl = nil // offsets are into the raw title
	draw_highlighted_line(dl, title, hl, x, ir, title_w, 13.0, sel ? th.text : th.text_secondary, th.text)

	sub_buf: [384]u8
	sub := history_subtitle(r, g_hist.home, loc, sub_buf[:])
	sx := x + title_w + 12
	sw := max(0, ir.x + ir.w - right - sx)
	if sw > 24 do draw_text_ellipsized(dl, sub, sx, Rect{sx, ir.y + 0.5, sw, ir.h}, sw, 11.5, th.text_muted, .Regular)
}
