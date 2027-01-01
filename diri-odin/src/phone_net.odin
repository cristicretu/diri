package diri

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/kqueue"
import "../sysport/posix"
import "core:thread"
import "core:time"

// The phone gateway: the API the Diri iPhone app speaks, served by the daemon so it works with the
// app quit and through daemon upgrades. Same port, same files and same rules as Diri 1.0's.
//
// Threads. One supervisor owns the listening socket: it waits for Tailscale's address, for Diri 1.0
// to let go of the port, and for phones, asleep in poll() until something happens. Each connection
// has a thread of its own (at most PHONE_CONNS_MAX) that parses, waits and writes with timeouts, so
// a slow or hostile phone only ever holds up itself. State stays with its owners: a request that
// needs the daemon's threads or a terminal runs a short procedure there (phone_on_main,
// phone_on_term) and copies what it needs.
//
// A custom address is for a phone that gets here another way: a VPN app or a proxy that carries
// connections to this Mac's loopback. The gateway then listens on 127.0.0.1 and nowhere else, never
// looks for Tailscale, and the pairing link names the address the person gave.
//
// Off means no socket, no thread and no file read. On and idle means every thread is asleep.

PHONE_PORT       :: 7380 // 1.0's, so paired links keep working
PHONE_CONNS_MAX  :: 64
PHONE_PER_PEER   :: 40
PHONE_IDLE_MS    :: 90_000
PHONE_HEAD_MS    :: 10_000
PHONE_BEAT_MS    :: 15_000 // SSE keep-alive comment, and how often a stream re-checks it is still allowed
PHONE_SEND_MS    :: 20_000
PHONE_LEDGER_MAX :: 512

Phone_State :: enum u8 {
	Off,
	Starting,
	No_Tailscale, // no Tailscale address on this Mac yet
	Signed_Out,   // Tailscale is installed but not running or not signed in
	Port_Busy,    // Diri 1.0 (or something else) still serves the port
	On,
	Failed,
}

Phone_Conn :: struct {
	fd:     i32,
	ip:     u32,
	device: string, // heap; tailnet mode: who this is, for revocation
	authed: bool,
}

Phone_Call :: struct {
	fn:     proc(d: ^Daemon, p: rawptr),
	p:      rawptr,
	done:   sync.Sema,
	failed: bool,
}

Phone_Sub_Kind :: enum u8 {
	Term,
	Chat,
	Events,
}

// A stream waiting for news. `dirty` is what the owners set; the pipe wakes the connection thread.
Phone_Sub :: struct {
	kind:    Phone_Sub_Kind,
	id:      string,
	r, w:    i32,
	dirty:   bool,
	turns:   [dynamic]Phone_Turn, // Events: finished turns not sent yet (under subs_mu)
	missed:  bool,
	pages:   bool, // Term: this phone opens the pages a program asks for (under subs_mu; phone_login.odin)
}

Phone_Turn :: struct {
	id:   string, // heap
	turn: int,
}

Phone_Service :: struct {
	started:   bool,
	stopping:  bool, // atomic; also the cancel flag for anything that waits
	tailnet:   bool, // atomic: identify devices with Tailscale instead of the token
	custom:    bool, // listens on loopback for a custom address; fixed from start to stop
	sup:       ^thread.Thread,
	wake_r, wake_w: i32, // supervisor
	main_r, main_w: i32, // daemon loop
	state:     Phone_State, // atomic
	addr:      u32,         // atomic
	port:      i32,         // atomic
	conns_mu:  sync.Mutex,
	conns:     [dynamic]^Phone_Conn,
	calls_mu:  sync.Mutex,
	main_q:    [dynamic]^Phone_Call,
	term_q:    [dynamic]^Phone_Call,
	closed_q:  bool, // calls fail at once: the service is stopping
	subs_mu:   sync.Mutex,
	subs:      [dynamic]^Phone_Sub,
	sub_count: [Phone_Sub_Kind]i32, // atomic
	list_ver:  u64,                 // atomic: the session list may have changed
	auth_gen:  u64,                 // atomic: token or devices changed here
	ledger_mu: sync.Mutex,
	ledger:    [dynamic]string, // "session/batch" keys already written, oldest first
	caff_pid:  i32,
	seq:       u64, // atomic
	watch:     bool, // atomic: an app file changed; the supervisor noticed
	paired:    bool, // atomic: a phone used a pairing code
	used_day:  i64,  // atomic: UTC day a paired phone last asked for something
}

g_phone: Phone_Service

// The switches this Mac remembers (the token and devices are 1.0's files). Main loop only.
Phone_Config :: struct {
	loaded:     bool,
	enabled:    bool,
	tailnet:    bool,
	read_aloud: bool,
	address:    string, // heap; what the iPhone connects to, as phone_address_parse gives it. "" = this Mac's Tailscale address
	path:       string,
}
g_phone_cfg: Phone_Config

// Whether devices are told apart by Tailscale. Not with a custom address, whatever the switch says.
phone_cfg_tailnet :: proc() -> bool {
	return g_phone_cfg.tailnet && len(g_phone_cfg.address) == 0
}

