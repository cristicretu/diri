package diri

// App side of daemon-owned terminals (dterm_daemon.odin). The pane's Term_Session is a copy of
// the daemon's: it starts from the daemon's snapshot and parses the same output bytes, so it
// renders, selects and scrolls exactly as a local terminal. Typing and pastes go to the daemon;
// replies to the program's queries (cursor position, colors) come from the daemon's copy only.
// The copy is resized when the daemon says it resized, at that exact point in the output.
//
// When the connection drops (daemon upgrade or restart) the pane reconnects and takes a fresh
// snapshot; it never ends the terminal. Closing a row ends it; quitting the app doesn't.

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/posix"

DTERM_RETRY_S :: 0.2
DTERM_MAX_FAILS :: 3 // connections refused before any snapshot: the daemon can't run it

g_dterm_quitting: bool       // the app is quitting: leave every terminal running in the daemon
g_dterm_client_watch := true // tests read the connection directly
g_bench_snapshots: int // snapshots applied (benches: the first is the attach)
g_dterm_sock: string         // "<daemon sock>.term"; empty = terminals run in the app (no daemon)

dterm_client_set_daemon_sock :: proc(daemon_sock: string) {
	delete(g_dterm_sock)
	g_dterm_sock = len(daemon_sock) > 0 ? dterm_sock_path(daemon_sock) : ""
}

dterm_new_id :: proc(buf: []u8) -> string {
	b: [8]u8
	crypto.rand_bytes(b[:]) // the system's random source; Windows has no /dev/urandom
	return fmt.bprintf(buf, "dt%02x%02x%02x%02x%02x%02x%02x%02x", b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7])
}

@(private = "file")
dc_connect :: proc(sock: string) -> i32 {
	fd := diri_uds_connect(strings.clone_to_cstring(sock, context.temp_allocator))
	if fd < 0 do return -1
	diri_fd_set_cloexec(fd, 1)
	big: i32 = 1 << 20
	setsockopt(fd, 0xffff, 0x1001, &big, 4) // SOL_SOCKET, SO_SNDBUF
	setsockopt(fd, 0xffff, 0x1002, &big, 4) // SO_RCVBUF
	return fd
}

@(private = "file")
dc_send_hello :: proc(ts: ^Term_Session, fd: i32, keep_size := false) -> bool {
	line := keep_size \
		? fmt.tprintf("%s,\"cols\":%d,\"rows\":%d,\"keep_size\":true,\"dark\":%v,\"links\":%d,\"clusters\":1}}\n", ts.dterm_hello, ts.primary.cols, ts.primary.rows, ts.dark_mode_hint, TERM_MAX_HYPERLINKS) \
		: fmt.tprintf("%s,\"cols\":%d,\"rows\":%d,\"dark\":%v,\"links\":%d,\"clusters\":1}}\n", ts.dterm_hello, ts.primary.cols, ts.primary.rows, ts.dark_mode_hint, TERM_MAX_HYPERLINKS)
	return diri_fd_write_all(fd, raw_data(line), i32(len(line))) == 0
}

