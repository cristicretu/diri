package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

// ── What a day with Diri was like, in counts ────────────────────────────────
// Part of the daily batch (analytics.odin): the same switch, the same store, the same file.
// One `app.usage` record per UTC day with something to say:
//
//   {"day":"2026-12-22","counts":{"used":1,"message.chat":14,"feature.split":1,"fail.sign_in":2,"word.3000":9}}
//
//   used           1 when the person clicked, typed or scrolled in Diri that day
//   message.chat   prompts sent from the chat box
//   turn.terminal  times an agent in a terminal finished a turn (what they typed there isn't read)
//   feature.*      1 when it was used that day, however often
//   fail.*         how often something the person asked for failed, by kind. Only the kind: the
//                  error's own words can hold paths and names, and never leave the Mac
//   launch.N       launches whose first frame came within N ms ("more": later than the last)
//   word.N         chat replies whose first word came within N ms of sending
//
// The names below are the whole vocabulary: nothing is built from text. telemetry/TELEMETRY.md lists them.

Usage_Event :: enum u8 {
	Used,
	Message_Chat,
	Turn_Terminal,
	Feature_Split,
	Feature_Worktree,
	Feature_Changes,
	Feature_Note,
	Feature_Schedule,
	Feature_Phone,
	Fail_Sign_In,
	Fail_No_Agent,
	Fail_Limit,
	Fail_Network,
	Fail_Reply,
	Fail_Not_Sent,
	Fail_Worktree,
	Fail_Terminal,
	Launch_250,
	Launch_500,
	Launch_1000,
	Launch_2000,
	Launch_5000,
	Launch_More,
	Word_1000,
	Word_2000,
	Word_3000,
	Word_5000,
	Word_10000,
	Word_20000,
	Word_60000,
	Word_More,
}

@(rodata)
USAGE_EVENT_NAMES := [Usage_Event]string{
	.Used             = "used",
	.Message_Chat     = "message.chat",
	.Turn_Terminal    = "turn.terminal",
	.Feature_Split    = "feature.split",
	.Feature_Worktree = "feature.worktree",
	.Feature_Changes  = "feature.changes",
	.Feature_Note     = "feature.note",
	.Feature_Schedule = "feature.schedule",
	.Feature_Phone    = "feature.phone",
	.Fail_Sign_In     = "fail.sign_in",
	.Fail_No_Agent    = "fail.no_agent",
	.Fail_Limit       = "fail.limit",
	.Fail_Network     = "fail.network",
	.Fail_Reply       = "fail.reply",
	.Fail_Not_Sent    = "fail.not_sent",
	.Fail_Worktree    = "fail.worktree",
	.Fail_Terminal    = "fail.terminal",
	.Launch_250       = "launch.250",
	.Launch_500       = "launch.500",
	.Launch_1000      = "launch.1000",
	.Launch_2000      = "launch.2000",
	.Launch_5000      = "launch.5000",
	.Launch_More      = "launch.more",
	.Word_1000        = "word.1000",
	.Word_2000        = "word.2000",
	.Word_3000        = "word.3000",
	.Word_5000        = "word.5000",
	.Word_10000       = "word.10000",
	.Word_20000       = "word.20000",
	.Word_60000       = "word.60000",
	.Word_More        = "word.more",
}

// Yes or no for the day, not how often.
USAGE_ONCE_A_DAY :: bit_set[Usage_Event]{.Used, .Feature_Split, .Feature_Worktree, .Feature_Changes, .Feature_Note, .Feature_Schedule, .Feature_Phone}

Usage_Day :: struct {
	day: i64, // UTC days since 1970-01-01
	n:   [Usage_Event]i32,
}

// ── The store (pure) ─────────────────────────────────────────────────────────

