package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"

@(test)
test_christmas_season_edges :: proc(t: ^testing.T) {
	DAY :: i64(86400)
	dec20 := i64(1797724800) // 2026-12-20 00:00 UTC
	testing.expect(t, !xm_season(dec20 - 1, 0), "the 19th")
	testing.expect(t, xm_season(dec20, 0), "the 20th from midnight")
	testing.expect(t, xm_season(dec20 + 7 * DAY - 1, 0), "the 26th to its last second")
	testing.expect(t, !xm_season(dec20 + 7 * DAY, 0), "the 27th")
	testing.expect(t, xm_season(dec20 - 1, 3600), "the 20th already, an hour east")
	testing.expect(t, !xm_season(dec20, -3600), "still the 19th, an hour west")
	testing.expect(t, !xm_season(dec20 - 30 * DAY, 0), "20 November")
	testing.expect(t, xm_season(dec20 + 365 * DAY, 0), "next year too")
}

@(private = "file")
Xt :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
}

@(private = "file")
xt_frame :: proc(x: ^Xt, events: ..Event) {
	dark: bool
	ime, bg: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), 1280, 800, 1.0 / 60, x.quads, x.cap, &x.qc, &bg, &dark, &ime)
}

@(private = "file")
xt_type :: proc(x: ^Xt, s: string) {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	xt_frame(x, ev)
}

@(private = "file")
xt_snow :: proc(x: ^Xt) -> (n: int) {
	for q in x.quads[:x.qc] do if q.kind == XM_KIND do n += 1
	return
}

@(private = "file")
xt_deep :: proc() -> (sum: f32) { // points, on average
	for h in g_xm.h[:g_xm.cols] do sum += h
	return sum / f32(max(g_xm.cols, 1))
}

