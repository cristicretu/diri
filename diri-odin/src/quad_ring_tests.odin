#+build darwin
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

foreign import quad_ring_test_lib { PLATFORM_LIB }
@(private = "file", default_calling_convention = "c")
foreign quad_ring_test_lib {
	diri_os_headless_quad_ring_count :: proc() -> i32 ---
	diri_os_headless_quad_acquire    :: proc(out_quads: ^[^]Quad, out_cap: ^i32) -> i32 ---
	diri_os_headless_quad_release    :: proc(slot: i32) ---
	diri_os_headless_atlas_reset     :: proc() ---
	diri_os_headless_submit_async    :: proc(slot, quad_count: i32, logical_w, logical_h: f32, bg: ^f32) -> rawptr ---
	diri_os_headless_async_done      :: proc(handle: rawptr) -> bool ---
	diri_os_headless_async_finish    :: proc(handle: rawptr, out_bgra: [^]u8, out_cap_bytes: i32, out_w, out_h: ^i32, png_path: cstring) -> bool ---
}

@(private = "file")
QUAD_RING_W :: f32(1280)
@(private = "file")
QUAD_RING_H :: f32(800)

@(private = "file")
qr_fill_fullscreen_flash :: proc(quads: [^]Quad, qcap: i32) -> i32 {
	// Simulates the pre-canvas_place_live 1.0x pass overwriting the entire viewport with bright quads.
	n := min(qcap, i32(256))
	for i in 0 ..< n {
		y := f32(i) * (QUAD_RING_H / f32(n))
		quads[i] = Quad{
			x = 0, y = y, w = QUAD_RING_W, h = (QUAD_RING_H / f32(n)) + 1,
			r = 0.95, g = 0.95, b = 0.95, a = 1,
			kind = 0,
		}
	}
	return n
}

@(private = "file")
qr_canvas_reset :: proc() {
	canvas_close()
	canvas_spots_clear()
	g_canvas.saved = nil
}

@(private = "file")
qr_diff_pixels_region :: proc(a, b: []u8, w, h, x0: int) -> int {
	if len(a) != len(b) do return max(len(a), len(b)) / 4
	bad := 0
	for py in 0 ..< h {
		for px in x0 ..< w {
			i := (py * w + px) * 4
			if a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] || a[i + 3] != b[i + 3] {
				bad += 1
			}
		}
	}
	return bad
}

@(private = "file")
qr_count_bright_flash_pixels :: proc(buf: []u8) -> int {
	// Counts pixels matching qr_fill_fullscreen_flash (0.95 white = ~242 across B,G,R).
	n := 0
	for i := 0; i + 3 < len(buf); i += 4 {
		if buf[i] >= 230 && buf[i + 1] >= 230 && buf[i + 2] >= 230 {
			n += 1
		}
	}
	return n
}

