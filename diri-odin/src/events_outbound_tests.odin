#+build !windows
package diri

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

// A reply whose server takes the connection and never answers: the loop goes on, the words stay, and
// whoever asked hears how it ended.
@(test)
test_reply_to_a_stalled_server_does_not_hold_the_loop :: proc(t: ^testing.T) {
	d: Daemon
	store_state_init(&d.state)
	d.listen_fd = -1
	events_engine_init(&d.events)
	defer {
		store_state_destroy(&d.state)
		events_engine_destroy(&d.events)
	}
	server := diri_phone_listen(0x7F000001, 0)
	testing.expect(t, server >= 0)
	append(&d.state.pending_approvals, Pending_Approval{
		id = strings.clone("a1"), thread_id = strings.clone("t1"), action_kind = .Webhook_Post, status = .Pending,
		channel_or_url = fmt.aprintf("http://127.0.0.1:%d/hook", diri_phone_local_port(server)), draft_text = strings.clone("draft"),
	})
	ends: [2]posix.FD
	_ = posix.pipe(&ends)
	from := time.tick_now()
	daemon_handle_client_line(&d, i32(ends[1]), `{"op":"events_approve_action","approval_id":"a1","draft_text":"my words"}`)
	ms := time.duration_milliseconds(time.tick_since(from))
	testing.expectf(t, ms < 500, "one reply held the loop for %.0f ms", ms)

	// The app takes the card away meanwhile; what is saved still says pending.
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &d.state, true, for_clients = true)
	testing.expect(t, strings.contains(strings.to_string(sb), `"sending":true`))
	app: Store_State
	store_state_init(&app)
	defer store_state_destroy(&app)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &app))
	_, shown := events_find_active_approval_for_thread(app.pending_approvals[:], "t1")
	testing.expect_value(t, shown, 0)
	strings.builder_reset(&sb)
	store_state_write_json(&sb, &d.state, true)
	testing.expect(t, !strings.contains(strings.to_string(sb), `"sending"`))

	// Clicked again, or dismissed, while it is on its way: nothing changes.
	daemon_handle_client_line(&d, -1, `{"op":"events_approve_action","approval_id":"a1"}`)
	daemon_handle_client_line(&d, -1, `{"op":"events_dismiss_action","approval_id":"a1"}`)
	testing.expect_value(t, d.state.pending_approvals[0].status, Approval_Status.Pending)

	// The service stops first: the person is asked again, with the words, and told why.
	events_outbound_drain(&d, 50 * time.Millisecond)
	testing.expect_value(t, d.state.pending_approvals[0].status, Approval_Status.Failed)
	testing.expect_value(t, d.state.pending_approvals[0].error_msg, OUTBOUND_UNSURE)
	daemon_handle_client_line(&d, i32(ends[1]), `{"op":"events_approve_action","approval_id":"a1"}`)

	diri_fd_close(server) // the server goes away
	events_outbound_drain(&d)
	testing.expect_value(t, d.state.pending_approvals[0].status, Approval_Status.Failed)
	testing.expect_value(t, d.state.pending_approvals[0].draft_text, "my words")
	buf: [512]u8
	n := posix.read(ends[0], raw_data(buf[:]), len(buf))
	testing.expect(t, strings.has_prefix(string(buf[:max(n, 0)]), `{"ev":"mcp_result","ok":false`), string(buf[:max(n, 0)]))
	posix.close(ends[0])
	posix.close(ends[1])
}

@(test)
test_a_refused_reply_is_not_sent :: proc(t: ^testing.T) {
	ok, why := outbound_taken(.Slack_Reply, 200, `{"ok":false,"error":"not_in_channel"}`)
	testing.expect(t, !ok)
	testing.expect_value(t, why, "Slack refused it: not_in_channel")
	ok, _ = outbound_taken(.Slack_Reply, 200, `{"ok":true,"ts":"1"}`)
	testing.expect(t, ok)
	ok, why = outbound_taken(.Linear_Comment, 200, `{"errors":[{"message":"Entity not found"}]}`)
	testing.expect(t, !ok)
	testing.expect_value(t, why, "Linear refused it: Entity not found")
	ok, _ = outbound_taken(.Linear_Comment, 200, `{"data":{"commentCreate":{"success":true}}}`)
	testing.expect(t, ok)
	ok, _ = outbound_taken(.Linear_Comment, 200, `{"data":{"commentCreate":{"success":false}}}`)
	testing.expect(t, !ok)
	ok, _ = outbound_taken(.Webhook_Post, 200, `{"ok":false}`)
	testing.expect(t, ok, "a webhook's own words are its own")
}
