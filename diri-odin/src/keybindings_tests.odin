package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The hard-coded checks the command table replaced (main.odin before keybindings.odin), kept here
// as the reference the defaults must agree with on every key and modifier.
@(private = "file")
old_shortcut :: proc(ev: Event, dialog: bool) -> (cmd: Key_Cmd, early: bool) {
	if ev.kind != .Key_Down do return .None, false
	m := ev.mods
	cmd_held := m & MOD_CMD != 0
	shift := m & MOD_SHIFT != 0
	// history_palette.odin
	if cmd_held && m & (MOD_CTRL | MOD_ALT) == 0 && ev.key == .Unknown && ev.text_len >= 1 && (ev.text[0] == 'y' || ev.text[0] == 'Y') {
		return .History_Open, false
	}
	if m == MOD_CMD && !dialog {
		#partial switch ev.key {
		case .Up:   return .Session_Previous, true
		case .Down: return .Session_Next, true
		case .R:    return .Session_Rename, true
		}
	}
	if m == MOD_CMD | MOD_ALT && !dialog { // toolbar.odin, added after the table: focus the pane that way
		#partial switch ev.key {
		case .Left:  return .Pane_Left, true
		case .Right: return .Pane_Right, true
		case .Up:    return .Pane_Up, true
		case .Down:  return .Pane_Down, true
		}
	}
	if m == MOD_CMD | MOD_ALT | MOD_SHIFT && !dialog { // split_hold.odin, added after the table: move the pane that way
		#partial switch ev.key {
		case .Left:  return .Pane_Move_Left, true
		case .Right: return .Pane_Move_Right, true
		case .Up:    return .Pane_Move_Up, true
		case .Down:  return .Pane_Move_Down, true
		}
	}
	if m == MOD_CMD | MOD_SHIFT && !dialog && ev.key == .Enter do return .Pane_Big, true // split_motion.odin, added after the table
	if m == MOD_CTRL && ev.key == .Tab do return .Session_Mru_Next, true
	if m == MOD_CTRL | MOD_SHIFT && ev.key == .Tab do return .Session_Mru_Previous, true
	if m == MOD_CTRL | MOD_SHIFT && !dialog { // added after the table: chat turn nav & reasoning effort
		#partial switch ev.key {
		case .Up:     return .Chat_Prev_Turn, false
		case .Down:   return .Chat_Next_Turn, false
		case .Comma:  return .Effort_Decrease, false
		case .Period: return .Effort_Increase, false
		}
	}
	if m == (ODIN_OS == .Darwin ? MOD_CTRL : MOD_CMD | MOD_ALT) && !dialog && ev.key >= .Num_1 && ev.key <= .Num_6 {
		return Key_Cmd(int(Key_Cmd.Space_1) + int(ev.key) - int(Key_Code.Num_1)), true // spaces.odin, added after the table
	}
	if m == (ODIN_OS == .Darwin ? MOD_CMD | MOD_CTRL : MOD_CMD | MOD_ALT) && !dialog { // spaces.odin, added after the table
		if ev.key == (ODIN_OS == .Darwin ? .Left : .Page_Up) do return .Space_Previous, true
		if ev.key == (ODIN_OS == .Darwin ? .Right : .Page_Down) do return .Space_Next, true
	}
	if !cmd_held do return .None, false
	if m & MOD_ALT != 0 && m & MOD_CTRL == 0 { // canvas.odin, added after the table: ⌥ moved off text zoom
		#partial switch ev.key {
		case .Equal: return .Canvas_In, false
		case .Minus: return .Canvas_Out, false
		case .Num_0: return .Canvas_All, false
		}
	}
	#partial switch ev.key {
	case .Equal:     return .Zoom_In, false
	case .Minus:     return .Zoom_Out, false
	case .Num_0:     return .Zoom_Reset, false
	case .V, .X, .C: return .None, false // copy / paste, not commands
	case .J:         return shift ? .Terminal_New_Session : .Terminal_New, false
	case .K:         return .Palette_Open, false
	case .P:         if !shift do return .Folder_Open, false
	}
	if HAS_BROWSER && shift && ev.key == .B do return .Browser_New, false
	#partial switch ev.key {
	case .N:            return shift ? .Note_New : .Session_New, false
	case .T:            return shift ? .Session_Reopen : .Session_New, false
	case .D:            return shift ? .Pane_Split_Down : .Pane_Split_Right, false
	case .W:            return .Tab_Close, false
	case .Z:            return .None, false
	case .Num_1 ..= .Num_9: return Key_Cmd(int(Key_Cmd.Session_1) + int(ev.key) - int(Key_Code.Num_1)), false
	case .LBracket:     return shift ? .Session_Previous : .Pane_Previous, false
	case .RBracket:     return shift ? .Session_Next : .Pane_Next, false
	case .B:            return .Sidebar_Toggle, false
	case .Backslash:    return .Sidebar_Flip, false
	case .Period:       if m == MOD_CMD do return .Sidebar_Active, false // sidebar_gather.odin
	case .L:            if shift do return .Theme_Toggle, false
	case .A:            if m == MOD_CMD | MOD_SHIFT do return .Account_Switch, false // account_badge.odin
	case .Slash:        return .Settings_Keyboard, false
	case .Comma:        return .Settings_Open, false
	}
	// Find in chat's own check (chat_find.odin before the table): ⌘F without ⇧.
	if m == MOD_CMD && ev.key == .F do return .Chat_Find, false
	return .None, false
}

