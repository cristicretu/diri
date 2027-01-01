package diri

import "core:fmt"
import "core:strings"

// Settings › Keyboard: every command with its keys. Click a row and press keys to change it; Esc
// stops. Reset appears on a changed row's hover; "Reset all" and "Open keybindings.json" sit on top.
// Problems with the file are listed above the rows, in words, with their line.
// Changes are written to ~/.diri-odin/keybindings.json (keybindings.odin), which reloads live.

KEYS_ROW_H :: f32(34)

Keys_Ui_Msg :: enum u8 {
	None,
	Needs_Mod,
	Reserved,
	Fix_File,
}

Keys_Ui :: struct {
	recording: Key_Cmd,
	msg:       Keys_Ui_Msg,
	open_r:    Rect,
	reset_all_r: Rect,
	rows:      [Key_Cmd]Rect,
	resets:    [Key_Cmd]Rect,
}

g_keys_ui: Keys_Ui

// The order rows appear in: what people reach for first.
KEYS_ROW_ORDER := [?]Key_Cmd{
	.Palette_Open, .Session_New, .Terminal_New, .Terminal_New_Session, .Note_New, .Browser_New, .Folder_Open,
	.History_Open, .Chat_Find, .Chat_Prev_Turn, .Chat_Next_Turn, .Effort_Decrease, .Effort_Increase, .Account_Switch, .Session_Rename, .Tab_Close, .Session_Reopen,
	.Pane_Split_Right, .Pane_Split_Down, .Pane_Previous, .Pane_Next, .Pane_Left, .Pane_Right, .Pane_Up, .Pane_Down,
	.Pane_Move_Left, .Pane_Move_Right, .Pane_Move_Up, .Pane_Move_Down, .Pane_Big,
	.Session_Previous, .Session_Next, .Session_Mru_Next, .Session_Mru_Previous,
	.Session_1, .Session_2, .Session_3, .Session_4, .Session_5, .Session_6, .Session_7, .Session_8, .Session_9,
	.Sidebar_Toggle, .Sidebar_Flip, .Sidebar_Active, .Space_Next, .Space_Previous, .Space_1, .Space_2, .Space_3, .Space_4, .Space_5, .Space_6, .Theme_Toggle, .Privacy_Mode, .Zoom_In, .Zoom_Out, .Zoom_Reset,
	.Canvas_Out, .Canvas_In, .Canvas_All,
	.Settings_Open, .Settings_Keyboard,
}

// ── Words ─────────────────────────────────────────────────────────────────────

Keys_Str :: enum u8 {
	Title,
	Open_File,
	Reset_All,
	Reset,
	Not_Set,
	Press_Keys,
	Needs_Mod,
	Reserved,
	Fix_File,
	// Problems; %d is the line
	P_Not_Json,
	P_Not_List,
	P_Not_Entry,
	P_Bad_Key,
	P_Needs_Modifier,
	P_Reserved,
	P_Unknown_Command,
	P_Bad_When,
	P_Conflict,
}

MOD_WORDS_EN :: "⌘ or ⌃" when ODIN_OS == .Darwin else "Ctrl"
MOD_WORDS_ES :: "⌘ o ⌃" when ODIN_OS == .Darwin else "Ctrl"
MOD_WORDS_ZH :: "⌘ 或 ⌃" when ODIN_OS == .Darwin else "Ctrl"
MOD_WORDS_JA :: "⌘ または ⌃" when ODIN_OS == .Darwin else "Ctrl"
MOD_WORDS_KO :: "⌘ 또는 ⌃" when ODIN_OS == .Darwin else "Ctrl"

