package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// UNIFIED LOCAL CLI / API (v1)
//
// Coherent subcommand surface reusing existing daemon ops and MCP tools:
//   diri-odin session|sessions   list|open|read|send|wait|close|stop|tag|whoami|children|report|restore
//   diri-odin layout             split|tab|status
//   diri-odin worktree|worktrees list|create|remove|status|scripts
//   diri-odin review             list|add|remove|prompt|status
//   diri-odin browser            open
//   diri-odin note|notes         list|read|create|append|replace
//   diri-odin automation         schedules|sources|routes|events|preset
//   diri-odin artifact|artifacts list|publish|show|remove
//   diri-odin preview            list
//   diri-odin team|teams         list|create|status|assign|spawn|handoff|memory|complete
//   diri-odin hook|hooks         list|register|remove|test|wrappers
//   diri-odin defaults           [--agent ...] [--model ...] [--effort ...] [--extra-args ...]
//   diri-odin version | help
//
// Supports `--json` (versioned machine-readable envelope) and concise plain
// human output. Validates local UDS socket ownership before connecting.
// Does NOT modify existing flags and never claims `--orchestrate`.
// ═════════════════════════════════════════════════════════════════════════════

CLI_API_VERSION :: 1

Cli_Ctx :: struct {
	sock:       string,
	caller_sid: string,
	as_json:    bool,
	direct:     ^Daemon,
}

cli_is_unified_subcommand :: proc(arg: string) -> bool {
	switch arg {
	case "cli",
	     "session", "sessions",
	     "layout",
	     "worktree", "worktrees",
	     "review",
	     "browser",
	     "note", "notes",
	     "automation", "automations",
	     "artifact", "artifacts",
	     "preview",
	     "team", "teams",
	     "hook", "hooks",
	     "defaults",
	     "version", "--version", "-v",
	     "help", "--help", "-h":
		return true
	}
	return false
}

// Returns true when `args` (os.args[1:]) invokes the unified CLI rather than legacy
// daemon/TUI/MCP flags or GUI launch. Never claims `--orchestrate` or unknown flags.
cli_should_dispatch :: proc(args: []string) -> bool {
	if len(args) == 0 do return false
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch a {
		case "--json":
			continue
		case "--sock", "--caller", "--format":
			i += 1
			continue
		case:
			return cli_is_unified_subcommand(a)
		}
	}
	return false
}

// Verifies that a local Unix socket exists, is a socket, is owned by the current user,
// and has no group/other access bits before the CLI sends commands to it.
cli_verify_local_socket :: proc(sock_path: string) -> (ok: bool, err: string) {
	if len(sock_path) == 0 do return false, "Empty daemon socket path"
	if diri_uds_verify_owner(strings.clone_to_cstring(sock_path, context.temp_allocator)) != 0 {
		if !os.exists(sock_path) {
			return false, fmt.tprintf("Diri daemon socket not found at %s (is Diri running?)", sock_path)
		}
		return false, fmt.tprintf("Refusing to connect to %s: socket must be owned by the current user with 0600 permissions", sock_path)
	}
	return true, ""
}

@(private = "file")
cli_resolve_sock :: proc(custom: string) -> string {
	if len(custom) > 0 do return custom
	if s := os.get_env("DIRI_SOCKET", context.temp_allocator); len(s) > 0 do return s
	if s := os.get_env("DIRIJOR_SOCKET", context.temp_allocator); len(s) > 0 do return s
	return fmt.tprintf("%s/daemon.sock", diri_ensure_data_dir())
}

@(private = "file")
cli_resolve_caller :: proc(custom: string) -> string {
	if len(custom) > 0 do return custom
	if s := os.get_env("DIRI_SESSION_ID", context.temp_allocator); len(s) > 0 do return s
	return os.get_env("DIRIJOR_SESSION_ID", context.temp_allocator)
}

@(private = "file")
cli_format_out :: proc(ctx: ^Cli_Ctx, raw_json: string, human: string, is_err: bool) -> (string, bool) {
	if !ctx.as_json {
		if is_err do return len(human) > 0 ? human : raw_json, true
		return len(human) > 0 ? human : raw_json, false
	}
	sb := strings.builder_make(context.temp_allocator)
	if is_err {
		fmt.sbprintf(&sb, `{{"cli_version":%d,"ok":false,"error":`, CLI_API_VERSION)
		json_write_str(&sb, len(human) > 0 ? human : raw_json)
		strings.write_byte(&sb, '}')
		return strings.to_string(sb), true
	}
	fmt.sbprintf(&sb, `{{"cli_version":%d,"ok":true,"data":`, CLI_API_VERSION)
	trimmed := strings.trim_space(raw_json)
	if len(trimmed) > 0 && (trimmed[0] == '{' || trimmed[0] == '[' || trimmed == "true" || trimmed == "false" || trimmed == "null" || (trimmed[0] >= '0' && trimmed[0] <= '9')) {
		strings.write_string(&sb, trimmed)
	} else {
		json_write_str(&sb, len(trimmed) > 0 ? trimmed : human)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb), false
}

@(private = "file")
cli_make_srv :: proc(ctx: ^Cli_Ctx) -> (srv: Mcp_Server, err: string) {
	if ctx.direct != nil {
		return Mcp_Server{sock_path = ctx.sock, caller_session_id = ctx.caller_sid, direct_daemon = ctx.direct}, ""
	}
	ok, verr := cli_verify_local_socket(ctx.sock)
	if !ok do return {}, verr
	return Mcp_Server{sock_path = ctx.sock, caller_session_id = ctx.caller_sid}, ""
}

// Dispatches an arbitrary daemon op either in-process (`direct_daemon`) or over verified UDS.
@(private = "file")
cli_send_daemon_op :: proc(ctx: ^Cli_Ctx, op_json: string, wait_ms: i32 = 2500) -> (reply: string, is_err: bool) {
	if ctx.direct != nil {
		v, perr := json.parse(transmute([]u8)op_json, allocator = context.temp_allocator)
		if perr != .None do return "Invalid request JSON", true
		o, is_o := v.(json.Object)
		if !is_o do return "Invalid request object", true
		op := json_obj_str(o, "op", "")
		if handled, rep := team_daemon_handle_op(ctx.direct, -1, op, o); handled {
			return rep, strings.contains(rep, `"ok":false`)
		}
		if handled, rep := worktree_daemon_handle_op(ctx.direct, -1, op, o); handled {
			return rep, strings.contains(rep, `"ok":false`)
		}
		if handled, rep := artifact_daemon_handle_op(ctx.direct, -1, op, o); handled {
			return rep, strings.contains(rep, `"ok":false`)
		}
		if handled, rep := hooks_daemon_handle_op(ctx.direct, -1, op, o); handled {
			return rep, strings.contains(rep, `"ok":false`)
		}
		if strings.has_prefix(op, "evr_") {
			rep := events_mcp_handle_op(ctx.direct, op, o)
			return rep, strings.contains(rep, `"ok":false`)
		}
		daemon_handle_client_line(ctx.direct, -1, op_json)
		return `{"ok":true}`, false
	}

	ok, verr := cli_verify_local_socket(ctx.sock)
	if !ok do return verr, true
	connected, mcp_res, snap, _, err_msg := mcp_daemon_send_op_and_capture(ctx.sock, op_json, wait_ms, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&snap)
	if !connected do return err_msg, true
	if len(mcp_res) == 0 do return `{"ok":true}`, false
	return mcp_res, strings.contains(mcp_res, `"ok":false`)
}

// Extracts global flags (`--json`, `--sock`, `--caller`) and returns remaining positional/subcommand args.
@(private = "file")
cli_extract_globals :: proc(args: []string, direct: ^Daemon) -> (ctx: Cli_Ctx, rest: [dynamic]string, err: string) {
	rest = make([dynamic]string, 0, len(args), context.temp_allocator)
	sock_raw := ""
	caller_raw := ""
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch a {
		case "--json":
			ctx.as_json = true
		case "--format":
			if i + 1 >= len(args) do return ctx, rest, "Missing value for --format"
			i += 1
			if strings.equal_fold(args[i], "json") do ctx.as_json = true
			else if strings.equal_fold(args[i], "text") do ctx.as_json = false
			else do return ctx, rest, "Unknown format (use text or json)"
		case "--sock":
			if i + 1 >= len(args) do return ctx, rest, "Missing value for --sock"
			i += 1
			sock_raw = args[i]
		case "--caller":
			if i + 1 >= len(args) do return ctx, rest, "Missing value for --caller"
			i += 1
			caller_raw = args[i]
		case:
			append(&rest, a)
		}
	}
	ctx.sock = cli_resolve_sock(sock_raw)
	ctx.caller_sid = cli_resolve_caller(caller_raw)
	ctx.direct = direct
	return ctx, rest, ""
}

