package diri

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/kqueue"
import "../sysport/posix"
import "core:testing"
import "core:time"

// Diri 1.0 handing its schedules to Odin (diri1_takeover.odin), against a fixture 1.0 folder in
// /tmp: its schedules-v1.sqlite, a fake daemon.sock (a listening socket), and a fake Engine
// process (/bin/sleep) whose exit is the signal. Never the real 1.0.

// 9:00 UTC on the fixture day, and the fixture's "now" (20:00 that day).
@(private = "file") NINE :: i64(1796720400)
@(private = "file") NOW :: i64(1796760000)
@(private = "file") DAY :: i64(86400)

@(private = "file")
rec :: proc(id, title, cron: string, enabled: bool, extra := "") -> string {
	return fmt.tprintf(`{{"id":"%s","title":"%s","when":{{"kind":"cron","expr":"%s"}},"spawn":{{"kind":{{"claudeCode":{{}}}},"cwd":"/Users/me/fun/anara","initialPrompt":"Check %s"}},"catchUpWindowMs":43200000,"keepAwake":false,"wakeMac":false,"enabled":%v,"createdAt":1790955644740.0,"revision":3%s}}`,
		id, title, cron, title, enabled, extra)
}

@(private = "file")
fixture :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, rec("sched_a", "Morning sweep", "0 9 * * *", true, fmt.tprintf(`,"nextDue":%d000.0,"runs":[{{"dueAt":%d000.0,"firedAt":%d004.0,"outcome":"onTime"}}]`, NINE + DAY, NINE, NINE)))
	append(&out, rec("sched_b", "Every two hours", "0 */2 * * *", true, fmt.tprintf(`,"nextDue":%d000.0`, NINE + 4 * 3600)))
	append(&out, rec("sched_e", "Off in 1.0", "*/25 * * * *", false))
	append(&out, `{"id":"sched_h","title":"inbox watcher","when":{"kind":"files","folder":"/Users/me/Inbox"},"spawn":{"kind":{"claudeCode":{}},"cwd":"/x","initialPrompt":"x"},"enabled":true,"createdAt":1.0,"revision":1}`)
	return out[:]
}

@(private = "file")
scratch :: proc(name: string) -> string {
	dir := fmt.tprintf("/tmp/d1k-%s-%d", name, time.now()._nsec)
	os.make_directory_all(dir)
	return dir
}

@(private = "file")
db_exec :: proc(dir: string, sql: string, args: ..string) {
	db: Sqlite3
	if sqlite3_open_v2(fmt.ctprintf("%s/%s", dir, D1_SCHED_DB), &db, c.int(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE), nil) != SQLITE_OK do return
	defer sqlite3_close_v2(db)
	st: Sqlite3_Stmt
	sqlite3_prepare_v2(db, strings.clone_to_cstring(sql, context.temp_allocator), -1, &st, nil)
	for a, i in args do sqlite3_bind_text(st, c.int(i + 1), raw_data(a), c.int(len(a)), SQLITE_TRANSIENT)
	sqlite3_step(st)
	sqlite3_finalize(st)
}

@(private = "file")
write_db :: proc(dir: string, recs: []string) {
	db_exec(dir, "CREATE TABLE schedules_v1 (id TEXT PRIMARY KEY, record TEXT NOT NULL)")
	for r in recs {
		s, _ := d1_sched_from_json(r, context.temp_allocator)
		db_exec(dir, "INSERT INTO schedules_v1 VALUES (?1, ?2)", s.id, r)
	}
}

// 1.0's record as it is on disk now.
@(private = "file")
d1_get :: proc(dir, id: string) -> (D1_Sched, string) {
	for &s in d1_sched_read_db(fmt.tprintf("%s/%s", dir, D1_SCHED_DB), context.temp_allocator) do if s.id == id do return s, s.raw
	return {}, ""
}

