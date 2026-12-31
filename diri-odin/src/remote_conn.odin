package diri

// Remote hosts, transport side: ONE `ssh -T` per host, carrying the framed protocol in
// ../rproto to a bootstrapped `diri-odin-host serve` (../host). Each host runs on its own
// background thread; the main thread only enqueues commands and reads an atomic state byte.
//
// Terminals: every attached remote session is a socketpair. The app end is the Term_Session's
// master_fd, so the terminal view, input, selection and status code are unchanged; the thread end
// is multiplexed onto the ssh link here. Output carries absolute sequence numbers: after a drop
// the thread re-attaches from the last byte it received and the holder replays exactly the
// missed bytes (no gaps, no duplicates). If the holder's ring overflowed meanwhile, the terminal
// is reset (RIS) and repainted from the oldest kept byte plus a resize nudge.
//
// Bootstrap (idempotent, versioned): one ssh runs a fixed script that execs
// ~/.diri-odin-host/bin/diri-odin-host-<build> when present with a known sha256, else prints the
// platform; we then upload the matching artifact to a nonce temp file, verify its sha256 on the
// host, chmod 700 and rename it into place, and retry. Builds are never overwritten in place
// under another id; `serve` deletes builds no live holder references. A host that doesn't run the
// script may be a Windows one: remote_win_host.odin has the same steps for it.
//
// Liveness: a Ping every 5 s; a ping unanswered for 7 s (and no frame for 12 s) = dead link. Time
// the thread spent suspended (Mac asleep, App Nap) is never counted as silence: after a gap the
// link is probed again instead of being declared dead. States: Connecting (first try), Online,
// Reconnecting (lost it, retrying), Offline (3+ failed attempts), Idle (lazy links with nothing
// to do: no ssh at all).
//
// Retries back off exponentially with jitter (2 s, 4 s, 8 s ... capped at 5 min); a link that
// dropped within 30 s of coming up counts as a failure, so a link that keeps dying cannot storm.
// The back-off resets after a stable link, on a user action (remote_conn_kick), and when the computer
// wakes or joins a network (remote_conn_look, remote_look.odin); other commands never cut it short. Lazy links (the app's per-host links, remote.odin) connect only while there
// is something to do: an attached session, queued work, or a hold (Settings › Hosts open), and
// drop the ssh REMOTE_IDLE_MS after the last of it.
//
// Waking (remote_wake.odin): after the user wakes a host, its link is wanted and tries every
// REMOTE_WAKE_RETRY_MS for REMOTE_WAKE_WINDOW_MS, whatever failed before.
//
// Idle cost per host: one blocked thread; while connected, one wakeup per 5 s ping, one ssh.

import "base:runtime"
import "core:c"
import "core:crypto/hash"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:thread"
import "core:time"
import rp "../rproto"

REMOTE_PING_MS :: 5000
REMOTE_DEAD_MS :: 12000
REMOTE_PENDING_MAX :: 8 << 20
REMOTE_BACKOFF_BASE_MS :: 2000
REMOTE_BACKOFF_CAP_MS :: 300_000
REMOTE_BACKOFF_CHAT_CAP_MS :: 60_000 // while a chat waits for the host
REMOTE_STABLE_MS :: 30_000 // a link up at least this long resets the back-off when it drops
REMOTE_PROBE_MS :: 6000    // a live link has this long to answer after the computer woke
REMOTE_IDLE_MS :: 60_000   // lazy links: drop the ssh this long after the last thing to do

Remote_Host_State :: enum u8 {
	Offline,
	Connecting,
	Online,
	Reconnecting,
	Idle, // lazy link with nothing to do: not connected, no ssh
}

Remote_Cmd_Kind :: enum u8 {
	Spawn,
	Attach,
	Resize,
	Kill,
	List,
	Stop,
	Repo_Find, // sid = origin key (remote_fg.odin)
	Stats,     // Settings › Hosts facts (remote_stats.odin)
	Sync_Auth, // pre-encoded Sync_Auth frame (remote_auth.odin)
	Folders,   // sid = the folder to list, "" = the repositories (remote_folders.odin)
}

Remote_Cmd :: struct {
	kind:   Remote_Cmd_Kind,
	sid:    string, // heap, owned by the command until the thread takes it
	mux_fd: posix.FD,
	cols:   u16,
	rows:   u16,
	frame:  []u8, // Spawn: pre-encoded frame (heap)
	chat:   bool, // Attach: a chat turn (remote_chat.odin): endings are reported, never written into the stream
}

Remote_Sess :: struct {
	sid:          string,
	mux_fd:       posix.FD,
	seq:          u64, // next output byte expected (everything before it is in `pending` or delivered)
	pending:      rp.Queue,
	cols, rows:   u16,
	attached:     bool,
	exited:       bool,
	close_after:  bool, // shut the app end once pending is flushed
	reattach_at:  time.Tick,
	chat:         bool,
}

Remote_Listed :: struct {
	sid, agent, title, cwd, origin: string,
	alive:                          bool,
	code:                           i32,
}

Remote_Conn :: struct {
	name:        string, // ssh target (alias from ~/.ssh/config or a Tailscale name)
	state:       Remote_Host_State,
	mu:          sync.Mutex,
	cmds:        [dynamic]Remote_Cmd,
	err:         string, // under mu
	listed:      [dynamic]Remote_Listed, // under mu
	list_gen:    int,
	wake_r:      posix.FD,
	wake_w:      posix.FD,
	th:          ^thread.Thread,
	stop:        bool,
	host_os:     string,
	host_arch:   string,
	host_home:   string, // under mu
	// Thread-only below.
	sess:        [dynamic]^Remote_Sess,
	kills:       [dynamic]string,
	spawns:      [dynamic][]u8,
	ssh_pid:     posix.pid_t,
	ssh_err_fd:  posix.FD,
	link:        posix.FD,
	out:         [dynamic]u8,
	out_head:    int,
	inq:         rp.Queue,
	last_rx:     time.Tick,
	next_ping:   time.Tick,
	ever_online: bool,
	fails:       int,
	fatal:       bool,
	// Test / instrumentation counters (thread writes, tests read after joins / waits).
	stat_connects:   int,
	stat_uploads:    int,
	stat_auth_syncs: int,
	// remote_auth.odin: last synced credential hash per provider on the current link (under mu)
	auth_synced: [Agent_Provider]bool,
	auth_sha:    [Agent_Provider][32]u8,
	// remote_fg.odin: foreground programs and clone lookups (fgs / repos under mu; reqs thread-only)
	fgs:       [dynamic]Remote_Fg,
	repos:     [dynamic]Remote_Repo,
	repo_reqs: [dynamic]string,
	repo_sent: [dynamic]string,
	folders:   Remote_Folders, // remote_folders.odin
	// remote_chat.odin: how chat sessions ended (under mu)
	exits:     [dynamic]Remote_Exit,
	// remote_stats.odin: host facts (under mu), last frame time (atomic), helper minor
	stats:      Remote_Stats,
	last_seen:  i64,
	host_minor: u16,
	stats_sent: time.Tick,
	// Connection policy (remote_conn_policy below).
	lazy:       bool,      // set before the thread starts: connect only while wanted
	hold_until: i64,       // atomic, tick ns: wanted until then (Settings › Hosts open, a host just added)
	kick:       bool,      // atomic: a user action; retry now and forget the back-off
	next_try:   time.Tick, // thread: no connect attempt before this
	ping_out:   time.Tick, // thread: when the unanswered ping went out ({} = none)
	stat_idle_drops: int,  // tests: links dropped for having nothing to do
	// The computer woke, or joined a network (remote_look.odin)
	look:        bool,      // atomic: check a live link now, retry a waiting one now
	probe_at:    time.Tick, // thread: when a live link was last given time to answer ({} = it has)
	probe_nonce: u64,       // thread: the ping that asked
	cut:         bool,      // thread: this attempt was given up for a look
	cut_before:  bool,      // thread: so was the one before it; this one runs its course
	// Waking the host (remote_wake.odin)
	wake_until:  i64,         // atomic, tick ns: being woken until then (0 = not)
	wake_missed: bool,        // atomic: the last wake ran out without the host answering
	look_again:  bool,        // atomic: the next Stats_Req asks for a new look at the host's agents (remote_install.odin)
	wake_target: Wake_Target, // under mu
	wake_sent:   time.Tick,   // under mu: when the packet last went out
	stat_wake_sends: int,     // tests
	// A Windows host (remote_win_host.odin), thread-only
	win_exec:    string, // how the helper is started there ("" = not a Windows host, or not known yet)
	not_windows: bool,   // asked once, and it isn't one
}

