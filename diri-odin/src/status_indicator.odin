package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

// ── Unified thread status indicator ─────────────────────────────────────────
// One status per thread, one visual per status. Every surface that shows a thread's state (sidebar
// rows, split pills, the command palette) resolves it with `resolve_thread_status` and draws it with
// `draw_status_indicator`, so a row can never stack a spinner, a dot and a check on top of each other.
//
// Precedence:
//   Pending approval > Awaiting input > Working > Connecting > Failed > Plan ready > Completed (unread)
//
// Unread: a thread is unread when its last run completed after the
// user last viewed it. `last_viewed_at` lives app-side in ~/.diri-odin/ui-state.json, never in the
// daemon's state.json.

Thread_Status :: enum u8 {
	Idle,
	Pending_Approval,
	Awaiting_Input,
	Working,
	Connecting,
	Failed,
	Plan_Ready,
	Completed,
	Left_On, // nothing to read, but a command it started still runs
}

Thread_Status_Facts :: struct {
	pending_approval: bool,
	awaiting_input:   bool,
	working:          bool,
	connecting:       bool,
	failed_unseen:    bool,
	plan_ready:       bool,
	completed_unread: bool,
	left_on:          bool,
}

thread_status_from_facts :: proc(f: Thread_Status_Facts) -> Thread_Status {
	if f.pending_approval do return .Pending_Approval
	if f.awaiting_input do return .Awaiting_Input
	if f.working do return .Working
	if f.connecting do return .Connecting
	if f.failed_unseen do return .Failed
	if f.plan_ready do return .Plan_Ready
	if f.completed_unread do return .Completed
	if f.left_on do return .Left_On
	return .Idle
}

// A completed run is unread when it finished after the last visit. A thread that has never been
// visited has no unread completion, so boot never floods the list.
thread_completion_unread :: proc(completed_at, last_viewed_at: i64) -> bool {
	if completed_at <= 0 || last_viewed_at <= 0 do return false
	return completed_at > last_viewed_at
}

// A failed run stays visible until the user looks at it; never visited counts as unseen.
thread_failure_unseen :: proc(failed_at, last_viewed_at: i64) -> bool {
	if failed_at <= 0 do return false
	if last_viewed_at <= 0 do return true
	return failed_at > last_viewed_at
}

// Where the row's turn is.
Turn_State :: enum u8 {
	Idle,
	Connecting, // sent, not started yet (a queued message)
	Working,
	Answering, // working on the last message typed, not on what subagents brought back (thread_answering)
}

// What finished here since the last visit.
Unread :: enum u8 {
	No,
	Reply,
	Marked, // "Mark as unread": stays until the next visit or turn, even on screen
}

thread_turn :: proc(dt: ^Store_Thread) -> Turn_State {
	if dt.running do return thread_answering(dt) ? .Answering : .Working
	if dt.background && !dt.only_commands do return .Working // a commands-only wait is over for the agent
	if dt.elsewhere do return .Working // in T3 Code (t3_import.odin)
	return len(dt.queued) > 0 ? .Connecting : .Idle
}

row_working :: proc(a: ^Agent_Thread) -> bool {
	return a.turn == .Working || a.turn == .Answering
}

// Pure on Agent_Thread fields that the daemon/terminal sync already maintains: no store scans, no
// allocation, safe to call per row per frame.
resolve_thread_status :: proc(app: ^App_State, agent_idx: int) -> Thread_Status {
	if agent_idx < 0 || agent_idx >= app.agent_count do return .Idle
	return resolve_agent_status(&app.agents[agent_idx])
}

resolve_agent_status :: proc(a: ^Agent_Thread) -> Thread_Status {
	f: Thread_Status_Facts
	switch row_kind(a) {
	case .Chat:
		f.pending_approval = a.needs_attention
		f.failed_unseen = thread_failure_unseen(a.status_failed_at, a.last_viewed_at) || (a.unread == .Marked && a.status_failed_at > 0)
		f.left_on = a.left_on
	case .Terminal:
		f.connecting = row_terminal(a).wt_pending
		// Terminal reducer: OSC 9;4 error/paused or an unread desktop notification wants the user.
		f.awaiting_input = a.needs_attention
		f.failed_unseen = a.status_failed_at > 0 // non-zero exit, cleared when seen (terminal_names.odin)
	case .Browser, .Phone, .Note, .Diff, .Plugin:
	}
	f.working = row_working(a)
	f.connecting ||= a.turn == .Connecting
	f.completed_unread = a.unread != .No
	return thread_status_from_facts(f)
}