cli_help_text :: proc() -> string {
	return `Diri CLI (v1)

Usage: diri-odin <command> [subcommand] [options]

Global options:
  --json             Machine-readable JSON output (cli_version: 1)
  --sock <path>      Daemon Unix socket path (default: ~/.diri-odin/daemon.sock)
  --caller <id>      Caller session ID (default: $DIRI_SESSION_ID)

Commands:
  session      list | open | read | send | wait | close | stop | tag | whoami | children | report | restore
  layout       split | tab | status
  worktree     list | create | remove | status | scripts (show|set|run)
  review       list | add | remove | prompt | status
  browser      open <url>
  note         list | read | create | append | replace
  automation   schedules | sources | routes | events | preset
  artifact     list | publish | show | remove
  preview      list <session_id>
  team         list | create | status | assign | spawn | handoff | memory | complete
  hook         list | register | remove | test | wrappers
  defaults     Get or set per-agent default model, effort, and CLI args
  version      Show CLI API version`
}

// Main testable entrypoint (never calls os.exit).
cli_unified_run :: proc(raw_args: []string, direct: ^Daemon = nil) -> (out: string, is_err: bool) {
	ctx, args, gerr := cli_extract_globals(raw_args, direct)
	if len(gerr) > 0 do return cli_format_out(&ctx, "", gerr, true)
	if len(args) == 0 do return cli_format_out(&ctx, "", cli_help_text(), false)

	// Optional `cli` prefix: `diri-odin cli session list` == `diri-odin session list`
	cmd := args[0]
	sub := args[1:]
	if cmd == "cli" {
		if len(sub) == 0 do return cli_format_out(&ctx, "", cli_help_text(), false)
		cmd = sub[0]
		sub = sub[1:]
	}

	switch cmd {
	case "help", "--help", "-h":
		return cli_format_out(&ctx, "", cli_help_text(), false)

	case "version", "--version", "-v":
		j := fmt.tprintf(`{{"cli_version":%d,"app_version":%q,"protocol":"uds-json-lines"}}`, CLI_API_VERSION, DEFAULT_APP_VERSION)
		h := fmt.tprintf("diri-odin %s (cli v%d)", DEFAULT_APP_VERSION, CLI_API_VERSION)
		return cli_format_out(&ctx, j, h, false)

	case "defaults":
		res, err := agent_defaults_cli_run(sub, direct)
		return cli_format_out(&ctx, res, res, err)

	case "session", "sessions":
		return cli_cmd_session(&ctx, sub)

	case "layout":
		return cli_cmd_layout(&ctx, sub)

	case "worktree", "worktrees":
		return cli_cmd_worktree(&ctx, sub)

	case "review":
		return cli_cmd_review(&ctx, sub)

	case "browser":
		return cli_cmd_browser(&ctx, sub)

	case "note", "notes":
		return cli_cmd_note(&ctx, sub)

	case "automation", "automations":
		return cli_cmd_automation(&ctx, sub)

	case "artifact", "artifacts":
		return cli_cmd_artifact(&ctx, sub)

	case "preview":
		return cli_cmd_preview(&ctx, sub)

	case "team", "teams":
		return cli_cmd_team(&ctx, sub)

	case "hook", "hooks":
		return cli_cmd_hook(&ctx, sub)
	}
	return cli_format_out(&ctx, "", fmt.tprintf("Unknown command: %s (run `diri-odin help`)", cmd), true)
}

cli_unified_main :: proc(args: []string) -> int {
	out, is_err := cli_unified_run(args)
	if is_err {
		fmt.eprintln(out)
		return 1
	}
	fmt.println(out)
	return 0
}

// ── Shared argument helper ───────────────────────────────────────────────────

@(private = "file")
cli_next_arg :: proc(args: []string, i: ^int) -> (string, bool) {
	if i^ + 1 >= len(args) do return "", false
	i^ += 1
	return args[i^], true
}

@(private = "file")
cli_run_mcp :: proc(ctx: ^Cli_Ctx, tool: string, obj: json.Object) -> (raw: string, is_err: bool) {
	srv, verr := cli_make_srv(ctx)
	if len(verr) > 0 do return verr, true
	return mcp_dispatch_tool(&srv, tool, obj, context.temp_allocator)
}

// ── 1. session / sessions ────────────────────────────────────────────────────

@(private = "file")
cli_human_sessions :: proc(raw_json: string) -> string {
	v, err := json.parse(transmute([]u8)raw_json, allocator = context.temp_allocator)
	if err != .None do return raw_json
	root, ok := v.(json.Object)
	if !ok do return raw_json
	arr, has := root["sessions"].(json.Array)
	if !has do return raw_json
	if len(arr) == 0 do return "No sessions."
	sb := strings.builder_make(context.temp_allocator)
	for item, idx in arr {
		o := item.(json.Object) or_continue
		if idx > 0 do strings.write_byte(&sb, '\n')
		sid := json_obj_str(o, "session_id", "")
		kind := json_obj_str(o, "kind", "chat")
		title := json_obj_str(o, "title", "")
		running := json_obj_bool(o, "running", false)
		team_id := json_obj_str(o, "team_id", "")
		role := json_obj_str(o, "team_role", "")
		fmt.sbprintf(&sb, "%s  [%s%s]  %s", sid, kind, running ? " working" : "", title)
		if len(team_id) > 0 do fmt.sbprintf(&sb, "  (%s:%s)", team_id, len(role) > 0 ? role : "worker")
	}
	return strings.to_string(sb)
}

