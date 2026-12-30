package diri

import "core:strings"
import "core:testing"
import "core:unicode/utf8"

// ── Keys on Windows and Linux ────────────────────────────────────────────────
// Everything in the app is written against ⌘. Off macOS Ctrl takes its place, except where Ctrl
// already means something:
//   in a terminal    Ctrl+C, Ctrl+R, Ctrl+W… go to the program. Ctrl+T, Ctrl+N, Ctrl+K and Ctrl+P
//                    stay the app's, as in VS Code's terminal (PLATFORM_KEYS_APP); Ctrl+Alt+T,
//                    Ctrl+Alt+N, Ctrl+Alt+K and Ctrl+Alt+P send the plain Ctrl key to the program
//                    instead. The app's other shortcuts take Shift too (Ctrl+Shift+D), as every
//                    terminal there has it, so the ones already written with ⇧ take Alt as well
//                    (Ctrl+Alt+Shift+T). Ctrl+Alt with an arrow, PgUp, PgDn, a digit, - or =
//                    is ⌘⌥; Ctrl+Alt with another letter is the program's.
//   in text          Ctrl+arrows and Ctrl+Backspace move and delete by word: what ⌥ does on macOS.
// A text field in the page (renaming a session, the find bar) has the keyboard even over a
// terminal. AltGr types characters, and on Windows so does Left Ctrl+Left Alt wherever the layout
// puts a character there (Polish ń, German {): those keys come as text, never as Ctrl+Alt
// (plat_win32.c, key_down). Only keys that type nothing with Ctrl+Alt reach this map.

platform_keys_filter :: proc(events: []Event) {
	when ODIN_OS != .Darwin do platform_keys_map(events, platform_keys_in_terminal())
}

// A terminal has the keyboard: one is showing and nothing is open over it or typing into a field.
platform_keys_in_terminal :: proc() -> bool {
	a := g_app.active_agent
	if g_app.onboarding.active || g_app.beh.overlay_count > 0 || rename_active() || chat_find_focused(&g_app) do return false
	return a >= 0 && a < g_app.agent_count && row_kind(&g_app.agents[a]) == .Terminal
}

// ⌘T new session, ⌘N new session, ⌘K palette, ⌘P open folder: plain Ctrl reaches them in a terminal.
PLATFORM_KEYS_APP :: [?]Key_Code{.T, .N, .K, .P}

platform_keys_app_key :: proc(key: Key_Code) -> bool {
	for k in PLATFORM_KEYS_APP do if k == key do return true
	return false
}

platform_keys_map :: proc(events: []Event, in_terminal: bool) {
	CMD :: proc(m: u32) -> u32 {return m &~ MOD_CTRL | MOD_CMD}
	for &ev in events {
		if ev.mods & MOD_CTRL == 0 do continue
		#partial switch ev.kind {
		case .Key_Down:
			if ev.key == .Tab do continue
			alt, shift := ev.mods & MOD_ALT != 0, ev.mods & MOD_SHIFT != 0
			// Ctrl+Shift+, / Ctrl+Shift+. (effort) and Ctrl+Shift+Up/Down (turn jump, in chat) keep MOD_CTRL on all platforms.
			if shift && !alt && (ev.key == .Comma || ev.key == .Period || (!in_terminal && (ev.key == .Up || ev.key == .Down))) do continue
			if alt && ev.key == .Unknown && ev.text_len == 0 do continue // AltGr where it comes as a key without an ASCII key name
			if in_terminal {
				#partial switch ev.key {
				case .Num_0, .Num_1 ..= .Num_9, .Comma, .Equal, .Minus: // no program listens for these
					ev.mods = CMD(ev.mods)
				case .Up, .Down, .Left, .Right:
					if alt {
						ev.mods = CMD(ev.mods) // ⌘⌥ arrows move between panes
					} else if shift && (ev.key == .Up || ev.key == .Down) {
						ev.mods = CMD(ev.mods) &~ MOD_SHIFT // the session before and after
					}
				case .Page_Up, .Page_Down:
					if alt do ev.mods = CMD(ev.mods) // the space before and after (spaces.odin)
				case .Home, .End, .Backspace, .Delete, .Enter, .Escape, .Space:
				case:
					if alt {
						if shift {
							ev.mods = CMD(ev.mods) &~ MOD_ALT // Ctrl+Alt+Shift+T is ⌘⇧T
						} else if platform_keys_app_key(ev.key) {
							ev.mods &~= MOD_ALT // Ctrl+Alt+T: the program's Ctrl+T
						}
					} else if shift {
						ev.mods = CMD(ev.mods) &~ MOD_SHIFT
					} else if platform_keys_app_key(ev.key) {
						ev.mods = CMD(ev.mods)
					}
				}
				continue
			}
			#partial switch ev.key {
			case .Left, .Right, .Backspace, .Delete:
				ev.mods = alt ? CMD(ev.mods) : ev.mods &~ MOD_CTRL | MOD_ALT
			case:
				ev.mods = CMD(ev.mods)
			}
		case .Text, .IME_Marked:
		case:
			if ev.kind == .Key_Up && (ev.phase & KEY_PHASE_MOD_RELEASE) != 0 do continue
			ev.mods = CMD(ev.mods) // Ctrl-click opens links; a shortcut's release
		}
	}
}

