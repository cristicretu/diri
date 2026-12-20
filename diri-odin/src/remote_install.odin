package diri

// Agents on a host, from here. The list is acp_catalog.odin's, with the four in HOST_AGENTS before it:
// each entry has the command its maker gives for macOS and Linux, and the one for Windows. Only what
// installs for one user without an administrator is run; the others say why not.
//
// Each runs over an ssh of its own, one at a time per host. When one is done the helper is asked to
// look again; the link and its sessions stay up. Signing in follows the host's accounts where Diri has
// them (remote_auth.odin); for the others their own sign-in opens in a terminal there.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"

// Those Diri runs by itself on this computer, so the catalog doesn't have them, and Amp's own command.
@(private = "file")
HOST_AGENTS := [?]Acp_Agent_Manifest{
	{id = "claude", name = "Claude Code", bins = {"claude"}, logo = .Claude, install = "curl -fsSL https://claude.ai/install.sh | bash", win = "irm https://claude.ai/install.ps1 | iex"},
	{id = "codex", name = "Codex", bins = {"codex"}, logo = .Codex, install = "curl -fsSL https://chatgpt.com/codex/install.sh | sh", win = "irm https://chatgpt.com/codex/install.ps1 | iex"},
	{id = "agy", name = "Antigravity", bins = {"agy"}, logo = .Gemini, install = "curl -fsSL https://antigravity.google/cli/install.sh | bash", win = "irm https://antigravity.google/cli/install.ps1 | iex"},
	{id = "amp", name = "Amp", bins = {"amp"}, logo = .Amp, install = "curl -fsSL https://ampcode.com/install.sh | bash", win = "irm https://ampcode.com/install.ps1 | iex", login = {"amp", "login"}},
}

Host_Agent_Set :: bit_set[0 ..< 64; u64]

// By place in the list: that is how the sets above mean them.
host_agent_at :: proc(i: int) -> ^Acp_Agent_Manifest {
	if i < 0 do return nil
	if i < len(HOST_AGENTS) do return &HOST_AGENTS[i]
	k := i - len(HOST_AGENTS)
	return k < len(ACP_AGENTS) && ACP_AGENTS[k].host != "-" ? &ACP_AGENTS[k] : nil
}

host_agent_count :: proc() -> int {
	return len(HOST_AGENTS) + len(ACP_AGENTS)
}

host_agent_index :: proc(id: string) -> int {
	for i in 0 ..< host_agent_count() do if m := host_agent_at(i); m != nil && m.id == id do return i
	return -1
}

host_agent_cli :: proc(m: ^Acp_Agent_Manifest) -> string {
	return len(m.host) > 0 ? m.host : m.bins[0]
}

@(private = "file")
Host_Agent_Meta :: struct {
	kind:       Tui_Agent_Kind,
	synced:     bool,
	unix_route: Host_Route,
	win_route:  Host_Route,
}

@(private = "file")
g_host_agent_meta: [64]Host_Agent_Meta
@(private = "file")
g_host_agent_meta_once: sync.Once

@(private = "file")
host_agent_meta_init :: proc() {
	n := min(host_agent_count(), len(g_host_agent_meta))
	for i in 0 ..< n {
		m := host_agent_at(i)
		if m == nil do continue
		cli := host_agent_cli(m)
		kind := Tui_Agent_Kind.Generic
		for k in Tui_Agent_Kind do if string(term_manifest_binary(k)) == cli {
			kind = k
			break
		}
		synced := false
		#partial switch kind {
		case .Claude, .Codex, .Antigravity, .Grok: synced = true
		}
		ur, _ := host_route(m.install)
		wr, _ := host_route(m.win)
		g_host_agent_meta[i] = {kind = kind, synced = synced, unix_route = ur, win_route = wr}
	}
}

