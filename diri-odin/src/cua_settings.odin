package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Settings › Computer use: what macOS lets agents do, and the person's browser (state in
// cua_ask.odin). diri-cua answers for macOS: everything the app and the daemon start counts as
// Diri there, and a process that just started sees a permission the running app does not see yet.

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
	Mute_Device_Hub,
	Mute_Device_Hub_Why,
	Not_In_Build,
	Desktop_Apps,
	Desktop_Apps_Why,
	Desktop_View_Only,
	Desktop_No_Screen,
	Desktop_Unavailable,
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
		.Mute_Device_Hub = "Mute Device Hub audio", .Mute_Device_Hub_Why = "Silence mirrored iPhone sound without muting your Mac",
		.Not_In_Build = "Computer use isn't included in this build.",
		.Desktop_Apps = "Desktop apps",
		.Desktop_Apps_Why = "Lets agents see and use apps on this computer",
		.Desktop_View_Only = "Agents can see windows, but can't click or type on this desktop",
		.Desktop_No_Screen = "Agents can't see app windows on this desktop",
		.Desktop_Unavailable = "Agents can't see or control app windows on this desktop",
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
		.Mute_Device_Hub = "Silenciar audio de Device Hub", .Mute_Device_Hub_Why = "Silencia el iPhone reflejado sin silenciar tu Mac",
		.Not_In_Build = "El uso del ordenador no está incluido en esta compilación.",
		.Desktop_Apps = "Apps de escritorio",
		.Desktop_Apps_Why = "Permite a los agentes ver y usar apps en este equipo",
		.Desktop_View_Only = "Los agentes pueden ver ventanas, pero no hacer clic ni escribir en este escritorio",
		.Desktop_No_Screen = "Los agentes no pueden ver las ventanas de las apps en este escritorio",
		.Desktop_Unavailable = "Los agentes no pueden ver ni controlar las ventanas de las apps en este escritorio",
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
		.Mute_Device_Hub = "静音 Device Hub 音频", .Mute_Device_Hub_Why = "静音镜像 iPhone 的声音，不影响 Mac 其他音频",
		.Not_In_Build = "此版本未包含电脑操作功能。",
		.Desktop_Apps = "桌面应用",
		.Desktop_Apps_Why = "让智能体查看和使用这台电脑上的应用",
		.Desktop_View_Only = "智能体可以看到窗口，但无法在此桌面上点击或输入",
		.Desktop_No_Screen = "智能体无法在此桌面上查看应用窗口",
		.Desktop_Unavailable = "智能体无法在此桌面上查看或控制应用窗口",
	}
	ja := [Cstr]string{
		.Helper = "未インストール",
		.Ax = "アクセシビリティ", .Ax_Why = "エージェントが Mac アプリでクリックや入力を行えるようにします",
		.Sr = "画面収録", .Sr_Why = "エージェントが Mac アプリのウィンドウを見られるようにします",
		.Allow = "許可", .Allowed = "許可済み",
		.Browser = "ブラウザ", .Browser_Why = "サインイン済みのサイトをエージェントが使えるようにします",
		.Set_Up = "設定", .Setting_Up = "設定中…",
		.Load = "%s で Diri 拡張機能を読み込む", .Your_Browser = "ブラウザ",
		.Open_Again = "もう一度開く", .Connected = "接続済み",
		.Guided_Title = "ガイド付きセットアップ", .Guided_Why = "ブラウザ、Mac アプリ、またはその両方へのアクセスを選択します", .Guided_Btn = "セットアップを開始",
		.Reflex = "Reflex", .Reflex_Why = "画面上のアイコンやキャンバスをエージェントが操作できるようにします",
		.Install = "インストール", .Update = "アップデート", .Installing = "インストール中…", .Ready = "準備完了",
		.Mute_Device_Hub = "Device Hub の音声をミュート", .Mute_Device_Hub_Why = "Mac 本体をミュートせずにミラーリング中の iPhone の音声だけを消音します",
		.Not_In_Build = "このビルドにはコンピューター操作が含まれていません。",
		.Desktop_Apps = "デスクトップアプリ",
		.Desktop_Apps_Why = "エージェントがこのコンピューター上のアプリを見て使えるようにします",
		.Desktop_View_Only = "エージェントはウィンドウを見られますが、このデスクトップではクリックや入力ができません",
		.Desktop_No_Screen = "このデスクトップでは、エージェントがアプリのウィンドウを見られません",
		.Desktop_Unavailable = "このデスクトップでは、エージェントがアプリのウィンドウを見たり操作したりできません",
	}
	ko := [Cstr]string{
		.Helper = "설치되지 않음",
		.Ax = "손쉬운 사용", .Ax_Why = "에이전트가 Mac 앱에서 클릭하고 입력할 수 있게 합니다",
		.Sr = "화면 기록", .Sr_Why = "에이전트가 Mac 앱 창을 볼 수 있게 합니다",
		.Allow = "허용", .Allowed = "허용됨",
		.Browser = "브라우저", .Browser_Why = "로그인된 사이트를 에이전트가 사용할 수 있게 합니다",
		.Set_Up = "설정", .Setting_Up = "설정 중…",
		.Load = "%s에서 Diri 확장 프로그램 불러오기", .Your_Browser = "브라우저",
		.Open_Again = "다시 열기", .Connected = "연결됨",
		.Guided_Title = "안내 설정", .Guided_Why = "브라우저 접근, Mac 앱 접근 또는 둘 다 선택합니다", .Guided_Btn = "설정 시작",
		.Reflex = "Reflex", .Reflex_Why = "에이전트가 화면의 아이콘과 캔버스를 정확히 가리킬 수 있게 합니다",
		.Install = "설치", .Update = "업데이트", .Installing = "설치 중…", .Ready = "준비됨",
		.Mute_Device_Hub = "Device Hub 오디오 음소거", .Mute_Device_Hub_Why = "Mac 소리를 끄지 않고 미러링된 iPhone 소리만 음소거합니다",
		.Not_In_Build = "이 빌드에는 컴퓨터 사용 기능이 포함되어 있지 않습니다.",
		.Desktop_Apps = "데스크톱 앱",
		.Desktop_Apps_Why = "에이전트가 이 컴퓨터의 앱을 보고 사용할 수 있게 합니다",
		.Desktop_View_Only = "에이전트가 창을 볼 수는 있지만 이 데스크톱에서 클릭하거나 입력할 수 없습니다",
		.Desktop_No_Screen = "에이전트가 이 데스크톱에서 앱 창을 볼 수 없습니다",
		.Desktop_Unavailable = "에이전트가 이 데스크톱에서 앱 창을 보거나 제어할 수 없습니다",
	}
	switch loc {
	case .EN: return en[s]
	case .ES: return es[s]
	case .ZH: return zh[s]
	case .JA: return ja[s]
	case .KO: return ko[s]
	}
	return ""
}

