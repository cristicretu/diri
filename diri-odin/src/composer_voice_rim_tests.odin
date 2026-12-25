package diri

import "core:sync"
import "core:testing"

@(private = "file")
SAID :: "check the sign-up page too, it forgets where people came from"

// A draft with `said` dictated after `typed`, as cvoice_tick leaves it.
@(private = "file")
rim_dictate :: proc(typed, said: string, level: f32) {
	g_cvoice = {read_mi = -1, sim = true, swap = 1}
	field_clear(&g_app.composer_field)
	if len(typed) > 0 do _ = field_append_text(&g_app.composer_field, typed, true)
	d := &g_cvoice.dict
	dict_begin(d, typed)
	dict_on_listening(d, g_app.elapsed_sec)
	for _ in 0 ..< DICT_WAVE_BARS do _ = dict_push_level(d, level, DICT_WAVE_STEP)
	dict_apply_transcript(d, &g_app.composer_field, said)
	for _ in 0 ..< 30 do _ = cvoice_tick(&g_app, 1.0 / 60)
}

@(private = "file")
rim_draw :: proc(dl: ^Draw_List, quads: []Quad, w: f32 = 640) {
	dl^ = {quads = raw_data(quads), cap = i32(len(quads))}
	th := theme_build(.Neutral, true, false)
	ime: [4]f32
	h := composer_desired_height(&g_app.composer_field, w, false)
	_, _, _, _ = draw_ff_input_message(dl, Rect{40, 40, w, h}, &g_app.composer_field, "", "Claude Opus 5.5", model_spec_by_id("claude-opus-5-5").logo_id, false, true, false, 1, &th, .Default, -1, -1, false, &ime, nil, nil, &g_app.voice, &g_app.composer_voice_hit)
}

@(private = "file")
rim_count :: proc(dl: ^Draw_List, kind: f32) -> (n: int) {
	for q in dl.quads[:dl.count] do if q.kind == kind do n += 1
	return
}

// The alphas of the draft's glyphs, by order: the text rows sit above the settings row.
@(private = "file")
rim_ink :: proc(dl: ^Draw_List) -> (lightest, darkest: f32) {
	lightest, darkest = 2, -1
	r := g_composer_footer.text_r
	for q in dl.quads[:dl.count] {
		if q.kind != 1 || q.y < r.y - 4 || q.y > r.y + r.h || q.x < r.x - 2 || q.x > r.x + r.w do continue
		lightest, darkest = min(lightest, q.a), max(darkest, q.a)
	}
	return
}

@(private = "file")
Rim_Saved :: struct {
	voice: Composer_Voice,
	still: bool,
}

@(private = "file")
rim_test_begin :: proc(t: ^testing.T) -> ^Rim_Saved {
	sync.mutex_lock(&g_dterm_test_mu)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "the fonts are up")
	s := new(Rim_Saved)
	s.voice = g_cvoice
	s.still = g_marks_still
	g_marks_still = false
	return s
}

@(private = "file")
rim_test_end :: proc(s: ^Rim_Saved) {
	g_cvoice = s.voice
	g_marks_still = s.still
	field_clear(&g_app.composer_field)
	free(s)
	free_all(context.temp_allocator)
	sync.mutex_unlock(&g_dterm_test_mu)
}

@(test)
test_voice_rim_level :: proc(t: ^testing.T) {
	testing.expect_value(t, voice_rim_level(0), f32(0))
	testing.expect_value(t, voice_rim_level(VOICE_LEVEL_FLOOR), f32(0)) // a quiet room is still
	testing.expect_value(t, voice_rim_level(1), f32(1))
	testing.expect_value(t, voice_rim_level(9), f32(1))
	last: f32
	for i in 0 ..= 50 {
		l := voice_rim_level(f32(i) / 50)
		testing.expect(t, l >= last, "louder never moves the edge less")
		last = l
	}
}

