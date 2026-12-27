package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "../sysport/posix"

// ═════════════════════════════════════════════════════════════════════════════
// `diri doctor` / `diri-odin --doctor` SELF-DIAGNOSTICS
//
// Single-pass, non-destructive health check for Diri Odin:
//   1. Daemon reachability, build version match, socket permissions, active jobs & terminals
//   2. Installed agent CLIs & versions (`claude`, `codex`, `agy`, `pi`, + installed ACP agents)
//      and auth presence checks (zero secret logging)
//   3. Configured MCP servers (local binary resolution / remote URL reachability)
//   4. Computer-use (CUA) binary availability
//   5. Orphaned / missing / broken git worktrees under ~/.diri-odin/worktrees
//   6. Disk usage of ~/.diri-odin/pasted-images and logs
//
// Supports `--json` for scripts and clean plain-text output by default.
// Exits 0 when healthy (no failed checks), 1 when any check fails.
// ═════════════════════════════════════════════════════════════════════════════

DOCTOR_PASTED_IMAGES_WARN_BYTES :: u64(500 * 1024 * 1024) // 500 MiB
DOCTOR_LOGS_WARN_BYTES          :: u64(200 * 1024 * 1024) // 200 MiB
DOCTOR_VERSION_TIMEOUT_MS       :: int(1500)
DOCTOR_TCP_TIMEOUT_MS           :: i32(1000)

Doctor_Status :: enum u8 {
	Ok,
	Warn,
	Fail,
}

Doctor_Detail :: struct {
	label:  string,
	status: Doctor_Status,
	value:  string,
}

Doctor_Check :: struct {
	id:      string,
	name:    string,
	status:  Doctor_Status,
	summary: string,
	fix:     string,
	details: [dynamic]Doctor_Detail,
}

Doctor_Report :: struct {
	ok:         bool,
	exit_code:  int,
	ok_count:   int,
	warn_count: int,
	fail_count: int,
	checks:     [dynamic]Doctor_Check,
}

Doctor_Env :: struct {
	home_dir:          string,
	data_dir:          string,
	sock_path:         string,
	state_path:        string,
	expected_build:    string,
	search_dirs:       []string, // nil = use cli_search_dirs(false)
	cua_override:      string,   // "" = discover; "-" = force missing; path = force path
	skip_network:      bool,
	skip_version_exec: bool,
	tcp_probe_fn:      proc(host: string, port: i32, timeout_ms: i32) -> bool,
	env_has_fn:        proc(key: string) -> bool,
}

doctor_status_str :: proc(s: Doctor_Status) -> string {
	switch s {
	case .Ok:   return "ok"
	case .Warn: return "warn"
	case .Fail: return "fail"
	}
	return "ok"
}

doctor_check_destroy :: proc(c: ^Doctor_Check) {
	delete(c.id)
	delete(c.name)
	delete(c.summary)
	delete(c.fix)
	for &d in c.details {
		delete(d.label)
		delete(d.value)
	}
	delete(c.details)
	c^ = {}
}

doctor_report_destroy :: proc(r: ^Doctor_Report) {
	for &c in r.checks do doctor_check_destroy(&c)
	delete(r.checks)
	r^ = {}
}

doctor_report_finalize :: proc(r: ^Doctor_Report) {
	r.ok_count = 0
	r.warn_count = 0
	r.fail_count = 0
	for &c in r.checks {
		switch c.status {
		case .Ok:   r.ok_count += 1
		case .Warn: r.warn_count += 1
		case .Fail: r.fail_count += 1
		}
	}
	r.ok = r.fail_count == 0
	r.exit_code = r.fail_count > 0 ? 1 : 0
}

@(private = "file")
doctor_add_detail :: proc(c: ^Doctor_Check, label: string, status: Doctor_Status, value: string) {
	append(&c.details, Doctor_Detail{
		label  = strings.clone(label),
		status = status,
		value  = strings.clone(value),
	})
}

@(private = "file")
doctor_default_tcp_probe :: proc(host: string, port: i32, timeout_ms: i32) -> bool {
	return diri_tcp_probe(strings.clone_to_cstring(host, context.temp_allocator), port, timeout_ms) != 0
}

@(private = "file")
doctor_default_env_has :: proc(key: string) -> bool {
	return len(strings.trim_space(os.get_env(key, context.temp_allocator))) > 0
}

doctor_default_env :: proc(sock_path, state_path: string, allocator := context.temp_allocator) -> Doctor_Env {
	data_dir := diri_data_dir(allocator)
	if len(sock_path) > 0 {
		if slash := strings.last_index_byte(sock_path, '/'); slash > 0 {
			// If a custom --sock was passed outside ~/.diri-odin, still default data_dir unless state matches.
			_ = slash
		}
	}
	home := os.get_env("HOME", allocator)
	when ODIN_OS == .Windows {
		if len(home) == 0 do home = os.get_env("USERPROFILE", allocator)
	}
	return Doctor_Env{
		home_dir       = home,
		data_dir       = data_dir,
		sock_path      = len(sock_path) > 0 ? strings.clone(sock_path, allocator) : diri_default_sock_path(allocator),
		state_path     = len(state_path) > 0 ? strings.clone(state_path, allocator) : diri_default_state_path(allocator),
		expected_build = daemon_build_id(allocator),
		tcp_probe_fn   = doctor_default_tcp_probe,
		env_has_fn     = doctor_default_env_has,
	}
}

