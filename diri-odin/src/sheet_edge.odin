package diri

import "core:testing"

// The sheet's 1pt outline, kept whole whatever a tab draws. A tab fills its room to the edges with
// square fills (a note's ground, a browser's toolbar, the green lines of a diff); here they end inside
// the outline and follow its round corners. A web page is a native view above all of it, and gets
// its place and corners from sheet_page_rect and sheet_page_corners.

SHEET_RADIUS :: f32(14)

// The sheet inside its outline, as drawn: past the window's edges off macOS (sheet_drawn_rect).
sheet_inside :: proc(sheet: Rect, width, height: f32) -> Rect {
	if skin_flush_sheet() do return sheet
	r := sheet_drawn_rect(sheet, width, height)
	return Rect{r.x + 1, r.y + 1, r.w - 2, r.h - 2}
}

// Rounds the square fills drawn since `q0` where they reach a corner of `inside`: each becomes the
// whole rounded shape, seen only through the fill's own rect.
sheet_round_fills :: proc(dl: ^Draw_List, q0: i32, inside: Rect) {
	rad := active_skin_spec().sheet_radius - 1
	if rad <= 0 || inside.w < rad * 2 || inside.h < rad * 2 do return
	x0, x1 := inside.x + rad, inside.x + inside.w - rad
	y0, y1 := inside.y + rad, inside.y + inside.h - rad
	for i in q0 ..< dl.count {
		q := &dl.quads[i]
		if q.kind != 0 || q.corner_radius > 0 || q.border_width > 0 || q.shadow_blur > 0 do continue
		if q.clip_w < 0 || q.clip_h < 0 do continue
		if q.y >= y0 && q.y + q.h <= y1 do continue
		v := rect_intersect(Rect{q.x, q.y, q.w, q.h}, inside)
		if q.clip_w > 0 && q.clip_h > 0 do v = rect_intersect(v, Rect{q.clip_x, q.clip_y, q.clip_w, q.clip_h})
		if v.w <= 0 || v.h <= 0 do continue
		if (v.x >= x0 && v.x + v.w <= x1) || (v.y >= y0 && v.y + v.h <= y1) do continue
		q.x, q.y, q.w, q.h = inside.x, inside.y, inside.w, inside.h
		q.corner_radius = rad
		q.clip_x, q.clip_y, q.clip_w, q.clip_h = v.x, v.y, v.w, v.h
	}
}

// A web page's place: off the dividers (seams.odin) and inside the outline.
sheet_page_rect :: proc(page, sheet: Rect, width, height: f32) -> Rect {
	if active_skin_spec().footer_band > 0.5 do return page // it is held off every edge already (skin_blades.odin)
	return rect_intersect(seam_page_rect(page, sheet), sheet_inside(sheet, width, height))
}

// Which bottom corners of a web page at `r` are the sheet's own, and so are round.
sheet_page_corners :: proc(r, sheet: Rect, width, height: f32) -> (left, right: bool) {
	s := sheet_inside(sheet, width, height)
	if r.y + r.h < s.y + s.h - 0.5 do return
	return r.x <= s.x + 0.5, r.x + r.w >= s.x + s.w - 0.5
}

@(test)
test_sheet_round_fills_only_at_the_corners :: proc(t: ^testing.T) {
	quads: [6]Quad
	dl := Draw_List{quads = raw_data(quads[:]), cap = len(quads)}
	inside := Rect{100, 10, 400, 300}
	dl.clip = inside
	draw_rect(&dl, Rect{99, 100, 402, 20}, Color{1, 0, 0, 1}) // a row half way down
	draw_rect(&dl, Rect{99, 295, 402, 20}, Color{1, 0, 0, 1}) // the last row, over both corners
	draw_rect(&dl, Rect{200, 295, 50, 20}, Color{1, 0, 0, 1}) // at the bottom, between the corners
	draw_rect(&dl, Rect{99, 295, 402, 20}, Color{1, 0, 0, 1}, 6) // has its own corners
	before := quads
	sheet_round_fills(&dl, 0, inside)
	testing.expect_value(t, quads[0], before[0])
	testing.expect_value(t, quads[2], before[2])
	testing.expect_value(t, quads[3], before[3])
	q := quads[1]
	testing.expect_value(t, Rect{q.x, q.y, q.w, q.h}, inside)
	testing.expect_value(t, q.corner_radius, SHEET_RADIUS - 1)
	testing.expect_value(t, Rect{q.clip_x, q.clip_y, q.clip_w, q.clip_h}, Rect{100, 295, 400, 15}) // shows no more than it did
}

@(test)
test_sheet_page_stays_inside_the_outline :: proc(t: ^testing.T) {
	saved := g_chrome
	defer g_chrome = saved
	g_chrome = chrome_default(.Mac)
	sheet := Rect{244, 8, 800, 700}
	alone := sheet_page_rect(Rect{244, 80, 800, 628}, sheet, 1052, 716)
	testing.expect_value(t, alone, Rect{245, 80, 798, 627})
	l, r := sheet_page_corners(alone, sheet, 1052, 716)
	testing.expect(t, l && r, "alone, both bottom corners are the sheet's")
	right := sheet_page_rect(Rect{644, 80, 400, 628}, sheet, 1052, 716)
	l, r = sheet_page_corners(right, sheet, 1052, 716)
	testing.expect(t, !l && r, "right of a divider, only the outer one")
	above := sheet_page_rect(Rect{244, 80, 800, 300}, sheet, 1052, 716)
	l, r = sheet_page_corners(above, sheet, 1052, 716)
	testing.expect(t, !l && !r, "above another pane, neither")
}