@(private = "file")
host_agent_static_idx :: proc(m: ^Acp_Agent_Manifest) -> int {
	p := uintptr(m)
	h0 := uintptr(&HOST_AGENTS[0])
	h1 := h0 + uintptr(len(HOST_AGENTS)) * size_of(Acp_Agent_Manifest)
	if p >= h0 && p < h1 && (p - h0) % size_of(Acp_Agent_Manifest) == 0 {
		return int((p - h0) / size_of(Acp_Agent_Manifest))
	}
	a0 := uintptr(&ACP_AGENTS[0])
	a1 := a0 + uintptr(len(ACP_AGENTS)) * size_of(Acp_Agent_Manifest)
	if p >= a0 && p < a1 && (p - a0) % size_of(Acp_Agent_Manifest) == 0 {
		return len(HOST_AGENTS) + int((p - a0) / size_of(Acp_Agent_Manifest))
	}
	return -1
}

// How a terminal knows it, for its icon and its account.
host_agent_kind :: proc(m: ^Acp_Agent_Manifest) -> Tui_Agent_Kind {
	if idx := host_agent_static_idx(m); idx >= 0 && idx < len(g_host_agent_meta) {
		sync.once_do(&g_host_agent_meta_once, host_agent_meta_init)
		return g_host_agent_meta[idx].kind
	}
	for k in Tui_Agent_Kind do if string(term_manifest_binary(k)) == host_agent_cli(m) do return k
	return .Generic
}

// Diri sends the host this computer's sign-in, or the account chosen for it.
host_agent_synced :: proc(m: ^Acp_Agent_Manifest) -> bool {
	if idx := host_agent_static_idx(m); idx >= 0 && idx < len(g_host_agent_meta) {
		sync.once_do(&g_host_agent_meta_once, host_agent_meta_init)
		return g_host_agent_meta[idx].synced
	}
	#partial switch host_agent_kind(m) {
	case .Claude, .Codex, .Antigravity, .Grok: return true
	}
	return false
}

// ── What a host has, and what can be put there ───────────────────────────────

Host_Tool :: enum u8 {Npm, Uv, Brew}

Host_Agents_Seen :: struct {
	have:    Host_Agent_Set,
	tools:   bit_set[Host_Tool; u8],
	windows: bool,
}

// Prints where each of $1 is, with the login shell's PATH, as an agent started there gets it, then "ok".
REMOTE_AGENTS_SCRIPT :: HOST_PATH + `for b in $1; do command -v "$b"; done; echo ok`
@(private = "file")
HOST_PATH :: `p=$("${SHELL:-/bin/sh}" -lc "command env" 2>/dev/null | sed -n "s/^PATH=//p" | tail -1); PATH="$p:$HOME/.local/bin:$PATH"; export PATH; `

@(private = "file")
TOOL_CLI := [Host_Tool]string{.Npm = "npm", .Uv = "uv", .Brew = "brew"}

host_agents_command :: proc(windows: bool) -> string {
	names := make([dynamic]string, 0, 64, context.temp_allocator)
	for n in TOOL_CLI do append(&names, n)
	for i in 0 ..< host_agent_count() do if m := host_agent_at(i); m != nil do append(&names, host_agent_cli(m))
	if windows do return remote_windows_command(remote_windows_agents_script(names[:]))
	return fmt.tprintf(`exec /bin/sh -c '%s' sh '%s'`, REMOTE_AGENTS_SCRIPT, strings.join(names[:], " ", context.temp_allocator))
}

host_agents_parse :: proc(out: string, windows: bool) -> (seen: Host_Agents_Seen, ok: bool) {
	seen.windows = windows
	rest := out
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if line == "ok" {
			ok = true
			break
		}
		base := line[strings.last_index_byte(line, '/') + 1:]
		for n, t in TOOL_CLI do if strings.equal_fold(n, base) do seen.tools += {t}
		for i in 0 ..< host_agent_count() do if m := host_agent_at(i); m != nil && strings.equal_fold(host_agent_cli(m), base) do seen.have += {i}
	}
	return
}

// Background thread.
remote_host_agents :: proc(host: string, windows: bool) -> (seen: Host_Agents_Seen, err: string) {
	if !remote_valid_target(host) do return {}, "invalid host name"
	errs: string
	out, _, ran := phone_run(remote_ssh_argv(host, host_agents_command(windows)), "", 1 << 18, 40_000, nil, &errs)
	ok: bool
	seen, ok = host_agents_parse(out, windows)
	if !ok do err = ran ? remote_install_result("", errs, true) : "it took too long"
	return
}

