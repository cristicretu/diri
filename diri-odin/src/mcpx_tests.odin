package diri

// Shared MCP servers (mcpx_*.odin) against testdata/fake_mcp_server.py: a fake MCP server in each
// transport and a fake OAuth provider, on 127.0.0.1, with scratch folders for the list, the
// secrets and HOME. Nothing reaches a real service or the person's own files.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../sysport/posix"

FAKE_MCP_SERVER :: #load("testdata/fake_mcp_server.py", string)

@(private = "file")
scratch :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/diri-mcpx-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	return strings.clone(dir) // the caller deletes it; temp memory is cleared between steps
}

@(private = "file")
Fake :: struct {
	p:    os.Process,
	port: int,
	base: string,
}

@(private = "file")
fake_start :: proc(t: ^testing.T, dir: string, args: ..string) -> (f: Fake, ok: bool) {
	script := fmt.tprintf("%s/fake_mcp_server.py", dir)
	if !os.exists(script) do _ = os.write_entire_file(script, FAKE_MCP_SERVER)
	r, w, err := os.pipe()
	if err != nil do return {}, false
	cmd := make([dynamic]string, 0, 8, context.temp_allocator)
	append(&cmd, "python3", script)
	for a in args do append(&cmd, a)
	p, perr := proc_start(os.Process_Desc{command = cmd[:], stdout = w})
	os.close(w)
	if perr != nil {
		os.close(r)
		return {}, false
	}
	defer os.close(r)
	buf: [256]u8
	n := 0
	deadline := dterm_now_ms() + 15_000
	for dterm_now_ms() < deadline && n < len(buf) {
		pfd := posix.pollfd{fd = posix.FD(os.fd(r)), events = {.IN}}
		if posix.poll(&pfd, 1, 200) <= 0 do continue
		k, rerr := os.read(r, buf[n:])
		if rerr != nil || k <= 0 do break
		n += k
		if nl := strings.index_byte(string(buf[:n]), '\n'); nl >= 0 {
			line := strings.trim_space(string(buf[:nl]))
			if strings.has_prefix(line, "PORT ") {
				port, _ := phone_parse_uint(line[5:], 65535)
				return Fake{p = p, port = port, base = fmt.aprintf("http://127.0.0.1:%d", port)}, true
			}
		}
	}
	_ = os.process_kill(p)
	return {}, false
}

@(private = "file")
fake_stop :: proc(f: ^Fake) {
	if f.port == 0 do return
	_ = os.process_kill(f.p)
	_, _ = os.process_wait(f.p, 2 * time.Second)
	delete(f.base)
	f^ = {}
}

@(private = "file")
fake_stats :: proc(f: ^Fake) -> json.Object {
	r := mcpx_http("GET", strings.concatenate({f.base, "/admin/stats"}, context.temp_allocator), nil, "", 10)
	defer mcpx_http_resp_destroy(&r)
	v, _ := json.parse(transmute([]u8)r.body, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
op :: proc(d: ^Daemon, line: string) {
	v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	assert(err == .None, line)
	o := v.(json.Object)
	_ = mcpx_daemon_handle_op(d, -1, json_obj_str(o, "op"), o)
}

@(private = "file")
slug_id :: proc(slug: string) -> string {
	sync.mutex_guard(&g_mcpx.mu)
	s := mcpx_find_slug(&g_mcpx.cfg, slug)
	return s == nil ? "" : strings.clone(s.id, context.temp_allocator)
}

// A tools/call through the gateway's JSON-RPC, as an agent of `session` sends it; the tool's text.
@(private = "file")
call :: proc(session, slug, tool: string, args := "{}") -> (text: string, is_error: bool) {
	body := fmt.tprintf(`{{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{{"name":"%s","arguments":%s}}}}`, tool, args)
	_, reply := mcpx_rpc(session, slug, body)
	v, err := json.parse(transmute([]u8)reply, allocator = context.temp_allocator)
	if err != .None do return reply, true
	o := v.(json.Object)
	if eo, has := o["error"].(json.Object); has do return json_obj_str(eo, "message"), true
	res := o["result"].(json.Object)
	content := res["content"].(json.Array)
	if len(content) == 0 do return "", json_obj_bool(res, "isError")
	return json_obj_str(content[0].(json.Object), "text"), json_obj_bool(res, "isError")
}

@(private = "file")
tool_names :: proc(session, slug: string) -> (names: string, err: string) {
	_, reply := mcpx_rpc(session, slug, `{"jsonrpc":"2.0","id":3,"method":"tools/list"}`)
	v, perr := json.parse(transmute([]u8)reply, allocator = context.temp_allocator)
	if perr != .None do return "", reply
	o := v.(json.Object)
	if eo, has := o["error"].(json.Object); has do return "", json_obj_str(eo, "message")
	sb := strings.builder_make(context.temp_allocator)
	for x in o["result"].(json.Object)["tools"].(json.Array) {
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, json_obj_str(x.(json.Object), "name"))
	}
	return strings.to_string(sb), ""
}

@(private = "file")
file_mode :: proc(path: string) -> u32 {
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK do return 0
	return u32(posix.mode_number(st.st_mode)) & 0o777
}

// Signs `slug` in the way a person would: the app opens the page Diri made, the provider approves,
// the browser comes back to the gateway.
@(private = "file")
sign_in :: proc(t: ^testing.T, d: ^Daemon, slug: string) -> bool {
	context.allocator = runtime.heap_allocator() // g_mcpx's strings
	id := slug_id(slug)
	op(d, fmt.tprintf(`{{"op":"mcpx_signin","id":"%s"}}`, id))
	url := ""
	for _ in 0 ..< 200 {
		sync.mutex_lock(&g_mcpx.mu)
		if len(g_mcpx.open_url) > 0 {
			url = strings.clone(g_mcpx.open_url, context.temp_allocator)
			replace_str(&g_mcpx.open_url, "")
		}
		notice := strings.clone(g_mcpx.notice, context.temp_allocator)
		sync.mutex_unlock(&g_mcpx.mu)
		if len(url) > 0 do break
		if len(notice) > 0 {
			testing.expectf(t, false, "sign-in to %s failed: %s", slug, notice)
			return false
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, strings.contains(url, "code_challenge_method=S256"), url)
	testing.expect(t, strings.contains(url, "resource="), url)
	r := mcpx_http("GET", url, nil, "", 20) // follows the redirect to /oauth/callback
	defer mcpx_http_resp_destroy(&r)
	ok := strings.contains(r.body, "Signed in")
	testing.expectf(t, ok, "callback page: %d %s", r.status, r.body)
	return ok
}

@(test)
test_mcpx_names_and_files :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	c: Mcpx_Config
	defer mcpx_config_destroy(&c)
	a := mcpx_make_slug(&c, "Slack — Team A", "a")
	append(&c.servers, Mcpx_Server{id = strings.clone("a"), name = strings.clone("Slack — Team A"), slug = a, url = strings.clone("https://mcp.slack.com/mcp"), enabled = true, auth = .OAuth})
	testing.expect_value(t, a, "slack-team-a")
	b := mcpx_make_slug(&c, "slack team a", "b") // same words, another server
	defer delete(b)
	testing.expect_value(t, b, "slack-team-a-2")
	again := mcpx_make_slug(&c, "Slack — Team A", "a") // renaming to itself keeps it
	defer delete(again)
	testing.expect_value(t, again, "slack-team-a")
	r := mcpx_make_slug(&c, "Diri", "x")
	defer delete(r)
	testing.expect_value(t, r, "diri-mcp")
	e := mcpx_make_slug(&c, "✳︎", "y")
	defer delete(e)
	testing.expect_value(t, e, "server")
	testing.expect(t, mcpx_valid_slug("linear") && !mcpx_valid_slug("a b") && !mcpx_valid_slug(""))

	dir := scratch("files")
	defer delete(dir)
	c.only_diri = true
	testing.expect(t, mcpx_config_save(dir, &c))
	back: Mcpx_Config
	defer mcpx_config_destroy(&back)
	testing.expect(t, mcpx_config_load(dir, &back))
	testing.expect_value(t, len(back.servers), 1)
	testing.expect(t, back.only_diri)
	testing.expect_value(t, back.servers[0].slug, "slack-team-a")
	testing.expect_value(t, back.servers[0].auth, Mcpx_Auth.OAuth)
	testing.expect_value(t, file_mode(mcpx_config_path(dir)), 0o600)

	sec: Mcpx_Secrets
	defer mcpx_secrets_destroy(&sec)
	x := mcpx_secret_for(&sec, "a", true)
	append(&x.headers, Mcpx_Pair{strings.clone("Authorization"), strings.clone("Bearer k")})
	x.token.access = strings.clone("at-1")
	x.token.expires_at = 99
	testing.expect(t, mcpx_secrets_save(dir, &sec))
	testing.expect_value(t, file_mode(mcpx_secrets_path(dir)), 0o600)
	sec2: Mcpx_Secrets
	defer mcpx_secrets_destroy(&sec2)
	mcpx_secrets_load(dir, &sec2)
	y := mcpx_secret_for(&sec2, "a")
	testing.expect(t, y != nil && y.token.access == "at-1" && y.token.expires_at == 99 && len(y.headers) == 1)
	// The list itself never holds a secret.
	cfg_text, _ := os.read_entire_file_from_path(mcpx_config_path(dir), context.temp_allocator)
	testing.expect(t, !strings.contains(string(cfg_text), "Bearer k") && !strings.contains(string(cfg_text), "at-1"))
	_ = os.remove_all(dir)
}

@(test)
test_mcpx_session_tokens :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	k1, k2: [32]u8
	k1[0], k2[0] = 1, 2
	tok := mcpx_session_token(&k1, "t-abc")
	sid, ok := mcpx_check_token(&k1, tok)
	testing.expect(t, ok && sid == "t-abc")
	_, ok = mcpx_check_token(&k2, tok) // another daemon's key
	testing.expect(t, !ok)
	forged := strings.concatenate({"dmcp1.t-other.", tok[len("dmcp1.t-abc."):]}, context.temp_allocator)
	_, ok = mcpx_check_token(&k1, forged) // a signature moved to another session
	testing.expect(t, !ok)
	_, ok = mcpx_check_token(&k1, "")
	testing.expect(t, !ok)
	anon := mcpx_session_token(&k1, "")
	sid, ok = mcpx_check_token(&k1, anon)
	testing.expect(t, ok && sid == "-")
}

