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
//           Codex's own slash commands belong to its terminal UI and are not offered, except
//           /compact, which app-server runs as `thread/compact/start` (compaction.odin).
//   ACP     `available_commands_update` session updates (agy too). Commands are prompt text.
//   All     The skills of plugins (plugin_agents.odin), also before an agent has run.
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
import "core:time"

Agent_Command :: struct {
	name, desc, hint:     string,
	path:                 string, // Codex & Claude: the skill's SKILL.md (sent with the turn / fallback path)
	builtin:              bool,   // Claude: one of the CLI's own commands
	skill:                bool,   // Claude: the init line lists it as a skill
	user_invocation_only: bool,   // Claude: frontmatter disable-model-invocation: true
}

Agent_Cmd_Entry :: struct {
	agent, cwd:      string,
	items:           [dynamic]Agent_Command,
	from_agent:      bool, // the agent's own list, not a disk scan
	at_ms:           i64,
	config_mtime_ns: i64, // Codex: ~/.codex/config.toml mtime when cached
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
CMD_MAX_ITEMS   :: 1024
CMD_DISK_TTL_MS :: 3000 // a disk scan this fresh is answered as is
CMD_ASK_MS      :: 3000 // the app asks for one list at most this often
CMD_HEAD_BYTES  :: 8192 // of a SKILL.md / command file read for its front matter

// Claude's own commands that do nothing lasting here: Diri sets the model, effort and Fast on every
// turn (they are in the model picker), keeps its own chat names, and resumes the same conversation next turn.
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
cmd_add :: proc(items: ^[dynamic]Agent_Command, name, desc, hint, path: string, builtin := false, user_invocation_only := false) {
	n := strings.trim_space(name)
	if strings.has_prefix(n, "/") do n = n[1:]
	if len(n) == 0 || len(items^) >= CMD_MAX_ITEMS || cmd_has(items[:], n) do return
	for i in 0 ..< len(n) do if !cmd_name_byte(n[i]) do return
	append(items, Agent_Command{
		name                 = strings.clone(n),
		desc                 = strings.clone(cmd_one_line(desc)),
		hint                 = strings.clone(cmd_one_line(hint)),
		path                 = strings.clone(path),
		builtin              = builtin,
		user_invocation_only = user_invocation_only,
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
			name := json_obj_str(s, "name", "")
			if len(name) > 0 && strings.index_byte(name, ':') < 0 {
				if pid := json_obj_str(s, "pluginId", ""); len(pid) > 0 {
					if at := strings.last_index_byte(pid, '@'); at > 0 {
						name = fmt.tprintf("%s:%s", pid[:at], name)
					}
				}
			}
			desc := ""
			if itf, ok := s["interface"].(json.Object); ok do desc = json_obj_str(itf, "shortDescription", "")
			if len(desc) == 0 do desc = json_obj_str(s, "shortDescription", "")
			if len(desc) == 0 do desc = json_obj_str(s, "description", "")
			cmd_add(&items, name, desc, "", json_obj_str(s, "path", ""))
		}
	}
	cmd_add_codex_builtins(&items)
	return items
}

// Codex's own commands that Diri runs (codex_server.odin): /compact is thread/compact/start.
cmd_add_codex_builtins :: proc(items: ^[dynamic]Agent_Command) {
	cmd_add(items, "compact", "Summarize the conversation to free up context", "", "", builtin = true)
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

// Front matter including `disable-model-invocation` (Claude's user-only skill flag).
cmd_frontmatter_full :: proc(path: string) -> (name, desc, hint: string, user_only: bool, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	buf: [CMD_HEAD_BYTES]u8
	n, _ := os.read(f, buf[:])
	if n <= 0 do return
	return cmd_frontmatter_parse_full(string(buf[:n]))
}

// name / description / argument-hint from a file's YAML front matter. Reads the head of the file
// only; the body is never looked at.
cmd_frontmatter :: proc(path: string) -> (name, desc, hint: string, ok: bool) {
	n, d, h, _, ok_f := cmd_frontmatter_full(path)
	return n, d, h, ok_f
}

// Strings point into `text` or the temp allocator.
cmd_frontmatter_parse :: proc(text: string) -> (name, desc, hint: string, ok: bool) {
	n, d, h, _, ok_f := cmd_frontmatter_parse_full(text)
	return n, d, h, ok_f
}

cmd_frontmatter_parse_full :: proc(text: string) -> (name, desc, hint: string, user_only: bool, ok: bool) {
	rest := text
	if strings.has_prefix(rest, "\xef\xbb\xbf") do rest = rest[3:]
	first, _ := strings.split_lines_iterator(&rest)
	if strings.trim_right_space(first) != "---" do return
	ok = true
	key, block: string
	parts := make([dynamic]string, 0, 4, context.temp_allocator)
	flush :: proc(key: string, parts: []string, name, desc, hint: ^string, user_only: ^bool) {
		if len(key) == 0 || len(parts) == 0 do return
		v := strings.join(parts, " ", context.temp_allocator)
		switch key {
		case "name":                     name^ = v
		case "description":              desc^ = v
		case "argument-hint":            hint^ = v
		case "disable-model-invocation": user_only^ = strings.equal_fold(strings.trim_space(v), "true")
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
			flush(block, parts[:], &name, &desc, &hint, &user_only)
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
		flush(key, vs[:], &name, &desc, &hint, &user_only)
	}
	flush(block, parts[:], &name, &desc, &hint, &user_only)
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

// Skills: <dir>/<skill>/SKILL.md (and nested subdirs for plugins). When `ns` is set, names are
// prefixed `<ns>:<skill>` matching Codex's plugin skill naming.
@(private = "file")
cmd_scan_skills :: proc(items: ^[dynamic]Agent_Command, dir: string, keep_path: bool) {
	cmd_scan_skills_ns(items, dir, "", keep_path, 0)
}

@(private = "file")
cmd_scan_skills_ns :: proc(items: ^[dynamic]Agent_Command, dir, ns: string, keep_path: bool, depth: int) {
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	cmd_sort_entries(fis)
	for fi in fis {
		if len(fi.name) == 0 do continue
		if fi.name == ".system" && len(ns) == 0 && depth == 0 { // Codex's bundled skills
			cmd_scan_skills_ns(items, fmt.tprintf("%s/.system", dir), "", keep_path, 1)
			continue
		}
		if fi.name[0] == '.' do continue
		entry_dir := fmt.tprintf("%s/%s", dir, fi.name)
		p := fmt.tprintf("%s/SKILL.md", entry_dir)
		name, desc, _, user_only, ok := cmd_frontmatter_full(p)
		if ok || os.exists(p) {
			if len(name) == 0 do name = fi.name
			full := len(ns) > 0 ? fmt.tprintf("%s:%s", ns, name) : name
			cmd_add(items, full, desc, "", keep_path ? p : "", false, user_only)
			continue
		}
		// Plugin skill folders may group skills in nested subdirectories (e.g. skills/sub/deep/SKILL.md).
		if len(ns) > 0 && depth < 3 {
			if st, serr := os.stat(entry_dir, context.temp_allocator); serr == nil && st.type == .Directory {
				cmd_scan_skills_ns(items, entry_dir, ns, keep_path, depth + 1)
			}
		}
	}
}

@(private = "file")
cmd_codex_home_dir :: proc(home, codex_home: string) -> string {
	ch := strings.trim_right(strings.trim_space(codex_home), "/")
	if len(ch) > 0 do return ch
	h := strings.trim_right(strings.trim_space(home), "/")
	if len(h) == 0 do return ""
	return fmt.tprintf("%s/.codex", h)
}

@(private = "file")
cmd_codex_config_mtime_ns :: proc() -> i64 {
	ch := cmd_codex_home_dir(os.get_env("HOME", context.temp_allocator), os.get_env("CODEX_HOME", context.temp_allocator))
	if len(ch) == 0 do return 0
	fi, err := os.stat(fmt.tprintf("%s/config.toml", ch), context.temp_allocator)
	if err != nil do return 0
	return time.to_unix_nanoseconds(fi.modification_time)
}

@(private = "file")
cmd_safe_segment :: proc(s: string) -> bool {
	if len(s) == 0 || s == "." || s == ".." do return false
	for i in 0 ..< len(s) {
		b := s[i]
		if b == '/' || b == '\\' || b == 0 do return false
	}
	return true
}

@(private = "file")
cmd_safe_rel_path :: proc(raw: string) -> (string, bool) {
	p := strings.trim_space(raw)
	if len(p) == 0 || p[0] == '/' || p[0] == '\\' do return "", false
	for strings.has_prefix(p, "./") do p = p[2:]
	p = strings.trim_right(p, "/")
	if len(p) == 0 || p == "." do return "", true
	rest := p
	for seg in strings.split_iterator(&rest, "/") {
		if len(seg) == 0 || seg == "." || seg == ".." || strings.index_byte(seg, '\\') >= 0 do return "", false
	}
	return p, true
}

@(private = "file")
cmd_toml_strip_comment :: proc(s: string) -> string {
	in_q: u8 = 0
	esc := false
	for i in 0 ..< len(s) {
		c := s[i]
		if in_q != 0 {
			if esc {
				esc = false
			} else if c == '\\' && in_q == '"' {
				esc = true
			} else if c == in_q {
				in_q = 0
			}
			continue
		}
		if c == '"' || c == '\'' {
			in_q = c
		} else if c == '#' {
			return strings.trim_space(s[:i])
		}
	}
	return strings.trim_space(s)
}

@(private = "file")
cmd_toml_unquote :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if len(t) >= 2 && (t[0] == '"' || t[0] == '\'') && t[len(t) - 1] == t[0] do return t[1:len(t) - 1]
	return t
}

// Enabled Codex plugins from ~/.codex/config.toml (`[plugins."<plugin>@<marketplace>"]` with
// `enabled = true`). Returns sorted `{plugin, marketplace}` pairs (temp-allocated).
cmd_codex_enabled_plugins :: proc(toml: string) -> [dynamic][2]string {
	State :: struct {
		key:     string,
		enabled: bool,
	}
	seen := make([dynamic]State, 0, 8, context.temp_allocator)
	set_enabled :: proc(seen: ^[dynamic]State, key: string, val: bool) {
		for &s in seen {
			if s.key == key {
				s.enabled = val
				return
			}
		}
		append(seen, State{key = key, enabled = val})
	}

	cur_plugin := ""
	rest := toml
	for raw in strings.split_lines_iterator(&rest) {
		line := cmd_toml_strip_comment(raw)
		if len(line) == 0 do continue
		if line[0] == '[' {
			cur_plugin = ""
			if len(line) < 2 || line[len(line) - 1] != ']' || strings.has_prefix(line, "[[") do continue
			hdr := strings.trim_space(line[1:len(line) - 1])
			if !strings.has_prefix(hdr, "plugins.") do continue
			tail := strings.trim_space(hdr[len("plugins."):])
			// Only direct `[plugins."name@mkt"]` tables (not nested subtables).
			if len(tail) >= 2 && (tail[0] == '"' || tail[0] == '\'') {
				q := tail[0]
				if end := strings.index_byte(tail[1:], q); end >= 0 && end + 2 == len(tail) {
					cur_plugin = tail[1:end + 1]
				}
			} else if strings.index_byte(tail, '.') < 0 {
				cur_plugin = tail
			}
			continue
		}
		eq := strings.index_byte(line, '=')
		if eq <= 0 do continue
		lhs := strings.trim_space(line[:eq])
		rhs := strings.trim_space(line[eq + 1:])
		if len(cur_plugin) > 0 {
			if cmd_toml_unquote(lhs) == "enabled" {
				if rhs == "true" do set_enabled(&seen, cur_plugin, true)
				else if rhs == "false" do set_enabled(&seen, cur_plugin, false)
			}
			continue
		}
		// Inline dotted key: plugins."name@mkt".enabled = true
		if strings.has_prefix(lhs, "plugins.") && strings.has_suffix(lhs, ".enabled") {
			mid := strings.trim_space(lhs[len("plugins."):len(lhs) - len(".enabled")])
			k := cmd_toml_unquote(mid)
			if len(k) > 0 {
				if rhs == "true" do set_enabled(&seen, k, true)
				else if rhs == "false" do set_enabled(&seen, k, false)
			}
		}
	}

	out := make([dynamic][2]string, 0, len(seen), context.temp_allocator)
	for s in seen {
		if !s.enabled do continue
		at := strings.last_index_byte(s.key, '@')
		if at <= 0 || at + 1 >= len(s.key) do continue
		plug, mkt := s.key[:at], s.key[at + 1:]
		if !cmd_safe_segment(plug) || !cmd_safe_segment(mkt) do continue
		append(&out, [2]string{plug, mkt})
	}
	slice.sort_by(out[:], proc(a, b: [2]string) -> bool {
		if a[0] != b[0] do return a[0] < b[0]
		return a[1] < b[1]
	})
	return out
}

// Natural semver-style version comparison (`1.10.0` > `1.2.0` > `0.9.0`).
cmd_codex_version_cmp :: proc(a, b: string) -> int {
	ra, rb := a, b
	for len(ra) > 0 || len(rb) > 0 {
		sa, has_a := strings.split_iterator(&ra, ".")
		sb, has_b := strings.split_iterator(&rb, ".")
		if !has_a && !has_b do return 0
		if !has_a do return -1
		if !has_b do return 1
		if sa == sb do continue
		na, ok_a := cmd_parse_uint(sa)
		nb, ok_b := cmd_parse_uint(sb)
		if ok_a && ok_b {
			if na != nb do return na < nb ? -1 : 1
			continue
		}
		if ok_a != ok_b do return ok_a ? 1 : -1 // numeric versions beat tags like "latest"
		return sa < sb ? -1 : 1
	}
	return 0
}

@(private = "file")
cmd_parse_uint :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 do return 0, false
	v: u64 = 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' do return 0, false
		if v > (max(u64) - 9) / 10 do return 0, false
		v = v * 10 + u64(c - '0')
	}
	return v, true
}

@(private = "file")
cmd_codex_plugin_latest_dir :: proc(plugin_dir: string) -> (string, bool) {
	fis, err := os.read_all_directory_by_path(plugin_dir, context.temp_allocator)
	if err != nil do return "", false
	best_real, best_real_path := "", ""
	best_any, best_any_path := "", ""
	for fi in fis {
		if len(fi.name) == 0 || fi.name[0] == '.' do continue
		full := fmt.tprintf("%s/%s", plugin_dir, fi.name)
		if fi.type == .Directory {
			if len(best_real) == 0 || cmd_codex_version_cmp(fi.name, best_real) > 0 {
				best_real, best_real_path = fi.name, full
			}
			continue
		}
		if st, serr := os.stat(full, context.temp_allocator); serr == nil && st.type == .Directory {
			if len(best_any) == 0 || cmd_codex_version_cmp(fi.name, best_any) > 0 {
				best_any, best_any_path = fi.name, full
			}
		}
	}
	if len(best_real_path) > 0 do return best_real_path, true
	if len(best_any_path) > 0 do return best_any_path, true
	return "", false
}

// Codex reads `.codex-plugin/plugin.json` or `.claude-plugin/plugin.json` from the cached version
// directory; plugins without a manifest are ignored by Codex.
@(private = "file")
cmd_codex_plugin_manifest :: proc(ver_dir, fallback_name: string) -> (ns: string, dirs: [dynamic]string, ok: bool) {
	manifest_paths := [2]string{
		fmt.tprintf("%s/.codex-plugin/plugin.json", ver_dir),
		fmt.tprintf("%s/.claude-plugin/plugin.json", ver_dir),
	}
	obj: json.Object
	for mp in manifest_paths {
		data, err := os.read_entire_file_from_path(mp, context.temp_allocator)
		if err != nil do continue
		v, perr := json.parse(data, allocator = context.temp_allocator)
		if perr != .None do continue
		if o, is_o := v.(json.Object); is_o {
			obj = o
			ok = true
			break
		}
	}
	if !ok do return "", nil, false
	ns = strings.trim_space(json_obj_str(obj, "name", ""))
	if len(ns) == 0 do ns = fallback_name
	dirs = make([dynamic]string, 0, 2, context.temp_allocator)
	if sv, has := obj["skills"]; has {
		#partial switch x in sv {
		case json.String:
			if rel, rok := cmd_safe_rel_path(x); rok {
				append(&dirs, len(rel) > 0 ? fmt.tprintf("%s/%s", ver_dir, rel) : ver_dir)
			}
		case json.Array:
			for el in x {
				if es, is_s := el.(json.String); is_s {
					if rel, rok := cmd_safe_rel_path(es); rok {
						append(&dirs, len(rel) > 0 ? fmt.tprintf("%s/%s", ver_dir, rel) : ver_dir)
					}
				}
			}
		}
	}
	if len(dirs) == 0 do append(&dirs, fmt.tprintf("%s/skills", ver_dir))
	return ns, dirs, true
}