thread_status_animates :: proc(s: Thread_Status) -> bool {
	return s == .Working || s == .Connecting
}

// Draws the single indicator centered at (cx, cy) inside a ~14 pt slot. Returns true while animating.
// `scale` sizes the static dots; the working mark is one size everywhere (mark_patterns.odin).
draw_status_indicator :: proc(dl: ^Draw_List, status: Thread_Status, cx, cy: f32, th: ^Theme, elapsed_sec: f64, emphasized := false, scale: f32 = 1.0, ink: ^Row_Ink = nil) -> bool {
	dot :: proc(dl: ^Draw_List, cx, cy, d: f32, c: Color) {
		draw_rect(dl, Rect{cx - d * 0.5, cy - d * 0.5, d, d}, c, d * 0.5)
	}
	d := 7.0 * scale
	switch status {
	case .Idle:
		return false
	case .Working:
		draw_working_mark(dl, cx, cy, elapsed_sec, row_ink(ink, emphasized ? th.text : th.text_secondary))
		return false // animated by Core Animation, or by frames if it can't be (ca_marks.odin)
	case .Connecting:
		c := th.text_muted
		c[3] *= 0.8
		draw_working_mark(dl, cx, cy, elapsed_sec, row_ink(ink, c), 0.55)
		return false
	case .Pending_Approval, .Awaiting_Input, .Plan_Ready:
		dot(dl, cx, cy, d, th.status_waiting)
	case .Failed:
		dot(dl, cx, cy, d, th.dark ? rgba_hex(0xF87171) : rgba_hex(0xDC2626))
	case .Completed:
		dot(dl, cx, cy, d, th.status_active)
	case .Left_On:
		draw_left_on_mark(dl, cx, cy, row_ink(ink, emphasized ? th.text : th.text_secondary), 0)
	}
	return false
}

// ── App-side view state (~/.diri-odin/ui-state.json) ────────────────────────

Ui_Thread_View :: struct {
	last_viewed_at: i64,
	forced_unread:  bool,
	// Sidebar triage (sidebar_g.odin), every session kind. 0 = unset. Times are unix seconds.
	snoozed_until:   i64,  // SBG_INDEFINITE = until woken by hand
	snoozed_at:      i64,
	snooze_q:        bool, // it already asked for input when snoozed: only a new question wakes it
	woke_at:         i64,  // when the snooze ended on its own (timer or raised hand)
	viewed_at:       i64,  // last visit, any kind (clears Woke)
	settled_at:      i64,
	settled_working: bool, // settled mid-run: only the NEXT run un-settles it
	unsettled_at:    i64,
	ord:             i64,  // place among its neighbours once dragged (sidebar_order.odin)
}

Ui_View_Store :: struct {
	entries:     map[string]Ui_Thread_View, // keys owned (heap)
	path:        string,                    // empty = in-memory only (tests, perf replay)
	writing:     bool,
	write_again: bool,
	// What an earlier build filed under a number of 1.0's sessions, by the place in its list, until
	// that list has been read again (diri1_earlier.odin).
	imported:    map[int]Ui_Thread_View,
	imported_at: i64, // when that build last wrote the file
	imported_n:  int, // places counted so far
}

ui_view_default_path :: proc() -> string {
	return fmt.aprintf("%s/ui-state.json", diri_ensure_data_dir())
}

ui_view_get :: proc(s: ^Ui_View_Store, id: string) -> (Ui_Thread_View, bool) {
	if len(id) == 0 do return {}, false
	v, ok := s.entries[id]
	return v, ok
}

