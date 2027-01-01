package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Settings › Phone access: the switch, the code to scan, and the paired iPhones. The daemon owns all
// of it (the gateway works with the app quit); the page asks for the state when it is open. The
// pairing link is a key: it is only sent to the app, only when the page asks, and is never logged.

// Where an iPhone gets the app.
PHONE_APP_URL :: "https://testflight.apple.com/join/82BeaW5c"

// ── Daemon side ──────────────────────────────────────────────────────────────

@(private = "file")
g_phone_told: Phone_State
@(private = "file")
g_phone_told_day: i64

// The gateway's state changed, or a phone paired: a page that is open asks again.
phone_state_tick :: proc(d: ^Daemon) {
	// A phone was used today: the app counts it (analytics_usage.odin). An app opened later that day hears then.
	if day := sync.atomic_load(&g_phone.used_day); day != g_phone_told_day && day == analytics_day_of(now_unix_ms()) {
		for &c in d.clients do if c.is_app && daemon_send_line(c.fd, `{"ev":"phone_used"}`) do g_phone_told_day = day
	}
	st := sync.atomic_load(&g_phone.state)
	paired := sync.atomic_exchange(&g_phone.paired, false)
	if st == g_phone_told && !paired do return
	g_phone_told = st
	phone_tell_settings(d)
}

@(private = "file")
phone_tell_settings :: proc(d: ^Daemon) {
	for &c in d.clients do if c.is_app do _ = daemon_send_line(c.fd, `{"ev":"phone_changed"}`)
}

@(private = "file")
state_name :: proc(s: Phone_State) -> string {
	switch s {
	case .Off:          return "off"
	case .Starting:     return "starting"
	case .No_Tailscale: return "no_tailscale"
	case .Signed_Out:   return "signed_out"
	case .Port_Busy:    return "port_busy"
	case .On:           return "on"
	case .Failed:       return "failed"
	}
	return ""
}

// What to scan: the token, or in the per-device mode a code good for one iPhone for ten minutes.
phone_pairing_link :: proc() -> string {
	if sync.atomic_load(&g_phone.state) != .On do return ""
	key, ok := "", false
	if phone_cfg_tailnet() do key, ok = phone_pairing_current()
	else do key, ok = phone_token_load()
	if !ok do return ""
	if a := g_phone_cfg.address; len(a) > 0 do return fmt.tprintf("%s%s/?token=%s", strings.has_prefix(a, "https://") ? "" : "http://", a, key)
	return fmt.tprintf("http://%s:%d/?token=%s", phone_ip_string(sync.atomic_load(&g_phone.addr)), sync.atomic_load(&g_phone.port), key)
}

// "" goes back to Tailscale's address. One that isn't an address changes nothing. False: it couldn't
// be done safely, and everything is as it was.
phone_address_set :: proc(d: ^Daemon, typed: string) -> bool {
	c := &g_phone_cfg
	addr, ok := phone_address_parse(typed)
	if !ok && len(typed) > 0 || addr == c.address do return true
	moves := (len(addr) > 0) != (len(c.address) > 0) // another socket: between loopback and Tailscale's
	// iPhones were let in one by one until now, and one removed then may still hold the shared code.
	// Without a new code it would be let in again.
	if moves && len(addr) > 0 && c.tailnet && !phone_token_rotate() do return false
	replace_str(&c.address, addr)
	phone_config_save()
	if moves && phone_running() {
		phone_stop()
		_ = phone_start(d)
	}
	return true
}