usage_note :: proc(s: ^Analytics_Store, ev: Usage_Event, now_ms: i64) -> bool {
	if !s.share do return false
	today := analytics_day_of(now_ms)
	at := -1
	for i in 0 ..< s.usage_n do if s.usage[i].day == today do at = i
	if at < 0 {
		if s.usage_n == ANALYTICS_MAX_DAYS {
			copy(s.usage[:ANALYTICS_MAX_DAYS - 1], s.usage[1:])
			s.usage_n -= 1
		}
		at = s.usage_n
		s.usage[at] = {day = today}
		s.usage_n += 1
	}
	n := &s.usage[at].n[ev]
	if ev in USAGE_ONCE_A_DAY && n^ > 0 do return false
	if n^ < max(i32) do n^ += 1
	return true
}

// What a sent batch carried goes; what was counted while it was on its way stays.
usage_forget_sent :: proc(s, sent: ^Analytics_Store) {
	n := 0
	for i in 0 ..< s.usage_n {
		d := s.usage[i]
		for &o in sent.usage[:sent.usage_n] {
			if o.day != d.day do continue
			for ev in Usage_Event do d.n[ev] = max(0, d.n[ev] - o.n[ev])
		}
		if d.n == {} do continue
		s.usage[n] = d
		n += 1
	}
	for i in n ..< s.usage_n do s.usage[i] = {}
	s.usage_n = n
}

// {"used":1,"message.chat":14}, for the batch and for the file.
usage_write_counts :: proc(sb: ^strings.Builder, d: ^Usage_Day) {
	strings.write_byte(sb, '{')
	first := true
	for ev in Usage_Event {
		if d.n[ev] <= 0 do continue
		if !first do strings.write_byte(sb, ',')
		first = false
		fmt.sbprintf(sb, "\"%s\":%d", USAGE_EVENT_NAMES[ev], d.n[ev])
	}
	strings.write_byte(sb, '}')
}

