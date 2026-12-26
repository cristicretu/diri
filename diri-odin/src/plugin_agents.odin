package diri

// What plugins give to every agent: skills and MCP servers (docs/plugins.md).
//
// Skills. A copy of each plugin's skills, and of nothing else in it, goes to a folder of its own with
// the small file that makes it a Claude plugin. (Given the plugin's real folder, an agent would also
// load hooks and commands that nobody was asked about.) Claude and Codex take that folder and call a
// skill "acme-review:release"; Pi takes it and uses its own names. For the other agents Diri lists
// the skills in the "/" menu and adds the text of one to a message that names it.
//
// MCP servers join the list that every agent already gets, marked as the plugin's (mcpx_config.odin).
//
// Only agents on this computer get skills: on another one the folder isn't there.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

PLUGIN_SKILL_TEXT_MAX :: 64 << 10 // of a SKILL.md put into a message

Plugin_Skills :: struct {
	id:   string,
	dir:  string,                 // ~/.diri-odin/plugin-skills/<id>-<what is in it>
	list: [dynamic]Agent_Command, // `name` as agents know it, `path` its SKILL.md in `dir`
}

// What the plugins that are on have. Kept by each thread that starts agents: the daemon's loop, and
// whoever opens terminals.
Plugin_Agents :: struct {
	root:    string,
	lock:    Plugin_Lock_Stamp,
	looked:  bool,
	folders: bool,   // one is run from its author's folder, which changes without a word
	stamp:   string, // of all below
	skills:  [dynamic]Plugin_Skills,
	servers: [dynamic]Mcpx_Plugin_Server,
	off:     [dynamic]string, // plugins that are here, but not on
}

@(private = "file", thread_local)
g_plugin_agents: Plugin_Agents

// What the daemon last acted on, whoever has looked since.
@(private = "file", thread_local)
g_plugins_told: struct {
	any:    bool,
	stamp:  string,
	skills: [dynamic]string,
}

@(private = "file")
skills_root :: proc() -> string {
	return pjoin(diri_ensure_data_dir(), "plugin-skills")
}

@(private = "file")
agents_clear :: proc(p: ^Plugin_Agents) {
	for &s in p.skills {
		delete(s.id)
		delete(s.dir)
		cmd_items_destroy(&s.list)
	}
	for w in p.servers {
		for t in ([?]string{w.key, w.name, w.url, w.command}) do delete(t)
		for a in w.args do delete(a)
		delete(w.args)
	}
	for id in p.off do delete(id)
	delete(p.skills)
	delete(p.servers)
	delete(p.off)
	delete(p.stamp)
	delete(p.root)
	p^ = {}
}

// What there is now. One stat when nothing changed since the last time.
@(private = "file")
plugin_agents_look :: proc() -> (p: ^Plugin_Agents) {
	context.allocator = runtime.heap_allocator()
	p = &g_plugin_agents
	root, lock := plugins_root_dir(), plugin_lock_stamp()
	if p.looked && p.root == root && p.lock == lock && !p.folders do return

	now := Plugin_Agents{root = strings.clone(root), lock = lock, looked = true}
	b := strings.builder_make(context.temp_allocator)
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	for &e in lf.entries {
		has := false
		for perm in e.approved_perms do if perm == "skills" || strings.has_prefix(perm, "server:") do has = true
		if e.enabled && !has do continue // nothing for agents: its files needn't be read
		files, m, why := plugin_files_verified(&e)
		if len(why) > 0 || !e.enabled {
			if len(why) == 0 do plugin_manifest_destroy(&m)
			append(&now.off, strings.clone(e.id))
			fmt.sbprintf(&b, "off %s\n", e.id)
			continue
		}
		defer plugin_manifest_destroy(&m)
		if e.source == PLUGIN_FROM_FOLDER do now.folders = true
		if s, ok := skills_copy(files, &m); ok {
			append(&now.skills, s)
			fmt.sbprintf(&b, "%s\n", s.dir)
		}
		for &s in m.servers {
			w := Mcpx_Plugin_Server{key = fmt.aprintf("%s/%s", m.id, s.name), name = strings.clone(s.name), url = strings.clone(s.url), command = strings.clone(s.command)}
			args := make([]string, len(s.args))
			for a, i in s.args do args[i] = strings.clone(a)
			w.args = args
			append(&now.servers, w)
			fmt.sbprintf(&b, "%s %s %s %q\n", w.key, w.url, w.command, w.args)
		}
	}
	now.stamp = strings.clone(strings.to_string(b))
	agents_clear(p)
	p^ = now
	return
}

