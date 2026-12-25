package cua

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// PER-TOOL-CALL TRACE (local only, for the owner)
//
// Every tools/call records wall time split into phases, the size of what the model
// reads (bytes, ~tokens at 4 bytes each), success or a fixed error code, retries and
// whether focus had to be put back. The numbers ride along in the JSON-RPC result's
// `_meta` and are appended as one JSON line to
//   ~/.diri-odin/traces/cua-YYYY-MM-DD.jsonl   (dir 0700, files 0600, local date)
// The daemon appends turn lines (model think time) to the same file; `diri-odin
// --cua-report` reads both.
//
// Privacy: lines hold tool names from a fixed list, error codes from a fixed list,
// URL origins (scheme://host[:port]) and sizes. Never page text, typed text, paths,
// queries, prompts, cookies or credentials. Nothing is sent anywhere.
//
// Cost: one write(2) on an fd kept open, from the MCP worker that ran the call. No
// thread, no timer; an idle process does nothing. Rotation runs when a day's file
// is first opened: files older than 14 days go, then the oldest until the folder is
// under 50 MB; a day's file stops growing at the cap.
//
// DIRI_CUA_TRACE_DIR moves the folder (tests, benches); DIRI_CUA_TRACE=0 turns it off.
// ═════════════════════════════════════════════════════════════════════════════

TRACE_KEEP_DAYS :: 14
TRACE_MAX_BYTES :: 50 * 1024 * 1024

Trace_Phase :: enum u8 {
	Other,   // diri-cua's own work (parsing, rendering text, diffs)
	Queue,   // request waited behind earlier ones on stdin
	Launch,  // starting the headless browser
	Nm,      // native-messaging round trip to the extension, minus its own work
	Script,  // page scripts / CDP calls into the page
	Load,    // waiting for loads and DOM quiet
	Shot,    // screenshots
	Ask,     // waiting on the person (approval card, browser setup)
	Ax,      // desktop accessibility work
	Browser, // browser-side work outside page scripts (tab create, grouping)
	Wait,    // pauses the agent asked for (op "wait")
	Input,   // browser debugger: attaching, real mouse and keys, their pauses
	Click,   // looking for what a click in the person's browser did
}

TRACE_PHASE_NAMES := [Trace_Phase]string{
	.Other   = "other",
	.Queue   = "queue",
	.Launch  = "launch",
	.Nm      = "nm",
	.Script  = "script",
	.Load    = "load",
	.Shot    = "shot",
	.Ask     = "ask",
	.Ax      = "ax",
	.Browser = "browser",
	.Wait    = "wait",
	.Input   = "input",
	.Click   = "click",
}

TRACE_TOOLS :: [?]string{"cua_open", "cua_act", "cua_observe", "cua_find", "cua_close", "cua_list_surfaces", "cua_lease", "cua_run_task", "check_permissions"}

Tool_Trace :: struct {
	tool:      string,
	ms:        f64,
	bytes:     int, // response bytes the model reads (text + image)
	req_bytes: int,
	is_err:    bool,
	err:       string,
	backend:   string,
	app:       string,
	delivery:  string,
	steps:     int,
	verified:  bool,
	origin:    string,
	retries:   int,
	focus:     string, // "" | restored | not_restored
	phases:    [Trace_Phase]f64,
	gap_ms:    f64, // since this process's previous reply; -1 on the first call
	step:      int,
}

// State of the call in flight. Thread-local: the MCP worker runs one call at a time.
Trace_Call :: struct {
	active:       bool,
	cur:          Trace_Phase,
	mark:         time.Tick,
	start:        time.Tick,
	ph:           [Trace_Phase]f64,
	backend:      string, // static strings only
	app:          [64]u8,
	app_len:      int,
	delivery:     [32]u8,
	delivery_len: int,
	steps:        int,
	verified:     bool,
	err:          [32]u8,
	err_len:      int,
	origin:       [96]u8,
	origin_len:   int,
	retries:      int,
	focus:        string,
	req_bytes:    int,
}

