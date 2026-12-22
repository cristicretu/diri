package diri

import "core:math"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// Composer Smooth Caret
//
// VS Code-inspired snappy smooth caret for the chat composer:
//   1. Smooth caret glide (X & Y): fast 1st-order exponential ease-out
//      (tau = 11 ms, >53% on frame 1 @ 120 Hz, ~50 ms settle) in content-local
//      coordinates so typing feels instant with zero ease-in hesitation while
//      still gliding smoothly across characters, arrows, clicks, and line wraps.
//      Window resize, sidebar motion, box growth, and wheel scroll never
//      introduce caret lag.
//   2. Typed letters ease in: a letter is readable on the frame it is typed (45%
//      ink) and solid 60 ms later, before the next key of a fast typist (~100 ms),
//      so the text never trails the hands. IME text, draft switches and anything
//      over COMPOSER_TYPE_MAX_BYTES (a paste) appear at once.
//   3. Smooth caret blink: 1.06 s rhythm matching CARET_ON_SEC + CARET_OFF_SEC
//      with 180 ms cosine exhale/inhale ramps, 0 Hz during flat holds (waking
//      only when a ramp starts), solid 100% while typing/moving, and settling
//      steady at CARET_BLINK_STOP_SEC (0 Hz idle). Mac only: see COMPOSER_BLINK_FADES.
//   4. Smooth caret-follow scroll: when typing/arrowing scrolls a >8-line
//      draft, visual scroll eases out quickly (tau = 16 ms) while trackpad/wheel
//      scroll stays 1:1 instant.
//
// Reduce Motion snaps caret position, scroll and typed letters, and falls back to the
// standard caret blink clock.
// ═════════════════════════════════════════════════════════════════════════════

COMPOSER_CARET_GLIDE_TAU  :: f32(0.011) // 11 ms ease-out time constant (>53% on frame 1 @ 120 Hz, ~50 ms settle)
COMPOSER_CARET_SETTLE_EPS :: f32(0.08)  // snap threshold (pt) for clean 0 Hz settle
COMPOSER_SCROLL_GLIDE_TAU :: f32(0.016) // 16 ms ease-out time constant for caret-follow scroll
COMPOSER_SCROLL_SETTLE    :: f32(0.15)  // snap threshold (pt) for visual scroll

COMPOSER_TYPE_FADE_DUR  :: f32(0.060) // 60 ms cubic ease-out
COMPOSER_TYPE_ALPHA_MIN :: f32(0.45)  // ink on the first frame
COMPOSER_TYPE_MAX_BYTES :: 8          // one key, an emoji, or two keys in one frame
COMPOSER_TYPE_REVEALS   :: 8          // letters easing in at once

// Smooth blink cycle (1.06 s total = CARET_ON_SEC + CARET_OFF_SEC).
COMPOSER_BLINK_HOLD_ON  :: f64(0.44)
COMPOSER_BLINK_FADE_DUR :: f64(0.18)
COMPOSER_BLINK_HOLD_OFF :: f64(0.26)
COMPOSER_BLINK_PERIOD   :: COMPOSER_BLINK_HOLD_ON + COMPOSER_BLINK_FADE_DUR + COMPOSER_BLINK_HOLD_OFF + COMPOSER_BLINK_FADE_DUR

Typed_Reveal :: struct {
	start, end: int, // byte range in the drawn text
	age:        f32, // seconds since typed
}

Composer_Smooth :: struct {
	dt:                 f32,
	any_anim:           bool,
	seen_caret:         bool,
	seen_text:          bool,

	// Context tracking: switches between threads, drafts, or split panes snap cleanly.
	ctx_key:            i64,
	text_live:          bool,
	prev_len:           int,
	prev_cursor:        int,
	prev_marked:        bool,

	// Typed letters still easing in, oldest first.
	reveals:            [COMPOSER_TYPE_REVEALS]Typed_Reveal,
	reveal_count:       int,

	// Smooth caret position in content-local coordinates relative to (r.x, r.y - shown_scroll_y).
	caret_live:         bool,
	cur_x:              f32,
	cur_y:              f32,
	target_x:           f32,
	target_y:           f32,

	// Smooth blink wake dedup (mirrors Caret_Blink.wake_at).
	pending_wake:       f64,
	blink_wake_at:      f64,
	blink_wakes:        int,

	// Visual scroll offset for caret-triggered vertical jumps (> 8 lines).
	scroll_live:        bool,
	scroll_y:           f32,
	prev_scroll_target: f32,
}