// What 1.0's Engine would fire on boot: refresh() arms only enabled records with a nextDue, and
// claim_due re-reads the record and skips a disabled one. Both checks, from the file.
@(private = "file")
d1_would_fire :: proc(dir: string, now: i64) -> (n: int) {
	for &s in d1_sched_read_db(fmt.tprintf("%s/%s", dir, D1_SCHED_DB), context.temp_allocator) {
		if s.enabled && s.next_due_ms > 0 && i64(s.next_due_ms / 1000) <= now do n += 1
	}
	return
}

@(private = "file", thread_local) g_fires: map[string]int // tests run in parallel

@(private = "file")
count_launch :: proc(d: ^Daemon, tidx: int, s: ^Schedule) {
	if s.id in g_fires {
		g_fires[s.id] += 1
	} else {
		g_fires[strings.clone(s.id)] = 1
	}
}

@(private = "file")
daemon_at :: proc(dir: string, now: i64) -> ^Daemon {
	d := new(Daemon)
	d.listen_fd = -1
	store_state_init(&d.state)
	d.state_path = fmt.aprintf("%s/state.json", dir)
	d.schedules.now_override = now
	d.schedules.zone = Sched_Zone{offset = proc(t: i64, _: rawptr) -> i64 {return 0}}
	sched_engine_init(&d.schedules, fmt.tprintf("%s/journal", dir), "")
	d.schedules.no_fsync = true
	d.schedules.launch_hook = count_launch
	return d
}

@(private = "file")
daemon_free :: proc(d: ^Daemon) {
	d1_takeover_close(d)
	sched_engine_destroy(&d.schedules)
	store_state_destroy(&d.state)
	delete(d.state_path)
	delete(d.clients)
	free(d)
}

@(private = "file")
copy_of :: proc(d: ^Daemon, d1_id: string) -> ^Schedule {
	i := sched_find(&d.schedules, d1_odin_id(d1_id))
	return i >= 0 ? &d.schedules.list[i] : nil
}

@(private = "file")
fires_reset :: proc(free_map := false) {
	for k in g_fires do delete(k)
	clear(&g_fires)
	if free_map {
		delete(g_fires)
		g_fires = nil
	}
}

// Waits for the kqueue to report something, then lets the daemon handle it.
@(private = "file")
wait_kq :: proc(d: ^Daemon, ms: int) -> bool {
	fds := [1]i32{d.d1.kq}
	ready := [1]u8{0}
	if diri_fd_poll(raw_data(fds[:]), 1, i32(ms), raw_data(ready[:])) <= 0 do return false
	d1_takeover_ready(d)
	return true
}

@(private = "file")
spawn_sleep :: proc() -> i32 {
	argv := []cstring{"/bin/sleep", "60", nil}
	pid, out_fd, err_fd: i32 = -1, -1, -1
	if diri_proc_spawn_argv(raw_data(argv), "", &pid, &out_fd, &err_fd) != 0 do return -1
	if out_fd >= 0 do diri_fd_close(out_fd)
	if err_fd >= 0 do diri_fd_close(err_fd)
	return pid
}

@(private = "file")
expect_taken :: proc(t: ^testing.T, d: ^Daemon, dir: string, ids: []string, loc := #caller_location) {
	for id in ids {
		s := copy_of(d, id)
		testing.expectf(t, s != nil && !s.paused && s.note == "", "%s on here", id, loc = loc)
		r, raw := d1_get(dir, id)
		testing.expectf(t, !r.enabled && r.next_due_ms == 0 && r.taken_ms > 0, "%s off in 1.0: %s", id, raw, loc = loc)
		testing.expectf(t, strings.contains(raw, `"revision":4`), "%s revision bumped once: %s", id, raw, loc = loc)
	}
}

// ── Tests ───────────────────────────────────────────────────────────────────

