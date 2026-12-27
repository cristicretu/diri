package diri

// The Blades skin material (skin.odin, `chrome_material = .Blades`): one coloured panel across the
// window, held between silver blades. Kind 37 in shader.metal and plat/quad.shader draws it; every
// colour comes from the skin's palette:
//   canvas_bg       the panel              titlebar_right  its header and footer, and every dark line
//   chrome_bg       the silver blades      titlebar_fg     ink on the header and footer
//   selection_top   the light on a selected row
//
// The panel is drawn in window coordinates wherever it shows, so a part drawn again over scrolled
// content (header, composer tray, a pane) meets the rest without a seam.

import "core:math"
import "core:testing"

QUAD_SKIN_BLADES :: f32(37.0)

BLADE_BOW :: f32(16.0) // how far a blade's edge bows into the panel
BLADE_BOW_RIGHT :: f32(11.0)
BLADE_W :: f32(35.0) // one blade in the stack
BLADE_LEAD :: f32(8.0) // the least of the outermost blade that shows
BLADE_TAB_Y :: f32(84.0)
BLADE_MAX :: 6
BLADE_LABEL_PT :: f32(14.0)

Blades_Mode :: enum u8 {
	Panel  = 0,
	Stack  = 1,
	Right  = 2,
	Row    = 3,
	Box    = 4,
	Button = 5,
	Field  = 6,
	Tube   = 7,
	Orb    = 8,
}

skin_is_blades :: #force_inline proc(th: ^Theme) -> bool {
	return theme_skin(th).chrome_material == .Blades
}

// Room at the window's sides that a skin keeps for its frame. Narrow windows give up blades first.
skin_frame_left :: proc(width: f32) -> f32 {
	want := active_skin_spec().frame_left
	if want <= 0 do return 0
	return math.round(clamp(width * 0.105, min(want, BLADE_BOW + BLADE_LEAD + BLADE_W), want))
}
skin_frame_right :: proc(width: f32) -> f32 {
	want := active_skin_spec().frame_right
	if want <= 0 do return 0
	return math.round(clamp(width * 0.03, min(want, 18.0), want))
}

blades_push :: proc(dl: ^Draw_List, r: Rect, mode: Blades_Mode, fill, edge: Color, shape: [3]f32 = {}, param: f32 = 0) {
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = fill[0], g = fill[1], b = fill[2], a = fill[3],
		border_r = edge[0], border_g = edge[1], border_b = edge[2], border_a = edge[3],
		corner_radius = shape[0], border_width = shape[1], shadow_blur = shape[2],
		kind = QUAD_SKIN_BLADES,
		u0 = f32(mode), v0 = param, u1 = f32(mode), v1 = param,
	})
}

blades_header_h :: proc() -> f32 {
	return shell_top_y() + toolbar_row_height(toolbar_row_center_y())
}

blades_window :: proc() -> (w, h: f32) {
	return g_app.win_w > 0 ? g_app.win_w : 1280, g_app.win_h > 0 ? g_app.win_h : 800
}

// The part of the panel inside `r`. `shade`: how far it goes toward the header's darker colour.
blades_draw_panel :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, alpha: f32 = 1, shade: f32 = 0) {
	sp := theme_skin(th)
	w, h := blades_window()
	left, right := skin_frame_left(w), skin_frame_right(w)
	bow_l := left > 0 ? BLADE_BOW : f32(0)
	bow_r := right > 0 ? BLADE_BOW_RIGHT : f32(0)
	hdr := blades_header_h()
	panel := Rect{left - bow_l, 0, w - left - right + bow_l + bow_r, h}
	edge := sp.titlebar_right
	edge[3] = hdr
	fill := mix_rgb(sp.panel_bg, sp.titlebar_right, shade, alpha)
	old := clip_push(dl, r)
	blades_push(dl, panel, .Panel, fill, edge, {sp.footer_band, bow_l, bow_r})
	dl.clip = old
}

// Which project each tab stands for, from the panel outwards: the one on screen, then the ones
// before it in the sidebar, round again from the end.
blades_tabs :: proc(app: ^App_State, out: ^[BLADE_MAX]int, room: int) -> (n: int) {
	if app.group_count <= 0 do return 0
	at := app.new_chat_group
	if app.active_agent >= 0 && app.active_agent < app.agent_count do at = app.agents[app.active_agent].group
	if at < 0 || at >= app.group_count do at = 0
	for n < min(room, app.group_count, BLADE_MAX) {
		out[n] = at
		n += 1
		at = (at + app.group_count - 1) %% app.group_count
	}
	return
}

