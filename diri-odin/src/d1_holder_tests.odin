package diri

// Diri 1.0 sessions as live terminals (d1_holder.odin), against a fake holder: the same files and
// socket operations as 1.0's, a real child process for the pid, and knobs for the odd cases.
// The real binaries are driven by d1_live_tests.odin, which is opt-in.

import "base:runtime"
import "core:c"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Fh_Conn :: struct {
	fd:   i32,
	mode: u8, // 0 = wants its request line, 1 = input stream, 2 = output subscriber
	rx:   [dynamic]u8,
}

@(private = "file")
Fake_Holder :: struct {
	dir, sid:   string,
	lfd:        i32,
	th:         ^thread.Thread,
	stop:       bool,
	mu:         sync.Mutex,
	conns:      [dynamic]Fh_Conn,
	log:        [dynamic]u8, // everything printed (offset 0 = base)
	base:       u64,
	input:      [dynamic]u8,
	cols, rows: int,
	resizes:    int,
	signals:    [dynamic]int,
	killed:     bool,
	pid:        i32,
	old:        bool, // before output and input streams
	from_end:   bool, // before resumeFrom: streams start at the live end
	partial:    int,  // the next input frame is taken only up to here, then ack 2 (0 = whole)
	resume_from: i64, // last one asked for
}

@(private = "file")
fh_dir :: proc(name: string) -> string {
	d := fmt.tprintf("/tmp/d1h-%s-%d", name, posix.getpid()) // short: its sockets stay inside it
	os.remove_all(d)
	os.make_directory_all(fmt.tprintf("%s/holders", d))
	os.make_directory_all(fmt.tprintf("%s/logs", d))
	return d
}

@(private = "file")
fh_child :: proc(script := "exec sleep 120") -> i32 {
	argv := []cstring{"/bin/sh", "-c", strings.clone_to_cstring(script, context.temp_allocator), nil}
	pid, o, e: i32 = -1, -1, -1
	if diri_proc_spawn_argv(raw_data(argv), "", &pid, &o, &e) != 0 do return -1
	if o >= 0 do diri_fd_close(o)
	if e >= 0 do diri_fd_close(e)
	return pid
}

@(private = "file")
fh_reap :: proc(pid: i32) {
	if pid <= 0 do return
	_ = posix.kill(posix.pid_t(pid), .SIGKILL)
	code: i32
	for _ in 0 ..< 400 {
		if diri_proc_wait_nonblock(pid, &code) != 0 do return
		time.sleep(2 * time.Millisecond)
	}
}

@(private = "file")
fh_write_child :: proc(dir, sid: string, pid: i32, epoch: int, birth_off: i64 = 0) {
	b, _, _ := d1h_pid_birth(pid)
	s := fmt.tprintf(`{{"childPID":%d,"childIdentity":{{"pid":%d,"birth":{{"platform":"macos","bootSession":"x","startSeconds":%d,"startMicroseconds":%d}}}},"epochOffset":%d}}`, pid, pid, b[0] + birth_off, b[1], epoch)
	_ = os.write_entire_file(fmt.tprintf("%s/holders/%s.child", dir, sid), transmute([]u8)s)
}

@(private = "file")
fh_start :: proc(dir, sid: string, pid: i32, cols := 80, rows := 24, log := "", base: u64 = 0, epoch := 0) -> ^Fake_Holder {
	context.allocator = runtime.heap_allocator()
	h := new(Fake_Holder)
	h.dir, h.sid = strings.clone(dir), strings.clone(sid)
	h.pid, h.cols, h.rows, h.base = pid, cols, rows, base
	fh_write_child(dir, sid, pid, epoch)
	hdr: [16]u8
	hdr[0], hdr[1], hdr[2], hdr[3] = 0x44, 0x49, 0x52, 0x4a
	hdr[7] = 1
	for i in 0 ..< 8 do hdr[8 + i] = u8(base >> uint(56 - i * 8))
	_ = os.write_entire_file(fmt.tprintf("%s/logs/%s.bin", dir, sid), hdr[:])
	fh_append(h, log)
	h.lfd = diri_uds_listen(fmt.ctprintf("%s/holders/%s.sock", dir, sid))
	h.th = thread.create(fh_loop)
	h.th.data = h
	h.th.init_context = runtime.default_context()
	thread.start(h.th)
	return h
}

@(private = "file")
fh_append :: proc(h: ^Fake_Holder, s: string) {
	if len(s) == 0 do return
	append(&h.log, s)
	fd := posix.open(fmt.ctprintf("%s/logs/%s.bin", h.dir, h.sid), {.WRONLY, .APPEND})
	if fd < 0 do return
	_ = diri_fd_write_all(i32(fd), raw_data(s), i32(len(s)))
	posix.close(fd)
}

// The agent prints.
@(private = "file")
fh_print :: proc(h: ^Fake_Holder, s: string) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	at := h.base + u64(len(h.log))
	fh_append(h, s)
	for cn in h.conns do if cn.mode == 2 do fh_frame(cn.fd, at, s)
}

@(private = "file")
fh_frame :: proc(fd: i32, at: u64, s: string) {
	for i := 0; i < len(s); i += 60_000 {
		p := s[i:min(i + 60_000, len(s))]
		hd: [12]u8
		for k in 0 ..< 8 do hd[k] = u8((at + u64(i)) >> uint(56 - k * 8))
		for k in 0 ..< 4 do hd[8 + k] = u8(u32(len(p)) >> uint(24 - k * 8))
		_ = diri_fd_write_all(fd, &hd[0], 12)
		_ = diri_fd_write_all(fd, raw_data(p), i32(len(p)))
	}
}

