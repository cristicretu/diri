package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
CE_OPUS :: "claude-opus-5-5"
@(private = "file")
CE_SONNET :: "claude-sonnet-5-5"

@(private = "file")
ce_obj :: proc(text: string) -> json.Object {
	v, _ := json.parse_string(text, allocator = context.temp_allocator)
	return v.(json.Object)
}

@(private = "file")
ce_own :: proc(th: ^Store_Thread, id: string) -> Maybe(Effort_Level) {
	e, own := chat_effort_own(th.efforts, id)
	return own ? e : nil
}

@(private = "file")
ce_add :: proc(d: ^Daemon, id, model: string) {
	append(&d.state.threads, Store_Thread{id = strings.clone(id), model_id = strings.clone(model), group_idx = -1})
}

@(test)
test_chat_effort_list :: proc(t: ^testing.T) {
	s := ""
	defer delete(s)
	chat_effort_put(&s, CE_OPUS, .Max)
	chat_effort_put(&s, CE_SONNET, .Default)
	chat_effort_put(&s, CE_OPUS, .Low)
	testing.expect_value(t, s, CE_SONNET + "\tdefault\n" + CE_OPUS + "\tlow\n")
	e, own := chat_effort_own(s, CE_SONNET)
	testing.expect(t, own && e == .Default, "Default, chosen, is not the same as none")
	_, own = chat_effort_own(s, "claude-opus")
	testing.expect(t, !own, "a shorter ID is another model")
	_, own = chat_effort_own("junk\nclaude-opus-5-5\tbogus\n", CE_OPUS)
	testing.expect(t, !own)
	was := strings.clone(s, context.temp_allocator)
	chat_effort_put(&s, "", .Max)
	chat_effort_put(&s, "a\tb", .Max)
	testing.expect_value(t, s, was)
	free_all(context.temp_allocator)
}

// Chats from before keep what they show; then one chat's level, the home page's and Settings' are
// three things.
@(test)
test_chat_effort_daemon :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	effort_clear()
	defer effort_clear()
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	ce_add(&d, "t-a", CE_OPUS)
	ce_add(&d, "t-b", CE_OPUS)
	home := Model_Spec{id = CE_OPUS, provider = .Claude, efforts = {.Low, .High, .Max}}
	effort_choose(home, .High)
	testing.expect(t, chat_efforts_daemon_boot(&d))
	testing.expect(t, !chat_efforts_daemon_boot(&d), "once")

	chat_effort_daemon_handle_op(&d, ce_obj(`{"op":"set_thread_effort","thread_id":"t-a","model_id":"claude-opus-5-5","level":"max"}`))
	chat_effort_daemon_handle_op(&d, ce_obj(`{"op":"set_thread_effort","thread_id":"t-a","model_id":"claude-opus-5-5","level":"turbo"}`))
	chat_effort_daemon_handle_op(&d, ce_obj(`{"op":"set_thread_effort","thread_id":"nope","model_id":"claude-opus-5-5","level":"low"}`))
	a, b := &d.state.threads[0], &d.state.threads[1]
	testing.expect_value(t, ce_own(a, CE_OPUS), Effort_Level.Max)
	testing.expect_value(t, ce_own(b, CE_OPUS), Effort_Level.High)
	testing.expect_value(t, effort_for_spec(home), Effort_Level.High)
	effort_choose(home, .Low) // the home composer
	effort_select(.Claude, .Low) // Settings
	testing.expect_value(t, chat_effort(a, home), Effort_Level.Max)
	testing.expect_value(t, chat_effort(b, home), Effort_Level.High)
	testing.expect_value(t, chat_effort(nil, home), Effort_Level.Low)

	// Another model starts where new chats do, and going back finds the level it was left at.
	daemon_handle_client_line(&d, -1, `{"op":"set_thread_model","thread_id":"t-a","model_id":"claude-sonnet-5-5"}`)
	effort_select(.Claude, .High)
	testing.expect_value(t, ce_own(a, CE_SONNET), Effort_Level.Low)
	testing.expect_value(t, ce_own(a, CE_OPUS), Effort_Level.Max)
	testing.expect_value(t, chat_effort(a, {id = CE_OPUS, provider = .Claude, efforts = {.Low}}), Effort_Level.Default) // one the model lacks

	// A copy of the chat has them too.
	c := store_thread_branch_clone(a, 0, "t-c", "Copy")
	defer store_thread_destroy(&c)
	testing.expect_value(t, c.efforts, a.efforts)
}

