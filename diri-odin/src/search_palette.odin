package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// SEARCH IN THE ⌘K PALETTE: "Threads" (titles, existing), "Messages" (every Diri
// message, FTS5) and "Older sessions" (Claude Code / Codex transcripts not in Diri).
//
// Main thread: diffs thread signatures on roster changes and hands copies of changed
// messages to a background job; asks for queries; reads finished results.
// Background: owns both SQLite connections. Nothing here does I/O per frame.
// ═════════════════════════════════════════════════════════════════════════════

SEARCH_INDEX_BUDGET_MSGS  :: 400             // messages copied per indexing job
SEARCH_INDEX_BUDGET_BYTES :: 2 * 1024 * 1024 // and bytes
SEARCH_RESCAN_SECS        :: 45.0       // transcripts rescan (mtime) at most this often on palette open
SEARCH_RESUME_MAX_BYTES   :: 256 * 1024      // resume request payload cap

Search_Job_Thread :: struct {
	tid:       string,
	title:     string,
	from_idx:  int,
	msgs:      [dynamic]Search_Msg_In, // texts cloned (heap)
	msg_count: int,
	last_len:  int,
	ts:        i64,
}

Search_Index_Job :: struct {
	threads: [dynamic]Search_Job_Thread,
	deleted: [dynamic]string,
}

Search_State :: struct {
	started:        bool,
	ready:          bool,
	db_path:        string,
	home:           string,
	writer:         Sqlite3,
	reader:         Sqlite3,
	writer_mu:      sync.Mutex,
	bg_sigs:        map[string]Search_Thread_Sig, // filled by init job, moved to `sigs` on main

	// Message indexing (main-thread owned)
	sigs:           map[string]Search_Thread_Sig,
	seen_roster:    u64,
	seen_loaded:    u64,
	idx_in_flight:  bool,
	idx_more:       bool,
	idx_job:        Search_Index_Job,

	// Transcript scanning
	scan_in_flight: bool,
	scanned_once:   bool,
	last_scan_sec:  f64,
	scan_stats:     Transcript_Scan_Stats,

	// Queries
	q_in_flight:    bool,
	q_job_buf:      [256]u8,
	q_job_len:      int,
	q_want_buf:     [256]u8,
	q_want_len:     int,
	q_dirty:        bool, // re-run the current query (index changed)
	results:        Search_Results,
	bg_results:     Search_Results,
	older_shown:    int, // older hits kept after dropping sessions already in Diri

	// Palette layout
	was_open:       bool,
	idx_live_left:  int, // search just opened: take unfinished replies too, for this many more chats
	idx_at:         int, // where the last pass stopped

	// Opening results
	pending_open_tid:  [96]u8,
	pending_open_len:  int,
	pending_open_note: bool,
	pending_open_sid:  [96]u8,
	pending_open_slen: int,
	pending_open_until: f64,
	jump_active:    bool,
	jump_tid:       [96]u8,
	jump_tid_len:   int,
	jump_idx:       int,
	jump_y:         f32,
	jump_until:     f64,

	// Bringing an older session back
	resume_in_flight: bool,
	resume_hit:       Search_Hit,
	resume_msgs:      [dynamic]Imported_Msg,
	resume_cwd:       string,
	resume_gpath:     string,
	resume_gname:     string,
	resume_model:     string,
}

g_search: Search_State

// ── Lifecycle ─────────────────────────────────────────────────────────────────

search_bg_init_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	db, ok := search_db_open(g_search.db_path)
	if !ok do return
	rd, rok := search_db_open(g_search.db_path)
	if !rok {
		search_db_close(db)
		return
	}
	g_search.bg_sigs = make(map[string]Search_Thread_Sig)
	search_db_load_thread_sigs(db, &g_search.bg_sigs)
	g_search.writer = db
	g_search.reader = rd
}

search_bg_init_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	if g_search.writer == nil do return // unavailable: search simply shows no results
	g_search.sigs = g_search.bg_sigs
	g_search.bg_sigs = nil
	g_search.ready = true
	g_search.seen_roster = 0 // force a first diff
	g_search.q_dirty = g_search.q_want_len > 0
	search_start_transcript_scan(0)
	diri_os_request_render()
}

search_start :: proc() {
	if g_search.started do return
	g_search.started = true
	g_search.db_path = search_default_db_path()
	g_search.home = strings.clone(os.get_env("HOME", context.temp_allocator))
	diri_os_dispatch_async_bg(search_bg_init_work, search_bg_init_done, nil)
}

// Called once per frame from app_frame. O(1) unless the thread roster changed.
search_frame_tick :: proc(app: ^App_State) {
	search_pending_tick(app) // journal reopens do not depend on the search index
	when ODIN_TEST do return // unit tests drive the index directly, never the user's ~/.diri-odin
	if !g_search.started {
		search_start()
		return
	}
	if !g_search.ready do return

	open := behavior_is_open(&app.beh, ID_CMD_MENU)
	// Message indexing: on roster changes (state / done), plus continuation of a big first pass.
	// Replies still being written wait for their end, or for search to open (search_hold_reply).
	if open && (!g_search.was_open || app.client.loaded_version != g_search.seen_loaded) do g_search.idx_live_left, g_search.idx_more = len(app.client.state.threads), true
	if !g_search.idx_in_flight && app.client.has_state && (app.client.roster_version != g_search.seen_roster || app.client.loaded_version != g_search.seen_loaded || g_search.idx_more) {
		g_search.seen_roster = app.client.roster_version
		g_search.seen_loaded = app.client.loaded_version
		if search_collect_index_job(app) {
			g_search.idx_in_flight = true
			diri_os_dispatch_async_bg(search_bg_index_work, search_bg_index_done, nil)
		}
	}

	// Palette opened: refresh transcripts (cheap mtime pass) if it has been a while.
	if open && !g_search.was_open {
		search_start_transcript_scan(app.elapsed_sec)
	}
	g_search.was_open = open

	if g_search.q_dirty && !g_search.q_in_flight && open {
		g_search.q_dirty = false
		search_dispatch_query()
	}

	if g_search.jump_active && app.elapsed_sec > g_search.jump_until {
		g_search.jump_active = false
	}
}

