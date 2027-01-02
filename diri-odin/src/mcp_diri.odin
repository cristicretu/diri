package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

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
//   - diri_wait_for_session   (wait for one session, or the first of several: mcp_wait_sessions.odin)
//   - diri_submit_result      (hand in the typed result a session was opened for: session_result.odin)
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
	cancelled:         ^bool,           // a wait on its own thread (mcp_wait.odin): the caller gave up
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
	terms:       [dynamic]Fam_Mcp_Term, // the threads that are terminals (term_family.odin)
}

mcp_state_snapshot_destroy :: proc(snap: ^Mcp_State_Snapshot) {
	store_state_destroy(&snap.state)
	for p in snap.parent_ids do delete(p)
	delete(snap.parent_ids)
	for k in snap.kinds do delete(k)
	delete(snap.kinds)
	fam_mcp_terms_destroy(snap)
	snap^ = {}
}

// ── Target Mapping Helpers ───────────────────────────────────────────────────

mcp_target_from_provider :: proc(p: Agent_Provider) -> Mcp_Agent_Target {
	switch p {
	case .Claude: return .Claude
	case .Codex:  return .Codex
	case .Gemini: return .Agy
	case .Grok:   return .Cursor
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
// Builds Claude Code `--mcp-config` JSON using the daemon's loopback Streamable HTTP endpoint
// (`POST /mcp/_diri`) so each Claude thread doesn't spawn its own `diri-odin --mcp` child process.
mcp_build_claude_http_config_json :: proc(url, token: string, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"mcpServers":{"diri":{"type":"http","url":`)
	json_write_str(&sb, url)
	strings.write_string(&sb, `,"headers":{"Authorization":`)
	json_write_str(&sb, strings.concatenate({"Bearer ", token}, context.temp_allocator))
	strings.write_string(&sb, "}}}}")
	return strings.to_string(sb)
}

// Builds OpenCode `OPENCODE_CONFIG_CONTENT` JSON using the daemon's loopback Streamable HTTP endpoint.
mcp_build_opencode_http_config_json :: proc(url, token: string, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"mcp":{"diri":{"type":"remote","enabled":true,"url":`)
	json_write_str(&sb, url)
	strings.write_string(&sb, `,"headers":{"Authorization":`)
	json_write_str(&sb, strings.concatenate({"Bearer ", token}, context.temp_allocator))
	strings.write_string(&sb, "}}}}")
	return strings.to_string(sb)
}

// Builds Claude Code `--mcp-config` JSON for stdio fallback (`diri-odin --mcp`).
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
// Skips rewriting when the on-disk file already has identical bytes (avoids redundant disk sync
// and preserves mtime/inode across turns).
mcp_write_config_file_atomic :: proc(
	dir: string,
	filename: string,
	contents: string,
	allocator := context.allocator,
) -> (path: string, ok: bool) {
	if len(dir) == 0 || len(filename) == 0 do return "", false
	full := fmt.aprintf("%s/%s", dir, filename, allocator = allocator)
	if existing, rerr := os.read_entire_file_from_path(full, context.temp_allocator); rerr == nil && string(existing) == contents {
		return full, true
	}
	cdir := strings.clone_to_cstring(dir, context.temp_allocator)
	if diri_posix_mkdir_0700(cdir) != 0 {
		delete(full, allocator)
		return "", false
	}
	cfull := strings.clone_to_cstring(full, context.temp_allocator)
	bytes := transmute([]u8)contents
	if diri_atomic_write_file(cfull, raw_data(bytes), i32(len(bytes))) != 0 {
		delete(full, allocator)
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

	// Shared MCP servers (mcpx_inject.odin): entries next to Diri's own, in the agent's format.
	plan, has_plan := mcpx_inject_plan(spec.session_id)
	if has_plan && target == .Codex {
		append(&res.env_vars, Mcp_Env_Pair{strings.clone(MCPX_TOKEN_ENV, allocator), strings.clone(plan.token, allocator)})
	}

	switch target {
	case .Claude:
		cfg_json: string
		if http_url, http_tok, ok_http := mcpx_diri_http_endpoint(sock, spec.session_id, context.temp_allocator); ok_http {
			cfg_json = mcp_build_claude_http_config_json(http_url, http_tok, context.temp_allocator)
		} else {
			cfg_json = mcp_build_claude_config_json(exe, sock, spec.session_id, context.temp_allocator)
		}
		if has_plan do cfg_json = mcpx_splice(cfg_json, mcpx_claude_entries(&plan))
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
			if has_plan && plan.only_diri do append(&res.extra_args, strings.clone("--strict-mcp-config", allocator))
		}

	case .Codex:
		codex_args := mcp_build_codex_override_args(exe, sock, spec.session_id, allocator)
		for a in codex_args {
			append(&res.extra_args, a)
		}
		delete(codex_args)
		if has_plan do mcpx_codex_args(&plan, &res.extra_args, allocator)

	case .Agy:
		// `agy` CLI does NOT accept `--mcp-config` (it reads MCP servers from its own config / `agy mcp add`),
		// so expose the generated JSON path strictly via `DIRI_MCP_CONFIG` env without passing invalid CLI flags!
		cfg_json := mcp_build_claude_config_json(exe, sock, spec.session_id, context.temp_allocator)
		if has_plan do cfg_json = mcpx_splice(cfg_json, mcpx_claude_entries(&plan, exe))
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
		if has_plan do cfg_json = mcpx_splice(cfg_json, mcpx_claude_entries(&plan, exe))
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
		oc_json: string
		if http_url, http_tok, ok_http := mcpx_diri_http_endpoint(sock, spec.session_id, context.temp_allocator); ok_http {
			oc_json = mcp_build_opencode_http_config_json(http_url, http_tok, allocator)
		} else {
			oc_json = mcp_build_opencode_config_json(exe, sock, spec.session_id, allocator)
		}
		if has_plan {
			spliced := mcpx_splice(oc_json, mcpx_opencode_entries(&plan), allocator)
			delete(oc_json, allocator)
			oc_json = spliced
		}
		append(&res.env_vars, Mcp_Env_Pair{strings.clone("OPENCODE_CONFIG_CONTENT", allocator), oc_json})

	case .Cursor, .Generic:
		cfg_json := mcp_build_claude_config_json(exe, sock, spec.session_id, context.temp_allocator)
		if has_plan do cfg_json = mcpx_splice(cfg_json, mcpx_claude_entries(&plan, exe))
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
	if !store_state_parse_whole(sobj, &out.state) do return false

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
					out.state.threads[idx].wire.from = max(0, json_obj_int(tobj, "msg_from", 0)) // state_part.odin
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

mcp_uds_read_line :: proc(fd: i32, rx_buf: ^[dynamic]u8, timeout_ms: i32, allocator := context.temp_allocator) -> (line: string, ok: bool) {
	elapsed: i32 = 0
	tmp: [65536]u8
	seen := 0
	for {
		// First check if a complete line is already buffered
		if bi := rx_line_end(rx_buf[:], &seen); bi >= 0 {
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

// The daemon's answer to one op: its "mcp_result" line. A new connection is first sent the whole
// state, many megabytes for someone with many chats, so other lines are dropped as they arrive. Gives
// up after `quiet_ms` without a byte, or `max_ms` in all.
mcp_result_await :: proc(fd: i32, allocator: mem.Allocator, quiet_ms := 3000, max_ms := 15_000) -> (line: string, ok: bool) {
	HEAD :: 40 // "ev" comes first
	is_result :: proc(b: []u8) -> bool {return strings.contains(string(b[:min(len(b), HEAD)]), `"ev":"mcp_result"`)}
	rx := make([dynamic]u8, context.temp_allocator)
	tmp: [64 * 1024]u8
	skip := false // the rest of this line is someone else's
	start := time.tick_now()
	heard := start
	for time.duration_milliseconds(time.tick_since(heard)) < f64(quiet_ms) && time.duration_milliseconds(time.tick_since(start)) < f64(max_ms) {
		fds := [1]i32{fd}
		ready := [1]u8{0}
		if diri_fd_poll(raw_data(fds[:]), 1, 50, raw_data(ready[:])) <= 0 do continue
		k := diri_fd_read_nonblock(fd, raw_data(tmp[:]), i32(len(tmp)))
		if k < 0 do return "", false
		if k == 0 do continue
		heard = time.tick_now()
		rest := tmp[:k]
		for len(rest) > 0 {
			nl := strings.index_byte(string(rest), '\n')
			if !skip {
				append(&rx, ..(nl < 0 ? rest : rest[:nl]))
				if nl >= 0 && is_result(rx[:]) do return strings.clone(string(rx[:]), allocator), true
				skip = len(rx) >= HEAD && !is_result(rx[:])
			}
			if nl < 0 do break
			clear(&rx)
			skip = false
			rest = rest[nl + 1:]
		}
	}
	return "", false
}

// Every chat and terminal without messages, or only the chats a tool looks at, with their newest ones
// (state_part.odin). An older daemon sends all of it, which reads the same.
mcp_daemon_fetch_state :: proc(sock_path: string, out: ^Mcp_State_Snapshot, only: []string = nil, last := 0, reply := false, timeout_ms: i32 = 2500) -> (ok: bool, err_msg: string) {
	csock := strings.clone_to_cstring(sock_path, context.temp_allocator)
	fd := diri_uds_connect(csock)
	if fd < 0 {
		return false, fmt.tprintf("Cannot connect to Diri daemon socket at %s (is Diri running?)", sock_path)
	}
	defer diri_fd_close(fd)

	_ = daemon_send_line(fd, state_part_line(only, last, reply))

	rx: [dynamic]u8
	defer delete(rx)
	for _ in 0 ..< 16 {
		line, got := mcp_uds_read_line(fd, &rx, timeout_ms, context.temp_allocator)
		if !got do break
		if mcp_parse_state_frame(line, out) {
			fam_mcp_merge_terms(sock_path, out) // term_family.odin
			return true, ""
		}
	}
	return false, "Timed out waiting for Diri daemon state snapshot"
}

// How many messages a chat has, sent or not.
mcp_message_count :: proc(th: ^Store_Thread) -> int {return th.wire.from + len(th.messages)}

// Starting an agent is asked for once. A busy daemon can answer late, and asking again started a second
// agent on the same task.
MCP_START_WAIT_MS :: 3_500
MCP_START_UNKNOWN :: "Diri didn't answer in time, so the session may or may not have started. Check diri_list_sessions before you try again."

mcp_daemon_send_op_and_capture :: proc(
	sock_path: string,
	op_json: string,
	wait_ms: i32 = 450, // for each line
	allocator := context.temp_allocator,
	total_ms: i32 = 0, // for all of them; 0 = no limit
) -> (connected: bool, mcp_result_json: string, latest_state: Mcp_State_Snapshot, got_state: bool, err_msg: string) {
	csock := strings.clone_to_cstring(sock_path, context.temp_allocator)
	fd := diri_uds_connect(csock)
	if fd < 0 {
		return false, "", {}, false, fmt.tprintf("Cannot connect to Diri daemon socket at %s", sock_path)
	}
	defer diri_fd_close(fd)

	rx: [dynamic]u8
	defer delete(rx)

	// Two lines: a daemon that knows only the first still leaves the state out.
	_ = daemon_send_line(fd, GREET_QUIET_LINE)
	_ = daemon_send_line(fd, GREET_ANSWERS_LINE)

	if !daemon_send_line(fd, op_json) {
		return false, "", latest_state, got_state, "Failed writing command to Diri daemon socket"
	}

	// Listen briefly for either an explicit `ev:"mcp_result"` or updated `ev:"state"` broadcast
	has_result := fam_mcp_has_result(op_json) // term_family.odin
	// The daemon takes one line after another: once it answers this one, the op is done, with or
	// without something to say.
	if !has_result do _ = daemon_send_line(fd, `{"op":"ping"}`)
	from := time.tick_now()
	for n := 0; n < 64 || time.tick_since(from) < time.Duration(wait_ms) * time.Millisecond; n += 1 {
		line_ms := wait_ms
		if total_ms > 0 do line_ms = min(line_ms, total_ms - i32(time.duration_milliseconds(time.tick_since(from))))
		if line_ms <= 0 do break
		line, got := mcp_uds_read_line(fd, &rx, line_ms, context.temp_allocator)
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
		if ev_name == "pong" && !has_result {
			json.destroy_value(val)
			break
		}
		is_state := ev_name == "state" // ev_name goes with val
		json.destroy_value(val)
		if is_state {
			if mcp_parse_state_frame(line, &latest_state) {
				got_state = true
				if !has_result do break
			}
		}
	}

	return true, "", latest_state, got_state, ""
}

// ── MCP Tool Implementations ─────────────────────────────────────────────────

@(private = "file")
mcp_write_session_summary :: proc(sb: ^strings.Builder, snap: ^Mcp_State_Snapshot, idx: int) {
	if fam_mcp_write_summary(sb, snap, idx) do return // a terminal (term_family.odin)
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
	json_write_str(sb, len(th.model_id) > 0 ? th.model_id : model_default_id())
	strings.write_string(sb, ",\"model_label\":")
	json_write_str(sb, spec.label)
	strings.write_string(sb, ",\"provider\":")
	json_write_str(sb, provider_name(spec.provider))
	fmt.sbprintf(sb, ",\"group_idx\":%d,\"cwd\":", th.group_idx)
	json_write_str(sb, th.cwd)
	strings.write_string(sb, ",\"parent_session_id\":")
	json_write_str(sb, pid)
	strings.write_string(sb, ",\"running\":")
	strings.write_string(sb, thread_working(th) ? "true" : "false")
	strings.write_string(sb, ",\"pinned\":")
	strings.write_string(sb, th.pinned ? "true" : "false")
	strings.write_string(sb, ",\"archived\":")
	strings.write_string(sb, th.archived ? "true" : "false")
	fmt.sbprintf(sb, ",\"message_count\":%d,\"updated_at\":%d", mcp_message_count(th), th.updated_at)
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
			if strings.equal_fold(g.name, proj) || path_same(strings.trim_right(path_clean(g.path), "/"), strings.trim_right(path_clean(proj), "/")) do return gi
		}
		for g, gi in snap.state.groups do if contains_ci(g.name, proj) do return gi
	}
	// By its folder: the daemon finds that project, or adds it (session_project.odin).
	return len(cwd) > 0 ? -1 : 0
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
		if running_only && !thread_working(&th) do continue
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

// Resolves the model for `diri_open_session`. When the caller omits `model_id` (or passes
// "default") for a chat session, falls back to the user's last-used/default model from daemon
// prefs and then `model_default_id()` (never a stale hardcoded model).
mcp_open_session_resolve_model :: proc(kind, raw_model_in, prefs_default: string, allocator := context.temp_allocator) -> (spec: Model_Spec, explicit: bool, err: string) {
	raw_model := strings.trim_space(raw_model_in)
	if strings.equal_fold(raw_model, "default") do raw_model = ""
	if len(raw_model) == 0 && kind != "chat" && kind != "terminal" && kind != "shell" {
		raw_model = kind
	}
	if len(raw_model) > 0 {
		if resolved, matched := mention_resolve_model(raw_model); matched {
			return resolved, true, ""
		} else if strings.index_byte(raw_model, '/') >= 0 {
			return {}, true, fmt.aprintf("No agent or model called %s. Use agent/model, where agent is one of: %s", raw_model, acp_installed_names(), allocator = allocator)
		}
		return model_spec_by_id(raw_model), true, ""
	}
	def_mid := len(prefs_default) > 0 ? prefs_default : model_default_id()
	return model_spec_by_id(def_mid), false, ""
}

mcp_tool_open_session :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	kind := strings.trim_space(json_obj_str(args, "kind", "chat"))
	if len(kind) == 0 do kind = "chat"
	raw_model := strings.trim_space(json_obj_str(args, "model_id", ""))
	if kind != "browser" && kind != "note" {
		if _, _, merr := mcp_open_session_resolve_model(kind, raw_model, "", allocator); len(merr) > 0 {
			return merr, true
		}
	}

	cwd := path_expand_home(strings.trim_space(json_obj_str(args, "cwd", "")))
	if proj := path_expand_home(strings.trim_space(json_obj_str(args, "project", ""))); len(cwd) == 0 && path_abs(proj) do cwd = proj
	title := strings.trim_space(json_obj_str(args, "title", ""))
	prompt := strings.trim_space(json_obj_str(args, "prompt", ""))
	req_effort_raw := strings.trim_space(json_obj_str(args, "effort", ""))
	req_effort_lvl, ok_eff := effort_parse_or_default(req_effort_raw)
	if len(req_effort_raw) > 0 && !ok_eff {
		return strings.clone("Unknown effort level (use default, none, minimal, low, medium, high, xhigh, max, ultra, or persistent)", allocator), true
	}
	req_effort := effort_wire(req_effort_lvl)
	req_extra, _, ea_err := agent_extra_args_from_json(args, "extra_args", context.temp_allocator)
	if len(ea_err) > 0 do return strings.clone(ea_err, allocator), true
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
		strings.write_string(&op_sb, "{\"op\":\"open_tool_tab\",\"reuse\":true,\"kind\":")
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
	schema, schema_err := result_schema_arg(args) // session_result.odin
	if len(schema_err) > 0 do return strings.clone(schema_err, allocator), true
	if len(schema) > 0 {
		if kind != "chat" do return strings.clone("result_schema works with chats (kind chat) only.", allocator), true
		if len(prompt) == 0 do return strings.clone("result_schema needs a prompt.", allocator), true
		if len(host) > 0 && host != "local" do return strings.clone("result_schema isn't available for a session on a host yet.", allocator), true
	}
	worktree := json_obj_bool(args, "worktree", false)
	branch := strings.trim_space(json_obj_str(args, "branch", ""))
	base := strings.trim_space(json_obj_str(args, "base", ""))
	notify_on_completion := json_obj_bool(args, "notify_on_completion", false)

	// Default parent_session_id to caller when hosted inside a Diri session
	parent_sid := srv.caller_session_id
	if _, has_p := args["parent_session_id"]; has_p {
		parent_sid = strings.trim_space(json_obj_str(args, "parent_session_id", ""))
	}

	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	has_snap, _ := mcp_daemon_fetch_state(srv.sock_path, &snap)
	spec, explicit_model, _ := mcp_open_session_resolve_model(kind, raw_model, has_snap ? snap.state.prefs.default_model : "")
	gidx := has_snap ? mcp_resolve_group_idx(&snap, args, cwd) : json_obj_int(args, "group_idx", 0)
	if has_snap do fam_mcp_inherit(&snap, args, parent_sid, &gidx, &cwd)
	if len(cwd) == 0 && has_snap && gidx >= 0 && gidx < len(snap.state.groups) {
		cwd = snap.state.groups[gidx].path
	}
	// Its own git worktree, made here and not in the daemon: `git worktree add` on a big repository
	// takes seconds, and the daemon's loop serves every session.
	if worktree {
		if len(host) > 0 && host != "local" do return strings.clone("worktree isn't available for a session on a host yet. Leave it out, or open the session on this Mac.", allocator), true
		if len(cwd) == 0 do return strings.clone("worktree needs a folder: pass cwd or project.", allocator), true
		if g_mcp_worktree_seq == 0 do g_mcp_worktree_seq = int(os.get_pid() & 0xFFF) * 1000
		g_mcp_worktree_seq += 1
		path, made := checkout_create_worktree_direct(cwd, len(base) > 0 ? base : "HEAD", g_mcp_worktree_seq, context.temp_allocator, branch)
		if !made {
			return fmt.aprintf("Couldn't make a worktree of %s from %s%s. Check that it is a git repository, the base exists and the branch name is free.", cwd, len(base) > 0 ? base : "HEAD", len(branch) > 0 ? fmt.tprintf(" on branch %s", branch) : "", allocator = allocator), true
		}
		cwd = path
	}

	// Build structured `open_session` op for Diri 2.0 daemon
	op_sb: strings.Builder
	strings.builder_init(&op_sb, context.temp_allocator)
	strings.write_string(&op_sb, "{\"op\":\"open_session\",\"kind\":")
	json_write_str(&op_sb, kind)
	strings.write_string(&op_sb, ",\"model_id\":")
	json_write_str(&op_sb, explicit_model ? spec.id : "")
	if len(req_effort) > 0 {
		strings.write_string(&op_sb, ",\"effort\":")
		json_write_str(&op_sb, req_effort)
	}
	if len(req_extra) > 0 {
		strings.write_string(&op_sb, ",\"extra_args\":")
		json_write_str(&op_sb, req_extra)
	}
	fmt.sbprintf(&op_sb, ",\"group_idx\":%d,\"project_from_cwd\":%v,\"cwd\":", gidx, gidx < 0 && len(host) == 0)
	json_write_str(&op_sb, cwd)
	strings.write_string(&op_sb, ",\"title\":")
	json_write_str(&op_sb, title)
	strings.write_string(&op_sb, ",\"prompt\":")
	json_write_str(&op_sb, prompt)
	strings.write_string(&op_sb, ",\"parent_id\":")
	json_write_str(&op_sb, parent_sid)
	strings.write_string(&op_sb, ",\"caller_session_id\":")
	json_write_str(&op_sb, srv.caller_session_id)
	if len(schema) > 0 {
		strings.write_string(&op_sb, ",\"result_schema\":")
		strings.write_string(&op_sb, schema)
	}
	if notify_on_completion {
		strings.write_string(&op_sb, ",\"notify_on_completion\":true")
	}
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

	connected, mcp_res, after_snap, _, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), MCP_START_WAIT_MS, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(err_msg, allocator), true
	if len(mcp_res) == 0 do return strings.clone(MCP_START_UNKNOWN, allocator), true
	created_id, open_err := fam_mcp_result(mcp_res)
	if len(open_err) > 0 do return strings.clone(open_err, allocator), true
	if val, jerr := json.parse_string(mcp_res, allocator = context.temp_allocator); jerr == .None {
		if ro, is_o := val.(json.Object); is_o {
			if rm := strings.trim_space(json_obj_str(ro, "model_id", "")); len(rm) > 0 {
				spec = model_spec_by_id(rm)
			}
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
	if len(req_effort) > 0 {
		strings.write_string(&out, ",\"effort\":")
		json_write_str(&out, req_effort)
	}
	if len(req_extra) > 0 {
		strings.write_string(&out, ",\"extra_args\":")
		json_write_str(&out, req_extra)
	}
	strings.write_string(&out, ",\"parent_session_id\":")
	json_write_str(&out, parent_sid)
	strings.write_string(&out, ",\"split\":")
	json_write_str(&out, split_dir)
	strings.write_string(&out, ",\"cwd\":")
	json_write_str(&out, cwd)
	if notify_on_completion {
		strings.write_string(&out, ",\"notify_on_completion\":true")
	}
	strings.write_byte(&out, '}')
	return strings.to_string(out), false
}

// Worktrees this MCP server made, so several in one second get different names. Starts from the
// process id: each agent has its own server.
g_mcp_worktree_seq: int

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
	ok, err_msg := mcp_daemon_fetch_state(srv.sock_path, &snap, only = {sid})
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
	req_effort_raw := strings.trim_space(json_obj_str(args, "effort", ""))
	req_effort_lvl, ok_eff := effort_parse_or_default(req_effort_raw)
	if len(req_effort_raw) > 0 && !ok_eff {
		return strings.clone("Unknown effort level (use default, none, minimal, low, medium, high, xhigh, max, ultra, or persistent)", allocator), true
	}
	req_effort := effort_wire(req_effort_lvl)
	req_extra, _, ea_err := agent_extra_args_from_json(args, "extra_args", context.temp_allocator)
	if len(ea_err) > 0 do return strings.clone(ea_err, allocator), true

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
	if len(req_effort) > 0 {
		strings.write_string(&op_sb, ",\"effort\":")
		json_write_str(&op_sb, req_effort)
	}
	if len(req_extra) > 0 {
		strings.write_string(&op_sb, ",\"extra_args\":")
		json_write_str(&op_sb, req_extra)
	}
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
	ok, err_msg := mcp_daemon_fetch_state(srv.sock_path, &snap, only = {sid})
	if !ok do return strings.clone(err_msg, allocator), true

	ti := store_find_thread(&snap.state, sid)
	if ti < 0 {
		return fmt.aprintf("No such session: %s", sid, allocator = allocator), true
	}
	th := &snap.state.threads[ti]

	raw_model := strings.trim_space(json_obj_str(args, "model_id", ""))
	model_id := len(th.model_id) > 0 ? th.model_id : model_default_id()
	if len(raw_model) > 0 {
		if ms, matched := mention_resolve_model(raw_model); matched {
			model_id = ms.id
		} else {
			model_id = model_spec_by_id(raw_model).id
		}
	}

	post_to_parent := json_obj_bool(args, "post_to_parent", false)
	reply_preview := strings.trim_space(json_obj_str(args, "reply_to_preview", ""))
	steer := json_obj_bool(args, "steer", false)
	req_effort_raw := strings.trim_space(json_obj_str(args, "effort", ""))
	req_effort_lvl, ok_eff := effort_parse_or_default(req_effort_raw)
	if len(req_effort_raw) > 0 && !ok_eff {
		return strings.clone("Unknown effort level (use default, none, minimal, low, medium, high, xhigh, max, ultra, or persistent)", allocator), true
	}
	req_effort := effort_wire(req_effort_lvl)
	req_extra, has_extra, ea_err := agent_extra_args_from_json(args, "extra_args", context.temp_allocator)
	if len(ea_err) > 0 do return strings.clone(ea_err, allocator), true

	op_sb: strings.Builder
	strings.builder_init(&op_sb, context.temp_allocator)
	strings.write_string(&op_sb, "{\"op\":\"send\",\"tool\":true,\"thread_id\":")
	json_write_str(&op_sb, sid)
	if steer do strings.write_string(&op_sb, ",\"mode\":\"steer\"")
	else do strings.write_string(&op_sb, ",\"mode\":\"queue\"") // the person's composer setting is for what they type
	if len(req_effort_raw) > 0 && len(req_effort) == 0 do req_effort = "default" // asked for, unlike no effort (agent_send_effort)
	fmt.sbprintf(&op_sb, ",\"group_idx\":%d,\"model_id\":", th.group_idx)
	json_write_str(&op_sb, model_id)
	if len(req_effort) > 0 {
		strings.write_string(&op_sb, ",\"effort\":")
		json_write_str(&op_sb, req_effort)
	}
	if has_extra {
		strings.write_string(&op_sb, ",\"extra_args\":")
		json_write_str(&op_sb, req_extra)
	}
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

	connected, sent, after_snap, _, send_err := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), 3_000, context.temp_allocator, total_ms = 3_000)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(send_err, allocator), true
	delivery, restarted, refused := agent_send_read_result(sent)
	if len(refused) > 0 do return strings.clone(refused, allocator), true

	out: strings.Builder
	strings.builder_init(&out, allocator)
	strings.write_string(&out, "{\"ok\":true,\"session_id\":")
	json_write_str(&out, sid)
	strings.write_string(&out, ",\"model_id\":")
	json_write_str(&out, model_id)
	strings.write_string(&out, ",\"sender_session_id\":")
	json_write_str(&out, srv.caller_session_id)
	strings.write_string(&out, ",\"delivery\":")
	json_write_str(&out, delivery)
	if restarted do strings.write_string(&out, ",\"restarted\":true")
	if delivery == AGENT_DELIVERY_UNKNOWN do strings.write_string(&out, ",\"note\":\"Diri didn't say what happened to it. Check with diri_read_session before sending it again.\"")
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
	req_effort_raw := strings.trim_space(json_obj_str(args, "effort", ""))
	req_effort_lvl, ok_eff := effort_parse_or_default(req_effort_raw)
	if len(req_effort_raw) > 0 && !ok_eff {
		return strings.clone("Unknown effort level (use default, none, minimal, low, medium, high, xhigh, max, ultra, or persistent)", allocator), true
	}
	req_effort := effort_wire(req_effort_lvl)
	if len(req_effort_raw) == 0 && target_spec.effort == .Low {
		req_effort = "low"
	}
	req_extra, has_extra, ea_err := agent_extra_args_from_json(args, "extra_args", context.temp_allocator)
	if len(ea_err) > 0 do return strings.clone(ea_err, allocator), true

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
	if len(req_effort) > 0 {
		strings.write_string(&op_sb, ",\"effort\":")
		json_write_str(&op_sb, req_effort)
	}
	if has_extra {
		strings.write_string(&op_sb, ",\"extra_args\":")
		json_write_str(&op_sb, req_extra)
	}
	strings.write_byte(&op_sb, '}')

	connected, mcp_res, after_snap, _, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(op_sb), MCP_START_WAIT_MS, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(err_msg, allocator), true
	if len(mcp_res) == 0 do return strings.clone(MCP_START_UNKNOWN, allocator), true
	child_id, tag_err := fam_mcp_result(mcp_res)
	if len(tag_err) > 0 do return strings.clone(tag_err, allocator), true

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

// Its own words: another agent's replies in this chat (group_chat.odin) only when it has none.
mcp_latest_assistant_response :: proc(th: ^Store_Thread) -> string {
	#reverse for &m in th.messages do if !m.from_user && len(m.text) > 0 && !group_is_block(&m) do return m.text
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
	has_from := "from_index" in args
	has_to := "to_index" in args
	from_index := max(0, json_obj_int(args, "from_index", 0))
	to_index := max(0, json_obj_int(args, "to_index", 0))
	fetch_last := (has_from || has_to) ? 100_000 : last_n

	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	ok, err_msg := mcp_daemon_fetch_state(srv.sock_path, &snap, only = {sid}, last = fetch_last, reply = true)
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
	end_idx := len(th.messages)
	if has_from || has_to {
		lo := has_from ? from_index : max(0, to_index - last_n + 1)
		hi := has_to ? to_index : (lo + last_n - 1)
		if hi < lo do hi = lo
		start_idx = clamp(lo - th.wire.from, 0, len(th.messages))
		end_idx = clamp(hi - th.wire.from + 1, start_idx, len(th.messages))
	}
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
	strings.write_string(&sb, thread_working(th) ? "true" : "false")
	strings.write_string(&sb, ",\"last_error\":")
	json_write_str(&sb, th.last_error)
	result_write_fields(&sb, th, !thread_working(th)) // session_result.odin
	strings.write_string(&sb, ",\"latest_response\":")
	json_write_str(&sb, latest)
	fmt.sbprintf(&sb, ",\"total_messages\":%d,\"messages\":[", mcp_message_count(th))

	budget := max_chars
	emitted := 0
	for i in start_idx ..< end_idx {
		m := &th.messages[i]
		txt := m.text
		if len(txt) > budget {
			if budget <= 0 do break
			txt = txt[:utf8_prefix_len(txt, budget)]
		}
		budget -= len(txt)
		if emitted > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, "{{\"index\":%d,\"role\":", th.wire.from + i)
		json_write_str(&sb, m.from_user ? "user" : "assistant")
		strings.write_string(&sb, ",\"model_id\":")
		json_write_str(&sb, m.model_id)
		strings.write_string(&sb, ",\"text\":")
		json_write_str(&sb, txt)
		if len(m.attachments) > 0 { // "[Image N]" or "[File N]" in the text is the Nth, or the one with number N where quotes have some
			strings.write_string(&sb, ",\"attachments\":[")
			for p, k in m.attachments {
				if k > 0 do strings.write_byte(&sb, ',')
				json_write_str(&sb, p)
			}
			strings.write_byte(&sb, ']')
			if quotes := user_msg_quote_mask(m); quotes != 0 {
				strings.write_string(&sb, ",\"attachment_numbers\":[")
				for k in 0 ..< len(m.attachments) {
					if k > 0 do strings.write_byte(&sb, ',')
					strings.write_int(&sb, inline_att_num(k, quotes))
				}
				strings.write_byte(&sb, ']')
			}
		}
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
	fmt.sbprintf(&sb, "],\"child_count\":%d,\"side_panes\":", c_count)
	strings.write_string(&sb, side_panes_fetch(srv, context.temp_allocator)) // side_panes.odin
	strings.write_byte(&sb, '}')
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
	ok, err_msg := mcp_daemon_fetch_state(srv.sock_path, &snap, only = {srv.caller_session_id})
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
	strings.write_string(&op_sb, "{\"op\":\"open_tool_tab\",\"kind\":\"browser\",\"reuse\":true,\"tab\":")
	json_write_str(&op_sb, strings.trim_space(json_obj_str(args, "tab", "")))
	strings.write_string(&op_sb, ",\"url\":")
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
	note_doc_to_json(&sb, &doc, local = false)
	strings.write_string(&sb, ",\"markdown\":")
	json_write_str(&sb, md)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb), false
}

// A stale block update, deletion or replacement must not be blindly
// replayed against new content, even when the block number still exists.
@(private = "file")
mcp_notes_save :: proc(doc: ^Note_Doc, dir: string) -> string {
	switch note_doc_write(doc, dir, wait = true) {
	case .Saved: return ""
	case .Busy: return "Note is busy. Try again."
	case .Changed: return "Note changed. Read it again before editing."
	case .Failed: return "Failed to save note"
	}
	return ""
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

	if err := mcp_notes_save(&doc, dir); len(err) > 0 do return strings.clone(err, allocator), true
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
	if err := mcp_notes_save(&doc, dir); len(err) > 0 do return strings.clone(err, allocator), true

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
	if err := mcp_notes_save(&doc, dir); len(err) > 0 do return strings.clone(err, allocator), true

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
	if err := mcp_notes_save(&doc, dir); len(err) > 0 do return strings.clone(err, allocator), true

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
	note_doc_replace_markdown(&doc, md)
	delete(doc.last_editor)
	doc.last_editor = strings.clone(mcp_notes_resolve_editor_label(srv))
	if err := mcp_notes_save(&doc, dir); len(err) > 0 do return strings.clone(err, allocator), true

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
			akind := outbound_action_parse(strings.trim_space(json_obj_str(obj, "action_kind", "")))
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

	// A reply can take 15 s to fail, and the agent must not hear that it was sent.
	sends := strings.has_prefix(op_json, `{"op":"events_reply"`)
	connected, mcp_res, after_snap, _, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, op_json, sends ? 20_000 : 600, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after_snap)
	if !connected do return strings.clone(err_msg, allocator), true
	if len(mcp_res) > 0 do return strings.clone(mcp_res, allocator), false
	if sends do return strings.clone("No answer yet. It may or may not have been sent, so check before sending it again.", allocator), true
	return strings.clone(`{"ok":true}`, allocator), false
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
	if r, e, ok := events_mcp_dispatch(srv, tool_name, args, allocator); ok do return r, e // events_mcp.odin
	if r, e, ok := setup_mcp_dispatch(srv, tool_name, args, allocator); ok do return r, e // setup_card.odin
	if r, e, ok := fam_mcp_dispatch(srv, tool_name, args, allocator); ok do return r, e // terminals (term_family.odin)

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
		defer fam_mcp_seen(srv, args) // term_family.odin
		return mcp_tool_read_session(srv, args, allocator)
	case "diri_wait_for_session", "wait_for_agent":
		defer fam_mcp_seen(srv, args)
		return mcp_tool_wait_for_session(srv, args, allocator)
	case "diri_whoami", "whoami":
		return mcp_tool_whoami(srv, allocator)
	case "diri_list_children", "list_children":
		return mcp_tool_list_children(srv, args, allocator)
	case "diri_submit_result":
		return mcp_tool_submit_result(srv, args, allocator) // session_result.odin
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
	case "diri_events_list_sources": // older name; the plain list never carries tokens
		r, e, _ := events_mcp_dispatch(srv, "diri_list_event_sources", args, allocator)
		return r, e
	case "diri_events_list_routes":
		r, e, _ := events_mcp_dispatch(srv, "diri_list_routes", args, allocator)
		return r, e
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
	case "diri_mcp_servers_list", "diri_mcp_server_add", "diri_mcp_server_change": // mcpx_ask.odin
		return mcpx_tool_call(srv, tool_name, args, allocator)
	case "diri_schedule_agent", "schedule_agent": // schedules_mcp.odin
		return mcp_tool_schedule_agent(srv, args, allocator)
	case "diri_list_schedules", "list_schedules":
		return mcp_tool_list_schedules(srv, args, allocator)
	case "diri_delete_schedule", "delete_schedule":
		return mcp_tool_delete_schedule(srv, args, allocator)
	case "diri_agent_defaults":
		return mcp_tool_agent_defaults(srv, args, allocator)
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
	// In the model's context on every turn of every session: keep it short and the same bytes each
	// time. Codex shows only the first 250 characters, so the abilities come first.
	instructions := "Inside Diri: tools manage sessions/terminals, @tag models (diri_tag_agent), schedule runs (diri_schedule_agent), webhooks/Slack (diri_connect_source, diri_create_route, diri://events-setup), browsers, notes, panes (diri_whoami). Setup/MCP: diri_integrations_search, diri_request_setup, diri_mcp_tools. Visuals: ```visual (<card>,<metrics>/<stat>,<bars>/<bar>,<line>/<series>,<spark>,<progress>,<kv>,<steps>,<flow>,<compare>,<callout>; diri://visual-guide). Media: ![](path.mp4)."

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"protocolVersion\":")
	json_write_str(&sb, ver)
	strings.write_string(&sb, ",\"capabilities\":{\"tools\":{},\"resources\":{}},\"serverInfo\":{\"name\":")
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
		`{"name":"diri_list_sessions","description":"List projects and their chats and terminals: parents, models, folders, running or not.","inputSchema":{"type":"object","properties":{"include_archived":{"type":"boolean"},"running_only":{"type":"boolean"},"project":{"type":"string","description":"Project name or path substring."},"parent_session_id":{"type":"string","description":"Only direct children of this session."}}}},` +
		`{"name":"diri_open_session","description":"Open a chat, terminal agent, browser or note tab, with optional prompt, worktree, host or split.","inputSchema":{"type":"object","properties":{"kind":{"type":"string","enum":["chat","claude","codex","gemini","agy","pi","opencode","cursor","amp","terminal","shell","browser","note"]},"url":{"type":"string"},"note_id":{"type":"string"},"model_id":{"type":"string","description":"Model ID, @alias, <agent>:default, or agent/model."},"effort":{"type":"string"},"extra_args":{"description":"Extra CLI flags."},"cwd":{"type":"string"},"project":{"type":"string"},"group_idx":{"type":"integer"},"title":{"type":"string"},"prompt":{"type":"string"},"parent_session_id":{"type":"string"},"result_schema":{"type":"object","description":"Chat only: JSON Schema its result must match."},"worktree":{"type":"boolean"},"branch":{"type":"string"},"base":{"type":"string"},"split":{"type":"string","enum":["none","left","right","bottom"]},"host":{"type":"string","description":"SSH host from diri_list_hosts (chat only)."},"notify_on_completion":{"type":"boolean"}}}},` +
		`{"name":"diri_list_hosts","description":"List connected SSH hosts and how many chats run on each.","inputSchema":{"type":"object","properties":{}}},` +
		`{"name":"diri_open_sessions","description":"Open several chats nested under this one. Pass sessions or count + shared args ({shared}, {n}).","inputSchema":{"type":"object","properties":{"sessions":{"type":"array","items":{"type":"object"}},"count":{"type":"integer"},"host":{"type":"string"},"model_id":{"type":"string"},"effort":{"type":"string"},"extra_args":{},"prompt":{"type":"string"},"title":{"type":"string"},"cwd":{"type":"string"},"parent_session_id":{"type":"string"},"result_schema":{"type":"object"}}}},` +
		`{"name":"diri_close_session","description":"Stop and close a session. Not the calling one.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string"},"force":{"type":"boolean"}},"required":["session_id"]}},` +
		`{"name":"diri_split_pane","description":"Show an existing or new session in a split pane.","inputSchema":{"type":"object","properties":{"direction":{"type":"string","enum":["left","right","bottom"]},"session_id":{"type":"string"},"target_session_id":{"type":"string"},"kind":{"type":"string","description":"As diri_open_session."},"model_id":{"type":"string"},"effort":{"type":"string"},"extra_args":{},"cwd":{"type":"string"},"prompt":{"type":"string"}},"required":["direction"]}},` +
		`{"name":"diri_send_message","description":"Send a prompt to an existing session.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string"},"prompt":{"type":"string"},"steer":{"type":"boolean","description":"Mid-turn: deliver now, not after the turn."},"unqueue":{"type":"boolean","description":"Take back your queued ones."},"model_id":{"type":"string"},"effort":{"type":"string"},"extra_args":{},"post_to_parent":{"type":"boolean"},"reply_to_preview":{"type":"string"}},"required":["session_id","prompt"]}},` +
		`{"name":"diri_tag_agent","description":"Ask another model (@Fast, @Claude, @Opus, @Haiku, @Codex, @Gemini, @Neon): opens a child session and posts its reply in the parent chat.","inputSchema":{"type":"object","properties":{"agent":{"type":"string"},"prompt":{"type":"string"},"effort":{"type":"string"},"extra_args":{},"parent_session_id":{"type":"string"},"cwd":{"type":"string"},"split":{"type":"string","enum":["none","left","right","bottom"]},"wait":{"type":"boolean"},"timeout_s":{"type":"number"}},"required":["agent","prompt"]}},` +
		`{"name":"diri_read_session","description":"Read a session's messages, status and final reply.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string"},"last_n":{"type":"integer","description":"Default 10: the latest."},"from_index":{"type":"integer","description":"Both 0-based, inclusive."},"to_index":{"type":"integer"},"include_steps":{"type":"boolean"},"max_chars":{"type":"integer","description":"Default 16000."}},"required":["session_id"]}},` +
		`{"name":"diri_wait_for_session","description":"Wait until a session finishes its turn, then return its final reply. session_ids: until any finishes; call again with remaining. mode notify: end your turn; the reply starts your next.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string"},"session_ids":{"type":"array","items":{"type":"string"}},"timeout_s":{"type":"number","description":"Default 300."},"poll_ms":{"type":"integer","description":"Default 120."},"mode":{"type":"string","enum":["wait","notify","cancel"]}}}},` +
		`{"name":"diri_whoami","description":"The calling session (ID, parent, children) and what the split panes beside it show. Call when the user says 'this' or 'here'.","inputSchema":{"type":"object","properties":{}}},` +
		`{"name":"diri_list_children","description":"List the sessions nested under this one.","inputSchema":{"type":"object","properties":{"parent_session_id":{"type":"string","description":"Default: the calling session."},"include_archived":{"type":"boolean"}}}},` +
		`{"name":"diri_report_to_parent","description":"Post a mid-turn update, blocker or result. Chats auto-relay final replies; terminals use this.","inputSchema":{"type":"object","properties":{"summary":{"type":"string"},"status":{"type":"string","enum":["update","done","blocked","failed"],"description":"Default: done."},"details":{"type":"string"},"parent_session_id":{"type":"string"}},"required":["summary"]}},` +
		`{"name":"diri_submit_result","description":"Hand in the typed result your prompt asked for.","inputSchema":{"type":"object","properties":{"result":{}},"required":["result"]}},` +
		`{"name":"diri_open_browser","description":"Show a page in this chat's browser tab; later calls reuse or reload it.","inputSchema":{"type":"object","properties":{"url":{"type":"string"},"split":{"type":"string","enum":["right","left","bottom","none"],"default":"right"},"title":{"type":"string"},"tab":{"type":"string","description":"Names a second tab to keep."},"target_session_id":{"type":"string"}},"required":["url"]}},` +
		`{"name":"diri_notes_list","description":"List notes: IDs, titles, projects, last editor.","inputSchema":{"type":"object","properties":{"project_path":{"type":"string","description":"Filter by project path or title."}}}},` +
		`{"name":"diri_notes_read","description":"Read a note as blocks (with block IDs) and Markdown.","inputSchema":{"type":"object","properties":{"note_id":{"type":"string"}},"required":["note_id"]}},` +
		`{"name":"diri_notes_create","description":"Create a note from Markdown or typed blocks, and show it beside the user. Block types: paragraph, heading_1..3, bulleted_list, numbered_list, todo_item, toggle, quote, callout, code_block, divider, table, math_equation.","inputSchema":{"type":"object","properties":{"title":{"type":"string"},"icon":{"type":"string","description":"Emoji or icon name."},"project_path":{"type":"string"},"markdown":{"type":"string"},"blocks":{"type":"array","items":{"type":"object"},"description":"[{type, text, detail, lang, icon, checked, indent}]"},"open_in_split":{"type":"string","enum":["right","left","bottom","tab","none"],"description":"Default: right."}},"required":["title"]}},` +
		`{"name":"diri_notes_append","description":"Add Markdown or typed blocks to a note.","inputSchema":{"type":"object","properties":{"note_id":{"type":"string"},"markdown":{"type":"string"},"blocks":{"type":"array","items":{"type":"object"},"description":"[{type, text, detail, lang, icon, checked, indent}]"},"after_block_id":{"type":"string","description":"Insert after this block (default: at the end)."}},"required":["note_id"]}},` +
		`{"name":"diri_notes_update_block","description":"Change one block of a note, or the note's title.","inputSchema":{"type":"object","properties":{"note_id":{"type":"string"},"block_id":{"type":"string"},"type":{"type":"string"},"text":{"type":"string"},"checked":{"type":"boolean","description":"For todo_item."},"lang":{"type":"string","description":"For code_block."},"detail":{"type":"string","description":"For toggle."},"icon":{"type":"string","description":"For callout."},"title":{"type":"string","description":"New note title."}},"required":["note_id","block_id"]}},` +
		`{"name":"diri_notes_delete_block","description":"Delete one block of a note.","inputSchema":{"type":"object","properties":{"note_id":{"type":"string"},"block_id":{"type":"string"}},"required":["note_id","block_id"]}},` +
		`{"name":"diri_notes_replace","description":"Replace a note's whole content with Markdown.","inputSchema":{"type":"object","properties":{"note_id":{"type":"string"},"markdown":{"type":"string"},"title":{"type":"string","description":"New title."}},"required":["note_id","markdown"]}},` +
		`{"name":"diri_events_log","description":"Recent events and what happened to each.","inputSchema":{"type":"object","properties":{"limit":{"type":"integer","description":"Default 30."},"source":{"type":"string"},"outcome":{"type":"string"}}}},` +
		`{"name":"diri_events_replay","description":"Run a past event through the routes again.","inputSchema":{"type":"object","properties":{"log_id":{"type":"string","description":"From diri_events_log."}},"required":["log_id"]}},` +
		MCPX_TOOLS_JSON + `,` +
		`{"name":"diri_events_reply","description":"Reply outside Diri (Slack, WhatsApp, iMessage, Telegram, GitHub, Linear, webhook). Waits for OK on untrusted events.","inputSchema":{"type":"object","properties":{"action_kind":{"type":"string","enum":["slack_reply","whatsapp_reply","imessage_reply","telegram_reply","github_comment","linear_comment","webhook_post"]},"source_name":{"type":"string","description":"Source or MCP server name/ID."},"target_label":{"type":"string","description":"Destination label, e.g. #eng-bugs."},"channel_or_url":{"type":"string","description":"Channel/chat ID, JID, or URL."},"thread_ts_or_ref":{"type":"string","description":"Thread/reply ID, repo#num, or issue ID."},"text":{"type":"string"},"thread_id":{"type":"string","description":"Default: calling session."}},"required":["text"]}}` +
		`,` + SCHED_MCP_TOOLS_JSON + // schedules_mcp.odin
		`,` + EVENTS_MCP_TOOLS_JSON + // events_mcp.odin
		`,` + FAM_MCP_TOOLS_JSON + // term_family.odin
		`,` + SETUP_MCP_TOOLS_JSON + // setup_card.odin
		`,{"name":"diri_agent_defaults","description":"Get or set per-agent default model, effort, and CLI args.","inputSchema":{"type":"object","properties":{"agent":{"type":"string","enum":["claude","codex","gemini"]},"default_model":{"type":"string"},"effort":{"type":"string"},"extra_args":{}}}}` +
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

	case "resources/list":
		if !has_id do return "", false
		return mcp_jsonrpc_success(id_val, has_id, `{"resources":[{"uri":"diri://visual-guide","name":"Inline visual syntax","description":"Tag syntax for visual fenced blocks rendered natively by Diri.","mimeType":"text/plain"},{"uri":"diri://events-setup","name":"Event sources and webhooks setup guide","description":"Step-by-step setup for Slack (Socket Mode manifest or Events API), GitHub, Linear, Sentry, Vercel, generic webhooks, and local tunnels.","mimeType":"text/plain"}]}`, allocator), true

	case "resources/read":
		if !has_id do return "", false
		uri := has_params_obj ? json_obj_str(params_obj, "uri", "") : ""
		text := ""
		switch uri {
		case "diri://visual-guide":
			text = visual_prompt_text()
		case "diri://events-setup":
			text = events_setup_guide_text()
		case:
			return mcp_jsonrpc_error(id_val, has_id, -32602, "Unknown resource URI", allocator), true
		}
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"contents":[{"uri":`)
		json_write_str(&sb, uri)
		strings.write_string(&sb, `,"mimeType":"text/plain","text":`)
		json_write_str(&sb, text)
		strings.write_string(&sb, `}]}`)
		return mcp_jsonrpc_success(id_val, has_id, strings.to_string(sb), allocator), true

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
		if mcpx_is_late_tool(tname) do return mcpx_late_rpc(srv, trimmed, allocator), true // mcpx_late.odin: the server's own answer, images included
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

	crash_arm(dl_private_dir("", eff_sock), "mcp") // crash_reports.odin
	crash_test_from_env("mcp")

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

	stdin_fd := [1]i32{diri_stdio_fd(0)} // not 0 on Windows (daemon_win32.c)
	g_mcp_stdout_fd = diri_stdio_fd(1)
	if stdin_fd[0] < 0 || g_mcp_stdout_fd < 0 do return 1
	ready := [1]u8{0}

	for {
		pr := diri_fd_poll(raw_data(stdin_fd[:]), 1, 500, raw_data(ready[:]))
		if pr <= 0 || ready[0] == 0 {
			continue
		}
		// Read once per poll wakeup so blocking stdin never stalls between messages
		n := diri_fd_read_nonblock(stdin_fd[0], raw_data(tmp[:]), i32(len(tmp)))
		if n < 0 {
			// EOF on stdin -> process any trailing partial line and exit cleanly
			if len(rx_buf) > 0 {
				if reply, has_reply := mcp_handle_jsonrpc_line(&srv, string(rx_buf[:]), context.temp_allocator); has_reply {
					_ = mcp_write_reply(reply)
				}
			}
			mcp_waits_drain()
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
			if !mcp_wait_take(&srv, line) { // mcp_wait.odin
				reply, has_reply := mcp_handle_jsonrpc_line(&srv, line, context.temp_allocator)
				if has_reply && !mcp_write_reply(reply) do return 0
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

// Every array in a schema says what it holds. Gemini checks all tools before each reply, so one that
// doesn't fails the whole chat (2.0.20).
@(private = "file")
mcp_schema_arrays_typed :: proc(v: json.Value) -> bool {
	#partial switch x in v {
	case json.Array:
		for item in x do if !mcp_schema_arrays_typed(item) do return false
	case json.Object:
		if t, ok := x["type"].(json.String); ok && t == "array" && !("items" in x) do return false
		for _, val in x do if !mcp_schema_arrays_typed(val) do return false
	}
	return true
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
		"diri_submit_result",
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
		testing.expectf(t, mcp_schema_arrays_typed(schema), "%s: an array without `items` makes Gemini refuse every message", name)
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

@(test)
test_open_session_default_model_uses_prefs_or_catalog_not_haiku :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()

	// 1. Omitted model_id for chat uses the user's last-used/default model when set.
	s1, exp1, err1 := mcp_open_session_resolve_model("chat", "", "gemini-4-neon-high")
	testing.expect_value(t, err1, "")
	testing.expect_value(t, exp1, false)
	testing.expect_value(t, s1.id, "gemini-4-neon-high")

	// 2. Omitted model_id with empty prefs falls back to the top catalog model (Opus), never Haiku 4.5.
	s2, exp2, err2 := mcp_open_session_resolve_model("chat", "", "")
	testing.expect_value(t, err2, "")
	testing.expect_value(t, exp2, false)
	testing.expect_value(t, s2.id, "claude-opus-5-5")
	testing.expect(t, !strings.contains(s2.id, "haiku"), "default model must never be haiku")

	// 3. Explicit "default" behaves the same as omitted.
	s3, exp3, err3 := mcp_open_session_resolve_model("chat", "default", "gpt-6.2-sol")
	testing.expect_value(t, err3, "")
	testing.expect_value(t, exp3, false)
	testing.expect_value(t, s3.id, "gpt-6.2-sol")

	// 4. Explicit alias ("opus", "claude") resolves explicitly.
	s4, exp4, err4 := mcp_open_session_resolve_model("chat", "opus", "gemini-4-neon-high")
	testing.expect_value(t, err4, "")
	testing.expect_value(t, exp4, true)
	testing.expect_value(t, s4.id, "claude-opus-5-5")

	// 5. Daemon open_session with empty model_id uses prefs.default_model, or catalog default when empty.
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		delete(d.reap_pids); delete(d.reap_hard)
		store_state_destroy(&d.state)
	}
	append(&d.state.groups, Store_Group{name = strings.clone("diri"), path = strings.clone("/tmp/diri")})
	delete(d.state.prefs.default_model)
	d.state.prefs.default_model = strings.clone("gemini-4-neon-high")

	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","model_id":"","group_idx":0,"title":"Child from prefs"}`)
	testing.expect_value(t, len(d.state.threads), 1)
	if len(d.state.threads) >= 1 {
		testing.expect_value(t, d.state.threads[0].model_id, "gemini-4-neon-high")
	}

	delete(d.state.prefs.default_model)
	d.state.prefs.default_model = strings.clone("")
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","model_id":"","group_idx":0,"title":"Child from catalog"}`)
	testing.expect_value(t, len(d.state.threads), 2)
	if len(d.state.threads) >= 2 {
		testing.expect_value(t, d.state.threads[0].model_id, "claude-opus-5-5")
	}
}
