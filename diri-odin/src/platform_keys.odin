package diri

import "core:strings"
import "core:testing"

// ── Keys on Windows and Linux ────────────────────────────────────────────────
// Everything in the app is written against ⌘. Off macOS Ctrl takes its place, except where Ctrl
// already means something:
//   in a terminal    Ctrl+C, Ctrl+W… go to the program. The app's own shortcuts take Shift too
//                    (Ctrl+Shift+T), as every terminal there has it.
//   in text          Ctrl+arrows and Ctrl+Backspace move and delete by word: what ⌥ does on macOS.

platform_keys_filter :: proc(events: []Event) {
	when ODIN_OS != .Darwin do platform_keys_map(events, platform_keys_in_terminal())
}

// A terminal has the keyboard: one is showing and nothing is open over it.
platform_keys_in_terminal :: proc() -> bool {
	a := g_app.active_agent
	return !g_app.onboarding.active && g_app.beh.overlay_count == 0 && a >= 0 && a < g_app.agent_count && g_app.agents[a].kind == .Terminal
}

platform_keys_map :: proc(events: []Event, in_terminal: bool) {
	for &ev in events {
		if ev.mods & MOD_CTRL == 0 do continue
		#partial switch ev.kind {
		case .Key_Down:
			if ev.mods & MOD_ALT != 0 || ev.key == .Tab do continue
			if in_terminal {
				#partial switch ev.key {
				case .Num_0, .Num_1 ..= .Num_9, .Comma, .Equal, .Minus: // no program listens for these
					ev.mods = ev.mods &~ MOD_CTRL | MOD_CMD
				case .Up, .Down: // the session before and after
					if ev.mods & MOD_SHIFT != 0 do ev.mods = ev.mods &~ (MOD_CTRL | MOD_SHIFT) | MOD_CMD
				case .Left, .Right, .Home, .End, .Page_Up, .Page_Down, .Backspace, .Delete, .Enter, .Escape, .Space:
				case:
					if ev.mods & MOD_SHIFT != 0 do ev.mods = ev.mods &~ (MOD_CTRL | MOD_SHIFT) | MOD_CMD
				}
				continue
			}
			#partial switch ev.key {
			case .Left, .Right, .Backspace, .Delete:
				ev.mods = ev.mods &~ MOD_CTRL | MOD_ALT
			case:
				ev.mods = ev.mods &~ MOD_CTRL | MOD_CMD
			}
		case .Text, .IME_Marked:
		case:
			ev.mods = ev.mods &~ MOD_CTRL | MOD_CMD // Ctrl-click opens links
		}
	}
}

// A shortcut written for macOS, as this system writes it: "⌘⇧K" is "Ctrl+Shift+K". Temp allocated
// when it changes. While a terminal has the keyboard it names the keys that work there.
key_label :: proc(s: string) -> string {
	if chrome_mac() || len(s) == 0 do return s
	return key_label_other(s, platform_keys_in_terminal())
}

key_label_other :: proc(s: string, in_terminal: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	ctrl, alt, shift := false, false, false
	flush :: proc(b: ^strings.Builder, ctrl, alt, shift: ^bool, in_terminal, plain: bool) {
		if ctrl^ do strings.write_string(b, "Ctrl+")
		if alt^ do strings.write_string(b, "Alt+")
		if shift^ || (ctrl^ && in_terminal && !plain) do strings.write_string(b, "Shift+")
		ctrl^, alt^, shift^ = false, false, false
	}
	for r in s {
		switch r {
		case '⌘', '⌃': ctrl = true
		case '⌥': alt = true
		case '⇧': shift = true
		case '⏎', '↩', '↵':
			flush(&b, &ctrl, &alt, &shift, in_terminal, true)
			strings.write_string(&b, "Enter")
		case '⌫':
			flush(&b, &ctrl, &alt, &shift, in_terminal, true)
			strings.write_string(&b, "Backspace")
		case:
			flush(&b, &ctrl, &alt, &shift, in_terminal, (r >= '0' && r <= '9') || r == ',' || r == '=' || r == '-')
			strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b)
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
	// In a terminal: the program's Ctrl keys reach it, Ctrl+Shift is the app's.
	testing.expect_value(t, one(.C, MOD_CTRL, true), K{.C, MOD_CTRL})
	testing.expect_value(t, one(.W, MOD_CTRL, true), K{.W, MOD_CTRL})
	testing.expect_value(t, one(.C, MOD_CTRL | MOD_SHIFT, true), K{.C, MOD_CMD})
	testing.expect_value(t, one(.Num_2, MOD_CTRL, true), K{.Num_2, MOD_CMD})
	testing.expect_value(t, one(.Left, MOD_CTRL, true), K{.Left, MOD_CTRL})
	testing.expect_value(t, one(.Up, MOD_CTRL, true), K{.Up, MOD_CTRL})
	testing.expect_value(t, one(.Up, MOD_CTRL | MOD_SHIFT, true), K{.Up, MOD_CMD})
	testing.expect_value(t, one(.R, MOD_CTRL | MOD_SHIFT, true), K{.R, MOD_CMD})
	// AltGr types characters; it arrives as Ctrl+Alt.
	testing.expect_value(t, one(.Unknown, MOD_CTRL | MOD_ALT, false), K{.Unknown, MOD_CTRL | MOD_ALT})
}

@(test)
test_key_label_other :: proc(t: ^testing.T) {
	testing.expect_value(t, key_label_other("⌘B", false), "Ctrl+B")
	testing.expect_value(t, key_label_other("⌘⇧↵", false), "Ctrl+Shift+Enter")
	testing.expect_value(t, key_label_other("⌘T / ⌘N", false), "Ctrl+T / Ctrl+N")
	testing.expect_value(t, key_label_other("⌘1–9 · ⌘[ ]", false), "Ctrl+1–9 · Ctrl+[ ]")
	testing.expect_value(t, key_label_other("⌘↑ ⌘↓ · ⌘1–9", false), "Ctrl+↑ Ctrl+↓ · Ctrl+1–9")
	testing.expect_value(t, key_label_other("Esc", false), "Esc")
	testing.expect_value(t, key_label_other("⌘B", true), "Ctrl+Shift+B")
	testing.expect_value(t, key_label_other("⌘,", true), "Ctrl+,")
	testing.expect_value(t, key_label_other("Old conversations stay searchable with ⌘K.", false), "Old conversations stay searchable with Ctrl+K.")
}