// ── Helpers: permissions, URL parsing, bounded version exec, disk usage ──────

doctor_posix_mode :: proc(path: string) -> (mode: u32, ok: bool) {
	when ODIN_OS == .Windows {
		_ = path
		return 0o600, false
	} else {
		st: posix.stat_t
		if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK do return 0, false
		return u32(posix.mode_number(st.st_mode)) & 0o777, true
	}
}

// Extracts host and port from an http:// or https:// URL without touching query/auth tokens.
doctor_parse_url_host_port :: proc(raw_url: string) -> (host: string, port: i32, ok: bool) {
	u := strings.trim_space(raw_url)
	rest := ""
	def_port: i32 = 0
	if strings.has_prefix(u, "https://") {
		rest = u[len("https://"):]
		def_port = 443
	} else if strings.has_prefix(u, "http://") {
		rest = u[len("http://"):]
		def_port = 80
	} else {
		return "", 0, false
	}
	// Strip path/query/fragment.
	if slash := strings.index_any(rest, "/?#"); slash >= 0 do rest = rest[:slash]
	// Strip any userinfo (never returned or logged).
	if at := strings.last_index_byte(rest, '@'); at >= 0 do rest = rest[at + 1:]
	if len(rest) == 0 do return "", 0, false

	// IPv6 literal: [::1]:8080
	if rest[0] == '[' {
		rb := strings.index_byte(rest, ']')
		if rb <= 1 do return "", 0, false
		host = rest[1:rb]
		after := rest[rb + 1:]
		if len(after) == 0 do return host, def_port, true
		if after[0] != ':' do return "", 0, false
		p, pok := strconv.parse_int(after[1:])
		if !pok || p <= 0 || p > 65535 do return "", 0, false
		return host, i32(p), true
	}

	if colon := strings.last_index_byte(rest, ':'); colon >= 0 {
		host = rest[:colon]
		p, pok := strconv.parse_int(rest[colon + 1:])
		if len(host) == 0 || !pok || p <= 0 || p > 65535 do return "", 0, false
		return host, i32(p), true
	}
	return rest, def_port, len(rest) > 0
}

@(private = "file")
doctor_clean_version_line :: proc(raw: string, allocator := context.temp_allocator) -> string {
	rest := raw
	for line in strings.split_lines_iterator(&rest) {
		t := strings.trim_space(line)
		if len(t) == 0 do continue
		sb := strings.builder_make(0, min(len(t), 48), allocator)
		for b in transmute([]u8)t {
			if strings.builder_len(sb) >= 48 do break
			if b >= 0x20 && b < 0x7F do strings.write_byte(&sb, b)
		}
		res := strings.trim_space(strings.to_string(sb))
		if len(res) > 0 do return res
	}
	return ""
}

// Runs `<bin> --version` with a strict wall-clock timeout so a stalled CLI never blocks `diri doctor`.
@(private = "file")
doctor_probe_cli_version :: proc(bin_path: string, timeout_ms := DOCTOR_VERSION_TIMEOUT_MS, allocator := context.temp_allocator) -> string {
	if len(bin_path) == 0 do return ""
	when ODIN_OS == .Windows {
		st, out, err_b, err := proc_exec(os.Process_Desc{command = {bin_path, "--version"}}, context.temp_allocator)
		if err != nil || st.exit_code != 0 do return ""
		if v := doctor_clean_version_line(string(out), allocator); len(v) > 0 do return v
		return doctor_clean_version_line(string(err_b), allocator)
	} else {
		stdout_r, stdout_w, perr1 := os.pipe()
		if perr1 != nil do return ""
		defer os.close(stdout_r)
		stderr_r, stderr_w, perr2 := os.pipe()
		if perr2 != nil {
			os.close(stdout_w)
			return ""
		}
		defer os.close(stderr_r)

		proc_h, serr := proc_start(os.Process_Desc{
			command = {bin_path, "--version"},
			stdout  = stdout_w,
			stderr  = stderr_w,
		}, own_group = true)
		os.close(stdout_w)
		os.close(stderr_w)
		if serr != nil do return ""

		out_b := make([dynamic]u8, 0, 256, context.temp_allocator)
		err_b := make([dynamic]u8, 0, 256, context.temp_allocator)
		fds := [2]posix.pollfd{
			{fd = posix.FD(os.fd(stdout_r)), events = {.IN}},
			{fd = posix.FD(os.fd(stderr_r)), events = {.IN}},
		}
		open := 2
		start := time.tick_now()
		timed_out := false
		buf: [512]u8
		for open > 0 {
			elapsed := int(time.duration_milliseconds(time.tick_since(start)))
			rem := timeout_ms - elapsed
			if rem <= 0 {
				timed_out = true
				break
			}
			rc := posix.poll(raw_data(fds[:]), 2, i32(min(rem, 100)))
			if rc < 0 {
				if posix.errno() == .EINTR do continue
				break
			}
			if rc == 0 do continue
			for &pfd, i in fds {
				if pfd.fd < 0 || pfd.revents == {} do continue
				n := posix.read(pfd.fd, raw_data(buf[:]), len(buf))
				if n > 0 {
					dst := i == 0 ? &out_b : &err_b
					if len(dst) < 1024 {
						take := min(int(n), 1024 - len(dst))
						append(dst, ..buf[:take])
					}
				} else {
					pfd.fd = -1
					open -= 1
				}
			}
		}
		if timed_out {
			if proc_h.pid > 1 do diri_proc_kill_group(i32(proc_h.pid))
			_, _ = os.process_wait(proc_h)
			return ""
		}
		st, _ := os.process_wait(proc_h)
		if st.exit_code != 0 do return ""
		if v := doctor_clean_version_line(string(out_b[:]), allocator); len(v) > 0 do return v
		return doctor_clean_version_line(string(err_b[:]), allocator)
	}
}

