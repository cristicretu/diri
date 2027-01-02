package diri

import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Settings > Notifications: the master switch, "Only when Diri is in the background", the
// macOS permission (only when it is not on), one sound per event with an audio-reactive
// preview, and the existing "Read replies aloud". The sound picker lists Diri's synthesized
// voices first, separated by a hairline rule from macOS system sounds, and scrolls cleanly
// inside the Settings dialog.

Notify_Str :: enum {
	Show,
	Bg_Only,
	Quiet_Hours,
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
	Voice,
	Voice_System,
	Voice_Downloading,
	Voice_Retry,
	Speak_Per_Chat,
	Speak_All_Chats,
	Speak_Off,
	Speak_Tip,
}

notify_str :: proc(loc: Locale, s: Notify_Str) -> string {
	switch loc {
	case .EN:
		switch s {
		case .Show:              return "Show notifications"
		case .Bg_Only:           return "Only when Diri is in the background"
		case .Quiet_Hours:       return "Quiet hours"
		case .Sounds:            return "Sounds"
		case .Ev_Finished:       return "Finished"
		case .Ev_Failed:         return "Failed"
		case .Ev_Needs:          return "Needs you"
		case .None:              return "None"
		case .Play:              return "Play"
		case .Denied:            return "Notifications for Diri are off in System Settings."
		case .Open_Settings:     return "Open System Settings"
		case .Not_Asked:         return "macOS will ask the first time an agent needs you."
		case .Allow:             return "Allow now"
		case .Unavailable:       return "Notifications need the installed app."
		case .Voice:             return "Voice"
		case .Voice_System:      return "System"
		case .Voice_Downloading: return "Downloading voice…"
		case .Voice_Retry:       return "Retry"
		case .Speak_Per_Chat:    return "Per chat"
		case .Speak_All_Chats:   return "All chats"
		case .Speak_Off:         return "Off"
		case .Speak_Tip:         return "Turn voice on per chat in the header, or for all chats"
		}
	case .ES:
		switch s {
		case .Show:              return "Mostrar notificaciones"
		case .Bg_Only:           return "Solo con Diri en segundo plano"
		case .Quiet_Hours:       return "Horario de silencio"
		case .Sounds:            return "Sonidos"
		case .Ev_Finished:       return "Terminado"
		case .Ev_Failed:         return "Falló"
		case .Ev_Needs:          return "Te necesita"
		case .None:              return "Ninguno"
		case .Play:              return "Reproducir"
		case .Denied:            return "Las notificaciones de Diri están desactivadas en Ajustes del Sistema."
		case .Open_Settings:     return "Abrir Ajustes del Sistema"
		case .Not_Asked:         return "macOS preguntará la primera vez que un agente te necesite."
		case .Allow:             return "Permitir ahora"
		case .Unavailable:       return "Las notificaciones requieren la app instalada."
		case .Voice:             return "Voz"
		case .Voice_System:      return "Sistema"
		case .Voice_Downloading: return "Descargando voz…"
		case .Voice_Retry:       return "Reintentar"
		case .Speak_Per_Chat:    return "Por chat"
		case .Speak_All_Chats:   return "Todos los chats"
		case .Speak_Off:         return "Desactivado"
		case .Speak_Tip:         return "Activa la voz por chat en la cabecera, o para todos los chats"
		}
	case .ZH:
		switch s {
		case .Show:              return "显示通知"
		case .Bg_Only:           return "仅在 Diri 处于后台时"
		case .Quiet_Hours:       return "免打扰时段"
		case .Sounds:            return "声音"
		case .Ev_Finished:       return "已完成"
		case .Ev_Failed:         return "失败"
		case .Ev_Needs:          return "需要你"
		case .None:              return "无"
		case .Play:              return "播放"
		case .Denied:            return "Diri 的通知已在系统设置中关闭。"
		case .Open_Settings:     return "打开系统设置"
		case .Not_Asked:         return "智能体第一次需要你时，macOS 会询问。"
		case .Allow:             return "立即允许"
		case .Unavailable:       return "通知需要安装后的应用。"
		case .Voice:             return "声音"
		case .Voice_System:      return "系统"
		case .Voice_Downloading: return "正在下载语音…"
		case .Voice_Retry:       return "重试"
		case .Speak_Per_Chat:    return "按对话"
		case .Speak_All_Chats:   return "所有对话"
		case .Speak_Off:         return "关闭"
		case .Speak_Tip:         return "在对话顶部按需开启，或为所有对话开启"
		}
	case .JA:
		switch s {
		case .Show:              return "通知を表示"
		case .Bg_Only:           return "Diri がバックグラウンドにあるときだけ"
		case .Quiet_Hours:       return "通知を停止する時間帯"
		case .Sounds:            return "サウンド"
		case .Ev_Finished:       return "完了"
		case .Ev_Failed:         return "失敗"
		case .Ev_Needs:          return "対応が必要"
		case .None:              return "なし"
		case .Play:              return "再生"
		case .Denied:            return "システム設定で Diri の通知がオフになっています。"
		case .Open_Settings:     return "システム設定を開く"
		case .Not_Asked:         return "エージェントが確認を求めるとき、最初に macOS が許可を確認します。"
		case .Allow:             return "今すぐ許可"
		case .Unavailable:       return "通知にはインストール済みのアプリが必要です。"
		case .Voice:             return "音声"
		case .Voice_System:      return "システム"
		case .Voice_Downloading: return "音声をダウンロード中…"
		case .Voice_Retry:       return "再試行"
		case .Speak_Per_Chat:    return "チャットごと"
		case .Speak_All_Chats:   return "すべてのチャット"
		case .Speak_Off:         return "オフ"
		case .Speak_Tip:         return "チャットごとにヘッダーからオンにするか、すべてのチャットでオンにします"
		}
	case .KO:
		switch s {
		case .Show:              return "알림 표시"
		case .Bg_Only:           return "Diri가 백그라운드에 있을 때만"
		case .Quiet_Hours:       return "방해 금지 시간"
		case .Sounds:            return "사운드"
		case .Ev_Finished:       return "완료됨"
		case .Ev_Failed:         return "실패함"
		case .Ev_Needs:          return "확인 필요"
		case .None:              return "없음"
		case .Play:              return "재생"
		case .Denied:            return "시스템 설정에서 Diri 알림이 꺼져 있습니다."
		case .Open_Settings:     return "시스템 설정 열기"
		case .Not_Asked:         return "에이전트가 확인을 요청할 때 macOS가 처음 한 번 권한을 묻습니다."
		case .Allow:             return "지금 허용"
		case .Unavailable:       return "알림은 설치된 앱에서만 사용할 수 있습니다."
		case .Voice:             return "음성"
		case .Voice_System:      return "시스템"
		case .Voice_Downloading: return "음성 다운로드 중…"
		case .Voice_Retry:       return "다시 시도"
		case .Speak_Per_Chat:    return "채팅별"
		case .Speak_All_Chats:   return "모든 채팅"
		case .Speak_Off:         return "끄기"
		case .Speak_Tip:         return "헤더에서 채팅별로 음성을 켜거나 모든 채팅에 적용하세요"
		}
	}
	return ""
}

