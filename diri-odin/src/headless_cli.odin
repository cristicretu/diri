package diri

// First-class headless server CLI and user-level daemon service management.
//
// Subcommands:
//   diri headless [--bind <ip>] [--port <port>] [--sock <path>] [--state <path>]
//   diri daemon start   [--bind <ip>] [--port <port>] [--sock <path>] [--state <path>] [--json]
//   diri daemon stop    [--sock <path>] [--force] [--json]
//   diri daemon restart [--bind <ip>] [--port <port>] [--sock <path>] [--state <path>] [--force] [--json]
//   diri daemon status  [--sock <path>] [--json]
//   diri daemon install-service   [--bind <ip>] [--port <port>] [--sock <path>] [--state <path>] [--dry-run] [--no-start] [--json]
//   diri daemon uninstall-service [--json]
//
// User-level service installation is strictly owner-only (zero sudo, zero root configuration):
//   - Linux: $XDG_CONFIG_HOME/systemd/user/diri-odin.service (or ~/.config/systemd/user/diri-odin.service)
//   - macOS: ~/Library/LaunchAgents/dev.diri-odin.headless.plist

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "../sysport/posix"

HEADLESS_LAUNCHD_LABEL :: "dev.diri-odin.headless"
HEADLESS_SYSTEMD_UNIT  :: "diri-odin.service"

// Allowlisted non-secret environment variables captured into user service definitions.
HEADLESS_CAPTURED_ENV := [?]string{
	"PATH",
	"HOME",
	"DIRI_HOME",
	"XDG_CONFIG_HOME",
	"XDG_DATA_HOME",
	"LANG",
	"LC_ALL",
}

g_daemon_headless:    bool
g_headless_bind_set:  bool
g_headless_bind_ip:   u32
g_headless_port_set:  bool
g_headless_bind_port: int

// ── Headless runtime configuration ───────────────────────────────────────────

headless_mode_active :: proc() -> bool {
	if g_daemon_headless do return true
	return os.get_env("DIRI_HEADLESS", context.temp_allocator) == "1"
}

// Parses an allowed bind IPv4 address: 127.0.0.1, localhost, or a Tailscale IP in 100.64.0.0/10.
headless_parse_bind_ip :: proc(raw: string) -> (ip: u32, ok: bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 do return 0, false
	if strings.equal_fold(s, "localhost") do return 0x7F000001, true
	parsed, pok := phone_parse_ipv4(s)
	if !pok do return 0, false
	if parsed == 0x7F000001 || phone_ip_tailnet(parsed) do return parsed, true
	return 0, false
}

headless_parse_port :: proc(raw: string) -> (port: int, ok: bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 do return 0, false
	return phone_parse_uint(s, 65535)
}

headless_bind_target :: proc() -> (ip: u32, port: int, active: bool) {
	if g_headless_bind_set || g_headless_port_set {
		out_ip := g_headless_bind_set ? g_headless_bind_ip : u32(0x7F000001)
		out_port := g_headless_port_set ? g_headless_bind_port : PHONE_PORT
		return out_ip, out_port, true
	}
	ebind := strings.trim_space(os.get_env("DIRI_HEADLESS_BIND", context.temp_allocator))
	eport := strings.trim_space(os.get_env("DIRI_HEADLESS_PORT", context.temp_allocator))
	if len(ebind) == 0 && len(eport) == 0 do return 0, 0, false
	out_ip := u32(0x7F000001)
	if len(ebind) > 0 {
		parsed, ok := headless_parse_bind_ip(ebind)
		if !ok do return 0, 0, false
		out_ip = parsed
	}
	out_port := PHONE_PORT
	if len(eport) > 0 {
		p, ok := headless_parse_port(eport)
		if !ok do return 0, 0, false
		out_port = p
	}
	return out_ip, out_port, true
}

headless_phone_override_active :: proc() -> bool {
	_, _, active := headless_bind_target()
	return active
}

// ── CLI argument parsing ─────────────────────────────────────────────────────

Headless_Cli_Opts :: struct {
	bind:      string,
	bind_ip:   u32,
	has_bind:  bool,
	port:      int,
	has_port:  bool,
	sock:      string,
	state:     string,
	force:     bool,
	as_json:   bool,
	dry_run:   bool,
	no_start:  bool,
	want_help: bool,
}