// The holder exits: its streams close, its socket goes.
@(private = "file")
fh_stop :: proc(h: ^Fake_Holder) {
	context.allocator = runtime.heap_allocator()
	sync.atomic_store(&h.stop, true)
	thread.join(h.th)
	thread.destroy(h.th)
	for cn in h.conns {
		diri_fd_close(cn.fd)
		delete(cn.rx)
	}
	diri_fd_close(h.lfd)
	os.remove(fmt.tprintf("%s/holders/%s.sock", h.dir, h.sid))
	delete(h.conns)
	delete(h.log)
	delete(h.input)
	delete(h.signals)
	delete(h.dir)
	delete(h.sid)
	free(h)
}

@(private = "file")
fh_loop :: proc(th: ^thread.Thread) {
	context.allocator = runtime.heap_allocator()
	h := (^Fake_Holder)(th.data)
	buf := make([]u8, 128 * 1024)
	defer delete(buf)
	for !sync.atomic_load(&h.stop) {
		pfds := make([dynamic]posix.pollfd, context.temp_allocator)
		append(&pfds, posix.pollfd{fd = posix.FD(h.lfd), events = {.IN}})
		for cn in h.conns do append(&pfds, posix.pollfd{fd = posix.FD(cn.fd), events = {.IN}})
		n_old := len(h.conns)
		_ = posix.poll(raw_data(pfds), posix.nfds_t(len(pfds)), 5)
		sync.mutex_lock(&h.mu)
		for i := n_old - 1; i >= 0; i -= 1 {
			if pfds[i + 1].revents == {} do continue
			cn := &h.conns[i]
			n := posix.read(posix.FD(cn.fd), raw_data(buf), uint(len(buf)))
			if n > 0 do append(&cn.rx, ..buf[:n])
			if n <= 0 || !fh_serve(h, cn) {
				diri_fd_close(cn.fd)
				delete(cn.rx)
				ordered_remove(&h.conns, i)
			}
		}
		if pfds[0].revents != {} {
			fd := posix.accept(posix.FD(h.lfd), nil, nil)
			if fd >= 0 do append(&h.conns, Fh_Conn{fd = i32(fd)})
		}
		sync.mutex_unlock(&h.mu)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
fh_say :: proc(fd: i32, s: string) {
	_ = diri_fd_write_all(fd, raw_data(s), i32(len(s)))
}

// False = close the connection.
@(private = "file")
fh_serve :: proc(h: ^Fake_Holder, cn: ^Fh_Conn) -> bool {
	if cn.mode == 2 do return true
	for cn.mode == 1 {
		if len(cn.rx) < 5 do return true
		n := int(d1h_be32(cn.rx[1:5]))
		if len(cn.rx) < 5 + n do return true
		if cn.rx[0] == 1 {
			if h.partial > 0 && h.partial < n {
				append(&h.input, ..cn.rx[5:5 + h.partial])
				ack := [9]u8{2, 0, 0, 0, 0, 0, 0, 0, u8(h.partial)}
				h.partial = 0
				_ = diri_fd_write_all(cn.fd, &ack[0], 9)
			} else {
				append(&h.input, ..cn.rx[5:5 + n])
				z := u8(0)
				_ = diri_fd_write_all(cn.fd, &z, 1)
			}
		} else {
			h.cols, h.rows = int(cn.rx[5]) << 8 | int(cn.rx[6]), int(cn.rx[7]) << 8 | int(cn.rx[8])
			h.resizes += 1
			z := u8(0)
			_ = diri_fd_write_all(cn.fd, &z, 1)
		}
		remove_range(&cn.rx, 0, 5 + n)
	}
	nl := strings.index_byte(string(cn.rx[:]), '\n')
	if nl < 0 do return true
	v, _ := json.parse(cn.rx[:nl], allocator = context.temp_allocator)
	remove_range(&cn.rx, 0, nl + 1)
	o, _ := v.(json.Object)
	switch json_obj_str(o, "op", "") {
	case "stat":
		b, _, _ := d1h_pid_birth(h.pid)
		fh_say(cn.fd, fmt.tprintf("{{\"ok\":true,\"stat\":{{\"childPID\":%d,\"childIdentity\":{{\"birth\":{{\"startSeconds\":%d,\"startMicroseconds\":%d}}}},\"cols\":%d,\"rows\":%d,\"alive\":true,\"foregroundPID\":%d,\"logOffset\":%d,\"epochOffset\":0}}}}\n",
			h.pid, b[0], b[1], h.cols, h.rows, h.pid, h.base + u64(len(h.log))))
	case "write":
		raw, _ := base64.decode(json_obj_str(o, "data", ""), allocator = context.temp_allocator)
		append(&h.input, ..raw)
		fh_say(cn.fd, "{\"ok\":true}\n")
	case "resize":
		h.cols, h.rows = int(json_obj_int(o, "cols", 0)), int(json_obj_int(o, "rows", 0))
		h.resizes += 1
		fh_say(cn.fd, "{\"ok\":true}\n")
	case "signal":
		append(&h.signals, int(json_obj_int(o, "sig", 0)))
		_ = posix.kill(posix.pid_t(h.pid), posix.Signal(json_obj_int(o, "sig", 0)))
		fh_say(cn.fd, "{\"ok\":true}\n")
	case "kill-tree":
		h.killed = true
		_ = posix.kill(posix.pid_t(h.pid), .SIGKILL)
		fh_say(cn.fd, "{\"ok\":true}\n")
	case "stream":
		if h.old {
			fh_say(cn.fd, "{\"ok\":false,\"error\":\"unknown op\"}\n")
			return false
		}
		fh_say(cn.fd, "{\"ok\":true}\n")
		cn.mode = 1
		return true
	case "output-stream":
		if h.old {
			fh_say(cn.fd, "{\"ok\":false,\"error\":\"unknown op\"}\n")
			return false
		}
		h.resume_from = json_obj_i64(o, "resumeFrom", -1)
		end := h.base + u64(len(h.log))
		start := h.from_end || h.resume_from < 0 ? end : u64(h.resume_from)
		fh_say(cn.fd, fmt.tprintf("{{\"ok\":true,\"startOffset\":%d}}\n", start))
		if start < end do fh_frame(cn.fd, start, string(h.log[int(start - h.base):]))
		cn.mode = 2
		return true
	}
	return false
}

// ── The daemon and a pane, in process ───────────────────────────────────────

@(private = "file")
Rig :: struct {
	dir:   string,
	sock:  string,
	tsock: string,
	state: string,
}

@(private = "file") g_d1h_argv: [4]cstring

@(private = "file")
rig_open :: proc(name: string) -> (r: Rig) {
	sync.mutex_lock(&g_dterm_test_mu)
	r.dir = strings.clone(fh_dir(name))
	r.sock = fmt.aprintf("%s/d.sock", r.dir)
	r.tsock = dterm_sock_path(r.sock)
	r.state = fmt.aprintf("%s/state.json", r.dir)
	g_d1_dir_override = r.dir
	g_d1_app_override = -1
	g_d1h_argv = {"/bin/sh", "-c", "echo runs-here-now; exec sleep 120", nil}
	g_dterm_test_argv = g_d1h_argv[:]
	g_dterm_client_watch = false
	g_dterm_quitting = false
	g_term_parse_deadline = {} // a test that ran app frames on this thread leaves its last one
	_ = dterm_service_start(r.sock, r.state)
	return
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	dterm_service_stop(true)
	g_dterm_client_watch = true
	g_dterm_test_argv = nil
	g_d1_dir_override = ""
	g_d1_app_override = 0
	os.remove_all(r.dir)
	delete(r.sock)
	delete(r.tsock)
	delete(r.state)
	delete(r.dir)
	sync.mutex_unlock(&g_dterm_test_mu)
}

@(private = "file")
rig_attach :: proc(r: ^Rig, id, sid: string, agent := Tui_Agent_Kind.Claude, cols := 80, rows := 24) -> ^Term_Session {
	ts := term_session_create(cols, rows)
	if !dterm_client_attach(ts, r.tsock, id, agent, "/", "5f0c", `{"project":"/p","ts":7}`, sid) {
		term_session_destroy(ts)
		return nil
	}
	return ts
}

// The app quits: the pane goes, the terminal stays.
@(private = "file")
rig_quit_app :: proc(ts: ^Term_Session) {
	g_dterm_quitting = true
	term_session_destroy(ts)
	g_dterm_quitting = false
}

@(private = "file")
pump :: proc(ts: ^Term_Session, want: string, ms := 5000) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(ms) {
		_ = dterm_client_poll(ts, 0)
		if len(want) > 0 && strings.contains(dterm_plain_text(ts, context.temp_allocator), want) do return true
		time.sleep(2 * time.Millisecond)
	}
	return len(want) == 0
}

@(private = "file")
wait_for :: proc(ts: ^Term_Session, p: rawptr, ok: proc(p: rawptr) -> bool, ms := 5000) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(ms) {
		if ts != nil do _ = dterm_client_poll(ts, 0)
		if ok(p) do return true
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(private = "file")
dt_of :: proc(id: string) -> ^Dterm {
	for x in g_dterm.terms do if x.id == id do return x
	return nil
}

@(private = "file")
fh_input_has :: proc(h: ^Fake_Holder, s: string) -> bool {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	return strings.contains(string(h.input[:]), s)
}

// ── Tests ───────────────────────────────────────────────────────────────────

// The screen it has, live output, typing, size, an app relaunch, and closing the row.
@(test)
test_d1h_live_terminal :: proc(t: ^testing.T) {
	r := rig_open("live")
	defer rig_close(&r)
	pid := fh_child()
	defer fh_reap(pid)
	// A query in what was printed before: answered back then, never again.
	h := fh_start(r.dir, "s1", pid, 90, 28, "hello from before\r\n\x1b[6n\x1b[5;7Hmiddle")
	ts := rig_attach(&r, "dt1", "s1", cols = 80, rows = 24)
	testing.expect(t, ts != nil)
	ts.dterm_req_cols = 0 // as dterm_client_spawn does
	testing.expect(t, pump(ts, "middle"), "the screen it has")
	testing.expect_value(t, ts.primary.cols, 90) // 1.0's size until the pane asks for its own
	testing.expect_value(t, dterm_child_pid(dt_of("dt1")), pid)
	fh_print(h, "\r\nlive output\r\n")
	testing.expect(t, pump(ts, "live output"), "live output")
	time.sleep(30 * time.Millisecond)
	testing.expect(t, !fh_input_has(h, "R"), "an old query is not answered")
	fh_print(h, "\x1b[6n")
	testing.expect(t, wait_for(ts, h, proc(p: rawptr) -> bool {return fh_input_has((^Fake_Holder)(p), "R")}), "a live one is")

	sync.mutex_lock(&h.mu)
	h.partial = 3
	sync.mutex_unlock(&h.mu)
	term_write_str(ts, "abcdefgh\r")
	testing.expect(t, wait_for(ts, h, proc(p: rawptr) -> bool {return fh_input_has((^Fake_Holder)(p), "abcdefgh\r")}), "typing, a partly taken frame continued once")

	dterm_client_request_resize(ts, 100, 30)
	testing.expect(t, wait_for(ts, h, proc(p: rawptr) -> bool {return (^Fake_Holder)(p).cols == 100 && (^Fake_Holder)(p).rows == 30}), "the pane's size")
	testing.expect(t, pump(ts, "", 50))
	testing.expect_value(t, ts.primary.cols, 100)
	testing.expect(t, dterm_snapshots_equal(ts, dt_of("dt1").ts), "pane equals the daemon's copy")

	// The app relaunches: same process, output from meanwhile is there.
	rig_quit_app(ts)
	fh_print(h, "while the app was away\r\n")
	ts = rig_attach(&r, "dt1", "s1", cols = 100, rows = 30)
	testing.expect(t, pump(ts, "while the app was away"))
	testing.expect_value(t, dterm_child_pid(dt_of("dt1")), pid)

	// Closing the row ends the session there, as closing any terminal does.
	term_session_destroy(ts)
	testing.expect(t, wait_for(nil, h, proc(p: rawptr) -> bool {return (^Fake_Holder)(p).killed}), "closed row ends it")
	fh_stop(h)
}

// Connections, the daemon's own upgrade, a restart of the daemon: the same process, no gap.
@(test)
test_d1h_survives_daemon :: proc(t: ^testing.T) {
	r := rig_open("surv")
	defer rig_close(&r)
	pid := fh_child()
	defer fh_reap(pid)
	h := fh_start(r.dir, "s1", pid, 80, 24, "line one\r\n")
	defer fh_stop(h)
	ts := rig_attach(&r, "dt1", "s1")
	testing.expect(t, pump(ts, "line one"))
	fh_print(h, "line two\r\n")
	testing.expect(t, pump(ts, "line two"))
	rig_quit_app(ts)

	testing.expect(t, dr_handoff(r.sock, r.state), "upgrade")
	testing.expect_value(t, len(g_dterm.terms), 1)
	testing.expect(t, g_dterm.terms[0].running && g_dterm.terms[0].d1 != nil, "connected again after the upgrade")
	fh_print(h, "line three\r\n")
	ts = rig_attach(&r, "dt1", "s1")
	testing.expect(t, pump(ts, "line three"))
	txt := dterm_plain_text(ts, context.temp_allocator)
	for s in ([]string{"line one", "line two", "line three"}) do testing.expectf(t, strings.count(txt, s) == 1, "%s once", s)
	testing.expect(t, h.resume_from > 0, "continues at the saved byte")
	rig_quit_app(ts)

	// The daemon is gone and starts anew (a crash, a logout): the row opens the same session.
	dterm_service_stop(false)
	fh_print(h, "line four\r\n")
	testing.expect(t, dterm_service_start(r.sock, r.state))
	g_dterm.index_dirty = true // saved again before the row was opened: still 1.0's
	dt_wake()
	time.sleep(50 * time.Millisecond)
	dterm_service_stop(false)
	testing.expect(t, dterm_service_start(r.sock, r.state))
	testing.expect_value(t, dt_of("dt1").d1_sid, "s1")
	ts = rig_attach(&r, "dt1", "s1")
	testing.expect(t, pump(ts, "line four"))
	testing.expect_value(t, dterm_child_pid(dt_of("dt1")), pid)
	txt = dterm_plain_text(ts, context.temp_allocator)
	testing.expect(t, strings.count(txt, "line two") == 1 && !strings.contains(txt, "Restored after"), "no restart note")
	testing.expect(t, !h.killed)
	rig_quit_app(ts)
}

// A huge log: only its newest part is parsed, and the final screen is right.
@(test)
test_d1h_bounded_replay :: proc(t: ^testing.T) {
	r := rig_open("big")
	defer rig_close(&r)
	pid := fh_child()
	defer fh_reap(pid)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 60_000 {
		if i % 50 == 0 do strings.write_string(&sb, "\x1b[H\x1b[2J\x1b[31m")
		fmt.sbprintf(&sb, "frame row %d %s\r\n", i, "........................................................................")
	}
	strings.write_string(&sb, "\x1b[H\x1b[2J\x1b[0mFINAL SCREEN\r\n\x1b[10;10Hhere")
	testing.expect(t, strings.builder_len(sb) > D1_REPLAY_MAX + (1 << 20))
	h := fh_start(r.dir, "s1", pid, 100, 24, strings.to_string(sb), base = 1 << 33, epoch = 1 << 33)
	defer fh_stop(h)
	start := time.tick_now()
	ts := rig_attach(&r, "dt1", "s1", cols = 100)
	testing.expect(t, pump(ts, "FINAL SCREEN"))
	fmt.printfln("d1 replay of a %.1f MB log: %.0f ms", f64(strings.builder_len(sb)) / (1 << 20), time.duration_milliseconds(time.tick_since(start)))
	want := term_session_create(100, 24)
	defer term_session_destroy(want)
	term_feed(want, transmute([]u8)strings.to_string(sb), 0)
	same := true
	for y in 0 ..< 24 do for x in 0 ..< 100 do same &&= ts.primary.cells[y * 100 + x] == want.primary.cells[y * 100 + x]
	testing.expect(t, same, "the visible screen is cell for cell what the whole log gives")
	testing.expect(t, ts.primary.cur_x == want.primary.cur_x && ts.primary.cur_y == want.primary.cur_y, "cursor")
	rig_quit_app(ts)
}

// Both apps show it: the one in use sets the size; alone, this pane does.
@(test)
test_d1h_size_side_by_side :: proc(t: ^testing.T) {
	r := rig_open("size")
	defer rig_close(&r)
	pid := fh_child()
	defer fh_reap(pid)
	h := fh_start(r.dir, "s1", pid, 70, 20, "text\r\n")
	defer fh_stop(h)
	g_d1_app_override = 1
	ts := rig_attach(&r, "dt1", "s1")
	testing.expect(t, pump(ts, "text"))
	dterm_client_request_resize(ts, 120, 40)
	testing.expect(t, pump(ts, "", 100))
	testing.expect_value(t, h.resizes, 0) // 1.0's app has it
	testing.expect_value(t, ts.primary.cols, 70)
	dterm_client_meta(ts, `{"focus":true}`)
	testing.expect(t, wait_for(ts, h, proc(p: rawptr) -> bool {return (^Fake_Holder)(p).cols == 120}), "focused here: this size")
	testing.expect(t, wait_for(ts, dt_of("dt1"), proc(p: rawptr) -> bool {return (^Dterm)(p).d1.pend_kind == 0}))
	// 1.0 takes it back: the pane shows 1.0's size.
	sync.mutex_lock(&h.mu)
	h.cols, h.rows = 66, 18
	sync.mutex_unlock(&h.mu)
	fh_print(h, "\x1b[2J\x1b[Hredrawn\r\n")
	testing.expect(t, wait_for(ts, ts, proc(p: rawptr) -> bool {return (^Term_Session)(p).primary.cols == 66}), "1.0 resized it")
	testing.expect(t, pump(ts, "redrawn"))
	n := h.resizes
	testing.expect(t, pump(ts, "", 300))
	testing.expect_value(t, h.resizes, n) // no fight over the size
	// 1.0's app goes: this pane's size applies without a click.
	g_d1_app_override = -1
	d1h_poke()
	testing.expect(t, wait_for(ts, h, proc(p: rawptr) -> bool {return (^Fake_Holder)(p).cols == 120 && (^Fake_Holder)(p).rows == 40}), "alone: this size")
	rig_quit_app(ts)
}

@(private = "file")
exit_mark :: proc(js: string) -> string {
	return fmt.tprintf("%s%s\x07", D1_EXIT_MARK, base64.encode(transmute([]u8)js, allocator = context.temp_allocator))
}

// How a session ends: quit inside 1.0's wrapper = a shell in the same tab; ended by itself; killed
// = the conversation goes on in a terminal of this app, once, with nothing to press.
@(test)
test_d1h_ends :: proc(t: ^testing.T) {
	r := rig_open("ends")
	defer rig_close(&r)
	pid := fh_child()
	h := fh_start(r.dir, "s1", pid, 80, 24, "agent\r\n")
	ts := rig_attach(&r, "dt1", "s1")
	testing.expect(t, pump(ts, "agent"))
	fh_print(h, "bye\r\n\x1b]6973;agent-")
	fh_print(h, "exit;0\x07$ ")
	testing.expect(t, wait_for(ts, ts, proc(p: rawptr) -> bool {return dt_of("dt1").agent == .Shell}), "a shell now")
	testing.expect(t, pump(ts, "$") && !ts.exited && dt_of("dt1").d1 != nil, "same terminal")
	testing.expect_value(t, dt_of("dt1").resume, "")
	// That shell exits by itself.
	fh_print(h, exit_mark(`{"reason":"exited","code":3}`))
	fh_reap(pid)
	fh_stop(h)
	testing.expect(t, wait_for(ts, ts, proc(p: rawptr) -> bool {return (^Term_Session)(p).exited}), "ended")
	testing.expect_value(t, ts.exit_code, 3)
	testing.expect(t, !strings.contains(dterm_plain_text(ts, context.temp_allocator), "dirijor-exit"), "the record is not output")
	term_session_destroy(ts)

	// Killed while 1.0 is gone.
	pid = fh_child()
	h = fh_start(r.dir, "s2", pid, 80, 24, "working\r\n")
	ts = rig_attach(&r, "dt2", "s2")
	testing.expect(t, pump(ts, "working"))
	fh_print(h, exit_mark(`{"reason":"signaled","signal":15}`))
	fh_reap(pid)
	fh_stop(h)
	testing.expect(t, pump(ts, "runs-here-now"), "goes on here")
	txt := dterm_plain_text(ts, context.temp_allocator)
	testing.expect(t, strings.contains(txt, "working") && strings.contains(txt, "Reopened from Diri 1.0."), "with what was on screen")
	testing.expect(t, dt_of("dt2").d1 == nil && dt_of("dt2").ts.pid > 0)
	term_session_destroy(ts)
}

// 1.0 restarts a session itself (switching accounts): the terminal goes on with that process.
@(test)
test_d1h_restarted_by_engine :: proc(t: ^testing.T) {
	r := rig_open("again")
	defer rig_close(&r)
	eng := diri_uds_listen(fmt.ctprintf("%s/daemon.sock", r.dir)) // 1.0's Engine runs
	defer diri_fd_close(eng)
	pid := fh_child()
	h := fh_start(r.dir, "s1", pid, 80, 24, "first run\r\n")
	ts := rig_attach(&r, "dt1", "s1")
	testing.expect(t, pump(ts, "first run"))
	fh_print(h, "\x1b[6n")
	testing.expect(t, pump(ts, "", 60))
	testing.expect(t, !fh_input_has(h, "R"), "1.0's Engine answers queries while it runs")
	fh_print(h, exit_mark(`{"reason":"signaled","signal":15}`))
	fh_reap(pid)
	fh_stop(h)
	testing.expect(t, pump(ts, "", 300))
	testing.expect(t, !ts.exited && !strings.contains(dterm_plain_text(ts, context.temp_allocator), "runs-here-now"), "waits for it")
	pid2 := fh_child()
	defer fh_reap(pid2)
	h = fh_start(r.dir, "s1", pid2, 80, 24, "second run\r\n")
	defer fh_stop(h)
	testing.expect(t, pump(ts, "second run"))
	testing.expect_value(t, dterm_child_pid(dt_of("dt1")), pid2)
	rig_quit_app(ts)
}

// Holders from older 1.0 builds: no output stream, or one that starts at the live end.
@(test)
test_d1h_older_holders :: proc(t: ^testing.T) {
	r := rig_open("old")
	defer rig_close(&r)
	pid := fh_child()
	defer fh_reap(pid)
	h := fh_start(r.dir, "s1", pid, 80, 24, "old one\r\n")
	defer fh_stop(h)
	h.old = true
	ts := rig_attach(&r, "dt1", "s1")
	testing.expect(t, pump(ts, "old one"))
	fh_print(h, "from the log\r\n")
	testing.expect(t, pump(ts, "from the log"), "its log is followed")
	term_write_str(ts, "typed here")
	testing.expect(t, wait_for(ts, h, proc(p: rawptr) -> bool {return fh_input_has((^Fake_Holder)(p), "typed here")}), "typing, one request per write")
	dterm_client_request_resize(ts, 111, 33)
	testing.expect(t, wait_for(ts, h, proc(p: rawptr) -> bool {return (^Fake_Holder)(p).cols == 111}))
	fh_print(h, "after\r\n")
	testing.expect(t, pump(ts, "after"))
	rig_quit_app(ts)

	h2 := fh_start(r.dir, "s2", pid, 80, 24, "two\r\n")
	defer fh_stop(h2)
	h2.from_end = true
	ts = rig_attach(&r, "dt2", "s2")
	testing.expect(t, pump(ts, "two"))
	fh_print(h2, "three\r\n")
	testing.expect(t, pump(ts, "three"))
	testing.expect_value(t, strings.count(dterm_plain_text(ts, context.temp_allocator), "two"), 1)
	rig_quit_app(ts)
}

// The sockets' folder was deleted under a running session: what it prints still shows, and no
// second process starts. Once it ends, the conversation goes on here.
@(test)
test_d1h_wiped_folder :: proc(t: ^testing.T) {
	r := rig_open("wiped")
	defer rig_close(&r)
	pid := fh_child()
	h := fh_start(r.dir, "s1", pid, 80, 24, "still running\r\n")
	os.remove(fmt.tprintf("%s/holders/s1.sock", r.dir))
	ts := rig_attach(&r, "dt1", "s1")
	testing.expect(t, pump(ts, "still running"))
	fh_print(h, "and printing\r\n")
	testing.expect(t, pump(ts, "and printing"))
	term_write_str(ts, "lost")
	testing.expect(t, pump(ts, "", 100))
	testing.expect(t, !strings.contains(dterm_plain_text(ts, context.temp_allocator), "runs-here-now"), "one process")
	testing.expect(t, dterm_child_pid(dt_of("dt1")) == pid)
	fh_reap(pid)
	testing.expect(t, pump(ts, "runs-here-now"), "goes on here")
	fh_stop(h)
	term_session_destroy(ts)
}

// Gone sessions start here: no holder, or a record whose pid is another process now.
@(test)
test_d1h_gone_and_reused_pid :: proc(t: ^testing.T) {
	r := rig_open("gone")
	defer rig_close(&r)
	ts := rig_attach(&r, "dt1", "nosuch")
	testing.expect(t, pump(ts, "runs-here-now"))
	term_session_destroy(ts)

	pid := fh_child()
	defer fh_reap(pid)
	fh_write_child(r.dir, "s2", pid, 0, birth_off = -500) // that pid started at another time
	testing.expect(t, !d1h_live(r.dir, "s2"))
	testing.expect_value(t, d1h_sid_for_pid(r.dir, pid), "")
	ts = rig_attach(&r, "dt2", "s2")
	testing.expect(t, pump(ts, "runs-here-now"))
	term_session_destroy(ts)
	code: i32
	testing.expect_value(t, diri_proc_wait_nonblock(pid, &code), 0) // the other process was left alone

	fh_write_child(r.dir, "s3", pid, 0)
	testing.expect(t, d1h_live(r.dir, "s3"))
	testing.expect_value(t, d1h_sid_for_pid(r.dir, pid), "s3")
	testing.expect(t, !d1h_live(r.dir, "../s3") && !d1h_live(r.dir, "manager-v3"))
}

// 1.0 rewrites a log that grew too long to a smaller file with a later base.
@(test)
test_d1h_log_rotated :: proc(t: ^testing.T) {
	r := rig_open("rot")
	defer rig_close(&r)
	pid := fh_child()
	defer fh_reap(pid)
	h := fh_start(r.dir, "s1", pid, 80, 24, "early text that will be cut\r\n")
	defer fh_stop(h)
	h.old = true // followed through the log
	ts := rig_attach(&r, "dt1", "s1")
	testing.expect(t, pump(ts, "early text"))
	rig_rotate :: proc(h: ^Fake_Holder, keep: string, base: u64) {
		hdr: [16]u8
		hdr[0], hdr[1], hdr[2], hdr[3], hdr[7] = 0x44, 0x49, 0x52, 0x4a, 1
		for i in 0 ..< 8 do hdr[8 + i] = u8(base >> uint(56 - i * 8))
		tmp := fmt.tprintf("%s/logs/tmp", h.dir)
		_ = os.write_entire_file(tmp, transmute([]u8)strings.concatenate({string(hdr[:]), keep}, context.temp_allocator))
		_ = posix.rename(strings.clone_to_cstring(tmp, context.temp_allocator), fmt.ctprintf("%s/logs/%s.bin", h.dir, h.sid))
	}
	rig_rotate(h, "\x1b[H\x1b[2Jafter the cut\r\n", 5000)
	testing.expect(t, pump(ts, "after the cut"))
	fh_print(h, "and on\r\n")
	testing.expect(t, pump(ts, "and on"))
	rig_quit_app(ts)
}

// 1.0 had paused it (SIGSTOP): opening it, or the Engine's end, lets it run.
@(test)
test_d1h_resumes_paused :: proc(t: ^testing.T) {
	r := rig_open("paus")
	defer rig_close(&r)
	// Stopped before it is running its script, it may not stay stopped: macOS loses a SIGSTOP sent
	// while the child is still between fork and exec (a busy Mac makes that window long). 1.0 only
	// pauses agents that run, so wait until the shell does.
	up := fmt.tprintf("%s/up", r.dir)
	pid := fh_child(fmt.tprintf("echo >'%s'; while :; do sleep 1; done", up))
	defer fh_reap(pid)
	for i := 0; i < 5000 && !os.exists(up); i += 1 do time.sleep(2 * time.Millisecond)
	if !testing.expect(t, os.exists(up), "the shell runs") do return
	h := fh_start(r.dir, "s1", pid, 80, 24, "idle\r\n")
	defer fh_stop(h)
	stopped :: proc(pid: i32, want: bool) -> bool {
		for _ in 0 ..< 2500 { // 5 s: CI's Macs are slow to deliver signals
			if _, s, _ := d1h_pid_birth(pid); s == want do return true
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	_ = posix.kill(posix.pid_t(pid), .SIGSTOP)
	testing.expect(t, stopped(pid, true))
	testing.expect_value(t, d1h_resume_paused(r.dir), 1)
	testing.expect(t, stopped(pid, false))
	testing.expect_value(t, d1h_resume_paused(r.dir), 0)
	_ = posix.kill(posix.pid_t(pid), .SIGSTOP)
	testing.expect(t, stopped(pid, true))
	ts := rig_attach(&r, "dt1", "s1")
	testing.expect(t, pump(ts, "idle"))
	testing.expect(t, stopped(pid, false), "opened: it runs")
	rig_quit_app(ts)
}

// A migrated row end to end: layout keeps the session id, a live session attaches instead of
// resuming, one that ended resumes.
@(test)
test_d1h_row :: proc(t: ^testing.T) {
	r := rig_open("row")
	defer rig_close(&r)
	dterm_client_set_daemon_sock(r.sock)
	defer dterm_client_set_daemon_sock("")
	pid := fh_child()
	h := fh_start(r.dir, "sess-1", pid, 80, 24, "the same terminal\r\n")
	app := dr_app()
	defer free(app)
	conv := "0c9dab11-1111-4a11-8a11-00000000d1d1"
	i := dr_row(app, "term-1", conv, "dtrow0000001", 40)
	a := &app.agents[i]
	row_terminal(a).d1_sid_len = copy(row_terminal(a).d1_sid_buf[:], "sess-1")
	sb := strings.builder_make(context.temp_allocator)
	layout_write_agent(app, &sb, i)
	testing.expect(t, strings.contains(strings.to_string(sb), `"d1_sid":"sess-1"`), "saved with the row")
	testing.expect(t, !dup_resume_blocks_spawn(app, i, conv), "attaches")
	ts := ensure_terminal_spawned(app, i)
	testing.expect(t, ts != nil && pump(ts, "the same terminal"))
	testing.expect_value(t, row_dup_pid(a), 0)
	testing.expect_value(t, dterm_child_pid(g_dterm.terms[0]), pid)
	term_session_destroy(ts)
	app.terms[row_terminal(a).slot.?] = nil
	row_terminal(a).slot = nil
	testing.expect(t, wait_for(nil, h, proc(p: rawptr) -> bool {return (^Fake_Holder)(p).killed}))
	fh_reap(pid)
	fh_stop(h)
	testing.expect(t, !d1h_row_attaches(a), "ended: an ordinary resume")
}

// ── Stopping 1.0's Engine (d1_engine_stop.odin) ─────────────────────────────

@(private = "file")
Fake_Engine :: struct {
	lfd:  i32,
	pid:  i32,
	th:   ^thread.Thread,
	asks: int, // daemon.shutdown requests
	stop: bool,
}

@(private = "file")
fe_loop :: proc(th: ^thread.Thread) {
	e := (^Fake_Engine)(th.data)
	for !sync.atomic_load(&e.stop) {
		pfd := posix.pollfd{fd = posix.FD(e.lfd), events = {.IN}}
		if posix.poll(&pfd, 1, 10) <= 0 do continue
		fd := posix.accept(posix.FD(e.lfd), nil, nil)
		if fd < 0 do continue
		rfd := posix.pollfd{fd = fd, events = {.IN}}
		buf: [512]u8
		if posix.poll(&rfd, 1, 100) > 0 {
			n := posix.read(fd, &buf[0], len(buf))
			if n > 0 && strings.contains(string(buf[:n]), "daemon.shutdown") {
				sync.atomic_add(&e.asks, 1)
				fh_say(i32(fd), "{\"id\":1,\"ok\":{}}\n")
			}
		}
		posix.close(fd)
	}
}

@(private = "file")
fe_start :: proc(dir: string) -> ^Fake_Engine {
	e := new(Fake_Engine, runtime.heap_allocator())
	e.lfd = diri_uds_listen(fmt.ctprintf("%s/daemon.sock", dir))
	e.pid = fh_child()
	e.th = thread.create(fe_loop)
	e.th.data = e
	e.th.init_context = runtime.default_context()
	thread.start(e.th)
	return e
}

@(private = "file")
fe_stop :: proc(dir: string, e: ^Fake_Engine) {
	sync.atomic_store(&e.stop, true)
	thread.join(e.th)
	thread.destroy(e.th)
	diri_fd_close(e.lfd)
	os.remove(fmt.tprintf("%s/daemon.sock", dir))
	fh_reap(e.pid)
	free(e, runtime.heap_allocator())
}

@(private = "file")
sched_db :: proc(dir: string, recs: ..string) {
	db: Sqlite3
	if sqlite3_open_v2(fmt.ctprintf("%s/%s", dir, D1_SCHED_DB), &db, c.int(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE), nil) != SQLITE_OK do return
	defer sqlite3_close_v2(db)
	run :: proc(db: Sqlite3, sql: string) {
		st: Sqlite3_Stmt
		sqlite3_prepare_v2(db, strings.clone_to_cstring(sql, context.temp_allocator), -1, &st, nil)
		sqlite3_step(st)
		sqlite3_finalize(st)
	}
	run(db, "CREATE TABLE IF NOT EXISTS schedules_v1 (id TEXT PRIMARY KEY, record TEXT NOT NULL)")
	run(db, "DELETE FROM schedules_v1")
	for rec in recs {
		s, _ := d1_sched_from_json(rec, context.temp_allocator)
		run(db, fmt.tprintf("INSERT INTO schedules_v1 VALUES ('%s', '%s')", s.id, rec))
	}
}

@(test)
test_d1_engine_stop :: proc(t: ^testing.T) {
	r := rig_open("stop")
	defer rig_close(&r)
	NOW :: i64(1796760000)
	e := fe_start(r.dir)
	d := new(Daemon)
	defer free(d)
	d.listen_fd = -1
	store_state_init(&d.state)
	d.schedules.zone = Sched_Zone{offset = proc(t: i64, _: rawptr) -> i64 {return 0}}
	d.schedules.now_override = NOW
	sched_engine_init(&d.schedules, fmt.tprintf("%s/journal", r.dir), "")
	d.schedules.no_fsync = true
	defer {
		d1_takeover_close(d)
		sched_engine_destroy(&d.schedules)
		store_state_destroy(&d.state)
		delete(d.clients)
	}
	cron :: proc(id, extra: string) -> string {
		return fmt.tprintf(`{{"id":"%s","title":"t","when":{{"kind":"cron","expr":"0 9 * * *"}},"spawn":{{"kind":{{"claudeCode":{{}}}},"cwd":"/x","initialPrompt":"p"}},"enabled":true,"createdAt":1.0,"revision":1%s}}`, id, extra)
	}
	sched_db(r.dir, cron("sched_a", fmt.tprintf(`,"nextDue":%d000.0`, NOW + 3600)))
	d.d1.test_pid = e.pid
	d.d1.test_grace = 10
	g_d1_app_override = 1
	d1_takeover_boot(d, r.dir, true)
	testing.expect_value(t, d.d1.pid, e.pid)

	// 1.0's app runs: the Engine is left alone, however long.
	for k in 0 ..< 5 {
		d.schedules.now_override = NOW + i64(k) * 100
		_ = d1_stop_consider(d)
	}
	testing.expect_value(t, sync.atomic_load(&e.asks), 0)

	// The app is gone: the grace first, then one request.
	g_d1_app_override = -1
	d.schedules.now_override = NOW
	testing.expect_value(t, d1_stop_consider(d), 10)
	d.schedules.now_override = NOW + 5
	testing.expect_value(t, d1_stop_consider(d), 5)
	testing.expect_value(t, sync.atomic_load(&e.asks), 0)

	// A schedule about to run, or a run just claimed: not now.
	d.schedules.now_override = NOW + 11
	sched_db(r.dir, cron("sched_a", fmt.tprintf(`,"nextDue":%d000.0`, NOW + 15)))
	testing.expect_value(t, d1_stop_consider(d), 10)
	sched_db(r.dir, cron("sched_a", fmt.tprintf(`,"nextDue":%d000.0,"runs":[{{"dueAt":%d000.0,"firedAt":%d000.0,"outcome":"onTime"}}]`, NOW + 86400, NOW + 5, NOW + 5)))
	testing.expect_value(t, d1_stop_consider(d), 10)
	testing.expect_value(t, sync.atomic_load(&e.asks), 0)

	// A folder trigger is on: Odin has none, so the Engine stays.
	sched_db(r.dir, `{"id":"sched_h","title":"w","when":{"kind":"files","folder":"/Users/me/Inbox"},"spawn":{"kind":{"claudeCode":{}},"cwd":"/x","initialPrompt":"x"},"enabled":true,"createdAt":1.0,"revision":1}`)
	testing.expect_value(t, d1_stop_consider(d), 0)
	testing.expect_value(t, sync.atomic_load(&e.asks), 0)

	sched_db(r.dir, cron("sched_a", fmt.tprintf(`,"nextDue":%d000.0`, NOW + 3600)))
	_ = d1_stop_consider(d)
	testing.expect_value(t, sync.atomic_load(&e.asks), 1)

	// It exits: agents it had paused run on, and the schedule is this app's.
	pid := fh_child("while :; do sleep 1; done")
	defer fh_reap(pid)
	h := fh_start(r.dir, "s1", pid, 80, 24, "x")
	defer fh_stop(h)
	_ = posix.kill(posix.pid_t(pid), .SIGSTOP)
	for _ in 0 ..< 400 {
		if _, s, _ := d1h_pid_birth(pid); s do break
		time.sleep(2 * time.Millisecond)
	}
	fe_stop(r.dir, e)
	for _ in 0 ..< 200 {
		fds := [1]i32{d.d1.kq}
		ready := [1]u8{0}
		if diri_fd_poll(raw_data(fds[:]), 1, 50, raw_data(ready[:])) > 0 do d1_takeover_ready(d)
		i := sched_find(&d.schedules, d1_odin_id("sched_a"))
		if i >= 0 && !d.schedules.list[i].paused do break
	}
	i := sched_find(&d.schedules, d1_odin_id("sched_a"))
	testing.expect(t, i >= 0 && !d.schedules.list[i].paused, "the schedule runs here")
	_, stopped, _ := d1h_pid_birth(pid)
	testing.expect(t, !stopped, "the paused agent runs")
}

// The pane of a session that runs in a real Diri 1.0 holder, as a PNG. Opt-in, with a scratch 1.0
// folder (see scripts/d1_live_e2e.py): -define:D1_PNG_AS=<folder> -define:D1_PNG_SID=<session>
// -define:D1_PNG_OUT=<file.png>. It only looks: the session keeps running.
D1_PNG_AS  :: #config(D1_PNG_AS, "")
D1_PNG_SID :: #config(D1_PNG_SID, "")
D1_PNG_OUT :: #config(D1_PNG_OUT, "")

@(test)
test_d1h_png :: proc(t: ^testing.T) {
	when len(D1_PNG_AS) > 0 {
		r := rig_open("png")
		defer rig_close(&r)
		g_d1_dir_override = D1_PNG_AS
		ts := rig_attach(&r, "dt1", D1_PNG_SID, .Codex, 100, 30)
		testing.expect(t, ts != nil && pump(ts, "", 1500))
		if ts == nil do return
		W, H :: f32(900), f32(640)
		testing.expect(t, diri_os_headless_init(2.0, 1.0))
		th := theme_build(.Neutral, true, false)
		for _ in 0 ..< 2 {
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl := Draw_List{quads = quads, cap = qcap}
			draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
			_ = draw_terminal_pane(&dl, ts, Rect{0, 0, W, H}, true, &th, 1)
			_ = pump(ts, "", 300) // the pane's size goes to the holder; the program draws again
			bg := th.surfaces[0]
			bg[3] = 1
			testing.expect(t, diri_os_headless_render_png(D1_PNG_OUT, dl.count, W, H, &bg[0]))
		}
		rig_quit_app(ts)
	}
}
