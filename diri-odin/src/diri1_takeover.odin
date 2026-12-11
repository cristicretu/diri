package diri

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/kqueue"
import "../sysport/posix"

// Diri 1.0's schedules move to Odin by themselves: the daemon takes each one over the moment 1.0
// can no longer run it, that is when 1.0's Engine (whatever answers its daemon.sock) isn't
// running. A schedule is on in exactly one app.
//
// Noticing, event-driven (one kqueue, in the daemon's poll set, so it adds no wakeups of its own):
//   1.0 running      EVFILT_PROC NOTE_EXIT on its Engine (the socket peer's pid), and NOTE_WRITE on
//                    schedules-v1.sqlite (a schedule made there is imported paused, waiting; one
//                    taken over and turned back on there pauses here until 1.0 closes again)
//   1.0 closed       NOTE_WRITE on 1.0's folder (starting creates daemon.sock and writes its files)
//   not installed    nothing at all
//
// Taking over, with 1.0 closed: one IMMEDIATE transaction on 1.0's database turns each schedule
// off there (enabled=false, no nextDue, revision+1, exactly what 1.0's own schedule.update writes
// to disable one) and marks it D1_TAKEN_KEY; then Odin's copy turns on, from the newest
// occurrence 1.0 handled. Offline writes are safe in 1.0's format: its Engine holds no
// connection or lock between operations (it opens the file per operation, rollback journal,
// 2 s busy timeout), unknown record fields are ignored on read, and every fire re-reads the
// record in its own IMMEDIATE transaction and skips a disabled one (claim_due). That matters
// because 1.0 catches up on boot: an enabled record whose nextDue passed fires once, late, within
// its catch-up window (12 h by default). The transaction is the guard: if 1.0 starts and claims
// an occurrence first, Odin reads that run in the same transaction and counts from it.
// The mark lets a takeover interrupted between 1.0's commit and Odin's journal finish on the
// next pass; 1.0 drops it the next time it saves that record itself.

D1_TAKEN_KEY   :: "takenByDiriOdin"
D1_RETRY_S     :: 60 // 1.0's database was busy: try again
D1_SLOW_POLL_S :: 90 // 1.0 answers but its pid can't be read: look again now and then

D1_Takeover :: struct {
	active:  bool, // the rest is meaningful only when set
	dir:     string,
	kq:      i32,
	dir_fd:  i32, // watched while 1.0 is closed
	db_fd:   i32, // watched while 1.0 runs
	pid:     i32, // 1.0's Engine, watched for its exit
	timer:   bool,
	// Tests
	passes:   int,
	test_pid: i32, // the pid to watch for a running 1.0 (a fake socket's peer is the test itself)
	// Stopping a headless Engine (d1_engine_stop.odin)
	stop:       bool,
	woke:       bool, // paused agents were resumed since the Engine was last seen
	app_pid:    i32,  // 1.0's app, watched for its exit
	app_seen:   i32,
	stop_at:    i64,  // Unix seconds: the grace ends
	stop_tries: int,
	test_grace: int,
	missing:    bool, // one that is on there couldn't be brought over yet (its agent has no model here)
}

O_EVTONLY  :: 0x00008000
O_CLOEXEC_ :: 0x01000000

