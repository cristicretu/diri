package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
part_test_state :: proc(s: ^Store_State, words: int) {
	store_state_init(s)
	for id, i in ([]string{"t-parent", "t-child", "t-other"}) {
		th := Store_Thread{id = strings.clone(id), title = strings.clone(id), parent_id = strings.clone(i == 1 ? "t-parent" : ""), cwd = strings.clone("/tmp"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1, live_from = -1, running = i == 1}
		for k in 0 ..< 30 { // the newest reply is still empty, the one before it isn't among the last two
			txt := k == 29 ? "" : fmt.tprintf("%s message %d %s", id, k, strings.repeat("word ", words, context.temp_allocator))
			append(&th.messages, Store_Message{from_user = k % 2 == 0, model_id = strings.clone("claude-opus-5-5"), text = strings.clone(txt), jid = fmt.aprintf("j%d", k)})
		}
		append(&s.threads, th)
	}
}

@(test)
test_state_part_line_reads_back :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	line := state_part_line({"t-1", `odd "id"`}, 10, true)
	testing.expect_value(t, line, `{"op":"get_state","last":10,"reply":true,"only":["t-1","odd \"id\""]}`)
	testing.expect(t, strings.has_prefix(line, STATE_PART_START))
	testing.expect_value(t, state_part_line(nil, 0, false), `{"op":"get_state","last":0,"reply":false}`)
}

// An agent that waits hears when something happens in its chats, and nothing of the rest.
@(test)
test_state_part_tells_only_what_was_asked :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	d: Daemon
	part_test_state(&d.state, 4)
	sv: [2]posix.FD
	if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &sv) == .OK) do return
	fd := i32(sv[0])
	big: i32 = 1 << 20 // room for whatever is sent: one thread here writes and reads
	when ODIN_OS != .Windows do for x in sv {
		posix.setsockopt(x, posix.SOL_SOCKET, .SNDBUF, &big, size_of(big))
		posix.setsockopt(x, posix.SOL_SOCKET, .RCVBUF, &big, size_of(big))
	}
	append(&d.clients, Daemon_Client_Conn{fd = fd, waiting = true, came = time.tick_now()})
	defer {
		diri_fd_close(fd)
		diri_fd_close(i32(sv[1]))
		for &c in d.clients do delete(c.part)
		delete(d.clients)
		store_state_destroy(&d.state)
	}
	rx: [dynamic]u8
	defer delete(rx)
	// The states sent since the last call, and the newest.
	told :: proc(t: ^testing.T, d: ^Daemon, fd: i32, rx: ^[dynamic]u8) -> (n: int, last: string) {
		_ = daemon_send_line(d.clients[0].fd, `{"ev":"over"}`)
		for {
			l, ok := mcp_uds_read_line(fd, rx, 2000, context.temp_allocator)
			if !testing.expect(t, ok) || l == `{"ev":"over"}` do return
			testing.expectf(t, strings.has_prefix(l, `{"ev":"state"`), "only states: %s", l[:min(len(l), 80)])
			n += 1
			last = l
		}
	}
	ask := state_part_line({"t-child", "t-parent"}, 0, true)
	done, rest := daemon_greet_line(&d, fd, ask)
	testing.expect(t, !done && !rest, "no greeting before or after")
	daemon_handle_client_line(&d, fd, ask)
	n, l := told(t, &d, i32(sv[1]), &rx)
	testing.expect_value(t, n, 1)
	testing.expect(t, strings.contains(l, "t-child") && strings.contains(l, "t-parent") && !strings.contains(l, "t-other"), "the chats it named")
	testing.expect(t, strings.contains(l, `"msg_from":27`) && strings.contains(l, "message 27 ") && !strings.contains(l, "message 26 "), "back to the newest reply with words")

	child, parent, other := &d.state.threads[1], &d.state.threads[0], &d.state.threads[2]
	broadcast :: proc(d: ^Daemon) {
		daemon_broadcast_line(d, `{"ev":"delta"}`)
		daemon_broadcast_state(d)
	}
	delete(child.messages[29].text)
	child.messages[29].text = strings.clone("Half a rep")
	append(&other.messages, Store_Message{from_user = true, text = strings.clone("hello")})
	broadcast(&d)
	n, _ = told(t, &d, i32(sv[1]), &rx)
	testing.expect_value(t, n, 0) // words, and another chat

	append(&parent.queued, Queued_Message{id = strings.clone("q1"), prompt = strings.clone("stop"), model_id = strings.clone("claude-opus-5-5")})
	broadcast(&d)
	n, l = told(t, &d, i32(sv[1]), &rx)
	testing.expect(t, n == 1 && strings.contains(l, `"q1"`), "a message for the caller")

	child.running = false
	broadcast(&d)
	n, l = told(t, &d, i32(sv[1]), &rx)
	testing.expect(t, n == 1 && strings.contains(l, "Half a rep"), "finished")
	broadcast(&d)
	n, _ = told(t, &d, i32(sv[1]), &rx)
	testing.expect_value(t, n, 0)

	child.closed_bg = true
	broadcast(&d)
	n, l = told(t, &d, i32(sv[1]), &rx)
	testing.expect(t, n == 1 && !strings.contains(l, `"id":"t-child"`), "closed")
}

