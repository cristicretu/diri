package diri

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
se_state :: proc(msgs: string, rest := "") -> string {
	return fmt.tprintf(`{{"ev":"state","state":{{"version":1,"prefs":{{"onboarding_completed":true}},"groups":[],"threads":[{{"id":"t-a","group_idx":-1,"title":"A","model_id":"claude-opus-5-5","last_provider":"claude","updated_at":100,"messages":[{{"from_user":true,"jid":"j-1","text":"hi"}},{{"jid":"j-1.a","text":"Hello."}}%s]%s}}]}}}}`, msgs, rest)
}

@(private = "file")
se_app :: proc() -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.notes_hydrated = true
	app.active_agent, app.prev_active_agent, app.new_chat_group, app.split_vis.resizing_div = -1, -1, -1, -1
	daemon_client_init(&app.client, "", "", "")
	return app
}

// Enter in an open chat, and a daemon that takes its time: the message is there at once, stays through
// other news, and becomes the daemon's own copy when that comes.
@(test)
test_followup_shows_before_the_daemon_answers :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	app := se_app()
	defer free(app)
	defer thread_drafts_destroy(app)
	defer daemon_client_destroy(&app.client)
	peer := ac_connect(&app.client)
	defer ac_disconnect(&app.client, peer)
	c := &app.client
	send :: proc(app: ^App_State, text: string) {
		_ = field_append_text(&app.composer_field, text, true)
		submit_prompt(app, field_str(&app.composer_field))
	}
	open :: proc(app: ^App_State, line: string) -> ^Store_Thread {
		_ = daemon_client_apply_line(&app.client, line)
		sync_app_from_daemon(app)
		select_agent(app, find_agent_idx_by_id(app, "t-a"))
		return &app.client.state.threads[0]
	}

	th := open(app, se_state(""))
	send(app, "and then?")
	if !testing.expect_value(t, len(th.messages), 4) do return
	testing.expect(t, th.messages[2].from_user && th.messages[2].text == "and then?", "the message, in the frame it was sent")
	testing.expect(t, !th.messages[3].from_user && th.running, "and its agent at work under it")
	jid := strings.clone(c.sent_jid, context.temp_allocator)
	testing.expect(t, len(jid) > 0 && strings.contains(ac_drain(peer), jid), "under the id the daemon was given")

	_ = daemon_client_apply_line(c, se_state("")) // another chat's news
	th = &c.state.threads[0]
	testing.expect_value(t, len(th.messages), 4)
	testing.expect(t, th.running)

	took := fmt.tprintf(`,{{"from_user":true,"jid":"%s","text":"and then?"}},{{"jid":"%s.a","text":""}}`, jid, jid)
	_ = daemon_client_apply_line(c, se_state(took, `,"running":true`))
	th = &c.state.threads[0]
	testing.expect_value(t, len(th.messages), 4)
	testing.expect_value(t, len(c.echoes), 0)

	// The daemon let it wait after all: among the waiting ones, not in both places.
	th = open(app, se_state(""))
	send(app, "one more")
	testing.expect_value(t, len(th.messages), 4)
	_ = daemon_client_apply_line(c, se_state("", fmt.tprintf(`,"queued":[{{"id":"q-1","jid":"%s","prompt":"one more"}}]`, c.sent_jid)))
	th = &c.state.threads[0]
	testing.expect_value(t, len(th.messages), 2)
	testing.expect_value(t, len(th.queued), 1)

	// It never took it.
	th = open(app, se_state(""))
	send(app, "lost")
	testing.expect_value(t, len(c.echoes), 1)
	c.echoes[0].sent_at = time.Tick{_nsec = time.tick_now()._nsec - i64(SEND_ECHO_MAX_MS + 1000) * 1_000_000}
	send_echoes_tick(c)
	testing.expect_value(t, len(c.state.threads[0].messages), 2)
	testing.expect(t, !c.state.threads[0].running && len(c.echoes) == 0)

	// A message that waits for a busy agent is the daemon's to show.
	th = open(app, se_state("", `,"running":true,"live_ok":true,"steer_ok":true,"live_from":0`))
	send(app, "when you are done")
	testing.expect_value(t, len(th.messages), 2)
	testing.expect_value(t, len(c.echoes), 0)
}

// The daemon sends an unchanged chat as nothing but what its messages hash to. A message laid over it must
// not make the app think its copy is wrong and fetch the chat again.
@(test)
test_followup_echo_keeps_the_long_chat :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	defer store_state_destroy(&d.state)
	defer state_tail_sent_destroy(&d)
	th := Store_Thread{id = strings.clone("t-a"), title = strings.clone("A"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1, live_from = -1}
	for i in 0 ..< 60 do append(&th.messages, Store_Message{from_user = i % 2 == 0, model_id = strings.clone("claude-opus-5-5"), text = fmt.aprintf("message %d", i), jid = fmt.aprintf("j-%d", i)})
	append(&d.state.threads, th)
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	tail := State_Tail{sent = &d.tail_sent}
	_ = daemon_client_apply_line(&c, daemon_build_state_event(&d)) // all of it
	_ = daemon_client_apply_line(&c, daemon_build_state_event(&d, tail = &tail))
	testing.expect_value(t, c.state.threads[0].load_from, 0)

	send_echo_start(&c, "t-a", "j-new", "next", "claude-opus-5-5", nil)
	for _ in 0 ..< 3 {
		_ = daemon_client_apply_line(&c, daemon_build_state_event(&d, tail = &tail))
		got := &c.state.threads[0]
		testing.expect_value(t, len(got.messages), 62)
		testing.expect_value(t, got.load_from, 0)
		testing.expect_value(t, got.messages[5].text, "message 5")
	}
}