// The folder with `m`'s skills and nothing else. It is named after what is in it and never changes,
// so an agent that is reading one keeps it; the ones nobody uses go when Diri starts.
@(private = "file")
skills_copy :: proc(files: []Plugin_File, m: ^Plugin_Manifest) -> (s: Plugin_Skills, ok: bool) {
	if !plugin_perm_has(&m.perms, "skills") do return
	names := plugin_files_skills(files)
	if len(names) == 0 do return
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"name":`)
	json_write_str(&b, m.id)
	strings.write_string(&b, `,"version":`)
	json_write_str(&b, m.version)
	strings.write_string(&b, `,"description":`)
	json_write_str(&b, m.description)
	strings.write_string(&b, "}\n")
	list := make([dynamic]Plugin_File, context.temp_allocator)
	append(&list, Plugin_File{".claude-plugin/plugin.json", transmute([]u8)strings.to_string(b)})
	for f in files do if strings.has_prefix(f.rel, "skills/") do append(&list, f)

	dir := pjoin(skills_root(), fmt.tprintf("%s-%s", m.id, plugin_files_digest(list[:])[:16]))
	if !os.exists(dir) {
		_ = os.make_directory_all(skills_root())
		if !plugin_files_write(list[:], dir) && !os.exists(dir) do return // another Diri process may have been first
	}
	s.id, s.dir = strings.clone(m.id), strings.clone(dir)
	for name in names {
		data, _ := plugin_file(files, fmt.tprintf("skills/%s/SKILL.md", name))
		_, desc, _, _ := cmd_frontmatter_parse(string(data))
		append(&s.list, Agent_Command{
			name  = fmt.aprintf("%s:%s", m.id, name),
			desc  = strings.clone(plugin_clean_text(desc, 200)),
			path  = strings.clone(pjoin(dir, "skills", name, "SKILL.md")),
			skill = true,
		})
	}
	return s, true
}

// Tests: a thread runs one after another, each with a home of its own.
plugin_agents_forget :: proc() {
	context.allocator = runtime.heap_allocator()
	agents_clear(&g_plugin_agents)
	for name in g_plugins_told.skills do delete(name)
	delete(g_plugins_told.skills)
	delete(g_plugins_told.stamp)
	g_plugins_told = {}
}

// ── Daemon ───────────────────────────────────────────────────────────────────

// Daemon loop: when it starts, when the app says a plugin was allowed, turned on or off or removed
// (`by_person`), and before an agent runs.
plugins_daemon_sync :: proc(d: ^Daemon, by_person := false) {
	p, told := plugin_agents_look(), &g_plugins_told
	if told.any && told.stamp == p.stamp do return
	context.allocator = runtime.heap_allocator()
	gone := make([dynamic]string, context.temp_allocator)
	for name in told.skills {
		if _, still := plugin_skill_find(name); !still do append(&gone, strings.clone(name, context.temp_allocator))
		delete(name)
	}
	clear(&told.skills)
	for &s in p.skills do for &c in s.list do append(&told.skills, strings.clone(c.name))
	replace_str(&told.stamp, p.stamp)
	told.any = true
	cmd_daemon_forget(d, gone[:])
	if d.prewarm.active do prewarm_clear(d) // it was started with what there was before
	mcpx_plugins_apply(d, p.servers[:], p.off[:], by_person)
}

// Copies of skills that are no longer the ones in use. Only when the daemon starts: an agent may be
// reading one at any other time.
plugin_skills_sweep :: proc() {
	p := plugin_agents_look()
	entries, err := os.read_all_directory_by_path(skills_root(), context.temp_allocator)
	if err != nil do return
	next: for fi in entries {
		for &s in p.skills do if filepath.base(s.dir) == fi.name do continue next
		_ = os.remove_all(pjoin(skills_root(), fi.name))
	}
}

// The app: tell the daemon to look now.
plugins_client_changed :: proc(app: ^App_State) {
	_ = daemon_client_write_line(&app.client, `{"op":"plugins_changed"}`)
}

// The name of the plugin a server came with ("acme-review/linear"), "" when it came with none.
plugin_server_from :: proc(key: string) -> string {
	id, _, _ := strings.partition(key, "/")
	if len(id) == 0 do return ""
	e := plugin_entry(id)
	return e != nil ? e.name : id
}

// ── Agents ───────────────────────────────────────────────────────────────────

// The folders of the plugins that are on (temp).
plugin_skill_dirs :: proc() -> []string {
	p := plugin_agents_look()
	out := make([dynamic]string, 0, len(p.skills), context.temp_allocator)
	for &s in p.skills do append(&out, strings.clone(s.dir, context.temp_allocator))
	return out[:]
}

Plugin_Skill_Agent :: enum u8 {
	Claude,
	Pi,
}

// What makes an agent load them. Codex is told over its connection instead (codex_server.odin).
plugin_skill_args :: proc(args: ^[dynamic]string, agent: Plugin_Skill_Agent) {
	for dir in plugin_skill_dirs() do switch agent {
	case .Claude: append(args, "--plugin-dir", dir)
	case .Pi:     append(args, "--skill", pjoin(dir, "skills"))
	}
}

// Every skill of the plugins that were on at the last look.
plugin_skills_each :: proc() -> []Plugin_Skills {return g_plugin_agents.skills[:]}

plugin_skill_find :: proc(name: string) -> (^Agent_Command, bool) {
	for &s in g_plugin_agents.skills do for &c in s.list do if c.name == name do return &c, true
	return nil, false
}

// Agents that can't be given a folder read a skill in the message that names it.
plugin_skills_in_text :: proc(spec: Model_Spec) -> bool {
	switch spec.provider {
	case .Claude, .Codex: return false
	case .Gemini, .Grok:  return true
	case .Acp:            return !pi_is_model(spec.id)
	}
	return false
}

// `text`, then each skill it names with "/plugin:skill", written out (temp).
plugin_skills_expand :: proc(text: string) -> string {
	if strings.index_byte(text, '/') < 0 || strings.index_byte(text, ':') < 0 do return text
	_ = plugin_agents_look()
	b: strings.Builder
	for name in cmd_names_in(text) {
		c, ok := plugin_skill_find(name)
		if !ok do continue
		data, err := os.read_entire_file_from_path(c.path, context.temp_allocator)
		if err != nil do continue
		if b.buf == nil {
			b = strings.builder_make(context.temp_allocator)
			strings.write_string(&b, text)
		}
		body := string(data)
		if strings.has_prefix(body, "---") {
			if end := strings.index(body[3:], "\n---"); end >= 0 {
				rest := body[3 + end + 4:]
				nl := strings.index_byte(rest, '\n')
				body = nl >= 0 ? rest[nl + 1:] : ""
			}
		}
		body = strings.trim_space(body)
		body = body[:utf8_prefix_len(body, PLUGIN_SKILL_TEXT_MAX)]
		fmt.sbprintf(&b, "\n\n<skill name=\"%s\" folder=\"%s\">\n%s\n</skill>", name, pjoin(c.path, ".."), body)
	}
	return b.buf == nil ? text : strings.to_string(b)
}
