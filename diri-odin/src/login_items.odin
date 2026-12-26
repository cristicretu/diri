package diri

// Settings > General > "Open at login", and the set-up of the wake helper from a schedule that
// needs it. Both are SMAppService items: macOS owns the state, the person can change it in System
// Settings, so Diri keeps no copy and always shows what macOS says. Every call can take seconds
// and runs off the main thread (integration_bridge.m).
//
// The helper is Diri 1.0's (`com.dirijor.diri.wake`, root, socket-activated, only schedules wakes).
// The com.dirijor.diri build carries it, and someone who approved it in 1.0 has nothing to do:
// the item is keyed by bundle id and team. Builds without the helper never offer it.

import "base:runtime"
import "core:strings"
import "core:testing"
import "core:time"

WAKE_HELPER_PLIST :: "com.dirijor.diri.wake.plist"

Login_Status :: enum i8 {
	Unknown     = -2, // not asked yet
	Unavailable = -1, // not an installed app, or this build has no such item
	Off         = 0,
	On          = 1,
	Blocked     = 2, // registered, but the person must allow it in System Settings
}

Login_Kind :: enum u8 {
	App,
	Wake,
}

Login_Item :: struct {
	status:    Login_Status,
	busy:      bool,
	failed:    bool, // the last change didn't take
	checked:   time.Tick,
}

Login_Bridge :: struct { // macOS, replaceable in tests
	status:        proc(kind: Login_Kind) -> Login_Status,
	set:           proc(kind: Login_Kind, on: bool) -> (Login_Status, bool),
	open_settings: proc(),
}

Login_State :: struct {
	items:      [Login_Kind]Login_Item,
	last_draw:  time.Tick,
	wake_btn_r: Rect, // this frame's Set up / Open System Settings button of a schedule
}

g_login := Login_State{items = {.App = {status = .Unknown}, .Wake = {status = .Unknown}}}

g_login_bridge := Login_Bridge{
	status = proc(kind: Login_Kind) -> Login_Status {
		if g_welcome_headless do return .Off // renders never ask macOS
		return Login_Status(clamp(diri_os_login_item_status(login_plist(kind)), -1, 2))
	},
	set = proc(kind: Login_Kind, on: bool) -> (Login_Status, bool) {
		err: [512]u8
		st := diri_os_login_item_set(login_plist(kind), on, raw_data(err[:]), i32(len(err)))
		return Login_Status(clamp(st, -1, 2)), err[0] == 0 && st >= 0
	},
	open_settings = proc() {diri_os_login_items_open_settings()},
}

@(private = "file")
login_plist :: proc(kind: Login_Kind) -> cstring {
	return kind == .Wake ? WAKE_HELPER_PLIST : ""
}

// ── Jobs ─────────────────────────────────────────────────────────────────────

@(private = "file")
Login_Job :: struct {
	kind:   Login_Kind,
	change: bool,
	on:     bool,
	result: Login_Status,
	ok:     bool,
}

@(private = "file")
login_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^Login_Job)(p)
	if j.change {
		j.result, j.ok = g_login_bridge.set(j.kind, j.on)
	} else {
		j.result, j.ok = g_login_bridge.status(j.kind), true
	}
}

@(private = "file")
login_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	j := (^Login_Job)(p)
	login_apply(&g_login.items[j.kind], j.change, j.result, j.ok)
	// The helper waits for an administrator: take them to where that is.
	if j.kind == .Wake && j.change && j.result == .Blocked do g_login_bridge.open_settings()
	free(j)
	diri_os_request_render()
}

login_apply :: proc(it: ^Login_Item, change: bool, result: Login_Status, ok: bool) {
	it.busy = false
	it.status = result
	it.checked = time.tick_now()
	if change do it.failed = !ok
	else if result == .On || result == .Blocked do it.failed = false
}

@(private = "file")
login_start :: proc(kind: Login_Kind, change, on: bool) {
	it := &g_login.items[kind]
	if it.busy do return
	it.busy = true
	j := new(Login_Job)
	j^ = Login_Job{kind = kind, change = change, on = on}
	diri_os_dispatch_async_bg(login_work, login_done, j)
}

// What a click should do with an item in this state.
Login_Action :: enum u8 {
	None,
	Turn_On,
	Turn_Off,
	Open_Settings,
}

login_click_action :: proc(it: Login_Item) -> Login_Action {
	if it.busy do return .None
	switch it.status {
	case .Unknown, .Unavailable: return .None
	case .Off:                   return .Turn_On
	case .On:                    return .Turn_Off
	case .Blocked:               return .Open_Settings
	}
	return .None
}

// ── Open at login ────────────────────────────────────────────────────────────

