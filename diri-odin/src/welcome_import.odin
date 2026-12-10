package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// What can come over from this Mac. Every scanner only reads; the plan is a description of what
// Diri would add, shown in the first chapter and applied at Done. Scanners take `home`
// explicitly so tests and `--render-welcome` never look at the real home folder.
//
//   Diri 1.0    projects + sessions (diri1_migrate.odin, read-only), hosts.json, notes/*.md
//   History     Claude Code ~/.claude/projects, Codex ~/.codex/sessions, Pi ~/.pi/agent/sessions
//               (discovery.odin), as sidebar projects
//   herdr       ~/.config/herdr session.json + sessions/*/session.json panes (format: herdr's
//               persist snapshot v3, or older tabless workspaces), after diri/…/herdr_import.rs

Wl_Source :: enum u8 {
	Diri1,
	History,
	Herdr,
}

Wl_Herdr_Pane :: struct {
	workspace: string,
	cwd:       string,
	label:     string,
	agent:     string, // "claude", "codex", ... or "" for a plain terminal
	resume_id: string, // conversation id reported through herdr's hooks, if any
}

Wl_Plan :: struct {
	scanned:      bool,
	diri1_dir:    string,
	diri1:        Diri1_Migration_Scan,
	diri1_hosts:  [dynamic]string,
	diri1_notes:  [dynamic]string,
	history:      ^Discovery_Result,
	history_convs: int,
	herdr_dir:    string,
	herdr:        [dynamic]Wl_Herdr_Pane,
	herdr_spaces: int,
}

wl_plan_found :: proc(p: ^Wl_Plan, s: Wl_Source) -> bool {
	switch s {
	case .Diri1:   return len(p.diri1.sessions) > 0 || len(p.diri1.projects) > 0 || len(p.diri1_hosts) > 0 || len(p.diri1_notes) > 0
	case .History: return p.history != nil && p.history.project_count > 0
	case .Herdr:   return len(p.herdr) > 0
	}
	return false
}

wl_plan_any :: proc(p: ^Wl_Plan) -> bool {
	for s in Wl_Source do if wl_plan_found(p, s) do return true
	return false
}

