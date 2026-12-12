package cua

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// Local computer-use trace (trace.odin): phases on fixture runs, redaction, rotation, cost.

@(private = "file")
trace_test_dir :: proc(tag: string) -> string {
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	return fmt.tprintf("%s/dct-%s-%d", len(tmp) > 0 ? tmp : "/tmp", tag, posix.getpid())
}

// Points this thread's writer at `dir` without touching the environment (tests run in parallel).
@(private = "file")
trace_test_writer :: proc(dir: string) {
	trace_writer_close()
	g_tw.init = true
	heap := runtime.heap_allocator()
	g_tw.dir = strings.clone(dir, heap)
	g_tw.thread = strings.clone("t-fixture", heap)
	g_tw.agent = strings.clone("Claude", heap)
}

@(private = "file")
trace_test_lines :: proc(dir: string) -> []json.Object {
	day := trace_local_day(time.to_unix_seconds(time.now()))
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s", dir, trace_day_name(day)), context.temp_allocator)
	if err != nil do return nil
	out := make([dynamic]json.Object, context.temp_allocator)
	s := string(data)
	for line in strings.split_lines_iterator(&s) {
		if len(line) == 0 do continue
		v, perr := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if perr != .None do continue
		append(&out, v.(json.Object))
	}
	return out[:]
}

@(private = "file")
ph_of :: proc(o: json.Object, name: string) -> f64 {
	ph, _ := o["ph"].(json.Object)
	return ext_obj_f64(ph, name)
}

@(test)
test_trace_origin_keeps_only_scheme_host_port :: proc(t: ^testing.T) {
	testing.expect_value(t, trace_origin("https://user:hunter2@Mail.Example.com:8443/inbox/42?token=abc#frag"), "https://mail.example.com:8443")
	testing.expect_value(t, trace_origin("cretu.dev/posts/secret"), "https://cretu.dev")
	testing.expect_value(t, trace_origin("localhost:5173/admin?k=1"), "http://localhost:5173")
	testing.expect_value(t, trace_origin("about:blank"), "about")
	testing.expect_value(t, trace_origin("data:text/html,<b>secret</b>"), "data")
	testing.expect_value(t, trace_origin("/Users/me/Documents/taxes.pdf"), "file")
	testing.expect_value(t, trace_origin(`https://evil.com"},"x":"y/`), "https://evil.com")
	testing.expect_value(t, trace_error_code("could not open https://bank.example/acct/99: net::ERR"), "open_failed")
	testing.expect_value(t, trace_error_code("tab tab:9 is gone; open the page again"), "tab_gone")
}

// A fake browser extension on the other end of g_ext's socket: answers every request after
// `delay_ms` with its own timing, and page text full of things that must never be logged.
@(private = "file")
Fake_Ext :: struct {
	fd:       posix.FD,
	delay_ms: int,
	n:        int,
}

@(private = "file")
fake_ext_run :: proc(f: ^Fake_Ext) {
	rx := make([dynamic]u8)
	defer delete(rx)
	tmp: [8192]u8
	for {
		payload, ok, bad := ext_frame_take(&rx)
		if bad do return
		if !ok {
			n := posix.read(f.fd, &tmp[0], len(tmp))
			if n <= 0 do return
			append(&rx, ..tmp[:n])
			continue
		}
		time.sleep(time.Duration(f.delay_ms) * time.Millisecond)
		f.n += 1
		reply := ""
		switch {
		case strings.contains(payload, `"op":"snapshot"`):
			reply = `{"id":1,"ok":true,"tab":5,"text":"Inbox SECRET-TITLE\nhttps://example.com/inbox/42?session=SECRET-QUERY\n@e1 textbox \"Password\" SECRET-PAGE-TEXT\nCookie: sid=SECRET-COOKIE","t":{"ext":25,"load":10,"script":6,"shot":0}}`
		case strings.contains(payload, `"op":"act"`):
			reply = `{"id":2,"ok":true,"tab":5,"executed":1,"ms":20,"text":"Inbox SECRET-TITLE\nhttps://example.com/inbox/43?session=SECRET-QUERY\nSaved","t":{"ext":30,"load":14,"script":9,"shot":0}}`
		case:
			reply = `{"id":3,"ok":false,"code":"no_tab","error":"tab 9 at https://example.com/SECRET-PATH is closed","t":{"ext":1}}`
		}
		_ = ext_send_frame(f.fd, reply)
	}
}