// The address an iPhone connects to, as typed: a name or IPv4 address with an optional port, or the
// http(s) link of one. Gives back "host:port", or "https://host[:port]" for an https one. Refuses
// anything that isn't just an address, and ones that on an iPhone mean the iPhone itself.
phone_address_parse :: proc(typed: string, allocator := context.temp_allocator) -> (addr: string, ok: bool) {
	s := strings.trim_space(typed)
	https := false
	if i := strings.index(s, "://"); i >= 0 {
		https = strings.equal_fold(s[:i], "https")
		if !https && !strings.equal_fold(s[:i], "http") do return "", false
		s = s[i + 3:]
	}
	s = strings.trim_suffix(s, "/")
	port := https ? 443 : PHONE_PORT
	if i := strings.index_byte(s, ':'); i >= 0 {
		port = phone_parse_uint(s[i + 1:], 65535) or_return
		if port == 0 do return "", false
		s = s[:i]
	}
	if len(s) == 0 || len(s) > 253 do return "", false
	host := strings.to_lower(s, context.temp_allocator)
	rest, last := host, ""
	for label in strings.split_iterator(&rest, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label) - 1] == '-' do return "", false
		for c in transmute([]u8)label do if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') do return "", false
		last = label
	}
	if strings.has_suffix(host, ".") || last == "localhost" do return "", false
	if last[0] >= '0' && last[0] <= '9' { // no name ends in a number: an IPv4 address, or a mistyped one
		ip := phone_parse_ipv4(host) or_return
		if ip >> 24 == 127 || ip == 0 do return "", false
	}
	if https do return port == 443 ? fmt.aprintf("https://%s", host, allocator = allocator) : fmt.aprintf("https://%s:%d", host, port, allocator = allocator), true
	return fmt.aprintf("%s:%d", host, port, allocator = allocator), true
}

// A scratch daemon can serve the API on 127.0.0.1 for tests: DIRI_PHONE_LOOPBACK=<port>. Loopback
// only (phone_posix.c refuses anything else), and then the Tailscale address is never touched.
phone_loopback_port :: proc() -> (int, bool) {
	when ODIN_TEST do return g_phone_test_port, g_phone_test_port >= 0
	v, ok := os.lookup_env("DIRI_PHONE_LOOPBACK", context.temp_allocator)
	if !ok do return 0, false
	return phone_parse_uint(v, 65535)
}
g_phone_test_port := -1

phone_running :: #force_inline proc() -> bool {
	return sync.atomic_load(&g_phone.started)
}

phone_wake_fd :: proc(fd: i32) {
	b := u8(1)
	if fd >= 0 do _ = posix.write(posix.FD(fd), &b, 1)
}

@(private = "file")
make_pipe :: proc() -> (r, w: i32) {
	p: [2]posix.FD
	if posix.pipe(&p) != .OK do return -1, -1
	for f in p do remote_fd_flags(f, true)
	return i32(p[0]), i32(p[1])
}

phone_drain_fd :: proc(fd: i32) {
	b: [64]u8
	for diri_fd_read_nonblock(fd, &b[0], len(b)) > 0 {}
}

// ── Switches ─────────────────────────────────────────────────────────────────

phone_config_load :: proc(state_path: string) {
	c := &g_phone_cfg
	if c.loaded do return
	c.loaded = true
	dir := state_path
	if i := strings.last_index_byte(dir, '/'); i >= 0 do dir = dir[:i]
	c.path = fmt.aprintf("%s/phone.json", dir)
	data, err := os.read_entire_file_from_path(c.path, context.temp_allocator)
	if err == nil {
		if v, perr := json.parse(data, allocator = context.temp_allocator); perr == .None {
			if o, ok := v.(json.Object); ok {
				c.enabled = json_obj_bool(o, "enabled", false)
				c.tailnet = json_obj_bool(o, "tailnet_identity", false)
				c.read_aloud = json_obj_bool(o, "read_aloud", false)
				if a, a_ok := phone_address_parse(json_obj_str(o, "address", "")); a_ok do c.address = strings.clone(a)
				return
			}
		}
	}
	// First run of this build: on when Diri 1.0 had a phone paired. 1.0 keeps no on/off switch (its
	// access ends when it quits), so its token or a paired device is the sign that it was used.
	_, has_token := phone_token_load()
	c.enabled = has_token || len(phone_devices_load()) > 0
	c.tailnet = phone_1_0_tailnet_pref()
}

// 1.0's "Identify devices with Tailscale" (its GUI prefs, then the older copy in the state folder).
phone_1_0_tailnet_pref :: proc() -> bool {
	when ODIN_TEST do if len(g_phone_dir_override) == 0 do return false
	home := os.get_env("HOME", context.temp_allocator)
	paths := [2]string{fmt.tprintf("%s/Library/Application Support/diri/prefs.json", home), fmt.tprintf("%s/prefs.json", phone_auth_dir())}
	for p, i in paths {
		if i == 0 && len(g_phone_dir_override) > 0 do continue
		data, err := os.read_entire_file_from_path(p, context.temp_allocator)
		if err != nil do continue
		v, perr := json.parse(data, allocator = context.temp_allocator)
		if perr != .None do continue
		o := v.(json.Object) or_continue
		if _, has := o["phoneTailnetIdentity"]; has do return json_obj_bool(o, "phoneTailnetIdentity", false)
		if _, has := o["phone_tailnet_identity"]; has do return json_obj_bool(o, "phone_tailnet_identity", false)
	}
	return false
}

phone_config_save :: proc() {
	c := &g_phone_cfg
	if len(c.path) == 0 do return
	s := fmt.tprintf("{{\"version\":1,\"enabled\":%v,\"tailnet_identity\":%v,\"read_aloud\":%v,\"address\":\"%s\"}}\n", c.enabled, c.tailnet, c.read_aloud, c.address)
	_ = diri_atomic_write_file(strings.clone_to_cstring(c.path, context.temp_allocator), raw_data(s), i32(len(s)))
}