phone_daemon_op :: proc(d: ^Daemon, client_fd: i32, op: string, obj: json.Object) {
	ci := daemon_client_index(d, client_fd)
	if ci < 0 || !d.clients[ci].is_app do return // an agent's tools share this socket
	address_failed := false
	switch op {
	case "phone_set":
		c := &g_phone_cfg
		if v, has := obj["enabled"].(json.Boolean); has && bool(v) != c.enabled {
			c.enabled = bool(v)
			phone_config_save()
			if c.enabled do _ = phone_start(d)
			else do phone_stop()
		}
		if v, has := obj["tailnet"].(json.Boolean); has && bool(v) != c.tailnet {
			c.tailnet = bool(v)
			phone_config_save()
			sync.atomic_store(&g_phone.tailnet, phone_cfg_tailnet())
			if phone_running() do phone_auth_changed()
		}
		if v, has := obj["address"].(json.String); has do address_failed = !phone_address_set(d, string(v))
	case "phone_rotate":
		if phone_token_rotate() && phone_running() do phone_auth_changed()
	case "phone_remove_device":
		if phone_device_remove(json_obj_str(obj, "id", "")) && phone_running() do phone_auth_changed()
	}
	g_phone_told = sync.atomic_load(&g_phone.state)
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"ev":"phone_state","enabled":%v,"tailnet":%v,"state":"%s","link":`, g_phone_cfg.enabled, phone_cfg_tailnet(), state_name(g_phone_told))
	json_write_str(&sb, phone_pairing_link())
	strings.write_string(&sb, `,"address":`)
	json_write_str(&sb, g_phone_cfg.address)
	if address_failed do strings.write_string(&sb, `,"address_failed":true`)
	strings.write_string(&sb, `,"devices":[`)
	if phone_cfg_tailnet() do for dev, i in phone_devices_load() {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, dev.id)
		strings.write_string(&sb, `,"name":`)
		json_write_str(&sb, dev.name)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	_ = daemon_send_line(client_fd, strings.to_string(sb))
}

// ── App side ─────────────────────────────────────────────────────────────────

PHONE_SET_ROWS :: 8
PHONE_QR_MAX :: 101

Phone_Set_Device :: struct {
	id, name: string, // heap
}

Phone_Qr :: struct {
	mods: [PHONE_QR_MAX * PHONE_QR_MAX]u8,
	side: int, // 0 = no code
}

phone_qr_make :: proc(q: ^Phone_Qr, link: string) {
	q.side = 0
	if len(link) == 0 do return
	n := int(diri_os_qr_modules(raw_data(link), i32(len(link)), &q.mods[0], i32(len(q.mods))))
	if n * n <= len(q.mods) do q.side = n
}

Phone_Settings_View :: struct {
	known:    bool,
	enabled:  bool,
	tailnet:  bool,
	state:    Phone_State,
	link:     string, // heap
	address:  string, // heap; the custom address in use, "" = Tailscale's
	addr_on:  bool,   // the custom address switch: on before there is an address to use
	addr_focus, addr_bad: bool,
	addr_failed: bool, // the daemon couldn't change to the address
	devices:  [dynamic]Phone_Set_Device,
	qr:       Phone_Qr, // the pairing link
	app_qr:   Phone_Qr, // PHONE_APP_URL
	show_app: bool, // the app's code is shown in place of the pairing one
	stale:    bool,
	drawn_at: time.Tick,
	asked_at: time.Tick,
	copied_at: time.Tick,
	confirm:  bool, // "Disconnect all iPhones" was clicked once
	has_app:  bool, // Tailscale is installed
	on_r, app_r, each_r, copy_r, reset_r, ts_r, custom_r, addr_r, save_r: Rect,
	remove_r: [PHONE_SET_ROWS]Rect,
}

g_phone_set: Phone_Settings_View
g_phone_addr_field: Text_Field // apart: too big to be copied with the page

phone_settings_event :: proc(ev: string, obj: json.Object) {
	v := &g_phone_set
	if ev == "phone_changed" {
		v.stale = true
		return
	}
	v.known = true
	v.enabled = json_obj_bool(obj, "enabled", false)
	v.tailnet = json_obj_bool(obj, "tailnet", false)
	name := json_obj_str(obj, "state", "")
	for s in Phone_State do if state_name(s) == name do v.state = s
	if link := json_obj_str(obj, "link", ""); link != v.link {
		replace_str(&v.link, link)
		phone_qr_make(&v.qr, link)
	}
	if a := json_obj_str(obj, "address", ""); a != v.address {
		replace_str(&v.address, a)
		v.addr_on = len(a) > 0
		if len(a) > 0 && !v.addr_focus do phone_addr_field_set(a)
	}
	if json_obj_bool(obj, "address_failed", false) do v.addr_on, v.addr_failed = true, true // the typed one stays to try again
	for d in v.devices {
		delete(d.id)
		delete(d.name)
	}
	clear(&v.devices)
	arr, _ := obj["devices"].(json.Array)
	for e in arr do if o, ok := e.(json.Object); ok do append(&v.devices, Phone_Set_Device{strings.clone(json_obj_str(o, "id", "")), strings.clone(json_obj_str(o, "name", ""))})
}

@(private = "file")
phone_addr_field_set :: proc(s: string) {
	field_clear(&g_phone_addr_field)
	if len(s) > 0 do _ = field_append_text(&g_phone_addr_field, s)
}

// Once a frame: a page that was left opens as what is in use, not as what was being typed.
phone_settings_tick :: proc(app: ^App_State) {
	v := &g_phone_set
	if app.settings_tab == .Phone && behavior_is_open(&app.beh, ID_SETTINGS_DIALOG) do return
	if !v.addr_on && !v.addr_focus do return
	v.addr_focus, v.addr_bad, v.addr_failed = false, false, false
	v.addr_on = len(v.address) > 0
	if v.addr_on && field_str(&g_phone_addr_field) != v.address do phone_addr_field_set(v.address)
}

@(private = "file")
phone_settings_refresh :: proc(app: ^App_State) {
	v := &g_phone_set
	now := time.tick_now()
	reopened := v.drawn_at == {} || time.duration_seconds(time.tick_diff(v.drawn_at, now)) > 1.5
	v.drawn_at = now
	if reopened {
		v.confirm = false
		v.show_app = false
		v.has_app = os.exists("/Applications/Tailscale.app")
	}
	// A one-iPhone code runs out, so an open page renews it.
	old := v.enabled && v.tailnet && time.duration_seconds(time.tick_diff(v.asked_at, now)) > 60
	if reopened || v.stale || old {
		v.stale = false
		v.asked_at = now
		_ = daemon_client_write_line(&app.client, `{"op":"phone_state"}`)
	}
	if v.enabled && v.tailnet do diri_os_request_render_after(60_100)
}

@(private = "file")
Pstr :: enum {
	Title,
	On,
	App,
	Get_App,
	Done,
	App_Scan,
	App_Note,
	Scan,
	Same,
	Copy,
	Copied,
	Each,
	Tip_Each,
	Once,
	Reset,
	Reset_Sure,
	Tip_Reset,
	Paired,
	Remove,
	Starting,
	No_Ts,
	Off_Ts,
	Busy,
	Failed,
	Open_Ts,
	Get_Ts,
	Custom,
	Tip_Custom,
	Custom_Same,
	Custom_Note,
	Custom_Bad,
	Custom_Busy,
	Custom_Failed,
	Save,
}

@(private = "file")
pstr :: proc(loc: Locale, s: Pstr) -> string {
	en := [Pstr]string{
		.Title = "Phone access", .On = "Use Diri from your iPhone",
		.App = "iPhone app", .Get_App = "Get", .Done = "Done",
		.App_Scan = "Point your iPhone's camera here to install Diri.",
		.App_Note = "It installs with TestFlight, Apple's app for betas.",
		.Scan = "In Diri on your iPhone, choose Scan pairing code and point it here.",
		.Same = "Tailscale must be connected on both, with the same account.",
		.Copy = "Copy link", .Copied = "Copied",
		.Each = "Pair each iPhone on its own", .Tip_Each = "Each iPhone gets its own code and can be removed here. iPhones you already use have to scan again.",
		.Once = "This code pairs one iPhone and runs out after 10 minutes.",
		.Reset = "Disconnect all iPhones", .Reset_Sure = "Disconnect all? They have to scan a new code",
		.Tip_Reset = "Makes a new code. iPhones paired with the old one stop working.",
		.Paired = "Paired iPhones", .Remove = "Remove",
		.Starting = "Starting…",
		.No_Ts = "Your iPhone reaches this Mac through Tailscale. Install it on both and sign in with the same account.",
		.Off_Ts = "Tailscale isn't connected on this Mac. Open it and sign in.",
		.Busy = "Diri 1.0 is still answering your iPhone. This one takes over when you quit it.",
		.Failed = "Couldn't start. Trying again.",
		.Open_Ts = "Open Tailscale", .Get_Ts = "Get Tailscale",
		.Custom = "Custom address", .Tip_Custom = "For reaching this Mac without the Tailscale app, through another VPN app such as Surge. iPhones you already use have to scan again.",
		.Custom_Same = "Your iPhone must be able to reach the address below.",
		.Custom_Note = "Use an address only your own devices can reach. Connections to it have to arrive at 127.0.0.1:7380 on this Mac.",
		.Custom_Bad = "Enter the address your iPhone uses for this Mac, like 100.64.0.1:7380.",
		.Custom_Busy = "Another app on this Mac is using port 7380. Diri connects when it's free.",
		.Custom_Failed = "Couldn't save a new pairing code, so nothing changed. Try again.",
		.Save = "Save",
	}
	es := [Pstr]string{
		.Title = "Acceso del teléfono", .On = "Usar Diri desde tu iPhone",
		.App = "App para iPhone", .Get_App = "Obtener", .Done = "Listo",
		.App_Scan = "Apunta aquí la cámara del iPhone para instalar Diri.",
		.App_Note = "Se instala con TestFlight, la app de Apple para versiones beta.",
		.Scan = "En Diri en tu iPhone, elige «Scan pairing code» y apunta aquí.",
		.Same = "Tailscale debe estar conectado en ambos, con la misma cuenta.",
		.Copy = "Copiar enlace", .Copied = "Copiado",
		.Each = "Enlazar cada iPhone por separado", .Tip_Each = "Cada iPhone usa su propio código y se puede quitar aquí. Los que ya usas tienen que escanear de nuevo.",
		.Once = "Este código enlaza un iPhone y caduca a los 10 minutos.",
		.Reset = "Desconectar todos los iPhone", .Reset_Sure = "¿Desconectar todos? Tendrán que escanear otro código",
		.Tip_Reset = "Crea un código nuevo. Los iPhone enlazados con el anterior dejan de funcionar.",
		.Paired = "iPhone enlazados", .Remove = "Quitar",
		.Starting = "Iniciando…",
		.No_Ts = "Tu iPhone llega a este Mac por Tailscale. Instálalo en ambos e inicia sesión con la misma cuenta.",
		.Off_Ts = "Tailscale no está conectado en este Mac. Ábrelo e inicia sesión.",
		.Busy = "Diri 1.0 sigue atendiendo a tu iPhone. Este lo hará cuando lo cierres.",
		.Failed = "No se pudo iniciar. Reintentando.",
		.Open_Ts = "Abrir Tailscale", .Get_Ts = "Obtener Tailscale",
		.Custom = "Dirección personalizada", .Tip_Custom = "Para llegar a este Mac sin la app de Tailscale, con otra app de VPN como Surge. Los iPhone que ya usas tienen que escanear de nuevo.",
		.Custom_Same = "Tu iPhone debe poder llegar a la dirección de abajo.",
		.Custom_Note = "Usa una dirección a la que solo lleguen tus dispositivos. Sus conexiones tienen que llegar a 127.0.0.1:7380 en este Mac.",
		.Custom_Bad = "Escribe la dirección que usa tu iPhone para este Mac, como 100.64.0.1:7380.",
		.Custom_Busy = "Otra app de este Mac usa el puerto 7380. Diri se conectará cuando quede libre.",
		.Custom_Failed = "No se pudo guardar un código nuevo, así que nada cambió. Inténtalo de nuevo.",
		.Save = "Guardar",
	}
	zh := [Pstr]string{
		.Title = "手机访问", .On = "在 iPhone 上使用 Diri",
		.App = "iPhone 应用", .Get_App = "获取", .Done = "完成",
		.App_Scan = "用 iPhone 相机对准这里即可安装 Diri。",
		.App_Note = "通过 TestFlight（Apple 的测试版应用）安装。",
		.Scan = "在 iPhone 的 Diri 中选择“Scan pairing code”，对准这里。",
		.Same = "两台设备都需连接 Tailscale，并使用同一账户。",
		.Copy = "拷贝链接", .Copied = "已拷贝",
		.Each = "每部 iPhone 单独配对", .Tip_Each = "每部 iPhone 使用自己的配对码，可在此移除。已在使用的 iPhone 需要重新扫描。",
		.Once = "此码只能配对一部 iPhone，10 分钟后失效。",
		.Reset = "断开所有 iPhone", .Reset_Sure = "确定全部断开？它们需要扫描新的配对码",
		.Tip_Reset = "生成新的配对码。用旧码配对的 iPhone 将无法使用。",
		.Paired = "已配对的 iPhone", .Remove = "移除",
		.Starting = "正在启动…",
		.No_Ts = "iPhone 通过 Tailscale 连接这台 Mac。请在两台设备上安装并登录同一账户。",
		.Off_Ts = "这台 Mac 上的 Tailscale 未连接。请打开并登录。",
		.Busy = "Diri 1.0 仍在响应你的 iPhone。退出它后由此版本接管。",
		.Failed = "无法启动，正在重试。",
		.Open_Ts = "打开 Tailscale", .Get_Ts = "获取 Tailscale",
		.Custom = "自定义地址", .Tip_Custom = "不使用 Tailscale 应用，而是通过 Surge 等其他 VPN 应用连接这台 Mac。已在使用的 iPhone 需要重新扫描。",
		.Custom_Same = "iPhone 必须能访问下方的地址。",
		.Custom_Note = "请使用只有你自己的设备能访问的地址。发往该地址的连接需要到达这台 Mac 的 127.0.0.1:7380。",
		.Custom_Bad = "请输入 iPhone 访问这台 Mac 所用的地址，例如 100.64.0.1:7380。",
		.Custom_Busy = "这台 Mac 上的其他应用正在使用端口 7380。端口空闲后 Diri 会自动连接。",
		.Custom_Failed = "无法保存新的配对码，因此没有任何更改。请重试。",
		.Save = "保存",
	}
	ja := [Pstr]string{
		.Title = "iPhone からのアクセス", .On = "iPhone から Diri を使う",
		.App = "iPhone アプリ", .Get_App = "入手", .Done = "完了",
		.App_Scan = "iPhone のカメラをここに向けて Diri をインストールします。",
		.App_Note = "Apple のベータ版アプリ TestFlight を使ってインストールします。",
		.Scan = "iPhone の Diri で「Scan pairing code」を選び、ここに向けてください。",
		.Same = "両方のデバイスで同じアカウントの Tailscale に接続している必要があります。",
		.Copy = "リンクをコピー", .Copied = "コピーしました",
		.Each = "iPhone ごとに個別ペアリング", .Tip_Each = "iPhone ごとに専用コードを発行し、ここから個別に削除できます。使用中の iPhone は再スキャンが必要です。",
		.Once = "このコードは 1 台の iPhone をペアリングでき、10 分で期限切れになります。",
		.Reset = "すべての iPhone の接続を解除", .Reset_Sure = "すべて解除しますか？新しいコードの再スキャンが必要です",
		.Tip_Reset = "新しいコードを作成します。古いコードでペアリングした iPhone は使えなくなります。",
		.Paired = "ペアリング済みの iPhone", .Remove = "削除",
		.Starting = "起動中…",
		.No_Ts = "iPhone からこの Mac へは Tailscale 経由で接続します。両方にインストールし、同じアカウントでサインインしてください。",
		.Off_Ts = "この Mac で Tailscale が接続されていません。開いてサインインしてください。",
		.Busy = "Diri 1.0 がまだ iPhone に応答しています。Diri 1.0 を終了するとこちらが引き継ぎます。",
		.Failed = "起動できませんでした。再試行しています。",
		.Open_Ts = "Tailscale を開く", .Get_Ts = "Tailscale を入手",
		.Custom = "カスタムアドレス", .Tip_Custom = "Tailscale アプリを使わず、Surge など別の VPN アプリ経由でこの Mac に接続するための設定です。使用中の iPhone は再スキャンが必要です。",
		.Custom_Same = "iPhone から下のアドレスに接続できる必要があります。",
		.Custom_Note = "自分のデバイスだけが接続できるアドレスを使ってください。そのアドレスへの接続は、この Mac の 127.0.0.1:7380 に届く必要があります。",
		.Custom_Bad = "iPhone からこの Mac に接続するアドレスを入力してください（例: 100.64.0.1:7380）。",
		.Custom_Busy = "この Mac の別のアプリがポート 7380 を使用しています。空き次第 Diri が接続します。",
		.Custom_Failed = "新しいペアリングコードを保存できなかったため、何も変更されていません。もう一度お試しください。",
		.Save = "保存",
	}
	ko := [Pstr]string{
		.Title = "휴대폰 액세스", .On = "iPhone에서 Diri 사용",
		.App = "iPhone 앱", .Get_App = "받기", .Done = "완료",
		.App_Scan = "iPhone 카메라로 여기를 비춰 Diri를 설치하세요.",
		.App_Note = "Apple의 베타 앱인 TestFlight로 설치됩니다.",
		.Scan = "iPhone의 Diri에서 ‘Scan pairing code’를 선택하고 여기를 비추세요.",
		.Same = "두 기기 모두 같은 계정의 Tailscale에 연결되어 있어야 합니다.",
		.Copy = "링크 복사", .Copied = "복사됨",
		.Each = "iPhone마다 개별 페어링", .Tip_Each = "각 iPhone에 고유 코드가 발급되며 여기서 개별 제거할 수 있습니다. 이미 사용 중인 iPhone은 다시 스캔해야 합니다.",
		.Once = "이 코드는 iPhone 한 대를 페어링하며 10분 후 만료됩니다.",
		.Reset = "모든 iPhone 연결 해제", .Reset_Sure = "모두 해제할까요? 새 코드를 다시 스캔해야 합니다",
		.Tip_Reset = "새 코드를 생성합니다. 이전 코드로 페어링된 iPhone은 더 이상 작동하지 않습니다.",
		.Paired = "페어링된 iPhone", .Remove = "제거",
		.Starting = "시작 중…",
		.No_Ts = "iPhone은 Tailscale을 통해 이 Mac에 연결됩니다. 두 기기에 모두 설치하고 같은 계정으로 로그인하세요.",
		.Off_Ts = "이 Mac에서 Tailscale이 연결되어 있지 않습니다. 열어서 로그인하세요.",
		.Busy = "Diri 1.0이 아직 iPhone에 응답하고 있습니다. 종료하면 이 버전이 이어받습니다.",
		.Failed = "시작하지 못했습니다. 다시 시도 중입니다.",
		.Open_Ts = "Tailscale 열기", .Get_Ts = "Tailscale 받기",
		.Custom = "사용자 지정 주소", .Tip_Custom = "Tailscale 앱 없이 Surge 같은 다른 VPN 앱으로 이 Mac에 연결할 때 사용합니다. 이미 사용 중인 iPhone은 다시 스캔해야 합니다.",
		.Custom_Same = "iPhone에서 아래 주소에 연결할 수 있어야 합니다.",
		.Custom_Note = "내 기기만 연결할 수 있는 주소를 사용하세요. 이 주소로 온 연결은 이 Mac의 127.0.0.1:7380에 도달해야 합니다.",
		.Custom_Bad = "iPhone에서 이 Mac에 연결할 때 쓰는 주소를 입력하세요. 예: 100.64.0.1:7380",
		.Custom_Busy = "이 Mac의 다른 앱이 포트 7380을 사용 중입니다. 포트가 비면 Diri가 연결합니다.",
		.Custom_Failed = "새 페어링 코드를 저장하지 못해 아무것도 변경되지 않았습니다. 다시 시도하세요.",
		.Save = "저장",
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

phone_settings_title :: proc(loc: Locale) -> string {return pstr(loc, .Title)}

// Settings rail glyph, in the rail's stroke weight.
draw_phone_icon :: proc(dl: ^Draw_List, cx, cy: f32, c: Color) {
	r := Rect{cx - 4, cy - 6.5, 8, 13}
	draw_rect(dl, Rect{r.x, r.y, r.w, r.h}, Color{}, 2.4, c, 1.2)
	draw_rect(dl, Rect{cx - 1.5, r.y + r.h - 3, 3, 1.1}, c, 0.5)
}

@(private = "file")
para :: proc(dl: ^Draw_List, s: string, x, y, w, px: f32, col: Color) -> f32 {
	line := px * 1.5
	cy := y
	// Wrap on spaces; Chinese has none, so also between characters there.
	start, last, i := 0, -1, 0
	for i < len(s) {
		n := 1
		for i + n < len(s) && s[i + n] & 0xC0 == 0x80 do n += 1
		if s[i] == ' ' || n >= 3 do last = i
		if measure_text(s[start:i + n], px, .Regular) > w && last > start {
			draw_text(dl, s[start:last], x, cy + px, px, col, .Regular)
			cy += line
			start = s[last] == ' ' ? last + 1 : last
			last = -1
		}
		i += n
	}
	draw_text(dl, s[start:], x, cy + px, px, col, .Regular)
	return cy + line
}

// A code to scan with the words and Copy link beside it. Returns where the page goes on.
@(private = "file")
code_block :: proc(dl: ^Draw_List, v: ^Phone_Settings_View, q: ^Phone_Qr, what, note: string, x, y, w: f32, loc: Locale, th: ^Theme, mx, my: f32, live: bool) -> f32 {
	side := f32(0)
	if q.side > 0 {
		m := max(f32(3), f32(int(196 / f32(q.side + 8)))) // whole pixels, so every module is square
		side = m * f32(q.side + 8)
		// Black on white in every theme: that is what cameras read.
		draw_rect(dl, Rect{x, y, side, side}, Color{1, 1, 1, 1}, 10)
		for r in 0 ..< q.side do for c := 0; c < q.side; {
			if q.mods[r * q.side + c] == 0 {
				c += 1
				continue
			}
			n := 1
			for c + n < q.side && q.mods[r * q.side + c + n] != 0 do n += 1
			draw_rect(dl, Rect{x + f32(c + 4) * m, y + f32(r + 4) * m, f32(n) * m, m}, Color{0, 0, 0, 1})
			c += n
		}
	}
	tx, tw := x + side + 24, w - side - 24
	ty := para(dl, what, tx, y + 6, tw, 13.5, th.text) + 8
	ty = para(dl, note, tx, ty, tw, 12.5, th.text_muted) + 14
	if q.side > 0 {
		done := v.copied_at != {} && time.duration_seconds(time.tick_since(v.copied_at)) < 1.6
		if done do diri_os_request_render_after(1700)
		v.copy_r = Rect{tx, ty, max(measure_text(pstr(loc, .Copy), 12.5, .Regular), measure_text(pstr(loc, .Copied), 12.5, .Regular)) + 28, 30}
		draw_ff_button(dl, v.copy_r, pstr(loc, done ? .Copied : .Copy), .Outline, th, .Compact, live && rect_contains(v.copy_r, mx, my), false, false)
		ty += 30
	}
	return max(y + side, ty) + 24
}

phone_settings_draw :: proc(app: ^App_State, dl: ^Draw_List, pane: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (anim: bool) {
	phone_settings_refresh(app)
	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	old_clip := clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)
	top := pane.y + 69 - scroll_shown(sa)
	end := page_draw(app, dl, pane.x + 28, top, max(260, pane.w - 56), th, mx, my, live && rect_contains(vp, mx, my))
	dl.fade = old_fade
	dl.clip = old_clip
	sa.content_h = end + 16 - vp.y + scroll_shown(sa)
	if over := max(0, sa.content_h - vp.h); sa.offset > over { // the code went away, or the window grew
		sa.offset = over
		anim = true
	}
	return draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt) || anim
}

// The page from `top` down. Returns where it ends.
@(private = "file")
page_draw :: proc(app: ^App_State, dl: ^Draw_List, px, top, pw: f32, th: ^Theme, mx, my: f32, live: bool) -> (y: f32) {
	v := &g_phone_set
	loc := app.locale
	y = top
	v.on_r, v.app_r, v.each_r, v.copy_r, v.reset_r, v.ts_r = {}, {}, {}, {}, {}, {}
	v.custom_r, v.addr_r, v.save_r = {}, {}, {}
	v.remove_r = {}
	if !v.known do return
	hot :: proc(r: Rect, mx, my: f32, live: bool) -> bool {return live && rect_contains(r, mx, my)}

	draw_text_ellipsized(dl, pstr(loc, .On), px, Rect{px, y + 7, pw - 60, 20}, pw - 60, 13.5, th.text, .Regular)
	v.on_r = Rect{px + pw - skin_switch_w(), y + 7, skin_switch_w(), 20}
	draw_settings_switch(dl, v.on_r, v.enabled, hot(v.on_r, mx, my, live), th)
	draw_rect(dl, Rect{px, y + 47, pw, 1}, th.border)
	y += SETTINGS_ROW_PITCH

	lbl := pstr(loc, v.show_app ? .Done : .Get_App)
	bw := measure_text(lbl, 12.5, .Regular) + 28
	v.app_r = Rect{px + pw - bw, y + 2, bw, 30}
	draw_text_ellipsized(dl, pstr(loc, .App), px, Rect{px, y + 7, pw - bw - 16, 20}, pw - bw - 16, 13.5, th.text, .Regular)
	draw_ff_button(dl, v.app_r, lbl, .Outline, th, .Compact, hot(v.app_r, mx, my, live), false, false)
	y += SETTINGS_ROW_PITCH
	if v.enabled || v.show_app {
		draw_rect(dl, Rect{px, y - 13, pw, 1}, th.border)
		y += 8
	}
	if v.show_app { // one code at a time: the camera takes whichever it sees
		y = code_block(dl, v, &v.app_qr, pstr(loc, .App_Scan), pstr(loc, .App_Note), px, y, pw, loc, th, mx, my, live)
		return
	}
	if !v.enabled do return

	custom := len(v.address) > 0
	if v.addr_on && !custom {
		// Nothing to scan until there is an address, and Tailscale's state doesn't matter.
	} else if v.state != .On {
		msg := Pstr.Starting
		#partial switch v.state {
		case .No_Tailscale, .Signed_Out: msg = v.has_app || v.state == .Signed_Out ? .Off_Ts : .No_Ts
		case .Port_Busy: msg = custom ? .Custom_Busy : .Busy
		case .Failed:    msg = .Failed
		}
		y = para(dl, pstr(loc, msg), px, y, min(pw, 440), 13, th.text_secondary) + 10
		if msg == .Off_Ts && v.has_app || msg == .No_Ts {
			lbl := pstr(loc, msg == .No_Ts ? .Get_Ts : .Open_Ts)
			v.ts_r = Rect{px, y, measure_text(lbl, 12.5, .Regular) + 28, 30}
			draw_ff_button(dl, v.ts_r, lbl, .Outline, th, .Compact, hot(v.ts_r, mx, my, live), false, false)
			y += 44
		}
	} else if privacy_mode_active() {
		// Never expose a live pairing QR code or token link while Privacy Mode is on.
		side: f32 = 160.0
		qr_r := Rect{px, y, side, side}
		draw_rect(dl, qr_r, th.surfaces[2], 10, th.border, 1.0)
		draw_ui_icon(dl, .Eye_Off, qr_r.x + qr_r.w * 0.5, qr_r.y + qr_r.h * 0.5, 22.0, th.text_muted)
		tx, tw := px + side + 24, pw - side - 24
		ty := para(dl, privacy_tr_loc(loc, .Phone_Hidden), tx, y + 10, tw, 13.5, th.text_secondary)
		y = max(y + side, ty) + 24
	} else {
		y = code_block(dl, v, &v.qr, pstr(loc, .Scan), pstr(loc, v.tailnet ? .Once : custom ? .Custom_Same : .Same), px, y, pw, loc, th, mx, my, live)
	}

	if !v.addr_on || custom {
		draw_rect(dl, Rect{px, y, pw, 1}, th.border)
		y += 12
	}
	cr := Rect{px, y + 5, min(pw - 60, measure_text(pstr(loc, .Custom), 13.5, .Regular) + 4), 20}
	draw_text_ellipsized(dl, pstr(loc, .Custom), px, cr, pw - 60, 13.5, th.text, .Regular)
	tip(cr, pstr(loc, .Tip_Custom), "", 9302, !live)
	v.custom_r = Rect{px + pw - skin_switch_w(), y + 5, skin_switch_w(), 20}
	draw_settings_switch(dl, v.custom_r, v.addr_on, hot(v.custom_r, mx, my, live), th)
	y += 40
	if v.addr_on {
		save := pstr(loc, .Save)
		sw := measure_text(save, 12.5, .Regular) + 28
		v.addr_r = Rect{px, y, min(pw - sw - 8, 320), 30}
		ime: [4]f32
		draw_ff_text_input(dl, v.addr_r, &g_phone_addr_field, "100.64.0.1:7380", v.addr_focus, th, &ime, 9, masked = privacy_mode_active())
		if typed := strings.trim_space(field_str(&g_phone_addr_field)); len(typed) > 0 && typed != v.address {
			v.save_r = Rect{v.addr_r.x + v.addr_r.w + 8, y, sw, 30}
			draw_ff_button(dl, v.save_r, save, .Outline, th, .Compact, hot(v.save_r, mx, my, live), false, false)
		}
		y += 38
		y = para(dl, pstr(loc, v.addr_bad ? .Custom_Bad : v.addr_failed ? .Custom_Failed : .Custom_Note), px, y, min(pw, 440), 12.5, v.addr_bad || v.addr_failed ? th.text : th.text_muted) + 14
		if custom do y = phone_reset_draw(dl, v, px, y, pw, loc, th, mx, my, live)
		return
	}
	tr_ := Rect{px, y + 5, min(pw - 60, measure_text(pstr(loc, .Each), 13.5, .Regular) + 4), 20}
	draw_text_ellipsized(dl, pstr(loc, .Each), px, tr_, pw - 60, 13.5, th.text, .Regular)
	tip(tr_, pstr(loc, .Tip_Each), "", 9300, !live)
	v.each_r = Rect{px + pw - skin_switch_w(), y + 5, skin_switch_w(), 20}
	draw_settings_switch(dl, v.each_r, v.tailnet, hot(v.each_r, mx, my, live), th)
	y += 44

	if v.tailnet {
		if len(v.devices) == 0 do return
		draw_text_ellipsized(dl, pstr(loc, .Paired), px, Rect{px, y, pw, 18}, pw, 12, th.text_muted, .Regular)
		y += 26
		for d, i in v.devices {
			if i >= PHONE_SET_ROWS do break
			lbl := pstr(loc, .Remove)
			bw := measure_text(lbl, 12, .Regular) + 20
			v.remove_r[i] = Rect{px + pw - bw, y, bw, 24}
			dev_lbl := privacy_mode_active() ? fmt.tprintf("iPhone %d", i + 1) : (len(d.name) > 0 ? d.name : d.id)
			draw_text_ellipsized(dl, dev_lbl, px, Rect{px, y + 2, pw - bw - 12, 20}, pw - bw - 12, 13, th.text, .Regular)
			draw_ff_button(dl, v.remove_r[i], lbl, .Ghost, th, .Compact, hot(v.remove_r[i], mx, my, live), false, false)
			y += 32
		}
	} else do y = phone_reset_draw(dl, v, px, y, pw, loc, th, mx, my, live)
	return
}

@(private = "file")
phone_reset_draw :: proc(dl: ^Draw_List, v: ^Phone_Settings_View, x, y, w: f32, loc: Locale, th: ^Theme, mx, my: f32, live: bool) -> f32 {
	if v.state != .On do return y
	lbl := pstr(loc, v.confirm ? .Reset_Sure : .Reset)
	v.reset_r = Rect{x, y, min(w, measure_text(lbl, 12.5, .Regular) + 28), 30}
	draw_ff_button(dl, v.reset_r, lbl, .Outline, th, .Compact, live && rect_contains(v.reset_r, mx, my), false, false)
	if !v.confirm do tip(v.reset_r, pstr(loc, .Tip_Reset), "", 9301, !live)
	return y + 30
}

@(private = "file")
phone_address_send :: proc(app: ^App_State, addr: string) {
	g_phone_set.state = .Starting // shown at once; the daemon's answer confirms
	replace_str(&g_phone_set.address, addr)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"phone_set","address":`)
	json_write_str(&sb, addr)
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
}

