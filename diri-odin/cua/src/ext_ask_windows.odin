#+build windows
package cua

import "core:os"
import "core:strings"

// Windows stub for Diri daemon interactive approval cards / fast handoff (not attached on standalone Windows CUA).

cua_ask_socket :: proc() -> string {
	for k in ([2]string{"DIRI_SOCKET", "DIRIJOR_SOCKET"}) {
		if v := os.get_env(k, context.temp_allocator); len(v) > 0 do return v
	}
	return ""
}

cua_ask_thread :: proc() -> string {
	for k in ([2]string{"DIRI_SESSION_ID", "DIRIJOR_SESSION_ID"}) {
		if v := os.get_env(k, context.temp_allocator); len(v) > 0 do return v
	}
	return ""
}

cua_ask_line :: proc(thread_id, request_id, kind, tab_title, tab_url: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"op":"cua_ask","thread_id":`)
	write_json_string(&sb, thread_id)
	strings.write_string(&sb, `,"request_id":`)
	write_json_string(&sb, request_id)
	strings.write_string(&sb, `,"kind":`)
	write_json_string(&sb, kind)
	strings.write_string(&sb, `,"tab_title":`)
	write_json_string(&sb, tab_title)
	strings.write_string(&sb, `,"tab_url":`)
	write_json_string(&sb, tab_url)
	strings.write_string(&sb, "}\n")
	return strings.to_string(sb)
}

cua_ask :: proc(kind, tab_title, tab_url: string) -> (allow: bool, why: string) {
	return false, "Diri could not ask the person here (no Diri chat)."
}

cua_ask_tab :: proc(title, url: string) -> (allow: bool, why: string) {
	return cua_ask("tab", title, url)
}

cua_fast_handoff :: proc(goal, surface: string, allocator := context.allocator) -> (reply: string, delegated: bool, err: string) {
	return "", false, ""
}
