package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-soft-mask OUT [1x]`:
// Headless 2x Metal visual captures for the streaming Soft Mask PR:
//   before-dark.png / after-dark.png    close-up comparison (raw vs Soft Mask, dark)
//   before-light.png / after-light.png  close-up comparison (raw vs Soft Mask, light)
//   reduce-motion-dark.png              Reduce Motion (opacity feather only, 0pt blur)
//   app-dark.png / app-light.png        full 1280×800 app window mid-stream
//   seq-dark/f-NN.png & seq-light/f-NN.png  smooth 64-frame streaming GIF sequences

@(private = "file")
SM_SAMPLE_TEXT :: "The session cookie was expiring before the OAuth callback finished, so `verify_redirect()` fell back to the root path. Keeping the return URL in a signed short-lived state token preserves the destination across sign-in without extra round-trips."

@(private = "file")
smr_render_closeup :: proc(
	quads: [^]Quad,
	qcap: i32,
	out: string,
	name: string,
	dark: bool,
	masked: bool,
	reduce_motion: bool,
	cutoff: int,
	lag_pt: f32,
) {
	W, H :: f32(620), f32(168)
	th := theme_build(.Neutral, dark, false)
	sm := size_metrics(.Default)
	dl := Draw_List{quads = quads, cap = qcap}
	draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)

	// Subtle agent header matching the live conversation sheet.
	mspec := model_spec_by_id("claude")
	draw_agent_logo(&dl, mspec.logo_id, 30, 24, 13.0, agent_logo_tint(mspec.logo_id, &th))
	draw_text_centered_y(&dl, mspec.label, 44, Rect{44, 16, 200, 16}, 12.0, th.text_muted, .Medium)

	sample := SM_SAMPLE_TEXT
	txt := sample[:min(cutoff, len(sample))]
	g_stream_mask_off = !masked
	g_stream_mask_reduce_fixed = true
	g_stream_mask_reduce = reduce_motion
	q0 := dl.count
	_ = words_layout_or_draw_metal(&dl, txt, true, 24, 42, W - 48, sm, &th, false, "", "", -1e6, -1e6, true)
	if masked {
		_ = stream_mask_apply(&dl, q0, "sm-closeup", 0, len(txt), true, lag_pt)
	}

	bg := th.surfaces[0]
	bg[3] = 1
	path := fmt.tprintf("%s/%s.png", out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]) {
		fmt.eprintln("render-soft-mask failed:", path)
	}
}

@(private = "file")
smr_render_seq :: proc(quads: [^]Quad, qcap: i32, out: string, sub: string, dark: bool) {
	W, H :: f32(620), f32(174)
	th := theme_build(.Neutral, dark, false)
	sm := size_metrics(.Default)
	mspec := model_spec_by_id("claude")

	g_stream_mask_off = false
	g_stream_mask_reduce_fixed = true
	g_stream_mask_reduce = false
	stream_mask_reset()

	// Simulate realistic jittered LLM token bursts over 68 frames at 30 fps (2.26 s).
	dt :: f32(1.0 / 30.0)
	chunks := [?]int{
		14, 29, 44, 60, 76, 92, 108, 125, 142, 158,
		175, 192, 210, 226, len(SM_SAMPLE_TEXT),
	}
	cur_len := 0
	next_ci := 0
	frames :: 64
	for fi in 0 ..< frames {
		// Feed a new chunk every ~3 frames (~100 ms bursts) to showcase continuous 120Hz smoothing.
		if next_ci < len(chunks) && fi >= 2 + next_ci * 3 {
			cur_len = chunks[next_ci]
			next_ci += 1
		}
		is_live := next_ci < len(chunks) || fi < 50

		// Sub-step 4x at 120 Hz per 30 fps output frame for exact production cadence.
		for _ in 0 ..< 4 {
			stream_mask_frame_begin(dt / 4.0)
			dl := Draw_List{quads = quads, cap = qcap}
			draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
			draw_agent_logo(&dl, mspec.logo_id, 30, 24, 13.0, agent_logo_tint(mspec.logo_id, &th))
			draw_text_centered_y(&dl, mspec.label, 44, Rect{44, 16, 200, 16}, 12.0, th.text_muted, .Medium)
			if cur_len > 0 {
				sample := SM_SAMPLE_TEXT
				txt := sample[:min(cur_len, len(sample))]
				q0 := dl.count
				_ = words_layout_or_draw_metal(&dl, txt, is_live, 24, 42, W - 48, sm, &th, false, "", "", -1e6, -1e6, true)
				_ = stream_mask_apply(&dl, q0, "sm-seq", 0, len(txt), is_live)
			}
			_ = stream_mask_frame_end()
		}

		// Render the last sub-step's quads to PNG.
		dl := Draw_List{quads = quads, cap = qcap}
		draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
		draw_agent_logo(&dl, mspec.logo_id, 30, 24, 13.0, agent_logo_tint(mspec.logo_id, &th))
		draw_text_centered_y(&dl, mspec.label, 44, Rect{44, 16, 200, 16}, 12.0, th.text_muted, .Medium)
		if cur_len > 0 {
			sample := SM_SAMPLE_TEXT
			txt := sample[:min(cur_len, len(sample))]
			q0 := dl.count
			_ = words_layout_or_draw_metal(&dl, txt, is_live, 24, 42, W - 48, sm, &th, false, "", "", -1e6, -1e6, true)
			// Snapshot current lag without double-advancing by passing dt=0.0005.
			stream_mask_frame_begin(0.0005)
			_ = stream_mask_apply(&dl, q0, "sm-seq", 0, len(txt), is_live)
			_ = stream_mask_frame_end()
		}
		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/%s/f-%02d.png", out, sub, fi)
		_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0])
	}
}

stream_soft_mask_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-soft-mask: give an absolute OUT")
		return 2
	}
	wl_mkdir_all(out)
	wl_mkdir_all(fmt.tprintf("%s/seq-dark", out))
	wl_mkdir_all(fmt.tprintf("%s/seq-light", out))
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)

	if !diri_os_headless_init(slice.contains(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-soft-mask: Metal unavailable")
		return 1
	}
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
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

	// 1. Before / After close-ups (dark & light) + Reduce Motion dark
	cutoff := 172
	smr_render_closeup(quads, qcap, out, "before-dark", true, false, false, cutoff, 0)
	smr_render_closeup(quads, qcap, out, "after-dark", true, true, false, cutoff, 10)
	smr_render_closeup(quads, qcap, out, "before-light", false, false, false, cutoff, 0)
	smr_render_closeup(quads, qcap, out, "after-light", false, true, false, cutoff, 10)
	smr_render_closeup(quads, qcap, out, "reduce-motion-dark", true, true, true, cutoff, 10)

	// 2. Smooth 64-frame streaming sequences for dark & light GIFs
	smr_render_seq(quads, qcap, out, "seq-dark", true)
	smr_render_seq(quads, qcap, out, "seq-light", false)

	// 3. Full 1280×800 app window captures mid-stream (dark & light)
	if g_app.client.has_state && len(g_app.client.state.threads) > 0 {
		th_ptr := &g_app.client.state.threads[0]
		th_ptr.running = true
		append(&th_ptr.messages, Store_Message{
			from_user = false,
			model_id  = th_ptr.model_id,
			text      = strings.clone(SM_SAMPLE_TEXT[:168]),
		})
		sync_app_from_daemon(&g_app)
		g_stream_mask_off = false
		g_stream_mask_reduce_fixed = true
		g_stream_mask_reduce = false

		for dark in ([2]bool{true, false}) {
			g_app.dark_mode = dark
			stream_mask_reset()
			// Seed first short frame then grow so Soft Mask activates naturally in full app_frame.
			last_m := &th_ptr.messages[len(th_ptr.messages) - 1]
			last_m.text = SM_SAMPLE_TEXT[:82]
			W, H :: f32(1280), f32(800)
			qc: i32
			bg: [4]f32
			is_dark: bool
			ime: [4]f32
			for _ in 0 ..< 4 {
				diri_os_headless_frame_tick()
				_ = app_frame(nil, 0, W, H, 1.0 / 60.0, quads, qcap, &qc, &bg, &is_dark, &ime)
			}
			last_m.text = SM_SAMPLE_TEXT[:168]
			for _ in 0 ..< 6 {
				diri_os_headless_frame_tick()
				_ = app_frame(nil, 0, W, H, 1.0 / 120.0, quads, qcap, &qc, &bg, &is_dark, &ime)
			}
			bg[3] = 1
			name := dark ? "app-dark" : "app-light"
			path := fmt.tprintf("%s/%s.png", out, name)
			_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), qc, W, H, &bg[0])
		}
	}

	return 0
}
