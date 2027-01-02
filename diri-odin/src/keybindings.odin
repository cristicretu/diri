package diri

import "base:intrinsics"
import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// Keyboard shortcuts: one table of commands, each with a stable id and its default keys, and the
// person's changes to it in ~/.diri-odin/keybindings.json (docs/keybindings.md).
//
//   keys_resolve        which command an Event runs, if any (main.odin dispatches it)
//   keys_load_text      defaults + the file's entries -> live bindings, problems, conflicts
//   keys_tick           once per frame: reloads the file when it changed (one stat every 0.5 s)
//
// The defaults reproduce the hard-coded checks they replaced, modifier slack included: ⌘J used to
// fire with any other modifier held, ⌘P only without ⇧. `ignore` on a binding is that slack. The
// person's own bindings are exact. keybindings_tests.odin compares every key and modifier against
// the old checks.

Key_Cmd :: enum u8 {
	None,
	Session_New,
	Session_Reopen,
	Session_Rename,
	Session_Previous,
	Session_Next,
	Session_Mru_Next,
	Session_Mru_Previous,
	Session_1,
	Session_2,
	Session_3,
	Session_4,
	Session_5,
	Session_6,
	Session_7,
	Session_8,
	Session_9,
	Tab_Close,
	Pane_Split_Right,
	Pane_Split_Down,
	Pane_Previous,
	Pane_Next,
	Pane_Left,
	Pane_Right,
	Pane_Up,
	Pane_Down,
	Pane_Move_Left,
	Pane_Move_Right,
	Pane_Move_Up,
	Pane_Move_Down,
	Pane_Big,
	Terminal_New,
	Terminal_New_Session,
	Note_New,
	Browser_New,
	Palette_Open,
	Folder_Open,
	History_Open,
	Chat_Find,
	Chat_Prev_Turn,
	Chat_Next_Turn,
	Effort_Decrease,
	Effort_Increase,
	Account_Switch,
	Sidebar_Toggle,
	Sidebar_Flip,
	Sidebar_Active,
	Space_Next,
	Space_Previous,
	Space_1,
	Space_2,
	Space_3,
	Space_4,
	Space_5,
	Space_6,
	Theme_Toggle,
	Privacy_Mode,
	Zoom_In,
	Zoom_Out,
	Zoom_Reset,
	Canvas_Out,
	Canvas_In,
	Canvas_All,
	Settings_Open,
	Settings_Keyboard,
}

// Stable ids: what keybindings.json names. Never rename one; add a new id instead.
KEY_CMD_ID := [Key_Cmd]string {
	.None              = "",
	.Session_New       = "session.new",
	.Session_Reopen    = "session.reopenClosed",
	.Session_Rename    = "session.rename",
	.Session_Previous     = "session.previous",
	.Session_Next         = "session.next",
	.Session_Mru_Next     = "session.mruNext",
	.Session_Mru_Previous = "session.mruPrevious",
	.Session_1            = "session.goTo1",
	.Session_2         = "session.goTo2",
	.Session_3         = "session.goTo3",
	.Session_4         = "session.goTo4",
	.Session_5         = "session.goTo5",
	.Session_6         = "session.goTo6",
	.Session_7         = "session.goTo7",
	.Session_8         = "session.goTo8",
	.Session_9         = "session.goTo9",
	.Tab_Close         = "tab.close",
	.Pane_Split_Right  = "pane.splitRight",
	.Pane_Split_Down   = "pane.splitDown",
	.Pane_Previous     = "pane.focusPrevious",
	.Pane_Next         = "pane.focusNext",
	.Pane_Left         = "pane.focusLeft",
	.Pane_Right        = "pane.focusRight",
	.Pane_Up           = "pane.focusUp",
	.Pane_Down         = "pane.focusDown",
	.Pane_Move_Left    = "pane.moveLeft",
	.Pane_Move_Right   = "pane.moveRight",
	.Pane_Move_Up      = "pane.moveUp",
	.Pane_Move_Down    = "pane.moveDown",
	.Pane_Big          = "pane.big",
	.Terminal_New      = "terminal.new",
	.Terminal_New_Session = "terminal.newSession",
	.Note_New          = "note.new",
	.Browser_New       = "browser.new",
	.Palette_Open      = "palette.open",
	.Folder_Open       = "folder.open",
	.History_Open      = "history.open",
	.Chat_Find         = "chat.find",
	.Chat_Prev_Turn    = "chat.previousTurn",
	.Chat_Next_Turn    = "chat.nextTurn",
	.Effort_Decrease   = "effort.decrease",
	.Effort_Increase   = "effort.increase",
	.Account_Switch    = "account.switch",
	.Sidebar_Toggle    = "sidebar.toggle",
	.Sidebar_Flip      = "sidebar.flip",
	.Sidebar_Active    = "sidebar.activeOnTop",
	.Space_Next        = "space.next",
	.Space_Previous    = "space.previous",
	.Space_1           = "space.goTo1",
	.Space_2           = "space.goTo2",
	.Space_3           = "space.goTo3",
	.Space_4           = "space.goTo4",
	.Space_5           = "space.goTo5",
	.Space_6           = "space.goTo6",
	.Theme_Toggle      = "theme.toggle",
	.Privacy_Mode      = "view.privacyMode",
	.Zoom_In           = "view.zoomIn",
	.Zoom_Out          = "view.zoomOut",
	.Zoom_Reset        = "view.zoomReset",
	.Canvas_Out        = "canvas.zoomOut",
	.Canvas_In         = "canvas.zoomIn",
	.Canvas_All        = "canvas.showAll",
	.Settings_Open     = "settings.open",
	.Settings_Keyboard = "settings.keyboard",
}

// Whether this system has the command (Settings lists only these).
key_cmd_here :: proc(c: Key_Cmd) -> bool {
	#partial switch c {
	case .None:        return false
	case .Browser_New: return HAS_BROWSER
	}
	return true
}

// ── Chords ────────────────────────────────────────────────────────────────────

