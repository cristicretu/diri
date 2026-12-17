package diri

import "core:sync"
import "core:testing"

// The trackpad and the wheel over a Scroll_Area, one event and one frame at a time.

SPT_VIEW :: f32(600)
SPT_DT   :: f32(1.0 / 120)

@(private = "file")
spt_area :: proc(offset: f32) -> Scroll_Area {
	return {offset = offset, content_h = 2000} // 1400 to scroll
}

@(private = "file")
spt_event :: proc(sa: ^Scroll_Area, dy: f32, ph: Scroll_Phase) {
	ev := [1]Event{{kind = .Scroll, dy = dy, phase = i32(ph)}}
	scroll_frame_begin(ev[:])
	scroll_area_wheel(sa, dy, SPT_VIEW, i32(ph))
}

// Frames until nothing moves; -1 if it never stops.
@(private = "file")
spt_rest :: proc(sa: ^Scroll_Area) -> (frames: int, most: f32) {
	for n in 0 ..< 600 {
		if !scroll_area_step(sa, SPT_VIEW, SPT_DT) do return n, most
		most = max(most, abs(sa.over))
	}
	return -1, most
}

@(test)
test_scroll_pull_past_an_end_stretches_and_comes_back_to_rest :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // app_frame in another test sets the same flags
	defer sync.mutex_unlock(&g_dterm_test_mu)
	g_marks_still = false
	defer g_scroll_fingers = false
	sa := spt_area(20)
	// Dragged down past the top: one to one until the edge, then less and less.
	spt_event(&sa, 20, .Began)
	testing.expect_value(t, sa.offset, 0)
	testing.expect_value(t, sa.over, 0)
	shown, step := f32(0), f32(1e6)
	for _ in 0 ..< 40 {
		spt_event(&sa, 20, .Changed)
		d := shown - scroll_shown(&sa)
		testing.expectf(t, d > 0 && d < 20 && d < step, "each 20 pt of finger shows less than the last: %.2f after %.2f", d, step)
		shown, step = scroll_shown(&sa), d
	}
	testing.expectf(t, sa.offset == 0 && sa.over < -100 && sa.over > -SPT_VIEW, "800 pt of finger shows %.0f", -sa.over)
	testing.expect(t, !scroll_area_step(&sa, SPT_VIEW, SPT_DT), "fingers holding still ask for no frames")

	// Let go: straight home, with no swing past it, then nothing more to draw.
	spt_event(&sa, 0, .Ended)
	prev := sa.over
	n := 0
	for scroll_area_step(&sa, SPT_VIEW, SPT_DT) {
		testing.expectf(t, sa.over <= 0 && sa.over > prev, "frame %d: %.2f after %.2f", n, sa.over, prev)
		prev = sa.over
		n += 1
		if n > 600 do break
	}
	testing.expectf(t, n > 20 && n < 90, "at rest after %d frames at 120 Hz", n)
	testing.expect_value(t, scroll_shown(&sa), 0)
	for _ in 0 ..< 5 do testing.expect(t, !scroll_area_step(&sa, SPT_VIEW, SPT_DT), "idle asks for no frames")

	// Cancelled does the same, and so does a lift that another view got.
	for lift in 0 ..< 2 {
		sa = spt_area(1400)
		spt_event(&sa, -80, .Began)
		testing.expect(t, sa.over > 0, "past the end")
		if lift == 0 do spt_event(&sa, 0, .Cancelled)
		else do g_scroll_fingers = false
		frames, _ := spt_rest(&sa)
		testing.expect(t, frames > 0, "comes back")
		testing.expect_value(t, scroll_shown(&sa), 1400)
	}
}

