package cua

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// CHAPTERED QA VIDEO RECORDER (`cua_record`)
//
// Records an agent driving any background browser tab or macOS app directly to
// hardware-encoded H.264 MP4 + poster JPEG + chaptered JSON manifest under
// `~/.diri-odin/recordings/<id>/`.
//
// Actions:
//   - start   { title, surface?, fps?, idle_cap_ms?, idle_speedup? }
//                                         Begin recording (auto-binds to first cua_open surface if omitted)
//   - chapter { title, status? }          Start a named test chapter at the current video timestamp
//   - check   { label, status? }          Add a passed/failed/info check marker inside the current chapter
//   - stop    { summary? }                Finalize MP4 + poster + manifest and return `![Title](diri-recording://<id>)`
//   - status  {}                          Current recording progress
//   - list    {}                          List recent saved recordings
// ═════════════════════════════════════════════════════════════════════════════

Rec_Check :: struct {
	label:      string,
	at_ms:      i64,
	wall_at_ms: i64,
	status:     string, // "passed" | "failed" | "info"
}

Rec_Chapter :: struct {
	title:         string,
	start_ms:      i64,
	end_ms:        i64,
	wall_start_ms: i64,
	wall_end_ms:   i64,
	status:        string, // "passed" | "failed" | "info" | "" (derived on close)
	checks:        [dynamic]Rec_Check,
}

// Piecewise-linear anchor mapping wall-clock ms -> compressed video PTS ms.
Rec_Time_Point :: struct {
	wall_ms:  i64,
	video_ms: i64,
}

// Caps idle thinking pauses between actions so recorded QA videos play smoothly without
// 15-second frozen gaps while preserving real-time 12–20 fps motion during actions.
REC_MAX_IDLE_GAP_MS :: 550
// Smooth fast-forward multiplier for idle pauses before hitting `idle_cap_ms`.
REC_DEFAULT_IDLE_SPEEDUP :: f64(8.0)
// Inter-frame intervals up to this threshold stay strictly 1:1 realtime.
REC_IDLE_REALTIME_GRACE_MS :: 250
// Active grace window after a tool action, cursor glide/click, chapter, or check (1:1 realtime).
REC_ACTIVE_HOLD_MS :: 800

// How often the background thread collects browser frames. The extension holds 240 of them, so
// motion between two tool calls is lost if only tool calls collect.
REC_DRAIN_EVERY_MS :: 700
// A still page sends no frames; a tool call this long after the last one repeats it, so the
// video holds the page for a moment.
REC_HOLD_AFTER_MS :: 250

// Desktop windows: frames per second while something moves, and how often to look while nothing does.
REC_WINDOW_FPS :: 20
REC_STILL_AFTER_MS :: 1000
REC_STILL_EVERY_MS :: 100
REC_GLIDE_MS :: 240 // the cursor's trip to the next target
REC_RING_MS :: 400 // how long a click stays marked after it lands

Recorder_State :: struct {
	mu:              sync.Mutex,
	drain_mu:        sync.Mutex, // one capture at a time, so frames stay in order; taken before `mu`
	bg_cond:         sync.Cond,
	root:            string,
	active:          bool,
	id:              string,
	title:           string,
	surface:         string,
	window_id:       u32,
	dir:             string,
	video_path:      string,
	poster_path:     string,
	width:           i32,
	height:          i32,
	fps:             i32,
	started_at:      u64,
	started:         time.Tick,
	has_first_frame:     bool,
	first_frame_ms:      i64,
	last_wall_ms:        i64,
	video_pts_ms:        i64,
	idle_cap_ms:         i64,
	idle_speedup:        f64,
	has_activity:        bool,
	last_active_wall_ms: i64,
	idle_run_active:     bool,
	idle_run_wall_ms:    i64,
	idle_run_video_ms:   i64,
	idle_saved_ms:       i64,
	idle_segments:       int,
	dropped_idle_frames: int,
	timeline:            [dynamic]Rec_Time_Point,
	screencast_on:       bool,
	last_jpeg:       []u8, // newest screencast frame
	writer:          rawptr,
	frames:          int,
	cursor_x:        f32,
	cursor_y:        f32,
	from_x, from_y:  f32, // where the cursor's current trip started
	moved:           time.Tick,
	clicked:         bool,
	chapters:        [dynamic]Rec_Chapter,
	// Background thread: captures win:/mirror: surfaces, collects screencast frames of browser tabs.
	bg_stop:         bool,
	bg_thread:       ^thread.Thread,
}

@(private = "file")
g_active_recorder: ^Recorder_State

// The recording on this MCP worker's thread; thread-local keeps tests apart.
@(private = "file", thread_local)
g_motion_recorder: ^Recorder_State

recorder_default_root :: proc(allocator := context.allocator) -> string {
	if env := os.get_env("DIRI_CUA_RECORDINGS_DIR", context.temp_allocator); len(env) > 0 {
		return strings.clone(env, allocator)
	}
	home := cua_home_dir()
	if len(home) == 0 do return fmt.aprintf("%s/diri-odin-recordings", cua_tmp_dir(), allocator = allocator)
	return fmt.aprintf("%s/.diri-odin/recordings", home, allocator = allocator)
}

recorder_init :: proc(r: ^Recorder_State, root := "") {
	r^ = {}
	r.root = len(root) > 0 ? strings.clone(root) : recorder_default_root()
	r.cursor_x = -1
	r.cursor_y = -1
	r.idle_cap_ms = REC_MAX_IDLE_GAP_MS
	r.idle_speedup = REC_DEFAULT_IDLE_SPEEDUP
}

@(private = "file")
recorder_clear_session :: proc(r: ^Recorder_State) {
	delete(r.id)
	delete(r.title)
	delete(r.surface)
	delete(r.dir)
	delete(r.video_path)
	delete(r.poster_path)
	delete(r.last_jpeg)
	r.last_jpeg = nil
	delete(r.timeline)
	r.timeline = nil
	for &ch in r.chapters {
		delete(ch.title)
		delete(ch.status)
		for ck in ch.checks {
			delete(ck.label)
			delete(ck.status)
		}
		delete(ch.checks)
	}
	delete(r.chapters)
	r.id = ""
	r.title = ""
	r.surface = ""
	r.window_id = 0
	r.dir = ""
	r.video_path = ""
	r.poster_path = ""
	r.chapters = nil
	r.frames = 0
	r.has_first_frame = false
	r.first_frame_ms = 0
	r.last_wall_ms = 0
	r.video_pts_ms = 0
	r.idle_cap_ms = REC_MAX_IDLE_GAP_MS
	r.idle_speedup = REC_DEFAULT_IDLE_SPEEDUP
	r.has_activity = false
	r.last_active_wall_ms = 0
	r.idle_run_active = false
	r.idle_run_wall_ms = 0
	r.idle_run_video_ms = 0
	r.idle_saved_ms = 0
	r.idle_segments = 0
	r.dropped_idle_frames = 0
	r.screencast_on = false
	r.writer = nil
	r.active = false
	r.cursor_x = -1
	r.cursor_y = -1
	r.clicked = false
	if g_motion_recorder == r do g_motion_recorder = nil
	if g_active_recorder == r {
		g_active_recorder = nil
		g_ab_step_frame_cb = nil
	}
}

