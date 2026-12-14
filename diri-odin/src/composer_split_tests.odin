package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
LONG_DRAFT :: "Rename the queue tray rows so they match the sidebar, then check the composer still lines up with the chat column at every window width and in both themes"

@(private = "file")
draw_composer :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, running, focused: bool, live: ^Store_Thread) -> (input_r, attach_r, mode_r, send_r: Rect) {
	app := &g_app
	gem := live != nil && live.model_id == "gemini-4-neon-high"
	spec := model_spec_by_id(gem ? "gemini-4-neon-high" : "claude-opus-5-5")
	label := gem ? "Gemini 4 Neon" : "Claude Opus 5.5"
	if gem do gemini_banner_draw(dl, gemini_banner(live, r, 0, .EN), th, -1, -1, false)
	ime: [4]f32
	ph := running ? "Queue follow-up..." : (gem ? "Message..." : "Ask anything")
	input_r, attach_r, mode_r, send_r = draw_ff_input_message(dl, r, &app.composer_field, ph, label, spec.logo_id, running, focused, false, 1, th, .Default, -1e6, -1e6, false, &ime, nil, nil, &app.voice, &app.composer_voice_hit, .Queue, 0, &app.composer_followup_hit, false)
	composer_footer_draw(dl, app, mode_r, r, live, false, spec.provider, th, -1e6, -1e6, false)
	return
}

@(private = "file")
set_draft :: proc(s: string) {
	field_clear(&g_app.composer_field)
	if len(s) > 0 do _ = field_append_text(&g_app.composer_field, s, true)
}

@(test)
test_composer_split_layout :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer set_draft("")
	saved_tier := g_app.size_tier
	defer g_app.size_tier = saved_tier
	g_app.size_tier = .Default
	g_composer_footer = {}

	// Empty: one line, its box as tall as a button plus padding, the settings row under it.
	set_draft("")
	w := f32(640)
	h := composer_desired_height(&g_app.composer_field, w, false)
	testing.expect_value(t, h, f32(48) + COMPOSER_META_TOTAL)
	testing.expect_value(t, composer_desired_height(&g_app.composer_field, w, true), f32(48) + COMPOSER_META_TOTAL) // home: one line, aligned with buttons

	// Each wrapped line adds one line height, up to the cap.
	set_draft("one\ntwo")
	testing.expect_value(t, composer_desired_height(&g_app.composer_field, w, false), f32(48 + 23) + COMPOSER_META_TOTAL)
	set_draft("1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11")
	testing.expect_value(t, composer_desired_height(&g_app.composer_field, w, false), composer_box_h(COMPOSER_MAX_TEXT_H, 32) + COMPOSER_META_TOTAL)

	// Drawn: the box holds only the draft and the single action button (Send / Stop / Queue-Steer);
	// the settings row under it holds the model chip on the left and "+" + mic on the right.
	qcap: i32 = 4096
	quads := make([]Quad, qcap, context.temp_allocator)
	for running in ([2]bool{false, true}) {
		for draft in ([3]string{"", "short", LONG_DRAFT}) {
			set_draft(draft)
			dl := Draw_List{quads = raw_data(quads), cap = qcap}
			th := theme_build(.Neutral, true, false)
			for cw := f32(360); cw <= 1000; cw += 40 {
				dl.count = 0
				ch := composer_desired_height(&g_app.composer_field, cw, false)
				r := Rect{0, 0, cw, ch}
				in_r, att, mode, send := draw_composer(&dl, r, &th, running, true, nil)
				g := composer_geom(r, .Default, measure_text("Claude Opus 5.5", 12.5, .Regular))
				testing.expectf(t, in_r.x == g.box.x + COMPOSER_TEXT_PAD_L, "%v %q %.0f: text not flush to clean left inset", running, draft, cw)
				testing.expectf(t, in_r.x + in_r.w <= send.x, "%v %q %.0f: text under send", running, draft, cw)
				want_w := g.send.x - COMPOSER_TEXT_GAP - in_r.x
				testing.expectf(t, abs(in_r.w - want_w) < 0.01, "%v %q %.0f: text width shifted (%.1f vs %.1f)", running, draft, cw, in_r.w, want_w)
				testing.expectf(t, mode.y >= g.box.y + g.box.h, "%v %q %.0f: model chip inside the box", running, draft, cw)
				testing.expectf(t, mode.y + mode.h <= r.y + r.h + 0.01, "%v %q %.0f: model chip below the block", running, draft, cw)
				testing.expectf(t, att.y >= g.box.y + g.box.h, "%v %q %.0f: + inside the box", running, draft, cw)
				if mr := g_app.composer_voice_hit.mic_r; mr.w > 0 {
					testing.expectf(t, mr.y >= g.box.y + g.box.h, "%v %q %.0f: mic inside the box", running, draft, cw)
					testing.expectf(t, att.x + att.w <= mr.x, "%v %q %.0f: + over mic", running, draft, cw)
				}
				testing.expectf(t, send.y + send.h <= g.box.y + g.box.h - COMPOSER_PAD + 0.01, "%v %q %.0f: send outside the box", running, draft, cw)
				if len(draft) == 0 {
					line_cy := in_r.y + COMPOSER_LINE_H * 0.5
					testing.expectf(t, abs(line_cy - (send.y + send.h * 0.5)) < 0.01, "%v %.0f: empty prompt misaligned with send", running, cw)
				}
			}
		}
	}
}