// A key with its modifiers. `key` is the lowercase ASCII character the key types without
// modifiers ('k', '1', '[', '/'), or one of the KEY_* codes below for keys that type nothing.
Chord :: struct {
	mods: u32,
	key:  u8,
}

KEY_UP        :: u8(0x80)
KEY_DOWN      :: u8(0x81)
KEY_LEFT      :: u8(0x82)
KEY_RIGHT     :: u8(0x83)
KEY_ENTER     :: u8(0x84)
KEY_ESCAPE    :: u8(0x85)
KEY_TAB       :: u8(0x86)
KEY_BACKSPACE :: u8(0x87)
KEY_DELETE    :: u8(0x88)
KEY_HOME      :: u8(0x89)
KEY_END       :: u8(0x8A)
KEY_PAGE_UP   :: u8(0x8B)
KEY_PAGE_DOWN :: u8(0x8C)

MOD_ANY :: MOD_SHIFT | MOD_ALT | MOD_CTRL
MOD_AC  :: MOD_ALT | MOD_CTRL

// Set by the native menu on the key it sends (platform_macos.m, menuDispatchKey); keys_frame_begin
// takes it off before anything else reads the event.
MOD_MENU :: u32(0x100)

// Odin-only key: run command `mods` (a Key_Cmd) whatever its keys are. The menu sends it for a
// command that has no key left.
KEY_CODE_COMMAND :: Key_Code(1000)

@(private = "file")
KEY_NAMES := [?]struct {
	name: string,
	key:  u8,
}{
	{"up", KEY_UP}, {"down", KEY_DOWN}, {"left", KEY_LEFT}, {"right", KEY_RIGHT},
	{"enter", KEY_ENTER}, {"return", KEY_ENTER}, {"escape", KEY_ESCAPE}, {"esc", KEY_ESCAPE},
	{"tab", KEY_TAB}, {"backspace", KEY_BACKSPACE}, {"delete", KEY_DELETE}, {"home", KEY_HOME},
	{"end", KEY_END}, {"pageup", KEY_PAGE_UP}, {"pagedown", KEY_PAGE_DOWN}, {"space", ' '},
	{"plus", '='}, {"minus", '-'}, {"comma", ','}, {"slash", '/'}, {"backslash", '\\'},
	{"period", '.'}, {"semicolon", ';'}, {"quote", '\''}, {"backquote", '`'},
	{"bracketleft", '['}, {"bracketright", ']'},
}

// The ASCII a key code types, for the keys that have one.
@(private = "file")
key_code_char :: proc(k: Key_Code) -> u8 {
	#partial switch k {
	case .A: return 'a'
	case .B: return 'b'
	case .C: return 'c'
	case .D: return 'd'
	case .F: return 'f'
	case .G: return 'g'
	case .J: return 'j'
	case .K: return 'k'
	case .L: return 'l'
	case .N: return 'n'
	case .P: return 'p'
	case .R: return 'r'
	case .T: return 't'
	case .V: return 'v'
	case .W: return 'w'
	case .X: return 'x'
	case .Z: return 'z'
	case .Num_0: return '0'
	case .Num_1 ..= .Num_9: return u8('1' + int(k) - int(Key_Code.Num_1))
	case .Comma: return ','
	case .Period: return '.'
	case .Slash: return '/'
	case .Backslash: return '\\'
	case .LBracket: return '['
	case .RBracket: return ']'
	case .Equal: return '='
	case .Minus: return '-'
	case .Space: return ' '
	case .Up: return KEY_UP
	case .Down: return KEY_DOWN
	case .Left: return KEY_LEFT
	case .Right: return KEY_RIGHT
	case .Enter: return KEY_ENTER
	case .Escape: return KEY_ESCAPE
	case .Tab: return KEY_TAB
	case .Backspace: return KEY_BACKSPACE
	case .Delete: return KEY_DELETE
	case .Home: return KEY_HOME
	case .End: return KEY_END
	case .Page_Up: return KEY_PAGE_UP
	case .Page_Down: return KEY_PAGE_DOWN
	}
	return 0
}

// The key code a character has, if any (the menu needs it to send a key).
key_char_code :: proc(c: u8) -> Key_Code {
	for k in Key_Code {
		if k != .Unknown && key_code_char(k) == c do return k
	}
	return .Unknown
}

// A key that has a code of its own is only ever matched by that code, never by the character it
// typed: the old checks read codes, and a layout that puts 'j' on another key must not start
// matching ⌘J there.
@(private = "file")
key_char_has_code :: proc(c: u8) -> bool {return key_char_code(c) != .Unknown}

// The shifted character back to the key that typed it (US layout).
@(private = "file")
key_unshift :: proc(c: u8) -> u8 {
	switch c {
	case 'A' ..= 'Z': return c + 32
	case '!': return '1'
	case '@': return '2'
	case '#': return '3'
	case '$': return '4'
	case '%': return '5'
	case '^': return '6'
	case '&': return '7'
	case '*': return '8'
	case '(': return '9'
	case ')': return '0'
	case '{': return '['
	case '}': return ']'
	case '?': return '/'
	case '|': return '\\'
	case '<': return ','
	case '>': return '.'
	case ':': return ';'
	case '"': return '\''
	case '~': return '`'
	case '_': return '-'
	case '+': return '='
	}
	return c
}

keys_chord_from_event :: proc(ev: Event) -> (Chord, bool) {
	if ev.kind != .Key_Down do return {}, false
	mods := ev.mods & (MOD_SHIFT | MOD_CTRL | MOD_ALT | MOD_CMD)
	if c := key_code_char(ev.key); c != 0 do return Chord{mods, c}, true
	if ev.key != .Unknown || ev.text_len < 1 do return {}, false
	c := key_unshift(ev.text[0])
	if c < 0x21 || c > 0x7E || key_char_has_code(c) do return {}, false
	return Chord{mods, c}, true
}

