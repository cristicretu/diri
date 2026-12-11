package diri

import "core:testing"
import "core:time"

// Settings > Notifications: the master switch, "Only when Diri is in the background", the
// macOS permission (only when it is not on), one sound per event with a preview, and the
// existing "Read replies aloud". Drawn as its own page so the sound picker can list every
// system sound instead of the shared six-option select.

Notify_Str :: enum {
	Show,
	Bg_Only,
	Sounds,
	Ev_Finished,
	Ev_Failed,
	Ev_Needs,
	None,
	Play,
	Denied,
	Open_Settings,
	Not_Asked,
	Allow,
	Unavailable,
}

notify_str :: proc(loc: Locale, s: Notify_Str) -> string {
	switch loc {
	case .EN:
		switch s {
		case .Show:          return "Show notifications"
		case .Bg_Only:       return "Only when Diri is in the background"
		case .Sounds:        return "Sounds"
		case .Ev_Finished:   return "Finished"
		case .Ev_Failed:     return "Failed"
		case .Ev_Needs:      return "Needs you"
		case .None:          return "None"
		case .Play:          return "Play"
		case .Denied:        return "Notifications for Diri are off in System Settings."
		case .Open_Settings: return "Open System Settings"
		case .Not_Asked:     return "macOS will ask the first time an agent needs you."
		case .Allow:         return "Allow now"
		case .Unavailable:   return "Notifications need the installed app."
		}
	case .ES:
		switch s {
		case .Show:          return "Mostrar notificaciones"
		case .Bg_Only:       return "Solo con Diri en segundo plano"
		case .Sounds:        return "Sonidos"
		case .Ev_Finished:   return "Terminado"
		case .Ev_Failed:     return "Falló"
		case .Ev_Needs:      return "Te necesita"
		case .None:          return "Ninguno"
		case .Play:          return "Reproducir"
		case .Denied:        return "Las notificaciones de Diri están desactivadas en Ajustes del Sistema."
		case .Open_Settings: return "Abrir Ajustes del Sistema"
		case .Not_Asked:     return "macOS preguntará la primera vez que un agente te necesite."
		case .Allow:         return "Permitir ahora"
		case .Unavailable:   return "Las notificaciones requieren la app instalada."
		}
	case .ZH:
		switch s {
		case .Show:          return "显示通知"
		case .Bg_Only:       return "仅在 Diri 处于后台时"
		case .Sounds:        return "声音"
		case .Ev_Finished:   return "已完成"
		case .Ev_Failed:     return "失败"
		case .Ev_Needs:      return "需要你"
		case .None:          return "无"
		case .Play:          return "播放"
		case .Denied:        return "Diri 的通知已在系统设置中关闭。"
		case .Open_Settings: return "打开系统设置"
		case .Not_Asked:     return "智能体第一次需要你时，macOS 会询问。"
		case .Allow:         return "立即允许"
		case .Unavailable:   return "通知需要安装后的应用。"
		}
	}
	return ""
}

NOTIFY_PICK_ROW_H :: f32(28.0)
NOTIFY_PICK_W :: f32(172.0)

Notify_Settings_View :: struct {
	master_r:  Rect,
	bg_r:      Rect,
	perm_btn:  Rect,
	speak_r:   Rect,
	play_r:    [NOTIFY_EVENT_COUNT]Rect,
	pick_r:    [NOTIFY_EVENT_COUNT]Rect,
	play_t:    [NOTIFY_EVENT_COUNT]f32, // > 0 while that preview plays
	menu_open: int, // event whose picker is open, -1 = none
	menu_r:    Rect,
	menu_hov:  int,
	last_draw: time.Tick, // a gap since the last frame means the page was just opened
	auth:      Notify_Auth, // read once per frame while the page is shown
}

g_notify_settings := Notify_Settings_View{menu_open = -1}

NOTIFY_PREVIEW_SECS :: f32(1.0)

// Which permission line to show, if any. Nothing while notifications are on and allowed.
notify_perm_line :: proc(master: bool, auth: Notify_Auth) -> (text: Notify_Str, button: Notify_Str, show, has_button: bool) {
	if !master do return
	#partial switch auth {
	case .Denied:         return .Denied, .Open_Settings, true, true
	case .Not_Determined: return .Not_Asked, .Allow, true, true
	case .Unavailable:    return .Unavailable, .None, true, false
	}
	return
}

notify_menu_rect :: proc(trigger: Rect, dlg: Rect) -> Rect {
	h := f32(len(NOTIFY_SOUND_NAMES) + 1) * NOTIFY_PICK_ROW_H + 12
	y := trigger.y + trigger.h + 4
	y = min(y, dlg.y + dlg.h - h - 12)
	y = max(y, dlg.y + 12)
	return Rect{trigger.x, y, trigger.w, h}
}

