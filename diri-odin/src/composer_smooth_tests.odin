package diri

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// ── Pure unit tests: smooth blink curve ──────────────────────────────────────

@(test)
test_composer_smooth_blink_curve_and_settle :: proc(t: ^testing.T) {
	// Immediately after input: solid 1.0, not animating, wakes at end of solid hold (0.44 s).
	a, anim, wake := composer_caret_blink_alpha(10.0, 10.0)
	testing.expect_value(t, a, f32(1.0))
	testing.expect(t, !anim)
	testing.expect(t, math.abs(wake - 10.44) < 1e-6)

	// Mid solid hold: still 1.0, same wake boundary.
	a, anim, wake = composer_caret_blink_alpha(10.0, 10.30)
	testing.expect_value(t, a, f32(1.0))
	testing.expect(t, !anim)
	testing.expect(t, math.abs(wake - 10.44) < 1e-6)

	// Mid exhale ramp (0.44 + 0.09 = 0.53 s): smooth ~0.5 alpha, animating at 120 Hz.
	a, anim, wake = composer_caret_blink_alpha(10.0, 10.53)
	testing.expect(t, anim, "exhale ramp requests 120 Hz frames")
	testing.expect(t, a > 0.40 && a < 0.60, "midpoint of cosine exhale is ~0.5")
	testing.expect_value(t, wake, f64(0))

	// Off hold (0.70 s): alpha 0.0, not animating, wakes at start of inhale (0.88 s).
	a, anim, wake = composer_caret_blink_alpha(10.0, 10.70)
	testing.expect_value(t, a, f32(0.0))
	testing.expect(t, !anim)
	testing.expect(t, math.abs(wake - 10.88) < 1e-6)

	// Mid inhale ramp (0.88 + 0.09 = 0.97 s): smooth ~0.5 alpha, animating.
	a, anim, wake = composer_caret_blink_alpha(10.0, 10.97)
	testing.expect(t, anim, "inhale ramp requests 120 Hz frames")
	testing.expect(t, a > 0.40 && a < 0.60, "midpoint of cosine inhale is ~0.5")

	// Next cycle solid hold (1.10 s): back to 1.0, wakes at 1.06 + 0.44 = 1.50 s.
	a, anim, wake = composer_caret_blink_alpha(10.0, 11.10)
	testing.expect_value(t, a, f32(1.0))
	testing.expect(t, !anim)
	testing.expect(t, math.abs(wake - 11.50) < 1e-6)

	// After CARET_BLINK_STOP_SEC (10.6 s): steady 1.0 forever, no anim, no wake (0 Hz idle).
	a, anim, wake = composer_caret_blink_alpha(10.0, 10.0 + CARET_BLINK_STOP_SEC)
	testing.expect_value(t, a, f32(1.0))
	testing.expect(t, !anim)
	testing.expect_value(t, wake, f64(0))

	a, anim, wake = composer_caret_blink_alpha(10.0, 100.0)
	testing.expect_value(t, a, f32(1.0))
	testing.expect(t, !anim)
	testing.expect_value(t, wake, f64(0))
}

// ── End-to-end headless Metal composer tests ─────────────────────────────────

@(private = "file")
cs_find_caret_quad :: proc(quads: []Quad, r: Rect) -> (q: Quad, ok: bool) {
	for i := len(quads) - 1; i >= 0; i -= 1 {
		c := quads[i]
		if c.kind < 0.5 && math.abs(c.w - 1.5) < 0.05 && math.abs(c.h - 18.0) < 0.5 &&
		   c.x >= r.x - 1 && c.x <= r.x + r.w + 1 && c.y >= r.y - 4 && c.y <= r.y + r.h + 4 {
			return c, true
		}
	}
	return {}, false
}

@(private = "file")
cs_first_glyph_alpha :: proc(quads: []Quad) -> f32 {
	for q in quads do if q.kind > 0.5 && q.kind < 1.5 do return q.a
	return -1
}

