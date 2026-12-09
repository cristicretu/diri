package diri

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"

// ── Native Metal Message Scroller + Codex-Inspired Preview Rail ──────────────
// Faithful native Metal port of:
//   - https://beui.dev/components/motion/preview-rail
//   - https://beui.dev/components/agents/message-scroller
//
// Features:
//   - Compact right-edge navigation ticks with per-tick spring hover pyramid
//     (exact distance falloff: 1.00 / 0.68 / 0.44 / 0.25, right-aligned origin)
//   - Floating destination preview card gliding smoothly along Y (`layoutId` spring)
//     with smart word-boundary truncation (56-char title + 88-char 2-line preview)
//   - Click OR vertical drag-scrubbing to smoothly spring-scroll directly to any message
//   - Reader-aware live-edge tracking + instant intent-based release on user scroll
//   - Floating circular Jump-to-Latest (`↓`) pill that rises in when scrolled away

MSG_RAIL_MAX :: 64
MSG_PREVIEW_TITLE_LIMIT :: 56
MSG_PREVIEW_DESC_LIMIT :: 88
MSG_FOLLOW_THRESHOLD :: f32(32.0) // about one and a half body lines: within this of the end, the chat follows new output (chat_follow.odin)

Msg_Rail_Item :: struct {
	msg_idx:    int,
	y_doc:      f32,
	h_doc:      f32,
	from_user:  bool,
	role_buf:   [32]u8,
	role_len:   int,
	label_buf:  [128]u8,
	label_len:  int,
	desc_buf:   [192]u8,
	desc_len:   int,
}

Message_Scroller_State :: struct {
	items:                [MSG_RAIL_MAX]Msg_Rail_Item,
	item_count:           int,
	active_idx:           int,
	hovered_idx:          int,
	last_hovered_idx:     int,
	scrubbing:            bool,
	at_live_edge:         bool,
	overflowing:          bool,

	// Programmatic smooth spring scroll (yields instantly on user wheel/trackpad!)
	scroll_target_active: bool,
	scroll_target_y:      f32,
	scroll_anim_sp:       Spring,

	// Motion springs (60 FPS smooth when active, 0 Hz idle when settled!)
	rail_vis_sp:          Spring,
	tick_scale_sp:        [MSG_RAIL_MAX]Spring,
	ticks_initialized:    bool,
	card_vis_sp:          Spring,
	card_y_sp:            Spring,
	card_y_initialized:   bool,
	jump_vis_sp:          Spring,

	// Computed hit rects for pointer & cursor handling
	rail_rect:            Rect,
	tick_y0:              f32,
	tick_step:            f32,
	jump_btn_r:           Rect,
	jump_hovered:         bool,
	to_end:               bool, // the running spring heads for the end: retarget as content grows
}

msg_scroller_reset :: proc(ms: ^Message_Scroller_State) {
	ms^ = Message_Scroller_State{
		hovered_idx      = -1,
		last_hovered_idx = -1,
		at_live_edge     = true,
	}
	for i in 0 ..< MSG_RAIL_MAX {
		ms.tick_scale_sp[i] = spring_init(0.25)
	}
	ms.ticks_initialized = true
}

msg_scroller_begin_frame :: proc(ms: ^Message_Scroller_State) {
	if !ms.ticks_initialized {
		for i in 0 ..< MSG_RAIL_MAX {
			ms.tick_scale_sp[i] = spring_init(0.25)
		}
		ms.ticks_initialized = true
		ms.hovered_idx = -1
		ms.last_hovered_idx = -1
		ms.at_live_edge = true
	}
	ms.item_count = 0
}

// Collapses consecutive whitespace/newlines into single spaces for crisp preview lines.
@(private = "file")
collapse_whitespace_into :: proc(src: string, dst: []u8) -> int {
	out_n := 0
	prev_ws := true
	for i := 0; i < len(src) && out_n < len(dst); i += 1 {
		b := src[i]
		is_ws := (b == ' ' || b == '\t' || b == '\n' || b == '\r')
		if is_ws {
			if !prev_ws {
				dst[out_n] = ' '
				out_n += 1
				prev_ws = true
			}
		} else {
			dst[out_n] = b
			out_n += 1
			prev_ws = false
		}
	}
	for out_n > 0 && dst[out_n - 1] == ' ' {
		out_n -= 1
	}
	return out_n
}

