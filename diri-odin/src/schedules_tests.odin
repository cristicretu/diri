package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

// ── Helpers ─────────────────────────────────────────────────────────────────

@(private = "file")
tz_offset :: proc(t: i64, user: rawptr) -> i64 {
	reg := (^datetime.TZ_Region)(user)
	// +1 s: the library picks the earlier record at the exact instant of a transition.
	dt, ok := time.time_to_datetime(time.unix(t + 1, 0))
	if !ok do return 0
	loc, ok2 := timezone.datetime_to_tz(dt, reg)
	if !ok2 do return 0
	lsec := sched_days_from_civil(i64(loc.year), i64(loc.month), i64(loc.day)) * 86400 + i64(loc.hour) * 3600 + i64(loc.minute) * 60 + i64(loc.second)
	return lsec - (t + 1)
}

@(private = "file")
utc_zone :: proc(t: i64, _: rawptr) -> i64 {return 0}

@(private = "file")
UTC :: Sched_Zone{offset = utc_zone}

@(private = "file")
load_zone :: proc(t: ^testing.T, name: string) -> (Sched_Zone, ^datetime.TZ_Region) {
	reg, ok := timezone.region_load(name)
	testing.expectf(t, ok, "tz %s loads", name)
	return Sched_Zone{offset = tz_offset, user = reg}, reg
}

// Unix seconds of a UTC civil time.
@(private = "file")
utc :: proc(y, mo, d, h, mi: i64) -> i64 {
	return sched_days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60
}

@(private = "file")
local_hm :: proc(z: Sched_Zone, t: i64) -> string {
	l := sched_local(z, t)
	return fmt.tprintf("%04d-%02d-%02d %s %02d:%02d", l.year, l.month, l.mday, SCHED_DAY_SHORT[l.wday], l.hour, l.minute)
}

@(private = "file")
scratch_dir :: proc(name: string) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-sched-test-%s-%d", strings.trim_right(base, "/"), name, time.now()._nsec)
	os.make_directory_all(dir)
	return dir
}

// ── Calendar and labels ─────────────────────────────────────────────────────

@(test)
test_sched_civil_roundtrip :: proc(t: ^testing.T) {
	for day in i64(-800_000) ..< 800_000 {
		if day % 997 != 0 do continue
		y, m, d := sched_civil_from_days(day)
		testing.expect_value(t, sched_days_from_civil(y, m, d), day)
	}
	testing.expect_value(t, sched_days_from_civil(1970, 1, 1), 0)
	testing.expect_value(t, sched_weekday(0), 4) // Thursday
	testing.expect_value(t, sched_weekday(sched_days_from_civil(2026, 12, 8)), 2) // Tuesday
}

@(test)
test_sched_labels :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, sched_rule_label(Sched_Rule{kind = .Weekly, days = SCHED_WEEKDAYS, minute = 540}, UTC), "Every weekday at 9:00")
	testing.expect_value(t, sched_rule_label(Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 18 * 60 + 30}, UTC), "Every day at 18:30")
	testing.expect_value(t, sched_rule_label(Sched_Rule{kind = .Weekly, days = 0b0000010, minute = 600}, UTC), "Every Monday at 10:00")
	testing.expect_value(t, sched_rule_label(Sched_Rule{kind = .Weekly, days = 0b0101010, minute = 540}, UTC), "Every Mon, Wed and Fri at 9:00")
	testing.expect_value(t, sched_rule_label(Sched_Rule{kind = .Interval, every_min = 60}, UTC), "Every hour")
	testing.expect_value(t, sched_rule_label(Sched_Rule{kind = .Interval, every_min = 60, phase_min = 15}, UTC), "Every hour at :15")
	testing.expect_value(t, sched_rule_label(Sched_Rule{kind = .Interval, every_min = 30}, UTC), "Every 30 minutes")
	testing.expect_value(t, sched_rule_label(Sched_Rule{kind = .Interval, every_min = 120}, UTC), "Every 2 hours")
	testing.expect_value(t, sched_rule_label(Sched_Rule{kind = .Once, at = utc(2026, 12, 9, 9, 0)}, UTC), "Once, Wed Dec 9 at 9:00")

	now := utc(2026, 12, 8, 14, 0) // Tuesday
	b: [48]u8
	testing.expect_value(t, sched_when_label(b[:], utc(2026, 12, 9, 9, 0), now, UTC), "tomorrow 9:00")
	testing.expect_value(t, sched_when_label(b[:], utc(2026, 12, 8, 18, 30), now, UTC), "today 18:30")
	testing.expect_value(t, sched_when_label(b[:], utc(2026, 12, 8, 14, 12), now, UTC), "in 12 min")
	testing.expect_value(t, sched_when_label(b[:], utc(2026, 12, 14, 9, 0), now, UTC), "Mon 9:00")
	testing.expect_value(t, sched_when_label(b[:], utc(2026, 12, 24, 9, 0), now, UTC), "Dec 24 9:00")
	testing.expect_value(t, sched_when_label(b[:], 0, now, UTC), "")
}

// ── Parsing ─────────────────────────────────────────────────────────────────

