package diri

// Remote chat turns outlive a daemon restart.
//
// A turn on a host runs in a Holder there (remote_chat.odin), so when the daemon is killed or
// crashes the agent keeps going. Without this file the restarted daemon only saw an unfinished
// reply in the journal, called it interrupted, lost everything the agent said after that, and
// left the Holder on the host forever (nothing ever sent it Kill).
//
// The daemon now keeps <state dir>/remote-turns.json: one record per running remote turn
// (thread, host, Holder sid, reply message). It is rewritten only when that set changes, never
// per output byte. At boot, before the journal decides what was interrupted, every record whose
// thread and reply message are still there is adopted: the daemon attaches to
// the Holder from byte 0, the reply is emptied once the host answers, and the Holder replays the whole stream (512 KiB ring), so the reply
// is rebuilt by the ordinary line parser and the turn ends the ordinary way (exit or `result`).
// A Holder that is gone ends the turn with the host's "Session not found" error.

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "../sysport/posix"
import rp "../rproto"

REMOTE_TURNS_FILE :: "remote-turns.json"

Remote_Turn_Rec :: struct {
	tid, host, sid, ajid, model_id: string,
	provider:                       Agent_Provider,
	msg_idx:                        int,
	started_at:                     i64,
	stdin:                          bool,
	live:                           json.Object, // messages sent into the running process (live_turns.odin)
}

g_rturns_sig: u64 // signature of the set last written ({} = nothing running, nothing on disk)

remote_turns_path :: proc(state_path: string, allocator := context.temp_allocator) -> string {
	if len(state_path) == 0 do return ""
	i := strings.last_index_byte(state_path, '/')
	if i < 0 do return strings.clone(REMOTE_TURNS_FILE, allocator)
	return strings.concatenate({state_path[:i + 1], REMOTE_TURNS_FILE}, allocator)
}