recorder_stop_bg_thread :: proc(r: ^Recorder_State) {
	if r.bg_thread == nil do return
	sync.mutex_lock(&r.mu)
	r.bg_stop = true
	sync.cond_broadcast(&r.bg_cond)
	sync.mutex_unlock(&r.mu)
	thread.join(r.bg_thread)
	thread.destroy(r.bg_thread)
	r.bg_thread = nil
	r.bg_stop = false
}

recorder_destroy :: proc(r: ^Recorder_State) {
	if r == nil do return
	recorder_stop_bg_thread(r)
	if r.screencast_on && len(r.surface) > 0 && ext_is_surface(r.surface) {
		_, _ = ext_screencast_drain(r.surface, true, context.temp_allocator)
		r.screencast_on = false
	}
	if r.writer != nil {
		_ = cua_rec_close(r.writer, max(i64(500), r.video_pts_ms + 250))
		r.writer = nil
	}
	recorder_clear_session(r)
	delete(r.root)
	r^ = {}
}

recorder_elapsed_ms :: proc(r: ^Recorder_State) -> i64 {
	if !r.active do return 0
	return i64(max(0.0, time.duration_milliseconds(time.tick_since(r.started))))
}

// Configures idle fast-forward policy on a recorder (`idle_cap_ms == 0` disables capping;
// `idle_speedup <= 1.0` disables fast-forward scaling; both off => pure 1:1 realtime).
recorder_configure_idle_ff :: proc(r: ^Recorder_State, idle_cap_ms: i64, idle_speedup: f64) {
	r.idle_cap_ms = clamp(idle_cap_ms, i64(0), i64(10_000))
	r.idle_speedup = clamp(idle_speedup, 1.0, 32.0)
}

// Marks an active user-visible event (cursor motion, click, tool action, chapter, check)
// at `wall_ms` so active playback runs at crisp 1:1 realtime.
recorder_mark_activity_at :: proc(r: ^Recorder_State, wall_ms: i64) {
	w := max(i64(0), wall_ms)
	r.has_activity = true
	if w > r.last_active_wall_ms {
		r.last_active_wall_ms = w
	}
}

@(private = "file")
recorder_mark_activity :: proc(r: ^Recorder_State) {
	if r == nil || !r.active do return
	recorder_mark_activity_at(r, recorder_elapsed_ms(r))
}

recorder_is_active_at :: proc(r: ^Recorder_State, wall_ms: i64) -> bool {
	if r == nil || !r.has_activity do return false
	return (wall_ms - r.last_active_wall_ms) <= REC_ACTIVE_HOLD_MS
}

// Maps an idle wall-clock span `wall_delta` to compressed video milliseconds:
// preserves 1:1 realtime up to `REC_IDLE_REALTIME_GRACE_MS`, then smoothly fast-forwards
// excess idle time at `idle_speedup`x and caps at `idle_cap_ms` (when > 0).
recorder_idle_compressed_ms :: proc(r: ^Recorder_State, wall_delta: i64) -> i64 {
	if wall_delta <= 0 do return 0
	cap := r.idle_cap_ms
	speedup := r.idle_speedup
	if cap <= 0 && speedup <= 1.0 do return wall_delta

	grace := i64(REC_IDLE_REALTIME_GRACE_MS)
	if cap > 0 && cap < grace do grace = cap
	if wall_delta <= grace do return wall_delta

	compressed := wall_delta
	if speedup > 1.0 {
		excess := wall_delta - grace
		compressed = grace + i64(f64(excess) / speedup)
	}
	if cap > 0 && compressed > cap {
		compressed = cap
	}
	return max(i64(1), compressed)
}

@(private = "file")
recorder_record_time_point :: proc(r: ^Recorder_State, wall_ms, video_ms: i64) {
	if r.timeline == nil {
		r.timeline = make([dynamic]Rec_Time_Point, 0, 64)
	}
	n := len(r.timeline)
	if n > 0 && r.timeline[n - 1].wall_ms == wall_ms {
		r.timeline[n - 1].video_ms = video_ms
		return
	}
	if n >= 2 {
		p0 := r.timeline[n - 2]
		p1 := r.timeline[n - 1]
		dw1 := p1.wall_ms - p0.wall_ms
		dv1 := p1.video_ms - p0.video_ms
		dw2 := wall_ms - p1.wall_ms
		dv2 := video_ms - p1.video_ms
		if dw1 > 0 && dw2 > 0 && dv1 * dw2 == dv2 * dw1 {
			r.timeline[n - 1] = Rec_Time_Point{wall_ms = wall_ms, video_ms = video_ms}
			return
		}
	}
	append(&r.timeline, Rec_Time_Point{wall_ms = wall_ms, video_ms = video_ms})
}

