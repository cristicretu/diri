package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

FIXTURE_LIMIT_CLAUDE :: #load("testdata/limit_claude.jsonl", string)
FIXTURE_LIMIT_CODEX :: #load("testdata/limit_codex.jsonl", string)
FIXTURE_LIMIT_GEMINI :: #load("testdata/limit_gemini.jsonl", string)
FIXTURE_LIMIT_NEGATIVE :: #load("testdata/limit_negative.jsonl", string)

LT_NOW :: i64(1796731200) // 2026-12-08 12:00:00 UTC

// Scans a fixture like the daemon does: merged hit, and which lines were only the report.
@(private = "file")
lt_scan :: proc(provider: Agent_Provider, fixture: string, tz: string) -> (h: Limit_Hit, swallowed: int) {
	rest := fixture
	for line in strings.split_lines_iterator(&rest) {
		x, sw := limit_scan_line(provider, line, LT_NOW, tz)
		limit_hit_merge(&h, x)
		if sw do swallowed += 1
	}
	return
}

@(test)
test_limit_detect_claude_fixture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	h, sw := lt_scan(.Claude, FIXTURE_LIMIT_CLAUDE, "Europe/London")
	testing.expect(t, h.hit && h.known)
	testing.expect_value(t, h.resets_at, i64(1796734800)) // 3pm Bucharest = 13:00 UTC
	testing.expect_value(t, sw, 2) // the synthetic notice and the result; not the rate_limit_event
	// The legacy form carries the time itself.
	l := limit_text_detect("Claude AI usage limit reached|1796742000", LT_NOW)
	testing.expect(t, l.hit && l.known && l.resets_at == 1796742000)
}

@(test)
test_limit_detect_codex_fixture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	h, sw := lt_scan(.Codex, FIXTURE_LIMIT_CODEX, "Europe/London")
	testing.expect(t, h.hit && h.known)
	testing.expect_value(t, h.resets_at, i64(1796742300)) // 3:05 PM London = 15:05 UTC
	testing.expect_value(t, sw, 2)
	// Without a time: still a limit, reset unknown.
	l := limit_text_detect("You’ve hit your usage limit. Upgrade to Pro or try again later.", LT_NOW)
	testing.expect(t, l.hit && !l.known)
}

@(test)
test_limit_detect_gemini_fixture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	h, sw := lt_scan(.Gemini, FIXTURE_LIMIT_GEMINI, "")
	testing.expect(t, h.hit && h.known)
	testing.expect_value(t, h.resets_at, LT_NOW + 3 * 3600 + 12 * 60 + 6) // 3h12m5.5s, rounded up
	testing.expect_value(t, sw, 2)
	l := limit_text_detect(`{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","details":[{"retryDelay":"34s"}]}}`, LT_NOW)
	testing.expect(t, l.hit && l.known && l.resets_at == LT_NOW + 34)
}

@(test)
test_limit_detect_ignores_lookalikes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for p in Agent_Provider {
		h, sw := lt_scan(p, FIXTURE_LIMIT_NEGATIVE, "")
		testing.expectf(t, !h.hit, "%v: no limit in the negative fixture", p)
		testing.expect_value(t, sw, 0)
	}
	testing.expect(t, !limit_text_detect("Budget limit reached ($5.00)", LT_NOW).hit)
}

