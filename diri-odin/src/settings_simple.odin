package diri

import "core:fmt"
import "core:strings"
import "core:testing"

// Settings rows: booleans are switches (one click, no popover), everything else a select.
// Rows carry no description line; the few that need one explain themselves in a tooltip.

SETTINGS_ROW_PITCH :: f32(60.0)
// General has the most rows; a tighter pitch keeps them all inside the dialog.
SETTINGS_GENERAL_PITCH :: f32(49.0)
SETTINGS_GENERAL_GAP :: (SETTINGS_GENERAL_PITCH - 34.0) * 0.5 // from a row's control to the line under it

// Where the rows start. General and Appearance scroll once their list is longer than the dialog.
settings_rows_y :: proc(app: ^App_State, pane: Rect) -> f32 {
	scrolls := app.settings_tab == .General || app.settings_tab == .Appearance
	return pane.y + 96 + settings_content_shift(app.settings_tab) - (scrolls ? scroll_shown(&app.settings_scroll) : 0)
}

// The part of the pane those scroll in: all of it under the title.
settings_general_vp :: proc(pane: Rect) -> Rect {
	return Rect{pane.x, pane.y + 60, pane.w, max(0, pane.h - 60)}
}

settings_row_pitch :: proc(tab: Settings_Tab) -> f32 {
	return (tab == .General || tab == .Appearance) ? SETTINGS_GENERAL_PITCH : SETTINGS_ROW_PITCH
}

SETTINGS_SUBTITLE_EXTRA :: f32(18.0)

settings_row_subtitle :: proc(app: ^App_State, k: Settings_Select_Kind) -> string {
	if k == .Auto_Resume_Turns {
		loc := app != nil ? app.locale : .EN
		return TURN_RESUME_SETTING_SUB[loc]
	}
	return ""
}

settings_row_pitch_for :: proc(app: ^App_State, tab: Settings_Tab, k: Settings_Select_Kind) -> f32 {
	base := settings_row_pitch(tab)
	if len(settings_row_subtitle(app, k)) > 0 do return base + SETTINGS_SUBTITLE_EXTRA
	return base
}

settings_kind_is_switch :: proc(k: Settings_Select_Kind) -> bool {
	#partial switch k {
	case .Surface_Tint, .Alerts, .Sounds, .Auto_Speak, .Share_Usage, .Open_At_Login, .Confirm_Close, .Auto_Resume_Turns, .Screensaver, .Feature_Tips, .Privacy_Mode:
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
	opts: [SETTINGS_SELECT_MAX]string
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
	case .Preferred_Editor: return preferred_editor_row_title(loc), ""
	case .New_Chat_Perm: return "New chats start in", "Chats you set yourself keep their mode"
	case .Open_At_Login: return login_row_title(loc), ""
	case .Confirm_Close: return sbc_tr(loc, .Setting), ""
	case .Auto_Resume_Turns: return TURN_RESUME_SETTING_TITLE[loc], ""
	case .Screensaver:  return SS_SETTING[loc][0], SS_SETTING[loc][1]
	case .Terminal_Font: return tfp_tr(loc, .Title), ""
	case .Code_Font:    return tfp_tr(loc, .Code_Title), ""
	case .Chat_Text_Size: return chat_text_size_row_title(loc), ""
	case .Feature_Tips: return FT_SETTING[loc][0], FT_SETTING[loc][1]
	case .Privacy_Mode: return privacy_tr_loc(loc, .Setting_Title), privacy_tr_loc(loc, .Setting_Tip)
	}
	return "", ""
}

// Current value shown on a select trigger.
settings_row_value :: proc(app: ^App_State, k: Settings_Select_Kind) -> string {
	opts: [SETTINGS_SELECT_MAX]string
	n, cur := settings_select_options(k, app.locale, &opts)
	if cur < 0 || cur >= n do return ""
	return opts[cur]
}

