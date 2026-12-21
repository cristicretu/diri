package diri

// Agents Diri can chat with over the Agent Client Protocol (acp_driver.odin).
//
// One manifest per agent: the executable names to look for, the argv that starts its ACP server
// on stdio, an install hint, and a logo. Commands come from the official ACP registry
// (cdn.agentclientprotocol.com/registry/v1/latest/registry.json, read 2026-12-08) plus
// flags verified live (Grok's --no-auto-update / --no-leader).
//
// Claude Code, Codex, Gemini via agy, and Grok Build (unified `grok` / legacy `cursor-agent`)
// keep their native drivers. Their ACP adapters (claude-agent-acp, codex-acp) are separate entries
// that show only when the adapter is installed.
//
// Detection only stats files: no process is spawned per probe. The model ID of an agent is
// "acp:<id>", so a thread's model_id alone says which agent runs it.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

ACP_MODEL_PREFIX :: "acp:"

Acp_Agent_Manifest :: struct {
	id:      string,   // registry id; the model ID is ACP_MODEL_PREFIX + id
	name:    string,
	bins:    []string, // executable names, the first one found wins
	args:    []string, // argv after the executable that starts the ACP server on stdio
	install: string,   // how to install it, shown when the executable is missing
	logo:    Logo_Kind,
	steer:   bool,     // reads a second session/prompt during a turn (live_turns.odin); only when tried
	dirs:    []string, // extra install dirs under $HOME the agent's own installer uses
	// On a host (remote_install.odin), where it runs in a terminal:
	win:     string,   // how to install it on Windows, for one user and without an administrator
	win_no:  Host_No,  // or why there is no such way
	host:    string,   // its command there when it isn't bins[0]; "-" = not offered
	login:   []string, // argv that signs in; none = the agent asks when it starts
}

Host_No :: enum u8 {
	None,
	Admin, // its installer needs an administrator
	Wsl,   // it runs on Windows only inside WSL
	// found out on the host
	Npm,
	Uv,
	Brew,
	Route, // no installer for that system
}

