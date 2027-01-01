package diri

// Settings › MCP servers: the one list every agent Diri starts gets (docs/mcp-proxy.md). The page
// has one action on top ("Add server", a short menu of known services plus "Other…"), then one row
// per server: its name, what it is doing in words, Sign in when it needs one, and an on/off switch.
// Rename, Sign out and Remove sit in the row's ⋯ menu. Two switches under the list change what the
// agents see. The daemon holds the list and every secret; this file only shows its "mcpx" event.

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import "core:time"

MCPX_UI_ROWS :: 32

Mcpx_Ui_Server :: struct {
	id, name, preset, url, command, vault, auth, status, error: string,
	enabled, signed_in, has_creds:                              bool,
	tools:                                                      int,
	last_used:                                                  i64, // unix seconds of the latest call through Diri, 0 = none
	plugin:                                                     string, // name of the plugin that brought it
}

Mcpx_Ui_Import :: struct {
	from, name, url, command: string,
}

// What the daemon last said ("mcpx" and "mcpx_imports" events). Strings live in `arena`, which
// each event starts over.
Mcpx_Ui :: struct {
	arena:       virtual.Arena,
	imp_arena:   virtual.Arena,
	have:        bool,
	servers:     [dynamic]Mcpx_Ui_Server,
	imports:     [dynamic]Mcpx_Ui_Import,
	only_diri:      bool,
	compact:        bool,
	compact_manual: bool,
	compact_auto:   bool,
	total_tools:    int,
	notice:         string,
	downloading:    string, // the preset whose helper is being downloaded
	qr_preset:      string,
	qr_server:      string,
	qr_status:      string,
	qr_code:        string,
	qr_hint:        string,
	qr_error:       string,
	qr_last:        [512]u8,
	qr_last_n:      int,
	qr_img:         Phone_Qr,
	// After adding: the next event's new row signs in (a service with its own sign-in) or connects once.
	after_add:   bool,
	count_added: int, // rows before the add
}

g_mcpx_ui: Mcpx_Ui

Mcpx_Menu_Item :: enum u8 {
	None,
	Rename,
	Key,
	Sign_Out,
	Remove,
}

Mcpx_Page :: struct {
	add_r:        Rect,
	signin_all_r: Rect,
	import_r:     Rect,
	// "Add server" menu
	add_open:    bool,
	add_menu_r:  Rect,
	add_item_r:  [len(MCPX_PRESETS) + 1]Rect, // presets, then Other…
	add_items:   int,
	qr_cancel_r:    Rect,
	qr_pwd_r:       Rect,
	qr_pwd_submit_r: Rect,
	// Telegram API credentials inline step (before QR pairing when env/secrets aren't set yet)
	tg_creds_open:    bool,
	tg_creds_id_buf:  [24]u8,
	tg_creds_id_len:  int,
	tg_creds_link_r:  Rect,
	tg_creds_r:       [2]Rect,
	tg_creds_submit_r: Rect,
	tg_creds_cancel_r: Rect,
	// "Other…" form: 0 name, 1 URL or command, 2 key / environment; 3 is the row being renamed
	// 4 = Telegram API ID, 5 = Telegram API hash, 6 = Telegram 2FA Cloud Password
	form_open:   bool,
	form_preset: string, // "github": the form adds that preset with its token
	focus:       int,
	field_r:     [3]Rect,
	submit_r:    Rect,
	cancel_r:    Rect,
	// rows
	count:       int,
	ids:         [MCPX_UI_ROWS][24]u8,
	id_len:      [MCPX_UI_ROWS]int,
	row_r:       [MCPX_UI_ROWS]Rect,
	signin_r:    [MCPX_UI_ROWS]Rect,
	turn_off_r:  [MCPX_UI_ROWS]Rect,
	switch_r:    [MCPX_UI_ROWS]Rect,
	more_r:      [MCPX_UI_ROWS]Rect,
	rename_row:  int, // -1 = none
	rename_key:  bool, // it is the server's key being typed, not its name
	rename_r:    Rect,
	// ⋯ menu
	menu_open:   bool,
	menu_row:    int,
	menu_anchor: Rect,
	menu_r:      Rect,
	menu_item_r: [4]Rect,
	menu_items:  [4]Mcpx_Menu_Item,
	only_r:      Rect,
	compact_r:   Rect,
	drawn_at:    time.Tick,
}

g_mcpx_page := Mcpx_Page{rename_row = -1, focus = -1}

// 0..2: Name, URL or command, key / environment; 3: rename; 4..5: Telegram API ID & hash; 6: Telegram 2FA password.
g_mcpx_fields: [7]Text_Field

Mcpx_Str :: enum u8 {
	Title,
	Add,
	Other,
	Name,
	Target,
	Target_Ph,
	Key,
	Env,
	Env_Ph,
	Key_For,
	Env_For,
	Set_Key,
	Set_Env,
	From,
	Add_Btn,
	Cancel,
	Sign_In,
	Sign_Out,
	Turn_Off,
	Rename,
	Remove,
	Off,
	Needs_Sign_In,
	Sign_In_Expired,
	Connecting,
	Downloading,
	Tools_1,
	Tools_N,
	Local_Idle,
	Not_Connected,
	Failed,
	Used,
	Only_Diri,
	Tip_Only_Diri,
	Compact,
	Tip_Compact,
	Compact_Auto,
	Import_N,
	And,
	Qr_Scan,
	Qr_Note,
	Qr_Starting,
	Tg_Qr_Scan,
	Tg_Qr_Note,
	Tg_Creds_Link,
	Tg_Api_Id,
	Tg_Api_Hash,
	Tg_Continue,
	Tg_Pwd_Label,
	Tg_Pwd_Hint,
	Vault_Folder,
	Vault_Ph,
	Set_Vault,
	Vault_For,
	Needs_Vault,
}

