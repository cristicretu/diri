package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// `diri-odin --render-composer-blur OUT [time]`:
// Renders headless 2x Retina screenshots of a long scrolled conversation passing behind the
// floating composer (dark + light, before vs after, plus scrolled-to-bottom), or benchmarks GPU
// frame time and VRAM at 1728 x 1117 (3456 x 2234 px).

@(private = "file")
Cbr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
cbr: Cbr

@(private = "file")
cbr_frame :: proc(events: []Event, dt: f32) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), cbr.w, cbr.h, dt, cbr.quads, cbr.cap, &cbr.qc, &cbr.bg, &dark, &ime)
}

@(private = "file")
cbr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", cbr.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), cbr.qc, cbr.w, cbr.h, &cbr.bg[0]) {
		fmt.eprintln("render failed:", path)
	}
}

@(private = "file")
cbr_settle :: proc() {
	for _ in 0 ..< 20 do cbr_frame(nil, 1.0 / 60)
}

composer_blur_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-composer-blur: give an absolute OUT")
		return 2
	}
	timing := slice.contains(args, "time")
	video := slice.contains(args, "video")
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	composer_blur_fixture(home)
	cbr.w, cbr.h = timing ? 1728 : 1280, timing ? 1117 : 800
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-composer-blur: Metal unavailable")
		return 1
	}
	cbr.quads = diri_os_headless_quad_buf(&cbr.cap)
	cbr.out = out
	g_welcome_headless = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_themes.builtin_auto = false
	for i in 0 ..< g_app.agent_count {
		a := &g_app.agents[i]
		if string(a.id_buf[:a.id_len]) == "t-cblur-1" do select_agent(&g_app, i)
	}
	cbr_settle()
	if timing do return cbr_time()
	if video do return cbr_video()

	// Scroll to mid-conversation so dense markdown, inline code, bullets and a user bubble sit
	// directly behind and below the floating composer.
	g_app.chat_follow.mode = Chat_Read{}
	mid_off := max(f32(0), (g_app.chat_scroll.content_h - 600) * 0.42)
	g_app.chat_scroll.offset = mid_off

	// Dark theme: before vs after (scrolled), plus at-bottom
	g_app.dark_mode = true
	g_composer_blur_off = true
	cbr_settle()
	cbr_png("dark_before")

	g_composer_blur_off = false
	cbr_settle()
	cbr_png("dark_after")
	when ODIN_OS == .Darwin {
		fmt.printf("dark scrolled: blur regions=%d, VRAM=%.2f MB\n", g_composer_blur_count, f64(diri_os_composer_blur_bytes()) / 1048576)
	}

	// Light theme: before vs after (scrolled)
	g_app.dark_mode = false
	g_composer_blur_off = true
	cbr_settle()
	cbr_png("light_before")

	g_composer_blur_off = false
	cbr_settle()
	cbr_png("light_after")

	// Scroll to where the syntax-highlighted code block & user bubble sit right behind the composer!
	code_off := max(f32(0), (g_app.chat_scroll.content_h - 600) * 0.14)
	g_app.chat_scroll.offset = code_off
	g_app.dark_mode = true
	cbr_settle()
	cbr_png("dark_code")
	g_app.dark_mode = false
	cbr_settle()
	cbr_png("light_code")

	// Scrolled to the very bottom: last message clears composer, blur skips cleanly (0 regions).
	g_app.chat_follow.mode = Chat_End{}
	for _ in 0 ..< 80 do cbr_frame(nil, 1.0 / 60)
	cbr_png("light_bottom")
	when ODIN_OS == .Darwin {
		fmt.printf("at bottom (after idle release): blur regions=%d, VRAM=%d bytes\n", g_composer_blur_count, diri_os_composer_blur_bytes())
	}
	return 0
}

@(private = "file")
cbr_video :: proc() -> int {
	// Smoothly scroll through the conversation (code block -> user bubble -> list -> bottom)
	// in both dark and light themes so the progressive blur & frosted glass read clearly in motion.
	g_composer_blur_off = false
	g_app.chat_follow.mode = Chat_Read{}
	max_off := max(f32(0), g_app.chat_scroll.content_h - 600)
	y0 := max_off * 0.06
	y1 := max_off * 0.68
	modes := [2]struct {
		dark: bool,
		dir:  string,
	}{{true, "scroll_dark"}, {false, "scroll_light"}}
	frames := 64
	for m in modes {
		wl_mkdir_all(fmt.tprintf("%s/%s", cbr.out, m.dir))
		g_app.dark_mode = m.dark
		g_app.chat_scroll.offset = y0
		cbr_settle()
		for i in 0 ..< frames {
			// Smooth cosine ping-pong so the GIF loops seamlessly without a jump.
			phase := f32(i) / f32(frames)
			s := 0.5 - 0.5 * math.cos(phase * 2.0 * math.PI)
			g_app.chat_scroll.offset = y0 + (y1 - y0) * s
			cbr_frame(nil, 1.0 / 30)
			cbr_png(fmt.tprintf("%s/f-%04d", m.dir, i))
		}
	}
	return 0
}

