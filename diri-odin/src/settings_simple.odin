package diri

import "core:testing"

// Settings rows: booleans are switches (one click, no popover), everything else a select.
// Rows carry no description line; the few that need one explain themselves in a tooltip.

SETTINGS_ROW_PITCH :: f32(60.0)

settings_kind_is_switch :: proc(k: Settings_Select_Kind) -> bool {
	#partial switch k {
	case .Surface_Tint, .Alerts, .Sounds, .Auto_Speak:
		return true
	}
	return false
}

// Shrink a switch row's hit rect from the select's footprint to the switch itself,
// right-aligned and vertically centred on the same line.
settings_simplify_geom :: proc(sg: ^Settings_Geom) {
	for i in 0 ..< sg.row_count {
		if !settings_kind_is_switch(sg.row_kinds[i]) do continue
		r := sg.row_sel_r[i]
		sg.row_sel_r[i] = Rect{r.x + r.w - 34.0, r.y + (r.h - 20.0) * 0.5, 34.0, 20.0}
	}
}

// Switch options are [On, Off] (Sounds: [Subtle, Off]), so index 0 means on.
settings_switch_is_on :: proc(app: ^App_State, k: Settings_Select_Kind) -> bool {
	opts: [6]string
	_, cur := settings_select_options(k, app.locale, &opts)
	return cur == 0
}

settings_toggle_switch :: proc(app: ^App_State, k: Settings_Select_Kind) {
	apply_settings_select(app, k, settings_switch_is_on(app, k) ? 1 : 0)
}

draw_settings_switch :: proc(dl: ^Draw_List, r: Rect, on, hov: bool, th: ^Theme) {
	if on {
		fill := th.primary_bg
		if hov do fill[3] *= 0.9
		draw_rect(dl, r, fill, r.h * 0.5)
	} else {
		draw_rect(dl, r, hov ? th.active_fill : th.hover_fill, r.h * 0.5, th.border, 1.0)
	}
	d := r.h - 4.0
	kx := on ? r.x + r.w - 2.0 - d : r.x + 2.0
	draw_rect(dl, Rect{kx, r.y + 2.0, d, d}, on ? th.primary_fg : th.text_muted, d * 0.5)
}

// Row label and the tooltip that replaces its old description line.
settings_row_label :: proc(app: ^App_State, k: Settings_Select_Kind) -> (title: string, tip_s: string) {
	loc := app.locale
	switch k {
	case .None:
	case .Sidebar_Side: return tr(loc, .Sidebar_Side), ""
	case .Language:     return tr(loc, .Language), ""
	case .Followup_Mode: return tr(loc, .Followup_Label), tr(loc, .Tip_Followup)
	case .Theme:        return tr(loc, .Theme_Mode), ""
	case .Palette:      return tr(loc, .Theme_Palette), ""
	case .Surface_Tint: return tr(loc, .Surface_Tint), tr(loc, .Desc_Surface_Tint)
	case .Density:      return tr(loc, .Density_Label), ""
	case .Alerts:       return tr(loc, .Notify_Alerts), tr(loc, .Desc_Alerts)
	case .Sounds:       return tr(loc, .Notify_Sounds), tr(loc, .Desc_Sounds)
	case .Auto_Speak:   return tr(loc, .Auto_Speak_Label), ""
	}
	return "", ""
}

// Current value shown on a select trigger.
settings_row_value :: proc(app: ^App_State, k: Settings_Select_Kind) -> string {
	opts: [6]string
	n, cur := settings_select_options(k, app.locale, &opts)
	if cur < 0 || cur >= n do return ""
	return opts[cur]
}

// Esc closes an open Events menu before it closes Settings.
settings_events_escape :: proc(app: ^App_State) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_SETTINGS_DIALOG || app.settings_tab != 3 do return false
	return events_view_close_menu(&app.events_view)
}

// Label of the Computer use action, or "" when there is nothing to do.
settings_cua_action :: proc(app: ^App_State) -> string {
	switch app.computer_use.status {
	case .Ready:         return ""
	case .Downloading:   return tr(app.locale, .Cu_Installing)
	case .Error:         return tr(app.locale, .Cu_Try_Again)
	case .Not_Installed: return tr(app.locale, .Cu_Install)
	}
	return ""
}

@(test)
test_settings_switch_geometry :: proc(t: ^testing.T) {
	sg: Settings_Geom
	sg.row_count = 2
	sg.row_kinds[0] = .Language
	sg.row_kinds[1] = .Alerts
	sg.row_sel_r[0] = Rect{100, 50, 172, 34}
	sg.row_sel_r[1] = Rect{100, 110, 172, 34}
	settings_simplify_geom(&sg)
	testing.expect_value(t, sg.row_sel_r[0], Rect{100, 50, 172, 34})
	testing.expect_value(t, sg.row_sel_r[1], Rect{238, 117, 34, 20})
	testing.expect(t, settings_kind_is_switch(.Sounds))
	testing.expect(t, !settings_kind_is_switch(.Theme))
}
