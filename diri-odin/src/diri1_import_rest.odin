package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// The rest of Diri 1.0, brought over on its own at launch (after the welcome, unless Diri 1.0 was
// unticked there). Read-only on the 1.0 side; it works with 1.0 closed, from its files.
//
//   Accounts     the daemon's accounts_import_diri1 (diri1_accounts.odin), once per 1.0 profile
//   Appearance   1.0's terminal theme as Odin's matching preset, and its terminal text size. Any
//                1.0 font family lands on Odin's one terminal face (system monospace). Cursor
//                shape and line height have no Odin setting and stay as they are. 1.0 had no
//                sidebar side (always left), so Odin's Left/Right choice is left alone.
//   Chats        Odin chats that continue a 1.0 conversation get its title too (set_thread_flags).
//   Layout       sidebar width, collapsed projects, project order: once. The window frame is
//                written before the window opens (diri1_rest_seed_window), also once. Pinned
//                sessions come with the sessions themselves (diri1_migrate.odin).
//   Titles       rows of 1.0 conversations show 1.0's title (the one the owner gave or 1.0 made),
//                kept over the terminal's own title, unless the row's title changed in Odin since.
//
// What already ran is recorded in ~/.diri-odin/diri1_import.json, with the title given to each
// conversation, so a later run never undoes a change made in Odin.

D1_Marker :: struct {
	prefs:       bool,
	font_family: bool, // 1.0's terminalFontFamily brought over once (also for 2.0.5 upgraders)
	layout:      bool,
	window:      bool,
	notes_rule: int, // which rule the notes came over by (diri1_notes.odin)
	applied: map[string]string, // row key -> title Odin gave it (heap)
	seen:    map[string]string, // hosts ("h:<id>") and notes ("n:<file>") brought over (diri1_auto.odin)
	has_seen: bool,
}

D1_Rest_Bg :: struct {
	marker:    D1_Marker,
	prefs:     Diri1_Prefs, // id lists dropped (temp memory); paths below instead
	collapsed: [dynamic]string, // project paths (heap)
	order:     [dynamic]string,
	titles:    map[string]string, // row key -> 1.0 title (heap)
	more:      D1_Auto, // diri1_auto.odin
}

D1_Rest :: struct {
	enabled:       bool, // the real app only (main); tests and renders never import
	started:       bool,
	accounts_sent: bool,
	ready:         bool,
	marker:        D1_Marker,
	titles:        map[string]string,
	writing:       bool,
	write_again:   bool,
	bg:            ^D1_Rest_Bg,
}

g_d1r: D1_Rest
g_d1r_test_font_pt: f32
g_d1r_test_font_family_buf: [256]u8
g_d1r_test_font_family_len: int

// ── Marker ───────────────────────────────────────────────────────────────────

diri1_marker_path :: proc() -> string {
	return fmt.tprintf("%s/diri1_import.json", diri_data_dir(context.temp_allocator))
}

diri1_marker_parse :: proc(data: []u8) -> (m: D1_Marker) {
	o, _ := store_parse(.Diri1_Import, data)
	return diri1_marker_from_json(o)
}

@(private = "file")
diri1_marker_from_json :: proc(o: json.Object) -> (m: D1_Marker) {
	m.applied = make(map[string]string)
	if o == nil do return
	m.prefs = json_obj_bool(o, "prefs", false)
	m.font_family = json_obj_bool(o, "font_family", false)
	m.layout = json_obj_bool(o, "layout", false)
	m.window = json_obj_bool(o, "window", false)
	m.notes_rule = json_obj_int(o, "notes", 0)
	if t, tok := o["titles"].(json.Object); tok {
		for k, tv in t do if s, sok := tv.(json.String); sok do m.applied[strings.clone(k)] = strings.clone(string(s))
	}
	m.seen = make(map[string]string)
	if t, tok := o["seen"].(json.Object); tok {
		m.has_seen = true
		for k, tv in t do if s, sok := tv.(json.String); sok do m.seen[strings.clone(k)] = strings.clone(string(s))
	}
	return
}

