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
