package diri

import "core:sync"
import "core:testing"

// A fake trackpad: what was played, and on which frame.
Haptic_Tap :: struct {
	h:     Haptic,
	frame: int,
}

@(thread_local)
g_haptic_taps: [dynamic]Haptic_Tap
@(thread_local)
g_haptic_frame: int

haptic_test_sink :: proc(h: Haptic) {
	append(&g_haptic_taps, Haptic_Tap{h, g_haptic_frame})
}

haptic_test_begin :: proc() {
	clear(&g_haptic_taps)
	g_haptic_frame = 0
	g_haptic_sink = haptic_test_sink
}

haptic_test_end :: proc() {
	g_haptic_sink = nil
	delete(g_haptic_taps)
	g_haptic_taps = nil
	g_haptic_pointer = false
}

@(test)
haptic_test_only_pointer_events_count :: proc(t: ^testing.T) {
	defer g_haptic_pointer = false
	for k in ([]Event_Kind{.Mouse_Down, .Mouse_Up, .Right_Mouse_Down, .Middle_Click, .Drag_Update, .Drop_Files}) {
		g_haptic_pointer = false
		haptic_note_event(Event{kind = k})
		testing.expectf(t, g_haptic_pointer, "%v is the pointer", k)
	}
	for k in ([]Event_Kind{.Key_Down, .Text, .Scroll, .Resize, .Notify_Open, .Mouse_Move}) {
		g_haptic_pointer = true
		haptic_note_event(Event{kind = k})
		testing.expectf(t, !g_haptic_pointer, "%v is not", k)
	}
}

// Rows settled together land together: one tap on the frame the count ticks, whoever settled how many.
@(private = "file")
haptic_ad_batch :: proc(t: ^testing.T, pointer: []bool) -> (taps: int, tap_frame: int, tick_frame: int) {
	app := new(App_State)
	defer free(app)
	g_ad = Archive_Dissolve{tick = -1}
	g_ad.n = len(pointer)
	for p, k in pointer {
		r := &g_ad.rows[k]
		r^ = Ad_Row{idx = -1, placed = true, grains = true, delay = f32(k) * AD_STAGGER_S, pointer = p}
		copy(r.id[:], "gone")
		r.id_len = 4
	}
	g_ad.arrive = f32(len(pointer) - 1) * AD_STAGGER_S + AD_ARRIVE_S
	haptic_test_begin()
	defer haptic_test_end()
	tick_frame = -1
	for f in 0 ..< 120 {
		g_haptic_frame = f
		ad_frame_begin(app, 1.0 / 60)
		if g_ad.tick == 0 && tick_frame < 0 do tick_frame = f
	}
	taps = len(g_haptic_taps)
	tap_frame = -1
	if taps > 0 {
		tap_frame = g_haptic_taps[0].frame
		testing.expect_value(t, g_haptic_taps[0].h, Haptic.Generic)
	}
	return
}

@(test)
haptic_test_archive_lands_once :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_ad_test_mu)
	defer sync.mutex_unlock(&g_ad_test_mu)
	saved := g_ad
	defer g_ad = saved

	taps, tap_frame, tick_frame := haptic_ad_batch(t, {true})
	testing.expect_value(t, taps, 1)
	testing.expect(t, tick_frame > 0, "the count ticked")
	testing.expect_value(t, tap_frame, tick_frame) // the frame the count ticks

	taps, tap_frame, tick_frame = haptic_ad_batch(t, {true, true, true})
	testing.expect_value(t, taps, 1) // three rows, one landing
	testing.expect_value(t, tap_frame, tick_frame)

	taps, _, _ = haptic_ad_batch(t, {false, true})
	testing.expect_value(t, taps, 1)

	taps, _, tick_frame = haptic_ad_batch(t, {false, false})
	testing.expect_value(t, taps, 0) // ⌫: the finger on the trackpad did nothing
	testing.expect(t, tick_frame > 0, "the count still ticks")
}

// ad_begin takes who settled it from the event being handled.
@(test)
haptic_test_archive_begin_notes_the_pointer :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return // the settle crumble is macOS-only (ad_begin returns false elsewhere)
	test_app_wide_lock() // g_ad_motion makes every settle crumble, in other tests too (canvas_tests.odin)
	defer test_app_wide_unlock()
	sync.mutex_lock(&g_ad_test_mu)
	defer sync.mutex_unlock(&g_ad_test_mu)
	saved := g_ad
	defer g_ad = saved
	g_ad_motion = true
	defer g_ad_motion = false
	defer g_haptic_pointer = false
	app := new(App_State)
	defer free(app)
	app.sbg.valid = true
	app.agent_count = 2
	app.sbg.pass = 3
	for i in 0 ..< 2 {
		app.sbg.section[i] = .Active
		app.sbg.row_pass[i] = 3
		a := &app.agents[i]
		a.id_buf[0] = u8('a' + i)
		a.id_len = 1
	}
	g_ad = Archive_Dissolve{tick = -1}
	g_haptic_pointer = true
	testing.expect(t, ad_begin(app, 0))
	g_haptic_pointer = false
	testing.expect(t, ad_begin(app, 1))
	testing.expect(t, g_ad.rows[0].pointer && !g_ad.rows[1].pointer, "clicked, then ⌫")
}

@(test)
haptic_test_drop_lens :: proc(t: ^testing.T) {
	haptic_test_begin()
	defer haptic_test_end()
	l: Drop_Lens
	pane := Rect{0, 0, 400, 760}
	other := Rect{400, 0, 400, 760}

	g_haptic_frame = 0
	_ = drop_lens_step(&l, false, 10, 10, pane, 1.0 / 60)
	testing.expect_value(t, len(g_haptic_taps), 0) // a drag over nothing that takes it

	// It comes up: one soft tap on that frame; moving it, even into another pane, is not another.
	for f in 1 ..< 60 {
		g_haptic_frame = f
		_ = drop_lens_step(&l, true, 100 + f32(f) * 5, 200, f < 30 ? pane : other, 1.0 / 60)
	}
	testing.expect_value(t, len(g_haptic_taps), 1)
	testing.expect_value(t, g_haptic_taps[0], Haptic_Tap{.Alignment, 1})

	// The drop: one tap, before the frame that starts the ripple. A second drop event is nothing.
	g_haptic_frame = 60
	drop_lens_on_drop(&l, 300, 200)
	drop_lens_on_drop(&l, 300, 200)
	testing.expect_value(t, len(g_haptic_taps), 2)
	testing.expect_value(t, g_haptic_taps[1], Haptic_Tap{.Generic, 60})
	for drop_lens_step(&l, false, 0, 0, {}, 1.0 / 60) {}
	testing.expect_value(t, len(g_haptic_taps), 2) // the ripple runs out silently

	// A drag that leaves without dropping: no tap on the way out, one again if it comes back.
	_ = drop_lens_step(&l, true, 100, 100, pane, 1.0 / 60)
	for drop_lens_step(&l, false, 0, 0, {}, 1.0 / 60) {}
	drop_lens_on_drop(&l, 100, 100) // dropped where nothing takes it: the lens was gone
	testing.expect_value(t, len(g_haptic_taps), 3)
	testing.expect_value(t, g_haptic_taps[2].h, Haptic.Alignment)
}
