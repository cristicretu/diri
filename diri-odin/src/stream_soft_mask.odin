package diri

import "core:math"

// ═════════════════════════════════════════════════════════════════════════════
// Streaming Soft Mask (shader.metal / plat/quad.shader kind 25)
//
// When an agent streams a reply, packets arrive in uneven 20–60 ms bursts.
// Instead of popping chunks in flat or animating letters individually, a single
// continuous 120 Hz frontier glides smoothly along the trailing edge of the
// reply: glyphs inside the active ~95 pt feather receive a smooth cubic opacity
// ramp paired with a decoupled 13-tap optical blur (which clears well ahead of
// full opacity so words never linger in fog).
//
// Invariants:
//   - Settled glyphs stay ordinary kind 1 (100% native CoreGraphics, zero cost).
//   - Switching to an already-populated reply starts settled (never replays).
//   - Tracking lag from the tail makes it immune to top-segment scroll culling.
//   - A tail clipped below the view (scrolled up, or behind the composer) grows out of sight:
//     the frontier never moves back over visible text for it (no flashing above the composer).
//   - Reduce Motion collapses optical blur to 0 pt (gentle opacity feather only).
//   - Once every active reply settles (or pauses past SM_STALE_FLUSH_S), returns
//     false so the window drops cleanly back to 0 Hz.
// ═════════════════════════════════════════════════════════════════════════════

SM_MASK_W       :: f32(95.0)  // continuous gradient feather width (points)
SM_BLUR_PT      :: f32(2.05)  // decoupled optical blur radius at the leading edge (points)
SM_CHASE_RATE   :: f32(9.5)   // 120 Hz exponential chase rate (1/s)
SM_MIN_GLIDE    :: f32(185.0) // steady floor glide speed so the trailing feather never stalls (pt/s)
SM_STALE_FLUSH  :: f32(0.16)  // seconds of pause before flushing the tail cleanly to 100%
SM_MAX_LAG_PT   :: f32(480.0) // cap lag on huge paste bursts so the reveal stays snappy (< 0.4 s)
SM_INIT_MAX_LEN :: 140        // replies already longer than this when first seen start settled
SM_MAX_SLOTS    :: 8
SM_FRESH_W      :: f32(150.0) // behind the feather, over which new words dry from `fresh` to their own colour

@(private = "file")
SM_Line :: struct {
	y_mid:        f32,
	left_x:       f32,
	right_x:      f32,
	stream_start: f32,
	stream_end:   f32,
}

@(private = "file")
SM_Slot :: struct {
	used:          bool,
	key:           u64,
	last_seen_gen: u64,
	last_text_len: int,
	last_total_x:  f32,
	lag_pt:        f32, // distance behind total_stream_x (>0 unrevealed, <= -SM_MASK_W settled)
	stale_s:       f32,
	settled:       bool,
	tail_hidden:   bool, // the reply's end was below the clip last frame
	dry_end:       f32, // the words that had been drying when more came: how far before the end they stop,
	dry_lead:      f32, // and how far past them the frontier had got. They never turn fresh again
}

@(private = "file")
SM_State :: struct {
	slots:    [SM_MAX_SLOTS]SM_Slot,
	gen:      u64,
	dt:       f32,
	any_anim: bool,
}

@(private = "file")
g_sm: SM_State

// Tests leave it off unless they explicitly opt in (matching home_send.odin),
// keeping existing pixel and idle-probe tests deterministic.
g_stream_mask_tested: bool
// Headless visual renderer uses this to capture exact "before" (unmasked) frames.
g_stream_mask_off: bool
// Override for headless renders and unit tests.
g_stream_mask_reduce_fixed: bool
g_stream_mask_reduce: bool

stream_mask_enabled :: proc() -> bool {
	when ODIN_TEST { return g_stream_mask_tested && !g_stream_mask_off }
	return !g_stream_mask_off
}

stream_mask_reduce_motion :: proc() -> bool {
	if g_stream_mask_reduce_fixed do return g_stream_mask_reduce
	when ODIN_TEST { return false }
	return diri_os_reduce_motion()
}

stream_mask_reset :: proc() {
	g_sm = {}
}

