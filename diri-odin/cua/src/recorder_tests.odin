package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
rec_test_call :: proc(ctx: ^Mcp_Context, tool, raw_args: string) -> (payload: string, is_err: bool) {
	val, perr := json.parse(transmute([]u8)raw_args, allocator = context.temp_allocator)
	if perr != .None do return "bad json", true
	obj := val.(json.Object)
	payload, is_err = mcp_dispatch_tool(ctx, tool, obj, context.temp_allocator)
	recorder_observe_tool_call(ctx, tool, obj, is_err)
	return
}

@(test)
test_cua_record_chaptered_mp4_and_manifest :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	root := fmt.tprintf("%s/diri-cua-rec-test-%d", cua_tmp_dir(), os.get_pid())
	skills_rm_rf(root)
	defer skills_rm_rf(root)

	reg: Surface_Registry
	sm: Session_Manager
	rec: Recorder_State
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	recorder_init(&rec, root)
	defer {
		recorder_destroy(&rec)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}

	nodes := [2]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.1, 0.5, 0.08}, label = "Search", native_id = 1},
		{role = .Button,     flags = {.Enabled, .Focusable},            bounds = {0.1, 0.25, 0.2, 0.08}, label = "Go", native_id = 2},
	}
	registry_add_mock(&reg, "mock:site", .Mock_Surface, "Demo Site", "http://127.0.0.1:4321", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm, rec = &rec}
	defer delete(ctx.last_surface)

	// 1. Start recording bound to mock:site.
	p1, e1 := rec_test_call(&ctx, "cua_record", `{"action":"start","title":"Site E2E","surface":"mock:site","width":640,"height":360,"fps":10}`)
	testing.expect(t, !e1, p1)
	testing.expect(t, strings.contains(p1, `"recording":true`), p1)

	// 2. Chapter 1 (passing) + act + check.
	p2, e2 := rec_test_call(&ctx, "cua_record", `{"action":"chapter","title":"Home page renders"}`)
	testing.expect(t, !e2, p2)
	time.sleep(30 * time.Millisecond)

	_, ea := rec_test_call(&ctx, "cua_act", `{"surface":"mock:site","actions":[{"op":"fill","role":"input","name":"Search","text":"odin"},{"op":"click","role":"btn","name":"Go"}]}`)
	testing.expect(t, !ea)
	time.sleep(30 * time.Millisecond)

	p3, e3 := rec_test_call(&ctx, "cua_record", `{"action":"check","label":"Hero and nav visible","status":"passed"}`)
	testing.expect(t, !e3, p3)
	time.sleep(30 * time.Millisecond)

	// 3. Chapter 2 (failing check) -> chapter status automatically derives "failed".
	p4, e4 := rec_test_call(&ctx, "cua_record", `{"action":"chapter","title":"Archive link loads"}`)
	testing.expect(t, !e4, p4)
	time.sleep(30 * time.Millisecond)

	p5, e5 := rec_test_call(&ctx, "cua_record", `{"action":"check","label":"/v1/ returned 404","status":"failed"}`)
	testing.expect(t, !e5, p5)

	// 4. Stop -> finalize H.264 MP4 + poster.jpg + recording.json.
	p6, e6 := rec_test_call(&ctx, "cua_record", `{"action":"stop","summary":"1 passed, 1 failed on /v1/"}`)
	testing.expect(t, !e6, p6)
	testing.expect(t, strings.contains(p6, `"saved":true`), p6)
	testing.expect(t, strings.contains(p6, `"passed":1`), p6)
	testing.expect(t, strings.contains(p6, `"failed":1`), p6)
	testing.expect(t, strings.contains(p6, `![Site E2E](diri-recording://rec-`), p6)

	// Verify real MP4 + JPEG files on disk!
	val, perr := json.parse(transmute([]u8)p6, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	obj := val.(json.Object)
	vpath := jstr(obj, "video")
	ppath := jstr(obj, "poster")
	mpath := jstr(obj, "manifest")

	vbytes, verr := os.read_entire_file(vpath, context.temp_allocator)
	testing.expect(t, verr == nil && len(vbytes) > 500, "MP4 should exist and be non-empty")
	testing.expect(t, len(vbytes) >= 8 && string(vbytes[4:8]) == "ftyp", "MP4 must have valid ftyp box")

	pbytes, perr2 := os.read_entire_file(ppath, context.temp_allocator)
	testing.expect(t, perr2 == nil && len(pbytes) > 100 && pbytes[0] == 0xFF && pbytes[1] == 0xD8, "poster.jpg must be valid JPEG")

	mbytes, merr := os.read_entire_file(mpath, context.temp_allocator)
	testing.expect(t, merr == nil && strings.contains(string(mbytes), `"Home page renders"`), "manifest must contain chapters")

	// 5. List returns our saved recording.
	lp, lerr := rec_test_call(&ctx, "cua_record", `{"action":"list"}`)
	testing.expect(t, !lerr, lp)
	testing.expect(t, strings.contains(lp, `"Site E2E"`), lp)
}