// Advances compressed video PTS for a frame captured at relative `wall_ms`.
// Active cursor motion, clicks, chapter cards, and check badges run 1:1 realtime;
// long LLM thinking pauses smoothly fast-forward at `idle_speedup`x and cap at `idle_cap_ms`.
recorder_video_pts_ms_at :: proc(r: ^Recorder_State, wall_ms: i64, is_idle := false) -> i64 {
	w := max(i64(0), wall_ms)
	if !r.has_first_frame {
		r.has_first_frame = true
		r.first_frame_ms = w
		r.last_wall_ms = w
		r.video_pts_ms = 0
		r.idle_run_active = false
		r.idle_run_wall_ms = 0
		r.idle_run_video_ms = 0
		recorder_record_time_point(r, w, 0)
		return 0
	}
	delta := w - r.last_wall_ms
	if delta <= 0 {
		r.video_pts_ms += 16
		recorder_record_time_point(r, r.last_wall_ms, r.video_pts_ms)
		return r.video_pts_ms
	}
	r.last_wall_ms = w

	compression_enabled := r.idle_cap_ms > 0 || r.idle_speedup > 1.0
	if !compression_enabled {
		r.idle_run_active = false
		r.idle_run_wall_ms = 0
		r.idle_run_video_ms = 0
		r.video_pts_ms += delta
		recorder_record_time_point(r, w, r.video_pts_ms)
		return r.video_pts_ms
	}

	grace := i64(REC_IDLE_REALTIME_GRACE_MS)
	if r.idle_cap_ms > 0 && r.idle_cap_ms < grace do grace = r.idle_cap_ms
	active_window := r.has_activity && !is_idle && (w - r.last_active_wall_ms) <= REC_ACTIVE_HOLD_MS

	if !is_idle && r.idle_run_active {
		// Transitioning out of an active idle run: fold the final tail `delta` into that
		// idle run's cap so waking up after a long pause never appends a phantom realtime tail.
		r.idle_run_wall_ms += delta
		target_run_video := recorder_idle_compressed_ms(r, r.idle_run_wall_ms)
		step := max(i64(16), target_run_video - r.idle_run_video_ms)
		if delta > step {
			r.idle_saved_ms += delta - step
		}
		r.idle_run_active = false
		r.idle_run_wall_ms = 0
		r.idle_run_video_ms = 0
		r.video_pts_ms += step
		recorder_record_time_point(r, w, r.video_pts_ms)
		return r.video_pts_ms
	}

	if !is_idle && (delta <= grace || (active_window && delta <= REC_ACTIVE_HOLD_MS)) {
		r.idle_run_active = false
		r.idle_run_wall_ms = 0
		r.idle_run_video_ms = 0
		r.video_pts_ms += delta
		recorder_record_time_point(r, w, r.video_pts_ms)
		return r.video_pts_ms
	}

	if is_idle {
		if !r.idle_run_active {
			r.idle_run_active = true
			r.idle_run_wall_ms = 0
			r.idle_run_video_ms = 0
			r.idle_segments += 1
		}
		r.idle_run_wall_ms += delta
		target_run_video := recorder_idle_compressed_ms(r, r.idle_run_wall_ms)
		step := target_run_video - r.idle_run_video_ms
		if step < 16 do step = 16
		r.idle_run_video_ms += step
		if delta > step {
			r.idle_saved_ms += delta - step
		}
		r.video_pts_ms += step
		recorder_record_time_point(r, w, r.video_pts_ms)
		return r.video_pts_ms
	}

	step := recorder_idle_compressed_ms(r, delta)
	if step < delta {
		r.idle_saved_ms += delta - step
		if !r.idle_run_active {
			r.idle_segments += 1
		}
	}
	r.idle_run_active = false
	r.idle_run_wall_ms = 0
	r.idle_run_video_ms = 0
	r.video_pts_ms += step
	recorder_record_time_point(r, w, r.video_pts_ms)
	return r.video_pts_ms
}

// Coalesces redundant duplicate frames once an idle pause has already saturated `idle_cap_ms`,
// keeping wall-clock and saved-idle accounting exact while shrinking H.264 output size.
recorder_absorb_skipped_idle_frame :: proc(r: ^Recorder_State, wall_ms: i64) -> bool {
	if !r.has_first_frame do return false
	if r.idle_cap_ms <= 0 do return false
	w := max(i64(0), wall_ms)
	delta := w - r.last_wall_ms
	if delta <= 0 do return true
	if !r.idle_run_active do return false
	target := recorder_idle_compressed_ms(r, r.idle_run_wall_ms + delta)
	if target > r.idle_run_video_ms do return false
	r.last_wall_ms = w
	r.idle_run_wall_ms += delta
	r.idle_saved_ms += delta
	r.dropped_idle_frames += 1
	recorder_record_time_point(r, w, r.video_pts_ms)
	return true
}

// Remaps any wall-clock timestamp `wall_ms` onto the compressed video PTS timeline using
// piecewise-linear interpolation over recorded timeline anchors.
recorder_remap_wall_ms :: proc(r: ^Recorder_State, wall_ms: i64) -> i64 {
	if !r.has_first_frame || len(r.timeline) == 0 do return 0
	if wall_ms <= r.timeline[0].wall_ms do return r.timeline[0].video_ms
	last := r.timeline[len(r.timeline) - 1]
	if wall_ms >= last.wall_ms {
		return last.video_ms + recorder_idle_compressed_ms(r, wall_ms - last.wall_ms)
	}
	lo, hi := 0, len(r.timeline) - 1
	for lo + 1 < hi {
		mid := lo + (hi - lo) / 2
		if r.timeline[mid].wall_ms <= wall_ms {
			lo = mid
		} else {
			hi = mid
		}
	}
	a := r.timeline[lo]
	b := r.timeline[lo + 1]
	dw := b.wall_ms - a.wall_ms
	if dw <= 0 do return a.video_ms
	dv := b.video_ms - a.video_ms
	frac := f64(wall_ms - a.wall_ms) / f64(dw)
	return a.video_ms + i64(frac * f64(dv))
}

// Remaps chapters and checks from their original `wall_start_ms` / `wall_at_ms` onto the
// compressed timeline and enforces monotonic, contiguous chapter boundaries.
recorder_remap_chapters_from_wall :: proc(r: ^Recorder_State, dur_ms: i64) -> i64 {
	if len(r.chapters) == 0 do return dur_ms
	for &ch in r.chapters {
		if ch.wall_start_ms > 0 {
			ch.start_ms = recorder_remap_wall_ms(r, ch.wall_start_ms)
		}
		if ch.wall_end_ms > ch.wall_start_ms {
			ch.end_ms = recorder_remap_wall_ms(r, ch.wall_end_ms)
		}
		for &ck in ch.checks {
			if ck.wall_at_ms > 0 {
				ck.at_ms = recorder_remap_wall_ms(r, ck.wall_at_ms)
			}
		}
	}
	return recorder_finalize_chapter_bounds(r, dur_ms)
}

recorder_finalize_chapter_bounds :: proc(r: ^Recorder_State, dur_ms: i64) -> i64 {
	if len(r.chapters) == 0 do return dur_ms
	out_dur := dur_ms
	for &ch in r.chapters {
		ch.start_ms = max(i64(0), ch.start_ms)
		ch.end_ms = max(ch.start_ms + 100, ch.end_ms)
	}
	r.chapters[0].start_ms = 0
	for i := 1; i < len(r.chapters); i += 1 {
		if r.chapters[i].start_ms < r.chapters[i - 1].start_ms + 50 {
			r.chapters[i].start_ms = min(out_dur, r.chapters[i - 1].start_ms + 100)
		}
		r.chapters[i - 1].end_ms = r.chapters[i].start_ms
	}
	last := &r.chapters[len(r.chapters) - 1]
	last.end_ms = max(out_dur, last.start_ms + 100)
	out_dur = last.end_ms
	for &ch in r.chapters {
		for &ck in ch.checks {
			ck.at_ms = clamp(ck.at_ms, ch.start_ms, ch.end_ms)
		}
	}
	return out_dur
}