// ── Start and stop (daemon loop) ─────────────────────────────────────────────

phone_boot :: proc(d: ^Daemon) {
	if len(d.state_path) == 0 do return
	if _, loop := phone_loopback_port(); loop { // a scratch daemon's tests never reach a real host either
		if v, ok := os.lookup_env("DIRI_PHONE_SSH", context.temp_allocator); ok && len(g_remote_cfg.ssh_path) == 0 do g_remote_cfg.ssh_path = strings.clone(v)
	}
	phone_new_boot(d.state_path[:max(strings.last_index_byte(d.state_path, '/'), 0)]) // phone_new_project.odin
	phone_config_load(d.state_path)
	if g_phone_cfg.enabled do _ = phone_start(d)
	else do phone_awake_end()
}

phone_start :: proc(d: ^Daemon) -> bool {
	s := &g_phone
	if s.started do return true
	if _, loop := phone_loopback_port(); !loop || len(g_phone_dir_override) > 0 do if !phone_token_ensure() do dlog("phone access: couldn't write the pairing token")
	s.wake_r, s.wake_w = make_pipe()
	s.main_r, s.main_w = make_pipe()
	if s.wake_r < 0 || s.main_r < 0 do return false
	diri_phone_raise_nofile(2048)
	// Never repeats, across restarts and upgrades: the phone drops any frame numbered lower than
	// one it has. Stays well under 2^53.
	s.seq = max(s.seq, u64(time.to_unix_nanoseconds(time.now()) / 1_000_000) * 1024)
	s.list_ver = 1
	s.tailnet = phone_cfg_tailnet()
	s.custom = len(g_phone_cfg.address) > 0
	s.state = .Starting
	s.stopping = false
	s.closed_q = false
	sync.atomic_store(&s.started, true)
	s.sup = thread.create(supervisor)
	if s.sup == nil {
		sync.atomic_store(&s.started, false)
		return false
	}
	thread.start(s.sup)
	phone_dterm_wake() // it starts following terminal status
	return true
}

// Ends every connection. Called from the daemon loop, so it answers the calls still queued for it.
phone_stop :: proc() {
	s := &g_phone
	if !s.started do return
	sync.atomic_store(&s.stopping, true)
	phone_wake_fd(s.wake_w)
	phone_fail_calls()
	thread.join(s.sup)
	thread.destroy(s.sup)
	s.sup = nil
	for {
		phone_fail_calls()
		sync.mutex_lock(&s.conns_mu)
		n := len(s.conns)
		for c in s.conns do diri_phone_shutdown(c.fd)
		sync.mutex_unlock(&s.conns_mu)
		if n == 0 do break
		phone_wake_all()
		diri_sleep_ms(2)
	}
	phone_remote_stop_all()
	preview_forget_all()
	phone_login_forget_all()
	phone_chats_reset()
	phone_fronts_reset()
	phone_logs_reset()
	phone_signins_reset()
	phone_sides_reset()
	phone_watch_close()
	phone_files_reset()
	phone_folders_reset()
	phone_mentions_reset()
	phone_awake_end()
	phone_peers_forget()
	sync.atomic_store(&s.started, false)
	phone_dterm_settle()
	for f in ([4]i32{s.wake_r, s.wake_w, s.main_r, s.main_w}) do diri_fd_close(f)
	delete(s.conns)
	delete(s.main_q)
	delete(s.term_q)
	delete(s.subs)
	s.conns, s.main_q, s.term_q, s.subs = nil, nil, nil, nil
	s.state, s.addr, s.port = .Off, 0, 0
	s.wake_r, s.wake_w, s.main_r, s.main_w = -1, -1, -1, -1
}

@(private = "file")
phone_fail_calls :: proc() {
	s := &g_phone
	sync.mutex_lock(&s.calls_mu)
	s.closed_q = true
	for c in s.main_q {
		c.failed = true
		sync.sema_post(&c.done)
	}
	clear(&s.main_q)
	for c in s.term_q {
		c.failed = true
		sync.sema_post(&c.done)
	}
	clear(&s.term_q)
	sync.mutex_unlock(&s.calls_mu)
}

// ── Running something on a state's owner ─────────────────────────────────────

phone_on_main :: proc(p: ^$T, fn: proc(d: ^Daemon, p: ^T)) -> bool {
	return phone_call(&g_phone.main_q, false, cast(rawptr)p, cast(proc(d: ^Daemon, p: rawptr))fn)
}

phone_on_term :: proc(p: ^$T, fn: proc(d: ^Daemon, p: ^T)) -> bool {
	return phone_call(&g_phone.term_q, true, cast(rawptr)p, cast(proc(d: ^Daemon, p: rawptr))fn)
}

phone_call :: proc(q: ^[dynamic]^Phone_Call, term: bool, p: rawptr, fn: proc(d: ^Daemon, p: rawptr)) -> bool {
	c := Phone_Call{fn = fn, p = p}
	sync.mutex_lock(&g_phone.calls_mu)
	if g_phone.closed_q || (term && !g_dterm.started) {
		sync.mutex_unlock(&g_phone.calls_mu)
		return false
	}
	append(q, &c)
	sync.mutex_unlock(&g_phone.calls_mu)
	if term do phone_dterm_wake()
	else do phone_wake_fd(g_phone.main_w)
	sync.sema_wait(&c.done)
	return !c.failed
}

