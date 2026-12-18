package diri

// The commands and skills an agent can run, for the composer's "/" menu (slash_menu.odin).
//
// Where each agent's list comes from, and how `/name args` reaches it:
//   Claude  Each local turn opens with the stream-json `initialize` control request; its answer
//           lists `commands` (name, description, argumentHint): project, user and plugin skills and
//           commands, and the CLI's own. The `system/init` line then says which are skills and
//           which need the terminal (`terminal_slash_commands`, dropped). A stream-json user
//           message whose text starts with `/name` runs it (checked against Claude Code 2.1: the
//           CLI expands it). Later in the message `/name` reaches the model as text, which runs
//           a skill named that way; the CLI's own commands (/compact) only run at the start.
//   Codex   `skills/list` on each app-server turn. Each `/name` of a known skill in a message (at
//           the start or after a space) adds a `skill` input item (name + SKILL.md path), the way
//           Codex runs skills.
//           Codex's own slash commands belong to its terminal UI and are not offered.
//   ACP     `available_commands_update` session updates (agy too). Commands are prompt text.
// Until an agent has said what it has in a folder (a new chat there, a restarted daemon): Claude
// and Codex skills and commands found on disk, reading only each file's front matter, plus
// Claude's own commands from its last list anywhere. ACP agents: nothing until they have run.
//
// Both caches live on the heap allocator, set by each entry point below.
// The daemon keeps the lists (g_cmd_daemon) and answers `commands_get`; the app keeps what it was
// sent (g_cmd_gui) and asks again when the menu opens.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"

Agent_Command :: struct {
	name, desc, hint: string,
	path:             string, // Codex: the skill's SKILL.md (sent with the turn)
	builtin:          bool,   // Claude: one of the CLI's own commands
	skill:            bool,   // Claude: the init line lists it as a skill
}

Agent_Cmd_Entry :: struct {
	agent, cwd: string,
	items:      [dynamic]Agent_Command,
	from_agent: bool, // the agent's own list, not a disk scan
	at_ms:      i64,
}

Agent_Cmd_Cache :: struct {
	entries:  [dynamic]Agent_Cmd_Entry,
	terminal: [dynamic]string, // Claude: names that need its terminal
	asked:    [dynamic]Agent_Cmd_Asked, // app: when each list was last asked for
	mu:       sync.Mutex, // the daemon's: its drivers also run on test threads
}

Agent_Cmd_Asked :: struct {
	agent, cwd: string,
	at_ms:      i64,
}

CMD_CACHE_MAX   :: 32
CMD_MAX_ITEMS   :: 256
CMD_DISK_TTL_MS :: 3000 // a disk scan this fresh is answered as is
CMD_ASK_MS      :: 3000 // the app asks for one list at most this often
CMD_HEAD_BYTES  :: 8192 // of a SKILL.md / command file read for its front matter

// Claude's own commands that do nothing lasting here: Diri sets the model and effort on every
// turn, keeps its own chat names, and resumes the same conversation next turn.
CMD_CLAUDE_HIDDEN := [?]string{"model", "effort", "fast", "clear", "rename", "heapdump", "workflow-launch-exec"}

g_cmd_daemon: Agent_Cmd_Cache
g_cmd_gui:    Agent_Cmd_Cache

// ── Keys ─────────────────────────────────────────────────────────────────────

// The list a model's agent shares: "claude", "codex", "gemini", "acp:<agent>".
agent_commands_key :: proc(spec: Model_Spec) -> string {
	switch spec.provider {
	case .Claude: return "claude"
	case .Codex:  return "codex"
	case .Gemini: return "gemini"
	case .Grok:   return "grok"
	case .Acp:
		base, _ := acp_model_split(spec.id)
		return base
	}
	return ""
}

cmd_clean_cwd :: proc(cwd: string) -> string {
	c := strings.trim_space(cwd)
	for len(c) > 1 && c[len(c) - 1] == '/' do c = c[:len(c) - 1]
	return c
}

// ── Cache ────────────────────────────────────────────────────────────────────

cmd_item_destroy :: proc(it: ^Agent_Command) {
	delete(it.name); delete(it.desc); delete(it.hint); delete(it.path)
	it^ = {}
}