MCPX_STRINGS := [Locale][Mcpx_Str]string{
	.EN = {
		.Title         = "MCP servers",
		.Add           = "Add server",
		.Other         = "Other…",
		.Name          = "Name",
		.Target        = "URL or command",
		.Target_Ph     = "https://… or npx some-server",
		.Key           = "API key (optional)",
		.Env           = "Environment (optional)",
		.Env_Ph        = "NAME=value",
		.Key_For       = "API key for %s",
		.Env_For       = "NAME=value for %s",
		.Set_Key       = "Set API key",
		.Set_Env       = "Set environment",
		.From          = "from %s",
		.Add_Btn       = "Add",
		.Cancel        = "Cancel",
		.Sign_In         = "Sign in",
		.Sign_Out        = "Sign out",
		.Turn_Off        = "Turn off",
		.Rename          = "Rename",
		.Remove          = "Remove",
		.Off             = "Off",
		.Needs_Sign_In   = "Needs sign-in",
		.Sign_In_Expired = "Sign-in expired",
		.Connecting      = "Connecting…",
		.Downloading     = "Downloading…",
		.Tools_1       = "1 tool",
		.Tools_N       = "%d tools",
		.Local_Idle    = "Starts when an agent needs it",
		.Not_Connected = "Not connected yet",
		.Failed        = "Couldn't connect",
		.Used          = "last used %s",
		.Only_Diri     = "Only Diri's servers",
		.Tip_Only_Diri = "Agents skip the MCP servers in their own settings",
		.Compact       = "Search tools instead of listing them",
		.Tip_Compact   = "Agents get two tools that find and run any server's tools, which keeps their context small",
		.Compact_Auto  = "On automatically for %d tools",
		.Import_N      = "Import %d from %s",
		.And           = " and ",
		.Qr_Scan       = "Open WhatsApp on your phone, go to Linked Devices, and scan this code.",
		.Qr_Note       = "Stays local on this computer. Avoid bulk messaging.",
		.Qr_Starting   = "Preparing QR code…",
		.Tg_Qr_Scan    = "Open Telegram on your phone, go to Settings › Devices › Link Desktop Device, and scan this code.",
		.Tg_Qr_Note    = "Stays local on this computer.",
		.Tg_Creds_Link = "Get API credentials at my.telegram.org",
		.Tg_Api_Id     = "API ID",
		.Tg_Api_Hash   = "API hash",
		.Tg_Continue   = "Continue",
		.Tg_Pwd_Label  = "Two-step verification password",
		.Tg_Pwd_Hint   = "Hint: %s",
		.Vault_Folder  = "Vault folder",
		.Vault_Ph      = "/path/to/your/vault",
		.Set_Vault     = "Change vault",
		.Vault_For     = "Vault folder for %s",
		.Needs_Vault   = "Choose a vault folder",
	},
	.ES = {
		.Title         = "Servidores MCP",
		.Add           = "Añadir servidor",
		.Other         = "Otro…",
		.Name          = "Nombre",
		.Target        = "URL o comando",
		.Target_Ph     = "https://… o npx algun-servidor",
		.Key           = "Clave de API (opcional)",
		.Env           = "Entorno (opcional)",
		.Env_Ph        = "NOMBRE=valor",
		.Key_For       = "Clave de API de %s",
		.Env_For       = "NOMBRE=valor para %s",
		.Set_Key       = "Definir clave de API",
		.Set_Env       = "Definir entorno",
		.From          = "de %s",
		.Add_Btn       = "Añadir",
		.Cancel        = "Cancelar",
		.Sign_In         = "Iniciar sesión",
		.Sign_Out        = "Cerrar sesión",
		.Turn_Off        = "Desactivar",
		.Rename          = "Renombrar",
		.Remove          = "Quitar",
		.Off             = "Desactivado",
		.Needs_Sign_In   = "Falta iniciar sesión",
		.Sign_In_Expired = "La sesión caducó",
		.Connecting      = "Conectando…",
		.Downloading     = "Descargando…",
		.Tools_1       = "1 herramienta",
		.Tools_N       = "%d herramientas",
		.Local_Idle    = "Se inicia cuando un agente lo necesita",
		.Not_Connected = "Aún sin conectar",
		.Failed        = "No se pudo conectar",
		.Used          = "último uso %s",
		.Only_Diri     = "Solo los servidores de Diri",
		.Tip_Only_Diri = "Los agentes ignoran los servidores MCP de su propia configuración",
		.Compact       = "Buscar herramientas en vez de listarlas",
		.Tip_Compact   = "Los agentes reciben dos herramientas que buscan y ejecutan las de cualquier servidor, así su contexto ocupa poco",
		.Compact_Auto  = "Activado automáticamente para %d herramientas",
		.Import_N      = "Importar %d de %s",
		.And           = " y ",
		.Qr_Scan       = "Abre WhatsApp en tu teléfono, ve a Dispositivos vinculados y escanea este código.",
		.Qr_Note       = "Permanece local en este equipo. Evita envíos masivos.",
		.Qr_Starting   = "Preparando código QR…",
		.Tg_Qr_Scan    = "Abre Telegram en tu teléfono, ve a Ajustes › Dispositivos › Vincular escritorio y escanea este código.",
		.Tg_Qr_Note    = "Permanece local en este equipo.",
		.Tg_Creds_Link = "Obtén credenciales API en my.telegram.org",
		.Tg_Api_Id     = "API ID",
		.Tg_Api_Hash   = "API hash",
		.Tg_Continue   = "Continuar",
		.Tg_Pwd_Label  = "Contraseña de verificación en dos pasos",
		.Tg_Pwd_Hint   = "Pista: %s",
		.Vault_Folder  = "Carpeta de bóveda",
		.Vault_Ph      = "/ruta/a/tu/boveda",
		.Set_Vault     = "Cambiar bóveda",
		.Vault_For     = "Carpeta de bóveda para %s",
		.Needs_Vault   = "Elige una carpeta de bóveda",
	},
	.ZH = {
		.Title         = "MCP 服务器",
		.Add           = "添加服务器",
		.Other         = "其他…",
		.Name          = "名称",
		.Target        = "URL 或命令",
		.Target_Ph     = "https://… 或 npx some-server",
		.Key           = "API 密钥（可选）",
		.Env           = "环境变量（可选）",
		.Env_Ph        = "NAME=value",
		.Key_For       = "%s 的 API 密钥",
		.Env_For       = "%s 的 NAME=value",
		.Set_Key       = "设置 API 密钥",
		.Set_Env       = "设置环境变量",
		.From          = "来自 %s",
		.Add_Btn       = "添加",
		.Cancel        = "取消",
		.Sign_In         = "登录",
		.Sign_Out        = "退出登录",
		.Turn_Off        = "关闭",
		.Rename          = "重命名",
		.Remove          = "移除",
		.Off             = "已关闭",
		.Needs_Sign_In   = "需要登录",
		.Sign_In_Expired = "登录已过期",
		.Connecting      = "正在连接…",
		.Downloading     = "正在下载…",
		.Tools_1       = "1 个工具",
		.Tools_N       = "%d 个工具",
		.Local_Idle    = "智能体需要时启动",
		.Not_Connected = "尚未连接",
		.Failed        = "无法连接",
		.Used          = "上次使用 %s",
		.Only_Diri     = "只用 Diri 的服务器",
		.Tip_Only_Diri = "智能体不加载其自身设置中的 MCP 服务器",
		.Compact       = "搜索工具，而不是全部列出",
		.Tip_Compact   = "智能体得到两个工具，用来查找并运行任一服务器的工具，上下文因此更小",
		.Compact_Auto  = "已为 %d 个工具自动开启",
		.Import_N      = "导入 %d 个（来自 %s）",
		.And           = "和",
		.Qr_Scan       = "在手机上打开 WhatsApp，前往“已关联的设备”并扫描此二维码。",
		.Qr_Note       = "仅保存在本机。请避免群发消息。",
		.Qr_Starting   = "正在生成二维码…",
		.Tg_Qr_Scan    = "在手机上打开 Telegram，前往“设置 › 设备 › 关联桌面设备”并扫描此二维码。",
		.Tg_Qr_Note    = "仅保存在本机。",
		.Tg_Creds_Link = "在 my.telegram.org 获取 API 凭据",
		.Tg_Api_Id     = "API ID",
		.Tg_Api_Hash   = "API hash",
		.Tg_Continue   = "继续",
		.Tg_Pwd_Label  = "两步验证密码",
		.Tg_Pwd_Hint   = "提示：%s",
		.Vault_Folder  = "库文件夹",
		.Vault_Ph      = "/path/to/your/vault",
		.Set_Vault     = "更改库文件夹",
		.Vault_For     = "%s 的库文件夹",
		.Needs_Vault   = "选择库文件夹",
	},
	.JA = {
		.Title           = "MCP サーバー",
		.Add             = "サーバーを追加",
		.Other           = "その他…",
		.Name            = "名前",
		.Target          = "URL またはコマンド",
		.Target_Ph       = "https://… または npx some-server",
		.Key             = "API キー（任意）",
		.Env             = "環境変数（任意）",
		.Env_Ph          = "NAME=value",
		.Key_For         = "%s の API キー",
		.Env_For         = "%s の NAME=value",
		.Set_Key         = "API キーを設定",
		.Set_Env         = "環境変数を設定",
		.From            = "%s から",
		.Add_Btn         = "追加",
		.Cancel          = "キャンセル",
		.Sign_In         = "サインイン",
		.Sign_Out        = "サインアウト",
		.Turn_Off        = "オフにする",
		.Rename          = "名前を変更",
		.Remove          = "削除",
		.Off             = "オフ",
		.Needs_Sign_In   = "サインインが必要",
		.Sign_In_Expired = "サインイン期限切れ",
		.Connecting      = "接続中…",
		.Downloading     = "ダウンロード中…",
		.Tools_1         = "1 個のツール",
		.Tools_N         = "%d 個のツール",
		.Local_Idle      = "エージェントが必要とする時に起動",
		.Not_Connected   = "未接続",
		.Failed          = "接続できませんでした",
		.Used            = "最終使用 %s",
		.Only_Diri       = "Diri のサーバーのみ使用",
		.Tip_Only_Diri   = "エージェント自身の設定にある MCP サーバーを無視します",
		.Compact         = "一覧表示の代わりにツールを検索",
		.Tip_Compact     = "エージェントは任意のサーバーのツールを検索・実行する 2 つのツールのみ受け取り、コンテキストを小さく保ちます",
		.Compact_Auto    = "%d 個のツールのため自動的にオン",
		.Import_N        = "%d 件を読み込む（%s）",
		.And             = "と",
		.Qr_Scan         = "スマートフォンで WhatsApp を開き、「リンク済みのデバイス」からこのコードをスキャンしてください。",
		.Qr_Note         = "このコンピュータ内にのみ保存されます。一斉送信は避けてください。",
		.Qr_Starting     = "QR コードを準備中…",
		.Tg_Qr_Scan      = "スマートフォンで Telegram を開き、「設定 › デバイス › デスクトップデバイスをリンク」からこのコードをスキャンしてください。",
		.Tg_Qr_Note      = "このコンピュータ内にのみ保存されます。",
		.Tg_Creds_Link   = "my.telegram.org で API 認証情報を取得",
		.Tg_Api_Id       = "API ID",
		.Tg_Api_Hash     = "API hash",
		.Tg_Continue     = "続行",
		.Tg_Pwd_Label    = "2段階認証パスワード",
		.Tg_Pwd_Hint     = "ヒント: %s",
		.Vault_Folder    = "保管庫フォルダ",
		.Vault_Ph        = "/path/to/your/vault",
		.Set_Vault       = "保管庫を変更",
		.Vault_For       = "%s の保管庫フォルダ",
		.Needs_Vault     = "保管庫フォルダを選択",
	},
	.KO = {
		.Title           = "MCP 서버",
		.Add             = "서버 추가",
		.Other           = "기타…",
		.Name            = "이름",
		.Target          = "URL 또는 명령",
		.Target_Ph       = "https://… 또는 npx some-server",
		.Key             = "API 키 (선택)",
		.Env             = "환경 변수 (선택)",
		.Env_Ph          = "NAME=value",
		.Key_For         = "%s API 키",
		.Env_For         = "%s의 NAME=value",
		.Set_Key         = "API 키 설정",
		.Set_Env         = "환경 변수 설정",
		.From            = "%s 제공",
		.Add_Btn         = "추가",
		.Cancel          = "취소",
		.Sign_In         = "로그인",
		.Sign_Out        = "로그아웃",
		.Turn_Off        = "끄기",
		.Rename          = "이름 변경",
		.Remove          = "제거",
		.Off             = "꺼짐",
		.Needs_Sign_In   = "로그인 필요",
		.Sign_In_Expired = "로그인 만료됨",
		.Connecting      = "연결 중…",
		.Downloading     = "다운로드 중…",
		.Tools_1         = "도구 1개",
		.Tools_N         = "도구 %d개",
		.Local_Idle      = "에이전트가 필요할 때 시작됨",
		.Not_Connected   = "아직 연결되지 않음",
		.Failed          = "연결할 수 없음",
		.Used            = "마지막 사용 %s",
		.Only_Diri       = "Diri 서버만 사용",
		.Tip_Only_Diri   = "에이전트가 자체 설정에 있는 MCP 서버를 건너뜁니다",
		.Compact         = "도구 목록 대신 검색 사용",
		.Tip_Compact     = "에이전트가 모든 서버의 도구를 찾고 실행하는 두 가지 도구만 받아 컨텍스트를 작게 유지합니다",
		.Compact_Auto    = "도구 %d개에 대해 자동으로 켜짐",
		.Import_N        = "%d개 가져오기 (%s)",
		.And             = " 및 ",
		.Qr_Scan         = "휴대폰에서 WhatsApp을 열고 '연결된 기기'에서 이 코드를 스캔하세요.",
		.Qr_Note         = "이 컴퓨터에만 로컬로 저장됩니다. 대량 발송은 피하세요.",
		.Qr_Starting     = "QR 코드 준비 중…",
		.Tg_Qr_Scan      = "휴대폰에서 Telegram을 열고 '설정 › 기기 › 데스크톱 기기 연결'에서 이 코드를 스캔하세요.",
		.Tg_Qr_Note      = "이 컴퓨터에만 로컬로 저장됩니다.",
		.Tg_Creds_Link   = "my.telegram.org에서 API 자격 증명 받기",
		.Tg_Api_Id       = "API ID",
		.Tg_Api_Hash     = "API hash",
		.Tg_Continue     = "계속",
		.Tg_Pwd_Label    = "2단계 인증 비밀번호",
		.Tg_Pwd_Hint     = "힌트: %s",
		.Vault_Folder    = "보관함 폴더",
		.Vault_Ph        = "/path/to/your/vault",
		.Set_Vault       = "보관함 변경",
		.Vault_For       = "%s의 보관함 폴더",
		.Needs_Vault     = "보관함 폴더를 선택하세요",
	},
}