Cua_Settings_View :: struct {
	ax, sr:     Permission_Grant,
	looking:    bool,
	looked_at:  time.Tick,
	last_draw:  time.Tick,
	install_r, guided_r, ax_r, sr_r, browser_r, reflex_r, mute_dh_r: Rect,
}

CUA_DEVICE_HUB_BUNDLE_ID :: "com.apple.dt.Devices"
CUA_SETTINGS_JSON_VERSION :: 1

Cua_Audio_Mute_State :: struct {
	loaded:         bool,
	muted:          bool,
	last_mtime_ns:  i64,
	last_sync_tick: time.Tick,
	err_buf:        [256]u8,
	err_len:        int,
}

g_cua_set: Cua_Settings_View
g_cua_audio_mute: Cua_Audio_Mute_State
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

// ── Shared CUA settings (`~/.diri-odin/cua-settings.json`) & Device Hub mute ─

cua_device_hub_settings_path :: proc(allocator := context.temp_allocator) -> string {
	if env := strings.trim_space(os.get_env("DIRI_CUA_SETTINGS_PATH", context.temp_allocator)); len(env) > 0 {
		return strings.clone(env, allocator)
	}
	dir := diri_data_dir(context.temp_allocator)
	if len(dir) == 0 do return ""
	return fmt.aprintf("%s/cua-settings.json", dir, allocator = allocator)
}

cua_device_hub_mute_load_path :: proc(path: string) -> (muted: bool, mtime_ns: i64, exists: bool) {
	if len(path) == 0 do return false, 0, false
	lst, lerr := os.lstat(path, context.temp_allocator)
	if lerr != nil || lst.type != .Regular do return false, 0, false
	mtime_ns = time.to_unix_nanoseconds(lst.modification_time)
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(data) == 0 do return false, mtime_ns, true
	val, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return false, mtime_ns, true
	defer json.destroy_value(val, context.temp_allocator)
	obj, ok := val.(json.Object)
	if !ok do return false, mtime_ns, true
	if v, has := obj["mute_device_hub_audio"]; has {
		if b, is_b := v.(json.Boolean); is_b do return b, mtime_ns, true
	}
	return false, mtime_ns, true
}