// 1.0 isn't running when the daemon starts: what it ran comes over at once, off there.
@(test)
test_d1_takeover_on_boot_when_closed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch("boot")
	defer os.remove_all(dir)
	write_db(dir, fixture())
	d := daemon_at(dir, NOW)
	defer daemon_free(d)
	d1_takeover_boot(d, dir)
	testing.expect(t, d.d1.active)
	expect_taken(t, d, dir, {"sched_a", "sched_b"})
	e := copy_of(d, "sched_e")
	testing.expect(t, e != nil && e.paused && e.note == "", "off in 1.0: imported, paused, no note")
	testing.expect(t, copy_of(d, "sched_h") == nil, "folder watchers can't move")
	h, _ := d1_get(dir, "sched_h")
	testing.expect(t, h.enabled, "and keep running in 1.0")
	r, _ := d1_get(dir, "sched_e")
	testing.expect(t, !r.enabled && r.taken_ms == 0, "untouched")
	testing.expect_value(t, d1_would_fire(dir, NOW + 7 * DAY), 0)
	// Watching 1.0's folder for its next start; nothing else.
	testing.expect(t, d.d1.dir_fd >= 0 && d.d1.db_fd < 0 && d.d1.pid == 0 && !d.d1.timer)

	// Idempotent: another pass, and another boot, change nothing on either side.
	_, before := d1_get(dir, "sched_a")
	testing.expect(t, d1_takeover_pass(d, false))
	_, after := d1_get(dir, "sched_a")
	testing.expect_value(t, after, before)
	expect_taken(t, d, dir, {"sched_a", "sched_b"})
	n := len(d.schedules.list)
	d2 := daemon_at(dir, NOW + 60)
	defer daemon_free(d2)
	d1_takeover_boot(d2, dir)
	testing.expect_value(t, len(d2.schedules.list), n)
	expect_taken(t, d2, dir, {"sched_a", "sched_b"})
}

// 1.0 runs (a fake socket, a fake Engine process): schedules wait here, one made in 1.0 meanwhile
// comes over paused, and when the Engine exits they all move.
@(test)
test_d1_takeover_on_exit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch("exit")
	defer os.remove_all(dir)
	write_db(dir, fixture())
	lfd := diri_uds_listen(fmt.ctprintf("%s/daemon.sock", dir))
	testing.expect(t, lfd >= 0)

	// The probe reads the socket's peer pid: here, this test process.
	probe := D1_Takeover{dir = dir}
	running, peer := d1_engine_probe(&probe)
	testing.expect(t, running)
	testing.expect_value(t, peer, i32(os.get_pid()))

	pid := spawn_sleep()
	if !testing.expect(t, pid > 0) do return // kill(-1) below would end every process of this user
	d := daemon_at(dir, NOW)
	defer daemon_free(d)
	d.d1.test_pid = pid
	d1_takeover_boot(d, dir)
	testing.expect_value(t, d.d1.pid, pid)
	testing.expect(t, d.d1.db_fd >= 0 && d.d1.dir_fd < 0)
	for id in ([]string{"sched_a", "sched_b"}) {
		s := copy_of(d, id)
		testing.expectf(t, s != nil && s.paused && s.note == D1_NOTE_RUNNING, "%s waits", id)
		r, _ := d1_get(dir, id)
		testing.expectf(t, r.enabled, "%s still runs in 1.0", id)
	}

	// Made in 1.0 while it runs: comes over paused, waiting.
	db_exec(dir, "INSERT INTO schedules_v1 VALUES (?1, ?2)", "sched_n", rec("sched_n", "New one", "30 7 * * *", true, fmt.tprintf(`,"nextDue":%d000.0`, NINE + DAY - 5400)))
	testing.expect(t, wait_kq(d, 2000), "the database write is noticed")
	n := copy_of(d, "sched_n")
	testing.expect(t, n != nil && n.paused && n.note == D1_NOTE_RUNNING)

	// The Engine exits (its socket file stays behind, as after a crash).
	diri_fd_close(lfd)
	posix.kill(posix.pid_t(pid), .SIGKILL)
	ec: i32
	for _ in 0 ..< 200 {
		if diri_proc_wait_nonblock(pid, &ec) != 0 do break
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, wait_kq(d, 2000), "the exit is noticed")
	testing.expect_value(t, d.d1.pid, i32(0))
	expect_taken(t, d, dir, {"sched_a", "sched_b", "sched_n"})
	testing.expect(t, d.d1.dir_fd >= 0 && d.d1.db_fd < 0)
	testing.expect_value(t, d1_would_fire(dir, NOW + 7 * DAY), 0)
}

