#+build !windows
package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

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
			reply = `{"id":2,"ok":true,"tab":5,"executed":1,"ms":20,"text":"Inbox SECRET-TITLE\nhttps://example.com/inbox/43?session=SECRET-QUERY\nSaved","t":{"ext":30,"load":14,"script":9,"shot":0,"wait":3,"input":2,"click":1}}`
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
	sync.mutex_lock(&g_ext_test_env_mu) // tests share these process-wide variables
	defer sync.mutex_unlock(&g_ext_test_env_mu)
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
	ab_shutdown()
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
	testing.expect(t, abs(ph_of(act, "wait") - 3) < 0.01, fmt.tprint(act["ph"]))
	testing.expect(t, abs(ph_of(act, "input") - 2) < 0.01)
	testing.expect(t, abs(ph_of(act, "click") - 1) < 0.01)
	testing.expect(t, abs(ph_of(act, "browser") - 1) < 0.01) // what no name covers
	testing.expect_value(t, ext_obj_int(act, "step"), 2)
	testing.expect(t, ext_obj_f64(act, "gap_ms") >= 0)

	failed := lines[2]
	okf, _ := failed["ok"].(json.Boolean)
	testing.expect(t, !okf)
	testing.expect_value(t, ext_obj_str(failed, "err"), "no_tab")

	testing.expect_value(t, ext_obj_str(lines[3], "tool"), "unknown")
	testing.expect_value(t, ext_obj_str(lines[3], "err"), "unknown_tool")

	day := trace_local_day(time.to_unix_seconds(time.now()))
	path := fmt.tprintf("%s/%s", dir, trace_day_name(day))
	raw, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	for bad in ([?]string{"SECRET", "hunter2", "inbox", "session=", "Cookie", "Password", "/42", "?"}) {
		testing.expect(t, !strings.contains(string(raw), bad), fmt.tprintf("trace leaked %q", bad))
	}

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