@(private = "file")
cli_cmd_session :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		return cli_format_out(ctx, "", "Usage: diri-odin session <list|open|read|send|wait|close|stop|tag|whoami|children|report|restore> [options]", false)
	}
	act := args[0]
	rest := args[1:]
	obj := make(json.Object, context.temp_allocator)

	switch act {
	case "list", "ls":
		for i := 0; i < len(rest); i += 1 {
			switch rest[i] {
			case "--archived", "--all": obj["include_archived"] = json.Boolean(true)
			case "--running":           obj["running_only"] = json.Boolean(true)
			case "--project":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --project", true)
				obj["project"] = json.String(v)
			case "--parent":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --parent", true)
				obj["parent_session_id"] = json.String(v)
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		if ctx.direct != nil {
			// Direct daemon fast path for headless tests.
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"sessions":[`)
			emitted := 0
			inc_arch := json_obj_bool(obj, "include_archived", false)
			run_only := json_obj_bool(obj, "running_only", false)
			parent_f := json_obj_str(obj, "parent_session_id", "")
			for &th in ctx.direct.state.threads {
				if !inc_arch && th.archived do continue
				if run_only && !thread_working(&th) do continue
				if len(parent_f) > 0 && th.parent_id != parent_f do continue
				if emitted > 0 do strings.write_byte(&sb, ',')
				strings.write_string(&sb, `{"session_id":`)
				json_write_str(&sb, th.id)
				strings.write_string(&sb, `,"kind":`)
				json_write_str(&sb, thread_kind_wire(th.kind))
				strings.write_string(&sb, `,"title":`)
				json_write_str(&sb, th.title)
				strings.write_string(&sb, `,"cwd":`)
				json_write_str(&sb, th.cwd)
				fmt.sbprintf(&sb, `,"running":%v`, thread_working(&th))
				if len(th.team_id) > 0 {
					strings.write_string(&sb, `,"team_id":`)
					json_write_str(&sb, th.team_id)
					strings.write_string(&sb, `,"team_role":`)
					json_write_str(&sb, th.team_role)
				}
				if len(th.owned_worktree) > 0 {
					strings.write_string(&sb, `,"owned_worktree":`)
					json_write_str(&sb, th.owned_worktree)
				}
				strings.write_byte(&sb, '}')
				emitted += 1
			}
			fmt.sbprintf(&sb, `],"count":%d}`, emitted)
			raw := strings.to_string(sb)
			return cli_format_out(ctx, raw, cli_human_sessions(raw), false)
		}
		raw, err := cli_run_mcp(ctx, "diri_list_sessions", obj)
		return cli_format_out(ctx, raw, err ? raw : cli_human_sessions(raw), err)

	case "open":
		for i := 0; i < len(rest); i += 1 {
			switch rest[i] {
			case "--kind":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --kind", true)
				obj["kind"] = json.String(v)
			case "--model", "--model-id":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --model", true)
				obj["model_id"] = json.String(v)
			case "--effort":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --effort", true)
				obj["effort"] = json.String(v)
			case "--extra-args":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --extra-args", true)
				obj["extra_args"] = json.String(v)
			case "--cwd":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --cwd", true)
				obj["cwd"] = json.String(v)
			case "--project":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --project", true)
				obj["project"] = json.String(v)
			case "--title":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --title", true)
				obj["title"] = json.String(v)
			case "--prompt":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --prompt", true)
				obj["prompt"] = json.String(v)
			case "--parent":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --parent", true)
				obj["parent_session_id"] = json.String(v)
			case "--split":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --split", true)
				obj["split"] = json.String(v)
			case "--host":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --host", true)
				obj["host"] = json.String(v)
			case "--worktree":
				obj["worktree"] = json.Boolean(true)
			case "--branch":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --branch", true)
				obj["branch"] = json.String(v)
			case "--base":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --base", true)
				obj["base"] = json.String(v)
			case "--team":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --team", true)
				obj["team_id"] = json.String(v)
			case "--role":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --role", true)
				obj["team_role"] = json.String(v)
			case "--task":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --task", true)
				obj["task"] = json.String(v)
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		raw, err := cli_run_mcp(ctx, "diri_open_session", obj)
		return cli_format_out(ctx, raw, raw, err)

	case "read":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin session read <session_id> [--last <n>] [--steps] [--max-chars <n>]", true)
		obj["session_id"] = json.String(rest[0])
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--last":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --last", true)
				n, nok := strconv.parse_i64(v); if !nok do return cli_format_out(ctx, "", "Invalid integer for --last", true)
				obj["last_n"] = json.Integer(n)
			case "--steps":
				obj["include_steps"] = json.Boolean(true)
			case "--max-chars":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --max-chars", true)
				n, nok := strconv.parse_i64(v); if !nok do return cli_format_out(ctx, "", "Invalid integer for --max-chars", true)
				obj["max_chars"] = json.Integer(n)
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		raw, err := cli_run_mcp(ctx, "diri_read_session", obj)
		return cli_format_out(ctx, raw, raw, err)

	case "send":
		if len(rest) < 2 do return cli_format_out(ctx, "", "Usage: diri-odin session send <session_id> <prompt> [--model <id>] [--effort <lvl>]", true)
		obj["session_id"] = json.String(rest[0])
		obj["prompt"] = json.String(rest[1])
		for i := 2; i < len(rest); i += 1 {
			switch rest[i] {
			case "--model":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --model", true)
				obj["model_id"] = json.String(v)
			case "--effort":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --effort", true)
				obj["effort"] = json.String(v)
			case "--extra-args":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --extra-args", true)
				obj["extra_args"] = json.String(v)
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		raw, err := cli_run_mcp(ctx, "diri_send_message", obj)
		return cli_format_out(ctx, raw, raw, err)

	case "wait":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin session wait <session_id> [--timeout <secs>] [--poll-ms <ms>]", true)
		obj["session_id"] = json.String(rest[0])
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--timeout":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --timeout", true)
				f, fok := strconv.parse_f64(v); if !fok do return cli_format_out(ctx, "", "Invalid number for --timeout", true)
				obj["timeout_s"] = json.Float(f)
			case "--poll-ms":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --poll-ms", true)
				n, nok := strconv.parse_i64(v); if !nok do return cli_format_out(ctx, "", "Invalid integer for --poll-ms", true)
				obj["poll_ms"] = json.Integer(n)
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		raw, err := cli_run_mcp(ctx, "diri_wait_for_session", obj)
		return cli_format_out(ctx, raw, raw, err)

	case "close":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin session close <session_id> [--force]", true)
		obj["session_id"] = json.String(rest[0])
		for i := 1; i < len(rest); i += 1 {
			if rest[i] == "--force" do obj["force"] = json.Boolean(true)
			else do return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
		}
		raw, err := cli_run_mcp(ctx, "diri_close_session", obj)
		return cli_format_out(ctx, raw, raw, err)

	case "stop":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin session stop <session_id>", true)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"stop","thread_id":`)
		json_write_str(&sb, rest[0])
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, err ? rep : fmt.tprintf("Stopped %s", rest[0]), err)

	case "tag":
		if len(rest) < 2 do return cli_format_out(ctx, "", "Usage: diri-odin session tag <@agent> <prompt> [--parent <id>] [--cwd <dir>] [--split <dir>] [--wait]", true)
		obj["agent"] = json.String(rest[0])
		obj["prompt"] = json.String(rest[1])
		for i := 2; i < len(rest); i += 1 {
			switch rest[i] {
			case "--parent":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --parent", true)
				obj["parent_session_id"] = json.String(v)
			case "--cwd":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --cwd", true)
				obj["cwd"] = json.String(v)
			case "--split":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --split", true)
				obj["split"] = json.String(v)
			case "--wait":
				obj["wait"] = json.Boolean(true)
			case "--timeout":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --timeout", true)
				f, fok := strconv.parse_f64(v); if !fok do return cli_format_out(ctx, "", "Invalid number for --timeout", true)
				obj["timeout_s"] = json.Float(f)
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		raw, err := cli_run_mcp(ctx, "diri_tag_agent", obj)
		return cli_format_out(ctx, raw, raw, err)

	case "whoami":
		raw, err := cli_run_mcp(ctx, "diri_whoami", obj)
		return cli_format_out(ctx, raw, raw, err)

	case "children":
		if len(rest) > 0 && !strings.has_prefix(rest[0], "-") do obj["parent_session_id"] = json.String(rest[0])
		raw, err := cli_run_mcp(ctx, "diri_list_children", obj)
		return cli_format_out(ctx, raw, raw, err)

	case "report":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin session report <summary> [--status update|done|blocked|failed] [--details <text>] [--parent <id>]", true)
		obj["summary"] = json.String(rest[0])
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--status":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --status", true)
				obj["status"] = json.String(v)
			case "--details":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --details", true)
				obj["details"] = json.String(v)
			case "--parent":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --parent", true)
				obj["parent_session_id"] = json.String(v)
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		raw, err := cli_run_mcp(ctx, "diri_report_to_parent", obj)
		return cli_format_out(ctx, raw, raw, err)

	case "restore":
		tid := ""
		parked := true // default to non-disruptive parked restore in CLI
		for i := 0; i < len(rest); i += 1 {
			switch rest[i] {
			case "--id":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --id", true)
				tid = v
			case "--parked", "--no-focus":
				parked = true
			case "--focus":
				parked = false
			case:
				if len(tid) == 0 && !strings.has_prefix(rest[i], "-") do tid = rest[i]
				else do return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		sb := strings.builder_make(context.temp_allocator)
		if len(tid) > 0 {
			strings.write_string(&sb, `{"op":"journal_reopen","thread_id":`)
			json_write_str(&sb, tid)
			fmt.sbprintf(&sb, `,"parked":%v}`, parked)
		} else {
			fmt.sbprintf(&sb, `{{"op":"restore_closed","parked":%v}}`, parked)
		}
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, err ? rep : fmt.tprintf("Restored session (%s)", parked ? "parked" : "focused"), err)
	}
	return cli_format_out(ctx, "", fmt.tprintf("Unknown session subcommand: %s", act), true)
}

// ── 2. layout (split / tab / status) ─────────────────────────────────────────

@(private = "file")
cli_cmd_layout :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		return cli_format_out(ctx, "", "Usage: diri-odin layout <split|tab|status> [options]", false)
	}
	act := args[0]
	rest := args[1:]
	switch act {
	case "split":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin layout split <left|right|bottom> [--session <id>] [--target <id>] [--kind <k>] [--cwd <dir>]", true)
		obj := make(json.Object, context.temp_allocator)
		obj["direction"] = json.String(rest[0])
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--session":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --session", true)
				obj["session_id"] = json.String(v)
			case "--target":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --target", true)
				obj["target_session_id"] = json.String(v)
			case "--kind":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --kind", true)
				obj["kind"] = json.String(v)
			case "--model":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --model", true)
				obj["model_id"] = json.String(v)
			case "--cwd":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --cwd", true)
				obj["cwd"] = json.String(v)
			case "--prompt":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --prompt", true)
				obj["prompt"] = json.String(v)
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		raw, err := cli_run_mcp(ctx, "diri_split_pane", obj)
		return cli_format_out(ctx, raw, raw, err)

	case "tab":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin layout tab <browser|note> [--url <url>] [--note-id <id>] [--title <t>] [--split <dir>] [--target <id>]", true)
		kind := rest[0]
		if kind != "browser" && kind != "note" {
			return cli_format_out(ctx, "", "Tab kind must be browser or note", true)
		}
		obj := make(json.Object, context.temp_allocator)
		obj["kind"] = json.String(kind)
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--url":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --url", true)
				obj["url"] = json.String(v)
			case "--note-id":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --note-id", true)
				obj["note_id"] = json.String(v)
			case "--title":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --title", true)
				obj["title"] = json.String(v)
			case "--split":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --split", true)
				obj["split"] = json.String(v)
			case "--target":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --target", true)
				obj["parent_session_id"] = json.String(v)
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		raw, err := cli_run_mcp(ctx, "diri_open_session", obj)
		return cli_format_out(ctx, raw, raw, err)

	case "status":
		path := layout_default_path()
		defer delete(path)
		data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
		if rerr != nil || len(data) == 0 {
			return cli_format_out(ctx, `{"present":false}`, "No saved layout yet.", false)
		}
		txt := string(data)
		return cli_format_out(ctx, txt, fmt.tprintf("Layout loaded from %s (%d bytes)", path, len(txt)), false)
	}
	return cli_format_out(ctx, "", fmt.tprintf("Unknown layout subcommand: %s", act), true)
}

