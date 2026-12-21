package main

// When a holder ends on its own. An ended program's holder waits for a client to come back for its
// last output, but one whose socket file is gone can never be reached again: without this it would
// stay until the machine restarts. A program still running is never ended for that reason.
//
// Tests also name the process that started them (OWNER_ENV): when that is gone, so is everything it
// left, running or not. A test that crashes or is stopped never gets to its own cleanup.

import "core:strconv"
import "core:strings"
import "../sysport/posix"

OWNER_ENV       :: "DIRI_HOST_TEST_OWNER"
ORPHAN_MS       :: 60_000
ORPHAN_OWNED_MS :: 1_000

holder_orphan_start :: proc(h: ^Holder) {
	pid, ok := strconv.parse_int(getenv(OWNER_ENV), 10)
	if ok && pid > 1 do h.owner = i32(pid)
}

// How long poll() may block: for good (-1) while a program runs or a client is attached.
holder_orphan_timeout :: proc(h: ^Holder) -> i32 {
	if h.owner > 0 do return ORPHAN_OWNED_MS
	return h.exited && h.client < 0 ? ORPHAN_MS : -1
}

holder_timeout :: proc(h: ^Holder) -> i32 {
	fg, orphan := holder_fg_timeout(h), holder_orphan_timeout(h)
	if fg < 0 do return orphan
	return orphan < 0 ? fg : min(fg, orphan)
}

holder_orphan_check :: proc(h: ^Holder) {
	if h.owner > 0 && !pid_alive(h.owner) do holder_kill(h)
	if !h.exited || h.client >= 0 || len(h.pending) > 0 do return
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(sock_path(h.sid), context.temp_allocator), &st) == .OK do return
	if posix.errno() == .ENOENT do exit_now(0)
}
