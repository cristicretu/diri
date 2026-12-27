package diri

import "core:math"
import "core:sync"
import "core:testing"

// ── The window's top edge ────────────────────────────────────────────────────
// On macOS the title bar is transparent and the traffic lights float over our content. On Windows
// and Linux the app draws the window's buttons itself, in the corner the desktop puts them. Every
// header, sidebar top and overlay asks this file where it may start and end, so one layout serves
// both sidebar sides on all three.

when NATIVE_PLATFORM {
	foreign import chrome_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign chrome_lib {
		diri_os_traffic_lights_right :: proc() -> f32 ---
	}
	when ODIN_OS != .Darwin {
		@(default_calling_convention = "c")
		foreign chrome_lib {
			diri_os_caption           :: proc(out: ^Os_Caption) ---
			diri_os_set_caption_rects :: proc(xywh: [^]f32, count: i32) ---
		}
	}
}

Chrome_Style :: enum i32 {
	Mac     = 0, // the system draws the buttons, top left
	Windows = 1,
	Linux   = 2,
}

Caption_Button :: enum i32 {
	None     = 0,
	Minimize = 1,
	Maximize = 2,
	Close    = 3,
}

// DiriCaption in platform.h.
Os_Caption :: struct {
	style, count:              i32,
	order:                     [4]Caption_Button, // left to right
	hover, pressed:            Caption_Button,
	left, maximized, active:   bool,
}

Window_Chrome :: struct {
	using os: Os_Caption,
	kind:     Chrome_Style,
}

CHROME_HERE :: Chrome_Style.Windows when ODIN_OS == .Windows else Chrome_Style.Linux when ODIN_OS != .Darwin else Chrome_Style.Mac

// What a window of this kind shows until the desktop says otherwise.
chrome_default :: proc(kind: Chrome_Style) -> Window_Chrome {
	if kind == .Mac do return {kind = .Mac}
	return {kind = kind, os = {style = i32(kind), count = 3, order = {.Minimize, .Maximize, .Close, .None}, active = true}}
}

g_chrome := Window_Chrome{kind = CHROME_HERE, os = {style = i32(CHROME_HERE), count = CHROME_HERE == .Mac ? 0 : 3, order = {.Minimize, .Maximize, .Close, .None}, active = true}}

// Reads the desktop's buttons for this frame.
chrome_frame_begin :: proc() {
	when ODIN_OS != .Darwin {
		c: Os_Caption
		diri_os_caption(&c)
		if c.style != 0 do g_chrome.os = c
	}
}

chrome_mac :: #force_inline proc() -> bool { return g_chrome.kind == .Mac }

@(private = "file")
chrome_zoom :: proc() -> f32 { return (g_app.ui_zoom >= 0.70 && g_app.ui_zoom <= 1.60) ? g_app.ui_zoom : f32(1.0) }

// Space around the sheet. Off macOS the sheet runs to the window's edges, as both desktops' own
// apps do, so the buttons sit in its corner and a throw of the pointer still hits them.
SHELL_INSET_MAC :: f32(8.0)
shell_inset :: proc() -> f32 { return chrome_mac() && !skin_flush_sheet() ? SHELL_INSET_MAC : 0 }
// Top y where the sheet and sidebar toolbar start (below a dedicated OS caption bar when active).
shell_top_y :: proc() -> f32 { return max(shell_inset(), skin_caption_bar_h(), skin_window_frame_px()) }

// ── The window's buttons ─────────────────────────────────────────────────────
// Windows: 46 wide and as tall as the row, flush with the corner, as Terminal and Edge draw them.
// Linux: round 24 buttons, 36 apart. Both keep their size when the app is zoomed.

CAPTION_W_WINDOWS :: f32(46.0)
CAPTION_W_LINUX :: f32(36.0)
CAPTION_EDGE_LINUX :: f32(6.0)

