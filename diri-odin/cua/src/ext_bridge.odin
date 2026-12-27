package cua

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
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
	fd:          Ext_Fd,
	open:        bool,
	rx:          [dynamic]u8,
	rx_head:     int,
	browser:     string,
	version:     string,
	profile:     string, // e.g. "Research", "Work", "You"
	profile_dir: string, // e.g. "Profile 1", "Default"
	token:       string, // the extension's own name for the profile, when its folder isn't known
	tag:         string, // unique URL/ID-safe slug for this connection (e.g. "research", "default")
	host_stale:  bool,
	outdated:    bool,
}

Ext_Pool :: struct {
	conns:           [dynamic]Ext_Conn,
	scanned_dir_buf: [512]u8,
	scanned_dir_len: int,
	scanned_mtime:   i64,
	scanned_valid:   bool,
}

@(thread_local) g_ext_pool: Ext_Pool // one MCP worker per process; thread-local keeps tests apart

ext_lane :: proc() -> string {
	for k in ([2]string{"DIRI_SESSION_ID", "DIRIJOR_SESSION_ID"}) {
		if v := os.get_env(k, context.temp_allocator); len(v) > 0 do return v
	}
	return fmt.tprintf("pid-%d", os.get_pid())
}

ext_label :: proc() -> string {
	if v := os.get_env("DIRI_CUA_LABEL", context.temp_allocator); len(v) > 0 do return v
	if v := os.get_env("DIRI_CUA_AGENT", context.temp_allocator); len(v) > 0 do return v
	return "Agent"
}

@(private = "file")
ext_conn_close :: proc(c: ^Ext_Conn) {
	if c.open do ext_fd_close(c.fd)
	delete(c.sock_path)
	delete(c.rx)
	delete(c.browser)
	delete(c.version)
	delete(c.profile)
	delete(c.profile_dir)
	delete(c.token)
	delete(c.tag)
	c^ = {}
}

ext_disconnect :: proc() {
	for &c in g_ext_pool.conns do ext_conn_close(&c)
	delete(g_ext_pool.conns)
	g_ext_pool = {}
	for k in g_ext_profiles_opened do delete(k)
	delete(g_ext_profiles_opened)
	g_ext_profiles_opened = nil
}

