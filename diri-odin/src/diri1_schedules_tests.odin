package diri

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// Fixture copies of Diri 1.0 records (the shapes in its schedules-v1.sqlite), never the real one.

@(private = "file")
d1_rec :: proc(id, title, when_json: string, enabled: bool, kind := "claudeCode", runs := "") -> string {
	return fmt.tprintf(`{{"id":"%s","title":"%s","when":%s,"spawn":{{"kind":{{"%s":{{}}}},"cwd":"/Users/me/fun/anara","initialPrompt":"Check %s"}},"catchUpWindowMs":3600000,"keepAwake":false,"wakeMac":%v,"enabled":%v,"createdAt":1790955644740.0,"revision":3%s}}`,
		id, title, when_json, kind, title, id == "sched_b" || id == "sched_g", enabled, runs)
}

@(private = "file")
d1_fixture :: proc() -> []string {
	runs := `,"runs":[{"dueAt":1796626800000.0,"firedAt":1796628712104.0,"outcome":"late","lateReason":"asleep","sessionId":"s_1"},{"dueAt":1796713200000.0,"firedAt":1796713200004.0,"outcome":"onTime","sessionId":"s_2"},{"dueAt":1796720400000.0,"firedAt":1796720400000.0,"outcome":"failed","error":"cwd \"/x\" is not a directory"}]`
	out := make([dynamic]string, context.temp_allocator)
	append(&out, d1_rec("sched_a", "overnight-bug-sweep", `{"kind":"cron","expr":"*/30 0-9 * * *"}`, true, runs = runs))
	append(&out, d1_rec("sched_b", "Daily severe-incident watch", `{"kind":"cron","expr":"0 9 * * *"}`, true))
	append(&out, d1_rec("sched_c", "Anara work recap (Mon/Wed/Fri)", `{"kind":"cron","expr":"30 19 * * 1,3,5"}`, true))
	append(&out, d1_rec("sched_d", "PDF engine rollout monitor (every 6h)", `{"kind":"cron","expr":"0 3,9,15,21 * * *"}`, true))
	append(&out, d1_rec("sched_e", "PDF reader rollout check", `{"kind":"cron","expr":"*/25 * * * *"}`, false))
	append(&out, d1_rec("sched_f", "dock-engine-rollout-monitor-2h", `{"kind":"cron","expr":"0 */2 * * *"}`, true, kind = "codex"))
	append(&out, d1_rec("sched_g", "desktop-pdf-stall-check", `{"kind":"once","at":1795027398050.929}`, false))
	append(&out, d1_rec("sched_h", "inbox watcher", `{"kind":"files","folder":"/Users/me/Inbox"}`, true))
	append(&out, d1_rec("sched_i", "Three times a day", `{"kind":"cron","expr":"0 9,13,17 * * *"}`, true))
	return out[:]
}

@(private = "file")
d1_scratch :: proc(name: string) -> string {
	dir := fmt.tprintf("/tmp/d1t-%s-%d", name, time.now()._nsec)
	os.make_directory_all(dir)
	return dir
}

@(private = "file")
d1_write_db :: proc(dir: string, recs: []string) {
	db: Sqlite3
	path := fmt.ctprintf("%s/%s", dir, D1_SCHED_DB)
	if sqlite3_open_v2(path, &db, c.int(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE), nil) != SQLITE_OK do return
	defer sqlite3_close_v2(db)
	sqlite3_exec(db, "CREATE TABLE schedules_v1 (id TEXT PRIMARY KEY, record TEXT NOT NULL)", nil, nil, nil)
	for r, i in recs {
		st: Sqlite3_Stmt
		sqlite3_prepare_v2(db, "INSERT INTO schedules_v1 VALUES (?, ?)", -1, &st, nil)
		id := fmt.tprintf("r%d", i)
		sqlite3_bind_text(st, 1, raw_data(id), c.int(len(id)), SQLITE_TRANSIENT)
		sqlite3_bind_text(st, 2, raw_data(r), c.int(len(r)), SQLITE_TRANSIENT)
		sqlite3_step(st)
		sqlite3_finalize(st)
	}
}