// Runs what is queued, oldest first. `d` is nil on the terminal thread.
phone_run_calls :: proc(q: ^[dynamic]^Phone_Call, d: ^Daemon) {
	for {
		sync.mutex_lock(&g_phone.calls_mu)
		if len(q) == 0 {
			sync.mutex_unlock(&g_phone.calls_mu)
			return
		}
		c := q[0]
		ordered_remove(q, 0)
		sync.mutex_unlock(&g_phone.calls_mu)
		c.fn(d, c.p)
		sync.sema_post(&c.done) // `c` lives on the waiting thread's stack: not touched after this
	}
}

// The daemon loop: its poll descriptor (-1 while off) and what to do after each poll.
phone_daemon_fd :: proc() -> i32 {
	return phone_running() ? g_phone.main_r : -1
}

phone_daemon_tick :: proc(d: ^Daemon) {
	if !phone_running() do return
	phone_drain_fd(g_phone.main_r)
	phone_run_calls(&g_phone.main_q, d)
	phone_awake_tick()
	phone_state_tick(d) // phone_settings.odin
}

// ── News for streams ─────────────────────────────────────────────────────────

phone_sub_open :: proc(sub: ^Phone_Sub, kind: Phone_Sub_Kind, id: string) -> bool {
	sub^ = {kind = kind, id = id}
	sub.r, sub.w = make_pipe()
	if sub.r < 0 do return false
	sync.mutex_lock(&g_phone.subs_mu)
	append(&g_phone.subs, sub)
	sync.mutex_unlock(&g_phone.subs_mu)
	sync.atomic_add(&g_phone.sub_count[kind], 1)
	return true
}

phone_sub_close :: proc(sub: ^Phone_Sub) {
	sync.mutex_lock(&g_phone.subs_mu)
	for x, i in g_phone.subs do if x == sub {
		unordered_remove(&g_phone.subs, i)
		break
	}
	sync.mutex_unlock(&g_phone.subs_mu)
	sync.atomic_sub(&g_phone.sub_count[sub.kind], 1)
	diri_fd_close(sub.r)
	diri_fd_close(sub.w)
	if sub.kind == .Term && strings.has_prefix(sub.id, REMOTE_ID_PREFIX) do phone_remote_poke()
	for t in sub.turns do delete(t.id)
	delete(sub.turns)
}

// Any thread, any rate: one atomic load when nobody listens, one byte per burst when someone does.
phone_notify :: proc(kind: Phone_Sub_Kind, id := "") {
	if sync.atomic_load(&g_phone.sub_count[kind]) == 0 do return
	sync.mutex_lock(&g_phone.subs_mu)
	for sub in g_phone.subs {
		if sub.kind != kind || (len(id) > 0 && sub.id != id) do continue
		if !sync.atomic_exchange(&sub.dirty, true) do phone_wake_fd(sub.w)
	}
	sync.mutex_unlock(&g_phone.subs_mu)
}

// Whether a phone that opens pages has this terminal on screen.
phone_takes_pages :: proc(id: string) -> bool {
	if sync.atomic_load(&g_phone.sub_count[.Term]) == 0 do return false
	sync.mutex_guard(&g_phone.subs_mu)
	for sub in g_phone.subs do if sub.kind == .Term && sub.pages && sub.id == id do return true
	return false
}

phone_sub_takes_pages :: proc(sub: ^Phone_Sub) {
	sync.mutex_guard(&g_phone.subs_mu)
	sub.pages = true
}

phone_list_changed :: proc() {
	if !phone_running() do return
	sync.atomic_add(&g_phone.list_ver, 1)
	phone_notify(.Events)
}

phone_wake_all :: proc() {
	sync.mutex_lock(&g_phone.subs_mu)
	for sub in g_phone.subs do phone_wake_fd(sub.w)
	sync.mutex_unlock(&g_phone.subs_mu)
}

phone_turn_finished :: proc(id: string, turn: int) {
	if sync.atomic_load(&g_phone.sub_count[.Events]) == 0 do return
	sync.mutex_lock(&g_phone.subs_mu)
	for sub in g_phone.subs {
		if sub.kind != .Events do continue
		if len(sub.turns) < 32 do append(&sub.turns, Phone_Turn{strings.clone(id), turn})
		if !sync.atomic_exchange(&sub.dirty, true) do phone_wake_fd(sub.w)
	}
	sync.mutex_unlock(&g_phone.subs_mu)
}

phone_next_seq :: proc() -> u64 {
	return sync.atomic_add(&g_phone.seq, 1) + 1
}

// Every line the daemon tells its apps is also when a phone may need to look again.
phone_on_broadcast :: proc(d: ^Daemon, line: string) {
	if !phone_running() do return
	streamed := strings.has_prefix(line, `{"ev":"delta"`) || strings.has_prefix(line, `{"ev":"replace_text"`)
	phone_notify(.Chat)
	if streamed do return
	phone_fronts_note(d) // phone_chat.odin
	phone_list_changed()
	if strings.has_prefix(line, `{"ev":"done","thread_id":`) {
		v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if err != .None do return
		o, ok := v.(json.Object)
		if !ok do return
		id := json_obj_str(o, "thread_id", "")
		if ti := store_find_thread(&d.state, id); ti >= 0 {
			if d.state.threads[ti].closed_bg do return
			phone_turn_finished(id, phone_turn_number(&d.state.threads[ti]))
		}
	}
}

