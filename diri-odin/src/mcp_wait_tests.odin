package diri

import "base:runtime"
import "core:encoding/json"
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
wait_run_fake :: proc(t: ^testing.T, name: string, frames: []string, target := `"session_id":"t-child"`) -> (reply: string, took: time.Duration) {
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
	line := fmt.tprintf(`{{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{{"name":"diri_wait_for_session","arguments":{{%s,"timeout_s":2.5,"poll_ms":50}}}}}}`, target)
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

// Two children: "t-a" was asked for a typed result, "t-b" wasn't.
@(private = "file")
wait_pair_frame :: proc(a_running, b_running: bool, parent_queued := "", a_result := "", pad := 0) -> string {
	return fmt.aprintf(
		`{{"ev":"state","state":{{"version":1,"prefs":{{}},"groups":[],"threads":[` +
		`{{"id":"t-parent","parent_id":"","kind":"chat","group_idx":-1,"title":"Orchestrator%d","cwd":"/tmp","model_id":"claude-opus-5-5","running":true,"messages":[{{"from_user":true,"jid":"j1","text":"go"}}],"queued":[%s]}},` +
		`{{"id":"t-a","parent_id":"t-parent","kind":"chat","group_idx":-1,"title":"A","cwd":"/tmp","model_id":"claude-opus-5-5","running":%v,"result_schema":"{{\"type\":\"object\"}}"%s,"messages":[{{"from_user":true,"text":"a"}},{{"from_user":false,"text":"A is done"}}]}},` +
		`{{"id":"t-b","parent_id":"t-parent","kind":"chat","group_idx":-1,"title":"B","cwd":"/tmp","model_id":"claude-opus-5-5","running":%v,"messages":[{{"from_user":true,"text":"b"}},{{"from_user":false,"text":"B is done"}}]}}]}}}}` + "\n",
		pad, parent_queued, a_running, a_result, b_running,
	)
}

@(private = "file")
wait_reply_obj :: proc(t: ^testing.T, reply: string) -> json.Object {
	v, _ := json.parse(transmute([]u8)reply, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	res, _ := o["result"].(json.Object)
	content, _ := res["content"].(json.Array)
	if !testing.expect(t, len(content) == 1, reply) do return nil
	inner, _ := json.parse(transmute([]u8)json_obj_str(content[0].(json.Object), "text", ""), allocator = context.temp_allocator)
	out, ok := inner.(json.Object)
	testing.expect(t, ok, reply)
	return out
}

@(test)
test_wait_for_several_sessions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ids_of :: proc(o: json.Object) -> (finished, remaining: string) {
		f := make([dynamic]string, context.temp_allocator)
		r := make([dynamic]string, context.temp_allocator)
		for e in (o["finished"].(json.Array) or_else nil) do append(&f, json_obj_str(e.(json.Object), "session_id", ""))
		for e in (o["remaining"].(json.Array) or_else nil) do append(&r, string(e.(json.String) or_else ""))
		return strings.join(f[:], ",", context.temp_allocator), strings.join(r[:], ",", context.temp_allocator)
	}
	BOTH :: `"session_ids":["t-a","t-b","t-a"]`
	{ // the second one finishes first
		a, b := wait_pair_frame(true, true), wait_pair_frame(true, false)
		defer { delete(a); delete(b) }
		reply, took := wait_run_fake(t, "first", {a, b}, BOTH)
		o := wait_reply_obj(t, reply)
		f, r := ids_of(o)
		testing.expect(t, f == "t-b" && r == "t-a", reply)
		testing.expect(t, strings.contains(reply, "B is done") && !strings.contains(reply, "result_error"), reply)
		testing.expect(t, took < 2 * time.Second, "returned when the first finished")
	}
	{ // both done: both come back, each with what its schema calls for
		a := wait_pair_frame(false, false, "", `,"result":"{\"n\":1}"`)
		defer delete(a)
		reply, _ := wait_run_fake(t, "all", {a}, BOTH)
		o := wait_reply_obj(t, reply)
		f, r := ids_of(o)
		testing.expect(t, f == "t-a,t-b" && r == "", reply)
		first := o["finished"].(json.Array)[0].(json.Object)
		res, is_o := first["result"].(json.Object)
		testing.expect(t, is_o && json_obj_int(res, "n", 0) == 1, reply)
	}
	{ // finished without handing one in, and a session that is gone
		a := wait_pair_frame(false, true)
		defer delete(a)
		reply, _ := wait_run_fake(t, "none", {a}, `"session_ids":["t-a","t-b","t-gone"]`)
		f, r := ids_of(wait_reply_obj(t, reply))
		testing.expect(t, f == "t-a,t-gone" && r == "t-b", reply)
		testing.expect(t, strings.contains(reply, RESULT_MISSING) && strings.contains(reply, "no longer exists"), reply)
	}
	{ // a message for the caller ends it
		a, b := wait_pair_frame(true, true), wait_pair_frame(true, true, `{"id":"q1","prompt":"stop","model_id":"claude-opus-5-5"}`)
		defer { delete(a); delete(b) }
		reply, took := wait_run_fake(t, "news", {a, b}, BOTH)
		f, r := ids_of(wait_reply_obj(t, reply))
		testing.expect(t, f == "" && r == "t-a,t-b" && strings.contains(reply, "new_message"), reply)
		testing.expect(t, took < 2 * time.Second)
	}
	{ // frames that never stop coming don't hold off the timeout
		frames: [40]string
		for &x, i in frames do x = wait_pair_frame(true, true, pad = i)
		defer for x in frames do delete(x)
		reply, took := wait_run_fake(t, "busy", frames[:], BOTH)
		testing.expect(t, strings.contains(reply, `\"timed_out\":true`), reply)
		testing.expectf(t, took >= 2 * time.Second && took < 4 * time.Second, "took %v", took)
	}
	srv := Mcp_Server{caller_session_id = "t-parent"}
	for bad in ([]string{`{}`, `{"session_ids":[]}`, `{"session_ids":"t-a"}`, `{"session_ids":["t-parent"]}`}) {
		v, _ := json.parse(transmute([]u8)bad, allocator = context.temp_allocator)
		_, is_err := mcp_tool_wait_for_session(&srv, v.(json.Object), context.temp_allocator)
		testing.expectf(t, is_err, "refused: %s", bad)
	}
}