// Esc closes an open Events menu before it closes Settings.
settings_events_escape :: proc(app: ^App_State) -> bool {
	if app.settings_tab != .Events || !settings_on_top(app) do return false
	return events_view_close_menu(&app.events_view)
}

// Typing into an Events form field (add source / fix-it) while Settings › Events is on top.
settings_events_key :: proc(app: ^App_State, ev: Event) -> bool {
	if app.settings_tab != .Events || !settings_on_top(app) do return false
	return events_flow_handle_key(&app.events_view, &app.client, ev)
}

settings_events_text :: proc(app: ^App_State, ev: Event) -> bool {
	if app.settings_tab != .Events || !settings_on_top(app) do return false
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
		speaking := p.voice_t > 0 || voice_is_speaking_now()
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
		if p.voice_t > 0 || voice_is_speaking_now() {
			voice_stop_all(&g_app.voice)
			p.voice_t = 0
		} else {
			voice_speak(&g_app.voice, tr(loc, .Snd_Sample))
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
	app.settings_tab = .Appearance
	testing.expect_value(t, compute_settings_geom(app, 1280, 800).row_sel_r[0].y, top.row_sel_r[0].y - 70)
	app.settings_tab = .Usage
	testing.expect_value(t, compute_settings_geom(app, 1280, 800).row_sel_r[0].y, top.row_sel_r[0].y)
}

// ── More: what most people never change stays folded ──
// Settings opens on the everyday choices only. The rail's last line and the last line of General
// and Appearance say More; pressing it shows the rest in place and the line goes away. Closing
// Settings folds them again. Nothing is removed: a page or view reached some other way (a link,
// a deep link, the palette) unfolds its part of the rail.

Settings_More :: struct {
	rail:       bool,
	general:    bool,
	appearance: bool,
	page_r:     Rect, // the page's More line, while it shows
}

g_set_more: Settings_More

SETTINGS_RAIL_FOLD_GAP :: f32(12.0) // between the everyday pages and the unfolded ones

SETTINGS_GENERAL_ROWS    := [?]Settings_Select_Kind{.Language, .New_Chat_Perm}
SETTINGS_GENERAL_MORE    := [?]Settings_Select_Kind{.New_Session, .Preferred_Editor, .Auto_Resume_Turns, .Confirm_Close, .Feature_Tips, .Privacy_Mode}
SETTINGS_APPEARANCE_ROWS := [?]Settings_Select_Kind{.Theme, .Palette, .Density, .Chat_Text_Size}
SETTINGS_APPEARANCE_MORE := [?]Settings_Select_Kind{.Surface_Tint, .Code_Font, .Terminal_Font, .Working_Mark, .Sidebar_Side, .Screensaver}

settings_rows_add :: proc(sg: ^Settings_Geom, kinds: ..Settings_Select_Kind) {
	for k in kinds {
		if sg.row_count >= len(sg.row_kinds) do return
		sg.row_kinds[sg.row_count] = k
		sg.row_count += 1
	}
}

// Whether a page's More line shows: folded rows, and no view open over them.
settings_page_folded :: proc(app: ^App_State) -> bool {
	#partial switch app.settings_tab {
	case .General:    return !g_set_more.general && g_set_gen.sub == .None
	case .Appearance: return !g_set_more.appearance
	}
	return false
}

// Fold everything while Settings is shut; open the rail when a folded page is the open one.
settings_more_sync :: proc(app: ^App_State, open: bool) {
	if !open {
		g_set_more = {}
		return
	}
	if settings_tab_folded(app.settings_tab) do g_set_more.rail = true // settings_tabs.odin
	if g_set_gen.sub != .None do g_set_more.general = true
}

