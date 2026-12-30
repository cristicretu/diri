package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "../sysport/posix"
import "core:time"

// Schedules live in the daemon, so they fire with the app closed.
//
// Durable the way thread_journal.odin is: <state dir>/journal/schedules.jsonl, one JSON record per
// line, appended with one write(2) and fsynced. Boot replays it; a torn last line is skipped.
//   {"k":"s", ...schedule}           create or edit (the whole schedule)
//   {"k":"d","id"}                   delete (its runs' sessions stay)
//   {"k":"r","id","run":{...}}       a run started, or was skipped / missed (state in the run)
//   {"k":"f","id","rid",...}         a run ended: done or failed, with its one-line result
//   {"k":"v","id","rid"}             you opened that run (it leaves the review list)
//   {"k":"w","t":[...]}              the Mac wake times this daemon asked for
//   {"k":"x","id"}                   a Diri 1.0 import you deleted: never imported again
// A new daemon (upgrade handoff) replays the same file; a run whose session is still working
// keeps waiting for it. When the file passes SCHED_COMPACT_BYTES the boot rewrites it as one
// snapshot (temp file + rename).
//
// Firing (sched_tick, once per daemon loop pass, nothing to do until the earliest due time):
//   on time      within SCHED_GRACE_S of the due time
//   late         the newest missed occurrence runs once (never N times) if it is within
//                SCHED_CATCH_UP_S, and the run says why: the Mac was asleep, Diri wasn't running
//                late ones start one at a time, SCHED_LATE_GAP_S apart and after waking
//   missed       older than that: recorded, not run
//   skipped      the previous run's session is still working (one run at a time per schedule)
// A schedule keeps one conversation, as in Diri 1.0: the first run opens a normal thread tagged
// event_route_id = "sched:<id>", titled with the schedule's name, in its project, on its host, and
// every later run is the next turn there. A new one opens only when that thread was closed or the
// schedule's agent, host or folder changed (sched_continue_thread). Failures alert through the app's existing
// alerts (Failed sound); finished runs wait in the sidebar until opened.
//
// Waking the Mac takes root. Diri's wake helper (installed and approved once by Diri 1.0, socket
// /var/run/com.dirijor.diri.wake.sock) schedules the wakes; it replaces the whole wake list of the
// user, so the daemon keeps every wake it didn't ask for and only adds or removes its own.

SCHED_FILE          :: "schedules.jsonl"
SCHED_GRACE_S       :: i64(90)
SCHED_LATE_GAP_S    :: i64(10)
SCHED_CATCH_UP_S    :: i64(12 * 3600)
SCHED_RUNS_KEPT     :: 50
SCHED_COMPACT_BYTES :: 512 * 1024
SCHED_WAKE_LEAD_S   :: i64(120)
SCHED_WAKE_SOCK     :: "/var/run/com.dirijor.diri.wake.sock"
SCHED_ROUTE_PREFIX  :: "sched:"
SCHED_GATE_TIMEOUT_DEFAULT :: 15
SCHED_GATE_TIMEOUT_MIN     :: 1
SCHED_GATE_TIMEOUT_MAX     :: 120
SCHED_GATE_EXIT_TIMEOUT    :: -1
SCHED_GATE_EXIT_SPAWN      :: -2

sched_gate_timeout_clamp :: proc(s: int) -> int {
	if s <= 0 do return SCHED_GATE_TIMEOUT_DEFAULT
	return clamp(s, SCHED_GATE_TIMEOUT_MIN, SCHED_GATE_TIMEOUT_MAX)
}

Sched_Run_State :: enum u8 {
	Running,
	Done,
	Failed,
	Skipped,
	Missed,
}

Sched_Why :: enum u8 {
	On_Time,
	Asleep,
	Closed, // the daemon wasn't running
	Late,
	Manual,
}

Sched_Run :: struct {
	rid:    string,
	due:    i64,
	at:     i64,
	end:    i64,
	tid:    string,
	state:  Sched_Run_State,
	why:    Sched_Why,
	missed: int,    // earlier occurrences this run stands in for
	err:          string,
	result:       string, // first line of the reply, for the review list
	seen:         bool,
	gate_skipped: bool, // skipped because pre-run check returned non-zero or timed out
	gate_exit:    int,  // exit code of the pre-run check (-1 = timeout, -2 = spawn error)
	gate_timeout: bool, // true when the pre-run check hit its timeout
	awake_pid:    i32,  // caffeinate holding the Mac awake for this run (memory only)
	off:          i64,  // seconds east of UTC that `due` was worked out in
	off_ok:       bool, // false in runs written before the offset was kept
}

Sched_Gate_Job :: struct {
	sched_id:   string,
	due:        i64,
	at:         i64,
	why:        Sched_Why,
	missed:     int,
	pid:        i32,
	stdout_fd:  i32,
	stderr_fd:  i32,
	started_ms:    i64, // awake clock
	timeout_ms: i64,
}

Schedule :: struct {
	id:                   string,
	name:                 string,
	prompt:               string,
	model_id:             string,
	effort:               Effort_Level,
	extra_args:           string,
	cwd:                  string,
	group_idx:            int,
	host:                 string,
	remote_cwd:           string,
	origin:               string,
	rule:                 Sched_Rule,
	paused:               bool,
	wake_mac:             bool,
	gate_script:          string, // optional local shell check; non-zero or timeout skips the agent turn
	gate_timeout_s:       int,    // seconds (1..120, default 15)
	last_gate_skipped_at: i64,    // unix seconds of last gate-skipped run
	last_gate_exit:       int,    // exit code of last gate skip (-1 = timeout, -2 = spawn error)
	created:              i64,
	last_due:             i64, // newest occurrence already handled (run, skipped or missed)
	next_due:             i64, // derived
	due_off:              i64, // seconds east of UTC that last_due was worked out in (sched_zone_base)
	due_off_at:           i64, // the last_due due_off belongs to; another value = not known yet
	runs:                 [dynamic]Sched_Run, // oldest first
	note:                 string, // a quiet line under "Paused", e.g. why an imported schedule waits
	d1_taken:             bool,   // taken over from Diri 1.0 (diri1_takeover.odin): 1.0 turning it on pauses it here
}

Sched_Launch_Fn :: proc(d: ^Daemon, tidx: int, s: ^Schedule)

Sched_Engine :: struct {
	path:         string,
	fd:           i32,
	list:         [dynamic]Schedule,
	seq:          i64,
	next_check:   i64, // earliest next_due of an active schedule; 0 = none
	boot_at:      i64,
	sleep_from:   i64, // the last sleep (sleep_watch.odin)
	sleep_to:     i64,
	late_after:   i64, // the next late run starts no sooner
	running_n:    int,
	finish_check: i64,
	dirty:        bool,
	zone:         Sched_Zone,
	zone_off:     i64, // the zone's offset when the next runs were last worked out
	// Waking the Mac
	wake_sock:    string, // "" = never touch the helper (tests)
	wake_ours:    [dynamic]i64,
	wake_ok:      bool,   // last call worked
	wake_err:     string,
	wake_sync_at: i64,
	wake_dirty:   bool,
	// In-flight local pre-run gate checks
	gates:        [dynamic]Sched_Gate_Job,
	// Tests
	now_override:             i64,
	gate_timeout_override_ms: i64,
	launch_hook:              Sched_Launch_Fn,
	no_fsync:                 bool,
	d1_gone:                  [dynamic]string, // deleted Diri 1.0 imports ({"k":"x"}), diri1_takeover.odin
}

sched_now :: proc(e: ^Sched_Engine) -> i64 {
	return e.now_override != 0 ? e.now_override : diri_now_unix()
}

sched_run_state_str :: proc(s: Sched_Run_State) -> string {
	switch s {
	case .Running: return "running"
	case .Done:    return "done"
	case .Failed:  return "failed"
	case .Skipped: return "skipped"
	case .Missed:  return "missed"
	}
	return "done"
}

sched_run_state_from :: proc(s: string) -> Sched_Run_State {
	switch s {
	case "running": return .Running
	case "failed":  return .Failed
	case "skipped": return .Skipped
	case "missed":  return .Missed
	}
	return .Done
}

sched_why_str :: proc(w: Sched_Why) -> string {
	switch w {
	case .On_Time: return "on_time"
	case .Asleep:  return "asleep"
	case .Closed:  return "closed"
	case .Late:    return "late"
	case .Manual:  return "manual"
	}
	return "on_time"
}

sched_why_from :: proc(s: string) -> Sched_Why {
	switch s {
	case "asleep": return .Asleep
	case "closed": return .Closed
	case "late":   return .Late
	case "manual": return .Manual
	}
	return .On_Time
}

sched_kind_str :: proc(k: Sched_Kind) -> string {
	switch k {
	case .Weekly:   return "weekly"
	case .Interval: return "interval"
	case .Once:     return "once"
	}
	return "weekly"
}

// ── Memory ──────────────────────────────────────────────────────────────────

sched_run_destroy :: proc(r: ^Sched_Run) {
	delete(r.rid)
	delete(r.tid)
	delete(r.err)
	delete(r.result)
	r^ = {}
}