// The shader takes the numbers apart with this arithmetic; both ends have to agree, in an f32.
@(test)
test_voice_rim_pack :: proc(t: ^testing.T) {
	levels: [VOICE_RIM_STEPS]f32
	for &l, i in levels do l = f32((i * 11) % 32) / 31
	h := voice_rim_pack(levels)
	for l, i in levels {
		v := int(h[i / 4] + 0.5) >> uint(5 * (i % 4)) & 31
		testing.expect_value(t, v, int(l * 31 + 0.5))
	}
	full: [VOICE_RIM_STEPS]f32
	for &l in full do l = 1
	testing.expect_value(t, voice_rim_pack(full)[3], f32(1 << 20 - 1)) // exact: an f32 holds 24 bits
}

@(test)
test_voice_rim_source :: proc(t: ^testing.T) {
	box := Rect{100, 50, 640, 48}
	s := voice_rim_source(box, 22, box.x + box.w - 24)
	testing.expect(t, s > 0.25 && s < 0.5, "the bottom edge, right of the middle")
	testing.expect(t, abs(voice_rim_source(box, 22, box.x + box.w * 0.5) - 0.5) < 1e-4, "half way round is the bottom middle")
	testing.expect_value(t, voice_rim_source(box, 22, 9999), voice_rim_source(box, 22, box.x + box.w - 22)) // never past the corner
}

// The edge moves with the voice, newest first, and holds its shape while it closes.
@(test)
test_voice_rim_levels :: proc(t: ^testing.T) {
	d: ^Dictation = new(Dictation)
	defer free(d)
	r: Voice_Rim
	testing.expect(t, !voice_rim_tick(&r, d, 0.016) && r.phase == .Off, "idle asks for nothing")
	dict_begin(d, "")
	testing.expect(t, !voice_rim_tick(&r, d, 0.016), "not before the microphone is on")
	dict_on_listening(d, 0)
	_ = dict_push_level(d, 1, DICT_WAVE_STEP)
	testing.expect(t, voice_rim_tick(&r, d, 0.016), "live")
	testing.expect_value(t, r.levels[0], f32(1))
	testing.expect(t, r.show > 0 && r.show < 0.2, "comes in, not at once")
	_ = dict_push_level(d, 0, DICT_WAVE_STEP)
	_ = voice_rim_tick(&r, d, 1)
	testing.expect_value(t, r.levels[0], f32(0))
	testing.expect_value(t, r.levels[1], f32(1)) // a step further along
	testing.expect_value(t, r.show, f32(1))
	_ = dict_push_level(d, 0, DICT_WAVE_STEP * 0.5)
	_ = voice_rim_tick(&r, d, 0.016)
	testing.expect(t, abs(r.lag - 0.5) < 0.01, "moves between steps")

	voice_rim_keep(&r)
	dict_settle(d)
	held := r.levels
	last := voice_rim_closed(&r)
	frames := 0
	for voice_rim_tick(&r, d, 1.0 / 120) {
		frames += 1
		testing.expect_value(t, r.levels, held)
		testing.expect(t, voice_rim_closed(&r) >= last, "closes one way")
		last = voice_rim_closed(&r)
		if frames > 200 do break
	}
	testing.expect(t, abs(f32(frames) / 120 - VOICE_KEEP_SEC) < 0.02, "done when the words are")
	testing.expect_value(t, r, Voice_Rim{})
	testing.expect(t, !voice_rim_tick(&r, d, 0.016), "then nothing")
}