@(private = "file")
doctor_file_nonempty :: proc(path: string) -> bool {
	fi, err := os.lstat(path, context.temp_allocator)
	return err == nil && fi.type == .Regular && fi.size > 2
}

// Recursive disk usage walker: bounded depth, never follows symlinks.
doctor_dir_usage :: proc(dir: string, max_depth := 8) -> (bytes: u64, files: int, exists: bool) {
	fi, serr := os.lstat(dir, context.temp_allocator)
	if serr != nil || fi.type != .Directory do return 0, 0, false
	exists = true
	if max_depth <= 0 do return 0, 0, true

	entries, rerr := os.read_all_directory_by_path(dir, context.temp_allocator)
	if rerr != nil do return 0, 0, true
	for e in entries {
		if len(e.name) == 0 || e.name == "." || e.name == ".." do continue
		full := fmt.tprintf("%s/%s", dir, e.name)
		efi, lerr := os.lstat(full, context.temp_allocator)
		if lerr != nil do continue
		#partial switch efi.type {
		case .Regular:
			if efi.size > 0 do bytes += u64(efi.size)
			files += 1
		case .Directory:
			sb, sf, _ := doctor_dir_usage(full, max_depth - 1)
			bytes += sb
			files += sf
		}
	}
	return bytes, files, true
}

@(private = "file")
doctor_find_in_dirs :: proc(bin: string, dirs: []string, home: string, extra_home_dirs: []string = nil, allocator := context.temp_allocator) -> string {
	if strings.index_any(bin, "/\\") >= 0 {
		p := path_expand_home(bin)
		return cli_is_exec_file(p) ? strings.clone(p, allocator) : ""
	}
	if len(home) > 0 {
		for rel in extra_home_dirs {
			if p := cli_bin_in_dir(fmt.tprintf("%s/%s", home, rel), bin, allocator); len(p) > 0 do return p
		}
	}
	for d in dirs {
		if p := cli_bin_in_dir(d, bin, allocator); len(p) > 0 do return p
	}
	return ""
}

// ── Individual diagnostic checks ─────────────────────────────────────────────