chrome_lane_w :: proc() -> f32 {
	if chrome_mac() || g_chrome.count <= 0 || skin_caption_bar_h() > 0.5 do return 0
	n := f32(g_chrome.count)
	return hw_frame() + (g_chrome.kind == .Windows ? n * CAPTION_W_WINDOWS : n * CAPTION_W_LINUX + CAPTION_EDGE_LINUX) / chrome_zoom()
}
chrome_left_lane :: proc() -> f32 { return g_chrome.left ? chrome_lane_w() : 0 }
chrome_right_lane :: proc() -> f32 { return g_chrome.left ? 0 : chrome_lane_w() }

// True when the window's buttons sit over the sidebar on this side.
chrome_over_sidebar :: proc(side: Sidebar_Side) -> bool {
	if chrome_mac() do return side == .Left
	return g_chrome.count > 0 && g_chrome.left == (side == .Left)
}

// Where the buttons are, in order; also where each one answers the pointer.
chrome_button_rects :: proc(width: f32) -> (r: [4]Rect, n: int) {
	if chrome_mac() do return
	n = clamp(int(g_chrome.count), 0, 4)
	if skin_caption_bar_h() > 0.5 {
		mini_r, max_r, close_r := skin_caption_btn_rects(width)
		for i in 0 ..< n {
			switch g_chrome.order[i] {
			case .Minimize: r[i] = mini_r
			case .Maximize: r[i] = max_r
			case .Close:    r[i] = close_r
			case .None:
			}
		}
		return
	}
	lane, h, z := chrome_lane_w(), toolbar_row_height(toolbar_row_center_y()), chrome_zoom()
	w := (g_chrome.kind == .Windows ? CAPTION_W_WINDOWS : CAPTION_W_LINUX) / z
	edge := g_chrome.kind == .Linux ? CAPTION_EDGE_LINUX / z : 0
	fw := hw_frame() // skin_hardware.odin
	x := g_chrome.left ? fw + edge : width - lane
	for i in 0 ..< n do r[i] = Rect{x + f32(i) * w, fw, w, h}
	if n > 0 && edge > 0 { // the corner itself belongs to the button beside it
		if g_chrome.left do r[0] = Rect{fw, fw, r[0].x + r[0].w - fw, h}
		else do r[n - 1].w += edge
	}
	return
}