@(test)
test_sched_parse_phrases :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	now := utc(2026, 12, 8, 14, 0) // Tuesday 14:00

	Case :: struct {
		text:  string,
		label: string, // "" = no schedule offered
		task:  string,
	}
	cases := [?]Case{
		{"every weekday at 9, check CI and fix flakes", "Every weekday at 9:00", "check CI and fix flakes"},
		{"Every weekday at 9am: check CI", "Every weekday at 9:00", "check CI"},
		{"every weekday at 9 check CI", "Every weekday at 9:00", "check CI"},
		{"check CI and fix flakes every weekday at 9", "Every weekday at 9:00", "check CI and fix flakes"},
		{"daily at 18:30, summarise open PRs", "Every day at 18:30", "summarise open PRs"},
		{"every morning, triage new issues", "Every day at 9:00", "triage new issues"},
		{"every evening: write the changelog", "Every day at 18:00", "write the changelog"},
		{"every monday at 10am, plan the week", "Every Monday at 10:00", "plan the week"},
		{"every mon, wed and fri at 8:30 - bump deps", "Every Mon, Wed and Fri at 8:30", "bump deps"},
		{"every hour, check the deploy", "Every hour", "check the deploy"},
		{"hourly: check the deploy", "Every hour", "check the deploy"},
		{"every 30 minutes, poll the queue", "Every 30 minutes", "poll the queue"},
		{"every 2 hours, run the e2e suite", "Every 2 hours", "run the e2e suite"},
		{"every hour at :15, rotate logs", "Every hour at :15", "rotate logs"},
		{"weekdays at 5pm, write a standup note", "Every weekday at 17:00", "write a standup note"},
		{"every weekday at 5, write a standup note", "Every weekday at 17:00", "write a standup note"},
		{"every weekday at 05:00, warm the cache", "Every weekday at 5:00", "warm the cache"},
		{"every weekend at 10, clean branches", "Every weekend day at 10:00", "clean branches"},
		{"at noon every day, eat", "Every day at 12:00", "eat"},
		{"tomorrow at 8, review the RFC", "Once, Wed Dec 9 at 8:00", "review the RFC"},
		{"review the RFC tomorrow morning", "Once, Wed Dec 9 at 9:00", "review the RFC"},
		{"today at 17:30, ship it", "Once, Tue Dec 8 at 17:30", "ship it"},
		{"on friday at 16:00, tag the release", "Once, Fri Dec 11 at 16:00", "tag the release"},
		{"on fridays at 16:00, tag the release", "Every Friday at 16:00", "tag the release"},
		{"in 20 minutes, check the build", "Once, Tue Dec 8 at 14:20", "check the build"},
		{"check the build in 2 hours", "Once, Tue Dec 8 at 16:00", "check the build"},
		// Normal messages stay messages.
		{"why does this fail every day?", "", ""},
		{"fix the bug at 9", "", ""},
		{"every time I run the tests they fail", "", ""},
		{"the daily build is broken", "", ""},
		{"every other day, water plants", "", ""},
		{"every minute, spam", "", ""},
		{"every 2 minutes, spam", "", ""},
		{"today at 9, too late", "", ""},
		{"hello", "", ""},
	}
	for c in cases {
		got := sched_detect(c.text, now, UTC, false)
		if len(c.label) == 0 {
			testing.expectf(t, !got.ok, "%q should stay a message, got %s", c.text, got.ok ? sched_rule_label(got.rule, UTC) : "")
			continue
		}
		testing.expectf(t, got.ok, "%q should be a schedule", c.text)
		if !got.ok do continue
		testing.expectf(t, sched_rule_label(got.rule, UTC) == c.label, "%q: label %q, want %q", c.text, sched_rule_label(got.rule, UTC), c.label)
		testing.expectf(t, got.task == c.task, "%q: task %q, want %q", c.text, got.task, c.task)
	}

	// "repeat this every morning" in a chat repeats the chat; outside a chat it's nothing.
	r := sched_detect("repeat this every morning", now, UTC, true)
	testing.expect(t, r.ok && r.repeat_this, "repeat this every morning repeats the chat")
	testing.expect_value(t, sched_rule_label(r.rule, UTC), "Every day at 9:00")
	testing.expect(t, !sched_detect("repeat this every morning", now, UTC, false).ok, "nothing to repeat on the home screen")
	b := sched_detect("every weekday at 9", now, UTC, true)
	testing.expect(t, b.ok && b.repeat_this, "a bare phrase in a chat repeats it")

	// Every rule kind, said in words.
	said := [?]struct {text: string, rule: Sched_Rule}{
		{"every weekday at 9:00", {kind = .Weekly, days = SCHED_WEEKDAYS, minute = 540}},
		{"every monday, wednesday and friday at 8:30", {kind = .Weekly, days = 0b0101010, minute = 510}},
		{"every weekend at 10:00", {kind = .Weekly, days = SCHED_WEEKEND, minute = 600}},
		{"every day at 0:00", {kind = .Weekly, days = SCHED_EVERY_DAY, minute = 0}},
		{"every hour", {kind = .Interval, every_min = 60}},
		{"every hour at :15", {kind = .Interval, every_min = 60, phase_min = 15}},
		{"every 45 minutes", {kind = .Interval, every_min = 45}},
		{"every 3 hours", {kind = .Interval, every_min = 180}},
		{"tomorrow at 8:00", {kind = .Once, at = utc(2026, 12, 9, 8, 0)}},
		{"on friday at 16:00", {kind = .Once, at = utc(2026, 12, 11, 16, 0)}},
	}
	for c in said {
		got := sched_detect(fmt.tprintf("%s, do it", c.text), now, UTC, false)
		testing.expectf(t, got.ok && got.rule == c.rule, "%q: %v, want %v", c.text, got.rule, c.rule)
	}

	// Long drafts (>512 B window fast path & >8000 B bail-out) keep exact parity.
	filler := strings.repeat("review the invoice ledger rounding logic carefully; ", 20, context.temp_allocator) // >1000 B
	long_lead := fmt.tprintf("every weekday at 9:00, %s", filler)
	got_ll := sched_detect(long_lead, now, UTC, false)
	testing.expect(t, got_ll.ok, "long draft with leading schedule phrase should detect")
	testing.expect_value(t, sched_rule_label(got_ll.rule, UTC), "Every weekday at 9:00")
	testing.expect_value(t, got_ll.task, strings.trim_space(filler))

	long_tail := fmt.tprintf("%s every weekday at 9:00", strings.trim_space(filler))
	got_lt := sched_detect(long_tail, now, UTC, false)
	testing.expect(t, got_lt.ok, "long draft with trailing schedule phrase should detect")
	testing.expect_value(t, sched_rule_label(got_lt.rule, UTC), "Every weekday at 9:00")

	long_plain := strings.repeat("please look at the failing invoice tests; ", 30, context.temp_allocator)
	testing.expect(t, !sched_detect(long_plain, now, UTC, false).ok, "long plain draft stays a message")
	too_long := fmt.tprintf("every weekday at 9:00, %s", strings.repeat("abcdefghij", 900, context.temp_allocator))
	testing.expect(t, !sched_detect(too_long, now, UTC, false).ok, ">8000 B draft stays a message")
}

@(test)
test_sched_cron :: proc(t: ^testing.T) {
	r, ok := sched_rule_from_cron("0 9 * * 1-5")
	testing.expect(t, ok && r == Sched_Rule{kind = .Weekly, days = SCHED_WEEKDAYS, minute = 540}, "weekdays 9:00")
	r, ok = sched_rule_from_cron("30 18 * * *")
	testing.expect(t, ok && r.days == SCHED_EVERY_DAY && r.minute == 18 * 60 + 30, "daily 18:30")
	r, ok = sched_rule_from_cron("0 10 * * 0,6")
	testing.expect(t, ok && r.days == SCHED_WEEKEND, "weekends")
	r, ok = sched_rule_from_cron("*/15 * * * *")
	testing.expect(t, ok && r.kind == .Interval && r.every_min == 15, "every 15 minutes")
	r, ok = sched_rule_from_cron("5 * * * *")
	testing.expect(t, ok && r.every_min == 60 && r.phase_min == 5, "hourly at :05")
	_, ok = sched_rule_from_cron("0 9 1 * *")
	testing.expect(t, !ok, "monthly is not supported")
	_, ok = sched_rule_from_cron("*/1 * * * *")
	testing.expect(t, !ok, "every minute is refused")
}

// ── Next run across DST and zones ───────────────────────────────────────────