mtr :: proc(loc: Locale, id: Mcpx_Str) -> string {
	return MCPX_STRINGS[loc][id]
}

// ── Events from the daemon ───────────────────────────────────────────────────

// True when the event was one of ours. `c` is used to sign in a service just added.
mcpx_client_apply :: proc(c: ^Daemon_Client, obj: json.Object) -> bool {
	u := &g_mcpx_ui
	switch json_obj_str(obj, "ev", "") {
	case "mcpx":
		mcpx_ui_parse(u, obj)
		if u.after_add && len(u.servers) > u.count_added {
			u.after_add = false
			n := &u.servers[len(u.servers) - 1]
			if n.preset == TELEGRAM_PRESET_KEY && !n.has_creds && !n.signed_in {
				tg_creds_open(n.id)
			} else if mcpx_ui_offers_sign_in(n) && len(n.preset) > 0 {
				mcpx_client_send_id(c, "mcpx_signin", n.id) // a service with its own sign-in: open it now
			} else if n.enabled {
				mcpx_client_send_id(c, "mcpx_check", n.id) // anything else: connect once, to count its tools
			}
		}
		mcpx_palette_on_state(&g_app, false)
		return true
	case "mcpx_imports":
		mcpx_ui_parse_imports(u, obj)
		mcpx_palette_on_state(&g_app, true)
		return true
	case "mcpx_open":
		if url := json_obj_str(obj, "url", ""); strings.has_prefix(url, "https://") || strings.has_prefix(url, "http://") {
			diri_os_open_url(strings.clone_to_cstring(url, context.temp_allocator))
		}
		return true
	}
	return false
}

mcpx_ui_parse :: proc(u: ^Mcpx_Ui, obj: json.Object) {
	virtual.arena_free_all(&u.arena)
	a := virtual.arena_allocator(&u.arena)
	u.servers = make([dynamic]Mcpx_Ui_Server, 0, 8, a)
	u.have = true
	u.only_diri = json_obj_bool(obj, "only_diri")
	u.compact = json_obj_bool(obj, "compact")
	u.compact_manual = json_obj_bool(obj, "compact_manual")
	u.compact_auto = json_obj_bool(obj, "compact_auto")
	u.total_tools = json_obj_int(obj, "total_tools", 0)
	u.notice = strings.clone(json_obj_str(obj, "notice", ""), a)
	u.downloading = strings.clone(json_obj_str(obj, "downloading"), a)
	u.qr_preset, u.qr_server, u.qr_status, u.qr_code, u.qr_hint, u.qr_error = "", "", "", "", "", ""
	if qo, ok := obj["qr"].(json.Object); ok {
		u.qr_preset = strings.clone(json_obj_str(qo, "preset"), a)
		u.qr_server = strings.clone(json_obj_str(qo, "server"), a)
		u.qr_status = strings.clone(json_obj_str(qo, "status"), a)
		u.qr_code = strings.clone(json_obj_str(qo, "code"), a)
		u.qr_hint = strings.clone(json_obj_str(qo, "hint"), a)
		u.qr_error = strings.clone(json_obj_str(qo, "error"), a)
	}
	if len(u.qr_code) == 0 {
		u.qr_last_n = 0
		u.qr_img.side = 0
	} else if u.qr_code != string(u.qr_last[:u.qr_last_n]) {
		u.qr_last_n = copy(u.qr_last[:], u.qr_code)
		phone_qr_make(&u.qr_img, u.qr_code)
	}
	if u.qr_status == "password_needed" {
		if g_mcpx_page.focus != 6 {
			field_clear(&g_mcpx_fields[6])
			g_mcpx_page.focus = 6
		}
	} else if g_mcpx_page.focus == 6 {
		field_clear(&g_mcpx_fields[6])
		g_mcpx_page.focus = -1
	}
	arr, _ := obj["servers"].(json.Array)
	for v in arr {
		o, ok := v.(json.Object)
		if !ok do continue
		vault := ""
		if aarr, has_a := o["args"].(json.Array); has_a {
			args_tmp := make([dynamic]string, 0, len(aarr), context.temp_allocator)
			for ae in aarr do if as, is_s := ae.(json.String); is_s do append(&args_tmp, string(as))
			vault = obsidian_vault_path_from_args(args_tmp[:], a)
		}
		append(&u.servers, Mcpx_Ui_Server{
			id        = strings.clone(json_obj_str(o, "id"), a),
			name      = strings.clone(json_obj_str(o, "name"), a),
			preset    = strings.clone(json_obj_str(o, "preset"), a),
			url       = strings.clone(json_obj_str(o, "url"), a),
			command   = strings.clone(json_obj_str(o, "command"), a),
			vault     = vault,
			auth      = strings.clone(json_obj_str(o, "auth", "none"), a),
			status    = strings.clone(json_obj_str(o, "status", "idle"), a),
			error     = strings.clone(json_obj_str(o, "error"), a),
			enabled   = json_obj_bool(o, "enabled", true),
			signed_in = json_obj_bool(o, "signed_in"),
			has_creds = json_obj_bool(o, "has_creds", true),
			tools     = json_obj_int(o, "tools"),
			plugin    = strings.clone(plugin_server_from(json_obj_str(o, "plugin")), a),
		})
	}
	acts, _ := obj["activity"].(json.Array)
	for v in acts {
		o, ok := v.(json.Object)
		if !ok do continue
		sid := json_obj_str(o, "server")
		at := json_obj_i64(o, "at") / 1000
		for &s in u.servers do if s.id == sid && at > s.last_used do s.last_used = at
	}
}

mcpx_ui_parse_imports :: proc(u: ^Mcpx_Ui, obj: json.Object) {
	virtual.arena_free_all(&u.imp_arena)
	a := virtual.arena_allocator(&u.imp_arena)
	u.imports = make([dynamic]Mcpx_Ui_Import, 0, 8, a)
	arr, _ := obj["servers"].(json.Array)
	for v in arr {
		o, ok := v.(json.Object)
		if !ok do continue
		append(&u.imports, Mcpx_Ui_Import{
			from    = strings.clone(json_obj_str(o, "from"), a),
			name    = strings.clone(json_obj_str(o, "name"), a),
			url     = strings.clone(json_obj_str(o, "url"), a),
			command = strings.clone(json_obj_str(o, "command"), a),
		})
	}
}

// ── Words ────────────────────────────────────────────────────────────────────

// A service that signs in in the browser or with a QR code and has no login yet.
mcpx_ui_offers_sign_in :: proc(s: ^Mcpx_Ui_Server) -> bool {
	if s.auth == "qr" do return !s.signed_in && s.status != "ready"
	if s.auth == "headers" || s.signed_in || len(s.url) == 0 do return false
	if s.status == "sign_in" do return true
	return s.auth == "oauth" && s.status != "ready"
}

mcpx_ui_pending_signins :: proc(u: ^Mcpx_Ui) -> int {
	n := 0
	for &s in u.servers do if s.enabled && mcpx_ui_offers_sign_in(&s) do n += 1
	return n
}

// What a row says under its name, and whether that is a problem.
mcpx_ui_status_words :: proc(loc: Locale, s: ^Mcpx_Ui_Server, now: i64) -> (words: string, bad: bool) {
	if !s.enabled do return mtr(loc, .Off), false
	if len(s.preset) > 0 && s.preset == g_mcpx_ui.downloading do return mtr(loc, .Downloading), false
	if s.status == "sign_in" || mcpx_ui_offers_sign_in(s) {
		e := strings.trim_right(strings.trim_space(s.error), ".")
		if e == "Sign-in expired" do return mtr(loc, .Sign_In_Expired), true
		if len(e) > 0 && e != "Sign in again" do return e, true
		return mtr(loc, .Needs_Sign_In), true
	}
	switch s.status {
	case "failed":
		e := strings.trim_right(strings.trim_space(s.error), ".")
		return len(e) > 0 ? e : mtr(loc, .Failed), true
	case "connecting":
		return mtr(loc, .Connecting), false
	}
	if s.preset == OBSIDIAN_PRESET_KEY && len(s.vault) == 0 {
		return mtr(loc, .Needs_Vault), true
	}
	if s.tools > 0 || s.status == "ready" {
		words = s.tools == 1 ? mtr(loc, .Tools_1) : fmt.tprintf(mtr(loc, .Tools_N), s.tools)
	} else if len(s.command) > 0 || s.preset == OBSIDIAN_PRESET_KEY {
		words = mtr(loc, .Local_Idle)
	} else {
		words = mtr(loc, .Not_Connected)
	}
	if len(s.plugin) > 0 do words = strings.concatenate({words, ", ", fmt.tprintf(mtr(loc, .From), s.plugin)}, context.temp_allocator)
	if s.last_used > 0 {
		words = strings.concatenate({words, ", ", fmt.tprintf(mtr(loc, .Used), remote_fmt_ago(loc, max(0, now - s.last_used)))}, context.temp_allocator)
	}
	return
}

// "Import 3 from Claude Code and Codex", naming only the sources that have something.
mcpx_ui_import_label :: proc(loc: Locale, list: []Mcpx_Ui_Import) -> string {
	if len(list) == 0 do return ""
	froms := make([dynamic]string, 0, 2, context.temp_allocator)
	for m in list {
		seen := false
		for f in froms do if f == m.from do seen = true
		if !seen do append(&froms, m.from)
	}
	return fmt.tprintf(mtr(loc, .Import_N), len(list), strings.join(froms[:], mtr(loc, .And), context.temp_allocator))
}

