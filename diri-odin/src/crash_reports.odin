package diri

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Crash and hang reports. crash_capture.m (on Linux plat/plat_crash.c) writes one small file per crash of the app, the daemon
// or the MCP helper, and one per hang of the app's main thread, into ~/.diri-odin/crashes. The
// app's next launch (or a check while it runs) sends them to the telemetry Worker as Diri 1.0's
// `crash.report` and `ui.stall` incidents, so diri-debug lists them beside 1.0's.
//
// A report holds addresses, image UUIDs, versions, uptime, a coarse name for what was on screen,
// and for a failed check its source file and line. Never messages, paths, names or contents.
//
// Sharing follows the one switch and the same environment rules as the usage counts
// (analytics.odin: analytics_may_send). While sharing is off, reports stay on this Mac, and they
// are set aside (".kept") so that turning sharing on later does not send them.
//
// scripts/symbolicate.sh turns a report into functions and lines.

when NATIVE_PLATFORM {
	foreign import crash_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign crash_lib {
		diri_crash_arm           :: proc(dir, kind: cstring) ---
		diri_crash_arm_signals   :: proc() ---
		diri_crash_set_screen    :: proc(screen: i32) ---
		diri_crash_watch_main    :: proc(slice_s: f64) ---
		diri_crash_watch_wakes   :: proc() -> u32 ---
		diri_crash_system_symbol :: proc(uuid, image: cstring, offset: u64, out: [^]u8, cap: i32) -> i32 ---
		diri_crash_lock          :: proc(path: cstring) -> i32 ---
		diri_crash_test          :: proc(how: cstring) ---
	}
}

CRASH_KEEP_FILES      :: 20  // reports on disk, sent ones included
CRASH_MAX_PER_DAY     :: 10  // reports sent per day
CRASH_MAX_FILE        :: 256 * 1024
CRASH_MAX_RECORD      :: 48 * 1024
CRASH_CHECK_EVERY_S   :: 300
CRASH_STARTUP_MS      :: i64(10_000) // a crash this early may happen again before a report is sent
CRASH_STARTUP_WAIT    :: 3 * time.Second

// What was on screen, as coarse as it gets. Values are written by the capture: only append.
Crash_Screen :: enum i32 {
	Unknown,
	Home,
	Chat,
	Terminal,
	Browser,
	Note,
	Diff,
	Settings,
	Welcome,
	Phone,
	Plugin,
}

CRASH_SCREEN_NAMES := [Crash_Screen]string{
	.Unknown  = "unknown",
	.Home     = "home",
	.Chat     = "chat",
	.Terminal = "terminal",
	.Browser  = "browser",
	.Note     = "note",
	.Diff     = "diff",
	.Settings = "settings",
	.Welcome  = "welcome",
	.Phone    = "phone",
	.Plugin   = "plugin",
}

// ── Hooks ────────────────────────────────────────────────────────────────────

crash_dir :: proc(data_dir: string) -> string {
	return fmt.tprintf("%s/crashes", data_dir)
}

// First thing in main (app), daemon_run and mcp_diri_run_stdio. `kind`: app, daemon or mcp.
crash_arm :: proc(data_dir: string, kind: cstring) {
	when ODIN_TEST do return
	dir := crash_dir(data_dir)
	if os.exists(dir) do crash_prune(dir)
	diri_crash_arm(strings.clone_to_cstring(dir, context.temp_allocator), kind)
}

// The app's launch: arms capture, loads the sharing choice and sends what the last run left.
// Runs before anything that reads the person's files, which is what a startup crash trips over.
crash_app_launch :: proc() {
	when ODIN_TEST do return
	crash_arm(diri_data_dir(context.temp_allocator), "app")
	vbuf, bbuf: [32]u8
	vn := diri_os_app_version(raw_data(vbuf[:]), i32(len(vbuf)))
	bn := diri_os_app_build(raw_data(bbuf[:]), i32(len(bbuf)))
	analytics_start(vn > 0 ? string(vbuf[:vn]) : DEFAULT_APP_VERSION, bn > 0 ? string(bbuf[:bn]) : DEFAULT_APP_BUILD)
	diri_crash_watch_main(0)
	g_crash.next_check = CRASH_CHECK_EVERY_S
	again := crash_at_startup(crash_dir(diri_data_dir(context.temp_allocator)), now_unix_ms())
	if crash_check() && again {
		_ = sync.sema_wait_with_timeout(&g_crash.done, CRASH_STARTUP_WAIT)
	}
}

