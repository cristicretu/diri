package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "../sysport/posix"

@(private = "file")
doc_test_mkdir :: proc(path: string) {
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(path, context.temp_allocator))
}

@(private = "file")
doc_test_write_exec :: proc(path, body: string) {
	_ = os.write_entire_file(path, transmute([]u8)body)
	when ODIN_OS != .Windows {
		_ = posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	}
}

@(test)
test_doctor_url_host_port_parser :: proc(t: ^testing.T) {
	h, p, ok := doctor_parse_url_host_port("https://mcp.linear.app/mcp?foo=secret")
	testing.expect(t, ok)
	testing.expect_value(t, h, "mcp.linear.app")
	testing.expect_value(t, p, i32(443))

	h, p, ok = doctor_parse_url_host_port("http://user:supersecret@localhost:8787/rpc")
	testing.expect(t, ok)
	testing.expect_value(t, h, "localhost")
	testing.expect_value(t, p, i32(8787))

	h, p, ok = doctor_parse_url_host_port("http://[::1]:9000/mcp")
	testing.expect(t, ok)
	testing.expect_value(t, h, "::1")
	testing.expect_value(t, p, i32(9000))

	_, _, bad1 := doctor_parse_url_host_port("ftp://example.com")
	testing.expect(t, !bad1)
	_, _, bad2 := doctor_parse_url_host_port("https://example.com:99999")
	testing.expect(t, !bad2)
}

@(test)
test_doctor_checks_aggregation_and_json_output :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	root := fmt.tprintf("%s/diri-doctor-test-%d", len(tmp) > 0 ? tmp : "/tmp", diri_getpid())
	_ = os.remove_all(root)
	doc_test_mkdir(root)
	defer _ = os.remove_all(root)

	home := fmt.tprintf("%s/home", root)
	data := fmt.tprintf("%s/.diri-odin", home)
	bin_dir := fmt.tprintf("%s/bin", root)
	doc_test_mkdir(home)
	doc_test_mkdir(data)
	doc_test_mkdir(bin_dir)

	// Fake agent CLI + fake CUA binary + non-secret auth marker (also verify secret is never leaked!).
	doc_test_write_exec(fmt.tprintf("%s/claude", bin_dir), "#!/bin/sh\necho '2.1.4 (Claude Code)'\n")
	cua_bin := fmt.tprintf("%s/diri-cua", bin_dir)
	doc_test_write_exec(cua_bin, "#!/bin/sh\nexit 0\n")
	claude_json := `{"oauthAccount":{"emailAddress":"dev@example.com","accessToken":"sk-ant-DO-NOT-LEAK-TOKEN"}}`
	_ = os.write_entire_file(fmt.tprintf("%s/.claude.json", home), transmute([]u8)claude_json)

	// Configure 1 valid local MCP server + 1 valid remote MCP server.
	doc_test_write_exec(fmt.tprintf("%s/fake-mcp", bin_dir), "#!/bin/sh\nexit 0\n")
	mcp_json := `{"version":1,"servers":[` +
		`{"id":"m1","name":"Local MCP","slug":"local-mcp","command":"fake-mcp","enabled":true},` +
		`{"id":"m2","name":"Remote MCP","slug":"remote-mcp","url":"https://mcp.example.com/mcp","enabled":true}` +
		`]}`
	_ = os.write_entire_file(fmt.tprintf("%s/mcp-servers.json", data), transmute([]u8)mcp_json)

	// Create pasted-images, logs, and worktrees (1 valid active, 1 orphaned, 1 broken, 1 missing in state).
	img_dir := fmt.tprintf("%s/pasted-images", data)
	doc_test_mkdir(img_dir)
	_ = os.write_entire_file(fmt.tprintf("%s/shot.png", img_dir), "PNGDATA12345")
	_ = os.write_entire_file(fmt.tprintf("%s/daemon.log", data), "log line 1\n")

	wt_dir := fmt.tprintf("%s/worktrees", data)
	doc_test_mkdir(wt_dir)
	real_gitdir := fmt.tprintf("%s/real-gitdir", root)
	doc_test_mkdir(real_gitdir)
	wt_active := fmt.tprintf("%s/app-active", wt_dir)
	wt_orphan := fmt.tprintf("%s/app-orphan", wt_dir)
	wt_broken := fmt.tprintf("%s/app-broken", wt_dir)
	wt_missing := fmt.tprintf("%s/app-missing", wt_dir)
	doc_test_mkdir(wt_active)
	doc_test_mkdir(wt_orphan)
	doc_test_mkdir(wt_broken)
	_ = os.write_entire_file(fmt.tprintf("%s/.git", wt_active), transmute([]u8)fmt.tprintf("gitdir: %s\n", real_gitdir))
	_ = os.write_entire_file(fmt.tprintf("%s/.git", wt_orphan), transmute([]u8)fmt.tprintf("gitdir: %s\n", real_gitdir))
	_ = os.write_entire_file(fmt.tprintf("%s/.git", wt_broken), "gitdir: /nonexistent/path/to/gitdir\n")

	state_path := fmt.tprintf("%s/state.json", data)
	state_json := fmt.tprintf(`{{"version":1,"threads":[{{"id":"t1","cwd":"%s","archived":false}},{{"id":"t2","cwd":"%s","archived":false}}]}}`, wt_active, wt_missing)
	_ = os.write_entire_file(state_path, transmute([]u8)state_json)

	fake_probe :: proc(host: string, port: i32, timeout_ms: i32) -> bool {
		_ = timeout_ms
		return host == "mcp.example.com" && port == 443
	}
	fake_env_none :: proc(key: string) -> bool {
		_ = key
		return false
	}

	env := Doctor_Env{
		home_dir       = home,
		data_dir       = data,
		sock_path      = fmt.tprintf("%s/daemon.sock", data), // no daemon listening here -> Fail
		state_path     = state_path,
		expected_build = "test-build",
		search_dirs    = {bin_dir},
		cua_override   = cua_bin,
		tcp_probe_fn   = fake_probe,
		env_has_fn     = fake_env_none,
	}

	rep := doctor_run(&env)
	defer doctor_report_destroy(&rep)

	// Daemon is not running -> exit_code 1, ok == false.
	testing.expect(t, !rep.ok)
	testing.expect_value(t, rep.exit_code, 1)
	testing.expect_value(t, len(rep.checks), 6)
	testing.expect_value(t, rep.checks[0].status, Doctor_Status.Fail) // daemon
	testing.expect_value(t, rep.checks[1].status, Doctor_Status.Ok)   // agents (claude installed + signed in)
	testing.expect_value(t, rep.checks[2].status, Doctor_Status.Ok)   // mcp (local + reachable remote)
	testing.expect_value(t, rep.checks[3].status, Doctor_Status.Ok)   // cua
	testing.expect_value(t, rep.checks[4].status, Doctor_Status.Warn) // worktrees (1 active, 1 orphaned, 1 broken, 1 missing)
	testing.expect_value(t, rep.checks[5].status, Doctor_Status.Ok)   // storage

	txt := doctor_format_text(&rep, context.temp_allocator)
	js := doctor_format_json(&rep, context.temp_allocator)
	testing.expect(t, !strings.contains(txt, "DO-NOT-LEAK"), "text output must never leak tokens")
	testing.expect(t, !strings.contains(js, "DO-NOT-LEAK"), "JSON output must never leak tokens")
	testing.expect(t, strings.contains(txt, "1 active, 1 orphaned, 1 broken, 1 missing"), txt)
	testing.expect(t, strings.contains(txt, "Fix:"), "actionable fix printed")

	// Validate JSON parses cleanly and carries expected top-level fields.
	parsed, perr := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	testing.expect_value(t, perr, json.Error.None)
	ro := parsed.(json.Object)
	testing.expect_value(t, json_obj_bool(ro, "ok", true), false)
	testing.expect_value(t, json_obj_int(ro, "exit_code", 0), 1)
	checks_arr, has_arr := ro["checks"].(json.Array)
	testing.expect(t, has_arr && len(checks_arr) == 6)

	// Healthy summary aggregation test: all Ok -> exit_code 0.
	healthy := Doctor_Report{checks = make([dynamic]Doctor_Check, 0, 2)}
	defer doctor_report_destroy(&healthy)
	append(&healthy.checks, Doctor_Check{id = strings.clone("a"), name = strings.clone("A"), status = .Ok, summary = strings.clone("good")})
	append(&healthy.checks, Doctor_Check{id = strings.clone("b"), name = strings.clone("B"), status = .Warn, summary = strings.clone("minor"), fix = strings.clone("optional")})
	doctor_report_finalize(&healthy)
	testing.expect(t, healthy.ok)
	testing.expect_value(t, healthy.exit_code, 0)
	testing.expect_value(t, healthy.ok_count, 1)
	testing.expect_value(t, healthy.warn_count, 1)
	testing.expect_value(t, healthy.fail_count, 0)
}

