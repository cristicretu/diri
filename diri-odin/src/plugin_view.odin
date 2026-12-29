package diri

// Draws the last frame a plugin sent, and answers the pointer from it. What is clicked is what the
// person saw, hover follows the pointer without asking the plugin, and scrolled content moves at once:
// what the plugin drew inside the clip after ui.scroll() shifts with the wheel until its next frame.

import "core:hash/xxhash"
import "core:mem"
import "core:strings"
import "core:time"

PLUGIN_CLIPS       :: 16
PLUGIN_IMAGE_ROOM  :: 8 << 20 // pixels of pictures in view at once: half of what the atlas holds
PLUGIN_DRAW_BUDGET :: 4 * time.Millisecond // of the window's frame; the rest follows in the next one

@(rodata)
PLUGIN_STYLES := [?]Font_Style{.Regular, .Medium, .Semibold, .Mono, .Tabular}

plugin_theme_color :: proc(th: ^Theme, i: int) -> Color {
	switch i {
	case 0:  return th.surfaces[1] // the sheet a tab sits on
	case 1:  return th.surfaces[2]
	case 2:  return th.surfaces[3]
	case 3:  return th.border
	case 4:  return th.border_strong
	case 5:  return th.text
	case 6:  return th.text_secondary
	case 7:  return th.text_muted
	case 8:  return th.focus_ring
	case 9:  return th.status_ready
	case 10: return th.status_waiting
	case 11: return th.dark ? Color{0.93, 0.42, 0.40, 1} : Color{0.78, 0.22, 0.22, 1}
	case 12: return th.hover_fill
	case 13: return th.active_fill
	case 14: return th.primary_bg
	case 15: return th.primary_fg
	// For charts and graphs: eight that stay apart in both themes.
	case 16: return th.dark ? Color{0.44, 0.68, 0.96, 1} : Color{0.15, 0.44, 0.80, 1}
	case 17: return th.dark ? Color{0.42, 0.80, 0.58, 1} : Color{0.14, 0.56, 0.34, 1}
	case 18: return th.dark ? Color{0.92, 0.68, 0.36, 1} : Color{0.76, 0.46, 0.10, 1}
	case 19: return th.dark ? Color{0.82, 0.54, 0.90, 1} : Color{0.56, 0.26, 0.68, 1}
	case 20: return th.dark ? Color{0.92, 0.48, 0.50, 1} : Color{0.76, 0.24, 0.28, 1}
	case 21: return th.dark ? Color{0.38, 0.78, 0.82, 1} : Color{0.10, 0.52, 0.58, 1}
	case 22: return th.dark ? Color{0.86, 0.78, 0.40, 1} : Color{0.62, 0.52, 0.10, 1}
	case 23: return th.dark ? Color{0.68, 0.72, 0.78, 1} : Color{0.40, 0.44, 0.50, 1}
	}
	return th.text
}

plugin_pack_color :: proc(c: Color) -> (v: u32) {
	for x in c do v = v << 8 | u32(clamp(x, 0, 1) * 255 + 0.5)
	return
}

@(private = "file")
unpack :: proc(v: u32) -> Color {
	return {f32(v >> 24) / 255, f32(v >> 16 & 0xff) / 255, f32(v >> 8 & 0xff) / 255, f32(v & 0xff) / 255}
}

// ── Going through a frame: where each command lands and what it is clipped to ─

@(private = "file")
Walk :: struct {
	inst:    ^Plugin_Instance,
	i:       int,
	origin:  [2]f32,
	clip:    Rect,
	clips:   [PLUGIN_CLIPS]Rect,
	depth:   int,
	pending: f32, // how far the scroll area just begun has moved since the frame was drawn
	inside:  int, // clip depth the shift holds in; 0: none
}

@(private = "file")
walk_begin :: proc(inst: ^Plugin_Instance) -> Walk {
	return {inst = inst, origin = {inst.vp.x, inst.vp.y}, clip = inst.vp}
}