// Every frame: what is on screen, and one float compare. Every few minutes: a look at the folder,
// for a daemon that crashed or a hang.
crash_tick :: proc(elapsed_sec: f64) {
	when ODIN_TEST do return
	diri_crash_set_screen(i32(crash_screen_now(&g_app)))
	if elapsed_sec < g_crash.next_check do return
	g_crash.next_check = elapsed_sec + CRASH_CHECK_EVERY_S
	_ = crash_check()
}

crash_screen_now :: proc(app: ^App_State) -> Crash_Screen {
	if app.onboarding.active do return .Welcome
	if behavior_is_open(&app.beh, ID_SETTINGS_DIALOG) do return .Settings
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return .Home
	switch row_kind(&app.agents[app.active_agent]) {
	case .Chat:     return .Chat
	case .Terminal: return .Terminal
	case .Browser:  return .Browser
	case .Phone:    return .Phone
	case .Note:     return .Note
	case .Diff:     return .Diff
	case .Plugin:   return .Plugin
	}
	return .Unknown
}

// The Settings switch moved. Whatever was recorded before stays here, whichever way it went.
crash_sharing_changed :: proc(on: bool) {
	when ODIN_TEST do return
	sync.atomic_store(&g_crash.allowed, false) // stops a batch in progress before its next report
	crash_set_aside(crash_dir(diri_data_dir(context.temp_allocator)))
}

// ── Sending ──────────────────────────────────────────────────────────────────

@(private = "file")
g_crash: struct {
	next_check: f64,
	busy:       bool, // main thread only
	allowed:    bool, // atomic: sharing was on when the running batch started, and still is
	done:       sync.Sema,
	dir:        string,
	endpoint:   string,
	install:    [36]u8,
}

@(private = "file")
crash_check :: proc() -> (started: bool) {
	dir := crash_dir(diri_data_dir(context.temp_allocator))
	if g_crash.busy || !os.exists(dir) do return false
	if !analytics_may_send() {
		crash_set_aside(dir)
		return false
	}
	if len(crash_pending(dir)) == 0 do return false
	if len(g_crash.dir) == 0 {
		g_crash.dir = strings.clone(dir)
		g_crash.endpoint = strings.clone(g_analytics.endpoint)
	}
	g_crash.install = g_analytics.store.install
	g_crash.busy = true
	sync.atomic_store(&g_crash.allowed, true)
	diri_os_dispatch_async_bg(crash_send_work, crash_send_done, nil)
	return true
}

@(private = "file")
crash_send_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	lock := diri_crash_lock(strings.clone_to_cstring(fmt.tprintf("%s/lock", g_crash.dir), context.temp_allocator))
	if lock >= 0 {
		crash_send_pending(g_crash.dir, now_unix_ms(), string(g_crash.install[:]), crash_post)
		diri_fd_close(lock)
	}
	sync.sema_post(&g_crash.done)
}

@(private = "file")
crash_send_done :: proc "c" (_: rawptr) {
	g_crash.busy = false
}

@(private = "file")
crash_post :: proc(body: string) -> i32 {
	if !sync.atomic_load(&g_crash.allowed) do return 0
	url := strings.clone_to_cstring(fmt.tprintf("%s/v1/ingest", strings.trim_right(g_crash.endpoint, "/")), context.temp_allocator)
	headers := strings.clone_to_cstring(fmt.tprintf("Content-Type: application/x-ndjson\nX-Diri-Install: %s", string(g_crash.install[:])), context.temp_allocator)
	b := transmute([]u8)body
	resp: [256]u8
	return diri_http_post_json(url, nil, headers, raw_data(b), i32(len(b)), raw_data(resp[:]), i32(len(resp)))
}

// Sends each distinct stack once, with how often it happened, up to the day's limit. What is over
// the limit, or the same as something already sent today, waits for another day.
crash_send_pending :: proc(dir: string, now_ms: i64, install: string, post: proc(body: string) -> i32) {
	ledger_path := fmt.tprintf("%s/sent-today", dir)
	sent := crash_ledger_read(ledger_path, analytics_day_of(now_ms))
	names := crash_pending(dir)
	reports := make([]Crash_Report, len(names), context.temp_allocator)
	for n, i in names {
		data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s", dir, n), context.temp_allocator)
		ok := err == nil && len(data) <= CRASH_MAX_FILE
		if ok do reports[i], ok = crash_parse(string(data))
		if !ok do crash_retire(dir, n, "kept") // cut short before it said anything
	}
	for &r, i in reports {
		if !r.ok || r.folded do continue
		key := crash_stack_key(&r)
		if slice.contains(sent[:], key) do continue
		if len(sent) >= CRASH_MAX_PER_DAY do return
		r.count, r.last_ms = 1, r.time_ms
		for &o in reports[i + 1:] {
			if !o.ok || o.folded || crash_stack_key(&o) != key do continue
			o.folded = true
			r.count += 1
			r.last_ms = max(r.last_ms, o.time_ms)
		}
		st := post(crash_build_batch(&r, install, now_ms, context.temp_allocator))
		// 1.0's contract: 2xx accepted; 400/413/422 never will be; anything else is tried again later.
		done := st >= 200 && st < 300
		if !done && st != 400 && st != 413 && st != 422 do return
		for &o, j in reports {
			if j == i || (o.folded && o.ok && crash_stack_key(&o) == key) do crash_retire(dir, names[j], done ? "sent" : "kept")
		}
		append(&sent, key)
		crash_ledger_write(ledger_path, analytics_day_of(now_ms), sent[:])
	}
}