headless_parse_opts :: proc(args: []string) -> (opts: Headless_Cli_Opts, err: string) {
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "-h" || a == "--help":
			opts.want_help = true
		case a == "--json":
			opts.as_json = true
		case a == "--force" || a == "-f":
			opts.force = true
		case a == "--dry-run":
			opts.dry_run = true
		case a == "--no-start":
			opts.no_start = true
		case a == "--bind" || strings.has_prefix(a, "--bind="):
			val := ""
			if strings.has_prefix(a, "--bind=") {
				val = a[len("--bind="):]
			} else if i + 1 < len(args) {
				i += 1
				val = args[i]
			} else {
				return opts, "missing value for --bind"
			}
			ip, ok := headless_parse_bind_ip(val)
			if !ok {
				return opts, fmt.tprintf("invalid --bind address %q (use 127.0.0.1, localhost, or a Tailscale IPv4 address in 100.64.0.0/10)", val)
			}
			opts.bind = val
			opts.bind_ip = ip
			opts.has_bind = true
		case a == "--port" || strings.has_prefix(a, "--port="):
			val := ""
			if strings.has_prefix(a, "--port=") {
				val = a[len("--port="):]
			} else if i + 1 < len(args) {
				i += 1
				val = args[i]
			} else {
				return opts, "missing value for --port"
			}
			p, ok := headless_parse_port(val)
			if !ok {
				return opts, fmt.tprintf("invalid --port value %q (expected 0-65535)", val)
			}
			opts.port = p
			opts.has_port = true
		case a == "--sock" || strings.has_prefix(a, "--sock="):
			if strings.has_prefix(a, "--sock=") {
				opts.sock = a[len("--sock="):]
			} else if i + 1 < len(args) {
				i += 1
				opts.sock = args[i]
			} else {
				return opts, "missing value for --sock"
			}
		case a == "--state" || strings.has_prefix(a, "--state="):
			if strings.has_prefix(a, "--state=") {
				opts.state = a[len("--state="):]
			} else if i + 1 < len(args) {
				i += 1
				opts.state = args[i]
			} else {
				return opts, "missing value for --state"
			}
		case:
			return opts, fmt.tprintf("unknown argument: %s", a)
		}
	}
	return opts, ""
}

// ── Path and directory helpers ───────────────────────────────────────────────

@(private = "file")
headless_resolve_paths :: proc(opts: ^Headless_Cli_Opts) -> (sock, state, log: string) {
	sock = len(opts.sock) > 0 ? strings.clone(opts.sock, context.temp_allocator) : diri_default_sock_path(context.temp_allocator)
	if len(opts.state) > 0 {
		state = strings.clone(opts.state, context.temp_allocator)
	} else if len(opts.sock) > 0 {
		if slash := strings.last_index_byte(opts.sock, '/'); slash > 0 {
			state = fmt.tprintf("%s/state.json", opts.sock[:slash])
		} else {
			state = diri_default_state_path(context.temp_allocator)
		}
	} else {
		state = diri_default_state_path(context.temp_allocator)
	}
	log = daemon_log_path_for(opts.sock, context.temp_allocator)
	return
}

@(private = "file")
headless_mkdir_parents :: proc(file_path: string) {
	slash := strings.last_index_byte(file_path, '/')
	if slash <= 0 do return
	dir := file_path[:slash]
	if os.exists(dir) do return
	// Create intermediate directories cleanly without altering permissions on existing parents.
	for i := 1; i <= len(dir); i += 1 {
		if i < len(dir) && dir[i] != '/' do continue
		sub := dir[:i]
		if len(sub) == 0 || os.exists(sub) do continue
		_ = os.make_directory(sub)
	}
}

@(private = "file")
headless_ensure_private_parent :: proc(file_path: string) {
	slash := strings.last_index_byte(file_path, '/')
	if slash <= 0 do return
	headless_mkdir_parents(file_path)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(file_path[:slash], context.temp_allocator))
}

// ── Service definition rendering (pure, cross-platform testable) ─────────────

Headless_Env_Pair :: struct {
	key:   string,
	value: string,
}

Headless_Service_Opts :: struct {
	exe_path:   string,
	bind:       string,
	port:       int,
	has_port:   bool,
	sock_path:  string,
	state_path: string,
	log_path:   string,
	env:        []Headless_Env_Pair,
}

headless_systemd_unit_path :: proc(home, xdg_config: string, allocator := context.allocator) -> string {
	base := len(xdg_config) > 0 ? strings.trim_right(xdg_config, "/") : fmt.tprintf("%s/.config", strings.trim_right(home, "/"))
	return fmt.aprintf("%s/systemd/user/%s", base, HEADLESS_SYSTEMD_UNIT, allocator = allocator)
}

headless_launchd_plist_path :: proc(home: string, allocator := context.allocator) -> string {
	return fmt.aprintf("%s/Library/LaunchAgents/%s.plist", strings.trim_right(home, "/"), HEADLESS_LAUNCHD_LABEL, allocator = allocator)
}

headless_current_service_path :: proc(allocator := context.allocator) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do return ""
	when ODIN_OS == .Darwin {
		return headless_launchd_plist_path(home, allocator)
	} else when ODIN_OS == .Linux {
		xdg := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
		return headless_systemd_unit_path(home, xdg, allocator)
	} else {
		return ""
	}
}

@(private = "file")
headless_systemd_escape_arg :: proc(sb: ^strings.Builder, s: string) {
	needs_quote := len(s) == 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c == ' ' || c == '\t' || c == '"' || c == '\\' || c == '\'' {
			needs_quote = true
			break
		}
	}
	if !needs_quote {
		strings.write_string(sb, s)
		return
	}
	strings.write_byte(sb, '"')
	for i in 0 ..< len(s) {
		switch s[i] {
		case '\\': strings.write_string(sb, `\\`)
		case '"':  strings.write_string(sb, `\"`)
		case:      strings.write_byte(sb, s[i])
		}
	}
	strings.write_byte(sb, '"')
}