@(private = "file")
blades_stack :: proc(width: f32) -> (left: f32, count: int) {
	left = skin_frame_left(width)
	if left <= 0 do return
	return left, clamp(int((left - BLADE_BOW - BLADE_LEAD) / BLADE_W), 1, BLADE_MAX)
}

@(private = "file")
blades_bow :: proc(y, h, bulge: f32) -> f32 { // blades_bow in the shaders
	t := (y / max(h, 1.0) - 0.47) / 0.53
	return bulge * (1.0 - t * t)
}

// Where tab `i` (0 = beside the panel) answers the pointer.
blades_tab_rect :: proc(width, height: f32, i: int) -> Rect {
	left, count := blades_stack(width)
	if i < 0 || i >= count do return {}
	y := BLADE_TAB_Y + f32(i) * 11.0
	bot := height * 0.68
	x := left - BLADE_BOW - f32(i + 1) * BLADE_W + blades_bow((y + bot) * 0.5, height, BLADE_BOW)
	return Rect{x, y, BLADE_W, max(0, bot - y)}
}

// A press on a blade opens that project's newest session.
blades_mouse_down :: proc(app: ^App_State, width, height, mx, my: f32) -> bool {
	if active_skin_spec().chrome_material != .Blades do return false
	tabs: [BLADE_MAX]int
	_, count := blades_stack(width)
	for i in 1 ..< blades_tabs(app, &tabs, count) {
		if !rect_contains(blades_tab_rect(width, height, i), mx, my) do continue
		best := -1
		for &a, ai in app.agents[:app.agent_count] {
			if a.group != tabs[i] || a.archived do continue
			if best < 0 || a.sort_ts > app.agents[best].sort_ts do best = ai
		}
		if best >= 0 do select_agent(app, best)
		return true
	}
	return false
}

// The silver blades, over the panel's edges.
skin_draw_frame :: proc(dl: ^Draw_List, app: ^App_State, width, height: f32, th: ^Theme, mx, my: f32) {
	sp := theme_skin(th)
	if sp.chrome_material != .Blades do return
	silver := sp.chrome_bg
	if left, count := blades_stack(width); left > 0 {
		tabs: [BLADE_MAX]int
		n := blades_tabs(app, &tabs, count)
		edge := sp.panel_bg
		edge[3] = f32(count)
		blades_push(dl, Rect{0, 0, left, height}, .Stack, silver, edge, {BLADE_W, BLADE_BOW, BLADE_TAB_Y}, f32(n))
		for i in 0 ..< n {
			r := blades_tab_rect(width, height, i)
			ink := th.dark ? Color{0x08 / 255.0, 0x16 / 255.0, 0x08 / 255.0, 1.0} : th.text
			ink[3] = i == 0 ? 0.86 : (rect_contains(r, mx, my) ? 0.92 : 0.68)
			blades_draw_label(dl, group_label(&app.groups[tabs[i]], app.locale), r, height, ink)
		}
	}
	skin_draw_frame_right(dl, width, height, th)
}

// The blade on the right by itself: the canvas's tiles run on under it, so it goes over them again.
skin_draw_frame_right :: proc(dl: ^Draw_List, width, height: f32, th: ^Theme) {
	sp := theme_skin(th)
	if sp.chrome_material != .Blades do return
	if right := skin_frame_right(width); right > 0 {
		blades_push(dl, Rect{width - right, 0, right, height}, .Right, sp.chrome_bg, sp.titlebar_right, {0, BLADE_BOW_RIGHT, 0})
	}
}

// A tab's name, read from the top down, following the bow of its blade.
@(private = "file")
blades_draw_label :: proc(dl: ^Draw_List, label: string, tab: Rect, height: f32, ink: Color) {
	if len(label) == 0 || tab.h < 40 do return
	box := Rect{0, 0, tab.h - 26.0, BLADE_LABEL_PT * 1.4}
	q0 := dl.count
	old_clip, old_fade := dl.clip, dl.fade
	dl.clip, dl.fade = {}, {}
	draw_text_ellipsized(dl, label, 0, box, box.w, BLADE_LABEL_PT, ink, .Regular)
	dl.clip, dl.fade = old_clip, old_fade
	base_x := tab.x - blades_bow(tab.y + tab.h * 0.5, height, BLADE_BOW)
	for &q in dl.quads[q0:dl.count] {
		if q.kind < 0.5 || q.kind > 1.5 do continue
		along, across := q.x + q.w * 0.5, q.y + q.h * 0.5 - box.h * 0.5
		cy := tab.y + 13.0 + along
		cx := base_x + blades_bow(cy, height, BLADE_BOW) + BLADE_W * 0.47 - across
		q.x, q.y = cx - q.w * 0.5, cy - q.h * 0.5
		q.kind = 1.25 // a glyph turned round its middle
		q.corner_radius = math.PI * 0.5
		q.clip_x, q.clip_y, q.clip_w, q.clip_h = 0, 0, 0, 0 // the clip was the flat text's
	}
}

