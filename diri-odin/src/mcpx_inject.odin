package diri

// What an agent gets at launch so it sees Diri's shared MCP servers (docs/mcp-proxy.md), in its
// own format, next to the Diri tools (mcp_inject_env_and_args, mcp_diri.odin). Nothing is written
// to the agent's own settings; ~/.codex/config.toml is only read, for "only Diri's servers".
//
//   Claude Code  entries in the --mcp-config file (0600): type http, URL, bearer header;
//                --strict-mcp-config when only Diri's servers are wanted
//   Codex        -c mcp_servers.<slug>.url=… and bearer_token_env_var (the token stays out of
//                argv, which other users can read); enabled=false for its own servers when asked
//   OpenCode     remote entries in OPENCODE_CONFIG_CONTENT (an environment variable)
//   ACP agents   stdio entries in session/new|load mcpServers (Gemini/agy chats, acp_driver.odin)
//   others       stdio entries running `diri-odin --mcp-proxy <slug>` in the file they read
//
// The token names the agent's session (mcpx_session_token). An agent whose daemon serves no
// gateway, or has no server on, gets nothing extra.

import "core:fmt"
import "core:os"
import "core:strings"

MCPX_TOKEN_ENV :: "DIRI_MCP_TOKEN"

Mcpx_Plan_Server :: struct {
	slug: string,
	name: string,
}

Mcpx_Plan :: struct {
	port:      int,
	token:     string,
	servers:   []Mcpx_Plan_Server, // the ones agents see (compact: one, "diri-tools")
	compact:   bool,
	only_diri: bool,
}

// Tests skip the "is it listening" check.
g_mcpx_inject_no_probe: bool

// What to add for `session_id` (temp), ok=false when there is nothing to add.
mcpx_inject_plan :: proc(session_id: string, dir := "") -> (plan: Mcpx_Plan, ok: bool) {
	d := len(dir) > 0 ? dir : diri_data_dir(context.temp_allocator)
	cfg: Mcpx_Config
	if !mcpx_config_load(d, &cfg, context.temp_allocator) do return {}, false
	on := make([dynamic]Mcpx_Plan_Server, 0, len(cfg.servers), context.temp_allocator)
	for &s in cfg.servers do if s.enabled do append(&on, Mcpx_Plan_Server{s.slug, s.name})
	if len(on) == 0 do return {}, false
	port := mcpx_gateway_port(d)
	if port == 0 do return {}, false
	if !g_mcpx_inject_no_probe {
		fd := diri_phone_connect_local(i32(port))
		if fd < 0 do return {}, false
		diri_fd_close(fd)
	}
	key: [32]u8
	if !mcpx_key_load(d, &key, false) do return {}, false
	plan = Mcpx_Plan{port = port, token = mcpx_session_token(&key, session_id), compact = cfg.compact, only_diri = cfg.only_diri}
	if cfg.compact {
		one := make([]Mcpx_Plan_Server, 1, context.temp_allocator)
		one[0] = {slug = "diri-tools", name = "Diri"}
		plan.servers = one
	} else {
		plan.servers = on[:]
	}
	return plan, true
}

mcpx_plan_url :: proc(p: ^Mcpx_Plan, slug: string) -> string {
	if p.compact do return fmt.tprintf("http://127.0.0.1:%d/mcp", p.port)
	return fmt.tprintf("http://127.0.0.1:%d/mcp/%s", p.port, slug)
}

// `,"slug":{…}` entries for an `mcpServers` object (Claude's format). `stdio_exe` != "": each
// entry runs the stdio bridge instead (agents that may not speak HTTP).
mcpx_claude_entries :: proc(p: ^Mcpx_Plan, stdio_exe := "", allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for s in p.servers {
		strings.write_byte(&sb, ',')
		json_write_str(&sb, s.slug)
		if len(stdio_exe) > 0 {
			strings.write_string(&sb, `:{"type":"stdio","command":`)
			json_write_str(&sb, stdio_exe)
			strings.write_string(&sb, `,"args":["--mcp-proxy",`)
			json_write_str(&sb, p.compact ? "" : s.slug)
			strings.write_string(&sb, `],"env":{"` + MCPX_TOKEN_ENV + `":`)
			json_write_str(&sb, p.token)
			strings.write_string(&sb, "}}")
		} else {
			strings.write_string(&sb, `:{"type":"http","url":`)
			json_write_str(&sb, mcpx_plan_url(p, s.slug))
			strings.write_string(&sb, `,"headers":{"Authorization":`)
			json_write_str(&sb, strings.concatenate({"Bearer ", p.token}, context.temp_allocator))
			strings.write_string(&sb, "}}")
		}
	}
	return strings.to_string(sb)
}

