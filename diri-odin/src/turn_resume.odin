package diri

// Crash-, reboot-, OOM-, and update-safe auto-resume for interrupted agent turns.
//
// While any chat turn is running, the daemon keeps a lightweight atomic 0600 journal
// (`interrupted_turns.json` alongside `state.json`, or under `DIRI_HOME` / `~/.diri-odin`).
// Normal completion or explicit Stop removes the entry immediately. Planned updates mark
// active entries `.Update` before exit; a reboot, OOM kill, crash, or power loss leaves them
// `.Running` on disk.
//
// On next daemon start, persisted entries are reconciled against genuinely live jobs:
// - Still-live jobs (e.g. adopted over a handoff, or app reconnect) are untouched.
// - Dead jobs transition to Interrupted (`.Update` or `.Unexpected`).
// - Eligible turns auto-resume with a bounded concurrency cap so reopening after an OOM
//   never launches dozens of agents at once.
// - Crash-loop protection pauses auto-resume after repeated unexpected kills within a short
//   window, showing a quiet inline notice with manual Resume and Dismiss actions.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

TURN_RESUME_JOURNAL_VERSION        :: 1
TURN_RESUME_JOURNAL_FILE           :: "interrupted_turns.json"
TURN_RESUME_STALE_SECS             :: i64(24 * 60 * 60) // 24 hours
TURN_RESUME_CRASH_LOOP_WINDOW_SECS :: i64(10 * 60)      // 10 minutes
TURN_RESUME_CRASH_LOOP_MAX         :: 2                 // pause once a turn hits >= 2 unexpected kills in window
TURN_RESUME_MAX_CONCURRENT         :: 3                 // bounded concurrency cap after reboot/OOM

TURN_RESUME_PROMPT_UPDATE     :: "Continue where you left off — Diri restarted to finish an update."
TURN_RESUME_PROMPT_STOPPED    :: "Continue where you left off."
TURN_RESUME_PROMPT_UNEXPECTED :: "Continue where you left off — this session was interrupted by a restart or crash. Check your current workspace state before repeating any finished work."

Turn_Journal_Reason :: enum u8 {
	Running,
	Update,
}

Interrupt_Reason :: enum u8 {
	None,
	Unexpected,
	Update,
}

Turn_Resume_Status :: enum u8 {
	None,
	Pending,
	Resumed,
	Paused,
}

Turn_Pause_Cause :: enum u8 {
	None,
	Disabled,
	Stale,
	Crash_Loop,
	Waiting_Input,
	Manual_Only,
}

Turn_Resume_Decision :: enum u8 {
	Skip,
	Auto_Resume,
	Pause,
}

Turn_Resume_Plan :: struct {
	decision:    Turn_Resume_Decision,
	reason:      Interrupt_Reason,
	pause_cause: Turn_Pause_Cause,
}

// One live turn persisted in interrupted_turns.json (never holds prompt text or secrets).
Active_Turn_Entry :: struct {
	session_id:           string,
	thread_id:            string,
	turn_id:              string,
	resume_id:            string,
	provider:             Agent_Provider,
	model_id:             string,
	cwd:                  string,
	host_id:              string,
	started_at_unix:      i64,
	updated_at_unix:      i64,
	reason:               Turn_Journal_Reason,
	resume_attempts:      int,
	last_resume_at_unix:  i64,
	was_waiting_approval: bool,
	was_waiting_question: bool,
}

// Per-thread state synced from daemon to app (persisted in state.json).
Thread_Turn_Resume :: struct {
	status:          Turn_Resume_Status,
	reason:          Interrupt_Reason,
	pause_cause:     Turn_Pause_Cause,
	interrupted_at:  i64,
	resumed_at:      i64,
	resume_attempts: int,
	last_resume_at:  i64,
	dismissed:       bool,
}

// Daemon-owned active-turn journal & bounded auto-resume scheduler.
Daemon_Turn_Resume :: struct {
	journal_path:  string,
	entries:       [dynamic]Active_Turn_Entry,
	pending:       [dynamic]Active_Turn_Entry, // eligible interrupted turns awaiting a concurrency slot
	active_resumed: [dynamic]string,           // thread IDs currently running an auto-resumed turn
	dispatching:   bool,                       // true while turn_resume_dispatch calls daemon_submit
	after_stop:    bool,                       // Resume after the person's own Stop: nothing was interrupted (turn_pages.odin)
	dispatch_hook: proc(d: ^Daemon, tidx: int, reason: Interrupt_Reason, manual: bool) -> bool, // tests only
}

@(thread_local)
g_turn_resume_path_override: string // tests: explicit journal file path

// ── Wire helpers ─────────────────────────────────────────────────────────────

turn_journal_reason_wire :: proc(r: Turn_Journal_Reason) -> string {
	switch r {
	case .Running: return "running"
	case .Update:  return "update"
	}
	return "running"
}

turn_journal_reason_parse :: proc(s: string) -> Turn_Journal_Reason {
	return s == "update" ? .Update : .Running
}

interrupt_reason_wire :: proc(r: Interrupt_Reason) -> string {
	switch r {
	case .None:       return ""
	case .Unexpected: return "unexpected"
	case .Update:     return "update"
	}
	return ""
}

interrupt_reason_parse :: proc(s: string) -> Interrupt_Reason {
	switch s {
	case "unexpected": return .Unexpected
	case "update":     return .Update
	}
	return .None
}

turn_resume_status_wire :: proc(s: Turn_Resume_Status) -> string {
	switch s {
	case .None:    return ""
	case .Pending: return "pending"
	case .Resumed: return "resumed"
	case .Paused:  return "paused"
	}
	return ""
}

turn_resume_status_parse :: proc(s: string) -> Turn_Resume_Status {
	switch s {
	case "pending": return .Pending
	case "resumed": return .Resumed
	case "paused":  return .Paused
	}
	return .None
}

turn_pause_cause_wire :: proc(c: Turn_Pause_Cause) -> string {
	switch c {
	case .None:          return ""
	case .Disabled:      return "disabled"
	case .Stale:         return "stale"
	case .Crash_Loop:    return "crash_loop"
	case .Waiting_Input: return "waiting_input"
	case .Manual_Only:   return "manual_only"
	}
	return ""
}

turn_pause_cause_parse :: proc(s: string) -> Turn_Pause_Cause {
	switch s {
	case "disabled":      return .Disabled
	case "stale":         return .Stale
	case "crash_loop":    return .Crash_Loop
	case "waiting_input": return .Waiting_Input
	case "manual_only":   return .Manual_Only
	}
	return .None
}

// ── Entry lifecycle ──────────────────────────────────────────────────────────