@(test)
test_mcpx_sse_and_urls :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Got :: struct {events: [dynamic]string}
	g: Got
	defer {
		for e in g.events do delete(e)
		delete(g.events)
	}
	fn :: proc(user: rawptr, ev: Mcpx_Sse_Event) -> bool {
		g := (^Got)(user)
		append(&g.events, fmt.aprintf("%s|%s", ev.event, ev.data))
		return true
	}
	p: Mcpx_Sse_Parser
	defer mcpx_sse_destroy(&p)
	stream := ": hello\r\nevent: endpoint\r\ndata: /messages?sid=1\r\n\r\ndata: {\"a\":\ndata: 1}\n\nid: 9\ndata: x\n\n"
	for i in 0 ..< len(stream) do _ = mcpx_sse_feed(&p, transmute([]u8)stream[i:i + 1], fn, &g) // a byte at a time
	testing.expect_value(t, len(g.events), 3)
	if len(g.events) == 3 {
		testing.expect_value(t, g.events[0], "endpoint|/messages?sid=1")
		testing.expect_value(t, g.events[1], "|{\"a\":\n1}")
		testing.expect_value(t, g.events[2], "|x")
	}
	r1 := resolve_url("http://h:1/a/sse", "/messages?x=1")
	defer delete(r1)
	testing.expect_value(t, r1, "http://h:1/messages?x=1")
	r2 := resolve_url("http://h:1/a/sse?k=v", "messages")
	defer delete(r2)
	testing.expect_value(t, r2, "http://h:1/a/messages")
	r3 := resolve_url("http://h:1/sse", "https://o/m")
	defer delete(r3)
	testing.expect_value(t, r3, "https://o/m")
	testing.expect_value(t, mcpx_www_auth_param(`Bearer realm="x", resource_metadata="https://a/b", scope="r w"`, "resource_metadata"), "https://a/b")
	testing.expect_value(t, mcpx_www_auth_param(`Bearer realm="x", resource_metadata="https://a/b", scope="r w"`, "scope"), "r w")
	testing.expect_value(t, mcpx_form("a", "x y", "b", "", "c", "é&"), "a=x%20y&c=%C3%A9%26")
	// RFC 7636 appendix B.
	testing.expect_value(t, mcpx_pkce_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
}

@(test)
test_mcpx_imports_read_only :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := scratch("home")
	defer delete(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.codex", home))
	claude := `{"mcpServers":{"linear":{"type":"http","url":"https://mcp.linear.app/mcp"},"files":{"command":"npx","args":["-y","fs-server"],"env":{"ROOT":"/tmp"}},"diri":{"command":"x"}}}`
	codex := "model = \"x\"\n[mcp_servers.sentry]\nurl = \"https://mcp.sentry.dev/mcp\"\n[mcp_servers.docs]\ncommand = \"docs-mcp\"\nargs = [\"--port\", \"0\"]\n[mcp_servers.docs.env]\nTOKEN = \"t\"\n[mcp_servers.linear]\nurl = \"https://mcp.linear.app/mcp\"\n"
	_ = os.write_entire_file(fmt.tprintf("%s/.claude.json", home), claude)
	_ = os.write_entire_file(fmt.tprintf("%s/.codex/config.toml", home), codex)
	have: Mcpx_Config
	defer mcpx_config_destroy(&have)
	list: [dynamic]Mcpx_Import
	defer mcpx_imports_destroy(&list)
	mcpx_scan_imports(home, &have, &list)
	names := make([dynamic]string, 0, 8, context.temp_allocator)
	for m in list do append(&names, fmt.tprintf("%s:%s", m.from, m.name))
	joined := strings.join(names[:], ",", context.temp_allocator)
	testing.expect(t, strings.contains(joined, "Claude Code:linear") && strings.contains(joined, "Claude Code:files"), joined)
	testing.expect(t, strings.contains(joined, "Codex:sentry") && strings.contains(joined, "Codex:docs"), joined)
	testing.expect(t, !strings.contains(joined, ":diri"), joined) // Diri's own entry is never brought over
	for m in list do if m.name == "docs" {
		testing.expect_value(t, len(m.args), 2)
		testing.expect(t, len(m.env) == 1 && m.env[0].key == "TOKEN")
	}
	// Reading never changed either file.
	after, _ := os.read_entire_file_from_path(fmt.tprintf("%s/.claude.json", home), context.temp_allocator)
	testing.expect_value(t, string(after), claude)
	_ = os.remove_all(home)
}

