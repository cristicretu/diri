package diri

// Diri's tools for Gemini chats (the `agy` CLI).
//
// agy has no per-session MCP flag: `--settings` rejects "mcpServers", and the only way to add a
// server is `agy mcp add`, which writes the user config ~/.gemini/config/mcp_config.json. agy
// starts stdio servers with its own environment plus the entry's "env" (checked with a probe
// server under a scratch HOME, agy 1.5.26), so two fixed entries cover every session:
//   diri               <app exe> --mcp     reads DIRI_SOCKET / DIRI_SESSION_ID from agy's env
//   diri-computer-use  <cua bin> mcp       only when cua is installed
// Odin registers them once, and again only when a command path changes (the app moved). Other
// servers are never touched, and an entry the user disabled is left alone. Each turn costs one
// stat of the config file; the file is parsed only when it changed, and agy runs only when an
// entry is missing or stale.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

AGY_MCP_DIRI_NAME :: "diri"

Agy_Mcp_Server :: struct {
	name:    string,
	command: string,
	args:    []string,
	env:     []string, // "K=V"
}

// The config file as last seen in a state where every entry matched.
Agy_Mcp_Cache :: struct {
	fingerprint: string,
	mtime:       time.Time,
	size:        i64,
	present:     bool,
}

g_agy_mcp_cache: Agy_Mcp_Cache

// Tests never register against the real HOME: under `odin test` agy_turn_prepare registers only
// when a test sets this scratch HOME.
g_agy_mcp_test_home: string

agy_mcp_config_path :: proc(home: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/.gemini/config/mcp_config.json", strings.trim_right(home, "/"), allocator = allocator)
}

// The servers Odin wants registered. `cua_bin` "" leaves computer use out.
agy_mcp_desired :: proc(exe, cua_bin: string, allocator := context.temp_allocator) -> []Agy_Mcp_Server {
	out := make([dynamic]Agy_Mcp_Server, 0, 2, allocator)
	diri_args := make([]string, 1, allocator)
	diri_args[0] = "--mcp"
	append(&out, Agy_Mcp_Server{name = AGY_MCP_DIRI_NAME, command = exe, args = diri_args})
	if len(cua_bin) > 0 {
		cua_args := make([]string, 1, allocator)
		cua_args[0] = "mcp"
		cua_env := make([]string, 4, allocator)
		cua_env[0] = "CUA_DRIVER_EMBEDDED=1"
		cua_env[1] = "CUA_DRIVER_RS_TELEMETRY_ENABLED=0"
		cua_env[2] = fmt.aprintf("CUA_DRIVER_HOST_BUNDLE_ID=%s", CUA_HOST_BUNDLE_ID, allocator = allocator)
		cua_env[3] = fmt.aprintf("%s=%s", CUA_TINT_ENV, cua_tint_for_agent(.Agy), allocator = allocator)
		append(&out, Agy_Mcp_Server{name = CUA_MCP_SERVER_NAME, command = cua_bin, args = cua_args, env = cua_env})
	}
	return out[:]
}

agy_mcp_fingerprint :: proc(servers: []Agy_Mcp_Server, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for s in servers {
		fmt.sbprintf(&sb, "%s\x00%s", s.name, s.command)
		for a in s.args do fmt.sbprintf(&sb, "\x00%s", a)
		for e in s.env do fmt.sbprintf(&sb, "\x00%s", e)
		strings.write_byte(&sb, '\n')
	}
	return strings.to_string(sb)
}

// Whether `cfg` (mcp_config.json bytes) already has `s` as wanted. A disabled entry counts as
// matching: the user turned it off and Odin must not turn it back on.
agy_mcp_entry_matches :: proc(cfg: json.Object, s: Agy_Mcp_Server) -> bool {
	servers, ok := cfg["mcpServers"].(json.Object)
	if !ok do return false
	entry, eok := servers[s.name].(json.Object)
	if !eok do return false
	if dis, dok := entry["disabled"].(json.Boolean); dok && bool(dis) do return true
	if cmd, cok := entry["command"].(json.String); !cok || string(cmd) != s.command do return false
	args, _ := entry["args"].(json.Array)
	if len(args) != len(s.args) do return false
	for a, i in s.args {
		if v, vok := args[i].(json.String); !vok || string(v) != a do return false
	}
	env, _ := entry["env"].(json.Object)
	for kv in s.env {
		eq := strings.index_byte(kv, '=')
		if eq < 0 do continue
		if v, vok := env[kv[:eq]].(json.String); !vok || string(v) != kv[eq + 1:] do return false
	}
	return true
}

