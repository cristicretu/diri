package diri

// A session still running in Diri 1.0 is the same live terminal here.
//
// In 1.0 a local agent runs under a "holder": a process outside the app that owns the PTY, writes
// everything the agent prints to <1.0's folder>/logs/<session>.bin and serves a Unix socket per
// session. Closing 1.0, or its Engine, leaves the holders running. A Dterm whose `d1` link is set
// has no PTY of its own: its output comes from the holder's output stream and its input and size
// go back through the holder's input stream. Everything else (headless copy, snapshots, app
// connection, handoff, Fg reports) is the same code as any other daemon terminal, so whoever reads
// a Dterm gets 1.0's terminals for free.
//
// Opening one: `stat` gives the PTY's size, pid and foreground group; the newest
// D1_REPLAY_MAX of the log is parsed (from a point where the screen was redrawn when history was
// cut); then the output stream continues from that exact byte. The byte offset is saved with the
// screen, so an app relaunch or a daemon upgrade continues where the saved screen ends.
//
// Rules this file keeps:
//   - Never two processes for one conversation. Only a holder that is certainly gone (no process
//     with the recorded start time) lets the row start its own; a doubt shows the log read-only.
//   - Queries in replayed output are never answered, and while 1.0's Engine runs it answers the
//     live ones, so the agent gets each answer once.
//   - A holder pauses its agent when a subscriber stops reading, so the loop always reads.
//
// Cost: two sockets per attached session, no process and no thread. Nothing runs while the
// session is quiet. Older holders without an output stream, and sessions whose socket was
// deleted, are followed through a kqueue watch on the log.

import "base:runtime"
import "core:c"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/darwin"
import "../sysport/kqueue"
import "../sysport/posix"

D1_REPLAY_MAX   :: 4 << 20   // log parsed when a session is first opened
D1_LOG_HEADER   :: 16
D1_LOG_MAGIC    :: u32(0x4449524A)
D1_FRAME_HEADER :: 12        // output stream: offset u64 BE, length u32 BE
D1_FRAME_MAX    :: 1 << 20
D1_INPUT_MAX    :: 64 * 1024 // per input frame
D1_REQ_MAX_MS   :: 5_000     // a holder that doesn't answer: try again
D1_MARKER_MS    :: 1_500     // how long the exit record may lag behind the closed stream
D1_RETURN_MS    :: 3_000     // 1.0 restarts a session under the same id within this
D1_SNAP_TRAILER :: "D1LK"    // + u64 LE: the output offset the saved screen ends at
D1_SIGCONT      :: 19

D1_EXIT_MARK    :: "\x1b]777;dirijor-exit="
D1_AGENT_MARK   :: "\x1b]6973;agent-exit;"

D1_Phase :: enum u8 {
	Stat,   // asked the holder for its size and offset
	Live,   // the output stream is open (or opening)
	Tail,   // no output stream: the log is followed
	Lost,   // the stream ended: looking for the exit record
	Wait,   // ended by a signal while 1.0 runs: it may restart the session itself
}

D1_Req :: enum u8 {Stat, Write, Resize, Signal}

D1_Chan :: struct {
	fd:    i32, // -1 = closed
	rx:    [dynamic]u8,
	tx:    [dynamic]u8,
	ready: bool, // the reply line came: frames follow
	at:    i64,
}

D1_Link :: struct {
	sid:      string,
	dir:      string, // 1.0's folder
	phase:    D1_Phase,
	out:      D1_Chan,
	inp:      D1_Chan,
	reqs:     [D1_Req]D1_Chan,
	kq:       i32, // Tail: the log file and the child's exit
	log_fd:   i32,
	off:      u64, // next output byte to parse
	epoch:    u64, // where this run's output starts in the log
	child:    i32,
	birth:    [2]i64, // seconds, microseconds
	fg:       i32,
	cols, rows: int, // the PTY's size
	want_c, want_r: int, // the pane's size
	size_due: bool, // the PTY must be told (want_*)
	by_engine: i8, // the size went through 1.0's Engine: 1 = waiting, -1 = it refused, ask the holder
	owns:     bool, // typed or focused here last: this pane sets the size
	no_input_stream: bool,
	pend:     [dynamic]u8, // the input frame the holder hasn't acknowledged
	pend_kind: u8, // 0 = none, 1 = input, 2 = resize
	replies:  [dynamic]u8, // answers the parser produced
	seeded:   bool, // the screen shows the session (from the log or a saved screen)
	quit:     bool, // the agent ended; its login shell runs in the terminal
	tail:     [32]u8, // last bytes parsed: a marker can straddle two reads
	tail_len: int,
	due_ms:   i64,
	give_up:  i64,
	tries:    int,
}

g_d1_dir_override: string // tests: 1.0's folder
g_d1_app_override: i8     // tests: 1 = 1.0's app runs, -1 = it doesn't
g_d1_poke: bool           // atomic: 1.0's app came or went (diri1_takeover.odin)

d1h_dir :: proc() -> string {
	if len(g_d1_dir_override) > 0 do return g_d1_dir_override
	when ODIN_TEST {
		return "" // a test never looks at this Mac's Diri 1.0
	} else {
		return d1m_dir()
	}
}

// ── Where 1.0 keeps a session ───────────────────────────────────────────────

d1h_sid_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 63 || strings.has_prefix(s, "manager-v") do return false
	for b in transmute([]u8)s {
		if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '-' || b == '_') do return false
	}
	return true
}

// The holders' folder. A socket path has 104 bytes: 1.0 moves long ones to /tmp under a hash.
d1h_holders_dir :: proc(dir: string, allocator := context.temp_allocator) -> string {
	p := fmt.tprintf("%s/holders", strings.trim_right(dir, "/"))
	if len(p) + 1 + 45 < 100 do return strings.clone(p, allocator)
	h := u64(0xcbf2_9ce4_8422_2325)
	for b in transmute([]u8)p {
		h ~= u64(b)
		h *= 0x0000_0100_0000_01B3
	}
	return fmt.aprintf("/tmp/dirijor-holders/%x", h, allocator = allocator)
}

d1h_sock_path :: proc(dir, sid: string) -> string {
	return fmt.tprintf("%s/%s.sock", d1h_holders_dir(dir), sid)
}

d1h_log_path :: proc(dir, sid: string) -> string {
	return fmt.tprintf("%s/logs/%s.bin", dir, sid)
}

// The process a session's holder started, from the record it writes at launch (it outlives the
// holder). ok=false: no record.
d1h_child_record :: proc(dir, sid: string) -> (pid: i32, birth: [2]i64, epoch: u64, ok: bool) {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s.child", d1h_holders_dir(dir), sid), context.temp_allocator)
	if err != nil do return
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return
	o, is_o := v.(json.Object)
	if !is_o do return
	pid = i32(json_obj_i64(o, "childPID", 0))
	birth = d1h_birth(o)
	epoch = u64(max(json_obj_i64(o, "epochOffset", 0), 0))
	return pid, birth, epoch, pid > 0
}

@(private = "file")
d1h_birth :: proc(o: json.Object) -> [2]i64 {
	id, _ := o["childIdentity"].(json.Object)
	b, _ := id["birth"].(json.Object)
	return {json_obj_i64(b, "startSeconds", 0), json_obj_i64(b, "startMicroseconds", 0)}
}