// What each agent gets at launch, from the list, the gateway's port and its key.
@(test)
test_mcpx_inject_formats :: proc(t: ^testing.T) {
	test_app_wide_lock() // HOME and g_test_data_dir are process-wide; other tests point them elsewhere
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	dir := scratch("inject")
	defer delete(dir)
	g_test_data_dir = dir
	defer g_test_data_dir = ""
	g_mcpx_inject_no_probe = true
	defer g_mcpx_inject_no_probe = false
	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	os.set_env("HOME", dir)
	_ = os.make_directory_all(fmt.tprintf("%s/.codex", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/.codex/config.toml", dir), "[mcp_servers.github]\nurl = \"https://x\"\n[mcp_servers.\"odd name\"]\ncommand = \"y\"\n[mcp_servers.slack-team-a]\ncommand = \"uvx\"\n")

	c: Mcpx_Config
	defer mcpx_config_destroy(&c)
	append(&c.servers, Mcpx_Server{id = strings.clone("a"), name = strings.clone("Slack — Team A"), slug = strings.clone("slack-team-a"), url = strings.clone("https://s"), enabled = true})
	append(&c.servers, Mcpx_Server{id = strings.clone("b"), name = strings.clone("Slack — Team B"), slug = strings.clone("slack-team-b"), url = strings.clone("https://s"), enabled = true})
	append(&c.servers, Mcpx_Server{id = strings.clone("c"), name = strings.clone("Off"), slug = strings.clone("off"), url = strings.clone("https://o"), enabled = false})
	testing.expect(t, mcpx_config_save(dir, &c))
	_ = mcpx_write_private(mcpx_gateway_file(dir), `{"version":1,"port":45678}`)
	key: [32]u8
	testing.expect(t, mcpx_key_load(dir, &key, true))
	want_tok := mcpx_session_token(&key, "t-1")

	spec := Mcp_Inject_Spec{session_id = "t-1", sock_path = "/tmp/d.sock", exe_path = "/opt/diri-odin", inject_dir = dir}
	// Claude: both Slack workspaces as http servers in the 0600 file, the token only in there.
	cl := mcp_inject_env_and_args(.Claude, spec, true)
	defer mcp_inject_result_destroy(&cl)
	data, _ := os.read_entire_file_from_path(cl.config_path, context.temp_allocator)
	v, perr := json.parse(data, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, string(data))
	servers := v.(json.Object)["mcpServers"].(json.Object)
	testing.expect(t, "diri" in servers && "slack-team-a" in servers && "slack-team-b" in servers && !("off" in servers))
	a := servers["slack-team-a"].(json.Object)
	testing.expect_value(t, json_obj_str(a, "type"), "http")
	testing.expect_value(t, json_obj_str(a, "url"), "http://127.0.0.1:45678/mcp/slack-team-a")
	testing.expect_value(t, json_obj_str(a["headers"].(json.Object), "Authorization"), strings.concatenate({"Bearer ", want_tok}, context.temp_allocator))
	testing.expect_value(t, file_mode(cl.config_path), 0o600)
	for x in cl.extra_args do testing.expect(t, !strings.contains(x, want_tok) && x != "--strict-mcp-config")

	// ACP (Gemini/agy chats): stdio bridges in session/new mcpServers, token in their env, not argv.
	if plan, has := mcpx_inject_plan("t-1", dir); testing.expect(t, has) {
		r := Acp_Run{mcp_exe = "/opt/diri-odin", mcp_sock = "/tmp/d.sock", mcp_shared = mcpx_acp_entries(&plan, "/opt/diri-odin")}
		av, aerr := json.parse(transmute([]u8)acp_mcp_servers(&r, "t-1"), allocator = context.temp_allocator)
		testing.expect(t, aerr == .None)
		arr := av.(json.Array)
		testing.expect_value(t, len(arr), 3) // diri + both Slack workspaces
		if len(arr) == 3 {
			e := arr[1].(json.Object)
			testing.expect_value(t, json_obj_str(e, "name"), "slack-team-a")
			testing.expect_value(t, json_obj_str(e, "command"), "/opt/diri-odin")
			args := e["args"].(json.Array)
			testing.expect_value(t, string(args[1].(json.String)), "slack-team-a")
			for x in args do testing.expect(t, !strings.contains(string(x.(json.String)), want_tok))
			env := e["env"].(json.Array)[0].(json.Object)
			testing.expect_value(t, json_obj_str(env, "name"), MCPX_TOKEN_ENV)
			testing.expect_value(t, json_obj_str(env, "value"), want_tok)
		}
	}

	// Codex: -c url + bearer_token_env_var; the token in the environment, never in argv.
	cx := mcp_inject_env_and_args(.Codex, spec, true)
	defer mcp_inject_result_destroy(&cx)
	all := strings.join(cx.extra_args[:], " ", context.temp_allocator)
	testing.expect(t, strings.contains(all, `mcp_servers.slack-team-b.url="http://127.0.0.1:45678/mcp/slack-team-b"`), all)
	// slack-team-a is also a stdio server in config.toml: a url merged into that table stops Codex
	// starting, so Diri's goes in under its own key and Codex's copy is off for this run.
	testing.expect(t, strings.contains(all, `mcp_servers.diri-slack-team-a.bearer_token_env_var="DIRI_MCP_TOKEN"`), all)
	testing.expect(t, !strings.contains(all, "mcp_servers.slack-team-a.url"), all)
	testing.expect(t, strings.contains(all, "mcp_servers.slack-team-a.enabled=false"), all)
	testing.expect(t, !strings.contains(all, want_tok) && !strings.contains(all, "github.enabled=false"), all)
	has_env := false
	for e in cx.env_vars do if e.key == MCPX_TOKEN_ENV && e.value == want_tok do has_env = true
	testing.expect(t, has_env)

	// OpenCode: remote entries inside its inline config.
	oc := mcp_inject_env_and_args(.OpenCode, spec, true)
	defer mcp_inject_result_destroy(&oc)
	for e in oc.env_vars do if e.key == "OPENCODE_CONFIG_CONTENT" {
		ov, oerr := json.parse(transmute([]u8)e.value, allocator = context.temp_allocator)
		testing.expect(t, oerr == .None, e.value)
		mcp := ov.(json.Object)["mcp"].(json.Object)
		testing.expect(t, "diri" in mcp && "slack-team-a" in mcp)
		testing.expect_value(t, json_obj_str(mcp["slack-team-a"].(json.Object), "type"), "remote")
	}

	// Pi: the stdio bridge, the token in the entry's environment.
	pi := mcp_inject_env_and_args(.Pi, spec, true)
	defer mcp_inject_result_destroy(&pi)
	pdata, _ := os.read_entire_file_from_path(pi.config_path, context.temp_allocator)
	pv, _ := json.parse(pdata, allocator = context.temp_allocator)
	pb := pv.(json.Object)["mcpServers"].(json.Object)["slack-team-a"].(json.Object)
	testing.expect_value(t, json_obj_str(pb, "command"), "/opt/diri-odin")
	testing.expect_value(t, json_obj_str(pb["env"].(json.Object), MCPX_TOKEN_ENV), want_tok)

	// Only Diri's servers: Claude ignores its own list; Codex turns its own servers off, this run only.
	c.only_diri = true
	testing.expect(t, mcpx_config_save(dir, &c))
	cl2 := mcp_inject_env_and_args(.Claude, spec, true)
	defer mcp_inject_result_destroy(&cl2)
	strict := false
	for x in cl2.extra_args do if x == "--strict-mcp-config" do strict = true
	testing.expect(t, strict)
	cx2 := mcp_inject_env_and_args(.Codex, spec, true)
	defer mcp_inject_result_destroy(&cx2)
	all2 := strings.join(cx2.extra_args[:], " ", context.temp_allocator)
	testing.expect(t, strings.contains(all2, "mcp_servers.github.enabled=false"), all2)
	testing.expect(t, !strings.contains(all2, "odd name"), all2) // a name -c can't spell is left alone
	cfg_after, _ := os.read_entire_file_from_path(fmt.tprintf("%s/.codex/config.toml", dir), context.temp_allocator)
	testing.expect(t, strings.has_prefix(string(cfg_after), "[mcp_servers.github]"))

	// Compact: one server, "diri-tools", for everything.
	c.only_diri = false
	c.compact = true
	testing.expect(t, mcpx_config_save(dir, &c))
	cl3 := mcp_inject_env_and_args(.Claude, spec, true)
	defer mcp_inject_result_destroy(&cl3)
	d3, _ := os.read_entire_file_from_path(cl3.config_path, context.temp_allocator)
	v3, _ := json.parse(d3, allocator = context.temp_allocator)
	s3 := v3.(json.Object)["mcpServers"].(json.Object)
	testing.expect(t, "diri-tools" in s3 && !("slack-team-a" in s3))
	testing.expect_value(t, json_obj_str(s3["diri-tools"].(json.Object), "url"), "http://127.0.0.1:45678/mcp")

	// No gateway: nothing extra.
	_ = os.remove(mcpx_gateway_file(dir))
	cl4 := mcp_inject_env_and_args(.Claude, spec, true)
	defer mcp_inject_result_destroy(&cl4)
	d4, _ := os.read_entire_file_from_path(cl4.config_path, context.temp_allocator)
	testing.expect(t, !strings.contains(string(d4), "diri-tools"))
	_ = os.remove_all(dir)
}

// Serialise tests that boot the process-wide g_mcpx singleton.
g_mcpx_test_mu: sync.Mutex

// The whole path: the gateway, every transport, sessions, sign-in for two workspaces of one
// server, refresh, the compact pair, idle stop. Serialized via g_mcpx_test_mu: g_mcpx is the daemon's only one.
@(test)
test_mcpx_end_to_end :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mcpx_test_mu)
	defer sync.mutex_unlock(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	dir := scratch("e2e")
	defer delete(dir)

	plain, ok1 := fake_start(t, dir, "--mode", "http", "--sse")
	defer fake_stop(&plain)
	legacy, ok2 := fake_start(t, dir, "--mode", "sse")
	defer fake_stop(&legacy)
	slack, ok3 := fake_start(t, dir, "--mode", "http", "--oauth")
	defer fake_stop(&slack)
	if !testing.expect(t, ok1 && ok2 && ok3, "python3 fakes didn't start") do return

	mcpx_boot(dir)
	defer mcpx_shutdown()
	d: Daemon
	script := fmt.tprintf("%s/fake_mcp_server.py", dir)
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"Plain","url":"%s/mcp"}}}}`, plain.base))
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"Legacy","url":"%s/sse"}}}}`, legacy.base))
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"Local","command":"python3","args":["%s","--mode","stdio"],"env":{{"FAKE_ACCOUNT":"local-1"}}}}}}`, script))
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"Slack — Team A","url":"%s/mcp","auth":"oauth"}}}}`, slack.base))
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"Slack — Team B","url":"%s/mcp","auth":"oauth"}}}}`, slack.base))
	testing.expect_value(t, len(g_mcpx.cfg.servers), 5)
	port := int(sync.atomic_load(&g_mcpx.gw.port))
	testing.expect(t, port > 0)
	testing.expect_value(t, mcpx_gateway_port(dir), port)

	// Over real HTTP, as an agent: the token is required, a browser's Origin is refused.
	gw := fmt.tprintf("http://127.0.0.1:%d/mcp/plain", port)
	tok := mcpx_session_token(&g_mcpx.key, "t-agent-1")
	auth := strings.concatenate({"Authorization: Bearer ", tok}, context.temp_allocator)
	hello := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}`
	r0 := mcpx_http("POST", gw, {"Content-Type: application/json"}, hello, 10)
	testing.expect_value(t, r0.status, 401)
	mcpx_http_resp_destroy(&r0)
	r1 := mcpx_http("POST", gw, {"Content-Type: application/json", "Origin: https://evil.example", auth}, hello, 10)
	testing.expect_value(t, r1.status, 403)
	mcpx_http_resp_destroy(&r1)
	r2 := mcpx_http("POST", gw, {"Content-Type: application/json", "Accept: application/json, text/event-stream", auth}, hello, 10)
	testing.expect_value(t, r2.status, 200)
	testing.expect(t, strings.contains(r2.body, `"serverInfo":{"name":"plain"`), r2.body)
	mcpx_http_resp_destroy(&r2)
	r3 := mcpx_http("POST", gw, {"Content-Type: application/json", auth}, `{"jsonrpc":"2.0","id":"x","method":"tools/call","params":{"name":"echo","arguments":{"message":"hi"}}}`, 30)
	testing.expect(t, r3.status == 200 && strings.contains(r3.body, "echo: hi") && strings.contains(r3.body, `"id":"x"`), r3.body)
	mcpx_http_resp_destroy(&r3)
	r4 := mcpx_http("POST", gw, {"Content-Type: application/json", auth}, `{"jsonrpc":"2.0","method":"notifications/initialized"}`, 10)
	testing.expect_value(t, r4.status, 202)
	mcpx_http_resp_destroy(&r4)

	// Many agents with many servers leave more than 64 connections open. The next one, which may be
	// the browser back from a sign-in, is still answered.
	{
		diri_phone_raise_nofile(2048)
		idle: [100]i32
		for &fd in idle do fd = diri_phone_connect_local(i32(port))
		for _ in 0 ..< 200 {
			if sync.atomic_load(&g_mcpx.gw.conns) >= len(idle) do break
			time.sleep(10 * time.Millisecond)
		}
		testing.expect(t, sync.atomic_load(&g_mcpx.gw.conns) >= len(idle))
		cb := mcpx_http("GET", fmt.tprintf("http://127.0.0.1:%d/oauth/callback?state=x&code=y", port), nil, "", 10)
		testing.expect_value(t, cb.status, 200)
		testing.expect_value(t, mcpx_header(cb.headers, "connection"), "close") // busy: gives its place back
		mcpx_http_resp_destroy(&cb)

		// Full: a new connection waits for a place instead of being dropped.
		sync.atomic_store(&g_mcpx.gw.conns_max, 50)
		time.sleep(50 * time.Millisecond)
		waiting := diri_phone_connect_local(i32(port))
		testing.expect(t, phone_send_all(waiting, "GET /oauth/callback?state=x&code=y HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
		pfd := posix.pollfd{fd = posix.FD(waiting), events = {.IN}}
		testing.expect_value(t, posix.poll(&pfd, 1, 300), 0)
		for fd in idle do diri_fd_close(fd)
		testing.expect_value(t, posix.poll(&pfd, 1, 10_000), 1)
		b: [64]u8
		n := posix.recv(posix.FD(waiting), &b[0], len(b), {})
		testing.expect(t, n > 0 && strings.has_prefix(string(b[:max(n, 0)]), "HTTP/1.1 200"))
		diri_fd_close(waiting)
		sync.atomic_store(&g_mcpx.gw.conns_max, 0)
	}

	// One upstream connection for every agent.
	for i in 0 ..< 4 {
		txt, bad := call(fmt.tprintf("t-agent-%d", i), "plain", "echo", `{"message":"m"}`)
		testing.expect(t, !bad && txt == "echo: m", txt)
	}
	st := fake_stats(&plain)
	testing.expect_value(t, json_obj_int(st, "initialize"), 1)

	// The server forgets the session: Diri says hello again and the call still works.
	rf := mcpx_http("POST", strings.concatenate({plain.base, "/admin/forget-sessions"}, context.temp_allocator), nil, "", 10)
	mcpx_http_resp_destroy(&rf)
	txt, bad := call("t-agent-1", "plain", "echo", `{"message":"after"}`)
	testing.expect(t, !bad && txt == "echo: after", txt)
	testing.expect_value(t, json_obj_int(fake_stats(&plain), "initialize"), 2)

	// The tool list is kept until the server says it changed.
	names, lerr := tool_names("t-agent-1", "plain")
	testing.expect(t, len(lerr) == 0 && names == "echo,whoami,ask,change_tools", names)
	_, _ = tool_names("t-agent-2", "plain")
	testing.expect_value(t, json_obj_int(fake_stats(&plain), "tools_list"), 1)
	_, _ = call("t-agent-1", "plain", "change_tools")
	names, _ = tool_names("t-agent-1", "plain")
	testing.expect(t, strings.has_suffix(names, ",added"), names)

	// A server's question back (elicitation) is declined for now, in a POST stream and on stdio.
	txt, _ = call("t-agent-1", "plain", "ask")
	testing.expect_value(t, txt, "answer: decline")

	// Older HTTP+SSE server and a local one.
	txt, bad = call("t-agent-1", "legacy", "echo", `{"message":"old"}`)
	testing.expect(t, !bad && txt == "echo: old", txt)
	txt, bad = call("t-agent-1", "local", "whoami")
	testing.expect(t, !bad && txt == "stdio:local-1", txt)
	txt, _ = call("t-agent-1", "local", "ask")
	testing.expect_value(t, txt, "answer: decline")
	// Nobody used it for a while: stopped, then started again on the next call.
	up_local := mcpx_up_find(slug_id("local"))
	testing.expect(t, up_local != nil && up_local.pid > 0)
	_ = mcpx_up_stop_idle(up_local, dterm_now_ms() + MCPX_IDLE_MS + 1000)
	testing.expect_value(t, up_local.pid, 0)
	txt, bad = call("t-agent-1", "local", "echo", `{"message":"back"}`)
	testing.expect(t, !bad && txt == "echo: back", txt)

	// Two workspaces of one server: two sign-ins, two people, one registered client.
	txt, bad = call("t-agent-1", "slack-team-a", "whoami")
	testing.expect(t, bad && strings.contains(txt, "needs a sign-in"), txt)
	testing.expect(t, sign_in(t, &d, "slack-team-a"))
	testing.expect(t, sign_in(t, &d, "slack-team-b"))
	txt, bad = call("t-agent-1", "slack-team-a", "whoami")
	testing.expect(t, !bad && txt == "user-1", txt)
	txt, bad = call("t-agent-1", "slack-team-b", "whoami")
	testing.expect(t, !bad && txt == "user-2", txt)
	testing.expect_value(t, json_obj_int(fake_stats(&slack), "registrations"), 1)
	// Tokens expire on the provider's side: refreshed once, the call goes through.
	re := mcpx_http("POST", strings.concatenate({slack.base, "/admin/expire-tokens"}, context.temp_allocator), nil, "", 10)
	mcpx_http_resp_destroy(&re)
	txt, bad = call("t-agent-1", "slack-team-a", "whoami")
	testing.expect(t, !bad && txt == "user-1", txt)
	testing.expect(t, json_obj_int(fake_stats(&slack), "refreshes") >= 1)

	// What the app sees: states and counts, never a token or a header value.
	ev := mcpx_state_event()
	testing.expect(t, strings.contains(ev, `"slug":"slack-team-a"`) && strings.contains(ev, `"signed_in":true`), ev)
	testing.expect(t, strings.contains(ev, `"status":"ready"`), ev)
	testing.expect(t, strings.contains(ev, `"tool":"whoami"`), ev)
	sec_text, _ := os.read_entire_file_from_path(mcpx_secrets_path(dir), context.temp_allocator)
	testing.expect(t, strings.contains(string(sec_text), "at-"))
	testing.expect(t, !strings.contains(ev, "at-") && !strings.contains(ev, "rt-") && !strings.contains(ev, "local-1"), ev)
	testing.expect_value(t, file_mode(mcpx_secrets_path(dir)), 0o600)
	testing.expect_value(t, file_mode(mcpx_key_path(dir)), 0o600)

	// Compact: two tools over every server.
	op(&d, `{"op":"mcpx_settings","compact":true}`)
	names, _ = tool_names("t-agent-1", "")
	testing.expect_value(t, names, "find_tools,call_tool")
	txt, bad = call("t-agent-1", "", "find_tools", `{"query":"says the message"}`)
	testing.expect(t, !bad && strings.contains(txt, `"server":"plain","name":"echo"`) && strings.contains(txt, `"inputSchema"`), txt)
	txt, bad = call("t-agent-1", "", "call_tool", `{"server":"slack-team-b","name":"whoami"}`)
	testing.expect(t, !bad && txt == "user-2", txt)
	txt, bad = call("t-agent-1", "", "call_tool", `{"server":"nope","name":"x"}`)
	testing.expect(t, bad && strings.contains(txt, "No server named nope"), txt)

	// Numbers pass through as sent. Gemini's client drops a server whose error code is -32601.0.
	{
		_, rep := mcpx_rpc("t-agent-1", "plain", `{"jsonrpc":"2.0","id":4,"method":"prompts/list"}`)
		testing.expect(t, strings.contains(rep, `"id":4,`) && strings.contains(rep, "-32601") && !strings.contains(rep, "-32601."), rep)
		_, rep = mcpx_rpc("t-agent-1", "plain", `{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{}}`)
		testing.expect(t, strings.contains(rep, `"id":1,"error":{"code":-32601,`), rep)
		txt, bad = call("t-agent-1", "plain", "echo", `{"message":25}`)
		testing.expect(t, !bad && txt == "echo: 25", txt)
		txt, bad = call("t-agent-1", "plain", "echo", `{"message":0.5}`)
		testing.expect(t, !bad && txt == "echo: 0.5", txt)
	}

	// An agent that was running before a server was added reaches it through Diri's own server.
	{
		op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"Late One","url":"%s/mcp"}}}}`, plain.base))
		ask := proc(dir, line: string, in_daemon: bool) -> string {
			late := Mcp_Server{caller_session_id = "t-agent-1", sock_path = "/d.sock"}
			if !in_daemon do return mcpx_late_rpc(&late, line, context.temp_allocator, dir) // over HTTP, as the `--mcp` process does
			old := g_mcpx.diri_sock
			g_mcpx.diri_sock = late.sock_path
			defer g_mcpx.diri_sock = old
			rep, _ := mcp_handle_jsonrpc_line(&late, line, context.temp_allocator)
			return rep
		}
		for in_daemon in ([]bool{false, true}) {
			rep := ask(dir, `{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"diri_mcp_tools","arguments":{"query":"late echo"}}}`, in_daemon)
			testing.expect(t, strings.contains(rep, `"id":9,`) && strings.contains(rep, `late-one`) && strings.contains(rep, "inputSchema"), rep)
			rep = ask(dir, `{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"diri_mcp_call","arguments":{"server":"Late One","tool":"echo","arguments":{"message":7}}}}`, in_daemon)
			testing.expect(t, strings.contains(rep, "echo: 7") && !strings.contains(rep, "7.0"), rep)
			rep = ask(dir, `{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"diri_mcp_tools","arguments":{"server":"nope"}}}`, in_daemon)
			testing.expect(t, strings.contains(rep, "No server named nope"), rep)
		}
		op(&d, fmt.tprintf(`{{"op":"mcpx_delete","id":"%s"}}`, slug_id("late-one")))
	}

	// Agents changing the list with Diri's own tools (mcpx_ask.odin): every change waits for the
	// person's Allow or Deny in the window; with no window, nothing changes.
	{
		sv: [2]posix.FD
		testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &sv) == .OK)
		agent, mcp_end := i32(sv[0]), i32(sv[1])
		defer posix.close(sv[0])
		defer posix.close(sv[1])
		rx: [dynamic]u8
		defer delete(rx)
		result := proc(fd: i32, rx: ^[dynamic]u8) -> (text: string, is_error: bool) {
			line, ok := mcp_uds_read_line(fd, rx, 3000)
			if !ok do return "(no answer)", true
			v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
			o, _ := v.(json.Object)
			return json_obj_str(o, "text"), json_obj_bool(o, "error")
		}
		tool := proc(d: ^Daemon, fd: i32, line: string) {
			v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
			mcpx_tool_op(d, fd, v.(json.Object))
		}
		answer := proc(d: ^Daemon, allow: bool) {
			id := g_mcpx_asks[0].id
			v, _ := json.parse(transmute([]u8)fmt.tprintf(`{{"id":"%s","allow":%v}}`, id, allow), allocator = context.temp_allocator)
			mcpx_answer_op(d, -1, v.(json.Object))
		}
		count := len(g_mcpx.cfg.servers)

		g_mcpx_ask_test_app = false // no window
		tool(&d, mcp_end, `{"action":"add","preset":"slack","name":"Slack — Team C"}`)
		txt, bad = result(agent, &rx)
		testing.expect(t, bad && strings.contains(txt, "window isn't open"), txt)
		testing.expect_value(t, len(g_mcpx_asks), 0)

		g_mcpx_ask_test_app = true
		defer g_mcpx_ask_test_app = false
		tool(&d, mcp_end, `{"action":"add","preset":"slack","name":"Slack — Team C"}`)
		testing.expect_value(t, len(g_mcpx_asks), 1)
		ev := mcpx_asks_event()
		testing.expect(t, strings.contains(ev, `"kind":"add","name":"Slack — Team C"`) && strings.contains(ev, `"target":"https://mcp.slack.com/mcp"`), ev)
		answer(&d, false)
		txt, bad = result(agent, &rx)
		testing.expect(t, bad && strings.contains(txt, "declined") && strings.contains(txt, "Slack — Team C"), txt)
		testing.expect_value(t, len(g_mcpx.cfg.servers), count)

		// A local server: the prompt carries the whole command line.
		tool(&d, mcp_end, fmt.tprintf(`{{"action":"add","name":"Notes","command":"python3","args":["%s","--mode","stdio"]}}`, script))
		testing.expect(t, g_mcpx_asks[0].local && strings.contains(g_mcpx_asks[0].target, "--mode stdio") && strings.has_prefix(g_mcpx_asks[0].target, "python3 "), g_mcpx_asks[0].target)
		answer(&d, true)
		txt, bad = result(agent, &rx)
		testing.expect(t, !bad && strings.contains(txt, "Added Notes as notes") && strings.contains(txt, "find_tools"), txt) // compact is on: running agents see it now
		txt, bad = call("t-agent-1", "", "call_tool", `{"server":"notes","name":"echo","arguments":{"message":"new"}}`)
		testing.expect(t, !bad && txt == "echo: new", txt)

		// Rename and turn off, each asked; one change per call.
		tool(&d, mcp_end, `{"action":"update","server":"Notes","name":"Notes 2","enabled":false}`)
		txt, bad = result(agent, &rx)
		testing.expect(t, bad && strings.contains(txt, "one at a time"), txt)
		tool(&d, mcp_end, `{"action":"update","server":"notes","name":"Team notes"}`)
		testing.expect_value(t, g_mcpx_asks[0].kind, "rename")
		answer(&d, true)
		txt, bad = result(agent, &rx)
		testing.expect(t, !bad && strings.contains(txt, "team-notes"), txt)
		tool(&d, mcp_end, `{"action":"update","server":"team-notes","enabled":false}`)
		answer(&d, true)
		txt, bad = result(agent, &rx)
		testing.expect(t, !bad && strings.contains(txt, "Turned off Team notes"), txt)

		// The agent gave up waiting: its question goes away.
		tool(&d, mcp_end, `{"action":"remove","server":"team-notes"}`)
		testing.expect_value(t, len(g_mcpx_asks), 1)
		mcpx_ask_client_gone(&d, mcp_end)
		testing.expect_value(t, len(g_mcpx_asks), 0)
		tool(&d, mcp_end, `{"action":"remove","server":"team-notes"}`)
		answer(&d, true)
		txt, bad = result(agent, &rx)
		testing.expect(t, !bad && txt == "Removed Team notes.", txt)
		testing.expect_value(t, len(g_mcpx.cfg.servers), count)

		// Sign-in needs no question: the page opens in the browser through the app.
		op(&d, fmt.tprintf(`{{"op":"mcpx_signout","id":"%s"}}`, slug_id("slack-team-a")))
		tool(&d, mcp_end, `{"action":"sign_in","server":"Slack — Team A"}`)
		txt, bad = result(agent, &rx)
		testing.expect(t, !bad && strings.contains(txt, "Opening the sign-in page"), txt)
		url := ""
		for _ in 0 ..< 200 {
			sync.mutex_lock(&g_mcpx.mu)
			url = strings.clone(g_mcpx.open_url, context.temp_allocator)
			sync.mutex_unlock(&g_mcpx.mu)
			if len(url) > 0 do break
			time.sleep(50 * time.Millisecond)
		}
		testing.expect(t, strings.contains(url, "code_challenge"), url)
		tool(&d, mcp_end, `{"action":"sign_in","server":"plain"}`)
		txt, bad = result(agent, &rx)
		testing.expect(t, bad && strings.contains(txt, "doesn't sign in"), txt)

		// What an agent reads: states in words, no secrets, no arguments.
		listed := mcpx_tool_list_text(mcpx_state_event(), context.temp_allocator)
		testing.expect(t, strings.contains(listed, `"id":"slack-team-a","status":"needs sign-in"`) && strings.contains(listed, `"id":"slack-team-b","status":"connected"`), listed)
		testing.expect(t, strings.contains(listed, `"id":"plain","status":"connected"`), listed)
		testing.expect(t, strings.contains(listed, `"command":"python3"`) && !strings.contains(listed, "--mode") && !strings.contains(listed, "local-1"), listed)
	}

	// Signed out, turned off, removed.
	op(&d, fmt.tprintf(`{{"op":"mcpx_signout","id":"%s"}}`, slug_id("slack-team-b")))
	txt, bad = call("t-agent-1", "slack-team-b", "whoami")
	testing.expect(t, bad && strings.contains(txt, "needs a sign-in"), txt)
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"id":"%s","enabled":false}}}}`, slug_id("legacy")))
	status, _ := mcpx_rpc("t-agent-1", "legacy", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	testing.expect_value(t, status, 404)
	op(&d, fmt.tprintf(`{{"op":"mcpx_delete","id":"%s"}}`, slug_id("plain")))
	status, _ = mcpx_rpc("t-agent-1", "plain", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	testing.expect_value(t, status, 404)
	_ = os.remove_all(dir)
}

@(test)
test_mcpx_ask_words :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, mcpx_command_line("npx", {"-y", "@acme/docs mcp", `a"b`}), `npx -y "@acme/docs mcp" "a\"b"`)
	a := Mcpx_Ask_Item{kind = "rename", name = "Linear", to = "Linear (work)"}
	testing.expect_value(t, mcpx_ask_title(.EN, &a), `Rename "Linear" to "Linear (work)"?`)
	for loc in Locale do for s in MCPX_ASK_STRINGS[loc] do testing.expect(t, len(s) > 0)
	ev := `{"ev":"mcpx","compact":false,"servers":[` +
		`{"name":"Slack — Team B","slug":"slack-team-b","url":"https://mcp.slack.com/mcp","enabled":true,"auth":"oauth","signed_in":false,"status":"idle","tools":0,"error":""},` +
		`{"name":"Files","slug":"files","command":"npx","args":["-y","files","--token","sekrit"],"enabled":true,"auth":"none","status":"idle","tools":0},` +
		`{"name":"Sentry","slug":"sentry","url":"https://mcp.sentry.dev/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"failed","tools":0,"error":"Couldn't reach mcp.sentry.dev."},` +
		`{"name":"Linear","slug":"linear","url":"https://mcp.linear.app/mcp","enabled":false,"auth":"oauth","signed_in":true,"status":"idle","tools":0}]}`
	out := mcpx_tool_list_text(ev, context.temp_allocator)
	v, err := json.parse(transmute([]u8)out, allocator = context.temp_allocator)
	testing.expect(t, err == .None, out)
	servers := v.(json.Object)["servers"].(json.Array)
	want := [?]string{"needs sign-in", "not connected yet (connects when first used)", "error: Couldn't reach mcp.sentry.dev.", "off"}
	for w, i in want do testing.expect_value(t, json_obj_str(servers[i].(json.Object), "status"), w)
	testing.expect(t, !strings.contains(out, "sekrit"), out)
	when ODIN_OS == .Darwin {
		testing.expect(t, strings.contains(out, `"presets":["slack","whatsapp","imessage","telegram","obsidian","linear","notion","github","sentry","vercel","posthog","peach"]`), out)
	} else {
		testing.expect(t, strings.contains(out, `"presets":["slack","obsidian","linear","notion","github","sentry","vercel","posthog","peach"]`), out)
	}
	// The tool catalog is valid JSON with the MCP tools.
	cat := mcp_build_tools_list_json(context.temp_allocator)
	cv, cerr := json.parse(transmute([]u8)cat, allocator = context.temp_allocator)
	testing.expect(t, cerr == .None)
	n := 0
	for x in cv.(json.Object)["tools"].(json.Array) do if mcpx_is_tool(json_obj_str(x.(json.Object), "name")) do n += 1
	testing.expect_value(t, n, 5)
}

