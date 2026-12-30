package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"

@(test)
test_new_year_season_edges :: proc(t: ^testing.T) {
	DAY :: i64(86400)
	dec30 := i64(1798588800) // 2026-12-30 00:00 UTC
	at :: proc(unix, offset: i64) -> int {
		day, _ := ny_season(unix, offset)
		return day
	}
	testing.expect_value(t, at(dec30 - 1, 0), 0)
	testing.expect_value(t, at(dec30, 0), 30)
	testing.expect_value(t, at(dec30 + 2 * DAY - 1, 0), 31)
	testing.expect_value(t, at(dec30 + 2 * DAY, 0), 1)
	testing.expect_value(t, at(dec30 + 4 * DAY - 1, 0), 2)
	testing.expect_value(t, at(dec30 + 4 * DAY, 0), 0)
	testing.expect_value(t, at(dec30 - 1, 3600), 30) // the 30th already, an hour east
	testing.expect_value(t, at(dec30, -3600), 0) // still the 29th, an hour west
	testing.expect_value(t, at(dec30 + 365 * DAY, 0), 30) // next year too
	_, hour := ny_season(dec30 + 18 * 3600 + 1800, 0)
	testing.expect_value(t, hour, 18.5)

	testing.expect_value(t, ny_guests_for(0, 12), 0)
	was := ny_guests_for(31, 0)
	for h in 1 ..< 24 { // more and more of them
		n := ny_guests_for(31, f32(h))
		testing.expect(t, n >= was)
		was = n
	}
	testing.expect_value(t, was, NY_GUESTS)
}

@(private = "file")
Nt :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
}

@(private = "file")
nt_frame :: proc(x: ^Nt, events: ..Event) {
	dark: bool
	ime, bg: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), 1280, 800, 1.0 / 60, x.quads, x.cap, &x.qc, &bg, &dark, &ime)
}

@(private = "file")
nt_type :: proc(x: ^Nt, s: string) {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	nt_frame(x, ev)
}

// Frames until nothing asks for another, or -1. The frame's own request is read as app_frame does.
@(private = "file")
nt_rest :: proc(x: ^Nt, most: int) -> int {
	for f in 0 ..< most {
		nt_frame(x)
		if nt_still() do return f
	}
	return -1
}

@(private = "file")
nt_still :: proc() -> bool {
	g := &g_ny
	for b in g.bits[:g.n] do if b.kind != .Lying do return false
	for q in g.guests[:g.guest_n] do if q.y != 0 || q.v != 0 || q.spin != 0 || q.hop > 0 || q.throw > 0 || q.come >= 0 || q.awake > 0 || q.down != 0 && q.down != 1 do return false
	return g.flurry <= 0 && g.midnight <= 0 && g.spark_n == 0 && g.hot_n == 0 && g.lit <= 0 && g.speed == 0 && g.settle >= 1 && !g.moved
}

@(private = "file")
nt_lying :: proc() -> (n: int) {
	for b in g_ny.bits[:g_ny.n] do if b.kind == .Lying do n += 1
	return
}