@(private = "file")
cs_draw_composer_frame :: proc(
	quads: [^]Quad,
	qcap: i32,
	r: Rect,
	th: ^Theme,
	dt: f32,
	now: f64,
	focused := true,
	window_key := true,
	events: []Event = nil,
) -> (dl_count: i32, wants_120hz: bool, wake_delay: f64, req_wake: bool, ime: [4]f32) {
	caret_frame_begin_at(&g_caret, events, now, window_key)
	composer_smooth_frame_begin(dt)
	dl := Draw_List{quads = quads, cap = qcap}
	draw_ff_multiline_input(&dl, r, &g_app.composer_field, "Ask anything", focused, th, &ime)
	wants_120hz, wake_delay, req_wake = composer_smooth_frame_end_in(now)
	return dl.count, wants_120hz, wake_delay, req_wake, ime
}

// Off a Mac the composer's caret blinks like every other caret: two frames a period, never animating.
@(test)
test_composer_caret_blink_step_never_animates :: proc(t: ^testing.T) {
	frames := 0
	now := 10.0
	for now - 10.0 + CARET_EARLY_SEC < CARET_BLINK_STOP_SEC {
		a, anim, wake := composer_caret_blink_step(10.0, now)
		testing.expect(t, !anim && (a == 0 || a == 1))
		if !testing.expect(t, wake > now, "each frame waits for the next toggle") do return
		now = wake
		frames += 1
	}
	testing.expect_value(t, frames, 20)
	a, anim, wake := composer_caret_blink_step(10.0, now)
	testing.expect(t, a == 1 && !anim && wake == 0, "settled: steady, no wake")
}