// "cmd+shift+k" -> Chord. Modifier names: cmd (command, meta, super, mod), ctrl (control),
// alt (option, opt), shift. Off macOS cmd is Ctrl, as everywhere else in the app.
keys_parse_chord :: proc(s: string) -> (Chord, bool) {
	ch: Chord
	rest := strings.trim_space(s)
	if len(rest) == 0 do return {}, false
	for {
		i := strings.index_byte(rest, '+')
		if i <= 0 || i == len(rest) - 1 do break // a lone "+" or a trailing "+" is the key itself
		part := strings.to_lower(strings.trim_space(rest[:i]), context.temp_allocator)
		switch part {
		case "cmd", "command", "meta", "super", "mod": ch.mods |= MOD_CMD
		case "ctrl", "control":                        ch.mods |= MOD_CTRL
		case "alt", "option", "opt":                   ch.mods |= MOD_ALT
		case "shift":                                  ch.mods |= MOD_SHIFT
		case: return {}, false
		}
		rest = rest[i + 1:]
	}
	k := strings.to_lower(strings.trim_space(rest), context.temp_allocator)
	if k == "+" do k = "="
	if len(k) == 1 {
		c := k[0]
		if c < 0x21 || c > 0x7E do return {}, false
		ch.key = key_unshift(c)
		return ch, true
	}
	for n in KEY_NAMES do if n.name == k {ch.key = n.key; return ch, true}
	return {}, false
}

// Chord -> "cmd+shift+k", as keybindings.json writes it.
keys_chord_string :: proc(c: Chord, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	if c.mods & MOD_CMD != 0 do strings.write_string(&b, "cmd+")
	if c.mods & MOD_CTRL != 0 do strings.write_string(&b, "ctrl+")
	if c.mods & MOD_ALT != 0 do strings.write_string(&b, "alt+")
	if c.mods & MOD_SHIFT != 0 do strings.write_string(&b, "shift+")
	if c.key >= 0x80 || c.key == ' ' {
		for n in KEY_NAMES do if n.key == c.key {strings.write_string(&b, n.name); break}
	} else {
		strings.write_byte(&b, c.key)
	}
	return strings.to_string(b)
}

// Chord -> "⌘⇧K", in the app's own order; key_label turns it into "Ctrl+Shift+K" off macOS.
keys_chord_symbols :: proc(c: Chord, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	if c.mods & MOD_CMD != 0 do strings.write_string(&b, "⌘")
	if c.mods & MOD_CTRL != 0 do strings.write_string(&b, "⌃")
	if c.mods & MOD_ALT != 0 do strings.write_string(&b, "⌥")
	if c.mods & MOD_SHIFT != 0 do strings.write_string(&b, "⇧")
	switch c.key {
	case KEY_UP:        strings.write_string(&b, "↑")
	case KEY_DOWN:      strings.write_string(&b, "↓")
	case KEY_LEFT:      strings.write_string(&b, "←")
	case KEY_RIGHT:     strings.write_string(&b, "→")
	case KEY_ENTER:     strings.write_string(&b, "↩")
	case KEY_ESCAPE:    strings.write_string(&b, "Esc")
	case KEY_TAB:       strings.write_string(&b, "Tab")
	case KEY_BACKSPACE: strings.write_string(&b, "⌫")
	case KEY_DELETE:    strings.write_string(&b, "Del")
	case KEY_HOME:      strings.write_string(&b, "Home")
	case KEY_END:       strings.write_string(&b, "End")
	case KEY_PAGE_UP:   strings.write_string(&b, "PgUp")
	case KEY_PAGE_DOWN: strings.write_string(&b, "PgDn")
	case ' ':           strings.write_string(&b, "Space")
	case 'a' ..= 'z':   strings.write_byte(&b, c.key - 32)
	case:               strings.write_byte(&b, c.key)
	}
	return strings.to_string(b)
}

// ⌘C, ⌘V, ⌘X, ⌘A and ⌘Z (with any other modifier) edit text wherever focus is (edit_commands.odin)
// and are taken before any command sees them.
keys_chord_reserved :: proc(c: Chord) -> bool {
	if c.mods & MOD_CMD == 0 do return false
	switch c.key {
	case 'a', 'c', 'v', 'x', 'z': return true
	}
	return false
}

// ── Conditions ────────────────────────────────────────────────────────────────

Keys_Ctx_Flag :: enum u8 {
	Terminal, // a terminal has the keyboard
	Note,
	Browser,
	Chat,     // a chat or the home composer
	Dialog,   // a menu, palette or dialog is open
}
Keys_Ctx :: bit_set[Keys_Ctx_Flag; u8]

@(private = "file")
KEY_WHEN_NAMES := [Keys_Ctx_Flag]string {
	.Terminal = "terminalFocus",
	.Note     = "noteFocus",
	.Browser  = "browserFocus",
	.Chat     = "chatFocus",
	.Dialog   = "dialogOpen",
}

// "terminalFocus && !dialogOpen" -> flags that must be on, flags that must be off.
keys_parse_when :: proc(s: string) -> (on, off: Keys_Ctx, ok: bool) {
	if len(strings.trim_space(s)) == 0 do return {}, {}, true
	rest := s
	for part in strings.split_iterator(&rest, "&&") {
		p := strings.trim_space(part)
		neg := strings.has_prefix(p, "!")
		if neg do p = strings.trim_space(p[1:])
		found := false
		for name, f in KEY_WHEN_NAMES {
			if name != p do continue
			if neg do off += {f}
			else do on += {f}
			found = true
		}
		if !found do return {}, {}, false
	}
	return on, off, true
}

// ── Defaults ──────────────────────────────────────────────────────────────────

@(private = "file")
Key_Default :: struct {
	cmd:    Key_Cmd,
	key:    string,
	ignore: u32,    // modifiers that may also be held (what the old check allowed)
	when_:  string,
	early:  bool,   // checked before the open menus and fields see the key (main.odin)
}

// ⌃1; off the Mac, where that is a session's, Ctrl+Alt+1.
SPACE_MODS :: "ctrl+" when ODIN_OS == .Darwin else "cmd+alt+"
// ⌃⌘→; off the Mac Ctrl is ⌘ and Ctrl+Alt+→ goes between panes, so Ctrl+Alt+PgDn.
SPACE_NEXT :: "ctrl+cmd+right" when ODIN_OS == .Darwin else "cmd+alt+pagedown"
SPACE_PREVIOUS :: "ctrl+cmd+left" when ODIN_OS == .Darwin else "cmd+alt+pageup"

