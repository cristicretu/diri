package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// DIRI 2.0 NATIVE MCP SERVER (JSON-RPC 2.0 STDIO) & AUTO-INJECTION HELPERS
//
// Entry point: `diri-odin --mcp [--sock <path>]` -> `mcp_diri_run_stdio(sock_path)`
//
// Orchestration tools (Diri 1.0 parity + Diri 2.0 multi-agent upgrades):
//   - diri_list_sessions      (projects, active/pinned/archived chat & TUI sessions, parent/child)
//   - diri_open_session       (spawn GUI chat or TUI agent, optional parent indent & split)
//   - diri_close_session      (close session cleanly, protecting caller)
//   - diri_split_pane         (split workspace left/right/bottom with existing or new session)
//   - diri_send_message       (send prompt to session, optional cross-agent metadata)
//   - diri_tag_agent          (iMessage-style @mention delegation + optional wait for reply)
//   - diri_read_session       (read latest messages / response / error of a session)
//   - diri_wait_for_session   (poll daemon UDS cleanly until target turn finishes)
//   - diri_whoami             (caller session identity, parent, children, write policy)
//   - diri_list_children      (list direct or recursive child sessions)
//   - diri_report_to_parent   (deliver structured update/reply back into parent thread)
//
// Plus automatic MCP injection helpers for: Claude, Codex, Agy, Pi, OpenCode.
// ═════════════════════════════════════════════════════════════════════════════

MCP_PROTOCOL_DEFAULT :: "2025-06-18"
MCP_SERVER_NAME      :: "diri"
MCP_SERVER_VERSION   :: "2.0.0"

Mcp_Agent_Target :: enum {
	Claude,
	Codex,
	Agy,
	Pi,
	OpenCode,
	Cursor,
	Generic,
}

Mcp_Env_Pair :: struct {
	key:   string,
	value: string,
}

Mcp_Inject_Spec :: struct {
	exe_path:          string,
	sock_path:         string,
	session_id:        string,
	parent_session_id: string,
	inject_dir:        string,
}

Mcp_Inject_Result :: struct {
	extra_args:  [dynamic]string,
	env_vars:    [dynamic]Mcp_Env_Pair,
	config_path: string,
}

Mcp_Dispatch_Fn :: #type proc(
	srv: ^Mcp_Server,
	tool_name: string,
	args: json.Object,
	allocator: mem.Allocator,
) -> (result_json: string, is_error: bool)

Mcp_Server :: struct {
	sock_path:         string,
	caller_session_id: string,
	mock_dispatch:     Mcp_Dispatch_Fn, // Nil in production; set in unit tests for deterministic dispatch
	direct_daemon:     ^Daemon,         // Nil in production; allows in-process deterministic MCP tests!
	user_data:         rawptr,
}

Mcp_Session_Meta :: struct {
	id:        string,
	parent_id: string,
	kind:      string,
	title:     string,
	cwd:       string,
	model_id:  string,
	group_idx: int,
	running:   bool,
	pinned:    bool,
	archived:  bool,
	last_err:  string,
	updated:   i64,
	msg_count: int,
}

Mcp_State_Snapshot :: struct {
	state:       Store_State,
	parent_ids:  [dynamic]string, // Parallel to state.threads (additive `parent_id` if daemon emits it)
	kinds:       [dynamic]string, // Parallel to state.threads (default "chat")
}

mcp_state_snapshot_destroy :: proc(snap: ^Mcp_State_Snapshot) {
	store_state_destroy(&snap.state)
	for p in snap.parent_ids do delete(p)
	delete(snap.parent_ids)
	for k in snap.kinds do delete(k)
	delete(snap.kinds)
	snap^ = {}
}

// ── Target Mapping Helpers ───────────────────────────────────────────────────

mcp_target_from_provider :: proc(p: Agent_Provider) -> Mcp_Agent_Target {
	switch p {
	case .Claude: return .Claude
	case .Codex:  return .Codex
	case .Gemini: return .Agy
	case .Acp:    return .Generic
	}
	return .Generic
}

mcp_target_from_tui_kind :: proc(k: Tui_Agent_Kind) -> Mcp_Agent_Target {
	#partial switch k {
	case .Claude:               return .Claude
	case .Codex:                return .Codex
	case .Gemini, .Antigravity: return .Agy
	case .Pi:                   return .Pi
	case .OpenCode:             return .OpenCode
	case .Cursor:               return .Cursor
	}
	return .Generic
}

// ── Automatic MCP Config Injection (Claude, Codex, Agy, Pi, OpenCode) ────────

mcp_resolve_exe_path :: proc(explicit_exe: string, allocator := context.temp_allocator) -> string {
	if len(explicit_exe) > 0 do return strings.clone(explicit_exe, allocator)
	buf: [4096]u8
	n := diri_exe_path(raw_data(buf[:]), i32(len(buf)))
	if n > 0 {
		return strings.clone(string(buf[:n]), allocator)
	}
	return strings.clone("diri-odin", allocator)
}

mcp_default_inject_dir :: proc(allocator := context.temp_allocator) -> string {
	base := diri_ensure_data_dir()
	return fmt.aprintf("%s/mcp", base, allocator = allocator)
}

mcp_toml_quote :: proc(s: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_byte(&sb, '"')
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		switch b {
		case '\\': strings.write_string(&sb, "\\\\")
		case '"':  strings.write_string(&sb, "\\\"")
		case '\n': strings.write_string(&sb, "\\n")
		case '\r': strings.write_string(&sb, "\\r")
		case '\t': strings.write_string(&sb, "\\t")
		case:      strings.write_byte(&sb, b)
		}
	}
	strings.write_byte(&sb, '"')
	return strings.to_string(sb)
}

// Builds the `--mcp-config` JSON for Claude / Agy / Pi (`mcpServers.diri`).
mcp_build_claude_config_json :: proc(
	exe_path: string,
	sock_path: string,
	session_id: string = "",
	allocator := context.allocator,
) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"mcpServers\":{\"diri\":{\"type\":\"stdio\",\"command\":")
	json_write_str(&sb, exe_path)
	strings.write_string(&sb, ",\"args\":[\"--mcp\",\"--sock\",")
	json_write_str(&sb, sock_path)
	strings.write_string(&sb, "],\"env\":{\"DIRI_SOCKET\":")
	json_write_str(&sb, sock_path)
	strings.write_string(&sb, ",\"DIRIJOR_SOCKET\":")
	json_write_str(&sb, sock_path)
	if len(session_id) > 0 {
		strings.write_string(&sb, ",\"DIRI_SESSION_ID\":")
		json_write_str(&sb, session_id)
		strings.write_string(&sb, ",\"DIRIJOR_SESSION_ID\":")
		json_write_str(&sb, session_id)
	}
	strings.write_string(&sb, "}}}}")
	return strings.to_string(sb)
}

// Builds the OpenCode inline config JSON (`OPENCODE_CONFIG_CONTENT` env var).
mcp_build_opencode_config_json :: proc(
	exe_path: string,
	sock_path: string,
	session_id: string = "",
	allocator := context.allocator,
) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"mcp\":{\"diri\":{\"type\":\"local\",\"enabled\":true,\"command\":[")
	json_write_str(&sb, exe_path)
	strings.write_string(&sb, ",\"--mcp\",\"--sock\",")
	json_write_str(&sb, sock_path)
	strings.write_string(&sb, "],\"environment\":{\"DIRI_SOCKET\":")
	json_write_str(&sb, sock_path)
	strings.write_string(&sb, ",\"DIRIJOR_SOCKET\":")
	json_write_str(&sb, sock_path)
	if len(session_id) > 0 {
		strings.write_string(&sb, ",\"DIRI_SESSION_ID\":")
		json_write_str(&sb, session_id)
		strings.write_string(&sb, ",\"DIRIJOR_SESSION_ID\":")
		json_write_str(&sb, session_id)
	}
	strings.write_string(&sb, "}}}}")
	return strings.to_string(sb)
}

// Builds Codex `-c` TOML override flags (zero mutation of ~/.codex/config.toml!).
mcp_build_codex_override_args :: proc(
	exe_path: string,
	sock_path: string,
	session_id: string = "",
	allocator := context.allocator,
) -> [dynamic]string {
	args := make([dynamic]string, 0, 8, allocator)
	q_exe := mcp_toml_quote(exe_path, context.temp_allocator)
	q_sock := mcp_toml_quote(sock_path, context.temp_allocator)

	append(&args, strings.clone("-c", allocator))
	append(&args, fmt.aprintf("mcp_servers.diri.command=%s", q_exe, allocator = allocator))
	append(&args, strings.clone("-c", allocator))
	append(&args, fmt.aprintf("mcp_servers.diri.args=[\"--mcp\",\"--sock\",%s]", q_sock, allocator = allocator))
	append(&args, strings.clone("-c", allocator))
	append(&args, fmt.aprintf("mcp_servers.diri.env.DIRI_SOCKET=%s", q_sock, allocator = allocator))
	if len(session_id) > 0 {
		q_sid := mcp_toml_quote(session_id, context.temp_allocator)
		append(&args, strings.clone("-c", allocator))
		append(&args, fmt.aprintf("mcp_servers.diri.env.DIRI_SESSION_ID=%s", q_sid, allocator = allocator))
	}
	return args
}

// Sanitizes a session ID for safe inclusion in a filename (no path separators or '..').
@(private = "file")
mcp_safe_filename_suffix :: proc(s: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for i := 0; i < len(s) && i < 48; i += 1 {
		b := s[i]
		if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' {
			strings.write_byte(&sb, b)
		} else {
			strings.write_byte(&sb, '_')
		}
	}
	return strings.to_string(sb)
}

// Atomically writes an owner-only (0600) MCP config file inside `dir` (created 0700).
mcp_write_config_file_atomic :: proc(
	dir: string,
	filename: string,
	contents: string,
	allocator := context.allocator,
) -> (path: string, ok: bool) {
	if len(dir) == 0 || len(filename) == 0 do return "", false
	cdir := strings.clone_to_cstring(dir, context.temp_allocator)
	if diri_posix_mkdir_0700(cdir) != 0 do return "", false

	full := fmt.aprintf("%s/%s", dir, filename, allocator = allocator)
	cfull := strings.clone_to_cstring(full, context.temp_allocator)
	bytes := transmute([]u8)contents
	if diri_atomic_write_file(cfull, raw_data(bytes), i32(len(bytes))) != 0 {
		delete(full)
		return "", false
	}
	return full, true
}

mcp_inject_result_destroy :: proc(res: ^Mcp_Inject_Result) {
	if res == nil do return
	for a in res.extra_args do delete(a)
	delete(res.extra_args)
	for e in res.env_vars {
		delete(e.key)
		delete(e.value)
	}
	delete(res.env_vars)
	delete(res.config_path)
	res^ = {}
}

// Unified MCP injection builder for BOTH GUI (`agent_runner.odin`) and TUI PTY launches!
// Produces exact per-agent extra CLI flags + environment variables (and optionally writes atomic 0600 config files).
mcp_inject_env_and_args :: proc(
	target: Mcp_Agent_Target,
	spec: Mcp_Inject_Spec,
	write_files: bool = true,
	allocator := context.allocator,
) -> Mcp_Inject_Result {
	res := Mcp_Inject_Result{
		extra_args = make([dynamic]string, 0, 8, allocator),
		env_vars   = make([dynamic]Mcp_Env_Pair, 0, 8, allocator),
	}

	exe := mcp_resolve_exe_path(spec.exe_path, context.temp_allocator)
	sock := len(spec.sock_path) > 0 ? spec.sock_path : diri_default_sock_path(context.temp_allocator)
	dir := len(spec.inject_dir) > 0 ? spec.inject_dir : mcp_default_inject_dir(context.temp_allocator)

	// Universal Diri orchestration env vars inherited by every agent & its MCP subprocess
	append(&res.env_vars, Mcp_Env_Pair{strings.clone("DIRI_SOCKET", allocator), strings.clone(sock, allocator)})
	append(&res.env_vars, Mcp_Env_Pair{strings.clone("DIRIJOR_SOCKET", allocator), strings.clone(sock, allocator)})
	append(&res.env_vars, Mcp_Env_Pair{strings.clone("DIRI_CLI", allocator), strings.clone(exe, allocator)})
	if len(spec.session_id) > 0 {
		append(&res.env_vars, Mcp_Env_Pair{strings.clone("DIRI_SESSION_ID", allocator), strings.clone(spec.session_id, allocator)})
		append(&res.env_vars, Mcp_Env_Pair{strings.clone("DIRIJOR_SESSION_ID", allocator), strings.clone(spec.session_id, allocator)})
	}
	if len(spec.parent_session_id) > 0 {
		append(&res.env_vars, Mcp_Env_Pair{strings.clone("DIRI_PARENT_SESSION_ID", allocator), strings.clone(spec.parent_session_id, allocator)})
	}

	suffix := len(spec.session_id) > 0 ? fmt.tprintf("-%s", mcp_safe_filename_suffix(spec.session_id)) : ""

	switch target {
	case .Claude:
		cfg_json := mcp_build_claude_config_json(exe, sock, spec.session_id, context.temp_allocator)
		fname := fmt.tprintf("claude-mcp%s.json", suffix)
		cfg_path := ""
		if write_files {
			if written, ok := mcp_write_config_file_atomic(dir, fname, cfg_json, allocator); ok {
				cfg_path = written
			}
		} else {
			cfg_path = fmt.aprintf("%s/%s", dir, fname, allocator = allocator)
		}
		if len(cfg_path) > 0 {
			res.config_path = cfg_path
			append(&res.extra_args, strings.clone("--mcp-config", allocator))
			append(&res.extra_args, strings.clone(cfg_path, allocator))
		}

	case .Codex:
		codex_args := mcp_build_codex_override_args(exe, sock, spec.session_id, allocator)
		for a in codex_args {
			append(&res.extra_args, a)
		}
		delete(codex_args)

	case .Agy:
		// `agy` CLI does NOT accept `--mcp-config` (it reads MCP servers from its own config / `agy mcp add`),
		// so expose the generated JSON path strictly via `DIRI_MCP_CONFIG` env without passing invalid CLI flags!
		cfg_json := mcp_build_claude_config_json(exe, sock, spec.session_id, context.temp_allocator)
		fname := fmt.tprintf("agy-mcp%s.json", suffix)
		cfg_path := ""
		if write_files {
			if written, ok := mcp_write_config_file_atomic(dir, fname, cfg_json, allocator); ok {
				cfg_path = written
			}
		} else {
			cfg_path = fmt.aprintf("%s/%s", dir, fname, allocator = allocator)
		}
		if len(cfg_path) > 0 {
			res.config_path = cfg_path
			append(&res.env_vars, Mcp_Env_Pair{strings.clone("DIRI_MCP_CONFIG", allocator), strings.clone(cfg_path, allocator)})
		}

	case .Pi:
		cfg_json := mcp_build_claude_config_json(exe, sock, spec.session_id, context.temp_allocator)
		fname := fmt.tprintf("pi-mcp%s.json", suffix)
		cfg_path := ""
		if write_files {
			if written, ok := mcp_write_config_file_atomic(dir, fname, cfg_json, allocator); ok {
				cfg_path = written
			}
		} else {
			cfg_path = fmt.aprintf("%s/%s", dir, fname, allocator = allocator)
		}
		if len(cfg_path) > 0 {
			res.config_path = cfg_path
			append(&res.env_vars, Mcp_Env_Pair{strings.clone("DIRI_MCP_CONFIG", allocator), strings.clone(cfg_path, allocator)})
			append(&res.env_vars, Mcp_Env_Pair{strings.clone("PI_MCP_CONFIG", allocator), strings.clone(cfg_path, allocator)})
		}

	case .OpenCode:
		oc_json := mcp_build_opencode_config_json(exe, sock, spec.session_id, allocator)
		append(&res.env_vars, Mcp_Env_Pair{strings.clone("OPENCODE_CONFIG_CONTENT", allocator), oc_json})

	case .Cursor, .Generic:
		cfg_json := mcp_build_claude_config_json(exe, sock, spec.session_id, context.temp_allocator)
		fname := fmt.tprintf("diri-mcp%s.json", suffix)
		if write_files {
			if written, ok := mcp_write_config_file_atomic(dir, fname, cfg_json, allocator); ok {
				res.config_path = written
				append(&res.env_vars, Mcp_Env_Pair{strings.clone("DIRI_MCP_CONFIG", allocator), strings.clone(written, allocator)})
			}
		} else {
			cfg_path := fmt.aprintf("%s/%s", dir, fname, allocator = allocator)
			res.config_path = cfg_path
			append(&res.env_vars, Mcp_Env_Pair{strings.clone("DIRI_MCP_CONFIG", allocator), strings.clone(cfg_path, allocator)})
		}
	}

	return res
}