// An agent's question while Diri is behind: notify once, only when not frontmost, and take the
// notification down when the question is answered or times out.
@(test)
test_mcpx_ask_notify_decision :: proc(t: ^testing.T) {
	n: Mcpx_Ask_Notify
	str :: proc(x: Ask_Id) -> string {
		x := x
		return strings.clone(string(x.b[:x.n]), context.temp_allocator)
	}
	defer free_all(context.temp_allocator)

	st := mcpx_ask_notify_step(&n, "ask-1", true)
	testing.expect(t, !st.post && st.remove.n == 0, "frontmost: the dialog is enough")
	st = mcpx_ask_notify_step(&n, "ask-1", false)
	testing.expect(t, !st.post, "seen while frontmost: switching away later doesn't notify")
	st = mcpx_ask_notify_step(&n, "", false)
	testing.expect(t, !st.post && st.remove.n == 0, "answered: nothing was posted, nothing to take down")

	st = mcpx_ask_notify_step(&n, "ask-2", false)
	testing.expect(t, st.post, "behind other windows: notify")
	st = mcpx_ask_notify_step(&n, "ask-2", false)
	testing.expect(t, !st.post && st.remove.n == 0, "once per question")
	st = mcpx_ask_notify_step(&n, "ask-2", true)
	testing.expect(t, !st.post && st.remove.n == 0, "brought forward: stays until answered")
	st = mcpx_ask_notify_step(&n, "", true)
	testing.expect_value(t, str(st.remove), "ask-2") // answered

	st = mcpx_ask_notify_step(&n, "ask-3", false)
	testing.expect(t, st.post, "next question, still behind")
	st = mcpx_ask_notify_step(&n, "ask-4", false)
	testing.expect(t, st.post && str(st.remove) == "ask-3", "replaced by the one after it")
	st = mcpx_ask_notify_step(&n, "", false)
	testing.expect_value(t, str(st.remove), "ask-4") // timed out: the daemon dropped it
	st = mcpx_ask_notify_step(&n, "", false)
	testing.expect(t, !st.post && st.remove.n == 0, "nothing left")
}

