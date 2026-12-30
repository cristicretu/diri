package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// Scheduled tasks on the iPhone. The schedules are the daemon's own (schedules_daemon.odin) and every
// change goes through the same sched_* ops the Mac app sends. What the phone shows is worded here, with
// the Mac's words in the Mac's time zone, so both say the same about a schedule.
//
//   GET  /api/schedules             all of them, with their recent runs
//   POST /api/schedules             a new one, under an id the phone made: sent twice, it is one schedule
//   POST /api/schedules/<id>        an edit. Only the fields in the body change
//   POST /api/schedules/<id>/set    {"paused":..,"wakeMac":..}
//   POST /api/schedules/<id>/run    {"run":"<id the phone made>"}: sent twice, it runs once
//   POST /api/schedules/<id>/seen   {"run":"<id>"}
//   POST /api/schedules/<id>/delete
//
// Every answer is the whole list as it is after the change.
//
// A time is sent as what the Mac's clock shows ("day" and "minute"), never as an instant: the phone may
// be in another time zone. A rule the phone's form can't say (only some hours, exact minutes) reads
// "repeat":"keep" and stays as it is until another one is chosen.

PHONE_SCHED_RUNS       :: 20
PHONE_SCHED_PROMPT_MAX :: 64 << 10
PHONE_SCHED_NAME_MAX   :: 200

@(private = "file")
REPEATS := [Ed_Repeat]string{.Once = "once", .Interval = "interval", .Daily = "daily", .Weekdays = "weekdays", .Chosen = "chosen", .Keep = "keep"}

@(private = "file")
Act :: enum u8 {
	List,
	Create,
	Edit,
	Set,
	Run,
	Seen,
	Delete,
}

@(private = "file")
Ask :: struct {
	act:     Act,
	id:      string,
	o:       json.Object,
	zone:    string,
	// out
	sb:      strings.Builder, // heap
	status:  int,
	err:     string, // heap
	code:    string,
}

phone_schedules :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	run(r, res, r.method == .Post ? .Create : .List, "")
}

phone_schedule_act :: proc(r: ^Phone_Request, res: ^Phone_Response, id, verb: string) {
	act: Act
	switch verb {
	case "":       act = .Edit
	case "set":    act = .Set
	case "run":    act = .Run
	case "seen":   act = .Seen
	case "delete": act = .Delete
	case:
		phone_error(res, 404, "no such endpoint")
		return
	}
	run(r, res, act, id)
}

@(private = "file")
run :: proc(r: ^Phone_Request, res: ^Phone_Response, act: Act, id: string) {
	q := Ask{act = act, id = id, zone = phone_zone_name()}
	if act != .List {
		ok: bool
		if q.o, ok = phone_body_json(r); !ok {
			phone_error(res, 400, "the request isn't valid JSON")
			return
		}
	}
	q.sb = strings.builder_make()
	defer strings.builder_destroy(&q.sb)
	defer delete(q.err)
	if !phone_on_main(&q, serve) {
		phone_unavailable(res)
		return
	}
	if q.status != 0 do phone_error(res, q.status, q.err, q.code)
	else do phone_ok(res, strings.to_string(q.sb))
}

@(private = "file")
refuse :: proc(q: ^Ask, status: int, err: string, code := "") {
	q.status, q.err, q.code = status, strings.clone(err), code
}