KEYS_STRINGS := [Locale][Keys_Str]string {
	.EN = {
		.Title             = "Keyboard",
		.Open_File         = "Open keybindings.json",
		.Reset_All         = "Reset all",
		.Reset             = "Reset",
		.Not_Set           = "Not set",
		.Press_Keys        = "Press keys",
		.Needs_Mod         = "Include " + MOD_WORDS_EN,
		.Reserved          = "Used for copy, paste and undo",
		.Fix_File          = "Fix keybindings.json first",
		.P_Not_Json        = "keybindings.json line %d isn't valid JSON. Using the default shortcuts.",
		.P_Not_List        = "keybindings.json should be a list. Using the default shortcuts.",
		.P_Not_Entry       = "keybindings.json line %d needs a key and a command.",
		.P_Bad_Key         = "keybindings.json line %d: “%s” isn't a key.",
		.P_Needs_Modifier  = "keybindings.json line %d: “%s” needs " + MOD_WORDS_EN + ".",
		.P_Reserved        = "keybindings.json line %d: %s is used for copy, paste and undo.",
		.P_Unknown_Command = "keybindings.json line %d: there's no command “%s”.",
		.P_Bad_When        = "keybindings.json line %d: “%s” isn't a condition Diri knows.",
		.P_Conflict        = "keybindings.json line %d gives %s to %s, so %s no longer has it.",
	},
	.ES = {
		.Title             = "Teclado",
		.Open_File         = "Abrir keybindings.json",
		.Reset_All         = "Restablecer todo",
		.Reset             = "Restablecer",
		.Not_Set           = "Sin asignar",
		.Press_Keys        = "Pulsa las teclas",
		.Needs_Mod         = "Incluye " + MOD_WORDS_ES,
		.Reserved          = "Se usa para copiar, pegar y deshacer",
		.Fix_File          = "Corrige keybindings.json primero",
		.P_Not_Json        = "La línea %d de keybindings.json no es JSON válido. Se usan los atajos predeterminados.",
		.P_Not_List        = "keybindings.json debe ser una lista. Se usan los atajos predeterminados.",
		.P_Not_Entry       = "La línea %d de keybindings.json necesita una tecla y un comando.",
		.P_Bad_Key         = "keybindings.json línea %d: “%s” no es una tecla.",
		.P_Needs_Modifier  = "keybindings.json línea %d: “%s” necesita " + MOD_WORDS_ES + ".",
		.P_Reserved        = "keybindings.json línea %d: %s se usa para copiar, pegar y deshacer.",
		.P_Unknown_Command = "keybindings.json línea %d: no existe el comando “%s”.",
		.P_Bad_When        = "keybindings.json línea %d: Diri no conoce la condición “%s”.",
		.P_Conflict        = "La línea %d de keybindings.json da %s a %s, así que %s ya no lo tiene.",
	},
	.ZH = {
		.Title             = "键盘",
		.Open_File         = "打开 keybindings.json",
		.Reset_All         = "全部恢复默认",
		.Reset             = "恢复默认",
		.Not_Set           = "未设置",
		.Press_Keys        = "请按下按键",
		.Needs_Mod         = "需包含 " + MOD_WORDS_ZH,
		.Reserved          = "用于复制、粘贴和撤销",
		.Fix_File          = "请先修正 keybindings.json",
		.P_Not_Json        = "keybindings.json 第 %d 行不是有效的 JSON。正在使用默认快捷键。",
		.P_Not_List        = "keybindings.json 应该是一个列表。正在使用默认快捷键。",
		.P_Not_Entry       = "keybindings.json 第 %d 行需要按键和命令。",
		.P_Bad_Key         = "keybindings.json 第 %d 行：“%s”不是按键。",
		.P_Needs_Modifier  = "keybindings.json 第 %d 行：“%s”需要 " + MOD_WORDS_ZH + "。",
		.P_Reserved        = "keybindings.json 第 %d 行：%s 用于复制、粘贴和撤销。",
		.P_Unknown_Command = "keybindings.json 第 %d 行：没有名为“%s”的命令。",
		.P_Bad_When        = "keybindings.json 第 %d 行：Diri 不认识条件“%s”。",
		.P_Conflict        = "keybindings.json 第 %d 行把 %s 给了 %s，%s 不再使用它。",
	},
	.JA = {
		.Title             = "キーボード",
		.Open_File         = "keybindings.json を開く",
		.Reset_All         = "すべてリセット",
		.Reset             = "リセット",
		.Not_Set           = "未設定",
		.Press_Keys        = "キーを押してください",
		.Needs_Mod         = MOD_WORDS_JA + " を含めてください",
		.Reserved          = "コピー・ペースト・取り消しで使用中",
		.Fix_File          = "先に keybindings.json を修正してください",
		.P_Not_Json        = "keybindings.json %d 行目は有効な JSON ではありません。デフォルトのショートカットを使います。",
		.P_Not_List        = "keybindings.json はリストである必要があります。デフォルトのショートカットを使います。",
		.P_Not_Entry       = "keybindings.json %d 行目にはキーとコマンドが必要です。",
		.P_Bad_Key         = "keybindings.json %d 行目: 「%s」はキーではありません。",
		.P_Needs_Modifier  = "keybindings.json %d 行目: 「%s」には " + MOD_WORDS_JA + " が必要です。",
		.P_Reserved        = "keybindings.json %d 行目: %s はコピー・ペースト・取り消しで使用されます。",
		.P_Unknown_Command = "keybindings.json %d 行目: コマンド「%s」は存在しません。",
		.P_Bad_When        = "keybindings.json %d 行目: 条件「%s」は Diri で認識されません。",
		.P_Conflict        = "keybindings.json %d 行目: %s を「%s」に割り当てたため、「%s」からは解除されました。",
	},
	.KO = {
		.Title             = "키보드",
		.Open_File         = "keybindings.json 열기",
		.Reset_All         = "모두 재설정",
		.Reset             = "재설정",
		.Not_Set           = "설정 안 됨",
		.Press_Keys        = "키를 누르세요",
		.Needs_Mod         = MOD_WORDS_KO + " 포함 필요",
		.Reserved          = "복사, 붙여넣기, 실행 취소에 사용됨",
		.Fix_File          = "먼저 keybindings.json을 수정하세요",
		.P_Not_Json        = "keybindings.json %d번째 줄이 올바른 JSON이 아닙니다. 기본 단축키를 사용합니다.",
		.P_Not_List        = "keybindings.json은 목록이어야 합니다. 기본 단축키를 사용합니다.",
		.P_Not_Entry       = "keybindings.json %d번째 줄에는 키와 명령이 필요합니다.",
		.P_Bad_Key         = "keybindings.json %d번째 줄: “%s” — 올바른 키가 아닙니다.",
		.P_Needs_Modifier  = "keybindings.json %d번째 줄: “%s”에 " + MOD_WORDS_KO + " 키가 필요합니다.",
		.P_Reserved        = "keybindings.json %d번째 줄: %s 단축키는 복사, 붙여넣기, 실행 취소에 사용됩니다.",
		.P_Unknown_Command = "keybindings.json %d번째 줄: “%s” 명령이 없습니다.",
		.P_Bad_When        = "keybindings.json %d번째 줄: “%s” 조건은 Diri에서 지원하지 않습니다.",
		.P_Conflict        = "keybindings.json %d번째 줄: %s 단축키가 %s에 할당되어 %s에서는 해제되었습니다.",
	},
}