cua_device_hub_mute_save_path :: proc(path: string, muted: bool) -> bool {
	if len(path) == 0 do return false
	if lst, lerr := os.lstat(path, context.temp_allocator); lerr == nil && lst.type == .Symlink {
		return false
	}
	if slash := strings.last_index_any(path, "/\\"); slash > 0 {
		dir := path[:slash]
		if dl, derr := os.lstat(dir, context.temp_allocator); derr == nil && dl.type == .Symlink {
			return false
		}
		if !os.is_dir(dir) {
			_ = os.make_directory_all(dir, os.perm_number(0o700))
		}
		when ODIN_OS != .Windows {
			_ = os.chmod(dir, os.perm_number(0o700))
		}
	}

	extra_keys := make([dynamic]string, 0, 4, context.temp_allocator)
	extra_vals := make([dynamic]string, 0, 4, context.temp_allocator)
	if raw, rerr := os.read_entire_file_from_path(path, context.temp_allocator); rerr == nil && len(raw) > 0 {
		if val, perr := json.parse(raw, allocator = context.temp_allocator); perr == .None {
			defer json.destroy_value(val, context.temp_allocator)
			if obj, ok := val.(json.Object); ok {
				for k, v in obj {
					if k == "version" || k == "mute_device_hub_audio" do continue
					if enc, merr := json.marshal(v, allocator = context.temp_allocator); merr == nil {
						append(&extra_keys, strings.clone(k, context.temp_allocator))
						append(&extra_vals, string(enc))
					}
				}
			}
		}
	}

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	fmt.sbprintf(&sb, "{{\"version\":%d,\"mute_device_hub_audio\":%s",
		CUA_SETTINGS_JSON_VERSION,
		muted ? "true" : "false",
	)
	for i in 0 ..< len(extra_keys) {
		strings.write_byte(&sb, ',')
		json_write_str(&sb, extra_keys[i])
		strings.write_byte(&sb, ':')
		strings.write_string(&sb, extra_vals[i])
	}
	strings.write_string(&sb, "}\n")
	payload := strings.to_string(sb)

	tmp := fmt.tprintf("%s.tmp.%d", path, os.get_pid())
	if werr := os.write_entire_file(tmp, transmute([]u8)payload); werr != nil {
		return false
	}
	when ODIN_OS != .Windows {
		_ = os.chmod(tmp, os.perm_number(0o600))
	}
	if rerr := os.rename(tmp, path); rerr != nil {
		_ = os.remove(tmp)
		return false
	}
	when ODIN_OS != .Windows {
		_ = os.chmod(path, os.perm_number(0o600))
	}
	return true
}

@(private = "file")
cua_audio_mute_set_err :: proc(msg: string) {
	n := min(len(msg), len(g_cua_audio_mute.err_buf))
	if n > 0 do copy(g_cua_audio_mute.err_buf[:n], msg[:n])
	g_cua_audio_mute.err_len = n
}

cua_device_hub_mute_error :: proc() -> string {
	if g_cua_audio_mute.err_len <= 0 do return ""
	return string(g_cua_audio_mute.err_buf[:g_cua_audio_mute.err_len])
}

cua_device_hub_is_muted :: proc() -> bool {
	return g_cua_audio_mute.muted
}

cua_device_hub_mute_apply_os :: proc(muted: bool) -> bool {
	when HAS_DEVICE_HUB_MUTE {
		ebuf: [256]u8
		ok := diri_os_set_bundle_audio_muted(CUA_DEVICE_HUB_BUNDLE_ID, muted, &ebuf[0], i32(len(ebuf)))
		if !ok {
			elen := 0
			for elen < len(ebuf) && ebuf[elen] != 0 do elen += 1
			msg := elen > 0 ? string(ebuf[:elen]) : "Could not change Device Hub audio."
			cua_audio_mute_set_err(msg)
			return false
		}
		g_cua_audio_mute.err_len = 0
		return true
	} else {
		g_cua_audio_mute.err_len = 0
		return true
	}
}

cua_device_hub_mute_init :: proc() {
	when !HAS_DEVICE_HUB_MUTE do return
	p := cua_device_hub_settings_path(context.temp_allocator)
	muted, mtime, _ := cua_device_hub_mute_load_path(p)
	g_cua_audio_mute.loaded = true
	g_cua_audio_mute.muted = muted
	g_cua_audio_mute.last_mtime_ns = mtime
	g_cua_audio_mute.last_sync_tick = time.tick_now()
	g_cua_audio_mute.err_len = 0
	if muted {
		if !cua_device_hub_mute_apply_os(true) {
			g_cua_audio_mute.muted = false
		}
	}
}

cua_device_hub_mute_sync_disk :: proc(force := false) {
	when !HAS_DEVICE_HUB_MUTE do return
	if !force && g_cua_audio_mute.loaded && time.duration_milliseconds(time.tick_since(g_cua_audio_mute.last_sync_tick)) < 1200.0 {
		return
	}
	g_cua_audio_mute.last_sync_tick = time.tick_now()
	p := cua_device_hub_settings_path(context.temp_allocator)
	if len(p) == 0 do return
	lst, lerr := os.lstat(p, context.temp_allocator)
	if lerr != nil || lst.type != .Regular {
		if !g_cua_audio_mute.loaded {
			g_cua_audio_mute.loaded = true
			g_cua_audio_mute.muted = false
			g_cua_audio_mute.last_mtime_ns = 0
		}
		return
	}
	mtime := time.to_unix_nanoseconds(lst.modification_time)
	if g_cua_audio_mute.loaded && mtime == g_cua_audio_mute.last_mtime_ns do return
	muted, _, _ := cua_device_hub_mute_load_path(p)
	prev := g_cua_audio_mute.muted
	was_loaded := g_cua_audio_mute.loaded
	g_cua_audio_mute.loaded = true
	g_cua_audio_mute.last_mtime_ns = mtime
	g_cua_audio_mute.muted = muted
	if !was_loaded {
		if muted && !cua_device_hub_mute_apply_os(true) {
			g_cua_audio_mute.muted = false
		}
	} else if muted != prev {
		if !cua_device_hub_mute_apply_os(muted) {
			g_cua_audio_mute.muted = prev
		}
	}
}