Trace_Writer :: struct {
	init:       bool,
	off:        bool,
	dir:        string,
	thread:     string,
	agent:      string,
	fd:         ^os.File,
	day:        i32, // yyyymmdd of the open file
	budget:     i64, // bytes this day's file may still grow
	step:       int,
	last_end:   time.Tick,
	has_last:   bool,
	rx:         time.Tick, // when the current request's bytes were read
	ovh_us:     f64, // cost of writing the previous line
	ovh_total:  f64,
	ovh_n:      int,
}

@(thread_local) g_tc: Trace_Call
@(thread_local) g_tw: Trace_Writer

Trace_Totals :: struct {
	calls: int,
	ms:    f64,
	bytes: int,
}

@(thread_local) g_trace_totals: Trace_Totals

trace_tokens_estimate :: proc(bytes: int) -> int {
	return (bytes + 3) / 4
}

trace_meta_json :: proc(sb: ^strings.Builder, tr: Tool_Trace) {
	fmt.sbprintf(sb, `"_meta":{{"diri.cua/ms":%.2f,"diri.cua/bytes":%d,"diri.cua/tokens_est":%d`,
		tr.ms, tr.bytes, trace_tokens_estimate(tr.bytes))
	if len(tr.backend) > 0 && tr.backend != "none" {
		strings.write_string(sb, `,"diri.cua/backend":`)
		write_json_string(sb, tr.backend)
	}
	if len(tr.delivery) > 0 {
		strings.write_string(sb, `,"diri.cua/delivery":`)
		write_json_string(sb, tr.delivery)
	}
	if len(tr.app) > 0 {
		strings.write_string(sb, `,"diri.cua/app":`)
		write_json_string(sb, tr.app)
	}
	if tr.verified do strings.write_string(sb, `,"diri.cua/verified":true`)
	strings.write_byte(sb, '}')
}

// ── Phases ──────────────────────────────────────────────────────────────────

@(private = "file")
trace_switch :: proc(to: Trace_Phase) -> Trace_Phase {
	prev := g_tc.cur
	if !g_tc.active do return prev
	now := time.tick_now()
	g_tc.ph[prev] += time.duration_milliseconds(time.tick_diff(g_tc.mark, now))
	g_tc.mark = now
	g_tc.cur = to
	return prev
}

trace_switch_to :: proc(p: Trace_Phase) -> Trace_Phase {
	return trace_switch(p)
}

trace_leave :: proc(prev: Trace_Phase) {
	_ = trace_switch(prev)
}

// `trace_scope(.Load)` attributes the rest of the enclosing scope to the phase.
@(deferred_out = trace_leave)
trace_scope :: proc(p: Trace_Phase) -> Trace_Phase {
	return trace_switch(p)
}

// Like trace_scope, but keeps an outer phase (a CDP call inside a load wait is load).
@(deferred_out = trace_leave)
trace_scope_default :: proc(p: Trace_Phase) -> Trace_Phase {
	return trace_switch(g_tc.cur == .Other ? p : g_tc.cur)
}

trace_backend :: proc(b: string) {
	g_tc.backend = b
}

trace_app :: proc(name: string) {
	n := 0
	for i in 0 ..< len(name) {
		if n >= len(g_tc.app) do break
		c := name[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == ' '
		if ok {
			g_tc.app[n] = c
			n += 1
		}
	}
	g_tc.app_len = n
}

trace_delivery :: proc(method: string, overwrite := true) {
	if !overwrite && g_tc.delivery_len > 0 do return
	n := 0
	for i in 0 ..< len(method) {
		if n >= len(g_tc.delivery) do break
		c := method[i]
		if c >= 'A' && c <= 'Z' do c += 32
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' {
			g_tc.delivery[n] = c
			n += 1
		}
	}
	g_tc.delivery_len = n
}

trace_steps :: proc(count: int) {
	g_tc.steps = count
}

trace_verified :: proc(v: bool) {
	if v do g_tc.verified = true
}

trace_retry :: proc() {
	g_tc.retries += 1
}