// Appends `res.extra_args` into an Odin `build_provider_argv` `[dynamic]cstring` cleanly
// (before trailing nil sentinel if present).
mcp_inject_append_cstrings :: proc(argv: ^[dynamic]cstring, res: ^Mcp_Inject_Result, allocator := context.temp_allocator) {
	if argv == nil || res == nil || len(res.extra_args) == 0 do return
	had_nil := len(argv) > 0 && argv[len(argv) - 1] == nil
	if had_nil do pop(argv)
	for a in res.extra_args {
		append(argv, strings.clone_to_cstring(a, allocator))
	}
	if had_nil do append(argv, nil)
}

// ── Daemon UDS Socket Bridge Helpers ─────────────────────────────────────────

@(private = "file")
mcp_parse_state_frame :: proc(line: string, out: ^Mcp_State_Snapshot) -> bool {
	trimmed := strings.trim_space(line)
	if len(trimmed) < 2 || trimmed[0] != '{' do return false

	val, err := json.parse(transmute([]u8)trimmed)
	if err != .None do return false
	defer json.destroy_value(val)

	root, is_obj := val.(json.Object)
	if !is_obj do return false
	if json_obj_str(root, "ev", "") != "state" do return false

	sv, has_s := root["state"]
	if !has_s do return false
	sobj, is_so := sv.(json.Object)
	if !is_so do return false

	mcp_state_snapshot_destroy(out)
	if !store_state_parse_obj(sobj, &out.state) do return false

	// Extract optional additive fields (`parent_id`, `kind`) per thread without breaking old daemons
	n := len(out.state.threads)
	resize(&out.parent_ids, n)
	resize(&out.kinds, n)
	if tv, has_t := sobj["threads"]; has_t {
		if tarr, is_ta := tv.(json.Array); is_ta {
			for item, idx in tarr {
				if idx >= n do break
				if tobj, is_to := item.(json.Object); is_to {
					out.parent_ids[idx] = strings.clone(json_obj_str(tobj, "parent_id", ""))
					out.kinds[idx] = strings.clone(json_obj_str(tobj, "kind", "chat"))
				}
			}
		}
	}
	for i in 0 ..< n {
		if len(out.kinds[i]) == 0 {
			out.kinds[i] = strings.clone("chat")
		}
	}
	return true
}

@(private = "file")
mcp_uds_read_line :: proc(fd: i32, rx_buf: ^[dynamic]u8, timeout_ms: i32, allocator := context.temp_allocator) -> (line: string, ok: bool) {
	elapsed: i32 = 0
	tmp: [4096]u8
	for {
		// First check if a complete line is already buffered
		for b, bi in rx_buf {
			if b == '\n' {
				raw := string(rx_buf[:bi])
				if len(raw) > 0 && raw[len(raw) - 1] == '\r' {
					raw = raw[:len(raw) - 1]
				}
				line = strings.clone(raw, allocator)
				if bi + 1 < len(rx_buf) {
					copy(rx_buf[:], rx_buf[bi + 1:])
					resize(rx_buf, len(rx_buf) - (bi + 1))
				} else {
					clear(rx_buf)
				}
				return line, true
			}
		}

		rem := timeout_ms - elapsed
		if rem <= 0 do return "", false
		step := min(rem, i32(100))
		fds := [1]i32{fd}
		ready := [1]u8{0}
		pr := diri_fd_poll(raw_data(fds[:]), 1, step, raw_data(ready[:]))
		if pr <= 0 {
			elapsed += step
			continue
		}
		n := diri_fd_read_nonblock(fd, raw_data(tmp[:]), i32(len(tmp)))
		if n > 0 {
			append(rx_buf, ..tmp[:n])
		} else if n < 0 {
			return "", false
		}
	}
}

mcp_daemon_fetch_state :: proc(sock_path: string, out: ^Mcp_State_Snapshot, timeout_ms: i32 = 2500) -> (ok: bool, err_msg: string) {
	csock := strings.clone_to_cstring(sock_path, context.temp_allocator)
	fd := diri_uds_connect(csock)
	if fd < 0 {
		return false, fmt.tprintf("Cannot connect to Diri daemon socket at %s (is Diri running?)", sock_path)
	}
	defer diri_fd_close(fd)

	_ = daemon_send_line(fd, `{"op":"get_state"}`)

	rx: [dynamic]u8
	defer delete(rx)
	for _ in 0 ..< 16 {
		line, got := mcp_uds_read_line(fd, &rx, timeout_ms, context.temp_allocator)
		if !got do break
		if mcp_parse_state_frame(line, out) {
			return true, ""
		}
	}
	return false, "Timed out waiting for Diri daemon state snapshot"
}

@(private = "file")
mcp_daemon_send_op_and_capture :: proc(
	sock_path: string,
	op_json: string,
	wait_ms: i32 = 450,
	allocator := context.temp_allocator,
) -> (connected: bool, mcp_result_json: string, latest_state: Mcp_State_Snapshot, got_state: bool, err_msg: string) {
	csock := strings.clone_to_cstring(sock_path, context.temp_allocator)
	fd := diri_uds_connect(csock)
	if fd < 0 {
		return false, "", {}, false, fmt.tprintf("Cannot connect to Diri daemon socket at %s", sock_path)
	}
	defer diri_fd_close(fd)

	rx: [dynamic]u8
	defer delete(rx)

	// Drain initial auto-pushed state frame (daemon pushes state immediately on accept!)
	if init_line, got := mcp_uds_read_line(fd, &rx, 250, context.temp_allocator); got {
		if mcp_parse_state_frame(init_line, &latest_state) {
			got_state = true
		}
	}

	if !daemon_send_line(fd, op_json) {
		return false, "", latest_state, got_state, "Failed writing command to Diri daemon socket"
	}

	// Listen briefly for either an explicit `ev:"mcp_result"` or updated `ev:"state"` broadcast
	for _ in 0 ..< 8 {
		line, got := mcp_uds_read_line(fd, &rx, wait_ms, context.temp_allocator)
		if !got do break
		val, perr := json.parse(transmute([]u8)line)
		if perr != .None do continue
		root, is_obj := val.(json.Object)
		ev_name := is_obj ? json_obj_str(root, "ev", "") : ""
		if ev_name == "mcp_result" {
			// Extract raw result line for caller
			json.destroy_value(val)
			return true, strings.clone(line, allocator), latest_state, got_state, ""
		}
		json.destroy_value(val)
		if ev_name == "state" {
			if mcp_parse_state_frame(line, &latest_state) {
				got_state = true
				break
			}
		}
	}

	return true, "", latest_state, got_state, ""
}

// ── MCP Tool Implementations ─────────────────────────────────────────────────

@(private = "file")
mcp_write_session_summary :: proc(sb: ^strings.Builder, snap: ^Mcp_State_Snapshot, idx: int) {
	th := &snap.state.threads[idx]
	pid := idx < len(snap.parent_ids) ? snap.parent_ids[idx] : ""
	kind := idx < len(snap.kinds) && len(snap.kinds[idx]) > 0 ? snap.kinds[idx] : "chat"
	spec := model_spec_by_id(th.model_id)

	strings.write_string(sb, "{\"session_id\":")
	json_write_str(sb, th.id)
	strings.write_string(sb, ",\"kind\":")
	json_write_str(sb, kind)
	strings.write_string(sb, ",\"title\":")
	json_write_str(sb, th.title)
	strings.write_string(sb, ",\"model_id\":")
	json_write_str(sb, len(th.model_id) > 0 ? th.model_id : DEFAULT_MODEL_ID)
	strings.write_string(sb, ",\"model_label\":")
	json_write_str(sb, spec.label)
	strings.write_string(sb, ",\"provider\":")
	json_write_str(sb, provider_name(spec.provider))
	fmt.sbprintf(sb, ",\"group_idx\":%d,\"cwd\":", th.group_idx)
	json_write_str(sb, th.cwd)
	strings.write_string(sb, ",\"parent_session_id\":")
	json_write_str(sb, pid)
	strings.write_string(sb, ",\"running\":")
	strings.write_string(sb, th.running ? "true" : "false")
	strings.write_string(sb, ",\"pinned\":")
	strings.write_string(sb, th.pinned ? "true" : "false")
	strings.write_string(sb, ",\"archived\":")
	strings.write_string(sb, th.archived ? "true" : "false")
	fmt.sbprintf(sb, ",\"message_count\":%d,\"updated_at\":%d", len(th.messages), th.updated_at)
	if len(th.last_error) > 0 {
		strings.write_string(sb, ",\"last_error\":")
		json_write_str(sb, th.last_error)
	}
	strings.write_byte(sb, '}')
}

@(private = "file")
mcp_resolve_group_idx :: proc(snap: ^Mcp_State_Snapshot, args: json.Object, cwd: string) -> int {
	if _, has_gi := args["group_idx"]; has_gi {
		return json_obj_int(args, "group_idx", 0)
	}
	proj := strings.trim_space(json_obj_str(args, "project", ""))
	if len(proj) > 0 {
		for g, gi in snap.state.groups {
			if strings.equal_fold(g.name, proj) || g.path == proj || contains_ci(g.name, proj) {
				return gi
			}
		}
	}
	if len(cwd) > 0 {
		for g, gi in snap.state.groups {
			if len(g.path) > 0 && (cwd == g.path || strings.has_prefix(cwd, g.path)) {
				return gi
			}
		}
	}
	return 0
}

@(private = "file")
mcp_tool_list_sessions :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	ok, err_msg := mcp_daemon_fetch_state(srv.sock_path, &snap)
	if !ok do return strings.clone(err_msg, allocator), true

	include_archived := json_obj_bool(args, "include_archived", false)
	running_only := json_obj_bool(args, "running_only", false)
	proj_filter := strings.trim_space(json_obj_str(args, "project", ""))
	parent_filter := strings.trim_space(json_obj_str(args, "parent_session_id", ""))

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"caller_session_id\":")
	json_write_str(&sb, srv.caller_session_id)

	strings.write_string(&sb, ",\"projects\":[")
	for g, gi in snap.state.groups {
		if gi > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, "{{\"group_idx\":%d,\"name\":", gi)
		json_write_str(&sb, g.name)
		strings.write_string(&sb, ",\"path\":")
		json_write_str(&sb, g.path)
		strings.write_byte(&sb, '}')
	}

	strings.write_string(&sb, "],\"sessions\":[")
	emitted := 0
	for &th, ti in snap.state.threads {
		if !include_archived && th.archived do continue
		if running_only && !th.running do continue
		if len(parent_filter) > 0 {
			pid := ti < len(snap.parent_ids) ? snap.parent_ids[ti] : ""
			if pid != parent_filter do continue
		}
		if len(proj_filter) > 0 {
			matched := false
			if th.group_idx >= 0 && th.group_idx < len(snap.state.groups) {
				g := snap.state.groups[th.group_idx]
				matched = contains_ci(g.name, proj_filter) || contains_ci(g.path, proj_filter)
			}
			if !matched && !contains_ci(th.cwd, proj_filter) do continue
		}
		if emitted > 0 do strings.write_byte(&sb, ',')
		mcp_write_session_summary(&sb, &snap, ti)
		emitted += 1
	}
	fmt.sbprintf(&sb, "],\"count\":%d}", emitted)
	return strings.to_string(sb), false
}

mcp_tool_open_session :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	kind := strings.trim_space(json_obj_str(args, "kind", "chat"))
	if len(kind) == 0 do kind = "chat"
	raw_model := strings.trim_space(json_obj_str(args, "model_id", ""))
	if len(raw_model) == 0 && kind != "chat" && kind != "terminal" && kind != "shell" {
		raw_model = kind
	}
	spec := model_spec_by_id(DEFAULT_MODEL_ID)
	if len(raw_model) > 0 {
		if resolved, matched := mention_resolve_model(raw_model); matched {
			spec = resolved
		} else {
			spec = model_spec_by_id(raw_model)
		}
	}

	cwd := strings.trim_space(json_obj_str(args, "cwd", ""))
	title := strings.trim_space(json_obj_str(args, "title", ""))
	prompt := strings.trim_space(json_obj_str(args, "prompt", ""))
	url := strings.trim_space(json_obj_str(args, "url", ""))
	note_id := strings.trim_space(json_obj_str(args, "note_id", ""))
	split_dir := strings.to_lower(strings.trim_space(json_obj_str(args, "split", "none")), context.temp_allocator)
	if split_dir != "left" && split_dir != "right" && split_dir != "bottom" {
		split_dir = "none"
	}
	if kind == "browser" || kind == "note" {
		parent_sid := srv.caller_session_id
		if _, has_p := args["parent_session_id"]; has_p {
			parent_sid = strings.trim_space(json_obj_str(args, "parent_session_id", ""))
		}
		op_sb: strings.Builder
		strings.builder_init(&op_sb, context.temp_allocator)
		strings.write_string(&op_sb, "{\"op\":\"open_tool_tab\",\"kind\":")
		json_write_str(&op_sb, kind)
		strings.write_string(&op_sb, ",\"url\":")
		json_write_str(&op_sb, url)
		strings.write_string(&op_sb, ",\"note_id\":")
		json_write_str(&op_sb, note_id)
		strings.write_string(&op_sb, ",\"title\":")
		json_write_str(&op_sb, title)
		strings.write_string(&op_sb, ",\"split\":")
		json_write_str(&op_sb, split_dir)
		strings.write_string(&op_sb, ",\"target_session_id\":")
		json_write_str(&op_sb, parent_sid)
		strings.write_byte(&op_sb, '}')
		connected, mcp_res, after_snap, _, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), 400, context.temp_allocator)
		defer mcp_state_snapshot_destroy(&after_snap)
		if !connected do return strings.clone(err_msg, allocator), true
		if len(mcp_res) > 0 do return strings.clone(mcp_res, allocator), false
		out: strings.Builder
		strings.builder_init(&out, allocator)
		strings.write_string(&out, "{\"ok\":true,\"kind\":")
		json_write_str(&out, kind)
		strings.write_string(&out, ",\"url\":")
		json_write_str(&out, url)
		strings.write_string(&out, ",\"note_id\":")
		json_write_str(&out, note_id)
		strings.write_string(&out, ",\"split\":")
		json_write_str(&out, split_dir)
		strings.write_byte(&out, '}')
		return strings.to_string(out), false
	}
	host := strings.trim_space(json_obj_str(args, "host", "")) // mcp_remote.odin
	if msg := mcp_remote_check_host(host, kind); len(msg) > 0 do return strings.clone(msg, allocator), true
	worktree := json_obj_bool(args, "worktree", false)
	branch := strings.trim_space(json_obj_str(args, "branch", ""))
	base := strings.trim_space(json_obj_str(args, "base", ""))

	// Default parent_session_id to caller when hosted inside a Diri session
	parent_sid := srv.caller_session_id
	if _, has_p := args["parent_session_id"]; has_p {
		parent_sid = strings.trim_space(json_obj_str(args, "parent_session_id", ""))
	}

	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	has_snap, _ := mcp_daemon_fetch_state(srv.sock_path, &snap)
	gidx := has_snap ? mcp_resolve_group_idx(&snap, args, cwd) : json_obj_int(args, "group_idx", 0)
	if len(cwd) == 0 && has_snap && gidx >= 0 && gidx < len(snap.state.groups) {
		cwd = snap.state.groups[gidx].path
	}

	// Build structured `open_session` op for Diri 2.0 daemon
	op_sb: strings.Builder
	strings.builder_init(&op_sb, context.temp_allocator)
	strings.write_string(&op_sb, "{\"op\":\"open_session\",\"kind\":")
	json_write_str(&op_sb, kind)
	strings.write_string(&op_sb, ",\"model_id\":")
	json_write_str(&op_sb, spec.id)
	fmt.sbprintf(&op_sb, ",\"group_idx\":%d,\"cwd\":", gidx)
	json_write_str(&op_sb, cwd)
	strings.write_string(&op_sb, ",\"title\":")
	json_write_str(&op_sb, title)
	strings.write_string(&op_sb, ",\"prompt\":")
	json_write_str(&op_sb, prompt)
	strings.write_string(&op_sb, ",\"parent_id\":")
	json_write_str(&op_sb, parent_sid)
	strings.write_string(&op_sb, ",\"split\":")
	json_write_str(&op_sb, split_dir)
	strings.write_string(&op_sb, ",\"worktree\":")
	strings.write_string(&op_sb, worktree ? "true" : "false")
	strings.write_string(&op_sb, ",\"branch\":")
	json_write_str(&op_sb, branch)
	strings.write_string(&op_sb, ",\"base\":")
	json_write_str(&op_sb, base)
	remote_chat_target_write(&op_sb, Remote_Chat_Target{host = host})
	strings.write_byte(&op_sb, '}')

	connected, mcp_res, after_snap, got_after, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), 450, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(err_msg, allocator), true

	if len(mcp_res) > 0 {
		return strings.clone(mcp_res, allocator), false
	}

	// Discover newly created session ID if daemon broadcast updated state (or fallback to `send` for chat prompts)
	created_id := ""
	if got_after && len(after_snap.state.threads) > len(snap.state.threads) {
		created_id = after_snap.state.threads[0].id
	} else if kind == "chat" && len(prompt) > 0 {
		// Graceful compatibility with current daemon `op:"send"` before `open_session` is wired!
		send_sb: strings.Builder
		strings.builder_init(&send_sb, context.temp_allocator)
		strings.write_string(&send_sb, "{\"op\":\"send\",\"thread_id\":\"\",\"group_idx\":")
		fmt.sbprintf(&send_sb, "%d,\"model_id\":", gidx)
		json_write_str(&send_sb, spec.id)
		strings.write_string(&send_sb, ",\"prompt\":")
		json_write_str(&send_sb, prompt)
		strings.write_string(&send_sb, ",\"cwd\":")
		json_write_str(&send_sb, cwd)
		remote_chat_target_write(&send_sb, Remote_Chat_Target{host = host})
		strings.write_byte(&send_sb, '}')
		c2, _, s2, g2, _ := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(send_sb), 450, context.temp_allocator)
		defer mcp_state_snapshot_destroy(&s2)
		if c2 && g2 && len(s2.state.threads) > 0 {
			created_id = s2.state.threads[0].id
		}
	}

	out: strings.Builder
	strings.builder_init(&out, allocator)
	strings.write_string(&out, "{\"ok\":true,\"session_id\":")
	json_write_str(&out, created_id)
	strings.write_string(&out, ",\"kind\":")
	json_write_str(&out, kind)
	strings.write_string(&out, ",\"model_id\":")
	json_write_str(&out, spec.id)
	strings.write_string(&out, ",\"parent_session_id\":")
	json_write_str(&out, parent_sid)
	strings.write_string(&out, ",\"split\":")
	json_write_str(&out, split_dir)
	strings.write_string(&out, ",\"cwd\":")
	json_write_str(&out, cwd)
	strings.write_byte(&out, '}')
	return strings.to_string(out), false
}

