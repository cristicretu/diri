package diri

// A follow-up shows in its chat in the frame it is sent.
//
// It used to show when the daemon's state came back with it. The daemon sends that at the end of its
// loop turn, after it has started the agent, up to FLEET_STATE_WAIT_MAX after the state before it, and
// the state of a Mac with many chats takes a while to write and to read: a pause between Enter and the
// words, longest with other agents at work.
//
// Now the app adds the message and the empty reply under it itself, as send_instant.odin does for a new
// chat, and lays them over each state that doesn't have them yet. The message carries the journal id it
// was sent with, so the daemon's own copy is known when it comes, wherever it put it: in the chat, or
// among the messages that wait. One that never comes is taken away after SEND_ECHO_MAX_MS, as before
// this; the journal still has it (thread_journal.odin).
//
// A message that has to wait for the agent is not echoed: the daemon sends its state for those at once.
//
// Cost: nothing while no message is on its way.

import "core:strings"
import "core:testing"
import "core:time"

SEND_ECHO_MAX_MS :: 15_000

Send_Echo :: struct {
	tid, jid:    string,
	prompt:      string,
	model_id:    string,
	attachments: [dynamic]string,
	at:          int, // the message's number in the store now; -1: not in it
	started:     i64,
	sent_at:     time.Tick,
}

@(private = "file")
echo_destroy :: proc(e: ^Send_Echo) {
	delete(e.tid)
	delete(e.jid)
	delete(e.prompt)
	delete(e.model_id)
	for a in e.attachments do delete(a)
	delete(e.attachments)
}

send_echoes_destroy :: proc(c: ^Daemon_Client) {
	for &e in c.echoes do echo_destroy(&e)
	delete(c.echoes)
	c.echoes = nil
}

// The two messages daemon_append_turn will add.
@(private = "file")
echo_put :: proc(th: ^Store_Thread, e: ^Send_Echo) {
	e.at = len(th.messages)
	um := Store_Message{from_user = true, model_id = strings.clone(e.model_id), text = strings.clone(e.prompt), jid = strings.clone(e.jid)}
	for a in e.attachments do if len(a) > 0 do append(&um.attachments, strings.clone(a))
	um.att_refs = att_refs_for(um.text, len(um.attachments)) // inline_images.odin
	append(&th.messages, um)
	append(&th.messages, Store_Message{model_id = strings.clone(e.model_id), text = strings.clone(""), started_at = e.started, jid = strings.concatenate({e.jid, ".a"})})
	th.running = true
	th.only_commands = false
	delete(th.last_error)
	th.last_error = ""
	delete(th.suggestion)
	th.suggestion = ""
}

@(private = "file")
echo_changed :: proc(c: ^Daemon_Client) {
	chat_msg_text_epoch_bump()
	c.dirty_version += 1
	c.roster_version += 1
}

// submit_prompt, once the daemon was given `prompt` for open chat `tid` under journal id `jid`.
send_echo_start :: proc(c: ^Daemon_Client, tid, jid, prompt, model_id: string, attachments: []string) {
	ti := store_find_thread(&c.state, tid)
	if ti < 0 || len(jid) == 0 || len(prompt) == 0 do return
	e := Send_Echo{
		tid      = strings.clone(tid),
		jid      = strings.clone(jid),
		prompt   = strings.clone(strings.trim_space(text_lf(prompt))), // as the daemon keeps it
		model_id = strings.clone(model_id),
		started  = diri_now_unix(),
		sent_at  = time.tick_now(),
	}
	for a in attachments do append(&e.attachments, strings.clone(a))
	echo_put(&c.state.threads[ti], &e)
	append(&c.echoes, e)
	echo_changed(c)
}

// A send can be taken back before the daemon ever broadcasts its first state.
send_echo_forget :: proc(c: ^Daemon_Client, jid: string) {
	for &e, i in c.echoes do if e.jid == jid {
		echo_destroy(&e)
		ordered_remove(&c.echoes, i)
		return
	}
}

// Before a new state is read over this one: the store as the daemon last had it, since what is kept from
// it is checked against what the daemon says it was (state_tail.odin).
send_echoes_lift :: proc(c: ^Daemon_Client) {
	#reverse for &e in c.echoes {
		defer e.at = -1
		ti := store_find_thread(&c.state, e.tid)
		if ti < 0 || e.at < 0 do continue
		msgs := &c.state.threads[ti].messages
		if e.at + 2 > len(msgs) || msgs[e.at].jid != e.jid do continue
		for i in 0 ..< 2 do store_message_destroy(&msgs[e.at + i])
		remove_range(msgs, e.at, e.at + 2)
	}
}

// After it: the ones the daemon has now are done, the rest go back on.
send_echoes_lay :: proc(c: ^Daemon_Client) {
	i := 0
	next: for i < len(c.echoes) {
		e := &c.echoes[i]
		ti := store_find_thread(&c.state, e.tid)
		came := ti < 0 || time.duration_milliseconds(time.tick_since(e.sent_at)) > SEND_ECHO_MAX_MS
		if !came {
			th := &c.state.threads[ti]
			#reverse for &m in th.messages {
				if m.from_user && m.jid == e.jid {
					came = true
					break
				}
			}
			for &q in th.queued do came |= q.jid == e.jid
		}
		if came {
			echo_destroy(e)
			ordered_remove(&c.echoes, i)
			continue next
		}
		echo_put(&c.state.threads[ti], e)
		i += 1
	}
}

// Each frame while one is on its way: one the daemon never took is taken away.
send_echoes_tick :: proc(c: ^Daemon_Client) {
	for &e in c.echoes do if time.duration_milliseconds(time.tick_since(e.sent_at)) > SEND_ECHO_MAX_MS {
		send_echoes_lift(c)
		for &th in c.state.threads do if th.id == e.tid && !thread_echoed(c, &th, e.jid) do th.running = false
		send_echoes_lay(c)
		echo_changed(c)
		return
	}
}

// Another message than `jid` is on its way into this chat.
@(private = "file")
thread_echoed :: proc(c: ^Daemon_Client, th: ^Store_Thread, jid: string) -> bool {
	for &e in c.echoes do if e.tid == th.id && e.jid != jid do return true
	return false
}