recorder_wall_duration_ms :: proc(r: ^Recorder_State) -> i64 {
	if !r.has_first_frame do return 0
	return max(i64(0), r.last_wall_ms - r.first_frame_ms)
}

recorder_compression_ratio :: proc(wall_ms, video_ms: i64) -> f64 {
	if video_ms <= 0 do return 1.0
	if wall_ms <= video_ms do return 1.0
	return f64(wall_ms) / f64(video_ms)
}

@(private = "file")
recorder_video_pts_ms :: proc(r: ^Recorder_State, is_idle := false) -> i64 {
	return recorder_video_pts_ms_at(r, recorder_elapsed_ms(r), is_idle)
}

@(private = "file")
recorder_current_video_ms :: proc(r: ^Recorder_State) -> i64 {
	if !r.has_first_frame do return 0
	return r.video_pts_ms
}

@(private = "file")
recorder_maybe_start_screencast :: proc(r: ^Recorder_State) {
	if r == nil || !r.active || len(r.surface) == 0 do return
	if ext_is_surface(r.surface) {
		sync.mutex_guard(&r.drain_mu)
		if r.screencast_on do return
		target_fps := max(r.fps, i32(20))
		if ext_screencast_start(r.surface, r.width, r.height, target_fps) {
			r.screencast_on = true
		}
	} else if surface_id_prefix(r.surface) == "tab" {
		g_active_recorder = r
		g_ab_step_frame_cb = recorder_headless_step_cb
	}
}

@(private = "file")
recorder_headless_step_cb :: proc(surface_id: string) {
	r := g_active_recorder
	if r == nil || !r.active || r.writer == nil || r.surface != surface_id do return
	_, img_b64, err := ab_observe(surface_id, "screenshot", "", 0, context.temp_allocator)
	if len(err) != 0 || len(img_b64) == 0 do return
	if raw, dec_err := base64.decode(img_b64, allocator = context.temp_allocator); dec_err == nil && len(raw) > 0 {
		poster_c := len(r.poster_path) > 0 ? strings.clone_to_cstring(r.poster_path, context.temp_allocator) : nil
		sync.mutex_lock(&r.mu)
		pts := recorder_video_pts_ms(r)
		if cua_rec_append_jpeg(r.writer, raw_data(raw), i32(len(raw)), pts, -1, -1, false, poster_c) {
			r.frames += 1
		}
		sync.mutex_unlock(&r.mu)
	}
}

recorder_drain_ext_screencast :: proc(r: ^Recorder_State, stop: bool) -> int {
	if r == nil do return 0
	sync.mutex_guard(&r.drain_mu)
	if !r.screencast_on || r.writer == nil || !ext_is_surface(r.surface) do return 0
	frames, on := ext_screencast_drain(r.surface, stop, context.temp_allocator)
	r.screencast_on = on
	if len(frames) == 0 do return 0
	// Decode base64 JPEGs outside r.mu to minimize lock hold duration.
	Decoded_Frame :: struct {
		raw:   []u8,
		ts_ms: i64,
	}
	decoded := make([dynamic]Decoded_Frame, 0, len(frames), context.temp_allocator)
	for f in frames {
		raw, dec_err := base64.decode(f.data, allocator = context.temp_allocator)
		if dec_err != nil || len(raw) == 0 do continue
		append(&decoded, Decoded_Frame{raw = raw, ts_ms = f.ts_ms})
	}
	if len(decoded) == 0 do return 0
	poster_c := len(r.poster_path) > 0 ? strings.clone_to_cstring(r.poster_path, context.temp_allocator) : nil
	written := 0
	sync.mutex_guard(&r.mu)
	for df, i in decoded {
		rel_wall := df.ts_ms > 0 ? max(i64(0), df.ts_ms - i64(r.started_at)) : recorder_elapsed_ms(r)
		same_frame := len(r.last_jpeg) > 0 && slice.equal(df.raw, r.last_jpeg)
		is_idle := same_frame && !recorder_is_active_at(r, rel_wall)
		if is_idle && recorder_absorb_skipped_idle_frame(r, rel_wall) {
			continue
		}
		pts := recorder_video_pts_ms_at(r, rel_wall, is_idle)
		if cua_rec_append_jpeg(r.writer, raw_data(df.raw), i32(len(df.raw)), pts, -1, -1, false, poster_c) {
			r.frames += 1
			written += 1
		}
		if i == len(decoded) - 1 {
			delete(r.last_jpeg)
			r.last_jpeg = slice.clone(df.raw)
		}
	}
	return written
}

// Repeats the newest screencast frame at the current time. False when there is none yet.
@(private = "file")
recorder_hold_frame :: proc(r: ^Recorder_State) -> bool {
	sync.mutex_guard(&r.mu)
	if len(r.last_jpeg) == 0 do return false
	wall := recorder_elapsed_ms(r)
	if wall - r.last_wall_ms < REC_HOLD_AFTER_MS do return true
	is_idle := !recorder_is_active_at(r, wall)
	if is_idle && recorder_absorb_skipped_idle_frame(r, wall) do return true
	if cua_rec_append_jpeg(r.writer, raw_data(r.last_jpeg), i32(len(r.last_jpeg)), recorder_video_pts_ms_at(r, wall, is_idle), -1, -1, false, nil) {
		r.frames += 1
	}
	return true
}

// Points the recording at the surface the agent is on now, keeping what the old one still holds.
@(private = "file")
recorder_follow_surface :: proc(ctx: ^Mcp_Context) {
	r := ctx.rec
	if len(ctx.last_surface) == 0 || r.surface == ctx.last_surface do return
	_ = recorder_drain_ext_screencast(r, true)
	sync.mutex_guard(&r.drain_mu)
	sync.mutex_guard(&r.mu)
	delete(r.surface)
	r.surface = strings.clone(ctx.last_surface)
	r.window_id = recorder_resolve_window_id(ctx, r.surface)
	r.cursor_x, r.cursor_y = -1, -1
	r.clicked = false
	r.screencast_on = false
	delete(r.last_jpeg)
	r.last_jpeg = nil
}

@(private = "file")
recorder_normalize_status :: proc(s: string, def := "info") -> string {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "passed", "pass", "ok":   return "passed"
	case "failed", "fail", "err":  return "failed"
	case "info", "note", "step":   return "info"
	}
	return def
}

@(private = "file")
recorder_resolve_window_id :: proc(ctx: ^Mcp_Context, surface: string) -> u32 {
	if len(surface) == 0 do return 0
	if ext_is_surface(surface) || surface_id_prefix(surface) == "tab" || surface_id_prefix(surface) == "mock" {
		return 0
	}
	if info, ok := registry_resolve_surface(ctx.reg, ctx.sm, surface, context.temp_allocator); ok {
		return info.window_id
	}
	return 0
}