wl_plan_destroy :: proc(p: ^Wl_Plan) {
	diri1_scan_destroy(&p.diri1)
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

wl_plan_scan :: proc(home: string) -> Wl_Plan {
	p: Wl_Plan
	h := strings.trim_right(home, "/")
	if len(h) > 0 {
		wl_scan_diri1(&p, h)
		wl_scan_history(&p, h)
		wl_scan_herdr(&p, h)
	}
	p.scanned = true
	return p
}

@(private = "file")
wl_is_dir :: proc(path: string) -> bool {
	fi, err := os.stat(path, context.temp_allocator)
	return err == nil && fi.type == .Directory
}

@(private = "file")
wl_scan_diri1 :: proc(p: ^Wl_Plan, home: string) {
	cands := [2]string{
		fmt.tprintf("%s/Library/Application Support/Dirijor", home),
		fmt.tprintf("%s/.diri", home),
	}
	for c in cands {
		if !os.exists(fmt.tprintf("%s/state.json", c)) && !wl_is_dir(fmt.tprintf("%s/sessions", c)) do continue
		p.diri1_dir = strings.clone(c)
		p.diri1 = diri1_scan_dir(c, fmt.tprintf("%s/.gemini/antigravity-cli/conversation_summaries.db", home))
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
						target := json_obj_str(o, "ssh", "")
						if len(target) == 0 || len(target) > 255 || strings.contains_any(target, " \t\n;|&`$") do continue
						append(&p.diri1_hosts, strings.clone(target))
					}
				}
			}
		}
	}
	if len(p.diri1_hosts) > 0 do remote_import_drop_known(&p.diri1_hosts, remote_saved_host_names()) // remote_import.odin: same machine, other name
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
wl_scan_history :: proc(p: ^Wl_Plan, home: string) {
	res := new(Discovery_Result)
	discovery_init_defaults(res)
	scan_claude_projects(res, home)
	head_buf: [4096]u8
	title_buf: [96]u8
	scanned := 0
	scan_codex_dir(res, fmt.tprintf("%s/.codex/sessions", home), 0, head_buf[:], title_buf[:], &scanned)
	scan_pi_sessions(res, home)
	if res.project_count > 1 {
		slice.sort_by(res.projects[:res.project_count], proc(a, b: Discovered_Project) -> bool {
			return a.last_active > b.last_active
		})
	}
	// Projects whose folder is gone or temporary are not worth a sidebar row.
	kept := 0
	for i in 0 ..< res.project_count {
		pp := &res.projects[i]
		path := project_path(pp)
		// Same temporary prefixes discovery itself skips.
		if strings.has_prefix(path, "/tmp") || strings.has_prefix(path, "/private/tmp") || strings.has_prefix(path, "/var/folders") || !wl_is_dir(path) do continue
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
wl_herdr_agent_kind :: proc(raw: string) -> string {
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
wl_herdr_add_panes :: proc(p: ^Wl_Plan, ws_name: string, panes: json.Object) {
	keys := make([dynamic]string, 0, len(panes), context.temp_allocator)
	for k in panes do append(&keys, k)
	slice.sort(keys[:])
	for k in keys {
		o, ok := panes[k].(json.Object)
		if !ok do continue
		cwd := json_obj_str(o, "cwd", "")
		if len(cwd) == 0 || cwd[0] != '/' do continue
		hp := Wl_Herdr_Pane{workspace = strings.clone(ws_name), cwd = strings.clone(cwd), label = strings.clone(json_obj_str(o, "label", ""))}
		agent := wl_herdr_agent_kind(json_obj_str(o, "agent_name", ""))
		if len(agent) == 0 do agent = wl_herdr_agent_kind(json_obj_str(o, "managed_agent_kind", ""))
		if sess, sok := o["agent_session"].(json.Object); sok {
			if a := wl_herdr_agent_kind(json_obj_str(sess, "agent", "")); len(a) > 0 do agent = a
			if json_obj_str(sess, "kind", "") == "id" {
				id := json_obj_str(sess, "value", "")
				if diri1_is_safe_resume_id(id) do hp.resume_id = strings.clone(id)
			}
		}
		hp.agent = strings.clone(agent)
		append(&p.herdr, hp)
	}
}

@(private = "file")
wl_herdr_read_snapshot :: proc(p: ^Wl_Plan, path: string) {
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
		name := json_obj_str(ws, "custom_name", "")
		if len(name) == 0 {
			id := json_obj_str(ws, "identity_cwd", "")
			name = id[strings.last_index_byte(id, '/') + 1:]
		}
		before := len(p.herdr)
		if tabs, tok := ws["tabs"].(json.Array); tok {
			for tv in tabs {
				tab, is_tab := tv.(json.Object)
				if !is_tab do continue
				if panes, pok := tab["panes"].(json.Object); pok do wl_herdr_add_panes(p, name, panes)
			}
		} else if panes, pok := ws["panes"].(json.Object); pok {
			wl_herdr_add_panes(p, name, panes) // older tabless workspaces
		}
		if len(p.herdr) > before do p.herdr_spaces += 1
	}
}

wl_scan_herdr :: proc(p: ^Wl_Plan, home: string) {
	dir := fmt.tprintf("%s/.config/herdr", home)
	if xdg, ok := os.lookup_env("XDG_CONFIG_HOME", context.temp_allocator); ok && len(xdg) > 1 && xdg[0] == '/' && strings.has_prefix(xdg, home) {
		dir = fmt.tprintf("%s/herdr", strings.trim_right(xdg, "/"))
	}
	if !wl_is_dir(dir) do return
	p.herdr_dir = strings.clone(dir)
	wl_herdr_read_snapshot(p, fmt.tprintf("%s/session.json", dir))
	if entries, err := os.read_all_directory_by_path(fmt.tprintf("%s/sessions", dir), context.temp_allocator); err == nil {
		for e in entries {
			if e.type == .Directory do wl_herdr_read_snapshot(p, fmt.tprintf("%s/session.json", e.fullpath))
		}
	}
}

// ── Applying it ─────────────────────────────────────────────────────────────
// At Done, for each source that was found and is still ticked. Sidebar rows reuse Odin's own
// importers: Diri 1.0 and herdr sessions go through apply_diri1_migration_scan (the herdr panes
// as a synthetic scan), projects through add_or_select_project_folder. Both skip what is already
// there, so replaying the welcome never duplicates anything. Hosts go through remote_add_host.
// Notes are converted from markdown on a background thread into Odin's notes folder, once per
// source file. Claude Code / Codex history is already indexed for search by search_index.odin;
// this only starts a scan now instead of waiting for the next one. Nothing at the source changes.

Wl_Import :: struct {
	running:          bool,
	waiting_for_scan: bool, // Done came before the scan finished, or before the first state sync
	done_at:          f32,
	notes_in_flight:  bool,
	added:            int, // sessions, projects, hosts and notes added
	shown:            f32, // seconds the line has been up after finishing
	notes:            [dynamic]string, // markdown files to convert (owned)
	notes_added:      int,
}

wl_import: Wl_Import

// While this file exists, Diri 1.0 sessions are not brought over automatically at launch (the
// person unticked them in the welcome). Ticking them again removes it.
wl_diri1_off_path :: proc(allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/diri1_import_off", diri_data_dir(context.temp_allocator), allocator = allocator)
}

wl_diri1_import_off :: proc() -> bool {
	return os.exists(wl_diri1_off_path())
}

// herdr sessions, like Diri 1.0's, are read from their source at every launch rather than
// copied: this file says the person asked for them.
wl_herdr_on_path :: proc() -> string {
	return fmt.tprintf("%s/herdr_import_on", diri_data_dir(context.temp_allocator))
}

wl_marker_set :: proc(path: string, on: bool) {
	if on == os.exists(path) do return
	if on {
		diri_posix_mkdir_0700(strings.clone_to_cstring(diri_data_dir(context.temp_allocator), context.temp_allocator))
		_ = os.write_entire_file(path, transmute([]u8)string("set by Welcome to Diri\n"))
	} else {
		_ = os.remove(path)
	}
}

// Asked for at Done. Runs once the scan is in and the saved state has been read (so the first
// sync does not replace what was just added).
wl_import_start :: proc(app: ^App_State) {
	wl_import.running = true
	wl_import.waiting_for_scan = true
	wl_import.done_at = app.elapsed_sec
	welcome_tick(app)
}

// Every frame, cheap: starts waiting imports, and hands first-run choices to the daemon.
welcome_tick :: proc(app: ^App_State) {
	diri1_rest_tick(app) // diri1_import_rest.odin: accounts, appearance, titles, layout from Diri 1.0, once
	if !wl_import.waiting_for_scan || !wl.plan_ready do return
	synced := app.prefs_synced_once || wl.headless || app.elapsed_sec - wl_import.done_at > 15
	if !synced do return
	wl_import_run(app)
}

@(private = "file")
wl_import_run :: proc(app: ^App_State) {
	wl_import.waiting_for_scan = false
	wl_import.running = true
	wl_import.shown = 0
	wl_import.added = 0
	p := &wl.plan
	on := wl.choices.import_on
	prev_group := app.new_chat_group

	if wl_plan_found(p, .Diri1) {
		wl_marker_set(wl_diri1_off_path(), !on[.Diri1])
		if on[.Diri1] {
			wl_import.added += apply_diri1_migration_scan(app, &p.diri1)
			app.diri1_migrated_once = true
			// remote_add_host starts connecting at once, so tests and renders leave hosts alone.
			if !wl.headless {
				for h in p.diri1_hosts {
					if remote_host_index(h) < 0 && remote_add_host(h) >= 0 do wl_import.added += 1
				}
			}
			for n in p.diri1_notes do append(&wl_import.notes, strings.clone(n))
			if home, hok := os.lookup_env("HOME", context.temp_allocator); hok && !wl.headless {
				_ = diri1_prefs_apply(app, diri1_prefs_read(home, p.diri1_dir)) // diri1_prefs.odin: alerts, sounds, sidebar
			}
		}
	}

	if on[.History] && p.history != nil {
		for i in 0 ..< p.history.project_count {
			dp := &p.history.projects[i]
			before := app.group_count
			_ = add_or_select_project_folder(app, project_path(dp), string(dp.name_buf[:dp.name_len]))
			if app.group_count > before do wl_import.added += 1
		}
		if g_search.ready do search_start_transcript_scan(app.elapsed_sec)
	}

	if len(p.herdr) > 0 do wl_marker_set(wl_herdr_on_path(), on[.Herdr])
	if on[.Herdr] && len(p.herdr) > 0 {
		scan := wl_herdr_as_scan(p)
		wl_import.added += apply_diri1_migration_scan(app, &scan)
		diri1_scan_destroy(&scan)
	}

	app.new_chat_group = prev_group
	if app.client.connected do persist_onboarding_to_daemon(app) // projects and prefs, merged by path
	if len(wl_import.notes) > 0 && !wl.headless {
		wl_import.notes_in_flight = true
		diri_os_dispatch_async_bg(wl_notes_work, wl_notes_done, nil)
	} else {
		if len(wl_import.notes) > 0 do wl_import.notes_added = wl_import_notes(wl_import.notes[:], "")
		wl_notes_finish()
	}
}

// At launch, after the first frame: herdr sessions again, if they were asked for.
g_wl_herdr_bg: Wl_Plan
g_wl_herdr_in_flight: bool

welcome_launch_imports :: proc() {
	if !os.exists(wl_herdr_on_path()) do return
	g_wl_herdr_in_flight = true
	diri_os_dispatch_async_bg(wl_herdr_bg_work, wl_herdr_bg_done, nil)
}

@(private = "file")
wl_herdr_bg_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	if len(home) > 0 do wl_scan_herdr(&g_wl_herdr_bg, home)
}

@(private = "file")
wl_herdr_bg_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	scan := wl_herdr_as_scan(&g_wl_herdr_bg)
	_ = apply_diri1_migration_scan(&g_app, &scan)
	diri1_scan_destroy(&scan)
	wl_plan_destroy(&g_wl_herdr_bg)
	g_wl_herdr_in_flight = false
	term_old_d1_done(&g_app) // term_family_app.odin
	diri_os_request_render()
}

