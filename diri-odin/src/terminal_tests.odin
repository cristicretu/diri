package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// ── Comprehensive Diri 1.0 Terminal Parity Unit Tests ────────────────────────

@(test)
test_terminal_osc_sequences_and_agent_status_recognition :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)

	// 1. OSC 2 title + OSC 7 CWD + OSC 9;4 working progress + Truecolor SGR
	term_feed(ts, transmute([]u8)string("\x1b]2;✳ Claude Code — refactoring\x07\x1b]7;file://mac/Users/giga/fun/anara\x1b\\\x1b]9;4;1;45\x07\x1b[38;2;217;119;87mHello\x1b[0m"), 1.0)
	term_update_agent_and_status(ts, 1.0)

	testing.expect_value(t, term_osc_title(ts), "✳ Claude Code — refactoring")
	testing.expect_value(t, term_osc_cwd(ts), "/Users/giga/fun/anara")
	testing.expect_value(t, ts.osc_progress_state, 1)
	testing.expect_value(t, ts.osc_progress_pct, 45)
	testing.expect_value(t, ts.agent_kind, Tui_Agent_Kind.Claude)
	testing.expect_value(t, ts.status, Term_Status.Working)
	testing.expect_value(t, ts.primary.cells[0].ch, 'H')
	testing.expect_value(t, term_cell_attrs(ts, ts.primary.cells[0]).fg, u32(0xD97757))

	// 2. Permission prompt -> Needs_Attention
	term_feed(ts, transmute([]u8)string("\r\nDo you want to proceed?\r\nEsc to cancel"), 1.2)
	term_update_agent_and_status(ts, 1.2)
	testing.expect_value(t, ts.status, Term_Status.Needs_Attention)

	// 3. Alt screen (?1049h / ?1049l) preserves primary screen & OSC 9;4;0 transitions Working -> Done
	term_feed(ts, transmute([]u8)string("\x1b[?1049h\x1b[2JAltLine\x1b[?1049l"), 2.5)
	testing.expect_value(t, ts.primary.cells[0].ch, 'H')

	term_feed(ts, transmute([]u8)string("\x1b[2J\x1b[H\x1b]2;Claude Code\x07\x1b]9;4;0\x07"), 3.0)
	term_update_agent_and_status(ts, 4.5)
	testing.expect_value(t, ts.status, Term_Status.Done)

	// 4. OSC 133 shell integration A -> C (Working) -> D;0 (Done)
	ts2 := term_session_create(80, 24, true)
	defer term_session_destroy(ts2)
	term_feed(ts2, transmute([]u8)string("\x1b]133;C\x07"), 1.0)
	term_update_agent_and_status(ts2, 1.0)
	testing.expect_value(t, ts2.status, Term_Status.Working)
	term_feed(ts2, transmute([]u8)string("\x1b]133;D;0\x07"), 2.0)
	term_update_agent_and_status(ts2, 3.5)
	testing.expect_value(t, ts2.status, Term_Status.Done)
}

@(test)
test_claude_code_idle_star_is_never_infinite_loading :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	ts.launch_agent = .Claude

	// 1. Fresh Claude Code startup paints static `✳ Claude Code` title + `❯` prompt -> MUST be Idle!
	term_feed(ts, transmute([]u8)string("\x1b]2;✳ Claude Code\x07╭────────────╮\r\n│ ❯          │\r\n╰────────────╯"), 1.0)
	term_update_agent_and_status(ts, 1.0)
	testing.expect_value(t, ts.agent_kind, Tui_Agent_Kind.Claude)
	testing.expect_value(t, ts.status, Term_Status.Idle)

	// Repeated PTY repaints while idle (e.g. status bar clock) MUST NOT flip to Working!
	term_feed(ts, transmute([]u8)string("\x1b[H "), 1.1)
	term_update_agent_and_status(ts, 1.1)
	testing.expect_value(t, ts.status, Term_Status.Idle)

	// 2. Braille spinner in OSC title -> Working!
	term_feed(ts, transmute([]u8)string("\x1b]2;⠋ Claude Code\x07"), 2.0)
	term_update_agent_and_status(ts, 2.0)
	testing.expect_value(t, ts.status, Term_Status.Working)

	// 3. Detailed transcript viewer -> Skip (holds Working even if numbered options are visible)
	term_feed(ts, transmute([]u8)string("\x1b[2J\x1b[HShowing detailed transcript (ctrl+r to toggle)\r\n❯ 1. Yes\r\nenter to select"), 2.5)
	term_update_agent_and_status(ts, 2.5)
	testing.expect_value(t, ts.status, Term_Status.Working)

	// 4. Permission prompt -> Needs_Attention
	term_feed(ts, transmute([]u8)string("\x1b[2J\x1b[H│ Bash command │\r\n│ Do you want to proceed? │\r\n│ ❯ 1. Yes │\r\n│ esc to cancel │"), 3.0)
	term_update_agent_and_status(ts, 3.0)
	testing.expect_value(t, ts.status, Term_Status.Needs_Attention)

	// 5. Back to active Braille work -> Working (after blocker clears across 2 scans)
	term_feed(ts, transmute([]u8)string("\x1b[2J\x1b[H\x1b]2;⠹ Running tests\x07Running tests..."), 3.5)
	term_update_agent_and_status(ts, 3.5)
	term_feed(ts, transmute([]u8)string("."), 3.7)
	term_update_agent_and_status(ts, 3.7)
	testing.expect_value(t, ts.status, Term_Status.Working)

	// 6. Finished turn -> `✳ Claude Code` static title + `❯` prompt -> transitions cleanly to Done!
	term_feed(ts, transmute([]u8)string("\x1b[2J\x1b[H\x1b]2;✳ Claude Code\x07╭────────────╮\r\n│ ❯          │\r\n╰────────────╯"), 4.0)
	term_update_agent_and_status(ts, 4.0)
	// Confirm idle (strong via `✳` or after debounce cap)
	term_update_agent_and_status(ts, 5.0)
	testing.expect_value(t, ts.status, Term_Status.Done)

	// 7. User types -> Done resets cleanly to Idle!
	term_reducer_on_user_input(ts)
	testing.expect_value(t, ts.status, Term_Status.Idle)
}

// Claude typed at a fish prompt: fish 4 marks the command running (OSC 133;C) for as long as
// Claude is open. The app reads the screen when output arrives and every 200 ms; frames in
// between reuse the last reading. Those frames took the 133 mark for work, so an idle Claude went
// done at each 200 ms reading and back to working on the next frame (a "finished" alert each time).
@(test)
test_claude_under_shell_integration_does_not_flap :: proc(t: ^testing.T) {
	run :: proc(t: ^testing.T, answer: string) -> (flips: int, final: Term_Status) {
		ts := term_session_create(80, 24, true)
		defer term_session_destroy(ts)
		ts.launch_agent = .Claude
		feed :: proc(ts: ^Term_Session, s: string, now: f64) {
			term_feed(ts, transmute([]u8)s, now)
			term_update_agent_and_status(ts, now)
			ts.dirty = false
		}
		feed(ts, "\x1b]133;A\x07$ claude\r\n\x1b]133;C\x07", 1.0)
		feed(ts, "\x1b[2J\x1b[H\x1b]0;◐ Qwen local coding\x07❯ compare them\r\n\r\n✶ Pondering… (3s · esc to interrupt)\r\n────\r\n❯ \r\n────", 2.0)
		testing.expect_value(t, ts.status, Term_Status.Working)
		feed(ts, fmt.tprintf("\x1b[2J\x1b[H\x1b]0;✳ Qwen local coding\x07❯ compare them\r\n\r\n%s\r\n────\r\n❯ \r\n────", answer), 3.0)
		prev := ts.status
		for i in 0 ..< 200 { // 10 s: a reading every 200 ms, frames every 50 ms between
			now := 3.0 + f64(i + 1) * 0.05
			term_update_agent_and_status(ts, now)
			if ts.status != prev do flips += 1
			prev = ts.status
		}
		return flips, ts.status
	}
	// A table in the answer: its "│" rows hide the prompt box, so the idle ✳ title decides.
	flips, final := run(t, "│ Model │ Size │\r\n│ Qwen4-35B-A3B │ 35B │")
	testing.expect_value(t, final, Term_Status.Done)
	testing.expect(t, flips <= 1, "done once, and it stays done")
	// Plain text: the prompt box decides. The 133 mark kept it working forever.
	flips, final = run(t, "⏺ Done.")
	testing.expect_value(t, final, Term_Status.Done)
	testing.expect(t, flips <= 1, "done once, and it stays done")

	// A shell running a command is still working on the same mark.
	sh := term_session_create(80, 24, true)
	defer term_session_destroy(sh)
	term_feed(sh, transmute([]u8)string("\x1b]133;A\x07$ make dev\r\n\x1b]133;C\x07"), 1.0)
	term_update_agent_and_status(sh, 1.0)
	sh.dirty = false
	term_update_agent_and_status(sh, 1.05)
	testing.expect_value(t, sh.status, Term_Status.Working)
}

