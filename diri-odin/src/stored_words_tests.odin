package diri

import "core:fmt"
import "core:strings"
import "core:testing"

// Fields that are enums in the app and words in state.json or on the socket. The words are read by
// older and newer versions of Diri: each must come back exactly as it was written.
@(test)
test_stored_words_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	round :: proc(src: string) -> string {
		s: Store_State
		store_state_init(&s)
		defer store_state_destroy(&s)
		if !store_state_parse_json(transmute([]u8)src, &s) do return ""
		sb := strings.builder_make(context.temp_allocator)
		store_state_write_json(&sb, &s, true)
		return strings.to_string(sb)
	}

	for p in ([]string{"claude", "codex", "gemini", "acp", ""}) {
		out := round(fmt.tprintf(`{{"version":1,"threads":[{{"id":"t","kind":"chat","last_provider":"%s","messages":[]}}]}}`, p))
		testing.expectf(t, strings.contains(out, fmt.tprintf(`"last_provider":"%s"`, p)), "last_provider %q: %s", p, out)
		testing.expect(t, strings.contains(out, `"kind":"chat"`), out)
	}
	testing.expect(t, !strings.contains(round(`{"version":1,"threads":[{"id":"t","messages":[]}]}`), `"kind"`), "a chat without a kind still has none")
	testing.expect_value(t, thread_kind_parse("teapot"), Thread_Kind.Other)

	for a in ([]string{"slack_reply", "github_comment", "linear_comment", "webhook_post"}) {
		out := round(fmt.tprintf(`{{"version":1,"threads":[],"pending_approvals":[{{"id":"a","thread_id":"t","action_kind":"%s","status":"pending"}}]}}`, a))
		testing.expectf(t, strings.contains(out, fmt.tprintf(`"action_kind":"%s"`, a)), "action_kind %q: %s", a, out)
	}

	for d in ([]Approval_Decision{.Allow, .Always, .Deny}) do testing.expect_value(t, approval_decision_parse(approval_decision_wire(d)), d)
	testing.expect_value(t, approval_decision_parse("yes please"), Approval_Decision.Deny)
	for m in Followup_Mode do testing.expect_value(t, send_mode_parse(send_mode_wire(m)), m)
	testing.expect_value(t, send_mode_parse("auto"), nil)
	testing.expect_value(t, send_mode_parse(""), nil)
}

// A send names its mode only when the person chose one for that message.
@(test)
test_send_mode_on_the_wire :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	peer := ac_connect(&c) // answer_cards_tests.odin
	defer ac_disconnect(&c, peer)
	for s in ([]struct {mode: Maybe(Followup_Mode), want: string}{{nil, ""}, {.Queue, `"mode":"queue"`}, {.Steer, `"mode":"steer"`}}) {
		testing.expect(t, daemon_client_send_prompt(&c, "t", 0, "claude-opus-5-5", "hi", "", mode = s.mode, msg_id = "j"))
		line := ac_drain(peer)
		testing.expect(t, len(s.want) > 0 ? strings.contains(line, s.want) : !strings.contains(line, `"mode"`), line)
	}

	d: Daemon
	testing.expect(t, !send_wants_steer(&d) && send_wants_steer(&d, .Steer), "the setting says queue")
	d.state.prefs.followup_mode = .Steer
	testing.expect(t, send_wants_steer(&d) && !send_wants_steer(&d, .Queue), "the setting says steer")
	testing.expect(t, followup_other(.Queue) == .Steer && followup_other(.Steer) == .Queue)
}