// herdr panes as Diri 1.0-style sessions, so they land through the same importer and dedup.
wl_herdr_as_scan :: proc(p: ^Wl_Plan) -> Diri1_Migration_Scan {
	scan := Diri1_Migration_Scan{found_diri1_dir = true}
	for &h in p.herdr {
		kind, ok := diri1_map_agent_kind(h.agent)
		if !ok || len(h.agent) == 0 do kind = .Shell
		title := len(h.label) > 0 ? h.label : (len(h.agent) > 0 ? tui_agent_display_name(kind) : h.workspace)
		append(&scan.sessions, Diri1_Migrated_Session{
			source_id    = wl_herdr_source_id(&h),
			project_name = strings.clone(h.workspace),
			project_path = strings.clone(h.cwd),
			title        = strings.clone(title),
			cwd          = strings.clone(h.cwd),
			agent        = kind,
			resume_id    = strings.clone(h.resume_id),
		})
	}
	return scan
}

// Stable across launches and short enough for the sidebar row's 64-byte source id, which is
// what keeps a second import from adding the pane again.
wl_herdr_source_id :: proc(h: ^Wl_Herdr_Pane) -> string {
	key := fmt.tprintf("%s\x00%s\x00%s", h.workspace, h.cwd, h.label)
	return fmt.aprintf("herdr:%16x", hash.fnv64a(transmute([]u8)key))
}