NOTIFY_PICK_ROW_H :: f32(28.0)
NOTIFY_PICK_DIV_H :: f32(9.0) // hairline divider between synthesized voices and macOS sounds
NOTIFY_PICK_PAD   :: f32(6.0)
NOTIFY_PICK_MAX_H :: f32(385.0) // exact fit for 13 rows + divider + padding (no half-clipped row at scroll 0)
NOTIFY_PICK_W     :: f32(172.0)

Notify_Settings_View :: struct {
	master_r:     Rect,
	bg_r:         Rect,
	quiet_r:      Rect,
	time_r:       [2]Rect,
	time_menu:    int, // 1 = start, 2 = end
	time_list:    Ff_List,
	time_menu_r:  Rect,
	time_mx, time_my: f32,
	perm_btn:     Rect,
	speak_r:          Rect,
	speak_menu_open:  bool,
	speak_menu_r:     Rect,
	voice_pick_r:     Rect,
	voice_play_r:     Rect,
	voice_retry_r:    Rect,
	voice_menu_open:  bool,
	voice_menu_r:     Rect,
	voice_preview_t:  f32,
	play_r:           [NOTIFY_EVENT_COUNT]Rect,
	pick_r:       [NOTIFY_EVENT_COUNT]Rect,
	play_t:       [NOTIFY_EVENT_COUNT]f32, // > 0 while that preview plays
	play_dur:     [NOTIFY_EVENT_COUNT]f32, // total duration of current preview
	play_env:     [NOTIFY_EVENT_COUNT][NOTIFY_ENV_BINS]f32, // real normalized RMS envelope
	preview_walk: int, // steps through harmonic walk on repeated Finished previews
	preview_seq:  u32,
	menu_open:    int, // event whose picker is open, -1 = none
	menu_r:       Rect,
	menu_scroll:  f32,
	menu_hov:     int,
	last_draw:    time.Tick, // a gap since the last frame means the page was just opened
	auth:         Notify_Auth, // read once per frame while the page is shown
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

// Content y-offset of item i (0 = None, 1..NOTIFY_SYNTH_COUNT = Diri voices, rest = macOS).
notify_menu_item_y :: proc(i: int) -> f32 {
	y := f32(i) * NOTIFY_PICK_ROW_H
	if i > NOTIFY_SYNTH_COUNT do y += NOTIFY_PICK_DIV_H
	return y
}

notify_menu_content_h :: proc() -> f32 {
	return f32(len(NOTIFY_SOUND_NAMES) + 1) * NOTIFY_PICK_ROW_H + NOTIFY_PICK_DIV_H
}

notify_menu_max_scroll :: proc(menu_r: Rect) -> f32 {
	inner_h := max(f32(0), menu_r.h - NOTIFY_PICK_PAD * 2)
	return max(f32(0), notify_menu_content_h() - inner_h)
}

notify_menu_rect :: proc(trigger: Rect, dlg: Rect) -> Rect {
	total := notify_menu_content_h() + NOTIFY_PICK_PAD * 2
	h := min(total, min(NOTIFY_PICK_MAX_H, max(f32(120), dlg.h - 24)))
	y := trigger.y + trigger.h + 4
	y = min(y, dlg.y + dlg.h - h - 12)
	y = max(y, dlg.y + 12)
	return Rect{trigger.x, y, trigger.w, h}
}

// Hit-tests a y coordinate inside the scrolled picker content. Returns -1 on the divider or out of range.
notify_menu_hit_item :: proc(rel_y: f32) -> int {
	if rel_y < 0 do return -1
	div_y := f32(NOTIFY_SYNTH_COUNT + 1) * NOTIFY_PICK_ROW_H
	if rel_y >= div_y && rel_y < div_y + NOTIFY_PICK_DIV_H do return -1
	adj := rel_y >= div_y + NOTIFY_PICK_DIV_H ? (rel_y - NOTIFY_PICK_DIV_H) : rel_y
	i := int(adj / NOTIFY_PICK_ROW_H)
	if i < 0 || i > len(NOTIFY_SOUND_NAMES) do return -1
	return i
}

notify_preview_level :: proc(v: ^Notify_Settings_View, k: int) -> f32 {
	if k < 0 || k >= NOTIFY_EVENT_COUNT || v.play_t[k] <= 0 || v.play_dur[k] <= 0 do return 0
	frac := clamp(1.0 - v.play_t[k] / v.play_dur[k], 0.0, 0.9999)
	pos := frac * f32(NOTIFY_ENV_BINS - 1)
	i0 := int(pos)
	i1 := min(NOTIFY_ENV_BINS - 1, i0 + 1)
	t := pos - f32(i0)
	return v.play_env[k][i0] * (1 - t) + v.play_env[k][i1] * t
}

notify_voice_menu_item_y :: proc(i: int) -> f32 {
	y := f32(i) * NOTIFY_PICK_ROW_H
	if i > 0 do y += NOTIFY_PICK_DIV_H
	return y
}

notify_voice_menu_content_h :: proc() -> f32 {
	return f32(POCKET_VOICE_COUNT + 1) * NOTIFY_PICK_ROW_H + NOTIFY_PICK_DIV_H
}

notify_voice_menu_rect :: proc(trigger: Rect, dlg: Rect) -> Rect {
	total := notify_voice_menu_content_h() + NOTIFY_PICK_PAD * 2
	h := min(total, min(NOTIFY_PICK_MAX_H, max(f32(120), dlg.h - 24)))
	// Open upward when there isn't room below the Voice row.
	y := trigger.y + trigger.h + 4
	if y + h > dlg.y + dlg.h - 12 {
		y = trigger.y - h - 4
	}
	y = clamp(y, dlg.y + 12, dlg.y + dlg.h - h - 12)
	return Rect{trigger.x, y, trigger.w, h}
}

notify_voice_menu_hit_item :: proc(rel_y: f32) -> int {
	if rel_y < 0 do return -1
	div_y := NOTIFY_PICK_ROW_H
	if rel_y >= div_y && rel_y < div_y + NOTIFY_PICK_DIV_H do return -1
	adj := rel_y >= div_y + NOTIFY_PICK_DIV_H ? (rel_y - NOTIFY_PICK_DIV_H) : rel_y
	i := int(adj / NOTIFY_PICK_ROW_H)
	if i < 0 || i > POCKET_VOICE_COUNT do return -1
	return i
}

notify_speak_mode_label :: proc(loc: Locale, mode: Voice_Speak_Mode) -> string {
	switch mode {
	case .Per_Chat:  return notify_str(loc, .Speak_Per_Chat)
	case .All_Chats: return notify_str(loc, .Speak_All_Chats)
	case .Off:       return notify_str(loc, .Speak_Off)
	}
	return notify_str(loc, .Speak_Per_Chat)
}

notify_speak_menu_rect :: proc(trigger: Rect, dlg: Rect) -> Rect {
	h := f32(3) * NOTIFY_PICK_ROW_H + NOTIFY_PICK_PAD * 2
	y := trigger.y + trigger.h + 4
	if y + h > dlg.y + dlg.h - 12 {
		y = trigger.y - h - 4
	}
	y = clamp(y, dlg.y + 12, dlg.y + dlg.h - h - 12)
	return Rect{trigger.x, y, trigger.w, h}
}

notify_settings_draw :: proc(app: ^App_State, dl: ^Draw_List, pane: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (anim: bool) {
	v := &g_notify_settings
	loc := app.locale
	if v.last_draw._nsec == 0 || time.duration_seconds(time.tick_since(v.last_draw)) > 0.5 {
		diri_os_notify_refresh_status() // a change in System Settings shows up when the page opens
		v.menu_open = -1
		v.menu_scroll = 0
		v.speak_menu_open = false
		v.voice_menu_open = false
	}
	v.last_draw = time.tick_now()
	v.auth = alert_bridge(&g_alerts).auth()
	menu := v.menu_open >= 0
	any_menu := menu || v.time_menu != 0 || v.speak_menu_open || v.voice_menu_open
	vp := settings_general_vp(pane)
	hit_live := live && !any_menu && rect_contains(vp, mx, my)

	px := pane.x + 28
	pw := max(100.0, pane.w - 56)
	ctrl_x := px + pw - NOTIFY_PICK_W
	y := pane.y + 76
	sa := &app.settings_scroll
	old_clip := dl.clip
	when HAS_SOUNDS {
		_ = clip_push(dl, vp)
		y -= scroll_shown(sa)
	}

	row_title :: proc(dl: ^Draw_List, s: string, px, y, max_w: f32, col: Color) {
		draw_text_ellipsized(dl, s, px, Rect{px, y + 7, max_w, 20}, max_w, 13.5, col, .Regular)
	}
	hairline :: proc(dl: ^Draw_List, px, y, pw: f32, th: ^Theme) {
		draw_rect(dl, Rect{px, y + 47, pw, 1}, th.border)
	}
	switch_r :: proc(px, pw, y: f32) -> Rect {
		return Rect{px + pw - skin_switch_w(), y + 7, skin_switch_w(), 20}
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
	q := app.notify.quiet
	v.quiet_r = switch_r(px, pw, y)
	draw_settings_switch(dl, v.quiet_r, q.enabled, hit_live && rect_contains(v.quiet_r, mx, my), th)
	label := notify_str(loc, .Quiet_Hours)
	right := v.quiet_r.x - 16
	wrap := q.enabled && right - px < measure_text(label, 13.5, .Regular) + 212
	row_title(dl, label, px, y, right - px, th.text)
	if q.enabled {
		if wrap {
			y += 40
			right = px + pw
		}
		for minute, i in ([2]int{q.start, q.end}) {
			r := Rect{right - 200 + f32(i) * 112, y, 88, 34}
			v.time_r[i] = r
			draw_ff_select_trigger(dl, r, ff_time_text(minute), v.time_menu == i + 1, hit_live && rect_contains(r, mx, my), false, th)
		}
		draw_text_center(dl, "–", Rect{right - 112, y, 24, 34}, 13, th.text_secondary)
	}
	y += SETTINGS_ROW_PITCH

	// Draw the list last, above the sound controls on macOS.
	defer if v.time_menu != 0 {
		r := v.time_r[v.time_menu - 1]
		l := &v.time_list
		h := min(FF_LIST_MAX_H, vp.h - 24)
		v.time_menu_r = Rect{r.x, clamp(r.y + r.h + 4, vp.y + 12, vp.y + vp.h - h - 12), r.w, h}
		if live && (mx != v.time_mx || my != v.time_my) {
			v.time_mx, v.time_my = mx, my
			if i := ff_list_at(l, v.time_menu_r, mx, my); i >= 0 do l.at = i
		}
		ff_popup_surface(dl, v.time_menu_r, r, 1, th)
		anim |= ff_list_draw(dl, l, v.time_menu_r, proc(i: int) -> string {return ff_time_text(i * 15)}, th, dt, true)
	}
	when !HAS_SOUNDS do return
	draw_rect(dl, Rect{px, y - 13, pw, 1}, th.border)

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
			lvl := notify_preview_level(v, k)
			hov := hit_live && rect_contains(bt, mx, my)
			if v.play_t[k] > 0 {
				// Audio-reactive hairline ring driven by the real synthesized RMS envelope.
				if lvl > 0.04 {
					pad := 1.0 + lvl * 3.8
					ring_r := Rect{bt.x - pad, bt.y - pad, bt.w + pad * 2, bt.h + pad * 2}
					ring_col := Color{th.text[0], th.text[1], th.text[2], lvl * 0.34}
					draw_rect(dl, ring_r, Color{0, 0, 0, 0}, ring_r.h * 0.5, ring_col, 1.0)
				}
				fill := th.active_fill
				fill[3] *= 0.65 + 0.35 * lvl
				draw_rect(dl, bt, fill, bt.h * 0.5)
			} else if hov {
				draw_rect(dl, bt, th.hover_fill, bt.h * 0.5)
			}
			icon_sz := f32(13.5) + lvl * 1.2
			draw_ui_icon(dl, .Volume_Max, bt.x + bt.w * 0.5, bt.y + bt.h * 0.5, icon_sz, hov || v.play_t[k] > 0 ? th.text : th.text_muted)
			tip(bt, notify_str(loc, .Play), "", 60 + k, !hit_live)
		}
		y += 46
	}
	draw_rect(dl, Rect{px, y - 4, pw, 1}, th.border)
	y += 10

	// Read replies aloud (Per chat / All chats / Off) + Voice selector.
	sr := Rect{ctrl_x, y, NOTIFY_PICK_W, 34}
	v.speak_r = sr
	speak_lbl := tr(loc, .Auto_Speak_Label)
	row_title(dl, speak_lbl, px, y, ctrl_x - px - 16, th.text)
	tip(Rect{px, y + 4, measure_text(speak_lbl, 13.5, .Regular) + 6, 26}, notify_str(loc, .Speak_Tip), "", 65, !hit_live)
	draw_ff_select_trigger(dl, sr, notify_speak_mode_label(loc, app.voice.speak_mode), v.speak_menu_open, hit_live && rect_contains(sr, mx, my), false, th)
	g_settings_preview.voice_r = {} // preview lives beside the Voice picker below

	v.voice_pick_r = {}
	v.voice_play_r = {}
	v.voice_retry_r = {}
	when HAS_VOICE {
		y += 46
		row_title(dl, notify_str(loc, .Voice), px, y, ctrl_x - px - 48, th.text)
		vpr := Rect{ctrl_x, y, NOTIFY_PICK_W, 34}
		v.voice_pick_r = vpr
		cur_vid := voice_tts_voice_id(&app.voice)
		cur_lbl := pocket_voice_label(cur_vid)
		if len(cur_lbl) == 0 do cur_lbl = notify_str(loc, .Voice_System)
		draw_ff_select_trigger(dl, vpr, cur_lbl, v.voice_menu_open, hit_live && rect_contains(vpr, mx, my), false, th)

		// Single voice preview button right beside the picker (matches Sounds rows above).
		bt := Rect{ctrl_x - 38, y + 4, 26, 26}
		v.voice_play_r = bt
		if v.voice_preview_t > 0 {
			v.voice_preview_t = max(0, v.voice_preview_t - dt)
			anim = true
		}
		speaking := v.voice_preview_t > 0 || voice_is_speaking_now()
		if speaking do anim = true
		vhov := hit_live && rect_contains(bt, mx, my)
		if speaking {
			draw_rect(dl, bt, th.active_fill, bt.h * 0.5)
		} else if vhov {
			draw_rect(dl, bt, th.hover_fill, bt.h * 0.5)
		}
		draw_ui_icon(dl, .Volume_Max, bt.x + bt.w * 0.5, bt.y + bt.h * 0.5, 13.5, speaking || vhov ? th.text : th.text_muted)
		tip(bt, tr(loc, .Snd_Preview_Voice), "", 64, !hit_live)

		// Quiet inline status only while downloading a natural voice or on error.
		if pocket_voice_is_id(cur_vid) {
			pst := pocket_tts_state()
			if pst == .Installing {
				y += 42
				draw_matrix_loader(dl, px + 7, y + 10, app.elapsed_sec, th.text_muted, 1.5, 1.1)
				draw_text_ellipsized(dl, notify_str(loc, .Voice_Downloading), px + 20, Rect{px + 20, y, pw - 20, 20}, pw - 20, 12.5, th.text_secondary, .Regular)
				anim = true
			} else if pst == .Error {
				y += 42
				ebuf: [128]u8
				emsg := pocket_tts_error(ebuf[:])
				if len(emsg) == 0 do emsg = "Couldn't download voice."
				rlbl := notify_str(loc, .Voice_Retry)
				bw := measure_text(rlbl, 12.5, .Regular) + 28
				v.voice_retry_r = Rect{px + pw - bw, y - 4, bw, 28}
				draw_ff_button(dl, v.voice_retry_r, rlbl, .Outline, th, .Compact, hit_live && rect_contains(v.voice_retry_r, mx, my), false, false)
				tw := pw - bw - 16
				draw_text_ellipsized(dl, emsg, px, Rect{px, y, tw, 20}, tw, 12.5, th.text_secondary, .Regular)
			}
		}
	}

	dl.clip = old_clip
	sa.content_h = y + 50 - vp.y + scroll_shown(sa)
	if over := max(0, sa.content_h - vp.h); sa.offset > over {
		sa.offset = over
		anim = true
	}
	anim |= draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt)

	// Read-aloud scope menu, over everything else on the page.
	if v.speak_menu_open {
		v.speak_menu_r = notify_speak_menu_rect(v.speak_r, vp)
		draw_surface(dl, v.speak_menu_r, 4, 14.0, th, 2)
		inner := Rect{v.speak_menu_r.x + 2, v.speak_menu_r.y + NOTIFY_PICK_PAD, v.speak_menu_r.w - 4, v.speak_menu_r.h - NOTIFY_PICK_PAD * 2}
		in_inner := live && rect_contains(inner, mx, my)
		base_y := v.speak_menu_r.y + NOTIFY_PICK_PAD
		modes := [3]Voice_Speak_Mode{.Per_Chat, .All_Chats, .Off}
		for m, i in modes {
			ir := Rect{v.speak_menu_r.x + 6, base_y + f32(i) * NOTIFY_PICK_ROW_H, v.speak_menu_r.w - 14, NOTIFY_PICK_ROW_H - 2}
			hov := in_inner && rect_contains(ir, mx, my)
			if hov do draw_rect(dl, ir, th.hover_fill, ir.h * 0.5)
			sel := app.voice.speak_mode == m
			draw_text_ellipsized(dl, notify_speak_mode_label(loc, m), ir.x + 12, ir, max(0, ir.w - 34), 13.0, sel || hov ? th.text : th.text_secondary, .Regular)
			if sel do draw_text_right(dl, "✓", ir, 12, 12.0, th.text_secondary, .Regular)
		}
	}

	// Voice picker menu, over everything else on the page.
	if v.voice_menu_open {
		v.voice_menu_r = notify_voice_menu_rect(v.voice_pick_r, vp)
		draw_surface(dl, v.voice_menu_r, 4, 14.0, th, 2)
		inner := Rect{v.voice_menu_r.x + 2, v.voice_menu_r.y + NOTIFY_PICK_PAD, v.voice_menu_r.w - 4, v.voice_menu_r.h - NOTIFY_PICK_PAD * 2}
		old_clip := clip_push(dl, inner)
		defer dl.clip = old_clip

		in_inner := live && rect_contains(inner, mx, my)
		base_y := v.voice_menu_r.y + NOTIFY_PICK_PAD
		sel_idx := pocket_voice_index(voice_tts_voice_id(&app.voice))
		for i in 0 ..= POCKET_VOICE_COUNT {
			iy := base_y + notify_voice_menu_item_y(i)
			ir := Rect{v.voice_menu_r.x + 6, iy, v.voice_menu_r.w - 14, NOTIFY_PICK_ROW_H - 2}
			hov := in_inner && rect_contains(ir, mx, my)
			if hov do draw_rect(dl, ir, th.hover_fill, ir.h * 0.5)
			sel := sel_idx == i
			lbl := i == 0 ? notify_str(loc, .Voice_System) : POCKET_VOICES[i - 1].label
			draw_text_ellipsized(dl, lbl, ir.x + 12, ir, max(0, ir.w - 34), 13.0, sel || hov ? th.text : th.text_secondary, .Regular)
			if sel do draw_text_right(dl, "✓", ir, 12, 12.0, th.text_secondary, .Regular)
		}
		div_y := base_y + NOTIFY_PICK_ROW_H + 4
		draw_rect(dl, Rect{v.voice_menu_r.x + 12, div_y, v.voice_menu_r.w - 24, 1}, th.border)
	}

	// Sound picker, over everything else on the page.
	if menu {
		k := v.menu_open
		v.menu_r = notify_menu_rect(v.pick_r[k], vp)
		max_s := notify_menu_max_scroll(v.menu_r)
		v.menu_scroll = clamp(v.menu_scroll, 0, max_s)
		draw_surface(dl, v.menu_r, 4, 14.0, th, 2)

		inner := Rect{v.menu_r.x + 2, v.menu_r.y + NOTIFY_PICK_PAD, v.menu_r.w - 4, v.menu_r.h - NOTIFY_PICK_PAD * 2}
		old_clip := clip_push(dl, inner)
		defer dl.clip = old_clip

		in_inner := live && rect_contains(inner, mx, my)
		v.menu_hov = -1
		base_y := v.menu_r.y + NOTIFY_PICK_PAD - v.menu_scroll
		for i in 0 ..= len(NOTIFY_SOUND_NAMES) {
			iy := base_y + notify_menu_item_y(i)
			ir := Rect{v.menu_r.x + 6, iy, v.menu_r.w - 14, NOTIFY_PICK_ROW_H - 2}
			if ir.y + ir.h >= inner.y && ir.y <= inner.y + inner.h {
				hov := in_inner && rect_contains(ir, mx, my)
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

		// Hairline divider between Diri synthesized voices and macOS system sounds.
		div_y := base_y + f32(NOTIFY_SYNTH_COUNT + 1) * NOTIFY_PICK_ROW_H + 4
		if div_y >= inner.y && div_y <= inner.y + inner.h {
			draw_rect(dl, Rect{v.menu_r.x + 12, div_y, v.menu_r.w - 24, 1}, th.border)
		}

		// Subtle scroll thumb when the list overflows the menu height.
		if max_s > 0.5 {
			content_h := notify_menu_content_h()
			thumb_h := max(f32(24), inner.h * (inner.h / content_h))
			thumb_y := inner.y + (v.menu_scroll / max_s) * (inner.h - thumb_h)
			thumb_col := Color{th.text_muted[0], th.text_muted[1], th.text_muted[2], 0.35}
			draw_rect(dl, Rect{v.menu_r.x + v.menu_r.w - 6, thumb_y, 3, thumb_h}, thumb_col, 1.5)
		}
	}
	return
}

@(private = "file")
notify_slot_kind :: proc(k: int) -> Alert_Kind {
	switch k {
	case 0: return .Finished
	case 1: return .Failed
	case 2: return .Needs_Input
	}
	return .Finished
}

notify_settings_play :: proc(app: ^App_State, k: int) {
	if k < 0 || k >= NOTIFY_EVENT_COUNT do return
	choice := app.notify.sounds[k]
	name := notify_sound_name(choice)
	if len(name) == 0 do return
	v := &g_notify_settings
	kind := notify_slot_kind(k)
	br := alert_bridge(&g_alerts)

	if voice, is_synth := notify_sound_voice(choice); is_synth {
		v.preview_seq += 1
		seed := v.preview_seq * 2654435761 ~ u32(k + 1) * 1013904223
		if seed == 0 do seed = 1
		walk := 0
		if kind == .Finished {
			walk = v.preview_walk
			v.preview_walk = (v.preview_walk + 1) % 4
		}
		pcm, dur := notify_synth_render({
			voice     = voice,
			kind      = kind,
			run_secs  = 45,
			walk_step = walk,
			seed      = seed,
		}, context.temp_allocator)
		notify_synth_envelope(pcm, v.play_env[k][:])
		v.play_dur[k] = max(dur, 0.35)
		v.play_t[k] = v.play_dur[k]

		// Play the exact synthesized buffer directly on the OS bridge; route through fake bridges in tests.
		if br.play_cue == notify_os_play_cue {
			if len(pcm) >= 2 {
				_ = diri_os_alert_pcm_play(raw_data(pcm), i32(len(pcm) / 2), NOTIFY_SYNTH_RATE, 1.0)
			}
		} else {
			notify_bridge_play_cue(br, {
				name      = name,
				kind      = kind,
				run_secs  = 45,
				walk_step = walk,
				seed      = seed,
			})
		}
		return
	}

	// macOS system sound: smooth fallback decay curve for the preview ring.
	notify_bridge_play_cue(br, {name = name, kind = kind})
	for i in 0 ..< NOTIFY_ENV_BINS {
		t := f32(i) / f32(NOTIFY_ENV_BINS - 1)
		v.play_env[k][i] = math.exp(-t * 3.8)
	}
	v.play_dur[k] = NOTIFY_PREVIEW_SECS
	v.play_t[k] = NOTIFY_PREVIEW_SECS
}

// Scrolls an open picker; returns true when consumed.
notify_settings_scroll :: proc(app: ^App_State, x, y, dy: f32) -> bool {
	if app.settings_tab != .Notifications do return false
	v := &g_notify_settings
	if v.time_menu != 0 {
		l := &v.time_list
		if rect_contains(v.time_menu_r, x, y) {
			l.scroll = clamp(l.scroll - dy, 0, ff_list_max_scroll(l, v.time_menu_r.h))
			l.at = ff_list_at(l, v.time_menu_r, x, y)
		}
		return true
	}
	if v.speak_menu_open || v.voice_menu_open do return true
	if v.menu_open < 0 do return false
	if rect_contains(v.menu_r, x, y) {
		v.menu_scroll = clamp(v.menu_scroll - dy, 0, notify_menu_max_scroll(v.menu_r))
	}
	return true
}

notify_time_pick :: proc(app: ^App_State, i: int) {
	v := &g_notify_settings
	if i >= 0 {
		if v.time_menu == 1 do app.notify.quiet.start = i * 15
		else do app.notify.quiet.end = i * 15
		alert_quiet_changed(&g_alerts, notify_quiet_now(app.notify.quiet))
		persist_prefs_to_daemon(app)
	}
	v.time_menu = 0
}

notify_settings_key :: proc(app: ^App_State, key: Key_Code) -> bool {
	v := &g_notify_settings
	if v.time_menu == 0 do return key == .Escape && notify_settings_escape(app)
	if key == .Escape do v.time_menu = 0
	else if key == .Enter || key == .Space do notify_time_pick(app, v.time_list.at)
	else do return ff_list_key(&v.time_list, key, v.time_menu_r.h)
	return true
}

notify_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	v := &g_notify_settings
	if v.time_menu != 0 {
		notify_time_pick(app, ff_list_at(&v.time_list, v.time_menu_r, x, y))
		return true
	}
	if v.speak_menu_open {
		if rect_contains(v.speak_menu_r, x, y) {
			rel_y := y - (v.speak_menu_r.y + NOTIFY_PICK_PAD)
			idx := int(rel_y / NOTIFY_PICK_ROW_H)
			modes := [3]Voice_Speak_Mode{.Per_Chat, .All_Chats, .Off}
			if rel_y >= 0 && idx >= 0 && idx < len(modes) {
				cvoice_set_speak_mode(app, modes[idx])
				v.speak_menu_open = false
			}
		} else {
			v.speak_menu_open = false
		}
		return true
	}
	if v.voice_menu_open {
		if rect_contains(v.voice_menu_r, x, y) {
			rel_y := y - (v.voice_menu_r.y + NOTIFY_PICK_PAD)
			if i := notify_voice_menu_hit_item(rel_y); i >= 0 {
				vid := pocket_voice_id_at(i, context.temp_allocator)
				voice_set_voice_id(&app.voice, vid)
				v.voice_menu_open = false
				persist_prefs_to_daemon(app)
				sample := tr(app.locale, .Snd_Sample)
				if slug, is_pocket := pocket_voice_slug(vid); is_pocket {
					if pocket_tts_state() == .Ready {
						voice_speak(&app.voice, sample)
						v.voice_preview_t = 0.4
					} else {
						pocket_tts_ensure_installed(slug, sample)
					}
				} else {
					voice_speak(&app.voice, sample)
					v.voice_preview_t = 0.4
				}
			}
		} else {
			v.voice_menu_open = false
		}
		return true
	}
	if v.menu_open >= 0 {
		k := v.menu_open
		if rect_contains(v.menu_r, x, y) {
			rel_y := y - (v.menu_r.y + NOTIFY_PICK_PAD) + v.menu_scroll
			if i := notify_menu_hit_item(rel_y); i >= 0 {
				app.notify.sounds[k] = u8(i)
				v.menu_open = -1
				v.menu_scroll = 0
				notify_settings_play(app, k)
				persist_prefs_to_daemon(app)
			}
		} else {
			v.menu_open = -1
			v.menu_scroll = 0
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
	q := &app.notify.quiet
	if rect_contains(v.quiet_r, x, y) {
		q.enabled = !q.enabled
		alert_quiet_changed(&g_alerts, notify_quiet_now(q^))
		persist_prefs_to_daemon(app)
		return true
	}
	if q.enabled {
		for r, i in v.time_r {
			if !rect_contains(r, x, y) do continue
			v.time_menu = i + 1
			v.time_mx, v.time_my = x, y
			ff_list_open(&v.time_list, 96, (i == 0 ? q.start : q.end) / 15)
			return true
		}
	}
	if v.perm_btn.w > 0 && rect_contains(v.perm_btn, x, y) {
		if v.auth == .Denied do diri_os_open_notification_settings()
		else do alert_bridge(&g_alerts).request_auth()
		return true
	}
	if rect_contains(v.speak_r, x, y) {
		v.speak_menu_open = true
		return true
	}
	if v.voice_play_r.w > 0 && rect_contains(v.voice_play_r, x, y) {
		if v.voice_preview_t > 0 || voice_is_speaking_now() {
			voice_stop_all(&app.voice)
			v.voice_preview_t = 0
		} else {
			vid := voice_tts_voice_id(&app.voice)
			sample := tr(app.locale, .Snd_Sample)
			if slug, is_pocket := pocket_voice_slug(vid); is_pocket && pocket_tts_state() != .Ready {
				pocket_tts_ensure_installed(slug, sample)
			} else {
				voice_speak(&app.voice, sample)
				v.voice_preview_t = 0.4
			}
		}
		return true
	}
	if v.voice_pick_r.w > 0 && rect_contains(v.voice_pick_r, x, y) {
		v.voice_menu_open = true
		return true
	}
	if v.voice_retry_r.w > 0 && rect_contains(v.voice_retry_r, x, y) {
		if slug, is_pocket := pocket_voice_slug(voice_tts_voice_id(&app.voice)); is_pocket {
			pocket_tts_ensure_installed(slug, tr(app.locale, .Snd_Sample))
		}
		return true
	}
	for k in 0 ..< NOTIFY_EVENT_COUNT {
		if v.play_r[k].w > 0 && rect_contains(v.play_r[k], x, y) {
			notify_settings_play(app, k)
			return true
		}
		if rect_contains(v.pick_r[k], x, y) {
			v.menu_open = k
			// Scroll the picker so the currently selected choice is visible.
			sel := int(app.notify.sounds[k])
			sel_y := notify_menu_item_y(sel)
			v.menu_scroll = max(f32(0), sel_y - NOTIFY_PICK_ROW_H * 4)
			return true
		}
	}
	return false
}

// Esc closes an open picker before it closes Settings.
notify_settings_escape :: proc(app: ^App_State) -> bool {
	if app.settings_tab != .Notifications do return false
	if g_notify_settings.speak_menu_open {
		g_notify_settings.speak_menu_open = false
		return true
	}
	if g_notify_settings.voice_menu_open {
		g_notify_settings.voice_menu_open = false
		return true
	}
	if g_notify_settings.menu_open < 0 do return false
	g_notify_settings.menu_open = -1
	g_notify_settings.menu_scroll = 0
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
	testing.expect_value(t, r.h, NOTIFY_PICK_MAX_H)
	testing.expect(t, notify_menu_max_scroll(r) > 0, "menu scrolls to reach macOS system sounds")
	// Divider gap returns -1; items before and after map cleanly.
	testing.expect_value(t, notify_menu_hit_item(4), 0) // None
	testing.expect_value(t, notify_menu_hit_item(NOTIFY_PICK_ROW_H + 4), 1) // Diri Glass
	div_y := f32(NOTIFY_SYNTH_COUNT + 1) * NOTIFY_PICK_ROW_H
	testing.expect_value(t, notify_menu_hit_item(div_y + 2), -1) // divider
	testing.expect_value(t, notify_menu_hit_item(div_y + NOTIFY_PICK_DIV_H + 4), NOTIFY_SYNTH_COUNT + 1) // Basso
}

@(test)
test_notify_picker_and_preview_interaction :: proc(t: ^testing.T) {
	when !HAS_SOUNDS do return
	saved := g_notify_settings
	defer g_notify_settings = saved
	defer free_all(context.temp_allocator)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	app := new(App_State)
	defer free(app)
	app.dark_mode = true
	app.alerts_on = true
	app.notify.sounds = NOTIFY_DEFAULT_SOUNDS
	app.settings_tab = .Notifications
	th := theme_dark()

	cap_q: i32
	quads := diri_os_headless_quad_buf(&cap_q)
	w, h := f32(960), f32(656)
	dlg := Rect{0, 0, w, h}
	pane := Rect{210, 0, w - 210, h}
	bg := th.surfaces[1]
	bg[3] = 1

	draw_one :: proc(app: ^App_State, quads: [^]Quad, cap_q: i32, pane, dlg: Rect, th: ^Theme, mx, my, dt: f32) -> (qc: i32, anim: bool) {
		dl := Draw_List{quads = quads, cap = cap_q}
		draw_rect(&dl, dlg, th.surfaces[1], 14)
		anim = notify_settings_draw(app, &dl, pane, th, mx, my, true, dt)
		return dl.count, anim
	}

	g_notify_settings = Notify_Settings_View{menu_open = -1}
	_, _ = draw_one(app, quads, cap_q, pane, dlg, &th, 0, 0, 1.0 / 60)

	// Click Finished preview button: populates real RMS envelope and animates.
	pb := g_notify_settings.play_r[0]
	testing.expect(t, pb.w > 0, "play button laid out")
	testing.expect(t, notify_settings_click(app, pb.x + pb.w * 0.5, pb.y + pb.h * 0.5))
	testing.expect(t, g_notify_settings.play_t[0] > 0.3, "preview timer armed from synth duration")
	_, anim := draw_one(app, quads, cap_q, pane, dlg, &th, pb.x + 2, pb.y + 2, 0.08)
	testing.expect(t, anim, "preview animates while playing")
	testing.expect(t, notify_preview_level(&g_notify_settings, 0) > 0.05, "live RMS envelope drives ring")

	// Open the Needs you sound picker, scroll slightly, verify menu geometry and Esc close.
	pk := g_notify_settings.pick_r[2]
	testing.expect(t, notify_settings_click(app, pk.x + 20, pk.y + 10))
	testing.expect_value(t, g_notify_settings.menu_open, 2)
	qc, _ := draw_one(app, quads, cap_q, pane, dlg, &th, pk.x + 20, g_notify_settings.menu_r.y + 42, 0.016)
	testing.expect(t, notify_settings_scroll(app, g_notify_settings.menu_r.x + 20, g_notify_settings.menu_r.y + 20, -60))
	testing.expect(t, g_notify_settings.menu_scroll > 0, "wheel scrolls the sound picker")
	// Reset scroll to top so the snapshot shows Diri voices + divider + top macOS sounds.
	g_notify_settings.menu_scroll = 0
	qc, _ = draw_one(app, quads, cap_q, pane, dlg, &th, pk.x + 20, g_notify_settings.menu_r.y + 42, 0.016)
	if png, has_png := os_lookup_env_t("DIRI_SETTINGS_PNG"); has_png {
		_ = diri_os_headless_render_png(fmt_cstr_t(png, "/notify-picker-dark.png"), qc, w, h, &bg[0])
		th_l := theme_light()
		bg_l := th_l.surfaces[1]
		bg_l[3] = 1
		app.dark_mode = false
		qc_l, _ := draw_one(app, quads, cap_q, pane, dlg, &th_l, pk.x + 20, g_notify_settings.menu_r.y + 42, 0.0)
		_ = diri_os_headless_render_png(fmt_cstr_t(png, "/notify-picker-light.png"), qc_l, w, h, &bg_l[0])
	}
	testing.expect(t, notify_settings_escape(app), "Esc closes the picker")
	testing.expect_value(t, g_notify_settings.menu_open, -1)

	// Voice picker geometry, upward opening inside dialog, and screenshot capture.
	when HAS_VOICE {
		vp := g_notify_settings.voice_pick_r
		testing.expect(t, vp.w > 0, "voice picker laid out")
		testing.expect(t, notify_settings_click(app, vp.x + 20, vp.y + 10))
		testing.expect(t, g_notify_settings.voice_menu_open, "voice menu opens on click")
		app.dark_mode = true
		qc_v, _ := draw_one(app, quads, cap_q, pane, dlg, &th, vp.x + 20, g_notify_settings.voice_menu_r.y + NOTIFY_PICK_PAD + NOTIFY_PICK_ROW_H + NOTIFY_PICK_DIV_H + 8, 0.016)
		testing.expect(t, g_notify_settings.voice_menu_r.y >= dlg.y + 12, "voice menu stays below dialog top")
		testing.expect(t, g_notify_settings.voice_menu_r.y + g_notify_settings.voice_menu_r.h <= dlg.y + dlg.h - 12, "voice menu stays above dialog bottom")
		testing.expect_value(t, notify_voice_menu_hit_item(4), 0) // System
		testing.expect_value(t, notify_voice_menu_hit_item(NOTIFY_PICK_ROW_H + 3), -1) // divider
		testing.expect_value(t, notify_voice_menu_hit_item(NOTIFY_PICK_ROW_H + NOTIFY_PICK_DIV_H + 4), 1) // Alba
		if png, has_png := os_lookup_env_t("DIRI_SETTINGS_PNG"); has_png {
			_ = diri_os_headless_render_png(fmt_cstr_t(png, "/02-voice-picker-dark.png"), qc_v, w, h, &bg[0])
			th_l := theme_light()
			bg_l := th_l.surfaces[1]
			bg_l[3] = 1
			app.dark_mode = false
			qc_vl, _ := draw_one(app, quads, cap_q, pane, dlg, &th_l, vp.x + 20, g_notify_settings.voice_menu_r.y + NOTIFY_PICK_PAD + NOTIFY_PICK_ROW_H + NOTIFY_PICK_DIV_H + 8, 0.0)
			_ = diri_os_headless_render_png(fmt_cstr_t(png, "/03-voice-picker-light.png"), qc_vl, w, h, &bg_l[0])

			// Closed state with Per chat + Alba, Read replies aloud menu open (dark + light).
			saved_voice := app.voice
			saved_pst := g_pocket.install_state
			saved_chk := g_pocket.checked_disk
			g_notify_settings.voice_menu_open = false
			app.dark_mode = true
			app.voice.speak_mode = .Per_Chat
			voice_set_voice_id(&app.voice, "pocket:alba")
			g_pocket.checked_disk = true
			g_pocket.install_state = .Ready
			qc_c, _ := draw_one(app, quads, cap_q, pane, dlg, &th, 0, 0, 0.0)
			_ = diri_os_headless_render_png(fmt_cstr_t(png, "/01-settings-per-chat.png"), qc_c, w, h, &bg[0])

			// Open the Read replies aloud mode picker (Per chat / All chats / Off) in dark & light.
			g_notify_settings.speak_menu_open = true
			sr := g_notify_settings.speak_r
			qc_sd, _ := draw_one(app, quads, cap_q, pane, dlg, &th, sr.x + 20, sr.y + sr.h + 4 + NOTIFY_PICK_PAD + NOTIFY_PICK_ROW_H + 8, 0.0)
			_ = diri_os_headless_render_png(fmt_cstr_t(png, "/02-speak-mode-dark.png"), qc_sd, w, h, &bg[0])
			app.dark_mode = false
			qc_sl, _ := draw_one(app, quads, cap_q, pane, dlg, &th_l, sr.x + 20, sr.y + sr.h + 4 + NOTIFY_PICK_PAD + NOTIFY_PICK_ROW_H + 8, 0.0)
			_ = diri_os_headless_render_png(fmt_cstr_t(png, "/03-speak-mode-light.png"), qc_sl, w, h, &bg_l[0])
			g_notify_settings.speak_menu_open = false

			app.voice = saved_voice
			g_pocket.install_state = saved_pst
			g_pocket.checked_disk = saved_chk
			g_notify_settings.voice_menu_open = true
		}
		testing.expect(t, notify_settings_escape(app), "Esc closes voice picker")
		testing.expect(t, !g_notify_settings.voice_menu_open)

		// Click Read replies aloud picker -> opens 3-way menu, selecting All chats updates speak_mode.
		sr_click := g_notify_settings.speak_r
		testing.expect(t, notify_settings_click(app, sr_click.x + 20, sr_click.y + 10))
		testing.expect(t, g_notify_settings.speak_menu_open, "speak mode menu opens")
		_, _ = draw_one(app, quads, cap_q, pane, dlg, &th, sr_click.x + 20, sr_click.y + 10, 0.0)
		testing.expect(t, notify_settings_click(app, g_notify_settings.speak_menu_r.x + 20, g_notify_settings.speak_menu_r.y + NOTIFY_PICK_PAD + NOTIFY_PICK_ROW_H + 8))
		testing.expect(t, !g_notify_settings.speak_menu_open, "menu closes on pick")
		testing.expect_value(t, app.voice.speak_mode, Voice_Speak_Mode.All_Chats)
	}
}

@(test)
test_tts_voice_prefs_json_roundtrip :: proc(t: ^testing.T) {
	st := Store_State{}
	store_state_init(&st)
	defer store_state_destroy(&st)
	st.prefs.tts_voice = strings.clone("pocket:alba")
	st.prefs.speak_mode = strings.clone("per_chat")

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	store_state_write_json(&sb, &st)

	st2 := Store_State{}
	store_state_init(&st2)
	defer store_state_destroy(&st2)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &st2), "state JSON parses")
	testing.expect_value(t, st2.prefs.tts_voice, "pocket:alba")
	testing.expect_value(t, st2.prefs.speak_mode, "per_chat")
}

@(private = "file")
os_lookup_env_t :: proc(key: string) -> (string, bool) {
	v, ok := os.lookup_env(key, context.temp_allocator)
	return v, ok
}

@(private = "file")
fmt_cstr_t :: proc(a, b: string) -> cstring {
	s := strings.concatenate({a, b}, context.temp_allocator)
	return strings.clone_to_cstring(s, context.temp_allocator)
}
