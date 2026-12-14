package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

// Settings › Computer use: what macOS lets agents do, and the person's browser (state in
// cua_ask.odin). diri-cua answers for macOS: everything the app and the daemon start counts as
// Diri there, and a process that just started sees a permission the running app does not see yet.

SETTINGS_TAB_CUA :: 9

CUA_SET_PITCH :: f32(68.0)
CUA_SET_LOOK_MS :: 2000.0 // how often an open page looks again while something is off

@(private = "file")
Cstr :: enum {
	Helper,
	Ax,
	Ax_Why,
	Sr,
	Sr_Why,
	Allow,
	Allowed,
	Browser,
	Browser_Why,
	Set_Up,
	Setting_Up,
	Load,
	Your_Browser,
	Open_Again,
	Connected,
	Guided_Title,
	Guided_Why,
	Guided_Btn,
	Reflex,
	Reflex_Why,
	Install,
	Update,
	Installing,
	Ready,
}

@(private = "file")
cstr :: proc(loc: Locale, s: Cstr) -> string {
	en := [Cstr]string{
		.Helper = "Not installed",
		.Ax = "Accessibility", .Ax_Why = "Lets agents click and type in Mac apps",
		.Sr = "Screen recording", .Sr_Why = "Lets agents see Mac app windows",
		.Allow = "Allow", .Allowed = "Allowed",
		.Browser = "Your browser", .Browser_Why = "Lets agents use sites where you're signed in",
		.Set_Up = "Set up", .Setting_Up = "Setting up…",
		.Load = "Load the Diri extension in %s", .Your_Browser = "your browser",
		.Open_Again = "Open again", .Connected = "Connected",
		.Guided_Title = "Guided setup", .Guided_Why = "Choose browser access, Mac app access, or both", .Guided_Btn = "Start setup",
		.Reflex = "Reflex", .Reflex_Why = "Lets agents target icons and canvases on screen",
		.Install = "Install", .Update = "Update", .Installing = "Installing…", .Ready = "Ready",
	}
	es := [Cstr]string{
		.Helper = "No instalado",
		.Ax = "Accesibilidad", .Ax_Why = "Permite a los agentes hacer clic y escribir en las apps",
		.Sr = "Grabación de pantalla", .Sr_Why = "Permite a los agentes ver las ventanas de las apps",
		.Allow = "Permitir", .Allowed = "Permitido",
		.Browser = "Tu navegador", .Browser_Why = "Permite a los agentes usar sitios donde iniciaste sesión",
		.Set_Up = "Configurar", .Setting_Up = "Configurando…",
		.Load = "Carga la extensión de Diri en %s", .Your_Browser = "tu navegador",
		.Open_Again = "Abrir de nuevo", .Connected = "Conectado",
		.Guided_Title = "Configuración guiada", .Guided_Why = "Elige acceso al navegador, a las apps del Mac o a ambos", .Guided_Btn = "Iniciar",
		.Reflex = "Reflex", .Reflex_Why = "Permite a los agentes apuntar a iconos y lienzos en pantalla",
		.Install = "Instalar", .Update = "Actualizar", .Installing = "Instalando…", .Ready = "Listo",
	}
	zh := [Cstr]string{
		.Helper = "未安装",
		.Ax = "辅助功能", .Ax_Why = "让智能体在 Mac 应用中点击和输入",
		.Sr = "屏幕录制", .Sr_Why = "让智能体看到 Mac 应用窗口",
		.Allow = "允许", .Allowed = "已允许",
		.Browser = "你的浏览器", .Browser_Why = "让智能体使用你已登录的网站",
		.Set_Up = "设置", .Setting_Up = "正在设置…",
		.Load = "在 %s 中加载 Diri 扩展", .Your_Browser = "浏览器",
		.Open_Again = "再次打开", .Connected = "已连接",
		.Guided_Title = "向导设置", .Guided_Why = "选择允许智能体使用浏览器、Mac 应用或两者", .Guided_Btn = "开始设置",
		.Reflex = "Reflex", .Reflex_Why = "让智能体直接定位屏幕上的图标和画布",
		.Install = "安装", .Update = "更新", .Installing = "正在安装…", .Ready = "就绪",
	}
	switch loc {
	case .EN: return en[s]
	case .ES: return es[s]
	case .ZH: return zh[s]
	}
	return ""
}