@(test)
test_trace_extension_fixture_phases_and_redaction :: proc(t: ^testing.T) {
	dir := trace_test_dir("ext")
	defer os.remove_all(dir)
	trace_test_writer(dir)
	defer trace_writer_close()

	fds: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &fds) == .OK)
	fx := new(Fake_Ext, context.temp_allocator)
	fx.fd = fds[1]
	fx.delay_ms = 40
	os.set_env("DIRI_CUA_BRIDGE_DIR", dir)
	defer os.unset_env("DIRI_CUA_BRIDGE_DIR")
	th := thread.create_and_start_with_poly_data(fx, fake_ext_run)
	append(&g_ext_pool.conns, Ext_Conn{fd = fds[0], open = true, browser = strings.clone("Helium"), tag = strings.clone("helium")})

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	ctx := Mcp_Context{reg = &reg, sm = &sm}

	r1, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cua_observe","arguments":{"surface":"tab:b5"}}}`)
	delete(r1)
	r2, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"tab:b5","actions":[{"op":"fill","ref":"e1","text":"SECRET-TYPED hunter2","submit":true}]}}}`)
	delete(r2)
	r3, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cua_observe","arguments":{"surface":"tab:b9","mode":"screenshot"}}}`)
	delete(r3)
	r4, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"SECRET-TOOL-NAME","arguments":{"url":"https://example.com/SECRET-ARG"}}}`)
	delete(r4)

	ext_disconnect()
	ab_shutdown() // frees the fixture tab's diff state (no browser was started)
	thread.join(th)
	thread.destroy(th)
	posix.close(fds[1])

	lines := trace_test_lines(dir)
	testing.expect_value(t, len(lines), 4)
	if len(lines) < 4 do return

	obs := lines[0]
	testing.expect_value(t, ext_obj_str(obs, "k"), "call")
	testing.expect_value(t, ext_obj_str(obs, "tool"), "cua_observe")
	testing.expect_value(t, ext_obj_str(obs, "backend"), "extension")
	testing.expect_value(t, ext_obj_str(obs, "thread"), "t-fixture")
	testing.expect_value(t, ext_obj_str(obs, "origin"), "https://example.com")
	testing.expect_value(t, ext_obj_int(obs, "step"), 1)
	// 40 ms round trip, of which the extension spent 25: 10 load, 6 script, 9 browser.
	testing.expect(t, abs(ph_of(obs, "load") - 10) < 0.01, fmt.tprint(obs["ph"]))
	testing.expect(t, abs(ph_of(obs, "script") - 6) < 0.01)
	testing.expect(t, abs(ph_of(obs, "browser") - 9) < 0.01)
	testing.expect(t, ph_of(obs, "nm") >= 14 && ph_of(obs, "nm") < 200, fmt.tprint(obs["ph"]))
	testing.expect(t, ext_obj_f64(obs, "ms") >= 40)
	testing.expect(t, ext_obj_int(obs, "resp_b") > 0 && ext_obj_int(obs, "tok") > 0 && ext_obj_int(obs, "req_b") > 0)
	ok1, _ := obs["ok"].(json.Boolean)
	testing.expect(t, ok1)

	act := lines[1]
	testing.expect_value(t, ext_obj_str(act, "tool"), "cua_act")
	testing.expect(t, abs(ph_of(act, "load") - 14) < 0.01)
	testing.expect_value(t, ext_obj_int(act, "step"), 2)
	testing.expect(t, ext_obj_f64(act, "gap_ms") >= 0)

	failed := lines[2]
	okf, _ := failed["ok"].(json.Boolean)
	testing.expect(t, !okf)
	testing.expect_value(t, ext_obj_str(failed, "err"), "no_tab")

	testing.expect_value(t, ext_obj_str(lines[3], "tool"), "unknown")
	testing.expect_value(t, ext_obj_str(lines[3], "err"), "unknown_tool")

	// Redaction: nothing the page, the person or the model wrote reaches the file.
	day := trace_local_day(time.to_unix_seconds(time.now()))
	path := fmt.tprintf("%s/%s", dir, trace_day_name(day))
	raw, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	for bad in ([?]string{"SECRET", "hunter2", "inbox", "session=", "Cookie", "Password", "/42", "?"}) {
		testing.expect(t, !strings.contains(string(raw), bad), fmt.tprintf("trace leaked %q", bad))
	}

	// Owner-only.
	st: posix.stat_t
	_ = posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st)
	when ODIN_OS == .Darwin {
		testing.expect_value(t, u32(transmute(u16)st.st_mode) & 0o777, u32(0o600))
		_ = posix.stat(strings.clone_to_cstring(dir, context.temp_allocator), &st)
		testing.expect_value(t, u32(transmute(u16)st.st_mode) & 0o777, u32(0o700))
	} else {
		testing.expect_value(t, transmute(u32)st.st_mode & 0o777, u32(0o600))
		_ = posix.stat(strings.clone_to_cstring(dir, context.temp_allocator), &st)
		testing.expect_value(t, transmute(u32)st.st_mode & 0o777, u32(0o700))
	}
}

@(test)
test_trace_desktop_fixture_phase_and_queue :: proc(t: ^testing.T) {
	dir := trace_test_dir("ax")
	defer os.remove_all(dir)
	trace_test_writer(dir)
	defer trace_writer_close()

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	nodes := [2]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable}, bounds = {0.1, 0.1, 0.4, 0.05}, label = "Comment", native_id = 7},
		{role = .Button, flags = {.Enabled}, bounds = {0.6, 0.1, 0.15, 0.05}, label = "Post", native_id = 8},
	}
	registry_add_mock(&reg, "mock:notes", .Mock_Surface, "Notes", "com.apple.Notes", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm}

	trace_mark_rx()
	time.sleep(3 * time.Millisecond) // the request waited behind another
	r, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","actions":[{"op":"fill","ref":1,"text":"SECRET-NOTE"}]}}}`)
	delete(r)
	lines := trace_test_lines(dir)
	testing.expect_value(t, len(lines), 1)
	if len(lines) < 1 do return
	testing.expect_value(t, ext_obj_str(lines[0], "backend"), "desktop")
	testing.expect(t, ph_of(lines[0], "ax") > 0, fmt.tprint(lines[0]["ph"]))
	testing.expect(t, ph_of(lines[0], "queue") >= 3)
}

