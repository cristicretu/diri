package diri

// The Luna skin material (skin.odin, `chrome_material = .Luna`): a blue window of 2001 with a task pane.
// Kind 33 from uv.x 30 in shader.metal and plat/quad.shader draws its gradients, caption tiles, round
// arrows and push buttons. Everything here is measured in the pixels of a 96 dpi screen, one to a point,
// so at 1x every line falls where it did.
//
// The sidebar is the task pane: what it lists stands in boxes, one a project, so all its rows have one
// ground (LUNA_BOX) and one ink (skin_sidebar_theme). Only the search field and New are on the blue.

import "core:math"

LUNA_GRAD :: f32(30.0)
LUNA_TILE :: f32(31.0)
LUNA_ORB  :: f32(32.0)
LUNA_PUSH :: f32(33.0)

LUNA_CAP    :: f32(30.0) // the caption's height, in a window and in a dialog
LUNA_BTN    :: f32(21.0)
LUNA_CORNER :: f32(7.0)  // of a dialog's caption
LUNA_FRAME  :: f32(3.0)  // around a dialog
LUNA_BAR_W  :: f32(17.0) // a scrollbar

LUNA_FACE  :: Color{0xEC / 255.0, 0xE9 / 255.0, 0xD8 / 255.0, 1.0}
LUNA_FIELD :: Color{0x7F / 255.0, 0x9D / 255.0, 0xB9 / 255.0, 1.0} // the line round a field
LUNA_SHADE :: Color{0xAC / 255.0, 0xA8 / 255.0, 0x99 / 255.0, 1.0}
LUNA_RULE  :: Color{0xD8 / 255.0, 0xD2 / 255.0, 0xBD / 255.0, 1.0}
LUNA_BOX   :: Color{0xD6 / 255.0, 0xDF / 255.0, 0xF7 / 255.0, 1.0}
LUNA_LINK  :: Color{0x21 / 255.0, 0x5D / 255.0, 0xC6 / 255.0, 1.0}

Luna_Glyph :: enum u8 {
	None     = 0,
	Minimize = 1,
	Maximize = 2,
	Close    = 3,
	Up       = 4,
	Restore  = 5,
	Stop     = 6,
}

Luna_Tile :: enum u8 {
	Blue  = 0,
	Red   = 1,
	Green = 2,
}

// The caption from the top down, a colour a pixel: a window with the focus, and one without.
@(private = "file", rodata)
LUNA_ACTIVE := [30]u32{
	0x0058EE, 0x3F97FF, 0x2B90FF, 0x0372FF, 0x0365F1, 0x005CE9, 0x0058E6, 0x0054E3, 0x0054E3, 0x0054E3,
	0x0055E5, 0x0055E5, 0x0055E5, 0x0055E5, 0x0055E5, 0x0055EA, 0x0055EA, 0x0058EE, 0x005BF2, 0x005AF5,
	0x0060F9, 0x0164F9, 0x026AFE, 0x026AFE, 0x026AFE, 0x026AFE, 0x0065FD, 0x0060FC, 0x004DE3, 0x0043CF,
}
@(private = "file", rodata)
LUNA_RESTING := [30]u32{
	0x688DE0, 0x98B2E8, 0x9DB9EB, 0x8AACE7, 0x7EA2E4, 0x7B9DE1, 0x7A99E0, 0x7996DE, 0x7996DE, 0x7996DE,
	0x7A96DF, 0x7A96DF, 0x7A96DF, 0x7A96E0, 0x7B97E0, 0x7B99E1, 0x7B99E1, 0x7D9BE3, 0x7D9BE3, 0x7F9FE6,
	0x7FA2E6, 0x80A5E7, 0x81A7E8, 0x82A9E9, 0x82A9E9, 0x81A7E8, 0x80A5E7, 0x7E9DE5, 0x7A93DF, 0x7A93DF,
}
// The window's frame from the outside in: left, right, bottom. The first four with the focus.
@(private = "file", rodata)
LUNA_EDGE := [2][3][4]u32{
	{{0x0019CF, 0x0831D9, 0x166AEE, 0x0855DD}, {0x00138C, 0x001EA1, 0x003EDC, 0x0048F1}, {0x00138C, 0x001EA0, 0x003DDD, 0x0048F1}},
	{{0x5B68CD, 0x7480DC, 0x758CDD, 0x758CDC}, {0x4F53BC, 0x6D74CD, 0x7587DD, 0x7586DC}, {0x4F53BC, 0x6D74CD, 0x7587DD, 0x7586DC}},
}
@(private = "file", rodata)
LUNA_BLOCK := [7]u32{0xACEDAD, 0x7BE47D, 0x4CDA50, 0x2ED330, 0x42D845, 0x76E275, 0x8FE791}

skin_is_luna :: #force_inline proc(th: ^Theme) -> bool {
	return theme_skin(th).chrome_material == .Luna
}