d1h_pid_birth :: proc(pid: i32) -> (birth: [2]i64, stopped: bool, ok: bool) {
	bi: darwin.proc_bsdinfo
	if pid <= 0 || darwin.proc_pidinfo(posix.pid_t(pid), .BSDINFO, 0, &bi, size_of(bi)) != size_of(bi) do return
	SSTOP, SZOMB :: 4, 5
	if bi.pbi_status == SZOMB do return
	return {i64(bi.pbi_start_tvsec), i64(bi.pbi_start_tvusec)}, bi.pbi_status == SSTOP, true
}

// `pid` is still the process that record names: a reused pid started at another time. Without a
// recorded time (older holders) a living pid counts, so a doubt never starts a second copy.
d1h_child_alive :: proc(pid: i32, birth: [2]i64) -> bool {
	b, _, ok := d1h_pid_birth(pid)
	if !ok do return false
	return birth[0] == 0 || b == birth
}

// The size of the terminal a process runs in, when there is no holder to ask.
@(private = "file")
d1h_tty_size :: proc(pid: i32) -> (cols, rows: int, ok: bool) {
	bi: darwin.proc_bsdinfo
	if darwin.proc_pidinfo(posix.pid_t(pid), .BSDINFO, 0, &bi, size_of(bi)) != size_of(bi) do return
	S_IFCHR :: u16(0o020000)
	name := d1h_devname(i32(bi.e_tdev), S_IFCHR)
	if name == nil do return
	fd := posix.open(fmt.ctprintf("/dev/%s", name), {.NOCTTY, .NONBLOCK, .CLOEXEC})
	if fd < 0 do return
	defer posix.close(fd)
	ws: [4]u16
	TIOCGWINSZ :: 0x40087468
	if d1h_ioctl(i32(fd), TIOCGWINSZ, &ws[0]) != 0 do return
	return int(ws[1]), int(ws[0]), ws[0] > 0 && ws[1] > 0
}

@(private = "file")
d1h_connect :: proc(path: string) -> (fd: i32, gone: bool) {
	addr: posix.sockaddr_un
	if len(path) >= len(addr.sun_path) do return -1, false
	s := posix.socket(.UNIX, .STREAM)
	if s < 0 do return -1, false
	posix.fcntl(s, .SETFD, posix.FD_CLOEXEC)
	posix.fcntl(s, .SETFL, posix.fcntl(s, .GETFL) | posix.O_NONBLOCK)
	one: i32 = 1
	posix.setsockopt(s, posix.SOL_SOCKET, posix.Sock_Option(0x1022), &one, size_of(one)) // SO_NOSIGPIPE
	addr.sun_family = .UNIX
	for i in 0 ..< len(path) do addr.sun_path[i] = c.char(path[i])
	posix.sockaddr_un_set_len(&addr)
	if posix.connect(s, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		e := posix.errno()
		posix.close(s)
		return -1, e == .ENOENT || e == .ECONNREFUSED
	}
	return i32(s), false
}

// A session that may still run in 1.0: its holder answers, or the process it started lives.
d1h_live :: proc(dir, sid: string) -> bool {
	if len(dir) == 0 || !d1h_sid_ok(sid) do return false
	fd, gone := d1h_connect(d1h_sock_path(dir, sid))
	if fd >= 0 {
		posix.close(posix.FD(fd))
		return true
	}
	pid, birth, _, ok := d1h_child_record(dir, sid)
	if ok do return d1h_child_alive(pid, birth)
	return !gone
}

// The 1.0 session whose agent `pid` is (or runs under). "" = none.
d1h_sid_for_pid :: proc(dir: string, pid: i32, allocator := context.temp_allocator) -> string {
	if len(dir) == 0 || pid <= 0 do return ""
	ents, err := os.read_all_directory_by_path(d1h_holders_dir(dir), context.temp_allocator)
	if err != nil do return ""
	chain: [12]i32
	n := 0
	for p := pid; p > 1 && n < len(chain); {
		chain[n] = p
		n += 1
		bi: darwin.proc_bsdinfo
		if darwin.proc_pidinfo(posix.pid_t(p), .BSDINFO, 0, &bi, size_of(bi)) != size_of(bi) do break
		p = i32(bi.pbi_ppid)
	}
	for e in ents {
		if !strings.has_suffix(e.name, ".child") do continue
		sid := strings.trim_suffix(e.name, ".child")
		if !d1h_sid_ok(sid) do continue
		child, birth, _, ok := d1h_child_record(dir, sid)
		if !ok do continue
		for p in chain[:n] do if p == child && d1h_child_alive(child, birth) do return strings.clone(sid, allocator)
	}
	return ""
}

// ── Is 1.0 running? ─────────────────────────────────────────────────────────

// Something listens on 1.0's control socket.
d1h_engine_alive :: proc(dir: string) -> bool {
	fd, gone := d1h_connect(fmt.tprintf("%s/daemon.sock", dir))
	if fd >= 0 {
		posix.close(posix.FD(fd))
		return true
	}
	return !gone
}

// 1.0's app: a process called diri* with a connection to 1.0's control socket. Its bundle path
// can't tell (Odin replaces 1.0 at the same path), the connection it always holds can. Commands
// agents run (dirijor, dirijor-mcp) and this app's own short requests don't count.
d1h_app_pid :: proc(dir: string) -> i32 {
	if g_d1_app_override != 0 do return g_d1_app_override > 0 ? 1 : 0
	if len(dir) == 0 do return 0
	sock := fmt.tprintf("%s/daemon.sock", dir)
	real := sock
	rbuf: [1024]u8
	if r := posix.realpath(strings.clone_to_cstring(dir, context.temp_allocator), raw_data(rbuf[:])); r != nil do real = fmt.tprintf("%s/daemon.sock", string(r))
	pids := make([]i32, 8192, context.temp_allocator)
	n := int(darwin.proc_listallpids(raw_data(pids), i32(len(pids) * size_of(i32))))
	me := i32(posix.getpid())
	uid := posix.getuid()
	for pid in pids[:clamp(n, 0, len(pids))] {
		if pid <= 1 || pid == me do continue
		bi: darwin.proc_bsdinfo
		if darwin.proc_pidinfo(posix.pid_t(pid), .BSDINFO, 0, &bi, size_of(bi)) != size_of(bi) do continue
		if bi.pbi_uid != auto_cast uid do continue
		comm := string(cstring(raw_data(bi.pbi_comm[:])))
		if !strings.has_prefix(comm, "diri") || strings.has_prefix(comm, "dirijor") do continue
		if d1h_pid_connected(pid, sock, real) do return pid
	}
	return 0
}

foreign import d1h_libproc { SYSTEM_LIB }
@(private = "file", default_calling_convention = "c")
foreign d1h_libproc {
	@(link_name = "proc_pidfdinfo") d1h_proc_pidfdinfo :: proc(pid, fd, flavor: i32, buffer: rawptr, size: i32) -> i32 ---
	@(link_name = "proc_pidinfo") d1h_proc_pidinfo :: proc(pid, flavor: i32, arg: u64, buffer: rawptr, size: i32) -> i32 ---
}