// Overridable for tests (fake ssh, artifact dir). Empty = defaults.
Remote_Config :: struct {
	ssh_path:     string,
	artifact_dir: string,
	extra_env:    []string, // appended to ssh's environment (tests: fixture HOME for the fake ssh)
	ping_ms:      int,      // 0 = REMOTE_PING_MS
	dead_ms:      int,      // 0 = REMOTE_DEAD_MS
	backoff_base_ms: int,   // 0 = REMOTE_BACKOFF_BASE_MS
	backoff_cap_ms:  int,   // 0 = REMOTE_BACKOFF_CAP_MS
	stable_ms:       int,   // 0 = REMOTE_STABLE_MS
	idle_ms:         int,   // 0 = REMOTE_IDLE_MS
	probe_ms:        int,   // 0 = REMOTE_PROBE_MS
	offline_s:       int,   // 0 = REMOTE_CHAT_OFFLINE_S
	wake_window_ms:  int,   // 0 = REMOTE_WAKE_WINDOW_MS
	wake_retry_ms:   int,   // 0 = REMOTE_WAKE_RETRY_MS
	wake_resend_ms:  int,   // 0 = REMOTE_WAKE_RESEND_MS
	wake_no_broadcast: bool, // tests: nothing reaches the local network
}
g_remote_cfg: Remote_Config

remote_set_state :: proc(cn: ^Remote_Conn, s: Remote_Host_State) {
	if sync.atomic_load(&cn.state) == s do return
	sync.atomic_store(&cn.state, s)
	remote_request_render()
}

remote_conn_state :: proc(cn: ^Remote_Conn) -> Remote_Host_State {
	return sync.atomic_load(&cn.state)
}

// A Windows host, as far as its helper has said. Where this is false for a host not reached yet, what
// needs a shell there fails on its own.
remote_conn_is_windows :: proc(cn: ^Remote_Conn) -> bool {
	if cn == nil do return false
	sync.mutex_lock(&cn.mu)
	defer sync.mutex_unlock(&cn.mu)
	return cn.host_os == "windows"
}

remote_set_err :: proc(cn: ^Remote_Conn, msg: string) {
	sync.mutex_lock(&cn.mu)
	delete(cn.err)
	cn.err = strings.clone(msg)
	sync.mutex_unlock(&cn.mu)
}

// Copy of the last connection error (temp allocator).
remote_conn_err :: proc(cn: ^Remote_Conn) -> string {
	sync.mutex_lock(&cn.mu)
	defer sync.mutex_unlock(&cn.mu)
	return strings.clone(cn.err, context.temp_allocator)
}

remote_conn_wake :: proc(cn: ^Remote_Conn) {
	b: u8 = 1
	posix.write(cn.wake_w, &b, 1)
}

remote_conn_push :: proc(cn: ^Remote_Conn, cmd: Remote_Cmd) {
	sync.mutex_lock(&cn.mu)
	append(&cn.cmds, cmd)
	sync.mutex_unlock(&cn.mu)
	remote_conn_wake(cn)
}

remote_conn_start :: proc(name: string, lazy := false) -> ^Remote_Conn {
	cn := new(Remote_Conn)
	cn.name = strings.clone(name)
	cn.lazy = lazy
	cn.link = -1
	cn.ssh_err_fd = -1
	p: [2]posix.FD
	if posix.pipe(&p) != .OK do return nil
	remote_fd_flags(p[0], true)
	remote_fd_flags(p[1], true)
	cn.wake_r, cn.wake_w = p[0], p[1]
	cn.state = lazy ? .Idle : .Connecting
	cn.th = thread.create_and_start_with_poly_data(cn, remote_conn_thread)
	return cn
}

// Stops the thread and kills ssh (holders on the host keep running).
remote_conn_stop :: proc(cn: ^Remote_Conn) {
	if cn == nil do return
	sync.atomic_store(&cn.stop, true)
	remote_conn_wake(cn)
	if cn.th != nil {
		thread.join(cn.th)
		thread.destroy(cn.th)
	}
	posix.close(cn.wake_r)
	posix.close(cn.wake_w)
	for c in cn.cmds {
		delete(c.sid)
		if c.kind == .Sync_Auth do mem.zero_slice(c.frame)
		delete(c.frame)
	}
	delete(cn.cmds)
	for l in cn.listed do remote_listed_free(l)
	delete(cn.listed)
	delete(cn.stats.h.agents)
	for e in cn.exits {delete(e.sid); delete(e.msg)}
	delete(cn.exits)
	delete(cn.err)
	delete(cn.name)
	delete(cn.host_os)
	delete(cn.host_arch)
	delete(cn.host_home)
	delete(cn.wake_target.addr)
	delete(cn.win_exec)
	free(cn)
}

remote_listed_free :: proc(l: Remote_Listed) {
	delete(l.sid)
	delete(l.agent)
	delete(l.title)
	delete(l.cwd)
	delete(l.origin)
}

remote_fd_flags :: proc(fd: posix.FD, nonblock: bool) {
	posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	if nonblock {
		fl := posix.fcntl(fd, .GETFL)
		posix.fcntl(fd, .SETFL, fl | posix.O_NONBLOCK)
	}
}

// ── Process spawning (posix_spawn; closes every fd the child was not given) ──

foreign import remote_libc { SYSTEM_LIB }

@(default_calling_convention = "c")
foreign remote_libc {
	posix_spawn_file_actions_init :: proc(fa: rawptr) -> c.int ---
	posix_spawn_file_actions_adddup2 :: proc(fa: rawptr, fd, newfd: c.int) -> c.int ---
	posix_spawn_file_actions_destroy :: proc(fa: rawptr) -> c.int ---
	posix_spawnattr_init :: proc(attr: rawptr) -> c.int ---
	posix_spawnattr_setflags :: proc(attr: rawptr, flags: c.short) -> c.int ---
	posix_spawnattr_destroy :: proc(attr: rawptr) -> c.int ---
	@(link_name = "dpx_shutdown" when ODIN_OS == .Windows else "shutdown")
	shutdown :: proc(fd: c.int, how: c.int) -> c.int ---
	@(link_name = "dpx_setsockopt_c" when ODIN_OS == .Windows else "setsockopt")
	setsockopt :: proc(fd: c.int, level, name: c.int, val: rawptr, len: u32) -> c.int ---
}

when ODIN_OS == .Darwin {
	REMOTE_SPAWN_FLAGS :: c.short(0x0400 | 0x4000) // POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
} else {
	REMOTE_SPAWN_FLAGS :: c.short(0x80) // POSIX_SPAWN_SETSID (glibc/musl)
}

// Spawns argv with stdin+stdout on one end of a socketpair (returned) and stderr on a pipe.
remote_spawn_proc :: proc(argv: []string) -> (pid: posix.pid_t, io_fd: posix.FD, err_fd: posix.FD, ok: bool) {
	sv: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &sv) != .OK do return
	ep: [2]posix.FD
	if posix.pipe(&ep) != .OK {
		posix.close(sv[0]); posix.close(sv[1])
		return
	}
	fa: [256]u8 // opaque posix_spawn_file_actions_t (8 bytes on Darwin, 80 on glibc/musl)
	at: [512]u8 // opaque posix_spawnattr_t
	posix_spawn_file_actions_init(&fa)
	posix_spawn_file_actions_adddup2(&fa, c.int(sv[1]), 0)
	posix_spawn_file_actions_adddup2(&fa, c.int(sv[1]), 1)
	posix_spawn_file_actions_adddup2(&fa, c.int(ep[1]), 2)
	posix_spawnattr_init(&at)
	posix_spawnattr_setflags(&at, REMOTE_SPAWN_FLAGS)
	cargv := make([]cstring, len(argv) + 1, context.temp_allocator)
	for a, i in argv do cargv[i] = strings.clone_to_cstring(a, context.temp_allocator)
	envp: [^]cstring
	if len(g_remote_cfg.extra_env) == 0 {
		envp = posix.process_environ()
	} else {
		envs, _ := os.environ(context.temp_allocator)
		prefixes := make([]string, len(g_remote_cfg.extra_env), context.temp_allocator)
		for x, i in g_remote_cfg.extra_env {
			if eq := strings.index_byte(x, '='); eq > 0 do prefixes[i] = x[:eq + 1]
		}
		cenv := make([dynamic]cstring, 0, len(envs) + len(g_remote_cfg.extra_env) + 1, context.temp_allocator)
		for e in envs {
			skip := false
			for p in prefixes {
				if len(p) > 0 && strings.has_prefix(e, p) {
					skip = true
					break
				}
			}
			if !skip do append(&cenv, strings.clone_to_cstring(e, context.temp_allocator))
		}
		for x in g_remote_cfg.extra_env do append(&cenv, strings.clone_to_cstring(x, context.temp_allocator))
		append(&cenv, nil)
		envp = raw_data(cenv)
	}
	r := posix.posix_spawn(&pid, cargv[0], &fa, &at, raw_data(cargv), envp)
	posix_spawn_file_actions_destroy(&fa)
	posix_spawnattr_destroy(&at)
	posix.close(sv[1])
	posix.close(ep[1])
	if r != .NONE {
		posix.close(sv[0]); posix.close(ep[0])
		return 0, -1, -1, false
	}
	remote_fd_flags(sv[0], true)
	remote_fd_flags(ep[0], true)
	return pid, sv[0], ep[0], true
}

