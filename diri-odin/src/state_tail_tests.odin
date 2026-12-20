package diri

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"

@(private = "file")
st_msg :: proc(user: bool, i: int, size: int) -> Store_Message {
	m := Store_Message {
		from_user  = user,
		model_id   = strings.clone("claude-opus-5-5"),
		text       = fmt.aprintf("Message %d \"quoted\"\n%s", i, strings.repeat("word ", size, context.temp_allocator)),
		jid        = fmt.aprintf("j%d", i),
		started_at = i64(1000 + i),
	}
	if !user do for k in 0 ..< size / 10 do append(&m.steps, fmt.aprintf("Read /src/file_%d.odin", k))
	return m
}

@(private = "file")
st_json :: proc(s: ^Store_State) -> string {
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, s, true)
	return strings.to_string(sb)
}

// Fetches what is missing, as client_history_request does. Returns the pages it took.
@(private = "file")
st_fetch :: proc(d: ^Daemon, c: ^Daemon_Client) -> (pages: int) {
	for &th in c.state.threads {
		for th.load_from > 0 && pages < 500 {
			_ = daemon_client_apply_line(c, daemon_history_line(d, th.id, th.load_from))
			pages += 1
		}
	}
	return
}

@(test)
test_state_tail_app_matches_daemon :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	d: Daemon
	store_state_init(&d.state)
	defer {store_state_destroy(&d.state); state_tail_sent_destroy(&d)}
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	for ti in 0 ..< 6 {
		th := Store_Thread{id = fmt.aprintf("t%d", ti), title = strings.clone("Chat"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1, live_from = -1, steer_ok = true}
		for i in 0 ..< ti * 20 do append(&th.messages, st_msg(i % 2 == 0, i, 20 + (i * 37) % 400))
		append(&d.state.threads, th)
	}
	first := daemon_build_state_event(&d, tail = &State_Tail{})
	whole := daemon_build_state_event(&d)
	testing.expectf(t, len(first) * 3 < len(whole), "the first state is small (%d of %d bytes)", len(first), len(whole))
	_ = daemon_client_apply_line(&c, first)
	last := &c.state.threads[5]
	testing.expect_value(t, len(last.messages), 100)
	testing.expect(t, last.blank > 0 && len(last.messages[99].text) > 0 && len(last.messages[0].text) == 0, "the end is there, the start is not")
	pages := st_fetch(&d, &c)
	testing.expect(t, pages > 5, "older messages come in pages")
	testing.expect_value(t, st_json(&c.state), st_json(&d.state))

	// Nothing changed: no messages travel, and none are asked for again.
	_ = daemon_client_apply_line(&c, daemon_build_state_event(&d, tail = &State_Tail{sent = &d.tail_sent}))
	idle := daemon_build_state_event(&d, tail = &State_Tail{sent = &d.tail_sent})
	testing.expectf(t, len(idle) < 6000, "an unchanged state is small (%d bytes)", len(idle))
	_ = daemon_client_apply_line(&c, idle)
	testing.expect_value(t, st_fetch(&d, &c), 0)
	testing.expect_value(t, st_json(&c.state), st_json(&d.state))

	// A row opened in the app stays open across a state.
	c.state.threads[5].messages[97].steps_user_toggled = true
	c.state.threads[5].messages[3].steps_user_toggled = true

	// Any change the daemon makes ends up the same in the app, whatever arrived before it.
	state := rand.create(7)
	context.random_generator = runtime.default_random_generator(&state)
	refetch := 0
	for round in 0 ..< 300 {
		th := &d.state.threads[rand.int_max(len(d.state.threads))]
		n := len(th.messages)
		switch rand.int_max(8) {
		case 0, 1, 2: append(&th.messages, st_msg(n % 2 == 0, n, rand.int_max(6) == 0 ? 4000 : 5 + rand.int_max(300)))
		case 3: // streamed text reaches both
			if n == 0 do break
			m := &th.messages[n - 1]
			grown := strings.concatenate({m.text, " more"})
			delete(m.text)
			m.text = grown
			_ = daemon_client_apply_line(&c, fmt.tprintf(`{{"ev":"delta","thread_id":"%s","msg_idx":%d,"text":" more"}}`, th.id, n - 1))
		case 4: // an old message is edited
			if n == 0 do break
			m := &th.messages[rand.int_max(n)]
			delete(m.text)
			m.text = fmt.aprintf("edited %d", round)
		case 5: // rewound
			if n < 4 do break
			k := n - 1 - rand.int_max(n / 2)
			for &m in th.messages[k:] do store_message_destroy(&m)
			resize(&th.messages, k)
		case 6: // closed and another opened under a new id
			if round % 5 != 0 do break
			delete(th.id)
			th.id = fmt.aprintf("n%d", round)
		case 7: // half of what is missing arrives before the next change
			for &ct in c.state.threads do if ct.load_from > 0 {
				_ = daemon_client_apply_line(&c, daemon_history_line(&d, ct.id, ct.load_from))
				break
			}
		}
		_ = daemon_client_apply_line(&c, daemon_build_state_event(&d, tail = &State_Tail{sent = &d.tail_sent}))
		if round % 3 == 0 {
			refetch += st_fetch(&d, &c)
			if !testing.expectf(t, st_json(&c.state) == st_json(&d.state), "same after change %d", round) do return
		}
		free_all(context.temp_allocator)
	}
	testing.expect(t, refetch > 0, "edits of old messages were fetched again")

	// A page for a chat that closed meanwhile, or that no longer fits, is dropped without asking forever.
	_ = daemon_client_apply_line(&c, daemon_history_line(&d, "gone", 5))
	_ = daemon_client_apply_line(&c, daemon_history_line(&d, d.state.threads[5].id, 100000))
	// Clients that don't ask get everything, in one line.
	e: Daemon_Client
	daemon_client_init(&e, "", "", "")
	defer daemon_client_destroy(&e)
	_ = daemon_client_apply_line(&e, daemon_build_state_event(&d))
	testing.expect_value(t, st_json(&e.state), st_json(&d.state))
}