@(private = "file")
walk_next :: proc(w: ^Walk) -> (op: ^Plugin_Op, ok: bool) {
	if w.i >= len(w.inst.frame.ops) do return
	op = &w.inst.frame.ops[w.i]
	w.i += 1
	#partial switch op.kind {
	case .Scroll:
		w.pending = scroll_shown(&w.inst.scrolls[op.n]) - op.f[5]
	case .Clip_Push:
		if w.depth < PLUGIN_CLIPS do w.clips[w.depth] = w.clip
		w.depth += 1
		w.clip = rect_intersect(w.clip, op_rect(w, op))
		if w.pending != 0 && w.inside == 0 {
			w.inside = w.depth
			w.origin.y -= w.pending
		}
	case .Clip_Pop:
		if w.depth == 0 do break
		if w.inside == w.depth {
			w.inside = 0
			w.origin.y += w.pending
			w.pending = 0
		}
		w.depth -= 1
		if w.depth < PLUGIN_CLIPS do w.clip = w.clips[w.depth]
	}
	return op, true
}

// The box of a command; for a checkbox, all of what can be clicked.
@(private = "file")
op_rect :: proc(w: ^Walk, op: ^Plugin_Op) -> Rect {
	x, y := w.origin.x + op.f[0], w.origin.y + op.f[1]
	if op.kind == .Checkbox do return {x - 2, y - 4, 20 + op.f[2], 24}
	return {x, y, max(0, op.f[2]), max(0, op.f[3])}
}

@(private = "file")
op_clickable :: proc(op: ^Plugin_Op) -> bool {
	#partial switch op.kind {
	case .Button:                             return !op.on
	case .Tab, .Row, .Checkbox, .Hit, .Input: return true
	}
	return false
}

// The topmost thing at the point that can be clicked. nil: none.
plugin_view_hit :: proc(inst: ^Plugin_Instance, x, y: f32) -> (hit: ^Plugin_Op) {
	w := walk_begin(inst)
	for op in walk_next(&w) {
		if op_clickable(op) && rect_contains(op_rect(&w, op), x, y) && rect_contains(w.clip, x, y) do hit = op
	}
	return
}

// The ids of everything at the point that can be clicked, as the end of a State or Click message.
plugin_view_under :: proc(inst: ^Plugin_Instance, x, y: f32, out: ^[dynamic]u8) {
	n := 0
	w := walk_begin(inst)
	for op in walk_next(&w) {
		if n >= PLUGIN_HOVER_MAX || !op_clickable(op) || !rect_contains(op_rect(&w, op), x, y) || !rect_contains(w.clip, x, y) do continue
		wire_put_str(out, plugin_frame_str(&inst.frame, op.s[0]))
		n += 1
	}
}

// ── Drawing ──────────────────────────────────────────────────────────────────