@(test)
test_sched_next_run_dst_and_zones :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ny, nyr := load_zone(t, "America/New_York")
	defer timezone.region_destroy(nyr)
	buc, bucr := load_zone(t, "Europe/Bucharest")
	defer timezone.region_destroy(bucr)
	kol, kolr := load_zone(t, "Asia/Kolkata")
	defer timezone.region_destroy(kolr)

	daily9 := Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 540}
	// New York, spring forward Sun 2026-03-08 02:00 -> 03:00. 9:00 stays 9:00 local on both sides.
	n := sched_next_after(daily9, utc(2026, 3, 7, 15, 0), ny) // Sat 10:00 EST
	testing.expect_value(t, local_hm(ny, n), "2026-03-08 Sun 09:00")
	testing.expect_value(t, n, utc(2026, 3, 8, 13, 0)) // EDT = UTC-4
	n2 := sched_next_after(daily9, utc(2026, 3, 6, 15, 0), ny)
	testing.expect_value(t, n2, utc(2026, 3, 7, 14, 0)) // EST = UTC-5
	// 02:30 doesn't exist on 2026-03-08: it runs right after the jump, 03:30 EDT.
	r230 := Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 150}
	g := sched_next_after(r230, utc(2026, 3, 8, 5, 0), ny) // Sun 00:00 EST
	testing.expect_value(t, local_hm(ny, g), "2026-03-08 Sun 03:30")
	// Fall back Sun 2026-11-01 02:00 -> 01:00: 01:30 happens twice and runs once, at the first.
	r130 := Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 90}
	f1 := sched_next_after(r130, utc(2026, 11, 1, 4, 0), ny) // 00:00 EDT
	testing.expect_value(t, f1, utc(2026, 11, 1, 5, 30)) // 01:30 EDT
	f2 := sched_next_after(r130, f1, ny)
	testing.expect_value(t, local_hm(ny, f2), "2026-11-02 Mon 01:30")

	// Bucharest, spring forward Sun 2026-03-29 03:00 -> 04:00.
	daily8 := Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 480}
	b1 := sched_next_after(daily8, utc(2026, 3, 28, 10, 0), buc)
	testing.expect_value(t, b1, utc(2026, 3, 29, 5, 0)) // 08:00 EEST = UTC+3
	testing.expect_value(t, sched_next_after(daily8, b1, buc), utc(2026, 3, 30, 5, 0))
	b0 := sched_next_after(daily8, utc(2026, 3, 27, 10, 0), buc)
	testing.expect_value(t, b0, utc(2026, 3, 28, 6, 0)) // 08:00 EET = UTC+2

	// Weekdays skip the weekend in local time, not UTC.
	wk := Sched_Rule{kind = .Weekly, days = SCHED_WEEKDAYS, minute = 540}
	fri := sched_next_after(wk, utc(2026, 12, 11, 15, 0), buc) // Fri 17:00 local
	testing.expect_value(t, local_hm(buc, fri), "2026-12-14 Mon 09:00")

	// Every hour sits on the local hour, also in a half-hour zone and across a DST change.
	hourly := Sched_Rule{kind = .Interval, every_min = 60}
	k := sched_next_after(hourly, utc(2026, 6, 1, 10, 10), kol) // 15:40 IST
	testing.expect_value(t, local_hm(kol, k), "2026-06-01 Mon 16:00")
	h := sched_next_after(hourly, utc(2026, 3, 8, 6, 30), ny) // 01:30 EST, next is 03:00 EDT
	testing.expect_value(t, h, utc(2026, 3, 8, 7, 0))
	testing.expect_value(t, local_hm(ny, h), "2026-03-08 Sun 03:00")
	q := sched_next_after(Sched_Rule{kind = .Interval, every_min = 60, phase_min = 15}, utc(2026, 6, 1, 10, 10), UTC)
	testing.expect_value(t, q, utc(2026, 6, 1, 10, 15))

	// Once: only in the future.
	once := Sched_Rule{kind = .Once, at = utc(2026, 12, 9, 8, 0)}
	testing.expect_value(t, sched_next_after(once, utc(2026, 12, 8, 8, 0), UTC), once.at)
	testing.expect_value(t, sched_next_after(once, once.at, UTC), 0)
}

// ── Daemon: firing, catch-up, skip, persistence ─────────────────────────────

@(private = "file", thread_local)
g_test_launches: int

@(private = "file")
test_launch :: proc(d: ^Daemon, tidx: int, s: ^Schedule) {
	g_test_launches += 1
	th := &d.state.threads[tidx]
	th.running = true
	append(&th.messages, Store_Message{from_user = true, text = strings.clone(s.prompt)})
}

@(private = "file")
test_daemon :: proc(dir: string, now: i64) -> ^Daemon {
	d := new(Daemon)
	d.listen_fd = -1
	store_state_init(&d.state)
	d.state_path = fmt.aprintf("%s/state.json", dir)
	d.schedules.now_override = now
	d.schedules.zone = UTC
	sched_engine_init(&d.schedules, fmt.tprintf("%s/journal", dir), "")
	d.schedules.launch_hook = test_launch
	d.schedules.no_fsync = true
	return d
}

@(private = "file")
test_daemon_free :: proc(d: ^Daemon) {
	sched_engine_destroy(&d.schedules)
	store_state_destroy(&d.state)
	delete(d.state_path)
	delete(d.clients)
	free(d)
}

@(private = "file")
op :: proc(d: ^Daemon, line: string) -> json.Object {
	v, err := json.parse_string(line, allocator = context.temp_allocator)
	if err != .None do return nil
	o, _ := v.(json.Object)
	reply := sched_handle_op(d, json_obj_str(o, "op", ""), o)
	rv, _ := json.parse_string(reply, allocator = context.temp_allocator)
	ro, _ := rv.(json.Object)
	return ro
}

@(private = "file")
finish_thread :: proc(d: ^Daemon, tid, reply, err: string) {
	ti := store_find_thread(&d.state, tid)
	if ti < 0 do return
	th := &d.state.threads[ti]
	th.running = false
	append(&th.messages, Store_Message{text = strings.clone(reply)})
	if len(err) > 0 do th.last_error = strings.clone(err)
}

@(test)
test_sched_daemon_fires_with_app_closed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("fire")
	defer os.remove_all(dir)
	t0 := utc(2026, 12, 8, 8, 0) // Tuesday
	d := test_daemon(dir, t0)
	defer test_daemon_free(d)
	g_test_launches = 0

	// No app is connected: the daemon alone owns and fires the schedule.
	testing.expect_value(t, len(d.clients), 0)
	rep := op(d, `{"op":"sched_upsert","when":"every weekday at 9","prompt":"Check CI and fix flakes","cwd":"/tmp/proj","model_id":"claude-opus-4-5"}`)
	testing.expect(t, json_obj_bool(rep, "ok", false), "created")
	testing.expect_value(t, json_obj_str(rep, "label", ""), "Every weekday at 9:00")
	testing.expect_value(t, json_obj_str(rep, "next", ""), "today 9:00")
	s := &d.schedules.list[0]
	testing.expect_value(t, s.next_due, utc(2026, 12, 8, 9, 0))

	sched_tick(d) // 8:00: nothing yet
	testing.expect_value(t, len(d.state.threads), 0)
	d.schedules.now_override = utc(2026, 12, 8, 9, 0)
	sched_tick(d)
	testing.expect_value(t, len(d.state.threads), 1)
	th := &d.state.threads[0]
	testing.expect_value(t, th.title, "Check CI and fix flakes")
	testing.expect_value(t, th.cwd, "/tmp/proj")
	testing.expect_value(t, sched_thread_schedule_id(th), s.id)
	testing.expect_value(t, th.messages[0].text, "Check CI and fix flakes")
	testing.expect_value(t, len(s.runs), 1)
	testing.expect_value(t, s.runs[0].state, Sched_Run_State.Running)
	testing.expect_value(t, s.runs[0].why, Sched_Why.On_Time)
	testing.expect_value(t, s.next_due, utc(2026, 12, 9, 9, 0))

	// The agent finishes: the run records its result line, unread.
	finish_thread(d, s.runs[0].tid, "All green. Fixed one flaky test in auth.spec.ts.\n\nDetails...", "")
	d.schedules.now_override += 60
	sched_tick(d)
	testing.expect_value(t, s.runs[0].state, Sched_Run_State.Done)
	testing.expect_value(t, s.runs[0].result, "All green. Fixed one flaky test in auth.spec.ts.")
	testing.expect(t, !s.runs[0].seen, "waits to be opened")
	_ = op(d, fmt.tprintf(`{{"op":"sched_seen","id":"%s","rid":"%s"}}`, s.id, s.runs[0].rid))
	testing.expect(t, s.runs[0].seen, "opened")

	// A failure is a failed run with the error.
	d.schedules.now_override = utc(2026, 12, 9, 9, 0)
	sched_tick(d)
	testing.expect_value(t, len(s.runs), 2)
	finish_thread(d, s.runs[1].tid, "", "Claude exited with code 1")
	d.schedules.now_override += 5
	sched_tick(d)
	testing.expect_value(t, s.runs[1].state, Sched_Run_State.Failed)
	testing.expect_value(t, s.runs[1].err, "Claude exited with code 1")
	testing.expect_value(t, g_test_launches, 2)
}

