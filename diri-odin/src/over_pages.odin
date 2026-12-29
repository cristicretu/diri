package diri

import "core:testing"

// ── Tooltips and hover cards over a web page ─────────────────────────────────
//
// A web page is a native view above everything Metal draws. Menus swap it for a picture of itself
// (browser_snapshot.odin); a tooltip can't: a hover would freeze the page, stop its video and take
// its focus. So what is drawn between over_pages_begin and over_pages_end, when it would touch a live
// page, leaves the window's quads and goes to a small layer above the page, only as large as itself
// (over_pages.inc.m). The page keeps running and still gets the pointer. With no page under it,
// nothing changes. The layer exists only while something is on it.

OVER_PAGES_MAX :: 2 // the row card and a tooltip, one fading out while the other comes in

Over_Pages :: struct {
	quads: [dynamic]Quad, // this frame's; kept between frames, so it grows once
	rects: [OVER_PAGES_MAX]Rect,
	spans: [OVER_PAGES_MAX][2]i32,
	n:     int,
}

Over_Pages_Mark :: struct {
	on: bool, // it goes above the page
	q0: i32,
	r:  Rect,
}

g_over_pages: Over_Pages

over_pages_frame_begin :: proc() {
	clear(&g_over_pages.quads)
	g_over_pages.n = 0
}

// `r` is where the surface rests (not where it is mid-entrance: the layer keeps one size), `spread`
// how far its shadow reaches past that. Call after this frame's pages are placed.
over_pages_begin :: proc(dl: ^Draw_List, r: Rect, spread: f32) -> (m: Over_Pages_Mark) {
	if g_over_pages.n >= OVER_PAGES_MAX do return
	out := Rect{r.x - spread, r.y - spread, r.w + spread * 2, r.h + spread * 2}
	for p in g_tip.pages[:g_tip.page_n] {
		hit := rect_intersect(out, p)
		if hit.w > 0 && hit.h > 0 do return {on = true, q0 = dl.count, r = out}
	}
	return
}

over_pages_end :: proc(dl: ^Draw_List, m: Over_Pages_Mark) {
	if !m.on || dl.count <= m.q0 do return
	o := &g_over_pages
	from := i32(len(o.quads))
	append(&o.quads, ..dl.quads[m.q0:dl.count])
	dl.count = m.q0
	o.rects[o.n] = m.r
	o.spans[o.n] = {from, i32(len(o.quads))}
	o.n += 1
}

// Last thing in a frame: the quads ride in the frame's own buffer, after the ones the window draws.
over_pages_frame_end :: proc(dl: ^Draw_List, hidden: bool) {
	o := &g_over_pages
	n := i32(len(o.quads))
	if hidden || o.n == 0 || dl.count + n > dl.cap {
		diri_os_over_pages_set(nil, nil, 0)
		return
	}
	copy(dl.quads[dl.count:dl.count + n], o.quads[:])
	spans := o.spans
	for &s in spans[:o.n] do s += {dl.count, dl.count}
	diri_os_over_pages_set(&o.rects[0], &spans[0], i32(o.n))
}

@(test)
test_over_pages_takes_only_what_touches_a_page :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	saved := g_tip
	defer {
		g_tip = saved
		delete(g_over_pages.quads)
		g_over_pages = {}
	}
	quads: [16]Quad
	dl := Draw_List{quads = raw_data(quads[:]), cap = len(quads)}
	draw :: proc(dl: ^Draw_List, r: Rect) {
		m := over_pages_begin(dl, r, 10)
		draw_rect(dl, r, Color{1, 1, 1, 1}, 4)
		over_pages_end(dl, m)
	}
	tip_frame_begin(0, 0)
	over_pages_frame_begin()
	draw_rect(&dl, Rect{0, 0, 800, 600}, Color{0, 0, 0, 1}, 0)
	base := dl.count

	// No live page: drawn in the window like everything else.
	draw(&dl, Rect{300, 100, 100, 50})
	testing.expect(t, dl.count > base && g_over_pages.n == 0)

	// A page beside it: still the window's. One under it, or under its shadow: above the page.
	tip_page_shown(Rect{0, 0, 280, 600})
	base = dl.count
	draw(&dl, Rect{300, 100, 100, 50})
	testing.expect(t, dl.count > base && g_over_pages.n == 0)
	base = dl.count
	draw(&dl, Rect{200, 100, 100, 50})
	testing.expect(t, dl.count == base && g_over_pages.n == 1)
	draw(&dl, Rect{285, 300, 100, 50})
	testing.expect(t, dl.count == base && g_over_pages.n == 2)
	testing.expect_value(t, g_over_pages.rects[0], Rect{190, 90, 120, 70})
	testing.expect(t, g_over_pages.spans[0][1] == g_over_pages.spans[1][0], "each has its own quads")

	// The window's count is untouched; the layer's quads sit after it.
	over_pages_frame_end(&dl, false)
	testing.expect_value(t, dl.count, base)
	testing.expect_value(t, quads[base].x, f32(200))
}
