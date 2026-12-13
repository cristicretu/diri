package diri

// Dedicated Computer Use onboarding modal (`ID_CUA_ONBOARDING_MODAL`) and macOS
// Move-to-Applications prompt.
//
// Designed for non-technical users:
//   - Plain sentence-case copy, zero jargon (no TCC / Native Messaging / daemon terms).
//   - Splits "Your browser" (zero macOS permissions, zero restart) from "Mac apps"
//     (Accessibility first, Screen Recording last).
//   - Live background polling (750 ms): advances and brings Diri back to the front
//     automatically as soon as the browser connects or macOS grants a permission.
//   - Persists ~/.diri-odin/cua-onboarding.json across Move-to-Applications and
//     Screen Recording's macOS "Quit & Reopen", landing right back on the next step.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

CUA_OB_POLL_MS :: 750.0

Cua_Ob_Step :: enum u8 {
	Move,
	Intro,
	Browser,
	Accessibility,
	Screen_Recording,
	Ready,
}

Cua_Ob_Entry :: enum u8 {
	Full,         // Settings or Welcome: show Intro with Browser + Mac apps pre-selected
	Browser_Only, // In-chat browser setup card: go straight to Browser (or Move first)
	Desktop_Only, // In-chat Mac apps card: go straight to Accessibility -> Screen Recording
	Move_Only,    // Stage 0 launch guard when opened from DMG / Downloads / Translocation
}

Cua_Ob_Bundle_Loc :: enum i32 {
	Ok           = 0,
	Disk_Image   = 1,
	Translocated = 2,
	Downloads    = 3,
	Desktop      = 4,
}

Cua_Onboarding :: struct {
	open:               bool,
	step:               Cua_Ob_Step,
	entry:              Cua_Ob_Entry,
	move_only:          bool,
	move_dismissed:     bool, // suppressed for this session after "Not now" on Stage 0
	bundle_loc:         Cua_Ob_Bundle_Loc,

	want_browser:       bool,
	want_desktop:       bool,
	browser_skipped:    bool,
	browser_opened:     bool,
	browser_prepped:    bool,
	copied_url_t:       f32,
	selected_browser:   [64]u8,
	selected_browser_n: int,

	ax_opened:          bool,
	sr_opened:          bool,
	moving:             bool,
	err_buf:            [160]u8,
	err_len:            int,

	// Live permission poll (separate from Settings so polling runs at 750 ms while modal is open)
	ax, sr:             Permission_Grant,
	perm_looking:       bool,
	perm_looked_at:     time.Tick,

	// Headless / screenshot override (never touches OS)
	sim:                bool,

	// Hit rects refreshed every frame
	dlg_r:              Rect,
	close_r:            Rect,
	primary_r:          Rect,
	secondary_r:        Rect,
	tertiary_r:         Rect,
	opt_browser_r:      Rect,
	opt_desktop_r:      Rect,
	browser_chip_r:     [6]Rect,
	browser_chip_n:     int,
}

g_cua_ob: Cua_Onboarding

// ── Strings (EN / ES / ZH) ───────────────────────────────────────────────────

@(private = "file")
Ob_Str :: enum {
	Step_Of,
	// Move
	Move_Title,
	Move_Body_Dmg,
	Move_Body_Downloads,
	Move_Body_Desktop,
	Move_Body_General,
	Move_Primary,
	Moving,
	Not_Now,
	// Intro
	Intro_Title,
	Intro_Body,
	Trust_Bg,
	Trust_Ask,
	Trust_Stop,
	Scope_Browser,
	Scope_Browser_Sub,
	Scope_Desktop,
	Scope_Desktop_Sub,
	Continue,
	// Browser
	Br_Title,
	Br_Title_Fallback,
	Br_Safari_Note,
	Br_Cws_Body,
	Br_Cws_Btn,
	Br_Unpacked_Body,
	Br_Step_1,
	Br_Step_2,
	Br_Step_3,
	Br_Open_Btn,
	Br_Open_Again,
	Br_Waiting,
	Br_Copy_Url,
	Br_Copied,
	Br_None_Title,
	Br_None_Body,
	Br_Download_Chrome,
	Br_Skip,
	Br_Connected,
	// Accessibility
	Ax_Title,
	Ax_Body,
	Ax_Btn,
	Ax_Waiting,
	Open_Settings_Again,
	// Screen Recording
	Sr_Title,
	Sr_Body,
	Sr_Btn,
	Sr_Waiting,
	// Ready
	Ready_Title,
	Ready_Body,
	Ready_Browser,
	Ready_Desktop,
	Ready_Connected,
	Ready_Allowed,
	Done,
	Try_Test,
	Back,
}