remote_ssh_argv :: proc(target, script: string) -> []string {
	ssh := len(g_remote_cfg.ssh_path) > 0 ? g_remote_cfg.ssh_path : SSH_BIN
	out := make([]string, 13, context.temp_allocator)
	out[0] = ssh
	out[1] = "-T"
	out[2] = "-o"; out[3] = "BatchMode=yes"
	out[4] = "-o"; out[5] = "ConnectTimeout=10"
	out[6] = "-o"; out[7] = "ServerAliveInterval=15"
	out[8] = "-o"; out[9] = "ServerAliveCountMax=2"
	out[10] = "--"
	out[11] = target
	out[12] = script
	return out
}

// ssh targets come from ~/.ssh/config, Tailscale or the user: never an option or a shell word.
remote_valid_target :: proc(t: string) -> bool {
	if len(t) == 0 || len(t) > 128 || t[0] == '-' do return false
	for ch in transmute([]u8)t {
		ok := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') ||
			ch == '.' || ch == '-' || ch == '_' || ch == '@' || ch == ':'
		if !ok do return false
	}
	return true
}

// ── Artifacts (build/host/manifest.tsv, written by host/build.sh) ───────────

Remote_Artifact :: struct {
	platform: string, // "linux-amd64"
	build:    string,
	sha:      string,
	path:     string,
}

remote_artifact_dir :: proc() -> string {
	if len(g_remote_cfg.artifact_dir) > 0 do return g_remote_cfg.artifact_dir
	buf: [1024]u8
	n := diri_exe_path(raw_data(buf[:]), i32(len(buf)))
	if n <= 0 do return ""
	exe := string(buf[:n])
	dir := exe[:max(0, strings.last_index_byte(exe, '/'))]
	for cand in ([]string{"/host", "/../Resources/host"}) {
		p := strings.concatenate({dir, cand}, context.temp_allocator)
		if os.exists(strings.concatenate({p, "/manifest.tsv"}, context.temp_allocator)) do return p
	}
	return ""
}

remote_load_artifacts :: proc(allocator := context.temp_allocator) -> []Remote_Artifact {
	dir := remote_artifact_dir()
	if len(dir) == 0 do return nil
	data, err := os.read_entire_file_from_path(strings.concatenate({dir, "/manifest.tsv"}, context.temp_allocator), context.temp_allocator)
	if err != nil do return nil
	out := make([dynamic]Remote_Artifact, allocator)
	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) != 4 || !rp.valid_build(f[1]) || !rp.valid_build(f[2]) || strings.index_any(f[3], "/\\") >= 0 || f[3] == ".." do continue
		append(&out, Remote_Artifact{
			platform = strings.clone(f[0], allocator), build = strings.clone(f[1], allocator), sha = strings.clone(f[2], allocator),
			path = strings.concatenate({dir, "/", f[3]}, allocator),
		})
	}
	return out[:]
}

// `uname -s` / `uname -m` -> manifest platform; "" = unsupported.
remote_platform_key :: proc(sysname, machine: string) -> string {
	os_k := ""
	switch strings.to_lower(strings.trim_space(sysname), context.temp_allocator) {
	case "linux": os_k = "linux"
	case "darwin": os_k = "darwin"
	case:
		// Git for Windows, MSYS2 and Cygwin: "MINGW64_NT-10.0-26100"
		for k in ([]string{"mingw", "msys", "cygwin"}) do if strings.has_prefix(strings.to_lower(strings.trim_space(sysname), context.temp_allocator), k) do return "windows-amd64"
	}
	arch := ""
	switch strings.trim_space(machine) {
	case "x86_64", "amd64": arch = "amd64"
	case "aarch64", "arm64": arch = "arm64"
	}
	if len(os_k) == 0 || len(arch) == 0 do return ""
	if os_k == "darwin" && arch != "arm64" do return "" // macOS x86_64 / Rosetta not supported
	return strings.concatenate({os_k, "-", arch}, context.temp_allocator)
}

remote_sha256_file :: proc(path: string) -> string {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return ""
	return remote_sha256_hex(data)
}

// The fixed exec script: no user input is interpolated (build ids and shas are validated hex).
remote_exec_script :: proc(arts: []Remote_Artifact) -> string {
	sb := strings.builder_make(context.temp_allocator)
	build := len(arts) > 0 ? arts[0].build : "0000000000000000"
	fmt.sbprintf(&sb, `sh -c 'd="$HOME/.diri-odin-host/bin"; f="$d/diri-odin-host-%s"; if [ -x "$f" ]; then s=$( (sha256sum "$f" || shasum -a 256 "$f") 2>/dev/null | cut -c1-64); case "$s" in `, build)
	n := 0
	for a in arts {
		if strings.has_prefix(a.platform, "windows-") do continue // never started by this script
		if n > 0 do strings.write_byte(&sb, '|')
		strings.write_string(&sb, a.sha)
		n += 1
	}
	if n == 0 do strings.write_string(&sb, "none")
	strings.write_string(&sb, `) echo DIRI-READY; exec "$f" serve;; esac; fi; echo "DIRI-NEED $(uname -s) $(uname -m)"'`)
	return strings.to_string(sb)
}

remote_install_script :: proc(a: Remote_Artifact, nonce: string) -> string {
	return fmt.tprintf(`sh -c 'umask 077; d="$HOME/.diri-odin-host/bin"; mkdir -p "$d" && t="$d/.tmp-%s" && cat > "$t" && s=$( (sha256sum "$t" || shasum -a 256 "$t") 2>/dev/null | cut -c1-64) && if [ "$s" = "%s" ]; then chmod 700 "$t" && mv -f "$t" "$d/diri-odin-host-%s" && echo DIRI-INSTALLED; else rm -f "$t"; echo DIRI-BADSUM; fi'`, nonce, a.sha, a.build)
}

remote_nonce :: proc() -> string {
	b: [8]u8
	for i in 0 ..< len(b) do b[i] = u8(remote_rand_u64() >> 3)
	return remote_hex(b[:], context.temp_allocator)
}

// ── Link lifecycle (thread) ──────────────────────────────────────────────────

// What ssh had to say, without the notices it also prints on connections that work: the first line
// left is the reason a failed one failed. "" = only notices.
remote_ssh_words :: proc(text: string) -> string {
	NOTICES := [?]string{
		"** ", // a server without post-quantum key exchange (OpenSSH 10.1 and later)
		"Warning: Permanently added ",
		"#< CLIXML", "<Objs ", // PowerShell's own progress records
	}
	sb := strings.builder_make(context.temp_allocator)
	rest := text
	next: for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if len(line) == 0 do continue
		for n in NOTICES do if strings.has_prefix(line, n) do continue next
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, line)
	}
	return strings.to_string(sb)
}

// `words`: the connection failed, so ssh gets a moment to finish saying why (a notice may be all
// that has arrived). A master connection it left running can hold the pipe open: never wait for its end alone.
@(private = "file")
reap_ssh :: proc(cn: ^Remote_Conn, words := false) -> string {
	msg := ""
	if cn.ssh_err_fd >= 0 {
		if words {
			buf: [8192]u8
			n := 0
			deadline := time.tick_add(time.tick_now(), 500 * time.Millisecond)
			for n < len(buf) {
				got := posix.read(cn.ssh_err_fd, &buf[n], c.size_t(len(buf) - n))
				if got > 0 {
					n += int(got)
					continue
				}
				if got == 0 || (posix.errno() != .EAGAIN && posix.errno() != .EINTR) do break
				left := time.duration_milliseconds(time.tick_diff(time.tick_now(), deadline))
				if left <= 0 do break
				pfd := posix.pollfd{fd = cn.ssh_err_fd, events = {.IN}}
				_ = posix.poll(&pfd, 1, c.int(left) + 1)
			}
			msg = remote_ssh_words(string(buf[:n]))
		}
		posix.close(cn.ssh_err_fd)
		cn.ssh_err_fd = -1
	}
	if cn.link >= 0 {
		posix.close(cn.link)
		cn.link = -1
	}
	if cn.ssh_pid > 0 {
		posix.kill(cn.ssh_pid, .SIGTERM)
		st: c.int
		deadline := time.tick_add(time.tick_now(), 1000 * time.Millisecond)
		nap := 250 * time.Microsecond
		reaped := false
		for {
			if posix.waitpid(cn.ssh_pid, &st, {.NOHANG}) != 0 {
				reaped = true
				break
			}
			if time.tick_diff(time.tick_now(), deadline) <= 0 do break
			time.sleep(nap)
			nap = min(nap * 2, 10 * time.Millisecond)
		}
		if !reaped {
			posix.kill(cn.ssh_pid, .SIGKILL)
			posix.waitpid(cn.ssh_pid, &st, {.NOHANG})
		}
		cn.ssh_pid = 0
	}
	return msg
}