// O(1) cursor-based frame taker: avoids O(N) memmove on every frame by advancing `head^`
// and only compacting when the consumed prefix is large or the buffer drains completely.
ext_frame_take_head :: proc(buf: ^[dynamic]u8, head: ^int, allocator := context.temp_allocator) -> (payload: string, ok: bool, bad: bool) {
	h := head^
	avail := len(buf) - h
	if avail < 4 do return "", false, false
	n := int(buf[h]) | int(buf[h + 1]) << 8 | int(buf[h + 2]) << 16 | int(buf[h + 3]) << 24
	if n < 0 || n > EXT_MAX_FRAME do return "", false, true
	if avail < 4 + n do return "", false, false
	payload = strings.clone(string(buf[h + 4:h + 4 + n]), allocator)
	head^ = h + 4 + n
	if head^ == len(buf) {
		clear(buf)
		head^ = 0
	} else if head^ >= 65536 && head^ * 2 >= len(buf) {
		rem := len(buf) - head^
		copy(buf[:rem], buf[head^:])
		resize(buf, rem)
		head^ = 0
	}
	return payload, true, false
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
	tmp: [65536]u8
	for {
		if payload, ok, bad := ext_frame_take_head(&c.rx, &c.rx_head); ok {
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
		n, closed := ext_fd_read_timeout(c.fd, tmp[:], left)
		if closed {
			c.open = false
			return nil, false
		}
		if n <= 0 do continue
		append(&c.rx, ..tmp[:n])
	}
}

@(private = "file")
ext_prune_closed :: proc() {
	i := 0
	pruned := false
	for i < len(g_ext_pool.conns) {
		if !g_ext_pool.conns[i].open {
			ext_conn_close(&g_ext_pool.conns[i])
			ordered_remove(&g_ext_pool.conns, i)
			pruned = true
			continue
		}
		i += 1
	}
	if pruned do g_ext_pool.scanned_valid = false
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
	return ext_profile_info_text(c.profile, c.profile_dir, c.browser, allocator)
}

ext_profile_info_text :: proc(profile, profile_dir, browser: string, allocator := context.temp_allocator) -> string {
	has_p := len(profile) > 0
	has_d := len(profile_dir) > 0
	has_b := len(browser) > 0
	if has_p && has_d && !strings.equal_fold(profile, profile_dir) {
		if has_b do return fmt.aprintf("%s (%s, %s)", profile, profile_dir, browser, allocator = allocator)
		return fmt.aprintf("%s (%s)", profile, profile_dir, allocator = allocator)
	}
	if has_p {
		if has_b do return fmt.aprintf("%s (%s)", profile, browser, allocator = allocator)
		return strings.clone(profile, allocator)
	}
	if has_d {
		if has_b do return fmt.aprintf("%s (%s)", profile_dir, browser, allocator = allocator)
		return strings.clone(profile_dir, allocator)
	}
	return strings.clone(browser, allocator)
}

// Discovers and connects to every live native host socket in ext_bridge_dir().
// Caches the directory scan behind ext_bridge_dir()'s mtime_ns so hot calls only run one stat().
// If any connected host reports `host_stale: true` (Diri was upgraded while the browser stayed open),
// asks it once to reload cleanly so Chrome respawns the new binary without manual extension reloads.
ext_connect :: proc() -> bool {
	ext_prune_closed()
	dir := ext_bridge_dir(context.temp_allocator)
	fi, st_err := os.stat(dir, context.temp_allocator)
	if st_err != nil {
		g_ext_pool.scanned_valid = false
		return len(g_ext_pool.conns) > 0
	}
	dir_mtime := time.time_to_unix_nano(fi.modification_time)
	now_ns := time.time_to_unix_nano(time.now())
	subsec := (dir_mtime % 1_000_000_000) != 0
	mtime_reliable := dir_mtime > 0
	when ODIN_OS == .Darwin {
		mtime_reliable = mtime_reliable && (subsec || (now_ns - dir_mtime) > 1_100_000_000)
	} else {
		mtime_reliable = mtime_reliable && ((subsec && (now_ns - dir_mtime) > 50_000_000) || (now_ns - dir_mtime) > 1_100_000_000)
	}
	scanned_dir := string(g_ext_pool.scanned_dir_buf[:g_ext_pool.scanned_dir_len])
	if g_ext_pool.scanned_valid && mtime_reliable && scanned_dir == dir && g_ext_pool.scanned_mtime == dir_mtime {
		return len(g_ext_pool.conns) > 0
	}

	reloaded := false
	ext_reloaded := false // an extension restarts slower than a host
	unconnected := 0
	for pass in 0 ..< 3 { // a new host, then a new extension, then both
		unconnected = 0
		for p in ext_socket_candidates(dir) {
			already := false
			for &ex in g_ext_pool.conns {
				if ex.open && ex.sock_path == p {
					already = true
					break
				}
			}
			if already do continue

			fd, refused := ext_dial(p)
			if !ext_fd_valid(fd) {
				if refused do _ = os.remove(p)
				else do unconnected += 1
				continue
			}
			c := Ext_Conn{sock_path = strings.clone(p), fd = fd, open = true}
			reply, ok := ext_conn_roundtrip(&c, `{"op":"status"}`, 2000)
			if ok {
				if o, is_o := reply.(json.Object); is_o {
					if conn, cok := o["connected"].(json.Boolean); cok && conn {
						stale, _ := o["host_stale"].(json.Boolean)
						if stale && pass == 0 {
							_, _ = ext_conn_roundtrip(&c, `{"op":"reload_host"}`, 500)
							ext_conn_close(&c)
							reloaded = true
							continue
						}
						c.browser = strings.clone(ext_obj_str(o, "browser"))
						c.version = strings.clone(ext_obj_str(o, "version"))
						c.profile = strings.clone(ext_obj_str(o, "profile"))
						c.profile_dir = strings.clone(ext_obj_str(o, "profile_dir"))
						c.token = strings.clone(ext_obj_str(o, "profile_token"))
						c.host_stale = stale
						c.outdated = len(c.version) > 0 && c.version != EXT_EXPECTED_VERSION
						if pass < 2 && c.outdated && ext_reload_due(&c) {
							_, _ = ext_conn_roundtrip(&c, `{"op":"reload_extension"}`, 500)
							ext_conn_close(&c)
							reloaded = true
							ext_reloaded = true
							continue
						}
						c.tag = ext_unique_tag(c.browser, c.profile, c.profile_dir, c.sock_path)
						append(&g_ext_pool.conns, c)
						continue
					}
				}
			}
			unconnected += 1
			ext_conn_close(&c)
		}
		if !reloaded do break
		time.sleep((ext_reloaded ? 1500 : 400) * time.Millisecond)
		reloaded = false
	}
	if unconnected == 0 && len(dir) <= len(g_ext_pool.scanned_dir_buf) {
		if post_fi, post_err := os.stat(dir, context.temp_allocator); post_err == nil {
			copy(g_ext_pool.scanned_dir_buf[:len(dir)], dir)
			g_ext_pool.scanned_dir_len = len(dir)
			g_ext_pool.scanned_mtime = time.time_to_unix_nano(post_fi.modification_time)
			g_ext_pool.scanned_valid = true
		} else {
			g_ext_pool.scanned_valid = false
		}
	} else {
		g_ext_pool.scanned_valid = false
	}
	return len(g_ext_pool.conns) > 0
}

EXT_RELOAD_MIN_VERSION :: "1.4.0" // the first extension that answers reload_extension

// Whether `a` is an older dotted version than `b`.
ext_version_older :: proc(a, b: string) -> bool {
	as := strings.split(a, ".", context.temp_allocator)
	bs := strings.split(b, ".", context.temp_allocator)
	for i in 0 ..< max(len(as), len(bs)) {
		x, y: int
		if i < len(as) do x, _ = strconv.parse_int(as[i])
		if i < len(bs) do y, _ = strconv.parse_int(bs[i])
		if x != y do return x < y
	}
	return false
}

// An extension older than this host is asked to reload once per profile and version, and only
// when Diri's extension folder already holds the version this host expects (refreshed first).
// The marker files in the bridge folder keep parallel agents from reloading it again.
ext_reload_due :: proc(c: ^Ext_Conn, expected := EXT_EXPECTED_VERSION) -> bool {
	if !ext_version_older(c.version, expected) || ext_version_older(c.version, EXT_RELOAD_MIN_VERSION) do return false
	installed := ext_installed_extension_dir()
	_ = ext_refresh_installed(ext_bundled_extension_dir(), installed)
	if ext_manifest_version(installed) != expected do return false
	id := len(c.profile_dir) > 0 ? c.profile_dir : len(c.token) > 0 && len(c.token) <= 80 ? c.token : "unknown"
	marker := fmt.tprintf("%s/reloaded-%s-%s-%s-%s", ext_bridge_dir(), ext_tag(c.browser), ext_tag(id), ext_tag(c.version), ext_tag(expected))
	if os.exists(marker) do return false
	return os.write_entire_file(marker, transmute([]u8)string("1\n")) == nil
}

ext_connected_browser :: proc() -> string {
	if len(g_ext_pool.conns) == 0 do return ""
	return g_ext_pool.conns[0].browser
}

ext_connected_profile :: proc() -> (profile, profile_dir: string) {
	if len(g_ext_pool.conns) == 0 do return "", ""
	return g_ext_pool.conns[0].profile, g_ext_pool.conns[0].profile_dir
}

// How well `q` names a profile: 3 for its name, folder or tag, 2 for "<browser> <profile>"
// or the full info text, 1 for part of one of those, 0 for no match.
ext_profile_score :: proc(q, browser, profile, profile_dir, tag: string) -> int {
	q := strings.trim_space(q)
	if len(q) == 0 do return 0
	if strings.equal_fold(profile, q) || strings.equal_fold(profile_dir, q) || strings.equal_fold(tag, q) do return 3
	info := ext_profile_info_text(profile, profile_dir, browser, context.temp_allocator)
	if strings.equal_fold(info, q) do return 2
	if len(browser) > 0 && len(profile) > 0 {
		for sep in ([2]string{" ", ": "}) {
			if strings.equal_fold(fmt.tprintf("%s%s%s", browser, sep, profile), q) do return 2
		}
	}
	ql := strings.to_lower(q, context.temp_allocator)
	for s in ([3]string{profile, profile_dir, info}) {
		if len(s) > 0 && strings.contains(strings.to_lower(s, context.temp_allocator), ql) do return 1
	}
	return 0
}

@(private = "file")
ext_best_conn :: proc(q: string) -> (best: ^Ext_Conn, best_s: int) {
	for &c in g_ext_pool.conns {
		if s := ext_profile_score(q, c.browser, c.profile, c.profile_dir, c.tag); s > best_s {
			best, best_s = &c, s
		}
	}
	return
}

// Every profile of the browsers that have the extension connected (from their Local State).
ext_known_profiles :: proc() -> []Ext_Profile_Info {
	out := make([dynamic]Ext_Profile_Info, 0, 8, context.temp_allocator)
	seen := make([dynamic]string, 0, 4, context.temp_allocator)
	outer: for &c in g_ext_pool.conns {
		for s in seen do if strings.equal_fold(s, c.browser) do continue outer
		append(&seen, c.browser)
		if dir := ext_browser_user_data_dir(c.browser, context.temp_allocator); len(dir) > 0 {
			append(&out, ..ext_local_state_profiles(dir, c.browser))
		}
	}
	return out[:]
}

// Lists profiles for error messages.
ext_profiles_list_text :: proc(allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	known := ext_known_profiles()
	for p, i in known {
		if i > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, ext_profile_info_text(p.name, p.dir, p.browser, context.temp_allocator))
	}
	if len(known) > 0 do return strings.to_string(sb)
	if len(g_ext_pool.conns) == 0 do return "none"
	for &c, i in g_ext_pool.conns {
		if i > 0 do strings.write_string(&sb, ", ")
		info := ext_conn_profile_info(&c, context.temp_allocator)
		strings.write_string(&sb, len(info) > 0 ? info : c.tag)
	}
	return strings.to_string(sb)
}

EXT_PROFILE_WAIT_MS :: 10_000 // how long to wait for a profile's extension after opening its window
@(thread_local) g_ext_profile_wait_ms: int // tests shorten the wait
@(thread_local) g_ext_profiles_opened: [dynamic]string // "browser/dir" already opened by this process