@(private = "file")
ob_t :: proc(loc: Locale, s: Ob_Str) -> string {
	en := [Ob_Str]string{
		.Step_Of             = "%d of %d",
		.Move_Title          = "Move Diri to Applications",
		.Move_Body_Dmg       = "Diri is running from the disk image. Move it to Applications so updates, macOS permissions, and your browser stay connected.",
		.Move_Body_Downloads = "Diri is running from Downloads. Move it to Applications so updates, macOS permissions, and your browser stay connected.",
		.Move_Body_Desktop   = "Diri is running from Desktop. Move it to Applications so updates, macOS permissions, and your browser stay connected.",
		.Move_Body_General   = "Diri needs to live in your Applications folder so updates, macOS permissions, and your browser keep working.",
		.Move_Primary        = "Move and reopen",
		.Moving              = "Moving…",
		.Not_Now             = "Not now",
		.Intro_Title         = "Let agents use your computer",
		.Intro_Body          = "Agents can open websites and use apps in the background while you keep working. Your mouse and windows stay yours.",
		.Trust_Bg            = "Works in the background — agents open their own tabs and never take over your screen.",
		.Trust_Ask           = "Asks first — agents can't touch tabs you already have open, and never read passwords.",
		.Trust_Stop          = "Stop anytime — press Stop in the chat or close the agent's tab.",
		.Scope_Browser       = "Your browser",
		.Scope_Browser_Sub   = "Work on sites where you're already signed in. No Mac restart needed.",
		.Scope_Desktop       = "Mac apps",
		.Scope_Desktop_Sub   = "Click, type, and see windows in apps like Mail, Finder, or Numbers. Needs two Mac permissions.",
		.Continue            = "Continue",
		.Br_Title            = "Add Diri to %s",
		.Br_Title_Fallback   = "Add Diri to your browser",
		.Br_Safari_Note      = "Safari doesn't support background agents yet. Use %s instead.",
		.Br_Cws_Body         = "Click Add to Chrome on the page that opens. Diri connects automatically once it's installed.",
		.Br_Cws_Btn          = "Open Chrome Web Store",
		.Br_Unpacked_Body    = "Drop the Diri extension folder into %s once so agents can open background tabs.",
		.Br_Step_1           = "1. Turn on Developer mode in the top-right corner of the page that opens.",
		.Br_Step_2           = "2. Drag the highlighted browser-extension folder from Finder onto that page.",
		.Br_Step_3           = "3. Come back here — this step finishes on its own.",
		.Br_Open_Btn         = "Open %s and Finder",
		.Br_Open_Again       = "Open again",
		.Br_Waiting          = "Waiting for %s…",
		.Br_Copy_Url         = "Copy %s",
		.Br_Copied           = "Copied",
		.Br_None_Title       = "Install Chrome to let agents use websites",
		.Br_None_Body        = "Safari doesn't let apps run background tabs. Install Google Chrome, Brave, or Arc, and Diri will detect it automatically.",
		.Br_Download_Chrome  = "Download Google Chrome",
		.Br_Skip             = "Skip browser for now",
		.Br_Connected        = "Connected",
		.Ax_Title            = "Allow Diri to click and type",
		.Ax_Body             = "In the window that opens, turn on the switch next to Diri. Your Mac may ask for Touch ID or your password.",
		.Ax_Btn              = "Open Accessibility settings",
		.Ax_Waiting          = "Waiting for Accessibility…",
		.Open_Settings_Again = "Open settings again",
		.Sr_Title            = "Allow Diri to see app windows",
		.Sr_Body             = "In the window that opens, turn on the switch next to Diri. When macOS asks to Quit & Reopen, click Quit & Reopen — Diri will come right back here.",
		.Sr_Btn              = "Open Screen Recording settings",
		.Sr_Waiting          = "Waiting for Screen Recording…",
		.Ready_Title         = "Computer use is ready",
		.Ready_Body          = "Ask any agent to open a site or use an app. You can pause or stop it anytime from the chat.",
		.Ready_Browser       = "Your browser",
		.Ready_Desktop       = "Mac apps",
		.Ready_Connected     = "Connected",
		.Ready_Allowed       = "Ready",
		.Done                = "Done",
		.Try_Test            = "Try a quick test",
		.Back                = "Back",
	}
	es := [Ob_Str]string{
		.Step_Of             = "%d de %d",
		.Move_Title          = "Mover Diri a Aplicaciones",
		.Move_Body_Dmg       = "Diri se está ejecutando desde la imagen de disco. Muévelo a Aplicaciones para que las actualizaciones, los permisos de macOS y tu navegador sigan conectados.",
		.Move_Body_Downloads = "Diri se está ejecutando desde Descargas. Muévelo a Aplicaciones para que las actualizaciones, los permisos de macOS y tu navegador sigan conectados.",
		.Move_Body_Desktop   = "Diri se está ejecutando desde el Escritorio. Muévelo a Aplicaciones para que las actualizaciones, los permisos de macOS y tu navegador sigan conectados.",
		.Move_Body_General   = "Diri debe estar en tu carpeta Aplicaciones para que las actualizaciones, los permisos de macOS y tu navegador funcionen siempre.",
		.Move_Primary        = "Mover y volver a abrir",
		.Moving              = "Moviendo…",
		.Not_Now             = "Ahora no",
		.Intro_Title         = "Deja que los agentes usen tu Mac",
		.Intro_Body          = "Los agentes pueden abrir sitios web y usar apps en segundo plano mientras sigues trabajando. Tu ratón y tus ventanas siguen siendo tuyos.",
		.Trust_Bg            = "Trabaja en segundo plano: los agentes abren sus propias pestañas sin tomar tu pantalla.",
		.Trust_Ask           = "Pregunta antes: no tocan pestañas que ya tengas abiertas ni leen contraseñas.",
		.Trust_Stop          = "Detenlo cuando quieras: pulsa Detener en el chat o cierra la pestaña del agente.",
		.Scope_Browser       = "Tu navegador",
		.Scope_Browser_Sub   = "Trabaja en sitios donde ya iniciaste sesión. No requiere reiniciar.",
		.Scope_Desktop       = "Apps del Mac",
		.Scope_Desktop_Sub   = "Hacer clic, escribir y ver ventanas en apps como Mail, Finder o Numbers. Requiere dos permisos.",
		.Continue            = "Continuar",
		.Br_Title            = "Añadir Diri a %s",
		.Br_Title_Fallback   = "Añadir Diri a tu navegador",
		.Br_Safari_Note      = "Safari aún no admite agentes en segundo plano. Usa %s en su lugar.",
		.Br_Cws_Body         = "Haz clic en Añadir a Chrome en la página que se abre. Diri se conecta automáticamente.",
		.Br_Cws_Btn          = "Abrir Chrome Web Store",
		.Br_Unpacked_Body    = "Arrastra una vez la carpeta de la extensión de Diri a %s para abrir pestañas en segundo plano.",
		.Br_Step_1           = "1. Activa el Modo de desarrollador en la esquina superior derecha de la página.",
		.Br_Step_2           = "2. Arrastra la carpeta browser-extension resaltada en Finder a esa página.",
		.Br_Step_3           = "3. Vuelve aquí: este paso termina solo.",
		.Br_Open_Btn         = "Abrir %s y Finder",
		.Br_Open_Again       = "Abrir de nuevo",
		.Br_Waiting          = "Esperando a %s…",
		.Br_Copy_Url         = "Copiar %s",
		.Br_Copied           = "Copiado",
		.Br_None_Title       = "Instala Chrome para usar sitios web",
		.Br_None_Body        = "Safari no permite pestañas en segundo plano. Instala Google Chrome, Brave o Arc y Diri lo detectará solo.",
		.Br_Download_Chrome  = "Descargar Google Chrome",
		.Br_Skip             = "Omitir navegador por ahora",
		.Br_Connected        = "Conectado",
		.Ax_Title            = "Permitir que Diri haga clic y escriba",
		.Ax_Body             = "En la ventana que se abre, activa el interruptor junto a Diri. Tu Mac puede pedir Touch ID o tu contraseña.",
		.Ax_Btn              = "Abrir ajustes de Accesibilidad",
		.Ax_Waiting          = "Esperando Accesibilidad…",
		.Open_Settings_Again = "Abrir ajustes de nuevo",
		.Sr_Title            = "Permitir que Diri vea ventanas",
		.Sr_Body             = "En la ventana que se abre, activa el interruptor junto a Diri. Si macOS pide Salir y volver a abrir, acéptalo: Diri volverá justo aquí.",
		.Sr_Btn              = "Abrir ajustes de Grabación de pantalla",
		.Sr_Waiting          = "Esperando Grabación de pantalla…",
		.Ready_Title         = "Listo para usar tu Mac",
		.Ready_Body          = "Pide a cualquier agente que abra una web o use una app. Puedes detenerlo en cualquier momento desde el chat.",
		.Ready_Browser       = "Tu navegador",
		.Ready_Desktop       = "Apps del Mac",
		.Ready_Connected     = "Conectado",
		.Ready_Allowed       = "Listo",
		.Done                = "Listo",
		.Try_Test            = "Hacer una prueba rápida",
		.Back                = "Atrás",
	}
	zh := [Ob_Str]string{
		.Step_Of             = "第 %d 步，共 %d 步",
		.Move_Title          = "将 Diri 移到“应用程序”",
		.Move_Body_Dmg       = "Diri 正从磁盘映像运行。请移到“应用程序”文件夹，这样更新、macOS 权限和浏览器扩展才能持续保持连接。",
		.Move_Body_Downloads = "Diri 正从“下载”文件夹运行。请移到“应用程序”文件夹，这样更新、macOS 权限和浏览器扩展才能持续保持连接。",
		.Move_Body_Desktop   = "Diri 正从桌面运行。请移到“应用程序”文件夹，这样更新、macOS 权限和浏览器扩展才能持续保持连接。",
		.Move_Body_General   = "Diri 需要放在“应用程序”文件夹中，更新、macOS 权限和浏览器扩展才能正常工作。",
		.Move_Primary        = "移动并重新打开",
		.Moving              = "正在移动…",
		.Not_Now             = "以后再说",
		.Intro_Title         = "让智能体使用你的电脑",
		.Intro_Body          = "智能体可以在后台打开网页和操作应用，不影响你继续工作。鼠标和窗口始终归你控制。",
		.Trust_Bg            = "后台运行——智能体会打开自己的标签页，不会抢占屏幕。",
		.Trust_Ask           = "先征求同意——不会碰你已打开的标签页，也绝不读取密码。",
		.Trust_Stop          = "随时停止——在对话中点停止，或直接关闭智能体的标签页。",
		.Scope_Browser       = "你的浏览器",
		.Scope_Browser_Sub   = "在你已登录的网站上操作，无需重启 Mac。",
		.Scope_Desktop       = "Mac 应用",
		.Scope_Desktop_Sub   = "在邮件、访达、Numbers 等应用中点击、输入和查看窗口。需要两项 Mac 权限。",
		.Continue            = "继续",
		.Br_Title            = "将 Diri 添加到 %s",
		.Br_Title_Fallback   = "将 Diri 添加到浏览器",
		.Br_Safari_Note      = "Safari 暂不支持后台智能体，请先使用 %s。",
		.Br_Cws_Body         = "在打开的页面中点击“添加至 Chrome”，安装完成后 Diri 会自动连接。",
		.Br_Cws_Btn          = "打开 Chrome 应用店",
		.Br_Unpacked_Body    = "将 Diri 扩展文件夹拖入 %s 一次，智能体就能打开后台标签页。",
		.Br_Step_1           = "1. 在打开页面的右上角开启“开发者模式”。",
		.Br_Step_2           = "2. 将访达中高亮的 browser-extension 文件夹拖到该页面。",
		.Br_Step_3           = "3. 回到这里——连接后会自动进入下一步。",
		.Br_Open_Btn         = "打开 %s 和访达",
		.Br_Open_Again       = "再次打开",
		.Br_Waiting          = "正在等待 %s 连接…",
		.Br_Copy_Url         = "复制 %s",
		.Br_Copied           = "已复制",
		.Br_None_Title       = "安装 Chrome 以让智能体使用网页",
		.Br_None_Body        = "Safari 不支持后台标签页。安装 Google Chrome、Brave 或 Arc 后，Diri 会自动检测。",
		.Br_Download_Chrome  = "下载 Google Chrome",
		.Br_Skip             = "暂时跳过浏览器",
		.Br_Connected        = "已连接",
		.Ax_Title            = "允许 Diri 点击和输入",
		.Ax_Body             = "在打开的窗口中开启 Diri 旁的开关，Mac 可能会要求触控 ID 或密码。",
		.Ax_Btn              = "打开辅助功能设置",
		.Ax_Waiting          = "正在等待辅助功能权限…",
		.Open_Settings_Again = "再次打开设置",
		.Sr_Title            = "允许 Diri 查看应用窗口",
		.Sr_Body             = "在打开的窗口中开启 Diri 旁的开关。当 macOS 提示“退出并重新打开”时点击确认，Diri 会直接回到这里。",
		.Sr_Btn              = "打开屏幕录制设置",
		.Sr_Waiting          = "正在等待屏幕录制权限…",
		.Ready_Title         = "电脑操作已就绪",
		.Ready_Body          = "现在可以让任意智能体打开网页或操作应用，随时都能在对话中暂停或停止。",
		.Ready_Browser       = "你的浏览器",
		.Ready_Desktop       = "Mac 应用",
		.Ready_Connected     = "已连接",
		.Ready_Allowed       = "已就绪",
		.Done                = "完成",
		.Try_Test            = "快速试一下",
		.Back                = "返回",
	}
	switch loc {
	case .EN: return en[s]
	case .ES: return es[s]
	case .ZH: return zh[s]
	}
	return en[s]
}