// Smart UTF-8 & word-boundary truncation matching beui.dev `truncateMessageText`
msg_scroller_truncate :: proc(clean: string, limit: int, out_buf: []u8) -> int {
	if len(clean) == 0 || len(out_buf) == 0 do return 0
	if len(clean) <= limit {
		n := min(len(clean), len(out_buf))
		// Guard UTF-8 boundary if out_buf itself was smaller
		for n > 0 && n < len(clean) && (clean[n] & 0xC0) == 0x80 do n -= 1
		copy(out_buf[:n], clean[:n])
		return n
	}

	cut := min(limit, max(0, len(out_buf) - 3))
	for cut > 0 && (clean[cut] & 0xC0) == 0x80 do cut -= 1
	// Prefer snapping back to last space if past 65% of limit (identical to beui.dev!)
	min_boundary := int(f32(limit) * 0.65)
	boundary := -1
	for k := cut - 1; k >= min_boundary; k -= 1 {
		if clean[k] == ' ' {
			boundary = k
			break
		}
	}
	if boundary > min_boundary {
		cut = boundary
	}
	for cut > 0 && clean[cut - 1] == ' ' do cut -= 1
	copy(out_buf[:cut], clean[:cut])
	// Append UTF-8 horizontal ellipsis "…" (0xE2 0x80 0xA6)
	if cut + 3 <= len(out_buf) {
		out_buf[cut] = 0xE2
		out_buf[cut + 1] = 0x80
		out_buf[cut + 2] = 0xA6
		return cut + 3
	}
	return cut
}

// Builds preview (label + optional description) for one message following beui.dev's exact logic:
// - If text <= 56 chars: label = text; description = paired assistant reply (if user message).
// - If text > 56 chars: label = word-truncated first 56 chars + "…";
//   description = paired assistant reply (for user) OR remainder of text (for assistant).
msg_scroller_record_item :: proc(
	ms: ^Message_Scroller_State,
	msg_idx: int,
	y_doc, h_doc: f32,
	from_user: bool,
	role_label: string,
	raw_text: string,
	paired_reply: string = "",
) {
	if ms.item_count >= MSG_RAIL_MAX do return

	item := &ms.items[ms.item_count]
	item^ = Msg_Rail_Item{
		msg_idx   = msg_idx,
		y_doc     = y_doc,
		h_doc     = h_doc,
		from_user = from_user,
	}

	rn := min(len(role_label), len(item.role_buf))
	if rn > 0 do copy(item.role_buf[:rn], role_label[:rn])
	item.role_len = rn

	clean_buf: [512]u8
	cn := collapse_whitespace_into(raw_text, clean_buf[:])
	clean := string(clean_buf[:cn])

	reply_buf: [512]u8
	rpn := collapse_whitespace_into(paired_reply, reply_buf[:])
	reply_clean := string(reply_buf[:rpn])

	if len(clean) == 0 {
		fallback := from_user ? "Message" : (len(role_label) > 0 ? role_label : "Response")
		fn := min(len(fallback), len(item.label_buf))
		copy(item.label_buf[:fn], fallback[:fn])
		item.label_len = fn
		if len(reply_clean) > 0 {
			item.desc_len = msg_scroller_truncate(reply_clean, MSG_PREVIEW_DESC_LIMIT, item.desc_buf[:])
		}
	} else if len(clean) <= MSG_PREVIEW_TITLE_LIMIT {
		item.label_len = msg_scroller_truncate(clean, MSG_PREVIEW_TITLE_LIMIT, item.label_buf[:])
		if len(reply_clean) > 0 {
			item.desc_len = msg_scroller_truncate(reply_clean, MSG_PREVIEW_DESC_LIMIT, item.desc_buf[:])
		}
	} else {
		item.label_len = msg_scroller_truncate(clean, MSG_PREVIEW_TITLE_LIMIT, item.label_buf[:])
		if len(reply_clean) > 0 {
			item.desc_len = msg_scroller_truncate(reply_clean, MSG_PREVIEW_DESC_LIMIT, item.desc_buf[:])
		} else {
			// Take remainder past title cut for 2-line description
			cut := min(MSG_PREVIEW_TITLE_LIMIT, len(clean))
			for cut > 0 && (clean[cut] & 0xC0) == 0x80 do cut -= 1
			min_b := (MSG_PREVIEW_TITLE_LIMIT * 65) / 100
			for k := cut - 1; k >= min_b; k -= 1 {
				if clean[k] == ' ' {
					cut = k + 1
					break
				}
			}
			rem := strings.trim_left_space(clean[min(cut, len(clean)):])
			if len(rem) > 0 {
				item.desc_len = msg_scroller_truncate(rem, MSG_PREVIEW_DESC_LIMIT, item.desc_buf[:])
			}
		}
	}

	ms.item_count += 1
}

