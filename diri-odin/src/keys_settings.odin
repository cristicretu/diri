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
	.History_Open, .Chat_Find, .Chat_Prev_Turn, .Chat_Next_Turn, .Effort_Decrease, .Effort_Increase, .Session_Rename, .Tab_Close, .Session_Reopen,
	.Pane_Split_Right, .Pane_Split_Down, .Pane_Previous, .Pane_Next, .Pane_Left, .Pane_Right, .Pane_Up, .Pane_Down,
	.Pane_Move_Left, .Pane_Move_Right, .Pane_Move_Up, .Pane_Move_Down, .Pane_Big,
	.Session_Previous, .Session_Next, .Session_Mru_Next, .Session_Mru_Previous,
	.Session_1, .Session_2, .Session_3, .Session_4, .Session_5, .Session_6, .Session_7, .Session_8, .Session_9,
	.Sidebar_Toggle, .Sidebar_Flip, .Theme_Toggle, .Privacy_Mode, .Zoom_In, .Zoom_Out, .Zoom_Reset,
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
		.Sidebar_Toggle = "Show or hide sidebar",
		.Sidebar_Flip = "Move sidebar to the other side",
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
		.Sidebar_Toggle = "Mostrar u ocultar barra",
		.Sidebar_Flip = "Mover la barra al otro lado",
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
		.Sidebar_Toggle = "展开或收起侧边栏",
		.Sidebar_Flip = "把侧边栏移到另一侧",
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
			col := p.kind == .Conflict ? th.text_secondary : rgba_hex(0xEF4444)
			draw_text_ellipsized(dl, txt, x, Rect{x, y, w, 20}, w, 12.5, col, .Regular)
			tip(Rect{x, y, min(w, measure_text(txt, 12.5, .Regular)), 20}, txt, "", int(p.line) * 16 + int(p.kind), !live)
			y += 22
		}
		y += 12
	}

	for c in KEYS_ROW_ORDER {
		if !key_cmd_here(c) do continue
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