// Selects the connection for `profile_query` (name, folder, tag, or "browser profile"). Empty
// returns the newest connection. A profile that exists but has no extension connected gets its
// window opened once; it never falls back to a different profile. `note` says what was opened.
ext_select_conn :: proc(profile_query: string) -> (conn: ^Ext_Conn, note: string, err: string) {
	if !ext_connect() do return nil, "", "the browser extension is not connected"
	q := strings.trim_space(profile_query)
	if len(q) == 0 do return &g_ext_pool.conns[0], "", ""
	c_best, c_s := ext_best_conn(q)
	if c_s == 3 do return c_best, "", ""

	// A closer match on a profile that is not connected wins over part of a connected one's name.
	known := ext_known_profiles()
	best, best_s := -1, 0
	for p, i in known {
		if s := ext_profile_score(q, p.browser, p.name, p.dir, ""); s > best_s do best, best_s = i, s
	}
	if c_best != nil && c_s >= best_s do return c_best, "", ""
	if best < 0 {
		return nil, "", fmt.tprintf("no browser profile matches %q. Profiles: %s. Retry with one of these as profile; keep profile set.", q, ext_profiles_list_text())
	}
	p := known[best]
	label := fmt.tprintf("%s profile %q", p.browser, p.name)
	for &c in g_ext_pool.conns {
		if strings.equal_fold(c.browser, p.browser) && c.profile_dir == p.dir do return &c, "", ""
	}
	for &c in g_ext_pool.conns {
		if strings.equal_fold(c.browser, p.browser) && len(c.profile_dir) == 0 {
			return nil, "", fmt.tprintf("%s may already be open, but its Diri extension is too old to say which profile it is in. Ask the person to reload the Diri extension on %s or restart %s, then retry with the same profile.", label, ext_browser_ext_url(p.browser), p.browser)
		}
	}
	no_ext := fmt.tprintf("%s has no Diri extension connected. Ask the person to open that profile and turn on the Diri extension on %s, then retry with the same profile.", label, ext_browser_ext_url(p.browser))
	key := fmt.tprintf("%s/%s", p.browser, p.dir)
	for k in g_ext_profiles_opened do if k == key do return nil, "", no_ext
	append(&g_ext_profiles_opened, strings.clone(key))

	before := focus_frontmost()
	if !ext_launch_profile(p.browser, p.dir) do return nil, "", no_ext
	guarded := false
	wait_ms := g_ext_profile_wait_ms > 0 ? g_ext_profile_wait_ms : EXT_PROFILE_WAIT_MS
	start := time.tick_now()
	for int(time.duration_milliseconds(time.tick_since(start))) < wait_ms {
		if !guarded && before > 0 && g_ext_test_launch == nil {
			// The browser may come to the front to show the new window: put the person's app back.
			if now := focus_frontmost(); now > 0 && now != before &&
			   strings.contains(strings.to_lower(focus_native_app_name(now), context.temp_allocator), strings.to_lower(p.browser, context.temp_allocator)) {
				guarded = true
				note = focus_guard_after(before, now, "the profile launch").note
			}
		}
		_ = ext_connect()
		for &c in g_ext_pool.conns {
			if strings.equal_fold(c.browser, p.browser) && c.profile_dir == p.dir {
				opened := fmt.tprintf("Opened a %s window for profile %q.", p.browser, p.name)
				return &c, len(note) > 0 ? fmt.tprintf("%s %s", opened, note) : opened, ""
			}
		}
		time.sleep(250 * time.Millisecond)
	}
	return nil, "", fmt.tprintf("Opened a %s window for profile %q, but its Diri extension did not connect. Ask the person to turn on the Diri extension on %s in that profile, then retry with the same profile.", p.browser, p.name, ext_browser_ext_url(p.browser))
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
		named: [len(TRACE_EXT_PHASES)]f64
		for p, i in TRACE_EXT_PHASES do named[i] = ext_obj_f64(tm, TRACE_PHASE_NAMES[p])
		trace_ext_split(ext_obj_f64(tm, "ext"), named)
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
	c, note, serr := ext_select_conn(profile)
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
	text = ab_render_after(t, snap, find, max_chars, true, allocator)
	if len(note) > 0 {
		with_note := strings.concatenate({note, "\n", text}, allocator)
		delete(text, allocator)
		text = with_note
	}
	return text, t.surface_id, "", false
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

// `passive` is the live view and the recorder: a picture nobody asked for never changes the page.
ext_observe :: proc(surface: string, mode: string, find: string, max_chars: int, allocator := context.allocator, annotate := false, offset := 0, passive := false) -> (text: string, image_b64: string, err: string) {
	c, tab, cerr := ext_conn_for_surface(surface)
	if c == nil do return "", "", strings.clone(cerr, allocator)
	pinfo := ext_conn_profile_info(c, context.temp_allocator)
	if mode == "console" {
		r := ext_with_approval(c, "console", tab, "")
		if !r.ok do return "", "", strings.clone(r.error, allocator)
		logs_raw := "[]"
		if lv, has_l := r.obj["logs"]; has_l {
			if raw, merr := json.marshal(lv, allocator = context.temp_allocator); merr == nil do logs_raw = string(raw)
		}
		return ab_format_console_logs(surface, logs_raw, pinfo, allocator), "", ""
	}
	if mode == "screenshot" || mode == "vision" {
		extra := annotate ? `"annotate":true` : ""
		if passive do extra = len(extra) > 0 ? `"annotate":true,"passive":true` : `"passive":true`
		r := ext_with_approval(c, "screenshot", tab, extra)
		if !r.ok do return "", "", strings.clone(r.error, allocator)
		t := ext_ab_tab(surface, tab, c)
		t.shot = {ext_obj_int(r.obj, "w"), ext_obj_int(r.obj, "h"), ext_obj_int(r.obj, "css_w"), ext_obj_int(r.obj, "css_h")}
		hdr := shot_header(surface, t.shot, annotate, pinfo, allocator)
		return hdr, strings.clone(ext_obj_str(r.obj, "data"), allocator), ""
	}
	r := ext_with_approval(c, "snapshot", tab, "")
	if !r.ok do return "", "", strings.clone(r.error, allocator)
	t := ext_ab_tab(surface, tab, c)
	snap := ab_split_snapshot(ext_obj_str(r.obj, "text"))
	return ab_render_after(t, snap, find, max_chars, mode != "diff", allocator, offset), "", ""
}

Ext_Screencast_Frame :: struct {
	ts_ms: i64,
	data:  string, // base64 JPEG
}

ext_screencast_start :: proc(surface: string, width, height, fps: i32) -> bool {
	c, tab, _ := ext_conn_for_surface(surface)
	if c == nil do return false
	extra := fmt.tprintf(`"width":%d,"height":%d,"fps":%d`, width, height, fps)
	r := ext_with_approval(c, "screencast_start", tab, extra)
	return r.ok
}

// `on` is false when the browser is no longer sending frames and the screencast has to be started
// again. Never asks the person: a recorder polling in the background must not raise a card.
ext_screencast_drain :: proc(surface: string, stop := false, allocator := context.temp_allocator) -> (frames: []Ext_Screencast_Frame, on: bool) {
	c, tab, _ := ext_conn_for_surface(surface)
	if c == nil do return nil, false
	on = !stop
	op := stop ? "screencast_stop" : "screencast_drain"
	out := make([dynamic]Ext_Screencast_Frame, 0, 16, allocator)
	for batch in 0 ..< 20 {
		r := ext_call_conn(c, op, fmt.tprintf(`"tab":%s,"max_frames":12`, tab))
		if !r.ok {
			on = false
			break
		}
		if b, has_on := r.obj["on"].(json.Boolean); has_on && !b do on = false
		if fv, has_f := r.obj["frames"]; has_f {
			if arr, is_arr := fv.(json.Array); is_arr {
				for item in arr {
					fo, is_obj := item.(json.Object)
					if !is_obj do continue
					data := ext_obj_str(fo, "data")
					if len(data) == 0 do continue
					ts := i64(0)
					if tv, ok_t := fo["ts"]; ok_t {
						#partial switch v in tv {
						case json.Integer: ts = i64(v)
						case json.Float:   ts = i64(v)
						}
					}
					append(&out, Ext_Screencast_Frame{
						ts_ms = ts,
						data  = strings.clone(data, allocator),
					})
				}
			}
		}
		more := false
		if mv, has_m := r.obj["more"]; has_m {
			if mb, is_b := mv.(json.Boolean); is_b do more = mb
		}
		if !more do break
	}
	return out[:], on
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

@(private = "file")
ext_enrich_paste_array :: proc(arr: json.Array) -> bool {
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
	if !has_paste do return false

	clip_text, clip_html := cua_clipboard_read(context.temp_allocator)
	if len(clip_text) == 0 && len(clip_html) == 0 do return false

	modified := false
	for item in arr {
		o, ok_o := item.(json.Object)
		if !ok_o do continue
		p, plain_only := ext_is_paste_step(o)
		if !p do continue
		if _, exists := o["clipboard"]; exists do continue
		if len(clip_text) > 0 do o["clipboard"] = json.String(clip_text)
		if !plain_only && len(clip_html) > 0 do o["clipboard_html"] = json.String(clip_html)
		modified = true
	}
	return modified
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
	if !ext_enrich_paste_array(arr) do return actions_json
	raw, merr := json.marshal(arr, allocator = allocator)
	if merr != nil do return actions_json
	return string(raw)
}

ext_mime_for_path :: proc(path: string) -> string {
	low := strings.to_lower(path, context.temp_allocator)
	if strings.has_suffix(low, ".png") do return "image/png"
	if strings.has_suffix(low, ".jpg") || strings.has_suffix(low, ".jpeg") do return "image/jpeg"
	if strings.has_suffix(low, ".gif") do return "image/gif"
	if strings.has_suffix(low, ".webp") do return "image/webp"
	if strings.has_suffix(low, ".svg") do return "image/svg+xml"
	if strings.has_suffix(low, ".pdf") do return "application/pdf"
	if strings.has_suffix(low, ".txt") || strings.has_suffix(low, ".md") do return "text/plain"
	if strings.has_suffix(low, ".csv") do return "text/csv"
	if strings.has_suffix(low, ".json") do return "application/json"
	if strings.has_suffix(low, ".zip") do return "application/zip"
	if strings.has_suffix(low, ".mp4") do return "video/mp4"
	return "application/octet-stream"
}

ext_basename :: proc(path: string) -> string {
	if i := strings.last_index_byte(path, '/'); i >= 0 && i + 1 < len(path) do return path[i + 1:]
	return path
}

@(private = "file")
ext_enrich_upload_array :: proc(arr: json.Array) -> bool {
	modified := false
	for item in arr {
		o, ok_o := item.(json.Object)
		if !ok_o do continue
		if strings.to_lower(ext_obj_str(o, "op"), context.temp_allocator) != "upload" do continue
		if _, exists := o["file_data"]; exists do continue

		paths := make([dynamic]string, 0, 4, context.temp_allocator)
		if pv, has_ps := o["paths"].(json.Array); has_ps {
			for p in pv {
				if ps, ok_s := p.(json.String); ok_s && len(ps) > 0 do append(&paths, ps)
			}
		} else if ps := ext_obj_str(o, "path"); len(ps) > 0 {
			append(&paths, ps)
		}
		if len(paths) == 0 do continue

		fdata := make([dynamic]json.Value, 0, len(paths), context.temp_allocator)
		total_bytes := 0
		for p in paths {
			raw, rerr := os.read_entire_file_from_path(p, context.temp_allocator)
			if rerr != nil || len(raw) == 0 do continue
			if total_bytes + len(raw) > 6 * 1024 * 1024 do break
			total_bytes += len(raw)
			b64 := base64.encode(raw, allocator = context.temp_allocator)
			fo := make(json.Object, 4, context.temp_allocator)
			fo["name"] = json.String(ext_basename(p))
			fo["mime"] = json.String(ext_mime_for_path(p))
			fo["b64"] = json.String(b64)
			append(&fdata, fo)
		}
		if len(fdata) > 0 {
			o["file_data"] = json.Array(fdata)
			modified = true
		}
	}
	return modified
}

// Attaches base64 file_data to `upload` steps (files <= 6 MiB) so background tabs on
// Gmail/Slack/Linear can paste inline images or drop attachments without a hidden <input type="file">
// and without ever triggering a native OS NSOpenPanel dialog.
ext_enrich_upload_steps :: proc(actions_json: string, allocator := context.temp_allocator) -> string {
	if !strings.contains(actions_json, `"upload"`) do return actions_json
	v, perr := json.parse(transmute([]u8)actions_json, allocator = context.temp_allocator)
	if perr != .None do return actions_json
	arr, ok := v.(json.Array)
	if !ok do return actions_json
	if !ext_enrich_upload_array(arr) do return actions_json
	raw, merr := json.marshal(arr, allocator = allocator)
	if merr != nil do return actions_json
	return string(raw)
}

// Parses `actions_json` once for ext_act: counts steps, detects download-capable ops and spatial
// queries, and applies paste/upload enrichments without redundant json.parse / json.marshal passes.
@(private = "file")
ext_prepare_actions :: proc(actions_json: string, fast_batch: bool, allocator := context.temp_allocator) -> (enriched: string, step_count: int, watch_dl: bool, has_spatial: bool) {
	v, perr := json.parse(transmute([]u8)actions_json, allocator = context.temp_allocator)
	if perr != .None {
		wd := !fast_batch && (strings.contains(actions_json, `"click"`) || strings.contains(actions_json, `"key"`) || strings.contains(actions_json, `"goto"`))
		return actions_json, 0, wd, false
	}
	arr, ok := v.(json.Array)
	if !ok {
		return actions_json, 0, false, false
	}
	step_count = len(arr)
	may_paste := false
	may_upload := false
	for item in arr {
		o := item.(json.Object) or_continue
		op := ext_obj_str(o, "op")
		if !fast_batch && (op == "click" || op == "key" || op == "goto") {
			watch_dl = true
		}
		if !may_paste && (strings.equal_fold(op, "key") || strings.equal_fold(op, "press")) {
			may_paste = true
		}
		if !may_upload && strings.equal_fold(op, "upload") {
			may_upload = true
		}
		if !has_spatial && ext_step_has_spatial(o) {
			has_spatial = true
		}
	}
	modified := false
	if may_paste && ext_enrich_paste_array(arr) do modified = true
	if may_upload && ext_enrich_upload_array(arr) do modified = true
	if !modified do return actions_json, step_count, watch_dl, has_spatial
	raw, merr := json.marshal(arr, allocator = allocator)
	if merr != nil do return actions_json, step_count, watch_dl, has_spatial
	return string(raw), step_count, watch_dl, has_spatial
}

// ── Native Downloads Watcher (zero extra browser permissions) ────────────────

Cua_Download_Entry :: struct {
	name:  string,
	path:  string,
	size:  i64,
	mtime: i64,
}

cua_downloads_dir :: proc(allocator := context.temp_allocator) -> string {
	if p := os.get_env("DIRI_CUA_DOWNLOADS_DIR", context.temp_allocator); len(p) > 0 {
		return strings.clone(p, allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do return ""
	return fmt.aprintf("%s/Downloads", home, allocator = allocator)
}

@(private = "file")
cua_is_partial_download :: proc(name: string) -> bool {
	return strings.has_suffix(name, ".crdownload") || strings.has_suffix(name, ".download") || strings.has_suffix(name, ".part")
}

@(private = "file")
CUA_DL_SENTINEL_MTIME :: "__diri_dir_mtime__"
@(private = "file")
CUA_DL_SENTINEL_TS :: "__diri_ts_ns__"

cua_downloads_snapshot :: proc(allocator := context.temp_allocator) -> map[string]i64 {
	dir := cua_downloads_dir(context.temp_allocator)
	if len(dir) == 0 do return make(map[string]i64, 4, allocator)
	fi, st_err := os.stat(dir, context.temp_allocator)
	if st_err != nil do return make(map[string]i64, 4, allocator)
	dir_mtime := time.time_to_unix_nano(fi.modification_time)
	now_ns := time.time_to_unix_nano(time.now())
	// O(1) directory-mtime fast-path: a single stat() instead of scanning thousands of files.
	// Falls back to a full map only if the directory was modified within a coarse filesystem tick.
	subsec := (dir_mtime % 1_000_000_000) != 0
	fast_ok := dir_mtime > 0
	when ODIN_OS == .Darwin {
		fast_ok = fast_ok && (subsec || (now_ns - dir_mtime) > 1_100_000_000)
	} else {
		fast_ok = fast_ok && ((subsec && (now_ns - dir_mtime) > 50_000_000) || (now_ns - dir_mtime) > 1_100_000_000)
	}
	if fast_ok {
		m := make(map[string]i64, 4, allocator)
		m[CUA_DL_SENTINEL_MTIME] = dir_mtime
		m[CUA_DL_SENTINEL_TS] = now_ns
		return m
	}
	m := make(map[string]i64, 32, allocator)
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return m
	for e in entries {
		if e.type == .Directory || strings.has_prefix(e.name, ".") do continue
		m[strings.clone(e.name, allocator)] = time.time_to_unix_nano(e.modification_time)
	}
	return m
}

cua_downloads_diff :: proc(before: map[string]i64, allocator := context.temp_allocator) -> []Cua_Download_Entry {
	dir := cua_downloads_dir(context.temp_allocator)
	if len(dir) == 0 do return nil

	prev_dir_mtime, has_sentinel := before[CUA_DL_SENTINEL_MTIME]
	threshold := i64(0)
	if has_sentinel {
		fi, st_err := os.stat(dir, context.temp_allocator)
		if st_err != nil do return nil
		cur_mtime := time.time_to_unix_nano(fi.modification_time)
		if cur_mtime == prev_dir_mtime do return nil
		threshold = before[CUA_DL_SENTINEL_TS]
		if cur_mtime > prev_dir_mtime && cur_mtime < threshold {
			threshold = cur_mtime
		}
	}

	// If a browser just started writing a .crdownload/.download file, wait briefly for rename to finish.
	// Reuse the last directory read so we never scan twice when no partial download is in flight.
	entries: []os.File_Info
	for attempt in 0 ..< 8 {
		err: os.Error
		entries, err = os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil do return nil
		has_partial := false
		for fi in entries {
			if fi.type == .Directory || strings.has_prefix(fi.name, ".") do continue
			if cua_is_partial_download(fi.name) {
				mt := time.time_to_unix_nano(fi.modification_time)
				is_new := false
				if has_sentinel {
					is_new = mt >= threshold
				} else {
					prev_mt, existed := before[fi.name]
					is_new = !existed || mt > prev_mt
				}
				if is_new {
					has_partial = true
					break
				}
			}
		}
		if !has_partial || attempt == 7 do break
		time.sleep(150 * time.Millisecond)
	}

	out := make([dynamic]Cua_Download_Entry, 0, 4, allocator)
	for fi in entries {
		if fi.type == .Directory || strings.has_prefix(fi.name, ".") || cua_is_partial_download(fi.name) do continue
		mt := time.time_to_unix_nano(fi.modification_time)
		is_new := false
		if has_sentinel {
			is_new = mt >= threshold
		} else {
			prev_mt, existed := before[fi.name]
			is_new = !existed || mt > prev_mt
		}
		if is_new {
			append(&out, Cua_Download_Entry{
				name  = strings.clone(fi.name, allocator),
				path  = strings.clone(fi.fullpath, allocator),
				size  = fi.size,
				mtime = mt,
			})
		}
	}
	return out[:]
}

cua_format_size :: proc(bytes: i64, allocator := context.temp_allocator) -> string {
	if bytes >= 1024 * 1024 do return fmt.aprintf("%.1f MB", f64(bytes) / (1024.0 * 1024.0), allocator = allocator)
	if bytes >= 1024 do return fmt.aprintf("%.1f KB", f64(bytes) / 1024.0, allocator = allocator)
	return fmt.aprintf("%d B", bytes, allocator = allocator)
}

ext_observe_ref :: proc(surface: string, ref: string, max_chars: int, allocator := context.allocator) -> (text: string, err: string) {
	c, tab, cerr := ext_conn_for_surface(surface)
	if c == nil do return "", strings.clone(cerr, allocator)
	lim := max_chars > 0 ? max_chars : 16000
	extra := fmt.tprintf(`"ref":%s,"max_chars":%d`, ab_json_quote(ref), lim)
	r := ext_with_approval(c, "read_ref", tab, extra)
	if !r.ok do return "", strings.clone(r.error, allocator)
	pinfo := ext_conn_profile_info(c, context.temp_allocator)
	role := ext_obj_str(r.obj, "role")
	lbl := ext_obj_str(r.obj, "label")
	val := ext_obj_str(r.obj, "value")
	total_len := ext_obj_int(r.obj, "total_length")
	s0 := ext_obj_int(r.obj, "selection_start")
	s1 := ext_obj_int(r.obj, "selection_end")
	sel_txt := ext_obj_str(r.obj, "selected_text")
	fmts := ext_obj_str(r.obj, "formats")
	marks := ext_obj_str(r.obj, "marks")
	states := ext_obj_str(r.obj, "states")
	bbox := ext_obj_str(r.obj, "bbox")
	trunc, _ := r.obj["truncated"].(json.Boolean)
	ce, _ := r.obj["contenteditable"].(json.Boolean)
	foc, _ := r.obj["focused"].(json.Boolean)
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "[%s] @%s %s", surface, strings.trim_prefix(ref, "@"), role)
	if len(lbl) > 0 do fmt.sbprintf(&sb, " %q", lbl)
	if len(states) > 0 do fmt.sbprintf(&sb, " %s", states)
	fmt.sbprintf(&sb, " | len=%d", total_len)
	if s0 >= 0 do fmt.sbprintf(&sb, " | caret=%d..%d", s0, s1)
	if len(sel_txt) > 0 do fmt.sbprintf(&sb, " | sel=%q", sel_txt)
	if len(fmts) > 0 do fmt.sbprintf(&sb, " | fmt=%s", fmts)
	if len(marks) > 0 do fmt.sbprintf(&sb, " | marks=%s", marks)
	if len(bbox) > 0 do fmt.sbprintf(&sb, " | bbox=%s", bbox)
	if ce do strings.write_string(&sb, " | contenteditable")
	if foc do strings.write_string(&sb, " | focused")
	if trunc do strings.write_string(&sb, " | truncated")
	if len(pinfo) > 0 do fmt.sbprintf(&sb, " | profile: %s", pinfo)
	strings.write_byte(&sb, '\n')
	strings.write_string(&sb, val)
	return strings.to_string(sb), ""
}

// ── Unified Cross-Modal Scene Graph over Browser Extension (`tab:b...`) ──────

// Requests normalized [0..1] DOM nodes from the extension content script and builds
// the exact same `Scene_Graph` used by headless CDP, macOS AX, and Device Hub.
ext_capture_scene_graph :: proc(c: ^Ext_Conn, surface, tab: string, allocator := context.temp_allocator) -> (Scene_Graph, bool) {
	r := ext_with_approval(c, "scene_nodes", tab, "")
	if !r.ok do return {}, false
	nv, has_n := r.obj["nodes"]
	if !has_n do return {}, false
	raw, merr := json.marshal(nv, allocator = context.temp_allocator)
	if merr != nil || len(raw) == 0 do return {}, false
	return scene_graph_from_dom_nodes_json(surface, string(raw), allocator)
}

ext_find_spatial :: proc(surface: string, q: Scene_Query, allocator := context.allocator) -> (text: string, err: string) {
	c, tab, cerr := ext_conn_for_surface(surface)
	if c == nil do return "", strings.clone(cerr, allocator)
	g, ok := ext_capture_scene_graph(c, surface, tab, context.temp_allocator)
	if !ok do return "", strings.clone("could not build browser extension DOM scene graph (reload Diri extension if outdated)", allocator)
	matches := scene_graph_query_all(&g, q, 8, context.temp_allocator)
	return scene_format_find_results(surface, matches, q, allocator), ""
}

ext_step_has_spatial :: proc(o: json.Object) -> bool {
	if spatial_anchor_active(parse_spatial_anchor(o, context.temp_allocator)) do return true
	if drag_dest_anchor_active(parse_drag_dest_anchor(o, context.temp_allocator)) do return true
	if len(strings.trim_space(ext_obj_str(o, "anchor"))) > 0 && len(strings.trim_space(ext_obj_str(o, "relation"))) > 0 do return true
	return false
}

// Rewrites a single action step JSON object using `g` so all spatial relational queries
// (`same_row_as`, `right_of`, `left_of`, `below`, `above`, `inside`, `near`, `icon`)
// and relational drag destinations (`to_right_of`, `to_left_of`, `to_below`, `to_above`,
// `to_inside`, `to_near`) resolve to exact `@eN` refs or normalized `[0..1]` coords.
ext_rewrite_spatial_step :: proc(g: ^Scene_Graph, o: ^json.Object, allocator := context.temp_allocator) -> (ok: bool, err: string) {
	op := strings.to_lower(strings.trim_space(ext_obj_str(o^, "op")), context.temp_allocator)
	if len(op) == 0 do op = strings.to_lower(strings.trim_space(ext_obj_str(o^, "action")), context.temp_allocator)

	if op == "drag" {
		spatial := parse_spatial_anchor(o^, context.temp_allocator)
		to_spatial := parse_drag_dest_anchor(o^, context.temp_allocator)
		fref := strings.trim_space(ext_obj_str(o^, "from_ref"))
		if len(fref) == 0 do fref = strings.trim_space(ext_obj_str(o^, "ref"))
		frole := strings.trim_space(ext_obj_str(o^, "from_role"))
		if len(frole) == 0 do frole = strings.trim_space(ext_obj_str(o^, "role"))
		fname := strings.trim_space(ext_obj_str(o^, "from_name"))
		if len(fname) == 0 do fname = strings.trim_space(ext_obj_str(o^, "name"))

		src_bounds: Rect
		if len(fref) == 0 && spatial_anchor_active(spatial) {
			q := Scene_Query{role = frole, name = fname, spatial = spatial}
			m, mok := scene_graph_query(g, q)
			if !mok {
				return false, fmt.tprintf("no browser spatial drag source matched role=%q name=%q icon=%q", frole, fname, spatial.icon)
			}
			src_bounds = m.node.bounds
			if len(m.node.sref) > 0 {
				o["from_ref"] = json.String(fmt.aprintf("@%s", m.node.sref, allocator = allocator))
				delete_key(o, "from_name")
				delete_key(o, "from_role")
			} else {
				o["x0"] = json.Float(f64(m.node.center_x))
				o["y0"] = json.Float(f64(m.node.center_y))
				delete_key(o, "from_name")
				delete_key(o, "from_role")
			}
		} else if len(fref) > 0 {
			clean_ref := strings.trim_prefix(fref, "@")
			for n in g.nodes {
				if n.sref == clean_ref || n.ref == fref {
					src_bounds = n.bounds
					break
				}
			}
		} else if len(fname) > 0 || len(frole) > 0 {
			if m, mok := scene_graph_query(g, Scene_Query{role = frole, name = fname}); mok {
				src_bounds = m.node.bounds
				if len(m.node.sref) > 0 {
					o["from_ref"] = json.String(fmt.aprintf("@%s", m.node.sref, allocator = allocator))
					delete_key(o, "from_name")
					delete_key(o, "from_role")
				}
			}
		}

		tref := strings.trim_space(ext_obj_str(o^, "to_ref"))
		if len(tref) == 0 && drag_dest_anchor_active(to_spatial) {
			land := scene_graph_drag_landing(g, to_spatial, src_bounds)
			if !land.ok {
				return false, "relational drag destination anchor not found"
			}
			o["x1"] = json.Float(f64(land.x))
			o["y1"] = json.Float(f64(land.y))
			delete_key(o, "to_name")
			delete_key(o, "to_role")
			delete_key(o, "to_ref")
		}
		return true, ""
	}

	// Non-drag action (click, fill, type, hover, clear, select, scroll)
	ref := strings.trim_space(ext_obj_str(o^, "ref"))
	spatial := parse_spatial_anchor(o^, context.temp_allocator)
	legacy_anchor := strings.trim_space(ext_obj_str(o^, "anchor"))
	legacy_rel := strings.trim_space(ext_obj_str(o^, "relation"))
	if len(ref) == 0 && (spatial_anchor_active(spatial) || (len(legacy_anchor) > 0 && len(legacy_rel) > 0)) {
		q := Scene_Query{
			role            = ext_obj_str(o^, "role"),
			name            = ext_obj_str(o^, "name"),
			nth             = ext_obj_int(o^, "nth"),
			spatial         = spatial,
			legacy_anchor   = legacy_anchor,
			legacy_relation = legacy_rel,
			target_kind     = ext_obj_str(o^, "target_kind"),
		}
		m, mok := scene_graph_query(g, q)
		if !mok {
			return false, fmt.tprintf("no browser spatial target matched role=%q name=%q icon=%q", q.role, q.name, spatial.icon)
		}
		if len(m.node.sref) > 0 {
			o["ref"] = json.String(fmt.aprintf("@%s", m.node.sref, allocator = allocator))
		} else {
			o["x"] = json.Float(f64(m.node.center_x))
			o["y"] = json.Float(f64(m.node.center_y))
		}
		delete_key(o, "name")
		delete_key(o, "role")
	}
	return true, ""
}

// Pure helper (unit-testable without a live browser): rewrites every spatial step in
// `actions_json` against `g`. Returns `(resolved_json, failed_idx, err)`.
ext_rewrite_spatial_actions_with_graph :: proc(
	g: ^Scene_Graph,
	actions_json: string,
	allocator := context.temp_allocator,
) -> (resolved: string, failed_idx: int, err: string) {
	v, perr := json.parse(transmute([]u8)actions_json, allocator = context.temp_allocator)
	if perr != .None do return actions_json, -1, ""
	arr, ok := v.(json.Array)
	if !ok do return actions_json, -1, ""

	changed := false
	for item, idx in arr {
		o, ook := item.(json.Object)
		if !ook || !ext_step_has_spatial(o) do continue
		rok, rerr := ext_rewrite_spatial_step(g, &o, context.temp_allocator)
		if !rok {
			if opt, has_opt := o["optional"].(json.Boolean); has_opt && opt {
				continue
			}
			return "", idx, rerr
		}
		arr[idx] = o
		changed = true
	}
	if !changed do return actions_json, -1, ""
	raw, merr := json.marshal(arr, allocator = allocator)
	if merr != nil do return actions_json, -1, ""
	return string(raw), -1, ""
}

// Lines a click adds to the result when the page ignored it (background.js, followClick).
STEP_NOTE_PREFIX :: "note: "

// `actions_json` is the tool call's actions array, passed through as written (with clipboard attached
// for Cmd+V and Unified Cross-Modal Scene Graph resolution for any spatial relational queries).
ext_act :: proc(surface: string, actions_json: string, find: string, max_chars: int, allocator := context.allocator, fast_batch := false, fast_path := Fast_Path_Mode.Off) -> (text: string, err: string) {
	c, tab, cerr := ext_conn_for_surface(surface)
	if c == nil do return "", strings.clone(cerr, allocator)
	t := ext_ab_tab(surface, tab, c)
	url_before := strings.clone(t.last_url, context.temp_allocator)
	enriched, steps, watch_dl, has_spatial := ext_prepare_actions(actions_json, fast_batch || fast_path == .Guard, context.temp_allocator)
	dl_before: map[string]i64
	if watch_dl do dl_before = cua_downloads_snapshot(context.temp_allocator)

	prior_executed := 0
	prior_ms := 0
	if has_spatial {
		g, gok := ext_capture_scene_graph(c, surface, tab, context.temp_allocator)
		if !gok {
			return "", strings.clone("could not build browser extension DOM scene graph (reload Diri extension if outdated)", allocator)
		}
		resolved, fail_idx, rerr := ext_rewrite_spatial_actions_with_graph(&g, enriched, context.temp_allocator)
		if len(rerr) > 0 && fail_idx > 0 {
			// A spatial step later in the batch may depend on DOM revealed by earlier steps
			// (e.g. clicking a button that opens a modal). Run prefix steps without intermediate
			// full DOM serialization, then re-capture scene_nodes and resolve the remainder!
			if pv, perr := json.parse(transmute([]u8)enriched, allocator = context.temp_allocator); perr == .None {
				if parr, pok := pv.(json.Array); pok && fail_idx < len(parr) {
					if pre_raw, pmerr := json.marshal(parr[:fail_idx], allocator = context.temp_allocator); pmerr == nil {
						pre_fields := fmt.tprintf(`"steps":%s,"skip_snapshot":true`, string(pre_raw))
						pre_r := ext_with_approval(c, "act", tab, pre_fields, 120_000)
						if !pre_r.ok do return "", strings.clone(pre_r.error, allocator)
						prior_executed += ext_obj_int(pre_r.obj, "executed")
						prior_ms += ext_obj_int(pre_r.obj, "ms")
						if pe := ext_obj_str(pre_r.obj, "error"); len(pe) > 0 {
							return "", strings.clone(pe, allocator)
						}
						if rest_raw, rmerr := json.marshal(parr[fail_idx:], allocator = context.temp_allocator); rmerr == nil {
							g2, g2ok := ext_capture_scene_graph(c, surface, tab, context.temp_allocator)
							if g2ok {
								resolved, _, rerr = ext_rewrite_spatial_actions_with_graph(&g2, string(rest_raw), context.temp_allocator)
							}
						}
					}
				}
			}
		}
		if len(rerr) > 0 {
			return "", strings.clone(rerr, allocator)
		}
		enriched = resolved
	}

	fsb := strings.builder_make(0, len(enriched) + 64, context.temp_allocator)
	fmt.sbprintf(&fsb, `"steps":%s`, enriched)
	if fast_batch do strings.write_string(&fsb, `,"fast_batch":true`)
	if fast_path != .Off do fmt.sbprintf(&fsb, `,"fast_path":"%s"`, fast_path_mode_str(fast_path))
	fields := strings.to_string(fsb)
	r := ext_with_approval(c, "act", tab, fields, 120_000)
	if !r.ok do return "", strings.clone(r.error, allocator)
	// Sync Cmd+C / Cmd+X copy text back to the real macOS pasteboard!
	if copied := ext_obj_str(r.obj, "copied"); len(copied) > 0 {
		_ = cua_clipboard_write(copied)
	}
	snap_raw := ext_obj_str(r.obj, "text")
	body := ""
	if len(snap_raw) > 0 {
		snap := ab_split_snapshot(snap_raw)
		body = ab_render_after(t, snap, find, max_chars, snap.url != url_before, context.temp_allocator)
	}
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "%d/%d steps in %d ms", prior_executed + ext_obj_int(r.obj, "executed"), steps, prior_ms + ext_obj_int(r.obj, "ms"))
	if gv, has_g := r.obj["guard"].(json.Object); has_g {
		g_mode := ext_obj_str(gv, "mode")
		g_checks := ext_obj_int(gv, "checks")
		g_refused, _ := gv["refused"].(json.Boolean)
		g_shadow, _ := gv["shadow_drifted"].(json.Boolean)
		if g_mode == "guard" && !g_refused {
			fmt.sbprintf(&sb, " | fast_path=guard checks=%d", g_checks)
		}
		strings.write_byte(&sb, '\n')
		if g_refused {
			fmt.sbprintf(&sb, "target_changed: reason=%s ref=%s detail=%s", ext_obj_str(gv, "reason"), ext_obj_str(gv, "ref"), ext_obj_str(gv, "detail"))
			if reg_s := ext_obj_str(gv, "region"); len(reg_s) > 0 do fmt.sbprintf(&sb, " region=[%s]", reg_s)
			strings.write_byte(&sb, '\n')
		} else if g_shadow {
			fmt.sbprintf(&sb, "guard_shadow: drifted reason=%s ref=%s detail=%s", ext_obj_str(gv, "reason"), ext_obj_str(gv, "ref"), ext_obj_str(gv, "detail"))
			if reg_s := ext_obj_str(gv, "region"); len(reg_s) > 0 do fmt.sbprintf(&sb, " region=[%s]", reg_s)
			strings.write_byte(&sb, '\n')
		}
	} else {
		strings.write_byte(&sb, '\n')
	}
	if e := ext_obj_str(r.obj, "error"); len(e) > 0 do fmt.sbprintf(&sb, "stopped: %s\n", e)
	if nv, ok_n := r.obj["notes"].(json.Array); ok_n {
		for item in nv {
			if n, ok_s := item.(json.String); ok_s do fmt.sbprintf(&sb, "%s%s\n", STEP_NOTE_PREFIX, n)
		}
	}
	if dv, has_d := r.obj["dialog"]; has_d {
		if dobj, ok_d := dv.(json.Object); ok_d {
			fmt.sbprintf(&sb, "signal: dialog (%s): %q\n", ext_obj_str(dobj, "type"), ext_obj_str(dobj, "message"))
		}
	}
	if ov, has_o := r.obj["opened_tabs"]; has_o {
		if oarr, ok_o := ov.(json.Array); ok_o {
			for item in oarr {
				oo := item.(json.Object) or_continue
				ntab := fmt.tprintf("%d", ext_obj_int(oo, "tab"))
				nsid := ext_surface_id_for(c, ntab, context.temp_allocator)
				fmt.sbprintf(&sb, "signal: opened_tab: %s | %s | %s\n", nsid, ext_obj_str(oo, "title"), ext_obj_str(oo, "url"))
			}
		}
	}
	if len(url_before) > 0 && len(t.last_url) > 0 && t.last_url != url_before {
		fmt.sbprintf(&sb, "signal: navigated: %s -> %s\n", url_before, t.last_url)
	}
	if watch_dl {
		for dl in cua_downloads_diff(dl_before, context.temp_allocator) {
			fmt.sbprintf(&sb, "signal: downloaded: %s (%s)\n", dl.path, cua_format_size(dl.size))
		}
	}
	if len(body) > 0 {
		strings.write_string(&sb, body)
	} else if mv, has_m := r.obj["mutations"].(json.Array); has_m && len(mv) > 0 {
		fmt.sbprintf(&sb, "[%s] dom mutations (%d):\n", surface, len(mv))
		for item in mv {
			if ms, ok_s := item.(json.String); ok_s && len(ms) > 0 {
				strings.write_string(&sb, ms)
				strings.write_byte(&sb, '\n')
			}
		}
	}
	return strings.to_string(sb), ""
}

// Evaluates arbitrary JS inside an agent-owned/approved tab in the user's browser.
ext_eval_js :: proc(surface: string, expr: string, allocator := context.allocator) -> (result_json: string, err: string) {
	c, tab, cerr := ext_conn_for_surface(surface)
	if c == nil do return "", strings.clone(cerr, allocator)
	r := ext_with_approval(c, "eval", tab, fmt.tprintf(`"expr":%s`, ab_json_quote(expr)), 30_000)
	if !r.ok do return "", strings.clone(len(r.error) > 0 ? r.error : "eval failed", allocator)
	val := ext_obj_str(r.obj, "value")
	return strings.clone(len(val) > 0 ? val : "null", allocator), ""
}

ext_set_viewport :: proc(surface: string, width, height: int) -> bool {
	c, tab, _ := ext_conn_for_surface(surface)
	if c == nil do return false
	r := ext_with_approval(c, "set_viewport", tab, fmt.tprintf(`"width":%d,"height":%d`, width, height), 5000)
	return r.ok
}

// The agent let go of the tab: its cursor and edge light fade out. Best effort (an older
// extension answers bad_op, and the light then fades on its own after 180 s idle).
ext_release :: proc(surface: string) {
	c, tab, _ := ext_conn_for_surface(surface)
	if c == nil do return
	_ = ext_call_conn(c, "release", fmt.tprintf(`"tab":%s`, tab), 3000)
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
				fmt.sbprintf(sb, `,"owned_by_agent":%s`, mine ? "true" : "false")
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

// ── Background-Tab-Safe Reactive UI Watch (Helium/Chrome Extension Bridge) ───

ext_watch_create :: proc(surface: string, cfg_json: string, allocator := context.temp_allocator) -> (res_json: string, err: string) {
	c, tab, cerr := ext_conn_for_surface(surface)
	if c == nil do return "", strings.clone(cerr, allocator)
	extra := fmt.tprintf(`"tab":%s,"watch":%s`, tab, cfg_json)
	r := ext_with_approval(c, "watch_create", tab, extra, 8000)
	if !r.ok {
		return "", strings.clone(len(r.error) > 0 ? r.error : "extension watch_create failed", allocator)
	}
	if payload := ext_obj_str(r.obj, "payload"); len(payload) > 0 {
		return strings.clone(payload, allocator), ""
	}
	if raw, merr := json.marshal(r.obj, allocator = allocator); merr == nil {
		return string(raw), ""
	}
	return "", strings.clone("empty watch_create response from extension", allocator)
}

ext_watch_poll :: proc(surface: string, watch_id: string, allocator := context.temp_allocator) -> (res_json: string, err: string) {
	c, tab, cerr := ext_conn_for_surface(surface)
	if c == nil do return "", strings.clone(cerr, allocator)
	sb := strings.builder_make(0, 128, context.temp_allocator)
	fmt.sbprintf(&sb, `"tab":%s,"watch_id":`, tab)
	write_json_string(&sb, watch_id)
	r := ext_call_conn(c, "watch_poll", strings.to_string(sb), 5000)
	if !r.ok {
		return "", strings.clone(len(r.error) > 0 ? r.error : "extension watch_poll failed", allocator)
	}
	if payload := ext_obj_str(r.obj, "payload"); len(payload) > 0 {
		return strings.clone(payload, allocator), ""
	}
	if raw, merr := json.marshal(r.obj, allocator = allocator); merr == nil {
		return string(raw), ""
	}
	return "", strings.clone("empty watch_poll response from extension", allocator)
}

ext_watch_remove :: proc(surface: string, watch_id: string) -> bool {
	c, tab, _ := ext_conn_for_surface(surface)
	if c == nil do return false
	sb := strings.builder_make(0, 128, context.temp_allocator)
	fmt.sbprintf(&sb, `"tab":%s,"watch_id":`, tab)
	write_json_string(&sb, watch_id)
	r := ext_call_conn(c, "watch_remove", strings.to_string(sb), 3000)
	return r.ok
}

ext_watch_resolve_spatial_roi :: proc(surface: string, spatial: Spatial_Anchor) -> (Rect, bool) {
	c, tab, err := ext_conn_for_surface(surface)
	if c == nil || len(err) > 0 do return {}, false
	if g, gok := ext_capture_scene_graph(c, surface, tab, context.temp_allocator); gok {
		matches := scene_graph_query_all(&g, Scene_Query{spatial = spatial}, 1, context.temp_allocator)
		if len(matches) > 0 && matches[0].node.bounds.w > 0.01 && matches[0].node.bounds.h > 0.01 {
			return matches[0].node.bounds, true
		}
	}
	return {}, false
}