active_turn_entry_destroy :: proc(e: ^Active_Turn_Entry) {
	delete(e.session_id)
	delete(e.thread_id)
	delete(e.turn_id)
	delete(e.resume_id)
	delete(e.model_id)
	delete(e.cwd)
	delete(e.host_id)
	e^ = {}
}

active_turn_entry_clone :: proc(e: ^Active_Turn_Entry, allocator := context.allocator) -> Active_Turn_Entry {
	return Active_Turn_Entry{
		session_id           = strings.clone(e.session_id, allocator),
		thread_id            = strings.clone(e.thread_id, allocator),
		turn_id              = strings.clone(e.turn_id, allocator),
		resume_id            = strings.clone(e.resume_id, allocator),
		provider             = e.provider,
		model_id             = strings.clone(e.model_id, allocator),
		cwd                  = strings.clone(e.cwd, allocator),
		host_id              = strings.clone(e.host_id, allocator),
		started_at_unix      = e.started_at_unix,
		updated_at_unix      = e.updated_at_unix,
		reason               = e.reason,
		resume_attempts      = e.resume_attempts,
		last_resume_at_unix  = e.last_resume_at_unix,
		was_waiting_approval = e.was_waiting_approval,
		was_waiting_question = e.was_waiting_question,
	}
}

turn_resume_daemon_destroy :: proc(tr: ^Daemon_Turn_Resume) {
	delete(tr.journal_path)
	for &e in tr.entries do active_turn_entry_destroy(&e)
	delete(tr.entries)
	for &e in tr.pending do active_turn_entry_destroy(&e)
	delete(tr.pending)
	for id in tr.active_resumed do delete(id)
	delete(tr.active_resumed)
	tr^ = {}
}

// ── Journal path & atomic 0600 persistence ───────────────────────────────────

turn_resume_journal_path :: proc(state_path := "", allocator := context.temp_allocator) -> string {
	if len(g_turn_resume_path_override) > 0 {
		return strings.clone(g_turn_resume_path_override, allocator)
	}
	if len(state_path) > 0 {
		slash := strings.last_index_byte(state_path, '/')
		if slash > 0 {
			return fmt.aprintf("%s/%s", state_path[:slash], TURN_RESUME_JOURNAL_FILE, allocator = allocator)
		}
	}
	when !ODIN_TEST {
		if dh := strings.trim_right(os.get_env("DIRI_HOME", context.temp_allocator), "/"); len(dh) > 0 {
			return fmt.aprintf("%s/%s", dh, TURN_RESUME_JOURNAL_FILE, allocator = allocator)
		}
	} else {
		if len(g_test_data_dir) == 0 {
			if dh := strings.trim_right(os.get_env("DIRI_HOME", context.temp_allocator), "/"); len(dh) > 0 {
				return fmt.aprintf("%s/%s", dh, TURN_RESUME_JOURNAL_FILE, allocator = allocator)
			}
		}
	}
	return fmt.aprintf("%s/%s", diri_data_dir(context.temp_allocator), TURN_RESUME_JOURNAL_FILE, allocator = allocator)
}