@(test)
test_cua_record_dead_air_compression_and_realtime_motion :: proc(t: ^testing.T) {
	rec: Recorder_State
	recorder_init(&rec)
	defer recorder_destroy(&rec)

	// Real-time 12.5fps motion frames (80ms apart) preserve exact 1:1 timing.
	testing.expect_value(t, recorder_video_pts_ms_at(&rec, 100), i64(0))
	testing.expect_value(t, recorder_video_pts_ms_at(&rec, 180), i64(80))
	testing.expect_value(t, recorder_video_pts_ms_at(&rec, 260), i64(160))

	// A 20-second LLM thinking pause compresses to REC_MAX_IDLE_GAP_MS (650ms) instead of dead air.
	testing.expect_value(t, recorder_video_pts_ms_at(&rec, 20_260), i64(160 + REC_MAX_IDLE_GAP_MS))

	// Subsequent motion frames resume 1:1 real-time smoothly.
	testing.expect_value(t, recorder_video_pts_ms_at(&rec, 20_340), i64(160 + REC_MAX_IDLE_GAP_MS + 80))
}

@(test)
test_recorder_cursor_glides_to_clicks :: proc(t: ^testing.T) {
	r := Recorder_State{from_x = 0.2, from_y = 0.2, cursor_x = 0.8, cursor_y = 0.6, clicked = true}
	at :: proc(r: ^Recorder_State, ms: int) -> (x, y: f32, ring: bool) {
		r.moved = time.tick_add(time.tick_now(), -time.Duration(ms) * time.Millisecond)
		return recorder_cursor_at(r)
	}
	x, _, ring := at(&r, REC_GLIDE_MS / 4)
	testing.expect(t, x > 0.2 && x < 0.8 && !ring, "on its way, not clicked yet")
	x, _, ring = at(&r, REC_GLIDE_MS + 50)
	testing.expect(t, x == 0.8 && ring, "arrived, click marked")
	x, _, ring = at(&r, REC_GLIDE_MS + REC_RING_MS + 50)
	testing.expect(t, x == 0.8 && !ring, "the mark goes away")
}