@(private = "file")
mcp_tool_close_session :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	sid := strings.trim_space(json_obj_str(args, "session_id", ""))
	if len(sid) == 0 {
		return strings.clone("Missing required argument: session_id", allocator), true
	}
	if len(srv.caller_session_id) > 0 && sid == srv.caller_session_id {
		return strings.clone("diri_close_session cannot terminate the calling session", allocator), true
	}

	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	ok, err_msg := mcp_daemon_fetch_state(srv.sock_path, &snap)
	if !ok do return strings.clone(err_msg, allocator), true

	if store_find_thread(&snap.state, sid) < 0 {
		return fmt.aprintf("No such session: %s", sid, allocator = allocator), true
	}

	op_sb: strings.Builder
	strings.builder_init(&op_sb, context.temp_allocator)
	strings.write_string(&op_sb, "{\"op\":\"delete_thread\",\"thread_id\":")
	json_write_str(&op_sb, sid)
	strings.write_byte(&op_sb, '}')

	connected, _, after_snap, _, send_err := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), 350, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(send_err, allocator), true

	out: strings.Builder
	strings.builder_init(&out, allocator)
	strings.write_string(&out, "{\"ok\":true,\"closed_session_id\":")
	json_write_str(&out, sid)
	strings.write_byte(&out, '}')
	return strings.to_string(out), false
}

@(private = "file")
mcp_tool_split_pane :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	dir := strings.to_lower(strings.trim_space(json_obj_str(args, "direction", "right")), context.temp_allocator)
	if dir != "left" && dir != "right" && dir != "bottom" {
		return fmt.aprintf("Invalid split direction %q (expected \"left\", \"right\", or \"bottom\")", dir, allocator = allocator), true
	}

	sid := strings.trim_space(json_obj_str(args, "session_id", ""))
	target_sid := strings.trim_space(json_obj_str(args, "target_session_id", srv.caller_session_id))
	kind := strings.trim_space(json_obj_str(args, "kind", ""))
	raw_model := strings.trim_space(json_obj_str(args, "model_id", ""))
	cwd := strings.trim_space(json_obj_str(args, "cwd", ""))
	prompt := strings.trim_space(json_obj_str(args, "prompt", ""))

	resolved_model := ""
	if len(raw_model) > 0 {
		if ms, ok := mention_resolve_model(raw_model); ok {
			resolved_model = ms.id
		} else {
			resolved_model = model_spec_by_id(raw_model).id
		}
	}

	op_sb: strings.Builder
	strings.builder_init(&op_sb, context.temp_allocator)
	strings.write_string(&op_sb, "{\"op\":\"split_pane\",\"direction\":")
	json_write_str(&op_sb, dir)
	strings.write_string(&op_sb, ",\"session_id\":")
	json_write_str(&op_sb, sid)
	strings.write_string(&op_sb, ",\"target_session_id\":")
	json_write_str(&op_sb, target_sid)
	strings.write_string(&op_sb, ",\"kind\":")
	json_write_str(&op_sb, kind)
	strings.write_string(&op_sb, ",\"model_id\":")
	json_write_str(&op_sb, resolved_model)
	strings.write_string(&op_sb, ",\"cwd\":")
	json_write_str(&op_sb, cwd)
	strings.write_string(&op_sb, ",\"prompt\":")
	json_write_str(&op_sb, prompt)
	strings.write_string(&op_sb, ",\"parent_id\":")
	json_write_str(&op_sb, srv.caller_session_id)
	strings.write_byte(&op_sb, '}')

	connected, mcp_res, after_snap, _, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), 400, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(err_msg, allocator), true
	if len(mcp_res) > 0 do return strings.clone(mcp_res, allocator), false

	out: strings.Builder
	strings.builder_init(&out, allocator)
	strings.write_string(&out, "{\"ok\":true,\"direction\":")
	json_write_str(&out, dir)
	strings.write_string(&out, ",\"session_id\":")
	json_write_str(&out, sid)
	strings.write_string(&out, ",\"target_session_id\":")
	json_write_str(&out, target_sid)
	strings.write_byte(&out, '}')
	return strings.to_string(out), false
}

@(private = "file")
mcp_tool_send_message :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	sid := strings.trim_space(json_obj_str(args, "session_id", ""))
	prompt := strings.trim_space(json_obj_str(args, "prompt", ""))
	if len(prompt) == 0 {
		// Accept Diri 1.0 `text` alias for `send_prompt`
		prompt = strings.trim_space(json_obj_str(args, "text", ""))
	}
	if len(sid) == 0 do return strings.clone("Missing required argument: session_id", allocator), true
	if len(prompt) == 0 do return strings.clone("Missing required argument: prompt", allocator), true
	if len(srv.caller_session_id) > 0 && sid == srv.caller_session_id {
		return strings.clone("diri_send_message cannot target the calling session", allocator), true
	}

	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	ok, err_msg := mcp_daemon_fetch_state(srv.sock_path, &snap)
	if !ok do return strings.clone(err_msg, allocator), true

	ti := store_find_thread(&snap.state, sid)
	if ti < 0 {
		return fmt.aprintf("No such session: %s", sid, allocator = allocator), true
	}
	th := &snap.state.threads[ti]

	raw_model := strings.trim_space(json_obj_str(args, "model_id", ""))
	model_id := len(th.model_id) > 0 ? th.model_id : DEFAULT_MODEL_ID
	if len(raw_model) > 0 {
		if ms, matched := mention_resolve_model(raw_model); matched {
			model_id = ms.id
		} else {
			model_id = model_spec_by_id(raw_model).id
		}
	}

	post_to_parent := json_obj_bool(args, "post_to_parent", false)
	reply_preview := strings.trim_space(json_obj_str(args, "reply_to_preview", ""))

	op_sb: strings.Builder
	strings.builder_init(&op_sb, context.temp_allocator)
	strings.write_string(&op_sb, "{\"op\":\"send\",\"thread_id\":")
	json_write_str(&op_sb, sid)
	fmt.sbprintf(&op_sb, ",\"group_idx\":%d,\"model_id\":", th.group_idx)
	json_write_str(&op_sb, model_id)
	strings.write_string(&op_sb, ",\"prompt\":")
	json_write_str(&op_sb, prompt)
	strings.write_string(&op_sb, ",\"cwd\":")
	json_write_str(&op_sb, th.cwd)
	if len(srv.caller_session_id) > 0 {
		strings.write_string(&op_sb, ",\"sender_session_id\":")
		json_write_str(&op_sb, srv.caller_session_id)
	}
	if post_to_parent {
		strings.write_string(&op_sb, ",\"post_to_parent\":true")
	}
	if len(reply_preview) > 0 {
		strings.write_string(&op_sb, ",\"reply_to_preview\":")
		json_write_str(&op_sb, reply_preview)
	}
	strings.write_byte(&op_sb, '}')

	connected, _, after_snap, _, send_err := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), 350, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(send_err, allocator), true

	out: strings.Builder
	strings.builder_init(&out, allocator)
	strings.write_string(&out, "{\"ok\":true,\"session_id\":")
	json_write_str(&out, sid)
	strings.write_string(&out, ",\"model_id\":")
	json_write_str(&out, model_id)
	strings.write_string(&out, ",\"sender_session_id\":")
	json_write_str(&out, srv.caller_session_id)
	strings.write_byte(&out, '}')
	return strings.to_string(out), false
}

@(private = "file")
mcp_tool_tag_agent :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	agent_q := strings.trim_space(json_obj_str(args, "agent", ""))
	prompt := strings.trim_space(json_obj_str(args, "prompt", ""))
	if len(agent_q) == 0 do return strings.clone("Missing required argument: agent (e.g. \"@Codex\", \"@Neon\", \"@Opus\")", allocator), true
	if len(prompt) == 0 do return strings.clone("Missing required argument: prompt", allocator), true

	target_spec, matched := mention_resolve_model(agent_q)
	if !matched {
		return fmt.aprintf("Unknown agent or model mention: %s", agent_q, allocator = allocator), true
	}

	parent_sid := strings.trim_space(json_obj_str(args, "parent_session_id", srv.caller_session_id))
	cwd := strings.trim_space(json_obj_str(args, "cwd", ""))
	split_dir := strings.to_lower(strings.trim_space(json_obj_str(args, "split", "none")), context.temp_allocator)
	if split_dir != "left" && split_dir != "right" && split_dir != "bottom" {
		split_dir = "none"
	}
	should_wait := json_obj_bool(args, "wait", false)
	timeout_s := json_obj_f32(args, "timeout_s", 180.0)

	// Look up sender model for iMessage-style reply attribution
	sender_model := ""
	sender_handle := "@User"
	gidx := 0
	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	if has_snap, _ := mcp_daemon_fetch_state(srv.sock_path, &snap); has_snap {
		if len(parent_sid) > 0 {
			if pi := store_find_thread(&snap.state, parent_sid); pi >= 0 {
				pth := &snap.state.threads[pi]
				gidx = pth.group_idx
				if len(cwd) == 0 do cwd = pth.cwd
				sender_model = pth.model_id
				if len(sender_model) > 0 {
					sender_handle = mention_canonical_handle(model_spec_by_id(sender_model), context.temp_allocator)
				}
			}
		}
		if len(cwd) == 0 && gidx >= 0 && gidx < len(snap.state.groups) {
			cwd = snap.state.groups[gidx].path
		}
	}

	target_handle := mention_canonical_handle(target_spec, context.temp_allocator)
	preview := mention_compact_preview(prompt, 96, context.temp_allocator)

	// Send `tag_agent` op to daemon (spawns indented child session + posts inline mention & reply back into parent thread!)
	op_sb: strings.Builder
	strings.builder_init(&op_sb, context.temp_allocator)
	strings.write_string(&op_sb, "{\"op\":\"tag_agent\",\"parent_session_id\":")
	json_write_str(&op_sb, parent_sid)
	strings.write_string(&op_sb, ",\"sender_model_id\":")
	json_write_str(&op_sb, sender_model)
	strings.write_string(&op_sb, ",\"sender_handle\":")
	json_write_str(&op_sb, sender_handle)
	strings.write_string(&op_sb, ",\"target_model_id\":")
	json_write_str(&op_sb, target_spec.id)
	strings.write_string(&op_sb, ",\"target_handle\":")
	json_write_str(&op_sb, target_handle)
	fmt.sbprintf(&op_sb, ",\"group_idx\":%d,\"cwd\":", gidx)
	json_write_str(&op_sb, cwd)
	strings.write_string(&op_sb, ",\"prompt\":")
	json_write_str(&op_sb, prompt)
	strings.write_string(&op_sb, ",\"reply_to_preview\":")
	json_write_str(&op_sb, preview)
	strings.write_string(&op_sb, ",\"split\":")
	json_write_str(&op_sb, split_dir)
	strings.write_byte(&op_sb, '}')

	connected, mcp_res, after_snap, got_after, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), 450, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(err_msg, allocator), true

	child_id := ""
	if len(mcp_res) > 0 {
		val, perr := json.parse(transmute([]u8)mcp_res)
		if perr == .None {
			defer json.destroy_value(val)
			if robj, is_o := val.(json.Object); is_o {
				child_id = strings.clone(json_obj_str(robj, "session_id", ""), context.temp_allocator)
			}
		}
	}
	if len(child_id) == 0 && got_after && len(after_snap.state.threads) > len(snap.state.threads) {
		child_id = after_snap.state.threads[0].id
	}
	// Compatibility fallback: if daemon doesn't implement `tag_agent` yet, spawn child chat via `send`!
	if len(child_id) == 0 {
		tagged_prompt := fmt.tprintf("%s %s", target_handle, prompt)
		fb_sb: strings.Builder
		strings.builder_init(&fb_sb, context.temp_allocator)
		strings.write_string(&fb_sb, "{\"op\":\"send\",\"thread_id\":\"\",\"group_idx\":")
		fmt.sbprintf(&fb_sb, "%d,\"model_id\":", gidx)
		json_write_str(&fb_sb, target_spec.id)
		strings.write_string(&fb_sb, ",\"prompt\":")
		json_write_str(&fb_sb, tagged_prompt)
		strings.write_string(&fb_sb, ",\"cwd\":")
		json_write_str(&fb_sb, cwd)
		strings.write_byte(&fb_sb, '}')
		c2, _, s2, g2, _ := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(fb_sb), 450, context.temp_allocator)
		defer mcp_state_snapshot_destroy(&s2)
		if c2 && g2 && len(s2.state.threads) > 0 {
			child_id = strings.clone(s2.state.threads[0].id, context.temp_allocator)
		}
	}

	if should_wait && len(child_id) > 0 {
		wait_args := make(json.Object, 4, context.temp_allocator)
		wait_args["session_id"] = child_id
		wait_args["timeout_s"] = json.Float(timeout_s)
		return mcp_tool_wait_for_session(srv, wait_args, allocator)
	}

	out: strings.Builder
	strings.builder_init(&out, allocator)
	strings.write_string(&out, "{\"ok\":true,\"child_session_id\":")
	json_write_str(&out, child_id)
	strings.write_string(&out, ",\"parent_session_id\":")
	json_write_str(&out, parent_sid)
	strings.write_string(&out, ",\"target_model_id\":")
	json_write_str(&out, target_spec.id)
	strings.write_string(&out, ",\"target_handle\":")
	json_write_str(&out, target_handle)
	strings.write_string(&out, ",\"sender_handle\":")
	json_write_str(&out, sender_handle)
	strings.write_string(&out, ",\"split\":")
	json_write_str(&out, split_dir)
	strings.write_byte(&out, '}')
	return strings.to_string(out), false
}

@(private = "file")
mcp_latest_assistant_response :: proc(th: ^Store_Thread) -> string {
	for i := len(th.messages) - 1; i >= 0; i -= 1 {
		m := &th.messages[i]
		if !m.from_user && len(m.text) > 0 {
			return m.text
		}
	}
	return ""
}