remote_turns_json :: proc(d: ^Daemon, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"version":1,"turns":[`)
	n := 0
	for &j in d.jobs {
		if len(j.remote_host) == 0 || j.exited do continue
		ajid := ""
		if ti := store_find_thread(&d.state, j.thread_id); ti >= 0 && j.msg_idx >= 0 && j.msg_idx < len(d.state.threads[ti].messages) {
			ajid = d.state.threads[ti].messages[j.msg_idx].jid
		}
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		strings.write_string(&sb, `{"tid":`)
		json_write_str(&sb, j.thread_id)
		strings.write_string(&sb, `,"host":`)
		json_write_str(&sb, j.remote_host)
		strings.write_string(&sb, `,"sid":`)
		json_write_str(&sb, j.remote_sid)
		strings.write_string(&sb, `,"ajid":`)
		json_write_str(&sb, ajid)
		strings.write_string(&sb, `,"model":`)
		json_write_str(&sb, j.model_id)
		strings.write_string(&sb, `,"provider":`)
		json_write_str(&sb, provider_name(j.provider))
		fmt.sbprintf(&sb, `,"msg":%d,"started":%d,"stdin":%v,"live":{{"msgs":`, j.msg_idx, j.started_at, j.stdin_fd > 0)
		live_write_msgs(&sb, &j)
		if len(j.live.host_acct) > 0 {
			strings.write_string(&sb, `,"account":`)
			json_write_str(&sb, j.live.host_acct)
		}
		strings.write_string(&sb, "}}")
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb)
}

remote_turns_parse :: proc(data: []u8, allocator := context.temp_allocator) -> [dynamic]Remote_Turn_Rec {
	out := make([dynamic]Remote_Turn_Rec, allocator)
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return out
	root, ok := v.(json.Object)
	if !ok do return out
	arr, aok := root["turns"].(json.Array)
	if !aok do return out
	for e in arr {
		o, ook := e.(json.Object)
		if !ook do continue
		r := Remote_Turn_Rec{
			tid = strings.clone(json_obj_str(o, "tid", ""), allocator),
			host = strings.clone(json_obj_str(o, "host", ""), allocator),
			sid = strings.clone(json_obj_str(o, "sid", ""), allocator),
			ajid = strings.clone(json_obj_str(o, "ajid", ""), allocator),
			model_id = strings.clone(json_obj_str(o, "model", ""), allocator),
			msg_idx = json_obj_int(o, "msg", -1),
			started_at = json_obj_i64(o, "started", 0),
			stdin = json_obj_bool(o, "stdin", false),
		}
		r.live, _ = o["live"].(json.Object)
		pname := json_obj_str(o, "provider", "")
		known := false
		for p in Agent_Provider do if provider_name(p) == pname {r.provider = p; known = true}
		if !known || len(r.tid) == 0 || !remote_valid_target(r.host) || !rp.valid_sid(r.sid) do continue
		append(&out, r)
	}
	return out
}

@(private = "file")
rturns_sig :: proc(d: ^Daemon) -> u64 {
	sig: u64 = 0
	for &j in d.jobs {
		if len(j.remote_host) == 0 || j.exited do continue
		sig += (hash.fnv64a(transmute([]u8)j.thread_id) ~ hash.fnv64a(transmute([]u8)j.remote_sid)) | 1
		for &m in j.live.msgs do sig += u64(m.idx + 1) * (m.taken ? 2_000_003 : 1_000_003)
	}
	return sig
}

// daemon_poll_jobs, once per loop: rewrites remote-turns.json when the running set changed.
remote_turns_sync :: proc(d: ^Daemon) {
	sig := rturns_sig(d)
	if sig == g_rturns_sig do return
	path := remote_turns_path(d.state_path)
	if len(path) == 0 do return
	g_rturns_sig = sig
	if sig == 0 {
		os.remove(path)
		return
	}
	body := remote_turns_json(d)
	diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(body), i32(len(body)))
}

// Attaches to a turn's Holder that is already running (no Spawn): the stream replays from byte 0.
remote_chat_reattach :: proc(host, sid: string) -> (fd: posix.FD, ok: bool) {
	cn := remote_chat_conn(host)
	if cn == nil do return -1, false
	sv: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &sv) != .OK do return -1, false
	remote_fd_flags(sv[0], true)
	remote_fd_flags(sv[1], true)
	remote_conn_push(cn, Remote_Cmd{kind = .Attach, sid = strings.clone(sid), mux_fd = sv[1], cols = 400, rows = 50, chat = true})
	return sv[0], true
}

// Daemon boot, after a handoff is adopted and before the journal marks unfinished turns
// interrupted. Returns how many turns were picked up again.
remote_turns_adopt :: proc(d: ^Daemon) -> int {
	path := remote_turns_path(d.state_path)
	if len(path) == 0 do return 0
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(data) > 1 << 20 do return 0
	n := 0
	for r in remote_turns_parse(data) {
		ti := store_find_thread(&d.state, r.tid)
		if ti < 0 || daemon_find_job(d, r.tid) >= 0 do continue
		th := &d.state.threads[ti]
		if th.host != r.host do continue
		mi := -1
		if len(r.ajid) > 0 {
			#reverse for &m, i in th.messages do if m.jid == r.ajid {mi = i; break}
		}
		if mi < 0 && r.msg_idx >= 0 && r.msg_idx == len(th.messages) - 1 && len(r.ajid) == 0 do mi = r.msg_idx
		if mi < 0 || th.messages[mi].from_user do continue
		fd, ok := remote_chat_reattach(r.host, r.sid)
		if !ok do continue
		job := Daemon_Job{provider = r.provider, model_id = strings.clone(r.model_id), remote_host = strings.clone(r.host)}
		live_remote_adopt(&job, th, r.live)
		if len(job.live.msgs) > 0 do mi = job.live.msgs[0].idx // the replay starts with the first one
		th.running = true
		delete(th.last_error)
		th.last_error = ""
		job.thread_id = strings.clone(th.id)
		job.msg_idx = mi
		job.pid = -1
		job.stdout_fd = i32(fd)
		job.stderr_fd = -1
		job.started_at = r.started_at
		job.remote_sid = strings.clone(r.sid)
		job.remote_seen, job.remote_replay = true, true
		job.stdin_fd = r.stdin ? i32(remote_chat_dup(fd)) : -1
		append(&d.jobs, job)
		n += 1
	}
	g_rturns_sig = rturns_sig(d)
	if n > 0 {
		dlog("picked up %d remote turn(s) still running on their hosts", n)
		daemon_save_state(d)
	}
	return n
}

// A session a host lists that is a chat turn, not a terminal: chat turns are spawned with the
// provider's name ("claude", "codex", ...), terminals with a Tui_Agent_Kind ("Claude", "Shell").
// The app must not adopt them as terminal rows.
remote_listed_is_chat :: proc(agent: string) -> bool {
	for p in Agent_Provider do if provider_name(p) == agent do return true
	return false
}