schedule_destroy :: proc(s: ^Schedule) {
	delete(s.id)
	delete(s.name)
	delete(s.prompt)
	delete(s.model_id)
	delete(s.extra_args)
	delete(s.cwd)
	delete(s.host)
	delete(s.remote_cwd)
	delete(s.origin)
	delete(s.gate_script)
	delete(s.note)
	for &r in s.runs do sched_run_destroy(&r)
	delete(s.runs)
	s^ = {}
}

sched_engine_destroy :: proc(e: ^Sched_Engine) {
	if e.fd > 0 do posix.close(posix.FD(e.fd))
	e.fd = -1
	for &g in e.gates {
		if g.pid > 0 {
			diri_proc_kill_group(g.pid)
			ec: i32
			_ = diri_proc_wait_nonblock(g.pid, &ec)
		}
		if g.stdout_fd >= 0 do diri_fd_close(g.stdout_fd)
		if g.stderr_fd >= 0 do diri_fd_close(g.stderr_fd)
		delete(g.sched_id)
	}
	delete(e.gates)
	for &s in e.list {
		for &r in s.runs do sched_stop_awake(&r.awake_pid)
		schedule_destroy(&s)
	}
	delete(e.list)
	delete(e.wake_ours)
	delete(e.path)
	delete(e.wake_sock)
	delete(e.wake_err)
	for g in e.d1_gone do delete(g)
	delete(e.d1_gone)
	e^ = {}
}

sched_find :: proc(e: ^Sched_Engine, id: string) -> int {
	for &s, i in e.list do if s.id == id do return i
	return -1
}

sched_find_run :: proc(s: ^Schedule, rid: string) -> int {
	for &r, i in s.runs do if r.rid == rid do return i
	return -1
}

// The schedule a thread is a run of ("" when it isn't one).
sched_thread_schedule_id :: proc(th: ^Store_Thread) -> string {
	if th == nil || !strings.has_prefix(th.event_route_id, SCHED_ROUTE_PREFIX) do return ""
	return th.event_route_id[len(SCHED_ROUTE_PREFIX):]
}

// ── JSON ────────────────────────────────────────────────────────────────────

sched_write_rule :: proc(sb: ^strings.Builder, r: Sched_Rule) {
	fmt.sbprintf(sb, `{{"kind":"%s","days":%d,"minute":%d,"every":%d,"phase":%d,"at":%d`, sched_kind_str(r.kind), r.days, r.minute, r.every_min, r.phase_min, r.at)
	if r.hours != 0 do fmt.sbprintf(sb, `,"hours":%d`, r.hours)
	if r.mins != 0 {
		// A list, not a number: 60 bits don't survive a JSON float.
		strings.write_string(sb, `,"mins":"`)
		k := 0
		for m in 0 ..< 60 do if r.mins & (1 << uint(m)) != 0 {
			if k > 0 do strings.write_byte(sb, ',')
			fmt.sbprintf(sb, "%d", m)
			k += 1
		}
		strings.write_byte(sb, '"')
	}
	strings.write_byte(sb, '}')
}

sched_rule_from_obj :: proc(o: json.Object) -> Sched_Rule {
	r: Sched_Rule
	switch json_obj_str(o, "kind", "weekly") {
	case "interval": r.kind = .Interval
	case "once":     r.kind = .Once
	case:            r.kind = .Weekly
	}
	r.days = u8(json_obj_int(o, "days", 0))
	r.minute = json_obj_int(o, "minute", 0)
	r.every_min = json_obj_int(o, "every", 0)
	r.phase_min = json_obj_int(o, "phase", 0)
	r.at = json_obj_i64(o, "at", 0)
	r.hours = u32(json_obj_i64(o, "hours", 0))
	for part in strings.split(json_obj_str(o, "mins", ""), ",", context.temp_allocator) {
		m, ok := strconv.parse_int(strings.trim_space(part), 10)
		if ok && m >= 0 && m < 60 do r.mins |= 1 << uint(m)
	}
	return r
}

sched_write_run :: proc(sb: ^strings.Builder, r: ^Sched_Run) {
	strings.write_string(sb, `{"rid":`)
	json_write_str(sb, r.rid)
	fmt.sbprintf(sb, `,"due":%d,"at":%d,"end":%d,"st":"%s","why":"%s","missed":%d,"seen":%v`, r.due, r.at, r.end, sched_run_state_str(r.state), sched_why_str(r.why), r.missed, r.seen)
	if len(r.tid) > 0 {
		strings.write_string(sb, `,"tid":`)
		json_write_str(sb, r.tid)
	}
	if len(r.err) > 0 {
		strings.write_string(sb, `,"err":`)
		json_write_str(sb, r.err)
	}
	if len(r.result) > 0 {
		strings.write_string(sb, `,"result":`)
		json_write_str(sb, r.result)
	}
	if r.gate_skipped {
		fmt.sbprintf(sb, `,"gate_skipped":true,"gate_exit":%d`, r.gate_exit)
		if r.gate_timeout do strings.write_string(sb, `,"gate_timeout":true`)
	}
	if r.off_ok do fmt.sbprintf(sb, `,"off":%d`, r.off)
	strings.write_byte(sb, '}')
}

sched_run_from_obj :: proc(o: json.Object) -> Sched_Run {
	return Sched_Run{
		rid          = strings.clone(json_obj_str(o, "rid", "")),
		due          = json_obj_i64(o, "due", 0),
		at           = json_obj_i64(o, "at", 0),
		end          = json_obj_i64(o, "end", 0),
		tid          = strings.clone(json_obj_str(o, "tid", "")),
		state        = sched_run_state_from(json_obj_str(o, "st", "done")),
		why          = sched_why_from(json_obj_str(o, "why", "")),
		missed       = json_obj_int(o, "missed", 0),
		err          = strings.clone(json_obj_str(o, "err", "")),
		result       = strings.clone(json_obj_str(o, "result", "")),
		seen         = json_obj_bool(o, "seen", false),
		gate_skipped = json_obj_bool(o, "gate_skipped", false),
		gate_exit    = json_obj_int(o, "gate_exit", 0),
		gate_timeout = json_obj_bool(o, "gate_timeout", false),
		off          = json_obj_i64(o, "off", 0),
		off_ok       = "off" in o,
	}
}

// The schedule's own fields (no runs). `wire` adds what the app shows: next_due and the label.
sched_write_fields :: proc(sb: ^strings.Builder, s: ^Schedule) {
	strings.write_string(sb, `"id":`)
	json_write_str(sb, s.id)
	strings.write_string(sb, `,"name":`)
	json_write_str(sb, s.name)
	strings.write_string(sb, `,"prompt":`)
	json_write_str(sb, s.prompt)
	strings.write_string(sb, `,"model_id":`)
	json_write_str(sb, s.model_id)
	if s.effort != .Default {
		strings.write_string(sb, `,"effort":`)
		json_write_str(sb, effort_wire(s.effort))
	}
	if len(s.extra_args) > 0 {
		strings.write_string(sb, `,"extra_args":`)
		json_write_str(sb, s.extra_args)
	}
	strings.write_string(sb, `,"cwd":`)
	json_write_str(sb, s.cwd)
	fmt.sbprintf(sb, `,"group_idx":%d`, s.group_idx)
	if len(s.host) > 0 {
		strings.write_string(sb, `,"host":`)
		json_write_str(sb, s.host)
		strings.write_string(sb, `,"remote_cwd":`)
		json_write_str(sb, s.remote_cwd)
		strings.write_string(sb, `,"origin":`)
		json_write_str(sb, s.origin)
	}
	strings.write_string(sb, `,"rule":`)
	sched_write_rule(sb, s.rule)
	fmt.sbprintf(sb, `,"paused":%v,"wake_mac":%v,"created":%d,"last_due":%d`, s.paused, s.wake_mac, s.created, s.last_due)
	if s.last_due > 0 && s.due_off_at == s.last_due do fmt.sbprintf(sb, `,"last_off":%d`, s.due_off)
	if len(s.gate_script) > 0 {
		strings.write_string(sb, `,"gate_script":`)
		json_write_str(sb, s.gate_script)
		fmt.sbprintf(sb, `,"gate_timeout_s":%d`, sched_gate_timeout_clamp(s.gate_timeout_s))
	} else if s.gate_timeout_s > 0 && s.gate_timeout_s != SCHED_GATE_TIMEOUT_DEFAULT {
		fmt.sbprintf(sb, `,"gate_timeout_s":%d`, sched_gate_timeout_clamp(s.gate_timeout_s))
	}
	if s.last_gate_skipped_at > 0 {
		fmt.sbprintf(sb, `,"last_gate_skipped_at":%d,"last_gate_exit":%d`, s.last_gate_skipped_at, s.last_gate_exit)
	}
	if len(s.note) > 0 {
		strings.write_string(sb, `,"note":`)
		json_write_str(sb, s.note)
	}
	if s.d1_taken do strings.write_string(sb, `,"d1_taken":true`)
}

