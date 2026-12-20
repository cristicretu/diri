package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "../sysport/posix"

// Every agent in the list can be installed, or says why not, on every system; nothing asks for an administrator.
@(test)
test_host_agents_table_is_complete :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	all := Host_Agents_Seen{tools = {.Npm, .Uv, .Brew}}
	seen: [dynamic]string
	seen.allocator = context.temp_allocator
	unix_urls: [dynamic]string
	unix_urls.allocator = context.temp_allocator
	win_urls: [dynamic]string
	win_urls.allocator = context.temp_allocator
	for i in 0 ..< host_agent_count() {
		m := host_agent_at(i)
		if m == nil do continue
		cli := host_agent_cli(m)
		for c in transmute([]u8)cli do testing.expect(t, (c >= 'a' && c <= 'z') || c == '-', cli)
		for other in seen do testing.expect(t, other != cli, cli)
		append(&seen, cli)
		testing.expect_value(t, host_agent_index(m.id), i)
		all.windows = false
		testing.expect(t, host_agent_no(m, all) == .None, m.id)
		ucmd := remote_install_command(m, false)
		testing.expect(t, strings.contains(ucmd, "DIRI-DONE"), m.id)
		if r, url := host_route(m.install); r == .Script {
			for other in unix_urls do testing.expectf(t, other != url, "%s shares installer URL %s", m.id, url)
			append(&unix_urls, url)
			testing.expect(t, strings.contains(ucmd, fmt.tprintf(`"%s"`, url)), m.id)
		}
		all.windows = true
		no := host_agent_no(m, all)
		testing.expect(t, no == m.win_no && (len(m.win) > 0) == (no == .None), m.id)
		if r, url := host_route(m.win); r == .Script {
			for other in win_urls do testing.expectf(t, other != url, "%s shares Windows installer URL %s", m.id, url)
			append(&win_urls, url)
		}
		for c in ([]string{m.install, m.win}) do testing.expect(t, !strings.contains(c, "sudo") && !strings.contains(c, "RunAs"), m.id)
		testing.expect(t, len(m.login) == 0 || m.login[0] == cli, m.id)
		if no != .None do continue
		cmd := remote_install_command(m, true)
		testing.expectf(t, len(cmd) < 8000, "%s: %d characters", m.id, len(cmd))
		testing.expect(t, !strings.contains(m.win, "\"") && !strings.contains(m.win, "'"), m.id)
	}
	cursor := host_agent_at(host_agent_index("cursor"))
	testing.expect(t, cursor != nil)
	if cursor != nil {
		r, u := host_route(cursor.install)
		testing.expect(t, r == .Script && u == "https://cursor.com/install", cursor.install)
		wr, wu := host_route(cursor.win)
		testing.expect(t, wr == .Script && wu == "https://cursor.com/install?win32=true", cursor.win)
	}
	testing.expect(t, len(host_agents_command(true)) < 8000)
	testing.expect(t, host_agent_synced(host_agent_at(host_agent_index("agy"))) && !host_agent_synced(host_agent_at(host_agent_index("opencode"))))
	for bad in ([]string{"", "Download it", "curl -fsSL http://x.example/i.sh | sh", "curl -fsSL https://x.example/$(id) | sh", "irm https://x.example/a';b | iex", "npm install -g foo;id", "npm install -g 'a'", "npm install -g --flag", "uv tool install $(id)", "brew install a|b"}) {
		r, _ := host_route(bad)
		testing.expect(t, r == .None, bad)
		m := Acp_Agent_Manifest{id = "bad", bins = {"bad"}, install = bad, win = bad}
		testing.expect_value(t, remote_install_command(&m, false), "")
		testing.expect_value(t, remote_install_command(&m, true), "")
	}
}

@(test)
test_host_agents_seen_and_needed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s, ok := host_agents_parse("C:/Users/me/AppData/Roaming/npm/opencode\r\nC:/Users/me/.local/bin/Claude\r\nok\r\n", true)
	testing.expect(t, ok && s.windows && s.tools == {})
	testing.expect(t, s.have == {host_agent_index("claude"), host_agent_index("opencode")})
	no :: proc(s: Host_Agents_Seen, id: string) -> Host_No {return host_agent_no(host_agent_at(host_agent_index(id)), s)}
	testing.expect(t, no(s, "gemini-cli") == .Npm && no(s, "mistral-vibe") == .Uv && no(s, "kiro") == .Admin && no(s, "auggie") == .Wsl && no(s, "codex") == .None)
	s, ok = host_agents_parse("/usr/bin/npm\n/home/me/.local/bin/kimi\nok\n", false)
	testing.expect(t, ok && s.tools == {.Npm} && s.have == {host_agent_index("kimi-code")})
	testing.expect(t, no(s, "gemini-cli") == .None && no(s, "goose") == .Brew && no(s, "kiro") == .None)
	_, ok = host_agents_parse("/usr/bin/npm\n", false) // cut short
	testing.expect(t, !ok)
}