ACP_AGENTS := [?]Acp_Agent_Manifest{
	{id = "cursor", name = "Cursor", bins = {"cursor-agent"}, args = {"acp"}, install = "curl -fsSL https://cursor.com/install | bash", logo = .Cursor, dirs = {".cursor/bin"}, win = "irm https://cursor.com/install?win32=true | iex", login = {"cursor-agent", "login"}},
	{id = "opencode", name = "OpenCode", bins = {"opencode"}, args = {"acp"}, install = "brew install sst/tap/opencode", logo = .OpenCode, steer = true, dirs = {".opencode/bin"}, win = "npm install -g opencode-ai", login = {"opencode", "auth", "login"}},
	{id = "pi", name = "Pi", bins = {"pi"}, args = {"--mode", "rpc", "--no-themes"}, install = "npm install -g @earendil-works/pi-coding-agent", logo = .Pi, steer = true, dirs = {".local/bin", ".npm-global/bin"}, win = "npm install -g @earendil-works/pi-coding-agent"},
	{id = "gemini-cli", name = "Gemini CLI", bins = {"gemini"}, args = {"--acp"}, install = "npm install -g @google/gemini-cli", logo = .Gemini, win = "npm install -g @google/gemini-cli"},
	{id = "devin", name = "Devin", bins = {"devin"}, args = {"acp"}, install = "curl -fsSL https://cli.devin.ai/install.sh | bash", logo = .None, win = "irm https://cli.devin.ai/install.ps1 | iex", login = {"devin", "auth", "login", "--force-manual-token-flow"}},
	{id = "grok-build", name = "Grok Build", bins = {"grok"}, args = {"--no-auto-update", "agent", "--no-leader", "stdio"}, install = "curl -fsSL https://x.ai/cli/unified/install.sh | bash", logo = .Grok, dirs = {".grok/bin"}, win = "irm https://x.ai/cli/unified/install.ps1 | iex"},
	{id = "goose", name = "Goose", bins = {"goose"}, args = {"acp"}, install = "brew install block-goose-cli", logo = .None, win = "irm https://raw.githubusercontent.com/aaif-goose/goose/main/download_cli.ps1 | iex", login = {"goose", "configure"}},
	{id = "github-copilot-cli", name = "GitHub Copilot", bins = {"copilot"}, args = {"--acp"}, install = "npm install -g @github/copilot", logo = .GitHub, win = "npm install -g @github/copilot", login = {"copilot", "login"}},
	{id = "claude-acp", name = "Claude Agent (ACP)", bins = {"claude-agent-acp"}, args = {}, install = "npm install -g @agentclientprotocol/claude-agent-acp", logo = .Claude, host = "-"},
	{id = "codex-acp", name = "Codex (ACP)", bins = {"codex-acp"}, args = {}, install = "npm install -g @agentclientprotocol/codex-acp", logo = .Codex, host = "-"},
	{id = "kiro", name = "Kiro", bins = {"kiro-cli"}, args = {"acp"}, install = "curl -fsSL https://cli.kiro.dev/install | bash", logo = .None, win_no = .Admin},
	{id = "qwen-code", name = "Qwen Code", bins = {"qwen"}, args = {"--acp"}, install = "npm install -g @qwen-code/qwen-code", logo = .None, win = "npm install -g @qwen-code/qwen-code"},
	{id = "amp-acp", name = "Amp", bins = {"amp-acp"}, args = {}, install = "Download amp-acp from the ACP registry", logo = .Amp, host = "-"},
	{id = "hermes", name = "Hermes", bins = {"hermes"}, args = {"acp"}, install = "curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash", logo = .None, dirs = {".hermes/bin"}, win = "irm https://hermes-agent.nousresearch.com/install.ps1 | iex", login = {"hermes", "model"}},
	{id = "kimi-code", name = "Kimi Code", bins = {"kimi", "kimi-code"}, args = {"acp"}, install = "npm install -g @moonshot-ai/kimi-code", logo = .None, dirs = {".kimi-code/bin"}, win = "irm https://code.kimi.com/kimi-code/install.ps1 | iex", host = "kimi"},
	{id = "auggie", name = "Auggie", bins = {"auggie"}, args = {"--acp"}, install = "npm install -g @augmentcode/auggie", logo = .None, win_no = .Wsl},
	{id = "factory-droid", name = "Factory Droid", bins = {"droid"}, args = {"exec", "--output-format", "acp-daemon"}, install = "npm install -g droid", logo = .None, dirs = {".factory/bin"}, win = "irm https://app.factory.ai/cli/windows | iex"},
	{id = "mistral-vibe", name = "Mistral Vibe", bins = {"vibe-acp"}, args = {}, install = "uv tool install mistral-vibe", logo = .None, win = "uv tool install mistral-vibe", host = "vibe"},
	{id = "kilo", name = "Kilo", bins = {"kilo"}, args = {"acp"}, install = "npm install -g @kilocode/cli", logo = .None, win = "npm install -g @kilocode/cli"},
}

// Tests: look only in these dirs (no $HOME, no PATH).
g_acp_search_dirs_override: []string

acp_manifest_by_id :: proc(id: string) -> (^Acp_Agent_Manifest, bool) {
	for &m in acp_agents() do if m.id == id do return &m, true
	return nil, false
}

// "acp:cursor" and "acp:cursor/<model>" -> the Cursor manifest.
acp_manifest_for_model :: proc(model_id: string) -> (^Acp_Agent_Manifest, bool) {
	if !strings.has_prefix(model_id, ACP_MODEL_PREFIX) do return nil, false
	base, _ := acp_model_split(model_id)
	return acp_manifest_by_id(base[len(ACP_MODEL_PREFIX):])
}

acp_logo_for_model :: proc(model_id: string) -> Logo_Kind {
	if m, ok := acp_manifest_for_model(model_id); ok do return m.logo
	return .None
}

acp_label_for_model :: proc(model_id: string) -> string {
	if m, ok := acp_manifest_for_model(model_id); ok do return m.name
	return model_id
}

// Directories an agent's executable may live in (login-shell PATH, npm/Node-manager dirs, and
// standard install locations; shell_env.odin).
acp_search_dirs :: proc(allocator := context.temp_allocator) -> []string {
	when ODIN_TEST {
		return g_acp_search_dirs_override // tests never reach this Mac's real agents
	}
	if g_acp_search_dirs_override != nil do return g_acp_search_dirs_override
	return cli_search_dirs(false, allocator)
}

