package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// CLI entry points for per-agent defaults, sessions, and schedules — exact parity with the
// Settings › General › Agents UI and the MCP tools:
//
//   diri-odin --agent-defaults [--agent claude|codex|gemini] [--model <id|default>] [--effort <level|default>] [--extra-args <flags>] [--sock <path>]
//   diri-odin --schedule [--list | --delete <id> | --prompt <text> (--when <words> | --cron <expr> | --in-minutes <n>) [--model <id>] [--effort <level>] [--extra-args <flags>] [--name <name>] [--cwd <dir>] [--host <host>] [--id <id>] [--paused true|false]] [--sock <path>]
//   diri-odin --open-session [--kind chat|claude|codex|...] [--model <id>] [--effort <level>] [--extra-args <flags>] [--cwd <dir>] [--title <title>] [--prompt <text>] [--host <host>] [--sock <path>]

@(private = "file")
cli_default_sock :: proc(custom: string) -> string {
	if len(custom) > 0 do return custom
	return fmt.tprintf("%s/daemon.sock", diri_ensure_data_dir())
}

agent_defaults_cli_run :: proc(args: []string, direct: ^Daemon = nil) -> (out: string, is_err: bool) {
	sock := ""
	obj := make(json.Object, context.temp_allocator)
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		next :: proc(args: []string, i: ^int) -> (string, bool) {
			if i^ + 1 >= len(args) do return "", false
			i^ += 1
			return args[i^], true
		}
		switch a {
		case "--sock":
			v, ok := next(args, &i)
			if !ok do return "Missing value for --sock", true
			sock = v
		case "--agent":
			v, ok := next(args, &i)
			if !ok do return "Missing value for --agent", true
			obj["agent"] = json.String(v)
		case "--model", "--default-model":
			v, ok := next(args, &i)
			if !ok do return "Missing value for --model", true
			obj["default_model"] = json.String(v)
		case "--effort":
			v, ok := next(args, &i)
			if !ok do return "Missing value for --effort", true
			obj["effort"] = json.String(v)
		case "--extra-args":
			v, ok := next(args, &i)
			if !ok do return "Missing value for --extra-args", true
			obj["extra_args"] = json.String(v)
		case "-h", "--help":
			return "Usage: diri-odin --agent-defaults [--agent claude|codex|gemini] [--model <id|default>] [--effort <level|default>] [--extra-args <flags>] [--sock <path>]", false
		case:
			return fmt.tprintf("Unknown flag: %s", a), true
		}
	}
	srv := Mcp_Server{sock_path = cli_default_sock(sock), direct_daemon = direct}
	return mcp_tool_agent_defaults(&srv, obj, context.temp_allocator)
}

schedule_cli_run :: proc(args: []string, direct: ^Daemon = nil) -> (out: string, is_err: bool) {
	sock := ""
	is_list := false
	del_id := ""
	obj := make(json.Object, context.temp_allocator)
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		next :: proc(args: []string, i: ^int) -> (string, bool) {
			if i^ + 1 >= len(args) do return "", false
			i^ += 1
			return args[i^], true
		}
		switch a {
		case "--sock":
			v, ok := next(args, &i); if !ok do return "Missing value for --sock", true
			sock = v
		case "--list":
			is_list = true
		case "--delete":
			v, ok := next(args, &i); if !ok do return "Missing value for --delete", true
			del_id = v
		case "--id", "--schedule-id":
			v, ok := next(args, &i); if !ok do return "Missing value for --id", true
			obj["schedule_id"] = json.String(v)
		case "--prompt":
			v, ok := next(args, &i); if !ok do return "Missing value for --prompt", true
			obj["prompt"] = json.String(v)
		case "--when":
			v, ok := next(args, &i); if !ok do return "Missing value for --when", true
			obj["when"] = json.String(v)
		case "--cron":
			v, ok := next(args, &i); if !ok do return "Missing value for --cron", true
			obj["cron"] = json.String(v)
		case "--in-minutes":
			v, ok := next(args, &i); if !ok do return "Missing value for --in-minutes", true
			n, nok := strconv.parse_i64(v)
			if !nok do return "Invalid number for --in-minutes", true
			obj["in_minutes"] = json.Integer(n)
		case "--name":
			v, ok := next(args, &i); if !ok do return "Missing value for --name", true
			obj["name"] = json.String(v)
		case "--cwd":
			v, ok := next(args, &i); if !ok do return "Missing value for --cwd", true
			obj["cwd"] = json.String(v)
		case "--model", "--model-id":
			v, ok := next(args, &i); if !ok do return "Missing value for --model", true
			obj["model_id"] = json.String(v)
		case "--effort":
			v, ok := next(args, &i); if !ok do return "Missing value for --effort", true
			obj["effort"] = json.String(v)
		case "--extra-args":
			v, ok := next(args, &i); if !ok do return "Missing value for --extra-args", true
			obj["extra_args"] = json.String(v)
		case "--host":
			v, ok := next(args, &i); if !ok do return "Missing value for --host", true
			obj["host"] = json.String(v)
		case "--paused":
			v, ok := next(args, &i); if !ok do return "Missing value for --paused", true
			obj["paused"] = json.Boolean(strings.to_lower(v, context.temp_allocator) == "true")
		case "-h", "--help":
			return "Usage: diri-odin --schedule [--list | --delete <id> | --prompt <text> --when <words>|--cron <expr> [--model <id>] [--effort <level>] [--extra-args <flags>] [--name <name>] [--cwd <dir>] [--id <id>]] [--sock <path>]", false
		case:
			return fmt.tprintf("Unknown flag: %s", a), true
		}
	}
	srv := Mcp_Server{sock_path = cli_default_sock(sock), direct_daemon = direct}
	if is_list do return mcp_tool_list_schedules(&srv, obj, context.temp_allocator)
	if len(del_id) > 0 {
		obj["schedule_id"] = json.String(del_id)
		return mcp_tool_delete_schedule(&srv, obj, context.temp_allocator)
	}
	return mcp_tool_schedule_agent(&srv, obj, context.temp_allocator)
}

