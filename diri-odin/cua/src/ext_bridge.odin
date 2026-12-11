package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// BROWSER EXTENSION CLIENT (`diri-cua mcp` side, multi-profile aware)
//
// Discovers ALL live native host sockets in ext_bridge_dir() (newest first; a
// refused socket is a leftover of a crashed host and is removed), learns each
// connection's browser + profile (name and folder from Local State), and routes
// requests to the matching profile.
//
// Surface IDs:
//   - Single connected profile: `"tab:b<tabId>"` (backward-compatible)
//   - Multiple profiles (or explicit profile target): `"tab:b-<tag>:<tabId>"`
//     (e.g. `"tab:b-research:42"`), self-routing unambiguously across profiles.
// ═════════════════════════════════════════════════════════════════════════════

EXT_CALL_TIMEOUT_MS :: 45_000
EXT_SURFACE_PREFIX  :: "tab:b"

Ext_Conn :: struct {
	sock_path:   string,
	fd:          posix.FD,
	open:        bool,
	rx:          [dynamic]u8,
	browser:     string,
	version:     string,
	profile:     string, // e.g. "Research", "Work", "You"
	profile_dir: string, // e.g. "Profile 1", "Default"
	tag:         string, // unique URL/ID-safe slug for this connection (e.g. "research", "default")
}

Ext_Pool :: struct {
	conns: [dynamic]Ext_Conn,
}

@(thread_local) g_ext_pool: Ext_Pool // one MCP worker per process; thread-local keeps tests apart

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

@(private = "file")
ext_conn_close :: proc(c: ^Ext_Conn) {
	if c.open do posix.close(c.fd)
	delete(c.sock_path)
	delete(c.rx)
	delete(c.browser)
	delete(c.version)
	delete(c.profile)
	delete(c.profile_dir)
	delete(c.tag)
	c^ = {}
}

ext_disconnect :: proc() {
	for &c in g_ext_pool.conns do ext_conn_close(&c)
	delete(g_ext_pool.conns)
	g_ext_pool = {}
}

@(private = "file")
ext_conn_roundtrip :: proc(c: ^Ext_Conn, req: string, timeout_ms: int) -> (json.Value, bool) {
	if c == nil || !c.open do return nil, false
	trace_scope(.Nm) // trace.odin; the extension's own work is split out in ext_call_conn
	if !ext_send_frame(c.fd, req) {
		c.open = false
		return nil, false
	}
	start := time.tick_now()
	tmp: [16384]u8
	for {
		if payload, ok, bad := ext_frame_take(&c.rx); ok {
			v, err := json.parse(transmute([]u8)payload, allocator = context.temp_allocator)
			if err != .None do return nil, false
			return v, true
		} else if bad {
			c.open = false
			return nil, false
		}
		left := timeout_ms - int(time.duration_milliseconds(time.tick_since(start)))
		if left <= 0 {
			c.open = false // a late reply would be read as the next one's
			return nil, false
		}
		pfd := posix.pollfd{fd = c.fd, events = {.IN}}
		if posix.poll(&pfd, 1, i32(left)) <= 0 do continue
		n := posix.read(c.fd, &tmp[0], len(tmp))
		if n <= 0 {
			c.open = false
			return nil, false
		}
		append(&c.rx, ..tmp[:n])
	}
}

@(private = "file")
ext_prune_closed :: proc() {
	i := 0
	for i < len(g_ext_pool.conns) {
		if !g_ext_pool.conns[i].open {
			ext_conn_close(&g_ext_pool.conns[i])
			ordered_remove(&g_ext_pool.conns, i)
			continue
		}
		i += 1
	}
}

