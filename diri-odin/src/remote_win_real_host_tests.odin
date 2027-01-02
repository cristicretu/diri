package diri

// Opt-in check of the app's own code against a real Windows host. Skipped unless
// DIRI_WINDOWS_HOST names an ssh target; scripts/windows_host_check.py runs it one stage at a time
// (DIRI_WINDOWS_HOST_STAGE) with a HOME of its own, and describes what it starts and leaves there.
//
// It prints "WIN" lines with markers, exit codes, sizes and timings. Never what the host said:
// names, addresses and folders stay there, and so do ssh's own words, which have them in.

import "base:runtime"
import "core:fmt"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "../sysport/posix"
import "core:time"

@(private = "file")
ms :: proc(since: time.Tick) -> int {return int(time.duration_milliseconds(time.tick_since(since)))}

// Runs one of remote_win_host.odin's scripts there, as the app does.
@(private = "file")
ask :: proc(host, what, script: string) -> (out: string, code: int) {
	t0 := time.tick_now()
	ok: bool
	out, code, ok = phone_run(remote_ssh_argv(host, remote_windows_command(script)), "", 1 << 20, 90_000)
	if !ok do code = -1
	fmt.printfln("WIN %s exit=%d bytes=%d ms=%d", what, code, len(out), ms(t0))
	return
}

@(private = "file")
probe :: proc(host: string, a: ^Remote_Artifact) -> (p: Remote_Win_Probe, ok: bool) {
	out, _ := ask(host, "probe", remote_windows_probe_script(a.build, a.sha))
	for line in strings.split_lines_iterator(&out) {
		if !strings.has_prefix(line, "DIRI-WIN ") do continue
		p, ok = remote_windows_parse_probe(line)
		fmt.printfln("WIN probe marker=DIRI-WIN understood=%v arch=%s shell=%v ready=%v", ok, p.arch, p.shell, p.ready)
		return
	}
	fmt.println("WIN probe marker=none")
	return
}

// How far a link got, without ssh's words.
@(private = "file")
say_link :: proc(what: string, cn: ^Remote_Conn, t0: time.Tick) {
	at, stuck := remote_setup_step(remote_conn_state(cn) == .Online, remote_conn_stats(cn), remote_conn_err(cn))
	fmt.printfln("WIN %s state=%v step=%v stuck=%v uploads=%d links=%d ms=%d", what, remote_conn_state(cn), at, stuck, cn.stat_uploads, cn.stat_connects, ms(t0))
}

@(private = "file")
online :: proc(cn: ^Remote_Conn, limit_ms: int) -> bool {
	t0 := time.tick_now()
	for remote_conn_state(cn) != .Online {
		if ms(t0) > limit_ms do return false
		time.sleep(20 * time.Millisecond)
	}
	return true
}

@(test)
test_remote_windows_real_host :: proc(t: ^testing.T) {
	host := os.get_env("DIRI_WINDOWS_HOST", context.temp_allocator)
	if len(host) == 0 do return // opt-in only
	context.allocator = runtime.heap_allocator()
	if !testing.expect(t, remote_valid_target(host)) do return
	cwd, _ := os.get_working_directory(context.temp_allocator)
	g_remote_cfg.artifact_dir = strings.concatenate({cwd, "/build/host"})
	g_remote_cfg.ssh_path = strings.clone(os.get_env("DIRI_WINDOWS_HOST_SSH", context.temp_allocator))
	defer {
		delete(g_remote_cfg.artifact_dir)
		delete(g_remote_cfg.ssh_path)
		g_remote_cfg = {}
	}
	art := remote_windows_artifact(remote_load_artifacts())
	if !testing.expect(t, art != nil, "run host/build.sh first") do return

	switch os.get_env("DIRI_WINDOWS_HOST_STAGE", context.temp_allocator) {
	case "probe":
		p, ok := probe(host, art)
		testing.expect(t, ok)
		testing.expect(t, p.shell == .Cmd)
	case "install":
		install(t, host, art)
	case "scripts":
		scripts(t, host)
	case "app":
		when ODIN_OS == .Darwin do app_stage(t, host)
	case "agents":
		when ODIN_OS == .Darwin do agents_stage(t, host)
	case "wake":
		wake_stage(t, host)
	case "settings":
		settings_stage(t, host)
	case "line":
		line_stage(t, host)
	case:
		testing.expect(t, false, "no such stage")
	}
}