@(private = "file")
cbr_time :: proc() -> int {
	median :: proc(v: ^[dynamic]f64) -> f64 {
		slice.sort(v[:])
		return v[len(v) / 2]
	}
	p95 :: proc(v: ^[dynamic]f64) -> f64 {
		slice.sort(v[:])
		return v[min(len(v) - 1, int(math.ceil(f64(len(v)) * 0.95)))]
	}
	sample :: proc(into: ^[dynamic]f64) {
		append(into, diri_os_headless_frame_gpu_ms(cbr.qc, cbr.w, cbr.h, &cbr.bg))
		time.sleep(6 * time.Millisecond)
	}
	g_app.dark_mode = true
	g_app.chat_follow.mode = Chat_Read{}
	mid_off := max(f32(0), (g_app.chat_scroll.content_h - 800) * 0.42)
	g_app.chat_scroll.offset = mid_off

	before_ms, after_ms, bottom_ms: [dynamic]f64

	g_composer_blur_off = true
	for _ in 0 ..< 15 do cbr_frame(nil, 1.0 / 120)
	for _ in 0 ..< 90 {
		cbr_frame(nil, 1.0 / 120)
		sample(&before_ms)
	}
	fmt.printf("window %.0f x %.0f (2x = %.0f x %.0f)\n", cbr.w, cbr.h, cbr.w * 2, cbr.h * 2)
	fmt.printf("memory before       %.1f MB\n", diri_os_footprint_mb())

	g_composer_blur_off = false
	for _ in 0 ..< 15 do cbr_frame(nil, 1.0 / 120)
	for _ in 0 ..< 90 {
		cbr_frame(nil, 1.0 / 120)
		sample(&after_ms)
	}
	when ODIN_OS == .Darwin {
		fmt.printf("memory blurred      %.1f MB (blur VRAM %.2f MB, regions %d)\n", diri_os_footprint_mb(), f64(diri_os_composer_blur_bytes()) / 1048576, g_composer_blur_count)
	}

	g_app.chat_follow.mode = Chat_End{}
	for _ in 0 ..< 70 do cbr_frame(nil, 1.0 / 120)
	for _ in 0 ..< 90 {
		cbr_frame(nil, 1.0 / 120)
		sample(&bottom_ms)
	}
	when ODIN_OS == .Darwin {
		fmt.printf("memory at bottom    %.1f MB (blur VRAM %d bytes, regions %d)\n", diri_os_footprint_mb(), diri_os_composer_blur_bytes(), g_composer_blur_count)
	}
	fmt.printf("before (solid)      %3d frames, GPU median %.2f  p95 %.2f ms\n", len(before_ms), median(&before_ms), p95(&before_ms))
	fmt.printf("after (blurred)     %3d frames, GPU median %.2f  p95 %.2f ms\n", len(after_ms), median(&after_ms), p95(&after_ms))
	fmt.printf("at bottom (skipped) %3d frames, GPU median %.2f  p95 %.2f ms\n", len(bottom_ms), median(&bottom_ms), p95(&bottom_ms))
	return 0
}

@(private = "file")
composer_blur_fixture :: proc(home: string) {
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if os.exists(path) do return
	wave_fixture(home)
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	if !store_state_load(path, &st) do return
	now := now_unix_ms() / 1000
	t := Store_Thread{
		id         = strings.clone("t-cblur-1"),
		kind       = strings.clone("chat"),
		group_idx  = 1,
		title      = strings.clone("Latency budget for triage pipeline"),
		cwd        = fmt.aprintf("%s/code/website", home),
		updated_at = now - 30,
		live_from  = -1,
	}
	turns := []struct {
		user: bool,
		text: string,
	}{
		{true, "Walk me through the biggest latency wins left in the triage and dedupe pipeline before we roll this out."},
		{false, "Here are the highest-leverage reductions across the pipeline:\n\n1. **Warm connection pool** (`http_client.pool`)\n   - Reusing TLS sessions shaves ~140 ms off every webhook callback.\n   - Keep idle sockets alive for 90 s with a 4-connection cap per host.\n\n2. **Direct API / Lightweight Path for 0-Tool Calls** (`triage`, `dedupe`)\n   - Right now `triage` and `dedupe` spawn `sudo -> node -> agent-runner -> claude -p` and take 2 turns (`StructuredOutput` tool round-trip = `3-5s`). With `--bare --tools \"\"` or a direct API call on Haiku/Sonnet, they run in `~0.5-1s`.\n\n3. **Fast-path JSON schema validation**\n   - Validate the returned payload in memory before touching SQLite so malformed responses retry in < 10 ms.\n\n```odin\nfor item in batch {\n    if cached, ok := dedupe_cache_get(item.hash); ok {\n        emit_cached(cached)\n        continue\n    }\n    enqueue_fast_path(item)\n}\n```"},
		{true, "What about streaming partial results back to the UI so the user sees progress right away?"},
		{false, "Streaming helps perceived latency immediately:\n\n4. **Progressive token flush** (`16 ms` coalescing)\n   - Flush chunks on vsync boundaries instead of waiting for full turn completion.\n   - Render status transitions in place without re-measuring unchanged blocks above the fold.\n\n5. **Strip-only GPU work for overlays**\n   - Avoid full-screen 4K offscreen targets; render only the bottom dock band at half linear resolution and release scratch textures when idle.\n\n6. **Anthropic Fast Mode** (`~2.5x` decode tok/s, identical weights)\n   - Cuts tail latency on long structured outputs from 14 s down to ~5.5 s without changing accuracy.\n\n7. **Speculative pre-warming of workspace metadata**\n   - Hydrate git branch and worktree status asynchronously while the prompt is still being typed."},
		{true, "Looks solid. Let's start with the lightweight 0-tool path and measure p95 before changing anything else."},
		{false, "Agreed — I'll wire the direct path behind a single toggle, run the 100-request replay benchmark, and report median and p95 latency before and after."},
	}
	for turn, i in turns {
		at := now - 900 + i64(i) * 110
		append(&t.messages, Store_Message{from_user = turn.user, text = strings.clone(turn.text), started_at = at, worked_secs = turn.user ? 0 : 24})
	}
	append(&st.threads, t)
	_ = store_state_save_atomic(path, &st)
}