@(private = "file")
ext_unique_tag :: proc(browser, profile, profile_dir, sock_path: string) -> string {
	base_src := len(profile) > 0 ? profile : (len(profile_dir) > 0 ? profile_dir : browser)
	base := ext_tag(base_src, context.temp_allocator)
	taken := proc(cand: string) -> bool {
		for &c in g_ext_pool.conns {
			if c.open && c.tag == cand do return true
		}
		return false
	}
	if !taken(base) do return strings.clone(base)
	if len(profile_dir) > 0 {
		alt := ext_tag(fmt.tprintf("%s-%s", browser, profile_dir), context.temp_allocator)
		if !taken(alt) do return strings.clone(alt)
	}
	for n := 2; n < 64; n += 1 {
		alt := fmt.tprintf("%s-%d", base, n)
		if !taken(alt) do return strings.clone(alt)
	}
	return strings.clone(ext_tag(sock_path, context.temp_allocator))
}

// Human-readable profile info shown in surface headers, e.g. "Research (Profile 1, Helium)".
ext_conn_profile_info :: proc(c: ^Ext_Conn, allocator := context.temp_allocator) -> string {
	if c == nil do return ""
	has_p := len(c.profile) > 0
	has_d := len(c.profile_dir) > 0
	has_b := len(c.browser) > 0
	if has_p && has_d && !strings.equal_fold(c.profile, c.profile_dir) {
		if has_b do return fmt.aprintf("%s (%s, %s)", c.profile, c.profile_dir, c.browser, allocator = allocator)
		return fmt.aprintf("%s (%s)", c.profile, c.profile_dir, allocator = allocator)
	}
	if has_p {
		if has_b do return fmt.aprintf("%s (%s)", c.profile, c.browser, allocator = allocator)
		return strings.clone(c.profile, allocator)
	}
	if has_d {
		if has_b do return fmt.aprintf("%s (%s)", c.profile_dir, c.browser, allocator = allocator)
		return strings.clone(c.profile_dir, allocator)
	}
	return strings.clone(c.browser, allocator)
}

// Discovers and connects to every live native host socket in ext_bridge_dir().
// Returns true when at least one profile connection is open.
ext_connect :: proc() -> bool {
	ext_prune_closed()
	for p in ext_socket_candidates(ext_bridge_dir()) {
		already := false
		for &ex in g_ext_pool.conns {
			if ex.open && ex.sock_path == p {
				already = true
				break
			}
		}
		if already do continue

		fd, refused := ext_dial(p)
		if fd < 0 {
			if refused do _ = os.remove(p)
			continue
		}
		c := Ext_Conn{sock_path = strings.clone(p), fd = fd, open = true}
		reply, ok := ext_conn_roundtrip(&c, `{"op":"status"}`, 2000)
		if ok {
			if o, is_o := reply.(json.Object); is_o {
				if conn, cok := o["connected"].(json.Boolean); cok && conn {
					c.browser = strings.clone(ext_obj_str(o, "browser"))
					c.version = strings.clone(ext_obj_str(o, "version"))
					c.profile = strings.clone(ext_obj_str(o, "profile"))
					c.profile_dir = strings.clone(ext_obj_str(o, "profile_dir"))
					c.tag = ext_unique_tag(c.browser, c.profile, c.profile_dir, c.sock_path)
					append(&g_ext_pool.conns, c)
					continue
				}
			}
		}
		ext_conn_close(&c)
	}
	return len(g_ext_pool.conns) > 0
}

ext_connected_browser :: proc() -> string {
	if len(g_ext_pool.conns) == 0 do return ""
	return g_ext_pool.conns[0].browser
}

ext_connected_profile :: proc() -> (profile, profile_dir: string) {
	if len(g_ext_pool.conns) == 0 do return "", ""
	return g_ext_pool.conns[0].profile, g_ext_pool.conns[0].profile_dir
}

// Lists connected profiles for error messages.
ext_profiles_list_text :: proc(allocator := context.temp_allocator) -> string {
	if len(g_ext_pool.conns) == 0 do return "none"
	sb := strings.builder_make(allocator)
	for &c, i in g_ext_pool.conns {
		if i > 0 do strings.write_string(&sb, ", ")
		info := ext_conn_profile_info(&c, context.temp_allocator)
		if len(info) > 0 do strings.write_string(&sb, info)
		else do strings.write_string(&sb, c.tag)
	}
	return strings.to_string(sb)
}