// `agy mcp add [--env K=V]... <name> -- <command> [args...]`
agy_mcp_add_argv :: proc(agy_bin: string, s: Agy_Mcp_Server, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 6 + 2 * len(s.env) + len(s.args), allocator)
	append(&out, agy_bin, "mcp", "add")
	for e in s.env do append(&out, "--env", e)
	append(&out, s.name, "--", s.command)
	for a in s.args do append(&out, a)
	return out[:]
}

// Makes sure agy's user config holds Odin's servers. `home` is the HOME agy should use; `env` the
// environment to run agy with (nil inherits). Returns how many servers were (re)registered.
// Runs agy only when an entry is missing or stale; otherwise one stat (plus one small JSON read
// when the file changed since the last check).
agy_mcp_ensure :: proc(agy_bin, home: string, servers: []Agy_Mcp_Server, env: []string = nil) -> (added: int, ok: bool) {
	if len(agy_bin) == 0 || len(home) == 0 || len(servers) == 0 do return 0, false
	path := agy_mcp_config_path(home)
	fp := agy_mcp_fingerprint(servers)

	fi, serr := os.stat(path, context.temp_allocator)
	present := serr == nil
	c := &g_agy_mcp_cache
	if c.fingerprint == fp && c.present == present && (!present || (c.mtime == fi.modification_time && c.size == fi.size)) {
		return 0, true
	}

	cfg: json.Object
	if present {
		if data, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil {
			if v, jerr := json.parse(data, allocator = context.temp_allocator); jerr == .None {
				cfg, _ = v.(json.Object)
			}
		}
	}
	ok = true
	for s in servers {
		if cfg != nil && agy_mcp_entry_matches(cfg, s) do continue
		st, _, stderr, err := os.process_exec(os.Process_Desc{command = agy_mcp_add_argv(agy_bin, s), env = env}, context.temp_allocator)
		if err != nil || !st.exited || st.exit_code != 0 {
			fmt.eprintf("[agy-mcp] could not register %s: %s\n", s.name, strings.trim_space(string(stderr)))
			ok = false
			continue
		}
		added += 1
	}
	if !ok do return // retry on the next turn

	delete(c.fingerprint)
	c^ = {fingerprint = strings.clone(fp)}
	if fi2, err2 := os.stat(path, context.temp_allocator); err2 == nil {
		c.present = true
		c.mtime = fi2.modification_time
		c.size = fi2.size
	}
	return added, true
}