@(private = "file")
text_ev :: proc(c: u8, mods: u32) -> Event {
	ev := Event{kind = .Key_Down, key = .Unknown, mods = mods}
	ev.text[0] = c
	ev.text_len = 1
	return ev
}

@(private = "file")
key_ev :: proc(k: Key_Code, mods: u32) -> Event {
	return Event{kind = .Key_Down, key = k, mods = mods}
}

@(private = "file")
fresh :: proc(text := "") -> ^Keys_State {
	k := new(Keys_State)
	keys_load_text(k, text)
	return k
}

@(test)
test_keys_defaults_match_old_checks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	k := fresh()
	defer {keys_destroy(k); free(k)}
	events := make([dynamic]Event, context.temp_allocator)
	for kc in Key_Code {
		if kc == .Unknown || kc == .Menu_Welcome || kc == .Menu_Whats_New do continue
		for m in u32(0) ..< 16 do append(&events, key_ev(kc, m))
	}
	// Keys without a code arrive as the character they type; 'j' on another key is not ⌘J.
	for c in ([]u8{'y', 'Y', 'f', 'e', 'q', 'j', 'k', '1'}) {
		for m in u32(0) ..< 16 do append(&events, text_ev(c, m))
	}
	bad := 0
	for &ev in events {
		for dialog in ([]bool{false, true}) {
			ctx := dialog ? Keys_Ctx{.Dialog} : Keys_Ctx{.Chat}
			want, want_early := old_shortcut(ev, dialog)
			got := keys_resolve(k, ev, ctx)
			early := keys_resolve(k, ev, ctx, .Early)
			late := keys_resolve(k, ev, ctx, .Late)
			ok := got == want && (want_early ? early == want && late == .None : early == .None && late == want)
			if !ok && bad < 10 {
				testing.expectf(t, false, "key %v text %q mods %x dialog %v: old %v (early %v), now %v / early %v / late %v", ev.key, string(ev.text[:ev.text_len]), ev.mods, dialog, want, want_early, got, early, late)
			}
			if !ok do bad += 1
		}
	}
	testing.expect_value(t, bad, 0)
}

@(test)
test_keys_defaults_never_conflict :: proc(t: ^testing.T) {
	k := fresh()
	defer {keys_destroy(k); free(k)}
	testing.expect_value(t, len(k.problems), 0)
	for b, i in k.bindings {
		testing.expect(t, !b.shadowed, KEY_CMD_ID[b.cmd])
		for o in k.bindings[i + 1:] do testing.expectf(t, o.chord != b.chord || o.when_on != b.when_on, "%s and %s share a key", KEY_CMD_ID[b.cmd], KEY_CMD_ID[o.cmd])
	}
	// Every command that exists here has a label in every language and a default key.
	for c in Key_Cmd {
		if !key_cmd_here(c) do continue
		for l in Locale do testing.expect(t, len(key_cmd_label(l, c)) > 0, KEY_CMD_ID[c])
		ch: [2]Chord
		testing.expect(t, keys_for(k, c, ch[:]) > 0, KEY_CMD_ID[c])
		testing.expect_value(t, key_cmd_from_id(KEY_CMD_ID[c]), c)
	}
	for l in Locale do for s in Keys_Str do testing.expect(t, len(ktr(l, s)) > 0)
}

