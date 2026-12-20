package diri

// Chat turns on a host (daemon side). A thread with `host` set runs each turn's agent CLI on that
// host instead of here: the daemon keeps one Remote_Conn per host (its own ssh link, started on the
// first remote turn and dropped after REMOTE_CHAT_IDLE_S without one), spawns the CLI in a Holder
// with the same argv it would run locally, and reads its JSON events from the Holder's stream
// exactly like a local stdout pipe. A dropped link reconnects and the Holder replays what was
// missed, so the turn carries on. The CLI runs with the host's own login: no local token, MCP
// config or attachment path is sent.
//
// The Holder runs the CLI in a PTY, so lines end in "\r\n"; remote_chat_clean_line strips that.
//
// Claude reads its prompt and AskUserQuestion answers as stream-json on stdin (ask_user.odin), here
// written into the same session stream; the Holder feeds them to a stdin pipe (FLAG_PIPE_STDIN),
// since Claude refuses stream-json from a terminal. The protocol has no end-of-input, so where a
// local turn closes stdin on `result`, a remote one ends its Holder REMOTE_CHAT_EOF_GRACE_S later
// and counts as a clean exit.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:time"
import rp "../rproto"

REMOTE_CHAT_IDLE_S    :: 120
REMOTE_CHAT_OFFLINE_S :: 45
REMOTE_CHAT_EOF_GRACE_S :: 1.5 // a turn whose host stays unreachable this long fails with ssh's error

Remote_Exit :: struct {
	sid:  string,
	code: i32,
	msg:  string,
	cause: Remote_End_Cause, // terminals (term_end.odin): exited, gone from the host, never started
}

Remote_Chat_Link :: struct {
	host:      string,
	cn:        ^Remote_Conn,
	idle_from: time.Tick,
	busy:      bool,
}

g_rchat: [dynamic]Remote_Chat_Link

// Tests only: extra "K=V" for the remote CLI (a PATH with a fake agent).
g_remote_chat_env: []string

// Remote links never ask a window to redraw from the daemon process (it has none).
g_remote_headless: bool

remote_request_render :: proc() {
	if !g_remote_headless do diri_os_request_render()
}

remote_chat_conn :: proc(host: string) -> ^Remote_Conn {
	for &l in g_rchat do if l.host == host {
		l.busy = true
		return l.cn
	}
	if !remote_valid_target(host) do return nil
	g_remote_headless = true
	cn := remote_conn_start(host)
	append(&g_rchat, Remote_Chat_Link{host = strings.clone(host), cn = cn, busy = true})
	return cn
}

// Starts one turn: `argv` is exactly what would run locally; `cwd` is the host-side checkout
// ("" = the clone of `origin` the host finds under $HOME, else $HOME). Returns the read end of
// the turn's output stream (non-blocking).
remote_chat_start :: proc(host, sid, agent, title: string, argv: []string, cwd, origin: string, pipe_stdin := false, provider: Agent_Provider = .Acp) -> (fd: posix.FD, ok: bool) {
	cn := remote_chat_conn(host)
	if cn == nil do return -1, false
	sv: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &sv) != .OK do return -1, false
	remote_fd_flags(sv[0], true)
	remote_fd_flags(sv[1], true)
	env := make([dynamic]string, 0, 3 + len(g_remote_chat_env), context.temp_allocator)
	append(&env, "TERM=dumb", "NO_COLOR=1")
	append(&env, ..g_remote_chat_env)
	if provider != .Acp {
		remote_auth_prepare_conn(cn, &g_accounts, host, provider, &env)
	}
	frame := make([dynamic]u8)
	rp.write_spawn(&frame, rp.Spawn_Req{
		sid = sid, agent = agent, title = title, argv = argv, cwd = cwd, origin = origin,
		env = env[:], cols = 400, rows = 50, flags = pipe_stdin ? rp.FLAG_PIPE_STDIN : 0,
	})
	remote_conn_push(cn, Remote_Cmd{kind = .Spawn, sid = strings.clone(sid), frame = frame[:]})
	remote_conn_push(cn, Remote_Cmd{kind = .Attach, sid = strings.clone(sid), mux_fd = sv[1], cols = 400, rows = 50, chat = true})
	remote_conn_kick(cn) // a new turn is a user action: connect now
	return sv[0], true
}