@(private = "file")
Ask_Fake :: struct {
	active, hidden: bool,
	bounces:        int,
	posts, removes: [dynamic]string,
}

@(private = "file")
g_ask_fake: ^Ask_Fake

@(test)
test_mcpx_ask_notify_bridge :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	fake := Ask_Fake{}
	defer {
		for s in fake.posts do delete(s)
		for s in fake.removes do delete(s)
		delete(fake.posts)
		delete(fake.removes)
	}
	g_ask_fake = &fake
	defer g_ask_fake = nil
	br := Notify_Bridge{
		post = proc(ident, thread_id, title, body: string) {
			append(&g_ask_fake.posts, strings.concatenate({ident, "|", thread_id, "|", title, "|", body}))
		},
		remove = proc(ident: string) { append(&g_ask_fake.removes, strings.clone(ident)) },
		app_active = proc() -> bool { return g_ask_fake.active },
		window_shown = proc() -> bool { return !g_ask_fake.hidden },
		attention = proc() { g_ask_fake.bounces += 1 },
	}

	app := new(App_State)
	defer free(app)
	defer store_state_destroy(&app.client.state)
	app.locale = .EN
	app.alerts_on = true
	app.client.has_state = true
	append(&app.client.state.threads, Store_Thread{id = strings.clone("t-chat"), title = strings.clone("Triage the support inbox"), model_id = strings.clone("claude-opus-5-5")})
	app.agent_count = 2
	set_id :: proc(a: ^Agent_Thread, id: string) {a.id_len = copy(a.id_buf[:], id)}
	app.agents[0].data = Chat_Data{}
	set_id(&app.agents[0], "t-chat")
	app.agents[1].data = Terminal_Data{agent = .Codex}
	set_id(&app.agents[1], "dt-term")

	n: Mcpx_Ask_Notify
	add := Mcpx_Ask_Item{id = "ask-1", kind = "add", name = "Slack — Team B", session = "t-chat"}

	// Diri active with the window up: no notification, no bounce.
	fake.active = true
	mcpx_ask_notify_run(app, &br, &n, &add)
	testing.expect_value(t, len(fake.posts), 0)
	testing.expect_value(t, fake.bounces, 0)
	mcpx_ask_notify_run(app, &br, &n, nil)

	// Another app in front: one notification naming the agent and the server, one bounce.
	fake.active = false
	add.id = "ask-2"
	mcpx_ask_notify_run(app, &br, &n, &add)
	mcpx_ask_notify_run(app, &br, &n, &add)
	testing.expect_value(t, len(fake.posts), 1)
	if len(fake.posts) == 1 do testing.expect_value(t, fake.posts[0], "diri-mcp-ask-ask-2|t-chat|Claude wants to add an MCP server|Slack — Team B")
	testing.expect_value(t, fake.bounces, 1)
	// Answered (or timed out): taken down.
	mcpx_ask_notify_run(app, &br, &n, nil)
	testing.expect_value(t, len(fake.removes), 1)
	if len(fake.removes) == 1 do testing.expect_value(t, fake.removes[0], "diri-mcp-ask-ask-2")

	// Active but minimised counts as behind; a terminal agent goes by its own name.
	fake.active = true
	fake.hidden = true
	ren := Mcpx_Ask_Item{id = "ask-3", kind = "rename", name = "Linear", to = "Linear (work)", session = "dt-term"}
	mcpx_ask_notify_run(app, &br, &n, &ren)
	testing.expect_value(t, len(fake.posts), 2)
	if len(fake.posts) == 2 do testing.expect_value(t, fake.posts[1], `diri-mcp-ask-ask-3|dt-term|Codex wants to rename an MCP server|"Linear" to "Linear (work)"`)

	// Settings › Notifications off: the bounce alone. An unknown session reads "An agent".
	app.alerts_on = false
	fake.hidden = false
	fake.active = false
	off := Mcpx_Ask_Item{id = "ask-4", kind = "remove", name = "Sentry"}
	mcpx_ask_notify_run(app, &br, &n, &off)
	testing.expect_value(t, len(fake.posts), 2)
	testing.expect_value(t, fake.bounces, 3)
	title, _ := mcpx_ask_notify_text(.EN, mcpx_ask_agent_name(app, ""), &off)
	testing.expect_value(t, title, "An agent wants to remove an MCP server")
	for loc in Locale do for s in MCPX_NOTIFY_STRINGS[loc] do testing.expect(t, len(s) > 0)
}