@(test)
test_keys_parse_chord :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	P :: proc(s: string) -> Chord {c, _ := keys_parse_chord(s); return c}
	testing.expect_value(t, P("cmd+k"), Chord{MOD_CMD, 'k'})
	testing.expect_value(t, P("Cmd+Shift+K"), Chord{MOD_CMD | MOD_SHIFT, 'k'})
	testing.expect_value(t, P("ctrl+alt+up"), Chord{MOD_CTRL | MOD_ALT, KEY_UP})
	testing.expect_value(t, P("command+option+["), Chord{MOD_CMD | MOD_ALT, '['})
	testing.expect_value(t, P("cmd++"), Chord{MOD_CMD, '='})
	testing.expect_value(t, P("cmd+plus"), Chord{MOD_CMD, '='})
	testing.expect_value(t, P("mod+/"), Chord{MOD_CMD, '/'})
	testing.expect_value(t, P("cmd+shift+?"), Chord{MOD_CMD | MOD_SHIFT, '/'})
	testing.expect_value(t, P("cmd+enter"), Chord{MOD_CMD, KEY_ENTER})
	for bad in ([]string{"", "cmd+", "hyper+k", "cmd+kk", "cmd+é"}) {
		_, ok := keys_parse_chord(bad)
		testing.expect(t, !ok, bad)
	}
	// Written back the way it was read.
	for s in ([]string{"cmd+k", "cmd+shift+[", "ctrl+alt+up", "cmd+space", "cmd+="}) {
		testing.expect_value(t, keys_chord_string(P(s)), s)
	}
	testing.expect_value(t, keys_chord_symbols(P("cmd+shift+k")), "⌘⇧K")
	testing.expect_value(t, keys_chord_symbols(P("cmd+up")), "⌘↑")
	testing.expect_value(t, key_label_other(keys_chord_symbols(P("cmd+shift+k")), false), "Ctrl+Shift+K")
}

@(test)
test_keys_overrides_add_and_unbind :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	k := fresh(`[
		// a second key for the palette, and ⌘K taken away from it
		{"key": "cmd+shift+p", "command": "palette.open"},
		{"key": "cmd+k", "command": "-palette.open"},
		// no key for Go to session 9, nothing at all on ⌘J
		{"command": "-session.goTo9"},
		{"key": "cmd+j", "command": null},
		// Find moves to ⌘E, only in chats
		{"key": "cmd+f", "command": "-chat.find"},
		{"key": "cmd+e", "command": "chat.find", "when": "chatFocus && !dialogOpen"},
	]`)
	defer {keys_destroy(k); free(k)}
	testing.expect_value(t, len(k.problems), 0)
	chat := Keys_Ctx{.Chat}
	testing.expect_value(t, keys_resolve(k, key_ev(.P, MOD_CMD | MOD_SHIFT), chat), Key_Cmd.Palette_Open)
	testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD), chat), Key_Cmd.None)
	testing.expect_value(t, keys_resolve(k, key_ev(.P, MOD_CMD), chat), Key_Cmd.Folder_Open) // untouched
	testing.expect_value(t, keys_resolve(k, key_ev(.Num_9, MOD_CMD), chat), Key_Cmd.None)
	testing.expect_value(t, keys_resolve(k, key_ev(.Num_8, MOD_CMD), chat), Key_Cmd.Session_8)
	testing.expect_value(t, keys_resolve(k, key_ev(.J, MOD_CMD), chat), Key_Cmd.None)
	testing.expect_value(t, keys_resolve(k, text_ev('f', MOD_CMD), chat), Key_Cmd.None)
	testing.expect_value(t, keys_resolve(k, text_ev('e', MOD_CMD), chat), Key_Cmd.Chat_Find)
	testing.expect_value(t, keys_resolve(k, text_ev('e', MOD_CMD), {.Terminal}), Key_Cmd.None)
	testing.expect_value(t, keys_resolve(k, text_ev('e', MOD_CMD), {.Chat, .Dialog}), Key_Cmd.None)
	// The person's keys are exact: ⌘⇧⌥P is not the palette.
	testing.expect_value(t, keys_resolve(k, key_ev(.P, MOD_CMD | MOD_SHIFT | MOD_ALT), chat), Key_Cmd.None)
	testing.expect(t, keys_changed(k, .Palette_Open))
	testing.expect(t, !keys_changed(k, .Folder_Open))
	testing.expect_value(t, keys_label_all(k, .Palette_Open), key_label("⌘⇧P"))
}