foreign import d1_libc { SYSTEM_LIB }
@(private = "file")
foreign d1_libc {
	@(link_name = "dpx_c_open" when ODIN_OS == .Windows else "open")
	d1_c_open :: proc(path: cstring, flags: c.int, #c_vararg args: ..any) -> c.int ---
}

// ── Lifecycle ───────────────────────────────────────────────────────────────

// After daemon_sched_boot. `dir` is 1.0's data folder; nothing happens when it doesn't exist.
// `stop`: ask 1.0's Engine to exit once 1.0's app is gone (d1_engine_stop.odin).
d1_takeover_boot :: proc(d: ^Daemon, dir: string, stop := false) {
	t := &d.d1
	if t.active || len(dir) == 0 || !os.is_dir(dir) do return
	if len(dir) + len("/daemon.sock") >= 104 do return // can't probe it, so never assume it's closed
	kq, err := kqueue.kqueue()
	if err != .NONE do return
	t^ = D1_Takeover{active = true, dir = strings.clone(dir), kq = i32(kq), dir_fd = -1, db_fd = -1, test_pid = t.test_pid, stop = stop, test_grace = t.test_grace}
	d1_takeover_check(d)
}

d1_takeover_close :: proc(d: ^Daemon) {
	t := &d.d1
	if !t.active do return
	if t.dir_fd >= 0 do posix.close(posix.FD(t.dir_fd))
	if t.db_fd >= 0 do posix.close(posix.FD(t.db_fd))
	posix.close(posix.FD(t.kq))
	delete(t.dir)
	t^ = {}
}

// The fd for the daemon's poll set, or -1.
d1_takeover_fd :: proc(d: ^Daemon) -> i32 {
	return d.d1.active ? d.d1.kq : -1
}

// The poll said the kqueue has events.
d1_takeover_ready :: proc(d: ^Daemon) {
	t := &d.d1
	if !t.active do return
	evs: [8]kqueue.KEvent
	zero := posix.timespec{}
	n, _ := kqueue.kevent(posix.FD(t.kq), nil, evs[:], &zero)
	for i in 0 ..< int(n) {
		ev := &evs[i]
		#partial switch ev.filter {
		case .Proc:
			if i32(ev.ident) == t.pid do t.pid = 0 // one-shot
			if i32(ev.ident) == t.app_pid do t.app_pid = 0
		case .Timer:
			t.timer = false
		case .VNode:
			if .Delete in ev.fflags.vnode || .Rename in ev.fflags.vnode {
				// The file went away: its watch is stale.
				if i32(ev.ident) == t.dir_fd {posix.close(posix.FD(t.dir_fd)); t.dir_fd = -1}
				if i32(ev.ident) == t.db_fd {posix.close(posix.FD(t.db_fd)); t.db_fd = -1}
			}
		}
	}
	if n > 0 do d1_takeover_check(d)
}

// ── Is 1.0 running? ─────────────────────────────────────────────────────────

// Connects to 1.0's socket. Not running only when nothing listens there (or there is no socket);
// any other failure counts as running, so a doubt never moves a schedule.
d1_engine_probe :: proc(t: ^D1_Takeover) -> (running: bool, pid: i32) {
	path := fmt.tprintf("%s/daemon.sock", t.dir)
	addr: posix.sockaddr_un
	if len(path) >= len(addr.sun_path) do return true, 0
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return true, 0
	defer posix.close(fd)
	addr.sun_family = .UNIX
	for i in 0 ..< len(path) do addr.sun_path[i] = c.char(path[i])
	posix.sockaddr_un_set_len(&addr)
	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		#partial switch posix.errno() {
		case .ECONNREFUSED, .ENOENT: return false, 0
		}
		return true, 0
	}
	SOL_LOCAL :: 0
	LOCAL_PEERPID :: 2
	p: i32
	l := posix.socklen_t(size_of(p))
	if posix.getsockopt(fd, SOL_LOCAL, posix.Sock_Option(LOCAL_PEERPID), &p, &l) != .OK do p = 0
	if t.test_pid != 0 do p = t.test_pid
	return true, p
}

// ── Watches ─────────────────────────────────────────────────────────────────

@(private = "file")
d1_kev :: proc(t: ^D1_Takeover, ev: kqueue.KEvent) -> bool {
	evs := [1]kqueue.KEvent{ev}
	_, err := kqueue.kevent(posix.FD(t.kq), evs[:], nil, nil)
	return err == .NONE
}

@(private = "file")
d1_watch_file :: proc(t: ^D1_Takeover, fd: ^i32, path: string, on: bool) {
	if !on {
		if fd^ >= 0 do posix.close(posix.FD(fd^)) // closing drops its kevent
		fd^ = -1
		return
	}
	if fd^ >= 0 do return
	f := d1_c_open(strings.clone_to_cstring(path, context.temp_allocator), O_EVTONLY | O_CLOEXEC_)
	if f < 0 do return
	ev := kqueue.KEvent{ident = uintptr(f), filter = .VNode, flags = {.Add, .Clear}}
	ev.fflags.vnode = {.Write, .Extend, .Delete, .Rename}
	if !d1_kev(t, ev) {
		posix.close(posix.FD(f))
		return
	}
	fd^ = i32(f)
}