@(private = "file")
mcp_tool_read_session :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	sid := strings.trim_space(json_obj_str(args, "session_id", ""))
	if len(sid) == 0 do return strings.clone("Missing required argument: session_id", allocator), true

	last_n := clamp(json_obj_int(args, "last_n", 10), 1, 100)
	include_steps := json_obj_bool(args, "include_steps", false)
	max_chars := clamp(json_obj_int(args, "max_chars", 16000), 256, 131072)

	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	ok, err_msg := mcp_daemon_fetch_state(srv.sock_path, &snap)
	if !ok do return strings.clone(err_msg, allocator), true

	ti := store_find_thread(&snap.state, sid)
	if ti < 0 {
		return fmt.aprintf("No such session: %s", sid, allocator = allocator), true
	}
	th := &snap.state.threads[ti]
	pid := ti < len(snap.parent_ids) ? snap.parent_ids[ti] : ""
	latest := mcp_latest_assistant_response(th)
	if len(latest) > max_chars {
		latest = latest[len(latest) - max_chars:]
	}

	start_idx := max(0, len(th.messages) - last_n)
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"session_id\":")
	json_write_str(&sb, th.id)
	strings.write_string(&sb, ",\"title\":")
	json_write_str(&sb, th.title)
	strings.write_string(&sb, ",\"model_id\":")
	json_write_str(&sb, th.model_id)
	strings.write_string(&sb, ",\"cwd\":")
	json_write_str(&sb, th.cwd)
	strings.write_string(&sb, ",\"parent_session_id\":")
	json_write_str(&sb, pid)
	strings.write_string(&sb, ",\"running\":")
	strings.write_string(&sb, th.running ? "true" : "false")
	strings.write_string(&sb, ",\"last_error\":")
	json_write_str(&sb, th.last_error)
	strings.write_string(&sb, ",\"latest_response\":")
	json_write_str(&sb, latest)
	fmt.sbprintf(&sb, ",\"total_messages\":%d,\"messages\":[", len(th.messages))

	budget := max_chars
	emitted := 0
	for i in start_idx ..< len(th.messages) {
		m := &th.messages[i]
		txt := m.text
		if len(txt) > budget {
			if budget <= 0 do break
			txt = txt[:budget]
		}
		budget -= len(txt)
		if emitted > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, "{{\"index\":%d,\"role\":", i)
		json_write_str(&sb, m.from_user ? "user" : "assistant")
		strings.write_string(&sb, ",\"model_id\":")
		json_write_str(&sb, m.model_id)
		strings.write_string(&sb, ",\"text\":")
		json_write_str(&sb, txt)
		if include_steps {
			strings.write_string(&sb, ",\"steps\":[")
			first_st := true
			for st0 in m.steps {
				st := subagent_step_plain(st0)
				if len(st) == 0 do continue
				if !first_st do strings.write_byte(&sb, ',')
				first_st = false
				json_write_str(&sb, st)
			}
			strings.write_byte(&sb, ']')
		}
		strings.write_byte(&sb, '}')
		emitted += 1
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb), false
}

@(private = "file")
mcp_format_wait_result :: proc(th: ^Store_Thread, settled, timed_out: bool, allocator: mem.Allocator) -> string {
	latest := mcp_latest_assistant_response(th)
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"session_id\":")
	json_write_str(&sb, th.id)
	strings.write_string(&sb, ",\"settled\":")
	strings.write_string(&sb, settled ? "true" : "false")
	strings.write_string(&sb, ",\"timed_out\":")
	strings.write_string(&sb, timed_out ? "true" : "false")
	strings.write_string(&sb, ",\"running\":")
	strings.write_string(&sb, th.running ? "true" : "false")
	strings.write_string(&sb, ",\"title\":")
	json_write_str(&sb, th.title)
	strings.write_string(&sb, ",\"model_id\":")
	json_write_str(&sb, th.model_id)
	strings.write_string(&sb, ",\"error\":")
	json_write_str(&sb, th.last_error)
	fmt.sbprintf(&sb, ",\"message_count\":%d,\"response\":", len(th.messages))
	json_write_str(&sb, latest)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
mcp_tool_wait_for_session :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	sid := strings.trim_space(json_obj_str(args, "session_id", ""))
	if len(sid) == 0 do return strings.clone("Missing required argument: session_id", allocator), true

	timeout_s := clamp(json_obj_f32(args, "timeout_s", 300.0), 0.1, 1800.0)
	poll_ms := clamp(i32(json_obj_int(args, "poll_ms", 120)), 25, 1000)
	budget_ms := i64(timeout_s * 1000.0)

	csock := strings.clone_to_cstring(srv.sock_path, context.temp_allocator)
	fd := diri_uds_connect(csock)
	if fd < 0 {
		return fmt.aprintf("Cannot connect to Diri daemon socket at %s", srv.sock_path, allocator = allocator), true
	}
	defer diri_fd_close(fd)

	_ = daemon_send_line(fd, `{"op":"get_state"}`)

	rx: [dynamic]u8
	defer delete(rx)

	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	has_snap := false

	elapsed_ms: i64 = 0
	last_refresh_ms: i64 = 0
	for elapsed_ms <= budget_ms {
		line, got := mcp_uds_read_line(fd, &rx, poll_ms, context.temp_allocator)
		if got {
			val, perr := json.parse(transmute([]u8)line)
			if perr == .None {
				root, is_obj := val.(json.Object)
				ev_name := is_obj ? json_obj_str(root, "ev", "") : ""
				ev_tid := is_obj ? json_obj_str(root, "thread_id", "") : ""
				json.destroy_value(val)

				if ev_name == "state" {
					if mcp_parse_state_frame(line, &snap) {
						has_snap = true
						ti := store_find_thread(&snap.state, sid)
						if ti < 0 {
							return fmt.aprintf("Session %s no longer exists", sid, allocator = allocator), true
						}
						if !snap.state.threads[ti].running {
							return mcp_format_wait_result(&snap.state.threads[ti], true, false, allocator), false
						}
					}
				} else if ev_name == "done" && ev_tid == sid {
					// Request fresh state snapshot so response text & final error are complete!
					_ = daemon_send_line(fd, `{"op":"get_state"}`)
				}
			}
			continue
		}

		elapsed_ms += i64(poll_ms)
		// Periodically refresh state every 1.5s as a safety net against missed events
		if elapsed_ms - last_refresh_ms >= 1500 {
			last_refresh_ms = elapsed_ms
			_ = daemon_send_line(fd, `{"op":"get_state"}`)
		}
	}

	if has_snap {
		if ti := store_find_thread(&snap.state, sid); ti >= 0 {
			th := &snap.state.threads[ti]
			return mcp_format_wait_result(th, !th.running, th.running, allocator), false
		}
	}
	return fmt.aprintf("Timed out waiting for session %s after %.1fs", sid, timeout_s, allocator = allocator), true
}

@(private = "file")
mcp_tool_whoami :: proc(srv: ^Mcp_Server, allocator: mem.Allocator) -> (string, bool) {
	if len(srv.caller_session_id) == 0 {
		return strings.clone(`{"hosted":false,"note":"DIRI_SESSION_ID is unset; running outside a hosted Diri session."}`, allocator), false
	}
	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	ok, err_msg := mcp_daemon_fetch_state(srv.sock_path, &snap)
	if !ok do return strings.clone(err_msg, allocator), true

	ti := store_find_thread(&snap.state, srv.caller_session_id)
	if ti < 0 {
		return fmt.aprintf("Calling session %s not found in daemon state", srv.caller_session_id, allocator = allocator), true
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"hosted\":true,\"session\":")
	mcp_write_session_summary(&sb, &snap, ti)
	strings.write_string(&sb, ",\"children\":[")
	c_count := 0
	for _, idx in snap.state.threads {
		if idx < len(snap.parent_ids) && snap.parent_ids[idx] == srv.caller_session_id {
			if c_count > 0 do strings.write_byte(&sb, ',')
			mcp_write_session_summary(&sb, &snap, idx)
			c_count += 1
		}
	}
	fmt.sbprintf(&sb, "],\"child_count\":%d}", c_count)
	return strings.to_string(sb), false
}

@(private = "file")
mcp_tool_list_children :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	parent_sid := strings.trim_space(json_obj_str(args, "parent_session_id", srv.caller_session_id))
	if len(parent_sid) == 0 {
		return strings.clone("Missing parent_session_id (and DIRI_SESSION_ID is unset)", allocator), true
	}
	include_archived := json_obj_bool(args, "include_archived", false)

	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	ok, err_msg := mcp_daemon_fetch_state(srv.sock_path, &snap)
	if !ok do return strings.clone(err_msg, allocator), true

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"parent_session_id\":")
	json_write_str(&sb, parent_sid)
	strings.write_string(&sb, ",\"children\":[")
	cnt := 0
	for &th, idx in snap.state.threads {
		if !include_archived && th.archived do continue
		if idx < len(snap.parent_ids) && snap.parent_ids[idx] == parent_sid {
			if cnt > 0 do strings.write_byte(&sb, ',')
			mcp_write_session_summary(&sb, &snap, idx)
			cnt += 1
		}
	}
	fmt.sbprintf(&sb, "],\"count\":%d}", cnt)
	return strings.to_string(sb), false
}

@(private = "file")
mcp_tool_report_to_parent :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	summary := strings.trim_space(json_obj_str(args, "summary", ""))
	if len(summary) == 0 do return strings.clone("Missing required argument: summary", allocator), true
	status := strings.trim_space(json_obj_str(args, "status", "done"))
	if status != "update" && status != "done" && status != "blocked" && status != "failed" {
		return fmt.aprintf("Invalid status %q (expected update, done, blocked, or failed)", status, allocator = allocator), true
	}
	details := strings.trim_space(json_obj_str(args, "details", ""))
	parent_sid := strings.trim_space(json_obj_str(args, "parent_session_id", ""))

	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	ok, err_msg := mcp_daemon_fetch_state(srv.sock_path, &snap)
	if !ok do return strings.clone(err_msg, allocator), true

	sender_model := ""
	if len(srv.caller_session_id) > 0 {
		if ci := store_find_thread(&snap.state, srv.caller_session_id); ci >= 0 {
			sender_model = snap.state.threads[ci].model_id
			if len(parent_sid) == 0 && ci < len(snap.parent_ids) {
				parent_sid = snap.parent_ids[ci]
			}
		}
	}
	if len(parent_sid) == 0 {
		return strings.clone("Cannot determine parent_session_id for report_to_parent", allocator), true
	}

	op_sb: strings.Builder
	strings.builder_init(&op_sb, context.temp_allocator)
	strings.write_string(&op_sb, "{\"op\":\"report_to_parent\",\"parent_session_id\":")
	json_write_str(&op_sb, parent_sid)
	strings.write_string(&op_sb, ",\"child_session_id\":")
	json_write_str(&op_sb, srv.caller_session_id)
	strings.write_string(&op_sb, ",\"sender_model_id\":")
	json_write_str(&op_sb, sender_model)
	strings.write_string(&op_sb, ",\"status\":")
	json_write_str(&op_sb, status)
	strings.write_string(&op_sb, ",\"summary\":")
	json_write_str(&op_sb, summary)
	strings.write_string(&op_sb, ",\"details\":")
	json_write_str(&op_sb, details)
	strings.write_byte(&op_sb, '}')

	connected, _, after_snap, _, send_err := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), 350, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(send_err, allocator), true

	out: strings.Builder
	strings.builder_init(&out, allocator)
	strings.write_string(&out, "{\"ok\":true,\"parent_session_id\":")
	json_write_str(&out, parent_sid)
	strings.write_string(&out, ",\"status\":")
	json_write_str(&out, status)
	strings.write_byte(&out, '}')
	return strings.to_string(out), false
}

@(private = "file")
mcp_tool_open_browser :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	url := strings.trim_space(json_obj_str(args, "url", ""))
	// No URL: the tab opens on the new-tab page (browser_newtab.odin), never a guessed port.
	title := strings.trim_space(json_obj_str(args, "title", ""))
	split_dir := strings.to_lower(strings.trim_space(json_obj_str(args, "split", "right")), context.temp_allocator)
	if split_dir != "left" && split_dir != "right" && split_dir != "bottom" && split_dir != "none" {
		split_dir = "right"
	}
	target_sid := strings.trim_space(json_obj_str(args, "target_session_id", srv.caller_session_id))

	op_sb: strings.Builder
	strings.builder_init(&op_sb, context.temp_allocator)
	strings.write_string(&op_sb, "{\"op\":\"open_tool_tab\",\"kind\":\"browser\",\"url\":")
	json_write_str(&op_sb, url)
	strings.write_string(&op_sb, ",\"note_id\":\"\",\"title\":")
	json_write_str(&op_sb, title)
	strings.write_string(&op_sb, ",\"split\":")
	json_write_str(&op_sb, split_dir)
	strings.write_string(&op_sb, ",\"target_session_id\":")
	json_write_str(&op_sb, target_sid)
	strings.write_byte(&op_sb, '}')

	connected, mcp_res, after_snap, _, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), 400, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(err_msg, allocator), true
	if len(mcp_res) > 0 do return strings.clone(mcp_res, allocator), false

	out: strings.Builder
	strings.builder_init(&out, allocator)
	strings.write_string(&out, "{\"ok\":true,\"kind\":\"browser\",\"url\":")
	json_write_str(&out, url)
	strings.write_string(&out, ",\"split\":")
	json_write_str(&out, split_dir)
	strings.write_byte(&out, '}')
	return strings.to_string(out), false
}

@(private = "file")
mcp_notes_resolve_editor_label :: proc(srv: ^Mcp_Server, allocator := context.temp_allocator) -> string {
	if len(srv.caller_session_id) > 0 {
		return fmt.aprintf("agent:%s", srv.caller_session_id, allocator = allocator)
	}
	return strings.clone("agent", allocator)
}

@(private = "file")
mcp_notes_append_json_blocks :: proc(doc: ^Note_Doc, arr: json.Array, insert_at: int) -> int {
	pos := clamp(insert_at, 0, len(doc.blocks))
	added := 0
	for item in arr {
		bobj, is_o := item.(json.Object)
		if !is_o do continue
		type_s := json_obj_str(bobj, "type", json_obj_str(bobj, "kind", "paragraph"))
		bk, ok_k := note_block_kind_from_name(type_s)
		if !ok_k do bk = .Paragraph
		txt := json_obj_str(bobj, "text", "")
		detail := json_obj_str(bobj, "detail", "")
		lang := json_obj_str(bobj, "lang", "")
		icon := json_obj_str(bobj, "icon", "")
		checked := json_obj_bool(bobj, "checked", false)
		indent := clamp(json_obj_int(bobj, "indent", 0), 0, 6)
		_ = note_insert_block(doc, pos, bk, txt, lang, icon, checked, indent, detail)
		pos += 1
		added += 1
	}
	return added
}

@(private = "file")
mcp_notes_notify_open_tab :: proc(srv: ^Mcp_Server, note_id, title, split_dir, target_sid: string) {
	if split_dir == "none" || len(split_dir) == 0 do return
	if len(srv.sock_path) == 0 do return
	op_sb: strings.Builder
	strings.builder_init(&op_sb, context.temp_allocator)
	strings.write_string(&op_sb, "{\"op\":\"open_tool_tab\",\"kind\":\"note\",\"url\":\"\",\"note_id\":")
	json_write_str(&op_sb, note_id)
	strings.write_string(&op_sb, ",\"title\":")
	json_write_str(&op_sb, title)
	strings.write_string(&op_sb, ",\"split\":")
	json_write_str(&op_sb, split_dir)
	strings.write_string(&op_sb, ",\"target_session_id\":")
	json_write_str(&op_sb, target_sid)
	strings.write_byte(&op_sb, '}')
	_, _, snap, _, _ := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), 250, context.temp_allocator)
	mcp_state_snapshot_destroy(&snap)
}

@(private = "file")
mcp_tool_notes_list :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	_ = srv
	dir := strings.trim_space(json_obj_str(args, "notes_dir", ""))
	proj := strings.trim_space(json_obj_str(args, "project_path", ""))
	sums := notes_list_summaries(dir, context.temp_allocator)
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"notes\":[")
	cnt := 0
	for s in sums {
		if len(proj) > 0 && !contains_ci(s.project_path, proj) && !contains_ci(s.title, proj) do continue
		if cnt > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, "{\"id\":")
		json_write_str(&sb, s.id)
		strings.write_string(&sb, ",\"title\":")
		json_write_str(&sb, s.title)
		strings.write_string(&sb, ",\"icon\":")
		json_write_str(&sb, s.icon)
		strings.write_string(&sb, ",\"project_path\":")
		json_write_str(&sb, s.project_path)
		strings.write_string(&sb, ",\"last_editor\":")
		json_write_str(&sb, s.last_editor)
		fmt.sbprintf(&sb, ",\"updated_at\":%d,\"block_count\":%d}", s.updated_at, s.block_count)
		cnt += 1
	}
	fmt.sbprintf(&sb, "],\"count\":%d}", cnt)
	return strings.to_string(sb), false
}

