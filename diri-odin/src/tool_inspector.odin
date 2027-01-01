package diri

// ── Inline tool inspector drawer for work_log.odin ───────────────────────────
//
// Renders a compact, syntax-highlighted, scrollable inspection drawer directly
// beneath an expanded tool row in the work log:
//   - Command:  highlighted `$ command` + Copy + live scrollable output well + exit code
//   - Edit:     full path + `+add −del` + Open/Changes (file-targeted jump) + scrollable syntax diff
//   - Read:     full path + line range + Open + scrollable syntax excerpt with line numbers
//   - Search:   pattern + match count + scrollable highlighted match spans
//   - Web:      URL/query + Open/Copy + output preview
//   - Images:   clickable rounded thumbnails with spring-animated lightbox zoom (attachment_zoom.odin)
//   - Thinking: quiet left-ruled prose block with full reasoning text
//   - MCP/Other: syntax-colored JSON arguments + scrollable output + Copy

import "core:fmt"
import "core:hash"
import "core:math"
import "core:strings"

TOOL_DRAWER_LINE_H     :: f32(17.0)
TOOL_DRAWER_HEAD_H     :: f32(26.0)
TOOL_DRAWER_FOOT_H     :: f32(22.0)
TOOL_DRAWER_PAD_X      :: f32(10.0)
TOOL_DRAWER_PAD_Y      :: f32(6.0)
TOOL_DRAWER_MAX_OUT    :: 12 // visible output lines in viewport (scrolls up to 400)
TOOL_DRAWER_MAX_DIFF   :: 16 // visible diff lines in viewport (scrolls up to 400)
TOOL_DRAWER_MAX_READ   :: 14 // visible read excerpt lines in viewport
TOOL_DRAWER_MAX_THINK  :: 18 // visible reasoning lines
TOOL_DRAWER_CAP_LINES  :: 400
TOOL_DRAWER_INDENT     :: f32(18.0)
TOOL_THUMB_W           :: f32(88.0)
TOOL_THUMB_H           :: f32(62.0)
TOOL_THUMB_GAP         :: f32(8.0)
TOOL_THUMB_R           :: f32(7.0)

Tool_Drawer_Action_Kind :: enum u8 {
	None,
	Copy_Cmd,
	Copy_Out,
	Open_File,
	Open_Changes,
	Open_Url,
}

Tool_Drawer_Hit :: struct {
	kind:       Tool_Drawer_Action_Kind,
	r:          Rect,
	thread_id:  string, // points into Store_Thread.id (stable during frame)
	msg_idx:    int,
	step_idx:   int,
	line_start: i32,
}

g_tool_drawer_hits: [64]Tool_Drawer_Hit
g_tool_drawer_hit_count: int

// Per-drawer inner scroll state (bounded ring of 32 active drawers).
TOOL_SCROLL_SLOTS :: 32

Tool_Drawer_Scroll :: struct {
	key:          u64,
	offset:       f32,
	max_scroll:   f32,
	stick_bottom: bool,
	seen_lines:   int,
}

Tool_Drawer_Scroll_Hit :: struct {
	key:        u64,
	r:          Rect,
	max_scroll: f32,
}

g_tool_scrolls: [TOOL_SCROLL_SLOTS]Tool_Drawer_Scroll
g_tool_scroll_hits: [32]Tool_Drawer_Scroll_Hit
g_tool_scroll_hit_count: int

// Flash feedback for copied command/output (keyed by (msg_idx, step_idx, kind)).
Tool_Copy_Flash :: struct {
	msg_idx:  int,
	step_idx: int,
	kind:     Tool_Drawer_Action_Kind,
	until_s:  f64,
}

g_tool_copy_flash: Tool_Copy_Flash

tool_drawer_reset_hits :: proc() {
	g_tool_drawer_hit_count = 0
	g_tool_scroll_hit_count = 0
}

@(private = "file")
td_scroll_key :: proc(tid: string, msg_idx, step_idx: int) -> u64 {
	h := hash.fnv64a(transmute([]u8)tid, 0x9E3779B97F4A7C15)
	h = (h ~ u64(msg_idx + 1)) * 0x100000001b3
	h = (h ~ u64(step_idx + 1)) * 0x100000001b3
	return h | 1
}

@(private = "file")
td_scroll_slot :: proc(key: u64, running: bool, total_lines: int) -> ^Tool_Drawer_Scroll {
	slot := &g_tool_scrolls[key % TOOL_SCROLL_SLOTS]
	if slot.key != key {
		slot^ = Tool_Drawer_Scroll{key = key, stick_bottom = running, seen_lines = total_lines}
	}
	return slot
}

// Mouse-wheel scroll inside any hovered scrollable tool drawer; returns true if consumed.
tool_drawer_wheel :: proc(x, y, dy: f32) -> bool {
	for i in 0 ..< g_tool_scroll_hit_count {
		h := g_tool_scroll_hits[i]
		if h.max_scroll <= 1.0 || !rect_contains(h.r, x, y) do continue
		slot := &g_tool_scrolls[h.key % TOOL_SCROLL_SLOTS]
		if slot.key != h.key do continue
		old := slot.offset
		slot.offset = clamp(slot.offset - dy, 0.0, h.max_scroll)
		slot.stick_bottom = slot.offset >= h.max_scroll - 2.0
		if math.abs(slot.offset - old) > 0.1 do return true
	}
	return false
}

@(private = "file")
td_push_hit :: proc(h: Tool_Drawer_Hit, clip: Rect) {
	if g_tool_drawer_hit_count >= len(g_tool_drawer_hits) do return
	y0, y1 := max(h.r.y, clip.y), min(h.r.y + h.r.h, clip.y + clip.h)
	x0, x1 := max(h.r.x, clip.x), min(h.r.x + h.r.w, clip.x + clip.h > 0 ? clip.x + clip.w : h.r.x + h.r.w)
	if x1 <= x0 || y1 <= y0 do return
	hh := h
	hh.r = Rect{x0, y0, x1 - x0, y1 - y0}
	g_tool_drawer_hits[g_tool_drawer_hit_count] = hh
	g_tool_drawer_hit_count += 1
}