cua_device_hub_mute_set :: proc(muted: bool, apply_os := true) -> bool {
	if apply_os {
		if !cua_device_hub_mute_apply_os(muted) {
			return false
		}
	} else {
		g_cua_audio_mute.err_len = 0
	}
	g_cua_audio_mute.loaded = true
	g_cua_audio_mute.muted = muted
	p := cua_device_hub_settings_path(context.temp_allocator)
	_ = cua_device_hub_mute_save_path(p, muted)
	if lst, lerr := os.lstat(p, context.temp_allocator); lerr == nil {
		g_cua_audio_mute.last_mtime_ns = time.to_unix_nanoseconds(lst.modification_time)
	}
	g_cua_audio_mute.last_sync_tick = time.tick_now()
	return true
}

cua_device_hub_mute_toggle :: proc() -> bool {
	return cua_device_hub_mute_set(!g_cua_audio_mute.muted, true)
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

// The page just opened: look. On macOS, while something is off, look again every two seconds so
// allowing it in System Settings shows here. On Linux nothing changes while the page is open.
@(private = "file")
look_if_due :: proc(v: ^Cua_Settings_View, opened: bool) {
	if v.looking do return
	when ODIN_OS != .Darwin {
		if !opened do return
	} else {
		if !opened {
			if v.ax == .Granted && v.sr == .Granted do return
			if left := CUA_SET_LOOK_MS - time.duration_milliseconds(time.tick_since(v.looked_at)); left > 0 {
				diri_os_request_render_after(left + 10)
				return
			}
		}
	}
	v.looking = true
	diri_os_dispatch_async_bg(look_work, look_done, nil)
}

// What the Linux desktop apps row says for a given `check_permissions` result:
// accessibility = windows can be listed and driven; screen_recording = windows can be captured.
linux_apps_row :: proc(ax, sr: Permission_Grant, loc: Locale) -> (line, value: string) {
	if ax == .Unknown || sr == .Unknown {
		return cstr(loc, .Desktop_Apps_Why), ""
	}
	if ax == .Granted && sr == .Granted {
		return cstr(loc, .Desktop_Apps_Why), cstr(loc, .Ready)
	}
	if ax == .Denied && sr == .Granted {
		return cstr(loc, .Desktop_View_Only), ""
	}
	if ax == .Granted && sr == .Denied {
		return cstr(loc, .Desktop_No_Screen), ""
	}
	return cstr(loc, .Desktop_Unavailable), ""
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
	y := pane.y + 72 - scroll_shown(sa)
	v.install_r, v.guided_r, v.ax_r, v.sr_r, v.browser_r, v.reflex_r, v.mute_dh_r = {}, {}, {}, {}, {}, {}, {}

	when ODIN_OS == .Darwin {
		if button := settings_cua_action(app); len(button) > 0 {
			line, col := tr(loc, .Tip_Computer_Use), th.text_muted
			if err := computer_use_error(&app.computer_use); app.computer_use.status == .Error && len(err) > 0 do line, col = err, rgba_hex(0xEF4444)
			v.install_r = row(dl, x, y, w, cstr(loc, .Helper), line, "", button, col, th, mx, my, live)
			cua_skills_settings_hide()
			return
		}
	} else {
		if app.computer_use.status != .Ready {
			_ = draw_text_wrapped(dl, cstr(loc, .Not_In_Build), x, y, w, 13.5, 20.0, th.text_muted, .Regular)
			cua_skills_settings_hide()
			return
		}
	}

	old_clip := dl.clip
	_ = clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)

	opened := v.last_draw == {} || time.duration_seconds(time.tick_since(v.last_draw)) > 2.5
	v.last_draw = time.tick_now()
	look_if_due(v, opened)
	cua_device_hub_mute_sync_disk(opened)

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

	// Guided setup only on macOS while nothing is set up (on Linux only the browser needs setting up,
	// and its row is first below).
	when ODIN_OS == .Darwin {
		nothing_ready := g_bext.status != .Connected && v.ax != .Granted && v.sr != .Granted
		if nothing_ready {
			v.guided_r = row(dl, x, y, w, cstr(loc, .Guided_Title), cstr(loc, .Guided_Why), "", cstr(loc, .Guided_Btn), th.text_muted, th, mx, my, live)
			line_at(dl, x, y, w, th)
			y += CUA_SET_PITCH
		}
	}

	// Browser first (works on every desktop, zero OS permissions or restarts needed).
	line, bvalue, bbutton, bad := browser_row(&g_bext, loc)
	v.browser_r = row(dl, x, y, w, cstr(loc, .Browser), line, bvalue, bbutton, bad ? rgba_hex(0xEF4444) : th.text_muted, th, mx, my, live && !g_bext.setting_up)
	line_at(dl, x, y, w, th)
	y += CUA_SET_PITCH

	when ODIN_OS == .Darwin {
		value, button := state(loc, v.ax)
		v.ax_r = row(dl, x, y, w, cstr(loc, .Ax), cstr(loc, .Ax_Why), value, button, th.text_muted, th, mx, my, live)
		line_at(dl, x, y, w, th)
		y += CUA_SET_PITCH
		value, button = state(loc, v.sr)
		v.sr_r = row(dl, x, y, w, cstr(loc, .Sr), cstr(loc, .Sr_Why), value, button, th.text_muted, th, mx, my, live)
	} else {
		aline, avalue := linux_apps_row(v.ax, v.sr, loc)
		_ = row(dl, x, y, w, cstr(loc, .Desktop_Apps), aline, avalue, "", th.text_muted, th, mx, my, live)
	}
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
	when HAS_DEVICE_HUB_MUTE {
		line_at(dl, x, y, w, th)
		y += CUA_SET_PITCH
		sw_r := Rect{x + w - 34.0, y + 11.0, 34.0, 20.0}
		v.mute_dh_r = sw_r
		merr := cua_device_hub_mute_error()
		mline := len(merr) > 0 ? merr : cstr(loc, .Mute_Device_Hub_Why)
		mcol := len(merr) > 0 ? rgba_hex(0xEF4444) : th.text_muted
		right := w - 50.0
		draw_text_ellipsized(dl, cstr(loc, .Mute_Device_Hub), x, Rect{x, y, right, 20}, right, 13.5, th.text, .Regular)
		draw_text_ellipsized(dl, mline, x, Rect{x, y + 21, right, 18}, right, 12.5, mcol, .Regular)
		draw_settings_switch(dl, sw_r, cua_device_hub_is_muted(), live && rect_contains(sw_r, mx, my), th)
	}
	y += CUA_SET_PITCH

	end := cua_skills_settings_draw(dl, x, y, w, loc, th, mx, my, live) // cua_skills_ui.odin
	dl.fade = old_fade
	dl.clip = old_clip
	sa.content_h = end - vp.y + scroll_shown(sa)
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
	case hit(v.mute_dh_r, x, y): _ = cua_device_hub_mute_toggle()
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

@(test)
test_cua_device_hub_mute_settings_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved_state := g_cua_audio_mute
	defer g_cua_audio_mute = saved_state

	path := fmt.tprintf("%s/diri-cua-dh-mute-test-%d.json", TEST_TMP, os.get_pid())
	_ = os.remove(path)
	defer _ = os.remove(path)

	prev_env, had_env := os.lookup_env("DIRI_CUA_SETTINGS_PATH", context.temp_allocator)
	_ = os.set_env("DIRI_CUA_SETTINGS_PATH", path)
	defer {
		if had_env do _ = os.set_env("DIRI_CUA_SETTINGS_PATH", prev_env)
		else do _ = os.unset_env("DIRI_CUA_SETTINGS_PATH")
	}

	g_cua_audio_mute = {}
	muted0, _, exists0 := cua_device_hub_mute_load_path(path)
	testing.expect(t, !muted0 && !exists0, "missing file defaults to unmuted")

	// Seed an unknown future key and confirm additive persistence preserves it.
	_ = os.write_entire_file(path, transmute([]u8)string(`{"version":1,"mute_device_hub_audio":false,"keep_me":"yes"}`))

	testing.expect(t, cua_device_hub_mute_set(true, apply_os = false), "enable mute")
	testing.expect(t, cua_device_hub_is_muted(), "in-memory state muted")

	muted1, _, exists1 := cua_device_hub_mute_load_path(path)
	testing.expect(t, exists1 && muted1, "persisted muted=true")

	raw, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect(t, rerr == nil && strings.contains(string(raw), `"keep_me":"yes"`), "unknown keys preserved")

	testing.expect(t, cua_device_hub_mute_set(false, apply_os = false), "disable mute")
	testing.expect(t, !cua_device_hub_is_muted(), "in-memory state unmuted")

	muted2, _, exists2 := cua_device_hub_mute_load_path(path)
	testing.expect(t, exists2 && !muted2, "persisted muted=false")
}