@(private = "file")
mcp_tool_notes_read :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	_ = srv
	nid := strings.trim_space(json_obj_str(args, "note_id", ""))
	if len(nid) == 0 do return strings.clone("Missing required argument: note_id", allocator), true
	dir := strings.trim_space(json_obj_str(args, "notes_dir", ""))

	doc: Note_Doc
	defer note_doc_destroy(&doc)
	if !note_doc_load(nid, &doc, dir) {
		return fmt.aprintf("Note not found: %s", nid, allocator = allocator), true
	}
	md := note_doc_to_markdown(&doc, context.temp_allocator)

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"note\":")
	note_doc_to_json(&sb, &doc)
	strings.write_string(&sb, ",\"markdown\":")
	json_write_str(&sb, md)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb), false
}

@(private = "file")
mcp_tool_notes_create :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	title := strings.trim_space(json_obj_str(args, "title", ""))
	if len(title) == 0 do title = "Untitled note"
	icon := strings.trim_space(json_obj_str(args, "icon", ""))
	project_path := strings.trim_space(json_obj_str(args, "project_path", ""))
	md := json_obj_str(args, "markdown", "")
	dir := strings.trim_space(json_obj_str(args, "notes_dir", ""))
	open_split := strings.to_lower(strings.trim_space(json_obj_str(args, "open_in_split", "right")), context.temp_allocator)
	if open_split != "none" && open_split != "left" && open_split != "right" && open_split != "bottom" && open_split != "tab" {
		open_split = "right"
	}

	nid := strings.trim_space(json_obj_str(args, "note_id", ""))
	if len(nid) == 0 {
		nid = fmt.tprintf("note-%d-%d", diri_now_unix(), len(title) + len(md))
	}

	doc: Note_Doc
	defer note_doc_destroy(&doc)
	note_doc_init(&doc, nid, title, project_path)
	if len(icon) > 0 {
		delete(doc.icon)
		doc.icon = strings.clone(icon)
	}
	delete(doc.last_editor)
	doc.last_editor = strings.clone(mcp_notes_resolve_editor_label(srv))

	if len(strings.trim_space(md)) > 0 {
		note_doc_from_markdown(&doc, md)
	}
	if bv, has_b := args["blocks"]; has_b {
		if barr, is_a := bv.(json.Array); is_a && len(barr) > 0 {
			if len(strings.trim_space(md)) == 0 && len(doc.blocks) == 1 && doc.blocks[0].kind == .Paragraph && len(doc.blocks[0].text) == 0 {
				note_block_destroy(&doc.blocks[0])
				clear(&doc.blocks)
			}
			_ = mcp_notes_append_json_blocks(&doc, barr, len(doc.blocks))
		}
	}

	if !note_doc_save(&doc, dir) {
		return strings.clone("Failed to save note to disk", allocator), true
	}
	if len(dir) == 0 && open_split != "none" {
		mcp_notes_notify_open_tab(srv, doc.id, doc.title, open_split == "tab" ? "none" : open_split, srv.caller_session_id)
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"ok\":true,\"note_id\":")
	json_write_str(&sb, doc.id)
	strings.write_string(&sb, ",\"title\":")
	json_write_str(&sb, doc.title)
	fmt.sbprintf(&sb, ",\"version\":%d,\"block_count\":%d}", doc.version, len(doc.blocks))
	return strings.to_string(sb), false
}

@(private = "file")
mcp_tool_notes_append :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	nid := strings.trim_space(json_obj_str(args, "note_id", ""))
	if len(nid) == 0 do return strings.clone("Missing required argument: note_id", allocator), true
	dir := strings.trim_space(json_obj_str(args, "notes_dir", ""))
	after_id := strings.trim_space(json_obj_str(args, "after_block_id", ""))
	md := json_obj_str(args, "markdown", "")

	doc: Note_Doc
	defer note_doc_destroy(&doc)
	if !note_doc_load(nid, &doc, dir) {
		return fmt.aprintf("Note not found: %s", nid, allocator = allocator), true
	}

	insert_at := len(doc.blocks)
	if len(after_id) > 0 {
		if idx := note_find_block(&doc, after_id); idx >= 0 {
			insert_at = idx + 1
		}
	}

	added := 0
	if len(strings.trim_space(md)) > 0 {
		tmp: Note_Doc
		defer note_doc_destroy(&tmp)
		note_doc_init(&tmp, "tmp", "", "")
		note_doc_from_markdown(&tmp, md)
		for b in tmp.blocks {
			_ = note_insert_block(&doc, insert_at, b.kind, b.text, b.lang, b.icon, b.checked, b.indent, b.detail)
			insert_at += 1
			added += 1
		}
	}
	if bv, has_b := args["blocks"]; has_b {
		if barr, is_a := bv.(json.Array); is_a {
			added += mcp_notes_append_json_blocks(&doc, barr, insert_at)
		}
	}

	delete(doc.last_editor)
	doc.last_editor = strings.clone(mcp_notes_resolve_editor_label(srv))
	if !note_doc_save(&doc, dir) {
		return strings.clone("Failed to save note", allocator), true
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"ok\":true,\"note_id\":")
	json_write_str(&sb, doc.id)
	fmt.sbprintf(&sb, ",\"added\":%d,\"version\":%d,\"block_count\":%d}", added, doc.version, len(doc.blocks))
	return strings.to_string(sb), false
}

@(private = "file")
mcp_tool_notes_update_block :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	nid := strings.trim_space(json_obj_str(args, "note_id", ""))
	bid := strings.trim_space(json_obj_str(args, "block_id", ""))
	if len(nid) == 0 do return strings.clone("Missing required argument: note_id", allocator), true
	if len(bid) == 0 do return strings.clone("Missing required argument: block_id", allocator), true
	dir := strings.trim_space(json_obj_str(args, "notes_dir", ""))

	doc: Note_Doc
	defer note_doc_destroy(&doc)
	if !note_doc_load(nid, &doc, dir) {
		return fmt.aprintf("Note not found: %s", nid, allocator = allocator), true
	}

	has_kind := false
	kind := Note_Block_Kind.Paragraph
	if tv, ok := args["type"]; ok {
		if ts, is_s := tv.(json.String); is_s && len(ts) > 0 {
			if parsed, ok_k := note_block_kind_from_name(ts); ok_k {
				has_kind = true
				kind = parsed
			}
		}
	}
	_, has_text := args["text"]
	_, has_checked := args["checked"]
	_, has_lang := args["lang"]
	_, has_detail := args["detail"]
	_, has_icon := args["icon"]

	if !note_update_block(
		&doc,
		bid,
		has_kind, kind,
		has_text, json_obj_str(args, "text", ""),
		has_checked, json_obj_bool(args, "checked", false),
		has_lang, json_obj_str(args, "lang", ""),
		has_detail, json_obj_str(args, "detail", ""),
		has_icon, json_obj_str(args, "icon", ""),
	) {
		return fmt.aprintf("Block not found: %s", bid, allocator = allocator), true
	}

	if tv, ok_t := args["title"]; ok_t {
		if ts, is_s := tv.(json.String); is_s && len(strings.trim_space(ts)) > 0 {
			delete(doc.title)
			doc.title = strings.clone(strings.trim_space(ts))
		}
	}

	delete(doc.last_editor)
	doc.last_editor = strings.clone(mcp_notes_resolve_editor_label(srv))
	if !note_doc_save(&doc, dir) {
		return strings.clone("Failed to save note", allocator), true
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"ok\":true,\"note_id\":")
	json_write_str(&sb, doc.id)
	strings.write_string(&sb, ",\"block_id\":")
	json_write_str(&sb, bid)
	fmt.sbprintf(&sb, ",\"version\":%d}", doc.version)
	return strings.to_string(sb), false
}

@(private = "file")
mcp_tool_notes_delete_block :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	nid := strings.trim_space(json_obj_str(args, "note_id", ""))
	bid := strings.trim_space(json_obj_str(args, "block_id", ""))
	if len(nid) == 0 do return strings.clone("Missing required argument: note_id", allocator), true
	if len(bid) == 0 do return strings.clone("Missing required argument: block_id", allocator), true
	dir := strings.trim_space(json_obj_str(args, "notes_dir", ""))

	doc: Note_Doc
	defer note_doc_destroy(&doc)
	if !note_doc_load(nid, &doc, dir) {
		return fmt.aprintf("Note not found: %s", nid, allocator = allocator), true
	}
	if !note_delete_block(&doc, bid) {
		return fmt.aprintf("Block not found: %s", bid, allocator = allocator), true
	}

	delete(doc.last_editor)
	doc.last_editor = strings.clone(mcp_notes_resolve_editor_label(srv))
	if !note_doc_save(&doc, dir) {
		return strings.clone("Failed to save note", allocator), true
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"ok\":true,\"note_id\":")
	json_write_str(&sb, doc.id)
	strings.write_string(&sb, ",\"deleted_block_id\":")
	json_write_str(&sb, bid)
	fmt.sbprintf(&sb, ",\"version\":%d,\"block_count\":%d}", doc.version, len(doc.blocks))
	return strings.to_string(sb), false
}

@(private = "file")
mcp_tool_notes_replace :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	nid := strings.trim_space(json_obj_str(args, "note_id", ""))
	if len(nid) == 0 do return strings.clone("Missing required argument: note_id", allocator), true
	dir := strings.trim_space(json_obj_str(args, "notes_dir", ""))
	md := json_obj_str(args, "markdown", "")

	doc: Note_Doc
	defer note_doc_destroy(&doc)
	if !note_doc_load(nid, &doc, dir) {
		return fmt.aprintf("Note not found: %s", nid, allocator = allocator), true
	}
	if tv, ok_t := args["title"]; ok_t {
		if ts, is_s := tv.(json.String); is_s && len(strings.trim_space(ts)) > 0 {
			delete(doc.title)
			doc.title = strings.clone(strings.trim_space(ts))
		}
	}
	note_doc_from_markdown(&doc, md)
	delete(doc.last_editor)
	doc.last_editor = strings.clone(mcp_notes_resolve_editor_label(srv))
	if !note_doc_save(&doc, dir) {
		return strings.clone("Failed to save note", allocator), true
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"ok\":true,\"note_id\":")
	json_write_str(&sb, doc.id)
	fmt.sbprintf(&sb, ",\"version\":%d,\"block_count\":%d}", doc.version, len(doc.blocks))
	return strings.to_string(sb), false
}

// ── Reactive Event Engine MCP Tools (`diri_events_*`) ────────────────────────

@(private = "file")
mcp_events_call_daemon :: proc(srv: ^Mcp_Server, op_json: string, allocator: mem.Allocator) -> (string, bool) {
	if srv.direct_daemon != nil {
		// In-process deterministic execution for unit tests (captures exact daemon JSON response)
		d := srv.direct_daemon
		val, err := json.parse(transmute([]u8)op_json, allocator = context.temp_allocator)
		if err != .None do return strings.clone("Invalid op JSON", allocator), true
		obj, is_o := val.(json.Object)
		if !is_o do return strings.clone("Invalid op object", allocator), true
		op := json_obj_str(obj, "op", "")
		switch op {
		case "events_state":
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			strings.write_string(&sb, "{\"ev\":\"mcp_result\",\"events\":")
			events_build_state_payload_json(&d.events, &sb)
			strings.write_byte(&sb, '}')
			return strings.to_string(sb), false
		case "events_reply":
			tid := strings.trim_space(json_obj_str(obj, "thread_id", ""))
			src_n := strings.trim_space(json_obj_str(obj, "source_name", ""))
			akind := strings.trim_space(json_obj_str(obj, "action_kind", "webhook_post"))
			tlabel := strings.trim_space(json_obj_str(obj, "target_label", ""))
			ch_url := strings.trim_space(json_obj_str(obj, "channel_or_url", ""))
			ref := strings.trim_space(json_obj_str(obj, "thread_ts_or_ref", ""))
			draft := json_obj_str(obj, "draft_text", json_obj_str(obj, "text", ""))
			res_j, ok_r := events_request_reply(d, tid, src_n, akind, tlabel, ch_url, ref, draft, allocator)
			return res_j, !ok_r
		case:
			daemon_handle_client_line(d, -1, op_json)
			return strings.clone(`{"ok":true}`, allocator), false
		}
	}

	connected, mcp_res, after_snap, _, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, op_json, 600, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(err_msg, allocator), true
	if len(mcp_res) > 0 do return strings.clone(mcp_res, allocator), false
	return strings.clone(`{"ok":true}`, allocator), false
}

@(private = "file")
mcp_tool_events_list_sources :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	_ = args
	raw, is_err := mcp_events_call_daemon(srv, `{"op":"events_state","mcp":true}`, context.temp_allocator)
	if is_err do return strings.clone(raw, allocator), true
	val, perr := json.parse(transmute([]u8)raw)
	if perr != .None do return strings.clone(raw, allocator), false
	defer json.destroy_value(val)
	root, is_o := val.(json.Object)
	if !is_o do return strings.clone(raw, allocator), false
	evv, has_e := root["events"]
	if !has_e do return strings.clone(raw, allocator), false
	eobj, is_eo := evv.(json.Object)
	if !is_eo do return strings.clone(raw, allocator), false

	snap: Events_Client_Snapshot
	defer events_client_snapshot_destroy(&snap)
	_ = events_client_snapshot_parse_obj(eobj, &snap)

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"webhook_url\":")
	json_write_str(&sb, snap.webhook_url)
	fmt.sbprintf(&sb, ",\"webhook_running\":%s,\"slack_status\":%d,\"sources\":[", snap.webhook_running ? "true" : "false", snap.slack_status)
	for &s, i in snap.sources {
		if i > 0 do strings.write_byte(&sb, ',')
		event_source_write_json(&sb, &s, true)
	}
	fmt.sbprintf(&sb, "],\"count\":%d}", len(snap.sources))
	return strings.to_string(sb), false
}

@(private = "file")
mcp_tool_events_list_routes :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	_ = args
	raw, is_err := mcp_events_call_daemon(srv, `{"op":"events_state","mcp":true}`, context.temp_allocator)
	if is_err do return strings.clone(raw, allocator), true
	val, perr := json.parse(transmute([]u8)raw)
	if perr != .None do return strings.clone(raw, allocator), false
	defer json.destroy_value(val)
	root, is_o := val.(json.Object)
	if !is_o do return strings.clone(raw, allocator), false
	evv, has_e := root["events"]
	if !has_e do return strings.clone(raw, allocator), false
	eobj, is_eo := evv.(json.Object)
	if !is_eo do return strings.clone(raw, allocator), false

	snap: Events_Client_Snapshot
	defer events_client_snapshot_destroy(&snap)
	_ = events_client_snapshot_parse_obj(eobj, &snap)

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"routes\":[")
	for &r, i in snap.routes {
		if i > 0 do strings.write_byte(&sb, ',')
		event_route_write_json(&sb, &r)
	}
	fmt.sbprintf(&sb, "],\"count\":%d}", len(snap.routes))
	return strings.to_string(sb), false
}

@(private = "file")
mcp_tool_events_add_route :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	rt := event_route_from_json(args)
	defer event_route_destroy(&rt)
	if len(strings.trim_space(rt.name)) == 0 {
		return strings.clone("Missing required argument: name", allocator), true
	}
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_upsert_route\",\"route\":")
	event_route_write_json(&sb, &rt)
	strings.write_byte(&sb, '}')
	return mcp_events_call_daemon(srv, strings.to_string(sb), allocator)
}

@(private = "file")
mcp_tool_events_remove_route :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	rid := strings.trim_space(json_obj_str(args, "route_id", json_obj_str(args, "id", "")))
	if len(rid) == 0 do return strings.clone("Missing required argument: route_id", allocator), true
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_delete_route\",\"id\":")
	json_write_str(&sb, rid)
	strings.write_byte(&sb, '}')
	return mcp_events_call_daemon(srv, strings.to_string(sb), allocator)
}