ktr :: proc(loc: Locale, id: Keys_Str) -> string {
	return KEYS_STRINGS[loc][id]
}

KEY_CMD_LABELS := [Locale][Key_Cmd]string {
	.EN = {
		.None = "",
		.Session_New = "New session",
		.Session_Reopen = "Reopen closed session",
		.Session_Rename = "Rename session",
		.Session_Previous = "Previous session",
		.Session_Next = "Next session",
		.Session_Mru_Next = "Switch to recent session",
		.Session_Mru_Previous = "Switch to previous recent session",
		.Session_1 = "Go to session 1", .Session_2 = "Go to session 2", .Session_3 = "Go to session 3",
		.Session_4 = "Go to session 4", .Session_5 = "Go to session 5", .Session_6 = "Go to session 6",
		.Session_7 = "Go to session 7", .Session_8 = "Go to session 8", .Session_9 = "Go to session 9",
		.Tab_Close = "Close session",
		.Pane_Split_Right = "New session on the right",
		.Pane_Split_Down = "New session below",
		.Pane_Previous = "Previous pane",
		.Pane_Next = "Next pane",
		.Pane_Left = "Pane to the left",
		.Pane_Right = "Pane to the right",
		.Pane_Up = "Pane above",
		.Pane_Down = "Pane below",
		.Pane_Move_Left = "Move pane left",
		.Pane_Move_Right = "Move pane right",
		.Pane_Move_Up = "Move pane up",
		.Pane_Move_Down = "Move pane down",
		.Pane_Big = "Make pane big",
		.Terminal_New = "New terminal in split",
		.Terminal_New_Session = "New terminal",
		.Note_New = "New note",
		.Browser_New = "New browser",
		.Palette_Open = "Command palette",
		.Folder_Open = "Open folder",
		.History_Open = "Session history",
		.Chat_Find = "Find",
		.Chat_Prev_Turn = "Previous turn",
		.Chat_Next_Turn = "Next turn",
		.Effort_Decrease = "Decrease reasoning effort",
		.Effort_Increase = "Increase reasoning effort",
		.Account_Switch = "Switch account",
		.Sidebar_Toggle = "Show or hide sidebar",
		.Sidebar_Flip = "Move sidebar to the other side",
		.Sidebar_Active = "Active chats on top, or back",
		.Space_Next = "Next space",
		.Space_Previous = "Previous space",
		.Space_1 = "Go to space 1", .Space_2 = "Go to space 2", .Space_3 = "Go to space 3", .Space_4 = "Go to space 4", .Space_5 = "Go to space 5", .Space_6 = "Go to space 6",
		.Theme_Toggle = "Switch light and dark",
		.Privacy_Mode = "Privacy mode",
		.Zoom_In = "Zoom in",
		.Zoom_Out = "Zoom out",
		.Zoom_Reset = "Actual size",
		.Canvas_Out = "Zoom out to all sessions",
		.Canvas_In = "Zoom in on a session",
		.Canvas_All = "Show all sessions",
		.Settings_Open = "Settings",
		.Settings_Keyboard = "Keyboard shortcuts",
	},
	.ES = {
		.None = "",
		.Session_New = "Nueva sesión",
		.Session_Reopen = "Reabrir sesión cerrada",
		.Session_Rename = "Renombrar sesión",
		.Session_Previous = "Sesión anterior",
		.Session_Next = "Sesión siguiente",
		.Session_Mru_Next = "Cambiar a sesión reciente",
		.Session_Mru_Previous = "Cambiar a sesión reciente anterior",
		.Session_1 = "Ir a la sesión 1", .Session_2 = "Ir a la sesión 2", .Session_3 = "Ir a la sesión 3",
		.Session_4 = "Ir a la sesión 4", .Session_5 = "Ir a la sesión 5", .Session_6 = "Ir a la sesión 6",
		.Session_7 = "Ir a la sesión 7", .Session_8 = "Ir a la sesión 8", .Session_9 = "Ir a la sesión 9",
		.Tab_Close = "Cerrar sesión",
		.Pane_Split_Right = "Nueva sesión a la derecha",
		.Pane_Split_Down = "Nueva sesión debajo",
		.Pane_Previous = "Panel anterior",
		.Pane_Next = "Panel siguiente",
		.Pane_Left = "Panel a la izquierda",
		.Pane_Right = "Panel a la derecha",
		.Pane_Up = "Panel de arriba",
		.Pane_Down = "Panel de abajo",
		.Pane_Move_Left = "Mover panel a la izquierda",
		.Pane_Move_Right = "Mover panel a la derecha",
		.Pane_Move_Up = "Mover panel arriba",
		.Pane_Move_Down = "Mover panel abajo",
		.Pane_Big = "Ampliar panel",
		.Terminal_New = "Nueva terminal en división",
		.Terminal_New_Session = "Nueva terminal",
		.Note_New = "Nueva nota",
		.Browser_New = "Nuevo navegador",
		.Palette_Open = "Paleta de comandos",
		.Folder_Open = "Abrir carpeta",
		.History_Open = "Historial de sesiones",
		.Chat_Find = "Buscar",
		.Chat_Prev_Turn = "Turno anterior",
		.Chat_Next_Turn = "Turno siguiente",
		.Effort_Decrease = "Reducir esfuerzo de razonamiento",
		.Effort_Increase = "Aumentar esfuerzo de razonamiento",
		.Account_Switch = "Cambiar de cuenta",
		.Sidebar_Toggle = "Mostrar u ocultar barra",
		.Sidebar_Flip = "Mover la barra al otro lado",
		.Sidebar_Active = "Chats activos arriba, o volver",
		.Space_Next = "Espacio siguiente",
		.Space_Previous = "Espacio anterior",
		.Space_1 = "Ir al espacio 1", .Space_2 = "Ir al espacio 2", .Space_3 = "Ir al espacio 3", .Space_4 = "Ir al espacio 4", .Space_5 = "Ir al espacio 5", .Space_6 = "Ir al espacio 6",
		.Theme_Toggle = "Cambiar entre claro y oscuro",
		.Privacy_Mode = "Modo privacidad",
		.Zoom_In = "Ampliar",
		.Zoom_Out = "Reducir",
		.Zoom_Reset = "Tamaño real",
		.Canvas_Out = "Alejar hasta ver todas las sesiones",
		.Canvas_In = "Acercar a una sesión",
		.Canvas_All = "Mostrar todas las sesiones",
		.Settings_Open = "Ajustes",
		.Settings_Keyboard = "Atajos de teclado",
	},
	.ZH = {
		.None = "",
		.Session_New = "新建会话",
		.Session_Reopen = "恢复已关闭会话",
		.Session_Rename = "重命名会话",
		.Session_Previous = "上一个会话",
		.Session_Next = "下一个会话",
		.Session_Mru_Next = "切换到最近会话",
		.Session_Mru_Previous = "切换到上一个最近会话",
		.Session_1 = "转到会话 1", .Session_2 = "转到会话 2", .Session_3 = "转到会话 3",
		.Session_4 = "转到会话 4", .Session_5 = "转到会话 5", .Session_6 = "转到会话 6",
		.Session_7 = "转到会话 7", .Session_8 = "转到会话 8", .Session_9 = "转到会话 9",
		.Tab_Close = "关闭会话",
		.Pane_Split_Right = "在右侧新建会话",
		.Pane_Split_Down = "在下方新建会话",
		.Pane_Previous = "上一个面板",
		.Pane_Next = "下一个面板",
		.Pane_Left = "左侧面板",
		.Pane_Right = "右侧面板",
		.Pane_Up = "上方面板",
		.Pane_Down = "下方面板",
		.Pane_Move_Left = "面板左移",
		.Pane_Move_Right = "面板右移",
		.Pane_Move_Up = "面板上移",
		.Pane_Move_Down = "面板下移",
		.Pane_Big = "放大面板",
		.Terminal_New = "在分屏中新建终端",
		.Terminal_New_Session = "新建终端",
		.Note_New = "新建笔记",
		.Browser_New = "新建浏览器",
		.Palette_Open = "命令面板",
		.Folder_Open = "打开文件夹",
		.History_Open = "会话历史",
		.Chat_Find = "查找",
		.Chat_Prev_Turn = "上一轮对话",
		.Chat_Next_Turn = "下一轮对话",
		.Effort_Decrease = "降低推理强度",
		.Effort_Increase = "提高推理强度",
		.Account_Switch = "切换账号",
		.Sidebar_Toggle = "展开或收起侧边栏",
		.Sidebar_Flip = "把侧边栏移到另一侧",
		.Sidebar_Active = "活跃对话置顶或还原",
		.Space_Next = "下一个空间",
		.Space_Previous = "上一个空间",
		.Space_1 = "转到空间 1", .Space_2 = "转到空间 2", .Space_3 = "转到空间 3", .Space_4 = "转到空间 4", .Space_5 = "转到空间 5", .Space_6 = "转到空间 6",
		.Theme_Toggle = "切换浅色和深色",
		.Privacy_Mode = "隐私模式",
		.Zoom_In = "放大",
		.Zoom_Out = "缩小",
		.Zoom_Reset = "实际大小",
		.Canvas_Out = "缩小查看所有会话",
		.Canvas_In = "放大到会话",
		.Canvas_All = "显示所有会话",
		.Settings_Open = "设置",
		.Settings_Keyboard = "键盘快捷键",
	},
	.JA = {
		.None = "",
		.Session_New = "新しいセッション",
		.Session_Reopen = "閉じたセッションを再び開く",
		.Session_Rename = "セッション名を変更",
		.Session_Previous = "前のセッション",
		.Session_Next = "次のセッション",
		.Session_Mru_Next = "最近のセッションに切り替え",
		.Session_Mru_Previous = "1 つ前の最近のセッションに切り替え",
		.Session_1 = "セッション 1 へ移動", .Session_2 = "セッション 2 へ移動", .Session_3 = "セッション 3 へ移動",
		.Session_4 = "セッション 4 へ移動", .Session_5 = "セッション 5 へ移動", .Session_6 = "セッション 6 へ移動",
		.Session_7 = "セッション 7 へ移動", .Session_8 = "セッション 8 へ移動", .Session_9 = "セッション 9 へ移動",
		.Tab_Close = "セッションを閉じる",
		.Pane_Split_Right = "右に新しいセッション",
		.Pane_Split_Down = "下に新しいセッション",
		.Pane_Previous = "前のペイン",
		.Pane_Next = "次のペイン",
		.Pane_Left = "左のペイン",
		.Pane_Right = "右のペイン",
		.Pane_Up = "上のペイン",
		.Pane_Down = "下のペイン",
		.Pane_Move_Left = "ペインを左へ移動",
		.Pane_Move_Right = "ペインを右へ移動",
		.Pane_Move_Up = "ペインを上へ移動",
		.Pane_Move_Down = "ペインを下へ移動",
		.Pane_Big = "ペインを拡大",
		.Terminal_New = "分割して新しいターミナル",
		.Terminal_New_Session = "新しいターミナル",
		.Note_New = "新しいメモ",
		.Browser_New = "新しいブラウザ",
		.Palette_Open = "コマンドパレット",
		.Folder_Open = "フォルダを開く",
		.History_Open = "セッション履歴",
		.Chat_Find = "検索",
		.Chat_Prev_Turn = "前のターン",
		.Chat_Next_Turn = "次のターン",
		.Effort_Decrease = "推論の強さを下げる",
		.Effort_Increase = "推論の強さを上げる",
		.Account_Switch = "アカウントを切り替え",
		.Sidebar_Toggle = "サイドバーを表示 / 非表示",
		.Sidebar_Flip = "サイドバーを反対側へ移動",
		.Sidebar_Active = "アクティブなチャットを上に、または元に戻す",
		.Space_Next = "次のスペース",
		.Space_Previous = "前のスペース",
		.Space_1 = "スペース 1 へ移動", .Space_2 = "スペース 2 へ移動", .Space_3 = "スペース 3 へ移動", .Space_4 = "スペース 4 へ移動", .Space_5 = "スペース 5 へ移動", .Space_6 = "スペース 6 へ移動",
		.Theme_Toggle = "ライト / ダークを切り替え",
		.Privacy_Mode = "プライバシーモード",
		.Zoom_In = "拡大",
		.Zoom_Out = "縮小",
		.Zoom_Reset = "実際のサイズ",
		.Canvas_Out = "縮小してすべてのセッションを表示",
		.Canvas_In = "セッションにズームイン",
		.Canvas_All = "すべてのセッションを表示",
		.Settings_Open = "設定",
		.Settings_Keyboard = "キーボードショートカット",
	},
	.KO = {
		.None = "",
		.Session_New = "새 세션",
		.Session_Reopen = "닫은 세션 다시 열기",
		.Session_Rename = "세션 이름 변경",
		.Session_Previous = "이전 세션",
		.Session_Next = "다음 세션",
		.Session_Mru_Next = "최근 세션으로 전환",
		.Session_Mru_Previous = "이전 최근 세션으로 전환",
		.Session_1 = "세션 1로 이동", .Session_2 = "세션 2로 이동", .Session_3 = "세션 3으로 이동",
		.Session_4 = "세션 4로 이동", .Session_5 = "세션 5로 이동", .Session_6 = "세션 6으로 이동",
		.Session_7 = "세션 7로 이동", .Session_8 = "세션 8로 이동", .Session_9 = "세션 9로 이동",
		.Tab_Close = "세션 닫기",
		.Pane_Split_Right = "오른쪽에 새 세션",
		.Pane_Split_Down = "아래에 새 세션",
		.Pane_Previous = "이전 창",
		.Pane_Next = "다음 창",
		.Pane_Left = "왼쪽 창",
		.Pane_Right = "오른쪽 창",
		.Pane_Up = "위쪽 창",
		.Pane_Down = "아래쪽 창",
		.Pane_Move_Left = "창을 왼쪽으로 이동",
		.Pane_Move_Right = "창을 오른쪽으로 이동",
		.Pane_Move_Up = "창을 위로 이동",
		.Pane_Move_Down = "창을 아래로 이동",
		.Pane_Big = "창 크게 보기",
		.Terminal_New = "분할 화면에 새 터미널",
		.Terminal_New_Session = "새 터미널",
		.Note_New = "새 메모",
		.Browser_New = "새 브라우저",
		.Palette_Open = "명령 팔레트",
		.Folder_Open = "폴더 열기",
		.History_Open = "세션 기록",
		.Chat_Find = "찾기",
		.Chat_Prev_Turn = "이전 턴",
		.Chat_Next_Turn = "다음 턴",
		.Effort_Decrease = "추론 강도 낮추기",
		.Effort_Increase = "추론 강도 높이기",
		.Account_Switch = "계정 전환",
		.Sidebar_Toggle = "사이드바 표시 또는 숨기기",
		.Sidebar_Flip = "사이드바를 반대쪽으로 이동",
		.Sidebar_Active = "활성 채팅을 위로, 또는 되돌리기",
		.Space_Next = "다음 공간",
		.Space_Previous = "이전 공간",
		.Space_1 = "공간 1(으)로 이동", .Space_2 = "공간 2(으)로 이동", .Space_3 = "공간 3(으)로 이동", .Space_4 = "공간 4(으)로 이동", .Space_5 = "공간 5(으)로 이동", .Space_6 = "공간 6(으)로 이동",
		.Theme_Toggle = "라이트 / 다크 전환",
		.Privacy_Mode = "프라이버시 모드",
		.Zoom_In = "확대",
		.Zoom_Out = "축소",
		.Zoom_Reset = "실제 크기",
		.Canvas_Out = "축소하여 모든 세션 보기",
		.Canvas_In = "세션으로 확대",
		.Canvas_All = "모든 세션 보기",
		.Settings_Open = "설정",
		.Settings_Keyboard = "키보드 단축키",
	},
}

