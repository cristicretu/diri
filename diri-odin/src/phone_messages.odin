package diri

import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"

// A chat as messages ("messages" in /api/health's features), and a stream of the ones that change.
//
// Numbering: the daemon keeps, per conversation a phone looked at, the version each message was last
// seen to change at. GET returns the newest number; the stream sends every message above the one the
// phone has. Nothing is remembered per phone, so a reconnect after any gap gets exactly what it
// missed, or `reset` when the numbers are from before a restart.

PHONE_LOGS_MAX :: 32

Phone_Log_Entry :: struct {
	id:   string, // heap
	hash: u64,
	seq:  u64,
	gone: bool,
}

Phone_Log :: struct {
	id:      string, // heap
	base:    u64,    // numbers below this mean nothing here
	entries: [dynamic]Phone_Log_Entry,
	row:     u64, // hash of what the `session` event says
	row_seq: u64,
	used:    i64,
}

@(private = "file")
g_logs: [dynamic]Phone_Log // daemon loop only

phone_logs_reset :: proc() {
	for &l in g_logs do log_free(&l)
	delete(g_logs)
	g_logs = nil
}

@(private = "file")
log_free :: proc(l: ^Phone_Log) {
	for e in l.entries do delete(e.id)
	delete(l.entries)
	delete(l.id)
}

phone_msg_id :: proc(m: ^Store_Message, i: int) -> string {
	return len(m.jid) > 0 ? m.jid : fmt.tprintf("m%d", i)
}

@(private = "file")
queued_id :: proc(q: ^Queued_Message) -> string {
	return len(q.jid) > 0 ? q.jid : q.id
}

@(private = "file")
log_put :: proc(l: ^Phone_Log, at: int, id: string, h: u64) -> int {
	if at < len(l.entries) && l.entries[at].id == id {
		e := &l.entries[at]
		if e.hash != h || e.gone do e.hash, e.gone, e.seq = h, false, phone_next_seq()
		return at + 1
	}
	for &e, i in l.entries do if e.id == id {
		if e.hash != h || e.gone do e.hash, e.gone, e.seq = h, false, phone_next_seq()
		return i + 1
	}
	append(&l.entries, Phone_Log_Entry{strings.clone(id), h, phone_next_seq(), false})
	return len(l.entries)
}

// Brings the conversation's numbers up to date and returns the newest.
@(private = "file")
log_update :: proc(th: ^Store_Thread) -> (l: ^Phone_Log, top: u64) {
	for &x in g_logs do if x.id == th.id do l = &x
	if l == nil {
		if len(g_logs) >= PHONE_LOGS_MAX {
			old := 0
			for x, i in g_logs do if x.used < g_logs[old].used do old = i
			log_free(&g_logs[old])
			unordered_remove(&g_logs, old)
		}
		append(&g_logs, Phone_Log{id = strings.clone(th.id), base = phone_next_seq()})
		l = &g_logs[len(g_logs) - 1]
	}
	l.used = dterm_now_ms()
	at := 0
	n := len(th.messages)
	live := make(map[string]bool, n + len(th.queued), context.temp_allocator)
	for &m, i in th.messages {
		id := phone_msg_id(&m, i)
		live[id] = true
		h := phone_msg_hash(&m, th.running && i == n - 1)
		if sn := len(m.steps); sn > 0 {
			if det, ok := tool_detail_get(th.id, i, sn - 1); ok && tool_detail_has_body(det) {
				dh := u64(len(det.output)) * 131 + u64(len(det.diff_text)) * 31 + u64(len(det.old_text)) + u64(len(det.new_text)) + u64(det.add) * 7 + u64(det.del) * 17
				dh = dh * 31 + u64(len(det.images))
				if det.has_exit do dh = dh * 257 + u64(det.exit_code) + 1
				h = (h ~ dh) * 1099511628211
			}
		}
		if i == n - 1 && len(th.last_error) > 0 do h += u64(len(th.last_error))
		at = log_put(l, at, id, h)
	}
	for &q in th.queued {
		id := queued_id(&q)
		live[id] = true
		qh := (q.steer ? u64(19) : u64(7)) ~ hash.fnv64a(transmute([]u8)q.prompt)
		at = log_put(l, at, id, qh)
	}
	for &e in l.entries do if !e.gone && e.id not_in live do e.gone, e.seq = true, phone_next_seq()
	top = l.base
	for e in l.entries do top = max(top, e.seq)
	return
}