@(private = "file")
headless_systemd_escape_env :: proc(sb: ^strings.Builder, s: string) {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '\\': strings.write_string(sb, `\\`)
		case '"':  strings.write_string(sb, `\"`)
		case '\n', '\r':
		case:      strings.write_byte(sb, s[i])
		}
	}
}

@(private = "file")
headless_xml_escape :: proc(sb: ^strings.Builder, s: string) {
	for r in s {
		switch r {
		case '&':  strings.write_string(sb, "&amp;")
		case '<':  strings.write_string(sb, "&lt;")
		case '>':  strings.write_string(sb, "&gt;")
		case '"':  strings.write_string(sb, "&quot;")
		case '\'': strings.write_string(sb, "&apos;")
		case:      strings.write_rune(sb, r)
		}
	}
}

headless_service_argv :: proc(opts: Headless_Service_Opts, allocator := context.temp_allocator) -> []string {
	args := make([dynamic]string, 0, 10, allocator)
	append(&args, opts.exe_path, "headless")
	if len(opts.bind) > 0 {
		append(&args, "--bind", opts.bind)
	}
	if opts.has_port {
		append(&args, "--port", fmt.aprintf("%d", opts.port, allocator = allocator))
	}
	if len(opts.sock_path) > 0 {
		append(&args, "--sock", opts.sock_path)
	}
	if len(opts.state_path) > 0 {
		append(&args, "--state", opts.state_path)
	}
	return args[:]
}

headless_render_systemd_unit :: proc(opts: Headless_Service_Opts, allocator := context.allocator) -> string {
	sb := strings.builder_make(0, 1024, allocator)
	strings.write_string(&sb, "[Unit]\n")
	strings.write_string(&sb, "Description=Diri headless daemon\n")
	strings.write_string(&sb, "After=network-online.target\n")
	strings.write_string(&sb, "StartLimitIntervalSec=60\n")
	strings.write_string(&sb, "StartLimitBurst=5\n\n")
	strings.write_string(&sb, "[Service]\n")
	strings.write_string(&sb, "Type=simple\n")
	for e in opts.env {
		if len(e.key) == 0 do continue
		strings.write_string(&sb, `Environment="`)
		headless_systemd_escape_env(&sb, e.key)
		strings.write_byte(&sb, '=')
		headless_systemd_escape_env(&sb, e.value)
		strings.write_string(&sb, "\"\n")
	}
	strings.write_string(&sb, "EnvironmentFile=-%h/.diri-odin/env\n")
	strings.write_string(&sb, "ExecStart=")
	argv := headless_service_argv(opts, context.temp_allocator)
	for a, i in argv {
		if i > 0 do strings.write_byte(&sb, ' ')
		headless_systemd_escape_arg(&sb, a)
	}
	strings.write_string(&sb, "\nRestart=on-failure\n")
	strings.write_string(&sb, "RestartSec=5\n")
	strings.write_string(&sb, "KillSignal=SIGTERM\n")
	strings.write_string(&sb, "TimeoutStopSec=15\n")
	strings.write_string(&sb, "UMask=0077\n\n")
	strings.write_string(&sb, "[Install]\n")
	strings.write_string(&sb, "WantedBy=default.target\n")
	return strings.to_string(sb)
}

headless_render_launchd_plist :: proc(opts: Headless_Service_Opts, allocator := context.allocator) -> string {
	sb := strings.builder_make(0, 1024, allocator)
	strings.write_string(&sb, `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
  <dict>
    <key>Label</key><string>`)
	headless_xml_escape(&sb, HEADLESS_LAUNCHD_LABEL)
	strings.write_string(&sb, "</string>\n    <key>ProgramArguments</key>\n    <array>\n")
	argv := headless_service_argv(opts, context.temp_allocator)
	for a in argv {
		strings.write_string(&sb, "      <string>")
		headless_xml_escape(&sb, a)
		strings.write_string(&sb, "</string>\n")
	}
	strings.write_string(&sb, "    </array>\n")
	if len(opts.env) > 0 {
		strings.write_string(&sb, "    <key>EnvironmentVariables</key>\n    <dict>\n")
		for e in opts.env {
			if len(e.key) == 0 do continue
			strings.write_string(&sb, "      <key>")
			headless_xml_escape(&sb, e.key)
			strings.write_string(&sb, "</key><string>")
			headless_xml_escape(&sb, e.value)
			strings.write_string(&sb, "</string>\n")
		}
		strings.write_string(&sb, "    </dict>\n")
	}
	strings.write_string(&sb, "    <key>RunAtLoad</key><true/>\n")
	strings.write_string(&sb, "    <key>KeepAlive</key>\n    <dict>\n      <key>SuccessfulExit</key><false/>\n    </dict>\n")
	strings.write_string(&sb, "    <key>ThrottleInterval</key><integer>30</integer>\n")
	strings.write_string(&sb, "    <key>AbandonProcessGroup</key><true/>\n")
	strings.write_string(&sb, "    <key>Umask</key><integer>63</integer>\n")
	if len(opts.log_path) > 0 {
		strings.write_string(&sb, "    <key>StandardOutPath</key><string>")
		headless_xml_escape(&sb, opts.log_path)
		strings.write_string(&sb, "</string>\n    <key>StandardErrorPath</key><string>")
		headless_xml_escape(&sb, opts.log_path)
		strings.write_string(&sb, "</string>\n")
	}
	strings.write_string(&sb, "  </dict>\n</plist>\n")
	return strings.to_string(sb)
}