// ── Path classification & Resume Persistence (tested) ────────────────────────

// Pure classifier for macOS bundle paths (mirrors diri_os_bundle_location_kind).
cua_ob_classify_bundle_path :: proc(bundle_path, home: string, read_only := false) -> Cua_Ob_Bundle_Loc {
	if !strings.has_suffix(bundle_path, ".app") do return .Ok
	if strings.contains(bundle_path, "/AppTranslocation/") do return .Translocated
	h := strings.trim_right(home, "/")
	if strings.has_prefix(bundle_path, "/Applications/") do return .Ok
	if len(h) > 0 && strings.has_prefix(bundle_path, fmt.tprintf("%s/Applications/", h)) do return .Ok
	if read_only || strings.has_prefix(bundle_path, "/Volumes/") do return .Disk_Image
	if len(h) > 0 && strings.has_prefix(bundle_path, fmt.tprintf("%s/Downloads/", h)) do return .Downloads
	if len(h) > 0 && strings.has_prefix(bundle_path, fmt.tprintf("%s/Desktop/", h)) do return .Desktop
	return .Ok
}

cua_ob_resume_path :: proc(allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/cua-onboarding.json", diri_data_dir(context.temp_allocator), allocator = allocator)
}

Cua_Ob_Resume :: struct {
	active:       bool,
	step:         Cua_Ob_Step,
	want_browser: bool,
	want_desktop: bool,
}

@(private = "file")
cua_ob_step_name :: proc(s: Cua_Ob_Step) -> string {
	switch s {
	case .Move:             return "move"
	case .Intro:            return "intro"
	case .Browser:          return "browser"
	case .Accessibility:    return "accessibility"
	case .Screen_Recording: return "screen_recording"
	case .Ready:            return "ready"
	}
	return "intro"
}

@(private = "file")
cua_ob_step_parse :: proc(name: string) -> Cua_Ob_Step {
	switch name {
	case "move":             return .Move
	case "intro":            return .Intro
	case "browser":          return .Browser
	case "accessibility":    return .Accessibility
	case "screen_recording": return .Screen_Recording
	case "ready":            return .Ready
	}
	return .Intro
}

cua_ob_save_resume_at :: proc(path: string, r: Cua_Ob_Resume) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	fmt.sbprintf(&sb, `{{"active":%s,"step":"%s","want_browser":%s,"want_desktop":%s}}` + "\n",
		r.active ? "true" : "false",
		cua_ob_step_name(r.step),
		r.want_browser ? "true" : "false",
		r.want_desktop ? "true" : "false",
	)
	return os.write_entire_file(path, transmute([]u8)strings.to_string(sb)) == nil
}

cua_ob_load_resume_at :: proc(path: string) -> (r: Cua_Ob_Resume, ok: bool) {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return {}, false
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return {}, false
	o, is_o := v.(json.Object)
	if !is_o do return {}, false
	r.active = json_obj_bool(o, "active", false)
	r.step = cua_ob_step_parse(json_obj_str(o, "step", "intro"))
	r.want_browser = json_obj_bool(o, "want_browser", true)
	r.want_desktop = json_obj_bool(o, "want_desktop", true)
	return r, r.active
}

cua_ob_clear_resume :: proc() {
	_ = os.remove(cua_ob_resume_path())
}

// Next step after `cur` given what the user selected and what is already granted.
cua_ob_next_step :: proc(cur: Cua_Ob_Step, want_browser, want_desktop, browser_ok, ax_ok, sr_ok: bool) -> Cua_Ob_Step {
	#partial switch cur {
	case .Move:
		return .Intro
	case .Intro:
		if want_browser && !browser_ok do return .Browser
		if want_desktop && !ax_ok do return .Accessibility
		if want_desktop && !sr_ok do return .Screen_Recording
		return .Ready
	case .Browser:
		if want_desktop && !ax_ok do return .Accessibility
		if want_desktop && !sr_ok do return .Screen_Recording
		return .Ready
	case .Accessibility:
		if want_desktop && !sr_ok do return .Screen_Recording
		return .Ready
	case .Screen_Recording:
		return .Ready
	}
	return .Ready
}