@(test)
test_sched_catch_up_once_after_sleep :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("catchup")
	defer os.remove_all(dir)
	d := test_daemon(dir, utc(2026, 12, 8, 8, 0))
	defer test_daemon_free(d)
	g_test_launches = 0
	_ = op(d, `{"op":"sched_upsert","when":"every 30 minutes","prompt":"poll"}`)
	s := &d.schedules.list[0]
	testing.expect_value(t, s.next_due, utc(2026, 12, 8, 8, 30))

	// Asleep from 8:10 to 11:05: six half-hours went by, one run fires, late, and says why.
	d.schedules.sleep_from = utc(2026, 12, 8, 8, 10)
	d.schedules.sleep_to = utc(2026, 12, 8, 11, 5)
	d.schedules.now_override = utc(2026, 12, 8, 11, 5)
	sched_tick(d)
	testing.expect_value(t, g_test_launches, 1)
	testing.expect_value(t, len(s.runs), 1)
	testing.expect_value(t, s.runs[0].due, utc(2026, 12, 8, 11, 0))
	testing.expect_value(t, s.runs[0].missed, 5)
	testing.expect_value(t, s.runs[0].why, Sched_Why.Asleep)
	testing.expect_value(t, s.next_due, utc(2026, 12, 8, 11, 30))
}

@(test)
test_sched_catch_up_reasons_and_window :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("reasons")
	defer os.remove_all(dir)
	d := test_daemon(dir, utc(2026, 12, 7, 20, 0)) // Monday evening
	defer test_daemon_free(d)
	g_test_launches = 0
	_ = op(d, `{"op":"sched_upsert","when":"every day at 9","prompt":"standup"}`)
	_ = op(d, `{"op":"sched_upsert","when":"every day at 7","prompt":"early"}`)
	a := &d.schedules.list[0]
	b := &d.schedules.list[1]

	// Asleep all night, woken at 9:40: the 9:00 run fires once, late because the Mac was asleep.
	// The 7:00 run is 2h40 late: still inside the 12 h catch-up window.
	d.schedules.sleep_from = utc(2026, 12, 7, 23, 0)
	d.schedules.sleep_to = utc(2026, 12, 8, 9, 40)
	d.schedules.now_override = utc(2026, 12, 8, 9, 40)
	sched_tick(d)
	testing.expect_value(t, g_test_launches, 1) // one at a time
	d.schedules.now_override += 5
	sched_tick(d)
	testing.expect_value(t, g_test_launches, 1)
	d.schedules.now_override += 5
	sched_tick(d)
	testing.expect_value(t, len(a.runs), 1)
	testing.expect_value(t, a.runs[0].why, Sched_Why.Asleep)
	testing.expect_value(t, a.runs[0].state, Sched_Run_State.Running)
	testing.expect_value(t, b.runs[0].why, Sched_Why.Asleep)
	testing.expect_value(t, g_test_launches, 2)
	testing.expect_value(t, a.next_due, utc(2026, 12, 9, 9, 0))

	// Diri closed for three days: one "missed" record, no run, next run tomorrow.
	for &r in a.runs do finish_thread(d, r.tid, "ok", "")
	for &r in b.runs do finish_thread(d, r.tid, "ok", "")
	d.schedules.now_override = utc(2026, 12, 8, 9, 41)
	sched_tick(d)
	d.schedules.sleep_to = 0
	d.schedules.boot_at = utc(2026, 12, 11, 23, 0)
	d.schedules.now_override = utc(2026, 12, 11, 23, 0)
	sched_tick(d)
	testing.expect_value(t, len(a.runs), 2)
	testing.expect_value(t, a.runs[1].state, Sched_Run_State.Missed)
	testing.expect_value(t, a.runs[1].missed, 2)
	testing.expect_value(t, g_test_launches, 2)
	testing.expect_value(t, a.next_due, utc(2026, 12, 12, 9, 0))

	// Closed (not asleep) and back within the window: runs, says Diri wasn't running.
	d.schedules.boot_at = utc(2026, 12, 12, 10, 0)
	d.schedules.now_override = utc(2026, 12, 12, 10, 0)
	sched_tick(d)
	testing.expect_value(t, a.runs[2].why, Sched_Why.Closed)
	testing.expect_value(t, a.runs[2].state, Sched_Run_State.Running)
}

@(test)
test_sched_skip_if_running :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("skip")
	defer os.remove_all(dir)
	d := test_daemon(dir, utc(2026, 12, 8, 8, 0))
	defer test_daemon_free(d)
	g_test_launches = 0
	_ = op(d, `{"op":"sched_upsert","when":"every hour","prompt":"long job"}`)
	s := &d.schedules.list[0]
	d.schedules.now_override = utc(2026, 12, 8, 9, 0)
	sched_tick(d)
	testing.expect_value(t, g_test_launches, 1)
	// Still working at 10:00: that run is skipped, not stacked.
	d.schedules.now_override = utc(2026, 12, 8, 10, 0)
	sched_tick(d)
	testing.expect_value(t, g_test_launches, 1)
	testing.expect_value(t, len(s.runs), 2)
	testing.expect_value(t, s.runs[1].state, Sched_Run_State.Skipped)
	testing.expect_value(t, s.runs[0].state, Sched_Run_State.Running)
	// Run now is refused while it works, allowed after.
	rep := op(d, fmt.tprintf(`{{"op":"sched_run_now","id":"%s"}}`, s.id))
	testing.expect(t, !json_obj_bool(rep, "ok", true), "run now refused while working")
	finish_thread(d, s.runs[0].tid, "done", "")
	d.schedules.now_override = utc(2026, 12, 8, 10, 5)
	sched_tick(d)
	rep = op(d, fmt.tprintf(`{{"op":"sched_run_now","id":"%s"}}`, s.id))
	testing.expect(t, json_obj_bool(rep, "ok", false), "run now")
	testing.expect_value(t, s.runs[len(s.runs) - 1].why, Sched_Why.Manual)
	testing.expect_value(t, g_test_launches, 2)
	// A manual run doesn't move the schedule.
	testing.expect_value(t, s.next_due, utc(2026, 12, 8, 11, 0))

	// Paused: nothing fires; resuming doesn't catch up the paused time.
	_ = op(d, fmt.tprintf(`{{"op":"sched_set","id":"%s","paused":true}}`, s.id))
	finish_thread(d, s.runs[len(s.runs) - 1].tid, "done", "")
	d.schedules.now_override = utc(2026, 12, 8, 15, 0)
	sched_tick(d)
	testing.expect_value(t, g_test_launches, 2)
	_ = op(d, fmt.tprintf(`{{"op":"sched_set","id":"%s","paused":false}}`, s.id))
	testing.expect_value(t, s.next_due, utc(2026, 12, 8, 16, 0))
}