@(test)
test_trace_rotation_keeps_14_days_and_50_mb :: proc(t: ^testing.T) {
	dir := trace_test_dir("rot")
	defer os.remove_all(dir)
	testing.expect(t, trace_ensure_dir(dir))
	now := time.to_unix_seconds(time.now())
	today := trace_local_day(now)
	write :: proc(dir: string, day: i32, size: int) {
		buf := make([]u8, size, context.temp_allocator)
		_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, trace_day_name(day)), buf)
	}
	day_ago :: proc(now: i64, n: int) -> i32 { return trace_local_day(now - i64(n) * 86400) }
	write(dir, day_ago(now, 20), 10)
	write(dir, day_ago(now, 14), 10) // 15th day back: gone
	write(dir, day_ago(now, 13), 10) // 14th day back: kept
	write(dir, day_ago(now, 3), 600)
	write(dir, day_ago(now, 2), 600)
	write(dir, today, 100)
	_ = os.write_entire_file(fmt.tprintf("%s/notes.txt", dir), transmute([]u8)string("keep"))

	// 14 days, 1 KB cap: the oldest big file goes too.
	budget := trace_prune(dir, today, TRACE_KEEP_DAYS, 1024, now)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 20)))))
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 14)))))
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 13)))))
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 3)))))
	testing.expect(t, os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 2)))))
	testing.expect(t, os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(today))))
	testing.expect(t, os.exists(fmt.tprintf("%s/notes.txt", dir)))
	testing.expect_value(t, budget, i64(1024 - 700))

	// With room, 14 days stay.
	write(dir, day_ago(now, 13), 10)
	_ = trace_prune(dir, today, TRACE_KEEP_DAYS, TRACE_MAX_BYTES, now)
	testing.expect(t, os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 13)))))

	// A day's file stops at the cap instead of growing past it.
	trace_test_writer(dir)
	defer trace_writer_close()
	trace_record(Tool_Trace{tool = "cua_open", backend = "headless", ms = 1})
	g_tw.budget = 10
	trace_record(Tool_Trace{tool = "cua_open", backend = "headless", ms = 2})
	data, _ := os.read_entire_file_from_path(fmt.tprintf("%s/%s", dir, trace_day_name(today)), context.temp_allocator)
	testing.expect_value(t, strings.count(string(data), "\n"), 1)
}

@(test)
test_trace_overhead_per_call :: proc(t: ^testing.T) {
	dir := trace_test_dir("ovh")
	defer os.remove_all(dir)
	trace_test_writer(dir)
	defer trace_writer_close()
	N :: 2000
	tr := Tool_Trace{tool = "cua_act", backend = "extension", origin = "https://example.com", ms = 123.4, bytes = 4096, req_bytes = 300, gap_ms = 1500}
	tr.phases[.Nm] = 3
	tr.phases[.Load] = 80
	tr.phases[.Script] = 20
	start := time.tick_now()
	for i in 0 ..< N {
		tr.step = i
		trace_record(tr)
	}
	avg_us := time.duration_microseconds(time.tick_since(start)) / N
	fmt.printf("trace overhead: %.2f us per call (%d calls)\n", avg_us, N)
	testing.expect(t, avg_us < 100, fmt.tprintf("trace costs %.1f us per call", avg_us))
}