luna_push :: proc(dl: ^Draw_List, r: Rect, mode, param: f32, hi, lo: Color, radius: f32 = 0, amount: f32 = 0) {
	if r.w <= 0 || r.h <= 0 do return
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = hi[0], g = hi[1], b = hi[2], a = hi[3],
		border_r = lo[0], border_g = lo[1], border_b = lo[2], border_a = lo[3],
		corner_radius = radius, border_width = amount,
		kind = QUAD_SKIN_SURFACE, u0 = mode, v0 = param, u1 = mode, v1 = param,
	})
}

@(private = "file")
luna_snap :: proc(r: Rect) -> Rect {
	x, y := math.round(r.x), math.round(r.y)
	return Rect{x, y, math.round(r.x + r.w) - x, math.round(r.y + r.h) - y}
}

@(private = "file")
luna_window_active :: proc() -> bool {
	when ODIN_TEST do return !g_luna_test_resting
	else do return chrome_mac() ? diri_os_window_is_key() : g_chrome.active
}
when ODIN_TEST do g_luna_test_resting := false // a picture of a window without the focus

// A caption's colours, one row of the screen at a time. `round`: how far its top corners are cut.
luna_draw_caption :: proc(dl: ^Draw_List, r: Rect, active: bool, round: f32 = 0) {
	rows := active ? LUNA_ACTIVE : LUNA_RESTING
	draw_rect(dl, Rect{r.x, r.y + round, r.w, r.h - round}, rgba_hex(rows[12]))
	step := 1.0 / max(diri_os_pixel_scale(), 1.0)
	at := proc(rows: ^[30]u32, y: f32) -> Color { // y in rows, from the middle of the first
		k := clamp(y, 0, 29)
		i := min(int(k), 28)
		return mix_rgb(rgba_hex(rows[i]), rgba_hex(rows[i + 1]), k - f32(i), 1)
	}
	n := int(math.ceil(r.h / step - 0.01))
	for y0 := 0; y0 < n; {
		c := at(&rows, (f32(y0) + 0.5) * step * 30.0 / r.h - 0.5)
		y1 := y0 + 1
		top := f32(y0) * step
		if top >= round do for y1 < n && at(&rows, (f32(y1) + 0.5) * step * 30.0 / r.h - 0.5) == c do y1 += 1
		cut: f32
		if top < round {
			q := round - (top + step * 0.5)
			cut = round - math.sqrt(max(0, round * round - q * q))
		}
		draw_rect(dl, Rect{r.x + cut, r.y + top, r.w - cut * 2, min(f32(y1) * step, r.h) - top}, c)
		y0 = y1
	}
	edge := LUNA_EDGE[active ? 0 : 1]
	body := Rect{r.x, r.y + round, 1, r.h - round}
	for a, i in ([2]f32{0.62, 0.30}) { // darker where it meets the frame
		draw_rect(dl, Rect{body.x + f32(i), body.y, 1, body.h}, rgba_hex(edge[0][0], a))
		draw_rect(dl, Rect{body.x + r.w - 1 - f32(i), body.y, 1, body.h}, rgba_hex(edge[1][0], a))
	}
}

// White words on a caption, with their hard shadow.
luna_draw_caption_text :: proc(dl: ^Draw_List, text: string, x: f32, r: Rect, max_w: f32, active: bool, pt: f32 = 13.0) {
	if active do draw_text_ellipsized(dl, text, x + 1, Rect{r.x, r.y + 1, r.w, r.h}, max_w, pt, rgba_hex(0x0F1089), .Title)
	draw_text_ellipsized(dl, text, x, r, max_w, pt, active ? Color{1, 1, 1, 1} : rgba_hex(0xD8E4F8), .Title)
}

luna_draw_tile :: proc(dl: ^Draw_List, r: Rect, tile: Luna_Tile, glyph: Luna_Glyph, hovered: bool = false, pressed: bool = false, active: bool = true) {
	fade: f32 = active || hovered ? 0.0 : 0.5
	luna_push(dl, r, LUNA_TILE, f32(tile) + 10 * f32(glyph), {1, 1, 1, 1}, {fade, 0, 0, 1}, 3.0 * r.w / LUNA_BTN, pressed ? 2 : hovered ? 1 : 0)
}

// Close first at the left on a Mac, as in every skin; close last at the right elsewhere.
luna_caption_btn_rects :: proc(win_w: f32) -> (mini_r, max_r, close_r: Rect) {
	if chrome_mac() {
		close_r = Rect{6, 6, LUNA_BTN, LUNA_BTN}
		mini_r = close_r
		mini_r.x += LUNA_BTN + 2
		max_r = mini_r
		max_r.x += LUNA_BTN + 2
		return
	}
	close_r = Rect{math.round(win_w) - 6 - LUNA_BTN, 6, LUNA_BTN, LUNA_BTN}
	max_r = close_r
	max_r.x -= LUNA_BTN + 2
	mini_r = max_r
	mini_r.x -= LUNA_BTN + 2
	return
}

luna_dialog_close_rect :: proc(dlg: Rect) -> Rect {
	return Rect{math.round(dlg.x + dlg.w) - 5 - LUNA_BTN, math.round(dlg.y) + 5, LUNA_BTN, LUNA_BTN}
}