ui_view_put :: proc(s: ^Ui_View_Store, id: string, v: Ui_Thread_View) -> (changed: bool) {
	if len(id) == 0 do return false
	if s.entries == nil do s.entries = make(map[string]Ui_Thread_View, 64, runtime.heap_allocator())
	if old, ok := s.entries[id]; ok {
		if old == v do return false
		s.entries[id] = v
		return true
	}
	s.entries[strings.clone(id, runtime.heap_allocator())] = v
	return true
}

ui_view_parse :: proc(s: ^Ui_View_Store, data: []u8) {
	if root, _ := store_parse(.Ui_State, data); root != nil do ui_view_from_json(s, root)
}

ui_view_from_json :: proc(s: ^Ui_View_Store, root: json.Object) {
	threads, _ := root["threads"].(json.Object)
	for id, ev in threads do if eo, ok := ev.(json.Object); ok do _ = ui_view_put(s, id, ui_thread_view_from_json(eo))
	imported, _ := root["imported"].(json.Object)
	if len(imported) == 0 do return
	if s.imported == nil do s.imported = make(map[int]Ui_Thread_View, 16, runtime.heap_allocator())
	for place, ev in imported {
		eo := ev.(json.Object) or_continue
		if n, ok := strconv.parse_int(place, 10); ok do s.imported[n] = ui_thread_view_from_json(eo)
	}
	s.imported_at = json_obj_i64(root, "imported_at")
}

ui_thread_view_from_json :: proc(eo: json.Object) -> Ui_Thread_View {
	return Ui_Thread_View{
		last_viewed_at  = json_obj_i64(eo, "last_viewed_at", 0),
		forced_unread   = json_obj_bool(eo, "unread", false),
		snoozed_until   = json_obj_i64(eo, "snoozed_until", 0),
		snoozed_at      = json_obj_i64(eo, "snoozed_at", 0),
		snooze_q        = json_obj_bool(eo, "snooze_q", false),
		woke_at         = json_obj_i64(eo, "woke_at", 0),
		viewed_at       = json_obj_i64(eo, "viewed_at", 0),
		settled_at      = json_obj_i64(eo, "settled_at", 0),
		settled_working = json_obj_bool(eo, "settled_working", false),
		unsettled_at    = json_obj_i64(eo, "unsettled_at", 0),
		ord             = json_obj_i64(eo, "ord", 0),
	}
}

// Loads once at startup (small file, before the first daemon sync) and enables persistence.
ui_view_enable :: proc(app: ^App_State, path: string) {
	app.ui_view.path = path
	if root, _ := store_open(.Ui_State, path); root != nil do ui_view_from_json(&app.ui_view, root)
}

ui_view_serialize :: proc(app: ^App_State, sb: ^strings.Builder) {
	write_view :: proc(sb: ^strings.Builder, v: Ui_Thread_View) {
		fmt.sbprintf(sb, `{{"last_viewed_at":%d`, v.last_viewed_at)
		if v.forced_unread do strings.write_string(sb, `,"unread":true`)
		// Sidebar triage fields: written only when set, so older builds read the file unchanged.
		if v.snoozed_until != 0 do fmt.sbprintf(sb, `,"snoozed_until":%d`, v.snoozed_until)
		if v.snoozed_at != 0 do fmt.sbprintf(sb, `,"snoozed_at":%d`, v.snoozed_at)
		if v.snooze_q do strings.write_string(sb, `,"snooze_q":true`)
		if v.woke_at != 0 do fmt.sbprintf(sb, `,"woke_at":%d`, v.woke_at)
		if v.viewed_at != 0 do fmt.sbprintf(sb, `,"viewed_at":%d`, v.viewed_at)
		if v.settled_at != 0 do fmt.sbprintf(sb, `,"settled_at":%d`, v.settled_at)
		if v.settled_working do strings.write_string(sb, `,"settled_working":true`)
		if v.unsettled_at != 0 do fmt.sbprintf(sb, `,"unsettled_at":%d`, v.unsettled_at)
		if v.ord != 0 do fmt.sbprintf(sb, `,"ord":%d`, v.ord)
		strings.write_byte(sb, '}')
	}
	fmt.sbprintf(sb, `{{"version":%d,"threads":{{`, STORE_VERSION[.Ui_State])
	first := true
	for ai in 0 ..< app.agent_count {
		id := agent_id(&app.agents[ai])
		v, ok := ui_view_get(&app.ui_view, id)
		if !ok do continue
		if !first do strings.write_byte(sb, ',')
		first = false
		json_write_str(sb, id)
		strings.write_byte(sb, ':')
		write_view(sb, v)
	}
	for id, v in app.ui_view.entries { // a row still to come (diri1_rows.odin) keeps what was saved about it
		if !d1_rows_keeps(app, id) || find_agent_idx_by_id(app, id) >= 0 do continue
		if !first do strings.write_byte(sb, ',')
		first = false
		json_write_str(sb, id)
		strings.write_byte(sb, ':')
		write_view(sb, v)
	}
	strings.write_byte(sb, '}')
	if len(app.ui_view.imported) > 0 {
		fmt.sbprintf(sb, `,"imported_at":%d,"imported":{{`, app.ui_view.imported_at)
		first = true
		for place, v in app.ui_view.imported {
			if !first do strings.write_byte(sb, ',')
			first = false
			fmt.sbprintf(sb, `"%d":`, place)
			write_view(sb, v)
		}
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, "}\n")
}