// A shortcut written for macOS, as this system writes it: "⌘⇧K" is "Ctrl+Shift+K". Temp allocated
// when it changes. While a terminal has the keyboard it names the keys that work there, found by
// running platform_keys_map itself; a shortcut no key reaches from there (⌘PgUp, ⌘↩) is left out.
key_label :: proc(s: string) -> string {
	if chrome_mac() || len(s) == 0 do return s
	return key_label_other(s, platform_keys_in_terminal())
}

key_label_other :: proc(s: string, in_terminal: bool) -> string {
	letter :: proc(c: u8) -> bool {return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z'}
	b := strings.builder_make(context.temp_allocator)
	mods := u32(0) // MOD_CMD, MOD_ALT, MOD_SHIFT as written
	i := 0
	for i < len(s) {
		r, n := utf8.decode_rune_in_string(s[i:])
		switch r {
		case '⌘':
			mods |= MOD_CMD
			i += n
			continue
		case '⌃':
			mods |= MOD_CTRL
			i += n
			continue
		case '⌥':
			mods |= MOD_ALT
			i += n
			continue
		case '⇧':
			mods |= MOD_SHIFT
			i += n
			continue
		}
		key := s[i:i + n]
		if mods != 0 && n == 1 && letter(s[i]) { // a key's name: PgUp, Esc, Space
			j := i + 1
			for j < len(s) && letter(s[j]) do j += 1
			if j - i > 1 do key = s[i:j]
		}
		i += len(key)
		if mods == 0 {
			strings.write_string(&b, key)
			continue
		}
		key_label_chord(&b, key, mods, in_terminal)
		mods = 0
	}
	return strings.to_string(b)
}

// One chord: `key` as keys_chord_symbols writes it, `mods` the ⌘ ⌥ ⇧ before it.
@(private = "file")
key_label_chord :: proc(b: ^strings.Builder, key: string, mods: u32, in_terminal: bool) {
	name := key
	switch key {
	case "↩", "↵", "⏎": name = "Enter"
	case "⌫": name = "Backspace"
	}
	have := mods &~ MOD_CMD | (mods & MOD_CMD != 0 ? MOD_CTRL : 0) // the keys to hold
	if in_terminal && mods & MOD_CMD != 0 {
		code := key_label_code(key)
		have = 0
		for extra in ([4]u32{0, MOD_SHIFT, MOD_ALT, MOD_ALT | MOD_SHIFT}) {
			try := mods &~ MOD_CMD | MOD_CTRL | extra
			ev := [1]Event{{kind = .Key_Down, key = code, mods = try}}
			if code == .Unknown && len(key) == 1 && key[0] >= 0x21 && key[0] <= 0x7E {
				ev[0].text[0] = key[0]
				ev[0].text_len = 1
			}
			platform_keys_map(ev[:], true)
			if ev[0].mods == mods {have = try; break}
		}
		if have == 0 do return // nothing typed in a terminal reaches it
	}
	if have & MOD_CTRL != 0 do strings.write_string(b, "Ctrl+")
	if have & MOD_ALT != 0 do strings.write_string(b, "Alt+")
	if have & MOD_SHIFT != 0 do strings.write_string(b, "Shift+")
	strings.write_string(b, name)
}

// The key code platform_keys_map sees for a key as keys_chord_symbols writes it (.Unknown for a
// letter with no code of its own, as the platform sends it).
@(private = "file")
key_label_code :: proc(key: string) -> Key_Code {
	switch key {
	case "↑": return .Up
	case "↓": return .Down
	case "←": return .Left
	case "→": return .Right
	case "↩", "↵", "⏎": return .Enter
	case "⌫": return .Backspace
	case "Esc": return .Escape
	case "Tab": return .Tab
	case "Del": return .Delete
	case "Home": return .Home
	case "End": return .End
	case "PgUp": return .Page_Up
	case "PgDn": return .Page_Down
	case "Space": return .Space
	}
	if len(key) != 1 do return .Unknown
	c := key[0]
	if c >= 'A' && c <= 'Z' do c += 32
	return key_char_code(c)
}

@(test)
test_platform_keys_map :: proc(t: ^testing.T) {
	K :: struct {
		key:  Key_Code,
		mods: u32,
	}
	one :: proc(key: Key_Code, mods: u32, term: bool) -> K {
		ev := [1]Event{{kind = .Key_Down, key = key, mods = mods}}
		platform_keys_map(ev[:], term)
		return {ev[0].key, ev[0].mods}
	}
	// In the app: Ctrl is ⌘, and the word keys are ⌥'s.
	testing.expect_value(t, one(.K, MOD_CTRL, false), K{.K, MOD_CMD})
	testing.expect_value(t, one(.L, MOD_CTRL | MOD_SHIFT, false), K{.L, MOD_CMD | MOD_SHIFT})
	testing.expect_value(t, one(.Left, MOD_CTRL | MOD_SHIFT, false), K{.Left, MOD_ALT | MOD_SHIFT})
	testing.expect_value(t, one(.Backspace, MOD_CTRL, false), K{.Backspace, MOD_ALT})
	testing.expect_value(t, one(.Home, MOD_CTRL, false), K{.Home, MOD_CMD})
	testing.expect_value(t, one(.Up, MOD_CTRL, false), K{.Up, MOD_CMD})
	testing.expect_value(t, one(.R, MOD_CTRL, false), K{.R, MOD_CMD})
	// Ctrl+Alt is ⌘⌥: panes and the canvas.
	testing.expect_value(t, one(.Left, MOD_CTRL | MOD_ALT, false), K{.Left, MOD_CMD | MOD_ALT})
	testing.expect_value(t, one(.Up, MOD_CTRL | MOD_ALT, false), K{.Up, MOD_CMD | MOD_ALT})
	testing.expect_value(t, one(.Minus, MOD_CTRL | MOD_ALT, false), K{.Minus, MOD_CMD | MOD_ALT})
	testing.expect_value(t, one(.T, MOD_CTRL | MOD_ALT, false), K{.T, MOD_CMD | MOD_ALT})
	// In a terminal: the program's Ctrl keys reach it, Ctrl+Shift is the app's.
	testing.expect_value(t, one(.C, MOD_CTRL, true), K{.C, MOD_CTRL})
	testing.expect_value(t, one(.W, MOD_CTRL, true), K{.W, MOD_CTRL})
	testing.expect_value(t, one(.R, MOD_CTRL, true), K{.R, MOD_CTRL})
	testing.expect_value(t, one(.F, MOD_CTRL, true), K{.F, MOD_CTRL})
	testing.expect_value(t, one(.Unknown, MOD_CTRL, true), K{.Unknown, MOD_CTRL}) // Ctrl+O, a letter with no code of its own
	testing.expect_value(t, one(.C, MOD_CTRL | MOD_SHIFT, true), K{.C, MOD_CMD})
	testing.expect_value(t, one(.Num_2, MOD_CTRL, true), K{.Num_2, MOD_CMD})
	testing.expect_value(t, one(.Left, MOD_CTRL, true), K{.Left, MOD_CTRL})
	testing.expect_value(t, one(.Up, MOD_CTRL, true), K{.Up, MOD_CTRL})
	testing.expect_value(t, one(.Up, MOD_CTRL | MOD_SHIFT, true), K{.Up, MOD_CMD})
	testing.expect_value(t, one(.R, MOD_CTRL | MOD_SHIFT, true), K{.R, MOD_CMD})
	testing.expect_value(t, one(.T, MOD_CTRL | MOD_SHIFT, true), K{.T, MOD_CMD})
	// ...except the few the app always keeps.
	testing.expect_value(t, one(.T, MOD_CTRL, true), K{.T, MOD_CMD})
	testing.expect_value(t, one(.N, MOD_CTRL, true), K{.N, MOD_CMD})
	testing.expect_value(t, one(.K, MOD_CTRL, true), K{.K, MOD_CMD})
	testing.expect_value(t, one(.P, MOD_CTRL, true), K{.P, MOD_CMD})
	for k in PLATFORM_KEYS_APP do testing.expect_value(t, one(k, MOD_CTRL, true), K{k, MOD_CMD})
	// The shortcuts written with ⇧ take Alt too; Ctrl+Alt with a letter stays the program's.
	testing.expect_value(t, one(.T, MOD_CTRL | MOD_ALT | MOD_SHIFT, true), K{.T, MOD_CMD | MOD_SHIFT})
	testing.expect_value(t, one(.D, MOD_CTRL | MOD_ALT | MOD_SHIFT, true), K{.D, MOD_CMD | MOD_SHIFT})
	testing.expect_value(t, one(.D, MOD_CTRL | MOD_ALT, true), K{.D, MOD_CTRL | MOD_ALT})
	// ...and Ctrl+Alt with one the app keeps is that plain Ctrl key, for the program.
	for k in PLATFORM_KEYS_APP do testing.expect_value(t, one(k, MOD_CTRL | MOD_ALT, true), K{k, MOD_CTRL})
	// Outside a terminal it is ⌘⌥.
	testing.expect_value(t, one(.N, MOD_CTRL | MOD_ALT, false), K{.N, MOD_CMD | MOD_ALT})
	// Ctrl+Alt with an arrow, a digit, - or = is ⌘⌥ there too.
	testing.expect_value(t, one(.Left, MOD_CTRL | MOD_ALT, true), K{.Left, MOD_CMD | MOD_ALT})
	testing.expect_value(t, one(.Down, MOD_CTRL | MOD_ALT, true), K{.Down, MOD_CMD | MOD_ALT})
	testing.expect_value(t, one(.Minus, MOD_CTRL | MOD_ALT, true), K{.Minus, MOD_CMD | MOD_ALT})
	testing.expect_value(t, one(.Num_0, MOD_CTRL | MOD_ALT, true), K{.Num_0, MOD_CMD | MOD_ALT})
	// So are PgUp and PgDn; with Ctrl alone they are the program's.
	testing.expect_value(t, one(.Page_Down, MOD_CTRL | MOD_ALT, true), K{.Page_Down, MOD_CMD | MOD_ALT})
	testing.expect_value(t, one(.Page_Down, MOD_CTRL | MOD_ALT, false), K{.Page_Down, MOD_CMD | MOD_ALT})
	testing.expect_value(t, one(.Page_Down, MOD_CTRL, true), K{.Page_Down, MOD_CTRL})
	// The release of a held Ctrl+T is ⌘T's, for the launch ring.
	up := [1]Event{{kind = .Key_Up, key = .T, mods = MOD_CTRL}}
	platform_keys_map(up[:], true)
	testing.expect_value(t, up[0].mods, MOD_CMD)
	// AltGr types characters; where it arrives as Ctrl+Alt it has no key or ASCII key name.
	testing.expect_value(t, one(.Unknown, MOD_CTRL | MOD_ALT, false), K{.Unknown, MOD_CTRL | MOD_ALT})
	testing.expect_value(t, one(.Unknown, MOD_CTRL | MOD_ALT, true), K{.Unknown, MOD_CTRL | MOD_ALT})
	// Letters without a Key_Code (O, Y, E...) arrive with ev.text[0] set: Ctrl+Alt and Ctrl+Alt+Shift still map.
	o_out := [1]Event{{kind = .Key_Down, key = .Unknown, mods = MOD_CTRL | MOD_ALT, text = {0 = 'o'}, text_len = 1}}
	platform_keys_map(o_out[:], false)
	testing.expect_value(t, o_out[0].mods, MOD_CMD | MOD_ALT)
	o_term := [1]Event{{kind = .Key_Down, key = .Unknown, mods = MOD_CTRL | MOD_ALT | MOD_SHIFT, text = {0 = 'o'}, text_len = 1}}
	platform_keys_map(o_term[:], true)
	testing.expect_value(t, o_term[0].mods, MOD_CMD | MOD_SHIFT)
}

@(test)
test_key_label_other :: proc(t: ^testing.T) {
	testing.expect_value(t, key_label_other("⌘B", false), "Ctrl+B")
	testing.expect_value(t, key_label_other("⌘⇧↵", false), "Ctrl+Shift+Enter")
	testing.expect_value(t, key_label_other("⌘T / ⌘N", false), "Ctrl+T / Ctrl+N")
	testing.expect_value(t, key_label_other("⌘1–9 · ⌘[ ]", false), "Ctrl+1–9 · Ctrl+[ ]")
	testing.expect_value(t, key_label_other("⌘↑ ⌘↓ · ⌘1–9", false), "Ctrl+↑ Ctrl+↓ · Ctrl+1–9")
	testing.expect_value(t, key_label_other("Esc", false), "Esc")
	testing.expect_value(t, key_label_other("⌘⇧T", false), "Ctrl+Shift+T")
	testing.expect_value(t, key_label_other("⌘⌥←", false), "Ctrl+Alt+←")
	testing.expect_value(t, key_label_other("⌘⌥-", false), "Ctrl+Alt+-")
	testing.expect_value(t, key_label_other("Old conversations stay searchable with ⌘K.", false), "Old conversations stay searchable with Ctrl+K.")
	testing.expect_value(t, key_label_other("⌘PgUp", false), "Ctrl+PgUp")
	testing.expect_value(t, key_label_other("⌘⇧↑", false), "Ctrl+Shift+↑")
	// In a terminal: the keys that platform_keys_map turns into the shortcut.
	testing.expect_value(t, key_label_other("⌘B", true), "Ctrl+Shift+B")
	testing.expect_value(t, key_label_other("⌘R", true), "Ctrl+Shift+R")
	testing.expect_value(t, key_label_other("⌘O", true), "Ctrl+Shift+O") // a letter with no code of its own
	testing.expect_value(t, key_label_other("⌘⇧O", true), "Ctrl+Alt+Shift+O")
	testing.expect_value(t, key_label_other("⌘⌥O", false), "Ctrl+Alt+O")
	testing.expect_value(t, key_label_other("⌘,", true), "Ctrl+,")
	testing.expect_value(t, key_label_other("⌘1–9 · ⌘[ ]", true), "Ctrl+1–9 · Ctrl+Shift+[ ]")
	testing.expect_value(t, key_label_other("⌘T / ⌘N", true), "Ctrl+T / Ctrl+N")
	testing.expect_value(t, key_label_other("⌘K", true), "Ctrl+K")
	testing.expect_value(t, key_label_other("⌘P", true), "Ctrl+P")
	testing.expect_value(t, key_label_other("⌘⇧T", true), "Ctrl+Alt+Shift+T")
	testing.expect_value(t, key_label_other("⌘⇧[", true), "Ctrl+Alt+Shift+[")
	testing.expect_value(t, key_label_other("⌘⌥←", true), "Ctrl+Alt+←")
	testing.expect_value(t, key_label_other("⌘⌥-", true), "Ctrl+Alt+-")
	testing.expect_value(t, key_label_other("⌘↑", true), "Ctrl+Shift+↑")
	testing.expect_value(t, key_label_other("Old conversations stay searchable with ⌘K.", true), "Old conversations stay searchable with Ctrl+K.")
	// No key reaches these from a terminal: the program has them. They are left out.
	testing.expect_value(t, key_label_other("⌘PgUp", true), "")
	testing.expect_value(t, key_label_other("⌘←", true), "")
	testing.expect_value(t, key_label_other("⌘→", true), "")
	testing.expect_value(t, key_label_other("⌘↵", true), "")
	testing.expect_value(t, key_label_other("⌘⇧↵", true), "")
	testing.expect_value(t, key_label_other("⌘⌫", true), "")
	testing.expect_value(t, key_label_other("⌘⇧↑", true), "")
	testing.expect_value(t, key_label_other("⌘⌥T", true), "")
	testing.expect_value(t, key_label_other("⌘⌥D", true), "")
	// The keys the app keeps are written as anywhere else.
	for sym in ([?]string{"⌘T", "⌘N", "⌘K", "⌘P"}) {
		testing.expect_value(t, key_label_other(sym, true), key_label_other(sym, false))
		testing.expect(t, platform_keys_app_key(key_label_code(sym[len("⌘"):])), "kept by the app")
	}
}