@(private = "file")
KEY_DEFAULTS := [?]Key_Default{
	{.Session_New, "cmd+t", MOD_AC, "", false},
	{.Session_New, "cmd+n", MOD_AC, "", false},
	{.Session_Reopen, "cmd+shift+t", MOD_AC, "", false},
	{.Session_Rename, "cmd+r", 0, "!dialogOpen", true},
	{.Session_Previous, "cmd+up", 0, "!dialogOpen", true},
	{.Session_Previous, "cmd+shift+[", MOD_AC, "", false},
	{.Session_Next, "cmd+down", 0, "!dialogOpen", true},
	{.Session_Next, "cmd+shift+]", MOD_AC, "", false},
	{.Session_Mru_Next, "ctrl+tab", 0, "", true},
	{.Session_Mru_Previous, "ctrl+shift+tab", 0, "", true},
	{.Session_1, "cmd+1", MOD_ANY, "", false},
	{.Session_2, "cmd+2", MOD_ANY, "", false},
	{.Session_3, "cmd+3", MOD_ANY, "", false},
	{.Session_4, "cmd+4", MOD_ANY, "", false},
	{.Session_5, "cmd+5", MOD_ANY, "", false},
	{.Session_6, "cmd+6", MOD_ANY, "", false},
	{.Session_7, "cmd+7", MOD_ANY, "", false},
	{.Session_8, "cmd+8", MOD_ANY, "", false},
	{.Session_9, "cmd+9", MOD_ANY, "", false},
	{.Tab_Close, "cmd+w", MOD_ANY, "", false},
	{.Pane_Split_Right, "cmd+d", MOD_AC, "", false},
	{.Pane_Split_Down, "cmd+shift+d", MOD_AC, "", false},
	{.Pane_Previous, "cmd+[", MOD_AC, "", false},
	{.Pane_Next, "cmd+]", MOD_AC, "", false},
	{.Pane_Left, "cmd+alt+left", 0, "!dialogOpen", true},
	{.Pane_Right, "cmd+alt+right", 0, "!dialogOpen", true},
	{.Pane_Up, "cmd+alt+up", 0, "!dialogOpen", true},
	{.Pane_Down, "cmd+alt+down", 0, "!dialogOpen", true},
	{.Pane_Move_Left, "cmd+alt+shift+left", 0, "!dialogOpen", true},
	{.Pane_Move_Right, "cmd+alt+shift+right", 0, "!dialogOpen", true},
	{.Pane_Move_Up, "cmd+alt+shift+up", 0, "!dialogOpen", true},
	{.Pane_Move_Down, "cmd+alt+shift+down", 0, "!dialogOpen", true},
	{.Pane_Big, "cmd+shift+enter", 0, "!dialogOpen", true},
	{.Terminal_New, "cmd+j", MOD_AC, "", false},
	{.Terminal_New_Session, "cmd+shift+j", MOD_AC, "", false},
	{.Note_New, "cmd+shift+n", MOD_AC, "", false},
	{.Browser_New, "cmd+shift+b", MOD_AC, "", false},
	{.Palette_Open, "cmd+k", MOD_ANY, "", false},
	{.Folder_Open, "cmd+p", MOD_AC, "", false},
	{.History_Open, "cmd+y", MOD_SHIFT, "", false},
	{.Chat_Find, "cmd+f", 0, "", false},
	{.Chat_Prev_Turn, "ctrl+shift+up", 0, "chatFocus && !dialogOpen", false},
	{.Chat_Next_Turn, "ctrl+shift+down", 0, "chatFocus && !dialogOpen", false},
	{.Effort_Decrease, "ctrl+shift+,", 0, "chatFocus && !dialogOpen", false},
	{.Effort_Increase, "ctrl+shift+.", 0, "chatFocus && !dialogOpen", false},
	{.Account_Switch, "cmd+shift+a", 0, "", false}, // account_badge.odin
	{.Sidebar_Toggle, "cmd+b", MOD_ANY, "", false},
	{.Sidebar_Flip, "cmd+\\", MOD_ANY, "", false},
	{.Sidebar_Active, "cmd+.", 0, "", false}, // sidebar_gather.odin
	{.Space_Next, SPACE_NEXT, 0, "!dialogOpen", true}, // spaces.odin
	{.Space_Previous, SPACE_PREVIOUS, 0, "!dialogOpen", true},
	{.Space_1, SPACE_MODS + "1", 0, "!dialogOpen", true},
	{.Space_2, SPACE_MODS + "2", 0, "!dialogOpen", true},
	{.Space_3, SPACE_MODS + "3", 0, "!dialogOpen", true},
	{.Space_4, SPACE_MODS + "4", 0, "!dialogOpen", true},
	{.Space_5, SPACE_MODS + "5", 0, "!dialogOpen", true},
	{.Space_6, SPACE_MODS + "6", 0, "!dialogOpen", true},
	{.Theme_Toggle, "cmd+shift+l", MOD_AC, "", false},
	{.Privacy_Mode, "cmd+shift+h", 0, "", false},
	{.Zoom_In, "cmd+=", MOD_ANY, "", false},
	{.Zoom_Out, "cmd+-", MOD_ANY, "", false},
	{.Zoom_Reset, "cmd+0", MOD_ANY, "", false},
	{.Canvas_Out, "cmd+alt+-", MOD_SHIFT, "", false}, // canvas.odin
	{.Canvas_In, "cmd+alt+=", MOD_SHIFT, "", false},
	{.Canvas_All, "cmd+alt+0", MOD_SHIFT, "", false},
	{.Settings_Open, "cmd+,", MOD_ANY, "", false},
	{.Settings_Keyboard, "cmd+/", MOD_ANY, "", false},
}

// ── State ─────────────────────────────────────────────────────────────────────

Key_Binding :: struct {
	chord:   Chord,
	cmd:     Key_Cmd,
	ignore:  u32,
	when_on: Keys_Ctx,
	when_off: Keys_Ctx,
	early:   bool,
	line:    int, // keybindings.json line; 0 = a default
	shadowed: bool, // another binding on the same key and condition comes later and wins
}