luna_draw_folder :: proc(dl: ^Draw_List, r_in: Rect, alpha: f32) {
	r := luna_snap(r_in)
	edge := rgba_hex(0xB58A22, alpha)
	draw_rect(dl, Rect{r.x + 1, r.y + 1, math.round(r.w * 0.45), 4}, rgba_hex(0xF3CF5E, alpha), 1.5, edge, 1)
	draw_rect(dl, Rect{r.x, r.y + 3, r.w, r.h - 4}, edge, 1.5)
	luna_push(dl, Rect{r.x + 1, r.y + 4, r.w - 2, r.h - 6}, LUNA_GRAD, 0, rgba_hex(0xFFF3B4, alpha), rgba_hex(0xF6D05E, alpha), 1)
}

// The program's picture in a caption: a small window.
@(private = "file")
luna_draw_caption_icon :: proc(dl: ^Draw_List, x, y: f32) {
	draw_rect(dl, Rect{x, y + 1, 16, 14}, rgba_hex(0x0A2A8C), 1.5)
	draw_rect(dl, Rect{x + 1, y + 5, 14, 9}, Color{1, 1, 1, 1})
	luna_push(dl, Rect{x + 1, y + 2, 14, 3}, LUNA_GRAD, 1, rgba_hex(0x3F8CF3), rgba_hex(0x9CC4FA))
	draw_rect(dl, Rect{x + 3, y + 7, 7, 1}, rgba_hex(0x7F9DB9))
	draw_rect(dl, Rect{x + 3, y + 9, 10, 1}, rgba_hex(0x7F9DB9))
	draw_rect(dl, Rect{x + 3, y + 11, 5, 1}, rgba_hex(0x7F9DB9))
}

// The window: its caption with the three buttons, and the blue frame down its sides and under it.
luna_draw_window :: proc(dl: ^Draw_List, width, height: f32, mx, my: f32, blocked: bool) {
	active := luna_window_active()
	luna_draw_caption(dl, Rect{0, 0, width, LUNA_CAP}, active)
	mini_r, max_r, close_r := luna_caption_btn_rects(width)
	icon_x, words_end := f32(7), mini_r.x - 8
	if chrome_mac() do icon_x, words_end = max_r.x + max_r.w + 8, width - 8
	luna_draw_caption_icon(dl, icon_x, 7)
	luna_draw_caption_text(dl, "Diri", icon_x + 21, Rect{0, 0, width, LUNA_CAP}, max(0, words_end - icon_x - 21), active)
	hov := proc(r: Rect, mx, my: f32, blocked: bool) -> bool {return !blocked && rect_contains(r, mx, my)}
	luna_draw_tile(dl, mini_r, .Blue, .Minimize, hov(mini_r, mx, my, blocked), g_chrome.pressed == .Minimize, active)
	luna_draw_tile(dl, max_r, .Blue, g_chrome.maximized ? .Restore : .Maximize, hov(max_r, mx, my, blocked), g_chrome.pressed == .Maximize, active)
	luna_draw_tile(dl, close_r, .Red, .Close, hov(close_r, mx, my, blocked), g_chrome.pressed == .Close, active)

	edge := LUNA_EDGE[active ? 0 : 1]
	round := chrome_mac() ? math.round(diri_os_window_corner()) : 0 // the system cuts the window's corners
	if round <= f32(len(edge[0])) do round = 0
	for x in ([2]f32{0, width - round}) do if round > 0 { // outside the curve too, wherever the system cuts it
		old := clip_push(dl, Rect{x, height - round, round, round})
		out := math.ceil(round * 0.42) + 1
		draw_rect(dl, Rect{-out, height - round * 4, width + out * 2, round * 4 + out}, {}, round + out, rgba_hex(edge[2][0]), out + 1)
		dl.clip = old
	}
	for i in 0 ..< len(edge[0]) {
		k := f32(i)
		draw_rect(dl, Rect{k, LUNA_CAP, 1, height - LUNA_CAP - max(round, k)}, rgba_hex(edge[0][i]))
		draw_rect(dl, Rect{width - 1 - k, LUNA_CAP, 1, height - LUNA_CAP - max(round, k)}, rgba_hex(edge[1][i]))
		draw_rect(dl, Rect{max(round, k), height - 1 - k, width - max(round, k) * 2, 1}, rgba_hex(edge[2][i]))
		if round == 0 do continue
		for x in ([2]f32{0, width - round}) {
			old := clip_push(dl, Rect{x, height - round, round, round})
			draw_rect(dl, Rect{k, height - round * 4 + k, width - k * 2, round * 4 - k * 2}, {}, round - k, rgba_hex(edge[2][i]), 1)
			dl.clip = old
		}
	}
}

