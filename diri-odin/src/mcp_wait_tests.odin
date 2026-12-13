package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// An orchestrator waiting on its child with diri_wait_for_session can be talked to: a message
// for it ends the wait while the child goes on. Claude Code can't move an MCP call to the
// background (`background_tasks` answers `backgrounded: false`), so before this the person's
// message sat unread until the child finished.

@(private = "file")
Wait_Fake :: struct {
	lfd:    i32,
	frames: []string, // sent one after another, 150 ms apart, to the one client
	done:   bool,     // atomic: the wait returned
}

@(private = "file")
wait_frame :: proc(parent_msgs, parent_queued: string, child_running: bool) -> string {
	return fmt.aprintf(
		`{{"ev":"state","state":{{"version":1,"prefs":{{}},"groups":[{{"name":"p","path":"/tmp/p"}}],"threads":[` +
		`{{"id":"t-parent","parent_id":"","kind":"chat","group_idx":0,"title":"Orchestrator","cwd":"/tmp/p","model_id":"claude-opus-5-5","running":true,"messages":[%s],"queued":[%s]}},` +
		`{{"id":"t-child","parent_id":"t-parent","kind":"chat","group_idx":0,"title":"Child","cwd":"/tmp/p","model_id":"claude-opus-5-5","running":%v,"messages":[{{"from_user":true,"text":"Make a PR"}},{{"from_user":false,"text":"%s"}}]}}]}}}}` + "\n",
		parent_msgs, parent_queued, child_running, child_running ? "" : "PR opened",
	)
}

@(private = "file")
wait_fake_serve :: proc(f: ^Wait_Fake) {
	fd: i32 = -1
	for _ in 0 ..< 200 { // the listening socket doesn't block
		if fd = diri_uds_accept(f.lfd); fd >= 0 do break
		time.sleep(10 * time.Millisecond)
	}
	if fd < 0 do return
	for s in f.frames {
		_ = diri_fd_write_all(fd, raw_data(s), i32(len(s)))
		time.sleep(150 * time.Millisecond)
	}
	for i := 0; i < 300 && !sync.atomic_load(&f.done); i += 1 do time.sleep(10 * time.Millisecond) // stays open: only the wait ends it
	diri_fd_close(fd)
}

@(private = "file")
wait_run_fake :: proc(t: ^testing.T, name: string, frames: []string) -> (reply: string, took: time.Duration) {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	sock := fmt.tprintf("%s/diri-wait-%s-%d.sock", strings.trim_right(base, "/"), name, diri_getpid())
	os.remove(sock)
	f := new(Wait_Fake)
	defer free(f)
	f.lfd = diri_uds_listen(strings.clone_to_cstring(sock, context.temp_allocator))
	f.frames = frames
	defer { diri_fd_close(f.lfd); os.remove(sock) }
	if !testing.expect(t, f.lfd >= 0, "fake daemon listens") do return
	th := thread.create_and_start_with_poly_data(f, wait_fake_serve, init_context = runtime.default_context())
	defer { sync.atomic_store(&f.done, true); thread.join(th); thread.destroy(th) }

	srv := Mcp_Server{sock_path = sock, caller_session_id = "t-parent"}
	line := `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"diri_wait_for_session","arguments":{"session_id":"t-child","timeout_s":2.5,"poll_ms":50}}}`
	start := time.tick_now()
	reply, _ = mcp_handle_jsonrpc_line(&srv, line, context.temp_allocator)
	return reply, time.tick_since(start)
}

@(test)
test_wait_for_session_gives_way_to_a_message :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	first := `{"from_user":true,"jid":"j1","text":"Have a child make a PR"},{"from_user":false,"text":""}`
	sent := `{"from_user":true,"jid":"j1","text":"Have a child make a PR"},{"from_user":false,"text":""},{"from_user":true,"jid":"j2","text":"meanwhile, what's next?"},{"from_user":false,"text":""}`
	queued := `{"id":"q1","prompt":"meanwhile, what's next?","model_id":"claude-opus-5-5"}`

	{ // sent into the running turn
		a, b, c := wait_frame(first, "", true), wait_frame(first, "", true), wait_frame(sent, "", true)
		defer { delete(a); delete(b); delete(c) }
		reply, took := wait_run_fake(t, "sent", {a, b, c})
		testing.expect(t, strings.contains(reply, `\"new_message\":true`), reply)
		testing.expect(t, strings.contains(reply, `\"settled\":false`) && strings.contains(reply, `\"running\":true`), reply)
		testing.expect(t, strings.contains(reply, "answer the message"), reply)
		testing.expect(t, took < 2 * time.Second, "returned when the message came, not at the timeout")
	}
	{ // queued for the end of its turn
		a, b := wait_frame(first, "", true), wait_frame(first, queued, true)
		defer { delete(a); delete(b) }
		reply, took := wait_run_fake(t, "queued", {a, b})
		testing.expect(t, strings.contains(reply, `\"new_message\":true`) && strings.contains(reply, "end your turn"), reply)
		testing.expect(t, took < 2 * time.Second, "returned when the message was queued")
	}
	{ // a message queued before the wait began doesn't end it; the child finishing does
		a, b, c := wait_frame(first, queued, true), wait_frame(first, queued, true), wait_frame(first, queued, false)
		defer { delete(a); delete(b); delete(c) }
		reply, _ := wait_run_fake(t, "settled", {a, b, c})
		testing.expect(t, !strings.contains(reply, "new_message") && strings.contains(reply, `\"settled\":true`), reply)
		testing.expect(t, strings.contains(reply, "PR opened"), reply)
	}
	{ // nothing new: it waits to the timeout as before
		a, b := wait_frame(first, "", true), wait_frame(first, "", true)
		defer { delete(a); delete(b) }
		reply, took := wait_run_fake(t, "quiet", {a, b})
		testing.expect(t, !strings.contains(reply, "new_message") && strings.contains(reply, `\"timed_out\":true`), reply)
		testing.expect(t, took >= 2 * time.Second, "kept waiting")
	}
}
