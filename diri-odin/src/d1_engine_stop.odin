package diri

// Diri 1.0's Engine after 1.0 itself is gone.
//
// 1.0's app starts an Engine that keeps running headless for as long as a session runs or a
// schedule is on, which can be weeks. While it runs, Odin can't have the schedules, and both would
// look after the same terminals. So when 1.0's app isn't running (and stays gone for
// D1_STOP_GRACE_S, which covers 1.0 restarting itself), Odin's daemon asks the Engine to exit with
// `daemon.shutdown`. That is how 1.0 upgrades its own Engine: it saves its state and exits, and
// does not touch the holders, so every agent keeps running in the terminal it has.
//
// What the Engine did for running sessions and who does it now:
//   schedules           Odin, through the takeover that runs when the Engine's exit is seen
//   paused agents       resumed here (d1h_resume_paused): nobody else would
//   folder triggers     Odin has none: with one switched on in 1.0, the Engine is left alone
//   hooks of running agents (`dirijor hook`)  find no socket, print {} and exit 0 in a few ms;
//                       nothing in 1.0's bundle but its app ever starts an Engine
//
// When the Engine is already gone (1.0 quit with no session, or macOS ended it) none of this runs:
// the takeover's own check sees no Engine and takes the schedules at once. An Engine that stays
// until its idle exit is watched the same way, whoever ends it.
//
// The Engine is never stopped while 1.0's app runs, within D1_STOP_QUIET_MS of a schedule's time,
// or while a run it just claimed has no session yet (that run would be lost).

import "core:fmt"
import "../sysport/posix"

D1_STOP_GRACE_S  :: 10
D1_STOP_QUIET_MS :: 15_000
D1_STOP_TRIES    :: 5

// A schedule that is on in 1.0 and can't run in Odin keeps 1.0's Engine.
d1_engine_needed :: proc(list: []D1_Sched, hosts: []D1_Host) -> bool {
	for &s in list {
		if !s.enabled do continue
		if _, ok, _ := d1_import_line(&s, hosts, context.temp_allocator); !ok do return true
	}
	return false
}

// Nothing of a schedule is in flight at `now_ms`.
d1_stop_quiet :: proc(list: []D1_Sched, now_ms: f64) -> bool {
	for &s in list {
		if s.enabled && s.next_due_ms > 0 && s.next_due_ms < now_ms + D1_STOP_QUIET_MS do return false
		for &r in s.runs do if r.fired_ms > now_ms - D1_STOP_QUIET_MS && r.outcome != "missed" do return false
	}
	return true
}

// Called whenever 1.0's Engine was seen running (d1_takeover_check). Returns the seconds after
// which to look again, 0 = only on an event.
d1_stop_consider :: proc(d: ^Daemon) -> int {
	t := &d.d1
	if !t.stop do return 0
	now := sched_now(&d.schedules)
	if app := d1h_app_pid(t.dir); app > 0 {
		t.stop_at, t.stop_tries = 0, 0
		if app == t.app_pid do return 0
		// Something called diri talks to the Engine. Odin's own app does for a moment now and then:
		// look twice before waiting for it to exit.
		if t.app_seen != app {
			t.app_seen = app
			return 3
		}
		if g_d1_app_override == 0 && d1_watch_pid(t, app) do t.app_pid = app
		d1h_poke()
		return 0
	}
	t.app_pid, t.app_seen = 0, 0
	if t.stop_at == 0 {
		t.stop_at = now + i64(t.test_grace > 0 ? t.test_grace : D1_STOP_GRACE_S)
		return int(t.stop_at - now)
	}
	if now < t.stop_at do return int(t.stop_at - now)
	list := d1_sched_read_db(fmt.tprintf("%s/%s", t.dir, D1_SCHED_DB), context.temp_allocator)
	if t.missing do return D1_RETRY_S // brought over later, then it can go
	if d1_engine_needed(list[:], d1_read_hosts(t.dir, context.temp_allocator)) do return 0 // its database is watched
	if !d1_stop_quiet(list[:], f64(now) * 1000) do return 10
	if t.stop_tries >= D1_STOP_TRIES do return 0
	t.stop_tries += 1
	fd := diri_uds_connect(fmt.ctprintf("%s/daemon.sock", t.dir))
	if fd < 0 do return 5
	req := "{\"id\":1,\"method\":\"daemon.shutdown\"}\n"
	if diri_fd_write_all(fd, raw_data(req), i32(len(req))) == 0 {
		pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
		_ = posix.poll(&pfd, 1, 500) // it answers, then exits 200 ms later: its exit is watched
	}
	diri_fd_close(fd)
	return 10
}

// 1.0's Engine isn't running.
d1_stop_gone :: proc(t: ^D1_Takeover) {
	t.stop_at, t.stop_tries, t.app_seen, t.app_pid = 0, 0, 0, 0
	if t.stop && !t.woke {
		t.woke = true
		_ = d1h_resume_paused(t.dir)
		d1h_poke()
	}
}