// After the takeover 1.0 starts again, and closes again: each occurrence runs once, here.
@(test)
test_d1_restart_after_takeover_runs_nothing_twice :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer fires_reset(true)
	dir := scratch("restart")
	defer os.remove_all(dir)
	write_db(dir, fixture())
	d := daemon_at(dir, NOW)
	defer daemon_free(d)
	d1_takeover_boot(d, dir)
	expect_taken(t, d, dir, {"sched_a", "sched_b"})

	// 1.0 starts: its folder changes, its socket answers. It finds nothing to fire, even late.
	lfd := diri_uds_listen(fmt.ctprintf("%s/daemon.sock", dir))
	pid := spawn_sleep()
	if !testing.expect(t, pid > 0) do return // kill(-1) below would end every process of this user
	d.d1.test_pid = pid
	testing.expect(t, wait_kq(d, 2000), "1.0's start is noticed")
	testing.expect_value(t, d.d1.pid, pid)
	testing.expect_value(t, d1_would_fire(dir, NOW + 2 * DAY), 0)
	expect_taken(t, d, dir, {"sched_a", "sched_b"}) // still on here, nothing re-paused

	// A day passes: Odin fires every occurrence once.
	for now := NOW; now <= NOW + DAY; now += 60 {
		d.schedules.now_override = now
		sched_tick(d)
	}
	testing.expect_value(t, g_fires[d1_odin_id("sched_a")], 1)  // tomorrow 9:00
	testing.expect_value(t, g_fires[d1_odin_id("sched_b")], 13) // every two hours, 20:00 to 20:00
	testing.expect_value(t, d1_would_fire(dir, NOW + DAY), 0)

	// 1.0 closes again: nothing changes.
	_, before := d1_get(dir, "sched_b")
	diri_fd_close(lfd)
	posix.kill(posix.pid_t(pid), .SIGKILL)
	ec: i32
	for _ in 0 ..< 200 {
		if diri_proc_wait_nonblock(pid, &ec) != 0 do break
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, wait_kq(d, 2000))
	_, after := d1_get(dir, "sched_b")
	testing.expect_value(t, after, before)
	expect_taken(t, d, dir, {"sched_a", "sched_b"})
}

// A takeover at the fire time fires that occurrence exactly once, whichever app it falls to.
@(test)
test_d1_takeover_at_fire_time :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer fires_reset(true)
	Case :: struct {
		name:     string,
		at:       i64,    // when the takeover happens
		extra:    string, // 1.0's record: nextDue and runs
		want_now: int,    // fires within the next minute
	}
	cases := []Case{
		// 1.0 closed seconds before 9:00: Odin fires at 9:00.
		{"before", NINE - 20, fmt.tprintf(`,"nextDue":%d000.0`, NINE), 1},
		// Closed at 9:00 before claiming it: Odin fires it now, on time.
		{"missed by 1.0", NINE + 20, fmt.tprintf(`,"nextDue":%d000.0`, NINE), 1},
		// 1.0 fired 9:00 and then closed: not again.
		{"fired by 1.0", NINE + 20, fmt.tprintf(`,"nextDue":%d000.0,"runs":[{{"dueAt":%d000.0,"firedAt":%d000.0,"outcome":"onTime"}}]`, NINE + DAY, NINE, NINE), 0},
		// Long past and never run: not caught up here.
		{"hours late", NINE + 3 * 3600, fmt.tprintf(`,"nextDue":%d000.0`, NINE), 0},
	}
	for cs in cases {
		fires_reset()
		dir := scratch("fire")
		write_db(dir, {rec("sched_a", "Nine", "0 9 * * *", true, cs.extra)})
		d := daemon_at(dir, cs.at)
		d1_takeover_boot(d, dir)
		expect_taken(t, d, dir, {"sched_a"})
		for now := cs.at; now <= cs.at + 60; now += 5 {
			d.schedules.now_override = now
			sched_tick(d)
		}
		testing.expectf(t, g_fires[d1_odin_id("sched_a")] == cs.want_now, "%s: fired %d, want %d", cs.name, g_fires[d1_odin_id("sched_a")], cs.want_now)
		// And from then on, once a day: the next one is tomorrow 9:00.
		testing.expectf(t, copy_of(d, "sched_a").next_due == NINE + DAY, "%s: next %d", cs.name, copy_of(d, "sched_a").next_due)
		testing.expect_value(t, d1_would_fire(dir, NINE + 2 * DAY), 0)
		daemon_free(d)
		os.remove_all(dir)
	}
}