// Reads one '\n' line from fd within `ms` (noise lines before DIRI-* markers are skipped by the caller).
// `cuts`: a look ends the wait (cn.cut). What it waits for was asked over the network as it was before.
@(private = "file")
read_line :: proc(fd: posix.FD, q: ^rp.Queue, ms: int, cuts: ^Remote_Conn = nil) -> (line: string, ok: bool) {
	deadline := time.tick_add(time.tick_now(), time.Duration(ms) * time.Millisecond)
	buf: [4096]u8
	for {
		b := rp.queue_bytes(q)
		if i := strings.index_byte(string(b), '\n'); i >= 0 {
			line = strings.clone(string(b[:i]), context.temp_allocator)
			rp.queue_consume(q, i + 1)
			return line, true
		}
		left := time.tick_diff(time.tick_now(), deadline)
		if left <= 0 do return "", false
		if cuts != nil && sync.atomic_load(&cuts.look) {
			cuts.cut = true
			return "", false
		}
		pfds := [2]posix.pollfd{{fd = fd, events = {.IN}}, {fd = cuts != nil ? cuts.wake_r : -1, events = {.IN}}}
		if posix.poll(&pfds[0], cuts != nil ? 2 : 1, c.int(time.duration_milliseconds(left)) + 1) <= 0 do continue
		if pfds[1].revents != {} do for posix.read(cuts.wake_r, &buf[0], 256) > 0 {} // commands wait for the link anyway
		if pfds[0].revents == {} do continue
		n := posix.read(fd, &buf[0], len(buf))
		if n <= 0 {
			if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) do continue
			return "", false
		}
		append(&q.buf, ..buf[:n])
	}
}

@(private = "file")
write_all_fd :: proc(fd: posix.FD, data: []u8) -> bool {
	off := 0
	for off < len(data) {
		n := posix.write(fd, raw_data(data[off:]), c.size_t(len(data)) - c.size_t(off))
		if n > 0 {
			off += int(n)
			continue
		}
		e := posix.errno()
		if n < 0 && e == .EINTR do continue
		if n < 0 && (e == .EAGAIN || e == .EWOULDBLOCK) {
			pfd := posix.pollfd{fd = fd, events = {.OUT}}
			if posix.poll(&pfd, 1, 10000) <= 0 do return false
			continue
		}
		return false
	}
	return true
}

// Upload one artifact through a second ssh; true when the host verified and installed it.
@(private = "file")
upload :: proc(cn: ^Remote_Conn, a: Remote_Artifact, windows := false) -> (ok: bool, err: string) {
	data, rerr := os.read_entire_file_from_path(a.path, context.temp_allocator)
	if rerr != nil do return false, "helper artifact missing"
	if remote_sha256_hex(data) != a.sha do return false, "local helper artifact is corrupt (sha256 mismatch); rebuild it"
	script := windows ? remote_windows_command(remote_windows_install_script(a, len(data), remote_nonce())) : remote_install_script(a, remote_nonce())
	pid, fd, efd, sok := remote_spawn_proc(remote_ssh_argv(cn.name, script))
	if !sok do return false, "could not start ssh"
	cn.ssh_pid, cn.link, cn.ssh_err_fd = pid, fd, efd
	cn.stat_uploads += 1
	wrote := write_all_fd(fd, data)
	shutdown(c.int(fd), 1) // SHUT_WR: `cat` sees EOF
	q: rp.Queue
	defer rp.queue_destroy(&q)
	result := ""
	for wrote {
		line, lok := read_line(fd, &q, 120_000)
		if !lok do break
		if strings.has_prefix(line, "DIRI-") {
			result = line
			break
		}
	}
	msg := reap_ssh(cn, words = true)
	switch result {
	case "DIRI-INSTALLED":
		return true, ""
	case "DIRI-BADSUM":
		return false, "upload corrupted in transit (sha256 mismatch on the host)"
	}
	return false, len(msg) > 0 ? msg : "upload failed"
}

// Whether an ssh that failed with `code` had got as far as running the command. 255 is ssh's own code
// for not getting there, but cmd.exe gives it too, for a script it can't read: then ssh itself has
// said nothing about the way there. `words`: remote_ssh_words.
remote_ssh_let_in :: proc(code: int, words: string) -> bool {
	if code != 255 do return code > 0
	if len(words) == 0 do return false
	at, _ := remote_setup_step(false, {}, words) // remote_setup.odin
	return at == .Ready
}

// The exit code of an ssh whose output has ended; -1 = it hasn't ended. Call before reap_ssh.
@(private = "file")
ssh_exit_code :: proc(cn: ^Remote_Conn) -> int {
	st: c.int
	deadline := time.tick_add(time.tick_now(), 2000 * time.Millisecond)
	nap := 250 * time.Microsecond
	for {
		if posix.waitpid(cn.ssh_pid, &st, {.NOHANG}) == cn.ssh_pid {
			cn.ssh_pid = 0
			return int(posix.WEXITSTATUS(st))
		}
		if time.tick_diff(time.tick_now(), deadline) <= 0 do break
		time.sleep(nap)
		nap = min(nap * 2, 10 * time.Millisecond)
	}
	return -1
}

// Asks a host that didn't run the script whether it is a Windows one, and has the helper put there.
// With ok, cn.win_exec starts it. asked = false: no answer to go by; whatever was wrong before stands.
@(private = "file")
windows_prepare :: proc(cn: ^Remote_Conn, arts: []Remote_Artifact) -> (ok: bool, asked: bool, err: string) {
	art := remote_windows_artifact(arts)
	if art == nil do return false, false, ""
	pid, fd, efd, sok := remote_spawn_proc(remote_ssh_argv(cn.name, remote_windows_command(remote_windows_probe_script(art.build, art.sha))))
	if !sok do return false, false, ""
	cn.ssh_pid, cn.link, cn.ssh_err_fd = pid, fd, efd
	shutdown(c.int(fd), 1)
	q: rp.Queue
	defer rp.queue_destroy(&q)
	p: Remote_Win_Probe
	said, ended := false, false
	for !said {
		line, lok := read_line(fd, &q, 60_000) // a PC that has just started takes its time over PowerShell
		if !lok {
			ended = true
			break
		}
		if strings.has_prefix(line, "DIRI-WIN ") {
			said = true
			p, ok = remote_windows_parse_probe(line)
		}
	}
	code := ended ? ssh_exit_code(cn) : -1
	msg := reap_ssh(cn, words = ended)
	if ended do cn.not_windows = remote_ssh_let_in(code, msg)
	if !said do return false, false, ""
	if !ok do return false, true, "The user folder on this PC has a name Diri can't use"
	if p.arch != "AMD64" && p.arch != "ARM64" {
		cn.fatal = true
		return false, true, "32-bit Windows is not supported"
	}
	serve := remote_windows_serve_command(p)
	if len(serve) == 0 {
		cn.fatal = true
		return false, true, REMOTE_WIN_SHELL_MSG
	}
	if !p.ready {
		uok, uerr := upload(cn, art^, windows = true)
		if !uok {
			if strings.has_prefix(uerr, "local helper") do cn.fatal = true
			return false, true, uerr
		}
	}
	delete(cn.win_exec)
	cn.win_exec = strings.clone(serve)
	return true, true, ""
}

