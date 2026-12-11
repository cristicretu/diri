package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// BROWSER EXTENSION CLIENT (`diri-cua mcp` side)
//
// Finds a native host socket in ext_bridge_dir() (newest first; a refused socket is a
// leftover of a crashed host and is removed), sends one request at a time and waits for
// its reply. Every request carries the chat's lane (DIRI_SESSION_ID), the tab-group label
// (DIRI_CUA_LABEL), the cursor colour (DIRI_CUA_TINT) and the agent's name (DIRI_CUA_AGENT).
//
// Surfaces from the extension are "tab:b<tabId>" so the model sees the same tool shape as
// the headless bridge ("tab:<target>").
// ═════════════════════════════════════════════════════════════════════════════

EXT_CALL_TIMEOUT_MS :: 45_000
EXT_SURFACE_PREFIX  :: "tab:b"

Ext_Client :: struct {
	fd:      posix.FD,
	open:    bool,
	rx:      [dynamic]u8,
	browser: string,
}

@(thread_local) g_ext: Ext_Client // one MCP worker per process; thread-local keeps tests apart

ext_lane :: proc() -> string {
	for k in ([2]string{"DIRI_SESSION_ID", "DIRIJOR_SESSION_ID"}) {
		if v := os.get_env(k, context.temp_allocator); len(v) > 0 do return v
	}
	return fmt.tprintf("pid-%d", posix.getpid())
}

ext_label :: proc() -> string {
	if v := os.get_env("DIRI_CUA_LABEL", context.temp_allocator); len(v) > 0 do return v
	if v := os.get_env("DIRI_CUA_AGENT", context.temp_allocator); len(v) > 0 do return v
	return "Agent"
}

// Socket paths in the bridge dir, newest first.
ext_socket_candidates :: proc(dir: string, allocator := context.temp_allocator) -> []string {
	Cand :: struct {
		path:  string,
		mtime: i64,
	}
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return nil
	cands := make([dynamic]Cand, 0, len(entries), context.temp_allocator)
	for fi in entries {
		if !strings.has_suffix(fi.name, ".sock") do continue
		append(&cands, Cand{path = fi.fullpath, mtime = time.time_to_unix_nano(fi.modification_time)})
	}
	slice.sort_by(cands[:], proc(a, b: Cand) -> bool { return a.mtime > b.mtime })
	out := make([]string, len(cands), allocator)
	for c, i in cands do out[i] = strings.clone(c.path, allocator)
	return out
}

ext_dial :: proc(path: string) -> (fd: posix.FD, refused: bool) {
	addr, ok := ext_sockaddr(path)
	if !ok do return -1, false
	fd = posix.socket(.UNIX, .STREAM)
	if fd < 0 do return -1, false
	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		e := posix.errno()
		posix.close(fd)
		return -1, e == .ECONNREFUSED
	}
	return fd, false
}

ext_disconnect :: proc() {
	if g_ext.open do posix.close(g_ext.fd)
	delete(g_ext.rx)
	delete(g_ext.browser)
	g_ext = {}
}

// True when a native host (and so the extension) is reachable.
ext_connect :: proc() -> bool {
	if g_ext.open do return true
	for p in ext_socket_candidates(ext_bridge_dir()) {
		fd, refused := ext_dial(p)
		if fd < 0 {
			if refused do _ = os.remove(p)
			continue
		}
		g_ext.fd = fd
		g_ext.open = true
		// One status round trip: proves the extension is there, and names the browser.
		reply, ok := ext_roundtrip(`{"op":"status"}`, 2000)
		if ok {
			if o, is_o := reply.(json.Object); is_o {
				if c, cok := o["connected"].(json.Boolean); cok && c {
					if b, bok := o["browser"].(json.String); bok do g_ext.browser = strings.clone(b)
					return true
				}
			}
		}
		ext_disconnect()
	}
	return false
}