search_pending_tick :: proc(app: ^App_State) {
	// Brought-back session: select it as soon as the daemon's state carries it.
	if g_search.pending_open_len > 0 {
		if app.elapsed_sec > g_search.pending_open_until && !g_search.resume_in_flight { // a long one takes a while to read
			if g_search.pending_open_note do note_chat_notice(.Unavailable)
			g_search.pending_open_len = 0
		} else if idx := search_find_pending_agent(app); idx >= 0 && (!g_search.pending_open_note || row_kind(&app.agents[idx]) == .Chat) {
			g_search.pending_open_len = 0
			if g_search.pending_open_note do note_chat_beside(app, idx)
			else do select_agent(app, idx)
		}
	}
}

// ── Message indexing ──────────────────────────────────────────────────────────

search_job_clear :: proc(job: ^Search_Index_Job) {
	for &t in job.threads {
		delete(t.tid)
		delete(t.title)
		for m in t.msgs do delete(m.text)
		delete(t.msgs)
	}
	clear(&job.threads)
	for d in job.deleted do delete(d)
	clear(&job.deleted)
}

// Every agent that started or stopped used to index again what all the others had written so far:
// with 500 working, half a core for as long as they worked.
search_hold_reply :: proc(th: ^Store_Thread, searching: bool) -> bool {
	n := len(th.messages)
	return !searching && th.running && n > 0 && !th.messages[n - 1].from_user
}

// Diffs every thread against its indexed signature and copies only what changed.
search_collect_index_job :: proc(app: ^App_State) -> bool {
	job := &g_search.idx_job
	search_job_clear(job)
	g_search.idx_more = false
	threads := app.client.state.threads[:]
	budget_msgs := SEARCH_INDEX_BUDGET_MSGS
	budget_bytes := SEARCH_INDEX_BUDGET_BYTES
	// Each pass goes on where the last one stopped: replies that grow all the time would otherwise
	// take every pass, and the chats after them none.
	first := g_search.idx_at < len(threads) ? g_search.idx_at : 0
	g_search.idx_at = 0
	live_left := g_search.idx_live_left
	g_search.idx_live_left = 0
	for k in 0 ..< len(threads) {
		at := (first + k) % len(threads)
		th := &threads[at]
		if len(th.id) == 0 || th.load_from > 0 do continue // still arriving (state_tail.odin)
		n := len(th.messages)
		sig, has := g_search.sigs[th.id]
		if search_hold_reply(th, k < live_left) {
			if has && sig.msg_count == n do continue // indexed while search was open: next at its end
			n -= 1
		}
		last_len := n > 0 ? len(th.messages[n - 1].text) : 0
		if has && sig.msg_count == n && sig.last_len == last_len && sig.title == th.title do continue
		if budget_msgs <= 0 || budget_bytes <= 0 {
			g_search.idx_more = true
			g_search.idx_at = at
			g_search.idx_live_left = max(0, live_left - k)
			break
		}
		from := 0
		if has && sig.msg_count > 0 && sig.msg_count <= n do from = sig.msg_count - 1
		if has && sig.msg_count == n && sig.last_len == last_len do from = n // title only
		jt := Search_Job_Thread{
			tid       = strings.clone(th.id),
			title     = strings.clone(th.title),
			from_idx  = from,
			msg_count = n,
			last_len  = last_len,
			ts        = th.updated_at,
		}
		jt.msgs = make([dynamic]Search_Msg_In, 0, max(0, n - from))
		for mi in from ..< n {
			m := &th.messages[mi]
			txt := search_clip_doc(m.text)
			append(&jt.msgs, Search_Msg_In{text = strings.clone(txt), from_user = m.from_user, ts = m.started_at})
			budget_msgs -= 1
			budget_bytes -= len(txt)
		}
		append(&job.threads, jt)
		if has {
			delete(sig.title)
			g_search.sigs[th.id] = Search_Thread_Sig{n, last_len, strings.clone(th.title)}
		} else {
			g_search.sigs[strings.clone(th.id)] = Search_Thread_Sig{n, last_len, strings.clone(th.title)}
		}
	}
	// Threads gone from the daemon's state. An empty roster is treated as "not loaded".
	if len(threads) > 0 && !g_search.idx_more {
		present := make(map[string]bool, len(threads), context.temp_allocator)
		for &th in threads do present[th.id] = true
		gone := make([dynamic]string, 0, 4, context.temp_allocator)
		for k in g_search.sigs {
			if !present[k] do append(&gone, k)
		}
		// Closed or lost sessions stay searchable: their messages are kept in the index, and opening
		// a hit brings the conversation back from the journal (thread_journal.odin).
		for k in gone {
			sig := g_search.sigs[k]
			delete(sig.title)
			delete_key(&g_search.sigs, k)
			delete(k)
		}
	}
	return len(job.threads) > 0 || len(job.deleted) > 0
}

