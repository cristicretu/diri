package diri

import "core:sync"
import "core:testing"


@(private = "file")
sm_make_test_line :: proc(dl: ^Draw_List, x0, y: f32, n: int, glyph_w: f32 = 8.0, glyph_h: f32 = 14.0) {
	for i in 0 ..< n {
		if dl.count >= dl.cap do break
		dl.quads[dl.count] = Quad{
			x     = x0 + f32(i) * glyph_w,
			y     = y,
			w     = glyph_w,
			h     = glyph_h,
			r     = 0.92,
			g     = 0.92,
			b     = 0.93,
			a     = 1.0,
			kind  = 1,
			u0    = 0.1,
			v0    = 0.1,
			u1    = 0.2,
			v1    = 0.2,
		}
		dl.count += 1
	}
}

@(test)
test_stream_soft_mask_glides_and_rests_at_zero_hz :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // the stream mask is app-wide state, and app frames in other tests use it
	saved_tested := g_stream_mask_tested
	saved_off := g_stream_mask_off
	saved_rf := g_stream_mask_reduce_fixed
	saved_r := g_stream_mask_reduce
	defer {
		g_stream_mask_tested = saved_tested
		g_stream_mask_off = saved_off
		g_stream_mask_reduce_fixed = saved_rf
		g_stream_mask_reduce = saved_r
		stream_mask_reset()
	}

	g_stream_mask_tested = true
	g_stream_mask_off = false
	g_stream_mask_reduce_fixed = true
	g_stream_mask_reduce = false
	stream_mask_reset()

	buf := make([]Quad, 256)
	defer delete(buf)

	// Frame 1: first chunk arrives (20 glyphs = 160 pt).
	stream_mask_frame_begin(1.0 / 120.0)
	dl := Draw_List{quads = raw_data(buf), cap = i32(len(buf))}
	sm_make_test_line(&dl, 40, 100, 20)
	active := stream_mask_apply(&dl, 0, "t-sm-1", 1, 20, true)
	testing.expect(t, active, "first streaming chunk activates Soft Mask")
	testing.expect(t, stream_mask_frame_end(), "frame_end reports 120Hz needed")

	// Frame 2: second chunk arrives and wraps to line 2.
	stream_mask_frame_begin(1.0 / 120.0)
	dl.count = 0
	sm_make_test_line(&dl, 40, 100, 32)
	sm_make_test_line(&dl, 40, 122, 16)
	active = stream_mask_apply(&dl, 0, "t-sm-1", 1, 48, true)
	testing.expect(t, active, "multi-line growth stays active")
	_ = stream_mask_frame_end()

	// Turn finishes; step at 120 Hz until settled cleanly back to 0 Hz.
	settled_at := -1
	for step in 0 ..< 240 {
		stream_mask_frame_begin(1.0 / 120.0)
		dl.count = 0
		sm_make_test_line(&dl, 40, 100, 32)
		sm_make_test_line(&dl, 40, 122, 16)
		still := stream_mask_apply(&dl, 0, "t-sm-1", 1, 48, false)
		end_anim := stream_mask_frame_end()
		if !still && !end_anim {
			settled_at = step
			break
		}
	}
	testing.expectf(t, settled_at > 0 && settled_at < 240, "Soft Mask settles to 0 Hz promptly (got step %d)", settled_at)

	// Once settled, every glyph stays untouched kind 1.
	for i in 0 ..< dl.count {
		testing.expect_value(t, dl.quads[i].kind, f32(1))
		testing.expect_value(t, dl.quads[i].a, f32(1))
	}
}

