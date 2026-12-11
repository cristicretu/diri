package diri

// Opt-in real-host test. Skipped unless DIRI_REAL_HOST names an ssh target.
//
//   DIRI_REAL_HOST=forge odin test src -define:ODIN_TEST_NAMES=diri.test_remote_real_host ...
//
// Drives the real code path against that host with the system ssh (BatchMode, so it never
// prompts): connect + bootstrap into ~/.diri-odin-host, check the installed helper's sha256 and
// the 0700/0600 modes, open a shell holder, run a command, kill the ssh link mid-output and
// check the replay has no gap or duplicate, open 10 shells at once, close everything and check
// that no holder process or socket is left. Prints connect / bootstrap / input->echo / reconnect
// timings as REAL lines.
//
// Cleanup: every session the test opens is ended through the helper protocol; Diri's own
// sessions on the host are never counted or touched. If a check failed and the test created
// ~/.diri-odin-host, it is removed when nothing else lives there; if everything passed the helper
// stays installed. Nothing else on the host is touched: no sudo, no packages, no services.
// Needs build/host/manifest.tsv (./build.sh).

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "../sysport/posix"
import "core:testing"
import "core:time"
import rp "../rproto"

@(private = "file")
rh_ssh :: proc(host, cmd: string) -> string {
	full := fmt.tprintf("/usr/bin/ssh -T -o BatchMode=yes -o ConnectTimeout=10 -- %s %s 2>&1", host, rh_quote(cmd))
	f := posix.popen(strings.clone_to_cstring(full, context.temp_allocator), "r")
	if f == nil do return ""
	sb := strings.builder_make(context.temp_allocator)
	buf: [4096]u8
	for {
		n := posix.fread(&buf[0], 1, len(buf), f)
		if n == 0 do break
		strings.write_bytes(&sb, buf[:n])
	}
	posix.pclose(f)
	return strings.trim_space(strings.to_string(sb))
}

@(private = "file")
rh_quote :: proc(s: string) -> string {
	out, _ := strings.replace_all(s, "'", `'\''`, context.temp_allocator)
	return strings.concatenate({"'", out, "'"}, context.temp_allocator)
}

@(private = "file")
rh_wait :: proc(cn: ^Remote_Conn, want: Remote_Host_State, ms: int) -> bool {
	for _ in 0 ..< ms / 5 {
		if remote_conn_state(cn) == want do return true
		time.sleep(5 * time.Millisecond)
	}
	return remote_conn_state(cn) == want
}

@(private = "file")
rh_read_until :: proc(fd: posix.FD, acc: ^[dynamic]u8, needle: string, ms: int, from := 0) -> bool {
	rd: [8192]u8
	deadline := time.tick_now()
	for time.duration_milliseconds(time.tick_since(deadline)) < f64(ms) {
		for {
			n := posix.read(fd, &rd[0], len(rd))
			if n <= 0 do break
			append(acc, ..rd[:n])
		}
		if strings.contains(string(acc[min(from, len(acc)):]), needle) do return true
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		posix.poll(&pfd, 1, 2)
	}
	return false
}

@(private = "file")
Rh_Sess :: struct {
	sid: string,
	fd:  posix.FD, // app end of the mux socketpair
	acc: [dynamic]u8,
}

@(private = "file")
rh_open :: proc(cn: ^Remote_Conn, sid: string, argv: []string) -> Rh_Sess {
	frame := make([dynamic]u8)
	rp.write_spawn(&frame, rp.Spawn_Req{sid = sid, agent = "Shell", title = "real-host test", argv = argv, env = {"TERM=xterm-256color"}, cols = 100, rows = 30})
	remote_conn_push(cn, Remote_Cmd{kind = .Spawn, sid = strings.clone(sid), frame = frame[:]})
	sv: [2]posix.FD
	posix.socketpair(.UNIX, .STREAM, .IP, &sv)
	remote_fd_flags(sv[0], true)
	remote_fd_flags(sv[1], true)
	remote_conn_push(cn, Remote_Cmd{kind = .Attach, sid = strings.clone(sid), mux_fd = sv[1], cols = 100, rows = 30})
	return Rh_Sess{sid = strings.clone(sid), fd = sv[0]}
}