@(private = "file")
Part_Fake :: struct {
	d:     Daemon,
	lfd:   i32,
	old:   bool, // a daemon from before parts: the whole state, to every get_state
	stop:  bool, // atomic
	bytes: int, // the most it sent for one get_state
	starts: int, // atomic: how often it was asked to start an agent; it hangs up without an answer
}

@(private = "file")
part_fake_serve :: proc(f: ^Part_Fake) {
	context.allocator = runtime.default_allocator()
	for !sync.atomic_load(&f.stop) {
		fd := diri_uds_accept(f.lfd)
		if fd < 0 {
			time.sleep(time.Millisecond)
			continue
		}
		rx: [dynamic]u8
		hung_up := false
		for !sync.atomic_load(&f.stop) {
			line, ok := mcp_uds_read_line(fd, &rx, 1000, context.temp_allocator)
			if !ok do break
			v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
			obj, _ := v.(json.Object)
			switch json_obj_str(obj, "op", "") {
			case "get_state":
				sb := strings.builder_make(context.temp_allocator)
				strings.write_string(&sb, `{"ev":"state","state":`)
				p := State_Part{last = json_obj_int(obj, "last", 0), reply = json_obj_bool(obj, "reply", false)}
				ids := make([dynamic]string, context.temp_allocator)
				if arr, some := obj["only"].(json.Array); some {
					p.some = true
					for id in arr do append(&ids, string(id.(json.String) or_else ""))
				}
				p.only = ids[:]
				tail := State_Tail{part = &p}
				store_state_write_json(&sb, &f.d.state, true, for_clients = true, tail = f.old ? nil : &tail)
				strings.write_byte(&sb, '}')
				f.bytes = max(f.bytes, len(sb.buf))
				_ = daemon_send_line(fd, strings.to_string(sb))
			case "ping":
				_ = daemon_send_line(fd, `{"ev":"pong"}`)
			case "open_session", "tag_agent", "send":
				sync.atomic_add(&f.starts, 1)
				hung_up = true
			}
			if hung_up do break
		}
		delete(rx)
		diri_fd_close(fd)
		free_all(context.temp_allocator)
	}
}

// What a tool says is the same with a daemon that sends all of the state and one that sends a part.
@(test)
test_tools_say_the_same_from_a_part :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	calls := []string {
		`{"name":"diri_read_session","arguments":{"session_id":"t-child","last_n":2}}`,
		`{"name":"diri_read_session","arguments":{"session_id":"t-other","last_n":100}}`,
		`{"name":"diri_read_session","arguments":{"session_id":"t-gone"}}`,
		`{"name":"diri_list_sessions","arguments":{}}`,
		`{"name":"diri_wait_for_session","arguments":{"session_id":"t-child","timeout_s":0.3}}`,
		`{"name":"diri_wait_for_session","arguments":{"session_id":"t-other","timeout_s":3}}`,
		`{"name":"diri_close_session","arguments":{"session_id":"t-other"}}`,
	}
	said: [2][7]string
	bytes: [2]int
	for old in 0 ..< 2 {
		sock := fmt.tprintf("%s/diri-part-%d-%d.sock", strings.trim_right(base, "/"), old, diri_getpid())
		os.remove(sock)
		f := new(Part_Fake)
		part_test_state(&f.d.state, 400)
		f.old = old == 1
		f.lfd = diri_uds_listen(strings.clone_to_cstring(sock, context.temp_allocator))
		if !testing.expect(t, f.lfd >= 0, "fake daemon listens") do return
		th := thread.create_and_start_with_poly_data(f, part_fake_serve, init_context = runtime.default_context())
		srv := Mcp_Server{sock_path = sock, caller_session_id = "t-parent"}
		for call, i in calls {
			from := time.tick_now()
			said[old][i], _ = mcp_handle_jsonrpc_line(&srv, fmt.tprintf(`{{"jsonrpc":"2.0","id":7,"method":"tools/call","params":%s}}`, call), context.temp_allocator)
			if i == 6 do testing.expectf(t, time.tick_since(from) < 250 * time.Millisecond, "closing ends with the daemon's next answer, not with a timeout: %v", time.tick_since(from))
			if i == 0 do bytes[old], f.bytes = f.bytes, 0
		}
		sync.atomic_store(&f.stop, true)
		thread.join(th)
		thread.destroy(th)
		diri_fd_close(f.lfd)
		os.remove(sock)
		store_state_destroy(&f.d.state)
		free(f)
	}
	for i in 0 ..< len(calls) do testing.expect_value(t, said[0][i], said[1][i])
	testing.expect(t, strings.contains(said[0][0], `\"total_messages\":30`) && strings.contains(said[0][0], `\"index\":28`), said[0][0])
	testing.expect(t, strings.contains(said[0][0], `\"latest_response\":\"t-child message 27 `), "the reply before the empty one")
	testing.expectf(t, bytes[0] * 5 < bytes[1], "one chat asked for: %d of %d bytes", bytes[0], bytes[1])
}

