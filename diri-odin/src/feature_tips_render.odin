package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-feature-tips OUT [1x]`:
// Renders feature tips headlessly through real app_frame and Draw_List:
//   app-dark-pinch.png          1280×800 dark, left sidebar, Pinch-to-Canvas tip above the sidebar's footer
//   app-light-pinch.png         1280×800 light, left sidebar, Pinch-to-Canvas tip above the sidebar's footer
//   app-dark-right-sidebar.png  1280×800 dark, right sidebar
//   app-dark-hover.png          1280×800 dark, pointer hovering the card
//   gallery-dark.png            all 10 tips (dark)
//   gallery-light.png           all 10 tips (light)
//   app-dark-tag.png            the @ tip after a first answer
//   seq/<tip>-NN.png            48 frames of each ribbon tip
//   pinch-strip-dark.png        6 keyframes across one Pinch-to-Canvas cycle (dark)
//   seq/pinch-NN.png            48 frames of the Pinch-to-Canvas card (for a GIF)

@(private = "file")
Ftr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
ftr: Ftr

@(private = "file")
ftr_frame :: proc(events: []Event, dt: f32) {
	dark: bool
	ime: [4]f32
	g_ftips_clock += f64(dt)
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), ftr.w, ftr.h, dt, ftr.quads, ftr.cap, &ftr.qc, &ftr.bg, &dark, &ime)
}

@(private = "file")
ftr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", ftr.out, name)
	bg := ftr.bg
	bg[3] = 1
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), ftr.qc, ftr.w, ftr.h, &bg[0]) {
		fmt.eprintln("render-feature-tips failed:", path)
	}
}

@(private = "file")
ftr_h :: proc(id: Feature_Tip_Id, w: f32) -> f32 {return ft_height(.EN, id, w)}

@(private = "file")
ftr_gallery :: proc(dark: bool, name: string) {
	W, H :: f32(520), f32(450)
	th := theme_build(.Neutral, dark, false)
	dl := Draw_List{quads = ftr.quads, cap = ftr.cap}
	draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)

	ids := [10]Feature_Tip_Id{
		.Tag_Agent,
		.Many_Agents,
		.Events,
		.Remote,
		.Scheduled,
		.Computer_Use,
		.Pinch_Canvas,
		.Launch_Ring,
		.Sidebar_Swipe,
		.Split_Shell,
	}
	col_w := f32(236)
	row_h := f32(74)
	gap_x := f32(20)
	gap_y := f32(12)
	x0 := (W - (col_w * 2 + gap_x)) * 0.5
	y0 := (H - (row_h * 5 + gap_y * 4)) * 0.5

	for id, i in ids {
		col := i % 2
		row := i / 2
		cx := x0 + f32(col) * (col_w + gap_x)
		cy := y0 + f32(row) * (row_h + gap_y)
		saved := g_ftips
		g_ftips = Feature_Tips{
			has_active = true,
			active     = id,
			drawn_tip  = id,
			vis        = spring_init(1.0),
			anim_phase = ft_rest_phase(id),
			card_r     = Rect{cx, cy + 4, col_w, ftr_h(id, col_w)},
		}
		ft_draw_at(&dl, g_ftips.card_r, .EN, &th, false)
		g_ftips = saved
	}

	bg := th.surfaces[0]
	bg[3] = 1
	path := fmt.tprintf("%s/%s.png", ftr.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]) {
		fmt.eprintln("render-feature-tips gallery failed:", path)
	}
}

@(private = "file")
ftr_pinch_strip :: proc(dark: bool, name: string) {
	// 6 keyframes across the Pinch-to-Canvas cycle: single pane -> pinching -> 2×2 tiles -> holding -> spreading -> single
	phases := [6]f32{0.06, 0.28, 0.42, 0.56, 0.80, 0.94}
	W, H :: f32(620), f32(156)
	th := theme_build(.Neutral, dark, false)
	dl := Draw_List{quads = ftr.quads, cap = ftr.cap}
	draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)

	cw := f32(236)
	gap_x := f32(18)
	gap_y := f32(14)
	x0 := (W - (cw * 2 + gap_x)) * 0.5
	y0 := (H - (ftr_h(.Pinch_Canvas, cw) * 2 + gap_y)) * 0.5

	// Render 4 key phases (single -> pinching -> 2×2 canvas -> spreading) cleanly 2×2
	four := [4]f32{0.06, 0.30, 0.54, 0.82}
	_ = phases
	for ph, i in four {
		col := i % 2
		row := i / 2
		cx := x0 + f32(col) * (cw + gap_x)
		cy := y0 + f32(row) * (ftr_h(.Pinch_Canvas, cw) + gap_y)
		saved := g_ftips
		g_ftips = Feature_Tips{
			has_active = true,
			active     = .Pinch_Canvas,
			drawn_tip  = .Pinch_Canvas,
			vis        = spring_init(1.0),
			anim_phase = ph,
			card_r     = Rect{cx, cy, cw, ftr_h(.Pinch_Canvas, cw)},
		}
		ft_draw_at(&dl, g_ftips.card_r, .EN, &th, false)
		g_ftips = saved
	}

	bg := th.surfaces[0]
	bg[3] = 1
	path := fmt.tprintf("%s/%s.png", ftr.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]) {
		fmt.eprintln("render-feature-tips strip failed:", path)
	}
}

@(private = "file")
ftr_pinch_seq :: proc(dark: bool, id: Feature_Tip_Id = .Pinch_Canvas, name := "pinch") {
	W, H :: f32(340), f32(116)
	th := theme_build(.Neutral, dark, false)
	cw := f32(236)
	cx := (W - cw) * 0.5
	cy := (H - ftr_h(id, cw)) * 0.5
	frames :: 48
	for i in 0 ..< frames {
		dl := Draw_List{quads = ftr.quads, cap = ftr.cap}
		draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
		saved := g_ftips
		g_ftips = Feature_Tips{
			has_active = true,
			active     = id,
			drawn_tip  = id,
			vis        = spring_init(1.0),
			anim_phase = f32(i) / f32(frames),
			card_r     = Rect{cx, cy, cw, ftr_h(id, cw)},
		}
		ft_draw_at(&dl, g_ftips.card_r, .EN, &th, false)
		g_ftips = saved
		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/seq/%s-%02d.png", ftr.out, name, i)
		_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0])
	}
}

feature_tips_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-feature-tips: give an absolute OUT")
		return 2
	}
	wl_mkdir_all(out)
	wl_mkdir_all(fmt.tprintf("%s/seq", out))
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
	ftr.w, ftr.h = 1280, 800
	if !diri_os_headless_init(slice.contains(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-feature-tips: Metal unavailable")
		return 1
	}
	ftr.quads = diri_os_headless_quad_buf(&ftr.cap)
	ftr.out = out
	g_ftips_clock = 0
	g_ftips_unix = 1_800_000_000
	g_welcome_headless, g_wave_headless = true, true
	g_ss.fake_clock = true

	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.layout_store.restored = true
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = spring_init(1)
	g_app.sidebar_side = .Left
	g_app.sidebar_side_sp = spring_init(0)
	if g_app.agent_count > 0 do g_app.active_agent = 0

	// 1. Full app, dark, left sidebar, Pinch-to-Canvas at rest
	g_app.dark_mode = true
	g_ftips = {}
	feature_tips_show(&g_ftips, .Pinch_Canvas, g_ftips_unix, false)
	g_ftips.vis = spring_init(1)
	g_ftips.anim_playing = false
	g_ftips.anim_phase = ft_rest_phase(.Pinch_Canvas)
	for _ in 0 ..< 8 do ftr_frame(nil, 1.0 / 60.0)
	ftr_png("app-dark-pinch")

	// 2. Same window with pointer hovering the card
	hov_ev := [1]Event{{kind = .Mouse_Move, x = g_ftips.card_r.x + 80, y = g_ftips.card_r.y + 30}}
	ftr_frame(hov_ev[:], 1.0 / 60.0)
	ftr_frame(nil, 1.0 / 60.0)
	ftr_png("app-dark-hover")

	// 3. Full app, light, left sidebar
	g_app.dark_mode = false
	g_ftips.anim_playing = false
	g_ftips.anim_phase = ft_rest_phase(.Pinch_Canvas)
	away_ev := [1]Event{{kind = .Mouse_Move, x = 200, y = 400}}
	ftr_frame(away_ev[:], 1.0 / 60.0)
	ftr_frame(nil, 1.0 / 60.0)
	ftr_png("app-light-pinch")

	// 4. Full app, dark, right sidebar
	g_app.dark_mode = true
	g_app.sidebar_side = .Right
	g_app.sidebar_side_sp = spring_init(1)
	for _ in 0 ..< 8 do ftr_frame(nil, 1.0 / 60.0)
	ftr_png("app-dark-right-sidebar")

	// 4b. Wide window (1560×860), dark, left sidebar
	g_app.sidebar_side = .Left
	g_app.sidebar_side_sp = spring_init(0)
	ftr.w, ftr.h = 1560, 860
	for _ in 0 ..< 8 do ftr_frame(nil, 1.0 / 60.0)
	ftr_png("app-dark-wide")
	ftr.w, ftr.h = 1280, 800

	// 5. All 6 tips gallery (dark + light), Pinch keyframe strip, and animation sequence
	ftr_gallery(true, "gallery-dark")
	ftr_gallery(false, "gallery-light")
	ftr_pinch_strip(true, "pinch-strip-dark")
	ftr_pinch_seq(true)
	ftr_pinch_seq(true, .Tag_Agent, "tag")
	ftr_pinch_seq(true, .Many_Agents, "many")
	ftr_pinch_seq(true, .Events, "events")
	ftr_pinch_seq(true, .Remote, "remote")
	ftr_pinch_seq(true, .Scheduled, "scheduled")
	ftr_pinch_seq(true, .Computer_Use, "cua")

	// 6. The first answer has come in: the @ tip, in the window, dark.
	g_app.dark_mode = true
	g_ftips = {}
	feature_tips_show(&g_ftips, .Tag_Agent, g_ftips_unix, false)
	g_ftips.vis = spring_init(1)
	g_ftips.anim_playing = false
	g_ftips.anim_phase = ft_rest_phase(.Tag_Agent)
	for _ in 0 ..< 8 do ftr_frame(nil, 1.0 / 60.0)
	ftr_png("app-dark-tag")
	return 0
}