// Exact beui.dev hover pyramid scale falloff by index distance from displayed tick
msg_rail_tick_target_scale :: proc(idx, displayed_idx: int) -> f32 {
	if displayed_idx < 0 do return 0.25
	d := abs(idx - displayed_idx)
	switch d {
	case 0: return 1.00
	case 1: return 0.68
	case 2: return 0.44
	case:   return 0.25
	}
}

// Reader-aware active message calculation (top edge -> first, live edge -> last, else nearest viewport center!)
msg_scroller_compute_active :: proc(ms: ^Message_Scroller_State, scroll_off, content_h, vp_h: f32) -> int {
	if ms.item_count <= 0 do return -1
	if scroll_off <= MSG_FOLLOW_THRESHOLD do return 0
	dist_end := content_h - scroll_off - vp_h
	if dist_end <= MSG_FOLLOW_THRESHOLD do return ms.item_count - 1

	vp_center := scroll_off + vp_h * 0.5
	best := 0
	best_dist := f32(1e30)
	for i in 0 ..< ms.item_count {
		it := &ms.items[i]
		mid := it.y_doc + it.h_doc * 0.5
		d := abs(mid - vp_center)
		if d < best_dist {
			best_dist = d
			best = i
		}
	}
	return best
}

// Programmatic jump to a specific rail item (smooth critically-damped spring scroll!)
msg_scroller_jump_to_item :: proc(
	ms: ^Message_Scroller_State,
	item_idx: int,
	cur_scroll_off, content_h, vp_h: f32,
	auto_scroll: ^bool,
) {
	if item_idx < 0 || item_idx >= ms.item_count do return
	max_off := max(0.0, content_h - vp_h)
	is_last := (item_idx == ms.item_count - 1)
	target := is_last ? max_off : clamp(ms.items[item_idx].y_doc - 16.0, 0.0, max_off)
	ms.active_idx = item_idx
	ms.scroll_target_active = true
	ms.scroll_target_y = target
	ms.scroll_anim_sp = spring_init(cur_scroll_off)
	ms.scroll_anim_sp.target = target
	ms.at_live_edge = is_last
	ms.to_end = is_last
	if auto_scroll != nil {
		auto_scroll^ = is_last
	}
}

msg_scroller_jump_to_latest :: proc(
	ms: ^Message_Scroller_State,
	cur_scroll_off, content_h, vp_h: f32,
	auto_scroll: ^bool,
) {
	max_off := max(0.0, content_h - vp_h)
	ms.scroll_target_active = true
	ms.scroll_target_y = max_off
	ms.scroll_anim_sp = spring_init(cur_scroll_off)
	ms.scroll_anim_sp.target = max_off
	ms.at_live_edge = true
	ms.to_end = true
	if ms.item_count > 0 do ms.active_idx = ms.item_count - 1
	if auto_scroll != nil {
		auto_scroll^ = true
	}
}