// ── Files ────────────────────────────────────────────────────────────────────
// <ms>-<pid>.crash: waiting. .sent: sent. .kept: never to be sent.

@(private = "file")
crash_names :: proc(dir: string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return out
	for e in entries {
		for ext in ([3]string{".crash", ".sent", ".kept"}) {
			if strings.has_suffix(e.name, ext) do append(&out, e.name)
		}
	}
	slice.sort(out[:]) // names start with the time: oldest first
	return out
}

crash_pending :: proc(dir: string) -> []string {
	all := crash_names(dir)
	n := 0
	for name in all {
		if !strings.has_suffix(name, ".crash") do continue
		all[n] = name
		n += 1
	}
	return all[:n]
}

@(private = "file")
crash_retire :: proc(dir, name, ext: string) {
	stem := strings.trim_suffix(name, ".crash")
	_ = os.rename(fmt.tprintf("%s/%s", dir, name), fmt.tprintf("%s/%s.%s", dir, stem, ext))
}

crash_set_aside :: proc(dir: string) {
	if !os.exists(dir) do return
	for n in crash_pending(dir) do crash_retire(dir, n, "kept")
}

crash_prune :: proc(dir: string) {
	names := crash_names(dir)
	for i in 0 ..< len(names) - CRASH_KEEP_FILES do _ = os.remove(fmt.tprintf("%s/%s", dir, names[i]))
}

// The app crashed moments ago, moments after starting.
@(private = "file")
crash_at_startup :: proc(dir: string, now_ms: i64) -> bool {
	names := crash_pending(dir)
	for i := len(names) - 1; i >= 0; i -= 1 {
		data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s", dir, names[i]), context.temp_allocator)
		if err != nil do continue
		r, ok := crash_parse(string(data))
		if !ok || r.kind != "app" || r.hang do continue
		return now_ms - r.time_ms < 10 * 60 * 1000 && r.time_ms - r.start_ms < CRASH_STARTUP_MS
	}
	return false
}

@(private = "file")
crash_ledger_read :: proc(path: string, today: i64) -> [dynamic]u64 {
	out := make([dynamic]u64, context.temp_allocator)
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return out
	for line, i in strings.split_lines(string(data), context.temp_allocator) {
		if i == 0 {
			if day, ok := strconv.parse_i64(line); !ok || day != today do return out
			continue
		}
		if key, ok := strconv.parse_u64_of_base(line, 16); ok do append(&out, key)
	}
	return out
}

@(private = "file")
crash_ledger_write :: proc(path: string, today: i64, keys: []u64) {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%d\n", today)
	for k in keys do fmt.sbprintf(&b, "%x\n", k)
	_ = os.write_entire_file(path, b.buf[:])
}

// ── A report (pure) ──────────────────────────────────────────────────────────

Crash_Image :: struct {
	base, size: u64,
	uuid, name: string,
}

Crash_Frame :: struct {
	addr: u64,
}

Crash_Stack :: struct {
	main:   bool,
	frames: [dynamic]Crash_Frame,
	skip:   int, // frames left out of the middle of a very deep stack
}

Crash_Report :: struct {
	ok, folded:         bool,
	hang:               bool,
	kind:               string,
	pid, time_ms:       i64,
	start_ms, hang_ms:  i64,
	version, build, os: string,
	arch:               string,
	screen:             Crash_Screen,
	signal:             int,
	near_null:          bool,
	location, reason:   string,
	exception:          string,
	thrown:             [dynamic]Crash_Frame,
	crashed:            Crash_Stack,
	others:             [dynamic]Crash_Stack,
	thread_count:       int,
	images:             [dynamic]Crash_Image,
	count:              int,
	last_ms:            i64,
}