@(test)
test_cua_device_hub_bundle_mute_lifecycle :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		ebuf: [256]u8
		bid :: "com.diri.test.nonexistent.audio.bundle"
		defer _ = diri_os_set_bundle_audio_muted(bid, false, nil, 0)

		testing.expect(t, !diri_os_is_bundle_audio_muted(bid))
		ok_on := diri_os_set_bundle_audio_muted(bid, true, &ebuf[0], i32(len(ebuf)))
		testing.expect(t, ok_on, "enabling mute watcher for bundle must succeed")
		testing.expect(t, diri_os_is_bundle_audio_muted(bid))

		ok_off := diri_os_set_bundle_audio_muted(bid, false, &ebuf[0], i32(len(ebuf)))
		testing.expect(t, ok_off, "disabling mute watcher must succeed")
		testing.expect(t, !diri_os_is_bundle_audio_muted(bid))
	}
}

@(test)
test_cua_settings_device_hub_mute_render :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		saved_state := g_cua_audio_mute
		saved_view := g_cua_set
		defer {
			g_cua_audio_mute = saved_state
			g_cua_set = saved_view
		}

		path := fmt.tprintf("%s/diri-cua-dh-render-%d.json", TEST_TMP, os.get_pid())
		_ = os.remove(path)
		defer _ = os.remove(path)

		prev_env, had_env := os.lookup_env("DIRI_CUA_SETTINGS_PATH", context.temp_allocator)
		_ = os.set_env("DIRI_CUA_SETTINGS_PATH", path)
		defer {
			if had_env do _ = os.set_env("DIRI_CUA_SETTINGS_PATH", prev_env)
			else do _ = os.unset_env("DIRI_CUA_SETTINGS_PATH")
		}

		if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

		png_dir, has_png := os.lookup_env("DIRI_CUA_MUTE_PNG", context.allocator)
		defer if has_png do delete(png_dir)
		cap: i32
		quads := diri_os_headless_quad_buf(&cap)
		app_init()
		g_app.onboarding.active = false
		g_app.dark_mode = true
		g_app.computer_use.status = .Ready
		g_app.settings_tab = .Computer_Use
		g_app.settings_scroll.offset = 0
		g_cua_set.ax = .Granted
		g_cua_set.sr = .Granted
		g_cua_audio_mute = {}
		_ = cua_device_hub_mute_set(false, apply_os = false)
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
		defer for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)

		qc: i32
		bg: [4]f32
		dark: bool
		ime: [4]f32
		for _ in 0 ..< 8 {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, 1100, 760, 1.0 / 60, quads, cap, &qc, &bg, &dark, &ime)
		}
		testing.expect(t, g_cua_set.mute_dh_r.w == 34.0 && g_cua_set.mute_dh_r.h == 20.0, "Mute Device Hub switch rect must be rendered")
		if has_png {
			bg[3] = 1
			_ = diri_os_headless_render_png(fmt.ctprintf("%s/cua-mute-off-dark.png", png_dir), qc, 1100, 760, &bg[0])
		}

		_ = cua_device_hub_mute_set(true, apply_os = false)
		for _ in 0 ..< 8 {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, 1100, 760, 1.0 / 60, quads, cap, &qc, &bg, &dark, &ime)
		}
		if has_png {
			bg[3] = 1
			_ = diri_os_headless_render_png(fmt.ctprintf("%s/cua-mute-on-dark.png", png_dir), qc, 1100, 760, &bg[0])
		}

		g_app.dark_mode = false
		for _ in 0 ..< 8 {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, 1100, 760, 1.0 / 60, quads, cap, &qc, &bg, &dark, &ime)
		}
		if has_png {
			bg[3] = 1
			_ = diri_os_headless_render_png(fmt.ctprintf("%s/cua-mute-on-light.png", png_dir), qc, 1100, 760, &bg[0])
		}
	}
}