Ui_View_Write_Job :: struct {
	path:  string,
	bytes: []u8,
}

ui_view_write_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	job := (^Ui_View_Write_Job)(p)
	if !store_may_write(job.path) do return // store_file.odin
	tmp := fmt.tprintf("%s.tmp", job.path)
	if os.write_entire_file(tmp, job.bytes) == nil {
		_ = os.rename(tmp, job.path)
	}
}

@(private = "file")
ui_view_write_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	job := (^Ui_View_Write_Job)(p)
	ha := runtime.heap_allocator()
	delete(job.path, ha)
	delete(job.bytes, ha)
	free(job, ha)
	g_app.ui_view.writing = false
	if g_app.ui_view.write_again {
		g_app.ui_view.write_again = false
		ui_view_save(&g_app)
	}
}

// Serializes on the main thread (a few KB) and writes off it. Writes never overlap.
ui_view_save :: proc(app: ^App_State) {
	if len(app.ui_view.path) == 0 do return
	if app.ui_view.writing {
		app.ui_view.write_again = true
		return
	}
	ha := runtime.heap_allocator()
	sb := strings.builder_make(0, 4096, context.temp_allocator)
	ui_view_serialize(app, &sb)
	job := new(Ui_View_Write_Job, ha)
	job.path = strings.clone(app.ui_view.path, ha)
	job.bytes = make([]u8, len(sb.buf), ha)
	copy(job.bytes, sb.buf[:])
	app.ui_view.writing = true
	diri_os_dispatch_async_bg(ui_view_write_work, ui_view_write_done, job)
}

// ── Sync hooks (called from main.odin) ──────────────────────────────────────

