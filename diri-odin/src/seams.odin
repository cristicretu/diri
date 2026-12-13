package diri

import "core:testing"

// Resize dividers: between split panes, and between the sidebar and the sheet.
//
// The line is 1pt; what takes the pointer is wider, and lopsided. What sits left of a line ends in
// a scroll bar, so the line reaches only SEAM_BEFORE into it; what sits right of it starts with
// empty padding (12pt or more everywhere but in a web page), so there's room for SEAM_AFTER.
//
// A web page is a native view above everything drawn here. It keeps clear of the line and its grip
// (seam_page_rect), and platform_macos.m takes presses and the cursor in the grab area before the
// page sees them (diri_os_set_seams).

SEAM_BEFORE :: f32(5.0)
SEAM_AFTER  :: f32(9.0)

// Around a vertical line at `x`.
seam_grab_x :: proc(x, y, h: f32) -> Rect {return Rect{x - SEAM_BEFORE, y, SEAM_BEFORE + SEAM_AFTER, h}}
// Around a horizontal line at `y`: the last text row or composer above, a header's padding below.
seam_grab_y :: proc(y, x, w: f32) -> Rect {return Rect{x, y - SEAM_BEFORE, w, SEAM_BEFORE + SEAM_AFTER - 2}}

// A split pane's page, off the dividers beside and below it: the grip is 3pt, one before the line.
seam_page_rect :: proc(page, sheet: Rect) -> Rect {
	r := page
	if r.x > sheet.x + 0.5 {
		r.x += 2
		r.w -= 2
	}
	if r.x + r.w < sheet.x + sheet.w - 0.5 do r.w -= 1
	if r.y + r.h < sheet.y + sheet.h - 0.5 do r.h -= 1
	return r
}

// Tells the platform where this frame's dividers can be grabbed. None under an overlay.
seams_publish :: proc(app: ^App_State, sidebar_r: Rect, active_si: int, blocked: bool) {
	out: [MAX_SPLIT_PANES + 1][5]f32
	n := 0
	if !blocked {
		if app.sidebar_open {
			out[n] = {sidebar_r.x, sidebar_r.y, sidebar_r.w, sidebar_r.h, 0}
			n += 1
		}
		if active_si >= 0 {
			for di in 0 ..< app.splits[active_si].pane_count - 1 {
				r := app.split_vis.pane_seam_r[di]
				out[n] = {r.x, r.y, r.w, r.h, app.split_vis.seam_col[di] ? 1 : 0}
				n += 1
			}
		}
	}
	diri_os_set_seams(&out[0][0], i32(n))
}

@(test)
test_seam_page_keeps_off_the_dividers :: proc(t: ^testing.T) {
	sheet := Rect{244, 8, 800, 700}
	testing.expect_value(t, seam_page_rect(Rect{244, 80, 800, 628}, sheet), Rect{244, 80, 800, 628}) // alone: edge to edge
	right := seam_page_rect(Rect{644, 80, 400, 628}, sheet)
	testing.expect_value(t, right, Rect{646, 80, 398, 628})
	left := seam_page_rect(Rect{244, 80, 400, 628}, sheet)
	testing.expect_value(t, left, Rect{244, 80, 399, 628})
	above := seam_page_rect(Rect{244, 80, 800, 300}, sheet)
	testing.expect_value(t, above.h, 299)
}

@(test)
test_split_divider_grab_does_not_jump :: proc(t: ^testing.T) {
	sp := Split_Tab{active = true, pane_count = 2}
	split_reset_weights(&sp)
	vis: Split_Visual_State
	sheet := Rect{0, 0, 1000, 600}
	split_compute_pane_layout(&sp, &vis, sheet, 36, 96)
	g := vis.pane_seam_r[0]
	testing.expect(t, g.w >= 14 && g.x < 500 && g.x + g.w > 500 && g.y == 36 && g.h == 564, "wide, around the line, from under the toolbar row down")
	// Grabbed at the area's far edge: the line stays, then follows the pointer one to one.
	px := g.x + g.w - 1
	off := px - vis.seam_line[0].x
	split_resize_divider(&sp, sheet, 0, px - off)
	split_compute_pane_layout(&sp, &vis, sheet, 36, 96)
	testing.expect_value(t, vis.seam_line[0].x, 500)
	split_resize_divider(&sp, sheet, 0, px + 60 - off)
	split_compute_pane_layout(&sp, &vis, sheet, 36, 96)
	testing.expect_value(t, vis.seam_line[0].x, 560)
}
