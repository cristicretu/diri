package diri

// The subagent dock: what it counts, when it shows, how a face's flow advances, and (with
// -define:SUB_DOCK_PNG_OUT=<dir>) headless renders of the line, the sheet and its opening.
// odin test src ... -define:SUB_DOCK_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_sub_dock_png

import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "core:testing"

SUB_DOCK_PNG_OUT :: #config(SUB_DOCK_PNG_OUT, "")

@(test)
test_sub_dock_counts_and_visibility :: proc(t: ^testing.T) {
	// Rows of the current turn count; an earlier turn's only while still running.
	testing.expect(t, sub_dock_counts_row(5, 3, .Done))
	testing.expect(t, !sub_dock_counts_row(2, 3, .Done))
	testing.expect(t, !sub_dock_counts_row(2, 3, .Failed))
	testing.expect(t, sub_dock_counts_row(2, 3, .Running))

	c: Sub_Dock_Counts
	for st in ([?]Subagent_Status{.Running, .Running, .Running, .Failed, .Done, .Done}) do sub_dock_count_add(&c, st)
	testing.expect_value(t, c, Sub_Dock_Counts{working = 3, failed = 1, done = 2})

	parts: [4]string
	n := sub_dock_summary_parts(c, .EN, &parts)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, strings.join(parts[:n], " · ", context.temp_allocator), "3 working · 1 failed · 2 done")
	n = sub_dock_summary_parts(Sub_Dock_Counts{done = 2}, .EN, &parts)
	testing.expect_value(t, n, 1) // zero parts are left out
	testing.expect_value(t, parts[0], "2 done")

	testing.expect(t, sub_dock_visible(Sub_Dock_Counts{working = 1}, false))
	testing.expect(t, sub_dock_visible(Sub_Dock_Counts{failed = 1}, false)) // stays until the next message
	testing.expect(t, sub_dock_visible(Sub_Dock_Counts{stopped = 1}, false))
	testing.expect(t, sub_dock_visible(Sub_Dock_Counts{done = 2}, true)) // the turn is still going
	testing.expect(t, !sub_dock_visible(Sub_Dock_Counts{done = 2}, false)) // the reply has their results
	testing.expect(t, !sub_dock_visible(Sub_Dock_Counts{}, true))
}

@(test)
test_sub_dock_collect_thread :: proc(t: ^testing.T) {
	th := sub_dock_fixture_thread("dock-collect")
	defer sub_dock_fixture_free(&th)
	c := sub_dock_collect(&th, -1)
	testing.expect_value(t, c, Sub_Dock_Counts{working = 3, failed = 1, done = 2})
	testing.expect_value(t, sub_dock_pad(&th), SUB_DOCK_H + SUB_DOCK_GAP)

	// The turn ends: running ones become stopped, the failed and stopped stay on the line.
	th.running = false
	c = sub_dock_collect(&th, -1)
	testing.expect_value(t, c, Sub_Dock_Counts{failed = 1, stopped = 3, done = 2})
	testing.expect(t, sub_dock_pad(&th) > 0)

	// The person sends the next message: those belong to the last turn now.
	append(&th.messages, Store_Message{from_user = true, text = "next"})
	c = sub_dock_collect(&th, -1)
	testing.expect_value(t, c, Sub_Dock_Counts{})
	testing.expect_value(t, sub_dock_pad(&th), f32(0))

	// Opened from the reply that started them, the sheet still lists all six.
	c = sub_dock_collect(&th, 1)
	testing.expect_value(t, len(g_sub_dock.items), 6)
}

