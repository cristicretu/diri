package diri

import "core:encoding/base64"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:unicode/utf8"

// The routes. The shapes the shipped app decodes are Diri 1.0's (diri-web/src/api.rs, terminal.rs);
// everything under "features" in /api/health was added for Odin and older apps never ask for it.

PHONE_FEATURES :: `["messages","approvals","approvalPreview","ask","stop","sendOnce","models","projects","diffFiles","settle","upload","rowDetail","notes","projectIcons","chatModel","chatPermission","preview","todos","plan","toolDetails","subagents","history","folders","triage","usage","cuaStream","queuedControl","files","chatSpeed","cmdId"]`

phone_body_limit :: proc(r: ^Phone_Request) -> int {
	if r.method == .Post && r.seg_count == 2 && r.segs[0] == "api" && r.segs[1] == "upload" do return PHONE_UPLOAD_MAX
	return PHONE_BODY_MAX
}

phone_route :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response) {
	s := r.segs[:r.seg_count]
	get := r.method == .Get || r.method == .Head
	post := r.method == .Post
	if len(s) == 0 && get {
		phone_landing(r, res)
		return
	}
	if len(s) < 2 || s[0] != "api" {
		not_found(r, res)
		return
	}
	if len(s) == 2 {
		switch s[1] {
		case "health":      if get {health(res); return}
		case "sessions":    if get {sessions(res); return}
		case "agents":      if get {phone_agents(r, res); return}
		case "hosts":       if get {hosts(res); return}
		case "directories": if get {phone_directories(r, res); return}
		case "spawn":       if post {phone_spawn(r, res); return}
		case "voice":       if get || post {voice(r, res); return}
		case "events":      if get {events(c, r, res); return}
		case "models":      if get {phone_models(r, res); return}
		case "projects":    if get {phone_projects(res); return}
		case "upload":      if post {phone_upload(r, res); return}
		case "history":     if get {phone_history(r, res); return}
		case "folders":     if get {phone_folders(r, res); return}
		case "usage":       if get {phone_usage(res); return}
		}
		not_found(r, res)
		return
	}
	if len(s) == 3 && s[1] == "history" && s[2] == "open" && post {
		phone_history_open(r, res)
		return
	}
	if len(s) == 3 && s[1] == "folders" && s[2] == "open" && post {
		phone_folders_open(r, res)
		return
	}
	if len(s) == 3 && s[1] == "sidebar" && s[2] == "move" && post {
		sidebar_move(r, res)
		return
	}
	if len(s) == 3 && s[1] == "project" && s[2] == "icon" && get {
		phone_project_icon(r, res) // phone_icons.odin
		return
	}
	if len(s) == 3 && s[1] == "upload" && get {
		phone_upload_get(s[2], res)
		return
	}
	if len(s) == 3 && s[1] == "cua" && s[2] == "streams" && get {
		phone_cua_streams(res)
		return
	}
	if len(s) == 4 && s[1] == "cua" && s[2] == "stream" && s[3] == "start" && post {
		phone_cua_stream_start(r, res)
		return
	}
	if len(s) == 5 && s[1] == "cua" && s[2] == "stream" && get {
		switch s[4] {
		case "ws":
			if r.method == .Get {
				phone_cua_stream_ws(c, r, res, s[3])
				return
			}
		case "view":
			phone_cua_stream_view(c, r, res, s[3])
			return
		}
	}
	if s[1] != "session" || len(s) < 4 {
		not_found(r, res)
		return
	}
	id := s[2]
	surface := phone_surface(id)
	if surface == .None {
		phone_error(res, 404, "no such session")
		return
	}
	if len(s) == 4 {
		switch s[3] {
		case "preview":    if get {phone_preview_list(res, id, surface); return} // phone_preview.odin
		case "grid", "screen": if get {screen(id, surface, s[3] == "grid", res); return}
		case "stream":     if get {stream(c, r, res, id, surface); return}
		case "history":    if get {history(r, res, id, surface); return}
		case "input":      if post {input(r, res, id, surface); return}
		case "key":        if post {key(r, res, id, surface); return}
		case "send":       if post {send(r, res, id, surface); return}
		case "model":      if post {chat_model(r, res, id, surface); return}
		case "resize":     if post {resize_(r, res, id, surface); return}
		case "refit":      if post {refit(res, id, surface); return}
		case "scroll":     if post {scroll(r, res, id, surface); return}
		case "seen":       if post {mark(res, id, surface, .Seen); return}
		case "unread":     if post {mark(res, id, surface, .Unread); return}
		case "snooze":     if post {snooze_row(r, res, id, surface); return}
		case "settle":     if post {settle(r, res, id, surface); return}
		case "pin":        if post && surface == .Chat {chat_pin(r, res, id); return}
		case "rename":     if post && surface == .Chat {chat_rename(r, res, id); return}
		case "permission": if post && surface == .Chat {chat_permission(r, res, id); return}
		case "kill":       if post {kill(res, id, surface); return}
		case "note":
			if surface != .Note {
				phone_error(res, 400, "not a note")
				return
			}
			if get {phone_note_read(res, id); return}
			if r.method == .Put {phone_note_write(r, res, id); return}
		case "transcript": if get {transcript(r, res, id, surface); return}
		case "spoken":     if get {phone_ok(res, `{"turn":null,"text":null}`); return}
		case "diff":       if get {diff(res, id, surface); return}
		case "changes":    if get {phone_changes(r, res, id, surface); return}
		case "files":      if get {phone_session_files(r, res, id, surface); return}
		case "file":       if get {phone_file_get(c, r, res, id, surface); return}
		case "messages":   if get && surface == .Chat {phone_messages(r, res, id); return}
		case "approval", "answer", "stop", "unqueue", "plan", "steer", "edit-queued":
			if post && surface == .Chat {
				chat_op(r, res, id, s[3])
				return
			}
		}
	} else if len(s) == 5 {
		if s[3] == "preview" && r.method == .Get {
			phone_preview_tunnel(c, r, res, id, surface, s[4])
			return
		}
		if s[3] == "changes" && s[4] == "file" && get {
			phone_change_file(r, res, id, surface)
			return
		}
		if s[3] == "file" && s[4] == "info" && get {
			phone_file_info(r, res, id, surface)
			return
		}
		if s[3] == "messages" && s[4] == "stream" && get && surface == .Chat {
			phone_message_stream(c, r, res, id)
			return
		}
	} else if len(s) == 6 && s[3] == "attachment" && get && surface == .Chat {
		phone_attachment(c, r, res, id, s[4], s[5])
		return
	}
	not_found(r, res)
}

@(private = "file")
not_found :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	if r.method == .Other || r.method == .Delete do phone_error(res, 405, "method not allowed")
	else do phone_error(res, 404, "no such endpoint")
}

// A phone's camera opens the pairing link in Safari: say where it belongs.
@(private = "file")
phone_landing :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	if tok, has := phone_query(r, "token"); has && phone_token_valid(tok) { // out of the address bar and the history
		phone_ok(res, "")
		res.status = 303
		res.extra = "Location: /\r\n"
		if !sync.atomic_load(&g_phone.tailnet) && strings.index_byte(tok, ';') < 0 do res.extra = fmt.tprintf("Location: /\r\nSet-Cookie: diri_web_token=%s; HttpOnly; SameSite=Strict; Path=/; Max-Age=31536000\r\n", tok)
		return
	}
	phone_ok(res, `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Diri</title><style>body{font:17px -apple-system,sans-serif;margin:22vh 24px;max-width:30em;color-scheme:light dark}</style><h1 style="font-size:22px">Open this in Diri</h1><p>This link pairs the Diri app on your iPhone. Open Diri, choose <b>Scan pairing code</b>, and point it at the code on your Mac.</p>`)
	res.ctype = "text/html; charset=utf-8"
}