diri1_marker_json :: proc(m: ^D1_Marker, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, "{{\"version\":%d,\"prefs\":%v,\"layout\":%v,\"window\":%v,\"notes\":%d", STORE_VERSION[.Diri1_Import], m.prefs, m.layout, m.window, m.notes_rule)
	if m.font_family do strings.write_string(&sb, ",\"font_family\":true")
	strings.write_string(&sb, ",\"titles\":{")
	first := true
	for k, v in m.applied {
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, k)
		strings.write_byte(&sb, ':')
		json_write_str(&sb, v)
	}
	if m.has_seen {
		strings.write_string(&sb, `},"seen":{`)
		first = true
		for k, v in m.seen {
			if !first do strings.write_byte(&sb, ',')
			first = false
			json_write_str(&sb, k)
			strings.write_byte(&sb, ':')
			json_write_str(&sb, v)
		}
	}
	strings.write_string(&sb, "}}\n")
	return strings.to_string(sb)
}

diri1_marker_destroy :: proc(m: ^D1_Marker) {
	for k, v in m.applied {
		delete(k); delete(v)
	}
	delete(m.applied)
	for k, v in m.seen {
		delete(k); delete(v)
	}
	delete(m.seen)
	m^ = {}
}

diri1_marker_load :: proc(path: string) -> D1_Marker {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size > 4 << 20 do return diri1_marker_parse(nil)
	o, st := store_open(.Diri1_Import, path)
	m := diri1_marker_from_json(o)
	if o == nil && st != .Missing { // there was one: what comes over once has, and the person has changed it since
		m.prefs, m.font_family, m.layout, m.window, m.notes_rule = true, true, true, true, D1_NOTES_RULE
		_ = diri1_marker_save(path, &m)
	}
	return m
}

diri1_marker_save :: proc(path: string, m: ^D1_Marker) -> bool {
	diri_posix_mkdir_0700(strings.clone_to_cstring(path[:strings.last_index_byte(path, '/')], context.temp_allocator))
	body := diri1_marker_json(m)
	return store_save(path, body)
}

// ── 1.0's state: project roots and session titles ────────────────────────────

// Row keys: "r:<conversation id>" and "s:<1.0 session id>".
diri1_row_key :: proc(resume, source: string) -> string {
	if len(resume) > 0 do return fmt.tprintf("r:%s", resume)
	if len(source) > 0 do return fmt.tprintf("s:%s", source)
	return ""
}

// Project id -> root (temp), and every titled session's keys -> title (heap) into `titles`.
diri1_read_state_titles :: proc(d1_dir: string, titles: ^map[string]string) -> (roots: map[string]string) {
	roots = make(map[string]string, 16, context.temp_allocator)
	path := fmt.tprintf("%s/state.json", d1_dir)
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size > DIRI1_MAX_STATE_FILE_BYTES do return
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil do return
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != nil do return
	root, ok := v.(json.Object)
	if !ok do return
	if pa, pok := root["projects"].(json.Array); pok {
		for pv in pa {
			po := pv.(json.Object) or_continue
			id := json_obj_str(po, "id", "")
			r := strings.trim_right(json_obj_str(po, "root", ""), "/")
			if len(id) > 0 && len(r) > 0 do roots[id] = r
		}
	}
	if sa, sok := root["sessions"].(json.Array); sok {
		for sv in sa {
			so := sv.(json.Object) or_continue
			if json_obj_int(so, "titleSource", 1) == 0 do continue // 1.0's placeholder, not a title
			t := d1r_clean_title(json_obj_str(so, "title", ""))
			if len(t) == 0 do continue
			for key in ([2]string{diri1_row_key(json_obj_str(so, "agentSessionID", ""), ""), diri1_row_key("", json_obj_str(so, "id", ""))}) {
				if len(key) == 0 || key in titles^ do continue
				titles^[strings.clone(key)] = strings.clone(t)
			}
		}
	}
	return
}

// One line, at most 96 bytes, cut on a character boundary.
@(private = "file")
d1r_clean_title :: proc(raw: string) -> string {
	t := strings.trim_space(raw)
	if nl := strings.index_any(t, "\r\n"); nl >= 0 do t = strings.trim_space(t[:nl])
	n := min(len(t), 96)
	for n > 0 && n < len(t) && (t[n] & 0xC0) == 0x80 do n -= 1
	return t[:n]
}

// ── Pure decisions (tested) ──────────────────────────────────────────────────