sched_from_obj :: proc(o: json.Object) -> Schedule {
	s := Schedule{
		id                   = strings.clone(json_obj_str(o, "id", "")),
		name                 = strings.clone(json_obj_str(o, "name", "")),
		prompt               = strings.clone(json_obj_str(o, "prompt", "")),
		model_id             = strings.clone(json_obj_str(o, "model_id", "")),
		extra_args           = strings.clone(json_obj_str(o, "extra_args", "")),
		cwd                  = strings.clone(json_obj_str(o, "cwd", "")),
		group_idx            = json_obj_int(o, "group_idx", -1),
		host                 = strings.clone(json_obj_str(o, "host", "")),
		remote_cwd           = strings.clone(json_obj_str(o, "remote_cwd", "")),
		origin               = strings.clone(json_obj_str(o, "origin", "")),
		paused               = json_obj_bool(o, "paused", false),
		wake_mac             = json_obj_bool(o, "wake_mac", false),
		gate_script          = strings.clone(strings.trim_space(json_obj_str(o, "gate_script", ""))),
		gate_timeout_s       = sched_gate_timeout_clamp(json_obj_int(o, "gate_timeout_s", 0)),
		last_gate_skipped_at = json_obj_i64(o, "last_gate_skipped_at", 0),
		last_gate_exit       = json_obj_int(o, "last_gate_exit", 0),
		created              = json_obj_i64(o, "created", 0),
		last_due             = json_obj_i64(o, "last_due", 0),
		note                 = strings.clone(json_obj_str(o, "note", "")),
		d1_taken             = json_obj_bool(o, "d1_taken", false),
	}
	if "last_off" in o {
		s.due_off = json_obj_i64(o, "last_off", 0)
		s.due_off_at = s.last_due
	}
	s.effort, _ = effort_parse(json_obj_str(o, "effort", ""))
	if rv, ok := o["rule"]; ok {
		if ro, is_o := rv.(json.Object); is_o do s.rule = sched_rule_from_obj(ro)
	}
	if rv, ok := o["runs"]; ok {
		if arr, is_a := rv.(json.Array); is_a {
			for it in arr {
				if ro, is_o := it.(json.Object); is_o do append(&s.runs, sched_run_from_obj(ro))
			}
		}
	}
	return s
}

// `{"ev":"sched_state","wake_ok":..,"schedules":[...]}` — runs newest first, at most `runs_n`.
sched_build_state_json :: proc(e: ^Sched_Engine, ev_name: string, runs_n: int, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"ev":`)
	json_write_str(&sb, ev_name)
	fmt.sbprintf(&sb, `,"ok":true,"now":%d,"wake_ok":%v,"wake_helper":%v,"schedules":[`, sched_now(e), e.wake_ok, sched_wake_helper_present(e))
	for &s, i in e.list {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_byte(&sb, '{')
		sched_write_fields(&sb, &s)
		fmt.sbprintf(&sb, `,"next_due":%d,"label":`, s.paused ? 0 : s.next_due)
		json_write_str(&sb, sched_rule_label(s.rule, e.zone))
		strings.write_string(&sb, `,"runs":[`)
		k := 0
		for ri := len(s.runs) - 1; ri >= 0 && k < runs_n; ri -= 1 {
			if k > 0 do strings.write_byte(&sb, ',')
			sched_write_run(&sb, &s.runs[ri])
			k += 1
		}
		strings.write_string(&sb, "]}")
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

// ── Journal ─────────────────────────────────────────────────────────────────

sched_append :: proc(e: ^Sched_Engine, line: string) {
	if len(e.path) == 0 do return
	dir := e.path[:max(0, strings.last_index_byte(e.path, '/'))]
	_ = append_or_keep(&e.fd, dir, SCHED_FILE, line, e.no_fsync ? .None : .Fsync)
}

sched_journal_schedule :: proc(e: ^Sched_Engine, s: ^Schedule) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"k":"s",`)
	sched_write_fields(&sb, s)
	strings.write_byte(&sb, '}')
	sched_append(e, strings.to_string(sb))
}

sched_journal_run :: proc(e: ^Sched_Engine, s: ^Schedule, r: ^Sched_Run) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"k":"r","id":`)
	json_write_str(&sb, s.id)
	strings.write_string(&sb, `,"run":`)
	sched_write_run(&sb, r)
	strings.write_byte(&sb, '}')
	sched_append(e, strings.to_string(sb))
}

sched_journal_finish :: proc(e: ^Sched_Engine, s: ^Schedule, r: ^Sched_Run) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"k":"f","id":`)
	json_write_str(&sb, s.id)
	strings.write_string(&sb, `,"rid":`)
	json_write_str(&sb, r.rid)
	fmt.sbprintf(&sb, `,"st":"%s","end":%d`, sched_run_state_str(r.state), r.end)
	if len(r.err) > 0 {
		strings.write_string(&sb, `,"err":`)
		json_write_str(&sb, r.err)
	}
	if len(r.result) > 0 {
		strings.write_string(&sb, `,"result":`)
		json_write_str(&sb, r.result)
	}
	strings.write_byte(&sb, '}')
	sched_append(e, strings.to_string(sb))
}

sched_apply_record :: proc(e: ^Sched_Engine, o: json.Object) {
	id := json_obj_str(o, "id", "")
	switch json_obj_str(o, "k", "") {
	case "s":
		s := sched_from_obj(o)
		if len(s.id) == 0 {
			schedule_destroy(&s)
			return
		}
		if i := sched_find(e, s.id); i >= 0 {
			old := &e.list[i]
			s.runs = old.runs // runs come from their own records
			old.runs = {}
			if s.last_gate_skipped_at == 0 && len(s.gate_script) > 0 && old.last_gate_skipped_at > 0 {
				s.last_gate_skipped_at = old.last_gate_skipped_at
				s.last_gate_exit = old.last_gate_exit
			}
			// The record's own last_due stands: a new one-time date starts again from 0.
			schedule_destroy(old)
			e.list[i] = s
		} else {
			append(&e.list, s)
		}
	case "d":
		if i := sched_find(e, id); i >= 0 {
			schedule_destroy(&e.list[i])
			ordered_remove(&e.list, i)
		}
	case "r":
		i := sched_find(e, id)
		if i < 0 do return
		rv, ok := o["run"]
		if !ok do return
		ro, is_o := rv.(json.Object)
		if !is_o do return
		r := sched_run_from_obj(ro)
		s := &e.list[i]
		if j := sched_find_run(s, r.rid); j >= 0 {
			sched_run_destroy(&s.runs[j])
			s.runs[j] = r
		} else {
			append(&s.runs, r)
		}
		// A run from before a new one-time date (compaction writes the date first) is not that date's run.
		old_date := s.rule.kind == .Once && r.due != s.rule.at
		if r.due > s.last_due && r.why != .Manual && !old_date {
			s.last_due = r.due
			if r.off_ok do s.due_off, s.due_off_at = r.off, r.due
		}
		if r.gate_skipped && r.at >= s.last_gate_skipped_at {
			s.last_gate_skipped_at = r.at
			s.last_gate_exit = r.gate_exit
		}
		sched_trim_runs(s)
	case "f":
		i := sched_find(e, id)
		if i < 0 do return
		s := &e.list[i]
		j := sched_find_run(s, json_obj_str(o, "rid", ""))
		if j < 0 do return
		r := &s.runs[j]
		r.state = sched_run_state_from(json_obj_str(o, "st", "done"))
		r.end = json_obj_i64(o, "end", 0)
		delete(r.err)
		r.err = strings.clone(json_obj_str(o, "err", ""))
		delete(r.result)
		r.result = strings.clone(json_obj_str(o, "result", ""))
	case "v":
		i := sched_find(e, id)
		if i < 0 do return
		rid := json_obj_str(o, "rid", "")
		_ = sched_mark_seen(&e.list[i], rid)
	case "x":
		sched_d1_gone_add(e, id) // diri1_takeover.odin
	case "w":
		clear(&e.wake_ours)
		if tv, ok := o["t"]; ok {
			if arr, is_a := tv.(json.Array); is_a {
				for it in arr {
					#partial switch v in it {
					case json.Integer: append(&e.wake_ours, i64(v))
					case json.Float:   append(&e.wake_ours, i64(v))
					}
				}
			}
		}
	}
}

sched_trim_runs :: proc(s: ^Schedule) {
	for len(s.runs) > SCHED_RUNS_KEPT {
		// Never drop a run that is still working.
		if s.runs[0].state == .Running do break
		sched_run_destroy(&s.runs[0])
		ordered_remove(&s.runs, 0)
	}
}

sched_load :: proc(e: ^Sched_Engine, path: string) -> (bytes: int) {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil do return 0
	defer delete(data)
	start := 0
	for i in 0 ..= len(data) {
		if i < len(data) && data[i] != '\n' do continue
		line := strings.trim_space(string(data[start:i]))
		start = i + 1
		if len(line) < 2 do continue
		v, perr := json.parse_string(line, allocator = context.temp_allocator)
		if perr != .None do continue // torn line
		if o, is_o := v.(json.Object); is_o do sched_apply_record(e, o)
	}
	return len(data)
}

