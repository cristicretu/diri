package diri

import "core:math"

// ═════════════════════════════════════════════════════════════════════════════
// Composer Smooth Caret & Smooth Typing
//
// VS Code-inspired fluid caret & typing feel for the chat composer:
//   1. Smooth caret glide (X & Y): critically-damped 80 ms exponential chase in
//      content-local coordinates so typing, deleting, arrowing, clicking, and
//      line wraps glide smoothly with zero bounce, while window resize, sidebar
//      motion, box growth, and wheel scroll never introduce caret lag.
//   2. Smooth caret blink: 1.06 s rhythm matching CARET_ON_SEC + CARET_OFF_SEC
//      with 180 ms cosine exhale/inhale ramps, 0 Hz during flat holds (waking
//      only when a ramp starts), solid 100% while typing/moving, and settling
//      steady at CARET_BLINK_STOP_SEC (0 Hz idle). Mac only: see COMPOSER_BLINK_FADES.
//   3. Smooth typing ink reveal: newly typed characters (1–8 byte inserts at
//      the caret) ease in from 18% -> 100% alpha over 95 ms cubic ease-out on
//      their emitted glyph quads — preserving full CoreText kerning, shaping,
//      emoji, and @mention pills with zero perceived input lag.
//   4. Smooth caret-follow scroll: when typing/arrowing scrolls a >8-line
//      draft, visual scroll glides over 110 ms while trackpad/wheel scroll
//      stays 1:1 instant.
//
// Reduce Motion snaps caret position, scroll, and typed glyphs, and falls back
// to the standard caret blink clock.
// ═════════════════════════════════════════════════════════════════════════════

COMPOSER_CARET_GLIDE_DUR  :: f32(0.080) // 80 ms critically-damped glide
COMPOSER_CARET_SETTLE_EPS :: f32(0.08)  // snap threshold (pt) for clean 0 Hz settle
COMPOSER_SCROLL_GLIDE_DUR :: f32(0.110) // 110 ms smooth caret-follow scroll
COMPOSER_SCROLL_SETTLE    :: f32(0.15)  // snap threshold (pt) for visual scroll
COMPOSER_TYPE_FADE_DUR    :: f32(0.095) // 95 ms cubic ease-out glyph reveal
COMPOSER_TYPE_ALPHA_MIN   :: f32(0.24)  // frame-0 alpha (zero perceived input lag)
COMPOSER_TYPE_MAX_BYTES   :: 8          // single keypress, UTF-8 / emoji, or 2-key burst
COMPOSER_TYPE_REVEAL_CAP  :: 24         // concurrent in-flight typed spans

// Smooth blink cycle (1.06 s total = CARET_ON_SEC + CARET_OFF_SEC).
COMPOSER_BLINK_HOLD_ON  :: f64(0.44)
COMPOSER_BLINK_FADE_DUR :: f64(0.18)
COMPOSER_BLINK_HOLD_OFF :: f64(0.26)
COMPOSER_BLINK_PERIOD   :: COMPOSER_BLINK_HOLD_ON + COMPOSER_BLINK_FADE_DUR + COMPOSER_BLINK_HOLD_OFF + COMPOSER_BLINK_FADE_DUR

Typed_Reveal :: struct {
	start: int, // byte offset in `full`
	end:   int,
	age:   f32, // seconds since typed (0 .. COMPOSER_TYPE_FADE_DUR)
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
	prev_marked_len:    int,

	// Smooth caret position in content-local coordinates relative to (r.x, r.y - shown_scroll_y).
	caret_live:         bool,
	cx:                 Spring,
	cy:                 Spring,
	target_x:           f32,
	target_y:           f32,

	// Smooth blink wake dedup (mirrors Caret_Blink.wake_at).
	pending_wake:       f64,
	blink_wake_at:      f64,
	blink_wakes:        int,

	// Visual scroll spring for caret-triggered vertical jumps (> 8 lines).
	scroll_live:        bool,
	scroll_sp:          Spring,
	prev_scroll_target: f32,

	// In-flight typed glyph reveal spans.
	reveals:            [COMPOSER_TYPE_REVEAL_CAP]Typed_Reveal,
	reveal_count:       int,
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

@(private = "file")
cs_is_ascii_ws :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		b := s[i]
		if b != ' ' && b != '\t' && b != '\n' && b != '\r' do return false
	}
	return true
}

@(private = "file")
cs_push_reveal :: proc(start, end: int) {
	if end <= start do return
	if g_cs.reveal_count >= COMPOSER_TYPE_REVEAL_CAP {
		// Drop the oldest entry (index 0) to keep recent keystrokes smooth.
		copy(g_cs.reveals[:COMPOSER_TYPE_REVEAL_CAP - 1], g_cs.reveals[1:COMPOSER_TYPE_REVEAL_CAP])
		g_cs.reveal_count = COMPOSER_TYPE_REVEAL_CAP - 1
	}
	g_cs.reveals[g_cs.reveal_count] = Typed_Reveal{start = start, end = end, age = 0}
	g_cs.reveal_count += 1
}