// One entry of keybindings.json as written, kept so Settings can rewrite the file.
Key_Entry :: struct {
	key:     string,
	command: string, // "" = null
	when_:   string,
	line:    int,
}

Keys_Problem_Kind :: enum u8 {
	Not_Json,
	Not_List,
	Not_Entry,
	Bad_Key,
	Needs_Modifier,
	Reserved,
	Unknown_Command,
	Bad_When,
	Conflict,
}

Keys_Problem :: struct {
	kind:  Keys_Problem_Kind,
	line:  int,
	text:  string, // the key or command as written; for Conflict the key
	cmd_a: Key_Cmd, // Conflict: the one that loses
	cmd_b: Key_Cmd, // Conflict: the one that wins
}

Keys_State :: struct {
	arena:     mem.Dynamic_Arena,
	arena_on:  bool,
	inited:    bool, // keys_reset ran: the defaults are in
	bindings:  [dynamic]Key_Binding,
	entries:   [dynamic]Key_Entry,
	problems:  [dynamic]Keys_Problem,
	file_ok:   bool, // the file parsed (or is absent): Settings may rewrite it
	// File watch
	path:      string,
	checked:   time.Tick,
	mtime:     time.Time,
	size:      i64,
	exists:    bool,
	loaded:    bool,
	// The in-app notice: a load whose problems are new.
	notice_t:  f32,
	notice:    string,
	generation: int, // bumped on every load; the menu and labels follow it
	menu_now:  [KEYS_MENU_N]Chord, // the key each menu item shows (keys_menu_sync)
}

KEYS_MENU_N :: 17

g_keys: Keys_State

@(private = "file")
keys_alloc :: proc(k: ^Keys_State) -> mem.Allocator {
	if !k.arena_on { // the heap: lives as long as the app, never a test's tracking allocator
		mem.dynamic_arena_init(&k.arena, runtime.heap_allocator(), runtime.heap_allocator(), 16 * 1024)
		k.arena_on = true
	}
	return mem.dynamic_arena_allocator(&k.arena)
}

keys_destroy :: proc(k: ^Keys_State) {
	if k.arena_on do mem.dynamic_arena_destroy(&k.arena)
	k.arena_on = false
	k.inited = false
}

keys_reset :: proc(k: ^Keys_State) {
	if k.arena_on do mem.dynamic_arena_free_all(&k.arena)
	a := keys_alloc(k)
	k.bindings = make([dynamic]Key_Binding, a)
	k.entries = make([dynamic]Key_Entry, a)
	k.problems = make([dynamic]Keys_Problem, a)
	k.file_ok = true
	k.inited = true
	for d in KEY_DEFAULTS {
		if !key_cmd_here(d.cmd) do continue
		ch, ok := keys_parse_chord(d.key)
		on, off, wok := keys_parse_when(d.when_)
		assert(ok && wok, d.key)
		append(&k.bindings, Key_Binding{chord = ch, cmd = d.cmd, ignore = d.ignore, when_on = on, when_off = off, early = d.early})
	}
}

// ── Loading ───────────────────────────────────────────────────────────────────

// Defaults, then the file's entries in order. A broken entry is skipped and reported; the rest
// still apply. A file that isn't JSON at all leaves the defaults.
keys_load_text :: proc(k: ^Keys_State, text: string) {
	keys_reset(k)
	k.generation += 1
	if len(strings.trim_space(text)) == 0 do return
	context.allocator = context.temp_allocator // the parsed JSON; what is kept is cloned into the arena
	Item :: struct {
		v:    json.Value,
		line: int,
	}
	items := make([dynamic]Item)
	bad_line := 0
	not_list := false
	p := json.make_parser_from_string(text, .JSON5, false, context.temp_allocator)
	parse: {
		if p.curr_token.kind == .EOF do break parse // comments only
		if p.curr_token.kind != .Open_Bracket {
			not_list = p.curr_token.kind != .Invalid
			bad_line = max(1, p.curr_token.line)
			break parse
		}
		_, _ = json.advance_token(&p)
		for p.curr_token.kind != .Close_Bracket {
			line := p.curr_token.line
			v, err := json.parse_value(&p)
			if err != nil {
				bad_line = max(1, line) // the entry that doesn't parse
				break parse
			}
			append(&items, Item{v, line})
			if json.parse_comma(&p) do break
		}
		if p.curr_token.kind != .Close_Bracket do bad_line = max(1, p.curr_token.line)
	}
	if bad_line > 0 { // nothing from a file that can't be read whole: the defaults
		keys_problem(k, not_list ? .Not_List : .Not_Json, bad_line)
		k.file_ok = false
		return
	}
	a := keys_alloc(k)
	for it in items do keys_apply_value(k, it.v, it.line, a)
	keys_find_conflicts(k)
	slice.stable_sort_by(k.problems[:], proc(x, y: Keys_Problem) -> bool {return x.line < y.line}) // in file order
}

@(private = "file")
keys_problem :: proc(k: ^Keys_State, kind: Keys_Problem_Kind, line: int, text := "", a: Key_Cmd = .None, b: Key_Cmd = .None) {
	append(&k.problems, Keys_Problem{kind, line, strings.clone(text, keys_alloc(k)), a, b})
}

@(private = "file")
keys_apply_value :: proc(k: ^Keys_State, v: json.Value, line: int, a: mem.Allocator) {
	obj, is_obj := v.(json.Object)
	if !is_obj {
		keys_problem(k, .Not_Entry, line)
		return
	}
	key_s, has_key := obj["key"].(json.String)
	cmd_s, has_cmd := obj["command"].(json.String)
	_, cmd_null := obj["command"].(json.Null)
	when_s, _ := obj["when"].(json.String)
	if !has_cmd && !cmd_null {
		keys_problem(k, .Not_Entry, line)
		return
	}
	append(&k.entries, Key_Entry{strings.clone(key_s, a), has_cmd ? strings.clone(cmd_s, a) : "", strings.clone(when_s, a), line})
	keys_apply_entry(k, k.entries[len(k.entries) - 1], has_key)
}