foreign import d1h_libc { SYSTEM_LIB }
@(private = "file", default_calling_convention = "c")
foreign d1h_libc {
	@(link_name = "devname") d1h_devname :: proc(dev: i32, type: u16) -> cstring ---
	@(link_name = "ioctl") d1h_ioctl :: proc(fd: i32, req: uint, #c_vararg args: ..any) -> i32 ---
}

@(private = "file")
d1h_pid_connected :: proc(pid: i32, sock, real: string) -> bool {
	PROC_PIDLISTFDS :: 1
	PROC_PIDFDSOCKETINFO :: 3
	PROX_FDTYPE_SOCKET :: 2
	Fd_Info :: struct {fd: i32, type: u32}
	fds := make([]Fd_Info, 4096, context.temp_allocator)
	got := d1h_proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw_data(fds), i32(len(fds) * size_of(Fd_Info)))
	buf: [2048]u8 // struct socket_fdinfo is 792 bytes; the peer's path is inside it
	for f in fds[:clamp(int(got) / size_of(Fd_Info), 0, len(fds))] {
		if f.type != PROX_FDTYPE_SOCKET do continue
		n := d1h_proc_pidfdinfo(pid, f.fd, PROC_PIDFDSOCKETINFO, &buf[0], size_of(buf))
		if n <= 0 do continue
		hay := string(buf[:n])
		if strings.contains(hay, sock) || strings.contains(hay, real) do return true
	}
	return false
}

@(private = "file") g_d1h_app_at: i64
@(private = "file") g_d1h_app_yes: bool

// d1h_app_pid for the terminal thread, looked up at most every 2 s.
@(private = "file")
d1h_app_running :: proc(l: ^D1_Link) -> bool {
	now := dterm_now_ms()
	if g_d1h_app_at == 0 || now - g_d1h_app_at > 2_000 || g_d1_app_override != 0 {
		g_d1h_app_at = now
		g_d1h_app_yes = d1h_app_pid(l.dir) > 0
	}
	return g_d1h_app_yes
}

// ── Sessions 1.0 had paused ─────────────────────────────────────────────────

// 1.0 stops idle agents (SIGSTOP) to save memory and its Engine starts them again on demand. With
// the Engine gone nobody would: every paused session goes on. Returns how many were paused.
d1h_resume_paused :: proc(dir: string) -> int {
	ents, err := os.read_all_directory_by_path(d1h_holders_dir(dir), context.temp_allocator)
	if err != nil do return 0
	n := 0
	for e in ents {
		if !strings.has_suffix(e.name, ".sock") do continue
		sid := strings.trim_suffix(e.name, ".sock")
		if !d1h_sid_ok(sid) do continue
		pid, birth, _, ok := d1h_child_record(dir, sid)
		if !ok do continue
		b, stopped, alive := d1h_pid_birth(pid)
		if !alive || !stopped || (birth[0] != 0 && b != birth) do continue
		fd, _ := d1h_connect(fmt.tprintf("%s/%s", d1h_holders_dir(dir), e.name))
		if fd < 0 do continue
		d1h_send_and_wait(fd, fmt.tprintf("{{\"op\":\"signal\",\"sig\":%d}}\n", D1_SIGCONT), 2_000)
		posix.close(posix.FD(fd))
		n += 1
	}
	return n
}

@(private = "file")
d1h_send_and_wait :: proc(fd: i32, line: string, ms: i32) {
	if diri_fd_write_all(fd, raw_data(line), i32(len(line))) != 0 do return
	pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
	_ = posix.poll(&pfd, 1, ms)
}

// ── Link life ───────────────────────────────────────────────────────────────

// Opens the link of `t` (t.d1.sid). False: the session is gone and may start here.
d1h_start :: proc(t: ^Dterm, sid: string) -> bool {
	dir := d1h_dir()
	if len(dir) == 0 || !d1h_sid_ok(sid) do return false
	l := t.d1
	if l == nil {
		l = new(D1_Link)
		l.out.fd, l.inp.fd, l.kq, l.log_fd = -1, -1, -1, -1
		for &r in l.reqs do r.fd = -1
		l.sid = strings.clone(sid)
		l.dir = strings.clone(dir)
		l.cols, l.rows = t.ts.primary.cols, t.ts.primary.rows
		l.off = t.d1_off
		l.seeded = t.d1_off > 0
		t.d1 = l
	}
	if d1h_open(t) do return true
	d1h_free(t)
	return false
}

// Connects to the holder, or falls back to following the log. False: the process is gone.
@(private = "file")
d1h_open :: proc(t: ^Dterm) -> bool {
	l := t.d1
	rec_pid, rec_birth, rec_epoch, rec := d1h_child_record(l.dir, l.sid)
	if rec do l.child, l.birth, l.epoch = rec_pid, rec_birth, rec_epoch
	if !d1h_request(l, .Stat, `{"op":"stat"}`) {
		if !rec || !d1h_child_alive(rec_pid, rec_birth) do return false
		// The process runs but its socket is gone (its folder was deleted): show what it writes.
		l.no_input_stream = true
		if cols, rows, ok := d1h_tty_size(rec_pid); ok {
			l.seeded = l.seeded && cols == t.ts.primary.cols && rows == t.ts.primary.rows
			l.cols, l.rows = cols, rows
		}
		d1h_seed(t)
		d1h_tail_start(t)
	} else {
		l.phase = .Stat
		l.due_ms = dterm_now_ms() + D1_REQ_MAX_MS
	}
	t.ts.reply_sink = &l.replies
	t.ts.pid = -1
	t.ts.exited = false
	t.running, t.exited = true, false
	return true
}

@(private = "file")
d1h_chan_close :: proc(c: ^D1_Chan) {
	if c.fd >= 0 do posix.close(posix.FD(c.fd))
	c.fd = -1
	c.ready = false
	clear(&c.rx)
	clear(&c.tx)
}

@(private = "file")
d1h_close_all :: proc(l: ^D1_Link) {
	d1h_chan_close(&l.out)
	d1h_chan_close(&l.inp)
	for &r in l.reqs do d1h_chan_close(&r)
	if l.kq >= 0 do posix.close(posix.FD(l.kq))
	if l.log_fd >= 0 do posix.close(posix.FD(l.log_fd))
	l.kq, l.log_fd = -1, -1
	clear(&l.pend)
	l.pend_kind = 0
}

// Lets go of the holder; the session keeps running there.
d1h_free :: proc(t: ^Dterm) {
	l := t.d1
	if l == nil do return
	d1h_close_all(l)
	delete(l.out.rx); delete(l.out.tx)
	delete(l.inp.rx); delete(l.inp.tx)
	for &r in l.reqs {delete(r.rx); delete(r.tx)}
	delete(l.pend)
	delete(l.replies)
	delete(l.sid)
	delete(l.dir)
	free(l)
	t.d1 = nil
	t.d1_off = 0
	if t.ts != nil do t.ts.reply_sink = nil
}

// The row was closed: end the session, as closing any terminal does. The holder answers once the
// processes are gone; the reply is drained by d1h_poll_closing.
g_d1h_closing: [dynamic]D1_Chan

d1h_kill :: proc(t: ^Dterm) {
	l := t.d1
	if l == nil do return
	fd, _ := d1h_connect(d1h_sock_path(l.dir, l.sid))
	if fd >= 0 {
		line := "{\"op\":\"kill-tree\"}\n"
		_ = diri_fd_write_all(fd, raw_data(line), i32(len(line)))
		append(&g_d1h_closing, D1_Chan{fd = fd, at = dterm_now_ms()})
	} else if l.child > 1 && d1h_child_alive(l.child, l.birth) {
		_ = posix.kill(-posix.pid_t(l.child), .SIGHUP) // no socket to ask: hang up its group
	}
	d1h_free(t)
}

