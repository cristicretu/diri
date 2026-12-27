package diri

import "core:fmt"

// Settings › General, last row (About was folded into it): the version on the left; on the right, in one place, what can be done
// about updates or what is going on. Sparkle's answers arrive as a state (sparkle_bridge.m), never
// as a window. An update that is ready also has its note (update_ready.odin).

UPD_OK_FOR  :: 4.0 // "Up to date" is seen this long, then the button is back
UPD_BAD_FOR :: 8.0

Upd_Act :: enum {
	None, // words, not a button
	Check,
	Install,
	Restart,
	Download, // opens the release page (updater_desktop.odin)
}

Upd_Row :: struct {
	label: string,
	act:   Upd_Act,
	wake:  f32, // seconds until it says something else by itself (0 = never)
	tell:  bool, // a result, said out loud once for VoiceOver
}

// `now` runs only while the row is on screen, so a result waits to be seen.
updater_row :: proc(u: ^Updater_State, loc: Locale, now: f64, restarting: bool) -> (row: Upd_Row) {
	first := !u.seen
	if first do u.seen, u.seen_at = true, now
	ver := string(u.version_buf[:u.version_len])
	say :: proc(loc: Locale, id: Str_Id, ver: string) -> string {return fmt.tprintf(tr(loc, id), ver)}

	show_for: f64
	switch u.status {
	case .Idle:
	case .Checking:
		return {label = tr(loc, .Updates_Checking)}
	case .Downloading:
		return {label = say(loc, .Updates_Downloading, ver)}
	case .Installing:
		return {label = say(loc, .Updates_Installing, ver)}
	case .Ready:
		if restarting do return {label = tr(loc, .Update_Restarting)}
		return {label = tr(loc, .Update_Restart), act = .Restart}
	case .On_Quit:
		return {label = say(loc, .Updates_On_Quit, ver)}
	case .Update_Available:
		if u.sparkle_available do return {label = say(loc, .Updates_Get, ver), act = .Install}
		if u.download_only do return {label = say(loc, .Updates_Download, ver), act = .Download}
		row.label, show_for = say(loc, .Updates_Available, ver), UPD_BAD_FOR // a build that can't update itself
	case .Up_To_Date:
		row.label, show_for = tr(loc, .Updates_None), UPD_OK_FOR
	case .Error:
		row.label, show_for = tr(loc, .Updates_Failed), UPD_BAD_FOR
	case .Install_Failed:
		row.label, show_for = say(loc, .Updates_Install_Failed, ver), UPD_BAD_FOR
	case .Move_App:
		row.label, show_for = tr(loc, .Updates_Move), UPD_BAD_FOR
	case .Old_Macos:
		row.label, show_for = say(loc, .Updates_Macos, ver), UPD_BAD_FOR
	case .Reopen:
		row.label, show_for = tr(loc, .Updates_Reopen), UPD_BAD_FOR
	}
	left := u.seen_at + show_for - now
	if show_for > 0 && left > 0.002 {
		row.wake, row.tell = f32(left), first
		return row
	}
	return {label = tr(loc, .Updates_Check), act = .Check}
}

// Once per frame: takes over what Sparkle last said. Two compares when nothing changed.
updater_sync :: proc(u: ^Updater_State) {
	desk_updater_tick(u, g_app.elapsed_sec) // Linux and Windows
	// Sparkle loads with the menu bar, after the app's own state is set up.
	if diri_os_updater_has_sparkle() do u.sparkle_available = true
	if !u.sparkle_available do return
	buf: [64]u8
	s := Updater_Status(diri_os_updater_state(raw_data(buf[:]), i32(len(buf))))
	updater_set(u, s, string(cstring(raw_data(buf[:]))))
}

