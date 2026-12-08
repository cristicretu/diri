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
// under another id; `serve` deletes builds no live holder references.
//
// Liveness: a Ping every 5 s; no frame for 12 s = dead link. States: Connecting (first try),
// Online, Reconnecting (lost it, retrying), Offline (3+ failed attempts; keeps retrying with
// backoff up to 30 s, and immediately when a command is queued).
//
// Idle cost per host: one blocked thread, one wakeup per 5 s ping, one ssh process.

import "base:runtime"
import "core:c"
import "core:crypto/hash"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import rp "../rproto"

REMOTE_PING_MS :: 5000
REMOTE_DEAD_MS :: 12000
REMOTE_PENDING_MAX :: 8 << 20

Remote_Host_State :: enum u8 {
	Offline,
	Connecting,
	Online,
	Reconnecting,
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
	// Thread-only below.
	sess:        [dynamic]^Remote_Sess,
	kills:       [dynamic]string,
	spawns:      [dynamic][]u8,
	ssh_pid:     posix.pid_t,
	ssh_err_fd:  posix.FD,
	link:        posix.FD,
	out:         [dynamic]u8,
	inq:         rp.Queue,
	last_rx:     time.Tick,
	next_ping:   time.Tick,
	ever_online: bool,
	fails:       int,
	fatal:       bool,
	// Test / instrumentation counters (thread writes, tests read after joins / waits).
	stat_connects: int,
	stat_uploads:  int,
	// remote_fg.odin: foreground programs and clone lookups (fgs / repos under mu; reqs thread-only)
	fgs:       [dynamic]Remote_Fg,
	repos:     [dynamic]Remote_Repo,
	repo_reqs: [dynamic]string,
	repo_sent: [dynamic]string,
	// remote_chat.odin: how chat sessions ended (under mu)
	exits:     [dynamic]Remote_Exit,
	// remote_stats.odin: host facts (under mu), last frame time (atomic), helper minor
	stats:      Remote_Stats,
	last_seen:  i64,
	host_minor: u16,
	stats_sent: time.Tick,
}

