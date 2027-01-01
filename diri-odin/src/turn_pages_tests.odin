package diri

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(test)
test_turn_pages_words :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	v, r := tp_describe("Run the export tests and check lint", true)
	testing.expect_value(t, v, "Running")
	testing.expect_value(t, r, "the export tests and checking lint")
	v, r = tp_describe("Run the export tests", false)
	testing.expect_value(t, v, "Ran")
	v, r = tp_describe("pnpm test --filter api", true)
	testing.expect(t, v == "" && r == "pnpm test --filter api", "a command stays as it is")

	Case :: struct {tail, want: string, bad: bool}
	for c in ([]Case{
		{" Test Files  6 passed (6)\n      Tests  42 passed (42)\n   Duration  9.7s", "42 passed", false},
		{"Tests:       1 failed, 41 passed, 42 total\nTime: 3 s", "1 of 42 failed", true},
		{"test result: ok. 12 passed; 0 failed; 0 ignored", "12 passed", false},
		{"====== 3 failed, 9 passed in 0.12s ======", "3 of 12 failed", true},
		{"Done in 4s", "", false},
		{"the build passed", "", false},
	}) {
		got, bad := tp_test_result(c.tail)
		testing.expectf(t, got == c.want && bad == c.bad, "%q: %q %v", c.tail, got, bad)
	}
	testing.expect_value(t, tp_strip_line_no("    12→const a = 1"), "const a = 1")
	testing.expect_value(t, tp_strip_line_no("2024 was a year"), "2024 was a year")
}

@(private = "file")
tt_thread :: proc() -> ^Store_Thread {
	return &g_app.client.state.threads[store_find_thread(&g_app.client.state, "s-a")]
}

@(private = "file")
tt_changed :: proc() {
	g_app.client.dirty_version += 1
	sync_app_from_daemon(&g_app)
}

@(private = "file")
tt_step :: proc(label: string, kind: Step_Kind, status: Step_Status, d: Tool_Detail, ago_ms: i64 = 0) -> int {
	th := tt_thread()
	mi := len(th.messages) - 1
	m := &th.messages[mi]
	si := len(m.steps)
	meta := Step_Meta{kind = kind, status = status, add = d.add, del = d.del}
	_ = msg_step_append(m, label, meta)
	dd := d
	dd.msg_idx, dd.step_idx, dd.kind, dd.status = mi, si, kind, status
	dd.started_ms = live_now_ms() - ago_ms
	tool_detail_upsert(th.id, dd)
	tt_changed()
	return si
}

@(private = "file")
tt_end :: proc(si: int, status: Step_Status, out: string, dur: i64 = 0) {
	th := tt_thread()
	mi := len(th.messages) - 1
	m := &th.messages[mi]
	meta := m.step_meta[si]
	meta.status = status
	msg_step_meta_set(m, si, meta)
	tool_detail_upsert(th.id, {msg_idx = mi, step_idx = si, status = status, output = out, duration_ms = dur, exit_code = status == .Failed ? 1 : 0, has_exit = true})
	tt_changed()
}

@(private = "file")
tt_begin :: proc(prompt: string) {
	th := tt_thread()
	append(&th.messages, Store_Message{from_user = true, text = strings.clone(prompt), model_id = strings.clone("claude-opus-5-5"), started_at = diri_now_unix()})
	th.running = true
	tt_changed()
}

@(private = "file")
tt_reply :: proc(ago: i64 = 0) {
	th := tt_thread()
	append(&th.messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), started_at = diri_now_unix() - ago})
	tt_changed()
}

@(private = "file")
tt_say :: proc(s: string) {
	th := tt_thread()
	store_message_append_text(&th.messages[len(th.messages) - 1], s)
	tt_changed()
}

@(private = "file")
tt_finish :: proc(secs: int) {
	th := tt_thread()
	th.messages[len(th.messages) - 1].worked_secs = secs
	th.running = false
	tt_changed()
}

// Where the first word of the last reply is drawn.
@(private = "file")
tt_text_at :: proc(word: string) -> [2]f32 {
	wi := &g_app.words_wi
	#reverse for &r in wi.runs[:wi.run_count] do if strings.has_prefix(r.text, word) do return {r.r.x, r.r.y}
	return {}
}

@(private = "file")
tt_move :: proc(x, y: f32) {sc_frame(Event{kind = .Mouse_Move, x = x, y = y})}

@(private = "file")
tt_click :: proc(x, y: f32) {
	tt_move(x, y)
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
}

// As tall as a closed page gets without its words, which the line above says.
@(private = "file")
TT_BARE_H :: TP_PAGE_H - TP_BODY_Y + TP_BARE_Y

@(private = "file")
TT_FILE :: `     1→import { query } from './db'
     2→
     3→const SIZE = 500
     4→
     5→export async function exportRows(rows: Row[], opts: Options) {
     6→  const columns = opts.columns ?? defaultColumns(rows)
     7→  const out: string[] = []
     8→  for (const row of rows) {
     9→    out.push(columns.map((c) => cell(row[c.key])).join(','))
    10→  }
    11→  return out.join('\n')
    12→}
    13→
    14→// Everything below runs once per file.
    15→export function header(columns: Column[]) {
    16→  return columns.map((c) => c.title).join(',')
    17→}
    18→
    19→export function fileName(opts: Options) {
    20→  return opts.name + '.csv'
    21→}
`

// A whole turn through the real app_frame (headless Metal): each step is a page in one place, a page
// brought to the front stays there, and nothing moves when the answer takes the pages' place.
// DIRI_PAGES_PNG=<dir> also writes the frames.
@(test)
test_turn_pages_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/turn-pages-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a") // what another test's steps left
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}
	light, _ := os.lookup_env("DIRI_PAGES_LIGHT", context.temp_allocator)
	if len(light) > 0 do g_app.dark_mode = false

	tt_begin("Exports over 10,000 rows time out for two customers. Find out why and fix it.")
	sc_settle()
	th := tt_thread()
	testing.expect(t, turn_pages_on(th, len(th.messages)), "a page stands where the reply will be")
	sc_shot("01-thinking")

	tt_reply(4)
	sc_settle(3)
	r1 := tt_step("Read src/export.ts", .Read, .Running, {tool_name = "Read", file_path = "/w/src/export.ts"})
	tt_end(r1, .Done, TT_FILE, 40)
	r2 := tt_step("Read src/batch.ts", .Read, .Running, {tool_name = "Read", file_path = "/w/src/batch.ts"})
	tt_end(r2, .Done, TT_FILE, 40)
	sc_settle(50)
	sc_shot("02-reading")
	testing.expect_value(t, turn_pages_test_front_h(), TT_BARE_H)

	// A picture that was read has no lines: the line above says its name and the file before it stays. A page is
	// as tall as what it shows, waits a moment before it gets shorter, and never waits to get taller.
	pic := tt_step("Read shot.png", .Read, .Running, {tool_name = "Read", file_path = "/w/shot.png"})
	tt_end(pic, .Done, "", 40)
	sc_settle(10)
	testing.expect_value(t, turn_pages_test_front_h(), TT_BARE_H)
	sc_settle(60)
	sc_shot("02b-picture")
	testing.expect_value(t, turn_pages_test_front_h(), TT_BARE_H)
	testing.expect(t, !turn_pages_moving(), "and then it rests")
	one := tt_step("Check the branch", .Command, .Running, {tool_name = "Bash", command = "git branch --show-current"})
	sc_settle(40)
	sc_shot("02c-command")
	tt_end(one, .Done, "faster-exports", 200)
	sc_settle(60)
	sc_shot("02d-one-line")
	testing.expect_value(t, turn_pages_test_front_h(), 2 * TP_LINE_H + TP_BARE_Y)

	c0 := tt_step("Run the export tests", .Command, .Running, {tool_name = "Bash", command = "pnpm vitest run test/export.test.ts"}, 14_000)
	tt_end(c0, .Failed, " RUN  v3.1.2\n\n x exports 50,000 rows in time\n\n Tests  1 failed, 41 passed (42)", 14_000)
	say := tt_step("The rows are sorted again for every batch, so the time grows with the square of the row count.", .Narration, .Done, {tool_name = "Narration", output = "The rows are sorted again for every batch."})
	_ = say
	e := tt_step("Edited src/batch.ts", .Edit, .Running, {tool_name = "Edit", file_path = "/w/src/batch.ts", old_text = "export async function batchOf(rows) {\n  const sorted = sortRows(rows, opts.by)\n  return sorted\n}", new_text = "export async function batchOf(rows) {\n  if (!opts.sorted) rows = sortR"})
	sc_settle(20)
	sc_shot("03-writing")
	tool_detail_upsert("s-a", {msg_idx = len(th.messages) - 1, step_idx = e, new_text = "export async function batchOf(rows) {\n  if (!opts.sorted) rows = sortRows(rows, opts.by)\n  return rows\n}", add = 2, del = 2, status = .Done})
	tt_end(e, .Done, "ok", 900)

	long := tt_step("Time the export with 50,000 rows", .Command, .Running, {tool_name = "Bash", command = "node scripts/time-export.mjs --rows 50000"}, 23_000)
	two := tt_step("Run the whole suite", .Command, .Running, {tool_name = "Bash", command = "pnpm vitest run"}, 9_000)
	sc_settle(30)
	sc_shot("04-two-at-once")

	// Over the edges the pages slide apart; a click brings one forward and it stays.
	pr := turn_pages_test_pile()
	// Rushing up across the edges leaves them closed; resting there opens them, and a slip off keeps them open.
	for k in 0 ..< 14 { // 840 points a second
		tt_move(pr.x + 200, pr.y + pr.h + 60 - f32(k) * 14)
		testing.expectf(t, abs(turn_pages_test_pile().h - pr.h) < 0.5, "crossing the edges moved the pile: %.1f -> %.1f", pr.h, turn_pages_test_pile().h)
	}
	for _ in 0 ..< 20 {
		sc_settle(1)
		testing.expect(t, abs(turn_pages_test_pile().h - pr.h) < 0.5, "and nothing opens afterwards")
	}
	tt_move(pr.x + 200, pr.y + turn_pages_test_front_h() + 6)
	sc_settle(30)
	open_h := turn_pages_test_pile().h
	testing.expectf(t, open_h > pr.h + 40, "resting on the edges opens them: %.1f -> %.1f", pr.h, open_h)
	tt_move(pr.x + 200, pr.y + 40)
	sc_settle(3)
	tt_move(pr.x + 200, pr.y + turn_pages_test_front_h() + 6)
	sc_settle(12)
	testing.expect(t, abs(turn_pages_test_pile().h - open_h) < 0.5, "slipping off for an instant keeps them open")
	sc_shot("05-spread")
	pr = turn_pages_test_pile()
	tool_detail_upsert("s-b", {msg_idx = 0, step_idx = 0, output = "another agent at work", status = .Running})
	sc_frame()
	testing.expect(t, !turn_pages_moving(), "what another chat does moves nothing here")
	key0 := turn_pages_test_front()
	tt_click(pr.x + 200, pr.y + turn_pages_test_front_h() + 4.5 * TP_FOOT_H)
	tt_move(40, 300)
	sc_settle(40)
	key1 := turn_pages_test_front()
	testing.expectf(t, key1 != key0, "the page clicked is in front (%d, %d)", key0, key1)
	sc_shot("06-pinned")
	sc_key(.Escape)
	sc_settle(20)
	testing.expect(t, turn_pages_test_front() == key0, "Esc goes back to the live page")

	tt_end(two, .Done, " Test Files  6 passed (6)\n      Tests  42 passed (42)\n   Duration  9.74s", 9_000)
	tt_end(long, .Done, "50000 rows in 6.1 s", 24_000)
	tt_say("The export no longer times out: 50,000 rows take 6.1 s.")
	sc_settle(60)
	sc_shot("07-answer-starts")
	tt_say("\n\nEvery batch sorted all the rows again. Now `exportRows` sorts them once and each batch takes its slice, in `batch.ts`.\n\nAll 42 tests pass.")
	sc_settle(90)
	sc_shot("08-answer")
	at0 := tt_text_at("longer")
	testing.expect(t, at0.y > 0, "the answer is on screen")
	tt_finish(102)
	for i in 0 ..< 40 {
		sc_frame()
		if i == 5 do sc_shot("09-finishing")
		at := tt_text_at("longer")
		testing.expectf(t, abs(at.x - at0.x) < 0.01 && abs(at.y - at0.y) < 0.6, "frame %d: the answer moved from %v to %v", i, at0, at)
		if testing.failed(t) do break
	}
	testing.expect(t, !turn_pages_moving(), "at rest once the turn is over")
	sc_shot("10-done")

	// Under the answer on hover: Copy and the time. Everything else is in the right-click menu.
	tt_move(at0.x + 4, at0.y + 9)
	sc_settle(40)
	sc_shot("23-hover-row")
	if testing.expect_value(t, g_msg_act.hit_count, 2) {
		testing.expect_value(t, g_msg_act.hits[0].act, Msg_Action.Copy)
		testing.expect_value(t, g_msg_act.hits[1].act, Msg_Action.Time)
		tr := g_msg_act.hits[1].r
		acts: [8]Msg_Action
		n := msg_actions_ctx_entries(&g_app, g_msg_act.hits[0].mi, &acts)
		for want in ([?]Msg_Action{.Copy, .Retry, .Fork, .Reply, .Read_Aloud}) {
			testing.expectf(t, slice.contains(acts[:n], want), "%v is in the right-click menu", want)
		}
		tt_move(tr.x + 10, tr.y + 12)
		sc_settle(60)
		sc_shot("24-hover-time")
	}
	tt_move(40, 300)
	sc_settle(40)

	// The answer's numbers and files have a page behind them.
	p42 := tt_text_at("42")
	tt_move(p42.x + 8, p42.y + 9)
	sc_settle(40)
	sc_shot("11-proof")
	testing.expect(t, turn_pages_test_proof() > 0, "42 shows the run it came from")
	tt_move(40, 300)
	sc_settle(40)

	sc_key(.Left)
	sc_settle(30)
	sc_shot("12-leaf")
	testing.expect(t, turn_pages_test_front() >= 0, "← turns to the page before")
	sc_key(.Escape)
	sc_settle(30)
	testing.expect(t, tt_text_at("longer") == at0 || abs(tt_text_at("longer").y - at0.y) < 0.6, "and the answer is back where it was")

	// Stopped: the pages stay.
	tt_begin("Push it")
	tt_reply(20)
	_ = tt_step("Push the branch", .Command, .Running, {tool_name = "Bash", command = "git push -u origin faster-exports"}, 12_000)
	sc_settle(40)
	th = tt_thread()
	append(&th.tool_approvals, Tool_Approval{id = strings.clone("ap-1"), tool = strings.clone("Bash"), title = strings.clone("Run a command"), detail = strings.clone("git push -u origin faster-exports"), preview = strings.clone("git push -u origin faster-exports"), rule_label = strings.clone("git push")})
	tt_changed()
	for i in 0 ..< 40 {
		sc_frame()
		if i == 9 || i == 15 do sc_shot(fmt.tprintf("13-to-card-%d", i))
	}
	sc_shot("14-waiting")
	clear(&th.tool_approvals)
	tt_changed()
	for i in 0 ..< 40 {
		sc_frame()
		if i == 10 do sc_shot("15-from-card")
	}
	turn_retry_ingest("s-a", live_now_ms() + 9000)
	sc_settle(30)
	sc_shot("16-lost")
	turn_retry_over()
	store_message_append_text(&th.messages[len(th.messages) - 1], TURN_STOPPED_TEXT)
	tt_finish(22)
	sc_settle(40)
	sc_shot("17-stopped")
	testing.expect(t, turn_pages_on(th, len(th.messages) - 1), "a stopped turn keeps its pages")

	// The same in a chat long enough to scroll: the end is in view and the words still don't move.
	tt_begin("And the changelog?")
	tt_reply(5)
	_ = tt_step("Read CHANGELOG.md", .Read, .Done, {tool_name = "Read", file_path = "/w/CHANGELOG.md", output = TT_FILE})
	for k in 0 ..< 9 {
		tt_say(k == 0 ? "Zebra starts here and goes on for a while, so that the chat is longer than the window." : "\n\nAnother paragraph that takes a line or two of the answer, because long answers are where the view follows the end.")
		sc_settle(20)
	}
	sc_settle(60)
	was := tt_text_at("Zebra")
	testing.expect(t, was.y != 0 && g_app.chat_scroll.offset > 1, "the chat scrolls")
	tt_finish(9)
	for i in 0 ..< 40 {
		sc_frame()
		at := tt_text_at("Zebra")
		testing.expectf(t, abs(at.y - was.y) < 0.6, "long chat, frame %d: moved from %v to %v", i, was, at)
		if testing.failed(t) do break
	}
	// What the person answered is a page of its own, and nothing is left under the reply.
	tt_begin("Handle the large files too")
	tt_reply(30)
	_ = tt_step("Read src/export.ts", .Read, .Done, {tool_name = "Read", file_path = "/w/src/export.ts", output = TT_FILE})
	q := tt_step("Using AskUserQuestion", .Other, .Running, {tool_name = "AskUserQuestion"})
	tt_end(q, .Done, "Answered")
	no := tt_step("Push the branch", .Command, .Running, {tool_name = "Bash", command = "git push -u origin faster-exports"})
	th = tt_thread()
	am := &th.messages[len(th.messages) - 1]
	append(&am.asked, Message_Ask_Answer{header = strings.clone("Run git status"), answer = strings.clone("Allowed"), approval = true})
	append(&am.asked, Message_Ask_Answer{header = strings.clone("Large files"), question = strings.clone("What should a file over 500,000 rows do?"), answer = strings.clone("Split it"), step = q + 1})
	append(&am.asked, Message_Ask_Answer{header = strings.clone("Run git push"), answer = strings.clone("Denied: not yet"), denied = true, approval = true})
	tt_end(no, .Denied, "Denied: not yet")
	sc_settle(60)
	sc_shot("19-denied")
	testing.expect_value(t, ask_answered_rows(nil, am, 0, 0, 400, nil, .EN, true), f32(0)) // the pages say it
	testing.expect(t, ask_answered_rows(nil, am, 0, 0, 400, nil, .EN, false) == 2 * ASK_ROW_H + 8, "a split shows the answer and the refusal, not what was allowed")
	testing.expect_value(t, ask_label_steps(am, am.steps[:], nil, .EN)[q], "You answered Split it")
	testing.expect_value(t, ask_label_steps(am, am.steps[:], nil, .EN)[no], "Didn't push the branch")
	sc_key(.Left)
	sc_settle(30)
	sc_shot("20-answered")
	testing.expect_value(t, turn_pages_test_front(), q)
	sc_key(.Escape)
	tt_say("Files over 500,000 rows are split now. I left the push to you.")
	sc_settle(40)
	tt_finish(31)
	sc_settle(40)
	sc_shot("21-answered-done")
	th = tt_thread()
	am = &th.messages[len(th.messages) - 1]
	am.steps_expanded, am.steps_user_toggled = true, true
	chat_height_ui_rev_bump()
	tt_changed()
	sc_settle(40)
	sc_shot("22-answered-open")

	sc_shot("18-long-done")

	// What the agent says between steps is there once and whole, however long.
	tt_begin("Make the icon feel like glass")
	tt_reply(40)
	SAID :: "Good call. The current version is a flat drawing that ignores what macOS 27 gives icons: layers of glass, light and real depth. I'll look at how Apple's own icons are drawn on this Mac, then rebuild the ribbon from glass layers. "
	_ = tt_step(SAID, .Narration, .Done, {tool_name = "Narration", output = SAID})
	sc_settle(60)
	sc_shot("60-said")
	short := turn_pages_test_front_h()
	_ = tt_step(SAID + SAID + SAID, .Narration, .Done, {tool_name = "Narration", output = SAID + SAID + SAID})
	sc_settle(60)
	sc_shot("61-said-long")
	testing.expectf(t, turn_pages_test_front_h() > max(TP_PAGE_H, short + 60), "all of a long one shows: %.1f, then %.1f", short, turn_pages_test_front_h())
	pr = turn_pages_test_pile()
	tt_move(pr.x + 200, pr.y + 20)
	sc_settle(5)
	testing.expect_value(t, turn_pages_test_more(), Rect{})

	// A card that holds more than it shows says so under the pointer, and opens and closes there.
	out := tt_step("List the icon's layers", .Command, .Running, {tool_name = "Bash", command = "for f in Assets/*.icon; do echo $f; ls $f; done"})
	tt_end(out, .Done, "Back.svg\nGlow.svg\nRibbon.svg\nShade.svg\nLight.svg\nEdge.svg\nicon.json", 900)
	tt_move(40, 300)
	sc_settle(60)
	testing.expect_value(t, turn_pages_test_more(), Rect{})
	pr = turn_pages_test_pile()
	tt_move(pr.x + 200, pr.y + 20)
	sc_settle(5)
	more := turn_pages_test_more()
	sc_shot("62-more")
	if testing.expect(t, more.w > 0, "Show more is there") {
		closed := turn_pages_test_front_h()
		tt_click(more.x + 10, more.y + 10)
		sc_settle(40)
		tt_move(pr.x + 200, pr.y + 20)
		sc_settle(5)
		sc_shot("63-less")
		testing.expectf(t, turn_pages_test_front_h() > closed, "it opened: %.1f -> %.1f", closed, turn_pages_test_front_h())
		more = turn_pages_test_more()
		testing.expect(t, more.w > 0, "Show less is there")
		tt_click(more.x + 10, more.y + 10)
		sc_settle(60)
		testing.expect_value(t, turn_pages_test_front_h(), closed)
	}
	tt_finish(40)

	// A picture named from the session's folder has all of its place while the answer is being written.
	_ = os.make_directory_all(fmt.tprintf("%s/shots", home))
	icon, _ := os.read_entire_file(#directory + "/../assets/icon.png", context.temp_allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/shots/icon.png", home), icon)
	tt_begin("Show me the icon")
	tt_reply(3)
	tt_say("Here it is:\n\n![](shots/icon.png)")
	shown: Rect
	for _ in 0 ..< 200 {
		sc_frame()
		for lk in g_app.words_wi.links[:g_app.words_wi.link_count] do if lk.image.w > 0 do shown = lk.image
		if shown.h > 0 do break
		time.sleep(5 * time.Millisecond) // it loads
	}
	sc_settle(60)
	sc_shot("64-picture-live")
	testing.expectf(t, shown.h > 0 && turn_pages_test_front_h() > shown.h, "the page (%.0f) holds its picture (%.0f)", turn_pages_test_front_h(), shown.h)
	tt_finish(9)
	sc_settle(40)
	sc_shot("65-picture-done")
}