// nvim 0.12 shows plugin and language server progress with OSC 9;4 and clears it with 9;4;0 when
// done. The terminal keeps that "cleared" after nvim quits, and a Claude started later in the tab
// read it as done on every frame between two screen readings: each turn flipped between working
// and done, posting and withdrawing a "finished" alert every time.
@(test)
test_progress_left_by_an_earlier_program_does_not_flap_claude :: proc(t: ^testing.T) {
	feed :: proc(ts: ^Term_Session, s: string, now: f64) {
		term_feed(ts, transmute([]u8)s, now)
		term_update_agent_and_status(ts, now)
		ts.dirty = false
	}
	working :: proc(spin: string) -> string {
		return fmt.tprintf("\x1b[2J\x1b[H\x1b]0;%s Qwen local coding\x07❯ set up qwen\r\n\r\n✶ Pondering… (3s · esc to interrupt)\r\n────\r\n❯ \r\n────", spin)
	}
	// Two seconds in nvim, which reports progress and clears it, then back at the prompt.
	start :: proc(ts: ^Term_Session, cleared_with: string) {
		feed(ts, "$ nvim .env\r\n", 1.0)
		feed(ts, "\x1b]9;4;1;40\x1b\\", 1.5)
		feed(ts, cleared_with, 2.0)
		feed(ts, "\x1b[2J\x1b[H$ claude\r\n", 3.0)
	}

	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	start(ts, "\x1b]9;4;0;0\x1b\\")
	ts.launch_agent = .Claude // what the foreground check finds once claude runs
	feed(ts, working("⠂"), 4.0)
	testing.expect_value(t, ts.status, Term_Status.Working)
	// A 10 s turn: Claude redraws its spinner every 250 ms, the app draws a frame every 50 ms.
	flips := 0
	for i in 0 ..< 200 {
		now := 4.0 + f64(i + 1) * 0.05
		if i % 5 == 4 {
			feed(ts, working(i % 10 == 4 ? "⠐" : "⠂"), now)
		} else {
			term_update_agent_and_status(ts, now)
		}
		if ts.status != .Working do flips += 1
	}
	testing.expect_value(t, flips, 0)
	feed(ts, "\x1b[2J\x1b[H\x1b]0;✳ Qwen local coding\x07❯ set up qwen\r\n\r\n⏺ Done.\r\n────\r\n❯ \r\n────", 14.1)
	for i in 0 ..< 20 do term_update_agent_and_status(ts, 14.1 + f64(i + 1) * 0.05)
	testing.expect_value(t, ts.status, Term_Status.Done)

	// An error a program left behind is not Claude's question either.
	err := term_session_create(80, 24, true)
	defer term_session_destroy(err)
	start(err, "\x1b]9;4;2\x1b\\")
	err.launch_agent = .Claude
	feed(err, working("⠂"), 4.0)
	testing.expect_value(t, err.status, Term_Status.Working)

	// The agent's own progress still counts, even in the output it sends before it is recognised.
	pi := term_session_create(80, 24, true)
	defer term_session_destroy(pi)
	start(pi, "\x1b]9;4;0;0\x1b\\")
	pi.launch_agent = .Pi
	feed(pi, "\x1b]9;4;3\x07working", 4.0)
	testing.expect_value(t, pi.status, Term_Status.Working)
	feed(pi, "\x1b]9;4;0\x07", 5.0)
	testing.expect_value(t, pi.status, Term_Status.Done)
}

// Screens drawn by agy 1.5.31. After its reply a command it left running keeps "· 1 task(s)" in the
// footer while agy prints nothing. The chip read as work at each 200 ms scan and the silence as done
// on the next frame, so the row flashed between the two until the command ended.
@(test)
test_antigravity_background_task_does_not_flap :: proc(t: ^testing.T) {
	RULE :: "────────────────────────────────────────\r\n"
	TURN :: "\x1b[2J\x1b[H> RUNCMD now\r\n○ Running (sleep 25) (ctrl+o to expand)\r\n⣻  Running command...\r\n" + RULE + ">\r\n" + RULE + "  ● [14:17:25] sleep 25 running\r\n" + RULE + "esc to cancel      Gemini 3.1 Pro · low · 1 task(s) · /tasks"
	REPLIED :: "\x1b[2J\x1b[H> RUNCMD now\r\n○ Running (sleep 25) (ctrl+o to expand)\r\n\r\n  The tool ran.\r\n" + RULE + ">\r\n" + RULE + "  ● [14:17:25] sleep 25 running\r\n" + RULE + "? for shortcuts    Gemini 3.1 Pro · low · 1 task(s) · /tasks"
	ASKS :: "\x1b[2J\x1b[H> RUNCMD now\r\n● Ran (sleep 25) (ctrl+o to expand)\r\n" + RULE + "Command\r\nRequesting permission for:\r\n   sleep 25\r\n\r\nRun this command?\r\n> 1. Yes, run command\r\n  2. Yes, and always allow in this conversation for commands that start with 'sleep'\r\n  4. No, cancel\r\n\r\n  ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command\r\nesc to cancel      Gemini 3.1 Pro · low"

	ts := term_session_create(110, 36, true)
	defer term_session_destroy(ts)
	ts.launch_agent = .Antigravity
	flap_feed(ts, ASKS, 1.0)
	testing.expect_value(t, ts.status, Term_Status.Needs_Attention)
	flap_feed(ts, TURN, 2.0)
	flap_feed(ts, TURN, 2.1)
	testing.expect_value(t, ts.status, Term_Status.Working)
	flap_feed(ts, REPLIED, 3.0)
	testing.expect_value(t, flap_count(ts, 3.0), 1)
	testing.expect_value(t, ts.status, Term_Status.Done)
	// The command ends and agy speaks about it by itself.
	flap_feed(ts, TURN, 14.0)
	testing.expect_value(t, ts.status, Term_Status.Working)
}