// Ink over the panel or its bands: light ink gets a dark edge under it, dark ink a faint light one.
blades_draw_ink :: proc(dl: ^Draw_List, text: string, x: f32, r: Rect, max_w, pt: f32, col: Color, style: Font_Style) {
	light := col[0] + col[1] + col[2] > 1.8
	under := light ? Color{0, 0, 0, INK_SHADOW * col[3]} : Color{1, 1, 1, 0.22 * col[3]}
	// Where the whole list shades its light ink (draw_text), it has the edge already.
	if !(light && ink_shaded(dl, col)) do draw_text_ellipsized(dl, text, x + (light ? f32(1) : 0), Rect{r.x, r.y + 1.0, r.w, r.h}, max_w, pt, under, style)
	draw_text_ellipsized(dl, text, x, r, max_w, pt, col, style)
}

// A framed box: menus, cards, code. `title_h` gives it the strip a heading sits on; `panel` shades it as
// the panel is shaded, for a dialog.
blades_draw_box :: proc(dl: ^Draw_List, r: Rect, radius: f32, fill: Color, th: ^Theme, title_h: f32 = 0, alpha: f32 = 1, panel: bool = false) {
	edge := theme_skin(th).titlebar_right
	edge = Color{edge[0] * 0.62, edge[1] * 0.62, edge[2] * 0.62, 0.95 * alpha}
	f := fill
	f[3] *= alpha
	blades_push(dl, r, .Box, f, edge, {radius, panel ? 1 : 0, 0}, title_h)
}

BLADES_ROW_SHADOW :: f32(8.0)

blades_draw_row_light :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, k: f32) {
	sp := theme_skin(th)
	top := sp.selection_top
	top[3] = 1
	blades_push(dl, Rect{r.x, r.y, r.w, r.h + BLADES_ROW_SHADOW}, .Row, top, sp.titlebar_right, {0, 0, BLADES_ROW_SHADOW}, k)
}

// The thin dark rule under a row in a list, with light under it.
skin_draw_row_rule :: proc(dl: ^Draw_List, x, y, w: f32, th: ^Theme) {
	sp := theme_skin(th)
	if sp.selection_style != .Blades_Light do return
	c := sp.titlebar_right
	draw_rect(dl, Rect{x, y, w, 1.0}, Color{c[0], c[1], c[2], 0.80})
	draw_rect(dl, Rect{x, y + 1.0, w, 1.0}, Color{1, 1, 1, 0.16})
}

// What the rows of a split stand on: a shade between two rules, no box, since the row's light and the
// rail round it are outlines already.
blades_draw_split_ground :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) {
	c := theme_skin(th).titlebar_right
	draw_rect(dl, r, Color{c[0], c[1], c[2], 0.20})
	skin_draw_row_rule(dl, r.x, r.y - 1.0, r.w, th)
}

// The light behind a selected row whose hit rect stops short of its split's map: it runs on under the map.
skin_row_light_rect :: proc(r: Rect, map_w: f32, th: ^Theme) -> Rect {
	return skin_is_blades(th) ? Rect{r.x, r.y, r.w + map_w, r.h} : r
}

// What a mention, a file or a command named in a message stands on: a small button of the panel's green,
// which reads on the pale fields and bubbles it is put in. False under every other skin.
skin_draw_chip :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, hovered := false, alpha: f32 = 1) -> bool {
	if !skin_is_blades(th) do return false
	c := theme_skin(th).titlebar_right
	fill := mix_rgb(surface_color(th, 1), surface_color(th, 3), 0.45, alpha)
	r := Rect{r.x, r.y + 0.5, r.w, r.h - 1.0} // air between chips on neighbouring lines
	blades_push(dl, r, .Button, fill, Color{c[0] * 0.62, c[1] * 0.62, c[2] * 0.62, alpha}, {min(5.0, r.h * 0.5), 0, 0}, hovered ? 1 : 0)
	return true
}