// The whole way in, as the app takes it: it has to notice Windows by itself.
@(private = "file")
install :: proc(t: ^testing.T, host: string, art: ^Remote_Artifact) {
	for round in ([]string{"first-link", "second-link"}) {
		t0 := time.tick_now()
		cn := remote_conn_start(host)
		defer remote_conn_stop(cn)
		ok := online(cn, 180_000)
		say_link(round, cn, t0)
		if !testing.expect(t, ok) do return
		testing.expect(t, remote_conn_is_windows(cn))
		if round == "second-link" do testing.expect_value(t, cn.stat_uploads, 0)
	}
	p, ok := probe(host, art)
	testing.expect(t, ok && p.ready)
}

@(private = "file")
scripts :: proc(t: ^testing.T, host: string) {
	names := []string{"cmd", "claude", "codex", "agy", "grok", "git"}
	out, code := ask(host, "agents-script", remote_windows_agents_script(names))
	lines := strings.split_lines(strings.trim_space(out), context.temp_allocator)
	testing.expect(t, code == 0 && lines[len(lines) - 1] == "ok")
	for n in names {
		found := false
		for l in lines do if strings.equal_fold(l[strings.last_index_byte(l, '/') + 1:], n) do found = true
		fmt.printfln("WIN has %s=%v", n, found)
		if n == "cmd" do testing.expect(t, found)
	}

	out, code = ask(host, "folders-script", remote_windows_folders_script("~"))
	lines = strings.split_lines(strings.trim_space(out), context.temp_allocator)
	full := len(lines[0]) > 3 && lines[0][1:3] == ":/"
	fmt.printfln("WIN folders full_path=%v count=%d", full, len(lines) - 1)
	testing.expect(t, code == 0 && full)
	_, code = ask(host, "folders-script-missing", remote_windows_folders_script("~/no such folder here"))
	testing.expect_value(t, code, 3)

	out, code = ask(host, "mac-script", remote_windows_mac_script())
	testing.expect(t, code == 0 && strings.has_suffix(strings.trim_space(out), "ok"))
	mac, found := remote_find_mac(host, true)
	fmt.printfln("WIN mac found=%v", found)
	testing.expect(t, found)
	if found { // for the wake stage, which runs when nobody there can be asked
		f, err := os.open(mac_path(), os.O_WRONLY | os.O_CREATE | os.O_TRUNC, os.Permissions_Read_Write_All - os.Permissions{.Read_Group, .Write_Group, .Read_Other, .Write_Other})
		if err == nil {
			os.write_string(f, wake_mac_string(mac, context.temp_allocator))
			os.close(f)
		}
	}
}

@(private = "file")
mac_path :: proc() -> string {
	return fmt.tprintf("%s/mac", os.get_env("HOME", context.temp_allocator))
}