@(private = "file")
d1_daemon :: proc(dir: string, now: i64) -> ^Daemon {
	d := new(Daemon)
	d.listen_fd = -1
	store_state_init(&d.state)
	d.state_path = fmt.aprintf("%s/state.json", dir)
	d.schedules.now_override = now
	d.schedules.zone = Sched_Zone{offset = proc(t: i64, _: rawptr) -> i64 {return 0}}
	sched_engine_init(&d.schedules, fmt.tprintf("%s/journal", dir), "")
	d.schedules.no_fsync = true
	return d
}

@(private = "file")
d1_daemon_free :: proc(d: ^Daemon) {
	sched_engine_destroy(&d.schedules)
	store_state_destroy(&d.state)
	delete(d.state_path)
	delete(d.clients)
	free(d)
}

@(private = "file")
d1_apply :: proc(d: ^Daemon, lines: []string) -> (ok_n: int) {
	for line in lines {
		v, err := json.parse_string(line, allocator = context.temp_allocator)
		if err != .None do continue
		o, _ := v.(json.Object)
		rv, _ := json.parse_string(sched_handle_op(d, json_obj_str(o, "op", ""), o), allocator = context.temp_allocator)
		ro, _ := rv.(json.Object)
		if json_obj_bool(ro, "ok", false) do ok_n += 1
	}
	return
}

// ── A fake Diri 1.0 control socket ──────────────────────────────────────────

@(private = "file")
Fake_D1 :: struct {
	path:    string,
	fd:      i32,
	recs:    [dynamic]string, // raw records; "enabled" flipped in place by schedule.update
	updates: int,
	spec_ok: bool,            // every update carried the spec and nothing the Engine owns
	stop:    bool,
	mu:      sync.Mutex,
	th:      ^thread.Thread,
}

@(private = "file")
fake_serve :: proc(t: ^thread.Thread) {
	f := (^Fake_D1)(t.data)
	context.allocator = runtime.heap_allocator()
	for !sync.atomic_load(&f.stop) {
		fds := [1]i32{f.fd}
		ready := [1]u8{0}
		if diri_fd_poll(raw_data(fds[:]), 1, 50, raw_data(ready[:])) <= 0 do continue
		cfd := diri_uds_accept(f.fd)
		if cfd < 0 do continue
		buf: [dynamic]u8
		tmp: [8192]u8
		for _ in 0 ..< 100 {
			rf := [1]i32{cfd}
			if diri_fd_poll(raw_data(rf[:]), 1, 20, raw_data(ready[:])) <= 0 do continue
			k := diri_fd_read_nonblock(cfd, raw_data(tmp[:]), i32(len(tmp)))
			if k <= 0 do break
			append(&buf, ..tmp[:k])
			if strings.index_byte(string(buf[:]), '\n') >= 0 do break
		}
		line := strings.trim_space(string(buf[:]))
		v, _ := json.parse_string(line, allocator = context.temp_allocator)
		o, _ := v.(json.Object)
		sb := strings.builder_make(context.temp_allocator)
		sync.mutex_lock(&f.mu)
		switch json_obj_str(o, "method", "") {
		case "schedule.list":
			strings.write_string(&sb, `{"event":"session.updated","seq":1,"params":{}}`+"\n") // events are skipped
			strings.write_string(&sb, `{"id":1,"ok":{"schedules":[`)
			for r, i in f.recs {
				if i > 0 do strings.write_byte(&sb, ',')
				strings.write_string(&sb, r)
			}
			strings.write_string(&sb, "]}}\n")
		case "schedule.update":
			p, _ := o["params"].(json.Object)
			id := json_obj_str(p, "id", "")
			_, has_runs := p["runs"]
			_, has_rev := p["revision"]
			_, has_when := p["when"]
			_, has_spawn := p["spawn"]
			if has_runs || has_rev || !has_when || !has_spawn || json_obj_str(p, "title", "") == "" do f.spec_ok = false
			on := json_obj_bool(p, "enabled", true)
			for &r in f.recs {
				if !strings.contains(r, fmt.tprintf(`"id":"%s"`, id)) do continue
				nr, _ := strings.replace(r, on ? `"enabled":false` : `"enabled":true`, on ? `"enabled":true` : `"enabled":false`, 1, context.temp_allocator)
				delete(r, runtime.heap_allocator())
				r = strings.clone(nr, runtime.heap_allocator())
			}
			f.updates += 1
			strings.write_string(&sb, `{"id":1,"ok":{}}`+"\n")
		case:
			strings.write_string(&sb, `{"id":1,"err":{"code":"bad_request","message":"no"}}`+"\n")
		}
		sync.mutex_unlock(&f.mu)
		out := transmute([]u8)strings.to_string(sb)
		diri_fd_write_all(cfd, raw_data(out), i32(len(out)))
		diri_fd_close(cfd)
		delete(buf)
	}
}