key_cmd_label :: proc(loc: Locale, c: Key_Cmd) -> string {
	return KEY_CMD_LABELS[loc][c]
}

// A problem in the person's language.
keys_problem_text :: proc(p: Keys_Problem, loc: Locale, allocator := context.temp_allocator) -> string {
	f := ktr(loc, Keys_Str(int(Keys_Str.P_Not_Json) + int(p.kind)))
	switch p.kind {
	case .Not_Json, .Not_Entry:
		return fmt.aprintf(f, p.line, allocator = allocator)
	case .Not_List:
		return strings.clone(f, allocator)
	case .Bad_Key, .Needs_Modifier, .Unknown_Command, .Bad_When:
		return fmt.aprintf(f, p.line, p.text, allocator = allocator)
	case .Reserved:
		ch, ok := keys_parse_chord(p.text)
		return fmt.aprintf(f, p.line, ok ? key_label(keys_chord_symbols(ch)) : p.text, allocator = allocator)
	case .Conflict:
		return fmt.aprintf(f, p.line, key_label(p.text), key_cmd_label(loc, p.cmd_b), key_cmd_label(loc, p.cmd_a), allocator = allocator)
	}
	return ""
}

// ── Page ──────────────────────────────────────────────────────────────────────

keys_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (anim: bool) {
	u := &g_keys_ui
	k := &g_keys
	loc := app.locale
	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	live := live && rect_contains(vp, mx, my)
	x, w := pane.x + 28, max(f32(260), pane.w - 56)
	y := pane.y + 72 - scroll_shown(sa)
	u.rows, u.resets = {}, {}

	old_clip := dl.clip
	_ = clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)

	// The two actions: the file, and (once anything is changed) Reset all.
	open_l := ktr(loc, .Open_File)
	ow := measure_text(open_l, 12.5, .Regular) + 28
	u.open_r = Rect{x, y, ow, 30}
	draw_ff_button(dl, u.open_r, open_l, .Outline, th, .Compact, live && rect_contains(u.open_r, mx, my), false, false)
	u.reset_all_r = {}
	if len(k.entries) > 0 || !k.file_ok {
		rl := ktr(loc, .Reset_All)
		u.reset_all_r = Rect{x + ow + 8, y, measure_text(rl, 12.5, .Regular) + 28, 30}
		draw_ff_button(dl, u.reset_all_r, rl, .Outline, th, .Compact, live && rect_contains(u.reset_all_r, mx, my), false, false)
	}
	y += 46

	// What is wrong with the file, one line each.
	if len(k.problems) > 0 {
		for p in k.problems {
			txt := keys_problem_text(p, loc)
			col := p.kind == .Conflict ? th.text_secondary : skin_danger()
			draw_text_ellipsized(dl, txt, x, Rect{x, y, w, 20}, w, 12.5, col, .Regular)
			tip(Rect{x, y, min(w, measure_text(txt, 12.5, .Regular)), 20}, txt, "", int(p.line) * 16 + int(p.kind), !live)
			y += 22
		}
		y += 12
	}

	for c in KEYS_ROW_ORDER {
		if !key_cmd_here(c) || !spaces_key_shown(c) do continue
		rr := Rect{x - 10, y, w + 20, KEYS_ROW_H}
		u.rows[c] = rr
		hov := live && rect_contains(rr, mx, my)
		rec := u.recording == c
		if rec {
			draw_rect(dl, rr, th.active_fill, 8)
		} else if hov {
			draw_rect(dl, rr, th.hover_fill, 8)
		}
		right := w
		if rec {
			msg := ktr(loc, .Press_Keys)
			switch u.msg {
			case .None:
			case .Needs_Mod: msg = ktr(loc, .Needs_Mod)
			case .Reserved:  msg = ktr(loc, .Reserved)
			case .Fix_File:  msg = ktr(loc, .Fix_File)
			}
			draw_text_right(dl, msg, Rect{x, y, w, KEYS_ROW_H}, 0, 12.5, th.text, .Regular)
			right -= measure_text(msg, 12.5, .Regular) + 16
		} else {
			keys := keys_label_all(k, c)
			if len(keys) == 0 {
				keys = ktr(loc, .Not_Set)
			}
			draw_text_right(dl, keys, Rect{x, y, w, KEYS_ROW_H}, 0, 12.5, len(keys_label_all(k, c)) > 0 ? th.text_secondary : th.text_muted, .Regular)
			right -= measure_text(keys, 12.5, .Regular) + 16
			if hov && keys_changed(k, c) {
				rl := ktr(loc, .Reset)
				rw := measure_text(rl, 12.5, .Regular)
				r_r := Rect{x + right - rw - 6, y + 5, rw + 12, KEYS_ROW_H - 10}
				u.resets[c] = r_r
				r_hov := rect_contains(r_r, mx, my)
				if r_hov do draw_rect(dl, r_r, th.hover_fill, 6)
				draw_text_centered_y(dl, rl, r_r.x + 6, r_r, 12.5, r_hov ? th.text : th.text_muted, .Regular)
				right -= rw + 24
			}
		}
		draw_text_ellipsized(dl, key_cmd_label(loc, c), x, Rect{x, y, right, KEYS_ROW_H}, right, 13.5, th.text, .Regular)
		tip(rr, KEY_CMD_ID[c], "", 9000 + int(c), !live || rec) // the name keybindings.json uses
		y += KEYS_ROW_H
	}

	dl.fade = old_fade
	dl.clip = old_clip
	sa.content_h = y + 20 - vp.y + scroll_shown(sa)
	if over := max(0, sa.content_h - vp.h); sa.offset > over {
		sa.offset = over
		anim = true
	}
	return draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt) || anim
}