@(private = "file")
ext_roundtrip :: proc(req: string, timeout_ms: int) -> (json.Value, bool) {
	if !g_ext.open do return nil, false
	trace_scope(.Nm) // trace.odin; the extension's own work is split out in ext_call
	if !ext_send_frame(g_ext.fd, req) {
		ext_disconnect()
		return nil, false
	}
	start := time.tick_now()
	tmp: [16384]u8
	for {
		if payload, ok, bad := ext_frame_take(&g_ext.rx); ok {
			v, err := json.parse(transmute([]u8)payload, allocator = context.temp_allocator)
			if err != .None do return nil, false
			return v, true
		} else if bad {
			ext_disconnect()
			return nil, false
		}
		left := timeout_ms - int(time.duration_milliseconds(time.tick_since(start)))
		if left <= 0 {
			ext_disconnect() // a late reply would be read as the next one's
			return nil, false
		}
		pfd := posix.pollfd{fd = g_ext.fd, events = {.IN}}
		if posix.poll(&pfd, 1, i32(left)) <= 0 do continue
		n := posix.read(g_ext.fd, &tmp[0], len(tmp))
		if n <= 0 {
			ext_disconnect()
			return nil, false
		}
		append(&g_ext.rx, ..tmp[:n])
	}
}

Ext_Reply :: struct {
	ok:    bool,
	obj:   json.Object,
	error: string,
	code:  string, // not_agent_tab | no_tab | ... ; "unreachable" when the host is gone
}

// Sends `op` with the lane fields plus `extra` (a JSON fragment of more keys, or "").
ext_call :: proc(op: string, extra: string, timeout_ms := EXT_CALL_TIMEOUT_MS) -> Ext_Reply {
	if !ext_connect() do return {code = "unreachable", error = "the browser extension is not connected"}
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":`)
	write_json_string(&sb, op)
	strings.write_string(&sb, `,"lane":`)
	write_json_string(&sb, ext_lane())
	strings.write_string(&sb, `,"label":`)
	write_json_string(&sb, ext_label())
	strings.write_string(&sb, `,"tint":`)
	write_json_string(&sb, strings.trim_prefix(os.get_env(TINT_ENV, context.temp_allocator), "#"))
	strings.write_string(&sb, `,"who":`)
	write_json_string(&sb, os.get_env("DIRI_CUA_AGENT", context.temp_allocator))
	if len(extra) > 0 {
		strings.write_byte(&sb, ',')
		strings.write_string(&sb, extra)
	}
	strings.write_byte(&sb, '}')
	v, ok := ext_roundtrip(strings.to_string(sb), timeout_ms)
	if !ok {
		trace_set_err("unreachable")
		return {code = "unreachable", error = "the browser stopped answering"}
	}
	o, _ := v.(json.Object)
	r := Ext_Reply{obj = o}
	if b, bok := o["ok"].(json.Boolean); bok do r.ok = b
	if s, sok := o["error"].(json.String); sok do r.error = s
	if s, sok := o["code"].(json.String); sok do r.code = s
	if tm, tok := o["t"].(json.Object); tok {
		trace_ext_split(ext_obj_f64(tm, "ext"), ext_obj_f64(tm, "load"), ext_obj_f64(tm, "script"), ext_obj_f64(tm, "shot"))
	}
	if !r.ok do trace_set_err(len(r.code) > 0 ? r.code : "ext_error")
	return r
}

ext_obj_str :: proc(o: json.Object, key: string) -> string {
	if s, ok := o[key].(json.String); ok do return s
	return ""
}

ext_obj_f64 :: proc(o: json.Object, key: string) -> f64 {
	#partial switch v in o[key] {
	case json.Integer: return f64(v)
	case json.Float:   return f64(v)
	}
	return 0
}

ext_obj_int :: proc(o: json.Object, key: string) -> int {
	#partial switch v in o[key] {
	case json.Integer: return int(v)
	case json.Float:   return int(v)
	}
	return 0
}

ext_is_surface :: proc(surface: string) -> bool {
	return strings.has_prefix(surface, EXT_SURFACE_PREFIX)
}

ext_tab_of :: proc(surface: string) -> string {
	return strings.trim_prefix(surface, EXT_SURFACE_PREFIX)
}