@(private = "file")
step_kind :: proc(s: string) -> string {
	for p in ([?]string{"Read "}) do if strings.has_prefix(s, p) do return "read"
	for p in ([?]string{"Edited ", "Wrote ", "Deleted ", "Moved "}) do if strings.has_prefix(s, p) do return "edit"
	if strings.has_prefix(s, "Run ") do return "command"
	for p in ([?]string{"Search ", "Find ", "Web search", "Fetch "}) do if strings.has_prefix(s, p) do return "search"
	return "other"
}

@(private = "file")
write_step_detail :: proc(sb: ^strings.Builder, d: Tool_Detail) {
	strings.write_string(sb, `,"detail":{`)
	first := true
	wstr :: proc(sb: ^strings.Builder, first: ^bool, k, v: string, cap := 4096) {
		if len(v) == 0 do return
		if !first^ do strings.write_byte(sb, ',')
		first^ = false
		fmt.sbprintf(sb, `"%s":`, k)
		phone_json_str(sb, phone_clip(v, cap))
	}
	wstr(sb, &first, "tool", d.tool_name, 128)
	wstr(sb, &first, "command", d.command, 2000)
	wstr(sb, &first, "filePath", d.file_path, 512)
	wstr(sb, &first, "pattern", d.pattern, 512)
	wstr(sb, &first, "url", d.url, 1024)
	wstr(sb, &first, "output", d.output, 4096)
	if len(d.diff_text) > 0 {
		wstr(sb, &first, "diff", d.diff_text, 4096)
	} else if len(d.old_text) > 0 || len(d.new_text) > 0 {
		lines := tool_build_diff_lines(d.old_text, d.new_text, "", context.temp_allocator)
		db := strings.builder_make(0, 512, context.temp_allocator)
		for l, li in lines {
			if li > 0 do strings.write_byte(&db, '\n')
			switch l.kind {
			case .Hunk:    strings.write_string(&db, l.text)
			case .Context: strings.write_byte(&db, ' '); strings.write_string(&db, l.text)
			case .Del:     strings.write_byte(&db, '-'); strings.write_string(&db, l.text)
			case .Add:     strings.write_byte(&db, '+'); strings.write_string(&db, l.text)
			}
			if strings.builder_len(db) >= 4096 do break
		}
		wstr(sb, &first, "diff", strings.to_string(db), 4096)
	}
	n := 0
	for p in step_media_shown(d) do if path_abs(p) && os.is_file(p) { // step_media.odin
		if n == 0 {
			if !first do strings.write_byte(sb, ',')
			first = false
			strings.write_string(sb, `"media":[`)
		} else {
			strings.write_byte(sb, ',')
		}
		phone_json_str(sb, p)
		n += 1
	}
	if n > 0 do strings.write_byte(sb, ']')
	if d.has_exit {
		if !first do strings.write_byte(sb, ',')
		first = false
		fmt.sbprintf(sb, `"exitCode":%d`, d.exit_code)
	}
	if d.add > 0 || d.del > 0 {
		if !first do strings.write_byte(sb, ',')
		first = false
		fmt.sbprintf(sb, `"add":%d,"del":%d`, d.add, d.del)
	}
	strings.write_byte(sb, '}')
}