// Called on a local Gemini turn just before spawn. Registers the servers, then runs agy through
// `/usr/bin/env` with the session's DIRI_* variables so the `diri` server agy starts inherits them.
// The values travel as separate argv entries, never through a shell.
agy_turn_prepare :: proc(argv: ^[dynamic]cstring, env_pairs: []Mcp_Env_Pair) {
	if argv == nil || len(argv) == 0 || argv[0] == nil do return
	agy_bin := string(argv[0])
	if !strings.contains_rune(agy_bin, '/') do agy_bin = workspace_find_bin(agy_bin)
	home := os.get_env("HOME", context.temp_allocator)
	env: []string
	if ODIN_TEST {
		home = g_agy_mcp_test_home
		env = []string{fmt.tprintf("HOME=%s", home), "PATH=/usr/bin:/bin"}
	}
	if len(agy_bin) > 0 && len(home) > 0 {
		cua_bin, _ := computer_use_discover_binary("", context.temp_allocator)
		exe := mcp_resolve_exe_path("", context.temp_allocator)
		_, _ = agy_mcp_ensure(agy_bin, home, agy_mcp_desired(exe, cua_bin), env)
	}
	pre := make([dynamic]cstring, 0, len(env_pairs) + 1, context.temp_allocator)
	append(&pre, cstring("/usr/bin/env"))
	for p in env_pairs {
		if p.key == "DIRI_MCP_CONFIG" do continue // agy ignores it
		append(&pre, strings.clone_to_cstring(fmt.tprintf("%s=%s", p.key, p.value), context.temp_allocator))
	}
	inject_at(argv, 0, ..pre[:])
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
agy_test_dir :: proc(tag: string) -> string {
	dir := fmt.tprintf("/private/tmp/diri-agy-mcp-%s-%d", tag, os.get_pid())
	_ = os.remove_all(dir)
	_ = os.make_directory_all(fmt.tprintf("%s/home/.gemini/config", dir))
	return dir
}

// A fake agy that appends each call's argv and HOME to $HOME/agy.log.
@(private = "file")
agy_test_fake :: proc(dir: string) -> string {
	p := fmt.tprintf("%s/agy", dir)
	script := "#!/bin/sh\necho \"HOME=$HOME $*\" >> \"$HOME/agy.log\"\n"
	_ = os.write_entire_file(p, transmute([]u8)script)
	_ = os.chmod(p, {.Read_User, .Write_User, .Execute_User})
	return p
}

@(private = "file")
agy_test_log_lines :: proc(home: string) -> []string {
	data, err := os.read_entire_file(fmt.tprintf("%s/agy.log", home), context.temp_allocator)
	if err != nil do return nil
	s := strings.trim_space(string(data))
	if len(s) == 0 do return nil
	return strings.split_lines(s, context.temp_allocator)
}

@(test)
test_agy_mcp_registers_once_and_on_move :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved := g_agy_mcp_cache
	g_agy_mcp_cache = {}
	defer {
		delete(g_agy_mcp_cache.fingerprint)
		g_agy_mcp_cache = saved
	}
	dir := agy_test_dir("reg")
	defer os.remove_all(dir)
	home := fmt.tprintf("%s/home", dir)
	agy := agy_test_fake(dir)
	env := []string{fmt.tprintf("HOME=%s", home), "PATH=/usr/bin:/bin"}
	cfg_path := agy_mcp_config_path(home)
	paper := `{"mcpServers":{"paper":{"serverUrl":"http://127.0.0.1:29979/mcp"}}}`
	_ = os.write_entire_file(cfg_path, transmute([]u8)paper)

	servers := agy_mcp_desired("/Apps/Diri Odin.app/Contents/MacOS/diri-odin", "/Apps/cua/diri-cua")
	n, ok := agy_mcp_ensure(agy, home, servers, env)
	testing.expect(t, ok)
	testing.expect_value(t, n, 2)
	lines := agy_test_log_lines(home)
	testing.expect_value(t, len(lines), 2)
	if len(lines) == 2 {
		testing.expect_value(t, lines[0], fmt.tprintf("HOME=%s mcp add diri -- /Apps/Diri Odin.app/Contents/MacOS/diri-odin --mcp", home))
		testing.expect_value(t, lines[1], fmt.tprintf("HOME=%s mcp add --env CUA_DRIVER_EMBEDDED=1 --env CUA_DRIVER_RS_TELEMETRY_ENABLED=0 --env CUA_DRIVER_HOST_BUNDLE_ID=%s --env DIRI_CUA_TINT=%s diri-computer-use -- /Apps/cua/diri-cua mcp", home, CUA_HOST_BUNDLE_ID, cua_tint_for_agent(.Agy)))
	}

	// Every later turn: cached, no agy run.
	n, ok = agy_mcp_ensure(agy, home, servers, env)
	testing.expect(t, ok && n == 0)
	testing.expect_value(t, len(agy_test_log_lines(home)), 2)

	// New daemon (empty cache), config as agy wrote it: parsed, still no agy run.
	written := strings.concatenate({`{"mcpServers":{"paper":{"serverUrl":"http://127.0.0.1:29979/mcp"},` +
		`"diri":{"command":"/Apps/Diri Odin.app/Contents/MacOS/diri-odin","args":["--mcp"],"disabled":false},` +
		`"diri-computer-use":{"command":"/Apps/cua/diri-cua","args":["mcp"],"env":{"CUA_DRIVER_EMBEDDED":"1","CUA_DRIVER_RS_TELEMETRY_ENABLED":"0","CUA_DRIVER_HOST_BUNDLE_ID":"com.dirijor.diri","DIRI_CUA_TINT":"`, cua_tint_for_agent(.Agy), `"}}}}`}, context.temp_allocator)
	_ = os.write_entire_file(cfg_path, transmute([]u8)written)
	delete(g_agy_mcp_cache.fingerprint)
	g_agy_mcp_cache = {}
	n, ok = agy_mcp_ensure(agy, home, servers, env)
	testing.expect(t, ok && n == 0)
	testing.expect_value(t, len(agy_test_log_lines(home)), 2)

	// The app moved: only `diri` is re-registered.
	moved := agy_mcp_desired("/Users/x/Applications/Diri Odin.app/Contents/MacOS/diri-odin", "/Apps/cua/diri-cua")
	n, ok = agy_mcp_ensure(agy, home, moved, env)
	testing.expect(t, ok && n == 1)
	lines = agy_test_log_lines(home)
	testing.expect_value(t, len(lines), 3)
	if len(lines) == 3 do testing.expect(t, strings.has_suffix(lines[2], "mcp add diri -- /Users/x/Applications/Diri Odin.app/Contents/MacOS/diri-odin --mcp"))

	// Odin never writes the config itself, so `paper` is untouched.
	data, _ := os.read_entire_file(cfg_path, context.temp_allocator)
	testing.expect_value(t, string(data), written)
}