// A takeover cut off between 1.0's commit and Odin's journal finishes on the next pass; a copy
// deleted here is never brought back, and 1.0 keeps it.
@(test)
test_d1_takeover_interrupted_and_deleted :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch("cut")
	defer os.remove_all(dir)
	write_db(dir, fixture())
	d := daemon_at(dir, NOW)
	defer daemon_free(d)
	d.d1.dir = dir
	// Import while 1.0 "runs", then hand over in 1.0 only, as if Odin died right after.
	testing.expect(t, d1_takeover_pass(d, true))
	testing.expect(t, copy_of(d, "sched_a").paused)
	_, herr := d1_db_hand_over(fmt.tprintf("%s/%s", dir, D1_SCHED_DB), {"sched_a"}, NOW)
	testing.expect(t, !herr)
	testing.expect(t, copy_of(d, "sched_a").paused, "Odin hasn't turned it on yet")

	// The owner deletes sched_b's copy here.
	ob := d1_odin_id("sched_b")
	del := make(json.Object, allocator = context.temp_allocator)
	del["id"] = json.String(ob)
	sched_handle_op(d, "sched_delete", del)
	testing.expect(t, copy_of(d, "sched_b") == nil)

	testing.expect(t, d1_takeover_pass(d, false))
	expect_taken(t, d, dir, {"sched_a"})
	testing.expect(t, copy_of(d, "sched_b") == nil, "deleted stays deleted")
	b, _ := d1_get(dir, "sched_b")
	testing.expect(t, b.enabled, "so 1.0 keeps it")

	// Across a restart (journal replay) and the app's launch import too.
	d2 := daemon_at(dir, NOW)
	defer daemon_free(d2)
	d2.d1.dir = dir
	testing.expect(t, sched_d1_gone(&d2.schedules, ob))
	testing.expect(t, d1_takeover_pass(d2, false))
	testing.expect(t, copy_of(d2, "sched_b") == nil)
	testing.expect(t, sched_compact(&d2.schedules))
	d3 := daemon_at(dir, NOW)
	defer daemon_free(d3)
	testing.expect(t, sched_d1_gone(&d3.schedules, ob), "compaction keeps it")
}

// Rows imported before this change said "Paused: still running in Diri 1.0": they now wait with
// the new words, and the switch still asks first.
@(test)
test_d1_waiting_note_migrates :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch("note")
	defer os.remove_all(dir)
	write_db(dir, fixture())
	d := daemon_at(dir, NOW)
	defer daemon_free(d)
	d.d1.dir = dir
	testing.expect(t, d1_takeover_pass(d, true))
	a := copy_of(d, "sched_a")
	delete(a.note)
	a.note = strings.clone(D1_NOTE_RUNNING_V1)
	testing.expect(t, d1_takeover_pass(d, true))
	testing.expect_value(t, copy_of(d, "sched_a").note, D1_NOTE_RUNNING)
	sc := Sched_C{id = "x", paused = true, note = D1_NOTE_RUNNING_V1}
	kind, _ := sched_toggle_plan(&sc)
	testing.expect_value(t, kind, Sched_Toggle.Ask_D1)
}

