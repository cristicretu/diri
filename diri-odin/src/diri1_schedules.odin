package diri

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:c"

// Diri 1.0's scheduled tasks, brought over to Diri Odin.
//
// Where 1.0 keeps them: its Rust Engine owns `schedules-v1.sqlite` beside its socket
// (~/Library/Application Support/Dirijor/), table `schedules_v1(id TEXT, record TEXT)`. Each record
// is one JSON ScheduleRecord (diri-proto/src/schedules.rs):
//   {"id":"sched_…","title","when":{"kind":"cron","expr"} | {"kind":"once","at":ms} |
//    {"kind":"files","folder",…}, "spawn":{"kind":{"claudeCode":{}},"cwd","initialPrompt","host"?},
//    "catchUpWindowMs","keepAwake","wakeMac","enabled","createdAt","revision","nextDue"?,
//    "runs":[{"dueAt","firedAt","outcome":"onTime|late|missed|failed|manual","lateReason"?,
//             "collapsed"?,"sessionId"?,"error"?}]}
// The database is only ever opened read-only. Changing a 1.0 schedule goes through 1.0's own
// control socket (`daemon.sock`, newline-delimited JSON: {"id","method","params"} →
// {"id","ok"} | {"id","err"}): `schedule.list`, then `schedule.update` with the same spec and
// `enabled` flipped. Nothing else of 1.0 is touched: its agents keep running.
//
// Imports are idempotent: an imported schedule's id is derived from 1.0's id, and the daemon
// skips an id it already has (so edits made in Odin since are kept). They arrive paused, with
// the note D1_NOTE_RUNNING when 1.0 still runs them, so the two apps never fire the same job.
// "Move from Diri 1.0" (diri1_move_ui.odin) then pauses them in 1.0 and resumes them here; the
// ids it moved are kept in <data dir>/diri1_move.json so "Move back" can undo exactly that.

D1_NOTE_RUNNING :: "Paused: still running in Diri 1.0"
D1_MOVE_FILE    :: "diri1_move.json"
D1_SCHED_DB     :: "schedules-v1.sqlite"
D1_RPC_MAX      :: 16 << 20

D1_Run :: struct {
	due_ms, fired_ms: f64,
	outcome:          string,
	late_reason:      string,
	collapsed:        int,
	error:            string,
}

D1_Sched :: struct {
	id, title:  string,
	when_kind:  string, // "cron", "once", "files"
	expr:       string,
	at_ms:      f64,
	agent:      string, // 1.0 AgentKind id ("claudeCode", "codex", …)
	cwd:        string,
	prompt:     string,
	host:       string, // 1.0 HostEntry id; "" = this Mac
	enabled:    bool,
	wake_mac:   bool,
	created_ms: f64,
	runs:       []D1_Run, // oldest first
	raw:        string,   // the whole record, for sending its spec back with schedule.update
}

D1_Host :: struct {
	id, ssh: string,
}

// ── Reading records ─────────────────────────────────────────────────────────

d1_num :: proc(o: json.Object, key: string) -> f64 {
	#partial switch v in o[key] {
	case json.Float:   return f64(v)
	case json.Integer: return f64(v)
	}
	return 0
}