key_cmd_from_id :: proc(id: string) -> Key_Cmd {
	for s, c in KEY_CMD_ID do if c != .None && s == id do return c
	return .None
}

@(private = "file")
keys_apply_entry :: proc(k: ^Keys_State, e: Key_Entry, has_key: bool) {
	unbind := len(e.command) == 0 || strings.has_prefix(e.command, "-")
	cmd := Key_Cmd.None
	if len(e.command) > 0 {
		cmd = key_cmd_from_id(unbind ? e.command[1:] : e.command)
		if cmd == .None {
			keys_problem(k, .Unknown_Command, e.line, e.command)
			return
		}
	}
	ch: Chord
	if has_key && len(e.key) > 0 {
		ok: bool
		ch, ok = keys_parse_chord(e.key)
		if !ok {
			keys_problem(k, .Bad_Key, e.line, e.key)
			return
		}
	} else if !unbind || cmd == .None {
		keys_problem(k, .Not_Entry, e.line) // a shortcut needs its key; "-cmd" alone clears them all
		return
	}
	on, off, wok := keys_parse_when(e.when_)
	if !wok {
		keys_problem(k, .Bad_When, e.line, e.when_)
		return
	}
	if unbind {
		has_chord := has_key && len(e.key) > 0
		for i := len(k.bindings) - 1; i >= 0; i -= 1 {
			b := k.bindings[i]
			if cmd != .None && b.cmd != cmd do continue
			if has_chord && b.chord != ch do continue
			ordered_remove(&k.bindings, i)
		}
		return
	}
	if ch.mods & (MOD_CMD | MOD_CTRL) == 0 {
		keys_problem(k, .Needs_Modifier, e.line, e.key)
		return
	}
	if keys_chord_reserved(ch) {
		keys_problem(k, .Reserved, e.line, e.key)
		return
	}
	if !key_cmd_here(cmd) do return
	append(&k.bindings, Key_Binding{chord = ch, cmd = cmd, when_on = on, when_off = off, line = e.line})
}

// Two bindings on the same key under the same condition: the later one wins. Reported when the
// person's file is involved (the defaults never collide; keybindings_tests.odin).
@(private = "file")
keys_find_conflicts :: proc(k: ^Keys_State) {
	for &b, i in k.bindings {
		for j in i + 1 ..< len(k.bindings) {
			o := k.bindings[j]
			if o.chord != b.chord || o.when_on != b.when_on || o.when_off != b.when_off do continue
			b.shadowed = true
			if o.cmd != b.cmd && o.line > 0 {
				keys_problem(k, .Conflict, o.line, keys_chord_symbols(b.chord), b.cmd, o.cmd)
			}
			break
		}
	}
}

// ── Resolving ─────────────────────────────────────────────────────────────────

Keys_Phase :: enum u8 {
	Any,
	Early,
	Late,
}

// The command an event runs, or .None. Of the bindings that match, the one with the most
// modifiers of its own wins (⌘⇧T over ⌘T held with ⇧), then an exact match, then the later one.
keys_resolve :: proc(k: ^Keys_State, ev: Event, ctx: Keys_Ctx, phase := Keys_Phase.Any) -> Key_Cmd {
	if ev.kind == .Key_Down && ev.key == KEY_CODE_COMMAND {
		if phase == .Early || ev.mods > u32(max(Key_Cmd)) do return .None
		return Key_Cmd(ev.mods)
	}
	chord, ok := keys_chord_from_event(ev)
	if !ok do return .None
	if !k.inited do keys_reset(k) // before the first frame loads the file
	best := -1
	best_score := -1
	for b, i in k.bindings {
		if b.shadowed || b.chord.key != chord.key || (chord.mods &~ b.ignore) != b.chord.mods do continue
		if b.when_on - ctx != {} || b.when_off & ctx != {} do continue
		score := int(intrinsics.count_ones(b.chord.mods)) * 4 + (chord.mods == b.chord.mods ? 2 : 0)
		if score >= best_score {
			best, best_score = i, score
		}
	}
	if best < 0 do return .None
	b := k.bindings[best]
	if phase == .Early && !b.early do return .None
	if phase == .Late && b.early do return .None
	return b.cmd
}

// Whether `ev` runs `cmd` (history_palette.odin asks this for its own toggle key).
keys_event_is :: proc(ev: Event, cmd: Key_Cmd, ctx: Keys_Ctx = {}) -> bool {
	return keys_resolve(&g_keys, ev, ctx) == cmd
}

// The keys a command answers to now, in order; the first is the one labels show.
keys_for :: proc(k: ^Keys_State, cmd: Key_Cmd, out: []Chord) -> int {
	if !k.inited do keys_reset(k)
	n := 0
	for b in k.bindings {
		if b.cmd != cmd || b.shadowed || n >= len(out) do continue
		dup := false
		for c in out[:n] do if c == b.chord do dup = true
		if !dup {out[n] = b.chord; n += 1}
	}
	return n
}

// "⌘K" for a label or tooltip ("" when the command has no key), as this system writes it: the
// first of its keys that works from where the keyboard is (key_label leaves out the others).
keys_label :: proc(cmd: Key_Cmd) -> string {
	ch: [8]Chord
	n := keys_for(&g_keys, cmd, ch[:])
	for c in ch[:n] do if l := key_label(keys_chord_symbols(c)); len(l) > 0 do return l
	return ""
}

// Every key of a command, "⌘T / ⌘N".
keys_label_all :: proc(k: ^Keys_State, cmd: Key_Cmd, allocator := context.temp_allocator) -> string {
	ch: [8]Chord
	n := keys_for(k, cmd, ch[:])
	b := strings.builder_make(allocator)
	for c in ch[:n] {
		l := key_label(keys_chord_symbols(c))
		if len(l) == 0 do continue // no key reaches it from here
		if strings.builder_len(b) > 0 do strings.write_string(&b, " / ")
		strings.write_string(&b, l)
	}
	return strings.to_string(b)
}