// Draws them over everything, veils included: a window can always be closed.
chrome_draw :: proc(dl: ^Draw_List, th: ^Theme, width: f32) {
	if chrome_mac() do return
	rects, n := chrome_button_rects(width)
	when ODIN_OS != .Darwin do diri_os_set_caption_rects(cast([^]f32)&rects[0], i32(n))
	if n == 0 || skin_caption_bar_h() > 0.5 do return
	z, scale := chrome_zoom(), max(diri_os_pixel_scale(), 0.5)
	px := max(1, math.round(scale / z)) / scale // one line of the system's own weight
	snap :: proc(v, scale: f32) -> f32 { return math.round(v * scale) / scale }
	old := dl.clip
	dl.clip = {}
	defer dl.clip = old
	on_tile := g_app.sidebar_open && chrome_over_sidebar(g_app.sidebar_side)
	ink_th := on_tile ? th^ : skin_display_theme(th) // over a black header they are on the display
	th := &ink_th
	sp := theme_skin(th)
	if sp.traffic_style == .Classic_Win95 {
		face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		bw := f32(18.0) / z
		bh := f32(16.0) / z
		for i in 0 ..< n {
			b, r := g_chrome.order[i], rects[i]
			if b == .None do continue
			cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
			if g_chrome.kind == .Linux {
				w := CAPTION_W_LINUX / z
				cx = g_chrome.left ? r.x + r.w - w * 0.5 : r.x + w * 0.5
			}
			br := Rect{cx - bw * 0.5, cy - bh * 0.5, bw, bh}
			hov, down := g_chrome.hover == b, g_chrome.pressed == b
			c := hov && !down ? Color{min(1.0, face[0] + 0.05), min(1.0, face[1] + 0.05), min(1.0, face[2] + 0.05), 1.0} : face
			skin_draw_bevel_box(dl, br, c, sp, sunken = down)
			ink := Color{0, 0, 0, 1}
			switch b {
			case .Close:
				draw_ui_icon(dl, .X_Close, cx, cy, 9.0 / z, ink)
			case .Minimize:
				draw_rect(dl, Rect{cx - 4.0 / z, cy + 3.0 / z, 8.0 / z, 1.5 / z}, ink, 0)
			case .Maximize:
				mr := Rect{cx - 4.2 / z, cy - 3.8 / z, 8.4 / z, 7.6 / z}
				draw_rect(dl, mr, {}, 0, ink, 1.1 / z)
				draw_rect(dl, Rect{mr.x, mr.y, mr.w, 2.0 / z}, ink, 0)
			case .None:
			}
		}
		return
	}
	if sp.traffic_style == .Aero_Caption {
		// Authentic Windows 7 Aero joined top-anchored caption capsule:
		// Minimize (31pt), Maximize (31pt), and wider glossy Ruby-Red Close (49pt) flush with top edge.
		h_cap := f32(21.0) / z
		w_std := f32(31.0) / z
		w_cls := f32(49.0) / z
		total_w: f32 = 0
		for i in 0 ..< n {
			b := g_chrome.order[i]
			if b == .None do continue
			total_w += (b == .Close) ? w_cls : w_std
		}
		edge := f32(6.0) / z
		x_cur := g_chrome.left ? edge : (width - edge - total_w)
		aero_rects: [4]Rect
		hov_idx, press_idx := -1, -1
		for i in 0 ..< n {
			b := g_chrome.order[i]
			bw := (b == .Close) ? w_cls : w_std
			aero_rects[i] = Rect{x_cur, 0, bw, h_cap}
			if g_chrome.hover == b && b != .None do hov_idx = i
			if g_chrome.pressed == b && b != .None do press_idx = i
			x_cur += bw
		}
		when ODIN_OS != .Darwin do diri_os_set_caption_rects(cast([^]f32)&aero_rects[0], i32(n))
		skin_draw_aero_caption_cluster(dl, aero_rects[:n], g_chrome.order[:n], g_chrome.active, hov_idx, press_idx, g_chrome.maximized, z, scale, flush_top = true)
		return
	}
	if sp.traffic_style == .Aqua_Orb {
		hov_any := g_chrome.hover != .None || g_chrome.pressed != .None
		inactive_f: f32 = (g_chrome.active || hov_any) ? 0.0 : 1.0
		diam := (sp.traffic_orb_diam > 0 ? sp.traffic_orb_diam : 15.5) / z
		r_half := diam * 0.5
		for i in 0 ..< n {
			b, r := g_chrome.order[i], rects[i]
			if b == .None do continue
			cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
			if g_chrome.kind == .Linux {
				w := CAPTION_W_LINUX / z
				cx = g_chrome.left ? r.x + r.w - w * 0.5 : r.x + w * 0.5
			}
			fill, rim, sym: Color
			switch b {
			case .Close:
				fill, rim, sym = rgba_hex(0xEE4B44), rgba_hex(0x8E251F), Color{0.18, 0.08, 0.06, 0.80}
			case .Minimize:
				fill, rim, sym = rgba_hex(0xF6B635), rgba_hex(0x9A6A16), Color{0.34, 0.22, 0.02, 0.82}
			case .Maximize:
				fill, rim, sym = rgba_hex(0x66C949), rgba_hex(0x2F791F), Color{0.06, 0.28, 0.04, 0.82}
			case .None:
				continue
			}
			orb_r := Rect{cx - r_half, cy - r_half, diam, diam}
			draw_shadow(dl, orb_r, r_half, 2.0, 0.9, Color{0, 0, 0, 0.24})
			draw_push(dl, Quad{
				x = orb_r.x, y = orb_r.y, w = orb_r.w, h = orb_r.h,
				r = fill[0], g = fill[1], b = fill[2], a = 1.0,
				border_r = rim[0], border_g = rim[1], border_b = rim[2], border_a = 1.0,
				corner_radius = r_half,
				kind = QUAD_SKIN_GEL,
				u0 = 3.0, v0 = inactive_f, u1 = 3.0, v1 = inactive_f,
			})
			if hov_any {
				bar_w := diam * 0.48
				bar_t := max(1.3 / z, diam * 0.105)
				switch b {
				case .Close:
					draw_ui_icon(dl, .X_Close, cx, cy, diam * 0.56, sym)
				case .Minimize:
					draw_rect(dl, Rect{cx - bar_w * 0.5, cy - bar_t * 0.5, bar_w, bar_t}, sym, 0.5)
				case .Maximize:
					draw_rect(dl, Rect{cx - bar_w * 0.5, cy - bar_t * 0.5, bar_w, bar_t}, sym, 0.5)
					draw_rect(dl, Rect{cx - bar_t * 0.5, cy - bar_w * 0.5, bar_t, bar_w}, sym, 0.5)
				case .None:
				}
			}
		}
		return
	}
	for i in 0 ..< n {
		b, r := g_chrome.order[i], rects[i]
		hov, down := g_chrome.hover == b, g_chrome.pressed == b
		ink := g_chrome.active || hov ? th.text : th.text_muted
		cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
		half := 5 / z
		if g_chrome.kind == .Windows {
			if b == .Close && hov {
				draw_rect(dl, r, Color{196.0 / 255, 43.0 / 255, 28.0 / 255, down ? 0.9 : 1}, 0)
				ink = {1, 1, 1, 1}
			} else if hov {
				c := th.text
				c[3] = down ? 0.05 : 0.09
				draw_rect(dl, r, c, 0)
			}
		} else {
			w := CAPTION_W_LINUX / z
			cx = g_chrome.left ? r.x + r.w - w * 0.5 : r.x + w * 0.5
			d := 24 / z
			c := th.text
			c[3] = down ? 0.28 : hov ? 0.16 : g_chrome.active ? 0.10 : 0.06
			draw_rect(dl, Rect{cx - d * 0.5, cy - d * 0.5, d, d}, c, d * 0.5)
			half, px = 4 / z, 1.5 / z
		}
		x0, y0, w := snap(cx - half, scale), snap(cy - half, scale), snap(half * 2, scale)
		switch b {
		case .Minimize:
			draw_rect(dl, Rect{x0, snap(g_chrome.kind == .Windows ? cy : cy + half - px, scale), w, px}, ink, 0)
		case .Maximize:
			if g_chrome.maximized { // two windows, the back one showing on two sides
				o := snap(2 / z, scale)
				draw_rect(dl, Rect{x0, y0 + o, w - o, w - o}, Color{}, 1 / z, ink, px)
				draw_rect(dl, Rect{x0 + o, y0, w - o, px}, ink, 0)
				draw_rect(dl, Rect{x0 + w - px, y0, px, w - o}, ink, 0)
			} else {
				draw_rect(dl, Rect{x0, y0, w, w}, Color{}, 1 / z, ink, px)
			}
		case .Close:
			draw_ui_icon(dl, g_chrome.kind == .Windows ? .Window_Close : .X_Close, cx, cy, (g_chrome.kind == .Windows ? 12 : 17) / z, ink)
		case .None:
		}
	}
}