phone_body_json :: proc(r: ^Phone_Request) -> (json.Object, bool) {
	if len(r.body) == 0 do return nil, true
	if !phone_json_shallow(r.body) do return nil, false
	v, err := json.parse(r.body, allocator = context.temp_allocator)
	if err != .None do return nil, false
	o, ok := v.(json.Object)
	return o, ok
}

// The parser recurses: refuse nesting no phone sends before it can run out of stack.
phone_json_shallow :: proc(b: []u8) -> bool {
	depth := 0
	in_str := false
	for i := 0; i < len(b); i += 1 {
		switch b[i] {
		case '\\': if in_str do i += 1
		case '"': in_str = !in_str
		case '[', '{':
			if in_str do continue
			depth += 1
			if depth > 32 do return false
		case ']', '}': if !in_str do depth -= 1
		}
	}
	return true
}

@(private = "file")
need_json :: proc(r: ^Phone_Request, res: ^Phone_Response) -> (o: json.Object, ok: bool) {
	o, ok = phone_body_json(r)
	if !ok do phone_error(res, 400, "the request isn't valid JSON")
	return
}

phone_unavailable :: proc(res: ^Phone_Response) {
	phone_error(res, 503, "Diri is restarting on your Mac")
}

// ── The Mac ──────────────────────────────────────────────────────────────────

@(private = "file")
health :: proc(res: ^Phone_Response) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ok":true,"host":"Your Mac","daemon":"connected","socket":"`)
	strings.write_string(&sb, `","app":"odin","features":` + PHONE_FEATURES + `}`)
	phone_ok(res, strings.to_string(sb))
}

Phone_Arena :: struct {
	a: mem.Dynamic_Arena,
}

phone_arena_begin :: proc(a: ^mem.Dynamic_Arena) -> mem.Allocator {
	mem.dynamic_arena_init(a)
	return mem.dynamic_arena_allocator(a)
}

@(private = "file")
sessions :: proc(res: ^Phone_Response) {
	arena: mem.Dynamic_Arena
	al := phone_arena_begin(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	l, ok := phone_list_build(al)
	if !ok {
		phone_unavailable(res)
		return
	}
	sb := strings.builder_make(0, 16 * 1024, context.temp_allocator)
	phone_list_json(&sb, &l)
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
hosts :: proc(res: ^Phone_Response) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"hosts":[`)
	f := phone_files()
	for h, i in f.hosts {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"id":`)
		phone_json_str(&sb, h.name)
		strings.write_string(&sb, `,"name":`)
		phone_json_str(&sb, h.name)
		strings.write_string(&sb, `,"defaultCwd":"~"}`)
	}
	phone_files_done(f)
	strings.write_string(&sb, "]}")
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
Voice :: struct {
	set, on: bool,
}

@(private = "file")
voice :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	v: Voice
	if r.method == .Post {
		o, ok := need_json(r, res)
		if !ok do return
		b, has := o["readAloud"].(json.Boolean)
		if !has {
			phone_error(res, 400, "missing readAloud")
			return
		}
		v = {true, bool(b)}
	}
	reached := phone_on_main(&v, proc(d: ^Daemon, v: ^Voice) {
		if v.set && g_phone_cfg.read_aloud != v.on {
			g_phone_cfg.read_aloud = v.on
			phone_config_save()
		}
		v.on = g_phone_cfg.read_aloud
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	phone_ok(res, v.on ? `{"readAloud":true}` : `{"readAloud":false}`)
}

@(private = "file")
Move :: struct {
	id, before, after: string,
	ok: bool,
}

@(private = "file")
sidebar_move :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := need_json(r, res)
	if !ok do return
	str :: proc(o: json.Object, k: string) -> (string, bool, bool) { // value, present, well-formed
		v, has := o[k]
		if !has do return "", false, true
		if _, null := v.(json.Null); null do return "", false, true
		s, is := v.(json.String)
		return string(s), true, is && len(s) > 0
	}
	ses, has_s, ok_s := str(o, "session")
	prj, has_p, ok_p := str(o, "project")
	bef, has_b, ok_b := str(o, "before")
	aft, has_a, ok_a := str(o, "after")
	if has_s == has_p || (has_b && has_a) || !ok_s || !ok_p || !ok_b || !ok_a {
		phone_error(res, 400, "name one session or project, and at most one of before or after")
		return
	}
	_ = ses
	if has_s {
		phone_error(res, 409, "your Mac orders sessions by activity")
		return
	}
	m := Move{id = prj, before = bef, after = aft}
	reached := phone_on_main(&m, proc(d: ^Daemon, m: ^Move) {
		from, to := -1, len(d.state.groups) - 1
		for &g, i in d.state.groups do if phone_group_id(&g) == m.id do from = i
		if from < 0 do return
		for &g, i in d.state.groups {
			id := phone_group_id(&g)
			if len(m.before) > 0 && id == m.before do to = i > from ? i - 1 : i
			if len(m.after) > 0 && id == m.after do to = i > from ? i : i + 1
		}
		m.ok = true
		if from != to do phone_chat_line(d, fmt.tprintf(`{{"op":"reorder_group","from_idx":%d,"to_idx":%d}}`, from, to))
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	if !m.ok do phone_error(res, 409, "that project isn't on your Mac any more")
	else do phone_ok(res)
}

// ── Events ───────────────────────────────────────────────────────────────────

@(private = "file")
events :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response) {
	gen := sync.atomic_load(&g_phone.auth_gen)
	sub: Phone_Sub
	if !phone_sub_open(&sub, .Events, "") {
		phone_error(res, 503, "too many open connections")
		return
	}
	defer phone_sub_close(&sub)
	if !phone_stream_begin(c, res) do return
	if !phone_send_all(c.fd, "event: ready\ndata: {\"host\":\"Your Mac\"}\n\nevent: daemon\ndata: {\"state\":\"connected\"}\n\n") do return
	seen := make(map[string]u64)
	order: u64
	defer {
		for k in seen do delete(k)
		delete(seen)
	}
	first := true
	for {
		if !first {
			if phone_stream_wait(c, &sub, r, &gen) == .Gone do return
			diri_sleep_ms(200) // a burst of changes is one look at the list
			_ = sync.atomic_exchange(&sub.dirty, false)
		}
		free_all(context.temp_allocator)
		arena: mem.Dynamic_Arena
		l, ok := phone_list_build(phone_arena_begin(&arena))
		defer mem.dynamic_arena_destroy(&arena)
		if !ok do return
		sb := strings.builder_make(context.temp_allocator)
		live := make(map[string]bool, len(l.rows), context.temp_allocator)
		o := hash.fnv64a(transmute([]u8)l.projects)
		for row in l.rows {
			live[row.id] = true
			o = o * 1099511628211 ~ hash.fnv64a(transmute([]u8)row.id)
			old, had := seen[row.id]
			if had && old == row.hash do continue
			if had do seen[row.id] = row.hash
			else do seen[strings.clone(row.id)] = row.hash
			if first do continue
			data := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&data, `{{"seq":%d,"params":{{"session":%s}}}}`, phone_next_seq(), row.json)
			phone_sse_frame(&sb, had ? "session.updated" : "session.created", strings.to_string(data))
		}
		gone := make([dynamic]string, context.temp_allocator)
		for k in seen do if k not_in live do append(&gone, k)
		for k in gone {
			data := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&data, `{{"seq":%d,"params":{{"sessionID":`, phone_next_seq())
			phone_json_str(&data, k)
			strings.write_string(&data, "}}")
			phone_sse_frame(&sb, "session.removed", strings.to_string(data))
			delete_key(&seen, k)
			delete(k)
		}
		if !first && o != order do phone_sse_frame(&sb, "sidebar", "{}")
		order = o
		sync.mutex_lock(&g_phone.subs_mu)
		turns := sub.turns
		sub.turns = nil
		sync.mutex_unlock(&g_phone.subs_mu)
		for t in turns {
			data := strings.builder_make(context.temp_allocator)
			strings.write_string(&data, `{"sessionID":`)
			phone_json_str(&data, t.id)
			fmt.sbprintf(&data, `,"turn":%d,"spoken":null}`, t.turn)
			phone_sse_frame(&sb, "turn_finished", strings.to_string(data))
			delete(t.id)
		}
		delete(turns)
		first = false
		if strings.builder_len(sb) > 0 && !phone_send_all(c.fd, strings.to_string(sb)) do return
	}
}