@(test)
test_stream_soft_mask_settled_kind_1_active_kind_25_and_hidden_ahead :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // the stream mask is app-wide state, and app frames in other tests use it
	saved_tested := g_stream_mask_tested
	saved_off := g_stream_mask_off
	saved_rf := g_stream_mask_reduce_fixed
	saved_r := g_stream_mask_reduce
	defer {
		g_stream_mask_tested = saved_tested
		g_stream_mask_off = saved_off
		g_stream_mask_reduce_fixed = saved_rf
		g_stream_mask_reduce = saved_r
		stream_mask_reset()
	}

	g_stream_mask_tested = true
	g_stream_mask_off = false
	g_stream_mask_reduce_fixed = true
	g_stream_mask_reduce = false
	stream_mask_reset()

	buf := make([]Quad, 128)
	defer delete(buf)

	// 40 glyphs * 8pt = 320pt wide; force_lag_pt = 80pt -> head at 240pt (col 30),
	// feather covers [145pt..240pt], settled <= 145pt, hidden >= 240pt.
	dl := Draw_List{quads = raw_data(buf), cap = i32(len(buf))}
	sm_make_test_line(&dl, 0, 80, 40, 8.0, 14.0)
	active := stream_mask_apply(&dl, 0, "t-sm-2", 0, 40, true, 80.0)
	testing.expect(t, active, "forced mid-stream lag is active")

	settled_n, masked_n, hidden_n := 0, 0, 0
	for i in 0 ..< dl.count {
		q := dl.quads[i]
		if q.a == 0 {
			hidden_n += 1
		} else if q.kind == 25 {
			masked_n += 1
			testing.expect_value(t, q.border_g, SM_MASK_W)
			testing.expect_value(t, q.shadow_blur, SM_BLUR_PT)
		} else if q.kind == 1 {
			settled_n += 1
		}
	}
	testing.expect(t, settled_n > 0, "settled prefix stays native kind 1")
	testing.expect(t, masked_n > 0, "frontier glyphs promote to kind 25")
	testing.expect(t, hidden_n > 0, "glyphs ahead of head_x are hidden")
}

@(test)
test_stream_soft_mask_reduce_motion_zeroes_blur :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // the stream mask is app-wide state, and app frames in other tests use it
	saved_tested := g_stream_mask_tested
	saved_off := g_stream_mask_off
	saved_rf := g_stream_mask_reduce_fixed
	saved_r := g_stream_mask_reduce
	defer {
		g_stream_mask_tested = saved_tested
		g_stream_mask_off = saved_off
		g_stream_mask_reduce_fixed = saved_rf
		g_stream_mask_reduce = saved_r
		stream_mask_reset()
	}

	g_stream_mask_tested = true
	g_stream_mask_off = false
	g_stream_mask_reduce_fixed = true
	g_stream_mask_reduce = true
	stream_mask_reset()

	buf := make([]Quad, 64)
	defer delete(buf)
	dl := Draw_List{quads = raw_data(buf), cap = i32(len(buf))}
	sm_make_test_line(&dl, 0, 80, 30, 8.0, 14.0)
	_ = stream_mask_apply(&dl, 0, "t-sm-rm", 0, 30, true, 40.0)

	saw_kind_25 := false
	for i in 0 ..< dl.count {
		if dl.quads[i].kind == 25 {
			saw_kind_25 = true
			testing.expect_value(t, dl.quads[i].shadow_blur, f32(0.0))
		}
	}
	testing.expect(t, saw_kind_25, "Reduce Motion still applies opacity feather with zero blur")
}

@(test)
test_stream_soft_mask_thread_switch_does_not_replay_long_message :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // the stream mask is app-wide state, and app frames in other tests use it
	saved_tested := g_stream_mask_tested
	saved_off := g_stream_mask_off
	defer {
		g_stream_mask_tested = saved_tested
		g_stream_mask_off = saved_off
		stream_mask_reset()
	}

	g_stream_mask_tested = true
	g_stream_mask_off = false
	stream_mask_reset()

	buf := make([]Quad, 128)
	defer delete(buf)
	stream_mask_frame_begin(1.0 / 60.0)
	dl := Draw_List{quads = raw_data(buf), cap = i32(len(buf))}
	sm_make_test_line(&dl, 0, 80, 60, 8.0, 14.0)
	active := stream_mask_apply(&dl, 0, "t-existing", 3, 240, true)
	testing.expect(t, !active, "opening an already-populated reply starts settled without replay")
	testing.expect(t, !stream_mask_frame_end(), "0 Hz when switching to existing reply")
}

