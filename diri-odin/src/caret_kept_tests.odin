package diri

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:strings"
import "core:sync"
import "core:testing"

// The ways a focused text field could end up without a caret, each played the way the app runs:
// frames only happen on input or when the one shared redraw timer fires.

// The platform's timer (diri_os_request_render_after): one deadline for the whole app, the earliest.
@(private = "file")
Kept_Timer :: struct {
	at: f64, // 0: none
}

@(private = "file")
kept_ask :: proc(tm: ^Kept_Timer, now, delay: f64) {
	if tm.at > now && tm.at <= now + delay + 0.0005 do return
	tm.at = now + delay
}

// Something else asks for an earlier redraw while a caret is faded out. That takes the timer, so the
// caret has to ask again or it stays out until the next key.
@(test)
test_caret_returns_after_another_part_takes_the_timer :: proc(t: ^testing.T) {
	cb: Caret_Blink
	tm: Kept_Timer
	r := [4]f32{40, 10, 1.5, 18}
	now := 0.0
	shown := false
	frame :: proc(cb: ^Caret_Blink, tm: ^Kept_Timer, r: [4]f32, now: f64) -> bool {
		tm.at = 0
		caret_frame_begin_at(cb, nil, now, true)
		vis := caret_visible_in(cb, r)
		if delay, req := caret_frame_end_in(cb); req do kept_ask(tm, now, delay)
		return vis
	}
	_ = frame(&cb, &tm, r, now)
	now = tm.at
	testing.expect(t, !frame(&cb, &tm, r, now), "blinked out")
	kept_ask(&tm, now, 0.1)
	for now < 1.2 && !shown {
		if !testing.expectf(t, tm.at > now, "no redraw is coming and the caret is out, at %.2f s", now) do return
		now = tm.at
		shown = frame(&cb, &tm, r, now)
	}
	testing.expect(t, shown, "the caret comes back")
}

@(private = "file")
Kept :: struct {
	quads: [^]Quad,
	qcap:  i32,
	count: i32,
	th:    Theme,
	r:     Rect,
	now:   f64,
	tm:    Kept_Timer,
	wants: bool,
}

@(private = "file")
kept_begin :: proc(t: ^testing.T, k: ^Kept) -> bool {
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless") do return false
	k.quads = diri_os_headless_quad_buf(&k.qcap)
	k.th = theme_build(.Neutral, true, false)
	k.r = {100, 200, 420, 120}
	k.now = 1
	g_composer_smooth_tested, g_composer_smooth_off = true, false
	g_composer_smooth_reduce_fixed, g_composer_smooth_reduce = true, false
	composer_smooth_reset()
	g_caret = {}
	g_caret_hidden = false
	field_clear(&g_app.composer_field)
	return true
}

@(private = "file")
Kept_Saved :: struct {
	tested, off, reduce_fixed, reduce, hidden: bool,
	caret: Caret_Blink,
}

@(private = "file")
kept_save :: proc() -> Kept_Saved {
	return {g_composer_smooth_tested, g_composer_smooth_off, g_composer_smooth_reduce_fixed, g_composer_smooth_reduce, g_caret_hidden, g_caret}
}

@(private = "file")
kept_restore :: proc(s: Kept_Saved) {
	g_composer_smooth_tested, g_composer_smooth_off = s.tested, s.off
	g_composer_smooth_reduce_fixed, g_composer_smooth_reduce = s.reduce_fixed, s.reduce
	g_caret_hidden, g_caret = s.hidden, s.caret
	field_clear(&g_app.composer_field)
	composer_smooth_reset()
}

@(private = "file")
kept_frame :: proc(k: ^Kept, events: []Event = nil) -> (shown: bool) {
	k.tm.at = 0
	caret_frame_begin_at(&g_caret, events, k.now, true)
	composer_smooth_frame_begin(1.0 / 120.0)
	dl := Draw_List{quads = k.quads, cap = k.qcap}
	ime: [4]f32
	draw_ff_multiline_input(&dl, k.r, &g_app.composer_field, "Ask anything", true, &k.th, &ime)
	wants, delay, req := composer_smooth_frame_end_in(k.now)
	k.wants = wants
	if req do kept_ask(&k.tm, k.now, delay)
	if delay2, req2 := caret_frame_end_in(&g_caret); req2 do kept_ask(&k.tm, k.now, delay2)
	k.count = dl.count
	for q in k.quads[:dl.count] {
		if q.kind > 0.5 || math.abs(q.w - 1.5) > 0.05 || math.abs(q.h - 18.0) > 0.5 do continue
		if q.a > 0.4 && q.x >= k.r.x - 0.5 && q.x <= k.r.x + k.r.w && q.y >= k.r.y - 1 && q.y + q.h <= k.r.y + k.r.h + 1 do return true
	}
	return false
}