// The title a row should show. First time: 1.0's (Odin never kept a title of its own for these
// rows). After that, only while the row still shows the title Odin gave it.
diri1_title_decide :: proc(current, d1, applied: string, has_applied: bool) -> (title: string, ok: bool) {
	if len(d1) == 0 do return
	if has_applied && current != applied do return // changed in Odin since
	return d1, true
}

// Moves (from, to) that put the projects of `order` first, in that order; the rest keep theirs.
// Each move is one reorder_group (remove at `from`, insert at `to`).
diri1_order_moves :: proc(current: []string, order: []string, allocator := context.temp_allocator) -> [dynamic][2]int {
	moves := make([dynamic][2]int, allocator)
	work := make([dynamic]string, 0, len(current), context.temp_allocator)
	for c in current do append(&work, c)
	k := 0
	for want in order {
		at := -1
		for w, i in work do if w == want do at = i
		if at < k do continue // not in Odin, or listed twice
		if at != k {
			append(&moves, [2]int{at, k})
			moved := work[at]
			ordered_remove(&work, at)
			inject_at(&work, k, moved)
		}
		k += 1
	}
	return moves
}

// 1.0 keeps the frame from the main display's top-left, y down; Cocoa counts from its bottom.
diri1_window_frame :: proc(p: ^Diri1_Prefs, primary_h: f32) -> (r: Screen_Rect, zoomed, full: bool) {
	r = Screen_Rect{p.window[0], primary_h > 0 ? primary_h - p.window[1] - p.window[3] : 0, p.window[2], p.window[3]}
	return r, p.window_mode == 1, p.window_mode == 2
}

// ── Window: before the window opens ──────────────────────────────────────────

D1_CGRect :: struct {
	x, y, w, h: f64,
}

when ODIN_OS == .Darwin {
	foreign import d1r_cg "system:CoreGraphics.framework"
	@(private = "file")
	foreign d1r_cg {
		@(link_name = "CGMainDisplayID")
		d1r_main_display :: proc "c" () -> u32 ---
		@(link_name = "CGDisplayBounds")
		d1r_display_bounds :: proc "c" (display: u32) -> D1_CGRect ---
	}
} else {
	@(private = "file")
	d1r_main_display :: proc "c" () -> u32 {return 0}
	@(private = "file")
	d1r_display_bounds :: proc "c" (display: u32) -> D1_CGRect {return {}}
}

// From main(), before diri_os_run: the only place the frame can still take effect this launch.
diri1_rest_seed_window :: proc() {
	if wl_diri1_import_off() do return
	g_d1r.enabled = true
	home := os.get_env("HOME", context.temp_allocator)
	d1 := diri1_support_dir_default()
	if len(d1) == 0 do return
	mpath := diri1_marker_path()
	g_d1_earlier = d1_earlier_find(diri_data_dir(context.temp_allocator)) // diri1_earlier.odin: before anything is written
	m := diri1_marker_load(mpath)
	defer diri1_marker_destroy(&m)
	if m.window do return
	p := diri1_prefs_read(home, d1)
	if p.has_window {
		r, zoomed, full := diri1_window_frame(&p, f32(d1r_display_bounds(d1r_main_display()).h))
		buf: [256]u8
		n := diri_format_window_frame_json(r, zoomed, full, raw_data(buf[:]), i32(len(buf)))
		dir := diri_ensure_data_dir()
		if n > 0 do _ = diri_atomic_write_file(strings.clone_to_cstring(fmt.tprintf("%s/window.json", dir), context.temp_allocator), raw_data(buf[:]), n)
	}
	m.window = true
	_ = diri1_marker_save(mpath, &m)
}

// ── At launch ────────────────────────────────────────────────────────────────

// Every frame: a few flag checks until it has run.
diri1_rest_tick :: proc(app: ^App_State) {
	if !g_d1r.enabled || app.onboarding.active || !app.prefs_synced_once do return
	if !g_d1r.started {
		g_d1r.started = true
		if wl_diri1_import_off() {
			g_d1r.enabled = false
			return
		}
		diri_os_dispatch_async_bg(d1r_bg_work, d1r_bg_done, nil)
	}
	if !g_d1r.accounts_sent && daemon_client_connected(&app.client) {
		g_d1r.accounts_sent = true
		accounts_client_import_diri1(&app.client)
	}
}