// One app, one HOME: a new chat, typing, sending, switching chats, the switch, Reduce Motion.
@(test)
test_christmas_in_the_app :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/christmas-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	still, fixed := g_marks_still, g_marks_still_fixed
	g_marks_still, g_marks_still_fixed = false, true
	defer {
		g_marks_still, g_marks_still_fixed = still, fixed
		g_xm = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	x: Xt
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
	g_xm = {held = true}
	start_new_chat_home(&g_app, 0)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	for _ in 0 ..< 60 do xt_frame(&x)
	xt_type(&x, "a")
	testing.expect_value(t, xt_snow(&x), 0)
	testing.expect_value(t, g_xm.n, 0)
	testing.expect_value(t, g_xm.lamp_n, 0)
	field_clear(&g_app.composer_field)

	// A new chat: it snows, some of it lands, and then it is over.
	g_xm.on = true
	xt_frame(&x)
	testing.expect(t, g_xm.n > 40, "snow in the air")
	testing.expect(t, g_xm.lamp_n > 0, "a bulb for each chat")
	ended := -1
	for f in 0 ..< 60 * 20 {
		xt_frame(&x)
		if g_xm.n == 0 && g_xm.flurry <= 0 {
			ended = f
			break
		}
	}
	testing.expectf(t, ended > 0 && ended < 60 * 12, "the last flake is gone within 12 s, was %.1f", f32(ended) / 60)
	testing.expect(t, xt_snow(&x) > 40, "it lies on the box")
	for h in g_xm.h[:g_xm.cols] do testing.expect(t, h >= 0 && h <= XM_DEEP, "it stops piling up")
	xt_frame(&x)
	testing.expect(t, !xm_frame_end(true, 0), "at rest no frames are asked for")

	// Typing throws some up; it comes down again.
	before := xt_deep()
	for _ in 0 ..< 6 do xt_type(&x, "m")
	testing.expect(t, g_xm.n > 0, "typing ploughs")
	for _ in 0 ..< 90 do xt_frame(&x)
	testing.expect_value(t, g_xm.n, 0)
	testing.expect(t, xt_deep() > before * 0.8, "most of it is still on the box")

	// Another chat, whose box is empty: that is not sending.
	select_agent(&g_app, 1)
	xt_frame(&x)
	xt_frame(&x)
	testing.expect_value(t, g_xm.n, 0)
	testing.expect(t, xt_deep() > before * 0.7, "still there")

	// Sending shakes it all off.
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	xt_type(&x, "hello")
	for _ in 0 ..< 60 do xt_frame(&x)
	submit_prompt(&g_app, field_str(&g_app.composer_field))
	xt_frame(&x)
	testing.expect(t, g_xm.n > 60, "it comes off")
	testing.expect(t, xt_deep() < 0.05, "the box is clear")
	for _ in 0 ..< 120 do xt_frame(&x)
	testing.expect_value(t, g_xm.n, 0)

	// No composer on screen (a split, a page): what was in the air is gone, and a send there shakes
	// nothing off the next composer.
	xm_snowed()
	xt_type(&x, "m")
	testing.expect(t, g_xm.n > 0, "typing ploughs here too")
	g_xm.sent = true
	_ = xm_frame_end(false, 0)
	testing.expect_value(t, g_xm.n, 0)
	testing.expect(t, !g_xm.sent, "forgotten")
	field_clear(&g_app.composer_field)

	// The pointer brushes it off, only where it goes.
	xm_snowed()
	box := g_xm.box
	xt_frame(&x, Event{kind = .Mouse_Move, x = box.x + box.w * 0.3, y = box.y - 3})
	testing.expect_value(t, g_xm.n, 0)
	left, mid := g_xm.h[4], g_xm.h[g_xm.cols * 4 / 10]
	xt_frame(&x, Event{kind = .Mouse_Move, x = box.x + box.w * 0.5, y = box.y - 3})
	testing.expect(t, g_xm.n > 10, "brushed")
	testing.expect(t, g_xm.h[g_xm.cols * 4 / 10] < mid * 0.6 && abs(g_xm.h[4] - left) < 0.05, "only what it passed")
	for _ in 0 ..< 90 do xt_frame(&x)
	testing.expect_value(t, g_xm.n, 0)
	xt_frame(&x, Event{kind = .Mouse_Move, x = 5, y = 5})

	// Mentions: a hat for an agent, a ribbon and a bow for a file. They settle, and then ask for nothing.
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	xt_type(&x, "@codex @src/main.odin ")
	for _ in 0 ..< 60 do xt_frame(&x)
	hats, bows := 0, 0
	for q in x.quads[:x.qc] do if q.kind == XM_DRESS_KIND {
		if q.u0 < 5 do hats += 1
		else do bows += 1
	}
	testing.expect_value(t, hats, 1)
	testing.expect_value(t, bows, 1)
	testing.expect(t, !xm_frame_end(false, 0), "settled")
	field_clear(&g_app.composer_field)
	xt_frame(&x)
	xt_frame(&x)
	testing.expect_value(t, g_xm.dress_n, 0)
	xt_type(&x, "@src/a.odin") // still being typed: the bow is tied once, not at every letter
	for _ in 0 ..< 60 do xt_frame(&x)
	xt_type(&x, "x")
	testing.expect_value(t, g_xm.dress_n, 1)
	testing.expect(t, g_xm.dress[0].t > XM_DRESS_DUR, "not tied again")
	field_clear(&g_app.composer_field)
	xt_frame(&x)
	xt_frame(&x)

	// A message on its way sheds snow behind it, and more where it lands; all of it is gone in a second.
	xm_carry(Rect{600, 300, 200, 40}, {0, -40}, false)
	some := g_xm.n
	testing.expect(t, some > 0, "a trail")
	for f in g_xm.flakes[:g_xm.n] do testing.expect(t, f.p.y >= 342, "behind it, not over its words")
	xm_carry(Rect{600, 200, 200, 40}, {}, true)
	testing.expect(t, g_xm.n > some + 40, "it lands")
	for _ in 0 ..< 62 do xt_frame(&x)
	testing.expect_value(t, g_xm.n, 0)

	// An agent finishes: light goes along the string once. A chat is closed: its bulb falls. Then rest.
	set_running :: proc(on: bool) {
		for &th in g_app.client.state.threads do if th.id == "t-wave-3" do th.running = on
		sync_app_from_daemon(&g_app)
	}
	set_running(true)
	for _ in 0 ..< 60 do xt_frame(&x)
	testing.expect(t, !g_xm.run)
	set_running(false)
	xt_frame(&x)
	testing.expect(t, g_xm.run, "a run of light")
	i4 := find_agent_idx_by_id(&g_app, "t-wave-4")
	if testing.expect(t, i4 >= 0) do sbg_settle(&g_app, i4, false)
	testing.expect_value(t, g_xm.fall_n, 1)
	for _ in 0 ..< 60 * 3 do xt_frame(&x)
	testing.expect(t, !g_xm.run && g_xm.fall_n == 0, "over")
	testing.expect(t, !xm_frame_end(false, 0), "at rest again")

	// Reduce Motion: it lies there, whatever happens.
	xm_snowed()
	g_marks_still = true
	was := xt_deep()
	xt_type(&x, "hi")
	submit_prompt(&g_app, field_str(&g_app.composer_field))
	start_new_chat_home(&g_app, 0)
	for _ in 0 ..< 10 do xt_frame(&x)
	testing.expect_value(t, g_xm.n, 0)
	testing.expect(t, abs(xt_deep() - was) < 0.05, "nothing moved")
	testing.expect(t, xt_snow(&x) > 40, "and it is drawn")

	// Switched off.
	g_xm.off = true
	xt_frame(&x)
	testing.expect_value(t, xt_snow(&x), 0)
	testing.expect_value(t, g_xm.lamp_n, 0)
}