// A dialog: the same blue window. Its caption goes over the top (skin_draw_dialog_header).
luna_draw_dialog :: proc(dl: ^Draw_List, r: Rect, body: Color) {
	blue := rgba_hex(0x0054E3, body[3])
	luna_push(dl, r, LUNA_GRAD, 0, blue, blue, LUNA_CORNER, 1)
	draw_rect(dl, Rect{r.x, r.y + LUNA_CORNER, 1, r.h - LUNA_CORNER}, rgba_hex(0x0019CF, body[3]))
	draw_rect(dl, Rect{r.x + r.w - 1, r.y + LUNA_CORNER, 1, r.h - LUNA_CORNER}, rgba_hex(0x00138C, body[3]))
	draw_rect(dl, Rect{r.x, r.y + r.h - 1, r.w, 1}, rgba_hex(0x00138C, body[3]))
	luna_push(dl, rect_inset(r, LUNA_FRAME), LUNA_GRAD, 0, body, body, LUNA_CORNER - LUNA_FRAME, 1)
}

// The bar under the caption, and any toolbar: pale at the top, with a rule along its bottom.
luna_draw_bar :: proc(dl: ^Draw_List, r: Rect) {
	luna_push(dl, r, LUNA_GRAD, 0, rgba_hex(0xF1F2EE), rgba_hex(0xEDEADB))
	draw_rect(dl, Rect{r.x, r.y + r.h - 2, r.w, 1}, LUNA_RULE)
	draw_rect(dl, Rect{r.x, r.y + r.h - 1, r.w, 1}, LUNA_SHADE)
}

luna_draw_menu :: proc(dl: ^Draw_List, r: Rect, fill: Color, alpha: f32 = 1, shadow: bool = true) {
	if shadow do draw_shadow(dl, Rect{r.x + 3, r.y + 3, r.w, r.h}, 0, 5.0, 0.0, Color{0, 0, 0, 0.34 * alpha})
	edge := LUNA_SHADE
	edge[3] = alpha
	c := fill
	c[3] *= alpha
	draw_rect(dl, r, c, 0, edge, 1)
}

luna_draw_field :: proc(dl: ^Draw_List, r: Rect, focused: bool) {
	draw_rect(dl, luna_snap(r), Color{1, 1, 1, 1}, 0, focused ? rgba_hex(0x316AC5) : LUNA_FIELD, 1)
}

// The composer's button: green to send, red to stop.
skin_draw_go :: proc(dl: ^Draw_List, r: Rect, glyph: Luna_Glyph, hovered: bool, th: ^Theme) -> bool {
	if theme_skin(th).button_style != .Luna_Push do return false
	luna_draw_tile(dl, r, glyph == .Stop ? .Red : .Green, glyph, hovered)
	return true
}

@(private = "file")
luna_select_cap :: proc(r: Rect) -> Rect {
	w := min(f32(15), r.h - 2)
	return Rect{r.x + r.w - w - 2, r.y + 2, w, r.h - 4}
}

// The arrow in a drop-down's button, where a skin has its own.
skin_draw_select_arrow :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	if theme_skin(th).button_style != .Luna_Push do return false
	cap := luna_select_cap(luna_snap(r))
	luna_draw_arrow(dl, cap.x + (cap.w - 1) * 0.5, cap.y + (cap.h - 5) * 0.5, false)
	return true
}

luna_draw_button :: proc(dl: ^Draw_List, r_in: Rect, kind: Skin_Button_Kind, hovered, pressed: bool) {
	r := luna_snap(r_in)
	white := Color{1, 1, 1, 1}
	square := abs(r.w - r.h) < 1.5
	switch {
	case kind == .Primary && square: // a toolbar button that is on
		draw_rect(dl, r, rgba_hex(0xFBFAF6), 3, rgba_hex(0x9D9A89), 1)
		draw_rect(dl, Rect{r.x + 2, r.y + 1, r.w - 4, 1}, rgba_hex(0xE2E0D4))
	case kind == .Toolbar_Icon: // bare until it is pointed at
		if pressed {
			draw_rect(dl, r, rgba_hex(0xE0DFD3), 3, rgba_hex(0x9D9A89), 1)
		} else if hovered {
			draw_rect(dl, r, rgba_hex(0xCFCCBC), 3)
			luna_push(dl, rect_inset(r, 1), LUNA_GRAD, 0, white, rgba_hex(0xEFEDE1), 2)
		}
	case kind == .Select_Cap:
		luna_draw_field(dl, r, pressed)
		luna_draw_blue(dl, luna_select_cap(r), hovered, pressed, false)
	case:
		state: f32 = pressed ? 2 : hovered ? 1 : kind == .Primary ? 3 : 0
		luna_push(dl, r, LUNA_PUSH, state, white, white, 3)
	}
}

