package diri

// Chats load from the end.
//
// The daemon used to send every message of every chat each time anything changed (3 MB on a Mac with
// 32 chats: 57 ms to write there, 42 ms to read here, inside a frame). Now an app that asks with
// {"op":"get_state","tail":true} gets:
//
//   - the newest messages of each chat with the first state (STATE_TAIL_*),
//   - after that, in each state, only the newest messages of chats that changed,
//   - the older ones a page at a time, when it asks ({"op":"thread_history"}): chats on screen first.
//
// A message keeps its number. What hasn't arrived is an empty message: numbers below `load_from` are
// still to be fetched, numbers below `blank` have nothing to show yet.
//
// The daemon says what the part it left out hashes to, so the app knows whether its own copy is still
// right (an edited, reverted or rewound chat is not) and fetches again only then. The hash is a chain
// from the first message on, and each page carries the chain's value where it starts, so the copy can
// be checked while the oldest part is still missing.
//
// Clients that don't ask (MCP, the command line, older apps) get everything, as before. An older
// daemon ignores `tail` and sends everything too.

import "core:encoding/json"
import "core:fmt"
import "core:hash/xxhash"
import "core:strconv"
import "core:strings"

STATE_GET_LINE :: `{"op":"get_state","tail":true}`
STATE_TAIL_BYTES :: 24 << 10
STATE_TAIL_MAX :: 12 // messages
STATE_PAGE_BYTES :: 96 << 10
STATE_LONG_BYTES :: 16 << 10 // a reply longer than this is sent once, as it is written
STATE_MAX_BYTES :: 8 << 20 // of messages in one state; the rest of the chats are asked for, those on screen first

State_Tail :: struct {
	sent: ^map[string]State_Sent, // what the last broadcast said of each chat; nil = send every tail
	bytes: int, // written so far in this state
	part: ^State_Part, // not a tail but what an agent's tool asked for (state_part.odin)
}

State_Sent :: struct {
	all: State_Chain,
	n:   int, // messages
}

// What the daemon said about a chat's messages in the last state (client side).
Thread_Wire :: struct {
	tailed: bool,
	from:   int, // first message in the line
	prefix: State_Chain, // over messages[:from]
	all:    State_Chain, // over all of them
}

// What a run of messages hashes to. `refs` covers Store_Message.att_refs, which the first chain never
// did. It travels on its own so that apps and daemons of different versions still agree on `msgs`:
// nil from a daemon that doesn't send it, and then it isn't compared.
State_Chain :: struct {
	msgs: u64,
	refs: Maybe(u64),
}

STATE_CHAIN_START :: State_Chain{0, u64(0)}

@(private = "file")
chain_same :: proc(a, b: State_Chain) -> bool {
	// A copy fetched from an older daemon says nothing about refs: fetched again when this one does.
	if a.msgs != b.msgs do return false
	rb, sent := b.refs.?
	ra, known := a.refs.?
	return !sent || (known && ra == rb)
}

@(private = "file")
mix_str :: #force_inline proc(h: u64, s: string) -> u64 {
	if len(s) == 0 do return h * 0x9E3779B97F4A7C15 + 1 // xxhash stops the program on a nil string
	return xxhash.XXH3_64_with_seed(transmute([]u8)s, h ~ u64(len(s)) * 0x9E3779B97F4A7C15)
}

