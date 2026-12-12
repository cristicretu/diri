package diri

import "core:strings"
import "core:testing"

// Settings rows: booleans are switches (one click, no popover), everything else a select.
// Rows carry no description line; the few that need one explain themselves in a tooltip.

SETTINGS_ROW_PITCH :: f32(60.0)
// General has the most rows; a tighter pitch keeps them all inside the dialog.
SETTINGS_GENERAL_PITCH :: f32(49.0)
SETTINGS_GENERAL_GAP :: (SETTINGS_GENERAL_PITCH - 34.0) * 0.5 // from a row's control to the line under it

// Where the rows start. General scrolls once its list is longer than the dialog.
settings_rows_y :: proc(app: ^App_State, pane: Rect) -> f32 {
	return pane.y + 96 + settings_content_shift(app.settings_tab) - (app.settings_tab == 0 ? app.settings_scroll.offset : 0)
}

// Pages with a list that can outgrow the dialog: General (always allowed), Computer use (learned tasks),
// Keyboard, MCP servers.
settings_tab_scrolls :: proc(tab: int) -> bool {return tab == 0 || tab == SETTINGS_TAB_CUA || tab == SETTINGS_TAB_KEYBOARD || tab == SETTINGS_TAB_MCP}

// The part of the pane those scroll in: all of it under the title.
settings_general_vp :: proc(pane: Rect) -> Rect {
	return Rect{pane.x, pane.y + 60, pane.w, max(0, pane.h - 60)}
}

settings_row_pitch :: proc(tab: int) -> f32 {
	return tab == 0 ? SETTINGS_GENERAL_PITCH : SETTINGS_ROW_PITCH
}

settings_kind_is_switch :: proc(k: Settings_Select_Kind) -> bool {
	#partial switch k {
	case .Surface_Tint, .Alerts, .Sounds, .Auto_Speak, .Share_Usage, .Open_At_Login, .Confirm_Close:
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
	case .Working_Mark: return tr(loc, .Working_Mark), ""
	case .Alerts:       return tr(loc, .Notify_Alerts), tr(loc, .Desc_Alerts)
	case .Sounds:       return tr(loc, .Notify_Sounds), tr(loc, .Desc_Sounds)
	case .Auto_Speak:   return tr(loc, .Auto_Speak_Label), ""
	case .Share_Usage:  return tr(loc, .Share_Usage), tr(loc, .Tip_Share_Usage)
	case .New_Session:  return tr(loc, .New_Session_Label), ""
	case .New_Chat_Perm: return "New chats start in", "Chats you set yourself keep their mode"
	case .Open_At_Login: return login_row_title(loc), ""
	case .Confirm_Close: return sbc_tr(loc, .Setting), ""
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

// Typing into an Events form field (add source / fix-it) while Settings › Events is on top.
settings_events_key :: proc(app: ^App_State, ev: Event) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_SETTINGS_DIALOG || app.settings_tab != 3 do return false
	return events_flow_handle_key(&app.events_view, &app.client, ev)
}

settings_events_text :: proc(app: ^App_State, ev: Event) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_SETTINGS_DIALOG || app.settings_tab != 3 do return false
	return events_flow_handle_text(&app.events_view, ev)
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

// ── Sound previews on Notifications ──
// "Completion sound" gets a speaker button that plays the exact completion sound (even with the
// switch off); "Read replies aloud" gets one that reads a sample line. One fixed sound earns no
// picker: a list of system sounds would add a pref, a popover and a choice nobody asked for.

Settings_Preview :: struct {
	sound_r: Rect,
	voice_r: Rect,
	sound_t: f32, // > 0 while the completion sound plays; clicks then don't restack it
	voice_t: f32, // grace while speech starts
}

g_settings_preview: Settings_Preview

SETTINGS_SOUND_SECS :: f32(1.2)

settings_preview_draw :: proc(app: ^App_State, dl: ^Draw_List, k: Settings_Select_Kind, sr: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (anim: bool) {
	p := &g_settings_preview
	#partial switch k {
	case .Sounds:
		p.sound_r = Rect{sr.x - 38, sr.y + sr.h * 0.5 - 13, 26, 26}
		if p.sound_t > 0 {
			p.sound_t = max(0, p.sound_t - dt)
			anim = true
		}
		settings_preview_button(dl, p.sound_r, p.sound_t > 0, live, mx, my, th)
		tip(p.sound_r, tr(app.locale, .Snd_Play), "", 41, !live)
	case .Auto_Speak:
		p.voice_r = Rect{sr.x - 38, sr.y + sr.h * 0.5 - 13, 26, 26}
		speaking := p.voice_t > 0 || diri_os_tts_is_speaking()
		if p.voice_t > 0 do p.voice_t = max(0, p.voice_t - dt)
		if speaking do anim = true
		settings_preview_button(dl, p.voice_r, speaking, live, mx, my, th)
		tip(p.voice_r, tr(app.locale, .Snd_Preview_Voice), "", 42, !live)
	}
	return
}

@(private = "file")
settings_preview_button :: proc(dl: ^Draw_List, r: Rect, playing, live: bool, mx, my: f32, th: ^Theme) {
	hov := live && rect_contains(r, mx, my)
	if playing {
		draw_rect(dl, r, th.active_fill, r.h * 0.5)
	} else if hov {
		draw_rect(dl, r, th.hover_fill, r.h * 0.5)
	}
	draw_ui_icon(dl, .Volume_Max, r.x + r.w * 0.5, r.y + r.h * 0.5, 13.5, playing || hov ? th.text : th.text_muted)
}

settings_preview_click :: proc(loc: Locale, tts_rate: f32, x, y: f32) -> bool {
	p := &g_settings_preview
	if p.sound_r.w > 0 && rect_contains(p.sound_r, x, y) {
		if p.sound_t <= 0 {
			diri_os_play_alert_sound()
			p.sound_t = SETTINGS_SOUND_SECS
		}
		return true
	}
	if p.voice_r.w > 0 && rect_contains(p.voice_r, x, y) {
		if p.voice_t > 0 || diri_os_tts_is_speaking() {
			diri_os_tts_stop()
			p.voice_t = 0
		} else {
			diri_os_tts_speak(strings.clone_to_cstring(tr(loc, .Snd_Sample), context.temp_allocator), tts_rate)
			p.voice_t = 0.4
		}
		return true
	}
	return false
}

@(test)
test_settings_sound_preview_does_not_restack :: proc(t: ^testing.T) {
	saved := g_settings_preview
	defer g_settings_preview = saved
	g_settings_preview = {}
	g_settings_preview.sound_r = Rect{0, 0, 26, 26}
	g_settings_preview.sound_t = 0.5 // already playing
	testing.expect(t, settings_preview_click(.EN, 1.0, 10, 10))
	testing.expect_value(t, g_settings_preview.sound_t, f32(0.5))
}

@(test)
test_general_rows_move_with_the_scroll :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	top := compute_settings_geom(app, 1280, 800)
	app.settings_scroll.offset = 70
	down := compute_settings_geom(app, 1280, 800)
	testing.expect_value(t, down.row_sel_r[1].y, top.row_sel_r[1].y - 70)
	testing.expect(t, !rect_contains(settings_general_vp(down.pane_r), down.row_sel_r[0].x + 4, down.row_sel_r[0].y + 4), "under the title: takes no clicks")
	app.settings_tab = 1
	testing.expect_value(t, compute_settings_geom(app, 1280, 800).row_sel_r[0].y, top.row_sel_r[0].y)
}