// A long reply reached the app piece by piece: a state says what it hashes to and leaves it out. What
// the app has wrong is asked for, and only that.
@(test)
test_state_leaves_out_a_long_reply_the_app_has :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	d: Daemon
	store_state_init(&d.state)
	defer {store_state_destroy(&d.state); state_tail_sent_destroy(&d)}
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	th := Store_Thread{id = strings.clone("t"), title = strings.clone("Chat"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1, live_from = -1, steer_ok = true}
	for i in 0 ..< 200 do append(&th.messages, st_msg(i % 2 == 0, i, 800))
	append(&d.state.threads, th)
	m := &d.state.threads[0].messages[199]
	_ = daemon_client_apply_line(&c, daemon_build_state_event(&d, tail = &State_Tail{sent = &d.tail_sent}))
	testing.expect(t, st_fetch(&d, &c) > 5)

	more := strings.repeat("more ", 8000, context.temp_allocator)
	grown := strings.concatenate({m.text, more})
	delete(m.text)
	m.text = grown
	_ = daemon_client_apply_line(&c, fmt.tprintf(`{{"ev":"delta","thread_id":"t","msg_idx":199,"text":"%s"}}`, more))
	ev := daemon_build_state_event(&d, tail = &State_Tail{sent = &d.tail_sent})
	testing.expectf(t, len(ev) < 6000, "the reply is not sent again (%d bytes)", len(ev))
	_ = daemon_client_apply_line(&c, ev)
	testing.expect_value(t, st_fetch(&d, &c), 0)
	testing.expect_value(t, st_json(&c.state), st_json(&d.state))

	m.worked_secs = 90 // something no piece of text said
	_ = daemon_client_apply_line(&c, daemon_build_state_event(&d, tail = &State_Tail{sent = &d.tail_sent}))
	testing.expect(t, len(c.state.threads[0].messages[199].text) == len(m.text) && c.state.threads[0].blank == 0, "the reply stays on screen meanwhile")
	testing.expect_value(t, st_fetch(&d, &c), 1) // not the 199 messages before it
	testing.expect_value(t, st_json(&c.state), st_json(&d.state))
}

// Hundreds of chats with long replies: one state stays far below what an app's connection may hold.
@(test)
test_state_has_a_largest_size :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	for ti in 0 ..< 60 {
		th := Store_Thread{id = fmt.aprintf("t%d", ti), title = strings.clone("Chat"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1, live_from = -1, steer_ok = true}
		for i in 0 ..< 2 do append(&th.messages, st_msg(true, i, i * 60000))
		append(&d.state.threads, th)
	}
	first := daemon_build_state_event(&d, tail = &State_Tail{})
	testing.expectf(t, len(first) < STATE_MAX_BYTES + (1 << 20), "%d bytes", len(first))
	_ = daemon_client_apply_line(&c, first)
	testing.expect(t, st_fetch(&d, &c) > 0, "the rest is asked for")
	testing.expect_value(t, st_json(&c.state), st_json(&d.state))
}