// Chain value after message `m`. Covers everything store_message_write_json writes but att_refs
// (State_Chain) and from_note, which never changes and which apps don't read.
store_message_chain :: proc(h: u64, m: ^Store_Message) -> u64 {
	n := [4]u64{h, (m.from_user ? 1 : 0) | u64(len(m.steps)) << 1, u64(m.started_at), u64(m.worked_secs)}
	x := xxhash.XXH3_64_with_seed((transmute([^]u8)&n)[:size_of(n)], 0)
	x = mix_str(x, m.model_id)
	x = mix_str(x, m.text)
	x = mix_str(x, m.jid)
	for s in m.steps do x = mix_str(x, s)
	if len(m.step_meta) > 0 { // as store_write_step_meta writes them
		sb := strings.builder_make(context.temp_allocator)
		store_write_step_meta(&sb, m.step_meta[:], len(m.steps))
		if strings.builder_len(sb) > 0 do x = mix_str(x, strings.to_string(sb))
	}
	for s in m.attachments do if len(s) > 0 do x = mix_str(x, s) // as they are read back
	if message_has_mention(m) || len(m.asked) > 0 {
		sb := strings.builder_make(context.temp_allocator)
		message_mention_info_write_json(&sb, &m.mention)
		ask_write_message_json(&sb, m)
		x = mix_str(x, strings.to_string(sb))
	}
	return x
}

store_messages_chain :: proc(h: State_Chain, msgs: []Store_Message) -> State_Chain {
	x := h
	refs, known := h.refs.?
	for &m in msgs {
		x.msgs = store_message_chain(x.msgs, &m)
		refs = (refs ~ u64(m.att_refs)) * 0x9E3779B97F4A7C15 + 1
	}
	if known do x.refs = refs
	return x
}

@(private = "file")
message_bytes :: proc(m: ^Store_Message) -> int {
	n := len(m.text) + 64
	for s in m.steps do n += len(s) + 3
	return n
}

// Where the newest messages start: a screenful or so, always a question with its answer.
state_tail_from :: proc(msgs: []Store_Message) -> int {
	bytes := 0
	for i := len(msgs) - 1; i >= 0; i -= 1 {
		bytes += message_bytes(&msgs[i])
		n := len(msgs) - i
		if n >= STATE_TAIL_MAX || (n >= 2 && bytes >= STATE_TAIL_BYTES) do return i
	}
	return 0
}

// Daemon: the fields before a chat's "messages", and the first message to write.
state_tail_write :: proc(sb: ^strings.Builder, t: ^Store_Thread, tail: ^State_Tail) -> (from: int) {
	if tail == nil do return 0
	if tail.part != nil {
		from = state_part_from(tail.part, t.messages[:])
		fmt.sbprintf(sb, `,"msg_from":%d`, from)
		return
	}
	from = state_tail_from(t.messages[:])
	prefix := store_messages_chain(STATE_CHAIN_START, t.messages[:from])
	all := store_messages_chain(prefix, t.messages[from:])
	if tail.sent != nil {
		was, ok := tail.sent[t.id]
		now := State_Sent{all, len(t.messages)}
		if ok do tail.sent[t.id] = now
		else do tail.sent[strings.clone(t.id)] = now
		// A long reply: the apps got its text piece by piece. Every agent that started or stopped used
		// to send all of it again, and with many of them one state grew past what an app's connection
		// may hold (DAEMON_OUT_MAX). The app checks its copy against the hash and asks for the
		// messages if it differs.
		long := ok && was.n == now.n && now.n > 0 && len(t.messages[now.n - 1].text) >= STATE_LONG_BYTES
		if long || (ok && was.all == all) do from, prefix = now.n, all
	}
	if tail.bytes > STATE_MAX_BYTES do from, prefix = len(t.messages), all
	for &m in t.messages[from:] do tail.bytes += message_bytes(&m)
	fmt.sbprintf(sb, `,"msg_from":%d,"msg_prefix":"%x","msg_all":"%x","refs_prefix":"%x","refs_all":"%x"`, from, prefix.msgs, all.msgs, prefix.refs.?, all.refs.?)
	return
}

state_tail_sent_destroy :: proc(d: ^Daemon) {
	for k in d.tail_sent do delete(k)
	delete(d.tail_sent)
	d.tail_sent = nil
}