// Reads what crash_capture.m wrote. A file cut short (the process died while writing) is still a
// report as long as it has the crashed thread's first frame. Everything lives in `data` and the
// temp allocator.
crash_parse :: proc(data: string) -> (r: Crash_Report, ok: bool) {
	if !strings.has_prefix(data, "diri-crash 1\n") do return
	context.allocator = context.temp_allocator
	cur: ^Crash_Stack
	it := data
	for line in strings.split_lines_iterator(&it) {
		sp := strings.index_byte(line, ' ')
		key := sp < 0 ? line : line[:sp]
		val := sp < 0 ? "" : line[sp + 1:]
		num, _ := strconv.parse_i64(val)
		switch key {
		case "what":      r.hang = val == "hang"
		case "kind":      r.kind = val == "daemon" || val == "mcp" ? val : "app"
		case "pid":       r.pid = num
		case "time":      r.time_ms = num
		case "start":     r.start_ms = num
		case "hang_ms":   r.hang_ms = num
		case "version":   r.version = val
		case "build":     r.build = val
		case "os":        r.os = val
		case "arch":      r.arch = val
		case "screen":    if num > 0 && num <= i64(max(Crash_Screen)) do r.screen = Crash_Screen(num)
		case "signal":    r.signal = int(num)
		case "near_null": r.near_null = true
		case "loc":
			if i := strings.index_byte(val, ' '); i > 0 do r.location, r.reason = val[:i], val[i + 1:]
		case "exception": r.exception = val
		case "thread":
			if strings.has_prefix(val, "crashed") || strings.has_prefix(val, "hung") {
				cur = &r.crashed
			} else {
				append(&r.others, Crash_Stack{})
				cur = &r.others[len(r.others) - 1]
			}
			cur.main = strings.has_suffix(val, "main")
		case "threads":   r.thread_count = int(num)
		case "skip":      if cur != nil do cur.skip = int(num)
		case "f", "x":
			addr, aok := strconv.parse_u64_of_base(val, 16)
			if !aok do continue
			if key == "x" {
				append(&r.thrown, Crash_Frame{addr})
			} else if cur != nil {
				append(&cur.frames, Crash_Frame{addr})
			}
		case "image":
			f := strings.fields(val)
			if len(f) < 4 do continue
			im := Crash_Image{uuid = f[2], name = strings.join(f[3:], " ")}
			im.base, _ = strconv.parse_u64_of_base(f[0], 16)
			im.size, _ = strconv.parse_u64_of_base(f[1], 16)
			append(&r.images, im)
		}
	}
	r.ok = len(r.crashed.frames) > 0 && r.time_ms > 0
	return r, r.ok
}

@(private = "file")
crash_image_of :: proc(r: ^Crash_Report, f: Crash_Frame, first: bool) -> int {
	a := first || f.addr == 0 ? f.addr : f.addr - 1 // a return address may be one past its image
	for im, i in r.images do if a >= im.base && a < im.base + im.size do return i
	return -1
}

// Diri's own code is "diri-odin+0x1a2b": the offset into the build its UUID names. System code is
// "AppKit!-[NSApplication run]+480" when this Mac still has that library, else image and offset.
crash_frame_text :: proc(r: ^Crash_Report, f: Crash_Frame, first: bool) -> string {
	i := crash_image_of(r, f, first)
	if i < 0 do return f.addr < 65536 ? "0x0" : "unknown"
	im := r.images[i]
	off := f.addr - im.base
	if i > 0 && im.name != "other" {
		buf: [128]u8
		n := diri_crash_system_symbol(strings.clone_to_cstring(im.uuid, context.temp_allocator), strings.clone_to_cstring(im.name, context.temp_allocator), off, raw_data(buf[:]), i32(len(buf)))
		if n > 0 do return fmt.tprintf("%s!%s", im.name, string(buf[:n]))
	}
	return fmt.tprintf("%s+0x%x", im.name, off)
}

// The innermost frame of Diri's own code: where it was thrown for an exception, else where it died.
@(private = "file")
crash_own_frame :: proc(r: ^Crash_Report) -> string {
	for list in ([2][]Crash_Frame{r.thrown[:], r.crashed.frames[:]}) {
		for f, i in list {
			if crash_image_of(r, f, i == 0) == 0 do return crash_frame_text(r, f, i == 0)
		}
	}
	return crash_frame_text(r, r.crashed.frames[0], true)
}

