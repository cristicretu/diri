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

// A note written on the phone. An open one follows its file by itself (note_editor_sync_disk).
@(private = "file")
phone_app_note :: proc(app: ^App_State, id: string, fresh: bool) {
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	if !note_doc_load(id, &doc, g_notes_closed.dir) || doc.id != id do return
	idx := find_note_agent_by_id(app, id)
	title := note_title_is_default(doc.title) ? NOTE_UNTITLED : doc.title
	if idx < 0 {
		if !fresh || note_doc_is_blank(&doc) do return
		group := -1
		for gi in 0 ..< app.group_count {
			g := &app.groups[gi]
			p := strings.trim_right(sidebar_group_path(g), "/")
			if len(p) > 0 && p == strings.trim_right(doc.project_path, "/") do group = gi
		}
		idx = create_note_session(app, group, id, title, false)
		if idx < 0 do return
	}
	a := &app.agents[idx]
	if _, open := row_note_slot(a); !open do a.title_len = copy(a.title_buf[:], phone_clip(title, len(a.title_buf)))
	a.sort_ts = max(a.sort_ts, doc.updated_at)
	sbg_mark_dirty(app, true)
}

phone_app_apply :: proc(app: ^App_State, o: json.Object) {
	action := json_obj_str(o, "action", "")
	if action == "new_note" || action == "note" {
		phone_app_note(app, json_obj_str(o, "id", ""), action == "new_note")
		return
	}
	if action == "space" {
		spaces_ask(app, json_obj_str(o, "change", "")) // spaces.odin
		return
	}
	idx := -1
	dt := json_obj_str(o, "dt", "")
	id := json_obj_str(o, "id", "")
	if len(dt) > 0 {
		idx = dterm_agent_index(app, dt)
		if idx < 0 {
			if i := find_agent_idx_by_id(app, dt); i >= 0 && row_kind(&app.agents[i]) == .Terminal do idx = i
		}
	} else if len(id) > 0 {
		idx = find_agent_idx_by_id(app, id)
	}
	if idx < 0 do phone_d1_app_act(app, len(dt) > 0 ? dt : id, action) // phone_d1.odin
	switch action {
	case "arrived", "answered":
		phone_hand_apply(app, idx, o) // phone_hand.odin
	case "seen":
		if idx < 0 do return
		status_mark_viewed(app, idx)
		alert_quiet_seen_id(&g_alerts, agent_id(&app.agents[idx])) // alerts.odin
		if a := &app.agents[idx]; row_kind(a) == .Terminal {
			a.unread = .No
			if ts := app_term_for_agent(app, idx); ts != nil {
				ts.has_unread_notify = false
				if ts.status == .Done do ts.status = .Idle
			}
			sbg_mark_dirty(app, false)
		}
	case "unread":
		if idx >= 0 do status_mark_unread(app, idx)
	case "snooze":
		if idx >= 0 {
			until := json_obj_i64(o, "until", 0)
			if until > 0 do sbg_snooze(app, idx, until, true)
		}
	case "wake":
		if idx >= 0 do sbg_wake(app, idx, true)
	case "settle":
		if idx >= 0 && !sbg_settled_now(app, idx) do sbg_settle(app, idx, true)
	case "unsettle":
		if idx >= 0 && sbg_settled_now(app, idx) do sbg_unsettle(app, idx, true)
	case "close":
		if idx >= 0 {
			one: [1]Sbsel_Id
			sbsel_id_set(&one[0], agent_id(&app.agents[idx]))
			_ = sbsel_bulk_close(app, one[:]) // what runs in a terminal ends: the phone has asked already
		} else if e := undo_closed_terminal(app, dt); e != nil {
			dterm_client_mark_closed(app, &e.agent, true) // closed a moment ago (a second tap): ⌘Z keeps it
		} else if len(dt) > 0 && len(g_dterm_sock) > 0 {
			// No row in this app (already removed, sidebar full, or started on the phone without one):
			// still end the daemon's terminal so it doesn't stay stuck on the phone.
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"op":"term_close","id":`)
			json_write_str(&sb, dt)
			strings.write_byte(&sb, '}')
			_ = dterm_request(g_dterm_sock, strings.to_string(sb), context.temp_allocator)
		} else if strings.has_prefix(id, REMOTE_ID_PREFIX) {
			_ = remote_close_sid(id[len(REMOTE_ID_PREFIX):])
		}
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
