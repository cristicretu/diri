package diri

// Terminal-to-Browser URL routing:
//
// Integrated terminals (shell and TUI agents) receive `BROWSER=<data_dir>/bin/diri-browser`, an
// owner-only (0700) shim that execs `diri-odin --open-url "$@"`. When a CLI tool opens a web URL
// (e.g. `gh auth login --web`, OAuth device flow, `vite --open`), `--open-url` validates the URL
// strictly (`http://` or `https://` only, no shell metacharacters or unsafe schemes) and sends
// `{"op":"open_browser_url", ...}` to the Diri daemon over UDS.
//
// If an interactive Diri UI window is attached (on platforms with an embedded browser pane), the
// daemon routes the URL into a Diri browser tab split beside the calling terminal session. When
// no Diri UI is attached or the daemon is unreachable, `--open-url` degrades gracefully to the
// OS default browser (`diri_os_open_url`), never blocking the terminal or app main thread.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

Term_Browser_Url_Err :: enum u8 {
	None,
	Empty,
	Too_Long,
	Invalid_Scheme,
	Missing_Host,
	Unsafe_Char,
}

@(private = "file")
g_term_browser_shim_mu: sync.Mutex

// Test hook: treat an interactive GUI app client as attached in deterministic daemon unit tests.
g_term_browser_test_app: bool

// Strict validation for terminal-opened URLs: only http:// and https:// with a valid host and
// zero control characters, whitespace, or shell metacharacters.
term_browser_validate_url :: proc(raw: string) -> (clean: string, err: Term_Browser_Url_Err) {
	if len(raw) == 0 do return "", .Empty
	// Reject CR/LF/NUL anywhere before trimming so multiline payloads can't sneak through.
	for i in 0 ..< len(raw) {
		b := raw[i]
		if b == '\r' || b == '\n' || b == 0 do return "", .Unsafe_Char
	}
	s := strings.trim(raw, " \t")
	if len(s) == 0 do return "", .Empty
	if len(s) > OPEN_LINK_MAX do return "", .Too_Long

	low := strings.to_lower(s, context.temp_allocator)
	scheme_len := 0
	if strings.has_prefix(low, "https://") {
		scheme_len = 8
	} else if strings.has_prefix(low, "http://") {
		scheme_len = 7
	} else {
		return "", .Invalid_Scheme
	}

	for i in 0 ..< len(s) {
		b := s[i]
		if b <= 0x20 || b == 0x7F do return "", .Unsafe_Char
		switch b {
		case '`', '$', ';', '|', '<', '>', '\\', '"', '\'', '(', ')', '{', '}':
			return "", .Unsafe_Char
		}
	}

	rest := s[scheme_len:]
	auth := rest
	if j := strings.index_any(rest, "/?#"); j >= 0 do auth = rest[:j]
	if at := strings.last_index_byte(auth, '@'); at >= 0 do auth = auth[at + 1:]
	if len(auth) == 0 do return "", .Missing_Host

	host := auth
	if strings.has_prefix(auth, "[") {
		close_idx := strings.index_byte(auth, ']')
		if close_idx <= 1 do return "", .Missing_Host
		host = auth[1:close_idx]
		tail := auth[close_idx + 1:]
		if len(tail) > 0 && tail[0] != ':' do return "", .Missing_Host
	} else if colon := strings.last_index_byte(auth, ':'); colon >= 0 {
		host = auth[:colon]
		port := auth[colon + 1:]
		if len(port) == 0 do return "", .Missing_Host
		for i in 0 ..< len(port) {
			if port[i] < '0' || port[i] > '9' do return "", .Missing_Host
		}
	}
	if len(host) == 0 || host[0] == '.' || host[0] == '-' do return "", .Missing_Host
	return s, .None
}

term_browser_url_err_msg :: proc(err: Term_Browser_Url_Err) -> string {
	switch err {
	case .None:           return ""
	case .Empty:          return "No URL provided."
	case .Too_Long:       return "URL is too long."
	case .Invalid_Scheme: return "Only http:// and https:// URLs can be opened in Diri's browser."
	case .Missing_Host:   return "URL is missing a valid host."
	case .Unsafe_Char:    return "URL contains unsafe characters."
	}
	return "Invalid URL."
}

@(private = "file")
sh_single_quote :: proc(s: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_byte(&sb, '\'')
	for i in 0 ..< len(s) {
		if s[i] == '\'' {
			strings.write_string(&sb, `'\''`)
		} else {
			strings.write_byte(&sb, s[i])
		}
	}
	strings.write_byte(&sb, '\'')
	return strings.to_string(sb)
}