// Ends the Holder of a finished or stopped turn.
remote_chat_kill :: proc(host, sid: string) {
	for &l in g_rchat do if l.host == host {
		if remote_conn_state(l.cn) != .Online {
			remote_kills_add(host, sid, diri_now_unix()) // remote_kills.odin: told when it is back
		}
		remote_conn_push(l.cn, Remote_Cmd{kind = .Kill, sid = strings.clone(sid)})
		remote_conn_wake(l.cn)
		return
	}
}

@(private = "file")
remote_chat_offline_s :: proc() -> i64 {
	return g_remote_cfg.offline_s > 0 ? i64(g_remote_cfg.offline_s) : REMOTE_CHAT_OFFLINE_S
}

// How the turn ended, once it has. A host that can't be reached ends a turn that never started, with
// its error. One that `started` goes on there without the connection: only the host says it is over.
remote_chat_poll :: proc(host, sid: string, offline_since: ^i64, started := false) -> (done: bool, code: i32, msg: string) {
	started_there := started
	for &l in g_rchat {
		if l.host != host do continue
		cn := l.cn
		sync.mutex_lock(&cn.mu)
		for e, i in cn.exits {
			if e.sid != sid do continue
			done, code, msg = true, e.code, strings.clone(e.msg, context.temp_allocator)
			delete(e.sid)
			delete(e.msg)
			ordered_remove(&cn.exits, i)
			break
		}
		sync.mutex_unlock(&cn.mu)
		if done do return
		if remote_conn_state(cn) == .Offline {
			now := max(diri_awake_ms() / 1000, 1) // asleep isn't waiting
			if offline_since^ == 0 do offline_since^ = now
			if sync.atomic_load(&cn.fatal) do started_there = false // only the person can fix this one
			if !started_there && now - offline_since^ >= remote_chat_offline_s() {
				err := remote_conn_err(cn)
				return true, -1, len(err) > 0 ? err : strings.concatenate({host, " is offline"}, context.temp_allocator)
			}
		} else {
			offline_since^ = 0
		}
		return false, 0, ""
	}
	return true, -1, "No connection"
}

REMOTE_CHAT_AWAY :: " can't be reached."

// Before the turn ends too: whatever it ended with, this isn't it.
remote_chat_note_clear :: proc(th: ^Store_Thread, job: ^Daemon_Job) {
	if len(job.remote_host) == 0 || !strings.has_prefix(th.last_error, fmt.tprintf("%s%s", job.remote_host, REMOTE_CHAT_AWAY)) do return
	delete(th.last_error)
	th.last_error = ""
}