// Converts Diri 1.0 markdown notes into Odin notes. The id comes from the source file name, so a
// second run finds the note already there and leaves it (and any edits made since) alone.
wl_import_notes :: proc(paths: []string, dir: string) -> int {
	added := 0
	for path in paths {
		if fp, ok := note_file_path(wl_note_id(path), dir); !ok || os.exists(fp) do continue
		if wl_note_convert(path, dir) do added += 1
	}
	return added
}

// Odin's id for a Diri 1.0 note file.
wl_note_id :: proc(path: string) -> string {
	stem := strings.trim_suffix(path[strings.last_index_byte(path, '/') + 1:], ".md")
	idb := strings.builder_make(context.temp_allocator)
	strings.write_string(&idb, "diri1-")
	for i in 0 ..< len(stem) {
		b := stem[i]
		ok := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_'
		strings.write_byte(&idb, ok ? b : '-')
	}
	id := strings.to_string(idb)
	if len(id) > 120 do id = id[:120]
	return id
}

// Writes (or replaces) Odin's copy of the note.
wl_note_convert :: proc(path: string, dir: string) -> bool {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(data) > 4 << 20 do return false
	md := string(data)
	title := strings.trim_suffix(path[strings.last_index_byte(path, '/') + 1:], ".md")
	if strings.has_prefix(md, "# ") {
		nl := strings.index_byte(md, '\n')
		title = strings.trim_space(md[2:nl < 0 ? len(md) : nl])
		md = nl < 0 ? "" : md[nl + 1:]
	}
	md = wl_note_pictures(path, md, dir)
	doc: Note_Doc
	note_doc_init(&doc, wl_note_id(path), title, "")
	defer note_doc_destroy(&doc)
	note_doc_from_markdown(&doc, md)
	if !note_doc_save(&doc, dir) do return false
	// Saving dates a note now; this one was last edited in 1.0.
	fp, _ := note_file_path(doc.id, dir)
	if fi, serr := os.stat(path, context.temp_allocator); serr == nil {
		doc.updated_at = time.to_unix_seconds(fi.modification_time)
		doc.created_at = min(doc.created_at, doc.updated_at)
		sb := strings.builder_make(context.temp_allocator)
		note_doc_to_json(&sb, &doc)
		body := strings.to_string(sb)
		return diri_atomic_write_file(strings.clone_to_cstring(fp, context.temp_allocator), raw_data(body), i32(len(body))) == 0
	}
	return true
}

