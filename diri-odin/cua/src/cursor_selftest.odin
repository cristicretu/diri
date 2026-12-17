package cua

import "core:fmt"
import "core:thread"
import "core:time"

// `diri-cua selftest-cursor`: drives the real agent-cursor panel against an OFFSCREEN target
// frame (nothing appears on the person's displays) and prints one JSON line describing it:
// window counts before / during / after, the lane panel's focus and mouse properties, and the
// frontmost pid throughout. Tests run this binary because AppKit windows need the main thread,
// which the Odin test runner keeps for itself.

SELFTEST_SLOT :: 3

run_cursor_selftest :: proc() {
	if !cua_hal_gui_session_available() {
		fmt.println(`{"skipped":"no window server session"}`)
		return
	}
	worker := thread.create_and_start(proc() {
		for !cua_hal_overlay_loop_running() do time.sleep(5 * time.Millisecond)

		front_before := cua_hal_frontmost_pid()
		count_before := cua_hal_overlay_window_count()

		ev := Cua_Cursor_Overlay_Event{
			agent_slot = SELFTEST_SLOT,
			kind       = u8(Motion_Kind.Click),
			win_x      = -30000, win_y = -30000, win_w = 640, win_h = 400,
			norm_x     = 0.5, norm_y = 0.5,
			target_x   = 0.4, target_y = 0.45, target_w = 0.2, target_h = 0.1,
			rgba       = CURSOR_NEUTRAL_RGBA,
		}
		cua_hal_cursor_overlay(&ev)
		time.sleep(150 * time.Millisecond)

		count_during := cua_hal_overlay_window_count()
		lane_buf: [512]u8
		n := cua_hal_overlay_describe_lane(SELFTEST_SLOT, &lane_buf[0], i32(len(lane_buf)))
		lane := string(lane_buf[:max(n, 0)])
		front_during := cua_hal_frontmost_pid()

		// A second action (Fill -> morph to I-beam caret, then Move -> back to arrow) re-arms
		// the lane and must still stay on the same single window.
		ev.kind = u8(Motion_Kind.Fill)
		ev.norm_x = 0.35
		cua_hal_cursor_overlay(&ev)
		time.sleep(80 * time.Millisecond)

		ev.kind = u8(Motion_Kind.Move)
		ev.norm_x = 0.2
		cua_hal_cursor_overlay(&ev)
		time.sleep(100 * time.Millisecond)
		count_second := cua_hal_overlay_window_count()

		// Explicit hide: the cursor and the edge light fade together (0.7 s), then the panel
		// closes and the light's GPU state is dropped.
		ev.kind = u8(Motion_Kind.Hide)
		cua_hal_cursor_overlay(&ev)
		time.sleep(150 * time.Millisecond)
		count_fading := cua_hal_overlay_window_count()
		time.sleep(800 * time.Millisecond)
		count_after := cua_hal_overlay_window_count()
		rim_gpu_after := cua_hal_rim_gpu_alive()
		after_buf: [512]u8
		an := cua_hal_overlay_describe_lane(SELFTEST_SLOT, &after_buf[0], i32(len(after_buf)))
		front_after := cua_hal_frontmost_pid()

		fmt.printf(
			`{{"count_before":%d,"count_during":%d,"count_second":%d,"count_fading":%d,"count_after":%d,"rim_gpu_after":%v,"front_before":%d,"front_during":%d,"front_after":%d,"lane":%s,"lane_after":%s}}` + "\n",
			count_before, count_during, count_second, count_fading, count_after, rim_gpu_after,
			front_before, front_during, front_after,
			len(lane) > 0 ? lane : "null",
			an > 0 ? string(after_buf[:an]) : "null",
		)
		cua_hal_overlay_quit_main_loop()
	})
	cua_hal_overlay_run_main_loop()
	thread.join(worker)
	thread.destroy(worker)
}

run_track_selftest :: proc() {
	if !cua_hal_gui_session_available() {
		fmt.println(`{"skipped":"no window server session"}`)
		return
	}
	worker := thread.create_and_start(proc() {
		for !cua_hal_overlay_loop_running() do time.sleep(5 * time.Millisecond)
		buf: [1024]u8
		n := cua_hal_overlay_selftest_track(&buf[0], i32(len(buf)))
		if n > 0 {
			fmt.println(string(buf[:n]))
		} else {
			fmt.println(`{"error":"empty selftest-track output"}`)
		}
		cua_hal_overlay_quit_main_loop()
	})
	cua_hal_overlay_run_main_loop()
	thread.join(worker)
	thread.destroy(worker)
}
