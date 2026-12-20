package diri

// Stopping a chat whose host can't be reached: the agent there must still be told, or it goes on
// working while the chat says it was stopped. What is waiting to be told is kept here, and in
// <state dir>/remote-kills.json for the next daemon, until the host has been back long enough to
// have heard it. Given up after REMOTE_KILL_KEEP_S.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import rp "../rproto"

REMOTE_KILLS_FILE  :: "remote-kills.json"
REMOTE_KILL_KEEP_S :: i64(3 * 24 * 3600)
REMOTE_KILL_HEARD_MS :: i64(3000) // on a link that stays up

Remote_Kill :: struct {
	host, sid: string,
	at:        i64,
	link:      int, // the connection it was sent on (Remote_Conn.stat_connects)
	sent_ms:   i64,
}

g_rkills: [dynamic]Remote_Kill
@(private = "file")
g_rkills_dirty: bool

remote_kills_add :: proc(host, sid: string, at: i64) {
	for &k in g_rkills do if k.sid == sid && k.host == host do return
	append(&g_rkills, Remote_Kill{host = strings.clone(host), sid = strings.clone(sid), at = at})
	g_rkills_dirty = true
}

remote_kills_wait_for :: proc(host: string) -> bool {
	for &k in g_rkills do if k.host == host do return true
	return false
}

@(private = "file")
remote_kills_path :: proc(state_path: string) -> string {
	i := strings.last_index_byte(state_path, '/')
	return i < 0 ? "" : strings.concatenate({state_path[:i + 1], REMOTE_KILLS_FILE}, context.temp_allocator)
}

// Daemon loop. Nothing to do, as almost always: one compare.
remote_kills_tick :: proc(state_path: string) {
	if len(g_rkills) == 0 && !g_rkills_dirty do return
	now := diri_now_unix()
	for i := 0; i < len(g_rkills); {
		k := &g_rkills[i]
		heard := false
		if cn := remote_chat_conn(k.host); cn != nil && remote_conn_state(cn) == .Online {
			link := sync.atomic_load(&cn.stat_connects)
			if k.sent_ms == 0 || k.link != link {
				k.link, k.sent_ms = link, max(diri_awake_ms(), 1)
				remote_conn_push(cn, Remote_Cmd{kind = .Kill, sid = strings.clone(k.sid)})
			} else {
				heard = diri_awake_ms() - k.sent_ms >= REMOTE_KILL_HEARD_MS
			}
		}
		if heard || now - k.at > REMOTE_KILL_KEEP_S {
			delete(k.host)
			delete(k.sid)
			ordered_remove(&g_rkills, i)
			g_rkills_dirty = true
			continue
		}
		i += 1
	}
	if !g_rkills_dirty do return
	g_rkills_dirty = false
	path := remote_kills_path(state_path)
	if len(path) == 0 do return
	if len(g_rkills) == 0 {
		os.remove(path)
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"version":1,"kills":[`)
	for &k, i in g_rkills {
		strings.write_string(&sb, i > 0 ? `,{"host":` : `{"host":`)
		json_write_str(&sb, k.host)
		strings.write_string(&sb, `,"sid":`)
		json_write_str(&sb, k.sid)
		fmt.sbprintf(&sb, `,"at":%d}}`, k.at)
	}
	strings.write_string(&sb, "]}\n")
	body := strings.to_string(sb)
	diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(body), i32(len(body)))
}

remote_kills_boot :: proc(state_path: string) {
	path := remote_kills_path(state_path)
	if len(path) == 0 do return
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(data) > 1 << 20 do return
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != .None do return
	root, ok := v.(json.Object)
	if !ok do return
	arr, _ := root["kills"].(json.Array)
	for e in arr {
		o := e.(json.Object) or_continue
		host, sid := json_obj_str(o, "host", ""), json_obj_str(o, "sid", "")
		if remote_valid_target(host) && rp.valid_sid(sid) do remote_kills_add(host, sid, json_obj_i64(o, "at", 0))
	}
	g_rkills_dirty = false
}

remote_kills_destroy :: proc() {
	for &k in g_rkills {
		delete(k.host)
		delete(k.sid)
	}
	delete(g_rkills)
	g_rkills = nil
	g_rkills_dirty = false
}