search_bg_index_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_search.writer_mu)
	defer sync.mutex_unlock(&g_search.writer_mu)
	job := &g_search.idx_job
	for &t in job.threads {
		search_db_index_thread(g_search.writer, t.tid, t.title, t.from_idx, t.msgs[:], t.msg_count, t.last_len, t.ts)
	}
	for d in job.deleted do search_db_delete_thread(g_search.writer, d)
}

search_bg_index_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	search_job_clear(&g_search.idx_job)
	g_search.idx_in_flight = false
	g_search.q_dirty = g_search.q_want_len > 0
	diri_os_request_render()
}

// ── Transcript scanning ───────────────────────────────────────────────────────

search_start_transcript_scan :: proc(now_sec: f64) {
	if !g_search.ready || g_search.scan_in_flight do return
	if g_search.scanned_once && now_sec - g_search.last_scan_sec < SEARCH_RESCAN_SECS do return
	g_search.scan_in_flight = true
	g_search.last_scan_sec = now_sec
	diri_os_dispatch_async_bg(search_bg_scan_work, search_bg_scan_done, nil)
}

search_bg_scan_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_search.scan_stats = search_index_transcripts(g_search.writer, g_search.home, &g_search.writer_mu)
}

search_bg_scan_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_search.scan_in_flight = false
	g_search.scanned_once = true
	if g_search.scan_stats.files_parsed > 0 do g_search.q_dirty = g_search.q_want_len > 0
	diri_os_request_render()
}

// ── Queries ───────────────────────────────────────────────────────────────────

search_request_query :: proc(query: string) {
	q := strings.trim_space(query)
	if q == string(g_search.q_want_buf[:g_search.q_want_len]) do return
	g_search.q_want_len = set_buf(g_search.q_want_buf[:], q)
	if len(q) == 0 {
		g_search.results = {}
		g_search.older_shown = 0
		return
	}
	if !g_search.ready do return
	if !g_search.q_in_flight do search_dispatch_query()
}

search_dispatch_query :: proc() {
	if g_search.q_want_len == 0 || g_search.reader == nil do return
	g_search.q_job_len = g_search.q_want_len
	copy(g_search.q_job_buf[:g_search.q_job_len], g_search.q_want_buf[:g_search.q_want_len])
	g_search.q_in_flight = true
	diri_os_dispatch_async_bg(search_bg_query_work, search_bg_query_done, nil)
}

search_bg_query_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	search_db_query(g_search.reader, string(g_search.q_job_buf[:g_search.q_job_len]), &g_search.bg_results)
}

search_bg_query_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_search.q_in_flight = false
	want := string(g_search.q_want_buf[:g_search.q_want_len])
	if want != string(g_search.q_job_buf[:g_search.q_job_len]) {
		// The person kept typing: answer the newest query instead.
		if len(want) > 0 do search_dispatch_query()
		return
	}
	g_search.results = g_search.bg_results
	search_finalize_results(&g_app, &g_search.results)
	diri_os_request_render()
}

// Live titles for message hits, and drop older sessions that already are Diri threads.
search_finalize_results :: proc(app: ^App_State, res: ^Search_Results) {
	for i in 0 ..< res.msg_count {
		h := &res.msgs[i]
		if ai := search_agent_index_by_id(app, hit_key(h)); ai >= 0 {
			h.title_len = set_buf(h.title_buf[:], agent_title(&app.agents[ai], app.locale))
		}
	}
	kept := 0
	for i in 0 ..< res.older_count {
		h := &res.older[i]
		if kept >= SEARCH_MAX_OLDER_HITS do break
		if search_sid_in_diri(app, hit_key(h)) do continue
		if kept != i do res.older[kept] = h^
		kept += 1
	}
	res.older_count = kept
	g_search.older_shown = kept
}

search_sid_in_diri :: proc(app: ^App_State, sid: string) -> bool {
	if len(sid) == 0 do return false
	rs := fmt.tprintf("rs-%s", search_safe_id(sid))
	for &th in app.client.state.threads {
		if th.claude_sid == sid || th.codex_sid == sid || th.gemini_sid == sid || th.grok_sid == sid || th.acp_sid == sid || th.id == rs do return true
	}
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if len(row_resume_id(a)) > 0 && row_resume_id(a) == sid do return true
	}
	return false
}

search_agent_index_by_id :: proc(app: ^App_State, id: string) -> int {
	if len(id) == 0 do return -1
	for i in 0 ..< app.agent_count {
		if agent_id(&app.agents[i]) == id do return i
	}
	return -1
}

// ── Palette entries ───────────────────────────────────────────────────────────

// How many palette rows the search sections need (reserved before thread titles fill the list).
search_palette_reserved :: proc(query: string) -> int {
	if len(strings.trim_space(query)) == 0 do return 0
	return g_search.results.msg_count + g_search.older_shown
}

// Appends "Messages" and "Older sessions" rows and lays out the sectioned list.
search_palette_append_entries :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n_in: int) -> int {
	n := n_in
	if behavior_is_open(&app.beh, ID_CMD_MENU) {
		search_request_query(query)
	}
	if len(strings.trim_space(query)) > 0 && g_search.results.query_len > 0 {
		for i in 0 ..< g_search.results.msg_count {
			if n >= len(out) do break
			out[n] = Cmd_Entry{kind = .Open_Message, agent_idx = -1, label = hit_snip(&g_search.results.msgs[i]), search_idx = i}
			n += 1
		}
		for i in 0 ..< g_search.older_shown {
			if n >= len(out) do break
			h := &g_search.results.older[i]
			out[n] = Cmd_Entry{kind = .Resume_Session, agent_idx = -1, label = h.snip_len > 0 ? hit_snip(h) : hit_title(h), search_idx = i}
			n += 1
		}
	}
	cmd_layout_build(out[:n])
	return n
}

