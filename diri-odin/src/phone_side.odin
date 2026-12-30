package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// Side chats asked from the phone ("sideChat" in /api/health's features and on the rows of the chats
// that can be asked). What they are and how they are answered is side_chat.odin's and
// side_chat_daemon.odin's; the Mac's own live in its app, which this process can't see.
//
// The phone's live here, one per chat, until Diri quits or phone access is turned off. So a question
// the phone sent is answered whether or not it is still connected, and the answer waits for it. The
// phone names each question, and the same name twice is one question. A newer daemon takes them over.
//
//   GET  /api/session/<id>/side        {"seq","model":{…},"items":[{"id","quote","question","agent",
//                                      "state","answer" or "error"}]}
//   POST /api/session/<id>/side/ask    {"id","question","quote","again"} -> the same
//   POST /api/session/<id>/side/model  {"model","effort","speed"}        -> the same
//
// The chat's message stream says the same in a `side` event whenever it changes, and on connecting.

PHONE_SIDES_MAX      :: 32 // side chats; the one unused longest goes first
PHONE_SIDE_ITEMS_MAX :: 40
@(private = "file")
QUESTION_MAX :: 64 << 10
@(private = "file")
QUOTE_KEEP :: 16 << 10 // more than is sent (SIDE_QUOTE_SEND_MAX), so the cut is still marked there

@(private = "file")
Side :: struct {
	chat: ^Side_Thread,
	ver:  u64,
	used: i64,
}

@(private = "file")
g_sides: [dynamic]Side // daemon loop only

phone_sides_reset :: proc() {
	for s in g_sides do side_thread_free(s.chat)
	delete(g_sides)
	g_sides = nil
}

@(private = "file")
find :: proc(tid: string, make_it := false) -> ^Side {
	for &s in g_sides do if s.chat.tid == tid {
		s.used = dterm_now_ms()
		return &s
	}
	if !make_it do return nil
	if len(g_sides) >= PHONE_SIDES_MAX {
		old := -1
		for s, i in g_sides do if !side_waits(s.chat) && (old < 0 || s.used < g_sides[old].used) do old = i
		if old >= 0 {
			side_thread_free(g_sides[old].chat)
			unordered_remove(&g_sides, old)
		}
	}
	c := new(Side_Thread)
	c.tid = strings.clone(tid)
	append(&g_sides, Side{chat = c, used = dterm_now_ms()})
	return &g_sides[len(g_sides) - 1]
}

@(private = "file")
changed :: proc(s: ^Side) {
	s.ver = phone_next_seq()
	phone_notify(.Chat, s.chat.tid)
}

// 0 = this chat has none.
phone_side_version :: proc(tid: string) -> u64 {
	for s in g_sides do if s.chat.tid == tid do return s.ver
	return 0
}

// What it answers with: its own once one was picked, else its chat's.
@(private = "file")
settings :: proc(d: ^Daemon, tid: string) -> ^Store_Thread {
	for s in g_sides do if s.chat.tid == tid && s.chat.picked do return &s.chat.own
	ti := store_find_thread(&d.state, tid)
	return ti >= 0 ? &d.state.threads[ti] : nil
}