// The rail down the right of the sidebar's list. It opens round the selected row, or its whole split, `sel`.
blades_draw_rail :: proc(dl: ^Draw_List, x, top, bot: f32, sel: Rect, th: ^Theme) {
	if bot - top < 20 do return
	c := theme_skin(th).titlebar_right
	part :: proc(dl: ^Draw_List, x, y0, y1: f32, open_top, open_bot: bool, c: Color) {
		if y1 - y0 < 6 do return
		// Only the box's right side shows: the rest is outside the clip.
		r := Rect{x - 60, open_top ? y0 - 20 : y0, 60, (open_bot ? y1 + 20 : y1) - (open_top ? y0 - 20 : y0)}
		old := clip_push(dl, Rect{x - 9, y0, 11, y1 - y0})
		draw_rect(dl, Rect{x - 4, y0 + (open_top ? f32(0) : 3), 3, y1 - y0 - (open_top ? f32(0) : 3) - (open_bot ? f32(0) : 3)}, Color{c[0] * 0.7, c[1] * 0.7, c[2] * 0.7, 0.22})
		draw_rect(dl, r, {}, 7, Color{c[0] * 0.7, c[1] * 0.7, c[2] * 0.7, 0.72}, 1.0)
		draw_rect(dl, rect_inset(r, -1.0), {}, 8, Color{1, 1, 1, 0.34}, 1.0)
		dl.clip = old
	}
	if sel.h > 0 && sel.y + sel.h > top && sel.y < bot {
		part(dl, x, top, sel.y + 1, true, false, c)
		part(dl, x, sel.y + sel.h, bot, false, true, c)
		return
	}
	part(dl, x, top, bot, true, true, c)
}

// True for a control on the band along the window's bottom (`footer_band`).
skin_on_footer :: proc(r: Rect, th: ^Theme) -> bool {
	band := theme_skin(th).footer_band
	if band <= 0.5 do return false
	_, h := blades_window()
	return r.y + r.h * 0.5 > h - band
}

// The theme for what is drawn at `r`: on the footer band, the header's ink instead of the panel's.
skin_footer_theme :: proc(th: ^Theme, r: Rect) -> Theme {
	out := th^
	sp := theme_skin(th)
	if skin_on_footer(r, th) && sp.titlebar_fg[3] > 0.01 {
		fg := sp.titlebar_fg
		out.text = fg
		out.text_secondary = Color{fg[0], fg[1], fg[2], 1.0}
		out.text_muted = Color{fg[0], fg[1], fg[2], 0.94}
	}
	return out
}

// Where a pane that is not a chat keeps its content: a terminal, a note and a diff are pages of their own,
// held off the panel's edges and its footer band. Every other skin gives the pane back as it is.
skin_page_rect :: proc(r: Rect) -> Rect {
	sp := active_skin_spec()
	if sp.footer_band <= 0.5 || r.w < 60 || r.h < 60 do return r
	bot := skin_page_floor(r.y + r.h) - 10.0
	return Rect{r.x + 10.0, r.y + 8.0, r.w - 20.0, max(0, bot - r.y - 8.0)}
}

// Where the room above a skin's footer band ends, for what reaches down to `bottom`.
skin_page_floor :: proc(bottom: f32) -> f32 {
	band := active_skin_spec().footer_band
	if band <= 0.5 do return bottom
	_, h := blades_window()
	return min(bottom, h - band)
}

// The page under `r`, which is what skin_page_rect gave.
skin_draw_page :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) {
	if theme_skin(th).footer_band <= 0.5 || r.h <= 0 do return
	blades_draw_box(dl, rect_inset(r, -3.0), theme_skin(th).card_radius, surface_color(th, 3), th)
}

// The theme a page's content is drawn with: its ground is the page.
skin_page_theme :: proc(th: ^Theme) -> Theme {
	out := th^
	if theme_skin(th).footer_band > 0.5 do out.surfaces[1] = th.surfaces[3]
	return out
}

// Whether light ink reads on the coloured panel itself. A plugin's panel can be too pale for it.
skin_panel_light_ink :: proc(th: ^Theme) -> bool {
	if th.dark || !skin_is_blades(th) do return false
	return contrast_ratio({1, 1, 1, 1}, theme_skin(th).panel_bg) >= 3
}