@(private = "file")
write_steps :: proc(sb: ^strings.Builder, tid: string, msg_idx: int, m: ^Store_Message, live: bool) {
	strings.write_string(sb, `,"steps":[`)
	has_sub := subagent_steps_have_records(m.steps[:])
	n := 0
	for s, i in m.steps {
		label := s
		sub_id, sub_type := "", ""
		is_sub := false
		switch subagent_record_kind(s) {
		case 0:
		case 'S':
			f: [5]string
			if subagent_fields(s, f[:]) != 5 do continue
			sub_id, sub_type, label = f[0], f[3], f[4]
			is_sub = true
		case: continue // child & result records are aggregated onto their parent 'S' step
		}
		if n > 0 do strings.write_byte(sb, ',')
		n += 1
		failed := strings.has_prefix(label, "Failed: ")
		if failed do label = label[len("Failed: "):]

		sub_status, sub_dur, sub_report := "running", "", ""
		sub_children: [dynamic]string
		if is_sub && has_sub {
			sub_children = make([dynamic]string, 0, 8, context.temp_allocator)
			// Track nested subagent tool_ids that map back to this top-level subagent.
			aliases := make([dynamic]string, 0, 4, context.temp_allocator)
			append(&aliases, sub_id)
			for t in m.steps {
				switch subagent_record_kind(t) {
				case 'C':
					cf: [3]string
					if subagent_fields(t, cf[:]) != 3 do continue
					matched := false
					for a in aliases do if a == cf[0] { matched = true; break }
					if !matched do continue
					if len(cf[1]) > 0 do append(&aliases, cf[1])
					if len(sub_children) < 64 && len(cf[2]) > 0 do append(&sub_children, cf[2])
				case 'R':
					rf: [4]string
					if subagent_fields(t, rf[:]) != 4 || rf[0] != sub_id do continue
					sub_status, sub_dur, sub_report = rf[1], rf[2], rf[3]
				}
			}
			if sub_status == "failed" do failed = true
		}

		strings.write_string(sb, `{"label":`)
		phone_json_str(sb, phone_clip(label, 2000))
		step_running := is_sub ? (sub_status == "running" && live) : (live && len(m.text) == 0 && i == len(m.steps) - 1)
		fmt.sbprintf(sb, `,"kind":"%s","running":%v,"failed":%v`, is_sub ? "subagent" : step_kind(label), step_running, failed)
		if det, ok := tool_detail_get(tid, msg_idx, i); ok && tool_detail_has_body(det) {
			write_step_detail(sb, det)
		}
		if is_sub {
			strings.write_string(sb, `,"subagent":{"status":`)
			phone_json_str(sb, sub_status)
			if len(sub_type) > 0 {
				strings.write_string(sb, `,"type":`)
				phone_json_str(sb, sub_type)
			}
			if len(sub_dur) > 0 {
				strings.write_string(sb, `,"durationMs":`)
				phone_json_str(sb, sub_dur)
			}
			if len(sub_report) > 0 {
				strings.write_string(sb, `,"report":`)
				phone_json_str(sb, phone_clip(sub_report, 4096))
			}
			strings.write_string(sb, `,"steps":[`)
			for ch, ci in sub_children {
				if ci > 0 do strings.write_byte(sb, ',')
				phone_json_str(sb, phone_clip(ch, 512))
			}
			strings.write_string(sb, "]}")
		}
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

@(private = "file")
write_atts :: proc(sb: ^strings.Builder, tid, mid: string, atts: []string, served: bool) {
	if len(atts) == 0 do return
	strings.write_string(sb, `,"attachments":[`)
	for a, i in atts {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"name":`)
		phone_json_str(sb, att_base_name(a))
		strings.write_string(sb, `,"kind":`)
		phone_json_str(sb, phone_file_kind(a))
		strings.write_string(sb, `,"mime":`)
		phone_json_str(sb, phone_file_mime(a))
		if served do fmt.sbprintf(sb, `,"url":"/api/session/%s/attachment/%s/%d"`, tid, mid, i)
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

@(private = "file")
write_message :: proc(sb: ^strings.Builder, th: ^Store_Thread, i: int, seq: u64) {
	m := &th.messages[i]
	last := i == len(th.messages) - 1
	live := th.running && last && !m.from_user
	id := phone_msg_id(m, i)
	strings.write_string(sb, `{"id":`)
	phone_json_str(sb, id)
	strings.write_string(sb, m.from_user ? `,"role":"user","text":` : `,"role":"agent","text":`)
	phone_json_str(sb, m.from_user ? prompt_strip_side(m.text) : m.text == TURN_STOPPED_TEXT ? "Stopped" : m.text) // that block is for the agent (side_panes.odin)
	if !m.from_user {
		strings.write_string(sb, `,"model":`)
		phone_json_str(sb, model_spec_by_id(len(m.model_id) > 0 ? m.model_id : th.model_id).label)
		write_steps(sb, th.id, i, m, live)
	}
	if len(m.asked) > 0 {
		strings.write_string(sb, `,"asked":[`)
		for a, k in m.asked {
			if k > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, `{"question":`)
			phone_json_str(sb, a.question)
			strings.write_string(sb, `,"answer":`)
			phone_json_str(sb, a.answer)
			fmt.sbprintf(sb, `,"denied":%v}`, a.denied)
		}
		strings.write_byte(sb, ']')
	}
	write_atts(sb, th.id, id, m.attachments[:], true)
	if m.started_at > 0 do fmt.sbprintf(sb, `,"startedAt":%d`, m.started_at * 1000)
	if m.worked_secs > 0 do fmt.sbprintf(sb, `,"workedSeconds":%d`, m.worked_secs)
	failed := last && !th.running && !m.from_user && len(th.last_error) > 0
	if failed {
		strings.write_string(sb, `,"error":`)
		phone_json_str(sb, phone_clip(th.last_error, 2000))
		phone_write_signin(sb, th) // phone_accounts.odin
	}
	fmt.sbprintf(sb, `,"state":"%s","seq":%d}`, live ? "streaming" : failed ? "failed" : "done", seq)
}

@(private = "file")
write_queued :: proc(sb: ^strings.Builder, th: ^Store_Thread, q: ^Queued_Message, seq: u64) {
	strings.write_string(sb, `{"id":`)
	phone_json_str(sb, queued_id(q))
	strings.write_string(sb, `,"role":"user","text":`)
	phone_json_str(sb, prompt_strip_side(q.prompt))
	write_atts(sb, th.id, "", q.attachments[:], false)
	if q.steer do strings.write_string(sb, `,"steer":true`)
	fmt.sbprintf(sb, `,"startedAt":%d,"state":"queued","seq":%d}`, q.queued_at * 1000, seq)
}

@(private = "file")
Page :: struct {
	id, before: string,
	limit:      int,
	found:      bool,
	sb:         strings.Builder, // heap
}

phone_messages :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string) {
	q := Page{id = id, limit = 40}
	if v, has := phone_query(r, "limit"); has {
		n, ok := phone_parse_uint(v, 1 << 30)
		if !ok {
			phone_error(res, 400, "limit must be a number")
			return
		}
		q.limit = clamp(n, 1, 100)
	}
	q.before, _ = phone_query(r, "before")
	q.sb = strings.builder_make(0, 16 * 1024)
	defer strings.builder_destroy(&q.sb)
	if !phone_on_main(&q, page_copy) {
		phone_unavailable(res)
		return
	}
	if !q.found do phone_error(res, 404, "no such message")
	else do phone_ok(res, strings.to_string(q.sb))
}

// Direct synchronous page serializer for unit tests (without spinning up the HTTP server).
phone_messages_page_json :: proc(d: ^Daemon, id: string, limit := 40, allocator := context.temp_allocator) -> (string, bool) {
	q := Page{id = id, limit = limit, sb = strings.builder_make(0, 4096, allocator)}
	page_copy(d, &q)
	return strings.to_string(q.sb), q.found
}

@(private = "file")
write_todos_json :: proc(sb: ^strings.Builder, todos: []Agent_Todo) {
	strings.write_byte(sb, '[')
	for &td, ti_idx in todos {
		if ti_idx > 0 do strings.write_byte(sb, ',')
		st_s := "pending"
		switch td.status {
		case .In_Progress: st_s = "in_progress"
		case .Completed:   st_s = "completed"
		case .Pending:
		}
		strings.write_string(sb, `{"text":`)
		phone_json_str(sb, td.text)
		if len(td.active_form) > 0 {
			strings.write_string(sb, `,"activeForm":`)
			phone_json_str(sb, td.active_form)
		}
		fmt.sbprintf(sb, `,"status":"%s"}`, st_s)
	}
	strings.write_byte(sb, ']')
}

@(private = "file")
meta_sig :: proc(tid: string) -> u64 {
	ev := agent_events_for_thread(tid)
	if ev == nil || (len(ev.todos) == 0 && len(ev.plan) == 0) do return 1
	h := u64(14695981039346656037)
	h = (h ~ ev.version) * 1099511628211
	h = (h ~ u64(len(ev.todos))) * 1099511628211
	h = (h ~ u64(len(ev.plan))) * 1099511628211
	if ev.plan_live do h = (h ~ 1) * 1099511628211
	return h <= 1 ? 2 : h
}

@(private = "file")
write_meta_json :: proc(sb: ^strings.Builder, tid: string) {
	ev := agent_events_for_thread(tid)
	strings.write_string(sb, `{"todos":`)
	if ev != nil && len(ev.todos) > 0 do write_todos_json(sb, ev.todos[:])
	else do strings.write_string(sb, `[]`)
	strings.write_string(sb, `,"plan":`)
	if ev != nil && len(ev.plan) > 0 do phone_json_str(sb, phone_clip(ev.plan, 32 * 1024))
	else do strings.write_string(sb, `null`)
	if ev != nil && ev.plan_live do strings.write_string(sb, `,"planLive":true`)
	strings.write_byte(sb, '}')
}

@(private = "file")
page_copy :: proc(d: ^Daemon, q: ^Page) {
	ti := store_find_thread(&d.state, q.id)
	if ti < 0 do return
	th := &d.state.threads[ti]
	l, top := log_update(th)
	hi := len(th.messages)
	if len(q.before) > 0 {
		hi = -1
		for &m, i in th.messages do if phone_msg_id(&m, i) == q.before do hi = i
		if hi < 0 do return
	}
	q.found = true
	lo := max(0, hi - q.limit)
	strings.write_string(&q.sb, `{"messages":[`)
	for i in lo ..< hi {
		if i > lo do strings.write_byte(&q.sb, ',')
		write_message(&q.sb, th, i, seq_of(l, phone_msg_id(&th.messages[i], i), i))
	}
	if len(q.before) == 0 do for &m, i in th.queued {
		if i > 0 || hi > lo do strings.write_byte(&q.sb, ',')
		write_queued(&q.sb, th, &m, seq_of(l, queued_id(&m), max(int)))
	}
	strings.write_byte(&q.sb, ']')
	if len(q.before) == 0 {
		if ev := agent_events_for_thread(th.id); ev != nil {
			if len(ev.todos) > 0 {
				strings.write_string(&q.sb, `,"todos":`)
				write_todos_json(&q.sb, ev.todos[:])
			}
			if len(ev.plan) > 0 {
				strings.write_string(&q.sb, `,"plan":`)
				phone_json_str(&q.sb, phone_clip(ev.plan, 32 * 1024))
				if ev.plan_live do strings.write_string(&q.sb, `,"planLive":true`)
			}
		}
	}
	fmt.sbprintf(&q.sb, `,"hasMore":%v,"seq":%d}`, lo > 0, top)
}

@(private = "file")
seq_of :: proc(l: ^Phone_Log, id: string, at: int) -> u64 {
	if at < len(l.entries) && l.entries[at].id == id do return l.entries[at].seq // almost always
	for e in l.entries do if e.id == id do return e.seq
	return 0
}

@(private = "file")
Tail :: struct {
	id:    string,
	after: u64,
	meta:  u64,
	side:  u64, // the side chat's version the phone has (phone_side.odin)
	first: bool,
	reset: bool,
	found: bool,
	top:   u64,
	sb:    strings.Builder, // heap: whole SSE frames
}

// Direct synchronous SSE tail helper for unit tests.
phone_messages_tail_for_test :: proc(d: ^Daemon, id: string, after: u64, meta: ^u64, first := false, allocator := context.temp_allocator) -> (frames: string, top: u64, found: bool) {
	q := Tail{id = id, after = after, meta = meta^, first = first, sb = strings.builder_make(0, 1024, allocator)}
	tail_copy(d, &q)
	meta^ = q.meta
	return strings.to_string(q.sb), q.top, q.found
}

// One frame per message above `after`, in conversation order.
@(private = "file")
tail_copy :: proc(d: ^Daemon, q: ^Tail) {
	ti := store_find_thread(&d.state, q.id)
	if ti < 0 || d.state.threads[ti].closed_bg do return
	q.found = true
	th := &d.state.threads[ti]
	l: ^Phone_Log
	l, q.top = log_update(th)
	if q.first && (q.after < l.base || q.after > q.top) {
		q.reset = true
		return
	}
	for e in l.entries do if e.gone && e.seq > q.after {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"id":`)
		phone_json_str(&b, e.id)
		fmt.sbprintf(&b, `,"seq":%d}`, e.seq)
		phone_sse_frame(&q.sb, "removed", strings.to_string(b))
	}
	for i in 0 ..< len(th.messages) {
		s := seq_of(l, phone_msg_id(&th.messages[i], i), i)
		if s <= q.after do continue
		b := strings.builder_make(context.temp_allocator)
		write_message(&b, th, i, s)
		phone_sse_frame(&q.sb, "message", strings.to_string(b))
	}
	for &m in th.queued {
		s := seq_of(l, queued_id(&m), max(int))
		if s <= q.after do continue
		b := strings.builder_make(context.temp_allocator)
		write_queued(&b, th, &m, s)
		phone_sse_frame(&q.sb, "message", strings.to_string(b))
	}
	if sig := meta_sig(th.id); sig != q.meta {
		q.meta = sig
		b := strings.builder_make(context.temp_allocator)
		write_meta_json(&b, th.id)
		phone_sse_frame(&q.sb, "meta", strings.to_string(b))
	}
	if v := phone_side_version(th.id); v != q.side && (v > 0 || side_chat_available(th)) {
		q.side = v
		b := strings.builder_make(context.temp_allocator)
		phone_side_json(&b, d, th.id)
		phone_sse_frame(&q.sb, "side", strings.to_string(b))
	}
}

phone_message_stream :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response, id_in: string) {
	id := strings.clone(id_in)
	defer delete(id)
	after: u64
	if v, has := phone_query(r, "after"); has {
		n, ok := phone_parse_uint(v, 1 << 53)
		if !ok {
			phone_error(res, 400, "after must be a number")
			return
		}
		after = u64(n)
	}
	gen := sync.atomic_load(&g_phone.auth_gen)
	sub: Phone_Sub
	if !phone_sub_open(&sub, .Chat, id) {
		phone_error(res, 503, "too many open connections")
		return
	}
	defer phone_sub_close(&sub)
	if !phone_stream_begin(c, res) do return
	row, meta: u64
	side := max(u64) // said on connecting, also when there is none: this Diri may not be the one that had it
	first := true
	for {
		free_all(context.temp_allocator)
		q := Tail{id = id, after = after, meta = meta, side = side, first = first}
		q.sb = strings.builder_make()
		defer strings.builder_destroy(&q.sb)
		if !phone_on_main(&q, tail_copy) || !q.found do return
		if q.reset {
			_ = phone_send_all(c.fd, "event: reset\ndata: {}\n\n")
			return
		}
		meta, side = q.meta, q.side
		arena: mem.Dynamic_Arena
		l, ok := phone_list_build(phone_arena_begin(&arena), id)
		defer mem.dynamic_arena_destroy(&arena)
		if ok && len(l.rows) == 1 && l.rows[0].hash != row {
			row = l.rows[0].hash
			phone_sse_frame(&q.sb, "session", l.rows[0].json)
		}
		if strings.builder_len(q.sb) > 0 && !phone_send_all(c.fd, strings.to_string(q.sb)) do return
		after, first = q.top, false
		last := dterm_now_ms()
		for {
			w := phone_stream_wait(c, &sub, r, &gen)
			if w == .Gone do return
			if w == .News do break
		}
		// About four a second while text streams; the last state always goes.
		for since := dterm_now_ms() - last; since < 250; since = dterm_now_ms() - last {
			if phone_stream_wait(c, &sub, r, &gen, int(250 - since)) == .Gone do return
		}
		_ = sync.atomic_exchange(&sub.dirty, false)
	}
}