// ── Input ledger ─────────────────────────────────────────────────────────────
// The phone resends a batch when the reply was lost. A batch already written is acknowledged, not
// typed twice. Recorded by the thread that writes, right with the write, and carried over a daemon
// upgrade.

phone_ledger_has :: proc(key: string) -> bool {
	if len(key) == 0 do return false
	sync.mutex_guard(&g_phone.ledger_mu)
	for k in g_phone.ledger do if k == key do return true
	return false
}

phone_ledger_add :: proc(key: string) {
	if len(key) == 0 do return
	sync.mutex_guard(&g_phone.ledger_mu)
	for k in g_phone.ledger do if k == key do return
	if len(g_phone.ledger) >= PHONE_LEDGER_MAX {
		delete(g_phone.ledger[0])
		ordered_remove(&g_phone.ledger, 0)
	}
	append(&g_phone.ledger, strings.clone(key))
}

phone_handoff_write :: proc(sb: ^strings.Builder) {
	if !phone_running() do return
	sync.mutex_guard(&g_phone.ledger_mu)
	fmt.sbprintf(sb, `,"phone":{{"awake_pid":%d,"seq":%d,"ledger":[`, max(g_phone.caff_pid, 0), sync.atomic_load(&g_phone.seq))
	for k, i in g_phone.ledger {
		if i > 0 do strings.write_byte(sb, ',')
		phone_json_str(sb, k)
	}
	strings.write_byte(sb, ']')
	phone_side_handoff_write(sb) // phone_side.odin
	strings.write_byte(sb, '}')
}

phone_handoff_adopt :: proc(root: json.Object) {
	o, _ := root["phone"].(json.Object)
	g_phone.caff_pid = i32(json_obj_i64(o, "awake_pid", 0)) // still our child after the exec
	g_phone.seq = u64(max(json_obj_i64(o, "seq", 0), 0)) + 1
	arr, _ := o["ledger"].(json.Array)
	for e in arr do if k, ok := e.(json.String); ok && len(k) < 512 do phone_ledger_add(string(k))
	phone_side_handoff_adopt(o)
}

// ── Supervisor ───────────────────────────────────────────────────────────────

@(private = "file")
set_state :: proc(st: Phone_State) {
	if sync.atomic_exchange(&g_phone.state, st) != st do phone_wake_fd(g_phone.main_w)
}

@(private = "file")
supervisor :: proc(_: ^thread.Thread) {
	context = runtime.default_context()
	s := &g_phone
	lfd: i32 = -1
	route := diri_phone_route_socket()
	kq := watch_open()
	defer {
		if lfd >= 0 do diri_fd_close(lfd)
		if route >= 0 do diri_fd_close(route)
		if kq >= 0 do diri_fd_close(kq)
	}
	check := true // look at the address now
	retry_at: i64 // 0 = no timer
	fails := 0
	for !sync.atomic_load(&s.stopping) {
		free_all(context.temp_allocator)
		if check {
			check = false
			wait := rebind(&lfd)
			fails = wait > 0 ? fails + 1 : 0
			retry_at = wait > 0 ? dterm_now_ms() + min(i64(wait) << uint(min(fails - 1, 3)), 60_000) : 0
		}
		pfds: [4]posix.pollfd
		pfds[0] = {fd = posix.FD(s.wake_r), events = {.IN}}
		pfds[1] = {fd = posix.FD(lfd), events = {.IN}} // poll ignores -1
		pfds[2] = {fd = posix.FD(route), events = {.IN}}
		pfds[3] = {fd = posix.FD(kq), events = {.IN}}
		timeout: i32 = retry_at > 0 ? i32(clamp(retry_at - dterm_now_ms(), 0, 60_000)) : -1
		_ = posix.poll(&pfds[0], 4, timeout)
		if sync.atomic_load(&s.stopping) do break
		if pfds[0].revents != {} do phone_drain_fd(s.wake_r)
		if pfds[2].revents != {} && diri_phone_route_drain(route) != 0 {
			diri_sleep_ms(300) // an interface comes up in several messages
			_ = diri_phone_route_drain(route)
			check, fails = true, 0
		}
		if pfds[3].revents != {} && watch_drain(kq) do phone_list_changed()
		if pfds[1].revents != {} do for {
			ip: u32
			fd := diri_phone_accept(lfd, &ip)
			if fd < 0 do break
			admit_conn(fd, ip)
		}
		if retry_at > 0 && dterm_now_ms() >= retry_at do check = true
	}
}