// A step ends as the service ends it: what it made is kept (step_media.odin).
@(private = "file")
tt_keep :: proc(si: int, home: string) {
	_ = step_media_keep("s-a", home, true, len(tt_thread().messages) - 1, si)
	tt_changed()
}

// Pictures load in the background: until every one on screen has.
@(private = "file")
tt_loaded :: proc(si: int) {
	for _ in 0 ..< 400 {
		sc_frame()
		done := true
		for p in tt_media(si) { // read again: a frame clears what the last one made
			w, h, u0, v0, u1, v1: f32
			if diri_os_image_slot(strings.clone_to_cstring(p, context.temp_allocator), &w, &h, &u0, &v0, &u1, &v1) == 0 do done = false
		}
		if done do break
		time.sleep(5 * time.Millisecond)
	}
	sc_settle(60)
}

@(private = "file")
tt_media :: proc(si: int) -> []string {
	d, _ := tool_detail_get("s-a", len(tt_thread().messages) - 1, si)
	return d.images[:]
}

// A step's pictures stand at the right of its page, as they were when it ended, and at the end of its row
// behind "Worked for". DIRI_STEP_ART=<dir> has better ones than the app's icon.
@(test)
test_step_media_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_tool_dir_test_mu) // where the copies go
	defer sync.mutex_unlock(&g_tool_dir_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/step-media-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/shots", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	art_dir, has_art := os.lookup_env("DIRI_STEP_ART", context.allocator)
	defer if has_art do delete(art_dir)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a")
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}
	light, _ := os.lookup_env("DIRI_PAGES_LIGHT", context.temp_allocator)
	if len(light) > 0 do g_app.dark_mode = false

	put :: proc(home, art_dir, art, name: string) -> string {
		src := len(art_dir) > 0 ? fmt.tprintf("%s/%s", art_dir, art) : #directory + "/../assets/icon.png"
		b, _ := os.read_entire_file(src, context.temp_allocator)
		to := fmt.tprintf("%s/shots/%s", home, name)
		_ = os.write_entire_file(to, b)
		return to
	}

	tt_begin("The calendar on the booking page is cut off when it shows two months. Fix it, check it on a phone too, and record picking dates.")
	tt_reply(17)
	s1 := tt_step("Take a picture of the booking page", .Command, .Running, {tool_name = "Bash", command = "node scripts/shot.mjs /booking --out shots/booking.jpg"})
	sc_settle(20)
	put(home, art_dir, "v1.jpg", "booking.jpg")
	tt_end(s1, .Done, "shots/booking.jpg", 900)
	tt_keep(s1, home)
	testing.expect_value(t, len(tt_media(s1)), 1)
	for i in 0 ..< 8 {
		sc_frame()
		sc_shot(fmt.tprintf("70-comes-%d", i))
	}
	tt_loaded(s1)
	sc_shot("71-made")
	testing.expect_value(t, turn_pages_test_front_h(), TP_PAGE_H)
	testing.expect(t, !turn_pages_moving(), "it rests")
	pr := turn_pages_test_pile()
	at := [2]f32{pr.x + pr.w - 30, pr.y + 40}
	testing.expect(t, zoom_thumb_at(at.x, at.y) != nil, "a picture is at the page's right edge")
	testing.expect(t, zoom_thumb_at(pr.x + 60, pr.y + 40) == nil, "and the words at its left")

	r1 := tt_step("Read booking.jpg", .Read, .Running, {tool_name = "Read", file_path = fmt.tprintf("%s/shots/booking.jpg", home)})
	tt_end(r1, .Done, "", 40)
	tt_keep(r1, home)
	tt_loaded(r1)
	sc_shot("72-read")
	testing.expect_value(t, turn_pages_test_front_h(), TP_PAGE_H)

	// The same file, written again: this step shows the new one, the first keeps its own.
	e := tt_step("Edited calendar.css", .Edit, .Running, {tool_name = "Edit", file_path = "/w/calendar.css", old_text = ".month {\n  width: 300px;\n}", new_text = ".month {\n  flex: 1;\n}", add = 1, del = 1})
	tt_end(e, .Done, "ok", 300)
	time.sleep(20 * time.Millisecond)
	s2 := tt_step("Take a picture of the booking page", .Command, .Running, {tool_name = "Bash", command = "node scripts/shot.mjs /booking --out shots/booking.jpg --selected"})
	put(home, art_dir, "v3.jpg", "booking.jpg")
	tt_end(s2, .Done, "shots/booking.jpg", 900)
	tt_keep(s2, home)
	tt_loaded(s2)
	sc_shot("73-again")
	testing.expect(t, tt_media(s1)[0] != tt_media(s2)[0], "each step has its own")

	// A click opens it over the chat; the page behind stays as it is. The arrows go through the reply's.
	pr = turn_pages_test_pile()
	front := turn_pages_test_front()
	when ODIN_OS == .Darwin {
		x, y := pr.x + pr.w - 30, pr.y + 40
		sc_frame(Event{kind = .Mouse_Down, x = x, y = y})
		file := diri_media_drag_path(x + 5, y)
		testing.expect(t, file != nil && string(file) == tt_media(s2)[0], "dragging the step takes its own saved version")
		testing.expect(t, !zoom_is_open() && turn_pages_test_front() == front)
	}
	tt_click(pr.x + pr.w - 30, pr.y + 40)
	testing.expect(t, zoom_is_open(), "a click opens the picture")
	testing.expectf(t, len(g_zoom.list) == 2, "%v", g_zoom.list[:]) // the one that was made and then read is the same
	sc_settle(60)
	sc_shot("74-large")
	sc_key(.Escape)
	sc_settle(60)
	testing.expect(t, !zoom_is_open() && turn_pages_test_front() == front && turn_pages_test_front_h() == TP_PAGE_H, "and Esc goes back")

	two := tt_step("Take pictures at 390 and 768 wide", .Command, .Running, {tool_name = "Bash", command = "node scripts/shot.mjs /booking --width 390,768"})
	put(home, art_dir, "w390.jpg", "booking-390.jpg")
	put(home, art_dir, "w768.jpg", "booking-768.jpg")
	tt_end(two, .Done, "shots/booking-390.jpg\nshots/booking-768.jpg", 1400)
	tt_keep(two, home)
	tt_loaded(two)
	sc_shot("75-two")
	testing.expect_value(t, len(tt_media(two)), 2)

	tests := tt_step("Run the booking tests", .Command, .Running, {tool_name = "Bash", command = "pnpm vitest run booking"})
	tt_end(tests, .Done, "Tests  24 passed (24)", 3000)
	tt_keep(tests, home)
	if has_art {
		vid := tt_step("Record picking dates", .Command, .Running, {tool_name = "Bash", command = "node scripts/record.mjs /booking --out shots/booking.mp4"})
		put(home, art_dir, "booking.mp4", "booking.mp4")
		tt_end(vid, .Done, "shots/booking.mp4", 6000)
		tt_keep(vid, home)
		tt_loaded(vid)
		sc_shot("76-video")
	}

	// Picked and opened, a long one: its picture grows with it.
	long := tt_step("Take a picture of the tall page", .Command, .Running, {tool_name = "Bash", command = "node scripts/shot.mjs /booking \\\n  --out shots/tall.jpg \\\n  --full-page"})
	put(home, art_dir, "v2.jpg", "tall.jpg")
	tt_end(long, .Done, "opening /booking\nwaiting for fonts\nwaiting for images\nscrolling\nstitching 8 parts\nchecking the size\nwriting\nshots/tall.jpg\ndone in 1.4 s\nclosing\nbye\nok", 1400)
	tt_keep(long, home)
	tt_loaded(long)
	sc_shot("77-long")
	pr = turn_pages_test_pile()
	tt_click(pr.x + 60, pr.y + 40)
	sc_settle(60)
	sc_shot("78-long-open")
	testing.expect(t, turn_pages_test_front_h() > TP_PAGE_H + 60, "a click on the words opens the page")
	sc_key(.Escape)

	tt_say("The calendar on the booking page fits its card again, on a phone and a tablet too.\n\nAll 24 booking tests pass.")
	tt_finish(52)
	sc_settle(90)
	head := g_app.steps_hits[g_app.steps_hit_count - 1].toggle_r
	tt_click(head.x + 20, head.y + 10)
	tt_move(900, 620)
	sc_settle(60)
	sc_shot("80-worked-for")
	_, row := turn_open_test_rows(s1)
	testing.expectf(t, zoom_thumb_at(row.x + row.w - 30, row.y + row.h * 0.5) != nil, "the first step still has its picture: %v", tt_media(s1))
	_, row = turn_open_test_rows(s2)
	testing.expect(t, zoom_thumb_at(row.x + row.w - 30, row.y + row.h * 0.5) != nil, "a small one at the end of its row")
	_, row = turn_open_test_rows(tests)
	testing.expect(t, zoom_thumb_at(row.x + row.w - 30, row.y + row.h * 0.5) == nil, "none where there is none")
	_, row = turn_open_test_rows(s2)
	tt_click(row.x + 60, row.y + row.h * 0.5)
	for i in 0 ..< 6 {
		sc_frame()
		sc_shot(fmt.tprintf("81-opens-%d", i))
	}
	tt_move(900, 620)
	sc_settle(60)
	sc_shot("82-row-open")
	_, row = turn_open_test_rows(s2) // the chat moved up to make room
	testing.expect(t, zoom_thumb_at(row.x + row.w - 30, row.y + row.h * 0.5) == nil, "the small one gives way to")
	testing.expect(t, zoom_thumb_at(row.x + row.w - 30, row.y + row.h + 60) != nil, "the picture beside what the step said")
}

