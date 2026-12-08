package onboarding

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import diri "../../diri-odin/src"

// What can come over from this Mac. Every scanner only reads; the plan is a description of what
// Diri Odin would add, written into result.json for Odin to apply. Scanners take `home`
// explicitly so tests and `--dry-run --home <fixture>` never look at the real home folder.
//
//   Diri 1.0    projects + sessions (diri1_migrate.odin, read-only), hosts.json, notes/*.md
//   History     Claude Code ~/.claude/projects, Codex ~/.codex/sessions, Pi ~/.pi/agent/sessions
//               (discovery.odin), as sidebar projects
//   herdr       ~/.config/herdr session.json + sessions/*/session.json panes (format: herdr's
//               persist snapshot v3, or older tabless workspaces), after diri/…/herdr_import.rs

Source :: enum u8 {
	Diri1,
	History,
	Herdr,
}

Herdr_Pane :: struct {
	workspace: string,
	cwd:       string,
	label:     string,
	agent:     string, // "claude", "codex", ... or "" for a plain terminal
	resume_id: string, // conversation id reported through herdr's hooks, if any
}

Plan :: struct {
	scanned:      bool,
	diri1_dir:    string,
	diri1:        diri.Diri1_Migration_Scan,
	diri1_hosts:  [dynamic]string,
	diri1_notes:  [dynamic]string,
	history:      ^diri.Discovery_Result,
	history_convs: int,
	herdr_dir:    string,
	herdr:        [dynamic]Herdr_Pane,
	herdr_spaces: int,
}

plan_found :: proc(p: ^Plan, s: Source) -> bool {
	switch s {
	case .Diri1:   return len(p.diri1.sessions) > 0 || len(p.diri1.projects) > 0 || len(p.diri1_hosts) > 0 || len(p.diri1_notes) > 0
	case .History: return p.history != nil && p.history.project_count > 0
	case .Herdr:   return len(p.herdr) > 0
	}
	return false
}

plan_any :: proc(p: ^Plan) -> bool {
	for s in Source do if plan_found(p, s) do return true
	return false
}

plan_destroy :: proc(p: ^Plan) {
	diri.diri1_scan_destroy(&p.diri1)
	delete(p.diri1_dir)
	for h in p.diri1_hosts do delete(h)
	delete(p.diri1_hosts)
	for n in p.diri1_notes do delete(n)
	delete(p.diri1_notes)
	if p.history != nil do free(p.history)
	delete(p.herdr_dir)
	for &h in p.herdr {
		delete(h.workspace); delete(h.cwd); delete(h.label); delete(h.agent); delete(h.resume_id)
	}
	delete(p.herdr)
	p^ = {}
}

// ── Scan ─────────────────────────────────────────────────────────────────────

plan_scan :: proc(home: string) -> Plan {
	p: Plan
	h := strings.trim_right(home, "/")
	if len(h) > 0 {
		scan_diri1(&p, h)
		scan_history(&p, h)
		scan_herdr(&p, h)
	}
	p.scanned = true
	return p
}

@(private = "file")
is_dir :: proc(path: string) -> bool {
	fi, err := os.stat(path, context.temp_allocator)
	return err == nil && fi.type == .Directory
}

@(private = "file")
scan_diri1 :: proc(p: ^Plan, home: string) {
	cands := [2]string{
		fmt.tprintf("%s/Library/Application Support/Dirijor", home),
		fmt.tprintf("%s/.diri", home),
	}
	for c in cands {
		if !os.exists(fmt.tprintf("%s/state.json", c)) && !is_dir(fmt.tprintf("%s/sessions", c)) do continue
		p.diri1_dir = strings.clone(c)
		p.diri1 = diri.diri1_scan_dir(c, fmt.tprintf("%s/.gemini/antigravity-cli/conversation_summaries.db", home))
		break
	}
	if len(p.diri1_dir) == 0 do return

	// Hosts: {"hosts":[{"id","name","ssh","defaultCwd"}]}. Only the ssh target comes over.
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/hosts.json", p.diri1_dir), context.temp_allocator); err == nil && len(data) < 1 << 20 {
		if v, jerr := json.parse(data, allocator = context.temp_allocator); jerr == nil {
			if root, ok := v.(json.Object); ok {
				if arr, aok := root["hosts"].(json.Array); aok {
					for e in arr {
						o, ook := e.(json.Object)
						if !ook do continue
						target := diri.json_obj_str(o, "ssh", "")
						if len(target) == 0 || len(target) > 255 || strings.contains_any(target, " \t\n;|&`$") do continue
						append(&p.diri1_hosts, strings.clone(target))
					}
				}
			}
		}
	}
	// Notes: one markdown file per note.
	if entries, err := os.read_all_directory_by_path(fmt.tprintf("%s/notes", p.diri1_dir), context.temp_allocator); err == nil {
		for e in entries {
			if e.type == .Regular && strings.has_suffix(e.name, ".md") {
				append(&p.diri1_notes, strings.clone(e.fullpath))
			}
		}
		slice.sort(p.diri1_notes[:])
	}
}

