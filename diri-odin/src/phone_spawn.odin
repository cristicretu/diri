package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import rp "../rproto"

// What the phone can start, and starting it. Claude, Codex and Gemini start as Odin chats; other
// agents and the shell as terminals. On a host the same, over the host's own link.

PHONE_SPAWN_AGENTS := [?]Tui_Agent_Kind{
	.Claude, .Codex, .Cursor, .Gemini, .OpenCode, .Amp, .Antigravity, .Copilot, .Pi, .Droid, .Aider,
	.Cline, .Devin, .Grok, .Hermes, .Kilo, .Kimi, .Kiro, .Maki, .Qoder,
}

@(private = "file")
is_chat_kind :: proc(k: Tui_Agent_Kind) -> bool {
	return k == .Claude || k == .Codex || k == .Gemini
}

// ── Agents, models, projects ─────────────────────────────────────────────────

phone_find_bin :: proc(name: string) -> string {
	for d in acp_search_dirs() {
		p := fmt.tprintf("%s/%s", d, name)
		fi, err := os.stat(p, context.temp_allocator)
		if err == nil && fi.type != .Directory && (.Execute_User in fi.mode || .Execute_Other in fi.mode) && !bin_is_agy_editor(name, p) do return p
	}
	home := os.get_env("HOME", context.temp_allocator)
	for rel in ([?]string{".local/bin", ".claude/local", ".bun/bin", ".cursor/bin", ".opencode/bin", ".amp/bin"}) {
		p := fmt.tprintf("%s/%s/%s", home, rel, name)
		if os.is_file(p) && !bin_is_agy_editor(name, p) do return p
	}
	return ""
}

@(private = "file")
known_host :: proc(host: string) -> bool {
	f := phone_files()
	defer phone_files_done(f)
	for h in f.hosts do if h.name == host do return remote_valid_target(host)
	return false
}

// Octal-escapes bytes outside safe path characters so `arg` never contains cmd.exe or sh
// metacharacters (&, |, <, >, %, ^, quotes, $) even before we know whether the host runs cmd.exe.
// Uses \0OOO (POSIX printf "%b" syntax) so adjacent digits cannot be absorbed into the octal escape.
phone_host_sh_escape :: proc(s: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, len(s) + 8, allocator)
	for b in transmute([]u8)s {
		switch b {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '/', '~', '+', '-':
			strings.write_byte(&sb, b)
		case:
			fmt.sbprintf(&sb, "\\0%03o", b)
		}
	}
	return strings.to_string(sb)
}

// Lists subdirectories of $1 (encoded with phone_host_sh_escape). Deliberately avoids &&, ||, &, |,
// <, >, ^ and single quotes so if a Windows SSH host hands this line to cmd.exe before falling back
// to PowerShell, cmd.exe fails on `exec` with exit code 1 instead of executing `|| exit 3` or splitting commands.
PHONE_DIRS_UNIX_SCRIPT :: `p=$(printf "%b" "$1"); case "$p" in "~") cd ;; "~/"*) if cd; then cd -- "./${p#"~/"}"; else false; fi ;; /*) cd -- "$p" ;; *) false ;; esac; if [ $? -ne 0 ]; then exit 3; fi; pwd; for d in */; do if [ -d "$d" ]; then echo "${d%/}"; fi; done; exit 0`

// Runs a fixed script on a host the app knows, with one argument. Never a shell string from the phone.
// A host that is there but has no `sh` gets `windows`, the same question for PowerShell.
@(private = "file")
host_script :: proc(host, script, arg, windows: string, direct_windows := false) -> (string, bool) {
	if direct_windows {
		out, code, ok := phone_run(remote_ssh_argv(host, remote_windows_command(windows)), "", 1 << 20, 30_000, &g_phone.stopping)
		return out, ok && code == 0
	}
	q, _ := strings.replace_all(arg, "'", `'\''`, context.temp_allocator)
	errs: string
	out, code, ok := phone_run(remote_ssh_argv(host, fmt.tprintf(`exec /bin/sh -c '%s' sh '%s'`, script, q)), "", 1 << 20, 20_000, &g_phone.stopping, &errs)
	if ok && code != 3 && remote_ssh_let_in(code, remote_ssh_words(errs)) && len(strings.trim_space(out)) == 0 {
		out, code, ok = phone_run(remote_ssh_argv(host, remote_windows_command(windows)), "", 1 << 20, 30_000, &g_phone.stopping)
	}
	return out, ok && code == 0
}