// Returns where the button is ({} while there is none).
update_row_draw :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, th: ^Theme, mx, my: f32, live: bool) -> Rect {
	u := &app.updater
	if !HAS_UPDATES && !desk_updater_active() {
		vbuf: [64]u8
		draw_text_ellipsized(dl, updater_display_version(u, vbuf[:]), r.x, r, r.w, 13.0, th.text_secondary)
		return {}
	}
	row := updater_row(u, app.locale, app.elapsed_sec, g_un.phase == .Restarting)
	if row.wake > 0 do diri_os_request_render_after(f64(row.wake) * 1000 + 4)
	if row.tell do diri_os_announce(fmt.ctprintf("%s", row.label))

	pt := size_metrics(.Compact).body_pt - 0.5 // draw_ff_button's
	w := min(measure_text(row.label, pt), r.w)
	buf: [64]u8
	ver := updater_display_version(u, buf[:])
	left := ver
	if (u.sparkle_available || desk_updater_installs()) && row.act != .Install && row.act != .Download do left = fmt.tprintf(tr(app.locale, .Updates_Auto), ver)
	// Short in a narrow window whatever the right side says, so it doesn't come and go.
	if measure_text(left, 13.0) > r.w - max(w, 200) - 16 do left = ver
	if room := r.w - w - 16; measure_text(left, 13.0) <= room do draw_text_ellipsized(dl, left, r.x, r, room, 13.0, th.text_secondary)

	if row.act == .None || row.wake > 0 {
		draw_text_ellipsized(dl, row.label, r.x + r.w - w, r, w + 1, pt, th.text_muted)
		return {}
	}
	b := Rect{r.x + r.w - w - (skin_has_ruled_lists(th) ? 24 : 12), r.y + 2, w + 24, 28} // the label lines up with the shortcut keys below
	draw_ff_button(dl, b, row.label, .Ghost, th, .Compact, live && rect_contains(b, mx, my), false, false)
	return b
}

update_row_press :: proc(app: ^App_State) {
	#partial switch updater_row(&app.updater, app.locale, app.elapsed_sec, g_un.phase == .Restarting).act {
	case .Check:
		trigger_check_for_updates()
	case .Install:
		diri_os_updater_install_available()
	case .Restart:
		update_note_restart()
	case .Download:
		desk_open_page()
	}
	updater_sync(&app.updater)
}

// About is the bottom of General: open General on its main view, scrolled to the version.
settings_open_about :: proc(app: ^App_State, dlg_r, from: Rect) {
	settings_open_tab(app, .General, dlg_r, from)
	g_set_gen.sub = .None
	app.settings_scroll.offset = 1e6 // clamped to the end when drawn
}

settings_open_tab :: proc(app: ^App_State, tab: Settings_Tab, dlg_r, from: Rect) {
	if tab != app.settings_tab do app.settings_scroll.offset = 0
	app.settings_tab = tab
	if behavior_is_open(&app.beh, ID_SETTINGS_DIALOG) do return
	if behavior_open_overlay(&app.beh, Overlay_Layer {
		id = ID_SETTINGS_DIALOG, kind = .Modal,
		bounds = dlg_r, trigger_bounds = from,
		trigger_id = ID_SETTINGS_TRIG, initial_focus_id = ID_SETTINGS_CLOSE,
		trap_focus = true,
	}) {
		trigger_overlay_entrance(app)
	}
}

// Once per frame, before events. The app menu's "Check for Updates…" opens About and checks; the
// sidebar's "Update ready", for an update that needs Install, only opens it.
update_about_tick :: proc(app: ^App_State, dlg_r, from: Rect) {
	updater_sync(&app.updater)
	check := diri_os_updater_take_about()
	if !check && !g_un.about do return
	g_un.about = false
	if theme_editor_is_open() { // it covers Settings
		g_te.open = false
		g_themes.preview_on = false
		themes_bump()
	}
	app.sidebar_peeking = false
	app.peek_sp.target = 0
	for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	settings_open_about(app, dlg_r, from)
	if check {
		trigger_check_for_updates()
		updater_sync(&app.updater)
	}
}