@(test)
test_mcpx_diri_builtin_http_endpoint :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mcpx_test_mu)
	defer sync.mutex_unlock(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)

	dir := scratch("diri-http")
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	sock := fmt.tprintf("%s/diri.sock", dir)

	mcpx_boot(dir, sock)
	defer mcpx_shutdown()

	// Endpoint is advertised only for the matching daemon socket.
	url, tok, ok := mcpx_diri_http_endpoint(sock, "t-http-1")
	testing.expect(t, ok, "expected built-in HTTP MCP endpoint to be active")
	testing.expect(t, strings.has_suffix(url, "/mcp/_diri"), url)
	testing.expect(t, len(tok) > 0, "expected bearer token")

	_, _, other_ok := mcpx_diri_http_endpoint("/tmp/some-other-daemon.sock", "t-http-1")
	testing.expect(t, !other_ok, "must not route mismatched daemon sockets")

	auth := strings.concatenate({"Authorization: Bearer ", tok}, context.temp_allocator)
	hello := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}`

	// Auth and browser Origin checks apply to /mcp/_diri too.
	r0 := mcpx_http("POST", url, {"Content-Type: application/json"}, hello, 10)
	testing.expect_value(t, r0.status, 401)
	mcpx_http_resp_destroy(&r0)

	r1 := mcpx_http("POST", url, {"Content-Type: application/json", "Origin: https://evil.example", auth}, hello, 10)
	testing.expect_value(t, r1.status, 403)
	mcpx_http_resp_destroy(&r1)

	// Valid initialize returns Diri MCP serverInfo.
	r2 := mcpx_http("POST", url, {"Content-Type: application/json", "Accept: application/json, text/event-stream", auth}, hello, 10)
	testing.expect_value(t, r2.status, 200)
	testing.expect(t, strings.contains(r2.body, `"serverInfo":{"name":"diri"`), r2.body)
	mcpx_http_resp_destroy(&r2)

	// tools/list returns Diri's built-in tools without spawning a diri-odin --mcp child.
	r3 := mcpx_http("POST", url, {"Content-Type: application/json", auth}, `{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}`, 10)
	testing.expect_value(t, r3.status, 200)
	testing.expect(t, strings.contains(r3.body, `"diri_list_sessions"`), r3.body)
	testing.expect(t, strings.contains(r3.body, `"diri_open_session"`), r3.body)
	mcpx_http_resp_destroy(&r3)

	// JSON-RPC notifications return 202 Accepted with empty body.
	r4 := mcpx_http("POST", url, {"Content-Type: application/json", auth}, `{"jsonrpc":"2.0","method":"notifications/initialized"}`, 10)
	testing.expect_value(t, r4.status, 202)
	mcpx_http_resp_destroy(&r4)

	// Claude and OpenCode injection emit Streamable HTTP config instead of stdio --mcp.
	spec := Mcp_Inject_Spec{
		session_id = "t-http-1",
		sock_path  = sock,
		exe_path   = "/bin/echo",
		inject_dir = dir,
	}
	cl := mcp_inject_env_and_args(.Claude, spec, true)
	defer mcp_inject_result_destroy(&cl)
	cl_bytes, cl_ok := os.read_entire_file_from_path(cl.config_path, context.temp_allocator)
	testing.expect(t, cl_ok == nil, "claude mcp config should exist")
	testing.expect(t, strings.contains(string(cl_bytes), `"type":"http"`), string(cl_bytes))
	testing.expect(t, strings.contains(string(cl_bytes), "/mcp/_diri"), string(cl_bytes))
	testing.expect(t, !strings.contains(string(cl_bytes), `"--mcp"`), string(cl_bytes))

	oc := mcp_inject_env_and_args(.OpenCode, spec, true)
	defer mcp_inject_result_destroy(&oc)
	oc_val := ""
	for e in oc.env_vars {
		if e.key == "OPENCODE_CONFIG_CONTENT" {
			oc_val = e.value
			break
		}
	}
	testing.expect(t, strings.contains(oc_val, `"type":"remote"`), oc_val)
	testing.expect(t, strings.contains(oc_val, "/mcp/_diri"), oc_val)
	testing.expect(t, !strings.contains(oc_val, `"--mcp"`), oc_val)
}

@(test)
test_mcpx_multi_source_imports_and_dedup :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := scratch("multi-imp")
	defer delete(home)
	defer os.remove_all(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.claude/plugins/slack", home))
	_ = os.make_directory_all(fmt.tprintf("%s/.codex", home))
	_ = os.make_directory_all(fmt.tprintf("%s/.cursor", home))
	_ = os.make_directory_all(fmt.tprintf("%s/.config/opencode", home))
	_ = os.make_directory_all(fmt.tprintf("%s/.gemini/antigravity", home))
	_ = os.make_directory_all(fmt.tprintf("%s/proj", home))

	// Claude Code user + project scope
	_ = os.write_entire_file(fmt.tprintf("%s/.claude.json", home), fmt.tprintf(`{{"mcpServers":{{"mobbin":{{"type":"http","url":"https://api.mobbin.com/mcp"}},"uvx-a":{{"command":"uvx","args":["mcp-a"]}}}},"projects":{{"%s/proj":{{"mcpServers":{{"proj-db":{{"command":"npx","args":["-y","db-mcp"]}}}}}}}}}}`, home))
	// Claude plugin with pre-registered OAuth client + callbackPort (like Slack)
	_ = os.write_entire_file(fmt.tprintf("%s/.claude/settings.json", home), `{"enabledPlugins":{"slack@official":true,"off@official":false}}`)
	_ = os.write_entire_file(fmt.tprintf("%s/.claude/plugins/installed_plugins.json", home), fmt.tprintf(`{{"version":2,"plugins":{{"slack@official":[{{"installPath":"%s/.claude/plugins/slack"}}]}}}}`, home))
	_ = os.write_entire_file(fmt.tprintf("%s/.claude/plugins/slack/.mcp.json", home), `{"mcpServers":{"slack":{"type":"http","url":"https://mcp.slack.com/mcp","oauth":{"clientId":"1601185624273.8899143856786","callbackPort":3118}}}}`)
	// Codex: duplicate mobbin + unusable relative bundle + disabled server + distinct server
	_ = os.write_entire_file(fmt.tprintf("%s/.codex/config.toml", home), "[mcp_servers.mobbin]\nurl = \"https://api.mobbin.com/mcp/\"\n[mcp_servers.computer-use]\ncommand = \"./Codex Computer Use.app/Contents/MacOS/Sky\"\n[mcp_servers.turned_off]\nurl = \"https://off.example/mcp\"\nenabled = false\n[mcp_servers.openaiDocs]\nurl = \"https://developers.openai.com/mcp\"\n")
	// Cursor
	_ = os.write_entire_file(fmt.tprintf("%s/.cursor/mcp.json", home), `{"mcpServers":{"cursor-only":{"url":"https://cursor-only.example/mcp"}}}`)
	// OpenCode (local array command + duplicate remote)
	_ = os.write_entire_file(fmt.tprintf("%s/.config/opencode/opencode.json", home), `{"mcp":{"mobbin":{"type":"remote","url":"https://api.mobbin.com/mcp"},"oc-local":{"type":"local","command":["uvx","mcp-b","--flag"],"environment":{"K":"V"}}}}`)
	// Gemini / Antigravity (`serverUrl`)
	_ = os.write_entire_file(fmt.tprintf("%s/.gemini/antigravity/mcp_config.json", home), `{"mcpServers":{"paper":{"serverUrl":"http://127.0.0.1:29979/mcp"}}}`)

	have: Mcpx_Config
	defer mcpx_config_destroy(&have)
	list: [dynamic]Mcpx_Import
	defer mcpx_imports_destroy(&list)
	mcpx_scan_imports(home, &have, &list, fmt.tprintf("%s/proj", home))

	mobbin_count := 0
	found_slack, found_proj, found_openai, found_cursor, found_oc, found_paper := false, false, false, false, false, false
	for m in list {
		if m.name == "mobbin" do mobbin_count += 1
		testing.expect(t, m.name != "computer-use", "unusable relative binary must be skipped")
		testing.expect(t, m.name != "turned_off", "disabled Codex server must be skipped")
		if m.name == "slack" {
			found_slack = true
			testing.expect_value(t, m.from, "Claude plugin")
			testing.expect_value(t, m.client_id, "1601185624273.8899143856786")
			testing.expect_value(t, m.callback_port, 3118)
		}
		if m.name == "proj-db" do found_proj = true
		if m.name == "openaiDocs" do found_openai = true
		if m.name == "cursor-only" do found_cursor = true
		if m.name == "oc-local" {
			found_oc = true
			testing.expect_value(t, m.command, "uvx")
			testing.expect_value(t, len(m.args), 2)
			testing.expect(t, len(m.env) == 1 && m.env[0].key == "K")
		}
		if m.name == "paper" {
			found_paper = true
			testing.expect_value(t, m.url, "http://127.0.0.1:29979/mcp")
		}
	}
	testing.expect_value(t, mobbin_count, 1) // deduplicated across Claude, Codex (trailing slash), and OpenCode
	testing.expect(t, found_slack && found_proj && found_openai && found_cursor && found_oc && found_paper)
}

@(test)
test_mcpx_stdio_path_and_preset_oauth :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Slack preset carries pre-registered client_id + callback_port 3118 (also matched by URL).
	sl, ok := mcpx_preset("slack")
	testing.expect(t, ok && len(sl.client_id) > 0 && sl.callback_port == 3118)
	sl2, ok2 := mcpx_preset_by_url("https://mcp.slack.com/mcp/")
	testing.expect(t, ok2 && sl2.key == "slack" && sl2.callback_port == 3118)

	when ODIN_OS != .Windows {
		home := scratch("path")
		defer delete(home)
		defer os.remove_all(home)
		bin_dir := fmt.tprintf("%s/.local/bin", home)
		_ = os.make_directory_all(bin_dir)
		fake_uvx := fmt.tprintf("%s/fake-uvx-tool", bin_dir)
		_ = os.write_entire_file(fake_uvx, "#!/bin/sh\nexit 0\n")
		_ = os.chmod(fake_uvx, {.Read_User, .Write_User, .Execute_User})
		resolved, full_path := mcpx_stdio_path_and_cmd("fake-uvx-tool", home, "/usr/bin:/bin")
		testing.expect_value(t, resolved, fake_uvx)
		testing.expect(t, strings.contains(full_path, "/opt/homebrew/bin") && strings.contains(full_path, bin_dir), full_path)
	}
}

@(test)
test_mcpx_fixed_port_oauth_flow :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mcpx_test_mu)
	defer sync.mutex_unlock(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	dir := scratch("fixed-cb")
	defer delete(dir)
	defer os.remove_all(dir)

	// Pick a free loopback port, then close it so mcpx_cb_listen binds it cleanly.
	probe_fd := diri_phone_listen(0x7F000001, 0)
	if !testing.expect(t, probe_fd >= 0) do return
	cb_port := int(diri_phone_local_port(probe_fd))
	diri_fd_close(probe_fd)

	// Fake server with NO registration_endpoint (just like Slack) and a pre-registered client_id + fixed callback port.
	fixed_spec := fmt.tprintf("pre-reg-1|http://localhost:%d/callback", cb_port)
	fake, ok := fake_start(t, dir, "--mode", "http", "--oauth", "--fixed-client", fixed_spec)
	defer fake_stop(&fake)
	if !testing.expect(t, ok, "fake fixed-client oauth server didn't start") do return

	mcpx_boot(dir)
	defer mcpx_shutdown()
	d: Daemon
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"FixedSlack","url":"%s/mcp","auth":"oauth","client_id":"pre-reg-1","callback_port":%d}}}}`, fake.base, cb_port))
	id := slug_id("fixedslack")
	url, err := mcpx_oauth_begin(id)
	testing.expect(t, len(err) == 0, err)
	want_redir := fmt.tprintf("redirect_uri=http%%3A%%2F%%2Flocalhost%%3A%d%%2Fcallback", cb_port)
	testing.expect(t, strings.contains(url, want_redir), url)
	testing.expect(t, strings.contains(url, "client_id=pre-reg-1"), url)
	r := mcpx_http("GET", url, nil, "", 20)
	defer mcpx_http_resp_destroy(&r)
	testing.expect(t, strings.contains(r.body, "Signed in"), r.body)
	// Token works through the gateway immediately.
	txt, bad := call("t-agent-1", "fixedslack", "whoami")
	testing.expect(t, !bad && txt == "user-1", txt)
}

// A provider that gives a refresh token only for offline_access: an expired token is renewed without
// a second sign-in, and a client ID saved before Diri asked for it is not used to ask.
@(test)
test_mcpx_sign_in_outlives_its_token :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mcpx_test_mu)
	defer sync.mutex_unlock(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	dir := scratch("offline")
	defer delete(dir)
	defer os.remove_all(dir)
	fake, ok := fake_start(t, dir, "--mode", "http", "--oauth", "--offline")
	defer fake_stop(&fake)
	plain, ok2 := fake_start(t, dir, "--mode", "http", "--oauth", "--offline", "--plain-register")
	defer fake_stop(&plain)
	if !testing.expect(t, ok && ok2, "fake oauth server didn't start") do return

	mcpx_boot(dir)
	defer mcpx_shutdown()
	d: Daemon
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"Lasting","url":"%s/mcp","auth":"oauth"}}}}`, fake.base))
	{ // what an older Diri left: a client registered without naming scopes
		if !testing.expect(t, sync.atomic_load(&g_mcpx.gw.port) != 0 || mcpx_gateway_start_from_thread()) do return
		old, _, rok := mcpx_register(fmt.tprintf("%s/register", fake.base), mcpx_redirect_uri())
		testing.expect(t, rok)
		context.allocator = runtime.heap_allocator()
		sync.mutex_lock(&g_mcpx.mu)
		append(&g_mcpx.secrets.clients, Mcpx_Client{key = strings.clone(mcpx_client_key(fake.base, mcpx_redirect_uri(), "")), client_id = strings.clone(old)})
		sync.mutex_unlock(&g_mcpx.mu)
	}
	if !sign_in(t, &d, "lasting") do return
	txt, bad := call("t-agent-1", "lasting", "whoami")
	testing.expect(t, !bad && txt == "user-1", txt)
	r := mcpx_http("POST", fmt.tprintf("%s/admin/expire-tokens", fake.base), nil, "", 10)
	mcpx_http_resp_destroy(&r)
	txt, bad = call("t-agent-1", "lasting", "whoami")
	testing.expect(t, !bad && txt == "user-1", txt) // user-2 would be a new sign-in

	// Signing in again registers nothing new.
	if !sign_in(t, &d, "lasting") do return
	testing.expect_value(t, json_obj_i64(fake_stats(&fake), "registrations"), 2)

	// A provider that won't register named scopes still signs in, as before.
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"Plain","url":"%s/mcp","auth":"oauth"}}}}`, plain.base))
	if !sign_in(t, &d, "plain") do return
	txt, bad = call("t-agent-1", "plain", "whoami")
	testing.expect(t, !bad && txt == "user-1", txt)
}