cmd_items_destroy :: proc(items: ^[dynamic]Agent_Command) {
	for &it in items do cmd_item_destroy(&it)
	delete(items^)
	items^ = nil
}

cmd_cache_reset :: proc(c: ^Agent_Cmd_Cache) {
	for &e in c.entries {
		delete(e.agent); delete(e.cwd)
		cmd_items_destroy(&e.items)
	}
	delete(c.entries)
	for s in c.terminal do delete(s)
	delete(c.terminal)
	for a in c.asked {
		delete(a.agent); delete(a.cwd)
	}
	delete(c.asked)
	c^ = {}
}

cmd_cache_find :: proc(c: ^Agent_Cmd_Cache, agent, cwd: string) -> ^Agent_Cmd_Entry {
	cw := cmd_clean_cwd(cwd)
	for &e in c.entries do if e.agent == agent && e.cwd == cw do return &e
	return nil
}

// Stores `items` (the cache owns them from here) as the list for agent + cwd.
cmd_cache_put :: proc(c: ^Agent_Cmd_Cache, agent, cwd: string, items: [dynamic]Agent_Command, from_agent: bool) -> ^Agent_Cmd_Entry {
	items := items
	e := cmd_cache_find(c, agent, cwd)
	if e == nil {
		if len(c.entries) >= CMD_CACHE_MAX {
			old := 0
			for x, i in c.entries do if x.at_ms < c.entries[old].at_ms do old = i
			delete(c.entries[old].agent); delete(c.entries[old].cwd)
			cmd_items_destroy(&c.entries[old].items)
			ordered_remove(&c.entries, old)
		}
		append(&c.entries, Agent_Cmd_Entry{agent = strings.clone(agent), cwd = strings.clone(cmd_clean_cwd(cwd))})
		e = &c.entries[len(c.entries) - 1]
	} else {
		cmd_items_destroy(&e.items)
	}
	e.items = items
	e.from_agent = from_agent
	e.at_ms = live_now_ms()
	return e
}

@(private = "file")
cmd_has :: proc(items: []Agent_Command, name: string) -> bool {
	for &it in items do if it.name == name do return true
	return false
}

@(private = "file")
cmd_add :: proc(items: ^[dynamic]Agent_Command, name, desc, hint, path: string, builtin := false) {
	n := strings.trim_space(name)
	if strings.has_prefix(n, "/") do n = n[1:]
	if len(n) == 0 || len(items^) >= CMD_MAX_ITEMS || cmd_has(items[:], n) do return
	for i in 0 ..< len(n) do if !cmd_name_byte(n[i]) do return
	append(items, Agent_Command{
		name    = strings.clone(n),
		desc    = strings.clone(cmd_one_line(desc)),
		hint    = strings.clone(cmd_one_line(hint)),
		path    = strings.clone(path),
		builtin = builtin,
	})
}

cmd_name_byte :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == ':' || b == '.'
}

// First line, whitespace collapsed.
@(private = "file")
cmd_one_line :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if i := strings.index_byte(t, '\n'); i >= 0 do t = strings.trim_space(t[:i])
	return t
}

// Shown in the menu? (The daemon keeps everything the agent said.)
cmd_visible :: proc(agent: string, it: ^Agent_Command) -> bool {
	if strings.has_prefix(it.name, "__") || strings.has_prefix(it.desc, "(removed)") do return false
	if agent == "claude" && it.builtin && !it.skill {
		for h in CMD_CLAUDE_HIDDEN do if it.name == h do return false
	}
	return true
}

// ── What the agents say ──────────────────────────────────────────────────────

// Claude's answer to `initialize`: response.response.commands.
cmd_from_claude_commands :: proc(arr: json.Array, terminal: []string) -> [dynamic]Agent_Command {
	items := make([dynamic]Agent_Command, 0, len(arr))
	outer: for v in arr {
		o := v.(json.Object) or_continue
		name := json_obj_str(o, "name", "")
		for t in terminal do if t == name do continue outer
		desc := json_obj_str(o, "menuDescription", "")
		if len(desc) == 0 {
			desc = json_obj_str(o, "description", "")
			if end := json_obj_str(o, "descriptionEnding", ""); len(end) > 0 && strings.has_suffix(desc, end) {
				desc = desc[:len(desc) - len(end)] // " (project)", " (user)": the menu doesn't sort by it
			}
		}
		cmd_add(&items, name, desc, json_obj_str(o, "argumentHint", ""), "", json_obj_bool(o, "builtin", false))
	}
	return items
}