doctor_check_daemon :: proc(env: ^Doctor_Env) -> Doctor_Check {
	c := Doctor_Check{
		id   = strings.clone("daemon"),
		name = strings.clone("Daemon"),
	}

	// 1. Socket permissions check (POSIX).
	loose_perms := false
	sock_mode: u32 = 0
	if mode, ok := doctor_posix_mode(env.sock_path); ok {
		sock_mode = mode
		if (mode & 0o077) != 0 {
			loose_perms = true
			doctor_add_detail(&c, "socket", .Warn, fmt.tprintf("%s (mode %04o; expected 0600)", env.sock_path, mode))
		} else {
			doctor_add_detail(&c, "socket", .Ok, fmt.tprintf("%s (mode %04o)", env.sock_path, mode))
		}
	}

	// 2. Reachability & live status query.
	conn, connected := cli_connect(env.sock_path)
	if !connected {
		c.status = .Fail
		c.summary = strings.clone("not running")
		c.fix = strings.clone("Open Diri or run diri-odin --daemon-spawn")
		return c
	}
	defer cli_close(&conn)

	_ = cli_send(&conn, `{"op":"daemon_status"}`)
	o, got, _ := cli_wait(&conn, {"daemon_status"}, 1500)
	if !got {
		c.status = .Fail
		c.summary = strings.clone("socket connected, but daemon did not answer")
		c.fix = strings.clone("Restart the daemon with diri-odin --daemon-stop --force && diri-odin --daemon-spawn")
		return c
	}

	dpid := json_obj_int(o, "pid", 0)
	dbuild := json_obj_str(o, "build", "")
	agents_count := 0
	runaway_count := 0
	if av, is_a := o["agents"].(json.Array); is_a {
		agents_count = len(av)
		for v in av {
			ao := v.(json.Object) or_continue
			title := json_obj_str(ao, "title", "agent")
			apid := json_obj_int(ao, "pid", 0)
			rss := u64(max(i64(0), json_obj_i64(ao, "rss_bytes", 0)))
			cpu := json_obj_f32(ao, "cpu_pct", 0)
			rw := json_obj_bool(ao, "runaway", false)
			if rw do runaway_count += 1
			if rss > 0 {
				sbuf: [64]u8
				summary := proc_res_format_summary(rss, cpu, sbuf[:])
				doctor_add_detail(&c, fmt.tprintf("job:%d", apid), rw ? .Warn : .Ok, fmt.tprintf("%s (%s%s)", title, summary, rw ? ", runaway" : ""))
			} else {
				doctor_add_detail(&c, fmt.tprintf("job:%d", apid), .Ok, title)
			}
		}
	}

	// 3. Active terminals count (only if terminal service socket exists).
	terms_count := 0
	term_sock := fmt.tprintf("%s.term", env.sock_path)
	if os.exists(term_sock) {
		reply := dterm_request(term_sock, `{"op":"term_list"}`, context.temp_allocator)
		if tv, terr := json.parse(transmute([]u8)reply, allocator = context.temp_allocator); terr == .None {
			if to, is_o := tv.(json.Object); is_o {
				if arr, is_a := to["terms"].(json.Array); is_a {
					for e in arr {
						eo := e.(json.Object) or_continue
						if json_obj_bool(eo, "running", false) do terms_count += 1
					}
				}
			}
		}
	}

	build_mismatch := len(env.expected_build) > 0 && len(dbuild) > 0 && dbuild != env.expected_build
	if build_mismatch {
		doctor_add_detail(&c, "build", .Warn, fmt.tprintf("running %s, binary is %s", dbuild, env.expected_build))
	} else if len(dbuild) > 0 {
		doctor_add_detail(&c, "build", .Ok, dbuild)
	}

	c.summary = fmt.aprintf("running (pid %d, build %s, %d %s, %d %s)",
		dpid,
		len(dbuild) > 0 ? dbuild : "unknown",
		agents_count, agents_count == 1 ? "agent" : "agents",
		terms_count, terms_count == 1 ? "terminal" : "terminals",
	)

	if loose_perms || build_mismatch || runaway_count > 0 {
		c.status = .Warn
		fixes := make([dynamic]string, 0, 3, context.temp_allocator)
		if loose_perms do append(&fixes, fmt.tprintf("chmod 0600 %s", env.sock_path))
		if build_mismatch do append(&fixes, "run diri-odin --daemon-upgrade to switch builds")
		if runaway_count > 0 do append(&fixes, fmt.tprintf("%d running agent%s above resource threshold", runaway_count, runaway_count == 1 ? "" : "s"))
		c.fix = strings.clone(strings.join(fixes[:], "; ", context.temp_allocator))
		_ = sock_mode
	} else {
		c.status = .Ok
	}
	return c
}

