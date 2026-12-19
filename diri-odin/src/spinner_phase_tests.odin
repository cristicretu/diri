package diri

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:sync"
import "core:testing"

// The working mark's phase comes from one clock (g_loader_clock). Hovering rows, re-sorting, a new
// row, the app's own start time, and drawing by frames instead of a Core Animation layer must not
// change which dots are lit at a given moment.

@(private = "file")
PH_W :: f32(1280)
@(private = "file")
PH_H :: f32(560)

@(private = "file")
Ph_Dots :: struct {
	key:   u64,
	alpha: [9]f32,
}

@(private = "file")
ph_agent :: proc(app: ^App_State, i: int, id: string, group: int, ts: i64, working: bool) {
	app.agents[i] = Agent_Thread{group = group, sort_ts = ts, turn = working ? .Working : .Idle}
	a := &app.agents[i]
	copy(a.id_buf[:], id)
	a.id_len = len(id)
	copy(a.title_buf[:], id)
	a.title_len = len(id)
}

// One sidebar frame drawn by frames (moving = true keeps every loader's quads), hovering (mx, my).
// Returns each keyed loader's nine dot alphas and the frame's sidebar geometry.
@(private = "file")
ph_frame :: proc(app: ^App_State, mx, my: f32, out: ^[CA_MARKS_MAX]Ph_Dots) -> (n: int, sg: Sidebar_Geom) {
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	dl := Draw_List{quads = quads, cap = qcap}
	th := theme_build(.Neutral, true, false)
	sm := size_metrics(app.size_tier)
	lay := compute_shell_layout(PH_W, PH_H, app.sidebar_side, app.sidebar_width, 1.0, 0.0)
	sg = compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, PH_H, lay.sidebar_clip_r)
	app.sidebar_scroll.content_h = sg.content_h
	ca_marks_frame_begin()
	_, _ = draw_sidebar_contents(&dl, &sg, app, &th, sm, mx, my, false, 0)
	_ = ca_marks_finish(&dl, true)
	for mi in 0 ..< g_ca_mark_count {
		m := g_ca_marks[mi]
		if m.key == 0 || m.q1 - m.q0 != 9 do continue
		out[n].key = m.key
		for k in 0 ..< 9 do out[n].alpha[k] = dl.quads[m.q0 + i32(k)].a / max(m.color[3], 0.001)
		n += 1
	}
	return
}

@(private = "file")
ph_find :: proc(d: []Ph_Dots, key: u64) -> (Ph_Dots, bool) {
	for x in d do if x.key == key do return x, true
	return {}, false
}

// What the Core Animation layer shows at media time `clock` (platform_macos.m mark_build: 33
// keyframes over one period, begun at a whole period of the same clock).
@(private = "file")
ph_layer_alpha :: proc(clock: f64, speed: f32, dot: int) -> f32 {
	phase := [9]f64{0.0, 0.7, 1.4, 4.9, 2.8, 2.1, 4.2, 3.5, 2.8}
	period := 2.0 * math.PI / (5.2 * f64(speed))
	f := math.mod(clock, period) / period * 32.0
	k := int(f)
	val :: proc(k: int, ph: f64) -> f64 {
		w := 0.5 + 0.5 * math.sin(2.0 * math.PI * f64(k) / 32.0 - ph * 0.85)
		return 0.18 + 0.82 * w * w
	}
	a, b := val(k, phase[dot]), val(k + 1, phase[dot])
	return f32(a + (b - a) * (f - f64(k)))
}