@(private = "file")
mcp_tool_events_log :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	limit := clamp(json_obj_int(args, "limit", 30), 1, 200)
	src_filter := strings.trim_space(json_obj_str(args, "source", ""))
	outcome_filter := strings.trim_space(json_obj_str(args, "outcome", ""))

	raw, is_err := mcp_events_call_daemon(srv, `{"op":"events_state","mcp":true}`, context.temp_allocator)
	if is_err do return strings.clone(raw, allocator), true
	val, perr := json.parse(transmute([]u8)raw)
	if perr != .None do return strings.clone(raw, allocator), false
	defer json.destroy_value(val)
	root, is_o := val.(json.Object)
	if !is_o do return strings.clone(raw, allocator), false
	evv, has_e := root["events"]
	if !has_e do return strings.clone(raw, allocator), false
	eobj, is_eo := evv.(json.Object)
	if !is_eo do return strings.clone(raw, allocator), false

	snap: Events_Client_Snapshot
	defer events_client_snapshot_destroy(&snap)
	_ = events_client_snapshot_parse_obj(eobj, &snap)

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"entries\":[")
	cnt := 0
	for &e in snap.log {
		if cnt >= limit do break
		if len(src_filter) > 0 && e.source != src_filter do continue
		if len(outcome_filter) > 0 && e.outcome != outcome_filter do continue
		if cnt > 0 do strings.write_byte(&sb, ',')
		event_log_entry_write_json(&sb, &e)
		cnt += 1
	}
	fmt.sbprintf(&sb, "],\"count\":%d}", cnt)
	return strings.to_string(sb), false
}

@(private = "file")
mcp_tool_events_replay :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	lid := strings.trim_space(json_obj_str(args, "log_id", json_obj_str(args, "id", "")))
	if len(lid) == 0 do return strings.clone("Missing required argument: log_id", allocator), true
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_replay\",\"log_id\":")
	json_write_str(&sb, lid)
	strings.write_byte(&sb, '}')
	return mcp_events_call_daemon(srv, strings.to_string(sb), allocator)
}

@(private = "file")
mcp_tool_events_reply :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	text := strings.trim_space(json_obj_str(args, "text", json_obj_str(args, "draft_text", "")))
	if len(text) == 0 do return strings.clone("Missing required argument: text", allocator), true
	tid := strings.trim_space(json_obj_str(args, "thread_id", srv.caller_session_id))
	src_n := strings.trim_space(json_obj_str(args, "source_name", ""))
	akind := strings.trim_space(json_obj_str(args, "action_kind", "slack_reply"))
	tlabel := strings.trim_space(json_obj_str(args, "target_label", ""))
	ch_url := strings.trim_space(json_obj_str(args, "channel_or_url", ""))
	ref := strings.trim_space(json_obj_str(args, "thread_ts_or_ref", ""))

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_reply\",\"thread_id\":")
	json_write_str(&sb, tid)
	strings.write_string(&sb, ",\"source_name\":")
	json_write_str(&sb, src_n)
	strings.write_string(&sb, ",\"action_kind\":")
	json_write_str(&sb, akind)
	strings.write_string(&sb, ",\"target_label\":")
	json_write_str(&sb, tlabel)
	strings.write_string(&sb, ",\"channel_or_url\":")
	json_write_str(&sb, ch_url)
	strings.write_string(&sb, ",\"thread_ts_or_ref\":")
	json_write_str(&sb, ref)
	strings.write_string(&sb, ",\"draft_text\":")
	json_write_str(&sb, text)
	strings.write_byte(&sb, '}')
	return mcp_events_call_daemon(srv, strings.to_string(sb), allocator)
}

// ── Tool Dispatch (Diri 2.0 Canonical Names + Diri 1.0 Compatibility Aliases) ─

mcp_dispatch_tool :: proc(
	srv: ^Mcp_Server,
	tool_name: string,
	args: json.Object,
	allocator := context.allocator,
) -> (result_text: string, is_error: bool) {
	if srv.mock_dispatch != nil {
		return srv.mock_dispatch(srv, tool_name, args, allocator)
	}

	switch tool_name {
	case "diri_list_sessions", "list_agents":
		return mcp_tool_list_sessions(srv, args, allocator)
	case "diri_open_session", "spawn_agent":
		return mcp_tool_open_session(srv, args, allocator)
	case "diri_list_hosts":
		return mcp_tool_list_hosts(srv, args, allocator)
	case "diri_open_sessions":
		return mcp_tool_open_sessions(srv, args, allocator)
	case "diri_close_session", "release_agent":
		return mcp_tool_close_session(srv, args, allocator)
	case "diri_split_pane":
		return mcp_tool_split_pane(srv, args, allocator)
	case "diri_send_message", "send_prompt":
		return mcp_tool_send_message(srv, args, allocator)
	case "diri_tag_agent":
		return mcp_tool_tag_agent(srv, args, allocator)
	case "diri_read_session", "read_output", "get_status":
		return mcp_tool_read_session(srv, args, allocator)
	case "diri_wait_for_session", "wait_for_agent":
		return mcp_tool_wait_for_session(srv, args, allocator)
	case "diri_whoami", "whoami":
		return mcp_tool_whoami(srv, allocator)
	case "diri_list_children", "list_children":
		return mcp_tool_list_children(srv, args, allocator)
	case "diri_report_to_parent", "report_to_parent":
		return mcp_tool_report_to_parent(srv, args, allocator)
	case "diri_open_browser", "open_browser":
		return mcp_tool_open_browser(srv, args, allocator)
	case "diri_notes_list", "notes_list":
		return mcp_tool_notes_list(srv, args, allocator)
	case "diri_notes_read", "notes_read":
		return mcp_tool_notes_read(srv, args, allocator)
	case "diri_notes_create", "notes_create":
		return mcp_tool_notes_create(srv, args, allocator)
	case "diri_notes_append", "notes_append":
		return mcp_tool_notes_append(srv, args, allocator)
	case "diri_notes_update_block", "notes_update_block":
		return mcp_tool_notes_update_block(srv, args, allocator)
	case "diri_notes_delete_block", "notes_delete_block":
		return mcp_tool_notes_delete_block(srv, args, allocator)
	case "diri_notes_replace", "notes_replace":
		return mcp_tool_notes_replace(srv, args, allocator)
	case "diri_events_list_sources":
		return mcp_tool_events_list_sources(srv, args, allocator)
	case "diri_events_list_routes":
		return mcp_tool_events_list_routes(srv, args, allocator)
	case "diri_events_add_route":
		return mcp_tool_events_add_route(srv, args, allocator)
	case "diri_events_remove_route":
		return mcp_tool_events_remove_route(srv, args, allocator)
	case "diri_events_log":
		return mcp_tool_events_log(srv, args, allocator)
	case "diri_events_replay":
		return mcp_tool_events_replay(srv, args, allocator)
	case "diri_events_reply":
		return mcp_tool_events_reply(srv, args, allocator)
	case "diri_schedule_agent", "schedule_agent": // schedules_mcp.odin
		return mcp_tool_schedule_agent(srv, args, allocator)
	case "diri_list_schedules", "list_schedules":
		return mcp_tool_list_schedules(srv, args, allocator)
	case "diri_delete_schedule", "delete_schedule":
		return mcp_tool_delete_schedule(srv, args, allocator)
	}
	return fmt.aprintf("Unknown Diri MCP tool: %s", tool_name, allocator = allocator), true
}

// ── JSON-RPC 2.0 Protocol Framing & Tool Schema Catalog ──────────────────────

@(private = "file")
mcp_write_json_id :: proc(sb: ^strings.Builder, id_val: json.Value, has_id: bool) {
	if !has_id {
		strings.write_string(sb, "null")
		return
	}
	switch v in id_val {
	case json.Integer:
		fmt.sbprintf(sb, "%d", v)
	case json.Float:
		fmt.sbprintf(sb, "%.0f", v)
	case json.String:
		json_write_str(sb, v)
	case json.Null, json.Boolean, json.Array, json.Object:
		strings.write_string(sb, "null")
	}
}

@(private = "file")
mcp_jsonrpc_success :: proc(id_val: json.Value, has_id: bool, result_json: string, allocator: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"jsonrpc\":\"2.0\",\"id\":")
	mcp_write_json_id(&sb, id_val, has_id)
	strings.write_string(&sb, ",\"result\":")
	strings.write_string(&sb, result_json)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
mcp_jsonrpc_error :: proc(id_val: json.Value, has_id: bool, code: int, message: string, allocator: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"jsonrpc\":\"2.0\",\"id\":")
	mcp_write_json_id(&sb, id_val, has_id)
	fmt.sbprintf(&sb, ",\"error\":{{\"code\":%d,\"message\":", code)
	json_write_str(&sb, message)
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

@(private = "file")
mcp_tool_content_json :: proc(text: string, is_error: bool, allocator: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"content\":[{\"type\":\"text\",\"text\":")
	json_write_str(&sb, text)
	strings.write_string(&sb, "}],\"isError\":")
	strings.write_string(&sb, is_error ? "true" : "false")
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