// Synchronizes composer text state for typing reveal and detects bulk clear/context switches.
// Returns `snap_caret = true` when the caret should snap rather than glide (context switch or big clear).
composer_smooth_sync_text :: proc(field: ^Text_Field, full: string, caret_pos, marked_len: int, focused: bool) -> (snap_caret: bool) {
	if field != &g_app.composer_field || g_caret_hidden || !composer_smooth_enabled() {
		return false
	}
	g_cs.seen_text = true
	reduce := composer_smooth_reduce_motion()
	ctx_key := composer_smooth_ctx_key(&g_app)

	// Age existing glyph reveals and compact expired ones.
	if g_cs.reveal_count > 0 {
		if reduce {
			g_cs.reveal_count = 0
		} else {
			w := 0
			for i in 0 ..< g_cs.reveal_count {
				rev := g_cs.reveals[i]
				rev.age += g_cs.dt
				if rev.age < COMPOSER_TYPE_FADE_DUR {
					g_cs.reveals[w] = rev
					w += 1
				}
			}
			g_cs.reveal_count = w
		}
	}

	if !g_cs.text_live || ctx_key != g_cs.ctx_key {
		g_cs.ctx_key = ctx_key
		g_cs.text_live = true
		g_cs.caret_live = false
		g_cs.scroll_live = false
		g_cs.reveal_count = 0
		g_cs.prev_len = len(full)
		g_cs.prev_cursor = caret_pos
		g_cs.prev_marked_len = marked_len
		return true
	}

	prev_len := g_cs.prev_len
	prev_cur := g_cs.prev_cursor
	prev_marked := g_cs.prev_marked_len

	g_cs.prev_len = len(full)
	g_cs.prev_cursor = caret_pos
	g_cs.prev_marked_len = marked_len

	// Clearing a multi-character draft (or submitting a prompt) snaps the caret cleanly to (0, 0),
	// whereas backspacing the final single character smoothly glides back to 0.
	if len(full) == 0 && (prev_len > 4 || home_send_playing()) {
		g_cs.reveal_count = 0
		return true
	}

	if !focused || reduce {
		g_cs.reveal_count = 0
		return false
	}

	if marked_len > 0 || prev_marked > 0 {
		if len(full) != prev_len do g_cs.reveal_count = 0
		return false
	}

	delta := len(full) - prev_len
	if delta > 0 {
		if delta <= COMPOSER_TYPE_MAX_BYTES && caret_pos == prev_cur + delta && prev_cur >= 0 && caret_pos <= len(full) {
			ins_start := prev_cur
			ins_end := caret_pos
			// Shift any active reveals sitting at or after the insertion point.
			for i in 0 ..< g_cs.reveal_count {
				if g_cs.reveals[i].start >= ins_start {
					g_cs.reveals[i].start += delta
					g_cs.reveals[i].end += delta
				}
			}
			if !cs_is_ascii_ws(full[ins_start:ins_end]) {
				cs_push_reveal(ins_start, ins_end)
			}
		} else {
			// Bulk paste, undo, or replacement: appear crisp immediately.
			g_cs.reveal_count = 0
		}
	} else if delta < 0 {
		del_len := -delta
		del_lo := -1
		if caret_pos == prev_cur - del_len {
			del_lo = caret_pos // backspace
		} else if caret_pos == prev_cur {
			del_lo = caret_pos // forward delete
		}
		if del_lo >= 0 {
			del_hi := del_lo + del_len
			w := 0
			for i in 0 ..< g_cs.reveal_count {
				rev := g_cs.reveals[i]
				if rev.end <= del_lo {
					g_cs.reveals[w] = rev
					w += 1
				} else if rev.start >= del_hi {
					rev.start -= del_len
					rev.end -= del_len
					g_cs.reveals[w] = rev
					w += 1
				}
			}
			g_cs.reveal_count = w
		} else {
			g_cs.reveal_count = 0
		}
	}

	if g_cs.reveal_count > 0 {
		g_cs.any_anim = true
	}
	return false
}