Cua_Settings_View :: struct {
	ax, sr:     Permission_Grant,
	looking:    bool,
	looked_at:  time.Tick,
	last_draw:  time.Tick,
	install_r, guided_r, ax_r, sr_r, browser_r, reflex_r: Rect,
}

g_cua_set: Cua_Settings_View
g_reflex_set: Reflex_Sidecar_State
@(private = "file") g_bg_reflex_res: Reflex_Sidecar_State
@(private = "file") g_bg_reflex_probe: Reflex_Sidecar_State
@(private = "file") g_reflex_probing: bool

@(private = "file")
bg_reflex_progress_tick :: proc() {
	diri_os_request_render()
}

@(private = "file")
bg_reflex_install_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_bg_reflex_res = g_reflex_set
	_ = reflex_sidecar_install_all_blocking(&g_bg_reflex_res, bg_reflex_progress_tick)
}

@(private = "file")
bg_reflex_install_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	g_reflex_set = g_bg_reflex_res
	g_reflex_set.install_in_flight = false
	diri_os_request_render()
}

@(private = "file")
bg_reflex_probe_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	reflex_sidecar_probe_outdated(&g_bg_reflex_probe)
}

@(private = "file")
bg_reflex_probe_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	g_reflex_probing = false
	if !g_reflex_set.install_in_flight && g_reflex_set.status == .Ready {
		g_reflex_set.version_len = copy(g_reflex_set.version_buf[:], g_bg_reflex_probe.version_buf[:g_bg_reflex_probe.version_len])
		g_reflex_set.outdated = g_bg_reflex_probe.outdated
	}
	diri_os_request_render()
}

trigger_bg_reflex_install :: proc() {
	if !reflex_sidecar_supported() do return
	if g_reflex_set.install_in_flight do return
	if g_reflex_set.status == .Ready && g_reflex_set.model_installed && !g_reflex_set.outdated do return
	g_reflex_set.install_in_flight = true
	g_reflex_set.status = .Downloading
	g_reflex_set.download_progress = 0.03
	diri_os_dispatch_async_bg(bg_reflex_install_work, bg_reflex_install_done, nil)
}

// ── What macOS allows ────────────────────────────────────────────────────────

@(private = "file") g_look_ax: Permission_Grant
@(private = "file") g_look_sr: Permission_Grant

@(private = "file")
look_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_look_ax, g_look_sr = .Unknown, .Unknown
	bin, found := computer_use_discover_binary("", context.temp_allocator)
	if !found do return
	st, stdout, _, err := proc_exec(os.Process_Desc{command = {bin, "call", "check_permissions", "{}"}}, context.temp_allocator)
	if err != nil || !st.exited do return
	if ax, sr, ok := computer_use_parse_grants_json(string(stdout)); ok do g_look_ax, g_look_sr = ax, sr
}

@(private = "file")
look_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	v := &g_cua_set
	v.looking = false
	v.looked_at = time.tick_now()
	if g_look_ax != .Unknown do v.ax, v.sr = g_look_ax, g_look_sr
	diri_os_request_render()
}

// The page just opened: look. Something is still off: look again every two seconds, so
// allowing it in System Settings shows here.
@(private = "file")
look_if_due :: proc(v: ^Cua_Settings_View, opened: bool) {
	if v.looking do return
	if !opened {
		if v.ax == .Granted && v.sr == .Granted do return
		if left := CUA_SET_LOOK_MS - time.duration_milliseconds(time.tick_since(v.looked_at)); left > 0 {
			diri_os_request_render_after(left + 10)
			return
		}
	}
	v.looking = true
	diri_os_dispatch_async_bg(look_work, look_done, nil)
}