// The whole state as fresh records, replacing the file.
sched_compact :: proc(e: ^Sched_Engine) -> bool {
	if len(e.path) == 0 do return false
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for &s in e.list {
		strings.write_string(&sb, `{"k":"s",`)
		sched_write_fields(&sb, &s)
		strings.write_string(&sb, "}\n")
		for &r in s.runs {
			strings.write_string(&sb, `{"k":"r","id":`)
			json_write_str(&sb, s.id)
			strings.write_string(&sb, `,"run":`)
			sched_write_run(&sb, &r)
			strings.write_string(&sb, "}\n")
		}
	}
	sched_d1_gone_write(e, &sb) // diri1_takeover.odin
	if len(e.wake_ours) > 0 {
		strings.write_string(&sb, `{"k":"w","t":[`)
		for t, i in e.wake_ours do fmt.sbprintf(&sb, i > 0 ? ",%d" : "%d", t)
		strings.write_string(&sb, "]}\n")
	}
	bytes := transmute([]u8)strings.to_string(sb)
	if e.fd > 0 do posix.close(posix.FD(e.fd))
	e.fd = -1
	return diri_atomic_write_file(strings.clone_to_cstring(e.path, context.temp_allocator), raw_data(bytes), i32(len(bytes))) == 0
}

// ── Boot ────────────────────────────────────────────────────────────────────

sched_engine_init :: proc(e: ^Sched_Engine, journal_dir: string, wake_sock := SCHED_WAKE_SOCK) {
	e.fd = -1
	if e.zone.offset == nil do e.zone = SCHED_LOCAL_ZONE
	if len(journal_dir) > 0 do e.path = fmt.aprintf("%s/%s", journal_dir, SCHED_FILE)
	e.wake_sock = strings.clone(wake_sock)
	e.boot_at = sched_now(e)
	if len(e.path) > 0 {
		if sched_load(e, e.path) > SCHED_COMPACT_BYTES do _ = sched_compact(e)
	}
	for &s in e.list {
		e.seq = max(e.seq, i64(len(s.runs)))
		for &r in s.runs do if r.state == .Running do e.running_n += 1
	}
	sched_recompute(e)
	e.wake_dirty = true
}

// Every schedule's next due time and the earliest of them.
sched_recompute :: proc(e: ^Sched_Engine) {
	e.next_check = 0
	now := sched_now(e)
	e.zone_off = sched_zone_offset(e.zone, now)
	for &s in e.list {
		base := s.last_due > 0 ? sched_zone_base(e.zone, &s) : (s.created > 0 ? s.created : now)
		if s.rule.kind == .Once && s.last_due > 0 {
			s.next_due = 0 // ran (or was missed) already
		} else if s.rule.kind == .Once {
			s.next_due = s.rule.at
		} else {
			s.next_due = sched_next_after(s.rule, base, e.zone)
		}
		if s.paused || s.next_due <= 0 do continue
		if e.next_check == 0 || s.next_due < e.next_check do e.next_check = s.next_due
	}
}

// Where to look for the next run after last_due. A clock time ("every day at 7:30") is that time
// wherever the Mac is now: after a move west, the 7:30 that ran in the old zone is 6:30 here, and the
// next run starts from 7:30 here, not from 6:30, so the day doesn't run twice. After a move east it
// doesn't run late. Intervals keep real time between runs and are not moved.
sched_zone_base :: proc(z: Sched_Zone, s: ^Schedule) -> i64 {
	if s.due_off_at != s.last_due {
		s.due_off, s.due_off_at = sched_zone_offset(z, s.last_due), s.last_due
		return s.last_due
	}
	if s.rule.kind != .Weekly || sched_zone_offset(z, s.last_due) == s.due_off do return s.last_due
	wall := s.last_due + s.due_off
	day := sched_floor_div(wall, 86400)
	return sched_local_to_utc(z, day, int(wall - day * 86400))
}

// Before anything fires: if the Mac's zone changed since the next runs were worked out, work them out
// again, so a run set for 7:30 in the old zone doesn't start at 6:30 in the new one.
sched_zone_check :: proc(e: ^Sched_Engine, now: i64) {
	when ODIN_OS != .Windows {
		if e.zone.offset == sched_local_offset do posix.tzset() // the process caches the zone it started in
	}
	if sched_zone_offset(e.zone, now) != e.zone_off do sched_recompute(e)
}

daemon_sched_boot :: proc(d: ^Daemon) {
	sched_engine_init(&d.schedules, journal_dir_for_state(d.state_path, context.temp_allocator))
}

// ── Firing ──────────────────────────────────────────────────────────────────

// `rid`: the run's id when whoever asked for it chose one.
sched_new_run :: proc(e: ^Sched_Engine, s: ^Schedule, due, now: i64, state: Sched_Run_State, why: Sched_Why, missed: int, rid := "") -> ^Sched_Run {
	e.seq += 1
	append(&s.runs, Sched_Run{
		rid    = len(rid) > 0 ? strings.clone(rid) : fmt.aprintf("r%d-%d", now, e.seq),
		due    = due,
		off    = sched_zone_offset(e.zone, due),
		off_ok = true,
		at     = now,
		state  = state,
		why    = why,
		missed = missed,
		seen   = state == .Skipped || state == .Missed,
	})
	return &s.runs[len(s.runs) - 1]
}

sched_last_run_working :: proc(d: ^Daemon, s: ^Schedule) -> bool {
	for ri := len(s.runs) - 1; ri >= 0; ri -= 1 {
		r := &s.runs[ri]
		if r.state != .Running do continue
		if len(r.tid) == 0 do continue
		if ti := store_find_thread(&d.state, r.tid); ti >= 0 && d.state.threads[ti].running do return true
		if daemon_find_job(d, r.tid) >= 0 do return true
	}
	return false
}

// The thread the schedule's newest run used, while it is still open and still matches what the
// schedule launches. -1 = open a new one.
sched_continue_thread :: proc(d: ^Daemon, s: ^Schedule, spec: Model_Spec) -> int {
	for ri := len(s.runs) - 1; ri >= 0; ri -= 1 {
		r := &s.runs[ri]
		if len(r.tid) == 0 do continue
		ti := store_find_thread(&d.state, r.tid)
		if ti < 0 do return -1
		th := &d.state.threads[ti]
		if th.closed_bg || th.host != s.host do return -1
		if len(s.host) == 0 && len(s.cwd) > 0 && th.cwd != s.cwd do return -1
		if model_spec_by_id(th.model_id).provider != spec.provider do return -1
		return ti
	}
	return -1
}

// A schedule shows one row. Its other runs' threads that were never replied to, pinned or still
// working go to Settled. Called when a thread becomes the schedule's conversation, not on every
// run, so one brought back from Settled stays back.
sched_settle_others :: proc(d: ^Daemon, s: ^Schedule, keep: string) {
	for &r in s.runs {
		if len(r.tid) == 0 || r.tid == keep do continue
		ti := store_find_thread(&d.state, r.tid)
		if ti < 0 do continue
		th := &d.state.threads[ti]
		if th.archived || th.pinned || th.running || len(th.queued) > 0 || daemon_find_job(d, th.id) >= 0 do continue
		runs, asked := 0, 0
		for &o in s.runs do if o.tid == th.id do runs += 1
		for &m in th.messages do if m.from_user do asked += 1
		if asked <= runs do th.archived = true
	}
}

// Marks a run read, with every other finished run in the same conversation: opening it shows them
// all. An empty rid means every run.
sched_mark_seen :: proc(s: ^Schedule, rid: string) -> (changed: bool) {
	tid := ""
	if i := sched_find_run(s, rid); i >= 0 do tid = s.runs[i].tid
	for &r in s.runs {
		if r.seen || r.state == .Running do continue
		if len(rid) == 0 || r.rid == rid || (len(tid) > 0 && r.tid == tid) {
			r.seen = true
			changed = true
		}
	}
	return
}

// Starts a run in the schedule's conversation (opening it the first time). Returns the run.
sched_fire :: proc(d: ^Daemon, si: int, due, now: i64, why: Sched_Why, missed: int, rid := "") -> ^Sched_Run {
	e := &d.schedules
	s := &e.list[si]
	spec := model_spec_by_id(s.model_id)
	spec.effort = effort_clamp(spec, s.effort)
	tidx := sched_continue_thread(d, s, spec) // before this run joins the list
	run := sched_new_run(e, s, due, now, .Running, why, missed, rid)

	if tidx < 0 {
		d.next_seq += 1
		th := Store_Thread{
			id             = fmt.aprintf("t-%d-%d", now, d.next_seq),
			group_idx      = s.group_idx,
			title          = strings.clone(s.name),
			cwd            = strings.clone(s.cwd),
			model_id       = strings.clone(spec.id),
			extra_args     = strings.clone(s.extra_args),
			updated_at     = now,
			event_route_id = fmt.aprintf("%s%s", SCHED_ROUTE_PREFIX, s.id),
		}
		if len(s.host) > 0 && remote_valid_target(s.host) {
			th.host = strings.clone(s.host)
			th.remote_cwd = strings.clone(s.remote_cwd)
			th.origin = strings.clone(s.origin)
		}
		inject_at(&d.state.threads, 0, th)
		tidx = 0
	}
	th := &d.state.threads[tidx]
	th.archived = false
	if th.extra_args != s.extra_args {
		delete(th.extra_args)
		th.extra_args = strings.clone(s.extra_args)
	}
	run.tid = strings.clone(th.id)
	turns := 0
	for &r in s.runs do if r.tid == th.id do turns += 1
	if turns <= 2 do sched_settle_others(d, s, th.id)
	e.running_n += 1
	sched_journal_run(e, s, run)

	// Someone is talking to it: the run waits its turn instead of cutting them off.
	if live_choose(d, th, spec, s.cwd, false) == .Queue {
		_ = daemon_enqueue_message(d, tidx, spec, s.prompt, s.cwd, nil)
		e.dirty = true
		return run
	}

	if e.launch_hook != nil {
		e.launch_hook(d, tidx, s)
	} else {
		// A run is not the person choosing a model: keep their default.
		keep := strings.clone(d.state.prefs.default_model, context.temp_allocator)
		_ = daemon_submit(d, tidx, spec, s.prompt, s.cwd, nil)
		if d.state.prefs.default_model != keep {
			delete(d.state.prefs.default_model)
			d.state.prefs.default_model = strings.clone(keep)
		}
		s = &e.list[si]
		run = &s.runs[len(s.runs) - 1]
		if s.wake_mac do run.awake_pid = sched_keep_awake()
	}
	e.dirty = true
	return run
}

