package diri

import "core:fmt"
import "core:strings"

// What the phone does to a chat's history ("branch" in /api/health's features), each the same
// `branch_thread` op a click on the Mac sends (message_actions.odin, thread_branch.odin):
//
//   POST /api/session/<id>/fork   {"id","message"}  -> the new session. Without "message" it is the
//        whole chat; a prompt forks to just before itself, a reply to just after.
//   POST /api/session/<id>/retry  {"id","message"}  the prompt behind that message, sent again
//   POST /api/session/<id>/edit   {"id","message","text","attachments"}  another prompt in its place
//
// "id" names the request, so one sent again because its answer was lost is done once. Revert is left
// out: it changes files, and its confirmation belongs beside them.

@(private = "file")
Branch :: struct {
	tid, what, id, message, text: string,
	atts:   []string,
	status: int,
	why:    string,
	out_id: string, // heap: the fork
}

phone_branch :: proc(r: ^Phone_Request, res: ^Phone_Response, id, what: string) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	q := Branch{tid = id, what = what, id = json_obj_str(o, "id", ""), message = json_obj_str(o, "message", ""), text = strings.trim_space(text_lf(json_obj_str(o, "text", "")))}
	if !journal_jid_ok(q.id) || len(q.id) > 40 {
		phone_error(res, 400, "id must be 3 to 40 letters, digits, dots or dashes")
		return
	}
	if len(q.message) == 0 && what != "fork" {
		phone_error(res, 400, "missing message")
		return
	}
	key := fmt.tprintf("%s/%s/%s", id, what, q.id)
	first := phone_once_begin(key)
	defer if first do phone_once_end(key)
	if !first && what != "fork" { // done before, and what it named may be gone; a fork is found again by its id
		phone_ok(res)
		return
	}
	if what == "edit" {
		q.atts, ok = phone_attachment_paths(o)
		if !ok {
			phone_error(res, 409, "An attachment isn't on your Mac any more")
			return
		}
		if len(q.text) == 0 && len(q.atts) == 0 {
			phone_error(res, 400, "missing text")
			return
		}
	}
	if !phone_on_main(&q, branch_do) {
		phone_unavailable(res)
		return
	}
	defer delete(q.out_id)
	if q.status != 0 {
		phone_error(res, q.status, q.why)
		return
	}
	if what == "fork" {
		phone_spawned(res, q.out_id)
		return
	}
	phone_ledger_add(key)
	phone_ok(res)
}

@(private = "file")
branch_do :: proc(d: ^Daemon, q: ^Branch) {
	refuse :: proc(q: ^Branch, why: string) {
		q.status, q.why = 409, why
	}
	mark := fmt.tprintf("-p%s", q.id)
	if q.what == "fork" do for &t in d.state.threads do if strings.has_suffix(t.id, mark) {
		q.out_id = strings.clone(t.id)
		return
	}
	ti := store_find_thread(&d.state, q.tid)
	if ti < 0 || d.state.threads[ti].closed_bg {
		q.status, q.why = 404, "no such session"
		return
	}
	th := &d.state.threads[ti]
	WORKING :: "The agent is still working in this chat"
	if thread_working(th) {
		refuse(q, WORKING)
		return
	}
	mi := len(th.messages) - 1
	if len(q.message) > 0 {
		mi = -1
		for &m, i in th.messages do if phone_msg_id(&m, i) == q.message do mi = i
	}
	if mi < 0 {
		refuse(q, len(q.message) > 0 ? "That message isn't in the chat any more" : "This chat has no messages yet")
		return
	}
	switch q.what {
	case "fork":
		if len(th.host) > 0 { // the copy would run on this Mac, in a folder that is on the other one
			refuse(q, "A chat on another computer can't be forked")
			return
		}
		keep := len(q.message) > 0 && th.messages[mi].from_user ? mi : mi + 1
		id := fmt.tprintf("t-%d%s", diri_now_unix(), mark)
		sb := branch_open(q.tid, "fork", keep)
		phone_row_str(&sb, "new_thread_id", id)
		strings.write_byte(&sb, '}')
		phone_chat_line(d, strings.to_string(sb))
		if store_find_thread(&d.state, id) < 0 do refuse(q, WORKING)
		else do q.out_id = strings.clone(id)
	case "retry", "edit":
		pi := branch_prompt_index(th.messages[:], mi)
		if pi < 0 || (q.what == "edit" && pi != mi) {
			refuse(q, "There is no message of yours to send again")
			return
		}
		p := &th.messages[pi]
		text, atts := q.text, q.atts
		if q.what == "retry" do text, atts = p.text, p.attachments[:]
		if len(text) == 0 do text = "Review the attached files." // as daemon_handle_send
		sb := branch_open(q.tid, "rewind", pi)
		phone_row_str(&sb, "prompt", text)
		strings.write_string(&sb, `,"attachments":[`)
		for a, i in atts {
			if i > 0 do strings.write_byte(&sb, ',')
			phone_json_str(&sb, a)
		}
		strings.write_string(&sb, "]}")
		// The op says nothing when it couldn't; a rewind always takes a number for its undo copy.
		seq := d.next_seq
		phone_chat_line(d, strings.to_string(sb))
		if d.next_seq == seq do refuse(q, WORKING)
	}
}

@(private = "file")
branch_open :: proc(tid, mode: string, keep: int) -> strings.Builder {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"branch_thread","thread_id":`)
	phone_json_str(&sb, tid)
	fmt.sbprintf(&sb, `,"mode":"%s","keep":%d`, mode, keep)
	return sb
}