@(private = "file")
headless_capture_safe_env :: proc(allocator := context.temp_allocator) -> []Headless_Env_Pair {
	out := make([dynamic]Headless_Env_Pair, 0, len(HEADLESS_CAPTURED_ENV), allocator)
	for k in HEADLESS_CAPTURED_ENV {
		if v, ok := os.lookup_env(k, allocator); ok && len(v) > 0 {
			append(&out, Headless_Env_Pair{key = k, value = v})
		}
	}
	return out[:]
}

// ── Daemon status query & formatting ─────────────────────────────────────────

Daemon_Status_Info :: struct {
	running:             bool,
	pid:                 int,
	started_at:          i64,
	uptime_secs:         i64,
	build:               string,
	exe:                 string,
	sock:                string,
	state:               string,
	bind:                string,
	headless:            bool,
	sessions:            int,
	running_agents:      int,
	terminals:           int,
	cmd_queue_pending:   int,
	cmd_queue_processed: int,
	service_installed:   bool,
	service_path:        string,
	agents:              [dynamic]Cli_Agent,
}

daemon_query_status :: proc(sock: string, allocator := context.temp_allocator) -> (info: Daemon_Status_Info) {
	info.sock = strings.clone(sock, allocator)
	svc_path := headless_current_service_path(allocator)
	info.service_path = svc_path
	info.service_installed = len(svc_path) > 0 && os.exists(svc_path)
	info.agents = make([dynamic]Cli_Agent, 0, 8, allocator)

	c, ok := cli_connect(sock)
	if !ok do return
	defer cli_close(&c)
	_ = cli_send(&c, `{"op":"daemon_status"}`)
	o, got, _ := cli_wait(&c, {"daemon_status"}, 5000)
	if !got do return

	info.running = true
	info.pid = json_obj_int(o, "pid", 0)
	info.started_at = json_obj_i64(o, "started_at", 0)
	info.uptime_secs = json_obj_i64(o, "uptime_secs", 0)
	info.build = strings.clone(json_obj_str(o, "build", ""), allocator)
	info.exe = strings.clone(json_obj_str(o, "exe", ""), allocator)
	if s := json_obj_str(o, "sock", ""); len(s) > 0 do info.sock = strings.clone(s, allocator)
	info.state = strings.clone(json_obj_str(o, "state", ""), allocator)
	info.bind = strings.clone(json_obj_str(o, "bind", ""), allocator)
	info.headless = json_obj_bool(o, "headless", false)
	info.sessions = json_obj_int(o, "sessions", 0)
	info.running_agents = json_obj_int(o, "running_agents", 0)
	info.terminals = json_obj_int(o, "terminals", 0)
	info.cmd_queue_pending = json_obj_int(o, "cmd_queue_pending", 0)
	info.cmd_queue_processed = json_obj_int(o, "cmd_queue_processed", 0)
	if av, is_a := o["agents"].(json.Array); is_a {
		for v in av {
			a := v.(json.Object) or_continue
			append(&info.agents, Cli_Agent{
				title      = strings.clone(json_obj_str(a, "title", ""), allocator),
				provider   = strings.clone(json_obj_str(a, "provider", ""), allocator),
				pid        = json_obj_int(a, "pid", 0),
				started_at = json_obj_i64(a, "started_at", 0),
			})
		}
		if info.running_agents == 0 do info.running_agents = len(info.agents)
	}
	return
}