// No answer means the agent may be running: asking again would start a second one on the same task.
@(test)
test_an_agent_is_asked_for_once :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	sock := fmt.tprintf("%s/diri-once-%d.sock", strings.trim_right(base, "/"), diri_getpid())
	os.remove(sock)
	f := new(Part_Fake)
	part_test_state(&f.d.state, 10)
	f.lfd = diri_uds_listen(strings.clone_to_cstring(sock, context.temp_allocator))
	if !testing.expect(t, f.lfd >= 0, "fake daemon listens") do return
	th := thread.create_and_start_with_poly_data(f, part_fake_serve, init_context = runtime.default_context())
	srv := Mcp_Server{sock_path = sock, caller_session_id = "t-parent"}
	calls := []string {
		`{"name":"diri_open_session","arguments":{"kind":"chat","model":"claude-opus-5-5","prompt":"fix the ledger","cwd":"/tmp"}}`,
		`{"name":"diri_tag_agent","arguments":{"agent":"claude-opus-5-5","prompt":"fix the ledger","cwd":"/tmp"}}`,
	}
	for call, i in calls {
		said, _ := mcp_handle_jsonrpc_line(&srv, fmt.tprintf(`{{"jsonrpc":"2.0","id":7,"method":"tools/call","params":%s}}`, call), context.temp_allocator)
		testing.expect_value(t, sync.atomic_load(&f.starts), i + 1)
		testing.expect(t, strings.contains(said, "may or may not have started") && strings.contains(said, `"isError":true`), said)
	}
	sync.atomic_store(&f.stop, true)
	thread.join(th)
	thread.destroy(th)
	diri_fd_close(f.lfd)
	os.remove(sock)
	store_state_destroy(&f.d.state)
	free(f)
}

// A tool running in the daemon's own process writes to its own socket, never to the queue of a client
// that has, or just had, the same number.
@(test)
test_only_the_loop_uses_the_client_queues :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	sv: [2]posix.FD
	if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &sv) == .OK) do return
	defer {diri_fd_close(i32(sv[0])); diri_fd_close(i32(sv[1]))}
	d: Daemon
	append(&d.clients, Daemon_Client_Conn{fd = i32(sv[0])})
	was, batch, loop := g_daemon_out, g_daemon_out_batch, g_daemon_out_loop
	g_daemon_out, g_daemon_out_batch, g_daemon_out_loop = &d, true, true // batch: the loop only queues
	defer {
		g_daemon_out, g_daemon_out_batch, g_daemon_out_loop = was, batch, loop
		delete(d.clients[0].tx)
		delete(d.clients)
	}
	th := thread.create_and_start_with_poly_data(i32(sv[0]), proc(fd: i32) {_ = daemon_send_line(fd, "tool")})
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, len(d.clients[0].tx), 0)
	_ = daemon_send_line(i32(sv[0]), "loop")
	testing.expect_value(t, string(d.clients[0].tx[:]), "loop\n")
	rx: [dynamic]u8
	defer delete(rx)
	l, _ := mcp_uds_read_line(i32(sv[1]), &rx, 500, context.temp_allocator)
	testing.expect_value(t, l, "tool")
}