@(test)
test_scroll_fling_bounces_once_off_the_end :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // app_frame in another test sets the same flags
	defer sync.mutex_unlock(&g_dterm_test_mu)
	g_marks_still = false
	defer g_scroll_fingers = false
	sa := spt_area(1300)
	spt_event(&sa, -30, .Began)
	spt_event(&sa, 0, .Ended)
	for dy in ([?]f32{-40, -38, -36}) do spt_event(&sa, dy, .Momentum)
	testing.expect_value(t, sa.offset, 1400)
	most, frames := f32(0), 0
	for scroll_area_step(&sa, SPT_VIEW, SPT_DT) && frames < 600 {
		spt_event(&sa, -20, .Momentum) // macOS goes on sending the rest of the fling
		most = max(most, sa.over)
		testing.expect(t, sa.over >= 0, "never past the other way")
		frames += 1
	}
	testing.expectf(t, most > 10 && most < 200, "bounces %.0f pt", most)
	testing.expectf(t, frames < 120, "at rest after %d frames", frames)
	spt_event(&sa, -5, .Momentum)
	testing.expect(t, sa.over == 0 && !scroll_area_step(&sa, SPT_VIEW, SPT_DT), "what is left of the fling does not bounce again")
	spt_event(&sa, 30, .Began)
	testing.expect_value(t, scroll_shown(&sa), 1370) // and the next touch moves it one to one

	// Caught in the middle of the way back, the fingers take it from where it is.
	sa = spt_area(0)
	spt_event(&sa, 200, .Began)
	spt_event(&sa, 0, .Ended)
	for _ in 0 ..< 4 do _ = scroll_area_step(&sa, SPT_VIEW, SPT_DT)
	at := sa.over
	spt_event(&sa, 0, .Began)
	testing.expectf(t, abs(sa.over - at) < 0.05, "caught at %.2f, was %.2f", sa.over, at)
}

@(test)
test_scroll_without_phases_or_motion_stops_dead :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // app_frame in another test sets the same flags
	defer sync.mutex_unlock(&g_dterm_test_mu)
	g_marks_still = false
	defer g_scroll_fingers = false
	// Linux, Windows and the app's own scrolling: no phase.
	sa := spt_area(10)
	spt_event(&sa, 400, .None)
	testing.expect(t, sa.offset == 0 && sa.over == 0 && !scroll_area_step(&sa, SPT_VIEW, SPT_DT))

	// A notch glides, as far as the notch says, and stops at the end without a stretch.
	sa = spt_area(500)
	spt_event(&sa, -40, .Notch)
	testing.expect(t, sa.offset > 500 && sa.offset < 540, "moves in the frame the notch arrives, not all at once")
	spt_event(&sa, -40, .Notch)
	frames, over := spt_rest(&sa)
	testing.expectf(t, frames > 4 && frames < 48, "two notches settle in %d frames", frames)
	testing.expect(t, abs(sa.offset - 580) < 0.01 && over == 0)
	spt_event(&sa, -40, .Notch)
	spt_event(&sa, 40, .Notch)
	testing.expect(t, scroll_bound(&sa) < sa.offset, "turning round drops what was left")
	sa = spt_area(1390)
	spt_event(&sa, -400, .Notch)
	_, over = spt_rest(&sa)
	testing.expect(t, abs(sa.offset - 1400) < 0.01 && over == 0)

	// Nothing to scroll: nothing to stretch.
	sa = {content_h = 300}
	spt_event(&sa, 50, .Began)
	testing.expect(t, sa.offset == 0 && sa.over == 0)

	// Reduce Motion: no stretch and no glide.
	g_marks_still = true
	defer g_marks_still = false
	sa = spt_area(10)
	spt_event(&sa, 400, .Changed)
	testing.expect(t, sa.offset == 0 && sa.over == 0)
	spt_event(&sa, -40, .Notch)
	testing.expect(t, sa.offset == 40 && sa.coast == 0 && !scroll_area_step(&sa, SPT_VIEW, SPT_DT))
}