// ── The terminal view ────────────────────────────────────────────────────────

@(private = "file")
chat_source :: proc(src: ^Phone_Source, g: ^Phone_Grid, first: bool) -> bool {
	return phone_chat_capture(src.chat, g)
}

@(private = "file")
stream :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	if surface == .Note {
		phone_error(res, 404, "a note has no terminal")
		return
	}
	src := Phone_Source{kind = .Term, id = strings.clone(id), frame_ms = PHONE_FRAME_MS, capture = phone_term_capture}
	defer delete(src.id)
	if surface == .Chat {
		src.kind, src.frame_ms, src.capture = .Chat, 40, chat_source
		src.chat = phone_chat_retain(src.id)
	}
	defer if src.chat != nil do phone_chat_release(src.chat)
	phone_stream(c, r, res, &src)
	if surface == .Term && res.stream do phone_refit_later(src.id)
}

// Opening it needs something the phone can't do: say what. 409 = on the Mac, 502 = about the host.
@(private = "file")
refused :: proc(res: ^Phone_Response, q: ^Phone_Term_Req) {
	phone_error(res, q.far ? 502 : 409, q.why)
}

@(private = "file")
screen :: proc(id: string, surface: Phone_Surface, grid: bool, res: ^Phone_Response) {
	g: Phone_Grid
	defer phone_grid_destroy(&g)
	ok := false
	switch surface {
	case .Chat:
		st := phone_chat_retain(id)
		ok = phone_chat_capture(st, &g)
		phone_chat_release(st)
	case .Term:
		q := Phone_Term_Req{id = id, grid = &g}
		ok = phone_term_do(&q) && q.found
		if ok && len(q.why) > 0 {
			refused(res, &q)
			return
		}
	case .Note, .None:
	}
	if !ok {
		phone_error(res, 404, "no such session")
		return
	}
	sb := strings.builder_make(0, 16 * 1024, context.temp_allocator)
	if grid do phone_snapshot_json(&sb, &g, g.history)
	else {
		strings.write_string(&sb, `{"text":`)
		phone_json_str(&sb, phone_grid_text(&g))
		fmt.sbprintf(&sb, `,"cols":%d,"rows":%d}}`, g.cols, g.rows)
	}
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
history :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	h := Phone_History{limit = 200}
	if v, has := phone_query(r, "limit"); has {
		n, ok := phone_parse_uint(v, 1 << 40)
		if !ok {
			phone_error(res, 400, "limit must be a number")
			return
		}
		h.limit = clamp(n, 1, 1000)
	}
	h.before = max(int) / 2
	if v, has := phone_query(r, "before"); has {
		n, ok := phone_parse_uint(v, 1 << 40)
		if !ok {
			phone_error(res, 400, "before must be a number")
			return
		}
		h.before = n
	}
	defer {
		delete(h.cells)
		delete(h.ends)
	}
	ok := false
	if h.before == max(int) / 2 do h.before = 1 << 40
	#partial switch surface {
	case .Chat:
		st := phone_chat_retain(id)
		ok = phone_chat_capture(st, nil, &h)
		phone_chat_release(st)
	case .Term:
		q := Phone_Term_Req{id = id, history = &h}
		ok = phone_term_do(&q) && q.found
		if ok && len(q.why) > 0 {
			refused(res, &q)
			return
		}
	}
	if !ok {
		phone_error(res, 404, "no such session")
		return
	}
	sb := strings.builder_make(0, 64 * 1024, context.temp_allocator)
	phone_history_json(&sb, &h)
	phone_ok(res, strings.to_string(sb))
}

PHONE_ONCE :: `{"ok":true,"once":true}`

// Batches being written right now: a resend that arrives meanwhile waits for the first to finish.
@(private = "file")
g_busy: struct {
	mu:   sync.Mutex,
	cond: sync.Cond,
	keys: [dynamic]string,
}

@(private = "file")
once_begin :: proc(key: string) -> (fresh: bool) {
	if len(key) == 0 do return true
	sync.mutex_guard(&g_busy.mu)
	for {
		if phone_ledger_has(key) do return false
		busy := false
		for k in g_busy.keys do if k == key do busy = true
		if !busy do break
		sync.cond_wait(&g_busy.cond, &g_busy.mu)
	}
	append(&g_busy.keys, strings.clone(key))
	return true
}

@(private = "file")
once_end :: proc(key: string) {
	if len(key) == 0 do return
	sync.mutex_guard(&g_busy.mu)
	for k, i in g_busy.keys do if k == key {
		delete(k)
		unordered_remove(&g_busy.keys, i)
		break
	}
	if len(g_busy.keys) == 0 {
		delete(g_busy.keys)
		g_busy.keys = nil
	}
	sync.cond_broadcast(&g_busy.cond)
}

phone_once_begin :: proc(key: string) -> bool {return once_begin(key)}
phone_once_end :: proc(key: string) {once_end(key)}

@(private = "file")
input :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	o, ok := need_json(r, res)
	if !ok do return
	data := json_obj_str(o, "data", "")
	bytes, derr := base64.decode(data, allocator = context.temp_allocator)
	if derr != nil || (len(data) > 0 && base64.encode(bytes, allocator = context.temp_allocator) != data) || !utf8.valid_string(string(bytes)) {
		phone_error(res, 400, "data must be base64 of UTF-8 text")
		return
	}
	batch := json_obj_str(o, "id", "")
	if len(batch) > 200 {
		phone_error(res, 400, "id is too long")
		return
	}
	if len(bytes) == 0 {
		phone_ok(res)
		return
	}
	key := len(batch) > 0 ? fmt.tprintf("%s/%s", id, batch) : ""
	if !once_begin(key) {
		phone_ok(res, PHONE_ONCE)
		return
	}
	defer once_end(key)
	type_into(res, id, surface, bytes, key)
	if res.status == 200 && len(key) > 0 do phone_ok(res, PHONE_ONCE)
}

@(private = "file")
type_into :: proc(res: ^Phone_Response, id: string, surface: Phone_Surface, bytes: []u8, ledger: string) {
	#partial switch surface {
	case .Chat:
		if phone_chat_input(id, bytes, ledger) do phone_ok(res)
		else do phone_error(res, 404, "no such session")
	case .Term:
		q := Phone_Term_Req{id = id, bytes = bytes, key = ledger, start = true}
		if !phone_term_do(&q) do phone_unavailable(res)
		else if q.found && len(q.why) > 0 do refused(res, &q)
		else if !q.found do phone_error(res, 404, "no such session")
		else if !q.ok do phone_error(res, 409, "this terminal has ended")
		else do phone_ok(res)
	case: phone_error(res, 400, "a note can't be typed into")
	}
}

