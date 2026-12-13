package cua

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

trace_test_dir :: proc(tag: string) -> string {
	return fmt.tprintf("%s/dct-%s-%d", cua_tmp_dir(), tag, os.get_pid())
}

trace_test_writer :: proc(dir: string) {
	trace_writer_close()
	g_tw.init = true
	heap := runtime.heap_allocator()
	g_tw.dir = strings.clone(dir, heap)
	g_tw.thread = strings.clone("t-fixture", heap)
	g_tw.agent = strings.clone("Claude", heap)
}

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
	time.sleep(3 * time.Millisecond)
	r, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","actions":[{"op":"fill","ref":1,"text":"SECRET-NOTE"}]}}}`)
	delete(r)
	lines := trace_test_lines(dir)
	testing.expect_value(t, len(lines), 1)
	if len(lines) < 1 do return
	testing.expect_value(t, ext_obj_str(lines[0], "backend"), "desktop")
	testing.expect(t, ph_of(lines[0], "ax") > 0, fmt.tprint(lines[0]["ph"]))
	testing.expect(t, ph_of(lines[0], "queue") >= 2)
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
	write(dir, day_ago(now, 14), 10)
	write(dir, day_ago(now, 13), 10)
	write(dir, day_ago(now, 3), 600)
	write(dir, day_ago(now, 2), 600)
	write(dir, today, 100)
	_ = os.write_entire_file(fmt.tprintf("%s/notes.txt", dir), transmute([]u8)string("keep"))

	budget := trace_prune(dir, today, TRACE_KEEP_DAYS, 1024, now)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 20)))))
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 14)))))
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 13)))))
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 3)))))
	testing.expect(t, os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 2)))))
	testing.expect(t, os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(today))))
	testing.expect(t, os.exists(fmt.tprintf("%s/notes.txt", dir)))
	testing.expect_value(t, budget, i64(1024 - 700))

	write(dir, day_ago(now, 13), 10)
	_ = trace_prune(dir, today, TRACE_KEEP_DAYS, TRACE_MAX_BYTES, now)
	testing.expect(t, os.exists(fmt.tprintf("%s/%s", dir, trace_day_name(day_ago(now, 13)))))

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
	when ODIN_OS == .Windows {
		testing.expect(t, avg_us < 500, fmt.tprintf("trace costs %.1f us per call", avg_us))
	} else {
		testing.expect(t, avg_us < 100, fmt.tprintf("trace costs %.1f us per call", avg_us))
	}
}
