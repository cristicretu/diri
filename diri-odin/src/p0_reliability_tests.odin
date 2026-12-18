package diri

import "../sysport/posix"
import "core:fmt"
import "core:strings"
import "core:testing"

@(test)
test_p0_streaming_poll_bounded_and_coalesced :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)

	fds: [2]posix.FD
	testing.expect_value(t, posix.pipe(&fds), posix.result.OK)
	defer posix.close(fds[1])
	diri_fd_set_blocking(i32(fds[0]), 0)
	c.fd = i32(fds[0])

	send :: proc(fd: posix.FD, s: string) {
		_ = posix.write(fd, raw_data(s), uint(len(s)))
	}

	// 5 concurrently streaming threads.
	send(fds[1], `{"ev":"state","state":{"threads":[` +
		`{"id":"t0","running":true,"messages":[{"text":"q0"},{"text":""}]},` +
		`{"id":"t1","running":true,"messages":[{"text":"q1"},{"text":""}]},` +
		`{"id":"t2","running":true,"messages":[{"text":"q2"},{"text":""}]},` +
		`{"id":"t3","running":true,"messages":[{"text":"q3"},{"text":""}]},` +
		`{"id":"t4","running":true,"messages":[{"text":"q4"},{"text":""}]}` +
		`]}}` + "\n")
	testing.expect(t, daemon_client_poll(&c), "initial 5-thread state applied")

	// Queue a burst of 150 deltas across the 5 streams (exceeds DAEMON_INPUT_POLL_MAX_LINES).
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 150 {
		tid := i % 5
		fmt.sbprintf(&sb, `{{"ev":"delta","thread_id":"t%d","msg_idx":1,"text":"%d,"}}`+"\n", tid, i)
	}
	send(fds[1], strings.to_string(sb))

	// Input-frame poll must honor the tight budget and signal more_pending so typing is never starved.
	more := false
	testing.expect(t, daemon_client_poll(&c, max_lines = DAEMON_INPUT_POLL_MAX_LINES, more_pending = &more), "first slice applied")
	testing.expect(t, more, "burst exceeding input poll budget yields to input and flags more_pending")

	// Drain remaining slices; every delta must arrive in order with zero drops.
	slices := 1
	for more && slices < 10 {
		more = false
		_ = daemon_client_poll(&c, max_lines = DAEMON_PUMP_MAX_LINES, more_pending = &more)
		slices += 1
	}
	testing.expect(t, !more, "remaining deltas drained cleanly")
	testing.expect(t, slices >= 2, "burst was split across frames")

	for ti in 0 ..< 5 {
		idx := store_find_thread(&c.state, fmt.tprintf("t%d", ti))
		testing.expect(t, idx >= 0, "thread present")
		want := strings.builder_make(context.temp_allocator)
		for i := ti; i < 150; i += 5 {
			fmt.sbprintf(&want, "%d,", i)
		}
		testing.expect_value(t, c.state.threads[idx].messages[1].text, strings.to_string(want))
	}
}

@(test)
test_p0_client_write_nonblocking_backpressure :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)

	fds: [2]posix.FD
	testing.expect_value(t, posix.pipe(&fds), posix.result.OK)
	defer posix.close(fds[0])
	diri_fd_set_blocking(i32(fds[0]), 0)
	diri_fd_set_blocking(i32(fds[1]), 0)
	c.fd = i32(fds[1])

	// Fill the OS pipe buffer without reading so writes hit EAGAIN; daemon_client_write_line must
	// queue in tx_buf instead of blocking the UI thread.
	chunk := strings.repeat("x", 4096, context.temp_allocator)
	queued := false
	sent_count := 0
	for i in 0 ..< 64 {
		ok := daemon_client_write_line(&c, chunk)
		testing.expect(t, ok, "write_line succeeds without blocking while below tx cap")
		sent_count += 1
		if len(c.tx_buf) > 0 {
			queued = true
			break
		}
	}
	testing.expect(t, queued, "backpressure queued bytes into tx_buf instead of stalling")

	// Drain reader and flush tx_buf: every byte written must arrive intact.
	total_read := 0
	buf: [8192]u8
	for iter := 0; iter < 512; iter += 1 {
		for {
			n := posix.read(fds[0], &buf[0], len(buf))
			if n <= 0 do break
			total_read += int(n)
		}
		_ = daemon_client_flush_tx(&c)
		if len(c.tx_buf) == 0 && total_read >= sent_count * (len(chunk) + 1) do break
	}
	testing.expect_value(t, len(c.tx_buf), 0)
	testing.expect_value(t, total_read, sent_count * (len(chunk) + 1))
}