// "URL or command": a web address is a remote server; anything else is a command line, split on
// spaces (double quotes keep a part with spaces whole).
mcpx_ui_parse_target :: proc(s: string, allocator := context.temp_allocator) -> (url: string, command: string, args: []string) {
	t := strings.trim_space(s)
	if strings.has_prefix(t, "https://") || strings.has_prefix(t, "http://") do return t, "", nil
	parts := mcpx_ui_split_words(t, allocator)
	if len(parts) == 0 do return "", "", nil
	return "", parts[0], parts[1:]
}

mcpx_ui_split_words :: proc(s: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 4, allocator)
	cur := strings.builder_make(context.temp_allocator)
	quoted, have := false, false
	for r in s {
		switch {
		case r == '"':
			quoted = !quoted
			have = true
		case (r == ' ' || r == '\t') && !quoted:
			if have do append(&out, strings.clone(strings.to_string(cur), allocator))
			strings.builder_reset(&cur)
			have = false
		case:
			strings.write_rune(&cur, r)
			have = true
		}
	}
	if have do append(&out, strings.clone(strings.to_string(cur), allocator))
	return out[:]
}

// "A=1 B=two" -> pairs; parts without a name are skipped.
mcpx_ui_parse_env :: proc(s: string) -> [][2]string {
	out := make([dynamic][2]string, 0, 4, context.temp_allocator)
	for w in mcpx_ui_split_words(s) {
		eq := strings.index_byte(w, '=')
		if eq <= 0 do continue
		append(&out, [2]string{w[:eq], w[eq + 1:]})
	}
	return out[:]
}

// ── Ops to the daemon ────────────────────────────────────────────────────────

mcpx_client_send_id :: proc(c: ^Daemon_Client, op, id: string) {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"op":"%s","id":`, op)
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(c, strings.to_string(sb))
}

mcpx_client_set_enabled :: proc(c: ^Daemon_Client, id: string, enabled: bool) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"mcpx_upsert","server":{"id":`)
	json_write_str(&sb, id)
	fmt.sbprintf(&sb, `,"enabled":%v}}}}`, enabled)
	_ = daemon_client_write_line(c, strings.to_string(sb))
}

mcpx_client_get :: proc(c: ^Daemon_Client, cwd := "") {
	if len(cwd) > 0 {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"mcpx_get","cwd":`)
		json_write_str(&sb, cwd)
		strings.write_byte(&sb, '}')
		_ = daemon_client_write_line(c, strings.to_string(sb))
		return
	}
	_ = daemon_client_write_line(c, `{"op":"mcpx_get"}`)
}

mcpx_client_import_all :: proc(c: ^Daemon_Client, cwd := "") {
	if len(cwd) > 0 {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"mcpx_import","cwd":`)
		json_write_str(&sb, cwd)
		strings.write_byte(&sb, '}')
		_ = daemon_client_write_line(c, strings.to_string(sb))
	} else {
		_ = daemon_client_write_line(c, `{"op":"mcpx_import"}`)
	}
}

mcpx_client_connect_all :: proc(c: ^Daemon_Client, do_import: bool, cwd := "") {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"op":"mcpx_connect_all","import":%v`, do_import)
	if len(cwd) > 0 {
		strings.write_string(&sb, `,"cwd":`)
		json_write_str(&sb, cwd)
	}
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(c, strings.to_string(sb))
}

mcpx_client_import_one :: proc(c: ^Daemon_Client, name, from: string, cwd := "") {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"mcpx_import_one","name":`)
	json_write_str(&sb, name)
	if len(from) > 0 {
		strings.write_string(&sb, `,"from":`)
		json_write_str(&sb, from)
	}
	if len(cwd) > 0 {
		strings.write_string(&sb, `,"cwd":`)
		json_write_str(&sb, cwd)
	}
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(c, strings.to_string(sb))
}

mcpx_client_add_preset :: proc(c: ^Daemon_Client, key: string) {
	g_mcpx_ui.after_add = true
	g_mcpx_ui.count_added = len(g_mcpx_ui.servers)
	_ = daemon_client_write_line(c, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"preset":"%s"}}}}`, key))
}

// The JSON of an upsert from the form; "" when the form has nothing to add.
mcpx_ui_form_json :: proc(preset, name, target, key: string) -> string {
	if preset == OBSIDIAN_PRESET_KEY {
		vp := strings.trim_space(target)
		if len(vp) == 0 do return ""
		nm := strings.trim_space(name)
		if len(nm) == 0 do nm = "Obsidian"
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"mcpx_upsert","server":{"preset":"obsidian","name":`)
		json_write_str(&sb, nm)
		strings.write_string(&sb, `,"args":["--vault",`)
		json_write_str(&sb, vp)
		strings.write_string(&sb, `],"auth":"none"}}`)
		return strings.to_string(sb)
	}
	url, command, args := mcpx_ui_parse_target(target)
	if len(url) == 0 && len(command) == 0 do return ""
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"mcpx_upsert","server":{`)
	if len(preset) > 0 {
		strings.write_string(&sb, `"preset":`)
		json_write_str(&sb, preset)
		strings.write_byte(&sb, ',')
	}
	strings.write_string(&sb, `"name":`)
	json_write_str(&sb, strings.trim_space(name))
	k := strings.trim_space(key)
	if len(url) > 0 {
		strings.write_string(&sb, `,"url":`)
		json_write_str(&sb, url)
		if len(k) > 0 do write_key(&sb, k, remote = true)
		else if len(preset) == 0 do strings.write_string(&sb, `,"auth":"oauth"`) // asks for a sign-in only if the server wants one
	} else {
		strings.write_string(&sb, `,"command":`)
		json_write_str(&sb, command)
		strings.write_string(&sb, `,"args":[`)
		for a, i in args {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, a)
		}
		strings.write_string(&sb, `],"auth":"none"`)
		write_key(&sb, k, remote = false)
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

// `k` as the header a remote server takes, or the environment ("NAME=value …") of one that runs here.
@(private = "file")
write_key :: proc(sb: ^strings.Builder, k: string, remote: bool) {
	if remote {
		bearer := strings.has_prefix(strings.to_lower(k, context.temp_allocator), "bearer ") ? k : strings.concatenate({"Bearer ", k}, context.temp_allocator)
		strings.write_string(sb, `,"auth":"headers","headers":{"Authorization":`)
		json_write_str(sb, bearer)
		strings.write_byte(sb, '}')
	} else if env := mcpx_ui_parse_env(k); len(env) > 0 {
		strings.write_string(sb, `,"env":{`)
		for e, i in env {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, e[0])
			strings.write_byte(sb, ':')
			json_write_str(sb, e[1])
		}
		strings.write_byte(sb, '}')
	}
}

// The JSON that gives a server its key (or Obsidian vault folder); "" when nothing usable was typed.
mcpx_ui_key_json :: proc(s: ^Mcpx_Ui_Server, key: string) -> string {
	k := strings.trim_space(key)
	if len(k) == 0 do return ""
	if s.preset == OBSIDIAN_PRESET_KEY {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"mcpx_upsert","server":{"id":`)
		json_write_str(&sb, s.id)
		strings.write_string(&sb, `,"args":["--vault",`)
		json_write_str(&sb, k)
		strings.write_string(&sb, `]}}`)
		return strings.to_string(sb)
	}
	if len(s.command) > 0 && len(mcpx_ui_parse_env(k)) == 0 do return ""
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"mcpx_upsert","server":{"id":`)
	json_write_str(&sb, s.id)
	write_key(&sb, k, remote = len(s.command) == 0)
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

// ── Page ─────────────────────────────────────────────────────────────────────

@(private = "file")
row_id :: proc(i: int) -> string {
	p := &g_mcpx_page
	return string(p.ids[i][:p.id_len[i]])
}

@(private = "file")
server_by_id :: proc(id: string) -> ^Mcpx_Ui_Server {
	for &s in g_mcpx_ui.servers do if s.id == id do return &s
	return nil
}

// Asks for the list when the page opens; connects remote servers nobody has used yet so their
// rows can say how many tools they have.
@(private = "file")
page_refresh :: proc(app: ^App_State) {
	p := &g_mcpx_page
	now := time.tick_now()
	reopened := p.drawn_at == {} || time.duration_seconds(time.tick_diff(p.drawn_at, now)) > 1.5
	p.drawn_at = now
	if !reopened do return
	mcpx_client_get(&app.client, mcpx_active_cwd(app))
	for &s in g_mcpx_ui.servers {
		if s.enabled && len(s.url) > 0 && s.status == "idle" && s.tools == 0 && !mcpx_ui_offers_sign_in(&s) do mcpx_client_send_id(&app.client, "mcpx_check", s.id)
	}
}

@(private = "file")
field_label :: proc(dl: ^Draw_List, s: string, x, y, w: f32, th: ^Theme) {
	draw_text_ellipsized(dl, s, x, Rect{x, y, w, 18}, w, 12.0, th.text_muted, .Regular)
}

// The "Other…" form (GitHub's token form, or Obsidian's vault folder form). Returns its bottom.
@(private = "file")
draw_form :: proc(dl: ^Draw_List, loc: Locale, x, y, w: f32, th: ^Theme, mx, my: f32, live: bool) -> f32 {
	p := &g_mcpx_page
	FIELD_H :: f32(32)
	cy := y
	is_obs := p.form_preset == OBSIDIAN_PRESET_KEY
	n_fields := is_obs ? 2 : 3
	_, cmd, _ := mcpx_ui_parse_target(field_str(&g_mcpx_fields[1]))
	labels := [3]string{
		mtr(loc, .Name),
		mtr(loc, is_obs ? .Vault_Folder : .Target),
		mtr(loc, len(cmd) > 0 ? .Env : .Key),
	}
	phs := [3]string{
		"",
		mtr(loc, is_obs ? .Vault_Ph : .Target_Ph),
		len(cmd) > 0 ? mtr(loc, .Env_Ph) : "",
	}
	p.field_r = {}
	for i in 0 ..< n_fields {
		field_label(dl, labels[i], x, cy, w, th)
		r := Rect{x, cy + 20, w, FIELD_H}
		p.field_r[i] = r
		ime: [4]f32
		draw_ff_text_input(dl, r, &g_mcpx_fields[i], phs[i], p.focus == i, th, &ime, 9.0)
		cy += 20 + FIELD_H + 12
	}
	can := len(mcpx_ui_form_json(p.form_preset, field_str(&g_mcpx_fields[0]), field_str(&g_mcpx_fields[1]), "")) > 0
	al := mtr(loc, .Add_Btn)
	ar := Rect{x, cy + 2, measure_text(al, 13.5, .Regular) + 32, 30}
	draw_ff_button(dl, ar, al, can ? .Primary : .Outline, th, .Compact, live && can && rect_contains(ar, mx, my), false, false)
	p.submit_r = can ? ar : {}
	cl := mtr(loc, .Cancel)
	cr := Rect{ar.x + ar.w + 8, ar.y, measure_text(cl, 13.5, .Regular) + 32, 30}
	draw_ff_button(dl, cr, cl, .Ghost, th, .Compact, live && rect_contains(cr, mx, my), false, false)
	p.cancel_r = cr
	return cr.y + cr.h + 18
}

@(private = "file")
tg_creds_open :: proc(server_id: string) {
	p := &g_mcpx_page
	p.form_open = false
	p.tg_creds_open = true
	p.tg_creds_id_len = copy(p.tg_creds_id_buf[:], server_id)
	field_clear(&g_mcpx_fields[4])
	field_clear(&g_mcpx_fields[5])
	p.focus = 4
}

mcpx_settings_open_tg_creds :: proc(server_id: string) {
	tg_creds_open(server_id)
}

@(private = "file")
tg_creds_close :: proc() {
	p := &g_mcpx_page
	p.tg_creds_open = false
	p.tg_creds_id_len = 0
	field_clear(&g_mcpx_fields[4])
	field_clear(&g_mcpx_fields[5])
	if p.focus == 4 || p.focus == 5 do p.focus = -1
}

@(private = "file")
tg_creds_valid :: proc() -> bool {
	id_s := strings.trim_space(field_str(&g_mcpx_fields[4]))
	hash_s := strings.trim_space(field_str(&g_mcpx_fields[5]))
	if len(id_s) == 0 || len(hash_s) == 0 do return false
	for r in id_s do if r < '0' || r > '9' do return false
	return true
}

@(private = "file")
tg_creds_submit :: proc(app: ^App_State) {
	p := &g_mcpx_page
	if !tg_creds_valid() do return
	sid := string(p.tg_creds_id_buf[:p.tg_creds_id_len])
	id_s := strings.trim_space(field_str(&g_mcpx_fields[4]))
	hash_s := strings.trim_space(field_str(&g_mcpx_fields[5]))
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"mcpx_upsert","server":{"id":`)
	json_write_str(&sb, sid)
	strings.write_string(&sb, `,"env":{"TELEGRAM_API_ID":`)
	json_write_str(&sb, id_s)
	strings.write_string(&sb, `,"TELEGRAM_API_HASH":`)
	json_write_str(&sb, hash_s)
	strings.write_string(&sb, "}}}")
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
	mcpx_client_send_id(&app.client, "mcpx_signin", sid)
	tg_creds_close()
}