// White ink for whatever stands on the coloured panel itself: prose, headings, the lines over the
// composer, lists over a veil. Cards, inputs, bubbles, code blocks and menus keep the skin's dark ink.
// The panel is too light for white to reach 4.5:1 everywhere, so nothing here is dimmed much, and
// draw_text puts a dark edge under it.
blades_panel_theme :: proc(th: ^Theme) -> Theme {
	out := th^
	if !skin_panel_light_ink(th) do return out
	out.text           = Color{1.0, 1.0, 1.0, 1.0}
	out.text_secondary = Color{0.97, 1.0, 0.96, 1.0}
	out.text_muted     = Color{0.93, 0.985, 0.92, 1.0}
	out.hover_fill     = Color{0.0, 0.0, 0.0, 0.22}
	out.border         = Color{1.0, 1.0, 1.0, 0.28}
	out.border_strong  = Color{1.0, 1.0, 1.0, 0.44}
	out.tok[.Link]     = Color{0.91, 0.99, 1.0, 1.0}
	return out
}

// True for a theme blades_panel_theme gave out.
skin_on_panel :: #force_inline proc(th: ^Theme) -> bool {
	return !th.dark && th.text[0] > 0.9 && skin_is_blades(th)
}

// A colour that says something (an error, a wait, a logo) keeps its hue on the coloured panel but is
// lightened until it reads there. `band`: on the header or the footer. As it is on any other ground.
skin_panel_tone :: proc(th: ^Theme, c: Color, band := false) -> Color {
	if !skin_on_panel(th) do return c
	sp := theme_skin(th)
	return tone_until_read(c, {1, 1, 1, 1}, band ? mix_rgb(sp.titlebar_right, sp.panel_bg, 0.75, 1) : sp.panel_bg)
}

// An agent's logo in its own colour, as far as that reads: lighter on the coloured panel, darker on a
// skin's pale bars and buttons. The app's own look keeps the colours as they are.
skin_logo_tone :: proc(th: ^Theme, c: Color, band := false) -> Color {
	if skin_on_panel(th) do return skin_panel_tone(th, c, band)
	sp := theme_skin(th)
	if th.dark || sp.chrome_material == .Flat do return c
	if sp.chrome_material == .Blades do return tone_until_read(c, {0, 0, 0, 1}, mix_rgb(surface_color(th, 1), surface_color(th, 3), 0.45, 1)) // a button's face
	out := tone_until_read(c, {0, 0, 0, 1}, surface_color(th, 1), 4.2) // its buttons are shaded a good deal darker
	return sp.chrome_bg[3] > 0.9 ? tone_until_read(out, {0, 0, 0, 1}, sp.chrome_bg) : out
}

@(private = "file")
tone_until_read :: proc(c, toward, ground: Color, need: f32 = 3.05) -> Color {
	out := c
	for i in 1 ..= 20 {
		if contrast_ratio({out[0], out[1], out[2], 1}, {ground[0], ground[1], ground[2], 1}) >= need do break
		out = mix_rgb(c, toward, f32(i) * 0.05, c[3])
	}
	return out
}

// Restores dark pale-box ink inside cards/code blocks nested within a Blades panel-themed pass.
blades_box_theme :: proc(th: ^Theme) -> Theme {
	out := th^
	if !skin_on_panel(th) do return out
	out.text           = rgba_hex(0x001500)
	out.text_secondary = rgba_hex(0x041C02)
	out.text_muted     = rgba_hex(0x163612)
	out.hover_fill     = Color{0xF4 / 255.0, 0xF4 / 255.0, 0xF4 / 255.0, 0x4D / 255.0}
	out.border         = rgba_hex(0x4A7C41)
	out.border_strong  = rgba_hex(0x3F7036)
	out.tok[.Link]     = rgba_hex(0x002052)
	return out
}

@(test)
test_blades_frame_gives_way_in_narrow_windows :: proc(t: ^testing.T) {
	old := g_app.skin
	defer g_app.skin = old
	g_app.skin = .Default
	testing.expect_value(t, skin_frame_left(1280), 0)
	testing.expect_value(t, skin_frame_right(1280), 0)

	slot, ok, err := skin_plugin_register_mem("blades-frame", "Blades", transmute([]u8)string(`{"materials":{"chrome":"blades"},"metrics":{"frame_left":118,"frame_right":38,"footer_band":46}}`))
	testing.expect(t, ok, err)
	old_slot := g_app.skin_plugin_slot
	defer g_app.skin_plugin_slot = old_slot
	g_app.skin, g_app.skin_plugin_slot = .Plugin, slot
	testing.expect_value(t, skin_frame_left(1600), 118)
	prev := f32(1e6)
	for w := f32(1600); w >= 500; w -= 50 {
		l := skin_frame_left(w)
		testing.expect(t, l <= prev && l >= BLADE_BOW + BLADE_LEAD + BLADE_W, "the frame shrinks with the window and keeps one blade")
		prev = l
		testing.expect(t, blades_tab_rect(w, 800, 0).w > 0, "the tab beside the panel is always there")
	}
}