// ── Sectioned, scrollable palette list ────────────────────────────────────────

CMD_ROW_H      :: f32(34.0)
CMD_HDR_H      :: f32(24.0)
CMD_LIST_MAX_H :: f32(8 * 34.0 + 2 * 24.0)

Cmd_Section :: enum u8 {
	Actions,
	Threads,
	Messages,
	Older,
	Folder_Projects,
	Folder_Recent,
	Folder_Results,
	Hosts, // remote_ui.odin: the ⌘K hosts page
	Agents, // agent_palette.odin
}

Cmd_Layout :: struct {
	row_y:     [48]f32,
	count:     int,
	hdr_y:     [8]f32,
	hdr_sec:   [8]Cmd_Section,
	hdr_count: int,
	content_h: f32,
	scroll:    f32,
	wheel_sel: int, // 1 + the row a wheel scroll left selected: the list stays where the wheel put it
}

g_cmd_layout: Cmd_Layout

cmd_entry_section :: proc(k: Cmd_Item_Kind) -> Cmd_Section {
	#partial switch k {
	case .Select_Agent, .Open_Closed_Note: return .Threads
	case .Open_Message:   return .Messages
	case .Resume_Session: return .Older
	case .Host_Item:      return .Hosts
	case .Agent_Item:     return .Agents
	}
	return .Actions
}

cmd_layout_build :: proc(entries: []Cmd_Entry) {
	L := &g_cmd_layout
	if n := min(len(entries), len(L.row_y)); n != L.count do L.count, L.wheel_sel = n, 0
	L.hdr_count = 0
	y: f32 = 0
	prev := Cmd_Section.Actions
	for i in 0 ..< L.count {
		sec := entries[i].kind == .Folder_Path ? folder_entry_section(entries[i]) : cmd_entry_section(entries[i].kind)
		if sec != .Agents && (i == 0 || sec != prev) {
			if L.hdr_count < len(L.hdr_y) {
				L.hdr_y[L.hdr_count] = y
				L.hdr_sec[L.hdr_count] = sec
				L.hdr_count += 1
			}
			y += CMD_HDR_H
		}
		L.row_y[i] = y
		y += CMD_ROW_H
		prev = sec
	}
	L.content_h = y
	L.scroll = clamp(L.scroll, 0, max(0, L.content_h - cmd_list_height()))
}

cmd_list_height :: proc() -> f32 {
	ruled := active_skin_spec().list_style == .Ruled
	if g_cmd_layout.count == 0 do return ruled ? CMD_ROW_H * 2 : CMD_ROW_H
	return min(g_cmd_layout.content_h, ruled ? CMD_HDR_H + CMD_ROW_H * 9 : CMD_LIST_MAX_H) // ruled: whole rows
}

// The whole palette: the bar, the list, and room for the lower corners.
cmd_panel_height :: proc() -> f32 {
	return skin_palette_list_top() + cmd_list_height() + (active_skin_spec().list_style == .Ruled ? 10.0 : 18.0)
}

cmd_list_rect :: proc(cmd_r: Rect) -> Rect {
	return skin_palette_clip(Rect{cmd_r.x, cmd_r.y + skin_palette_list_top(), cmd_r.w, cmd_list_height()})
}

cmd_row_rect :: proc(cmd_r: Rect, i: int) -> Rect {
	y := (i >= 0 && i < g_cmd_layout.count) ? g_cmd_layout.row_y[i] : f32(i) * CMD_ROW_H
	if active_skin_spec().list_style == .Ruled do y += 1 // the middle of its band
	return Rect{cmd_r.x + 8, cmd_r.y + skin_palette_list_top() + y - g_cmd_layout.scroll, cmd_r.w - 16, 32}
}

// Row is (at least half) inside the visible list: drawable and clickable.
cmd_row_visible :: proc(cmd_r: Rect, i: int) -> bool {
	r := cmd_row_rect(cmd_r, i)
	top := cmd_r.y + skin_palette_list_top()
	bot := top + cmd_list_height()
	mid := r.y + r.h * 0.5
	return mid >= top && mid <= bot
}

// Keeps the selected row (and its section header, when it is first) in view.
cmd_layout_follow :: proc(sel: int) {
	L := &g_cmd_layout
	if sel < 0 || sel >= L.count || L.wheel_sel == sel + 1 do return
	L.wheel_sel = 0
	vis_h := cmd_list_height()
	top := L.row_y[sel]
	if sel == 0 || (sel > 0 && L.row_y[sel] - L.row_y[sel - 1] > CMD_ROW_H + 0.5) do top -= CMD_HDR_H
	bot := L.row_y[sel] + CMD_ROW_H
	if top < L.scroll do L.scroll = top
	if bot > L.scroll + vis_h do L.scroll = bot - vis_h
	L.scroll = clamp(L.scroll, 0, max(0, L.content_h - vis_h))
}

cmd_layout_scroll_by :: proc(dy: f32) {
	L := &g_cmd_layout
	L.scroll = clamp(L.scroll + dy, 0, max(0, L.content_h - cmd_list_height()))
}

// The row under a point, or -1.
cmd_row_at :: proc(cmd_r: Rect, x, y: f32) -> int {
	for i in 0 ..< g_cmd_layout.count do if cmd_row_visible(cmd_r, i) && rect_contains(cmd_row_rect(cmd_r, i), x, y) do return i
	return -1
}