@(private = "file")
tg_pwd_submit :: proc(app: ^App_State) {
	u := &g_mcpx_ui
	if len(u.qr_server) == 0 || u.qr_status != "password_needed" do return
	pwd := field_str(&g_mcpx_fields[6])
	if len(pwd) == 0 do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"mcpx_signin_password","id":`)
	json_write_str(&sb, u.qr_server)
	strings.write_string(&sb, `,"password":`)
	json_write_str(&sb, pwd)
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
	field_clear(&g_mcpx_fields[6])
}

@(private = "file")
draw_tg_creds :: proc(dl: ^Draw_List, loc: Locale, x, y, w: f32, th: ^Theme, mx, my: f32, live: bool) -> f32 {
	p := &g_mcpx_page
	FIELD_H :: f32(32)
	fw := min(w, 440.0)
	cy := y

	link_lbl := mtr(loc, .Tg_Creds_Link)
	lw := min(fw, measure_text(link_lbl, 12.5, .Regular) + 2)
	lr := Rect{x, cy, lw, 18}
	p.tg_creds_link_r = lr
	lhov := live && rect_contains(lr, mx, my)
	draw_text_ellipsized(dl, link_lbl, lr.x, lr, lr.w, 12.5, lhov ? th.text : th.text_secondary, .Regular)
	draw_rect(dl, Rect{lr.x, lr.y + 16, lr.w, 1}, lhov ? th.text : th.border_strong)
	cy += 28

	labels := [2]string{mtr(loc, .Tg_Api_Id), mtr(loc, .Tg_Api_Hash)}
	for i in 0 ..< 2 {
		field_label(dl, labels[i], x, cy, fw, th)
		r := Rect{x, cy + 20, fw, FIELD_H}
		p.tg_creds_r[i] = r
		ime: [4]f32
		draw_ff_text_input(dl, r, &g_mcpx_fields[4 + i], "", p.focus == 4 + i, th, &ime, 9.0)
		cy += 20 + FIELD_H + 12
	}

	can := tg_creds_valid()
	cl := mtr(loc, .Tg_Continue)
	sr := Rect{x, cy + 2, measure_text(cl, 13.5, .Regular) + 32, 30}
	draw_ff_button(dl, sr, cl, can ? .Primary : .Outline, th, .Compact, live && can && rect_contains(sr, mx, my), false, false)
	p.tg_creds_submit_r = can ? sr : {}
	xl := mtr(loc, .Cancel)
	cr := Rect{sr.x + sr.w + 8, sr.y, measure_text(xl, 13.5, .Regular) + 32, 30}
	draw_ff_button(dl, cr, xl, .Ghost, th, .Compact, live && rect_contains(cr, mx, my), false, false)
	p.tg_creds_cancel_r = cr
	bot := cr.y + cr.h + 18
	draw_rect(dl, Rect{x, bot - 8, w, 1}, th.border)
	return bot + 4
}

@(private = "file")
draw_qr_pair :: proc(dl: ^Draw_List, loc: Locale, u: ^Mcpx_Ui, x, y, w: f32, th: ^Theme, mx, my: f32, live: bool) -> f32 {
	p := &g_mcpx_page
	p.qr_pwd_r = {}
	p.qr_pwd_submit_r = {}

	if u.qr_status == "password_needed" {
		fw := min(w, 360.0)
		cy := y + 4
		field_label(dl, mtr(loc, .Tg_Pwd_Label), x, cy, fw, th)
		cy += 20
		if len(u.qr_hint) > 0 {
			hint_s := fmt.tprintf(mtr(loc, .Tg_Pwd_Hint), u.qr_hint)
			draw_text_ellipsized(dl, hint_s, x, Rect{x, cy, fw, 18}, fw, 12.0, th.text_muted, .Regular)
			cy += 20
		}
		pr := Rect{x, cy, fw, 32}
		p.qr_pwd_r = pr
		ime: [4]f32
		draw_ff_text_input(dl, pr, &g_mcpx_fields[6], "", p.focus == 6, th, &ime, 9.0, masked = true)
		cy += 40
		if len(u.qr_error) > 0 {
			draw_text_ellipsized(dl, u.qr_error, x, Rect{x, cy, fw, 18}, fw, 12.0, th.text_secondary, .Regular)
			cy += 22
		}
		can := len(field_str(&g_mcpx_fields[6])) > 0
		sl := mtr(loc, .Sign_In)
		sr := Rect{x, cy, measure_text(sl, 13.0, .Regular) + 28, 28}
		draw_ff_button(dl, sr, sl, can ? .Primary : .Outline, th, .Compact, live && can && rect_contains(sr, mx, my), false, false)
		p.qr_pwd_submit_r = can ? sr : {}
		cl := mtr(loc, .Cancel)
		cr := Rect{sr.x + sr.w + 8, sr.y, measure_text(cl, 13.0, .Regular) + 28, 28}
		draw_ff_button(dl, cr, cl, .Outline, th, .Compact, live && rect_contains(cr, mx, my), false, false)
		p.qr_cancel_r = cr
		bot := cr.y + cr.h + 16
		draw_rect(dl, Rect{x, bot - 8, w, 1}, th.border)
		return bot + 4
	}

	q := &u.qr_img
	side := f32(0)
	if q.side > 0 {
		m := max(f32(2), f32(int(180 / f32(q.side + 8))))
		side = m * f32(q.side + 8)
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
	tx := side > 0 ? x + side + 22 : x
	tw := max(160.0, w - (tx - x))
	ty := y + 4
	is_tg := u.qr_preset == TELEGRAM_PRESET_KEY
	if !is_tg && len(u.qr_server) > 0 {
		if srv := server_by_id(u.qr_server); srv != nil && srv.preset == TELEGRAM_PRESET_KEY do is_tg = true
	}
	if q.side > 0 {
		ty += draw_text_wrapped(dl, mtr(loc, is_tg ? .Tg_Qr_Scan : .Qr_Scan), tx, ty, tw, 13.0, 19.0, th.text, .Regular) + 6
		ty += draw_text_wrapped(dl, mtr(loc, is_tg ? .Tg_Qr_Note : .Qr_Note), tx, ty, tw, 12.0, 17.0, th.text_muted, .Regular) + 12
	} else {
		ty += draw_text_wrapped(dl, mtr(loc, len(u.downloading) > 0 && u.downloading == u.qr_preset ? .Downloading : .Qr_Starting), tx, ty, tw, 13.0, 19.0, th.text_secondary, .Regular) + 12
	}
	cl := mtr(loc, .Cancel)
	cr := Rect{tx, ty, measure_text(cl, 13.0, .Regular) + 28, 28}
	draw_ff_button(dl, cr, cl, .Outline, th, .Compact, live && rect_contains(cr, mx, my), false, false)
	p.qr_cancel_r = cr
	bot := max(y + side, cr.y + cr.h) + 16
	draw_rect(dl, Rect{x, bot - 8, w, 1}, th.border)
	return bot + 4
}

mcpx_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane: Rect, th: ^Theme, mx, my: f32, is_top: bool, dt: f32) -> (anim: bool) {
	p := &g_mcpx_page
	u := &g_mcpx_ui
	loc := app.locale
	page_refresh(app)
	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	px := pane.x + 28
	pw := max(260.0, pane.w - 56)
	menus := p.add_open || p.menu_open
	live := is_top && !menus && rect_contains(vp, mx, my)
	now := diri_now_unix()

	old_clip := dl.clip
	_ = clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)

	y := pane.y + 62 - scroll_shown(sa)
	add_lbl := mtr(loc, .Add)
	p.add_r = Rect{px, y, measure_text(add_lbl, 13.5, .Regular) + 32, 30}
	draw_ff_button(dl, p.add_r, add_lbl, .Outline, th, .Compact, (live && rect_contains(p.add_r, mx, my)) || p.add_open, false, false)
	// Actions next to Add: "Sign in to all (N)" when 2+ servers need auth, plus one-click import.
	p.signin_all_r = {}
	p.import_r = {}
	next_x := p.add_r.x + p.add_r.w + 8
	if !p.form_open {
		if need := mcpx_ui_pending_signins(u); need >= 2 {
			sl := fmt.tprintf("Sign in to all (%d)", need)
			sw := measure_text(sl, 13.0, .Regular) + 24
			p.signin_all_r = Rect{next_x, y, sw, 30}
			draw_ff_button(dl, p.signin_all_r, sl, .Primary, th, .Compact, live && rect_contains(p.signin_all_r, mx, my), false, false)
			next_x = p.signin_all_r.x + p.signin_all_r.w + 8
		}
		if il := mcpx_ui_import_label(loc, u.imports[:]); len(il) > 0 {
			iw := measure_text(il, 13.5, .Regular) + 24
			if next_x + iw <= px + pw {
				p.import_r = Rect{next_x, y + 3, iw, 24}
				draw_ff_button(dl, p.import_r, il, .Ghost, th, .Compact, live && rect_contains(p.import_r, mx, my), false, false)
			}
		}
	}
	y += p.add_r.h + 14

	if len(u.notice) > 0 {
		draw_text_ellipsized(dl, u.notice, px + 4, Rect{px + 4, y, pw - 8, 18}, pw - 8, 12.0, th.text_secondary, .Regular)
		y += 24
	}

	p.qr_cancel_r = {}
	p.qr_pwd_r = {}
	p.qr_pwd_submit_r = {}
	p.tg_creds_link_r = {}
	p.tg_creds_r = {}
	p.tg_creds_submit_r = {}
	p.tg_creds_cancel_r = {}
	if p.form_open do y = draw_form(dl, loc, px, y, min(pw, 440), th, mx, my, live)
	if p.tg_creds_open do y = draw_tg_creds(dl, loc, px, y, pw, th, mx, my, live)
	if len(u.qr_server) > 0 do y = draw_qr_pair(dl, loc, u, px, y, pw, th, mx, my, live)

	ROW_H :: f32(50)
	p.count = 0
	if p.rename_row >= len(u.servers) do p.rename_row = -1
	for &s, i in u.servers {
		if i >= MCPX_UI_ROWS do break
		p.count = i + 1
		p.id_len[i] = copy(p.ids[i][:], s.id)
		rr := Rect{px, y, pw, ROW_H}
		p.row_r[i] = rr
		menu_here := p.menu_open && p.menu_row == i
		hov := live && rect_contains(rr, mx, my)
		if hov || menu_here do draw_rect(dl, rr, th.hover_fill, 10.0)

		// Right to left: the switch, the ⋯ slot, then Sign in when it needs one.
		sw := Rect{rr.x + rr.w - 12 - skin_switch_w(), rr.y + 15, skin_switch_w(), 20}
		p.switch_r[i] = sw
		draw_settings_switch(dl, sw, s.enabled, live && rect_contains(sw, mx, my), th)
		more := Rect{sw.x - 10 - 26, rr.y + 13, 26, 24}
		p.more_r[i] = more
		if hov || menu_here {
			mh := live && rect_contains(more, mx, my)
			if mh || menu_here do draw_rect(dl, more, menu_here ? th.active_fill : th.hover_fill, 6.0)
			draw_ui_icon(dl, .Dots_Horizontal, more.x + more.w * 0.5, more.y + more.h * 0.5, 13.0, mh || menu_here ? th.text : th.text_muted)
			tip_hov(mh, more, tr(loc, .Ev_More), "", 7300 + i)
		}
		bx := more.x - 6
		p.signin_r[i] = {}
		p.turn_off_r[i] = {}
		if s.enabled && mcpx_ui_offers_sign_in(&s) && s.id != u.qr_server {
			sl := mtr(loc, .Sign_In)
			sw2 := measure_text(sl, 13.5, .Regular) + 24
			sr := Rect{bx - sw2, rr.y + 13, sw2, 24}
			draw_ff_button(dl, sr, sl, .Outline, th, .Compact, live && rect_contains(sr, mx, my), false, false)
			p.signin_r[i] = sr
			bx = sr.x - 6

			ol := mtr(loc, .Turn_Off)
			ow := measure_text(ol, 13.0, .Regular) + 20
			if bx - ow - (rr.x + 14) >= 140 {
				or := Rect{bx - ow, rr.y + 13, ow, 24}
				draw_ff_button(dl, or, ol, .Ghost, th, .Compact, live && rect_contains(or, mx, my), false, false)
				p.turn_off_r[i] = or
				bx = or.x - 6
			}
		}

		tx := rr.x + 14
		tw := bx - tx - 8
		if p.rename_row == i {
			r := Rect{tx - 6, rr.y + 5, min(tw, 320), 24}
			p.rename_r = r
			ime: [4]f32
			ph := ""
			if p.rename_key {
				if s.preset == OBSIDIAN_PRESET_KEY do ph = fmt.tprintf(mtr(loc, .Vault_For), s.name)
				else do ph = fmt.tprintf(mtr(loc, len(s.command) > 0 ? .Env_For : .Key_For), s.name)
			}
			draw_ff_text_input(dl, r, &g_mcpx_fields[3], ph, true, th, &ime, 7.0)
		} else {
			draw_text_ellipsized(dl, s.name, tx, Rect{tx, rr.y + 7, tw, 20}, tw, 13.0, th.text, .Regular)
		}
		words, bad := mcpx_ui_status_words(loc, &s, now)
		draw_text_ellipsized(dl, words, tx, Rect{tx, rr.y + 27, tw, 18}, tw, 12.0, bad ? th.text_secondary : th.text_muted, .Regular)
		y += ROW_H + 2
	}

	p.only_r, p.compact_r = {}, {}
	if len(u.servers) > 0 {
		y += 8
		draw_rect(dl, Rect{px, y, pw, 1}, th.border)
		y += 14
		switch_row :: proc(dl: ^Draw_List, label, tip_s: string, on: bool, x, y, w: f32, th: ^Theme, mx, my: f32, live: bool, key: int) -> Rect {
			t_r := Rect{x, y + 5, min(w - 60, measure_text(label, 13.5, .Regular) + 4), 20}
			draw_text_ellipsized(dl, label, x, t_r, w - 60, 13.5, th.text, .Regular)
			tip(t_r, tip_s, "", key, !live)
			r := Rect{x + w - 12 - skin_switch_w(), y + 5, skin_switch_w(), 20}
			draw_settings_switch(dl, r, on, live && rect_contains(r, mx, my), th)
			return r
		}
		p.only_r = switch_row(dl, mtr(loc, .Only_Diri), mtr(loc, .Tip_Only_Diri), u.only_diri, px + 14, y, pw - 14, th, mx, my, live, 7390)
		y += 36
		compact_on := u.compact || u.compact_auto
		p.compact_r = switch_row(dl, mtr(loc, .Compact), mtr(loc, .Tip_Compact), compact_on, px + 14, y, pw - 14, th, mx, my, live, 7391)
		if u.compact_auto && !u.compact_manual && u.total_tools > 0 {
			auto_lbl := fmt.tprintf(mtr(loc, .Compact_Auto), u.total_tools)
			draw_text_ellipsized(dl, auto_lbl, px + 14, Rect{px + 14, y + 25, pw - 74, 18}, pw - 74, 12.0, th.text_muted, .Regular)
			y += 50
		} else {
			y += 36
		}
	}

	dl.fade = old_fade
	dl.clip = old_clip
	sa.content_h = y + 12 - vp.y + scroll_shown(sa)
	if over := max(0, sa.content_h - vp.h); sa.offset > over {
		sa.offset = over
		anim = true
	}
	anim |= draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt)

	// Menus over everything.
	if p.add_open {
		n := len(MCPX_PRESETS) + 1
		w: f32 = 196
		h := f32(n) * 28 + 12 + 9
		a := p.add_r
		my0 := a.y + a.h + 4
		if my0 + h > pane.y + pane.h - 8 do my0 = a.y - h - 4
		p.add_menu_r = Rect{a.x, my0, w, h}
		draw_surface(dl, p.add_menu_r, 4, 12.0, th, 2)
		iy := my0 + 6
		p.add_items = n
		for k in 0 ..< n {
			if k == n - 1 {
				draw_rect(dl, Rect{a.x + 12, iy + 4, w - 24, 1}, th.border)
				iy += 9
			}
			ir := Rect{a.x + 6, iy, w - 12, 28}
			p.add_item_r[k] = ir
			if is_top && rect_contains(ir, mx, my) do draw_rect(dl, ir, th.hover_fill, 8.0)
			lbl := k < n - 1 ? MCPX_PRESETS[k].name : mtr(loc, .Other)
			draw_text_ellipsized(dl, lbl, ir.x + 10, ir, w - 24, 13.0, th.text, .Regular)
			iy += 28
		}
	}
	if p.menu_open && p.menu_row < len(u.servers) {
		s := &u.servers[p.menu_row]
		n := 0
		p.menu_items = {}
		p.menu_items[n] = .Rename;n += 1
		if !s.signed_in {p.menu_items[n] = .Key;n += 1}
		if s.signed_in {p.menu_items[n] = .Sign_Out;n += 1}
		if len(s.plugin) == 0 {p.menu_items[n] = .Remove;n += 1} // one from a plugin goes with it
		w: f32 = 180
		h := f32(n) * 28 + 12
		a := p.menu_anchor
		x := a.x + a.w - w
		my0 := a.y + a.h + 4
		if my0 + h > pane.y + pane.h - 8 do my0 = a.y - h - 4
		p.menu_r = Rect{x, my0, w, h}
		draw_surface(dl, p.menu_r, 4, 12.0, th, 2)
		for k in 0 ..< n {
			ir := Rect{x + 6, my0 + 6 + f32(k) * 28, w - 12, 28}
			p.menu_item_r[k] = ir
			if is_top && rect_contains(ir, mx, my) do draw_rect(dl, ir, th.hover_fill, 8.0)
			lbl: string
			col := th.text
			#partial switch p.menu_items[k] {
			case .Rename:   lbl = mtr(loc, .Rename)
			case .Key:
				if s.preset == OBSIDIAN_PRESET_KEY do lbl = mtr(loc, .Set_Vault)
				else do lbl = mtr(loc, len(s.command) > 0 ? .Set_Env : .Set_Key)
			case .Sign_Out: lbl = mtr(loc, .Sign_Out)
			case .Remove:   lbl, col = mtr(loc, .Remove), skin_danger()
			}
			draw_text_ellipsized(dl, lbl, ir.x + 10, ir, w - 24, 13.0, col, .Regular)
		}
	} else {
		p.menu_open = false
	}
	return
}

mcpx_settings_open_form :: proc(preset: string) {
	form_reset(preset)
}

@(private = "file")
form_reset :: proc(preset: string) {
	p := &g_mcpx_page
	for i in 0 ..< 3 do field_clear(&g_mcpx_fields[i])
	p.form_preset = preset
	p.form_open = true
	p.focus = 0
	if pr, ok := mcpx_preset(preset); ok {
		field_append_text(&g_mcpx_fields[0], pr.name)
		if preset == OBSIDIAN_PRESET_KEY {
			if _, vpath, found := obsidian_discover_first_vault(); found {
				field_append_text(&g_mcpx_fields[1], vpath)
			}
			p.focus = 1
		} else {
			field_append_text(&g_mcpx_fields[1], pr.url)
			p.focus = 2
		}
	}
}

@(private = "file")
form_close :: proc() {
	p := &g_mcpx_page
	p.form_open = false
	p.focus = -1
	for i in 0 ..< 3 do field_clear(&g_mcpx_fields[i])
}

@(private = "file")
form_submit :: proc(app: ^App_State) {
	p := &g_mcpx_page
	j := mcpx_ui_form_json(p.form_preset, field_str(&g_mcpx_fields[0]), field_str(&g_mcpx_fields[1]), field_str(&g_mcpx_fields[2]))
	if len(j) == 0 do return
	g_mcpx_ui.after_add = true
	g_mcpx_ui.count_added = len(g_mcpx_ui.servers)
	_ = daemon_client_write_line(&app.client, j)
	form_close()
}

@(private = "file")
rename_start :: proc(i: int, key := false) {
	p := &g_mcpx_page
	s := server_by_id(row_id(i))
	if s == nil do return
	field_clear(&g_mcpx_fields[3])
	if !key {
		field_append_text(&g_mcpx_fields[3], s.name)
		field_select_all(&g_mcpx_fields[3])
	} else if s.preset == OBSIDIAN_PRESET_KEY && len(s.vault) > 0 {
		field_append_text(&g_mcpx_fields[3], s.vault)
		field_select_all(&g_mcpx_fields[3])
	}
	p.rename_row = i
	p.rename_key = key
	p.focus = 3
}

@(private = "file")
rename_commit :: proc(app: ^App_State) {
	p := &g_mcpx_page
	i := p.rename_row
	p.rename_row = -1
	p.focus = p.form_open ? 0 : -1
	if i < 0 || i >= p.count do return
	name := strings.trim_space(field_str(&g_mcpx_fields[3]))
	s := server_by_id(row_id(i))
	if p.rename_key {
		if s != nil do if j := mcpx_ui_key_json(s, name); len(j) > 0 {
			_ = daemon_client_write_line(&app.client, j)
			mcpx_client_send_id(&app.client, "mcpx_check", s.id) // see whether it lets us in now
		}
		field_clear(&g_mcpx_fields[3])
		return
	}
	if s == nil || len(name) == 0 || name == s.name do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"mcpx_upsert","server":{"id":`)
	json_write_str(&sb, s.id)
	strings.write_string(&sb, `,"name":`)
	json_write_str(&sb, name)
	strings.write_string(&sb, "}}")
	s.name = strings.clone(name, virtual.arena_allocator(&g_mcpx_ui.arena)) // shown at once; the daemon's echo confirms
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
}