// The first light is as far from the sheet's left edge as from its top: both follow the row's centre
// (position_traffic_lights). Window points, unzoomed; the buttons are 14 wide, 20 apart, and draw a
// 12 pt dot.
traffic_lights_left :: proc() -> f32 { return clamp(26.0 * chrome_zoom(), 20.0, 38.0) - 7.0 }
TRAFFIC_LIGHTS_W :: f32(54.0)
// From the last light to the next thing drawn in the row. An icon button is 28 wide with a 12 pt
// glyph, so its box starts 8 closer and the glyphs stay evenly spaced.
TRAFFIC_LIGHTS_GAP :: f32(16.0)
TRAFFIC_LIGHTS_BTN_GAP :: f32(8.0)
// Off macOS the window's buttons carry their own padding.
CAPTION_GAP :: f32(8.0)

// The sidebar toggle lives in the window's corner row on the sidebar's side, beside the window's
// buttons, and stays put whether the sidebar is open or closed: the button under the pointer does not
// run away after a click. Window coordinates.
sidebar_toggle_x :: proc(side: Sidebar_Side, width: f32) -> f32 {
	if side == .Left {
		if chrome_mac() do return chrome_left_clear()
		lane := chrome_left_lane()
		return lane > 0 ? lane + 6 : hw_frame() + 10
	}
	lane := chrome_right_lane()
	return width - lane - (lane > 0 ? 6 : hw_frame() + 10) - 28
}

