package diri

// ── OSC payload accumulation ─────────────────────────────────────────────────
//
// OSC strings land in the fixed 2 KiB Term_Session.osc_buf. OSC 52 (clipboard write from CLIs such
// as Codex and Claude Code over SSH or `/copy`) carries base64 text that is routinely far larger,
// so a truncated payload used to decode to nothing and the copy silently failed. An OSC 52 that
// outgrows osc_buf spills into osc_big (heap, capped); every other OSC keeps the fixed buffer.

TERM_OSC52_MAX :: 8 * 1024 * 1024 // 8 MiB of base64, ~6 MiB of text

term_osc_reset :: proc(ts: ^Term_Session) {
	ts.osc_len = 0
	if cap(ts.osc_big) > 64 * 1024 {
		delete(ts.osc_big)
		ts.osc_big = nil
	} else {
		clear(&ts.osc_big)
	}
}

term_osc_push_byte :: proc(ts: ^Term_Session, b: u8) {
	if len(ts.osc_big) > 0 {
		if len(ts.osc_big) < TERM_OSC52_MAX do append(&ts.osc_big, b)
		return
	}
	if ts.osc_len < len(ts.osc_buf) - 1 {
		ts.osc_buf[ts.osc_len] = b
		ts.osc_len += 1
		return
	}
	// Full: only clipboard writes may grow past the fixed buffer.
	if ts.osc_len >= 3 && string(ts.osc_buf[:3]) == "52;" {
		reserve(&ts.osc_big, 2 * len(ts.osc_buf))
		append(&ts.osc_big, ..ts.osc_buf[:ts.osc_len])
		append(&ts.osc_big, b)
	}
}

// term_osc_push_byte for each byte of `span`, in bulk.
term_osc_push_bytes :: proc(ts: ^Term_Session, span: []u8) {
	rest := span
	if len(ts.osc_big) == 0 {
		n := min(len(ts.osc_buf) - 1 - ts.osc_len, len(rest))
		if n > 0 {
			copy(ts.osc_buf[ts.osc_len:], rest[:n])
			ts.osc_len += n
			rest = rest[n:]
		}
		if len(rest) == 0 do return
		if !(ts.osc_len >= 3 && string(ts.osc_buf[:3]) == "52;") do return // full: dropped
		reserve(&ts.osc_big, 2 * len(ts.osc_buf))
		append(&ts.osc_big, ..ts.osc_buf[:ts.osc_len])
		append(&ts.osc_big, rest[0])
		rest = rest[1:]
	}
	room := TERM_OSC52_MAX - len(ts.osc_big)
	if room > 0 do append(&ts.osc_big, ..rest[:min(room, len(rest))])
}

term_osc_payload :: proc(ts: ^Term_Session) -> string {
	if len(ts.osc_big) > 0 do return string(ts.osc_big[:])
	return string(ts.osc_buf[:ts.osc_len])
}
