package diri

// First-class CLI entry point for starting multi-agent orchestration in one command:
//
//   diri-odin --orchestrate --goal <text> [--task <text>]... [--workers <N>] [--cwd <dir>]
//     [--model <id>] [--lead-model <id>] [--worker-model <id>] [--effort <level>]
//     [--worktrees | --no-worktrees] [--base <ref>] [--title <title>]
//     [--split none|left|right|bottom] [--wait] [--timeout <sec>] [--dry-run] [--sock <path>]
//
// Launches a parent lead session plus N nested child worker sessions (in isolated git worktrees
// when cwd is a git repository unless --no-worktrees is passed) with structured handoff reporting
// via `diri_report_to_parent`, and emits machine-readable versioned JSON on stdout.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

ORCHESTRATE_SCHEMA_VERSION :: 1
ORCHESTRATE_MAX_WORKERS    :: 8

Orchestrate_Worktree_Mode :: enum u8 {
	Auto,
	On,
	Off,
}

Orchestrate_Options :: struct {
	goal:         string,
	tasks:        [dynamic]string,
	workers:      int, // 0 = auto (len(tasks) or 2)
	cwd:          string,
	lead_model:   string,
	worker_model: string,
	effort:       string,
	worktrees:    Orchestrate_Worktree_Mode,
	base:         string,
	title:        string,
	split:        string,
	wait:         bool,
	timeout_s:    f64,
	dry_run:      bool,
	sock:         string,
	help:         bool,
}

Orchestrate_Worker_Result :: struct {
	index:             int,
	session_id:        string,
	parent_session_id: string,
	title:             string,
	task:              string,
	model_id:          string,
	cwd:               string,
	worktree:          bool,
	settled:           bool,
	status:            string,
	reply:             string,
	err:               string,
}

orchestrate_options_destroy :: proc(o: ^Orchestrate_Options) {
	delete(o.tasks)
	o^ = {}
}

orchestrate_usage :: proc() -> string {
	return "Usage: diri-odin --orchestrate --goal <text> [--task <text>]... [--workers <1..8>] [--cwd <dir>] [--model <id>] [--lead-model <id>] [--worker-model <id>] [--effort <level>] [--worktrees|--no-worktrees] [--base <ref>] [--title <title>] [--split none|left|right|bottom] [--wait] [--timeout <sec>] [--dry-run] [--sock <path>]"
}

orchestrate_parse_args :: proc(args: []string, allocator := context.temp_allocator) -> (opts: Orchestrate_Options, err_msg: string) {
	opts.tasks = make([dynamic]string, 0, 4, allocator)
	opts.split = "none"
	opts.timeout_s = 300
	shared_model := ""

	next :: proc(args: []string, i: ^int) -> (string, bool) {
		if i^ + 1 >= len(args) do return "", false
		i^ += 1
		return args[i^], true
	}

	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch a {
		case "-h", "--help":
			opts.help = true
			return opts, ""
		case "--goal":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --goal"
			opts.goal = strings.trim_space(v)
		case "--task":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --task"
			tr := strings.trim_space(v)
			if len(tr) > 0 do append(&opts.tasks, tr)
		case "--workers":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --workers"
			n, nok := strconv.parse_int(v)
			if !nok || n < 1 || n > ORCHESTRATE_MAX_WORKERS {
				return opts, fmt.tprintf("--workers must be an integer between 1 and %d", ORCHESTRATE_MAX_WORKERS)
			}
			opts.workers = n
		case "--cwd":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --cwd"
			opts.cwd = path_expand_home(strings.trim_space(v))
		case "--model", "--model-id":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --model"
			shared_model = strings.trim_space(v)
		case "--lead-model":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --lead-model"
			opts.lead_model = strings.trim_space(v)
		case "--worker-model":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --worker-model"
			opts.worker_model = strings.trim_space(v)
		case "--effort":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --effort"
			opts.effort = strings.trim_space(v)
		case "--worktrees":
			opts.worktrees = .On
		case "--no-worktrees":
			opts.worktrees = .Off
		case "--base":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --base"
			opts.base = strings.trim_space(v)
		case "--title":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --title"
			opts.title = strings.trim_space(v)
		case "--split":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --split"
			low := strings.to_lower(strings.trim_space(v), allocator)
			if low != "none" && low != "left" && low != "right" && low != "bottom" {
				return opts, "--split must be one of: none, left, right, bottom"
			}
			opts.split = low
		case "--wait":
			opts.wait = true
		case "--timeout":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --timeout"
			f, fok := strconv.parse_f64(v)
			if !fok || f <= 0 do return opts, "--timeout must be a positive number of seconds"
			opts.timeout_s = f
		case "--dry-run":
			opts.dry_run = true
		case "--sock":
			v, ok := next(args, &i); if !ok do return opts, "Missing value for --sock"
			opts.sock = strings.trim_space(v)
		case:
			return opts, fmt.tprintf("Unknown flag: %s", a)
		}
	}

	if len(opts.goal) == 0 do return opts, "Missing required --goal <text>"
	if len(opts.lead_model) == 0 do opts.lead_model = shared_model
	if len(opts.worker_model) == 0 do opts.worker_model = shared_model
	if len(opts.effort) > 0 {
		if _, ok := effort_parse_or_default(opts.effort); !ok {
			return opts, "Unknown effort level (use default, none, minimal, low, medium, high, xhigh, max, or ultra)"
		}
	}
	if len(opts.tasks) > ORCHESTRATE_MAX_WORKERS {
		return opts, fmt.tprintf("At most %d --task slices are supported per run", ORCHESTRATE_MAX_WORKERS)
	}
	if opts.workers == 0 {
		opts.workers = len(opts.tasks) > 0 ? len(opts.tasks) : 2
	}
	if len(opts.cwd) == 0 {
		if cur, cerr := os.get_working_directory(allocator); cerr == nil {
			opts.cwd = cur
		}
	}
	return opts, ""
}