// Selects the connection matching `profile_query` (name, folder, tag, or "browser profile").
// Empty query returns the newest/primary connection.
ext_select_conn :: proc(profile_query: string) -> (conn: ^Ext_Conn, err: string) {
	if !ext_connect() do return nil, "the browser extension is not connected"
	q := strings.trim_space(profile_query)
	if len(q) == 0 do return &g_ext_pool.conns[0], ""

	ql := strings.to_lower(q, context.temp_allocator)
	// Pass 1: exact case-insensitive match on profile name, folder, or tag.
	for &c in g_ext_pool.conns {
		if strings.equal_fold(c.profile, q) || strings.equal_fold(c.profile_dir, q) || strings.equal_fold(c.tag, q) {
			return &c, ""
		}
	}
	// Pass 2: exact match on "<browser> <profile>" or "<browser>: <profile>".
	for &c in g_ext_pool.conns {
		combo := strings.to_lower(ext_conn_profile_info(&c, context.temp_allocator), context.temp_allocator)
		if combo == ql do return &c, ""
	}
	// Pass 3: substring match on profile name, folder, tag, or combined info.
	for &c in g_ext_pool.conns {
		if (len(c.profile) > 0 && strings.contains(strings.to_lower(c.profile, context.temp_allocator), ql)) ||
		   (len(c.profile_dir) > 0 && strings.contains(strings.to_lower(c.profile_dir, context.temp_allocator), ql)) ||
		   strings.contains(strings.to_lower(ext_conn_profile_info(&c, context.temp_allocator), context.temp_allocator), ql) {
			return &c, ""
		}
	}
	return nil, fmt.tprintf("no connected browser profile matches %q; connected profiles: %s", q, ext_profiles_list_text())
}

Ext_Reply :: struct {
	ok:    bool,
	obj:   json.Object,
	error: string,
	code:  string, // not_agent_tab | no_tab | no_profile | unreachable
}