// Claude's `system/init` line: which commands are skills, which need its terminal. An older CLI
// that did not answer `initialize` gets its list from the line's `slash_commands`.
cmd_claude_init :: proc(c: ^Agent_Cmd_Cache, e: ^Agent_Cmd_Entry, obj: json.Object) -> (changed: bool) {
	if term, ok := obj["terminal_slash_commands"].(json.Array); ok {
		for s in c.terminal do delete(s)
		clear(&c.terminal)
		for v in term do if s, is_s := v.(json.String); is_s do append(&c.terminal, strings.clone(s))
	}
	if e == nil do return false
	for i := len(e.items) - 1; i >= 0; i -= 1 {
		for t in c.terminal do if e.items[i].name == t {
			cmd_item_destroy(&e.items[i])
			ordered_remove(&e.items, i)
			changed = true
			break
		}
	}
	if !e.from_agent {
		// No `initialize` answer: names from the line, descriptions from the disk scan.
		names, _ := obj["slash_commands"].(json.Array)
		items := make([dynamic]Agent_Command, 0, len(names))
		outer: for v in names {
			s := v.(json.String) or_continue
			for t in c.terminal do if t == s do continue outer
			desc, hint, path := "", "", ""
			for &it in e.items do if it.name == s {
				desc, hint, path = it.desc, it.hint, it.path
				break
			}
			cmd_add(&items, s, desc, hint, path)
		}
		if len(items) > 0 {
			cmd_items_destroy(&e.items)
			e.items = items
			e.from_agent = true
			changed = true
		} else {
			delete(items)
		}
	}
	if skills, ok := obj["skills"].(json.Array); ok {
		for v in skills {
			s := v.(json.String) or_continue
			for &it in e.items do if it.name == string(s) && !it.skill {
				it.skill = true
				changed = true
			}
		}
	}
	return changed
}

// Codex `skills/list` result: data[].skills[] (enabled ones).
cmd_from_codex_skills :: proc(res: json.Object) -> [dynamic]Agent_Command {
	items := make([dynamic]Agent_Command)
	data, _ := res["data"].(json.Array)
	for dv in data {
		d := dv.(json.Object) or_continue
		skills, _ := d["skills"].(json.Array)
		for sv in skills {
			s := sv.(json.Object) or_continue
			if !json_obj_bool(s, "enabled", true) do continue
			desc := ""
			if itf, ok := s["interface"].(json.Object); ok do desc = json_obj_str(itf, "shortDescription", "")
			if len(desc) == 0 do desc = json_obj_str(s, "shortDescription", "")
			if len(desc) == 0 do desc = json_obj_str(s, "description", "")
			cmd_add(&items, json_obj_str(s, "name", ""), desc, "", json_obj_str(s, "path", ""))
		}
	}
	return items
}

// ACP `available_commands_update`: availableCommands[] {name, description, input:{hint}}.
cmd_from_acp :: proc(upd: json.Object) -> [dynamic]Agent_Command {
	items := make([dynamic]Agent_Command)
	arr, _ := upd["availableCommands"].(json.Array)
	for v in arr {
		o := v.(json.Object) or_continue
		hint := ""
		if inp, ok := o["input"].(json.Object); ok do hint = json_obj_str(inp, "hint", "")
		cmd_add(&items, json_obj_str(o, "name", ""), json_obj_str(o, "description", ""), hint, "")
	}
	return items
}

// ── Disk ─────────────────────────────────────────────────────────────────────

// name / description / argument-hint from a file's YAML front matter. Reads the head of the file
// only; the body is never looked at.
cmd_frontmatter :: proc(path: string) -> (name, desc, hint: string, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	buf: [CMD_HEAD_BYTES]u8
	n, _ := os.read(f, buf[:])
	if n <= 0 do return
	return cmd_frontmatter_parse(string(buf[:n]))
}