@(test)
test_limit_reset_parsing_across_timezones :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Case :: struct {
		text: string,
		tz:   string, // this Mac's zone
		want: i64,
	}
	cases := []Case{
		{"You've hit your limit · resets 3pm (Europe/Bucharest)", "America/New_York", 1796734800},  // 13:00 UTC
		{"5-hour limit reached · resets 3pm (America/Los_Angeles)", "Europe/London", 1796770800},   // 23:00 UTC
		{"Weekly limit reached · resets 9am (Asia/Tokyo)", "", 1796774400},                          // 21:00 there now → tomorrow 00:00 UTC
		{"limit reached · resets 11am", "Europe/London", 1796731200 + 23 * 3600},                     // passed today → tomorrow
		{"You’ve hit your usage limit. Upgrade to Pro or try again at 3:05 PM.", "Europe/London", 1796742300},
		{"You’ve hit your usage limit. Upgrade to Pro or try again at Dec 9th, 2026 3:05 PM.", "America/New_York", 1796846700},                     // EST, UTC-5
		{"Weekly limit reached · resets Jul 1 at 3pm (Europe/London)", "", 1814450400},              // summer time, UTC+1
		{"usage limit reached, resets 15:30 (UTC)", "Asia/Tokyo", 1796731200 + 3 * 3600 + 1800},
		{"usage limit reached. Access resets at 4:00 PM PST.", "Europe/London", 1796731200 + 12 * 3600},
		{"You’ve hit your usage limit ... try again in 2 days 3 hours 5 minutes.", "", LT_NOW + 2 * 86400 + 3 * 3600 + 300},
		{"Quota exceeded. Please retry in 1h2m3s", "", LT_NOW + 3723},
	}
	for c in cases {
		h := limit_text_detect(c.text, LT_NOW, c.tz)
		testing.expectf(t, h.hit && h.known, "%q: limit with a reset", c.text)
		testing.expectf(t, h.resets_at == c.want, "%q in %q: got %d want %d (diff %ds)", c.text, c.tz, h.resets_at, c.want, h.resets_at - c.want)
	}
}

@(test)
test_limit_thread_json_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	th := Store_Thread{id = strings.clone("t-l"), title = strings.clone("x"), model_id = strings.clone("claude-opus-5-5")}
	th.limit = Thread_Limit{resume_at = 1796734860, reset_known = true, resumed_at = 5, rotated_at = 7}
	th.limit.rotated_len = copy(th.limit.rotated_buf[:], "work@example.com")
	append(&s.threads, th)
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &s, false)
	n: Store_State
	store_state_init(&n)
	defer store_state_destroy(&n)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &n))
	testing.expect_value(t, len(n.threads), 1)
	l := n.threads[0].limit
	testing.expect_value(t, l.resume_at, i64(1796734860))
	testing.expect(t, l.reset_known && !l.switching)
	testing.expect_value(t, l.resumed_at, i64(5))
	testing.expect_value(t, string(l.rotated_buf[:l.rotated_len]), "work@example.com")
}

@(test)
test_limit_alert_transitions :: proc(t: ^testing.T) {
	prev := Limit_Alert_Slot{}
	testing.expect_value(t, limit_alert_transition(prev, false, true, 0, 0), Limit_Alert_Event.None) // first sighting
	testing.expect_value(t, limit_alert_transition(prev, true, true, 0, 0), Limit_Alert_Event.Paused)
	prev.paused = true
	testing.expect_value(t, limit_alert_transition(prev, true, true, 0, 0), Limit_Alert_Event.None) // once
	testing.expect_value(t, limit_alert_transition(prev, true, false, 100, 0), Limit_Alert_Event.Resumed)
	prev = {resumed = 100}
	testing.expect_value(t, limit_alert_transition(prev, true, false, 100, 0), Limit_Alert_Event.None)
	testing.expect_value(t, limit_alert_transition(prev, true, false, 100, 200), Limit_Alert_Event.Rotated)
}

// ── Daemon: pause, restart, resume ───────────────────────────────────────────

// A fake `agy`: the first turn runs into the daily quota, the next one answers.
@(private = "file")
LT_FAKE_AGY :: `#!/bin/bash
D="@D@"
printf '%s\n' "$*" >> "$D/argv.txt"
if [ ! -f "$D/limited" ]; then
  touch "$D/limited"
  echo '{"event":"step_update","step_update":{"conversation_id":"conv-lim","step_type":"agent_response","text_delta":"Half way."}}'
  echo '{"event":"error","message":"You have exhausted your daily quota on this model. Please retry in 2h0m0s."}'
  exit 1
fi
echo '{"event":"step_update","step_update":{"conversation_id":"conv-lim","step_type":"agent_response","text_delta":"Finished the rest."}}'
echo '{"event":"result","result":{"conversation_id":"conv-lim","status":"SUCCESS","response":"Finished the rest."}}'
`