@(test)
test_cua_settings_tabs_per_platform :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		testing.expect(t, HAS_COMPUTER_USE)
		testing.expect(t, HAS_DEVICE_HUB_MUTE)
		testing.expect(t, settings_tab_here(.Computer_Use))
		testing.expect(t, settings_tab_here(.Phone))
	} else when ODIN_OS == .Linux {
		testing.expect(t, HAS_COMPUTER_USE)
		testing.expect(t, !HAS_DEVICE_HUB_MUTE)
		testing.expect(t, settings_tab_here(.Computer_Use))
		testing.expect(t, !settings_tab_here(.Phone))
	} else {
		testing.expect(t, !HAS_COMPUTER_USE)
		testing.expect(t, !HAS_DEVICE_HUB_MUTE)
		testing.expect(t, !settings_tab_here(.Computer_Use))
		testing.expect(t, !settings_tab_here(.Phone))
	}
	testing.expect(t, !settings_tab_here(.About))

	seen: [len(Settings_Tab)]bool
	count := 0
	for tab in Settings_Tab {
		if !settings_tab_here(tab) do continue
		pos := settings_nav_pos(tab)
		testing.expect(t, pos >= 0 && pos < len(Settings_Tab))
		seen[pos] = true
		count += 1
	}
	for i in 0 ..< count do testing.expect(t, seen[i])
}