@(test)
test_keys_conflicts_later_wins :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	k := fresh(`[
		{"key": "cmd+k", "command": "chat.find"},
		{"key": "cmd+e", "command": "terminal.new"},
		{"key": "cmd+e", "command": "note.new"},
	]`)
	defer {keys_destroy(k); free(k)}
	testing.expect_value(t, len(k.problems), 2)
	if len(k.problems) == 2 {
		p := k.problems[0]
		testing.expect_value(t, p.kind, Keys_Problem_Kind.Conflict)
		testing.expect_value(t, p.line, 2)
		testing.expect_value(t, p.cmd_a, Key_Cmd.Palette_Open)
		testing.expect_value(t, p.cmd_b, Key_Cmd.Chat_Find)
		testing.expect_value(t, keys_problem_text(p, .EN), fmt.tprintf("keybindings.json line 2 gives %s to Find, so Command palette no longer has it.", key_label("⌘K")))
		testing.expect_value(t, k.problems[1].line, 4)
	}
	testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD), {}), Key_Cmd.Chat_Find)
	// The palette's ⌘K is gone with all its slack: ⌘⇧K no longer opens it either.
	testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD | MOD_SHIFT), {}), Key_Cmd.None)
	testing.expect_value(t, keys_resolve(k, text_ev('e', MOD_CMD), {}), Key_Cmd.Note_New)
	ch: [2]Chord
	testing.expect_value(t, keys_for(k, .Palette_Open, ch[:]), 0)
	testing.expect_value(t, keys_label(.None), "")
}

@(test)
test_keys_bad_file_keeps_the_rest :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	k := fresh(`[
  {"key": "cmd+shift+k", "command": "palette.open"},
  {"key": "cmd+k", "command": "palette.opne"},
  {"key": "cmd+hyper", "command": "palette.open"},
  {"key": "k", "command": "palette.open"},
  {"key": "cmd+c", "command": "palette.open"},
  {"key": "cmd+g", "command": "palette.open", "when": "editorFocus"},
  "cmd+g",
  {"key": "cmd+g"},
  {"key": "cmd+u", "command": "sidebar.toggle"}
]`)
	defer {keys_destroy(k); free(k)}
	kinds := [?]Keys_Problem_Kind{.Unknown_Command, .Bad_Key, .Needs_Modifier, .Reserved, .Bad_When, .Not_Entry, .Not_Entry}
	lines := [?]int{3, 4, 5, 6, 7, 8, 9}
	testing.expect_value(t, len(k.problems), len(kinds))
	for p, i in k.problems {
		if i >= len(kinds) do break
		testing.expect_value(t, p.kind, kinds[i])
		testing.expect_value(t, p.line, lines[i])
		for l in Locale do testing.expect(t, len(keys_problem_text(p, l)) > 0)
	}
	testing.expect_value(t, keys_problem_text(k.problems[0], .EN), "keybindings.json line 3: there's no command “palette.opne”.")
	testing.expect(t, k.file_ok)
	// The good entries still apply, and every default is still there.
	testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD | MOD_SHIFT), {}), Key_Cmd.Palette_Open)
	testing.expect_value(t, keys_resolve(k, text_ev('u', MOD_CMD), {}), Key_Cmd.Sidebar_Toggle)
	testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD), {}), Key_Cmd.Palette_Open)
	testing.expect_value(t, keys_resolve(k, key_ev(.C, MOD_CMD), {}), Key_Cmd.None)
}