keys_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	u := &g_keys_ui
	hit :: proc(r: Rect, x, y: f32) -> bool {return r.w > 0 && rect_contains(r, x, y)}
	if hit(u.open_r, x, y) {
		u.recording = .None
		keys_open_file(&g_keys)
		return true
	}
	if hit(u.reset_all_r, x, y) {
		u.recording = .None
		_ = keys_reset_all(&g_keys)
		return true
	}
	for c in Key_Cmd {
		if hit(u.resets[c], x, y) {
			u.recording = .None
			_ = keys_reset_one(&g_keys, c)
			return true
		}
	}
	for c in Key_Cmd {
		if !hit(u.rows[c], x, y) do continue
		u.recording = u.recording == c ? .None : c
		u.msg = .None
		return true
	}
	u.recording = .None
	return false
}

// While a row waits for keys, every key goes to it (⌘K is recorded, not the palette opened).
keys_capture_event :: proc(app: ^App_State, ev: Event) -> bool {
	u := &g_keys_ui
	if u.recording == .None do return false
	if app.settings_tab != .Keyboard || !settings_on_top(app) {
		u.recording = .None
		return false
	}
	#partial switch ev.kind {
	case .Text, .IME_Marked:
		return true
	case .Key_Down:
		if ev.key == .Escape && ev.mods == 0 {
			u.recording = .None
			return true
		}
		ch, cok := keys_chord_from_event(ev)
		if !cok do return true
		switch {
		case ch.mods & (MOD_CMD | MOD_CTRL) == 0: u.msg = .Needs_Mod
		case keys_chord_reserved(ch):              u.msg = .Reserved
		case !keys_rebind(&g_keys, u.recording, ch): u.msg = .Fix_File
		case:
			u.recording = .None
			u.msg = .None
		}
		return true
	}
	return false
}