// The pid a Dterm's program runs as, wherever its PTY is.
dterm_child_pid :: proc(t: ^Dterm) -> i32 {
	if t == nil do return -1
	if t.d1 != nil do return t.d1.child
	return t.ts != nil ? t.ts.pid : -1
}

// ── Requests ────────────────────────────────────────────────────────────────

@(private = "file")
d1h_request :: proc(l: ^D1_Link, kind: D1_Req, line: string) -> bool {
	r := &l.reqs[kind]
	if r.fd >= 0 do return true // one at a time; the running one answers soon
	fd, _ := d1h_connect(d1h_sock_path(l.dir, l.sid))
	if fd < 0 do return false
	r.fd = fd
	r.at = dterm_now_ms()
	append(&r.tx, line)
	append(&r.tx, '\n')
	d1h_chan_flush(r)
	return true
}

@(private = "file")
d1h_chan_flush :: proc(c: ^D1_Chan) -> bool {
	n := 0
	for n < len(c.tx) {
		w := posix.write(posix.FD(c.fd), raw_data(c.tx[n:]), uint(len(c.tx)) - uint(n))
		if w > 0 {
			n += int(w)
			continue
		}
		e := posix.errno()
		if e == .EINTR do continue
		if e != .EAGAIN && e != .EWOULDBLOCK do return false
		break
	}
	if n > 0 do remove_range(&c.tx, 0, n)
	return true
}

// Reads what's there. False = the other side closed (bytes read before that are in rx).
@(private = "file")
d1h_chan_read :: proc(c: ^D1_Chan, buf: []u8, max_bytes := 1 << 20) -> bool {
	got := 0
	for got < max_bytes {
		n := diri_fd_read_nonblock(c.fd, raw_data(buf), i32(len(buf)))
		if n == 0 do return true
		if n < 0 do return false
		append(&c.rx, ..buf[:n])
		got += int(n)
	}
	return true
}

@(private = "file")
d1h_take_line :: proc(c: ^D1_Chan) -> (o: json.Object, ok: bool) {
	nl := strings.index_byte(string(c.rx[:]), '\n')
	if nl < 0 do return nil, false
	line := strings.clone(string(c.rx[:nl]), context.temp_allocator)
	remove_range(&c.rx, 0, nl + 1)
	v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if err == .None do o, _ = v.(json.Object)
	return o, true
}

// ── The log ─────────────────────────────────────────────────────────────────

D1_Log :: struct {
	fd:   posix.FD,
	base: u64, // offset of the first byte kept
	tail: u64, // offset after the last one
}

d1h_log_open :: proc(path: string) -> (g: D1_Log, ok: bool) {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CLOEXEC, .NOFOLLOW})
	if fd < 0 do return
	h: [D1_LOG_HEADER]u8
	if posix.pread(fd, &h[0], len(h), 0) != len(h) || d1h_be32(h[:]) != D1_LOG_MAGIC {
		posix.close(fd)
		return
	}
	g.fd = fd
	g.base = d1h_be64(h[8:])
	size := posix.lseek(fd, 0, .END)
	g.tail = g.base + u64(max(i64(size) - D1_LOG_HEADER, 0))
	return g, true
}

d1h_log_read :: proc(g: ^D1_Log, from: u64, out: []u8) -> int {
	if from < g.base || from >= g.tail do return 0
	n := 0
	for n < len(out) {
		r := posix.pread(g.fd, raw_data(out[n:]), uint(len(out)) - uint(n), posix.off_t(from - g.base + D1_LOG_HEADER + u64(n)))
		if r <= 0 do break
		n += int(r)
	}
	return n
}

d1h_be32 :: proc(b: []u8) -> u32 {return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])}
d1h_be64 :: proc(b: []u8) -> u64 {return u64(d1h_be32(b)) << 32 | u64(d1h_be32(b[4:]))}

// Where parsing may start in the newest `data` of a log that goes further back: the first place
// the program redrew the screen (ESC c, CSI 2 J), else the first line start.
d1h_replay_start :: proc(data: []u8) -> int {
	for i := 0; i + 1 < len(data); i += 1 {
		if data[i] != 0x1b do continue
		if data[i + 1] == 'c' do return i
		if i + 3 < len(data) && data[i + 1] == '[' && data[i + 2] == '2' && data[i + 3] == 'J' do return i
	}
	for b, i in data do if b == '\n' do return i + 1
	return 0
}

// Fills the screen from the log: the newest D1_REPLAY_MAX of this run, or only what came after a
// saved screen. Leaves l.off at the end of what it read.
@(private = "file")
d1h_seed :: proc(t: ^Dterm) {
	l := t.d1
	g, ok := d1h_log_open(d1h_log_path(l.dir, l.sid))
	if !ok do return // the live stream still shows everything from now on
	defer posix.close(g.fd)
	resumes := l.seeded && l.off >= max(g.base, l.epoch) && l.off <= g.tail && g.tail - l.off <= D1_REPLAY_MAX
	start := l.off
	if !resumes {
		d1h_blank(t)
		start = max(g.base, min(l.epoch, g.tail))
		if g.tail - start > D1_REPLAY_MAX do start = g.tail - D1_REPLAY_MAX
	}
	if n := int(g.tail - start); n > 0 {
		data := make([]u8, n, runtime.heap_allocator())
		defer delete(data, runtime.heap_allocator())
		n = d1h_log_read(&g, start, data)
		skip := 0
		if !resumes && start > max(l.epoch, 0) && start > 0 do skip = d1h_replay_start(data[:n])
		d1h_parse(t, data[skip:n], true)
		if i := strings.index(string(data[skip:n]), D1_EXIT_MARK); i >= 0 do n = skip + i // it just ended: d1h_drain_log reads the record
		start += u64(n)
	}
	l.off = start
	l.seeded = true
	t.d1_off = l.off
	dt_note_output(t)
}

// An empty terminal of the PTY's size, as the session's program first saw it.
@(private = "file")
d1h_blank :: proc(t: ^Dterm) {
	old := t.ts
	ts := term_session_create(max(t.d1.cols, 10), max(t.d1.rows, 4), old.dark_mode_hint)
	ts.headless = true
	ts.launch_agent, ts.agent_kind = old.launch_agent, old.agent_kind
	ts.launch_cwd_buf, ts.launch_cwd_len = old.launch_cwd_buf, old.launch_cwd_len
	ts.reply_sink = &t.d1.replies
	term_session_destroy(old)
	t.ts = ts
	t.d1.tail_len = 0
	t.d1.quit = false
}

@(private = "file")
d1h_set_grid :: proc(t: ^Dterm, cols, rows: int) {
	if cols < 10 || rows < 4 || cols > 1000 || rows > 1000 do return
	if cols == t.ts.primary.cols && rows == t.ts.primary.rows do return
	t.ts.headless_resize = true
	term_session_resize(t.ts, cols, rows)
	t.ts.headless_resize = false
	p := dterm_u16_pair(cols, rows)
	dt_send(t, .Resize_Ack, p[:])
}

// ── Output ──────────────────────────────────────────────────────────────────

