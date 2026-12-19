package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// ── Radial menu benchmark (`diri-odin --bench ring --dir <states_dir>`) ──────
// Measures real app_frame CPU (p50/p95/max + per-phase breakdown), real Metal GPU
// (diri_os_headless_frame_gpu_ms), quad count, and hold-timer contention survival
// across heavy chat (long.json: 2,000 messages) and canvas (canvas.json: 46 threads).

@(private = "file")
br_pct :: proc(vals: []f64, q: f64) -> f64 {
	if len(vals) == 0 do return 0
	tmp := slice.clone(vals)
	defer delete(tmp)
	slice.sort(tmp)
	idx := clamp(int(q * f64(len(tmp) - 1) + 0.5), 0, len(tmp) - 1)
	return tmp[idx]
}

@(private = "file")
br_sweep :: proc(quads: [^]Quad, qcap: i32, frames: int) -> (
	cpu_p50, cpu_p95, cpu_max: f64,
	gpu_p50, gpu_p95: f64,
	avg_quads: f64,
	phase_avg: [Perf_Phase]f64,
) {
	cx, cy := f32(640), f32(400)
	items: [RING_MAX]Launcher_Item
	n := ring_build_items(&g_app, &items)
	if n == 0 {
		lead := [3]Launcher_Item{
			{kind = .Gui_Chat, id = "gui:chat", label = "New chat"},
			{kind = .Tui_Agent, tui_agent = .Claude, id = "tui:claude", label = "Claude Code"},
			{kind = .Tui_Agent, tui_agent = .Codex, id = "tui:codex", label = "Codex"},
		}
		tools := [3]Launcher_Item{
			{kind = .Terminal, id = "tool:terminal", label = "Terminal"},
			{kind = .Notes, id = "tool:notes", label = "Notes"},
			{kind = .Browser, id = "tool:browser", label = "Browser"},
		}
		n = ring_arrange(lead[:], tools[:], &items)
	}

	g_ring = Ring_Press{hovered = -1, chosen = -1}
	ring_open(&g_ring, cx, cy, items[:n], 0, cx, cy, ring_now())

	cpu_ms := make([dynamic]f64, 0, frames)
	gpu_ms := make([dynamic]f64, 0, frames)
	defer delete(cpu_ms)
	defer delete(gpu_ms)

	total_q: i64 = 0
	qc: i32
	bg: [4]f32
	dark: bool
	ime: [4]f32

	for i in 0 ..< frames {
		ang := f32(i) / f32(frames) * math.TAU * 2.0
		rad: f32 = (i % 40 < 6) ? 6.0 : 78.0
		px := cx + rad * math.sin(ang)
		py := cy - rad * math.cos(ang)

		evs: [2]Event
		ev_n := 1
		evs[0] = Event{kind = .Mouse_Move, x = px, y = py}
		if i % 4 == 0 {
			evs[1] = Event{kind = .Key_Down, key = .T, mods = MOD_CMD, phase = KEY_PHASE_HELD | KEY_PHASE_REPEAT}
			ev_n = 2
		}

		diri_os_headless_frame_tick()
		t0 := time.tick_now()
		_ = app_frame(&evs[0], i32(ev_n), 1280, 800, 1.0 / 120.0, quads, qcap, &qc, &bg, &dark, &ime)
		elapsed := time.duration_milliseconds(time.tick_since(t0))
		append(&cpu_ms, elapsed)
		total_q += i64(qc)

		pf := g_perf.ring[g_perf.head]
		for p in Perf_Phase do phase_avg[p] += f64(pf.phase_ms[p])

		if i % 4 == 0 {
			gms := diri_os_headless_frame_gpu_ms(qc, 1280, 800, &bg)
			if gms >= 0 do append(&gpu_ms, gms)
		}
	}

	for p in Perf_Phase do phase_avg[p] /= f64(frames)
	cpu_p50 = br_pct(cpu_ms[:], 0.50)
	cpu_p95 = br_pct(cpu_ms[:], 0.95)
	cpu_max = br_pct(cpu_ms[:], 1.00)
	gpu_p50 = br_pct(gpu_ms[:], 0.50)
	gpu_p95 = br_pct(gpu_ms[:], 0.95)
	avg_quads = f64(total_q) / f64(frames)
	g_ring = Ring_Press{hovered = -1, chosen = -1}
	return
}