daemon_status_format_json :: proc(info: ^Daemon_Status_Info, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 512, allocator)
	fmt.sbprintf(&sb, `{{"running":%v,"pid":%d,"uptime_secs":%d,"started_at":%d,"headless":%v,"build":`,
		info.running, info.pid, info.uptime_secs, info.started_at, info.headless)
	json_write_str(&sb, info.build)
	strings.write_string(&sb, `,"exe":`)
	json_write_str(&sb, info.exe)
	strings.write_string(&sb, `,"socket":`)
	json_write_str(&sb, info.sock)
	strings.write_string(&sb, `,"state":`)
	json_write_str(&sb, info.state)
	strings.write_string(&sb, `,"bind":`)
	json_write_str(&sb, info.bind)
	fmt.sbprintf(&sb, `,"sessions":%d,"running_agents":%d,"terminals":%d,"cmd_queue_pending":%d,"cmd_queue_processed":%d,"service_installed":%v,"service_path":`,
		info.sessions, info.running_agents, info.terminals, info.cmd_queue_pending, info.cmd_queue_processed, info.service_installed)
	json_write_str(&sb, info.service_path)
	strings.write_string(&sb, `,"agents":[`)
	for a, i in info.agents {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"title":`)
		json_write_str(&sb, a.title)
		strings.write_string(&sb, `,"provider":`)
		json_write_str(&sb, a.provider)
		fmt.sbprintf(&sb, `,"pid":%d,"started_at":%d}`, a.pid, a.started_at)
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

daemon_status_format_text :: proc(info: ^Daemon_Status_Info, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 384, allocator)
	if !info.running {
		strings.write_string(&sb, "Status: stopped\n")
		fmt.sbprintf(&sb, "Socket: %s\n", info.sock)
		if info.service_installed {
			fmt.sbprintf(&sb, "Service: installed (%s)\n", info.service_path)
		}
		return strings.to_string(sb)
	}
	fmt.sbprintf(&sb, "Status: running%s\n", info.headless ? " (headless)" : "")
	fmt.sbprintf(&sb, "PID: %d\n", info.pid)
	fmt.sbprintf(&sb, "Uptime: %s\n", cli_elapsed(info.uptime_secs))
	if len(info.build) > 0 do fmt.sbprintf(&sb, "Build: %s\n", info.build)
	fmt.sbprintf(&sb, "Socket: %s\n", info.sock)
	if len(info.bind) > 0 do fmt.sbprintf(&sb, "Bind: %s\n", info.bind)
	fmt.sbprintf(&sb, "Sessions: %d (%d running agent%s, %d terminal%s)\n",
		info.sessions,
		info.running_agents, info.running_agents == 1 ? "" : "s",
		info.terminals, info.terminals == 1 ? "" : "s")
	if info.cmd_queue_pending > 0 || info.cmd_queue_processed > 0 {
		fmt.sbprintf(&sb, "Command queue: %d pending, %d processed\n", info.cmd_queue_pending, info.cmd_queue_processed)
	}
	if info.service_installed {
		fmt.sbprintf(&sb, "Service: installed (%s)\n", info.service_path)
	}
	if len(info.agents) > 0 {
		now := diri_now_unix()
		strings.write_string(&sb, "Running agents:\n")
		for a in info.agents {
			pid := a.pid > 0 ? fmt.tprintf("%d", a.pid) : "-"
			el := a.started_at > 0 ? cli_elapsed(now - a.started_at) : "-"
			fmt.sbprintf(&sb, "  %s\t%s\t%s\t%s\n", pid, len(a.provider) > 0 ? a.provider : "-", el, a.title)
		}
	}
	return strings.to_string(sb)
}

// ── `diri headless` entry point ──────────────────────────────────────────────

@(private = "file")
headless_print_usage :: proc() {
	fmt.println("Usage: diri headless [options]")
	fmt.println("")
	fmt.println("Run the Diri daemon in the foreground without a GUI.")
	fmt.println("")
	fmt.println("Options:")
	fmt.println("  --bind <ip>     HTTP bind address (127.0.0.1, localhost, or Tailscale 100.64.0.0/10)")
	fmt.println("  --port <port>   HTTP bind port (0-65535, default 7380 when --bind is set)")
	fmt.println("  --sock <path>   Unix socket path")
	fmt.println("  --state <path>  State file path")
	fmt.println("  -h, --help      Show this help")
}

headless_cli_main :: proc(args: []string) -> int {
	opts, err := headless_parse_opts(args)
	if len(err) > 0 {
		fmt.eprintfln("error: %s", err)
		return 2
	}
	if opts.want_help {
		headless_print_usage()
		return 0
	}
	sock_tmp, state_tmp, _ := headless_resolve_paths(&opts)
	// Heap-owned: daemon_run calls free_all(context.temp_allocator) on every loop tick.
	sock := strings.clone(sock_tmp)
	state := strings.clone(state_tmp)
	defer {
		delete(sock)
		delete(state)
	}
	headless_ensure_private_parent(sock)
	headless_ensure_private_parent(state)

	g_daemon_headless = true
	if len(g_daemon_started_by) == 0 do g_daemon_started_by = "headless"
	if opts.has_bind {
		g_headless_bind_set = true
		g_headless_bind_ip = opts.bind_ip
	}
	if opts.has_port {
		g_headless_port_set = true
		g_headless_bind_port = opts.port
	}
	return daemon_run(sock, state)
}

// ── `diri daemon <subcommand>` entry point ───────────────────────────────────

@(private = "file")
daemon_sub_print_usage :: proc() {
	fmt.println("Usage: diri daemon <command> [options]")
	fmt.println("")
	fmt.println("Commands:")
	fmt.println("  start              Start the daemon in the background")
	fmt.println("  stop               Stop the running daemon")
	fmt.println("  restart            Restart the daemon")
	fmt.println("  status             Show daemon status")
	fmt.println("  install-service    Install a user-level systemd or launchd service")
	fmt.println("  uninstall-service  Remove the user-level service")
	fmt.println("")
	fmt.println("Options:")
	fmt.println("  --bind <ip>        HTTP bind address (127.0.0.1, localhost, or Tailscale IP)")
	fmt.println("  --port <port>      HTTP bind port (0-65535)")
	fmt.println("  --sock <path>      Unix socket path")
	fmt.println("  --state <path>     State file path")
	fmt.println("  --force            Stop even if agents or terminals are running")
	fmt.println("  --json             Output machine-readable JSON")
	fmt.println("  --dry-run          Print the generated service definition without installing")
	fmt.println("  --no-start         Write the service file without loading or starting it")
	fmt.println("  -h, --help         Show this help")
}

@(private = "file")
headless_json_err :: proc(msg: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ok":false,"error":`)
	json_write_str(&sb, msg)
	strings.write_byte(&sb, '}')
	fmt.println(strings.to_string(sb))
}