@(private = "file")
rh_send :: proc(s: ^Rh_Sess, text: string) {
	diri_fd_write_all(i32(s.fd), raw_data(text), i32(len(text)))
}

@(private = "file")
rh_ms :: proc(t0: time.Tick) -> f64 { return time.duration_milliseconds(time.tick_since(t0)) }

@(private = "file")
rh_pct :: proc(xs: []f64, p: f64) -> f64 {
	if len(xs) == 0 do return 0
	s := slice.clone(xs, context.temp_allocator)
	slice.sort(s)
	return s[min(len(s) - 1, int(p * f64(len(s) - 1) + 0.5))]
}

@(test)
test_remote_real_host :: proc(t: ^testing.T) {
	host := os.get_env("DIRI_REAL_HOST", context.temp_allocator)
	if len(host) == 0 do return // opt-in only
	context.allocator = runtime.heap_allocator()
	if !testing.expect(t, remote_valid_target(host)) do return

	// Artifacts from this checkout's build.
	cwd, _ := os.get_working_directory(context.temp_allocator)
	for cand in ([]string{"build/host", "../build/host", "diri-odin/build/host"}) {
		p := strings.concatenate({cwd, "/", cand}, context.temp_allocator)
		if os.exists(strings.concatenate({p, "/manifest.tsv"}, context.temp_allocator)) do g_remote_cfg.artifact_dir = strings.clone(p)
	}
	if !testing.expect(t, len(g_remote_cfg.artifact_dir) > 0, "build/host/manifest.tsv missing: run ./build.sh") do return
	defer {delete(g_remote_cfg.artifact_dir); g_remote_cfg = {}}

	existed := rh_ssh(host, `test -e "$HOME/.diri-odin-host" && echo yes || echo no`) == "yes"
	// Diri itself may have sessions on the host: only this test's sessions are counted or touched.
	HOLDERS :: `pgrep -u "$(id -u)" -f '[.]diri-odin-host/bin/.* holder' | wc -l`
	holders_before := rh_ssh(host, HOLDERS)
	fmt.printfln("REAL host=%s preexisting=%v holders_before=%s", host, existed, holders_before)

	sids: [dynamic]string
	defer {
		for s in sids do delete(s)
		delete(sids)
	}
	ours :: proc(host: string, sids: []string) -> string {
		if len(sids) == 0 do return "0"
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `ls "$HOME/.diri-odin-host/s" 2>/dev/null | grep -c`)
		for s in sids do fmt.sbprintf(&sb, " -e %s", s) // sids are [a-z0-9]
		return rh_ssh(host, strings.to_string(sb))
	}
	defer {
		// On failure: end this test's sessions through the helper (never a broad kill), and remove
		// ~/.diri-odin-host only if the test created it and nothing else lives there.
		if testing.failed(t) {
			if c2 := remote_conn_start(host); c2 != nil {
				if rh_wait(c2, .Online, 30_000) {
					for s in sids do remote_conn_push(c2, Remote_Cmd{kind = .Kill, sid = strings.clone(s)})
					remote_conn_wake(c2)
					time.sleep(1500 * time.Millisecond)
				}
				remote_conn_stop(c2)
			}
			if !existed do _ = rh_ssh(host, `[ -z "$(ls -A "$HOME/.diri-odin-host/s" 2>/dev/null)" ] && rm -rf "$HOME/.diri-odin-host"; true`)
			fmt.printfln("REAL cleanup: ended this test's sessions")
		} else {
			fmt.printfln("REAL cleanup: all passed, helper left installed")
		}
	}

	// 1. Fresh connect: probe + upload + verify + serve.
	t0 := time.tick_now()
	cn := remote_conn_start(host)
	online := rh_wait(cn, .Online, 60_000)
	boot_ms := rh_ms(t0)
	if !testing.expectf(t, online, "online (state=%v err=%s)", remote_conn_state(cn), remote_conn_err(cn)) {
		remote_conn_stop(cn)
		return
	}
	uploads := cn.stat_uploads
	remote_conn_stop(cn)

	// 2. Installed: connect only.
	t0 = time.tick_now()
	cn = remote_conn_start(host)
	testing.expect(t, rh_wait(cn, .Online, 60_000))
	conn_ms := rh_ms(t0)
	testing.expect_value(t, cn.stat_uploads, 0)
	defer remote_conn_stop(cn)
	fmt.printfln("REAL bootstrap_ms=%.0f (uploads=%d) connect_ms=%.0f", boot_ms, uploads, conn_ms)

	// Host facts for Settings › Hosts.
	remote_conn_push(cn, Remote_Cmd{kind = .Stats})
	remote_conn_wake(cn)
	hs: Remote_Stats
	for k in 0 ..< 1000 {
		hs = remote_conn_stats(cn)
		if hs.have && hs.h.agents_ready do break
		if hs.have && k % 100 == 99 {remote_conn_push(cn, Remote_Cmd{kind = .Stats}); remote_conn_wake(cn)}
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, hs.have && hs.h.cores > 0 && hs.h.mem_total > 0 && hs.h.disk_total > 0 && hs.h.uptime_s > 0)
	fmt.printfln("REAL stats rtt_ms=%.0f cores=%d load=%.2f mem=%s/%s disk_free=%s/%s up=%s sessions=%d agents=%q",
		hs.rtt_ms, hs.h.cores, f64(hs.h.load_milli) / 1000, remote_fmt_bytes(hs.h.mem_total - hs.h.mem_avail), remote_fmt_bytes(hs.h.mem_total),
		remote_fmt_bytes(hs.h.disk_free), remote_fmt_bytes(hs.h.disk_total), remote_fmt_span(.EN, i64(hs.h.uptime_s)), hs.h.sessions, hs.h.agents)

	// 3. What landed on the host: right sha, owner-only modes.
	arts := remote_load_artifacts()
	plat := rh_ssh(host, "uname -sm")
	want := ""
	for a in arts do if (plat == "Linux x86_64" && a.platform == "linux-amd64") || (plat == "Linux aarch64" && a.platform == "linux-arm64") || (plat == "Darwin arm64" && a.platform == "darwin-arm64") {
		want = fmt.tprintf("%s %s", a.sha, a.build)
	}
	build := want[strings.index_byte(want, ' ') + 1:]
	got_sha := rh_ssh(host, fmt.tprintf(`sha256sum "$HOME/.diri-odin-host/bin/diri-odin-host-%s" | cut -c1-64`, build))
	testing.expectf(t, got_sha == want[:64], "installed sha %s, manifest %s", got_sha, want[:64])

	// 4. A shell: run a command, then measure keystroke echo.
	sh := rh_open(cn, "real0000000a", {"/bin/sh", "-i"})
	append(&sids, strings.clone(sh.sid))
	rh_send(&sh, "echo RES=$((6*7))\n")
	testing.expectf(t, rh_read_until(sh.fd, &sh.acc, "RES=42", 15_000), "command output (got %q)", string(sh.acc[:]))
	modes := rh_ssh(host, `cd "$HOME/.diri-odin-host" && stat -c '%a %n' . bin bin/* s s/*`)
	fmt.printfln("REAL modes:\n%s", modes)
	for line in strings.split_lines(modes, context.temp_allocator) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) != 2 do continue
		name := f[1]
		ok := false
		switch {
		case name == "." || name == "bin" || name == "s": ok = f[0] == "700"
		case strings.has_prefix(name, "bin/"):           ok = f[0] == "700"
		case strings.has_prefix(name, "s/"):             ok = f[0] == "600"
		}
		testing.expectf(t, ok, "mode %s on %s", f[0], name)
	}
	// 4b. The app quits and comes back: the whole link goes, a new one re-attaches. Same shell
	// process, and the screen so far is replayed.
	rh_send(&sh, "echo PID=$$.\n")
	testing.expect(t, rh_read_until(sh.fd, &sh.acc, ".\r\n", 10_000, strings.index(string(sh.acc[:]), "RES=42")))
	pid_before := ""
	if i := strings.last_index(string(sh.acc[:]), "PID="); i >= 0 {
		rest := string(sh.acc[i + 4:])
		if j := strings.index_byte(rest, '.'); j > 0 do pid_before = strings.clone(rest[:j], context.temp_allocator)
	}
	{
		a0 := time.tick_now()
		remote_conn_stop(cn)
		posix.close(sh.fd)
		cn = remote_conn_start(host)
		testing.expect(t, rh_wait(cn, .Online, 60_000))
		sv: [2]posix.FD
		posix.socketpair(.UNIX, .STREAM, .IP, &sv)
		remote_fd_flags(sv[0], true)
		remote_fd_flags(sv[1], true)
		remote_conn_push(cn, Remote_Cmd{kind = .Attach, sid = strings.clone(sh.sid), mux_fd = sv[1], cols = 100, rows = 30})
		sh.fd = sv[0]
		clear(&sh.acc)
		testing.expectf(t, rh_read_until(sh.fd, &sh.acc, fmt.tprintf("PID=%s.", pid_before), 15_000), "replayed after re-attach (got %q)", string(sh.acc[:]))
		testing.expect(t, strings.contains(string(sh.acc[:]), "RES=42"))
		from := len(sh.acc)
		rh_send(&sh, "echo PID2=$$.\n")
		testing.expectf(t, rh_read_until(sh.fd, &sh.acc, fmt.tprintf("PID2=%s.", pid_before), 10_000, from), "same shell process %s", pid_before)
		fmt.printfln("REAL reattach_after_app_restart_ms=%.0f pid=%s same_process=%v", rh_ms(a0), pid_before, strings.contains(string(sh.acc[from:]), fmt.tprintf("PID2=%s.", pid_before)))
	}

	echo: [dynamic]f64
	defer delete(echo)
	keys := "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN"
	for i in 0 ..< len(keys) {
		from := len(sh.acc)
		k0 := time.tick_now()
		rh_send(&sh, keys[i:i + 1])
		if !rh_read_until(sh.fd, &sh.acc, keys[i:i + 1], 5_000, from) do break
		append(&echo, rh_ms(k0))
	}
	rh_send(&sh, "\x15")
	testing.expect_value(t, len(echo), len(keys))
	fmt.printfln("REAL echo_ms p50=%.1f p95=%.1f max=%.1f (n=%d)", rh_pct(echo[:], 0.5), rh_pct(echo[:], 0.95), rh_pct(echo[:], 1.0), len(echo))

	// 5. Kill the ssh link mid-output; the holder keeps running and replays exactly what was missed.
	st := rh_open(cn, "real0000000b", {"/bin/sh", "-c", "i=0; while [ $i -lt 2000 ]; do i=$((i+1)); echo L$i.; [ $((i % 40)) -eq 0 ] && sleep 0.05; done; echo DONE; sleep 600"})
	append(&sids, strings.clone(st.sid))
	testing.expect(t, rh_read_until(st.fd, &st.acc, "L200.", 30_000))
	connects := cn.stat_connects
	r0 := time.tick_now()
	if pid := cn.ssh_pid; pid > 1 do posix.kill(-pid, .SIGKILL)
	for _ in 0 ..< 2000 {
		if cn.stat_connects > connects && remote_conn_state(cn) == .Online do break
		time.sleep(2 * time.Millisecond)
	}
	re_ms := rh_ms(r0)
	testing.expectf(t, cn.stat_connects > connects && remote_conn_state(cn) == .Online, "reconnected (state=%v)", remote_conn_state(cn))
	testing.expect(t, rh_read_until(st.fd, &st.acc, "DONE", 60_000))
	text := string(st.acc[:])
	testing.expect(t, !strings.contains(text, "\x1bc"))
	next := 1
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_space(line)
		if !strings.has_prefix(l, "L") || !strings.has_suffix(l, ".") do continue
		n := 0
		for ch in transmute([]u8)l[1:len(l) - 1] do n = n * 10 + int(ch - '0')
		if n != next {
			testing.expectf(t, false, "replay: line %d where %d was expected", n, next)
			break
		}
		next += 1
	}
	testing.expect_value(t, next, 2001)
	fmt.printfln("REAL reconnect_ms=%.0f replay_lines=%d", re_ms, next - 1)

	// 6. Ten shells at once.
	many: [10]Rh_Sess
	m0 := time.tick_now()
	for i in 0 ..< 10 {
		many[i] = rh_open(cn, fmt.tprintf("real000001%02d", i), {"/bin/sh", "-i"})
		append(&sids, strings.clone(many[i].sid))
		rh_send(&many[i], fmt.tprintf("echo READY%02d\n", i + 10))
	}
	ready := 0
	for i in 0 ..< 10 do if rh_read_until(many[i].fd, &many[i].acc, fmt.tprintf("READY%02d", i + 10), 30_000) do ready += 1
	testing.expect_value(t, ready, 10)
	fmt.printfln("REAL ten_shells_ms=%.0f ready=%d our_sockets=%s", rh_ms(m0), ready, ours(host, sids[:]))

	// 7. Close everything: no holder process or socket may remain.
	for s in sids do remote_conn_push(cn, Remote_Cmd{kind = .Kill, sid = strings.clone(s)})
	remote_conn_wake(cn)
	left_socks, left_procs := "", ""
	for _ in 0 ..< 40 {
		time.sleep(250 * time.Millisecond)
		left_socks = ours(host, sids[:])
		if left_socks == "0" do break
	}
	remote_conn_stop(cn)
	cn = nil
	time.sleep(500 * time.Millisecond)
	left_procs = rh_ssh(host, HOLDERS)
	testing.expectf(t, left_socks == "0", "this test's sockets left: %s", left_socks)
	testing.expectf(t, left_procs == holders_before, "holders %s, %s before the test", left_procs, holders_before)
	fmt.printfln("REAL after close: our_sockets=%s holders=%s (before %s)", left_socks, left_procs, holders_before)

	posix.close(sh.fd); delete(sh.acc); delete(sh.sid)
	posix.close(st.fd); delete(st.acc); delete(st.sid)
	for &m in many {posix.close(m.fd); delete(m.acc); delete(m.sid)}
}