// The pale blue of what moves a list. `across`: a thumb, lit from its left; else a button, lit from above.
@(private = "file")
luna_draw_blue :: proc(dl: ^Draw_List, r: Rect, hovered, pressed: bool, across: bool) {
	hi, lo := rgba_hex(across ? 0xC8D6FB : 0xDCE7FE), rgba_hex(across ? 0xB6CDFB : 0xAFCBFA)
	edge_hi, edge_lo := rgba_hex(across ? 0xB7CAF5 : 0xCAD8F9), rgba_hex(across ? 0xB8CAF3 : 0xB0C5F2)
	if pressed {
		hi, lo = rgba_hex(0xA6BEF5), rgba_hex(0xBACDFB)
		edge_hi, edge_lo = rgba_hex(0x8AA8E6), rgba_hex(0x9BB4EC)
	} else if hovered do hi, lo = rgba_hex(0xE6EEFF), rgba_hex(0xCBDCFF)
	mode: f32 = across ? 1 : 0
	luna_push(dl, r, LUNA_GRAD, mode, edge_hi, edge_lo, 1)
	luna_push(dl, rect_inset(r, 1), LUNA_GRAD, mode, hi, lo)
}

// The same in a scrollbar, where it stands in white over a shade.
@(private = "file")
luna_draw_blue_raised :: proc(dl: ^Draw_List, r: Rect, hovered, pressed: bool, across: bool) {
	draw_rect(dl, r, rgba_hex(0x9FB5D2), 2)
	draw_rect(dl, Rect{r.x + 2, r.y + r.h - 1, r.w - 4, 1}, rgba_hex(0x7C9FD3))
	draw_rect(dl, Rect{r.x, r.y, r.w - 1, r.h - 1}, Color{1, 1, 1, 1}, 2)
	luna_draw_blue(dl, Rect{r.x + 1, r.y + 1, r.w - 3, r.h - 3}, hovered, pressed, across)
}

// Nine across and three thick, from the row `y`.
@(private = "file")
luna_draw_arrow :: proc(dl: ^Draw_List, cx, y: f32, up: bool) {
	for i in -4 ..= 4 {
		k := f32(abs(i))
		x := math.round(cx) + f32(i)
		if k == 4 do draw_rect(dl, Rect{x, math.round(y) + (up ? 4 : 1), 1, 1}, rgba_hex(0x4D6185))
		else do draw_rect(dl, Rect{x, math.round(y) + (up ? k : 3 - k), 1, 3}, rgba_hex(0x4D6185))
	}
}

luna_draw_thumb :: proc(dl: ^Draw_List, r_in: Rect, hovered, pressed: bool) {
	r := luna_snap(r_in)
	luna_draw_blue_raised(dl, r, hovered, pressed, true)
	if r.h < 22 || r.w < 12 do return
	cx, cy := math.round(r.x + r.w * 0.5 - 4), math.round(r.y + r.h * 0.5 - 4)
	for i in 0 ..< 4 { // its grip
		draw_rect(dl, Rect{cx, cy + f32(i) * 2, 6, 1}, rgba_hex(0xEEF4FE))
		draw_rect(dl, Rect{cx + 1, cy + f32(i) * 2 + 1, 6, 1}, rgba_hex(0x8CB0F8))
	}
}

luna_draw_scrollbar :: proc(dl: ^Draw_List, vp: Rect, sa: ^Scroll_Area) {
	track := luna_snap(Rect{vp.x + vp.w - LUNA_BAR_W, vp.y, LUNA_BAR_W, vp.h})
	luna_push(dl, track, LUNA_GRAD, 1, rgba_hex(0xF3F1EC), rgba_hex(0xFEFEFB))
	draw_rect(dl, Rect{track.x, track.y, 1, track.h}, rgba_hex(0xEEEDE5))
	cap := min(LUNA_BAR_W, track.h * 0.25)
	if cap >= 12 {
		for y, i in ([2]f32{track.y, track.y + track.h - cap}) {
			r := Rect{track.x + 1, math.round(y), LUNA_BAR_W - 1, math.round(cap)}
			luna_draw_blue_raised(dl, r, false, false, false)
			luna_draw_arrow(dl, r.x + 7, r.y + (r.h - 7 + f32(i)) * 0.5, i == 0)
		}
	}
	room := max(1, track.h - cap * 2)
	thumb := clamp(vp.h / sa.content_h * room, min(24, room), room)
	k := clamp(sa.offset / max(1, sa.content_h - vp.h), 0, 1)
	luna_draw_thumb(dl, Rect{track.x + 1, track.y + cap + k * (room - thumb), LUNA_BAR_W - 1, thumb}, sa.hover_t.value > 0.5, sa.dragging)
}

LUNA_BLOCK_W :: f32(10.0) // one with the gap after it
LUNA_BLOCKS  :: 4