Host_Route :: enum u8 {None, Script, Npm, Uv, Brew}

// What kind of command it is. `arg`: the script's address, or the package.
host_route :: proc(command: string) -> (r: Host_Route, arg: string) {
	w := strings.fields(command, context.temp_allocator)
	url :: proc(s: string) -> bool {
		if !strings.has_prefix(s, "https://") do return false
		for c in transmute([]u8)s do if strings.index_byte("'\"`$;&|<>()\\", c) >= 0 || c <= ' ' do return false
		return true
	}
	pkg :: proc(s: string) -> bool {
		if len(s) == 0 || s[0] == '-' do return false
		for c in transmute([]u8)s {
			switch c {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '@', '.', '_', '/', '-':
			case: return false
			}
		}
		return true
	}
	switch {
	case len(w) == 5 && w[0] == "curl" && w[1] == "-fsSL" && w[3] == "|" && (w[4] == "sh" || w[4] == "bash") && url(w[2]): return .Script, w[2]
	case len(w) == 4 && w[0] == "irm" && w[2] == "|" && w[3] == "iex" && url(w[1]): return .Script, w[1]
	case len(w) == 4 && w[0] == "npm" && w[1] == "install" && w[2] == "-g" && pkg(w[3]): return .Npm, w[3]
	case len(w) == 4 && w[0] == "uv" && w[1] == "tool" && w[2] == "install" && pkg(w[3]): return .Uv, w[3]
	case len(w) == 3 && w[0] == "brew" && w[1] == "install" && pkg(w[2]): return .Brew, w[2]
	}
	return .None, ""
}

// Why it can't be installed there from here; .None = it can.
host_agent_no :: proc(m: ^Acp_Agent_Manifest, s: Host_Agents_Seen) -> Host_No {
	if s.windows && m.win_no != .None do return m.win_no
	r: Host_Route
	if idx := host_agent_static_idx(m); idx >= 0 && idx < len(g_host_agent_meta) {
		sync.once_do(&g_host_agent_meta_once, host_agent_meta_init)
		r = s.windows ? g_host_agent_meta[idx].win_route : g_host_agent_meta[idx].unix_route
	} else {
		r, _ = host_route(s.windows ? m.win : m.install)
	}
	switch r {
	case .None:   return .Route
	case .Script: return .None
	case .Npm:    return .Npm in s.tools ? .None : .Npm
	case .Uv:     return .Uv in s.tools ? .None : .Uv
	case .Brew:   return .Brew in s.tools ? .None : .Brew
	}
	return .Route
}

// ── Installing ───────────────────────────────────────────────────────────────

REMOTE_INSTALL_MS :: 15 * 60_000 // a few hundred MB on a slow line

Remote_Install_State :: enum u8 {Waiting, Running, Failed}

Remote_Install :: struct {
	host:    string, // heap
	agent:   int,
	windows: bool,
	state:   Remote_Install_State,
	err:     string, // heap
}

g_rinstalls: [dynamic]Remote_Install // main thread; a failed one until it is tried again

remote_install_find :: proc(host: string, agent: int) -> ^Remote_Install {
	for &j in g_rinstalls do if j.agent == agent && j.host == host do return &j
	return nil
}

// What the host's row says about it: the one under way, or else the one that failed.
remote_install_note :: proc(loc: Locale, host: string) -> (text: string, failed: bool) {
	for &j in g_rinstalls {
		if j.host != host do continue
		if j.state == .Running do return fmt.tprintf(rstr(loc, .Installing), host_agent_at(j.agent).name), false
		if j.state == .Failed do text, failed = remote_install_failure(loc, &j), true
	}
	return
}

remote_install_failure :: proc(loc: Locale, j: ^Remote_Install) -> string {
	return fmt.tprintf(rstr(loc, .Install_Failed), host_agent_at(j.agent).name, j.err)
}