@(private = "file")
scan_history :: proc(p: ^Plan, home: string) {
	res := new(diri.Discovery_Result)
	diri.discovery_init_defaults(res)
	diri.scan_claude_projects(res, home)
	head_buf: [4096]u8
	title_buf: [96]u8
	scanned := 0
	diri.scan_codex_dir(res, fmt.tprintf("%s/.codex/sessions", home), 0, head_buf[:], title_buf[:], &scanned)
	diri.scan_pi_sessions(res, home)
	if res.project_count > 1 {
		slice.sort_by(res.projects[:res.project_count], proc(a, b: diri.Discovered_Project) -> bool {
			return a.last_active > b.last_active
		})
	}
	// Projects whose folder is gone or temporary are not worth a sidebar row.
	kept := 0
	for i in 0 ..< res.project_count {
		pp := &res.projects[i]
		path := diri.project_path(pp)
		// Same temporary prefixes discovery itself skips.
		if strings.has_prefix(path, "/tmp") || strings.has_prefix(path, "/private/tmp") || strings.has_prefix(path, "/var/folders") || !is_dir(path) do continue
		res.projects[kept] = pp^
		res.projects[kept].selected = true
		kept += 1
	}
	res.project_count = kept
	p.history_convs = 0
	for i in 0 ..< res.project_count do p.history_convs += res.projects[i].thread_count
	res.scanned = true
	p.history = res
}

@(private = "file")
herdr_agent_kind :: proc(raw: string) -> string {
	low := strings.to_lower(strings.trim_space(raw), context.temp_allocator)
	switch {
	case strings.contains(low, "claude"):   return "claude"
	case strings.contains(low, "codex"):    return "codex"
	case strings.contains(low, "gemini"):   return "gemini"
	case strings.contains(low, "opencode"): return "opencode"
	case strings.contains(low, "pi"):       return low == "pi" ? "pi" : ""
	}
	return ""
}

@(private = "file")
herdr_add_panes :: proc(p: ^Plan, ws_name: string, panes: json.Object) {
	keys := make([dynamic]string, 0, len(panes), context.temp_allocator)
	for k in panes do append(&keys, k)
	slice.sort(keys[:])
	for k in keys {
		o, ok := panes[k].(json.Object)
		if !ok do continue
		cwd := diri.json_obj_str(o, "cwd", "")
		if len(cwd) == 0 || cwd[0] != '/' do continue
		hp := Herdr_Pane{workspace = strings.clone(ws_name), cwd = strings.clone(cwd), label = strings.clone(diri.json_obj_str(o, "label", ""))}
		agent := herdr_agent_kind(diri.json_obj_str(o, "agent_name", ""))
		if len(agent) == 0 do agent = herdr_agent_kind(diri.json_obj_str(o, "managed_agent_kind", ""))
		if sess, sok := o["agent_session"].(json.Object); sok {
			if a := herdr_agent_kind(diri.json_obj_str(sess, "agent", "")); len(a) > 0 do agent = a
			if diri.json_obj_str(sess, "kind", "") == "id" {
				id := diri.json_obj_str(sess, "value", "")
				if diri.diri1_is_safe_resume_id(id) do hp.resume_id = strings.clone(id)
			}
		}
		hp.agent = strings.clone(agent)
		append(&p.herdr, hp)
	}
}

@(private = "file")
herdr_read_snapshot :: proc(p: ^Plan, path: string) {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(data) > 8 << 20 do return
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != nil do return
	root, ok := v.(json.Object)
	if !ok do return
	wss, wok := root["workspaces"].(json.Array)
	if !wok do return
	for wv in wss {
		ws, is_ws := wv.(json.Object)
		if !is_ws do continue
		name := diri.json_obj_str(ws, "custom_name", "")
		if len(name) == 0 {
			id := diri.json_obj_str(ws, "identity_cwd", "")
			name = id[strings.last_index_byte(id, '/') + 1:]
		}
		before := len(p.herdr)
		if tabs, tok := ws["tabs"].(json.Array); tok {
			for tv in tabs {
				tab, is_tab := tv.(json.Object)
				if !is_tab do continue
				if panes, pok := tab["panes"].(json.Object); pok do herdr_add_panes(p, name, panes)
			}
		} else if panes, pok := ws["panes"].(json.Object); pok {
			herdr_add_panes(p, name, panes) // older tabless workspaces
		}
		if len(p.herdr) > before do p.herdr_spaces += 1
	}
}

@(private = "file")
scan_herdr :: proc(p: ^Plan, home: string) {
	dir := fmt.tprintf("%s/.config/herdr", home)
	if xdg, ok := os.lookup_env("XDG_CONFIG_HOME", context.temp_allocator); ok && len(xdg) > 1 && xdg[0] == '/' && strings.has_prefix(xdg, home) {
		dir = fmt.tprintf("%s/herdr", strings.trim_right(xdg, "/"))
	}
	if !is_dir(dir) do return
	p.herdr_dir = strings.clone(dir)
	herdr_read_snapshot(p, fmt.tprintf("%s/session.json", dir))
	if entries, err := os.read_all_directory_by_path(fmt.tprintf("%s/sessions", dir), context.temp_allocator); err == nil {
		for e in entries {
			if e.type == .Directory do herdr_read_snapshot(p, fmt.tprintf("%s/session.json", e.fullpath))
		}
	}
}