// What diri-debug groups by: the failed check's line, which survives a rebuild, or the innermost
// own frame with the build it belongs to.
crash_signature :: proc(r: ^Crash_Report) -> string {
	if len(r.location) > 0 do return fmt.tprintf("%s %s", r.location, r.reason)
	own := crash_own_frame(r)
	build := len(r.images) > 0 && strings.has_prefix(own, "diri-odin+") ? fmt.tprintf("@%s", r.images[0].uuid[:min(8, len(r.images[0].uuid))]) : ""
	if len(r.exception) > 0 do return fmt.tprintf("%s %s%s", r.exception, own, build)
	return fmt.tprintf("%s%s", own, build)
}

// Same process kind, same build, same place: the same crash.
crash_stack_key :: proc(r: ^Crash_Report) -> u64 {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%v %s %d %s ", r.hang, r.kind, r.signal, r.location)
	if len(r.images) > 0 do strings.write_string(&b, r.images[0].uuid)
	n := 0
	for f, i in r.crashed.frames {
		im := crash_image_of(r, f, i == 0)
		if im < 0 do continue
		fmt.sbprintf(&b, " %s+%x", r.images[im].name, f.addr - r.images[im].base)
		n += 1
		if n == 16 do break
	}
	return hash.fnv64a(b.buf[:])
}

crash_signal_name :: proc(sig: int) -> string {
	switch sig {
	case 4:  return "SIGILL"
	case 5:  return "SIGTRAP"
	case 6:  return "SIGABRT"
	case 8:  return "SIGFPE"
	case 10: return "SIGBUS"
	case 11: return "SIGSEGV"
	case 12: return "SIGSYS"
	}
	return "unknown"
}

@(private = "file")
crash_write_frames :: proc(b: ^strings.Builder, r: ^Crash_Report, frames: []Crash_Frame, skip: int, returns_only := false) {
	strings.write_byte(b, '[')
	for f, i in frames {
		if i > 0 do strings.write_byte(b, ',')
		if skip > 0 && i == len(frames) - 16 do fmt.sbprintf(b, "\"... %d more\",", skip)
		json_write_str(b, crash_frame_text(r, f, i == 0 && !returns_only))
	}
	strings.write_byte(b, ']')
}

// The `f` object. The Worker's index keeps the first 2 KiB, so what identifies a crash goes first.
@(private = "file")
crash_write_fields :: proc(b: ^strings.Builder, r: ^Crash_Report, with_threads: bool) {
	str :: proc(b: ^strings.Builder, key, val: string) {
		if len(val) == 0 do return
		fmt.sbprintf(b, "\"%s\":", key)
		json_write_str(b, val)
		strings.write_byte(b, ',')
	}
	sig := crash_signature(r)
	if r.hang {
		str(b, "code", sig[:min(len(sig), 96)]) // the Worker groups ui.stall by `code`
		fmt.sbprintf(b, "\"ms\":%d,\"ongoing\":true,", r.hang_ms)
	} else {
		str(b, "signature", sig)
		str(b, "signal", crash_signal_name(r.signal))
		str(b, "location", r.location)
		str(b, "reason", r.reason)
		str(b, "objc_exception", r.exception)
		if r.near_null do strings.write_string(b, "\"null_pointer\":true,")
	}
	fmt.sbprintf(b, "\"process\":\"diri-odin\",\"role\":\"%s\",", r.kind)
	if r.kind == "app" do str(b, "surface", CRASH_SCREEN_NAMES[r.screen])
	fmt.sbprintf(b, "\"uptime_s\":%d,\"count\":%d,", max(0, (r.time_ms - r.start_ms) / 1000), r.count)
	if r.count > 1 do fmt.sbprintf(b, "\"last_t\":%d,", r.last_ms)
	str(b, "app_version", r.version)
	str(b, "build", r.build)
	if len(r.images) > 0 do str(b, "uuid", r.images[0].uuid)
	fmt.sbprintf(b, "\"incident_id\":\"%d-%d\",\"main_thread\":%v,", r.time_ms, r.pid, r.crashed.main)
	strings.write_string(b, r.hang ? "\"stack\":" : "\"frames\":")
	crash_write_frames(b, r, r.crashed.frames[:], r.crashed.skip)
	if len(r.thrown) > 0 {
		strings.write_string(b, ",\"exception_frames\":")
		crash_write_frames(b, r, r.thrown[:], 0, true)
	}
	if !with_threads do return
	if len(r.others) > 0 {
		fmt.sbprintf(b, ",\"thread_count\":%d,\"threads\":[", r.thread_count)
		for &s, i in r.others {
			if i > 0 do strings.write_byte(b, ',')
			crash_write_frames(b, r, s.frames[:], 0)
		}
		strings.write_byte(b, ']')
	}
	strings.write_string(b, ",\"images\":[")
	for im, i in r.images {
		if i > 0 do strings.write_byte(b, ',')
		json_write_str(b, fmt.tprintf("%s %s", im.name, im.uuid))
	}
	strings.write_byte(b, ']')
}

