package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// ASKING THE PERSON THROUGH DIRI
//
// Two questions go to Diri's approval card in the agent's chat (src/cua_ask.odin in the
// app): "may the agent use your tab 'Gmail'?" and, the first time a web task runs without
// the extension, "set up your browser?". diri-cua connects to the Diri daemon socket
// (DIRI_SOCKET), sends {"op":"cua_ask",...} for its chat (DIRI_SESSION_ID) and waits for
// {"ev":"cua_answer"} with its request id, skipping the daemon's other broadcasts without
// keeping them. No Diri chat (a terminal, a test) means no card, so the answer is no.
// ═════════════════════════════════════════════════════════════════════════════

CUA_ASK_TIMEOUT_MS :: 10 * 60 * 1000

@(private = "file")
cua_ask_seq: int

cua_ask_socket :: proc() -> string {
	for k in ([2]string{"DIRI_SOCKET", "DIRIJOR_SOCKET"}) {
		if v := os.get_env(k, context.temp_allocator); len(v) > 0 do return v
	}
	return ""
}

cua_ask_thread :: proc() -> string {
	for k in ([2]string{"DIRI_SESSION_ID", "DIRIJOR_SESSION_ID"}) {
		if v := os.get_env(k, context.temp_allocator); len(v) > 0 do return v
	}
	return ""
}

// The op line sent to the daemon.
cua_ask_line :: proc(thread_id, request_id, kind, tab_title, tab_url: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"op":"cua_ask","thread_id":`)
	write_json_string(&sb, thread_id)
	strings.write_string(&sb, `,"request_id":`)
	write_json_string(&sb, request_id)
	strings.write_string(&sb, `,"kind":`)
	write_json_string(&sb, kind)
	strings.write_string(&sb, `,"tab_title":`)
	write_json_string(&sb, tab_title)
	strings.write_string(&sb, `,"tab_url":`)
	write_json_string(&sb, tab_url)
	strings.write_string(&sb, "}\n")
	return strings.to_string(sb)
}

// Reads the daemon's lines until the answer for `request_id`. Lines that are not answers
// (state broadcasts can be megabytes) are skipped as they stream, never buffered whole.
cua_ask_wait :: proc(fd: posix.FD, request_id: string, timeout_ms: int) -> (answered, allow: bool) {
	PREFIX := `{"ev":"cua_answer"`
	line := make([dynamic]u8, 0, 256, context.temp_allocator)
	skipping := false
	start := time.tick_now()
	tmp: [8192]u8
	for {
		left := timeout_ms - int(time.duration_milliseconds(time.tick_since(start)))
		if left <= 0 do return false, false
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&pfd, 1, i32(min(left, 60_000))) <= 0 do continue
		n := posix.read(fd, &tmp[0], len(tmp))
		if n <= 0 do return false, false
		for b in tmp[:n] {
			if b == '\n' {
				if !skipping && len(line) > 0 {
					if v, err := json.parse(line[:], allocator = context.temp_allocator); err == .None {
						if o, ok := v.(json.Object); ok && ext_obj_str(o, "request_id") == request_id {
							a, _ := o["allow"].(json.Boolean)
							return true, a
						}
					}
				}
				clear(&line)
				skipping = false
				continue
			}
			if skipping do continue
			append(&line, b)
			k := len(line)
			if k <= len(PREFIX) && line[k - 1] != PREFIX[k - 1] {
				skipping = true
				clear(&line)
			} else if k > 64 * 1024 {
				skipping = true
				clear(&line)
			}
		}
	}
}

// Shows the card and waits. `why` explains a "no" that was not the person's choice.
cua_ask :: proc(kind, tab_title, tab_url: string) -> (allow: bool, why: string) {
	trace_scope(.Ask) // trace.odin: waiting on the person, not on the tool
	sock := cua_ask_socket()
	thread := cua_ask_thread()
	if len(sock) == 0 || len(thread) == 0 do return false, "Diri could not ask the person here (no Diri chat)."
	addr, ok := ext_sockaddr(sock)
	if !ok do return false, "Diri could not ask the person here."
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return false, "Diri could not ask the person here."
	defer posix.close(fd)
	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK do return false, "Diri is not running, so the person could not be asked."
	cua_ask_seq += 1
	rid := fmt.tprintf("cua-%d-%d", posix.getpid(), cua_ask_seq)
	line := cua_ask_line(thread, rid, kind, tab_title, tab_url)
	if !ext_write_all(fd, transmute([]u8)line) do return false, "Diri could not ask the person here."
	answered, a := cua_ask_wait(fd, rid, CUA_ASK_TIMEOUT_MS)
	if !answered do return false, "The person has not answered yet. Ask them in the chat, or continue without it."
	return a, ""
}

cua_ask_tab :: proc(title, url: string) -> (allow: bool, why: string) {
	return cua_ask("tab", title, url)
}