@(private = "file")
td_push_scroll_hit :: proc(key: u64, r, clip: Rect, max_scroll: f32) {
	if max_scroll <= 1.0 || g_tool_scroll_hit_count >= len(g_tool_scroll_hits) do return
	y0, y1 := max(r.y, clip.y), min(r.y + r.h, clip.y + clip.h)
	x0, x1 := max(r.x, clip.x), min(r.x + r.w, clip.x + clip.w)
	if x1 <= x0 || y1 <= y0 do return
	g_tool_scroll_hits[g_tool_scroll_hit_count] = Tool_Drawer_Scroll_Hit{
		key        = key,
		r          = Rect{x0, y0, x1 - x0, y1 - y0},
		max_scroll = max_scroll,
	}
	g_tool_scroll_hit_count += 1
}

// Handles clicks on inline Copy / Open / Changes / URL actions inside expanded tool drawers.
tool_drawer_handle_click :: proc(app: ^App_State, x, y: f32) -> bool {
	for i in 0 ..< g_tool_drawer_hit_count {
		h := g_tool_drawer_hits[i]
		if !rect_contains(h.r, x, y) do continue
		d, ok := tool_detail_get(h.thread_id, h.msg_idx, h.step_idx)
		if !ok do return true
		cwd := ""
		if live := app_active_store_thread(app); live != nil do cwd = live.cwd
		#partial switch h.kind {
		case .Copy_Cmd:
			txt := len(d.command) > 0 ? d.command : (len(d.url) > 0 ? d.url : d.pattern)
			if len(txt) > 0 {
				diri_os_clipboard_set(raw_data(txt), i32(len(txt)))
				g_tool_copy_flash = {h.msg_idx, h.step_idx, .Copy_Cmd, app.elapsed_sec + 1.2}
			}
		case .Copy_Out:
			txt := len(d.output) > 0 ? d.output : d.diff_text
			if len(txt) > 0 {
				diri_os_clipboard_set(raw_data(txt), i32(len(txt)))
				g_tool_copy_flash = {h.msg_idx, h.step_idx, .Copy_Out, app.elapsed_sec + 1.2}
			}
		case .Open_File:
			if len(d.file_path) > 0 {
				target := d.file_path
				if h.line_start > 0 do target = fmt.tprintf("%s:%d", d.file_path, h.line_start)
				_ = file_link_open(app, target, cwd)
			}
		case .Open_Changes:
			if len(cwd) > 0 do diff_view_open_changes_file(app, cwd, d.file_path)
		case .Open_Url:
			if len(d.url) > 0 do page_link_open(app, d.url, 0, false)
		}
		return true
	}
	return false
}

// ── Syntax & color helpers ───────────────────────────────────────────────────

td_syn_color :: proc(th: ^Theme, k: Syn_Class, plain: Color) -> Color {
	switch k {
	case .Plain:               return plain
	case .Keyword:             return theme_tok(th, .Kw)
	case .Type:                return theme_tok(th, .Typ)
	case .Func:                return theme_tok(th, .Fn)
	case .String:              return theme_tok(th, .Str)
	case .Comment:             return th.text_muted
	case .Number, .Constant:   return theme_tok(th, .Num)
	case .Attr:                return theme_tok(th, .Typ)
	case .Tag:                 return theme_tok(th, .Tag)
	case .Heading:             return theme_tok(th, .Kw)
	}
	return plain
}

@(private = "file")
td_detect_output_lang :: proc(d: Tool_Detail, lines: []string) -> Syn_Lang {
	if len(lines) == 0 do return .None
	if d.kind == .Read && len(d.file_path) > 0 {
		if l := syn_lang_for_path(d.file_path); l != .None do return l
	}
	first := strings.trim_space(lines[0])
	if len(first) == 0 do return .None
	if first[0] == '{' {
		if first == "{}" || strings.index_byte(first, '"') >= 0 || (len(lines) >= 2 && strings.index_byte(lines[1], '"') >= 0 && strings.index_byte(lines[1], ':') >= 0) {
			return .Json
		}
	}
	if first[0] == '[' {
		if first == "[]" || strings.index_byte(first, '{') >= 0 || strings.index_byte(first, '"') >= 0 || (len(lines) >= 2 && (strings.has_prefix(strings.trim_space(lines[1]), "{") || strings.has_prefix(strings.trim_space(lines[1]), "\""))) {
			return .Json
		}
	}
	if strings.has_prefix(first, "#!") && strings.contains(first, "sh") do return .Shell
	return .None
}

td_draw_syn_line :: proc(dl: ^Draw_List, text: string, lang: Syn_Lang, state: Syn_State, x, baseline, pt, max_w: f32, plain: Color, th: ^Theme) -> Syn_State {
	if len(text) == 0 || max_w <= 4 do return state
	old_clip := clip_push(dl, Rect{x, baseline - pt * 1.25, max_w, pt * 1.75})
	defer dl.clip = old_clip
	if lang == .None {
		draw_text_ellipsized(dl, text, x, Rect{x, baseline - pt, max_w, pt * 1.4}, max_w, pt, plain, .Mono)
		return state
	}
	spans := make([dynamic]Syn_Span, 0, 16, context.temp_allocator)
	next_state := syn_tokenize_line(lang, text, state, &spans)
	cx := x
	pos := 0
	limit := x + max_w
	for sp in spans {
		s := int(sp.start)
		e := min(len(text), s + int(sp.len))
		if s > pos && cx < limit {
			cx += draw_text(dl, text[pos:s], cx, baseline, pt, plain, .Mono)
		}
		if e > s && cx < limit {
			col := td_syn_color(th, sp.class, plain)
			cx += draw_text(dl, text[s:e], cx, baseline, pt, col, .Mono)
		}
		pos = max(pos, e)
	}
	if pos < len(text) && cx < limit {
		draw_text(dl, text[pos:], cx, baseline, pt, plain, .Mono)
	}
	return next_state
}