turn_resume_journal_encode :: proc(entries: []Active_Turn_Entry, sb: ^strings.Builder) {
	fmt.sbprintf(sb, `{{"version":%d,"entries":[`, TURN_RESUME_JOURNAL_VERSION)
	for &e, i in entries {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"session_id":`)
		json_write_str(sb, e.session_id)
		strings.write_string(sb, `,"thread_id":`)
		json_write_str(sb, e.thread_id)
		strings.write_string(sb, `,"turn_id":`)
		json_write_str(sb, e.turn_id)
		strings.write_string(sb, `,"resume_id":`)
		json_write_str(sb, e.resume_id)
		strings.write_string(sb, `,"provider":`)
		json_write_str(sb, provider_name(e.provider))
		strings.write_string(sb, `,"model_id":`)
		json_write_str(sb, e.model_id)
		strings.write_string(sb, `,"cwd":`)
		json_write_str(sb, e.cwd)
		if len(e.host_id) > 0 {
			strings.write_string(sb, `,"host_id":`)
			json_write_str(sb, e.host_id)
		}
		fmt.sbprintf(sb, `,"started_at_unix":%d,"updated_at_unix":%d,"reason":`, e.started_at_unix, e.updated_at_unix)
		json_write_str(sb, turn_journal_reason_wire(e.reason))
		if e.resume_attempts > 0 {
			fmt.sbprintf(sb, `,"resume_attempts":%d`, e.resume_attempts)
		}
		if e.last_resume_at_unix > 0 {
			fmt.sbprintf(sb, `,"last_resume_at_unix":%d`, e.last_resume_at_unix)
		}
		if e.was_waiting_approval do strings.write_string(sb, `,"was_waiting_approval":true`)
		if e.was_waiting_question do strings.write_string(sb, `,"was_waiting_question":true`)
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, "]}")
}

turn_resume_journal_save :: proc(path: string, entries: []Active_Turn_Entry) -> bool {
	if len(path) == 0 do return false
	if slash := strings.last_index_byte(path, '/'); slash > 0 {
		diri_posix_mkdir_0700(strings.clone_to_cstring(path[:slash], context.temp_allocator))
	}
	sb := strings.builder_make(context.temp_allocator)
	turn_resume_journal_encode(entries, &sb)
	data := transmute([]u8)strings.to_string(sb)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	return diri_atomic_write_file(cpath, raw_data(data), i32(len(data))) == 0
}

turn_resume_journal_load :: proc(path: string, out: ^[dynamic]Active_Turn_Entry, allocator := context.allocator) -> bool {
	if len(path) == 0 do return false
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil || len(data) == 0 do return false
	val, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return false
	root, ok := val.(json.Object)
	if !ok do return false
	arr, has_arr := root["entries"].(json.Array)
	if !has_arr do return true
	for item in arr {
		o, is_o := item.(json.Object)
		if !is_o do continue
		tid := json_obj_str(o, "thread_id", "")
		if len(tid) == 0 do tid = json_obj_str(o, "session_id", "")
		if len(tid) == 0 do continue
		sid := json_obj_str(o, "session_id", tid)
		prov, prov_ok := provider_from_name(json_obj_str(o, "provider", ""))
		if !prov_ok do prov = .Claude
		append(out, Active_Turn_Entry{
			session_id           = strings.clone(sid, allocator),
			thread_id            = strings.clone(tid, allocator),
			turn_id              = strings.clone(json_obj_str(o, "turn_id", ""), allocator),
			resume_id            = strings.clone(json_obj_str(o, "resume_id", ""), allocator),
			provider             = prov,
			model_id             = strings.clone(json_obj_str(o, "model_id", model_default_id()), allocator),
			cwd                  = strings.clone(json_obj_str(o, "cwd", ""), allocator),
			host_id              = strings.clone(json_obj_str(o, "host_id", ""), allocator),
			started_at_unix      = json_obj_i64(o, "started_at_unix", 0),
			updated_at_unix      = json_obj_i64(o, "updated_at_unix", 0),
			reason               = turn_journal_reason_parse(json_obj_str(o, "reason", "running")),
			resume_attempts      = json_obj_int(o, "resume_attempts", 0),
			last_resume_at_unix  = json_obj_i64(o, "last_resume_at_unix", 0),
			was_waiting_approval = json_obj_bool(o, "was_waiting_approval", false),
			was_waiting_question = json_obj_bool(o, "was_waiting_question", false),
		})
	}
	return true
}

// ── Store_Thread JSON persistence (state.json & client broadcasts) ───────────

turn_resume_write_thread_json :: proc(sb: ^strings.Builder, t: ^Store_Thread) {
	tr := &t.turn_resume
	if tr.status == .None && tr.resume_attempts == 0 && !tr.dismissed do return
	strings.write_string(sb, `,"turn_resume":{"status":`)
	json_write_str(sb, turn_resume_status_wire(tr.status))
	if tr.reason != .None {
		strings.write_string(sb, `,"reason":`)
		json_write_str(sb, interrupt_reason_wire(tr.reason))
	}
	if tr.pause_cause != .None {
		strings.write_string(sb, `,"pause_cause":`)
		json_write_str(sb, turn_pause_cause_wire(tr.pause_cause))
	}
	if tr.interrupted_at > 0 do fmt.sbprintf(sb, `,"interrupted_at":%d`, tr.interrupted_at)
	if tr.resumed_at > 0 do fmt.sbprintf(sb, `,"resumed_at":%d`, tr.resumed_at)
	if tr.resume_attempts > 0 do fmt.sbprintf(sb, `,"resume_attempts":%d`, tr.resume_attempts)
	if tr.last_resume_at > 0 do fmt.sbprintf(sb, `,"last_resume_at":%d`, tr.last_resume_at)
	if tr.dismissed do strings.write_string(sb, `,"dismissed":true`)
	strings.write_byte(sb, '}')
}

turn_resume_parse_thread_json :: proc(tobj: json.Object, t: ^Store_Thread) {
	v, ok := tobj["turn_resume"]
	if !ok do return
	o, is_o := v.(json.Object)
	if !is_o do return
	t.turn_resume = Thread_Turn_Resume{
		status          = turn_resume_status_parse(json_obj_str(o, "status", "")),
		reason          = interrupt_reason_parse(json_obj_str(o, "reason", "")),
		pause_cause     = turn_pause_cause_parse(json_obj_str(o, "pause_cause", "")),
		interrupted_at  = json_obj_i64(o, "interrupted_at", 0),
		resumed_at      = json_obj_i64(o, "resumed_at", 0),
		resume_attempts = json_obj_int(o, "resume_attempts", 0),
		last_resume_at  = json_obj_i64(o, "last_resume_at", 0),
		dismissed       = json_obj_bool(o, "dismissed", false),
	}
}

// ── Pure decision matrix ─────────────────────────────────────────────────────

turn_resume_last_user_idx :: proc(th: ^Store_Thread) -> int {
	if th == nil do return -1
	#reverse for &m, i in th.messages {
		if m.from_user && len(strings.trim_space(m.text)) > 0 do return i
	}
	return -1
}

turn_resume_has_continuation :: proc(entry: ^Active_Turn_Entry, th: ^Store_Thread) -> bool {
	if entry != nil && len(entry.resume_id) > 0 do return true
	if th != nil {
		if entry != nil && len(thread_provider_sid(th, entry.provider)) > 0 do return true
		spec := model_spec_by_id(len(th.model_id) > 0 ? th.model_id : model_default_id())
		if len(thread_provider_sid(th, spec.provider)) > 0 do return true
		if turn_resume_last_user_idx(th) >= 0 do return true
	}
	return false
}

// Pure reconciliation decision for one persisted active-turn entry.
turn_resume_decide :: proc(
	entry: ^Active_Turn_Entry,
	th: ^Store_Thread,
	is_live_in_daemon: bool,
	pref_enabled: bool,
	now_unix: i64,
) -> Turn_Resume_Plan {
	if entry == nil || is_live_in_daemon do return {}
	if th == nil || th.archived || th.closed_bg || th.tainted do return {}

	reason: Interrupt_Reason = entry.reason == .Update ? .Update : .Unexpected

	// Must have either a harness resume_id or a recoverable user prompt in history.
	if !turn_resume_has_continuation(entry, th) {
		return Turn_Resume_Plan{decision = .Pause, reason = reason, pause_cause = .Manual_Only}
	}

	// Crash-loop guard (OOM safety): if the same turn already experienced an unexpected kill
	// and auto-resumed within the window, a second unexpected kill pauses auto-resume.
	if reason == .Unexpected && entry.resume_attempts > 0 {
		total_unexpected := entry.resume_attempts + 1
		within_window := entry.last_resume_at_unix == 0 || (now_unix - entry.last_resume_at_unix) <= TURN_RESUME_CRASH_LOOP_WINDOW_SECS
		if total_unexpected >= TURN_RESUME_CRASH_LOOP_MAX && within_window {
			return Turn_Resume_Plan{decision = .Pause, reason = reason, pause_cause = .Crash_Loop}
		}
	}

	// Stale entries (>24h old) never fire surprise runs; keep available for manual Resume.
	ref_ts := entry.updated_at_unix > 0 ? entry.updated_at_unix : entry.started_at_unix
	if ref_ts > 0 && now_unix - ref_ts > TURN_RESUME_STALE_SECS {
		return Turn_Resume_Plan{decision = .Pause, reason = reason, pause_cause = .Stale}
	}

	// Waiting for a tool approval or AskUserQuestion: pause rather than bypassing user input.
	if entry.was_waiting_approval || entry.was_waiting_question {
		return Turn_Resume_Plan{decision = .Pause, reason = reason, pause_cause = .Waiting_Input}
	}

	// User turned off "Resume interrupted sessions" in Settings › General.
	if !pref_enabled {
		return Turn_Resume_Plan{decision = .Pause, reason = reason, pause_cause = .Disabled}
	}

	return Turn_Resume_Plan{decision = .Auto_Resume, reason = reason, pause_cause = .None}
}

turn_resume_prompt_for :: proc(reason: Interrupt_Reason) -> string {
	return reason == .Update ? TURN_RESUME_PROMPT_UPDATE : TURN_RESUME_PROMPT_UNEXPECTED
}

// ── Internal journal helpers ─────────────────────────────────────────────────

@(private = "file")
tr_ensure_path :: proc(d: ^Daemon) -> string {
	if len(d.turn_resume.journal_path) == 0 {
		d.turn_resume.journal_path = turn_resume_journal_path(d.state_path, context.allocator)
	}
	return d.turn_resume.journal_path
}

@(private = "file")
tr_find_entry :: proc(entries: []Active_Turn_Entry, thread_id: string) -> int {
	for &e, i in entries {
		if e.thread_id == thread_id do return i
	}
	return -1
}

// Inside the daemon's loop a burst of starts shares one write (daemon_fleet.odin), but the count of a
// turn being resumed is on disk before its agent runs: it is what ends a crash loop.
tr_flush :: proc(d: ^Daemon, now := false) {
	if d.fleet.on && !now && !d.turn_resume.dispatching {
		d.fleet.turns.due = true
		return
	}
	fleet_doing(&d.fleet.turns)
	path := tr_ensure_path(d)
	if len(path) == 0 do return
	_ = turn_resume_journal_save(path, d.turn_resume.entries[:])
}

@(private = "file")
tr_remove_active_resumed :: proc(tr: ^Daemon_Turn_Resume, thread_id: string) {
	for id, i in tr.active_resumed {
		if id == thread_id {
			delete(id)
			ordered_remove(&tr.active_resumed, i)
			return
		}
	}
}

@(private = "file")
tr_add_active_resumed :: proc(tr: ^Daemon_Turn_Resume, thread_id: string) {
	for id in tr.active_resumed do if id == thread_id do return
	append(&tr.active_resumed, strings.clone(thread_id))
}

@(private = "file")
tr_remove_pending :: proc(tr: ^Daemon_Turn_Resume, thread_id: string) {
	if idx := tr_find_entry(tr.pending[:], thread_id); idx >= 0 {
		active_turn_entry_destroy(&tr.pending[idx])
		ordered_remove(&tr.pending, idx)
	}
}

// ── Daemon lifecycle hooks ───────────────────────────────────────────────────

// Called whenever a chat agent turn begins executing (new launch, prewarm, remote, or live_send).
turn_resume_on_start :: proc(d: ^Daemon, th: ^Store_Thread, msg_idx: int, spec: Model_Spec, cwd: string, now_override: i64 = 0) {
	if d == nil || th == nil || len(th.id) == 0 do return
	now := now_override > 0 ? now_override : diri_now_unix()
	tr := &d.turn_resume
	if !tr.dispatching {
		// User-initiated turn: clear any previous interrupted/resumed notice and crash-loop count.
		th.turn_resume = {}
		tr_remove_pending(tr, th.id)
		tr_remove_active_resumed(tr, th.id)
	}

	turn_id := ""
	if msg_idx >= 0 && msg_idx < len(th.messages) {
		turn_id = th.messages[msg_idx].jid
	}
	sid := thread_provider_sid(th, spec.provider)
	attempts := tr.dispatching ? th.turn_resume.resume_attempts : 0
	last_res := tr.dispatching ? th.turn_resume.last_resume_at : 0
	wait_app := len(th.tool_approvals) > 0
	wait_ask := pending_ask_active(&th.pending_ask)

	if idx := tr_find_entry(tr.entries[:], th.id); idx >= 0 {
		e := &tr.entries[idx]
		delete(e.turn_id); e.turn_id = strings.clone(turn_id)
		if len(sid) > 0 && e.resume_id != sid {
			delete(e.resume_id); e.resume_id = strings.clone(sid)
		}
		e.provider = spec.provider
		delete(e.model_id); e.model_id = strings.clone(spec.id)
		if len(cwd) > 0 && e.cwd != cwd {
			delete(e.cwd); e.cwd = strings.clone(cwd)
		}
		if e.host_id != th.host {
			delete(e.host_id); e.host_id = strings.clone(th.host)
		}
		if e.started_at_unix == 0 do e.started_at_unix = now
		e.updated_at_unix = now
		e.reason = .Running
		e.resume_attempts = attempts
		e.last_resume_at_unix = last_res
		e.was_waiting_approval = wait_app
		e.was_waiting_question = wait_ask
	} else {
		append(&tr.entries, Active_Turn_Entry{
			session_id           = strings.clone(th.id),
			thread_id            = strings.clone(th.id),
			turn_id              = strings.clone(turn_id),
			resume_id            = strings.clone(sid),
			provider             = spec.provider,
			model_id             = strings.clone(spec.id),
			cwd                  = strings.clone(cwd),
			host_id              = strings.clone(th.host),
			started_at_unix      = now,
			updated_at_unix      = now,
			reason               = .Running,
			resume_attempts      = attempts,
			last_resume_at_unix  = last_res,
			was_waiting_approval = wait_app,
			was_waiting_question = wait_ask,
		})
	}
	tr_flush(d)
}

// Updates the persisted resume_id as soon as the harness emits its native session/thread ID.
turn_resume_on_sid :: proc(d: ^Daemon, th: ^Store_Thread, provider: Agent_Provider, sid: string, now_override: i64 = 0) {
	if d == nil || th == nil || len(sid) == 0 do return
	idx := tr_find_entry(d.turn_resume.entries[:], th.id)
	if idx < 0 do return
	e := &d.turn_resume.entries[idx]
	if e.resume_id == sid && e.provider == provider do return
	delete(e.resume_id)
	e.resume_id = strings.clone(sid)
	e.provider = provider
	e.updated_at_unix = now_override > 0 ? now_override : diri_now_unix()
	tr_flush(d)
}

// Updates waiting-for-approval / waiting-for-question flags on an active turn entry.
turn_resume_on_waiting_changed :: proc(d: ^Daemon, th: ^Store_Thread, now_override: i64 = 0) {
	if d == nil || th == nil do return
	idx := tr_find_entry(d.turn_resume.entries[:], th.id)
	if idx < 0 do return
	e := &d.turn_resume.entries[idx]
	wa := len(th.tool_approvals) > 0
	wq := pending_ask_active(&th.pending_ask)
	if e.was_waiting_approval == wa && e.was_waiting_question == wq do return
	e.was_waiting_approval = wa
	e.was_waiting_question = wq
	e.updated_at_unix = now_override > 0 ? now_override : diri_now_unix()
	tr_flush(d)
}

// Called on normal turn completion (live_settle / daemon_finish_job): removes entry so it never auto-resumes.
turn_resume_on_finish :: proc(d: ^Daemon, thread_id: string, normal_ok: bool) {
	if d == nil || len(thread_id) == 0 do return
	tr := &d.turn_resume
	tr_remove_active_resumed(tr, thread_id)
	changed := false
	if idx := tr_find_entry(tr.entries[:], thread_id); idx >= 0 {
		active_turn_entry_destroy(&tr.entries[idx])
		ordered_remove(&tr.entries, idx)
		changed = true
	}
	if normal_ok {
		if ti := store_find_thread(&d.state, thread_id); ti >= 0 {
			d.state.threads[ti].turn_resume.resume_attempts = 0
		}
	}
	if changed do tr_flush(d)
}

// Called on explicit user Stop/Cancel: removes entry immediately and clears pending/paused state.
turn_resume_on_stop :: proc(d: ^Daemon, thread_id: string) {
	if d == nil || len(thread_id) == 0 do return
	tr := &d.turn_resume
	tr_remove_active_resumed(tr, thread_id)
	tr_remove_pending(tr, thread_id)
	changed := false
	if idx := tr_find_entry(tr.entries[:], thread_id); idx >= 0 {
		active_turn_entry_destroy(&tr.entries[idx])
		ordered_remove(&tr.entries, idx)
		changed = true
	}
	if ti := store_find_thread(&d.state, thread_id); ti >= 0 {
		d.state.threads[ti].turn_resume = {}
	}
	if changed do tr_flush(d)
}

// Called before a planned daemon upgrade handoff or app update restart: marks all live turns `.Update`.
turn_resume_mark_all_update :: proc(d: ^Daemon, now_override: i64 = 0) {
	if d == nil || len(d.turn_resume.entries) == 0 do return
	now := now_override > 0 ? now_override : diri_now_unix()
	for &e in d.turn_resume.entries {
		e.reason = .Update
		e.updated_at_unix = now
	}
	tr_flush(d)
}

// The restart didn't happen.
turn_resume_unmark_update :: proc(d: ^Daemon) {
	for &e in d.turn_resume.entries do e.reason = .Running
	if len(d.turn_resume.entries) > 0 do _ = turn_resume_journal_save(d.turn_resume.journal_path, d.turn_resume.entries[:])
}

// ── Startup reconciliation & bounded auto-resume scheduler ───────────────────

// Reconciles interrupted_turns.json against live jobs on daemon startup.
// Call after state.json, handoff adoption, remote turn adoption, and journal_daemon_boot.
turn_resume_daemon_boot :: proc(d: ^Daemon, now_override: i64 = 0) -> (queued_auto, paused_count, kept_live: int) {
	if d == nil do return
	now := now_override > 0 ? now_override : diri_now_unix()
	tr := &d.turn_resume
	path := tr_ensure_path(d)

	loaded := make([dynamic]Active_Turn_Entry, 0, 8, context.allocator)
	defer {
		for &e in loaded do active_turn_entry_destroy(&e)
		delete(loaded)
	}
	_ = turn_resume_journal_load(path, &loaded, context.allocator)
	if len(loaded) == 0 do return

	// Clear any previous in-memory entries before rebuilding from disk.
	for &e in tr.entries do active_turn_entry_destroy(&e)
	clear(&tr.entries)
	for &e in tr.pending do active_turn_entry_destroy(&e)
	clear(&tr.pending)

	state_changed := false
	for &e in loaded {
		// 1. Still genuinely running in the daemon (handoff or remote adoption): keep untouched!
		if daemon_find_job(d, e.thread_id) >= 0 {
			live_copy := active_turn_entry_clone(&e)
			live_copy.reason = .Running
			append(&tr.entries, live_copy)
			kept_live += 1
			continue
		}

		ti := store_find_thread(&d.state, e.thread_id)
		th: ^Store_Thread = ti >= 0 ? &d.state.threads[ti] : nil
		if th != nil && len(e.resume_id) > 0 && len(thread_provider_sid(th, e.provider)) == 0 {
			thread_set_provider_sid(th, e.provider, e.resume_id)
			state_changed = true
		}

		plan := turn_resume_decide(&e, th, false, d.state.prefs.auto_resume_turns, now)
		if th != nil && plan.decision != .Skip && th.last_error == JOURNAL_INTERRUPTED {
			// Replace the generic journal error banner with our dedicated resume state.
			delete(th.last_error)
			th.last_error = ""
			state_changed = true
		}

		switch plan.decision {
		case .Skip:
			// Archived, deleted, closed_bg, or tainted: drop from journal.
		case .Auto_Resume:
			th.turn_resume = Thread_Turn_Resume{
				status          = .Pending,
				reason          = plan.reason,
				pause_cause     = .None,
				interrupted_at  = now,
				resume_attempts = e.resume_attempts,
				last_resume_at  = e.last_resume_at_unix,
				dismissed       = false,
			}
			append(&tr.pending, active_turn_entry_clone(&e))
			append(&tr.entries, active_turn_entry_clone(&e)) // stays durable until completed
			queued_auto += 1
			state_changed = true
		case .Pause:
			th.turn_resume = Thread_Turn_Resume{
				status          = .Paused,
				reason          = plan.reason,
				pause_cause     = plan.pause_cause,
				interrupted_at  = now,
				resume_attempts = e.resume_attempts,
				last_resume_at  = e.last_resume_at_unix,
				dismissed       = false,
			}
			paused_count += 1
			state_changed = true
		}
	}

	// Most recently active sessions resume first when batching.
	if len(tr.pending) > 1 {
		slice.sort_by(tr.pending[:], proc(a, b: Active_Turn_Entry) -> bool {
			ta := a.updated_at_unix > 0 ? a.updated_at_unix : a.started_at_unix
			tb := b.updated_at_unix > 0 ? b.updated_at_unix : b.started_at_unix
			return ta > tb
		})
	}

	tr_flush(d)
	if state_changed {
		daemon_save_state(d)
	}
	return
}

// Active auto-resumed turns still running in the daemon.
turn_resume_active_count :: proc(d: ^Daemon) -> int {
	if d == nil do return 0
	tr := &d.turn_resume
	if tr.dispatch_hook != nil {
		return len(tr.active_resumed)
	}
	// Prune any thread IDs whose jobs are no longer running.
	i := 0
	for i < len(tr.active_resumed) {
		if daemon_find_job(d, tr.active_resumed[i]) < 0 {
			delete(tr.active_resumed[i])
			ordered_remove(&tr.active_resumed, i)
		} else {
			i += 1
		}
	}
	return len(tr.active_resumed)
}

// Dispatches pending auto-resumes while respecting TURN_RESUME_MAX_CONCURRENT.
turn_resume_daemon_tick :: proc(d: ^Daemon, now_override: i64 = 0) -> int {
	if d == nil || len(d.turn_resume.pending) == 0 do return 0
	now := now_override > 0 ? now_override : diri_now_unix()
	tr := &d.turn_resume
	dispatched := 0

	for len(tr.pending) > 0 && turn_resume_active_count(d) < TURN_RESUME_MAX_CONCURRENT {
		entry := tr.pending[0]
		ordered_remove(&tr.pending, 0)
		defer active_turn_entry_destroy(&entry)

		ti := store_find_thread(&d.state, entry.thread_id)
		if ti < 0 do continue
		th := &d.state.threads[ti]
		if th.running || th.archived || th.closed_bg || th.tainted do continue
		if !d.state.prefs.auto_resume_turns {
			// Setting was turned off before this batch slot opened: move to manual Paused.
			th.turn_resume.status = .Paused
			th.turn_resume.pause_cause = .Disabled
			if ei := tr_find_entry(tr.entries[:], th.id); ei >= 0 {
				active_turn_entry_destroy(&tr.entries[ei])
				ordered_remove(&tr.entries, ei)
			}
			tr_flush(d)
			daemon_save_state(d)
			daemon_broadcast_state(d)
			continue
		}

		reason := th.turn_resume.reason
		if reason == .None do reason = entry.reason == .Update ? .Update : .Unexpected

		// Increment resume_attempts and persist BEFORE launching so a second OOM triggers crash-loop guard!
		next_attempts := entry.resume_attempts
		if reason == .Unexpected do next_attempts += 1
		th.turn_resume.status = .Resumed
		th.turn_resume.reason = reason
		th.turn_resume.pause_cause = .None
		th.turn_resume.resumed_at = now
		th.turn_resume.resume_attempts = next_attempts
		th.turn_resume.last_resume_at = now
		th.turn_resume.dismissed = false

		if ei := tr_find_entry(tr.entries[:], th.id); ei >= 0 {
			tr.entries[ei].reason = .Running
			tr.entries[ei].resume_attempts = next_attempts
			tr.entries[ei].last_resume_at_unix = now
			tr.entries[ei].updated_at_unix = now
		} else {
			ec := active_turn_entry_clone(&entry)
			ec.reason = .Running
			ec.resume_attempts = next_attempts
			ec.last_resume_at_unix = now
			ec.updated_at_unix = now
			append(&tr.entries, ec)
		}
		tr_flush(d)

		if turn_resume_dispatch(d, ti, reason, false) {
			tr_add_active_resumed(tr, th.id)
			dispatched += 1
		}
	}
	return dispatched
}

// Dispatches continuation for thread `tidx`.
// - With a harness resume_id: continues the session with a concise continuation prompt,
//   without duplicating a user bubble in the chat.
// - Without a resume_id: re-dispatches the last user prompt cleanly without duplicating the bubble.
turn_resume_dispatch :: proc(d: ^Daemon, tidx: int, reason: Interrupt_Reason, manual: bool) -> bool {
	if d == nil || tidx < 0 || tidx >= len(d.state.threads) do return false
	tr := &d.turn_resume
	if tr.dispatch_hook != nil {
		return tr.dispatch_hook(d, tidx, reason, manual)
	}

	th := &d.state.threads[tidx]
	spec := chat_spec(th) // chat_effort.odin
	cwd := daemon_thread_cwd(d, th, "")
	has_sid := len(thread_provider_sid(th, spec.provider)) > 0

	// Pop trailing empty assistant placeholder left by the interrupted turn so we don't leave a blank row.
	if n := len(th.messages); n > 0 {
		last := &th.messages[n - 1]
		if !last.from_user && len(strings.trim_space(last.text)) == 0 && len(last.steps) == 0 {
			journal_daemon_cut(d, th, n - 1, false) // thread_journal.odin
			store_message_destroy(last)
			pop(&th.messages)
		}
	}

	last_user := turn_resume_last_user_idx(th)
	from_note := last_user >= 0 && th.messages[last_user].from_note // as it was first sent
	tr.dispatching = true
	defer tr.dispatching = false

	if has_sid {
		prompt := tr.after_stop ? TURN_RESUME_PROMPT_STOPPED : turn_resume_prompt_for(reason)
		_ = daemon_submit(d, tidx, spec, prompt, cwd, nil, prompt_at = last_user, from_note = from_note)
		return true
	}

	// Died before receiving a resume_id: re-dispatch original user prompt without duplicating the bubble.
	if last_user >= 0 {
		um := &th.messages[last_user]
		orig_text := strings.clone(um.text, context.temp_allocator)
		orig_atts := make([dynamic]string, 0, len(um.attachments), context.temp_allocator)
		for a in um.attachments do append(&orig_atts, strings.clone(a, context.temp_allocator))
		if len(um.jid) > 0 {
			delete(d.journal.pending_jid)
			d.journal.pending_jid = strings.clone(um.jid)
		}
		_ = daemon_submit(d, tidx, spec, orig_text, cwd, orig_atts[:], prompt_at = last_user, from_note = from_note)
		return true
	}

	return false
}

// Manual 1-click Resume from the inline banner (also resets crash-loop counter).
turn_resume_manual_resume :: proc(d: ^Daemon, thread_id: string, now_override: i64 = 0) -> bool {
	if d == nil || len(thread_id) == 0 do return false
	ti := store_find_thread(&d.state, thread_id)
	if ti < 0 do return false
	th := &d.state.threads[ti]
	if th.running || th.archived || th.closed_bg do return false
	now := now_override > 0 ? now_override : diri_now_unix()
	reason := th.turn_resume.reason
	d.turn_resume.after_stop = th.turn_resume.status == .None && reason == .None && turn_stopped_by_person(th)
	defer d.turn_resume.after_stop = false
	if reason == .None do reason = .Unexpected

	tr_remove_pending(&d.turn_resume, th.id)
	if th.last_error == JOURNAL_INTERRUPTED {
		delete(th.last_error)
		th.last_error = ""
	}
	th.turn_resume = Thread_Turn_Resume{
		status          = .Resumed,
		reason          = reason,
		pause_cause     = .None,
		interrupted_at  = th.turn_resume.interrupted_at,
		resumed_at      = now,
		resume_attempts = 0, // explicit user resume resets crash-loop guard
		last_resume_at  = now,
		dismissed       = false,
	}
	if d.turn_resume.after_stop do th.turn_resume = {} // nothing to report: they pressed Stop and Resume themselves
	ok := turn_resume_dispatch(d, ti, reason, true)
	daemon_save_state(d)
	daemon_broadcast_state(d)
	return ok
}

// Dismisses the inline notice and cancels any pending auto-resume for this thread.
turn_resume_dismiss :: proc(d: ^Daemon, thread_id: string) {
	if d == nil || len(thread_id) == 0 do return
	tr := &d.turn_resume
	tr_remove_pending(tr, thread_id)
	if idx := tr_find_entry(tr.entries[:], thread_id); idx >= 0 && daemon_find_job(d, thread_id) < 0 {
		active_turn_entry_destroy(&tr.entries[idx])
		ordered_remove(&tr.entries, idx)
		tr_flush(d)
	}
	if ti := store_find_thread(&d.state, thread_id); ti >= 0 {
		th := &d.state.threads[ti]
		th.turn_resume.dismissed = true
		if th.turn_resume.status == .Paused || th.turn_resume.status == .Pending {
			th.turn_resume.status = .None
		}
		if th.last_error == JOURNAL_INTERRUPTED {
			delete(th.last_error)
			th.last_error = ""
		}
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}
}

// Daemon socket op router: "turn_resume_now", "turn_resume_dismiss", "turn_resume_mark_update".
turn_resume_daemon_handle_op :: proc(d: ^Daemon, op: string, obj: json.Object) -> bool {
	switch op {
	case "turn_resume_now":
		_ = turn_resume_manual_resume(d, json_obj_str(obj, "thread_id", ""))
	case "turn_resume_dismiss":
		turn_resume_dismiss(d, json_obj_str(obj, "thread_id", ""))
	case "turn_resume_mark_update":
		turn_resume_mark_all_update(d)
	case:
		return false
	}
	return true
}

// ── Client socket ops ────────────────────────────────────────────────────────

daemon_client_turn_resume_now :: proc(c: ^Daemon_Client, thread_id: string) -> bool {
	if len(thread_id) == 0 do return false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"turn_resume_now","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_turn_resume_dismiss :: proc(c: ^Daemon_Client, thread_id: string) -> bool {
	if len(thread_id) == 0 do return false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"turn_resume_dismiss","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_turn_resume_mark_update :: proc(c: ^Daemon_Client) -> bool {
	return daemon_client_write_line(c, `{"op":"turn_resume_mark_update"}`)
}

// ── Settings copy (General › Resume interrupted sessions) ────────────────────

TURN_RESUME_SETTING_TITLE := [Locale]string{
	.EN = "Resume interrupted sessions",
	.ES = "Reanudar sesiones interrumpidas",
	.ZH = "自动继续中断的会话",
	.JA = "中断されたセッションを再開",
	.KO = "중단된 세션 자동 재개",
}

TURN_RESUME_SETTING_SUB := [Locale]string{
	.EN = "Continue running chats automatically when Diri reopens after a restart or crash.",
	.ES = "Continúa los chats en curso al reabrir Diri tras un reinicio o fallo.",
	.ZH = "重启或崩溃后重新打开 Diri 时，自动继续运行中的对话。",
	.JA = "再起動やクラッシュ後に Diri を開き直したとき、実行中だったチャットを自動で続けます。",
	.KO = "재시작이나 충돌 후 Diri를 다시 열면 실행 중이던 채팅을 자동으로 이어갑니다.",
}

// ── The notice in the chat (chat_notice.odin) ────────────────────────────────

Turn_Resume_Str :: enum u8 {
	Resumed_Restart,
	Resumed_Update,
	Pending_Restart,
	Pending_Update,
	Interrupted_Restart,
	Interrupted_Update,
	Paused_Crash_Loop,
	Resume_Btn,
	Dismiss_Btn,
	Cancel_Btn,
	Head_Restart, // after "Working for 6s · "
	Head_Update,
}

TURN_RESUME_STRINGS := [Locale][Turn_Resume_Str]string{
	.EN = {
		.Resumed_Restart     = "Resumed after restart",
		.Resumed_Update      = "Resumed after update",
		.Pending_Restart     = "Resuming after restart",
		.Pending_Update      = "Resuming after update",
		.Interrupted_Restart = "Interrupted by restart",
		.Interrupted_Update  = "Interrupted by update",
		.Paused_Crash_Loop   = "Paused after repeated restarts",
		.Resume_Btn          = "Resume",
		.Dismiss_Btn         = "Dismiss",
		.Cancel_Btn          = "Cancel",
		.Head_Restart        = "resumed after restart",
		.Head_Update         = "resumed after update",
	},
	.ES = {
		.Resumed_Restart     = "Reanudada tras el reinicio",
		.Resumed_Update      = "Reanudada tras la actualización",
		.Pending_Restart     = "Reanudando tras el reinicio",
		.Pending_Update      = "Reanudando tras la actualización",
		.Interrupted_Restart = "Interrumpida por un reinicio",
		.Interrupted_Update  = "Interrumpida por una actualización",
		.Paused_Crash_Loop   = "Pausada tras varios reinicios",
		.Resume_Btn          = "Reanudar",
		.Dismiss_Btn         = "Descartar",
		.Cancel_Btn          = "Cancelar",
		.Head_Restart        = "reanudada tras el reinicio",
		.Head_Update         = "reanudada tras la actualización",
	},
	.ZH = {
		.Resumed_Restart     = "重启后已继续",
		.Resumed_Update      = "更新后已继续",
		.Pending_Restart     = "重启后正在继续",
		.Pending_Update      = "更新后正在继续",
		.Interrupted_Restart = "因重启中断",
		.Interrupted_Update  = "因更新中断",
		.Paused_Crash_Loop   = "连续重启后已暂停",
		.Resume_Btn          = "继续",
		.Dismiss_Btn         = "关闭",
		.Cancel_Btn          = "取消",
		.Head_Restart        = "重启后已继续",
		.Head_Update         = "更新后已继续",
	},
	.JA = {
		.Resumed_Restart     = "再起動後に再開しました",
		.Resumed_Update      = "アップデート後に再開しました",
		.Pending_Restart     = "再起動後に再開中",
		.Pending_Update      = "アップデート後に再開中",
		.Interrupted_Restart = "再起動により中断されました",
		.Interrupted_Update  = "アップデートにより中断されました",
		.Paused_Crash_Loop   = "再起動が繰り返されたため一時停止中",
		.Resume_Btn          = "再開",
		.Dismiss_Btn         = "閉じる",
		.Cancel_Btn          = "キャンセル",
		.Head_Restart        = "再起動後に再開",
		.Head_Update         = "アップデート後に再開",
	},
	.KO = {
		.Resumed_Restart     = "재시작 후 재개됨",
		.Resumed_Update      = "업데이트 후 재개됨",
		.Pending_Restart     = "재시작 후 재개하는 중",
		.Pending_Update      = "업데이트 후 재개하는 중",
		.Interrupted_Restart = "재시작으로 중단됨",
		.Interrupted_Update  = "업데이트로 중단됨",
		.Paused_Crash_Loop   = "반복된 재시작으로 일시 중지됨",
		.Resume_Btn          = "재개",
		.Dismiss_Btn         = "닫기",
		.Cancel_Btn          = "취소",
		.Head_Restart        = "재시작 후 재개됨",
		.Head_Update         = "업데이트 후 재개됨",
	},
}

TURN_RESUME_GAP :: f32(10.0)

Turn_Resume_Act :: enum u8 {
	None,
	Resume,
	Dismiss,
}

Turn_Resume_Btn :: struct {
	r:     Rect, // from the reply's edge and the notice's top
	act:   Turn_Resume_Act,
	label: string,
	quiet: bool, // only with the pointer on it
}

Turn_Resume_Layout :: struct {
	h:          f32, // 0 = hidden
	pt:         f32,
	text:       string,
	btns:       [2]Turn_Resume_Btn,
	btn_n:      int,
}

@(private = "file")
Tr_Hit :: struct {
	r:       Rect,
	act:     Turn_Resume_Act,
	tid:     [64]u8,
	tid_len: int,
}

@(private = "file")
g_tr_ui: struct {
	hits:  [MAX_SPLIT_PANES * 2]Tr_Hit,
	hit_n: int,
}

turn_resume_frame_begin :: proc() {
	g_tr_ui.hit_n = 0
}

turn_resume_banner_shown :: proc(live: ^Store_Thread) -> bool {
	if live == nil do return false
	tr := &live.turn_resume
	if tr.dismissed || tr.status == .None do return false
	if limit_paused(&live.limit) do return false
	if tr.status == .Resumed do return false // "Working for 6s · resumed after restart" is enough
	// The reply's own line has it where there is one: "Interrupted by restart  Resume" (turn_pages_head).
	n := len(live.messages)
	return !(turn_pages_on(live, n - 1) || turn_pages_on(live, n)) || tr.status == .Paused && len(live.last_error) > 0
}

// What "Working for 6s" adds for a turn that was picked up again, "" for any other.
turn_resume_head_words :: proc(loc: Locale, live: ^Store_Thread) -> string {
	if live.turn_resume.status != .Resumed || live.turn_resume.dismissed do return ""
	return TURN_RESUME_STRINGS[loc][live.turn_resume.reason == .Update ? .Head_Update : .Head_Restart]
}

turn_resume_banner_text :: proc(loc: Locale, tr: ^Thread_Turn_Resume) -> string {
	w := TURN_RESUME_STRINGS[loc]
	switch tr.status {
	case .None:
		return ""
	case .Resumed:
		return tr.reason == .Update ? w[.Resumed_Update] : w[.Resumed_Restart]
	case .Pending:
		return tr.reason == .Update ? w[.Pending_Update] : w[.Pending_Restart]
	case .Paused:
		if tr.pause_cause == .Crash_Loop do return w[.Paused_Crash_Loop]
		return tr.reason == .Update ? w[.Interrupted_Update] : w[.Interrupted_Restart]
	}
	return ""
}

turn_resume_banner_layout :: proc(app: ^App_State, live: ^Store_Thread, w: f32) -> (l: Turn_Resume_Layout) {
	if !turn_resume_banner_shown(live) do return
	loc := app != nil ? app.locale : .EN
	words := TURN_RESUME_STRINGS[loc]
	tr := &live.turn_resume
	l.text = turn_resume_banner_text(loc, tr)
	if len(l.text) == 0 do return
	l.h = CHAT_NOTICE_H
	l.pt = chat_notice_pt(app != nil ? app.size_tier : .Default)

	// From the right.
	#partial switch tr.status {
	case .Paused:
		l.btns[0] = {act = .Resume, label = words[.Resume_Btn]}
		l.btns[1] = {act = .Dismiss, label = words[.Dismiss_Btn], quiet = true}
		l.btn_n = 2
	case .Pending:
		l.btns[0] = {act = .Dismiss, label = words[.Cancel_Btn]} // it won't resume then
		l.btn_n = 1
	}
	right := chat_notice_right(w)
	for &b, i in l.btns[:l.btn_n] {
		bw := chat_notice_btn_w(b.label)
		if b.quiet && right - bw < 100 { // too narrow for it and the words
			l.btn_n = i
			break
		}
		b.r = Rect{right - bw, CHAT_NOTICE_EDGE, bw, CHAT_NOTICE_BTN_H}
		right = b.r.x - CHAT_NOTICE_BTN_GAP
	}
	return
}

turn_resume_banner_h :: proc(app: ^App_State, live: ^Store_Thread, w: f32) -> f32 {
	l := turn_resume_banner_layout(app, live, w)
	return l.h > 0 ? l.h + TURN_RESUME_GAP : 0
}

turn_resume_draw_banner :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	l := turn_resume_banner_layout(app, live, w)
	if l.h == 0 do return 0
	if y > vp.y + vp.h || y + l.h < vp.y do return l.h + TURN_RESUME_GAP

	r := Rect{x, y, w, l.h}
	chat_notice_page(dl, x, y, w, l.h, th)
	on := !blocked && rect_contains(Rect{x - TP_OUT, y, w + 2 * TP_OUT, l.h}, mx, my) && rect_contains(vp, mx, my)
	text_w := w
	for b in l.btns[:l.btn_n] {
		br := Rect{r.x + b.r.x, r.y + b.r.y, b.r.w, b.r.h}
		if on || !b.quiet {
			chat_notice_btn(dl, br, b.label, b.act == .Resume, th, on && rect_contains(br, mx, my))
			text_w = b.r.x - CHAT_NOTICE_TEXT_GAP
		}
		hr := rect_intersect(br, vp)
		if hr.w <= 0 || hr.h <= 0 || g_tr_ui.hit_n >= len(g_tr_ui.hits) do continue
		h := &g_tr_ui.hits[g_tr_ui.hit_n]
		h.r = hr
		h.act = b.act
		h.tid_len = copy(h.tid[:], live.id)
		g_tr_ui.hit_n += 1
	}
	draw_text_ellipsized(dl, l.text, x, r, max(20, text_w), l.pt, th.text, .Regular)
	return l.h + TURN_RESUME_GAP
}

// Exposes last-frame hit rect for deterministic tests.
turn_resume_hit :: proc(act: Turn_Resume_Act) -> (Rect, bool) {
	for h in g_tr_ui.hits[:g_tr_ui.hit_n] {
		if h.act == act do return h.r, true
	}
	return {}, false
}

// Handles clicks on Resume / Dismiss inside the inline notice.
turn_resume_mouse_down :: proc(app: ^App_State, x, y: f32) -> bool {
	if app.beh.overlay_count > 0 do return false
	for i in 0 ..< g_tr_ui.hit_n {
		h := g_tr_ui.hits[i]
		if !rect_contains(h.r, x, y) do continue
		tid := string(h.tid[:h.tid_len])
		ti := store_find_thread(&app.client.state, tid)
		if ti < 0 do return false
		live := &app.client.state.threads[ti]
		switch h.act {
		case .None:
			return false
		case .Resume:
			_ = daemon_client_turn_resume_now(&app.client, live.id)
			live.turn_resume.status = .Resumed
			live.turn_resume.pause_cause = .None
			live.turn_resume.dismissed = false
			app.client.dirty_version += 1
			return true
		case .Dismiss:
			_ = daemon_client_turn_resume_dismiss(&app.client, live.id)
			live.turn_resume.dismissed = true
			if live.turn_resume.status == .Paused || live.turn_resume.status == .Pending {
				live.turn_resume.status = .None
			}
			app.client.dirty_version += 1
			return true
		}
	}
	return false
}
