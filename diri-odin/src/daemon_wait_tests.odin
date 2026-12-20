package diri

import "core:testing"

// Quiet agents don't keep the service awake; anything that goes by time still gets its short wait.
@(test)
test_daemon_rests_while_agents_are_quiet :: proc(t: ^testing.T) {
	d: Daemon
	defer delete(d.jobs)
	now := i64(100_000)
	testing.expect_value(t, daemon_wait_ms(&d, now, 0, false), 250)
	append(&d.jobs, Daemon_Job{stdout_fd = 5, stderr_fd = 6}, Daemon_Job{stdout_fd = 7, stderr_fd = -1})
	testing.expect_value(t, daemon_wait_ms(&d, now, now - 100, false), 25) // just said something
	testing.expect_value(t, daemon_wait_ms(&d, now, now - 2000, false), 250)
	testing.expect_value(t, daemon_wait_ms(&d, now, now - 2000, true), 25) // may not be listened to
	d.jobs[1].stdout_fd = -1
	testing.expect_value(t, daemon_wait_ms(&d, now, now - 2000, false), 25) // about to exit
	d.jobs[1] = Daemon_Job{stdout_fd = 7, exited = true}
	testing.expect_value(t, daemon_wait_ms(&d, now, now - 2000, false), 250) // something it left running has its output
}

when ODIN_OS != .Windows {
	// Another app has the webhook port: asked for again every few seconds, not on every pass.
	@(test)
	test_webhook_port_taken_is_not_asked_for_all_the_time :: proc(t: ^testing.T) {
		fd := diri_phone_listen(0x7F000001, 0) // any free port
		if !testing.expect(t, fd >= 0) do return
		defer diri_fd_close(fd)
		eng: Event_Engine
		defer delete(eng.config.sources)
		eng.config.webhook_port = int(diri_phone_local_port(fd))
		append(&eng.config.sources, Event_Source{name = "w", kind = .Webhook, enabled = true})
		events_sync_lazy_transports(&eng)
		testing.expect(t, !eng.webhook_running)
		first := eng.webhook_try_ms
		testing.expect(t, first > 0)
		events_sync_lazy_transports(&eng, tick = true)
		testing.expect_value(t, eng.webhook_try_ms, first)
		diri_fd_close(fd) // the other app quit, and the person saves the source again: at once
		fd = -1
		events_sync_lazy_transports(&eng)
		testing.expect(t, eng.webhook_running)
		diri_webhook_server_stop()
	}
}
