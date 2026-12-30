package diri

import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "../sysport/posix"

// Preview: the phone opens a web server a session started on this Mac (a dev server on
// localhost:3000) in a web view of its own.
//
//   GET /api/session/<id>/preview         {"servers":[{"port":3000,"title":"Vite App","everywhere":false}]}
//   GET /api/session/<id>/preview/<port>  with "Upgrade: diri-preview": 101, then raw bytes to and
//                                         from 127.0.0.1:<port> (or [::1]) until either side ends
//
// The phone runs a listener on its own 127.0.0.1:<port> and carries every connection the web view
// makes there through one of these tunnels. The page's origin is http://localhost:<port> on both
// ends, so absolute localhost URLs, root-relative assets, cookies, redirects, streamed bodies and
// WebSockets (hot reload) work without the Mac reading or rewriting a byte of them.
//
// What can be reached: only a port found for that session just now, on this Mac's loopback. A port
// is a session's when a process in its process tree listens on it, or (for a server the agent left
// running after its turn ended) when the listening process works inside the session's folder and
// serves HTML. Never another host, never a port nobody in a session opened, never the daemon
// itself. The tunnel is a route like any other: the same token or Tailscale identity, the same
// per-device and total connection limits, and it ends when the device is removed.
//
// No polling: the Mac looks (two `lsof` runs and one short request per port) only when a phone asks.

PREVIEW_SERVERS_MAX :: 8
PREVIEW_TRUST_MS    :: 60_000 // a port found this long ago is still let through without a new look
PREVIEW_IDLE_MS     :: 30 * 60_000
PREVIEW_ROOTS_MAX   :: 16
PREVIEW_TREE_MAX    :: 1024
PREVIEW_SETTLE_MS   :: 1000 // from a new port in a terminal until its program has printed what it is for

Preview_Server :: struct {
	port:       int,
	everywhere: bool, // listens on every interface: a browser elsewhere could reach it directly
	title:      [128]u8,
	title_len:  int,
}

// What a session is on this Mac: the processes it started and the folder it works in.
@(private = "file")
Session_Look :: struct {
	id:      string,
	found:   bool,
	remote:  bool,
	term:    bool,
	roots:   [PREVIEW_ROOTS_MAX]i32,
	n_roots: int,
	folder:  [1024]u8,
	folder_n: int,
}

@(private = "file")
Allowed :: struct {
	id:   string, // heap
	port: int,
	at:   i64,
}

// A port seen in a session, server or not.
@(private = "file")
Seen :: struct {
	id:          string, // heap
	port, pid:   int,
	first, last: i64,
	server:      bool,
}

@(private = "file")
g_allowed: struct {
	mu:   sync.Mutex,
	list: [dynamic]Allowed,
	seen: [dynamic]Seen,
}

@(private = "file")
look_session :: proc(id: string, surface: Phone_Surface) -> (l: Session_Look) {
	l.id = id
	if strings.has_prefix(id, REMOTE_ID_PREFIX) {
		l.found, l.remote = true, true
		return
	}
	#partial switch surface {
	case .Chat:
		_ = phone_on_main(&l, proc(d: ^Daemon, l: ^Session_Look) {
			ti := store_find_thread(&d.state, l.id)
			if ti < 0 || d.state.threads[ti].closed_bg do return
			th := &d.state.threads[ti]
			l.found = true
			if len(th.host) > 0 {
				l.remote = true
				return
			}
			l.folder_n = copy(l.folder[:], th.cwd)
			for &m in th.messages[max(0, len(th.messages) - 4):] do phone_login_note(m.text) // a sign-in the agent left waiting
			for &j in d.jobs do if j.thread_id == l.id && j.pid > 0 && !j.exited && l.n_roots < PREVIEW_ROOTS_MAX {
				l.roots[l.n_roots] = j.pid
				l.n_roots += 1
			}
		})
	case .Term:
		_ = phone_on_term(&l, proc(_: ^Daemon, l: ^Session_Look) {
			t := phone_dterm_find(l.id)
			if t == nil || t.closed do return
			l.found, l.term = true, true
			cwd := len(t.cwd) > 0 ? t.cwd : t.launch_cwd
			l.folder_n = copy(l.folder[:], cwd)
			if t.ts != nil && t.running && !t.exited && t.ts.pid > 0 {
				l.roots[0] = t.ts.pid
				l.n_roots = 1
			}
		})
		if !l.found { // a Diri 1.0 session shown here: its folder is all there is to go on
			for t in phone_term_rows() do if t.id == id {
				l.found = true
				l.folder_n = copy(l.folder[:], t.cwd)
			}
		}
	}
	return
}