term_browser_shim_path :: proc(dir: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/bin/diri-browser", strings.trim_right(dir, "/"), allocator = allocator)
}

// Builds the POSIX $BROWSER wrapper script. Passes "$@" directly to exec without shell expansion.
term_browser_shim_script :: proc(exe_path: string, allocator := context.temp_allocator) -> string {
	q_exe := sh_single_quote(exe_path, context.temp_allocator)
	return fmt.aprintf(
		"#!/bin/sh\n" +
		"if [ -n \"${{DIRI_CLI:-}}\" ] && [ -x \"${{DIRI_CLI}}\" ]; then\n" +
		"  exec \"${{DIRI_CLI}}\" --open-url \"$@\"\n" +
		"fi\n" +
		"exec %s --open-url \"$@\"\n",
		q_exe,
		allocator = allocator,
	)
}

// Ensures `<dir>/bin/diri-browser` exists with 0700 permissions and points at this Diri binary.
// Thread-safe; safe to call from the terminal daemon thread.
term_browser_ensure_shim :: proc(dir := "", exe_path := "", allocator := context.temp_allocator) -> (path: string, ok: bool) {
	when ODIN_OS == .Windows {
		return "", false
	} else {
		sync.mutex_guard(&g_term_browser_shim_mu)
		base := len(dir) > 0 ? dir : diri_data_dir(context.temp_allocator)
		if len(base) == 0 do return "", false
		exe := mcp_resolve_exe_path(exe_path, context.temp_allocator)
		if len(exe) == 0 do return "", false

		bin_dir := fmt.tprintf("%s/bin", strings.trim_right(base, "/"))
		_ = diri_posix_mkdir_0700(strings.clone_to_cstring(base, context.temp_allocator))
		if diri_posix_mkdir_0700(strings.clone_to_cstring(bin_dir, context.temp_allocator)) != 0 do return "", false

		shim := term_browser_shim_path(base, context.temp_allocator)
		want := term_browser_shim_script(exe, context.temp_allocator)

		if existing, rerr := os.read_entire_file_from_path(shim, context.temp_allocator); rerr == nil && string(existing) == want {
			_ = os.chmod(shim, {.Read_User, .Write_User, .Execute_User})
			return strings.clone(shim, allocator), true
		}

		cshim := strings.clone_to_cstring(shim, context.temp_allocator)
		bytes := transmute([]u8)want
		if diri_atomic_write_file(cshim, raw_data(bytes), i32(len(bytes))) != 0 do return "", false
		if os.chmod(shim, {.Read_User, .Write_User, .Execute_User}) != nil do return "", false
		return strings.clone(shim, allocator), true
	}
}

@(private = "file")
term_browser_has_app_client :: proc(d: ^Daemon) -> bool {
	if g_term_browser_test_app do return true
	if d == nil do return false
	for c in d.clients do if c.is_app && !c.out_dead do return true
	return false
}