@(test)
test_composer_smooth_caret_glide_typing_and_reduce_motion :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)

	prev_tested := g_composer_smooth_tested
	prev_off := g_composer_smooth_off
	prev_rf := g_composer_smooth_reduce_fixed
	prev_r := g_composer_smooth_reduce
	prev_caret := g_caret
	prev_agent := g_app.active_agent
	defer {
		g_composer_smooth_tested = prev_tested
		g_composer_smooth_off = prev_off
		g_composer_smooth_reduce_fixed = prev_rf
		g_composer_smooth_reduce = prev_r
		g_caret = prev_caret
		g_app.active_agent = prev_agent
		field_clear(&g_app.composer_field)
		composer_smooth_reset()
	}

	g_composer_smooth_tested = true
	g_composer_smooth_off = false
	g_composer_smooth_reduce_fixed = true
	g_composer_smooth_reduce = false
	composer_smooth_reset()
	g_caret = {}
	g_app.active_agent = 1
	field_clear(&g_app.composer_field)

	th := theme_build(.Neutral, true, false)
	r := Rect{100, 200, 420, 120}
	now := f64(1.0)
	dt := f32(1.0 / 120.0)

	// 1. Empty composer: caret snaps cleanly to r.x (0 -> 0, not gliding from anywhere).
	qc, wants, _, _, ime := cs_draw_composer_frame(quads, qcap, r, &th, dt, now)
	cq, ok := cs_find_caret_quad(quads[:qc], r)
	testing.expect(t, ok, "caret drawn when empty and focused")
	testing.expect(t, math.abs(cq.x - r.x) < 0.05, "empty caret starts at r.x")
	testing.expect(t, !wants, "settled empty caret does not spin at 120 Hz")

	// 2. Type first character 'H': the glyph is readable on its first frame and eases to solid,
	//    while the caret eases out quickly (>50% on frame 1 @ 120 Hz) with zero ease-in lag.
	_ = field_append_text(&g_app.composer_field, "H", true)
	now += f64(dt)
	ev_txt := [1]Event{{kind = .Text}}
	qc, wants, _, _, ime = cs_draw_composer_frame(quads, qcap, r, &th, dt, now, true, true, ev_txt[:])
	cq, ok = cs_find_caret_quad(quads[:qc], r)
	testing.expect(t, ok, "caret drawn while gliding after typing H")
	testing.expect(t, wants, "gliding caret requests 120 Hz")
	testing.expect(t, cq.x > r.x + (ime[0] - r.x) * 0.50 && cq.x < ime[0] - 0.5, "caret clears half the char on frame 1 with ease-out glide")
	testing.expect(t, math.abs(cq.a - 0.80) < 0.02, "caret stays solid full opacity while gliding")

	glyph_a := cs_first_glyph_alpha(quads[:qc])
	testing.expect(t, math.abs(glyph_a - COMPOSER_TYPE_ALPHA_MIN) < 0.01, "typed glyph is readable on its first frame")

	// Step a few 120 Hz frames: caret glides monotonically toward target and settles quickly (~50–67 ms).
	prev_x := cq.x
	for _ in 0 ..< 4 {
		now += f64(dt)
		qc, wants, _, _, ime = cs_draw_composer_frame(quads, qcap, r, &th, dt, now)
		cq, ok = cs_find_caret_quad(quads[:qc], r)
		testing.expect(t, ok)
		testing.expect(t, cq.x >= prev_x, "caret moves monotonically toward target")
		prev_x = cq.x
		a := cs_first_glyph_alpha(quads[:qc])
		testing.expect(t, a > glyph_a, "typed glyph keeps gaining ink")
		glyph_a = a
	}
	testing.expect(t, glyph_a > 0.90, "typed glyph is close to solid after 33 ms")

	// After 10 frames (~83 ms total): caret glide has fully settled -> 0 Hz!
	for _ in 0 ..< 6 {
		now += f64(dt)
		qc, wants, _, _, ime = cs_draw_composer_frame(quads, qcap, r, &th, dt, now)
	}
	cq, ok = cs_find_caret_quad(quads[:qc], r)
	testing.expect(t, ok)
	testing.expect(t, math.abs(cq.x - ime[0]) < 0.05, "caret settled to exact logical x")
	testing.expect(t, !wants, "returns to 0 Hz quickly once glide and letter settle")
	testing.expect(t, cs_first_glyph_alpha(quads[:qc]) >= 0.99, "typed glyph ends solid")

	// 3. Newline: caret glides smoothly in both X and Y to line 2.
	y_line1 := cq.y
	_ = field_append_text(&g_app.composer_field, "\n", true)
	now += f64(dt)
	qc, wants, _, _, ime = cs_draw_composer_frame(quads, qcap, r, &th, dt, now, true, true, ev_txt[:])
	cq, ok = cs_find_caret_quad(quads[:qc], r)
	testing.expect(t, ok && wants)
	testing.expect(t, cq.y > y_line1 + 1.0 && cq.y < ime[1] - 1.0, "caret glides smoothly vertically onto line 2")

	// 4. Context switch (changing active_agent): caret snaps immediately to new target with no glide.
	g_app.active_agent = 2
	field_clear(&g_app.composer_field)
	_ = field_append_text(&g_app.composer_field, "Different session draft", true)
	now += f64(dt)
	qc, wants, _, _, ime = cs_draw_composer_frame(quads, qcap, r, &th, dt, now)
	cq, ok = cs_find_caret_quad(quads[:qc], r)
	testing.expect(t, ok)
	testing.expect(t, math.abs(cq.x - ime[0]) < 0.05 && math.abs(cq.y - ime[1]) < 0.05, "context switch snaps caret immediately")
	testing.expect(t, !wants, "context switch does not animate caret from previous chat")

	// 5. Idle settle past CARET_BLINK_STOP_SEC: 0 Hz and 0 wake requests.
	now += CARET_BLINK_STOP_SEC + 1.0
	req_wake: bool
	qc, wants, _, req_wake, _ = cs_draw_composer_frame(quads, qcap, r, &th, dt, now)
	cq, ok = cs_find_caret_quad(quads[:qc], r)
	testing.expect(t, ok, "settled caret stays visible")
	testing.expect(t, math.abs(cq.a - 0.80) < 0.02, "settled caret rests at full opacity")
	testing.expect(t, !wants, "settled idle caret needs no 120 Hz")
	testing.expect(t, !req_wake, "settled idle caret schedules no timed wakes")

	// 6. Reduce Motion: caret snaps immediately on typing.
	g_composer_smooth_reduce = true
	_ = field_append_text(&g_app.composer_field, "!", true)
	now += f64(dt)
	qc, wants, _, _, ime = cs_draw_composer_frame(quads, qcap, r, &th, dt, now, true, true, ev_txt[:])
	cq, ok = cs_find_caret_quad(quads[:qc], r)
	testing.expect(t, ok)
	testing.expect(t, math.abs(cq.x - ime[0]) < 0.05, "Reduce Motion snaps caret immediately")
	testing.expect(t, !wants, "Reduce Motion requests no smooth animation")
	testing.expect_value(t, g_cs.reveal_count, 0)
}