@(test)
test_stream_soft_mask_pause_flushes_cleanly :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // the stream mask is app-wide state, and app frames in other tests use it
	saved_tested := g_stream_mask_tested
	saved_off := g_stream_mask_off
	defer {
		g_stream_mask_tested = saved_tested
		g_stream_mask_off = saved_off
		stream_mask_reset()
	}

	g_stream_mask_tested = true
	g_stream_mask_off = false
	stream_mask_reset()

	buf := make([]Quad, 64)
	defer delete(buf)
	stream_mask_frame_begin(1.0 / 60.0)
	dl := Draw_List{quads = raw_data(buf), cap = i32(len(buf))}
	sm_make_test_line(&dl, 0, 80, 16, 8.0, 14.0)
	testing.expect(t, stream_mask_apply(&dl, 0, "t-pause", 0, 16, true), "starts active")
	_ = stream_mask_frame_end()

	// Stay live with no new bytes arriving (e.g. model pauses before a tool call).
	flushed := false
	for _ in 0 ..< 120 {
		stream_mask_frame_begin(1.0 / 60.0)
		dl.count = 0
		sm_make_test_line(&dl, 0, 80, 16, 8.0, 14.0)
		still := stream_mask_apply(&dl, 0, "t-pause", 0, 16, true)
		_ = stream_mask_frame_end()
		if !still {
			flushed = true
			break
		}
	}
	testing.expect(t, flushed, "paused live reply flushes cleanly to 100% and 0 Hz")
}

// A reply streaming on below the clip (scrolled up, or its end behind the composer): its glyphs
// there are culled, so the frontier must not be pulled back over the lines still on screen.
// Before, each packet hid the visible tail lines again and they glided back in: the text just
// above the composer flashed until the reply finished.
@(private = "file")
sm_stream_past_clip :: proc(pass_bottom: bool) -> (rises, last_unrevealed: int, hidden_frames: int) {
	th := theme_dark()
	sm := size_metrics(.Default)
	quads := make([]Quad, 8192)
	defer delete(quads)
	sb: [dynamic]u8
	defer delete(sb)
	words := [?]string{"The", "session", "cookie", "was", "expiring", "before", "the", "callback", "finished,", "so", "the", "redirect", "fell", "back", "to", "the", "root", "path."}
	clip := Rect{0, 0, 600, 140}
	prev := -1
	for f in 0 ..< 400 {
		if f % 2 == 0 { // a word every other frame (~30 ms at 60 Hz)
			if len(sb) > 0 do append(&sb, ' ')
			append(&sb, words[(f / 2) % len(words)])
		}
		txt := string(sb[:])
		stream_mask_frame_begin(1.0 / 60.0)
		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = clip}
		h := words_layout_or_draw_metal(&dl, txt, true, 20, 12, 560, sm, &th, false, "", "", -1e6, -1e6, true)
		if pass_bottom {
			_ = stream_mask_apply(&dl, 0, "t-sm-clip", 0, len(txt), true, text_bottom = 12 + h)
		} else {
			_ = stream_mask_apply(&dl, 0, "t-sm-clip", 0, len(txt), true)
		}
		_ = stream_mask_frame_end()
		if 12 + h <= clip.y + clip.h + 30 do continue // the tail is (nearly) on screen: the glide is wanted
		hidden_frames += 1
		// Glyphs on screen not shown in full: hidden ahead of the frontier, or inside its feather.
		unrevealed := 0
		for q in dl.quads[:dl.count] {
			if q.kind == 25 || ((q.kind > 0.5 && q.kind < 1.5) && q.a <= 0.001) do unrevealed += 1
		}
		if prev >= 0 && unrevealed > prev do rises += 1
		prev = unrevealed
		last_unrevealed = unrevealed
	}
	return
}

@(test)
test_stream_soft_mask_tail_below_clip_does_not_flash :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // the stream mask is app-wide state, and app frames in other tests use it
	saved_tested := g_stream_mask_tested
	saved_off := g_stream_mask_off
	saved_rf := g_stream_mask_reduce_fixed
	saved_r := g_stream_mask_reduce
	defer {
		g_stream_mask_tested = saved_tested
		g_stream_mask_off = saved_off
		g_stream_mask_reduce_fixed = saved_rf
		g_stream_mask_reduce = saved_r
		stream_mask_reset()
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless") do return
	g_stream_mask_tested = true
	g_stream_mask_off = false
	g_stream_mask_reduce_fixed = true
	g_stream_mask_reduce = false
	stream_mask_reset()

	rises, last, frames := sm_stream_past_clip(true)
	testing.expect(t, frames > 100, "the reply streams on below the clip for a while")
	testing.expectf(t, rises == 0, "visible lines were hidden again %d times while the tail was out of sight", rises)
	testing.expectf(t, last == 0, "%d glyphs on screen still not shown in full", last)
}