// A wheel scroll at (x, y). Returns the row to select: the one that came under the pointer, or, when it
// is over none (the field, a section's name), the old one or the nearest still in view.
cmd_layout_wheel :: proc(cmd_r: Rect, x, y, dy: f32, sel: int) -> int {
	cmd_layout_scroll_by(-dy)
	at := cmd_row_at(cmd_r, x, y)
	if at < 0 do at = cmd_layout_visible_sel(cmd_r, sel)
	g_cmd_layout.wheel_sel = at + 1
	return at
}

// After a wheel scroll: the selection moves to the nearest row still fully in view.
cmd_layout_visible_sel :: proc(cmd_r: Rect, sel: int) -> int {
	L := &g_cmd_layout
	if L.count == 0 do return -1
	top := cmd_r.y + skin_palette_list_top()
	bot := top + cmd_list_height()
	full :: proc(cmd_r: Rect, i: int, top, bot: f32) -> bool {
		r := cmd_row_rect(cmd_r, i)
		return r.y >= top - 0.5 && r.y + r.h <= bot + 0.5
	}
	s := clamp(sel, 0, L.count - 1)
	if full(cmd_r, s, top, bot) do return s
	if cmd_row_rect(cmd_r, s).y < top {
		for i in s ..< L.count do if full(cmd_r, i, top, bot) do return i
	} else {
		for i := s; i >= 0; i -= 1 do if full(cmd_r, i, top, bot) do return i
	}
	return s
}

cmd_section_label :: proc(sec: Cmd_Section, loc: Locale) -> string {
	switch sec {
	case .Actions:  return tr(loc, .Cmd_Actions)
	case .Threads:  return tr(loc, .Search_Sec_Threads)
	case .Messages: return tr(loc, .Search_Sec_Messages)
	case .Older:    return tr(loc, .Search_Sec_Older)
	case .Folder_Projects: return tr(loc, .Folder_Sec_Projects)
	case .Folder_Recent:   return tr(loc, .Folder_Sec_Recent)
	case .Folder_Results:  return tr(loc, .Folder_Chip)
	case .Hosts:           return rtr(loc, .Chip)
	case .Agents: // the field's own label says it
	}
	return ""
}

draw_cmd_section_headers :: proc(dl: ^Draw_List, cmd_r: Rect, th: ^Theme, loc: Locale) {
	L := &g_cmd_layout
	for i in 0 ..< L.hdr_count {
		y := cmd_r.y + skin_palette_list_top() + L.hdr_y[i] - L.scroll
		hr := Rect{cmd_r.x + 20, y, cmd_r.w - 40, CMD_HDR_H - 2}
		skin_draw_palette_section(dl, cmd_section_label(L.hdr_sec[i], loc), Rect{cmd_r.x, y, cmd_r.w, CMD_HDR_H}, hr, th)
	}
}

// Single line with highlighted ranges; clipped to `max_w`.
draw_highlighted_line :: proc(dl: ^Draw_List, text: string, hl: [][2]u16, x: f32, box: Rect, max_w, size_pt: f32, base, strong: Color) {
	if len(text) == 0 || max_w <= 0 do return
	old := clip_push(dl, Rect{x, box.y, max_w, box.h})
	defer dl.clip = old
	baseline := box.y + box.h * 0.5 + size_pt * 0.35
	cx := x
	pos := 0
	for r in hl {
		s, e := clamp(int(r[0]), pos, len(text)), clamp(int(r[1]), pos, len(text))
		if s > pos do cx += draw_text(dl, text[pos:s], cx, baseline, size_pt, base, .Regular)
		if e > s do cx += draw_text(dl, text[s:e], cx, baseline, size_pt, strong, .Medium)
		pos = max(pos, e)
		if cx > x + max_w do return
	}
	if pos < len(text) do draw_text(dl, text[pos:], cx, baseline, size_pt, base, .Regular)
}

// "Messages" / "Older sessions" row: icon, highlighted snippet, then title and age on the right.
draw_search_cmd_row :: proc(dl: ^Draw_List, e: Cmd_Entry, ir: Rect, sel: bool, th: ^Theme) {
	h: ^Search_Hit
	if e.kind == .Open_Message {
		if e.search_idx < 0 || e.search_idx >= g_search.results.msg_count do return
		h = &g_search.results.msgs[e.search_idx]
		draw_chat_icon(dl, ir.x + 16, ir.y + 16, sel ? th.text : th.text_muted, 13.0)
	} else {
		if e.search_idx < 0 || e.search_idx >= g_search.older_shown do return
		h = &g_search.results.older[e.search_idx]
		lid: Logo_Kind = search_source_is_claude(h.source) ? .Claude : (h.source == SRC_GEMINI_HISTORY ? .Gemini : (h.source == SRC_OPENCODE ? .OpenCode : .Codex))
		draw_agent_logo(dl, lid, ir.x + 16, ir.y + 16, 12.5, skin_palette_logo_tint(lid, sel, th))
	}
	age_buf: [16]u8
	age := format_relative_age(age_buf[:], diri_now_unix(), h.ts)
	age_w := len(age) > 0 ? measure_text(age, 11.0, .Regular) : 0
	if len(age) > 0 do draw_text_right(dl, age, ir, 12, 11.0, th.text_muted, .Regular)
	title := hit_title(h)
	show_title := len(title) > 0 && !(e.kind == .Resume_Session && h.kind == DOC_TITLE)
	title_w: f32 = 0
	if show_title {
		title_w = min(measure_text(title, 11.0, .Regular), ir.w * 0.32)
		tx := ir.x + ir.w - 12 - age_w - (len(age) > 0 ? 10 : 0) - title_w
		draw_text_ellipsized(dl, title, tx, ir, title_w, 11.0, th.text_muted, .Regular)
	}
	right := age_w + (len(age) > 0 ? 10 : 0) + title_w + (show_title ? 14 : 0) + 12
	label_x := ir.x + 32
	max_w := max(0, ir.w - (label_x - ir.x) - right)
	snip := hit_snip(h)
	if len(snip) == 0 do snip = title
	draw_highlighted_line(dl, snip, h.hl[:h.hl_count], label_x, ir, max_w, 13.0, sel ? th.text : th.text_secondary, th.text)
}