// Strings point into `text` or the temp allocator.
cmd_frontmatter_parse :: proc(text: string) -> (name, desc, hint: string, ok: bool) {
	rest := text
	if strings.has_prefix(rest, "\xef\xbb\xbf") do rest = rest[3:]
	first, _ := strings.split_lines_iterator(&rest)
	if strings.trim_right_space(first) != "---" do return
	ok = true
	key, block: string
	parts := make([dynamic]string, 0, 4, context.temp_allocator)
	flush :: proc(key: string, parts: []string, name, desc, hint: ^string) {
		if len(key) == 0 || len(parts) == 0 do return
		v := strings.join(parts, " ", context.temp_allocator)
		switch key {
		case "name":          name^ = v
		case "description":   desc^ = v
		case "argument-hint": hint^ = v
		}
	}
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_right_space(line)
		if l == "---" || l == "..." do break
		if len(block) > 0 {
			if len(l) == 0 || l[0] == ' ' || l[0] == '\t' {
				if t := strings.trim_space(l); len(t) > 0 do append(&parts, t)
				continue
			}
			flush(block, parts[:], &name, &desc, &hint)
			block = ""
			clear(&parts)
		}
		if len(l) == 0 || l[0] == ' ' || l[0] == '\t' || l[0] == '#' do continue
		colon := strings.index_byte(l, ':')
		if colon <= 0 do continue
		key = strings.trim_space(l[:colon])
		v := strings.trim_space(l[colon + 1:])
		if v == ">" || v == "|" || v == ">-" || v == "|-" || v == ">+" || v == "|+" {
			block = key
			continue
		}
		if len(v) >= 2 && ((v[0] == '"' && v[len(v) - 1] == '"') || (v[0] == '\'' && v[len(v) - 1] == '\'')) do v = v[1:len(v) - 1]
		vs := [1]string{v}
		flush(key, vs[:], &name, &desc, &hint)
	}
	flush(block, parts[:], &name, &desc, &hint)
	return
}

// Folders from `cwd` up to its repository root (or the home folder), nearest first.
@(private = "file")
cmd_project_dirs :: proc(cwd, home: string) -> [dynamic]string {
	out := make([dynamic]string, 0, 8, context.temp_allocator)
	d := cmd_clean_cwd(cwd)
	for depth := 0; len(d) > 1 && depth < 12; depth += 1 {
		if d == home do break
		append(&out, d)
		if os.exists(fmt.tprintf("%s/.git", d)) do break
		sl := strings.last_index_byte(d, '/')
		if sl <= 0 do break
		d = d[:sl]
	}
	return out
}