// ── 3. worktree / worktrees ──────────────────────────────────────────────────

@(private = "file")
cli_cmd_worktree :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		return cli_format_out(ctx, "", "Usage: diri-odin worktree <list|create|remove|status|scripts> [options]", false)
	}
	act := args[0]
	rest := args[1:]

	switch act {
	case "list", "ls":
		repo := "."
		for i := 0; i < len(rest); i += 1 {
			if rest[i] == "--repo" {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --repo", true)
				repo = v
			} else if !strings.has_prefix(rest[i], "-") {
				repo = rest[i]
			} else {
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		items := worktree_git_list(repo, context.temp_allocator)
		sb := strings.builder_make(context.temp_allocator)
		hb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"worktrees":[`)
		for it, idx in items {
			if idx > 0 {
				strings.write_byte(&sb, ',')
				strings.write_byte(&hb, '\n')
			}
			teams_ptr: ^Team_Store = ctx.direct != nil ? &ctx.direct.teams : nil
			rev := worktree_review_inspect("", it.path, teams_ptr)
			strings.write_string(&sb, `{"path":`)
			json_write_str(&sb, it.path)
			strings.write_string(&sb, `,"branch":`)
			json_write_str(&sb, it.branch)
			strings.write_string(&sb, `,"head":`)
			json_write_str(&sb, it.head)
			strings.write_string(&sb, `,"review":`)
			worktree_review_write_json(&sb, &rev)
			strings.write_byte(&sb, '}')
			fmt.sbprintf(&hb, "%s  [%s]  review:%s (%d comments)", it.path, len(it.branch) > 0 ? it.branch : "detached", rev.review_status, rev.total_comments)
		}
		fmt.sbprintf(&sb, `],"count":%d}`, len(items))
		human := len(items) == 0 ? "No worktrees found." : strings.to_string(hb)
		return cli_format_out(ctx, strings.to_string(sb), human, false)

	case "create":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin worktree create <repo> [--base <branch>] [--branch <name>] [--run-setup]", true)
		repo := rest[0]
		base := "HEAD"
		branch := ""
		run_setup := false
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--base":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --base", true)
				base = v
			case "--branch":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --branch", true)
				branch = v
			case "--run-setup":
				run_setup = true
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		if g_mcp_worktree_seq == 0 do g_mcp_worktree_seq = int(os.get_pid() & 0xFFF) * 1000
		g_mcp_worktree_seq += 1
		wt_path, ok := checkout_create_worktree_direct(repo, base, g_mcp_worktree_seq, context.temp_allocator, branch)
		if !ok do return cli_format_out(ctx, "", "Failed to create git worktree (check repo, base branch, and branch name)", true)
		hooks_ext_emit("worktree.created", fmt.tprintf(`{{"path":%q,"repo":%q,"branch":%q}}`, wt_path, repo, branch))
		cfg := worktree_scripts_load(wt_path)
		setup_ran := false
		setup_ok := true
		if (run_setup || cfg.auto_setup) && len(cfg.setup) > 0 {
			sr := worktree_script_run_sync(wt_path, "setup")
			setup_ran = true
			setup_ok = sr.ok
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"path":`)
		json_write_str(&sb, wt_path)
		strings.write_string(&sb, `,"repo":`)
		json_write_str(&sb, repo)
		strings.write_string(&sb, `,"branch":`)
		json_write_str(&sb, branch)
		fmt.sbprintf(&sb, `,"setup_ran":%v,"setup_ok":%v}`, setup_ran, setup_ok)
		return cli_format_out(ctx, strings.to_string(sb), fmt.tprintf("Created worktree: %s", wt_path), !setup_ok)

	case "remove", "rm":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin worktree remove <path> [--force]", true)
		wt := rest[0]
		force := false
		for i := 1; i < len(rest); i += 1 {
			if rest[i] == "--force" do force = true
			else do return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
		}
		repo := worktree_repo_root_for(wt)
		cmd := make([dynamic]string, 0, 8, context.temp_allocator)
		append(&cmd, "git", "-C", repo, "worktree", "remove")
		if force do append(&cmd, "--force")
		append(&cmd, wt)
		st, _, se, err := proc_exec(os.Process_Desc{command = cmd[:]}, context.temp_allocator)
		if err != nil || !st.exited || st.exit_code != 0 {
			msg := strings.trim_space(string(se))
			return cli_format_out(ctx, "", len(msg) > 0 ? msg : "Failed to remove worktree", true)
		}
		return cli_format_out(ctx, fmt.tprintf(`{{"removed":%q}}`, wt), fmt.tprintf("Removed worktree: %s", wt), false)

	case "status":
		wt := len(rest) > 0 && !strings.has_prefix(rest[0], "-") ? rest[0] : "."
		sid := ""
		for i := 0; i < len(rest); i += 1 {
			if rest[i] == "--session" {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --session", true)
				sid = v
			}
		}
		teams_ptr: ^Team_Store = ctx.direct != nil ? &ctx.direct.teams : nil
		rev := worktree_review_inspect(sid, wt, teams_ptr)
		scripts := worktree_scripts_load(wt)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"review":`)
		worktree_review_write_json(&sb, &rev)
		strings.write_string(&sb, `,"scripts":`)
		worktree_scripts_write_json(&sb, scripts)
		strings.write_byte(&sb, '}')
		human := fmt.tprintf("%s (%s) · review: %s · comments: %d (%d unsent) · dirty: %d",
			rev.worktree_path, len(rev.branch) > 0 ? rev.branch : "no-git", rev.review_status, rev.total_comments, rev.unsent_comments, rev.dirty_files)
		return cli_format_out(ctx, strings.to_string(sb), human, false)

	case "scripts":
		return cli_cmd_worktree_scripts(ctx, rest)
	}
	return cli_format_out(ctx, "", fmt.tprintf("Unknown worktree subcommand: %s", act), true)
}

@(private = "file")
cli_cmd_worktree_scripts :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		return cli_format_out(ctx, "", "Usage: diri-odin worktree scripts <show|set|run> [options]", false)
	}
	act := args[0]
	rest := args[1:]
	switch act {
	case "show":
		cwd := "."
		for i := 0; i < len(rest); i += 1 {
			if rest[i] == "--cwd" {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --cwd", true)
				cwd = v
			} else if !strings.has_prefix(rest[i], "-") {
				cwd = rest[i]
			}
		}
		cfg := worktree_scripts_load(cwd)
		sb := strings.builder_make(context.temp_allocator)
		worktree_scripts_write_json(&sb, cfg)
		human := fmt.tprintf("source: %s\nsetup: %s\nrun: %s\ntest: %s", cfg.source, cfg.setup, cfg.run, cfg.test)
		return cli_format_out(ctx, strings.to_string(sb), human, false)

	case "set":
		cwd := "."
		setup, run_c, test_c := "", "", ""
		has_s, has_r, has_t, has_as := false, false, false, false
		auto_s := false
		for i := 0; i < len(rest); i += 1 {
			switch rest[i] {
			case "--cwd":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --cwd", true)
				cwd = v
			case "--setup":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --setup", true)
				setup = v; has_s = true
			case "--run":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --run", true)
				run_c = v; has_r = true
			case "--test":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --test", true)
				test_c = v; has_t = true
			case "--auto-setup":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --auto-setup", true)
				auto_s = strings.equal_fold(v, "true"); has_as = true
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		cur := worktree_scripts_load(cwd)
		if has_s do cur.setup = setup
		if has_r do cur.run = run_c
		if has_t do cur.test = test_c
		if has_as do cur.auto_setup = auto_s
		cur.source = "user"
		ok := worktree_scripts_save_user(cwd, cur)
		sb := strings.builder_make(context.temp_allocator)
		worktree_scripts_write_json(&sb, cur)
		return cli_format_out(ctx, strings.to_string(sb), ok ? fmt.tprintf("Saved worktree scripts for %s", cwd) : "Failed to save worktree scripts", !ok)

	case "run":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin worktree scripts run <setup|run|test> [--cwd <dir>] [--terminal] [--command <cmd>]", true)
		kind := rest[0]
		cwd := "."
		cmd_ov := ""
		in_term := false
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--cwd":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --cwd", true)
				cwd = v
			case "--command":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --command", true)
				cmd_ov = v
			case "--terminal":
				in_term = true
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		if in_term {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"op":"worktree_scripts_run","terminal":true,"kind":`)
			json_write_str(&sb, kind)
			strings.write_string(&sb, `,"cwd":`)
			json_write_str(&sb, cwd)
			if len(cmd_ov) > 0 {
				strings.write_string(&sb, `,"command":`)
				json_write_str(&sb, cmd_ov)
			}
			strings.write_byte(&sb, '}')
			rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
			return cli_format_out(ctx, rep, err ? rep : fmt.tprintf("Started %s script in terminal", kind), err)
		}
		r := worktree_script_run_sync(cwd, kind, cmd_ov)
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"ok":%v,"kind":`, r.ok)
		json_write_str(&sb, r.kind)
		strings.write_string(&sb, `,"cwd":`)
		json_write_str(&sb, r.cwd)
		fmt.sbprintf(&sb, `,"exit_code":%d,"duration_ms":%d,"stdout":`, r.exit_code, r.duration_ms)
		json_write_str(&sb, r.stdout)
		strings.write_string(&sb, `,"stderr":`)
		json_write_str(&sb, r.stderr)
		strings.write_byte(&sb, '}')
		human := r.ok ? (len(r.stdout) > 0 ? strings.trim_space(r.stdout) : fmt.tprintf("%s exited 0 (%dms)", kind, r.duration_ms)) : (len(r.error_msg) > 0 ? r.error_msg : fmt.tprintf("%s failed (exit %d): %s", kind, r.exit_code, strings.trim_space(r.stderr)))
		return cli_format_out(ctx, strings.to_string(sb), human, !r.ok)
	}
	return cli_format_out(ctx, "", fmt.tprintf("Unknown worktree scripts subcommand: %s", act), true)
}

// ── 4. review (diff comments + worktree review status) ───────────────────────

@(private = "file")
cli_cmd_review :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		return cli_format_out(ctx, "", "Usage: diri-odin review <list|add|remove|prompt|status> [--session <id>] [--cwd <dir>]", false)
	}
	act := args[0]
	rest := args[1:]

	sid, cwd := "", ""
	path, text, snippet, scope_lbl, set_status := "", "", "", "", ""
	side := DIFF_SIDE_NEW
	line_a, line_b: i32 = 0, 0
	unsent_only := false
	send_now := false
	rm_idx := -1

	for i := 0; i < len(rest); i += 1 {
		switch rest[i] {
		case "--session":
			v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --session", true)
			sid = v
		case "--cwd":
			v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --cwd", true)
			cwd = v
		case "--path":
			v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --path", true)
			path = v
		case "--text":
			v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --text", true)
			text = v
		case "--snippet":
			v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --snippet", true)
			snippet = v
		case "--side":
			v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --side", true)
			side = strings.equal_fold(v, "old") ? DIFF_SIDE_OLD : DIFF_SIDE_NEW
		case "--line":
			v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --line", true)
			if dash := strings.index_byte(v, '-'); dash > 0 {
				a, aok := strconv.parse_int(v[:dash])
				b, bok := strconv.parse_int(v[dash + 1:])
				if !aok || !bok do return cli_format_out(ctx, "", "Invalid --line range", true)
				line_a, line_b = i32(a), i32(b)
			} else {
				a, aok := strconv.parse_int(v)
				if !aok do return cli_format_out(ctx, "", "Invalid --line number", true)
				line_a, line_b = i32(a), i32(a)
			}
		case "--unsent":
			unsent_only = true
		case "--scope":
			v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --scope", true)
			scope_lbl = v
		case "--send":
			send_now = true
		case "--set":
			v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --set", true)
			set_status = v
		case:
			if act == "remove" && rm_idx < 0 {
				n, nok := strconv.parse_int(rest[i])
				if !nok do return cli_format_out(ctx, "", "Invalid comment index", true)
				rm_idx = n
			} else {
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
	}

	if len(sid) == 0 && len(cwd) == 0 do cwd = "."
	kb: [128]u8
	key := diff_comments_key(sid, cwd, kb[:])
	store := Diff_Comment_Store{}
	diff_comments_load(&store, key)
	defer {
		diff_comments_clear(&store)
		delete(store.comments)
	}

	switch act {
	case "list", "ls":
		sb := strings.builder_make(context.temp_allocator)
		hb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"key":`)
		json_write_str(&sb, key)
		strings.write_string(&sb, `,"review_status":`)
		json_write_str(&sb, diff_comments_effective_review_status(&store))
		strings.write_string(&sb, `,"comments":[`)
		emitted := 0
		for c, idx in store.comments {
			if unsent_only && c.sent do continue
			if emitted > 0 {
				strings.write_byte(&sb, ',')
				strings.write_byte(&hb, '\n')
			}
			fmt.sbprintf(&sb, `{{"index":%d,"path":`, idx)
			json_write_str(&sb, c.path)
			fmt.sbprintf(&sb, `,"side":%q,"line_start":%d,"line_end":%d,"sent":%v,"text":`, c.side == DIFF_SIDE_OLD ? "old" : "new", c.line_start, c.line_end, c.sent)
			json_write_str(&sb, c.text)
			strings.write_byte(&sb, '}')
			fmt.sbprintf(&hb, "[%d] %s:%d-%d%s  %s", idx, c.path, c.line_start, c.line_end, c.sent ? " (sent)" : "", c.text)
			emitted += 1
		}
		fmt.sbprintf(&sb, `],"count":%d}`, emitted)
		return cli_format_out(ctx, strings.to_string(sb), emitted == 0 ? "No diff comments." : strings.to_string(hb), false)

	case "add":
		if len(path) == 0 || line_a <= 0 || len(strings.trim_space(text)) == 0 {
			return cli_format_out(ctx, "", "Usage: diri-odin review add --path <file> --line <n[-m]> --text <comment> [--side new|old] [--snippet <code_line>]", true)
		}
		diff_comments_add(&store, path, side, line_a, line_b, text, snippet)
		hooks_ext_emit("review.comment_added", fmt.tprintf(`{{"key":%q,"path":%q,"line":%d}}`, key, path, line_a))
		raw := fmt.tprintf(`{{"key":%q,"count":%d,"review_status":%q}}`, key, len(store.comments), diff_comments_effective_review_status(&store))
		return cli_format_out(ctx, raw, fmt.tprintf("Added comment on %s:%d (total %d)", path, line_a, len(store.comments)), false)

	case "remove", "rm":
		if rm_idx < 0 || rm_idx >= len(store.comments) {
			return cli_format_out(ctx, "", "Comment index out of range", true)
		}
		diff_comments_remove(&store, rm_idx)
		return cli_format_out(ctx, fmt.tprintf(`{{"key":%q,"remaining":%d}}`, key, len(store.comments)), fmt.tprintf("Removed comment %d", rm_idx), false)

	case "prompt":
		prompt := diff_comments_prompt(&store, scope_lbl)
		if len(prompt) == 0 do return cli_format_out(ctx, `{"prompt":"","unsent":0}`, "No unsent diff comments.", false)
		if send_now {
			if len(sid) == 0 do return cli_format_out(ctx, "", "--send requires --session <id>", true)
			sobj := make(json.Object, context.temp_allocator)
			sobj["session_id"] = json.String(sid)
			sobj["prompt"] = json.String(prompt)
			_, serr := cli_run_mcp(ctx, "diri_send_message", sobj)
			if serr do return cli_format_out(ctx, "", "Failed to send review comments to session", true)
			diff_comments_mark_sent(&store)
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"prompt":`)
		json_write_str(&sb, prompt)
		fmt.sbprintf(&sb, `,"sent":%v,"review_status":`, send_now)
		json_write_str(&sb, diff_comments_effective_review_status(&store))
		strings.write_byte(&sb, '}')
		return cli_format_out(ctx, strings.to_string(sb), prompt, false)

	case "status":
		if len(set_status) > 0 {
			if !diff_comments_set_review_status(&store, set_status, cwd) {
				return cli_format_out(ctx, "", "Unknown review status (use pending, in_review, changes_requested, approved, or merged)", true)
			}
			hooks_ext_emit("review.status_changed", fmt.tprintf(`{{"key":%q,"status":%q}}`, key, store.review_status))
		}
		teams_ptr: ^Team_Store = ctx.direct != nil ? &ctx.direct.teams : nil
		rev := worktree_review_inspect(sid, cwd, teams_ptr)
		sb := strings.builder_make(context.temp_allocator)
		worktree_review_write_json(&sb, &rev)
		human := fmt.tprintf("review: %s (round %d) · comments: %d (%d unsent) · dirty: %d", rev.review_status, rev.review_round, rev.total_comments, rev.unsent_comments, rev.dirty_files)
		return cli_format_out(ctx, strings.to_string(sb), human, false)
	}
	return cli_format_out(ctx, "", fmt.tprintf("Unknown review subcommand: %s", act), true)
}

// ── 5. browser ───────────────────────────────────────────────────────────────

@(private = "file")
cli_cmd_browser :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) < 2 || args[0] != "open" {
		return cli_format_out(ctx, "", "Usage: diri-odin browser open <url> [--split right|left|bottom|none] [--title <title>] [--target <session_id>]", args[0] != "-h" && args[0] != "--help")
	}
	obj := make(json.Object, context.temp_allocator)
	obj["url"] = json.String(args[1])
	for i := 2; i < len(args); i += 1 {
		switch args[i] {
		case "--split":
			v, ok := cli_next_arg(args, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --split", true)
			obj["split"] = json.String(v)
		case "--title":
			v, ok := cli_next_arg(args, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --title", true)
			obj["title"] = json.String(v)
		case "--target":
			v, ok := cli_next_arg(args, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --target", true)
			obj["target_session_id"] = json.String(v)
		case:
			return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", args[i]), true)
		}
	}
	raw, err := cli_run_mcp(ctx, "diri_open_browser", obj)
	return cli_format_out(ctx, raw, raw, err)
}

// ── 6. note / notes ──────────────────────────────────────────────────────────

@(private = "file")
cli_cmd_note :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		return cli_format_out(ctx, "", "Usage: diri-odin note <list|read|create|append|replace> [options]", false)
	}
	act := args[0]
	rest := args[1:]
	obj := make(json.Object, context.temp_allocator)
	// Notes tools work directly on ~/.diri-odin/notes without requiring a live daemon if split="none".
	srv := Mcp_Server{sock_path = ctx.sock, caller_session_id = ctx.caller_sid, direct_daemon = ctx.direct}

	switch act {
	case "list", "ls":
		for i := 0; i < len(rest); i += 1 {
			if rest[i] == "--project" {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --project", true)
				obj["project_path"] = json.String(v)
			} else if rest[i] == "--notes-dir" {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --notes-dir", true)
				obj["notes_dir"] = json.String(v)
			}
		}
		raw, err := mcp_dispatch_tool(&srv, "diri_notes_list", obj, context.temp_allocator)
		return cli_format_out(ctx, raw, raw, err)

	case "read":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin note read <note_id>", true)
		obj["note_id"] = json.String(rest[0])
		for i := 1; i < len(rest); i += 1 {
			if rest[i] == "--notes-dir" {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --notes-dir", true)
				obj["notes_dir"] = json.String(v)
			}
		}
		raw, err := mcp_dispatch_tool(&srv, "diri_notes_read", obj, context.temp_allocator)
		return cli_format_out(ctx, raw, raw, err)

	case "create":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin note create <title> [--markdown <md>] [--project <path>] [--split right|left|bottom|tab|none]", true)
		obj["title"] = json.String(rest[0])
		obj["open_in_split"] = json.String("none")
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--markdown", "--md":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --markdown", true)
				obj["markdown"] = json.String(v)
			case "--project":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --project", true)
				obj["project_path"] = json.String(v)
			case "--split":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --split", true)
				obj["open_in_split"] = json.String(v)
			case "--id":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --id", true)
				obj["note_id"] = json.String(v)
			case "--notes-dir":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --notes-dir", true)
				obj["notes_dir"] = json.String(v)
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		raw, err := mcp_dispatch_tool(&srv, "diri_notes_create", obj, context.temp_allocator)
		return cli_format_out(ctx, raw, raw, err)

	case "append":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin note append <note_id> --markdown <md>", true)
		obj["note_id"] = json.String(rest[0])
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--markdown", "--md":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --markdown", true)
				obj["markdown"] = json.String(v)
			case "--notes-dir":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --notes-dir", true)
				obj["notes_dir"] = json.String(v)
			}
		}
		raw, err := mcp_dispatch_tool(&srv, "diri_notes_append", obj, context.temp_allocator)
		return cli_format_out(ctx, raw, raw, err)

	case "replace":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin note replace <note_id> --markdown <md> [--title <title>]", true)
		obj["note_id"] = json.String(rest[0])
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--markdown", "--md":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --markdown", true)
				obj["markdown"] = json.String(v)
			case "--title":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --title", true)
				obj["title"] = json.String(v)
			case "--notes-dir":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --notes-dir", true)
				obj["notes_dir"] = json.String(v)
			}
		}
		raw, err := mcp_dispatch_tool(&srv, "diri_notes_replace", obj, context.temp_allocator)
		return cli_format_out(ctx, raw, raw, err)
	}
	return cli_format_out(ctx, "", fmt.tprintf("Unknown note subcommand: %s", act), true)
}

// ── 7. automation / automations (schedules + events/routes + PR/issue presets)

@(private = "file")
cli_cmd_automation :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		return cli_format_out(ctx, "", "Usage: diri-odin automation <schedules|sources|routes|events|preset> [options]", false)
	}
	act := args[0]
	rest := args[1:]

	switch act {
	case "schedules", "schedule":
		if len(rest) == 0 || rest[0] == "list" {
			raw, err := schedule_cli_run({"--list"}, ctx.direct)
			return cli_format_out(ctx, raw, raw, err)
		}
		if rest[0] == "delete" && len(rest) >= 2 {
			raw, err := schedule_cli_run({"--delete", rest[1]}, ctx.direct)
			return cli_format_out(ctx, raw, raw, err)
		}
		pass := rest[0] == "add" ? rest[1:] : rest
		raw, err := schedule_cli_run(pass, ctx.direct)
		return cli_format_out(ctx, raw, raw, err)

	case "sources":
		if len(rest) == 0 || rest[0] == "list" {
			rep, err := cli_send_daemon_op(ctx, `{"op":"evr_sources"}`)
			return cli_format_out(ctx, rep, rep, err)
		}
		if rest[0] == "connect" {
			obj := make(json.Object, context.temp_allocator)
			for i := 1; i < len(rest); i += 1 {
				switch rest[i] {
				case "--kind":
					v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --kind", true)
					obj["kind"] = json.String(v)
				case "--path":
					v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --path", true)
					obj["path"] = json.String(v)
				case "--pattern":
					v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --pattern", true)
					obj["pattern"] = json.String(v)
				case "--name":
					v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --name", true)
					obj["name"] = json.String(v)
				}
			}
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"op":"evr_connect"`)
			for k, v in obj {
				if sv, is_s := v.(json.String); is_s {
					strings.write_byte(&sb, ',')
					json_write_str(&sb, k)
					strings.write_byte(&sb, ':')
					json_write_str(&sb, string(sv))
				}
			}
			strings.write_byte(&sb, '}')
			rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
			return cli_format_out(ctx, rep, rep, err)
		}

	case "routes":
		if len(rest) == 0 || rest[0] == "list" {
			rep, err := cli_send_daemon_op(ctx, `{"op":"evr_routes"}`)
			return cli_format_out(ctx, rep, rep, err)
		}
		if rest[0] == "delete" && len(rest) >= 2 {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"op":"evr_delete","route_id":`)
			json_write_str(&sb, rest[1])
			strings.write_byte(&sb, '}')
			rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
			return cli_format_out(ctx, rep, rep, err)
		}
		if rest[0] == "runs" {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"op":"evr_runs"`)
			if len(rest) >= 2 && !strings.has_prefix(rest[1], "-") {
				strings.write_string(&sb, `,"route_id":`)
				json_write_str(&sb, rest[1])
			}
			strings.write_byte(&sb, '}')
			rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
			return cli_format_out(ctx, rep, rep, err)
		}
		if rest[0] == "create" {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"op":"evr_upsert"`)
			for i := 1; i < len(rest); i += 1 {
				key := ""
				switch rest[i] {
				case "--source":   key = "source"
				case "--event":    key = "event"
				case "--project":  key = "project"
				case "--agent":    key = "agent"
				case "--prompt":   key = "prompt"
				case "--name":     key = "name"
				case "--sessions": key = "sessions"
				}
				if len(key) > 0 {
					v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", fmt.tprintf("Missing value for --%s", key), true)
					strings.write_byte(&sb, ',')
					json_write_str(&sb, key)
					strings.write_byte(&sb, ':')
					json_write_str(&sb, v)
				}
			}
			strings.write_byte(&sb, '}')
			rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
			return cli_format_out(ctx, rep, rep, err)
		}

	case "events":
		if len(rest) == 0 || rest[0] == "log" {
			obj := make(json.Object, context.temp_allocator)
			raw, err := cli_run_mcp(ctx, "diri_events_log", obj)
			return cli_format_out(ctx, raw, raw, err)
		}
		if rest[0] == "replay" && len(rest) >= 2 {
			obj := make(json.Object, context.temp_allocator)
			obj["log_id"] = json.String(rest[1])
			raw, err := cli_run_mcp(ctx, "diri_events_replay", obj)
			return cli_format_out(ctx, raw, raw, err)
		}

	case "preset":
		if len(rest) == 0 {
			return cli_format_out(ctx, "", "Usage: diri-odin automation preset <pr-review|pr-comments|issue-triage|linear-triage|ci-fix> [--project <dir>] [--agent <model>] [--source <name>]", true)
		}
		spec, ok := automation_preset_spec(rest[0])
		if !ok do return cli_format_out(ctx, "", "Unknown preset (use pr-review, pr-comments, issue-triage, linear-triage, or ci-fix)", true)
		source := spec.source
		project, agent := "", ""
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--source":
				v, vok := cli_next_arg(rest, &i); if !vok do return cli_format_out(ctx, "", "Missing value for --source", true)
				source = v
			case "--project":
				v, vok := cli_next_arg(rest, &i); if !vok do return cli_format_out(ctx, "", "Missing value for --project", true)
				project = v
			case "--agent":
				v, vok := cli_next_arg(rest, &i); if !vok do return cli_format_out(ctx, "", "Missing value for --agent", true)
				agent = v
			}
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"evr_upsert","source":`)
		json_write_str(&sb, source)
		strings.write_string(&sb, `,"event":`)
		json_write_str(&sb, spec.event_glob)
		strings.write_string(&sb, `,"name":`)
		json_write_str(&sb, spec.name)
		strings.write_string(&sb, `,"prompt":`)
		json_write_str(&sb, spec.prompt)
		strings.write_string(&sb, `,"sessions":"per_conversation"`)
		if len(project) > 0 {
			strings.write_string(&sb, `,"project":`)
			json_write_str(&sb, project)
		}
		if len(agent) > 0 {
			strings.write_string(&sb, `,"agent":`)
			json_write_str(&sb, agent)
		}
		if len(spec.filter_field) > 0 {
			strings.write_string(&sb, `,"filter":[{"field":`)
			json_write_str(&sb, spec.filter_field)
			strings.write_string(&sb, `,"op":`)
			json_write_str(&sb, spec.filter_op)
			strings.write_string(&sb, `,"value":`)
			json_write_str(&sb, spec.filter_val)
			strings.write_string(&sb, `}]`)
		}
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)
	}
	return cli_format_out(ctx, "", fmt.tprintf("Unknown automation subcommand: %s", act), true)
}