// A repeating schedule keeps one conversation, across a daemon restart too.
@(test)
test_sched_runs_share_one_conversation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("one-chat")
	defer os.remove_all(dir)
	d := test_daemon(dir, utc(2026, 12, 8, 8, 0))
	defer test_daemon_free(d)
	_ = op(d, `{"op":"sched_upsert","when":"every hour","prompt":"sweep","cwd":"/tmp/proj","model_id":"claude-opus-5-5"}`)
	s := &d.schedules.list[0]
	run_at :: proc(d: ^Daemon, h: i64) -> string {
		d.schedules.now_override = utc(2026, 12, 8, h, 0)
		sched_tick(d)
		s := &d.schedules.list[0]
		return s.runs[len(s.runs) - 1].tid
	}
	done :: proc(d: ^Daemon, tid: string) {
		finish_thread(d, tid, "fine", "")
		d.schedules.now_override += 60
		sched_tick(d)
	}
	first := strings.clone(run_at(d, 9), context.temp_allocator)
	done(d, first)
	// Another chat opens above it: the run still finds its own.
	inject_at(&d.state.threads, 0, Store_Thread{id = strings.clone("t-mine"), title = strings.clone("Mine")})
	testing.expect_value(t, run_at(d, 10), first)
	testing.expect_value(t, len(d.state.threads), 2)
	testing.expect_value(t, len(d.state.threads[0].messages), 0)
	done(d, first)

	// Opening the conversation reads both runs; a replayed journal agrees.
	_ = op(d, fmt.tprintf(`{{"op":"sched_seen","id":"%s","rid":"%s"}}`, s.id, s.runs[1].rid))
	testing.expect(t, s.runs[0].seen && s.runs[1].seen, "both read")

	// Settled: the next run brings it back.
	ti := store_find_thread(&d.state, first)
	d.state.threads[ti].archived = true
	testing.expect_value(t, run_at(d, 11), first)
	testing.expect(t, !d.state.threads[ti].archived, "back in the list")
	done(d, first)

	// You are talking to it when a run is due: the run waits, your turn goes on.
	d.state.threads[ti].running = true
	n := len(d.state.threads[ti].messages)
	testing.expect_value(t, run_at(d, 12), first)
	testing.expect_value(t, len(d.state.threads[ti].messages), n)
	testing.expect_value(t, len(d.state.threads[ti].queued), 1)
	testing.expect_value(t, s.runs[3].state, Sched_Run_State.Running)
	queued_message_destroy(&d.state.threads[ti].queued[0])
	clear(&d.state.threads[ti].queued)
	done(d, first)

	// Another folder is another conversation, and so is another agent. The old one is settled.
	_ = op(d, fmt.tprintf(`{{"op":"sched_upsert","id":"%s","cwd":"/tmp/other"}}`, s.id))
	second := strings.clone(run_at(d, 13), context.temp_allocator)
	testing.expect(t, second != first, "new folder, new conversation")
	testing.expect(t, d.state.threads[store_find_thread(&d.state, first)].archived, "the old one is settled")
	done(d, second)

	// Closed: a new one opens.
	ti = store_find_thread(&d.state, second)
	store_thread_destroy(&d.state.threads[ti])
	ordered_remove(&d.state.threads, ti)
	testing.expect(t, run_at(d, 14) != second, "closed, so a new conversation")
}

// Rows left from when every run opened its own chat fold into Settled, except ones you used.
@(test)
test_sched_old_run_rows_settle_once :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("settle")
	defer os.remove_all(dir)
	d := test_daemon(dir, utc(2026, 12, 8, 8, 0))
	defer test_daemon_free(d)
	_ = op(d, `{"op":"sched_upsert","when":"every hour","prompt":"sweep"}`)
	s := &d.schedules.list[0]
	for id in ([4]string{"t-old", "t-replied", "t-pinned", "t-last"}) {
		r := sched_new_run(&d.schedules, s, 1, 1, .Done, .On_Time, 0)
		r.tid = strings.clone(id)
		th := Store_Thread{id = strings.clone(id), model_id = strings.clone(s.model_id), pinned = id == "t-pinned"}
		append(&th.messages, Store_Message{from_user = true, text = strings.clone("sweep")})
		if id == "t-replied" do append(&th.messages, Store_Message{from_user = true, text = strings.clone("and the other one?")})
		append(&d.state.threads, th)
	}
	archived :: proc(d: ^Daemon, id: string) -> bool {return d.state.threads[store_find_thread(&d.state, id)].archived}
	for h in i64(9) ..< 12 {
		d.schedules.now_override = utc(2026, 12, 8, h, 0)
		sched_tick(d)
		testing.expect_value(t, s.runs[len(s.runs) - 1].tid, "t-last")
		testing.expect_value(t, archived(d, "t-old"), h == 9) // brought back by hand after the first run: it stays
		testing.expect(t, !archived(d, "t-replied") && !archived(d, "t-pinned") && !archived(d, "t-last"), "yours stay")
		d.state.threads[store_find_thread(&d.state, "t-old")].archived = false
		finish_thread(d, "t-last", "fine", "")
		d.schedules.now_override += 60
		sched_tick(d)
	}
}

