package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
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

// A fake `agy acp`: the first turn runs into the daily quota, the next one answers. agy 1.5.26
// reports the quota as an "agent executor error" message chunk and ends the turn normally.
@(private = "file")
LT_FAKE_AGY :: `#!/usr/bin/python3
import json, os, sys
D = "@D@"
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def chunk(sid, text):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}})
for line in sys.stdin:
    m = json.loads(line)
    meth, mid, p = m.get("method"), m.get("id"), m.get("params", {})
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
    elif meth == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "conv-lim"}})
    elif meth == "session/load":
        open(D + "/argv.txt", "a").write("load " + p["sessionId"] + "\n")
        send({"jsonrpc": "2.0", "id": mid, "result": {}})
    elif meth == "session/prompt":
        sid = p["sessionId"]
        if not os.path.exists(D + "/limited"):
            open(D + "/limited", "w").close()
            chunk(sid, "Half way.")
            chunk(sid, "\n\u26a0 agent executor error: generating and executing: Error 429, Message: You have exhausted your daily quota on this model. Please retry in 2h0m0s., Status: RESOURCE_EXHAUSTED, Details: []\n")
        else:
            chunk(sid, "Finished the rest.")
        send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
    elif mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "result": {}})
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
		// A reaped pid may already belong to another test's agent: kill only live ones.
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids); delete(d.reap_hard)
	for &tj in d.title_jobs do daemon_title_job_destroy(&tj)
	delete(d.title_jobs)
	delete(d.closed_undo)
	store_state_destroy(&d.state)
}

g_lt_mu: sync.Mutex // the fake agy and the next due time are shared by every daemon in the process

// A scratch folder with the fake agy, in use until lt_end.
@(private = "file")
lt_begin :: proc(name: string) -> (dir: string) {
	sync.mutex_lock(&g_lt_mu)
	dir = fmt.tprintf("%s/diri-limit-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(dir)
	script := fmt.tprintf("%s/agy", dir)
	body, _ := strings.replace_all(LT_FAKE_AGY, "@D@", dir, context.temp_allocator)
	_ = os.write_entire_file(script, body)
	_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	g_ask_agent_bin_override[.Gemini] = script // no other test fakes Gemini
	return
}

@(private = "file")
lt_end :: proc(dir: string) {
	g_ask_agent_bin_override[.Gemini] = ""
	os.remove_all(dir)
	sync.mutex_unlock(&g_lt_mu)
}

// "t-ask" tagged @Gemini: its reply block waits for "t-lim", which runs into the limit half way.
@(private = "file")
lt_tagged_pause :: proc(t: ^testing.T, d: ^Daemon) {
	append(&d.state.threads, Store_Thread{id = strings.clone("t-ask"), title = strings.clone("Release"), model_id = strings.clone("gemini-2.5-flash"), group_idx = -1})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-lim"), title = strings.clone("Limit"), model_id = strings.clone("gemini-2.5-flash"), parent_id = strings.clone("t-ask"), group_idx = -1})
	group_post_block(&d.state.threads[0], "t-lim", "gemini-2.5-flash", "You", "fix the build", 0)
	daemon_launch_thread_turn(d, 1, model_spec_by_id("gemini-2.5-flash"), "fix the build", "", nil, false)
	testing.expect(t, lt_pump(d), "turn ends")
	testing.expect(t, limit_paused(&d.state.threads[1].limit), "paused")
}

// A tagged agent that runs into its limit has not answered yet. The chat that tagged it waits for
// the rest, over a daemon restart too, and gets one reply.
@(test)
test_limit_paused_child_answers_once_resumed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := lt_begin("child")
	defer lt_end(dir)
	d: Daemon
	lt_daemon(&d, dir)
	defer lt_close(&d)
	lt_tagged_pause(t, &d)
	ask := &d.state.threads[0]
	testing.expect(t, ask.messages[0].mention.pending, "still waiting while the limit lasts")
	testing.expect_value(t, group_repair_pending(&d.state), 0) // a daemon start

	d.state.threads[1].limit.resume_at = diri_now_unix() - 1
	limit_recompute_due(&d)
	limit_daemon_tick(&d)
	testing.expect(t, lt_pump(&d), "resumed turn ends")
	ask = &d.state.threads[0]
	testing.expect_value(t, len(ask.messages), 1)
	testing.expect(t, !ask.messages[0].mention.pending)
	testing.expect_value(t, ask.messages[0].text, "Finished the rest.")
}

// Stop in the chat that tagged it: the paused agent must not start again hours later.
@(test)
test_limit_stop_cancels_a_paused_child :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := lt_begin("stop")
	defer lt_end(dir)
	d: Daemon
	lt_daemon(&d, dir)
	defer lt_close(&d)
	lt_tagged_pause(t, &d)
	daemon_stop_thread(&d, "t-ask")
	testing.expect_value(t, d.state.threads[1].limit.resume_at, i64(0))
	testing.expect_value(t, g_limit_next_due, i64(0))
	ask := &d.state.threads[0]
	testing.expect(t, !ask.messages[0].mention.pending)
	testing.expect_value(t, ask.messages[0].text, "Half way.")
}

// Closed and brought back, a paused session still resumes by itself. One whose time passed
// meanwhile doesn't start working because someone looked at it.
@(test)
test_limit_reopened_session_resumes_again :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := lt_begin("reopen")
	defer lt_end(dir)
	d: Daemon
	lt_daemon(&d, dir)
	defer lt_close(&d)
	at := diri_now_unix() + 3600
	append(&d.state.threads, Store_Thread{id = strings.clone("t-lim"), title = strings.clone("Limit"), model_id = strings.clone("gemini-2.5-flash"), group_idx = -1})
	d.state.threads[0].limit.resume_at = at
	limit_recompute_due(&d)
	_ = journal_daemon_close_thread(&d, "t-lim")
	limit_recompute_due(&d) // another session paused, or the daemon restarted
	journal_daemon_reopen(&d, "t-lim")
	testing.expect_value(t, len(d.state.threads), 1)
	testing.expect_value(t, d.state.threads[0].limit.resume_at, at)
	testing.expect_value(t, g_limit_next_due, at)

	d.state.threads[0].limit.resume_at = diri_now_unix() - 60
	_ = journal_daemon_close_thread(&d, "t-lim")
	journal_daemon_reopen(&d, "t-lim")
	testing.expect_value(t, d.state.threads[0].limit.resume_at, i64(0))
	limit_daemon_tick(&d)
	testing.expect_value(t, len(d.jobs), 0)
}

@(test)
test_limit_pause_survives_restart_and_resumes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := lt_begin("pause")
	defer lt_end(dir)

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
	testing.expect(t, strings.contains(string(argv), "load conv-lim"), string(argv)) // same conversation
}

// Codex gives up after repeated 429s and names the exact time, in UTC. The chat resumes then,
// instead of looking again every 15 minutes.
@(test)
test_limit_codex_retry_limit_reset_time :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	WANT :: i64(1798769680) // 2027-01-01 02:14:40 UTC
	msg := "exceeded retry limit, last status: 429 Too Many Requests. Try again at 2027-01-01 02:14:40 UTC."
	for tz in ([?]string{"", "Europe/Bucharest", "America/Los_Angeles"}) {
		h := limit_text_detect(msg, LT_NOW, tz)
		testing.expectf(t, h.hit && h.known, "%q: limit with a reset", tz)
		testing.expectf(t, h.resets_at == WANT, "%q: got %d want %d", tz, h.resets_at, WANT)
	}
	line := `{"type":"error","message":"exceeded retry limit, last status: 429 Too Many Requests. Try again at 2027-01-01 02:14:40 UTC."}`
	x, swallow := limit_scan_line(.Codex, line, LT_NOW)
	testing.expect(t, x.hit && x.known && x.resets_at == WANT)
	testing.expect(t, swallow)
	testing.expect(t, limit_text_detect("429 Too Many Requests. Try again at 2027-01-01 02:14:40 GMT", LT_NOW).resets_at == WANT)
	// No zone written: whose local time it is can't be known, so the reset stays unknown.
	bare := limit_text_detect("429 Too Many Requests. Try again at 2027-01-01 02:14:40.", LT_NOW)
	testing.expect(t, bare.hit && !bare.known)
	// A zone that only starts with the letters is not UTC.
	testing.expect(t, !limit_text_detect("429 Too Many Requests. Try again at 2027-01-01 02:14:40 UTCX", LT_NOW).known)
	// Offsets are applied, not dropped: 02:14:40 at UTC+02:00 is 00:14:40 UTC.
	for c in ([?]struct {
			z:   string,
			off: i64,
		}{{"UTC+02:00", 7200}, {"GMT-05:00", -18000}, {"UTC+2", 7200}, {"GMT-5", -18000}, {"UTC+0530", 19800}, {"UTC+00:00", 0}}) {
		h := limit_text_detect(fmt.tprintf("429 Too Many Requests. Try again at 2027-01-01 02:14:40 %s.", c.z), LT_NOW)
		testing.expectf(t, h.known && h.resets_at == WANT - c.off, "%s: got %d want %d", c.z, h.resets_at, WANT - c.off)
	}
	for z in ([?]string{"UTC+", "UTC+2:3", "UTC+123", "UTC+02:00x", "UTC+99"}) {
		h := limit_text_detect(fmt.tprintf("429 Too Many Requests. Try again at 2027-01-01 02:14:40 %s", z), LT_NOW)
		testing.expectf(t, h.hit && !h.known, "%s: not a zone, reset stays unknown", z)
	}
}

// A reset already past is a stale message, in either dated form: the chat keeps the 15-minute
// retry instead of resuming at once and hitting the limit again, over and over.
@(test)
test_limit_past_reset_is_not_a_reset :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// LT_NOW is 2026-12-08 12:00:00 UTC.
	for msg in ([?]string{
		"exceeded retry limit, last status: 429 Too Many Requests. Try again at 2026-12-08 11:59:59 UTC.",
		"usage limit reached, resets at 2026-12-08T11:00:00Z",
		"429 Too Many Requests. Try again at 2026-12-08 12:00:00 UTC.",
	}) {
		h := limit_text_detect(msg, LT_NOW)
		testing.expectf(t, h.hit && !h.known, "%q: limit, reset unknown", msg)
	}
	h := limit_text_detect("usage limit reached, resets at 2026-12-08T12:00:01Z", LT_NOW)
	testing.expect(t, h.known && h.resets_at == LT_NOW + 1, "a second ahead still counts")
}
