package diri

import "base:runtime"
import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The light on a copy (copy_sheen.odin): its timeline, then real clicks and ⌘C through the app's own
// frames, with a clipboard of their own.

@(test)
test_copy_sheen_timeline :: proc(t: ^testing.T) {
	for still in ([?]bool{false, true}) {
		sec := copy_sheen_sec(still)
		p, ok := copy_sheen_progress(0, still)
		testing.expect(t, ok && p == 0, "lit on the frame of the copy")
		last := f32(-1)
		for i in 0 ..< 32 {
			q, on := copy_sheen_progress(sec * f64(i) / 32, still)
			testing.expect(t, on && q > last && q < 1)
			last = q
		}
		_, ok = copy_sheen_progress(sec, still)
		testing.expect(t, !ok, "over at its end")
	}
	testing.expect(t, copy_sheen_sec(false) >= 0.14 && copy_sheen_sec(false) <= 0.18)
	testing.expect_value(t, copy_sheen_sec(true), 0.12)
}

@(test)
test_copy_sheen_crosses_all_of_any_shape :: proc(t: ^testing.T) {
	for b in ([?]Rect{{0, 0, 12, 18}, {40, 900, 700, 240}, {-20, 0, 60, 1400}, {5, 5, 2400, 18}}) {
		reach := (b.w * COPY_SHEEN_AXIS.x + b.h * COPY_SHEEN_AXIS.y) * 0.5
		head, tail := copy_sheen_head(b, 0)
		testing.expectf(t, abs(head + reach) < 0.01, "%v starts on the first corner", b)
		end, _ := copy_sheen_head(b, 1)
		testing.expectf(t, abs(end - reach - tail) < 0.01, "%v: the tail leaves the last corner", b)
		for i in 1 ..= 20 {
			next, _ := copy_sheen_head(b, f32(i) / 20)
			testing.expect(t, next > head, "it only goes forward")
			head = next
		}
	}
}

@(private = "file")
cs_quads :: proc(kind: f32) -> (n: int, first: Quad) {
	for q in g_sc.quads[:g_sc.qc] do if q.kind == kind {
		if n == 0 do first = q
		n += 1
	}
	return
}

@(private = "file")
cs_live :: proc() -> (n: int) {
	for s in g_copy_sheens do if s.on != .None do n += 1
	return
}

@(private = "file")
cs_click :: proc(r: Rect) {
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y}, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}, Event{kind = .Mouse_Up, x = x, y = y})
}

@(private = "file")
cs_drag :: proc(x0, y0, x1, y1: f32) {
	sc_frame(Event{kind = .Mouse_Move, x = x0, y = y0})
	sc_frame(Event{kind = .Mouse_Down, x = x0, y = y0, key = Key_Code(1)})
	for i in 1 ..= 4 do sc_frame(Event{kind = .Mouse_Move, x = x0 + (x1 - x0) * f32(i) / 4, y = y0 + (y1 - y0) * f32(i) / 4})
	sc_frame(Event{kind = .Mouse_Up, x = x1, y = y1})
	sc_settle(3)
}

@(private = "file")
cs_run :: proc(t: ^testing.T, word: string) -> Rect {
	wi := &g_app.words_wi
	for r in wi.runs[:wi.run_count] do if strings.contains(r.text, word) do return r.r
	testing.expectf(t, false, "%q is on screen", word)
	return {}
}

@(private = "file")
cs_clip :: proc() -> string {
	buf := make([]u8, 1 << 14, context.temp_allocator)
	return string(buf[:max(0, int(diri_os_clipboard_get(raw_data(buf), i32(len(buf)))))])
}

// Runs what is lit to its end, and checks that nothing is left after it.
@(private = "file")
cs_run_out :: proc(t: ^testing.T, what: string, sec: f64) {
	from := g_app.elapsed_sec
	for _ in 0 ..< 60 {
		if cs_live() == 0 do break
		sc_frame()
	}
	took := g_app.elapsed_sec - from
	testing.expectf(t, took >= sec - 0.001 && took < sec + 2 * g_frame_test_dt, "%s: over after %.3f s", what, took)
	sc_frame()
	n, _ := cs_quads(COPY_SHEEN_KIND)
	testing.expectf(t, n == 0, "%s: nothing drawn after", what)
	testing.expectf(t, !copy_sheen_frame_end(g_app.elapsed_sec), "%s: and no frame asked for", what)
}