// Bootstrap + handshake. On success cn.link carries frames and Hello_Ok was received.
remote_link_open :: proc(cn: ^Remote_Conn) -> (ok: bool, err: string) {
	if !remote_valid_target(cn.name) {
		cn.fatal = true
		return false, "invalid host name"
	}
	arts := remote_load_artifacts()
	if len(arts) == 0 {
		cn.fatal = true
		return false, "the remote helper is not built (run diri-odin/host/build.sh)"
	}
	for attempt in 0 ..< 3 {
		pid, fd, efd, sok := remote_spawn_proc(remote_ssh_argv(cn.name, len(cn.win_exec) > 0 ? cn.win_exec : remote_exec_script(arts)))
		if !sok do return false, "could not start ssh"
		cn.ssh_pid, cn.link, cn.ssh_err_fd = pid, fd, efd
		cn.stat_connects += 1
		out_reset(cn)
		rp.write_hello(&cn.out, arts[0].build)
		write_all_fd(fd, cn.out[:])
		out_reset(cn)
		rp.queue_destroy(&cn.inq)
		marker := ""
		asked_at := time.tick_now()
		for {
			line, lok := read_line(fd, &cn.inq, 30_000, cn.cut_before ? nil : cn)
			if !lok do break
			if strings.has_prefix(line, "DIRI-READY") || strings.has_prefix(line, "DIRI-NEED") {
				marker = line
				break
			}
			// Anything else is login-shell noise: skipped.
		}
		if cn.cut {
			_ = reap_ssh(cn)
			return false, ""
		}
		if strings.has_prefix(marker, "DIRI-READY") {
			deadline := time.tick_add(time.tick_now(), 15 * time.Second)
			buf: [8192]u8
			for time.tick_diff(time.tick_now(), deadline) > 0 {
				t, payload, used, st := rp.next_frame(rp.queue_bytes(&cn.inq))
				if st == .Too_Big do break
				if st == .Ok {
					defer rp.queue_consume(&cn.inq, used)
					if t == .Hello_Ok {
						r := rp.reader(payload)
						major := rp.get_u16(&r)
						cn.host_minor = rp.get_u16(&r)
						_ = rp.get_str(&r)
						hos := rp.get_str(&r)
						harch := rp.get_str(&r)
						hhome := rp.get_str(&r)
						if major != rp.MAJOR {
							cn.fatal = true
							_ = reap_ssh(cn)
							return false, "host helper speaks an incompatible protocol"
						}
						sync.mutex_lock(&cn.mu)
						delete(cn.host_os); delete(cn.host_arch); delete(cn.host_home)
						cn.host_os = strings.clone(hos)
						cn.host_arch = strings.clone(harch)
						cn.host_home = strings.clone(hhome)
						sync.mutex_unlock(&cn.mu)
						return true, ""
					}
					if t == .Error {
						r := rp.reader(payload)
						code := rp.Err(rp.get_u16(&r))
						msg := strings.clone(rp.get_str(&r), context.temp_allocator)
						if code == .Version || code == .Magic do cn.fatal = true
						_ = reap_ssh(cn)
						return false, msg
					}
					continue
				}
				pfd := posix.pollfd{fd = fd, events = {.IN}}
				if posix.poll(&pfd, 1, 500) <= 0 do continue
				n := posix.read(fd, &buf[0], len(buf))
				if n <= 0 {
					if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) do continue
					break
				}
				append(&cn.inq.buf, ..buf[:n])
			}
			msg := reap_ssh(cn, words = true)
			return false, len(msg) > 0 ? msg : "host helper did not answer"
		}
		// No answer to the script from a host that is there: cmd or PowerShell got it. (A helper that
		// Windows no longer starts, removed or of an older build, ends up here too.)
		silent := len(marker) == 0 && !cn.not_windows && time.duration_seconds(time.tick_since(asked_at)) < 29
		code := silent ? ssh_exit_code(cn) : -1
		msg := reap_ssh(cn, words = true)
		silent = silent && remote_ssh_let_in(code, msg)
		f := strings.fields(marker, context.temp_allocator)
		plat := len(f) >= 3 ? remote_platform_key(f[1], f[2]) : ""
		if silent || strings.has_prefix(plat, "windows-") {
			if attempt == 2 do break
			delete(cn.win_exec)
			cn.win_exec = ""
			wok, asked, werr := windows_prepare(cn, arts)
			if wok do continue
			if asked do return false, werr
		}
		if !strings.has_prefix(marker, "DIRI-NEED") {
			return false, len(msg) > 0 ? remote_first_line(msg) : "ssh connection failed"
		}
		art: ^Remote_Artifact
		for &a in arts do if a.platform == plat do art = &a
		if len(plat) == 0 || art == nil {
			cn.fatal = true
			return false, len(f) >= 3 ? fmt.tprintf("%s %s is not supported", f[1], f[2]) : "This system is not supported"
		}
		if attempt == 2 do break
		uok, uerr := upload(cn, art^)
		if !uok {
			if strings.has_prefix(uerr, "local helper") do cn.fatal = true
			return false, uerr
		}
	}
	return false, "helper install did not take effect"
}

remote_first_line :: proc(s: string) -> string {
	i := strings.index_byte(s, '\n')
	return i >= 0 ? s[:i] : s
}

remote_find_sess :: proc(cn: ^Remote_Conn, sid: string) -> ^Remote_Sess {
	for s in cn.sess do if s.sid == sid do return s
	return nil
}

@(private = "file")
drop_sess :: proc(cn: ^Remote_Conn, i: int) {
	s := cn.sess[i]
	if s.mux_fd >= 0 do posix.close(s.mux_fd)
	rp.queue_destroy(&s.pending)
	delete(s.sid)
	free(s)
	ordered_remove(&cn.sess, i)
}

@(private = "file")
send_attach :: proc(cn: ^Remote_Conn, s: ^Remote_Sess) {
	rp.write_attach(&cn.out, s.sid, s.seq, s.cols, s.rows)
	s.attached = true
}

@(private = "file")
sess_note :: proc(s: ^Remote_Sess, msg: string) {
	append(&s.pending.buf, ..transmute([]u8)msg)
}

// A session is over. The ending is reported beside the stream, never written into it: a chat
// turn's stream is the agent's JSON (remote_conn_take_exit), and a terminal pane shows a quiet
// ended state (term_end.odin, remote_end_drain). Closes after the flush.
@(private = "file")
sess_end :: proc(cn: ^Remote_Conn, s: ^Remote_Sess, code: i32, msg: string, cause := Remote_End_Cause.Exited) {
	if s.close_after do return // ended already; the first reason stands
	s.close_after = true
	sync.mutex_lock(&cn.mu)
	append(&cn.exits, Remote_Exit{sid = strings.clone(s.sid), code = code, msg = strings.clone(msg), cause = cause})
	sync.mutex_unlock(&cn.mu)
	remote_request_render()
}

// Commands from the main thread. Bookkeeping happens even while disconnected; wire frames only
// when `online`.
@(private = "file")
take_cmds :: proc(cn: ^Remote_Conn, online: bool) {
	sync.mutex_lock(&cn.mu)
	cmds := cn.cmds
	cn.cmds = {}
	sync.mutex_unlock(&cn.mu)
	defer delete(cmds)
	for cmd in cmds {
		switch cmd.kind {
		case .Stop:
		case .Spawn:
			if online {
				append(&cn.out, ..cmd.frame)
				delete(cmd.frame)
			} else {
				append(&cn.spawns, cmd.frame)
			}
			delete(cmd.sid)
		case .Sync_Auth:
			if online {
				if cn.host_minor >= 4 {
					append(&cn.out, ..cmd.frame)
					cn.stat_auth_syncs += 1
				}
				mem.zero_slice(cmd.frame)
				delete(cmd.frame)
			} else {
				append(&cn.spawns, cmd.frame)
			}
			delete(cmd.sid)
		case .Attach:
			if old := remote_find_sess(cn, cmd.sid); old != nil {
				for s, i in cn.sess do if s == old { drop_sess(cn, i); break }
			}
			s := new(Remote_Sess)
			s.sid = cmd.sid
			s.mux_fd = cmd.mux_fd
			s.cols, s.rows = cmd.cols, cmd.rows
			s.chat = cmd.chat
			append(&cn.sess, s)
			if online do send_attach(cn, s)
		case .Resize:
			if s := remote_find_sess(cn, cmd.sid); s != nil {
				s.cols, s.rows = cmd.cols, cmd.rows
				if online && s.attached do rp.write_resize(&cn.out, s.sid, s.cols, s.rows)
			}
			delete(cmd.sid)
		case .Kill:
			// What it said last may still be on its way to the reader: that one goes when it is read.
			for s, i in cn.sess do if s.sid == cmd.sid {
				if !(online && s.close_after && rp.queue_len(&s.pending) > 0) do drop_sess(cn, i)
				break
			}
			if online {
				rp.write_sid(&cn.out, .Kill, cmd.sid)
				delete(cmd.sid)
			} else {
				append(&cn.kills, cmd.sid)
			}
		case .List:
			if online do append(&cn.out, 1, 0, 0, 0, u8(rp.Msg.List))
			delete(cmd.sid)
		case .Stats:
			delete(cmd.sid)
			if online && cn.host_minor >= 2 {
				if sync.atomic_exchange(&cn.look_again, false) do append(&cn.out, 2, 0, 0, 0, u8(rp.Msg.Stats_Req), 1)
				else do append(&cn.out, 1, 0, 0, 0, u8(rp.Msg.Stats_Req))
				cn.stats_sent = time.tick_now()
			}
		case .Repo_Find:
			remote_repo_request(cn, cmd.sid)
			delete(cmd.sid)
			if online do remote_repo_flush(cn)
		case .Folders:
			remote_folders_request(cn, cmd.sid)
			delete(cmd.sid)
			if online do remote_folders_flush(cn)
		}
	}
}