// Why a run is late: asleep through the due time, the daemon not running then, or just late.
sched_late_reason :: proc(e: ^Sched_Engine, due, now: i64) -> Sched_Why {
	if now - due <= SCHED_GRACE_S do return .On_Time
	if e.sleep_to > 0 && due >= e.sleep_from - SCHED_GRACE_S && due <= e.sleep_to do return .Asleep
	if due < e.boot_at do return .Closed
	return .Late
}

// ── Pre-run gate checks (0 tokens when check exits non-zero or times out) ───

@(private = "file")
sched_gate_drain_fd :: proc(fd: ^i32) {
	if fd^ < 0 do return
	// Drain and discard stdout/stderr without logging (may contain tokens or secrets).
	buf: [4096]u8
	for _ in 0 ..< 16 {
		n := diri_fd_read_nonblock(fd^, raw_data(buf[:]), i32(len(buf)))
		if n > 0 do continue
		if n < 0 {
			diri_fd_close(fd^)
			fd^ = -1
		}
		break
	}
}

@(private = "file")
sched_gate_close_job :: proc(g: ^Sched_Gate_Job) {
	if g.stdout_fd >= 0 {
		diri_fd_close(g.stdout_fd)
		g.stdout_fd = -1
	}
	if g.stderr_fd >= 0 {
		diri_fd_close(g.stderr_fd)
		g.stderr_fd = -1
	}
	delete(g.sched_id)
	g^ = {}
}

sched_has_pending_gate :: proc(e: ^Sched_Engine, sched_id: string) -> bool {
	for &g in e.gates do if g.sched_id == sched_id do return true
	return false
}

sched_gate_cancel_for :: proc(d: ^Daemon, sched_id: string) {
	e := &d.schedules
	for gi := 0; gi < len(e.gates); {
		if e.gates[gi].sched_id != sched_id {
			gi += 1
			continue
		}
		g := &e.gates[gi]
		if g.pid > 0 {
			diri_proc_kill_group(g.pid)
			ec: i32
			if diri_proc_wait_nonblock(g.pid, &ec) == 0 do append(&d.reap_pids, g.pid)
		}
		sched_gate_close_job(g)
		ordered_remove(&e.gates, gi)
	}
}

sched_record_gate_skip :: proc(e: ^Sched_Engine, si: int, due, now: i64, why: Sched_Why, missed, exit_code: int, timed_out: bool) {
	s := &e.list[si]
	r := sched_new_run(e, s, due, now, .Skipped, why, missed)
	r.end = now
	r.gate_skipped = true
	r.gate_exit = exit_code
	r.gate_timeout = timed_out
	s.last_gate_skipped_at = now
	s.last_gate_exit = exit_code
	sched_journal_run(e, s, r)
	sched_trim_runs(s)
	e.dirty = true
	e.wake_dirty = true
}

sched_gate_start :: proc(d: ^Daemon, si: int, due, now: i64, why: Sched_Why, missed: int) {
	e := &d.schedules
	s := &e.list[si]
	script := strings.trim_space(s.gate_script)
	if len(script) == 0 {
		_ = sched_fire(d, si, due, now, why, missed)
		return
	}
	// Never run the check in an unintended directory when the schedule's cwd is missing.
	if len(s.cwd) > 0 && !os.is_dir(s.cwd) {
		sched_record_gate_skip(e, si, due, now, why, missed, SCHED_GATE_EXIT_SPAWN, false)
		return
	}
	cscript := strings.clone_to_cstring(script, context.temp_allocator)
	ccwd := len(s.cwd) > 0 ? strings.clone_to_cstring(s.cwd, context.temp_allocator) : cstring("")
	when ODIN_OS == .Windows {
		argv := [?]cstring{"cmd", "/C", cscript, nil}
	} else {
		argv := [?]cstring{"/bin/sh", "-c", cscript, nil}
	}
	pid, out_fd, err_fd: i32 = -1, -1, -1
	if diri_proc_spawn_argv(raw_data(argv[:]), ccwd, &pid, &out_fd, &err_fd) != 0 {
		sched_record_gate_skip(e, si, due, now, why, missed, SCHED_GATE_EXIT_SPAWN, false)
		return
	}
	timeout_ms := e.gate_timeout_override_ms > 0 ? e.gate_timeout_override_ms : i64(sched_gate_timeout_clamp(s.gate_timeout_s)) * 1000
	append(&e.gates, Sched_Gate_Job{
		sched_id   = strings.clone(s.id),
		due        = due,
		at         = now,
		why        = why,
		missed     = missed,
		pid        = pid,
		stdout_fd  = out_fd,
		stderr_fd  = err_fd,
		started_ms = diri_awake_ms(),
		timeout_ms = timeout_ms,
	})
}

sched_poll_gates :: proc(d: ^Daemon, now: i64) {
	e := &d.schedules
	for gi := 0; gi < len(e.gates); {
		g := &e.gates[gi]
		sched_gate_drain_fd(&g.stdout_fd)
		sched_gate_drain_fd(&g.stderr_fd)
		ec: i32 = 0
		waited := diri_proc_wait_nonblock(g.pid, &ec)
		elapsed_ms := diri_awake_ms() - g.started_ms
		if waited == 0 && elapsed_ms < g.timeout_ms {
			gi += 1
			continue
		}
		timed_out := waited == 0
		if timed_out {
			diri_proc_kill_group(g.pid)
			if diri_proc_wait_nonblock(g.pid, &ec) == 0 do append(&d.reap_pids, g.pid)
		}
		sid := strings.clone(g.sched_id, context.temp_allocator)
		due, why, missed := g.due, g.why, g.missed
		sched_gate_close_job(g)
		ordered_remove(&e.gates, gi)

		si := sched_find(e, sid)
		if si < 0 do continue
		if !timed_out && waited > 0 && ec == 0 {
			_ = sched_fire(d, si, due, now, why, missed)
		} else {
			code := timed_out ? SCHED_GATE_EXIT_TIMEOUT : (waited > 0 ? int(ec) : SCHED_GATE_EXIT_SPAWN)
			sched_record_gate_skip(e, si, due, now, why, missed, code, timed_out)
		}
	}
}

sched_handle_due :: proc(d: ^Daemon, si: int, now: i64) -> (started: bool) {
	e := &d.schedules
	s := &e.list[si]
	latest := s.next_due
	missed := 0
	if sched_rule_recurs(s.rule) {
		for _ in 0 ..< 100_000 {
			n := sched_next_after(s.rule, latest, e.zone)
			if n <= 0 || n > now do break
			latest = n
			missed += 1
		}
	}
	why := sched_late_reason(e, latest, now)
	if now - latest > SCHED_CATCH_UP_S {
		r := sched_new_run(e, s, latest, now, .Missed, why, missed)
		sched_journal_run(e, s, r)
	} else if sched_last_run_working(d, s) || sched_has_pending_gate(e, s.id) {
		r := sched_new_run(e, s, latest, now, .Skipped, why, missed)
		sched_journal_run(e, s, r)
	} else if len(strings.trim_space(s.gate_script)) > 0 {
		sched_gate_start(d, si, latest, now, why, missed)
		s = &e.list[si]
		started = true
	} else {
		_ = sched_fire(d, si, latest, now, why, missed)
		s = &e.list[si]
		started = true
	}
	s.last_due = latest
	sched_trim_runs(s)
	e.dirty = true
	e.wake_dirty = true
	return
}

// One-line result for the review list: the reply's first non-empty line.
sched_result_line :: proc(th: ^Store_Thread, allocator := context.allocator) -> string {
	for mi := len(th.messages) - 1; mi >= 0; mi -= 1 {
		m := &th.messages[mi]
		if m.from_user do break
		text := strings.trim_space(m.text)
		if len(text) == 0 do continue
		for line in strings.split_lines_iterator(&text) {
			l := strings.trim(line, " \t#*>-`")
			if len(l) == 0 do continue
			if len(l) > 160 {
				k := 160
				for k > 0 && (l[k] & 0xC0) == 0x80 do k -= 1
				l = l[:k]
			}
			return strings.clone(l, allocator)
		}
	}
	return ""
}

