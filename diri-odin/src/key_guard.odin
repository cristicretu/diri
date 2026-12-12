package diri

// Keys meant for another window must not close sessions here.
//
// When a window becomes key (after launch, or when the person switches back to it), a keystroke
// they were typing into the previous window can still arrive here a few milliseconds later. A lost
// Gemini chat was closed that way: ⌘W reached Diri ~100 ms after its reopened window appeared.
// For KEY_GUARD_MS after the window becomes key, destructive keys (⌘W, ⌘⌫, Delete, Backspace)
// are dropped. Everything else passes. Cost: one bool read per frame.

import "core:time"

KEY_GUARD_MS :: 300

Key_Guard :: struct {
	was_key:  bool,
	key_since: time.Tick,
	dropped:  int,
}

g_key_guard: Key_Guard

key_guard_destructive :: proc(ev: ^Event) -> bool {
	if ev.kind != .Key_Down do return false
	if ev.key == .Backspace || ev.key == .Delete do return true
	return ((ev.mods & MOD_CMD) != 0 && ev.key == .W) || keys_resolve(&g_keys, ev^, {}) == .Tab_Close // ⌘W, or the key close has now
}

// Turns destructive key events that arrive too soon after the window became key into no-ops.
key_guard_step :: proc(g: ^Key_Guard, is_key: bool, now: time.Tick, events: []Event) -> (dropped: int) {
	if is_key && !g.was_key do g.key_since = now
	g.was_key = is_key
	if !is_key || time.duration_milliseconds(time.tick_diff(g.key_since, now)) >= KEY_GUARD_MS do return 0
	for &ev in events {
		if key_guard_destructive(&ev) {
			ev.kind = .None
			dropped += 1
		}
	}
	g.dropped += dropped
	return dropped
}

// app_frame, before any event is handled.
key_guard_filter :: proc(events: []Event) {
	when ODIN_TEST {
		return
	} else {
		_ = key_guard_step(&g_key_guard, diri_os_window_is_key(), time.tick_now(), events)
	}
}