// Enabled Codex plugins under `<codex_home>/plugins/cache/<marketplace>/<plugin>/<version>/`.
@(private = "file")
cmd_scan_codex_plugins :: proc(items: ^[dynamic]Agent_Command, codex_home: string) {
	if len(codex_home) == 0 do return
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/config.toml", codex_home), context.temp_allocator)
	if err != nil do return
	plugins := cmd_codex_enabled_plugins(string(data))
	for p in plugins {
		plug, mkt := p[0], p[1]
		plug_cache := fmt.tprintf("%s/plugins/cache/%s/%s", codex_home, mkt, plug)
		ver_dir, vok := cmd_codex_plugin_latest_dir(plug_cache)
		if !vok do continue
		ns, skill_dirs, mok := cmd_codex_plugin_manifest(ver_dir, plug)
		if !mok do continue
		for sd in skill_dirs {
			cmd_scan_skills_ns(items, sd, ns, true, 0)
		}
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
		_, desc, hint, user_only, _ := cmd_frontmatter_full(fi.fullpath)
		cmd_add(items, len(ns) > 0 ? fmt.tprintf("%s:%s", ns, stem) : stem, desc, hint, fi.fullpath, false, user_only)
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
			cmd_scan_skills(&items, fmt.tprintf("%s/.claude/skills", d), true)
			cmd_scan_claude_commands(&items, fmt.tprintf("%s/.claude/commands", d), "", 0)
		}
		if len(user) > 0 {
			cmd_scan_skills(&items, fmt.tprintf("%s/skills", user), true)
			cmd_scan_claude_commands(&items, fmt.tprintf("%s/commands", user), "", 0)
		}
	case "codex":
		for d in dirs {
			cmd_scan_skills(&items, fmt.tprintf("%s/.codex/skills", d), true)
			cmd_scan_skills(&items, fmt.tprintf("%s/.agents/skills", d), true)
		}
		ch := cmd_codex_home_dir(home, codex_home)
		if len(ch) > 0 do cmd_scan_skills(&items, fmt.tprintf("%s/skills", ch), true)
		if len(home) > 0 do cmd_scan_skills(&items, fmt.tprintf("%s/.agents/skills", home), true)
		if len(ch) > 0 do cmd_scan_codex_plugins(&items, ch)
		cmd_add_codex_builtins(&items)
	}
	return items
}