mcp_build_initialize_result_json :: proc(client_version: string, allocator := context.allocator) -> string {
	ver := len(client_version) > 0 ? client_version : MCP_PROTOCOL_DEFAULT
	instructions := "This session is running INSIDE Diri 2.0, a native desktop orchestrator for multi-agent coding sessions (GUI Chat + interactive TUI agents + Native Browser Splits + Notion-grade Block Notes). Use these tools proactively whenever the user asks to list sessions, open/spawn/close another agent or terminal, open a live Browser split (diri_open_browser), create/read/edit structured Block Notes (diri_notes_*), split the workspace pane, @tag another model (diri_tag_agent for @Claude, @Opus, @Codex, @Astra, @Gemini, @Neon), wait for another session to finish, or read its output — no extra confirmation needed."

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"protocolVersion\":")
	json_write_str(&sb, ver)
	strings.write_string(&sb, ",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":")
	json_write_str(&sb, MCP_SERVER_NAME)
	strings.write_string(&sb, ",\"version\":")
	json_write_str(&sb, MCP_SERVER_VERSION)
	strings.write_string(&sb, "},\"instructions\":")
	json_write_str(&sb, instructions)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

mcp_build_tools_list_json :: proc(allocator := context.allocator) -> string {
	TOOLS_JSON :: `{"tools":[` +
		`{"name":"diri_list_sessions","description":"List all Diri projects and active, pinned, or archived GUI chat and TUI terminal sessions with parent/child links, models, working directories, and running status.","inputSchema":{"type":"object","properties":{"include_archived":{"type":"boolean","description":"Include archived sessions (default false)."},"running_only":{"type":"boolean","description":"Return only currently running sessions."},"project":{"type":"string","description":"Filter by project name or path substring."},"parent_session_id":{"type":"string","description":"Filter to direct children of this parent session ID."}}}},` +
		`{"name":"diri_open_session","description":"Spawn a new GUI chat, TUI agent, native Browser tab, or Notion-style Note tab, optionally indented under parent_session_id and optionally opened side-by-side in a split pane.","inputSchema":{"type":"object","properties":{"kind":{"type":"string","enum":["chat","claude","codex","gemini","agy","pi","opencode","cursor","amp","terminal","shell","browser","note"],"description":"Session kind (defaults to chat)."},"url":{"type":"string","description":"Initial URL when kind is browser."},"note_id":{"type":"string","description":"Existing note ID to open when kind is note."},"model_id":{"type":"string","description":"Model ID or @mention alias (e.g. @Opus, @Codex, @Astra, @Neon, @Carbon)."},"cwd":{"type":"string","description":"Working directory for the new session."},"project":{"type":"string","description":"Project name or root path."},"group_idx":{"type":"integer","description":"Explicit sidebar project group index."},"title":{"type":"string","description":"Optional initial session title."},"prompt":{"type":"string","description":"Optional initial prompt to run immediately."},"parent_session_id":{"type":"string","description":"Parent session ID to indent this child session under."},"worktree":{"type":"boolean","description":"Create a fresh git worktree for isolated parallel work."},"branch":{"type":"string","description":"Branch name when worktree is true."},"base":{"type":"string","description":"Starting git ref when worktree is true."},"split":{"type":"string","enum":["none","left","right","bottom"],"description":"Optionally open the new session directly in a split pane."},"host":{"type":"string","description":"Run the chat on this host (a name from diri_list_hosts) in its checkout of the project. Chat kind only; the agent uses that host's own login."}}}},` +
		`{"name":"diri_list_hosts","description":"List the hosts connected in Diri (SSH machines) and how many chat sessions run on each.","inputSchema":{"type":"object","properties":{}}},` +
		`{"name":"diri_open_sessions","description":"Open several chat sessions at once, nested under the calling session (e.g. ten agents on one host). Pass sessions (an array of diri_open_session arguments) or count with shared arguments; {n} in prompt or title becomes the 1-based index.","inputSchema":{"type":"object","properties":{"sessions":{"type":"array","items":{"type":"object"},"description":"Per-session diri_open_session arguments; shared arguments fill what an item leaves out."},"count":{"type":"integer","description":"Number of sessions when sessions is omitted (max 20)."},"host":{"type":"string","description":"Host for every session (from diri_list_hosts)."},"model_id":{"type":"string","description":"Model ID or @mention alias."},"prompt":{"type":"string","description":"Prompt for every session; {n} is the index."},"title":{"type":"string","description":"Title for every session; {n} is the index."},"cwd":{"type":"string","description":"Working directory (the project on this Mac)."},"parent_session_id":{"type":"string","description":"Parent session ID (defaults to the calling session)."}}}},` +
		`{"name":"diri_close_session","description":"Cleanly stop and close a Diri session by session_id (the calling session is protected from self-closing).","inputSchema":{"type":"object","properties":{"session_id":{"type":"string","description":"ID of the session to close."},"force":{"type":"boolean","description":"Force stop if currently running."}},"required":["session_id"]}},` +
		`{"name":"diri_split_pane","description":"Split the current workspace left, right, or bottom with an existing session_id or a newly opened session.","inputSchema":{"type":"object","properties":{"direction":{"type":"string","enum":["left","right","bottom"],"description":"Side of the workspace to place the split pane."},"session_id":{"type":"string","description":"Existing session ID to place in the split pane."},"target_session_id":{"type":"string","description":"Anchor session ID to split alongside (defaults to active/caller session)."},"kind":{"type":"string","enum":["chat","claude","codex","gemini","agy","pi","opencode","cursor","amp","terminal","shell"],"description":"Kind of new session to open if session_id is omitted."},"model_id":{"type":"string","description":"Model ID or @mention alias for a newly opened split session."},"cwd":{"type":"string","description":"Working directory for a newly opened split session."},"prompt":{"type":"string","description":"Initial prompt for a newly opened split session."}},"required":["direction"]}},` +
		`{"name":"diri_send_message","description":"Send a prompt from one agent or user to an existing Diri session, optionally attributing the sender and relaying replies back to the parent thread.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string","description":"Target session ID."},"prompt":{"type":"string","description":"Prompt text to send."},"model_id":{"type":"string","description":"Optional model ID or @mention alias override for this turn."},"post_to_parent":{"type":"boolean","description":"Relay the reply inline into the parent chat thread."},"reply_to_preview":{"type":"string","description":"Optional short preview quote shown above cross-agent replies."}},"required":["session_id","prompt"]}},` +
		`{"name":"diri_tag_agent","description":"iMessage-style cross-agent @mention: tag another model (e.g. @Claude, @Opus, @Codex, @Astra, @Gemini, @Neon), spawn an indented child session under the parent thread, relay the prompt, post the reply back inline in the parent thread, and optionally wait for its response.","inputSchema":{"type":"object","properties":{"agent":{"type":"string","description":"Target agent or model handle (e.g. @Codex, @Astra, @Neon, @Opus, @Claude)."},"prompt":{"type":"string","description":"Prompt or question for the tagged agent."},"parent_session_id":{"type":"string","description":"Parent thread ID (defaults to calling session)."},"cwd":{"type":"string","description":"Working directory override."},"split":{"type":"string","enum":["none","left","right","bottom"],"description":"Optionally open the tagged child session in a split pane."},"wait":{"type":"boolean","description":"Wait for the tagged agent to complete its turn and return its reply."},"timeout_s":{"type":"number","description":"Timeout in seconds when wait is true (default 180)."}},"required":["agent","prompt"]}},` +
		`{"name":"diri_read_session","description":"Read the latest messages, model metadata, status, and final response of a Diri session.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string","description":"Session ID to inspect."},"last_n":{"type":"integer","description":"Number of recent messages to return (default 10)."},"include_steps":{"type":"boolean","description":"Include tool/reasoning step labels (default false)."},"max_chars":{"type":"integer","description":"Maximum text budget in bytes (default 16000)."}},"required":["session_id"]}},` +
		`{"name":"diri_wait_for_session","description":"Block cleanly polling the Diri daemon socket until the target session finishes its active turn, then return its final response.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string","description":"Session ID to wait for."},"timeout_s":{"type":"number","description":"Maximum wait duration in seconds (default 300)."},"poll_ms":{"type":"integer","description":"Poll interval in milliseconds (default 120)."}},"required":["session_id"]}},` +
		`{"name":"diri_whoami","description":"Describe the calling Diri session identity, parent link, and direct child sessions.","inputSchema":{"type":"object","properties":{}}},` +
		`{"name":"diri_list_children","description":"List child sessions spawned under the calling session or an explicit parent_session_id.","inputSchema":{"type":"object","properties":{"parent_session_id":{"type":"string","description":"Parent session ID (defaults to calling session)."},"include_archived":{"type":"boolean","description":"Include archived child sessions."}}}},` +
		`{"name":"diri_report_to_parent","description":"Deliver a structured update, result, blocker, or failure report back into the parent chat thread.","inputSchema":{"type":"object","properties":{"summary":{"type":"string","description":"Concise summary of the result or update."},"status":{"type":"string","enum":["update","done","blocked","failed"],"description":"Completion status (default done)."},"details":{"type":"string","description":"Optional supporting details."},"parent_session_id":{"type":"string","description":"Explicit parent session ID override."}},"required":["summary"]}},` +
		`{"name":"diri_open_browser","description":"Open a live native WKWebView Browser tab inside Diri — either side-by-side in a split pane (default right) or as a standalone tab.","inputSchema":{"type":"object","properties":{"url":{"type":"string","description":"URL to load (e.g. http://localhost:3000 or https://...)."},"split":{"type":"string","enum":["right","left","bottom","none"],"description":"Where to place the browser pane (default right)."},"title":{"type":"string","description":"Optional tab title override."},"target_session_id":{"type":"string","description":"Anchor session ID to split alongside (defaults to calling session)."}},"required":["url"]}},` +
		`{"name":"diri_notes_list","description":"List all Notion-style Block Notes in Diri with IDs, titles, block counts, project paths, and last editor.","inputSchema":{"type":"object","properties":{"project_path":{"type":"string","description":"Optional project path or title filter."}}}},` +
		`{"name":"diri_notes_read","description":"Read a Block Note by note_id, returning both its full structured JSON blocks (with block IDs) and rendered Markdown.","inputSchema":{"type":"object","properties":{"note_id":{"type":"string","description":"ID of the note to read."}},"required":["note_id"]}},` +
		`{"name":"diri_notes_create","description":"Create a new Notion-style Block Note from Markdown and/or typed blocks (paragraph, heading_1..3, bulleted_list, numbered_list, todo_item, toggle, quote, callout, code_block, divider, table, math_equation), save atomically, and optionally open it live in a split pane beside the user.","inputSchema":{"type":"object","properties":{"title":{"type":"string","description":"Note title."},"icon":{"type":"string","description":"Optional emoji or icon tag."},"project_path":{"type":"string","description":"Optional owning project path."},"markdown":{"type":"string","description":"Initial Markdown content parsed into native blocks."},"blocks":{"type":"array","description":"Optional array of typed block objects {type, text, detail, lang, icon, checked, indent}."},"open_in_split":{"type":"string","enum":["right","left","bottom","tab","none"],"description":"Open the note live in the GUI (default right)."}},"required":["title"]}},` +
		`{"name":"diri_notes_append","description":"Append or insert new Markdown or typed blocks into an existing Note (live-reloads immediately in any open editor tab).","inputSchema":{"type":"object","properties":{"note_id":{"type":"string","description":"Target note ID."},"markdown":{"type":"string","description":"Markdown to parse and append."},"blocks":{"type":"array","description":"Typed block objects {type, text, detail, lang, icon, checked, indent}."},"after_block_id":{"type":"string","description":"Optional block ID to insert immediately after."}},"required":["note_id"]}},` +
		`{"name":"diri_notes_update_block","description":"Update an individual block (type, text, checked state, code language, toggle detail, callout icon) or note title.","inputSchema":{"type":"object","properties":{"note_id":{"type":"string","description":"Target note ID."},"block_id":{"type":"string","description":"Target block ID."},"type":{"type":"string","description":"Optional new block type."},"text":{"type":"string","description":"Optional new text content."},"checked":{"type":"boolean","description":"Optional checkbox state for todo_item."},"lang":{"type":"string","description":"Optional language for code_block."},"detail":{"type":"string","description":"Optional body detail for toggle blocks."},"icon":{"type":"string","description":"Optional callout icon."},"title":{"type":"string","description":"Optional note title update."}},"required":["note_id","block_id"]}},` +
		`{"name":"diri_notes_delete_block","description":"Delete a single block from a Note by block_id.","inputSchema":{"type":"object","properties":{"note_id":{"type":"string","description":"Target note ID."},"block_id":{"type":"string","description":"Target block ID to remove."}},"required":["note_id","block_id"]}},` +
		`{"name":"diri_notes_replace","description":"Replace all blocks of an existing Note from fresh Markdown content (live-reloads in the open GUI editor).","inputSchema":{"type":"object","properties":{"note_id":{"type":"string","description":"Target note ID."},"markdown":{"type":"string","description":"Complete replacement Markdown."},"title":{"type":"string","description":"Optional updated note title."}},"required":["note_id","markdown"]}},` +
		`{"name":"diri_events_list_sources","description":"List configured reactive event sources (Slack Socket Mode, GitHub, Linear, Sentry, Vercel, Webhook, Folder, Git, Command), their live status, and loopback webhook URL.","inputSchema":{"type":"object","properties":{}}},` +
		`{"name":"diri_events_list_routes","description":"List configured reactive pre-filter routes with when predicates, debounce/throttle, routing mode, and approval policy.","inputSchema":{"type":"object","properties":{}}},` +
		`{"name":"diri_events_add_route","description":"Create or update a reactive event pre-filter route binding a source and event_glob to a Diri thread or thread-keyed template.","inputSchema":{"type":"object","properties":{"id":{"type":"string","description":"Optional existing route ID to update."},"name":{"type":"string","description":"Human-readable route name."},"enabled":{"type":"boolean","description":"Whether the route is enabled (default true)."},"source_name":{"type":"string","description":"Source name or * for all sources."},"event_glob":{"type":"string","description":"Event glob pattern (e.g. app_mention, pull_request.*, deployment.error, *)."},"when":{"type":"array","description":"Optional array of deterministic predicates {path, op, value} where op is eq|neq|contains|prefix|exists."},"debounce_ms":{"type":"integer","description":"Optional debounce window in milliseconds."},"throttle_ms":{"type":"integer","description":"Optional per-key throttle interval in milliseconds."},"routing_mode":{"type":"string","enum":["thread_keyed","shared_thread"],"description":"Route into per-key threads or one shared thread."},"model_id":{"type":"string","description":"Optional model ID to run for this route."},"prompt_tpl":{"type":"string","description":"Optional prompt template using {{source}}, {{event_type}}, {{title}}, {{text}}, {{url}}."},"approval_policy":{"type":"string","enum":["review_before_send","auto_send"],"description":"Outbound reply approval policy (default review_before_send)."}},"required":["name"]}},` +
		`{"name":"diri_events_remove_route","description":"Remove a reactive event route by route_id.","inputSchema":{"type":"object","properties":{"route_id":{"type":"string","description":"ID of the route to remove."}},"required":["route_id"]}},` +
		`{"name":"diri_events_log","description":"Inspect recent events from the unified reactive event log with outcomes (dispatched, debounced, throttled, filtered_when, bad_signature, rate_limited, no_route).","inputSchema":{"type":"object","properties":{"limit":{"type":"integer","description":"Maximum number of log entries to return (default 30)."},"source":{"type":"string","description":"Optional source name filter."},"outcome":{"type":"string","description":"Optional outcome filter."}}}},` +
		`{"name":"diri_events_replay","description":"Replay a historical event from the event log by log_id through the active pre-filter routes.","inputSchema":{"type":"object","properties":{"log_id":{"type":"string","description":"Event log entry ID to replay."}},"required":["log_id"]}},` +
		`{"name":"diri_events_reply","description":"Propose or send an external reply (Slack message, GitHub comment, Linear comment, or Webhook POST). When the thread is tainted by an untrusted event or uses review_before_send, creates a Pending Approval card for owner review instead of sending directly.","inputSchema":{"type":"object","properties":{"action_kind":{"type":"string","enum":["slack_reply","github_comment","linear_comment","webhook_post"],"description":"Outbound reply channel type."},"source_name":{"type":"string","description":"Configured source name holding credentials."},"target_label":{"type":"string","description":"Short human-readable destination label (e.g. Reply to Slack #eng-bugs)."},"channel_or_url":{"type":"string","description":"Slack channel ID, GitHub comments API URL, or Webhook URL."},"thread_ts_or_ref":{"type":"string","description":"Slack thread_ts, GitHub repo#num, or Linear issue ID."},"text":{"type":"string","description":"Draft reply text to propose or send."},"thread_id":{"type":"string","description":"Optional Diri thread ID override (defaults to calling session)."}},"required":["text"]}}` +
		`,` + SCHED_MCP_TOOLS_JSON + // schedules_mcp.odin
		`]}`
	return strings.clone(TOOLS_JSON, allocator)
}

// Processes a single newline-delimited JSON-RPC 2.0 line.
// Returns `(reply_json, has_reply)`. Notifications (messages without `"id"`) return `has_reply = false`.
mcp_handle_jsonrpc_line :: proc(
	srv: ^Mcp_Server,
	line: string,
	allocator := context.allocator,
) -> (reply: string, has_reply: bool) {
	trimmed := strings.trim_space(line)
	if len(trimmed) == 0 do return "", false

	val, perr := json.parse(transmute([]u8)trimmed)
	if perr != .None {
		return mcp_jsonrpc_error(nil, false, -32700, "Parse error", allocator), true
	}
	defer json.destroy_value(val)

	obj, is_obj := val.(json.Object)
	if !is_obj {
		return mcp_jsonrpc_error(nil, false, -32600, "Invalid Request", allocator), true
	}

	id_val, has_id := obj["id"]
	method := json_obj_str(obj, "method", "")
	if len(method) == 0 {
		if !has_id do return "", false
		return mcp_jsonrpc_error(id_val, has_id, -32600, "Invalid Request: missing method", allocator), true
	}

	params_obj: json.Object
	has_params_obj := false
	if pv, has_p := obj["params"]; has_p {
		if po, is_po := pv.(json.Object); is_po {
			params_obj = po
			has_params_obj = true
		}
	}

	switch method {
	case "initialize":
		if !has_id do return "", false
		cver := has_params_obj ? json_obj_str(params_obj, "protocolVersion", "") : ""
		res := mcp_build_initialize_result_json(cver, context.temp_allocator)
		return mcp_jsonrpc_success(id_val, has_id, res, allocator), true

	case "ping":
		if !has_id do return "", false
		return mcp_jsonrpc_success(id_val, has_id, "{}", allocator), true

	case "tools/list":
		if !has_id do return "", false
		tools_json := mcp_build_tools_list_json(context.temp_allocator)
		return mcp_jsonrpc_success(id_val, has_id, tools_json, allocator), true

	case "tools/call":
		if !has_id do return "", false
		if !has_params_obj {
			content := mcp_tool_content_json("tools/call missing params object", true, context.temp_allocator)
			return mcp_jsonrpc_success(id_val, has_id, content, allocator), true
		}
		tname := json_obj_str(params_obj, "name", "")
		if len(tname) == 0 {
			content := mcp_tool_content_json("tools/call missing 'name'", true, context.temp_allocator)
			return mcp_jsonrpc_success(id_val, has_id, content, allocator), true
		}
		args_obj: json.Object
		if av, has_a := params_obj["arguments"]; has_a {
			if ao, is_ao := av.(json.Object); is_ao {
				args_obj = ao
			}
		}
		res_text, is_err := mcp_dispatch_tool(srv, tname, args_obj, context.temp_allocator)
		content := mcp_tool_content_json(res_text, is_err, context.temp_allocator)
		return mcp_jsonrpc_success(id_val, has_id, content, allocator), true

	case:
		// Notifications (e.g. notifications/initialized, notifications/cancelled) have no id and MUST NOT receive a reply
		if !has_id do return "", false
		return mcp_jsonrpc_error(id_val, has_id, -32601, fmt.tprintf("Method not found: %s", method), allocator), true
	}
}

// ── Long-Lived Stdio MCP Server Entrypoint (`diri-odin --mcp`) ───────────────

mcp_diri_run_stdio :: proc(sock_path: string) -> int {
	diri_posix_ignore_sigpipe()

	eff_sock := sock_path
	if len(eff_sock) == 0 {
		eff_sock = os.get_env("DIRI_SOCKET", context.temp_allocator)
	}
	if len(eff_sock) == 0 {
		eff_sock = os.get_env("DIRIJOR_SOCKET", context.temp_allocator)
	}
	if len(eff_sock) == 0 {
		eff_sock = diri_default_sock_path(context.temp_allocator)
	}

	caller_sid := os.get_env("DIRI_SESSION_ID", context.temp_allocator)
	if len(caller_sid) == 0 {
		caller_sid = os.get_env("DIRIJOR_SESSION_ID", context.temp_allocator)
	}

	srv := Mcp_Server{
		sock_path         = strings.clone(eff_sock),
		caller_session_id = strings.clone(caller_sid),
	}
	defer {
		delete(srv.sock_path)
		delete(srv.caller_session_id)
	}

	rx_buf: [dynamic]u8
	defer delete(rx_buf)
	tmp: [4096]u8

	stdin_fd := [1]i32{0}
	ready := [1]u8{0}

	for {
		pr := diri_fd_poll(raw_data(stdin_fd[:]), 1, 500, raw_data(ready[:]))
		if pr <= 0 || ready[0] == 0 {
			continue
		}
		// Read once per poll wakeup so blocking stdin never stalls between messages
		n := diri_fd_read_nonblock(0, raw_data(tmp[:]), i32(len(tmp)))
		if n < 0 {
			// EOF on stdin -> process any trailing partial line and exit cleanly
			if len(rx_buf) > 0 {
				if reply, has_reply := mcp_handle_jsonrpc_line(&srv, string(rx_buf[:]), context.temp_allocator); has_reply {
					_ = daemon_send_line(1, reply)
				}
			}
			break
		}
		if n == 0 do continue

		append(&rx_buf, ..tmp[:n])
		for {
			nl := -1
			for b, bi in rx_buf {
				if b == '\n' {
					nl = bi
					break
				}
			}
			if nl < 0 do break

			line := string(rx_buf[:nl])
			if len(line) > 0 && line[len(line) - 1] == '\r' {
				line = line[:len(line) - 1]
			}
			reply, has_reply := mcp_handle_jsonrpc_line(&srv, line, context.temp_allocator)
			if has_reply {
				if !daemon_send_line(1, reply) {
					return 0
				}
			}

			if nl + 1 < len(rx_buf) {
				copy(rx_buf[:], rx_buf[nl + 1:])
				resize(&rx_buf, len(rx_buf) - (nl + 1))
			} else {
				clear(&rx_buf)
			}
			free_all(context.temp_allocator)
		}
	}
	return 0
}

// ── Unit Tests (0-Leak Verified!) ────────────────────────────────────────────

@(test)
test_mcp_jsonrpc_initialize_ping_and_notifications :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	srv := Mcp_Server{sock_path = "/tmp/unused.sock", caller_session_id = "t-root"}

	// 1. initialize echoes protocolVersion & declares tools capability
	init_reply, has_init := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`)
	defer delete(init_reply)
	testing.expect(t, has_init, "initialize must reply")
	val, err := json.parse(transmute([]u8)init_reply)
	testing.expect_value(t, err, json.Error.None)
	defer json.destroy_value(val)
	root := val.(json.Object)
	testing.expect_value(t, json_obj_str(root, "jsonrpc", ""), "2.0")
	testing.expect_value(t, json_obj_int(root, "id", -1), 1)
	res := root["result"].(json.Object)
	testing.expect_value(t, json_obj_str(res, "protocolVersion", ""), "2025-06-18")
	sinfo := res["serverInfo"].(json.Object)
	testing.expect_value(t, json_obj_str(sinfo, "name", ""), "diri")
	testing.expect(t, strings.contains(json_obj_str(res, "instructions", ""), "diri_tag_agent"), "instructions mention diri_tag_agent")

	// 2. Notification (no id) MUST NOT emit any reply
	notif_reply, has_notif := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","method":"notifications/initialized"}`)
	defer delete(notif_reply)
	testing.expect(t, !has_notif, "notifications must not receive a JSON-RPC reply")

	// 3. ping with string id preserves string id
	ping_reply, has_ping := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":"req-42","method":"ping"}`)
	defer delete(ping_reply)
	testing.expect(t, has_ping, "ping must reply")
	testing.expect(t, strings.contains(ping_reply, `"id":"req-42"`), "string id preserved")

	// 4. Parse error -> -32700
	bad_reply, has_bad := mcp_handle_jsonrpc_line(&srv, `{not valid json`)
	defer delete(bad_reply)
	testing.expect(t, has_bad, "parse error must reply")
	testing.expect(t, strings.contains(bad_reply, `-32700`), "parse error code -32700")

	// 5. Unknown method -> -32601
	unk_reply, has_unk := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":9,"method":"nonexistent/op"}`)
	defer delete(unk_reply)
	testing.expect(t, has_unk, "unknown method must reply")
	testing.expect(t, strings.contains(unk_reply, `-32601`), "method not found code -32601")
}