// What there is no room for, and what isn't there.
@(test)
test_step_media_worst_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_tool_dir_test_mu) // where the copies go
	defer sync.mutex_unlock(&g_tool_dir_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/step-worst-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/shots", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	art_dir, has_art := os.lookup_env("DIRI_STEP_ART", context.allocator)
	defer if has_art do delete(art_dir)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a")
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}
	light, _ := os.lookup_env("DIRI_PAGES_LIGHT", context.temp_allocator)
	if len(light) > 0 do g_app.dark_mode = false
	put :: proc(home, art_dir, art, name: string) {
		src := len(art_dir) > 0 ? fmt.tprintf("%s/%s", art_dir, art) : #directory + "/../assets/icon.png"
		b, _ := os.read_entire_file(src, context.temp_allocator)
		_ = os.write_entire_file(fmt.tprintf("%s/shots/%s", home, name), b)
	}

	tt_begin("Check every page of the site")
	tt_reply(30)
	many := tt_step("Take a picture of every page", .Command, .Running, {tool_name = "Bash", command = "node scripts/shot.mjs --all --out shots --wait-for-fonts --wait-for-images --scale 2 --theme light"})
	out := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 12 {
		put(home, art_dir, i % 3 == 0 ? "v1.jpg" : i % 3 == 1 ? "w768.jpg" : "v3.jpg", fmt.tprintf("page-%02d.jpg", i + 1))
		fmt.sbprintf(&out, "shots/page-%02d.jpg\n", i + 1)
	}
	tt_end(many, .Done, strings.to_string(out), 9000)
	tt_keep(many, home)
	testing.expect_value(t, len(tt_media(many)), 12)
	tt_loaded(many)
	sc_shot("90-many")
	pr := turn_pages_test_pile()
	n := 0
	for th in g_zoom.prev[:g_zoom.prev_n] do if th.r.y >= pr.y && th.r.y < pr.y + 20 do n += 1
	testing.expectf(t, n >= 2 && n < 12, "as many as fit: %d", n)
	tt_click(pr.x + pr.w - 20, pr.y + 40)
	testing.expect_value(t, len(g_zoom.list), 12) // the rest are an arrow away
	sc_key(.Escape)
	sc_settle(60)

	if has_art {
		tall := tt_step("Take a picture of the whole page", .Command, .Running, {tool_name = "Bash", command = "node scripts/shot.mjs / --full-page"})
		put(home, art_dir, "tall.jpg", "full.jpg")
		tt_end(tall, .Done, "shots/full.jpg", 900)
		tt_keep(tall, home)
		tt_loaded(tall)
		sc_shot("91-tall")
		icon := tt_step("Read favicon.png", .Read, .Running, {tool_name = "Read", file_path = fmt.tprintf("%s/shots/favicon.png", home)})
		put(home, art_dir, "icon.png", "favicon.png")
		tt_end(icon, .Done, "", 40)
		tt_keep(icon, home)
		tt_loaded(icon)
		sc_shot("92-icon")
	}

	// Deleted since: the page is only as tall as saying so.
	put(home, art_dir, "v1.jpg", "gone.jpg")
	c := tt_step("Take one more", .Command, .Running, {tool_name = "Bash", command = "node scripts/shot.mjs /about"})
	put(home, art_dir, "v2.jpg", "gone.jpg")
	tt_end(c, .Done, "shots/gone.jpg", 900)
	tt_keep(c, home)
	testing.expect_value(t, len(tt_media(c)), 1)
	for p in tt_media(c) do _ = os.remove(p)
	sc_settle(90)
	sc_shot("93-gone")
	pr = turn_pages_test_pile()
	testing.expect(t, zoom_thumb_at(pr.x + pr.w - 30, pr.y + 40) == nil, "no empty box")
	testing.expect_value(t, turn_pages_test_front_h(), 3 * TP_LINE_H + TP_BARE_Y)

	tt_say("Every page looks right.")
	tt_finish(31)
	sc_settle(90)
	head := g_app.steps_hits[g_app.steps_hit_count - 1].toggle_r
	tt_click(head.x + 20, head.y + 10)
	sc_settle(60)
	_, row := turn_open_test_rows(many)
	tt_click(row.x + 60, row.y + row.h * 0.5)
	tt_move(900, 620)
	sc_settle(60)
	sc_shot("94-many-row")

	// Half as wide, in a split: the words keep a place of their own.
	testing.expect(t, split_open_draft(&g_app, .Row), "split")
	tt_begin("And the front page once more")
	tt_reply(4)
	half := tt_step("Take a picture of the front page", .Command, .Running, {tool_name = "Bash", command = "node scripts/shot.mjs / --out shots/front.jpg"})
	put(home, art_dir, "v3.jpg", "front.jpg")
	tt_end(half, .Done, "shots/front.jpg", 900)
	tt_keep(half, home)
	tt_loaded(half)
	sc_shot("95-split")
	pr = turn_pages_test_pile()
	if th := zoom_thumb_at(pr.x + pr.w - 20, pr.y + 40); testing.expect(t, th != nil, "a picture in a split") do testing.expectf(t, th.r.w <= pr.w * STEP_STRIP_SHARE + 1, "%.0f of %.0f", th.r.w, pr.w)
}

// In a long chat the pages are the last thing above the composer, with no room under them.
@(test)
test_turn_pages_edges_at_the_end :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/turn-pages-end-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a") // what another test's steps left
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}
	light, _ := os.lookup_env("DIRI_PAGES_LIGHT", context.temp_allocator)
	if len(light) > 0 do g_app.dark_mode = false

	for _ in 0 ..< 4 {
		tt_begin("Try the export again")
		tt_reply()
		tt_say("Exports of 50,000 rows now take 1.9 s instead of 31.4 s, so neither customer should time out.\n\nEvery batch was sorting all the rows again. `exportRows` now sorts them once, and `batch.ts` only takes its slice.\n\nAll 42 tests pass.")
		tt_finish(61)
		sc_settle(30)
	}
	tt_begin("And once more")
	sc_settle(20)
	tt_reply(31)
	r := tt_step("Read src/export.ts", .Read, .Running, {tool_name = "Read", file_path = "/w/src/export.ts"})
	tt_end(r, .Done, TT_FILE, 40)
	for name in ([?]string{"Find sortRows", "Time the export with 50,000 rows", "Check the branch"}) {
		k := tt_step(name, .Command, .Running, {tool_name = "Bash", command = "node scripts/time-export.mjs"})
		tt_end(k, .Done, "50000 rows in 31.4 s", 1600)
	}
	e := tt_step("Edited src/batch.ts", .Edit, .Running, {tool_name = "Edit", file_path = "/w/src/batch.ts", new_text = ""})
	_ = e
	sc_settle(60)
	sc_shot("30-end")
	// They open the same way after a click in the chat (it leaves an empty selection behind), and when
	// the person has scrolled up a little, where the composer would cover what opens.
	pr := turn_pages_test_pile()
	comp := pr.y + pr.h + 30
	for how, k in ([?]string{"at rest", "after a click", "scrolled up a little"}) {
		tt_move(pr.x + 200, pr.y - 60)
		sc_settle(40)
		if k == 1 {
			tt_click(pr.x + 200, pr.y - 60)
			sc_text("a") // typing goes to the composer and leaves the empty selection where it was
			testing.expect_value(t, g_app.beh.focused_id, ID_COMPOSER_INPUT)
			testing.expect(t, g_app.words_sel.active, "the case this is about")
			sc_key(.Backspace)
		}
		if k == 2 {
			sc_frame(Event{kind = .Scroll, x = pr.x + 200, y = pr.y - 60, dy = 24})
			sc_settle(40)
		}
		was := turn_pages_test_pile()
		y := was.y + turn_pages_test_front_h() + 12
		tt_move(pr.x + 200, y)
		sc_settle(60)
		tt_move(pr.x + 201, y)
		sc_settle(40)
		now := turn_pages_test_pile()
		testing.expectf(t, now.h > was.h + 40, "%s: resting on the edges opens them: %.1f -> %.1f", how, was.h, now.h)
		testing.expectf(t, now.y + now.h <= comp, "%s: all of it above the composer: %.1f, %.1f", how, now.y + now.h, comp)
		sc_shot(fmt.tprintf("31-end-%d", k))
	}
}

// A turn stopped before it wrote anything says so in its line. The "(Stopped)" kept in its record is never
// shown or copied: in the chat, in a split, or under a later message.
@(test)
test_stopped_reply_has_no_marker :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/stopped-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a") // what another test's steps left
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}
	light, _ := os.lookup_env("DIRI_PAGES_LIGHT", context.temp_allocator)
	if len(light) > 0 do g_app.dark_mode = false

	shown :: proc() -> bool {
		for &r in g_app.words_wi.runs[:g_app.words_wi.run_count] do if strings.contains(r.text, "Stopped)") do return true
		return false
	}
	tt_begin("Try the export again")
	tt_reply(12)
	_ = tt_step("Read src/export.ts", .Read, .Done, {tool_name = "Read", file_path = "/w/src/export.ts", output = TT_FILE})
	tt_say(TURN_STOPPED_TEXT)
	tt_finish(12)
	sc_settle(40)
	sc_shot("40-stopped-steps")
	testing.expect(t, !shown(), "right after Stop")
	tt_begin("Never mind, only the header")
	tt_reply()
	tt_say(TURN_STOPPED_TEXT)
	tt_finish(0)
	sc_settle(40)
	sc_shot("41-stopped-at-once")
	testing.expect(t, !shown(), "stopped before any step")
	tt_begin("Is the header right now?")
	tt_reply()
	tt_say("Yes. It names every column.")
	tt_finish(3)
	sc_settle(40)
	sc_shot("42-stopped-above")
	testing.expect(t, !shown(), "above a later reply")
	st := tt_thread()
	for mi in ([?]int{1, 3}) {
		testing.expect_value(t, reply_run_text(st.messages[:], mi, st.id, st.model_id), "")
		acts: [8]Msg_Action
		for a in acts[:msg_actions_ctx_entries(&g_app, mi, &acts)] do testing.expectf(t, a != .Copy, "message %d has nothing to copy", mi)
	}
	testing.expect(t, split_open_draft(&g_app, .Row), "split")
	sc_settle(40)
	sc_shot("43-stopped-split")
	testing.expect(t, !shown(), "in a split")
}

// "Worked for" opens into the same pages, oldest first; a click opens one under its words, and what was
// clicked stays under the pointer. Also for an earlier reply, while the next turn works.
@(test)
test_worked_for_opens_into_pages :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/worked-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a") // what another test's steps left
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}
	light, _ := os.lookup_env("DIRI_PAGES_LIGHT", context.temp_allocator)
	if len(light) > 0 do g_app.dark_mode = false

	tt_begin("Try the export again")
	tt_reply(61)
	k := tt_step("The export stops at 30 seconds, so the question is what takes that long. I'll read how i", .Thinking, .Done, {tool_name = "Thinking", output = "The export stops at 30 seconds, so the question is what takes that long. I'll read how it writes rows first, then time it with a big file."})
	for f in ([?]string{"export", "csv", "batch"}) {
		k = tt_step(fmt.tprintf("Read src/%s.ts", f), .Read, .Running, {tool_name = "Read", file_path = fmt.tprintf("/w/src/%s.ts", f)})
		tt_end(k, .Done, TT_FILE, 40)
	}
	k = tt_step("Time the export with 50,000 rows", .Command, .Running, {tool_name = "Bash", command = "node scripts/time-export.mjs --rows 50000"})
	tt_end(k, .Done, "batch 1/100   0.29 s\nbatch 50/100  0.31 s\n50000 rows in 31.4 s", 16000)
	_ = tt_step("Each batch sorts all the rows again, so 100 batches sort 50,000 rows 100 times. I'll sort once, before the first batch.", .Narration, .Done, {tool_name = "Narration", output = "Each batch sorts all the rows again, so 100 batches sort 50,000 rows 100 times. I'll sort once, before the first batch."})
	edit := tt_step("Edited src/batch.ts", .Edit, .Running, {tool_name = "Edit", file_path = "/w/src/batch.ts", old_text = "export async function batchOf(rows) {\n  const sorted = sortRows(rows, opts.by)\n  return sorted\n}", new_text = "export async function batchOf(rows) {\n  return rows\n}", add = 1, del = 2})
	tt_end(edit, .Done, "ok", 900)
	k = tt_step("Run the export tests", .Command, .Running, {tool_name = "Bash", command = "pnpm vitest run"})
	tt_end(k, .Failed, " Test Files  1 failed | 5 passed (6)\n      Tests  1 failed | 41 passed (42)", 4000)
	tt_say("Exports of 50,000 rows now take 1.9 s instead of 31.4 s.\n\nAll 42 tests pass.")
	tt_finish(61)
	sc_settle(40)
	head := g_app.steps_hits[g_app.steps_hit_count - 1].toggle_r
	ans := tt_text_at("Exports")
	click :: proc(x, y: f32) {
		tt_click(x, y)
	}
	click(head.x + 20, head.y + 10)
	for i in 0 ..< 10 {
		sc_frame()
		if i % 3 == 0 do sc_shot(fmt.tprintf("50-opening-%d", i / 3))
	}
	sc_settle(40)
	sc_shot("51-open")
	testing.expect(t, !turn_pages_moving(), "at rest once open")
	n, hit := turn_open_test_rows()
	testing.expect_value(t, n, 6)
	testing.expect(t, abs(g_app.steps_hits[g_app.steps_hit_count - 1].toggle_r.y - head.y) < 0.6, "the line stays put")
	_, hit = turn_open_test_rows(edit)
	click(hit.x + 60, hit.y + 12)
	sc_settle(40)
	_, hit2 := turn_open_test_rows(edit)
	testing.expectf(t, abs(hit2.y - hit.y) < 0.6, "the one clicked stays put: %.1f -> %.1f", hit.y, hit2.y)
	testing.expect(t, g_tool_drawer_hit_count >= 1, "Open is there")
	tt_move(40, 300)
	sc_settle(10)
	sc_shot("52-one-open")
	click(hit.x + 60, hit.y + 12)
	sc_settle(40)
	click(head.x + 20, head.y + 10)
	sc_settle(40)
	testing.expectf(t, abs(tt_text_at("Exports").y - ans.y) < 0.6, "closed, the answer is back: %v -> %v", ans, tt_text_at("Exports"))
	n, _ = turn_open_test_rows()
	testing.expect_value(t, n, 0)

	// The same, two turns later and at work.
	tt_begin("And the changelog?")
	tt_reply(5)
	for i in 0 ..< 20 {
		k = tt_step(fmt.tprintf("Check part %d", i + 1), .Command, .Running, {tool_name = "Bash", command = "true"})
		tt_end(k, .Done, "ok", 100)
	}
	tt_say("It names every change.")
	tt_finish(9)
	tt_begin("Thanks. Now the docs.")
	tt_reply(3)
	_ = tt_step("Read docs/export.md", .Read, .Running, {tool_name = "Read", file_path = "/w/docs/export.md"})
	sc_settle(60)
	head = g_app.steps_hits[g_app.steps_hit_count - 1].toggle_r
	click(head.x + 20, head.y + 10)
	sc_settle(60)
	sc_shot("53-earlier-at-work")
	_, hit = turn_open_test_rows(-1)
	testing.expect(t, hit.w > 0, "a line for the earlier steps")
	testing.expectf(t, abs(g_app.steps_hits[g_app.steps_hit_count - 1].toggle_r.y - head.y) < 0.6, "the line stays put: %.1f -> %.1f", head.y, g_app.steps_hits[g_app.steps_hit_count - 1].toggle_r.y)
	click(hit.x + 60, hit.y + 12)
	sc_settle(60)
	_, hit = turn_open_test_rows(-1)
	testing.expect(t, hit.w == 0, "and then they are all there")
	_, hit = turn_open_test_rows(0)
	testing.expect(t, hit.w > 0, "from the first one")
	sc_shot("54-all")
}