@(test)
test_recorder_idle_fast_forward_monotonic_pts_and_config :: proc(t: ^testing.T) {
	// 1. Default config (idle_cap_ms=550, idle_speedup=8.0): smooth speedup + cap + monotonic PTS.
	{
		rec: Recorder_State
		recorder_init(&rec)
		defer recorder_destroy(&rec)

		pts0 := recorder_video_pts_ms_at(&rec, 0)
		pts1 := recorder_video_pts_ms_at(&rec, 80)
		pts2 := recorder_video_pts_ms_at(&rec, 160)
		// Out-of-order / duplicate wall timestamps stay strictly monotonic (+16ms).
		pts3 := recorder_video_pts_ms_at(&rec, 160)
		pts4 := recorder_video_pts_ms_at(&rec, 120)
		testing.expect_value(t, pts0, i64(0))
		testing.expect_value(t, pts1, i64(80))
		testing.expect_value(t, pts2, i64(160))
		testing.expect_value(t, pts3, i64(176))
		testing.expect_value(t, pts4, i64(192))

		// Medium 1000ms idle pause fast-forwards smoothly: 250 + (1000-250)/8 = 343ms.
		pts5 := recorder_video_pts_ms_at(&rec, 1160)
		testing.expect_value(t, pts5, i64(192 + 343))

		// Long 12s LLM pause caps cleanly at REC_MAX_IDLE_GAP_MS (550ms).
		pts6 := recorder_video_pts_ms_at(&rec, 13_160)
		testing.expect_value(t, pts6, i64(192 + 343 + REC_MAX_IDLE_GAP_MS))
		testing.expect(t, rec.idle_saved_ms >= 12_000 - REC_MAX_IDLE_GAP_MS, "saved idle ms tracked")
		testing.expect(t, rec.idle_segments == 2, "two idle segments recorded")
	}

	// 2. Pure speedup without cap (idle_cap_ms=0, idle_speedup=6.0).
	{
		rec: Recorder_State
		recorder_init(&rec)
		defer recorder_destroy(&rec)
		recorder_configure_idle_ff(&rec, 0, 6.0)

		_ = recorder_video_pts_ms_at(&rec, 0)
		pts := recorder_video_pts_ms_at(&rec, 6000)
		// 250 + (6000 - 250) / 6 = 250 + 958 = 1208ms.
		testing.expect_value(t, pts, i64(1208))
	}

	// 3. Multi-frame idle run (e.g., blinking caret / 250ms hold ticks over 10s pause):
	// cumulative fast-forward + redundant frame coalescing once idle_cap_ms is saturated.
	{
		rec: Recorder_State
		recorder_init(&rec)
		defer recorder_destroy(&rec)
		recorder_configure_idle_ff(&rec, 500, 8.0)

		_ = recorder_video_pts_ms_at(&rec, 0)
		recorder_mark_activity_at(&rec, 0)
		// Active motion for 400ms (1:1 realtime).
		last_pts := i64(0)
		for w := i64(80); w <= 400; w += 80 {
			pts := recorder_video_pts_ms_at(&rec, w)
			testing.expect(t, pts > last_pts, "monotonic active PTS")
			last_pts = pts
		}
		testing.expect_value(t, last_pts, i64(400))

		// 10s LLM thinking pause with 250ms static hold ticks (40 ticks).
		encoded_idle := 0
		for w := i64(650); w <= 10_400; w += 250 {
			if recorder_absorb_skipped_idle_frame(&rec, w) {
				continue
			}
			pts := recorder_video_pts_ms_at(&rec, w, is_idle = true)
			testing.expect(t, pts > last_pts, "monotonic idle PTS")
			last_pts = pts
			encoded_idle += 1
		}
		testing.expect(t, rec.dropped_idle_frames >= 25, "redundant static idle frames coalesced")
		testing.expect(t, encoded_idle <= 15, "only fast-forward frames up to cap encoded")
		testing.expect(t, last_pts <= 400 + 500 + 64, "10s multi-frame idle pause capped near 500ms")

		// Resume active motion at 1:1 realtime.
		recorder_mark_activity_at(&rec, 10_480)
		resumed := recorder_video_pts_ms_at(&rec, 10_480)
		testing.expect(t, resumed > last_pts, "resumed PTS strictly monotonic")
		next_act := recorder_video_pts_ms_at(&rec, 10_560)
		testing.expect_value(t, next_act, resumed + 80)
	}
}