// Called as an action is about to land on (`to_x`, `to_y`): sends the recorded cursor there.
recorder_note_motion :: proc(ev: Motion_Event) {
	r := g_motion_recorder
	if r == nil || !r.active || ev.surface_id != r.surface do return
	if ev.to_x <= 0 || ev.to_x > 1 || ev.to_y <= 0 || ev.to_y > 1 do return
	sync.mutex_guard(&r.mu)
	x, y, _ := recorder_cursor_at(r)
	r.from_x, r.from_y = x, y
	r.cursor_x, r.cursor_y = ev.to_x, ev.to_y
	r.moved = time.tick_now()
	r.clicked = ev.kind == .Click
	recorder_mark_activity_at(r, recorder_elapsed_ms(r))
}

recorder_cursor_at :: proc(r: ^Recorder_State) -> (x, y: f32, ring: bool) {
	if r.cursor_x < 0 || r.from_x < 0 do return r.cursor_x, r.cursor_y, false
	ms := time.duration_milliseconds(time.tick_since(r.moved))
	t := f32(clamp(ms / REC_GLIDE_MS, 0, 1))
	k := 1 - (1 - t) * (1 - t) * (1 - t)
	return r.from_x + (r.cursor_x - r.from_x) * k, r.from_y + (r.cursor_y - r.from_y) * k, r.clicked && ms >= REC_GLIDE_MS && ms < REC_GLIDE_MS + REC_RING_MS
}

// Captures the recorded window once. `force` keeps a frame that repeats the last one.
@(private = "file")
recorder_window_frame :: proc(r: ^Recorder_State, force: bool) -> (captured, changed: bool) {
	sync.mutex_guard(&r.drain_mu)
	wid := r.window_id
	if wid == 0 || r.writer == nil do return
	grab := cua_rec_grab_window(r.writer, wid) // the slow part, without `mu`
	if grab == nil do return
	sync.mutex_guard(&r.mu)
	x, y, ring := recorder_cursor_at(r)
	changed = cua_rec_grab_changed(r.writer, grab, x, y, ring)
	if !changed && !force {
		cua_rec_free_grab(grab)
		return true, false
	}
	poster_c := len(r.poster_path) > 0 ? strings.clone_to_cstring(r.poster_path, context.temp_allocator) : nil
	if cua_rec_append_grab(r.writer, grab, recorder_video_pts_ms(r), x, y, ring, poster_c) do r.frames += 1
	return true, changed
}

@(private = "file")
recorder_bg_worker :: proc(r: ^Recorder_State) {
	defer ext_disconnect() // this thread's own connections to the browser
	last_drain, last_change := time.tick_now(), time.tick_now()
	for {
		began := time.tick_now()
		sync.mutex_lock(&r.mu)
		stop := r.bg_stop || !r.active || r.writer == nil
		wid := r.window_id
		every := time.Duration(1000 / max(REC_WINDOW_FPS, r.fps)) * time.Millisecond
		sync.mutex_unlock(&r.mu)
		if stop do break
		if wid > 0 {
			captured, changed := recorder_window_frame(r, false)
			if changed do last_change = time.tick_now()
			if !captured {
				every = 500 * time.Millisecond // a failed capture is slow and holds up tool calls
			} else if time.tick_since(last_change) >= REC_STILL_AFTER_MS * time.Millisecond {
				every = REC_STILL_EVERY_MS * time.Millisecond
			}
		} else {
			every = 80 * time.Millisecond
			if time.tick_since(last_drain) >= REC_DRAIN_EVERY_MS * time.Millisecond {
				_ = recorder_drain_ext_screencast(r, false)
				last_drain = time.tick_now()
			}
		}
		free_all(context.temp_allocator)
		wait_dur := max(every - time.tick_since(began), 5 * time.Millisecond)
		sync.mutex_lock(&r.mu)
		if !r.bg_stop && r.active && r.writer != nil {
			_ = sync.cond_wait_with_timeout(&r.bg_cond, &r.mu, wait_dur)
		}
		stop_after := r.bg_stop || !r.active || r.writer == nil
		sync.mutex_unlock(&r.mu)
		if stop_after do break
	}
	free_all(context.temp_allocator)
}

@(private = "file")
recorder_maybe_start_bg :: proc(r: ^Recorder_State) {
	if r.bg_thread != nil || (r.window_id == 0 && !ext_is_surface(r.surface)) do return
	r.bg_stop = false
	r.bg_thread = thread.create_and_start_with_poly_data(r, recorder_bg_worker)
}