// The Ab_Tab that keeps last-snapshot state for diffs of an extension tab.
ext_ab_tab :: proc(tab_id: string) -> ^Ab_Tab {
	sid := fmt.tprintf("%s%s", EXT_SURFACE_PREFIX, tab_id)
	if t := ab_tab_find(sid); t != nil do return t
	append(&g_ab.tabs, Ab_Tab{surface_id = strings.clone(sid), target_id = strings.clone(tab_id), ext = true})
	return &g_ab.tabs[len(g_ab.tabs) - 1]
}

// ── Tool entry points (same text shapes as agent_browser.odin) ──────────────

EXT_LOGGED_OUT_NOTE :: "This page is in Diri's own browser, which is signed in to nothing. If the task needs the person's accounts, ask them to connect their browser in Diri (Settings, Computer use).\n"

ext_open :: proc(url: string, find: string, max_chars: int, allocator := context.allocator) -> (text: string, surface_id: string, err: string, unreachable: bool) {
	extra := fmt.tprintf(`"url":%s`, ab_json_quote(ab_normalize_url(url)))
	r := ext_call("open", extra)
	if r.code == "unreachable" do return "", "", r.error, true
	if !r.ok do return "", "", r.error, false
	tab := fmt.tprintf("%d", ext_obj_int(r.obj, "tab"))
	t := ext_ab_tab(tab)
	snap := ab_split_snapshot(ext_obj_str(r.obj, "text"))
	return ab_render_after(t, snap, find, max_chars, true, allocator), t.surface_id, "", false
}

// Runs `fn` once; a refusal for a tab the person owns goes to the approval card, and on
// "allow" the tab is approved for this chat and `fn` runs again.
@(private = "file")
ext_with_approval :: proc(op, tab, extra: string, timeout_ms := EXT_CALL_TIMEOUT_MS) -> Ext_Reply {
	args := len(extra) > 0 ? fmt.tprintf(`"tab":%s,%s`, tab, extra) : fmt.tprintf(`"tab":%s`, tab)
	r := ext_call(op, args, timeout_ms)
	if r.code != "not_agent_tab" do return r
	title, url := ext_tab_info(tab)
	allow, why := cua_ask_tab(title, url)
	if !allow {
		trace_set_err("denied")
		return {code = "denied", error = len(why) > 0 ? why : fmt.tprintf("The person did not allow using the tab %q. Open a new tab with cua_open instead.", title)}
	}
	a := ext_call("approve", fmt.tprintf(`"tab":%s`, tab))
	if !a.ok do return a
	trace_retry()
	return ext_call(op, args, timeout_ms)
}

ext_tab_info :: proc(tab: string) -> (title, url: string) {
	r := ext_call("tabs", "")
	if !r.ok do return "this tab", ""
	arr, _ := r.obj["tabs"].(json.Array)
	for v in arr {
		o := v.(json.Object) or_continue
		if fmt.tprintf("%d", ext_obj_int(o, "tab")) == tab do return ext_obj_str(o, "title"), ext_obj_str(o, "url")
	}
	return "this tab", ""
}

ext_observe :: proc(surface: string, mode: string, find: string, max_chars: int, allocator := context.allocator) -> (text: string, image_b64: string, err: string) {
	tab := ext_tab_of(surface)
	if mode == "screenshot" || mode == "vision" {
		r := ext_with_approval("screenshot", tab, "")
		if !r.ok do return "", "", r.error
		return fmt.aprintf("[%s] screenshot %dx%d jpeg", surface, ext_obj_int(r.obj, "w"), ext_obj_int(r.obj, "h"), allocator = allocator),
			strings.clone(ext_obj_str(r.obj, "data"), allocator), ""
	}
	r := ext_with_approval("snapshot", tab, "")
	if !r.ok do return "", "", r.error
	t := ext_ab_tab(tab)
	snap := ab_split_snapshot(ext_obj_str(r.obj, "text"))
	return ab_render_after(t, snap, find, max_chars, mode != "diff", allocator), "", ""
}

