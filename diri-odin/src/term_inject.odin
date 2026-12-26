package diri

// What a terminal's agent gets from Diri when it starts, new or resumed: the Diri tools and, when
// its driver is installed, computer use. The terminal's id goes along, so the tools know who is
// calling (diri_whoami, sessions it opens nest under its row).
//
// Arguments are appended to the agent's argv; environment variables go through `/usr/bin/env K=V`
// in front of it, so nothing is ever built as a shell string and the daemon's own environment is
// untouched. Nothing is written to the agent's own settings (~/.claude, ~/.codex).
//
// An agent that exits with an error within TERM_INJECT_QUICK_S, before anyone typed into it, is
// started once more without any of this: an older version may not know the flags, and a resume must
// never fail because of them.

import "core:fmt"
import "core:os"
import "core:strings"

TERM_INJECT_QUICK_S :: f64(5)

// Set by whoever owns the terminal before it spawns. Without an id (a terminal the app runs itself,
// no daemon) the tools work but the caller is unknown.
Term_Inject_State :: struct {
	id_buf:   [64]u8,
	id_len:   int,
	sock:     string, // the daemon's main socket, owned by the daemon; "" = the default one
	injected: bool,   // the running process was started with the extra arguments
	plain:    bool,   // start the next one without them
	typed:    bool,   // input reached the running process
	resume:     [256]u8, // resume id of the running process (terminals the app runs itself)
	resume_len: int,
	model_buf:  [128]u8, // optional per-session model override (agent_defaults.odin)
	model_len:  int,
	effort:     Effort_Level,
	extra_buf:  [512]u8, // optional per-session extra CLI launch arguments
	extra_len:  int,
}

term_inject_set_launch_opts :: proc(ts: ^Term_Session, model_id: string, effort: Effort_Level, extra_args: string) {
	ts.inj.model_len = copy(ts.inj.model_buf[:], strings.trim_space(model_id))
	ts.inj.effort = effort
	ts.inj.extra_len = copy(ts.inj.extra_buf[:], strings.trim_space(extra_args))
}

@(private = "file")
term_tui_provider :: proc(agent: Tui_Agent_Kind) -> (Agent_Provider, bool) {
	#partial switch agent {
	case .Claude:               return .Claude, true
	case .Codex:                return .Codex, true
	case .Gemini, .Antigravity: return .Gemini, true
	}
	return .Claude, false
}

term_inject_id :: proc(ts: ^Term_Session) -> string {return string(ts.inj.id_buf[:ts.inj.id_len])}

term_inject_set_owner :: proc(ts: ^Term_Session, id, daemon_sock: string) {
	ts.inj.id_len = copy(ts.inj.id_buf[:], id)
	ts.inj.sock = daemon_sock
}