trace_focus :: proc(taken, restored: bool) {
	if !taken do return
	if !restored {
		g_tc.focus = "not_restored"
	} else if g_tc.focus != "not_restored" {
		g_tc.focus = "restored"
	}
}

// A short code (extension codes, or our own). Only [a-z0-9_] survives.
trace_set_err :: proc(code: string) {
	n := 0
	for i in 0 ..< len(code) {
		c := code[i]
		if c >= 'A' && c <= 'Z' do c += 32
		ok := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_'
		if !ok do continue
		if n >= len(g_tc.err) do break
		g_tc.err[n] = c
		n += 1
	}
	g_tc.err_len = n
}

trace_set_origin_url :: proc(url: string) {
	o := trace_origin(url, context.temp_allocator)
	n := min(len(o), len(g_tc.origin))
	copy(g_tc.origin[:n], o[:n])
	g_tc.origin_len = n
}

// Extension replies carry {"t":{"ext":ms,"load":ms,"script":ms,...}}: its own work comes out of
// the native-messaging round trip, and what no name covers is .Browser. `named` is in the order
// of TRACE_EXT_PHASES; an older extension leaves the later ones at 0.
TRACE_EXT_PHASES :: [?]Trace_Phase{.Load, .Script, .Shot, .Wait, .Input, .Click}

trace_ext_split :: proc(ext: f64, named: [len(TRACE_EXT_PHASES)]f64) {
	if ext <= 0 do return
	left := min(ext, g_tc.ph[.Nm])
	g_tc.ph[.Nm] -= left
	named := named
	for p, i in TRACE_EXT_PHASES {
		v := clamp(named[i], 0, left)
		g_tc.ph[p] += v
		left -= v
	}
	g_tc.ph[.Browser] += left
}

// ── Privacy helpers ─────────────────────────────────────────────────────────

// scheme://host[:port] of a URL, lowercase; no user info, path, query or fragment.
// "about"/"data"/"file" style URLs and file paths keep only their scheme.
trace_origin :: proc(raw: string, allocator := context.temp_allocator) -> string {
	u := strings.trim_space(raw)
	if len(u) == 0 do return ""
	if strings.has_prefix(u, "/") || strings.has_prefix(u, "~") || strings.has_prefix(u, ".") do return strings.clone("file", allocator)
	scheme := "https"
	rest := u
	if i := strings.index(u, "://"); i > 0 {
		scheme = u[:i]
		rest = u[i + 3:]
	} else if c := strings.index_byte(u, ':'); c > 0 && !strings.contains(u[:c], ".") && !strings.has_prefix(u, "localhost") {
		scheme = u[:c] // about:blank, data:..., mailto:...
		rest = ""
	} else if strings.has_prefix(u, "localhost") || strings.has_prefix(u, "127.") || strings.has_prefix(u, "[::1]") {
		scheme = "http"
	}
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for i in 0 ..< len(scheme) {
		c := scheme[i]
		if c >= 'A' && c <= 'Z' do c += 32
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.' do strings.write_byte(&sb, c)
	}
	if len(rest) == 0 do return strings.to_string(sb)
	end := len(rest)
	for i in 0 ..< len(rest) {
		if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' {
			end = i
			break
		}
	}
	host := rest[:end]
	if at := strings.last_index_byte(host, '@'); at >= 0 do host = host[at + 1:]
	strings.write_string(&sb, "://")
	for i in 0 ..< min(len(host), 80) {
		c := host[i]
		if c >= 'A' && c <= 'Z' do c += 32
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == ':' || c == '[' || c == ']') do break
		strings.write_byte(&sb, c)
	}
	return strings.to_string(sb)
}

@(private = "file")
trace_known_tool :: proc(name: string) -> string {
	for t in TRACE_TOOLS do if t == name do return t
	return "unknown"
}