// ── Finding the servers ──────────────────────────────────────────────────────

Preview_Listen :: struct {
	pid:        int,
	port:       int,
	everywhere: bool,
	mine:       bool, // its process is one the session started, not only one that works in its folder
}

// Parses `lsof -nP -iTCP -sTCP:LISTEN -Fpn`: one entry per port, with the first process seen on it.
// Only addresses a connection to loopback reaches.
preview_parse_lsof :: proc(out: string, dst: []Preview_Listen) -> int {
	n := 0
	pid := -1
	s := out
	for line in strings.split_lines_iterator(&s) {
		if len(line) < 2 do continue
		switch line[0] {
		case 'p':
			pid = strconv.parse_int(line[1:]) or_else -1
		case 'n':
			addr := line[1:]
			colon := strings.last_index_byte(addr, ':')
			if colon <= 0 || pid <= 0 do continue
			host := addr[:colon]
			port := strconv.parse_int(addr[colon + 1:]) or_else 0
			if port <= 0 || port > 65535 do continue
			every := host == "*" || host == "0.0.0.0" || host == "[::]"
			if !every && host != "127.0.0.1" && host != "[::1]" && host != "localhost" do continue
			dup := -1
			for k in 0 ..< n do if dst[k].port == port do dup = k
			if dup >= 0 {
				dst[dup].everywhere ||= every
				continue
			}
			if n >= len(dst) do continue
			dst[n] = {pid = pid, port = port, everywhere = every}
			n += 1
		}
	}
	return n
}

// Every process below `roots`, roots included.
@(private = "file")
process_tree :: proc(roots: []i32, out: []i32) -> int {
	n := 0
	for r in roots do if n < len(out) {
		out[n] = r
		n += 1
	}
	for i := 0; i < n; i += 1 {
		kids: [256]i32
		nb := tn_proc_listchildpids(out[i], &kids[0], size_of(kids))
		for k in 0 ..< clamp(int(nb), 0, len(kids)) {
			if kids[k] <= 0 || n >= len(out) do continue
			seen := false
			for x in out[:n] do if x == kids[k] do seen = true
			if !seen {
				out[n] = kids[k]
				n += 1
			}
		}
	}
	return n
}

// Dials the port on loopback, IPv4 first: `localhost` on a Mac is often only ::1 (Vite).
preview_dial :: proc(port: int) -> (net.TCP_Socket, bool) {
	for addr in ([2]net.Address{net.IP4_Loopback, net.IP6_Loopback}) {
		sock, err := net.dial_tcp_from_endpoint(net.Endpoint{address = addr, port = port})
		if err == nil do return sock, true
	}
	return {}, false
}

// One short request for "/": whether it speaks HTTP, whether it is a page, and its title.
@(private = "file")
probe :: proc(port: int, title: []u8) -> (http, html: bool, title_len: int) {
	sock, ok := preview_dial(port)
	if !ok do return
	defer net.close(sock)
	_ = net.set_option(sock, .Receive_Timeout, time.Millisecond * 800)
	_ = net.set_option(sock, .Send_Timeout, time.Millisecond * 300)
	req := fmt.tprintf("GET / HTTP/1.0\r\nHost: localhost:%d\r\nAccept: text/html\r\nUser-Agent: Diri preview\r\n\r\n", port)
	if _, err := net.send_tcp(sock, transmute([]u8)req); err != nil do return
	buf := make([]u8, 32 * 1024, context.temp_allocator)
	got := 0
	for got < len(buf) {
		k, err := net.recv_tcp(sock, buf[got:])
		if err != nil || k <= 0 do break
		got += k
	}
	text := string(buf[:got])
	if !strings.has_prefix(text, "HTTP/") do return
	http = true
	he := strings.index(text, "\r\n\r\n")
	head := strings.to_lower(he < 0 ? text : text[:he], context.temp_allocator)
	html = strings.contains(head, "content-type: text/html")
	// Where it sends "/" counts: a server that redirects to /app or /login is a page too.
	if !html && len(head) > 10 && head[9] == '3' do html = true
	if he < 0 || !html do return
	body := text[he + 4:]
	lower := strings.to_lower(body, context.temp_allocator)
	a := strings.index(lower, "<title")
	if a < 0 do return
	gt := strings.index_byte(lower[a:], '>')
	if gt < 0 do return
	start := a + gt + 1
	end := strings.index(lower[start:], "</title")
	if end < 0 do return
	t := strings.trim_space(body[start:start + end])
	t = preview_unescape(t)
	t = phone_clip(t, len(title))
	return true, true, copy(title, t)
}