@(test)
test_composer_height_spring :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved, saved_m := g_composer_h, g_composer_h_motion
	defer {g_composer_h = saved; g_composer_h_motion = saved_m}
	g_composer_h = {}
	g_composer_h_motion = true

	// First sight snaps; a new target is approached, not jumped to.
	testing.expect_value(t, composer_shown_h(78, 5), f32(78))
	testing.expect_value(t, composer_shown_h(101, 5), f32(78))
	testing.expect(t, composer_height_step(1.0 / 120.0), "still moving")
	mid := composer_shown_h(101, 5)
	testing.expect(t, mid > 78 && mid < 101, "between")
	for _ in 0 ..< 240 do _ = composer_height_step(1.0 / 120.0)
	testing.expect_value(t, composer_shown_h(101, 5), f32(101))
	testing.expect(t, !composer_height_step(1.0 / 120.0), "settled")

	// Switching chats snaps: that change came from navigation, not from typing.
	_ = composer_shown_h(78, 5)
	testing.expect_value(t, composer_shown_h(150, 9), f32(150))

	// Tests that don't opt in see final sizes at once.
	g_composer_h_motion = false
	testing.expect_value(t, composer_shown_h(78, 9), f32(78))
}

// PNGs: odin test ... -define:COMPOSER_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_composer_split_png
// Stills of each state in both themes, and frames of the box growing for a GIF.
COMPOSER_PNG_OUT :: #config(COMPOSER_PNG_OUT, "")

@(test)
test_composer_split_png :: proc(t: ^testing.T) {
	when COMPOSER_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer set_draft("")
	W, H :: f32(720), f32(300)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(COMPOSER_PNG_OUT)
	g_marks_still = false
	g_app.size_tier = .Default
	g_composer_footer = {}
	live := new(Store_Thread, context.temp_allocator)
	live.ctx_used_tokens = 36_000
	live.ctx_window_tokens = 200_000

	shot :: proc(t: ^testing.T, draft: string, running, dark: bool, live: ^Store_Thread, block_h: f32, path: string) {
		set_draft(draft)
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[1], 0)
		ch := block_h > 0 ? block_h : composer_desired_height(&g_app.composer_field, W - 80, false)
		_, _, _, _ = draw_composer(&dl, Rect{40, H - 18 - ch, W - 80, ch}, &th, running, true, live)
		bg := th.surfaces[1]
		bg[3] = 1
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
	}

	follow :: "Rename the queue tray rows so they match the sidebar"
	for dark in ([2]bool{true, false}) {
		theme := dark ? "dark" : "light"
		shot(t, "", true, dark, live, 0, fmt.tprintf("%s/running-empty-%s.png", COMPOSER_PNG_OUT, theme))
		shot(t, follow, true, dark, live, 0, fmt.tprintf("%s/running-draft-%s.png", COMPOSER_PNG_OUT, theme))
		shot(t, "", false, dark, live, 0, fmt.tprintf("%s/idle-empty-%s.png", COMPOSER_PNG_OUT, theme))
		shot(t, LONG_DRAFT, false, dark, live, 0, fmt.tprintf("%s/idle-long-%s.png", COMPOSER_PNG_OUT, theme))
	}

	gem := new(Store_Thread, context.temp_allocator)
	gem.gemini_retrying = true
	gem.model_id = "gemini-4-neon-high"
	append(&gem.messages, Store_Message{model_id = gem.model_id})
	defer delete(gem.messages)
	for dark in ([2]bool{true, false}) {
		theme := dark ? "dark" : "light"
		gem.running, gem.last_error = true, ""
		shot(t, "", true, dark, gem, 0, fmt.tprintf("%s/continuing-%s.png", COMPOSER_PNG_OUT, theme))
		gem.running, gem.last_error = false, "NOT_FOUND (code 404): Requested entity was not found."
		shot(t, "", false, dark, gem, 0, fmt.tprintf("%s/unavailable-%s.png", COMPOSER_PNG_OUT, theme))
	}

	// Dictating: ✓ and the level track out of the mic, ✕ over "+", the draft keeps the row.
	saved_v := g_cvoice
	defer g_cvoice = saved_v
	g_cvoice.dict.phase = .Recording
	g_cvoice.dict.started_at = g_app.elapsed_sec - 7
	for i in 0 ..< DICT_WAVE_BARS do g_cvoice.dict.wave[i] = f32((i * 7) % 10) / 10.0
	for sw, i in ([3]f32{0.35, 0.65, 1}) {
		g_cvoice.swap = sw
		for dark in ([2]bool{true, false}) {
			shot(t, "Fix the renderer tearing when the window", false, dark, live, 0, fmt.tprintf("%s/dictate-%d-%s.png", COMPOSER_PNG_OUT, i, dark ? "dark" : "light"))
		}
	}
	g_cvoice = saved_v

	// The box growing from one line to three as the draft wraps, at 60 fps.
	g_composer_h = {}
	g_composer_h_motion = true
	defer {g_composer_h = {}; g_composer_h_motion = false}
	set_draft("")
	h0 := composer_desired_height(&g_app.composer_field, W - 80, false)
	_ = composer_shown_h(h0, 1)
	set_draft(LONG_DRAFT + " please")
	h1 := composer_desired_height(&g_app.composer_field, W - 80, false)
	for i in 0 ..< 24 {
		cur := composer_shown_h(h1, 1)
		shot(t, LONG_DRAFT + " please", false, true, live, cur, fmt.tprintf("%s/grow-%03d.png", COMPOSER_PNG_OUT, i))
		_ = composer_height_step(1.0 / 60.0)
	}
}