// Parses output into the daemon's copy. `old` = it was printed before now: its queries were
// answered long ago.
@(private = "file")
d1h_parse :: proc(t: ^Dterm, data: []u8, old: bool) {
	if len(data) == 0 do return
	l := t.d1
	body := data
	// The exit record the holder adds to the log is not output.
	if i := strings.index(string(data), D1_EXIT_MARK); i >= 0 do body = data[:i]
	was := l.quit
	if d1h_saw_agent_quit(l, body) do l.quit = true
	term_feed(t.ts, body, 0)
	if len(l.replies) > 0 {
		if !old && !d1h_engine_alive(l.dir) do append(&t.tin, ..l.replies[:])
		clear(&l.replies)
	}
	if l.quit && (!was || t.agent != .Shell) do d1h_agent_quit(t)
}

// 1.0 wraps an agent so that quitting it lands in a login shell, and prints this first.
@(private = "file")
d1h_saw_agent_quit :: proc(l: ^D1_Link, data: []u8) -> bool {
	hit := strings.contains(string(data), D1_AGENT_MARK)
	if !hit && l.tail_len > 0 {
		j: [64]u8
		n := copy(j[:], l.tail[:l.tail_len])
		n += copy(j[n:], data[:min(len(data), len(D1_AGENT_MARK))])
		hit = strings.contains(string(j[:n]), D1_AGENT_MARK)
	}
	keep := len(D1_AGENT_MARK) - 1
	if len(data) >= keep {
		l.tail_len = copy(l.tail[:], data[len(data) - keep:])
	} else {
		drop := max(0, l.tail_len + len(data) - keep)
		copy(l.tail[:], l.tail[drop:l.tail_len])
		l.tail_len -= drop
		l.tail_len += copy(l.tail[l.tail_len:], data)
	}
	return hit
}

// The tab is a shell from now on, as when an agent quits in a terminal of this app.
@(private = "file")
d1h_agent_quit :: proc(t: ^Dterm) {
	t.agent = .Shell
	t.ts.launch_agent, t.ts.agent_kind = .Shell, .Shell
	delete(t.resume)
	t.resume = ""
	g_dterm.index_dirty = true
	dt_send(t, .Info, transmute([]u8)string(`{"agent":"Shell"}`))
}

// Live output: to the app as it came, to the daemon's copy, and on to the next offset.
@(private = "file")
d1h_output :: proc(t: ^Dterm, at: u64, payload: []u8) {
	l := t.d1
	p := payload
	end := at + u64(len(payload))
	if at < l.off {
		skip := l.off - at
		if skip >= u64(len(p)) do return
		p = p[int(skip):]
	}
	if i := strings.index(string(p), D1_EXIT_MARK); i >= 0 {
		end -= u64(len(p) - i) // d1h_drain_log reads the record
		p = p[:i]
	}
	if len(p) == 0 do return
	if t.conn >= 0 && !t.lagging && len(p) > 0 {
		if len(t.tx) - t.tx_pos > DTERM_TX_MAX {
			dt_tx_cut(t)
			t.lagging = true
		} else {
			dt_send(t, .Data, p)
		}
	}
	d1h_parse(t, p, false)
	l.off = end
	t.d1_off = l.off
	dt_note_output(t)
	if t.fg_due_ms == 0 do t.fg_due_ms = dterm_now_ms() + DTERM_FG_DEBOUNCE_MS
}

// Output that is only in the log: between `off` and `to` (0 = all of it). Returns the exit record
// when it is there.
@(private = "file")
d1h_drain_log :: proc(t: ^Dterm, to: u64 = 0) -> (reason: string, code: i32, found: bool) {
	l := t.d1
	g, ok := d1h_log_open(d1h_log_path(l.dir, l.sid))
	if !ok do return
	defer posix.close(g.fd)
	if g.tail > l.off && (l.off < g.base || g.tail - l.off > D1_REPLAY_MAX) && to == 0 {
		// Cut off below us, or too much to catch up on: the screen as it is now.
		d1h_seed(t)
		dt_send_snapshot(t)
		// The seed skipped the exit record: look for it in the last bytes.
		end: [1024]u8
		from := max(g.base, l.epoch, g.tail > len(end) ? g.tail - len(end) : 0)
		n := d1h_log_read(&g, from, end[:])
		return d1h_exit_record(end[:n])
	}
	last := to > 0 ? min(to, g.tail) : g.tail
	buf := make([]u8, 256 * 1024, context.temp_allocator)
	for l.off < last {
		buf := buf[:min(int(last - l.off), len(buf))]
		at := l.off
		n := d1h_log_read(&g, at, buf)
		if n <= 0 do break
		if at + u64(n) < last do n -= 32 // the exit record is never cut in two
		if i := strings.index(string(buf[:n]), D1_EXIT_MARK); i >= 0 {
			d1h_output(t, at, buf[:i])
			rest: [1024]u8
			m := d1h_log_read(&g, at + u64(i), rest[:])
			reason, code, found = d1h_exit_record(rest[:m])
			if found do return
			l.off = at + u64(i) // still being written
			return
		}
		d1h_output(t, at, buf[:n])
	}
	return
}

// ESC ] 777 ; dirijor-exit= base64({"reason","code"|"signal"}) BEL
d1h_exit_record :: proc(data: []u8) -> (reason: string, code: i32, found: bool) {
	i := strings.last_index(string(data), D1_EXIT_MARK)
	if i < 0 do return
	body := string(data[i + len(D1_EXIT_MARK):])
	e := strings.index_byte(body, 0x07)
	if e < 0 do return
	raw, derr := base64.decode(body[:e], allocator = context.temp_allocator)
	if derr != nil do return
	v, err := json.parse(raw, allocator = context.temp_allocator)
	if err != .None do return
	o, is_o := v.(json.Object)
	if !is_o do return
	reason = json_obj_str(o, "reason", "")
	code = i32(json_obj_i64(o, "code", 0))
	if reason != "exited" do code = 128 + i32(json_obj_i64(o, "signal", 0))
	return reason, code, true
}

// ── Following the log ───────────────────────────────────────────────────────

@(private = "file")
d1h_tail_start :: proc(t: ^Dterm) {
	l := t.d1
	l.phase = .Tail
	l.due_ms = 0
	if l.kq < 0 {
		kq, err := kqueue.kqueue()
		if err != .NONE {
			l.due_ms = dterm_now_ms() + 1_000
			return
		}
		l.kq = i32(kq)
		diri_fd_set_cloexec(l.kq, 1)
	}
	if l.child > 0 {
		ev := kqueue.KEvent{ident = uintptr(l.child), filter = .Proc, flags = {.Add, .One_Shot}}
		ev.fflags.fproc = {.Exit}
		evs := [1]kqueue.KEvent{ev}
		_, _ = kqueue.kevent(posix.FD(l.kq), evs[:], nil, nil)
	}
	d1h_watch_log(l)
	if l.child > 0 && !d1h_child_alive(l.child, l.birth) do d1h_lost(t) // it ended before the watch
}