@(test)
test_cua_settings_linux_apps_row :: proc(t: ^testing.T) {
	for loc in Locale {
		why := cstr(loc, .Desktop_Apps_Why)
		ready := cstr(loc, .Ready)

		// Unknown (still checking): description line, no status value yet.
		l, v := linux_apps_row(.Unknown, .Unknown, loc)
		testing.expect_value(t, l, why)
		testing.expect_value(t, v, "")
		l, v = linux_apps_row(.Granted, .Unknown, loc)
		testing.expect_value(t, l, why)
		testing.expect_value(t, v, "")
		l, v = linux_apps_row(.Unknown, .Granted, loc)
		testing.expect_value(t, l, why)
		testing.expect_value(t, v, "")

		// Both true -> Ready.
		l, v = linux_apps_row(.Granted, .Granted, loc)
		testing.expect_value(t, l, why)
		testing.expect_value(t, v, ready)

		// Only seeing works (accessibility=false, screen_recording=true).
		l_view, v_view := linux_apps_row(.Denied, .Granted, loc)
		testing.expect_value(t, l_view, cstr(loc, .Desktop_View_Only))
		testing.expect_value(t, v_view, "")

		// Only driving works (accessibility=true, screen_recording=false).
		l_noscr, v_noscr := linux_apps_row(.Granted, .Denied, loc)
		testing.expect_value(t, l_noscr, cstr(loc, .Desktop_No_Screen))
		testing.expect_value(t, v_noscr, "")

		// Neither works.
		l_none, v_none := linux_apps_row(.Denied, .Denied, loc)
		testing.expect_value(t, l_none, cstr(loc, .Desktop_Unavailable))
		testing.expect_value(t, v_none, "")

		// Every Linux string is distinct and never mentions Mac.
		testing.expect(t, l_view != l_noscr && l_view != l_none && l_noscr != l_none)
		for s in ([6]string{cstr(loc, .Not_In_Build), cstr(loc, .Desktop_Apps), why, l_view, l_noscr, l_none}) {
			testing.expect(t, !strings.contains(s, "Mac"), s)
		}
	}
}