// ── The page ─────────────────────────────────────────────────────────────────

// What the browser row says: the line under its name, the state on the right, and the button.
@(private = "file")
browser_row :: proc(s: ^Bext_State, loc: Locale) -> (line, value, button: string, is_error: bool) {
	line = cstr(loc, .Browser_Why)
	name := string(s.browser_buf[:s.browser_len])
	if s.setting_up do return line, "", cstr(loc, .Setting_Up), false
	switch s.status {
	case .Unknown:
	case .Not_Set_Up: button = cstr(loc, .Set_Up)
	case .Waiting:
		line = fmt.tprintf(cstr(loc, .Load), len(name) > 0 ? name : cstr(loc, .Your_Browser))
		button = cstr(loc, .Open_Again)
	case .Connected:  value = len(name) > 0 ? name : cstr(loc, .Connected)
	case .Error:      return string(s.error_buf[:s.error_len]), "", tr(loc, .Cu_Try_Again), true
	}
	return
}

@(private = "file")
reflex_row :: proc(s: ^Reflex_Sidecar_State, loc: Locale) -> (line, value, button: string, is_error: bool) {
	line = cstr(loc, .Reflex_Why)
	if s.install_in_flight || s.status == .Downloading {
		pct := reflex_sidecar_live_progress_pct()
		if pct <= 0 && s.download_progress > 0 {
			pct = int(s.download_progress * 100.0 + 0.5)
		}
		if pct > 0 && pct < 100 {
			return line, fmt.tprintf("%s %d%%", cstr(loc, .Installing), pct), "", false
		}
		return line, cstr(loc, .Installing), "", false
	}
	switch s.status {
	case .Downloading:
		return line, cstr(loc, .Installing), "", false
	case .Ready:
		if s.model_installed {
			if s.outdated do return line, "", cstr(loc, .Update), false
			return line, cstr(loc, .Ready), "", false
		}
		return line, "", cstr(loc, .Install), false
	case .Error:
		err := reflex_sidecar_error(s)
		return len(err) > 0 ? err : line, "", tr(loc, .Cu_Try_Again), true
	case .Not_Installed, .Unsupported:
		return line, "", cstr(loc, .Install), false
	}
	return
}

@(private = "file")
row :: proc(dl: ^Draw_List, x, y, w: f32, title, line, value, button: string, line_col: Color, th: ^Theme, mx, my: f32, live: bool) -> (btn: Rect) {
	right := w
	if len(button) > 0 {
		bw := measure_text(button, 12.5, .Regular) + 28
		btn = Rect{x + w - bw, y + 6, bw, 30}
		draw_ff_button(dl, btn, button, .Outline, th, .Compact, live && rect_contains(btn, mx, my), false, false)
		right -= bw + 16
	} else if len(value) > 0 {
		draw_text_right(dl, value, Rect{x, y + 11, w, 20}, 0, 12.5, th.text_muted, .Regular)
		right -= measure_text(value, 12.5, .Regular) + 16
	}
	draw_text_ellipsized(dl, title, x, Rect{x, y, right, 20}, right, 13.5, th.text, .Regular)
	draw_text_ellipsized(dl, line, x, Rect{x, y + 21, right, 18}, right, 12.5, line_col, .Regular)
	return
}