// Binds to Tailscale's address (loopback for a custom one), or keeps the socket it has. Returns ms
// until another look is worth it (0 = only when an address changes).
@(private = "file")
rebind :: proc(lfd: ^i32) -> (retry_ms: int) {
	s := &g_phone
	if port, test := phone_loopback_port(); test || s.custom {
		if lfd^ >= 0 do return 0
		if !test do port = PHONE_PORT
		lfd^ = diri_phone_listen(0x7F000001, i32(port))
		if lfd^ >= 0 {
			sync.atomic_store(&s.addr, 0x7F000001)
			sync.atomic_store(&s.port, diri_phone_local_port(lfd^))
			set_state(.On)
			return 0
		}
		set_state(lfd^ == -2 ? .Port_Busy : .Failed)
		lfd^ = -1
		return test ? 500 : 5_000
	}
	when ODIN_TEST do return 0 // tests only ever listen on loopback
	cands: [8]u32
	n := diri_phone_candidates(&cands[0], len(cands))
	cur := sync.atomic_load(&s.addr)
	if lfd^ >= 0 {
		for ip in cands[:n] do if ip == cur do return 0 // still ours
		diri_fd_close(lfd^)
		lfd^ = -1
		sync.atomic_store(&s.addr, 0)
		drop_conns()
	}
	if n == 0 {
		set_state(.No_Tailscale)
		return 0
	}
	st := phone_tailscale_status(&s.stopping)
	if !st.running {
		set_state(.Signed_Out)
		return 10_000
	}
	for ip in cands[:n] {
		mine := false
		for t in st.ips[:st.ip_count] do if t == ip do mine = true
		if !mine do continue
		fd := diri_phone_listen(ip, PHONE_PORT)
		if fd >= 0 {
			lfd^ = fd
			sync.atomic_store(&s.addr, ip)
			sync.atomic_store(&s.port, PHONE_PORT)
			set_state(.On)
			return 0
		}
		if fd == -2 {
			set_state(.Port_Busy) // Diri 1.0 is serving: it keeps the port until it quits
			return 5_000
		}
		set_state(.Failed)
		return 10_000
	}
	set_state(.No_Tailscale)
	return 0
}

@(private = "file")
drop_conns :: proc() {
	sync.mutex_guard(&g_phone.conns_mu)
	for c in g_phone.conns do diri_phone_shutdown(c.fd)
}

// Streams look again at whether they are still allowed (a device was removed, a new token).
phone_auth_changed :: proc() {
	phone_peers_forget()
	sync.atomic_add(&g_phone.auth_gen, 1)
	phone_wake_all()
}

@(private = "file")
admit_conn :: proc(fd: i32, ip: u32) {
	s := &g_phone
	// The socket is bound to the tailnet address, but macOS accepts a packet for it from any
	// interface: only a caller that is itself on the tailnet gets in. On loopback, only this Mac.
	on_net := phone_ip_tailnet(ip) || (sync.atomic_load(&s.addr) == 0x7F000001 && ip == 0x7F000001)
	sync.mutex_lock(&s.conns_mu)
	same := 0
	for c in s.conns do if c.ip == ip do same += 1
	full := len(s.conns) >= PHONE_CONNS_MAX || same >= PHONE_PER_PEER
	if !on_net || full {
		sync.mutex_unlock(&s.conns_mu)
		diri_fd_close(fd)
		return
	}
	c := new(Phone_Conn)
	c.fd, c.ip = fd, ip
	append(&s.conns, c)
	sync.mutex_unlock(&s.conns_mu)
	if thread.create_and_start_with_poly_data(c, conn_thread, self_cleanup = true) == nil do conn_gone(c)
}

@(private = "file")
conn_gone :: proc(c: ^Phone_Conn) {
	sync.mutex_lock(&g_phone.conns_mu)
	for x, i in g_phone.conns do if x == c {
		unordered_remove(&g_phone.conns, i)
		break
	}
	diri_fd_close(c.fd)
	sync.mutex_unlock(&g_phone.conns_mu)
	delete(c.device)
	free(c)
}

// ── One connection ───────────────────────────────────────────────────────────

phone_send_all :: proc(fd: i32, s: string) -> bool {
	n := 0
	for n < len(s) {
		w := posix.send(posix.FD(fd), raw_data(s[n:]), len(s[n:]), {})
		if w > 0 {
			n += int(w)
			continue
		}
		if w < 0 && posix.errno() == .EINTR do continue
		return false // gone, or it took nothing for PHONE_SEND_MS
	}
	return true
}

// Reads more into `buf`. False at end of file, at the deadline, or when the service stops.
@(private = "file")
recv_more :: proc(c: ^Phone_Conn, buf: ^[dynamic]u8, deadline: i64) -> bool {
	for {
		left := deadline - dterm_now_ms()
		if left <= 0 || sync.atomic_load(&g_phone.stopping) do return false
		pfd := posix.pollfd{fd = posix.FD(c.fd), events = {.IN}}
		if posix.poll(&pfd, 1, i32(left)) <= 0 do continue
		chunk: [8192]u8 = ---
		n := posix.recv(posix.FD(c.fd), &chunk[0], len(chunk), {})
		if n > 0 {
			append(buf, ..chunk[:n])
			return true
		}
		if n < 0 && posix.errno() == .EINTR do continue
		return false
	}
}