@(private = "file")
fake_start :: proc(f: ^Fake_D1, recs: []string) {
	f.path = fmt.aprintf("/tmp/d1f-%d.sock", time.now()._nsec)
	f.fd = diri_uds_listen(strings.clone_to_cstring(f.path, context.temp_allocator))
	f.spec_ok = true
	for r in recs do append(&f.recs, strings.clone(r, runtime.heap_allocator()))
	f.th = thread.create(fake_serve)
	f.th.data = f
	thread.start(f.th)
}

@(private = "file")
fake_stop :: proc(f: ^Fake_D1) {
	sync.atomic_store(&f.stop, true)
	thread.join(f.th)
	thread.destroy(f.th)
	diri_fd_close(f.fd)
	os.remove(f.path)
	delete(f.path)
	for r in f.recs do delete(r, runtime.heap_allocator())
	delete(f.recs)
}

@(private = "file")
fake_enabled :: proc(f: ^Fake_D1, id: string) -> bool {
	sync.mutex_lock(&f.mu)
	defer sync.mutex_unlock(&f.mu)
	for r in f.recs do if strings.contains(r, fmt.tprintf(`"id":"%s"`, id)) do return strings.contains(r, `"enabled":true`)
	return false
}

// ── Tests ───────────────────────────────────────────────────────────────────

@(test)
test_d1_import_maps_every_cadence :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	expect_rule :: proc(t: ^testing.T, expr: string, want: Sched_Rule, loc := #caller_location) {
		r, ok, why := d1_cron_rule(expr)
		testing.expectf(t, ok, "%s: %s", expr, why, loc = loc)
		testing.expectf(t, r == want, "%s → %v, want %v", expr, r, want, loc = loc)
	}
	expect_rule(t, "30 4 * * *", Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 4 * 60 + 30})
	expect_rule(t, "30 19 * * 1,3,5", Sched_Rule{kind = .Weekly, days = 0b0101010, minute = 19 * 60 + 30})
	expect_rule(t, "0 9 * * 1-5", Sched_Rule{kind = .Weekly, days = SCHED_WEEKDAYS, minute = 9 * 60})
	expect_rule(t, "0 10 * * 7", Sched_Rule{kind = .Weekly, days = 1, minute = 600})
	expect_rule(t, "*/20 * * * *", Sched_Rule{kind = .Interval, every_min = 20})
	expect_rule(t, "*/25 * * * *", Sched_Rule{kind = .Interval, every_min = 60, mins = 1 | 1 << 25 | 1 << 50})
	expect_rule(t, "15 * * * *", Sched_Rule{kind = .Interval, every_min = 60, phase_min = 15})
	expect_rule(t, "0 */2 * * *", Sched_Rule{kind = .Interval, every_min = 120})
	expect_rule(t, "0 3,9,15,21 * * *", Sched_Rule{kind = .Interval, every_min = 360, phase_min = 180})
	expect_rule(t, "*/30 0-9 * * *", Sched_Rule{kind = .Interval, every_min = 30, hours = 0x3FF})
	expect_rule(t, "0 9,13,17 * * *", Sched_Rule{kind = .Interval, every_min = 60, hours = 1 << 9 | 1 << 13 | 1 << 17})
	for bad in ([]string{"0 9 1 * *", "* * * * *", "0 9,17 * * 1-5", "x y z", "0 9 * 6 *"}) {
		_, ok, why := d1_cron_rule(bad)
		testing.expectf(t, !ok && len(why) > 0, "%s should not map", bad)
	}

	UTC :: Sched_Zone{offset = proc(t: i64, _: rawptr) -> i64 {return 0}}
	base := i64(1796688000) // 2026-12-08 00:00 UTC, a Tuesday
	// The overnight window runs 0:00..9:30 and then waits for the next midnight.
	win := Sched_Rule{kind = .Interval, every_min = 30, hours = 0x3FF}
	testing.expect_value(t, sched_next_after(win, base + 9 * 3600, UTC), base + 9 * 3600 + 1800)
	testing.expect_value(t, sched_next_after(win, base + 9 * 3600 + 1800, UTC), base + 86400)
	testing.expect_value(t, sched_rule_label(win, UTC), "Every 30 minutes from 0:00 to 9:30")
	three := Sched_Rule{kind = .Interval, every_min = 60, hours = 1 << 9 | 1 << 13 | 1 << 17}
	testing.expect_value(t, sched_next_after(three, base + 9 * 3600, UTC), base + 13 * 3600)
	testing.expect_value(t, sched_rule_label(three, UTC), "Every day at 9:00, 13:00 and 17:00")
	six := Sched_Rule{kind = .Interval, every_min = 360, phase_min = 180}
	testing.expect_value(t, sched_next_after(six, base, UTC), base + 3 * 3600)
	testing.expect_value(t, sched_next_after(six, base + 3 * 3600, UTC), base + 9 * 3600)

	// Every fixture record: what maps, and what honestly can't.
	dir := d1_scratch("map")
	defer os.remove_all(dir)
	d1_write_db(dir, d1_fixture())
	list := d1_sched_read_db(fmt.tprintf("%s/%s", dir, D1_SCHED_DB), context.temp_allocator)
	testing.expect_value(t, len(list), 9)
	cant := 0
	for &s in list {
		line, ok, why := d1_import_line(&s, nil)
		if s.id == "sched_h" {
			testing.expect(t, !ok && strings.contains(why, "files"))
			cant += 1
			continue
		}
		testing.expectf(t, ok, "%s: %s", s.title, why)
		testing.expect(t, strings.contains(line, `"paused":true`))
		if s.id == "sched_g" do testing.expect(t, strings.contains(line, `"kind":"once"`) && strings.contains(line, `"at":1795027398`))
	}
	testing.expect_value(t, cant, 1)
	// Terminals and unknown timing are refused with a reason.
	sh, _ := d1_sched_from_json(d1_rec("sched_z", "a shell", `{"kind":"cron","expr":"0 9 * * *"}`, true, kind = "shell"), context.temp_allocator)
	_, ok_sh, _ := d1_import_line(&sh, nil)
	testing.expect(t, !ok_sh)
}