// A new chat takes the level its first message names, Default too; else the one new chats start with.
@(test)
test_chat_effort_new_thread :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	effort_clear()
	defer effort_clear()
	spec := model_spec_by_id(CE_OPUS)
	effort_choose(spec, .Max)
	for c in ([]struct {send: string, want: Effort_Level}{{`{"effort":"low"}`, .Low}, {`{"effort":"default"}`, .Default}, {`{"effort":""}`, .Max}, {`{}`, .Max}}) {
		th := Store_Thread{model_id = strings.clone(CE_OPUS)}
		defer store_thread_destroy(&th)
		chat_effort_daemon_new_thread(&th, ce_obj(c.send))
		chat_effort_pin(&th, spec)
		testing.expectf(t, ce_own(&th, CE_OPUS) == c.want, "%s: %v", c.send, ce_own(&th, CE_OPUS))
	}
}

// A message goes out at its chat's level, whoever sends it, and says Default when it is that.
@(test)
test_chat_effort_on_the_wire :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	effort_clear()
	defer effort_clear()
	prev := models_bank_published()
	defer models_bank_publish(prev)
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 1, context.temp_allocator)
	append(&per[.Claude], Model_Entry{id = CE_OPUS, label = "Opus 5.5", short = "Opus", provider = .Claude, listed = true, efforts = {.Low, .High, .Max}})
	status: [Agent_Provider]Model_Provider_Status
	models_bank_publish(model_bank_build(&per, status, 1, context.temp_allocator))
	effort_choose(model_spec_by_id(CE_OPUS), .High)

	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	append(&c.state.threads, Store_Thread{id = strings.clone("t-a"), model_id = strings.clone(CE_OPUS), efforts = strings.clone(CE_OPUS + "\tmax\n")})
	append(&c.state.threads, Store_Thread{id = strings.clone("t-b"), model_id = strings.clone(CE_OPUS), efforts = strings.clone(CE_OPUS + "\tdefault\n")})
	peer := ac_connect(&c) // answer_cards_tests.odin
	defer ac_disconnect(&c, peer)
	for s in ([][2]string{{"t-a", `"effort":"max"`}, {"t-b", `"effort":"default"`}, {"t-new", `"effort":"high"`}}) {
		testing.expect(t, daemon_client_send_prompt(&c, s[0], 0, CE_OPUS, "hi", "", msg_id = "j"))
		line := ac_drain(peer)
		testing.expect(t, strings.contains(line, s[1]), line)
	}
	testing.expect(t, daemon_client_set_thread_effort(&c, "t-a", CE_OPUS, .Default))
	line := ac_drain(peer)
	testing.expect(t, strings.contains(line, `{"op":"set_thread_effort","thread_id":"t-a","model_id":"claude-opus-5-5","level":"default"}`), line)

	// What the daemon starts by itself runs at the chat's level too.
	testing.expect_value(t, chat_spec(&c.state.threads[0]).effort, Effort_Level.Max)
	testing.expect_value(t, chat_spec(&c.state.threads[1]).effort, Effort_Level.Default)
}

// Every agent's models, not only Claude's: a level set in one chat stays there.
@(test)
test_chat_effort_every_agent :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	effort_clear()
	defer effort_clear()
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	for p in Agent_Provider {
		id := fmt.tprintf("%s-model", provider_name(p))
		for &th in d.state.threads do store_thread_destroy(&th)
		clear(&d.state.threads)
		ce_add(&d, "t-a", id)
		ce_add(&d, "t-b", id)
		spec := Model_Spec{id = id, provider = p, efforts = {.Low, .High, .Max}}
		effort_choose(spec, .High)
		for &th in d.state.threads do chat_effort_pin(&th, spec)
		chat_effort_put(&d.state.threads[0].efforts, id, .Max)
		effort_choose(spec, .Low)
		testing.expectf(t, chat_effort(&d.state.threads[0], spec) == .Max, "%v: the chat it was picked in", p)
		testing.expectf(t, chat_effort(&d.state.threads[1], spec) == .High, "%v: the other", p)
	}
}