@(test)
test_cua_linux_ui_render :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)

		saved_home := test_home_save()
		defer test_home_restore(saved_home)
		home := fmt.aprintf("%s/diri-cua-linux-render-%d", TEST_TMP, os.get_pid())
		wl_remove_tree(home)
		_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
		defer {wl_remove_tree(home); delete(home)}
		os.set_env("HOME", home)

		saved_view := g_cua_set
		saved_bext := g_bext
		saved_ob := g_cua_ob
		defer {
			g_cua_set = saved_view
			g_bext = saved_bext
			g_cua_ob = saved_ob
			for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
			g_app.settings_tab = .General
			g_app.settings_scroll.offset = 0
		}

		shots_dir, has_shots := os.lookup_env("DIRI_CUA_LINUX_SHOTS", context.allocator)
		defer if has_shots do delete(shots_dir)
		if has_shots do _ = os.make_directory_all(shots_dir)

		if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless graphics") do return
		cap: i32
		quads := diri_os_headless_quad_buf(&cap)
		app_init()
		g_app.onboarding.active = false
		g_app.locale = .EN

		qc: i32
		bg: [4]f32
		dark: bool
		ime: [4]f32
		settle :: proc(quads: [^]Quad, cap: i32, qc: ^i32, bg: ^[4]f32, dark: ^bool, ime: ^[4]f32) {
			for _ in 0 ..< 14 {
				diri_os_headless_frame_tick()
				_ = app_frame(nil, 0, 1100, 760, 1.0 / 60, quads, cap, qc, bg, dark, ime)
			}
		}
		snap :: proc(has: bool, dir, name: string, qc: i32, bg: [4]f32) {
			if !has do return
			c := bg
			c[3] = 1
			_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", dir, name), qc, 1100, 760, &c[0])
		}

		for is_dark in ([2]bool{true, false}) {
			tag := is_dark ? "dark" : "light"
			g_app.dark_mode = is_dark
			g_themes.builtin_auto = false
			g_themes.selected = -1

			// ── Settings > Computer use ──
			for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
			_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
			g_app.settings_tab = .Computer_Use
			g_app.settings_scroll.offset = 0
			g_cua_set = {looking = true}
			g_bext = {in_flight = true}

			// 1. Engine not in build -> plain line, no Install button.
			g_app.computer_use.status = .Not_Installed
			settle(quads, cap, &qc, &bg, &dark, &ime)
			testing.expect(t, g_cua_set.install_r.w == 0, "no install button on Linux")
			testing.expect(t, g_cua_set.guided_r.w == 0 && g_cua_set.ax_r.w == 0 && g_cua_set.sr_r.w == 0 && g_cua_set.mute_dh_r.w == 0)
			snap(has_shots, shots_dir, fmt.tprintf("settings-not-in-build-%s", tag), qc, bg)

			// 2. Engine ready, browser not set up, desktop apps ready.
			g_app.computer_use.status = .Ready
			g_cua_set.ax, g_cua_set.sr = .Granted, .Granted
			bext_apply_status(&g_bext, `{"connected":false,"set_up":false,"preferred":"Chromium","browsers":["Chromium","Google Chrome"]}`)
			settle(quads, cap, &qc, &bg, &dark, &ime)
			testing.expect(t, g_cua_set.browser_r.w > 0, "browser Set up button rendered")
			testing.expect(t, g_cua_set.guided_r.w == 0 && g_cua_set.ax_r.w == 0 && g_cua_set.sr_r.w == 0 && g_cua_set.mute_dh_r.w == 0)
			snap(has_shots, shots_dir, fmt.tprintf("settings-ready-browser-todo-%s", tag), qc, bg)

			// 3. Browser connected + desktop apps ready.
			bext_apply_status(&g_bext, `{"connected":true,"set_up":true,"browser":"Chromium","preferred":"Chromium"}`)
			settle(quads, cap, &qc, &bg, &dark, &ime)
			testing.expect(t, g_cua_set.browser_r.w == 0, "connected browser has no button")
			snap(has_shots, shots_dir, fmt.tprintf("settings-all-ready-%s", tag), qc, bg)

			// 4. Desktop apps view-only (only seeing works).
			g_cua_set.ax, g_cua_set.sr = .Denied, .Granted
			settle(quads, cap, &qc, &bg, &dark, &ime)
			testing.expect(t, g_cua_set.ax_r.w == 0 && g_cua_set.sr_r.w == 0)
			snap(has_shots, shots_dir, fmt.tprintf("settings-desktop-view-only-%s", tag), qc, bg)

			// 5. Desktop apps unavailable (neither works).
			g_cua_set.ax, g_cua_set.sr = .Denied, .Denied
			settle(quads, cap, &qc, &bg, &dark, &ime)
			snap(has_shots, shots_dir, fmt.tprintf("settings-desktop-unavailable-%s", tag), qc, bg)

			// ── Onboarding steps ──
			for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)

			// 6. Browser step (multiple Chromium browsers installed, Load unpacked + path).
			g_cua_ob = {sim = true}
			g_bext = {in_flight = true}
			bext_apply_status(&g_bext, fmt.tprintf(`{{"connected":false,"set_up":false,"preferred":"Google Chrome","ext_url":"chrome://extensions","extension_dir":"%s/.local/share/diri-odin/browser-extension","browsers":["Google Chrome","Chromium","Brave"]}}`, home))
			cua_onboarding_open(&g_app, .Full, 1100, 760)
			testing.expect_value(t, g_cua_ob.step, Cua_Ob_Step.Browser)
			settle(quads, cap, &qc, &bg, &dark, &ime)
			testing.expect(t, g_cua_ob.tertiary_r.w > 0 && g_cua_ob.copy_dir_r.w > 0, "both copy URL and copy folder path buttons rendered")
			snap(has_shots, shots_dir, fmt.tprintf("onboarding-browser-%s", tag), qc, bg)

			// 7. Browser step (waiting after opening).
			g_cua_ob.browser_opened = true
			settle(quads, cap, &qc, &bg, &dark, &ime)
			snap(has_shots, shots_dir, fmt.tprintf("onboarding-browser-waiting-%s", tag), qc, bg)

			// 8. Browser step (no supported browser installed).
			g_bext = {in_flight = true}
			bext_apply_status(&g_bext, `{"connected":false,"set_up":false,"preferred":"","browsers":[]}`)
			g_cua_ob.selected_browser_n = 0
			g_cua_ob.browser_opened = false
			settle(quads, cap, &qc, &bg, &dark, &ime)
			snap(has_shots, shots_dir, fmt.tprintf("onboarding-browser-none-%s", tag), qc, bg)

			// 9. Ready step (browser + desktop apps ready).
			g_bext = {in_flight = true}
			bext_apply_status(&g_bext, `{"connected":true,"set_up":true,"browser":"Google Chrome","preferred":"Google Chrome"}`)
			g_cua_ob.ax, g_cua_ob.sr = .Granted, .Granted
			g_cua_ob.step = .Ready
			settle(quads, cap, &qc, &bg, &dark, &ime)
			snap(has_shots, shots_dir, fmt.tprintf("onboarding-ready-both-%s", tag), qc, bg)

			// 10. Ready step (browser only — desktop apps unavailable).
			g_cua_ob.ax, g_cua_ob.sr = .Denied, .Denied
			settle(quads, cap, &qc, &bg, &dark, &ime)
			snap(has_shots, shots_dir, fmt.tprintf("onboarding-ready-browser-only-%s", tag), qc, bg)

			cua_onboarding_close(&g_app)
		}
	}
}