@(test)
test_face_flow_advances_on_steps_only :: proc(t: ^testing.T) {
	f: Face_Flow
	S :: FACE_STEP
	ph, easing := face_flow_update(&f, 4, 10, false)
	testing.expect_value(t, ph, 4 * S) // a face seen first starts settled
	testing.expect(t, !easing)
	ph, easing = face_flow_update(&f, 4, 30, false)
	testing.expect_value(t, ph, 4 * S) // no new step: nothing moves, no frames
	testing.expect(t, !easing)

	ph, easing = face_flow_update(&f, 5, 30, false) // a step lands
	testing.expect_value(t, ph, 4 * S)
	testing.expect(t, easing)
	ph, easing = face_flow_update(&f, 5, 30 + FACE_EASE_SECS * 0.5, false)
	testing.expect(t, ph > 4.8 * S && ph < 5 * S, fmt.tprint(ph)) // ease-out: most of the way at half time
	testing.expect(t, easing)
	ph, easing = face_flow_update(&f, 5, 30 + FACE_EASE_SECS, false)
	testing.expect_value(t, ph, 5 * S)
	testing.expect(t, !easing)

	// A burst moves it at most three steps; a step mid-ease joins that ease: it continues from
	// where it is and the ease still ends when it would have, on the shared frame grid.
	ph, _ = face_flow_update(&f, 12, 40, false)
	end := f.t1
	testing.expect(t, end - 40 >= 0.4 && end - 40 <= 0.8, fmt.tprint(end))
	_, _ = face_flow_update(&f, 12, 40.1, false)
	ph, _ = face_flow_update(&f, 13, 40.1, false)
	testing.expect(t, ph > 5 * S && ph < 8 * S, fmt.tprint(ph))
	testing.expect_value(t, f.t1, end)
	_, _ = face_flow_update(&f, 14, end - 0.05, false) // just before the end: keeps a short tail
	testing.expect(t, f.t1 > end && f.t1 - end <= 0.41, fmt.tprint(f.t1))
	ph, easing = face_flow_update(&f, 14, 42 + FACE_EASE_SECS, false)
	testing.expect(t, abs(ph - 10 * S) < 1e-4, fmt.tprint(ph))
	testing.expect(t, !easing)

	// Reduce Motion: it jumps and never asks for frames.
	ph, easing = face_flow_update(&f, 15, 50, true)
	testing.expect(t, abs(ph - 11 * S) < 1e-4, fmt.tprint(ph))
	testing.expect(t, !easing)
}

// Frames a minute of three running subagents costs, collapsed, vs today's in-reply rows (which
// tick their "· 42s" once a second). `period_ms` = how often each records a step; 0 = none.
sub_dock_sim_minute :: proc(period_ms: int) -> (frames, today, steps: int) {
	flows: [3]Face_Flow
	children: [3]int
	next_frame: f32 = -1
	for ms in 0 ..< 60_000 {
		now := f32(ms) / 1000
		stepped := false
		for i in 0 ..< 3 {
			p := period_ms + i * 700
			if period_ms > 0 && ms % p == (i * 1_900) % p {
				children[i] += 1
				steps += 1
				stepped = true
			}
		}
		tick := ms % 1000 == 0
		if stepped || tick do today += 1 // a step event or the seconds tick draws a frame
		// The app draws when an event lands (a step) or when the dock asked for a frame.
		if !stepped && (next_frame < 0 || now < next_frame) do continue
		frames += 1
		easing_any := false
		for i in 0 ..< 3 {
			_, e := face_flow_update(&flows[i], children[i], now, false)
			easing_any ||= e
		}
		next_frame = easing_any ? now + face_ease_next(now) : -1 // the shared 200 ms grid
	}
	return
}

@(test)
test_sub_dock_idle_frame_budget :: proc(t: ^testing.T) {
	for period in ([?]int{0, 20_000, 7_000}) {
		frames, today, steps := sub_dock_sim_minute(period)
		fmt.printfln("sub dock, 3 working, collapsed, %d steps/min: %d frames/min (today %d)", steps, frames, today)
		if period == 0 do testing.expect_value(t, frames, 0) // thinking without steps: nothing redraws
		testing.expect(t, frames < today, fmt.tprint(frames, today)) // cheaper than the rows at every pace
	}
}

// ── Fixture ──────────────────────────────────────────────────────────────────

@(private = "file")
SUB_FIX :: [?]struct {
	id, desc, st, report: string,
	ago:                  i64,
	children:             []string,
}{
	{"toolu_a1", "Fetch tool-call UI references", "", "", 200, {"Read t3code/WorkLog.tsx", "Fetched rareui.com", "Fetching raw.githubusercontent.com"}},
	{"toolu_b2", "Build the grouped work log", "", "", 260, {"Edited src/state_store.odin", "Ran build.sh", "Running odin test src"}},
	{"toolu_c3", "Review the Linux build", "", "", 175, {"Ran odin check -target:linux_amd64", "Reading term_family.odin"}},
	{"toolu_d4", "Run the Windows cross-check", "failed", "2 errors in term_family.odin: cannot use dterm_fd as Handle", 210, {"Ran build_windows.ps1 -Test", "Ran odin check -target:windows_amd64"}},
	{"toolu_e5", "Check the docs site build", "done", "The docs site builds cleanly; 64 pages, no broken links.", 295, {"Ran site.mjs build"}},
	{"toolu_f6", "Find T3's fold defaults", "done", "T3 folds finished work logs and keeps the live one open.", 120, {"Read WorkLog.tsx"}},
}