// Draws a line with case-insensitive highlight pills around every match of `pat`.
@(private = "file")
td_draw_search_line :: proc(dl: ^Draw_List, text, pat: string, x, top, lh, pt, max_w: f32, plain: Color, th: ^Theme) {
	old_clip := clip_push(dl, Rect{x, top, max_w, lh})
	defer dl.clip = old_clip
	bl := top + lh * 0.5 + pt * 0.35
	if len(pat) == 0 || len(pat) > 80 {
		draw_text_ellipsized(dl, text, x, Rect{x, top, max_w, lh}, max_w, pt, plain, .Mono)
		return
	}
	low_t := strings.to_lower(text, context.temp_allocator)
	low_p := strings.to_lower(pat, context.temp_allocator)
	if len(low_t) != len(text) || strings.index(low_t, low_p) < 0 {
		draw_text_ellipsized(dl, text, x, Rect{x, top, max_w, lh}, max_w, pt, plain, .Mono)
		return
	}
	hi_bg := th.dark ? Color{0.92, 0.72, 0.28, 0.22} : Color{0.85, 0.60, 0.08, 0.20}
	cx := x
	pos := 0
	limit := x + max_w
	matches := 0
	for pos < len(text) && cx < limit && matches < 8 {
		idx := strings.index(low_t[pos:], low_p)
		if idx < 0 do break
		ms := pos + idx
		me := min(len(text), ms + len(pat))
		if ms > pos {
			cx += draw_text(dl, text[pos:ms], cx, bl, pt, plain, .Mono)
		}
		if me > ms && cx < limit {
			mw := measure_text(text[ms:me], pt, .Mono)
			draw_rect(dl, Rect{cx - 1, top + 1, min(mw + 2, limit - cx), lh - 2}, hi_bg, 3.0)
			cx += draw_text(dl, text[ms:me], cx, bl, pt, th.text, .Mono)
		}
		pos = me
		matches += 1
	}
	if pos < len(text) && cx < limit {
		draw_text(dl, text[pos:], cx, bl, pt, plain, .Mono)
	}
}

td_rel_path :: proc(path, cwd: string) -> string {
	if len(path) == 0 do return ""
	if len(cwd) > 0 && strings.has_prefix(path, cwd) {
		rest := path[len(cwd):]
		if len(rest) > 0 && rest[0] == '/' do return rest[1:]
	}
	return path
}

@(private = "file")
td_err_color :: proc(th: ^Theme) -> Color {
	if th.dark do return rgba_hex(0xE07A7C)
	return rgba_hex(0xB4474A)
}

td_diff_bg :: proc(th: ^Theme, kind: Tool_Diff_Line_Kind) -> Color {
	#partial switch kind {
	case .Add:
		return th.dark ? Color{0.22, 0.56, 0.34, 0.16} : Color{0.18, 0.58, 0.32, 0.12}
	case .Del:
		return th.dark ? Color{0.76, 0.28, 0.30, 0.16} : Color{0.72, 0.24, 0.26, 0.11}
	}
	return Color{}
}

// Quiet thin scroll thumb on the right edge of a scrollable drawer body.
@(private = "file")
td_draw_scroll_thumb :: proc(dl: ^Draw_List, body_r: Rect, offset, content_h: f32, th: ^Theme) {
	if content_h <= body_r.h + 1.0 do return
	max_s := content_h - body_r.h
	frac := clamp(body_r.h / content_h, 0.15, 0.9)
	thumb_h := max(18.0, (body_r.h - 8.0) * frac)
	ty := body_r.y + 4.0 + (body_r.h - 8.0 - thumb_h) * clamp(offset / max_s, 0.0, 1.0)
	col := th.text_muted
	col[3] = 0.32
	draw_rect(dl, Rect{body_r.x + body_r.w - 6.0, ty, 3.0, thumb_h}, col, 1.5)
}

// Tool-returned images strip (clickable thumbnails wired into attachment_zoom.odin).
@(private = "file")
td_images_height :: proc(imgs: []string) -> f32 {
	if len(imgs) == 0 do return 0
	return TOOL_THUMB_H + TOOL_DRAWER_PAD_Y * 2
}

@(private = "file")
td_draw_images :: proc(dl: ^Draw_List, imgs: []string, x, y, max_w: f32, zoom_base: u64, th: ^Theme) -> f32 {
	if len(imgs) == 0 do return 0
	tx := x
	ty := y + TOOL_DRAWER_PAD_Y
	for p, ii in imgs {
		vid := attachment_is_video(p)
		if tx + TOOL_THUMB_W > x + max_w + 1.0 do break
		dr := Rect{tx, ty, TOOL_THUMB_W, TOOL_THUMB_H}
		draw_rect(dl, dr, th.surfaces[2], TOOL_THUMB_R)
		if audio_is(p) {
			if !audio_tile_draw(dl, dr, dr, p, TOOL_THUMB_R, th.text_secondary, th) do draw_ui_icon(dl, .Volume_Max, dr.x + dr.w * 0.5, dr.y + dr.h * 0.5, 16.0, th.text_muted)
			draw_rect(dl, dr, Color{0, 0, 0, 0}, TOOL_THUMB_R, th.border, 1.0)
			tx += TOOL_THUMB_W + TOOL_THUMB_GAP
			continue
		}
		lifted := zoom_thumb(dl, dr, p, zoom_base | u64(ii), true, TOOL_THUMB_R, is_video = vid)
		if !lifted {
			cbuf: [1024]u8
			if len(p) < len(cbuf) {
				copy(cbuf[:], p)
				cbuf[len(p)] = 0
				iw, ih, u0, v0, u1, v1: f32
				if diri_os_image_slot(cstring(&cbuf[0]), &iw, &ih, &u0, &v0, &u1, &v1) == 1 {
					cu0, cv0, cu1, cv1 := cover_uv(iw, ih, u0, v0, u1, v1)
					draw_image_rect(dl, dr, cu0, cv0, cu1, cv1, TOOL_THUMB_R)
				} else if !vid {
					draw_ui_icon(dl, .File_06, dr.x + dr.w * 0.5, dr.y + dr.h * 0.5, 16.0, th.text_muted)
				}
				if vid do zoom_draw_play_badge(dl, dr, false)
			}
		}
		draw_rect(dl, dr, Color{0, 0, 0, 0}, TOOL_THUMB_R, th.border, 1.0)
		tx += TOOL_THUMB_W + TOOL_THUMB_GAP
	}
	return TOOL_THUMB_H + TOOL_DRAWER_PAD_Y * 2
}

// ── Measurement ──────────────────────────────────────────────────────────────