@(test)
test_mcpx_offline_scope :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, mcpx_scope_lasting("read write", true), "read write offline_access")
	testing.expect_value(t, mcpx_scope_lasting("read write", false), "read write") // not offered
	testing.expect_value(t, mcpx_scope_lasting("", true), "") // the provider's own default stays
	testing.expect_value(t, mcpx_scope_lasting("read offline_access", true), "read offline_access")
	testing.expect_value(t, mcpx_scope_lasting("offline read", true), "offline read") // Hydra's other name for it
	testing.expect_value(t, mcpx_scope_lasting("offline_files", true), "offline_files offline_access")
}

@(test)
test_mcpx_slash_and_palette :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // tests that draw the whole app draw this palette too
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	saved_pal := g_mcpx_pal
	defer g_mcpx_pal = saved_pal
	g_mcpx_pal = {}

	// Slash menu always offers /mcp even when no agent commands are cached.
	st: Mention_Popup_State
	testing.expect(t, slash_popup_sync(&st, "/mc", 3))
	testing.expect(t, st.open && st.candidate_count >= 1)
	testing.expect_value(t, string(st.candidates[0].handle_buf[:st.candidates[0].handle_len]), "/mcp")

	// Submit interception for /mcp variants.
	app := new(App_State)
	defer free(app)
	testing.expect(t, !mcpx_intercept_submit(app, "hello world"))
	testing.expect(t, !mcpx_intercept_submit(app, "/mcpxyz"))
	testing.expect(t, mcpx_intercept_submit(app, "/mcp"))
	testing.expect(t, mcpx_palette_is_open())
	testing.expect_value(t, field_str(&g_mcpx_pal.field), "")
	mcpx_palette_close(app)
	testing.expect(t, !mcpx_palette_is_open())

	testing.expect(t, mcpx_intercept_submit(app, "/mcp connect slack"))
	testing.expect(t, mcpx_palette_is_open())
	testing.expect_value(t, field_str(&g_mcpx_pal.field), "slack")
	testing.expect_value(t, string(g_mcpx_pal.auto_signin[:g_mcpx_pal.auto_signin_n]), "slack")

	// Palette row building: pasted URL shows Add row; status_words surfaces sign-in errors.
	u: Mcpx_Ui
	defer delete(u.servers)
	defer virtual.arena_destroy(&u.arena)
	defer virtual.arena_destroy(&u.imp_arena)
	field_clear(&g_mcpx_pal.field)
	field_append_text(&g_mcpx_pal.field, "https://mcp.example.com/mcp")
	mcpx_pal_build_rows(&g_mcpx_pal, &u)
	testing.expect(t, g_mcpx_pal.row_count >= 1 && g_mcpx_pal.rows[0].kind == .Add_Raw)

	srv := Mcpx_Ui_Server{enabled = true, auth = "oauth", preset = "slack", status = "sign_in", url = "https://mcp.slack.com/mcp", error = "Finish sign-in in your browser"}
	words, bad := mcpx_ui_status_words(.EN, &srv, 1_800_000_000)
	testing.expect(t, bad && words == "Finish sign-in in your browser", words)

	// Non-preset idle OAuth servers (e.g. imported Mobbin) still offer Sign in and count for "Sign in to all".
	mob := Mcpx_Ui_Server{enabled = true, auth = "oauth", status = "idle", url = "https://api.mobbin.com/mcp"}
	open_srv := Mcpx_Ui_Server{enabled = true, auth = "none", status = "ready", url = "https://developers.openai.com/mcp"}
	testing.expect(t, mcpx_ui_offers_sign_in(&mob))
	testing.expect(t, !mcpx_ui_offers_sign_in(&open_srv))
	append(&u.servers, srv, mob, open_srv)
	testing.expect_value(t, mcpx_ui_pending_signins(&u), 2)

	// `/mcp connect mobbin` waits for `mcpx_imports` instead of dropping auto_signin on `mcpx`.
	saved_ui := g_mcpx_ui
	defer g_mcpx_ui = saved_ui
	g_mcpx_ui = {}
	testing.expect(t, mcpx_intercept_submit(app, "/mcp connect mobbin"))
	mcpx_palette_on_state(app, false)
	testing.expect(t, g_mcpx_pal.auto_signin_n > 0, "should wait for mcpx_imports before giving up on import match")
	mcpx_palette_on_state(app, true)
	testing.expect_value(t, g_mcpx_pal.auto_signin_n, 0)

	// `/mcp connect all` fires immediately without waiting on stale imports.
	testing.expect(t, mcpx_intercept_submit(app, "/mcp connect all"))
	mcpx_palette_on_state(app, false)
	testing.expect_value(t, g_mcpx_pal.auto_signin_n, 0)
	testing.expect_value(t, field_str(&g_mcpx_pal.field), "")
	mcpx_palette_close(app)
}

@(test)
test_mcpx_import_one_daemon_dispatch_and_open_remote :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mcpx_test_mu)
	defer sync.mutex_unlock(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)

	dir := scratch("import-one")
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	// 1. Open (unauthenticated) remote HTTP server + 2. OAuth-protected remote HTTP server.
	open_fake, ok1 := fake_start(t, dir, "--mode", "http")
	defer fake_stop(&open_fake)
	if !testing.expect(t, ok1, "open fake server didn't start") do return

	auth_fake, ok2 := fake_start(t, dir, "--mode", "http", "--oauth")
	defer fake_stop(&auth_fake)
	if !testing.expect(t, ok2, "oauth fake server didn't start") do return

	_ = os.make_directory_all(fmt.tprintf("%s/proj", dir))
	_ = os.write_entire_file(
		fmt.tprintf("%s/proj/.mcp.json", dir),
		fmt.tprintf(`{{"mcpServers":{{"open-docs":{{"type":"http","url":"%s/mcp"}},"gated-api":{{"type":"http","url":"%s/mcp"}}}}}}`, open_fake.base, auth_fake.base),
	)

	mcpx_boot(dir)
	defer mcpx_shutdown()
	d: Daemon

	// Exercise full daemon_handle_client_line dispatch (regression test for daemon.odin switch case).
	// Open remote server connects immediately and flips auth from OAuth -> None.
	daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"mcpx_import_one","name":"open-docs","from":"Project","cwd":"%s/proj"}}`, dir))
	open_ready := false
	for _ in 0 ..< 100 {
		if id := slug_id("open-docs"); len(id) > 0 {
			if up := mcpx_up_find(id); up != nil {
				st, _, tools := mcpx_up_status(up)
				if st == .Ready && tools > 0 {
					if srv, has := mcpx_server_snapshot(id); has && srv.auth == .None {
						open_ready = true
						break
					}
				}
			}
		}
		diri_sleep_ms(50)
	}
	testing.expect(t, open_ready, "open-docs should connect without auth and flip auth to none")

	// OAuth-protected remote server probes 401 and automatically starts OAuth sign-in, leaving open_url + dirty set.
	daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"mcpx_import_one","name":"gated-api","from":"Project","cwd":"%s/proj"}}`, dir))
	got_open_url := ""
	for _ in 0 ..< 100 {
		sync.mutex_lock(&g_mcpx.mu)
		if len(g_mcpx.open_url) > 0 {
			got_open_url = strings.clone(g_mcpx.open_url, context.temp_allocator)
		}
		sync.mutex_unlock(&g_mcpx.mu)
		if len(got_open_url) > 0 do break
		diri_sleep_ms(50)
	}
	testing.expect(t, strings.contains(got_open_url, "/authorize?"), got_open_url)
	testing.expect(t, sync.atomic_load(&g_mcpx.dirty), "expected dirty flag set so daemon tick delivers mcpx_open")
}

@(test)
test_mcpx_single_tab_oauth_chain :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mcpx_test_mu)
	defer sync.mutex_unlock(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)

	dir := scratch("oauth-chain")
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}

	// Pick a free fixed loopback port for the Slack-style server.
	probe_fd := diri_phone_listen(0x7F000001, 0)
	if !testing.expect(t, probe_fd >= 0) do return
	cb_port := int(diri_phone_local_port(probe_fd))
	diri_fd_close(probe_fd)

	// 1. Open HTTP server (no auth), 2. Fixed-port OAuth server (Slack-style), 3. DCR OAuth server (Linear-style).
	open_fake, ok1 := fake_start(t, dir, "--mode", "http")
	defer fake_stop(&open_fake)
	if !testing.expect(t, ok1, "open fake server didn't start") do return

	fixed_spec := fmt.tprintf("chain-fixed-1|http://localhost:%d/callback", cb_port)
	fixed_fake, ok2 := fake_start(t, dir, "--mode", "http", "--oauth", "--fixed-client", fixed_spec)
	defer fake_stop(&fixed_fake)
	if !testing.expect(t, ok2, "fixed-port fake server didn't start") do return

	dcr_fake, ok3 := fake_start(t, dir, "--mode", "http", "--oauth")
	defer fake_stop(&dcr_fake)
	if !testing.expect(t, ok3, "dcr fake server didn't start") do return

	_ = os.make_directory_all(fmt.tprintf("%s/proj", dir))
	_ = os.write_entire_file(
		fmt.tprintf("%s/proj/.mcp.json", dir),
		fmt.tprintf(
			`{{"mcpServers":{{"open-docs":{{"type":"http","url":"%s/mcp"}},"fixed-slack":{{"type":"http","url":"%s/mcp","oauth":{{"clientId":"chain-fixed-1","callbackPort":%d}}}},"dcr-linear":{{"type":"http","url":"%s/mcp"}}}}}}`,
			open_fake.base, fixed_fake.base, cb_port, dcr_fake.base,
		),
	)

	mcpx_boot(dir)
	defer mcpx_shutdown()
	d: Daemon

	// One op imports all 3, connects open-docs without auth, and builds a single-tab chain for the 2 OAuth servers.
	daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"mcpx_connect_all","import":true,"cwd":"%s/proj"}}`, dir))

	first_url := ""
	open_ready := false
	for _ in 0 ..< 160 {
		if id := slug_id("open-docs"); len(id) > 0 {
			if up := mcpx_up_find(id); up != nil {
				st, _, tools := mcpx_up_status(up)
				if st == .Ready && tools > 0 do open_ready = true
			}
		}
		sync.mutex_lock(&g_mcpx.mu)
		if len(g_mcpx.open_url) > 0 && len(first_url) == 0 {
			first_url = strings.clone(g_mcpx.open_url, context.temp_allocator)
		}
		all_settled := g_mcpx.chain.in_flight == 0 && g_mcpx.chain.browser_opened && g_mcpx.chain.total == 2 && len(g_mcpx.chain.queue) == 1
		sync.mutex_unlock(&g_mcpx.mu)
		if open_ready && all_settled && len(first_url) > 0 do break
		diri_sleep_ms(50)
	}
	testing.expect(t, open_ready, "open-docs should connect without browser sign-in")
	testing.expect(t, len(first_url) > 0, "expected single initial open_url")

	// Following the ONE initial URL traverses provider 1 -> callback 1 -> 302 -> provider 2 -> callback 2 -> 200 summary!
	r := mcpx_http("GET", first_url, nil, "", 25)
	defer mcpx_http_resp_destroy(&r)
	testing.expect_value(t, r.status, 200)
	testing.expect(t, strings.contains(r.body, "Connected 2 of 2 servers"), r.body)

	// Both OAuth servers now work immediately through the gateway.
	t1, bad1 := call("t-agent-1", "fixed-slack", "whoami")
	testing.expect(t, !bad1 && t1 == "user-1", t1)
	t2, bad2 := call("t-agent-1", "dcr-linear", "whoami")
	testing.expect(t, !bad2 && t2 == "user-1", t2)
}

@(test)
test_mcpx_failed_stdio_handshake_cleans_up_process_tree :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mcpx_test_mu)
	defer sync.mutex_unlock(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	dir := scratch("stdio-leak")
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	prev_init_ms := g_mcpx_init_ms
	g_mcpx_init_ms = 300
	defer g_mcpx_init_ms = prev_init_ms

	// Wrapper server mimicking uvx/npx: spawns a child inheriting stdout, records pids, and either
	// ignores initialize (timeout) or rejects it with a JSON-RPC error while staying open.
	hang_script := fmt.tprintf("%s/hang_mcp.py", dir)
	_ = os.write_entire_file(hang_script, `import json, os, subprocess, sys, time