// One at a time per host; what failed stays until it is tried again or read.
@(test)
test_install_queue :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	saved := g_rinstalls
	defer g_rinstalls = saved
	g_rinstalls = make([dynamic]Remote_Install, runtime.heap_allocator())
	defer delete(g_rinstalls)
	put :: proc(agent: int, st: Remote_Install_State) {
		append(&g_rinstalls, Remote_Install{host = strings.clone("no-such-host", runtime.heap_allocator()), agent = agent, state = st})
	}
	put(0, .Running)
	remote_install_start("no-such-host", 1, true)
	remote_install_start("no-such-host", 1, true)
	testing.expect(t, len(g_rinstalls) == 2 && g_rinstalls[1].state == .Waiting)
	note, failed := remote_install_note(.EN, "no-such-host")
	testing.expect(t, note == "Installing Claude Code…" && !failed)
	remote_install_ended("no-such-host", 0, "disk is full")
	note, failed = remote_install_note(.EN, "no-such-host")
	testing.expect(t, note == "Couldn't install Claude Code: disk is full" && failed)
	remote_install_forget_failed("no-such-host")
	testing.expect(t, len(g_rinstalls) == 1 && g_rinstalls[0].agent == 1)
	remote_install_ended("no-such-host", 1, "")
	testing.expect(t, len(g_rinstalls) == 0)
}

@(test)
test_install_result_keeps_the_real_reason :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, remote_install_result("==> Downloading\r\nDIRI-DONE\r\n", "a warning", true), "")
	testing.expect_value(t, remote_install_result("DIRI-ERR Failed to get latest version: no such host\r\n", "", true), "Failed to get latest version: no such host")
	testing.expect_value(t, remote_install_result("", "** WARNING: connection is not using a post-quantum key exchange algorithm.\r\nstep one\n\x1b[31mcurl: (6) Could not resolve host\x1b[0m\n", true), "curl: (6) Could not resolve host")
	testing.expect_value(t, remote_install_result("", "", true), "the connection closed")
	testing.expect_value(t, remote_install_result("", "half way", false), "it took too long")
}

// The line a Linux or macOS host gets, with a curl that hands it an installer of ours.
@(test)
test_install_command_runs_the_installer :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		defer free_all(context.temp_allocator)
		dir := fmt.tprintf("/tmp/diri-install-%d", posix.getpid())
		_ = os.make_directory_all(dir)
		defer os.remove_all(dir)
		curl := fmt.tprintf("%s/curl", dir)
		run :: proc(dir, id: string) -> string {
			errs: string
			out, _, ran := phone_run({"/bin/sh", "-c", strings.concatenate({`SHELL=`, dir, `/shell; export SHELL; `, remote_install_command(host_agent_at(host_agent_index(id)), false)}, context.temp_allocator)}, "", 1 << 16, 20_000, nil, &errs)
			return remote_install_result(out, errs, ran)
		}
		put :: proc(path, body: string) {
			_ = os.write_entire_file(path, transmute([]u8)body)
			posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), posix.S_IRWXU)
		}
		// A login shell that has the test's folder first.
		put(fmt.tprintf("%s/shell", dir), fmt.tprintf("#!/bin/sh\necho \"PATH=%s:/usr/bin:/bin\"\n", dir))
		put(curl, "#!/bin/sh\necho \"$2\" > \"$(dirname \"$0\")/url\"\necho 'echo installing; exit 0' > \"$4\"\n")
		testing.expect_value(t, run(dir, "claude"), "")
		url, _ := os.read_entire_file_from_path(fmt.tprintf("%s/url", dir), context.temp_allocator)
		testing.expect_value(t, string(url), "https://claude.ai/install.sh\n")
		testing.expect_value(t, run(dir, "codex"), "")
		put(curl, "#!/bin/sh\necho 'echo first; echo disk is full >&2; exit 3' > \"$4\"\n")
		testing.expect_value(t, run(dir, "claude"), "disk is full")
		put(curl, "#!/bin/sh\necho 'curl: (6) Could not resolve host: claude.ai' >&2; exit 6\n")
		testing.expect_value(t, run(dir, "claude"), "curl: (6) Could not resolve host: claude.ai")
		put(fmt.tprintf("%s/npm", dir), "#!/bin/sh\necho \"$*\" > \"$(dirname \"$0\")/args\"\n")
		testing.expect_value(t, run(dir, "gemini-cli"), "")
		args, _ := os.read_entire_file_from_path(fmt.tprintf("%s/args", dir), context.temp_allocator)
		testing.expect_value(t, string(args), "install -g @google/gemini-cli\n")
		put(fmt.tprintf("%s/npm", dir), "#!/bin/sh\necho 'npm error EACCES: permission denied' >&2; exit 243\n")
		testing.expect_value(t, run(dir, "gemini-cli"), "npm error EACCES: permission denied")
	}
}