// Step progress numbers (only shown when > 1 action step remains).
cua_ob_step_progress :: proc(ob: ^Cua_Onboarding) -> (cur, total: int) {
	if ob.move_only || ob.step == .Move || ob.step == .Intro || ob.step == .Ready do return 0, 0
	if ob.want_browser {
		total += 1
		if ob.step == .Browser do cur = total
	}
	if ob.want_desktop {
		total += 1
		if ob.step == .Accessibility do cur = total
		total += 1
		if ob.step == .Screen_Recording do cur = total
	}
	return cur, total
}

// ── Background Permission Polling ────────────────────────────────────────────

@(private = "file") g_ob_poll_ax: Permission_Grant
@(private = "file") g_ob_poll_sr: Permission_Grant

@(private = "file")
cua_ob_perm_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_ob_poll_ax, g_ob_poll_sr = .Unknown, .Unknown
	bin, found := computer_use_discover_binary("", context.temp_allocator)
	if !found do return
	st, stdout, _, err := proc_exec(os.Process_Desc{command = {bin, "call", "check_permissions", "{}"}}, context.temp_allocator)
	if err != nil || !st.exited do return
	if ax, sr, ok := computer_use_parse_grants_json(string(stdout)); ok do g_ob_poll_ax, g_ob_poll_sr = ax, sr
}

@(private = "file")
cua_ob_perm_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	ob := &g_cua_ob
	ob.perm_looking = false
	ob.perm_looked_at = time.tick_now()
	if g_ob_poll_ax != .Unknown {
		ob.ax = g_ob_poll_ax
		ob.sr = g_ob_poll_sr
		// Keep Settings view in sync too.
		g_cua_set.ax = ob.ax
		g_cua_set.sr = ob.sr
	}
	if ob.open && !ob.sim {
		if ob.step == .Accessibility && ob.ax == .Granted {
			ob.step = cua_ob_next_step(.Accessibility, ob.want_browser, ob.want_desktop, g_bext.status == .Connected, true, ob.sr == .Granted)
			if ob.step == .Ready do cua_ob_clear_resume()
			diri_os_activate_app()
		} else if ob.step == .Screen_Recording && ob.sr == .Granted {
			ob.step = .Ready
			cua_ob_clear_resume()
			diri_os_activate_app()
		}
	}
	diri_os_request_render()
}

@(private = "file")
cua_ob_poll_perms_if_due :: proc(ob: ^Cua_Onboarding, force: bool) {
	if ob.sim || ob.perm_looking do return
	if !force {
		if ob.ax == .Granted && ob.sr == .Granted do return
		if left := CUA_OB_POLL_MS - time.duration_milliseconds(time.tick_since(ob.perm_looked_at)); left > 0 {
			diri_os_request_render_after(left + 10)
			return
		}
	}
	ob.perm_looking = true
	diri_os_dispatch_async_bg(cua_ob_perm_work, cua_ob_perm_done, nil)
}

// ── Opening, Resuming, Closing ───────────────────────────────────────────────

cua_ob_rect :: proc(w, h: f32) -> Rect {
	dw := min(f32(500.0), max(340.0, w - 48.0))
	dh := min(f32(476.0), max(320.0, h - 48.0))
	switch g_cua_ob.step {
	case .Move:
		dh = min(f32(g_cua_ob.err_len > 0 ? 256.0 : 220.0), h - 48.0)
	case .Intro:
		dh = min(f32(486.0), h - 48.0)
	case .Browser:
		if len(cua_ob_selected_browser(&g_cua_ob)) == 0 {
			dh = min(f32(252.0), h - 48.0)
		} else if len(bext_cws_url()) > 0 {
			dh = min(f32(296.0), h - 48.0)
		} else {
			dh = min(f32(436.0), h - 48.0)
		}
	case .Accessibility:
		dh = min(f32(g_cua_ob.ax_opened ? 286.0 : 238.0), h - 48.0)
	case .Screen_Recording:
		dh = min(f32(g_cua_ob.sr_opened ? 308.0 : 262.0), h - 48.0)
	case .Ready:
		dh = min(f32(316.0), h - 48.0)
	}
	return Rect{(w - dw) * 0.5, (h - dh) * 0.5, dw, dh}
}

cua_ob_selected_browser :: proc(ob: ^Cua_Onboarding) -> string {
	if ob.selected_browser_n > 0 do return string(ob.selected_browser[:ob.selected_browser_n])
	if len(bext_preferred()) > 0 do return bext_preferred()
	if len(bext_browser()) > 0 do return bext_browser()
	return ""
}

cua_ob_set_selected_browser :: proc(ob: ^Cua_Onboarding, name: string) {
	ob.selected_browser_n = copy(ob.selected_browser[:], name)
}

cua_onboarding_open :: proc(app: ^App_State, entry: Cua_Ob_Entry = .Full, width: f32 = 1280, height: f32 = 800) {
	when !HAS_COMPUTER_USE do return
	ob := &g_cua_ob
	ob.open = true
	ob.entry = entry
	ob.move_only = (entry == .Move_Only)
	ob.err_len = 0
	ob.moving = false
	ob.browser_opened = false
	ob.browser_prepped = false
	ob.browser_skipped = false
	ob.ax_opened = false
	ob.sr_opened = false
	ob.copied_url_t = 0
	ob.ax = g_cua_set.ax
	ob.sr = g_cua_set.sr
	if !ob.sim {
		ob.bundle_loc = Cua_Ob_Bundle_Loc(diri_os_bundle_location_kind())
	}

	switch entry {
	case .Move_Only:
		ob.want_browser = false
		ob.want_desktop = false
		ob.step = .Move
	case .Full:
		ob.want_browser = true
		ob.want_desktop = true
		ob.step = ob.bundle_loc != .Ok ? .Move : .Intro
	case .Browser_Only:
		ob.want_browser = true
		ob.want_desktop = false
		ob.step = ob.bundle_loc != .Ok ? .Move : .Browser
	case .Desktop_Only:
		ob.want_browser = false
		ob.want_desktop = true
		if ob.bundle_loc != .Ok {
			ob.step = .Move
		} else {
			ob.step = ob.ax == .Granted ? .Screen_Recording : .Accessibility
		}
	}

	if !ob.sim {
		cua_ob_poll_perms_if_due(ob, true)
		bext_poll(true)
	}
	ob.dlg_r = cua_ob_rect(width, height)
	_ = behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_CUA_ONBOARDING_MODAL, kind = .Modal, bounds = ob.dlg_r})
	diri_os_request_render()
}