// Called once per frame at the top of app_frame.
stream_mask_frame_begin :: proc(dt: f32) {
	g_sm.gen += 1
	g_sm.dt = clamp(dt, 0.0005, 0.05)
	g_sm.any_anim = false
}

// Called at the end of app_frame; prunes unseen slots and reports whether any
// Soft Mask frontier still needs 120 Hz frames.
stream_mask_frame_end :: proc() -> bool {
	for &s in g_sm.slots {
		if s.used && g_sm.gen > s.last_seen_gen + 2 {
			s = {}
		}
	}
	return g_sm.any_anim
}

@(private = "file")
sm_slot_key :: proc(thread_id: string, msg_idx: int) -> u64 {
	h := u64(14695981039346656037)
	for i in 0 ..< len(thread_id) {
		h = (h ~ u64(thread_id[i])) * 1099511628211
	}
	h = (h ~ u64(msg_idx + 17)) * 1099511628211
	return h | 1
}

@(private = "file")
sm_find_slot :: proc(key: u64) -> ^SM_Slot {
	for &s in g_sm.slots {
		if s.used && s.key == key do return &s
	}
	return nil
}

@(private = "file")
sm_alloc_slot :: proc(key: u64) -> ^SM_Slot {
	for &s in g_sm.slots {
		if !s.used {
			s = SM_Slot{used = true, key = key}
			return &s
		}
	}
	// Evict the oldest slot (prefer an already settled one).
	best := 0
	for i in 1 ..< SM_MAX_SLOTS {
		if g_sm.slots[i].settled && !g_sm.slots[best].settled {
			best = i
		} else if g_sm.slots[i].settled == g_sm.slots[best].settled &&
		   g_sm.slots[i].last_seen_gen < g_sm.slots[best].last_seen_gen {
			best = i
		}
	}
	g_sm.slots[best] = SM_Slot{used = true, key = key}
	return &g_sm.slots[best]
}