@(private = "file")
headless_daemon_start :: proc(opts: ^Headless_Cli_Opts) -> int {
	sock, state, log := headless_resolve_paths(opts)
	if existing := daemon_query_status(sock); existing.running {
		if opts.as_json {
			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, `{{"ok":true,"already_running":true,"status":%s}`, daemon_status_format_json(&existing))
			fmt.println(strings.to_string(sb))
		} else {
			fmt.printfln("Daemon is already running (PID %d).", existing.pid)
		}
		return 0
	}

	headless_ensure_private_parent(sock)
	headless_ensure_private_parent(state)
	headless_ensure_private_parent(log)

	// Pass headless mode and optional bind/port through the child environment.
	prev_headless, had_headless := os.lookup_env("DIRI_HEADLESS", context.temp_allocator)
	prev_bind, had_bind := os.lookup_env("DIRI_HEADLESS_BIND", context.temp_allocator)
	prev_port, had_port := os.lookup_env("DIRI_HEADLESS_PORT", context.temp_allocator)
	_ = os.set_env("DIRI_HEADLESS", "1")
	if opts.has_bind do _ = os.set_env("DIRI_HEADLESS_BIND", opts.bind)
	if opts.has_port do _ = os.set_env("DIRI_HEADLESS_PORT", fmt.tprintf("%d", opts.port))
	defer {
		if had_headless do _ = os.set_env("DIRI_HEADLESS", prev_headless)
		else do _ = os.unset_env("DIRI_HEADLESS")
		if had_bind do _ = os.set_env("DIRI_HEADLESS_BIND", prev_bind)
		else do _ = os.unset_env("DIRI_HEADLESS_BIND")
		if had_port do _ = os.set_env("DIRI_HEADLESS_PORT", prev_port)
		else do _ = os.unset_env("DIRI_HEADLESS_PORT")
	}

	csock := strings.clone_to_cstring(sock, context.temp_allocator)
	cstate := strings.clone_to_cstring(state, context.temp_allocator)
	clog := strings.clone_to_cstring(log, context.temp_allocator)
	if daemon_spawn(clog, csock, cstate, "daemon-cli") != 0 {
		if opts.as_json do headless_json_err("could not start daemon")
		else do fmt.eprintln("error: could not start daemon")
		return 1
	}

	// Wait up to 10 seconds for the socket to accept connections and answer daemon_status.
	for _ in 0 ..< 500 {
		if fd := diri_uds_connect(csock); fd >= 0 {
			diri_fd_close(fd)
			info := daemon_query_status(sock)
			if info.running {
				if opts.as_json {
					sb := strings.builder_make(context.temp_allocator)
					fmt.sbprintf(&sb, `{{"ok":true,"started":true,"status":%s}`, daemon_status_format_json(&info))
					fmt.println(strings.to_string(sb))
				} else {
					fmt.printfln("Daemon started (PID %d).", info.pid)
					if len(info.bind) > 0 do fmt.printfln("Listening on %s.", info.bind)
				}
				return 0
			}
		}
		diri_sleep_ms(20)
	}
	if opts.as_json do headless_json_err("daemon did not become ready within 10s")
	else do fmt.eprintln("error: daemon did not become ready within 10s")
	return 1
}

@(private = "file")
headless_daemon_stop :: proc(opts: ^Headless_Cli_Opts, quiet := false) -> int {
	sock, _, _ := headless_resolve_paths(opts)
	c, ok := cli_connect(sock)
	if !ok {
		if !quiet {
			if opts.as_json do fmt.println(`{"ok":true,"stopped":false,"running":false}`)
			else do fmt.println("Daemon is not running.")
		}
		return 0
	}
	defer cli_close(&c)

	_ = cli_send(&c, opts.force ? `{"op":"shutdown","force":true}` : `{"op":"shutdown"}`)
	if o, answered, _ := cli_wait(&c, {"shutdown"}, 5000); answered && !json_obj_bool(o, "ok", false) {
		running := json_obj_int(o, "running", 0)
		unsaved := json_obj_bool(o, "unsaved", false)
		msg := unsaved ? "daemon has unsaved changes; pass --force to stop anyway" : fmt.tprintf("not stopping: %d running agent or terminal session(s); pass --force to stop anyway", running)
		if !quiet {
			if opts.as_json {
				sb := strings.builder_make(context.temp_allocator)
				fmt.sbprintf(&sb, `{{"ok":false,"running":%d,"unsaved":%v,"error":`, running, unsaved)
				json_write_str(&sb, msg)
				strings.write_byte(&sb, '}')
				fmt.println(strings.to_string(sb))
			} else {
				fmt.eprintfln("%s", msg)
			}
		}
		return 1
	}

	// Wait for the daemon to close the connection and unlink its socket.
	_, _, closed := cli_wait(&c, {"__never__"}, 5000)
	if !closed {
		if !quiet {
			if opts.as_json do headless_json_err("daemon did not stop within 5s")
			else do fmt.eprintln("error: daemon did not stop within 5s")
		}
		return 1
	}
	csock := strings.clone_to_cstring(sock, context.temp_allocator)
	for _ in 0 ..< 100 {
		fd := diri_uds_connect(csock)
		if fd < 0 do break
		diri_fd_close(fd)
		diri_sleep_ms(20)
	}
	if !quiet {
		if opts.as_json do fmt.println(`{"ok":true,"stopped":true}`)
		else do fmt.println("Daemon stopped.")
	}
	return 0
}