@(private = "file")
d1h_watch_log :: proc(l: ^D1_Link) {
	if l.log_fd >= 0 do posix.close(posix.FD(l.log_fd))
	l.log_fd = -1
	fd := posix.open(strings.clone_to_cstring(d1h_log_path(l.dir, l.sid), context.temp_allocator), {.CLOEXEC})
	if fd < 0 do return
	l.log_fd = i32(fd)
	ev := kqueue.KEvent{ident = uintptr(fd), filter = .VNode, flags = {.Add, .Clear}}
	ev.fflags.vnode = {.Write, .Extend, .Delete, .Rename}
	evs := [1]kqueue.KEvent{ev}
	_, _ = kqueue.kevent(posix.FD(l.kq), evs[:], nil, nil)
}

@(private = "file")
d1h_tail_ready :: proc(t: ^Dterm) {
	l := t.d1
	evs: [8]kqueue.KEvent
	zero := posix.timespec{}
	n, _ := kqueue.kevent(posix.FD(l.kq), nil, evs[:], &zero)
	if n <= 0 do return
	ended := false
	for ev in evs[:n] {
		if ev.filter == .Proc do ended = true
		if ev.filter == .VNode && (.Delete in ev.fflags.vnode || .Rename in ev.fflags.vnode) do d1h_watch_log(l) // rewritten to a smaller file
	}
	_, _, found := d1h_drain_log(t)
	if t.d1 == nil do return
	if ended || found do d1h_lost(t)
}

// ── Input ───────────────────────────────────────────────────────────────────

// Moves t.tin and the wanted size to the PTY, one frame at a time: the holder acknowledges each,
// and a frame it took only part of is continued, never sent twice.
d1h_flush_input :: proc(t: ^Dterm) {
	l := t.d1
	if l.phase != .Live && l.phase != .Tail {
		return
	}
	if l.pend_kind != 0 || (len(t.tin) == 0 && !l.size_due) do return
	if l.no_input_stream && l.phase == .Tail && l.reqs[.Stat].fd < 0 && !os.exists(d1h_sock_path(l.dir, l.sid)) {
		clear(&t.tin) // no way in
		l.size_due = false
		return
	}
	if len(t.tin) > 0 {
		if _, stopped, ok := d1h_pid_birth(l.child); ok && stopped do _ = d1h_request(l, .Signal, fmt.tprintf(`{{"op":"signal","sig":%d}}`, D1_SIGCONT))
	}
	if l.size_due && l.by_engine == 0 {
		// While 1.0's Engine runs it lays out its own copy for 1.0's window: it must be the one to
		// resize, or that window is garbled until someone resizes it.
		if fd, _ := d1h_connect(fmt.tprintf("%s/daemon.sock", l.dir)); fd >= 0 {
			r := &l.reqs[.Resize]
			d1h_chan_close(r)
			r.fd, r.at = fd, dterm_now_ms()
			append(&r.tx, fmt.tprintf("{{\"id\":1,\"method\":\"session.resize\",\"params\":{{\"sessionID\":\"%s\",\"cols\":%d,\"rows\":%d}}}}\n", l.sid, l.want_c, l.want_r))
			_ = d1h_chan_flush(r)
			l.size_due = false
			l.pend_kind = 2
			l.by_engine = 1
			return
		}
	}
	if l.no_input_stream {
		if l.size_due {
			if d1h_request(l, .Resize, fmt.tprintf(`{{"op":"resize","cols":%d,"rows":%d}}`, l.want_c, l.want_r)) {
				l.size_due = false
				l.pend_kind = 2
			}
			return
		}
		n := min(len(t.tin), D1_INPUT_MAX)
		b64 := base64.encode(t.tin[:n], allocator = context.temp_allocator)
		if !d1h_request(l, .Write, fmt.tprintf(`{{"op":"write","data":"%s"}}`, b64)) do return
		append(&l.pend, ..t.tin[:n])
		remove_range(&t.tin, 0, n)
		l.pend_kind = 1
		return
	}
	if l.inp.fd < 0 {
		fd, _ := d1h_connect(d1h_sock_path(l.dir, l.sid))
		if fd < 0 do return // the output side notices a holder that is gone
		l.inp.fd = fd
		l.inp.at = dterm_now_ms()
		append(&l.inp.tx, "{\"op\":\"stream\",\"streamVersion\":1}\n")
		_ = d1h_chan_flush(&l.inp)
		return
	}
	if !l.inp.ready do return
	if l.size_due {
		l.size_due = false
		l.by_engine = 0
		l.pend_kind = 2
		cc, rr := u16(l.want_c), u16(l.want_r)
		append(&l.inp.tx, 2, 0, 0, 0, 4, u8(cc >> 8), u8(cc), u8(rr >> 8), u8(rr))
	} else {
		n := min(len(t.tin), D1_INPUT_MAX)
		append(&l.inp.tx, 1, u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n))
		append(&l.inp.tx, ..t.tin[:n])
		append(&l.pend, ..t.tin[:n])
		remove_range(&t.tin, 0, n)
		l.pend_kind = 1
	}
	_ = d1h_chan_flush(&l.inp)
}

@(private = "file")
d1h_input_ready :: proc(t: ^Dterm, buf: []u8) {
	l := t.d1
	c := &l.inp
	if c.fd < 0 do return
	open := d1h_chan_flush(c) && d1h_chan_read(c, buf)
	if !c.ready {
		if o, ok := d1h_take_line(c); ok {
			if json_obj_bool(o, "ok", false) {
				c.ready = true
			} else {
				d1h_chan_close(c)
				l.no_input_stream = true // an older holder: one request per write
			}
			d1h_flush_input(t)
			return
		}
	}
	for c.ready && l.pend_kind != 0 && len(c.rx) > 0 {
		switch c.rx[0] {
		case 2:
			if len(c.rx) < 9 do return
			wrote := clamp(int(d1h_be64(c.rx[1:9])), 0, len(l.pend))
			remove_range(&c.rx, 0, 9)
			if l.pend_kind == 1 do inject_at(&t.tin, 0, ..l.pend[wrote:])
		case 0:
			remove_range(&c.rx, 0, 1)
		case:
			open = false
			clear(&c.rx)
		}
		clear(&l.pend)
		l.pend_kind = 0
	}
	if !open {
		// What wasn't acknowledged may have arrived: sending it again could type it twice.
		d1h_chan_close(c)
		clear(&l.pend)
		l.pend_kind = 0
	}
	d1h_flush_input(t)
}

// ── Size ────────────────────────────────────────────────────────────────────

// The pane asks for a size. 1.0's app may show the same terminal at another size: this pane sets
// the size when it is the one in use, or when 1.0's app isn't running. Otherwise it shows the
// terminal at the size it has.
d1h_resize :: proc(t: ^Dterm, cols, rows: int) {
	l := t.d1
	if cols >= 10 && rows >= 4 && cols <= 1000 && rows <= 1000 do l.want_c, l.want_r = cols, rows
	if !d1h_apply_size(t) {
		p := dterm_u16_pair(t.ts.primary.cols, t.ts.primary.rows)
		dt_send(t, .Resize_Ack, p[:])
	}
}

@(private = "file")
d1h_apply_size :: proc(t: ^Dterm) -> bool {
	l := t.d1
	if l.want_c == 0 || l.phase == .Stat || l.phase == .Lost || l.phase == .Wait do return false
	if l.want_c == l.cols && l.want_r == l.rows do return false
	if !l.owns && d1h_app_running(l) do return false
	if l.phase == .Tail && !os.exists(d1h_sock_path(l.dir, l.sid)) do return false
	l.cols, l.rows = l.want_c, l.want_r
	l.size_due = true
	d1h_set_grid(t, l.cols, l.rows)
	d1h_flush_input(t)
	return true
}