// Logical x where header content may start without sitting under the window's buttons.
// 0 when there are none on the left (full screen, Windows).
traffic_lights_inset :: proc() -> f32 {
	if !chrome_mac() {
		lane := chrome_left_lane()
		return lane > 0 ? lane + CAPTION_GAP : 0
	}
	right := traffic_lights_right()
	return right > 0 ? right + TRAFFIC_LIGHTS_GAP : 0
}

// Right edge of the macOS lights in logical points; 0 in full screen or when a dedicated caption bar owns them.
traffic_lights_right :: proc() -> f32 {
	if skin_caption_bar_h() > 0.5 do return 0
	right := diri_os_traffic_lights_right()
	// Headless or not yet positioned: where position_traffic_lights will put them.
	if right < 0 do right = (traffic_lights_left() + TRAFFIC_LIGHTS_W) / chrome_zoom()
	return right
}

// Where a closed left sidebar's toggle must start, clear of the buttons on that side.
chrome_left_clear :: proc() -> f32 {
	if skin_caption_bar_h() > 0.5 do return 8.0 // aligns 20pt bevel button (at +4px) flush with Search/New at x=12
	if !chrome_mac() do return traffic_lights_inset()
	right := traffic_lights_right()
	// Full screen: the glyph starts where a header's text would, 14 into the sheet.
	return right > 0 ? right + TRAFFIC_LIGHTS_BTN_GAP : shell_inset() + 6.0
}

// Where the sheet's header must end: its own right edge, or the window's buttons over it.
sheet_header_right :: proc(sheet: Rect, width: f32) -> f32 {
	return min(sheet.x + sheet.w, width - chrome_right_lane())
}

// The sheet as drawn. Off macOS its outer corners are the window's, so it is drawn past them.
sheet_drawn_rect :: proc(sheet: Rect, width, height: f32) -> Rect {
	if chrome_mac() || hw_frame() > 0 do return sheet
	out := f32(16)
	r := Rect{sheet.x, -out, sheet.w, height + out * 2}
	if sheet.x <= 0.5 { r.x -= out; r.w += out }
	if sheet.x + sheet.w >= width - 0.5 do r.w += out
	return r
}

// ── Shared toolbar row ───────────────────────────────────────────────────────
// The pane toolbar, the window's buttons and the sidebar's first row all sit on ONE row. On macOS it
// is centred where position_traffic_lights put the lights; elsewhere it is the title bar's height.
// Every top inset derives from this; nothing nudges pixels.
// Gap between the toolbar row and the sidebar's first row when the window's buttons own the
// sidebar's top.
SIDEBAR_BELOW_TOOLBAR_GAP :: f32(8.0)
TITLEBAR_H_WINDOWS :: f32(40.0)
TITLEBAR_H_LINUX :: f32(46.0)

toolbar_row_center_y :: proc() -> f32 {
	if cap_h := skin_caption_bar_h(); cap_h > 0.5 do return cap_h + 16.0
	switch g_chrome.kind {
	case .Mac:
	case .Windows: return hw_frame() + TITLEBAR_H_WINDOWS * 0.5
	case .Linux:   return hw_frame() + TITLEBAR_H_LINUX * 0.5
	}
	return diri_os_titlebar_center_y()
}