g_cs: Composer_Smooth

// Tests opt in explicitly (matching stream_soft_mask.odin and home_send.odin) so
// unrelated pixel/layout tests remain deterministic.
g_composer_smooth_tested:       bool
g_composer_smooth_off:          bool
g_composer_smooth_reduce_fixed: bool
g_composer_smooth_reduce:       bool

composer_smooth_enabled :: proc() -> bool {
	when ODIN_TEST { return g_composer_smooth_tested && !g_composer_smooth_off }
	return !g_composer_smooth_off
}

composer_smooth_reduce_motion :: proc() -> bool {
	if g_composer_smooth_reduce_fixed do return g_composer_smooth_reduce
	when ODIN_TEST { return false }
	return diri_os_reduce_motion()
}

composer_smooth_reset :: proc() {
	g_cs = {}
}

composer_smooth_ctx_key :: proc(app: ^App_State) -> i64 {
	return i64(app.active_agent + 16) * 4096 + i64(split_active_index(app) + 8) * 64 + i64(app.home_drafts.cur1)
}

// Called once per frame at the top of app_frame.
composer_smooth_frame_begin :: proc(dt: f32) {
	g_cs.dt = clamp(dt, 0.0005, 0.05)
	g_cs.any_anim = false
	g_cs.seen_caret = false
	g_cs.seen_text = false
	g_cs.pending_wake = 0
}

// Pure smooth blink curve: solid on hold -> 180 ms cosine exhale -> off hold -> 180 ms cosine inhale.
// Settles steady at alpha = 1.0 once CARET_BLINK_STOP_SEC has elapsed (0 Hz idle).
composer_caret_blink_alpha :: proc(reset_at, now: f64) -> (alpha: f32, animating: bool, next_wake: f64) {
	t := max(0.0, now - reset_at) + CARET_EARLY_SEC
	if t >= CARET_BLINK_STOP_SEC {
		return 1.0, false, 0
	}
	cycles := math.floor(t / COMPOSER_BLINK_PERIOD)
	base := reset_at + cycles * COMPOSER_BLINK_PERIOD
	p := t - cycles * COMPOSER_BLINK_PERIOD

	t_fade_out_end :: COMPOSER_BLINK_HOLD_ON + COMPOSER_BLINK_FADE_DUR
	t_fade_in_start :: t_fade_out_end + COMPOSER_BLINK_HOLD_OFF

	if p < COMPOSER_BLINK_HOLD_ON {
		return 1.0, false, base + COMPOSER_BLINK_HOLD_ON
	}
	if p < t_fade_out_end {
		u := clamp((p - COMPOSER_BLINK_HOLD_ON) / COMPOSER_BLINK_FADE_DUR, 0.0, 1.0)
		return f32(0.5 * (1.0 + math.cos(math.PI * u))), true, 0
	}
	if p < t_fade_in_start {
		return 0.0, false, base + t_fade_in_start
	}
	u := clamp((p - t_fade_in_start) / COMPOSER_BLINK_FADE_DUR, 0.0, 1.0)
	return f32(0.5 * (1.0 - math.cos(math.PI * u))), true, 0
}

// Off a Mac the caret still glides, but blinks on and off. Each step of a fade is a redraw of the
// whole window there: the fades alone made a working agent cost three times the processor on a
// Linux machine drawing without a graphics card (scripts/platform/linux_shots.sh).
COMPOSER_BLINK_FADES :: ODIN_OS == .Darwin