// Which edits ease letters in, and that a letter easing in keeps its place while the text around it changes.
@(test)
test_composer_typed_letters_follow_edits :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	prev_tested, prev_off := g_composer_smooth_tested, g_composer_smooth_off
	prev_rf, prev_r, prev_hidden := g_composer_smooth_reduce_fixed, g_composer_smooth_reduce, g_caret_hidden
	defer {
		g_composer_smooth_tested, g_composer_smooth_off = prev_tested, prev_off
		g_composer_smooth_reduce_fixed, g_composer_smooth_reduce, g_caret_hidden = prev_rf, prev_r, prev_hidden
		composer_smooth_reset()
	}
	g_composer_smooth_tested, g_composer_smooth_off = true, false
	g_composer_smooth_reduce_fixed, g_composer_smooth_reduce, g_caret_hidden = true, false, false

	step :: proc(full: string, caret: int, marked := false, focused := true) {
		composer_smooth_frame_begin(1.0 / 120.0)
		_ = composer_smooth_sync_text(&g_app.composer_field, full, caret, marked, focused)
	}
	expect_reveals :: proc(t: ^testing.T, want: [][2]int, what: string, loc := #caller_location) {
		if !testing.expectf(t, g_cs.reveal_count == len(want), "%s: %d letters easing in, want %d", what, g_cs.reveal_count, len(want), loc = loc) do return
		for w, i in want {
			testing.expectf(t, g_cs.reveals[i].start == w[0] && g_cs.reveals[i].end == w[1], "%s: %v", what, g_cs.reveals[i], loc = loc)
		}
	}

	composer_smooth_reset()
	step("hello", 5)
	expect_reveals(t, {}, "a draft that was already there")
	step("helloa", 6)
	step("helloab", 7)
	expect_reveals(t, {{5, 6}, {6, 7}}, "two typed letters")
	step("helloa", 6)
	expect_reveals(t, {{5, 6}}, "backspace drops the deleted letter")
	step("helloa", 0) // caret moved to the start
	step("xhelloa", 1)
	expect_reveals(t, {{6, 7}, {0, 1}}, "typing before a letter moves it along")
	step("xelloa", 1)
	expect_reveals(t, {{5, 6}, {0, 1}}, "forward delete before a letter moves it back")
	step("x elloa", 2)
	expect_reveals(t, {{6, 7}, {0, 1}}, "a space has no ink")
	step("x pasted textelloa", 13)
	expect_reveals(t, {}, "a paste appears at once")
	step("x pasted text\u00e9elloa", 15)
	expect_reveals(t, {{13, 15}}, "one multi-byte letter")
	for _ in 0 ..< 8 do step("x pasted text\u00e9elloa", 15)
	expect_reveals(t, {}, "done after 60 ms")

	step("n", 1, marked = true)
	expect_reveals(t, {}, "IME text")
	step("\u4f60", 3)
	expect_reveals(t, {}, "committed IME text")
	step("\u4f60a", 4)
	step("\u4f60a", 4, focused = false)
	expect_reveals(t, {}, "focus left the composer")

	composer_smooth_reset()
	text := "abcdefghijkl"
	for i in 0 ..= len(text) {
		composer_smooth_frame_begin(0.001)
		_ = composer_smooth_sync_text(&g_app.composer_field, text[:i], i, false, true)
	}
	testing.expect_value(t, g_cs.reveal_count, COMPOSER_TYPE_REVEALS)
	testing.expect_value(t, g_cs.reveals[COMPOSER_TYPE_REVEALS - 1].end, len(text))
}