@(test)
test_scroll_anchor_adds_nothing_up :: proc(t: ^testing.T) {
	a: Scroll_Anchor
	scroll_anchor_pick(&a, 7, 1000, 1000 - 43.3) // 43.3 below the top edge
	off := f32(1000 - 43.3)
	for k in 0 ..< 1000 { // heights above it that never divide evenly
		y := 1000 + f32(k % 17) * 0.3
		off = scroll_anchor_place(&a, y, 5000)
		testing.expect(t, abs((y - off) - 43.3) < 0.001)
	}
	off = scroll_anchor_place(&a, 1000, 5000)
	testing.expectf(t, abs(off - (1000 - 43.3)) < 0.001, "after 1000 changes: %.4f", off)
	// Past the end it rests there, and goes back when there is room again.
	testing.expect_value(t, scroll_anchor_place(&a, 1000, 600), 600)
	testing.expect(t, abs(scroll_anchor_place(&a, 1000, 5000) - (1000 - 43.3)) < 0.001)
	// The person scrolled 100 down: the item went 100 up.
	testing.expect(t, scroll_anchor_moved(&a, a.offset + 100))
	testing.expect(t, abs(a.screen_y - (43.3 - 100)) < 0.001 && !scroll_anchor_moved(&a, a.offset))
}

// A fling that is still running when the person jumps to the end or sends must not take them away again.
@(test)
test_fling_from_before_a_jump_or_send_does_not_stop_following :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // app_frame in another test sets the same flags
	defer sync.mutex_unlock(&g_dterm_test_mu)
	g_marks_still = false
	defer g_scroll_fingers = false
	app := new(App_State)
	defer free(app)
	wheel :: proc(app: ^App_State, dy: f32, ph: Scroll_Phase) {
		chat_follow_on_wheel(app, Event{kind = .Scroll, dy = dy, phase = i32(ph)}, SPT_VIEW)
	}
	for how in 0 ..< 3 {
		app.chat_scroll = spt_area(1400)
		app.chat_follow = {}
		wheel(app, 60, .Began)
		wheel(app, 60, .Changed)
		wheel(app, 0, .Ended)
		wheel(app, 50, .Momentum)
		testing.expect(t, !chat_following(&app.chat_follow) && app.chat_scroll.offset < 1300, "reading further up")
		switch how {
		case 0: chat_follow_jump(&app.chat_follow, &app.chat_scroll, Chat_End{})
		case 1: chat_follow_on_send(app, "t", 4)
		case 2: chat_follow_glide(&app.chat_follow, &app.chat_scroll, 1400, true)
		}
		for dy in ([?]f32{45, 38, 30, 20, 8, 1}) do wheel(app, dy, .Momentum)
		wheel(app, 0, .Ended)
		testing.expectf(t, chat_following(&app.chat_follow) || chat_gliding(&app.chat_follow), "case %d: momentum from before stopped following", how)
		for _ in 0 ..< 200 do _ = chat_follow_glide_step(&app.chat_follow, &app.chat_scroll, SPT_VIEW, SPT_DT)
		testing.expectf(t, chat_following(&app.chat_follow), "case %d: follows", how)
		// Fingers on the trackpad again, or a wheel, do stop it.
		app.chat_scroll.offset = 1400
		wheel(app, 12, how == 0 ? .Began : (how == 1 ? .Notch : .None))
		testing.expectf(t, !chat_following(&app.chat_follow) && app.chat_scroll.offset < 1400, "case %d: the person scrolls up", how)
	}
}

// Another jump while one is running goes on at the speed it had, and lands exactly.
@(test)
test_chat_jump_again_keeps_its_speed :: proc(t: ^testing.T) {
	cf: Chat_Follow
	sa := Scroll_Area{content_h = 5000, offset = 4500}
	chat_follow_glide(&cf, &sa, 1000, false)
	for _ in 0 ..< 4 do chat_follow_glide_step(&cf, &sa, 500, 1.0 / 120)
	rest_cf: Chat_Follow
	rest_sa := sa
	at := sa.offset
	chat_follow_glide(&cf, &sa, 500, false)
	chat_follow_glide(&rest_cf, &rest_sa, 500, false)
	chat_follow_glide_step(&cf, &sa, 500, 1.0 / 120)
	chat_follow_glide_step(&rest_cf, &rest_sa, 500, 1.0 / 120)
	moved, from_rest := at - sa.offset, at - rest_sa.offset
	testing.expectf(t, moved > from_rest * 1.5, "%.2f points, %.2f from rest: it started over", moved, from_rest)
	for _ in 0 ..< 240 do if !chat_follow_glide_step(&cf, &sa, 500, 1.0 / 120) do break
	testing.expect_value(t, sa.offset, f32(500))
}