sub_dock_fixture_thread :: proc(id: string) -> Store_Thread {
	th: Store_Thread
	th.id = id
	th.running = true
	th.live_from = 1
	append(&th.messages, Store_Message{from_user = true, text = "build the work log and check both platforms"})
	m := Store_Message{text = "Four subagents are on it."}
	now := diri_now_unix()
	for f in SUB_FIX {
		append(&m.steps, subagent_make_record('S', {f.id, fmt.tprint(now - f.ago), "0", "general-purpose", f.desc}, context.allocator))
		for c in f.children do append(&m.steps, subagent_make_record('C', {f.id, "", c}, context.allocator))
		if len(f.st) > 0 do append(&m.steps, subagent_make_record('R', {f.id, f.st, fmt.tprint(f.ago * 1000 / 3), f.report}, context.allocator))
	}
	append(&th.messages, m)
	return th
}

sub_dock_fixture_free :: proc(th: ^Store_Thread) {
	for &m in th.messages {
		for st in m.steps do delete(st)
		delete(m.steps)
	}
	delete(th.messages)
}

// ── Headless renders ─────────────────────────────────────────────────────────

@(private = "file")
DW :: f32(980)
@(private = "file")
DH :: f32(720)

@(private = "file")
g_dock_scene_queued: int // queued follow-ups drawn in the tray (0 = none)

@(private = "file")
DOCK_QUEUED := [?]string{
	"and make sure the failed one tells me why",
	"then rerun the Windows check once it's fixed",
	"also bump the changelog",
}

@(private = "file")
dock_scene :: proc(dl: ^Draw_List, th: ^Store_Thread, tm: ^Theme) {
	sm := size_metrics(.Default)
	cw: f32 = 680
	cx := (DW - cw) * 0.5
	comp_r := Rect{cx - 8, DH - 24 - 96, cw + 16, 96}
	_ = sub_dock_pad(th) // as main.odin's layout does each frame, before the chat draws
	// The conversation: the request, and the reply that started them (its line hides while the
	// dock shows them).
	ub := Rect{cx + cw - 360, 40, 360, 44}
	draw_surface(dl, ub, 2, USER_BUBBLE_R, tm, 0)
	draw_text(dl, "build the work log and check both platforms", ub.x + 14, ub.y + 27, sm.body_pt, tm.text)
	y: f32 = 120
	draw_text(dl, "Four subagents are on it: the references, the work log build, and the two", cx, y, sm.body_pt, tm.text)
	draw_text(dl, "cross-checks. I'll fold their results in as they land.", cx, y + 22, sm.body_pt, tm.text)
	y += 44
	g_sub_dock.reply_count = 0
	_, _ = subagents_draw(dl, &th.messages[1], th.id, 1, cx, y, cw, thread_subagents_live(th, 1), tm, -1, -1, false, .Claude)
	draw_surface(dl, comp_r, 2, 22, tm, 0)
	draw_text(dl, "Queue follow-up...", comp_r.x + 18, comp_r.y + 28, sm.body_pt, tm.text_muted)
	draw_text(dl, "Claude Opus 5.5 · Medium", comp_r.x + 18, comp_r.y + comp_r.h - 16, sm.cap_pt, tm.text_secondary)
	// The composer stack as main.odin draws it: queue tray, then the dock line above it.
	below: f32 = 0
	if g_dock_scene_queued > 0 {
		q: [3]Queued_Message
		for i in 0 ..< g_dock_scene_queued do q[i] = Queued_Message{id = fmt.tprint(i), prompt = DOCK_QUEUED[i]}
		_ = draw_composer_queue_tray(dl, comp_r, q[:g_dock_scene_queued], Composer_Send{busy = true, mode = .Queue}, tm, -1, -1, false, nil)
		below = composer_queue_tray_height(g_dock_scene_queued) + 6
	}
	_ = sub_dock_draw(dl, th, comp_r, comp_r.y - below - SUB_DOCK_GAP, 20, .Claude, tm, -1, -1, false)
}