// ── Output (the "import" object of result.json, and --dry-run) ──────────────

@(private = "file")
str_field :: proc(w: ^strings.Builder, key, val: string, comma := true) {
	if comma do strings.write_byte(w, ',')
	diri.json_write_str(w, key)
	strings.write_byte(w, ':')
	diri.json_write_str(w, val)
}

agent_kind_key :: proc(k: diri.Tui_Agent_Kind) -> string {
	s := fmt.tprintf("%v", k)
	return strings.to_lower(s, context.temp_allocator)
}

plan_json :: proc(w: ^strings.Builder, p: ^Plan, on: [Source]bool) {
	strings.write_byte(w, '{')
	first := true
	sep :: proc(w: ^strings.Builder, first: ^bool) {
		if !first^ do strings.write_byte(w, ',')
		first^ = false
	}
	if on[.Diri1] && plan_found(p, .Diri1) {
		sep(w, &first)
		strings.write_string(w, `"diri1":{"dir":`)
		diri.json_write_str(w, p.diri1_dir)
		strings.write_string(w, `,"projects":[`)
		for pr, i in p.diri1.projects {
			if i > 0 do strings.write_byte(w, ',')
			strings.write_byte(w, '{')
			str_field(w, "name", pr.name, false)
			str_field(w, "path", pr.path)
			strings.write_byte(w, '}')
		}
		strings.write_string(w, `],"sessions":[`)
		for s, i in p.diri1.sessions {
			if i > 0 do strings.write_byte(w, ',')
			strings.write_byte(w, '{')
			str_field(w, "id", s.source_id, false)
			str_field(w, "title", s.title)
			str_field(w, "cwd", s.cwd)
			str_field(w, "project_path", s.project_path)
			str_field(w, "agent", agent_kind_key(s.agent))
			str_field(w, "resume_id", s.resume_id)
			fmt.sbprintf(w, `,"archived":%s}}`, s.archived ? "true" : "false")
		}
		strings.write_string(w, `],"hosts":[`)
		for h, i in p.diri1_hosts {
			if i > 0 do strings.write_byte(w, ',')
			diri.json_write_str(w, h)
		}
		strings.write_string(w, `],"notes":[`)
		for n, i in p.diri1_notes {
			if i > 0 do strings.write_byte(w, ',')
			diri.json_write_str(w, n)
		}
		strings.write_string(w, "]}")
	}
	if on[.History] && plan_found(p, .History) {
		sep(w, &first)
		strings.write_string(w, `"history":{"projects":[`)
		for i in 0 ..< p.history.project_count {
			pr := &p.history.projects[i]
			if i > 0 do strings.write_byte(w, ',')
			strings.write_byte(w, '{')
			str_field(w, "name", diri.project_name(pr), false)
			str_field(w, "path", diri.project_path(pr))
			strings.write_string(w, `,"sources":[`)
			n := 0
			for pair in ([3]struct{on: bool, k: string}{{pr.has_claude, `"claude"`}, {pr.has_codex, `"codex"`}, {pr.has_pi, `"pi"`}}) {
				if !pair.on do continue
				if n > 0 do strings.write_byte(w, ',')
				strings.write_string(w, pair.k)
				n += 1
			}
			strings.write_byte(w, ']')
			fmt.sbprintf(w, `,"conversations":%d,"last_active":%d}}`, pr.thread_count, pr.last_active)
		}
		strings.write_string(w, "]}")
	}
	if on[.Herdr] && plan_found(p, .Herdr) {
		sep(w, &first)
		strings.write_string(w, `"herdr":{"dir":`)
		diri.json_write_str(w, p.herdr_dir)
		strings.write_string(w, `,"panes":[`)
		for h, i in p.herdr {
			if i > 0 do strings.write_byte(w, ',')
			strings.write_byte(w, '{')
			str_field(w, "workspace", h.workspace, false)
			str_field(w, "cwd", h.cwd)
			str_field(w, "label", h.label)
			str_field(w, "agent", h.agent)
			str_field(w, "resume_id", h.resume_id)
			strings.write_byte(w, '}')
		}
		strings.write_string(w, "]}")
	}
	strings.write_byte(w, '}')
}

// `--dry-run`: what would be imported, as JSON on stdout. Reads only.
dry_run_main :: proc(home: string) -> int {
	p := plan_scan(home)
	defer plan_destroy(&p)
	sb := strings.builder_make(context.temp_allocator)
	plan_json(&sb, &p, {.Diri1 = true, .History = true, .Herdr = true})
	fmt.println(strings.to_string(sb))
	return 0
}