// True when the click hit an MCP servers control (an open menu takes every click).
mcpx_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	p := &g_mcpx_page
	u := &g_mcpx_ui
	c := &app.client
	hit :: proc(r: Rect, x, y: f32) -> bool {return r.w > 0 && rect_contains(r, x, y)}
	if p.add_open {
		p.add_open = false
		for k in 0 ..< p.add_items do if hit(p.add_item_r[k], x, y) {
			if k == p.add_items - 1 {
				form_reset("")
			} else if pr := MCPX_PRESETS[k]; pr.auth == .Headers || pr.key == OBSIDIAN_PRESET_KEY {
				form_reset(pr.key) // GitHub needs its token; Obsidian needs its vault folder
			} else {
				mcpx_client_add_preset(c, pr.key)
			}
		}
		return true
	}
	if p.menu_open {
		p.menu_open = false
		if p.menu_row >= p.count do return true
		id := row_id(p.menu_row)
		for k in 0 ..< len(p.menu_items) do if hit(p.menu_item_r[k], x, y) {
			#partial switch p.menu_items[k] {
			case .Rename:   rename_start(p.menu_row)
			case .Key:      rename_start(p.menu_row, key = true)
			case .Sign_Out: mcpx_client_send_id(c, "mcpx_signout", id)
			case .Remove:   mcpx_client_send_id(c, "mcpx_delete", id)
			}
		}
		return true
	}
	if p.rename_row >= 0 && !hit(p.rename_r, x, y) do rename_commit(app)
	if hit(p.rename_r, x, y) && p.rename_row >= 0 do return true
	if hit(p.add_r, x, y) {
		p.add_open = true
		return true
	}
	if hit(p.signin_all_r, x, y) {
		mcpx_client_connect_all(c, false, mcpx_active_cwd(app))
		return true
	}
	if hit(p.import_r, x, y) {
		mcpx_client_connect_all(c, true, mcpx_active_cwd(app))
		return true
	}
	if hit(p.qr_cancel_r, x, y) {
		field_clear(&g_mcpx_fields[6])
		_ = daemon_client_write_line(c, `{"op":"mcpx_signin_cancel"}`)
		return true
	}
	if hit(p.qr_pwd_r, x, y) {
		p.focus = 6
		return true
	}
	if hit(p.qr_pwd_submit_r, x, y) {
		tg_pwd_submit(app)
		return true
	}
	if p.tg_creds_open {
		if hit(p.tg_creds_link_r, x, y) {
			diri_os_open_url(TELEGRAM_APPS_URL)
			return true
		}
		for i in 0 ..< 2 do if hit(p.tg_creds_r[i], x, y) {
			p.focus = 4 + i
			return true
		}
		if hit(p.tg_creds_submit_r, x, y) {
			tg_creds_submit(app)
			return true
		}
		if hit(p.tg_creds_cancel_r, x, y) {
			tg_creds_close()
			return true
		}
	}
	if p.form_open {
		for i in 0 ..< 3 do if hit(p.field_r[i], x, y) {
			p.focus = i
			return true
		}
		if hit(p.submit_r, x, y) {
			form_submit(app)
			return true
		}
		if hit(p.cancel_r, x, y) {
			form_close()
			return true
		}
	}
	for i in 0 ..< p.count {
		s := server_by_id(row_id(i))
		if s == nil do continue
		if hit(p.switch_r[i], x, y) {
			s.enabled = !s.enabled // shown at once; the daemon's echo confirms
			mcpx_client_set_enabled(c, s.id, s.enabled)
			return true
		}
		if hit(p.turn_off_r[i], x, y) {
			s.enabled = false // shown at once; the daemon's echo confirms
			mcpx_client_set_enabled(c, s.id, false)
			return true
		}
		if hit(p.signin_r[i], x, y) {
			if s.preset == TELEGRAM_PRESET_KEY && !s.has_creds {
				tg_creds_open(s.id)
			} else {
				mcpx_client_send_id(c, "mcpx_signin", s.id)
			}
			return true
		}
		if hit(p.more_r[i], x, y) {
			p.menu_open = true
			p.menu_row = i
			p.menu_anchor = p.more_r[i]
			return true
		}
	}
	if hit(p.only_r, x, y) {
		u.only_diri = !u.only_diri
		_ = daemon_client_write_line(c, fmt.tprintf(`{{"op":"mcpx_settings","only_diri":%v}}`, u.only_diri))
		return true
	}
	if hit(p.compact_r, x, y) {
		next := !(u.compact || u.compact_auto)
		u.compact = next
		u.compact_auto = false
		u.compact_manual = true
		_ = daemon_client_write_line(c, fmt.tprintf(`{{"op":"mcpx_settings","compact":%v,"compact_manual":true}}`, next))
		return true
	}
	return false
}