// Fixed codes for our own error messages: the message itself may hold page text or URLs.
trace_error_code :: proc(msg: string) -> string {
	low := strings.to_lower(msg, context.temp_allocator)
	switch {
	case strings.contains(low, "same_pid_keyboard_ambiguity"): return "same_pid_keyboard_ambiguity"
	case strings.contains(low, "screen_locked"):               return "screen_locked"
	case strings.contains(low, "is gone"):                     return "tab_gone"
	case strings.contains(low, "not connected"), strings.contains(low, "stopped answering"): return "unreachable"
	case strings.contains(low, "did not allow"), strings.contains(low, "could not ask"): return "denied"
	case strings.contains(low, "timed out"), strings.contains(low, "within"): return "timeout"
	case strings.contains(low, "unknown tool"):                return "unknown_tool"
	case strings.contains(low, "required"), strings.contains(low, "must be"), strings.contains(low, "could not read the actions"): return "bad_args"
	case strings.contains(low, "no chromium"):                 return "no_browser"
	case strings.contains(low, "screenshot"):                  return "screenshot_failed"
	case strings.contains(low, "could not read the page"):     return "read_failed"
	case strings.contains(low, "could not open"), strings.contains(low, "refused to open"): return "open_failed"
	case strings.contains(low, "lease"), strings.contains(low, "leased"): return "leased"
	case strings.contains(low, "not found"), strings.contains(low, "no surface"), strings.contains(low, "unknown surface"): return "no_surface"
	case strings.contains(low, "permission"):                  return "permission"
	}
	return "error"
}

@(private = "file")
trace_clean_id :: proc(s: string, max_len: int, allow_space: bool, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for i in 0 ..< len(s) {
		if strings.builder_len(sb) >= max_len do break
		c := s[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == ':' || (allow_space && c == ' ')
		if ok do strings.write_byte(&sb, c)
	}
	return strings.to_string(sb)
}

// ── Files ───────────────────────────────────────────────────────────────────

trace_dir :: proc(allocator := context.allocator) -> string {
	if d := os.get_env("DIRI_CUA_TRACE_DIR", context.temp_allocator); len(d) > 0 do return strings.clone(d, allocator)
	when ODIN_TEST {
		return fmt.aprintf("%s/diri-cua-test-traces", cua_tmp_dir(), allocator = allocator)
	}
	home := cua_home_dir()
	if len(home) == 0 do return ""
	return fmt.aprintf("%s/.diri-odin/traces", home, allocator = allocator)
}

// Local calendar day (yyyymmdd) of a unix time.
trace_local_day :: proc(unix: i64) -> i32 {
	return cua_local_day(unix)
}

trace_day_name :: proc(day: i32, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("cua-%04d-%02d-%02d.jsonl", day / 10000, (day / 100) % 100, day % 100, allocator = allocator)
}

trace_ensure_dir :: proc(dir: string) -> bool {
	if len(dir) == 0 do return false
	if !os.exists(dir) {
		_ = os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User})
	}
	cua_chmod_owner_dir(dir)
	return os.exists(dir)
}

// Removes day files older than `keep_days` before `today`, then the oldest until the folder
// is under `max_bytes`. Returns how many bytes today's file may still grow.
trace_prune :: proc(dir: string, today: i32, keep_days: int, max_bytes: i64, now_unix: i64) -> i64 {
	cutoff := trace_day_name(trace_local_day(now_unix - i64(keep_days - 1) * 86400))
	today_name := trace_day_name(today)
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return max_bytes
	Day_File :: struct {
		name: string,
		path: string,
		size: i64,
	}
	files := make([dynamic]Day_File, 0, len(entries), context.temp_allocator)
	for fi in entries {
		if !strings.has_prefix(fi.name, "cua-") || !strings.has_suffix(fi.name, ".jsonl") do continue
		if fi.name < cutoff {
			_ = os.remove(fi.fullpath)
			continue
		}
		append(&files, Day_File{name = fi.name, path = fi.fullpath, size = fi.size})
	}
	// Oldest first (names sort by date).
	for i in 1 ..< len(files) {
		for j := i; j > 0 && files[j].name < files[j - 1].name; j -= 1 {
			files[j], files[j - 1] = files[j - 1], files[j]
		}
	}
	total: i64
	for f in files do total += f.size
	for f in files {
		if total <= max_bytes do break
		if f.name == today_name do continue
		if os.remove(f.path) == nil do total -= f.size
	}
	return max(0, max_bytes - total)
}