@(private = "file")
forget :: proc(host: string, agent: int) {
	for j, i in g_rinstalls {
		if j.agent != agent || j.host != host do continue
		delete(j.host, runtime.heap_allocator())
		delete(j.err, runtime.heap_allocator())
		ordered_remove(&g_rinstalls, i)
		return
	}
}

remote_install_forget_failed :: proc(host: string) {
	for i := len(g_rinstalls) - 1; i >= 0; i -= 1 do if g_rinstalls[i].host == host && g_rinstalls[i].state == .Failed do forget(host, g_rinstalls[i].agent)
}

@(private = "file")
Job :: struct {
	host:    string,
	agent:   int,
	windows: bool,
	err:     string, // "" = installed
}

remote_install_start :: proc(host: string, agent: int, windows: bool) {
	if host_agent_at(agent) == nil do return
	if j := remote_install_find(host, agent); j != nil && j.state != .Failed do return
	forget(host, agent)
	if g_rinstalls.allocator.procedure == nil do g_rinstalls.allocator = runtime.heap_allocator()
	append(&g_rinstalls, Remote_Install{host = strings.clone(host, runtime.heap_allocator()), agent = agent, windows = windows})
	next(host)
}

@(private = "file")
next :: proc(host: string) {
	for j in g_rinstalls do if j.host == host && j.state == .Running do return
	for &r in g_rinstalls {
		if r.host != host || r.state != .Waiting do continue
		r.state = .Running
		j := new(Job, runtime.heap_allocator())
		j^ = {strings.clone(host, runtime.heap_allocator()), r.agent, r.windows, ""}
		diri_os_dispatch_async_bg(install_work, install_done, j)
		return
	}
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
	remote_install_ended(j.host, j.agent, j.err)
	next(j.host)
	diri_os_request_render()
}

remote_install_ended :: proc(host: string, agent: int, err: string) {
	if len(err) > 0 {
		if r := remote_install_find(host, agent); r != nil {
			r.state = .Failed
			r.err = strings.clone(err, runtime.heap_allocator())
		}
		return
	}
	forget(host, agent)
	remote_pick_installed(host, agent) // remote_pick.odin
	remote_look_again(remote_host_conn(host))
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
remote_install_run :: proc(host: string, agent: int, windows: bool) -> string {
	if !remote_valid_target(host) do return "invalid host name"
	cmd := remote_install_command(host_agent_at(agent), windows)
	if len(cmd) == 0 do return "no installer for that system"
	errs: string
	out, _, ran := phone_run(remote_ssh_argv(host, cmd), "", 1 << 20, REMOTE_INSTALL_MS, nil, &errs)
	return remote_install_result(out, errs, ran)
}

remote_install_command :: proc(m: ^Acp_Agent_Manifest, windows: bool) -> string {
	if m == nil do return ""
	if windows {
		route, _ := host_route(m.win)
		if route == .None do return ""
		return remote_windows_command(remote_windows_agent_install_script(m.win, host_agent_cli(m)))
	}
	route, arg := host_route(m.install)
	switch route {
	case .Script: return fmt.tprintf(`exec /bin/sh -c '%sf=$(mktemp) || exit 1; curl -fsSL "%s" -o "$f" && CODEX_NON_INTERACTIVE=1 CONFIGURE=false %s "$f" </dev/null >&2 && echo DIRI-DONE; r=$?; rm -f "$f"; exit $r'`, HOST_PATH, arg, strings.has_suffix(m.install, "| sh") ? "sh" : "bash")
	case .Npm:    return fmt.tprintf(`exec /bin/sh -c '%snpm install -g %s </dev/null >&2 && echo DIRI-DONE'`, HOST_PATH, arg)
	case .Uv:     return fmt.tprintf(`exec /bin/sh -c '%suv tool install %s </dev/null >&2 && echo DIRI-DONE'`, HOST_PATH, arg)
	case .Brew:   return fmt.tprintf(`exec /bin/sh -c '%sbrew install %s </dev/null >&2 && echo DIRI-DONE'`, HOST_PATH, arg)
	case .None:   return ""
	}
	return ""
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