// Listing order is the filesystem's (hash order on ext4, creation order elsewhere); sort by name
// so the menu reads the same on every machine.
@(private = "file")
cmd_sort_entries :: proc(fis: []os.File_Info) {
	slice.sort_by(fis, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
}

// Skills: <dir>/<skill>/SKILL.md.
@(private = "file")
cmd_scan_skills :: proc(items: ^[dynamic]Agent_Command, dir: string, keep_path: bool) {
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	cmd_sort_entries(fis)
	for fi in fis {
		if len(fi.name) == 0 || (fi.name[0] == '.' && fi.name != ".system") do continue
		p := fmt.tprintf("%s/%s/SKILL.md", dir, fi.name)
		if fi.name == ".system" { // Codex's bundled skills
			cmd_scan_skills(items, fmt.tprintf("%s/.system", dir), keep_path)
			continue
		}
		name, desc, _, ok := cmd_frontmatter(p)
		if !ok && !os.exists(p) do continue
		if len(name) == 0 do name = fi.name
		cmd_add(items, name, desc, "", keep_path ? p : "")
	}
}

// Claude commands: <dir>/<name>.md, and <dir>/<ns>/<name>.md as "ns:name".
@(private = "file")
cmd_scan_claude_commands :: proc(items: ^[dynamic]Agent_Command, dir, ns: string, depth: int) {
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	cmd_sort_entries(fis)
	for fi in fis {
		if len(fi.name) == 0 || fi.name[0] == '.' do continue
		if fi.type == .Directory {
			if depth < 2 do cmd_scan_claude_commands(items, fi.fullpath, len(ns) > 0 ? fmt.tprintf("%s:%s", ns, fi.name) : fi.name, depth + 1)
			continue
		}
		if !strings.has_suffix(fi.name, ".md") do continue
		stem := fi.name[:len(fi.name) - 3]
		_, desc, hint, _ := cmd_frontmatter(fi.fullpath)
		cmd_add(items, len(ns) > 0 ? fmt.tprintf("%s:%s", ns, stem) : stem, desc, hint, "")
	}
}

// What is on disk for this agent in `cwd` (Claude and Codex; others have nothing to read).
cmd_scan_disk :: proc(agent, cwd: string) -> [dynamic]Agent_Command {
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	return cmd_scan_disk_in(agent, cwd, home, os.get_env("CLAUDE_CONFIG_DIR", context.temp_allocator), os.get_env("CODEX_HOME", context.temp_allocator))
}

// `claude_dir` / `codex_home` "" = under `home`.
cmd_scan_disk_in :: proc(agent, cwd, home, claude_dir, codex_home: string) -> [dynamic]Agent_Command {
	items := make([dynamic]Agent_Command)
	dirs := cmd_project_dirs(cwd, home)
	switch agent {
	case "claude":
		user := claude_dir
		if len(user) == 0 && len(home) > 0 do user = fmt.tprintf("%s/.claude", home)
		for d in dirs {
			cmd_scan_skills(&items, fmt.tprintf("%s/.claude/skills", d), false)
			cmd_scan_claude_commands(&items, fmt.tprintf("%s/.claude/commands", d), "", 0)
		}
		if len(user) > 0 {
			cmd_scan_skills(&items, fmt.tprintf("%s/skills", user), false)
			cmd_scan_claude_commands(&items, fmt.tprintf("%s/commands", user), "", 0)
		}
	case "codex":
		for d in dirs {
			cmd_scan_skills(&items, fmt.tprintf("%s/.codex/skills", d), true)
			cmd_scan_skills(&items, fmt.tprintf("%s/.agents/skills", d), true)
		}
		ch := codex_home
		if len(ch) == 0 && len(home) > 0 do ch = fmt.tprintf("%s/.codex", home)
		if len(ch) > 0 do cmd_scan_skills(&items, fmt.tprintf("%s/skills", ch), true)
		if len(home) > 0 do cmd_scan_skills(&items, fmt.tprintf("%s/.agents/skills", home), true)
	}
	return items
}

// ── Daemon ───────────────────────────────────────────────────────────────────

// The list for agent + cwd (caller holds g_cmd_daemon.mu): the agent's own, else a disk scan (Claude: plus its own commands
// from its last list anywhere). Scans at most every CMD_DISK_TTL_MS.
cmd_daemon_list :: proc(agent, cwd: string) -> ^Agent_Cmd_Entry {
	c := &g_cmd_daemon
	e := cmd_cache_find(c, agent, cwd)
	if e != nil && (e.from_agent || live_now_ms() - e.at_ms < CMD_DISK_TTL_MS) do return e
	if agent != "claude" && agent != "codex" do return e
	items := cmd_scan_disk(agent, cwd)
	if agent == "claude" {
		newest: ^Agent_Cmd_Entry
		for &x in c.entries do if x.agent == agent && x.from_agent && (newest == nil || x.at_ms > newest.at_ms) do newest = &x
		if newest != nil {
			for &it in newest.items do if it.builtin {
				cmd_add(&items, it.name, it.desc, it.hint, "", true)
				items[len(items) - 1].skill = it.skill
			}
		}
	}
	return cmd_cache_put(c, agent, cwd, items, false)
}

// The agent said what it has: keep it and tell the apps.
cmd_daemon_update :: proc(d: ^Daemon, agent, cwd: string, items: [dynamic]Agent_Command) {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	sync.guard(&g_cmd_daemon.mu)
	e := cmd_cache_put(&g_cmd_daemon, agent, cwd, items, true)
	cmd_daemon_broadcast(d, e)
}

cmd_daemon_broadcast :: proc(d: ^Daemon, e: ^Agent_Cmd_Entry) {
	if d == nil || e == nil do return
	line := cmd_event_json(e)
	for &c in d.clients do _ = daemon_send_line(c.fd, line) // apps only: nothing on the phone changes
}

// The folder a job runs in ("" when not on this machine).
@(private = "file")
cmd_job_cwd :: proc(d: ^Daemon, job: ^Daemon_Job) -> (cwd: string, ok: bool) {
	if len(job.remote_host) > 0 do return "", false
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return "", false
	return daemon_thread_cwd(d, &d.state.threads[tidx], ""), true
}

// Claude answered `initialize` (live_turns.odin).
cmd_claude_commands :: proc(d: ^Daemon, job: ^Daemon_Job, arr: json.Array) {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	cwd, ok := cmd_job_cwd(d, job)
	if !ok do return
	sync.lock(&g_cmd_daemon.mu)
	items := cmd_from_claude_commands(arr, g_cmd_daemon.terminal[:])
	sync.unlock(&g_cmd_daemon.mu)
	cmd_daemon_update(d, "claude", cwd, items)
}

// Claude's `system/init` line (live_turns.odin).
cmd_claude_init_line :: proc(d: ^Daemon, job: ^Daemon_Job, obj: json.Object) {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	cwd, ok := cmd_job_cwd(d, job)
	if !ok do return
	sync.guard(&g_cmd_daemon.mu)
	e := cmd_cache_find(&g_cmd_daemon, "claude", cwd)
	if e == nil do e = cmd_daemon_list("claude", cwd)
	if cmd_claude_init(&g_cmd_daemon, e, obj) do cmd_daemon_broadcast(d, e)
}

// Codex answered `skills/list` (codex_server.odin).
cmd_codex_skills :: proc(d: ^Daemon, job: ^Daemon_Job, res: json.Object) {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	cwd, ok := cmd_job_cwd(d, job)
	if !ok do return
	cmd_daemon_update(d, "codex", cwd, cmd_from_codex_skills(res))
}

// An ACP agent's `available_commands_update` (acp_driver.odin). agy's list is "gemini".
cmd_acp_update :: proc(d: ^Daemon, job: ^Daemon_Job, upd: json.Object) {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	cwd, ok := cmd_job_cwd(d, job)
	if !ok do return
	agent := job.provider == .Gemini ? "gemini" : agent_commands_key(Model_Spec{id = job.model_id, provider = .Acp})
	cmd_daemon_update(d, agent, cwd, cmd_from_acp(upd))
}

// Pi RPC `get_commands` response (pi_driver.odin): commands[] + built-in /compact.
cmd_pi_commands :: proc(d: ^Daemon, job: ^Daemon_Job, data: json.Object) {
	context.allocator = runtime.heap_allocator()
	cwd, ok := cmd_job_cwd(d, job)
	if !ok do return
	items := make([dynamic]Agent_Command)
	has_compact := false
	if arr, is_a := data["commands"].(json.Array); is_a {
		for v in arr {
			o, is_o := v.(json.Object)
			if !is_o do continue
			name := json_obj_str(o, "name", "")
			if len(name) == 0 do continue
			if name == "compact" do has_compact = true
			path := ""
			if si, has_si := o["sourceInfo"].(json.Object); has_si {
				path = json_obj_str(si, "path", "")
			}
			cmd_add(&items, name, json_obj_str(o, "description", ""), "", path)
			if json_obj_str(o, "source", "") == "skill" && len(items) > 0 {
				items[len(items) - 1].skill = true
			}
		}
	}
	if !has_compact {
		cmd_add(&items, "compact", "Summarize the conversation and reduce context usage", "Optional instructions", "")
	}
	cmd_daemon_update(d, agent_commands_key(Model_Spec{id = PI_MODEL_BASE, provider = .Acp}), cwd, items)
}

// {"op":"commands_get","agent":..,"cwd":..} -> {"ev":"commands",...}
cmd_daemon_get :: proc(d: ^Daemon, client_fd: i32, obj: json.Object) {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	agent := json_obj_str(obj, "agent", "")
	if len(agent) == 0 do return
	sync.guard(&g_cmd_daemon.mu)
	e := cmd_daemon_list(agent, json_obj_str(obj, "cwd", ""))
	if e == nil {
		empty := Agent_Cmd_Entry{agent = agent, cwd = cmd_clean_cwd(json_obj_str(obj, "cwd", ""))}
		daemon_send_line(client_fd, cmd_event_json(&empty))
		return
	}
	daemon_send_line(client_fd, cmd_event_json(e))
}

cmd_event_json :: proc(e: ^Agent_Cmd_Entry, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"ev":"commands","agent":`)
	json_write_str(&sb, e.agent)
	strings.write_string(&sb, `,"cwd":`)
	json_write_str(&sb, e.cwd)
	strings.write_string(&sb, `,"items":[`)
	n := 0
	for &it in e.items {
		if !cmd_visible(e.agent, &it) do continue
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		strings.write_string(&sb, `{"name":`)
		json_write_str(&sb, it.name)
		if len(it.desc) > 0 {
			strings.write_string(&sb, `,"desc":`)
			json_write_str(&sb, it.desc)
		}
		if len(it.hint) > 0 {
			strings.write_string(&sb, `,"hint":`)
			json_write_str(&sb, it.hint)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

// The skills a Codex message names with `/name` (at the start or after a space or line break),
// each once, in the order written. Names that are not skills stay plain text.
cmd_codex_skills_in :: proc(text, cwd: string) -> []Agent_Command {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	out := make([dynamic]Agent_Command, 0, 2, context.temp_allocator)
	sync.guard(&g_cmd_daemon.mu)
	e := cmd_daemon_list("codex", cwd)
	if e == nil do return nil
	for i := 0; i < len(text); i += 1 {
		if text[i] != '/' || (i > 0 && text[i - 1] > ' ') do continue
		end := i + 1
		for end < len(text) && cmd_name_byte(text[end]) do end += 1
		want := text[i + 1:end]
		if end == i + 1 || (end < len(text) && text[end] > ' ') {
			i = end - 1
			continue
		}
		i = end - 1
		dup := false
		for &o in out do if o.name == want do dup = true
		if dup do continue
		for &it in e.items do if it.name == want && len(it.path) > 0 {
			append(&out, Agent_Command{name = strings.clone(it.name, context.temp_allocator), path = strings.clone(it.path, context.temp_allocator)})
			break
		}
	}
	return out[:]
}

// ── App ──────────────────────────────────────────────────────────────────────

// {"ev":"commands",...} from the daemon.
cmd_client_apply :: proc(obj: json.Object) {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	agent := json_obj_str(obj, "agent", "")
	if len(agent) == 0 do return
	arr, _ := obj["items"].(json.Array)
	items := make([dynamic]Agent_Command, 0, len(arr))
	for v in arr {
		o := v.(json.Object) or_continue
		cmd_add(&items, json_obj_str(o, "name", ""), json_obj_str(o, "desc", ""), json_obj_str(o, "hint", ""), "")
	}
	_ = cmd_cache_put(&g_cmd_gui, agent, json_obj_str(obj, "cwd", ""), items, true)
}

// What the app has for agent + cwd. Asks the daemon again (answer arrives as ev "commands") when
// it has not asked in the last CMD_ASK_MS.
cmd_client_items :: proc(c: ^Daemon_Client, agent, cwd: string) -> []Agent_Command {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	cw := cmd_clean_cwd(cwd)
	if c != nil && daemon_client_connected(c) {
		now := live_now_ms()
		a: ^Agent_Cmd_Asked
		for &x in g_cmd_gui.asked do if x.agent == agent && x.cwd == cw do a = &x
		if a == nil {
			if len(g_cmd_gui.asked) >= CMD_CACHE_MAX {
				delete(g_cmd_gui.asked[0].agent); delete(g_cmd_gui.asked[0].cwd)
				ordered_remove(&g_cmd_gui.asked, 0)
			}
			append(&g_cmd_gui.asked, Agent_Cmd_Asked{agent = strings.clone(agent), cwd = strings.clone(cw)})
			a = &g_cmd_gui.asked[len(g_cmd_gui.asked) - 1]
		}
		if a.at_ms == 0 || now - a.at_ms >= CMD_ASK_MS {
			a.at_ms = now
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"op":"commands_get","agent":`)
			json_write_str(&sb, agent)
			strings.write_string(&sb, `,"cwd":`)
			json_write_str(&sb, cw)
			strings.write_string(&sb, "}\n")
			_ = daemon_client_write_line(c, strings.to_string(sb))
		}
	}
	if e := cmd_cache_find(&g_cmd_gui, agent, cw); e != nil do return e.items[:]
	return nil
}