// On the daemon loop.
@(private = "file")
serve :: proc(d: ^Daemon, q: ^Ask) {
	e := &d.schedules
	line, op, session := "", "", ""
	i := -1
	if q.act != .List && q.act != .Create {
		i = sched_find(e, q.id)
		if i < 0 {
			if q.act == .Delete { // gone is what was asked for
				write_state(d, q, "")
				return
			}
			refuse(q, 404, "that schedule isn't on your Mac any more")
			return
		}
	}
	switch q.act {
	case .List:
	case .Create, .Edit:
		op = "sched_upsert"
		if q.act == .Create {
			q.id = strings.trim_space(json_obj_str(q.o, "id", ""))
			if !sched_id_ok(q.id) {
				refuse(q, 400, "id must be 2 to 48 letters, digits or dashes")
				return
			}
			if sched_find(e, q.id) >= 0 { // made by the first try
				write_state(d, q, "")
				return
			}
		}
		ok: bool
		if line, ok = upsert_line(d, q, i); !ok do return
	case .Set:
		op = "sched_set"
		p, has_p := q.o["paused"].(json.Boolean)
		w, has_w := q.o["wakeMac"].(json.Boolean)
		if !has_p && !has_w {
			refuse(q, 400, "say what to change")
			return
		}
		s := &e.list[i]
		if has_p && !bool(p) && s.paused && d1_note_waiting(s.note) && !json_obj_bool(q.o, "both", false) {
			refuse(q, 409, "Diri 1.0 still runs this schedule", "diri1") // the Mac asks here too
			return
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"id":`)
		phone_json_str(&sb, q.id)
		if has_p do fmt.sbprintf(&sb, `,"paused":%v`, bool(p))
		if has_w do fmt.sbprintf(&sb, `,"wake_mac":%v`, bool(w))
		strings.write_byte(&sb, '}')
		line = strings.to_string(sb)
	case .Run, .Seen:
		op = q.act == .Run ? "sched_run_now" : "sched_seen"
		rid := json_obj_str(q.o, "run", "")
		if !sched_id_ok(rid) {
			refuse(q, 400, "run must be 2 to 48 letters, digits or dashes")
			return
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"id":`)
		phone_json_str(&sb, q.id)
		strings.write_string(&sb, `,"rid":`)
		phone_json_str(&sb, rid)
		strings.write_byte(&sb, '}')
		line = strings.to_string(sb)
	case .Delete:
		op = "sched_delete"
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"id":`)
		phone_json_str(&sb, q.id)
		strings.write_byte(&sb, '}')
		line = strings.to_string(sb)
	}
	if len(op) > 0 {
		v, perr := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		obj, _ := v.(json.Object)
		if perr != .None {
			refuse(q, 500, "your Mac couldn't read that change")
			return
		}
		rv, _ := json.parse(transmute([]u8)daemon_sched_op(d, -1, op, obj), allocator = context.temp_allocator)
		reply, _ := rv.(json.Object)
		if !json_obj_bool(reply, "ok", false) {
			refuse(q, q.act == .Run ? 409 : 400, json_obj_str(reply, "error", "your Mac didn't accept that"))
			return
		}
		session = json_obj_str(reply, "session_id", "")
	}
	write_state(d, q, session)
}

// The op for a new schedule (i < 0) or an edit, holding only what the phone sent.
@(private = "file")
upsert_line :: proc(d: ^Daemon, q: ^Ask, i: int) -> (line: string, ok: bool) {
	e := &d.schedules
	put :: proc(sb: ^strings.Builder, key, v: string) {
		fmt.sbprintf(sb, `,"%s":`, key)
		phone_json_str(sb, v)
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, i < 0 ? `{"schedule":{"new_id":` : `{"schedule":{"id":`)
	phone_json_str(&sb, q.id)

	if v, has := q.o["name"].(json.String); has {
		name, _ := strings.replace_all(strings.trim_space(string(v)), "\n", " ", context.temp_allocator)
		put(&sb, "name", phone_clip(name, PHONE_SCHED_NAME_MAX))
	}
	if v, has := q.o["prompt"].(json.String); has || i < 0 {
		p := strings.trim_space(string(v))
		if len(p) == 0 {
			refuse(q, 400, sched_tr(.EN, .Need_Prompt))
			return
		}
		if len(p) > PHONE_SCHED_PROMPT_MAX {
			refuse(q, 413, sched_tr(.EN, .Too_Long))
			return
		}
		put(&sb, "prompt", p)
	}
	if v, has := q.o["model"].(json.String); has {
		m, found := mention_resolve_model(string(v))
		if !found do for c in model_catalog_slice() do if c.id == string(v) do m, found = c, true
		if !found {
			refuse(q, 400, "that model isn't available on your Mac")
			return
		}
		put(&sb, "model_id", m.id)
	}
	if v, has := q.o["effort"].(json.String); has {
		if _, known := effort_parse_or_default(string(v)); !known {
			refuse(q, 400, "that effort isn't one your Mac knows")
			return
		}
		put(&sb, "effort", string(v))
	}
	if v, has := q.o["project"].(json.String); has {
		gi, cwd := -1, ""
		if len(v) > 0 {
			for &g, k in d.state.groups do if phone_group_id(&g) == string(v) {
				gi, cwd = k, g.path
				break
			}
			if gi < 0 {
				refuse(q, 409, "that project isn't on your Mac any more")
				return
			}
		}
		fmt.sbprintf(&sb, `,"group_idx":%d`, gi)
		put(&sb, "cwd", cwd)
		// As in the Mac's editor: another project is a folder on this Mac, wherever the old one was.
		if i >= 0 && len(e.list[i].host) > 0 do strings.write_string(&sb, `,"host":"","remote_cwd":"","origin":""`)
	}
	if v, has := q.o["when"].(json.Object); has {
		rule, msg := rule_from(v, sched_now(e), e.zone)
		if len(msg) > 0 {
			refuse(q, 400, msg)
			return
		}
		strings.write_string(&sb, `,"rule":`)
		sched_write_rule(&sb, rule)
	} else if i < 0 {
		refuse(q, 400, "say when it runs")
		return
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb), true
}

@(private = "file")
rule_from :: proc(o: json.Object, now: i64, z: Sched_Zone) -> (r: Sched_Rule, err: string) {
	minute := json_obj_int(o, "minute", -1)
	repeat := json_obj_str(o, "repeat", "")
	if repeat != "interval" && (minute < 0 || minute >= 1440) do return {}, sched_tr(.EN, .Bad_Time)
	switch repeat {
	case "daily":    return Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = minute}, ""
	case "weekdays": return Sched_Rule{kind = .Weekly, days = SCHED_WEEKDAYS, minute = minute}, ""
	case "chosen":
		days := json_obj_int(o, "days", 0)
		if days <= 0 || days > int(SCHED_EVERY_DAY) do return {}, sched_tr(.EN, .Need_Day)
		return Sched_Rule{kind = .Weekly, days = u8(days), minute = minute}, ""
	case "interval":
		every := json_obj_int(o, "every", 0)
		if every > 0 && every <= 7 * 1440 && json_obj_str(o, "unit", "minutes") == "hours" do every *= 60
		if every < SCHED_MIN_EVERY || every > 7 * 1440 do return {}, sched_tr(.EN, .Need_Every)
		return Sched_Rule{kind = .Interval, every_min = every}, ""
	case "once":
		day, ok := day_from(json_obj_str(o, "day", ""))
		if !ok do return {}, sched_tr(.EN, .Bad_Date)
		at := sched_local_to_utc(z, day, minute * 60)
		if at <= now do return {}, sched_tr(.EN, .Past)
		return Sched_Rule{kind = .Once, at = at}, ""
	}
	return {}, "say when it runs"
}

// "2026-12-31" as a day number, when there is such a day.
@(private = "file")
day_from :: proc(s: string) -> (day: i64, ok: bool) {
	if len(s) != 10 || s[4] != '-' || s[7] != '-' do return
	y, yo := phone_parse_uint(s[:4], 9999)
	m, mo := phone_parse_uint(s[5:7], 12)
	dd, do_ := phone_parse_uint(s[8:], 31)
	if !yo || !mo || !do_ || y < 1970 || m < 1 || dd < 1 do return
	day = sched_days_from_civil(i64(y), i64(m), i64(dd))
	y2, m2, d2 := sched_civil_from_days(day)
	return day, int(y2) == y && int(m2) == m && int(d2) == dd
}

@(private = "file")
write_day :: proc(sb: ^strings.Builder, day: i64) {
	y, m, d := sched_civil_from_days(day)
	fmt.sbprintf(sb, `"%04d-%02d-%02d"`, y, m, d)
}

// {"now","today","zone":{..},"canWake","wakeReady","session"?,"schedules":[..]}
@(private = "file")
write_state :: proc(d: ^Daemon, q: ^Ask, session: string) {
	e, sb := &d.schedules, &q.sb
	now := sched_now(e)
	put :: proc(sb: ^strings.Builder, key, v: string) {
		if len(v) == 0 do return
		fmt.sbprintf(sb, `,"%s":`, key)
		phone_json_str(sb, v)
	}
	fmt.sbprintf(sb, `{{"now":%d,"today":`, now * 1000)
	write_day(sb, sched_local(e.zone, now).day)
	// Half a year on as well: two zones can share an offset in winter and not in summer.
	fmt.sbprintf(sb, `,"zone":{{"offset":%d,"later":%d`, sched_zone_offset(e.zone, now), sched_zone_offset(e.zone, now + 182 * 86400))
	put(sb, "name", q.zone)
	fmt.sbprintf(sb, `}},"canWake":%v,"wakeReady":%v`, HAS_WAKE, HAS_WAKE && e.wake_ok && sched_wake_helper_present(e))
	put(sb, "session", session)
	strings.write_string(sb, `,"schedules":[`)
	for &s, i in e.list {
		if i > 0 do strings.write_byte(sb, ',')
		runs := make([dynamic]Sched_C_Run, 0, PHONE_SCHED_RUNS, context.temp_allocator)
		for ri := len(s.runs) - 1; ri >= 0 && len(runs) < PHONE_SCHED_RUNS; ri -= 1 {
			r := &s.runs[ri]
			append(&runs, Sched_C_Run{
				rid = r.rid, tid = r.tid, err = r.err, result = r.result, due = r.due, at = r.at, end = r.end, state = r.state, why = r.why,
				missed = r.missed, seen = r.seen, gate_skipped = r.gate_skipped, gate_exit = r.gate_exit, gate_timeout = r.gate_timeout,
			})
		}
		c := Sched_C{note = s.note, runs = runs[:]}
		strings.write_string(sb, `{"id":`)
		phone_json_str(sb, s.id)
		put(sb, "name", s.name)
		put(sb, "prompt", s.prompt)
		put(sb, "model", s.model_id)
		put(sb, "effort", effort_wire(s.effort))
		put(sb, "agent", sched_agent_words(s.model_id, s.effort))
		put(sb, "host", s.host)
		proj := strings.trim_right(s.cwd, "/")
		proj = proj[strings.last_index_byte(proj, '/') + 1:]
		if s.group_idx >= 0 && s.group_idx < len(d.state.groups) {
			g := &d.state.groups[s.group_idx]
			put(sb, "projectID", phone_group_id(g))
			if len(g.name) > 0 do proj = g.name
		}
		if len(proj) > 0 && len(s.host) > 0 do proj = sched_trf(.EN, .On_Host, proj, s.host)
		put(sb, "project", proj)
		put(sb, "arguments", s.extra_args)
		if len(s.gate_script) > 0 {
			put(sb, "check", s.gate_script)
			fmt.sbprintf(sb, `,"checkSeconds":%d`, sched_gate_timeout_clamp(s.gate_timeout_s))
		}
		fmt.sbprintf(sb, `,"paused":%v,"wakeMac":%v`, s.paused, s.wake_mac)
		put(sb, "note", sched_note_words(&c, .EN))
		if d1_note_waiting(s.note) do strings.write_string(sb, `,"inDiri1":true`)
		put(sb, "rule", sched_rule_words(s.rule, now, e.zone, .EN))
		tm := sched_ed_time_of(s.rule, now, e.zone)
		fmt.sbprintf(sb, `,"when":{{"repeat":"%s","days":%d,"minute":%d,"every":%d,"unit":"%s","day":`, REPEATS[tm.repeat], tm.days, tm.minute, tm.every, tm.hours ? "hours" : "minutes")
		write_day(sb, tm.day)
		strings.write_byte(sb, '}')
		if !s.paused && s.next_due > 0 {
			fmt.sbprintf(sb, `,"nextAt":%d`, s.next_due * 1000)
			put(sb, "next", sched_when_words(s.next_due, now, e.zone, .EN))
		}
		last, failed := sched_last_run_words(&c, now, .EN)
		put(sb, "last", last)
		if failed do strings.write_string(sb, `,"failed":true`)
		if sched_last_run_working(d, &s) do strings.write_string(sb, `,"working":true`)
		strings.write_string(sb, `,"runs":[`)
		for &r, k in runs {
			if k > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, `{"id":`)
			phone_json_str(sb, r.rid)
			fmt.sbprintf(sb, `,"state":"%s","seen":%v`, sched_run_state_str(r.state), r.seen)
			// One started this second is not "in a minute".
			put(sb, "at", sched_cap(sched_when_words(min(sched_run_time(&r), now - 1), now, e.zone, .EN)))
			put(sb, "words", phone_clip(sched_run_words(&r, .EN), 2000))
			put(sb, "session", r.tid)
			strings.write_byte(sb, '}')
		}
		strings.write_string(sb, "]}")
	}
	strings.write_string(sb, "]}")
}

// The Mac's time zone by name ("Europe/Bucharest"), so the phone can say it in words. "" = unknown.
phone_zone_name :: proc() -> string {
	name := strings.trim_prefix(os.get_env("TZ", context.temp_allocator), ":")
	if len(name) == 0 {
		link, err := os.read_link("/etc/localtime", context.temp_allocator)
		if err != nil do return ""
		name = link
	}
	if i := strings.last_index(name, "zoneinfo/"); i >= 0 do name = name[i + len("zoneinfo/"):]
	if len(name) == 0 || len(name) > 64 do return ""
	for b in transmute([]u8)name do switch b {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '_', '-', '+':
	case: return ""
	}
	return name
}