// Daemon: the page of a chat's messages that ends at `to`.
daemon_history_line :: proc(d: ^Daemon, tid: string, to: int, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"ev":"history","thread_id":`)
	json_write_str(&sb, tid)
	ti := store_find_thread(&d.state, tid)
	if ti < 0 || to <= 0 || to > len(d.state.threads[ti].messages) {
		strings.write_string(&sb, `,"from":0,"to":0,"prefix":"0","messages":[]}`)
		return strings.to_string(sb)
	}
	msgs := d.state.threads[ti].messages[:to]
	from := to
	bytes := 0
	for from > 0 && bytes < STATE_PAGE_BYTES {
		from -= 1
		bytes += message_bytes(&msgs[from])
	}
	prefix := store_messages_chain(STATE_CHAIN_START, msgs[:from])
	fmt.sbprintf(&sb, `,"from":%d,"to":%d,"prefix":"%x","refs_prefix":"%x","messages":[`, from, to, prefix.msgs, prefix.refs.?)
	for &m, i in msgs[from:] {
		if i > 0 do strings.write_byte(&sb, ',')
		store_message_write_json(&sb, &m)
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

// ── App ──────────────────────────────────────────────────────────────────────

// Hashes travel as text: JSON numbers are read as floats and lose the low bits.
@(private = "file")
json_obj_chain :: proc(obj: json.Object, msgs, refs: string) -> (c: State_Chain) {
	c.msgs, _ = strconv.parse_u64_of_base(json_obj_str(obj, msgs, ""), 16)
	if r, ok := strconv.parse_u64_of_base(json_obj_str(obj, refs, ""), 16); ok do c.refs = r
	return
}

state_tail_parse_thread :: proc(tobj: json.Object, th: ^Store_Thread) {
	if _, has := tobj["msg_all"]; !has do return
	th.wire = Thread_Wire{
		tailed = true,
		from   = max(0, json_obj_int(tobj, "msg_from", 0)),
		prefix = json_obj_chain(tobj, "msg_prefix", "refs_prefix"),
		all    = json_obj_chain(tobj, "msg_all", "refs_all"),
	}
}

// Replaces the app's state with a new one, keeping the messages it left out.
client_state_replace :: proc(c: ^Daemon_Client, root: json.Object) {
	old := c.state.threads
	c.state.threads = nil
	_ = store_state_parse_whole(root, &c.state)
	old_idx: map[string]int
	if len(old) > 0 {
		old_idx = make(map[string]int, len(old) * 2, context.temp_allocator)
		for &o, i in old {
			if !(o.id in old_idx) do old_idx[o.id] = i
		}
	}
	for &th in c.state.threads {
		oi := -1
		if len(old) > 0 {
			if idx, ok := old_idx[th.id]; ok do oi = idx
		}
		state_tail_merge(&th, oi >= 0 ? &old[oi] : nil)
		if oi >= 0 && !th.running && len(old[oi].suggestion) > 0 {
			n := len(th.messages)
			if n > 0 && n == len(old[oi].messages) && th.messages[n-1].text == old[oi].messages[n-1].text && th.model_id == old[oi].model_id && th.last_provider == old[oi].last_provider {
				th.suggestion, old[oi].suggestion = old[oi].suggestion, ""
			}
		}
	}
	for &o in old do store_thread_destroy(&o)
	delete(old)
	agent_events_forget_closed(c.state.threads[:])
	c.history_stuck = false
}

@(private = "file")
state_tail_merge :: proc(th: ^Store_Thread, old: ^Store_Thread) {
	if old != nil { // a row the person opened or closed stays that way
		for &m, i in th.messages {
			oi := th.wire.from + i
			if oi >= len(old.messages) do break
			o := &old.messages[oi]
			if o.from_user != m.from_user || o.started_at != m.started_at do continue
			m.steps_user_toggled, m.steps_expanded, m.steps_scroll_y = o.steps_user_toggled, o.steps_expanded, o.steps_scroll_y
			if m.text == o.text do m.user_open, m.quotes_open, m.fold = o.user_open, o.quotes_open, o.fold // an edited prompt starts short again
		}
	}
	from := th.wire.from
	if !th.wire.tailed || from == 0 do return
	th.load_from, th.load_hash, th.blank = from, th.wire.prefix, from
	have := old != nil ? min(from, len(old.messages)) : 0
	if have > 0 {
		th.blank = have == from ? min(old.blank, from) : from
		same := false
		if have == from && from >= old.load_from {
			// Nothing in it changed since the last state, or the copy checks out.
			same = len(th.messages) == 0 && old.wire.tailed && chain_same(old.wire.all, th.wire.all)
			base := old.load_from == 0 ? STATE_CHAIN_START : old.load_hash
			if !same do same = chain_same(store_messages_chain(base, old.messages[old.load_from:from]), th.wire.prefix)
		}
		if same do th.load_from, th.load_hash = old.load_from, old.load_hash
	}
	// Old numbers first, then what came. Until a changed part arrives, the old copy stays on screen.
	merged := make([dynamic]Store_Message, from, from + len(th.messages) + 2)
	if th.blank < from {
		for i in th.blank ..< have {
			merged[i] = old.messages[i]
			old.messages[i] = {}
		}
	}
	append(&merged, ..th.messages[:])
	delete(th.messages)
	th.messages = merged
}

client_history_apply :: proc(c: ^Daemon_Client, obj: json.Object) -> bool {
	c.history_busy = false
	tid := json_obj_str(obj, "thread_id", "")
	from, to := json_obj_int(obj, "from", 0), json_obj_int(obj, "to", 0)
	arr, is_arr := obj["messages"].(json.Array)
	ti := store_find_thread(&c.state, tid)
	if ti < 0 do return false // closed meanwhile
	th := &c.state.threads[ti]
	if th.load_from != to && to > 0 do return false // a newer state moved it: ask again
	if !is_arr || from < 0 || from >= to || to > len(th.messages) || len(arr) != to - from {
		c.history_stuck = true // the next state says where things are
		return false
	}
	for v, i in arr {
		mo, _ := v.(json.Object)
		m := &th.messages[from + i]
		toggled, expanded, scroll, user_open, quotes_open, fold := m.steps_user_toggled, m.steps_expanded, m.steps_scroll_y, m.user_open, m.quotes_open, m.fold
		store_message_destroy(m)
		m^ = store_message_from_json(mo)
		m.steps_user_toggled, m.steps_expanded, m.steps_scroll_y, m.user_open, m.quotes_open, m.fold = toggled, expanded, scroll, user_open, quotes_open, fold
	}
	th.load_from = from
	th.load_hash = json_obj_chain(obj, "prefix", "refs_prefix")
	th.blank = min(th.blank, from)
	// One changed message near the end: what is before it was there all along, so it isn't fetched again.
	if th.load_from > 0 && th.blank == 0 && chain_same(store_messages_chain(STATE_CHAIN_START, th.messages[:from]), th.load_hash) {
		th.load_from, th.load_hash = 0, STATE_CHAIN_START
	}
	if to == len(th.messages) do c.roster_version += 1 // its newest message: the sidebar's marks come from it
	if th.load_from == 0 do c.loaded_version += 1
	delete(c.streamed_thread_id)
	c.streamed_thread_id = strings.clone(tid)
	c.last_line_delta = true // draws a frame only if that chat is on screen
	c.dirty_version += 1
	return true
}

// Asks for the next page, one at a time, chats on screen first.
client_history_request :: proc(c: ^Daemon_Client) {
	if c.history_busy || c.history_stuck || !daemon_client_connected(c) do return
	next: ^Store_Thread
	for &th in c.state.threads {
		if th.load_from <= 0 do continue
		if c.on_screen != nil && c.on_screen(th.id) {
			next = &th
			break
		}
		if next == nil do next = &th
	}
	if next == nil do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"thread_history","thread_id":`)
	json_write_str(&sb, next.id)
	fmt.sbprintf(&sb, `,"to":%d}`, next.load_from)
	c.history_busy = daemon_client_write_line(c, strings.to_string(sb))
}