doctor_check_agents :: proc(env: ^Doctor_Env) -> Doctor_Check {
	c := Doctor_Check{
		id   = strings.clone("agents"),
		name = strings.clone("Agent CLIs"),
	}
	dirs := env.search_dirs != nil ? env.search_dirs : cli_search_dirs(false, context.temp_allocator)
	env_has := env.env_has_fn != nil ? env.env_has_fn : doctor_default_env_has

	Core_Cli :: struct {
		name:       string,
		bin:        string,
		extra_dirs: []string,
		login_cmd:  string,
	}
	cores := [?]Core_Cli{
		{name = "claude", bin = "claude", extra_dirs = {".local/bin", ".claude/local"}, login_cmd = "claude login"},
		{name = "codex",  bin = "codex",  extra_dirs = {".local/bin", ".npm-global/bin"}, login_cmd = "codex login"},
		{name = "agy",    bin = "agy",    extra_dirs = {".local/bin", ".gemini/antigravity/bin"}, login_cmd = "agy login"},
		{name = "pi",     bin = "pi",     extra_dirs = {".local/bin", ".npm-global/bin"}, login_cmd = "pi"},
	}

	installed := 0
	authed := 0
	summary_parts := make([dynamic]string, 0, 8, context.temp_allocator)
	unauthed_fixes := make([dynamic]string, 0, 4, context.temp_allocator)

	for core in cores {
		bin := doctor_find_in_dirs(core.bin, dirs, env.home_dir, core.extra_dirs)
		if len(bin) == 0 {
			doctor_add_detail(&c, core.name, .Ok, "not installed")
			continue
		}
		installed += 1
		ver := env.skip_version_exec ? "" : doctor_probe_cli_version(bin)

		// Non-destructive auth presence check — never reads or prints tokens/secrets.
		auth_label := "not signed in"
		has_auth := false
		switch core.name {
		case "claude":
			_, signed := accounts_claude_email(fmt.tprintf("%s/.claude.json", env.home_dir))
			if signed || doctor_file_nonempty(fmt.tprintf("%s/.claude/.credentials.json", env.home_dir)) {
				has_auth = true
				auth_label = "signed in"
			} else if env_has("ANTHROPIC_API_KEY") {
				has_auth = true
				auth_label = "API key set"
			}
		case "codex":
			if doctor_file_nonempty(fmt.tprintf("%s/.codex/auth.json", env.home_dir)) {
				has_auth = true
				auth_label = "signed in"
			} else if env_has("OPENAI_API_KEY") {
				has_auth = true
				auth_label = "API key set"
			}
		case "agy":
			if doctor_file_nonempty(gemini_token_path(env.home_dir)) {
				has_auth = true
				auth_label = "signed in"
			} else if env_has("GEMINI_API_KEY") || env_has("GOOGLE_API_KEY") {
				has_auth = true
				auth_label = "API key set"
			}
		case "pi":
			if doctor_file_nonempty(fmt.tprintf("%s/.pi/agent/auth.json", env.home_dir)) {
				has_auth = true
				auth_label = "signed in"
			} else if env_has("ANTHROPIC_API_KEY") || env_has("OPENAI_API_KEY") || env_has("GEMINI_API_KEY") {
				has_auth = true
				auth_label = "API key set"
			}
		}

		if has_auth {
			authed += 1
		} else {
			append(&unauthed_fixes, core.login_cmd)
		}

		val := len(ver) > 0 ? fmt.tprintf("%s (%s)", ver, auth_label) : fmt.tprintf("installed (%s)", auth_label)
		doctor_add_detail(&c, core.name, has_auth ? .Ok : .Warn, val)
		append(&summary_parts, core.name)
	}

	// Also surface installed configured ACP agents (skip `pi` already checked above).
	for &m in acp_agents() {
		if m.id == "pi" do continue
		bin := ""
		for b in m.bins {
			bin = doctor_find_in_dirs(b, dirs, env.home_dir, m.dirs)
			if len(bin) > 0 do break
		}
		if len(bin) == 0 do continue
		installed += 1
		authed += 1 // ACP agents manage their own auth on start
		ver := env.skip_version_exec ? "" : doctor_probe_cli_version(bin)
		doctor_add_detail(&c, fmt.tprintf("acp:%s", m.id), .Ok, len(ver) > 0 ? fmt.tprintf("%s (ACP)", ver) : "installed (ACP)")
		append(&summary_parts, m.name)
	}

	if installed == 0 {
		c.status = .Fail
		c.summary = strings.clone("none installed")
		c.fix = strings.clone("Install an agent CLI such as claude, codex, agy, or pi")
	} else if authed == 0 {
		c.status = .Warn
		c.summary = fmt.aprintf("%d installed, none signed in (%s)", installed, strings.join(summary_parts[:], ", ", context.temp_allocator))
		c.fix = fmt.aprintf("Sign in to an agent (for example: %s)", strings.join(unauthed_fixes[:], ", ", context.temp_allocator))
	} else {
		c.status = .Ok
		c.summary = fmt.aprintf("%d installed (%s)", installed, strings.join(summary_parts[:], ", ", context.temp_allocator))
	}
	return c
}