// Screens drawn by agy: 1.5.31, the background ones 1.5.25, and 1.2.17 for permission_file (newer
// versions edit the workspace without asking), working, done and denied. Each is read in a new tab.
@(test)
test_antigravity_screens :: proc(t: ^testing.T) {
	Case :: struct { name, screen, rule: string, state: Manifest_State }
	cases := []Case{
		{"permission_command", #load("testdata/antigravity_screens/permission_command.txt", string), "blocked-permission-request", .Blocked_Permission},
		{"permission_file", #load("testdata/antigravity_screens/permission_file.txt", string), "blocked-permission-request", .Blocked_Permission},
		{"question", #load("testdata/antigravity_screens/question.txt", string), "blocked-ask-question", .Blocked_Question},
		{"trust", #load("testdata/antigravity_screens/trust.txt", string), "workspace-trust-dialog", .Blocked_Question},
		{"login", #load("testdata/antigravity_screens/login.txt", string), "login-method-dialog", .Blocked_Question},
		{"onboarding_color", #load("testdata/antigravity_screens/onboarding_color.txt", string), "onboarding-dialog", .Blocked_Question},
		{"onboarding_terms", #load("testdata/antigravity_screens/onboarding_terms.txt", string), "onboarding-dialog", .Blocked_Question},
		{"working", #load("testdata/antigravity_screens/working.txt", string), "working-spinner-verb", .Working},
		{"background_task_working", #load("testdata/antigravity_screens/background_task_working.txt", string), "working-spinner-verb", .Working},
		{"background_task_idle", #load("testdata/antigravity_screens/background_task_idle.txt", string), "idle-composer", .Idle},
		{"done", #load("testdata/antigravity_screens/done.txt", string), "idle-composer", .Idle},
		{"denied", #load("testdata/antigravity_screens/denied.txt", string), "idle-composer", .Idle},
		{"ctrl_c_once", #load("testdata/antigravity_screens/ctrl_c_once.txt", string), "idle-composer", .Idle},
		{"slash_menu", #load("testdata/antigravity_screens/slash_menu.txt", string), "", .None},
	}
	for c in cases {
		lines := strings.split_lines(c.screen, context.temp_allocator)
		obs, ok := term_evaluate_manifest(.Antigravity, lines, "", 0, false, 1)
		testing.expectf(t, ok == (c.state != .None), "%s: matched %v", c.name, ok)
		if !ok do continue
		testing.expectf(t, obs.state == c.state && obs.matched_rule_id == c.rule, "%s: %v by %s", c.name, obs.state, obs.matched_rule_id)
	}
	// The same words in an answer ask for nothing.
	quoted := []string{"  Select login method: is the first page. Do you trust the contents of this project?", "  Yes, I trust this folder", "────", ">", "────", "? for shortcuts"}
	obs, _ := term_evaluate_manifest(.Antigravity, quoted, "", 0, false, 1)
	testing.expect_value(t, obs.state, Manifest_State.Idle)
}

// Any agent whose screen still says it is working while it prints nothing stays working.
@(test)
test_quiet_working_screen_does_not_flap :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	ts.launch_agent = .OpenCode
	flap_feed(ts, "\x1b[2J\x1b[H~ Running tests\r\n\r\nesc to interrupt", 1.0)
	testing.expect_value(t, ts.status, Term_Status.Working)
	testing.expect_value(t, flap_count(ts, 1.0), 0)
	testing.expect_value(t, ts.status, Term_Status.Working)
	// Once the line is gone, silence settles it.
	flap_feed(ts, "\x1b[2J\x1b[HAll tests pass.", 12.0)
	testing.expect_value(t, flap_count(ts, 12.0), 1)
	testing.expect_value(t, ts.status, Term_Status.Done)
}

@(private = "file")
flap_feed :: proc(ts: ^Term_Session, s: string, now: f64) {
	term_feed(ts, transmute([]u8)s, now)
	term_update_agent_and_status(ts, now)
	ts.dirty = false
}

// Status changes over 10 silent seconds, at a frame every 50 ms.
@(private = "file")
flap_count :: proc(ts: ^Term_Session, from: f64) -> (flips: int) {
	prev := ts.status
	for i in 0 ..< 200 {
		term_update_agent_and_status(ts, from + f64(i + 1) * 0.05)
		if ts.status != prev do flips += 1
		prev = ts.status
	}
	return
}

@(test)
test_multi_agent_manifest_recognition_and_status :: proc(t: ^testing.T) {
	// 1. Codex: queued follow-up footer keeps Working even with Action Required OSC title!
	ts_codex := term_session_create(80, 24, true)
	defer term_session_destroy(ts_codex)
	ts_codex.launch_agent = .Codex
	term_feed(ts_codex, transmute([]u8)string(
		"\x1b]2;Action Required | project\x07" +
		"• Working (2m 01s • esc to interrupt)\r\n" +
		"• Queued follow-up inputs\r\n" +
		"  ? 1 question\r\n" +
		"    ⌥ + ↑ to answer\r\n" +
		"› Ask Codex to do anything",
	), 1.0)
	term_update_agent_and_status(ts_codex, 1.0)
	testing.expect_value(t, ts_codex.agent_kind, Tui_Agent_Kind.Codex)
	testing.expect_value(t, ts_codex.status, Term_Status.Working)

	// Codex without queued footer + Action Required title -> Needs_Attention
	term_feed(ts_codex, transmute([]u8)string("\x1b[2J\x1b[H› Ask Codex to do anything"), 2.0)
	term_update_agent_and_status(ts_codex, 2.0)
	testing.expect_value(t, ts_codex.status, Term_Status.Needs_Attention)

	// 2. Cursor: OSC Working vs Ready vs Confirmation
	ts_cur := term_session_create(80, 24, true)
	defer term_session_destroy(ts_cur)
	ts_cur.launch_agent = .Cursor
	term_feed(ts_cur, transmute([]u8)string("\x1b]2;Fix bug - ⏳ Working ...\x07Grep AgentKind"), 1.0)
	term_update_agent_and_status(ts_cur, 1.0)
	testing.expect_value(t, ts_cur.status, Term_Status.Working)
	term_feed(ts_cur, transmute([]u8)string("\x1b]2;Fix bug - ✅ Ready\x07\x1b[2J\x1b[H→ Add a follow-up"), 2.0)
	term_update_agent_and_status(ts_cur, 2.0)
	testing.expect_value(t, ts_cur.status, Term_Status.Done)

	// 3. Gemini: confirm dialog vs idle placeholder
	ts_gem := term_session_create(80, 24, true)
	defer term_session_destroy(ts_gem)
	ts_gem.launch_agent = .Gemini
	term_feed(ts_gem, transmute([]u8)string("Type your message or @path/to/file"), 1.0)
	term_update_agent_and_status(ts_gem, 1.0)
	testing.expect_value(t, ts_gem.status, Term_Status.Idle)
	term_feed(ts_gem, transmute([]u8)string("\x1b[2J\x1b[HApply this change?"), 2.0)
	term_update_agent_and_status(ts_gem, 2.0)
	testing.expect_value(t, ts_gem.status, Term_Status.Needs_Attention)

	// 4. OpenCode: working interrupt -> quiet Done, permission -> Needs_Attention
	ts_oc := term_session_create(80, 24, true)
	defer term_session_destroy(ts_oc)
	ts_oc.launch_agent = .OpenCode
	term_feed(ts_oc, transmute([]u8)string("Generating... esc to interrupt"), 1.0)
	term_update_agent_and_status(ts_oc, 1.0)
	testing.expect_value(t, ts_oc.status, Term_Status.Working)
	term_feed(ts_oc, transmute([]u8)string("\x1b[2J\x1b[HAll done"), 2.0)
	term_update_agent_and_status(ts_oc, 4.0)
	testing.expect_value(t, ts_oc.status, Term_Status.Done)
	term_feed(ts_oc, transmute([]u8)string("\x1b[2J\x1b[H△ Permission required"), 5.0)
	term_update_agent_and_status(ts_oc, 5.0)
	testing.expect_value(t, ts_oc.status, Term_Status.Needs_Attention)

	// 5. Amp: idle title vs Braille spinner vs plugin confirmation
	ts_amp := term_session_create(80, 24, true)
	defer term_session_destroy(ts_amp)
	ts_amp.launch_agent = .Amp
	term_feed(ts_amp, transmute([]u8)string("\x1b]2;proj - amp - main\x07"), 1.0)
	term_update_agent_and_status(ts_amp, 1.0)
	testing.expect_value(t, ts_amp.status, Term_Status.Idle)
	term_feed(ts_amp, transmute([]u8)string("\x1b]2;⠙ Running tool\x07"), 2.0)
	term_update_agent_and_status(ts_amp, 2.0)
	testing.expect_value(t, ts_amp.status, Term_Status.Working)
	term_feed(ts_amp, transmute([]u8)string("\x1b]2;Plugin confirmation needed\x07"), 3.0)
	term_update_agent_and_status(ts_amp, 3.0)
	testing.expect_value(t, ts_amp.status, Term_Status.Needs_Attention)

	// 6. Pi: ProcessOnly agent identification + OSC 9;4 lifecycle
	ak, ok := term_identify_agent_from_str("pi")
	testing.expect(t, ok)
	testing.expect_value(t, ak, Tui_Agent_Kind.Pi)
	ts_pi := term_session_create(80, 24, true)
	defer term_session_destroy(ts_pi)
	ts_pi.launch_agent = .Pi
	term_feed(ts_pi, transmute([]u8)string("\x1b]9;4;3\x07working"), 1.0)
	term_update_agent_and_status(ts_pi, 1.0)
	testing.expect_value(t, ts_pi.status, Term_Status.Working)
	term_feed(ts_pi, transmute([]u8)string("\x1b]9;4;0\x07"), 2.0)
	term_update_agent_and_status(ts_pi, 2.0)
	testing.expect_value(t, ts_pi.status, Term_Status.Done)

	// 7. Cline & Maki manifest coverage (all 22 manifests active!)
	ts_cline := term_session_create(80, 24, true)
	defer term_session_destroy(ts_cline)
	ts_cline.launch_agent = .Cline
	term_feed(ts_cline, transmute([]u8)string("Approve tool call?\r\n[y] approve  [n] deny"), 1.0)
	term_update_agent_and_status(ts_cline, 1.0)
	testing.expect_value(t, ts_cline.status, Term_Status.Needs_Attention)

	ts_maki := term_session_create(80, 24, true)
	defer term_session_destroy(ts_maki)
	ts_maki.launch_agent = .Maki
	term_feed(ts_maki, transmute([]u8)string(" ⠋ ⠙ [BUILD] model"), 1.0)
	term_update_agent_and_status(ts_maki, 1.0)
	testing.expect_value(t, ts_maki.status, Term_Status.Working)
}

@(test)
test_synchronized_output_2026_snapshot_and_timeout :: proc(t: ^testing.T) {
	ts := term_session_create(40, 10, true)
	defer term_session_destroy(ts)

	term_feed(ts, transmute([]u8)string("CommittedFrame"), 1.0)
	testing.expect_value(t, term_render_screen(ts).cells[0].ch, 'C')

	// Enter DECSET ?2026h, erase screen, write partial frame -> render screen MUST hold CommittedFrame!
	term_feed(ts, transmute([]u8)string("\x1b[?2026h\x1b[2J\x1b[HPartial"), 1.05)
	testing.expect(t, ts.sync_output)
	testing.expect_value(t, term_render_screen(ts).cells[0].ch, 'C')
	testing.expect_value(t, term_active_screen(ts).cells[0].ch, 'P')

	// Exit DECSET ?2026l -> render screen immediately commits Partial!
	term_feed(ts, transmute([]u8)string("\x1b[?2026l"), 1.08)
	testing.expect(t, !ts.sync_output)
	testing.expect_value(t, term_render_screen(ts).cells[0].ch, 'P')

	// Stalled ?2026h must auto-expire after TERM_SYNC_TIMEOUT_SEC (250ms)
	term_feed(ts, transmute([]u8)string("\x1b[?2026h\x1b[2J\x1b[HStalled"), 2.0)
	testing.expect(t, ts.sync_output)
	testing.expect(t, !term_flush_expired_sync(ts, 2.10))
	testing.expect(t, term_flush_expired_sync(ts, 2.30))
	testing.expect(t, !ts.sync_output)
	testing.expect_value(t, term_render_screen(ts).cells[0].ch, 'S')
}

@(test)
test_wide_char_and_combining_column_alignment :: proc(t: ^testing.T) {
	ts := term_session_create(20, 4, true)
	defer term_session_destroy(ts)

	// CJK double-width + combining mark + variation selector U+FE0F
	term_feed(ts, transmute([]u8)string("A中B⚠\uFE0F!e\u0301Z"), 1.0)
	sc := &ts.primary
	testing.expect_value(t, sc.cells[0].ch, 'A')
	testing.expect_value(t, sc.cells[1].ch, '中')
	testing.expect(t, sc.cells[1].wide_lead)
	testing.expect(t, sc.cells[2].wide_cont)
	testing.expect_value(t, sc.cells[3].ch, 'B')
	testing.expect_value(t, sc.cells[4].ch, '⚠')
	testing.expect_value(t, sc.cells[5].ch, '!')
	buf: [4]u8
	testing.expect_value(t, term_cell_text(ts, sc.cells[6].ch, &buf), "e\u0301") // the accent stays on its letter
	testing.expect_value(t, sc.cells[7].ch, 'Z')
	testing.expect_value(t, sc.cur_x, 8)

	// Overwriting continuation cell (col 2) must cleanly blank orphaned lead cell (col 1)!
	term_feed(ts, transmute([]u8)string("\x1b[1;3HX"), 1.1)
	testing.expect_value(t, sc.cells[1].ch, ' ')
	testing.expect(t, !sc.cells[1].wide_lead)
	testing.expect_value(t, sc.cells[2].ch, 'X')
}

@(test)
test_geometric_block_and_box_drawing_zero_seams :: proc(t: ^testing.T) {
	// Verify fractional cell_w (7.513) produces bit-for-bit identical touching edges across all columns & rows!
	ox: f32 = 14.0
	oy: f32 = 10.0
	cell_w: f32 = 7.513
	cell_h: f32 = 17.0

	for r in 0 ..< 5 {
		for c in 0 ..< 20 {
			cur := term_cell_bounds(ox, oy, cell_w, cell_h, c, r)
			right := term_cell_bounds(ox, oy, cell_w, cell_h, c + 1, r)
			below := term_cell_bounds(ox, oy, cell_w, cell_h, c, r + 1)
			testing.expect_value(t, cur.x1, right.x0)
			testing.expect_value(t, cur.y1, below.y0)
		}
	}

	// Render Claude mascot block elements + box-drawing borders into a Draw_List and verify seamless edges!
	quads: [512]Quad
	dl := Draw_List{quads = raw_data(quads[:]), cap = i32(len(quads))}
	fg := Color{0.85, 0.47, 0.34, 1.0}

	b00 := term_cell_bounds(ox, oy, cell_w, cell_h, 0, 0)
	b10 := term_cell_bounds(ox, oy, cell_w, cell_h, 1, 0)
	b01 := term_cell_bounds(ox, oy, cell_w, cell_h, 0, 1)

	testing.expect(t, term_draw_geometric_glyph(&dl, '█', b00, fg))
	testing.expect(t, term_draw_geometric_glyph(&dl, '█', b10, fg))
	testing.expect(t, term_draw_geometric_glyph(&dl, '█', b01, fg))

	// First 3 quads are the 3 full blocks: verify exact touching right/bottom edges with 0.0 gap!
	testing.expect_value(t, dl.count, i32(3))
	testing.expect_value(t, quads[0].x + quads[0].w, quads[1].x)
	testing.expect_value(t, quads[0].y + quads[0].h, quads[2].y)

	// Exercise ALL 32 block elements (U+2580..U+259F) and ALL 128 box-drawing chars (U+2500..U+257F)
	for r in rune(0x2500) ..= rune(0x259F) {
		dl.count = 0
		ok := term_draw_geometric_glyph(&dl, r, b00, fg)
		testing.expect(t, ok)
		testing.expect(t, dl.count > 0)
	}
}

@(test)
test_colon_sgr_decscusr_csi_ops_and_osc_extras :: proc(t: ^testing.T) {
	ts := term_session_create(40, 10, true)
	defer term_session_destroy(ts)

	// 1. Colon SGR truecolor (`38:2::r:g:b`), curly underline (`4:3`), underline color (`58:2::r:g:b`), hidden (`8`)
	term_feed(ts, transmute([]u8)string("\x1b[4:3;38:2::217:119:87;58:2::10:20:30mA\x1b[8mB\x1b[0m"), 1.0)
	c0 := term_cell_attrs(ts, ts.primary.cells[0])
	testing.expect_value(t, ts.primary.cells[0].ch, 'A')
	testing.expect_value(t, c0.fg, u32(0xD97757))
	testing.expect_value(t, c0.ul_style, Term_Underline_Style.Curly)
	testing.expect_value(t, c0.ul_color, u32(0x0A141E))
	testing.expect(t, (c0.flags & TERM_FLAG_UNDERLINE) != 0)
	testing.expect(t, (c0.flags & TERM_FLAG_ITALIC) == 0) // 4:3 must NOT leak 3 as italic!
	testing.expect(t, (term_cell_attrs(ts, ts.primary.cells[1]).flags & TERM_FLAG_HIDDEN) != 0)

	// 2. DECSCUSR cursor shapes
	term_feed(ts, transmute([]u8)string("\x1b[5 q"), 1.1)
	testing.expect_value(t, ts.cursor_shape, Term_Cursor_Shape.Bar)
	testing.expect(t, ts.cursor_blink)
	term_feed(ts, transmute([]u8)string("\x1b[4 q"), 1.2)
	testing.expect_value(t, ts.cursor_shape, Term_Cursor_Shape.Underline)
	testing.expect(t, !ts.cursor_blink)

	// 3. ICH (@), DCH (P), ECH (X), REP (b), IL (L), DL (M)
	term_feed(ts, transmute([]u8)string("\x1b[2J\x1b[HABCDE\x1b[1;3H\x1b[2@"), 1.3)
	// Row 0: A B _ _ C D E
	testing.expect_value(t, ts.primary.cells[0].ch, 'A')
	testing.expect_value(t, ts.primary.cells[2].ch, ' ')
	testing.expect_value(t, ts.primary.cells[4].ch, 'C')
	// DCH 2 at col 2 -> A B C D E
	term_feed(ts, transmute([]u8)string("\x1b[2P"), 1.4)
	testing.expect_value(t, ts.primary.cells[2].ch, 'C')
	// ECH 2 at col 2 -> A B _ _ E
	term_feed(ts, transmute([]u8)string("\x1b[2X"), 1.5)
	testing.expect_value(t, ts.primary.cells[2].ch, ' ')
	testing.expect_value(t, ts.primary.cells[4].ch, 'E')
	// REP 3 after 'Z' -> ZZZZ
	term_feed(ts, transmute([]u8)string("\x1b[2;1HZ\x1b[3b"), 1.6)
	row1 := ts.primary.cols
	testing.expect_value(t, ts.primary.cells[row1 + 0].ch, 'Z')
	testing.expect_value(t, ts.primary.cells[row1 + 3].ch, 'Z')

	// 4. OSC 7 percent decoding + OSC 8 per-cell hyperlink
	term_feed(ts, transmute([]u8)string("\x1b]7;file://mac/Users/giga/My%20Repo\x07\x1b[3;1H\x1b]8;;https://diri.dev\x07Link\x1b]8;;\x07"), 1.7)
	testing.expect_value(t, term_osc_cwd(ts), "/Users/giga/My Repo")
	url, ok_url := term_link_at_cell(ts, 1, 2)
	testing.expect(t, ok_url)
	testing.expect_value(t, url, "https://diri.dev")

	// 5. OSC 99 query `p=?` must NOT trigger unread notification
	ts.has_unread_notify = false
	term_feed(ts, transmute([]u8)string("\x1b]99;p=?;query\x07"), 1.8)
	testing.expect(t, !ts.has_unread_notify)
}

@(test)
test_keyboard_sgr_mouse_alt_scroll_and_selection :: proc(t: ^testing.T) {
	ts := term_session_create(40, 10, true)
	defer term_session_destroy(ts)

	// 1. Keyboard encoding parity with Diri 1.0 keys.rs
	buf: [64]u8
	// Shift+Enter -> `\x1b[13;2u`
	testing.expect_value(t, string(term_encode_key_event(ts, Event{key = .Enter, mods = MOD_SHIFT}, buf[:])), "\x1b[13;2u")
	// Alt+Enter -> `\x1b\r`
	testing.expect_value(t, string(term_encode_key_event(ts, Event{key = .Enter, mods = MOD_ALT}, buf[:])), "\x1b\r")
	// Option+Left -> `\x1b[1;3D`
	testing.expect_value(t, string(term_encode_key_event(ts, Event{key = .Left, mods = MOD_ALT}, buf[:])), "\x1b[1;3D")
	// Cmd+Backspace -> Ctrl+U (0x15)
	bs := term_encode_key_event(ts, Event{key = .Backspace, mods = MOD_CMD}, buf[:])
	testing.expect_value(t, len(bs), 1)
	testing.expect_value(t, bs[0], u8(0x15))
	// Ctrl+Space -> NUL (0x00)
	cs := term_encode_key_event(ts, Event{key = .Space, mods = MOD_CTRL}, buf[:])
	testing.expect_value(t, len(cs), 1)
	testing.expect_value(t, cs[0], u8(0x00))

	// 2. SGR Mouse encoding (?1000 + ?1006)
	term_feed(ts, transmute([]u8)string("\x1b[?1002h\x1b[?1006h"), 1.0)
	testing.expect_value(t, ts.mouse_tracking, Term_Mouse_Tracking.Button_Motion)
	testing.expect(t, ts.mouse_sgr)
	mp := term_encode_mouse_event(ts.mouse_tracking, ts.mouse_sgr, .Press, .Left, 0, 10, 5, buf[:])
	testing.expect_value(t, string(mp), "\x1b[<0;11;6M")
	mr := term_encode_mouse_event(ts.mouse_tracking, ts.mouse_sgr, .Release, .Left, 0, 10, 5, buf[:])
	testing.expect_value(t, string(mr), "\x1b[<0;11;6m")

	// 3. Alt-scroll (?1007)
	ts.app_cursor_keys = true
	as := term_encode_alt_scroll(ts, true, 2, buf[:])
	testing.expect_value(t, string(as), "\x1bOA\x1bOA")

	// 4. Selection: word selection & multi-row extraction
	term_feed(ts, transmute([]u8)string("hello ./src/main.odin:42 world\r\nsecond line"), 1.1)
	term_select_word(ts, 10, 0)
	testing.expect_value(t, term_extract_selected_text(ts), "./src/main.odin:42")
	term_select_line(ts, 1)
	testing.expect_value(t, term_extract_selected_text(ts), "second line")

	// 5. Light-mode truecolor readability contrast >= 4.5:1
	lbg := Color{0.97, 0.96, 0.94, 1.0}
	lfg := Color{0.14, 0.13, 0.11, 1.0}
	white := Color{1.0, 1.0, 1.0, 1.0}
	lifted := term_readable_light_fg(white, lbg, lfg)
	testing.expect(t, term_contrast_ratio(lifted, lbg) >= 4.5)
}

@(test)
test_resize_preservation_tabs_irm_and_scrollback_selection :: proc(t: ^testing.T) {
	ts := term_session_create(20, 6, true)
	defer term_session_destroy(ts)

	// 1. Insert Mode (SM 4 / RM 4) & CHT / CBT / HTS / TBC
	term_feed(ts, transmute([]u8)string("ABDE\x1b[1;3H\x1b[4hC\x1b[4l"), 1.0)
	testing.expect_value(t, ts.primary.cells[0].ch, 'A')
	testing.expect_value(t, ts.primary.cells[2].ch, 'C')
	testing.expect_value(t, ts.primary.cells[3].ch, 'D')
	testing.expect_value(t, ts.primary.cells[4].ch, 'E')

	// Tab forward (CHT) to col 8, then backward (CBT) to col 0
	term_feed(ts, transmute([]u8)string("\x1b[1;1H\x1b[1I"), 1.1)
	testing.expect_value(t, ts.primary.cur_x, 8)
	term_feed(ts, transmute([]u8)string("\x1b[1Z"), 1.2)
	testing.expect_value(t, ts.primary.cur_x, 0)

	// 2. Resize height shrink preserves bottom prompt/cursor by pushing top rows to scrollback!
	term_feed(ts, transmute([]u8)string("\x1b[2J\x1b[HRow0\r\nRow1\r\nRow2\r\nRow3\r\nRow4\r\nPrompt>"), 1.3)
	testing.expect_value(t, ts.primary.cur_y, 5)
	term_session_resize(ts, 20, 4)
	testing.expect_value(t, ts.primary.rows, 4)
	testing.expect_value(t, ts.primary.cur_y, 3)
	testing.expect_value(t, len(ts.sb_lines), 2)
	testing.expect_value(t, ts.sb_lines[0][0].ch, 'R')
	testing.expect_value(t, ts.sb_lines[0][3].ch, '0')
	testing.expect_value(t, ts.primary.cells[3 * ts.primary.cols + 0].ch, 'P')

	// 3. Selection crossing scrollback -> live grid seam!
	ts.scroll_offset = 1
	ts.selection = Term_Selection{
		active = true,
		anchor = Term_Sel_Point{row = 1, col = 0}, // scrollback row "Row1"
		head   = Term_Sel_Point{row = 2, col = 4}, // live row 0 "Row2"
	}
	testing.expect_value(t, term_extract_selected_text(ts), "Row1\nRow2")

	// 4. Resize height grow pulls scrollback lines back into primary screen!
	term_session_resize(ts, 20, 6)
	testing.expect_value(t, ts.primary.rows, 6)
	testing.expect_value(t, len(ts.sb_lines), 0)
	testing.expect_value(t, ts.primary.cells[0].ch, 'R')
	testing.expect_value(t, ts.primary.cells[3].ch, '0')
	testing.expect_value(t, ts.primary.cells[5 * ts.primary.cols + 0].ch, 'P')
}

@(test)
test_command_click_link_focus :: proc(t: ^testing.T) {
	testing.expect(t, !link_opens_in_background(0))
	testing.expect(t, !link_opens_in_background(MOD_CTRL))
	testing.expect(t, link_opens_in_background(MOD_CMD) == (ODIN_OS == .Darwin))
}

@(test)
test_term_link_span_and_hover_detection :: proc(t: ^testing.T) {
	ts := term_session_create(80, 12, true)
	defer term_session_destroy(ts)

	term_feed(ts, transmute([]u8)string(
		"https://google.com\r\n" +
		"See (https://diri.sh/docs). and www.example.com/guide!\r\n" +
		"Wiki https://en.wikipedia.org/wiki/Odin_(lang) and (https://x.test/a_(b))\r\n" +
		"[Release notes](https://github.com/cristicretu/diri) url=\"https://a.test/p\"\r\n" +
		"Bare https:// and www. are not links\r\n" +
		"\x1b]8;;https://github.com/cristicretu/diri/issues/1372\x1b\\Issue #1372 (hover)\x1b]8;;\x1b\\\r\n" +
		"\x1b]8;;https://diri.sh\x1b\\https://diri.sh\x1b]8;;\x1b\\",
	))

	// Row 0: plain URL at col 0
	u0, s0, ok0 := term_link_span_at_cell(ts, 4, 0)
	testing.expect(t, ok0)
	testing.expect_value(t, u0, "https://google.com")
	testing.expect_value(t, s0.col_start, 0)
	testing.expect_value(t, s0.col_end, 18)
	testing.expect(t, !s0.is_osc8)
	testing.expect_value(t, term_link_tooltip_label(ts, u0, s0), "Open link")

	// Row 1: surrounding punctuation excluded from span and hover
	_, _, ok_lparen := term_link_span_at_cell(ts, 4, 1) // '('
	_, _, ok_rparen := term_link_span_at_cell(ts, 25, 1) // ')'
	_, _, ok_dot := term_link_span_at_cell(ts, 26, 1) // '.'
	testing.expect(t, !ok_lparen && !ok_rparen && !ok_dot)
	u1, s1, ok1 := term_link_span_at_cell(ts, 10, 1)
	testing.expect(t, ok1)
	testing.expect_value(t, u1, "https://diri.sh/docs")
	testing.expect_value(t, s1.col_start, 5)
	testing.expect_value(t, s1.col_end, 25)

	uw, sw, okw := term_link_span_at_cell(ts, 36, 1)
	testing.expect(t, okw)
	testing.expect_value(t, uw, "https://www.example.com/guide")
	testing.expect_value(t, sw.col_start, 32)
	testing.expect_value(t, sw.col_end, 53)

	// Row 2: balanced parentheses inside URLs preserved, outer wrapper stripped
	u2a, _, ok2a := term_link_span_at_cell(ts, 12, 2)
	testing.expect(t, ok2a)
	testing.expect_value(t, u2a, "https://en.wikipedia.org/wiki/Odin_(lang)")
	u2b, _, ok2b := term_link_span_at_cell(ts, 60, 2)
	testing.expect(t, ok2b)
	testing.expect_value(t, u2b, "https://x.test/a_(b)")

	// Row 3: markdown link and quoted attribute highlight only the URL
	_, _, ok_md_lbl := term_link_span_at_cell(ts, 4, 3) // inside "Release"
	testing.expect(t, !ok_md_lbl)
	u3a, s3a, ok3a := term_link_span_at_cell(ts, 20, 3)
	testing.expect(t, ok3a)
	testing.expect_value(t, u3a, "https://github.com/cristicretu/diri")
	testing.expect_value(t, s3a.col_start, 16)
	testing.expect_value(t, s3a.col_end, 51)
	u3b, s3b, ok3b := term_link_span_at_cell(ts, 62, 3)
	testing.expect(t, ok3b)
	testing.expect_value(t, u3b, "https://a.test/p")
	testing.expect_value(t, s3b.col_start, 58)
	testing.expect_value(t, s3b.col_end, 74)

	// Row 4: bare scheme / bare www. rejected
	_, _, ok_bare_http := term_link_span_at_cell(ts, 7, 4)
	_, _, ok_bare_www := term_link_span_at_cell(ts, 19, 4)
	testing.expect(t, !ok_bare_http && !ok_bare_www)

	// Row 5: OSC 8 hyperlink spans spaces and tooltip shows target URL
	u5, s5, ok5 := term_link_span_at_cell(ts, 6, 5) // space inside "Issue #1372 (hover)"
	testing.expect(t, ok5 && s5.is_osc8)
	testing.expect_value(t, u5, "https://github.com/cristicretu/diri/issues/1372")
	testing.expect_value(t, s5.col_start, 0)
	testing.expect_value(t, s5.col_end, 19)
	testing.expect_value(t, term_link_tooltip_label(ts, u5, s5), "https://github.com/cristicretu/diri/issues/1372")

	// Row 6: OSC 8 whose text equals its URL shows "Open link" instead of repeating the URL
	u6, s6, ok6 := term_link_span_at_cell(ts, 3, 6)
	testing.expect(t, ok6 && s6.is_osc8)
	testing.expect_value(t, term_link_tooltip_label(ts, u6, s6), "Open link")

	// Strict hover lookup: left/top padding margins never clamp onto col 0 / row 0
	vp := Rect{0, 0, 700, 260}
	m := term_compute_viewport_metrics(vp)
	_, _, _, ok_margin_l := term_hover_link_at_pos(ts, vp, m.ox - 4.0, m.oy + m.cell_h * 0.5)
	_, _, _, ok_margin_t := term_hover_link_at_pos(ts, vp, m.ox + m.cell_w * 2.0, m.oy - 4.0)
	testing.expect(t, !ok_margin_l && !ok_margin_t)
	uh, _, vr, ok_hit := term_hover_link_at_pos(ts, vp, m.ox + m.cell_w * 2.5, m.oy + m.cell_h * 0.5)
	testing.expect(t, ok_hit && vr == 0)
	testing.expect_value(t, uh, "https://google.com")

	// Dragging a selection suppresses hover link highlight
	ts.selection.dragging = true
	_, _, _, ok_drag := term_hover_link_at_pos(ts, vp, m.ox + m.cell_w * 2.5, m.oy + m.cell_h * 0.5)
	testing.expect(t, !ok_drag)
	ts.selection.dragging = false
}

@(test)
test_term_draw_link_hover_quads :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	ts := term_session_create(50, 4, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string("Plain: https://google.com ok"))
	ts.cursor_visible = false

	th := theme_build(.Neutral, true, false)
	link_col := theme_tok(&th, .Link)
	cap: i32
	quads := diri_os_headless_quad_buf(&cap)
	vp := Rect{8, 8, 500, 120}
	m := term_compute_viewport_metrics(vp)

	col_eq :: proc(q: Quad, c: Color) -> bool {
		return abs(q.r - c[0]) < 0.02 && abs(q.g - c[1]) < 0.02 && abs(q.b - c[2]) < 0.02
	}

	// Unhovered: no link-colored text or underline quads.
	dl0 := Draw_List{quads = quads, cap = cap, count = 0}
	_ = draw_terminal_pane(&dl0, ts, vp, true, &th, 0)
	unhov_link_quads := 0
	for i in 0 ..< dl0.count {
		if col_eq(quads[i], link_col) do unhov_link_quads += 1
	}
	testing.expect_value(t, unhov_link_quads, 0)

	// Hovered over "https://google.com" (cols 7..25): link-colored text + 1px solid underline quad.
	hx := m.ox + m.cell_w * 12.5
	hy := m.oy + m.cell_h * 0.5
	dl1 := Draw_List{quads = quads, cap = cap, count = 0}
	_ = draw_terminal_pane(&dl1, ts, vp, true, &th, 0, nil, hx, hy)
	has_link_text, has_link_ul := false, false
	for i in 0 ..< dl1.count {
		q := quads[i]
		if !col_eq(q, link_col) do continue
		if q.kind == 1 do has_link_text = true
		if q.kind == 0 && q.h <= 1.5 && q.w >= m.cell_w * 17.0 do has_link_ul = true
	}
	testing.expect(t, has_link_text, "expected hovered URL glyphs in theme link color")
	testing.expect(t, has_link_ul, "expected hovered URL solid underline spanning the link")
}

@(test)
test_term_link_hover_visual :: proc(t: ^testing.T) {
	png, has_png := os.lookup_env("DIRI_TERM_LINK_PNG", context.allocator)
	if !has_png do return
	defer delete(png)

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved_fam := strings.clone(term_font_family())
	saved_pt := g_term_font_pt
	defer {
		term_font_set_family(saved_fam)
		delete(saved_fam)
		term_font_set(saved_pt)
	}
	_ = os.make_directory_all(png)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	cap: i32
	quads := diri_os_headless_quad_buf(&cap)

	ts := term_session_create(66, 9, true)
	defer term_session_destroy(ts)
	sample :=
		"\x1b[90m$\x1b[0m curl -sI https://google.com\r\n" +
		"  Plain URL:  https://google.com\r\n" +
		"  Wrapped:    See (https://diri.sh/docs) for details.\r\n" +
		"  Markdown:   [Release notes](https://github.com/cristicretu/diri)\r\n" +
		"  OSC 8 link: \x1b]8;;https://github.com/cristicretu/diri/issues/1372\x1b\\Issue #1372 (hover feedback)\x1b]8;;\x1b\\\r\n" +
		"  Local:      http://localhost:5173/settings"
	term_feed(ts, transmute([]u8)sample)
	ts.cursor_visible = false

	term_font_set(14)
	term_font_set_family("")

	tw, th_h := f32(620), f32(196)
	vp := Rect{8, 8, tw - 16, th_h - 16}
	m := term_compute_viewport_metrics(vp)

	render_state :: proc(quads: [^]Quad, cap: i32, ts: ^Term_Session, vp: Rect, tw, th_h: f32, dark: bool, hx, hy: f32, show_tip: bool, out_path: cstring) {
		th := theme_build(.Neutral, dark, false)
		tbg := surface_color(&th, 1); tbg[3] = 1
		g_tip = {}
		dl := Draw_List{quads = quads, cap = cap, count = 0}
		draw_rect(&dl, Rect{0, 0, tw, th_h}, tbg, 0)
		tip_frame_begin(hx, hy)
		_ = draw_terminal_pane(&dl, ts, vp, true, &th, 0, nil, hx, hy)
		if show_tip {
			_ = tip_frame_end(0.0, 1.0 / 60, false)
			_ = tip_frame_end(TIP_DELAY + 0.05, 1.0 / 60, false)
			for _ in 0 ..< 30 do _ = tip_frame_end(TIP_DELAY + 0.5, 1.0 / 60, false)
			draw_tip(&dl, tw, th_h, &th)
		}
		_ = diri_os_headless_render_png(out_path, dl.count, tw, th_h, &tbg[0])
	}

	for dark in ([2]bool{true, false}) {
		tag := dark ? "dark" : "light"
		// 1. Plain URL hovered ("https://google.com" on row 1) with tooltip
		render_state(quads, cap, ts, vp, tw, th_h, dark, m.ox + m.cell_w * 20.5, m.oy + m.cell_h * 1.5, true, fmt.ctprintf("%s/hover-plain-%s.png", png, tag))
		// 2. OSC 8 hyperlink hovered ("Issue #1372 (hover feedback)" on row 4) with destination tooltip
		render_state(quads, cap, ts, vp, tw, th_h, dark, m.ox + m.cell_w * 24.5, m.oy + m.cell_h * 4.5, true, fmt.ctprintf("%s/hover-osc8-%s.png", png, tag))
		// 3. Markdown URL hovered ("https://github.com/cristicretu/diri" on row 3, without tooltip)
		render_state(quads, cap, ts, vp, tw, th_h, dark, m.ox + m.cell_w * 36.5, m.oy + m.cell_h * 3.5, false, fmt.ctprintf("%s/hover-markdown-%s.png", png, tag))
	}
}

@(test)
test_term_run_clip_w_widens_non_ascii_into_blank :: proc(t: ^testing.T) {
	cw := f32(8.4)
	row := [4]Term_Cell{
		{ch = '⛁'},
		{ch = ' '},
		{ch = '⛀'},
		{ch = 'A'},
	}
	// U+26C1 `⛁` followed by space widens to 2 cells so fallback symbols aren't clipped.
	testing.expect_value(t, term_run_clip_w(row[:], 0, 1, '⛁', 0, cw, 200, cw), cw * 2.0)
	// Followed by an occupied cell ('A'): stays 1 cell so it doesn't bleed onto the neighbor.
	testing.expect_value(t, term_run_clip_w(row[:], 2, 3, '⛀', cw * 2, cw * 3, 200, cw), cw)
	// Followed by NUL empty cell: widens to 2 cells.
	row_nul := [2]Term_Cell{{ch = '⛶'}, {ch = 0}}
	testing.expect_value(t, term_run_clip_w(row_nul[:], 0, 1, '⛶', 0, cw, 200, cw), cw * 2.0)
	// PUA Nerd Font icon followed by space: still widens to 2 cells.
	row_pua := [2]Term_Cell{{ch = 0xF07B}, {ch = ' '}}
	testing.expect_value(t, term_run_clip_w(row_pua[:], 0, 1, 0xF07B, 0, cw, 200, cw), cw * 2.0)
	// At the last column: no blank cell to spill into, stays 1 cell.
	testing.expect_value(t, term_run_clip_w(row[:1], 0, 1, '⛁', 0, cw, 200, cw), cw)
	// Clamped to viewport right edge when less than 2 cells remain.
	testing.expect_value(t, term_run_clip_w(row[:], 0, 1, '⛁', 100, 100 + cw, 112, cw), f32(12))
	// Followed by a wide continuation cell: never widens.
	row_cont := [2]Term_Cell{{ch = '⛁'}, {ch = 0, meta = {wide_cont = true}}}
	testing.expect_value(t, term_run_clip_w(row_cont[:], 0, 1, '⛁', 0, cw, 200, cw), cw)
	// Plain ASCII stays at its run width.
	row_ascii := [3]Term_Cell{{ch = 'A'}, {ch = ' '}, {ch = 'B'}}
	testing.expect_value(t, term_run_clip_w(row_ascii[:], 0, 1, 'A', 0, cw, 200, cw), cw)
	testing.expect_value(t, term_run_clip_w(row_ascii[:], 0, 2, 'A', 0, cw * 2, 200, cw), cw * 2)
}

@(test)
test_term_draw_symbol_clip_quads :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	ts := term_session_create(40, 4, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string("⛁ System\r\n⛁A"))
	ts.cursor_visible = false

	th := theme_build(.Neutral, true, false)
	cap: i32
	quads := diri_os_headless_quad_buf(&cap)
	dl := Draw_List{quads = quads, cap = cap, count = 0}
	vp := Rect{8, 8, 400, 120}
	_ = draw_terminal_pane(&dl, ts, vp, true, &th, 0)

	m := term_compute_viewport_metrics(vp)
	// Row 0 col 0 (`⛁ `): its glyph quad's clip box must extend past 1 cell width.
	// Row 1 col 0 (`⛁A`): its glyph quad's clip box must stay within 1 cell width.
	found_wide, found_tight := false, false
	for i in 0 ..< dl.count {
		q := quads[i]
		if q.kind != 1 do continue // text glyph quad
		if q.clip_x >= m.ox - 1.5 && q.clip_x <= m.ox + 1.5 {
			if q.clip_w >= m.cell_w * 1.8 do found_wide = true
			if q.clip_w <= m.cell_w + 1.5 do found_tight = true
		}
	}
	testing.expect(t, found_wide, "expected `⛁ ` clip box to widen into following blank cell")
	testing.expect(t, found_tight, "expected `⛁A` clip box to stay within 1 cell")
}

@(test)
test_term_symbol_clip_visual :: proc(t: ^testing.T) {
	png, has_png := os.lookup_env("DIRI_TERM_SYMBOL_PNG", context.allocator)
	if !has_png do return
	defer delete(png)

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved_fam := strings.clone(term_font_family())
	saved_pt := g_term_font_pt
	defer {
		term_font_set_family(saved_fam)
		delete(saved_fam)
		term_font_set(saved_pt)
	}
	_ = os.make_directory_all(png)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	cap: i32
	quads := diri_os_headless_quad_buf(&cap)

	// Recreate Claude Code's /context grid & legend (U+26C0 ⛀, U+26C1 ⛁, U+26F6 ⛶, U+26DD ⛝).
	ts := term_session_create(66, 15, true)
	defer term_session_destroy(ts)
	sample :=
		"  \x1b[1mContext usage\x1b[0m\r\n" +
		"  \x1b[38;2;150;150;158m⛀ ⛁ ⛁ ⛁ \x1b[38;2;90;175;125m⛀ \x1b[38;2;205;125;95m⛀ \x1b[38;2;225;185;70m⛁ \x1b[38;2;130;125;185m⛁ ⛁ ⛁\x1b[0m   Opus 5.5\r\n" +
		"  \x1b[38;2;130;125;185m⛁ ⛁ \x1b[38;2;140;140;148m⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶\x1b[0m   \x1b[90mclaude-opus-5-5\x1b[0m\r\n" +
		"  \x1b[38;2;140;140;148m⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶\x1b[0m   \x1b[90m41.3k/400k tokens (10%)\x1b[0m\r\n" +
		"  \x1b[38;2;140;140;148m⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶\x1b[0m\r\n" +
		"  \x1b[38;2;140;140;148m⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶\x1b[0m   \x1b[90mEstimated tokens by category\x1b[0m\r\n" +
		"  \x1b[38;2;140;140;148m⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶\x1b[0m   \x1b[38;2;150;150;158m⛁\x1b[0m \x1b[1mSystem prompt:\x1b[0m \x1b[90m2.7k (0.7%)\x1b[0m\r\n" +
		"  \x1b[38;2;140;140;148m⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶\x1b[0m   \x1b[38;2;150;150;158m⛁\x1b[0m \x1b[1mSystem tools:\x1b[0m \x1b[90m10.8k (3%)\x1b[0m\r\n" +
		"  \x1b[38;2;140;140;148m⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶\x1b[0m   \x1b[38;2;90;175;125m⛁\x1b[0m \x1b[1mMCP server instructions:\x1b[0m \x1b[90m215 (0.1%)\x1b[0m\r\n" +
		"  \x1b[38;2;140;140;148m⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶\x1b[0m   \x1b[38;2;205;125;95m⛁\x1b[0m \x1b[1mMemory files:\x1b[0m \x1b[90m928 (0.2%)\x1b[0m\r\n" +
		"  \x1b[38;2;140;140;148m⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶\x1b[0m   \x1b[38;2;225;185;70m⛁\x1b[0m \x1b[1mSkills:\x1b[0m \x1b[90m4.9k (1%)\x1b[0m\r\n" +
		"  \x1b[38;2;140;140;148m⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶ ⛶\x1b[0m   \x1b[38;2;130;125;185m⛁\x1b[0m \x1b[1mMessages:\x1b[0m \x1b[90m21.7k (5%)\x1b[0m\r\n" +
		"  \x1b[38;2;140;140;148m⛶ ⛶ ⛝ ⛝ ⛝ ⛝ ⛝ ⛝ ⛝ ⛝\x1b[0m   \x1b[38;2;140;140;148m⛶\x1b[0m \x1b[1mFree space:\x1b[0m \x1b[90m325.7k (81%)\x1b[0m\r\n" +
		"                        \x1b[38;2;140;140;148m⛝\x1b[0m \x1b[90mAutocompact buffer: 33k (8%)\x1b[0m"
	term_feed(ts, transmute([]u8)sample)
	ts.cursor_visible = false

	term_font_set(14)
	term_font_set_family("")

	tw, th_h := f32(580), f32(310)
	for dark in ([2]bool{true, false}) {
		th := theme_build(.Neutral, dark, false)
		tbg := surface_color(&th, 1); tbg[3] = 1
		dl := Draw_List{quads = quads, cap = cap, count = 0}
		draw_rect(&dl, Rect{0, 0, tw, th_h}, tbg, 0)
		_ = draw_terminal_pane(&dl, ts, Rect{8, 8, tw - 16, th_h - 16}, true, &th, 0)
		tag := dark ? "dark" : "light"
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/context-%s.png", png, tag), dl.count, tw, th_h, &tbg[0])
	}
}

@(test)
test_chunk_ends_mid_update_classifier :: proc(t: ^testing.T) {
	// Positive cases: cursor backtracks, erases, hide-cursor, split escapes / UTF-8, trailing SGR after backtrack.
	positives := []string{
		"\b",
		"abc\b",
		"\b\b\b",
		"\r",
		"line\r",
		"\r\x1b[36m",
		"\b\x1b[0m\x1b[1m",
		"\x1b[2K",
		"\x1b[0K",
		"\x1b[K",
		"\x1b[2J",
		"\x1b[H",
		"\x1b[1;1H",
		"\x1b[1G",
		"\x1b[3D",
		"\x1b[2A",
		"\x1b[2A\x1b[0G\x1b[0K",
		"\x1b[?25l",
		"\x1bM",
		"\x1b",
		"\x1b[",
		"\x1b[12",
		"\x1b[38;2;255",
	}
	for s in positives {
		testing.expectf(t, term_chunk_ends_mid_update(transmute([]u8)s), "expected mid-update for %q", s)
	}
	// Incomplete UTF-8 (2-, 3-, and 4-byte sequences cut short)
	testing.expect(t, term_chunk_ends_mid_update([]u8{0xC3}), "2-byte lead only")
	testing.expect(t, term_chunk_ends_mid_update([]u8{'\b', 0xE2}), "3-byte lead only")
	testing.expect(t, term_chunk_ends_mid_update([]u8{0xE2, 0xA0}), "3-byte lead + 1 cont")
	testing.expect(t, term_chunk_ends_mid_update([]u8{0xF0, 0x9F, 0x98}), "4-byte lead + 2 cont")

	// Negative cases: normal text, complete UTF-8, newlines, standalone SGR, show-cursor, ?2026l, non-home CUP.
	negatives := []string{
		"",
		"Running Gradle task 'assembleRelease'...  ⣷",
		"⠟",
		"😀",
		"done\r\n",
		"\x1b[0m",
		"\x1b[32mhello\x1b[0m",
		"\x1b[?25h",
		"\x1b[?2026l",
		"\x1b[24;10H",
		"foo[12",
		"hello 123",
	}
	for s in negatives {
		testing.expectf(t, !term_chunk_ends_mid_update(transmute([]u8)s), "expected settled for %q", s)
	}
}

@(test)
test_implicit_sync_prevents_spinner_cursor_jump :: proc(t: ^testing.T) {
	ts := term_session_create(80, 10, true)
	defer term_session_destroy(ts)

	// Initial Flutter Gradle spinner line: braille at col 42, cursor parked at col 43.
	prefix := "Running Gradle task 'assembleRelease'...  "
	term_feed_live(ts, transmute([]u8)fmt.tprintf("%s⣷", prefix), 1.0)
	testing.expect(t, !ts.implicit_sync)
	testing.expect_value(t, term_render_screen(ts).cur_x, len(prefix) + 1)
	testing.expect_value(t, term_render_screen(ts).cells[len(prefix)].ch, '⣷')

	// Write #1: Flutter AnsiSpinner sends `\b` in its own write() syscall.
	term_feed_live(ts, transmute([]u8)string("\b"), 1.100)
	testing.expect(t, ts.implicit_sync, "split \\b must hold previous clean frame")
	// Active screen moved back to col 42, but rendered screen MUST keep cursor at col 43 with old glyph!
	testing.expect_value(t, term_active_screen(ts).cur_x, len(prefix))
	testing.expect_value(t, term_render_screen(ts).cur_x, len(prefix) + 1)
	testing.expect_value(t, term_render_screen(ts).cells[len(prefix)].ch, '⣷')

	// Write #2 (30 us later): Flutter sends the next braille glyph `⠟`.
	term_feed_live(ts, transmute([]u8)string("⠟"), 1.10003)
	testing.expect(t, !ts.implicit_sync, "replacement glyph must commit immediately")
	testing.expect_value(t, term_render_screen(ts).cur_x, len(prefix) + 1)
	testing.expect_value(t, term_render_screen(ts).cells[len(prefix)].ch, '⠟')

	// Split UTF-8 spinner write (`\b\xe2` then `\xa0\xbf` for `⠿` = U+283F):
	term_feed_live(ts, []u8{'\b', 0xE2}, 1.200)
	testing.expect(t, ts.implicit_sync, "split UTF-8 after \\b stays held")
	testing.expect_value(t, term_render_screen(ts).cur_x, len(prefix) + 1)
	testing.expect_value(t, term_render_screen(ts).cells[len(prefix)].ch, '⠟')
	term_feed_live(ts, []u8{0xA0, 0xBF}, 1.20005)
	testing.expect(t, !ts.implicit_sync, "completed UTF-8 commits immediately")
	testing.expect_value(t, term_render_screen(ts).cur_x, len(prefix) + 1)
	testing.expect_value(t, term_render_screen(ts).cells[len(prefix)].ch, '⠿')
}

@(test)
test_implicit_sync_gradle_erase_timeout_and_user_input_bypass :: proc(t: ^testing.T) {
	ts := term_session_create(80, 10, true)
	defer term_session_destroy(ts)

	// 1. Gradle multi-write line rewrite: `\r\x1b[0K` -> `\x1b[32m` (SGR only) -> new text + `\x1b[0m`.
	term_feed_live(ts, transmute([]u8)string("> Task :app:compileDebugKotlin"), 2.0)
	term_feed_live(ts, transmute([]u8)string("\r\x1b[0K"), 2.100)
	testing.expect(t, ts.implicit_sync)
	testing.expect_value(t, term_render_screen(ts).cells[0].ch, '>')

	// SGR-only chunk must NOT flash the erased blank line!
	term_feed_live(ts, transmute([]u8)string("\x1b[32m"), 2.101)
	testing.expect(t, ts.implicit_sync, "SGR-only chunk must not release erased line")
	testing.expect_value(t, term_render_screen(ts).cells[0].ch, '>')

	// Replacement text commits immediately (even though it ends in `\x1b[0m`).
	term_feed_live(ts, transmute([]u8)string("> Task :app:assembleRelease\x1b[0m"), 2.102)
	testing.expect(t, !ts.implicit_sync)
	testing.expect_value(t, term_render_screen(ts).cells[12].ch, 'a')

	// 2. Standalone `\b` with no follow-up write must auto-expire at TERM_IMPLICIT_SYNC_SEC (24 ms).
	cur_before := term_active_screen(ts).cur_x
	term_feed_live(ts, transmute([]u8)string("\b"), 3.000)
	testing.expect(t, ts.implicit_sync)
	testing.expect(t, !term_flush_expired_sync(ts, 3.010))
	testing.expect(t, ts.implicit_sync)
	testing.expect(t, term_flush_expired_sync(ts, 3.030))
	testing.expect(t, !ts.implicit_sync)
	testing.expect_value(t, term_render_screen(ts).cur_x, cur_before - 1)

	// 3. Recent user input (Backspace / Left Arrow) bypasses implicit_sync with 0 ms delay!
	ts.last_user_input_sec = 4.000
	term_feed_live(ts, transmute([]u8)string("\b \b"), 4.002)
	testing.expect(t, !ts.implicit_sync, "recent user keystroke must not be delayed")

	// 4. Explicit DECSET ?2026h arriving during implicit_sync preserves the original clean snapshot.
	term_feed_live(ts, transmute([]u8)string("\r\nCleanLine"), 5.000)
	term_feed_live(ts, transmute([]u8)string("\r\x1b[2K"), 5.100)
	testing.expect(t, ts.implicit_sync)
	term_feed_live(ts, transmute([]u8)string("\x1b[?2026hPartial"), 5.105)
	testing.expect(t, ts.sync_output && !ts.implicit_sync)
	testing.expect_value(t, term_render_screen(ts).cells[1 * 80].ch, 'C') // still holds CleanLine!
	term_feed_live(ts, transmute([]u8)string("\x1b[?2026l"), 5.110)
	testing.expect(t, !ts.sync_output && !ts.implicit_sync)
	testing.expect_value(t, term_render_screen(ts).cells[1 * 80].ch, 'P')
}

@(test)
test_implicit_sync_visual :: proc(t: ^testing.T) {
	png, has_png := os.lookup_env("DIRI_IMPLICIT_SYNC_PNG", context.allocator)
	if !has_png do return
	defer delete(png)

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved_fam := strings.clone(term_font_family())
	saved_pt := g_term_font_pt
	defer {
		term_font_set_family(saved_fam)
		delete(saved_fam)
		term_font_set(saved_pt)
	}
	_ = os.make_directory_all(png)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	cap: i32
	quads := diri_os_headless_quad_buf(&cap)
	term_font_set(14)
	term_font_set_family("")

	render_term :: proc(quads: [^]Quad, cap: i32, ts: ^Term_Session, tw, th_h: f32, dark: bool, path: cstring) {
		th := theme_build(.Neutral, dark, false)
		tbg := surface_color(&th, 1); tbg[3] = 1
		dl := Draw_List{quads = quads, cap = cap, count = 0}
		draw_rect(&dl, Rect{0, 0, tw, th_h}, tbg, 0)
		_ = draw_terminal_pane(&dl, ts, Rect{10, 6, tw - 20, th_h - 12}, true, &th, 0)
		_ = diri_os_headless_render_png(path, dl.count, tw, th_h, &tbg[0])
	}

	// ── 1. Flutter/Gradle braille spinner (`Running Gradle task 'assembleRelease'...`) ──
	// Exact split-write sequence from Flutter's AnsiSpinner: write("\b"), then write(next_braille).
	tw, th_h := f32(540), f32(68)
	ts_main := term_session_create(60, 4, true)
	ts_branch := term_session_create(60, 4, true)
	defer { term_session_destroy(ts_main); term_session_destroy(ts_branch) }

	intro := "$ flutter build apk --release\r\nRunning Gradle task 'assembleRelease'...        "
	spinner := []string{"⣤", "⣦", "⣶", "⣷", "⣿", "⡿", "⠿", "⠛", "⠟", "⠏", "⠇", "⠄"}
	term_feed(ts_main, transmute([]u8)fmt.tprintf("%s%s", intro, spinner[0]), 1.0)
	term_feed_live(ts_branch, transmute([]u8)fmt.tprintf("%s%s", intro, spinner[0]), 1.0)

	// 4-frame strip of a single split-write spinner tick (before, +0.02ms after `\b`, +0.05ms after `⣦`, +100ms next `⣶`).
	render_term(quads, cap, ts_main, tw, th_h, true, fmt.ctprintf("%s/strip-main-00.png", png))
	render_term(quads, cap, ts_branch, tw, th_h, true, fmt.ctprintf("%s/strip-branch-00.png", png))

	term_feed(ts_main, transmute([]u8)string("\b"), 1.10002)
	term_feed_live(ts_branch, transmute([]u8)string("\b"), 1.10002)
	render_term(quads, cap, ts_main, tw, th_h, true, fmt.ctprintf("%s/strip-main-01.png", png))
	render_term(quads, cap, ts_branch, tw, th_h, true, fmt.ctprintf("%s/strip-branch-01.png", png))
	// Light-theme before/after stills at the exact mid-`\b` moment.
	render_term(quads, cap, ts_main, tw, th_h, false, fmt.ctprintf("%s/spinner-main-light.png", png))
	render_term(quads, cap, ts_branch, tw, th_h, false, fmt.ctprintf("%s/spinner-branch-light.png", png))

	term_feed(ts_main, transmute([]u8)spinner[1], 1.10005)
	term_feed_live(ts_branch, transmute([]u8)spinner[1], 1.10005)
	render_term(quads, cap, ts_main, tw, th_h, true, fmt.ctprintf("%s/strip-main-02.png", png))
	render_term(quads, cap, ts_branch, tw, th_h, true, fmt.ctprintf("%s/strip-branch-02.png", png))

	term_feed(ts_main, transmute([]u8)string("\b"), 1.20002)
	term_feed_live(ts_branch, transmute([]u8)string("\b"), 1.20002)
	term_feed(ts_main, transmute([]u8)spinner[2], 1.20005)
	term_feed_live(ts_branch, transmute([]u8)spinner[2], 1.20005)
	render_term(quads, cap, ts_main, tw, th_h, true, fmt.ctprintf("%s/strip-main-03.png", png))
	render_term(quads, cap, ts_branch, tw, th_h, true, fmt.ctprintf("%s/strip-branch-03.png", png))

	// Animation sequence: 10 ticks (~1.0s at 30fps = 30 frames), ticks 1, 3, 5, 7, 9 split across a render boundary.
	ts_m2 := term_session_create(60, 4, true)
	ts_b2 := term_session_create(60, 4, true)
	defer { term_session_destroy(ts_m2); term_session_destroy(ts_b2) }
	term_feed(ts_m2, transmute([]u8)fmt.tprintf("%s%s", intro, spinner[0]), 2.0)
	term_feed_live(ts_b2, transmute([]u8)fmt.tprintf("%s%s", intro, spinner[0]), 2.0)

	f_idx := 0
	for tick in 0 ..< 10 {
		t_base := 2.1 + f64(tick) * 0.1
		ch := spinner[(tick + 1) % len(spinner)]
		split := (tick % 2 == 1)
		// 2 settled frames before this tick transitions
		for _ in 0 ..< 2 {
			render_term(quads, cap, ts_m2, tw, th_h, true, fmt.ctprintf("%s/seq-main-%02d.png", png, f_idx))
			render_term(quads, cap, ts_b2, tw, th_h, true, fmt.ctprintf("%s/seq-branch-%02d.png", png, f_idx))
			f_idx += 1
		}
		if split {
			// Frame renders right in the gap after write("\b") and before write(next_braille).
			term_feed(ts_m2, transmute([]u8)string("\b"), t_base)
			term_feed_live(ts_b2, transmute([]u8)string("\b"), t_base)
			render_term(quads, cap, ts_m2, tw, th_h, true, fmt.ctprintf("%s/seq-main-%02d.png", png, f_idx))
			render_term(quads, cap, ts_b2, tw, th_h, true, fmt.ctprintf("%s/seq-branch-%02d.png", png, f_idx))
			f_idx += 1
			term_feed(ts_m2, transmute([]u8)ch, t_base + 0.00004)
			term_feed_live(ts_b2, transmute([]u8)ch, t_base + 0.00004)
		} else {
			term_feed(ts_m2, transmute([]u8)string("\b"), t_base)
			term_feed_live(ts_b2, transmute([]u8)string("\b"), t_base)
			term_feed(ts_m2, transmute([]u8)ch, t_base + 0.00004)
			term_feed_live(ts_b2, transmute([]u8)ch, t_base + 0.00004)
			render_term(quads, cap, ts_m2, tw, th_h, true, fmt.ctprintf("%s/seq-main-%02d.png", png, f_idx))
			render_term(quads, cap, ts_b2, tw, th_h, true, fmt.ctprintf("%s/seq-branch-%02d.png", png, f_idx))
			f_idx += 1
		}
	}

	// ── 2. Gradle RichConsole multi-write erase (`\r\x1b[0K` -> `\x1b[32m` before replacement text) ──
	ts_gm := term_session_create(60, 4, true)
	ts_gb := term_session_create(60, 4, true)
	defer { term_session_destroy(ts_gm); term_session_destroy(ts_gb) }
	g_init := "$ ./gradlew assembleRelease\r\n\x1b[32m> Task :app:compileReleaseKotlin\x1b[0m"
	term_feed(ts_gm, transmute([]u8)g_init, 3.0)
	term_feed_live(ts_gb, transmute([]u8)g_init, 3.0)
	// First draw settles viewport dimensions (like a live open pane before the next task update).
	render_term(quads, cap, ts_gm, tw, th_h, true, fmt.ctprintf("%s/gradle-init-dark.png", png))
	render_term(quads, cap, ts_gb, tw, th_h, true, fmt.ctprintf("%s/gradle-init-branch-dark.png", png))
	// Write #1 + #2: carriage return + erase-to-EOL + SGR color (replacement task name arrives next).
	term_feed(ts_gm, transmute([]u8)string("\r\x1b[0K"), 3.100)
	term_feed_live(ts_gb, transmute([]u8)string("\r\x1b[0K"), 3.100)
	term_feed(ts_gm, transmute([]u8)string("\x1b[32m"), 3.10002)
	term_feed_live(ts_gb, transmute([]u8)string("\x1b[32m"), 3.10002)
	render_term(quads, cap, ts_gm, tw, th_h, true, fmt.ctprintf("%s/gradle-main-dark.png", png))
	render_term(quads, cap, ts_gb, tw, th_h, true, fmt.ctprintf("%s/gradle-branch-dark.png", png))
	render_term(quads, cap, ts_gm, tw, th_h, false, fmt.ctprintf("%s/gradle-main-light.png", png))
	render_term(quads, cap, ts_gb, tw, th_h, false, fmt.ctprintf("%s/gradle-branch-light.png", png))
}