@(private = "file")
br_render_visuals :: proc(out_dir: string, quads: [^]Quad, qcap: i32) {
	os.make_directory(out_dir)
	lead := [3]Launcher_Item{
		{kind = .Gui_Chat, id = "gui:chat", label = "New chat"},
		{kind = .Tui_Agent, tui_agent = .Claude, id = "tui:claude", label = "Claude Code"},
		{kind = .Tui_Agent, tui_agent = .Codex, id = "tui:codex", label = "Codex"},
	}
	tools := [3]Launcher_Item{
		{kind = .Terminal, id = "tool:terminal", label = "Terminal"},
		{kind = .Notes, id = "tool:notes", label = "Notes"},
		{kind = .Browser, id = "tool:browser", label = "Browser"},
	}
	items: [RING_MAX]Launcher_Item
	n := ring_arrange(lead[:], tools[:], &items)

	W, H :: f32(420), f32(320)
	shot_ring :: proc(quads: [^]Quad, qcap: i32, dark: bool, dt: f32, path: string) {
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
		_ = ring_draw(&dl, &g_app, &th, dt)
		bg := th.surfaces[0]
		bg[3] = 1
		_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0])
	}

	settled := ring_now() - 10
	for dark in ([2]bool{true, false}) {
		theme := dark ? "dark" : "light"
		g_ring = Ring_Press{hovered = -1, chosen = -1}
		ring_open(&g_ring, W / 2, H / 2, items[:n], -1, W / 2, H / 2, settled)
		g_ring.group = -1
		shot_ring(quads, qcap, dark, 0, fmt.tprintf("%s/open-%s.png", out_dir, theme))

		_ = ring_track(&g_ring, W / 2 + 70, H / 2 + 40, settled) // Codex
		g_ring.glide_at = settled
		shot_ring(quads, qcap, dark, 0, fmt.tprintf("%s/after-%s.png", out_dir, theme))

		// 72-frame smooth 60fps animation: spring open -> sweep 4 slices -> dip hub -> lock Codex
		g_ring = Ring_Press{hovered = -1, chosen = -1}
		ring_open(&g_ring, W / 2, H / 2, items[:n], -1, W / 2, H / 2, ring_now())
		g_ring.group = -1
		dt :: f32(1.0 / 60.0)
		for f in 0 ..< 72 {
			t := ring_now()
			switch {
			case f < 14:
				// Opening spring bloom at hub
			case f < 26:
				// Glide up to 12 o'clock (New chat)
				_ = ring_track(&g_ring, W / 2, H / 2 - 78, t)
			case f < 38:
				// Sweep clockwise to 2 o'clock (Claude Code)
				_ = ring_track(&g_ring, W / 2 + 68, H / 2 - 40, t)
			case f < 50:
				// Sweep clockwise to 4 o'clock (Codex)
				_ = ring_track(&g_ring, W / 2 + 68, H / 2 + 40, t)
			case f < 60:
				// Sweep to 6 o'clock (Terminal)
				_ = ring_track(&g_ring, W / 2, H / 2 + 78, t)
			case:
				// Return cleanly to Codex
				_ = ring_track(&g_ring, W / 2 + 68, H / 2 + 40, t)
			}
			shot_ring(quads, qcap, dark, dt, fmt.tprintf("%s/sweep-%s-%02d.png", out_dir, theme, f))
		}
	}

	// Full-app context shots (dark & light) with radial menu open over the active workspace.
	qc: i32
	bg: [4]f32
	dark_out: bool
	ime: [4]f32
	for dark in ([2]bool{true, false}) {
		theme := dark ? "dark" : "light"
		g_app.dark_mode = dark
		g_ring = Ring_Press{hovered = -1, chosen = -1}
		ring_open(&g_ring, 640, 400, items[:n], 0, 640, 400, settled)
		_ = ring_track(&g_ring, 640 + 70, 400 + 40, settled)
		g_ring.glide_at = settled
		for _ in 0 ..< 16 {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, 1280, 800, 1.0 / 60.0, quads, qcap, &qc, &bg, &dark_out, &ime)
		}
		path := fmt.tprintf("%s/app-%s.png", out_dir, theme)
		_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), qc, 1280, 800, &bg[0])
	}
	g_ring = Ring_Press{hovered = -1, chosen = -1}
}