doctor_check_mcp :: proc(env: ^Doctor_Env) -> Doctor_Check {
	c := Doctor_Check{
		id   = strings.clone("mcp"),
		name = strings.clone("MCP servers"),
	}
	cfg: Mcpx_Config
	loaded := mcpx_config_load(env.data_dir, &cfg, context.allocator, store_read)
	defer mcpx_config_destroy(&cfg)
	if !loaded || len(cfg.servers) == 0 {
		c.status = .Ok
		c.summary = strings.clone("none configured")
		return c
	}

	dirs := env.search_dirs != nil ? env.search_dirs : cli_search_dirs(false, context.temp_allocator)
	probe := env.tcp_probe_fn != nil ? env.tcp_probe_fn : doctor_default_tcp_probe
	enabled := 0
	bad_local := 0
	bad_url := 0
	unreachable := 0
	fail_fix := ""
	warn_fix := ""

	for &s in cfg.servers {
		if !s.enabled || s.plugin_off do continue
		enabled += 1
		if mcpx_is_local(&s) {
			found := doctor_find_in_dirs(s.command, dirs, env.home_dir)
			if len(found) > 0 {
				doctor_add_detail(&c, s.name, .Ok, fmt.tprintf("local (%s)", found))
			} else {
				bad_local += 1
				doctor_add_detail(&c, s.name, .Fail, fmt.tprintf("command not found: %s", s.command))
				if len(fail_fix) == 0 {
					fail_fix = fmt.tprintf("Install '%s' or disable MCP server '%s' in Settings", s.command, s.name)
				}
			}
		} else {
			host, port, parsed := doctor_parse_url_host_port(s.url)
			if !parsed {
				bad_url += 1
				doctor_add_detail(&c, s.name, .Fail, "invalid server URL")
				if len(fail_fix) == 0 {
					fail_fix = fmt.tprintf("Fix the URL for MCP server '%s' in Settings", s.name)
				}
			} else if env.skip_network {
				doctor_add_detail(&c, s.name, .Ok, fmt.tprintf("remote (%s:%d)", host, port))
			} else if probe(host, port, DOCTOR_TCP_TIMEOUT_MS) {
				doctor_add_detail(&c, s.name, .Ok, fmt.tprintf("reachable (%s:%d)", host, port))
			} else {
				unreachable += 1
				doctor_add_detail(&c, s.name, .Warn, fmt.tprintf("unreachable (%s:%d)", host, port))
				if len(warn_fix) == 0 {
					warn_fix = fmt.tprintf("Check network connectivity to %s:%d for MCP server '%s'", host, port, s.name)
				}
			}
		}
	}

	if enabled == 0 {
		c.status = .Ok
		c.summary = fmt.aprintf("%d configured, 0 enabled", len(cfg.servers))
	} else if bad_local > 0 || bad_url > 0 {
		c.status = .Fail
		c.summary = fmt.aprintf("%d enabled, %d broken", enabled, bad_local + bad_url)
		c.fix = strings.clone(fail_fix)
	} else if unreachable > 0 {
		c.status = .Warn
		c.summary = fmt.aprintf("%d enabled, %d unreachable", enabled, unreachable)
		c.fix = strings.clone(warn_fix)
	} else {
		c.status = .Ok
		c.summary = fmt.aprintf("%d enabled, all reachable", enabled)
	}
	return c
}

doctor_check_cua :: proc(env: ^Doctor_Env) -> Doctor_Check {
	c := Doctor_Check{
		id   = strings.clone("cua"),
		name = strings.clone("Computer use"),
	}
	bin := ""
	found := false
	if env.cua_override == "-" {
		found = false
	} else if len(env.cua_override) > 0 {
		bin = env.cua_override
		found = os.exists(bin)
	} else {
		bin, found = computer_use_discover_binary("", context.temp_allocator)
	}

	if !found || len(bin) == 0 {
		c.status = .Warn
		c.summary = strings.clone("not installed")
		c.fix = strings.clone("Run diri-odin/cua/build.sh or install the Diri app bundle")
		return c
	}
	if !cli_is_exec_file(bin) {
		c.status = .Fail
		c.summary = fmt.aprintf("binary not executable (%s)", bin)
		c.fix = fmt.aprintf("Run chmod +x %s", bin)
		return c
	}
	c.status = .Ok
	c.summary = fmt.aprintf("available (%s)", bin)
	return c
}

@(private = "file")
doctor_worktree_gitdir_ok :: proc(wt_path: string) -> bool {
	dot_git := fmt.tprintf("%s/.git", wt_path)
	fi, err := os.lstat(dot_git, context.temp_allocator)
	if err != nil do return false
	if fi.type == .Directory do return true
	if fi.type != .Regular || fi.size > 4096 do return false
	raw, rerr := os.read_entire_file_from_path(dot_git, context.temp_allocator)
	if rerr != nil do return false
	line := strings.trim_space(string(raw))
	if !strings.has_prefix(line, "gitdir:") do return false
	target := strings.trim_space(line[len("gitdir:"):])
	if len(target) == 0 do return false
	if !path_abs(target) {
		target = fmt.tprintf("%s/%s", wt_path, target)
	}
	return os.exists(target)
}