// ── Daemon ───────────────────────────────────────────────────────────────────

// The list for agent + cwd (caller holds g_cmd_daemon.mu): the agent's own, else a disk scan (Claude: plus its own commands
// from its last list anywhere). Scans at most every CMD_DISK_TTL_MS.
cmd_daemon_list :: proc(agent, cwd: string) -> ^Agent_Cmd_Entry {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	c := &g_cmd_daemon
	e := cmd_cache_find(c, agent, cwd)
	if e != nil {
		fresh_disk := live_now_ms() - e.at_ms < CMD_DISK_TTL_MS
		if e.from_agent {
			// If Codex's config.toml changed since the last turn (e.g. a plugin was enabled),
			// rescan disk so newly enabled plugin skills appear before the next turn runs.
			if agent != "codex" || fresh_disk || cmd_codex_config_mtime_ns() == e.config_mtime_ns {
				return e
			}
		} else if fresh_disk {
			return e
		}
	}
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
	out := cmd_cache_put(c, agent, cwd, items, false)
	if agent == "codex" do out.config_mtime_ns = cmd_codex_config_mtime_ns()
	return out
}

// The agent said what it has: keep it and tell the apps.
cmd_daemon_update :: proc(d: ^Daemon, agent, cwd: string, items: [dynamic]Agent_Command) {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	sync.guard(&g_cmd_daemon.mu)
	e := cmd_cache_put(&g_cmd_daemon, agent, cwd, items, true)
	if agent == "codex" do e.config_mtime_ns = cmd_codex_config_mtime_ns()
	cmd_daemon_broadcast(d, e)
}