// ── Opening results ───────────────────────────────────────────────────────────

search_open_message :: proc(app: ^App_State, i: int) {
	if i < 0 || i >= g_search.results.msg_count do return
	h := &g_search.results.msgs[i]
	ai := search_agent_index_by_id(app, hit_key(h))
	if ai < 0 {
		journal_gui_reopen(app, hit_key(h))
		return
	}
	select_agent(app, ai)
	g_search.jump_active = true
	g_search.jump_tid_len = set_buf(g_search.jump_tid[:], hit_key(h))
	g_search.jump_idx = h.idx
	g_search.jump_y = -1
	g_search.jump_until = app.elapsed_sec + 2.0
}

// Chat renderer: records the document y of the message a search result points at.
search_note_msg_y :: #force_inline proc(mi: int, doc_y: f32) {
	if g_search.jump_active && mi == g_search.jump_idx do g_search.jump_y = doc_y
}

// The found message was placed this frame: nothing may move before the jump uses it.
search_jump_found :: proc() -> bool {
	return g_search.jump_active && g_search.jump_y >= 0
}

// Chat renderer, after layout: scrolls the thread so the found message sits at the top.
search_apply_pending_jump :: proc(app: ^App_State, tid: string, vp_h: f32) -> bool {
	if !g_search.jump_active || tid != string(g_search.jump_tid[:g_search.jump_tid_len]) do return false
	if g_search.jump_y < 0 { // not laid out yet
		if ti := store_find_thread(&app.client.state, tid); ti >= 0 && g_search.jump_idx < len(app.client.state.threads[ti].messages) {
			chat_open_reach(&app.client.state.threads[ti], g_search.jump_idx)
			return true
		}
		return false
	}
	g_search.jump_active = false
	max_off := max(0.0, app.chat_scroll.content_h - vp_h)
	target := clamp(g_search.jump_y - 16.0, 0.0, max_off)
	chat_follow_show(app, target, target >= max_off - 0.5) // chat_follow.odin
	return true
}

search_safe_id :: proc(sid: string) -> string {
	buf := make([]u8, min(len(sid), 60), context.temp_allocator)
	for i in 0 ..< len(buf) {
		ch := sid[i]
		ok := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_'
		buf[i] = ok ? ch : '-'
	}
	return string(buf)
}

search_find_pending_agent :: proc(app: ^App_State) -> int {
	tid := string(g_search.pending_open_tid[:g_search.pending_open_len])
	sid := string(g_search.pending_open_sid[:g_search.pending_open_slen])
	if ai := search_agent_index_by_id(app, tid); ai >= 0 do return ai
	if len(sid) > 0 {
		for &th in app.client.state.threads {
			if th.claude_sid == sid || th.codex_sid == sid || th.gemini_sid == sid || th.grok_sid == sid || th.acp_sid == sid {
				return search_agent_index_by_id(app, th.id)
			}
		}
	}
	return -1
}

search_source_is_claude :: proc(source: int) -> bool {
	return source == SRC_CLAUDE || source == SRC_CLAUDE_HISTORY
}

// "Older sessions" Enter: open its Diri thread, or create one that resumes it.
search_resume_session :: proc(app: ^App_State, i: int) {
	if i < 0 || i >= g_search.older_shown do return
	search_resume_hit(app, &g_search.results.older[i])
}

search_resume_tid :: proc(h: ^Search_Hit) -> string {
	return fmt.tprintf("rs-%s", search_safe_id(hit_key(h)))
}

// Brings a Claude Code / Codex session back as a Diri chat thread (also used by ⌘Y history).
search_resume_hit :: proc(app: ^App_State, h: ^Search_Hit) {
	if g_search.resume_in_flight do return
	sid := hit_key(h)
	if d1_open_conversation(app, sid) do return // diri1_rows.odin: Diri 1.0's sessions are terminals
	g_search.pending_open_note = false
	g_search.pending_open_len = set_buf(g_search.pending_open_tid[:], search_resume_tid(h))
	g_search.pending_open_slen = set_buf(g_search.pending_open_sid[:], sid)
	g_search.pending_open_until = app.elapsed_sec + 10.0
	if ai := search_find_pending_agent(app); ai >= 0 {
		g_search.pending_open_len = 0
		select_agent(app, ai)
		return
	}
	g_search.resume_in_flight = true
	g_search.resume_hit = h^
	diri_os_dispatch_async_bg(search_bg_resume_work, search_bg_resume_done, nil)
}

search_bg_resume_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	h := &g_search.resume_hit
	cwd := hit_cwd(h)
	if h.resumable {
		if h.source == SRC_OPENCODE {
			msgs, tcwd, tmod := opencode_read_conversation(hit_path(h), hit_key(h))
			g_search.resume_msgs = msgs
			if len(cwd) == 0 && len(tcwd) > 0 do cwd = strings.clone(tcwd, context.temp_allocator)
			delete(tcwd)
			g_search.resume_model = tmod
		} else {
			msgs, tcwd := transcript_read_conversation(hit_path(h), h.source, sid = hit_key(h))
			g_search.resume_msgs = msgs
			if len(cwd) == 0 && len(tcwd) > 0 do cwd = strings.clone(tcwd, context.temp_allocator)
			delete(tcwd)
		}
	} else {
		g_search.resume_msgs = search_db_session_prompts(g_search.reader, hit_key(h))
	}
	g_search.resume_cwd = strings.clone(cwd)
	if len(cwd) > 1 && path_abs(cwd) {
		root := resolve_canonical_repo_root(cwd)
		name_buf: [96]u8
		nn := resolve_project_display_name(root, name_buf[:])
		g_search.resume_gpath = strings.clone(root)
		g_search.resume_gname = strings.clone(string(name_buf[:nn]))
	}
}