// The app without a window: a host added, a terminal opened, typed into and closed, then one chat
// turn through the daemon's code. The host is on its own logins: none of this computer's is sent.
@(private = "file")
app_stage :: proc(t: ^testing.T, host: string) {
	when ODIN_OS == .Darwin {
	if !testing.expect(t, strings.contains(os.get_env("HOME", context.temp_allocator), "diri-windows-check"), "needs a HOME of its own") do return
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	diri_os_wake_owner_only(true)
	defer diri_os_wake_owner_only(false)

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
	}
	frame :: proc(f: ^F, events: ..Event) {
		dark: bool
		ime, bg: [4]f32
		qc: i32
		diri_os_headless_run_loop(0.01)
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(events), i32(len(events)), 1100, 760, 1.0 / 60, f.quads, f.cap, &qc, &bg, &dark, &ime)
		free_all(context.temp_allocator)
	}
	shows :: proc(ts: ^Term_Session, want: string) -> bool {
		if ts == nil do return false
		sc := term_active_screen(ts)
		sb := strings.builder_make(context.temp_allocator)
		for c in sc.cells do if !c.wide_cont do strings.write_rune(&sb, c.ch == 0 ? ' ' : c.ch)
		return strings.contains(strings.to_string(sb), want)
	}
	terminal :: proc(idx: int) -> ^Term_Session {
		td := row_terminal(&g_app.agents[idx])
		if td == nil do return nil
		slot, has := td.slot.?
		return has ? g_app.terms[slot] : nil
	}
	until_shown :: proc(f: ^F, idx: int, want: string, limit_ms: int) -> bool {
		for t0 := time.tick_now(); ms(t0) < limit_ms; {
			frame(f)
			if shows(terminal(idx), want) do return true
		}
		return false
	}

	host := strings.clone(host)
	defer delete(host)
	f: F
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_accounts.loaded = true
	for p in Agent_Provider do if p != .Acp do _ = accounts_host_set(&g_accounts, host, p, HOST_ACCOUNT_OWN)
	for p in ([]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}) {
		if !testing.expect(t, remote_auth_resolve(&g_accounts, host, p).mode == .Host_Own) do return
	}
	fmt.println("WIN app logins_sent=none")

	remote_boot(&g_app)
	t0 := time.tick_now()
	hi := remote_add_host(host)
	if !testing.expect(t, hi >= 0) do return
	idx := remote_spawn(&g_app, hi, .Shell, -1)
	if !testing.expect(t, idx >= 0) do return
	sid := strings.clone(remote_agent_sid(&g_app.agents[idx]))
	defer delete(sid)
	ok := until_shown(&f, idx, "PS ", 120_000)
	say_link("app-link", g_remote.conns[hi], t0)
	fmt.printfln("WIN app terminal prompt=%v ms=%d", ok, ms(t0))
	if testing.expect(t, ok) {
		t0 = time.tick_now()
		typed := "echo ('app=' + (40+2))"
		ev := Event{kind = .Text, text_len = i32(len(typed))}
		copy(ev.text[:], typed)
		frame(&f, ev)
		frame(&f, Event{kind = .Key_Down, key = .Enter})
		ok = until_shown(&f, idx, "app=42", 30_000)
		fmt.printfln("WIN app terminal typed_and_answered=%v ms=%d", ok, ms(t0))
		testing.expect(t, ok)
	}

	// Closed as the person closes it: the session ends there too.
	testing.expect(t, remote_on_close(&g_app, idx))
	for _ in 0 ..< 200 do frame(&f)
	fmt.printfln("WIN app terminal closed=true")
	for cn in g_remote.conns do remote_conn_stop(cn)
	clear(&g_remote.conns)
	clear(&g_remote.hosts)
	clear(&g_remote.list_seen)
	if testing.failed(t) do return

	// Without a `claude` there, or signed out, it has to say so.
	reply, missing := chat_turn(t, host, "app")
	testing.expect(t, reply || missing)
	}
}

// One chat turn through the daemon's code.
@(private = "file")
chat_turn :: proc(t: ^testing.T, host, stage: string) -> (reply, missing: bool) {
	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	defer remote_chat_shutdown()
	append(&d.state.threads, Store_Thread{id = strings.clone("t-wincheck"), model_id = strings.clone(DEFAULT_MODEL_ID), host = strings.clone(host)})
	t0 := time.tick_now()
	daemon_launch_thread_turn(&d, 0, model_spec_by_id(DEFAULT_MODEL_ID), "Reply with exactly the word PONG and nothing else.", "", nil, false)
	for len(d.jobs) > 0 && ms(t0) < 180_000 {
		daemon_poll_jobs(&d)
		time.sleep(10 * time.Millisecond)
	}
	th := &d.state.threads[0]
	reply = len(th.messages) > 1 ? strings.contains(th.messages[1].text, "PONG") : false
	missing = strings.contains(th.last_error, "isn't installed on this computer")
	fmt.printfln("WIN %s chat ended=%v reply=%v cli_missing=%v other_error_bytes=%d ms=%d", stage, len(d.jobs) == 0, reply, missing, missing ? 0 : len(th.last_error), ms(t0))
	testing.expect(t, len(d.jobs) == 0)
	return
}

