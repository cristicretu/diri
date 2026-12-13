package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// State edges (state_edge.odin) through the real app_frame (headless Metal): 30 chats in three
// projects, 10 working, 5 waiting on you, 5 done and unread, 10 idle, in the sidebar and on the canvas.
//   DIRI_EDGE_PNG=<dir>   also writes the frames (canvas stills dark + light, the sweep, sidebar rows)
//   DIRI_EDGE_TIME=1      also prints GPU ms per frame and wakeups per second, at 1728 x 1117 @2x

@(test)
test_edge_dot_runs :: proc(t: ^testing.T) {
	n := 40
	// The head dot is full, the tail fades behind it, dots ahead are at rest.
	testing.expect(t, abs(state_edge_dot_level(10, n, 10) - 1) < 1e-4, "the head is lit")
	testing.expect(t, state_edge_dot_level(8, n, 10) < state_edge_dot_level(9, n, 10), "the tail fades")
	testing.expect(t, abs(state_edge_dot_level(14, n, 10) - 0.22) < 1e-4, "ahead of the head: at rest")
	// Two runs, half the border apart.
	testing.expect(t, abs(state_edge_dot_level(30, n, 10) - 1) < 1e-4, "the second run")
	// Marching is continuous: no dot jumps by more than a step's worth as the head moves.
	for k in 0 ..< n {
		prev := state_edge_dot_level(k, n, 0)
		for i in 1 ..= 400 {
			v := state_edge_dot_level(k, n, f32(i) * 0.1)
			testing.expectf(t, abs(v - prev) < 0.12, "dot %d jumped %v -> %v at head %v", k, prev, v, f32(i) * 0.1)
			prev = v
		}
	}
	// Wraps round the border.
	testing.expect(t, abs(state_edge_dot_level(0, n, f32(n)) - state_edge_dot_level(0, n, 0)) < 1e-4)
}

@(private = "file")
Se :: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	png:   string,
}

@(private = "file")
g_se: Se

@(private = "file")
se_frame :: proc(events: ..Event) -> bool {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	g_caret.reset_at = caret_clock_now(&g_caret) - CARET_BLINK_STOP_SEC - 1
	return app_frame(raw_data(events), i32(len(events)), g_se.w, g_se.h, 1.0 / 60, g_se.quads, g_se.qcap, &g_se.qc, &g_se.bg, &dark, &ime)
}

@(private = "file")
se_shot :: proc(name: string) {
	if len(g_se.png) == 0 do return
	bg := g_se.bg
	bg[3] = 1
	cp := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", g_se.png, name), context.temp_allocator)
	_ = diri_os_headless_render_png(cp, g_se.qc, g_se.w, g_se.h, &bg[0])
}

// Done lights in the last frame: breath quads in the done green (needs-you ones are amber).
@(private = "file")
se_done_lights :: proc() -> (n: int) {
	for q in g_se.quads[:g_se.qc] do if q.kind == BREATH_KIND && q.g > q.r do n += 1
	return
}

// Edge quads in the last frame: working dots, done rings, breaths.
@(private = "file")
se_count :: proc() -> (dots, done, breath: int) {
	for q in g_se.quads[:g_se.qc] {
		if q.kind == EDGE_KIND {
			if q.border_r < 0.5 do dots += 1
			else do done += 1
		} else if q.kind == BREATH_KIND do breath += 1
	}
	return
}

@(private = "file")
SE_WORKING := []int{1, 2, 3, 11, 12, 13, 15, 21, 22, 23}
@(private = "file")
SE_WAITING := []int{4, 7, 14, 24, 27}
@(private = "file")
SE_DONE := []int{5, 8, 17, 25, 28}

@(private = "file")
se_agent :: proc(i: int) -> ^Agent_Thread {
	ai := find_agent_idx_by_id(&g_app, fmt.tprintf("c-%02d", i))
	return ai >= 0 ? &g_app.agents[ai] : nil
}

@(private = "file")
se_set :: proc(i: int, working, waiting, done: bool) {
	a := se_agent(i)
	if a == nil do return
	a.is_thinking, a.needs_attention, a.has_reply = working, waiting, done
}

@(private = "file")
se_states :: proc() {
	for i in 0 ..< 30 do se_set(i, false, false, false)
	for i in SE_WORKING do se_set(i, true, false, false)
	for i in SE_WAITING do se_set(i, false, true, false)
	for i in SE_DONE do se_set(i, false, false, true)
}

// Clocks held at `t` seconds.
@(private = "file")
se_at :: proc(t: f32) {
	g_edge.held, g_breath.held = true, true
	g_edge.t, g_breath.t = t, t
	for &k in g_breath.keys[:g_breath.key_n] do k.since = -10
	_ = se_frame()
}