// Sends `op` to a specific profile connection.
ext_call_conn :: proc(c: ^Ext_Conn, op: string, extra: string, timeout_ms := EXT_CALL_TIMEOUT_MS) -> Ext_Reply {
	if c == nil || !c.open {
		return {code = "unreachable", error = "the browser extension is not connected"}
	}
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
	v, ok := ext_conn_roundtrip(c, strings.to_string(sb), timeout_ms)
	if !ok {
		ext_prune_closed()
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

// Sends `op` to the primary/default connected profile (kept for callers & tests).
ext_call :: proc(op: string, extra: string, timeout_ms := EXT_CALL_TIMEOUT_MS) -> Ext_Reply {
	if !ext_connect() do return {code = "unreachable", error = "the browser extension is not connected"}
	return ext_call_conn(&g_ext_pool.conns[0], op, extra, timeout_ms)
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

// Parses both `"tab:b42"` -> (tag="", tab="42") and `"tab:b-research:42"` -> (tag="research", tab="42").
ext_parse_surface :: proc(surface: string) -> (conn_tag: string, tab_id: string) {
	rest := strings.trim_prefix(surface, EXT_SURFACE_PREFIX)
	if strings.has_prefix(rest, "-") {
		if col := strings.index_byte(rest, ':'); col > 1 {
			return rest[1:col], rest[col + 1:]
		}
	}
	return "", rest
}

ext_tab_of :: proc(surface: string) -> string {
	_, tab := ext_parse_surface(surface)
	return tab
}

ext_surface_id_for :: proc(c: ^Ext_Conn, tab_id: string, allocator := context.temp_allocator) -> string {
	if c != nil && len(g_ext_pool.conns) > 1 && len(c.tag) > 0 {
		return fmt.aprintf("%s-%s:%s", EXT_SURFACE_PREFIX, c.tag, tab_id, allocator = allocator)
	}
	return fmt.aprintf("%s%s", EXT_SURFACE_PREFIX, tab_id, allocator = allocator)
}

@(private = "file")
ext_conn_for_surface :: proc(surface: string) -> (c: ^Ext_Conn, tab_id: string, err: string) {
	tag, tab := ext_parse_surface(surface)
	if !ext_connect() do return nil, tab, "the browser extension is not connected"
	if len(tag) == 0 do return &g_ext_pool.conns[0], tab, ""
	for &conn in g_ext_pool.conns {
		if conn.tag == tag do return &conn, tab, ""
	}
	return nil, tab, fmt.tprintf("browser profile %q for surface %s is no longer connected", tag, surface)
}

// The Ab_Tab that keeps last-snapshot state and profile info for diffs of an extension tab.
ext_ab_tab :: proc(surface_id: string, tab_id: string, c: ^Ext_Conn) -> ^Ab_Tab {
	info := ext_conn_profile_info(c, context.temp_allocator)
	if t := ab_tab_find(surface_id); t != nil {
		if len(info) > 0 && t.profile_info != info {
			delete(t.profile_info)
			t.profile_info = strings.clone(info)
		}
		return t
	}
	append(&g_ab.tabs, Ab_Tab{
		surface_id   = strings.clone(surface_id),
		target_id    = strings.clone(tab_id),
		profile_info = strings.clone(info),
		ext          = true,
	})
	return &g_ab.tabs[len(g_ab.tabs) - 1]
}

// ── Tool entry points (same text shapes as agent_browser.odin) ──────────────

EXT_LOGGED_OUT_NOTE :: "This page is in Diri's own browser, which is signed in to nothing. If the task needs the person's accounts, ask them to connect their browser in Diri (Settings, Computer use).\n"

ext_open :: proc(url: string, find: string, max_chars: int, allocator := context.allocator, profile := "") -> (text: string, surface_id: string, err: string, unreachable: bool) {
	c, serr := ext_select_conn(profile)
	if c == nil {
		// If a specific profile was requested and some browser IS connected, fail closed (do not fall back to logged-out headless).
		if len(strings.trim_space(profile)) > 0 && len(g_ext_pool.conns) > 0 {
			return "", "", strings.clone(serr, allocator), false
		}
		return "", "", strings.clone(serr, allocator), true
	}
	extra := fmt.tprintf(`"url":%s`, ab_json_quote(ab_normalize_url(url)))
	r := ext_call_conn(c, "open", extra)
	if r.code == "unreachable" do return "", "", strings.clone(r.error, allocator), true
	if !r.ok do return "", "", strings.clone(r.error, allocator), false
	tab := fmt.tprintf("%d", ext_obj_int(r.obj, "tab"))
	sid := ext_surface_id_for(c, tab, context.temp_allocator)
	t := ext_ab_tab(sid, tab, c)
	snap := ab_split_snapshot(ext_obj_str(r.obj, "text"))
	return ab_render_after(t, snap, find, max_chars, true, allocator), t.surface_id, "", false
}

// Runs `op` once; a refusal for a tab the person owns goes to the approval card, and on
// "allow" the tab is approved for this chat and `op` runs again.
@(private = "file")
ext_with_approval :: proc(c: ^Ext_Conn, op, tab, extra: string, timeout_ms := EXT_CALL_TIMEOUT_MS) -> Ext_Reply {
	args := len(extra) > 0 ? fmt.tprintf(`"tab":%s,%s`, tab, extra) : fmt.tprintf(`"tab":%s`, tab)
	r := ext_call_conn(c, op, args, timeout_ms)
	if r.code != "not_agent_tab" do return r
	title, url := ext_tab_info(c, tab)
	allow, why := cua_ask_tab(title, url)
	if !allow {
		trace_set_err("denied")
		return {code = "denied", error = len(why) > 0 ? why : fmt.tprintf("The person did not allow using the tab %q. Open a new tab with cua_open instead.", title)}
	}
	a := ext_call_conn(c, "approve", fmt.tprintf(`"tab":%s`, tab))
	if !a.ok do return a
	trace_retry()
	return ext_call_conn(c, op, args, timeout_ms)
}

ext_tab_info :: proc(c: ^Ext_Conn, tab: string) -> (title, url: string) {
	r := ext_call_conn(c, "tabs", "")
	if !r.ok do return "this tab", ""
	arr, _ := r.obj["tabs"].(json.Array)
	for v in arr {
		o := v.(json.Object) or_continue
		if fmt.tprintf("%d", ext_obj_int(o, "tab")) == tab do return ext_obj_str(o, "title"), ext_obj_str(o, "url")
	}
	return "this tab", ""
}

ext_observe :: proc(surface: string, mode: string, find: string, max_chars: int, allocator := context.allocator) -> (text: string, image_b64: string, err: string) {
	c, tab, cerr := ext_conn_for_surface(surface)
	if c == nil do return "", "", strings.clone(cerr, allocator)
	pinfo := ext_conn_profile_info(c, context.temp_allocator)
	if mode == "screenshot" || mode == "vision" {
		r := ext_with_approval(c, "screenshot", tab, "")
		if !r.ok do return "", "", strings.clone(r.error, allocator)
		hdr := ""
		if len(pinfo) > 0 {
			hdr = fmt.aprintf("[%s] screenshot %dx%d jpeg | profile: %s", surface, ext_obj_int(r.obj, "w"), ext_obj_int(r.obj, "h"), pinfo, allocator = allocator)
		} else {
			hdr = fmt.aprintf("[%s] screenshot %dx%d jpeg", surface, ext_obj_int(r.obj, "w"), ext_obj_int(r.obj, "h"), allocator = allocator)
		}
		return hdr, strings.clone(ext_obj_str(r.obj, "data"), allocator), ""
	}
	r := ext_with_approval(c, "snapshot", tab, "")
	if !r.ok do return "", "", strings.clone(r.error, allocator)
	t := ext_ab_tab(surface, tab, c)
	snap := ab_split_snapshot(ext_obj_str(r.obj, "text"))
	return ab_render_after(t, snap, find, max_chars, mode != "diff", allocator), "", ""
}

@(private = "file")
ext_is_paste_step :: proc(o: json.Object) -> (is_paste: bool, plain_only: bool) {
	op := strings.to_lower(ext_obj_str(o, "op"), context.temp_allocator)
	if op != "key" && op != "press" do return false, false
	key := strings.to_lower(ext_obj_str(o, "key"), context.temp_allocator)
	if key != "v" do return false, false
	mods := ext_obj_int(o, "mods")
	if ((mods & 8) != 0 || (mods & 2) != 0) && (mods & 4) == 0 {
		return true, (mods & 1) != 0
	}
	return false, false
}

// Attaches system clipboard contents to any Cmd+V / Ctrl+V step in `actions_json` so
// background extension tabs can dispatch a real ClipboardEvent('paste') + insert without stealing focus.
ext_enrich_paste_steps :: proc(actions_json: string, allocator := context.temp_allocator) -> string {
	if !strings.contains(actions_json, "key") && !strings.contains(actions_json, "press") {
		return actions_json
	}
	v, perr := json.parse(transmute([]u8)actions_json, allocator = context.temp_allocator)
	if perr != .None do return actions_json
	arr, ok := v.(json.Array)
	if !ok do return actions_json

	has_paste := false
	for item in arr {
		o := item.(json.Object) or_continue
		if p, _ := ext_is_paste_step(o); p {
			if _, exists := o["clipboard"]; !exists {
				has_paste = true
				break
			}
		}
	}
	if !has_paste do return actions_json

	clip_text, clip_html := cua_clipboard_read(context.temp_allocator)
	if len(clip_text) == 0 && len(clip_html) == 0 do return actions_json

	for item in arr {
		o, ok_o := item.(json.Object)
		if !ok_o do continue
		p, plain_only := ext_is_paste_step(o)
		if !p do continue
		if _, exists := o["clipboard"]; exists do continue
		if len(clip_text) > 0 do o["clipboard"] = json.String(clip_text)
		if !plain_only && len(clip_html) > 0 do o["clipboard_html"] = json.String(clip_html)
	}
	raw, merr := json.marshal(arr, allocator = allocator)
	if merr != nil do return actions_json
	return string(raw)
}

// `actions_json` is the tool call's actions array, passed through as written (with clipboard attached for Cmd+V).
ext_act :: proc(surface: string, actions_json: string, find: string, max_chars: int, allocator := context.allocator) -> (text: string, err: string) {
	c, tab, cerr := ext_conn_for_surface(surface)
	if c == nil do return "", strings.clone(cerr, allocator)
	t := ext_ab_tab(surface, tab, c)
	url_before := strings.clone(t.last_url, context.temp_allocator)
	enriched := ext_enrich_paste_steps(actions_json, context.temp_allocator)
	r := ext_with_approval(c, "act", tab, fmt.tprintf(`"steps":%s`, enriched), 120_000)
	if !r.ok do return "", strings.clone(r.error, allocator)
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
	c, tab, cerr := ext_conn_for_surface(surface)
	if c == nil do return false, cerr
	r := ext_call_conn(c, "close", fmt.tprintf(`"tab":%s`, tab))
	if !r.ok do return false, len(r.error) > 0 ? r.error : "could not close tab"
	for i := 0; i < len(g_ab.tabs); i += 1 {
		if g_ab.tabs[i].surface_id == surface {
			delete(g_ab.tabs[i].surface_id)
			delete(g_ab.tabs[i].target_id)
			delete(g_ab.tabs[i].last_snap)
			delete(g_ab.tabs[i].last_url)
			delete(g_ab.tabs[i].profile_info)
			ordered_remove(&g_ab.tabs, i)
			break
		}
	}
	return true, ""
}

// Tabs across ALL connected browser profiles, for cua_list_surfaces. Titles, URLs, and profile metadata.
// Bounded to 40 tabs total (prioritizing agent-owned & approved tabs first) to keep tokens tiny.
ext_list_surfaces_json :: proc(sb: ^strings.Builder, filter: string, first: bool) -> int {
	if !ext_connect() do return 0
	n := 0
	low := strings.to_lower(filter, context.temp_allocator)
	MAX_TABS :: 40
	for ci := 0; ci < len(g_ext_pool.conns) && n < MAX_TABS; ci += 1 {
		c := &g_ext_pool.conns[ci]
		if !c.open do continue
		r := ext_call_conn(c, "tabs", "")
		if !r.ok do continue
		arr, _ := r.obj["tabs"].(json.Array)
		p_low := strings.to_lower(c.profile, context.temp_allocator)
		pd_low := strings.to_lower(c.profile_dir, context.temp_allocator)
		b_low := strings.to_lower(c.browser, context.temp_allocator)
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
				if len(low) > 0 &&
				   !strings.contains(strings.to_lower(title, context.temp_allocator), low) &&
				   !strings.contains(strings.to_lower(url, context.temp_allocator), low) &&
				   !strings.contains("browser_tab", low) &&
				   !strings.contains(p_low, low) &&
				   !strings.contains(pd_low, low) &&
				   !strings.contains(b_low, low) {
					continue
				}
				if !first || n > 0 do strings.write_byte(sb, ',')
				tab_s := fmt.tprintf("%d", ext_obj_int(o, "tab"))
				strings.write_string(sb, `{"id":`)
				write_json_string(sb, ext_surface_id_for(c, tab_s))
				strings.write_string(sb, `,"kind":"browser_tab","title":`)
				write_json_string(sb, title)
				strings.write_string(sb, `,"app_or_url":`)
				write_json_string(sb, url)
				if len(c.browser) > 0 {
					strings.write_string(sb, `,"browser":`)
					write_json_string(sb, c.browser)
				}
				if len(c.profile) > 0 {
					strings.write_string(sb, `,"profile":`)
					write_json_string(sb, c.profile)
				}
				if len(c.profile_dir) > 0 {
					strings.write_string(sb, `,"profile_dir":`)
					write_json_string(sb, c.profile_dir)
				}
				access := mine ? "yours" : (approved ? "allowed" : "ask")
				strings.write_string(sb, `,"access":`)
				write_json_string(sb, access)
				strings.write_byte(sb, '}')
				n += 1
			}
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