// The few entities a title has in practice.
preview_unescape :: proc(s: string) -> string {
	if strings.index_byte(s, '&') < 0 && strings.index_any(s, "\r\n\t") < 0 do return s
	out := strings.builder_make(context.temp_allocator)
	space := false
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '\r' || c == '\n' || c == '\t' || c == ' ' {
			if !space do strings.write_byte(&out, ' ')
			space = true
			continue
		}
		space = false
		if c == '&' {
			found := false
			for pair in ([6][2]string{{"&amp;", "&"}, {"&lt;", "<"}, {"&gt;", ">"}, {"&quot;", "\""}, {"&#39;", "'"}, {"&nbsp;", " "}}) {
				if strings.has_prefix(s[i:], pair[0]) {
					strings.write_string(&out, pair[1])
					i += len(pair[0]) - 1
					found = true
					break
				}
			}
			if found do continue
		}
		strings.write_byte(&out, c)
	}
	return strings.to_string(out)
}

// The ports a session's processes listen on, page or not. Runs on the connection's thread.
@(private = "file")
session_ports :: proc(l: ^Session_Look, out: []Preview_Listen) -> int {
	if !l.found || l.remote do return 0
	lsof, _, _ := phone_run({"/usr/sbin/lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn"}, "/", 1 << 20, 4000, &g_phone.stopping)
	listen: [64]Preview_Listen
	ln := preview_parse_lsof(lsof, listen[:])
	if ln == 0 do return 0
	tree: [PREVIEW_TREE_MAX]i32
	tn := process_tree(l.roots[:l.n_roots], tree[:])
	folder := string(l.folder[:l.folder_n])
	home := posix_home()
	me := int(diri_getpid())
	gateway := int(sync.atomic_load(&g_phone.port))
	n := 0
	for e in listen[:ln] {
		if e.pid == me || e.port == gateway || n >= len(out) do continue
		mine := false
		for p in tree[:tn] do if int(p) == e.pid do mine = true
		near := false
		if !mine && len(folder) > 1 && folder != home && folder != "/" {
			cwd_buf: [1024]u8
			near = browser_path_inside(term_pid_cwd(i32(e.pid), cwd_buf[:]), folder)
		}
		if !mine && !near do continue
		out[n] = e
		out[n].mine = mine
		n += 1
	}
	return n
}

// Notes the ports of a look. Returns how long the newest has left to say what it is for.
@(private = "file")
see :: proc(id: string, ports: []Preview_Listen, now: i64) -> i64 {
	sync.mutex_guard(&g_allowed.mu)
	for i := len(g_allowed.seen) - 1; i >= 0; i -= 1 do if now - g_allowed.seen[i].last > PREVIEW_IDLE_MS {
		delete(g_allowed.seen[i].id)
		unordered_remove(&g_allowed.seen, i)
	}
	wait: i64
	next: for e in ports {
		for &s in g_allowed.seen do if s.id == id && s.port == e.port && s.pid == e.pid {
			s.last = now
			wait = max(wait, s.first + PREVIEW_SETTLE_MS - now)
			continue next
		}
		wait = PREVIEW_SETTLE_MS
		if len(g_allowed.seen) < 256 do append(&g_allowed.seen, Seen{id = strings.clone(id), port = e.port, pid = e.pid, first = now, last = now})
	}
	return wait
}