// Height of the toolbar row inside the sheet: symmetric about the centre.
toolbar_row_height :: proc(center_y: f32) -> f32 {
	return max(32.0, (center_y - shell_top_y()) * 2.0)
}

// Top of the sidebar's first row (Search): one gap below the toolbar row, on every platform and
// both sides. The toolbar row over the sidebar belongs to the window (its buttons and the sidebar
// toggle), so the sidebar starts at the same height wherever it is.
sidebar_first_row_top :: proc(side_t, row_h: f32) -> f32 {
	return shell_top_y() + toolbar_row_height(toolbar_row_center_y()) + SIDEBAR_BELOW_TOOLBAR_GAP
}

// Clamp a header's leading content x so the leftmost header never starts under the window's buttons.
// Headers that already start right of them are unchanged.
header_content_x :: proc(want_x: f32) -> f32 {
	return max(want_x, traffic_lights_inset())
}


@(test)
test_header_clear_of_traffic_lights :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	when ODIN_OS != .Darwin do return // their buttons are tested below
	inset := traffic_lights_inset()
	testing.expect(t, inset >= 70.0, "headless fallback reserves the traffic lights")
	// Right sidebar: the sheet starts at the window edge, so the header is pushed past the lights.
	testing.expect_value(t, header_content_x(SHELL_INSET_MAC + 14.0), inset)
	// Left sidebar: the header already starts far right of the lights and is unchanged.
	testing.expect_value(t, header_content_x(300.0), f32(300.0))
}

// The lights are inset from the sheet's corner by the same amount both ways, and a session's mark is
// closer to its title than to the lights.
@(test)
test_traffic_lights_spacing :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // sets g_chrome and the zoom that other tests' frames read
	defer sync.mutex_unlock(&g_dterm_test_mu)
	when ODIN_OS != .Darwin do return
	saved, zoom := g_chrome, g_app.ui_zoom
	defer g_chrome, g_app.ui_zoom = saved, zoom
	g_chrome = chrome_default(.Mac)
	for z in ([4]f32{0.85, 1.0, 1.25, 1.4}) {
		g_app.ui_zoom = z
		cy := clamp(26.0 * z, 20.0, 38.0)
		edge := SHELL_INSET_MAC * z
		testing.expectf(t, abs((traffic_lights_left() + 1 - edge) - (cy - 6 - edge)) < 0.01, "zoom %v: the first light's left and top insets match", z)
	}
	testing.expect(t, TOOLBAR_MARK_W - 14 + bc_metrics(.Default).pad < TRAFFIC_LIGHTS_GAP, "the mark belongs to its title")
}

@(test)
test_split_button_clears_sidebar_toggle :: proc(t: ^testing.T) {
	for side in Sidebar_Side {
		for open in ([2]f32{0, 1}) {
			lay := compute_shell_layout(1200, 800, side, 260, open)
			sheet := lay.sheet_r
			cy := toolbar_row_center_y()
			toggle := Rect{sheet.x + lay.sheet_hdr_x, cy - 14, 28, 28}
			// The toggle stays put whether the sidebar is open or not.
			testing.expect_value(t, toggle.x, sidebar_toggle_x(side, 1200))
			sb := toolbar_corner_rect(sheet, 1200, toggle, cy)
			overlap := sb.x < toggle.x + toggle.w && toggle.x < sb.x + sb.w
			testing.expectf(t, !overlap, "side %v open %v: split button %v overlaps toggle %v", side, open, sb, toggle)
			testing.expectf(t, sb.x + sb.w <= sheet.x + sheet.w, "side %v open %v: split button %v inside the sheet %v", side, open, sb, sheet)
			sp := Split_Tab{active = true, pane_count = 2}
			split_reset_weights(&sp)
			vis: Split_Visual_State
			split_compute_pane_layout(&sp, &vis, sheet, 36, 96)
			testing.expect(t, toolbar_pane_right(vis.pane_rects[1], sheet, sb) < sb.x, "the right pane's title stops before the split button")
			// Side-by-side dividers leave the toolbar row whole.
			testing.expect_value(t, vis.seam_line[0].y, sheet.y + 36)
		}
	}
}