// Idle costs nothing: no 1.0 means no kqueue at all; 1.0 closed means one quiet folder watch.
@(test)
test_d1_takeover_idle_has_no_wakeups :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch("idle")
	defer os.remove_all(dir)
	d := daemon_at(dir, NOW)
	defer daemon_free(d)
	d1_takeover_boot(d, fmt.tprintf("%s/not-installed", dir))
	testing.expect(t, !d.d1.active)
	testing.expect_value(t, d1_takeover_fd(d), i32(-1))

	d1dir := fmt.tprintf("%s/d1", dir)
	os.make_directory_all(d1dir)
	write_db(d1dir, fixture())
	d1_takeover_boot(d, d1dir)
	testing.expect(t, d.d1.active && !d.d1.timer && d.d1.pid == 0)
	passes := d.d1.passes
	evs: [4]kqueue.KEvent
	ts := posix.timespec{tv_nsec = 300 * 1_000_000}
	n, _ := kqueue.kevent(posix.FD(d.d1.kq), nil, evs[:], &ts)
	testing.expect_value(t, n, c.int(0))
	testing.expect_value(t, d.d1.passes, passes)
}

// Taken over, then turned back on in 1.0 while it runs: 1.0 has it until it closes, then Odin
// again. Every occurrence runs once, in one app.
@(test)
test_d1_reenabled_in_d1_pauses_here_until_it_closes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer fires_reset(true)
	dir := scratch("reenable")
	defer os.remove_all(dir)
	write_db(dir, fixture())
	d := daemon_at(dir, NOW) // 20:00
	defer daemon_free(d)
	d1_takeover_boot(d, dir)
	expect_taken(t, d, dir, {"sched_b"})
	ob := d1_odin_id("sched_b")
	tick := proc(d: ^Daemon, from, to: i64) {
		for now := from; now <= to; now += 60 {
			d.schedules.now_override = now
			sched_tick(d)
		}
	}
	tick(d, NOW, NOW + 3600 - 60)
	testing.expect_value(t, g_fires[ob], 1) // 20:00, here

	// 21:00: 1.0 starts, and the owner turns it back on there (its schedule.update re-saves the
	// spec: on, armed for 22:00, our mark gone).
	lfd := diri_uds_listen(fmt.ctprintf("%s/daemon.sock", dir))
	pid := spawn_sleep()
	if !testing.expect(t, pid > 0) do return // kill(-1) below would end every process of this user
	d.d1.test_pid = pid
	testing.expect(t, wait_kq(d, 2000), "1.0's start is noticed")
	testing.expect_value(t, d.d1.pid, pid)
	db_exec(dir, "UPDATE schedules_v1 SET record=?1 WHERE id='sched_b'", rec("sched_b", "Every two hours", "0 */2 * * *", true, fmt.tprintf(`,"nextDue":%d000.0`, NOW + 7200)))
	testing.expect(t, wait_kq(d, 2000), "the change is noticed")
	b := copy_of(d, "sched_b")
	testing.expect(t, b.paused && b.note == D1_NOTE_RUNNING, "paused here at once, waiting")

	// 22:00 is 1.0's: it fires there (its claim records the run), not here.
	tick(d, NOW + 3600, NOW + 3 * 3600 - 60)
	testing.expect_value(t, g_fires[ob], 1)
	db_exec(dir, "UPDATE schedules_v1 SET record=?1 WHERE id='sched_b'", rec("sched_b", "Every two hours", "0 */2 * * *", true, fmt.tprintf(`,"nextDue":%d000.0,"runs":[{{"dueAt":%d000.0,"firedAt":%d000.0,"outcome":"onTime"}}]`, NOW + 4 * 3600, NOW + 7200, NOW + 7200)))
	for wait_kq(d, 200) {} // drain

	// 23:00: 1.0 closes. Odin takes it back from midnight on; 22:00 isn't run again.
	d.schedules.now_override = NOW + 3 * 3600
	diri_fd_close(lfd)
	posix.kill(posix.pid_t(pid), .SIGKILL)
	ec: i32
	for _ in 0 ..< 200 {
		if diri_proc_wait_nonblock(pid, &ec) != 0 do break
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, wait_kq(d, 2000), "the exit is noticed")
	b = copy_of(d, "sched_b")
	testing.expect(t, !b.paused && b.note == "", "on here again")
	r, _ := d1_get(dir, "sched_b")
	testing.expect(t, !r.enabled && r.taken_ms > 0, "off in 1.0 again")
	tick(d, NOW + 3 * 3600, NOW + 5 * 3600)
	testing.expect_value(t, g_fires[ob], 2) // 20:00 and 0:00 here; 22:00 was 1.0's
	testing.expect_value(t, d1_would_fire(dir, NOW + 2 * DAY), 0)
}