cmd_daemon_broadcast :: proc(d: ^Daemon, e: ^Agent_Cmd_Entry) {
	if d == nil || e == nil do return
	line := cmd_event_json(e)
	for &c in d.clients do if daemon_client_hears(&c) do _ = daemon_send_line(c.fd, line) // apps only: nothing on the phone changes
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
	plugins_daemon_sync(d)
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
	put :: proc(sb: ^strings.Builder, it: ^Agent_Command, n: ^int) {
		if n^ > 0 do strings.write_byte(sb, ',')
		n^ += 1
		strings.write_string(sb, `{"name":`)
		json_write_str(sb, it.name)
		if len(it.desc) > 0 {
			strings.write_string(sb, `,"desc":`)
			json_write_str(sb, it.desc)
		}
		if len(it.hint) > 0 {
			strings.write_string(sb, `,"hint":`)
			json_write_str(sb, it.hint)
		}
		strings.write_byte(sb, '}')
	}
	for &it in e.items do if cmd_visible(e.agent, &it) do put(&sb, &it, &n)
	// Plugins' skills the agent hasn't named itself. Pi lists them under its own names once it has run.
	if e.agent != PI_MODEL_BASE {
		for &s in plugin_skills_each() do for &it in s.list do if !cmd_has(e.items[:], it.name) do put(&sb, &it, &n)
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

// Skills of a plugin that is off or gone: no agent has them any more, whatever its last list said.
cmd_daemon_forget :: proc(d: ^Daemon, names: []string) {
	sync.guard(&g_cmd_daemon.mu)
	for &e in g_cmd_daemon.entries {
		for i := len(e.items) - 1; i >= 0; i -= 1 do if slice.contains(names, e.items[i].name) {
			cmd_item_destroy(&e.items[i])
			ordered_remove(&e.items, i)
		}
		cmd_daemon_broadcast(d, &e)
	}
}

// The "/names" written in a message, at its start or after a space or line break, each once (temp).
cmd_names_in :: proc(text: string) -> []string {
	out := make([dynamic]string, 0, 2, context.temp_allocator)
	for i := 0; i < len(text); i += 1 {
		if text[i] != '/' || (i > 0 && text[i - 1] > ' ') do continue
		end := i + 1
		for end < len(text) && cmd_name_byte(text[end]) do end += 1
		name := text[i + 1:end]
		i = end - 1
		if len(name) == 0 || (end < len(text) && text[end] > ' ') do continue
		if !slice.contains(out[:], name) do append(&out, name)
	}
	return out[:]
}

// The skills a Codex message names with `/name` (at the start or after a space or line break),
// each once, in the order written. Names that are not skills stay plain text.
cmd_codex_skills_in :: proc(text, cwd: string) -> []Agent_Command {
	context.allocator = runtime.heap_allocator() // the lists outlive the call
	out := make([dynamic]Agent_Command, 0, 2, context.temp_allocator)
	sync.guard(&g_cmd_daemon.mu)
	e := cmd_daemon_list("codex", cwd)
	if e == nil do return nil
	next: for want in cmd_names_in(text) {
		for &it in e.items do if it.name == want && len(it.path) > 0 {
			append(&out, Agent_Command{name = strings.clone(it.name, context.temp_allocator), path = strings.clone(it.path, context.temp_allocator)})
			continue next
		}
		// A plugin's, before Codex has listed it.
		if c, ok := plugin_skill_find(want); ok do append(&out, Agent_Command{name = strings.clone(c.name, context.temp_allocator), path = strings.clone(c.path, context.temp_allocator)})
	}
	return out[:]
}

// The Claude skills & custom slash commands known in `cwd` (for mid-message `/skill` dispatch
// in ask_user.odin). Excludes Claude's own built-in CLI commands (like `/compact`, `/goal`),
// which Claude only executes when they open the prompt.
cmd_claude_skills_for :: proc(cwd: string, allocator := context.temp_allocator) -> []Claude_Skill_Target {
	out := make([dynamic]Claude_Skill_Target, 0, 16, allocator)
	has_name :: proc(list: []Claude_Skill_Target, name: string) -> bool {
		for &it in list do if it.name == name do return true
		return false
	}
	{
		context.allocator = runtime.heap_allocator()
		sync.guard(&g_cmd_daemon.mu)
		e := cmd_daemon_list("claude", cwd)
		if e != nil {
			for &it in e.items {
				if it.builtin && !it.skill do continue
				if len(it.name) == 0 || has_name(out[:], it.name) do continue
				append(&out, Claude_Skill_Target{
					name                 = strings.clone(it.name, allocator),
					path                 = strings.clone(it.path, allocator),
					user_invocation_only = it.user_invocation_only,
				})
			}
		}
	}
	for &s in plugin_skills_each() {
		for &it in s.list {
			if len(it.name) == 0 || has_name(out[:], it.name) do continue
			append(&out, Claude_Skill_Target{
				name = strings.clone(it.name, allocator),
				path = strings.clone(it.path, allocator),
			})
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
	sync.guard(&g_cmd_gui.mu) // sent messages look names up while they draw (command_pill.odin)
	_ = cmd_cache_put(&g_cmd_gui, agent, json_obj_str(obj, "cwd", ""), items, true)
	cmd_names_rev_update()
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