// The toolbar row sits on the traffic lights' centre, and the sidebar's Search one fixed gap below
// it on both sides (the row over the sidebar holds the window's buttons and the sidebar toggle), for
// both size tiers, every zoom, theme and tint. Search -> New keeps its 2 pt step.
@(test)
test_sidebar_search_shares_toolbar_row :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // sets g_app zoom/theme that other tests' frames read
	defer sync.mutex_unlock(&g_dterm_test_mu)
	when ODIN_OS != .Darwin do return // theirs is tested below
	saved_tier, saved_zoom, saved_dark, saved_preset, saved_tint := g_app.size_tier, g_app.ui_zoom, g_app.dark_mode, g_app.theme_preset, g_app.tint_surfaces
	defer {
		g_app.size_tier, g_app.ui_zoom, g_app.dark_mode, g_app.theme_preset, g_app.tint_surfaces = saved_tier, saved_zoom, saved_dark, saved_preset, saved_tint
	}
	app := new(App_State)
	defer free(app)
	app.sidebar_open = true
	for side in Sidebar_Side {
		for tier in Size_Tier {
			for zoom in ([3]f32{0.85, 1.0, 1.25}) {
				for preset in Theme_Preset {
					for flags in 0 ..< 4 {
						g_app.size_tier, g_app.ui_zoom, g_app.theme_preset = tier, zoom, preset
						g_app.dark_mode, g_app.tint_surfaces = flags & 1 != 0, flags & 2 != 0
						app.size_tier = tier
						lay := compute_shell_layout(1200, 800, side, 260, 1.0)
						sg := compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, 800, lay.sidebar_clip_r)
						// Toolbar row as app_frame lays it out: hdr_h about sheet.y, breadcrumb centred in it.
						cy := toolbar_row_center_y()
						hdr_h := toolbar_row_height(cy)
						toolbar_cy := lay.sheet_r.y + hdr_h * 0.5
						testing.expectf(t, abs(toolbar_cy - cy) <= 0.5, "toolbar row centre %v drifts from the traffic lights %v", toolbar_cy, cy)
						search := sg.rows[0].r
						newr := sg.rows[1].r
						testing.expect_value(t, sg.rows[0].kind, Sidebar_Item_Kind.Search)
						want := lay.sheet_r.y + hdr_h + SIDEBAR_BELOW_TOOLBAR_GAP
						testing.expectf(t, abs(search.y - want) <= 0.5, "%v %v: search top %v, want %v below the toolbar row", side, tier, search.y, want)
						testing.expectf(t, abs(newr.y - (search.y + search.h) - 2.0) <= 0.01, "%v %v: Search -> New gap %v", side, tier, newr.y - (search.y + search.h))
					}
				}
			}
		}
	}
}

