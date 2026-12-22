package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// ── Headless perf replay ─────────────────────────────────────────────────────
// diri-odin --perf-replay <frames.jsonl> [--serial N] [--frames 240] [--png out.png] [--state state.json] [--layout layout.json]
//
// Rebuilds the recorded moment without a window: the snapshot state, active thread, window size,
// zoom and scroll position, then feeds the same scroll events the user produced in the frames
// leading up to the drop. Every frame runs the real app_frame through the real Metal text
// pipeline; timings and per-phase costs are printed as JSON, and --png renders the dropped frame.
// With no --serial it replays the worst drop in the file. --layout restores the splits saved in
// that layout.json: a record doesn't say whether its chat was in one.

Replay_Step :: struct {
	dy, x, y: f32,
}

perf_replay_main :: proc(args: []string) -> int {
	log_path, png_path, state_override, layout_path := "", "", "", ""
	want_serial: i64 = -1
	extra_frames := 240
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--perf-replay":
			if i + 1 < len(args) { i += 1; log_path = args[i] }
		case "--serial":
			if i + 1 < len(args) { i += 1; want_serial = i64(parse_int_or(args[i], -1)) }
		case "--frames":
			if i + 1 < len(args) { i += 1; extra_frames = max(0, parse_int_or(args[i], 240)) }
		case "--png":
			if i + 1 < len(args) { i += 1; png_path = args[i] }
		case "--state":
			if i + 1 < len(args) { i += 1; state_override = args[i] }
		case "--layout":
			if i + 1 < len(args) { i += 1; layout_path = args[i] }
		}
	}
	if len(log_path) == 0 {
		fmt.eprintln("usage: diri-odin --perf-replay <frames.jsonl> [--serial N] [--frames 240] [--png out.png] [--state state.json] [--layout layout.json]")
		return 2
	}

	data, rerr := os.read_entire_file_from_path(log_path, context.allocator)
	if rerr != nil {
		fmt.eprintf("perf-replay: cannot read %s\n", log_path)
		return 1
	}
	defer delete(data)

	// Pick the requested record, or the drop/slow record with the largest interval/cpu.
	rec_line := ""
	best_cost: f32 = -1
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if len(line) < 2 || strings.index(line, `"kind":"summary"`) >= 0 do continue
		v, err := json.parse(transmute([]u8)line)
		if err != .None do continue
		defer json.destroy_value(v)
		o, ok := v.(json.Object)
		if !ok do continue
		if want_serial >= 0 {
			if i64(json_obj_int(o, "serial", -2)) == want_serial {
				rec_line = line
				break
			}
			continue
		}
		cost := max(json_obj_f32(o, "interval_ms", 0) * f32(json_obj_int(o, "missed", 0) > 0 ? 1 : 0), json_obj_f32(o, "cpu_ms", 0))
		if cost > best_cost {
			best_cost = cost
			rec_line = line
		}
	}
	if len(rec_line) == 0 {
		fmt.eprintln("perf-replay: no matching frame record")
		return 1
	}
	rv, perr := json.parse(transmute([]u8)rec_line)
	if perr != .None do return 1
	defer json.destroy_value(rv)
	rec := rv.(json.Object)

	w := json_obj_f32(rec, "w", 1280)
	h := json_obj_f32(rec, "h", 800)
	zoom := json_obj_f32(rec, "zoom", 1.0)
	thread := json_obj_str(rec, "thread", "")
	view := json_obj_str(rec, "view", "")

	// Scroll script: the recorded lead-up frames, then the dropped frame itself.
	steps := make([dynamic]Replay_Step, 0, 32)
	defer delete(steps)
	start_chat_scroll := json_obj_f32(rec, "chat_scroll", 0)
	if pv, ok := rec["prev"]; ok {
		if arr, is_a := pv.(json.Array); is_a {
			for item, idx in arr {
				row, is_row := item.(json.Array)
				if !is_row || len(row) < 6 do continue
				num :: proc(v: json.Value) -> f32 {
					#partial switch x in v {
					case json.Float:   return f32(x)
					case json.Integer: return f32(x)
					}
					return 0
				}
				if idx == 0 do start_chat_scroll = num(row[5])
				st := Replay_Step{dy = num(row[4])}
				if len(row) >= 8 { st.x = num(row[6]); st.y = num(row[7]) }
				append(&steps, st)
			}
		}
	}
	append(&steps, Replay_Step{dy = json_obj_f32(rec, "scroll_dy", 0), x = json_obj_f32(rec, "scroll_x", 0), y = json_obj_f32(rec, "scroll_y", 0)})

	state_path := state_override
	if len(state_path) == 0 {
		if snap := json_obj_str(rec, "snapshot", ""); len(snap) > 0 {
			dir := log_path[:max(0, strings.last_index_byte(log_path, '/'))]
			state_path = fmt.tprintf("%s/%s", dir, snap)
		} else if thread == PERF_SNAP_CHAT_ID {
			fmt.eprintln("perf-replay: this record has no snapshot to replay")
			return 1
		} else {
			state_path = diri_default_state_path(context.temp_allocator)
		}
	}

	// app_frame ends with free_all(context.temp_allocator): nothing below may live in temp memory.
	state_path = strings.clone(state_path)
	png_path = strings.clone(png_path)
	if !diri_os_headless_init(2.0, zoom) {
		fmt.eprintln("perf-replay: Metal unavailable")
		return 1
	}
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)

	app_init()
	perf_init(replay = true)
	if !store_state_load(state_path, &g_app.client.state) {
		fmt.eprintf("perf-replay: cannot load state %s\n", state_path)
		return 1
	}
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_zoom = zoom
	if len(layout_path) > 0 {
		ld, lerr := os.read_entire_file_from_path(layout_path, context.allocator)
		if lerr != nil {
			fmt.eprintf("perf-replay: cannot read %s\n", layout_path)
			return 1
		}
		layout_restore_from_bytes(&g_app, ld)
	}
	if len(thread) > 0 {
		found := false
		for ai in 0 ..< g_app.agent_count {
			if agent_id(&g_app.agents[ai]) == thread {
				select_agent(&g_app, ai)
				found = true
				break
			}
		}
		if !found {
			fmt.eprintf("perf-replay: %s is not in %s\n", thread, state_path)
			return 1
		}
	}

	Frame_Result :: struct {
		ms:     f32,
		phases: [Perf_Phase]f32,
		quads:  i32,
	}
	run_frame :: proc(ev: []Event, w, h: f32, quads: [^]Quad, qcap: i32) -> (r: Frame_Result, bg: [4]f32) {
		qc: i32
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		t0 := time.tick_now()
		_ = app_frame(raw_data(ev), i32(len(ev)), w, h, 1.0 / 120.0, quads, qcap, &qc, &bg, &dark, &ime)
		r.ms = f32(time.duration_milliseconds(time.tick_since(t0)))
		r.phases = g_perf.ring[g_perf.head].phase_ms
		r.quads = qc
		return
	}

	// Cold frame: first layout of this thread at this size (fonts, glyph atlas, height cache empty).
	g_app.chat_scroll.offset = start_chat_scroll
	cold, _ := run_frame(nil, w, h, quads, qcap)

	// Replay the recorded lead-up + dropped frame with the user's own scroll deltas.
	seq := make([dynamic]Frame_Result, 0, len(steps))
	last_bg: [4]f32
	for st in steps {
		ev: [1]Event
		n := 0
		if st.dy != 0 {
			sx, sy := st.x, st.y
			if sx == 0 && sy == 0 { sx = w * 0.62; sy = h * 0.5 }
			ev[0] = Event{kind = .Scroll, x = sx, y = sy, dy = st.dy}
			n = 1
		}
		r, bg := run_frame(ev[:n], w, h, quads, qcap)
		append(&seq, r)
		last_bg = bg
	}
	png_ok := false
	if len(png_path) > 0 && len(seq) > 0 {
		png_ok = diri_os_headless_render_png(strings.clone_to_cstring(png_path), seq[len(seq) - 1].quads, w, h, raw_data(last_bg[:]))
	}

	// Sustained: keep scrolling with the same pattern (back and forth so it never hits an edge).
	sus := make([dynamic]f32, 0, extra_frames)
	phase_samples: [Perf_Phase][dynamic]f32
	for p in Perf_Phase do phase_samples[p] = make([dynamic]f32, 0, extra_frames)
	dir: f32 = 1
	for f in 0 ..< extra_frames {
		st := steps[f % len(steps)]
		dy := st.dy != 0 ? st.dy : -12.0
		if f % 60 == 0 do dir = -dir
		sx, sy := st.x, st.y
		if sx == 0 && sy == 0 { sx = w * 0.62; sy = h * 0.5 }
		ev := [1]Event{Event{kind = .Scroll, x = sx, y = sy, dy = dy * dir}}
		r, _ := run_frame(ev[:], w, h, quads, qcap)
		append(&sus, r.ms)
		for p in Perf_Phase do append(&phase_samples[p], r.phases[p])
	}

	budget: f32 = 1000.0 / 120.0
	over := 0
	for v in sus do if v > budget do over += 1
	sb := strings.builder_make(0, 2048)
	fmt.sbprintf(&sb, `{{"replayed_serial":%d,"view":"%s","thread":"%s","w":%.0f,"h":%.0f,"state":"%s",`, json_obj_int(rec, "serial", -1), view, thread, w, h, state_path)
	fmt.sbprintf(&sb, `"recorded":{{"interval_ms":%.2f,"missed":%d,"cpu_ms":%.3f,"app_ms":%.3f,"wait_ms":%.3f,"gpu_ms":%.3f}},`,
		json_obj_f32(rec, "interval_ms", 0), json_obj_int(rec, "missed", 0), json_obj_f32(rec, "cpu_ms", 0), json_obj_f32(rec, "app_ms", 0), json_obj_f32(rec, "wait_ms", 0), json_obj_f32(rec, "gpu_ms", 0))
	fmt.sbprintf(&sb, `"cold_ms":%.3f,`, cold.ms)
	strings.write_string(&sb, `"sequence_ms":[`)
	for r, i in seq {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, "%.3f", r.ms)
	}
	dropped := len(seq) > 0 ? seq[len(seq) - 1] : Frame_Result{}
	fmt.sbprintf(&sb, `],"dropped_frame":{{"ms":%.3f,"quads":%d,"phases":{{`, dropped.ms, dropped.quads)
	for p, i in Perf_Phase {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `"%s":%.3f`, perf_phase_name(p), dropped.phases[p])
	}
	fmt.sbprintf(&sb, `}}}},"sustained":{{"frames":%d,"p50":%.3f,"p95":%.3f,"p99":%.3f,"max":%.3f,"over_budget":%d,"headroom_fps_p95":%.0f,"phase_p95":{{`,
		len(sus), perf_percentile(sus[:], 0.5), perf_percentile(sus[:], 0.95), perf_percentile(sus[:], 0.99), perf_percentile(sus[:], 1.0), over,
		perf_percentile(sus[:], 0.95) > 0 ? 1000.0 / perf_percentile(sus[:], 0.95) : 0)
	for p, i in Perf_Phase {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `"%s":%.3f`, perf_phase_name(p), perf_percentile(phase_samples[p][:], 0.95))
	}
	strings.write_string(&sb, "}}")
	if len(png_path) > 0 do fmt.sbprintf(&sb, `,"png":"%s","png_ok":%v`, png_path, png_ok)
	strings.write_string(&sb, "}\n")
	fmt.print(strings.to_string(sb))
	return 0
}

parse_int_or :: proc(s: string, fallback: int) -> int {
	if len(s) == 0 do return fallback
	n := 0
	neg := false
	for c, i in s {
		if i == 0 && c == '-' { neg = true; continue }
		if c < '0' || c > '9' do return fallback
		n = n * 10 + int(c - '0')
	}
	return neg ? -n : n
}