@(private = "file")
acp_exec_file :: proc(dir, bin: string) -> string {
	when ODIN_OS == .Windows do return bin_in_dir(dir, bin)
	p := fmt.tprintf("%s/%s", dir, bin)
	return acp_is_exec_file(p) ? p : ""
}

@(private = "file")
acp_is_exec_file :: proc(p: string) -> bool {
	fi, err := os.stat(p, context.temp_allocator)
	if err != nil || fi.type == .Directory do return false
	when ODIN_OS == .Windows do return true // no execute bits: Windows runs a file by its extension
	return .Execute_User in fi.mode || .Execute_Group in fi.mode || .Execute_Other in fi.mode
}

// Absolute path of the agent's executable, or "" when it is not installed. Stats only.
acp_find_agent_bin :: proc(m: ^Acp_Agent_Manifest, dirs: []string, allocator := context.temp_allocator) -> string {
	if m.id == "pi" && !ODIN_TEST && g_acp_search_dirs_override == nil {
		if ov := strings.trim_space(os.get_env("PI_EXECUTABLE", context.temp_allocator)); len(ov) > 0 {
			p := path_expand_home(ov)
			if path_abs(p) && acp_is_exec_file(p) do return strings.clone(p, allocator)
		}
	}
	home := os.get_env("HOME", context.temp_allocator)
	for bin in m.bins {
		if strings.index_any(bin, "/\\") >= 0 { // an agent you added, by path
			p := path_expand_home(bin)
			if path_abs(p) && acp_is_exec_file(p) do return strings.clone(p, allocator)
			continue
		}
		if !ODIN_TEST && g_acp_search_dirs_override == nil {
			for rel in m.dirs {
				if p := acp_exec_file(fmt.tprintf("%s/%s", home, rel), bin); len(p) > 0 do return strings.clone(p, allocator)
			}
		}
		for d in dirs {
			if p := acp_exec_file(d, bin); len(p) > 0 do return strings.clone(p, allocator)
		}
	}
	return ""
}

// Installed agents as picker entries (model_catalog.odin). Background thread safe.
acp_catalog_probe :: proc(out: ^[dynamic]Model_Entry) -> Model_Provider_Status {
	dirs := acp_search_dirs()
	n := 0
	for &m in acp_agents() {
		// Cursor and Grok Build are served by the native .Grok provider (grok_build.odin), so omit
		// them from the generic ACP picker to avoid duplicate entries.
		if m.id == "cursor" || m.id == "grok-build" do continue
		if len(acp_find_agent_bin(&m, dirs)) == 0 do continue
		append(out, Model_Entry{
			id = fmt.tprintf("%s%s", ACP_MODEL_PREFIX, m.id), label = m.name, short = m.name,
			provider = .Acp, listed = true,
		})
		n += 1
	}
	return n > 0 ? .Ok : .Unavailable
}