// Swaps the failed subagent's report for one that runs past the sheet's width.
@(private = "file")
dock_fixture_long_failure :: proc(th: ^Store_Thread) {
	m := &th.messages[1]
	for &st, i in m.steps {
		if !strings.has_prefix(st, "\x1eR\x1ftoolu_d4") do continue
		delete(st)
		m.steps[i] = subagent_make_record('R', {"toolu_d4", "failed", "70000", "build_windows.ps1 stopped at link: term_family.odin(212): cannot use dterm_fd (a Handle on Linux) where Windows expects HANDLE; 2 more errors"}, context.allocator)
	}
}

@(private = "file")
dock_shot :: proc(t: ^testing.T, name: string, th: ^Store_Thread, dark: bool) {
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, DW, DH}}
	tm := theme_build(.Neutral, dark, false)
	draw_rect(&dl, Rect{0, 0, DW, DH}, tm.surfaces[0], 0)
	dock_scene(&dl, th, &tm)
	bg := tm.surfaces[0]
	bg[3] = 1
	path := fmt.tprintf("%s/%s.png", SUB_DOCK_PNG_OUT, name)
	testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, DW, DH, &bg[0]), path)
}

@(test)
test_sub_dock_png :: proc(t: ^testing.T) {
	when SUB_DOCK_PNG_OUT == "" do return
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(SUB_DOCK_PNG_OUT)
	th := sub_dock_fixture_thread("dock-png")
	defer sub_dock_fixture_free(&th)
	g_app.size_tier = .Default
	d := &g_sub_dock
	for dark in ([?]bool{false, true}) {
		mode := dark ? "dark" : "light"
		g_app.elapsed_sec = 3
		d.open = false
		d.open_t = 0
		dock_shot(t, fmt.tprintf("collapsed-%s", mode), &th, dark)
		d.open = true
		d.src_mi = -1
		d.open_t = 1
		d.flow_t = 1.4
		d.done_open = false
		dock_shot(t, fmt.tprintf("open-%s", mode), &th, dark)
		d.done_open = true
		if sm := subagents_for(&th.messages[1], th.id, 1); sm != nil do sm.rows[3].expanded = true
		dock_shot(t, fmt.tprintf("expanded-%s", mode), &th, dark)
		if sm := subagents_for(&th.messages[1], th.id, 1); sm != nil do sm.rows[3].expanded = false
		d.done_open = false
	}
	// With the composer's queue tray: 1 and 3 queued, collapsed and open.
	for dark in ([?]bool{false, true}) {
		mode := dark ? "dark" : "light"
		for n in ([?]int{1, 3}) {
			g_dock_scene_queued = n
			d.open = false
			d.open_t = 0
			dock_shot(t, fmt.tprintf("queued%d-collapsed-%s", n, mode), &th, dark)
			d.open = true
			d.open_t = 1
			dock_shot(t, fmt.tprintf("queued%d-open-%s", n, mode), &th, dark)
		}
		g_dock_scene_queued = 0
	}
	// A failure reason longer than the sheet.
	{
		th2 := sub_dock_fixture_thread("dock-png-long")
		defer sub_dock_fixture_free(&th2)
		dock_fixture_long_failure(&th2)
		d.thread_key = hash.fnv64a(transmute([]u8)th2.id) // already showing this thread, so it keeps the sheet open
		d.open = true
		d.open_t = 1
		dock_shot(t, "long-failure-dark", &th2, true)
		d.open = false
		d.open_t = 0
		dock_shot(t, "long-failure-collapsed-light", &th2, false)
	}
	// The opening, at 60 fps through the real easing, then a second of flow.
	os.make_directory(fmt.tprintf("%s/open", SUB_DOCK_PNG_OUT))
	d.open = false
	d.open_t = 0
	g_app.elapsed_sec = 10
	d.last_clock = 10
	dock_shot(t, "open/000", &th, true)
	d.open = true
	for f in 1 ..< 60 {
		g_app.elapsed_sec += 1.0 / 60.0
		dock_shot(t, fmt.tprintf("open/%03d", f), &th, true)
		free_all(context.temp_allocator)
	}
	d.open = false
}