// Chat on the real host (same opt-in, DIRI_REAL_HOST). Two parts:
//  1. One real turn of the host's own `claude` (whatever it is logged into; nothing local is
//     sent): "Reply with exactly PONG". If the host CLI is not logged in, that is reported and
//     the rest still runs.
//  2. Ten chats opened at once under one parent through the daemon's open_session op (the path
//     diri_open_sessions uses), each running a fake agent placed in ~/.diri-odin-host/test-bin
//     for the test and removed after. Checks nesting, output, and that nothing is left running.
@(private = "file")
RH_FAKE_AGENT :: `#!/bin/sh
IFS= read -r first
last=$(printf '%s' "$first" | sed 's/.*"text":"\([^"]*\)".*/\1/')
echo '{"type":"system","subtype":"init","session_id":"fake-'$$'"}'
i=0; while [ $i -lt 40 ]; do i=$((i+1)); printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"w%d "}}}\n' $i; done
printf '{"type":"result","is_error":false,"duration_ms":10,"result":"done: %s"}\n' "$last"
cat > /dev/null
`

@(private = "file")
rh_daemon_run :: proc(d: ^Daemon, ms: int) -> bool {
	for _ in 0 ..< ms / 10 {
		daemon_poll_jobs(d)
		if len(d.jobs) == 0 do return true
		time.sleep(10 * time.Millisecond)
	}
	return false
}