// Back to 1.0 for two days and then to Odin again (hand_back.odin): what ran there isn't run
// again, and what was turned off on either side stays off.
@(test)
test_d1_schedules_go_back_and_return :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer fires_reset(true)
	dir := scratch("trip")
	defer os.remove_all(dir)
	recs := fixture()
	write_db(dir, {recs[0], recs[1], recs[2], recs[3], rec("sched_c", "Noon", "0 12 * * *", true, fmt.tprintf(`,"nextDue":%d000.0`, NINE + DAY + 3 * 3600))})
	{
		d := daemon_at(dir, NOW)
		defer daemon_free(d)
		d1_takeover_boot(d, dir)
		b := copy_of(d, "sched_b") // turned off here by the person
		b.paused = true
		sched_journal_schedule(&d.schedules, b)
		n, ok := hand_back_write(dir, &d.state, &d.schedules, dir)
		testing.expect(t, ok && n == 0)
		data, _ := os.read_entire_file_from_path(hand_back_path(dir), context.temp_allocator)
		testing.expect(t, strings.contains(string(data), `"schedulesOff":["sched_b"]`))
	}
	// Not taken in by 1.0: nothing changes.
	{
		d := daemon_at(dir, NOW + 60)
		defer daemon_free(d)
		hand_back_return(d, dir, dir)
		testing.expect(t, !copy_of(d, "sched_a").paused && os.exists(hand_back_path(dir)))
	}
	// 1.0 takes it in, runs the morning sweep twice, and the person turns "Noon" off there.
	v, _ := json.parse(os.read_entire_file_from_path(hand_back_path(dir), context.temp_allocator) or_else nil, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, HAND_BACK_LEDGER), transmute([]u8)fmt.tprintf(`{{"version":1,"lastId":"%s"}}`, json_obj_str(o, "id", "")))
	set :: proc(dir, id, r: string) {db_exec(dir, "UPDATE schedules_v1 SET record=?1 WHERE id=?2", r, id)}
	set(dir, "sched_a", rec("sched_a", "Morning sweep", "0 9 * * *", true, fmt.tprintf(`,"nextDue":%d000.0,"runs":[{{"dueAt":%d000.0,"firedAt":%d004.0,"outcome":"onTime"}}]`, NINE + 3 * DAY, NINE + 2 * DAY, NINE + 2 * DAY)))
	set(dir, "sched_b", rec("sched_b", "Every two hours", "0 */2 * * *", false))
	set(dir, "sched_c", rec("sched_c", "Noon", "0 12 * * *", false))

	d := daemon_at(dir, NOW + 2 * DAY)
	defer daemon_free(d)
	hand_back_return(d, dir, dir)
	testing.expect(t, !os.exists(hand_back_path(dir)), "once per trip")
	testing.expect(t, copy_of(d, "sched_a").paused && copy_of(d, "sched_a").note == D1_NOTE_RUNNING)
	sched_tick(d)
	testing.expect_value(t, len(g_fires), 0)
	d1_takeover_boot(d, dir)
	testing.expect(t, !copy_of(d, "sched_a").paused)
	testing.expect(t, copy_of(d, "sched_b").paused && copy_of(d, "sched_b").note == "")
	testing.expect(t, copy_of(d, "sched_c").paused && copy_of(d, "sched_c").note == "")
	for now := NOW + 2 * DAY; now <= NINE + 3 * DAY + 120; now += 60 {
		d.schedules.now_override = now
		sched_tick(d)
	}
	testing.expect_value(t, g_fires[d1_odin_id("sched_a")], 1)
	testing.expect_value(t, len(g_fires), 1)
	testing.expect_value(t, d1_would_fire(dir, NOW + 9 * DAY), 0)
}