d1_sched_from_json :: proc(raw: string, allocator := context.allocator) -> (s: D1_Sched, ok: bool) {
	context.allocator = allocator
	v, err := json.parse_string(raw, allocator = allocator)
	if err != .None do return {}, false
	o, is_o := v.(json.Object)
	if !is_o do return {}, false
	s.id = strings.clone(json_obj_str(o, "id", ""))
	if len(s.id) == 0 do return {}, false
	s.raw = strings.clone(raw)
	s.title = strings.clone(json_obj_str(o, "title", ""))
	if w, wok := o["when"].(json.Object); wok {
		s.when_kind = strings.clone(json_obj_str(w, "kind", ""))
		s.expr = strings.clone(json_obj_str(w, "expr", ""))
		s.at_ms = d1_num(w, "at")
	}
	if sp, sok := o["spawn"].(json.Object); sok {
		#partial switch k in sp["kind"] {
		case json.String: s.agent = strings.clone(string(k))
		case json.Object: for key in k do s.agent = strings.clone(key)
		}
		s.cwd = strings.clone(json_obj_str(sp, "cwd", ""))
		s.prompt = strings.clone(json_obj_str(sp, "initialPrompt", ""))
		s.host = strings.clone(json_obj_str(sp, "host", ""))
	}
	s.enabled = json_obj_bool(o, "enabled", true)
	s.wake_mac = json_obj_bool(o, "wakeMac", false)
	s.created_ms = d1_num(o, "createdAt")
	if arr, aok := o["runs"].(json.Array); aok {
		runs := make([]D1_Run, len(arr))
		n := 0
		for it in arr {
			ro, rok := it.(json.Object)
			if !rok do continue
			runs[n] = D1_Run{
				due_ms      = d1_num(ro, "dueAt"),
				fired_ms    = d1_num(ro, "firedAt"),
				outcome     = strings.clone(json_obj_str(ro, "outcome", "")),
				late_reason = strings.clone(json_obj_str(ro, "lateReason", "")),
				collapsed   = int(d1_num(ro, "collapsed")),
				error       = strings.clone(json_obj_str(ro, "error", "")),
			}
			n += 1
		}
		s.runs = runs[:n]
	}
	return s, true
}

// Every schedule in 1.0's database, read-only. Empty when there is none.
d1_sched_read_db :: proc(path: string, allocator := context.allocator) -> [dynamic]D1_Sched {
	out := make([dynamic]D1_Sched, allocator)
	if !os.exists(path) do return out
	db: Sqlite3
	uri := fmt.ctprintf("file:%s?mode=ro", path)
	SQLITE_OPEN_URI :: 0x00000040
	if sqlite3_open_v2(uri, &db, c.int(SQLITE_OPEN_READONLY | SQLITE_OPEN_URI), nil) != SQLITE_OK {
		if db != nil do sqlite3_close_v2(db)
		return out
	}
	defer sqlite3_close_v2(db)
	sqlite3_busy_timeout(db, 1000)
	st: Sqlite3_Stmt
	if sqlite3_prepare_v2(db, "SELECT record FROM schedules_v1", -1, &st, nil) != SQLITE_OK do return out
	defer sqlite3_finalize(st)
	for sqlite3_step(st) == SQLITE_ROW {
		p := sqlite3_column_text(st, 0)
		n := sqlite3_column_bytes(st, 0)
		if p == nil || n <= 0 do continue
		if s, ok := d1_sched_from_json(string(p[:n]), allocator); ok do append(&out, s)
	}
	return out
}

// hosts.json: {"hosts":[{"id","name","ssh",…}]}.
d1_read_hosts :: proc(dir: string, allocator := context.allocator) -> []D1_Host {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/hosts.json", dir), context.temp_allocator)
	if err != nil || len(data) > 1 << 20 do return nil
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != nil do return nil
	root, _ := v.(json.Object)
	arr, _ := root["hosts"].(json.Array)
	out := make([dynamic]D1_Host, allocator)
	for e in arr {
		o, ok := e.(json.Object)
		if !ok do continue
		append(&out, D1_Host{strings.clone(json_obj_str(o, "id", ""), allocator), strings.clone(json_obj_str(o, "ssh", ""), allocator)})
	}
	return out[:]
}

// ── Cadence ─────────────────────────────────────────────────────────────────

// One cron field as a bit set over [lo, hi]: "*", "N", "A-B", "*/S", "A-B/S", "A,B,…".
@(private = "file")
d1_cron_field :: proc(f: string, lo, hi: int) -> (bits: u64, ok: bool) {
	for part in strings.split(f, ",", context.temp_allocator) {
		body, step := part, 1
		if k := strings.index_byte(part, '/'); k >= 0 {
			body = part[:k]
			n, nok := d1_atoi(part[k + 1:])
			if !nok || n < 1 do return 0, false
			step = n
		}
		a, b := lo, hi
		if body != "*" {
			if k := strings.index_byte(body, '-'); k > 0 {
				x, xok := d1_atoi(body[:k])
				y, yok := d1_atoi(body[k + 1:])
				if !xok || !yok do return 0, false
				a, b = x, y
			} else {
				x, xok := d1_atoi(body)
				if !xok do return 0, false
				a = x
				b = strings.index_byte(part, '/') >= 0 ? hi : x
			}
		}
		if a < lo || b > hi || a > b do return 0, false
		for i := a; i <= b; i += step do bits |= 1 << uint(i)
	}
	return bits, bits != 0
}