@(test)
test_composer_smooth_scroll_caret_vs_wheel :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)

	prev_tested := g_composer_smooth_tested
	prev_off := g_composer_smooth_off
	prev_rf := g_composer_smooth_reduce_fixed
	prev_r := g_composer_smooth_reduce
	defer {
		g_composer_smooth_tested = prev_tested
		g_composer_smooth_off = prev_off
		g_composer_smooth_reduce_fixed = prev_rf
		g_composer_smooth_reduce = prev_r
		field_clear(&g_app.composer_field)
		composer_smooth_reset()
	}

	g_composer_smooth_tested = true
	g_composer_smooth_off = false
	g_composer_smooth_reduce_fixed = true
	g_composer_smooth_reduce = false
	composer_smooth_reset()
	field_clear(&g_app.composer_field)

	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 14 do fmt.sbprintf(&b, "%sline %d text", i > 0 ? "\n" : "", i + 1)
	_ = field_append_text(&g_app.composer_field, strings.to_string(b), true)

	th := theme_build(.Neutral, true, false)
	r := Rect{100, 200, 420, 120}
	now := f64(1.0)
	dt := f32(1.0 / 120.0)

	// Initial frame snaps visual scroll to bottom.
	_, _, _, _, _ = cs_draw_composer_frame(quads, qcap, r, &th, dt, now)
	bottom := g_app.composer_field.scroll_y
	testing.expect(t, bottom > 50.0, "draft overflows composer viewport")
	testing.expect(t, math.abs(g_cs.scroll_y - bottom) < 0.2)

	// Simulated wheel scroll up: visual scroll snaps 1:1 with zero lag!
	g_app.composer_field.stick_bottom = false
	g_app.composer_field.scroll_y = bottom - 60.0
	now += f64(dt)
	_, _, _, _, _ = cs_draw_composer_frame(quads, qcap, r, &th, dt, now)
	testing.expect(t, math.abs(g_cs.scroll_y - (bottom - 60.0)) < 0.2, "wheel scroll is 1:1 instant")

	// Caret moves (typing a char at bottom): logical scroll jumps to bottom while visual scroll eases out smoothly!
	_ = field_append_text(&g_app.composer_field, "!", true)
	now += f64(dt)
	_, wants, _, _, _ := cs_draw_composer_frame(quads, qcap, r, &th, dt, now)
	testing.expect(t, wants, "caret-follow scroll animates smoothly")
	testing.expect(t, g_app.composer_field.scroll_y >= bottom - 0.5, "logical scroll_y updated immediately")
	testing.expect(t, g_cs.scroll_y > bottom - 60.0 + 1.0 && g_cs.scroll_y < bottom - 1.0, "visual scroll glides smoothly toward bottom")
}