// Runs the app with no input for `sec`: was the caret seen in the last whole blink of it?
@(private = "file")
kept_idle :: proc(k: ^Kept, sec: f64) -> (seen: bool) {
	end := k.now + sec
	last_seen := kept_frame(k) ? k.now : -1.0
	for {
		next := k.wants ? k.now + 1.0 / 120.0 : k.tm.at
		if next <= k.now { // nothing will draw again: what is on screen stays
			return last_seen == k.now
		}
		if next > end do break
		k.now = next
		if kept_frame(k) do last_seen = k.now
	}
	return last_seen >= end - COMPOSER_BLINK_PERIOD - 0.05
}

@(private = "file")
kept_long_draft :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 60 do fmt.sbprintf(&b, "word%d and ", i)
	return strings.to_string(b)
}

@(test)
test_composer_caret_returns_after_another_part_takes_the_timer :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := kept_save()
	defer kept_restore(saved)
	k: Kept
	if !kept_begin(t, &k) do return
	_ = kept_frame(&k)
	k.now = g_caret.reset_at + 0.66 // faded out
	testing.expect(t, !kept_frame(&k), "faded out")
	kept_ask(&k.tm, k.now, 0.1)
	k.now = k.tm.at
	testing.expect(t, kept_idle(&k, 1.5), "the caret comes back")
}

// Narrowing the window wraps the draft into more lines and moves the caret's line. In view, it stays in
// view; scrolled away from, it is left alone.
@(test)
test_composer_caret_stays_in_view_when_the_draft_rewraps :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := kept_save()
	defer kept_restore(saved)
	k: Kept
	if !kept_begin(t, &k) do return
	f := &g_app.composer_field
	_ = field_append_text(f, kept_long_draft(), true)
	f.cursor, f.cursor_active, f.sel_anchor = f.len / 2, true, -1
	testing.expect(t, kept_idle(&k, 0.3), "caret in view")
	for w in ([]f32{360, 280, 200, 320, 420}) {
		k.r.w = w
		testing.expectf(t, kept_idle(&k, 0.3), "caret in view at %v wide", w)
	}
	k.r.h = 44
	testing.expect(t, kept_idle(&k, 0.3), "caret in view in a shorter box")
	k.r.h = 120
	_ = kept_idle(&k, 0.3)

	f.stick_bottom, f.scroll_y = false, 0 // the wheel
	testing.expect(t, !kept_idle(&k, 0.3), "scrolled away from")
	k.r.w = 300
	testing.expect(t, !kept_idle(&k, 0.3), "and left there when the box changes")
}

@(test)
test_composer_caret_recovers_from_a_bad_position :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := kept_save()
	defer kept_restore(saved)
	k: Kept
	if !kept_begin(t, &k) do return
	_ = kept_frame(&k)
	for bad in ([]f32{math.nan_f32(), math.inf_f32(1), math.inf_f32(-1)}) {
		g_cs.cur_x, g_cs.cur_y = bad, bad
		testing.expectf(t, kept_idle(&k, 0.3), "caret back after %v", bad)
	}
}

// Typing, deleting, moving, pasting and resizing in any order, with other redraws landing at any time:
// the caret is always seen again.
@(test)
test_composer_caret_is_never_lost :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := kept_save()
	defer kept_restore(saved)
	k: Kept
	if !kept_begin(t, &k) do return
	f := &g_app.composer_field
	gen_state := rand.create(1652)
	gen := runtime.default_random_generator(&gen_state)
	for i in 0 ..< 1500 {
		op := rand.int_max(8, gen)
		ev := [1]Event{{kind = .Key_Down}}
		input := true
		switch op {
		case 0, 1: _ = field_append_text(f, "a", true)
		case 2: _ = field_append_text(f, "\n", true)
		case 3: if f.len < 4000 do _ = field_append_text(f, "a pasted sentence that is long enough to wrap ", true)
		case 4: field_handle_event(f, Event{kind = .Key_Down, key = .Backspace})
		case 5: f.cursor, f.cursor_active, f.sel_anchor = rand.int_max(f.len + 1, gen), true, -1 // a click; the text is ASCII
		case 6: k.r.w = 160 + f32(rand.int_max(400, gen)); input = false
		case 7: if i % 40 == 7 do field_clear(f)
		}
		k.now += 1.0 / 120.0
		_ = kept_frame(&k, input ? ev[:] : nil)
		k.now += rand.float64(gen) * 1.2 // mid-blink, some other part redraws and asks for its own
		_ = kept_frame(&k)
		kept_ask(&k.tm, k.now, 0.01 + rand.float64(gen) * 0.3)
		if k.tm.at > k.now do k.now = k.tm.at
		if !testing.expectf(t, kept_idle(&k, 1.3), "step %d (op %d): no caret, %d bytes, cursor %d, box %v", i, op, f.len, field_cursor(f), k.r) do return
		free_all(context.temp_allocator)
	}
}