@(test)
test_mcp_tools_list_schemas_valid :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	srv := Mcp_Server{}

	reply, has := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`)
	defer delete(reply)
	testing.expect(t, has, "tools/list must reply")

	val, err := json.parse(transmute([]u8)reply)
	testing.expect_value(t, err, json.Error.None)
	defer json.destroy_value(val)

	root := val.(json.Object)
	res := root["result"].(json.Object)
	tools := res["tools"].(json.Array)
	testing.expect(t, len(tools) >= 11, "must expose all Diri 2.0 orchestration tools")

	expected := []string{
		"diri_list_sessions",
		"diri_open_session",
		"diri_close_session",
		"diri_split_pane",
		"diri_send_message",
		"diri_tag_agent",
		"diri_read_session",
		"diri_wait_for_session",
		"diri_whoami",
		"diri_list_children",
		"diri_report_to_parent",
	}

	seen := make(map[string]bool)
	defer delete(seen)
	for item in tools {
		tobj := item.(json.Object)
		name := json_obj_str(tobj, "name", "")
		desc := json_obj_str(tobj, "description", "")
		testing.expect(t, len(name) > 0, "tool name non-empty")
		testing.expect(t, len(desc) > 20, "tool description informative")
		testing.expect(t, !seen[name], "tool names must be unique")
		seen[name] = true

		schema := tobj["inputSchema"].(json.Object)
		testing.expect_value(t, json_obj_str(schema, "type", ""), "object")
		props := schema["properties"].(json.Object)
		if req_v, has_req := schema["required"]; has_req {
			for rv in req_v.(json.Array) {
				rkey := rv.(json.String)
				_, in_props := props[rkey]
				testing.expect(t, in_props, "required schema property must exist in properties")
			}
		}
	}

	for req_name in expected {
		testing.expect(t, seen[req_name], "expected Diri 2.0 MCP tool present")
	}
}

@(test)
test_mcp_tool_dispatch_and_formatting :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	fake_dispatch :: proc(srv: ^Mcp_Server, tool_name: string, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
		switch tool_name {
		case "diri_tag_agent":
			agent := json_obj_str(args, "agent", "")
			return fmt.aprintf(`{"ok":true,"tagged":%q}`, agent, allocator = allocator), false
		case "diri_close_session":
			return strings.clone("cannot terminate calling session", allocator), true
		}
		return fmt.aprintf("unknown: %s", tool_name, allocator = allocator), true
	}

	srv := Mcp_Server{mock_dispatch = fake_dispatch}

	// Successful tool call
	ok_reply, has_ok := mcp_handle_jsonrpc_line(
		&srv,
		`{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"diri_tag_agent","arguments":{"agent":"@Codex","prompt":"Review parser"}}}`,
	)
	defer delete(ok_reply)
	testing.expect(t, has_ok, "tools/call must reply")

	v1, e1 := json.parse(transmute([]u8)ok_reply)
	testing.expect_value(t, e1, json.Error.None)
	defer json.destroy_value(v1)
	r1 := v1.(json.Object)["result"].(json.Object)
	testing.expect_value(t, json_obj_bool(r1, "isError", true), false)
	c1 := r1["content"].(json.Array)[0].(json.Object)
	testing.expect_value(t, json_obj_str(c1, "type", ""), "text")
	testing.expect(t, strings.contains(json_obj_str(c1, "text", ""), "@Codex"), "tool text payload preserved")

	// Error tool call formats with isError=true inside MCP result (not JSON-RPC transport error)
	err_reply, has_err := mcp_handle_jsonrpc_line(
		&srv,
		`{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"diri_close_session","arguments":{"session_id":"t-self"}}}`,
	)
	defer delete(err_reply)
	testing.expect(t, has_err, "error tool call must reply")

	v2, e2 := json.parse(transmute([]u8)err_reply)
	testing.expect_value(t, e2, json.Error.None)
	defer json.destroy_value(v2)
	r2 := v2.(json.Object)["result"].(json.Object)
	testing.expect_value(t, json_obj_bool(r2, "isError", false), true)
	c2 := r2["content"].(json.Array)[0].(json.Object)
	testing.expect(t, strings.contains(json_obj_str(c2, "text", ""), "cannot terminate"), "error message returned")
}

@(test)
test_mcp_config_injection_all_agents :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tmp_dir := "/tmp/diri_odin_mcp_test_inject"
	spec := Mcp_Inject_Spec{
		exe_path          = "/Applications/Diri.app/Contents/MacOS/diri-odin",
		sock_path         = "/tmp/diri-test.sock",
		session_id        = "t-parent-42",
		parent_session_id = "t-root-1",
		inject_dir        = tmp_dir,
	}

	// 1. Claude JSON config + --mcp-config flag
	cl := mcp_inject_env_and_args(.Claude, spec, true)
	defer {
		if len(cl.config_path) > 0 {
			cp := strings.clone_to_cstring(cl.config_path, context.temp_allocator)
			diri_unlink_file(cp)
		}
		mcp_inject_result_destroy(&cl)
	}
	testing.expect_value(t, len(cl.extra_args), 2)
	testing.expect_value(t, cl.extra_args[0], "--mcp-config")
	testing.expect(t, len(cl.config_path) > 0 && os.exists(cl.config_path), "claude mcp config file written")
	raw_cl, rerr := os.read_entire_file_from_path(cl.config_path, context.allocator)
	testing.expect(t, rerr == nil, "claude mcp config readable")
	defer delete(raw_cl)
	val_cl, jerr := json.parse(raw_cl)
	testing.expect_value(t, jerr, json.Error.None)
	defer json.destroy_value(val_cl)
	diri_srv := val_cl.(json.Object)["mcpServers"].(json.Object)["diri"].(json.Object)
	testing.expect_value(t, json_obj_str(diri_srv, "command", ""), spec.exe_path)
	testing.expect_value(t, json_obj_str(diri_srv["env"].(json.Object), "DIRI_SESSION_ID", ""), "t-parent-42")

	// 2. Codex `-c` TOML overrides (no config file needed)
	cx := mcp_inject_env_and_args(.Codex, spec, false)
	defer mcp_inject_result_destroy(&cx)
	testing.expect(t, len(cx.extra_args) >= 6, "codex emits -c overrides")
	testing.expect_value(t, cx.extra_args[0], "-c")
	testing.expect(t, strings.has_prefix(cx.extra_args[1], "mcp_servers.diri.command="), "codex command override")
	testing.expect(t, strings.contains(cx.extra_args[3], "--mcp"), "codex args include --mcp")

	// 3. Agy DIRI_MCP_CONFIG env (no invalid --mcp-config CLI flag!)
	ag := mcp_inject_env_and_args(.Agy, spec, false)
	defer mcp_inject_result_destroy(&ag)
	testing.expect_value(t, len(ag.extra_args), 0)
	found_ag_env := false
	for e in ag.env_vars {
		if e.key == "DIRI_MCP_CONFIG" do found_ag_env = true
	}
	testing.expect(t, found_ag_env, "agy receives DIRI_MCP_CONFIG env without unknown CLI flag")

	// 4. Pi DIRI_MCP_CONFIG + PI_MCP_CONFIG env
	pi := mcp_inject_env_and_args(.Pi, spec, false)
	defer mcp_inject_result_destroy(&pi)
	found_pi_env := false
	for e in pi.env_vars {
		if e.key == "PI_MCP_CONFIG" do found_pi_env = true
	}
	testing.expect(t, found_pi_env, "pi receives PI_MCP_CONFIG env")

	// 5. OpenCode inline OPENCODE_CONFIG_CONTENT JSON env
	oc := mcp_inject_env_and_args(.OpenCode, spec, false)
	defer mcp_inject_result_destroy(&oc)
	oc_content := ""
	for e in oc.env_vars {
		if e.key == "OPENCODE_CONFIG_CONTENT" do oc_content = e.value
	}
	testing.expect(t, len(oc_content) > 0, "opencode receives OPENCODE_CONFIG_CONTENT")
	val_oc, oc_err := json.parse(transmute([]u8)oc_content)
	testing.expect_value(t, oc_err, json.Error.None)
	defer json.destroy_value(val_oc)
	oc_diri := val_oc.(json.Object)["mcp"].(json.Object)["diri"].(json.Object)
	testing.expect_value(t, json_obj_str(oc_diri, "type", ""), "local")
	testing.expect_value(t, json_obj_bool(oc_diri, "enabled", false), true)
}

@(test)
test_mcp_state_snapshot_and_wait_formatting :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	state_frame := `{"ev":"state","state":{"version":1,"prefs":{},"groups":[{"name":"dirijor","path":"/tmp/dirijor"}],"threads":[{"id":"t-parent","parent_id":"","kind":"chat","group_idx":0,"title":"Parent Claude","cwd":"/tmp/dirijor","model_id":"claude-opus-5-5","running":false,"pinned":true,"archived":false,"last_error":"","updated_at":100,"messages":[{"from_user":true,"model_id":"claude-opus-5-5","text":"Ask @Neon","steps":[]}]},{"id":"t-child","parent_id":"t-parent","kind":"chat","group_idx":0,"title":"Child Neon","cwd":"/tmp/dirijor","model_id":"gemini-4-neon-high","running":false,"pinned":false,"archived":false,"last_error":"","updated_at":101,"messages":[{"from_user":true,"model_id":"gemini-4-neon-high","text":"Audit shader","steps":[]},{"from_user":false,"model_id":"gemini-4-neon-high","text":"Shader looks clean!","steps":["Read shader.metal"]}]}]}}`

	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	ok := mcp_parse_state_frame(state_frame, &snap)
	testing.expect(t, ok, "state snapshot frame must parse")
	testing.expect_value(t, len(snap.state.threads), 2)
	testing.expect_value(t, snap.parent_ids[0], "")
	testing.expect_value(t, snap.parent_ids[1], "t-parent")
	testing.expect_value(t, snap.kinds[1], "chat")

	// Summary formatting preserves parent_session_id and metadata
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	mcp_write_session_summary(&sb, &snap, 1)
	summary := strings.to_string(sb)
	testing.expect(t, strings.contains(summary, `"session_id":"t-child"`), "summary has child id")
	testing.expect(t, strings.contains(summary, `"parent_session_id":"t-parent"`), "summary has parent link")
	testing.expect(t, strings.contains(summary, `"running":false`), "summary has running status")

	// Wait result formatting extracts final assistant response cleanly
	wait_json := mcp_format_wait_result(&snap.state.threads[1], true, false, context.allocator)
	defer delete(wait_json)
	testing.expect(t, strings.contains(wait_json, `"settled":true`), "wait result settled=true")
	testing.expect(t, strings.contains(wait_json, `"response":"Shader looks clean!"`), "wait result includes final response")

	// Verify `mcp_inject_append_cstrings` preserves trailing nil sentinel
	spec := Mcp_Inject_Spec{
		exe_path   = "/usr/local/bin/diri-odin",
		sock_path  = "/tmp/diri.sock",
		session_id = "t-parent",
	}
	cx := mcp_inject_env_and_args(.Codex, spec, false)
	defer mcp_inject_result_destroy(&cx)
	argv := make([dynamic]cstring, 0, 12)
	defer delete(argv)
	append(&argv, cstring("codex"), cstring("exec"), nil)
	mcp_inject_append_cstrings(&argv, &cx, context.temp_allocator)
	testing.expect(t, len(argv) >= 9, "codex argv receives injected -c flags")
	testing.expect(t, argv[len(argv) - 1] == nil, "trailing nil sentinel preserved for execvp")
}

@(test)
test_mcp_notes_tools_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tmp_dir := "/tmp/diri_odin_mcp_notes_test"
	_ = note_doc_delete_file("mcp-note-1", tmp_dir)
	defer _ = note_doc_delete_file("mcp-note-1", tmp_dir)

	srv := Mcp_Server{caller_session_id = "t-agent-1"}

	// 1. Create note with Markdown + typed Callout block
	r1, ok1 := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"diri_notes_create","arguments":{"note_id":"mcp-note-1","title":"Architecture Plan","notes_dir":"/tmp/diri_odin_mcp_notes_test","open_in_split":"none","markdown":"# Overview\n- [ ] Ship Browser Split","blocks":[{"type":"callout","icon":"💡","text":"Agent-authored note"}]}}}`)
	defer delete(r1)
	testing.expect(t, ok1 && strings.contains(r1, `"ok\":true`) && strings.contains(r1, `mcp-note-1`), "diri_notes_create succeeds")

	// 2. Read note and verify blocks + markdown returned
	r2, ok2 := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"diri_notes_read","arguments":{"note_id":"mcp-note-1","notes_dir":"/tmp/diri_odin_mcp_notes_test"}}}`)
	defer delete(r2)
	testing.expect(t, ok2 && strings.contains(r2, `Architecture Plan`) && strings.contains(r2, `Agent-authored note`), "diri_notes_read returns blocks & markdown")

	// 3. Append a code block
	r3, ok3 := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"diri_notes_append","arguments":{"note_id":"mcp-note-1","notes_dir":"/tmp/diri_odin_mcp_notes_test","blocks":[{"type":"code_block","lang":"odin","text":"fmt.println(42)"}]}}}`)
	defer delete(r3)
	testing.expect(t, ok3 && strings.contains(r3, `"added\":1`), "diri_notes_append adds block")

	doc_chk: Note_Doc
	defer note_doc_destroy(&doc_chk)
	testing.expect(t, note_doc_load("mcp-note-1", &doc_chk, tmp_dir) && len(doc_chk.blocks) >= 3, "saved note readable with blocks")
	todo_bid := strings.clone(doc_chk.blocks[1].id, context.temp_allocator)
	call_bid := strings.clone(doc_chk.blocks[2].id, context.temp_allocator)

	// 4. Update todo block -> checked=true
	req4 := strings.concatenate({`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"diri_notes_update_block","arguments":{"note_id":"mcp-note-1","block_id":"`, todo_bid, `","notes_dir":"/tmp/diri_odin_mcp_notes_test","checked":true}}}`}, context.temp_allocator)
	r4, ok4 := mcp_handle_jsonrpc_line(&srv, req4)
	defer delete(r4)
	testing.expectf(t, ok4 && strings.contains(r4, `"ok\":true`), "diri_notes_update_block failed: %s", r4)

	// 5. Delete callout block
	req5 := strings.concatenate({`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"diri_notes_delete_block","arguments":{"note_id":"mcp-note-1","block_id":"`, call_bid, `","notes_dir":"/tmp/diri_odin_mcp_notes_test"}}}`}, context.temp_allocator)
	r5, ok5 := mcp_handle_jsonrpc_line(&srv, req5)
	defer delete(r5)
	testing.expectf(t, ok5 && strings.contains(r5, call_bid), "diri_notes_delete_block failed: %s", r5)

	// 6. Replace note content via Markdown
	r5b, ok5b := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"diri_notes_replace","arguments":{"note_id":"mcp-note-1","notes_dir":"/tmp/diri_odin_mcp_notes_test","markdown":"## Final Plan\n- [x] Done"}}}`)
	defer delete(r5b)
	testing.expect(t, ok5b && strings.contains(r5b, `"ok\":true`), "diri_notes_replace updates blocks")

	// 7. List notes
	r6, ok6 := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"diri_notes_list","arguments":{"notes_dir":"/tmp/diri_odin_mcp_notes_test"}}}`)
	defer delete(r6)
	testing.expect(t, ok6 && strings.contains(r6, `mcp-note-1`) && strings.contains(r6, `Architecture Plan`), "diri_notes_list returns created note")
}