// Claude Code and Codex installed as the list does it, found without a new connection, and one chat with
// Claude signed in as this Mac is. Asked for by name only: it sends this account's Claude sign-in to the host.
@(private = "file")
agents_stage :: proc(t: ^testing.T, host: string) {
	when ODIN_OS == .Darwin {
	if !testing.expect(t, strings.contains(os.get_env("HOME", context.temp_allocator), "diri-windows-check"), "needs a HOME of its own") do return
	cn := remote_conn_start(host)
	found :: proc(cn: ^Remote_Conn, limit_ms: int) -> (claude, answered: bool) {
		for t0 := time.tick_now(); ms(t0) < limit_ms; {
			s := remote_conn_stats(cn)
			if s.have && s.h.agents_ready do return strings.contains(s.h.agents, "claude "), true
			remote_conn_hold(cn, 60_000)
			remote_conn_push(cn, Remote_Cmd{kind = .Stats})
			remote_conn_wake(cn)
			time.sleep(500 * time.Millisecond)
		}
		return
	}
	ok := online(cn, 60_000)
	was, answered := found(cn, 60_000)
	connects := cn.stat_connects
	t0 := time.tick_now()
	seen, err := remote_host_agents(host, true)
	fmt.printfln("WIN agents online=%v answered=%v looked=%v count=%d tools=%v ms=%d", ok, answered, len(err) == 0, card(seen.have), seen.tools, ms(t0))
	testing.expect(t, ok && answered && len(err) == 0)
	// Only these two, whatever else the list offers.
	for id in ([]string{"claude", "codex"}) {
		i := host_agent_index(id)
		fmt.printfln("WIN agents %s before=%v", id, i in seen.have)
		if testing.failed(t) || i in seen.have do continue
		t0 = time.tick_now()
		err = remote_install_run(host, i, true)
		fmt.printfln("WIN agents %s installed=%v reason_bytes=%d ms=%d", id, len(err) == 0, len(err), ms(t0))
		testing.expect(t, len(err) == 0)
	}
	remote_look_again(cn)
	now, again := found(cn, 60_000)
	seen, err = remote_host_agents(host, true)
	fmt.printfln("WIN agents claude_before=%v claude=%v codex=%v same_connection=%v", was, now, host_agent_index("codex") in seen.have, cn.stat_connects == connects)
	testing.expect(t, now && again && host_agent_index("codex") in seen.have && cn.stat_connects == connects)
	remote_conn_stop(cn)
	if testing.failed(t) do return

	// The sign-in is read as the app reads it. A test build never does unless told to.
	g_remote_auth_keychain_override = mac_claude_sign_in
	defer g_remote_auth_keychain_override = nil
	g_accounts.loaded = true
	res := remote_auth_resolve(&g_accounts, host, .Claude)
	left := i64(0)
	if v, jerr := json.parse(res.data, allocator = context.temp_allocator); jerr == .None {
		if o, is := v.(json.Object); is {
			if inner, has := o["claudeAiOauth"].(json.Object); has do o = inner
			#partial switch x in o["expiresAt"] {
			case json.Integer: left = i64(x) / 1000 - diri_now_unix()
			case json.Float:   left = i64(x) / 1000 - diri_now_unix()
			}
		}
	}
	fmt.printfln("WIN agents sign_in=%v minutes_left=%d", res.mode, left / 60)
	mem.zero_slice(res.data)
	if !testing.expect(t, res.mode == .Synced, "this Mac isn't signed in to Claude Code") do return
	// Renewed over there, it would stop working here.
	if !testing.expect(t, left > 30 * 60, "the sign-in is about to run out: use Claude Code here once first") do return
	reply, _ := chat_turn(t, host, "agents")
	testing.expect(t, reply)
	}
}

// remote_auth.odin's question to the Keychain, with the account's own HOME: it finds the keychain there.
@(private = "file")
mac_claude_sign_in :: proc(service: string, allocator := context.temp_allocator) -> ([]u8, bool) {
	when ODIN_OS == .Darwin {
		pw := posix.getpwuid(posix.getuid())
		if pw == nil do return nil, false
		home := fmt.tprintf("HOME=%s", pw.pw_dir)
		st, out, _, err := proc_exec(os.Process_Desc{command = {"/usr/bin/env", home, "/usr/bin/security", "find-generic-password", "-a", string(pw.pw_name), "-s", service, "-w"}}, allocator)
		if err != nil || !st.exited || st.exit_code != 0 do return nil, false
		trimmed := strings.trim_space(string(out))
		return transmute([]u8)trimmed, len(trimmed) > 0
	}
	return nil, false
}

