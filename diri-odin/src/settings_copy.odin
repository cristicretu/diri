package diri

import "core:strings"
import "core:testing"

// Settings header subtitles. Only tabs whose title does not already say what the page is
// get one; the rest start their rows right under the title.
settings_tab_subtitle :: proc(tab: int) -> string {
	switch tab {
	case 2: return "What your agents spent, by day and model."
	case 3: return "Start agents from outside events."
	}
	return ""
}

// Vertical shift for a tab's rows: tabs without a subtitle pull their content up by the
// subtitle's line so there is no empty band under the title.
settings_content_shift :: proc(tab: int) -> f32 {
	return len(settings_tab_subtitle(tab)) > 0 ? 0.0 : -20.0
}

// Top of a settings row's title. A row without a description centers its title on the
// select control instead of leaving the description line empty.
settings_row_title_y :: proc(sel_r: Rect, has_desc: bool) -> f32 {
	return has_desc ? sel_r.y - 4.0 : sel_r.y + (sel_r.h - 20.0) * 0.5
}

@(test)
test_settings_rows_without_description_center_title :: proc(t: ^testing.T) {
	sel := Rect{0, 100, 172, 34}
	testing.expect_value(t, settings_row_title_y(sel, true), f32(96))
	testing.expect_value(t, settings_row_title_y(sel, false), f32(107))
	testing.expect_value(t, settings_content_shift(0), f32(-20))
	testing.expect_value(t, settings_content_shift(2), f32(0))
}

// The launchpad's split hint lives in the chips' tooltip instead of a permanent line.
launchpad_split_tooltip :: proc(tip: ^Tooltip_State, app: ^App_State, lg: ^Launchpad_Geom, visible: bool, mx, my: f32, blocked: bool) {
	if tip.active || blocked || !visible do return
	if app.prev_active_agent < 0 || app.prev_active_agent >= app.agent_count do return
	for i in 0 ..< lg.row1_count {
		if lg.row1[i].item.kind == .More_Agents do continue
		if rect_contains(lg.row1[i].r, mx, my) {
			tip.text = tr(app.locale, .Launch_Shift_Hint)
			tip.anchor = lg.row1[i].r
			tip.active = true
			return
		}
	}
	for i in 0 ..< lg.row2_count {
		if lg.row2[i].item.soon do continue
		if rect_contains(lg.row2[i].r, mx, my) {
			tip.text = tr(app.locale, .Launch_Shift_Hint)
			tip.anchor = lg.row2[i].r
			tip.active = true
			return
		}
	}
}

// Shortcut list labels: the key is drawn in its own pill, so drop a trailing "(⌘B)" and the
// "..." a menu item carries.
settings_shortcut_label :: proc(s: string) -> string {
	out := s
	if i := strings.last_index(out, " ("); i > 0 && strings.has_suffix(out, ")") do out = out[:i]
	out = strings.trim_suffix(out, "...")
	out = strings.trim_suffix(out, "…")
	return out
}

@(test)
test_settings_shortcut_label :: proc(t: ^testing.T) {
	testing.expect_value(t, settings_shortcut_label("Toggle sidebar (⌘B)"), "Toggle sidebar")
	testing.expect_value(t, settings_shortcut_label("Search..."), "Search")
	testing.expect_value(t, settings_shortcut_label("Open folder…"), "Open folder")
	testing.expect_value(t, settings_shortcut_label("New session"), "New session")
}