// Derives a chat row's status facts from its daemon thread. `viewed` = the user is looking at it now.
// Returns true when the stored view state changed (caller saves once per sync).
status_sync_chat :: proc(app: ^App_State, a: ^Agent_Thread, dt: ^Store_Thread, viewed: bool, first_boot: bool) -> (changed: bool) {
	id := dt.id
	working := thread_working(dt) && !dt.only_commands // what it left running isn't the agent at work
	a.left_on = !working && dt.only_commands
	// A message the agent read mid-turn (live_turns.odin) comes after the reply that answers it.
	has_reply_text := false
	for i := len(dt.messages) - 1; i >= max(dt.load_from, dt.blank, 1); i -= 1 {
		if !dt.messages[i].from_user {
			has_reply_text = true
			break
		}
	}
	a.turn = thread_turn(dt)
	a.status_failed_at = (!working && len(dt.last_error) > 0) ? dt.updated_at : 0
	// One that waits for another agent's reply goes on by itself: nothing to read yet (group_wait.odin).
	a.status_completed_at = (!working && len(dt.last_error) == 0 && has_reply_text && len(dt.waits_on) == 0) ? dt.updated_at : 0

	v, ok := ui_view_get(&app.ui_view, id)
	if !ok {
		// Boot: everything already on disk counts as seen. Threads that appear later (spawned children,
		// remote sessions) start "visited long ago" so their first completion shows as unread.
		v.last_viewed_at = first_boot ? max(dt.updated_at, 1) : 1
		changed |= ui_view_put(&app.ui_view, id, v)
	}
	if working && v.forced_unread {
		v.forced_unread = false
		changed |= ui_view_put(&app.ui_view, id, v)
	}
	if viewed && !v.forced_unread && !working {
		settled := max(a.status_completed_at, a.status_failed_at)
		if settled > v.last_viewed_at {
			v.last_viewed_at = settled
			changed |= ui_view_put(&app.ui_view, id, v)
		}
	}
	a.last_viewed_at = v.last_viewed_at
	switch {
	case working: // it isn't over
		a.unread = .No
	case v.forced_unread && max(a.status_completed_at, a.status_failed_at) > 0:
		a.unread = .Marked
	case dt.stopped: // the person stopped it: there is no answer to read
		a.unread = .No
	case thread_completion_unread(a.status_completed_at, v.last_viewed_at):
		a.unread = .Reply
	case:
		a.unread = .No
	}
	return
}

// User opened the thread: record the visit and drop any manual "unread" mark.
status_mark_viewed :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	a := &app.agents[idx]
	if row_kind(a) != .Chat do return
	id := agent_id(a)
	if len(id) == 0 do return
	now := diri_now_unix()
	v, _ := ui_view_get(&app.ui_view, id) // keep the sidebar triage fields
	v.last_viewed_at = max(now, a.status_completed_at, a.status_failed_at)
	v.forced_unread = false
	a.last_viewed_at = v.last_viewed_at
	a.unread = .No
	if ui_view_put(&app.ui_view, id, v) do ui_view_save(app)
}

status_can_mark_unread :: proc(app: ^App_State, idx: int) -> bool {
	if idx < 0 || idx >= app.agent_count do return false
	a := &app.agents[idx]
	if row_working(a) || a.unread != .No do return false
	switch row_kind(a) {
	case .Chat: // a reply, or an error not already showing as unseen
		return a.status_completed_at > 0 || (a.status_failed_at > 0 && !thread_failure_unseen(a.status_failed_at, a.last_viewed_at))
	case .Terminal:
		// An agent's turn ends at its prompt whether or not the row was opened or typed into since;
		// a shell has finished something only while its last command is done.
		if a.needs_attention do return false
		if row_term_agent(a) != .Shell do return true
		ts := app_term_for_agent(app, idx)
		return ts != nil && ts.status == .Done
	case .Browser, .Phone, .Note, .Diff, .Plugin:
	}
	return false
}

status_mark_unread :: proc(app: ^App_State, idx: int) {
	if !status_can_mark_unread(app, idx) do return
	a := &app.agents[idx]
	a.unread = .Marked
	if td := row_terminal(a); td != nil { // held until the next visit or turn (term_poll_row)
		td.seen_done = false
		return
	}
	v, _ := ui_view_get(&app.ui_view, agent_id(a))
	v.forced_unread = true
	if ui_view_put(&app.ui_view, agent_id(a), v) do ui_view_save(app)
}

// ── Tests ───────────────────────────────────────────────────────────────────

@(test)
test_thread_status_precedence_table :: proc(t: ^testing.T) {
	Row :: struct {
		f:    Thread_Status_Facts,
		want: Thread_Status,
	}
	all := Thread_Status_Facts{true, true, true, true, true, true, true, true}
	rows := [?]Row{
		{{}, .Idle},
		{all, .Pending_Approval},
		{{awaiting_input = true, working = true, connecting = true, failed_unseen = true, plan_ready = true, completed_unread = true}, .Awaiting_Input},
		{{working = true, connecting = true, failed_unseen = true, plan_ready = true, completed_unread = true}, .Working},
		{{connecting = true, failed_unseen = true, plan_ready = true, completed_unread = true}, .Connecting},
		{{failed_unseen = true, plan_ready = true, completed_unread = true}, .Failed},
		{{plan_ready = true, completed_unread = true}, .Plan_Ready},
		{{completed_unread = true}, .Completed},
		{{pending_approval = true, completed_unread = true}, .Pending_Approval},
		{{working = true, completed_unread = true}, .Working},
	}
	for r, i in rows {
		got := thread_status_from_facts(r.f)
		testing.expectf(t, got == r.want, "row %d: got %v want %v", i, got, r.want)
	}
}