@(test)
test_keys_unreadable_file_keeps_defaults :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cases := [?]struct {
		text: string,
		kind: Keys_Problem_Kind,
		line: int,
	}{
		{"[\n  {\"key\": \"cmd+k\", \"command\": \"chat.find\"},\n  {\"key\": \"cmd+e\", \"command\": }\n]", .Not_Json, 3},
		{"[\n  {\"key\": \"cmd+k\", \"command\": \"chat.find\",\n", .Not_Json, 2},
		{"{\"key\": \"cmd+k\"}", .Not_List, 1},
		{"\n\n@@", .Not_Json, 3},
	}
	for c in cases {
		k := fresh(c.text)
		testing.expect_value(t, len(k.problems), 1)
		if len(k.problems) == 1 {
			testing.expect_value(t, k.problems[0].kind, c.kind)
			testing.expect_value(t, k.problems[0].line, c.line)
		}
		testing.expect(t, !k.file_ok)
		testing.expect(t, !keys_rebind(k, .Palette_Open, Chord{MOD_CMD, 'e'})) // never overwrite what it couldn't read
		testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD), {}), Key_Cmd.Palette_Open)
		keys_destroy(k)
		free(k)
	}
	// Empty, blank and comment-only files are fine.
	for text in ([]string{"", "  \n", "// nothing yet\n", "[]", "[\n]\n", KEYS_FILE_HEADER + "[\n]\n"}) {
		k := fresh(text)
		testing.expect_value(t, len(k.problems), 0)
		testing.expect(t, k.file_ok)
		keys_destroy(k)
		free(k)
	}
}

@(test)
test_keys_rebind_and_reset_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	k := fresh(`[{"key": "cmd+shift+y", "command": "theme.toggle"}]`)
	defer {keys_destroy(k); free(k)}
	// Palette to ⌘J: ⌘K leaves it, ⌘J leaves New terminal.
	e := keys_rebind_entries(k, .Palette_Open, Chord{MOD_CMD, 'j'})
	text := keys_encode(e[:])
	keys_load_text(k, text)
	testing.expect_value(t, len(k.problems), 0)
	testing.expect_value(t, keys_resolve(k, key_ev(.J, MOD_CMD), {}), Key_Cmd.Palette_Open)
	testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD), {}), Key_Cmd.None)
	testing.expect_value(t, keys_resolve(k, text_ev('y', MOD_CMD | MOD_SHIFT), {}), Key_Cmd.Theme_Toggle) // kept
	ch: [2]Chord
	testing.expect_value(t, keys_for(k, .Terminal_New, ch[:]), 0)
	// Rebinding twice leaves one entry for it, not a pile.
	e = keys_rebind_entries(k, .Palette_Open, Chord{MOD_CMD | MOD_ALT, 'k'})
	keys_load_text(k, keys_encode(e[:]))
	testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD | MOD_ALT), {}), Key_Cmd.Palette_Open)
	testing.expect_value(t, keys_resolve(k, key_ev(.J, MOD_CMD), {}), Key_Cmd.None)
	n := 0
	for en in k.entries do if en.command == "palette.open" do n += 1
	testing.expect_value(t, n, 1)
	// Reset puts the palette back on ⌘K (New terminal stays off ⌘J: that was its own change).
	e = keys_reset_entries(k, .Palette_Open)
	keys_load_text(k, keys_encode(e[:]))
	testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD), {}), Key_Cmd.Palette_Open)
	testing.expect(t, !keys_changed(k, .Palette_Open))
	testing.expect(t, keys_changed(k, .Terminal_New))
	// Quotes and a condition survive the trip.
	odd := [?]Key_Entry{{key = "cmd+e", command = "chat.find", when_ = "chatFocus"}, {key = "cmd+\\", command = ""}}
	keys_load_text(k, keys_encode(odd[:]))
	testing.expect_value(t, len(k.problems), 0)
	testing.expect_value(t, keys_resolve(k, text_ev('e', MOD_CMD), {.Chat}), Key_Cmd.Chat_Find)
	testing.expect_value(t, keys_resolve(k, key_ev(.Backslash, MOD_CMD), {}), Key_Cmd.None)
}

