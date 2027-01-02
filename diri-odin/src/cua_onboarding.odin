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

CUA_OB_POLL_MS       :: 750.0
CUA_OB_HAS_MAC_STEPS :: ODIN_OS == .Darwin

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
	copied_dir_t:       f32,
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
	perm_repeat:        bool, // a new opening needs a reading of its own
	perm_looked_at:     time.Tick,

	// Headless / screenshot override (never touches OS)
	sim:                bool,

	// Hit rects refreshed every frame
	dlg_r:              Rect,
	close_r:            Rect,
	primary_r:          Rect,
	secondary_r:        Rect,
	tertiary_r:         Rect,
	copy_dir_r:         Rect,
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
	Br_Step_1,
	Br_Step_2,
	Br_Open_Btn,
	Br_Open_Again,
	Br_Waiting,
	Br_Copy_Url,
	Br_Copy_Path,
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
	Ready_Body_Browser,
	Ready_Browser,
	Ready_Desktop,
	Done,
	Try_Test,
	Back,
}

@(private = "file")
ob_t :: proc(loc: Locale, s: Ob_Str) -> string {
	en := [Ob_Str]string{
		.Step_Of             = "%d of %d",
		.Move_Title          = "Move Diri to Applications",
		.Move_Body_Dmg       = "Diri is running from the disk image. Move it to Applications so updates and Mac permissions keep working.",
		.Move_Body_Downloads = "Diri is running from Downloads. Move it to Applications so updates and Mac permissions keep working.",
		.Move_Body_Desktop   = "Diri is running from Desktop. Move it to Applications so updates and Mac permissions keep working.",
		.Move_Body_General   = "Move Diri to Applications so updates and Mac permissions keep working.",
		.Move_Primary        = "Move and reopen",
		.Moving              = "Moving…",
		.Not_Now             = "Not now",
		.Intro_Title         = "Where can agents work?",
		.Intro_Body          = "Agents work in the background. You can stop them in the chat.",
		.Scope_Browser       = "Your browser",
		.Scope_Browser_Sub   = "Use sites you're signed in to. Agents ask before using an open tab.",
		.Scope_Desktop       = "Mac apps",
		.Scope_Desktop_Sub   = "Click and type in apps like Mail or Finder. Requires two Mac permissions.",
		.Continue            = "Continue",
		.Br_Title            = "Add Diri to %s",
		.Br_Title_Fallback   = "Add Diri to your browser",
		.Br_Safari_Note      = "Safari can't run background agents. Use %s instead.",
		.Br_Cws_Body         = "Click Add to Chrome on the page that opens. Diri connects automatically once it's installed.",
		.Br_Cws_Btn          = "Open Chrome Web Store",
		.Br_Step_1           = "1. On the extensions page, turn on Developer mode.",
		.Br_Step_2           = "2. Drag the selected folder from Finder onto that page." when ODIN_OS == .Darwin else "2. Click Load unpacked and choose %s.",
		.Br_Open_Btn         = "Open %s and " + FILES_APP,
		.Br_Open_Again       = "Open again",
		.Br_Waiting          = "Waiting for %s…",
		.Br_Copy_Url         = "Copy %s",
		.Br_Copy_Path        = "Copy folder path",
		.Br_Copied           = "Copied",
		.Br_None_Title       = "Choose a supported browser",
		.Br_None_Body        = "Install Chrome, Brave, or Arc to use Diri’s browser extension." when ODIN_OS == .Darwin else "Install Chrome, Edge, or Brave to use Diri’s browser extension." when ODIN_OS == .Windows else "Install Chrome, Chromium, or Brave to use Diri’s browser extension.",
		.Br_Download_Chrome  = "Download Google Chrome",
		.Br_Skip             = "Skip browser for now",
		.Br_Connected        = "Connected",
		.Ax_Title            = "Allow Diri to click and type",
		.Ax_Body             = "In the window that opens, turn on the switch next to Diri. Your Mac may ask for Touch ID or your password.",
		.Ax_Btn              = "Open Accessibility settings",
		.Ax_Waiting          = "Waiting for Accessibility…",
		.Open_Settings_Again = "Open settings again",
		.Sr_Title            = "Allow Diri to see app windows",
		.Sr_Body             = "Turn on Diri in System Settings. If your Mac asks, choose Quit & Reopen to return to setup.",
		.Sr_Btn              = "Open Screen Recording settings",
		.Sr_Waiting          = "Waiting for Screen Recording…",
		.Ready_Title         = "Computer use is ready",
		.Ready_Body          = "Ask any agent to open a site or use an app.",
		.Ready_Body_Browser  = "Ask any agent to open a site in your browser.",
		.Ready_Browser       = "Your browser",
		.Ready_Desktop       = "Mac apps" when ODIN_OS == .Darwin else "Desktop apps",
		.Done                = "Done",
		.Try_Test            = "Try a quick test",
		.Back                = "Back",
	}
	es := [Ob_Str]string{
		.Step_Of             = "%d de %d",
		.Move_Title          = "Mover Diri a Aplicaciones",
		.Move_Body_Dmg       = "Diri se está ejecutando desde la imagen de disco. Muévelo a Aplicaciones para que las actualizaciones y los permisos del Mac sigan funcionando.",
		.Move_Body_Downloads = "Diri se está ejecutando desde Descargas. Muévelo a Aplicaciones para que las actualizaciones y los permisos del Mac sigan funcionando.",
		.Move_Body_Desktop   = "Diri se está ejecutando desde el Escritorio. Muévelo a Aplicaciones para que las actualizaciones y los permisos del Mac sigan funcionando.",
		.Move_Body_General   = "Mueve Diri a Aplicaciones para que las actualizaciones y los permisos del Mac sigan funcionando.",
		.Move_Primary        = "Mover y volver a abrir",
		.Moving              = "Moviendo…",
		.Not_Now             = "Ahora no",
		.Intro_Title         = "¿Dónde pueden trabajar los agentes?",
		.Intro_Body          = "Los agentes trabajan en segundo plano. Puedes detenerlos desde el chat.",
		.Scope_Browser       = "Tu navegador",
		.Scope_Browser_Sub   = "Usar sitios donde ya has iniciado sesión. Los agentes piden permiso para usar una pestaña abierta.",
		.Scope_Desktop       = "Apps del Mac",
		.Scope_Desktop_Sub   = "Hacer clic y escribir en apps como Mail o Finder. Requiere dos permisos del Mac.",
		.Continue            = "Continuar",
		.Br_Title            = "Añadir Diri a %s",
		.Br_Title_Fallback   = "Añadir Diri a tu navegador",
		.Br_Safari_Note      = "Safari no puede ejecutar agentes en segundo plano. Usa %s en su lugar.",
		.Br_Cws_Body         = "Haz clic en Añadir a Chrome en la página que se abre. Diri se conecta automáticamente.",
		.Br_Cws_Btn          = "Abrir Chrome Web Store",
		.Br_Step_1           = "1. En la página de extensiones, activa el modo de desarrollador.",
		.Br_Step_2           = "2. Arrastra la carpeta seleccionada en Finder a esa página." when ODIN_OS == .Darwin else "2. Haz clic en Cargar descomprimida y elige %s.",
		.Br_Open_Btn         = "Abrir %s y Finder" when ODIN_OS == .Darwin else "Abrir %s y Explorador de archivos" when ODIN_OS == .Windows else "Abrir %s y Archivos",
		.Br_Open_Again       = "Abrir de nuevo",
		.Br_Waiting          = "Esperando a %s…",
		.Br_Copy_Url         = "Copiar %s",
		.Br_Copy_Path        = "Copiar ruta",
		.Br_Copied           = "Copiado",
		.Br_None_Title       = "Elige un navegador compatible",
		.Br_None_Body        = "Instala Chrome, Brave o Arc para usar la extensión de Diri." when ODIN_OS == .Darwin else "Instala Chrome, Edge o Brave para usar la extensión de Diri." when ODIN_OS == .Windows else "Instala Chrome, Chromium o Brave para usar la extensión de Diri.",
		.Br_Download_Chrome  = "Descargar Google Chrome",
		.Br_Skip             = "Omitir navegador por ahora",
		.Br_Connected        = "Conectado",
		.Ax_Title            = "Permitir que Diri haga clic y escriba",
		.Ax_Body             = "En la ventana que se abre, activa el interruptor junto a Diri. Tu Mac puede pedir Touch ID o tu contraseña.",
		.Ax_Btn              = "Abrir ajustes de Accesibilidad",
		.Ax_Waiting          = "Esperando Accesibilidad…",
		.Open_Settings_Again = "Abrir ajustes de nuevo",
		.Sr_Title            = "Permitir que Diri vea ventanas",
		.Sr_Body             = "Activa Diri en Ajustes del Sistema. Si el Mac te lo pide, elige Salir y volver a abrir para continuar.",
		.Sr_Btn              = "Abrir ajustes de Grabación de pantalla",
		.Sr_Waiting          = "Esperando Grabación de pantalla…",
		.Ready_Title         = "Listo para usar tu " + MACHINE_ES,
		.Ready_Body          = "Pide a cualquier agente que abra una web o use una app.",
		.Ready_Body_Browser  = "Pide a cualquier agente que abra una web en tu navegador.",
		.Ready_Browser       = "Tu navegador",
		.Ready_Desktop       = "Apps del Mac" when ODIN_OS == .Darwin else "Apps de escritorio",
		.Done                = "Listo",
		.Try_Test            = "Hacer una prueba rápida",
		.Back                = "Atrás",
	}
	zh := [Ob_Str]string{
		.Step_Of             = "第 %d 步，共 %d 步",
		.Move_Title          = "将 Diri 移到“应用程序”",
		.Move_Body_Dmg       = "Diri 正从磁盘映像运行。请移到“应用程序”文件夹，这样更新和 Mac 权限才能正常工作。",
		.Move_Body_Downloads = "Diri 正从“下载”文件夹运行。请移到“应用程序”文件夹，这样更新和 Mac 权限才能正常工作。",
		.Move_Body_Desktop   = "Diri 正从桌面运行。请移到“应用程序”文件夹，这样更新和 Mac 权限才能正常工作。",
		.Move_Body_General   = "请将 Diri 移到“应用程序”文件夹，这样更新和 Mac 权限才能正常工作。",
		.Move_Primary        = "移动并重新打开",
		.Moving              = "正在移动…",
		.Not_Now             = "以后再说",
		.Intro_Title         = "允许智能体在哪里操作？",
		.Intro_Body          = "智能体在后台操作。你可以随时在对话中点击停止。",
		.Scope_Browser       = "你的浏览器",
		.Scope_Browser_Sub   = "在已登录的网站上操作。使用已打开的标签页前，智能体会先询问你。",
		.Scope_Desktop       = "Mac 应用",
		.Scope_Desktop_Sub   = "在邮件、访达等应用中点击和输入。需要开启两项 Mac 权限。",
		.Continue            = "继续",
		.Br_Title            = "将 Diri 添加到 %s",
		.Br_Title_Fallback   = "将 Diri 添加到浏览器",
		.Br_Safari_Note      = "Safari 无法运行后台智能体，请使用 %s。",
		.Br_Cws_Body         = "在打开的页面中点击“添加至 Chrome”，安装完成后 Diri 会自动连接。",
		.Br_Cws_Btn          = "打开 Chrome 应用店",
		.Br_Step_1           = "1. 在扩展程序页面开启“开发者模式”。",
		.Br_Step_2           = "2. 将访达中选中的文件夹拖到该页面。" when ODIN_OS == .Darwin else "2. 点击“加载已解压的扩展程序”并选择 %s。",
		.Br_Open_Btn         = "打开 %s 和访达" when ODIN_OS == .Darwin else "打开 %s 和文件资源管理器" when ODIN_OS == .Windows else "打开 %s 和文件",
		.Br_Open_Again       = "再次打开",
		.Br_Waiting          = "正在等待 %s 连接…",
		.Br_Copy_Url         = "复制 %s",
		.Br_Copy_Path        = "复制路径",
		.Br_Copied           = "已复制",
		.Br_None_Title       = "选择支持的浏览器",
		.Br_None_Body        = "安装 Chrome、Brave 或 Arc 即可使用 Diri 浏览器扩展。" when ODIN_OS == .Darwin else "安装 Chrome、Edge 或 Brave 即可使用 Diri 浏览器扩展。" when ODIN_OS == .Windows else "安装 Chrome、Chromium 或 Brave 即可使用 Diri 浏览器扩展。",
		.Br_Download_Chrome  = "下载 Google Chrome",
		.Br_Skip             = "暂时跳过浏览器",
		.Br_Connected        = "已连接",
		.Ax_Title            = "允许 Diri 点击和输入",
		.Ax_Body             = "在打开的窗口中开启 Diri 旁的开关，Mac 可能会要求触控 ID 或密码。",
		.Ax_Btn              = "打开辅助功能设置",
		.Ax_Waiting          = "正在等待辅助功能权限…",
		.Open_Settings_Again = "再次打开设置",
		.Sr_Title            = "允许 Diri 查看应用窗口",
		.Sr_Body             = "在系统设置中开启 Diri。如果 Mac 显示提示，请选择“退出并重新打开”以继续设置。",
		.Sr_Btn              = "打开屏幕录制设置",
		.Sr_Waiting          = "正在等待屏幕录制权限…",
		.Ready_Title         = "电脑操作已就绪",
		.Ready_Body          = "现在可以让任意智能体打开网页或操作应用。",
		.Ready_Body_Browser  = "现在可以让任意智能体在浏览器中打开网页。",
		.Ready_Browser       = "你的浏览器",
		.Ready_Desktop       = "Mac 应用" when ODIN_OS == .Darwin else "桌面应用",
		.Done                = "完成",
		.Try_Test            = "快速试一下",
		.Back                = "返回",
	}
	ja := [Ob_Str]string{
		.Step_Of             = "%d / %d",
		.Move_Title          = "Diri を「アプリケーション」に移動",
		.Move_Body_Dmg       = "Diri はディスクイメージから実行されています。アップデートや Mac の権限を正常に機能させるため、「アプリケーション」に移動してください。",
		.Move_Body_Downloads = "Diri は「ダウンロード」から実行されています。アップデートや Mac の権限を正常に機能させるため、「アプリケーション」に移動してください。",
		.Move_Body_Desktop   = "Diri はデスクトップから実行されています。アップデートや Mac の権限を正常に機能させるため、「アプリケーション」に移動してください。",
		.Move_Body_General   = "アップデートや Mac の権限を正常に機能させるため、Diri を「アプリケーション」に移動してください。",
		.Move_Primary        = "移動して再開",
		.Moving              = "移動中…",
		.Not_Now             = "今はしない",
		.Intro_Title         = "エージェントの作業範囲",
		.Intro_Body          = "エージェントはバックグラウンドで動作します。チャットからいつでも停止できます。",
		.Scope_Browser       = "ブラウザ",
		.Scope_Browser_Sub   = "サインイン済みのサイトを使用します。開いているタブを使う前に確認します。",
		.Scope_Desktop       = "Mac アプリ",
		.Scope_Desktop_Sub   = "メールや Finder などのアプリでクリックや入力を行います。Mac の権限が 2 つ必要です。",
		.Continue            = "続ける",
		.Br_Title            = "%s に Diri を追加",
		.Br_Title_Fallback   = "ブラウザに Diri を追加",
		.Br_Safari_Note      = "Safari ではバックグラウンドエージェントを実行できません。代わりに %s を使用してください。",
		.Br_Cws_Body         = "開いたページで「Chrome に追加」をクリックしてください。インストール後、Diri が自動で接続します。",
		.Br_Cws_Btn          = "Chrome ウェブストアを開く",
		.Br_Step_1           = "1. 拡張機能ページで「デベロッパーモード」をオンにします。",
		.Br_Step_2           = "2. Finder で選択されたフォルダをそのページへドラッグします。" when ODIN_OS == .Darwin else "2.「パッケージ化されていない拡張機能を読み込む」をクリックし、%s を選択します。",
		.Br_Open_Btn         = "%s と Finder を開く" when ODIN_OS == .Darwin else "%s とエクスプローラーを開く" when ODIN_OS == .Windows else "%s とフォルダを開く",
		.Br_Open_Again       = "もう一度開く",
		.Br_Waiting          = "%s を待機中…",
		.Br_Copy_Url         = "%s をコピー",
		.Br_Copy_Path        = "フォルダのパスをコピー",
		.Br_Copied           = "コピー済み",
		.Br_None_Title       = "対応ブラウザを選択",
		.Br_None_Body        = "Diri のブラウザ拡張機能を使うには Chrome、Brave、または Arc をインストールしてください。" when ODIN_OS == .Darwin else "Diri のブラウザ拡張機能を使うには、Chrome、Edge、または Brave をインストールしてください。" when ODIN_OS == .Windows else "Diri のブラウザ拡張機能を使うには、Chrome、Chromium、または Brave をインストールしてください。",
		.Br_Download_Chrome  = "Google Chrome をダウンロード",
		.Br_Skip             = "ブラウザはスキップ",
		.Br_Connected        = "接続済み",
		.Ax_Title            = "クリックと入力を許可",
		.Ax_Body             = "開いたウィンドウで Diri の横のスイッチをオンにしてください。Touch ID またはパスワードを求められる場合があります。",
		.Ax_Btn              = "アクセシビリティ設定を開く",
		.Ax_Waiting          = "アクセシビリティを待機中…",
		.Open_Settings_Again = "設定をもう一度開く",
		.Sr_Title            = "アプリウィンドウの表示を許可",
		.Sr_Body             = "システム設定で Diri をオンにしてください。確認が出た場合は「終了して再度開く」を選んでセットアップに戻ってください。",
		.Sr_Btn              = "画面収録設定を開く",
		.Sr_Waiting          = "画面収録を待機中…",
		.Ready_Title         = "コンピュータ操作の準備完了",
		.Ready_Body          = "エージェントにサイトを開いたりアプリを操作したりするよう頼めます。",
		.Ready_Body_Browser  = "ブラウザでサイトを開くよう、エージェントに頼んでみてください。",
		.Ready_Browser       = "ブラウザ",
		.Ready_Desktop       = "Mac アプリ" when ODIN_OS == .Darwin else "デスクトップアプリ",
		.Done                = "完了",
		.Try_Test            = "テストしてみる",
		.Back                = "戻る",
	}
	ko := [Ob_Str]string{
		.Step_Of             = "%d / %d",
		.Move_Title          = "Diri를 응용 프로그램으로 이동",
		.Move_Body_Dmg       = "Diri가 디스크 이미지에서 실행 중입니다. 업데이트와 Mac 권한이 계속 작동하도록 응용 프로그램 폴더로 옮기세요.",
		.Move_Body_Downloads = "Diri가 다운로드 폴더에서 실행 중입니다. 업데이트와 Mac 권한이 계속 작동하도록 응용 프로그램 폴더로 옮기세요.",
		.Move_Body_Desktop   = "Diri가 데스크탑에서 실행 중입니다. 업데이트와 Mac 권한이 계속 작동하도록 응용 프로그램 폴더로 옮기세요.",
		.Move_Body_General   = "업데이트와 Mac 권한이 계속 작동하도록 Diri를 응용 프로그램 폴더로 옮기세요.",
		.Move_Primary        = "이동 후 다시 열기",
		.Moving              = "이동 중…",
		.Not_Now             = "나중에",
		.Intro_Title         = "에이전트가 작업할 수 있는 곳",
		.Intro_Body          = "에이전트는 백그라운드에서 작업합니다. 채팅에서 언제든 멈출 수 있습니다.",
		.Scope_Browser       = "브라우저",
		.Scope_Browser_Sub   = "로그인된 사이트를 사용합니다. 열려 있는 탭을 사용하기 전에 먼저 묻습니다.",
		.Scope_Desktop       = "Mac 앱",
		.Scope_Desktop_Sub   = "Mail이나 Finder 같은 앱에서 클릭하고 입력합니다. Mac 권한 두 가지가 필요합니다.",
		.Continue            = "계속",
		.Br_Title            = "%s에 Diri 추가",
		.Br_Title_Fallback   = "브라우저에 Diri 추가",
		.Br_Safari_Note      = "Safari에서는 백그라운드 에이전트를 실행할 수 없습니다. 대신 %s 브라우저를 사용하세요.",
		.Br_Cws_Body         = "열리는 페이지에서 'Chrome에 추가'를 클릭하세요. 설치가 끝나면 Diri가 자동으로 연결됩니다.",
		.Br_Cws_Btn          = "Chrome 웹 스토어 열기",
		.Br_Step_1           = "1. 확장 프로그램 페이지에서 개발자 모드를 켜세요.",
		.Br_Step_2           = "2. Finder에서 선택된 폴더를 해당 페이지로 드래그하세요." when ODIN_OS == .Darwin else "2. '압축해제된 확장 프로그램을 로드합니다'를 클릭하고 %s 폴더를 선택하세요.",
		.Br_Open_Btn         = "%s 및 Finder 열기" when ODIN_OS == .Darwin else "%s 및 파일 탐색기 열기" when ODIN_OS == .Windows else "%s 및 파일 열기",
		.Br_Open_Again       = "다시 열기",
		.Br_Waiting          = "%s 대기 중…",
		.Br_Copy_Url         = "%s 복사",
		.Br_Copy_Path        = "폴더 경로 복사",
		.Br_Copied           = "복사됨",
		.Br_None_Title       = "지원되는 브라우저 선택",
		.Br_None_Body        = "Diri 브라우저 확장 프로그램을 사용하려면 Chrome, Brave 또는 Arc를 설치하세요." when ODIN_OS == .Darwin else "Diri 브라우저 확장 프로그램을 사용하려면 Chrome, Edge 또는 Brave를 설치하세요." when ODIN_OS == .Windows else "Diri 브라우저 확장 프로그램을 사용하려면 Chrome, Chromium 또는 Brave를 설치하세요.",
		.Br_Download_Chrome  = "Google Chrome 다운로드",
		.Br_Skip             = "브라우저는 건너뛰기",
		.Br_Connected        = "연결됨",
		.Ax_Title            = "Diri의 클릭 및 입력 허용",
		.Ax_Body             = "열리는 창에서 Diri 옆 스위치를 켜세요. Mac에서 Touch ID나 암호를 요청할 수 있습니다.",
		.Ax_Btn              = "손쉬운 사용 설정 열기",
		.Ax_Waiting          = "손쉬운 사용 대기 중…",
		.Open_Settings_Again = "설정 다시 열기",
		.Sr_Title            = "Diri의 앱 창 보기 허용",
		.Sr_Body             = "시스템 설정에서 Diri를 켜세요. Mac에서 확인 창이 뜨면 '종료 후 다시 열기'를 선택해 설정으로 돌아오세요.",
		.Sr_Btn              = "화면 기록 설정 열기",
		.Sr_Waiting          = "화면 기록 대기 중…",
		.Ready_Title         = "컴퓨터 사용 준비 완료",
		.Ready_Body          = "에이전트에게 사이트를 열거나 앱을 사용해 달라고 요청해 보세요.",
		.Ready_Body_Browser  = "에이전트에게 브라우저에서 사이트를 열어 달라고 해 보세요.",
		.Ready_Browser       = "브라우저",
		.Ready_Desktop       = "Mac 앱" when ODIN_OS == .Darwin else "데스크톱 앱",
		.Done                = "완료",
		.Try_Test            = "간단히 테스트",
		.Back                = "뒤로",
	}
	switch loc {
	case .EN: return en[s]
	case .ES: return es[s]
	case .ZH: return zh[s]
	case .JA: return ja[s]
	case .KO: return ko[s]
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

// On Linux there are no Move, scope choice, or Mac permission steps: only Browser -> Ready.
cua_ob_linux_step :: proc(browser_ok: bool) -> Cua_Ob_Step {
	return browser_ok ? .Ready : .Browser
}

// Display path (shortened with `~/` when under HOME on POSIX) and full clipboard path for the unpacked extension folder.
cua_ob_ext_dir_paths :: proc(ext_dir, home: string, allocator := context.temp_allocator) -> (display, full: string) {
	when ODIN_OS == .Windows {
		full = strings.trim_right(ext_dir, "\\/")
		if len(full) == 0 {
			la := strings.trim_right(os.get_env("LOCALAPPDATA", context.temp_allocator), "\\/")
			if len(la) > 0 {
				full = fmt.aprintf("%s\\Diri Odin\\browser-extension", la, allocator = allocator)
			} else if len(home) > 0 {
				h := strings.trim_right(home, "\\/")
				h, _ = strings.replace_all(h, "/", "\\", context.temp_allocator)
				full = fmt.aprintf("%s\\AppData\\Local\\Diri Odin\\browser-extension", h, allocator = allocator)
			} else {
				full = `%LOCALAPPDATA%\Diri Odin\browser-extension`
			}
		} else {
			full, _ = strings.replace_all(full, "/", "\\", allocator)
		}
		display = full
		return
	} else {
		h := strings.trim_right(home, "/")
		full = strings.trim_right(ext_dir, "/")
		if len(full) == 0 {
			full = len(h) > 0 ? fmt.aprintf("%s/.local/share/diri-odin/browser-extension", h, allocator = allocator) : "~/.local/share/diri-odin/browser-extension"
		}
		if len(h) > 0 && strings.has_prefix(full, h) && len(full) > len(h) && full[len(h)] == '/' {
			display = fmt.aprintf("~%s", full[len(h):], allocator = allocator)
		} else {
			display = full
		}
		return
	}
}

// Next step after `cur` given what the user selected and what is already granted.
cua_ob_next_step :: proc(cur: Cua_Ob_Step, want_browser, want_desktop, browser_ok, ax_ok, sr_ok: bool) -> Cua_Ob_Step {
	when !CUA_OB_HAS_MAC_STEPS {
		#partial switch cur {
		case .Move, .Intro:
			return want_browser && !browser_ok ? .Browser : .Ready
		case .Browser, .Accessibility, .Screen_Recording, .Ready:
			return .Ready
		}
		return .Ready
	} else {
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
		case .Accessibility, .Screen_Recording:
			// A relaunch or an earlier permission change can invalidate Accessibility.
			if want_desktop && !ax_ok do return .Accessibility
			if want_desktop && !sr_ok do return .Screen_Recording
			return .Ready
		}
		return .Ready
	}
}

