package cua

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// ACTIVE HUMAN CONTEXT + DUAL-MONITOR PARALLEL ANALYST GATHER
//
// Lets agents operate seamlessly right where the person's cursor already is
// across 3–4 already-open existing windows:
//   1. `cua_context` / `{"op": "context"}` / `cua_list_surfaces(include_context:true)`:
//      <5ms zero-focus-steal capture of frontmost app/window, active
//      AXSelectedText (what the human currently highlighted), focused role +
//      caret range, and top 3 MRU open windows.
//   2. `{"op": "gather", "surfaces": [...], "find": "...", "into": "@pipe:research"}`:
//      Concurrently observes multiple already-open surfaces in parallel OS
//      threads (lock-free per desktop window), returning structured per-surface
//      snapshots/matches in <1s wall clock and optionally writing to `@pipe:`.
// ═════════════════════════════════════════════════════════════════════════════

Human_Mru_Window :: struct {
	surface_id: string,
	window_id:  u32,
	pid:        i32,
	app_name:   string,
	title:      string,
	bundle_id:  string,
}

Human_Context :: struct {
	ok:                  bool,
	frontmost_surface:   string,
	frontmost_pid:       i32,
	frontmost_window_id: u32,
	frontmost_app:       string,
	frontmost_bundle_id: string,
	frontmost_title:     string,
	focused_role:        string,
	focused_label:       string,
	selected_text:       string,
	caret_location:      int, // -1 when unknown
	caret_length:        int,
	mru_windows:         []Human_Mru_Window,
	elapsed_ms:          f64,
}

// Test hook so unit tests can verify context formatting and `include_context:true`
// deterministically without depending on live desktop windows or Accessibility state.
g_cua_test_context_set: bool
g_cua_test_context:     Human_Context

human_context_destroy :: proc(hc: ^Human_Context, allocator := context.allocator) {
	if hc == nil do return
	delete(hc.frontmost_surface, allocator)
	delete(hc.frontmost_app, allocator)
	delete(hc.frontmost_bundle_id, allocator)
	delete(hc.frontmost_title, allocator)
	delete(hc.focused_role, allocator)
	delete(hc.focused_label, allocator)
	delete(hc.selected_text, allocator)
	for w in hc.mru_windows {
		delete(w.surface_id, allocator)
		delete(w.app_name, allocator)
		delete(w.title, allocator)
		delete(w.bundle_id, allocator)
	}
	delete(hc.mru_windows, allocator)
	hc^ = {}
}

human_context_read :: proc(allocator := context.allocator) -> Human_Context {
	if g_cua_test_context_set {
		src := g_cua_test_context
		mrus := make([]Human_Mru_Window, len(src.mru_windows), allocator)
		for w, i in src.mru_windows {
			mrus[i] = Human_Mru_Window{
				surface_id = strings.clone(w.surface_id, allocator),
				window_id  = w.window_id,
				pid        = w.pid,
				app_name   = strings.clone(w.app_name, allocator),
				title      = strings.clone(w.title, allocator),
				bundle_id  = strings.clone(w.bundle_id, allocator),
			}
		}
		return Human_Context{
			ok                  = src.ok,
			frontmost_surface   = strings.clone(src.frontmost_surface, allocator),
			frontmost_pid       = src.frontmost_pid,
			frontmost_window_id = src.frontmost_window_id,
			frontmost_app       = strings.clone(src.frontmost_app, allocator),
			frontmost_bundle_id = strings.clone(src.frontmost_bundle_id, allocator),
			frontmost_title     = strings.clone(src.frontmost_title, allocator),
			focused_role        = strings.clone(src.focused_role, allocator),
			focused_label       = strings.clone(src.focused_label, allocator),
			selected_text       = strings.clone(src.selected_text, allocator),
			caret_location      = src.caret_location,
			caret_length        = src.caret_length,
			mru_windows         = mrus,
			elapsed_ms          = src.elapsed_ms,
		}
	}

	t0 := time.tick_now()
	raw: Cua_Active_Context
	ok := cua_hal_read_active_context(&raw)
	elapsed := time.duration_milliseconds(time.tick_since(t0))

	n_mru := clamp(int(raw.mru_count), 0, 3)
	mrus := make([]Human_Mru_Window, n_mru, allocator)
	for i in 0 ..< n_mru {
		mw := raw.mru_windows[i]
		mrus[i] = Human_Mru_Window{
			surface_id = mw.window_id != 0 ? fmt.aprintf("win:%d", mw.window_id, allocator = allocator) : strings.clone("", allocator),
			window_id  = mw.window_id,
			pid        = mw.pid,
			app_name   = strings.clone(cstr_buf_to_string(mw.app_name[:]), allocator),
			title      = strings.clone(cstr_buf_to_string(mw.title[:]), allocator),
			bundle_id  = strings.clone(cstr_buf_to_string(mw.bundle_id[:]), allocator),
		}
	}

	fsurf := raw.frontmost_window_id != 0 ? fmt.aprintf("win:%d", raw.frontmost_window_id, allocator = allocator) : strings.clone("", allocator)
	return Human_Context{
		ok                  = ok,
		frontmost_surface   = fsurf,
		frontmost_pid       = raw.frontmost_pid,
		frontmost_window_id = raw.frontmost_window_id,
		frontmost_app       = strings.clone(cstr_buf_to_string(raw.frontmost_app[:]), allocator),
		frontmost_bundle_id = strings.clone(cstr_buf_to_string(raw.frontmost_bundle_id[:]), allocator),
		frontmost_title     = strings.clone(cstr_buf_to_string(raw.frontmost_title[:]), allocator),
		focused_role        = strings.clone(cstr_buf_to_string(raw.focused_role[:]), allocator),
		focused_label       = strings.clone(cstr_buf_to_string(raw.focused_label[:]), allocator),
		selected_text       = strings.clone(cstr_buf_to_string(raw.selected_text[:]), allocator),
		caret_location      = int(raw.caret_location),
		caret_length        = int(raw.caret_length),
		mru_windows         = mrus,
		elapsed_ms          = elapsed,
	}
}