@(test)
test_d1_import_is_idempotent_and_paused :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := d1_scratch("idem")
	defer os.remove_all(dir)
	d1_write_db(dir, d1_fixture())
	now := i64(1796760000)
	d := d1_daemon(dir, now)
	list := d1_sched_read_db(fmt.tprintf("%s/%s", dir, D1_SCHED_DB), context.temp_allocator)
	p := D1_Plan{list = list}
	lines := make([dynamic]string, context.temp_allocator)
	d1_plan_import_lines(&p, &lines, context.temp_allocator)
	testing.expect_value(t, len(lines), 8)
	testing.expect_value(t, d1_apply(d, lines[:]), 8)
	testing.expect_value(t, len(d.schedules.list), 8)
	for &s in d.schedules.list {
		testing.expectf(t, s.paused, "%s starts paused", s.name)
		testing.expect(t, strings.has_prefix(s.id, "diri1-"))
	}
	a := &d.schedules.list[sched_find(&d.schedules, d1_odin_id("sched_a"))]
	testing.expect_value(t, a.note, D1_NOTE_RUNNING)
	testing.expect_value(t, a.name, "overnight-bug-sweep")
	testing.expect_value(t, a.cwd, "/Users/me/fun/anara")
	testing.expect_value(t, a.rule.hours, u32(0x3FF))
	testing.expect_value(t, len(a.runs), 3)
	testing.expect_value(t, a.runs[0].why, Sched_Why.Asleep)
	testing.expect_value(t, a.runs[2].state, Sched_Run_State.Failed)
	testing.expect(t, a.runs[2].seen && len(a.runs[2].err) > 0)
	testing.expect(t, len(a.model_id) > 0)
	testing.expect_value(t, model_spec_by_id(a.model_id).provider, Agent_Provider.Claude)
	f := &d.schedules.list[sched_find(&d.schedules, d1_odin_id("sched_f"))]
	testing.expect_value(t, model_spec_by_id(f.model_id).provider, Agent_Provider.Codex)
	e := &d.schedules.list[sched_find(&d.schedules, d1_odin_id("sched_e"))]
	testing.expect_value(t, e.note, "") // already off in 1.0
	b := &d.schedules.list[sched_find(&d.schedules, d1_odin_id("sched_b"))]
	testing.expect(t, b.wake_mac)
	testing.expect_value(t, d.schedules.next_check, i64(0)) // nothing armed while paused

	// Again: nothing added, and an edit made here survives.
	delete(a.name)
	a.name = strings.clone("mine now")
	testing.expect_value(t, d1_apply(d, lines[:]), 8)
	testing.expect_value(t, len(d.schedules.list), 8)
	testing.expect_value(t, d.schedules.list[sched_find(&d.schedules, d1_odin_id("sched_a"))].name, "mine now")

	// And after a restart the journal replays the same eight, still paused.
	d1_daemon_free(d)
	d2 := d1_daemon(dir, now)
	defer d1_daemon_free(d2)
	testing.expect_value(t, len(d2.schedules.list), 8)
	for &s in d2.schedules.list do testing.expect(t, s.paused)
	testing.expect_value(t, d1_apply(d2, lines[:]), 8)
	testing.expect_value(t, len(d2.schedules.list), 8)
}