// The computer is off. The packet goes out both ways, and the link keeps trying for its five minutes.
@(private = "file")
wake_stage :: proc(t: ^testing.T, host: string) {
	text := strings.trim_space(os.get_env("DIRI_WINDOWS_WAKE_MAC", context.temp_allocator))
	if len(text) == 0 {
		data, err := os.read_entire_file_from_path(mac_path(), context.temp_allocator)
		if err == nil do text = string(data)
	}
	mac, ok := wake_parse_mac(text)
	addr := os.get_env("DIRI_WINDOWS_WAKE_ADDR", context.temp_allocator)
	port := WAKE_PORT
	if s := os.get_env("DIRI_WINDOWS_WAKE_PORT", context.temp_allocator); len(s) > 0 {
		port = 0
		for c in s do port = c >= '0' && c <= '9' && port < 100_000 ? port * 10 + int(c - '0') : 100_000
	}
	if !testing.expect(t, ok && port > 0 && port < 65536 && (len(addr) == 0 || wake_valid_addr(addr)), "the network address, the address or the port is missing or wrong") do return

	_, code, _ := phone_run(remote_ssh_argv(host, "exit 0"), "", 1 << 16, 30_000)
	fmt.printfln("WIN wake ssh_exit_before=%d", code)
	if !testing.expect(t, code == 255, "it is on: shut it down first") do return

	p := wake_packet(mac)
	fmt.printfln("WIN wake broadcast_networks=%d", diri_udp_broadcast(raw_data(p[:]), WAKE_PACKET_LEN, WAKE_PORT))
	if len(addr) > 0 do fmt.printfln("WIN wake to_address=%d", diri_udp_send(strings.clone_to_cstring(addr, context.temp_allocator), i32(port), raw_data(p[:]), WAKE_PACKET_LEN))
	t0 := time.tick_now()
	cn := remote_conn_start(host)
	defer remote_conn_stop(cn)
	remote_conn_begin_wake(cn, {mac, addr, port})
	for ms(t0) < REMOTE_WAKE_WINDOW_MS + 30_000 && remote_conn_state(cn) != .Online && remote_conn_waking(cn) do time.sleep(50 * time.Millisecond)
	say_link("wake", cn, t0)
	fmt.printfln("WIN wake sent_again=%d missed=%v", cn.stat_wake_sends, remote_conn_wake_missed(cn))
	testing.expect(t, remote_conn_state(cn) == .Online)
}

// Reads the wake settings as the setup page does, after changing DIRI_WINDOWS_SET if it is given.
@(private = "file")
settings_stage :: proc(t: ^testing.T, host: string) {
	set: Maybe(Remote_Wake_Setting)
	name := os.get_env("DIRI_WINDOWS_SET", context.temp_allocator)
	for s in Remote_Wake_Setting do if fmt.tprint(s) == name do set = s
	if !testing.expect(t, (set != nil) == (len(name) > 0)) do return
	t0 := time.tick_now()
	f, err := remote_wake_settings(host, set)
	fmt.printfln("WIN settings set=%s read=%v reason_bytes=%d admin=%v cable=%v mac=%v ms=%d", len(name) > 0 ? name : "none", f.have, len(err), f.admin, f.cable, f.mac != {}, ms(t0))
	for s in Remote_Wake_Setting do fmt.printfln("WIN settings %v=%v raw=%d", s, f.settings[s], f.raw[s])
	testing.expect(t, f.have && len(err) == 0)
	if s, has := set.?; has do testing.expect(t, f.settings[s] == .Right)
}

// The line a person runs at the PC, with the key it already has (DIRI_WINDOWS_KEY), and once more.
@(private = "file")
line_stage :: proc(t: ^testing.T, host: string) {
	line := remote_windows_open_line(os.get_env("DIRI_WINDOWS_KEY", context.temp_allocator))
	if !testing.expect(t, len(line) > 0, "no key") do return
	for round in ([]string{"first", "second"}) {
		// Through stdin: with a long RSA key it doesn't fit in one of cmd's command lines.
		argv := make([dynamic]string, context.temp_allocator)
		append(&argv, "/bin/sh", "-c", `l=$1; shift; printf %s "$l" | "$@"`, "sh", line)
		append(&argv, ..remote_ssh_argv(host, remote_windows_command("& ([ScriptBlock]::Create([Console]::In.ReadToEnd()))")))
		t0 := time.tick_now()
		out, code, _ := phone_run(argv[:], "", 1 << 20, 90_000)
		fmt.printfln("WIN line round=%s exit=%d bytes=%d ms=%d", round, code, len(out), ms(t0))
		fmt.printfln("WIN line names_the_pc=%v fingerprint=%v", strings.contains(out, "In Diri, connect to:"), strings.contains(out, "SHA256:"))
		testing.expect(t, code == 0 && strings.contains(out, "In Diri, connect to:"))
	}
}