@(test)
test_composer_single_button_stable_wrap_and_tips :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer set_draft("")
	saved_tier := g_app.size_tier
	saved_tip := g_tip
	defer {g_app.size_tier = saved_tier; g_tip = saved_tip}
	g_app.size_tier = .Default
	g_composer_footer = {}

	// One action button inside the box: draft width and wrapped line breaks are identical
	// whether idle or running, and never lose a second button's width at rest.
	set_draft(LONG_DRAFT)
	cw := f32(640)
	qcap: i32 = 4096
	quads := make([]Quad, qcap, context.temp_allocator)
	th := theme_build(.Neutral, true, false)

	dl := Draw_List{quads = raw_data(quads), cap = qcap}
	h_idle := composer_desired_height(&g_app.composer_field, cw, false)
	in_idle, _, _, send_idle := draw_composer(&dl, Rect{0, 0, cw, h_idle}, &th, false, true, nil)

	dl.count = 0
	h_run := composer_desired_height(&g_app.composer_field, cw, false)
	in_run, _, _, send_run := draw_composer(&dl, Rect{0, 0, cw, h_run}, &th, true, true, nil)

	testing.expect_value(t, h_run, h_idle)
	testing.expect_value(t, in_run.w, in_idle.w)
	testing.expect_value(t, send_run, send_idle)
	want_w := cw - COMPOSER_TEXT_PAD_L - COMPOSER_PAD - composer_btn_h(.Default) - COMPOSER_TEXT_GAP
	testing.expectf(t, abs(in_idle.w - want_w) < 0.01, "full single-button width: got %.1f want %.1f", in_idle.w, want_w)

	idle_lines := make([dynamic]Composer_Wrapped_Line, 0, 8, context.temp_allocator)
	run_lines := make([dynamic]Composer_Wrapped_Line, 0, 8, context.temp_allocator)
	composer_wrap_lines(LONG_DRAFT, composer_wrap_w(in_idle.w), COMPOSER_FONT_PT, &idle_lines)
	composer_wrap_lines(LONG_DRAFT, composer_wrap_w(in_run.w), COMPOSER_FONT_PT, &run_lines)
	testing.expect_value(t, len(run_lines), len(idle_lines))
	for i in 0 ..< min(len(idle_lines), len(run_lines)) {
		testing.expect_value(t, run_lines[i].end, idle_lines[i].end)
	}

	// Tooltip on the single button matches its active state.
	send_r := Rect{500, 100, 32, 32}
	check_tip :: proc(t: ^testing.T, draft: string, comp: Composer_Send, want_lbl, want_sc: string, send_r: Rect) {
		set_draft(draft)
		g_tip = {}
		g_tip.mx, g_tip.my = send_r.x + 16, send_r.y + 16
		tips_composer(&g_app, Rect{}, Rect{}, send_r, comp, false)
		testing.expect_value(t, g_tip.cand_lbl, want_lbl)
		testing.expect_value(t, g_tip.cand_sc, key_label(want_sc))
	}
	check_tip(t, "", Composer_Send{busy = true, stop = true, mode = .Queue}, tr(g_app.locale, .Tip_Stop), "Esc", send_r)
	check_tip(t, "follow up", Composer_Send{busy = true, stop = true, mode = .Queue}, tr(g_app.locale, .Tip_Queue), "↵", send_r)
	check_tip(t, "steer now", Composer_Send{busy = true, stop = true, mode = .Steer}, tr(g_app.locale, .Tip_Steer), "↵", send_r)
	check_tip(t, "", Composer_Send{}, tr(g_app.locale, .Tip_Send), "↵", send_r)
	check_tip(t, "hello", Composer_Send{}, tr(g_app.locale, .Tip_Send), "↵", send_r)
}