// The More line under a page's rows: same height and hairline as the rows above it.
settings_more_row_draw :: proc(dl: ^Draw_List, loc: Locale, px, cy, pw: f32, th: ^Theme, mx, my: f32, live: bool) -> Rect {
	draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
	r := Rect{px - 8, cy, pw + 16, 34}
	hov := live && rect_contains(r, mx, my)
	if hov do draw_rect(dl, r, th.hover_fill, 8.0)
	draw_text_ellipsized(dl, tr(loc, .Launch_More), px, Rect{px, cy + 7, pw - 40, 20}, pw - 40, 13.5, hov ? th.text : th.text_secondary, .Regular)
	draw_ui_icon(dl, .Chevron_Down, px + pw - 6, cy + 17, 12.0, hov ? th.text : th.text_muted)
	return r
}

// The rail's More line, where the folded pages would start.
settings_rail_more_draw :: proc(dl: ^Draw_List, loc: Locale, r: Rect, th: ^Theme, mx, my: f32, live: bool) {
	hov := live && rect_contains(r, mx, my)
	draw_ui_icon(dl, .Chevron_Down, r.x + 15.0, r.y + r.h * 0.5, 12.0, hov ? th.text : th.text_muted)
	draw_text_ellipsized(dl, tr(loc, .Launch_More), r.x + 30, r, max(0, r.w - 40), 13.0, hov ? th.text : th.text_secondary, .Regular)
}

// A press on either More line. `vp` is where the page's rows scroll.
settings_more_click :: proc(app: ^App_State, sg: ^Settings_Geom, vp: Rect, x, y: f32) -> bool {
	if sg.more_r.w > 0 && rect_contains(sg.more_r, x, y) {
		g_set_more.rail = true
		return true
	}
	r := g_set_more.page_r
	if r.w == 0 || !settings_page_folded(app) || !rect_contains(vp, x, y) || !rect_contains(r, x, y) do return false
	#partial switch app.settings_tab {
	case .General:    g_set_more.general = true
	case .Appearance: g_set_more.appearance = true
	}
	g_set_more.page_r = {}
	return true
}

// ── General: short rows, two views behind a row each, the version last ──
// "Always allowed" and "Worktree cleanup" are lists and rule sets that grow; on General they are
// one row each that opens its own view in the same pane (title gets a back arrow, Esc returns).
// About was a page with one line, so the version and update button close out General instead.

Settings_Sub :: enum u8 {None, Always_Allowed, Worktrees, Agents, Backup}

Settings_General_UI :: struct {
	sub:       Settings_Sub,
	back_r:    Rect,
	agents_r:  Rect,
	allowed_r: Rect,
	wtc_r:     Rect,
	backup_r:  Rect,
	whats_new_r: Rect,
}

g_set_gen: Settings_General_UI

settings_sub_title :: proc(sub: Settings_Sub) -> string {
	switch sub {
	case .None:           return ""
	case .Always_Allowed: return "Always allowed"
	case .Worktrees:      return "Worktree cleanup"
	case .Agents:         return "Agents"
	case .Backup:         return "Transfer & backup"
	}
	return ""
}

settings_open_sub :: proc(app: ^App_State, sub: Settings_Sub) {
	g_set_gen.sub = sub
	app.settings_scroll.offset = 0
	if sub == .Agents do agent_defaults_ui_sync()
	if sub == .Backup do backup_ui_sync()
}

// A view only lives while its page is the open one.
settings_sub_sync :: proc(app: ^App_State) {
	open := behavior_is_open(&app.beh, ID_SETTINGS_DIALOG)
	if app.settings_tab != .General || !open do g_set_gen.sub = .None
	if app.settings_tab != .Hosts || !open do g_rsetup.open = false // remote_setup.odin
	settings_more_sync(app, open)
}