// Says so in the chat while its host is out of reach, and takes it back.
remote_chat_offline_note :: proc(d: ^Daemon, job: ^Daemon_Job) {
	away := job.offline_since != 0 && diri_awake_ms() / 1000 - job.offline_since >= remote_chat_offline_s()
	if away == job.offline_said do return
	ti := store_find_thread(&d.state, job.thread_id)
	if ti < 0 do return
	th := &d.state.threads[ti]
	if away && len(th.last_error) == 0 {
		why := ""
		for &l in g_rchat do if l.host == job.remote_host do why = remote_conn_err(l.cn)
		th.last_error = fmt.aprintf("%s%s The agent keeps working there, and its reply shows up here when the connection is back.%s%s",
			job.remote_host, REMOTE_CHAT_AWAY, len(why) > 0 ? "\n" : "", why)
	} else if !away {
		remote_chat_note_clear(th, job)
	}
	job.offline_said = away
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

// The first output of a turn picked up after a restart: it starts over, so what was saved goes now
// and not before, when the host might never have answered.
remote_chat_replay_starts :: proc(d: ^Daemon, job: ^Daemon_Job) {
	job.remote_replay = false
	ti := store_find_thread(&d.state, job.thread_id)
	if ti < 0 do return
	th := &d.state.threads[ti]
	if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
	live_empty_message(&th.messages[job.msg_idx])
	if job.live.replay_ms > 0 do job.live.replay_ms = live_now_ms() + LIVE_REPLAY_MS // it starts now
	daemon_broadcast_state(d)
}

// Written by the link into a chat's stream where the host no longer had what was said
// (remote_conn.odin).
REMOTE_CHAT_GAP :: `{"type":"diri_gap"}`

remote_chat_on_gap :: proc(d: ^Daemon, job: ^Daemon_Job) {
	ti := store_find_thread(&d.state, job.thread_id)
	if ti < 0 do return
	th := &d.state.threads[ti]
	if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
	meta := Step_Meta{kind = .Narration, status = .Done}
	said := "Some of what happened here is missing: it was more than the host keeps"
	if msg_step_append(&th.messages[job.msg_idx], said, meta) do daemon_broadcast_step(d, th.id, job.msg_idx, said, meta)
}

// Called once per daemon loop with whether any remote turn is running per host: links with no
// turn for REMOTE_CHAT_IDLE_S are stopped (Holders on the host are unaffected).
remote_chat_gc :: proc(jobs: []Daemon_Job) {
	i := 0
	for i < len(g_rchat) {
		l := &g_rchat[i]
		busy := false
		for &j in jobs do if j.remote_host == l.host {busy = true; break}
		if busy || remote_kills_wait_for(l.host) {
			l.busy = true
		} else if l.busy {
			l.busy = false
			l.idle_from = time.tick_now()
		} else if time.duration_seconds(time.tick_since(l.idle_from)) >= REMOTE_CHAT_IDLE_S {
			remote_conn_stop(l.cn)
			delete(l.host)
			ordered_remove(&g_rchat, i)
			continue
		}
		i += 1
	}
}

remote_chat_shutdown :: proc() {
	// A Kill queued for a finished turn must reach the host before its link goes (up to 1 s).
	for l in g_rchat do remote_chat_flush(l.cn, 1000)
	for l in g_rchat {
		remote_conn_stop(l.cn)
		delete(l.host)
	}
	delete(g_rchat)
	g_rchat = nil
}

// A PTY line of agent JSON: drop the "\r" and anything a terminal put before the object.
remote_chat_clean_line :: proc(line: string) -> string {
	l := strings.trim_right(line, "\r")
	if i := strings.index_byte(l, '{'); i > 0 do l = l[i:]
	return l
}

// argv as built for a local spawn, without the trailing nil.
remote_chat_argv :: proc(argv: []cstring, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, len(argv), allocator)
	for a in argv {
		if a == nil do break
		append(&out, string(a))
	}
	return out[:]
}

// Where a new thread runs: "host" (+ "remote_cwd", "origin") from the request, else the parent's
// host when the parent runs on one, so a remote chat's helpers run beside it.
remote_chat_thread_target :: proc(th: ^Store_Thread, obj: json.Object, parent: ^Store_Thread) {
	host := strings.trim_space(json_obj_str(obj, "host", ""))
	if host == "local" || host == "This Mac" do return
	if len(host) > 0 {
		if !remote_valid_target(host) do return
		th.host = strings.clone(host)
		th.remote_cwd = strings.clone(strings.trim_space(json_obj_str(obj, "remote_cwd", "")))
		th.origin = strings.clone(strings.trim_space(json_obj_str(obj, "origin", "")))
		if len(th.origin) == 0 && len(th.cwd) > 0 {
			delete(th.origin)
			th.origin = rp.repo_origin_for_dir(th.cwd)
		}
		return
	}
	if parent != nil && len(parent.host) > 0 {
		th.host = strings.clone(parent.host)
		th.remote_cwd = strings.clone(parent.remote_cwd)
		th.origin = strings.clone(parent.origin)
	}
}

// ── App side ─────────────────────────────────────────────────────────────────

// Where the composer's next new chat runs, from the ⌘T "Run on" choice.
Remote_Chat_Target :: struct {
	host, remote_cwd, origin: string,
}

remote_chat_target_write :: proc(sb: ^strings.Builder, t: Remote_Chat_Target) {
	if len(t.host) == 0 do return
	strings.write_string(sb, `,"host":`)
	json_write_str(sb, t.host)
	strings.write_string(sb, `,"remote_cwd":`)
	json_write_str(sb, t.remote_cwd)
	strings.write_string(sb, `,"origin":`)
	json_write_str(sb, t.origin)
}

// Thread id -> host for chat rows that run on a host (rebuilt from each daemon state).
g_rchat_hosts: map[string]string

remote_chat_sync_hosts :: proc(app: ^App_State) {
	for k, v in g_rchat_hosts {delete(k); delete(v)}
	clear(&g_rchat_hosts)
	for &t in app.client.state.threads {
		if len(t.host) > 0 do g_rchat_hosts[strings.clone(t.id)] = strings.clone(t.host)
	}
}