sched_check_finished :: proc(d: ^Daemon, now: i64) {
	e := &d.schedules
	n := 0
	for &s in e.list {
		for &r in s.runs {
			if r.state != .Running do continue
			ti := len(r.tid) > 0 ? store_find_thread(&d.state, r.tid) : -1
			if ti >= 0 && (d.state.threads[ti].running || daemon_find_job(d, r.tid) >= 0) {
				n += 1
				continue
			}
			if ti >= 0 && d.state.threads[ti].limit.resume_at > 0 { // usage_limit.odin: it goes on at the reset
				sched_stop_awake(&r.awake_pid) // which can be hours away
				n += 1
				continue
			}
			r.end = now
			r.state = .Done
			if ti >= 0 {
				th := &d.state.threads[ti]
				if len(th.last_error) > 0 {
					r.state = .Failed
					r.err = strings.clone(th.last_error)
				}
				r.result = sched_result_line(th)
			}
			sched_stop_awake(&r.awake_pid)
			sched_journal_finish(e, &s, &r)
			e.dirty = true
		}
	}
	e.running_n = n
}

// Called once per daemon loop pass.
sched_tick :: proc(d: ^Daemon) {
	e := &d.schedules
	now := sched_now(e)
	if len(e.gates) > 0 {
		sched_poll_gates(d, now)
	}
	if e.running_n > 0 && now >= e.finish_check {
		e.finish_check = now + 1
		sched_check_finished(d, now)
	}
	if e.next_check > 0 && now >= e.next_check {
		sched_zone_check(e, now)
		for i := 0; i < len(d.schedules.list); i += 1 {
			s := &d.schedules.list[i]
			if s.paused || s.next_due <= 0 || s.next_due > now do continue
			// What came due during a sleep would all start in the same second, before the network is
			// back: late runs go one at a time.
			late := now - s.next_due > SCHED_GRACE_S
			if late && now < e.late_after do continue
			if sched_handle_due(d, i, now) && late do e.late_after = now + SCHED_LATE_GAP_S
		}
		sched_recompute(e)
		if e.next_check > 0 && e.next_check < now do e.next_check = now + 1
	}
	if e.wake_dirty || (e.wake_sync_at > 0 && now - e.wake_sync_at > 600 && sched_any_wake(e)) {
		e.wake_dirty = false
		sched_wake_sync(e, now)
	}
	if e.dirty {
		e.dirty = false
		line := sched_build_state_json(e, "sched_state", 20)
		daemon_broadcast_line(d, line)
	}
}

// ── Waking the Mac ──────────────────────────────────────────────────────────

sched_any_wake :: proc(e: ^Sched_Engine) -> bool {
	for &s in e.list do if s.wake_mac && !s.paused do return true
	return false
}

sched_wake_helper_present :: proc(e: ^Sched_Engine) -> bool {
	return len(e.wake_sock) > 0 && os.exists(e.wake_sock)
}

// One request line, one reply line.
sched_wake_call :: proc(sock, req: string) -> (reply: json.Object, ok: bool) {
	fd := diri_uds_connect(strings.clone_to_cstring(sock, context.temp_allocator))
	if fd < 0 do return nil, false
	defer diri_fd_close(fd)
	if !daemon_send_line(fd, req) do return nil, false
	// The helper answers in well under a second; give up after 1.5 s.
	buf: [8192]u8
	n := 0
	for _ in 0 ..< 15 {
		fds := [1]i32{fd}
		ready := [1]u8{0}
		if diri_fd_poll(raw_data(fds[:]), 1, 100, raw_data(ready[:])) <= 0 do continue
		k := diri_fd_read_nonblock(fd, raw_data(buf[n:]), i32(len(buf) - n))
		if k < 0 do break
		n += int(k)
		if n > 0 && (buf[n - 1] == '\n' || n == len(buf)) do break
	}
	line := strings.trim_space(string(buf[:n]))
	if len(line) == 0 do return nil, false
	v, err := json.parse_string(line, allocator = context.temp_allocator)
	if err != .None do return nil, false
	o, is_o := v.(json.Object)
	return o, is_o && json_obj_bool(o, "ok", false)
}

// Our wake times: 2 minutes before each waking schedule's next run, at most 35 days out.
sched_wake_wanted :: proc(e: ^Sched_Engine, now: i64, out: ^[dynamic]i64) {
	for &s in e.list {
		if !s.wake_mac || s.paused || s.next_due <= 0 do continue
		t := s.next_due - SCHED_WAKE_LEAD_S
		if t <= now + 60 || t > now + 35 * 86400 do continue
		append(out, t * 1000)
	}
}

// The helper keeps one list per user: keep every wake we didn't ask for, swap ours.
sched_wake_merge :: proc(existing, ours_before, wanted: []i64, out: ^[dynamic]i64) {
	for t in existing {
		mine := false
		for o in ours_before do if o == t {mine = true; break}
		if !mine do append(out, t)
	}
	for t in wanted {
		dup := false
		for x in out do if x == t {dup = true; break}
		if !dup do append(out, t)
	}
}