notify_settings_draw :: proc(app: ^App_State, dl: ^Draw_List, pane, dlg: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (anim: bool) {
	v := &g_notify_settings
	loc := app.locale
	if v.last_draw._nsec == 0 || time.duration_seconds(time.tick_since(v.last_draw)) > 0.5 {
		diri_os_notify_refresh_status() // a change in System Settings shows up when the page opens
		v.menu_open = -1
	}
	v.last_draw = time.tick_now()
	v.auth = alert_bridge(&g_alerts).auth()
	menu := v.menu_open >= 0
	hit_live := live && !menu

	px := pane.x + 28
	pw := max(100.0, pane.w - 56)
	ctrl_x := px + pw - NOTIFY_PICK_W
	y := pane.y + 76

	row_title :: proc(dl: ^Draw_List, s: string, px, y, max_w: f32, col: Color) {
		draw_text_ellipsized(dl, s, px, Rect{px, y + 7, max_w, 20}, max_w, 13.5, col, .Regular)
	}
	hairline :: proc(dl: ^Draw_List, px, y, pw: f32, th: ^Theme) {
		draw_rect(dl, Rect{px, y + 47, pw, 1}, th.border)
	}
	switch_r :: proc(px, pw, y: f32) -> Rect {
		return Rect{px + pw - 34, y + 7, 34, 20}
	}

	// Master switch.
	v.master_r = switch_r(px, pw, y)
	row_title(dl, notify_str(loc, .Show), px, y, pw - 60, th.text)
	draw_settings_switch(dl, v.master_r, app.alerts_on, hit_live && rect_contains(v.master_r, mx, my), th)
	hairline(dl, px, y, pw, th)
	y += SETTINGS_ROW_PITCH

	dim := app.alerts_on ? th.text : th.text_muted
	v.bg_r = switch_r(px, pw, y)
	row_title(dl, notify_str(loc, .Bg_Only), px, y, pw - 60, dim)
	draw_settings_switch(dl, v.bg_r, app.notify.bg_only, hit_live && rect_contains(v.bg_r, mx, my), th)
	y += SETTINGS_ROW_PITCH

	// Permission, only when macOS will not show them.
	v.perm_btn = {}
	if txt, btn, show, has_btn := notify_perm_line(app.alerts_on, v.auth); show {
		y -= 14
		tw := pw
		if has_btn {
			lbl := notify_str(loc, btn)
			bw := measure_text(lbl, 12.5, .Regular) + 28
			v.perm_btn = Rect{px + pw - bw, y + 2, bw, 30}
			draw_ff_button(dl, v.perm_btn, lbl, .Outline, th, .Compact, hit_live && rect_contains(v.perm_btn, mx, my), false, false)
			tw = pw - bw - 16
		}
		draw_text_ellipsized(dl, notify_str(loc, txt), px, Rect{px, y + 7, tw, 20}, tw, 12.5, th.text_secondary, .Regular)
		y += 48
	}
	draw_rect(dl, Rect{px, y - 13, pw, 1}, th.border)

	when !HAS_SOUNDS do return

	// One sound per event.
	draw_text_ellipsized(dl, notify_str(loc, .Sounds), px, Rect{px, y + 4, pw, 18}, pw, 12.0, th.text_muted, .Regular)
	y += 30
	ev_names := [NOTIFY_EVENT_COUNT]Notify_Str{.Ev_Finished, .Ev_Failed, .Ev_Needs}
	for k in 0 ..< NOTIFY_EVENT_COUNT {
		row_title(dl, notify_str(loc, ev_names[k]), px, y, ctrl_x - px - 48, dim)
		pr := Rect{ctrl_x, y, NOTIFY_PICK_W, 34}
		v.pick_r[k] = pr
		name := notify_sound_name(app.notify.sounds[k])
		lbl := len(name) > 0 ? name : notify_str(loc, .None)
		draw_ff_select_trigger(dl, pr, lbl, v.menu_open == k, hit_live && rect_contains(pr, mx, my), false, th)
		v.play_r[k] = {}
		if len(name) > 0 {
			bt := Rect{ctrl_x - 38, y + 4, 26, 26}
			v.play_r[k] = bt
			if v.play_t[k] > 0 {
				v.play_t[k] = max(0, v.play_t[k] - dt)
				anim = true
			}
			hov := hit_live && rect_contains(bt, mx, my)
			if v.play_t[k] > 0 do draw_rect(dl, bt, th.active_fill, bt.h * 0.5)
			else if hov do draw_rect(dl, bt, th.hover_fill, bt.h * 0.5)
			draw_ui_icon(dl, .Volume_Max, bt.x + bt.w * 0.5, bt.y + bt.h * 0.5, 13.5, hov || v.play_t[k] > 0 ? th.text : th.text_muted)
			tip(bt, notify_str(loc, .Play), "", 60 + k, !hit_live)
		}
		y += 46
	}
	draw_rect(dl, Rect{px, y - 4, pw, 1}, th.border)
	y += 10

	// Read replies aloud (kept from the old page; its preview is settings_simple.odin's).
	v.speak_r = switch_r(px, pw, y)
	row_title(dl, tr(loc, .Auto_Speak_Label), px, y, pw - 100, th.text)
	draw_settings_switch(dl, v.speak_r, app.voice.auto_speak_enabled, hit_live && rect_contains(v.speak_r, mx, my), th)
	anim |= settings_preview_draw(app, dl, .Auto_Speak, v.speak_r, th, mx, my, hit_live, dt)

	// Sound picker, over everything else on the page.
	if menu {
		k := v.menu_open
		v.menu_r = notify_menu_rect(v.pick_r[k], dlg)
		draw_surface(dl, v.menu_r, 4, 14.0, th, 2)
		v.menu_hov = -1
		for i in 0 ..= len(NOTIFY_SOUND_NAMES) {
			ir := Rect{v.menu_r.x + 6, v.menu_r.y + 6 + f32(i) * NOTIFY_PICK_ROW_H, v.menu_r.w - 12, NOTIFY_PICK_ROW_H - 2}
			hov := live && rect_contains(ir, mx, my)
			if hov {
				v.menu_hov = i
				draw_rect(dl, ir, th.hover_fill, ir.h * 0.5)
			}
			sel := int(app.notify.sounds[k]) == i
			lbl := i == 0 ? notify_str(loc, .None) : NOTIFY_SOUND_NAMES[i - 1]
			draw_text_ellipsized(dl, lbl, ir.x + 12, ir, max(0, ir.w - 34), 13.0, sel || hov ? th.text : th.text_secondary, .Regular)
			if sel do draw_text_right(dl, "✓", ir, 12, 12.0, th.text_secondary, .Regular)
		}
	}
	return
}

notify_settings_play :: proc(app: ^App_State, k: int) {
	name := notify_sound_name(app.notify.sounds[k])
	if len(name) == 0 do return
	alert_bridge(&g_alerts).play(name)
	g_notify_settings.play_t[k] = NOTIFY_PREVIEW_SECS
}

notify_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	v := &g_notify_settings
	if v.menu_open >= 0 {
		k := v.menu_open
		if rect_contains(v.menu_r, x, y) {
			i := int((y - v.menu_r.y - 6) / NOTIFY_PICK_ROW_H)
			if i >= 0 && i <= len(NOTIFY_SOUND_NAMES) {
				app.notify.sounds[k] = u8(i)
				v.menu_open = -1
				notify_settings_play(app, k)
				persist_prefs_to_daemon(app)
			}
		} else {
			v.menu_open = -1
		}
		return true // a click outside only closes the picker
	}
	if rect_contains(v.master_r, x, y) {
		app.alerts_on = !app.alerts_on
		persist_prefs_to_daemon(app)
		return true
	}
	if rect_contains(v.bg_r, x, y) {
		app.notify.bg_only = !app.notify.bg_only
		persist_prefs_to_daemon(app)
		return true
	}
	if v.perm_btn.w > 0 && rect_contains(v.perm_btn, x, y) {
		if v.auth == .Denied do diri_os_open_notification_settings()
		else do alert_bridge(&g_alerts).request_auth()
		return true
	}
	if rect_contains(v.speak_r, x, y) {
		if voice_set_auto_speak(&app.voice, !app.voice.auto_speak_enabled) do diri_os_tts_stop()
		persist_prefs_to_daemon(app)
		return true
	}
	for k in 0 ..< NOTIFY_EVENT_COUNT {
		if v.play_r[k].w > 0 && rect_contains(v.play_r[k], x, y) {
			if v.play_t[k] <= 0 do notify_settings_play(app, k)
			return true
		}
		if rect_contains(v.pick_r[k], x, y) {
			v.menu_open = k
			return true
		}
	}
	return false
}