// Captures one frame from the currently bound surface into the active H.264 recording.
recorder_capture_frame :: proc(ctx: ^Mcp_Context) {
	if ctx.rec == nil || !ctx.rec.active || ctx.rec.writer == nil do return
	r := ctx.rec

	// Auto-bind to last opened surface if recording started before cua_open.
	if len(r.surface) == 0 && len(ctx.last_surface) > 0 {
		recorder_follow_surface(ctx)
		recorder_maybe_start_bg(r)
		recorder_maybe_start_screencast(r)
	}
	surface := r.surface
	if len(surface) == 0 do return

	poster_c := len(r.poster_path) > 0 ? strings.clone_to_cstring(r.poster_path, context.temp_allocator) : nil

	// Where the cursor starts; recorder_note_motion moves it from there.
	if s := session_find_by_surface(ctx.sm, surface); s != nil {
		if r.cursor_x < 0 && s.last_x > 0 && s.last_x <= 1 && s.last_y > 0 && s.last_y <= 1 {
			sync.mutex_lock(&r.mu)
			r.cursor_x, r.from_x = s.last_x, s.last_x
			r.cursor_y, r.from_y = s.last_y, s.last_y
			sync.mutex_unlock(&r.mu)
		}
	}

	// 1. Mock surface -> deterministic solid frame (unit tests).
	if surface_id_prefix(surface) == "mock" {
		sync.mutex_lock(&r.mu)
		pts := recorder_video_pts_ms(r)
		col := u32(0x18181BFF) + u32((r.frames % 8) * 0x0A080400)
		if cua_rec_append_solid_frame(r.writer, col, pts, poster_c) {
			r.frames += 1
		}
		sync.mutex_unlock(&r.mu)
		return
	}

	// 2. Remote surface (`r:<host>:...`) -> capture remote JPEG over SSH and encode locally into H.264!
	if _, _, is_remote := remote_cua_parse_surface(surface); is_remote {
		if img_b64, ok_r := remote_cua_capture_screenshot_b64(surface, context.temp_allocator); ok_r && len(img_b64) > 0 {
			if raw, dec_err := base64.decode(img_b64, allocator = context.temp_allocator); dec_err == nil && len(raw) > 0 {
				sync.mutex_lock(&r.mu)
				pts := recorder_video_pts_ms(r)
				if cua_rec_append_jpeg(r.writer, raw_data(raw), i32(len(raw)), pts, -1, -1, false, poster_c) {
					r.frames += 1
				}
				sync.mutex_unlock(&r.mu)
			}
		}
		return
	}

	// 3. Browser tab (extension or headless CDP) -> continuous compositor screencast frames,
	// with a single screenshot only when the browser sends none.
	if ext_is_surface(surface) || surface_id_prefix(surface) == "tab" {
		if ext_is_surface(surface) {
			if recorder_drain_ext_screencast(r, false) > 0 do return
			if r.screencast_on {
				if recorder_hold_frame(r) do return
			} else {
				recorder_maybe_start_screencast(r) // it ended with the debugger session
			}
		}
		img_b64 := ""
		err := ""
		if ext_is_surface(surface) {
			_, img_b64, err = ext_observe(surface, "screenshot", "", 0, context.temp_allocator, passive = true)
		} else {
			_, img_b64, err = ab_observe(surface, "screenshot", "", 0, context.temp_allocator)
		}
		if len(err) == 0 && len(img_b64) > 0 {
			if raw, dec_err := base64.decode(img_b64, allocator = context.temp_allocator); dec_err == nil && len(raw) > 0 {
				sync.mutex_lock(&r.mu)
				pts := recorder_video_pts_ms(r)
				// Browser screenshots already render the live DOM cursor (MinJerk arc + morph + highlight);
				// pass (-1, -1) so the video encoder does not stamp a duplicate static cursor on top.
				if cua_rec_append_jpeg(r.writer, raw_data(raw), i32(len(raw)), pts, -1, -1, false, poster_c) {
					r.frames += 1
				}
				sync.mutex_unlock(&r.mu)
			}
		}
		return
	}

	// 4. Desktop window / iPhone Mirroring.
	wid := r.window_id
	if wid == 0 {
		wid = recorder_resolve_window_id(ctx, surface)
		if wid > 0 {
			sync.mutex_lock(&r.mu)
			r.window_id = wid
			sync.mutex_unlock(&r.mu)
			recorder_maybe_start_bg(r)
		}
	}
	if wid > 0 {
		_, _ = recorder_window_frame(r, true)
	}
}

// Called from `mcp_handle_line` after `cua_open`, `cua_act`, `cua_observe` while recording is active.
recorder_observe_tool_call :: proc(ctx: ^Mcp_Context, tool_name: string, args: json.Object, is_err: bool) {
	if ctx.rec == nil || !ctx.rec.active || is_err do return
	r := ctx.rec

	switch tool_name {
	case "cua_open":
		sync.mutex_lock(&r.mu)
		recorder_mark_activity(r)
		sync.mutex_unlock(&r.mu)
		recorder_follow_surface(ctx)
		recorder_maybe_start_bg(r)
		recorder_maybe_start_screencast(r)
		recorder_capture_frame(ctx)

	case "cua_act":
		// A script can open or switch to another tab or window.
		sync.mutex_lock(&r.mu)
		recorder_mark_activity(r)
		sync.mutex_unlock(&r.mu)
		recorder_follow_surface(ctx)
		recorder_maybe_start_bg(r)
		recorder_capture_frame(ctx)

	case "cua_observe":
		recorder_capture_frame(ctx)
	}
}

// ── Chaptered Manifest Serialization ─────────────────────────────────────────

@(private = "file")
recorder_finalize_chapter_status :: proc(ch: ^Rec_Chapter) -> string {
	if len(ch.status) > 0 && ch.status != "pending" do return ch.status
	has_fail := false
	has_pass := false
	for ck in ch.checks {
		if ck.status == "failed" do has_fail = true
		if ck.status == "passed" do has_pass = true
	}
	if has_fail do return "failed"
	if has_pass do return "passed"
	return "info"
}

@(private = "file")
recorder_write_manifest :: proc(r: ^Recorder_State, summary: string, duration_ms, wall_duration_ms: i64, passed, failed: int) -> (path: string, ok: bool) {
	ratio := recorder_compression_ratio(wall_duration_ms, duration_ms)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\n  \"version\": 1,\n  \"id\": ")
	write_json_string(&sb, r.id)
	strings.write_string(&sb, ",\n  \"title\": ")
	write_json_string(&sb, r.title)
	strings.write_string(&sb, ",\n  \"summary\": ")
	write_json_string(&sb, summary)
	strings.write_string(&sb, ",\n  \"surface\": ")
	write_json_string(&sb, r.surface)
	fmt.sbprintf(&sb, ",\n  \"started_at\": %d,\n  \"duration_ms\": %d,\n  \"wall_duration_ms\": %d,\n  \"idle_saved_ms\": %d,\n  \"idle_segments\": %d,\n  \"idle_cap_ms\": %d,\n  \"idle_speedup\": %.2f,\n  \"compression_ratio\": %.2f,\n  \"width\": %d,\n  \"height\": %d,\n  \"frames\": %d,\n  \"passed\": %d,\n  \"failed\": %d,\n  \"video\": ",
		r.started_at, duration_ms, wall_duration_ms, r.idle_saved_ms, r.idle_segments, r.idle_cap_ms, r.idle_speedup, ratio,
		r.width, r.height, r.frames, passed, failed)
	write_json_string(&sb, r.video_path)
	strings.write_string(&sb, ",\n  \"poster\": ")
	write_json_string(&sb, r.poster_path)
	strings.write_string(&sb, ",\n  \"chapters\": [")
	for &ch, ci in r.chapters {
		if ci > 0 do strings.write_byte(&sb, ',')
		st := recorder_finalize_chapter_status(&ch)
		strings.write_string(&sb, "\n    {\"title\": ")
		write_json_string(&sb, ch.title)
		fmt.sbprintf(&sb, ", \"start_ms\": %d, \"end_ms\": %d, \"t_ms\": %d, \"wall_start_ms\": %d, \"wall_end_ms\": %d, \"status\": ",
			ch.start_ms, ch.end_ms, ch.start_ms, ch.wall_start_ms, ch.wall_end_ms)
		write_json_string(&sb, st)
		strings.write_string(&sb, ", \"checks\": [")
		for ck, ki in ch.checks {
			if ki > 0 do strings.write_string(&sb, ", ")
			strings.write_string(&sb, "{\"label\": ")
			write_json_string(&sb, ck.label)
			fmt.sbprintf(&sb, ", \"at_ms\": %d, \"t_ms\": %d, \"wall_at_ms\": %d, \"status\": ",
				ck.at_ms, ck.at_ms, ck.wall_at_ms)
			write_json_string(&sb, ck.status)
			strings.write_byte(&sb, '}')
		}
		strings.write_string(&sb, "]}")
	}
	strings.write_string(&sb, "\n  ]\n}\n")

	mpath := fmt.tprintf("%s/recording.json", r.dir)
	if !skills_write_atomic(mpath, transmute([]u8)strings.to_string(sb)) {
		return "", false
	}
	return mpath, true
}