usage_encode :: proc(sb: ^strings.Builder, s: ^Analytics_Store) {
	strings.write_byte(sb, '[')
	for i in 0 ..< s.usage_n {
		if i > 0 do strings.write_byte(sb, ',')
		fmt.sbprintf(sb, "{{\"day\":%d,\"counts\":", s.usage[i].day)
		usage_write_counts(sb, &s.usage[i])
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

usage_decode :: proc(s: ^Analytics_Store, v: json.Value) {
	arr, _ := v.(json.Array)
	for e in arr {
		o, ok := e.(json.Object)
		if !ok || s.usage_n >= ANALYTICS_MAX_DAYS do continue
		d := Usage_Day{day = json_obj_i64(o, "day", 0)}
		counts, _ := o["counts"].(json.Object)
		for ev in Usage_Event do d.n[ev] = i32(clamp(json_obj_i64(counts, USAGE_EVENT_NAMES[ev], 0), 0, i64(max(i32))))
		if d.day <= 0 || d.n == {} do continue
		s.usage[s.usage_n] = d
		s.usage_n += 1
	}
}

usage_launch_event :: proc(ms: f64) -> Usage_Event {
	switch {
	case ms <= 250:  return .Launch_250
	case ms <= 500:  return .Launch_500
	case ms <= 1000: return .Launch_1000
	case ms <= 2000: return .Launch_2000
	case ms <= 5000: return .Launch_5000
	}
	return .Launch_More
}

usage_word_event :: proc(ms: f64) -> Usage_Event {
	switch {
	case ms <= 1000:  return .Word_1000
	case ms <= 2000:  return .Word_2000
	case ms <= 3000:  return .Word_3000
	case ms <= 5000:  return .Word_5000
	case ms <= 10000: return .Word_10000
	case ms <= 20000: return .Word_20000
	case ms <= 60000: return .Word_60000
	}
	return .Word_More
}

// The kind of a failed turn. The text is read here and goes no further.
usage_fail_event :: proc(error: string, p: Agent_Provider) -> Usage_Event {
	switch chat_error_setup(error, p) { // chat_error_card.odin
	case .Sign_In: return .Fail_Sign_In
	case .Missing: return .Fail_No_Agent
	case .None:
	}
	return auto_resume_lost_connection(error) ? .Fail_Network : .Fail_Reply // auto_resume.odin
}

// ── What the person is waiting for ───────────────────────────────────────────
// Turns they sent from this window: when, and whether a word has come. Other turns (schedules,
// agents asking agents, the phone) are nobody's wait here and are not looked at.

Usage_Turn :: struct {
	key:    u64, // hash of the thread id; 0 = free
	at:     time.Tick,
	worded: bool,
}

@(thread_local) // the app's main thread; under test, each test thread its own
g_usage_turns: [16]Usage_Turn
@(thread_local)
g_usage_silent: int // turns still without a word: 0 makes usage_turn_word one compare
@(thread_local)
g_usage_test: [Usage_Event]int // tests only: what this thread would have counted

@(private = "file")
usage_turn_find :: proc(tid: string) -> ^Usage_Turn {
	key := text_hash(tid) | 1
	for &t in g_usage_turns do if t.key == key do return &t
	return nil
}

@(private = "file")
usage_silent_recount :: proc() {
	g_usage_silent = 0
	for t in g_usage_turns do if t.key != 0 && !t.worded do g_usage_silent += 1
}

// A prompt left the chat box. A message into a turn already waited for doesn't start another.
usage_turn_start :: proc(tid: string) {
	if len(tid) == 0 || usage_turn_find(tid) != nil do return
	at := 0
	for t, i in g_usage_turns {
		if t.key == 0 {
			at = i
			break
		}
		if time.tick_diff(t.at, g_usage_turns[at].at) > 0 do at = i // none free: the oldest
	}
	g_usage_turns[at] = {key = text_hash(tid) | 1, at = time.tick_now()}
	usage_silent_recount()
}

// Reply text arrived for `tid`.
usage_turn_word :: proc(tid: string) {
	if g_usage_silent == 0 do return
	t := usage_turn_find(tid)
	if t == nil || t.worded do return
	t.worded = true
	usage_silent_recount()
	analytics_usage(usage_word_event(time.duration_milliseconds(time.tick_since(t.at))))
}

// The turn ended. A usage limit isn't an error in the chat, but the person's work stopped all the same.
usage_turn_done :: proc(tid, error: string, limited: bool, p: Agent_Provider) {
	t := usage_turn_find(tid)
	if t == nil do return
	t^ = {}
	usage_silent_recount()
	if limited do analytics_usage(.Fail_Limit)
	else if len(error) > 0 do analytics_usage(usage_fail_event(error, p))
}

// It never left: the background service didn't take it.
usage_turn_not_sent :: proc(tid: string) {
	t := usage_turn_find(tid)
	if t == nil do return
	t^ = {}
	usage_silent_recount()
	analytics_usage(.Fail_Not_Sent)
}

// ── App hooks ────────────────────────────────────────────────────────────────

// Counts one event for today. Written to disk within a minute (analytics_tick) or at quit.
analytics_usage :: proc(ev: Usage_Event) {
	when ODIN_TEST {
		g_usage_test[ev] += 1
		return
	}
	a := &g_analytics
	if !a.live || !a.loaded || !a.store.share do return
	if usage_note(&a.store, ev, now_unix_ms()) do a.dirty = true
}

// What today already has, so usage_input looks only for what is missing.
@(private = "file")
usage_today_has :: proc(ev: Usage_Event) -> bool {
	s := &g_analytics.store
	today := analytics_day_of(now_unix_ms())
	return s.usage_n > 0 && s.usage[s.usage_n - 1].day == today && s.usage[s.usage_n - 1].n[ev] > 0
}

// Once a frame that has input: the day was used, and with what on screen. A few compares.
usage_input :: proc(app: ^App_State, events: []Event) {
	when !ODIN_TEST {
		if !g_analytics.live || !g_analytics.loaded || !g_analytics.store.share do return
	}
	hit := false
	for ev in events {
		#partial switch ev.kind {
		case .Mouse_Down, .Right_Mouse_Down, .Middle_Click, .Key_Down, .Text, .Scroll: hit = true
		}
	}
	if !hit do return
	usage_look(.Used, true)
	si := split_active_index(app)
	usage_look(.Feature_Split, si >= 0 && app.splits[si].pane_count > 1)
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return
	usage_look(.Feature_Changes, usage_shows(app, si, .Diff))
	usage_look(.Feature_Note, usage_shows(app, si, .Note))
	if !usage_today_has(.Feature_Worktree) do usage_look(.Feature_Worktree, usage_in_worktree(active_session_cwd(app)))
}

@(private = "file")
usage_look :: proc(ev: Usage_Event, on: bool) {
	if on && !usage_today_has(ev) do analytics_usage(ev)
}

// A pane of this kind is on screen: the open session, or one beside it.
@(private = "file")
usage_shows :: proc(app: ^App_State, si: int, kind: Session_Kind) -> bool {
	if row_kind(&app.agents[app.active_agent]) == kind do return true
	if si < 0 do return false
	sp := &app.splits[si]
	for ai in sp.panes[:sp.pane_count] do if ai >= 0 && ai < app.agent_count && row_kind(&app.agents[ai]) == kind do return true
	return false
}

// One Diri made (checkout.odin keeps them in its own folder).
usage_in_worktree :: proc(cwd: string) -> bool {
	return strings.contains(cwd, ".diri-odin/worktrees/") || strings.contains(cwd, `.diri-odin\worktrees\`)
}

USAGE_TURN_MIN_S :: 2.0       // shorter "turns" are a program redrawing itself
USAGE_START_FAILED_S :: 3.0   // an agent gone sooner than this never started

// Once a frame per session (state_edge_track): an agent in a terminal went from working to not.
usage_terminal_turn :: proc(a: ^Agent_Thread, busy: ^f64, now: f64) {
	if row_working(a) {
		if busy^ == 0 do busy^ = max(now, 0.001)
		return
	}
	if busy^ == 0 do return
	took := now - busy^
	busy^ = 0
	if td := row_terminal(a); td != nil && td.agent != .Shell && took >= USAGE_TURN_MIN_S do analytics_usage(.Turn_Terminal)
}

// The tab fell back to a shell: at once means its agent couldn't start.
usage_terminal_fell_back :: proc(agent: Tui_Agent_Kind, lived_s: f64) {
	if agent != .Shell && agent != .Generic && lived_s < USAGE_START_FAILED_S do analytics_usage(.Fail_Terminal)
}

// A schedule ran today (sched_client_apply).
usage_schedules :: proc(list: []Sched_C) {
	today := analytics_day_of(now_unix_ms())
	for &s in list do for r in s.runs {
		if r.at > 0 && !r.gate_skipped && analytics_day_of(r.at * 1000) == today {
			usage_look(.Feature_Schedule, true)
			return
		}
	}
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
usage_test_store :: proc() -> Analytics_Store {
	s: Analytics_Store
	copy(s.install[:], "0a40e747-fa0c-4e9a-b755-c195ab079cda")
	s.share = true
	return s
}

@(test)
test_usage_day_counts_and_round_trip :: proc(t: ^testing.T) {
	s := usage_test_store()
	t0 := i64(1_796_000_000_000) // 2026-11-30
	for _ in 0 ..< 3 do usage_note(&s, .Message_Chat, t0)
	usage_note(&s, .Feature_Split, t0)
	testing.expect(t, !usage_note(&s, .Feature_Split, t0 + 1000), "a feature is yes or no for the day")
	usage_note(&s, .Used, t0 + DAY_MS)
	testing.expect(t, analytics_has_content(&s), "a day left running is still reported")

	body := analytics_build_batch(&s, {}, t0 + DAY_MS, proc(buf: []u8, n: int) -> string { return "" }, context.temp_allocator)
	testing.expect(t, strings.contains(body, `"k":"app.usage","s":"info","f":{"day":"2026-11-30","counts":{"message.chat":3,"feature.split":1}}}`), body)
	testing.expect(t, strings.contains(body, `"k":"app.usage","s":"info","f":{"day":"2026-12-01","counts":{"used":1}}}`), body)
	testing.expect(t, strings.contains(body, `"lines":2}`), body)

	r: Analytics_Store
	testing.expect(t, analytics_decode_store(transmute([]u8)analytics_encode_store(&s), &r))
	testing.expect_value(t, r.usage_n, 2)
	testing.expect(t, r.usage == s.usage)

	// A batch is accepted while more is counted: only what it carried goes.
	sent := s
	usage_note(&s, .Message_Chat, t0 + DAY_MS)
	analytics_forget_sent(&s, &sent, t0 + DAY_MS)
	testing.expect_value(t, s.usage_n, 1)
	testing.expect_value(t, s.usage[0].n[.Message_Chat], 1)
	testing.expect_value(t, s.usage[0].n[.Used], 0)

	// Sharing off drops it and counts nothing more.
	analytics_set_share(&s, false)
	testing.expect(t, !usage_note(&s, .Message_Chat, t0))
	testing.expect(t, !analytics_has_content(&s))
}

@(test)
test_usage_month_offline_keeps_the_newest :: proc(t: ^testing.T) {
	s := usage_test_store()
	for i in 0 ..< 40 do usage_note(&s, .Used, 1_796_000_000_000 + i64(i) * DAY_MS)
	testing.expect_value(t, s.usage_n, ANALYTICS_MAX_DAYS)
	testing.expect_value(t, s.usage[ANALYTICS_MAX_DAYS - 1].day - s.usage[0].day, i64(ANALYTICS_MAX_DAYS - 1))
	testing.expect_value(t, s.usage[ANALYTICS_MAX_DAYS - 1].day, analytics_day_of(1_796_000_000_000 + 39 * DAY_MS))
}

@(test)
test_usage_names_are_plain_and_unique :: proc(t: ^testing.T) {
	for a in Usage_Event {
		name := USAGE_EVENT_NAMES[a]
		testing.expect(t, len(name) > 0)
		for c in transmute([]u8)name do testing.expect(t, (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '.', name)
		for b in Usage_Event do testing.expect(t, a == b || USAGE_EVENT_NAMES[b] != name, name)
	}
}

@(test)
test_usage_fail_kinds :: proc(t: ^testing.T) {
	testing.expect_value(t, usage_fail_event("Not logged in · Please run /login", .Claude), Usage_Event.Fail_Sign_In)
	testing.expect_value(t, usage_fail_event("Failed to launch Claude CLI", .Claude), Usage_Event.Fail_No_Agent)
	testing.expect_value(t, usage_fail_event("Unable to connect to API (ECONNRESET)", .Claude), Usage_Event.Fail_Network)
	testing.expect_value(t, usage_fail_event("Agent exited with code 1", .Codex), Usage_Event.Fail_Reply)
	testing.expect_value(t, usage_launch_event(180), Usage_Event.Launch_250)
	testing.expect_value(t, usage_launch_event(9000), Usage_Event.Launch_More)
	testing.expect_value(t, usage_word_event(2400), Usage_Event.Word_3000)
	testing.expect_value(t, usage_word_event(61_000), Usage_Event.Word_More)
	testing.expect(t, usage_in_worktree("/Users/x/.diri-odin/worktrees/a-1/src") && !usage_in_worktree("/Users/x/a"))
}

@(test)
test_usage_terminal_turns_and_failed_starts :: proc(t: ^testing.T) {
	g_usage_test = {}
	a := Agent_Thread{data = Terminal_Data{agent = .Claude}}
	busy: f64
	run :: proc(a: ^Agent_Thread, busy: ^f64, from, to: f64) {
		a.turn = .Working
		usage_terminal_turn(a, busy, from)
		a.turn = .Idle
		usage_terminal_turn(a, busy, to)
		usage_terminal_turn(a, busy, to + 1)
	}
	run(&a, &busy, 10, 40)
	run(&a, &busy, 50, 50.5) // a redraw
	testing.expect_value(t, g_usage_test[.Turn_Terminal], 1)
	a.data = Terminal_Data{agent = .Shell}
	run(&a, &busy, 60, 90)
	a.data = Chat_Data{}
	run(&a, &busy, 100, 130)
	testing.expect_value(t, g_usage_test[.Turn_Terminal], 1)

	usage_terminal_fell_back(.Codex, 0.4)
	usage_terminal_fell_back(.Codex, 600) // the person quit it
	usage_terminal_fell_back(.Shell, 0.1)
	testing.expect_value(t, g_usage_test[.Fail_Terminal], 1)
}

// A chat through the client: sent, first word, end. One word time and one failure per turn, and
// nothing for a turn nobody sent here.
@(test)
test_usage_turn_through_the_client :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	g_usage_turns, g_usage_silent, g_usage_test = {}, 0, {}
	defer g_usage_turns, g_usage_silent = {}, 0
	_ = daemon_client_apply_line(&c, `{"ev":"state","state":{"version":1,"prefs":{},"groups":[],"threads":[{"id":"t-1","group_idx":0,"title":"x","model_id":"claude-haiku-4-5","running":true,"updated_at":1,"messages":[{"from_user":true,"text":"hi","steps":[]},{"from_user":false,"text":"","steps":[]}]}]}}`)
	words :: proc() -> (n: int) {
		for ev in Usage_Event.Word_1000 ..= Usage_Event.Word_More do n += g_usage_test[ev]
		return
	}
	delta :: `{"ev":"delta","thread_id":"t-1","msg_idx":1,"text":"hello"}`
	done :: proc(error: string) -> string {
		return strings.concatenate({`{"ev":"done","thread_id":"t-1","msg_idx":1,"worked_secs":1,"error":"`, error, `"}`}, context.temp_allocator)
	}

	_ = daemon_client_apply_line(&c, delta)
	_ = daemon_client_apply_line(&c, done("Agent exited with code 1"))
	testing.expect(t, words() == 0 && g_usage_test[.Fail_Reply] == 0, "not sent from here")

	usage_turn_start("t-1")
	usage_turn_start("t-1") // a message into the same turn
	_ = daemon_client_apply_line(&c, delta)
	_ = daemon_client_apply_line(&c, delta)
	testing.expect_value(t, words(), 1)
	_ = daemon_client_apply_line(&c, done("Not logged in"))
	_ = daemon_client_apply_line(&c, done("Not logged in")) // its process ended later
	testing.expect_value(t, g_usage_test[.Fail_Sign_In], 1)

	usage_turn_start("t-1") // a turn that goes well
	_ = daemon_client_apply_line(&c, delta)
	_ = daemon_client_apply_line(&c, done(""))
	testing.expect_value(t, words(), 2)
	total := 0
	for ev in Usage_Event.Fail_Sign_In ..= Usage_Event.Fail_Terminal do total += g_usage_test[ev]
	testing.expect_value(t, total, 1)

	// More waits than there is room for: the oldest gives way, and none is left behind.
	for i in 0 ..< 20 do usage_turn_start(fmt.tprintf("t-many-%d", i))
	testing.expect_value(t, g_usage_silent, len(g_usage_turns))
	for i in 0 ..< 20 do usage_turn_done(fmt.tprintf("t-many-%d", i), "", false, .Claude)
	testing.expect_value(t, g_usage_silent, 0)
}