// Esc closes the picker before it closes Settings.
notify_settings_escape :: proc(app: ^App_State) -> bool {
	if app.settings_tab != 4 || g_notify_settings.menu_open < 0 do return false
	g_notify_settings.menu_open = -1
	return true
}

@(test)
test_notify_perm_line :: proc(t: ^testing.T) {
	txt, btn, show, has := notify_perm_line(true, .Denied)
	testing.expect(t, show && has && txt == .Denied && btn == .Open_Settings)
	txt, btn, show, has = notify_perm_line(true, .Not_Determined)
	testing.expect(t, show && has && txt == .Not_Asked && btn == .Allow)
	_, _, show, has = notify_perm_line(true, .Unavailable)
	testing.expect(t, show && !has)
	_, _, show, _ = notify_perm_line(true, .Authorized)
	testing.expect(t, !show, "allowed: no line")
	_, _, show, _ = notify_perm_line(true, .Unknown)
	testing.expect(t, !show, "not read yet: no flash of a wrong state")
	_, _, show, _ = notify_perm_line(false, .Denied)
	testing.expect(t, !show, "master off: permission is moot")
}

@(test)
test_notify_menu_stays_inside_dialog :: proc(t: ^testing.T) {
	dlg := Rect{0, 0, 960, 656}
	r := notify_menu_rect(Rect{700, 500, 172, 34}, dlg)
	testing.expect(t, r.y + r.h <= dlg.y + dlg.h - 12)
	testing.expect(t, r.y >= dlg.y + 12)
	testing.expect_value(t, r.h, f32(15) * NOTIFY_PICK_ROW_H + 12)
}