@(private = "file")
d1_atoi :: proc(s: string) -> (int, bool) {
	if len(s) == 0 || len(s) > 4 do return 0, false
	n := 0
	for b in transmute([]u8)s {
		if b < '0' || b > '9' do return 0, false
		n = n * 10 + int(b - '0')
	}
	return n, true
}

@(private = "file")
d1_bits_list :: proc(bits: u64, buf: []int) -> []int {
	n := 0
	for i in 0 ..< 64 do if bits & (1 << uint(i)) != 0 && n < len(buf) {buf[n] = i; n += 1}
	return buf[:n]
}

// Evenly spaced from the first, covering the whole range: the step, else 0.
@(private = "file")
d1_even_step :: proc(v: []int, span: int) -> int {
	if len(v) < 2 do return 0
	d := v[1] - v[0]
	for i in 1 ..< len(v) do if v[i] - v[i - 1] != d do return 0
	if span % d != 0 || len(v) != span / d do return 0
	return d
}

// 1.0's five-field cron as an Odin rule, or why it can't be one.
d1_cron_rule :: proc(expr: string) -> (r: Sched_Rule, ok: bool, why: string) {
	f := strings.fields(strings.trim_space(expr), context.temp_allocator)
	if len(f) != 5 do return {}, false, "its cron has no five fields"
	if f[2] != "*" || f[3] != "*" do return {}, false, "it runs on dates of the month"
	mins, mok := d1_cron_field(f[0], 0, 59)
	hrs, hok := d1_cron_field(f[1], 0, 23)
	dows, dok := d1_cron_field(f[4], 0, 7)
	if !mok || !hok || !dok do return {}, false, "its cron can't be read"
	if dows & (1 << 7) != 0 do dows = (dows | 1) & 0x7f
	all_days := dows & 0x7f == 0x7f
	all_hours := hrs & 0xFFFFFF == 0xFFFFFF
	mb, hb: [64]int
	mv := d1_bits_list(mins, mb[:])
	hv := d1_bits_list(hrs, hb[:])
	m0 := mv[0]
	step_m := len(mv) == 1 ? 60 : d1_even_step(mv, 60)
	if step_m == 0 {
		// "*/25" or "5,40": cron's exact minutes of each hour (:00 :25 :50, restarting every hour).
		if !all_days do return {}, false, "it runs several times a day on some days only"
		gap := 60 - mv[len(mv) - 1] + mv[0]
		for i in 1 ..< len(mv) do gap = min(gap, mv[i] - mv[i - 1])
		if gap < SCHED_MIN_EVERY do return {}, false, "it runs more often than every 5 minutes"
		return Sched_Rule{kind = .Interval, every_min = 60, phase_min = m0, hours = all_hours ? 0 : u32(hrs), mins = mins}, true, ""
	}
	if !all_days {
		if len(mv) == 1 && len(hv) == 1 do return Sched_Rule{kind = .Weekly, days = u8(dows & 0x7f), minute = hv[0] * 60 + m0}, true, ""
		return {}, false, "it runs several times a day on some days only"
	}
	if step_m < 60 {
		if step_m < SCHED_MIN_EVERY do return {}, false, "it runs more often than every 5 minutes"
		return Sched_Rule{kind = .Interval, every_min = step_m, phase_min = m0 % step_m, hours = all_hours ? 0 : u32(hrs)}, true, ""
	}
	if len(hv) == 1 do return Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = hv[0] * 60 + m0}, true, ""
	if all_hours do return Sched_Rule{kind = .Interval, every_min = 60, phase_min = m0}, true, ""
	if d := d1_even_step(hv, 24); d > 0 do return Sched_Rule{kind = .Interval, every_min = d * 60, phase_min = hv[0] * 60 + m0}, true, ""
	return Sched_Rule{kind = .Interval, every_min = 60, phase_min = m0, hours = u32(hrs)}, true, ""
}