@(private = "file")
on_frame :: proc(cn: ^Remote_Conn, t: rp.Msg, payload: []u8) {
	r := rp.reader(payload)
	#partial switch t {
	case .Data:
		sid := rp.get_str(&r)
		seq := rp.get_u64(&r)
		data := rp.get_bytes(&r)
		s := remote_find_sess(cn, sid)
		if !r.ok || s == nil do return
		end := seq + u64(len(data))
		if end <= s.seq do return // duplicate
		if seq > s.seq {
			// Should not happen on one link (holder sends in order); never show a silent gap.
			if !s.chat do sess_note(s, "\x1bc")
		} else {
			data = data[s.seq - seq:]
		}
		if !s.exited && rp.queue_len(&s.pending) == 0 && s.mux_fd >= 0 && len(data) > 0 {
			n := posix.write(s.mux_fd, raw_data(data), c.size_t(len(data)))
			if n > 0 do data = data[int(n):]
		}
		if len(data) > 0 do append(&s.pending.buf, ..data)
		s.seq = end
		if rp.queue_len(&s.pending) > REMOTE_PENDING_MAX {
			// The app stopped reading (App Nap): drop the backlog and reseed from the holder's ring.
			rp.queue_destroy(&s.pending)
			s.seq = 0
			rp.write_sid(&cn.out, .Detach, s.sid)
			send_attach(cn, s)
		}
	case .Attached:
		sid := rp.get_str(&r)
		ok := rp.get_u8(&r) != 0
		start := rp.get_u64(&r)
		msg := rp.get_str(&r)
		s := remote_find_sess(cn, sid)
		if s == nil do return
		if !ok {
			sess_end(cn, s, -1, fmt.tprintf("%s on %s", len(msg) > 0 ? msg : "Session unavailable", cn.name), .Gone)
			return
		}
		if start != s.seq {
			// Ring overflowed while away (or the app restarted): reset, replay what is kept, and
			// nudge the size so full-screen programs repaint.
			if s.chat {
				sess_note(s, "\n" + REMOTE_CHAT_GAP + "\n")
			} else {
				sess_note(s, "\x1bc")
			}
			s.seq = start
			if s.rows > 2 {
				rp.write_resize(&cn.out, s.sid, s.cols, s.rows - 1)
				rp.write_resize(&cn.out, s.sid, s.cols, s.rows)
			}
		}
	case .Exited:
		sid := rp.get_str(&r)
		code := rp.get_i32(&r)
		if s := remote_find_sess(cn, sid); s != nil {
			// `exited` follows once the last output is written, with the EOF every reader waits for: the
			// pane also hears of the end through `exits`, the phone and the daemon only through EOF.
			sess_end(cn, s, code, code != 0 ? fmt.tprintf("Exited with code %d", code) : "")
		}
	case .Detach:
		// The holder dropped this attach (another client took it, or the holder died). Ask the
		// host what is left; re-attach at most every 10 s so two clients never ping-pong.
		sid := rp.get_str(&r)
		if s := remote_find_sess(cn, sid); s != nil {
			s.attached = false
			s.reattach_at = time.tick_add(time.tick_now(), 10 * time.Second)
		}
		append(&cn.out, 1, 0, 0, 0, u8(rp.Msg.List))
	case .Spawned:
		_ = rp.get_u32(&r)
		sid := rp.get_str(&r)
		ok := rp.get_u8(&r) != 0
		msg := rp.get_str(&r)
		if !ok {
			if s := remote_find_sess(cn, sid); s != nil {
				sess_end(cn, s, -1, fmt.tprintf("Could not start on %s: %s", cn.name, msg), .Failed)
			}
		}
	case .Sessions:
		n := int(rp.get_u32(&r))
		fresh := make([dynamic]Remote_Listed, 0, n)
		for _ in 0 ..< n {
			si := rp.get_session(&r)
			if !r.ok do break
			append(&fresh, Remote_Listed{
				sid = strings.clone(si.sid), agent = strings.clone(si.agent), title = strings.clone(si.title),
				cwd = strings.clone(si.cwd), origin = strings.clone(si.origin), alive = si.alive, code = si.exit_code,
			})
		}
		// Sessions whose holder is gone end here; detached live ones re-attach.
		for s in cn.sess {
			found := false
			for l in fresh {
				if l.sid != s.sid do continue
				found = true
				if !l.alive && l.code == -1 && !s.close_after {
					sess_end(cn, s, -1, fmt.tprintf("Session ended on %s. The host may have restarted.", cn.name), .Gone)
				} else if l.alive && !s.attached && time.tick_diff(s.reattach_at, time.tick_now()) >= 0 {
					send_attach(cn, s)
				}
			}
			if !found && !s.close_after && s.attached == false {
				sess_end(cn, s, -1, fmt.tprintf("Session not found on %s", cn.name), .Gone)
			}
		}
		sync.mutex_lock(&cn.mu)
		for l in cn.listed do remote_listed_free(l)
		delete(cn.listed)
		cn.listed = fresh
		cn.list_gen += 1
		sync.mutex_unlock(&cn.mu)
		remote_request_render()
	case .Error:
		_ = rp.get_u16(&r)
		remote_set_err(cn, rp.get_str(&r))
	case .Fg:
		remote_on_fg(cn, payload)
	case .Repo_Found:
		remote_on_repo_found(cn, payload)
	case .Folder_Listed:
		remote_on_folder_listed(cn, payload)
	case .Repo_Listed:
		remote_on_repo_listed(cn, payload)
	case .Stats:
		remote_on_stats(cn, payload)
	case .Pong:
		if rp.get_u64(&r) >= cn.probe_nonce do cn.probe_at = {}
	case .Auth_Synced:
		// Intentionally quiet on success; never log credential details.
	}
}

Remote_Link_End :: enum u8 {
	Dropped, // the link died (or the host hung up)
	Idle,    // lazy link with nothing left to do: closed on purpose
	Stopped,
}

@(private = "file")
out_pending :: proc(cn: ^Remote_Conn) -> []u8 {
	return cn.out[cn.out_head:]
}

@(private = "file")
out_consume :: proc(cn: ^Remote_Conn, n: int) {
	cn.out_head += n
	if cn.out_head >= len(cn.out) {
		clear(&cn.out)
		cn.out_head = 0
	} else if cn.out_head > 64 * 1024 && cn.out_head * 2 > len(cn.out) {
		rest := len(cn.out) - cn.out_head
		copy(cn.out[:rest], cn.out[cn.out_head:])
		resize(&cn.out, rest)
		cn.out_head = 0
	}
}

@(private = "file")
out_reset :: proc(cn: ^Remote_Conn) {
	clear(&cn.out)
	cn.out_head = 0
}