// `,{…}` entries for an ACP session/new|load `mcpServers` array (Gemini/agy and other ACP agents):
// stdio bridges, since ACP only promises stdio, with the token in their environment.
mcpx_acp_entries :: proc(p: ^Mcpx_Plan, exe: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for s in p.servers {
		strings.write_string(&sb, `,{"name":`)
		json_write_str(&sb, s.slug)
		strings.write_string(&sb, `,"command":`)
		json_write_str(&sb, exe)
		strings.write_string(&sb, `,"args":["--mcp-proxy",`)
		json_write_str(&sb, p.compact ? "" : s.slug)
		strings.write_string(&sb, `],"env":[{"name":"` + MCPX_TOKEN_ENV + `","value":`)
		json_write_str(&sb, p.token)
		strings.write_string(&sb, "}]}")
	}
	return strings.to_string(sb)
}

// OpenCode's `mcp` entries.
mcpx_opencode_entries :: proc(p: ^Mcpx_Plan, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for s in p.servers {
		strings.write_byte(&sb, ',')
		json_write_str(&sb, s.slug)
		strings.write_string(&sb, `:{"type":"remote","enabled":true,"url":`)
		json_write_str(&sb, mcpx_plan_url(p, s.slug))
		strings.write_string(&sb, `,"headers":{"Authorization":`)
		json_write_str(&sb, strings.concatenate({"Bearer ", p.token}, context.temp_allocator))
		strings.write_string(&sb, "}}")
	}
	return strings.to_string(sb)
}

// Puts `entries` (",…" pairs) into the server map of a config the builders in mcp_diri.odin make:
// `{"mcpServers":{…}}` / `{"mcp":{…}}`, so the map is closed by the last two braces.
mcpx_splice :: proc(cfg_json, entries: string, allocator := context.temp_allocator) -> string {
	if len(entries) == 0 || !strings.has_suffix(cfg_json, "}}") do return strings.clone(cfg_json, allocator)
	return strings.concatenate({cfg_json[:len(cfg_json) - 2], entries, "}}"}, allocator)
}

// Codex: `-c` overrides. The token goes in the environment (MCPX_TOKEN_ENV), not argv.
// A `-c` table merges into Codex's own table of the same name, and Codex refuses to start when
// that leaves a url next to a stdio server's command ("url is not supported for stdio"). Servers
// Diri imported from config.toml keep their name, so such a server goes in under "diri-<slug>"
// and Codex's own copy is turned off for this run: Diri's connection replaces it, as it does for
// a url server of the same name.
mcpx_codex_args :: proc(p: ^Mcpx_Plan, out: ^[dynamic]string, allocator := context.allocator) {
	home := os.get_env("CODEX_HOME", context.temp_allocator)
	if len(home) == 0 do home = fmt.tprintf("%s/.codex", os.get_env("HOME", context.temp_allocator))
	own: [dynamic]Mcpx_Import
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/config.toml", home), context.temp_allocator); err == nil {
		own = mcpx_codex_servers(string(data))
	}
	defer mcpx_imports_destroy(&own)
	own_conflicts :: proc(own: []Mcpx_Import, name: string) -> bool {
		for m in own do if m.name == name && (len(m.command) > 0 || len(m.headers) > 0 || len(m.env) > 0) do return true
		return false
	}
	off := make([dynamic]string, context.temp_allocator)
	for s in p.servers {
		key := s.slug
		if own_conflicts(own[:], s.slug) {
			key = fmt.tprintf("diri-%s", s.slug)
			append(&off, s.slug)
		}
		append(out, strings.clone("-c", allocator))
		append(out, fmt.aprintf("mcp_servers.%s.url=%s", key, mcp_toml_quote(mcpx_plan_url(p, s.slug)), allocator = allocator))
		append(out, strings.clone("-c", allocator))
		append(out, fmt.aprintf("mcp_servers.%s.bearer_token_env_var=\"%s\"", key, MCPX_TOKEN_ENV, allocator = allocator))
	}
	if p.only_diri {
		// Its own servers, turned off for this run only.
		for m in own {
			if m.name == MCP_SERVER_NAME || !mcpx_toml_bare_key(m.name) do continue
			ours := false
			for s in p.servers do if s.slug == m.name do ours = true
			if ours do continue
			append(&off, m.name)
		}
	}
	for name in off {
		append(out, strings.clone("-c", allocator))
		append(out, fmt.aprintf("mcp_servers.%s.enabled=false", name, allocator = allocator))
	}
}