bench_ring :: proc(states_dir: string, png_dir: string = "") -> int {
	if len(states_dir) == 0 {
		fmt.eprintln("usage: diri-odin --bench ring --dir <states_dir>")
		return 2
	}
	if !diri_os_headless_init(2.0, 1.0) {
		fmt.eprintln("bench_ring: Metal unavailable")
		return 1
	}
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	app_init()
	perf_init(replay = true)
	g_marks_still = false

	// 1. Hold-timer contention check: an earlier 50ms wake must not drop the ring's hold timer.
	g_ring = Ring_Press{hovered = -1, chosen = -1}
	diri_os_request_render_after(50.0)
	ev_down := Event{kind = .Key_Down, key = .T, mods = MOD_CMD, phase = KEY_PHASE_HELD}
	qc: i32
	bg: [4]f32
	dark: bool
	ime: [4]f32
	_ = app_frame(&ev_down, 1, 1280, 800, 1.0 / 120.0, quads, qcap, &qc, &bg, &dark, &ime)
	time.sleep(55 * time.Millisecond)
	_ = diri_os_headless_take_timer()
	_ = app_frame(nil, 0, 1280, 800, 0.055, quads, qcap, &qc, &bg, &dark, &ime)
	timer_after_caret := diri_os_headless_timer_in_ms()
	hold_timer_ok := timer_after_caret >= 0 && timer_after_caret <= 250.0
	g_ring = Ring_Press{hovered = -1, chosen = -1}

	// 2. Heavy Chat (long.json: 2,000 messages)
	long_path := fmt.tprintf("%s/long.json", states_dir)
	if !store_state_load(long_path, &g_app.client.state) {
		fmt.eprintf("bench_ring: cannot load %s\n", long_path)
		return 1
	}
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count {
		if agent_id(&g_app.agents[ai]) == "t-bench-5" {
			select_agent(&g_app, ai)
			break
		}
	}
	for _ in 0 ..< 12 {
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, 1280, 800, 1.0 / 120.0, quads, qcap, &qc, &bg, &dark, &ime)
	}
	scroll_ev := Event{kind = .Scroll, x = 640, y = 400, dy = 600}
	_ = app_frame(&scroll_ev, 1, 1280, 800, 1.0 / 120.0, quads, qcap, &qc, &bg, &dark, &ime)
	for _ in 0 ..< 24 {
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, 1280, 800, 1.0 / 120.0, quads, qcap, &qc, &bg, &dark, &ime)
	}
	cblur_n := g_composer_blur_count
	c_p50, c_p95, c_max, cg_p50, cg_p95, c_quads, c_ph := br_sweep(quads, qcap, 120)

	// 3. Heavy Canvas (canvas.json: 46 threads)
	canvas_path := fmt.tprintf("%s/canvas.json", states_dir)
	if !store_state_load(canvas_path, &g_app.client.state) {
		fmt.eprintf("bench_ring: cannot load %s\n", canvas_path)
		return 1
	}
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	pinch_ev := Event{kind = .Magnify, x = 640, y = 400, dx = -0.35, key = Key_Code(1)}
	_ = app_frame(&pinch_ev, 1, 1280, 800, 1.0 / 120.0, quads, qcap, &qc, &bg, &dark, &ime)
	for _ in 0 ..< 20 {
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, 1280, 800, 1.0 / 120.0, quads, qcap, &qc, &bg, &dark, &ime)
	}
	v_p50, v_p95, v_max, vg_p50, vg_p95, v_quads, v_ph := br_sweep(quads, qcap, 120)

	if len(png_dir) > 0 {
		// Close canvas and re-load seeded chat so full-app context screenshots show a clean chat.
		g_canvas = {}
		seeded_path := fmt.tprintf("%s/seeded.json", states_dir)
		if store_state_load(seeded_path, &g_app.client.state) {
			g_app.client.has_state = true
			sync_app_from_daemon(&g_app)
			g_app.onboarding.active = false
			if g_app.agent_count > 0 do select_agent(&g_app, 0)
		}
		br_render_visuals(png_dir, quads, qcap)
	}

	fmt.printf(
		`{{"case":"ring","hold_timer_ok":%v,"timer_after_caret_ms":%.1f,"cblur_regions":%d,` +
		`"chat_cpu_p50_ms":%.3f,"chat_cpu_p95_ms":%.3f,"chat_cpu_max_ms":%.3f,"chat_gpu_p50_ms":%.3f,"chat_gpu_p95_ms":%.3f,"chat_quads":%.0f,` +
		`"chat_phases":{{"poll":%.3f,"layout":%.3f,"events":%.3f,"anim":%.3f,"sidebar":%.3f,"sheet":%.3f,"overlays":%.3f}},` +
		`"canvas_cpu_p50_ms":%.3f,"canvas_cpu_p95_ms":%.3f,"canvas_cpu_max_ms":%.3f,"canvas_gpu_p50_ms":%.3f,"canvas_gpu_p95_ms":%.3f,"canvas_quads":%.0f,` +
		`"canvas_phases":{{"poll":%.3f,"layout":%.3f,"events":%.3f,"anim":%.3f,"sidebar":%.3f,"sheet":%.3f,"overlays":%.3f}}}}` + "\n",
		hold_timer_ok, timer_after_caret, cblur_n,
		c_p50, c_p95, c_max, cg_p50, cg_p95, c_quads,
		c_ph[.Poll], c_ph[.Layout], c_ph[.Events], c_ph[.Anim], c_ph[.Sidebar], c_ph[.Sheet], c_ph[.Overlays],
		v_p50, v_p95, v_max, vg_p50, vg_p95, v_quads,
		v_ph[.Poll], v_ph[.Layout], v_ph[.Events], v_ph[.Anim], v_ph[.Sidebar], v_ph[.Sheet], v_ph[.Overlays],
	)
	return 0
}