phone_key_bytes :: proc(name: string) -> (string, bool) {
	switch name {
	case "enter":     return "\r", true
	case "escape":    return "\x1b", true
	case "tab":       return "\t", true
	case "shift-tab": return "\x1b[Z", true
	case "backspace": return "\x7f", true
	case "up":        return "\x1b[A", true
	case "down":      return "\x1b[B", true
	case "right":     return "\x1b[C", true
	case "left":      return "\x1b[D", true
	case "page-up":   return "\x1b[5~", true
	case "page-down": return "\x1b[6~", true
	case "ctrl-c":    return "\x03", true
	case "ctrl-d":    return "\x04", true
	case "ctrl-u":    return "\x15", true
	case "ctrl-r":    return "\x12", true
	case "alt-enter": return "\x1b\r", true
	case "yes":       return "y", true
	case "no":        return "n", true
	case "digit-1":   return "1", true
	case "digit-2":   return "2", true
	case "digit-3":   return "3", true
	}
	return "", false
}

@(private = "file")
key :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	o, ok := need_json(r, res)
	if !ok do return
	b, known := phone_key_bytes(json_obj_str(o, "key", ""))
	if !known {
		phone_error(res, 400, "unknown key")
		return
	}
	type_into(res, id, surface, transmute([]u8)b, "")
}

// The chat's model, as the Mac's own picker sets it: the next message goes to it.
@(private = "file")
chat_model :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	o, ok := need_json(r, res)
	if !ok do return
	if surface != .Chat {
		phone_error(res, 400, "only a chat has a model to change")
		return
	}
	q := Phone_Chat_Do{tid = id, op = .Model, text = json_obj_str(o, "model", ""), effort = json_obj_str(o, "effort", ""), speed = json_obj_str(o, "speed", "")}
	if !phone_on_main(&q, phone_chat_do) {
		phone_unavailable(res)
		return
	}
	switch {
	case !q.found: phone_error(res, 404, "no such session")
	case !q.done:  phone_error(res, 400, "that model isn't available on your Mac")
	case:          phone_ok(res)
	}
}

@(private = "file")
phone_req_cmd_id :: proc(r: ^Phone_Request, o: json.Object) -> (cid: string, ok: bool) {
	cid = cmd_queue_extract_id(o)
	if len(cid) == 0 do cid = strings.trim_space(phone_header(r, "x-diri-cmd-id"))
	if len(cid) == 0 do return "", true
	return cid, cmd_id_valid(cid)
}

@(private = "file")
phone_cmd_ok :: proc(res: ^Phone_Response, cid: string, duplicate := false) {
	if len(cid) == 0 {
		phone_ok(res)
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ok":true,"once":true`)
	if duplicate do strings.write_string(&sb, `,"duplicate":true`)
	strings.write_string(&sb, `,"cmdId":`)
	phone_json_str(&sb, cid)
	strings.write_byte(&sb, '}')
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
phone_cmd_queued :: proc(res: ^Phone_Response, cid: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ok":true,"queued":true,"cmdId":`)
	phone_json_str(&sb, cid)
	strings.write_byte(&sb, '}')
	phone_ok(res, strings.to_string(sb))
	res.status = 202
}

@(private = "file")
send :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	o, ok := need_json(r, res)
	if !ok do return
	cid, cid_ok := phone_req_cmd_id(r, o)
	if !cid_ok {
		phone_error(res, 400, "cmd_id must be 1 to 128 letters, digits, dots, colons, slashes or dashes")
		return
	}
	text := json_obj_str(o, "text", "")
	do_submit := json_obj_bool(o, "submit", true)
	mid := json_obj_str(o, "id", "")
	if len(mid) > 0 && !journal_jid_ok(mid) {
		phone_error(res, 400, "id must be 3 to 64 letters, digits, dots or dashes")
		return
	}
	mode := json_obj_str(o, "mode", "")
	if mode != "" && mode != "queue" && mode != "steer" {
		phone_error(res, 400, "mode is queue or steer")
		return
	}
	atts, aok := phone_attachment_paths(o)
	if !aok {
		phone_error(res, 400, "that picture isn't on your Mac any more")
		return
	}
	if len(text) == 0 && len(atts) == 0 {
		if surface == .Term && do_submit do type_into(res, id, surface, {'\r'}, "")
		else do phone_error(res, 400, "missing text")
		return
	}
	ledger_key := len(cid) > 0 ? cid : mid
	ledger := len(ledger_key) > 0 ? fmt.tprintf("%s/send/%s", id, ledger_key) : ""
	if !once_begin(ledger) {
		sent(res, mid, cid, true)
		return
	}
	defer once_end(ledger)
	#partial switch surface {
	case .Chat:
		if !do_submit {
			type_into(res, id, surface, transmute([]u8)strings.concatenate({"\x1b[200~", text, "\x1b[201~"}, context.temp_allocator), ledger)
			return
		}
		done := phone_chat_submit(id, text, mid, mode, atts, cid)
		defer delete(done.out_id)
		if !done.reached && len(cid) > 0 {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"op":"send","thread_id":`)
			phone_json_str(&sb, id)
			strings.write_string(&sb, `,"prompt":`)
			phone_json_str(&sb, text)
			strings.write_string(&sb, `,"mode":`)
			phone_json_str(&sb, len(mode) > 0 ? mode : "auto")
			if len(mid) > 0 {
				strings.write_string(&sb, `,"msg_id":`)
				phone_json_str(&sb, mid)
			}
			strings.write_string(&sb, `,"attachments":[`)
			for a, i in atts {
				if i > 0 do strings.write_byte(&sb, ',')
				phone_json_str(&sb, a)
			}
			strings.write_string(&sb, "]}")
			entry := Cmd_Queue_Entry{
				cmd_id           = cid,
				op               = .Send,
				thread_id        = id,
				payload_json     = strings.to_string(sb),
				require_existing = true,
			}
			if cmd_queue_append_offline(g_phone_cfg.path, entry) {
				phone_cmd_queued(res, cid)
				return
			}
			phone_unavailable(res)
			return
		}
		if !done.found {
			phone_error(res, 404, "no such session")
			return
		}
		phone_ledger_add(ledger)
		sent(res, done.out_id, cid, done.duplicate)
	case .Term:
		if len(atts) > 0 {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, text)
			for a in atts {
				if strings.builder_len(sb) > 0 do strings.write_byte(&sb, ' ')
				strings.write_string(&sb, a)
			}
			text = strings.to_string(sb)
		}
		phone_type_text(res, id, text, do_submit, ledger)
		if res.status == 200 && len(ledger_key) > 0 do phone_ok(res, PHONE_ONCE)
	case: phone_error(res, 400, "a note can't be messaged")
	}
}

// Text as a paste, so its line breaks don't submit, then Return.
phone_type_text :: proc(res: ^Phone_Response, id, text: string, submit: bool, ledger: string) {
	q := Phone_Term_Req{id = id, start = true}
	if !phone_term_do(&q) {
		phone_unavailable(res)
		return
	}
	if q.found && len(q.why) > 0 {
		refused(res, &q)
		return
	}
	t, _ := strings.replace_all(text_lf(text), "\n", "\r", context.temp_allocator)
	t, _ = strings.replace_all(t, "\x1b", "", context.temp_allocator)
	if q.paste do t = strings.concatenate({"\x1b[200~", t, "\x1b[201~"}, context.temp_allocator)
	type_into(res, id, .Term, transmute([]u8)t, submit ? "" : ledger)
	if res.status != 200 || !submit do return
	diri_sleep_ms(q.paste ? 60 : 20) // an agent's prompt takes the paste in before the Return
	type_into(res, id, .Term, {'\r'}, ledger)
}

@(private = "file")
sent :: proc(res: ^Phone_Response, mid: string, cid := "", duplicate := false) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ok":true,"once":true`)
	if duplicate do strings.write_string(&sb, `,"duplicate":true`)
	if len(cid) > 0 {
		strings.write_string(&sb, `,"cmdId":`)
		phone_json_str(&sb, cid)
	}
	strings.write_string(&sb, `,"messageId":`)
	phone_json_str(&sb, mid)
	strings.write_byte(&sb, '}')
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
resize_ :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	o, ok := need_json(r, res)
	if !ok do return
	cols, rows := json_obj_i64(o, "cols", 0), json_obj_i64(o, "rows", 0)
	if cols < 20 || cols > 500 || rows < 8 || rows > 300 {
		phone_error(res, 400, "cols must be 20 to 500 and rows 8 to 300")
		return
	}
	#partial switch surface {
	case .Chat: phone_chat_resize(id, int(cols), int(rows))
	case .Term:
		q := Phone_Term_Req{id = id, cols = int(cols), rows = int(rows)}
		if !phone_term_do(&q) {
			phone_unavailable(res)
			return
		}
		if q.found && len(q.why) > 0 {
			refused(res, &q)
			return
		}
	case:
		phone_error(res, 400, "a note has no terminal")
		return
	}
	phone_ok(res)
}

@(private = "file")
refit :: proc(res: ^Phone_Response, id: string, surface: Phone_Surface) {
	if surface == .Term {
		q := Phone_Term_Req{id = id, refit = true}
		_ = phone_term_do(&q)
	}
	phone_ok(res)
}

// A phone that vanishes (out of signal, app killed) never asks for the Mac's size back.
phone_refit_later :: proc(id: string) {
	for _ in 0 ..< 40 {
		if sync.atomic_load(&g_phone.stopping) do break
		diri_sleep_ms(250)
		if phone_watching(id) do return
	}
	if strings.has_prefix(id, REMOTE_ID_PREFIX) do return // the Mac sizes it when it re-attaches
	q := Phone_Term_Req{id = id, refit = true}
	_ = phone_term_do(&q)
}

phone_watching :: proc(id: string) -> bool {
	sync.mutex_guard(&g_phone.subs_mu)
	for s in g_phone.subs do if s.kind == .Term && s.id == id do return true
	return false
}

@(private = "file")
scroll :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	o, ok := need_json(r, res)
	if !ok do return
	up, has := o["up"].(json.Boolean)
	lines := int(json_obj_i64(o, "lines", 0))
	if !has || lines < 1 || lines > 60 {
		phone_error(res, 400, "up must be true or false and lines 1 to 60")
		return
	}
	if surface == .Term {
		q := Phone_Term_Req{id = id, wheel = bool(up) ? lines : -lines, col = int(clamp(json_obj_i64(o, "col", 0), 0, 499)), row = int(clamp(json_obj_i64(o, "row", 0), 0, 299))}
		if !phone_term_do(&q) {
			phone_unavailable(res)
			return
		}
	}
	phone_ok(res)
}