// The ids under the pointer go to `under`. True: there was no time for all of it.
plugin_view_draw :: proc(dl: ^Draw_List, inst: ^Plugin_Instance, th: ^Theme, mx, my: f32, focused: bool, dt: f32, ime: ^[4]f32, under: ^[dynamic]u8) -> (cut: bool, anim: bool) {
	begun := time.tick_now()
	f := &inst.frame
	old := clip_push(dl, inst.vp)
	defer dl.clip = old
	base := dl.clip
	inst.cursor = rect_contains(inst.vp, mx, my) && f.head.cursor >= 0 ? Cursor_Kind(f.head.cursor) : .Arrow
	inst.scroll_n = 0
	hovers := 0
	item_at := [2]f32{mx, my} // the pointer, while it is on something that can be clicked
	if !rect_contains(inst.vp, mx, my) || plugin_view_hit(inst, mx, my) == nil do item_at = -1e9
	image_room := f32(PLUGIN_IMAGE_ROOM)

	// If the plugin draws a full-width top toolbar above a divider (e.g. GitHub Inbox y=44),
	// paint the active OS skin's sub-toolbar strip behind it so plugins feel 100% native.
	if theme_skin(th).chrome_material != .Flat {
		bar_h: f32 = 0
		scan := walk_begin(inst)
		for sop in walk_next(&scan) {
			sr := op_rect(&scan, sop)
			y_rel := sr.y - inst.vp.y
			if (sop.kind == .Divider || (sop.kind == .Rect && sr.h <= 1.5)) && y_rel >= 32 && y_rel <= 56 && sr.w >= inst.vp.w * 0.75 {
				bar_h = y_rel + 1.0
				break
			}
		}
		if bar_h > 0 {
			_ = skin_draw_toolbar_strip(dl, Rect{inst.vp.x, inst.vp.y, inst.vp.w, bar_h}, th)
		}
	}

	sel_row_r: Rect
	full_row_gloss := skin_has_classic_selection(th)
	w := walk_begin(inst)
	for op in walk_next(&w) {
		dl.clip = rect_intersect(base, w.clip)
		if dl.clip.w <= 0 || dl.clip.h <= 0 do dl.clip = {0, 0, -1, -1}
		r := op_rect(&w, op)
		hov := op_clickable(op) && rect_contains(r, mx, my) && rect_contains(w.clip, mx, my)
		if hov {
			inst.cursor = op.kind == .Input ? .IBeam : .Pointer
			if hovers < PLUGIN_HOVER_MAX do wire_put_str(under, plugin_frame_str(f, op.s[0]))
			hovers += 1
		}
		switch op.kind {
		case .Rect:
			draw_rect(dl, r, unpack(op.c[0]), op.f[4], unpack(op.c[1]), op.f[5])
		case .Line:
			o, width := w.origin, clamp(op.f[4], 0.5, 16)
			draw_line_piece(dl, o + {op.f[0], op.f[1]}, o + {op.f[2], op.f[3]}, width, width, 0, 0, 0, op.c[0] != 0 ? unpack(op.c[0]) : th.border_strong)
		case .Curve:
			draw_curve(dl, w.origin, op, op.c[0] != 0 ? unpack(op.c[0]) : th.border_strong)
		case .Text:
			max_w := op.f[2] > 0 ? op.f[2] : max(0, inst.vp.w - op.f[0])
			pt := op.f[3]
			box := Rect{r.x, r.y, max_w, pt * 1.45}
			text, col, style := plugin_frame_str(f, op.s[0]), op.c[0] != 0 ? unpack(op.c[0]) : th.text, PLUGIN_STYLES[min(int(op.n), len(PLUGIN_STYLES) - 1)]
			if full_row_gloss && sel_row_r.w > 0 && rect_contains(sel_row_r, r.x + 2, r.y + pt * 0.5) {
				col = skin_selection_fg(th, true, col)
			}
			switch op.m {
			case 1: draw_text_center(dl, text, box, pt, col, style)
			case 2: draw_text_right(dl, text, box, 0, pt, col, style)
			case:   draw_text_ellipsized(dl, text, r.x, box, max_w, pt, col, style)
			}
		case .Clip_Push, .Clip_Pop, .Hit:
		case .Button:
			label := plugin_frame_str(f, op.s[1])
			if op.on {
				if !skin_draw_button(dl, r, r.h * 0.5, th, .Secondary, false, false, -1.0) {
					draw_rect(dl, r, th.hover_fill, r.h * 0.5)
				}
				draw_text_center(dl, label, r, 13, th.text_muted)
			} else {
				draw_ff_button(dl, r, label, Button_Variant(min(op.n, 3)), th, .Default, hov, false, false)
			}
		case .Tab:
			tab_on := bool(op.on)
			if !skin_draw_tab(dl, r, tab_on, hov, th, r.h * 0.5) {
				if tab_on || hov do draw_rect(dl, r, tab_on ? th.active_fill : th.hover_fill, r.h * 0.5)
			}
			draw_text_center(dl, plugin_frame_str(f, op.s[1]), r, 12.5, skin_tab_fg(th, tab_on, hov, tab_on ? th.text : th.text_secondary))
		case .Row:
			if op.on {
				sel_row_r = r
				if !skin_draw_selection_row(dl, r, 8, th) do draw_rect(dl, r, th.active_fill, 8)
			} else {
				if sel_row_r.w > 0 && !rect_contains(sel_row_r, r.x + 2, r.y + r.h * 0.5) do sel_row_r = {}
				if hov {
					if !skin_draw_hover_row(dl, r, 8, th) do draw_rect(dl, r, th.hover_fill, 8)
				}
			}
		case .Pill:
			fg, fill := th.text_secondary, th.hover_fill
			if op.n > 0 {
				@(static, rodata) TONE_COLORS := [5]int{6, 16, 9, 10, 11}
				fg = plugin_theme_color(th, TONE_COLORS[min(op.n, 4)])
				fill = {fg[0], fg[1], fg[2], th.dark ? 0.16 : 0.11}
			}
			pill := Rect{r.x, r.y, op.f[3], op.f[2]}
			draw_rect(dl, pill, fill, skin_surface_radius(th, 2, pill.h * 0.5))
			draw_text_center(dl, plugin_frame_str(f, op.s[0]), pill, 11, fg)
		case .Divider:
			if !skin_draw_groove(dl, r.x, r.y, r.w, th) do draw_rect(dl, {r.x, r.y, r.w, 1}, th.border)
		case .Input:
			fi := plugin_field_index(inst, plugin_frame_str(f, op.s[0]), true)
			if fi < 0 do break
			on := focused && inst.focus == fi
			none: [4]f32
			draw_ff_text_input(dl, r, inst.fields[fi].text, plugin_frame_str(f, op.s[1]), on, th, on && ime != nil ? ime : &none, 8)
			inst.fields[fi].shown = true
		case .Checkbox:
			box := Rect{r.x + 2, r.y + 4, 16, 16}
			if (theme_skin(th).button_style == .Aero_Split || theme_skin(th).button_style == .Luna_Push) && skin_draw_switch(dl, box, bool(op.on), hov, th) {
				// the skin's own check box
			} else if skin_draw_button(dl, box, 3.0, th, op.on ? .Primary : .Secondary, hov, false, -1.0) {
				if op.on {
					cfg := skin_primary_btn_fg(th)
					draw_line_piece(dl, {box.x + 4, box.y + 8.5}, {box.x + 6.8, box.y + 11.2}, 1.6, 1.6, 0, 0, 0, cfg)
					draw_line_piece(dl, {box.x + 6.8, box.y + 11.2}, {box.x + 12.2, box.y + 5.2}, 1.6, 1.6, 0, 0, 0, cfg)
				}
			} else if op.on {
				draw_rect(dl, box, th.primary_bg, 4.5)
				draw_line_piece(dl, {box.x + 4, box.y + 8.5}, {box.x + 6.8, box.y + 11.2}, 1.6, 1.6, 0, 0, 0, th.primary_fg)
				draw_line_piece(dl, {box.x + 6.8, box.y + 11.2}, {box.x + 12.2, box.y + 5.2}, 1.6, 1.6, 0, 0, 0, th.primary_fg)
			} else {
				draw_rect(dl, box, hov ? th.hover_fill : Color{}, 4.5, hov ? th.border_strong : th.border, 1.2)
			}
			if label := plugin_frame_str(f, op.s[1]); len(label) > 0 {
				room := max(0, inst.vp.x + inst.vp.w - box.x - 28)
				draw_text_ellipsized(dl, label, box.x + 24, {box.x + 24, box.y - 2, room, 20}, room, 13, op.on ? th.text_muted : th.text)
			}
		case .Metric:
			if !skin_draw_card(dl, r, th, false, 1.0, 10.0) {
				draw_rect(dl, r, th.surfaces[1], 10, th.border, 1)
			}
			inner := r.w - 24
			draw_text_ellipsized(dl, plugin_frame_str(f, op.s[0]), r.x + 12, {r.x + 12, r.y + 8, inner, 16}, inner, 11.5, th.text_muted)
			draw_text_ellipsized(dl, plugin_frame_str(f, op.s[1]), r.x + 12, {r.x + 12, r.y + 24, inner, 24}, inner, 18, th.text, .Tabular)
			if delta := plugin_frame_str(f, op.s[2]); len(delta) > 0 {
				col := op.n == 2 ? plugin_theme_color(th, 9) : op.n == 4 ? plugin_theme_color(th, 11) : th.text_secondary
				draw_text_right(dl, delta, {r.x + 12, r.y + 27, inner, 18}, 0, 11.5, col, .Tabular)
			}
		case .Surface:
			lvl := min(int(op.n), 5)
			if theme_skin(th).id != .Default {
				draw_surface(dl, r, lvl, op.f[4], th, lvl >= 3 ? 2 : 0)
			} else {
				fill := th.surfaces[lvl]
				draw_rect(dl, r, op.n < 3 ? fill : opaque_color(fill), op.f[4], th.border, 1) // from 3 on it is over other things
			}
		case .Icon:
			icol := op.c[0] != 0 ? unpack(op.c[0]) : th.text_muted
			if full_row_gloss && sel_row_r.w > 0 && rect_contains(sel_row_r, r.x + op.f[2] * 0.5, r.y + op.f[2] * 0.5) {
				icol = skin_selection_fg(th, true, icol)
			}
			draw_ui_icon(dl, UI_Icon(op.icon), r.x + op.f[2] * 0.5, r.y + op.f[2] * 0.5, op.f[2], icol)
		case .Image:
			draw_image(dl, inst, th, r, op, item_at, &image_room)
		case .Scroll:
			inst.scroll_n = max(inst.scroll_n, int(op.n) + 1)
			inst.scroll_vps[op.n] = r
		case .Measure, .Theme_Color, .Cursor, .Hovered, .Set_Input, .Scroll_To: // never in a frame
		}
		if time.tick_since(begun) > PLUGIN_DRAW_BUDGET {
			cut = w.i > inst.drew // else it is as far as it gets
			inst.drew = w.i
			return
		}
	}
	inst.drew = 0
	dl.clip = base
	for i in 0 ..< inst.scroll_n do anim |= draw_overlay_scrollbar(dl, inst.scroll_vps[i], &inst.scrolls[i], mx, my, th, dt)
	return
}

