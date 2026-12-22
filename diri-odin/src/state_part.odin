package diri

// Part of the state, for an agent's tools.
//
// Diri's MCP tools used to take every message of every chat to look at one of them, and an agent
// waiting for a child took all of it again each time any chat changed, and every 1.5 s besides. With
// 8 MB of history that was 24 ms a look, and a third of a core for 20 waits.
//
//   {"op":"get_state","last":0}                               every chat, without its messages
//   {"op":"get_state","last":10,"reply":true,"only":["t-1"]}  these chats, their 10 newest messages, and
//                                                             back to the newest from the person and the
//                                                             newest reply
//
// The answer is a "state" as ever, with "msg_from": the number of the first message in it. A connection
// that asked for `only` some chats is then sent those again when one starts, stops, or gets a message,
// and nothing else. Daemons from before this ignore the new fields and send everything.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// How the line starts: with many ids it is too long for the check in daemon_greet_line.
STATE_PART_START :: `{"op":"get_state","last":`

State_Part :: struct {
	last:  int,
	reply: bool,
	some:  bool, // only `only`
	only:  []string,
}

state_part_line :: proc(only: []string, last: int, reply: bool, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, STATE_PART_START) // not in the format: its brace means something there
	fmt.sbprintf(&sb, `%d,"reply":%v`, last, reply)
	if len(only) > 0 {
		strings.write_string(&sb, `,"only":[`)
		for id, i in only {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, id)
		}
		strings.write_byte(&sb, ']')
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
part_parse :: proc(obj: json.Object) -> (p: State_Part) {
	p.last = max(0, json_obj_int(obj, "last", 0))
	p.reply = json_obj_bool(obj, "reply", false)
	arr: json.Array
	arr, p.some = obj["only"].(json.Array)
	ids := make([dynamic]string, 0, len(arr), context.temp_allocator)
	for v in arr do if s, ok := v.(json.String); ok do append(&ids, string(s))
	p.only = ids[:]
	return
}

state_part_wants :: proc(p: ^State_Part, id: string) -> bool {
	if !p.some do return true
	for o in p.only do if o == id do return true
	return false
}

// The first message to send.
state_part_from :: proc(p: ^State_Part, msgs: []Store_Message) -> int {
	from := max(0, len(msgs) - p.last)
	if !p.reply do return from
	person, reply := false, false
	for i := len(msgs) - 1; i >= 0 && !(person && reply); i -= 1 {
		if msgs[i].from_user {
			if person do continue
			person = true
		} else {
			if reply || len(msgs[i].text) == 0 do continue
			reply = true
		}
		from = min(from, i)
	}
	return from
}

// daemon_handle_client_line, for a get_state with "last".
daemon_state_part_get :: proc(d: ^Daemon, client_fd: i32, line: string, obj: json.Object) {
	p := part_parse(obj)
	if ci := daemon_client_index(d, client_fd); ci >= 0 {
		c := &d.clients[ci]
		c.quiet = true
		if p.some && c.part != line {
			delete(c.part)
			c.part = strings.clone(line)
		}
		if p.some do c.part_sig = part_sig(d, &p)
	}
	daemon_send_line(client_fd, part_event(d, &p))
}

@(private = "file")
part_event :: proc(d: ^Daemon, p: ^State_Part) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"state","state":`)
	for &t in d.state.threads do if state_part_wants(p, t.id) do live_sync_thread(d, &t) // live_turns.odin
	store_state_write_json(&sb, &d.state, true, for_clients = true, tail = &State_Tail{part = p})
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// Changes when one of the chats starts, stops, goes away, or gets a message or one to wait in its
// queue. Not with every word written.
@(private = "file")
part_sig :: proc(d: ^Daemon, p: ^State_Part) -> u64 {
	h := u64(len(p.only))
	mix :: proc(h: ^u64, v: u64) {h^ = (h^ ~ v) * 0x9E3779B97F4A7C15 + 1}
	for id in p.only {
		ti := store_find_thread(&d.state, id)
		if ti < 0 || d.state.threads[ti].closed_bg {
			mix(&h, 1)
			continue
		}
		th := &d.state.threads[ti]
		live_sync_thread(d, th)
		mix(&h, thread_working(th) ? 3 : 2)
		mix(&h, u64(len(th.messages)))
		for &q in th.queued do mix(&h, state_part_hash(q.id))
	}
	return h
}

@(private = "file")
state_part_hash :: proc(s: string) -> u64 {
	h := u64(0xcbf29ce484222325)
	for b in transmute([]u8)s do h = (h ~ u64(b)) * 0x100000001b3
	return h
}

// Everyone waiting for a chat in which something happened. Cheap when nothing did.
daemon_state_part_tell :: proc(d: ^Daemon) {
	for &c in d.clients {
		if len(c.part) == 0 || c.out_dead do continue
		v, err := json.parse(transmute([]u8)c.part, allocator = context.temp_allocator)
		obj, ok := v.(json.Object)
		if err != .None || !ok do continue
		p := part_parse(obj)
		sig := part_sig(d, &p)
		if sig == c.part_sig do continue
		c.part_sig = sig
		_ = daemon_send_line(c.fd, part_event(d, &p))
	}
}

// Whether this connection is sent what happens in every chat.
daemon_client_hears :: proc(c: ^Daemon_Client_Conn) -> bool {return !c.waiting && !c.quiet}
