package diri

import "core:fmt"
import "core:testing"
import "../sysport/posix"

// A connection is its open socket and nothing else: whichever way the daemon is lost, the client
// ends with no descriptor, and the socket is closed rather than left behind for the reconnect.
@(test)
test_client_disconnect_closes_socket :: proc(t: ^testing.T) {
	diri_posix_ignore_sigpipe()
	// Our end is gone once the daemon's end can no longer write to it.
	our_end_closed :: proc(peer: i32) -> bool {
		b := u8('x')
		return posix.write(posix.FD(peer), &b, 1) < 0
	}

	zero: Daemon_Client
	testing.expect(t, !daemon_client_connected(&zero), "a client nobody connected is not on fd 0")
	testing.expect(t, !daemon_client_write_line(&zero, "{}"))
	daemon_client_disconnect(&zero)

	// 1. A write fails.
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	fds: [2]posix.FD // the reading end of a pipe: open, but nothing can be written to it
	testing.expect(t, posix.pipe(&fds) == .OK)
	c.fd = i32(fds[0])
	peer := i32(fds[1])
	testing.expect(t, daemon_client_connected(&c) && !our_end_closed(peer))
	testing.expect(t, !daemon_client_write_line(&c, "{}"), "the write fails")
	testing.expect(t, !daemon_client_connected(&c))
	testing.expect(t, our_end_closed(peer), "and the socket is closed, not leaked")
	testing.expect(t, !daemon_client_write_line(&c, "{}"))
	testing.expect(t, !daemon_client_poll(&c))
	posix.close(posix.FD(peer))

	// 2. The daemon closes its end: the next poll lets go, and says the screen changed.
	peer = ac_connect(&c)
	posix.close(posix.FD(peer))
	vis := false
	testing.expect(t, !daemon_client_poll(&c, &vis))
	testing.expect(t, vis && !daemon_client_connected(&c))

	// 3. Destroying a connected client closes it too.
	d: Daemon_Client
	daemon_client_init(&d, "", "", "")
	peer = ac_connect(&d)
	daemon_client_destroy(&d)
	testing.expect(t, !daemon_client_connected(&d) && our_end_closed(peer))
	posix.close(posix.FD(peer))
}

// `split_pane` and `open_tool_tab` are read into typed requests as they arrive; the words on the
// wire are the same as ever.
@(test)
test_client_pane_requests_parse :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)

	for w in ([]struct {wire: string, side: Split_Drop_Side}{{"left", .Left}, {"right", .Right}, {"bottom", .Below}, {"sideways", .Right}, {"none", .Right}}) {
		testing.expect(t, daemon_client_apply_line(&c, fmt.tprintf(`{{"ev":"split_pane","direction":"%s","session_id":"a","target_session_id":"b"}}`, w.wire)))
		testing.expect_value(t, c.pending_splits[len(c.pending_splits) - 1].side, w.side)
	}

	tab :: proc(c: ^Daemon_Client) -> ^Pending_Tool_Tab_Req {return &c.pending_tool_tabs[len(c.pending_tool_tabs) - 1]}
	testing.expect(t, daemon_client_apply_line(&c, `{"ev":"open_tool_tab","kind":"browser","url":"https://diri.sh","note_id":"","title":"Site","split":"none","target_session_id":"b"}`))
	testing.expect_value(t, tab(&c).target.(Browser_Tab_Req).url, "https://diri.sh")
	testing.expect_value(t, tab(&c).side, Split_Drop_Side.None)
	testing.expect(t, !tab(&c).target.(Browser_Tab_Req).reuse, "a sender that doesn't ask gets a tab of its own")
	testing.expect(t, daemon_client_apply_line(&c, `{"ev":"open_tool_tab","kind":"browser","url":"https://diri.sh","reuse":true,"tab":"simulator"}`))
	testing.expect(t, tab(&c).target.(Browser_Tab_Req).reuse)
	testing.expect_value(t, tab(&c).target.(Browser_Tab_Req).tab, "simulator")
	testing.expect(t, daemon_client_apply_line(&c, `{"ev":"open_tool_tab","kind":"note","note_id":"n1"}`))
	testing.expect_value(t, tab(&c).target.(Note_Tab_Req).note_id, "n1")
	testing.expect_value(t, tab(&c).side, Split_Drop_Side.Right) // the default when none is named
	testing.expect(t, !daemon_client_apply_line(&c, `{"ev":"open_tool_tab","kind":"teapot"}`), "a kind it doesn't know is skipped")
	testing.expect_value(t, len(c.pending_tool_tabs), 3)
}
