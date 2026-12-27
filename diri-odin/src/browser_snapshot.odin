package diri

// ── Browser panes under overlays ─────────────────────────────────────────────
//
// The WKWebView is a native view above the Metal layer, so anything Metal draws over a browser
// pane (⌘K palette, menus, sidebar peek, drag previews) would be hidden behind the live page.
// While a pane is covered, diri_os_browser_obscure snapshots the page, hides the live view and
// this draws the snapshot in its place, so the page stays visible behind the overlay. When the
// overlay closes, diri_os_browser_set_frame shows the live view again and gives back its focus.

// Kind-4 quad: samples the browser snapshot texture (shader.metal, texture(2)).
// `left`, `right`: its bottom corners that are the sheet's, and round (sheet_edge.odin).
draw_browser_snapshot :: proc(dl: ^Draw_List, r: Rect, left := false, right := false) {
	if !left && !right {
		snapshot_part(dl, r, 0)
		return
	}
	old := dl.clip
	defer dl.clip = old
	rad := skin_spec(g_app.skin).sheet_radius - 1
	if rad <= 0 {
		snapshot_part(dl, r, 0)
		return
	}
	mid := r.w * 0.5
	parts := [3]Rect{{r.x, r.y, r.w, r.h - rad}, {r.x, r.y + r.h - rad, mid, rad}, {r.x + mid, r.y + r.h - rad, r.w - mid, rad}}
	for p, i in parts {
		dl.clip = old
		_ = clip_push(dl, p)
		snapshot_part(dl, r, (i == 1 && left) || (i == 2 && right) ? rad : 0)
	}
}

@(private = "file")
snapshot_part :: proc(dl: ^Draw_List, r: Rect, radius: f32) {
	draw_push(dl, Quad{
		corner_radius = radius,
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = 1, g = 1, b = 1, a = 1,
		kind = 4,
		u0 = 0, v0 = 0, u1 = 1, v1 = 1,
	})
}

// Presents a browser pane that an overlay covers this frame. While the snapshot is pending the live
// view stays up (its slot is kept in the visible list); once ready the snapshot is drawn instead.
// Returns what is there: 0 the live view still, 1 the snapshot, -1 nothing.
browser_present_obscured :: proc(dl: ^Draw_List, slot: i32, r: Rect, left, right: bool, vis_slots: ^[4]i32, vis_n: ^int) -> (shown: i32) {
	if slot < 0 do return -1
	shown = diri_os_browser_obscure(slot)
	switch shown {
	case 0:
		if wave_covers() do return // better a blank pane for a moment than a page on top of the wave
		tip_page_shown(r)
		if vis_n^ < len(vis_slots) {
			vis_slots[vis_n^] = slot
			vis_n^ += 1
		}
	case 1:
		draw_browser_snapshot(dl, r, left, right)
	}
	return
}