// Smoothly eases the opacity of newly typed glyph quads emitted in dl.quads[q0:dl.count]
// for line `full[ln_start:ln_end]`, keeping CoreText kerning, shaping, and @mention pills intact.
composer_smooth_apply_line_reveals :: proc(
	dl: ^Draw_List,
	q0: i32,
	field: ^Text_Field,
	full: string,
	ln_start, ln_end: int,
	r_x, pt: f32,
) {
	if field != &g_app.composer_field || g_caret_hidden || !composer_smooth_enabled() || composer_smooth_reduce_motion() {
		return
	}
	if g_cs.reveal_count <= 0 || dl == nil || dl.count <= q0 || ln_end <= ln_start do return

	for ri in 0 ..< g_cs.reveal_count {
		rev := g_cs.reveals[ri]
		s0 := max(rev.start, ln_start)
		s1 := min(rev.end, ln_end)
		if s1 <= s0 || s1 > len(full) do continue
		if cs_is_ascii_ws(full[s0:s1]) do continue

		rx0 := r_x + (s0 > ln_start ? composer_line_x_at(field, full, ln_start, s0, pt) : 0.0)
		rx1 := r_x + composer_line_x_at(field, full, ln_start, s1, pt)
		if rx1 <= rx0 + 0.1 do continue

		u := clamp(rev.age / COMPOSER_TYPE_FADE_DUR, 0.0, 1.0)
		inv := 1.0 - u
		ease := 1.0 - inv * inv * inv
		alpha_mul := COMPOSER_TYPE_ALPHA_MIN + (1.0 - COMPOSER_TYPE_ALPHA_MIN) * ease

		for qi := q0; qi < dl.count; qi += 1 {
			q := &dl.quads[qi]
			is_glyph := (q.kind > 0.5 && q.kind < 1.5) || (q.kind > 2.5 && q.kind < 3.5)
			if !is_glyph do continue
			cx := q.x + q.w * 0.5
			if cx >= rx0 - 0.5 && cx <= rx1 + 0.5 {
				q.a *= alpha_mul
			}
		}
	}
}

// Returns the visual vertical scroll offset for the composer: glides smoothly on
// caret-triggered viewport jumps (> 8 lines), while keeping trackpad/wheel scroll 1:1.
composer_smooth_scroll_y :: proc(field: ^Text_Field, max_scroll: f32, caret_moved: bool) -> f32 {
	target := field.scroll_y
	if field != &g_app.composer_field || g_caret_hidden || !composer_smooth_enabled() || composer_smooth_reduce_motion() {
		return target
	}
	if max_scroll <= 0.0 {
		g_cs.scroll_sp = spring_init(0.0)
		g_cs.prev_scroll_target = 0.0
		g_cs.scroll_live = true
		return 0.0
	}
	// Wheel scroll changes field.scroll_y while caret_moved == false: snap immediately so trackpad stays 1:1.
	wheel_changed := !caret_moved && abs(target - g_cs.prev_scroll_target) > 0.01
	if !g_cs.scroll_live || wheel_changed {
		g_cs.scroll_sp = spring_init(target)
		g_cs.prev_scroll_target = target
		g_cs.scroll_live = true
		return target
	}
	g_cs.prev_scroll_target = target
	g_cs.scroll_sp.target = target
	_ = spring_step(&g_cs.scroll_sp, g_cs.dt, COMPOSER_SCROLL_GLIDE_DUR)
	if abs(g_cs.scroll_sp.target - g_cs.scroll_sp.value) <= COMPOSER_SCROLL_SETTLE {
		g_cs.scroll_sp.value = g_cs.scroll_sp.target
		g_cs.scroll_sp.vel = 0
	} else {
		g_cs.any_anim = true
	}
	return clamp(g_cs.scroll_sp.value, 0.0, max_scroll)
}

// Draws the composer caret smoothly (gliding X/Y + smooth cosine blink), or falls back
// to classic caret_visible for non-composer fields and Reduce Motion.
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
		g_cs.cx = spring_init(target_local_x)
		g_cs.cy = spring_init(target_local_y)
		g_cs.target_x = target_local_x
		g_cs.target_y = target_local_y
		g_cs.caret_live = true
		return
	}

	gliding := false
	if !g_cs.caret_live || snap_caret {
		g_cs.cx = spring_init(target_local_x)
		g_cs.cy = spring_init(target_local_y)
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
		g_cs.cx.target = target_local_x
		g_cs.cy.target = target_local_y
		_ = spring_step(&g_cs.cx, g_cs.dt, COMPOSER_CARET_GLIDE_DUR)
		_ = spring_step(&g_cs.cy, g_cs.dt, COMPOSER_CARET_GLIDE_DUR)
		if abs(g_cs.cx.target - g_cs.cx.value) <= COMPOSER_CARET_SETTLE_EPS {
			g_cs.cx.value = g_cs.cx.target
			g_cs.cx.vel = 0
		} else {
			gliding = true
		}
		if abs(g_cs.cy.target - g_cs.cy.value) <= COMPOSER_CARET_SETTLE_EPS {
			g_cs.cy.value = g_cs.cy.target
			g_cs.cy.vel = 0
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
		draw_x := clamp(r.x + g_cs.cx.value, r.x - CQ_CARET_OUT, r.x + max(0.0, r.w - 1.5))
		draw_y := r.y - shown_scroll_y + g_cs.cy.value
		col := caret_col
		col[3] *= blink_a
		draw_rect(dl, Rect{draw_x, draw_y, 1.5, caret_h}, col, 0.75)
	}
}

// Called at the end of app_frame. Schedules a single wake for the next smooth blink
// ramp when holding steady, resets transient state if the composer was not drawn,
// and returns true while 120 Hz frames are needed (gliding, typing reveal, or blink ramp).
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