sched_wake_sync :: proc(e: ^Sched_Engine, now: i64) {
	e.wake_sync_at = now
	wanted := make([dynamic]i64, 0, 8, context.temp_allocator)
	sched_wake_wanted(e, now, &wanted)
	if len(wanted) == 0 && len(e.wake_ours) == 0 do return
	if !sched_wake_helper_present(e) {
		e.wake_ok = false
		return
	}
	st, ok := sched_wake_call(e.wake_sock, `{"op":"status"}`)
	if !ok {
		e.wake_ok = false
		e.dirty = true
		return
	}
	existing := make([dynamic]i64, 0, 8, context.temp_allocator)
	if wv, has := st["wakesMs"]; has {
		if arr, is_a := wv.(json.Array); is_a {
			for it in arr {
				#partial switch v in it {
				case json.Integer: append(&existing, i64(v))
				case json.Float:   append(&existing, i64(v))
				}
			}
		}
	}
	merged := make([dynamic]i64, 0, 16, context.temp_allocator)
	sched_wake_merge(existing[:], e.wake_ours[:], wanted[:], &merged)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"setWakes","timesMs":[`)
	for t, i in merged do fmt.sbprintf(&sb, i > 0 ? ",%d" : "%d", t)
	strings.write_string(&sb, "]}")
	_, ok2 := sched_wake_call(e.wake_sock, strings.to_string(sb))
	was := e.wake_ok
	e.wake_ok = ok2
	if ok2 {
		clear(&e.wake_ours)
		for t in wanted do append(&e.wake_ours, t)
		wsb := strings.builder_make(context.temp_allocator)
		strings.write_string(&wsb, `{"k":"w","t":[`)
		for t, i in e.wake_ours do fmt.sbprintf(&wsb, i > 0 ? ",%d" : "%d", t)
		strings.write_string(&wsb, "]}")
		sched_append(e, strings.to_string(wsb))
	}
	if was != e.wake_ok do e.dirty = true
}

// Hold off idle sleep while a waking schedule's run works (killed when the run ends).
sched_keep_awake :: proc() -> i32 {
	argv := [?]cstring{"/usr/bin/caffeinate", "-i", "-t", "7200", nil}
	pid, ofd, efd: i32 = -1, -1, -1
	if diri_proc_spawn_argv(raw_data(argv[:]), "", &pid, &ofd, &efd) != 0 do return 0
	if ofd >= 0 do diri_fd_close(ofd)
	if efd >= 0 do diri_fd_close(efd)
	return pid
}

// Kill and reap caffeinate without leaving <defunct> zombies in the daemon process table.
sched_stop_awake :: proc(pid_ptr: ^i32) {
	if pid_ptr == nil || pid_ptr^ <= 0 do return
	pid := pid_ptr^
	pid_ptr^ = 0
	diri_proc_kill_group(pid)
	code: i32
	if diri_proc_wait_nonblock(pid, &code) == 0 && g_daemon_out != nil {
		append(&g_daemon_out.reap_pids, pid)
	}
}

// ── Ops (app and MCP) ───────────────────────────────────────────────────────

sched_reply :: proc(ok: bool, err := "", extra := "") -> string {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"ev":"mcp_result","ok":%v`, ok)
	if len(err) > 0 {
		strings.write_string(&sb, `,"error":`)
		json_write_str(&sb, err)
	}
	strings.write_string(&sb, extra)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// When in an op: "when" (words), "cron", "in_minutes", "at_ms", or a "rule" object.
sched_rule_from_op :: proc(o: json.Object, now: i64, z: Sched_Zone) -> (r: Sched_Rule, ok: bool, err: string) {
	if w := strings.trim_space(json_obj_str(o, "when", "")); len(w) > 0 {
		toks := sched_tokenize(w)
		p := sched_parse_phrase(toks, 0, now, z)
		if !p.ok || p.end < len(toks) do return {}, false, fmt.tprintf("Couldn't read the time \"%s\". Try \"every weekday at 9:00\", \"every 2 hours\" or \"tomorrow at 8:00\".", w)
		return p.rule, true, ""
	}
	if c := strings.trim_space(json_obj_str(o, "cron", "")); len(c) > 0 {
		rr, okc := sched_rule_from_cron(c)
		if !okc do return {}, false, "Unsupported cron. Use \"M H * * DOW\", \"*/N * * * *\" or pass when in words."
		return rr, true, ""
	}
	if _, has := o["in_minutes"]; has {
		m := json_obj_i64(o, "in_minutes", 0)
		if m < 1 do return {}, false, "in_minutes must be at least 1"
		return Sched_Rule{kind = .Once, at = now + m * 60}, true, ""
	}
	if _, has := o["at_ms"]; has {
		at := json_obj_i64(o, "at_ms", 0) / 1000
		if at <= now do return {}, false, "at_ms is in the past"
		return Sched_Rule{kind = .Once, at = at}, true, ""
	}
	if rv, has := o["rule"]; has {
		if ro, is_o := rv.(json.Object); is_o {
			rr := sched_rule_from_obj(ro)
			if sched_rule_valid(rr) do return rr, true, ""
		}
	}
	return {}, false, "Say when: when (e.g. \"every weekday at 9:00\"), cron, in_minutes or at_ms"
}

// An id the app proposes for a new schedule, so it can show the schedule before the reply.
sched_id_ok :: proc(id: string) -> bool {
	if len(id) < 2 || len(id) > 48 do return false
	for b in transmute([]u8)id {
		if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '-') do return false
	}
	return true
}

// sched_upsert: {schedule:{...}} from the app, or flat MCP arguments. Returns the reply line.
sched_op_upsert :: proc(d: ^Daemon, obj: json.Object) -> string {
	e := &d.schedules
	now := sched_now(e)
	o := obj
	if sv, ok := obj["schedule"]; ok {
		if so, is_o := sv.(json.Object); is_o do o = so
	}
	id := strings.trim_space(json_obj_str(o, "id", json_obj_str(o, "schedule_id", "")))
	idx := len(id) > 0 ? sched_find(e, id) : -1
	if len(id) > 0 && idx < 0 do return sched_reply(false, "No schedule with that id")

	rule, rok, rerr := sched_rule_from_op(o, now, e.zone)
	if !rok && idx >= 0 && !("when" in o) && !("cron" in o) && !("in_minutes" in o) && !("at_ms" in o) && !("rule" in o) {
		rule, rok = e.list[idx].rule, true
	}
	if !rok do return sched_reply(false, rerr)
	if rule.kind == .Interval && rule.every_min < SCHED_MIN_EVERY do return sched_reply(false, "Runs need at least 5 minutes between them")

	// Defaults come from the calling session (MCP) or the schedule being edited.
	caller: ^Store_Thread
	if cid := json_obj_str(obj, "caller_session_id", ""); len(cid) > 0 {
		if ti := store_find_thread(&d.state, cid); ti >= 0 do caller = &d.state.threads[ti]
	}
	prev: ^Schedule = idx >= 0 ? &e.list[idx] : nil
	pick :: proc(o: json.Object, key, prev_v, caller_v: string) -> string {
		if v, ok := o[key]; ok {
			if s, is_s := v.(json.String); is_s do return strings.trim_space(s)
		}
		if len(prev_v) > 0 do return prev_v
		return caller_v
	}
	prompt := pick(o, "prompt", prev != nil ? prev.prompt : "", "")
	if len(prompt) == 0 do return sched_reply(false, "Missing prompt")
	model := pick(o, "model_id", prev != nil ? prev.model_id : "", caller != nil ? caller.model_id : "")
	if len(model) > 0 {
		if spec, matched := mention_resolve_model(model); matched do model = spec.id
	}
	if len(model) == 0 do model = len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : model_default_id()
	eff := prev != nil ? prev.effort : .Default
	if _, has_eff := o["effort"]; has_eff {
		e_val, ok_e := effort_parse_or_default(json_obj_str(o, "effort", ""))
		if !ok_e do return sched_reply(false, "Unknown effort level (use default, none, minimal, low, medium, high, xhigh, max, ultra, or persistent)")
		eff = e_val
	}
	extra_args := prev != nil ? prev.extra_args : ""
	if ea, has_ea, ea_err := agent_extra_args_from_json(o, "extra_args", context.temp_allocator); has_ea {
		if len(ea_err) > 0 do return sched_reply(false, ea_err)
		extra_args = ea
	}
	cwd := pick(o, "cwd", prev != nil ? prev.cwd : "", caller != nil ? caller.cwd : "")
	host := pick(o, "host", prev != nil ? prev.host : "", caller != nil ? caller.host : "")
	if host == "local" || host == "This Mac" do host = ""
	if len(host) > 0 && !remote_valid_target(host) do return sched_reply(false, "Unknown host")
	name := pick(o, "name", prev != nil ? prev.name : "", "")
	if len(name) == 0 do name = clean_provisional_title(prompt)
	group := json_obj_int(o, "group_idx", prev != nil ? prev.group_idx : (caller != nil ? caller.group_idx : -1))
	if !("group_idx" in o) && prev == nil && caller == nil && len(cwd) > 0 {
		for &g, gi in d.state.groups do if g.path == cwd || strings.has_prefix(cwd, fmt.tprintf("%s/", g.path)) {group = gi; break}
	}

	new_id := strings.trim_space(json_obj_str(o, "new_id", ""))
	if idx >= 0 || !sched_id_ok(new_id) || sched_find(e, new_id) >= 0 do new_id = ""
	gate_script := pick(o, "gate_script", prev != nil ? prev.gate_script : "", "")
	gate_timeout_s := prev != nil ? sched_gate_timeout_clamp(prev.gate_timeout_s) : SCHED_GATE_TIMEOUT_DEFAULT
	if _, has_gt := o["gate_timeout_s"]; has_gt {
		gate_timeout_s = sched_gate_timeout_clamp(json_obj_int(o, "gate_timeout_s", SCHED_GATE_TIMEOUT_DEFAULT))
	}
	keep_gate_skip := prev != nil && len(gate_script) > 0
	s := Schedule{
		id                   = idx >= 0 ? strings.clone(id) : (len(new_id) > 0 ? strings.clone(new_id) : fmt.aprintf("s%d-%d", now, d.next_seq + 1 + e.seq)),
		name                 = strings.clone(name),
		prompt               = strings.clone(prompt),
		model_id             = strings.clone(model),
		effort               = eff,
		extra_args           = strings.clone(extra_args),
		cwd                  = strings.clone(cwd),
		group_idx            = group,
		host                 = strings.clone(host),
		remote_cwd           = strings.clone(pick(o, "remote_cwd", prev != nil ? prev.remote_cwd : "", caller != nil ? caller.remote_cwd : "")),
		origin               = strings.clone(pick(o, "origin", prev != nil ? prev.origin : "", caller != nil ? caller.origin : "")),
		rule                 = rule,
		paused               = json_obj_bool(o, "paused", prev != nil ? prev.paused : false),
		wake_mac             = json_obj_bool(o, "wake_mac", prev != nil ? prev.wake_mac : false),
		gate_script          = strings.clone(gate_script),
		gate_timeout_s       = gate_timeout_s,
		last_gate_skipped_at = keep_gate_skip ? prev.last_gate_skipped_at : 0,
		last_gate_exit       = keep_gate_skip ? prev.last_gate_exit : 0,
		created              = prev != nil ? prev.created : now,
		note                 = strings.clone(prev != nil ? prev.note : ""),
		d1_taken             = prev != nil ? prev.d1_taken : false, // an edit doesn't hand it back to Diri 1.0
	}
	e.seq += 1
	if prev != nil {
		// A new time starts counting from now, so an edit never fires a burst of "missed" runs.
		s.last_due = prev.rule == rule ? prev.last_due : now
		if prev.rule != rule && rule.kind == .Once do s.last_due = 0
		s.runs = prev.runs
		prev.runs = {}
		schedule_destroy(prev)
		e.list[idx] = s
	} else {
		append(&e.list, s)
		idx = len(e.list) - 1
	}
	sp := &e.list[idx]
	if sp.rule.kind != .Once && sp.last_due == 0 do sp.last_due = now
	sched_journal_schedule(e, sp)
	sched_recompute(e)
	e.dirty = true
	e.wake_dirty = true

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `,"id":`)
	json_write_str(&sb, sp.id)
	strings.write_string(&sb, `,"name":`)
	json_write_str(&sb, sp.name)
	strings.write_string(&sb, `,"model_id":`)
	json_write_str(&sb, sp.model_id)
	if sp.effort != .Default {
		strings.write_string(&sb, `,"effort":`)
		json_write_str(&sb, effort_wire(sp.effort))
	}
	if len(sp.extra_args) > 0 {
		strings.write_string(&sb, `,"extra_args":`)
		json_write_str(&sb, sp.extra_args)
	}
	if len(sp.gate_script) > 0 {
		strings.write_string(&sb, `,"gate_script":`)
		json_write_str(&sb, sp.gate_script)
		fmt.sbprintf(&sb, `,"gate_timeout_s":%d`, sched_gate_timeout_clamp(sp.gate_timeout_s))
	}
	strings.write_string(&sb, `,"label":`)
	json_write_str(&sb, sched_rule_label(sp.rule, e.zone))
	nb: [48]u8
	strings.write_string(&sb, `,"next":`)
	json_write_str(&sb, sched_when_label(nb[:], sp.next_due, now, e.zone))
	fmt.sbprintf(&sb, `,"next_due_ms":%d`, sp.next_due * 1000)
	return sched_reply(true, "", strings.to_string(sb))
}