// What was answered is saved with the step that asked, and older records still find theirs.
@(test)
test_asked_saved_with_its_step :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	m: Store_Message
	append(&m.steps, "Using AskUserQuestion", "Read a.ts", "Using AskUserQuestion")
	append(&m.asked, Message_Ask_Answer{question = "One?", answer = "Yes", step = 1}, Message_Ask_Answer{header = "Run ls", answer = "Allowed", approval = true}, Message_Ask_Answer{question = "Two?", answer = "Allowed", step = 3})
	sb := strings.builder_make()
	strings.write_string(&sb, `{"x":1`)
	ask_write_message_json(&sb, &m)
	strings.write_byte(&sb, '}')
	v, err := json.parse(transmute([]u8)strings.to_string(sb))
	testing.expect(t, err == .None, strings.to_string(sb))
	b := Store_Message{steps = m.steps}
	ask_parse_message_json(v.(json.Object), &b)
	testing.expect_value(t, len(b.asked), 3)
	testing.expect_value(t, ask_step_answer(&b, 0), "Yes")
	testing.expect_value(t, ask_step_answer(&b, 1), "")
	testing.expect_value(t, ask_step_answer(&b, 2), "Allowed") // an answer that only sounds like an approval
	old := Store_Message{steps = m.steps}
	append(&old.asked, Message_Ask_Answer{header = "Run ls", answer = "Allowed"}, Message_Ask_Answer{question = "Two?", answer = "No"})
	testing.expect_value(t, ask_step_answer(&old, 2), "No")
	testing.expect_value(t, ask_answered_rows(nil, &old, 0, 0, 400, nil, .EN, true), f32(0))
}

// The box that goes to a line (composer_go.odin) in a reply that was pages: the reply opens for it, and
// leafing to an earlier step sends it home with its words kept.
@(test)
test_the_box_in_a_finished_reply :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/pages-box-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_GO_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		cgo_go(&g_app, {})
		field_clear(&g_app.composer_field)
		thread_drafts_destroy(&g_app)
		diri_os_wake_owner_only(false)
		turn_pages_forget()
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.active_agent = -1
		_ = cgo_frame(&g_app, nil, false, 0, 0, 0)
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a") // what another test's steps left
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle()
	tt_begin("Why is the export slow?")
	tt_reply(20)
	a := tt_step("Read src/export.ts", .Read, .Running, {kind = .Read, file_path = "src/export.ts"})
	tt_end(a, .Done, TT_FILE)
	b := tt_step("Time the export", .Command, .Running, {kind = .Command, command = "node time.js"})
	tt_end(b, .Done, "62.4 s for 20000 rows", 900)
	tt_say("It asks the database once per row.\n\nThe export took 62.4 s for 20000 rows.\n\nI would read 500 rows at a time.")
	sc_settle(30)
	tt_finish(12)
	sc_settle(80)

	us := cgo_all_units(&g_app)
	first: Cgo_Place
	for &u in us {
		p := cgo_unit_place(&g_app, &u)
		if strings.has_prefix(cgo_src(&p), "It asks") do first = p
	}
	if !testing.expect(t, first.kind == .Line, "the answer's lines can be gone to") do return
	at0, last0, h0 := tt_text_at("It"), tt_text_at("I"), g_app.chat_scroll.content_h
	cgo_go(&g_app, first)
	sc_settle(40)
	at1, last1, h1 := tt_text_at("It"), tt_text_at("I"), g_app.chat_scroll.content_h
	room := cgo_room("s-a", 0, 1 << 30)
	testing.expectf(t, abs((last1.y - at1.y) - (last0.y - at0.y) - room) < 1, "the words below make room (%.1f, room %.1f)", (last1.y - at1.y) - (last0.y - at0.y), room)
	testing.expectf(t, abs(h1 - h0 - room) < 1, "and the chat is that much longer (%.1f -> %.1f, room %.1f)", h0, h1, room)
	sc_shot("pages-box")

	ac_type("Every row?")
	sc_settle(4)
	field_clear(&g_app.composer_field) // Left leafs only with nothing typed
	sc_key(.Left)
	sc_settle(40)
	testing.expect(t, turn_pages_leafing() && !cgo_away(&g_app), "the step is in the answer's place, the box at the end")
	testing.expect_value(t, len(cgo_all_units(&g_app)), 0)
	sc_shot("pages-leaf")
	sc_key(.Escape)
	sc_settle(60)
	testing.expect(t, !turn_pages_leafing() && len(cgo_all_units(&g_app)) > 0, "back to the answer")
}

// "s-a" in a split, with the focus: beside a browser, or beside the chat `beside`.
@(private = "file")
Tt_Split :: struct {
	saved:          string,
	home, png:      string,
	bslot, si, cpi: int,
}

@(private = "file")
tt_split_begin :: proc(t: ^testing.T, s: ^Tt_Split, name: string, beside := "") -> bool {
	s.saved, s.bslot = test_home_save(), -1
	s.home = fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, name, os.get_pid())
	wl_remove_tree(s.home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", s.home))
	s.png, _ = os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = s.png
	os.set_env("HOME", s.home)
	diri_os_wake_owner_only(true)
	acp_test_pin_none()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return false
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, s.home) do return false
	tool_details_clear_thread("s-a")
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true

	other := find_agent_idx_by_id(&g_app, beside)
	if len(beside) == 0 {
		other = create_browser_session(&g_app, 0, "") // no URL: no web view is made
		if !testing.expect(t, other >= 0, "browser row") do return false
		s.bslot = row_browser_slot(&g_app.agents[other]) or_else -1
	}
	chat := find_agent_idx_by_id(&g_app, "s-a")
	select_agent(&g_app, chat)
	sc_settle(3)
	if !testing.expect(t, split_put(&g_app, other, chat, .Right, true), "the other pane joins the chat") do return false
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(10)
	s.si = split_active_index(&g_app)
	if !testing.expect(t, s.si >= 0, "split") do return false
	sp := &g_app.splits[s.si]
	s.cpi = sp.focused
	return testing.expect(t, sp.panes[s.cpi] == find_agent_idx_by_id(&g_app, "s-a"), "the chat has the focus")
}

@(private = "file")
tt_split_end :: proc(s: ^Tt_Split) {
	g_marks_still_fixed = false
	g_frame_test_dt = 0
	g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	acp_test_unlock_dirs()
	if s.bslot >= 0 do g_app.browser_used[s.bslot] = false
	g_app.splits = {}
	diri_os_wake_owner_only(false)
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(g_app.ui_view.entries)
	g_app.ui_view = {}
	g_app.beh.overlay_count = 0
	composer_blur_frame_begin()
	g_app.dark_mode = true
	g_sc.png = ""
	delete(s.png)
	wl_remove_tree(s.home)
	delete(s.home)
	test_home_restore(s.saved)
}

// A chat in a split beside a browser shows its steps as pages too, inside its pane, and is placed at the
// height it is drawn at (the pane's chat is measured like the single one: chat_stream.odin).
@(test)
test_turn_pages_in_a_split :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s: Tt_Split
	defer tt_split_end(&s)
	if !tt_split_begin(t, &s, "turn-pages-split") do return
	si, cpi := s.si, s.cpi

	// Measured the way the pane is placed, and drawn at that height.
	parity :: proc(t: ^testing.T, cpi: int, what: string) {
		vis := &g_app.split_vis
		ai := g_app.splits[split_active_index(&g_app)].panes[cpi]
		th := theme_build(.Neutral, true, false)
		got := measure_chat_content_height(&g_app, &g_app.agents[ai], app_store_thread_for_agent(&g_app, ai), vis.pane_body_w[cpi], size_metrics_chat(g_app.size_tier), &th, true, split_pane_inset(vis, cpi), nil, chat_table_room(vis.pane_rects[cpi]))
		testing.expectf(t, abs(got - vis.pane_scrolls[cpi].content_h) < 0.5, "%s: measured %.1f, drew %.1f", what, got, vis.pane_scrolls[cpi].content_h)
	}
	parity(t, cpi, "before")

	tt_begin("Exports over 10,000 rows time out for two customers. Find out why and fix it.")
	sc_settle()
	th := tt_thread()
	testing.expect(t, turn_pages_on(th, len(th.messages)), "a page stands where the reply will be, in the pane")
	tt_reply(4)
	sc_settle(3)
	r1 := tt_step("Read src/export.ts", .Read, .Running, {tool_name = "Read", file_path = "/w/src/export.ts"})
	tt_end(r1, .Done, TT_FILE, 40)
	r2 := tt_step("Read src/batch.ts", .Read, .Running, {tool_name = "Read", file_path = "/w/src/batch.ts"})
	tt_end(r2, .Done, TT_FILE, 40)
	sc_settle(50)
	sc_shot("split-01-reading")
	testing.expect(t, turn_pages_on(th, len(th.messages) - 1), "its steps are pages")
	testing.expect_value(t, turn_pages_test_front_h(), TT_BARE_H)
	pane := g_app.split_vis.pane_rects[cpi]
	pile := turn_pages_test_pile()
	testing.expectf(t, pile.w > 0 && pile.x >= pane.x && pile.x + pile.w <= pane.x + pane.w + 0.5, "the pages are in the chat's pane (%v in %v)", pile, pane)
	r3 := tt_step("Run the export test", .Command, .Running, {tool_name = "Bash", command = "bun test export"})
	sc_settle(30)
	parity(t, cpi, "working")
	tt_end(r3, .Done, "12 pass", 900)
	sc_settle(10)

	// Finished: the steps fold into one line and the answer stays where it was.
	tt_say("The export reads every row before it writes the first one.")
	tt_finish(61)
	sc_settle(80)
	sc_shot("split-02-done")
	testing.expect(t, !turn_pages_on(th, len(th.messages) - 1), "the pages are gone")
	parity(t, cpi, "done")

	// The browser focused: the chat beside it still shows its reply, but nothing in it takes clicks.
	focus_split_pane(&g_app, si, 1 - cpi)
	sc_settle(6)
	testing.expect_value(t, g_app.steps_hit_count, 0)
	for r in g_msg_act.rows[:g_msg_act.row_count] do testing.expectf(t, false, "a row of actions in a pane without the focus: %v", r.r)
	parity(t, cpi, "not focused")
}

// The browser gets the focus while the chat beside it works: the chat goes on, and its answer comes.
@(test)
test_turn_pages_go_on_without_the_focus :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s: Tt_Split
	defer tt_split_end(&s)
	if !tt_split_begin(t, &s, "turn-pages-blur") do return
	tt_begin("Exports time out. Fix it.")
	sc_settle()
	th := tt_thread()
	tt_reply(4)
	r := tt_step("Read src/export.ts", .Read, .Running, {tool_name = "Read", file_path = "/w/src/export.ts"})
	tt_end(r, .Done, TT_FILE, 40)
	sc_settle(50)
	testing.expect(t, turn_pages_on(th, len(th.messages) - 1), "its steps are pages")
	key0 := turn_pages_test_front()

	focus_split_pane(&g_app, s.si, 1 - s.cpi)
	sc_settle(10)
	r = tt_step("Run the export test", .Command, .Running, {tool_name = "Bash", command = "bun test export"})
	sc_settle(50)
	testing.expect(t, turn_pages_test_front() != key0, "the new step comes to the front")
	tt_end(r, .Done, "12 pass", 900)
	tt_say("The export reads every row before it writes the first one.")
	tt_finish(61)
	sc_settle(80)
	sc_shot("split-03-done-without-focus")
	testing.expect(t, !turn_pages_on(th, len(th.messages) - 1), "the answer is there without a click on the chat")
	testing.expect_value(t, g_app.steps_hit_count, 0)
}

// Pages and the opened steps take the pointer in a split's focused chat.
@(test)
test_turn_pages_click_in_a_split :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s: Tt_Split
	defer tt_split_end(&s)
	if !tt_split_begin(t, &s, "turn-pages-click") do return
	tt_begin("Exports time out. Fix it.")
	sc_settle()
	th := tt_thread()
	tt_reply(4)
	for k in 0 ..< 6 {
		if k % 2 == 0 do tt_end(tt_step("Read src/export.ts", .Read, .Running, {tool_name = "Read", file_path = "/w/src/export.ts"}), .Done, TT_FILE, 40)
		else do tt_end(tt_step("Run the export test", .Command, .Running, {tool_name = "Bash", command = "bun test export"}), .Done, "12 pass", 900)
	}
	sc_settle(60)
	pr := turn_pages_test_pile()
	key0 := turn_pages_test_front()
	tt_move(pr.x + 200, pr.y + turn_pages_test_front_h() + 6)
	sc_settle(30)
	testing.expectf(t, turn_pages_test_pile().h > pr.h + 10, "resting on the edges opens them: %.1f -> %.1f", pr.h, turn_pages_test_pile().h)
	pr = turn_pages_test_pile()
	tt_click(pr.x + 200, pr.y + turn_pages_test_front_h() + 1.5 * TP_FOOT_H)
	sc_settle(40)
	testing.expect(t, turn_pages_test_front() != key0, "the page clicked is in front")

	tt_say("The export reads every row before it writes the first one.")
	tt_finish(61)
	sc_settle(80)
	if !testing.expect(t, g_app.steps_hit_count > 0, "its line is there") do return
	head := g_app.steps_hits[g_app.steps_hit_count - 1].toggle_r
	tt_click(head.x + 20, head.y + head.h * 0.5)
	sc_settle(60)
	n, _ := turn_open_test_rows()
	testing.expectf(t, n > 1 && msg_steps_is_open(&th.messages[len(th.messages) - 1], false), "a click on it opens the steps (%d)", n)
	content := g_app.split_vis.pane_scrolls[s.cpi].content_h
	_, row := turn_open_test_rows(1)
	if !testing.expect(t, row.w > 0, "a step's row") do return
	tt_click(row.x + 60, row.y + row.h * 0.5)
	sc_settle(60)
	sc_shot("split-04-step-open")
	testing.expectf(t, g_app.split_vis.pane_scrolls[s.cpi].content_h > content + 10, "and a click on a step opens it (%.1f -> %.1f)", content, g_app.split_vis.pane_scrolls[s.cpi].content_h)
}

// Two chats beside each other, each with a plan: the buttons that work are the focused chat's.
@(test)
test_plan_card_in_a_split :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s: Tt_Split
	defer tt_split_end(&s)
	if !tt_split_begin(t, &s, "plan-split", "s-b") do return
	for id in ([]string{"s-a", "s-b"}) {
		e := [1]Agent_Event{{kind = .Plan, plan = fmt.tprintf("# Plan %s\n\n1. Do it.\n", id)}}
		agent_events_apply(id, e[:])
	}
	defer {
		agent_events_clear_plan("s-a")
		agent_events_clear_plan("s-b")
	}
	plan :: proc(id: string) -> bool {return len(agent_events_for_thread(id).plan) > 0}
	sc_settle(10)
	sc_shot("split-05-plans")
	mine, other := g_app.split_vis.pane_rects[s.cpi], g_app.split_vis.pane_rects[1 - s.cpi]
	r := g_ae_ui.plan_approve_r
	if !testing.expectf(t, r.w > 0 && r.x >= mine.x && r.x + r.w <= mine.x + mine.w, "Approve is the focused chat's (%v in %v)", r, mine) do return

	// The same button in the other pane: the click only brings the focus there.
	tt_click(r.x - mine.x + other.x + r.w * 0.5, r.y + r.h * 0.5)
	sc_settle(10)
	testing.expect(t, plan("s-a") && plan("s-b"), "nothing is approved by it")
	testing.expect_value(t, g_app.splits[s.si].focused, 1 - s.cpi)
	r = g_ae_ui.plan_approve_r
	testing.expectf(t, r.x >= other.x && r.x + r.w <= other.x + other.w, "now it is the other chat's (%v in %v)", r, other)

	focus_split_pane(&g_app, s.si, s.cpi)
	sc_settle(10)
	r = g_ae_ui.plan_approve_r
	tt_click(r.x + r.w * 0.5, r.y + r.h * 0.5)
	testing.expect(t, !plan("s-a") && plan("s-b"), "Approve takes the focused chat's plan and no other")

	// "Switch to <account>" over a paused chat: a chat without the focus leaves the button alone.
	here := Rect{1, 2, 3, 4}
	g_limit_switch_r = here
	defer g_limit_switch_r = {}
	_ = limit_draw_banner(nil, &g_app, nil, 0, 0, 100, mine, nil, 0, 0, true, false)
	testing.expect_value(t, g_limit_switch_r, here)
}