@(private = "file")
orchestrate_resolve_tasks :: proc(opts: ^Orchestrate_Options, allocator := context.temp_allocator) -> []string {
	count := opts.workers
	out := make([]string, count, allocator)
	for i in 0 ..< count {
		if i < len(opts.tasks) {
			out[i] = opts.tasks[i]
		} else if count == 2 && len(opts.tasks) == 0 {
			if i == 0 {
				out[i] = "Investigate the codebase, design the changes, and implement the primary solution."
			} else {
				out[i] = "Write focused verification tests, check edge cases, and validate the build."
			}
		} else {
			out[i] = fmt.tprintf("Workstream %d of %d for the goal: take ownership of a distinct slice without overlapping other workers.", i + 1, count)
		}
	}
	return out
}

@(private = "file")
orchestrate_use_worktrees :: proc(opts: ^Orchestrate_Options) -> bool {
	switch opts.worktrees {
	case .On:  return true
	case .Off: return false
	case .Auto:
		_, _, is_git := checkout_resolve_git_dirs(opts.cwd, context.temp_allocator)
		return is_git
	}
	return false
}

@(private = "file")
orchestrate_worker_prompt :: proc(goal, task: string, idx, total: int, use_worktree: bool, allocator := context.temp_allocator) -> string {
	wt_note := use_worktree ? "You are running in an isolated git worktree so your edits will not conflict with sibling workers." : "Coordinate edits carefully within the shared working directory."
	return fmt.aprintf(
		"You are Worker %d of %d on an orchestrated team.\n\nGoal:\n%s\n\nAssigned slice:\n%s\n\n%s\n\nWhen finished (or if blocked), call diri_report_to_parent with status (\"done\", \"blocked\", or \"failed\"), a concise summary, and changed files or verification results in details.",
		idx, total, goal, task, wt_note,
		allocator = allocator,
	)
}

@(private = "file")
orchestrate_lead_prompt :: proc(goal: string, workers: []Orchestrate_Worker_Result, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "You are the Lead coordinating %d child worker sessions.\n\nGoal:\n%s\n\nSpawned workers:\n", len(workers), goal)
	for w in workers {
		fmt.sbprintf(&sb, "- Worker %d (%s): %s", w.index, w.session_id, w.task)
		if len(w.cwd) > 0 do fmt.sbprintf(&sb, " [cwd: %s]", w.cwd)
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, "\nMonitor progress with diri_list_children, diri_wait_for_session, and diri_read_session. Collect each worker's handoff report, verify integration and conflicts, and provide a concise final summary of results and any remaining blockers.")
	return strings.to_string(sb)
}