doctor_check_worktrees :: proc(env: ^Doctor_Env) -> Doctor_Check {
	c := Doctor_Check{
		id   = strings.clone("worktrees"),
		name = strings.clone("Worktrees"),
	}
	wt_root := fmt.tprintf("%s/worktrees", strings.trim_right(env.data_dir, "/"))
	wt_prefix := fmt.tprintf("%s/", wt_root)

	// Load referenced worktrees from state.json (read-only) when present.
	active_refs := make(map[string]bool, 32, context.temp_allocator)
	has_state := false
	missing_count := 0
	if len(env.state_path) > 0 && os.exists(env.state_path) {
		if root, _ := store_read(.State, env.state_path, context.temp_allocator); root != nil {
			has_state = true
			if arr, is_a := root["threads"].(json.Array); is_a {
				for item in arr {
					to := item.(json.Object) or_continue
					if json_obj_bool(to, "archived", false) do continue
					cwd := strings.trim_right(json_obj_str(to, "cwd", ""), "/")
					if !strings.has_prefix(cwd, wt_prefix) do continue
					active_refs[cwd] = true
					if !os.exists(cwd) {
						missing_count += 1
						doctor_add_detail(&c, "missing", .Warn, cwd)
					}
				}
			}
		}
	}

	total_dirs := 0
	orphaned_count := 0
	broken_count := 0
	if entries, rerr := os.read_all_directory_by_path(wt_root, context.temp_allocator); rerr == nil {
		for e in entries {
			if len(e.name) == 0 || e.name == "." || e.name == ".." do continue
			full := fmt.tprintf("%s/%s", wt_root, e.name)
			fi, lerr := os.lstat(full, context.temp_allocator)
			if lerr != nil || fi.type != .Directory do continue
			total_dirs += 1
			if !doctor_worktree_gitdir_ok(full) {
				broken_count += 1
				doctor_add_detail(&c, "broken", .Warn, full)
			} else if has_state && !(full in active_refs) {
				orphaned_count += 1
				doctor_add_detail(&c, "orphaned", .Warn, full)
			}
		}
	}

	if total_dirs == 0 && missing_count == 0 {
		c.status = .Ok
		c.summary = strings.clone("none")
		return c
	}

	active_dirs := max(0, total_dirs - orphaned_count - broken_count)
	c.summary = fmt.aprintf("%d active, %d orphaned, %d broken, %d missing", active_dirs, orphaned_count, broken_count, missing_count)
	if broken_count > 0 || missing_count > 0 || orphaned_count > 0 {
		c.status = .Warn
		c.fix = fmt.aprintf("Review worktrees in Settings > Worktrees or prune unused folders under %s", wt_root)
	} else {
		c.status = .Ok
	}
	return c
}

doctor_check_storage :: proc(env: ^Doctor_Env) -> Doctor_Check {
	c := Doctor_Check{
		id   = strings.clone("storage"),
		name = strings.clone("Storage"),
	}
	data_root := strings.trim_right(env.data_dir, "/")

	// 1. pasted-images/
	img_dir := fmt.tprintf("%s/pasted-images", data_root)
	img_bytes, img_files, _ := doctor_dir_usage(img_dir)

	// 2. Logs: *.log directly under data_dir + data_dir/logs/
	log_bytes: u64 = 0
	log_files := 0
	if entries, rerr := os.read_all_directory_by_path(data_root, context.temp_allocator); rerr == nil {
		for e in entries {
			if !strings.has_suffix(e.name, ".log") do continue
			full := fmt.tprintf("%s/%s", data_root, e.name)
			if fi, lerr := os.lstat(full, context.temp_allocator); lerr == nil && fi.type == .Regular {
				if fi.size > 0 do log_bytes += u64(fi.size)
				log_files += 1
			}
		}
	}
	sub_log_b, sub_log_f, _ := doctor_dir_usage(fmt.tprintf("%s/logs", data_root))
	log_bytes += sub_log_b
	log_files += sub_log_f

	// 3. state.json
	state_bytes: u64 = 0
	if fi, serr := os.lstat(env.state_path, context.temp_allocator); serr == nil && fi.type == .Regular && fi.size > 0 {
		state_bytes = u64(fi.size)
	}

	ibuf, lbuf, sbuf: [32]u8
	istr := proc_res_format_bytes(img_bytes, ibuf[:])
	lstr := proc_res_format_bytes(log_bytes, lbuf[:])
	sstr := proc_res_format_bytes(state_bytes, sbuf[:])

	img_warn := img_bytes >= DOCTOR_PASTED_IMAGES_WARN_BYTES
	log_warn := log_bytes >= DOCTOR_LOGS_WARN_BYTES
	doctor_add_detail(&c, "pasted-images", img_warn ? .Warn : .Ok, fmt.tprintf("%s (%d %s)", istr, img_files, img_files == 1 ? "file" : "files"))
	doctor_add_detail(&c, "logs", log_warn ? .Warn : .Ok, fmt.tprintf("%s (%d %s)", lstr, log_files, log_files == 1 ? "file" : "files"))
	if state_bytes > 0 {
		doctor_add_detail(&c, "state.json", .Ok, sstr)
	}

	c.summary = fmt.aprintf("pasted-images %s (%d files), logs %s", istr, img_files, lstr)
	if img_warn || log_warn {
		c.status = .Warn
		c.fix = fmt.aprintf("Prune old files in %s or truncate large *.log files under %s", img_dir, data_root)
	} else {
		c.status = .Ok
	}
	return c
}

// ── Run all checks & format output ───────────────────────────────────────────

doctor_run :: proc(env: ^Doctor_Env) -> Doctor_Report {
	r := Doctor_Report{
		checks = make([dynamic]Doctor_Check, 0, 6),
	}
	append(&r.checks, doctor_check_daemon(env))
	append(&r.checks, doctor_check_agents(env))
	append(&r.checks, doctor_check_mcp(env))
	append(&r.checks, doctor_check_cua(env))
	append(&r.checks, doctor_check_worktrees(env))
	append(&r.checks, doctor_check_storage(env))
	doctor_report_finalize(&r)
	return r
}