d1_sched_rule :: proc(s: ^D1_Sched) -> (r: Sched_Rule, ok: bool, why: string) {
	switch s.when_kind {
	case "cron":
		return d1_cron_rule(s.expr)
	case "once":
		if s.at_ms <= 0 do return {}, false, "it has no time"
		return Sched_Rule{kind = .Once, at = i64(s.at_ms / 1000)}, true, ""
	case "files":
		return {}, false, "it runs when files arrive in a folder"
	}
	return {}, false, "Diri Odin doesn't know its kind of timing"
}

// 1.0 agent kind → the name Odin's model lookup understands ("" = not an agent Odin schedules).
d1_agent_alias :: proc(kind: string) -> string {
	switch kind {
	case "claudeCode", "claude": return "claude"
	case "codex":                return "codex"
	case "gemini", "antigravity", "agy": return "gemini"
	case "shell", "note", "generic", "unknown", "": return ""
	}
	return strings.to_lower(kind, context.temp_allocator)
}

// Odin's id for the copy of a 1.0 schedule: stable, so a second import finds it.
d1_odin_id :: proc(src: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "diri1-")
	for b in transmute([]u8)src {
		ok := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-'
		strings.write_byte(&sb, ok ? b : '-')
	}
	id := strings.to_string(sb)
	if len(id) > 48 do id = fmt.aprintf("diri1-%16x", hash.fnv64a(transmute([]u8)src), allocator = allocator)
	return id
}

d1_why_from :: proc(r: ^D1_Run) -> (Sched_Run_State, Sched_Why) {
	switch r.outcome {
	case "late":
		switch r.late_reason {
		case "asleep":     return .Done, .Asleep
		case "notRunning": return .Done, .Closed
		}
		return .Done, .Late
	case "missed": return .Missed, .On_Time
	case "failed": return .Failed, .On_Time
	case "manual": return .Done, .Manual
	}
	return .Done, .On_Time
}