// Green blocks that run through a white tube.
luna_draw_progress :: proc(dl: ^Draw_List, r_in: Rect, u: f32) {
	r := luna_snap(r_in)
	draw_rect(dl, r, Color{1, 1, 1, 1}, 3.5, rgba_hex(0x686868), 1)
	draw_rect(dl, Rect{r.x + 3, r.y + 1, r.w - 6, 1}, rgba_hex(0xBEBEBE))
	in_r := Rect{r.x + 3, r.y + 3, r.w - 6, r.h - 5}
	if r.h < 11 do in_r = Rect{r.x + 2, r.y + 2, r.w - 4, r.h - 4}
	if in_r.w < 8 || in_r.h < 2 do return
	old := clip_push(dl, in_r)
	defer dl.clip = old
	x := in_r.x + u * (in_r.w + LUNA_BLOCK_W * LUNA_BLOCKS) - LUNA_BLOCK_W * LUNA_BLOCKS
	w := LUNA_BLOCK_W * LUNA_BLOCKS - 2
	n := len(LUNA_BLOCK)
	for c, i in LUNA_BLOCK {
		y0, y1 := f32(i) / f32(n) * in_r.h, f32(i + 1) / f32(n) * in_r.h
		draw_rect(dl, Rect{x, in_r.y + y0, w, y1 - y0}, rgba_hex(c))
	}
	for i in 1 ..< LUNA_BLOCKS do draw_rect(dl, Rect{x + f32(i) * LUNA_BLOCK_W - 2, in_r.y, 2, in_r.h}, Color{1, 1, 1, 1})
}

luna_draw_checkbox :: proc(dl: ^Draw_List, r: Rect, on, hovered: bool) {
	sz := min(f32(13.0), r.h)
	b := luna_snap(Rect{r.x + r.w - sz, r.y + (r.h - sz) * 0.5, sz, sz})
	draw_rect(dl, b, rgba_hex(0x1D5281))
	in_r := rect_inset(b, 1)
	luna_push(dl, in_r, LUNA_GRAD, 0, rgba_hex(0xE2E2DD), Color{1, 1, 1, 1})
	if hovered do draw_rect(dl, in_r, {}, 0, rgba_hex(0xF8B636), 1.5)
	if on {
		for y, i in ([7]f32{5, 6, 7, 6, 5, 4, 3}) do draw_rect(dl, Rect{b.x + 3 + f32(i), b.y + y, 1, 3}, rgba_hex(0x21A121))
	}
}

luna_draw_tab :: proc(dl: ^Draw_List, r_in: Rect, active, hovered: bool) {
	r := luna_snap(r_in)
	edge := active ? rgba_hex(0x919B9C) : rgba_hex(0x91A7B4)
	luna_push(dl, r, LUNA_GRAD, 0, edge, edge, 3, 1)
	lo := active ? rgba_hex(0xFCFCFE) : rgba_hex(0xECEBE5)
	luna_push(dl, Rect{r.x + 1, r.y + 1, r.w - 2, r.h - 2}, LUNA_GRAD, 0, active ? lo : Color{1, 1, 1, 1}, lo, 2, 1)
	if active || hovered { // the orange line of the page on top, or the one pointed at
		luna_push(dl, Rect{r.x, r.y, r.w, 3}, LUNA_GRAD, 0, rgba_hex(0xE68B2C), rgba_hex(0xFFC73C), 3, 1)
	}
}

// Back and Forward.
luna_draw_orb :: proc(dl: ^Draw_List, r: Rect, forward, enabled, hovered, pressed: bool) {
	d := math.round(min(r.w, r.h) - 4)
	o := Rect{math.round(r.x + (r.w - d) * 0.5), math.round(r.y + (r.h - d) * 0.5), d, d}
	luna_push(dl, o, LUNA_ORB, enabled ? 0 : 1, {1, 1, 1, 1}, {forward ? 1 : -1, 0, 0, 1}, d * 0.5, !enabled ? 0 : pressed ? 2 : hovered ? 1 : 0)
}

// A caption on top of a dialog's box: the box keeps its size and the caption takes the frame's place.
luna_draw_dialog_caption :: proc(dl: ^Draw_List, r_in: Rect, live: bool) {
	r := luna_snap(r_in)
	cap := Rect{r.x, r.y - LUNA_CAP + LUNA_FRAME, r.w, LUNA_CAP}
	if cap.y < 0 do return
	old := dl.clip
	dl.clip = {}
	defer dl.clip = old
	for i := dl.count - 1; i >= max(0, dl.count - 24); i -= 1 { // the box's shadow is the caption's too
		q := &dl.quads[i]
		if q.kind != 2 || q.x != r_in.x || q.w != r_in.w || q.h != r_in.h do continue
		q.y -= LUNA_CAP - LUNA_FRAME
		q.h += LUNA_CAP - LUNA_FRAME
	}
	for right in ([2]bool{false, true}) { // the round corners it had
		draw_rect(dl, Rect{right ? r.x + r.w - LUNA_FRAME : r.x, r.y, LUNA_FRAME, LUNA_CORNER + 1}, rgba_hex(0x0054E3))
		draw_rect(dl, Rect{right ? r.x + r.w - 1 : r.x, r.y, 1, LUNA_CORNER + 1}, rgba_hex(right ? 0x00138C : 0x0019CF))
	}
	luna_draw_caption(dl, cap, true, LUNA_CORNER)
	luna_draw_caption_text(dl, "Diri", cap.x + 8, cap, cap.w - LUNA_BTN - 24, true)
	luna_draw_tile(dl, luna_dialog_close_rect(cap), .Red, .Close, active = live)
}