@(test)
test_copy_sheen_on_real_copies :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_clip_test_mu)
	defer sync.mutex_unlock(&g_clip_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/copy-sheen-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	diri_os_wake_owner_only(true)
	diri_os_clipboard_use_private(true)
	still, fixed := g_marks_still, g_marks_still_fixed
	g_marks_still, g_marks_still_fixed = false, true
	g_copy_sheens = {}
	haptic_test_begin()
	ts: ^Term_Session
	defer {
		haptic_test_end()
		g_copy_sheens = {}
		g_marks_still, g_marks_still_fixed = still, fixed
		g_frame_test_dt = 0
		g_app.words_sel = {}
		words_keep_sync(&g_app)
		diri_os_clipboard_use_private(false)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.agent_count, g_app.active_agent = 0, -1
		if ts != nil {
			g_app.terms[0] = nil
			term_session_destroy(ts)
		}
	}

	state := fmt.tprintf(`{{"version":1,"prefs":{{"onboarding_completed":true,"sidebar_width":260.0}},"groups":[{{"name":"p","path":"%s/p"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Code","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"text":"Show it"}},{{"text":"Opening words of the reply, long enough that they take more than one line of the chat, so that the light has two rows to cross and not only one of them, ending here.\n\n`+"```ts\\nconst a = 1\\nconst b = 2\\n```"+`\n\nBetween.\n\n$$\nx^2 + y^2\n$$\n\nLast."}}]}}]}}`, home, home, diri_now_unix())
	if !sc_load(t, home, state, "s-a") do return
	g_frame_test_dt = 1.0 / 120
	sc_settle(10)
	wi := &g_app.words_wi
	if !testing.expect_value(t, wi.copy_count, 2) do return

	// A code block, with the pointer: on the clipboard and lit in the same frame, one tap.
	cs_click(wi.copies[0].r)
	testing.expect_value(t, cs_clip(), "const a = 1\nconst b = 2")
	n, q := cs_quads(COPY_SHEEN_KIND)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, q.corner_radius, 12)
	card := Rect{q.x, q.y, q.w, q.h}
	testing.expect(t, rect_contains(card, wi.copies[0].r.x, wi.copies[0].r.y) && !rect_contains(card, wi.copies[1].r.x, wi.copies[1].r.y), "on its own card")
	testing.expect_value(t, len(g_haptic_taps), 1)
	testing.expect_value(t, g_haptic_taps[0].h, Haptic.Alignment)

	// The LaTeX card while the code is still lit: both. The code's again: it starts over, still two.
	sc_settle(5)
	cs_click(wi.copies[1].r)
	testing.expect_value(t, cs_live(), 2)
	n, _ = cs_quads(COPY_SHEEN_KIND)
	testing.expect_value(t, n, 2)
	sc_settle(5)
	cs_click(wi.copies[0].r)
	testing.expect_value(t, cs_live(), 2)
	testing.expect_value(t, len(g_haptic_taps), 3)
	cs_run_out(t, "cards", COPY_SHEEN_SEC)

	// ⌘C on selected text: its rows, no tap, and the selection stays.
	a, b := cs_run(t, "Opening"), cs_run(t, "ending")
	cs_drag(a.x + 1, a.y + 8, b.x + b.w, b.y + 8)
	sc_frame(Event{kind = .Key_Down, key = .C, mods = MOD_CMD})
	testing.expect(t, strings.has_prefix(cs_clip(), "Opening words"))
	testing.expect(t, g_app.words_sel.active)
	testing.expect_value(t, cs_live(), 1)
	n, q = cs_quads(COPY_SHEEN_KIND)
	testing.expect(t, n >= 1 && q.y >= a.y - 4 && q.y + q.h <= b.y + b.h + 4, "only the rows it is on")
	testing.expect_value(t, len(g_haptic_taps), 3)
	cs_run_out(t, "⌘C", COPY_SHEEN_SEC)

	// Copy in the selection bar: a tap, and the light though the selection is gone.
	pressed := false
	for h in g_msg_act.hits[:g_msg_act.hit_count] do if h.act == .Sel_Copy {
		cs_click(h.r)
		pressed = true
		break
	}
	testing.expect(t, pressed && !g_app.words_sel.active)
	n, _ = cs_quads(COPY_SHEEN_KIND)
	testing.expect(t, n >= 1)
	testing.expect_value(t, len(g_haptic_taps), 4)
	cs_run_out(t, "the bar", COPY_SHEEN_SEC)

	// Nothing selected: ⌘C lights nothing.
	sc_frame(Event{kind = .Key_Down, key = .C, mods = MOD_CMD})
	testing.expect_value(t, cs_live(), 0)

	// Reduce Motion: a still tint of the card for a shorter time, and no tap.
	g_marks_still = true
	cs_click(wi.copies[0].r)
	testing.expect_value(t, cs_live(), 1)
	n, _ = cs_quads(COPY_SHEEN_KIND)
	testing.expect_value(t, n, 0)
	tint :: proc(card: Rect) -> f32 {
		for q in g_sc.quads[:g_sc.qc] do if q.kind == 0 && q.x == card.x && q.y == card.y && q.w == card.w && q.h == card.h && q.a > 0.001 && q.a <= COPY_SHEEN_STILL_INK do return q.a
		return 0
	}
	first := tint(card)
	testing.expect(t, first > COPY_SHEEN_STILL_INK * 0.8, "it starts near its strongest")
	sc_settle(6)
	testing.expect(t, tint(card) > 0 && tint(card) < first, "it only fades")
	testing.expect_value(t, len(g_haptic_taps), 4)
	for _ in 0 ..< 20 do sc_frame()
	testing.expect(t, cs_live() == 0 && tint(card) == 0)
	g_marks_still = false

	// A terminal selection: a quad a row, inside the selected cells.
	ts = term_session_create(80, 24, true)
	g_app.terms[0] = ts
	ai := g_app.agent_count
	g_app.agents[ai] = Agent_Thread{data = Terminal_Data{slot = 0}, group = -1}
	g_app.agents[ai].id_len = copy(g_app.agents[ai].id_buf[:], "term-sheen")
	g_app.agent_count += 1
	select_agent(&g_app, ai)
	sc_settle(4)
	term_feed(ts, transmute([]u8)string("one two three\r\nfour five six\r\nseven eight\r\n"))
	term_select_word(ts, 5, 1)
	sc_settle(2)
	sc_frame(Event{kind = .Key_Down, key = .C, mods = MOD_CMD})
	testing.expect_value(t, cs_clip(), "five")
	n, q = cs_quads(COPY_SHEEN_KIND)
	testing.expect_value(t, n, 1)
	testing.expect(t, q.corner_radius == 0 && q.w > 20 && q.w < 80, "the word, not the row")
	testing.expect_value(t, len(g_haptic_taps), 4)
	cs_run_out(t, "terminal", COPY_SHEEN_SEC)

	// A program setting the clipboard lights the selection only when that is the text it took.
	osc :: proc(ts: ^Term_Session, s: string) {
		enc, _ := base64.encode(transmute([]u8)s, allocator = context.temp_allocator)
		term_feed(ts, transmute([]u8)fmt.tprintf("\x1b]52;c;%s\x07", enc))
	}
	osc(ts, "something else")
	testing.expect_value(t, cs_live(), 0)
	osc(ts, "five")
	testing.expect_value(t, cs_clip(), "five")
	testing.expect_value(t, cs_live(), 1)
	cs_run_out(t, "a program's copy", COPY_SHEEN_SEC)

	// More at once than there is room for: the oldest goes.
	for i in 1 ..= COPY_SHEEN_MAX + 1 {
		copy_sheen_start(.Card, u64(i))
		sc_frame()
	}
	testing.expect_value(t, cs_live(), COPY_SHEEN_MAX)
	for s in g_copy_sheens do testing.expect(t, s.key != 1)
}