@(private = "file")
td_wrap_prose :: proc(text: string, w, pt: f32, max_lines: int) -> []string {
	out := make([dynamic]string, 0, min(max_lines, 16), context.temp_allocator)
	paras := strings.split_lines(text, context.temp_allocator)
	for p in paras {
		rest := strings.trim_space(p)
		if len(rest) == 0 {
			if len(out) > 0 && len(out) < max_lines do append(&out, "")
			continue
		}
		for len(rest) > 0 && len(out) < max_lines {
			if measure_text(rest, pt) <= w {
				append(&out, rest)
				break
			}
			cut := -1
			for i := 0; i < len(rest); i += 1 {
				if rest[i] != ' ' do continue
				if measure_text(rest[:i], pt) > w do break
				cut = i
			}
			if cut <= 0 {
				k := len(rest)
				for k > 1 && measure_text(rest[:k], pt) > w {
					k -= 1
					for k > 0 && (rest[k] & 0xC0) == 0x80 do k -= 1
				}
				cut = max(1, k)
				append(&out, rest[:cut])
				rest = rest[cut:]
			} else {
				append(&out, rest[:cut])
				rest = strings.trim_left_space(rest[cut + 1:])
			}
		}
		if len(out) >= max_lines do break
	}
	return out[:]
}

tool_drawer_measure :: proc(d: Tool_Detail, w: f32, sp: Wl_Spec) -> f32 {
	if !tool_detail_has_body(d) do return 0
	inner_w := max(80.0, w - TOOL_DRAWER_PAD_X * 2)
	img_h := td_images_height(step_media_shown(d))
	switch d.kind {
	case .Thinking:
		lines := td_wrap_prose(d.output, inner_w - 10, sp.a_pt, TOOL_DRAWER_MAX_THINK)
		if len(lines) == 0 do return 0
		return f32(len(lines)) * sp.a_lh + 8.0

	case .Edit:
		h := TOOL_DRAWER_HEAD_H
		diff := tool_build_diff_lines(d.old_text, d.new_text, d.diff_text, context.temp_allocator)
		if len(diff) > 0 {
			vis := min(len(diff), TOOL_DRAWER_MAX_DIFF)
			h += 1.0 + TOOL_DRAWER_PAD_Y * 2 + f32(vis) * TOOL_DRAWER_LINE_H
			if len(diff) > TOOL_DRAWER_MAX_DIFF do h += 1.0 + TOOL_DRAWER_FOOT_H
		} else if len(d.output) > 0 {
			ol := strings.split_lines(d.output, context.temp_allocator)
			vis := min(len(ol), TOOL_DRAWER_MAX_OUT)
			h += 1.0 + TOOL_DRAWER_PAD_Y * 2 + f32(vis) * TOOL_DRAWER_LINE_H
		}
		if img_h > 0 do h += 1.0 + img_h
		return h + 4.0

	case .Read:
		h := TOOL_DRAWER_HEAD_H
		if img_h > 0 do h += 1.0 + img_h
		if len(d.output) > 0 {
			ol := strings.split_lines(d.output, context.temp_allocator)
			vis := min(len(ol), TOOL_DRAWER_MAX_READ)
			h += 1.0 + TOOL_DRAWER_PAD_Y * 2 + f32(vis) * TOOL_DRAWER_LINE_H
			if len(ol) > TOOL_DRAWER_MAX_READ || d.output_truncated do h += 1.0 + TOOL_DRAWER_FOOT_H
		}
		return h + 4.0

	case .Search:
		h := TOOL_DRAWER_HEAD_H
		if len(d.output) > 0 {
			ol := strings.split_lines(d.output, context.temp_allocator)
			vis := min(len(ol), TOOL_DRAWER_MAX_OUT)
			h += 1.0 + TOOL_DRAWER_PAD_Y * 2 + f32(vis) * TOOL_DRAWER_LINE_H
			if len(ol) > TOOL_DRAWER_MAX_OUT do h += 1.0 + TOOL_DRAWER_FOOT_H
		}
		return h + 4.0

	case .Command, .Web, .Other, .Unknown, .Narration:
		h: f32 = 0
		has_cmd := len(d.command) > 0 || len(d.url) > 0 || len(d.pattern) > 0
		if has_cmd {
			cmd_lines := strings.split_lines(len(d.command) > 0 ? d.command : (len(d.url) > 0 ? d.url : d.pattern), context.temp_allocator)
			cl := clamp(len(cmd_lines), 1, 5)
			h += max(TOOL_DRAWER_HEAD_H, TOOL_DRAWER_PAD_Y * 2 + f32(cl) * TOOL_DRAWER_LINE_H)
		}
		if img_h > 0 {
			if has_cmd do h += 1.0
			h += img_h
		}
		ol: []string
		if len(d.output) > 0 do ol = strings.split_lines(d.output, context.temp_allocator)
		if len(ol) > 0 || d.status == .Running || d.status == .Failed {
			if has_cmd || img_h > 0 do h += 1.0
			vis := len(ol) > 0 ? min(len(ol), TOOL_DRAWER_MAX_OUT) : 1
			extra: f32 = d.output_truncated ? TOOL_DRAWER_LINE_H : 0
			h += TOOL_DRAWER_PAD_Y * 2 + f32(vis) * TOOL_DRAWER_LINE_H + extra
		}
		has_foot := d.has_exit || d.status == .Running || len(ol) >= 2 || d.output_truncated
		if has_foot do h += 1.0 + TOOL_DRAWER_FOOT_H
		return h > 0 ? h + 4.0 : 0
	}
	return 0
}

// ── Drawing ──────────────────────────────────────────────────────────────────

td_draw_action_link :: proc(dl: ^Draw_List, label: string, right_x, cy, h, pt: f32, th: ^Theme, mx, my: f32, blocked: bool, clip: Rect, hit: Tool_Drawer_Hit) -> f32 {
	tw := measure_text(label, pt)
	bw := tw + 12.0
	r := Rect{right_x - bw, cy + (h - 20.0) * 0.5, bw, 20.0}
	hov := !blocked && rect_contains(r, mx, my) && rect_contains(clip, mx, my)
	if hov do draw_rect(dl, r, th.hover_fill, 4.0)
	col := hov ? th.text : th.text_muted
	draw_text(dl, label, r.x + 6.0, r.y + r.h * 0.5 + pt * 0.35, pt, col)
	hh := hit
	hh.r = r
	td_push_hit(hh, clip)
	return r.x - 4.0
}

