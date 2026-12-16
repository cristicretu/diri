package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// Minimal Mac-to-iPhone discovery bridge for live CUA window streams.
// Speaks newline-delimited JSON-RPC 2.0 to `~/.diri-odin/reflex.sock`
// via `reflex_rpc_call` (gracefully returns empty/503 when unavailable).

phone_cua_unwrap_streams_json :: proc(rpc_resp: string, allocator := context.temp_allocator) -> string {
	if len(rpc_resp) == 0 do return `{"streams":[]}`
	val, err := json.parse(transmute([]u8)rpc_resp, allocator = context.temp_allocator)
	if err != .None do return `{"streams":[]}`
	root, ok := val.(json.Object)
	if !ok do return `{"streams":[]}`
	res_obj, rok := root["result"].(json.Object)
	if !rok do return `{"streams":[]}`
	streams_val, sok := res_obj["streams"]
	if !sok do return `{"streams":[]}`
	if _, is_arr := streams_val.(json.Array); !is_arr do return `{"streams":[]}`

	marshaled, merr := json.marshal(streams_val, allocator = context.temp_allocator)
	if merr != nil do return `{"streams":[]}`
	return fmt.aprintf(`{{"streams":%s}}`, string(marshaled), allocator = allocator)
}

phone_cua_build_start_params :: proc(o: json.Object, allocator := context.temp_allocator) -> (params: string, ok: bool) {
	wid := phone_cua_int(o, "window_id", 0)
	if wid <= 0 do wid = phone_cua_int(o, "wid", 0)
	if wid <= 0 do return "", false

	max_fps := clamp(phone_cua_int(o, "max_fps", 30), 1, 60)
	max_width := clamp(phone_cua_int(o, "max_width", 1280), 320, 3840)
	bitrate := clamp(phone_cua_int(o, "bitrate_kbps", 2500), 250, 20000)

	bind := "lan"
	if bv, has := o["bind"].(json.String); has {
		trimmed := strings.trim_space(string(bv))
		if trimmed == "local" || trimmed == "lan" {
			bind = trimmed
		}
	}

	interactive := true
	if iv, has := o["interactive"].(json.Boolean); has {
		interactive = bool(iv)
	}

	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"window_id":%d,"max_fps":%d,"max_width":%d,"bitrate_kbps":%d,"bind":`, wid, max_fps, max_width, bitrate)
	phone_json_str(&sb, bind)
	fmt.sbprintf(&sb, `,"interactive":%s}}`, interactive ? "true" : "false")
	return strings.to_string(sb), true
}

@(private = "file")
phone_cua_int :: proc(o: json.Object, key: string, fallback: int) -> int {
	v, has := o[key]
	if !has do return fallback
	#partial switch n in v {
	case json.Integer: return int(n)
	case json.Float:   return int(n)
	}
	return fallback
}

phone_cua_streams :: proc(res: ^Phone_Response) {
	resp, ok := reflex_rpc_call("reflex.stream_status", "{}", "", context.temp_allocator)
	if !ok {
		phone_ok(res, `{"streams":[]}`)
		return
	}
	phone_ok(res, phone_cua_unwrap_streams_json(resp, context.temp_allocator))
}

phone_cua_stream_start :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	params, valid := phone_cua_build_start_params(o, context.temp_allocator)
	if !valid {
		phone_error(res, 400, "missing window_id")
		return
	}
	resp, called := reflex_rpc_call("reflex.stream_start", params, "", context.temp_allocator)
	if !called || len(resp) == 0 {
		phone_error(res, 503, "live window streaming is unavailable on this Mac")
		return
	}
	val, perr := json.parse(transmute([]u8)resp, allocator = context.temp_allocator)
	if perr != .None {
		phone_error(res, 502, "invalid response from stream server")
		return
	}
	root, is_root := val.(json.Object)
	if !is_root {
		phone_error(res, 502, "invalid response from stream server")
		return
	}
	result_obj, has_res := root["result"].(json.Object)
	if !has_res {
		phone_error(res, 503, "stream start failed")
		return
	}
	if ok_flag, has_ok := result_obj["ok"].(json.Boolean); has_ok && !bool(ok_flag) {
		msg := "stream start failed"
		if err_s, has_e := result_obj["error"].(json.String); has_e && len(err_s) > 0 {
			msg = string(err_s)
		}
		phone_error(res, 503, msg)
		return
	}
	marshaled, merr := json.marshal(result_obj, allocator = context.temp_allocator)
	if merr != nil {
		phone_error(res, 502, "could not encode stream info")
		return
	}
	phone_ok(res, string(marshaled))
}