// Moves bytes between the link and the sessions until the link dies, stop is requested, or (lazy
// links) there has been nothing to do for REMOTE_IDLE_MS.
remote_link_run :: proc(cn: ^Remote_Conn) -> Remote_Link_End {
	now := time.tick_now()
	cn.last_rx = now
	cn.ping_out = {}
	cn.probe_at = {}
	ping_ms := g_remote_cfg.ping_ms > 0 ? g_remote_cfg.ping_ms : REMOTE_PING_MS
	dead_ms := g_remote_cfg.dead_ms > 0 ? g_remote_cfg.dead_ms : REMOTE_DEAD_MS
	idle_ms := g_remote_cfg.idle_ms > 0 ? g_remote_cfg.idle_ms : REMOTE_IDLE_MS
	probe_ms := g_remote_cfg.probe_ms > 0 ? g_remote_cfg.probe_ms : REMOTE_PROBE_MS
	cn.next_ping = time.tick_add(now, time.Duration(ping_ms) * time.Millisecond)
	last_turn := now
	busy_at := now
	for k in cn.kills {
		rp.write_sid(&cn.out, .Kill, k) // before List, so a session closed offline is never re-listed
		delete(k)
	}
	clear(&cn.kills)
	append(&cn.out, 1, 0, 0, 0, u8(rp.Msg.List))
	for sp in cn.spawns {
		is_auth := len(sp) >= 5 && rp.Msg(sp[4]) == .Sync_Auth
		if !is_auth || cn.host_minor >= 4 {
			append(&cn.out, ..sp)
			if is_auth do cn.stat_auth_syncs += 1
		}
		if is_auth do mem.zero_slice(sp)
		delete(sp)
	}
	clear(&cn.spawns)
	// Lookups the previous link never answered go out again.
	for k in cn.repo_sent do append(&cn.repo_reqs, k)
	clear(&cn.repo_sent)
	remote_repo_flush(cn)
	remote_folders_relink(cn)
	for s in cn.sess do send_attach(cn, s)
	nonce: u64 = 0
	buf: [64 * 1024]u8
	pfds := make([dynamic]posix.pollfd, 0, max(8, 2 + len(cn.sess)))
	defer delete(pfds)
	for !sync.atomic_load(&cn.stop) {
		free_all(context.temp_allocator)
		take_cmds(cn, true)
		if cn.lazy {
			if remote_conn_wanted(cn) || len(out_pending(cn)) > 0 {
				busy_at = time.tick_now()
			} else if time.duration_milliseconds(time.tick_since(busy_at)) >= f64(idle_ms) {
				return .Idle
			}
		}
		clear(&pfds)
		ev: posix.Poll_Event = {.IN}
		if len(out_pending(cn)) > 0 do ev += {.OUT}
		append(&pfds, posix.pollfd{fd = cn.link, events = ev})
		append(&pfds, posix.pollfd{fd = cn.wake_r, events = {.IN}})
		for s in cn.sess {
			e: posix.Poll_Event = {}
			// Input waits in the socket until the host has the session attached: Data for a session
			// it is not attached to is dropped (a chat prompt written while the link was connecting).
			if !s.exited && s.attached do e += {.IN}
			if rp.queue_len(&s.pending) > 0 do e += {.OUT}
			append(&pfds, posix.pollfd{fd = s.mux_fd, events = e})
		}
		wait := time.tick_diff(now, cn.next_ping)
		ms := max(0, int(time.duration_milliseconds(wait))) + 1
		if cn.lazy do ms = min(ms, idle_ms + 1)
		if cn.probe_at != {} do ms = min(ms, max(0, int(time.duration_milliseconds(remote_probe_left(cn.probe_at, cn.ping_out, now, probe_ms)))) + 1)
		posix.poll(raw_data(pfds), posix.nfds_t(len(pfds)), c.int(ms))
		if pfds[1].revents != {} {
			for posix.read(cn.wake_r, &buf[0], 256) > 0 {}
		}
		if pfds[0].revents & {.IN, .HUP, .ERR} != {} {
			got_rx := false
			link_eof := false
			for _ in 0 ..< 8 {
				n := posix.read(cn.link, &buf[0], len(buf))
				if n > 0 {
					append(&cn.inq.buf, ..buf[:n])
					got_rx = true
					if int(n) < len(buf) do break
					continue
				}
				if n == 0 || (posix.errno() != .EAGAIN && posix.errno() != .EINTR) {
					link_eof = true
				}
				break
			}
			if got_rx {
				cn.last_rx = time.tick_now()
				cn.ping_out = {} // any frame proves the link is alive
				sync.atomic_store(&cn.last_seen, diri_now_unix())
				for {
					t, payload, used, st := rp.next_frame(rp.queue_bytes(&cn.inq))
					if st == .Too_Big do return .Dropped
					if st != .Ok do break
					on_frame(cn, t, payload)
					rp.queue_consume(&cn.inq, used)
				}
				// Still talking, or this was under way before the sleep: only the answer settles it.
				if cn.probe_at != {} do cn.probe_at = cn.last_rx
			}
			if link_eof do return .Dropped
		}
		// App -> host input, host -> app output.
		for i := len(cn.sess) - 1; i >= 0; i -= 1 {
			s := cn.sess[i]
			re := pfds[2 + i].revents if 2 + i < len(pfds) else {}
			if s.exited && re & {.HUP, .ERR, .NVAL} != {} { // over on both sides; left here, poll would spin on it
				drop_sess(cn, i)
				continue
			}
			if re & {.IN, .HUP, .ERR} != {} && !s.exited {
				mux_eof := false
				for _ in 0 ..< 4 {
					if len(out_pending(cn)) > 4 << 20 do break
					n := posix.read(s.mux_fd, &buf[0], len(buf))
					if n > 0 {
						rp.write_data(&cn.out, s.sid, 0, buf[:n])
						if int(n) < len(buf) do break
						continue
					}
					if n == 0 || (posix.errno() != .EAGAIN && posix.errno() != .EINTR) {
						mux_eof = true
					}
					break
				}
				if mux_eof {
					// The app closed the terminal (tab closed or app quitting): detach, keep running.
					if s.attached do rp.write_sid(&cn.out, .Detach, s.sid)
					drop_sess(cn, i)
					continue
				}
			}
			if rp.queue_len(&s.pending) > 0 {
				q := rp.queue_bytes(&s.pending)
				n := posix.write(s.mux_fd, raw_data(q), c.size_t(len(q)))
				if n > 0 {
					rp.queue_consume(&s.pending, int(n))
				} else if n < 0 && posix.errno() != .EAGAIN && posix.errno() != .EINTR {
					if s.attached do rp.write_sid(&cn.out, .Detach, s.sid)
					drop_sess(cn, i)
					continue
				}
			}
			if s.close_after && rp.queue_len(&s.pending) == 0 && !s.exited {
				s.exited = true
				shutdown(c.int(s.mux_fd), 1) // app end reads EOF: the pane shows the session ended
			}
		}
		now = time.tick_now()
		// The thread was suspended (Mac asleep, App Nap): that silence says nothing about the link.
		// Probe it again rather than calling it dead.
		if remote_link_was_suspended(last_turn, now, ping_ms) {
			cn.ping_out = {}
			cn.last_rx = now
			cn.next_ping = now
		}
		last_turn = now
		if sync.atomic_exchange(&cn.look, false) {
			cn.probe_at = now
			cn.probe_nonce = nonce + 1
			cn.next_ping = now
		} else if cn.probe_at != {} && remote_probe_left(cn.probe_at, cn.ping_out, now, probe_ms) <= 0 {
			if diri_net_route() != 0 {
				sync.atomic_store(&cn.look, true) // connects again without a back-off
				return .Dropped
			}
			cn.probe_at = {} // no network to answer over: the ordinary rule, or the next look, decides
		}
		if time.tick_diff(cn.next_ping, now) >= 0 {
			if remote_link_dead(cn.ping_out, cn.last_rx, now, ping_ms, dead_ms) do return .Dropped
			nonce += 1
			rp.write_u64_msg(&cn.out, .Ping, nonce)
			if cn.ping_out == {} do cn.ping_out = now
			cn.next_ping = time.tick_add(now, time.Duration(ping_ms) * time.Millisecond)
		}
		if rem := out_pending(cn); len(rem) > 0 {
			n := posix.write(cn.link, raw_data(rem), c.size_t(len(rem)))
			if n > 0 {
				out_consume(cn, int(n))
			} else if n < 0 && posix.errno() != .EAGAIN && posix.errno() != .EINTR {
				return .Dropped
			}
			if len(out_pending(cn)) > 16 << 20 do return .Dropped // link wedged
		}
	}
	return .Stopped
}

remote_conn_thread :: proc(cn: ^Remote_Conn) {
	// Own thread-local temp allocator (the loop frees it every turn); heap for everything kept.
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	for !sync.atomic_load(&cn.stop) {
		free_all(context.temp_allocator)
		take_cmds(cn, false)
		if sync.atomic_exchange(&cn.kick, false) {
			cn.not_windows = false
			// A user action: try now, and give a fatal error (e.g. a rebuilt helper) another chance.
			cn.fails = 0
			cn.fatal = false
			cn.next_try = {}
		}
		if sync.atomic_exchange(&cn.look, false) && !cn.fatal {
			cn.fails = 0
			soon := time.tick_add(time.tick_now(), time.Duration(remote_jitter_ms(500)) * time.Millisecond)
			if cn.next_try != {} && time.tick_diff(soon, cn.next_try) > 0 do cn.next_try = soon
		}
		waking := remote_wake_turn(cn) // remote_wake.odin
		if cn.lazy {
			remote_prune_closed_sess(cn)
			if !remote_conn_wanted(cn) {
				remote_set_state(cn, .Idle)
				remote_conn_wait(cn, remote_hold_wait_ms(cn))
				continue
			}
		}
		if cn.fatal {
			remote_wake_end(cn, false)
			remote_set_state(cn, .Offline)
			remote_conn_wait(cn, -1) // only a user action retries
			continue
		}
		if cn.next_try != {} {
			if wait := time.tick_diff(time.tick_now(), cn.next_try); wait > 0 {
				ms := int(time.duration_milliseconds(wait)) + 1
				if h := remote_hold_wait_ms(cn); cn.lazy && h > 0 do ms = min(ms, h)
				remote_conn_wait(cn, ms)
				continue
			}
		}
		if waking {
			remote_set_state(cn, .Connecting)
		} else if cn.fails >= 3 {
			remote_set_state(cn, .Offline)
		} else {
			remote_set_state(cn, cn.ever_online ? .Reconnecting : .Connecting)
		}
		cn.cut = false
		ok, err := remote_link_open(cn)
		cn.cut_before = cn.cut
		if cn.cut do continue
		if !ok {
			remote_set_err(cn, err)
			if waking && !cn.fatal {
				if remote_err_answered(err) {
					remote_wake_end(cn, false) // it is up and refuses us: say why
				} else {
					cn.next_try = time.tick_add(time.tick_now(), time.Duration(remote_wake_retry_ms()) * time.Millisecond)
					continue
				}
			}
			cn.fails += 1
			wait := remote_backoff_ms(cn.fails)
			for s in cn.sess do if s.chat do wait = min(wait, REMOTE_BACKOFF_CHAT_CAP_MS)
			cn.next_try = time.tick_add(time.tick_now(), time.Duration(wait) * time.Millisecond)
			if cn.fails >= 3 || cn.fatal do remote_set_state(cn, .Offline)
			continue
		}
		cn.ever_online = true
		sync.atomic_store(&cn.wake_missed, false)
		remote_wake_end(cn, false)
		remote_set_err(cn, "")
		remote_set_state(cn, .Online)
		up := time.tick_now()
		end := remote_link_run(cn)
		// Say so before reaping: a hung ssh can take a second to die.
		if end == .Dropped do remote_set_state(cn, .Reconnecting)
		_ = reap_ssh(cn)
		for s in cn.sess do s.attached = false
		sync.mutex_lock(&cn.mu)
		cn.auth_synced = {}
		sync.mutex_unlock(&cn.mu)
		if end == .Stopped do break
		stable_ms := g_remote_cfg.stable_ms > 0 ? g_remote_cfg.stable_ms : REMOTE_STABLE_MS
		if end == .Idle {
			cn.stat_idle_drops += 1
			cn.fails = 0
			cn.next_try = {}
		} else if time.duration_milliseconds(time.tick_since(up)) >= f64(stable_ms) {
			// A link that held: come back quickly, once.
			cn.fails = 0
			cn.next_try = time.tick_add(time.tick_now(), time.Duration(remote_jitter_ms(500)) * time.Millisecond)
		} else {
			// Up and straight down again: a failure like any other, so it backs off.
			cn.fails += 1
			remote_set_err(cn, "The connection keeps dropping")
			cn.next_try = time.tick_add(time.tick_now(), time.Duration(remote_backoff_ms(cn.fails)) * time.Millisecond)
		}
	}
	_ = reap_ssh(cn)
	for len(cn.sess) > 0 do drop_sess(cn, len(cn.sess) - 1)
	delete(cn.sess)
	for k in cn.kills do delete(k)
	delete(cn.kills)
	for sp in cn.spawns {
		if len(sp) >= 5 && rp.Msg(sp[4]) == .Sync_Auth do mem.zero_slice(sp)
		delete(sp)
	}
	delete(cn.spawns)
	delete(cn.out)
	rp.queue_destroy(&cn.inq)
	remote_fgs_destroy(cn)
	remote_folders_destroy(cn)
}

