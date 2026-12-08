package diri

import "core:testing"

// "Restart to update" in the sidebar footer, shown only once Sparkle has downloaded, verified and
// staged an update (sparkle_bridge.m). Otherwise nothing: the update installs when the app quits.
// Restarting never ends agents or terminals; they live in the daemon, which the reopened app
// hands to the new build in place (daemon_handoff.odin, "hello").

when ODIN_OS == .Darwin {
	foreign import update_lib "platform_macos.a"
	@(default_calling_convention = "c")
	foreign update_lib {
		diri_os_updater_staged      :: proc(out: [^]u8, cap: i32) -> i32 ---
		diri_os_updater_install_now :: proc() ---
	}
}

UPDATE_BTN_PAD :: 10.0

g_update_force_staged: bool // headless renders: show the button without a real update

update_staged :: proc() -> bool {
	return g_update_force_staged || diri_os_updater_staged(nil, 0) > 0
}

// Takes the button's room from the right of the usage summary, next to the gear.
update_ready_layout :: proc(sg: ^Sidebar_Geom, loc: Locale, staged: bool) {
	sg.update_r = {}
	if !staged do return
	w := measure_text(tr(loc, .Update_Restart), 12.0, .Regular) + UPDATE_BTN_PAD * 2
	w = min(w, max(0, sg.usage_r.w - 60.0))
	if w <= UPDATE_BTN_PAD * 2 do return
	sg.update_r = Rect{sg.usage_r.x + sg.usage_r.w - w, sg.usage_r.y, w, sg.usage_r.h}
	sg.usage_r.w -= w + 4.0
}

update_ready_draw :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, th: ^Theme, loc: Locale, mx, my: f32, blocked: bool) {
	if sg.update_r.w <= 0 do return
	hov := !blocked && rect_contains(sg.update_r, mx, my)
	if hov do draw_rect(dl, sg.update_r, th.hover_fill, 10.0)
	lbl := tr(loc, .Update_Restart)
	draw_text_ellipsized(dl, lbl, sg.update_r.x + UPDATE_BTN_PAD, sg.update_r, sg.update_r.w - UPDATE_BTN_PAD * 2, 12.0, th.text, .Regular)
}

// True when the click was the button's.
update_ready_click :: proc(sg: ^Sidebar_Geom, x, y: f32) -> bool {
	if sg.update_r.w <= 0 || !rect_contains(sg.update_r, x, y) do return false
	diri_os_updater_install_now()
	return true
}

@(test)
test_update_ready_layout_takes_room_from_usage_only_when_staged :: proc(t: ^testing.T) {
	sg: Sidebar_Geom
	sg.usage_r = Rect{12, 600, 200, 28}
	sg.settings_r = Rect{220, 600, 28, 28}
	update_ready_layout(&sg, .EN, false)
	testing.expect_value(t, sg.update_r, Rect{})
	testing.expect_value(t, sg.usage_r.w, f32(200))

	update_ready_layout(&sg, .EN, true)
	testing.expect(t, sg.update_r.w > 0, "button shown")
	testing.expect(t, sg.update_r.x + sg.update_r.w <= sg.settings_r.x, "left of the gear")
	testing.expect(t, sg.usage_r.x + sg.usage_r.w <= sg.update_r.x, "usage summary ends before it")
	empty: Sidebar_Geom
	testing.expect(t, !update_ready_click(&empty, 0, 0), "no button, no click")

	// A sidebar too narrow for both keeps the usage summary and drops the button.
	narrow: Sidebar_Geom
	narrow.usage_r = Rect{12, 600, 70, 28}
	update_ready_layout(&narrow, .EN, true)
	testing.expect_value(t, narrow.update_r, Rect{})
	testing.expect_value(t, narrow.usage_r.w, f32(70))
}