mode = sys.argv[1]
log_path = sys.argv[2]
child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
pgid = os.getpgrp() if hasattr(os, "getpgrp") else os.getpid()
with open(log_path, "a") as f:
    f.write(f"{os.getpid()} {pgid} {child.pid}\n")
    f.flush()
if mode == "error":
    line = sys.stdin.readline()
    if line:
        req = json.loads(line)
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": req.get("id", 1), "error": {"code": -32000, "message": "refused"}}) + "\n")
        sys.stdout.flush()
time.sleep(60)
`)
	hang_log := fmt.tprintf("%s/hang.pids", dir)
	err_log := fmt.tprintf("%s/err.pids", dir)

	recorded := make([dynamic]int)
	defer {
		for pid in recorded do if pid > 1 do diri_proc_kill_group(i32(pid))
		delete(recorded)
	}

	parse_rows :: proc(path: string, seen: ^[dynamic]int) -> [][3]int {
		data, err := os.read_entire_file_from_path(path, context.temp_allocator)
		if err != nil do return nil
		rows := make([dynamic][3]int, 0, 4, context.temp_allocator)
		rem := string(data)
		for line in strings.split_lines_iterator(&rem) {
			fields := strings.fields(line, context.temp_allocator)
			if len(fields) != 3 do continue
			p, ok1 := phone_parse_uint(fields[0], 1 << 30)
			g, ok2 := phone_parse_uint(fields[1], 1 << 30)
			c, ok3 := phone_parse_uint(fields[2], 1 << 30)
			if ok1 && ok2 && ok3 {
				append(&rows, [3]int{p, g, c})
				append(seen, p, c)
			}
		}
		return rows[:]
	}

	wait_dead :: proc(pid: int, ms: int) -> bool {
		when ODIN_OS == .Windows {
			return true
		} else {
			for _ in 0 ..< ms / 25 {
				if posix.kill(posix.pid_t(pid), posix.Signal(0)) != .OK do return true
				diri_sleep_ms(25)
			}
			return posix.kill(posix.pid_t(pid), posix.Signal(0)) != .OK
		}
	}

	mcpx_boot(dir)
	defer mcpx_shutdown()
	d: Daemon
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"Hang","command":"python3","args":["%s","timeout","%s"]}}}}`, hang_script, hang_log))
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"Refuse","command":"python3","args":["%s","error","%s"]}}}}`, hang_script, err_log))

	// 1. Handshake timeout repeated twice: neither attempt leaks parent or grandchild.
	up_hang := mcpx_up_for(slug_id("hang"))
	for attempt in 0 ..< 2 {
		e, _ := mcpx_up_ensure(up_hang)
		testing.expect_value(t, e, Mcpx_Err.Timeout)
		sync.mutex_lock(&up_hang.mu)
		pid, in_f := up_hang.pid, up_hang.in_f
		sync.mutex_unlock(&up_hang.mu)
		testing.expect_value(t, pid, 0)
		testing.expect(t, in_f == nil, "stdin pipe should be closed after failed handshake")

		rows := parse_rows(hang_log, &recorded)
		testing.expect_value(t, len(rows), attempt + 1)
		if len(rows) > attempt {
			row := rows[attempt]
			when ODIN_OS != .Windows {
				testing.expect_value(t, row[1], row[0]) // own process group
			}
			testing.expectf(t, wait_dead(row[0], 2000), "timed-out stdio server pid %d still alive/zombie", row[0])
			testing.expectf(t, wait_dead(row[2], 2000), "timed-out stdio grandchild pid %d still alive", row[2])
		}
	}

	// 2. Handshake JSON-RPC error while server stays open: torn down cleanly too.
	up_err := mcpx_up_for(slug_id("refuse"))
	e2, _ := mcpx_up_ensure(up_err)
	testing.expect_value(t, e2, Mcpx_Err.Protocol)
	sync.mutex_lock(&up_err.mu)
	pid2, in_f2 := up_err.pid, up_err.in_f
	sync.mutex_unlock(&up_err.mu)
	testing.expect_value(t, pid2, 0)
	testing.expect(t, in_f2 == nil, "stdin pipe should be closed after protocol error")
	rows2 := parse_rows(err_log, &recorded)
	testing.expect_value(t, len(rows2), 1)
	if len(rows2) == 1 {
		testing.expectf(t, wait_dead(rows2[0][0], 2000), "rejected stdio server pid %d still alive/zombie", rows2[0][0])
		testing.expectf(t, wait_dead(rows2[0][2], 2000), "rejected stdio grandchild pid %d still alive", rows2[0][2])
	}
}

// A local server that says hello and quits (a bad token, a missing file). It may be gone before Diri
// writes it down as ready; left that way, every later call said "Not connected." and nothing restarted it.
@(test)
test_mcpx_server_that_quits_after_hello_is_not_ready :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mcpx_test_mu)
	defer sync.mutex_unlock(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	dir := scratch("quits")
	defer delete(dir)
	script := fmt.tprintf("%s/quits.sh", dir)
	_ = os.write_entire_file(script, `read -r l
id=$(printf '%s' "$l" | sed 's/.*"id":\([0-9]*\).*/\1/')
while [ ! -e "$1" ]; do sleep 0.02; done
printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18","capabilities":{}}}\n' "$id"
`)
	mcpx_boot(dir)
	defer mcpx_shutdown()
	d: Daemon
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"name":"Quits","command":"sh","args":["%s","%s/go"]}}}}`, script, dir))

	Hello :: struct {up: ^Mcpx_Up, err: Mcpx_Err}
	hello := Hello{up = mcpx_up_for(slug_id("quits"))}
	up := hello.up
	seen :: proc(up: ^Mcpx_Up, f: proc(up: ^Mcpx_Up) -> bool) -> bool {
		for _ in 0 ..< 2_000 {
			sync.mutex_lock(&up.mu)
			ok := f(up)
			sync.mutex_unlock(&up.mu)
			if ok do return true
			time.sleep(5 * time.Millisecond)
		}
		return false
	}
	th := thread.create_and_start_with_poly_data(&hello, proc(h: ^Hello) {h.err, _ = mcpx_up_ensure(h.up)})
	testing.expect(t, seen(up, proc(up: ^Mcpx_Up) -> bool {return len(up.pending) == 1}), "hello sent")
	// Hold the line Diri answers hello with, so the server's end is seen first.
	sync.mutex_lock(&up.write_mu)
	_ = os.write_entire_file(fmt.tprintf("%s/go", dir), "")
	testing.expect(t, seen(up, proc(up: ^Mcpx_Up) -> bool {return up.kind == .Unknown && up.pid == 0}), "the server's end is seen")
	sync.mutex_unlock(&up.write_mu)
	thread.join(th)
	thread.destroy(th)

	testing.expect(t, !up.ready, "ready with no server behind it")
	testing.expect_value(t, hello.err, Mcpx_Err.Connect)
	st, err, _ := mcpx_up_status(up)
	testing.expect_value(t, st, Mcpx_Status.Failed)
	testing.expect_value(t, err, "The server closed the connection.")
}

// Peach's live phone opens beside the chat only if the agent is told to open it, in every way a server
// reaches an agent: on its own, behind find_tools, and added by its address. Nobody else hears of it.
@(test)
test_mcpx_peach_note :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p, ok := mcpx_preset("peach")
	testing.expect(t, ok && p.auth == .OAuth)
	q, by_url := mcpx_preset_by_url("https://peachsim.com/connect/")
	testing.expect(t, by_url && q.key == "peach")
	testing.expect_value(t, len(p.agent_note) > 0, HAS_BROWSER)
	testing.expect(t, len(g_mcpx_page.add_item_r) > len(MCPX_PRESETS), "the Add menu has a place for Other")

	sync.mutex_lock(&g_mcpx.mu)
	old := g_mcpx.cfg
	g_mcpx.cfg = {}
	append(&g_mcpx.cfg.servers,
		Mcpx_Server{id = "m1", name = "Linear", slug = "linear", preset = "linear", url = "https://mcp.linear.app/mcp", enabled = true},
		Mcpx_Server{id = "m2", name = "Peach", slug = "peach", preset = "peach", url = p.url, enabled = true},
		Mcpx_Server{id = "m3", name = "Phones", slug = "phones", url = "https://peachsim.com/connect/", enabled = true})
	sync.mutex_unlock(&g_mcpx.mu)
	defer {
		sync.mutex_lock(&g_mcpx.mu)
		delete(g_mcpx.cfg.servers)
		g_mcpx.cfg = old
		sync.mutex_unlock(&g_mcpx.mu)
	}
	notes :: proc(slug: string) -> int {
		_, r := mcpx_rpc("t", slug, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`)
		return strings.count(r, "open it right away with diri_open_browser")
	}
	n := HAS_BROWSER ? 1 : 0
	testing.expect_value(t, notes("linear"), 0)
	testing.expect_value(t, notes("peach"), n)
	testing.expect_value(t, notes("phones"), n)
	testing.expect_value(t, notes(""), n) // find_tools: two accounts, one note
	for &s in g_mcpx.cfg.servers[1:] do s.enabled = false
	testing.expect_value(t, notes(""), 0)
}