// All of the picture, as large as fits in `r`. A press opens it over the window, unless something of
// the plugin's can be clicked there.
@(private = "file")
draw_image :: proc(dl: ^Draw_List, inst: ^Plugin_Instance, th: ^Theme, r: Rect, op: ^Plugin_Op, item_at: [2]f32, room: ^f32) {
	vis := rect_intersect(r, dl.clip)
	if vis.w <= 0 || vis.h <= 0 || inst.running == nil do return
	im := plugin_proc_image(inst.running, int(op.icon))
	if len(im.path) == 0 || len(im.path) >= 500 do return
	w, h := f32(im.w), f32(im.h)
	k := min(r.w / w, r.h / h)
	at := Rect{r.x + (r.w - w * k) * 0.5, r.y + (r.h - h * k) * 0.5, w * k, h * k}
	radius := min(op.f[4], at.w * 0.5, at.h * 0.5)
	small := min(1, 1280 / w, 960 / h)
	room^ -= w * h * small * small
	u0, v0, u1, v1: f32
	if room^ < 0 || diri_os_image_slot(strings.clone_to_cstring(im.path, context.temp_allocator), nil, nil, &u0, &v0, &u1, &v1) != 1 {
		draw_rect(dl, at, th.hover_fill, radius) // on its way, or gone
		return
	}
	if !rect_contains(at, item_at.x, item_at.y) && zoom_thumb(dl, at, im.path, ZOOM_KEY_PLUGIN | u64(inst.serial & 0xffffff) << 32 | u64(op.icon), false, radius) do return
	draw_image_rect(dl, at, u0, v0, u1, v1, radius)
}