@(test)
test_p0_auto_resume_providers_and_limits :: proc(t: ^testing.T) {
	due_saved := g_auto_resume_due
	defer g_auto_resume_due = due_saved

	// All local resumable providers (Claude, Codex, Gemini, Grok, Acp) auto-resume on SIGKILL/SIGSEGV/SIGABRT.
	providers := [?]Agent_Provider{.Claude, .Codex, .Gemini, .Grok, .Acp}
	for p in providers {
		testing.expect(t, auto_resume_provider_ok(p), fmt.tprintf("provider %v supports auto-resume", p))
		th := Store_Thread{
			id         = "t-crash",
			claude_sid = "c-1",
			codex_sid  = "x-1",
			gemini_sid = "g-1",
			grok_sid   = "k-1",
			acp_sid    = "a-1",
		}
		job := Daemon_Job{provider = p, exit_code = 137}
		g_auto_resume_due = 0
		auto_resume_on_finish(&th, &job, 500)
		testing.expect_value(t, th.auto.reason, Auto_Resume_Reason.Crash)
		testing.expect_value(t, th.auto.at, i64(500 + AUTO_RESUME_DELAY))
		testing.expect_value(t, g_auto_resume_due, i64(500 + AUTO_RESUME_DELAY))

		// Respects AUTO_RESUME_MAX cap.
		th_max := th
		th_max.auto = {n = AUTO_RESUME_MAX}
		auto_resume_on_finish(&th_max, &job, 600)
		testing.expect_value(t, th_max.auto.at, i64(0))
	}

	// Explicitly killed Codex/ACP persistent processes do NOT auto-resume.
	{
		th := Store_Thread{id = "t-codex-killed", codex_sid = "x-1"}
		cx := Codex_Run{killed = true}
		job := Daemon_Job{provider = .Codex, exit_code = 137, codex = &cx}
		auto_resume_on_finish(&th, &job, 700)
		testing.expect_value(t, th.auto.at, i64(0))
	}
	{
		th := Store_Thread{id = "t-acp-killed", acp_sid = "a-1"}
		ar := Acp_Run{killed = true}
		job := Daemon_Job{provider = .Acp, exit_code = 137, acp = &ar}
		auto_resume_on_finish(&th, &job, 700)
		testing.expect_value(t, th.auto.at, i64(0))
	}
}

@(test)
test_p0_auto_resume_transient_network_cut :: proc(t: ^testing.T) {
	due_saved := g_auto_resume_due
	defer g_auto_resume_due = due_saved

	// Positive transient network signatures.
	testing.expect(t, auto_resume_transient_network(1, "TypeError: fetch failed (ECONNRESET)"), "fetch failed")
	testing.expect(t, auto_resume_transient_network(1, "connect ECONNREFUSED 127.0.0.1:443"), "ECONNREFUSED")
	testing.expect(t, auto_resume_transient_network(1, "API error: 503 Service Unavailable"), "503")
	testing.expect(t, auto_resume_transient_network(0, "stream disconnected before response completed"), "live stream disconnect")

	// Negative non-transient failures (never retry silently).
	testing.expect(t, !auto_resume_transient_network(1, "401 Unauthorized: invalid_api_key"), "401 auth")
	testing.expect(t, !auto_resume_transient_network(1, "403 Forbidden: permission denied"), "403 permission")
	testing.expect(t, !auto_resume_transient_network(1, "Rate limit exceeded (429)"), "rate limit")
	testing.expect(t, !auto_resume_transient_network(143, "connection reset"), "SIGTERM never retries")
	testing.expect(t, !auto_resume_transient_network(127, "command not found"), "missing binary")
	testing.expect(t, !auto_resume_transient_network(0, ""), "clean turn")

	// Backoff across AUTO_RESUME_NET_MAX attempts spans at least a 30 s network cut.
	total_wait: i64 = 0
	for a in 0 ..< AUTO_RESUME_NET_MAX {
		total_wait += auto_resume_net_delay(a)
	}
	testing.expect(t, total_wait >= 30, fmt.tprintf("backoff %d s covers a 30 s network cut", total_wait))

	// Persistent server settling with exit_code 0 + stale err_buf MUST NOT falsely resume.
	{
		th := Store_Thread{id = "t-ok", claude_sid = "c-1"}
		job := Daemon_Job{provider = .Claude, exit_code = 0}
		append(&job.err_buf, ..transmute([]u8)string("old warning: ECONNRESET"))
		defer delete(job.err_buf)
		auto_resume_on_finish(&th, &job, 1000)
		testing.expect_value(t, th.auto.at, i64(0))
	}

	// Transient network drop arms .Network reason, clears last_error, and respects AUTO_RESUME_NET_MAX.
	{
		th := Store_Thread{
			id         = "t-net",
			gemini_sid = "g-1",
			last_error = strings.clone("network error: ETIMEDOUT"),
		}
		defer delete(th.last_error)
		job := Daemon_Job{provider = .Gemini, exit_code = 1}
		g_auto_resume_due = 0
		auto_resume_on_finish(&th, &job, 1000)
		testing.expect_value(t, th.auto.reason, Auto_Resume_Reason.Network)
		testing.expect_value(t, th.auto.at, i64(1000 + auto_resume_net_delay(0)))
		testing.expect_value(t, th.last_error, "")

		th.auto = {n = AUTO_RESUME_NET_MAX}
		th.last_error = strings.clone("network error: ETIMEDOUT")
		auto_resume_on_finish(&th, &job, 2000)
		testing.expect_value(t, th.auto.at, i64(0))
	}
}

@(test)
test_p0_client_reconnect_backoff :: proc(t: ^testing.T) {
	testing.expect_value(t, daemon_reconnect_delay_ms(0), i64(0))
	testing.expect_value(t, daemon_reconnect_delay_ms(1), i64(250))
	testing.expect_value(t, daemon_reconnect_delay_ms(2), i64(500))
	testing.expect_value(t, daemon_reconnect_delay_ms(3), i64(1000))
	testing.expect_value(t, daemon_reconnect_delay_ms(4), i64(2000))
	testing.expect_value(t, daemon_reconnect_delay_ms(10), i64(2000))
}