// This pane has the keyboard (typed into, or focused).
d1h_focus :: proc(t: ^Dterm, on: bool) {
	t.d1.owns = on
	if on do _ = d1h_apply_size(t)
}

// 1.0's app came or went (the takeover's watch, another thread).
d1h_poke :: proc() {
	sync.atomic_store(&g_d1_poke, true)
	if g_dterm.started do dt_wake()
}

// ── Loop hooks (dterm_daemon.odin) ──────────────────────────────────────────

d1h_poll_add :: proc(t: ^Dterm, pfds: ^[dynamic]posix.pollfd) {
	l := t.d1
	add :: proc(pfds: ^[dynamic]posix.pollfd, c: ^D1_Chan) {
		if c.fd < 0 do return
		ev: posix.Poll_Event = {.IN}
		if len(c.tx) > 0 do ev += {.OUT}
		append(pfds, posix.pollfd{fd = posix.FD(c.fd), events = ev})
	}
	add(pfds, &l.out)
	add(pfds, &l.inp)
	for &r in l.reqs do add(pfds, &r)
	if l.kq >= 0 do append(pfds, posix.pollfd{fd = posix.FD(l.kq), events = {.IN}})
}

// When the loop must look again without an event. 0 = never.
d1h_due :: proc(t: ^Dterm) -> i64 {
	l := t.d1
	due := l.due_ms
	for &r in l.reqs do if r.fd >= 0 && (due == 0 || r.at + D1_REQ_MAX_MS < due) do due = r.at + D1_REQ_MAX_MS
	if l.inp.fd >= 0 && !l.inp.ready && (due == 0 || l.inp.at + D1_REQ_MAX_MS < due) do due = l.inp.at + D1_REQ_MAX_MS
	return due
}

d1h_poll_closing :: proc(pfds: ^[dynamic]posix.pollfd) -> (due: i64) {
	for c in g_d1h_closing {
		append(pfds, posix.pollfd{fd = posix.FD(c.fd), events = {.IN}})
		due = due == 0 ? c.at + 10_000 : min(due, c.at + 10_000)
	}
	return
}

// Once per loop turn, for every terminal that has a link.
d1h_service :: proc(t: ^Dterm, buf: []u8) {
	l := t.d1
	now := dterm_now_ms()
	// replies to one-line requests
	for kind in D1_Req {
		r := &l.reqs[kind]
		if r.fd < 0 do continue
		open := d1h_chan_flush(r) && d1h_chan_read(r, buf)
		if o, ok := d1h_take_line(r); ok {
			d1h_chan_close(r)
			d1h_reply(t, kind, o)
			if t.d1 == nil do return
		} else if !open || now >= r.at + D1_REQ_MAX_MS {
			d1h_chan_close(r)
			d1h_reply(t, kind, nil)
			if t.d1 == nil do return
		}
	}
	if l.inp.fd >= 0 {
		d1h_input_ready(t, buf)
		if l.inp.fd >= 0 && !l.inp.ready && now >= l.inp.at + D1_REQ_MAX_MS do d1h_chan_close(&l.inp)
	}
	if l.out.fd >= 0 do d1h_out_ready(t, buf)
	if t.d1 == nil do return
	if l.kq >= 0 do d1h_tail_ready(t)
	if t.d1 == nil do return
	if l.due_ms > 0 && now >= l.due_ms {
		l.due_ms = 0
		#partial switch l.phase {
		case .Stat: d1h_lost(t) // the holder never answered
		case .Tail: d1h_tail_start(t)
		case .Lost, .Wait: d1h_look_for_end(t)
		}
	}
}

// After the per-terminal pass.
d1h_service_rest :: proc() {
	if sync.atomic_exchange(&g_d1_poke, false) {
		g_d1h_app_at = 0
		for t in g_dterm.terms do if t.d1 != nil do _ = d1h_apply_size(t)
	}
	i := 0
	for i < len(g_d1h_closing) {
		c := &g_d1h_closing[i]
		b: [256]u8
		n := diri_fd_read_nonblock(c.fd, &b[0], len(b))
		if n != 0 || dterm_now_ms() > c.at + 10_000 {
			posix.close(posix.FD(c.fd))
			unordered_remove(&g_d1h_closing, i)
		} else {
			i += 1
		}
	}
}

@(private = "file")
d1h_reply :: proc(t: ^Dterm, kind: D1_Req, o: json.Object) {
	l := t.d1
	ok := json_obj_bool(o, "ok", false)
	switch kind {
	case .Signal:
	case .Resize:
		l.pend_kind = 0
		if l.by_engine == 1 {
			_, took := o["ok"]
			l.by_engine = took ? 0 : -1
			l.size_due |= !took
		} else {
			l.by_engine = 0
		}
		d1h_flush_input(t)
	case .Write:
		if w := json_obj_i64(o, "written", -1); !ok && w >= 0 && int(w) < len(l.pend) do inject_at(&t.tin, 0, ..l.pend[int(w):])
		clear(&l.pend)
		l.pend_kind = 0
		d1h_flush_input(t)
	case .Stat:
		s, _ := o["stat"].(json.Object)
		if !ok || s == nil {
			if l.phase == .Stat do d1h_lost(t)
			return
		}
		d1h_stat(t, s)
	}
}

@(private = "file")
d1h_stat :: proc(t: ^Dterm, s: json.Object) {
	l := t.d1
	child := i32(json_obj_i64(s, "childPID", 0))
	if child > 0 && child != l.child {
		l.child = child
		l.birth = d1h_birth(s)
	} else if l.birth[0] == 0 {
		l.birth = d1h_birth(s)
	}
	l.epoch = max(l.epoch, u64(max(json_obj_i64(s, "epochOffset", 0), 0)))
	l.fg = i32(json_obj_i64(s, "foregroundPID", 0))
	cols, rows := int(json_obj_i64(s, "cols", 0)), int(json_obj_i64(s, "rows", 0))
	if l.phase == .Stat {
		l.due_ms = 0
		if !json_obj_bool(s, "alive", true) {
			d1h_lost(t)
			return
		}
		if cols > 0 && rows > 0 do l.cols, l.rows = cols, rows
		if _, stopped, ok := d1h_pid_birth(l.child); ok && stopped do _ = d1h_request(l, .Signal, fmt.tprintf(`{{"op":"signal","sig":%d}}`, D1_SIGCONT))
		if l.cols != t.ts.primary.cols || l.rows != t.ts.primary.rows do l.seeded = false // resized while we were away
		d1h_seed(t)
		l.phase = .Live
		l.tries = 0
		fd, _ := d1h_connect(d1h_sock_path(l.dir, l.sid))
		if fd < 0 {
			d1h_lost(t)
			return
		}
		l.out.fd = fd
		l.out.at = dterm_now_ms()
		append(&l.out.tx, fmt.tprintf("{{\"op\":\"output-stream\",\"streamVersion\":1,\"resumeFrom\":%d}}\n", l.off))
		_ = d1h_chan_flush(&l.out)
		dt_send_snapshot(t)
		_ = d1h_apply_size(t)
		d1h_flush_input(t)
		dt_fg_report(t, l.fg)
		return
	}
	if cols > 0 && rows > 0 && (cols != l.cols || rows != l.rows) && !l.size_due && l.pend_kind != 2 {
		// Resized by 1.0. What was parsed since is laid out for the old size: parse it again.
		l.cols, l.rows = cols, rows
		l.owns = false
		l.seeded = false
		d1h_seed(t)
		dt_send_snapshot(t)
		_ = d1h_apply_size(t)
	}
	dt_fg_report(t, l.fg)
}