// The one call site of each spawn path. `argv` has no trailing nil yet; the result has one.
term_inject_argv :: proc(ts: ^Term_Session, agent: Tui_Agent_Kind, argv: []cstring) -> []cstring {
	out := make([dynamic]cstring, 0, len(argv) + 24, context.temp_allocator)
	plain := ts.inj.plain
	ts.inj.plain = false
	ts.inj.injected = false
	ts.inj.typed = false
	is_shell := agent == .Shell || agent == .Generic
	id := term_inject_id(ts)

	if is_shell || plain {
		if len(id) > 0 { // a program started by hand can still tell which terminal it is in
			append(&out, cstring("/usr/bin/env"))
			append(&out, fmt.ctprintf("DIRI_SESSION_ID=%s", id), fmt.ctprintf("DIRIJOR_SESSION_ID=%s", id))
			if len(ts.inj.sock) > 0 do append(&out, fmt.ctprintf("DIRI_SOCKET=%s", ts.inj.sock), fmt.ctprintf("DIRIJOR_SOCKET=%s", ts.inj.sock))
			exe := mcp_resolve_exe_path("", context.temp_allocator)
			if len(exe) > 0 do append(&out, fmt.ctprintf("DIRI_CLI=%s", exe))
			if HAS_BROWSER && os.get_env("DIRI_NO_BROWSER_SHIM", context.temp_allocator) != "1" {
				if shim, ok := term_browser_ensure_shim("", exe, context.temp_allocator); ok {
					append(&out, fmt.ctprintf("BROWSER=%s", shim))
				}
			}
		}
		for a in argv do if a != nil do append(&out, a)
		if plain && agent == .Claude { // the arguments go, but a sandbox isn't dropped without a word
			if _, sandbox := agent_defaults_claude(); CLAUDE_HAS_SANDBOX && sandbox != .Off {
				append(&out, cstring("--settings"), strings.clone_to_cstring(claude_settings_own({sandbox = sandbox}, false), context.temp_allocator))
			}
		}
		append(&out, nil)
		return out[:]
	}

	inj := mcp_inject_env_and_args(
		mcp_target_from_tui_kind(agent),
		Mcp_Inject_Spec{session_id = id, sock_path = ts.inj.sock},
		true,
		context.temp_allocator,
	)
	append(&out, cstring("/usr/bin/env"))
	for e in inj.env_vars do append(&out, fmt.ctprintf("%s=%s", e.key, e.value))
	if HAS_BROWSER && os.get_env("DIRI_NO_BROWSER_SHIM", context.temp_allocator) != "1" {
		if shim, ok := term_browser_ensure_shim("", "", context.temp_allocator); ok {
			append(&out, fmt.ctprintf("BROWSER=%s", shim))
		}
	}
	for a in argv do if a != nil do append(&out, a)
	for a in inj.extra_args do if len(a) > 0 do append(&out, strings.clone_to_cstring(a, context.temp_allocator))
	if agent == .Claude || agent == .Pi { // plugin_agents.odin
		skills := make([dynamic]string, context.temp_allocator)
		plugin_skill_args(&skills, agent == .Claude ? .Claude : .Pi)
		for a in skills do append(&out, strings.clone_to_cstring(a, context.temp_allocator))
	}

	// Apply per-agent Settings defaults and per-session model / effort / extra CLI arguments.
	if prov, has_prov := term_tui_provider(agent); has_prov {
		agent_defaults_reload()
		req_model := string(ts.inj.model_buf[:ts.inj.model_len])
		eff_model := ""
		if len(req_model) > 0 {
			if !model_is_cli_default(req_model) {
				eff_model = req_model
			} else if _, is_def := model_cli_default_provider(req_model); is_def {
				eff_model = agent_defaults_model(prov, context.temp_allocator)
			}
		} else {
			eff_model = agent_defaults_model(prov, context.temp_allocator)
		}
		if len(eff_model) > 0 && !model_is_cli_default(eff_model) {
			#partial switch agent {
			case .Claude, .Antigravity, .Gemini:
				append(&out, cstring("--model"), strings.clone_to_cstring(eff_model, context.temp_allocator))
			case .Codex:
				append(&out, cstring("-m"), strings.clone_to_cstring(eff_model, context.temp_allocator))
			}
		}
		eff := ts.inj.effort
		if eff != .Default {
			#partial switch agent {
			case .Claude:
				append(&out, cstring("--effort"), strings.clone_to_cstring(effort_wire(eff), context.temp_allocator))
			case .Codex:
				append(&out, cstring("-c"), strings.clone_to_cstring(fmt.tprintf(`model_reasoning_effort="%s"`, effort_wire(eff)), context.temp_allocator))
			}
		}
		user_extra := make([dynamic]string, 0, 8, context.temp_allocator)
		agent_extra_args_append(&user_extra, prov, string(ts.inj.extra_buf[:ts.inj.extra_len]), context.temp_allocator)
		launch_extra := user_extra[:]
		if agent == .Claude { // Settings' style and sandbox each time it starts (claude_cli.odin)
			style, sandbox := agent_defaults_claude()
			launch_extra = claude_settings_args(launch_extra, {style = style, sandbox = CLAUDE_HAS_SANDBOX ? sandbox : .Off, cwd = string(ts.launch_cwd_buf[:ts.launch_cwd_len])}, false)
		}
		for ua in launch_extra {
			if len(ua) > 0 do append(&out, strings.clone_to_cstring(ua, context.temp_allocator))
		}
	} else if ts.inj.extra_len > 0 {
		for tok in command_split(string(ts.inj.extra_buf[:ts.inj.extra_len]), context.temp_allocator) {
			if len(tok) > 0 do append(&out, strings.clone_to_cstring(tok, context.temp_allocator))
		}
	}

	if bin_path, found := computer_use_discover_binary("", context.temp_allocator); found && len(bin_path) > 0 {
		#partial switch agent {
		case .Claude:
			if cua_json, ok := computer_use_mcp_config_json(bin_path, .Claude, "", "", context.temp_allocator); ok {
				cua_json = cua_mcp_config_for_thread(cua_json, id, ts.inj.sock, "Claude", context.temp_allocator, "Claude")
				if written, wok := mcp_write_config_file_atomic(mcp_default_inject_dir(context.temp_allocator), cua_mcp_config_name(id), cua_json, context.temp_allocator); wok {
					append(&out, cstring("--mcp-config"), strings.clone_to_cstring(written, context.temp_allocator))
				}
			}
		case .Codex:
			if cua_args, ok := computer_use_codex_cli_flags(bin_path, context.temp_allocator, id, ts.inj.sock, "Codex", "Codex"); ok {
				for a in cua_args do if len(a) > 0 do append(&out, strings.clone_to_cstring(a, context.temp_allocator))
			}
		}
	}
	ts.inj.injected = len(inj.extra_args) > 0
	append(&out, nil)
	return out[:]
}