// After a load with problems: the first one, briefly, at the top of the window. Settings ›
// Keyboard keeps the full list.
keys_notice_draw :: proc(dl: ^Draw_List, th: ^Theme, sheet: Rect, top_y: f32, dt: f32) -> (anim: bool) {
	k := &g_keys
	if k.notice_t <= 0 || len(k.notice) == 0 do return false
	k.notice_t = max(0, k.notice_t - dt)
	notice_capsule_draw(dl, th, sheet, top_y, k.notice, k.notice_t)
	return k.notice_t > 0
}

// One line at the top of the window that goes by itself; `left` = seconds it still has.
notice_capsule_draw :: proc(dl: ^Draw_List, th: ^Theme, sheet: Rect, top_y: f32, text: string, left: f32) {
	alpha := clamp(left / 0.25, 0, 1)
	max_w := min(sheet.w - 80, 620)
	tw := min(measure_text(text, 12.5, .Regular), max_w - 28)
	r := Rect{sheet.x + (sheet.w - tw - 28) * 0.5, top_y, tw + 28, 30}
	bg := th.surfaces[4]; bg[3] *= alpha
	bd := th.border_strong; bd[3] *= alpha
	tx := th.text; tx[3] *= alpha
	draw_rect(dl, r, bg, 15, bd, 1)
	draw_text_ellipsized(dl, text, r.x + 14, r, tw, 12.5, tx, .Regular)
}