// ✓ through the button's own path: every word stays, comes to full ink, and the window goes quiet.
@(test)
test_voice_rim_keep :: proc(t: ^testing.T) {
	if !HAS_VOICE do return // no ✓ or ✕ to press
	saved := rim_test_begin(t)
	defer rim_test_end(saved)
	quads := make([]Quad, 4096, context.temp_allocator)
	dl: Draw_List
	rim_dictate("Good.", SAID, 0.9)
	rim_draw(&dl, quads)
	testing.expect_value(t, rim_count(&dl, VOICE_RIM_KIND), 2)
	lo, hi := rim_ink(&dl)
	testing.expect(t, abs(lo / hi - VOICE_DRAFT_INK) < 0.01, "what was typed is in full ink, what was said is lighter")

	hit := g_app.composer_voice_hit.done_r
	testing.expect(t, cvoice_click(&g_app, &g_app.composer_voice_hit, hit.x + 5, hit.y + 5), "✓ takes the click")
	testing.expect_value(t, field_str(&g_app.composer_field), "Good. " + SAID)
	testing.expect_value(t, g_cvoice.rim.phase, Voice_Rim_Phase.Keeping)
	_ = cvoice_tick(&g_app, 0.15)
	rim_draw(&dl, quads)
	testing.expect(t, rim_count(&dl, 25) > 0, "the front is on its way through the words")
	frames := 0
	for cvoice_tick(&g_app, 1.0 / 120) && frames < 200 do frames += 1
	testing.expect(t, frames < 60, "it ends")
	testing.expect(t, !cvoice_tick(&g_app, 1.0 / 120), "and nothing asks for another frame")
	rim_draw(&dl, quads)
	testing.expect_value(t, rim_count(&dl, VOICE_RIM_KIND), 0)
	testing.expect_value(t, rim_count(&dl, 25), 0)
	lo, hi = rim_ink(&dl)
	testing.expect(t, hi > 0 && lo == hi, "every word in the same ink")
}

// The words get no lighter on their way, on one line or on several.
@(test)
test_voice_ink_settles_in_order :: proc(t: ^testing.T) {
	saved := rim_test_begin(t)
	defer rim_test_end(saved)
	quads := make([]Quad, 8192, context.temp_allocator)
	dl: Draw_List
	for w in ([2]f32{640, 300}) {
		rim_dictate("Good.", SAID, 0.5)
		cvoice_done(&g_app)
		last, first, more := 1 << 20, -1, true
		for _ in 0 ..< 60 {
			rim_draw(&dl, quads, w)
			light := 0
			r := g_composer_footer.text_r
			for q in dl.quads[:dl.count] do if q.kind == 1 && q.a < 0.99 && q.y > r.y - 4 && q.y < r.y + r.h && q.x < r.x + r.w do light += 1
			testing.expect(t, light <= last, "fewer words are light each frame")
			last = light
			if first < 0 do first = light
			if !more do break
			more = cvoice_tick(&g_app, 1.0 / 120)
		}
		testing.expect(t, first > 30, "they start out light")
		testing.expect_value(t, last, 0)
	}
}

// ✕ gives the draft back and fades the edge; Esc takes it away in the same frame.
@(test)
test_voice_rim_cancel :: proc(t: ^testing.T) {
	if !HAS_VOICE do return // no ✓ or ✕ to press
	saved := rim_test_begin(t)
	defer rim_test_end(saved)
	quads := make([]Quad, 4096, context.temp_allocator)
	dl: Draw_List
	rim_dictate("Good.", SAID, 0.9)
	rim_draw(&dl, quads)
	hit := g_app.composer_voice_hit.cancel_r
	testing.expect(t, cvoice_click(&g_app, &g_app.composer_voice_hit, hit.x + 5, hit.y + 5), "✕ takes the click")
	testing.expect_value(t, field_str(&g_app.composer_field), "Good.")
	testing.expect(t, cvoice_tick(&g_app, 1.0 / 60), "fading")
	testing.expect_value(t, g_cvoice.rim.phase, Voice_Rim_Phase.Leaving)
	testing.expect_value(t, voice_rim_closed(&g_cvoice.rim), f32(0)) // it doesn't close on words that are gone
	rim_draw(&dl, quads)
	lo, hi := rim_ink(&dl)
	testing.expect(t, hi > 0 && lo == hi, "every word in the same ink")
	for _ in 0 ..< 30 do _ = cvoice_tick(&g_app, 1.0 / 60)
	testing.expect(t, !cvoice_tick(&g_app, 1.0 / 60), "quiet again")

	rim_dictate("Good.", SAID, 0.9)
	testing.expect(t, cvoice_escape(&g_app), "Esc")
	testing.expect_value(t, field_str(&g_app.composer_field), "Good.")
	testing.expect(t, !cvoice_tick(&g_app, 1.0 / 60), "gone at once")
	rim_draw(&dl, quads)
	testing.expect_value(t, rim_count(&dl, VOICE_RIM_KIND), 0)
}