// ── MCP Tool Dispatch: `cua_record` ──────────────────────────────────────────

recorder_dispatch :: proc(ctx: ^Mcp_Context, args: json.Object, allocator := context.allocator) -> (payload: string, is_error: bool) {
	if ctx.rec == nil do return strings.clone("recorder not initialized", allocator), true
	r := ctx.rec
	action := strings.to_lower(strings.trim_space(jstr(args, "action")), context.temp_allocator)

	switch action {
	case "start":
		if r.active {
			return fmt.aprintf("recording already active (%s); call cua_record {action:\"stop\"} first", r.id, allocator = allocator), true
		}
		title := strings.trim_space(jstr(args, "title", "Computer Use Session"))
		surface := strings.trim_space(jstr(args, "surface", ctx.last_surface))
		fps := i32(clamp(jint(args, "fps", 8), 2, 24))
		width := i32(clamp(jint(args, "width", 1280), 320, 1920))
		height := i32(clamp(jint(args, "height", 720), 240, 1200))
		idle_cap := i64(REC_MAX_IDLE_GAP_MS)
		if _, has_cap := args["idle_cap_ms"]; has_cap {
			idle_cap = i64(clamp(jint(args, "idle_cap_ms", REC_MAX_IDLE_GAP_MS), 0, 10_000))
		}
		idle_speedup := REC_DEFAULT_IDLE_SPEEDUP
		if _, has_spd := args["idle_speedup"]; has_spd {
			idle_speedup = f64(clamp(jf32(args, "idle_speedup", f32(REC_DEFAULT_IDLE_SPEEDUP)), 1.0, 32.0))
		}

		now_ms := skills_now_ms()
		rec_id := fmt.tprintf("rec-%d-%d", now_ms / 1000, os.get_pid())
		rec_dir := fmt.tprintf("%s/%s", r.root, rec_id)
		if !skills_mkdir_private(rec_dir) {
			return strings.clone("could not create recording directory", allocator), true
		}
		vpath := fmt.tprintf("%s/video.mp4", rec_dir)
		ppath := fmt.tprintf("%s/poster.jpg", rec_dir)

		w := cua_rec_open(strings.clone_to_cstring(vpath, context.temp_allocator), width, height, fps)
		if w == nil {
			return strings.clone("could not open hardware H.264 video writer", allocator), true
		}

		recorder_clear_session(r)
		r.active = true
		g_motion_recorder = r
		r.id = strings.clone(rec_id)
		r.title = strings.clone(title)
		r.surface = strings.clone(surface)
		r.window_id = recorder_resolve_window_id(ctx, surface)
		r.dir = strings.clone(rec_dir)
		r.video_path = strings.clone(vpath)
		r.poster_path = strings.clone(ppath)
		r.width = width
		r.height = height
		r.fps = fps
		r.idle_cap_ms = idle_cap
		r.idle_speedup = idle_speedup
		r.started_at = now_ms
		r.started = time.tick_now()
		r.writer = w
		r.chapters = make([dynamic]Rec_Chapter, 0, 16)
		r.timeline = make([dynamic]Rec_Time_Point, 0, 64)
		recorder_mark_activity_at(r, 0)

		recorder_maybe_start_screencast(r)
		recorder_capture_frame(ctx)
		recorder_maybe_start_bg(r)

		sb := strings.builder_make(allocator)
		strings.write_string(&sb, `{"recording":true,"id":`)
		write_json_string(&sb, r.id)
		strings.write_string(&sb, `,"title":`)
		write_json_string(&sb, r.title)
		strings.write_string(&sb, `,"surface":`)
		write_json_string(&sb, r.surface)
		fmt.sbprintf(&sb, `,"idle_cap_ms":%d,"idle_speedup":%.2f`, r.idle_cap_ms, r.idle_speedup)
		strings.write_string(&sb, `,"next":"Call cua_record {action:\"chapter\", title:\"...\" } before each test/phase, cua_record {action:\"check\", label:\"...\", status:\"passed\"|\"failed\"} to mark assertions, and cua_record {action:\"stop\", summary:\"...\"} when done. Include the returned markdown link in your final reply so the person can watch the chaptered recording inline in chat."}`)
		return strings.to_string(sb), false

	case "chapter":
		if !r.active do return strings.clone("no active recording; call cua_record {action:\"start\"} first", allocator), true
		ctitle := strings.trim_space(jstr(args, "title"))
		if len(ctitle) == 0 do return strings.clone("chapter requires title", allocator), true
		st_arg := strings.trim_space(jstr(args, "status"))
		sync.mutex_lock(&r.mu)
		recorder_mark_activity(r)
		sync.mutex_unlock(&r.mu)
		recorder_capture_frame(ctx)
		now := recorder_current_video_ms(r)
		wall_now := recorder_elapsed_ms(r)
		if len(r.chapters) > 0 {
			prev := &r.chapters[len(r.chapters) - 1]
			if prev.end_ms <= prev.start_ms do prev.end_ms = max(now, prev.start_ms + 100)
			if prev.wall_end_ms <= prev.wall_start_ms do prev.wall_end_ms = max(wall_now, prev.wall_start_ms)
		}
		append(&r.chapters, Rec_Chapter{
			title         = strings.clone(ctitle),
			start_ms      = now,
			end_ms        = now,
			wall_start_ms = wall_now,
			wall_end_ms   = wall_now,
			status        = len(st_arg) > 0 ? strings.clone(recorder_normalize_status(st_arg, "info")) : strings.clone(""),
			checks        = make([dynamic]Rec_Check, 0, 4),
		})
		return fmt.aprintf(`{{"ok":true,"chapter":%d,"at_ms":%d,"t_ms":%d,"wall_ms":%d,"title":%q}}`,
			len(r.chapters), now, now, wall_now, ctitle, allocator = allocator), false

	case "check":
		if !r.active do return strings.clone("no active recording; call cua_record {action:\"start\"} first", allocator), true
		lbl := strings.trim_space(jstr(args, "label", jstr(args, "title")))
		if len(lbl) == 0 do return strings.clone("check requires label", allocator), true
		st := recorder_normalize_status(jstr(args, "status", "passed"), "passed")
		sync.mutex_lock(&r.mu)
		recorder_mark_activity(r)
		sync.mutex_unlock(&r.mu)
		recorder_capture_frame(ctx)
		now := recorder_current_video_ms(r)
		wall_now := recorder_elapsed_ms(r)
		if len(r.chapters) == 0 {
			append(&r.chapters, Rec_Chapter{
				title         = strings.clone(r.title),
				start_ms      = 0,
				end_ms        = now,
				wall_start_ms = 0,
				wall_end_ms   = wall_now,
				status        = strings.clone(""),
				checks        = make([dynamic]Rec_Check, 0, 4),
			})
		}
		cur := &r.chapters[len(r.chapters) - 1]
		append(&cur.checks, Rec_Check{
			label      = strings.clone(lbl),
			at_ms      = now,
			wall_at_ms = wall_now,
			status     = strings.clone(st),
		})
		return fmt.aprintf(`{{"ok":true,"chapter":%d,"at_ms":%d,"t_ms":%d,"wall_ms":%d,"status":%q,"label":%q}}`,
			len(r.chapters), now, now, wall_now, st, lbl, allocator = allocator), false

	case "stop":
		if !r.active do return strings.clone("no active recording", allocator), true
		summary := strings.trim_space(jstr(args, "summary"))
		recorder_capture_frame(ctx)
		_ = recorder_drain_ext_screencast(r, true)
		recorder_stop_bg_thread(r)

		// All chapter/check timestamps already live on the compressed video_pts_ms timeline.
		dur_ms := max(i64(500), recorder_current_video_ms(r) + 250)
		wall_dur_ms := max(dur_ms, max(recorder_wall_duration_ms(r), recorder_elapsed_ms(r)))
		if len(r.chapters) == 0 {
			append(&r.chapters, Rec_Chapter{
				title         = strings.clone(r.title),
				start_ms      = 0,
				end_ms        = dur_ms,
				wall_start_ms = 0,
				wall_end_ms   = wall_dur_ms,
				status        = strings.clone("passed"),
				checks        = make([dynamic]Rec_Check, 0, 1),
			})
		} else {
			dur_ms = recorder_finalize_chapter_bounds(r, dur_ms)
			last := &r.chapters[len(r.chapters) - 1]
			if last.wall_end_ms < wall_dur_ms do last.wall_end_ms = wall_dur_ms
		}

		// Ensure at least one frame was written so MP4 is always valid.
		if r.frames == 0 && r.writer != nil {
			poster_c := len(r.poster_path) > 0 ? strings.clone_to_cstring(r.poster_path, context.temp_allocator) : nil
			if cua_rec_append_solid_frame(r.writer, 0x16161AFF, 0, poster_c) {
				r.frames += 1
			}
		}

		closed_ok := false
		if r.writer != nil {
			closed_ok = cua_rec_close(r.writer, dur_ms)
			r.writer = nil
		}

		passed, failed := 0, 0
		for &ch in r.chapters {
			st := recorder_finalize_chapter_status(&ch)
			if st == "failed" {
				failed += 1
			} else if st == "passed" {
				passed += 1
			}
		}

		mpath, mok := recorder_write_manifest(r, summary, dur_ms, wall_dur_ms, passed, failed)
		rec_id := strings.clone(r.id, context.temp_allocator)
		title := strings.clone(r.title, context.temp_allocator)
		vpath := strings.clone(r.video_path, context.temp_allocator)
		ppath := strings.clone(r.poster_path, context.temp_allocator)
		frames := r.frames
		ch_cnt := len(r.chapters)
		idle_saved := r.idle_saved_ms
		idle_segs := r.idle_segments
		ratio := recorder_compression_ratio(wall_dur_ms, dur_ms)
		video_bytes := i64(0)
		if fi, ferr := os.stat(vpath, context.temp_allocator); ferr == nil {
			video_bytes = fi.size
		}
		recorder_clear_session(r)

		if !closed_ok || !mok {
			return strings.clone("failed to finalize recording MP4 or manifest", allocator), true
		}

		md := fmt.tprintf("![%s](diri-recording://%s)", title, rec_id)
		sb := strings.builder_make(allocator)
		strings.write_string(&sb, `{"saved":true,"id":`)
		write_json_string(&sb, rec_id)
		strings.write_string(&sb, `,"title":`)
		write_json_string(&sb, title)
		fmt.sbprintf(&sb, `,"duration_ms":%d,"wall_duration_ms":%d,"idle_saved_ms":%d,"idle_segments":%d,"compression_ratio":%.2f,"video_bytes":%d,"frames":%d,"chapters":%d,"passed":%d,"failed":%d,"video":`,
			dur_ms, wall_dur_ms, idle_saved, idle_segs, ratio, video_bytes, frames, ch_cnt, passed, failed)
		write_json_string(&sb, vpath)
		strings.write_string(&sb, `,"poster":`)
		write_json_string(&sb, ppath)
		strings.write_string(&sb, `,"manifest":`)
		write_json_string(&sb, mpath)
		strings.write_string(&sb, `,"markdown":`)
		write_json_string(&sb, md)
		strings.write_string(&sb, `,"hint":"Include the markdown string verbatim in your reply to render the inline chaptered video player in chat."}`)
		return strings.to_string(sb), false

	case "status":
		if !r.active do return strings.clone(`{"recording":false}`, allocator), false
		return fmt.aprintf(`{{"recording":true,"id":%q,"title":%q,"surface":%q,"elapsed_ms":%d,"video_ms":%d,"idle_saved_ms":%d,"idle_cap_ms":%d,"idle_speedup":%.2f,"frames":%d,"chapters":%d}}`,
			r.id, r.title, r.surface, recorder_elapsed_ms(r), recorder_current_video_ms(r), r.idle_saved_ms, r.idle_cap_ms, r.idle_speedup, r.frames, len(r.chapters), allocator = allocator), false

	case "list":
		ids := make([dynamic]string, 0, 16, context.temp_allocator)
		if entries, derr := os.read_all_directory_by_path(r.root, context.temp_allocator); derr == nil {
			for fi in entries {
				if !strings.has_prefix(fi.name, "rec-") do continue
				append(&ids, strings.clone(fi.name, context.temp_allocator))
			}
		}
		slice.reverse_sort(ids[:])
		sb := strings.builder_make(allocator)
		strings.write_string(&sb, `{"recordings":[`)
		emitted := 0
		for id in ids {
			if emitted >= 20 do break
			bytes, rerr := os.read_entire_file(fmt.tprintf("%s/%s/recording.json", r.root, id), context.temp_allocator)
			if rerr != nil do continue
			if emitted > 0 do strings.write_byte(&sb, ',')
			emitted += 1
			strings.write_string(&sb, strings.trim_space(string(bytes)))
		}
		strings.write_string(&sb, "]}")
		return strings.to_string(sb), false
	}

	return fmt.aprintf("unknown cua_record action %q; use start, chapter, check, stop, status or list", action, allocator = allocator), true
}
