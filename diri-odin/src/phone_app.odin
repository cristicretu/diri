package diri

import "core:encoding/json"
import "core:os"
import "core:fmt"
import "core:strings"
import "core:sync"

// The app's side of the phone gateway: things done on the phone to rows only the app owns
// ({"ev":"phone_row",…} from phone_tell_app). Each does what the same click on the Mac does.

phone_app_queue :: proc(c: ^Daemon_Client, line: string) {
	if len(c.phone_rows) >= 256 do return
	append(&c.phone_rows, strings.clone(line))
	c.dirty_version += 1
	c.roster_version += 1
}

phone_app_tick :: proc(app: ^App_State) {
	if len(app.client.phone_rows) == 0 do return
	lines := app.client.phone_rows
	app.client.phone_rows = {}
	defer delete(lines)
	for line in lines {
		defer delete(line)
		v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if err != .None do continue
		o := v.(json.Object) or_continue
		phone_app_apply(app, o)
	}
}

phone_app_apply :: proc(app: ^App_State, o: json.Object) {
	idx := -1
	if dt := json_obj_str(o, "dt", ""); len(dt) > 0 do idx = dterm_agent_index(app, dt)
	else if id := json_obj_str(o, "id", ""); len(id) > 0 do idx = find_agent_idx_by_id(app, id)
	switch json_obj_str(o, "action", "") {
	case "seen":
		if idx < 0 do return
		status_mark_viewed(app, idx)
		if a := &app.agents[idx]; a.kind == .Terminal {
			a.has_reply = false
			if ts := app_term_for_agent(app, idx); ts != nil {
				ts.has_unread_notify = false
				if ts.status == .Done do ts.status = .Idle
			}
			sbg_mark_dirty(app, false)
		}
	case "settle":
		if idx >= 0 && !sbg_settled_now(app, idx) do sbg_settle(app, idx, true)
	case "unsettle":
		if idx >= 0 && sbg_settled_now(app, idx) do sbg_unsettle(app, idx, true)
	case "close":
		if idx >= 0 do close_session_at(app, idx) // ⌘Z brings it back
	case "new_term":
		row, ok := o["row"].(json.Object)
		if !ok do return
		_ = layout_make_terminal(app, row)
		sbg_mark_dirty(app, true)
	case "new_remote":
		recs := remote_parse_sessions(transmute([]u8)json_obj_str(o, "record", ""), context.temp_allocator)
		for r in recs {
			if remote_record_index(r.sid) >= 0 do continue
			k := r
			k.sid, k.host, k.cwd = strings.clone(r.sid), strings.clone(r.host), strings.clone(r.cwd)
			k.project, k.title, k.parent = strings.clone(r.project), strings.clone(r.title), strings.clone(r.parent)
			k.from_disk = false
			append(&g_remote.records, k)
			remote_make_row(app, k, true)
			remote_save_sessions()
			sbg_mark_dirty(app, true)
		}
	case "host_free":
		host := json_obj_str(o, "host", "")
		for h, hi in g_remote.hosts do if h.name == host && hi < len(g_remote.conns) && g_remote.conns[hi] != nil {
			remote_conn_push(g_remote.conns[hi], Remote_Cmd{kind = .List}) // re-attaches what the phone had
		}
	}
}

// A terminal the phone closed while the app was quit: the saved layout still names it, and showing
// it would start it again.
phone_ended_path :: proc() -> string {
	return fmt.tprintf("%s/phone-ended", phone_data_dir())
}

@(private = "file")
g_ended: struct {
	mu:     sync.Mutex,
	loaded: bool,
	ids:    [dynamic]string,
}

phone_term_was_ended :: proc(dt: string) -> bool {
	sync.mutex_guard(&g_ended.mu)
	if !g_ended.loaded {
		g_ended.loaded = true
		if data, err := os.read_entire_file_from_path(phone_ended_path(), context.temp_allocator); err == nil {
			s := string(data)
			for line in strings.split_lines_iterator(&s) do if len(line) > 0 do append(&g_ended.ids, strings.clone(line))
		}
	}
	for id in g_ended.ids do if id == dt do return true
	return false
}

phone_note_ended :: proc(dt: string) {
	s := ""
	if data, err := os.read_entire_file_from_path(phone_ended_path(), context.temp_allocator); err == nil do s = string(data)
	lines := strings.split_lines(strings.trim_space(s), context.temp_allocator)
	if len(lines) > 200 do lines = lines[len(lines) - 200:]
	out := fmt.tprintf("%s\n%s\n", strings.join(lines, "\n", context.temp_allocator), dt)
	_ = diri_atomic_write_file(strings.clone_to_cstring(phone_ended_path(), context.temp_allocator), raw_data(out), i32(len(out)))
}