// Changing the text by hand makes all of it yours: no word is left light, during or after.
@(test)
test_voice_ink_edited :: proc(t: ^testing.T) {
	saved := rim_test_begin(t)
	defer rim_test_end(saved)
	quads := make([]Quad, 4096, context.temp_allocator)
	dl: Draw_List
	rim_dictate("", SAID, 0.5)
	_ = field_append_text(&g_app.composer_field, "!", false)
	rim_draw(&dl, quads)
	lo, hi := rim_ink(&dl)
	testing.expect(t, hi > 0 && lo == hi, "every word in the same ink")
}

// Reduce Motion: one still line whatever the level, and fades that end.
@(test)
test_voice_rim_reduce_motion :: proc(t: ^testing.T) {
	saved := rim_test_begin(t)
	defer rim_test_end(saved)
	g_marks_still = true
	quads := make([]Quad, 4096, context.temp_allocator)
	dl: Draw_List
	line: [2]Quad
	for level, i in ([2]f32{0, 1}) {
		rim_dictate("Good.", SAID, level)
		rim_draw(&dl, quads)
		testing.expect_value(t, rim_count(&dl, VOICE_RIM_KIND), 1)
		for q in dl.quads[:dl.count] do if q.kind == VOICE_RIM_KIND do line[i] = q
	}
	testing.expect_value(t, line[0].border_width, f32(0))
	line[0].v0, line[0].v1, line[1].v0, line[1].v1 = 0, 0, 0, 0
	testing.expect_value(t, line[0], line[1])

	cvoice_done(&g_app)
	last := VOICE_DRAFT_INK - 0.01
	for cvoice_tick(&g_app, 1.0 / 60) {
		if g_cvoice.rim.phase != .Keeping do break
		rim_draw(&dl, quads)
		testing.expect_value(t, rim_count(&dl, 25), 0) // no front
		lo, hi := rim_ink(&dl)
		testing.expect(t, lo / hi >= last, "all the words together")
		last = lo / hi
	}
	for _ in 0 ..< 5 do _ = cvoice_tick(&g_app, 1.0 / 60)
	testing.expect(t, !cvoice_tick(&g_app, 1.0 / 60), "quiet again")
}

// The pill's time and bars stay as they were while it fades out.
@(test)
test_voice_pill_holds_time :: proc(t: ^testing.T) {
	if !HAS_VOICE do return // no ✓ or ✕ to press
	saved := rim_test_begin(t)
	defer rim_test_end(saved)
	quads := make([]Quad, 4096, context.temp_allocator)
	dl: Draw_List
	rim_dictate("", SAID, 0.8)
	g_cvoice.dict.started_at = g_app.elapsed_sec - 7
	rim_draw(&dl, quads)
	cvoice_done(&g_app)
	rim_draw(&dl, quads)
	testing.expect(t, abs(g_cvoice.dict.shown_secs - 7) < 0.01, "0:07, not 0:00")
	testing.expect_value(t, g_cvoice.dict.wave[DICT_WAVE_BARS - 1], f32(0.8))
}

// The box draws the same quads as ever when nobody is dictating.
@(test)
test_voice_rim_idle_draws_nothing :: proc(t: ^testing.T) {
	saved := rim_test_begin(t)
	defer rim_test_end(saved)
	g_cvoice = {read_mi = -1, sim = true}
	_ = field_append_text(&g_app.composer_field, SAID, true)
	quads := make([]Quad, 4096, context.temp_allocator)
	dl: Draw_List
	rim_draw(&dl, quads)
	testing.expect_value(t, rim_count(&dl, VOICE_RIM_KIND), 0)
	lo, hi := rim_ink(&dl)
	testing.expect(t, hi > 0 && lo == hi, "every word in the same ink")
	testing.expect(t, !cvoice_tick(&g_app, 1.0 / 60), "no frames asked for")
}