search_bg_resume_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	h := &g_search.resume_hit
	provider := search_source_is_claude(h.source) ? "claude" : "codex"
	sid := h.resumable ? hit_key(h) : ""
	if h.source == SRC_GEMINI_HISTORY { // agy resumes by conversation id while its transcript exists
		provider = "gemini"
		if h.path_len > 0 do sid = hit_key(h)
	} else if h.source == SRC_OPENCODE {
		provider = "opencode"
		if h.path_len > 0 do sid = hit_key(h)
	}
	title := hit_title(h)
	// Its own id, not the one waiting to be shown: another session may have been opened while this one was read.
	tid := search_resume_tid(h)
	_ = daemon_client_resume_session(&g_app.client, tid, provider, sid, title, g_search.resume_cwd, g_search.resume_gname, g_search.resume_gpath, g_search.resume_msgs[:], g_search.resume_model)
	if string(g_search.pending_open_tid[:g_search.pending_open_len]) == tid do g_search.pending_open_until = g_app.elapsed_sec + 10.0
	for m in g_search.resume_msgs do delete(m.text)
	delete(g_search.resume_msgs)
	g_search.resume_msgs = nil
	delete(g_search.resume_cwd)
	delete(g_search.resume_gpath)
	delete(g_search.resume_gname)
	delete(g_search.resume_model)
	g_search.resume_cwd, g_search.resume_gpath, g_search.resume_gname, g_search.resume_model = "", "", "", ""
	g_search.resume_in_flight = false
	diri_os_request_render()
}

// ── Daemon protocol: {"op":"resume_session", ...} ─────────────────────────────

daemon_client_resume_session :: proc(c: ^Daemon_Client, thread_id, provider, sid, title, cwd, group_name, group_path: string, msgs: []Imported_Msg, model := "") -> bool {
	// Keep the newest turns within the payload cap.
	first := len(msgs)
	total := 0
	for first > 0 && total + len(msgs[first - 1].text) <= SEARCH_RESUME_MAX_BYTES {
		total += len(msgs[first - 1].text)
		first -= 1
	}
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"resume_session\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, ",\"provider\":")
	json_write_str(&sb, provider)
	strings.write_string(&sb, ",\"sid\":")
	json_write_str(&sb, sid)
	strings.write_string(&sb, ",\"title\":")
	json_write_str(&sb, title)
	strings.write_string(&sb, ",\"cwd\":")
	json_write_str(&sb, cwd)
	strings.write_string(&sb, ",\"group_name\":")
	json_write_str(&sb, group_name)
	strings.write_string(&sb, ",\"group_path\":")
	json_write_str(&sb, group_path)
	if len(model) > 0 {
		strings.write_string(&sb, ",\"model\":")
		json_write_str(&sb, model)
	}
	strings.write_string(&sb, ",\"messages\":[")
	for m, i in msgs[first:] {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, m.from_user ? "{\"from_user\":true,\"text\":" : "{\"from_user\":false,\"text\":")
		json_write_str(&sb, m.text)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return daemon_client_write_line(c, strings.to_string(sb))
}

resume_provider :: proc(provider: string) -> Agent_Provider {
	return provider == "codex" ? .Codex : (provider == "gemini" ? .Gemini : ((provider == "grok" || provider == "grok-build" || provider == "cursor") ? .Grok : (provider == "opencode" ? .Acp : .Claude)))
}

// The project at `group_path`, added when there is none: merged by path like import_onboarding, so
// existing threads keep their group. -1 = no folder.
resume_group_for :: proc(st: ^Store_State, group_path, group_name: string) -> int {
	gpath := strings.trim_right(group_path, "/")
	if len(gpath) < 2 do return -1
	for &g, gi in st.groups do if strings.trim_right(g.path, "/") == gpath do return gi
	gname := len(group_name) > 0 ? group_name : gpath[strings.last_index_byte(gpath, '/') + 1:]
	append(&st.groups, Store_Group{name = strings.clone(gname), path = strings.clone(gpath)})
	return len(st.groups) - 1
}

// The session's own model when Diri has it, else the default for its provider. Borrowed.
resume_model_for :: proc(st: ^Store_State, provider: string, prov: Agent_Provider, model_in: string) -> string {
	models_ensure_catalog()
	model := strings.trim_space(model_in)
	if provider == "opencode" do return strings.has_prefix(model, "acp:opencode") ? model : "acp:opencode"
	if len(model) > 0 && model_spec_by_id(model).provider == prov do return model
	model = st.prefs.default_model
	if len(model) > 0 && model_spec_by_id(model).provider == prov do return model
	for m in model_catalog_slice() do if m.provider == prov do return m.id
	if def := model_cli_default_id(prov); len(def) > 0 do return def
	return model_default_id()
}

