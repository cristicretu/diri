package diri

import "core:sync"
import "core:testing"

@(private = "file")
g_sm_test_mu: sync.Mutex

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
	sync.mutex_guard(&g_sm_test_mu)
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
	sync.mutex_guard(&g_sm_test_mu)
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
	sync.mutex_guard(&g_sm_test_mu)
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
	sync.mutex_guard(&g_sm_test_mu)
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
	sync.mutex_guard(&g_sm_test_mu)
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
