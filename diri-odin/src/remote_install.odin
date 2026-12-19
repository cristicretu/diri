package diri

// Installs an agent on a connected host: the vendor's own installer, for that user only, over an ssh
// of its own. Offered on the host's row when it has no agent, and on its setup page for each one that
// is missing. When it is done the helper is asked to look again; the link and its sessions stay up.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"

Remote_Agent :: enum u8 {
	Claude,
	Codex,
}

Remote_Agent_Installer :: struct {
	name:    string, // the product's
	cli:     string, // as the helper reports it
	win_url: string, // PowerShell
	win_exe: string, // where it ends up, under the user folder
	url:     string, // Linux and macOS
	shell:   string, // that runs it
}

@(rodata)
REMOTE_INSTALLERS := [Remote_Agent]Remote_Agent_Installer{
	.Claude = {"Claude Code", "claude", "https://claude.ai/install.ps1", `.local\bin\claude.exe`, "https://claude.ai/install.sh", "bash"},
	.Codex  = {"Codex", "codex", "https://chatgpt.com/codex/install.ps1", `AppData\Local\Programs\OpenAI\Codex\bin\codex.exe`, "https://chatgpt.com/codex/install.sh", "sh"},
}

REMOTE_INSTALL_MS :: 15 * 60_000 // a few hundred MB on a slow line

Remote_Install :: struct {
	host:   string, // heap
	agent:  Remote_Agent,
	failed: bool,
	err:    string, // heap
}

g_rinstalls: [dynamic]Remote_Install // main thread; running, or failed and not tried again

// The helper has looked, and this agent isn't there.
remote_agent_missing :: proc(s: Remote_Stats, a: Remote_Agent) -> bool {
	if !s.have || !s.h.agents_ready do return false
	rest := s.h.agents
	for line in strings.split_lines_iterator(&rest) {
		name, _, _ := strings.partition(strings.trim_space(line), " ")
		if name == REMOTE_INSTALLERS[a].cli do return false
	}
	return true
}

remote_install_find :: proc(host: string, a: Remote_Agent) -> ^Remote_Install {
	for &j in g_rinstalls do if j.agent == a && j.host == host do return &j
	return nil
}

// What the host's row says about it: the one under way, or else the one that failed.
remote_install_note :: proc(loc: Locale, host: string, s: Remote_Stats) -> (text: string, failed: bool) {
	for &j in g_rinstalls {
		if j.host != host do continue
		if !j.failed do return fmt.tprintf(rstr(loc, .Installing), REMOTE_INSTALLERS[j.agent].name), false
		if s.have && s.h.agents_ready && !remote_agent_missing(s, j.agent) do continue // there by now
		text, failed = remote_install_failure(loc, &j), true
	}
	return
}

remote_install_failure :: proc(loc: Locale, j: ^Remote_Install) -> string {
	return fmt.tprintf(rstr(loc, .Install_Failed), REMOTE_INSTALLERS[j.agent].name, j.err)
}

@(private = "file")
forget :: proc(host: string, a: Remote_Agent) {
	for j, i in g_rinstalls {
		if j.agent != a || j.host != host do continue
		delete(j.host, runtime.heap_allocator())
		delete(j.err, runtime.heap_allocator())
		ordered_remove(&g_rinstalls, i)
		return
	}
}

@(private = "file")
Job :: struct {
	host:    string,
	agent:   Remote_Agent,
	windows: bool,
	err:     string, // "" = installed
}

remote_install_start :: proc(host: string, a: Remote_Agent) {
	cn := remote_host_conn(host)
	if cn == nil || remote_conn_state(cn) != .Online do return
	if j := remote_install_find(host, a); j != nil && !j.failed do return
	forget(host, a)
	if g_rinstalls.allocator.procedure == nil do g_rinstalls.allocator = runtime.heap_allocator()
	append(&g_rinstalls, Remote_Install{host = strings.clone(host, runtime.heap_allocator()), agent = a})
	j := new(Job, runtime.heap_allocator())
	j^ = {strings.clone(host, runtime.heap_allocator()), a, remote_conn_is_windows(cn), ""}
	diri_os_dispatch_async_bg(install_work, install_done, j)
}

@(private = "file")
install_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Job)(p)
	j.err = strings.clone(remote_install_run(j.host, j.agent, j.windows))
	free_all(context.temp_allocator)
}

@(private = "file")
install_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Job)(p)
	defer {
		delete(j.host)
		delete(j.err)
		free(j)
	}
	if len(j.err) > 0 {
		if r := remote_install_find(j.host, j.agent); r != nil {
			r.failed = true
			r.err = strings.clone(j.err)
		}
	} else {
		forget(j.host, j.agent)
		remote_look_again(remote_host_conn(j.host))
	}
	diri_os_request_render()
}

// The helper looks for agents once per connection unless it is asked again.
remote_look_again :: proc(cn: ^Remote_Conn) {
	if cn == nil do return
	sync.mutex_lock(&cn.mu)
	cn.stats.h.agents_ready = false // what is known is out of date
	sync.mutex_unlock(&cn.mu)
	sync.atomic_store(&cn.look_again, true)
	remote_conn_push(cn, Remote_Cmd{kind = .Stats})
	remote_conn_wake(cn)
}

// Background thread. "" = it is installed; else why not, in the installer's own words where it has any.
remote_install_run :: proc(host: string, a: Remote_Agent, windows: bool) -> string {
	if !remote_valid_target(host) do return "invalid host name"
	errs: string
	out, _, ran := phone_run(remote_ssh_argv(host, remote_install_command(a, windows)), "", 1 << 20, REMOTE_INSTALL_MS, nil, &errs)
	return remote_install_result(out, errs, ran)
}

remote_install_command :: proc(a: Remote_Agent, windows: bool) -> string {
	it := REMOTE_INSTALLERS[a]
	if windows do return remote_windows_command(remote_windows_agent_install_script(it.win_url, it.win_exe))
	return fmt.tprintf(`exec /bin/sh -c 'f=$(mktemp) || exit 1; curl -fsSL %s -o "$f" && CODEX_NON_INTERACTIVE=1 %s "$f" </dev/null >&2 && echo DIRI-DONE; r=$?; rm -f "$f"; exit $r'`, it.url, it.shell)
}

remote_install_result :: proc(out, errs: string, ran: bool) -> string {
	rest := out
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if line == "DIRI-DONE" do return ""
		if strings.has_prefix(line, "DIRI-ERR ") do return line[len("DIRI-ERR "):]
	}
	if !ran do return "it took too long"
	// The last thing it said, without a terminal's colours.
	words := remote_ssh_words(errs)
	last := words[strings.last_index_byte(words, '\n') + 1:]
	sb := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(last); i += 1 {
		if last[i] == 0x1b {
			for i < len(last) && !((last[i] >= 'a' && last[i] <= 'z') || (last[i] >= 'A' && last[i] <= 'Z')) do i += 1
			continue
		}
		if last[i] >= ' ' do strings.write_byte(&sb, last[i])
	}
	said := strings.trim_space(strings.to_string(sb))
	return len(said) > 0 ? said : "the connection closed"
}