// The ordinary blink (caret_blink.odin) in the shape of composer_caret_blink_alpha: two frames a period.
composer_caret_blink_step :: proc(reset_at, now: f64) -> (alpha: f32, animating: bool, next_wake: f64) {
	if now - reset_at + CARET_EARLY_SEC >= CARET_BLINK_STOP_SEC do return 1.0, false, 0
	visible, next := caret_phase(reset_at, now)
	return visible ? 1.0 : 0.0, false, next
}

// Synchronizes composer text context and detects bulk clears or thread/pane switches.
// Returns `snap_caret = true` when the caret should snap rather than glide.
composer_smooth_sync_text :: proc(field: ^Text_Field, full: string, caret_pos: int, has_marked, focused: bool) -> (snap_caret: bool) {
	if field != &g_app.composer_field || g_caret_hidden || !composer_smooth_enabled() {
		return false
	}
	g_cs.seen_text = true
	full_len := len(full)
	prev_len, prev_cursor, prev_marked := g_cs.prev_len, g_cs.prev_cursor, g_cs.prev_marked
	g_cs.prev_len, g_cs.prev_cursor, g_cs.prev_marked = full_len, caret_pos, has_marked
	ctx_key := composer_smooth_ctx_key(&g_app)

	if !g_cs.text_live || ctx_key != g_cs.ctx_key {
		g_cs.ctx_key = ctx_key
		g_cs.text_live = true
		g_cs.caret_live = false
		g_cs.scroll_live = false
		g_cs.reveal_count = 0
		return true
	}

	if !focused || has_marked || prev_marked || composer_smooth_reduce_motion() {
		g_cs.reveal_count = 0
	} else {
		composer_reveals_step(full, prev_len, prev_cursor, caret_pos)
	}

	// Clearing a multi-character draft (or submitting a prompt) snaps the caret cleanly to (0, 0),
	// whereas backspacing the final single character smoothly glides back to 0.
	if full_len == 0 && (prev_len > 4 || home_send_playing()) {
		return true
	}
	return false
}

// Ages the letters easing in, moves them with an edit, and adds what was just typed.
@(private = "file")
composer_reveals_step :: proc(full: string, prev_len, prev_cursor, caret_pos: int) {
	delta := len(full) - prev_len
	typed := delta > 0 && delta <= COMPOSER_TYPE_MAX_BYTES && caret_pos == prev_cursor + delta
	deleted := delta < 0 && (caret_pos == prev_cursor + delta || caret_pos == prev_cursor) // backspace, forward delete
	if delta != 0 && !typed && !deleted { // paste, undo, replacement
		g_cs.reveal_count = 0
		return
	}
	n := 0
	for rev in g_cs.reveals[:g_cs.reveal_count] {
		rev := rev
		rev.age += g_cs.dt
		if rev.age >= COMPOSER_TYPE_FADE_DUR do continue
		if typed && rev.start >= prev_cursor || deleted && rev.start >= caret_pos - delta {
			rev.start += delta
			rev.end += delta
		} else if deleted && rev.end > caret_pos {
			continue // deleted while easing in
		}
		g_cs.reveals[n] = rev
		n += 1
	}
	if typed && len(strings.trim_space(full[prev_cursor:caret_pos])) > 0 && !inline_has_tok(full[prev_cursor:caret_pos]) {
		if n == COMPOSER_TYPE_REVEALS {
			copy(g_cs.reveals[:n - 1], g_cs.reveals[1:n])
			n -= 1
		}
		g_cs.reveals[n] = {start = prev_cursor, end = caret_pos}
		n += 1
	}
	g_cs.reveal_count = n
	if n > 0 do g_cs.any_anim = true
}

composer_reveal_alpha :: proc(age: f32) -> f32 {
	inv := 1.0 - clamp(age / COMPOSER_TYPE_FADE_DUR, 0.0, 1.0)
	return 1.0 - (1.0 - COMPOSER_TYPE_ALPHA_MIN) * inv * inv * inv
}