phone_side_json :: proc(sb: ^strings.Builder, d: ^Daemon, tid: string) {
	th := settings(d, tid)
	spec := model_spec_by_id(side_model_of(th))
	fmt.sbprintf(sb, `{{"seq":%d,"model":{{"id":`, phone_side_version(tid))
	phone_json_str(sb, spec.id)
	phone_row_str(sb, "label", spec.label)
	phone_row_str(sb, "provider", phone_provider_id(spec.provider))
	if e := chat_effort(th, spec); e != .Default do phone_row_str(sb, "effort", effort_key(e))
	if tier, on := speed_for_spec(spec, th); on do phone_row_str(sb, "speed", tier.id)
	strings.write_string(sb, `},"items":[`)
	if s := find(tid); s != nil do for &it, i in s.chat.items {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"id":`)
		phone_json_str(sb, it.id)
		if len(it.quote) > 0 do phone_row_str(sb, "quote", it.quote)
		phone_row_str(sb, "question", it.question)
		phone_row_str(sb, "agent", phone_provider_id(it.by))
		switch {
		case len(it.answer) > 0: phone_row_str(sb, "answer", it.answer)
		case len(it.error) > 0:  phone_row_str(sb, "error", it.error)
		}
		phone_row_str(sb, "state", len(it.answer) > 0 ? "done" : len(it.error) > 0 ? "failed" : "waiting")
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, "]}")
}

// From side_chat_daemon.odin, for every side question: the Mac app's own are not here.
phone_side_take :: proc(tid, id, text, error: string) {
	for &s in g_sides do if s.chat.tid == tid do for &it in s.chat.items {
		if it.id != id || !side_item_waits(&it) do continue
		it.answer = strings.clone(text)
		if len(it.answer) == 0 do it.error = strings.clone(len(error) > 0 ? error : side_failed(it.by))
		changed(&s)
		return
	}
}

// ── Requests ─────────────────────────────────────────────────────────────────

@(private = "file")
Ask :: struct {
	tid, id, question, quote, again: string,
	model, effort, speed:            string,
	status: int,
	why:    string,
	sb:     strings.Builder, // heap
}

phone_side_get :: proc(res: ^Phone_Response, id: string) {
	q := Ask{tid = id}
	answer(res, &q, proc(d: ^Daemon, q: ^Ask) {
		if can_ask(d, q) != nil do phone_side_json(&q.sb, d, q.tid)
	})
}

phone_side_post :: proc(r: ^Phone_Request, res: ^Phone_Response, id, what: string) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	q := Ask{tid = id}
	if what == "model" {
		q.model, q.effort, q.speed = json_obj_str(o, "model", ""), json_obj_str(o, "effort", ""), json_obj_str(o, "speed", "")
		answer(res, &q, side_pick)
		return
	}
	q.id, q.again = json_obj_str(o, "id", ""), json_obj_str(o, "again", "")
	q.question = strings.trim_space(text_lf(json_obj_str(o, "question", "")))
	q.quote = strings.trim_space(text_lf(json_obj_str(o, "quote", "")))
	switch {
	case !journal_jid_ok(q.id): phone_error(res, 400, "id must be 3 to 64 letters, digits, dots or dashes")
	case len(q.question) == 0:  phone_error(res, 400, "missing question")
	case len(q.question) > QUESTION_MAX: phone_error(res, 400, "that question is too long")
	case: answer(res, &q, side_put)
	}
}

@(private = "file")
answer :: proc(res: ^Phone_Response, q: ^Ask, fn: proc(d: ^Daemon, q: ^Ask)) {
	q.sb = strings.builder_make()
	defer strings.builder_destroy(&q.sb)
	if !phone_on_main(q, fn) do phone_unavailable(res)
	else if q.status != 0 do phone_error(res, q.status, q.why)
	else do phone_ok(res, strings.to_string(q.sb))
}

@(private = "file")
can_ask :: proc(d: ^Daemon, q: ^Ask) -> ^Store_Thread {
	ti := store_find_thread(&d.state, q.tid)
	if ti >= 0 && side_chat_available(&d.state.threads[ti]) do return &d.state.threads[ti]
	q.status, q.why = 409, "This chat can't be asked on the side"
	return nil
}

@(private = "file")
side_put :: proc(d: ^Daemon, q: ^Ask) {
	if s := find(q.tid); s != nil do for &it in s.chat.items do if it.id == q.id { // a retry: it is here already
		phone_side_json(&q.sb, d, q.tid)
		return
	}
	if can_ask(d, q) == nil do return
	s := find(q.tid, true)
	c := s.chat
	if side_waits(c) {
		q.status, q.why = 409, "Still answering the last question"
		return
	}
	n := len(c.items)
	if n > 0 && len(q.again) > 0 && c.items[n - 1].id == q.again && len(c.items[n - 1].error) > 0 {
		it := &c.items[n - 1]
		delete(it.id)
		delete(it.error)
		it.id, it.error = strings.clone(q.id), ""
	} else {
		if n >= PHONE_SIDE_ITEMS_MAX {
			side_item_free(&c.items[0])
			ordered_remove(&c.items, 0)
		}
		append(&c.items, Side_Item{id = strings.clone(q.id), question = strings.clone(q.question), quote = strings.clone(phone_clip(q.quote, QUOTE_KEEP))})
		n = len(c.items)
	}
	th := settings(d, q.tid)
	c.items[n - 1].by = model_spec_by_id(side_model_of(th)).provider
	changed(s)
	phone_chat_line(d, side_ask_op(c, n - 1, th)) // it can fail at once, which phone_side_take hears
	phone_side_json(&q.sb, d, q.tid)
}

@(private = "file")
side_pick :: proc(d: ^Daemon, q: ^Ask) {
	th := can_ask(d, q)
	if th == nil do return
	now := side_model_of(settings(d, q.tid))
	id := len(q.model) > 0 ? q.model : now
	ok := id == now
	for &m in model_catalog_slice() do if m.id == id && side_can_ask(m.provider) && model_provider_status(m.provider) != .Unavailable do ok = true
	spec := model_spec_by_id(id)
	level, level_ok := effort_parse(q.effort)
	level_ok |= len(q.effort) == 0 || q.effort == "default"
	speed_ok := len(q.speed) == 0 || q.speed == SPEED_STANDARD
	for tier in spec.tiers do if tier.id == q.speed do speed_ok = true
	if !ok || !level_ok || !speed_ok {
		q.status, q.why = 400, "that model isn't available on your Mac"
		return
	}
	s := find(q.tid, true)
	own := side_own_of(s.chat, th)
	if id != own.model_id {
		was := own.model_id
		own.model_id = strings.clone(id)
		delete(was)
	}
	if len(q.effort) > 0 do chat_effort_put(&own.efforts, spec.id, effort_clamp(spec, level))
	if len(q.speed) > 0 do chat_speed_set(&own.speed, q.speed)
	changed(s)
	phone_side_json(&q.sb, d, q.tid)
}

// ── A newer daemon takes over ────────────────────────────────────────────────
// Questions still open were just given up (side_daemon_end), so there are only answers and errors.

phone_side_handoff_write :: proc(sb: ^strings.Builder) {
	strings.write_string(sb, `,"sides":[`)
	for s, i in g_sides {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"chat":`)
		phone_json_str(sb, s.chat.tid)
		if s.chat.picked {
			phone_row_str(sb, "model", s.chat.own.model_id)
			phone_row_str(sb, "efforts", s.chat.own.efforts)
			phone_row_str(sb, "speed", s.chat.own.speed)
		}
		strings.write_string(sb, `,"items":[`)
		for &it, j in s.chat.items {
			if j > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, `{"id":`)
			phone_json_str(sb, it.id)
			phone_row_str(sb, "quote", it.quote)
			phone_row_str(sb, "question", it.question)
			phone_row_str(sb, "agent", phone_provider_id(it.by))
			phone_row_str(sb, "answer", it.answer)
			phone_row_str(sb, "error", it.error)
			strings.write_byte(sb, '}')
		}
		strings.write_string(sb, "]}")
	}
	strings.write_byte(sb, ']')
}