// ── Connection policy ────────────────────────────────────────────────────────

// Main thread, on a user action (opening a remote tab or chat, Connect, a new session): connect
// now and forget the back-off.
remote_conn_kick :: proc(cn: ^Remote_Conn) {
	if cn == nil do return
	sync.atomic_store(&cn.kick, true)
	remote_conn_wake(cn)
}

// Any thread: the computer woke or joined a network, so what this link knew of the host is old. A live
// link has to answer a ping now, one that waits to retry goes now, a lazy one with nothing to do stays
// as it is, and a fatal error still waits for the person.
remote_conn_look :: proc(cn: ^Remote_Conn) {
	if cn == nil do return
	sync.atomic_store(&cn.look, true)
	remote_conn_wake(cn)
}

// Main thread: keep a lazy link wanted for `ms` more. Cheap to call every frame: it stores only
// when the hold grows by a second or more, and wakes the thread only when it is idle.
remote_conn_hold :: proc(cn: ^Remote_Conn, ms: int) {
	if cn == nil do return
	until := time.tick_add(time.tick_now(), time.Duration(ms) * time.Millisecond)._nsec
	if until <= sync.atomic_load(&cn.hold_until) + i64(time.Second) do return
	sync.atomic_store(&cn.hold_until, until)
	if remote_conn_state(cn) == .Idle do remote_conn_wake(cn)
}

// Thread: does this link have anything to do?
remote_conn_wanted :: proc(cn: ^Remote_Conn) -> bool {
	if !cn.lazy || remote_conn_waking(cn) do return true
	for s in cn.sess do if !s.exited do return true
	if len(cn.spawns) > 0 || len(cn.kills) > 0 || len(cn.repo_reqs) > 0 || len(cn.repo_sent) > 0 || remote_folders_waiting(cn) do return true
	return sync.atomic_load(&cn.hold_until) > time.tick_now()._nsec
}

// ms until the hold runs out (-1 = no hold).
@(private = "file")
remote_hold_wait_ms :: proc(cn: ^Remote_Conn) -> int {
	h := sync.atomic_load(&cn.hold_until)
	now := time.tick_now()._nsec
	if h <= now do return -1
	return int((h - now) / i64(time.Millisecond)) + 1
}

// Blocks until a command, a stop or `ms` (-1 = no timeout). A lazy link also wakes when the app
// closes a session's terminal, so it stops wanting the host.
@(private = "file")
remote_conn_wait :: proc(cn: ^Remote_Conn, ms: int) {
	pfds := make([dynamic]posix.pollfd, 0, 1 + len(cn.sess), context.temp_allocator)
	append(&pfds, posix.pollfd{fd = cn.wake_r, events = {.IN}})
	if cn.lazy {
		for s in cn.sess do if !s.exited do append(&pfds, posix.pollfd{fd = s.mux_fd, events = {}})
	}
	if posix.poll(raw_data(pfds), posix.nfds_t(len(pfds)), c.int(ms)) > 0 && pfds[0].revents != {} {
		b: [256]u8
		for posix.read(cn.wake_r, &b[0], len(b)) > 0 {}
	}
}

// Lazy links, while disconnected: sessions whose terminal the app closed are forgotten (an online
// link notices the same on its next read).
@(private = "file")
remote_prune_closed_sess :: proc(cn: ^Remote_Conn) {
	for i := len(cn.sess) - 1; i >= 0; i -= 1 {
		s := cn.sess[i]
		if s.exited do continue
		pfd := posix.pollfd{fd = s.mux_fd, events = {}}
		if posix.poll(&pfd, 1, 0) > 0 && pfd.revents & {.HUP, .ERR, .NVAL} != {} do drop_sess(cn, i)
	}
}

// Delay before the next attempt after `fails` failures in a row: base, 2x, 4x ... capped, each
// with ±20 % jitter so links that failed together do not retry together.
remote_backoff_ms :: proc(fails: int) -> int {
	base := g_remote_cfg.backoff_base_ms > 0 ? g_remote_cfg.backoff_base_ms : REMOTE_BACKOFF_BASE_MS
	cap_ms := g_remote_cfg.backoff_cap_ms > 0 ? g_remote_cfg.backoff_cap_ms : REMOTE_BACKOFF_CAP_MS
	d := base
	for _ in 1 ..< max(1, fails) {
		d *= 2
		if d >= cap_ms do break
	}
	d = min(d, cap_ms)
	return max(1, d - d / 5 + remote_jitter_ms(2 * d / 5 + 1))
}

remote_jitter_ms :: proc(span: int) -> int {
	if span <= 0 do return 0
	return int(remote_rand_u64() % u64(span))
}

// A loop turn far later than its own poll timeout allows means the process was not running.
remote_link_was_suspended :: proc(prev, now: time.Tick, ping_ms: int) -> bool {
	return time.duration_milliseconds(time.tick_diff(prev, now)) > f64(2 * ping_ms + 1000)
}

// How much longer a live link has to answer after a look: `probe_ms` in all. When its ping was already
// out by then (the network came back late), it gets as long again as that has waited: TCP sends a lost
// packet again after twice as long each time.
remote_probe_left :: proc(probe_at, ping_out, now: time.Tick, probe_ms: int) -> time.Duration {
	give := time.Duration(probe_ms) * time.Millisecond
	if ping_out != {} do give = max(give, time.tick_diff(ping_out, probe_at))
	return give - time.tick_diff(probe_at, now)
}

// Dead = a ping has gone unanswered for (dead - ping) ms and nothing at all arrived for dead ms.
remote_link_dead :: proc(ping_out, last_rx, now: time.Tick, ping_ms, dead_ms: int) -> bool {
	if ping_out == {} do return false
	waited := time.duration_milliseconds(time.tick_diff(ping_out, now))
	silent := time.duration_milliseconds(time.tick_diff(last_rx, now))
	return waited >= f64(max(dead_ms - ping_ms, ping_ms)) && silent >= f64(dead_ms)
}

// ── Small utilities ──────────────────────────────────────────────────────────

remote_sha256_hex :: proc(data: []u8) -> string {
	sum := hash.hash_bytes(.SHA256, data, context.temp_allocator)
	return remote_hex(sum, context.temp_allocator)
}

remote_hex :: proc(b: []u8, allocator := context.allocator) -> string {
	HEX := "0123456789abcdef"
	out := make([]u8, len(b) * 2, allocator)
	for x, i in b {
		out[i * 2] = HEX[x >> 4]
		out[i * 2 + 1] = HEX[x & 15]
	}
	return string(out)
}

g_remote_rng: u64

remote_rand_u64 :: proc() -> u64 {
	if g_remote_rng == 0 {
		g_remote_rng = u64(time.tick_now()._nsec) ~ (u64(posix.getpid()) << 32) ~ 0x9E3779B97F4A7C15
	}
	// splitmix64
	g_remote_rng += 0x9E3779B97F4A7C15
	z := g_remote_rng
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}