@(test)
test_keys_menu_follows_the_command :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	k := new(Keys_State)
	defer {keys_destroy(k); free(k)}
	keys_load_text(k, `[
		{"key": "cmd+t", "command": "-session.new"},
		{"key": "cmd+e", "command": "session.new"},
		{"command": "-tab.close"}
	]`)
	keys_menu_sync(k)
	// File › New Tab (made as ⌘T) now sends ⌘E; Close Tab has no key, so it sends the command.
	evs := [?]Event{key_ev(.T, MOD_CMD | MOD_MENU), key_ev(.W, MOD_CMD | MOD_MENU), key_ev(.K, MOD_CMD | MOD_MENU), key_ev(.K, MOD_CMD)}
	keys_frame_begin(evs[:], k)
	testing.expect_value(t, keys_resolve(k, evs[0], {}), Key_Cmd.Session_New)
	testing.expect_value(t, evs[1].key, KEY_CODE_COMMAND)
	testing.expect_value(t, keys_resolve(k, evs[1], {}), Key_Cmd.Tab_Close)
	testing.expect_value(t, keys_resolve(k, evs[1], {}, .Early), Key_Cmd.None)
	testing.expect_value(t, evs[2], key_ev(.K, MOD_CMD)) // unchanged: same as typing it
	testing.expect_value(t, evs[3], key_ev(.K, MOD_CMD))
}

@(test)
test_keys_file_reloads_when_it_changes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := fmt.aprintf("%s/diri-keys-%d", TEST_TMP, time.tick_now()._nsec)
	defer delete(dir)
	testing.expect(t, os.make_directory(dir) == nil)
	defer os.remove_all(dir)
	k := new(Keys_State)
	defer {keys_destroy(k); free(k)}
	k.path = fmt.aprintf("%s/keybindings.json", dir)
	defer delete(k.path)
	k.loaded = true
	keys_tick(k, .EN, true) // no file: defaults, no notice
	testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD), {}), Key_Cmd.Palette_Open)
	testing.expect_value(t, k.notice, "")
	_ = os.write_entire_file(k.path, `[{"key": "cmd+k", "command": "chat.find"}, {"key": "cmd+q", "command": "nope"}]`)
	k.checked = {} // the half-second has passed
	keys_tick(k, .EN)
	testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD), {}), Key_Cmd.Chat_Find)
	testing.expect_value(t, k.notice, "keybindings.json line 1: there's no command “nope”.")
	testing.expect(t, k.notice_t > 0)
	// Not changed: nothing reloads (the notice stays where it was).
	k.notice_t = 1
	k.checked = {}
	keys_tick(k, .EN)
	testing.expect_value(t, k.notice_t, f32(1))
	// Fixed: reloads, notice gone.
	time.sleep(10 * time.Millisecond)
	_ = os.write_entire_file(k.path, `[{"key": "cmd+k", "command": "chat.find"}]`)
	k.checked = {}
	keys_tick(k, .EN)
	testing.expect_value(t, k.notice, "")
	// Settings writes the file and reloads it at once.
	testing.expect(t, keys_rebind(k, .Palette_Open, Chord{MOD_CMD, 'u'}))
	testing.expect_value(t, keys_resolve(k, text_ev('u', MOD_CMD), {}), Key_Cmd.Palette_Open)
	data, _ := os.read_entire_file(k.path, context.temp_allocator)
	testing.expect(t, strings.contains(string(data), `{"key": "cmd+u", "command": "palette.open"}`))
	testing.expect(t, keys_reset_all(k))
	testing.expect_value(t, keys_resolve(k, key_ev(.K, MOD_CMD), {}), Key_Cmd.Palette_Open)
	testing.expect_value(t, len(k.entries), 0)
}

@(test)
test_keys_history_toggle_and_capture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	k := fresh()
	defer {keys_destroy(k); free(k)}
	// history_palette.odin's toggle: ⌘Y, ⌘⇧Y, not ⌘⌥Y.
	testing.expect_value(t, keys_resolve(k, text_ev('y', MOD_CMD), {}), Key_Cmd.History_Open)
	testing.expect_value(t, keys_resolve(k, text_ev('Y', MOD_CMD | MOD_SHIFT), {}), Key_Cmd.History_Open)
	testing.expect_value(t, keys_resolve(k, text_ev('y', MOD_CMD | MOD_ALT), {}), Key_Cmd.None)
	testing.expect_value(t, keys_resolve(k, text_ev('y', 0), {}), Key_Cmd.None)
	// Keys that went to the terminal before still do: no command on them.
	for ev in ([]Event{key_ev(.C, MOD_CTRL), key_ev(.W, MOD_CTRL), key_ev(.Up, MOD_CTRL), text_ev('e', MOD_CMD), key_ev(.Left, MOD_CMD), key_ev(.Enter, MOD_CMD)}) {
		testing.expect_value(t, keys_resolve(k, ev, {.Terminal}), Key_Cmd.None)
	}
}