// ── Rows ─────────────────────────────────────────────────────────────────────

@(private = "file")
Mark :: struct {
	id:      string,
	surface: Phone_Surface,
	mark:    Phone_Mark,
	until:   i64,
	ok:      bool,
}

@(private = "file")
mark :: proc(res: ^Phone_Response, id: string, surface: Phone_Surface, m: Phone_Mark, until: i64 = 0) {
	if surface == .Term && m == .Seen {
		q := Phone_Term_Req{id = id, seen = true}
		if !strings.has_prefix(id, REMOTE_ID_PREFIX) do _ = phone_term_do(&q)
	}
	q := Mark{id = id, surface = surface, mark = m, until = until}
	reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Mark) {
		q.ok = phone_mark_row(d, q.id, q.surface, q.mark, q.until)
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	if q.ok do phone_ok(res)
	else do phone_error(res, 500, "couldn't save that on your Mac")
}

@(private = "file")
snooze_row :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	o, ok := need_json(r, res)
	if !ok do return
	until := json_obj_i64(o, "until", 0)
	if until <= 0 do mark(res, id, surface, .Wake, 0)
	else do mark(res, id, surface, .Snooze, until)
}

@(private = "file")
chat_pin :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string) {
	o, ok := need_json(r, res)
	if !ok do return
	on, has := o["pinned"].(json.Boolean)
	if !has {
		phone_error(res, 400, "missing pinned")
		return
	}
	q := Phone_Chat_Do{tid = id, op = .Pin, decision = bool(on) ? "1" : "0"}
	if !phone_on_main(&q, phone_chat_do) {
		phone_unavailable(res)
		return
	}
	if !q.found do phone_error(res, 404, "no such session")
	else do phone_ok(res)
}

@(private = "file")
chat_rename :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string) {
	o, ok := need_json(r, res)
	if !ok do return
	title := phone_clip(strings.trim_space(json_obj_str(o, "title", "")), 200)
	if len(title) == 0 {
		phone_error(res, 400, "title must not be empty")
		return
	}
	q := Phone_Chat_Do{tid = id, op = .Rename, text = title}
	if !phone_on_main(&q, phone_chat_do) {
		phone_unavailable(res)
		return
	}
	if !q.found do phone_error(res, 404, "no such session")
	else do phone_ok(res)
}

@(private = "file")
chat_permission :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string) {
	o, ok := need_json(r, res)
	if !ok do return
	mode := json_obj_str(o, "mode", "")
	if perm_mode_parse(mode) == .Unset {
		phone_error(res, 400, "mode must be full, auto, ask or plan")
		return
	}
	q := Phone_Chat_Do{tid = id, op = .Permission, text = mode}
	if !phone_on_main(&q, phone_chat_do) {
		phone_unavailable(res)
		return
	}
	if !q.found do phone_error(res, 404, "no such session")
	else do phone_ok(res)
}

@(private = "file")
settle :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	o, ok := need_json(r, res)
	if !ok do return
	on, has := o["settled"].(json.Boolean)
	if !has {
		phone_error(res, 400, "missing settled")
		return
	}
	mark(res, id, surface, bool(on) ? .Settle : .Unsettle)
}

@(private = "file")
Close_Row :: struct {
	id:   string,
	note: bool,
	told: bool,
}

// Closing from the phone is closing the tab on the Mac: a chat goes to the history, a note's file
// stays, and while the app runs ⌘Z brings them back. What runs in a terminal ends.
@(private = "file")
kill :: proc(res: ^Phone_Response, id: string, surface: Phone_Surface) {
	if surface == .Chat {
		q := Phone_Chat_Do{tid = id, op = .Close}
		if !phone_on_main(&q, phone_chat_do) do phone_unavailable(res)
		else do phone_ok(res)
		return
	}
	remote := strings.has_prefix(id, REMOTE_ID_PREFIX)
	q := Close_Row{id = id, note = surface == .Note}
	reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Close_Row) {
		q.told = phone_tell_app(d, "close", q.note || strings.has_prefix(q.id, REMOTE_ID_PREFIX) ? "id" : "dt", q.id)
		if !q.told && q.note {
			nc := Notes_Closed{dir = phone_notes_dir()}
			notes_closed_add(&nc, q.id, "")
			phone_notes_closed_free(&nc)
		}
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	if !q.told && surface == .Term {
		t := Phone_Term_Req{id = id, end_it = true}
		_ = phone_term_do(&t)
		if remote do phone_remote_forget(id[len(REMOTE_ID_PREFIX):])
		phone_d1_close(id)
	}
	phone_list_changed()
	phone_ok(res)
}

// ── Transcript and diff ──────────────────────────────────────────────────────

@(private = "file")
Transcript :: struct {
	id:    string,
	limit: int,
	json:  strings.Builder, // heap
}