@(test)
test_sched_persistence_and_replay :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("persist")
	defer os.remove_all(dir)
	t0 := utc(2026, 12, 8, 8, 0)
	id: string
	{
		d := test_daemon(dir, t0)
		defer test_daemon_free(d)
		_ = op(d, `{"op":"sched_upsert","when":"every weekday at 9","prompt":"Check CI","name":"CI check","host":"","wake_mac":true}`)
		_ = op(d, `{"op":"sched_upsert","when":"tomorrow at 8","prompt":"one-off"}`)
		_ = op(d, `{"op":"sched_upsert","when":"every hour","prompt":"gone soon"}`)
		id = strings.clone(d.schedules.list[0].id, context.temp_allocator)
		_ = op(d, fmt.tprintf(`{{"op":"sched_delete","id":"%s"}}`, d.schedules.list[2].id))
		d.schedules.now_override = utc(2026, 12, 8, 9, 0)
		sched_tick(d)
		finish_thread(d, d.schedules.list[0].runs[0].tid, "Two failures, both flaky.", "")
		d.schedules.now_override += 30
		sched_tick(d)
		// Edit: new prompt, same time keeps its history and position.
		_ = op(d, fmt.tprintf(`{{"op":"sched_upsert","id":"%s","prompt":"Check CI and fix flakes"}}`, id))
	}
	// A crash mid-write leaves a torn last line.
	path := fmt.tprintf("%s/journal/%s", dir, SCHED_FILE)
	if f, err := os.open(path, {.Write, .Append}); err == nil {
		os.write_string(f, `{"k":"s","id":"torn","na`)
		os.close(f)
	}
	{
		d := test_daemon(dir, utc(2026, 12, 8, 9, 2))
		defer test_daemon_free(d)
		e := &d.schedules
		testing.expect_value(t, len(e.list), 2)
		s := &e.list[sched_find(e, id)]
		testing.expect_value(t, s.name, "CI check")
		testing.expect_value(t, s.prompt, "Check CI and fix flakes")
		testing.expect(t, s.wake_mac, "wake kept")
		testing.expect_value(t, len(s.runs), 1)
		testing.expect_value(t, s.runs[0].state, Sched_Run_State.Done)
		testing.expect_value(t, s.runs[0].result, "Two failures, both flaky.")
		// The 9:00 run happened before the restart: the replayed daemon doesn't run it again.
		testing.expect_value(t, s.next_due, utc(2026, 12, 9, 9, 0))
		sched_tick(d)
		testing.expect_value(t, len(s.runs), 1)
		o := &e.list[1 - sched_find(e, id)]
		testing.expect_value(t, o.rule.kind, Sched_Kind.Once)
		testing.expect_value(t, o.next_due, utc(2026, 12, 9, 8, 0))

		// Compaction keeps the same state.
		testing.expect(t, sched_compact(e), "compacts")
	}
	{
		d := test_daemon(dir, utc(2026, 12, 9, 8, 0))
		defer test_daemon_free(d)
		e := &d.schedules
		testing.expect_value(t, len(e.list), 2)
		s := &e.list[sched_find(e, id)]
		testing.expect_value(t, len(s.runs), 1)
		testing.expect_value(t, s.runs[0].result, "Two failures, both flaky.")
		// The once schedule fires once and then has no next run.
		sched_tick(d)
		oi := 1 - sched_find(e, id)
		testing.expect_value(t, len(e.list[oi].runs), 1)
		testing.expect_value(t, e.list[oi].next_due, 0)
	}
}

// Moving a schedule to a one-time date, then restarting: the date still fires, once.
@(test)
test_sched_new_once_date_survives_restart :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for compact in ([]bool{false, true}) {
		dir := scratch_dir(compact ? "redate-c" : "redate")
		defer os.remove_all(dir)
		at := utc(2026, 12, 9, 8, 0)
		{
			d := test_daemon(dir, utc(2026, 12, 8, 8, 0))
			defer test_daemon_free(d)
			_ = op(d, `{"op":"sched_upsert","when":"every day at 9","prompt":"Check CI"}`)
			d.schedules.now_override = utc(2026, 12, 8, 9, 0)
			sched_tick(d)
			finish_thread(d, d.schedules.list[0].runs[0].tid, "All green.", "")
			d.schedules.now_override += 30
			sched_tick(d)
			_ = op(d, fmt.tprintf(`{{"op":"sched_upsert","id":"%s","when":"tomorrow at 8"}}`, d.schedules.list[0].id))
			testing.expect_value(t, d.schedules.list[0].next_due, at)
			if compact do testing.expect(t, sched_compact(&d.schedules), "compacts")
		}
		{
			d := test_daemon(dir, utc(2026, 12, 8, 12, 0))
			defer test_daemon_free(d)
			s := &d.schedules.list[0]
			testing.expect_value(t, s.next_due, at)
			d.schedules.now_override = at
			sched_tick(d)
			testing.expect_value(t, len(d.schedules.list[0].runs), 2)
			testing.expect_value(t, d.schedules.list[0].next_due, 0)
		}
		{ // and not again after the next restart
			d := test_daemon(dir, at + 60)
			defer test_daemon_free(d)
			testing.expect_value(t, d.schedules.list[0].next_due, 0)
		}
	}
}

@(test)
test_sched_daemon_ops_and_state_wire :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("wire")
	defer os.remove_all(dir)
	d := test_daemon(dir, utc(2026, 12, 8, 8, 0))
	defer test_daemon_free(d)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-caller"), cwd = strings.clone("/src/app"), model_id = strings.clone("gpt-5.5-codex"), host = strings.clone("forge"), group_idx = 2})
	// Through the daemon's client-line switch, as the app and MCP send it.
	daemon_handle_client_line(d, -1, `{"op":"sched_upsert","caller_session_id":"t-caller","cron":"0 9 * * 1-5","prompt":"Triage issues"}`)
	testing.expect_value(t, len(d.schedules.list), 1)
	s := &d.schedules.list[0]
	testing.expect_value(t, s.cwd, "/src/app")
	testing.expect_value(t, s.host, "forge")
	testing.expect_value(t, s.group_idx, 2)
	testing.expect_value(t, s.name, "Triage issues")

	wire := sched_build_state_json(&d.schedules, "sched_state", 20)
	v, err := json.parse_string(wire, allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	o := v.(json.Object)
	arr := o["schedules"].(json.Array)
	testing.expect_value(t, len(arr), 1)
	so := arr[0].(json.Object)
	testing.expect_value(t, json_obj_str(so, "label", ""), "Every weekday at 9:00")
	testing.expect_value(t, json_obj_i64(so, "next_due", 0), utc(2026, 12, 8, 9, 0))

	bad := op(d, `{"op":"sched_upsert","when":"whenever you like","prompt":"x"}`)
	testing.expect(t, !json_obj_bool(bad, "ok", true), "unreadable time refused")
	testing.expect(t, strings.contains(json_obj_str(bad, "error", ""), "every weekday at 9:00"), "error says what works")
	daemon_handle_client_line(d, -1, fmt.tprintf(`{{"op":"sched_delete","id":"%s"}}`, s.id))
	testing.expect_value(t, len(d.schedules.list), 0)
}

@(test)
test_sched_wake_merge_keeps_others :: proc(t: ^testing.T) {
	out: [dynamic]i64
	defer delete(out)
	existing := []i64{1000, 2000, 3000}
	ours := []i64{2000}
	wanted := []i64{4000, 1000}
	sched_wake_merge(existing, ours, wanted, &out)
	testing.expect_value(t, len(out), 3)
	testing.expect_value(t, out[0], 1000)
	testing.expect_value(t, out[1], 3000)
	testing.expect_value(t, out[2], 4000)
}