@(test)
test_doctor_missing_agents_and_broken_mcp_fail :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	root := fmt.tprintf("%s/diri-doctor-fail-%d", len(tmp) > 0 ? tmp : "/tmp", diri_getpid())
	_ = os.remove_all(root)
	doc_test_mkdir(root)
	defer _ = os.remove_all(root)

	empty_bin := fmt.tprintf("%s/empty-bin", root)
	doc_test_mkdir(empty_bin)
	mcp_json := `{"version":1,"servers":[{"id":"m1","name":"Missing","slug":"missing","command":"definitely-not-installed-xyz","enabled":true}]}`
	_ = os.write_entire_file(fmt.tprintf("%s/mcp-servers.json", root), transmute([]u8)mcp_json)

	env := Doctor_Env{
		home_dir          = root,
		data_dir          = root,
		sock_path         = fmt.tprintf("%s/daemon.sock", root),
		state_path        = fmt.tprintf("%s/state.json", root),
		search_dirs       = {empty_bin},
		cua_override      = "-",
		skip_network      = true,
		skip_version_exec = true,
	}

	ac := doctor_check_agents(&env)
	defer doctor_check_destroy(&ac)
	testing.expect_value(t, ac.status, Doctor_Status.Fail)
	testing.expect(t, len(ac.fix) > 0)

	mc := doctor_check_mcp(&env)
	defer doctor_check_destroy(&mc)
	testing.expect_value(t, mc.status, Doctor_Status.Fail)
	testing.expect(t, strings.contains(mc.fix, "definitely-not-installed-xyz"))

	cc := doctor_check_cua(&env)
	defer doctor_check_destroy(&cc)
	testing.expect_value(t, cc.status, Doctor_Status.Warn)
}