// The agent that just ended was started with our arguments and failed at once. True: the terminal
// is ready for the caller to start it again, this time without them.
term_inject_retry_prepare :: proc(ts: ^Term_Session) -> bool {
	if !term_inject_should_retry(ts.inj, ts.exit_code, term_end_now() - ts.end.spawn_s) do return false
	if ts.master_fd >= 0 {
		if !ts.headless do diri_os_unwatch_extra_fd(ts.master_fd)
		diri_fd_close(ts.master_fd)
		ts.master_fd = -1
	}
	ts.pid = -1
	term_reset_for_new_process(ts)
	ts.inj.plain = true
	return true
}

// The same for a terminal the app runs itself (the daemon has its own in dterm_family.odin).
term_inject_retry_in_app :: proc(ts: ^Term_Session) -> bool {
	resume := strings.clone(string(ts.inj.resume[:ts.inj.resume_len]), context.temp_allocator)
	cwd := strings.clone(string(ts.launch_cwd_buf[:ts.launch_cwd_len]), context.temp_allocator)
	agent := ts.launch_agent
	if !term_inject_retry_prepare(ts) do return false
	if len(resume) > 0 do return term_session_spawn_with_resume(ts, agent, cwd, resume)
	return term_session_spawn(ts, agent, cwd)
}

// Pure. ^C, SIGTERM and a missing program (127) are not about the arguments.
term_inject_should_retry :: proc(s: Term_Inject_State, code: i32, lived_s: f64) -> bool {
	if !s.injected || s.typed || lived_s > TERM_INJECT_QUICK_S do return false
	return code > 0 && code < 126
}

// Removes the files written for a terminal that is gone.
term_inject_forget :: proc(id: string) {
	if len(id) == 0 do return
	dir := mcp_default_inject_dir(context.temp_allocator)
	sfx := mcp_safe_filename_suffix(id)
	for p in ([]string{"claude-mcp", "agy-mcp", "pi-mcp", "diri-mcp"}) {
		diri_unlink_file(fmt.ctprintf("%s/%s-%s.json", dir, p, sfx))
	}
}