cua_settings_draw :: proc(app: ^App_State, dl: ^Draw_List, pane: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (anim: bool) {
	v := &g_cua_set
	loc := app.locale
	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	live := live && rect_contains(vp, mx, my) // not what is scrolled under the title
	x, w := pane.x + 28, max(f32(260), pane.w - 56)
	y := pane.y + 72 - sa.offset
	v.install_r, v.guided_r, v.ax_r, v.sr_r, v.browser_r, v.reflex_r = {}, {}, {}, {}, {}, {}

	if button := settings_cua_action(app); len(button) > 0 {
		line, col := tr(loc, .Tip_Computer_Use), th.text_muted
		if err := computer_use_error(&app.computer_use); app.computer_use.status == .Error && len(err) > 0 do line, col = err, rgba_hex(0xEF4444)
		v.install_r = row(dl, x, y, w, cstr(loc, .Helper), line, "", button, col, th, mx, my, live)
		cua_skills_settings_hide()
		return
	}

	old_clip := dl.clip
	_ = clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)

	opened := v.last_draw == {} || time.duration_seconds(time.tick_since(v.last_draw)) > 2.5
	v.last_draw = time.tick_now()
	look_if_due(v, opened)

	line_at :: proc(dl: ^Draw_List, x, y, w: f32, th: ^Theme) {draw_rect(dl, Rect{x, y + 53, w, 1}, th.border)}
	state :: proc(loc: Locale, g: Permission_Grant) -> (value, button: string) {
		switch g {
		case .Unknown:
		case .Granted: value = cstr(loc, .Allowed)
		case .Denied:  button = cstr(loc, .Allow)
		}
		return
	}

	bext_poll(opened)

	// Guided setup only while nothing is set up; after that the rows below are the way in.
	nothing_ready := g_bext.status != .Connected && v.ax != .Granted && v.sr != .Granted
	if nothing_ready {
		v.guided_r = row(dl, x, y, w, cstr(loc, .Guided_Title), cstr(loc, .Guided_Why), "", cstr(loc, .Guided_Btn), th.text_muted, th, mx, my, live)
		line_at(dl, x, y, w, th)
		y += CUA_SET_PITCH
	}

	// Browser first (zero macOS permissions or restarts needed).
	line, bvalue, bbutton, bad := browser_row(&g_bext, loc)
	v.browser_r = row(dl, x, y, w, cstr(loc, .Browser), line, bvalue, bbutton, bad ? rgba_hex(0xEF4444) : th.text_muted, th, mx, my, live && !g_bext.setting_up)
	line_at(dl, x, y, w, th)
	y += CUA_SET_PITCH

	value, button := state(loc, v.ax)
	v.ax_r = row(dl, x, y, w, cstr(loc, .Ax), cstr(loc, .Ax_Why), value, button, th.text_muted, th, mx, my, live)
	line_at(dl, x, y, w, th)
	y += CUA_SET_PITCH
	value, button = state(loc, v.sr)
	v.sr_r = row(dl, x, y, w, cstr(loc, .Sr), cstr(loc, .Sr_Why), value, button, th.text_muted, th, mx, my, live)
	if reflex_sidecar_supported() {
		if opened {
			reflex_sidecar_refresh_local(&g_reflex_set)
			if g_reflex_set.status == .Ready && !g_reflex_probing && !g_reflex_set.install_in_flight {
				g_reflex_probing = true
				g_bg_reflex_probe = g_reflex_set
				diri_os_dispatch_async_bg(bg_reflex_probe_work, bg_reflex_probe_done, nil)
			}
		}
		line_at(dl, x, y, w, th)
		y += CUA_SET_PITCH
		rline, rvalue, rbutton, rbad := reflex_row(&g_reflex_set, loc)
		v.reflex_r = row(dl, x, y, w, cstr(loc, .Reflex), rline, rvalue, rbutton, rbad ? rgba_hex(0xEF4444) : th.text_muted, th, mx, my, live && !g_reflex_set.install_in_flight)
	}
	y += CUA_SET_PITCH

	end := cua_skills_settings_draw(dl, x, y, w, loc, th, mx, my, live) // cua_skills_ui.odin
	dl.fade = old_fade
	dl.clip = old_clip
	sa.content_h = end - vp.y + sa.offset
	if over := max(0, sa.content_h - vp.h); sa.offset > over { // a task was removed, or the window grew
		sa.offset = over
		anim = true
	}
	return draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt) || anim
}