// The argv that starts the agent's ACP server. The executable is the absolute path; it runs
// through /usr/bin/env with its own dir first on PATH, so a `#!/usr/bin/env node` script finds
// the node it was installed with. A missing agent keeps its bare name: exec fails with 127 and
// the turn reports the install hint (acp_driver.odin).
acp_append_argv :: proc(argv: ^[dynamic]cstring, model_id: string, allocator := context.temp_allocator) {
	m, ok := acp_manifest_for_model(model_id)
	if !ok {
		append(argv, strings.clone_to_cstring(len(model_id) > len(ACP_MODEL_PREFIX) ? model_id[len(ACP_MODEL_PREFIX):] : "acp-agent", allocator))
		return
	}
	bin := acp_find_agent_bin(m, acp_search_dirs(), allocator)
	if len(bin) == 0 {
		append(argv, strings.clone_to_cstring(m.bins[0], allocator))
	} else {
		dir := bin[:strings.last_index_byte(bin, '/')]
		kv, wait_file := cli_login_path_env(dir) // shell_env.odin: the login-shell PATH, without blocking the daemon
		append(argv, cstring("/usr/bin/env"))
		append(argv, strings.clone_to_cstring(kv, allocator))
		at := len(argv)
		append(argv, strings.clone_to_cstring(bin, allocator))
		cli_argv_wait_login_path(argv, at, dir, wait_file, allocator)
	}
	for a in m.args do append(argv, strings.clone_to_cstring(a, allocator))
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_acp_catalog_detects_installed_agents_by_stat :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("%s/diri-acp-cat-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	for name in ([?]string{"opencode", "gemini"}) {
		p := fmt.tprintf("%s/%s", dir, name)
		_ = os.write_entire_file(p, "#!/bin/sh\n")
		_ = os.chmod(p, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	}
	// Not executable: not an agent.
	_ = os.write_entire_file(fmt.tprintf("%s/devin", dir), "x")
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	entries := make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	testing.expect_value(t, acp_catalog_probe(&entries), Model_Provider_Status.Ok)
	testing.expect_value(t, len(entries), 2)
	ids := make([dynamic]string, 0, 2, context.temp_allocator)
	for e in entries {
		testing.expect_value(t, e.provider, Agent_Provider.Acp)
		append(&ids, e.id)
	}
	testing.expect(t, slice.contains(ids[:], "acp:opencode") && slice.contains(ids[:], "acp:gemini-cli"), "opencode and gemini detected")

	argv := make([dynamic]cstring, 0, 8, context.temp_allocator)
	acp_append_argv(&argv, "acp:gemini-cli")
	if !testing.expect(t, len(argv) == 4, "env, PATH, the program and its flag") do return
	testing.expect_value(t, string(argv[0]), "/usr/bin/env")
	testing.expect(t, strings.has_prefix(string(argv[1]), fmt.tprintf("PATH=%s:", dir)), "own dir first on PATH")
	testing.expect_value(t, string(argv[2]), fmt.tprintf("%s/gemini", dir))
	testing.expect_value(t, string(argv[3]), "--acp")

	// Every manifest is complete and its model ID round-trips.
	for &m in ACP_AGENTS {
		testing.expect(t, len(m.id) > 0 && len(m.name) > 0 && len(m.bins) > 0 && len(m.install) > 0, m.id)
		mm, ok := acp_manifest_for_model(fmt.tprintf("acp:%s", m.id))
		testing.expect(t, ok && mm.id == m.id, m.id)
	}
	testing.expect_value(t, model_spec_by_id("acp:opencode").provider, Agent_Provider.Acp)
	testing.expect_value(t, model_spec_by_id("acp:opencode").label, "OpenCode")
	testing.expect_value(t, model_spec_by_id("acp:cursor").provider, Agent_Provider.Grok)
	testing.expect_value(t, model_spec_by_id("acp:grok-build").provider, Agent_Provider.Grok)
}

// The npm package @moonshot-ai/kimi-code installs its command as `kimi`.
@(test)
test_acp_catalog_finds_kimi_code_by_either_command :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("%s/diri-acp-kimi-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	// The fallback alone first, then both: `kimi` wins once it is there.
	for name in ([?]string{"kimi-code", "kimi"}) {
		p := fmt.tprintf("%s/%s", dir, name)
		_ = os.write_entire_file(p, "#!/bin/sh\n")
		_ = os.chmod(p, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

		entries := make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
		testing.expect_value(t, acp_catalog_probe(&entries), Model_Provider_Status.Ok)
		if testing.expect_value(t, len(entries), 1) do testing.expect_value(t, entries[0].id, "acp:kimi-code")

		argv := make([dynamic]cstring, 0, 8, context.temp_allocator)
		acp_append_argv(&argv, "acp:kimi-code")
		if !testing.expect_value(t, len(argv), 4) do return
		testing.expect_value(t, string(argv[2]), p)
		testing.expect_value(t, string(argv[3]), "acp")
	}
}

// Tests that set g_acp_search_dirs_override run one at a time (the test runner is parallel).
@(private = "file") g_acp_test_dirs_mu: sync.Mutex
@(private = "file") g_acp_test_dir:     [1]string

acp_test_lock_dirs :: proc(dir: string) {
	sync.mutex_lock(&g_acp_test_dirs_mu)
	g_acp_test_dir[0] = dir
	g_acp_search_dirs_override = g_acp_test_dir[:]
}

acp_test_unlock_dirs :: proc() {
	g_acp_search_dirs_override = nil
	sync.mutex_unlock(&g_acp_test_dirs_mu)
}

// Tests that read the model picker's rows: no ACP agent until acp_test_unlock_dirs. Opening the
// picker re-detects agents, and another test's fake one would otherwise publish a new catalog
// under them (rows move, a slice they hold goes stale).
acp_test_pin_none :: proc() {
	acp_test_lock_dirs("/nonexistent-diri-acp")
	_ = models_reload_acp()
}