// Optional visual verification: set DIRI_SMOOTH_CARET_SHOTS=/path/to/dir to render 2x Metal
// close-ups, full 1280x800 app frames, and 30fps (120Hz sub-stepped) motion sequences in Dark & Light.
@(test)
test_composer_smooth_visual_shots :: proc(t: ^testing.T) {
	out_env := os.get_env("DIRI_SMOOTH_CARET_SHOTS", context.temp_allocator)
	if len(out_env) == 0 do return

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	out := strings.clone(out_env)
	defer delete(out)

	_ = os.make_directory_all(out)
	_ = os.make_directory_all(fmt.tprintf("%s/seq-dark", out))
	_ = os.make_directory_all(fmt.tprintf("%s/seq-light", out))
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)

	prev_tested := g_composer_smooth_tested
	prev_off := g_composer_smooth_off
	prev_rf := g_composer_smooth_reduce_fixed
	prev_r := g_composer_smooth_reduce
	prev_chm := g_composer_h_motion
	prev_caret := g_caret
	prev_agent := g_app.active_agent
	saved_home := test_home_save()
	defer {
		test_home_restore(saved_home)
		g_composer_smooth_tested = prev_tested
		g_composer_smooth_off = prev_off
		g_composer_smooth_reduce_fixed = prev_rf
		g_composer_smooth_reduce = prev_r
		g_composer_h_motion = prev_chm
		g_caret = prev_caret
		g_app.active_agent = prev_agent
		field_clear(&g_app.composer_field)
		composer_smooth_reset()
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}

	g_composer_smooth_tested = true
	g_composer_smooth_reduce_fixed = true
	g_composer_smooth_reduce = false
	g_composer_h_motion = true

	// 1. Before / After close-ups & smooth blink mid-exhale (Dark & Light)
	for dark in ([2]bool{true, false}) {
		W, H :: f32(640), f32(150)
		th := theme_build(.Neutral, dark, false)
		bg := th.surfaces[0]; bg[3] = 1
		spec := model_spec_by_id("claude")
		comp_r := Rect{24, 34, W - 48, 86}
		dt := f32(1.0 / 120.0)
		now := f64(1.0)
		ime: [4]f32
		tag := dark ? "dark" : "light"

		// Before: smooth caret off (classic snap)
		g_composer_smooth_off = true
		composer_smooth_reset()
		g_caret = {}
		g_app.active_agent = dark ? 11 : 12
		field_clear(&g_app.composer_field)
		_ = field_append_text(&g_app.composer_field, "Refactor auth middleware for smooth typing", true)
		caret_frame_begin_at(&g_caret, nil, now, true)
		composer_smooth_frame_begin(dt)
		dl := Draw_List{quads = quads, cap = qcap}
		draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)
		_, _, _, _ = draw_ff_input_message(&dl, comp_r, &g_app.composer_field, "Ask anything", spec.label, spec.logo_id, false, true, false, 1, &th, .Default, -1e6, -1e6, false, &ime)
		_, _, _ = composer_smooth_frame_end_in(now)
		pb := fmt.tprintf("%s/before-%s.png", out, tag)
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(pb, context.temp_allocator), dl.count, W, H, &bg[0]))

		// After: smooth caret mid-glide + typing ink reveal
		g_composer_smooth_off = false
		composer_smooth_reset()
		g_caret = {}
		field_clear(&g_app.composer_field)
		_ = field_append_text(&g_app.composer_field, "Refactor auth middleware for smooth typin", true)
		for _ in 0 ..< 20 {
			now += f64(dt)
			caret_frame_begin_at(&g_caret, nil, now, true)
			composer_smooth_frame_begin(dt)
			dl = Draw_List{quads = quads, cap = qcap}
			draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)
			_, _, _, _ = draw_ff_input_message(&dl, comp_r, &g_app.composer_field, "Ask anything", spec.label, spec.logo_id, false, true, false, 1, &th, .Default, -1e6, -1e6, false, &ime)
			_, _, _ = composer_smooth_frame_end_in(now)
		}
		_ = field_append_text(&g_app.composer_field, "g", true)
		ev_txt := [1]Event{{kind = .Text}}
		now += f64(dt)
		caret_frame_begin_at(&g_caret, ev_txt[:], now, true)
		composer_smooth_frame_begin(dt)
		dl = Draw_List{quads = quads, cap = qcap}
		draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)
		_, _, _, _ = draw_ff_input_message(&dl, comp_r, &g_app.composer_field, "Ask anything", spec.label, spec.logo_id, false, true, false, 1, &th, .Default, -1e6, -1e6, false, &ime)
		_, _, _ = composer_smooth_frame_end_in(now)
		pa := fmt.tprintf("%s/after-%s.png", out, tag)
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(pa, context.temp_allocator), dl.count, W, H, &bg[0]))

		// Smooth blink mid-exhale
		for _ in 0 ..< 25 {
			now += f64(dt)
			caret_frame_begin_at(&g_caret, nil, now, true)
			composer_smooth_frame_begin(dt)
			dl = Draw_List{quads = quads, cap = qcap}
			draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)
			_, _, _, _ = draw_ff_input_message(&dl, comp_r, &g_app.composer_field, "Ask anything", spec.label, spec.logo_id, false, true, false, 1, &th, .Default, -1e6, -1e6, false, &ime)
			_, _, _ = composer_smooth_frame_end_in(now)
		}
		blink_t := g_caret.reset_at + 0.53
		caret_frame_begin_at(&g_caret, nil, blink_t, true)
		composer_smooth_frame_begin(dt)
		dl = Draw_List{quads = quads, cap = qcap}
		draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)
		_, _, _, _ = draw_ff_input_message(&dl, comp_r, &g_app.composer_field, "Ask anything", spec.label, spec.logo_id, false, true, false, 1, &th, .Default, -1e6, -1e6, false, &ime)
		_, _, _ = composer_smooth_frame_end_in(blink_t)
		pbl := fmt.tprintf("%s/blink-%s.png", out, tag)
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(pbl, context.temp_allocator), dl.count, W, H, &bg[0]))
	}

	// 2. Smooth 96-frame 30 fps (120 Hz sub-stepped) typing + line-wrap + smooth blink sequences
	sample := "Fix the retry backoff so flaky requests\nrecover cleanly."
	g_composer_smooth_off = false
	for dark in ([2]bool{true, false}) {
		W, H :: f32(640), f32(168)
		th := theme_build(.Neutral, dark, false)
		bg := th.surfaces[0]; bg[3] = 1
		spec := model_spec_by_id("claude")
		sub := dark ? "seq-dark" : "seq-light"
		fps_dt :: f32(1.0 / 30.0)
		sub_dt :: fps_dt / 4.0
		now := f64(1.0)
		ime: [4]f32

		composer_smooth_reset()
		g_composer_h = {}
		g_caret = {}
		g_app.active_agent = dark ? 21 : 22
		field_clear(&g_app.composer_field)

		typed := 0
		ev_txt := [1]Event{{kind = .Text}}
		frames :: 96
		for fi in 0 ..< frames {
			for s in 0 ..< 4 {
				// Type ~1 char every 3 substeps (~25 ms = ~40 chars/sec crisp demo pace), starting at frame 3.
				step_idx := fi * 4 + s
				typed_now := false
				if step_idx >= 12 && typed < len(sample) && (step_idx - 12) % 3 == 0 {
					_ = field_append_text(&g_app.composer_field, sample[typed:typed + 1], true)
					typed += 1
					typed_now = true
				}
				now += f64(sub_dt)
				evs: []Event = typed_now ? ev_txt[:] : nil
				caret_frame_begin_at(&g_caret, evs, now, true)
				composer_smooth_frame_begin(sub_dt)
				_ = composer_height_step(sub_dt)

				col_w := W - 48
				target_h := composer_desired_height(&g_app.composer_field, col_w, false, 0)
				shown_h := composer_shown_h(target_h, composer_h_key(false, g_app.active_agent, -1))
				comp_r := Rect{24, H - shown_h - 18, col_w, shown_h}

				dl := Draw_List{quads = quads, cap = qcap}
				draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)
				_, _, _, _ = draw_ff_input_message(&dl, comp_r, &g_app.composer_field, "Ask anything", spec.label, spec.logo_id, false, true, false, 1, &th, .Default, -1e6, -1e6, false, &ime)
				_, _, _ = composer_smooth_frame_end_in(now)

				if s == 3 {
					path := fmt.tprintf("%s/%s/f-%03d.png", out, sub, fi)
					_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0])
				}
			}
		}
	}

	// 3. Full 1280x800 app window captures mid-typing (Dark & Light)
	home := fmt.aprintf("%s/home", out)
	defer { wl_remove_tree(home); delete(home) }
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	os.set_env("HOME", home)
	wave_fixture(home)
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
	g_app.beh.focused_id = ID_COMPOSER_INPUT

	for dark in ([2]bool{true, false}) {
		g_app.dark_mode = dark
		g_composer_smooth_off = false
		composer_smooth_reset()
		g_composer_h = {}
		field_clear(&g_app.composer_field)
		_ = field_append_text(&g_app.composer_field, "Can we add retry jitter before shipping", true)
		W, H :: f32(1280), f32(800)
		qc: i32
		bg: [4]f32
		is_dark: bool
		ime: [4]f32
		for _ in 0 ..< 16 {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, W, H, 1.0 / 60.0, quads, qcap, &qc, &bg, &is_dark, &ime)
		}
		ev := Event{kind = .Text, text_len = 1}
		ev.text[0] = '?'
		diri_os_headless_frame_tick()
		_ = app_frame(&ev, 1, W, H, 1.0 / 120.0, quads, qcap, &qc, &bg, &is_dark, &ime)
		bg[3] = 1
		path := fmt.tprintf("%s/app-%s.png", out, dark ? "dark" : "light")
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), qc, W, H, &bg[0]))
	}
}