// Both sidebar sides, open and closed, on every kind of window: nothing the app puts in the top row
// lies under the window's buttons, and the sidebar's first row keeps clear of them too.
@(test)
test_chrome_buttons_never_covered :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // sets g_app.ui_zoom and g_chrome that other tests' frames read
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved, zoom := g_chrome, g_app.ui_zoom
	defer g_chrome, g_app.ui_zoom = saved, zoom
	hits :: proc(a, b: Rect) -> bool { return a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h }
	W, H :: f32(1080), f32(720)
	Case :: struct {
		kind: Chrome_Style,
		left: bool,
	}
	for cs in ([?]Case{{.Windows, false}, {.Linux, false}, {.Linux, true}}) {
		for z in ([3]f32{0.85, 1.0, 1.25}) {
			g_app.ui_zoom = z
			g_chrome = chrome_default(cs.kind)
			g_chrome.left = cs.left
			btns, n := chrome_button_rects(W)
			testing.expect_value(t, n, 3)
			corner := cs.left ? btns[0].x : btns[n - 1].x + btns[n - 1].w
			testing.expectf(t, abs(corner - (cs.left ? 0 : W)) < 0.01 && btns[0].y == 0, "%v: the last button reaches the window's corner", cs)
			for side in Sidebar_Side {
				for step in 0 ..= 10 {
					open := f32(step) / 10
					lay := compute_shell_layout(W, H, side, 244, open)
					sheet := lay.sheet_r
					cy := toolbar_row_center_y()
					toggle := Rect{sheet.x + lay.sheet_hdr_x, cy - 14, 28, 28}
					ws := toolbar_corner_rect(sheet, W, toggle, cy) // the toolbar's right end (toolbar.odin)
					crumb := Rect{toolbar_text_x(sheet.x, toggle), cy - 9, 40, 18}
					search := Rect{lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 30}
					for b in btns[:n] {
						testing.expectf(t, !hits(b, toggle), "%v zoom %v %v open %v: sidebar button %v under %v", cs, z, side, open, toggle, b)
						testing.expectf(t, !hits(b, ws), "%v zoom %v %v open %v: header button %v under %v", cs, z, side, open, ws, b)
						testing.expectf(t, !hits(b, crumb), "%v zoom %v %v open %v: title %v under %v", cs, z, side, open, crumb, b)
						if open == 1 do testing.expectf(t, !hits(b, search), "%v zoom %v %v: Search %v under %v", cs, z, side, search, b)
					}
					testing.expectf(t, toggle.x >= 0 && toggle.x + toggle.w <= W, "%v %v open %v: sidebar button on screen", cs, side, open)
				}
				// The peek card slides in below the buttons and the sidebar toggle.
				g_chrome.active = true
				pk := compute_peek_card_rect(W, H, side, 244, 1)
				closed := compute_shell_layout(W, H, side, 244, 0)
				cy := toolbar_row_center_y()
				toggle := Rect{closed.sheet_r.x + closed.sheet_hdr_x, cy - 14, 28, 28}
				for b in btns[:n] do testing.expectf(t, !hits(b, pk), "%v %v: peek card %v under %v", cs, side, pk, b)
				testing.expectf(t, !hits(toggle, pk), "%v zoom %v %v: peek card %v covers sidebar toggle %v", cs, z, side, pk, toggle)
			}
		}
	}
}

// Windows keeps nothing for traffic lights: closed, the sidebar button sits at the window's edge.
// Search starts below the title bar on both sides, as on macOS.
@(test)
test_chrome_no_room_for_traffic_lights_off_macos :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // sets g_chrome, which other tests' layouts read
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved := g_chrome
	defer g_chrome = saved
	for kind in ([2]Chrome_Style{.Windows, .Linux}) {
		g_chrome = chrome_default(kind)
		closed := compute_shell_layout(1080, 720, .Left, 244, 0)
		testing.expect_value(t, closed.sheet_r.x + closed.sheet_hdr_x, f32(10))
		testing.expect_value(t, closed.sheet_r, Rect{0, 0, 1080, 720})
		open := compute_shell_layout(1080, 720, .Left, 244, 1)
		testing.expectf(t, open.sb_top_y >= toolbar_row_height(toolbar_row_center_y()), "%v: Search starts below the title bar", kind)
		right := compute_shell_layout(1080, 720, .Right, 244, 1)
		testing.expectf(t, right.sb_top_y >= toolbar_row_height(toolbar_row_center_y()), "%v: Search starts below the window's buttons", kind)
		// Full screen, or a desktop that frames the window itself: no buttons, no room kept.
		g_chrome.count = 0
		testing.expect_value(t, sheet_header_right(closed.sheet_r, 1080), f32(1080))
		testing.expect_value(t, compute_shell_layout(1080, 720, .Right, 244, 1).sb_top_y, open.sb_top_y)
	}
}