@(test)
test_remote_real_host_chat :: proc(t: ^testing.T) {
	host := os.get_env("DIRI_REAL_HOST", context.temp_allocator)
	if len(host) == 0 do return
	context.allocator = runtime.heap_allocator()
	cwd, _ := os.get_working_directory(context.temp_allocator)
	for cand in ([]string{"build/host", "../build/host", "diri-odin/build/host"}) {
		p := strings.concatenate({cwd, "/", cand}, context.temp_allocator)
		if os.exists(strings.concatenate({p, "/manifest.tsv"}, context.temp_allocator)) do g_remote_cfg.artifact_dir = strings.clone(p)
	}
	defer {delete(g_remote_cfg.artifact_dir); g_remote_cfg = {}}
	// Diri itself may be using the host meanwhile: compare against what ran before the test.
	COUNTS :: `ls "$HOME/.diri-odin-host/s" 2>/dev/null | grep -c '[.]sock$'; pgrep -u "$(id -u)" -f '[.]diri-odin-host/bin/.* holder' | wc -l`
	before := rh_ssh(host, COUNTS)
	defer {
		remote_chat_shutdown()
		_ = rh_ssh(host, `rm -rf "$HOME/.diri-odin-host/test-bin"`)
	}

	// 1. One real turn.
	{
		d: Daemon
		store_state_init(&d.state)
		defer store_state_destroy(&d.state)
		append(&d.state.threads, Store_Thread{id = strings.clone("t-real"), model_id = strings.clone(DEFAULT_MODEL_ID), host = strings.clone(host)})
		t0 := time.tick_now()
		daemon_launch_thread_turn(&d, 0, model_spec_by_id(DEFAULT_MODEL_ID), "Reply with exactly the word PONG and nothing else.", "", nil, false)
		finished := rh_daemon_run(&d, 180_000)
		th := &d.state.threads[0]
		reply := len(th.messages) > 1 ? strings.trim_space(th.messages[1].text) : ""
		fmt.printfln("REAL chat real_cli finished=%v ms=%.0f reply=%q error=%q resume_id_set=%v", finished, rh_ms(t0), reply, th.last_error, len(th.claude_sid) > 0)
		testing.expect(t, finished)
		if len(th.last_error) == 0 {
			testing.expectf(t, strings.contains(reply, "PONG"), "reply %q", reply)
			testing.expect(t, len(th.claude_sid) > 0)
		}
	}

	// 2. Ten at once under one parent, fake agent.
	home := rh_ssh(host, `printf %s "$HOME"`)
	_ = rh_ssh(host, fmt.tprintf("umask 077; mkdir -p \"$HOME/.diri-odin-host/test-bin\" && cat > \"$HOME/.diri-odin-host/test-bin/claude\" <<'DIRI_EOF'\n%sDIRI_EOF\nchmod 700 \"$HOME/.diri-odin-host/test-bin/claude\"", RH_FAKE_AGENT))
	g_remote_chat_env = []string{fmt.tprintf("PATH=%s/.diri-odin-host/test-bin:/usr/bin:/bin", home)}
	defer g_remote_chat_env = nil
	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-lead"), model_id = strings.clone(DEFAULT_MODEL_ID)})
	m0 := time.tick_now()
	for i in 0 ..< 10 {
		line := strings.concatenate({`{"op":"open_session","kind":"chat","parent_session_id":"t-lead","prompt":"task `, fmt.tprint(i + 1), `","host":"`, host, `"}`}, context.temp_allocator)
		daemon_handle_client_line(&d, -1, line)
	}
	testing.expect_value(t, len(d.jobs), 10)
	running := rh_ssh(host, COUNTS)
	ok := rh_daemon_run(&d, 60_000)
	fmt.printfln("REAL chat ten_fake finished=%v ms=%.0f sockets/holders_while_running=%q", ok, rh_ms(m0), running)
	testing.expect(t, ok)
	done := 0
	for &th in d.state.threads {
		if th.id == "t-lead" do continue
		testing.expect_value(t, th.parent_id, "t-lead")
		testing.expect_value(t, th.host, host)
		if len(th.messages) > 1 && strings.has_prefix(th.messages[1].text, "done: task") && len(th.last_error) == 0 do done += 1
	}
	testing.expect_value(t, done, 10)

	remote_chat_shutdown()
	left := ""
	for _ in 0 ..< 20 {
		time.sleep(250 * time.Millisecond)
		left = rh_ssh(host, COUNTS)
		if left == before do break
	}
	fmt.printfln("REAL chat sockets/holders before=%q after=%q", before, left)
	testing.expect_value(t, left, before)
}