@(test)
test_thread_status_unread_logic :: proc(t: ^testing.T) {
	// Completion after the last visit is unread; at or before it is read; never visited is not unread.
	testing.expect(t, thread_completion_unread(200, 100))
	testing.expect(t, !thread_completion_unread(100, 100))
	testing.expect(t, !thread_completion_unread(90, 100))
	testing.expect(t, !thread_completion_unread(200, 0))
	testing.expect(t, !thread_completion_unread(0, 100))
	// Failure: unseen until visited after it; never visited counts as unseen.
	testing.expect(t, thread_failure_unseen(200, 100))
	testing.expect(t, thread_failure_unseen(200, 0))
	testing.expect(t, !thread_failure_unseen(100, 150))
	testing.expect(t, !thread_failure_unseen(0, 0))
}

@(test)
test_thread_status_sync_and_mark_unread :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	defer {
		for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(app.ui_view.entries)
	}
	app.agent_count = 1
	a := &app.agents[0]
	a^ = Agent_Thread{}
	copy(a.id_buf[:], "t1"); a.id_len = 2

	dt := Store_Thread{id = "t1", updated_at = 1000}
	append(&dt.messages, Store_Message{from_user = true}, Store_Message{from_user = false})
	defer { delete(dt.messages) }

	// Boot: already-finished thread is seen.
	_ = status_sync_chat(app, a, &dt, false, true)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Idle)

	// A new run completes later while the user is elsewhere -> unread.
	dt.running = true
	_ = status_sync_chat(app, a, &dt, false, false)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Working)
	dt.running = false; dt.updated_at = 1500
	_ = status_sync_chat(app, a, &dt, false, false)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Completed)

	// Viewing clears it and persists the visit.
	status_mark_viewed(app, 0)
	_ = status_sync_chat(app, a, &dt, true, false)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Idle)
	v, _ := ui_view_get(&app.ui_view, "t1")
	testing.expect(t, v.last_viewed_at >= 1500)

	// Mark unread survives a sync even while viewed, until the next visit.
	status_mark_unread(app, 0)
	_ = status_sync_chat(app, a, &dt, true, false)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Completed)
	status_mark_viewed(app, 0)
	_ = status_sync_chat(app, a, &dt, true, false)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Idle)

	// Failure outranks completion; pending approval outranks everything.
	dt.last_error = "boom"; dt.updated_at = v.last_viewed_at + 10_000_000
	_ = status_sync_chat(app, a, &dt, false, false)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Failed)
	a.needs_attention = true
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Pending_Approval)

	// Queued but not yet running -> Connecting.
	a.needs_attention = false; dt.last_error = ""
	append(&dt.queued, Queued_Message{})
	defer delete(dt.queued)
	_ = status_sync_chat(app, a, &dt, false, false)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Connecting)

	// ui-state.json round trip.
	sb := strings.builder_make(context.temp_allocator)
	ui_view_serialize(app, &sb)
	other: Ui_View_Store
	ui_view_parse(&other, sb.buf[:])
	defer {
		for k in other.entries do delete(k, runtime.heap_allocator())
		delete(other.entries)
	}
	ov, ok := ui_view_get(&other, "t1")
	testing.expect(t, ok)
	testing.expect_value(t, ov.last_viewed_at, app.ui_view.entries["t1"].last_viewed_at)
}