// Host of any sidebar row: a remote terminal's record, or a chat thread's host. "" = this Mac.
remote_row_host :: proc(a: ^Agent_Thread) -> string {
	if remote_agent_is(a) do return remote_agent_host(a)
	if row_kind(a) == .Chat && len(g_rchat_hosts) > 0 {
		if h, ok := g_rchat_hosts[string(a.id_buf[:a.id_len])]; ok do return h
	}
	return ""
}

// ask_job_close_stdin on a remote job: the turn is over once the CLI has had a moment to finish.
remote_chat_stdin_closed :: proc(job: ^Daemon_Job) {
	if job.remote_eof_at == {} do job.remote_eof_at = time.tick_now()
}

// Daemon loop, per running remote job: ends the Holder once the grace after `result` has passed.
// True when it did (the job is then over; a killed session reports no exit of its own).
remote_chat_eof_tick :: proc(job: ^Daemon_Job) -> bool {
	if job.remote_eof_at == {} || job.remote_eof_kill do return false
	if time.duration_seconds(time.tick_since(job.remote_eof_at)) < REMOTE_CHAT_EOF_GRACE_S do return false
	job.remote_eof_kill = true
	remote_chat_kill(job.remote_host, job.remote_sid)
	return true
}

// Cached remote `diri-cua` binary path per SSH host (populated lazily via `diri-cua bootstrap`).
g_rchat_cua_bins: map[string]string

// Ensures `diri-cua` is bootstrapped on `host` and returns provider CLI flags that inject
// `diri-computer-use` MCP into a remote chat turn (Claude inline --mcp-config JSON or Codex -c).
// Fails soft (returns nil) if offline or unsupported so remote chats never fail to start.
remote_chat_cua_extra_args :: proc(
	host: string,
	provider: Agent_Provider,
	title: string,
	fast_worker: bool,
	allocator := context.temp_allocator,
) -> []string {
	if len(host) == 0 || !remote_valid_target(host) || len(g_remote_chat_env) > 0 do return nil
	if provider != .Claude && provider != .Codex do return nil

	remote_bin, cached := g_rchat_cua_bins[host]
	if !cached {
		local_cua, found := computer_use_discover_binary("", context.temp_allocator)
		if !found || len(local_cua) == 0 || !computer_use_is_native_binary(local_cua) do return nil
		st, stdout_b, _, perr := proc_exec(
			os.Process_Desc{command = {local_cua, "bootstrap", host}},
			context.temp_allocator,
		)
		if perr != nil || !st.exited || st.exit_code != 0 do return nil
		path := strings.trim_space(string(stdout_b))
		if len(path) == 0 || !strings.has_prefix(path, "/") do return nil
		g_rchat_cua_bins[strings.clone(host)] = strings.clone(path)
		remote_bin = g_rchat_cua_bins[host]
	}

	extra := make([dynamic]string, 0, 6, allocator)
	switch provider {
	case .Claude:
		if cua_json, ok_j := computer_use_mcp_config_json(remote_bin, .Claude, "", "", context.temp_allocator); ok_j {
			cua_json = cua_mcp_config_for_thread(cua_json, "", "", title, fast_worker = true)
			append(&extra, "--mcp-config", strings.clone(cua_json, allocator))
		}
	case .Codex:
		if cua_args, ok_c := computer_use_codex_cli_flags(remote_bin, allocator, "", "", title, "Codex", true); ok_c {
			for ca in cua_args do append(&extra, ca)
		}
	case .Gemini, .Grok, .Acp:
	}
	return extra[:]
}

// The turn's stdin: a second descriptor on the stream, so closing it leaves the output readable.
remote_chat_dup :: proc(fd: posix.FD) -> posix.FD {
	d := posix.dup(fd)
	if d >= 0 do posix.fcntl(d, .SETFD, posix.FD_CLOEXEC)
	return d
}

@(private = "file")
remote_chat_flush :: proc(cn: ^Remote_Conn, ms: int) {
	if remote_conn_state(cn) != .Online do return
	for _ in 0 ..< ms / 10 {
		sync.mutex_lock(&cn.mu)
		n := len(cn.cmds)
		sync.mutex_unlock(&cn.mu)
		if n == 0 do break
		time.sleep(10 * time.Millisecond)
	}
	time.sleep(50 * time.Millisecond) // one more pass of the link loop writes what it took
}