phone_side_handoff_adopt :: proc(phone: json.Object) {
	arr, _ := phone["sides"].(json.Array)
	for v in arr {
		o := v.(json.Object) or_continue
		tid := json_obj_str(o, "chat", "")
		if len(tid) == 0 do continue
		s := find(tid, true)
		if m := json_obj_str(o, "model", ""); len(m) > 0 {
			s.chat.picked = true
			s.chat.own = {model_id = strings.clone(m), efforts = strings.clone(json_obj_str(o, "efforts", "")), speed = strings.clone(json_obj_str(o, "speed", ""))}
		}
		items, _ := o["items"].(json.Array)
		for iv in items {
			io := iv.(json.Object) or_continue
			it := Side_Item{
				id = strings.clone(json_obj_str(io, "id", "")), quote = strings.clone(json_obj_str(io, "quote", "")),
				question = strings.clone(json_obj_str(io, "question", "")), answer = strings.clone(json_obj_str(io, "answer", "")),
				error = strings.clone(json_obj_str(io, "error", "")),
			}
			for p in Agent_Provider do if phone_provider_id(p) == json_obj_str(io, "agent", "") do it.by = p
			if side_item_waits(&it) do it.error = strings.clone(side_failed(it.by))
			append(&s.chat.items, it)
		}
		s.ver = phone_next_seq()
	}
}