// Pictures pasted into a 1.0 note are files next to it ("assets/<note>/<hash>.png"). Odin's notes
// show no pictures: the files are copied beside Odin's note and the line names the copy.
@(private = "file")
wl_note_pictures :: proc(path, md, dir: string) -> string {
	if !strings.contains(md, "](assets/") do return md
	from := path[:strings.last_index_byte(path, '/')]
	to := fmt.tprintf("%s/diri1-assets", note_resolve_dir(dir))
	sb := strings.builder_make(0, len(md) + 256, context.temp_allocator)
	rest := md
	for {
		k := strings.index(rest, "](assets/")
		if k < 0 do break
		strings.write_string(&sb, rest[:k + 2])
		rest = rest[k + 2:]
		end := strings.index_byte(rest, ')')
		if end < 0 do break
		rel := rest[len("assets/"):end]
		src := fmt.tprintf("%s/assets/%s", from, rel)
		slash := strings.index_byte(rel, '/')
		if !strings.contains(rel, "..") && slash > 0 {
			dst := fmt.tprintf("%s/%s", to, rel)
			_ = os.make_directory_all(fmt.tprintf("%s/%s", to, rel[:slash]))
			if pic, perr := os.read_entire_file_from_path(src, context.temp_allocator); perr == nil && len(pic) <= 32 << 20 && os.write_entire_file(dst, pic) == nil {
				strings.write_string(&sb, dst)
				rest = rest[end:]
			}
		}
	}
	strings.write_string(&sb, rest)
	return strings.to_string(sb)
}

@(private = "file")
wl_notes_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	wl_import.notes_added = wl_import_notes(wl_import.notes[:], "")
}

@(private = "file")
wl_notes_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	wl_import.notes_in_flight = false
	wl_notes_finish()
	diri_os_request_render()
}

@(private = "file")
wl_notes_finish :: proc() {
	wl_import.added += wl_import.notes_added
	for n in wl_import.notes do delete(n)
	delete(wl_import.notes)
	wl_import.notes = nil
	wl_import.running = false
}

// The quiet line at the bottom of the window while imports run, and for a few seconds after.
wl_import_draw :: proc(dl: ^Draw_List, th: ^Theme, sheet: Rect, dt: f32) -> bool {
	if d := &g_app.d1_rows; !wl_import.running && d.waiting > 0 && d.notice_s < 12 { // once per launch
		d.notice_s += dt
		label := fmt.tprintf(WL_COPY[g_app.locale][.Import_No_Room], d.waiting)
		draw_text_centered_y(dl, label, sheet.x + (sheet.w - measure_text(label, 12)) * 0.5, Rect{sheet.x, sheet.y + sheet.h - 30, sheet.w, 20}, 12, th.text_muted)
		return true
	}
	if !wl_import.running && wl_import.shown == 0 && wl_import.added == 0 do return false
	if !wl_import.running {
		wl_import.shown += dt
		if wl_import.shown > 4 {
			wl_import.added = 0
			wl_import.shown = 0
			return false
		}
	}
	a := wl_import.running ? f32(1) : 1 - clamp((wl_import.shown - 3.4) / 0.6, 0, 1)
	label := wl_import.running ? wl_t(.Import_Running) : wl_t(.Import_Finished)
	col := th.text_muted
	col[3] *= a
	tw := measure_text(label, 12)
	draw_text_centered_y(dl, label, sheet.x + (sheet.w - tw) * 0.5, Rect{sheet.x, sheet.y + sheet.h - 30, sheet.w, 20}, 12, col)
	return true
}

// Diri 1.0 only (projects, sessions, hosts, notes), for "Move from Diri 1.0" (diri1_move_ui.odin).
wl_plan_scan_diri1 :: proc(home: string) -> Wl_Plan {
	p: Wl_Plan
	h := strings.trim_right(home, "/")
	if len(h) > 0 do wl_scan_diri1(&p, h)
	p.scanned = true
	return p
}