@(private = "file")
trace_writer_init :: proc() {
	if g_tw.init do return
	g_tw.init = true
	if v := os.get_env("DIRI_CUA_TRACE", context.temp_allocator); v == "0" || v == "off" || v == "false" {
		g_tw.off = true
		return
	}
	// Lives as long as the process: off the (test-tracked) context allocator.
	heap := runtime.heap_allocator()
	g_tw.dir = trace_dir(heap)
	g_tw.off = len(g_tw.dir) == 0
	thread := os.get_env("DIRI_SESSION_ID", context.temp_allocator)
	if len(thread) == 0 do thread = os.get_env("DIRIJOR_SESSION_ID", context.temp_allocator)
	g_tw.thread = trace_clean_id(thread, 64, false, heap)
	g_tw.agent = trace_clean_id(os.get_env("DIRI_CUA_AGENT", context.temp_allocator), 32, true, heap)
}

trace_writer_close :: proc() {
	if g_tw.fd != nil do os.close(g_tw.fd)
	heap := runtime.heap_allocator()
	delete(g_tw.dir, heap)
	delete(g_tw.thread, heap)
	delete(g_tw.agent, heap)
	g_tw = {}
}

@(private = "file")
trace_write_line :: proc(line: string, now_unix: i64) {
	day := trace_local_day(now_unix)
	if g_tw.fd == nil || day != g_tw.day {
		if g_tw.fd != nil {
			os.close(g_tw.fd)
			g_tw.fd = nil
		}
		g_tw.day = day
		if !trace_ensure_dir(g_tw.dir) do return
		g_tw.budget = trace_prune(g_tw.dir, day, TRACE_KEEP_DAYS, TRACE_MAX_BYTES, now_unix)
		path := fmt.tprintf("%s/%s", g_tw.dir, trace_day_name(day))
		f, err := os.open(path, {.Write, .Create, .Append}, {.Read_User, .Write_User})
		if err != nil do return
		g_tw.fd = f
	}
	if i64(len(line)) > g_tw.budget do return
	n, _ := os.write(g_tw.fd, transmute([]u8)line)
	g_tw.budget -= i64(n)
}

// ── Call lifecycle (mcp.odin) ───────────────────────────────────────────────

// The stdio loop read request bytes now.
trace_mark_rx :: proc() {
	g_tw.rx = time.tick_now()
}

trace_call_begin :: proc(req_bytes: int) {
	now := time.tick_now()
	g_tc = {}
	g_tc.active = true
	g_tc.start = now
	g_tc.mark = now
	g_tc.req_bytes = req_bytes
	if g_tw.rx != {} {
		g_tc.ph[.Queue] = max(0, time.duration_milliseconds(time.tick_diff(g_tw.rx, now)))
	}
}

trace_call_end :: proc(tool: string, resp_bytes: int, is_err: bool, err_msg: string) -> Tool_Trace {
	_ = trace_switch(.Other)
	end := time.tick_now()
	tr := Tool_Trace{
		tool      = trace_known_tool(tool),
		ms        = time.duration_milliseconds(time.tick_diff(g_tc.start, end)),
		bytes     = resp_bytes,
		req_bytes = g_tc.req_bytes,
		is_err    = is_err,
		backend   = len(g_tc.backend) > 0 ? g_tc.backend : "none",
		app       = string(g_tc.app[:g_tc.app_len]),
		delivery  = string(g_tc.delivery[:g_tc.delivery_len]),
		steps     = g_tc.steps,
		verified  = g_tc.verified,
		origin    = string(g_tc.origin[:g_tc.origin_len]),
		retries   = g_tc.retries,
		focus     = g_tc.focus,
		phases    = g_tc.ph,
		gap_ms    = -1,
	}
	if is_err {
		tr.err = g_tc.err_len > 0 ? string(g_tc.err[:g_tc.err_len]) : trace_error_code(err_msg)
	}
	g_tc.active = false

	trace_writer_init()
	g_tw.step += 1
	tr.step = g_tw.step
	if g_tw.has_last {
		from := g_tw.rx != {} && time.tick_diff(g_tw.last_end, g_tw.rx) > 0 ? g_tw.rx : g_tc.start
		tr.gap_ms = max(0, time.duration_milliseconds(time.tick_diff(g_tw.last_end, from)))
	}
	g_trace_totals.calls += 1
	g_trace_totals.ms += tr.ms
	g_trace_totals.bytes += tr.bytes
	trace_record(tr)
	g_tw.last_end = time.tick_now()
	g_tw.has_last = true
	return tr
}