// Codex's speed, the same way: old chats keep what they show, one chat's pick is its own, and so is
// the home page's.
@(test)
test_chat_speed_daemon :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	effort_clear()
	defer effort_clear()
	SOL :: "gpt-6.2-sol"
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	ce_add(&d, "t-a", SOL)
	ce_add(&d, "t-b", SOL)
	ce_add(&d, "t-c", CE_OPUS)
	speed_select(.Codex, "priority")
	testing.expect(t, chat_efforts_daemon_boot(&d))
	testing.expect(t, !chat_efforts_daemon_boot(&d), "once")
	a, b, c := &d.state.threads[0], &d.state.threads[1], &d.state.threads[2]
	testing.expect_value(t, c.speed, "") // not a Codex chat
	daemon_handle_client_line(&d, -1, `{"op":"set_thread_speed","thread_id":"t-a","speed":"ultrafast"}`)
	daemon_handle_client_line(&d, -1, `{"op":"set_thread_speed","thread_id":"t-a","speed":""}`)
	daemon_handle_client_line(&d, -1, `{"op":"set_thread_speed","thread_id":"nope","speed":"default"}`)
	speed_select(.Codex, SPEED_STANDARD) // the home composer
	testing.expect_value(t, speed_wire_for_model(SOL, a), "ultrafast")
	testing.expect_value(t, speed_wire_for_model(SOL, b), "priority")
	testing.expect_value(t, speed_wire_for_model(SOL, nil), SPEED_STANDARD)
	testing.expect_value(t, model_trigger_label(model_spec_by_id(SOL), b), "GPT-6.2-Sol · Fast")
	daemon_handle_client_line(&d, -1, `{"op":"set_thread_model","thread_id":"t-c","model_id":"gpt-6.2-sol"}`)
	testing.expect_value(t, c.speed, SPEED_STANDARD) // moved to Codex: where new chats start

	fork := store_thread_branch_clone(a, 0, "t-d", "Copy")
	defer store_thread_destroy(&fork)
	testing.expect_value(t, fork.speed, "ultrafast")
}

// A new chat's first message says its speed; never picked is kept as that, so a pick made elsewhere
// later doesn't reach it.
@(test)
test_chat_speed_new_thread :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	effort_clear()
	defer effort_clear()
	SOL :: "gpt-6.2-sol"
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	peer := ac_connect(&c) // answer_cards_tests.odin
	defer ac_disconnect(&c, peer)
	for want in ([]string{SPEED_UNSET, "priority"}) {
		if want != SPEED_UNSET do speed_select(.Codex, want)
		testing.expect(t, daemon_client_send_prompt(&c, "t-new", 0, SOL, "hi", "", msg_id = "j"))
		line := ac_drain(peer)
		testing.expect(t, strings.contains(line, fmt.tprintf(`"speed":"%s"`, want)), line)
		th := Store_Thread{model_id = strings.clone(SOL)}
		defer store_thread_destroy(&th)
		codex_modes_daemon_new_thread(&th, ce_obj(line))
		speed_select(.Codex, "ultrafast")
		testing.expect(t, !chat_speed_pin(&th, model_spec_by_id(SOL)))
		testing.expect_value(t, speed_wire_for_model(SOL, &th), want == SPEED_UNSET ? "" : want)
	}
	testing.expect(t, daemon_client_send_prompt(&c, "t-new", 0, CE_OPUS, "hi", "", msg_id = "j"))
	line := ac_drain(peer)
	testing.expect(t, !strings.contains(line, `"speed"`), line)
}