// Overridable for tests (fake ssh, artifact dir). Empty = defaults.
Remote_Config :: struct {
	ssh_path:     string,
	artifact_dir: string,
	extra_env:    []string, // appended to ssh's environment (tests: fixture HOME for the fake ssh)
	ping_ms:      int,      // 0 = REMOTE_PING_MS
	dead_ms:      int,      // 0 = REMOTE_DEAD_MS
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

remote_conn_start :: proc(name: string) -> ^Remote_Conn {
	cn := new(Remote_Conn)
	cn.name = strings.clone(name)
	cn.link = -1
	cn.ssh_err_fd = -1
	p: [2]posix.FD
	if posix.pipe(&p) != .OK do return nil
	remote_fd_flags(p[0], true)
	remote_fd_flags(p[1], true)
	cn.wake_r, cn.wake_w = p[0], p[1]
	cn.state = .Connecting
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

foreign import remote_libc "system:c"

@(default_calling_convention = "c")
foreign remote_libc {
	posix_spawn_file_actions_init :: proc(fa: rawptr) -> c.int ---
	posix_spawn_file_actions_adddup2 :: proc(fa: rawptr, fd, newfd: c.int) -> c.int ---
	posix_spawn_file_actions_destroy :: proc(fa: rawptr) -> c.int ---
	posix_spawnattr_init :: proc(attr: rawptr) -> c.int ---
	posix_spawnattr_setflags :: proc(attr: rawptr, flags: c.short) -> c.int ---
	posix_spawnattr_destroy :: proc(attr: rawptr) -> c.int ---
	shutdown :: proc(fd: c.int, how: c.int) -> c.int ---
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
	envs, _ := os.environ(context.temp_allocator)
	cenv := make([dynamic]cstring, 0, len(envs) + len(g_remote_cfg.extra_env) + 1, context.temp_allocator)
	for e in envs {
		skip := false
		for x in g_remote_cfg.extra_env {
			if eq := strings.index_byte(x, '='); eq > 0 && strings.has_prefix(e, x[:eq + 1]) do skip = true
		}
		if !skip do append(&cenv, strings.clone_to_cstring(e, context.temp_allocator))
	}
	for x in g_remote_cfg.extra_env do append(&cenv, strings.clone_to_cstring(x, context.temp_allocator))
	append(&cenv, nil)
	r := posix.posix_spawn(&pid, cargv[0], &fa, &at, raw_data(cargv), raw_data(cenv))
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
	ssh := len(g_remote_cfg.ssh_path) > 0 ? g_remote_cfg.ssh_path : "/usr/bin/ssh"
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
		if len(f) != 4 || !rp.valid_build(f[1]) || !rp.valid_build(f[2]) || strings.index_byte(f[3], '/') >= 0 do continue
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
	for a, i in arts {
		if i > 0 do strings.write_byte(&sb, '|')
		strings.write_string(&sb, a.sha)
	}
	if len(arts) == 0 do strings.write_string(&sb, "none")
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

@(private = "file")
reap_ssh :: proc(cn: ^Remote_Conn) -> string {
	msg := ""
	if cn.ssh_err_fd >= 0 {
		buf: [2048]u8
		n := posix.read(cn.ssh_err_fd, &buf[0], len(buf))
		if n > 0 do msg = strings.clone(strings.trim_space(string(buf[:n])), context.temp_allocator)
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
		for _ in 0 ..< 100 {
			if posix.waitpid(cn.ssh_pid, &st, {.NOHANG}) != 0 do break
			time.sleep(10 * time.Millisecond)
		}
		posix.kill(cn.ssh_pid, .SIGKILL)
		posix.waitpid(cn.ssh_pid, &st, {.NOHANG})
		cn.ssh_pid = 0
	}
	return msg
}

// Reads one '\n' line from fd within `ms` (noise lines before DIRI-* markers are skipped by the caller).
@(private = "file")
read_line :: proc(fd: posix.FD, q: ^rp.Queue, ms: int) -> (line: string, ok: bool) {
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
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&pfd, 1, c.int(time.duration_milliseconds(left)) + 1) <= 0 do continue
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
upload :: proc(cn: ^Remote_Conn, a: Remote_Artifact) -> (ok: bool, err: string) {
	if remote_sha256_file(a.path) != a.sha do return false, "local helper artifact is corrupt (sha256 mismatch); rebuild it"
	data, rerr := os.read_entire_file_from_path(a.path, context.temp_allocator)
	if rerr != nil do return false, "helper artifact missing"
	pid, fd, efd, sok := remote_spawn_proc(remote_ssh_argv(cn.name, remote_install_script(a, remote_nonce())))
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
	msg := reap_ssh(cn)
	switch result {
	case "DIRI-INSTALLED":
		return true, ""
	case "DIRI-BADSUM":
		return false, "upload corrupted in transit (sha256 mismatch on the host)"
	}
	return false, len(msg) > 0 ? msg : "upload failed"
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
		pid, fd, efd, sok := remote_spawn_proc(remote_ssh_argv(cn.name, remote_exec_script(arts)))
		if !sok do return false, "could not start ssh"
		cn.ssh_pid, cn.link, cn.ssh_err_fd = pid, fd, efd
		cn.stat_connects += 1
		clear(&cn.out)
		rp.write_hello(&cn.out, arts[0].build)
		write_all_fd(fd, cn.out[:])
		clear(&cn.out)
		rp.queue_destroy(&cn.inq)
		marker := ""
		for {
			line, lok := read_line(fd, &cn.inq, 30_000)
			if !lok do break
			if strings.has_prefix(line, "DIRI-READY") || strings.has_prefix(line, "DIRI-NEED") {
				marker = line
				break
			}
			// Anything else is login-shell noise: skipped.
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
						if major != rp.MAJOR {
							cn.fatal = true
							_ = reap_ssh(cn)
							return false, "host helper speaks an incompatible protocol"
						}
						sync.mutex_lock(&cn.mu)
						delete(cn.host_os); delete(cn.host_arch)
						cn.host_os = strings.clone(hos)
						cn.host_arch = strings.clone(harch)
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
			msg := reap_ssh(cn)
			return false, len(msg) > 0 ? msg : "host helper did not answer"
		}
		msg := reap_ssh(cn)
		if !strings.has_prefix(marker, "DIRI-NEED") {
			return false, len(msg) > 0 ? remote_first_line(msg) : "ssh connection failed"
		}
		f := strings.fields(marker, context.temp_allocator)
		plat := len(f) >= 3 ? remote_platform_key(f[1], f[2]) : ""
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
			for s, i in cn.sess do if s.sid == cmd.sid { drop_sess(cn, i); break }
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
				append(&cn.out, 1, 0, 0, 0, u8(rp.Msg.Stats_Req))
				cn.stats_sent = time.tick_now()
			}
		case .Repo_Find:
			remote_repo_request(cn, cmd.sid)
			delete(cmd.sid)
			if online do remote_repo_flush(cn)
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
		append(&s.pending.buf, ..data)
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
			if (s.seq != 0 || start != 0) && !s.chat do sess_note(s, "\x1bc")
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
			s.exited = true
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
	case .Stats:
		remote_on_stats(cn, payload)
	}
}

// Moves bytes between the link and the sessions until the link dies or stop is requested.
remote_link_run :: proc(cn: ^Remote_Conn) {
	now := time.tick_now()
	cn.last_rx = now
	ping_ms := g_remote_cfg.ping_ms > 0 ? g_remote_cfg.ping_ms : REMOTE_PING_MS
	dead_ms := g_remote_cfg.dead_ms > 0 ? g_remote_cfg.dead_ms : REMOTE_DEAD_MS
	cn.next_ping = time.tick_add(now, time.Duration(ping_ms) * time.Millisecond)
	for k in cn.kills {
		rp.write_sid(&cn.out, .Kill, k) // before List, so a session closed offline is never re-listed
		delete(k)
	}
	clear(&cn.kills)
	append(&cn.out, 1, 0, 0, 0, u8(rp.Msg.List))
	for sp in cn.spawns {
		append(&cn.out, ..sp)
		delete(sp)
	}
	clear(&cn.spawns)
	// Lookups the previous link never answered go out again.
	for k in cn.repo_sent do append(&cn.repo_reqs, k)
	clear(&cn.repo_sent)
	remote_repo_flush(cn)
	for s in cn.sess do send_attach(cn, s)
	nonce: u64 = 0
	buf: [64 * 1024]u8
	for !sync.atomic_load(&cn.stop) {
		free_all(context.temp_allocator)
		take_cmds(cn, true)
		pfds := make([dynamic]posix.pollfd, 0, 2 + len(cn.sess), context.temp_allocator)
		ev: posix.Poll_Event = {.IN}
		if len(cn.out) > 0 do ev += {.OUT}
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
		wait := time.tick_diff(time.tick_now(), cn.next_ping)
		ms := max(0, int(time.duration_milliseconds(wait))) + 1
		posix.poll(raw_data(pfds), posix.nfds_t(len(pfds)), c.int(ms))
		if pfds[1].revents != {} {
			for posix.read(cn.wake_r, &buf[0], 256) > 0 {}
		}
		if pfds[0].revents & {.IN, .HUP, .ERR} != {} {
			n := posix.read(cn.link, &buf[0], len(buf))
			if n == 0 do return
			if n < 0 && posix.errno() != .EAGAIN && posix.errno() != .EINTR do return
			if n > 0 {
				cn.last_rx = time.tick_now()
				sync.atomic_store(&cn.last_seen, diri_now_unix())
				append(&cn.inq.buf, ..buf[:n])
				for {
					t, payload, used, st := rp.next_frame(rp.queue_bytes(&cn.inq))
					if st == .Too_Big do return
					if st != .Ok do break
					on_frame(cn, t, payload)
					rp.queue_consume(&cn.inq, used)
				}
			}
		}
		// App -> host input, host -> app output.
		for i := len(cn.sess) - 1; i >= 0; i -= 1 {
			s := cn.sess[i]
			re := pfds[2 + i].revents if 2 + i < len(pfds) else {}
			if re & {.IN, .HUP, .ERR} != {} && !s.exited {
				n := posix.read(s.mux_fd, &buf[0], len(buf))
				if n > 0 {
					rp.write_data(&cn.out, s.sid, 0, buf[:n])
				} else if n == 0 || (posix.errno() != .EAGAIN && posix.errno() != .EINTR) {
					// The app closed the terminal (tab closed or app quitting): detach, keep running.
					if s.attached do rp.write_sid(&cn.out, .Detach, s.sid)
					drop_sess(cn, i)
					continue
				}
			}
			if rp.queue_len(&s.pending) > 0 {
				q := rp.queue_bytes(&s.pending)
				n := posix.write(s.mux_fd, raw_data(q), c.size_t(len(q)))
				if n > 0 do rp.queue_consume(&s.pending, int(n))
			}
			if s.close_after && rp.queue_len(&s.pending) == 0 && !s.exited {
				s.exited = true
				shutdown(c.int(s.mux_fd), 1) // app end reads EOF: the pane shows the session ended
			}
		}
		now = time.tick_now()
		if time.tick_diff(cn.next_ping, now) >= 0 {
			if time.duration_milliseconds(time.tick_diff(cn.last_rx, now)) > f64(dead_ms) do return
			nonce += 1
			rp.write_u64_msg(&cn.out, .Ping, nonce)
			cn.next_ping = time.tick_add(now, time.Duration(ping_ms) * time.Millisecond)
		}
		if len(cn.out) > 0 {
			n := posix.write(cn.link, raw_data(cn.out[:]), c.size_t(len(cn.out)))
			if n > 0 {
				remove_range(&cn.out, 0, int(n))
			} else if n < 0 && posix.errno() != .EAGAIN && posix.errno() != .EINTR {
				return
			}
			if len(cn.out) > 16 << 20 do return // link wedged
		}
	}
}

remote_conn_thread :: proc(cn: ^Remote_Conn) {
	// Own thread-local temp allocator (the loop frees it every turn); heap for everything kept.
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	backoff := 1000
	for !sync.atomic_load(&cn.stop) {
		take_cmds(cn, false)
		if cn.fails >= 3 || cn.fatal {
			remote_set_state(cn, .Offline)
		} else {
			remote_set_state(cn, cn.ever_online ? .Reconnecting : .Connecting)
		}
		if !cn.fatal {
			ok, err := remote_link_open(cn)
			if ok {
				cn.fails = 0
				cn.ever_online = true
				remote_set_err(cn, "")
				remote_set_state(cn, .Online)
				remote_link_run(cn)
				// Say so before reaping: a hung ssh can take a second to die.
				if !sync.atomic_load(&cn.stop) do remote_set_state(cn, .Reconnecting)
				_ = reap_ssh(cn)
				for s in cn.sess do s.attached = false
				backoff = 1000
				if sync.atomic_load(&cn.stop) do break
				continue
			}
			cn.fails += 1
			remote_set_err(cn, err)
			if cn.fails >= 3 || cn.fatal do remote_set_state(cn, .Offline)
		}
		// Back off; a queued command (or stop) wakes us at once.
		pfd := posix.pollfd{fd = cn.wake_r, events = {.IN}}
		if posix.poll(&pfd, 1, c.int(backoff)) > 0 {
			b: [256]u8
			for posix.read(cn.wake_r, &b[0], len(b)) > 0 {}
			if cn.fatal && !sync.atomic_load(&cn.stop) {
				// A new command after a fatal error (e.g. the helper was rebuilt): try again.
				cn.fatal = false
				cn.fails = 2
			}
		}
		backoff = min(backoff * 2, 30_000)
	}
	_ = reap_ssh(cn)
	for len(cn.sess) > 0 do drop_sess(cn, len(cn.sess) - 1)
	delete(cn.sess)
	for k in cn.kills do delete(k)
	delete(cn.kills)
	for sp in cn.spawns do delete(sp)
	delete(cn.spawns)
	delete(cn.out)
	rp.queue_destroy(&cn.inq)
	remote_fgs_destroy(cn)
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