// Two chats at work beside each other: both show their steps as pages, whichever has the focus.
@(test)
test_turn_pages_in_both_chats_of_a_split :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s: Tt_Split
	defer tt_split_end(&s)
	if !tt_split_begin(t, &s, "turn-pages-both", "s-b") do return
	thread :: proc(id: string) -> ^Store_Thread {return &g_app.client.state.threads[store_find_thread(&g_app.client.state, id)]}
	step :: proc(id: string, k: int, path, cmd: string, status: Step_Status) {
		th := thread(id)
		mi := len(th.messages) - 1
		kind := k % 2 == 0 ? Step_Kind.Read : Step_Kind.Command
		_ = msg_step_append(&th.messages[mi], k % 2 == 0 ? fmt.tprintf("Read %s", path) : "Run the tests", Step_Meta{kind = kind, status = status})
		d := Tool_Detail{msg_idx = mi, step_idx = k, kind = kind, status = status, started_ms = live_now_ms() - 900}
		if k % 2 == 0 do d.tool_name, d.file_path, d.output = "Read", path, TT_FILE
		else do d.tool_name, d.command, d.output = "Bash", cmd, "8 pass"
		tool_detail_upsert(id, d)
	}
	heights :: proc() -> (h: [2]f32) {
		for pi in 0 ..< 2 do h[pi] = g_app.split_vis.pane_scrolls[pi].content_h
		return
	}
	paged :: proc(id: string) -> bool {
		turn_pages_pick(id)
		th := thread(id)
		return turn_pages_on(th, len(th.messages) - 1)
	}
	for id, i in ([]string{"s-a", "s-b"}) {
		th := thread(id)
		tool_details_clear_thread(id)
		append(&th.messages, Store_Message{from_user = true, text = strings.clone(i == 0 ? "Exports over 10,000 rows time out. Find out why and fix it." : "Retry when the API answers 429."), model_id = strings.clone("claude-opus-5-5"), started_at = diri_now_unix()})
		append(&th.messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), started_at = diri_now_unix() - 4})
		th.running = true
		for k in 0 ..< 4 do step(id, k, i == 0 ? "src/export.ts" : "src/client.ts", i == 0 ? "bun test export" : "bun test client", k == 3 ? .Running : .Done)
	}
	tt_changed()
	sc_settle(80)
	sc_shot("both-1-left")
	testing.expect(t, paged("s-a") && paged("s-b"), "both chats show pages")
	before := heights()

	// The focus goes over: neither chat's layout changes.
	focus_split_pane(&g_app, s.si, 1 - s.cpi)
	for _ in 0 ..< 60 {
		sc_frame()
		now := heights()
		testing.expectf(t, abs(now[0] - before[0]) < 0.5 && abs(now[1] - before[1]) < 0.5, "the focus moved a chat: %v -> %v", before, now)
	}
	sc_shot("both-2-right")
	testing.expect(t, paged("s-a") && paged("s-b"), "and both still do")

	// A page picked in one stays there, and the other keeps its own.
	front :: proc(id: string) -> int {turn_pages_pick(id); return turn_pages_test_front()}
	a0, b0 := front("s-a"), front("s-b")
	pane := g_app.split_vis.pane_rects[1 - s.cpi]
	pr := turn_pages_test_pile()
	testing.expectf(t, pr.x >= pane.x && pr.x + pr.w <= pane.x + pane.w, "its pages are in its pane (%v in %v)", pr, pane)
	tt_move(pr.x + 200, pr.y + turn_pages_test_front_h() + 6)
	sc_settle(30)
	tt_click(pr.x + 200, pr.y + turn_pages_test_front_h() + 1.5 * TP_FOOT_H)
	sc_settle(40)
	b1 := front("s-b")
	testing.expect(t, b1 != b0 && front("s-a") == a0, "a click turns only the focused chat's pages")
	focus_split_pane(&g_app, s.si, s.cpi)
	sc_settle(40)
	testing.expect(t, front("s-b") == b1 && front("s-a") == a0, "each keeps its place")

	// The chat without the focus goes on and finishes, while the other still works.
	step("s-b", 4, "src/retry.ts", "", .Running)
	tt_changed()
	sc_settle(40)
	b := thread("s-b")
	store_message_append_text(&b.messages[len(b.messages) - 1], "It waits for as long as the answer says, then tries again.")
	b.messages[len(b.messages) - 1].worked_secs = 61
	b.running = false
	tt_changed()
	sc_settle(80)
	sc_shot("both-3-one-done")
	testing.expect(t, !paged("s-b") && paged("s-a"), "its answer is there, and the other chat still shows pages")

	// Both measure at the height they are drawn at.
	th := theme_build(.Neutral, true, false)
	for pi in 0 ..< 2 {
		vis := &g_app.split_vis
		ai := g_app.splits[s.si].panes[pi]
		got := measure_chat_content_height(&g_app, &g_app.agents[ai], app_store_thread_for_agent(&g_app, ai), vis.pane_body_w[pi], size_metrics_chat(g_app.size_tier), &th, true, split_pane_inset(vis, pi), nil, chat_table_room(vis.pane_rects[pi]))
		testing.expectf(t, abs(got - vis.pane_scrolls[pi].content_h) < 0.5, "pane %d: measured %.1f, drew %.1f", pi, got, vis.pane_scrolls[pi].content_h)
	}
}