@(private = "file")
se_setup :: proc(t: ^testing.T, home: string, d: ^Daemon, dark := true) -> bool {
	d.state.prefs.onboarding_completed = true
	d.state.prefs.dark_mode = dark
	names := []string{"api", "web", "docs"}
	for g in names {
		_ = os.make_directory_all(fmt.tprintf("%s/%s", home, g))
		append(&d.state.groups, Store_Group{name = strings.clone(g), path = fmt.aprintf("%s/%s", home, g)})
	}
	titles := []string{"Fix the ledger rounding", "Retry on 429", "Cache the font atlas", "Drop old migrations", "Profile cold start", "Trim the bundle", "Port the invoice view", "Flaky upload test", "Rename the billing flag", "Tidy the README"}
	for i in 0 ..< 30 {
		g := names[i / 10]
		th := Store_Thread{id = fmt.aprintf("c-%02d", i), title = strings.clone(titles[i % 10]), cwd = fmt.aprintf("%s/%s", home, g), model_id = strings.clone("claude-opus-5-5"), last_provider = strings.clone("claude"), updated_at = i64(1000 - i), live_from = -1, steer_ok = true}
		append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Why does a long invoice drift by a cent?")})
		append(&th.messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), text = strings.clone("The rounding happens per line, so long invoices drift by a cent. I changed `sum_lines()` to keep integer cents.\n\n- one\n- two")})
		append(&d.state.threads, th)
	}
	app_init()
	g_app.ui_view.path = ""
	_ = daemon_client_apply_line(&g_app.client, daemon_build_state_event(d, tail = &State_Tail{}))
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.dark_mode = dark
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "c-00"))
	g_edge, g_breath = {}, {}
	for _ in 0 ..< 30 do if !se_frame() do break
	return testing.expect(t, g_app.agent_count == 30, "30 sessions")
}

// The canvas, open and fitted to the tiles of `ids` (empty: all).
@(private = "file")
se_canvas :: proc(ids: []int) {
	if !canvas_is_open() {
		canvas_request(.Out)
		for _ in 0 ..< 80 do _ = se_frame()
	}
	c := &g_canvas
	b: Rect
	first := true
	for i in 0 ..< c.n {
		ok := len(ids) == 0
		for id in ids do if int(c.tiles[i].agent) == find_agent_idx_by_id(&g_app, fmt.tprintf("c-%02d", id)) do ok = true
		if !ok do continue
		r := c.tiles[i].r
		if first {
			b = r
		} else {
			x0, y0 := min(b.x, r.x), min(b.y, r.y)
			b = Rect{x0, y0, max(b.x + b.w, r.x + r.w) - x0, max(b.y + b.h, r.y + r.h) - y0}
		}
		first = false
	}
	c.anim = false
	c.cam = canvas_cam_fit(b, c.fr.vp, 40, 0.7)
	c.lz_raw = 0
	_ = se_frame()
	_ = se_frame()
}