@(test)
test_d1_move_pauses_diri1_and_moves_back :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := d1_scratch("move")
	defer os.remove_all(dir)
	data := fmt.tprintf("%s/odin", dir)
	fake: Fake_D1
	fake_start(&fake, d1_fixture())
	defer fake_stop(&fake)
	d := d1_daemon(dir, 1796760000)
	defer d1_daemon_free(d)

	p := d1_plan_make(dir, fake.path, data, context.temp_allocator)
	testing.expectf(t, p.live, "1.0 not reached: %s (sock %s fd %d)", p.err, fake.path, fake.fd)
	testing.expect_value(t, len(p.list), 9)
	testing.expect_value(t, len(p.to_move), 6) // enabled and mappable
	testing.expect_value(t, len(p.cant), 1)    // the folder watcher
	testing.expect_value(t, len(p.moved_ids), 0)

	ops := make([dynamic]string, context.temp_allocator)
	moved, failed := d1_move_forward(&p, fake.path, data, &ops, context.temp_allocator)
	testing.expect_value(t, moved, 6)
	testing.expect_value(t, len(failed), 0)
	testing.expect_value(t, fake.updates, 6)
	testing.expect(t, fake.spec_ok)
	for id in ([]string{"sched_a", "sched_b", "sched_c", "sched_d", "sched_f", "sched_i"}) {
		testing.expectf(t, !fake_enabled(&fake, id), "%s paused in 1.0", id)
	}
	testing.expect(t, fake_enabled(&fake, "sched_h")) // can't move, so 1.0 keeps running it
	d1_apply(d, ops[:])
	for &s in d.schedules.list {
		on_here := s.id != d1_odin_id("sched_e") && s.id != d1_odin_id("sched_g")
		testing.expectf(t, s.paused == !on_here, "%s paused=%v", s.name, s.paused)
		if on_here do testing.expect_value(t, s.note, "")
	}
	testing.expect(t, d.schedules.next_check > 0)
	testing.expect_value(t, len(d1_move_load(data)), 6)

	// Moving again changes nothing in 1.0.
	p2 := d1_plan_make(dir, fake.path, data, context.temp_allocator)
	testing.expect_value(t, len(p2.to_move), 0)
	testing.expect_value(t, len(p2.moved_ids), 6)

	// Move back: Odin's copies pause with the note, 1.0 runs them again.
	back := make([dynamic]string, context.temp_allocator)
	d1_move_back_ops(p2.moved_ids, &back, context.temp_allocator)
	d1_apply(d, back[:])
	for &s in d.schedules.list do testing.expectf(t, s.paused, "%s paused after Move back", s.name)
	testing.expect_value(t, d.schedules.list[sched_find(&d.schedules, d1_odin_id("sched_a"))].note, D1_NOTE_RUNNING)
	resumed, err := d1_move_back_finish(fake.path, data, p2.moved_ids)
	testing.expect_value(t, err, "")
	testing.expect_value(t, resumed, 6)
	for id in ([]string{"sched_a", "sched_b", "sched_c", "sched_d", "sched_f", "sched_i"}) {
		testing.expectf(t, fake_enabled(&fake, id), "%s running in 1.0 again", id)
	}
	testing.expect(t, !fake_enabled(&fake, "sched_e")) // it was off before; stays off
	testing.expect_value(t, len(d1_move_load(data)), 0)
	testing.expect(t, !os.exists(d1_move_path(data)))
}