human_context_write_json :: proc(hc: ^Human_Context, sb: ^strings.Builder) {
	if hc == nil {
		strings.write_string(sb, `{"ok":false}`)
		return
	}
	fmt.sbprintf(sb, `{{"ok":%s,"elapsed_ms":%.2f,"frontmost":{{"pid":%d,"window_id":%d,"surface":`,
		hc.ok ? "true" : "false", hc.elapsed_ms, hc.frontmost_pid, hc.frontmost_window_id)
	write_json_string(sb, hc.frontmost_surface)
	strings.write_string(sb, `,"app":`)
	write_json_string(sb, hc.frontmost_app)
	strings.write_string(sb, `,"bundle_id":`)
	write_json_string(sb, hc.frontmost_bundle_id)
	strings.write_string(sb, `,"title":`)
	write_json_string(sb, hc.frontmost_title)
	strings.write_string(sb, `},"focused_role":`)
	write_json_string(sb, hc.focused_role)
	strings.write_string(sb, `,"focused_label":`)
	write_json_string(sb, hc.focused_label)
	strings.write_string(sb, `,"selected_text":`)
	write_json_string(sb, hc.selected_text)
	fmt.sbprintf(sb, `,"caret":{{"location":%d,"length":%d}},"mru_windows":[`, hc.caret_location, hc.caret_length)
	for w, idx in hc.mru_windows {
		if idx > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"surface":`)
		write_json_string(sb, w.surface_id)
		fmt.sbprintf(sb, `,"window_id":%d,"pid":%d,"app":`, w.window_id, w.pid)
		write_json_string(sb, w.app_name)
		strings.write_string(sb, `,"title":`)
		write_json_string(sb, w.title)
		strings.write_string(sb, `,"bundle_id":`)
		write_json_string(sb, w.bundle_id)
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, `]}`)
}

human_context_to_json :: proc(hc: ^Human_Context, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	human_context_write_json(hc, &sb)
	return strings.to_string(sb)
}

// ── Thread-Safe `@pipe:` Research Data Bus ───────────────────────────────────

@(private = "file")
g_pipe_mu: sync.Mutex

@(private = "file")
g_pipe_store: map[string]string

@(private = "file")
normalize_pipe_name :: proc(raw: string, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(raw)
	s = strings.trim_prefix(s, "@pipe:")
	s = strings.trim_prefix(s, "pipe:")
	s = strings.trim_space(s)
	if len(s) == 0 do return ""
	sb := strings.builder_make(allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' {
			strings.write_byte(&sb, c)
		} else {
			strings.write_byte(&sb, '_')
		}
	}
	return strings.to_string(sb)
}

human_pipe_write :: proc(pipe_target: string, payload: string, persist_disk := false) -> (canonical_name: string, ok: bool) {
	name := normalize_pipe_name(pipe_target, context.temp_allocator)
	if len(name) == 0 do return "", false

	sync.mutex_lock(&g_pipe_mu)
	if name in g_pipe_store {
		old_k, old_v := delete_key(&g_pipe_store, name)
		delete(old_k)
		delete(old_v)
	}
	g_pipe_store[strings.clone(name)] = strings.clone(payload)
	sync.mutex_unlock(&g_pipe_mu)

	if persist_disk {
		dir := strings.trim_space(os.get_env("DIRI_CUA_PIPE_DIR", context.temp_allocator))
		if len(dir) == 0 {
			if home := cua_home_dir(context.temp_allocator); len(home) > 0 {
				dir = fmt.tprintf("%s/.diri-odin/pipes", home)
			}
		}
		if len(dir) > 0 {
			_ = os.make_directory(dir)
			fpath := fmt.tprintf("%s/%s.json", dir, name)
			_ = os.write_entire_file(fpath, transmute([]u8)payload)
		}
	}
	return fmt.tprintf("@pipe:%s", name), true
}

human_pipe_read :: proc(pipe_target: string, allocator := context.allocator) -> (payload: string, ok: bool) {
	name := normalize_pipe_name(pipe_target, context.temp_allocator)
	if len(name) == 0 do return "", false
	sync.mutex_lock(&g_pipe_mu)
	defer sync.mutex_unlock(&g_pipe_mu)
	if v, found := g_pipe_store[name]; found {
		return strings.clone(v, allocator), true
	}
	return "", false
}

human_pipe_clear_all :: proc() {
	sync.mutex_lock(&g_pipe_mu)
	defer sync.mutex_unlock(&g_pipe_mu)
	for k, v in g_pipe_store {
		delete(k)
		delete(v)
	}
	delete(g_pipe_store)
	g_pipe_store = {}
}

// ── Dual-Monitor Parallel Analyst Gather (`op: "gather"`) ────────────────────

GATHER_MAX_SURFACES :: 8

Gather_Surface_Result :: struct {
	surface:    string,
	kind:       string,
	title:      string,
	ok:         bool,
	elapsed_ms: f64,
	snapshot:   string,
	error_msg:  string,
}

Gather_Report :: struct {
	elapsed_ms: f64,
	pipe:       string,
	results:    []Gather_Surface_Result,
}

gather_report_destroy :: proc(r: ^Gather_Report, allocator := context.allocator) {
	if r == nil do return
	delete(r.pipe, allocator)
	for res in r.results {
		delete(res.surface, allocator)
		delete(res.kind, allocator)
		delete(res.title, allocator)
		delete(res.snapshot, allocator)
		delete(res.error_msg, allocator)
	}
	delete(r.results, allocator)
	r^ = {}
}

@(private = "file")
g_gather_ext_mu: sync.Mutex

@(private = "file")
g_gather_ab_mu: sync.Mutex

@(private = "file")
Gather_Worker :: struct {
	reg_ptr:    rawptr,
	surface:    string,
	info:       Surface_Info,
	has_info:   bool,
	is_ext:     bool,
	is_tab:     bool,
	find_q:     string,
	max_chars:  int,
	result:     Gather_Surface_Result,
	out_alloc:  mem.Allocator,
}

@(private = "file")
gather_observe_worker_proc :: proc(data: rawptr) {
	gather_observe_worker(cast(^Gather_Worker)data)
}

@(private = "file")
gather_observe_worker :: proc(w: ^Gather_Worker) {
	defer free_all(context.temp_allocator)
	t0 := time.tick_now()
	w.result.surface = strings.clone(w.surface, w.out_alloc)

	if w.is_ext {
		sync.mutex_lock(&g_gather_ext_mu)
		txt, _, err := ext_observe(w.surface, "snapshot", w.find_q, w.max_chars, w.out_alloc)
		sync.mutex_unlock(&g_gather_ext_mu)
		w.result.kind = strings.clone("browser_tab", w.out_alloc)
		w.result.elapsed_ms = time.duration_milliseconds(time.tick_since(t0))
		if len(err) > 0 {
			delete(txt, w.out_alloc)
			w.result.error_msg = strings.clone(err, w.out_alloc)
		} else {
			w.result.ok = true
			w.result.snapshot = txt
		}
		return
	}

	if w.is_tab {
		sync.mutex_lock(&g_gather_ab_mu)
		txt, _, err := ab_observe(w.surface, "snapshot", w.find_q, w.max_chars, w.out_alloc)
		sync.mutex_unlock(&g_gather_ab_mu)
		w.result.kind = strings.clone("browser_tab", w.out_alloc)
		w.result.elapsed_ms = time.duration_milliseconds(time.tick_since(t0))
		if len(err) > 0 {
			delete(txt, w.out_alloc)
			w.result.error_msg = strings.clone(err, w.out_alloc)
		} else {
			w.result.ok = true
			w.result.snapshot = txt
		}
		return
	}

	if !w.has_info {
		w.result.elapsed_ms = time.duration_milliseconds(time.tick_since(t0))
		w.result.error_msg = fmt.aprintf("surface not found: %s", w.surface, allocator = w.out_alloc)
		return
	}

	w.result.kind = strings.clone(surface_kind_str(w.info.kind), w.out_alloc)
	w.result.title = strings.clone(w.info.title, w.out_alloc)

	// Lock-free per-window observation using thread-local temp arena (zero shared Session_Manager mutation).
	raw_nodes: []Ui_Node
	switch w.info.kind {
	case .Mock_Surface:
		if m := registry_find_mock(cast(^Surface_Registry)w.reg_ptr, w.surface); m != nil {
			raw_nodes = m.nodes[:]
		}
	case .Desktop_Window:
		raw_buf: [MAX_NODES]Cua_Raw_Node
		cnt := cua_hal_read_ax_tree(w.info.pid, w.info.window_id, &raw_buf[0], MAX_NODES, 24, 450)
		ax_nodes := raw_nodes_to_ui(raw_buf[:cnt], context.temp_allocator)
		if count_content_nodes(ax_nodes) < 3 && w.info.window_id != 0 {
			got_ocr := false
			if reflex_sidecar_daemon_listening() {
				if rnodes, rok := reflex_sidecar_ocr_delta(w.info.window_id, w.info.pid, 0, 0, 1, 1, false, MAX_NODES, context.temp_allocator); rok && len(rnodes) > 0 {
					raw_nodes = len(ax_nodes) > 0 ? merge_ax_and_ocr_nodes_dedup(ax_nodes, rnodes, MAX_NODES, context.temp_allocator) : rnodes
					got_ocr = true
				}
			}
			if !got_ocr {
				ocr_buf: [MAX_NODES]Cua_Raw_Node
				ocr_cnt := cua_hal_capture_window_ocr(w.info.window_id, 1280, 900, &ocr_buf[0], MAX_NODES)
				if ocr_cnt > 0 {
					ocr_nodes := raw_nodes_to_ui(ocr_buf[:ocr_cnt], context.temp_allocator)
					raw_nodes = len(ax_nodes) > 0 ? merge_ax_and_ocr_nodes_dedup(ax_nodes, ocr_nodes, MAX_NODES, context.temp_allocator) : ocr_nodes
				} else {
					raw_nodes = ax_nodes
				}
			}
		} else {
			raw_nodes = ax_nodes
		}
	case .Iphone_Mirror:
		cx, cy, cw, ch, chrome := iphone_mirror_resolve_layout(w.info, .Tree, context.temp_allocator)
		ocr_buf: [MAX_NODES]Cua_Raw_Node
		ocr_cnt := cua_hal_capture_window_ocr_region_fast(w.info.window_id, 2200, 2000, cx, cy, cw, ch, &ocr_buf[0], MAX_NODES)
		ocr_nodes := mirror_filter_soft_keyboard(raw_nodes_to_ui(ocr_buf[:ocr_cnt], context.temp_allocator), context.temp_allocator)
		if len(chrome) > 0 {
			merged := make([dynamic]Ui_Node, 0, min(len(ocr_nodes) + len(chrome), MAX_NODES), context.temp_allocator)
			for n in ocr_nodes do append(&merged, n)
			for n in chrome {
				if len(merged) >= MAX_NODES do break
				append(&merged, n)
			}
			raw_nodes = merged[:]
		} else {
			raw_nodes = ocr_nodes
		}
	case .Ios_Simulator:
		raw_buf: [MAX_NODES]Cua_Raw_Node
		cudid := strings.clone_to_cstring(w.info.udid, context.temp_allocator)
		cnt := cua_sim_observe_ocr(cudid, &raw_buf[0], MAX_NODES)
		raw_nodes = raw_nodes_to_ui(raw_buf[:cnt], context.temp_allocator)
	case .Browser_Tab:
		cdp_nodes, ok := cdp_observe_tab(w.info.ws_url, context.temp_allocator)
		if !ok {
			w.result.elapsed_ms = time.duration_milliseconds(time.tick_since(t0))
			w.result.error_msg = strings.clone("failed to observe Chrome tab via CDP", w.out_alloc)
			return
		}
		raw_nodes = cdp_nodes[:]
	case .Remote_Proxy:
		w.result.elapsed_ms = time.duration_milliseconds(time.tick_since(t0))
		w.result.error_msg = strings.clone("remote surface proxy requires host dispatch", w.out_alloc)
		return
	}

	snap := Ui_Snapshot{
		seq        = 1,
		surface_id = w.surface,
		kind       = w.info.kind,
		title      = w.info.title,
		url_or_app = w.info.app_or_url,
	}
	compact_nodes_into_snapshot(raw_nodes, &snap, MAX_NODES, context.temp_allocator)
	txt := format_snapshot_tree(&snap, context.temp_allocator, w.find_q, false)
	if w.max_chars > 0 && len(txt) > w.max_chars {
		txt = utf8_truncate_bytes(txt, w.max_chars)
	}
	w.result.ok = true
	w.result.snapshot = strings.clone(txt, w.out_alloc)
	w.result.elapsed_ms = time.duration_milliseconds(time.tick_since(t0))
}

// Concurrently observes `surfaces` (up to `GATHER_MAX_SURFACES`) in parallel OS
// threads, returning per-surface snapshots/matches and optionally writing the
// structured JSON into `@pipe:<name>`.
human_gather_surfaces :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	surfaces: []string,
	find_q := "",
	into_pipe := "",
	max_chars := 4000,
	allocator := context.allocator,
) -> Gather_Report {
	t0 := time.tick_now()
	n := min(len(surfaces), GATHER_MAX_SURFACES)
	rep := Gather_Report{
		results = make([]Gather_Surface_Result, n, allocator),
	}
	if n == 0 {
		rep.elapsed_ms = time.duration_milliseconds(time.tick_since(t0))
		return rep
	}

	workers := make([]Gather_Worker, n, context.temp_allocator)
	for i in 0 ..< n {
		sid := strings.trim_space(surfaces[i])
		is_e := ext_is_surface(sid)
		is_t := !is_e && surface_id_prefix(sid) == "tab"
		info: Surface_Info
		has_i := false
		if !is_e && !is_t && reg != nil {
			info, has_i = registry_resolve_surface(reg, sm, sid, context.temp_allocator)
		}
		workers[i] = Gather_Worker{
			reg_ptr   = rawptr(reg),
			surface   = sid,
			info      = info,
			has_info  = has_i,
			is_ext    = is_e,
			is_tab    = is_t,
			find_q    = find_q,
			max_chars = max_chars,
			out_alloc = allocator,
		}
	}

	if n == 1 {
		gather_observe_worker(&workers[0])
	} else {
		threads := make([]^thread.Thread, n, context.temp_allocator)
		for i in 0 ..< n {
			threads[i] = thread.create_and_start_with_data(rawptr(&workers[i]), gather_observe_worker_proc)
			if threads[i] == nil {
				gather_observe_worker(&workers[i])
			}
		}
		for th in threads {
			if th != nil {
				thread.join(th)
				thread.destroy(th)
			}
		}
	}

	for i in 0 ..< n {
		rep.results[i] = workers[i].result
	}
	rep.elapsed_ms = time.duration_milliseconds(time.tick_since(t0))

	if len(strings.trim_space(into_pipe)) > 0 {
		payload := human_gather_to_json(&rep, context.temp_allocator)
		if cname, pok := human_pipe_write(into_pipe, payload, reg != nil && !reg.mock_only); pok {
			rep.pipe = strings.clone(cname, allocator)
		}
	}
	return rep
}

human_gather_write_json :: proc(rep: ^Gather_Report, sb: ^strings.Builder) {
	if rep == nil {
		strings.write_string(sb, `{"count":0,"surfaces":[]}`)
		return
	}
	fmt.sbprintf(sb, `{{"count":%d,"elapsed_ms":%.2f`, len(rep.results), rep.elapsed_ms)
	if len(rep.pipe) > 0 {
		strings.write_string(sb, `,"pipe":`)
		write_json_string(sb, rep.pipe)
	}
	strings.write_string(sb, `,"surfaces":[`)
	for r, idx in rep.results {
		if idx > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"surface":`)
		write_json_string(sb, r.surface)
		strings.write_string(sb, `,"kind":`)
		write_json_string(sb, r.kind)
		if len(r.title) > 0 {
			strings.write_string(sb, `,"title":`)
			write_json_string(sb, r.title)
		}
		fmt.sbprintf(sb, `,"ok":%s,"elapsed_ms":%.2f`, r.ok ? "true" : "false", r.elapsed_ms)
		if len(r.snapshot) > 0 {
			strings.write_string(sb, `,"snapshot":`)
			write_json_string(sb, r.snapshot)
		}
		if len(r.error_msg) > 0 {
			strings.write_string(sb, `,"error":`)
			write_json_string(sb, r.error_msg)
		}
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, `]}`)
}

human_gather_to_json :: proc(rep: ^Gather_Report, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	human_gather_write_json(rep, &sb)
	return strings.to_string(sb)
}