@(test)
test_state_edges :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/edge-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	png, has_png := os.lookup_env("DIRI_EDGE_PNG", context.allocator)
	g_se.png = has_png ? png : ""
	defer if has_png do delete(png)
	_, timing := os.lookup_env("DIRI_EDGE_TIME", context.temp_allocator)
	diri_os_wake_owner_only(true)
	g_marks_still, g_marks_still_fixed = false, true
	d: Daemon
	store_state_init(&d.state)
	defer {
		if canvas_is_open() do canvas_close()
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		store_state_destroy(&d.state)
		state_tail_sent_destroy(&d)
		g_app.dark_mode = true
		g_edge, g_breath = {}, {}
		g_marks_still, g_marks_still_fixed = false, false
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_se.quads = diri_os_headless_quad_buf(&g_se.qcap)
	g_se.w, g_se.h = 1300, 800
	if !se_setup(t, home, &d) do return

	// Nothing to say: no edges anywhere, and nothing asks for frames.
	_ = se_frame()
	dots, done, breath := se_count()
	testing.expect(t, dots == 0 && done == 0 && breath == 0, "an idle sidebar has no edges")

	// Done at launch: sidebar rows get a small still green light at the dot, never a ring or a run.
	se_states()
	g_edge = {}
	se_at(1)
	_, done, breath = se_count()
	testing.expectf(t, done == 0, "no ring round a sidebar row (%d)", done)
	testing.expectf(t, se_done_lights() >= 1, "a visible done row has its green light (%d)", se_done_lights())
	testing.expect_value(t, g_edge.sweeping, 0)
	for i in SE_DONE do testing.expect_value(t, state_edge_done_age(find_agent_idx_by_id(&g_app, fmt.tprintf("c-%02d", i))), f32(-1))

	// Finishing while watched: the light is on at once and still; nothing runs along the row.
	lights := se_done_lights()
	se_set(1, false, false, true)
	se_at(2)
	ai1 := find_agent_idx_by_id(&g_app, "c-01")
	testing.expect_value(t, state_edge_done_age(ai1), f32(0))
	g_edge.t = 2 + EDGE_SWEEP_S * 0.5
	_ = se_frame()
	testing.expectf(t, se_done_lights() == lights + 1, "the finished row lights (%d -> %d)", lights, se_done_lights())
	_, done, _ = se_count()
	testing.expectf(t, done == 0, "no run in the sidebar (%d)", done)
	se_set(1, true, false, false)
	se_at(3)

	// The canvas: dots for working cards, rings for done, breath for waiting, nothing for idle.
	se_canvas(nil)
	se_at(4)
	dots, done, breath = se_count()
	testing.expectf(t, dots == len(SE_WORKING), "one dotted border per working card (%d)", dots)
	testing.expectf(t, breath >= len(SE_WAITING), "every waiting card breathes (%d)", breath)
	testing.expectf(t, done >= len(SE_DONE), "done cards have rings (%d)", done)
	testing.expect(t, diri_os_headless_timer_in_ms() > 0, "marching dots ask for a timed frame")
	for q in g_se.quads[:g_se.qc] {
		if q.kind != EDGE_KIND || q.border_r > 0.5 do continue
		testing.expect(t, q.border_g == g_edge.t * EDGE_DOT_SPEED, "one shared clock")
	}

	// Off screen: a card out of view draws nothing.
	se_canvas([]int{0, 6, 9}) // idle tiles only, as close as it gets
	dots0, _, _ := se_count()
	se_canvas(nil)
	g_canvas.cam.x += 1e6
	_ = se_frame()
	dots, done, breath = se_count()
	testing.expectf(t, dots == 0, "no dots off screen (%d, %d near idle tiles)", dots, dots0)

	// Reduce Motion: dots hold still, no run, still rings.
	g_marks_still = true
	se_canvas(nil)
	se_set(2, false, false, true)
	se_at(5)
	testing.expect_value(t, state_edge_sweep(find_agent_idx_by_id(&g_app, "c-02")), f32(1))
	testing.expect(t, !state_edge_frame_end(), "Reduce Motion: no run")
	_ = se_frame()
	for q in g_se.quads[:g_se.qc] do if q.kind == EDGE_KIND && q.border_r < 0.5 do testing.expect(t, q.border_g == 0 && q.v0 == 1, "still dots")
	g_marks_still = false
	se_set(2, true, false, false)
	se_at(6)

	if len(g_se.png) > 0 do se_shots(home, &d)
	if timing do se_time(t)
}

// ── Pictures for the PR ──────────────────────────────────────────────────────

@(private = "file")
se_shots :: proc(home: string, d: ^Daemon) {
	// The api island: all four states side by side, dark and light.
	se_canvas(nil)
	l := g_canvas.tiles[canvas_tile_of(find_agent_idx_by_id(&g_app, "c-00"))].r
	g_canvas.cam = canvas_cam_centered(l.x + l.w * 0.5, l.y + l.h * 0.5, 0.17, g_canvas.fr.vp)
	near_cam := g_canvas.cam
	_ = se_frame()
	se_at(7.3)
	se_shot("canvas-dark")
	g_app.dark_mode = false
	for _ in 0 ..< 6 do _ = se_frame()
	se_at(7.3)
	se_shot("canvas-light")
	g_marks_still = true
	se_at(7.3)
	se_shot("canvas-light-reduced")
	g_app.dark_mode = true
	for _ in 0 ..< 6 do _ = se_frame()
	se_at(7.3)
	se_shot("canvas-dark-reduced")
	g_marks_still = false
	// Every card at once.
	se_canvas(nil)
	se_at(7.3)
	se_shot("canvas-all")
	g_canvas.cam = near_cam

	// Over time, at 30 frames a second: c-01 finishes (one run, then still), c-02 asks for you.
	g_canvas.cam = near_cam
	wl_mkdir_all(fmt.tprintf("%s/seq", g_se.png))
	t0 := f32(10)
	for i in 0 ..< 150 {
		if i == 20 do se_set(1, false, false, true)
		if i == 75 do se_set(2, false, true, false)
		se_at(t0 + f32(i) / 30)
		se_shot(fmt.tprintf("seq/%04d", i))
	}
	se_set(1, true, false, false)
	se_set(2, true, false, false)

	// The sidebar alone: done rows (a small green light) beside needs-you rows (the breath).
	canvas_close()
	for _ in 0 ..< 6 do _ = se_frame()
	se_at(BREATH_PERIOD * 0.5)
	se_shot("sidebar-dark")
	g_app.dark_mode = false
	for _ in 0 ..< 6 do _ = se_frame()
	se_at(BREATH_PERIOD * 0.5)
	se_shot("sidebar-light")
	g_app.dark_mode = true
	for _ in 0 ..< 6 do _ = se_frame()
	// A row finishing, at 30 frames a second.
	wl_mkdir_all(fmt.tprintf("%s/row", g_se.png))
	for i in 0 ..< 45 {
		if i == 5 do se_set(3, false, false, true)
		se_at(20 + f32(i) / 30)
		se_shot(fmt.tprintf("row/%04d", i))
	}
	se_set(3, true, false, false)
	g_edge.held, g_breath.held = false, false
}