// Launch-time Stage 0 check & post-relaunch resume (called from on_after_first_frame).
cua_onboarding_check_launch :: proc(app: ^App_State, width: f32 = 1280, height: f32 = 800) {
	when !HAS_COMPUTER_USE do return
	if g_welcome_headless do return
	// 1. Resume after Move-to-Applications or Screen Recording Quit & Reopen.
	if res, ok := cua_ob_load_resume_at(cua_ob_resume_path()); ok {
		cua_ob_clear_resume()
		ob := &g_cua_ob
		ob.open = true
		ob.entry = .Full
		ob.move_only = false
		ob.want_browser = res.want_browser
		ob.want_desktop = res.want_desktop
		ob.bundle_loc = Cua_Ob_Bundle_Loc(diri_os_bundle_location_kind())
		ob.step = res.step
		if ob.step == .Move && ob.bundle_loc == .Ok {
			ob.step = .Intro
		}
		ob.dlg_r = cua_ob_rect(width, height)
		_ = behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_CUA_ONBOARDING_MODAL, kind = .Modal, bounds = ob.dlg_r})
		cua_ob_poll_perms_if_due(ob, true)
		bext_poll(true)
		diri_os_request_render()
		return
	}
	// 2. Otherwise, if launched from a DMG, Downloads, Desktop, or AppTranslocation, prompt to move first.
	if !g_cua_ob.move_dismissed && Cua_Ob_Bundle_Loc(diri_os_bundle_location_kind()) != .Ok {
		cua_onboarding_open(app, .Move_Only, width, height)
	}
}

cua_onboarding_close :: proc(app: ^App_State) {
	ob := &g_cua_ob
	if !ob.open do return
	if ob.move_only do ob.move_dismissed = true
	ob.open = false
	if top, ok := behavior_top_overlay(&app.beh); ok && top.id == ID_CUA_ONBOARDING_MODAL {
		behavior_dismiss_top(&app.beh)
	}
	diri_os_request_render()
}

cua_onboarding_sync_closed :: proc(app: ^App_State) {
	if g_cua_ob.open && !behavior_is_open(&app.beh, ID_CUA_ONBOARDING_MODAL) {
		if g_cua_ob.move_only do g_cua_ob.move_dismissed = true
		g_cua_ob.open = false
	}
}

// ── Actions ──────────────────────────────────────────────────────────────────

@(private = "file")
cua_ob_set_err :: proc(ob: ^Cua_Onboarding, msg: string) {
	ob.err_len = copy(ob.err_buf[:], msg)
}

@(private = "file")
cua_ob_do_move :: proc(ob: ^Cua_Onboarding) {
	ob.err_len = 0
	if !ob.move_only {
		next := ob.entry == .Browser_Only ? Cua_Ob_Step.Browser : (ob.entry == .Desktop_Only ? Cua_Ob_Step.Accessibility : Cua_Ob_Step.Intro)
		_ = cua_ob_save_resume_at(cua_ob_resume_path(), Cua_Ob_Resume{
			active       = true,
			step         = next,
			want_browser = ob.want_browser,
			want_desktop = ob.want_desktop,
		})
	}
	ob.moving = true
	ebuf: [160]u8
	if !diri_os_move_to_applications(raw_data(ebuf[:]), i32(len(ebuf))) {
		ob.moving = false
		cua_ob_clear_resume()
		msg := strings.trim_right(string(ebuf[:]), "\x00")
		cua_ob_set_err(ob, len(msg) > 0 ? msg : "Couldn't move Diri to Applications.")
	}
}

@(private = "file")
cua_ob_do_primary :: proc(app: ^App_State) {
	ob := &g_cua_ob
	ob.err_len = 0
	switch ob.step {
	case .Move:
		if ob.sim {
			if ob.move_only do cua_onboarding_close(app)
			else do ob.step = .Intro
			return
		}
		cua_ob_do_move(ob)

	case .Intro:
		if !ob.want_browser && !ob.want_desktop {
			cua_onboarding_close(app)
			return
		}
		ob.step = cua_ob_next_step(.Intro, ob.want_browser, ob.want_desktop, g_bext.status == .Connected, ob.ax == .Granted, ob.sr == .Granted)
		if ob.step == .Browser && !ob.sim && !ob.browser_prepped && len(cua_ob_selected_browser(ob)) > 0 {
			ob.browser_prepped = true
			bext_trigger_setup_silent()
		}

	case .Browser:
		if g_bext.status == .Connected {
			ob.step = cua_ob_next_step(.Browser, ob.want_browser, ob.want_desktop, true, ob.ax == .Granted, ob.sr == .Granted)
			return
		}
		br := cua_ob_selected_browser(ob)
		if len(br) == 0 {
			if !ob.sim do diri_os_open_url("https://www.google.com/chrome/")
			return
		}
		ob.browser_opened = true
		if !ob.sim do bext_trigger_setup_for(br)

	case .Accessibility:
		if ob.ax == .Granted {
			ob.step = cua_ob_next_step(.Accessibility, ob.want_browser, ob.want_desktop, g_bext.status == .Connected, true, ob.sr == .Granted)
			return
		}
		ob.ax_opened = true
		if !ob.sim do diri_os_allow_computer_use(0)

	case .Screen_Recording:
		if ob.sr == .Granted {
			cua_ob_clear_resume()
			ob.step = .Ready
			return
		}
		ob.sr_opened = true
		if !ob.sim {
			_ = cua_ob_save_resume_at(cua_ob_resume_path(), Cua_Ob_Resume{
				active       = true,
				step         = .Screen_Recording,
				want_browser = ob.want_browser,
				want_desktop = ob.want_desktop,
			})
			diri_os_allow_computer_use(1)
		}

	case .Ready:
		cua_ob_clear_resume()
		cua_onboarding_close(app)
	}
	diri_os_request_render()
}

@(private = "file")
cua_ob_do_secondary :: proc(app: ^App_State) {
	ob := &g_cua_ob
	ob.err_len = 0
	switch ob.step {
	case .Move:
		if ob.move_only {
			cua_onboarding_close(app)
		} else {
			ob.step = ob.entry == .Browser_Only ? .Browser : (ob.entry == .Desktop_Only ? .Accessibility : .Intro)
		}
	case .Intro:
		cua_onboarding_close(app)
	case .Browser:
		ob.browser_skipped = true
		ob.step = cua_ob_next_step(.Browser, false, ob.want_desktop, false, ob.ax == .Granted, ob.sr == .Granted)
		if ob.step == .Ready && !ob.want_desktop do cua_onboarding_close(app)
	case .Accessibility:
		if ob.entry == .Full do ob.step = .Intro
		else do cua_onboarding_close(app)
	case .Screen_Recording:
		if ob.ax != .Granted do ob.step = .Accessibility
		else if ob.entry == .Full do ob.step = .Intro
		else do cua_onboarding_close(app)
	case .Ready:
		// "Try a quick test": prefill a safe read-only test prompt in a new chat so the user
		// sees Computer Use working in the background without touching any private site.
		cua_ob_clear_resume()
		cua_onboarding_close(app)
		if !ob.sim {
			start_new_chat_home(app)
			prompt := ob.want_browser && g_bext.status == .Connected ? "Open example.com in a background tab and tell me the heading." : "Check which apps are open on this Mac and tell me what you see."
			field_clear(&app.composer_field)
			_ = field_append_text(&app.composer_field, prompt)
			app.beh.focused_id = ID_COMPOSER_INPUT
		}
	}
	diri_os_request_render()
}

cua_onboarding_key :: proc(app: ^App_State, key: Key_Code) -> bool {
	if !g_cua_ob.open do return false
	if key == .Escape {
		cua_onboarding_close(app)
		return true
	}
	if key == .Enter {
		cua_ob_do_primary(app)
		return true
	}
	return true
}

