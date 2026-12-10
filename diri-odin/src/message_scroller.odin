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
//   - Compact right-edge ticks, one per prompt and at most MSG_RAIL_MARKS, with per-tick spring hover pyramid
//     (exact distance falloff: 1.00 / 0.68 / 0.44 / 0.25, right-aligned origin)
//   - Floating destination preview card gliding smoothly along Y (`layoutId` spring)
//     with smart word-boundary truncation (56-char title + 88-char 2-line preview)
//   - Click OR vertical drag-scrubbing to smoothly spring-scroll directly to any prompt
//   - Reader-aware live-edge tracking + instant intent-based release on user scroll
//   - Floating circular Jump-to-Latest (`↓`) pill that rises in when scrolled away

// The rail lists what the person asked, one entry per prompt, and never draws more than
// MSG_RAIL_MARKS ticks: in a longer chat neighbouring prompts share one (as T3 Code does), so
// the rail stays short and every prompt is still a hover or drag away.
MSG_RAIL_MARKS :: 20
MSG_RAIL_STEP :: f32(14.0)
MSG_RAIL_STEP_MIN :: f32(6.0)
MSG_PREVIEW_TITLE_LIMIT :: 56
MSG_PREVIEW_DESC_LIMIT :: 88
MSG_FOLLOW_THRESHOLD :: f32(32.0) // about one and a half body lines: within this of the end, the chat follows new output (chat_follow.odin)

Msg_Rail_Item :: struct {
	msg_idx: int,
	y_doc:   f32,
	h_doc:   f32,
	text:    string, // the prompt and its reply: borrowed from the thread, valid in the frame that recorded them
	reply:   string,
}

// The hover card's two lines, built only for the prompt it shows.
Msg_Rail_Preview :: struct {
	label_buf: [128]u8,
	label_len: int,
	desc_buf:  [192]u8,
	desc_len:  int,
}

Message_Scroller_State :: struct {
	items:                [dynamic]Msg_Rail_Item,
	mark_count:           int, // ticks drawn: at most MSG_RAIL_MARKS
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
	tick_scale_sp:        [MSG_RAIL_MARKS]Spring,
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
	items := ms.items
	clear(&items)
	ms^ = Message_Scroller_State{
		items            = items,
		hovered_idx      = -1,
		last_hovered_idx = -1,
		at_live_edge     = true,
	}
	for i in 0 ..< MSG_RAIL_MARKS {
		ms.tick_scale_sp[i] = spring_init(0.25)
	}
	ms.ticks_initialized = true
}