@(private = "file")
was_server :: proc(id: string, e: Preview_Listen, found := false) -> bool {
	sync.mutex_guard(&g_allowed.mu)
	for &s in g_allowed.seen do if s.id == id && s.port == e.port && s.pid == e.pid {
		s.server ||= found
		return s.server
	}
	return false
}

// A terminal's screen, a link that is broken over rows whole again.
@(private = "file")
screen_run_on :: proc(id: string) -> string {
	g: Phone_Grid
	defer phone_grid_destroy(&g)
	q := Phone_Term_Req{id = id, grid = &g}
	if !phone_term_do(&q) || !q.found do return ""
	sb := strings.builder_make(context.temp_allocator)
	for r in 0 ..< g.rows {
		row := g.cells[r * g.cols:(r + 1) * g.cols]
		end, start := len(row), 0
		for end > 0 && row[end - 1].ch == 0 do end -= 1
		for start < end && row[start].ch == 0 do start += 1
		for c in row[start:end] do if !c.cont do strings.write_rune(&sb, c.ch == 0 ? ' ' : c.ch)
		if end < g.cols - 6 do strings.write_byte(&sb, '\n') // else a program or the terminal may have broken it here
	}
	return strings.to_string(sb)
}

// The servers of a session, by port.
@(private = "file")
scan :: proc(l: ^Session_Look, out: []Preview_Server) -> int {
	ports: [64]Preview_Listen
	pn := session_ports(l, ports[:])
	if pn == 0 do return 0
	if l.term {
		if wait := see(l.id, ports[:pn], dterm_now_ms()); wait > 0 do diri_sleep_ms(i32(wait))
		phone_login_note(screen_run_on(l.id))
	}
	n := 0
	for e in ports[:pn] {
		if n >= len(out) do break
		if phone_login_waits(e.port) && !was_server(l.id, e) do continue
		s := &out[n]
		s^ = {port = e.port, everywhere = e.everywhere}
		http, html, tl := probe(e.port, s.title[:])
		// Its own process: anything that answers HTTP. Only nearby: a page, not a language
		// server or a debugger that happens to run in the folder.
		if !http || (!e.mine && !html) do continue
		s.title_len = tl
		_ = was_server(l.id, e, true)
		n += 1
	}
	for i in 1 ..< n do for k := i; k > 0 && out[k].port < out[k - 1].port; k -= 1 do swap_big(&out[k], &out[k - 1])
	remember(l.id, out[:n])
	return n
}

@(private = "file")
posix_home :: proc() -> string {
	return strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
}

@(private = "file")
remember :: proc(id: string, found: []Preview_Server) {
	sync.mutex_guard(&g_allowed.mu)
	now := dterm_now_ms()
	for i := len(g_allowed.list) - 1; i >= 0; i -= 1 {
		a := g_allowed.list[i]
		if a.id == id || now - a.at > PREVIEW_TRUST_MS {
			delete(a.id)
			unordered_remove(&g_allowed.list, i)
		}
	}
	for s in found do if len(g_allowed.list) < 256 do append(&g_allowed.list, Allowed{strings.clone(id), s.port, now})
}

@(private = "file")
recently_found :: proc(id: string, port: int) -> bool {
	sync.mutex_guard(&g_allowed.mu)
	now := dterm_now_ms()
	for a in g_allowed.list do if a.id == id && a.port == port && now - a.at <= PREVIEW_TRUST_MS do return true
	return false
}

// Whether `port` is one of the session's servers: from a look in the last minute, else a new look.
@(private = "file")
allowed :: proc(id: string, surface: Phone_Surface, port: int) -> bool {
	if recently_found(id, port) do return true
	l := look_session(id, surface)
	found: [PREVIEW_SERVERS_MAX]Preview_Server
	n := scan(&l, found[:])
	for s in found[:n] do if s.port == port do return true
	return false
}

// Whether a process the session started waits on `port`, or one an agent left running in its folder
// that a sign-in link named. It gets no request to find out: a tool
// waiting for a sign-in may take only one.
@(private = "file")
login_allowed :: proc(id: string, surface: Phone_Surface, port: int) -> bool {
	l := look_session(id, surface)
	ports: [64]Preview_Listen
	n := session_ports(&l, ports[:])
	for e in ports[:n] do if e.port == port do return e.mine || phone_login_waits(port)
	return false
}

