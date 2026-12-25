package diri

// When state.json has to be written, and when it can wait.
//
// It holds every chat, so writing it costs as much as everything ever said: 10.8 MB each time on a
// Mac with 223 chats, several times a minute. Nearly all of those saves were for a turn that started
// or ended, or for a look at another chat. The journal (thread_journal.odin) already had the first,
// synced; the second is worth little.
//
// So daemon_save_state first makes sure the journal has all that is new in the replies, synced. Then
// it compares what only state.json holds with what it held at the last write (state_save_sum):
//
//   something changed   written now, as always
//   nothing did         written within STATE_SAVE_WAIT, with whatever comes meanwhile
//
// The sum is taken over the same JSON that would be written, minus what is listed here. A field added
// to a chat or a message later is therefore saved at once until someone adds it to this list:
//
//   - messages the journal has a synced record of, unchanged since that record
//   - text, steps and time of a reply, when they are what the journal last recorded
//   - what a new daemon works out again: running, background work, a chat's updated_at
//   - how far the agent has read, while no group message lies between (state_save_unread)
//   - context use, the open chat, and the model a new chat starts with. A crash can bring back values
//     up to STATE_SAVE_WAIT old
//
// Quitting, a handoff and a backup always write (`now`). state.json says how long the journal was when
// it was written (journal_at), so replay knows which records are newer than it.

import "base:runtime"
import "core:hash/xxhash"
import "core:strings"
import "core:time"

STATE_SAVE_WAIT :: 2 * time.Minute

State_Save :: struct {
	known:   bool, // `sum` is what state.json holds
	sum:     u64,
	waiting: bool,
	since:   time.Tick, // when the first save that waits was asked for
	writes:  int,
	held:    int,
}

daemon_save_state :: proc(d: ^Daemon, now := false) {
	fleet_doing(&d.fleet.save) // daemon_fleet.odin
	if len(d.state_path) == 0 do return
	s := &d.state_save
	if d.journal.ready do journal_daemon_flush_all(d)
	if !now && state_save_can_wait(d) {
		if !s.waiting do s.since = time.tick_now()
		s.waiting = true
		s.held += 1
		return
	}
	d.state.journal_at = journal_daemon_at(d)
	ok := store_state_save_atomic(d.state_path, &d.state, true, keep = true) // `running` stays true on disk while a turn runs
	s.writes += 1
	s.waiting = false
	s.known = ok && d.fleet.on
	if !s.known do return
	for &th in d.state.threads do th.saved_msgs = len(th.messages)
	s.sum = state_save_sum(&d.state)
}

// How long a save that waits still may. Negative: none does.
state_save_left :: proc(d: ^Daemon) -> time.Duration {
	if !d.state_save.waiting do return -1
	return max(0, STATE_SAVE_WAIT - time.tick_since(d.state_save.since))
}

@(private = "file")
state_save_can_wait :: proc(d: ^Daemon) -> bool {
	s := &d.state_save
	if !d.fleet.on || !d.journal.ready || !s.known || state_save_left(d) == 0 do return false
	if save_kept_any() do return false // the journal's records may be what waits for the disk
	if state_save_sum(&d.state) != s.sum do return false
	return journal_daemon_sync_all(d)
}

// How far the main agent has read (group_chat.odin) moves on every turn, but only a group message
// between the saved count and this one makes them differ: the first it has yet to read, 0 = none.
// Never counted reads from its last reply on, as group_main_context_prompt does.
@(private = "file")
state_save_unread :: proc(th: ^Store_Thread) -> int {
	from := th.main_synced_msg_count
	if from <= 0 do from = group_live_msg_idx(th.messages[:]) + 1
	for i in from ..< len(th.messages) do if th.messages[i].mention.is_cross_agent do return i + 1
	return 0
}

// Of everything in state.json that a crash would lose without it.
state_save_sum :: proc(st: ^Store_State) -> u64 {
	@(static) last: int
	sb: strings.Builder
	strings.builder_init(&sb, 0, last * 9 / 8 + 4096, bg_page_allocator())
	defer strings.builder_destroy(&sb)

	// Shallow copies, only written out: nothing here is freed.
	tmp := st^
	tmp.journal_at = {}
	tmp.prefs.last_active_thread_id = ""
	tmp.prefs.default_model = ""
	n := 0
	for &th in st.threads do n += len(th.messages)
	msgs := make([]Store_Message, n, context.temp_allocator)
	at := 0
	nowhere := runtime.nil_allocator()
	tmp.threads = make([dynamic]Store_Thread, len(st.threads), context.temp_allocator)
	for &th, ti in st.threads {
		from := at
		for &m, mi in th.messages {
			same := m.journal_sum != 0 && m.journal_sum == journal_message_sum(&m)
			if same && mi >= th.saved_msgs && m.journal_shell != 0 && m.journal_shell == journal_message_shell(&m) do continue
			c := &msgs[at]
			at += 1
			c^ = m
			c.text = ""
			c.steps, c.step_meta = nil, nil
			if same {
				c.worked_secs = 0
			} else {
				h := journal_message_sum(&m)
				strings.write_u64(&sb, h, 16)
				strings.write_byte(&sb, ' ')
			}
		}
		strings.write_byte(&sb, '\n')
		t := &tmp.threads[ti]
		t^ = th
		t.messages = transmute([dynamic]Store_Message)runtime.Raw_Dynamic_Array{raw_data(msgs[from:at]), at - from, at - from, nowhere}
		t.updated_at = 0
		t.main_synced_msg_count = state_save_unread(&th)
		t.ctx_used_tokens = 0 // leaves out the rest of it too
	}
	store_state_write_json(&sb, &tmp, false)
	last = strings.builder_len(sb)
	return xxhash.XXH3_64(sb.buf[:])
}