cua_onboarding_click :: proc(app: ^App_State, x, y: f32) -> bool {
	ob := &g_cua_ob
	if !ob.open do return false
	hit :: proc(r: Rect, x, y: f32) -> bool { return r.w > 0 && rect_contains(r, x, y) }
	if !rect_contains(ob.dlg_r, x, y) {
		cua_onboarding_close(app)
		return true
	}
	if hit(ob.close_r, x, y) {
		cua_onboarding_close(app)
		return true
	}
	if hit(ob.primary_r, x, y) {
		cua_ob_do_primary(app)
		return true
	}
	if hit(ob.secondary_r, x, y) {
		cua_ob_do_secondary(app)
		return true
	}
	if hit(ob.tertiary_r, x, y) {
		if ob.step == .Browser {
			url := bext_ext_url()
			if len(url) == 0 do url = "chrome://extensions"
			if !ob.sim do diri_os_clipboard_set(raw_data(url), i32(len(url)))
			ob.copied_url_t = 2.0
		} else if ob.step == .Accessibility {
			if !ob.sim do diri_os_open_privacy_settings(0)
		} else if ob.step == .Screen_Recording {
			if !ob.sim do diri_os_open_privacy_settings(1)
		}
		diri_os_request_render()
		return true
	}
	if ob.step == .Intro {
		if hit(ob.opt_browser_r, x, y) {
			ob.want_browser = !ob.want_browser
			diri_os_request_render()
			return true
		}
		if hit(ob.opt_desktop_r, x, y) {
			ob.want_desktop = !ob.want_desktop
			diri_os_request_render()
			return true
		}
	}
	if ob.step == .Browser {
		for i in 0 ..< ob.browser_chip_n {
			if hit(ob.browser_chip_r[i], x, y) && i < g_bext.installed_n {
				cua_ob_set_selected_browser(ob, bext_installed_name(i))
				diri_os_request_render()
				return true
			}
		}
	}
	return true
}

// ── Drawing (Fluid Functionalism, zero slop) ─────────────────────────────────

@(private = "file")
cua_ob_draw_check_row :: proc(dl: ^Draw_List, r: Rect, title, sub: string, checked, hov: bool, th: ^Theme) {
	bg := checked ? th.active_fill : (hov ? th.hover_fill : Color{0, 0, 0, 0})
	border := checked ? th.border_strong : th.border
	draw_rect(dl, r, bg, 10.0, border, 1.0)
	// Clean 18px checkbox circle on the left.
	cx := r.x + 22.0
	cy := r.y + r.h * 0.5
	cr := Rect{cx - 9, cy - 9, 18, 18}
	if checked {
		draw_rect(dl, cr, th.primary_bg, 9.0)
		draw_check_icon(dl, cx, cy, th.primary_fg)
	} else {
		draw_rect(dl, cr, Color{0, 0, 0, 0}, 9.0, th.border_strong, 1.2)
	}
	tx := r.x + 42.0
	tw := max(40.0, r.w - 56.0)
	draw_text_ellipsized(dl, title, tx, Rect{tx, r.y + 11, tw, 18}, tw, 13.5, th.text, .Medium)
	_ = draw_text_wrapped(dl, sub, tx, r.y + 32, tw, 12.0, 16.5, th.text_muted, .Regular)
}