@(test)
test_recorder_chapter_timestamp_remapping_and_compression_ratio :: proc(t: ^testing.T) {
	rec: Recorder_State
	recorder_init(&rec)
	defer recorder_destroy(&rec)
	recorder_configure_idle_ff(&rec, 550, 8.0)

	// Realistic 4-chapter QA session with 4s, 8s, and 12s LLM pauses (28.8s wall total):
	// Ch1 active: 0..1200ms -> 4000ms LLM pause ->
	// Ch2 active: 5200..6400ms -> 8000ms LLM pause ->
	// Ch3 active: 14400..15600ms -> 12000ms LLM pause ->
	// Ch4 active: 27600..28800ms.
	ch_starts := [4]i64{0, 5200, 14_400, 27_600}
	ch_titles := [4]string{"Open Dashboard", "Filter Invoices", "Export CSV", "Verify Download"}

	prev_pts := i64(-1)
	rec.chapters = make([dynamic]Rec_Chapter, 0, 4)

	for ci in 0 ..< 4 {
		base := ch_starts[ci]
		if ci > 0 {
			// Simulate 250ms idle hold frames across the LLM pause before this chapter.
			pause_start := ch_starts[ci - 1] + 1200
			for w := pause_start + 250; w < base; w += 250 {
				if !recorder_absorb_skipped_idle_frame(&rec, w) {
					pts := recorder_video_pts_ms_at(&rec, w, is_idle = true)
					testing.expect(t, pts > prev_pts, "monotonic pause PTS")
					prev_pts = pts
				}
			}
		}
		recorder_mark_activity_at(&rec, base)
		// Active chapter frames at 12.5 fps (80ms apart) for 1200ms.
		for off := i64(0); off <= 1200; off += 80 {
			pts := recorder_video_pts_ms_at(&rec, base + off)
			testing.expect(t, pts > prev_pts, "monotonic active PTS")
			prev_pts = pts
		}
		checks := make([dynamic]Rec_Check, 0, 2)
		append(&checks, Rec_Check{
			label      = strings.clone("Assertion passed"),
			wall_at_ms = base + 800,
			status     = strings.clone("passed"),
		})
		append(&rec.chapters, Rec_Chapter{
			title         = strings.clone(ch_titles[ci]),
			wall_start_ms = base,
			wall_end_ms   = base + 1200,
			status        = strings.clone("passed"),
			checks        = checks,
		})
	}

	raw_dur := max(i64(500), rec.video_pts_ms + 250)
	final_dur := recorder_remap_chapters_from_wall(&rec, raw_dur)
	wall_dur := recorder_wall_duration_ms(&rec)
	ratio := recorder_compression_ratio(wall_dur, final_dur)

	testing.expect(t, wall_dur == 28_800, "exact 28.8s wall duration tracked")
	testing.expect(t, final_dur < 8_000, "compressed video under 8s (was 28.8s)")
	testing.expect(t, ratio >= 3.8, "at least 3.8x duration compression on 4s-12s pauses")

	// Verify chapter contiguity, monotonicity, and check timestamp synchronization.
	testing.expect_value(t, rec.chapters[0].start_ms, i64(0))
	for i in 0 ..< len(rec.chapters) {
		ch := rec.chapters[i]
		testing.expect(t, ch.end_ms > ch.start_ms, "positive chapter duration")
		if i > 0 {
			testing.expect_value(t, rec.chapters[i - 1].end_ms, ch.start_ms)
		}
		expected_remapped := recorder_remap_wall_ms(&rec, ch.wall_start_ms)
		if i > 0 {
			testing.expect_value(t, ch.start_ms, expected_remapped)
		}
		for ck in ch.checks {
			testing.expect(t, ck.at_ms >= ch.start_ms && ck.at_ms <= ch.end_ms, "check inside chapter bounds")
			expected_ck := recorder_remap_wall_ms(&rec, ck.wall_at_ms)
			testing.expect_value(t, ck.at_ms, expected_ck)
		}
	}
	testing.expect_value(t, rec.chapters[len(rec.chapters) - 1].end_ms, final_dur)
}