@(private = "file")
phone_address_save :: proc(app: ^App_State) {
	v := &g_phone_set
	addr, ok := phone_address_parse(field_str(&g_phone_addr_field))
	v.addr_bad = !ok
	v.addr_failed = false
	v.addr_focus = !ok
	if !ok do return
	phone_addr_field_set(addr)
	if addr != v.address do phone_address_send(app, addr)
}

phone_settings_key :: proc(app: ^App_State, ev: Event) -> bool {
	v := &g_phone_set
	if !v.addr_on || !v.addr_focus do return false
	#partial switch ev.key {
	case .Enter:
		phone_address_save(app)
		return true
	case .Escape:
		v.addr_focus, v.addr_bad, v.addr_failed = false, false, false
		v.addr_on = len(v.address) > 0
		phone_addr_field_set(v.address)
		return true
	}
	v.addr_bad, v.addr_failed = false, false
	if ev.mods & MOD_CMD != 0 {
		#partial switch ev.key {
		case .V:
			field_append_text(&g_phone_addr_field, strings.trim_space(clip_text()))
			return true
		case .C, .X:
			if sel := field_selected_text(&g_phone_addr_field); len(sel) > 0 && !privacy_mode_active() {
				diri_os_clipboard_set(raw_data(sel), i32(len(sel)))
				if ev.key == .X do field_delete_selection(&g_phone_addr_field)
			}
			return true
		}
	}
	return field_handle_event(&g_phone_addr_field, ev)
}