// Ticked again in a replayed welcome after it had been off since launch.
diri1_rest_turned_on :: proc() {
	if g_d1r.started && !g_d1r.enabled do g_d1r.enabled, g_d1r.started = true, false
}

@(private = "file")
d1r_bg_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	bg := new(D1_Rest_Bg)
	bg.titles = make(map[string]string)
	bg.marker = diri1_marker_load(diri1_marker_path())
	g_d1r.bg = bg
	home := os.get_env("HOME", context.temp_allocator)
	d1 := diri1_support_dir_default()
	if len(d1) == 0 do return
	d1_auto_read(&bg.more, &bg.marker, d1) // diri1_auto.odin: hosts and notes
	roots := diri1_read_state_titles(d1, &bg.titles)
	p := diri1_prefs_read(home, d1)
	for id in p.collapsed_ids do if r, ok := roots[id]; ok do append(&bg.collapsed, strings.clone(r))
	for id in p.order_ids do if r, ok := roots[id]; ok do append(&bg.order, strings.clone(r))
	p.collapsed_ids, p.order_ids = nil, nil // temp memory, gone after this
	bg.prefs = p
}

@(private = "file")
d1r_bg_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	bg := g_d1r.bg
	g_d1r.bg = nil
	if bg == nil do return
	g_d1r.marker = bg.marker
	g_d1r.titles = bg.titles
	d1_auto_apply(&g_app, &g_d1r.marker, &bg.more, &bg.prefs)
	diri1_rest_apply(&g_app, &g_d1r.marker, &bg.prefs, bg.collapsed[:], bg.order[:])
	for s in bg.collapsed do delete(s)
	for s in bg.order do delete(s)
	delete(bg.collapsed)
	delete(bg.order)
	free(bg)
	g_d1r.ready = true
	for i in 0 ..< g_app.agent_count {
		a := &g_app.agents[i]
		td := row_terminal(a)
		if td == nil do continue
		td.d1_title_checked = true
		_ = d1r_title_row(a)
	}
	if daemon_client_connected(&g_app.client) {
		for &dt in g_app.client.state.threads {
			if t, ok := diri1_chat_title(&dt); ok do d1r_send_title(&g_app.client, dt.id, t)
		}
	}
	d1r_marker_write()
	diri_os_request_render()
}

// Appearance and layout, each once. Returns how many settings changed.
diri1_rest_apply :: proc(app: ^App_State, m: ^D1_Marker, p: ^Diri1_Prefs, collapsed, order: []string) -> int {
	n := 0
	if !m.prefs && p.found {
		m.prefs = true
		if p.has_theme {
			app.dark_mode = p.theme_dark
			themes_app_is()
			g_themes.builtin_auto = false
			when ODIN_TEST {
				g_themes.selected = -1
				app.theme_preset = p.theme
			} else {
				themes_select_builtin(app, p.theme) // saves themes.json and the prefs
			}
			n += 1
		}
		if p.has_sidebar_w {
			app.sidebar_width = p.sidebar_width
			n += 1
		}
		if p.has_font_pt {
			when ODIN_TEST {
				g_d1r_test_font_pt = p.font_pt // other tests measure terminals in parallel
			} else {
				term_font_set(p.font_pt)
			}
			n += 1
		}
	}
	if !m.font_family && p.found {
		m.font_family = true
		if p.has_font_family {
			fam := string(p.font_family_buf[:p.font_family_len])
			when ODIN_TEST {
				g_d1r_test_font_family_len = copy(g_d1r_test_font_family_buf[:], fam)
				n += 1
			} else {
				if len(term_font_family()) == 0 {
					term_font_set_family(fam)
					n += 1
				}
			}
		}
	}
	if n > 0 && daemon_client_connected(&app.client) do persist_prefs_to_daemon(app)
	if !m.layout && p.found {
		m.layout = true
		for c in collapsed {
			for gi in 0 ..< app.group_count {
				g := &app.groups[gi]
				if strings.trim_right(string(g.path_buf[:g.path_len]), "/") == c && !g.collapsed {
					g.collapsed = true
					project_collapse_note(app, gi) // saved, like a click
					n += 1
				}
			}
		}
		paths := make([dynamic]string, 0, app.group_count, context.temp_allocator)
		for gi in 0 ..< app.group_count {
			g := &app.groups[gi]
			append(&paths, strings.clone(strings.trim_right(string(g.path_buf[:g.path_len]), "/"), context.temp_allocator))
		}
		for mv in diri1_order_moves(paths[:], order) {
			reorder_project_group(app, mv[0], mv[1])
			n += 1
		}
	}
	return n
}