preview_forget_all :: proc() {
	sync.mutex_guard(&g_allowed.mu)
	for a in g_allowed.list do delete(a.id)
	delete(g_allowed.list)
	for s in g_allowed.seen do delete(s.id)
	delete(g_allowed.seen)
	g_allowed.list, g_allowed.seen = nil, nil
}

// ── Routes ───────────────────────────────────────────────────────────────────

phone_preview_list :: proc(res: ^Phone_Response, id: string, surface: Phone_Surface) {
	if surface == .Note {
		phone_error(res, 404, "a note has no servers")
		return
	}
	l := look_session(id, surface)
	if !l.found {
		phone_error(res, 404, "no such session")
		return
	}
	found: [PREVIEW_SERVERS_MAX]Preview_Server
	n := scan(&l, found[:])
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"servers":[`)
	for &s, i in found[:n] {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `{{"port":%d,"title":`, s.port)
		phone_json_str(&sb, string(s.title[:s.title_len]))
		fmt.sbprintf(&sb, `,"everywhere":%v}}`, s.everywhere)
	}
	strings.write_string(&sb, "]}")
	phone_ok(res, strings.to_string(sb))
}

phone_preview_tunnel :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface, port_s: string, login := false) {
	port, ok := phone_parse_uint(port_s, 65535)
	if !ok || port == 0 {
		phone_error(res, 400, "that isn't a port")
		return
	}
	if !strings.contains(strings.to_lower(phone_header(r, "upgrade"), context.temp_allocator), "diri-preview") {
		phone_error(res, 400, "this route needs Upgrade: diri-preview")
		return
	}
	if surface == .Note || !(login ? login_allowed(id, surface, port) : allowed(id, surface, port)) {
		phone_error(res, 403, fmt.tprintf("nothing this session started listens on port %d", port))
		return
	}
	up, dialed := preview_dial(port)
	if !dialed {
		phone_error(res, 502, fmt.tprintf("the server on port %d stopped", port))
		return
	}
	ufd := i32(up)
	defer net.close(up)
	_ = net.set_option(up, .Send_Timeout, time.Millisecond * PHONE_SEND_MS)
	res.stream = true
	if !phone_send_all(c.fd, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: diri-preview\r\nConnection: Upgrade\r\n\r\n") do return
	pipe(c, r, ufd)
}

// Copies bytes both ways until both directions have ended, the phone is no longer allowed in, or
// the gateway stops. An end in one direction is passed on as a half-close.
@(private = "file")
pipe :: proc(c: ^Phone_Conn, r: ^Phone_Request, ufd: i32) {
	gen := sync.atomic_load(&g_phone.auth_gen)
	buf := make([]u8, 64 * 1024)
	defer delete(buf)
	from_phone, from_server := true, true // still open
	last := dterm_now_ms()
	for from_phone || from_server {
		if sync.atomic_load(&g_phone.stopping) do return
		if g := sync.atomic_load(&g_phone.auth_gen); g != gen {
			gen = g
			if !phone_still_admitted(c, r) do return
		}
		pfds := [2]posix.pollfd{{fd = posix.FD(from_phone ? c.fd : -1), events = {.IN}}, {fd = posix.FD(from_server ? ufd : -1), events = {.IN}}}
		got := posix.poll(&pfds[0], 2, PHONE_BEAT_MS)
		if got < 0 && posix.errno() == .EINTR do continue
		if got <= 0 {
			if dterm_now_ms() - last > PREVIEW_IDLE_MS do return
			continue
		}
		last = dterm_now_ms()
		for side in 0 ..< 2 {
			if pfds[side].revents == {} do continue
			src, dst := side == 0 ? c.fd : ufd, side == 0 ? ufd : c.fd
			n := posix.recv(posix.FD(src), raw_data(buf), len(buf), {})
			if n < 0 && posix.errno() == .EINTR do continue
			if n <= 0 {
				if side == 0 do from_phone = false
				else do from_server = false
				_ = net.shutdown(net.TCP_Socket(dst), .Send)
				continue
			}
			if !phone_send_all(dst, string(buf[:n])) do return
		}
	}
}