// The pane title: the page's, or a back arrow and the open view's.
settings_title_draw :: proc(dl: ^Draw_List, title: string, px, y, w: f32, th: ^Theme, mx, my: f32, live: bool) {
	g_set_gen.back_r = {}
	sub := g_rsetup.open ? remote_setup_title(g_app.locale) : settings_sub_title(g_set_gen.sub)
	if len(sub) == 0 {
		draw_text_ellipsized(dl, title, px, Rect{px, y, w, 24}, w, 17.0, th.text, .Medium)
		return
	}
	g_set_gen.back_r = Rect{px - 6, y - 2, 28 + measure_text(sub, 17.0, .Medium) + 8, 28}
	hov := live && rect_contains(g_set_gen.back_r, mx, my)
	if hov do draw_rect(dl, g_set_gen.back_r, th.hover_fill, 8.0)
	draw_ui_icon(dl, .Chevron_Left, px + 6, y + 12, 13.0, hov ? th.text : th.text_secondary)
	draw_text_ellipsized(dl, sub, px + 22, Rect{px + 22, y, w - 22, 24}, w - 22, 17.0, th.text, .Medium)
	tip(g_set_gen.back_r, title, "Esc", 9500, !live)
}

// Under General's rows: a row for each view that has something in it, then the version.
settings_general_extras_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y, pw: f32, th: ^Theme, mx, my: f32, live: bool) -> (end: f32) {
	u := &g_set_gen
	u.agents_r, u.allowed_r, u.wtc_r, u.backup_r, u.whats_new_r = {}, {}, {}, {}, {}
	pitch := SETTINGS_GENERAL_PITCH
	cy := y
	link :: proc(dl: ^Draw_List, label, value, tip_s: string, px, cy, pw: f32, th: ^Theme, mx, my: f32, live: bool, tip_id: int) -> Rect {
		draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
		r := Rect{px - 8, cy, pw + 16, 34}
		hov := live && rect_contains(r, mx, my)
		if hov do draw_rect(dl, r, th.hover_fill, 8.0)
		lr := Rect{px, cy + 7, measure_text(label, 13.5, .Regular) + 4, 20}
		draw_text_ellipsized(dl, label, px, lr, pw - 80, 13.5, th.text, .Regular)
		if len(tip_s) > 0 do tip(lr, tip_s, "", tip_id, !live)
		draw_ui_icon(dl, .Chevron_Right, px + pw - 6, cy + 17, 12.0, hov ? th.text : th.text_muted)
		if len(value) > 0 do draw_text_right(dl, value, Rect{px, cy, pw - 22, 34}, 0, 13.0, th.text_muted, .Regular)
		return r
	}
	if !g_set_more.general {
		g_set_more.page_r = settings_more_row_draw(dl, app.locale, px, cy, pw, th, mx, my, live)
		cy += pitch
	} else {
		u.agents_r = link(dl, "Agents", "", "Default model, reasoning effort, and CLI arguments per agent", px, cy, pw, th, mx, my, live, 9504)
		cy += pitch
		if n := len(app.client.state.approval_rules); n > 0 {
			u.allowed_r = link(dl, "Always allowed", fmt.tprintf("%d", n), "", px, cy, pw, th, mx, my, live, 9501)
			cy += pitch
		}
		if wtc_settings_poll(app) {
			u.wtc_r = link(dl, "Worktree cleanup", "", "Only worktrees Diri made. Their branches are kept.", px, cy, pw, th, mx, my, live, 9502)
			cy += pitch
		}
		u.backup_r = link(dl, "Transfer & backup", "", "Move sessions, history, and settings to another Mac", px, cy, pw, th, mx, my, live, 9505)
		cy += pitch
	}
	u.whats_new_r = link(dl, tr(app.locale, .Whats_New), "", "", px, cy, pw, th, mx, my, live, 9503) // whats_new.odin
	cy += pitch
	// The version and its update button, where About used to be.
	draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
	app.settings_update_btn_r = update_row_draw(dl, app, Rect{px, cy + 1, pw, 32}, th, mx, my, live) // update_row.odin
	cy += 34
	if go_back_available() do cy += 16 + go_back_draw(dl, app, Rect{px, cy + 16, pw, 32}, th, mx, my, live) // go_back.odin
	return cy
}