// A Gemini turn through the real ACP driver and app_frame: a long think after the last tool call keeps
// moving on its page as the thought streams in, and its step is named after the first line, cut at a
// word. DIRI_PAGES_PNG=<dir> writes a frame per chunk (gem-NN).
@(test)
test_turn_pages_gemini_thought :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/turn-pages-gem-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a")
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}
	light, _ := os.lookup_env("DIRI_PAGES_LIGHT", context.temp_allocator)
	if len(light) > 0 do g_app.dark_mode = false

	cth := tt_thread()
	delete(cth.model_id)
	cth.model_id = strings.clone("gemini-4-neon-high")
	cth.last_provider = Agent_Provider.Gemini
	tt_begin("Read the release notes for the last five versions and tell me what changed the most")
	cth = tt_thread()
	append(&cth.messages, Store_Message{model_id = strings.clone("gemini-4-neon-high"), started_at = diri_now_unix() - 12})
	tt_changed()
	mi := len(tt_thread().messages) - 1

	// The daemon side: the same thread id and message index, so the details it writes are the client's.
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		store_state_destroy(&d.state)
	}
	append(&d.state.threads, Store_Thread{id = strings.clone("s-a"), model_id = strings.clone("gemini-4-neon-high"), cwd = strings.clone("/tmp")})
	for _ in 0 ..= mi do append(&d.state.threads[0].messages, Store_Message{})
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("s-a"), msg_idx = mi, provider = .Gemini, model_id = strings.clone("gemini-4-neon-high"), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	job := &d.jobs[0]
	acp_job_begin(&d, job, "go", "", "/tmp")
	job.acp.provider = .Gemini
	job.acp.phase = Acp_Prompt{id = 3, quiet_ms = 7}
	job.acp.session_id = strings.clone("s")

	U :: proc(d: ^Daemon, job: ^Daemon_Job, upd: string) {
		daemon_process_job_line(d, job, fmt.tprintf(`{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"s","update":%s}}}}`, upd))
		// What the client gets: the daemon's steps on the reply.
		src := &d.state.threads[0].messages[job.msg_idx]
		dst := &tt_thread().messages[job.msg_idx]
		for s in dst.steps do delete(s)
		clear(&dst.steps)
		clear(&dst.step_meta)
		for s, i in src.steps {
			append(&dst.steps, strings.clone(s))
			msg_step_meta_set(dst, i, step_meta_at(src.steps[:], src.step_meta[:], i))
		}
		delete(dst.text)
		dst.text = strings.clone(src.text)
		tt_changed()
	}
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"a","kind":"fetch","title":"Fetch","rawInput":{"url":"https://example.com/releases"}}`)
	U(&d, job, `{"sessionUpdate":"tool_call_update","toolCallId":"a","status":"completed"}`)
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"b","kind":"execute","title":"Run","rawInput":{"command":"curl -sL https://example.com/releases.xml | head -n 100"}}`)
	U(&d, job, `{"sessionUpdate":"tool_call_update","toolCallId":"b","status":"completed"}`)
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"c","kind":"read","title":"Read","locations":[{"path":"/tmp/notes/output.txt"}]}`)
	U(&d, job, `{"sessionUpdate":"tool_call_update","toolCallId":"c","status":"completed"}`)
	sc_settle(40)

	THOUGHT :: [?]string{
		"**Comparing five releases of notes against each other to find the one change that",
		" mattered most**\n\n",
		"The notes run from 1.6 to 2.0. ",
		"Most entries are small: a setting renamed, a crash on quit, ",
		"a faster search. ",
		"The size of an entry says little, so I am counting what each change touched instead. ",
		"1.7 and 1.8 both reworked sync, ",
		"and 1.8 says the old format is still read, ",
		"which means nothing broke for people who stayed on 1.7. ",
		"1.9 is mostly fixes. ",
		"2.0 replaces the whole editor and drops two settings ",
		"that 1.6 introduced, so anyone who used them sees a different app. ",
		"That is the biggest change for a user, ",
		"even though the sync work in 1.7 and 1.8 was more code. ",
		"I will lead with 2.0, ",
		"then sync, then the smaller fixes grouped by area.",
	}
	for chunk, i in THOUGHT {
		U(&d, job, fmt.tprintf(`{{"sessionUpdate":"agent_thought_chunk","messageId":"m1","content":{{"type":"text","text":%q}}}}`, chunk))
		sc_settle(24)
		sc_shot(fmt.tprintf("gem-%02d", i))
	}
	m := &tt_thread().messages[mi]
	if testing.expect(t, len(m.steps) >= 4) {
		last := len(m.steps) - 1
		testing.expect_value(t, m.steps[last], "Comparing five releases of notes against each other to find the one…")
		testing.expect_value(t, step_meta_at(m.steps[:], m.step_meta[:], last).kind, Step_Kind.Thinking)
		det, ok := tool_detail_get("s-a", mi, last)
		testing.expect(t, ok && strings.has_suffix(det.output, "grouped by area."), "the whole thought is in the step's detail")
		testing.expect(t, !strings.contains(det.output, "**"), "without the bold marks")
	}

	U(&d, job, `{"sessionUpdate":"agent_message_chunk","messageId":"m2","content":{"type":"text","text":"2.0 changed the most: it replaced the editor and removed two settings from 1.6."}}`)
	sc_settle(60)
	sc_shot("gem-answer")
	tt_finish(41)
	sc_settle(60)
	sc_shot("gem-done")
}

// A sideways scroll over a finished reply never swipes the message away or flips it into leaf mode:
// wide tables inside the reply receive the horizontal scroll cleanly, and keyboard leafing leaves no
// ghost table hits and dismisses on a click anywhere in the viewport.
@(test)
test_turn_pages_no_message_swipe_and_wide_table_scrolls :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/turn-pages-swipe-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a")
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}
	light, _ := os.lookup_env("DIRI_PAGES_LIGHT", context.temp_allocator)
	if len(light) > 0 do g_app.dark_mode = false

	tt_begin("Compare the platforms")
	tt_reply(31)
	r := tt_step("Read src/export.ts", .Read, .Running, {tool_name = "Read", file_path = "/w/src/export.ts"})
	tt_end(r, .Done, TT_FILE, 40)
	k := tt_step("Time the export with 50,000 rows", .Command, .Running, {tool_name = "Bash", command = "node scripts/time-export.mjs"})
	tt_end(k, .Done, "50000 rows in 31.4 s", 1600)
	tt_say("Exports of 50,000 rows now take 1.9 s instead of 31.4 s.\n\n| Platform (Vendor) | Best Fit | Architecture | Payroll Depth | HR / Self-Service | Talent Suite | API Integration | Pricing Model |\n|---|---|---|---|---|---|---|---|\n| SCRIB (ROBITE) | Mid-large companies and bureaus | Hybrid desktop core + web portal | Very high configurable formulas | Strong attendance and payslips | Core HR focus | Certified API | Perpetual license or rental |\n| Charisma HCM | Large enterprises and multinationals | On-prem / Cloud + Web/Mobile | Very high (~15% market) | Very strong full HCM + BI | Recruiting and evals | Certified API | Enterprise licensing SaaS |\n\nAll 42 tests pass.")
	tt_finish(61)
	sc_settle(60)
	a := turn_pages_test_answer()
	if !testing.expect(t, a.w > 0, "the answer is on screen") do return
	// 1. Sideways scroll over the reply's prose does not move the answer or enter leaf mode.
	prose0 := tt_text_at("Exports")
	for _ in 0 ..< 8 do sc_frame(Event{kind = .Scroll, x = prose0.x + 20, y = prose0.y + 6, dx = -30})
	sc_settle(10)
	testing.expect(t, !turn_pages_leafing(), "sideways scroll on prose does not leaf the answer")
	testing.expect(t, abs(tt_text_at("Exports").x - prose0.x) < 0.01, "prose stays put on sideways scroll")
	sc_shot("40-table-rest")

	// 2. Sideways scroll over the middle of the wide table scrolls the table horizontally instead of swiping the message.
	tbl_before := tt_text_at("Hybrid")
	testing.expect(t, tbl_before.y > 0, "wide table cell is visible before horizontal scroll")
	testing.expect(t, words_tables_hit_count() > 0, "overflowing wide table recorded a scroll hit")
	for _ in 0 ..< 8 do sc_frame(Event{kind = .Scroll, x = a.x + a.w * 0.5, y = tbl_before.y + 6, dx = -40})
	sc_settle(10)
	testing.expect(t, !turn_pages_leafing(), "sideways scroll on wide table does not leaf the answer")
	testing.expect(t, tt_text_at("Hybrid").x < tbl_before.x - 40, "wide table scrolled horizontally")
	sc_shot("41-table-scrolled")

	// 3. Keyboard leafing hides table hits and answer runs (no ghost cursor/table) and dismisses on click anywhere below the card.
	field_clear(&g_app.composer_field)
	sc_key(.Left)
	sc_settle(40)
	testing.expect(t, turn_pages_leafing(), "Left arrow opens the previous step")
	testing.expect_value(t, words_tables_hit_count(), 0)
	testing.expect_value(t, tt_text_at("Exports"), [2]f32{})
	pr := turn_pages_test_pile()
	tt_click(pr.x + 100, pr.y + pr.h + 120)
	sc_settle(40)
	testing.expect(t, !turn_pages_leafing(), "clicking below the leaf card returns to the answer")
	testing.expect(t, tt_text_at("Exports").y > 0, "the answer is visible again")
}

// Claude compacts its context in the middle of a turn, then on /compact: the real Claude lines go
// through the daemon (compaction.odin) and the app draws what it is sent. DIRI_PAGES_PNG=<dir>
// writes the frames (compact-*).
@(test)
test_turn_pages_claude_compaction :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/turn-pages-compact-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a")
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}
	light, _ := os.lookup_env("DIRI_PAGES_LIGHT", context.temp_allocator)
	if len(light) > 0 do g_app.dark_mode = false

	cth := tt_thread()
	cth.ctx_used_tokens = 182_400
	cth.ctx_window_tokens = 200_000
	tt_begin("Port the CSV export to streaming and keep the tests green")
	tt_reply(40)
	r1 := tt_step("Read src/export.ts", .Read, .Running, {tool_name = "Read", file_path = "/w/src/export.ts"})
	tt_end(r1, .Done, TT_FILE, 40)
	c0 := tt_step("Run the export tests", .Command, .Running, {tool_name = "Bash", command = "pnpm vitest run test/export.test.ts"}, 14_000)
	tt_end(c0, .Done, " RUN  v3.1.2\n\n Tests  42 passed (42)", 14_000)
	sc_settle(50)
	mi := len(tt_thread().messages) - 1

	// The daemon's copy of the chat: the client's messages so far, the same index.
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		store_state_destroy(&d.state)
	}
	append(&d.state.threads, Store_Thread{id = strings.clone("s-a"), model_id = strings.clone("claude-opus-5-5"), cwd = strings.clone("/tmp"), ctx_used_tokens = 182_400, ctx_window_tokens = 200_000})
	for _ in 0 ..= mi do append(&d.state.threads[0].messages, Store_Message{})
	{
		src := &tt_thread().messages[mi]
		dst := &d.state.threads[0].messages[mi]
		for s, i in src.steps {
			append(&dst.steps, strings.clone(s))
			msg_step_meta_set(dst, i, step_meta_at(src.steps[:], src.step_meta[:], i))
		}
	}
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("s-a"), msg_idx = mi, provider = .Claude, model_id = strings.clone("claude-opus-5-5"), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})

	F :: proc(d: ^Daemon, line: string) {
		job := &d.jobs[0]
		daemon_process_job_line(d, job, line)
		src := &d.state.threads[0].messages[job.msg_idx]
		th := tt_thread()
		dst := &th.messages[job.msg_idx]
		for s in dst.steps do delete(s)
		clear(&dst.steps)
		clear(&dst.step_meta)
		for s, i in src.steps {
			append(&dst.steps, strings.clone(s))
			msg_step_meta_set(dst, i, step_meta_at(src.steps[:], src.step_meta[:], i))
		}
		delete(dst.text)
		dst.text = strings.clone(src.text)
		th.ctx_used_tokens = d.state.threads[0].ctx_used_tokens
		tt_changed()
	}

	F(&d, `{"type":"system","subtype":"status","status":"compacting","session_id":"s"}`)
	sc_settle(40)
	sc_shot("compact-1-running")
	F(&d, `{"type":"system","subtype":"status","status":null,"compact_result":"success","session_id":"s"}`)
	F(&d, `{"type":"system","subtype":"compact_boundary","session_id":"s","compact_metadata":{"trigger":"auto","pre_tokens":182400,"post_tokens":12100}}`)
	sc_settle(60)
	sc_shot("compact-2-done")
	m := &tt_thread().messages[mi]
	labels := strings.join(m.steps[:], "|", context.temp_allocator)
	testing.expect(t, strings.has_suffix(labels, "|Compacted the conversation · 182k → 12k tokens"), labels)
	testing.expect_value(t, tt_thread().ctx_used_tokens, i64(12_100))

	F(&d, `{"type":"stream_event","event":{"type":"message_start"},"parent_tool_use_id":null}`)
	F(&d, `{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"The export now streams rows in batches of 500, so memory stays flat at any size. All 42 export tests pass."}},"parent_tool_use_id":null}`)
	tt_finish(96)
	sc_settle(60)
	sc_shot("compact-3-answer")

	// "/compact" on its own: the reply is the step.
	tt_begin("/compact")
	tt_reply(1)
	mi2 := len(tt_thread().messages) - 1
	for len(d.state.threads[0].messages) <= mi2 do append(&d.state.threads[0].messages, Store_Message{})
	d.state.threads[0].messages[mi2 - 1].from_user = true
	d.state.threads[0].messages[mi2 - 1].text = strings.clone("/compact")
	d.jobs[0].msg_idx = mi2
	rest := FIXTURE_CLAUDE_COMPACT_PAGES
	for line in strings.split_lines_iterator(&rest) do F(&d, line)
	tt_finish(5)
	sc_settle(60)
	sc_shot("compact-4-manual")
	m2 := &tt_thread().messages[mi2]
	testing.expect_value(t, strings.join(m2.steps[:], "|", context.temp_allocator), "Compacted the conversation · 31k → 9.1k tokens")
	testing.expect_value(t, m2.text, "Compacted the conversation · 31k → 9.1k tokens")
}

@(private = "file")
FIXTURE_CLAUDE_COMPACT_PAGES :: #load("testdata/claude_compact.jsonl", string)

// Looking at one step after another while the agent works: with the mouse, from the open rows, and with
// ← and →. The rows stay open and in place, and what is picked stays until the person leaves it.
// DIRI_PAGES_PNG=<dir> also writes the frames (pick-*).
@(test)
test_turn_pages_pick :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/turn-pages-pick-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a") // what another test's steps left
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}
	light, _ := os.lookup_env("DIRI_PAGES_LIGHT", context.temp_allocator)
	if len(light) > 0 do g_app.dark_mode = false

	for long in ([]bool{false, true}) {
		if long { // the pile stands at the end of a chat longer than the window, and grows upward
			tt_begin("What does it do?")
			tt_reply(5)
			for _ in 0 ..< 14 do tt_say("Another paragraph that takes a line or two of the answer, so that the chat is longer than the window and the view follows its end.\n\n")
			tt_finish(5)
			sc_settle(60)
		}
		tt_pick_steps(t, long)
	}
	tt_pick_edge_cases(t)
}

@(private = "file")
tt_pick_steps :: proc(t: ^testing.T, long: bool) {
	tt_begin("Exports time out. Fix it.")
	tt_reply(60)
	add :: proc(k: int) -> int {
		if k % 3 == 2 do return tt_step(fmt.tprintf("I'll look at part %d next.", k), .Narration, .Done, {tool_name = "Narration", output = fmt.tprintf("I'll look at part %d next.", k)})
		si := tt_step(fmt.tprintf("Run check %d", k), .Command, .Running, {tool_name = "Bash", command = fmt.tprintf("bun test part%d", k)})
		tt_end(si, .Done, k % 3 == 0 ? TT_FILE + "\n" + TT_FILE + "\n" + TT_FILE : "ok", 900)
		return si
	}
	for k in 0 ..< 24 do add(k)
	sc_settle(80)

	row_y :: proc(key: int) -> f32 {
		for h in turn_pages_test_rows() do if h.key == key do return h.r.y + h.r.h * 0.5
		return 0
	}
	under :: proc(y: f32) -> int {
		for h in turn_pages_test_rows() do if y >= h.r.y && y < h.r.y + h.r.h do return h.key
		return -1
	}
	pr := turn_pages_test_pile()
	x := pr.x + 200
	tt_move(x, pr.y + turn_pages_test_front_h() + 6)
	sc_settle(40)
	n := len(turn_pages_test_rows())
	testing.expectf(t, n >= 7, "the rows are open (long chat: %v): %d", long, n)
	sc_shot(long ? "pick-1-open-long" : "pick-1-open")

	// One after another, going from a row to the next as a hand does.
	for key in ([?]int{20, 18, 21, 19, 17}) {
		y := row_y(key)
		if !testing.expectf(t, y > 0, "step %d has a row", key) do break
		tt_move(x, y)
		sc_settle(4)
		tt_click(x, row_y(key))
		sc_settle(50)
		tt_move(x + 3, y + 1) // the hand is never still
		sc_settle(40)
		testing.expectf(t, turn_pages_test_pile().y >= g_app.words_wi.clip_vp.y - 1, "the top of step %d is on screen: %v in %v", key, turn_pages_test_pile(), g_app.words_wi.clip_vp)
		testing.expectf(t, turn_pages_test_front() == key, "step %d was picked, %d is in front", key, turn_pages_test_front())
		rows := turn_pages_test_rows()
		if len(rows) > 0 do testing.expectf(t, rows[len(rows) - 1].r.y + TP_FOOT_H < g_app.words_wi.clip_vp.y + g_app.words_wi.clip_vp.h, "after step %d the last row is on screen: %v in %v", key, rows[len(rows) - 1].r, g_app.words_wi.clip_vp)
		testing.expectf(t, len(turn_pages_test_rows()) >= n - 1, "after step %d the rows are still there: %d of %d", key, len(turn_pages_test_rows()), n)
	}
	sc_shot(long ? "pick-2-picked-long" : "pick-2-picked")

	// Up on the card to read it: the rows wait.
	pr = turn_pages_test_pile()
	tt_move(x, pr.y + 40)
	sc_settle(60)
	testing.expect_value(t, turn_pages_test_front(), 17)
	testing.expectf(t, len(turn_pages_test_rows()) >= n - 1, "reading the card keeps the rows: %d", len(turn_pages_test_rows()))

	// New steps come while the pointer is on a row: the row stays under it.
	y := row_y(19)
	tt_move(x, y)
	sc_settle(20)
	y = row_y(19)
	tt_move(x, y)
	for k in 24 ..< 27 {
		add(k)
		sc_settle(20)
		testing.expectf(t, under(y) == 19, "a new step put %d under the pointer", under(y))
	}
	tt_click(x, y)
	sc_settle(40)
	testing.expect_value(t, turn_pages_test_front(), 19)

	// The wheel over the rows goes to the older ones.
	tt_move(x, row_y(20) > 0 ? row_y(20) : y)
	for _ in 0 ..< 40 do sc_frame(Event{kind = .Scroll, x = x, y = g_app.mouse_y, dy = -14})
	sc_settle(40)
	sc_shot(long ? "pick-3-older-long" : "pick-3-older")
	testing.expect(t, row_y(2) > 0, "an early step can be reached")
	if row_y(2) > 0 {
		tt_click(x, row_y(2))
		sc_settle(40)
		testing.expect_value(t, turn_pages_test_front(), 2)
	}

	// The pointer goes away: what was picked stays, the rows close directly to the newest ones without a
	// one-frame jump to scrolled rows, and Esc goes back to the newest.
	tt_move(40, 300)
	closed_seen := false
	for _ in 0 ..< 60 {
		sc_frame()
		rows := turn_pages_test_rows()
		if !closed_seen && len(rows) <= 4 {
			closed_seen = true
			if len(rows) >= 2 do testing.expectf(t, rows[1].key >= 23, "closing scrolled rows skips straight to newest, got %d", rows[1].key)
		}
	}
	testing.expect(t, closed_seen, "rows closed after pointer left")
	testing.expect_value(t, turn_pages_test_front(), 2)
	sc_key(.Escape)
	sc_settle(40)
	testing.expect_value(t, turn_pages_test_front(), 26)

	// An older step still runs, so it is in front: the newest can be picked all the same.
	slow := tt_step("Time the export", .Command, .Running, {tool_name = "Bash", command = "bun run time"}, 9_000)
	last := tt_step("The checks are done.", .Narration, .Done, {tool_name = "Narration", output = "The checks are done."}, 3_000)
	sc_settle(60)
	testing.expect_value(t, turn_pages_test_front(), slow)
	sc_key(.Right)
	sc_settle(20)
	testing.expect_value(t, turn_pages_test_front(), last)
	sc_key(.Left)
	testing.expect_value(t, turn_pages_test_front(), slow)
	pr = turn_pages_test_pile()
	tt_move(x, pr.y + turn_pages_test_front_h() + 6)
	sc_settle(40)
	if yy := row_y(last); testing.expect(t, yy > 0, "the newest has a row") {
		tt_click(x, yy)
		sc_settle(40)
		testing.expect_value(t, turn_pages_test_front(), last)
	}
	tt_end(slow, .Done, "2 s", 9_000)
	tt_move(40, 300)
	sc_key(.Escape)
	sc_settle(60)

	// Rapid arrow presses in the same frame step once per key, not once per frame.
	sc_frame(Event{kind = .Key_Down, key = .Left}, Event{kind = .Key_Down, key = .Left})
	sc_settle(20)
	testing.expect_value(t, turn_pages_test_front(), 26)
	sc_frame(Event{kind = .Key_Down, key = .Right}, Event{kind = .Key_Down, key = .Right})
	sc_settle(20)
	testing.expect_value(t, turn_pages_test_front(), last)

	// The arrows pick the same way: all of the step, a click on a row goes on from there, and a mouse that
	// passes over changes nothing.
	for want in ([?]int{27, 26, 25, 24}) {
		sc_key(.Left)
		sc_settle(20)
		testing.expect_value(t, turn_pages_test_front(), want)
	}
	sc_settle(40)
	testing.expectf(t, turn_pages_test_front_h() > TP_PAGE_H + 40, "all of it shows: %.0f", turn_pages_test_front_h())
	sc_shot(long ? "pick-4-arrow-long" : "pick-4-arrow")
	pr = turn_pages_test_pile()
	tt_move(x, pr.y + 30)
	sc_settle(3)
	tt_move(40, 300)
	sc_settle(20)
	testing.expect_value(t, turn_pages_test_front(), 24)
	sc_key(.Right)
	testing.expect_value(t, turn_pages_test_front(), 25)
	pr = turn_pages_test_pile()
	tt_move(x, pr.y + turn_pages_test_front_h() + 6)
	sc_settle(40)
	if yy := row_y(22); testing.expect(t, yy > 0, "the rows open under a step the arrows picked") {
		tt_click(x, yy)
		sc_settle(40)
		testing.expect_value(t, turn_pages_test_front(), 22)
	}
	for _ in 0 ..< 6 do sc_key(.Right)
	sc_settle(20)
	testing.expect_value(t, turn_pages_test_front(), last)

	// → while new steps wait goes no further than what is there, wheel scrolling keeps holding past 6 s,
	// a menu releases held steps immediately, and a pointer left lying on the rows holds nothing for long.
	tt_move(40, 300)
	sc_key(.Escape)
	sc_settle(40)
	pr = turn_pages_test_pile()
	tt_move(x, pr.y + turn_pages_test_front_h() + 6)
	sc_settle(40)
	tt_move(x, row_y(22))
	sc_settle(5)
	add(32)
	sc_settle(20)
	testing.expect_value(t, turn_pages_test_front(), last)
	sc_key(.Right)
	testing.expect_value(t, turn_pages_test_front(), last)
	// Actively wheeling over the rows for > 6 s without moving the cursor keeps the hold alive.
	for _ in 0 ..< 4 {
		sc_settle(120) // 2 s
		sc_frame(Event{kind = .Scroll, x = x, y = g_app.mouse_y, dy = -28})
	}
	testing.expectf(t, turn_pages_test_front() == last, "wheel scrolling kept the hold alive: %d", turn_pages_test_front())
	// Opening a menu over the rows releases held steps right away.
	g_app.beh.overlay_count = 1
	sc_settle(2)
	g_app.beh.overlay_count = 0
	testing.expectf(t, turn_pages_test_front() == last + 1, "an overlay released the new step: %d", turn_pages_test_front())
	// Holding again and leaving the pointer still releases after 6 s.
	tt_move(x, row_y(22))
	sc_settle(5)
	add(33)
	sc_settle(20)
	testing.expect_value(t, turn_pages_test_front(), last + 1)
	sc_settle(60 * 7)
	testing.expectf(t, turn_pages_test_front() == last + 2, "the new step came: %d", turn_pages_test_front())
	tt_move(40, 300)
	sc_settle(40)

	// What the arrows opened stays when the turn ends, and the next one starts at its top.
	for turn_pages_test_front() > 24 do sc_key(.Left)
	sc_settle(20)

	// After the turn too: a step the arrows opened is whole, and stays when the mouse passes over.
	tt_move(40, 300)
	tt_say("Exports take 2 s now.")
	tt_finish(61)
	sc_settle(80)
	testing.expect_value(t, turn_pages_test_front(), 24)
	pr = turn_pages_test_pile()
	for _ in 0 ..< 5 do sc_frame(Event{kind = .Scroll, x = x, y = pr.y + 40, dy = -20})
	testing.expect(t, turn_pages_test_scrolled() > 0, "a long step scrolls")
	for _ in 0 ..< 3 do sc_key(.Left)
	sc_settle(40)
	testing.expect_value(t, turn_pages_test_scrolled(), f32(0))
	at := turn_pages_test_front()
	testing.expect(t, at >= 0, "a step is open over the answer")
	pr = turn_pages_test_pile()
	tt_move(x, pr.y + 30)
	sc_settle(3)
	tt_move(40, 300)
	sc_settle(20)
	testing.expect_value(t, turn_pages_test_front(), at)
	sc_shot(long ? "pick-5-done-long" : "pick-5-done")
	sc_key(.Escape)
	sc_settle(30)
	testing.expect(t, !turn_pages_leafing(), "Esc goes back to the answer")
}

// Edge cases: stopping a turn releases held steps, and opening rows under a 1-line step in a short viewport
// still leaves room for a multi-line picked step without clipping the last row.
@(private = "file")
tt_pick_edge_cases :: proc(t: ^testing.T) {
	// 1. Stopping a turn while new steps are held releases them immediately.
	tt_begin("Check the build.")
	tt_reply(20)
	for k in 0 ..< 10 {
		si := tt_step(fmt.tprintf("Run check %d", k), .Command, .Running, {tool_name = "Bash", command = fmt.tprintf("bun test c%d", k)})
		tt_end(si, .Done, "ok", 500)
	}
	sc_settle(60)
	pr := turn_pages_test_pile()
	x := pr.x + 200
	tt_move(x, pr.y + turn_pages_test_front_h() + 6)
	sc_settle(40)
	rows := turn_pages_test_rows()
	if testing.expect(t, len(rows) >= 3, "rows opened before stop") {
		tt_move(x, rows[1].r.y + rows[1].r.h * 0.5)
		sc_settle(5)
		held_step := tt_step("Run final check", .Command, .Running, {tool_name = "Bash", command = "bun test final"})
		tt_end(held_step, .Done, "ok", 500)
		sc_settle(10)
		testing.expect_value(t, turn_pages_test_front(), 9)
		turn_pages_stop_pressed("s-a")
		tt_finish(21)
		sc_settle(5)
		testing.expectf(t, turn_pages_test_front() == held_step, "stopping the turn released the held step: %d", turn_pages_test_front())
	}
	tt_move(40, 300)
	sc_settle(40)

	// 2. Short viewport: opening rows under a 1-line step (TP_FOOT_H), then clicking a multi-line step keeps
	// the last row inside the chat viewport.
	short_frame :: proc(events: ..Event) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(events), i32(len(events)), 1100, 560, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
	}
	short_settle :: proc(n := 30) {for _ in 0 ..< n do short_frame()}
	short_shot :: proc(name: string) {
		if len(g_sc.png) == 0 do return
		bg := g_sc.bg
		bg[3] = 1
		cp := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", g_sc.png, name), context.temp_allocator)
		_ = diri_os_headless_render_png(cp, g_sc.qc, 1100, 560, &bg[0])
	}
	tt_begin("Short viewport check.")
	tt_reply(10)
	for k in 0 ..< 11 {
		si := tt_step(fmt.tprintf("Run tall %d", k), .Command, .Running, {tool_name = "Bash", command = fmt.tprintf("bun test tall%d", k)})
		tt_end(si, .Done, TT_FILE + "\n" + TT_FILE, 500)
	}
	// Front step has no output/command body, so its height is TP_FOOT_H (28 pt).
	_ = tt_step("Done quickly.", .Other, .Done, {tool_name = "Tool"})
	short_settle(60)
	pr = turn_pages_test_pile()
	x = pr.x + 200
	short_frame(Event{kind = .Mouse_Move, x = x, y = pr.y + turn_pages_test_front_h() + 6})
	short_settle(40)
	rows = turn_pages_test_rows()
	if testing.expect(t, len(rows) >= 3, "rows opened in short viewport") {
		y := rows[0].r.y + rows[0].r.h * 0.5
		short_frame(Event{kind = .Mouse_Move, x = x, y = y})
		short_settle(4)
		short_frame(Event{kind = .Mouse_Down, x = x, y = y})
		short_frame(Event{kind = .Mouse_Up, x = x, y = y})
		short_settle(50)
		short_shot("pick-6-short-vp")
		testing.expectf(t, turn_pages_test_pile().y >= g_app.words_wi.clip_vp.y - 1, "top of card fits in short viewport: %v in %v", turn_pages_test_pile(), g_app.words_wi.clip_vp)
		rows = turn_pages_test_rows()
		if len(rows) > 0 do testing.expectf(t, rows[len(rows) - 1].r.y + TP_FOOT_H <= g_app.words_wi.clip_vp.y + g_app.words_wi.clip_vp.h + 1, "last row fits in short viewport: %v in %v", rows[len(rows) - 1].r, g_app.words_wi.clip_vp)
	}
	short_frame(Event{kind = .Mouse_Move, x = 40, y = 300})
	short_settle(20)
}

// Regression: while following a live turn in a scrollable chat, step transitions (concurrent running
// commands finishing into a short step while the logo spins) must never shrink the floor and bounce
// the chat text above it, and new wrapped lines of streaming text in TP_TEXT must expand the card
// and update scroll offset on the same frame without 1-frame autoscroll lag.
@(test)
test_turn_pages_live_stream_and_steps_do_not_stutter :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/turn-pages-steady-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	g_sc.png = ""
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(1.0, 1.0), "headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a")
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	was_sm := g_stream_mask_tested
	g_stream_mask_tested = true
	defer {
		g_stream_mask_tested = was_sm
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}

	// Fill prior turns so the chat is well past one viewport and scrolls at the bottom.
	for i in 0 ..< 5 {
		tt_begin(fmt.tprintf("Prior question %d about rendering stability.", i))
		tt_reply(5)
		tt_say("Here is a multi-line prior answer that gives the chat enough height to scroll while following the live reply at the bottom.\n\nSecond paragraph of the prior reply.")
		tt_finish(3)
	}
	sc_settle(30)
	testing.expect(t, g_app.chat_scroll.offset > 50, "chat scrolls before live turn")

	// 1. Live turn with concurrent running steps finishing into a short TP_FOOT_H step.
	tt_begin("Check the build and explain.")
	tt_reply(1)
	sc_settle(5)
	prev_off := g_app.chat_scroll.offset
	backs := 0
	check_no_back :: proc(prev_off: ^f32, backs: ^int) {
		sc_frame()
		if g_app.chat_scroll.offset < prev_off^ - 0.5 do backs^ += 1
		prev_off^ = g_app.chat_scroll.offset
	}

	c1 := tt_step("Run unit tests", .Command, .Running, {tool_name = "Bash", command = "odin test src"}, 2000)
	for _ in 0 ..< 4 do check_no_back(&prev_off, &backs)
	c2 := tt_step("Check lint", .Command, .Running, {tool_name = "Bash", command = "./scripts/check.sh"}, 1000)
	for _ in 0 ..< 8 do check_no_back(&prev_off, &backs)
	c3 := tt_step("Read src/main.odin", .Read, .Running, {tool_name = "Read", file_path = "/w/src/main.odin"})
	tt_end(c3, .Done, TT_FILE, 40)
	for _ in 0 ..< 10 do check_no_back(&prev_off, &backs)
	tt_end(c1, .Done, "ok", 2200)
	tt_end(c2, .Done, "ok", 1400)
	// Follow immediately with a short empty-body step (TP_FOOT_H) while the logo is still spinning.
	pic := tt_step("Read shot.png", .Read, .Running, {tool_name = "Read", file_path = "/w/shot.png"})
	tt_end(pic, .Done, "", 40)
	for _ in 0 ..< 45 do check_no_back(&prev_off, &backs)
	testing.expectf(t, backs == 0, "step transitions during live turn bounced scroll backwards %d times", backs)

	// 2. Pinning a tall step and unpinning must not latch the expanded pinned height into floor_h
	// during the TP_FIT_S hold window.
	other_thread := Store_Thread{id = "s-other"}
	big := tt_step("Read src/turn_pages.odin", .Read, .Running, {tool_name = "Read", file_path = "/w/src/turn_pages.odin"})
	tt_end(big, .Done, TT_FILE, 40)
	sc_settle(40)
	unpinned_h := g_app.chat_scroll.content_h
	pr := turn_pages_test_pile()
	tt_move(pr.x + 200, pr.y + 20)
	sc_settle(5)
	more := turn_pages_test_more()
	if testing.expect(t, more.w > 0, "Show more available for tall step") {
		tt_click(more.x + 10, more.y + 10)
		sc_settle(40)
		pinned_h := g_app.chat_scroll.content_h
		testing.expectf(t, pinned_h > unpinned_h + 40, "pinning expanded content height: %.1f -> %.1f", unpinned_h, pinned_h)
		sc_key(.Escape)
		tt_move(40, 300)
		sc_frame()
		testing.expect(t, turn_pages_thread_moving(tt_thread()), "active thread reports moving while unpinning")
		testing.expect(t, !turn_pages_thread_moving(&other_thread), "unrelated thread does not report moving")
		sc_settle(60)
		testing.expectf(t, g_app.chat_scroll.content_h <= unpinned_h + 1.0, "unpinning latched expanded height into floor_h: before=%.1f after=%.1f", unpinned_h, g_app.chat_scroll.content_h)
	}

	// 3. Streaming text across multiple wrapped lines into TP_TEXT: card expands immediately (including
	// on the first transition from a short step) and scroll offset + rendered text position stay pinned
	// on the same frame (no 1-frame lag).
	short := tt_step("Read icon.png", .Read, .Running, {tool_name = "Read", file_path = "/w/icon.png"})
	tt_end(short, .Done, "", 20)
	sc_settle(40)
	tt_say("Starting the live streamed answer with enough text to exceed a compact step card immediately on frame one.\n\nSecond paragraph on arrival.")
	sc_frame()
	testing.expectf(t, turn_pages_test_front_h() + 0.5 >= turn_pages_test_text_h() + 2 * TP_TEXT_Y, "TP_TEXT clipped on first frame from short step: front=%.1f want=%.1f", turn_pages_test_front_h(), turn_pages_test_text_h() + 2 * TP_TEXT_Y)
	sc_settle(40)
	prev_off = g_app.chat_scroll.offset
	lag_frames := 0
	clipped_frames := 0
	for k in 0 ..< 8 {
		tt_say(fmt.tprintf("\n\nParagraph %d adds enough words to wrap onto a brand new line inside the live text page while following the end of the chat.", k))
		sc_frame()
		if g_app.chat_scroll.offset < prev_off - 0.5 do backs += 1
		if turn_pages_test_front_h() + 0.5 < turn_pages_test_text_h() + 2 * TP_TEXT_Y do clipped_frames += 1
		at1 := tt_text_at("Starting")
		off_after := g_app.chat_scroll.offset
		// A second frame with no new text must not jump either scroll offset or the already-drawn text.
		sc_frame()
		at2 := tt_text_at("Starting")
		if abs(g_app.chat_scroll.offset - off_after) > 0.5 || (at1.y > 0 && at2.y > 0 && abs(at2.y - at1.y) > 0.6) {
			lag_frames += 1
		}
		prev_off = g_app.chat_scroll.offset
	}
	testing.expectf(t, clipped_frames == 0, "TP_TEXT card lagged behind wrapped text on %d frames", clipped_frames)
	testing.expectf(t, lag_frames == 0, "autoscroll lagged 1 frame behind streaming text on %d paragraphs", lag_frames)
	testing.expectf(t, backs == 0, "streaming text bounced scroll backwards %d times", backs)
}

// The line above the pages says the step, the title bar only while that line is out of sight, and the logo
// moves when the step changes, never with time or with the words that come in.
@(test)
test_turn_line_says_the_step :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s: Tt_Split
	defer tt_split_end(&s)
	if !tt_split_begin(t, &s, "turn-line") do return
	said :: proc() -> string {
		head, _ := turn_pages_head(&g_app, tt_thread(), .EN)
		return head
	}
	mark :: proc() -> Reply_Mark {
		th := theme_current(&g_app)
		return turn_pages_mark(&th)
	}
	for i in 0 ..< 12 do append(&tt_thread().messages, Store_Message{from_user = true, text = fmt.aprintf("Line %d of what we talked about before.", i)})
	tt_begin("Exports time out. Fix it.")
	sc_settle()
	th := tt_thread()
	tt_reply(4)
	sc_settle(3)
	r := tt_step("Read src/export.ts", .Read, .Running, {tool_name = "Read", file_path = "/w/src/export.ts"})
	sc_settle(2)
	testing.expect_value(t, said(), "Reading export.ts")
	tt_end(r, .Done, TT_FILE, 40)
	sc_settle(60)
	testing.expect_value(t, said(), "Read export.ts")
	testing.expect(t, turn_pages_line_seen("s-a"), "the line is in view")

	rest := mark()
	for k in 0 ..< 60 {
		sc_frame()
		if mark() == rest do continue
		testing.expectf(t, false, "the logo moved by itself on frame %d", k)
		break
	}
	c := tt_step("Run the export test", .Command, .Running, {tool_name = "Bash", command = "bun test export"})
	moved := false
	for _ in 0 ..< 12 {
		sc_frame()
		moved |= mark() != rest
	}
	testing.expect(t, moved, "a new step moves the logo")
	testing.expect_value(t, said(), "Running the export test")
	sc_settle(90)
	rest = mark()
	d := c
	for k in 0 ..< 6 { // its output comes in: the same step
		tool_detail_upsert("s-a", {msg_idx = len(th.messages) - 1, step_idx = d, output = strings.repeat("ok\n", k + 1, context.temp_allocator), status = .Running})
		sc_frame()
		testing.expect(t, mark() == rest, "output doesn't move the logo")
	}

	// Scrolled up to the prompt: the line is out of sight, so the title bar says the step again.
	pane := g_app.split_vis.pane_rects[s.cpi]
	for _ in 0 ..< 20 do sc_frame(Event{kind = .Scroll, x = pane.x + pane.w * 0.5, y = pane.y + pane.h * 0.4, dy = 200})
	sc_settle(20)
	testing.expect(t, !turn_pages_line_seen("s-a"), "scrolled away from the line")
	for _ in 0 ..< 40 do sc_frame(Event{kind = .Scroll, x = pane.x + pane.w * 0.5, y = pane.y + pane.h * 0.4, dy = -200})
	sc_settle(20)
	testing.expect(t, turn_pages_line_seen("s-a"), "and back at it")
	tt_end(c, .Done, "12 pass", 900)
	tt_say("The export reads every row before it writes the first one.")
	sc_settle(3)
	testing.expect_value(t, said(), "Writing")
	tt_finish(61)
	sc_settle(80)
	testing.expect(t, !turn_pages_line_seen("s-a"), "a finished reply says nothing for the title bar")
}

// A step that starts without anything to show takes no page: the last one stays, and an edit that follows a
// thought never shows the page before the thought for a moment.
@(test)
test_turn_step_with_nothing_to_show :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s: Tt_Split
	defer tt_split_end(&s)
	if !tt_split_begin(t, &s, "turn-empty") do return
	tt_begin("Exports time out. Fix it.")
	sc_settle()
	tt_reply(4)
	r := tt_step("Read src/export.ts", .Read, .Running, {tool_name = "Read", file_path = "/w/src/export.ts"})
	tt_end(r, .Done, TT_FILE, 40)
	sc_settle(60)
	key0 := turn_pages_test_front()
	pic := tt_step("Search the web", .Web, .Running, {tool_name = "WebSearch"})
	sc_settle(60)
	testing.expect(t, turn_pages_test_front() == key0, "nothing to show: the file stays")
	tt_end(pic, .Done, "", 40)

	k := tt_step("Thinking", .Thinking, .Running, {tool_name = "Thinking", output = "Sort once, and give each batch its slice."})
	sc_settle(60)
	thought := turn_pages_test_front()
	h := turn_pages_test_pile().h
	testing.expect(t, thought != key0, "the thought has the page")
	tt_end(k, .Done, "Sort once, and give each batch its slice.", 900)
	e := tt_step("Edited src/batch.ts", .Edit, .Running, {tool_name = "Edit", file_path = "/w/src/batch.ts"})
	for f in 0 ..< 10 {
		sc_frame()
		if turn_pages_test_front() == key0 || turn_pages_test_pile().h > h + 12 {
			testing.expectf(t, false, "frame %d: the older page came back (%.0f tall, was %.0f)", f, turn_pages_test_pile().h, h)
			break
		}
	}
	tool_detail_upsert("s-a", {msg_idx = len(tt_thread().messages) - 1, step_idx = e, new_text = "rows = sortRows(rows)", status = .Running})
	sc_settle(60)
	testing.expect(t, turn_pages_test_front() != key0, "the edit has the page")
}

// Fresh words can be read on a page, and told from the ones that have dried, in every theme and skin.
@(test)
test_theme_fresh_reads_everywhere :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, th: ^Theme, what: string) {
		c := theme_fresh(th)
		page := surface_color(th, 2)
		page[3] = 1
		ratio := contrast_ratio(c, page)
		testing.expectf(t, ratio >= 4.5, "%s: %.2f to 1 on a page", what, ratio)
		far := abs(c[0] - th.text[0]) + abs(c[1] - th.text[1]) + abs(c[2] - th.text[2])
		testing.expectf(t, far > 0.35, "%s: looks like the text (%.2f)", what, far)
	}
	for preset in Theme_Preset do for dark in ([2]bool{false, true}) do for tint in ([2]bool{false, true}) {
		th := theme_build(preset, dark, tint)
		check(t, &th, fmt.tprintf("%v dark=%v tint=%v", preset, dark, tint))
	}
	for id in Skin_Id {
		if id == .Plugin || id == .Default do continue
		th := theme_light()
		skin_apply_theme(&th, id)
		b := blades_box_theme(&th)
		check(t, &b, fmt.tprintf("%v", id))
	}
}

// Black words take the fresh colour too, and only the dark edge under light words keeps its own.
@(test)
test_ink_edge_is_not_a_black_word :: proc(t: ^testing.T) {
	black := Quad{kind = 1, a = 1}
	plain, edged := Draw_List{}, Draw_List{ink_shadow = true}
	testing.expect(t, !ink_is_edge(&plain, black), "a black word")
	testing.expect(t, ink_is_edge(&edged, black), "an edge")
	testing.expect(t, !ink_is_edge(&edged, Quad{kind = 1, r = 0.1, a = 1}), "a dark word beside it")
}

// A mono WAV of `secs` s, loud and quiet like someone talking.
@(private = "file")
tt_wav :: proc(path: string, secs: f32, seed: f32 = 0) {
	RATE :: 16000
	n := int(secs * RATE)
	b := make([]u8, 44 + n * 2, context.temp_allocator)
	copy(b, "RIFF\x00\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00")
	endian.put_u32(b[4:], .Little, u32(36 + n * 2))
	endian.put_u32(b[24:], .Little, RATE)
	endian.put_u32(b[28:], .Little, RATE * 2)
	endian.put_u16(b[32:], .Little, 2)
	endian.put_u16(b[34:], .Little, 16)
	copy(b[36:], "data")
	endian.put_u32(b[40:], .Little, u32(n * 2))
	for i in 0 ..< n {
		at := f32(i) / RATE + seed
		loud := abs(math.sin(at * 9.1)) * abs(math.sin(at * 2.3 + 1)) * (math.sin(at * 0.9 + seed) > -0.55 ? 1 : 0.04)
		endian.put_i16(b[44 + i * 2:], .Little, i16(22000 * loud * math.sin(at * 2 * math.PI * 180)))
	}
	_ = os.write_entire_file(path, b)
}

// Until every audio file on screen was read.
@(private = "file")
tt_heard :: proc(paths: ..string) {
	for _ in 0 ..< 400 {
		sc_frame()
		done := true
		for p in paths do if diri_os_afile_wave(strings.clone_to_cstring(p, context.temp_allocator), nil, &tt_ms) == 0 do done = false
		if done do break
		time.sleep(5 * time.Millisecond)
	}
	sc_settle(60)
}
@(private = "file")
tt_ms: f64
@(private = "file")
tt_outside: int // files that went to another app

// An audio file plays on the page of the step that read or made it, at the end of that step's row, in a
// reply and as an attachment; where none of those is in view, a bar has its controls.
@(test)
test_audio_frames :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return // there it opens in the system's player
	when ODIN_OS == .Linux do if !diri_os_video_plays() do return // and on Linux without ffmpeg
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_tool_dir_test_mu) // where the copies go
	defer sync.mutex_unlock(&g_tool_dir_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/audio-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/out", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PAGES_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	prev_hook := file_open_external_hook
	file_open_external_hook = proc(path: string) {tt_outside += 1}
	tt_outside = 0
	defer {
		file_open_external_hook = prev_hook
		audio_stop()
		g_aud.bar_r = {}
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	tool_details_clear_thread("s-a")
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still_fixed = false
		g_frame_test_dt = 0
		g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	}
	light, _ := os.lookup_env("DIRI_PAGES_LIGHT", context.temp_allocator)
	if len(light) > 0 do g_app.dark_mode = false

	out :: proc(home, name: string) -> string {return fmt.tprintf("%s/out/%s", home, name)}
	// Presses the player of `path` a share of the way along it.
	press :: proc(path: string, k: f32) -> bool {
		#reverse for &h in g_aud.hits[:g_aud.hit_n] do if string(h.path[:h.path_n]) == path {
			tt_click(h.r.x + h.r.w * k, h.r.y + h.r.h * 0.5)
			return true
		}
		return false
	}

	// Gemini listened to a file: its page is the file, not what the tool says in its place.
	tt_wav(out(home, "vocals.wav"), 20.5)
	tt_begin("Cut the voices out of the clip and put them over the song")
	tt_reply(40)
	r1 := tt_step("Read vocals.wav", .Read, .Running, {tool_name = "view_file", file_path = out(home, "vocals.wav")})
	tt_end(r1, .Done, "Showing 0–20500 ms of 20500 ms.\nShowing binary file of type audio/wav (EndTime=20500)", 400)
	tt_keep(r1, home)
	if !testing.expect_value(t, len(tt_media(r1)), 1) do return
	vocals := strings.clone(tt_media(r1)[0], context.temp_allocator)
	vocals = strings.clone(vocals)
	defer delete(vocals)
	tt_heard(vocals)
	sc_shot("a0-read")
	testing.expect_value(t, audio_name(vocals), "vocals.wav")
	pr := turn_pages_test_pile()
	testing.expectf(t, turn_pages_test_front_h() < TP_PAGE_H, "no taller than the player: %.0f", turn_pages_test_front_h())
	testing.expect(t, audio_path_at(pr.x + 40, pr.y + 26) == vocals, "its player is on the page")

	// The button plays it, in place; the page stays closed.
	front := turn_pages_test_front()
	tt_click(pr.x + 30, pr.y + 26)
	testing.expect(t, g_aud.open && g_aud.path == vocals, "a press plays it")
	testing.expect(t, abs(g_aud.dur_ms - 20500) < 60, fmt.tprintf("it knows its length: %v", g_aud.dur_ms))
	testing.expect(t, turn_pages_test_front() == front && !audio_bar_showing(), "where it is")
	// A machine without an output can't play, and says so a moment later. What follows needs no sound then.
	time.sleep(400 * time.Millisecond)
	sc_settle(3)
	heard := g_aud.playing
	testing.expect_value(t, tt_outside, heard ? 0 : 1)
	press(vocals, 0.5)
	testing.expectf(t, g_aud.at_ms > 7000 && g_aud.at_ms < 13000, "a press on the sound goes there: %v", g_aud.at_ms)
	sc_settle(4)
	sc_shot("a1-playing")

	// The next step takes the page: the sound goes on, and the bar has it.
	mk := tt_step("Mix the voices over the song", .Command, .Running, {tool_name = "Bash", command = "python3 build_mix.py --voices out/vocals.wav --song song.wav --out out/mix.wav out/quiet.wav"})
	time.sleep(20 * time.Millisecond)
	tt_wav(out(home, "mix.wav"), 31, 3)
	tt_wav(out(home, "quiet.wav"), 31, 8)
	tt_end(mk, .Done, "loading 2 files\nwrote out/mix.wav\nwrote out/quiet.wav", 2400)
	tt_keep(mk, home)
	testing.expectf(t, len(tt_media(mk)) == 2, "the two it wrote: %v", tt_media(mk))
	mix := strings.clone(tt_media(mk)[0])
	defer delete(mix)
	tt_heard(mix, tt_media(mk)[1])
	sc_shot("a2-made")
	testing.expect(t, turn_pages_test_front_h() > TP_PAGE_H, "the page has both its words and its players")
	if heard {
		testing.expect(t, g_aud.playing && audio_bar_showing(), "the sound goes on, in the bar")
		b := g_aud.bar_play
		testing.expect_value(t, layer_at(&g_app, b.x + 5, b.y + 5), Layer.Player)
		tt_click(b.x + b.w * 0.5, b.y + b.h * 0.5)
		testing.expect(t, !g_aud.playing && audio_bar_showing(), "paused, it stays")
		w := g_aud.bar_wave
		tt_click(w.x + w.w * 0.25, w.y + 4)
		testing.expectf(t, abs(g_aud.at_ms - 20500 * 0.25) < 400, "its timeline: %v", g_aud.at_ms)
		c := g_aud.bar_close
		tt_click(c.x + c.w * 0.5, c.y + c.h * 0.5)
		sc_settle(3)
		testing.expect(t, !g_aud.open && !audio_bar_showing(), "✕ closes it")
	}

	tt_say("The voices sit over the song now:\n\n![The mix](out/mix.wav)\n\nThe quiet one is `out/quiet.wav`, and there was no [third take](out/none.wav).\n\n![](out/none.wav)")
	tt_finish(52)
	reply := strings.clone(out(home, "mix.wav")) // a frame clears what was made before it
	defer delete(reply)
	tt_heard(reply)
	sc_shot("a3-reply")
	testing.expect(t, press(reply, 0.02), "the reply has its player")
	testing.expect(t, g_aud.open && g_aud.path == reply)
	sc_settle(4)
	sc_shot("a4-reply-playing")
	audio_stop()

	// Behind "Worked for": a small one at the end of each row, and the player in an opened one.
	head := g_app.steps_hits[g_app.steps_hit_count - 1].toggle_r
	tt_click(head.x + 20, head.y + 10)
	tt_move(900, 620)
	sc_settle(60)
	sc_shot("a5-worked-for")
	_, row := turn_open_test_rows(r1)
	testing.expect(t, audio_path_at(row.x + row.w - 24, row.y + row.h * 0.5) == vocals, "a small one at the end of its row")
	tt_click(row.x + 60, row.y + row.h * 0.5)
	tt_move(900, 620)
	sc_settle(60)
	_, row = turn_open_test_rows(mk)
	tt_click(row.x + 60, row.y + row.h * 0.5)
	tt_move(900, 620)
	sc_settle(60)
	sc_shot("a6-rows-open")
	_, row = turn_open_test_rows(r1)
	testing.expect(t, audio_path_at(row.x + 60, row.y + row.h + 16) == vocals, "the player in the opened row")

	// Attached: its tile plays it, in the message box and once sent.
	testing.expect(t, composer_add_attachment(&g_app, reply))
	tt_heard(reply)
	sc_shot("a7-composer")
	testing.expect(t, press(reply, 0.3) && g_aud.open && g_aud.path == reply, "the tile in the message box plays it")
	sc_settle(4)
	sc_shot("a8-composer-playing")
	audio_stop()

	// The file is written again. What plays is heard to its end or until it is paused, and looks like
	// itself; then the new one is there, from its start.
	tt_outside = 0
	_ = press(reply, 0.02)
	_ = press(reply, 0.5)
	sc_settle(4)
	was := g_aud.wave
	tt_wav(reply, 3, 5)
	tt_heard(reply)
	if g_aud.playing {
		testing.expectf(t, abs(g_aud.dur_ms - 31000) < 60 && g_aud.at_ms > 10000, "the old one goes on: %v of %v", g_aud.at_ms, g_aud.dur_ms)
		testing.expect(t, g_aud.wave == was, "with its own waveform")
		audio_pause()
	}
	sc_settle(3)
	testing.expect(t, g_aud.open && g_aud.at_ms == 0, "paused, the new one is next")
	sc_shot("a9-replaced")
	testing.expect(t, press(reply, 0.02))
	testing.expectf(t, abs(g_aud.dur_ms - 3000) < 60 && g_aud.at_ms < 1500, "and it is what plays: %v of %v", g_aud.at_ms, g_aud.dur_ms)
	testing.expect(t, g_aud.wave != was)
	audio_stop()

	// Not audio, whatever its name says: it goes to its app, and nothing stays open here.
	bad := strings.clone(out(home, "broken.wav"))
	defer delete(bad)
	_ = os.write_entire_file(bad, "this is no sound")
	tt_heard(bad)
	tt_outside = 0
	audio_toggle(bad)
	sc_settle(3)
	testing.expect(t, !g_aud.open && tt_outside == 1, "a broken one opens outside")
	composer_clear_attachments(&g_app)

	// The file is gone: the step keeps its copy; a name clicked plays in the bar.
	_ = os.remove(out(home, "vocals.wav"))
	testing.expect(t, file_open_shown(&g_app, vocals, file_open_as(vocals), {}))
	sc_settle(3)
	if heard do testing.expect(t, g_aud.open && g_aud.path == vocals)
	audio_stop()

	// A command that made six and a picture: opened, its words and all six are there beside the picture.
	tt_begin("Split the song into its parts")
	tt_reply(5)
	sp := tt_step("Split the song", .Command, .Running, {tool_name = "Bash", command = "python3 split.py song.wav --plot parts.png"})
	time.sleep(20 * time.Millisecond)
	said := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&said)
	for n in ([]string{"bass", "drums", "guitar", "keys", "strings", "voice"}) {
		tt_wav(out(home, fmt.tprintf("%s.wav", n)), 4, f32(len(n)))
		fmt.sbprintf(&said, "wrote out/%s.wav\n", n)
	}
	icon, _ := os.read_entire_file(#directory + "/../assets/icon.png", context.temp_allocator)
	_ = os.write_entire_file(out(home, "parts.png"), icon)
	strings.write_string(&said, "wrote out/parts.png")
	tt_end(sp, .Done, strings.to_string(said), 900)
	tt_keep(sp, home)
	testing.expect_value(t, len(tt_media(sp)), 7)
	tt_say("Six parts.")
	tt_finish(9)
	tt_loaded(sp)
	head = g_app.steps_hits[g_app.steps_hit_count - 1].toggle_r
	tt_click(head.x + 20, head.y + 10)
	tt_move(900, 620)
	sc_settle(60)
	_, row = turn_open_test_rows(sp)
	tt_click(row.x + 60, row.y + row.h * 0.5)
	tt_move(900, 620)
	sc_settle(90)
	for _ in 0 ..< 30 {
		sc_frame(Event{kind = .Scroll, x = 700, y = 300, dy = -60})
	}
	sc_settle(60)
	sc_shot("a10-six-and-a-picture")
	_, row = turn_open_test_rows(sp)
	whole := 0
	top := f32(1e9)
	for &h in g_aud.hits[:g_aud.hit_n] do if h.r.y > row.y + row.h && h.r.y < row.y + 620 && abs(h.r.h - AUD_ROW_NAMED_H) < 0.5 {
		whole += 1
		top = min(top, h.r.y)
	}
	testing.expectf(t, whole == 6, "each player is there whole: %d", whole)
	testing.expectf(t, top > row.y + row.h + 8 * TP_LINE_H, "under all that the command said: %v", top - row.y - row.h)
}

// A file that is still being written is another one at every look. Its waveform comes once it is done, and
// the looks before leave nothing behind that keeps later ones out.
@(test)
test_audio_wave_of_a_growing_file :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	when ODIN_OS == .Linux do if !diri_os_video_plays() do return
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("%s/../build/test-homes", #directory)
	_ = os.make_directory_all(dir)
	path := fmt.ctprintf("%s/grow-%d.wav", dir, os.get_pid())
	defer os.remove(string(path))
	ms: f64
	for i in 1 ..= 80 {
		tt_wav(string(path), f32(i) * 0.05)
		diri_os_afile_wave(path, nil, &ms)
	}
	state: i32
	for _ in 0 ..< 1000 {
		state = diri_os_afile_wave(path, nil, &ms)
		if state != 0 do break
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, state, 1)
	testing.expectf(t, abs(ms - 4000) < 20, "all of it: %v", ms)
}