// While following, a new line can sit below the clip for the one frame before the view is pinned
// to the end. It still glides in on the next frame instead of popping in whole.
@(test)
test_stream_soft_mask_line_below_clip_for_a_frame_still_glides :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // the stream mask is app-wide state, and app frames in other tests use it
	saved_tested := g_stream_mask_tested
	saved_off := g_stream_mask_off
	defer {
		g_stream_mask_tested = saved_tested
		g_stream_mask_off = saved_off
		stream_mask_reset()
	}
	g_stream_mask_tested = true
	g_stream_mask_off = false
	stream_mask_reset()

	buf := make([]Quad, 256)
	defer delete(buf)
	clip := Rect{0, 0, 600, 140}
	// One settled line on screen.
	for i in 0 ..< 60 {
		stream_mask_frame_begin(1.0 / 60.0)
		dl := Draw_List{quads = raw_data(buf), cap = i32(len(buf)), clip = clip}
		sm_make_test_line(&dl, 0, 100, 40)
		_ = stream_mask_apply(&dl, 0, "t-sm-pin", 0, 40, true, text_bottom = 116)
		_ = stream_mask_frame_end()
		_ = i
	}
	// A second line arrives below the clip (its glyphs culled), then the pin brings it into view.
	stream_mask_frame_begin(1.0 / 60.0)
	dl := Draw_List{quads = raw_data(buf), cap = i32(len(buf)), clip = clip}
	sm_make_test_line(&dl, 0, 100, 40)
	_ = stream_mask_apply(&dl, 0, "t-sm-pin", 0, 70, true, text_bottom = 160)
	_ = stream_mask_frame_end()
	for i in 0 ..< dl.count do testing.expect(t, dl.quads[i].kind == 1 && dl.quads[i].a == 1, "the line on screen is untouched")

	stream_mask_frame_begin(1.0 / 60.0)
	dl.count = 0
	sm_make_test_line(&dl, 0, 100, 40)
	sm_make_test_line(&dl, 0, 122, 30)
	active := stream_mask_apply(&dl, 0, "t-sm-pin", 0, 70, true, text_bottom = 138)
	_ = stream_mask_frame_end()
	testing.expect(t, active, "the new line glides in")
	for i in 0 ..< 40 do testing.expect(t, dl.quads[i].a == 1, "the first line stays shown")
	unrevealed := 0
	for i in 40 ..< dl.count do if dl.quads[i].kind == 25 || dl.quads[i].a == 0 do unrevealed += 1
	testing.expect(t, unrevealed > 0, "the new line is revealed by the frontier, not all at once")
}

// New words arrive in the fresh colour and dry to their own. After a pause the ones that have dried stay
// dry when more words come.
@(test)
test_stream_soft_mask_dried_words_stay_dry :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu)
	saved_tested, saved_off := g_stream_mask_tested, g_stream_mask_off
	defer {
		g_stream_mask_tested, g_stream_mask_off = saved_tested, saved_off
		stream_mask_reset()
	}
	g_stream_mask_tested, g_stream_mask_off = true, false
	stream_mask_reset()
	buf: [128]Quad
	dl := Draw_List{quads = &buf[0], cap = len(buf)}
	frame :: proc(dl: ^Draw_List, n: int) -> bool {
		stream_mask_frame_begin(1.0 / 60.0)
		dl.count = 0
		sm_make_test_line(dl, 0, 80, n, 8.0, 14.0)
		on := stream_mask_apply(dl, 0, "t-fresh", 0, n, true, fresh = {0, 0, 1, 1})
		_ = stream_mask_frame_end()
		return on
	}
	tinted := false
	still := true
	for f in 0 ..< 240 {
		still = frame(&dl, 40)
		for q in dl.quads[:dl.count] do tinted |= q.a > 0.5 && q.r < 0.5
		if !still do break
	}
	testing.expect(t, tinted, "words arrive in the fresh colour")
	testing.expect(t, !still, "and it rests once they have dried")
	for _ in 0 ..< 30 {
		_ = frame(&dl, 60)
		for q, i in dl.quads[:40] do if q.r < 0.9 {
			testing.expectf(t, false, "word %d turned fresh again (%.2f)", i, q.r)
			return
		}
	}
}