phone_agents :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	host, _ := phone_query(r, "host")
	found := make([]string, len(PHONE_SPAWN_AGENTS), context.temp_allocator)
	if len(host) > 0 {
		if !known_host(host) {
			phone_error(res, 404, "that host isn't set up on your Mac")
			return
		}
		names := strings.builder_make(context.temp_allocator)
		bins := make([dynamic]string, context.temp_allocator)
		for k in PHONE_SPAWN_AGENTS {
			strings.write_byte(&names, ' ')
			strings.write_string(&names, string(term_manifest_binary(k)))
			append(&bins, string(term_manifest_binary(k)))
		}
		// The login shell's PATH, as an agent started there gets it.
		out, ok := host_script(host, REMOTE_AGENTS_SCRIPT, strings.to_string(names), remote_windows_agents_script(bins[:]))
		if !ok {
			phone_error(res, 502, fmt.tprintf("couldn't reach %s", host))
			return
		}
		for line in strings.split_lines_iterator(&out) {
			base := line[strings.last_index_byte(line, '/') + 1:]
			for k, i in PHONE_SPAWN_AGENTS do if base == string(term_manifest_binary(k)) do found[i] = line
		}
	} else do for k, i in PHONE_SPAWN_AGENTS {
		found[i] = phone_find_bin(string(term_manifest_binary(k)))
		if len(found[i]) == 0 && k == .Gemini do found[i] = phone_find_bin("agy")
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"agents":[`)
	for k, i in PHONE_SPAWN_AGENTS {
		strings.write_string(&sb, `{"kind":`)
		phone_json_str(&sb, phone_kind_id(k))
		strings.write_string(&sb, `,"binary":`)
		phone_json_str(&sb, string(term_manifest_binary(k)))
		strings.write_string(&sb, `,"path":`)
		if len(found[i]) > 0 do phone_json_str(&sb, found[i])
		else do strings.write_string(&sb, "null")
		strings.write_string(&sb, "},")
	}
	strings.write_string(&sb, `{"kind":"shell","binary":"","path":null}]}`)
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
Text :: struct {
	sb: strings.Builder, // heap
}

phone_provider_id :: proc(p: Agent_Provider) -> string {
	names := [Agent_Provider]string{.Claude = "claude", .Codex = "codex", .Gemini = "gemini", .Grok = "grok", .Acp = "acp"}
	return names[p]
}

phone_models :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	q: Text
	q.sb = strings.builder_make()
	defer strings.builder_destroy(&q.sb)
	reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Text) {
		phone_refresh_models(d)
		strings.write_string(&q.sb, `{"models":[`)
		n_out := 0
		for &m in model_catalog_slice() {
			if m.more do continue // the phone has one flat list
			if n_out > 0 do strings.write_byte(&q.sb, ',')
			n_out += 1
			strings.write_string(&q.sb, `{"id":`)
			phone_json_str(&q.sb, m.id)
			strings.write_string(&q.sb, `,"label":`)
			phone_json_str(&q.sb, m.label)
			fmt.sbprintf(&q.sb, `,"provider":"%s","available":%v,"efforts":[`, phone_provider_id(m.provider), model_provider_status(m.provider) != .Unavailable)
			lv: [16]Effort_Level
			n := effort_options(m, &lv)
			for e, j in lv[:n] {
				if j > 0 do strings.write_byte(&q.sb, ',')
				phone_json_str(&q.sb, effort_wire(e))
			}
			strings.write_byte(&q.sb, ']')
			if m.default_effort != .Default {
				strings.write_string(&q.sb, `,"defaultEffort":`)
				phone_json_str(&q.sb, effort_wire(m.default_effort))
			}
			if cur := phone_effort(nil, m); cur != .Default {
				strings.write_string(&q.sb, `,"effort":`)
				phone_json_str(&q.sb, effort_wire(cur))
			}
			if len(m.tiers) > 0 {
				strings.write_string(&q.sb, `,"tiers":[`)
				for tier, ti in m.tiers {
					if ti > 0 do strings.write_byte(&q.sb, ',')
					strings.write_string(&q.sb, `{"id":`)
					phone_json_str(&q.sb, tier.id)
					strings.write_string(&q.sb, `,"name":`)
					phone_json_str(&q.sb, tier.name)
					strings.write_byte(&q.sb, '}')
				}
				strings.write_byte(&q.sb, ']')
			}
			strings.write_byte(&q.sb, '}')
		}
		strings.write_string(&q.sb, `],"default":`)
		phone_json_str(&q.sb, len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : model_default_id())
		strings.write_byte(&q.sb, '}')
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	phone_ok(res, strings.to_string(q.sb))
}

@(private = "file")
Project :: struct {
	id, name, root: string,
	used: i64,
}

@(private = "file")
Projects :: struct {
	al:   mem.Allocator,
	list: [dynamic]Project,
}

phone_projects :: proc(res: ^Phone_Response) {
	arena: mem.Dynamic_Arena
	q: Projects
	q.al = phone_arena_begin(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	q.list = make([dynamic]Project, 0, 32, q.al)
	reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Projects) {
		for &g, i in d.state.groups {
			p := Project{id = strings.clone(phone_group_id(&g), q.al), name = strings.clone(g.name, q.al), root = strings.clone(g.path, q.al)}
			for &th in d.state.threads do if th.group_idx == i do p.used = max(p.used, th.updated_at)
			append(&q.list, p)
		}
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	for t in phone_term_rows() do for &p in q.list do if p.id == strings.trim_right(t.project, "/") do p.used = max(p.used, t.sort_ts)
	slice.stable_sort_by(q.list[:], proc(a, b: Project) -> bool {return a.used > b.used})
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"projects":[`)
	for p, i in q.list {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"id":`)
		phone_json_str(&sb, p.id)
		strings.write_string(&sb, `,"name":`)
		phone_json_str(&sb, p.name)
		strings.write_string(&sb, `,"root":`)
		phone_json_str(&sb, p.root)
		if p.used > 0 do fmt.sbprintf(&sb, `,"lastUsedAt":%d`, p.used * 1000)
		if br := phone_git_branch(p.root); len(br) > 0 {
			strings.write_string(&sb, `,"branch":`)
			phone_json_str(&sb, br)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	phone_ok(res, strings.to_string(sb))
}

// ── Folders ──────────────────────────────────────────────────────────────────

PHONE_DIRS_MAX :: 512

phone_expand_home :: proc(p: string) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	if p == "~" || len(p) == 0 do return home
	if strings.has_prefix(p, "~/") do return fmt.tprintf("%s/%s", home, p[2:])
	return p
}

phone_directories :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	host, _ := phone_query(r, "host")
	path, has := phone_query(r, "path")
	if !has || len(path) == 0 do path = "~"
	for c in transmute([]u8)path do if c < 0x20 || c == 0x7f {
		phone_error(res, 400, "that isn't a folder path")
		return
	}
	names := make([dynamic]string, context.temp_allocator)
	full := ""
	if len(host) > 0 {
		if !known_host(host) {
			phone_error(res, 404, "that host isn't set up on your Mac")
			return
		}
		if strings.contains(path, `\`) {
			phone_error(res, 400, "that isn't a folder path")
			return
		}
		win_drive := rp.is_abs(path) && !strings.has_prefix(path, "/")
		out, ok := host_script(host, PHONE_DIRS_UNIX_SCRIPT, phone_host_sh_escape(path), remote_windows_folders_script(path), direct_windows = win_drive)
		if !ok {
			phone_error(res, 502, fmt.tprintf("couldn't open that folder on %s", host))
			return
		}
		i := 0
		for line in strings.split_lines_iterator(&out) {
			if i == 0 do full = line
			else if len(line) > 0 do append(&names, line)
			i += 1
		}
	} else {
		full = phone_expand_home(path)
		if !path_abs(full) {
			phone_error(res, 400, "that isn't a folder path")
			return
		}
		if len(full) > 1 do full = strings.trim_right(full, "/")
		if len(full) == 0 do full = "/"
		ents, err := os.read_all_directory_by_path(full, context.temp_allocator)
		if err != nil {
			phone_error(res, 404, "that folder isn't there, or Diri may not read it")
			return
		}
		for e in ents {
			if strings.has_prefix(e.name, ".") do continue
			if e.type == .Directory || (e.type == .Symlink && os.is_dir(e.fullpath)) do append(&names, e.name)
		}
	}
	slice.sort_by(names[:], proc(a, b: string) -> bool {
		return strings.to_lower(a, context.temp_allocator) < strings.to_lower(b, context.temp_allocator)
	})
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"path":`)
	phone_json_str(&sb, full)
	if full != "/" {
		i := strings.last_index_byte(full, '/')
		strings.write_string(&sb, `,"parent":`)
		phone_json_str(&sb, i <= 0 ? "/" : full[:i])
	}
	strings.write_string(&sb, `,"entries":[`)
	for n, i in names {
		if i == PHONE_DIRS_MAX do break
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"name":`)
		phone_json_str(&sb, n)
		strings.write_string(&sb, `,"path":`)
		phone_json_str(&sb, full == "/" ? fmt.tprintf("/%s", n) : fmt.tprintf("%s/%s", full, n))
		strings.write_byte(&sb, '}')
	}
	fmt.sbprintf(&sb, `],"truncated":%v}`, len(names) > PHONE_DIRS_MAX)
	phone_ok(res, strings.to_string(sb))
}

// ── Starting a session ───────────────────────────────────────────────────────

@(private = "file")
Spawn :: struct {
	kind:    Tui_Agent_Kind,
	chat:    bool,
	cwd, project, host, prompt, title, model, effort, perm, once, space: string,
	atts:    []string,
	cols:    int, // a terminal's width; 0 = 120
	// out
	id:      string, // heap
	err:     string,
	had:     bool,
}

phone_spawn :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	q := Spawn{
		host = strings.trim_space(json_obj_str(o, "host", "")), prompt = strings.trim_space(json_obj_str(o, "prompt", "")),
		title = phone_clip(strings.trim_space(json_obj_str(o, "title", "")), 200), model = json_obj_str(o, "model", ""),
		effort = json_obj_str(o, "effort", ""), perm = json_obj_str(o, "permMode", ""), once = json_obj_str(o, "id", ""),
	}
	if json_obj_str(o, "kind", "") == "note" {
		phone_note_new(o, res) // phone_notes.odin
		return
	}
	surface := json_obj_str(o, "surface", "")
	kind := json_obj_str(o, "kind", surface == "chat" ? "claude-code" : "")
	known: bool
	q.kind, known = phone_kind_from_id(kind)
	if !known {
		phone_error(res, 400, "unknown agent")
		return
	}
	q.chat = surface == "chat" || (surface != "terminal" && is_chat_kind(q.kind))
	if len(q.once) > 0 && (!journal_jid_ok(q.once) || len(q.once) > 40) {
		phone_error(res, 400, "id must be 3 to 40 letters, digits or dashes")
		return
	}
	if len(q.host) > 0 && !known_host(q.host) {
		phone_error(res, 404, "that host isn't set up on your Mac")
		return
	}
	aok: bool
	if q.atts, aok = phone_attachment_paths(o); !aok {
		phone_error(res, 400, "that picture isn't on your Mac any more")
		return
	}
	cwd := strings.trim_space(json_obj_str(o, "cwd", "~"))
	for c in transmute([]u8)cwd do if c < 0x20 || c == 0x7f {
		phone_error(res, 400, "that isn't a folder path")
		return
	}
	ledger := len(q.once) > 0 ? fmt.tprintf("spawn/%s", q.once) : ""
	if !phone_once_begin(ledger) {
		if id := spawned_before(q.once); len(id) > 0 do phone_spawned(res, id)
		else do phone_error(res, 409, "that session was already started")
		return
	}
	defer phone_once_end(ledger)

	worktree := json_obj_bool(o, "worktree", false)
	if requested := json_obj_str(o, "spaceID"); len(requested) > 0 {
		if !q.chat || worktree || len(q.host) > 0 || (len(q.prompt) == 0 && len(q.atts) == 0) {
			phone_error(res, 400, "Send a message to the space agent on this computer.")
			return
		}
		q.space = phone_space_chat_id(phone_data_dir(), requested)
		if len(q.space) == 0 || !space_chat_prepare(q.space) {
			phone_error(res, 409, "That space isn’t available.")
			return
		}
		q.cwd = space_chat_path(q.space)
	} else if len(q.host) == 0 {
		cwd = phone_expand_home(cwd)
		if len(cwd) == 0 || !path_abs(cwd) || !os.is_dir(cwd) {
			phone_error(res, 400, "that folder isn't on this Mac" when ODIN_OS == .Darwin else "that folder isn't on this computer")
			return
		}
		if len(cwd) > 1 do cwd = strings.trim_right(cwd, "/")
		q.cwd, q.project = cwd, cwd
		if worktree {
			base := strings.trim_space(json_obj_str(o, "base", "main"))
			path, err := phone_worktree(cwd, len(base) > 0 ? base : "main", strings.trim_space(json_obj_str(o, "branch", "")))
			if len(err) > 0 {
				phone_error(res, 400, err)
				return
			}
			q.cwd = path
		}
	} else {
		if worktree {
			phone_error(res, 400, "worktrees on a host aren't available from the phone yet")
			return
		}
		q.cwd = cwd
	}

	switch {
	case q.chat:
		if !phone_on_main(&q, spawn_chat) {
			phone_unavailable(res)
			return
		}
	case len(q.host) > 0: spawn_remote(&q)
	case: spawn_term(&q)
	}
	defer delete(q.id)
	if len(q.err) > 0 {
		phone_error(res, len(q.host) > 0 ? 502 : 500, q.err)
		return
	}
	phone_ledger_add(ledger)
	if len(q.once) > 0 {
		sync.mutex_lock(&g_spawned_mu)
		g_spawned[g_spawned_n % len(g_spawned)] = {}
		e := &g_spawned[g_spawned_n % len(g_spawned)]
		e.once_n, e.id_n = copy(e.once[:], q.once), copy(e.id[:], q.id)
		g_spawned_n += 1
		sync.mutex_unlock(&g_spawned_mu)
	}
	phone_spawned(res, strings.clone(q.id, context.temp_allocator))
	if !q.chat && len(q.prompt) > 0 && res.status == 200 do _ = type_prompt(q.id, q.prompt, q.kind)
}

@(private = "file")
g_spawned: [32]struct {
	once: [40]u8,
	id:   [64]u8,
	once_n, id_n: int,
}
@(private = "file")
g_spawned_n: int
@(private = "file")
g_spawned_mu: sync.Mutex

@(private = "file")
spawned_before :: proc(once: string) -> string {
	sync.mutex_guard(&g_spawned_mu)
	for &e in g_spawned do if e.once_n > 0 && string(e.once[:e.once_n]) == once do return strings.clone(string(e.id[:e.id_n]), context.temp_allocator)
	return ""
}

phone_spawned_row :: proc(res: ^Phone_Response, id: string) {
	phone_spawned(res, id)
}

phone_spawned :: proc(res: ^Phone_Response, id: string) {
	arena: mem.Dynamic_Arena
	al := phone_arena_begin(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	for i in 0 ..< 40 { // a terminal's row appears with its thread's next look
		l, ok := phone_list_build(al)
		if ok do for row in l.rows do if row.id == id {
			phone_ok(res, row.json)
			return
		}
		if !ok do break
		diri_sleep_ms(25)
	}
	phone_error(res, 500, "it started, but your Mac didn't list it yet")
}

@(private = "file")
group_for :: proc(d: ^Daemon, dir: string) -> int {
	best, best_n := -1, 0
	for &g, i in d.state.groups {
		p := strings.trim_right(g.path, "/")
		if len(p) == 0 || len(p) <= best_n do continue
		if dir == p || (strings.has_prefix(dir, p) && len(dir) > len(p) && dir[len(p)] == '/') do best, best_n = i, len(p)
	}
	return best
}

// The project a folder belongs to; a folder no project has becomes one, as it does on the Mac.
phone_ensure_group :: proc(d: ^Daemon, dir: string) -> int {
	if gi := group_for(d, dir); gi >= 0 do return gi
	if len(dir) < 2 || dir == os.get_env("HOME", context.temp_allocator) do return -1
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"add_group","name":`)
	phone_json_str(&sb, dir[strings.last_index_byte(dir, '/') + 1:])
	strings.write_string(&sb, `,"path":`)
	phone_json_str(&sb, dir)
	strings.write_byte(&sb, '}')
	phone_chat_line(d, strings.to_string(sb))
	return group_for(d, dir)
}

@(private = "file")
model_for :: proc(d: ^Daemon, q: ^Spawn) -> (Model_Spec, bool) {
	if len(q.model) > 0 {
		if m, ok := mention_resolve_model(q.model); ok do return m, true
		m := model_spec_by_id(q.model)
		return m, m.id == q.model
	}
	want := q.kind == .Codex ? Agent_Provider.Codex : q.kind == .Gemini ? Agent_Provider.Gemini : Agent_Provider.Claude
	def := model_spec_by_id(len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : model_default_id())
	if def.provider == want && len(d.state.prefs.default_model) > 0 do return def, true
	last, at := "", i64(-1) // else what this agent ran with last
	for &th in d.state.threads do if th.updated_at > at && len(th.host) == 0 && len(th.model_id) > 0 && model_spec_by_id(th.model_id).provider == want do last, at = th.model_id, th.updated_at
	if len(last) > 0 do return model_spec_by_id(last), true
	if def.provider == want do return def, true
	for m in model_catalog_slice() do if m.provider == want do return m, true
	if want == .Claude do return model_spec_by_id(CLAUDE_DEFAULT_MODEL_ID), true
	return {}, false
}

@(private = "file")
spawn_chat :: proc(d: ^Daemon, q: ^Spawn) {
	spec, ok := model_for(d, q)
	if !ok {
		q.err = len(q.model) > 0 ? "that model isn't available on your Mac" : "your Mac hasn't listed this agent's models yet. Open Diri there once"
		return
	}
	gi := len(q.host) > 0 || len(q.space) > 0 ? -1 : phone_ensure_group(d, q.project)
	before := make(map[string]bool, len(d.state.threads), context.temp_allocator)
	for &th in d.state.threads do before[strings.clone(th.id, context.temp_allocator)] = true
	prompt := len(q.prompt) > 0 || len(q.atts) > 0
	sb := strings.builder_make(context.temp_allocator)
	put :: proc(sb: ^strings.Builder, k, v: string) {
		fmt.sbprintf(sb, `,"%s":`, k)
		phone_json_str(sb, v)
	}
	if prompt do fmt.sbprintf(&sb, `{{"op":"send","thread_id":"t-%d-c%06x%s"`, diri_now_unix(), phone_next_seq() & 0xFFFFFF, len(q.space) > 0 ? fmt.tprintf("-s%s", q.space) : "")
	else do strings.write_string(&sb, `{"op":"open_session","kind":"chat"`)
	fmt.sbprintf(&sb, `,"group_idx":%d`, gi)
	put(&sb, "model_id", spec.id)
	e, has_e := effort_parse(q.effort)
	put(&sb, "effort", effort_wire(has_e ? effort_clamp(spec, e) : phone_effort(nil, spec)))
	put(&sb, "title", q.title)
	put(&sb, "perm_mode", q.perm)
	if len(q.host) > 0 {
		put(&sb, "cwd", "")
		put(&sb, "host", q.host)
		put(&sb, "remote_cwd", q.cwd)
	} else do put(&sb, "cwd", q.cwd)
	put(&sb, "prompt", q.prompt)
	if len(q.once) > 0 do put(&sb, "msg_id", q.once)
	strings.write_string(&sb, `,"attachments":[`)
	for a, i in q.atts {
		if i > 0 do strings.write_byte(&sb, ',')
		phone_json_str(&sb, a)
	}
	strings.write_string(&sb, "]}")
	phone_chat_line(d, strings.to_string(sb))
	for &th in d.state.threads do if th.id not_in before {
		q.id = strings.clone(th.id)
		break
	}
	if len(q.id) == 0 {
		q.err = "your Mac didn't start the session"
		return
	}
	if len(q.space) > 0 do for &th in d.state.threads {
		if th.id != q.id && space_thread_id(&th) == q.space do _ = phone_mark_row(d, th.id, .Chat, .Settle)
	}
	if !prompt && len(q.perm) > 0 {
		sb = strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"set_perm_mode","thread_id":`)
		phone_json_str(&sb, q.id)
		put(&sb, "mode", q.perm)
		strings.write_byte(&sb, '}')
		phone_chat_line(d, strings.to_string(sb))
	}
	if prompt && len(q.title) > 0 {
		for &tj in d.title_jobs do if tj.thread_id == q.id { // this one is named already
			delete(tj.thread_id)
			tj.thread_id = ""
		}
		sb = strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"set_thread_flags","thread_id":`)
		phone_json_str(&sb, q.id)
		put(&sb, "title", q.title)
		strings.write_byte(&sb, '}')
		phone_chat_line(d, strings.to_string(sb))
	}
}

@(private = "file")
New_Term :: struct {
	q:    ^Spawn,
	id:   string,
	meta: string,
	ok:   bool,
}

@(private = "file")
spawn_term :: proc(q: ^Spawn) {
	_ = phone_on_main(q, proc(d: ^Daemon, q: ^Spawn) { // the project's folder, as the app files it
		if gi := phone_ensure_group(d, q.project); gi >= 0 do q.project = strings.clone(strings.trim_right(d.state.groups[gi].path, "/"))
		else do q.project = ""
	})
	project := strings.clone(q.project, context.temp_allocator)
	delete(q.project)
	q.project = project
	title := len(q.title) > 0 ? q.title : tui_agent_display_name(q.kind)
	buf: [32]u8
	id := dterm_new_id(buf[:])
	now := diri_now_unix()
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"project":`)
	phone_json_str(&sb, project)
	strings.write_string(&sb, `,"title":`)
	phone_json_str(&sb, title)
	fmt.sbprintf(&sb, `,"ts":%d}}`, now)
	n := New_Term{q = q, id = id, meta = strings.to_string(sb)}
	reached := phone_on_term(&n, proc(_: ^Daemon, n: ^New_Term) {
		t, _ := dterm_int_create(n.id, n.q.kind, n.q.cwd, n.meta, n.q.cols > 0 ? n.q.cols : 120, 32)
		n.ok = t != nil
		if n.ok do phone_term_changed(t)
	})
	if !reached || !n.ok {
		q.err = "your Mac couldn't start a terminal"
		return
	}
	q.id = strings.clone(id)
	row := strings.builder_make(context.temp_allocator)
	strings.write_string(&row, `,"row":{"agent":`)
	phone_json_str(&row, fmt.tprint(q.kind))
	for kv in ([?][2]string{{"cwd", q.cwd}, {"project", project}, {"title", title}, {"dt", id}}) {
		fmt.sbprintf(&row, `,"%s":`, kv[0])
		phone_json_str(&row, kv[1])
	}
	fmt.sbprintf(&row, `,"ts":%d}}`, now)
	Tell :: struct {
		id, row: string,
	}
	tell := Tell{id, strings.to_string(row)}
	_ = phone_on_main(&tell, proc(d: ^Daemon, t: ^Tell) {
		_ = phone_tell_app(d, "new_term", "id", t.id, t.row)
	})
}

// Types the first prompt once the program is ready for it: it has drawn something and gone quiet.
@(private = "file")
type_prompt :: proc(id, prompt: string, kind: Tui_Agent_Kind) -> bool {
	id := strings.clone(id)
	defer delete(id)
	g: Phone_Grid
	defer phone_grid_destroy(&g)
	last := ""
	same := 0
	for _ in 0 ..< 60 {
		if sync.atomic_load(&g_phone.stopping) do return false
		diri_sleep_ms(250)
		q := Phone_Term_Req{id = id, grid = &g}
		if !phone_term_do(&q) || !q.found || q.ended do return false
		now := phone_grid_text(&g)
		if now == last && len(strings.trim_space(now)) > 0 do same += 1
		else do same = 0
		last = now
		if same >= (kind == .Shell ? 1 : 5) do break
	}
	res: Phone_Response
	phone_type_text(&res, id, prompt, true, "")
	return res.status == 200
}

phone_type_when_ready :: proc(id, line: string) -> bool {
	return type_prompt(id, line, .Shell)
}

// A shell in the home folder. `id` is on the heap.
phone_spawn_shell :: proc(title: string, cols: int) -> (id, err: string) {
	home := os.get_env("HOME", context.temp_allocator)
	q := Spawn{kind = .Shell, cwd = home, project = home, title = title, cols = cols}
	spawn_term(&q)
	return q.id, q.err
}

@(private = "file")
spawn_remote :: proc(q: ^Spawn) {
	if len(remote_load_artifacts()) == 0 {
		q.err = PHONE_NO_HELPER
		return
	}
	sid := remote_new_sid()
	defer delete(sid)
	g_remote_headless = true
	cn := remote_conn_start(q.host, lazy = true)
	if cn == nil {
		q.err = fmt.tprintf("couldn't reach %s", q.host)
		return
	}
	defer remote_conn_stop(cn)
	title := len(q.title) > 0 ? q.title : tui_agent_display_name(q.kind)
	frame := make([dynamic]u8)
	argv := remote_argv_for(q.kind)
	env := make([dynamic]string, 0, 4, context.temp_allocator)
	append(&env, "TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=Diri")
	if p, pok := remote_auth_provider_for_tui(q.kind); pok {
		remote_auth_prepare_conn(cn, &g_accounts, q.host, p, &env)
	}
	rp.write_spawn(&frame, rp.Spawn_Req{
		sid = sid, agent = fmt.tprint(q.kind), title = title, argv = argv, cwd = q.cwd,
		env = env[:],
		cols = 120, rows = 32, flags = len(argv) > 0 ? rp.FLAG_RETURN_SHELL : 0,
	})
	remote_conn_push(cn, Remote_Cmd{kind = .Spawn, sid = strings.clone(sid), frame = frame[:]})
	remote_conn_kick(cn)
	remote_conn_hold(cn, 40_000)
	up := false
	for i in 0 ..< 300 {
		if sync.atomic_load(&g_phone.stopping) do break
		diri_sleep_ms(100)
		if i % 10 == 5 do remote_conn_push(cn, Remote_Cmd{kind = .List})
		sync.mutex_lock(&cn.mu)
		for l in cn.listed do if l.sid == sid && l.alive do up = true
		for e in cn.exits do if e.sid == sid do q.err = strings.clone(e.msg, context.temp_allocator)
		sync.mutex_unlock(&cn.mu)
		if up || len(q.err) > 0 do break
		if remote_conn_state(cn) == .Offline { // three tries failed, or one that can't get better
			q.err = fmt.tprintf("couldn't reach %s", q.host)
			break
		}
	}
	if !up {
		if len(q.err) == 0 do q.err = fmt.tprintf("couldn't start it on %s", q.host)
		return
	}
	rec := Remote_Record{sid = sid, host = q.host, agent = q.kind, cwd = q.cwd, title = title, ts = diri_now_unix(), touched = true}
	remote_record_add(rec)
	q.id = strings.concatenate({REMOTE_ID_PREFIX, sid})
}

// The app keeps the list of sessions on hosts. Running, it is told; quit, its file is changed.
@(private = "file")
remote_record_add :: proc(rec: Remote_Record) {
	rec := rec
	_ = phone_on_main(&rec, proc(d: ^Daemon, rec: ^Remote_Record) {
		one := [1]Remote_Record{rec^}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `,"record":`)
		phone_json_str(&sb, remote_sessions_json(one[:]))
		if phone_tell_app(d, "new_remote", "id", rec.sid, strings.to_string(sb)) do return
		recs, ok := remote_records_read()
		if !ok do return
		inject_at(&recs, 0, rec^)
		remote_records_write(recs[:])
	})
}

phone_remote_forget :: proc(sid: string) {
	s := sid
	_ = phone_on_main(&s, proc(d: ^Daemon, sid: ^string) {
		recs, _ := remote_records_read()
		for r, i in recs do if r.sid == sid^ {
			ordered_remove(&recs, i)
			remote_records_write(recs[:])
			return
		}
	})
}

@(private = "file")
remote_records_read :: proc() -> (recs: [dynamic]Remote_Record, ok: bool) {
	root, st := store_read(.Remote_Sessions, fmt.tprintf("%s/remote-sessions.json", phone_data_dir()))
	return remote_sessions_from_json(root, context.temp_allocator), root != nil || st == .Missing // never replace a file that couldn't be read
}

@(private = "file")
remote_records_write :: proc(recs: []Remote_Record) {
	s := remote_sessions_json(recs)
	_ = diri_atomic_write_file(strings.clone_to_cstring(fmt.tprintf("%s/remote-sessions.json", phone_data_dir()), context.temp_allocator), raw_data(s), i32(len(s)))
	phone_list_changed()
}

// ── Worktrees ────────────────────────────────────────────────────────────────

// A new checkout of the repository `dir` is in, on a new branch from `base`, where the app puts them.
phone_worktree :: proc(dir, base, branch: string) -> (path, err: string) {
	git :: proc(dir: string, args: ..string) -> (string, bool) {
		argv := make([dynamic]string, context.temp_allocator)
		append(&argv, checkpoint_git_bin(), "-C", dir)
		append(&argv, ..args)
		out, code, ok := phone_run(argv[:], "", 1 << 16, 300_000, &g_phone.stopping)
		return strings.trim_space(out), ok && code == 0
	}
	top, ok := git(dir, "rev-parse", "--show-toplevel")
	if !ok do return "", "that folder isn't a git repository, so it can't have a worktree"
	if !checkout_is_safe_branch_name(base) do return "", "that base branch name isn't valid"
	if _, has := git(top, "rev-parse", "--verify", "--quiet", fmt.tprintf("%s^{{commit}}", base)); !has {
		return "", fmt.tprintf("there is no branch called %s here", base)
	}
	from := base // a tag may share the branch's name, and git refuses the short name then
	if _, is_branch := git(top, "rev-parse", "--verify", "--quiet", fmt.tprintf("refs/heads/%s", base)); is_branch do from = fmt.tprintf("refs/heads/%s", base)
	slug := strings.builder_make(context.temp_allocator)
	for c in top[strings.last_index_byte(top, '/') + 1:] {
		if strings.builder_len(slug) >= 32 do break
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' do strings.write_rune(&slug, c)
	}
	if strings.builder_len(slug) == 0 do strings.write_string(&slug, "repo")
	tag := fmt.tprintf("%x-p%x", u64(time.to_unix_seconds(time.now())) & 0xFFFFF, phone_next_seq() & 0xFFF)
	br := branch
	if len(br) == 0 do br = fmt.tprintf("diri/%s-%s", strings.to_string(slug), tag)
	if !checkout_is_safe_branch_name(br) do return "", "that branch name isn't valid"
	if _, has := git(top, "rev-parse", "--verify", "--quiet", fmt.tprintf("refs/heads/%s", br)); has {
		return "", fmt.tprintf("a branch called %s already exists", br)
	}
	root := fmt.tprintf("%s/worktrees", phone_data_dir())
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(root, context.temp_allocator))
	path = fmt.tprintf("%s/%s-%s", root, strings.to_string(slug), tag)
	taken := os.exists(path)
	if _, done := git(top, "worktree", "add", "-b", br, path, from); !done && (taken || !os.exists(fmt.tprintf("%s/.git", path))) do return "", "git couldn't make the worktree"
	return path, ""
}

_ :: json.Null