// Fades the glyphs of letters still easing in on the line full[ls:le], drawn as dl.quads[q0:dl.count].
// Works on the drawn quads so shaping, kerning and mentions are the same as at rest.
composer_smooth_line_reveals :: proc(dl: ^Draw_List, q0: i32, field: ^Text_Field, full: string, ls, le: int, x, pt: f32) {
	if field != &g_app.composer_field || g_caret_hidden || !composer_smooth_enabled() do return
	for rev in g_cs.reveals[:g_cs.reveal_count] {
		s0, s1 := max(rev.start, ls), min(rev.end, le)
		if s1 <= s0 do continue
		x0 := x + (s0 > ls ? composer_line_x_at(field, full, ls, s0, pt) : 0.0)
		x1 := x + composer_line_x_at(field, full, ls, s1, pt)
		alpha := composer_reveal_alpha(rev.age)
		for &q in dl.quads[q0:dl.count] {
			is_glyph := (q.kind > 0.5 && q.kind < 1.5) || (q.kind > 2.5 && q.kind < 3.5) // text, color emoji
			mid := q.x + q.w * 0.5
			if is_glyph && mid >= x0 && mid < x1 do q.a *= alpha
		}
	}
}

// Returns the visual vertical scroll offset for the composer: eases out quickly on
// caret-triggered viewport jumps (> 8 lines), while keeping trackpad/wheel scroll 1:1.
composer_smooth_scroll_y :: proc(field: ^Text_Field, max_scroll: f32, caret_moved: bool) -> f32 {
	target := field.scroll_y
	if field != &g_app.composer_field || g_caret_hidden || !composer_smooth_enabled() || composer_smooth_reduce_motion() {
		return target
	}
	if max_scroll <= 0.0 {
		g_cs.scroll_y = 0.0
		g_cs.prev_scroll_target = 0.0
		g_cs.scroll_live = true
		return 0.0
	}
	// Wheel scroll changes field.scroll_y while caret_moved == false: snap immediately so trackpad stays 1:1.
	wheel_changed := !caret_moved && abs(target - g_cs.prev_scroll_target) > 0.01
	if !g_cs.scroll_live || wheel_changed {
		g_cs.scroll_y = target
		g_cs.prev_scroll_target = target
		g_cs.scroll_live = true
		return target
	}
	g_cs.prev_scroll_target = target
	k := ease_k(g_cs.dt, COMPOSER_SCROLL_GLIDE_TAU)
	g_cs.scroll_y += (target - g_cs.scroll_y) * k
	if abs(target - g_cs.scroll_y) <= COMPOSER_SCROLL_SETTLE {
		g_cs.scroll_y = target
	} else {
		g_cs.any_anim = true
	}
	return clamp(g_cs.scroll_y, 0.0, max_scroll)
}