sched_handle_op :: proc(d: ^Daemon, op: string, obj: json.Object) -> string {
	e := &d.schedules
	id := strings.trim_space(json_obj_str(obj, "id", json_obj_str(obj, "schedule_id", "")))
	switch op {
	case "sched_state":
		return sched_build_state_json(e, json_obj_bool(obj, "mcp", false) ? "mcp_result" : "sched_state", json_obj_int(obj, "runs", 20))
	case "sched_upsert":
		return sched_op_upsert(d, obj)
	case "sched_import":
		return sched_op_import(d, obj) // diri1_schedules.odin
	case "sched_delete":
		i := sched_find(e, id)
		if i < 0 do return sched_reply(false, "No schedule with that id")
		sched_gate_cancel_for(d, id)
		for &r in e.list[i].runs do sched_stop_awake(&r.awake_pid)
		schedule_destroy(&e.list[i])
		ordered_remove(&e.list, i)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"k":"d","id":`)
		json_write_str(&sb, id)
		strings.write_byte(&sb, '}')
		sched_append(e, strings.to_string(sb))
		sched_d1_gone_record(e, id) // diri1_takeover.odin
		sched_recompute(e)
		e.dirty = true
		e.wake_dirty = true
		return sched_reply(true)
	case "sched_set":
		i := sched_find(e, id)
		if i < 0 do return sched_reply(false, "No schedule with that id")
		s := &e.list[i]
		was_paused := s.paused
		s.paused = json_obj_bool(obj, "paused", s.paused)
		s.wake_mac = json_obj_bool(obj, "wake_mac", s.wake_mac)
		if was_paused && !s.paused && d1_note_waiting(s.note) do s.d1_taken = false // on here while 1.0 runs: "run in both"
		if nv, has := obj["note"].(json.String); has {
			delete(s.note)
			s.note = strings.clone(nv)
		} else if was_paused && !s.paused && len(s.note) > 0 {
			delete(s.note) // the note explained the pause
			s.note = ""
		}
		// Resuming starts from now: no catch-up for the time it was paused.
		if was_paused && !s.paused && s.rule.kind != .Once do s.last_due = sched_now(e)
		sched_journal_schedule(e, s)
		sched_recompute(e)
		e.dirty = true
		e.wake_dirty = true
		return sched_reply(true)
	case "sched_run_now":
		i := sched_find(e, id)
		if i < 0 do return sched_reply(false, "No schedule with that id")
		// A caller that may have to ask twice (the phone) names the run: asking again finds the first.
		rid := json_obj_str(obj, "rid", "")
		if !sched_id_ok(rid) do rid = ""
		r: ^Sched_Run
		if ri := len(rid) > 0 ? sched_find_run(&e.list[i], rid) : -1; ri >= 0 {
			r = &e.list[i].runs[ri]
		} else {
			if sched_last_run_working(d, &e.list[i]) do return sched_reply(false, "The last run is still working")
			now := sched_now(e)
			r = sched_fire(d, i, now, now, .Manual, 0, rid)
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `,"session_id":`)
		json_write_str(&sb, r.tid)
		return sched_reply(true, "", strings.to_string(sb))
	case "sched_seen":
		i := sched_find(e, id)
		if i < 0 do return sched_reply(false)
		rid := json_obj_str(obj, "rid", "")
		changed := sched_mark_seen(&e.list[i], rid)
		if changed {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"k":"v","id":`)
			json_write_str(&sb, id)
			strings.write_string(&sb, `,"rid":`)
			json_write_str(&sb, rid)
			strings.write_byte(&sb, '}')
			sched_append(e, strings.to_string(sb))
			e.dirty = true
		}
		return sched_reply(true)
	}
	return sched_reply(false, "Unknown op")
}

// daemon.odin calls this for every sched_* op; the reply goes back to the asking client.
daemon_sched_op :: proc(d: ^Daemon, client_fd: i32, op: string, obj: json.Object) -> (reply: string) {
	reply = sched_handle_op(d, op, obj)
	if client_fd >= 0 do daemon_send_line(client_fd, reply)
	if d.schedules.dirty {
		d.schedules.dirty = false
		daemon_broadcast_line(d, sched_build_state_json(&d.schedules, "sched_state", 20))
	}
	return
}

daemon_sched_send_state :: proc(d: ^Daemon, fd: i32) {
	daemon_send_line(fd, sched_build_state_json(&d.schedules, "sched_state", 20))
}

// ── Import (Diri 1.0, diri1_schedules.odin) ────────────────────────────────

// The model a 1.0 agent kind runs as here: the person's default when it is that agent's, else the
// agent's first model. Claude falls back to Odin's built-in default; others can't be guessed.
sched_import_model :: proc(d: ^Daemon, agent: string) -> (string, bool) {
	prov := Agent_Provider.Acp
	known := true
	switch agent {
	case "claude": prov = .Claude
	case "codex":  prov = .Codex
	case "gemini": prov = .Gemini
	case:          known = false
	}
	if known {
		def := d.state.prefs.default_model
		if len(def) > 0 && model_spec_by_id(def).id == def && model_spec_by_id(def).provider == prov do return def, true
	}
	if spec, ok := mention_resolve_model(agent); ok && (!known || spec.provider == prov) do return spec.id, true
	if known && prov == .Claude do return CLAUDE_DEFAULT_MODEL_ID, true
	return "", false
}

// sched_import: {schedule:{id,name,prompt,agent,cwd,host?,remote_cwd?,rule,paused,wake_mac,
// created,note?,runs:[…]}}. Adds it once; an id already here is left exactly as it is.
sched_op_import :: proc(d: ^Daemon, obj: json.Object) -> string {
	e := &d.schedules
	now := sched_now(e)
	o := obj
	if sv, ok := obj["schedule"].(json.Object); ok do o = sv
	id := strings.trim_space(json_obj_str(o, "id", ""))
	if !sched_id_ok(id) do return sched_reply(false, "Bad id")
	if sched_find(e, id) >= 0 || sched_d1_gone(e, id) {
		return sched_reply(true, "", fmt.tprintf(`,"id":"%s","added":false`, id))
	}
	rule: Sched_Rule
	if ro, ok := o["rule"].(json.Object); ok do rule = sched_rule_from_obj(ro)
	if !sched_rule_valid(rule) do return sched_reply(false, "Unsupported time")
	prompt := strings.trim_space(json_obj_str(o, "prompt", ""))
	if len(prompt) == 0 do return sched_reply(false, "Missing prompt")
	model, mok := sched_import_model(d, json_obj_str(o, "agent", ""))
	if !mok do return sched_reply(false, "No model for that agent")
	cwd := json_obj_str(o, "cwd", "")
	host := json_obj_str(o, "host", "")
	group := -1
	if len(host) == 0 && len(cwd) > 0 {
		for &g, gi in d.state.groups do if g.path == cwd || strings.has_prefix(cwd, fmt.tprintf("%s/", g.path)) {group = gi; break}
	}
	name := json_obj_str(o, "name", "")
	if len(name) == 0 do name = clean_provisional_title(prompt)
	s := Schedule{
		id         = strings.clone(id),
		name       = strings.clone(name),
		prompt     = strings.clone(prompt),
		model_id   = strings.clone(model),
		cwd        = strings.clone(cwd),
		group_idx  = group,
		host       = strings.clone(host),
		remote_cwd = strings.clone(json_obj_str(o, "remote_cwd", "")),
		origin     = strings.clone(json_obj_str(o, "origin", "")),
		rule       = rule,
		paused     = json_obj_bool(o, "paused", true),
		wake_mac   = json_obj_bool(o, "wake_mac", false),
		created    = json_obj_i64(o, "created", now),
		note       = strings.clone(json_obj_str(o, "note", "")),
	}
	if ra, ok := o["runs"].(json.Array); ok {
		for it in ra {
			ro, is_o := it.(json.Object)
			if !is_o do continue
			r := sched_run_from_obj(ro)
			if r.state == .Running do r.state = .Done // a 1.0 session, never one of ours
			if r.why != .Manual && r.due > s.last_due do s.last_due = r.due
			append(&s.runs, r)
		}
	}
	// Nothing it missed while it lived in 1.0 fires here: it counts from now.
	if rule.kind != .Once {
		s.last_due = max(s.last_due, now)
	} else if rule.at <= now {
		s.last_due = rule.at
	}
	append(&e.list, s)
	sp := &e.list[len(e.list) - 1]
	sched_trim_runs(sp)
	sched_journal_schedule(e, sp)
	for &r in sp.runs do sched_journal_run(e, sp, &r)
	sched_recompute(e)
	e.dirty = true
	e.wake_dirty = true
	return sched_reply(true, "", fmt.tprintf(`,"id":"%s","added":true`, id))
}