@(test)
test_spinner_phase_survives_hover_and_resort :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	defer g_loader_clock = 0

	app := new(App_State)
	defer {
		for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(app.ui_view.entries)
		free(app)
	}
	app.locale = .EN
	app.sidebar_open = true
	app.sidebar_side = .Left
	app.sidebar_width = 280
	app.group_count = 1
	copy(app.groups[0].name_buf[:], "diri")
	app.groups[0].name_len = 4
	app.active_agent = -1
	now := diri_now_unix()
	for i in 0 ..< 6 do ph_agent(app, i, fmt.tprintf("p%d", i), 0, now - 9_000 + i64(i) * 60, i == 1 || i == 4)
	app.agent_count = 6
	keys := [2]u64{ca_mark_key_for("p1"), ca_mark_key_for("p4")}

	// A media time days into uptime, mid-period.
	T := f64(386_412.3175)
	g_loader_clock = T
	app.elapsed_sec = 12.5
	base: [CA_MARKS_MAX]Ph_Dots
	nb, sg := ph_frame(app, -1, -1, &base)
	testing.expect_value(t, nb, 2)

	// The frames-drawn loader shows what the layer shows at the same moment.
	for d in base[:nb] {
		for k in 0 ..< 9 {
			want := ph_layer_alpha(T, 1.0, k)
			testing.expectf(t, abs(d.alpha[k] - want) < 0.03, "dot %d: frames %.3f, layer %.3f", k, d.alpha[k], want)
		}
	}

	check :: proc(t: ^testing.T, base: []Ph_Dots, got: []Ph_Dots, keys: [2]u64, what: string, under: u64 = 0) {
		for key in keys {
			if key == under { // the row under the pointer says Close instead
				_, there := ph_find(got, key)
				testing.expectf(t, !there, "%s: no mark beside Close", what)
				continue
			}
			b, ok0 := ph_find(base, key)
			g, ok1 := ph_find(got, key)
			testing.expectf(t, ok0 && ok1, "%s: loader drawn", what)
			for k in 0 ..< 9 do testing.expectf(t, abs(b.alpha[k] - g.alpha[k]) < 1e-4, "%s: dot %d %.4f -> %.4f", what, k, b.alpha[k], g.alpha[k])
		}
	}

	// Pointer enters and leaves every row, working ones included; the app's own clock moves too.
	got: [CA_MARKS_MAX]Ph_Dots
	for ri in 0 ..< sg.row_count {
		r := sg.rows[ri].r
		app.elapsed_sec += 0.37
		n, _ := ph_frame(app, r.x + r.w * 0.5, r.y + r.h * 0.5, &got)
		check(t, base[:nb], got[:n], keys, fmt.tprintf("hover row %d", ri), sg.rows[ri].kind == .Agent ? ca_mark_key_for(agent_id(&app.agents[sg.rows[ri].agent_idx])) : 0)
		n, _ = ph_frame(app, -1, -1, &got)
		check(t, base[:nb], got[:n], keys, fmt.tprintf("leave row %d", ri))
	}

	// A new row on top and a re-sort move the working rows; their dots stay put in time.
	ph_agent(app, 6, "fresh", 0, now, false)
	app.agent_count = 7
	n, _ := ph_frame(app, -1, -1, &got)
	check(t, base[:nb], got[:n], keys, "insert")
	app.agents[1].sort_ts = now + 30
	n, _ = ph_frame(app, -1, -1, &got)
	check(t, base[:nb], got[:n], keys, "re-sort")
	app.active_agent = 4
	n, _ = ph_frame(app, -1, -1, &got)
	for d in got[:n] {
		for k in 0 ..< 9 do testing.expectf(t, abs(d.alpha[k] - ph_layer_alpha(T, 1.0, k)) < 0.03, "selected: dot %d", k)
	}

	// The clock alone moves it.
	g_loader_clock = T + 0.3
	n, _ = ph_frame(app, -1, -1, &got)
	moved := false
	b0, _ := ph_find(base[:nb], keys[0])
	g0, _ := ph_find(got[:n], keys[0])
	for k in 0 ..< 9 do if abs(b0.alpha[k] - g0.alpha[k]) > 0.05 do moved = true
	testing.expect(t, moved, "0.3 s later the dots differ")
}

@(test)
test_loader_phase_one_clock :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_loader_clock is app-wide: other tests' frames draw spinners with it
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer g_loader_clock = 0
	g_loader_clock = 0
	testing.expect(t, abs(loader_phase(2.0, 1.0) - f32(10.4 - 2 * math.PI)) < 1e-5) // no clock: the caller's seconds
	g_loader_clock = 1000.0
	a := loader_phase(2.0, 1.0)
	b := loader_phase(777.0, 1.0)
	testing.expect_value(t, a, b) // the caller's seconds no longer matter
	testing.expect(t, a >= 0 && a < 2 * math.PI + 1e-4)
	// One full period later: the same phase. Connecting's slower speed too.
	p := 2.0 * math.PI / 5.2
	g_loader_clock = 1000.0 + p
	testing.expect(t, abs(loader_phase(0, 1.0) - a) < 1e-4)
	g_loader_clock = 1e6 + 0.25
	c := loader_phase(0, 0.55)
	g_loader_clock = 1e6 + 0.25 + 2.0 * math.PI / (5.2 * 0.55)
	testing.expect(t, abs(loader_phase(0, 0.55) - c) < 1e-3)
}