// Draws the composer caret smoothly (fast exponential ease-out X/Y + smooth cosine blink),
// or falls back to classic caret_visible for non-composer fields and Reduce Motion.
composer_smooth_draw_caret :: proc(
	dl: ^Draw_List,
	field: ^Text_Field,
	r: Rect,
	shown_scroll_y: f32,
	target_local_x, target_local_y, caret_h: f32,
	caret_col: Color,
	out_ime_rect: ^[4]f32,
	snap_caret: bool,
) {
	logical_x := clamp(r.x + target_local_x, r.x - CQ_CARET_OUT, r.x + max(0.0, r.w - 1.5))
	logical_y := r.y - shown_scroll_y + target_local_y
	if out_ime_rect != nil {
		out_ime_rect^ = {logical_x, logical_y, 2, caret_h}
	}

	if field != &g_app.composer_field || !composer_smooth_enabled() || composer_smooth_reduce_motion() {
		if caret_visible(logical_x, logical_y, 1.5, caret_h) {
			draw_rect(dl, Rect{logical_x, logical_y, 1.5, caret_h}, caret_col, 0.75)
		}
		return
	}

	if g_caret_hidden {
		return
	}
	g_cs.seen_caret = true

	if !g_caret.window_key {
		g_cs.cur_x = target_local_x
		g_cs.cur_y = target_local_y
		g_cs.target_x = target_local_x
		g_cs.target_y = target_local_y
		g_cs.caret_live = true
		return
	}

	gliding := false
	if !g_cs.caret_live || snap_caret {
		g_cs.cur_x = target_local_x
		g_cs.cur_y = target_local_y
		g_cs.target_x = target_local_x
		g_cs.target_y = target_local_y
		g_cs.caret_live = true
		caret_reset(&g_caret)
	} else {
		if abs(target_local_x - g_cs.target_x) > 0.05 || abs(target_local_y - g_cs.target_y) > 0.05 {
			caret_reset(&g_caret)
			g_cs.target_x = target_local_x
			g_cs.target_y = target_local_y
		}
		k := ease_k(g_cs.dt, COMPOSER_CARET_GLIDE_TAU)
		g_cs.cur_x += (target_local_x - g_cs.cur_x) * k
		g_cs.cur_y += (target_local_y - g_cs.cur_y) * k
		if abs(target_local_x - g_cs.cur_x) <= COMPOSER_CARET_SETTLE_EPS {
			g_cs.cur_x = target_local_x
		} else {
			gliding = true
		}
		if abs(target_local_y - g_cs.cur_y) <= COMPOSER_CARET_SETTLE_EPS {
			g_cs.cur_y = target_local_y
		} else {
			gliding = true
		}
		if gliding {
			g_cs.any_anim = true
		}
	}

	blink_a, blink_anim, next_wake := composer_caret_blink_alpha(g_caret.reset_at, g_caret.now)
	when !COMPOSER_BLINK_FADES {
		blink_a, blink_anim, next_wake = composer_caret_blink_step(g_caret.reset_at, g_caret.now)
	}
	if gliding {
		blink_a = 1.0
	} else if blink_anim {
		g_cs.any_anim = true
	} else if next_wake > 0 {
		g_cs.pending_wake = next_wake
	}

	if blink_a > 0.005 {
		draw_x := clamp(r.x + g_cs.cur_x, r.x - CQ_CARET_OUT, r.x + max(0.0, r.w - 1.5))
		draw_y := r.y - shown_scroll_y + g_cs.cur_y
		col := caret_col
		col[3] *= blink_a
		draw_rect(dl, Rect{draw_x, draw_y, 1.5, caret_h}, col, 0.75)
	}
}

// Called at the end of app_frame. Schedules a single wake for the next smooth blink
// ramp when holding steady, resets transient state if the composer was not drawn,
// and returns true while 120 Hz frames are needed (gliding, a letter easing in, or blink ramp).
composer_smooth_frame_end_in :: proc(now: f64, real_now: f64 = 0) -> (wants_120hz: bool, wake_delay_sec: f64, request_wake: bool) {
	if !g_cs.seen_caret {
		g_cs.caret_live = false
		g_cs.blink_wake_at = 0
	}
	if !g_cs.seen_text {
		g_cs.text_live = false
		g_cs.scroll_live = false
		g_cs.reveal_count = 0
	}
	if g_cs.any_anim {
		g_cs.blink_wake_at = 0
		return true, -1, false
	}
	if g_cs.pending_wake > 0 {
		wake_delay_sec = max(0.001, g_cs.pending_wake - now)
		if g_cs.blink_wake_at != g_cs.pending_wake || real_now >= g_cs.pending_wake {
			g_cs.blink_wake_at = g_cs.pending_wake
			g_cs.blink_wakes += 1
			return false, wake_delay_sec, true
		}
		return false, wake_delay_sec, false
	}
	g_cs.blink_wake_at = 0
	return false, -1, false
}

composer_smooth_frame_end :: proc() -> bool {
	wants, delay, req := composer_smooth_frame_end_in(g_caret.now, diri_os_media_time())
	if req {
		diri_os_request_render_after(delay * 1000.0)
	}
	return wants
}