@(private = "file")
conn_thread :: proc(c: ^Phone_Conn) {
	context = runtime.default_context()
	defer conn_gone(c)
	diri_phone_send_timeout(c.fd, PHONE_SEND_MS)
	buf := make([dynamic]u8, 0, 4096)
	defer delete(buf)
	for !sync.atomic_load(&g_phone.stopping) {
		free_all(context.temp_allocator)
		if cap(buf) > 256 * 1024 && len(buf) == 0 do shrink(&buf, 4096)
		if len(buf) == 0 && !recv_more(c, &buf, dterm_now_ms() + (c.authed ? PHONE_IDLE_MS : PHONE_HEAD_MS)) do return
		deadline := dterm_now_ms() + PHONE_HEAD_MS
		he := 0
		for {
			he = phone_head_end(buf[:])
			if he > 0 || len(buf) > PHONE_HEAD_MAX do break
			if !recv_more(c, &buf, deadline) do return
		}
		res: Phone_Response
		if he == 0 || he > PHONE_HEAD_MAX {
			phone_error(&res, 400, "bad request")
			_ = reply(c, &res, false, false)
			return
		}
		r: Phone_Request
		head := strings.clone(string(buf[:he])) // a stream clears the temp memory and still needs the headers
		defer delete(head)
		if st, ok := phone_parse_head(head, &r); !ok {
			phone_error(&res, st, st == 404 ? "not found" : "bad request")
			_ = reply(c, &res, false, false)
			return
		}
		// Auth before the body: a stranger can't make the Mac hold a megabyte.
		tailnet := sync.atomic_load(&g_phone.tailnet)
		a := phone_admit(&r, c.ip, tailnet, &g_phone.stopping)
		if !a.ok {
			phone_error(&res, a.status, a.msg, a.code)
			_ = reply(c, &res, false, r.method == .Head)
			return
		}
		c.authed = true
		if day := analytics_day_of(now_unix_ms()); sync.atomic_exchange(&g_phone.used_day, day) != day do phone_wake_fd(g_phone.main_w) // phone_state_tick tells the app
		if a.device != c.device {
			delete(c.device)
			c.device = strings.clone(a.device)
		}
		limit := phone_body_limit(&r)
		if r.body_len > limit {
			phone_error(&res, 413, "too large")
			_ = reply(c, &res, false, false)
			return
		}
		if r.body_len > 0 && strings.equal_fold(phone_header(&r, "expect"), "100-continue") {
			if !phone_send_all(c.fd, "HTTP/1.1 100 Continue\r\n\r\n") do return
		}
		deadline = dterm_now_ms() + (limit > PHONE_BODY_MAX ? 120_000 : 30_000)
		for len(buf) < he + r.body_len do if !recv_more(c, &buf, deadline) do return
		r.body = buf[he:he + r.body_len]
		phone_route(c, &r, &res)
		if res.stream do return
		keep := r.keep_alive && !sync.atomic_load(&g_phone.stopping)
		if !reply(c, &res, keep, r.method == .Head) || !keep do return
		remove_range(&buf, 0, he + r.body_len)
	}
}

@(private = "file")
reply :: proc(c: ^Phone_Conn, res: ^Phone_Response, keep, head_only: bool) -> bool {
	if res.status == 0 do phone_error(res, 500, "no reply")
	head := phone_response_head(res, keep)
	if head_only || len(res.body) == 0 do return phone_send_all(c.fd, head)
	if len(res.body) < 64 * 1024 do return phone_send_all(c.fd, strings.concatenate({head, string(res.body[:])}, context.temp_allocator))
	return phone_send_all(c.fd, head) && phone_send_all(c.fd, string(res.body[:]))
}