// ── 8. artifact / artifacts & preview ────────────────────────────────────────

@(private = "file")
cli_cmd_artifact :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		return cli_format_out(ctx, "", "Usage: diri-odin artifact <list|publish|show|remove> [options]", false)
	}
	act := args[0]
	rest := args[1:]

	switch act {
	case "list", "ls":
		sid, tid := "", ""
		for i := 0; i < len(rest); i += 1 {
			switch rest[i] {
			case "--session":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --session", true)
				sid = v
			case "--team":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --team", true)
				tid = v
			}
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"artifact_list"`)
		if len(sid) > 0 { strings.write_string(&sb, `,"session_id":`); json_write_str(&sb, sid) }
		if len(tid) > 0 { strings.write_string(&sb, `,"team_id":`); json_write_str(&sb, tid) }
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)

	case "publish":
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"artifact_publish"`)
		for i := 0; i < len(rest); i += 1 {
			key := ""
			switch rest[i] {
			case "--title":   key = "title"
			case "--path":    key = "path"
			case "--url":     key = "url"
			case "--content": key = "content"
			case "--kind":    key = "kind"
			case "--session": key = "session_id"
			case "--team":    key = "team_id"
			case "--cwd":     key = "cwd"
			}
			if len(key) > 0 {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", fmt.tprintf("Missing value for --%s", key), true)
				strings.write_byte(&sb, ',')
				json_write_str(&sb, key)
				strings.write_byte(&sb, ':')
				json_write_str(&sb, v)
			} else {
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)

	case "show":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin artifact show <artifact_id>", true)
		store := ctx.direct != nil ? &ctx.direct.artifacts : &g_artifacts_store
		artifact_store_ensure_loaded(store)
		idx := artifact_find(store, rest[0])
		if idx < 0 do return cli_format_out(ctx, "", fmt.tprintf("No such artifact: %s", rest[0]), true)
		a := &store.items[idx]
		body, _, _ := artifact_read_content(a, context.temp_allocator)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"artifact":`)
		artifact_write_json(&sb, a)
		strings.write_string(&sb, `,"content":`)
		json_write_str(&sb, body)
		strings.write_byte(&sb, '}')
		return cli_format_out(ctx, strings.to_string(sb), len(body) > 0 ? body : a.title, false)

	case "remove", "rm":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin artifact remove <artifact_id>", true)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"artifact_remove","id":`)
		json_write_str(&sb, rest[0])
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)
	}
	return cli_format_out(ctx, "", fmt.tprintf("Unknown artifact subcommand: %s", act), true)
}