@(test)
test_d1_move_needs_diri1_running :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := d1_scratch("off")
	defer os.remove_all(dir)
	d1_write_db(dir, d1_fixture())
	p := d1_plan_make(dir, fmt.tprintf("%s/none.sock", dir), fmt.tprintf("%s/odin", dir), context.temp_allocator)
	testing.expect(t, !p.live)
	testing.expect_value(t, len(p.list), 9) // read from the database instead
	ops := make([dynamic]string, context.temp_allocator)
	moved, _ := d1_move_forward(&p, "", fmt.tprintf("%s/odin", dir), &ops, context.temp_allocator)
	testing.expect_value(t, moved, 0)
	testing.expect_value(t, len(ops), 8) // imports only, all paused
	for l in ops do testing.expect(t, !strings.contains(l, `"paused":false`))
}

// Cron by brute force, independent of the importer: does minute-of-day `m` on weekday `wd` match?
@(private = "file")
cron_field_has :: proc(f: string, v: int) -> bool {
	for part in strings.split(f, ",", context.temp_allocator) {
		body, step := part, 1
		if k := strings.index_byte(part, '/'); k >= 0 {
			body = part[:k]
			step = strconv.atoi(part[k + 1:])
		}
		a, b := 0, 59
		if body != "*" {
			if k := strings.index_byte(body, '-'); k > 0 {
				a, b = strconv.atoi(body[:k]), strconv.atoi(body[k + 1:])
			} else {
				a = strconv.atoi(body)
				b = strings.index_byte(part, '/') >= 0 ? 59 : a
			}
		}
		if v >= a && v <= b && (v - a) % step == 0 do return true
	}
	return false
}

@(private = "file")
cron_next :: proc(expr: string, t: i64) -> i64 {
	f := strings.fields(expr, context.temp_allocator)
	for c := (t / 60 + 1) * 60; c < t + 8 * 86400; c += 60 {
		mod := (c % 86400) / 60
		wd := int(((c / 86400) + 4) % 7)
		if cron_field_has(f[0], int(mod % 60)) && cron_field_has(f[1], int(mod / 60)) && cron_field_has(f[4], wd) do return c
	}
	return 0
}

@(test)
test_d1_owner_cadences_survive_edits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	UTC :: Sched_Zone{offset = proc(t: i64, _: rawptr) -> i64 {return 0}}
	exprs := []string{"*/25 * * * *", "30 4 * * *", "0 9 * * *", "*/20 * * * *", "30 19 * * 1,3,5", "0 */2 * * *", "30 15 * * *", "0 3,9,15,21 * * *", "*/30 0-9 * * *"}
	dir := d1_scratch("owner")
	defer os.remove_all(dir)
	now := i64(1796688000 + 7 * 3600 + 13 * 60) // Tue 2026-12-08 07:13 UTC
	d := d1_daemon(dir, now)
	defer d1_daemon_free(d)
	for expr, i in exprs {
		id := fmt.tprintf("sched_o%d", i)
		s, _ := d1_sched_from_json(d1_rec(id, fmt.tprintf("job %d", i), fmt.tprintf(`{{"kind":"cron","expr":"%s"}}`, expr), true), context.temp_allocator)
		line, ok, why := d1_import_line(&s, nil)
		testing.expectf(t, ok, "%s: %s", expr, why)
		testing.expect_value(t, d1_apply(d, {line}), 1)
		oid := d1_odin_id(id)
		orig := d.schedules.list[sched_find(&d.schedules, oid)].rule

		// Same minutes as cron, for a week of runs.
		c, want := now, now
		for _ in 0 ..< 40 {
			c = sched_next_after(orig, c, UTC)
			want = cron_next(expr, want)
			testing.expectf(t, c == want, "%s: next %d, cron %d", expr, c, want)
			if c != want do break
		}

		// Rename only: the cadence is untouched.
		testing.expect_value(t, d1_apply(d, {fmt.tprintf(`{{"op":"sched_upsert","schedule":{{"id":"%s","name":"renamed %d"}}}}`, oid, i)}), 1)
		testing.expectf(t, d.schedules.list[sched_find(&d.schedules, oid)].rule == orig, "%s changed on rename", expr)

		// Edit in the composer: the words when they say it exactly, else the time stays as it is.
		sb := strings.builder_make(context.temp_allocator)
		keep := !sched_rule_phrasable(orig, now, UTC)
		rule := orig
		if !keep {
			toks := sched_tokenize(sched_rule_phrase(orig, now, UTC))
			rule = sched_parse_phrase(toks, 0, now, UTC).rule
		}
		sched_upsert_head(&sb, rule, keep, "a new task")
		fmt.sbprintf(&sb, `,"id":"%s"}}}}`, oid)
		testing.expect_value(t, d1_apply(d, {strings.to_string(sb)}), 1)
		got := &d.schedules.list[sched_find(&d.schedules, oid)]
		testing.expectf(t, got.rule == orig, "%s: edit gave %v, was %v", expr, got.rule, orig)
		testing.expect_value(t, got.prompt, "a new task")
		testing.expect_value(t, got.name, fmt.tprintf("renamed %d", i))
		if expr == "*/30 0-9 * * *" || expr == "*/25 * * * *" do testing.expectf(t, keep, "%s needs the read-only time", expr)
	}
	// And the journal brings every one back the same after a restart.
	rules := make([dynamic]Sched_Rule, context.temp_allocator)
	for &s in d.schedules.list do append(&rules, s.rule)
	d2 := d1_daemon(dir, now)
	defer d1_daemon_free(d2)
	for &s, i in d2.schedules.list do testing.expect(t, s.rule == rules[i])
}