cua_onboarding_draw :: proc(app: ^App_State, dl: ^Draw_List, width, height, sc: f32, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (anim: bool) {
	ob := &g_cua_ob
	if !ob.open do return false
	loc := app.locale

	if ob.copied_url_t > 0 {
		ob.copied_url_t = max(0, ob.copied_url_t - dt)
		anim = true
	}

	// Live background polling while visible.
	if !ob.sim {
		if ob.step == .Browser {
			if !ob.browser_prepped && len(cua_ob_selected_browser(ob)) > 0 {
				ob.browser_prepped = true
				bext_trigger_setup_silent()
			}
			bext_poll(false)
			if g_bext.status == .Connected {
				ob.step = cua_ob_next_step(.Browser, ob.want_browser, ob.want_desktop, true, ob.ax == .Granted, ob.sr == .Granted)
				if ob.step == .Ready do cua_ob_clear_resume()
				diri_os_activate_app()
			}
		} else if ob.step == .Accessibility || ob.step == .Screen_Recording {
			cua_ob_poll_perms_if_due(ob, false)
		}
	}

	ob.dlg_r = cua_ob_rect(width, height)
	behavior_set_overlay_bounds(&app.beh, ID_CUA_ONBOARDING_MODAL, ob.dlg_r)

	ob.close_r, ob.primary_r, ob.secondary_r, ob.tertiary_r = {}, {}, {}, {}
	ob.opt_browser_r, ob.opt_desktop_r = {}, {}
	ob.browser_chip_n = 0

	draw_rect(dl, Rect{0, 0, width, height}, th.backdrop)
	dr := rect_scale_center(ob.dlg_r, sc)
	draw_surface(dl, dr, 5, 16.0, th, 3)
	old_clip := clip_push(dl, dr)
	defer dl.clip = old_clip

	pad: f32 = 28.0
	x := dr.x + pad
	w := dr.w - pad * 2
	y := dr.y + 26.0

	// Top-right close icon
	ob.close_r = Rect{dr.x + dr.w - 42, dr.y + 16, 28, 28}
	chov := live && rect_contains(ob.close_r, mx, my)
	if chov do draw_rect(dl, ob.close_r, th.hover_fill, 14.0)
	draw_ui_icon(dl, .X_Close, ob.close_r.x + 14, ob.close_r.y + 14, 13.0, chov ? th.text : th.text_muted)

	// Quiet step count only when >1 setup step is active (e.g. "1 of 3")
	if step_cur, step_tot := cua_ob_step_progress(ob); step_tot > 1 && step_cur > 0 {
		draw_text_ellipsized(dl, fmt.tprintf(ob_t(loc, .Step_Of), step_cur, step_tot), x, Rect{x, y - 2, w - 36, 16}, w - 36, 11.5, th.text_muted, .Regular)
		y += 20.0
	}

	primary_lbl := ""
	secondary_lbl := ""
	primary_disabled := false

	switch ob.step {
	case .Move:
		draw_text_ellipsized(dl, ob_t(loc, .Move_Title), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
		y += 32.0
		body_k := Ob_Str.Move_Body_General
		#partial switch ob.bundle_loc {
		case .Disk_Image: body_k = .Move_Body_Dmg
		case .Downloads:  body_k = .Move_Body_Downloads
		case .Desktop:    body_k = .Move_Body_Desktop
		}
		y += draw_text_wrapped(dl, ob_t(loc, body_k), x, y, w, 13.5, 20.0, th.text_secondary, .Regular)
		if ob.err_len > 0 {
			y += 12.0
			y += draw_text_wrapped(dl, string(ob.err_buf[:ob.err_len]), x, y, w, 12.5, 18.0, rgba_hex(0xEF4444), .Regular)
		}
		primary_lbl = ob.moving ? ob_t(loc, .Moving) : ob_t(loc, .Move_Primary)
		primary_disabled = ob.moving
		secondary_lbl = ob_t(loc, .Not_Now)

	case .Intro:
		draw_text_ellipsized(dl, ob_t(loc, .Intro_Title), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
		y += 30.0
		y += draw_text_wrapped(dl, ob_t(loc, .Intro_Body), x, y, w, 13.5, 19.5, th.text_secondary, .Regular) + 16.0

		// Three calm trust lines — plain typography, no cards, no emojis.
		for k in ([3]Ob_Str{.Trust_Bg, .Trust_Ask, .Trust_Stop}) {
			draw_rect(dl, Rect{x + 2, y + 7, 4, 4}, th.text_muted, 2.0)
			y += draw_text_wrapped(dl, ob_t(loc, k), x + 14, y, w - 14, 12.5, 17.5, th.text_muted, .Regular) + 6.0
		}
		y += 12.0

		// Scope choice: Browser vs Mac apps.
		ob.opt_browser_r = Rect{x, y, w, 72}
		cua_ob_draw_check_row(dl, ob.opt_browser_r, ob_t(loc, .Scope_Browser), ob_t(loc, .Scope_Browser_Sub), ob.want_browser, live && rect_contains(ob.opt_browser_r, mx, my), th)
		y += 80.0
		ob.opt_desktop_r = Rect{x, y, w, 72}
		cua_ob_draw_check_row(dl, ob.opt_desktop_r, ob_t(loc, .Scope_Desktop), ob_t(loc, .Scope_Desktop_Sub), ob.want_desktop, live && rect_contains(ob.opt_desktop_r, mx, my), th)

		primary_lbl = ob_t(loc, .Continue)
		primary_disabled = !ob.want_browser && !ob.want_desktop
		secondary_lbl = ob_t(loc, .Not_Now)

	case .Browser:
		br := cua_ob_selected_browser(ob)
		cws := bext_cws_url()
		def_br := bext_default_browser()
		if len(br) == 0 {
			// Safari-only / no Chromium browser installed
			draw_text_ellipsized(dl, ob_t(loc, .Br_None_Title), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
			y += 32.0
			y += draw_text_wrapped(dl, ob_t(loc, .Br_None_Body), x, y, w, 13.5, 20.0, th.text_secondary, .Regular)
			primary_lbl = ob_t(loc, .Br_Download_Chrome)
			secondary_lbl = ob_t(loc, .Br_Skip)
		} else {
			title := fmt.tprintf(ob_t(loc, .Br_Title), br)
			draw_text_ellipsized(dl, title, x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
			y += 30.0
			if len(def_br) > 0 && def_br == "Safari" {
				y += draw_text_wrapped(dl, fmt.tprintf(ob_t(loc, .Br_Safari_Note), br), x, y, w, 12.5, 18.0, th.text_muted, .Regular) + 10.0
			}
			// If more than one Chromium browser is installed, show a compact quiet switcher row.
			if g_bext.installed_n > 1 {
				cx := x
				cnt := min(g_bext.installed_n, len(ob.browser_chip_r))
				ob.browser_chip_n = cnt
				for i in 0 ..< cnt {
					bn := bext_installed_name(i)
					cw := measure_text(bn, 12.0, .Regular) + 20.0
					if cx + cw > x + w do break
					cr := Rect{cx, y, cw, 26}
					ob.browser_chip_r[i] = cr
					sel := bn == br
					hov := live && rect_contains(cr, mx, my)
					bg := sel ? th.active_fill : (hov ? th.hover_fill : Color{0, 0, 0, 0})
					draw_rect(dl, cr, bg, 13.0, sel ? th.border_strong : th.border, 1.0)
					draw_text_center(dl, bn, cr, 12.0, sel ? th.text : th.text_secondary, .Regular)
					cx += cw + 6.0
				}
				y += 36.0
			}

			if len(cws) > 0 {
				y += draw_text_wrapped(dl, ob_t(loc, .Br_Cws_Body), x, y, w, 13.5, 20.0, th.text_secondary, .Regular) + 16.0
				primary_lbl = ob.browser_opened ? fmt.tprintf(ob_t(loc, .Br_Waiting), br) : ob_t(loc, .Br_Cws_Btn)
			} else {
				y += draw_text_wrapped(dl, fmt.tprintf(ob_t(loc, .Br_Unpacked_Body), br), x, y, w, 13.5, 19.5, th.text_secondary, .Regular) + 14.0
				for k in ([3]Ob_Str{.Br_Step_1, .Br_Step_2, .Br_Step_3}) {
					y += draw_text_wrapped(dl, ob_t(loc, k), x, y, w, 13.0, 19.0, th.text, .Regular) + 6.0
				}
				y += 8.0
				url := bext_ext_url()
				if len(url) == 0 do url = "chrome://extensions"
				copy_lbl := ob.copied_url_t > 0 ? ob_t(loc, .Br_Copied) : fmt.tprintf(ob_t(loc, .Br_Copy_Url), url)
				cw := measure_text(copy_lbl, 12.0, .Regular) + 20.0
				ob.tertiary_r = Rect{x - 10, y, cw, 26}
				draw_ff_button(dl, ob.tertiary_r, copy_lbl, .Ghost, th, .Compact, live && rect_contains(ob.tertiary_r, mx, my), false, false)
				primary_lbl = ob.browser_opened ? ob_t(loc, .Br_Open_Again) : fmt.tprintf(ob_t(loc, .Br_Open_Btn), br)
			}
			if ob.browser_opened && g_bext.status != .Connected {
				y += 34.0
				draw_text_ellipsized(dl, fmt.tprintf(ob_t(loc, .Br_Waiting), br), x, Rect{x, y, w, 18}, w, 12.5, th.text_muted, .Regular)
			}
			secondary_lbl = ob_t(loc, .Br_Skip)
		}

	case .Accessibility:
		draw_text_ellipsized(dl, ob_t(loc, .Ax_Title), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
		y += 32.0
		y += draw_text_wrapped(dl, ob_t(loc, .Ax_Body), x, y, w, 13.5, 20.0, th.text_secondary, .Regular)
		if ob.ax_opened && ob.ax != .Granted {
			y += 16.0
			draw_text_ellipsized(dl, ob_t(loc, .Ax_Waiting), x, Rect{x, y, w, 18}, w, 12.5, th.text_muted, .Regular)
			lbl := ob_t(loc, .Open_Settings_Again)
			lw := measure_text(lbl, 12.0, .Regular) + 20.0
			ob.tertiary_r = Rect{x - 10, y + 22, lw, 26}
			draw_ff_button(dl, ob.tertiary_r, lbl, .Ghost, th, .Compact, live && rect_contains(ob.tertiary_r, mx, my), false, false)
		}
		primary_lbl = ob_t(loc, .Ax_Btn)
		secondary_lbl = ob.entry == .Full ? ob_t(loc, .Back) : ob_t(loc, .Not_Now)

	case .Screen_Recording:
		draw_text_ellipsized(dl, ob_t(loc, .Sr_Title), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
		y += 32.0
		y += draw_text_wrapped(dl, ob_t(loc, .Sr_Body), x, y, w, 13.5, 20.0, th.text_secondary, .Regular)
		if ob.sr_opened && ob.sr != .Granted {
			y += 16.0
			draw_text_ellipsized(dl, ob_t(loc, .Sr_Waiting), x, Rect{x, y, w, 18}, w, 12.5, th.text_muted, .Regular)
			lbl := ob_t(loc, .Open_Settings_Again)
			lw := measure_text(lbl, 12.0, .Regular) + 20.0
			ob.tertiary_r = Rect{x - 10, y + 22, lw, 26}
			draw_ff_button(dl, ob.tertiary_r, lbl, .Ghost, th, .Compact, live && rect_contains(ob.tertiary_r, mx, my), false, false)
		}
		primary_lbl = ob_t(loc, .Sr_Btn)
		secondary_lbl = ob.entry == .Full ? ob_t(loc, .Back) : ob_t(loc, .Not_Now)

	case .Ready:
		draw_text_ellipsized(dl, ob_t(loc, .Ready_Title), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
		y += 30.0
		y += draw_text_wrapped(dl, ob_t(loc, .Ready_Body), x, y, w, 13.5, 20.0, th.text_secondary, .Regular) + 20.0

		draw_ready_row :: proc(dl: ^Draw_List, x, y, w: f32, label, val: string, th: ^Theme) {
			draw_check_icon(dl, x + 8, y + 11, th.text)
			draw_text_ellipsized(dl, label, x + 24, Rect{x + 24, y + 1, w - 120, 20}, w - 120, 13.5, th.text, .Regular)
			draw_text_right(dl, val, Rect{x, y + 2, w, 18}, 0, 12.5, th.text_muted, .Regular)
		}
		if ob.want_browser && g_bext.status == .Connected {
			bn := bext_browser()
			val := len(bn) > 0 ? fmt.tprintf("%s (%s)", ob_t(loc, .Ready_Connected), bn) : ob_t(loc, .Ready_Connected)
			draw_ready_row(dl, x, y, w, ob_t(loc, .Ready_Browser), val, th)
			y += 34.0
		}
		if ob.want_desktop && ob.ax == .Granted && ob.sr == .Granted {
			if ob.want_browser && g_bext.status == .Connected {
				draw_rect(dl, Rect{x, y - 6, w, 1}, th.border)
				y += 4.0
			}
			draw_ready_row(dl, x, y, w, ob_t(loc, .Ready_Desktop), ob_t(loc, .Ready_Allowed), th)
			y += 34.0
		}
		primary_lbl = ob_t(loc, .Done)
		secondary_lbl = ob_t(loc, .Try_Test)
	}

	// Footer: quiet secondary on the left, one primary pill on the right.
	fy := dr.y + dr.h - 56.0
	draw_rect(dl, Rect{dr.x, fy - 14, dr.w, 1}, th.border)
	if len(secondary_lbl) > 0 {
		sw := measure_text(secondary_lbl, 13.0, .Regular) + 24.0
		ob.secondary_r = Rect{x - 8, fy, sw, 34}
		draw_ff_button(dl, ob.secondary_r, secondary_lbl, .Ghost, th, .Default, live && rect_contains(ob.secondary_r, mx, my), false, false)
	}
	if len(primary_lbl) > 0 {
		pw := max(f32(104.0), measure_text(primary_lbl, 13.0, .Medium) + 32.0)
		ob.primary_r = Rect{dr.x + dr.w - pad - pw, fy, pw, 34}
		variant := primary_disabled ? Button_Variant.Secondary : Button_Variant.Primary
		draw_ff_button(dl, ob.primary_r, primary_lbl, variant, th, .Default, !primary_disabled && live && rect_contains(ob.primary_r, mx, my), false, false)
	}
	return anim
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_cua_onboarding_strings_complete :: proc(t: ^testing.T) {
	for l in Locale do for s in Ob_Str do testing.expect(t, len(ob_t(l, s)) > 0)
}

@(test)
test_cua_onboarding_bundle_classification :: proc(t: ^testing.T) {
	testing.expect_value(t, cua_ob_classify_bundle_path("/Applications/Diri.app", "/Users/sam"), Cua_Ob_Bundle_Loc.Ok)
	testing.expect_value(t, cua_ob_classify_bundle_path("/Users/sam/Applications/Diri.app", "/Users/sam"), Cua_Ob_Bundle_Loc.Ok)
	testing.expect_value(t, cua_ob_classify_bundle_path("/Users/sam/code/diri/build/Diri Odin.app", "/Users/sam"), Cua_Ob_Bundle_Loc.Ok)
	testing.expect_value(t, cua_ob_classify_bundle_path("/Volumes/Diri/Diri.app", "/Users/sam"), Cua_Ob_Bundle_Loc.Disk_Image)
	testing.expect_value(t, cua_ob_classify_bundle_path("/private/var/folders/xx/T/AppTranslocation/ABC/d/Diri.app", "/Users/sam"), Cua_Ob_Bundle_Loc.Translocated)
	testing.expect_value(t, cua_ob_classify_bundle_path("/Users/sam/Downloads/Diri.app", "/Users/sam"), Cua_Ob_Bundle_Loc.Downloads)
	testing.expect_value(t, cua_ob_classify_bundle_path("/Users/sam/Desktop/Diri.app", "/Users/sam"), Cua_Ob_Bundle_Loc.Desktop)
	testing.expect_value(t, cua_ob_classify_bundle_path("/usr/local/bin/diri-odin", "/Users/sam"), Cua_Ob_Bundle_Loc.Ok)
}

@(test)
test_cua_onboarding_step_transitions :: proc(t: ^testing.T) {
	// Browser-only skips macOS permissions completely.
	testing.expect_value(t, cua_ob_next_step(.Intro, true, false, false, false, false), Cua_Ob_Step.Browser)
	testing.expect_value(t, cua_ob_next_step(.Browser, true, false, true, false, false), Cua_Ob_Step.Ready)
	// Browser already connected -> goes straight to Accessibility if desktop wanted.
	testing.expect_value(t, cua_ob_next_step(.Intro, true, true, true, false, false), Cua_Ob_Step.Accessibility)
	// Accessibility always precedes Screen Recording.
	testing.expect_value(t, cua_ob_next_step(.Accessibility, true, true, true, true, false), Cua_Ob_Step.Screen_Recording)
	testing.expect_value(t, cua_ob_next_step(.Screen_Recording, true, true, true, true, true), Cua_Ob_Step.Ready)
	// Everything already granted -> straight to Ready.
	testing.expect_value(t, cua_ob_next_step(.Intro, true, true, true, true, true), Cua_Ob_Step.Ready)
}

@(test)
test_cua_onboarding_resume_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p := fmt.tprintf("%s/test-cua-ob-%d.json", diri_data_dir(context.temp_allocator), os.get_pid())
	defer _ = os.remove(p)
	want := Cua_Ob_Resume{active = true, step = .Screen_Recording, want_browser = true, want_desktop = true}
	testing.expect(t, cua_ob_save_resume_at(p, want))
	got, ok := cua_ob_load_resume_at(p)
	testing.expect(t, ok)
	testing.expect_value(t, got.step, Cua_Ob_Step.Screen_Recording)
	testing.expect(t, got.want_browser && got.want_desktop)
}

@(test)
test_tcc_folder_protection :: proc(t: ^testing.T) {
	testing.expect(t, path_is_tcc_protected("/Users/sam/Desktop", "/Users/sam"))
	testing.expect(t, path_is_tcc_protected("/Users/sam/Desktop/proj", "/Users/sam"))
	testing.expect(t, path_is_tcc_protected("/Users/sam/Documents/notes", "/Users/sam"))
	testing.expect(t, path_is_tcc_protected("/Users/sam/Downloads/archive", "/Users/sam"))
	testing.expect(t, path_is_tcc_protected("/Users/sam/Library/Mobile Documents/iCloud", "/Users/sam"))
	testing.expect(t, !path_is_tcc_protected("/Users/sam/code/diri", "/Users/sam"))
	testing.expect(t, !path_is_tcc_protected("/Users/sam/Desktop2/proj", "/Users/sam"))
	testing.expect(t, folder_walk_skip("Desktop"))
	testing.expect(t, folder_walk_skip("Documents"))
	testing.expect(t, folder_walk_skip("Downloads"))
	testing.expect(t, !folder_walk_skip("code"))
}