@(private = "file")
transcript :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	q := Transcript{id = id, limit = 20}
	if v, has := phone_query(r, "limit"); has do if n, ok := phone_parse_uint(v, 1 << 30); ok do q.limit = clamp(n, 1, 100)
	if surface == .Chat {
		q.json = strings.builder_make()
		defer strings.builder_destroy(&q.json)
		reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Transcript) {
			ti := store_find_thread(&d.state, q.id)
			if ti < 0 do return
			th := &d.state.threads[ti]
			strings.write_string(&q.json, `{"available":true,"turns":[`)
			turn := 0
			n := len(th.messages)
			for &m, i in th.messages {
				if !m.from_user do turn += 1
				if i < n - q.limit do continue
				if len(m.text) == 0 && i == n - 1 do continue // nothing said yet
				if strings.builder_len(q.json) > len(`{"available":true,"turns":[`) do strings.write_byte(&q.json, ',')
				strings.write_string(&q.json, m.from_user ? `{"role":"user","text":` : `{"role":"agent","text":`)
				phone_json_str(&q.json, m.from_user ? prompt_strip_side(m.text) : m.text)
				if m.from_user do strings.write_string(&q.json, `,"turn":null}`)
				else do fmt.sbprintf(&q.json, `,"turn":%d}`, turn)
			}
			strings.write_string(&q.json, "]}")
		})
		if !reached {
			phone_unavailable(res)
			return
		}
		phone_ok(res, strings.to_string(q.json))
		return
	}
	lines: [dynamic]Dup_Line
	defer {
		for l in lines do delete(l.text)
		delete(lines)
	}
	found := false
	e, unopened := phone_d1_entry(id)
	for t in phone_term_rows() do if t.id == id {
		e.agent, e.resume, e.cwd, unopened = t.launch, t.resume, t.cwd, true
	}
	if unopened && len(e.resume) > 0 {
		if path, why := dup_transcript_find(e.agent, e.resume, e.cwd); why == .None do _, _, found = dup_read_transcript(path, e.agent, 0, &lines)
	}
	if !found {
		phone_ok(res, `{"available":false,"turns":[]}`)
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"available":true,"turns":[`)
	turn := 0
	for l, i in lines {
		if !l.user do turn += 1
		if i < len(lines) - q.limit do continue
		if i > max(0, len(lines) - q.limit) do strings.write_byte(&sb, ',')
		strings.write_string(&sb, l.user ? `{"role":"user","text":` : `{"role":"agent","text":`)
		phone_json_str(&sb, l.text)
		if l.user do strings.write_string(&sb, `,"turn":null}`)
		else do fmt.sbprintf(&sb, `,"turn":%d}`, turn)
	}
	strings.write_string(&sb, "]}")
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
Where :: struct {
	id, cwd, host: string, // heap
}

phone_session_dir :: proc(id: string, surface: Phone_Surface) -> (cwd, host: string) {
	#partial switch surface {
	case .Chat:
		q := Where{id = id}
		_ = phone_on_main(&q, proc(d: ^Daemon, q: ^Where) {
			if ti := store_find_thread(&d.state, q.id); ti >= 0 do q.cwd, q.host = strings.clone(d.state.threads[ti].cwd), strings.clone(d.state.threads[ti].host)
		})
		cwd, host = strings.clone(q.cwd, context.temp_allocator), strings.clone(q.host, context.temp_allocator)
		delete(q.cwd)
		delete(q.host)
	case .Term:
		if strings.has_prefix(id, REMOTE_ID_PREFIX) {
			rec, _ := phone_remote_record(id[len(REMOTE_ID_PREFIX):])
			return rec.cwd, rec.host
		}
		for t in phone_term_rows() do if t.id == id do return t.cwd, ""
		e, _ := phone_d1_entry(id)
		return e.cwd, ""
	}
	return
}

PHONE_PATCH_MAX :: 600_000

@(private = "file")
diff :: proc(res: ^Phone_Response, id: string, surface: Phone_Surface) {
	cwd, host := phone_session_dir(id, surface)
	if len(host) > 0 {
		phone_error(res, 404, "changes on a host aren't available on the phone yet")
		return
	}
	top, ok := cp_git(cwd, {"rev-parse", "--show-toplevel"})
	if len(cwd) == 0 || !ok {
		phone_error(res, 404, "not a git repository")
		return
	}
	from, _, _, err := diff_resolve_range(top, id, .Uncommitted)
	if len(err) > 0 {
		phone_error(res, 404, err)
		return
	}
	patch, _ := diff_git_patch(top, from, "")
	all := strings.concatenate({patch, len(patch) > 0 && !strings.has_suffix(patch, "\n") ? "\n" : "", diff_untracked_patch(top)}, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"patch":`)
	phone_json_str(&sb, phone_clip(all, PHONE_PATCH_MAX))
	strings.write_string(&sb, `,"repoRoot":`)
	phone_json_str(&sb, top)
	fmt.sbprintf(&sb, `,"truncated":%v}`, len(all) > PHONE_PATCH_MAX)
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
scope_of :: proc(r: ^Phone_Request, id: string, top: string) -> (from, to, err: string) {
	v, _ := phone_query(r, "scope")
	_from, _to, _, e := diff_resolve_range(top, id, v == "turn" ? .Turn : .Uncommitted)
	return _from, _to, e
}

@(private = "file")
changes_top :: proc(res: ^Phone_Response, id: string, surface: Phone_Surface) -> (top: string, ok: bool) {
	cwd, host := phone_session_dir(id, surface)
	if len(host) > 0 {
		phone_error(res, 404, "changes on a host aren't available on the phone yet")
		return
	}
	if len(cwd) > 0 do top, ok = cp_git(cwd, {"rev-parse", "--show-toplevel"})
	if !ok do phone_error(res, 404, "not a git repository")
	return
}

phone_changes :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	top, ok := changes_top(res, id, surface)
	if !ok do return
	sb := strings.builder_make(context.temp_allocator)
	from, to, err := scope_of(r, id, top)
	if len(err) > 0 {
		phone_ok(res, `{"base":"","files":[]}`)
		return
	}
	strings.write_string(&sb, `{"base":`)
	phone_json_str(&sb, len(to) > 0 ? "turn" : "HEAD")
	strings.write_string(&sb, `,"files":[`)
	num, _ := diff_git_numstat(top, from, to)
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "diff", "--no-color", "--no-ext-diff", "--find-renames", "--name-status", "-z", from)
	if len(to) > 0 do append(&args, to)
	ns, _ := cp_git(top, args[:])
	kinds := make(map[string]string, 64, context.temp_allocator)
	rest := ns
	for tok in strings.split_iterator(&rest, "\x00") {
		if len(tok) == 0 do continue
		path, _ := strings.split_iterator(&rest, "\x00")
		k := "modified"
		switch tok[0] {
		case 'A': k = "added"
		case 'D': k = "deleted"
		case 'R', 'C':
			k = "renamed"
			path, _ = strings.split_iterator(&rest, "\x00")
		}
		kinds[path] = k
	}
	n := 0
	for e in diff_parse_numstat(num) {
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		strings.write_string(&sb, `{"path":`)
		phone_json_str(&sb, e.path)
		if len(e.old_path) > 0 {
			strings.write_string(&sb, `,"oldPath":`)
			phone_json_str(&sb, e.old_path)
		}
		k := kinds[e.path]
		fmt.sbprintf(&sb, `,"status":"%s","added":%d,"removed":%d,"binary":%v}`, len(k) > 0 ? k : "modified", max(e.additions, 0), max(e.deletions, 0), e.binary)
	}
	if len(to) == 0 {
		un, _ := cp_git(top, {"ls-files", "-z", "--others", "--exclude-standard", "--full-name", "--", ":/"})
		for path in strings.split_iterator(&un, "\x00") {
			if len(path) == 0 || path[len(path) - 1] == '/' || n >= 2000 do continue
			if n > 0 do strings.write_byte(&sb, ',')
			n += 1
			lines, bin := 0, false
			if fi, serr := os.lstat(fmt.tprintf("%s/%s", top, path), context.temp_allocator); serr == nil && fi.type == .Regular && fi.size <= DIFF_FILE_MAX_BYTES {
				if data, rerr := os.read_entire_file(fi.fullpath, context.allocator); rerr == nil {
					bin = slice.contains(data[:min(len(data), 8000)], 0)
					if !bin do lines = strings.count(string(data), "\n") + (len(data) > 0 && data[len(data) - 1] != '\n' ? 1 : 0)
					delete(data)
				}
			}
			strings.write_string(&sb, `{"path":`)
			phone_json_str(&sb, path)
			fmt.sbprintf(&sb, `,"status":"untracked","added":%d,"removed":0,"binary":%v}`, lines, bin)
		}
	}
	strings.write_string(&sb, "]}")
	phone_ok(res, strings.to_string(sb))
}