phone_settings_text :: proc(app: ^App_State, ev: Event) -> bool {
	if !g_phone_set.addr_on || !g_phone_set.addr_focus do return false
	g_phone_set.addr_bad, g_phone_set.addr_failed = false, false
	return field_handle_event(&g_phone_addr_field, ev)
}

phone_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	v := &g_phone_set
	armed := v.confirm
	v.confirm = false
	v.addr_focus = false
	switch {
	case rect_contains(v.on_r, x, y) && v.on_r.w > 0:
		v.enabled = !v.enabled // shown at once; the daemon's answer confirms
		v.state = .Starting
		_ = daemon_client_write_line(&app.client, v.enabled ? `{"op":"phone_set","enabled":true}` : `{"op":"phone_set","enabled":false}`)
	case rect_contains(v.app_r, x, y) && v.app_r.w > 0:
		v.show_app = !v.show_app
		v.copied_at = {}
		if v.app_qr.side == 0 do phone_qr_make(&v.app_qr, PHONE_APP_URL)
	case rect_contains(v.each_r, x, y) && v.each_r.w > 0:
		v.tailnet = !v.tailnet
		_ = daemon_client_write_line(&app.client, v.tailnet ? `{"op":"phone_set","tailnet":true}` : `{"op":"phone_set","tailnet":false}`)
	case rect_contains(v.custom_r, x, y) && v.custom_r.w > 0:
		v.addr_on = !v.addr_on
		v.addr_bad, v.addr_failed = false, false
		v.addr_focus = v.addr_on
		if !v.addr_on && len(v.address) > 0 do phone_address_send(app, "")
	case rect_contains(v.addr_r, x, y) && v.addr_r.w > 0:
		v.addr_focus = true
	case rect_contains(v.save_r, x, y) && v.save_r.w > 0:
		phone_address_save(app)
	case rect_contains(v.copy_r, x, y) && v.copy_r.w > 0:
		link := v.show_app ? PHONE_APP_URL : v.link
		diri_os_clipboard_set(raw_data(link), i32(len(link)))
		v.copied_at = time.tick_now()
	case rect_contains(v.ts_r, x, y) && v.ts_r.w > 0:
		diri_os_open_url(v.has_app ? "file:///Applications/Tailscale.app" : "https://tailscale.com/download")
	case rect_contains(v.reset_r, x, y) && v.reset_r.w > 0:
		if armed do _ = daemon_client_write_line(&app.client, `{"op":"phone_rotate"}`)
		else do v.confirm = true
	case:
		for r, i in v.remove_r do if r.w > 0 && i < len(v.devices) && rect_contains(r, x, y) {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"op":"phone_remove_device","id":`)
			json_write_str(&sb, v.devices[i].id)
			strings.write_byte(&sb, '}')
			_ = daemon_client_write_line(&app.client, strings.to_string(sb))
			return true
		}
		return false
	}
	return true
}

@(test)
test_phone_settings_strings_complete :: proc(t: ^testing.T) {
	for l in Locale do for s in Pstr do testing.expect(t, len(pstr(l, s)) > 0)
}