// Step progress numbers (only shown when > 1 action step remains).
cua_ob_step_progress :: proc(ob: ^Cua_Onboarding) -> (cur, total: int) {
	when !CUA_OB_HAS_MAC_STEPS {
		return 0, 0
	} else {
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
}

cua_ob_looking_for_browsers :: proc() -> bool {
	return !CUA_OB_HAS_MAC_STEPS && g_bext.status == .Unknown && g_bext.in_flight && !g_bext.looked
}

cua_ob_is_unsupported_default_browser :: proc(def_br: string) -> bool {
	if len(def_br) == 0 do return false
	switch def_br {
	case "Google Chrome", "Helium", "Arc", "Brave", "Microsoft Edge", "Chromium", "Vivaldi":
		return false
	}
	return true
}

// The extensions page of the browser that is picked, which need not be the one Diri suggested.
cua_ob_ext_url :: proc(ob: ^Cua_Onboarding) -> string {
	br := cua_ob_selected_browser(ob)
	if u := bext_ext_url(); len(u) > 0 && (len(br) == 0 || br == bext_preferred()) do return u
	switch br {
	case "Arc":            return "arc://extensions"
	case "Brave":          return "brave://extensions"
	case "Microsoft Edge": return "edge://extensions"
	case "Vivaldi":        return "vivaldi://extensions"
	}
	return "chrome://extensions"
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
	if ob.perm_repeat {
		// The modal was reopened while a check from the last opening was
		// running. Discard its result before it can advance this opening.
		ob.perm_repeat = false
		if ob.open do cua_ob_poll_perms_if_due(ob, true)
		return
	}
	ob.perm_looked_at = time.tick_now()
	if !ob.sim {
		// A failed check is unknown, even when Settings last saw both grants.
		ob.ax, ob.sr = g_ob_poll_ax, g_ob_poll_sr
		if ob.ax != .Unknown do g_cua_set.ax, g_cua_set.sr = ob.ax, ob.sr
	}
	if ob.open && !ob.sim && ob.want_desktop && (ob.step == .Ready || ob.ax != .Unknown && ob.sr != .Unknown) {
		when CUA_OB_HAS_MAC_STEPS {
			if ob.step == .Accessibility || ob.step == .Screen_Recording || ob.step == .Ready {
				// A late answer may invalidate Ready. Updating the modal must not
				// pull another application out of the foreground.
				prev := ob.step
				ob.step = cua_ob_next_step(.Accessibility, ob.want_browser, ob.want_desktop, g_bext.status == .Connected, ob.ax == .Granted, ob.sr == .Granted)
				if prev != .Ready && ob.step == .Ready do cua_ob_clear_resume()
			}
		}
	}
	diri_os_request_render()
}

@(private = "file")
cua_ob_poll_perms_if_due :: proc(ob: ^Cua_Onboarding, force: bool) {
	if ob.sim do return
	when CUA_OB_HAS_MAC_STEPS {
		if force {
			ob.ax, ob.sr = .Unknown, .Unknown
			if ob.perm_looking do ob.perm_repeat = true
		}
	}
	if ob.perm_looking do return
	when !CUA_OB_HAS_MAC_STEPS {
		if !force do return
	} else {
		if !force {
			if ob.ax == .Granted && ob.sr == .Granted do return
			if left := CUA_OB_POLL_MS - time.duration_milliseconds(time.tick_since(ob.perm_looked_at)); left > 0 {
				diri_os_request_render_after(left + 10)
				return
			}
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
		dh = min(f32(374.0), h - 48.0)
	case .Browser:
		if len(cua_ob_selected_browser(&g_cua_ob)) == 0 {
			dh = min(f32(252.0), h - 48.0)
		} else if len(bext_cws_url()) > 0 {
			dh = min(f32(296.0), h - 48.0)
		} else {
			when ODIN_OS == .Darwin {
				dh = min(f32(316.0), h - 48.0)
			} else {
				base := f32(296.0)
				if g_bext.installed_n > 1 do base += 36.0
				if g_cua_ob.browser_opened && g_bext.status != .Connected do base += 28.0
				dh = min(base, h - 48.0)
			}
		}
	case .Accessibility:
		dh = min(f32(g_cua_ob.ax_opened ? 252.0 : 238.0), h - 48.0)
	case .Screen_Recording:
		dh = min(f32(g_cua_ob.sr_opened ? 274.0 : 262.0), h - 48.0)
	case .Ready:
		dh = min(f32(262.0), h - 48.0)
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
	when !CUA_OB_HAS_MAC_STEPS {
		if entry == .Move_Only do return
	}
	feature_tips_mark_used(.Computer_Use)
	ob := &g_cua_ob
	ob.open = true
	ob.entry = entry
	ob.move_only = CUA_OB_HAS_MAC_STEPS && (entry == .Move_Only)
	ob.err_len = 0
	ob.moving = false
	ob.browser_opened = false
	ob.browser_prepped = false
	ob.browser_skipped = false
	ob.ax_opened = false
	ob.sr_opened = false
	ob.copied_url_t = 0
	ob.copied_dir_t = 0
	ob.ax = g_cua_set.ax
	ob.sr = g_cua_set.sr
	if !ob.sim {
		ob.bundle_loc = CUA_OB_HAS_MAC_STEPS ? Cua_Ob_Bundle_Loc(diri_os_bundle_location_kind()) : .Ok
	}

	when !CUA_OB_HAS_MAC_STEPS {
		ob.bundle_loc = .Ok
		ob.want_browser = true
		ob.want_desktop = true
		ob.step = cua_ob_linux_step(g_bext.status == .Connected)
	} else {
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
		when !CUA_OB_HAS_MAC_STEPS {
			ob.want_browser = true
			ob.want_desktop = true
			ob.bundle_loc = .Ok
			ob.step = cua_ob_linux_step(g_bext.status == .Connected)
		} else {
			ob.want_browser = res.want_browser
			ob.want_desktop = res.want_desktop
			ob.bundle_loc = Cua_Ob_Bundle_Loc(diri_os_bundle_location_kind())
			ob.step = res.step
			if ob.step == .Move && ob.bundle_loc == .Ok {
				ob.step = .Intro
			}
		}
		ob.dlg_r = cua_ob_rect(width, height)
		_ = behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_CUA_ONBOARDING_MODAL, kind = .Modal, bounds = ob.dlg_r})
		cua_ob_poll_perms_if_due(ob, true)
		bext_poll(true)
		diri_os_request_render()
		return
	}
	// 2. Otherwise, if launched from a DMG, Downloads, Desktop, or AppTranslocation, prompt to move first.
	when CUA_OB_HAS_MAC_STEPS {
		if !g_cua_ob.move_dismissed && Cua_Ob_Bundle_Loc(diri_os_bundle_location_kind()) != .Ok {
			cua_onboarding_open(app, .Move_Only, width, height)
		}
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
	when !CUA_OB_HAS_MAC_STEPS {
		if ob.step != .Browser && ob.step != .Ready {
			ob.step = cua_ob_linux_step(g_bext.status == .Connected)
		}
	}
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
			if cua_ob_looking_for_browsers() do return
			if !ob.sim do diri_os_open_url("https://www.google.com/chrome/")
			return
		}
		ob.browser_opened = true
		if !ob.sim do bext_trigger_setup_for(br)

	case .Accessibility:
		if ob.perm_looking && !ob.sim && ob.ax != .Denied do return
		if ob.ax == .Granted {
			ob.step = cua_ob_next_step(.Accessibility, ob.want_browser, ob.want_desktop, g_bext.status == .Connected, true, ob.sr == .Granted)
			return
		}
		if ob.ax_opened {
			if !ob.sim do diri_os_open_privacy_settings(0)
			return
		}
		ob.ax_opened = true
		if !ob.sim do diri_os_allow_computer_use(0)

	case .Screen_Recording:
		if ob.perm_looking && !ob.sim && ob.sr != .Denied do return
		ob.step = cua_ob_next_step(.Screen_Recording, ob.want_browser, ob.want_desktop, g_bext.status == .Connected, ob.ax == .Granted, ob.sr == .Granted)
		if ob.step != .Screen_Recording {
			if ob.step == .Ready do cua_ob_clear_resume()
			return
		}
		if ob.sr_opened {
			if !ob.sim do diri_os_open_privacy_settings(1)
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
	when !CUA_OB_HAS_MAC_STEPS {
		if ob.step != .Ready {
			cua_onboarding_close(app)
			diri_os_request_render()
			return
		}
	}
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
			prompt := ob.want_browser && g_bext.status == .Connected ? "Open example.com in a background tab and tell me the heading." : "Check which apps are open on this " + MACHINE_EN + " and tell me what you see."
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
			url := cua_ob_ext_url(ob)
			if len(url) == 0 do url = "chrome://extensions"
			if !ob.sim do diri_os_clipboard_set(raw_data(url), i32(len(url)))
			ob.copied_url_t = 2.0
		}
		diri_os_request_render()
		return true
	}
	if hit(ob.copy_dir_r, x, y) {
		if ob.step == .Browser {
			_, full := cua_ob_ext_dir_paths(bext_ext_dir(), os.get_env("HOME", context.temp_allocator))
			if !ob.sim do diri_os_clipboard_set(raw_data(full), i32(len(full)))
			ob.copied_dir_t = 2.0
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
	if ob.copied_dir_t > 0 {
		ob.copied_dir_t = max(0, ob.copied_dir_t - dt)
		anim = true
	}

	when !CUA_OB_HAS_MAC_STEPS {
		if ob.step != .Browser && ob.step != .Ready {
			ob.step = cua_ob_linux_step(g_bext.status == .Connected)
		}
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
				if ob.browser_opened do diri_os_activate_app()
			}
		} else {
			when CUA_OB_HAS_MAC_STEPS {
				if ob.step == .Accessibility || ob.step == .Screen_Recording {
					cua_ob_poll_perms_if_due(ob, false)
				}
			}
		}
	}

	ob.dlg_r = cua_ob_rect(width, height)
	behavior_set_overlay_bounds(&app.beh, ID_CUA_ONBOARDING_MODAL, ob.dlg_r)

	ob.close_r, ob.primary_r, ob.secondary_r, ob.tertiary_r, ob.copy_dir_r = {}, {}, {}, {}, {}
	ob.opt_browser_r, ob.opt_desktop_r = {}, {}
	ob.browser_chip_n = 0

	draw_rect(dl, Rect{0, 0, width, height}, th.backdrop)
	dr := rect_scale_center(ob.dlg_r, sc)
	draw_surface(dl, dr, 5, 16.0, th, 3)
	skin_draw_dialog_caption(dl, dr, th)
	old_clip := clip_push(dl, dr)
	defer dl.clip = old_clip

	pad: f32 = 28.0
	x := dr.x + pad
	w := dr.w - pad * 2
	y := dr.y + 26.0

	// Top-right close icon
	ob.close_r = Rect{dr.x + dr.w - 42, dr.y + 16, 28, 28}
	chov := live && rect_contains(ob.close_r, mx, my)
	if !skin_draw_dialog_close(dl, dr, ob.close_r, chov, th) {
		if chov do draw_rect(dl, ob.close_r, th.hover_fill, 14.0)
		draw_ui_icon(dl, .X_Close, ob.close_r.x + 14, ob.close_r.y + 14, 13.0, chov ? th.text : th.text_muted)
	}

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
			y += draw_text_wrapped(dl, string(ob.err_buf[:ob.err_len]), x, y, w, 12.5, 18.0, skin_danger(), .Regular)
		}
		primary_lbl = ob.moving ? ob_t(loc, .Moving) : ob_t(loc, .Move_Primary)
		primary_disabled = ob.moving
		secondary_lbl = ob_t(loc, .Not_Now)

	case .Intro:
		draw_text_ellipsized(dl, ob_t(loc, .Intro_Title), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
		y += 30.0
		y += draw_text_wrapped(dl, ob_t(loc, .Intro_Body), x, y, w, 13.5, 19.5, th.text_secondary, .Regular) + 16.0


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
		if len(br) == 0 && cua_ob_looking_for_browsers() {
			// This is the first step on Linux, and the browsers aren't known for a moment.
			draw_text_ellipsized(dl, ob_t(loc, .Br_Title_Fallback), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
			primary_lbl = ob_t(loc, .Continue)
			primary_disabled = true
			secondary_lbl = ob_t(loc, .Not_Now)
		} else if len(br) == 0 {
			// Safari-only / no Chromium browser installed
			draw_text_ellipsized(dl, ob_t(loc, .Br_None_Title), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
			y += 32.0
			y += draw_text_wrapped(dl, ob_t(loc, .Br_None_Body), x, y, w, 13.5, 20.0, th.text_secondary, .Regular)
			primary_lbl = ob_t(loc, .Br_Download_Chrome)
			secondary_lbl = CUA_OB_HAS_MAC_STEPS ? ob_t(loc, .Br_Skip) : ob_t(loc, .Not_Now)
		} else {
			title := fmt.tprintf(ob_t(loc, .Br_Title), br)
			draw_text_ellipsized(dl, title, x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
			y += 30.0
			if cua_ob_is_unsupported_default_browser(def_br) {
				note, _ := strings.replace(fmt.tprintf(ob_t(loc, .Br_Safari_Note), br), "Safari", def_br, 1, context.temp_allocator)
				y += draw_text_wrapped(dl, note, x, y, w, 12.5, 18.0, th.text_muted, .Regular) + 10.0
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
				primary_lbl = ob.browser_opened ? ob_t(loc, .Br_Open_Again) : ob_t(loc, .Br_Cws_Btn)
			} else {
				when ODIN_OS == .Darwin {
					for k in ([2]Ob_Str{.Br_Step_1, .Br_Step_2}) {
						y += draw_text_wrapped(dl, ob_t(loc, k), x, y, w, 13.0, 19.0, th.text, .Regular) + 6.0
					}
					y += 8.0
					url := cua_ob_ext_url(ob)
					if len(url) == 0 do url = "chrome://extensions"
					copy_lbl := ob.copied_url_t > 0 ? ob_t(loc, .Br_Copied) : fmt.tprintf(ob_t(loc, .Br_Copy_Url), url)
					cw := measure_text(copy_lbl, 13.0, .Regular) + 20.0
					ob.tertiary_r = Rect{x - 10, y, cw, 26}
					draw_ff_button(dl, ob.tertiary_r, copy_lbl, .Ghost, th, .Compact, live && rect_contains(ob.tertiary_r, mx, my), false, false)
				} else {
					disp_dir, _ := cua_ob_ext_dir_paths(bext_ext_dir(), os.get_env("HOME", context.temp_allocator))
					y += draw_text_wrapped(dl, ob_t(loc, .Br_Step_1), x, y, w, 13.0, 19.0, th.text, .Regular) + 6.0
					y += draw_text_wrapped(dl, fmt.tprintf(ob_t(loc, .Br_Step_2), disp_dir), x, y, w, 13.0, 19.0, th.text, .Regular) + 6.0
					y += 8.0
					url := cua_ob_ext_url(ob)
					if len(url) == 0 do url = "chrome://extensions"
					url_full_lbl := fmt.tprintf(ob_t(loc, .Br_Copy_Url), url)
					copy_lbl := ob.copied_url_t > 0 ? ob_t(loc, .Br_Copied) : url_full_lbl
					cw := max(measure_text(copy_lbl, 13.0, .Regular), measure_text(url_full_lbl, 13.0, .Regular)) + 20.0
					ob.tertiary_r = Rect{x - 10, y, cw, 26}
					draw_ff_button(dl, ob.tertiary_r, copy_lbl, .Ghost, th, .Compact, live && rect_contains(ob.tertiary_r, mx, my), false, false)

					path_full_lbl := ob_t(loc, .Br_Copy_Path)
					path_lbl := ob.copied_dir_t > 0 ? ob_t(loc, .Br_Copied) : path_full_lbl
					pw := max(measure_text(path_lbl, 13.0, .Regular), measure_text(path_full_lbl, 13.0, .Regular)) + 20.0
					px := ob.tertiary_r.x + ob.tertiary_r.w + 4
					py := y
					if px + pw > x + w + 10 {
						px = x - 10
						py = y + 30
						y = py
					}
					ob.copy_dir_r = Rect{px, py, pw, 26}
					draw_ff_button(dl, ob.copy_dir_r, path_lbl, .Ghost, th, .Compact, live && rect_contains(ob.copy_dir_r, mx, my), false, false)
				}
				primary_lbl = ob.browser_opened ? ob_t(loc, .Br_Open_Again) : fmt.tprintf(ob_t(loc, .Br_Open_Btn), br)
			}
			if ob.browser_opened && g_bext.status != .Connected {
				y += 34.0
				draw_text_ellipsized(dl, fmt.tprintf(ob_t(loc, .Br_Waiting), br), x, Rect{x, y, w, 18}, w, 12.5, th.text_muted, .Regular)
			}
			secondary_lbl = CUA_OB_HAS_MAC_STEPS ? ob_t(loc, .Br_Skip) : ob_t(loc, .Not_Now)
		}

	case .Accessibility:
		draw_text_ellipsized(dl, ob_t(loc, .Ax_Title), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
		y += 32.0
		y += draw_text_wrapped(dl, ob_t(loc, .Ax_Body), x, y, w, 13.5, 20.0, th.text_secondary, .Regular)
		if ob.ax_opened && ob.ax != .Granted {
			y += 16.0
			draw_text_ellipsized(dl, ob_t(loc, .Ax_Waiting), x, Rect{x, y, w, 18}, w, 12.5, th.text_muted, .Regular)
		}
		primary_lbl = ob.ax_opened ? ob_t(loc, .Open_Settings_Again) : ob_t(loc, .Ax_Btn)
		secondary_lbl = ob.entry == .Full ? ob_t(loc, .Back) : ob_t(loc, .Not_Now)

	case .Screen_Recording:
		draw_text_ellipsized(dl, ob_t(loc, .Sr_Title), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
		y += 32.0
		y += draw_text_wrapped(dl, ob_t(loc, .Sr_Body), x, y, w, 13.5, 20.0, th.text_secondary, .Regular)
		if ob.sr_opened && ob.sr != .Granted {
			y += 16.0
			draw_text_ellipsized(dl, ob_t(loc, .Sr_Waiting), x, Rect{x, y, w, 18}, w, 12.5, th.text_muted, .Regular)
		}
		primary_lbl = ob.sr_opened ? ob_t(loc, .Open_Settings_Again) : ob_t(loc, .Sr_Btn)
		secondary_lbl = ob.entry == .Full ? ob_t(loc, .Back) : ob_t(loc, .Not_Now)

	case .Ready:
		desktop_ready := ob.want_desktop && ob.ax == .Granted && ob.sr == .Granted
		draw_text_ellipsized(dl, ob_t(loc, .Ready_Title), x, Rect{x, y, w - 36, 24}, w - 36, 17.0, th.text, .Medium)
		y += 30.0
		ready_body := (!CUA_OB_HAS_MAC_STEPS && !desktop_ready) ? ob_t(loc, .Ready_Body_Browser) : ob_t(loc, .Ready_Body)
		y += draw_text_wrapped(dl, ready_body, x, y, w, 13.5, 20.0, th.text_secondary, .Regular) + 20.0

		draw_ready_row :: proc(dl: ^Draw_List, x, y, w: f32, label, val: string, th: ^Theme) {
			draw_check_icon(dl, x + 8, y + 11, th.text)
			draw_text_ellipsized(dl, label, x + 24, Rect{x + 24, y + 1, w - 120, 20}, w - 120, 13.5, th.text, .Regular)
			draw_text_right(dl, val, Rect{x, y + 2, w, 18}, 0, 12.5, th.text_muted, .Regular)
		}
		if ob.want_browser && g_bext.status == .Connected {
			bn := bext_browser()
			draw_ready_row(dl, x, y, w, ob_t(loc, .Ready_Browser), bn, th)
			y += 34.0
		}
		if desktop_ready {
			if ob.want_browser && g_bext.status == .Connected {
				draw_rect(dl, Rect{x, y - 6, w, 1}, th.border)
				y += 4.0
			}
			draw_ready_row(dl, x, y, w, ob_t(loc, .Ready_Desktop), "", th)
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
	when CUA_OB_HAS_MAC_STEPS {
		// Browser-only skips macOS permissions completely.
		testing.expect_value(t, cua_ob_next_step(.Intro, true, false, false, false, false), Cua_Ob_Step.Browser)
		testing.expect_value(t, cua_ob_next_step(.Browser, true, false, true, false, false), Cua_Ob_Step.Ready)
		// Browser already connected -> goes straight to Accessibility if desktop wanted.
		testing.expect_value(t, cua_ob_next_step(.Intro, true, true, true, false, false), Cua_Ob_Step.Accessibility)
		// Accessibility always precedes Screen Recording.
		testing.expect_value(t, cua_ob_next_step(.Accessibility, true, true, true, true, false), Cua_Ob_Step.Screen_Recording)
		testing.expect_value(t, cua_ob_next_step(.Screen_Recording, true, true, true, true, true), Cua_Ob_Step.Ready)
		testing.expect_value(t, cua_ob_next_step(.Screen_Recording, false, true, false, false, true), Cua_Ob_Step.Accessibility)
		testing.expect_value(t, cua_ob_next_step(.Screen_Recording, false, true, false, true, false), Cua_Ob_Step.Screen_Recording)
		testing.expect_value(t, cua_ob_next_step(.Screen_Recording, false, true, false, false, false), Cua_Ob_Step.Accessibility)
		testing.expect_value(t, cua_ob_next_step(.Accessibility, false, true, false, false, true), Cua_Ob_Step.Accessibility)
		testing.expect_value(t, cua_ob_next_step(.Accessibility, false, true, false, false, false), Cua_Ob_Step.Accessibility)
		// Everything already granted -> straight to Ready.
		testing.expect_value(t, cua_ob_next_step(.Intro, true, true, true, true, true), Cua_Ob_Step.Ready)
	} else {
		// On Linux, no transition can ever land on Move, Intro, Accessibility, or Screen Recording.
		for cur in Cua_Ob_Step {
			for wb in ([2]bool{false, true}) {
				for wd in ([2]bool{false, true}) {
					for bok in ([2]bool{false, true}) {
						next := cua_ob_next_step(cur, wb, wd, bok, false, false)
						testing.expect(t, next == .Browser || next == .Ready)
					}
				}
			}
		}
		testing.expect_value(t, cua_ob_next_step(.Intro, true, true, false, false, false), Cua_Ob_Step.Browser)
		testing.expect_value(t, cua_ob_next_step(.Browser, true, true, true, false, false), Cua_Ob_Step.Ready)
		testing.expect_value(t, cua_ob_next_step(.Intro, true, true, true, false, false), Cua_Ob_Step.Ready)
	}
}

@(test)
test_cua_onboarding_linux_never_mac_steps :: proc(t: ^testing.T) {
	when HAS_COMPUTER_USE && !CUA_OB_HAS_MAC_STEPS {
		defer free_all(context.temp_allocator)
		saved_ob := g_cua_ob
		saved_bext := g_bext
		saved_set := g_cua_set
		saved_hl := g_welcome_headless
		saved_home := test_home_save()
		saved_data_dir := g_test_data_dir
		defer {
			g_cua_ob = saved_ob
			g_bext = saved_bext
			g_cua_set = saved_set
			g_welcome_headless = saved_hl
			g_test_data_dir = saved_data_dir
			test_home_restore(saved_home)
		}

		home := fmt.aprintf("%s/diri-cua-ob-linux-%d", TEST_TMP, os.get_pid())
		wl_remove_tree(home)
		data_dir := fmt.aprintf("%s/.diri-odin", home)
		_ = os.make_directory_all(data_dir, os.perm_number(0o700))
		defer {wl_remove_tree(home); delete(home); delete(data_dir)}
		os.set_env("HOME", home)
		g_test_data_dir = data_dir

		app := new(App_State)
		defer free(app)
		g_welcome_headless = false
		g_cua_set = {}

		// 1. Move_Only does not open on Linux.
		g_cua_ob = {sim = true}
		g_bext = {status = .Not_Set_Up}
		cua_onboarding_open(app, .Move_Only)
		testing.expect(t, !g_cua_ob.open, "Move_Only must not open on Linux")

		// 2. Full, Browser_Only, and Desktop_Only all go straight to Browser (or Ready if connected).
		for entry in ([3]Cua_Ob_Entry{.Full, .Browser_Only, .Desktop_Only}) {
			g_cua_ob = {sim = true}
			g_bext = {status = .Not_Set_Up}
			cua_onboarding_open(app, entry)
			testing.expect(t, g_cua_ob.open)
			testing.expect_value(t, g_cua_ob.step, Cua_Ob_Step.Browser)
			cur, tot := cua_ob_step_progress(&g_cua_ob)
			testing.expect(t, cur == 0 && tot == 0, "no multi-step counter on Linux")
			// Secondary/Back button on Browser closes instead of going to a Mac step.
			cua_ob_do_secondary(app)
			testing.expect(t, !g_cua_ob.open, "secondary on Browser must close modal on Linux")

			g_cua_ob = {sim = true}
			g_bext = {status = .Connected}
			cua_onboarding_open(app, entry)
			testing.expect(t, g_cua_ob.open)
			testing.expect_value(t, g_cua_ob.step, Cua_Ob_Step.Ready)
			cua_onboarding_close(app)
		}

		// 3. Saved cua-onboarding.json naming a Mac step must never open on that step.
		for mac_step in ([4]Cua_Ob_Step{.Move, .Intro, .Accessibility, .Screen_Recording}) {
			g_cua_ob = {sim = true}
			g_bext = {status = .Not_Set_Up, in_flight = true}
			p := cua_ob_resume_path()
			testing.expect(t, cua_ob_save_resume_at(p, Cua_Ob_Resume{active = true, step = mac_step, want_browser = true, want_desktop = true}))
			cua_onboarding_check_launch(app)
			testing.expect(t, g_cua_ob.open)
			testing.expect_value(t, g_cua_ob.step, Cua_Ob_Step.Browser)
			testing.expect(t, !os.exists(p), "resume file cleared")
			cua_onboarding_close(app)
		}

		// The browsers aren't known for a moment after opening: no offer to download one then.
		g_cua_ob = {sim = true, open = true, step = .Browser}
		g_bext = {status = .Unknown, in_flight = true}
		testing.expect(t, cua_ob_looking_for_browsers())
		g_bext.looked = true // it failed: the next tries don't take the button away again
		testing.expect(t, !cua_ob_looking_for_browsers())
		// The page to copy is the one of the browser that is picked.
		bext_apply_status(&g_bext, `{"connected":false,"set_up":false,"preferred":"Google Chrome","ext_url":"chrome://extensions","browsers":["Google Chrome","Vivaldi"]}`)
		testing.expect_value(t, cua_ob_ext_url(&g_cua_ob), "chrome://extensions")
		cua_ob_set_selected_browser(&g_cua_ob, "Vivaldi")
		testing.expect_value(t, cua_ob_ext_url(&g_cua_ob), "vivaldi://extensions")

		testing.expect(t, cua_ob_is_unsupported_default_browser("Safari"))
		testing.expect(t, cua_ob_is_unsupported_default_browser("Firefox"))
		testing.expect(t, cua_ob_is_unsupported_default_browser("Zen"))
		testing.expect(t, !cua_ob_is_unsupported_default_browser("Google Chrome"))
		testing.expect(t, !cua_ob_is_unsupported_default_browser("Chromium"))
		testing.expect(t, !cua_ob_is_unsupported_default_browser("Helium"))
		testing.expect(t, !cua_ob_is_unsupported_default_browser(""))

		// 4. Extension dir path display helper shortens HOME on Linux and normalizes Windows paths.
		when ODIN_OS == .Windows {
			d1, f1 := cua_ob_ext_dir_paths(`C:/Users/sam/AppData/Local/Diri Odin/browser-extension`, `C:\Users\sam`)
			testing.expect_value(t, d1, `C:\Users\sam\AppData\Local\Diri Odin\browser-extension`)
			testing.expect_value(t, f1, `C:\Users\sam\AppData\Local\Diri Odin\browser-extension`)
			d2, f2 := cua_ob_ext_dir_paths("", `C:\Users\sam`)
			testing.expect(t, strings.has_suffix(d2, `\Diri Odin\browser-extension`) && d2 == f2, d2)
		} else {
			d1, f1 := cua_ob_ext_dir_paths("/home/sam/.local/share/diri-odin/browser-extension", "/home/sam")
			testing.expect_value(t, d1, "~/.local/share/diri-odin/browser-extension")
			testing.expect_value(t, f1, "/home/sam/.local/share/diri-odin/browser-extension")
			d2, f2 := cua_ob_ext_dir_paths("", "/home/sam")
			testing.expect_value(t, d2, "~/.local/share/diri-odin/browser-extension")
			testing.expect_value(t, f2, "/home/sam/.local/share/diri-odin/browser-extension")
		}

		// 5. Linux-visible onboarding strings never mention Mac or Finder.
		for loc in Locale {
			for k in ([10]Ob_Str{.Br_Title, .Br_Title_Fallback, .Br_Step_1, .Br_Step_2, .Br_Open_Btn, .Br_Copy_Path, .Br_None_Body, .Ready_Title, .Ready_Body_Browser, .Ready_Desktop}) {
				s := ob_t(loc, k)
				testing.expect(t, !strings.contains(s, "Mac") && !strings.contains(s, "Finder") && !strings.contains(s, "访达"), s)
			}
		}
	}
}

@(test)
test_cua_onboarding_resume_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p := fmt.tprintf("%s/test-cua-ob-%d.json", TEST_TMP, os.get_pid())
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