// The `sched_import` op for one 1.0 schedule (one line to the daemon), or why it can't move.
d1_import_line :: proc(s: ^D1_Sched, hosts: []D1_Host, allocator := context.temp_allocator) -> (line: string, ok: bool, why: string) {
	rule, rok, rwhy := d1_sched_rule(s)
	if !rok do return "", false, rwhy
	agent := d1_agent_alias(s.agent)
	if len(agent) == 0 do return "", false, "it opens a terminal, not an agent"
	if len(strings.trim_space(s.prompt)) == 0 do return "", false, "it has no task"
	host := ""
	if len(s.host) > 0 {
		for h in hosts do if h.id == s.host do host = h.ssh
		if len(host) == 0 || !remote_valid_target(host) do return "", false, "its host is gone"
	}
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"op":"sched_import","schedule":{"id":`)
	json_write_str(&sb, d1_odin_id(s.id))
	strings.write_string(&sb, `,"name":`)
	json_write_str(&sb, len(s.title) > 0 ? s.title : clean_provisional_title(s.prompt))
	strings.write_string(&sb, `,"prompt":`)
	json_write_str(&sb, s.prompt)
	strings.write_string(&sb, `,"agent":`)
	json_write_str(&sb, agent)
	strings.write_string(&sb, `,"cwd":`)
	json_write_str(&sb, s.cwd)
	if len(host) > 0 {
		strings.write_string(&sb, `,"host":`)
		json_write_str(&sb, host)
		strings.write_string(&sb, `,"remote_cwd":`)
		json_write_str(&sb, s.cwd)
	}
	strings.write_string(&sb, `,"rule":`)
	sched_write_rule(&sb, rule)
	fmt.sbprintf(&sb, `,"paused":true,"wake_mac":%v,"created":%d`, s.wake_mac, i64(s.created_ms / 1000))
	if s.enabled {
		strings.write_string(&sb, `,"note":`)
		json_write_str(&sb, D1_NOTE_RUNNING)
	}
	strings.write_string(&sb, `,"runs":[`)
	for &r, i in s.runs {
		if i > 0 do strings.write_byte(&sb, ',')
		st, why := d1_why_from(&r)
		run := Sched_Run{
			rid    = fmt.tprintf("d1-%d", i64(r.fired_ms > 0 ? r.fired_ms : r.due_ms)),
			due    = i64(r.due_ms / 1000),
			at     = i64(r.fired_ms / 1000),
			state  = st,
			why    = why,
			missed = r.collapsed,
			err    = r.error,
			seen   = true, // history, not news
		}
		sched_write_run(&sb, &run)
	}
	strings.write_string(&sb, "]}}")
	return strings.to_string(sb), true, ""
}

// ── 1.0's control socket ────────────────────────────────────────────────────

// Writes a parsed JSON value back out (for 1.0's spec: whole-number floats stay integers).
d1_json_write_value :: proc(sb: ^strings.Builder, v: json.Value) {
	switch x in v {
	case json.Null:    strings.write_string(sb, "null")
	case json.Boolean: strings.write_string(sb, x ? "true" : "false")
	case json.Integer: fmt.sbprintf(sb, "%d", x)
	case json.Float:
		f := f64(x)
		if f == math.trunc(f) && abs(f) < 9e15 {
			fmt.sbprintf(sb, "%d", i64(f))
		} else {
			fmt.sbprintf(sb, "%.6f", f)
		}
	case json.String: json_write_str(sb, string(x))
	case json.Array:
		strings.write_byte(sb, '[')
		for e, i in x {
			if i > 0 do strings.write_byte(sb, ',')
			d1_json_write_value(sb, e)
		}
		strings.write_byte(sb, ']')
	case json.Object:
		strings.write_byte(sb, '{')
		i := 0
		for k, e in x {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, k)
			strings.write_byte(sb, ':')
			d1_json_write_value(sb, e)
			i += 1
		}
		strings.write_byte(sb, '}')
	}
}

// One request, its reply. `ok` is the reply's "ok" value; `err` is set on any failure.
d1_rpc :: proc(sock, method, params: string, allocator := context.temp_allocator) -> (result: json.Value, err: string) {
	fd := diri_uds_connect(strings.clone_to_cstring(sock, context.temp_allocator))
	if fd < 0 do return nil, "Diri 1.0 isn't running"
	defer diri_fd_close(fd)
	req := fmt.tprintf(`{{"id":1,"method":"%s"%s%s}}`, method, len(params) > 0 ? `,"params":` : "", params)
	req_b := transmute([]u8)req
	nl := u8('\n')
	if diri_fd_write_all(fd, raw_data(req_b), i32(len(req_b))) != 0 || diri_fd_write_all(fd, &nl, 1) != 0 do return nil, "Diri 1.0 didn't take the request"
	buf := make([dynamic]u8, 0, 64 * 1024, context.temp_allocator)
	tmp: [64 * 1024]u8
	start := 0
	eof := false
	for _ in 0 ..< 50 { // 5 s
		fds := [1]i32{fd}
		ready := [1]u8{0}
		if !eof && diri_fd_poll(raw_data(fds[:]), 1, 100, raw_data(ready[:])) <= 0 do continue
		for !eof {
			k := diri_fd_read_nonblock(fd, raw_data(tmp[:]), i32(len(tmp)))
			if k < 0 do eof = true
			if k <= 0 do break
			append(&buf, ..tmp[:k])
			if len(buf) > D1_RPC_MAX do return nil, "Diri 1.0's reply is too large"
		}
		for {
			nlp := strings.index_byte(string(buf[start:]), '\n')
			if nlp < 0 do break
			line := string(buf[start:start + nlp])
			start += nlp + 1
			v, perr := json.parse_string(line, allocator = allocator)
			if perr != .None do continue
			o, is_o := v.(json.Object)
			if !is_o || json_obj_i64(o, "id", -1) != 1 do continue // an event
			if e, has := o["err"].(json.Object); has do return nil, strings.clone(json_obj_str(e, "message", "Diri 1.0 refused"), allocator)
			return o["ok"], ""
		}
		if eof do return nil, "Diri 1.0 closed the connection"
	}
	return nil, "Diri 1.0 didn't answer"
}

// Every schedule 1.0 has, live from its socket.
d1_rpc_list :: proc(sock: string, allocator := context.allocator) -> (out: [dynamic]D1_Sched, err: string) {
	out = make([dynamic]D1_Sched, allocator)
	res, e := d1_rpc(sock, "schedule.list", "", context.temp_allocator)
	if len(e) > 0 do return out, e
	ro, _ := res.(json.Object)
	arr, _ := ro["schedules"].(json.Array)
	for it in arr {
		sb := strings.builder_make(context.temp_allocator)
		d1_json_write_value(&sb, it)
		if s, ok := d1_sched_from_json(strings.to_string(sb), allocator); ok do append(&out, s)
	}
	return out, ""
}

// Turns one 1.0 schedule on or off with its own spec, through `schedule.update`.
d1_rpc_set_enabled :: proc(sock: string, s: ^D1_Sched, enabled: bool) -> string {
	v, perr := json.parse_string(s.raw, allocator = context.temp_allocator)
	if perr != .None do return "unreadable schedule"
	o, _ := v.(json.Object)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"id":`)
	json_write_str(&sb, s.id)
	// The spec (ScheduleSpec) is the record minus what the Engine owns.
	for k, e in o {
		switch k {
		case "id", "createdAt", "revision", "nextDue", "runs", "enabled": continue
		}
		strings.write_byte(&sb, ',')
		json_write_str(&sb, k)
		strings.write_byte(&sb, ':')
		d1_json_write_value(&sb, e)
	}
	fmt.sbprintf(&sb, `,"enabled":%v}}`, enabled)
	_, err := d1_rpc(sock, "schedule.update", strings.to_string(sb))
	return err
}

// ── Moving ──────────────────────────────────────────────────────────────────

d1_move_path :: proc(data_dir: string) -> string {
	return fmt.tprintf("%s/%s", data_dir, D1_MOVE_FILE)
}

// The 1.0 ids a previous move paused in 1.0 (and resumed here). Empty when nothing was moved.
d1_move_load :: proc(data_dir: string, allocator := context.temp_allocator) -> []string {
	data, err := os.read_entire_file_from_path(d1_move_path(data_dir), context.temp_allocator)
	if err != nil do return nil
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != nil do return nil
	o, _ := v.(json.Object)
	arr, _ := o["ids"].(json.Array)
	out := make([dynamic]string, allocator)
	for it in arr do if s, ok := it.(json.String); ok do append(&out, strings.clone(string(s), allocator))
	return out[:]
}

d1_move_save :: proc(data_dir: string, ids: []string) -> bool {
	if len(ids) == 0 {
		_ = os.remove(d1_move_path(data_dir))
		return true
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ids":[`)
	for id, i in ids {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, id)
	}
	strings.write_string(&sb, "]}\n")
	diri_posix_mkdir_0700(strings.clone_to_cstring(data_dir, context.temp_allocator))
	b := transmute([]u8)strings.to_string(sb)
	return diri_atomic_write_file(strings.clone_to_cstring(d1_move_path(data_dir), context.temp_allocator), raw_data(b), i32(len(b))) == 0
}

D1_Cant :: struct {
	title, why: string,
}

// What a move would do, from 1.0's live list (or its database when 1.0 isn't running).
D1_Plan :: struct {
	list:      [dynamic]D1_Sched,
	hosts:     []D1_Host,
	live:      bool,           // 1.0's socket answered, so it can be asked to pause
	to_move:   [dynamic]int,   // indexes into list: running in 1.0, will run here instead
	cant:      [dynamic]D1_Cant,
	moved_ids: []string,       // from a previous move (Move back undoes these)
	err:       string,
}

d1_plan_make :: proc(d1_dir, sock, data_dir: string, allocator := context.allocator) -> D1_Plan {
	context.allocator = allocator
	p: D1_Plan
	p.hosts = d1_read_hosts(d1_dir)
	list, err := d1_rpc_list(sock)
	p.live = len(err) == 0
	if !p.live {
		delete(list)
		list = d1_sched_read_db(fmt.tprintf("%s/%s", d1_dir, D1_SCHED_DB))
		p.err = strings.clone(err)
	}
	p.list = list
	for &s, i in p.list {
		_, ok, why := d1_import_line(&s, p.hosts)
		if !ok {
			// Finished one-time runs and switched-off schedules have nothing left to lose.
			if s.enabled do append(&p.cant, D1_Cant{s.title, strings.clone(why)})
			continue
		}
		if s.enabled do append(&p.to_move, i)
	}
	p.moved_ids = d1_move_load(data_dir, allocator)
	return p
}

// Every importable schedule as `sched_import` lines (paused; the daemon skips ones it has).
d1_plan_import_lines :: proc(p: ^D1_Plan, out: ^[dynamic]string, allocator := context.allocator) {
	for &s in p.list {
		if line, ok, _ := d1_import_line(&s, p.hosts, allocator); ok do append(out, line)
	}
}

d1_set_line :: proc(odin_id: string, paused: bool, note: string, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"op":"sched_set","id":`)
	json_write_str(&sb, odin_id)
	fmt.sbprintf(&sb, `,"paused":%v,"note":`, paused)
	json_write_str(&sb, note)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// Move: pause each running 1.0 schedule through 1.0's socket, and only once 1.0 said yes,
// resume Odin's copy. `ops` gets the lines for Odin's daemon in order (imports first). Records
// what it paused so Move back can undo exactly that. Never quits 1.0 or touches its sessions.
d1_move_forward :: proc(p: ^D1_Plan, sock, data_dir: string, ops: ^[dynamic]string, allocator := context.allocator) -> (moved: int, failed: [dynamic]string) {
	failed = make([dynamic]string, allocator)
	d1_plan_import_lines(p, ops, allocator)
	if !p.live do return 0, failed
	ids := make([dynamic]string, context.temp_allocator)
	for id in p.moved_ids do append(&ids, id)
	for i in p.to_move {
		s := &p.list[i]
		if e := d1_rpc_set_enabled(sock, s, false); len(e) > 0 {
			append(&failed, strings.clone(s.title, allocator))
			continue
		}
		append(ops, d1_set_line(d1_odin_id(s.id), false, "", allocator))
		already := false
		for id in ids do if id == s.id do already = true
		if !already do append(&ids, s.id)
		moved += 1
	}
	_ = d1_move_save(data_dir, ids[:])
	return
}

// Move back, step 1 (before 1.0 starts them again): pause Odin's copies.
d1_move_back_ops :: proc(ids: []string, ops: ^[dynamic]string, allocator := context.allocator) {
	for id in ids do append(ops, d1_set_line(d1_odin_id(id), true, D1_NOTE_RUNNING, allocator))
}

// Move back, step 2: turn them on in 1.0 again. Ids 1.0 no longer has are dropped; ones it
// refused stay recorded so a second Move back can retry them.
d1_move_back_finish :: proc(sock, data_dir: string, ids: []string) -> (resumed: int, err: string) {
	list, lerr := d1_rpc_list(sock, context.temp_allocator)
	if len(lerr) > 0 do return 0, lerr
	left := make([dynamic]string, context.temp_allocator)
	for id in ids {
		for &s in list {
			if s.id != id do continue
			if s.enabled {
				resumed += 1
			} else if e := d1_rpc_set_enabled(sock, &s, true); len(e) > 0 {
				append(&left, id)
				err = e
			} else {
				resumed += 1
			}
		}
	}
	_ = d1_move_save(data_dir, left[:])
	return
}

_ :: mem