@(private = "file")
draw_curve :: proc(dl: ^Draw_List, o: [2]f32, op: ^Plugin_Op, col: Color) {
	PIECES :: 12
	p := [4][2]f32{o + {op.f[0], op.f[1]}, o + {op.f[2], op.f[3]}, o + {op.f[4], op.f[5]}, o + {op.f[6], op.f[7]}}
	from, width := p[0], clamp(op.f[8], 0.5, 12)
	for i in 1 ..= PIECES {
		t := f32(i) / PIECES
		u := 1 - t
		to := u * u * u * p[0] + 3 * u * u * t * p[1] + 3 * u * t * t * p[2] + t * t * t * p[3]
		draw_line_piece(dl, from, to, width, width, 0, 0, 0, col)
		from = to
	}
}

// Before drawing: the scroll areas of the frame learn how tall their content is, and glide on.
plugin_view_scroll_step :: proc(inst: ^Plugin_Instance, dt: f32) -> (anim: bool) {
	for &op in inst.frame.ops {
		if op.kind != .Scroll do continue
		sa := &inst.scrolls[op.n]
		sa.content_h = max(0, op.f[4])
		view := max(0, op.f[3])
		scroll_area_clamp(sa, view)
		anim |= scroll_area_step(sa, view, dt)
	}
	return
}