@(private = "file")
cli_cmd_preview :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) < 2 || args[0] != "list" {
		return cli_format_out(ctx, "", "Usage: diri-odin preview list <session_id>", false)
	}
	sid := args[1]
	store := ctx.direct != nil ? &ctx.direct.artifacts : &g_artifacts_store
	artifact_store_ensure_loaded(store)
	sb := strings.builder_make(context.temp_allocator)
	hb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"session_id":`)
	json_write_str(&sb, sid)
	strings.write_string(&sb, `,"previews":[`)
	emitted := 0
	for &it in store.items {
		if it.session_id != sid do continue
		if it.kind != "preview" && it.kind != "html" && it.kind != "url" do continue
		if emitted > 0 {
			strings.write_byte(&sb, ',')
			strings.write_byte(&hb, '\n')
		}
		artifact_write_json(&sb, &it)
		fmt.sbprintf(&hb, "%s  %s  %s", it.id, it.title, len(it.url) > 0 ? it.url : it.path)
		emitted += 1
	}
	fmt.sbprintf(&sb, `],"count":%d}`, emitted)
	return cli_format_out(ctx, strings.to_string(sb), emitted == 0 ? "No previews published for this session." : strings.to_string(hb), false)
}

// ── 9. team / teams ──────────────────────────────────────────────────────────

@(private = "file")
cli_cmd_team :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		return cli_format_out(ctx, "", "Usage: diri-odin team <list|create|status|assign|spawn|handoff|memory|complete> [options]", false)
	}
	act := args[0]
	rest := args[1:]

	switch act {
	case "list", "ls":
		status := ""
		for i := 0; i < len(rest); i += 1 {
			if rest[i] == "--status" {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --status", true)
				status = v
			}
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"team_list"`)
		if len(status) > 0 { strings.write_string(&sb, `,"status":`); json_write_str(&sb, status) }
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)

	case "create":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin team create <name> [--lead <session_id>] [--goal <text>] [--cwd <dir>]", true)
		name := rest[0]
		lead, goal, cwd := ctx.caller_sid, "", ""
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--lead":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --lead", true)
				lead = v
			case "--goal":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --goal", true)
				goal = v
			case "--cwd":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --cwd", true)
				cwd = v
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"team_create","name":`)
		json_write_str(&sb, name)
		if len(goal) > 0 { strings.write_string(&sb, `,"goal":`); json_write_str(&sb, goal) }
		if len(lead) > 0 { strings.write_string(&sb, `,"lead_session_id":`); json_write_str(&sb, lead) }
		if len(cwd) > 0 { strings.write_string(&sb, `,"cwd":`); json_write_str(&sb, cwd) }
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)

	case "status":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin team status <team_id>", true)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"team_status","team_id":`)
		json_write_str(&sb, rest[0])
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)

	case "assign":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin team assign <team_id> --session <id> --role <lead|worker|reviewer|tester> [--worktree <path>] [--branch <br>] [--task <desc>]", true)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"team_assign","team_id":`)
		json_write_str(&sb, rest[0])
		for i := 1; i < len(rest); i += 1 {
			key := ""
			switch rest[i] {
			case "--session":  key = "session_id"
			case "--role":     key = "role"
			case "--worktree": key = "worktree_path"
			case "--branch":   key = "branch"
			case "--task":     key = "task"
			case "--status":   key = "status"
			}
			if len(key) > 0 {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", fmt.tprintf("Missing value for --%s", key), true)
				strings.write_byte(&sb, ',')
				json_write_str(&sb, key)
				strings.write_byte(&sb, ':')
				json_write_str(&sb, v)
			} else {
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)

	case "spawn":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin team spawn <team_id> --role <worker|reviewer|tester> --prompt <text> [--kind chat|claude|...] [--model <id>] [--worktree] [--branch <br>] [--base <br>] [--split <dir>]", true)
		team_id := rest[0]
		open_args := make([dynamic]string, 0, len(rest) + 4, context.temp_allocator)
		append(&open_args, "open", "--team", team_id)
		for a in rest[1:] do append(&open_args, a)
		return cli_cmd_session(ctx, open_args[:])

	case "handoff":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin team handoff <team_id> --key <key> --value <text> [--from <session_id>]", true)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"team_handoff","team_id":`)
		json_write_str(&sb, rest[0])
		has_from := false
		for i := 1; i < len(rest); i += 1 {
			key := ""
			switch rest[i] {
			case "--key":   key = "key"
			case "--value": key = "value"
			case "--from":  key = "from_session_id"; has_from = true
			}
			if len(key) > 0 {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", fmt.tprintf("Missing value for --%s", key), true)
				strings.write_byte(&sb, ',')
				json_write_str(&sb, key)
				strings.write_byte(&sb, ':')
				json_write_str(&sb, v)
			}
		}
		if !has_from && len(ctx.caller_sid) > 0 {
			strings.write_string(&sb, `,"from_session_id":`)
			json_write_str(&sb, ctx.caller_sid)
		}
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)

	case "memory":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin team memory <team_id>", true)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"team_memory","team_id":`)
		json_write_str(&sb, rest[0])
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)

	case "complete":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin team complete <team_id> [--status done|failed|cancelled] [--summary <text>]", true)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"team_complete","team_id":`)
		json_write_str(&sb, rest[0])
		for i := 1; i < len(rest); i += 1 {
			key := ""
			switch rest[i] {
			case "--status":  key = "status"
			case "--summary": key = "summary"
			}
			if len(key) > 0 {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", fmt.tprintf("Missing value for --%s", key), true)
				strings.write_byte(&sb, ',')
				json_write_str(&sb, key)
				strings.write_byte(&sb, ':')
				json_write_str(&sb, v)
			}
		}
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)
	}
	return cli_format_out(ctx, "", fmt.tprintf("Unknown team subcommand: %s", act), true)
}

