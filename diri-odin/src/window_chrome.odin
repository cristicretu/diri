package diri

import "core:testing"

// ── Window chrome clearance ──────────────────────────────────────────────────
// The titlebar is transparent and the macOS traffic lights float over our content, and the global
// sidebar toggle shares the header strip with pane controls. These helpers keep pane headers clear
// of both, for every sidebar side × single/split combination.

when ODIN_OS == .Darwin {
	foreign import chrome_lib "platform_macos.a"
	@(default_calling_convention = "c")
	foreign chrome_lib {
		diri_os_traffic_lights_right :: proc() -> f32 ---
	}
}

// Close/minimise/zoom sit at view x 16/36/56 and are 14 pt wide (position_traffic_lights).
TRAFFIC_LIGHTS_FALLBACK_RIGHT :: f32(70.0)
TRAFFIC_LIGHTS_GAP :: f32(8.0)

// Width the sidebar toggle claims at the right of the sheet when the sidebar is on the right:
// the 28 pt button, its 12 pt edge margin, and a 6 pt gap before pane controls.
SIDEBAR_TOGGLE_RIGHT_RESERVE :: f32(12.0 + 28.0 + 6.0)

// Logical x where header content may start without sitting under the traffic lights.
// 0 when the lights are hidden (full screen).
traffic_lights_inset :: proc() -> f32 {
	right := diri_os_traffic_lights_right()
	if right < 0 {
		// Headless or not yet positioned: assume the standard placement.
		zoom := (g_app.ui_zoom >= 0.70 && g_app.ui_zoom <= 1.60) ? g_app.ui_zoom : f32(1.0)
		right = TRAFFIC_LIGHTS_FALLBACK_RIGHT / zoom
	}
	if right <= 0 do return 0
	return right + TRAFFIC_LIGHTS_GAP
}

// ── Shared toolbar row ───────────────────────────────────────────────────────
// The pane toolbar, the traffic lights and the sidebar's first row all sit on ONE row, centred where
// position_traffic_lights put the lights. Every top inset derives from this; nothing nudges pixels.
// Gap between the toolbar row and the sidebar's first row when the lights own the sidebar's top
// (sidebar on the left).
SIDEBAR_BELOW_TOOLBAR_GAP :: f32(8.0)

toolbar_row_center_y :: proc() -> f32 {
	return diri_os_titlebar_center_y()
}

// Height of the toolbar row inside the inset sheet: symmetric about the centre.
toolbar_row_height :: proc(center_y: f32) -> f32 {
	return max(32.0, (center_y - SHELL_INSET) * 2.0)
}

// Top of the sidebar's first row (Search). Right: the row shares the toolbar centre. Left: the traffic
// lights own the toolbar row there, so Search starts one gap below it. side_t blends during the flip.
sidebar_first_row_top :: proc(side_t, row_h: f32) -> f32 {
	cy := toolbar_row_center_y()
	left := SHELL_INSET + toolbar_row_height(cy) + SIDEBAR_BELOW_TOOLBAR_GAP
	right := cy - row_h * 0.5
	return left * (1.0 - side_t) + right * side_t
}

// Clamp a header's leading content x so the leftmost header never starts under the traffic lights.
// Headers that already start right of the lights are unchanged.
header_content_x :: proc(want_x: f32) -> f32 {
	return max(want_x, traffic_lights_inset())
}

// Extra room the last split pane must leave at its right edge for the global header buttons.
split_header_right_reserve :: proc(side: Sidebar_Side) -> f32 {
	return side == .Right ? SIDEBAR_TOGGLE_RIGHT_RESERVE : 0
}

@(test)
test_header_clear_of_traffic_lights :: proc(t: ^testing.T) {
	inset := traffic_lights_inset()
	testing.expect(t, inset >= 70.0, "headless fallback reserves the traffic lights")
	// Right sidebar: the sheet starts at the window edge, so the header is pushed past the lights.
	testing.expect_value(t, header_content_x(SHELL_INSET + 14.0), inset)
	// Left sidebar: the header already starts far right of the lights and is unchanged.
	testing.expect_value(t, header_content_x(300.0), f32(300.0))
}

@(test)
test_split_close_clears_right_sidebar_toggle :: proc(t: ^testing.T) {
	for side in Sidebar_Side {
		lay := compute_shell_layout(1200, 800, side, 260, 1.0)
		sheet := lay.sheet_r
		toggle := Rect{sheet.x + lay.sheet_hdr_x, 12, 28, 28}
		sp := Split_Tab{active = true, pane_count = 2}
		split_reset_weights(&sp)
		vis: Split_Visual_State
		split_compute_pane_layout(&sp, &vis, sheet, 36, 96, split_header_right_reserve(side))
		for pi in 0 ..< sp.pane_count {
			c := vis.pane_close_r[pi]
			overlap := c.x < toggle.x + toggle.w && toggle.x < c.x + c.w
			testing.expectf(t, !overlap, "side %v pane %d close %v overlaps toggle %v", side, pi, c, toggle)
			testing.expect(t, c.x + c.w <= vis.pane_rects[pi].x + vis.pane_rects[pi].w, "close stays inside its pane")
		}
	}
}

// The pane toolbar and the sidebar's first row share one centre (and, with the same text size, one
// baseline) for both sides, both size tiers, every zoom, theme and tint. On the left the traffic
// lights own that row, so Search sits one fixed gap below it; Search -> New keeps its 2 pt step.
@(test)
test_sidebar_search_shares_toolbar_row :: proc(t: ^testing.T) {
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
						if side == .Right {
							search_cy := search.y + search.h * 0.5
							testing.expectf(t, abs(search_cy - toolbar_cy) <= 0.5, "%v %v zoom %v %v flags %d: search centre %v, toolbar centre %v", side, tier, zoom, preset, flags, search_cy, toolbar_cy)
						} else {
							want := lay.sheet_r.y + hdr_h + SIDEBAR_BELOW_TOOLBAR_GAP
							testing.expectf(t, abs(search.y - want) <= 0.5, "%v %v: search top %v, want %v below the traffic-light row", side, tier, search.y, want)
						}
						testing.expectf(t, abs(newr.y - (search.y + search.h) - 2.0) <= 0.01, "%v %v: Search -> New gap %v", side, tier, newr.y - (search.y + search.h))
					}
				}
			}
		}
	}
}