// The Scheduled page's "Pause in Diri 1.0": only that one schedule is paused in 1.0 (through a
// fake 1.0 socket), it's recorded for Move back, and Odin's copy is turned on.
@(test)
test_d1_pause_one_from_the_list :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := d1_scratch("pause1")
	defer os.remove_all(dir)
	data := fmt.tprintf("%s/odin", dir)
	fake: Fake_D1
	fake_start(&fake, d1_fixture())
	defer fake_stop(&fake)

	err := d1_pause_one(fake.path, d1_odin_id("sched_c"), data)
	testing.expect_value(t, err, "")
	testing.expect_value(t, fake.updates, 1)
	testing.expect(t, fake.spec_ok)
	testing.expect(t, !fake_enabled(&fake, "sched_c"), "paused in 1.0")
	for id in ([]string{"sched_a", "sched_b", "sched_d", "sched_f", "sched_i"}) {
		testing.expectf(t, fake_enabled(&fake, id), "%s left running in 1.0", id)
	}
	moved := d1_move_load(data)
	testing.expect_value(t, len(moved), 1)
	if len(moved) == 1 do testing.expect_value(t, moved[0], "sched_c")
	testing.expect(t, len(d1_pause_one(fake.path, "diri1-nope", data)) > 0, "an id 1.0 doesn't have")
	testing.expect(t, len(d1_pause_one(fmt.tprintf("%s/none.sock", dir), d1_odin_id("sched_c"), data)) > 0, "1.0 not running")

	// The prompt: on success Odin's copy turns on; on failure it says why and stays open.
	odin_id := d1_odin_id("sched_c")
	list := []Sched_C{{id = odin_id, name = "Anara work recap (Mon/Wed/Fri)", paused = true, note = D1_NOTE_RUNNING}}
	saved := g_sched_ui.list
	defer g_sched_ui.list = saved
	g_sched_ui.list = list
	g_sched_list = {}
	sched_list_toggle(&g_app, 0)
	testing.expect_value(t, g_sched_list.d1_stage, Sched_D1_Stage.Ask)
	testing.expect_value(t, g_sched_list.test_sent_len, 0)
	sched_d1_choose(&g_app, true)
	testing.expect_value(t, g_sched_list.d1_stage, Sched_D1_Stage.Working)
	sched_d1_pause_finish(&g_app, "Diri 1.0 didn't answer")
	testing.expect_value(t, g_sched_list.d1_stage, Sched_D1_Stage.Ask)
	testing.expect(t, strings.contains(string(g_sched_list.d1_err[:g_sched_list.d1_err_len]), "didn't answer"))
	testing.expect(t, list[0].paused, "still paused here")
	sched_d1_choose(&g_app, true)
	sched_d1_pause_finish(&g_app, "")
	testing.expect_value(t, g_sched_list.d1_stage, Sched_D1_Stage.Closed)
	sent := string(g_sched_list.test_sent[:g_sched_list.test_sent_len])
	testing.expect(t, strings.contains(sent, `"op":"sched_set"`) && strings.contains(sent, `"paused":false`) && strings.contains(sent, odin_id), sent)
	testing.expect(t, !list[0].paused)
	g_sched_list = {}
}