open_session_cli_run :: proc(args: []string) -> (out: string, is_err: bool) {
	sock := ""
	obj := make(json.Object, context.temp_allocator)
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		next :: proc(args: []string, i: ^int) -> (string, bool) {
			if i^ + 1 >= len(args) do return "", false
			i^ += 1
			return args[i^], true
		}
		switch a {
		case "--sock":
			v, ok := next(args, &i); if !ok do return "Missing value for --sock", true
			sock = v
		case "--kind":
			v, ok := next(args, &i); if !ok do return "Missing value for --kind", true
			obj["kind"] = json.String(v)
		case "--model", "--model-id":
			v, ok := next(args, &i); if !ok do return "Missing value for --model", true
			obj["model_id"] = json.String(v)
		case "--effort":
			v, ok := next(args, &i); if !ok do return "Missing value for --effort", true
			obj["effort"] = json.String(v)
		case "--extra-args":
			v, ok := next(args, &i); if !ok do return "Missing value for --extra-args", true
			obj["extra_args"] = json.String(v)
		case "--cwd":
			v, ok := next(args, &i); if !ok do return "Missing value for --cwd", true
			obj["cwd"] = json.String(v)
		case "--title":
			v, ok := next(args, &i); if !ok do return "Missing value for --title", true
			obj["title"] = json.String(v)
		case "--prompt":
			v, ok := next(args, &i); if !ok do return "Missing value for --prompt", true
			obj["prompt"] = json.String(v)
		case "--host":
			v, ok := next(args, &i); if !ok do return "Missing value for --host", true
			obj["host"] = json.String(v)
		case "-h", "--help":
			return "Usage: diri-odin --open-session [--kind chat|claude|codex|...] [--model <id>] [--effort <level>] [--extra-args <flags>] [--cwd <dir>] [--title <title>] [--prompt <text>] [--host <host>] [--sock <path>]", false
		case:
			return fmt.tprintf("Unknown flag: %s", a), true
		}
	}
	srv := Mcp_Server{sock_path = cli_default_sock(sock)}
	return mcp_tool_open_session(&srv, obj, context.temp_allocator)
}

agent_defaults_cli_main :: proc(args: []string) -> int {
	out, is_err := agent_defaults_cli_run(args)
	if is_err { fmt.eprintln(out); return 1 }
	fmt.println(out)
	return 0
}

schedule_cli_main :: proc(args: []string) -> int {
	out, is_err := schedule_cli_run(args)
	if is_err { fmt.eprintln(out); return 1 }
	fmt.println(out)
	return 0
}

open_session_cli_main :: proc(args: []string) -> int {
	out, is_err := open_session_cli_run(args)
	if is_err { fmt.eprintln(out); return 1 }
	fmt.println(out)
	return 0
}