@(test)
test_sched_mcp_tools :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("mcp")
	defer os.remove_all(dir)
	d := test_daemon(dir, utc(2026, 12, 8, 8, 0))
	defer test_daemon_free(d)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-agent"), cwd = strings.clone("/src/app"), model_id = strings.clone(DEFAULT_MODEL_ID)})
	srv := Mcp_Server{caller_session_id = "t-agent", direct_daemon = d}

	args, _ := json.parse_string(`{"prompt":"Bump dependencies and open a PR","when":"every monday at 10","name":"Dependency bumps","wake_mac":true}`, allocator = context.temp_allocator)
	res, is_err := mcp_dispatch_tool(&srv, "schedule_agent", args.(json.Object), context.temp_allocator)
	testing.expectf(t, !is_err, "schedule_agent ok: %s", res)
	testing.expect(t, strings.contains(res, `"label":"Every Monday at 10:00"`), "label in words")
	testing.expect(t, strings.contains(res, `"next":"Mon 10:00"`), "next in words")
	testing.expect_value(t, len(d.schedules.list), 1)
	testing.expect_value(t, d.schedules.list[0].cwd, "/src/app")
	testing.expect(t, d.schedules.list[0].wake_mac, "wake flag")

	bad, _ := json.parse_string(`{"prompt":"x","when":"at some point"}`, allocator = context.temp_allocator)
	msg, bad_err := mcp_dispatch_tool(&srv, "diri_schedule_agent", bad.(json.Object), context.temp_allocator)
	testing.expect(t, bad_err && strings.contains(msg, "every weekday"), "unreadable time explains")

	empty, _ := json.parse_string(`{}`, allocator = context.temp_allocator)
	list, list_err := mcp_dispatch_tool(&srv, "list_schedules", empty.(json.Object), context.temp_allocator)
	testing.expect(t, !list_err && strings.contains(list, "Dependency bumps"), "listed")

	del, _ := json.parse_string(fmt.tprintf(`{{"schedule_id":"%s"}}`, d.schedules.list[0].id), allocator = context.temp_allocator)
	_, del_err := mcp_dispatch_tool(&srv, "delete_schedule", del.(json.Object), context.temp_allocator)
	testing.expect(t, !del_err, "deleted")
	testing.expect_value(t, len(d.schedules.list), 0)
}

// The Scheduled page's switch: the line it sends turns a schedule off and on, and that survives a
// daemon restart.
@(test)
test_sched_toggle_persists :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("toggle")
	defer os.remove_all(dir)
	id: string
	{
		d := test_daemon(dir, utc(2026, 12, 8, 8, 0))
		defer test_daemon_free(d)
		_ = op(d, `{"op":"sched_upsert","when":"every weekday at 9","prompt":"Check CI","name":"CI check"}`)
		s := &d.schedules.list[0]
		id = strings.clone(s.id, context.temp_allocator)
		c := Sched_C{id = s.id, paused = s.paused}
		kind, line := sched_toggle_plan(&c)
		testing.expect_value(t, kind, Sched_Toggle.Send)
		daemon_handle_client_line(d, -1, line)
		testing.expect(t, d.schedules.list[0].paused, "switched off")
	}
	{
		d := test_daemon(dir, utc(2026, 12, 8, 8, 30))
		defer test_daemon_free(d)
		s := &d.schedules.list[sched_find(&d.schedules, id)]
		testing.expect(t, s.paused, "still off after a restart")
		c := Sched_C{id = s.id, paused = s.paused}
		_, line := sched_toggle_plan(&c)
		daemon_handle_client_line(d, -1, line)
		testing.expect(t, !s.paused, "switched on")
		testing.expect_value(t, s.next_due, utc(2026, 12, 8, 9, 0))
	}
	{
		d := test_daemon(dir, utc(2026, 12, 8, 8, 40))
		defer test_daemon_free(d)
		s := &d.schedules.list[sched_find(&d.schedules, id)]
		testing.expect(t, !s.paused, "still on after a restart")
	}
	// A schedule Diri 1.0 still runs asks first instead of sending anything.
	c := Sched_C{id = "diri1-x", paused = true, note = D1_NOTE_RUNNING}
	kind, line := sched_toggle_plan(&c)
	testing.expect_value(t, kind, Sched_Toggle.Ask_D1)
	testing.expect_value(t, line, "")
	// Turning such a row off is an ordinary pause.
	c2 := Sched_C{id = "diri1-y", paused = true, note = "Paused"}
	kind2, _ := sched_toggle_plan(&c2)
	testing.expect_value(t, kind2, Sched_Toggle.Send)
}

// Half done and waiting for a usage limit to reset is not done.
@(test)
test_sched_run_paused_for_a_limit_is_not_done :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("limit")
	defer os.remove_all(dir)
	d := test_daemon(dir, utc(2026, 12, 8, 8, 0))
	defer test_daemon_free(d)
	_ = op(d, `{"op":"sched_upsert","when":"every day at 9","prompt":"standup"}`)
	s := &d.schedules.list[0]
	d.schedules.now_override = utc(2026, 12, 8, 9, 0)
	sched_tick(d)
	finish_thread(d, s.runs[0].tid, "Half way.", "")
	ti := store_find_thread(&d.state, s.runs[0].tid)
	d.state.threads[ti].limit.resume_at = utc(2026, 12, 8, 14, 1)
	d.schedules.now_override = utc(2026, 12, 8, 9, 5)
	sched_tick(d)
	testing.expect_value(t, s.runs[0].state, Sched_Run_State.Running)
	testing.expect_value(t, s.runs[0].result, "")

	d.state.threads[ti].limit.resume_at = 0
	append(&d.state.threads[ti].messages, Store_Message{text = strings.clone("Finished the rest.")})
	d.schedules.now_override = utc(2026, 12, 8, 14, 5)
	sched_tick(d)
	testing.expect_value(t, s.runs[0].state, Sched_Run_State.Done)
	testing.expect_value(t, s.runs[0].result, "Finished the rest.")
}

// The whole way from the clocks: a night asleep, then five schedules came due. Nothing starts in
// the first seconds, then one at a time, and each says the Mac was asleep.
@(test)
test_sched_waking_starts_them_one_at_a_time :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("wake")
	defer os.remove_all(dir)
	evening, morning := utc(2026, 12, 7, 23, 0), utc(2026, 12, 8, 9, 40)
	d := test_daemon(dir, evening)
	defer test_daemon_free(d)
	g_test_launches = 0
	for h in 4 ..< 9 do _ = op(d, fmt.tprintf(`{{"op":"sched_upsert","when":"every day at 0%d:00","prompt":"p%d"}`, h, h))
	daemon_sleep_tick(d, evening, 1000)
	sched_tick(d)

	daemon_sleep_tick(d, morning, 3000) // two seconds awake, ten hours and forty minutes later
	for s in 0 ..< i64(60) {
		d.schedules.now_override = morning + s
		sched_tick(d)
		if s < SCHED_LATE_GAP_S do testing.expect_value(t, g_test_launches, 0)
		testing.expect(t, g_test_launches <= int(s / SCHED_LATE_GAP_S), "one at a time")
	}
	testing.expect_value(t, g_test_launches, 5)
	for &s in d.schedules.list do testing.expect_value(t, s.runs[0].why, Sched_Why.Asleep)
}

// The clock was two hours ahead on waking and is put right while a late run still waits: nothing is
// held for two hours.
@(test)
test_sched_clock_set_back_holds_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("setback")
	defer os.remove_all(dir)
	evening, right := utc(2026, 12, 7, 23, 0), utc(2026, 12, 8, 9, 40)
	d := test_daemon(dir, evening)
	defer test_daemon_free(d)
	g_test_launches = 0
	_ = op(d, `{"op":"sched_upsert","when":"every day at 08:00","prompt":"late"}`)
	_ = op(d, `{"op":"sched_upsert","when":"every day at 09:41","prompt":"on time"}`)
	daemon_sleep_tick(d, evening, 1000)
	daemon_sleep_tick(d, right + 7200, 2000)
	d.schedules.now_override = right + 7200
	sched_tick(d)
	testing.expect_value(t, g_test_launches, 0)
	for s in 1 ..< i64(80) {
		daemon_sleep_tick(d, right + s, 2000 + s * 1000)
		d.schedules.now_override = right + s
		sched_tick(d)
	}
	testing.expect_value(t, g_test_launches, 2)
}