@(private = "file")
lt_pump :: proc(d: ^Daemon) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < 60_000 {
		daemon_poll_jobs(d)
		if len(d.jobs) == 0 do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}

@(private = "file")
lt_daemon :: proc(d: ^Daemon, dir: string) {
	d^ = {}
	d.listen_fd = -1
	d.state_path = fmt.tprintf("%s/state.json", dir)
	store_state_init(&d.state)
	store_state_load(d.state_path, &d.state)
}

@(private = "file")
lt_close :: proc(d: ^Daemon) {
	for &j in d.jobs {
		if j.pid > 0 do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids)
	for &tj in d.title_jobs do daemon_title_job_destroy(&tj)
	delete(d.title_jobs)
	store_state_destroy(&d.state)
}

@(test)
test_limit_pause_survives_restart_and_resumes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("%s/diri-limit-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	script := fmt.tprintf("%s/agy", dir)
	body, _ := strings.replace_all(LT_FAKE_AGY, "@D@", dir, context.temp_allocator)
	_ = os.write_entire_file(script, body)
	_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	g_ask_agent_bin_override[.Gemini] = script // no other test fakes Gemini
	defer g_ask_agent_bin_override[.Gemini] = ""

	// 1. The turn hits the quota: paused, no error, the notice is not shown as the reply.
	d: Daemon
	lt_daemon(&d, dir)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-lim"), title = strings.clone("Limit"), model_id = strings.clone("gemini-2.5-flash"), group_idx = -1})
	before := diri_now_unix()
	daemon_launch_thread_turn(&d, 0, model_spec_by_id("gemini-2.5-flash"), "fix the build", "", nil, false)
	testing.expect(t, lt_pump(&d), "turn ends")
	th := &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect(t, limit_paused(&th.limit), "paused")
	testing.expect(t, th.limit.reset_known)
	testing.expect(t, th.limit.resume_at >= before + 7200 + LIMIT_RESUME_GRACE && th.limit.resume_at <= diri_now_unix() + 7200 + LIMIT_RESUME_GRACE + 1)
	testing.expect_value(t, th.messages[1].text, "Half way.")
	testing.expect_value(t, th.gemini_sid, "conv-lim")
	limit_daemon_tick(&d)
	testing.expect_value(t, len(d.jobs), 0) // not due
	lt_close(&d)

	// 2. Daemon restart (and an upgrade handoff, which starts the new build from the same
	//    state.json it saved before exec): the pause and its time come back.
	n: Daemon
	lt_daemon(&n, dir)
	defer lt_close(&n)
	limit_daemon_boot(&n)
	nth := &n.state.threads[0]
	testing.expect(t, limit_paused(&nth.limit), "still paused after restart")
	testing.expect_value(t, g_limit_next_due, nth.limit.resume_at)
	limit_daemon_tick(&n)
	testing.expect_value(t, len(n.jobs), 0)

	// 3. The reset passes (or the Mac wakes after it): the daemon continues the same conversation.
	nth.limit.resume_at = diri_now_unix() - 1
	limit_recompute_due(&n)
	limit_daemon_tick(&n)
	testing.expect_value(t, len(n.jobs), 1)
	testing.expect(t, lt_pump(&n), "resumed turn ends")
	nth = &n.state.threads[0]
	testing.expect(t, !limit_paused(&nth.limit))
	testing.expect(t, nth.limit.resumed_at > 0)
	testing.expect_value(t, len(nth.messages), 4)
	testing.expect_value(t, nth.messages[2].text, LIMIT_RESUME_PROMPT)
	testing.expect_value(t, nth.messages[3].text, "Finished the rest.")
	testing.expect_value(t, g_limit_next_due, i64(0))
	argv, _ := os.read_entire_file(fmt.tprintf("%s/argv.txt", dir), context.temp_allocator)
	testing.expect(t, strings.contains(string(argv), "--resume conv-lim"), string(argv)) // same conversation
}