// Intent-based release: user scroll immediately cancels programmatic spring scroll so we never fight the user!
msg_scroller_on_user_scroll :: proc(ms: ^Message_Scroller_State) {
	ms.scroll_target_active = false
	ms.scrubbing = false
}

// Advances programmatic spring scroll if active; returns true while animating.
msg_scroller_step_scroll :: proc(
	ms: ^Message_Scroller_State,
	sa: ^Scroll_Area,
	vp_h, dt: f32,
) -> bool {
	if !ms.scroll_target_active do return false
	max_off := max(0.0, sa.content_h - vp_h)
	if ms.to_end do ms.scroll_target_y = max_off
	ms.scroll_target_y = clamp(ms.scroll_target_y, 0.0, max_off)
	ms.scroll_anim_sp.target = ms.scroll_target_y
	moving := spring_step(&ms.scroll_anim_sp, dt, 0.14)
	sa.offset = clamp(ms.scroll_anim_sp.value, 0.0, max_off)
	if !moving || abs(sa.offset - ms.scroll_target_y) < 0.5 {
		sa.offset = ms.scroll_target_y
		ms.scroll_target_active = false
		return false
	}
	return true
}

// Computes exact right-edge rail geometry inside `vp`
msg_scroller_layout :: proc(ms: ^Message_Scroller_State, vp: Rect, content_h: f32) {
	ms.overflowing = (content_h > vp.h + 1.0) && (ms.item_count > 1)
	if ms.item_count <= 0 {
		ms.rail_rect = {}
		ms.tick_step = 14.0
		ms.tick_y0 = vp.y + vp.h * 0.5
	} else {
		avail_h := max(40.0, vp.h - 64.0)
		step := min(f32(14.0), avail_h / f32(ms.item_count))
		step = max(step, 6.0)
		total_h := f32(ms.item_count) * step
		y0 := vp.y + (vp.h - total_h) * 0.5
		ms.tick_step = step
		ms.tick_y0 = y0
		// Generous 30pt wide hit column pinned to right edge of chat viewport (beui.dev: right-1 w-7)
		ms.rail_rect = Rect{vp.x + vp.w - 32.0, y0 - 8.0, 30.0, total_h + 16.0}
	}

	// Floating circular 32x32 Jump-to-Latest button centered at bottom of chat viewport!
	btn_sz: f32 = 32.0
	ms.jump_btn_r = Rect{
		vp.x + (vp.w - btn_sz) * 0.5,
		vp.y + vp.h - btn_sz - 4.0, // just above the floating composer stack (vp ends 12 pt above it)
		btn_sz,
		btn_sz,
	}
}

// Hit-tests pointer Y against rail ticks
msg_scroller_tick_at_y :: proc(ms: ^Message_Scroller_State, my: f32) -> int {
	if ms.item_count <= 0 || ms.tick_step <= 0.1 do return -1
	idx := int(math.floor((my - ms.tick_y0) / ms.tick_step))
	return clamp(idx, 0, ms.item_count - 1)
}

// Handles pointer down / move / up on Preview Rail & Jump-to-Latest button.
// Returns true if the event was consumed (preventing text selection start underneath).
msg_scroller_handle_event :: proc(
	ms: ^Message_Scroller_State,
	ev: Event,
	vp: Rect,
	sa: ^Scroll_Area,
	auto_scroll: ^bool,
	blocked: bool,
) -> bool {
	if blocked {
		ms.scrubbing = false
		return false
	}
	msg_scroller_layout(ms, vp, sa.content_h)

	if ev.kind == .Mouse_Down {
		// 1. Jump-to-Latest circular button
		if ms.jump_vis_sp.value > 0.2 && rect_contains(ms.jump_btn_r, ev.x, ev.y) {
			msg_scroller_jump_to_latest(ms, sa.offset, sa.content_h, vp.h, auto_scroll)
			return true
		}
		// 2. Preview Rail tick click / start scrub!
		if ms.overflowing && rect_contains(ms.rail_rect, ev.x, ev.y) {
			idx := msg_scroller_tick_at_y(ms, ev.y)
			if idx >= 0 {
				ms.hovered_idx = idx
				ms.last_hovered_idx = idx
				ms.scrubbing = true
				msg_scroller_jump_to_item(ms, idx, sa.offset, sa.content_h, vp.h, auto_scroll)
				return true
			}
		}
	} else if ev.kind == .Mouse_Move {
		if ms.scrubbing && ms.overflowing {
			idx := msg_scroller_tick_at_y(ms, ev.y)
			if idx >= 0 && idx != ms.hovered_idx {
				ms.hovered_idx = idx
				ms.last_hovered_idx = idx
				msg_scroller_jump_to_item(ms, idx, sa.offset, sa.content_h, vp.h, auto_scroll)
			}
			return true
		}
	} else if ev.kind == .Mouse_Up {
		if ms.scrubbing {
			ms.scrubbing = false
			return true
		}
	}
	return false
}