@(private = "file")
on_page :: proc(app: ^App_State) -> bool {
	return app.settings_tab == .Mcp && settings_on_top(app)
}

// Esc closes a menu, the rename, then the form, before it closes Settings.
mcpx_settings_escape :: proc(app: ^App_State) -> bool {
	if !on_page(app) do return false
	p := &g_mcpx_page
	switch {
	case p.add_open:        p.add_open = false
	case p.menu_open:       p.menu_open = false
	case p.rename_row >= 0: p.rename_row = -1; p.focus = p.form_open ? 0 : -1
	case p.tg_creds_open:   tg_creds_close()
	case p.form_open:       form_close()
	case len(g_mcpx_ui.qr_server) > 0:
		field_clear(&g_mcpx_fields[6])
		_ = daemon_client_write_line(&app.client, `{"op":"mcpx_signin_cancel"}`)
	case:                   return false
	}
	return true
}

@(private = "file")
focused_field :: proc() -> ^Text_Field {
	p := &g_mcpx_page
	if p.rename_row >= 0 do return &g_mcpx_fields[3]
	if p.tg_creds_open && (p.focus == 4 || p.focus == 5) do return &g_mcpx_fields[p.focus]
	if len(g_mcpx_ui.qr_server) > 0 && g_mcpx_ui.qr_status == "password_needed" && p.focus == 6 do return &g_mcpx_fields[6]
	if p.form_open && p.focus >= 0 && p.focus < 3 do return &g_mcpx_fields[p.focus]
	return nil
}