// ── Cost ─────────────────────────────────────────────────────────────────────

@(private = "file")
se_median :: proc(v: []f64) -> f64 {
	slice.sort(v)
	return v[len(v) / 2]
}

// GPU ms of the frame as drawn, and of the edge quads alone (kinds 20 and 21).
@(private = "file")
se_gpu :: proc() -> (frame, alone: f64) {
	whole, own: [100]f64
	for i in 0 ..< 100 {
		_ = se_frame()
		whole[i] = diri_os_headless_frame_gpu_ms(g_se.qc, g_se.w, g_se.h, &g_se.bg)
		k := i32(0)
		for j in 0 ..< g_se.qc {
			q := g_se.quads[j]
			if q.kind != EDGE_KIND && q.kind != BREATH_KIND do continue
			g_se.quads[k] = q
			k += 1
		}
		own[i] = diri_os_headless_frame_gpu_ms(k, g_se.w, g_se.h, &g_se.bg)
		time.sleep(4 * time.Millisecond)
	}
	empty: [100]f64
	for i in 0 ..< 100 do empty[i] = diri_os_headless_frame_gpu_ms(0, g_se.w, g_se.h, &g_se.bg)
	return se_median(whole[:]), max(se_median(own[:]) - se_median(empty[:]), 0)
}

@(private = "file")
se_live_frame :: proc(dt: f32) -> (ms: f64, wants_more: bool) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	t0 := time.tick_now()
	more := app_frame(nil, 0, g_se.w, g_se.h, dt, g_se.quads, g_se.qcap, &g_se.qc, &g_se.bg, &dark, &ime)
	return time.duration_milliseconds(time.tick_since(t0)), more
}

@(private = "file")
se_time :: proc(t: ^testing.T) {
	w, h := g_se.w, g_se.h
	g_se.w, g_se.h = 1728, 1117
	defer g_se.w, g_se.h = w, h
	g_edge.held, g_breath.held = false, false
	cases := []struct {
		name:  string,
		state: int, // 0 all idle, 1 the 30-card mix
	}{{"30 cards, all idle", 0}, {"30 cards: 10 work, 5 wait, 5 done", 1}}
	for c in cases {
		if c.state == 0 {
			for i in 0 ..< 30 do se_set(i, false, false, false)
		} else {
			se_states()
		}
		se_canvas(nil)
		for _ in 0 ..< 30 do _ = se_frame()
		frame, alone := se_gpu()
		p := idle_probe_run(se_live_frame, 0.5, 3.0)
		dots, done, breath := se_count()
		fmt.printf("edge %-36s dots %d rings %d breaths %d  GPU frame %.3f ms  edges alone %.3f ms  frames/s %.1f (timer %.1f, anim %.1f)  main-thread CPU %.2f%%  idle wakeups/s %.1f\n",
			c.name, dots, done, breath, frame, alone, f64(p.frames) / p.secs, f64(p.by_trigger[.Timer]) / p.secs, f64(p.by_trigger[.Anim]) / p.secs, p.thread_cpu_ms / (p.secs * 10), f64(p.idle_wakeups) / p.secs)
	}
	// Only done rings (still): nothing should wake.
	for i in 0 ..< 30 do se_set(i, false, false, false)
	for i in SE_DONE do se_set(i, false, false, true)
	for _ in 0 ..< 10 do _ = se_frame()
	p := idle_probe_run(se_live_frame, 1.5, 3.0) // past the breaths settling out
	fmt.printf("edge %-36s frames/s %.1f (timer %.1f)\n", "30 cards: 5 done, rest idle", f64(p.frames) / p.secs, f64(p.by_trigger[.Timer]) / p.secs)
	testing.expectf(t, p.by_trigger[.Timer] <= 2, "still rings: no timed wakes (got %d)", p.by_trigger[.Timer])
	se_states()
	for _ in 0 ..< 10 do _ = se_frame()
	hidden := idle_probe_run(se_live_frame, 0.3, 2.0, occluded = true)
	fmt.printf("edge %-36s frames/s %.1f\n", "the mix, window covered", f64(hidden.frames) / hidden.secs)
}