// The foreground program: asks the holder (dt_fg_check's timer).
d1h_fg_check :: proc(t: ^Dterm) {
	l := t.d1
	if l.phase == .Live || (l.phase == .Tail && !l.no_input_stream) {
		_ = d1h_request(l, .Stat, `{"op":"stat"}`)
	} else if l.phase == .Tail {
		dt_fg_report(t, l.child)
	}
}

@(private = "file")
d1h_out_ready :: proc(t: ^Dterm, buf: []u8) {
	l := t.d1
	c := &l.out
	open := d1h_chan_flush(c) && d1h_chan_read(c, buf, DTERM_READ_BUDGET)
	if !c.ready {
		o, ok := d1h_take_line(c)
		if !ok {
			if !open do d1h_lost(t)
			return
		}
		if !json_obj_bool(o, "ok", false) {
			// A holder from before output streams: follow its log.
			d1h_chan_close(c)
			d1h_tail_start(t)
			if t.d1 != nil do _, _, _ = d1h_drain_log(t)
			return
		}
		c.ready = true
		if at := u64(max(json_obj_i64(o, "startOffset", 0), 0)); at > l.off {
			_, _, _ = d1h_drain_log(t, at) // it starts at the live end: what's between is in the log
			l.off = max(l.off, at)
		}
	}
	at := 0
	for len(c.rx) - at >= D1_FRAME_HEADER {
		h := c.rx[at:]
		off := d1h_be64(h)
		n := int(d1h_be32(h[8:]))
		if n > D1_FRAME_MAX {
			open = false
			at = len(c.rx)
			break
		}
		if len(h) < D1_FRAME_HEADER + n do break
		d1h_output(t, off, h[D1_FRAME_HEADER:D1_FRAME_HEADER + n])
		at += D1_FRAME_HEADER + n
	}
	if at > 0 do remove_range(&c.rx, 0, at)
	if !open do d1h_lost(t)
}

// ── The end ─────────────────────────────────────────────────────────────────

@(private = "file")
d1h_lost :: proc(t: ^Dterm) {
	l := t.d1
	d1h_close_all(l)
	l.phase = .Lost
	l.give_up = dterm_now_ms() + D1_MARKER_MS
	d1h_look_for_end(t)
}

@(private = "file")
d1h_look_for_end :: proc(t: ^Dterm) {
	l := t.d1
	now := dterm_now_ms()
	if l.phase == .Wait {
		if d1h_comes_back(t, now >= l.give_up) do return
		if now < l.give_up {
			l.due_ms = now + 100
			return
		}
		d1h_resume_here(t)
		return
	}
	reason, code, found := d1h_drain_log(t)
	if !found {
		if d1h_child_alive(l.child, l.birth) {
			// Only the connection went away. Look again soon, then less and less often.
			if l.tries > 0 || now >= l.give_up {
				if d1h_open(t) do return
			}
			l.tries = min(l.tries + 1, 6)
			l.due_ms = now + i64(50 << uint(l.tries))
			return
		}
		if now < l.give_up {
			l.due_ms = now + 50 // the record is written just after the stream closes
			return
		}
	}
	if found && reason == "exited" {
		d1h_exited(t, code)
		return
	}
	// Killed, or it left no record. 1.0 ends and restarts a session under the same id (switching
	// accounts, its own Resume): then the terminal goes on with that one.
	if d1h_engine_alive(l.dir) {
		l.phase = .Wait
		l.give_up = now + D1_RETURN_MS
		l.due_ms = now + 100
		return
	}
	d1h_resume_here(t)
}

@(private = "file")
d1h_comes_back :: proc(t: ^Dterm, last: bool) -> bool {
	l := t.d1
	pid, birth, _, ok := d1h_child_record(l.dir, l.sid)
	if !ok || (pid == l.child && birth == l.birth) || !d1h_child_alive(pid, birth) do return false
	// Its holder writes the record before it listens: wait for the socket while there is time.
	if fd, _ := d1h_connect(d1h_sock_path(l.dir, l.sid)); fd >= 0 {
		posix.close(posix.FD(fd))
	} else if !last {
		return false
	}
	l.seeded = false
	l.quit = false
	return d1h_open(t)
}

// That session ended: this terminal has nothing to do with 1.0 any more.
@(private = "file")
d1h_over :: proc(t: ^Dterm) {
	delete(t.d1_sid)
	t.d1_sid = ""
}

// The program ended by itself. Quitting an agent lands in a login shell, never a dead tab; a
// shell that was exited shows as ended, like this app's own.
@(private = "file")
d1h_exited :: proc(t: ^Dterm, code: i32) {
	was_shell := t.agent == .Shell || t.agent == .Generic
	d1h_free(t)
	d1h_over(t)
	g_dterm.index_dirty = true
	if !was_shell && dt_agent_to_shell(t) do return
	t.running, t.exited, t.exit_code = false, true, code
	t.ts.exited, t.ts.exit_code = true, code
	cc := code
	dt_send(t, .Exit, ([^]u8)(&cc)[:4])
}

// The session was ended from outside: it goes on here, in a terminal of this app, now if someone
// looks at it, else when it is next opened.
@(private = "file")
d1h_resume_here :: proc(t: ^Dterm) {
	want_c, want_r := t.d1.want_c, t.d1.want_r
	d1h_free(t)
	d1h_over(t)
	t.running, t.exited = false, false
	fam_new_process(t) // dterm_family.odin
	delete(t.restore_note)
	t.restore_note = strings.clone("Reopened from Diri 1.0.")
	g_dterm.index_dirty = true
	dt_note_output(t)
	if t.conn < 0 && !phone_watching(t.id) do return
	dt_mark_restored(t)
	if want_c > 0 do d1h_set_grid(t, want_c, want_r)
	cwd := len(t.cwd) > 0 && os.exists(t.cwd) ? t.cwd : t.launch_cwd
	if !dt_spawn(t, cwd) {
		t.exited = true
		t.exit_code = -1
	}
	dt_send_snapshot(t)
	t.fg_due_ms = dterm_now_ms() + DTERM_FG_DEBOUNCE_MS
}

// ── Saved screens ───────────────────────────────────────────────────────────

d1h_snap_append :: proc(t: ^Dterm, buf: ^[dynamic]u8) {
	if t.d1 == nil || !t.d1.seeded do return
	append(buf, D1_SNAP_TRAILER)
	for i in 0 ..< 8 do append(buf, u8(t.d1.off >> uint(i * 8)))
}

// Splits a saved snapshot from the offset behind it (0 = none).
d1h_snap_split :: proc(data: []u8) -> (snap: []u8, off: u64) {
	n := len(data) - len(D1_SNAP_TRAILER) - 8
	if n <= 0 || string(data[n:n + len(D1_SNAP_TRAILER)]) != D1_SNAP_TRAILER do return data, 0
	for i in 0 ..< 8 do off |= u64(data[n + len(D1_SNAP_TRAILER) + i]) << uint(i * 8)
	return data[:n], off
}