@(private = "file")
headless_daemon_restart :: proc(opts: ^Headless_Cli_Opts) -> int {
	sock, _, _ := headless_resolve_paths(opts)
	if existing := daemon_query_status(sock); existing.running {
		if rc := headless_daemon_stop(opts, quiet = opts.as_json); rc != 0 {
			if opts.as_json do headless_json_err("could not stop running daemon; pass --force to stop active sessions")
			return rc
		}
	}
	return headless_daemon_start(opts)
}

@(private = "file")
headless_daemon_status :: proc(opts: ^Headless_Cli_Opts) -> int {
	sock, _, _ := headless_resolve_paths(opts)
	info := daemon_query_status(sock)
	if opts.as_json {
		fmt.println(daemon_status_format_json(&info))
	} else {
		fmt.print(daemon_status_format_text(&info))
	}
	return info.running ? 0 : 1
}

@(private = "file")
headless_daemon_install_service :: proc(opts: ^Headless_Cli_Opts) -> int {
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 {
		if opts.as_json do headless_json_err("HOME is not set")
		else do fmt.eprintln("error: HOME is not set")
		return 1
	}
	exe := daemon_self_exe(context.temp_allocator)
	if len(exe) == 0 {
		if opts.as_json do headless_json_err("could not resolve executable path")
		else do fmt.eprintln("error: could not resolve executable path")
		return 1
	}
	_, _, log_path := headless_resolve_paths(opts)
	svc_opts := Headless_Service_Opts{
		exe_path   = exe,
		bind       = opts.has_bind ? opts.bind : "",
		port       = opts.port,
		has_port   = opts.has_port,
		sock_path  = opts.sock,
		state_path = opts.state,
		log_path   = log_path,
		env        = headless_capture_safe_env(context.temp_allocator),
	}

	when ODIN_OS == .Darwin {
		path := headless_launchd_plist_path(home, context.temp_allocator)
		body := headless_render_launchd_plist(svc_opts, context.temp_allocator)
		if opts.dry_run {
			fmt.print(body)
			return 0
		}
		headless_mkdir_parents(path)
		headless_ensure_private_parent(log_path)
		if diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(body), i32(len(body))) != 0 {
			if opts.as_json do headless_json_err("could not write LaunchAgent plist")
			else do fmt.eprintfln("error: could not write %s", path)
			return 1
		}
		loaded := false
		if !opts.no_start {
			domain := fmt.tprintf("gui/%d", posix.getuid())
			target := fmt.tprintf("%s/%s", domain, HEADLESS_LAUNCHD_LABEL)
			_ = dl_run({LAUNCHCTL, "bootout", target})
			if dl_run({LAUNCHCTL, "bootstrap", domain, path}) != 0 {
				if opts.as_json do headless_json_err("launchctl bootstrap failed")
				else do fmt.eprintfln("error: launchctl bootstrap failed for %s", path)
				return 1
			}
			loaded = true
		}
		if opts.as_json {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"ok":true,"platform":"macos","service":`)
			json_write_str(&sb, HEADLESS_LAUNCHD_LABEL)
			strings.write_string(&sb, `,"path":`)
			json_write_str(&sb, path)
			fmt.sbprintf(&sb, `,"loaded":%v}`, loaded)
			fmt.println(strings.to_string(sb))
		} else {
			fmt.printfln("Installed %s (%s).", HEADLESS_LAUNCHD_LABEL, path)
			if len(log_path) > 0 do fmt.printfln("Logs: %s", log_path)
		}
		return 0
	} else when ODIN_OS == .Linux {
		xdg := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
		path := headless_systemd_unit_path(home, xdg, context.temp_allocator)
		body := headless_render_systemd_unit(svc_opts, context.temp_allocator)
		if opts.dry_run {
			fmt.print(body)
			return 0
		}
		headless_mkdir_parents(path)
		headless_ensure_private_parent(log_path)
		if diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(body), i32(len(body))) != 0 {
			if opts.as_json do headless_json_err("could not write systemd user unit")
			else do fmt.eprintfln("error: could not write %s", path)
			return 1
		}
		loaded := false
		if !opts.no_start {
			if dl_run({"systemctl", "--user", "daemon-reload"}) != 0 ||
			   dl_run({"systemctl", "--user", "enable", "--now", HEADLESS_SYSTEMD_UNIT}) != 0 {
				if opts.as_json do headless_json_err("systemctl --user enable --now failed")
				else do fmt.eprintfln("error: systemctl --user enable --now %s failed", HEADLESS_SYSTEMD_UNIT)
				return 1
			}
			loaded = true
		}
		if opts.as_json {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"ok":true,"platform":"linux","service":`)
			json_write_str(&sb, HEADLESS_SYSTEMD_UNIT)
			strings.write_string(&sb, `,"path":`)
			json_write_str(&sb, path)
			fmt.sbprintf(&sb, `,"loaded":%v}`, loaded)
			fmt.println(strings.to_string(sb))
		} else {
			fmt.printfln("Installed %s (%s).", HEADLESS_SYSTEMD_UNIT, path)
			fmt.printfln("Logs: journalctl --user -u %s", HEADLESS_SYSTEMD_UNIT)
			fmt.println("For start at boot without an active login session: loginctl enable-linger $USER")
		}
		return 0
	} else {
		_ = svc_opts
		if opts.as_json do headless_json_err("user service install is supported on macOS (launchd) and Linux (systemd)")
		else do fmt.eprintln("error: user service install is supported on macOS (launchd) and Linux (systemd)")
		return 1
	}
}