// The caption of a dialog, or the plain bar a taller header is.
luna_draw_dialog_header :: proc(dl: ^Draw_List, r: Rect, h: f32) {
	if h <= LUNA_CAP + 6 {
		luna_draw_caption(dl, Rect{r.x, r.y, r.w, LUNA_CAP}, true, LUNA_CORNER)
		return
	}
	luna_draw_dialog_caption(dl, r, true)
	bar := rect_inset(luna_snap(r), LUNA_FRAME)
	bar.h = h - LUNA_FRAME
	luna_push(dl, bar, LUNA_GRAD, 0, rgba_hex(0xF1F2EE), rgba_hex(0xEDEADB))
	draw_rect(dl, Rect{bar.x, bar.y + bar.h - 1, bar.w, 1}, LUNA_RULE)
}

// ── The task pane ───────────────────────────────────────────────────────────

// The blue under the sidebar.
skin_draw_sidebar_ground :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) {
	if skin_is_luna(th) do luna_push(dl, r, LUNA_GRAD, 0, rgba_hex(0x7BA2E7), rgba_hex(0x6375D6))
}

// True when the sidebar's list stands in boxes, which then need room around them.
skin_has_list_boxes :: #force_inline proc(sp: Skin_Spec) -> bool {
	return sp.chrome_material == .Luna
}

// The theme for what the sidebar lists: the boxes' blue links, or whatever reads on another skin's panel.
skin_sidebar_theme :: proc(th: ^Theme) -> Theme {
	if !skin_is_luna(th) do return blades_panel_theme(th) // skin_blades.odin
	out := th^
	out.text = rgba_hex(0x0F3F9E)
	out.text_secondary = LUNA_LINK
	out.text_muted = rgba_hex(0x415C9A)
	return out
}

// The theme for the filter and the clock beside New: ink on a button's face.
skin_sidebar_btn_theme :: proc(th: ^Theme) -> Theme {
	out := skin_sidebar_theme(th)
	if skin_is_luna(th) do out.text_secondary, out.text_muted = th.text, th.text
	return out
}

// Those two are bare icons in most skins. Here they are push buttons like New, one that is open held down.
skin_sidebar_btn_kind :: proc(th: ^Theme, open: bool) -> Skin_Button_Kind {
	return skin_is_luna(th) ? .Secondary : open ? .Primary : .Toolbar_Icon
}

// The filter ends where the boxes do, as wide as the settings button, its icon still over the chevrons.
skin_sidebar_filter_rect :: proc(r: Rect) -> Rect {
	if !skin_has_list_boxes(active_skin_spec()) do return r
	w := (SBG_SLOT_DOT_INSET + 1) * 2
	return Rect{r.x + r.w * 0.5 - w * 0.5, math.floor(r.y), w, r.h}
}

// The tip and the update note over the footer: a box among the boxes, with their gap under it.
skin_sidebar_note_gap :: proc() -> f32 {return skin_has_list_boxes(active_skin_spec()) ? 13 : 0}

skin_sidebar_note_rect :: proc(r: Rect) -> Rect {
	if !skin_has_list_boxes(active_skin_spec()) do return r
	return Rect{r.x - 1, r.y - skin_sidebar_note_gap(), r.w + 2, r.h}
}

skin_sidebar_btn_gap :: proc(usual: f32) -> f32 {return skin_has_list_boxes(active_skin_spec()) ? 4 : usual}

LUNA_HEAD_H  :: f32(25.0)
LUNA_BOX_PAD :: f32(5.0) // over the first row and under the last

@(private = "file")
luna_heading_rect :: proc(r: Rect) -> Rect { // as wide as the box under it, whose edge is outside its rows
	return luna_snap(Rect{r.x - 1, r.y + (r.h - LUNA_HEAD_H) * 0.5, r.w + 2, LUNA_HEAD_H})
}

// Search and New, as wide as the boxes under them. `last`: nothing stands at the right of it.
skin_sidebar_control_rect :: proc(r: Rect, th: ^Theme, last := true) -> Rect {
	if !skin_is_luna(th) do return r
	return Rect{r.x - 1, math.floor(r.y), r.w + (last ? 2 : 1), r.h}
}

// A box's heading: white, turning blue to the right.
skin_draw_list_heading :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	if !skin_is_luna(th) do return false
	luna_push(dl, luna_heading_rect(r), LUNA_GRAD, 2, {1, 1, 1, 1}, rgba_hex(0xC7D4F6), 4, 1)
	return true
}

skin_draw_heading_text :: proc(dl: ^Draw_List, text: string, x: f32, r: Rect, max_w, pt: f32, hovered: bool, th: ^Theme) {
	draw_text_ellipsized(dl, text, x, Rect{r.x, r.y + 1, r.w, r.h}, max_w, pt, hovered ? rgba_hex(0x3B7BE8) : LUNA_LINK, .Bold)
}

// What the boxes give up for a scrollbar beside them.
skin_list_bar_w :: #force_inline proc() -> f32 {
	return skin_has_list_boxes(active_skin_spec()) ? LUNA_BAR_W : 0
}