// One batch with one incident: the header names the build that crashed, not the one sending.
crash_build_batch :: proc(r: ^Crash_Report, install: string, now_ms: i64, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	sbuf: [10]u8
	strings.write_string(&b, "{\"v\":1,\"type\":\"batch\",\"install\":")
	json_write_str(&b, install)
	strings.write_string(&b, ",\"support_id\":")
	json_write_str(&b, analytics_support_id(install, sbuf[:]))
	strings.write_string(&b, ",\"app\":\"odin\"")
	for kv in ([4][2]string{{"app_version", r.version}, {"build", r.build}, {"os_version", r.os}, {"arch", r.arch}}) {
		if len(kv[1]) == 0 do continue
		fmt.sbprintf(&b, ",\"%s\":", kv[0])
		json_write_str(&b, kv[1])
	}
	fmt.sbprintf(&b, ",\"channel\":\"odin\",\"os\":\"" + OS_NAME + "\",\"sent_at\":%d,\"lines\":1}}\n", now_ms)
	fmt.sbprintf(&b, "{{\"t\":%d,\"seq\":1,\"p\":\"%s\",\"pid\":%d,\"k\":\"%s\",\"s\":\"incident\",\"f\":{{", r.time_ms, r.kind, r.pid, r.hang ? "ui.stall" : "crash.report")
	mark := len(b.buf)
	crash_write_fields(&b, r, true)
	if len(b.buf) - mark > CRASH_MAX_RECORD {
		resize(&b.buf, mark)
		crash_write_fields(&b, r, false)
	}
	strings.write_string(&b, "}}\n")
	return strings.to_string(b)
}

// ── Crashing on purpose: `diri-odin --crash-test <how>` (scripts/crash_e2e.py) ────────────────

// Needs DIRI_CRASH_TEST=1. The app and the daemon take the same names from that run's
// DIRI_CRASH_TEST_HOW once they are up.
crash_test_main :: proc(how: string) -> int {
	if os.get_env("DIRI_CRASH_TEST", context.temp_allocator) != "1" do return 2
	crash_arm(diri_ensure_data_dir(), "app")
	crash_test(how)
	return 0
}

crash_test_from_env :: proc(role: string) {
	if os.get_env("DIRI_CRASH_TEST", context.temp_allocator) != "1" do return
	how := os.get_env("DIRI_CRASH_TEST_HOW", context.temp_allocator) // "daemon:null"
	if strings.has_prefix(how, role) && len(how) > len(role) do crash_test(how[len(role) + 1:])
}

@(private = "file")
crash_test :: proc(how: string) {
	crash_test_null :: #force_no_inline proc(p: ^int) { intrinsics.volatile_store(p, 7) }
	crash_test_bounds :: #force_no_inline proc(a: []int, i: int) -> int { return a[i] }
	crash_test_bounds_contextless :: #force_no_inline proc "contextless" (a: []int, i: int) -> int { return a[i] }
	crash_test_slice :: #force_no_inline proc(a: []int, i: int) -> []int { return a[i:] }
	crash_test_assert :: #force_no_inline proc(ok: bool) { assert(ok, "secret text that must never be recorded") }
	crash_test_type :: #force_no_inline proc(v: any) -> int { return v.(int) }
	n := len(os.args) + 40 // not a constant
	a := []int{1, 2, 3}
	switch how {
	case "null":                crash_test_null((^int)(uintptr(len(os.get_env("DIRI_CRASH_TEST_NIL", context.temp_allocator))))) // always unset
	case "bounds":              fmt.eprintln(crash_test_bounds(a, n))
	case "bounds-contextless":  fmt.eprintln(crash_test_bounds_contextless(a, n))
	case "slice":               fmt.eprintln(crash_test_slice(a, n))
	case "assert":              crash_test_assert(n < 0)
	case "panic":               panic("secret text that must never be recorded")
	case "type":                fmt.eprintln(crash_test_type("secret"))
	case "hang":                time.sleep(time.Duration(8) * time.Second)
	case "picker": // a file picker left open: not a hang (Linux, with a stand-in zenity)
		buf: [512]u8
		_ = diri_os_pick_folder(raw_data(buf[:]), i32(len(buf)))
	case "exit":                os.exit(0)
	case:                       diri_crash_test(strings.clone_to_cstring(how, context.temp_allocator))
	}
}

// ── Tests (real crashes, end to end: scripts/crash_e2e.py) ───────────────────