@(private = "file")
headless_daemon_uninstall_service :: proc(opts: ^Headless_Cli_Opts) -> int {
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 {
		if opts.as_json do headless_json_err("HOME is not set")
		else do fmt.eprintln("error: HOME is not set")
		return 1
	}

	when ODIN_OS == .Darwin {
		path := headless_launchd_plist_path(home, context.temp_allocator)
		if !opts.no_start {
			target := fmt.tprintf("gui/%d/%s", posix.getuid(), HEADLESS_LAUNCHD_LABEL)
			_ = dl_run({LAUNCHCTL, "bootout", target})
		}
		removed := false
		if os.exists(path) {
			if os.remove(path) != nil {
				if opts.as_json do headless_json_err("could not remove LaunchAgent plist")
				else do fmt.eprintfln("error: could not remove %s", path)
				return 1
			}
			removed = true
		}
		if opts.as_json {
			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, `{{"ok":true,"removed":%v,"path":`, removed)
			json_write_str(&sb, path)
			strings.write_byte(&sb, '}')
			fmt.println(strings.to_string(sb))
		} else if removed {
			fmt.printfln("Removed %s.", path)
		} else {
			fmt.println("Service is not installed.")
		}
		return 0
	} else when ODIN_OS == .Linux {
		xdg := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
		path := headless_systemd_unit_path(home, xdg, context.temp_allocator)
		if !opts.no_start {
			_ = dl_run({"systemctl", "--user", "disable", "--now", HEADLESS_SYSTEMD_UNIT})
		}
		removed := false
		if os.exists(path) {
			if os.remove(path) != nil {
				if opts.as_json do headless_json_err("could not remove systemd user unit")
				else do fmt.eprintfln("error: could not remove %s", path)
				return 1
			}
			removed = true
			if !opts.no_start do _ = dl_run({"systemctl", "--user", "daemon-reload"})
		}
		if opts.as_json {
			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, `{{"ok":true,"removed":%v,"path":`, removed)
			json_write_str(&sb, path)
			strings.write_byte(&sb, '}')
			fmt.println(strings.to_string(sb))
		} else if removed {
			fmt.printfln("Removed %s.", path)
		} else {
			fmt.println("Service is not installed.")
		}
		return 0
	} else {
		if opts.as_json do headless_json_err("user service uninstall is supported on macOS (launchd) and Linux (systemd)")
		else do fmt.eprintln("error: user service uninstall is supported on macOS (launchd) and Linux (systemd)")
		return 1
	}
}

daemon_subcommand_cli_main :: proc(args: []string) -> int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		daemon_sub_print_usage()
		return 0
	}
	sub := args[0]
	opts, err := headless_parse_opts(args[1:])
	if len(err) > 0 {
		if opts.as_json do headless_json_err(err)
		else do fmt.eprintfln("error: %s", err)
		return 2
	}
	if opts.want_help {
		daemon_sub_print_usage()
		return 0
	}
	switch sub {
	case "start":             return headless_daemon_start(&opts)
	case "stop":              return headless_daemon_stop(&opts)
	case "restart":           return headless_daemon_restart(&opts)
	case "status":            return headless_daemon_status(&opts)
	case "install-service":   return headless_daemon_install_service(&opts)
	case "uninstall-service": return headless_daemon_uninstall_service(&opts)
	case:
		msg := fmt.tprintf("unknown daemon subcommand %q (expected start, stop, restart, status, install-service, or uninstall-service)", sub)
		if opts.as_json do headless_json_err(msg)
		else do fmt.eprintfln("error: %s", msg)
		return 2
	}
}