login_row_title :: proc(loc: Locale) -> string {
	switch loc {
	case .EN: return "Open at login"
	case .ES: return "Abrir al iniciar sesión"
	case .ZH: return "登录时打开"
	case .JA: return "ログイン時に開く"
	case .KO: return "로그인 시 열기"
	}
	return ""
}

login_row_note :: proc(loc: Locale, it: Login_Item) -> string {
	pick :: proc(loc: Locale, en, es, zh, ja, ko: string) -> string {
		switch loc {
		case .EN: return en
		case .ES: return es
		case .ZH: return zh
		case .JA: return ja
		case .KO: return ko
		}
		return en
	}
	if it.failed do return pick(loc, "macOS didn't accept the change", "macOS no aceptó el cambio", "macOS 未接受更改", "macOS で変更が反映されませんでした", "macOS에서 변경 사항이 적용되지 않았습니다")
	#partial switch it.status {
	case .Unavailable: return pick(loc, "Needs the installed app", "Requiere la app instalada", "需要安装后的应用", "インストール済みのアプリが必要です", "설치된 앱에서만 사용할 수 있습니다")
	case .Blocked:     return pick(loc, "Turn it on in System Settings", "Actívalo en Ajustes del Sistema", "请在系统设置中开启", "システム設定でオンにしてください", "시스템 설정에서 켜 주세요")
	}
	return ""
}

login_switch_is_on :: proc() -> bool {
	return g_login.items[.App].status == .On
}

// Draws the switch and its note. The state comes from macOS; nothing is drawn until it answered.
login_row_draw :: proc(app: ^App_State, dl: ^Draw_List, sr: Rect, px: f32, th: ^Theme, hov: bool) {
	it := &g_login.items[.App]
	// Settings was just opened, or the person may be changing it in System Settings meanwhile.
	opened := g_login.last_draw == {} || time.duration_milliseconds(time.tick_since(g_login.last_draw)) > 500
	stale := it.status == .Blocked && time.duration_seconds(time.tick_since(it.checked)) > 2
	if !it.busy && (opened || it.status == .Unknown || stale) do login_start(.App, false, false)
	g_login.last_draw = time.tick_now()
	if it.status == .Unknown do return
	right := sr.x + sr.w
	if it.status != .Unavailable {
		draw_settings_switch(dl, sr, it.status == .On, hov && !it.busy, th)
		right = sr.x - 12
	}
	if note := login_row_note(app.locale, it^); len(note) > 0 {
		x := px + measure_text(login_row_title(app.locale), 13.5, .Regular) + 20
		w := min(max(0, right - x), measure_text(note, 12.5, .Regular) + 2)
		draw_text_ellipsized(dl, note, right - w, Rect{right - w, sr.y, w, sr.h}, w, 12.5, th.text_muted, .Regular)
	}
}

login_row_toggle :: proc() {
	switch login_click_action(g_login.items[.App]) {
	case .None:
	case .Turn_On:       login_start(.App, true, true)
	case .Turn_Off:      login_start(.App, true, false)
	case .Open_Settings: g_login_bridge.open_settings()
	}
}

// ── Wake helper, from a schedule with "Wake the Mac for each run" on ─────────

// The line and button next to that checkbox while the Mac can't be woken. `daemon_sees_helper` is
// the daemon's view (the helper's socket exists).
login_wake_words :: proc(it: Login_Item, daemon_sees_helper: bool, loc: Locale = .EN) -> (msg, button: string) {
	say :: proc(loc: Locale, en, es, zh, ja, ko: string) -> string {
		switch loc {
		case .EN: return en
		case .ES: return es
		case .ZH: return zh
		case .JA: return ja
		case .KO: return ko
		}
		return en
	}
	if daemon_sees_helper do return say(loc, "Couldn't set a wake time. Runs wait until the Mac wakes.", "No se pudo programar el despertar. Las ejecuciones esperan a que el Mac despierte.", "无法设置唤醒时间。任务会等到 Mac 唤醒后运行。", "スリープ解除時刻を設定できませんでした。Mac がスリープ解除されるまで実行は待機します。", "깨우기 시간을 설정하지 못했습니다. Mac이 깨어날 때까지 실행이 대기합니다."), ""
	if it.failed do return say(loc, "macOS didn't accept it. Runs wait until the Mac wakes.", "macOS no lo aceptó. Las ejecuciones esperan a que el Mac despierte.", "macOS 未接受。任务会等到 Mac 唤醒后运行。", "macOS に承認されませんでした。Mac がスリープ解除されるまで実行は待機します。", "macOS에서 수락되지 않았습니다. Mac이 깨어날 때까지 실행이 대기합니다."), say(loc, "Try again", "Reintentar", "重试", "再試行", "다시 시도")
	#partial switch it.status {
	case .Off:
		return say(loc, "Runs wait until the Mac wakes.", "Las ejecuciones esperan a que el Mac despierte.", "任务会等到 Mac 唤醒后运行。", "Mac がスリープ解除されるまで実行は待機します。", "Mac이 깨어날 때까지 실행이 대기합니다."),
			it.busy ? say(loc, "Setting up…", "Configurando…", "正在设置…", "設定中…", "설정 중…") : say(loc, "Set up", "Configurar", "设置", "設定", "설정")
	case .Blocked:
		return say(loc, "Allow diri under Login Items.", "Permite diri en Ítems de inicio.", "请在“登录项”中允许 diri。", "「ログイン項目」で diri を許可してください。", "로그인 항목에서 diri를 허용하세요."), say(loc, "Open System Settings", "Abrir Ajustes del Sistema", "打开系统设置", "システム設定を開く", "시스템 설정 열기")
	}
	return say(loc, "Diri can't wake this Mac yet. Runs wait until it wakes.", "Diri aún no puede despertar este Mac. Las ejecuciones esperan a que despierte.", "Diri 暂时无法唤醒此 Mac。任务会等到它唤醒后运行。", "Diri はまだこの Mac をスリープ解除できません。スリープ解除されるまで実行は待機します。", "Diri가 아직 이 Mac을 깨울 수 없습니다. 깨어날 때까지 실행이 대기합니다."), ""
}