// Creates a chat thread carrying the session's native id, so the next prompt runs
// `claude --resume <sid>` / `codex exec resume <sid>`. Idempotent per thread id and sid;
// returns the existing or created thread id (borrowed from d.state.threads), or "".
daemon_resume_session_create :: proc(d: ^Daemon, tid_in, provider, sid_in, title_in, cwd, group_name, group_path: string, msgs: []Imported_Msg, model_in := "") -> string {
	tid := strings.trim_space(tid_in)
	if len(tid) == 0 || len(tid) > 63 do return ""
	sid := strings.trim_space(sid_in)
	for &th in d.state.threads {
		if th.closed_bg do continue
		if th.id == tid do return th.id
		if len(sid) > 0 && (th.claude_sid == sid || th.codex_sid == sid || th.gemini_sid == sid || th.grok_sid == sid || th.acp_sid == sid) do return th.id
	}
	prov := resume_provider(provider)

	gidx := resume_group_for(&d.state, group_path, group_name)
	model := resume_model_for(&d.state, provider, prov, model_in)

	title := strings.trim_space(title_in)
	if len(title) == 0 do title = prov == .Claude ? "Claude session" : (prov == .Gemini ? "Gemini session" : (prov == .Grok ? "Grok Build session" : (provider == "opencode" ? "OpenCode session" : "Codex session")))
	th := Store_Thread{
		id         = strings.clone(tid),
		kind       = .Chat,
		group_idx  = gidx,
		title      = strings.clone(title),
		cwd        = strings.clone(cwd),
		model_id   = strings.clone(model),
		updated_at = diri_now_unix(),
	}
	if len(sid) > 0 {
		th.last_provider = prov
		if prov == .Claude {
			th.claude_sid = strings.clone(sid)
		} else if prov == .Gemini {
			th.gemini_sid = strings.clone(sid)
		} else if prov == .Grok {
			th.grok_sid = strings.clone(sid)
		} else if provider == "opencode" {
			th.acp_agent = strings.clone("acp:opencode")
			th.acp_sid = strings.clone(sid)
		} else {
			th.codex_sid = strings.clone(sid)
		}
	}
	for m in msgs {
		if len(m.text) == 0 do continue
		sm := Store_Message{from_user = m.from_user, text = strings.clone(m.text)}
		if !m.from_user do sm.model_id = strings.clone(model)
		append(&th.messages, sm)
	}
	inject_at(&d.state.threads, 0, th)
	daemon_save_state(d)
	daemon_broadcast_state(d)
	return d.state.threads[0].id
}

daemon_handle_resume_session :: proc(d: ^Daemon, obj: json.Object) {
	msgs := make([dynamic]Imported_Msg, 0, 16, context.temp_allocator)
	if mv, ok := obj["messages"]; ok {
		if arr, is_a := mv.(json.Array); is_a {
			for item in arr {
				mo, is_o := item.(json.Object)
				if !is_o do continue
				txt := json_obj_str(mo, "text", "")
				if len(txt) == 0 do continue
				append(&msgs, Imported_Msg{from_user = json_obj_bool(mo, "from_user", false), text = txt})
			}
		}
	}
	_ = daemon_resume_session_create(
		d,
		json_obj_str(obj, "thread_id", ""),
		json_obj_str(obj, "provider", "claude"),
		json_obj_str(obj, "sid", ""),
		json_obj_str(obj, "title", ""),
		json_obj_str(obj, "cwd", ""),
		json_obj_str(obj, "group_name", ""),
		json_obj_str(obj, "group_path", ""),
		msgs[:],
		json_obj_str(obj, "model", ""),
	)
}

// Opening search takes in what hundreds of agents have written so far, all of them, over as many
// passes as it needs; while it is closed their replies wait.
@(test)
test_search_takes_every_unfinished_reply_when_it_opens :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	threads := &app.client.state.threads
	defer {
		for &th in threads do store_thread_destroy(&th)
		delete(threads^)
		search_job_clear(&g_search.idx_job)
		delete(g_search.idx_job.threads)
		delete(g_search.idx_job.deleted)
		g_search.idx_job = {}
		for k, sig in g_search.sigs {
			delete(sig.title)
			delete(k)
		}
		delete(g_search.sigs)
		g_search.sigs = nil
		g_search.idx_more, g_search.idx_at, g_search.idx_live_left = false, 0, 0
	}
	for i in 0 ..< 500 {
		th := Store_Thread{id = fmt.aprintf("t%d", i), title = strings.clone("Chat"), running = true}
		append(&th.messages, Store_Message{from_user = true, text = strings.clone("go")}, Store_Message{text = strings.clone("so far")})
		append(threads, th)
	}
	passes :: proc(app: ^App_State) -> (n: int) {
		for n = 1; n < 20; n += 1 {
			_ = search_collect_index_job(app)
			for &th in app.client.state.threads { // the agents go on writing
				m := &th.messages[len(th.messages) - 1]
				old := m.text
				m.text = strings.concatenate({old, "."})
				delete(old)
			}
			if !g_search.idx_more do break
		}
		return
	}
	count :: proc(msgs: int) -> (n: int) {
		for _, sig in g_search.sigs do if sig.msg_count == msgs do n += 1
		return
	}
	testing.expect(t, passes(app) < 20)
	testing.expect_value(t, count(1), 500) // the prompts, not what is being written
	g_search.idx_live_left, g_search.idx_more = len(threads), true
	testing.expect(t, passes(app) < 20)
	testing.expect_value(t, count(2), 500)

	th := &threads[0] // the prompt was edited: one message less, and an agent at it again
	store_message_destroy(&th.messages[1])
	store_message_destroy(&th.messages[0])
	resize(&th.messages, 0)
	append(&th.messages, Store_Message{text = strings.clone("new")})
	_ = passes(app)
	testing.expect_value(t, g_search.sigs["t0"].msg_count, 0)
}
