package diri

import "core:fmt"
import "core:os"
import "core:strings"

// `Diri Update Dev` only: `diri-odin --render-update-note OUT [scale]` renders every state of the
// update note headlessly, through the real app_frame, in DIRI_UPDATE_DEV_HOME's made-up app.
//   <scene>-<state>.png for each scene below; seq/NNNN.png, one frame at 60 fps, for a film.

g_un_render_ver: string
g_un_rendering: bool

when UPDATE_NOTE_DEV {
	@(private = "file")
	Un_R :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
		out:   string,
		film:  int,
		on:    bool,
	}
	@(private = "file")
	un_r: Un_R

	@(private = "file")
	un_r_frame :: proc(events: []Event = nil, dt: f32 = 1.0 / 60) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		g_un_clock += dt
		a := app_frame(raw_data(events), i32(len(events)), un_r.w, un_r.h, dt, un_r.quads, un_r.cap, &un_r.qc, &un_r.bg, &dark, &ime)
		if un_r.on {
			un_r_png(fmt.tprintf("seq/%04d", un_r.film))
			un_r.film += 1
		}
		return a
	}

	// As the app runs it: the real clock.
	@(private = "file")
	un_r_live_frame :: proc(dt: f32) -> (ms: f64, wants_more: bool) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return 0, app_frame(nil, 0, un_r.w, un_r.h, dt, un_r.quads, un_r.cap, &un_r.qc, &un_r.bg, &dark, &ime)
	}

	@(private = "file")
	un_r_png :: proc(name: string) {
		path := fmt.tprintf("%s/%s.png", un_r.out, name)
		bg := un_r.bg
		bg[3] = 1
		if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), un_r.qc, un_r.w, un_r.h, &bg[0]) do fmt.eprintln("render failed:", path)
	}

	@(private = "file")
	un_r_run :: proc(n: int) {for _ in 0 ..< n do _ = un_r_frame()}

	@(private = "file")
	un_r_mouse :: proc(kind: Event_Kind, r: Rect) {
		_ = un_r_frame({Event{kind = .Mouse_Move, x = r.x + r.w * 0.5, y = r.y + r.h * 0.5}})
		if kind != .Mouse_Move do _ = un_r_frame({Event{kind = kind, x = r.x + r.w * 0.5, y = r.y + r.h * 0.5}})
	}

	@(private = "file")
	un_r_reset :: proc(ver: string) {
		path := g_un.path
		g_un = {}
		g_un.path = path
		g_un_render_ver = ver
		_ = un_r_frame({Event{kind = .Mouse_Move, x = un_r.w * 0.5, y = un_r.h * 0.4}})
	}

	Un_Scene :: struct {
		name:   string,
		dark:   bool,
		side:   Sidebar_Side,
		open:   bool,
		w, h:   f32,
		sb_w:   f32,
		loc:    Locale,
		preset: Theme_Preset,
		reduce: bool,
	}

	un_render_main :: proc(args: []string) -> int {
		if len(args) < 1 do return 2
		scale: f32 = len(args) > 1 && args[1] == "1" ? 1 : 2
		un_r.out = strings.clone(args[0])
		wl_mkdir_all(fmt.tprintf("%s/seq", un_r.out))
		if !diri_os_headless_init(scale, 1.0) {
			fmt.eprintln("render-update-note: Metal unavailable")
			return 1
		}
		un_r.quads = diri_os_headless_quad_buf(&un_r.cap)
		g_un_rendering = true
		g_un_clock = 0
		app_init()
		perf_init(replay = true)
		if !store_state_load(diri_default_state_path(context.temp_allocator), &g_app.client.state) do return 1
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
		g_app.layout_store.restored = true
		scenes := []Un_Scene {
			{"dark-left", true, .Left, true, 1280, 800, 244, .EN, .Neutral, false},
			{"light-left", false, .Left, true, 1280, 800, 244, .EN, .Neutral, false},
			{"dark-right", true, .Right, true, 1280, 800, 244, .EN, .Neutral, false},
			{"light-right", false, .Right, true, 1280, 800, 244, .EN, .Neutral, false},
			{"dark-hidden", true, .Right, false, 1280, 800, 244, .EN, .Neutral, false},
			{"light-hidden", false, .Left, false, 1280, 800, 244, .EN, .Neutral, false},
			{"narrow", true, .Right, true, 640, 480, 192, .EN, .Neutral, false},
			{"narrow-es", false, .Left, true, 640, 480, 192, .ES, .Neutral, false},
			{"es", true, .Left, true, 1280, 800, 244, .ES, .Neutral, false},
			{"zh", true, .Right, true, 1280, 800, 244, .ZH, .Neutral, false},
			{"ja", true, .Left, true, 1280, 800, 244, .JA, .Neutral, false},
			{"ko", true, .Right, true, 1280, 800, 244, .KO, .Neutral, false},
			{"rose", true, .Left, true, 1280, 800, 244, .EN, .Rose_Pine, false},
			{"wide", false, .Right, true, 1440, 900, 360, .EN, .Neutral, false},
			{"reduce", true, .Right, true, 1280, 800, 244, .EN, .Neutral, true},
		}
		g_app.usage_today.scanned = true
		g_app.usage_today.label_len = copy(g_app.usage_today.label_buf[:], "$11.84 · 8.4M")
		for s, si in scenes {
			g_app.dark_mode = s.dark
			g_app.theme_preset = s.preset
			g_app.sidebar_side = s.side
			g_app.sidebar_open = s.open
			g_app.sidebar_width = s.sb_w
			g_app.locale = s.loc
			g_un_force_reduce = s.reduce
			un_r.w, un_r.h = s.w, s.h
			g_app.sidebar_open_sp = spring_init(s.open ? 1 : 0)
			g_app.sidebar_side_sp = spring_init(s.side == .Right ? 1 : 0)
			g_app.sidebar_peeking = false
			g_app.agents[0].turn = .Working
			shot :: proc(s: Un_Scene, state: string) {un_r_png(fmt.tprintf("%s-%s", s.name, state))}

			un_r_reset("")
			un_r_run(40)
			shot(s, "0-none")
			un_r_reset(fmt.tprintf("2.0.%d", si))
			g_un_render_ver = strings.clone(g_un_render_ver)
			un_r_run(20)
			shot(s, "1-entry")
			for g_un.phase == .Small do un_r_run(1)
			for k in 0 ..< 6 {
				un_r_run(k == 0 ? 2 : 3)
				shot(s, fmt.tprintf("2-grow%d", k))
			}
			un_r_run(60)
			shot(s, "3-open")
			un_r_mouse(.Mouse_Move, g_un.restart_r)
			un_r_run(10)
			shot(s, "4-hover")
			un_r_mouse(.Mouse_Down, g_un.restart_r)
			un_r_run(10)
			shot(s, "5-pressed")
			_ = un_r_frame({Event{kind = .Mouse_Up, x = 5, y = 5}}) // taken back
			un_r_run(10)
			un_r_mouse(.Mouse_Down, g_un.later_r)
			_ = un_r_frame({Event{kind = .Mouse_Up, x = g_app.mouse_x, y = g_app.mouse_y}})
			un_r_run(4)
			shot(s, "6-shrink0")
			un_r_run(5)
			shot(s, "6-shrink1")
			un_r_run(60)
			_ = un_r_frame({Event{kind = .Mouse_Move, x = s.w * 0.5, y = s.h * 0.4}})
			un_r_run(10)
			shot(s, "7-later")
			un_enter(&g_un, .Open, g_un_clock)
			un_r_run(60)
			un_act(&g_un, .Restart, g_un_clock)
			un_r_run(16)
			shot(s, "8-restarting")
			un_enter(&g_un, .Failed, g_un_clock)
			un_r_run(60)
			shot(s, "9-failed")
			un_r_reset("")
			un_r_run(20)
			g_un.back_due = true
			g_un.face, g_un.prev = .Back, .Back
			g_un.grow, g_un.vis, g_un.mix, g_un.bar = spring_init(1), spring_init(1), spring_init(1), spring_init(1)
			un_r_run(1)
			shot(s, "a-back0")
			g_un.back_due = false
			g_un.back_alive = true
			un_enter(&g_un, .Back, g_un_clock)
			un_r_run(60)
			shot(s, "b-back")
		}

		// Every frame in and out, where the text takes two lines and where it takes three.
		for si in ([]int{2, 6, 7}) {
			s := scenes[si]
			g_app.dark_mode, g_app.theme_preset, g_app.sidebar_side, g_app.locale = s.dark, s.preset, s.side, s.loc
			g_app.sidebar_open, g_app.sidebar_width = true, s.sb_w
			g_app.sidebar_open_sp, g_app.sidebar_side_sp = spring_init(1), spring_init(s.side == .Right ? 1 : 0)
			g_un_force_reduce = false
			un_r.w, un_r.h = s.w, s.h
			un_r_reset("3.1.0")
			for g_un.phase != .Open do un_r_run(1)
			for k in 0 ..< 20 {
				un_r_run(1)
				un_r_png(fmt.tprintf("steps-%s-in%02d", s.name, k))
			}
			un_r_run(60)
			un_act(&g_un, .Later, g_un_clock)
			for k in 0 ..< 20 {
				un_r_run(1)
				un_r_png(fmt.tprintf("steps-%s-out%02d", s.name, k))
			}
		}

		// Places it must get right, sidebar hidden: a web view's and a terminal's pane, a split, the
		// sidebar peeking over the pane, and a window too narrow for the line.
		{
			s := scenes[4]
			g_app.dark_mode, g_app.theme_preset, g_app.sidebar_side, g_app.locale = true, .Neutral, .Right, .EN
			g_app.sidebar_open_sp, g_app.sidebar_side_sp = spring_init(0), spring_init(1)
			g_app.sidebar_open, g_app.sidebar_width = false, 244
			g_un_force_reduce = false
			un_r.w, un_r.h = s.w, s.h
			un_r_reset("")
			un_r_run(20)
			un_r_reset("4.0.0")
			un_r_run(90)
			g_app.sidebar_peeking = true
			g_app.peek_sp = spring_init(1)
			_ = un_r_frame({Event{kind = .Mouse_Move, x = un_r.w - 60, y = 300}})
			un_r_run(40)
			un_r_png("places-peek")
			g_app.sidebar_peeking = false
			g_app.peek_sp = spring_init(0)
			_ = un_r_frame({Event{kind = .Mouse_Move, x = 500, y = 300}})
			un_r.w, un_r.h = 640, 480
			un_r_run(60)
			un_r_png("places-hidden-narrow")
			un_r.w, un_r.h = s.w, s.h
			_ = split_open_draft(&g_app, .Row)
			un_r_run(60)
			un_r_png("places-split-draft")
			_ = split_close_focused_draft(&g_app)
			g_app.active_agent = 0
			un_r_run(5)
			_ = split_put(&g_app, 4, g_app.active_agent, .Right, true)
			un_r.w = 1800
			un_r_run(60)
			un_r_png("places-split")
			un_r.w = s.w
			for &sp in g_app.splits do sp = {}
			g_app.active_agent = -1
			un_r_run(60)
			un_r_png("places-home")
			g_app.active_agent = 0
			un_r_run(10)
		}

		// The film: right-hand sidebar, the whole sequence.
		s := scenes[2]
		g_app.dark_mode, g_app.theme_preset, g_app.sidebar_side, g_app.sidebar_open, g_app.sidebar_width, g_app.locale = s.dark, s.preset, s.side, true, 244, .EN
		g_app.sidebar_open_sp, g_app.sidebar_side_sp = spring_init(1), spring_init(1)
		g_un_force_reduce = false
		un_r.w, un_r.h = s.w, s.h
		un_r_reset("")
		un_r_run(40)
		un_r.on = true
		un_r_run(20)
		g_un_render_ver = "3.0.0"
		un_r_run(150)
		un_r_mouse(.Mouse_Move, g_un.later_r)
		un_r_run(20)
		un_r_mouse(.Mouse_Down, g_un.later_r)
		un_r_run(5)
		_ = un_r_frame({Event{kind = .Mouse_Up, x = g_app.mouse_x, y = g_app.mouse_y}})
		un_r_run(60)
		un_r_mouse(.Mouse_Move, g_un.closed_r)
		un_r_run(20)
		un_r_mouse(.Mouse_Down, g_un.closed_r)
		_ = un_r_frame({Event{kind = .Mouse_Up, x = g_app.mouse_x, y = g_app.mouse_y}})
		un_r_run(70)
		un_r_mouse(.Mouse_Move, g_un.restart_r)
		un_r_run(20)
		un_r_mouse(.Mouse_Down, g_un.restart_r)
		un_r_run(5)
		_ = un_r_frame({Event{kind = .Mouse_Up, x = g_app.mouse_x, y = g_app.mouse_y}})
		un_r_run(45)
		un_r_reset("")
		g_un.back_due = true
		g_un.face, g_un.prev = .Back, .Back
		g_un.grow, g_un.vis, g_un.mix = spring_init(1), spring_init(1), spring_init(1)
		un_r_run(15)
		g_un.back_due = false
		g_un.back_alive = true
		un_enter(&g_un, .Back, g_un_clock)
		un_r_run(150)
		un_enter(&g_un, .None, g_un_clock)
		un_r_run(60)
		un_r.on = false

		// At rest, on the real clock: frames drawn and wakes asked for in four seconds.
		for &a in g_app.agents do a.turn = .Idle
		for st in ([]Un_Phase{.None, .Small, .Open}) {
			un_r_reset(st == .None ? "" : "5.0.0")
			g_un.reduce = false
			if st != .None do for g_un.phase != .Open do un_r_run(1)
			if st == .Small do un_act(&g_un, .Later, g_un_clock)
			un_r_run(90)
			g_un.since = 0
			g_un_clock = -1
			g_app.clock_started = false
			if st == .Open do g_un.since = g_app.elapsed_sec
			r := idle_probe_run(un_r_live_frame, 8, 4)
			idle_probe_print(fmt.tprintf("at rest, %v (now %v)", st, g_un.phase), r)
			g_un_clock = 1000
		}
		return 0
	}
}