// Someone with many chats: the daemon sends all its state before it answers (schedules, events and
// setup cards share the reader, mcp_result_await).
@(private = "file")
Big_State :: struct {
	lfd:   i32,
	state: string,
	conns: int,
}

@(private = "file")
big_state_serve :: proc(f: ^Big_State) {
	for _ in 0 ..< f.conns {
		fd: i32 = -1
		for _ in 0 ..< 300 {
			if fd = diri_uds_accept(f.lfd); fd >= 0 do break
			time.sleep(10 * time.Millisecond)
		}
		if fd < 0 do return
		rx: [dynamic]u8
		_, _ = mcp_uds_read_line(fd, &rx, 2000, context.temp_allocator)
		delete(rx)
		// Each write is whole or the reader left; "mcp_result" inside a chat is not the answer.
		if daemon_send_line(fd, f.state) && daemon_send_line(fd, `{"ev":"x"}`) do _ = daemon_send_line(fd, `{"ev":"mcp_result","ok":true,"schedules":[],"items":[]}`)
		diri_fd_close(fd)
	}
}

@(test)
test_schedule_tools_answer_past_a_big_state :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	sock := fmt.tprintf("%s/diri-big-%d.sock", strings.trim_right(base, "/"), diri_getpid())
	os.remove(sock)
	f := new(Big_State)
	defer free(f)
	f.conns = 4
	f.state = strings.concatenate({`{"ev":"state","state":{"text":"`, strings.repeat(`\"ev\":\"mcp_result\" `, 400_000, context.temp_allocator), `"}}`}, context.temp_allocator) // 8 MB
	f.lfd = diri_uds_listen(strings.clone_to_cstring(sock, context.temp_allocator))
	defer { diri_fd_close(f.lfd); os.remove(sock) }
	if !testing.expect(t, f.lfd >= 0, "fake daemon listens") do return
	th := thread.create_and_start_with_poly_data(f, big_state_serve, init_context = runtime.default_context())
	defer { thread.join(th); thread.destroy(th) }
	srv := Mcp_Server{sock_path = sock, caller_session_id = "t-1"}
	args, _ := json.parse_string(`{"prompt":"hi","when":"in 5 minutes","integration":"linear","reason":"x","query":"linear"}`, allocator = context.temp_allocator)
	for name in ([]string{"diri_list_schedules", "diri_schedule_agent", "diri_list_routes", "diri_integrations_search"}) {
		res, bad := mcp_dispatch_tool(&srv, name, args.(json.Object), context.temp_allocator)
		testing.expectf(t, !bad && !strings.contains(res, "didn't answer"), "%s: %s", name, res)
	}
}

// ── Moving to another time zone ─────────────────────────────────────────────

@(private = "file")
moved_offset :: proc(t: i64, user: rawptr) -> i64 {return (^i64)(user)^}

// A daily 7:30 runs once a day after the Mac moves west (UTC+8 → UTC+7) and isn't late after it moves
// back east, also across a restart.
@(test)
test_sched_daily_runs_once_after_a_zone_move :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("zone-move")
	defer os.remove_all(dir)
	H :: i64(3600)
	off := 8 * H
	zone := Sched_Zone{offset = moved_offset, user = &off}
	local :: proc(day, h, m, off: i64) -> i64 {return utc(2026, 12, day, h, m) - off}
	g_test_launches = 0
	{
		d := test_daemon(dir, local(7, 6, 0, off)) // Monday 6:00 in UTC+8
		defer test_daemon_free(d)
		e := &d.schedules
		e.zone = zone
		_ = op(d, `{"op":"sched_upsert","when":"every day at 7:30","prompt":"Morning digest"}`)
		s := &e.list[0]
		testing.expect_value(t, s.next_due, local(7, 7, 30, off))
		e.now_override = local(7, 7, 30, off)
		sched_tick(d)
		testing.expect_value(t, g_test_launches, 1)

		// West, one hour: Monday's 7:30 was 6:30 here. Monday doesn't run again at 7:30 here.
		off = 7 * H
		e.now_override = local(7, 7, 0, off)
		sched_recompute(e) // e.g. on waking
		testing.expect_value(t, s.next_due, local(8, 7, 30, off))
		e.now_override = local(7, 7, 30, off)
		sched_tick(d)
		testing.expect_value(t, g_test_launches, 1)
	}
	{
		// A restart in the new zone knows the same.
		d := test_daemon(dir, local(7, 9, 0, off))
		defer test_daemon_free(d)
		e := &d.schedules
		e.zone = zone
		sched_recompute(e)
		s := &e.list[0]
		testing.expect_value(t, s.next_due, local(8, 7, 30, off))

		// Tuesday 7:30 here runs.
		e.now_override = local(8, 7, 30, off)
		sched_tick(d)
		testing.expect_value(t, g_test_launches, 2)
		testing.expect_value(t, s.next_due, local(9, 7, 30, off))
		finish_thread(d, s.runs[len(s.runs) - 1].tid, "Done.", "")

		// Back east, asleep on the way: the time set for 7:30 in UTC+7 is 8:30 in UTC+8. Waking works
		// it out again: Wednesday runs at 7:30, not late.
		daemon_sleep_tick(d, local(9, 0, 0, off), 1000)
		off = 8 * H
		e.now_override = local(9, 7, 0, off)
		daemon_sleep_tick(d, e.now_override, 2000)
		testing.expect_value(t, s.next_due, local(9, 7, 30, off))
		e.now_override = local(9, 7, 30, off)
		sched_tick(d)
		testing.expect_value(t, g_test_launches, 3)
		testing.expect_value(t, s.runs[len(s.runs) - 1].due, local(9, 7, 30, off))
		finish_thread(d, s.runs[len(s.runs) - 1].tid, "Done.", "")

		// West again, the same way: the Thursday 7:30 set in UTC+8 comes due at 6:30 here and waits.
		off = 7 * H
		e.now_override = local(10, 6, 30, off)
		sched_tick(d)
		testing.expect_value(t, g_test_launches, 3)
		testing.expect_value(t, s.next_due, local(10, 7, 30, off))
		e.now_override = local(10, 7, 30, off)
		sched_tick(d)
		testing.expect_value(t, g_test_launches, 4)
	}
}

// Intervals keep real time between runs across a zone move.
@(test)
test_sched_interval_ignores_a_zone_move :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := scratch_dir("zone-interval")
	defer os.remove_all(dir)
	off := i64(8 * 3600)
	d := test_daemon(dir, utc(2026, 12, 7, 0, 10))
	defer test_daemon_free(d)
	e := &d.schedules
	e.zone = Sched_Zone{offset = moved_offset, user = &off}
	_ = op(d, `{"op":"sched_upsert","when":"every 30 minutes","prompt":"poll"}`)
	s := &e.list[0]
	e.now_override = utc(2026, 12, 7, 0, 30)
	sched_tick(d)
	off = 7 * 3600
	sched_recompute(e)
	testing.expect_value(t, s.next_due, utc(2026, 12, 7, 1, 0))
}