// Reproduces the exact macOS Canvas flashing bug:
// Frame N submits a zoomed-out Canvas frame (where the live session was drawn at 1.0x and scaled
// down in-place by canvas_place_live), and BEFORE Frame N completes on the GPU, Frame N+1 starts
// writing untransformed 1.0x full-screen quads on the CPU. With a ring-buffered MTLBuffer, Frame N
// must never read Frame N+1's quads.
@(test)
test_metal_quad_ring_overlapping_canvas_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/quad-ring-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	qr_canvas_reset()
	defer qr_canvas_reset()
	g_marks_still, g_marks_still_fixed = true, true
	defer {g_marks_still, g_marks_still_fixed = false, false}

	d: Daemon
	store_state_init(&d.state)
	defer {
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		store_state_destroy(&d.state)
		state_tail_sent_destroy(&d)
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init") do return
	ring_n := diri_os_headless_quad_ring_count()
	testing.expectf(t, ring_n >= 3, "quad buffer ring should have >= 3 slots, got %d", ring_n)

	d.state.prefs.onboarding_completed = true
	for g in ([]string{"api-service", "web-app"}) {
		_ = os.make_directory_all(fmt.tprintf("%s/%s", home, g))
		append(&d.state.groups, Store_Group{name = strings.clone(g), path = fmt.aprintf("%s/%s", home, g)})
	}
	now_s := time.to_unix_seconds(time.now())
	// Active session ("ledger-audit") + a working sibling session in the same project island.
	{
		th := Store_Thread{
			id = strings.clone("qr-active"), title = strings.clone("ledger-audit"),
			cwd = fmt.aprintf("%s/api-service", home),
			model_id = strings.clone("claude-opus-5-5"), last_provider = .Claude,
			updated_at = now_s - 240, live_from = -1, steer_ok = true,
		}
		append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Summarize the invoice rounding checks.")})
		append(&th.messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Completed all 6 ledger reconciliation checks:\n\n| Service | Summary |\n|---|---|\n| Billing | Integer cents applied across all line items |\n| Invoicing | Tax subtotal matches final total within 0 cents |\n| Refunds | Partial credit memos preserve original currency |\n| Payouts | Batch settlement totals verified against bank feed |\n| Webhooks | Idempotency keys deduplicate retry bursts |\n| Reports | Monthly rollup matches daily snapshots |\n\nAll assertions passed with zero drift.")})
		append(&d.state.threads, th)
	}
	{
		th := Store_Thread{
			id = strings.clone("qr-working"), title = strings.clone("Index Rebuild"),
			cwd = fmt.aprintf("%s/api-service", home),
			model_id = strings.clone("claude-opus-5-5"), last_provider = .Claude,
			updated_at = now_s - 120, live_from = -1, running = true, steer_ok = true,
		}
		append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Run the migration verification suite.")})
		append(&th.messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Checking schema constraints and replaying test fixtures...")})
		append(&d.state.threads, th)
	}
	{
		th := Store_Thread{
			id = strings.clone("qr-other"), title = strings.clone("release-notes"),
			cwd = fmt.aprintf("%s/web-app", home),
			model_id = strings.clone("claude-opus-5-5"), last_provider = .Claude,
			updated_at = now_s - 10800, live_from = -1, steer_ok = true,
		}
		append(&th.messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Drafted changelog entries for the upcoming release.")})
		append(&d.state.threads, th)
	}

	app_init()
	g_app.ui_view.path = ""
	_ = daemon_client_apply_line(&g_app.client, daemon_build_state_event(&d, tail = &State_Tail{}))
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "qr-active"))

	// Open Canvas and position the live "hiring" tile at zoom 0.65 (right where the video flashed).
	render_canvas_slot :: proc(slot_quads: [^]Quad, qcap: i32) -> (qc: i32, bg: [4]f32) {
		ime: [4]f32
		dark: bool
		diri_os_headless_frame_tick()
		g_caret.reset_at = diri_os_media_time() - CARET_BLINK_STOP_SEC - 1
		_ = app_frame(nil, 0, QUAD_RING_W, QUAD_RING_H, 0, slot_quads, qcap, &qc, &bg, &dark, &ime)
		return qc, bg
	}

	// Warm up layout & open Canvas.
	{
		q: [^]Quad
		qcap: i32
		s := diri_os_headless_quad_acquire(&q, &qcap)
		_, _ = render_canvas_slot(q, qcap)
		diri_os_headless_quad_release(s)
		canvas_request(.Out)
		s = diri_os_headless_quad_acquire(&q, &qcap)
		_, _ = render_canvas_slot(q, qcap)
		diri_os_headless_quad_release(s)
		testing.expect(t, canvas_is_open(), "canvas opened")
		lt := canvas_tile_of(g_app.active_agent)
		testing.expect(t, lt >= 0, "live tile exists")
		tr := g_canvas.tiles[lt].r
		g_canvas.mode = nil
		g_canvas.cam = canvas_cam_centered(tr.x + tr.w * 0.5, tr.y + tr.h * 0.5, 0.65, g_canvas.fr.vp)
		// Prime glyph atlas & miniature cache once so every subsequent frame is deterministic.
		s = diri_os_headless_quad_acquire(&q, &qcap)
		_, _ = render_canvas_slot(q, qcap)
		diri_os_headless_quad_release(s)
	}

	px_bytes := int(QUAD_RING_W * 2) * int(QUAD_RING_H * 2) * 4
	golden := make([]u8, px_bytes)
	defer delete(golden)
	got := make([]u8, px_bytes)
	defer delete(got)
	png_dir := os.get_env("QUAD_RING_TEST_PNG", context.allocator)
	defer delete(png_dir)

	// Capture synchronous golden reference.
	{
		q: [^]Quad
		qcap, w, h: i32
		s := diri_os_headless_quad_acquire(&q, &qcap)
		qc, bg := render_canvas_slot(q, qcap)
		hnd := diri_os_headless_submit_async(s, qc, QUAD_RING_W, QUAD_RING_H, &bg[0])
		testing.expect(t, hnd != nil, "golden submit")
		path: cstring = len(png_dir) > 0 ? strings.clone_to_cstring(fmt.tprintf("%s/after-canvas-zoom65-golden.png", png_dir), context.temp_allocator) : nil
		ok := diri_os_headless_async_finish(hnd, raw_data(golden), i32(len(golden)), &w, &h, path)
		testing.expect(t, ok && w == i32(QUAD_RING_W * 2) && h == i32(QUAD_RING_H * 2), "golden readback")
	}

	// Overlap 18 Canvas frames with immediate back-to-back full-screen 1.0x overwrites on the next slot.
	FRAMES :: 18
	handles: [FRAMES]rawptr
	for k in 0 ..< FRAMES {
		q: [^]Quad
		qcap: i32
		s := diri_os_headless_quad_acquire(&q, &qcap)
		testing.expect(t, s >= 0 && s < ring_n, "acquired valid canvas slot")
		qc, bg := render_canvas_slot(q, qcap)
		handles[k] = diri_os_headless_submit_async(s, qc, QUAD_RING_W, QUAD_RING_H, &bg[0])
		testing.expect(t, handles[k] != nil, "async canvas submit")

		// Immediately acquire another slot while frame k is still in flight on the GPU,
		// and overwrite it with bright full-screen 1.0x quads (as pass 1 of Frame k+1 does).
		q2: [^]Quad
		qcap2: i32
		s2 := diri_os_headless_quad_acquire(&q2, &qcap2)
		// The same slot is right once the GPU is done with frame k, which a fast one sometimes is.
		testing.expectf(t, s2 >= 0 && (s2 != s || diri_os_headless_async_done(handles[k])), "overlapping frame must get a different buffer slot (got %d == %d)", s2, s)
		_ = qr_fill_fullscreen_flash(q2, qcap2)
		diri_os_headless_quad_release(s2)
	}

	golden_bright := qr_count_bright_flash_pixels(golden)
	total_bad := 0
	for k in 0 ..< FRAMES {
		w, h: i32
		path: cstring = (k == FRAMES - 1 && len(png_dir) > 0) ? strings.clone_to_cstring(fmt.tprintf("%s/after-canvas-zoom65-overlapped.png", png_dir), context.temp_allocator) : nil
		ok := diri_os_headless_async_finish(handles[k], raw_data(got), i32(len(got)), &w, &h, path)
		testing.expect(t, ok, "async finish")
		bad := qr_diff_pixels_region(golden, got, int(w), int(h), 0)
		total_bad += bad
		bright := qr_count_bright_flash_pixels(got)
		testing.expectf(t, bright <= golden_bright, "frame %d leaked bright flash pixels (%d vs golden %d)", k, bright, golden_bright)
	}
	testing.expectf(t, total_bad == 0, "overlapped Canvas frames had %d corrupted pixels from CPU/GPU buffer race", total_bad)

	if len(png_dir) > 0 {
		// Also capture an overview (zoom 0.35) shot for visual PR inspection.
		g_canvas.cam = canvas_cam_fit(g_canvas.bounds, g_canvas.fr.vp, 48, 0.45)
		q: [^]Quad
		qcap, w, h: i32
		s := diri_os_headless_quad_acquire(&q, &qcap)
		qc, bg := render_canvas_slot(q, qcap)
		hnd := diri_os_headless_submit_async(s, qc, QUAD_RING_W, QUAD_RING_H, &bg[0])
		path := strings.clone_to_cstring(fmt.tprintf("%s/after-canvas-overview.png", png_dir), context.temp_allocator)
		_ = diri_os_headless_async_finish(hnd, raw_data(got), i32(len(got)), &w, &h, path)
	}
}

// Verifies early release (drawable == nil / tickOffScreen) never leaks semaphore permits or hands
// out a slot still in flight on the GPU.
@(test)
test_metal_quad_ring_release_without_submit_does_not_leak :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init") do return
	ring_n := diri_os_headless_quad_ring_count()
	testing.expect(t, ring_n >= 3, "ring has >= 3 slots")

	// Acquire & release without submit many times past ring_n.
	for _ in 0 ..< ring_n * 6 {
		q: [^]Quad
		qcap: i32
		s := diri_os_headless_quad_acquire(&q, &qcap)
		testing.expect(t, s >= 0 && s < ring_n && q != nil && qcap > 0, "acquire ok")
		diri_os_headless_quad_release(s)
	}

	// Hold ring_n - 1 slots concurrently, then verify the remaining slot can still be acquired & released.
	held: [8]i32
	n_hold := min(int(ring_n) - 1, len(held))
	for i in 0 ..< n_hold {
		q: [^]Quad
		qcap: i32
		held[i] = diri_os_headless_quad_acquire(&q, &qcap)
		for j in 0 ..< i {
			testing.expect(t, held[i] != held[j], "concurrently held slots must be unique")
		}
	}
	for _ in 0 ..< 5 {
		q: [^]Quad
		qcap: i32
		last := diri_os_headless_quad_acquire(&q, &qcap)
		for j in 0 ..< n_hold {
			testing.expect(t, last != held[j], "last free slot must not collide with held slots")
		}
		diri_os_headless_quad_release(last)
	}
	for i in 0 ..< n_hold {
		diri_os_headless_quad_release(held[i])
	}
}