// ── Titles ───────────────────────────────────────────────────────────────────

// terminal_names.odin, when a terminal would relabel its row: true keeps the row's title.
diri1_title_hold :: proc(a: ^Agent_Thread) -> bool {
	td := row_terminal(a)
	if td == nil do return false
	if td.title_from_diri1 do return true
	if !g_d1r.ready || td.d1_title_checked do return false
	td.d1_title_checked = true
	if d1r_title_row(a) {
		d1r_marker_write()
		return true
	}
	return false
}

@(private = "file")
d1r_title_row :: proc(a: ^Agent_Thread) -> bool {
	key := diri1_row_key(row_resume_id(a), row_diri1_source(a))
	d1, found := g_d1r.titles[key]
	if !found && len(row_resume_id(a)) > 0 && len(row_diri1_source(a)) > 0 {
		key = diri1_row_key("", row_diri1_source(a))
		d1, found = g_d1r.titles[key]
	}
	if !found do return false
	applied, has := g_d1r.marker.applied[key]
	t, ok := diri1_title_decide(string(a.title_buf[:a.title_len]), d1, applied, has)
	if !ok do return false
	tn := min(len(t), len(a.title_buf))
	copy(a.title_buf[:tn], t[:tn])
	a.title_len = tn
	a.has_key = false
	if td := row_terminal(a); td != nil do td.title_from_diri1 = true
	if !has || applied != string(a.title_buf[:tn]) {
		if has {
			delete(applied)
			g_d1r.marker.applied[key] = strings.clone(string(a.title_buf[:tn]))
		} else {
			g_d1r.marker.applied[strings.clone(key)] = strings.clone(string(a.title_buf[:tn]))
		}
	}
	return true
}

// An Odin chat that continues a 1.0 conversation: the title to give it, by the same rule as rows.
// Records it as given.
diri1_chat_title :: proc(dt: ^Store_Thread) -> (string, bool) {
	sid := len(dt.claude_sid) > 0 ? dt.claude_sid : (len(dt.codex_sid) > 0 ? dt.codex_sid : (len(dt.gemini_sid) > 0 ? dt.gemini_sid : dt.grok_sid))
	if len(sid) == 0 do return "", false
	key := diri1_row_key(sid, "")
	d1, found := g_d1r.titles[key]
	if !found do return "", false
	applied, has := g_d1r.marker.applied[key]
	t, ok := diri1_title_decide(dt.title, d1, applied, has)
	if !ok do return "", false
	if !has {
		g_d1r.marker.applied[strings.clone(key)] = strings.clone(t)
	} else if applied != t {
		delete(applied)
		g_d1r.marker.applied[key] = strings.clone(t)
	}
	return t, t != dt.title
}

@(private = "file")
d1r_send_title :: proc(c: ^Daemon_Client, tid, title: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"set_thread_flags\",\"thread_id\":")
	json_write_str(&sb, tid)
	strings.write_string(&sb, ",\"title\":")
	json_write_str(&sb, title)
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(c, strings.to_string(sb))
}

// ── Saving the record, off the main thread ───────────────────────────────────

@(private = "file")
d1r_marker_write :: proc() {
	when ODIN_TEST do return
	if g_d1r.writing {
		g_d1r.write_again = true
		return
	}
	g_d1r.writing = true
	body := new(string)
	body^ = strings.clone(diri1_marker_json(&g_d1r.marker))
	diri_os_dispatch_async_bg(d1r_write_work, d1r_write_done, body)
}

@(private = "file")
d1r_write_work :: proc "c" (ud: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	body := (^string)(ud)
	path := diri1_marker_path()
	diri_posix_mkdir_0700(strings.clone_to_cstring(diri_data_dir(context.temp_allocator), context.temp_allocator))
	_ = store_save(path, body^)
}

@(private = "file")
d1r_write_done :: proc "c" (ud: rawptr) {
	context = runtime.default_context()
	body := (^string)(ud)
	delete(body^)
	free(body)
	g_d1r.writing = false
	if g_d1r.write_again {
		g_d1r.write_again = false
		d1r_marker_write()
	}
}