@(test)
test_recorder_real_mp4_before_vs_after_idle_ff :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	root := fmt.tprintf("%s/diri-cua-ff-bench-%d", cua_tmp_dir(), os.get_pid())
	skills_rm_rf(root)
	defer skills_rm_rf(root)
	testing.expect(t, skills_mkdir_private(root))

	// Run identical 4-chapter workload with 4s, 8s, 12s pauses through real AVFoundation H.264:
	// Mode A (baseline): idle_cap_ms=0, idle_speedup=1.0 (uncompressed 1:1 realtime).
	// Mode B (fast-forward): idle_cap_ms=550, idle_speedup=8.0 (default idle fast-forward).
	run_session :: proc(t: ^testing.T, root, name: string, cap_ms: i64, speedup: f64) -> (dur_ms: i64, file_bytes: i64, frames: int) {
		rec: Recorder_State
		recorder_init(&rec, root)
		defer recorder_destroy(&rec)
		recorder_configure_idle_ff(&rec, cap_ms, speedup)

		vpath := fmt.tprintf("%s/%s.mp4", root, name)
		ppath := fmt.tprintf("%s/%s.jpg", root, name)
		w := cua_rec_open(strings.clone_to_cstring(vpath, context.temp_allocator), 640, 360, 12)
		testing.expect(t, w != nil, "open hardware H.264 writer")
		if w == nil do return

		poster_c := strings.clone_to_cstring(ppath, context.temp_allocator)
		ch_starts := [4]i64{0, 5200, 14_400, 27_600}
		for ci in 0 ..< 4 {
			base := ch_starts[ci]
			if ci > 0 {
				pause_start := ch_starts[ci - 1] + 1200
				for t_ms := pause_start + 250; t_ms < base; t_ms += 250 {
					if recorder_absorb_skipped_idle_frame(&rec, t_ms) do continue
					pts := recorder_video_pts_ms_at(&rec, t_ms, is_idle = true)
					col := u32(0x1E222AFF) + u32((ci % 4) * 0x06040200)
					if cua_rec_append_solid_frame(w, col, pts, poster_c) do frames += 1
				}
			}
			recorder_mark_activity_at(&rec, base)
			for off := i64(0); off <= 1200; off += 80 {
				pts := recorder_video_pts_ms_at(&rec, base + off)
				col := u32(0x283244FF) + u32(((int(off / 80) + ci * 3) % 12) * 0x08060400)
				if cua_rec_append_solid_frame(w, col, pts, poster_c) do frames += 1
			}
		}
		dur_ms = max(i64(500), rec.video_pts_ms + 250)
		ok := cua_rec_close(w, dur_ms)
		testing.expect(t, ok, "finalize MP4")

		if fi, err := os.stat(vpath, context.temp_allocator); err == nil {
			file_bytes = fi.size
		}
		bytes, rerr := os.read_entire_file(vpath, context.temp_allocator)
		testing.expect(t, rerr == nil && len(bytes) >= 8 && string(bytes[4:8]) == "ftyp", "valid MP4 ftyp")
		return
	}

	base_dur, base_bytes, base_frames := run_session(t, root, "baseline", 0, 1.0)
	opt_dur, opt_bytes, opt_frames := run_session(t, root, "fastforward", 550, 8.0)

	testing.expect(t, base_dur >= 28_000, "baseline preserves full ~29s wall time")
	testing.expect(t, opt_dur <= 7_500, "fast-forwarded video compresses 4s-12s pauses to <=7.5s")
	testing.expect(t, opt_frames < base_frames, "fewer frames encoded when redundant idle ticks coalesce")
	testing.expect(t, opt_bytes > 500 && opt_bytes < base_bytes, "fast-forwarded MP4 is smaller on disk")
}