// ── 10. hook / hooks ─────────────────────────────────────────────────────────

@(private = "file")
cli_cmd_hook :: proc(ctx: ^Cli_Ctx, args: []string) -> (string, bool) {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		return cli_format_out(ctx, "", "Usage: diri-odin hook <list|register|remove|test|wrappers> [options]", false)
	}
	act := args[0]
	rest := args[1:]

	switch act {
	case "list", "ls":
		rep, err := cli_send_daemon_op(ctx, `{"op":"hooks_list"}`)
		return cli_format_out(ctx, rep, rep, err)

	case "register":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin hook register <name> --event <event> --command <cmd> [--cwd <dir>] [--timeout-ms <ms>]", true)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"hooks_register","name":`)
		json_write_str(&sb, rest[0])
		for i := 1; i < len(rest); i += 1 {
			switch rest[i] {
			case "--event":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --event", true)
				strings.write_string(&sb, `,"event":`); json_write_str(&sb, v)
			case "--command":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --command", true)
				strings.write_string(&sb, `,"command":`); json_write_str(&sb, v)
			case "--cwd":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --cwd", true)
				strings.write_string(&sb, `,"cwd":`); json_write_str(&sb, v)
			case "--timeout-ms":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --timeout-ms", true)
				n, nok := strconv.parse_int(v); if !nok do return cli_format_out(ctx, "", "Invalid integer for --timeout-ms", true)
				fmt.sbprintf(&sb, `,"timeout_ms":%d`, n)
			case "--enabled":
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --enabled", true)
				fmt.sbprintf(&sb, `,"enabled":%v`, strings.equal_fold(v, "true"))
			case:
				return cli_format_out(ctx, "", fmt.tprintf("Unknown flag: %s", rest[i]), true)
			}
		}
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)

	case "remove", "rm":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin hook remove <id>", true)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"hooks_remove","id":`)
		json_write_str(&sb, rest[0])
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)

	case "test":
		if len(rest) == 0 do return cli_format_out(ctx, "", "Usage: diri-odin hook test <event> [--payload <json>]", true)
		ev := rest[0]
		payload := "{}"
		for i := 1; i < len(rest); i += 1 {
			if rest[i] == "--payload" {
				v, ok := cli_next_arg(rest, &i); if !ok do return cli_format_out(ctx, "", "Missing value for --payload", true)
				payload = v
			}
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"hooks_test","event":`)
		json_write_str(&sb, ev)
		strings.write_string(&sb, `,"payload":`)
		json_write_str(&sb, payload)
		strings.write_byte(&sb, '}')
		rep, err := cli_send_daemon_op(ctx, strings.to_string(sb))
		return cli_format_out(ctx, rep, rep, err)

	case "wrappers":
		raw := hooks_agent_wrappers_json("", ctx.sock, context.temp_allocator)
		return cli_format_out(ctx, raw, raw, false)
	}
	return cli_format_out(ctx, "", fmt.tprintf("Unknown hook subcommand: %s", act), true)
}