// What a schedule that should wake the Mac says while it can't (sched_page.odin draws it), and the
// button that helps. Also looks again now and then at whether it was allowed.
login_wake_state :: proc(app: ^App_State, s: ^Sched_UI) -> (msg, button: string, busy: bool) {
	it := &g_login.items[.Wake]
	if !s.wake_helper && !it.busy {
		if it.status == .Unknown || (it.status == .Blocked && time.duration_seconds(time.tick_since(it.checked)) > 2) {
			login_start(.Wake, false, false)
		} else if it.status == .On && time.duration_seconds(time.tick_since(it.checked)) > 2 && daemon_client_connected(&app.client) {
			// Allowed a moment ago: the daemon looks again when a schedule is saved.
			it.checked = time.tick_now()
			if si := sched_ui_waking_index(s); si >= 0 do sched_send_simple(app, "sched_set", s.list[si].id, `,"wake_mac":true`)
		}
	}
	msg, button = login_wake_words(it^, s.wake_helper, app.locale)
	return msg, button, it.busy
}

sched_ui_waking_index :: proc(s: ^Sched_UI) -> int {
	for &v, i in s.list do if v.wake_mac && !v.paused do return i
	return -1
}

login_wake_click :: proc(mx, my: f32) -> bool {
	if g_login.wake_btn_r.w <= 0 || !rect_contains(g_login.wake_btn_r, mx, my) do return false
	it := g_login.items[.Wake]
	if it.failed && !it.busy {
		login_start(.Wake, true, true)
		return true
	}
	#partial switch login_click_action(it) {
	case .Turn_On:       login_start(.Wake, true, true)
	case .Open_Settings: g_login_bridge.open_settings()
	}
	return true
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_login_item_shows_only_what_macos_says :: proc(t: ^testing.T) {
	it := Login_Item{status = .Unknown}
	testing.expect_value(t, login_click_action(it), Login_Action.None)
	login_apply(&it, false, .Off, true)
	testing.expect_value(t, login_click_action(it), Login_Action.Turn_On)
	it.busy = true
	testing.expect_value(t, login_click_action(it), Login_Action.None)
	login_apply(&it, true, .Blocked, true) // registered, but off in System Settings
	testing.expect_value(t, login_click_action(it), Login_Action.Open_Settings)
	testing.expect(t, len(login_row_note(.EN, it)) > 0)
	login_apply(&it, true, .Off, false) // macOS refused: the switch stays off and says so
	testing.expect(t, it.failed)
	testing.expect(t, strings.contains(login_row_note(.EN, it), "macOS"))
	login_apply(&it, false, .On, true)
	testing.expect(t, !it.failed)
	testing.expect_value(t, login_click_action(it), Login_Action.Turn_Off)
}

@(test)
test_wake_helper_is_offered_only_when_missing_and_bundled :: proc(t: ^testing.T) {
	button :: proc(st: Login_Status, seen: bool) -> string {
		_, b := login_wake_words(Login_Item{status = st}, seen)
		return b
	}
	testing.expect_value(t, button(.Off, false), "Set up")
	testing.expect_value(t, button(.Blocked, false), "Open System Settings")
	testing.expect_value(t, button(.On, false), "") // approved, socket not up yet
	testing.expect_value(t, button(.Unavailable, false), "") // a build without the helper
	testing.expect_value(t, button(.Off, true), "") // 1.0's approved helper already answers
}