d1_watch_pid :: proc(t: ^D1_Takeover, pid: i32) -> bool {
	ev := kqueue.KEvent{ident = uintptr(pid), filter = .Proc, flags = {.Add, .One_Shot}}
	ev.fflags.fproc = {.Exit}
	return d1_kev(t, ev)
}

@(private = "file")
d1_timer :: proc(t: ^D1_Takeover, secs: int) {
	if t.timer do return
	ev := kqueue.KEvent{ident = 1, filter = .Timer, flags = {.Add, .One_Shot}, data = c.long(secs)}
	ev.fflags.timer = {.Seconds}
	t.timer = d1_kev(t, ev)
}

// Looks at 1.0 and re-arms the one watch that matters now.
d1_takeover_check :: proc(d: ^Daemon) {
	t := &d.d1
	if !t.active do return
	db_path := fmt.tprintf("%s/%s", t.dir, D1_SCHED_DB)
	for _ in 0 ..< 3 {
		running, pid := d1_engine_probe(t)
		if running {
			d1_watch_file(t, &t.dir_fd, t.dir, false)
			d1_watch_file(t, &t.db_fd, db_path, true)
			_ = d1_takeover_pass(d, true) // new ones come over paused
			t.woke = false
			if s := d1_stop_consider(d); s > 0 do d1_timer(t, s)
			if pid <= 0 {
				d1_timer(t, D1_SLOW_POLL_S)
				return
			}
			if pid == t.pid do return
			if d1_watch_pid(t, pid) {
				t.pid = pid
				return
			}
			continue // it exited before the watch: look again
		}
		t.pid = 0
		d1_watch_file(t, &t.db_fd, db_path, false)
		d1_stop_gone(t)
		if !d1_takeover_pass(d, false) || t.missing do d1_timer(t, D1_RETRY_S)
		// Armed after the pass, so its own write to 1.0's database doesn't wake it.
		d1_watch_file(t, &t.dir_fd, t.dir, true)
		return
	}
}

// ── The pass ────────────────────────────────────────────────────────────────

// Imports what isn't here yet (paused) and, when 1.0 is closed, takes over every schedule that
// is on there. Idempotent. false = 1.0's database couldn't be written (try again later).
d1_takeover_pass :: proc(d: ^Daemon, d1_running: bool) -> bool {
	t := &d.d1
	e := &d.schedules
	t.passes += 1
	if t.missing do models_reload_cache()
	t.missing = false
	db_path := fmt.tprintf("%s/%s", t.dir, D1_SCHED_DB)
	list := d1_sched_read_db(db_path, context.temp_allocator)
	hosts := d1_read_hosts(t.dir, context.temp_allocator)

	// Older journals said "Paused: still running in Diri 1.0".
	for &s in e.list do if s.note == D1_NOTE_RUNNING_V1 {
		delete(s.note)
		s.note = strings.clone(D1_NOTE_RUNNING)
		sched_journal_schedule(e, &s)
		e.dirty = true
	}

	want := make([dynamic]string, context.temp_allocator) // 1.0 ids to take over
	on_in_d1 := make(map[string]bool, allocator = context.temp_allocator) // Odin ids
	for &s in list {
		line, ok, _ := d1_import_line(&s, hosts, context.temp_allocator)
		if !ok do continue
		oid := d1_odin_id(s.id)
		if sched_d1_gone(e, oid) do continue
		if sched_find(e, oid) < 0 {
			if v, err := json.parse_string(line, allocator = context.temp_allocator); err == .None {
				if o, is_o := v.(json.Object); is_o do _ = sched_op_import(d, o)
			}
		}
		si := sched_find(e, oid)
		if si < 0 {
			if s.enabled do t.missing = true
			continue
		}
		if s.enabled do on_in_d1[oid] = true
		// Turned back on in 1.0 while it runs: 1.0 has it until it closes again.
		if d1_running && s.enabled && e.list[si].d1_taken && !e.list[si].paused {
			c := &e.list[si]
			c.paused = true
			delete(c.note)
			c.note = strings.clone(D1_NOTE_RUNNING)
			sched_journal_schedule(e, c)
			e.dirty = true
		}
		// On there, or an interrupted takeover (off there with our mark, still waiting here).
		if s.enabled || (s.taken_ms > 0 && e.list[si].paused && d1_note_waiting(e.list[si].note)) {
			append(&want, s.id)
		}
	}

	ok := true
	if !d1_running && len(want) > 0 {
		dues, werr := d1_db_hand_over(db_path, want[:], sched_now(e))
		if werr {
			ok = false
		} else {
			for id, last in dues do d1_take_one(e, d1_odin_id(id), last)
		}
	}

	// A copy can't wait for a schedule 1.0 no longer runs.
	if !d1_running && ok {
		for &s in e.list {
			if !s.paused || !d1_note_waiting(s.note) || on_in_d1[s.id] do continue
			delete(s.note)
			s.note = ""
			sched_journal_schedule(e, &s)
			e.dirty = true
		}
	}
	if e.dirty {
		sched_recompute(e)
		e.wake_dirty = true
	}
	return ok
}

