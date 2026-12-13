#+build !windows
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

@(private = "file")
g_desktop_perms_asked: bool

@(private = "file")
desktop_perms_fresh_granted :: proc() -> bool {
	p := cua_hal_check_permissions()
	if p.accessibility && p.screen_recording do return true
	// macOS caches Screen Recording per process; spawn ourselves fresh to observe a new grant.
	exe := os.args[0]
	if ep, err := os.get_executable_path(context.temp_allocator); err == nil do exe = ep
	st, stdout, _, err := os.process_exec(os.Process_Desc{command = {exe, "call", "check_permissions", "{}"}}, context.temp_allocator)
	if err != nil || !st.exited do return false
	s := string(stdout)
	return strings.contains(s, `"accessibility":true`) && strings.contains(s, `"screen_recording":true`)
}

// Called before desktop Mac-app CUA calls when Accessibility or Screen Recording is missing.
// Shows an in-chat card once per chat ("Let Claude use Mac apps?"); if the person clicks Set up,
// Diri opens the guided Computer Use onboarding flow and this waits until both permissions are on.
desktop_offer_perms :: proc() -> bool {
	when ODIN_OS != .Darwin {
		return true
	}
	p := cua_hal_check_permissions()
	if p.accessibility && p.screen_recording do return true
	if g_desktop_perms_asked || len(cua_ask_thread()) == 0 do return false
	g_desktop_perms_asked = true
	allow, _ := cua_ask("desktop_perms", "", "")
	if !allow do return false
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 300 {
		if desktop_perms_fresh_granted() do return true
		time.sleep(750 * time.Millisecond)
	}
	return false
}

// ── Fast UI Handoff via Diri Daemon (`@Fast` / low-effort child executor) ────

// Streams daemon lines skipping giant `ev:"state"` broadcasts until a small line
// starting with `prefix` passes `want_key == want_val` (or `want_key == ""`).
@(private = "file")
cua_daemon_wait_event :: proc(
	fd: posix.FD,
	prefix: string,
	want_key: string,
	want_val: string,
	timeout_ms: int,
	allocator := context.temp_allocator,
) -> (obj: json.Object, ok: bool) {
	line := make([dynamic]u8, 0, 512, context.temp_allocator)
	skipping := false
	start := time.tick_now()
	tmp: [8192]u8
	for {
		left := timeout_ms - int(time.duration_milliseconds(time.tick_since(start)))
		if left <= 0 do return nil, false
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&pfd, 1, i32(min(left, 30_000))) <= 0 do continue
		n := posix.read(fd, &tmp[0], len(tmp))
		if n <= 0 do return nil, false
		for b in tmp[:n] {
			if b == '\n' {
				if !skipping && len(line) > 0 {
					if v, err := json.parse(line[:], allocator = allocator); err == .None {
						if o, is_o := v.(json.Object); is_o {
							if len(want_key) == 0 || ext_obj_str(o, want_key) == want_val {
								return o, true
							}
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
			if k <= len(prefix) && line[k - 1] != prefix[k - 1] {
				skipping = true
				clear(&line)
			} else if k > 128 * 1024 {
				skipping = true
				clear(&line)
			}
		}
	}
}

// Hands off a multi-step UI goal from a slow reasoning model to Diri's `@Fast`
// low-effort executor (e.g. Haiku at low effort) over `DIRI_SOCKET` and waits
// for its completion event (`ev:"done"`). Returns `delegated=false` if no Diri
// daemon session is attached (e.g. standalone CLI or tests).
cua_fast_handoff :: proc(goal, surface: string, allocator := context.allocator) -> (reply: string, delegated: bool, err: string) {
	if os.get_env("DIRI_CUA_FAST_WORKER", context.temp_allocator) == "1" do return "", false, ""
	sock := cua_ask_socket()
	parent := cua_ask_thread()
	if len(sock) == 0 || len(parent) == 0 do return "", false, ""

	addr, aok := ext_sockaddr(sock)
	if !aok do return "", false, ""
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return "", false, ""
	defer posix.close(fd)
	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		return "", false, ""
	}

	prompt := goal
	if len(surface) > 0 {
		prompt = fmt.tprintf("Execute this UI task in the background on surface %s using diri-computer-use tools (batch actions with cua_act, never bring apps to front; if asked to record/QA, use cua_record start/chapter/check/stop and include its markdown link verbatim), and reply concisely with the result:\n\n%s", surface, goal)
	} else {
		prompt = fmt.tprintf("Execute this UI task in the background using diri-computer-use tools (for Mac apps check cua_skills list first; if a browser profile is named pass profile to cua_open; if asked to record/QA, use cua_record start/chapter/check/stop and include its markdown link verbatim; otherwise cua_open returns surface + snapshot, batch actions with cua_act, close temp tabs with cua_close, never bring apps to front), and reply concisely with the result:\n\n%s", goal)
	}

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":"tag_agent","parent_session_id":`)
	write_json_string(&sb, parent)
	strings.write_string(&sb, `,"sender_model_id":"cua_handoff","agent":"@Fast","effort":"low","split":"none","prompt":`)
	write_json_string(&sb, prompt)
	strings.write_string(&sb, "}\n")
	if !ext_write_all(fd, transmute([]u8)strings.to_string(sb)) {
		return "", false, ""
	}

	res_obj, rok := cua_daemon_wait_event(fd, `{"ev":"mcp_result"`, "", "", 5000, context.temp_allocator)
	if !rok do return "", false, ""
	child_sid := ext_obj_str(res_obj, "session_id")
	if len(child_sid) == 0 do return "", false, ""

	done_obj, dok := cua_daemon_wait_event(fd, `{"ev":"done"`, "thread_id", child_sid, 180_000, context.temp_allocator)
	if !dok {
		return "", true, fmt.aprintf("fast UI executor (%s) timed out after 180s", child_sid, allocator = allocator)
	}
	d_err := ext_obj_str(done_obj, "error")
	d_rep := ext_obj_str(done_obj, "reply")
	if len(d_err) > 0 && len(d_rep) == 0 {
		return "", true, strings.clone(d_err, allocator)
	}
	return strings.clone(len(d_rep) > 0 ? d_rep : "(completed)", allocator), true, ""
}