cua_settings_click :: proc(x, y: f32) -> bool {
	v := &g_cua_set
	w := g_app.win_w > 0 ? g_app.win_w : 1280
	h := g_app.win_h > 0 ? g_app.win_h : 800
	hit :: proc(r: Rect, x, y: f32) -> bool {return r.w > 0 && rect_contains(r, x, y)}
	switch {
	case hit(v.install_r, x, y): trigger_bg_cua_install()
	case hit(v.guided_r, x, y):  cua_onboarding_open(&g_app, .Full, w, h)
	case hit(v.ax_r, x, y):      diri_os_allow_computer_use(0)
	case hit(v.sr_r, x, y):      diri_os_allow_computer_use(1)
	case hit(v.browser_r, x, y): cua_onboarding_open(&g_app, .Browser_Only, w, h)
	case hit(v.reflex_r, x, y):  trigger_bg_reflex_install()
	case:                        return cua_skills_settings_click(x, y)
	}
	return true
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_cua_settings_strings_complete :: proc(t: ^testing.T) {
	for l in Locale do for s in Cstr do testing.expect(t, len(cstr(l, s)) > 0)
}

@(test)
test_cua_settings_browser_row :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Bext_State
	why := cstr(.EN, .Browser_Why)
	bext_apply_status(&s, `{"connected":false,"set_up":false,"browser":""}`)
	line, value, button, bad := browser_row(&s, .EN)
	testing.expect(t, line == why && value == "" && button == "Set up" && !bad)
	bext_apply_setup(&s, `{"ok":true,"browsers":["Helium"],"preferred":"Helium"}`)
	line, value, button, bad = browser_row(&s, .EN)
	testing.expect(t, line == "Load the Diri extension in Helium" && button == "Open again" && !bad)
	bext_apply_status(&s, `{"connected":true,"set_up":true,"browser":"Helium"}`)
	line, value, button, bad = browser_row(&s, .EN)
	testing.expect(t, line == why && value == "Helium" && button == "" && !bad)
	bext_apply_status(&s, `{"connected":true,"set_up":true,"browser":"{\"op\":"}`)
	_, value, _, _ = browser_row(&s, .EN)
	testing.expect_value(t, value, "Connected")
	bext_apply_setup(&s, `{"ok":false,"error":"no supported browser found"}`)
	line, _, button, bad = browser_row(&s, .EN)
	testing.expect(t, line == "No supported browser found" && button == "Try again" && bad)
}

@(test)
test_cua_settings_reflex_row :: proc(t: ^testing.T) {
	s: Reflex_Sidecar_State
	reflex_sidecar_init(&s)
	why := cstr(.EN, .Reflex_Why)
	line, value, button, bad := reflex_row(&s, .EN)
	testing.expect(t, line == why && value == "" && button == "Install" && !bad)

	s.status = .Downloading
	s.install_in_flight = true
	s.download_progress = 0
	_, value, button, bad = reflex_row(&s, .EN)
	testing.expect(t, value == "Installing…" && button == "" && !bad)

	s.download_progress = 0.42
	_, value, button, bad = reflex_row(&s, .EN)
	testing.expect(t, value == "Installing… 42%" && button == "" && !bad)

	s.install_in_flight = false
	s.download_progress = 0
	s.status = .Ready
	s.model_installed = true
	s.outdated = false
	_, value, button, bad = reflex_row(&s, .EN)
	testing.expect(t, value == "Ready" && button == "" && !bad)

	s.outdated = true
	_, value, button, bad = reflex_row(&s, .EN)
	testing.expect(t, value == "" && button == "Update" && !bad)

	s.status = .Error
	s.error_len = copy(s.error_buf[:], "Download failed.")
	line, value, button, bad = reflex_row(&s, .EN)
	testing.expect(t, line == "Download failed." && button == "Try again" && bad)
}