phone_change_file :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	path, _ := phone_query(r, "path")
	if len(path) == 0 || path[0] == '/' || strings.contains(path, "\x00") || strings.contains(path, "..") && slice.contains(strings.split(path, "/", context.temp_allocator), "..") {
		phone_error(res, 400, "path must be a file in the repository")
		return
	}
	top, ok := changes_top(res, id, surface)
	if !ok do return
	from, to, err := scope_of(r, id, top)
	if len(err) > 0 {
		phone_error(res, 404, err)
		return
	}
	args := make([dynamic]string, context.temp_allocator)
	base := DIFF_GIT_DIFF_ARGS
	append(&args, ..base[:])
	append(&args, "--patch", from)
	if len(to) > 0 do append(&args, to)
	append(&args, "--", fmt.tprintf(":(top,literal)%s", path))
	if old, has := phone_query(r, "oldPath"); has && len(old) > 0 do append(&args, fmt.tprintf(":(top,literal)%s", old))
	patch, _ := cp_git(top, args[:])
	if len(patch) == 0 && len(to) == 0 { // untracked: only a file git itself lists, so never one outside
		un, _ := cp_git(top, {"ls-files", "-z", "--others", "--exclude-standard", "--full-name", "--", fmt.tprintf(":(top,literal)%s", path)})
		if strings.trim_right(un, "\x00") == path {
			all := diff_untracked_patch(top)
			head := fmt.tprintf("diff --git a/%s b/%s\n", path, path)
			if i := strings.index(all, head); i >= 0 {
				j := strings.index(all[i + len(head):], "\ndiff --git a/")
				patch = j >= 0 ? all[i:i + len(head) + j + 1] : all[i:]
			}
		}
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"patch":`)
	phone_json_str(&sb, phone_clip(patch, PHONE_PATCH_MAX))
	fmt.sbprintf(&sb, `,"truncated":%v}`, len(patch) > PHONE_PATCH_MAX)
	phone_ok(res, strings.to_string(sb))
}

// ── Answering and stopping ───────────────────────────────────────────────────

@(private = "file")
chat_op :: proc(r: ^Phone_Request, res: ^Phone_Response, id, what: string) {
	o, ok := need_json(r, res)
	if !ok do return
	cid, cid_ok := phone_req_cmd_id(r, o)
	if !cid_ok {
		phone_error(res, 400, "cmd_id must be 1 to 128 letters, digits, dots, colons, slashes or dashes")
		return
	}
	q := Phone_Chat_Do{tid = id, item = json_obj_str(o, "id", ""), cmd_id = cid}
	gone := "already answered"
	switch what {
	case "approval":
		q.op, q.decision = .Approve, json_obj_str(o, "decision", "")
		if len(q.item) == 0 || (q.decision != "allow" && q.decision != "always" && q.decision != "deny") {
			phone_error(res, 400, "decision is allow, always or deny")
			return
		}
		if q.decision == "deny" do q.text = phone_clip(json_obj_str(o, "message", ""), 8000)
	case "answer":
		if len(q.item) == 0 {
			phone_error(res, 400, "missing id")
			return
		}
		if json_obj_bool(o, "dismiss", false) {
			q.op = .Dismiss
			break
		}
		q.op = .Answer
		arr, is := o["answers"].(json.Array)
		if !is || len(arr) == 0 || len(arr) > ASK_MAX_QUESTIONS {
			phone_error(res, 400, "missing answers")
			return
		}
		named := make([dynamic]string, context.temp_allocator)
		q.answers = make([]string, len(arr), context.temp_allocator)
		for e, i in arr {
			ao, _ := e.(json.Object)
			append(&named, json_obj_str(ao, "question", ""))
			q.answers[i] = strings.trim_space(json_obj_str(ao, "text", ""))
			if len(q.answers[i]) > 0 do continue
			labels := make([dynamic]string, context.temp_allocator)
			la, _ := ao["labels"].(json.Array)
			for l in la do if ls, isl := l.(json.String); isl do append(&labels, string(ls))
			q.answers[i] = strings.join(labels[:], ", ", context.temp_allocator)
		}
		q.keys = nil
		if !order_answers(id, &q, named[:]) {
			if len(cid) > 0 {
				// If the daemon is mid-restart, queue durably instead of dropping with 409.
				probe := Phone_Chat_Do{tid = id, op = .Answer, cmd_id = cid}
				if !phone_on_main(&probe, proc(d: ^Daemon, p: ^Phone_Chat_Do) {
					p.reached = true
					p.duplicate = cmd_queue_is_processed(&d.cmd_queue, p.cmd_id)
				}) {
					sb := strings.builder_make(context.temp_allocator)
					strings.write_string(&sb, `{"op":"ask_answer","thread_id":`)
					phone_json_str(&sb, id)
					strings.write_string(&sb, `,"id":`)
					phone_json_str(&sb, q.item)
					strings.write_string(&sb, `,"answers":[`)
					for a, i in q.answers {
						if i > 0 do strings.write_byte(&sb, ',')
						phone_json_str(&sb, a)
					}
					strings.write_string(&sb, "]}")
					if cmd_queue_append_offline(g_phone_cfg.path, Cmd_Queue_Entry{
						cmd_id       = cid,
						op           = .Answer,
						thread_id    = id,
						item_id      = q.item,
						payload_json = strings.to_string(sb),
					}) {
						phone_cmd_queued(res, cid)
						return
					}
				} else if probe.duplicate {
					phone_cmd_ok(res, cid, true)
					return
				}
			}
			phone_error(res, 409, gone)
			return
		}
	case "stop": q.op = .Stop
	case "unqueue":
		q.op, q.item = .Unqueue, json_obj_str(o, "messageId", "")
		gone = "already sent"
	case "steer":
		q.op, q.item = .Steer_Queued, json_obj_str(o, "messageId", "")
		gone = "already sent"
	case "edit-queued":
		q.op, q.item = .Edit_Queued, json_obj_str(o, "messageId", "")
		q.text = strings.trim_space(json_obj_str(o, "text", ""))
		if len(q.item) == 0 || len(q.text) == 0 {
			phone_error(res, 400, "messageId and text are required")
			return
		}
		gone = "already sent"
	case "plan":
		act := json_obj_str(o, "action", "")
		switch act {
		case "approve": q.op = .Plan_Approve
		case "dismiss": q.op = .Plan_Dismiss
		case:
			phone_error(res, 400, "action must be approve or dismiss")
			return
		}
		gone = "no pending plan"
	}
	if !phone_on_main(&q, phone_chat_do) {
		if len(cid) > 0 {
			sb := strings.builder_make(context.temp_allocator)
			cmd_op: Cmd_Op
			switch what {
			case "approval":
				cmd_op = .Approval_Decide
				strings.write_string(&sb, `{"op":"approval_decide","thread_id":`)
				phone_json_str(&sb, id)
				strings.write_string(&sb, `,"id":`)
				phone_json_str(&sb, q.item)
				strings.write_string(&sb, `,"decision":`)
				phone_json_str(&sb, q.decision)
				if len(q.text) > 0 {
					strings.write_string(&sb, `,"note":`)
					phone_json_str(&sb, q.text)
				}
				strings.write_byte(&sb, '}')
			case "answer":
				cmd_op = .Answer
				strings.write_string(&sb, q.op == .Dismiss ? `{"op":"ask_dismiss","thread_id":` : `{"op":"ask_answer","thread_id":`)
				phone_json_str(&sb, id)
				strings.write_string(&sb, `,"id":`)
				phone_json_str(&sb, q.item)
				if q.op == .Answer {
					strings.write_string(&sb, `,"answers":[`)
					for a, i in q.answers {
						if i > 0 do strings.write_byte(&sb, ',')
						phone_json_str(&sb, a)
					}
					strings.write_byte(&sb, ']')
				}
				strings.write_byte(&sb, '}')
			case "stop":
				cmd_op = .Stop
				strings.write_string(&sb, `{"op":"stop","thread_id":`)
				phone_json_str(&sb, id)
				strings.write_byte(&sb, '}')
			case "steer":
				cmd_op = .Steer
				strings.write_string(&sb, `{"op":"steer_queued","thread_id":`)
				phone_json_str(&sb, id)
				if len(q.item) > 0 {
					strings.write_string(&sb, `,"queue_id":`)
					phone_json_str(&sb, q.item)
				}
				strings.write_byte(&sb, '}')
			}
			if cmd_op != .Unknown && cmd_queue_append_offline(g_phone_cfg.path, Cmd_Queue_Entry{
				cmd_id       = cid,
				op           = cmd_op,
				thread_id    = id,
				item_id      = q.item,
				payload_json = strings.to_string(sb),
			}) {
				phone_cmd_queued(res, cid)
				return
			}
		}
		phone_unavailable(res)
		return
	}
	if q.duplicate do phone_cmd_ok(res, cid, true)
	else if !q.found do phone_error(res, 404, "no such session")
	else if !q.done do phone_error(res, 409, gone)
	else do phone_cmd_ok(res, cid, false)
}

// Answers go back in the order the questions were asked, whatever order the phone sent them in.
@(private = "file")
Order :: struct {
	id, item: string,
	named, answers, out: []string,
	ok: bool,
}

@(private = "file")
order_answers :: proc(id: string, q: ^Phone_Chat_Do, named: []string) -> bool {
	o := Order{id = id, item = q.item, named = named, answers = q.answers, out = make([]string, ASK_MAX_QUESTIONS, context.temp_allocator)}
	n := 0
	_ = n
	_ = phone_on_main(&o, proc(d: ^Daemon, o: ^Order) {
		ti := store_find_thread(&d.state, o.id)
		if ti < 0 do return
		p := &d.state.threads[ti].pending_ask
		if !pending_ask_active(p) || p.id != o.item do return
		o.ok = true
		for &x, i in p.questions {
			for name, j in o.named do if name == x.question do o.out[i] = o.answers[j]
			if len(o.out[i]) == 0 && i < len(o.answers) && len(o.named[i]) == 0 do o.out[i] = o.answers[i]
		}
	})
	q.answers = o.out
	return o.ok
}

// ── Pictures ─────────────────────────────────────────────────────────────────

@(private = "file")
upload_dir :: proc() -> string {
	return fmt.tprintf("%s/phone-uploads", phone_data_dir())
}

@(private = "file")
image_ext :: proc(b: []u8) -> string { // from the bytes, not from what the request claims
	if len(b) > 12 {
		if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF do return "jpg"
		if string(b[:8]) == "\x89PNG\r\n\x1a\n" do return "png"
		if string(b[:4]) == "GIF8" do return "gif"
		if string(b[:4]) == "RIFF" && string(b[8:12]) == "WEBP" do return "webp"
		if string(b[4:8]) == "ftyp" && (string(b[8:11]) == "hei" || string(b[8:12]) == "mif1") do return "heic"
	}
	return ""
}

phone_image_type :: proc(path: string) -> string {
	i := strings.last_index_byte(path, '.')
	switch i < 0 ? "" : strings.to_lower(path[i + 1:], context.temp_allocator) {
	case "jpg", "jpeg": return "image/jpeg"
	case "png": return "image/png"
	case "gif": return "image/gif"
	case "webp": return "image/webp"
	case "heic": return "image/heic"
	}
	return ""
}

phone_upload :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	ext := image_ext(r.body)
	if len(ext) == 0 {
		phone_error(res, 400, "send a JPEG, PNG, GIF, WebP or HEIC picture")
		return
	}
	dir := upload_dir()
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	b: [16]u8
	crypto.rand_bytes(b[:]) // the system's random source; Windows has no /dev/urandom
	id := fmt.tprintf("%016x%016x.%s", (^u64)(&b[0])^, (^u64)(&b[8])^, ext)
	if diri_atomic_write_file(strings.clone_to_cstring(fmt.tprintf("%s/%s", dir, id), context.temp_allocator), raw_data(r.body), i32(len(r.body))) != 0 {
		phone_error(res, 500, "couldn't save the picture")
		return
	}
	phone_ok(res, fmt.tprintf(`{{"id":"%s","url":"/api/upload/%s"}}`, id, id))
}

@(private = "file")
upload_path :: proc(id: string) -> (string, bool) {
	if len(id) < 35 || len(id) > 38 || id[32] != '.' do return "", false
	for c in transmute([]u8)id do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || c == '.') do return "", false
	p := fmt.tprintf("%s/%s", upload_dir(), id)
	return p, os.is_file(p)
}

phone_upload_get :: proc(id: string, res: ^Phone_Response) {
	p, ok := upload_path(id)
	if !ok {
		phone_error(res, 404, "no such picture")
		return
	}
	phone_send_image(res, p)
}

phone_send_image :: proc(res: ^Phone_Response, path: string) {
	ctype := phone_image_type(path)
	fi, err := os.stat(path, context.temp_allocator)
	if len(ctype) == 0 || err != nil || fi.type != .Regular || fi.size > PHONE_UPLOAD_MAX {
		phone_error(res, 404, "no such picture")
		return
	}
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil {
		phone_error(res, 404, "no such picture")
		return
	}
	res.status, res.ctype = 200, ctype
	res.body = slice.to_dynamic(data, context.temp_allocator)
}

// "attachments": ["<upload id>"] as files on this Mac. Only uploads: a path is never taken as one.
phone_attachment_paths :: proc(o: json.Object) -> ([]string, bool) {
	arr, _ := o["attachments"].(json.Array)
	out := make([dynamic]string, 0, len(arr), context.temp_allocator)
	for e in arr {
		s, _ := e.(json.String)
		p, ok := upload_path(string(s))
		if !ok || len(out) >= COMPOSER_MAX_ATTACHMENTS do return nil, false
		append(&out, p)
	}
	return out[:], true
}

@(private = "file")
Attach :: struct {
	id, mid: string,
	n:       int,
	path:    string, // heap
}

// An attachment in a conversation, named by its message: images, videos, HTML, PDFs, files.
phone_attachment :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response, id, mid, n: string) {
	k, ok := phone_parse_uint(n, 1000)
	q := Attach{id = id, mid = mid, n = k}
	if !ok do q.n = max(int)
	_ = phone_on_main(&q, proc(d: ^Daemon, q: ^Attach) {
		ti := store_find_thread(&d.state, q.id)
		if ti < 0 do return
		for &m, i in d.state.threads[ti].messages do if phone_msg_id(&m, i) == q.mid && q.n < len(m.attachments) do q.path = strings.clone(m.attachments[q.n])
	})
	defer delete(q.path)
	if len(q.path) == 0 do phone_error(res, 404, "no such attachment")
	else do phone_send_file(c, r, res, q.path)
}