// Clicks on General that aren't a row's control. `vp` is where the rows scroll.
settings_general_click :: proc(app: ^App_State, vp: Rect, x, y: f32) -> bool {
	u := &g_set_gen
	if u.sub != .None {
		if u.back_r.w > 0 && rect_contains(u.back_r, x, y) {
			settings_open_sub(app, .None)
			return true
		}
		return false
	}
	if !rect_contains(vp, x, y) do return false // scrolled under the title
	switch {
	case u.agents_r.w > 0 && rect_contains(u.agents_r, x, y):
		settings_open_sub(app, .Agents)
	case u.allowed_r.w > 0 && rect_contains(u.allowed_r, x, y):
		settings_open_sub(app, .Always_Allowed)
	case u.wtc_r.w > 0 && rect_contains(u.wtc_r, x, y):
		settings_open_sub(app, .Worktrees)
	case u.backup_r.w > 0 && rect_contains(u.backup_r, x, y):
		settings_open_sub(app, .Backup)
	case u.whats_new_r.w > 0 && rect_contains(u.whats_new_r, x, y):
		whats_new_open(app, keep_overlays = true) // over Settings, which is still there after Esc
	case app.settings_update_btn_r.w > 0 && rect_contains(app.settings_update_btn_r, x, y):
		update_row_press(app) // update_row.odin
	case go_back_click(x, y): // go_back.odin
	case:
		return false
	}
	return true
}

// Esc in a view goes back to General before it closes Settings.
settings_general_escape :: proc(app: ^App_State) -> bool {
	if g_set_gen.sub == .None || app.settings_tab != .General || !settings_on_top(app) do return false
	settings_open_sub(app, .None)
	return true
}

@(test)
test_settings_more_folds_until_pressed :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	saved_beh, saved_more, saved_gen := g_app.beh, g_set_more, g_set_gen
	defer {g_app.beh, g_set_more, g_set_gen = saved_beh, saved_more, saved_gen}
	g_set_more, g_set_gen = {}, {}
	_ = behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})

	// The rail: six everyday pages and More where the seventh would be.
	sg := compute_settings_geom(app, 1280, 800)
	shown, everyday := 0, 0
	for tab in Settings_Tab do if settings_tab_here(tab) && !settings_tab_folded(tab) do everyday += 1
	for r, tab in sg.nav_rects do if r.w > 0 {
		shown += 1
		testing.expectf(t, !settings_tab_folded(tab), "%v is everyday", tab)
	}
	testing.expect_value(t, shown, everyday)
	testing.expect_value(t, sg.more_r.y, sg.rail_r.y + 60 + f32(everyday) * 36)
	testing.expect(t, settings_more_click(app, &sg, {}, sg.more_r.x + 4, sg.more_r.y + 4))
	sg = compute_settings_geom(app, 1280, 800)
	testing.expect_value(t, sg.more_r.w, f32(0))
	testing.expect_value(t, sg.nav_rects[.Keyboard].y, sg.rail_r.y + 60 + f32(everyday) * 36 + SETTINGS_RAIL_FOLD_GAP)

	// Pages: the short list, then all of it once More is pressed.
	app.settings_tab = .Appearance
	testing.expect_value(t, compute_settings_geom(app, 1280, 800).row_count, len(SETTINGS_APPEARANCE_ROWS))
	g_set_more.appearance = true
	testing.expect_value(t, compute_settings_geom(app, 1280, 800).row_count, len(SETTINGS_APPEARANCE_ROWS) + len(SETTINGS_APPEARANCE_MORE))

	// Closing Settings folds it all again; a folded page opened directly unfolds the rail.
	behavior_dismiss_top(&app.beh)
	settings_sub_sync(app)
	testing.expect(t, !g_set_more.rail && !g_set_more.appearance)
	app.settings_tab = .Mcp
	_ = behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	sg = compute_settings_geom(app, 1280, 800)
	testing.expect(t, sg.nav_rects[.Mcp].w > 0 && sg.more_r.w == 0, "the open page is in the rail")
}