trace_line_json :: proc(sb: ^strings.Builder, tr: Tool_Trace, now_ms: i64, thread, agent: string, ovh_us: f64) {
	fmt.sbprintf(sb, `{{"v":1,"k":"call","ts":%d,"pid":%d,"thread":"%s","agent":"%s","step":%d,"tool":"%s","backend":"%s"`,
		now_ms, os.get_pid(), thread, agent, tr.step, tr.tool, tr.backend)
	if len(tr.app) > 0 do fmt.sbprintf(sb, `,"app":"%s"`, tr.app)
	if len(tr.delivery) > 0 do fmt.sbprintf(sb, `,"delivery":"%s"`, tr.delivery)
	if tr.steps > 0 do fmt.sbprintf(sb, `,"steps":%d`, tr.steps)
	if tr.verified do strings.write_string(sb, `,"verified":true`)
	if len(tr.origin) > 0 do fmt.sbprintf(sb, `,"origin":"%s"`, tr.origin)
	fmt.sbprintf(sb, `,"ms":%.3f,"ph":{{`, tr.ms)
	first := true
	for p in Trace_Phase {
		v := tr.phases[p]
		if v < 0.0005 do continue
		if !first do strings.write_byte(sb, ',')
		first = false
		fmt.sbprintf(sb, `"%s":%.3f`, TRACE_PHASE_NAMES[p], v)
	}
	fmt.sbprintf(sb, `}},"req_b":%d,"resp_b":%d,"tok":%d,"ok":%s`, tr.req_bytes, tr.bytes, trace_tokens_estimate(tr.bytes), tr.is_err ? "false" : "true")
	if tr.is_err do fmt.sbprintf(sb, `,"err":"%s"`, tr.err)
	if tr.retries > 0 do fmt.sbprintf(sb, `,"retries":%d`, tr.retries)
	if len(tr.focus) > 0 do fmt.sbprintf(sb, `,"focus":"%s"`, tr.focus)
	if tr.gap_ms >= 0 do fmt.sbprintf(sb, `,"gap_ms":%.1f`, tr.gap_ms)
	if ovh_us > 0 do fmt.sbprintf(sb, `,"ovh_us":%.1f`, ovh_us)
	strings.write_string(sb, "}\n")
}

trace_record :: proc(tr: Tool_Trace) {
	trace_writer_init()
	if g_tw.off do return
	t0 := time.tick_now()
	buf: [1024]u8
	sb := strings.builder_from_bytes(buf[:])
	now := time.now()
	trace_line_json(&sb, tr, time.to_unix_nanoseconds(now) / 1_000_000, g_tw.thread, g_tw.agent, g_tw.ovh_us)
	trace_write_line(strings.to_string(sb), time.to_unix_seconds(now))
	g_tw.ovh_us = time.duration_microseconds(time.tick_since(t0))
	g_tw.ovh_total += g_tw.ovh_us
	g_tw.ovh_n += 1
}

// Origin of the page a tab surface shows after the call.
trace_tab_origin :: proc(surface: string) {
	if t := ab_tab_find(surface); t != nil && len(t.last_url) > 0 do trace_set_origin_url(t.last_url)
}