// Settings › Keyboard, headless:
// odin test ... -define:KEYS_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_keys_settings_png
KEYS_PNG_OUT :: #config(KEYS_PNG_OUT, "")

@(test)
test_keys_settings_png :: proc(t: ^testing.T) {
	when KEYS_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(KEYS_PNG_OUT)
	W, H :: f32(744), f32(656)
	saved, saved_ui := g_keys, g_keys_ui
	defer {keys_destroy(&g_keys); g_keys, g_keys_ui = saved, saved_ui}
	app := new(App_State)
	defer free(app)
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	Shot :: struct {
		name:   string,
		file:   string,
		rec:    Key_Cmd,
		hover:  Key_Cmd,
		dark:   bool,
		scroll: f32,
	}
	changed := `[
  {"key": "cmd+shift+k", "command": "palette.open"},
  {"key": "cmd+k", "command": "-palette.open"},
  {"key": "cmd+e", "command": "chat.find"},
  {"key": "cmd+f", "command": "-chat.find"}
]`
	broken := `[
  {"key": "cmd+k", "command": "chat.find"},
  {"key": "cmd+g", "command": "palette.opne"},
  {"key": "g", "command": "terminal.new"}
]`
	shots := [?]Shot{
		{"keyboard-defaults", "", .None, .None, false, 0},
		{"keyboard-changed-hover-reset", changed, .None, .Palette_Open, false, 0},
		{"keyboard-recording", changed, .Terminal_New, .None, false, 0},
		{"keyboard-problems", broken, .None, .None, false, 0},
		{"keyboard-dark-scrolled", changed, .None, .None, true, 420},
	}
	for s in shots {
		g_keys = {}
		keys_load_text(&g_keys, s.file)
		g_keys_ui = {}
		g_keys_ui.recording = s.rec
		app.settings_tab = .Keyboard
		app.settings_scroll = {}
		app.settings_scroll.offset = s.scroll
		th := theme_build(.Neutral, s.dark, false)
		pane := Rect{0, 0, W, H}
		mx, my := f32(-1), f32(-1)
		for pass in 0 ..< 2 { // the first lays out the rows (and the scroll height), the second hovers
			dl := Draw_List{quads = quads, cap = qcap, count = 0}
			draw_rect(&dl, pane, th.surfaces[1], 0)
			draw_text_ellipsized(&dl, ktr(.EN, .Title), 28, Rect{28, 18, 300, 24}, 300, 17, th.text, .Medium)
			_ = keys_settings_draw(&dl, app, pane, &th, mx, my, true, 0)
			if s.hover != .None {
				r := g_keys_ui.rows[s.hover]
				mx, my = r.x + r.w - 60, r.y + r.h * 0.5
			}
			if pass == 1 || s.hover == .None {
				bg := th.surfaces[1]
				bg[3] = 1
				path := fmt.tprintf("%s/%s.png", KEYS_PNG_OUT, s.name)
				testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), "render %s", path)
				break
			}
		}
		keys_destroy(&g_keys)
	}
	// The notice at the top of the window after a load with a problem.
	{
		g_keys = {}
		keys_load_text(&g_keys, broken)
		g_keys.notice = keys_problem_text(g_keys.problems[1], .EN)
		g_keys.notice_t = KEYS_NOTICE_SECS
		th := theme_build(.Neutral, false, false)
		NW, NH :: f32(900), f32(120)
		dl := Draw_List{quads = quads, cap = qcap, count = 0}
		draw_rect(&dl, Rect{0, 0, NW, NH}, th.surfaces[0], 0)
		_ = keys_notice_draw(&dl, &th, Rect{0, 0, NW, NH}, 40, 0)
		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/notice.png", KEYS_PNG_OUT)
		testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, NW, NH, &bg[0]), "render %s", path)
	}
}