// `actions_json` is the tool call's actions array, passed through as written.
ext_act :: proc(surface: string, actions_json: string, find: string, max_chars: int, allocator := context.allocator) -> (text: string, err: string) {
	tab := ext_tab_of(surface)
	t := ext_ab_tab(tab)
	url_before := strings.clone(t.last_url, context.temp_allocator)
	r := ext_with_approval("act", tab, fmt.tprintf(`"steps":%s`, actions_json), 120_000)
	if !r.ok do return "", r.error
	steps := 0
	if v, perr := json.parse(transmute([]u8)actions_json, allocator = context.temp_allocator); perr == .None {
		if a, ok := v.(json.Array); ok do steps = len(a)
	}
	snap := ab_split_snapshot(ext_obj_str(r.obj, "text"))
	body := ab_render_after(t, snap, find, max_chars, snap.url != url_before, context.temp_allocator)
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "%d/%d steps in %d ms\n", ext_obj_int(r.obj, "executed"), steps, ext_obj_int(r.obj, "ms"))
	if e := ext_obj_str(r.obj, "error"); len(e) > 0 do fmt.sbprintf(&sb, "stopped: %s\n", e)
	strings.write_string(&sb, body)
	return strings.to_string(sb), ""
}

ext_close :: proc(surface: string) -> (ok: bool, err: string) {
	tab := ext_tab_of(surface)
	r := ext_call("close", fmt.tprintf(`"tab":%s`, tab))
	if !r.ok do return false, len(r.error) > 0 ? r.error : "could not close tab"
	for i := 0; i < len(g_ab.tabs); i += 1 {
		if g_ab.tabs[i].surface_id == surface {
			delete(g_ab.tabs[i].surface_id)
			delete(g_ab.tabs[i].target_id)
			delete(g_ab.tabs[i].last_snap)
			delete(g_ab.tabs[i].last_url)
			ordered_remove(&g_ab.tabs, i)
			break
		}
	}
	return true, ""
}

// The person's tabs and this chat's, for cua_list_surfaces. Titles and URLs only.
// Bounded to 40 tabs (prioritizing agent-owned & approved tabs first) to keep tokens tiny.
ext_list_surfaces_json :: proc(sb: ^strings.Builder, filter: string, first: bool) -> int {
	r := ext_call("tabs", "")
	if !r.ok do return 0
	arr, _ := r.obj["tabs"].(json.Array)
	n := 0
	low := strings.to_lower(filter, context.temp_allocator)
	MAX_TABS :: 40
	for pass in 0 ..< 2 {
		for v in arr {
			if n >= MAX_TABS do break
			o := v.(json.Object) or_continue
			mine, _ := o["mine"].(json.Boolean)
			approved, _ := o["approved"].(json.Boolean)
			if pass == 0 && !mine && !approved do continue
			if pass == 1 && (mine || approved) do continue
			title := ext_obj_str(o, "title")
			url := ext_obj_str(o, "url")
			if len(low) > 0 && !strings.contains(strings.to_lower(title, context.temp_allocator), low) && !strings.contains(strings.to_lower(url, context.temp_allocator), low) && !strings.contains("browser_tab", low) do continue
			if !first || n > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, `{"id":`)
			write_json_string(sb, fmt.tprintf("%s%d", EXT_SURFACE_PREFIX, ext_obj_int(o, "tab")))
			strings.write_string(sb, `,"kind":"browser_tab","title":`)
			write_json_string(sb, title)
			strings.write_string(sb, `,"app_or_url":`)
			write_json_string(sb, url)
			access := mine ? "yours" : (approved ? "allowed" : "ask")
			strings.write_string(sb, `,"access":`)
			write_json_string(sb, access)
			strings.write_byte(sb, '}')
			n += 1
		}
	}
	return n
}

ab_normalize_url :: proc(url: string) -> string {
	u := strings.trim_space(url)
	if len(u) == 0 do return "about:blank"
	if strings.contains(u, "://") || strings.has_prefix(u, "about:") || strings.has_prefix(u, "data:") do return u
	local := strings.has_prefix(u, "localhost") || strings.has_prefix(u, "127.") || strings.has_prefix(u, "0.0.0.0") || strings.has_prefix(u, "[::1]")
	return fmt.tprintf("%s://%s", local ? "http" : "https", u)
}