// Turns Odin's copy on, counting from `last` (the newest occurrence 1.0 handled, Unix seconds):
// an occurrence within the on-time grace that 1.0 didn't run fires here once, older ones don't.
d1_take_one :: proc(e: ^Sched_Engine, odin_id: string, last: i64) {
	si := sched_find(e, odin_id)
	if si < 0 do return
	s := &e.list[si]
	s.d1_taken = true
	if !s.paused {
		// Already on here too ("run in both"): only 1.0 stopped.
		if len(s.note) > 0 {delete(s.note); s.note = ""}
		sched_journal_schedule(e, s)
		e.dirty = true
		return
	}
	now := sched_now(e)
	s.paused = false
	delete(s.note)
	s.note = ""
	if s.rule.kind == .Once {
		// Ran there, or long gone: done. Otherwise it fires here.
		s.last_due = (last >= s.rule.at || s.rule.at < now - SCHED_GRACE_S) ? s.rule.at : 0
	} else {
		// Its own last_due counts from the import, not from what ran: use the runs.
		own: i64
		for &r in s.runs do if r.why != .Manual do own = max(own, r.due)
		s.last_due = max(own, last, now - SCHED_GRACE_S)
	}
	sched_journal_schedule(e, s)
	e.dirty = true
}

// One IMMEDIATE transaction: each schedule still on in 1.0 is turned off there and marked.
// Returns, per 1.0 id taken over (also ones a previous pass already turned off and marked), the
// newest occurrence 1.0 handled. err = the database couldn't be written; nothing changed.
d1_db_hand_over :: proc(path: string, ids: []string, now: i64) -> (dues: map[string]i64, err: bool) {
	dues = make(map[string]i64, allocator = context.temp_allocator)
	db: Sqlite3
	SQLITE_OPEN_NOFOLLOW :: 0x01000000
	// NOFOLLOW refuses a symlink anywhere in the path (/tmp, /var on macOS): resolve the folder,
	// as 1.0 does, so only the database file itself must not be a link.
	k := strings.last_index_byte(path, '/')
	if k <= 0 do return dues, true
	rbuf: [1024]u8 // PATH_MAX
	real := posix.realpath(strings.clone_to_cstring(path[:k], context.temp_allocator), raw_data(rbuf[:]))
	if real == nil do return dues, true
	full := fmt.tprintf("%s%s", string(real), path[k:])
	if sqlite3_open_v2(strings.clone_to_cstring(full, context.temp_allocator), &db, c.int(SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW), nil) != SQLITE_OK {
		if db != nil do sqlite3_close_v2(db)
		return dues, true
	}
	defer sqlite3_close_v2(db)
	sqlite3_busy_timeout(db, 250)
	sqlite3_exec(db, "PRAGMA synchronous=FULL", nil, nil, nil)
	if sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) != SQLITE_OK do return dues, true
	committed := false
	defer if !committed do sqlite3_exec(db, "ROLLBACK", nil, nil, nil)

	sel, upd: Sqlite3_Stmt
	if sqlite3_prepare_v2(db, "SELECT record FROM schedules_v1 WHERE id=?1", -1, &sel, nil) != SQLITE_OK do return dues, true
	defer sqlite3_finalize(sel)
	if sqlite3_prepare_v2(db, "UPDATE schedules_v1 SET record=?1 WHERE id=?2", -1, &upd, nil) != SQLITE_OK do return dues, true
	defer sqlite3_finalize(upd)

	for id in ids {
		sqlite3_reset(sel)
		sqlite3_bind_text(sel, 1, raw_data(id), c.int(len(id)), SQLITE_TRANSIENT)
		if sqlite3_step(sel) != SQLITE_ROW do continue // deleted there meanwhile
		p := sqlite3_column_text(sel, 0)
		n := sqlite3_column_bytes(sel, 0)
		if p == nil || n <= 0 do continue
		raw := strings.clone(string(p[:n]), context.temp_allocator)
		s, sok := d1_sched_from_json(raw, context.temp_allocator)
		if !sok do continue
		last: i64
		for &r in s.runs do if r.outcome != "manual" do last = max(last, i64(r.due_ms / 1000))
		if s.next_due_ms > 0 do last = max(last, i64(s.next_due_ms / 1000) - 1)
		if !s.enabled {
			if s.taken_ms > 0 do dues[strings.clone(id, context.temp_allocator)] = last
			continue
		}
		v, perr := json.parse_string(raw, allocator = context.temp_allocator)
		if perr != .None do continue
		o, is_o := v.(json.Object)
		if !is_o do continue
		o["enabled"] = json.Boolean(false)
		delete_key(&o, "nextDue")
		o["revision"] = json.Float(json.Float(d1_num(o, "revision")) + 1)
		o[D1_TAKEN_KEY] = json.Float(f64(now) * 1000)
		sb := strings.builder_make(context.temp_allocator)
		d1_json_write_value(&sb, o)
		out := strings.to_string(sb)
		sqlite3_reset(upd)
		sqlite3_bind_text(upd, 1, raw_data(out), c.int(len(out)), SQLITE_TRANSIENT)
		sqlite3_bind_text(upd, 2, raw_data(id), c.int(len(id)), SQLITE_TRANSIENT)
		if sqlite3_step(upd) != SQLITE_DONE do return dues, true
		dues[strings.clone(id, context.temp_allocator)] = last
	}
	if sqlite3_exec(db, "COMMIT", nil, nil, nil) != SQLITE_OK do return make(map[string]i64, allocator = context.temp_allocator), true
	committed = true
	return dues, false
}

// ── Deleted imports (schedules_daemon.odin journals them as {"k":"x"}) ──────

sched_d1_gone :: proc(e: ^Sched_Engine, id: string) -> bool {
	for g in e.d1_gone do if g == id do return true
	return false
}

sched_d1_gone_add :: proc(e: ^Sched_Engine, id: string) {
	if !strings.has_prefix(id, "diri1-") || sched_d1_gone(e, id) do return
	append(&e.d1_gone, strings.clone(id))
}

// A deleted Diri 1.0 import stays deleted: no launch import or takeover brings it back.
sched_d1_gone_record :: proc(e: ^Sched_Engine, id: string) {
	if !strings.has_prefix(id, "diri1-") || sched_d1_gone(e, id) do return
	sched_d1_gone_add(e, id)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"k":"x","id":`)
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	sched_append(e, strings.to_string(sb))
}

sched_d1_gone_write :: proc(e: ^Sched_Engine, sb: ^strings.Builder) {
	for g in e.d1_gone {
		strings.write_string(sb, `{"k":"x","id":`)
		json_write_str(sb, g)
		strings.write_string(sb, "}\n")
	}
}