@(private = "file")
orchestrate_ensure_daemon :: proc(sock_path: string) -> bool {
	csock := strings.clone_to_cstring(sock_path, context.temp_allocator)
	if fd := diri_uds_connect(csock); fd >= 0 {
		diri_fd_close(fd)
		return true
	}
	dir := filepath.dir(sock_path)
	state_path := fmt.tprintf("%s/state.json", dir)
	log_path := fmt.tprintf("%s/daemon.log", dir)
	c: Daemon_Client
	daemon_client_init(&c, sock_path, state_path, log_path)
	defer daemon_client_destroy(&c)
	return daemon_client_connect_or_spawn(&c)
}

orchestrate_cli_run :: proc(args: []string, srv_override: ^Mcp_Server = nil) -> (out: string, is_err: bool) {
	opts, perr := orchestrate_parse_args(args, context.temp_allocator)
	if len(perr) > 0 do return perr, true
	if opts.help do return orchestrate_usage(), false

	tasks := orchestrate_resolve_tasks(&opts, context.temp_allocator)
	use_wt := orchestrate_use_worktrees(&opts)
	lead_title := len(opts.title) > 0 ? opts.title : fmt.tprintf("Team: %s", clean_provisional_title(opts.goal, context.temp_allocator))
	lead_model_eff := len(opts.lead_model) > 0 ? opts.lead_model : DEFAULT_MODEL_ID
	worker_model_eff := len(opts.worker_model) > 0 ? opts.worker_model : DEFAULT_MODEL_ID

	if opts.dry_run {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		fmt.sbprintf(&sb, `{{"schema_version":%d,"ok":true,"dry_run":true,"goal":`, ORCHESTRATE_SCHEMA_VERSION)
		json_write_str(&sb, opts.goal)
		strings.write_string(&sb, `,"cwd":`)
		json_write_str(&sb, opts.cwd)
		fmt.sbprintf(&sb, `,"worktrees":%v,"lead":{{"title":`, use_wt)
		json_write_str(&sb, lead_title)
		strings.write_string(&sb, `,"model_id":`)
		json_write_str(&sb, lead_model_eff)
		strings.write_string(&sb, `},"workers":[`)
		for tk, i in tasks {
			if i > 0 do strings.write_byte(&sb, ',')
			fmt.sbprintf(&sb, `{{"index":%d,"title":`, i + 1)
			json_write_str(&sb, fmt.tprintf("Worker %d: %s", i + 1, clean_provisional_title(tk, context.temp_allocator)))
			strings.write_string(&sb, `,"task":`)
			json_write_str(&sb, tk)
			strings.write_string(&sb, `,"model_id":`)
			json_write_str(&sb, worker_model_eff)
			fmt.sbprintf(&sb, `,"worktree":%v}}`, use_wt)
		}
		strings.write_string(&sb, `]}`)
		return strings.to_string(sb), false
	}

	local_srv: Mcp_Server
	srv := srv_override
	if srv == nil {
		eff_sock := len(opts.sock) > 0 ? opts.sock : fmt.tprintf("%s/daemon.sock", diri_ensure_data_dir())
		if !orchestrate_ensure_daemon(eff_sock) {
			return fmt.tprintf("Could not connect to or start Diri daemon at %s", eff_sock), true
		}
		local_srv = Mcp_Server{sock_path = eff_sock}
		srv = &local_srv
	}

	// 1. Open parent lead session (prompt sent after workers are attached so lead has all worker IDs).
	lead_args := make(json.Object, context.temp_allocator)
	lead_args["kind"] = json.String("chat")
	lead_args["title"] = json.String(lead_title)
	if len(opts.cwd) > 0 do lead_args["cwd"] = json.String(opts.cwd)
	if len(opts.lead_model) > 0 do lead_args["model_id"] = json.String(opts.lead_model)
	if len(opts.effort) > 0 do lead_args["effort"] = json.String(opts.effort)

	lead_res, lead_err := mcp_dispatch_tool(srv, "diri_open_session", lead_args, context.temp_allocator)
	if lead_err do return fmt.tprintf("Failed to open lead session: %s", lead_res), true

	lead_id := ""
	lead_cwd := opts.cwd
	lead_model_actual := lead_model_eff
	if lv, lerr := json.parse(transmute([]u8)lead_res, allocator = context.temp_allocator); lerr == .None {
		if lo, ok := lv.(json.Object); ok {
			lead_id = json_obj_str(lo, "session_id", "")
			if c := json_obj_str(lo, "cwd", ""); len(c) > 0 do lead_cwd = c
			if m := json_obj_str(lo, "model_id", ""); len(m) > 0 do lead_model_actual = m
		}
	}
	if len(lead_id) == 0 do return fmt.tprintf("Lead session created without session_id: %s", lead_res), true

	// 2. Open N nested child worker sessions (parent_session_id = lead_id, isolated worktrees when enabled).
	workers := make([]Orchestrate_Worker_Result, len(tasks), context.temp_allocator)
	spawned_ok := 0
	for tk, i in tasks {
		wtitle := fmt.tprintf("Worker %d: %s", i + 1, clean_provisional_title(tk, context.temp_allocator))
		wprompt := orchestrate_worker_prompt(opts.goal, tk, i + 1, len(tasks), use_wt, context.temp_allocator)

		wargs := make(json.Object, context.temp_allocator)
		wargs["kind"] = json.String("chat")
		wargs["parent_session_id"] = json.String(lead_id)
		wargs["title"] = json.String(wtitle)
		wargs["prompt"] = json.String(wprompt)
		if len(opts.cwd) > 0 do wargs["cwd"] = json.String(opts.cwd)
		if len(opts.worker_model) > 0 do wargs["model_id"] = json.String(opts.worker_model)
		if len(opts.effort) > 0 do wargs["effort"] = json.String(opts.effort)
		if use_wt {
			wargs["worktree"] = json.Boolean(true)
			if len(opts.base) > 0 do wargs["base"] = json.String(opts.base)
		}
		if i == 0 && opts.split != "none" do wargs["split"] = json.String(opts.split)

		wres, werr := mcp_dispatch_tool(srv, "diri_open_session", wargs, context.temp_allocator)
		wr := Orchestrate_Worker_Result{
			index             = i + 1,
			parent_session_id = lead_id,
			title             = wtitle,
			task              = tk,
			model_id          = worker_model_eff,
			worktree          = use_wt,
		}
		if werr {
			wr.err = wres
		} else {
			if wv, verr := json.parse(transmute([]u8)wres, allocator = context.temp_allocator); verr == .None {
				if wo, ok := wv.(json.Object); ok {
					wr.session_id = json_obj_str(wo, "session_id", "")
					wr.cwd = json_obj_str(wo, "cwd", "")
					if m := json_obj_str(wo, "model_id", ""); len(m) > 0 do wr.model_id = m
				}
			}
			if len(wr.session_id) > 0 do spawned_ok += 1
			else do wr.err = "missing session_id"
		}
		workers[i] = wr
	}

	// 3. Send coordination prompt to lead with worker session IDs & worktree paths.
	lead_prompt := orchestrate_lead_prompt(opts.goal, workers, context.temp_allocator)
	send_args := make(json.Object, context.temp_allocator)
	send_args["session_id"] = json.String(lead_id)
	send_args["prompt"] = json.String(lead_prompt)
	if len(opts.effort) > 0 do send_args["effort"] = json.String(opts.effort)
	send_res, send_err := mcp_dispatch_tool(srv, "diri_send_message", send_args, context.temp_allocator)
	if send_err do return fmt.tprintf("Failed to dispatch lead coordination prompt: %s", send_res), true

	// 4. Optional --wait: wait for each worker, then wait for lead to synthesize.
	lead_settled := false
	lead_reply := ""
	if opts.wait {
		for &w in workers {
			if len(w.session_id) == 0 do continue
			wait_args := make(json.Object, context.temp_allocator)
			wait_args["session_id"] = json.String(w.session_id)
			wait_args["timeout_s"] = json.Float(opts.timeout_s)
			wout, werr := mcp_dispatch_tool(srv, "diri_wait_for_session", wait_args, context.temp_allocator)
			if werr {
				w.err = wout
			} else if wv, verr := json.parse(transmute([]u8)wout, allocator = context.temp_allocator); verr == .None {
				if wo, ok := wv.(json.Object); ok {
					w.settled = json_obj_bool(wo, "settled", false)
					w.status = json_obj_str(wo, "status", "")
					w.reply = json_obj_str(wo, "reply", "")
				}
			}
		}
		lwait := make(json.Object, context.temp_allocator)
		lwait["session_id"] = json.String(lead_id)
		lwait["timeout_s"] = json.Float(opts.timeout_s)
		lout, lerr := mcp_dispatch_tool(srv, "diri_wait_for_session", lwait, context.temp_allocator)
		if !lerr {
			if lv, verr := json.parse(transmute([]u8)lout, allocator = context.temp_allocator); verr == .None {
				if lo, ok := lv.(json.Object); ok {
					lead_settled = json_obj_bool(lo, "settled", false)
					lead_reply = json_obj_str(lo, "reply", "")
				}
			}
		}
	}

	// 5. Emit machine-readable JSON summary.
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	fmt.sbprintf(&sb, `{{"schema_version":%d,"ok":%v,"dry_run":false,"goal":`, ORCHESTRATE_SCHEMA_VERSION, spawned_ok == len(workers))
	json_write_str(&sb, opts.goal)
	strings.write_string(&sb, `,"cwd":`)
	json_write_str(&sb, lead_cwd)
	fmt.sbprintf(&sb, `,"worktrees":%v,"waited":%v,"lead":{{"session_id":`, use_wt, opts.wait)
	json_write_str(&sb, lead_id)
	strings.write_string(&sb, `,"title":`)
	json_write_str(&sb, lead_title)
	strings.write_string(&sb, `,"model_id":`)
	json_write_str(&sb, lead_model_actual)
	if opts.wait {
		fmt.sbprintf(&sb, `,"settled":%v,"reply":`, lead_settled)
		json_write_str(&sb, lead_reply)
	}
	strings.write_string(&sb, `},"workers":[`)
	for w, i in workers {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `{{"index":%d,"session_id":`, w.index)
		json_write_str(&sb, w.session_id)
		strings.write_string(&sb, `,"parent_session_id":`)
		json_write_str(&sb, w.parent_session_id)
		strings.write_string(&sb, `,"title":`)
		json_write_str(&sb, w.title)
		strings.write_string(&sb, `,"task":`)
		json_write_str(&sb, w.task)
		strings.write_string(&sb, `,"model_id":`)
		json_write_str(&sb, w.model_id)
		strings.write_string(&sb, `,"cwd":`)
		json_write_str(&sb, w.cwd)
		fmt.sbprintf(&sb, `,"worktree":%v`, w.worktree)
		if opts.wait {
			fmt.sbprintf(&sb, `,"settled":%v,"status":`, w.settled)
			json_write_str(&sb, w.status)
			strings.write_string(&sb, `,"reply":`)
			json_write_str(&sb, w.reply)
		}
		if len(w.err) > 0 {
			strings.write_string(&sb, `,"error":`)
			json_write_str(&sb, w.err)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `]}`)
	return strings.to_string(sb), spawned_ok == 0
}

orchestrate_cli_main :: proc(args: []string) -> int {
	out, is_err := orchestrate_cli_run(args)
	if is_err {
		fmt.eprintln(out)
		return 1
	}
	fmt.println(out)
	return 0
}

// Helper for ⌘K "Start agent team" command palette entry: opens a clean chat and seeds a
// plain lead coordination prompt prefix so the user types their goal and hits Enter.
orchestrate_palette_start :: proc(app: ^App_State) {
	start_new_chat_home(app)
	app.composer_field.len = 0
	app.composer_field.cursor = 0
	app.composer_field.sel_anchor = 0
	_ = field_append_text(&app.composer_field, "Coordinate a team on this goal (spawn child workers in worktrees with diri_open_session, collect their diri_report_to_parent handoffs via diri_wait_for_session, and summarize): ")
	app.beh.focused_id = ID_COMPOSER_INPUT
}