// Applies the continuous 120 Hz Soft Mask to a reply's quads emitted in
// `dl.quads[q0:dl.count]`. Returns true while this reply is actively settling.
stream_mask_apply :: proc(
	dl: ^Draw_List,
	q0: i32,
	thread_id: string,
	msg_idx: int,
	text_len: int,
	is_live: bool,
	force_lag_pt: f32 = -1e9, // >= -SM_MASK_W: deterministic override for visual renders
	text_bottom: f32 = -1e9, // where the reply's text ends on screen; below the clip = tail out of sight
	rtl: bool = false,
	fresh: Color = {}, // the colour words arrive in; unset: their own
) -> bool {
	if !stream_mask_enabled() || dl == nil || dl.count <= q0 || text_len <= 0 do return false

	key := sm_slot_key(thread_id, msg_idx)
	slot := sm_find_slot(key)

	// Fast exit for historical, already-settled messages: one table scan, zero quad touch.
	if slot == nil && !is_live && force_lag_pt < -1e8 do return false

	quads := dl.quads[q0:dl.count]
	rest := SM_MASK_W + (fresh[3] > 0 ? SM_FRESH_W : 0) // this far past the end, all of it is as it stays

	// Collect visual lines from kind-1 glyph quads in emission order.
	lines := make([dynamic]SM_Line, 0, 16, context.temp_allocator)
	glyph_line := make([]int, len(quads), context.temp_allocator)
	for i in 0 ..< len(glyph_line) do glyph_line[i] = -1

	for i in 0 ..< len(quads) {
		q := quads[i]
		if q.kind < 0.5 || q.kind > 1.5 || q.a <= 0.001 do continue
		ym := q.y + q.h * 0.5
		// Find matching existing line (usually the last one).
		li := -1
		if len(lines) > 0 {
			last := &lines[len(lines) - 1]
			if abs(ym - last.y_mid) <= 7.0 {
				li = len(lines) - 1
			}
		}
		if li < 0 {
			for j := len(lines) - 1; j >= 0 && j >= len(lines) - 6; j -= 1 {
				if abs(ym - lines[j].y_mid) <= 7.0 {
					li = j
					break
				}
			}
		}
		if li < 0 {
			append(&lines, SM_Line{
				y_mid   = ym,
				left_x  = q.x,
				right_x = q.x + q.w,
			})
			li = len(lines) - 1
		} else {
			l := &lines[li]
			if q.x < l.left_x do l.left_x = q.x
			if q.x + q.w > l.right_x do l.right_x = q.x + q.w
		}
		glyph_line[i] = li
	}

	if len(lines) == 0 do return false

	// Insertion sort lines top-to-bottom so monotonic stream_x always flows in
	// reading order (typically 1..30 lines, O(n) when already sorted).
	order := make([]int, len(lines), context.temp_allocator)
	for i in 0 ..< len(order) {
		order[i] = i
		j := i
		for j > 0 && lines[order[j - 1]].y_mid > lines[i].y_mid {
			order[j] = order[j - 1]
			j -= 1
		}
		order[j] = i
	}
	total_stream_x := f32(0)
	for pos in 0 ..< len(order) {
		li := order[pos]
		span := max(lines[li].right_x - lines[li].left_x, 8.0)
		lines[li].stream_start = total_stream_x
		total_stream_x += span
		lines[li].stream_end = total_stream_x
	}

	// Glyphs below the clip are never emitted, so growth there leaves total_stream_x unchanged.
	// Estimating it from bytes (as for top culling) would pull the frontier back over the visible
	// lines on every packet and hide them again: the visible text flashes until the reply ends.
	tail_hidden := text_bottom > -1e8 && dl.clip.w > 0 && dl.clip.h > 0 && text_bottom > dl.clip.y + dl.clip.h + 0.5

	lag_pt: f32
	if force_lag_pt > -1e8 {
		lag_pt = force_lag_pt
	} else {
		if slot == nil {
			slot = sm_alloc_slot(key)
			slot.last_seen_gen = g_sm.gen
			slot.last_text_len = text_len
			slot.last_total_x = total_stream_x
			slot.tail_hidden = tail_hidden
			if text_len > SM_INIT_MAX_LEN || tail_hidden {
				// Switching into an already-populated live reply: start settled, no replay.
				slot.lag_pt = -SM_MASK_W - 4.0
				slot.settled = true
				return false
			}
			// Brand-new reply arriving: let the Soft Mask glide smoothly across it.
			slot.lag_pt = min(total_stream_x, SM_MAX_LAG_PT)
			slot.stale_s = 0
			slot.settled = false
		} else {
			slot.last_seen_gen = g_sm.gen
			was_hidden := slot.tail_hidden
			slot.tail_hidden = tail_hidden
			if text_len < slot.last_text_len {
				// Message replaced/shrunk: snap clean.
				slot.last_text_len = text_len
				slot.last_total_x = total_stream_x
				slot.lag_pt = -SM_MASK_W - 4.0
				slot.settled = true
				return false
			} else if tail_hidden {
				// The new text is below the clip: nothing on screen to reveal yet. Its bytes are
				// counted once the tail is back in view (a line that wrapped out of sight for the
				// frame before the follow pin still glides in).
			} else if text_len > slot.last_text_len {
				added_bytes := text_len - slot.last_text_len
				added_pt := total_stream_x - slot.last_total_x
				byte_pt := f32(added_bytes) * 7.6
				if added_pt <= 0 {
					// Top segments were culled above the viewport; estimate delta cleanly.
					added_pt = byte_pt
				} else if was_hidden {
					// The tail came back into view: lines scrolled in with it were already
					// there, only the bytes since it was last seen are new.
					added_pt = min(added_pt, byte_pt)
				}
				was_lag := slot.settled ? -rest - 4.0 : slot.lag_pt
				if was_lag < 0 do slot.dry_lead, slot.dry_end = max(-was_lag, slot.dry_lead - slot.dry_end), 0
				slot.dry_end += added_pt
				if slot.settled {
					slot.lag_pt = min(added_pt, SM_MAX_LAG_PT)
				} else {
					slot.lag_pt = min(max(slot.lag_pt, 0) + added_pt, SM_MAX_LAG_PT)
				}
				slot.last_text_len = text_len
				slot.last_total_x = total_stream_x
				slot.stale_s = 0
				slot.settled = false
			} else {
				slot.last_total_x = total_stream_x
				slot.stale_s += g_sm.dt
			}
		}

		if slot.settled do return false

		// Out of sight, a reveal already under way finishes over what is visible and rests.
		flushing := !is_live || slot.stale_s >= SM_STALE_FLUSH || tail_hidden
		target_lag := flushing ? (-rest - 4.0) : f32(0.0)
		gap := slot.lag_pt - target_lag
		if gap > 0.05 {
			dt := g_sm.dt > 0 ? g_sm.dt : f32(1.0 / 120.0)
			chase := 1.0 - math.exp(-SM_CHASE_RATE * dt)
			min_step := SM_MIN_GLIDE * dt
			slot.lag_pt -= min(gap, max(gap * chase, min(gap, min_step)))
		} else {
			slot.lag_pt = target_lag
		}

		if flushing && slot.lag_pt <= -rest - 1.0 {
			slot.settled = true
			return false
		}
		lag_pt = slot.lag_pt
	}

	head_stream_x := total_stream_x - lag_pt
	if head_stream_x >= total_stream_x + rest {
		return false
	}

	blur_pt := stream_mask_reduce_motion() ? f32(0.0) : SM_BLUR_PT

	for i in 0 ..< len(quads) {
		q := &quads[i]
		li := glyph_line[i]
		if li >= 0 {
			l := lines[li]
			if fresh[3] > 0 && !ink_is_edge(dl, q^) {
				mid := q.x + q.w * 0.5
				at := l.stream_start + (rtl ? l.right_x - mid : mid - l.left_x)
				behind := head_stream_x - at
				if slot != nil && total_stream_x - at >= slot.dry_end do behind = max(behind, total_stream_x - at - slot.dry_end + slot.dry_lead)
				k := 1 - clamp((behind - SM_MASK_W) / SM_FRESH_W, 0, 1)
				if k > 0 do q.r, q.g, q.b = q.r + (fresh[0] - q.r) * k, q.g + (fresh[1] - q.g) * k, q.b + (fresh[2] - q.b) * k
			}
			if rtl {
				line_head_x := l.right_x - (head_stream_x - l.stream_start)
				if q.x >= line_head_x + SM_MASK_W {
					continue
				}
				if q.x + q.w <= line_head_x {
					q.a = 0
					continue
				}
				q.kind = 25
				q.border_r = line_head_x
				q.border_g = -SM_MASK_W // negative mask width signals RTL sweep in shader
				q.shadow_blur = blur_pt
				continue
			}
			line_head_x := l.left_x + (head_stream_x - l.stream_start)
			if q.x + q.w <= line_head_x - SM_MASK_W {
				// Already settled: leave untouched as kind 1 (zero GPU overhead).
				continue
			}
			if q.x >= line_head_x {
				// Ahead of the gliding frontier: hidden until head_stream_x reaches it.
				q.a = 0
				continue
			}
			// Inside the active Soft Mask feather: promote to kind 25.
			q.kind = 25
			q.border_r = line_head_x
			q.border_g = SM_MASK_W
			q.shadow_blur = blur_pt
			continue
		}

		// Attenuate inline code-pill / underline rects sitting on or ahead of the frontier
		// so bare pill boxes never pop in ahead of the text inside them.
		if q.kind < 0.5 && q.h > 0 && q.h < 30.0 && q.a > 0.001 {
			ym := q.y + q.h * 0.5
			for &l in lines {
				if abs(ym - l.y_mid) <= 9.0 {
					dist: f32
					if rtl {
						line_head_x := l.right_x - (head_stream_x - l.stream_start)
						dist = (q.x + q.w * 0.5) - line_head_x
					} else {
						line_head_x := l.left_x + (head_stream_x - l.stream_start)
						dist = line_head_x - (q.x + q.w * 0.5)
					}
					if dist <= 0 {
						q.a = 0
					} else if dist < SM_MASK_W {
						p := dist / SM_MASK_W
						u := 1.0 - p
						q.a *= 1.0 - u * u * u
					}
					break
				}
			}
		}
	}

	g_sm.any_anim = true
	return true
}