// Renders Preview Rail (hover pyramid ticks + gliding floating destination preview card)
// AND the floating Jump-to-Latest (`↓`) button! Returns true while springs are in motion.
draw_message_scroller_overlay :: proc(
	dl: ^Draw_List,
	ms: ^Message_Scroller_State,
	vp: Rect,
	sa: ^Scroll_Area,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	dt: f32,
) -> (anim: bool, cursor_pointer: bool) {
	msg_scroller_layout(ms, vp, sa.content_h)

	max_off := max(0.0, sa.content_h - vp.h)
	dist_end := max(0.0, max_off - sa.offset)
	ms.at_live_edge = (dist_end <= MSG_FOLLOW_THRESHOLD)
	if !ms.scroll_target_active {
		ms.active_idx = msg_scroller_compute_active(ms, sa.offset, sa.content_h, vp.h)
	}

	// Detect hover over rail ticks & jump button
	if !blocked && ms.overflowing && (ms.scrubbing || rect_contains(ms.rail_rect, mx, my)) {
		idx := msg_scroller_tick_at_y(ms, my)
		ms.hovered_idx = idx
		if idx >= 0 {
			ms.last_hovered_idx = idx
			cursor_pointer = true
		}
	} else if !ms.scrubbing {
		ms.hovered_idx = -1
	}

	show_jump := (max_off > MSG_FOLLOW_THRESHOLD) && !ms.at_live_edge
	ms.jump_vis_sp.target = show_jump ? 1.0 : 0.0
	anim |= spring_step(&ms.jump_vis_sp, dt, 0.14)

	ms.jump_hovered = !blocked && ms.jump_vis_sp.value > 0.25 && rect_contains(ms.jump_btn_r, mx, my)
	if ms.jump_hovered do cursor_pointer = true

	ms.rail_vis_sp.target = ms.overflowing ? 1.0 : 0.0
	anim |= spring_step(&ms.rail_vis_sp, dt, 0.16)

	// 1. Codex-style Preview Rail (right-edge hover pyramid + gliding preview card!)
	rail_alpha := clamp(ms.rail_vis_sp.value, 0.0, 1.0)
	if rail_alpha > 0.01 && ms.item_count > 1 {
		displayed_idx := (ms.hovered_idx >= 0) ? ms.hovered_idx : ms.active_idx
		max_tick_w: f32 = 18.0
		tick_right_x := vp.x + vp.w - 10.0

		for i in 0 ..< ms.item_count {
			ms.tick_scale_sp[i].target = msg_rail_tick_target_scale(i, displayed_idx)
			anim |= spring_step(&ms.tick_scale_sp[i], dt, 0.14)

			sc := clamp(ms.tick_scale_sp[i].value, 0.20, 1.05)
			tw := max(3.5, max_tick_w * sc)
			ty := ms.tick_y0 + (f32(i) + 0.5) * ms.tick_step
			is_hi := (i == displayed_idx)
			is_act := (i == ms.active_idx)

			// Smooth color interpolation from muted resting tick to bright foreground on active/hovered peak!
			t_bright := clamp((sc - 0.25) / 0.75, 0.0, 1.0)
			if is_hi do t_bright = 1.0
			else if is_act do t_bright = max(t_bright, 0.55)

			base_c := th.text_muted
			hi_c := th.text
			col := Color{
				base_c[0] + (hi_c[0] - base_c[0]) * t_bright,
				base_c[1] + (hi_c[1] - base_c[1]) * t_bright,
				base_c[2] + (hi_c[2] - base_c[2]) * t_bright,
				(0.38 + 0.62 * t_bright) * rail_alpha,
			}
			tick_h: f32 = is_hi ? 2.0 : 1.5
			draw_rect(dl, Rect{tick_right_x - tw, math.round(ty - tick_h * 0.5), tw, tick_h}, col, tick_h * 0.5)
		}

		// Floating Destination Preview Card (glides smoothly along Y beside hovered tick!)
		card_show := (ms.hovered_idx >= 0)
		ms.card_vis_sp.target = card_show ? 1.0 : 0.0
		anim |= spring_step(&ms.card_vis_sp, dt, 0.13)

		card_alpha := clamp(ms.card_vis_sp.value, 0.0, 1.0) * rail_alpha
		show_idx := (ms.hovered_idx >= 0) ? ms.hovered_idx : ms.last_hovered_idx
		if card_alpha > 0.01 && show_idx >= 0 && show_idx < ms.item_count {
			it := &ms.items[show_idx]
			card_w := min(f32(260.0), max(160.0, vp.w - 64.0))
			has_desc := it.desc_len > 0
			card_h: f32 = has_desc ? 78.0 : 48.0

			tick_cy := ms.tick_y0 + (f32(show_idx) + 0.5) * ms.tick_step
			desired_y := clamp(tick_cy - card_h * 0.5, vp.y + 8.0, max(vp.y + 8.0, vp.y + vp.h - card_h - 8.0))
			if !ms.card_y_initialized || ms.card_vis_sp.value < 0.05 {
				ms.card_y_sp = spring_init(desired_y)
				ms.card_y_initialized = true
			}
			ms.card_y_sp.target = desired_y
			anim |= spring_step(&ms.card_y_sp, dt, 0.14)

			slide_x := (1.0 - card_alpha) * 6.0
			card_r := Rect{
				vp.x + vp.w - 36.0 - card_w + slide_x,
				ms.card_y_sp.value,
				card_w,
				card_h,
			}

			// Elevated translucent floating card (`bg-card border-border rounded-2xl shadow-sm`)
			sh_a := (th.dark ? f32(0.42) : f32(0.11)) * card_alpha
			draw_shadow(dl, card_r, 14.0, 22.0, 7.0, Color{0, 0, 0, sh_a})
			card_fill := surface_color(th, th.dark ? 3 : 2)
			card_fill[3] = min(1.0, max(card_fill[3], th.dark ? f32(0.95) : f32(0.97))) * card_alpha
			bdr_col := th.border_strong
			bdr_col[3] *= card_alpha
			draw_rect(dl, card_r, card_fill, 14.0, bdr_col, 1.0)

			// Role tag + index counter on top-right ("3 / 12")
			idx_buf: [24]u8
			idx_str := fmt.bprintf(idx_buf[:], "%d / %d", show_idx + 1, ms.item_count)
			idx_w := measure_text(idx_str, 10.5, .Mono)

			title_str := string(it.label_buf[:it.label_len])
			title_col := th.text
			title_col[3] *= card_alpha
			idx_col := th.text_muted
			idx_col[3] *= 0.78 * card_alpha

			inner_x := card_r.x + 12.0
			inner_w := max(40.0, card_r.w - 24.0)
			title_w := max(40.0, inner_w - idx_w - 10.0)
			top_row := Rect{inner_x, card_r.y + 10.0, title_w, 16.0}
			draw_text_ellipsized(dl, title_str, inner_x, top_row, title_w, 12.0, title_col, .Medium)
			draw_text_right(dl, idx_str, Rect{inner_x, card_r.y + 10.0, inner_w, 16.0}, 0.0, 10.5, idx_col, .Mono)

			if has_desc {
				desc_str := string(it.desc_buf[:it.desc_len])
				desc_col := th.text_muted
				desc_col[3] *= card_alpha
				lines: [2]Wrapped_Line
				nl := wrap_text_lines(desc_str, inner_w, 11.5, .Regular, lines[:])
				dy := card_r.y + 32.0
				for li in 0 ..< nl {
					seg := desc_str[lines[li].start:lines[li].end]
					if li == 1 && lines[li].end < len(desc_str) {
						draw_text_ellipsized(dl, seg, inner_x, Rect{inner_x, dy, inner_w, 16.0}, inner_w, 11.5, desc_col, .Regular)
					} else {
						draw_text_centered_y(dl, seg, inner_x, Rect{inner_x, dy, inner_w, 16.0}, 11.5, desc_col, .Regular)
					}
					dy += 16.0
				}
			} else if it.role_len > 0 {
				role_str := string(it.role_buf[:it.role_len])
				role_col := th.text_muted
				role_col[3] *= 0.85 * card_alpha
				draw_text_ellipsized(dl, role_str, inner_x, Rect{inner_x, card_r.y + 27.0, inner_w, 14.0}, inner_w, 10.5, role_col, .Regular)
			}
		}
	} else {
		ms.card_vis_sp.target = 0.0
		anim |= spring_step(&ms.card_vis_sp, dt, 0.13)
	}

	// 2. Floating Jump-to-Latest circular button (`size-8 rounded-full`, rises in from bottom edge!)
	jump_a := clamp(ms.jump_vis_sp.value, 0.0, 1.0)
	if jump_a > 0.01 {
		rise_y := (1.0 - jump_a) * 8.0
		sc := 0.95 + 0.05 * jump_a
		bw := ms.jump_btn_r.w * sc
		bh := ms.jump_btn_r.h * sc
		br := Rect{
			ms.jump_btn_r.x + (ms.jump_btn_r.w - bw) * 0.5,
			ms.jump_btn_r.y + (ms.jump_btn_r.h - bh) * 0.5 + rise_y,
			bw,
			bh,
		}
		rad := bw * 0.5
		tip_hov(ms.jump_hovered, ms.jump_btn_r, tr(g_app.locale, .Tip_Jump_Latest))

		sh_a := (th.dark ? f32(0.22) : f32(0.08)) * jump_a
		draw_shadow(dl, br, rad, 8.0, 2.0, Color{0, 0, 0, sh_a})
		btn_fill := surface_color(th, ms.jump_hovered ? 4 : 3)
		btn_fill[3] = min(1.0, max(btn_fill[3], th.dark ? f32(0.95) : f32(0.98))) * jump_a
		btn_bdr := th.border_strong
		btn_bdr[3] *= jump_a
		draw_rect(dl, br, btn_fill, rad, btn_bdr, 1.0)

		ico_col := ms.jump_hovered ? th.text : th.text_secondary
		ico_col[3] *= jump_a
		draw_ui_icon(dl, .Arrow_Down, br.x + br.w * 0.5, br.y + br.h * 0.5, 14.5, ico_col)
	}

	return anim, cursor_pointer
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

@(test)
test_preview_rail_pyramid_and_active_message_tracking :: proc(t: ^testing.T) {
	// 1. Exact beui.dev pyramid scale falloff (1.00 / 0.68 / 0.44 / 0.25)
	testing.expect_value(t, msg_rail_tick_target_scale(3, 3), f32(1.00))
	testing.expect_value(t, msg_rail_tick_target_scale(2, 3), f32(0.68))
	testing.expect_value(t, msg_rail_tick_target_scale(4, 3), f32(0.68))
	testing.expect_value(t, msg_rail_tick_target_scale(1, 3), f32(0.44))
	testing.expect_value(t, msg_rail_tick_target_scale(5, 3), f32(0.44))
	testing.expect_value(t, msg_rail_tick_target_scale(0, 3), f32(0.25))
	testing.expect_value(t, msg_rail_tick_target_scale(6, 3), f32(0.25))

	// 2. Preview truncation & user+assistant paired preview generation
	ms: Message_Scroller_State
	msg_scroller_reset(&ms)
	msg_scroller_begin_frame(&ms)
	msg_scroller_record_item(&ms, 0, 10, 60, true, "You", "Fix the scrollbar gutter bug", "I removed scrollbar-gutter: stable from Sidebar.tsx so it hides cleanly.")
	msg_scroller_record_item(&ms, 1, 90, 240, false, "Claude Opus 5.5", "I removed scrollbar-gutter: stable from Sidebar.tsx so it hides cleanly when macOS scrollbars are set to overlay mode.")
	msg_scroller_record_item(&ms, 2, 360, 50, true, "You", "@Haiku verify on Safari", "Looks clean on Safari!")
	msg_scroller_record_item(&ms, 3, 430, 180, false, "Claude Haiku 5.5", "Looks clean on Safari!")

	testing.expect_value(t, ms.item_count, 4)
	testing.expect_value(t, string(ms.items[0].label_buf[:ms.items[0].label_len]), "Fix the scrollbar gutter bug")
	testing.expect(t, strings.contains(string(ms.items[0].desc_buf[:ms.items[0].desc_len]), "scrollbar-gutter"), "user tick pairs assistant reply as description")

	// 3. Reader-aware active tracking: top -> 0, middle -> nearest center, live edge -> last
	testing.expect_value(t, msg_scroller_compute_active(&ms, 0, 700, 300), 0)
	testing.expect_value(t, msg_scroller_compute_active(&ms, 140, 700, 300), 1)
	testing.expect_value(t, msg_scroller_compute_active(&ms, 380, 700, 300), 3)

	// 4. Jump to item + instant intent-based release on user scroll
	auto_s := true
	msg_scroller_jump_to_item(&ms, 1, 380, 700, 300, &auto_s)
	testing.expect(t, ms.scroll_target_active, "jump activates smooth spring scroll")
	testing.expect_value(t, ms.scroll_target_y, f32(74.0)) // y_doc(90) - 16
	testing.expect(t, !auto_s, "jumping up releases live-edge follow")

	msg_scroller_on_user_scroll(&ms)
	testing.expect(t, !ms.scroll_target_active, "user wheel immediately releases programmatic scroll")
}

@(test)
test_text_field_macos_editing_shortcuts :: proc(t: ^testing.T) {
	f: Text_Field
	_ = field_append_text(&f, "hello world foo bar", true)
	testing.expect_value(t, field_str(&f), "hello world foo bar")

	// Option+Backspace deletes previous word ("bar")
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Backspace, mods = MOD_ALT})
	testing.expect_value(t, field_str(&f), "hello world foo ")

	// Option+Left jumps over "foo " -> inserts "baz " right before "foo"
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Left, mods = MOD_ALT})
	_ = field_append_text(&f, "baz ", false)
	testing.expect_value(t, field_str(&f), "hello world baz foo ")

	// Shift+Option+Left selects "baz " and Backspace deletes only the selection!
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Left, mods = MOD_ALT | MOD_SHIFT})
	testing.expect_value(t, field_selected_text(&f), "baz ")
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Backspace})
	testing.expect_value(t, field_str(&f), "hello world foo ")

	// Cmd+Right jumps to end, then Cmd+Backspace deletes current line cleanly
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Right, mods = MOD_CMD})
	_ = field_append_text(&f, "\nsecond line here", true)
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Backspace, mods = MOD_CMD})
	testing.expect_value(t, field_str(&f), "hello world foo \n")

	// Cmd+Left jumps to line start; Forward Delete + Option+Delete work cleanly
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Up})
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Left, mods = MOD_CMD})
	_ = field_handle_event(&f, Event{kind = .Key_Down, key = .Delete, mods = MOD_ALT})
	testing.expect_value(t, field_str(&f), " world foo \n")
}
