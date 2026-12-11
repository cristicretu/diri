package diri

import "core:encoding/json"
import "core:strings"
import "core:testing"

// Odin's fmt reads `{` as the start of an argument spec, so a JSON brace inside a printf format must
// be written `{{`. Unescaped, the MCP error reply came out as `"error":%!(MISSING CLOSE BRACE)...`:
// Claude Code could not match the reply to its resources/list request and waited ~3 s before the
// first model request of every new thread (docs/bench.md, first word).
@(test)
test_mcp_error_reply_is_valid_json :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	srv := Mcp_Server{sock_path = "/tmp/unused.sock", caller_session_id = "t-root"}
	for method in ([]string{"resources/list", "prompts/list", "resources/templates/list"}) {
		line := strings.concatenate({`{"jsonrpc":"2.0","id":7,"method":"`, method, `"}`}, context.temp_allocator)
		reply, has := mcp_handle_jsonrpc_line(&srv, line)
		defer delete(reply)
		testing.expect(t, has, "a request with an id must get a reply")
		v, err := json.parse(transmute([]u8)reply)
		testing.expect_value(t, err, json.Error.None)
		defer json.destroy_value(v)
		root, ok := v.(json.Object)
		testing.expect(t, ok)
		testing.expect_value(t, json_obj_int(root, "id", -1), 7)
		e, has_e := root["error"].(json.Object)
		testing.expect(t, has_e, "unknown methods answer with a JSON-RPC error object")
		testing.expect_value(t, json_obj_int(e, "code", 0), -32601)
	}
}