// Daemon op handler for `{"op":"open_browser_url","url":"...","session_id":"...","split":"right"}`.
term_browser_handle_daemon_op :: proc(d: ^Daemon, client_fd: i32, obj: json.Object) {
	raw_url := json_obj_str(obj, "url", "")
	clean_url, uerr := term_browser_validate_url(raw_url)
	if uerr != .None {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":false,"fallback":false,"error":`)
		json_write_str(&sb, term_browser_url_err_msg(uerr))
		strings.write_byte(&sb, '}')
		if client_fd >= 0 do _ = daemon_send_line(client_fd, strings.to_string(sb))
		return
	}

	split := strings.to_lower(strings.trim_space(json_obj_str(obj, "split", "right")), context.temp_allocator)
	if split != "left" && split != "right" && split != "bottom" && split != "none" {
		split = "right"
	}
	sid := strings.trim_space(json_obj_str(obj, "session_id", ""))
	title := strings.trim_space(json_obj_str(obj, "title", ""))

	phone_login_note(clean_url)
	if phone_login_offer(sid, clean_url) { // typed on a phone: it opens there
		if client_fd >= 0 do _ = daemon_send_line(client_fd, `{"ev":"mcp_result","ok":true,"routed":"phone"}`)
		return
	}

	can_route := HAS_BROWSER && term_browser_has_app_client(d)
	if !can_route {
		reason := HAS_BROWSER ? "no_ui" : "unsupported"
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":false,"fallback":true,"reason":`)
		json_write_str(&sb, reason)
		strings.write_byte(&sb, '}')
		if client_fd >= 0 do _ = daemon_send_line(client_fd, strings.to_string(sb))
		return
	}

	daemon_broadcast_open_tool_tab(d, "browser", clean_url, "", title, split, sid)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"routed":"diri","url":`)
	json_write_str(&sb, clean_url)
	strings.write_string(&sb, `,"split":`)
	json_write_str(&sb, split)
	strings.write_byte(&sb, '}')
	if client_fd >= 0 do _ = daemon_send_line(client_fd, strings.to_string(sb))
}

// Sends `open_browser_url` to the Diri daemon over UDS.
// Returns `should_fallback = true` only when the URL is valid and the daemon/UI isn't available.
term_browser_open_via_daemon :: proc(
	sock_path: string,
	raw_url: string,
	session_id := "",
	split := "right",
) -> (routed: bool, should_fallback: bool, err_msg: string) {
	clean_url, uerr := term_browser_validate_url(raw_url)
	if uerr != .None {
		return false, false, term_browser_url_err_msg(uerr)
	}
	eff_sock := len(sock_path) > 0 ? sock_path : diri_default_sock_path(context.temp_allocator)
	eff_split := split
	if eff_split != "left" && eff_split != "right" && eff_split != "bottom" && eff_split != "none" {
		eff_split = "right"
	}

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"open_browser_url","url":`)
	json_write_str(&sb, clean_url)
	if len(session_id) > 0 {
		strings.write_string(&sb, `,"session_id":`)
		json_write_str(&sb, session_id)
	}
	strings.write_string(&sb, `,"split":`)
	json_write_str(&sb, eff_split)
	strings.write_byte(&sb, '}')

	connected, mcp_res, snap, _, conn_err := mcp_daemon_send_op_and_capture(eff_sock, strings.to_string(sb), 600, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&snap)
	if !connected {
		return false, true, conn_err
	}
	if len(mcp_res) == 0 {
		return false, true, "Diri daemon did not respond."
	}
	v, perr := json.parse(transmute([]u8)mcp_res, allocator = context.temp_allocator)
	if perr != .None do return false, true, "Malformed reply from Diri daemon."
	o, is_obj := v.(json.Object)
	if !is_obj do return false, true, "Malformed reply from Diri daemon."
	if json_obj_bool(o, "ok", false) do return true, false, ""
	if json_obj_bool(o, "fallback", false) do return false, true, json_obj_str(o, "reason", "no_ui")
	return false, false, json_obj_str(o, "error", "URL rejected.")
}

// CLI entry point: `diri-odin --open-url <url> [--session <id>] [--sock <path>] [--split right|left|bottom|none] [--no-fallback]`
term_browser_cli_main :: proc(args: []string) -> int {
	sock := os.get_env("DIRI_SOCKET", context.temp_allocator)
	if len(sock) == 0 do sock = os.get_env("DIRIJOR_SOCKET", context.temp_allocator)
	session_id := os.get_env("DIRI_SESSION_ID", context.temp_allocator)
	if len(session_id) == 0 do session_id = os.get_env("DIRIJOR_SESSION_ID", context.temp_allocator)
	split := "right"
	no_fallback := false
	raw_url := ""

	stop_flags := false
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if !stop_flags {
			if a == "--" {
				stop_flags = true
				continue
			}
			if a == "--no-fallback" {
				no_fallback = true
				continue
			}
			if a == "--sock" && i + 1 < len(args) {
				i += 1
				sock = args[i]
				continue
			}
			if a == "--session" && i + 1 < len(args) {
				i += 1
				session_id = args[i]
				continue
			}
			if a == "--split" && i + 1 < len(args) {
				i += 1
				split = args[i]
				continue
			}
			if strings.has_prefix(a, "-") {
				// Ignore unknown browser flags like --new-window passed by third-party tools.
				continue
			}
		}
		if len(raw_url) == 0 do raw_url = a
	}

	clean_url, uerr := term_browser_validate_url(raw_url)
	if uerr != .None {
		fmt.eprintln(term_browser_url_err_msg(uerr))
		return 2
	}

	routed, should_fallback, err_msg := term_browser_open_via_daemon(sock, clean_url, session_id, split)
	if routed do return 0
	if should_fallback && !no_fallback {
		diri_os_open_url(strings.clone_to_cstring(clean_url, context.temp_allocator))
		return 0
	}
	if len(err_msg) > 0 do fmt.eprintln(err_msg)
	return 1
}