msg_scroller_begin_frame :: proc(ms: ^Message_Scroller_State) {
	if !ms.ticks_initialized {
		for i in 0 ..< MSG_RAIL_MARKS {
			ms.tick_scale_sp[i] = spring_init(0.25)
		}
		ms.ticks_initialized = true
		ms.hovered_idx = -1
		ms.last_hovered_idx = -1
		ms.at_live_edge = true
	}
	clear(&ms.items)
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

msg_scroller_record_item :: proc(ms: ^Message_Scroller_State, msg_idx: int, y_doc, h_doc: f32, text, reply: string) {
	append(&ms.items, Msg_Rail_Item{msg_idx = msg_idx, y_doc = y_doc, h_doc = h_doc, text = text, reply = reply})
}

// The prompt (cut at a word) over the start of its reply; with no reply yet, over the rest of
// a long prompt.
msg_rail_preview :: proc(it: ^Msg_Rail_Item) -> (p: Msg_Rail_Preview) {
	clean_buf, reply_buf: [512]u8
	clean := string(clean_buf[:collapse_whitespace_into(it.text, clean_buf[:])])
	reply := string(reply_buf[:collapse_whitespace_into(it.reply, reply_buf[:])])
	if len(clean) == 0 do clean = "Message"
	p.label_len = msg_scroller_truncate(clean, MSG_PREVIEW_TITLE_LIMIT, p.label_buf[:])
	if len(reply) > 0 {
		p.desc_len = msg_scroller_truncate(reply, MSG_PREVIEW_DESC_LIMIT, p.desc_buf[:])
	} else if len(clean) > MSG_PREVIEW_TITLE_LIMIT {
		cut := MSG_PREVIEW_TITLE_LIMIT
		for cut > 0 && (clean[cut] & 0xC0) == 0x80 do cut -= 1
		min_b := (MSG_PREVIEW_TITLE_LIMIT * 65) / 100
		for k := cut - 1; k >= min_b; k -= 1 {
			if clean[k] == ' ' {
				cut = k + 1
				break
			}
		}
		rem := strings.trim_left_space(clean[cut:])
		if len(rem) > 0 do p.desc_len = msg_scroller_truncate(rem, MSG_PREVIEW_DESC_LIMIT, p.desc_buf[:])
	}
	return
}

// Ticks for `n` prompts in a rail `avail_h` tall.
msg_rail_mark_count :: proc(n: int, avail_h: f32) -> int {
	if n <= 1 do return n
	return min(n, MSG_RAIL_MARKS, max(2, int(avail_h / MSG_RAIL_STEP_MIN)))
}

// The tick nearest the prompt's own place on the rail, and back.
msg_rail_mark_of_item :: proc(item, n, marks: int) -> int {
	if item < 0 || marks >= n || n <= 1 do return item
	return int(math.round(f32(item) / f32(n - 1) * f32(marks - 1)))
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

// The prompt being read: the first one in view, else the one whose reply fills the view.
msg_scroller_compute_active :: proc(ms: ^Message_Scroller_State, scroll_off, content_h, vp_h: f32) -> int {
	if len(ms.items) == 0 do return -1
	if scroll_off <= MSG_FOLLOW_THRESHOLD do return 0
	if content_h - scroll_off - vp_h <= MSG_FOLLOW_THRESHOLD do return len(ms.items) - 1
	before := 0
	for it, i in ms.items {
		if it.y_doc >= scroll_off - 1.0 do return it.y_doc < scroll_off + vp_h ? i : before
		before = i
	}
	return before
}

// Programmatic jump to a specific rail item (smooth critically-damped spring scroll!)
msg_scroller_jump_to_item :: proc(
	ms: ^Message_Scroller_State,
	item_idx: int,
	cur_scroll_off, content_h, vp_h: f32,
	auto_scroll: ^bool,
) {
	if item_idx < 0 || item_idx >= len(ms.items) do return
	max_off := max(0.0, content_h - vp_h)
	target := clamp(ms.items[item_idx].y_doc - 16.0, 0.0, max_off)
	at_end := target >= max_off - 0.5 // the prompt is on the last screen
	ms.active_idx = item_idx
	ms.scroll_target_active = true
	ms.scroll_target_y = target
	ms.scroll_anim_sp = spring_init(cur_scroll_off)
	ms.scroll_anim_sp.target = target
	ms.at_live_edge = at_end
	ms.to_end = at_end
	if auto_scroll != nil {
		auto_scroll^ = at_end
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
	if len(ms.items) > 0 do ms.active_idx = len(ms.items) - 1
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
	ms.overflowing = (content_h > vp.h + 1.0) && (len(ms.items) > 1)
	avail_h := max(40.0, vp.h - 64.0)
	ms.mark_count = msg_rail_mark_count(len(ms.items), avail_h)
	if ms.mark_count <= 0 {
		ms.rail_rect = {}
		ms.tick_step = MSG_RAIL_STEP
		ms.tick_y0 = vp.y + vp.h * 0.5
	} else {
		step := clamp(avail_h / f32(ms.mark_count), MSG_RAIL_STEP_MIN, MSG_RAIL_STEP)
		total_h := f32(ms.mark_count) * step
		y0 := vp.y + (vp.h - total_h) * 0.5
		ms.tick_step = step
		ms.tick_y0 = y0
		// A 30 pt wide column to aim at, against the right edge of the chat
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

// The prompt at pointer Y. Ticks that stand for several prompts split their height between them.
msg_scroller_item_at_y :: proc(ms: ^Message_Scroller_State, my: f32) -> int {
	n := len(ms.items)
	if n == 0 || ms.tick_step <= 0.1 do return -1
	pos := (my - ms.tick_y0) / ms.tick_step
	if ms.mark_count >= n do return clamp(int(math.floor(pos)), 0, n - 1)
	prog := (pos - 0.5) / f32(ms.mark_count - 1)
	return clamp(int(math.round(prog * f32(n - 1))), 0, n - 1)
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
			idx := msg_scroller_item_at_y(ms, ev.y)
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
			idx := msg_scroller_item_at_y(ms, ev.y)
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
		idx := msg_scroller_item_at_y(ms, my)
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
	if rail_alpha > 0.01 && len(ms.items) > 1 {
		n_items := len(ms.items)
		active_mark := msg_rail_mark_of_item(ms.active_idx, n_items, ms.mark_count)
		shown_mark := ms.hovered_idx >= 0 ? msg_rail_mark_of_item(ms.hovered_idx, n_items, ms.mark_count) : active_mark
		max_tick_w: f32 = 18.0
		tick_right_x := vp.x + vp.w - 10.0

		for i in 0 ..< ms.mark_count {
			ms.tick_scale_sp[i].target = msg_rail_tick_target_scale(i, shown_mark)
			anim |= spring_step(&ms.tick_scale_sp[i], dt, 0.14)

			sc := clamp(ms.tick_scale_sp[i].value, 0.20, 1.05)
			tw := max(3.5, max_tick_w * sc)
			ty := ms.tick_y0 + (f32(i) + 0.5) * ms.tick_step
			is_hi := (i == shown_mark)
			is_act := (i == active_mark)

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
		if card_alpha > 0.01 && show_idx >= 0 && show_idx < len(ms.items) {
			pv := msg_rail_preview(&ms.items[show_idx])
			card_w := min(f32(260.0), max(160.0, vp.w - 64.0))
			has_desc := pv.desc_len > 0
			card_h: f32 = has_desc ? 78.0 : 36.0

			tick_cy := ms.tick_y0 + (f32(msg_rail_mark_of_item(show_idx, n_items, ms.mark_count)) + 0.5) * ms.tick_step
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
			card_fill[3] = card_alpha // opaque: it sits over chat text
			bdr_col := th.border_strong
			bdr_col[3] *= card_alpha
			draw_rect(dl, card_r, card_fill, 14.0, bdr_col, 1.0)

			// Which prompt this is, top right ("3 / 12")
			idx_buf: [24]u8
			idx_str := fmt.bprintf(idx_buf[:], "%d / %d", show_idx + 1, len(ms.items))
			idx_w := measure_text(idx_str, 10.5, .Mono)

			title_str := string(pv.label_buf[:pv.label_len])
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
				desc_str := string(pv.desc_buf[:pv.desc_len])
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

	// 2. Preview: the prompt over its reply
	ms: Message_Scroller_State
	defer delete(ms.items)
	msg_scroller_reset(&ms)
	msg_scroller_begin_frame(&ms)
	msg_scroller_record_item(&ms, 0, 10, 60, "Fix the scrollbar gutter bug", "I removed scrollbar-gutter: stable from Sidebar.tsx so it hides cleanly.")
	msg_scroller_record_item(&ms, 2, 360, 50, "Verify it on Safari", "Looks clean on Safari!")
	pv := msg_rail_preview(&ms.items[0])
	testing.expect_value(t, string(pv.label_buf[:pv.label_len]), "Fix the scrollbar gutter bug")
	testing.expect(t, strings.contains(string(pv.desc_buf[:pv.desc_len]), "scrollbar-gutter"), "the reply is the second line")

	// 3. The prompt being read: top, a long reply filling the view, the next prompt in view, the end
	testing.expect_value(t, msg_scroller_compute_active(&ms, 0, 1200, 200), 0)
	testing.expect_value(t, msg_scroller_compute_active(&ms, 120, 1200, 200), 0)
	testing.expect_value(t, msg_scroller_compute_active(&ms, 200, 1200, 200), 1)
	testing.expect_value(t, msg_scroller_compute_active(&ms, 1000, 1200, 200), 1)

	// 4. Jump to item + instant intent-based release on user scroll
	auto_s := true
	msg_scroller_jump_to_item(&ms, 1, 900, 1200, 200, &auto_s)
	testing.expect(t, ms.scroll_target_active, "jump activates smooth spring scroll")
	testing.expect_value(t, ms.scroll_target_y, f32(344.0)) // y_doc(360) - 16
	testing.expect(t, !auto_s, "jumping up releases live-edge follow")

	msg_scroller_on_user_scroll(&ms)
	testing.expect(t, !ms.scroll_target_active, "user wheel immediately releases programmatic scroll")
}

// A long chat never grows the rail past MSG_RAIL_MARKS ticks, and every prompt stays reachable.
@(test)
test_preview_rail_is_limited :: proc(t: ^testing.T) {
	ms: Message_Scroller_State
	defer delete(ms.items)
	vp := Rect{0, 0, 900, 700}
	for n in ([?]int{2, 19, 20, 21, 90, 130}) {
		msg_scroller_reset(&ms)
		for i in 0 ..< n do msg_scroller_record_item(&ms, i * 2, f32(i) * 400, 50, "q", "a")
		msg_scroller_layout(&ms, vp, f32(n) * 400)
		testing.expect_value(t, ms.mark_count, min(n, MSG_RAIL_MARKS))
		testing.expect(t, ms.rail_rect.h <= f32(MSG_RAIL_MARKS) * MSG_RAIL_STEP + 16.5, "the rail stays short")
		seen := 0
		last := -1
		for y := ms.rail_rect.y; y <= ms.rail_rect.y + ms.rail_rect.h; y += 0.5 {
			it := msg_scroller_item_at_y(&ms, y)
			testing.expect(t, it >= last, "moving down never goes back")
			if it != last do seen += 1
			last = it
		}
		testing.expectf(t, seen == n, "%d prompts: %d reachable", n, seen)
		for m in 0 ..< ms.mark_count {
			it := msg_scroller_item_at_y(&ms, ms.tick_y0 + (f32(m) + 0.5) * ms.tick_step)
			testing.expect_value(t, msg_rail_mark_of_item(it, n, ms.mark_count), m) // the tick under the pointer lights up
		}
	}
	// A short window draws fewer ticks rather than cramming or overflowing.
	msg_scroller_layout(&ms, Rect{0, 0, 900, 130}, 4000)
	testing.expect_value(t, ms.mark_count, 11)
	testing.expect(t, ms.rail_rect.h <= 130, "fits")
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