@(private = "file") CRASH_T_INSTALL :: "0a40e747-fa0c-4e9a-b755-c195ab079cda"
@(private = "file") CRASH_T_NOW     :: i64(1_790_581_979_447)

// `at` is the crashed frame's offset in our own code.
@(private = "file")
crash_t_file :: proc(time_ms: i64, at: int, extra := "", kind := "app") -> string {
	return fmt.tprintf(
		"diri-crash 1\nwhat crash\nkind %s\npid 42\ntime %d\nstart %d\nversion 2.0.0\nbuild 200\nos 27.0.1\narch aarch64\nscreen 2\n" +
		"image 100000000 400000 AAAAAAAA-0000-0000-0000-000000000000 diri-odin\nimage 200000000 100000 BBBBBBBB-0000-0000-0000-000000000000 NoSuchLib\n" +
		"signal 11\n%sthread crashed main\nf %x\nf 100000200\nf 200000010\nthread 1\nf 200000020\nthreads 2\nimages 2\nend\n",
		kind, time_ms, time_ms - 65_000, extra, 0x100000000 + at)
}

@(private = "file")
Crash_T_Post :: struct {
	status: i32,
	n:      int,
	last:   string,
}

@(private = "file", thread_local)
crash_t: Crash_T_Post

@(private = "file")
crash_t_post :: proc(body: string) -> i32 {
	crash_t.n += 1
	crash_t.last = body
	return crash_t.status
}

@(private = "file")
crash_t_dir :: proc(name: string) -> string {
	dir := fmt.tprintf(TEST_TMP + "/diri-crash-t-%d-%s", os.get_pid(), name)
	os.remove_all(dir)
	os.make_directory(dir)
	crash_t = {status = 202}
	return dir
}

@(private = "file")
crash_t_put :: proc(dir: string, time_ms: i64, text: string) {
	_ = os.write_entire_file(fmt.tprintf("%s/%d-42.crash", dir, time_ms), transmute([]u8)text)
}

@(private = "file")
crash_t_count :: proc(dir, ext: string) -> (n: int) {
	for name in crash_names(dir) do if strings.has_suffix(name, ext) do n += 1
	return
}

@(test)
test_crash_parse_and_batch :: proc(t: ^testing.T) {
	r, ok := crash_parse(crash_t_file(CRASH_T_NOW, 0x1234))
	testing.expect(t, ok && r.crashed.main)
	testing.expect_value(t, r.screen, Crash_Screen.Chat)
	testing.expect_value(t, len(r.crashed.frames), 3)
	testing.expect_value(t, len(r.others), 1)
	testing.expect_value(t, crash_signature(&r), "diri-odin+0x1234@AAAAAAAA")
	r.count = 2
	b := crash_build_batch(&r, CRASH_T_INSTALL, CRASH_T_NOW, context.temp_allocator)
	want := []string{
		`{"v":1,"type":"batch","install":"0a40e747-fa0c-4e9a-b755-c195ab079cda","support_id":"D-`,
		`"app_version":"2.0.0","build":"200","os_version":"27.0.1","arch":"aarch64"`,
		`"p":"app","pid":42,"k":"crash.report","s":"incident","f":{"signature":"diri-odin+0x1234@AAAAAAAA","signal":"SIGSEGV"`,
		`"surface":"chat","uptime_s":65,"count":2`,
		`"frames":["diri-odin+0x1234","diri-odin+0x200","NoSuchLib+0x10"]`,
		`"threads":[["NoSuchLib+0x20"]]`,
	}
	for w in want do testing.expectf(t, strings.contains(b, w), "missing %s in %s", w, b)
	testing.expect_value(t, strings.count(b, "\n"), 2)

	// A failed check is named by its line, whatever the build; a hang is a ui.stall with a code.
	r, _ = crash_parse(crash_t_file(CRASH_T_NOW, 0x1234, "loc main.odin:12 bounds_check\n"))
	testing.expect_value(t, crash_signature(&r), "main.odin:12 bounds_check")
	h, hok := crash_parse("diri-crash 1\nwhat hang\nkind app\npid 1\ntime 9000\nstart 1000\nhang_ms 4000\nthread hung main\nf 10\n")
	testing.expect(t, hok && h.hang)
	hb := crash_build_batch(&h, CRASH_T_INSTALL, CRASH_T_NOW, context.temp_allocator)
	testing.expect(t, strings.contains(hb, `"k":"ui.stall"`) && strings.contains(hb, `"code":`) && strings.contains(hb, `"ms":4000`))
}