doctor_format_text :: proc(r: ^Doctor_Report, allocator := context.allocator) -> string {
	sb := strings.builder_make(0, 1024, allocator)
	strings.write_string(&sb, "Diri Doctor\n\n")
	for &c in r.checks {
		tag := "[ok]  "
		switch c.status {
		case .Ok:   tag = "[ok]  "
		case .Warn: tag = "[warn]"
		case .Fail: tag = "[fail]"
		}
		fmt.sbprintf(&sb, "%s %-14s %s\n", tag, c.name, c.summary)
		shown := 0
		hidden := 0
		MAX_TEXT_DETAILS :: 8
		for &d in c.details {
			if c.id == "agents" || d.status != .Ok || c.id == "storage" {
				if shown < MAX_TEXT_DETAILS {
					fmt.sbprintf(&sb, "         %-14s %s\n", d.label, d.value)
					shown += 1
				} else {
					hidden += 1
				}
			}
		}
		if hidden > 0 {
			fmt.sbprintf(&sb, "         ... and %d more (use --json for full list)\n", hidden)
		}
		if len(c.fix) > 0 {
			fmt.sbprintf(&sb, "         Fix: %s\n", c.fix)
		}
	}
	strings.write_byte(&sb, '\n')
	if r.fail_count == 0 && r.warn_count == 0 {
		fmt.sbprintf(&sb, "All %d checks passed.\n", len(r.checks))
	} else if r.fail_count == 0 {
		fmt.sbprintf(&sb, "%d passed, %d warning%s.\n", r.ok_count, r.warn_count, r.warn_count == 1 ? "" : "s")
	} else {
		fmt.sbprintf(&sb, "%d passed, %d warning%s, %d failed.\n", r.ok_count, r.warn_count, r.warn_count == 1 ? "" : "s", r.fail_count)
	}
	return strings.to_string(sb)
}

doctor_format_json :: proc(r: ^Doctor_Report, allocator := context.allocator) -> string {
	sb := strings.builder_make(0, 2048, allocator)
	fmt.sbprintf(&sb, `{{"ok":%v,"exit_code":%d,"summary":{{"ok":%d,"warn":%d,"fail":%d}},"checks":[`,
		r.ok, r.exit_code, r.ok_count, r.warn_count, r.fail_count)
	for &c, ci in r.checks {
		if ci > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, c.id)
		strings.write_string(&sb, `,"name":`)
		json_write_str(&sb, c.name)
		strings.write_string(&sb, `,"status":`)
		json_write_str(&sb, doctor_status_str(c.status))
		strings.write_string(&sb, `,"summary":`)
		json_write_str(&sb, c.summary)
		if len(c.fix) > 0 {
			strings.write_string(&sb, `,"fix":`)
			json_write_str(&sb, c.fix)
		}
		if len(c.details) > 0 {
			strings.write_string(&sb, `,"details":[`)
			for &d, di in c.details {
				if di > 0 do strings.write_byte(&sb, ',')
				strings.write_string(&sb, `{"label":`)
				json_write_str(&sb, d.label)
				strings.write_string(&sb, `,"status":`)
				json_write_str(&sb, doctor_status_str(d.status))
				strings.write_string(&sb, `,"value":`)
				json_write_str(&sb, d.value)
				strings.write_byte(&sb, '}')
			}
			strings.write_byte(&sb, ']')
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb)
}

doctor_cli_main :: proc(args: []string) -> int {
	as_json := false
	custom_sock := ""
	custom_state := ""
	skip_net := false

	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch a {
		case "--json":
			as_json = true
		case "--offline", "--no-network":
			skip_net = true
		case "--sock":
			if i + 1 >= len(args) {
				fmt.eprintln("Missing value for --sock")
				return 2
			}
			i += 1
			custom_sock = args[i]
		case "--state":
			if i + 1 >= len(args) {
				fmt.eprintln("Missing value for --state")
				return 2
			}
			i += 1
			custom_state = args[i]
		case "-h", "--help":
			fmt.println("Usage: diri-odin --doctor [--json] [--offline] [--sock <path>] [--state <path>]")
			fmt.println("       diri doctor [--json] [--offline] [--sock <path>] [--state <path>]")
			return 0
		case "--doctor", "doctor":
			// ignore repeated subcommand/flag
		case:
			fmt.eprintfln("Unknown option for doctor: %s", a)
			return 2
		}
	}

	env := doctor_default_env(custom_sock, custom_state, context.temp_allocator)
	env.skip_network = skip_net
	rep := doctor_run(&env)
	defer doctor_report_destroy(&rep)

	out := as_json ? doctor_format_json(&rep, context.temp_allocator) : doctor_format_text(&rep, context.temp_allocator)
	fmt.print(out)
	return rep.exit_code
}