phone_stream_begin :: proc(c: ^Phone_Conn, res: ^Phone_Response) -> bool {
	res.stream = true
	return phone_send_all(c.fd, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nConnection: close\r\nX-Accel-Buffering: no\r\n" + PHONE_SECURITY_HEADERS + "\r\n")
}

Phone_Wait :: enum u8 {
	News,
	Beat, // nothing for a heartbeat: the ping went out
	Gone, // the phone hung up, was removed, or the service stops
}

// Sleeps until the stream has news. Also the stream's heartbeat and its repeated auth check.
phone_stream_wait :: proc(c: ^Phone_Conn, sub: ^Phone_Sub, r: ^Phone_Request, gen: ^u64, timeout_ms: int = PHONE_BEAT_MS) -> Phone_Wait {
	deadline := dterm_now_ms() + i64(timeout_ms)
	for {
		if sync.atomic_load(&g_phone.stopping) do return .Gone
		if g := sync.atomic_load(&g_phone.auth_gen); g != gen^ {
			gen^ = g
			if !phone_still_admitted(c, r) do return .Gone
		}
		if sync.atomic_exchange(&sub.dirty, false) {
			phone_drain_fd(sub.r)
			return .News
		}
		left := deadline - dterm_now_ms()
		if left <= 0 {
			if timeout_ms < PHONE_BEAT_MS do return .Beat // the caller's own timer
			if !phone_still_admitted(c, r) || !phone_send_all(c.fd, ": ping\n\n") do return .Gone
			return .Beat
		}
		pfds := [2]posix.pollfd{{fd = posix.FD(sub.r), events = {.IN}}, {fd = posix.FD(c.fd), events = {.IN}}}
		if posix.poll(&pfds[0], 2, i32(left)) <= 0 do continue
		if pfds[0].revents != {} do phone_drain_fd(sub.r)
		if pfds[1].revents != {} {
			b: [256]u8
			if posix.recv(posix.FD(c.fd), &b[0], len(b), {}) <= 0 do return .Gone
		}
	}
}

phone_still_admitted :: proc(c: ^Phone_Conn, r: ^Phone_Request) -> bool {
	if sync.atomic_load(&g_phone.tailnet) do return len(c.device) > 0 && phone_device_paired(c.device)
	tok, ok := phone_token_load()
	return ok && phone_secret_equal(phone_presented_token(r), tok)
}

// ── Keep awake ───────────────────────────────────────────────────────────────
// 1.0 runs `caffeinate -i -w <pid>` while phone access is on, so a Mac left at home stays
// reachable. Same here, only while the gateway really serves.

phone_awake_tick :: proc() {
	s := &g_phone
	want := sync.atomic_load(&s.state) == .On && !sync.atomic_load(&s.stopping)
	if _, loop := phone_loopback_port(); loop do if _, asked := os.lookup_env("DIRI_PHONE_AWAKE", context.temp_allocator); !asked do want = false
	if want && s.caff_pid == 0 {
		argv := [5]cstring{"/usr/bin/caffeinate", "-i", "-w", fmt.ctprintf("%d", diri_getpid()), nil}
		o, e: i32
		if diri_proc_spawn_argv(&argv[0], "", &s.caff_pid, &o, &e) != 0 {
			s.caff_pid = -1 // tried: the gateway works without it
			return
		}
		diri_fd_close(o)
		diri_fd_close(e)
	} else if !want do phone_awake_end()
}

phone_awake_end :: proc() {
	s := &g_phone
	if s.caff_pid > 0 {
		diri_proc_kill_group(s.caff_pid)
		code: i32
		if diri_proc_wait_nonblock(s.caff_pid, &code) == 0 && g_daemon_out != nil do append(&g_daemon_out.reap_pids, s.caff_pid)
	}
	s.caff_pid = 0
}

// ── Files the app writes ─────────────────────────────────────────────────────
// Settled, snoozed and viewed live in the app's ui-state.json, notes and remote sessions in files of
// their own. One kqueue watches their folders, so the phone's list follows without polling.

@(private = "file")
watch_open :: proc() -> i32 {
	kq, err := kqueue.kqueue()
	if err != nil do return -1
	_ = diri_fd_set_cloexec(i32(kq), 1)
	dirs := [2]string{phone_data_dir(), phone_notes_dir()}
	for d in dirs {
		fd := posix.open(strings.clone_to_cstring(d, context.temp_allocator), transmute(posix.O_Flags)i32(O_EVTONLY | O_CLOEXEC_))
		if fd < 0 do continue
		ev := [1]kqueue.KEvent{{ident = uintptr(fd), filter = .VNode, flags = {.Add, .Clear}, fflags = {vnode = {.Write}}}}
		_, _ = kqueue.kevent(kq, ev[:], nil, nil)
		append(&g_watch_fds, i32(fd))
	}
	return i32(kq)
}

@(private = "file")
g_watch_fds: [dynamic]i32

// True when one of the files the list is built from changed (the folder also holds state.json).
@(private = "file")
watch_drain :: proc(kq: i32) -> bool {
	ev: [8]kqueue.KEvent
	zero: posix.timespec
	for {
		n, err := kqueue.kevent(kqueue.KQ(kq), nil, ev[:], &zero)
		if err != nil || n <= 0 do break
	}
	return phone_files_stale()
}

phone_watch_close :: proc() {
	for f in g_watch_fds do diri_fd_close(f)
	delete(g_watch_fds)
	g_watch_fds = nil
}

// ── Small helpers ────────────────────────────────────────────────────────────

phone_base64 :: proc(b: []u8, allocator := context.temp_allocator) -> string {
	s, _ := base64.encode(b, allocator = allocator)
	return s
}

// Runs a program and returns its stdout, up to `limit` bytes and `timeout_ms`. The whole process
// group ends when either runs out or the gateway stops.
phone_run :: proc(argv: []string, cwd: string, limit: int, timeout_ms: i64, cancel: ^bool = nil, errs: ^string = nil) -> (out: string, code: int, ok: bool) {
	cargv := make([]cstring, len(argv) + 1, context.temp_allocator)
	for a, i in argv do cargv[i] = strings.clone_to_cstring(a, context.temp_allocator)
	pid, ofd, efd: i32
	if diri_proc_spawn_argv(raw_data(cargv), strings.clone_to_cstring(cwd, context.temp_allocator), &pid, &ofd, &efd) != 0 do return "", -1, false
	defer diri_fd_close(ofd)
	defer diri_fd_close(efd)
	buf := make([dynamic]u8, context.temp_allocator)
	ebuf := make([dynamic]u8, context.temp_allocator)
	defer if errs != nil do errs^ = string(ebuf[:])
	deadline := dterm_now_ms() + timeout_ms
	chunk: [8192]u8 = ---
	oeof, eeof := false, false
	done := true
	for !oeof || !eeof {
		if len(buf) > limit || dterm_now_ms() >= deadline || (cancel != nil && sync.atomic_load(cancel)) {
			done = len(buf) > limit
			diri_proc_kill_group(pid)
			break
		}
		pfds := [2]posix.pollfd{{fd = posix.FD(oeof ? -1 : ofd), events = {.IN}}, {fd = posix.FD(eeof ? -1 : efd), events = {.IN}}}
		_ = posix.poll(&pfds[0], 2, 250)
		if !oeof do for len(buf) <= limit {
			n := diri_fd_read_nonblock(ofd, &chunk[0], len(chunk))
			if n > 0 do append(&buf, ..chunk[:n])
			else {
				oeof = n < 0
				break
			}
		}
		if !eeof do for {
			n := diri_fd_read_nonblock(efd, &chunk[0], len(chunk))
			if n <= 0 {
				eeof = n < 0
				break
			}
			if errs != nil && len(ebuf) < 8192 do append(&ebuf, ..chunk[:n])
		}
	}
	ec: i32
	for i := 0; diri_proc_wait_nonblock(pid, &ec) == 0; i += 1 {
		if i == 400 do _ = posix.kill(posix.pid_t(pid), .SIGKILL)
		diri_sleep_ms(5)
	}
	return string(buf[:min(len(buf), limit)]), int(ec), done
}
