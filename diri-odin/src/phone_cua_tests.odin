package diri

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
test_phone_cua_unwrap_streams_json :: proc(t: ^testing.T) {
	empty := phone_cua_unwrap_streams_json("", context.temp_allocator)
	testing.expect_value(t, empty, `{"streams":[]}`)

	malformed := phone_cua_unwrap_streams_json("not json", context.temp_allocator)
	testing.expect_value(t, malformed, `{"streams":[]}`)

	rpc := `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"streams":[{"stream_id":"s1","wid":42,"title":"Safari","app":"Safari","port":8765,"url":"http://127.0.0.1:8765/?token=abc","lan_url":"http://192.168.1.5:8765/?token=abc","tailscale_url":"http://100.64.0.2:8765/?token=abc","width":1280,"height":800,"interactive":true}]}}`
	out := phone_cua_unwrap_streams_json(rpc, context.temp_allocator)
	testing.expect(t, strings.contains(out, `"streams":[`), "expected streams array")
	testing.expect(t, strings.contains(out, `"stream_id":"s1"`), "expected stream_id")
	testing.expect(t, strings.contains(out, `"tailscale_url":"http://100.64.0.2:8765/?token=abc"`), "expected tailscale_url")
}

@(test)
test_phone_cua_build_start_params :: proc(t: ^testing.T) {
	v_bad, _ := json.parse(transmute([]u8)string(`{"max_fps":30}`), allocator = context.temp_allocator)
	_, ok_bad := phone_cua_build_start_params(v_bad.(json.Object), context.temp_allocator)
	testing.expect(t, !ok_bad, "missing window_id must fail")

	v_ok, _ := json.parse(transmute([]u8)string(`{"window_id":1234,"max_fps":120,"max_width":1440,"bind":"local","interactive":false}`), allocator = context.temp_allocator)
	params, ok := phone_cua_build_start_params(v_ok.(json.Object), context.temp_allocator)
	testing.expect(t, ok, "valid body must succeed")
	testing.expect(t, strings.contains(params, `"window_id":1234`), "window_id preserved")
	testing.expect(t, strings.contains(params, `"max_fps":60`), "fps clamped to 60")
	testing.expect(t, strings.contains(params, `"bind":"local"`), "bind preserved")
	testing.expect(t, strings.contains(params, `"interactive":false`), "interactive preserved")
}