// Typing into the form or a rename while the page is on top.
mcpx_settings_key :: proc(app: ^App_State, e: Event) -> bool {
	if !on_page(app) do return false
	p := &g_mcpx_page
	fld := focused_field()
	if fld == nil do return false
	h := field_history_for(fld, p.rename_row >= 0 ? i64(100 + p.rename_row) : i64(p.focus))
	field_history_sync(h, app.elapsed_sec)
	#partial switch e.key {
	case .Escape:
		return mcpx_settings_escape(app)
	case .Enter:
		if p.rename_row >= 0 do rename_commit(app)
		else if p.tg_creds_open do tg_creds_submit(app)
		else if p.focus == 6 do tg_pwd_submit(app)
		else do form_submit(app)
		return true
	case .Tab:
		if p.tg_creds_open {
			p.focus = p.focus == 4 ? 5 : 4
		} else if p.rename_row < 0 && p.form_open {
			n := p.form_preset == OBSIDIAN_PRESET_KEY ? 2 : 3
			p.focus = (p.focus + ((e.mods & MOD_SHIFT) != 0 ? n - 1 : 1)) % n
		}
		return true
	}
	if cmd := edit_cmd_from_key(e.key, e.mods); cmd != .None {
		if cmd == .Paste || cmd == .Paste_Inline {
			buf: [4096]u8
			n := diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf)))
			if n > 0 && field_append_text(fld, strings.trim_space(string(buf[:n]))) do field_history_sync(h, app.elapsed_sec)
		} else if _, changed := edit_field_apply(fld, cmd, false, h, app.elapsed_sec); changed {
			field_history_sync(h, app.elapsed_sec)
		}
		return true
	}
	field_handle_event(fld, e)
	return true
}

mcpx_settings_text :: proc(app: ^App_State, e: Event) -> bool {
	if !on_page(app) do return false
	fld := focused_field()
	if fld == nil do return false
	p := &g_mcpx_page
	if e.kind == .Text do field_history_sync(field_history_for(fld, p.rename_row >= 0 ? i64(100 + p.rename_row) : i64(p.focus)), app.elapsed_sec)
	field_handle_event(fld, e)
	return true
}

// Settings rail glyph: a plug, in the rail's stroke weight.
draw_mcp_icon :: proc(dl: ^Draw_List, cx, cy: f32, c: Color) {
	clear_c := Color{0, 0, 0, 0}
	draw_rect(dl, Rect{cx - 2.9, cy - 6.5, 1.3, 3.6}, c, 0.6) // prongs
	draw_rect(dl, Rect{cx + 1.6, cy - 6.5, 1.3, 3.6}, c, 0.6)
	draw_rect(dl, Rect{cx - 4.8, cy - 3.2, 9.6, 6.0}, clear_c, 2.4, c, 1.3) // body
	draw_rect(dl, Rect{cx - 0.65, cy + 2.6, 1.3, 4.2}, c, 0.6) // cord
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_mcpx_settings_strings_complete :: proc(t: ^testing.T) {
	for l in Locale do for s in Mcpx_Str do testing.expect(t, len(mtr(l, s)) > 0)
}

@(test)
test_mcpx_settings_status_words :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	now := i64(1_800_000_000)
	s := Mcpx_Ui_Server{enabled = true, auth = "oauth", preset = "slack", status = "idle", url = "https://mcp.slack.com/mcp"}
	w, bad := mcpx_ui_status_words(.EN, &s, now)
	testing.expect(t, w == "Needs sign-in" && bad)
	testing.expect(t, mcpx_ui_offers_sign_in(&s))
	s.signed_in, s.status, s.tools = true, "ready", 23
	w, bad = mcpx_ui_status_words(.EN, &s, now)
	testing.expect_value(t, w, "23 tools")
	testing.expect(t, !bad && !mcpx_ui_offers_sign_in(&s))
	s.last_used = now - 300
	w, _ = mcpx_ui_status_words(.EN, &s, now)
	testing.expect(t, strings.has_prefix(w, "23 tools, last used ") && strings.has_suffix(w, " ago"))
	s.tools, s.last_used = 1, 0
	w, _ = mcpx_ui_status_words(.EN, &s, now)
	testing.expect_value(t, w, "1 tool")
	s.enabled = false
	w, bad = mcpx_ui_status_words(.EN, &s, now)
	testing.expect(t, w == "Off" && !bad)
	// A custom server that signs in with OAuth offers it before its first connection (#1363);
	// one without a login waits for the server to ask.
	c := Mcpx_Ui_Server{enabled = true, auth = "oauth", status = "idle", url = "https://example.com/mcp"}
	testing.expect(t, mcpx_ui_offers_sign_in(&c))
	w, _ = mcpx_ui_status_words(.EN, &c, now)
	testing.expect_value(t, w, "Needs sign-in")
	c.auth = "none"
	testing.expect(t, !mcpx_ui_offers_sign_in(&c))
	w, _ = mcpx_ui_status_words(.EN, &c, now)
	testing.expect_value(t, w, "Not connected yet")
	c.status = "sign_in"
	testing.expect(t, mcpx_ui_offers_sign_in(&c))
	c.status, c.error = "failed", "Couldn't reach mcp.linear.app."
	c.auth = "none"
	w, bad = mcpx_ui_status_words(.EN, &c, now)
	testing.expect(t, w == "Couldn't reach mcp.linear.app" && bad)
	l := Mcpx_Ui_Server{enabled = true, auth = "none", status = "idle", command = "npx"}
	w, _ = mcpx_ui_status_words(.EN, &l, now)
	testing.expect_value(t, w, "Starts when an agent needs it")
}

@(test)
test_mcpx_settings_form :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	url, cmd, args := mcpx_ui_parse_target("  https://mcp.example.com/mcp ")
	testing.expect(t, url == "https://mcp.example.com/mcp" && cmd == "" && len(args) == 0)
	url, cmd, args = mcpx_ui_parse_target(`npx -y @scope/files "/Users/sam/My Notes"`)
	testing.expect(t, url == "" && cmd == "npx" && len(args) == 3)
	testing.expect_value(t, args[2], "/Users/sam/My Notes")
	_, cmd, _ = mcpx_ui_parse_target("   ")
	testing.expect_value(t, cmd, "")
	env := mcpx_ui_parse_env("TOKEN=abc =x NOEQ DEBUG=")
	testing.expect(t, len(env) == 2 && env[0] == {"TOKEN", "abc"} && env[1] == {"DEBUG", ""})

	testing.expect_value(t, mcpx_ui_form_json("", "x", "  ", ""), "")
	testing.expect_value(t, mcpx_ui_form_json("", "Docs", "https://d.example/mcp", ""), `{"op":"mcpx_upsert","server":{"name":"Docs","url":"https://d.example/mcp","auth":"oauth"}}`)
	testing.expect_value(t, mcpx_ui_form_json("github", "GitHub", "https://api.githubcopilot.com/mcp/", "ghp_1"), `{"op":"mcpx_upsert","server":{"preset":"github","name":"GitHub","url":"https://api.githubcopilot.com/mcp/","auth":"headers","headers":{"Authorization":"Bearer ghp_1"}}}`)
	testing.expect_value(t, mcpx_ui_form_json("", "", "uvx files --root /tmp", "ROOT=/tmp"), `{"op":"mcpx_upsert","server":{"name":"","command":"uvx","args":["files","--root","/tmp"],"auth":"none","env":{"ROOT":"/tmp"}}}`)
	// A key for one that is already there.
	remote, here := Mcpx_Ui_Server{id = "m1", url = "https://d.example/mcp"}, Mcpx_Ui_Server{id = "m2", command = "uvx"}
	testing.expect_value(t, mcpx_ui_key_json(&remote, " k1 "), `{"op":"mcpx_upsert","server":{"id":"m1","auth":"headers","headers":{"Authorization":"Bearer k1"}}}`)
	testing.expect_value(t, mcpx_ui_key_json(&here, "TOKEN=k2"), `{"op":"mcpx_upsert","server":{"id":"m2","env":{"TOKEN":"k2"}}}`)
	testing.expect_value(t, mcpx_ui_key_json(&here, "k2"), "")
	// The daemon's event, read back.
	ev := `{"ev":"mcpx","only_diri":true,"compact":false,"port":1,"servers":[{"id":"m1","name":"Slack — Team A","slug":"slack-team-a","preset":"slack","url":"https://mcp.slack.com/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"ready","tools":23,"error":""}],"activity":[{"at":1800000000000,"ms":5,"ok":true,"session":"s","server":"m1","tool":"x"}]}`
	v, _ := json.parse(transmute([]u8)ev, allocator = context.temp_allocator)
	u: Mcpx_Ui
	defer virtual.arena_destroy(&u.arena)
	mcpx_ui_parse(&u, v.(json.Object))
	testing.expect(t, u.only_diri && !u.compact && len(u.servers) == 1)
	testing.expect(t, u.servers[0].name == "Slack — Team A" && u.servers[0].tools == 23 && u.servers[0].last_used == 1_800_000_000)
	imps := []Mcpx_Ui_Import{{from = "Claude Code", name = "a"}, {from = "Codex", name = "b"}, {from = "Claude Code", name = "c"}}
	testing.expect_value(t, mcpx_ui_import_label(.EN, imps), "Import 3 from Claude Code and Codex")
	testing.expect_value(t, mcpx_ui_import_label(.EN, imps[1:2]), "Import 1 from Codex")
}