// ── The file ──────────────────────────────────────────────────────────────────

keys_path :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("%s/keybindings.json", diri_data_dir(context.temp_allocator), allocator = allocator)
}

KEYS_CHECK_EVERY :: 500 * time.Millisecond

// Once per frame. Reloads when the file's time or size changed; one stat every half second.
keys_tick :: proc(k: ^Keys_State, loc: Locale, force := false) {
	force := force
	if !k.loaded {
		if len(k.path) == 0 do k.path = keys_path(runtime.heap_allocator())
		k.loaded = true
		force = true
	}
	now := time.tick_now()
	if !force && time.tick_diff(k.checked, now) < KEYS_CHECK_EVERY do return
	k.checked = now
	fi, err := os.stat(k.path, context.temp_allocator)
	exists := err == nil
	if !force && exists == k.exists && (!exists || (fi.modification_time == k.mtime && fi.size == k.size)) do return
	k.exists = exists
	k.mtime = exists ? fi.modification_time : {}
	k.size = exists ? fi.size : 0
	text := ""
	if exists {
		data, rerr := os.read_entire_file(k.path, context.temp_allocator)
		if rerr == nil do text = string(data)
	}
	keys_load_text(k, text)
	keys_menu_sync(k)
	k.notice = ""
	k.notice_t = 0
	for p in k.problems {
		if p.kind == .Conflict do continue
		k.notice = keys_problem_text(p, loc, keys_alloc(k))
		k.notice_t = KEYS_NOTICE_SECS
		break
	}
}

KEYS_NOTICE_SECS :: f32(8)

KEYS_FILE_HEADER :: `// Diri keyboard shortcuts. Each entry is {"key": "cmd+shift+k", "command": "palette.open"}.
// "-palette.open" as the command removes that key from it. Later entries win.
// Settings > Keyboard lists every command; changing a key there rewrites this file.
`

// Writes the entries back, one per line. Comments in the file are not kept.
keys_encode :: proc(entries: []Key_Entry, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, KEYS_FILE_HEADER)
	strings.write_string(&b, "[\n")
	for e, i in entries {
		strings.write_string(&b, "  {")
		if len(e.key) > 0 {
			strings.write_string(&b, `"key": `)
			json_write_string(&b, e.key)
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, `"command": `)
		if len(e.command) > 0 do json_write_string(&b, e.command)
		else do strings.write_string(&b, "null")
		if len(e.when_) > 0 {
			strings.write_string(&b, `, "when": `)
			json_write_string(&b, e.when_)
		}
		strings.write_string(&b, i < len(entries) - 1 ? "},\n" : "}\n")
	}
	strings.write_string(&b, "]\n")
	return strings.to_string(b)
}