// Room at a heading's end for the button that folds it.
skin_list_chevron_w :: #force_inline proc() -> f32 {
	return skin_has_list_boxes(active_skin_spec()) ? 22.0 : 0.0
}

skin_draw_list_chevron :: proc(dl: ^Draw_List, hr: Rect, open, hovered: bool, th: ^Theme) {
	if !skin_is_luna(th) do return
	r := Rect{math.round(hr.x + hr.w - 22), math.round(hr.y + hr.h * 0.5 - 8.5), 17, 17}
	draw_shadow(dl, r, 8.5, 2.0, 1.0, Color{0.16, 0.24, 0.55, 0.40})
	draw_rect(dl, r, Color{1, 1, 1, 1}, 8.5)
	ink := hovered ? rgba_hex(0x428EFF) : rgba_hex(0x003CA5)
	for dy in ([2]f32{-2, 2}) do draw_ui_icon(dl, open ? .Chevron_Up : .Chevron_Down, r.x + 8.5, r.y + 8.5 + dy, 8.0, ink)
}

@(private = "file")
luna_draw_box :: proc(dl: ^Draw_List, x, w, top, bot: f32, a: f32 = 1) {
	if bot - top < 6 do return
	fill := LUNA_BOX
	fill[3] = a
	draw_rect(dl, luna_snap(Rect{x - 1, top, w + 2, bot - top}), fill, 0, Color{1, 1, 1, a}, 1)
}

// The boxes under the list's rows: one a project, and one for every other run of rows.
skin_draw_list_boxes :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme) {
	if !skin_is_luna(th) || sg.row_count == 0 do return
	g := &sg.sbg
	x, w := sg.rows[0].r.x, sg.rows[0].r.w
	for grp in 0 ..< sg.group_count {
		if !g.folder_vis[grp] do continue
		if (sb_drag_floating(&app.sb_drag) && app.sb_drag.kind == .Group && app.sb_drag.src_idx == grp) || sb_settling(app, .Group, grp) do continue
		off := app.groups[grp].y_off_sp.value
		h := sg.group_hdr_r[grp]
		if sg.group_end_y[grp] <= h.y + h.h + SBG_FOLDER_GAP_IN + 1 do continue // folded
		top := luna_heading_rect(h)
		luna_draw_box(dl, x, w, top.y + top.h - 1 + off, sg.group_end_y[grp] - 2 + LUNA_BOX_PAD + off)
	}
	Part :: struct {top, bot, a: f32}
	parts: [len(sg.rows) + MAX_GROUPS + 2]Part = ---
	n := 0
	add :: proc(parts: []Part, n: ^int, r: Rect, a: f32 = 1) { // in order down the list: rows on their way are not
		if r.w <= 0 || n^ >= len(parts) do return
		i := n^
		for ; i > 0 && parts[i - 1].top > r.y; i -= 1 do parts[i] = parts[i - 1]
		parts[i] = {r.y, r.y + r.h, a}
		n^ += 1
	}
	sheet: Part // Closed on its way: over the list, with its chats
	for ri in 0 ..< sg.row_count {
		row, m := sg.rows[ri], g.meta[ri]
		if row.kind == .Search || row.kind == .New_Chat || m.in_folder || m.fade >= 0.99 do continue
		if g.closed_moving && m.section == .Settled {
			if sheet.a == 0 do sheet.top = row.r.y
			sheet.bot, sheet.a = row.r.y + row.r.h, 1
			continue
		}
		add(parts[:], &n, row.r, 1 - m.fade)
	}
	if !g.closed_moving do add(parts[:], &n, g.closed_more_r)
	for r in g.quiet_r[:sg.group_count] do add(parts[:], &n, r)
	add(parts[:], &n, g.quiet_more_r)
	for i := 0; i < n; {
		p := parts[i]
		for i += 1; i < n && parts[i].top - p.bot <= LUNA_BOX_PAD * 2 + 2; i += 1 do p.bot, p.a = max(p.bot, parts[i].bot), max(p.a, parts[i].a)
		luna_draw_box(dl, x, w, p.top - LUNA_BOX_PAD, p.bot + LUNA_BOX_PAD, p.a)
	}
	if sheet.a > 0 {
		old, fade := dl.clip, dl.fade
		dl.clip, dl.fade = {}, {}
		_ = clip_push(dl, sg.list_vp_r)
		luna_draw_box(dl, x, w, sheet.top - LUNA_BOX_PAD, sheet.bot + LUNA_BOX_PAD)
		dl.clip, dl.fade = old, fade
	}
}

// The window's status bar, across the sidebar's foot.
luna_draw_status :: proc(dl: ^Draw_List, r: Rect) {
	draw_rect(dl, r, LUNA_FACE)
	for c, i in ([3]u32{0xACA899, 0xD7D4C5, 0xE8E5D4}) do draw_rect(dl, Rect{r.x, r.y + f32(i), r.w, 1}, rgba_hex(c))
}