// Tells the plugin what it draws by, if that changed. `under`: the ids under the pointer.
plugin_view_send_state :: proc(inst: ^Plugin_Instance, th: ^Theme, mx, my: f32, under: []u8, visible: bool) {
	st := Plugin_State{w = inst.vp.w, h = inst.vp.h, mx = -1, my = -1, dark = b32(th.dark), visible = b32(visible), fonts = text_fonts_gen()}
	if .Wants_Mouse in inst.frame.head.flags && rect_contains(inst.vp, mx, my) do st.mx, st.my = mx - inst.vp.x, my - inst.vp.y
	for &sa, i in inst.scrolls do st.scroll[i] = sa.offset
	for i in 0 ..< PLUGIN_COLORS do st.colors[i] = plugin_pack_color(plugin_theme_color(th, i))
	b := make([dynamic]u8, context.temp_allocator)
	at := wire_begin(&b, .State)
	wire_put(&b, st)
	append(&b, ..under)
	wire_end(&b, at)
	if mem.compare(b[:], inst.state[:]) == 0 do return
	clear(&inst.state)
	append(&inst.state, ..b[:])
	plugin_proc_send(inst.running, b[:])
}

// ── Text fields: Diri's own, so typing never waits for the plugin ────────────

plugin_field_index :: proc(inst: ^Plugin_Instance, id: string, make_it: bool) -> int {
	for f, i in inst.fields do if f.id == id do return i
	if !make_it || len(inst.fields) >= PLUGIN_INPUTS_MAX do return -1
	f := new(Text_Field)
	field_clear(f)
	append(&inst.fields, Plugin_Field{id = strings.clone(id), text = f})
	return len(inst.fields) - 1
}

// Tells the plugin what the field holds now.
plugin_field_send :: proc(inst: ^Plugin_Instance, i: int, what: Plugin_Input_Flags) {
	f := &inst.fields[i]
	what := what
	now := plugin_field_hash(f)
	if now != f.sent do what += {.Changed}
	f.sent = now
	b := make([dynamic]u8, context.temp_allocator)
	at := wire_begin(&b, .Input)
	wire_put(&b, what)
	wire_put_str(&b, f.id)
	wire_put_str(&b, field_str(f.text))
	wire_end(&b, at)
	plugin_proc_send(inst.running, b[:])
}

// If it was changed in any way: typed, pasted, cut, undone.
plugin_field_sync :: proc(inst: ^Plugin_Instance, i: int) {
	if plugin_field_hash(&inst.fields[i]) != inst.fields[i].sent do plugin_field_send(inst, i, {})
}

plugin_field_hash :: proc(f: ^Plugin_Field) -> u64 {
	s := field_str(f.text)
	return len(s) == 0 ? 0 : xxhash.XXH3_64_default(transmute([]u8)s)
}