@(private = "file")
json_write_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for c in transmute([]u8)s {
		switch c {
		case '"', '\\': strings.write_byte(b, '\\'); strings.write_byte(b, c)
		case '\n':      strings.write_string(b, `\n`)
		case 0 ..< 0x20: fmt.sbprintf(b, `\u%04x`, c)
		case:           strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
keys_write :: proc(k: ^Keys_State, entries: []Key_Entry) -> bool {
	when ODIN_TEST {
		if len(k.path) == 0 do return false // a test names its own file, never the shared test data folder's
	}
	if len(k.path) == 0 do k.path = keys_path(runtime.heap_allocator())
	_ = os.make_directory(diri_data_dir(context.temp_allocator))
	data := keys_encode(entries)
	if diri_atomic_write_file(strings.clone_to_cstring(k.path, context.temp_allocator), raw_data(data), i32(len(data))) != 0 do return false
	keys_load_text(k, data)
	keys_menu_sync(k)
	k.notice, k.notice_t = "", 0
	if fi, err := os.stat(k.path, context.temp_allocator); err == nil {
		k.exists, k.mtime, k.size = true, fi.modification_time, fi.size
	}
	return true
}

// Entries with `cmd` set to `chord` (Settings > Keyboard). The command's other keys go, the key
// leaves whatever command had it, and nothing else in the file changes.
keys_rebind_entries :: proc(k: ^Keys_State, cmd: Key_Cmd, chord: Chord, allocator := context.temp_allocator) -> [dynamic]Key_Entry {
	out := make([dynamic]Key_Entry, allocator)
	id := KEY_CMD_ID[cmd]
	key := keys_chord_string(chord, allocator)
	for e in k.entries {
		if e.command == id || e.command == strings.concatenate({"-", id}, context.temp_allocator) do continue
		if e.key == key && len(e.when_) == 0 && len(e.command) > 0 && e.command[0] != '-' do continue // the key leaves its old command
		append(&out, e)
	}
	// The defaults that would still answer: the command's own, and another command's on this key.
	for d in KEY_DEFAULTS {
		if !key_cmd_here(d.cmd) do continue
		dc, _ := keys_parse_chord(d.key)
		if d.cmd == cmd && dc != chord {
			append(&out, Key_Entry{key = d.key, command = strings.concatenate({"-", id}, allocator)})
		} else if d.cmd != cmd && dc == chord {
			append(&out, Key_Entry{key = d.key, command = strings.concatenate({"-", KEY_CMD_ID[d.cmd]}, allocator)})
		}
	}
	append(&out, Key_Entry{key = key, command = id})
	return out
}

// Entries with everything about `cmd` taken out, so its defaults are back.
keys_reset_entries :: proc(k: ^Keys_State, cmd: Key_Cmd, allocator := context.temp_allocator) -> [dynamic]Key_Entry {
	out := make([dynamic]Key_Entry, allocator)
	id := KEY_CMD_ID[cmd]
	for e in k.entries {
		if e.command == id || e.command == strings.concatenate({"-", id}, context.temp_allocator) do continue
		append(&out, e)
	}
	return out
}

keys_rebind :: proc(k: ^Keys_State, cmd: Key_Cmd, chord: Chord) -> bool {
	if !k.file_ok do return false
	return keys_write(k, keys_rebind_entries(k, cmd, chord)[:])
}

keys_reset_one :: proc(k: ^Keys_State, cmd: Key_Cmd) -> bool {
	if !k.file_ok do return false
	return keys_write(k, keys_reset_entries(k, cmd)[:])
}

keys_reset_all :: proc(k: ^Keys_State) -> bool {
	return keys_write(k, nil)
}

// Whether the command's keys differ from its defaults (Settings shows Reset for these).
keys_changed :: proc(k: ^Keys_State, cmd: Key_Cmd) -> bool {
	id := KEY_CMD_ID[cmd]
	for e in k.entries {
		if e.command == id || (len(e.command) > 1 && e.command[0] == '-' && e.command[1:] == id) do return true
	}
	for b in k.bindings do if b.cmd == cmd && b.shadowed && b.line == 0 do return true
	return false
}

// Creates the file (header and an empty list) when there is none, then opens it.
keys_open_file :: proc(k: ^Keys_State) {
	if len(k.path) == 0 do k.path = keys_path(runtime.heap_allocator())
	if !os.exists(k.path) do _ = keys_write(k, nil)
	when NATIVE_PLATFORM {
		diri_os_open_url(strings.clone_to_cstring(fmt.tprintf("file://%s", k.path), context.temp_allocator))
	}
}

// ── Frame hooks ───────────────────────────────────────────────────────────────

// Before anything reads the events: a menu key becomes the key that is set for its command now
// (the menu shows that one), or KEY_CODE_COMMAND when the command has none.
keys_frame_begin :: proc(events: []Event, k: ^Keys_State) {
	for &ev in events {
		if ev.kind != .Key_Down || ev.mods & MOD_MENU == 0 do continue
		ev.mods &~= MOD_MENU
		keys_menu_event(k, &ev)
	}
}

// ── Native menu (macOS) ───────────────────────────────────────────────────────

// The menu items that send a command's key (platform_macos.m, setup_menu), by the key each was
// made with. Their shortcut follows the command's keys.
@(private = "file")
Keys_Menu_Item :: struct {
	key:  Key_Code,
	mods: u32,
	cmd:  Key_Cmd,
	nth:  int, // a command with two items (New Tab ⌘T, New Launchpad ⌘N) shows its keys in order
}

@(private = "file")
KEYS_MENU := [KEYS_MENU_N]Keys_Menu_Item{
	{.T, MOD_CMD, .Session_New, 0},
	{.N, MOD_CMD, .Session_New, 1},
	{.D, MOD_CMD, .Pane_Split_Right, 0},
	{.D, MOD_CMD | MOD_SHIFT, .Pane_Split_Down, 0},
	{.J, MOD_CMD, .Terminal_New, 0},
	{.R, MOD_CMD, .Session_Rename, 0},
	{.W, MOD_CMD, .Tab_Close, 0},
	{.T, MOD_CMD | MOD_SHIFT, .Session_Reopen, 0},
	{.K, MOD_CMD, .Palette_Open, 0},
	{.P, MOD_CMD, .Folder_Open, 0},
	{.B, MOD_CMD, .Sidebar_Toggle, 0},
	{.Backslash, MOD_CMD, .Sidebar_Flip, 0},
	{.L, MOD_CMD | MOD_SHIFT, .Theme_Toggle, 0},
	{.Equal, MOD_CMD, .Zoom_In, 0},
	{.Minus, MOD_CMD, .Zoom_Out, 0},
	{.Num_0, MOD_CMD, .Zoom_Reset, 0},
	{.Slash, MOD_CMD, .Settings_Keyboard, 0},
}

// A key the menu can show: ⌘ held, a key with a code, no condition.
@(private = "file")
keys_menu_can_show :: proc(b: Key_Binding) -> bool {
	return b.chord.mods & MOD_CMD != 0 && b.when_on == {} && b.when_off == {} && key_char_code(b.chord.key) != .Unknown
}

keys_menu_sync :: proc(k: ^Keys_State) {
	for it, i in KEYS_MENU {
		now: Chord // what the item shows now; key 0 = nothing
		n := 0
		for b in k.bindings {
			if b.cmd != it.cmd || b.shadowed || !keys_menu_can_show(b) do continue
			if n == it.nth {now = b.chord; break}
			n += 1
		}
		k.menu_now[i] = now
		when ODIN_OS == .Darwin && !ODIN_TEST {
			if k == &g_keys {
				eq: [2]u8
				eq[0] = now.key
				as_made := now == Chord{it.mods, key_code_char(it.key)}
				diri_os_menu_set_key(i32(it.key), it.mods, cstring(raw_data(eq[:])), now.mods, as_made)
			}
		}
	}
}

// A key the menu sent (its item's original key) -> the key its command has now.
keys_menu_event :: proc(k: ^Keys_State, ev: ^Event) {
	for it, i in KEYS_MENU {
		if it.key != ev.key || it.mods != ev.mods do continue
		if now := k.menu_now[i]; now.key != 0 {
			ev.key = key_char_code(now.key)
			ev.mods = now.mods
			ev.text_len = 0
		} else {
			ev.key = KEY_CODE_COMMAND
			ev.mods = u32(it.cmd)
		}
		return
	}
}

// The first key of a command as symbols ("⌘K"), for tip(), which turns it into this system's words.
keys_symbols :: proc(cmd: Key_Cmd) -> string {
	ch: [1]Chord
	if keys_for(&g_keys, cmd, ch[:]) == 0 do return ""
	return keys_chord_symbols(ch[0])
}

// What has the keyboard, for `when` conditions.
keys_app_ctx :: proc(app: ^App_State) -> Keys_Ctx {
	ctx: Keys_Ctx
	if app.beh.overlay_count > 0 do ctx += {.Dialog}
	if app.active_agent < 0 || app.active_agent >= app.agent_count {
		ctx += {.Chat} // the home composer
		return ctx
	}
	switch row_kind(&app.agents[app.active_agent]) {
	case .Terminal: ctx += {.Terminal}
	case .Note:     ctx += {.Note}
	case .Browser:  ctx += {.Browser}
	case .Chat:     ctx += {.Chat}
	case .Diff, .Phone, .Plugin:
	}
	return ctx
}