// Verifies that wiping the shared glyph atlas while a text frame is still in flight on the GPU
// drains in-flight command buffers first instead of blanking out glyphs mid-render.
@(test)
test_metal_atlas_reset_drains_in_flight_text_frame :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init") do return

	W :: f32(640)
	H :: f32(360)
	bg := [4]f32{0.08, 0.08, 0.09, 1}
	draw_text_page :: proc(quads: [^]Quad, qcap: i32) -> i32 {
		dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
		col := Color{0.94, 0.94, 0.96, 1}
		for row in 0 ..< 14 {
			_ = draw_text(&dl, "No project  api-service  ledger-audit  The quick brown fox jumps over 0123456789", 16, 28 + f32(row) * 22, 13.5, col, .Regular)
		}
		return dl.count
	}

	px_bytes := int(W * 2) * int(H * 2) * 4
	golden := make([]u8, px_bytes)
	defer delete(golden)
	got := make([]u8, px_bytes)
	defer delete(got)

	// Synchronous golden frame.
	{
		q: [^]Quad
		qcap, w, h: i32
		s := diri_os_headless_quad_acquire(&q, &qcap)
		qc := draw_text_page(q, qcap)
		testing.expect(t, qc > 100, "text page emitted glyph quads")
		hnd := diri_os_headless_submit_async(s, qc, W, H, &bg[0])
		testing.expect(t, diri_os_headless_async_finish(hnd, raw_data(golden), i32(len(golden)), &w, &h, nil), "golden finish")
	}

	// Submit text frame asynchronously, then IMMEDIATELY wipe the glyph atlas while it is in flight.
	for _ in 0 ..< 6 {
		q: [^]Quad
		qcap, w, h: i32
		s := diri_os_headless_quad_acquire(&q, &qcap)
		qc := draw_text_page(q, qcap)
		hnd := diri_os_headless_submit_async(s, qc, W, H, &bg[0])
		diri_os_headless_atlas_reset()
		testing.expect(t, diri_os_headless_async_finish(hnd, raw_data(got), i32(len(got)), &w, &h, nil), "reset race finish")
		bad := qr_diff_pixels_region(golden, got, int(w), int(h), 0)
		testing.expectf(t, bad == 0, "atlas_reset corrupted %d pixels of in-flight text frame", bad)
	}
}