td_draw_copy_btn :: proc(dl: ^Draw_List, right_x, cy, h: f32, th: ^Theme, mx, my: f32, blocked: bool, clip: Rect, hit: Tool_Drawer_Hit, now_s: f64) -> f32 {
	r := Rect{right_x - 22.0, cy + (h - 20.0) * 0.5, 22.0, 20.0}
	hov := !blocked && rect_contains(r, mx, my) && rect_contains(clip, mx, my)
	flashed := g_tool_copy_flash.msg_idx == hit.msg_idx && g_tool_copy_flash.step_idx == hit.step_idx &&
		g_tool_copy_flash.kind == hit.kind && now_s < g_tool_copy_flash.until_s
	if hov do draw_rect(dl, r, th.hover_fill, 4.0)
	green, _ := wl_counts_colors(th)
	col := flashed ? green : (hov ? th.text : th.text_muted)
	draw_ui_icon(dl, flashed ? .Check : .Copy_01, r.x + r.w * 0.5, r.y + r.h * 0.5, 11.0, col)
	hh := hit
	hh.r = r
	td_push_hit(hh, clip)
	return r.x - 4.0
}

tool_drawer_draw :: proc(
	dl: ^Draw_List,
	r: Rect,
	d: Tool_Detail,
	thread_id: string,
	cwd: string,
	sp: Wl_Spec,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	clip: Rect,
	now_s: f64,
) {
	if r.h <= 4 || r.w <= 40 || !tool_detail_has_body(d) do return
	code_pt := max(10.5, sp.a_pt - 0.5)
	cap_pt := max(10.0, sp.a_pt - 1.0)
	base_hit := Tool_Drawer_Hit{thread_id = thread_id, msg_idx = d.msg_idx, step_idx = d.step_idx, line_start = d.line_start}
	skey := td_scroll_key(thread_id, d.msg_idx, d.step_idx)
	zoom_base := ZOOM_KEY_TOOL | ((skey & 0x0FFF_FFFF_FFFF) << 8)

	// Thinking trace: quiet left-ruled prose, no heavy card border.
	if d.kind == .Thinking {
		draw_rect(dl, Rect{r.x + 2, r.y + 3, 2, r.h - 6}, th.border, 1.0)
		lines := td_wrap_prose(d.output, max(60.0, r.w - 16.0), sp.a_pt, TOOL_DRAWER_MAX_THINK)
		ty := r.y + 3.0
		for ln in lines {
			if ty + sp.a_lh >= clip.y - 4 && ty <= clip.y + clip.h + 4 {
				draw_text(dl, ln, r.x + 12.0, ty + sp.a_lh * 0.5 + sp.a_pt * 0.35, sp.a_pt, th.text_secondary)
			}
			ty += sp.a_lh
		}
		return
	}

	// Quiet flat hairline well (no nested card shadows or glows).
	box := Rect{r.x, r.y + 2.0, r.w, r.h - 4.0}
	draw_rect(dl, box, th.surfaces[1], 7.0, th.border, 1.0)
	box_clip := Rect{
		max(box.x, clip.x), max(box.y, clip.y),
		max(0, min(box.x + box.w, clip.x + clip.w) - max(box.x, clip.x)),
		max(0, min(box.y + box.h, clip.y + clip.h) - max(box.y, clip.y)),
	}
	old_clip := clip_push(dl, box_clip)
	defer dl.clip = old_clip

	y := box.y
	inner_x := box.x + TOOL_DRAWER_PAD_X
	inner_w := max(40.0, box.w - TOOL_DRAWER_PAD_X * 2)

	#partial switch d.kind {
	case .Edit:
		rx := box.x + box.w - 6.0
		if len(cwd) > 0 {
			h_chg := base_hit; h_chg.kind = .Open_Changes
			rx = td_draw_action_link(dl, "Changes", rx, y, TOOL_DRAWER_HEAD_H, cap_pt, th, mx, my, blocked, clip, h_chg)
		}
		if len(d.file_path) > 0 {
			h_open := base_hit; h_open.kind = .Open_File
			rx = td_draw_action_link(dl, "Open", rx, y, TOOL_DRAWER_HEAD_H, cap_pt, th, mx, my, blocked, clip, h_open)
		}
		rel := td_rel_path(d.file_path, cwd)
		if len(rel) == 0 do rel = "File change"
		bl := y + TOOL_DRAWER_HEAD_H * 0.5 + cap_pt * 0.35
		path_w := max(40.0, rx - inner_x - 8.0)
		hclip := clip_push(dl, rect_intersect(Rect{inner_x, y, path_w, TOOL_DRAWER_HEAD_H}, box_clip))
		if measure_text(rel, cap_pt, .Mono) > path_w {
			draw_text_ellipsized(dl, rel, inner_x, Rect{inner_x, y, path_w, TOOL_DRAWER_HEAD_H}, path_w, cap_pt, th.text, .Mono)
		} else {
			dir, base := "", rel
			if sl := strings.last_index_byte(rel, '/'); sl >= 0 do dir, base = rel[:sl + 1], rel[sl + 1:]
			tx := inner_x
			if len(dir) > 0 do tx += draw_text(dl, dir, tx, bl, cap_pt, th.text_muted, .Mono)
			tx += draw_text(dl, base, tx, bl, cap_pt, th.text, .Mono)
			if (d.add > 0 || d.del > 0) && tx + 36 < inner_x + path_w {
				green, red := wl_counts_colors(th)
				tx += 8.0
				if d.add > 0 do tx += draw_text(dl, fmt.tprintf("+%d", d.add), tx, bl, cap_pt, green, .Mono) + 5.0
				if d.del > 0 do draw_text(dl, fmt.tprintf("−%d", d.del), tx, bl, cap_pt, red, .Mono)
			}
		}
		dl.clip = hclip
		y += TOOL_DRAWER_HEAD_H

		diff := tool_build_diff_lines(d.old_text, d.new_text, d.diff_text, context.temp_allocator)
		if len(diff) > 0 {
			draw_rect(dl, Rect{box.x + 1, y, box.w - 2, 1}, th.border)
			y += 1.0
			total := min(len(diff), TOOL_DRAWER_CAP_LINES)
			vis := min(total, TOOL_DRAWER_MAX_DIFF)
			body_h := TOOL_DRAWER_PAD_Y * 2 + f32(vis) * TOOL_DRAWER_LINE_H
			content_h := TOOL_DRAWER_PAD_Y * 2 + f32(total) * TOOL_DRAWER_LINE_H
			max_s := max(0.0, content_h - body_h)
			slot := td_scroll_slot(skey, false, total)
			slot.max_scroll = max_s
			slot.offset = clamp(slot.offset, 0.0, max_s)
			body_r := Rect{box.x + 1, y, box.w - 2, body_h}
			td_push_scroll_hit(skey, body_r, box_clip, max_s)

			bclip := clip_push(dl, rect_intersect(Rect{body_r.x, body_r.y + 4.0, body_r.w, max(0.0, body_r.h - 8.0)}, box_clip))
			lang := syn_lang_for_path(d.file_path)
			state := Syn_State.None
			green, red := wl_counts_colors(th)
			num_w: f32 = 30.0
			sign_w: f32 = 12.0
			ly := y + TOOL_DRAWER_PAD_Y - slot.offset
			for i in 0 ..< total {
				dl_ln := diff[i]
				if ly + TOOL_DRAWER_LINE_H >= body_r.y - 2 && ly <= body_r.y + body_r.h + 2 {
					if bg := td_diff_bg(th, dl_ln.kind); bg[3] > 0 {
						draw_rect(dl, Rect{box.x + 1, ly, box.w - 2, TOOL_DRAWER_LINE_H}, bg)
					}
					lbl := ly + TOOL_DRAWER_LINE_H * 0.5 + code_pt * 0.35
					if dl_ln.kind == .Hunk {
						draw_text_ellipsized(dl, dl_ln.text, inner_x, Rect{inner_x, ly, inner_w, TOOL_DRAWER_LINE_H}, inner_w, cap_pt, th.text_muted, .Mono)
					} else {
						lno := dl_ln.kind == .Del ? dl_ln.old_no : (dl_ln.new_no > 0 ? dl_ln.new_no : dl_ln.old_no)
						if lno > 0 {
							ns := fmt.tprintf("%d", lno)
							nw := measure_text(ns, cap_pt, .Mono)
							draw_text(dl, ns, inner_x + num_w - 6.0 - nw, lbl, cap_pt, th.text_muted, .Mono)
						}
						switch dl_ln.kind {
						case .Add:     draw_text(dl, "+", inner_x + num_w, lbl, code_pt, green, .Mono)
						case .Del:     draw_text(dl, "−", inner_x + num_w, lbl, code_pt, red, .Mono)
						case .Context, .Hunk:
						}
						code_x := inner_x + num_w + sign_w
						code_w := max(40.0, inner_x + inner_w - code_x - (max_s > 0 ? 8.0 : 0.0))
						state = td_draw_syn_line(dl, dl_ln.text, lang, state, code_x, lbl, code_pt, code_w, th.text, th)
					}
				}
				ly += TOOL_DRAWER_LINE_H
			}
			td_draw_scroll_thumb(dl, body_r, slot.offset, content_h, th)
			dl.clip = bclip
			y += body_h
			if total > TOOL_DRAWER_MAX_DIFF {
				draw_rect(dl, Rect{box.x + 1, y, box.w - 2, 1}, th.border)
				y += 1.0
				fbl := y + TOOL_DRAWER_FOOT_H * 0.5 + cap_pt * 0.35
				draw_text(dl, fmt.tprintf("%d lines", total), inner_x, fbl, cap_pt, th.text_muted)
				y += TOOL_DRAWER_FOOT_H
			}
		}
		if len(d.images) > 0 {
			draw_rect(dl, Rect{box.x + 1, y, box.w - 2, 1}, th.border)
			y += 1.0
			y += td_draw_images(dl, step_media_shown(d), inner_x, y, inner_w, zoom_base, th)
		}

	case .Read:
		rx := box.x + box.w - 6.0
		if len(d.file_path) > 0 {
			h_open := base_hit; h_open.kind = .Open_File
			rx = td_draw_action_link(dl, "Open", rx, y, TOOL_DRAWER_HEAD_H, cap_pt, th, mx, my, blocked, clip, h_open)
		}
		rel := td_rel_path(d.file_path, cwd)
		bl := y + TOOL_DRAWER_HEAD_H * 0.5 + cap_pt * 0.35
		path_w := max(40.0, rx - inner_x - 8.0)
		hclip := clip_push(dl, rect_intersect(Rect{inner_x, y, path_w, TOOL_DRAWER_HEAD_H}, box_clip))
		if len(rel) > 0 {
			if measure_text(rel, cap_pt, .Mono) > path_w {
				draw_text_ellipsized(dl, rel, inner_x, Rect{inner_x, y, path_w, TOOL_DRAWER_HEAD_H}, path_w, cap_pt, th.text, .Mono)
			} else {
				tx := inner_x
				dir, base := "", rel
				if sl := strings.last_index_byte(rel, '/'); sl >= 0 do dir, base = rel[:sl + 1], rel[sl + 1:]
				if len(dir) > 0 do tx += draw_text(dl, dir, tx, bl, cap_pt, th.text_muted, .Mono)
				tx += draw_text(dl, base, tx, bl, cap_pt, th.text, .Mono)
				if d.line_start > 0 {
					rng := d.line_end > d.line_start ? fmt.tprintf("  L%d–%d", d.line_start, d.line_end) : fmt.tprintf("  L%d", d.line_start)
					draw_text(dl, rng, tx, bl, cap_pt, th.text_muted, .Mono)
				}
			}
		}
		dl.clip = hclip
		y += TOOL_DRAWER_HEAD_H
		if len(d.images) > 0 {
			draw_rect(dl, Rect{box.x + 1, y, box.w - 2, 1}, th.border)
			y += 1.0
			y += td_draw_images(dl, step_media_shown(d), inner_x, y, inner_w, zoom_base, th)
		}
		if len(d.output) > 0 {
			draw_rect(dl, Rect{box.x + 1, y, box.w - 2, 1}, th.border)
			y += 1.0
			ol := strings.split_lines(d.output, context.temp_allocator)
			total := min(len(ol), TOOL_DRAWER_CAP_LINES)
			vis := min(total, TOOL_DRAWER_MAX_READ)
			body_h := TOOL_DRAWER_PAD_Y * 2 + f32(vis) * TOOL_DRAWER_LINE_H
			content_h := TOOL_DRAWER_PAD_Y * 2 + f32(total) * TOOL_DRAWER_LINE_H
			max_s := max(0.0, content_h - body_h)
			slot := td_scroll_slot(skey, false, total)
			slot.max_scroll = max_s
			slot.offset = clamp(slot.offset, 0.0, max_s)
			body_r := Rect{box.x + 1, y, box.w - 2, body_h}
			td_push_scroll_hit(skey, body_r, box_clip, max_s)

			bclip := clip_push(dl, rect_intersect(Rect{body_r.x, body_r.y + 4.0, body_r.w, max(0.0, body_r.h - 8.0)}, box_clip))
			lang := syn_lang_for_path(d.file_path)
			state := Syn_State.None
			start_no := d.line_start > 0 ? d.line_start : 1
			num_w: f32 = 34.0
			ly := y + TOOL_DRAWER_PAD_Y - slot.offset
			for i in 0 ..< total {
				if ly + TOOL_DRAWER_LINE_H >= body_r.y - 2 && ly <= body_r.y + body_r.h + 2 {
					lbl := ly + TOOL_DRAWER_LINE_H * 0.5 + code_pt * 0.35
					ns := fmt.tprintf("%d", start_no + i32(i))
					nw := measure_text(ns, cap_pt, .Mono)
					draw_text(dl, ns, inner_x + num_w - 8.0 - nw, lbl, cap_pt, th.text_muted, .Mono)
					state = td_draw_syn_line(dl, ol[i], lang, state, inner_x + num_w, lbl, code_pt, max(40.0, inner_w - num_w - (max_s > 0 ? 8.0 : 0.0)), th.text_secondary, th)
				}
				ly += TOOL_DRAWER_LINE_H
			}
			td_draw_scroll_thumb(dl, body_r, slot.offset, content_h, th)
			dl.clip = bclip
			y += body_h
			if total > TOOL_DRAWER_MAX_READ || d.output_truncated {
				draw_rect(dl, Rect{box.x + 1, y, box.w - 2, 1}, th.border)
				y += 1.0
				fbl := y + TOOL_DRAWER_FOOT_H * 0.5 + cap_pt * 0.35
				note := total > TOOL_DRAWER_MAX_READ ? fmt.tprintf("%d lines", total) : "Excerpt trimmed"
				draw_text(dl, note, inner_x, fbl, cap_pt, th.text_muted)
			}
		}

	case .Search:
		bl := y + TOOL_DRAWER_HEAD_H * 0.5 + cap_pt * 0.35
		ol := len(d.output) > 0 ? strings.split_lines(d.output, context.temp_allocator) : nil
		tx := inner_x
		if len(d.pattern) > 0 do tx += draw_text(dl, d.pattern, tx, bl, cap_pt, th.text, .Mono)
		if len(d.file_path) > 0 do tx += draw_text(dl, fmt.tprintf("  in %s", td_rel_path(d.file_path, cwd)), tx, bl, cap_pt, th.text_muted, .Mono)
		if len(ol) > 0 {
			cnt := fmt.tprintf("%d match%s", len(ol), len(ol) == 1 ? "" : "es")
			cw := measure_text(cnt, cap_pt)
			draw_text(dl, cnt, box.x + box.w - TOOL_DRAWER_PAD_X - cw, bl, cap_pt, th.text_muted)
		}
		y += TOOL_DRAWER_HEAD_H
		if len(ol) > 0 {
			draw_rect(dl, Rect{box.x + 1, y, box.w - 2, 1}, th.border)
			y += 1.0
			total := min(len(ol), TOOL_DRAWER_CAP_LINES)
			vis := min(total, TOOL_DRAWER_MAX_OUT)
			body_h := TOOL_DRAWER_PAD_Y * 2 + f32(vis) * TOOL_DRAWER_LINE_H
			content_h := TOOL_DRAWER_PAD_Y * 2 + f32(total) * TOOL_DRAWER_LINE_H
			max_s := max(0.0, content_h - body_h)
			slot := td_scroll_slot(skey, false, total)
			slot.max_scroll = max_s
			slot.offset = clamp(slot.offset, 0.0, max_s)
			body_r := Rect{box.x + 1, y, box.w - 2, body_h}
			td_push_scroll_hit(skey, body_r, box_clip, max_s)

			bclip := clip_push(dl, rect_intersect(Rect{body_r.x, body_r.y + 4.0, body_r.w, max(0.0, body_r.h - 8.0)}, box_clip))
			ly := y + TOOL_DRAWER_PAD_Y - slot.offset
			for i in 0 ..< total {
				if ly + TOOL_DRAWER_LINE_H >= body_r.y - 2 && ly <= body_r.y + body_r.h + 2 {
					td_draw_search_line(dl, ol[i], d.pattern, inner_x, ly, TOOL_DRAWER_LINE_H, code_pt, inner_w - (max_s > 0 ? 8.0 : 0.0), th.text_secondary, th)
				}
				ly += TOOL_DRAWER_LINE_H
			}
			td_draw_scroll_thumb(dl, body_r, slot.offset, content_h, th)
			dl.clip = bclip
			y += body_h
			if total > TOOL_DRAWER_MAX_OUT {
				draw_rect(dl, Rect{box.x + 1, y, box.w - 2, 1}, th.border)
				y += 1.0
				fbl := y + TOOL_DRAWER_FOOT_H * 0.5 + cap_pt * 0.35
				draw_text(dl, fmt.tprintf("%d matches", total), inner_x, fbl, cap_pt, th.text_muted)
			}
		}

	case .Command, .Web, .Other, .Unknown, .Narration:
		cmd_src := len(d.command) > 0 ? d.command : (len(d.url) > 0 ? d.url : d.pattern)
		if len(cmd_src) > 0 {
			cmd_lines := strings.split_lines(cmd_src, context.temp_allocator)
			cl := clamp(len(cmd_lines), 1, 5)
			hdr_h := max(TOOL_DRAWER_HEAD_H, TOOL_DRAWER_PAD_Y * 2 + f32(cl) * TOOL_DRAWER_LINE_H)
			rx := box.x + box.w - 6.0
			if d.kind == .Web && len(d.url) > 0 {
				h_url := base_hit; h_url.kind = .Open_Url
				rx = td_draw_action_link(dl, "Open", rx, y, TOOL_DRAWER_HEAD_H, cap_pt, th, mx, my, blocked, clip, h_url)
			}
			h_cp := base_hit; h_cp.kind = .Copy_Cmd
			rx = td_draw_copy_btn(dl, rx, y, TOOL_DRAWER_HEAD_H, th, mx, my, blocked, clip, h_cp, now_s)

			cmd_lang := d.kind == .Command ? Syn_Lang.Shell : (cmd_src[0] == '{' || cmd_src[0] == '[' ? Syn_Lang.Json : Syn_Lang.None)
			st := Syn_State.None
			cy_line := cl == 1 ? y + (hdr_h - TOOL_DRAWER_LINE_H) * 0.5 : y + TOOL_DRAWER_PAD_Y
			for i in 0 ..< cl {
				lbl := cy_line + TOOL_DRAWER_LINE_H * 0.5 + code_pt * 0.35
				cx := inner_x
				if d.kind == .Command && i == 0 {
					cx += draw_text(dl, "$ ", cx, lbl, code_pt, th.text_muted, .Mono)
				}
				cw := max(40.0, (i == 0 ? rx : box.x + box.w - TOOL_DRAWER_PAD_X) - cx)
				st = td_draw_syn_line(dl, cmd_lines[i], cmd_lang, st, cx, lbl, code_pt, cw, th.text, th)
				cy_line += TOOL_DRAWER_LINE_H
			}
			y += hdr_h
		}

		if len(d.images) > 0 {
			if len(cmd_src) > 0 {
				draw_rect(dl, Rect{box.x + 1, y, box.w - 2, 1}, th.border)
				y += 1.0
			}
			y += td_draw_images(dl, step_media_shown(d), inner_x, y, inner_w, zoom_base, th)
		}

		ol := len(d.output) > 0 ? strings.split_lines(d.output, context.temp_allocator) : nil
		total := min(len(ol), TOOL_DRAWER_CAP_LINES)
		if total > 0 || d.status == .Running || d.status == .Failed {
			if len(cmd_src) > 0 || len(d.images) > 0 {
				draw_rect(dl, Rect{box.x + 1, y, box.w - 2, 1}, th.border)
				y += 1.0
			}
			vis := total > 0 ? min(total, TOOL_DRAWER_MAX_OUT) : 1
			extra: f32 = d.output_truncated ? TOOL_DRAWER_LINE_H : 0
			body_h := TOOL_DRAWER_PAD_Y * 2 + f32(vis) * TOOL_DRAWER_LINE_H + extra
			content_h := TOOL_DRAWER_PAD_Y * 2 + f32(max(1, total)) * TOOL_DRAWER_LINE_H + extra
			max_s := max(0.0, content_h - body_h)
			slot := td_scroll_slot(skey, d.status == .Running, total)
			slot.max_scroll = max_s
			if d.status == .Running && slot.stick_bottom {
				slot.offset = max_s
			}
			slot.seen_lines = total
			slot.offset = clamp(slot.offset, 0.0, max_s)
			body_r := Rect{box.x + 1, y, box.w - 2, body_h}
			td_push_scroll_hit(skey, body_r, box_clip, max_s)

			bclip := clip_push(dl, rect_intersect(Rect{body_r.x, body_r.y + 4.0, body_r.w, max(0.0, body_r.h - 8.0)}, box_clip))
			ly := y + TOOL_DRAWER_PAD_Y - slot.offset
			if d.output_truncated {
				if ly + TOOL_DRAWER_LINE_H >= body_r.y - 2 && ly <= body_r.y + body_r.h + 2 {
					lbl := ly + TOOL_DRAWER_LINE_H * 0.5 + cap_pt * 0.35
					draw_text(dl, "Earlier output trimmed", inner_x, lbl, cap_pt, th.text_muted)
				}
				ly += TOOL_DRAWER_LINE_H
			}
			if total == 0 {
				lbl := ly + TOOL_DRAWER_LINE_H * 0.5 + cap_pt * 0.35
				msg := d.status == .Running ? "Running…" : "No output"
				draw_text(dl, msg, inner_x, lbl, cap_pt, th.text_muted)
			} else {
				out_lang := td_detect_output_lang(d, ol[:total])
				st := Syn_State.None
				for i in 0 ..< total {
					if ly + TOOL_DRAWER_LINE_H >= body_r.y - 2 && ly <= body_r.y + body_r.h + 2 {
						lbl := ly + TOOL_DRAWER_LINE_H * 0.5 + code_pt * 0.35
						st = td_draw_syn_line(dl, ol[i], out_lang, st, inner_x, lbl, code_pt, inner_w - (max_s > 0 ? 8.0 : 0.0), th.text_secondary, th)
					}
					ly += TOOL_DRAWER_LINE_H
				}
			}
			td_draw_scroll_thumb(dl, body_r, slot.offset, content_h, th)
			dl.clip = bclip
			y += body_h
		}

		has_foot := d.has_exit || d.status == .Running || total >= 2 || d.output_truncated
		if has_foot {
			draw_rect(dl, Rect{box.x + 1, y, box.w - 2, 1}, th.border)
			y += 1.0
			fbl := y + TOOL_DRAWER_FOOT_H * 0.5 + cap_pt * 0.35
			fx := inner_x
			if d.status == .Running {
				draw_status_circle(dl, fx + 4.0, y + TOOL_DRAWER_FOOT_H * 0.5, true, th.status_active)
				fx += 12.0
				fx += draw_text(dl, "Streaming", fx, fbl, cap_pt, th.text_secondary) + 10.0
			} else if d.has_exit {
				ec_col := d.exit_code != 0 ? td_err_color(th) : th.text_muted
				fx += draw_text(dl, fmt.tprintf("Exit %d", d.exit_code), fx, fbl, cap_pt, ec_col, .Mono) + 10.0
			}
			if total >= 2 {
				draw_text(dl, fmt.tprintf("%d lines", total), fx, fbl, cap_pt, th.text_muted)
			}
			if len(d.output) > 0 {
				h_out := base_hit; h_out.kind = .Copy_Out
				_ = td_draw_copy_btn(dl, box.x + box.w - 6.0, y, TOOL_DRAWER_FOOT_H, th, mx, my, blocked, clip, h_out, now_s)
			}
		}
	}
}