@(test)
test_crash_parse_cut_short :: proc(t: ^testing.T) {
	// The process can die at any byte of its own report: never a fault here, and a report exactly
	// when the crashed thread got its first frame.
	whole := crash_t_file(CRASH_T_NOW, 0x1234)
	first := strings.index(whole, "\nf ") + 4
	for n in 0 ..= len(whole) {
		r, ok := crash_parse(whole[:n])
		testing.expectf(t, ok == (n >= first), "cut at %d", n)
		if ok do _ = crash_build_batch(&r, CRASH_T_INSTALL, CRASH_T_NOW, context.temp_allocator)
		free_all(context.temp_allocator)
		whole = crash_t_file(CRASH_T_NOW, 0x1234)
	}
	_, ok := crash_parse("something else\nf 1\n")
	testing.expect(t, !ok)
}

@(test)
test_crash_fold_and_daily_limit :: proc(t: ^testing.T) {
	dir := crash_t_dir("fold")
	defer os.remove_all(dir)
	for i in 0 ..< 3 do crash_t_put(dir, CRASH_T_NOW + i64(i), crash_t_file(CRASH_T_NOW + i64(i), 0x1234))
	crash_send_pending(dir, CRASH_T_NOW, CRASH_T_INSTALL, crash_t_post)
	testing.expect_value(t, crash_t.n, 1)
	testing.expect(t, strings.contains(crash_t.last, `"count":3`))
	testing.expect_value(t, crash_t_count(dir, ".sent"), 3)
	// The same one again today waits; tomorrow it goes.
	crash_t_put(dir, CRASH_T_NOW + 9, crash_t_file(CRASH_T_NOW + 9, 0x1234))
	crash_send_pending(dir, CRASH_T_NOW, CRASH_T_INSTALL, crash_t_post)
	testing.expect_value(t, crash_t.n, 1)
	crash_send_pending(dir, CRASH_T_NOW + 86_400_000, CRASH_T_INSTALL, crash_t_post)
	testing.expect_value(t, crash_t.n, 2)

	dir2 := crash_t_dir("limit")
	defer os.remove_all(dir2)
	for i in 0 ..< 14 do crash_t_put(dir2, CRASH_T_NOW + i64(i), crash_t_file(CRASH_T_NOW + i64(i), 0x1000 + i))
	crash_send_pending(dir2, CRASH_T_NOW, CRASH_T_INSTALL, crash_t_post)
	testing.expect_value(t, crash_t.n, CRASH_MAX_PER_DAY)
	testing.expect_value(t, crash_t_count(dir2, ".crash"), 14 - CRASH_MAX_PER_DAY)
}

@(test)
test_crash_refused_unavailable_and_set_aside :: proc(t: ^testing.T) {
	dir := crash_t_dir("refused")
	defer os.remove_all(dir)
	crash_t_put(dir, CRASH_T_NOW, crash_t_file(CRASH_T_NOW, 0x1234))
	for st in ([]i32{0, 500, 503, 429}) {
		crash_t.status = st
		crash_send_pending(dir, CRASH_T_NOW, CRASH_T_INSTALL, crash_t_post)
		testing.expectf(t, crash_t_count(dir, ".crash") == 1, "%d is tried again", st)
	}
	crash_t.status = 422
	crash_send_pending(dir, CRASH_T_NOW, CRASH_T_INSTALL, crash_t_post)
	testing.expect_value(t, crash_t_count(dir, ".kept"), 1)

	// Sharing off: set aside, and no later send finds it.
	crash_t_put(dir, CRASH_T_NOW + 5, crash_t_file(CRASH_T_NOW + 5, 0x4321))
	crash_set_aside(dir)
	crash_t = {status = 202}
	crash_send_pending(dir, CRASH_T_NOW + 86_400_000, CRASH_T_INSTALL, crash_t_post)
	testing.expect_value(t, crash_t.n, 0)
	testing.expect_value(t, crash_t_count(dir, ".kept"), 2)
}

@(test)
test_crash_prune_keeps_newest :: proc(t: ^testing.T) {
	dir := crash_t_dir("prune")
	defer os.remove_all(dir)
	for i in 0 ..< CRASH_KEEP_FILES + 6 do crash_t_put(dir, CRASH_T_NOW + i64(i), "x")
	crash_prune(dir)
	names := crash_names(dir)
	testing.expect_value(t, len(names), CRASH_KEEP_FILES)
	testing.expect_value(t, names[0], fmt.tprintf("%d-42.crash", CRASH_T_NOW + 6))
}

@(test)
test_crash_sharing_copy_fits_its_tooltip :: proc(t: ^testing.T) {
	for l in Locale do testing.expect(t, len(tr(l, .Tip_Share_Usage)) <= len(g_tip.text))
}