// Points `ts` at daemon terminal `id`, creating it there (agent, cwd, resume) when it doesn't exist.
// False when the daemon can't be reached; the caller then runs the terminal in the app.
// When `keep_size` is true, an existing daemon terminal keeps its current size until the pane draws
// and asks for a resize — avoiding a transient shrink to a placeholder size before layout runs.
dterm_client_attach :: proc(ts: ^Term_Session, sock, id: string, agent: Tui_Agent_Kind, cwd, resume, meta: string, d1_sid := "", keep_size := false) -> bool {
	if len(sock) == 0 || len(id) == 0 do return false
	fd := dc_connect(sock)
	if fd < 0 do return false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"term_attach","create":true,"id":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"agent":`)
	json_write_str(&sb, fmt.tprint(agent))
	strings.write_string(&sb, `,"cwd":`)
	json_write_str(&sb, cwd)
	strings.write_string(&sb, `,"resume":`)
	json_write_str(&sb, resume)
	strings.write_string(&sb, `,"meta":`)
	json_write_str(&sb, meta)
	if len(d1_sid) > 0 { // runs in Diri 1.0: the daemon attaches to it there (d1_holder.odin)
		strings.write_string(&sb, `,"d1":`)
		json_write_str(&sb, d1_sid)
	}
	delete(ts.dterm_hello)
	ts.dterm_hello = strings.clone(strings.to_string(sb))
	sent := false
	if len(ts.open_argv) > 0 { // open_handler.odin: only this first attach says what to run
		plain := ts.dterm_hello
		open_argv_write_json(&sb, ts.open_argv)
		ts.dterm_hello = strings.to_string(sb)
		sent = dc_send_hello(ts, fd, keep_size)
		ts.dterm_hello = plain
	} else {
		sent = dc_send_hello(ts, fd, keep_size)
	}
	if !sent {
		diri_fd_close(fd)
		return false
	}
	term_clear_open_argv(ts)
	term_end_mark_spawn(ts)
	ts.dterm = true
	ts.master_fd = fd
	ts.pid = -1
	ts.launch_agent = agent
	ts.agent_kind = agent
	ts.launch_cwd_len = copy(ts.launch_cwd_buf[:], cwd)
	ts.dterm_req_cols, ts.dterm_req_rows = ts.primary.cols, ts.primary.rows
	if keep_size || len(d1_sid) > 0 do ts.dterm_req_cols, ts.dterm_req_rows = 0, 0 // keeps its size until the pane asks for one
	ts.dterm_dark = ts.dark_mode_hint ? 1 : 0
	if g_dterm_client_watch do diri_os_watch_extra_fd(fd)
	return true
}

@(private = "file")
dc_send :: proc(ts: ^Term_Session, kind: Dterm_Frame, payload: []u8) {
	if ts.master_fd < 0 do return
	f := make([dynamic]u8, 0, len(payload) + DTERM_FRAME_HEADER, context.temp_allocator)
	dterm_frame_write(&f, kind, payload)
	if diri_fd_write_all(ts.master_fd, raw_data(f[:]), i32(len(f))) != 0 {
		dc_lost(ts) // a frame cut short would desync the stream: start over with a snapshot
	}
}

dterm_client_input :: proc(ts: ^Term_Session, data: []u8) {
	dc_send(ts, .Input, data)
	term_fg_note_input(ts)
}

dterm_client_request_resize :: proc(ts: ^Term_Session, cols, rows: int) {
	if cols == ts.dterm_req_cols && rows == ts.dterm_req_rows do return
	ts.dterm_req_cols, ts.dterm_req_rows = cols, rows
	p := dterm_u16_pair(cols, rows)
	dc_send(ts, .Resize, p[:])
}

// json fields for the daemon's record, e.g. {"closed":true}
dterm_client_meta :: proc(ts: ^Term_Session, js: string) {
	if ts == nil || !ts.dterm do return
	dc_send(ts, .Meta, transmute([]u8)js)
}

// The pane's Restart on an ended terminal: a login shell in the same place, on the daemon.
dterm_client_restart :: proc(ts: ^Term_Session) {
	term_reset_for_new_process(ts)
	term_end_mark_spawn(ts)
	ts.launch_agent = .Shell
	ts.agent_kind = .Shell
	dc_send(ts, .Restart, nil)
}

// Pane going away. Ends the daemon's terminal, unless the app is quitting.
dterm_client_detach :: proc(ts: ^Term_Session) {
	if ts.master_fd >= 0 {
		if !g_dterm_quitting do dc_send(ts, .Close, nil)
		if ts.master_fd >= 0 {
			if g_dterm_client_watch do diri_os_unwatch_extra_fd(ts.master_fd)
			diri_fd_close(ts.master_fd)
		}
	}
	ts.master_fd = -1
	ts.dterm = false
}

@(private = "file")
dc_lost :: proc(ts: ^Term_Session) {
	if ts.master_fd >= 0 {
		if g_dterm_client_watch do diri_os_unwatch_extra_fd(ts.master_fd)
		diri_fd_close(ts.master_fd)
		ts.master_fd = -1
	}
	clear(&ts.dterm_rx)
	if !ts.dterm_got_snap do ts.dterm_fails += 1
	ts.dterm_got_snap = false
	ts.dterm_retry_at = 0
	if ts.dterm_fails >= DTERM_MAX_FAILS {
		ts.dterm = false // nothing to reconnect to: the pane shows it ended
		ts.exited = true
		ts.exit_code = -1
	}
}

@(private = "file")
dc_reconnect :: proc(ts: ^Term_Session, now_sec: f64) {
	if ts.dterm_retry_at == 0 do ts.dterm_retry_at = now_sec // first try right away
	if now_sec < ts.dterm_retry_at {
		diri_os_request_render_after(f64(ts.dterm_retry_at - now_sec) * 1000 + 1)
		return
	}
	ts.dterm_retry_at = now_sec + DTERM_RETRY_S
	fd := dc_connect(g_dterm_sock)
	if fd < 0 {
		diri_os_request_render_after(f64(DTERM_RETRY_S) * 1000 + 1)
		return
	}
	if !dc_send_hello(ts, fd, keep_size = true) {
		diri_fd_close(fd)
		return
	}
	ts.master_fd = fd
	ts.dterm_req_cols, ts.dterm_req_rows = 0, 0 // the pane asks again if its size isn't this one
	ts.d1_focus = 0
	if g_dterm_client_watch do diri_os_watch_extra_fd(fd)
}

// term_session_poll for a daemon terminal. True when the screen changed.
dterm_client_poll :: proc(ts: ^Term_Session, now_sec: f64) -> bool {
	if ts.master_fd < 0 {
		if ts.dterm && len(g_dterm_sock) > 0 do dc_reconnect(ts, now_sec)
		if ts.master_fd < 0 do return false
	}
	dark: i8 = ts.dark_mode_hint ? 1 : 0
	if dark != ts.dterm_dark {
		ts.dterm_dark = dark
		dterm_client_meta(ts, dark == 1 ? `{"dark":true}` : `{"dark":false}`)
	}
	got := false
	buf: [65536]u8
	for i in 0 ..< 256 {
		if i > 0 && term_parse_budget_spent() { // the frame's parse budget (terminal_pty_read.odin); the first slice is always read
			if diri_os_fd_pending(ts.master_fd) > 0 do term_parse_rest_later() // term_pump.odin
			break
		}
		n := term_pty_read(ts.master_fd, term_parse_slice(buf[:]))
		if n > 0 {
			kn := int(n)
			if len(ts.dterm_rx) == 0 {
				off, g := dc_parse_frames(ts, buf[:kn], now_sec)
				if g do got = true
				if ts.master_fd >= 0 && off < kn do append(&ts.dterm_rx, ..buf[off:kn])
			} else {
				append(&ts.dterm_rx, ..buf[:kn])
				if dc_frames(ts, now_sec) do got = true
			}
		} else if len(ts.dterm_rx) > 0 {
			if dc_frames(ts, now_sec) do got = true
		}
		if n < 0 {
			dc_lost(ts)
			break
		}
		if n == 0 do break
	}
	return got
}

// Applies every complete frame in dterm_rx.
@(private = "file")
dc_frames :: proc(ts: ^Term_Session, now_sec: f64) -> (got: bool) {
	off, g := dc_parse_frames(ts, ts.dterm_rx[:], now_sec)
	got = g
	if off > 0 && ts.master_fd >= 0 {
		if off == len(ts.dterm_rx) do clear(&ts.dterm_rx)
		else do remove_range(&ts.dterm_rx, 0, off)
	}
	return
}

// Applies every complete frame in `data` and returns the bytes consumed.
@(private = "file")
dc_parse_frames :: proc(ts: ^Term_Session, data: []u8, now_sec: f64) -> (off: int, got: bool) {
	for {
		kind, payload, used, ok, bad := dterm_frame_next(data[off:])
		if bad {
			dc_lost(ts)
			return 0, got
		}
		if !ok do break
		off += used
		#partial switch kind {
		case .Data:
			ts.dterm_feeding = true
			term_feed_live(ts, payload, now_sec)
			ts.dterm_feeding = false
			got = true
		case .Snapshot:
			g_bench_snapshots += 1
			_ = dterm_snapshot_apply(ts, payload)
			ts.dterm_got_snap = true
			ts.dterm_fails = 0
			ts.exited = false
			ts.last_output_sec = now_sec
			got = true
		case .Exit:
			ts.exited = true
			ts.sync_output = false
			ts.implicit_sync = false
			ts.has_sync_snapshot = false
			if len(payload) >= 4 do ts.exit_code = i32(u32(payload[0]) | u32(payload[1]) << 8 | u32(payload[2]) << 16 | u32(payload[3]) << 24)
			got = true
		case .Fg:
			clear(&ts.dterm_fg)
			append(&ts.dterm_fg, ..payload)
		case .Resize_Ack:
			if c, r, ok2 := dterm_read_u16_pair(payload); ok2 {
				ts.headless_resize = true
				term_session_resize(ts, c, r)
				ts.headless_resize = false
				got = true
			}
		case .Info:
			dc_info(ts, payload)
			got = true
		}
	}
	return
}

// The daemon started a different program in this terminal (an agent quit to its shell).
@(private = "file")
dc_info :: proc(ts: ^Term_Session, payload: []u8) {
	v, err := json.parse(payload, allocator = context.temp_allocator)
	if err != .None do return
	o, is_obj := v.(json.Object)
	if !is_obj do return
	agent := dterm_agent_from_name(json_obj_str(o, "agent", "Shell"))
	if json_obj_bool(o, "respawned", false) {
		if agent == .Shell do usage_terminal_fell_back(ts.launch_agent, term_end_now() - ts.end.spawn_s) // analytics_usage.odin
		term_reset_for_new_process(ts)
		term_end_mark_spawn(ts)
	}
	ts.launch_agent = agent
	ts.agent_kind = agent
}

// term_fg_tick for a daemon terminal: applies the daemon's latest report. True when it changed.
dterm_client_fg_tick :: proc(ts: ^Term_Session, now_sec: f64) -> bool {
	if len(ts.dterm_fg) == 0 do return false
	defer clear(&ts.dterm_fg)
	v, err := json.parse(ts.dterm_fg[:], allocator = context.temp_allocator)
	if err != .None do return false
	o := v.(json.Object) or_return
	arr, _ := o["argv"].(json.Array)
	argv := make([]string, len(arr), context.temp_allocator)
	for a, i in arr do argv[i], _ = a.(json.String)
	return remote_fg_apply(ts, i32(json_obj_int(o, "pid", -1)), json_obj_str(o, "exe", ""), argv, json_obj_str(o, "cwd", ""), now_sec)
}

// One-shot request on the terminal socket (term_list, term_text). Empty on failure.
dterm_request :: proc(sock: string, line: string, allocator := context.allocator) -> string {
	fd := dc_connect(sock)
	if fd < 0 do return ""
	defer diri_fd_close(fd)
	l := fmt.tprintf("%s\n", line)
	if diri_fd_write_all(fd, raw_data(l), i32(len(l))) != 0 do return ""
	out := make([dynamic]u8, 0, 4096, context.temp_allocator)
	buf: [16384]u8
	for _ in 0 ..< 400 { // up to ~2 s
		pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
		_ = posix.poll(&pfd, 1, 5)
		n := diri_fd_read_nonblock(fd, &buf[0], i32(len(buf)))
		if n > 0 {
			append(&out, ..buf[:n])
			if out[len(out) - 1] == '\n' do break
			continue
		}
		if n < 0 do break
	}
	return strings.clone(strings.trim_space(string(out[:])), allocator)
}

// ── Rows ──────────────────────────────────────────────────────────────────────

// Terminal rows the app doesn't show yet (created before a crash, or not in any visible pane when
// the app quit) come back as rows. Runs once, after the layout restore.
dterm_client_sync_rows :: proc(app: ^App_State) {
	if len(g_dterm_sock) == 0 do return
	reply := dterm_request(g_dterm_sock, `{"op":"term_list"}`, context.temp_allocator)
	if len(reply) == 0 do return
	v, err := json.parse(transmute([]u8)reply, allocator = context.temp_allocator)
	if err != .None do return
	root, is_obj := v.(json.Object)
	if !is_obj do return
	arr, _ := root["terms"].(json.Array)
	for e in arr {
		o := e.(json.Object) or_continue
		id := json_obj_str(o, "id", "")
		if at := dterm_agent_index(app, id); at >= 0 {
			if td := row_terminal(&app.agents[at]); td != nil && td.dterm_id_len == 0 do td.dterm_id_len = copy(td.dterm_id_buf[:], id)
		}
		if len(id) == 0 || dterm_agent_index(app, id) >= 0 do continue
		meta := json_obj_str(o, "meta", "")
		mo: json.Object
		if mv, merr := json.parse(transmute([]u8)meta, allocator = context.temp_allocator); merr == .None {
			mo, _ = mv.(json.Object)
		}
		row := make(json.Object, allocator = context.temp_allocator)
		row["agent"] = json.String(json_obj_str(o, "agent", "Shell"))
		row["cwd"] = json.String(json_obj_str(o, "cwd", ""))
		row["resume"] = json.String(json_obj_str(o, "resume", ""))
		row["project"] = json.String(json_obj_str(mo, "project", ""))
		row["title"] = json.String(json_obj_str(o, "title", json_obj_str(mo, "title", "")))
		row["named"] = json.Boolean(json_obj_bool(mo, "named", false))
		row["ts"] = json.Integer(json_obj_i64(o, "active_at", json_obj_i64(mo, "ts", 0)))
		row["parent"] = json.String(json_obj_str(o, "parent", ""))
		row["dt"] = json.String(id)
		_ = layout_make_terminal(app, row)
	}
}

dterm_agent_index :: proc(app: ^App_State, dt: string) -> int {
	if h, ok := d1_hash_of_term(dt); ok { // diri1_rows.odin: the row and its terminal share 1.0's id
		if i := find_agent_idx_by_id(app, d1_row_id(h)); i >= 0 do return i
	}
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if len(row_dterm_id(a)) > 0 && row_dterm_id(a) == dt do return i
	}
	return -1
}

// Spawns a pane's terminal in the daemon. nil when there's no daemon to run it (the caller then
// runs it in the app, as before).
dterm_client_spawn :: proc(app: ^App_State, a: ^Agent_Thread, cwd, resume: string) -> ^Term_Session {
	td := row_terminal(a)
	if len(g_dterm_sock) == 0 || td == nil do return nil
	if td.dterm_id_len == 0 { // the row's own id (term_family_app.odin)
		if id := agent_id(a); term_row_is_dterm_id(id) {
			td.dterm_id_len = copy(td.dterm_id_buf[:], id)
		} else {
			td.dterm_id_len = len(dterm_new_id(td.dterm_id_buf[:]))
		}
	}
	fam_app_know(row_dterm_id(a))
	cols, rows, _ := app_initial_term_size(app)
	ts := term_session_create(cols, rows, app.dark_mode)
	open_argv_attach(ts) // open_handler.odin
	if !dterm_client_attach(ts, g_dterm_sock, row_dterm_id(a), td.agent, cwd, resume, dterm_row_meta(app, a), row_d1_sid(a), keep_size = true) {
		term_session_destroy(ts)
		return nil
	}
	return ts
}

dterm_row_meta :: proc(app: ^App_State, a: ^Agent_Thread) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"project":`)
	json_write_str(&sb, string(a.project_path_buf[:a.project_path_len]))
	strings.write_string(&sb, `,"title":`)
	json_write_str(&sb, string(a.title_buf[:a.title_len]))
	if a.named do strings.write_string(&sb, `,"named":true`) // session_rename.odin
	fmt.sbprintf(&sb, `,"ts":%d`, a.sort_ts)
	strings.write_string(&sb, d1_rows_meta(app, a)) // diri1_rows.odin: how Diri 1.0 launched it
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// close_session_at / undo: a closed row keeps running until its undo entry goes, as before; the
// daemon ends it if the app goes away first. Unattached rows (e.g. created on the phone or never
// opened since launch) have no live socket, so mark them via term_meta on the terminal socket, with our
// pid: that is how the daemon notices we are gone.
dterm_client_mark_closed :: proc(app: ^App_State, a: ^Agent_Thread, closed: bool) {
	if ts := row_term(app, a); ts != nil {
		dterm_client_meta(ts, closed ? `{"closed":true}` : `{"closed":false}`)
		return
	}
	if row_kind(a) == .Terminal && !remote_agent_is(a) && len(row_dterm_id(a)) > 0 && len(g_dterm_sock) > 0 {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"term_meta","id":`)
		json_write_str(&sb, row_dterm_id(a))
		fmt.sbprintf(&sb, `,"closed":%v,"pid":%d}}`, closed, diri_getpid())
		_ = dterm_request(g_dterm_sock, strings.to_string(sb), context.temp_allocator)
	}
}

// ── Hidden tabs ───────────────────────────────────────────────────────────────

DTERM_PARK_AFTER_S :: 5

// A tab hidden for DTERM_PARK_AFTER_S keeps only its visible grid: its history (most of a
// terminal's memory) lives in the daemon. Output still parses, so status, names and
// notifications keep working. Shown again, it asks the daemon for a snapshot with the history.
dterm_client_visibility :: proc(ts: ^Term_Session, visible: bool, now_sec: f64) {
	if visible {
		ts.dterm_seen_at = now_sec
		if ts.dterm_hidden {
			ts.dterm_hidden = false
			// While hidden, another viewer (phone, Diri 1.0) may have resized the daemon's copy
			// while dterm_req still held this pane's old size; let the next draw re-claim it.
			if ts.dterm_got_snap {
				ts.dterm_req_cols, ts.dterm_req_rows = ts.primary.cols, ts.primary.rows
			}
		}
		if ts.dterm_parked {
			ts.dterm_parked = false
			dc_send(ts, .Resnap, nil)
		}
		return
	}
	ts.dterm_hidden = true
	if ts.dterm_parked || ts.master_fd < 0 do return
	if ts.dterm_seen_at == 0 { // never shown since it was created here: start the clock now
		ts.dterm_seen_at = max(now_sec, 0.001)
		return
	}
	if now_sec - ts.dterm_seen_at >= DTERM_PARK_AFTER_S do dterm_client_park(ts)
}

dterm_client_park :: proc(ts: ^Term_Session) {
	ts.dterm_parked = true
	for &line in ts.sb_lines do delete(line)
	delete(ts.sb_lines)
	ts.sb_lines = {}
	for &line in ts.sb_pool do delete(line)
	delete(ts.sb_pool)
	ts.sb_pool = {}
	ts.scroll_offset = 0
	term_screen_unring(&ts.primary)
	term_screen_unring(&ts.alt)
	term_screen_destroy(&ts.sync_snapshot)
	ts.implicit_sync = false
	ts.has_sync_snapshot = false
	shrink(&ts.dterm_rx)
	term_clear_selection(ts)
}