@(test)
test_thread_turn_is_one_state :: proc(t: ^testing.T) {
	dt := Store_Thread{id = "t1", live_from = -1}
	defer {
		delete(dt.messages)
		delete(dt.queued)
	}
	testing.expect_value(t, thread_turn(&dt), Turn_State.Idle)
	append(&dt.queued, Queued_Message{})
	testing.expect_value(t, thread_turn(&dt), Turn_State.Connecting)
	dt.running = true
	testing.expect_value(t, thread_turn(&dt), Turn_State.Working)
	// Subagents still run above, and the newest message typed is being answered.
	append(&dt.messages, Store_Message{from_user = true}, Store_Message{}, Store_Message{from_user = true}, Store_Message{})
	dt.live_from = 1
	testing.expect_value(t, thread_turn(&dt), Turn_State.Answering)
	for s in Turn_State {
		a := Agent_Thread{turn = s}
		testing.expect_value(t, row_working(&a), s == .Working || s == .Answering)
	}
}

// A chat whose last turn ended in an error (a daemon restart marks a cut-off turn so) can be marked
// unread once the error was seen: it shows as failed until the next visit, then reads as before.
@(test)
test_thread_status_mark_failed_chat_unread :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	defer {
		for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(app.ui_view.entries)
	}
	app.active_agent = -1
	app.agent_count = 1
	a := &app.agents[0]
	a^ = Agent_Thread{}
	copy(a.id_buf[:], "t1"); a.id_len = 2
	dt := Store_Thread{id = "t1", updated_at = 1000, last_error = JOURNAL_INTERRUPTED}
	append(&dt.messages, Store_Message{from_user = true})
	defer delete(dt.messages)

	_ = status_sync_chat(app, a, &dt, false, false)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Failed)
	testing.expect(t, !status_can_mark_unread(app, 0), "an unseen error is unread already")
	status_mark_viewed(app, 0)
	_ = status_sync_chat(app, a, &dt, false, false)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Idle)

	_, right := sb_swipe_acts(app, 0, .Active)
	testing.expect_value(t, right, Sb_Swipe_Act.Mark_Unread)
	sb_swipe_run(app, 0, right)
	for viewed in ([]bool{false, true}) {
		_ = status_sync_chat(app, a, &dt, viewed, false)
		testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Failed)
	}
	_, right = sb_swipe_acts(app, 0, .Active)
	testing.expect_value(t, right, Sb_Swipe_Act.Mark_Read)
	mark_agent_seen(app, 0) // the next visit
	_ = status_sync_chat(app, a, &dt, true, false)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Idle)
	testing.expect(t, !app.ui_view.entries["t1"].forced_unread)

	// The phone's seen event arrives after the roster sync. Clear the dot immediately.
	status_mark_unread(app, 0)
	seen := make(json.Object, context.temp_allocator)
	seen["action"] = "seen"
	seen["id"] = "t1"
	phone_app_apply(app, seen)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Idle)
	testing.expect(t, !app.ui_view.entries["t1"].forced_unread)

	// A new turn replaces the manual mark even when the chat stays open.
	_ = status_sync_chat(app, a, &dt, true, false)
	status_mark_unread(app, 0)
	dt.running = true
	dt.last_error = ""
	append(&dt.messages, Store_Message{from_user = true}, Store_Message{from_user = false})
	testing.expect(t, status_sync_chat(app, a, &dt, true, false), "save the cleared mark")
	testing.expect(t, !app.ui_view.entries["t1"].forced_unread)
	dt.running = false
	dt.updated_at = a.last_viewed_at + 1
	_ = status_sync_chat(app, a, &dt, true, false)
	testing.expect_value(t, resolve_thread_status(app, 0), Thread_Status.Idle)
	resize(&dt.messages, 1)

	// A message the agent read mid-turn follows the reply that answers it: still a finished reply.
	dt.last_error = ""
	append(&dt.messages, Store_Message{from_user = false}, Store_Message{from_user = true})
	_ = status_sync_chat(app, a, &dt, false, false)
	testing.expect(t, a.status_completed_at > 0 && status_can_mark_unread(app, 0), "a steered turn has a reply")
	resize(&dt.messages, 1)

	// Nothing to read: a lone message with no reply and no error.
	dt.last_error = ""
	_ = status_sync_chat(app, a, &dt, false, false)
	testing.expect(t, !status_can_mark_unread(app, 0))
}