// A name Codex's -c accepts unquoted in a dotted key.
mcpx_toml_bare_key :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		case:
			return false
		}
	}
	return true
}

// The token for an agent the daemon spawns itself (its environment is the daemon's): through
// /usr/bin/env, as accounts_apply_argv does, so it never sits in argv as a flag value.
mcpx_argv_env :: proc(argv: ^[dynamic]cstring, env: []Mcp_Env_Pair) {
	for e in env do if e.key == MCPX_TOKEN_ENV {
		kv := strings.clone_to_cstring(fmt.tprintf("%s=%s", e.key, e.value), context.temp_allocator)
		if len(argv) > 0 && string(argv[0]) == "/usr/bin/env" do inject_at(argv, 1, kv)
		else do inject_at(argv, 0, cstring("/usr/bin/env"), kv)
		return
	}
}

// ── `diri-odin --mcp-proxy <slug>`: the stdio bridge ─────────────────────────
// For agents that start MCP servers as commands only: each line from the agent is POSTed to the
// gateway and each answer written back as a line. "" for the slug is the compact pair.

mcpx_bridge_main :: proc(slug: string) -> int {
	diri_posix_ignore_sigpipe()
	token := os.get_env(MCPX_TOKEN_ENV, context.temp_allocator)
	tok := strings.clone(token)
	defer delete(tok)
	url := ""
	buf := make([dynamic]u8, 0, 64 * 1024)
	defer delete(buf)
	chunk: [65536]u8
	for {
		n, err := os.read(os.stdin, chunk[:])
		if err != nil || n <= 0 do break
		append(&buf, ..chunk[:n])
		for {
			nl := -1
			for b, i in buf do if b == '\n' {nl = i; break}
			if nl < 0 do break
			line := strings.trim_space(string(buf[:nl]))
			if len(line) > 0 {
				if len(url) == 0 {
					port := mcpx_gateway_port(diri_data_dir(context.temp_allocator))
					if port > 0 do url = len(slug) > 0 ? fmt.aprintf("http://127.0.0.1:%d/mcp/%s", port, slug) : fmt.aprintf("http://127.0.0.1:%d/mcp", port)
				}
				reply := ""
				if len(url) > 0 {
					auth := strings.concatenate({"Authorization: Bearer ", tok}, context.temp_allocator)
					r := mcpx_http("POST", url, {"Content-Type: application/json", "Accept: application/json, text/event-stream", auth}, line, 3600)
					if r.status < 0 {
						// Gateway may have restarted on a new port: re-read port and retry once.
						mcpx_http_resp_destroy(&r)
						delete(url)
						url = ""
						if port := mcpx_gateway_port(diri_data_dir(context.temp_allocator)); port > 0 {
							url = len(slug) > 0 ? fmt.aprintf("http://127.0.0.1:%d/mcp/%s", port, slug) : fmt.aprintf("http://127.0.0.1:%d/mcp", port)
							r = mcpx_http("POST", url, {"Content-Type: application/json", "Accept: application/json, text/event-stream", auth}, line, 3600)
						}
					}
					trimmed := strings.trim_space(r.body)
					if r.status == 200 || (len(trimmed) > 0 && trimmed[0] == '{') do reply = strings.clone(trimmed, context.temp_allocator)
					mcpx_http_resp_destroy(&r)
				}
				if len(reply) == 0 && strings.contains(line, `"id"`) {
					// The gateway is gone: answer with an error so the agent doesn't wait forever.
					v_id := bridge_id(line)
					if len(v_id) > 0 do reply = fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":-32000,"message":"Diri isn't running."}}}}`, v_id)
				}
				if len(reply) > 0 {
					_, _ = os.write(os.stdout, transmute([]u8)reply)
					_, _ = os.write(os.stdout, {'\n'})
				}
			}
			remove_range(&buf, 0, nl + 1)
			free_all(context.temp_allocator)
		}
	}
	delete(url)
	return 0
}

@(private = "file")
bridge_id :: proc(line: string) -> string {
	i := strings.index(line, `"id"`)
	if i < 0 do return ""
	rest := strings.trim_left_space(line[i + 4:])
	if !strings.has_prefix(rest, ":") do return ""
	rest = strings.trim_left_space(rest[1:])
	end := 0
	if strings.has_prefix(rest, `"`) {
		e := strings.index_byte(rest[1:], '"')
		if e < 0 do return ""
		return rest[:e + 2]
	}
	for end < len(rest) && (rest[end] == '-' || (rest[end] >= '0' && rest[end] <= '9')) do end += 1
	return rest[:end]
}
