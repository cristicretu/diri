package diri

// Claude's "do you trust this folder?" question, shown the first time it runs in a folder:
//
//     ❯ No, exit
//       Yes, I trust this folder
//     enter to confirm · esc to cancel
//
// It runs nothing before the answer. An agent opened with a message for it (diri_open_session) has
// nobody in front of it, so Diri answers yes, as Diri 1.0 does. Anyone else answers it themselves, and
// the row says it needs them.

import "core:strings"

TERM_TRUST_KEYS_MAX :: 8
TERM_TRUST_KEY_MS   :: 400 // keys pressed as the question appears are dropped: look again, then repeat

Term_Trust_Key :: enum u8 {
	None, // not on screen
	Up,
	Down,
	Enter, // "Yes" has the focus
}

term_claude_trust_key :: proc(lines: []string) -> Term_Trust_Key {
	yes, no := -1, -1
	yes_on, no_on := false, false
	seen := 0
	for i := len(lines) - 1; i >= 0 && seen < 12; i -= 1 {
		s := strings.trim_space(lines[i])
		if len(s) == 0 do continue
		seen += 1
		low := strings.to_lower(s, context.temp_allocator)
		if yes < 0 && strings.contains(low, "yes, i trust this folder") do yes, yes_on = i, strings.has_prefix(s, "❯")
		if no < 0 && strings.contains(low, "no, exit") do no, no_on = i, strings.has_prefix(s, "❯")
	}
	if yes < 0 || no < 0 do return .None
	if yes_on do return .Enter
	if no_on do return yes > no ? .Down : .Up
	return .None
}

// Presses the next key of the answer. True while the question is up and Diri is answering it.
fam_answer_trust :: proc(t: ^Dterm, now: i64) -> bool {
	f := &t.fam
	if !f.opened || !t.running || t.ts == nil || f.keyed || f.trust_keys >= TERM_TRUST_KEYS_MAX do return false
	if len(f.inbox) == 0 || f.inbox[0].pasted || fam_agent(t) != .Claude do return false
	key := term_claude_trust_key(term_extract_screen_lines(t.ts, term_active_screen(t.ts)))
	if key == .None do return false
	if now >= f.trust_ms {
		if f.trust_ms > 0 { // the first look only notes that it is there
			f.trust_keys += 1
			switch key {
			case .Up:    fam_type(t, "\x1b[A")
			case .Down:  fam_type(t, "\x1b[B")
			case .Enter: fam_type(t, "\r")
			case .None:
			}
		}
		f.trust_ms = now + TERM_TRUST_KEY_MS
	}
	f.due_ms = f.due_ms == 0 ? f.trust_ms : min(f.due_ms, f.trust_ms)
	t.ts.reducer.screen_blocker_active = false // not a question for a person
	t.ts.reducer.blocker_miss_scans = 0
	t.ts.status = .Idle
	return true
}