@(test)
test_agy_mcp_respects_disabled_and_skips_cua :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cfg_s := `{"mcpServers":{"diri":{"command":"/old/diri-odin","args":["--mcp"],"disabled":true}}}`
	v, _ := json.parse(transmute([]u8)cfg_s, allocator = context.temp_allocator)
	cfg := v.(json.Object)
	servers := agy_mcp_desired("/new/diri-odin", "")
	testing.expect_value(t, len(servers), 1) // cua not installed: no computer-use entry
	testing.expect(t, agy_mcp_entry_matches(cfg, servers[0]), "a disabled entry is the user's choice")

	cfg_s2 := `{"mcpServers":{"diri":{"command":"/new/diri-odin","args":["--mcp","--sock","/x"]}}}`
	v2, _ := json.parse(transmute([]u8)cfg_s2, allocator = context.temp_allocator)
	testing.expect(t, !agy_mcp_entry_matches(v2.(json.Object), servers[0]), "different args are stale")
}

@(test)
test_agy_turn_prepare_env_prefix :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	argv := make([dynamic]cstring, 0, 8, context.temp_allocator)
	// A relative name that resolves nowhere: no registration attempt, only the env prefix.
	append(&argv, cstring("agy-not-installed-xyz"), cstring("-p"), cstring("hi"), nil)
	pairs := []Mcp_Env_Pair{{"DIRI_SOCKET", "/s.sock"}, {"DIRI_SESSION_ID", "t-1"}, {"DIRI_MCP_CONFIG", "/x.json"}}
	agy_turn_prepare(&argv, pairs)
	testing.expect_value(t, len(argv), 7)
	testing.expect_value(t, string(argv[0]), "/usr/bin/env")
	testing.expect_value(t, string(argv[1]), "DIRI_SOCKET=/s.sock")
	testing.expect_value(t, string(argv[2]), "DIRI_SESSION_ID=t-1")
	testing.expect_value(t, string(argv[3]), "agy-not-installed-xyz")
	testing.expect(t, argv[6] == nil)
}

// The prefixed argv really execs: the child (as agy would) sees the session's variables, which
// agy passes on to the stdio `diri` server it starts.
@(test)
test_agy_turn_prepare_child_sees_session_env :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	argv := make([dynamic]cstring, 0, 8, context.temp_allocator)
	append(&argv, cstring("/bin/sh"), cstring("-c"), cstring(`printf '%s|%s' "$DIRI_SOCKET" "$DIRI_SESSION_ID"`), nil)
	pairs := []Mcp_Env_Pair{{"DIRI_SOCKET", "/tmp/odin d.sock"}, {"DIRI_SESSION_ID", "t-agy"}}
	agy_turn_prepare(&argv, pairs) // /bin/sh has a '/': resolves, but no test HOME, so no registration
	pid, out_fd, err_fd: i32 = -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv(raw_data(argv), "", &pid, &out_fd, &err_fd), 0)
	buf: [256]u8
	got := make([dynamic]u8, 0, 64, context.temp_allocator)
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < 5000 {
		n := diri_fd_read_nonblock(out_fd, raw_data(buf[:]), i32(len(buf)))
		if n > 0 do append(&got, ..buf[:n])
		else if n < 0 do break
		else do time.sleep(2 * time.Millisecond)
	}
	ec: i32
	for diri_proc_wait_nonblock(pid, &ec) == 0 do time.sleep(2 * time.Millisecond)
	diri_fd_close(out_fd)
	diri_fd_close(err_fd)
	testing.expect_value(t, string(got[:]), "/tmp/odin d.sock|t-agy")
}