// One app, one HOME: a new chat, typing, sending, the pile, the ball, the morning after, Reduce Motion, the switch.
@(test)
test_new_year_in_the_app :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/new-year-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	still, fixed := g_marks_still, g_marks_still_fixed
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still, g_marks_still_fixed = still, fixed
		g_ny = NY_FRESH
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	x: Nt
	x.quads = diri_os_headless_quad_buf(&x.cap)
	store_state_destroy(&g_app.client.state)
	wave_fixture(home)
	app_init()
	if !testing.expect(t, store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state)) do return
	g_app.client.has_state = true
	g_app.client.expected = false
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false

	// The rest of the year: nothing is drawn and nothing moves.
	g_ny = NY_FRESH
	start_new_chat_home(&g_app, 0)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	for _ in 0 ..< 60 do nt_frame(&x)
	nt_type(&x, "a")
	testing.expect(t, g_ny.n == 0 && g_ny.guest_n == 0 && g_ny.spark_n == 0 && g_ny.hot_n == 0)
	field_clear(&g_app.composer_field)
	select_agent(&g_app, 0)
	nt_frame(&x)

	// The evening of the 31st, a new chat: they come up, confetti falls and lands, and then it is over.
	g_ny.day, g_ny.hour = 31, 22
	start_new_chat_home(&g_app, 0)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	nt_frame(&x)
	testing.expect(t, g_ny.n > 10, "confetti in the air")
	testing.expect_value(t, g_ny.guest_n, ny_guests_for(31, 22))
	took := nt_rest(&x, 60 * 20)
	testing.expectf(t, took > 0 && took < 60 * 14, "over within 14 s, was %.1f", f32(took) / 60)
	testing.expect(t, nt_lying() > 8, "some of it lies on the composer")
	mid := g_ny.box.x + g_ny.box.w * 0.5
	for q in g_ny.guests[:g_ny.guest_n] {
		testing.expect(t, abs(q.x - mid) > 100, "clear of the heading")
		testing.expect(t, q.x > g_ny.box.x && q.x < g_ny.box.x + g_ny.box.w, "on the composer")
	}

	// Typing: sparks, hot letters, a hop; and all of it cools down.
	for _ in 0 ..< 6 do nt_type(&x, "m")
	testing.expect(t, g_ny.spark_n > 10, "sparks")
	testing.expect_value(t, g_ny.hot_n, 6)
	took = nt_rest(&x, 60 * 5)
	testing.expectf(t, took > 0 && took < 60 * 3, "cold within 3 s, was %.1f", f32(took) / 60)
	nt_frame(&x, Event{kind = .Key_Down, key = .Backspace})
	testing.expect_value(t, g_ny.hot_n, 0)

	// A guest that is clicked turns over, once, and stands again.
	q0 := g_ny.guests[0]
	nt_frame(&x, Event{kind = .Mouse_Down, x = q0.x, y = g_ny.box.y - 20})
	testing.expect(t, g_ny.guests[0].spin != 0, "a somersault")
	nt_frame(&x, Event{kind = .Mouse_Up, x = q0.x, y = g_ny.box.y - 20})
	testing.expect(t, nt_rest(&x, 60 * 5) > 0)

	// Sending: a popper, theirs too, and they are gone with the page.
	before := g_ny.n
	submit_prompt(&g_app, field_str(&g_app.composer_field))
	nt_frame(&x)
	testing.expect(t, g_ny.n >= before + NY_POP, "a popper")
	testing.expect(t, nt_rest(&x, 60 * 14) > 0, "it all comes to rest")
	testing.expect(t, g_ny.leave_n == 0 || g_ny.was_home, "nobody left behind")

	// Many messages: the pile has a height, and the oldest pieces go.
	select_agent(&g_app, 1)
	nt_frame(&x)
	for _ in 0 ..< 12 {
		ny_send()
		for _ in 0 ..< 60 do nt_frame(&x)
	}
	testing.expect(t, nt_rest(&x, 60 * 14) > 0)
	testing.expect(t, nt_lying() > 60 && nt_lying() <= NY_LIE, "a pile, not all of it")
	for h in g_ny.h do testing.expect(t, h >= 0 && h <= NY_DEEP + NY_BIT, "it stops piling up")

	// The pointer sweeps what it passes.
	box := g_ny.box
	was := nt_lying()
	nt_frame(&x, Event{kind = .Mouse_Move, x = box.x + box.w * 0.9, y = box.y - 3})
	nt_frame(&x, Event{kind = .Mouse_Move, x = box.x + box.w * 0.6, y = box.y - 3})
	testing.expect(t, nt_lying() < was - 20, "swept")
	nt_frame(&x, Event{kind = .Mouse_Move, x = 5, y = 5})
	testing.expect(t, nt_rest(&x, 60 * 14) > 0)

	// An agent at work: the ball comes down, slows and is still while it goes on working. A step turns it again.
	set_running :: proc(on: bool) {
		id := agent_id(&g_app.agents[g_app.active_agent])
		for &th in g_app.client.state.threads do if th.id == id do th.running = on
		sync_app_from_daemon(&g_app)
	}
	set_running(true)
	nt_frame(&x)
	testing.expect(t, nt_rest(&x, 60 * 8) > 0, "still, with the agent working")
	testing.expect_value(t, g_ny.ball, 1)
	turn := g_ny.turn
	for _ in 0 ..< 30 do nt_frame(&x)
	testing.expect_value(t, g_ny.turn, turn)
	ny_step()
	nt_frame(&x)
	testing.expect(t, g_ny.turn != turn && !nt_still(), "a step pushes it")
	testing.expect(t, nt_rest(&x, 60 * 8) > 0)
	set_running(false)
	for _ in 0 ..< 60 * 3 do nt_frame(&x)
	testing.expect_value(t, g_ny.ball, 0)

	// Midnight.
	g_ny.day, g_ny.hour = 1, 0
	ny_strike()
	for _ in 0 ..< 60 do nt_frame(&x)
	testing.expect(t, !nt_still(), "it falls")
	testing.expect(t, nt_rest(&x, 60 * 25) > 0, "and is over")

	// The morning after: asleep; typing under one wakes it, and it lies down again.
	g_ny = NY_FRESH
	g_ny.day, g_ny.hour = 1, 10
	start_new_chat_home(&g_app, 0)
	field_clear(&g_app.composer_field)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	nt_frame(&x)
	testing.expect(t, nt_lying() > 100, "what is left of the party")
	asleep := 0
	for q in g_ny.guests[:g_ny.guest_n] do if q.down == 1 do asleep += 1
	testing.expect_value(t, asleep, g_ny.guest_n - 1) // one dozed off on its feet
	for g_ny.caret[0] < g_ny.guests[4].x - 4 do nt_type(&x, "m")
	testing.expect(t, g_ny.guests[4].awake > 0, "woken")
	testing.expect(t, nt_rest(&x, 60 * 20) > 0)
	testing.expect_value(t, g_ny.guests[4].down, 1)

	// Reduce Motion: some of it lies there, they stand there, and nothing moves.
	g_marks_still = true
	g_ny = NY_FRESH
	g_ny.day, g_ny.hour = 31, 22
	field_clear(&g_app.composer_field)
	nt_frame(&x)
	lies := nt_lying()
	nt_type(&x, "hi")
	submit_prompt(&g_app, field_str(&g_app.composer_field))
	start_new_chat_home(&g_app, 0)
	for _ in 0 ..< 5 {
		nt_frame(&x)
		testing.expect(t, nt_still())
	}
	testing.expect(t, lies > 40 && nt_lying() == lies && g_ny.guest_n > 0)

	// Switched off.
	g_ny.off = true
	n0 := g_ny.n
	q1 := x.qc
	nt_frame(&x)
	testing.expect(t, x.qc < q1 - i32(n0) + 5, "none of it is drawn")
	testing.expect(t, ny_in_season() && !ny_on(), "the switch stays there")
}
