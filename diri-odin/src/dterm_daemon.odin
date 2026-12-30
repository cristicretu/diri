package diri

// Terminals owned by the daemon, so they outlive the app (quit, crash, force quit) and daemon
// upgrades, and come back after a Mac restart.
//
// One thread in the daemon owns every terminal: its PTY master and process group, and a
// headless Term_Session fed with the same bytes the app parses. The app connects to
// `<daemon sock>.term`, says which terminal it wants, gets a snapshot, then live output; its
// input and resizes come back the same way (dterm_wire.odin). One app connection per terminal;
// a new one replaces the old.
//
// Footprint: no process per terminal. One thread for all of them, blocked in poll while idle (no
// timers unless a save or a foreground check is due). Per terminal: the headless grid and full
// scrollback, measured at ~7 MB for 100 columns and 2,000+ rows (the same as the app's copy),
// and, while the app is behind, at most DTERM_TX_MAX of queued output (past that the output is
// held back and the app gets one snapshot when it reads again). Disk: index.json plus one
// snapshot per terminal under <state dir>/terms, written 1 s after output stops (every 10 s under
// steady output) and on SIGTERM (shutdown).
//
// After an upgrade (exec) the new daemon adopts the masters and the saved snapshots. After a
// crash or a reboot the terminals come back from disk: scrollback and cwd restored, a dim line
// marks the earlier output, and the shell (or the agent, with its resume id) starts again when
// the app first shows it.

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:thread"
import "core:time"

DTERM_READ_BUDGET   :: 256 * 1024 // per terminal per loop turn: other terminals and input stay responsive (~2 ms of a flood)
DTERM_READ_CHUNK    :: 16 * 1024
DTERM_SEND_BATCH    :: 16 * 1024 // bytes per Data frame while output streams
DTERM_STREAM_READ   :: 512 // a read this long found the PTY's queue full: the writer is waiting on us
DTERM_STREAM_ENTER  :: 4   // full reads in a row before sleeping in read() (diri_fd_read_stream)
DTERM_STREAM_WAIT_MS :: 2
DTERM_TX_MAX        :: 8 << 20   // app this far behind: drop the queue, send a snapshot instead
DTERM_SAVE_EVERY_MS :: 10_000 // under steady output
DTERM_SAVE_QUIET_MS :: 1_000  // after output stops
DTERM_FG_DEBOUNCE_MS :: 300
DTERM_MAX           :: 256
DTERM_CLOSED_LOOK_MS :: 60_000 // how often terminals closed without a connection check on their app

Dterm :: struct {
	id:         string,
	agent:      Tui_Agent_Kind,
	launch_cwd: string,
	resume:     string, // agent resume id (Claude: the --session-id we started it with)
	meta:       string, // app's json: project, ts (kept verbatim for term_list)
	created:    i64,
	closed:     bool,   // closed in the app (undo still possible); ended when the app goes away
	closed_by:  i32,    // the app's pid when it closed this without a connection: no EOF will say it is gone
	ts:         ^Term_Session,
	running:    bool,   // a process runs in the PTY (false: restored from disk, starts on attach)
	exited:     bool,
	exit_code:  i32,
	restore_note: string,
	// app connection
	conn:       i32,
	conn_links: int, // most links a snapshot for `conn` may carry (dterm_wire.odin)
	conn_clusters: bool, // `conn` reads DTS3 snapshots: characters keep their combining marks
	rx:         [dynamic]u8,
	tx:         [dynamic]u8,
	tin:        [dynamic]u8, // input the PTY hasn't taken yet
	tx_pos:     int,  // bytes of tx already written
	tx_head:    int,  // bytes left of the frame being written at tx_pos (0 = at a frame boundary)
	lagging:    bool, // the app fell behind: output is held back until a snapshot can go
	// persistence / foreground
	unsaved:    bool,
	saved_ms:   i64,
	unsaved_ms: i64, // first output not on disk yet
	out_ms:     i64, // last output
	fg_due_ms:  i64,
	fg_sig:     string,
	cwd:        string, // last known working directory of the shell / program
	runs_agent: bool,   // diri1_launch.odin: a custom agent (.Generic) runs; its exit drops to the shell too
	d1:         ^D1_Link, // runs in Diri 1.0's holder, not in a PTY of ours (d1_holder.odin)
	d1_sid:     string,   // that session's id there
	d1_off:     u64,      // its output up to here is on the screen
	fam:        Dterm_Fam, // parent, status, activity, messages (dterm_family.odin)
	ph:         Phone_Term, // phone_term.odin
}

Dterm_Service :: struct {
	mu:         sync.Mutex,
	terms:      [dynamic]^Dterm,
	listen_fd:  i32,
	sock_path:  string,
	dir:        string, // <state dir>/terms
	boot_time:  i64,
	prev_boot:  i64,
	wake_r:     i32,
	wake_w:     i32,
	th:         ^thread.Thread,
	stop:       bool,
	park:       bool, // handoff: thread saves and parks
	parked:     sync.Sema,
	unpark:     sync.Sema,
	index_dirty: bool,
	closed_look_ms: i64, // next dt_end_abandoned (0 = nothing to check on)
	started:    bool,
}

g_dterm: Dterm_Service

// Test hook: argv to run instead of the shell (nil-terminated, static).
g_dterm_test_argv: []cstring

foreign import dterm_libc { SYSTEM_LIB }
@(default_calling_convention = "c")
foreign dterm_libc {
	@(link_name = "sysctlbyname") dterm_sysctlbyname :: proc(name: cstring, oldp: rawptr, oldlenp: ^uint, newp: rawptr, newlen: uint) -> i32 ---
}

g_dterm_boot_override: i64 // tests: a different boot = the Mac restarted
g_dterm_closed_look_override: i64 // tests: DTERM_CLOSED_LOOK_MS

dterm_boot_time :: proc() -> i64 {
	if g_dterm_boot_override != 0 do return g_dterm_boot_override
	if v, ok := os.lookup_env("DIRI_TEST_BOOT_TIME", context.temp_allocator); ok && len(v) > 0 { // e2e tests
		n: i64
		for c in transmute([]u8)v do if c >= '0' && c <= '9' do n = n * 10 + i64(c - '0')
		if n > 0 do return n
	}
	tv: struct {
		sec:  i64,
		usec: i32,
		_:    i32,
	}
	n := uint(size_of(tv))
	if dterm_sysctlbyname("kern.boottime", &tv, &n, nil, 0) != 0 do return 0
	return tv.sec
}

dterm_now_ms :: proc() -> i64 {
	return time.tick_now()._nsec / 1_000_000
}

dterm_sock_path :: proc(daemon_sock: string, allocator := context.allocator) -> string {
	return fmt.aprintf("%s.term", daemon_sock, allocator = allocator)
}

@(private = "file")
dt_find :: proc(id: string) -> ^Dterm {
	for t in g_dterm.terms do if t.id == id do return t
	return nil
}

@(private = "file")
dt_destroy :: proc(t: ^Dterm) {
	d1h_free(t) // its holder keeps it running
	delete(t.d1_sid)
	if t.conn >= 0 do diri_fd_close(t.conn)
	if t.ts != nil {
		if t.ts.master_fd >= 0 {
			diri_fd_close(t.ts.master_fd)
			t.ts.master_fd = -1
		}
		if t.ts.pid > 0 && !t.ts.exited do diri_proc_kill_group(t.ts.pid)
		t.ts.pid = -1
		term_session_destroy(t.ts)
	}
	delete(t.id)
	delete(t.launch_cwd)
	delete(t.resume)
	delete(t.meta)
	delete(t.restore_note)
	delete(t.rx)
	delete(t.tx)
	delete(t.tin)
	delete(t.fg_sig)
	delete(t.cwd)
	fam_destroy(t)
	free(t)
}

dterm_agent_from_name :: proc(s: string) -> Tui_Agent_Kind {
	for k in Tui_Agent_Kind do if fmt.tprint(k) == s do return k
	return .Shell
}

// ── Persistence ───────────────────────────────────────────────────────────────

@(private = "file")
dt_snap_path :: proc(id: string) -> string {
	return fmt.tprintf("%s/%s.snap", g_dterm.dir, id)
}

@(private = "file")
dt_id_ok :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 64 do return false
	for b in transmute([]u8)id {
		if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '-' || b == '_') do return false
	}
	return true
}

dterm_live_cwd :: proc(t: ^Dterm) -> string {
	if t.ts != nil {
		if c := term_osc_cwd(t.ts); len(c) > 0 {
			c2 := strings.trim_prefix(c, "file://")
			if i := strings.index_byte(c2, '/'); i > 0 do c2 = c2[i:] // file://host/path
			return c2
		}
	}
	if len(t.cwd) > 0 do return t.cwd
	return t.launch_cwd
}

@(private = "file")
dt_write_index :: proc() {
	if len(g_dterm.dir) == 0 {
		g_dterm.index_dirty = false
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"version":1,"boot":%d,"terms":[`, g_dterm.boot_time)
	n := 0
	for t in g_dterm.terms {
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, t.id)
		strings.write_string(&sb, `,"agent":`)
		json_write_str(&sb, fmt.tprint(t.agent))
		strings.write_string(&sb, `,"cwd":`)
		json_write_str(&sb, dterm_live_cwd(t))
		strings.write_string(&sb, `,"launch_cwd":`)
		json_write_str(&sb, t.launch_cwd)
		strings.write_string(&sb, `,"resume":`)
		json_write_str(&sb, t.resume)
		strings.write_string(&sb, `,"meta":`)
		json_write_str(&sb, t.meta)
		if len(t.d1_sid) > 0 {
			strings.write_string(&sb, `,"d1":`)
			json_write_str(&sb, t.d1_sid)
		}
		fmt.sbprintf(&sb, `,"created":%d,"closed":%v,"ended":%v`, t.created, t.closed, t.exited && !t.running)
		if t.closed && t.closed_by > 0 do fmt.sbprintf(&sb, `,"closed_by":%d`, t.closed_by)
		fam_write_index(&sb, t) // dterm_family.odin
		strings.write_byte(&sb, '}')
	}
	strings.write_byte(&sb, ']')
	fam_write_dropped(&sb) // dterm_family.odin
	strings.write_byte(&sb, '}')
	b := strings.to_string(sb)
	_ = diri_atomic_write_file(strings.clone_to_cstring(fmt.tprintf("%s/index.json", g_dterm.dir), context.temp_allocator), raw_data(b), i32(len(b)))
	g_dterm.index_dirty = false
}

@(private = "file")
dt_save_snapshot :: proc(t: ^Dterm) {
	if len(g_dterm.dir) == 0 || t.ts == nil do return
	buf := make([dynamic]u8, 0, 64 * 1024, context.temp_allocator)
	dterm_snapshot_encode(t.ts, &buf)
	d1h_snap_append(t, &buf)
	_ = diri_atomic_write_file(strings.clone_to_cstring(dt_snap_path(t.id), context.temp_allocator), raw_data(buf[:]), i32(len(buf)))
	t.unsaved = false
	t.saved_ms = dterm_now_ms()
}

@(private = "file")
dt_save_due :: proc(t: ^Dterm) -> i64 {
	return min(t.out_ms + DTERM_SAVE_QUIET_MS, t.unsaved_ms + DTERM_SAVE_EVERY_MS)
}

dt_note_output :: proc(t: ^Dterm) {
	now := dterm_now_ms()
	if !t.unsaved do t.unsaved_ms = now
	t.unsaved = true
	t.out_ms = now
	fam_on_output(t) // dterm_family.odin; also for sessions in 1.0's holder
	phone_term_output(t) // phone_term.odin
}

dterm_save_all :: proc() {
	for t in g_dterm.terms do dt_save_snapshot(t)
	dt_write_index()
}

// Loads <dir>/index.json: every terminal comes back stopped, with its saved screen and
// scrollback and a line saying the output above is from before.
@(private = "file")
dt_load_index :: proc() {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/index.json", g_dterm.dir), context.temp_allocator)
	if err != nil do return
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return
	root, is_obj := v.(json.Object)
	if !is_obj do return
	g_dterm.prev_boot = i64(json_obj_int(root, "boot", 0))
	rebooted := g_dterm.prev_boot != 0 && g_dterm.boot_time != 0 && g_dterm.prev_boot != g_dterm.boot_time
	fam_load_dropped(root)
	arr, _ := root["terms"].(json.Array)
	for e in arr {
		o := e.(json.Object) or_continue
		id := json_obj_str(o, "id", "")
		if !dt_id_ok(id) || dt_find(id) != nil || len(g_dterm.terms) >= DTERM_MAX do continue
		adopting := false
		for &ad in g_dterm_adopt do if ad.id == id do adopting = true
		// Closed (waiting on undo) and ended terminals only survive an upgrade, not a restart.
		if !adopting && (json_obj_bool(o, "closed", false) || json_obj_bool(o, "ended", false)) do continue
		t := new(Dterm)
		t.closed = json_obj_bool(o, "closed", false)
		if t.closed do t.closed_by = i32(json_obj_int(o, "closed_by", 0))
		t.id = strings.clone(id)
		t.agent = dterm_agent_from_name(json_obj_str(o, "agent", "Shell"))
		t.launch_cwd = strings.clone(json_obj_str(o, "launch_cwd", ""))
		t.cwd = strings.clone(json_obj_str(o, "cwd", ""))
		t.resume = strings.clone(json_obj_str(o, "resume", ""))
		t.meta = strings.clone(json_obj_str(o, "meta", ""))
		t.created = i64(json_obj_int(o, "created", 0))
		t.d1_sid = strings.clone(json_obj_str(o, "d1", ""))
		hand_back_returned(id, &t.resume, &t.d1_sid) // hand_back.odin: it went on in Diri 1.0 meanwhile
		t.conn = -1
		t.ts = term_session_create(96, 30)
		t.ts.headless = true
		t.ts.launch_agent = t.agent
		t.ts.agent_kind = t.agent
		if snap, serr := os.read_entire_file_from_path(dt_snap_path(id), context.temp_allocator); serr == nil {
			scr, d1_off := d1h_snap_split(snap)
			if dterm_snapshot_apply(t.ts, scr) && len(t.d1_sid) > 0 do t.d1_off = d1_off
			// index.json's `cwd` was saved from dterm_live_cwd and may have been relocated across
			// machines; clear any stale OSC-7 cwd from the binary snapshot until the new shell reports.
			if !adopting && len(t.cwd) > 0 do t.ts.osc_cwd_len = 0
		}
		t.restore_note = strings.clone(rebooted ? "Restored after your Mac restarted. The output above is from before." : "Restored after Diri restarted. The output above is from before.")
		fam_load(t, o, adopting) // dterm_family.odin
		append(&g_dterm.terms, t)
	}
}

// Snapshots of terminals that are gone (ended while the daemon was down, or closed).
@(private = "file")
dt_remove_stray_snapshots :: proc() {
	ents, err := os.read_all_directory_by_path(g_dterm.dir, context.temp_allocator)
	if err != nil do return
	for e in ents {
		if !strings.has_suffix(e.name, ".snap") do continue
		id := strings.trim_suffix(e.name, ".snap")
		adopting := false
		for &ad in g_dterm_adopt do if ad.id == id do adopting = true
		if dt_find(id) == nil && !adopting do diri_unlink_file(strings.clone_to_cstring(fmt.tprintf("%s/%s", g_dterm.dir, e.name), context.temp_allocator))
	}
}

// Puts a restored screen in a state a fresh shell can continue: primary screen, plain modes,
// cursor on a new line, then the dim note.
dt_mark_restored :: proc(t: ^Dterm) {
	ts := t.ts
	ts.use_alt = false
	ts.sync_output = false
	ts.mouse_tracking = .Off
	ts.mouse_sgr = false
	ts.bracketed_paste = false
	ts.app_cursor_keys = false
	ts.origin_mode = false
	ts.insert_mode = false
	ts.focus_events = false
	ts.cursor_visible = true
	ts.parse_state = .Ground
	ts.csi_len, ts.osc_len, ts.utf8_len, ts.utf8_need = 0, 0, 0, 0
	ts.primary.scroll_top = 0
	ts.primary.scroll_bottom = ts.primary.rows - 1
	term_feed(ts, transmute([]u8)string("\x1b[0m"))
	if ts.primary.cur_x > 0 do term_feed(ts, transmute([]u8)string("\r\n"))
	note := fmt.tprintf("\x1b[2m%s\x1b[0m\r\n", t.restore_note)
	term_feed(ts, transmute([]u8)note)
	delete(t.restore_note)
	t.restore_note = ""
}

// ── Spawning ──────────────────────────────────────────────────────────────────

dterm_new_uuid :: proc(allocator := context.allocator) -> string {
	b: [16]u8
	crypto.rand_bytes(b[:]) // the system's random source; Windows has no /dev/urandom
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.aprintf("%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
		b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15], allocator = allocator)
}

// Claude writes ~/.claude/projects/<cwd slug>/<id>.jsonl once a conversation has a message; resuming
// an id it never wrote fails ("No conversation found"), so check first.
dterm_claude_transcript_exists :: proc(id: string, claude_home := "") -> bool {
	home := len(claude_home) > 0 ? claude_home : fmt.tprintf("%s/.claude", os.get_env("HOME", context.temp_allocator))
	root := fmt.tprintf("%s/projects", home)
	ents, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err != nil do return false
	for e in ents {
		if e.type != .Directory do continue
		if os.exists(fmt.tprintf("%s/%s/%s.jsonl", root, e.name, id)) do return true
	}
	return false
}

// The argv a restored agent terminal starts with: its resume id when the agent can resume it,
// else a fresh start (Claude then gets a new --session-id so the next restore can resume it).
// Returns use_resume=true when `resume` should be passed to term_session_spawn_with_resume.
dterm_restore_plan :: proc(agent: Tui_Agent_Kind, resume: string, claude_transcript: bool) -> (use_resume: bool) {
	if len(resume) == 0 || agent == .Shell || agent == .Generic do return false
	if agent == .Claude do return claude_transcript
	return true
}

dt_spawn :: proc(t: ^Dterm, cwd: string) -> bool {
	if t.d1 != nil || d1h_start(t, t.d1_sid) do return true // it runs in Diri 1.0: never a second process
	ts := t.ts
	ts.headless = true
	ts.exited = false
	term_inject_set_owner(ts, t.id, strings.trim_suffix(g_dterm.sock_path, ".term")) // term_inject.odin
	if len(g_dterm_test_argv) > 0 {
		ccwd := strings.clone_to_cstring(cwd, context.temp_allocator)
		pid, mfd: i32 = -1, -1
		if diri_pty_spawn(raw_data(g_dterm_test_argv), ccwd, i32(ts.primary.cols), i32(ts.primary.rows), &pid, &mfd) != 0 do return false
		ts.pid, ts.master_fd = pid, mfd
		ts.launch_agent, ts.agent_kind = t.agent, t.agent
		ts.launch_cwd_len = copy(ts.launch_cwd_buf[:], cwd)
	} else if st, handled, spawned := d1_launch(ts, t.agent, cwd, t.resume, t.meta); handled { // diri1_launch.odin
		if !spawned do return false
		t.agent, t.runs_agent = st.agent, st.runs
		if st.resume != t.resume {
			delete(t.resume)
			t.resume = strings.clone(st.resume)
		}
		g_dterm.index_dirty = true
	} else {
		use_resume := dterm_restore_plan(t.agent, t.resume, t.agent == .Claude && len(t.resume) > 0 && dterm_claude_transcript_exists(t.resume))
		ok := false
		if use_resume {
			ok = term_session_spawn_with_resume(ts, t.agent, cwd, t.resume)
		} else {
			if t.agent == .Claude {
				delete(t.resume)
				t.resume = dterm_new_uuid()
				ts.spawn_session_id = t.resume
				g_dterm.index_dirty = true
			}
			ok = term_session_spawn(ts, t.agent, cwd)
			ts.spawn_session_id = ""
		}
		if !ok && t.agent != .Shell && t.agent != .Generic && len(t.ts.open_argv) == 0 {
			// It's installed but wouldn't start: a shell where it was to run, saying so, not no tab at all.
			term_feed(ts, transmute([]u8)fmt.tprintf("\x1b[2mCouldn't start %s.\x1b[0m\r\n", tui_agent_display_name(t.agent)))
			ok = term_session_spawn(ts, .Shell, cwd)
			if ok {
				t.agent = .Shell
				t.runs_agent = false
				delete(t.resume)
				t.resume = ""
				g_dterm.index_dirty = true
			}
		}
		if !ok do return false
	}
	t.running = true
	t.exited = false
	return true
}

// ── App connection ────────────────────────────────────────────────────────────

dt_send :: proc(t: ^Dterm, kind: Dterm_Frame, payload: []u8) {
	if t.conn < 0 do return
	dterm_frame_write(&t.tx, kind, payload)
}

// Drops every queued frame the app hasn't started reading (the one being written must finish).
dt_tx_cut :: proc(t: ^Dterm) {
	keep := t.tx_head
	copy(t.tx[:keep], t.tx[t.tx_pos:t.tx_pos + keep])
	resize(&t.tx, keep)
	t.tx_pos = 0
}

dt_send_snapshot :: proc(t: ^Dterm) {
	if t.conn < 0 do return
	dt_tx_cut(t)
	t.lagging = false
	buf := make([dynamic]u8, 0, 64 * 1024, context.temp_allocator)
	dterm_snapshot_encode(t.ts, &buf, t.conn_links, t.conn_clusters)
	dt_send(t, .Snapshot, buf[:])
	if t.exited && !t.running {
		code := t.exit_code
		dt_send(t, .Exit, ([^]u8)(&code)[:4])
	}
}

@(private = "file")
dt_flush :: proc(t: ^Dterm) {
	if t.conn < 0 do return
	for t.tx_pos < len(t.tx) {
		w := posix.write(posix.FD(t.conn), raw_data(t.tx[t.tx_pos:]), uint(len(t.tx)) - uint(t.tx_pos))
		if w <= 0 {
			e := posix.errno()
			if w < 0 && e == .EINTR do continue
			if w < 0 && (e == .EAGAIN || e == .EWOULDBLOCK) do break
			dt_drop_conn(t)
			return
		}
		// Keep track of frame boundaries, so a cut never splits a frame.
		left := int(w)
		for left > 0 {
			if t.tx_head == 0 {
				h := t.tx[t.tx_pos:]
				t.tx_head = DTERM_FRAME_HEADER + int(u32(h[1]) | u32(h[2]) << 8 | u32(h[3]) << 16 | u32(h[4]) << 24)
			}
			step := min(left, t.tx_head)
			t.tx_head -= step
			t.tx_pos += step
			left -= step
		}
	}
	if t.tx_pos == len(t.tx) {
		clear(&t.tx)
		t.tx_pos = 0
		if t.lagging { // caught up: one snapshot of the screen as it is now, once the app reads again
			pfd := posix.pollfd{fd = posix.FD(t.conn), events = {.OUT}}
			if posix.poll(&pfd, 1, 0) > 0 && .OUT in pfd.revents do dt_send_snapshot(t)
		}
	} else if t.tx_pos > 1 << 20 && t.tx_pos > len(t.tx) / 2 {
		remove_range(&t.tx, 0, t.tx_pos)
		t.tx_pos = 0
	}
}

@(private = "file")
dt_drop_conn :: proc(t: ^Dterm) {
	if t.conn >= 0 do diri_fd_close(t.conn)
	t.conn = -1
	clear(&t.rx)
	clear(&t.tx)
	t.tx_pos, t.tx_head = 0, 0
	t.lagging = false
}

@(private = "file")
dt_flush_input :: proc(t: ^Dterm) {
	if t.d1 != nil {
		d1h_flush_input(t)
		return
	}
	if len(t.tin) == 0 || t.ts == nil || t.ts.master_fd < 0 do return
	n := 0
	for n < len(t.tin) {
		w := posix.write(posix.FD(t.ts.master_fd), raw_data(t.tin[n:]), uint(len(t.tin)) - uint(n))
		if w > 0 {
			n += int(w)
			continue
		}
		e := posix.errno()
		if e == .EINTR do continue
		break
	}
	if n > 0 do remove_range(&t.tin, 0, n)
}

@(private = "file")
dt_resize :: proc(t: ^Dterm, want_cols, want_rows: int) {
	if t.d1 != nil {
		d1h_resize(t, want_cols, want_rows)
		return
	}
	// The app resizes its copy only on the ack and never repeats a request (dterm_client_request_resize),
	// so every request gets one: a size out of range is clamped to the nearest the daemon keeps.
	cols, rows := clamp(want_cols, 10, 1000), clamp(want_rows, 4, 1000)
	ts := t.ts
	if cols != ts.primary.cols || rows != ts.primary.rows {
		// The same resize the app does, so both screens reflow identically.
		ts.headless_resize = true
		term_session_resize(ts, cols, rows)
		ts.headless_resize = false
		if ts.master_fd >= 0 do diri_pty_resize(ts.master_fd, i32(cols), i32(rows))
	}
	p := dterm_u16_pair(cols, rows)
	dt_send(t, .Resize_Ack, p[:])
}

@(private = "file")
dt_end :: proc(t: ^Dterm) {
	program := t.d1 == nil && t.running && term_runs(term_running(t.ts)) // term_running.odin
	d1h_kill(t)
	if t.ts != nil && t.ts.pid > 0 && !t.ts.exited {
		if program do dterm_end_tree(t.ts.pid)
		else do diri_proc_kill_group(t.ts.pid)
	}
	for i in 0 ..< len(g_dterm.terms) {
		if g_dterm.terms[i] == t {
			sync.mutex_lock(&g_dterm.mu)
			ordered_remove(&g_dterm.terms, i)
			sync.mutex_unlock(&g_dterm.mu)
			break
		}
	}
	if len(g_dterm.dir) > 0 do diri_unlink_file(strings.clone_to_cstring(dt_snap_path(t.id), context.temp_allocator))
	if len(g_dterm_test_argv) == 0 && t.agent != .Shell do term_inject_forget(t.id)
	if t.ts != nil && t.ts.pid > 0 {
		code: i32
		if diri_proc_wait_nonblock(t.ts.pid, &code) == 0 do dterm_reap_later(t.ts.pid)
		t.ts.pid = -1
	}
	dt_destroy(t)
	g_dterm.index_dirty = true
}

// A terminal closed while the app had it open ends when that connection does. One closed without a
// connection has none to lose, and it is in nobody's list, so its app's process is looked at instead:
// ⌘Q on a Mac, a crash and a force quit all leave without a word.
@(private = "file")
dt_abandoned_due :: proc(now: i64) -> i64 {
	for t in g_dterm.terms do if t.closed && t.conn < 0 && t.closed_by > 0 {
		if g_dterm.closed_look_ms == 0 do g_dterm.closed_look_ms = now + (g_dterm_closed_look_override > 0 ? g_dterm_closed_look_override : DTERM_CLOSED_LOOK_MS)
		return g_dterm.closed_look_ms
	}
	g_dterm.closed_look_ms = 0
	return 0
}

@(private = "file")
dt_end_abandoned :: proc(now: i64) {
	if g_dterm.closed_look_ms == 0 || now < g_dterm.closed_look_ms do return
	g_dterm.closed_look_ms = 0
	#reverse for t in g_dterm.terms { // dt_end takes it out of the list
		if t.closed && t.conn < 0 && t.closed_by > 0 && diri_pid_alive(t.closed_by) == 0 do dt_end(t)
	}
}

g_dterm_reap: [dynamic]i32

dterm_reap_later :: proc(pid: i32) {
	append(&g_dterm_reap, pid)
}

@(private = "file")
dt_handle_frames :: proc(t: ^Dterm) {
	for t.conn >= 0 {
		kind, payload, used, ok, bad := dterm_frame_next(t.rx[:])
		if bad {
			dt_drop_conn(t)
			return
		}
		if !ok do break
		switch kind {
		case .Input:
			if t.running && (t.ts.master_fd >= 0 || t.d1 != nil) {
				if t.d1 != nil && !t.d1.owns do d1h_focus(t, true)
				append(&t.tin, ..payload)
				dt_flush_input(t)
				fam_on_input(t, payload)
				phone_term_mac_input(t, payload) // phone_term.odin
				if t.fg_due_ms == 0 do t.fg_due_ms = dterm_now_ms() + DTERM_FG_DEBOUNCE_MS
			}
		case .Resize:
			if c, r, ok2 := dterm_read_u16_pair(payload); ok2 {
				phone_term_mac_resize(t) // phone_term.odin
				dt_resize(t, c, r)
			}
		case .Close:
			remove_range(&t.rx, 0, used)
			dt_end(t)
			return
		case .Meta:
			dt_apply_meta(t, string(payload))
		case .Restart:
			dt_restart(t)
		case .Resnap:
			dt_send_snapshot(t)
		case .Snapshot, .Data, .Exit, .Fg, .Resize_Ack, .Info:
		}
		remove_range(&t.rx, 0, used)
	}
}

// The pane's Restart on an ended terminal: a login shell where it was.
@(private = "file")
dt_restart :: proc(t: ^Dterm) {
	if t.running do return
	t.ts.headless = true
	if !term_fallback_to_shell(t.ts) do return
	t.agent = .Shell
	delete(t.resume)
	t.resume = ""
	t.running = true
	t.exited = false
	g_dterm.index_dirty = true
	dt_send(t, .Info, transmute([]u8)string(`{"agent":"Shell","respawned":true}`))
	dt_send_snapshot(t)
}

@(private = "file")
dt_apply_meta :: proc(t: ^Dterm, js: string) {
	v, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return
	o, is_obj := v.(json.Object)
	if !is_obj do return
	if _, has := o["closed"]; has {
		was := t.closed
		t.closed = json_obj_bool(o, "closed", false)
		if t.closed != was {
			fam_touch()
			phone_term_changed(t)
		}
	}
	if _, has := o["dark"]; has do t.ts.dark_mode_hint = json_obj_bool(o, "dark", true)
	if _, has := o["focus"]; has {
		if t.d1 != nil do d1h_focus(t, json_obj_bool(o, "focus", false))
		return
	}
	if m := json_obj_str(o, "meta", ""); len(m) > 0 {
		delete(t.meta)
		t.meta = strings.clone(m)
		fam_touch()
	}
	if r := json_obj_str(o, "resume", ""); len(r) > 0 && r != t.resume {
		delete(t.resume)
		t.resume = strings.clone(r)
	}
	g_dterm.index_dirty = true
}

// New app connection: its first line says which terminal. Creates it when asked and missing;
// starts a restored one; replaces any previous connection; sends the snapshot.
@(private = "file")
dt_attach :: proc(fd: i32, o: json.Object) -> bool {
	id := json_obj_str(o, "id", "")
	if !dt_id_ok(id) do return false
	cols := clamp(json_obj_int(o, "cols", 96), 10, 1000)
	rows := clamp(json_obj_int(o, "rows", 30), 4, 1000)
	keep_size := json_obj_bool(o, "keep_size", false)
	t := dt_find(id)
	if t == nil {
		if fam_was_closed(id) do return false // ended through the tools; the app removes its row
		if !json_obj_bool(o, "create", false) || len(g_dterm.terms) >= DTERM_MAX do return false
		t = new(Dterm)
		t.id = strings.clone(id)
		t.agent = dterm_agent_from_name(json_obj_str(o, "agent", "Shell"))
		t.launch_cwd = strings.clone(json_obj_str(o, "cwd", ""))
		t.resume = strings.clone(json_obj_str(o, "resume", ""))
		t.meta = strings.clone(json_obj_str(o, "meta", ""))
		t.fam.parent = d1_parent_from_meta(t.meta) // diri1_rows.odin
		t.created = diri_now_unix()
		t.conn = -1
		t.ts = term_session_create(cols, rows, json_obj_bool(o, "dark", true))
		t.ts.headless = true
		t.ts.launch_agent, t.ts.agent_kind = t.agent, t.agent
		t.d1_sid = strings.clone(json_obj_str(o, "d1", ""))
		if argv, is_a := o["argv"].(json.Array); is_a && len(argv) > 0 && len(argv) <= 16 { // open_handler.odin: not saved, so a restore is a plain shell
			list := make([dynamic]string, 0, len(argv), context.temp_allocator)
			for v in argv do if s, is_s := v.(json.String); is_s do append(&list, s)
			if len(list) == len(argv) do term_set_open_argv(t.ts, list[:])
		}
		if !d1h_start(t, t.d1_sid) && !dt_spawn(t, t.launch_cwd) {
			term_session_destroy(t.ts)
			t.ts = nil
			dt_destroy(t)
			return false
		}
		sync.mutex_lock(&g_dterm.mu)
		append(&g_dterm.terms, t)
		sync.mutex_unlock(&g_dterm.mu)
		g_dterm.index_dirty = true
		fam_created(t)
	} else if !t.running && !t.exited {
		if _, has := o["dark"]; has do t.ts.dark_mode_hint = json_obj_bool(o, "dark", true)
		if len(t.d1_sid) == 0 {
			delete(t.d1_sid)
			t.d1_sid = strings.clone(json_obj_str(o, "d1", ""))
		}
		if d1h_start(t, t.d1_sid) {
			delete(t.restore_note)
			t.restore_note = ""
			g_dterm.index_dirty = true
		} else {
		if len(t.restore_note) > 0 do dt_mark_restored(t)
		if !keep_size && (cols != t.ts.primary.cols || rows != t.ts.primary.rows) {
			t.ts.headless_resize = true
			term_session_resize(t.ts, cols, rows)
			t.ts.headless_resize = false
		}
		cwd := len(t.cwd) > 0 && os.exists(t.cwd) ? t.cwd : t.launch_cwd
		if !dt_spawn(t, cwd) do return false
		g_dterm.index_dirty = true
		}
	}
	if t.conn >= 0 do dt_drop_conn(t) // one controller: the newest connection wins
	t.conn = fd
	t.conn_links = clamp(json_obj_int(o, "links", DTERM_LINKS_COMPAT), DTERM_LINKS_COMPAT, TERM_MAX_HYPERLINKS)
	t.conn_clusters = json_obj_int(o, "clusters", 0) >= 1
	if !keep_size do phone_term_mac_resize(t) // phone_term.odin: an attach brings the Mac's size too
	was_closed := t.closed
	t.closed, t.closed_by = false, 0 // from here EOF says the app is gone
	if _, has := o["closed"]; has do t.closed = json_obj_bool(o, "closed", false)
	if t.closed != was_closed {
		fam_touch()
		phone_term_changed(t)
	}
	dt_send_snapshot(t)
	if want := json_obj_str(o, "agent", ""); t.agent == .Shell && len(want) > 0 && want != "Shell" do dt_send(t, .Info, transmute([]u8)string(`{"agent":"Shell"}`)) // a shell opened instead (diri1_launch.odin), or the agent quit since
	if t.running && t.d1 == nil && !keep_size && (cols != t.ts.primary.cols || rows != t.ts.primary.rows) do dt_resize(t, cols, rows)
	delete(t.fg_sig)
	t.fg_sig = ""
	t.fg_due_ms = dterm_now_ms() + DTERM_FG_DEBOUNCE_MS // a program just started may not have exec'd yet
	return true
}

// One-shot requests on the terminal socket that aren't attaches. Returns the reply line.
@(private = "file")
dt_request :: proc(o: json.Object) -> string {
	sb := strings.builder_make(context.temp_allocator)
	switch json_obj_str(o, "op", "") {
	case "term_list":
		strings.write_string(&sb, `{"ev":"term_list","terms":[`)
		n := 0
		for t in g_dterm.terms {
			if t.closed do continue
			if n > 0 do strings.write_byte(&sb, ',')
			n += 1
			strings.write_string(&sb, `{"id":`)
			json_write_str(&sb, t.id)
			strings.write_string(&sb, `,"agent":`)
			json_write_str(&sb, fmt.tprint(t.agent))
			strings.write_string(&sb, `,"cwd":`)
			json_write_str(&sb, dterm_live_cwd(t))
			strings.write_string(&sb, `,"resume":`)
			json_write_str(&sb, t.resume)
			strings.write_string(&sb, `,"meta":`)
			json_write_str(&sb, t.meta)
			fam_write_fields(&sb, t)
			fmt.sbprintf(&sb, `,"running":%v,"exited":%v,"pid":%d}`, t.running, t.exited, dterm_child_pid(t))
		}
		fmt.sbprintf(&sb, `],"boot":%d,"prev_boot":%d}`, g_dterm.boot_time, g_dterm.prev_boot)
	case "term_text": // tests and diagnostics: the terminal's text, scrollback first
		t := dt_find(json_obj_str(o, "id", ""))
		strings.write_string(&sb, `{"ev":"term_text","text":`)
		json_write_str(&sb, t != nil ? dterm_plain_text(t.ts, context.temp_allocator) : "")
		if t != nil && t.ts.use_alt do dterm_screen_json(&sb, t.ts) // what a full-screen program shows
		fmt.sbprintf(&sb, `,"pid":%d,"cols":%d,"rows":%d}`, dterm_child_pid(t), t != nil ? t.ts.primary.cols : 0, t != nil ? t.ts.primary.rows : 0)
	case "term_running":
		return dterm_running_reply(o) // term_running.odin
	case "term_flush": // machine_backup.odin: flush index.json and every .snap before archiving
		dterm_save_all()
		strings.write_string(&sb, `{"ev":"term_flush","ok":true}`)
	case:
		return fam_request(o) // dterm_family.odin
	}
	return strings.to_string(sb)
}

dterm_plain_text :: proc(ts: ^Term_Session, allocator := context.allocator) -> string {
	if ts == nil do return ""
	sb := strings.builder_make(allocator)
	line_out :: proc(sb: ^strings.Builder, ts: ^Term_Session, cells: []Term_Cell) {
		end := len(cells)
		for end > 0 && (cells[end - 1].ch == ' ' || cells[end - 1].ch == 0) do end -= 1
		for c in cells[:end] {
			if c.wide_cont do continue
			term_write_cell_rune(sb, ts, c.ch == 0 ? ' ' : c.ch)
		}
		strings.write_byte(sb, '\n')
	}
	for &l in ts.sb_lines do line_out(&sb, ts, l[:])
	sc := &ts.primary
	for r in 0 ..< sc.rows do line_out(&sb, ts, sc.cells[r * sc.cols:(r + 1) * sc.cols])
	return strings.to_string(sb)
}

@(private = "file")
dterm_screen_json :: proc(sb: ^strings.Builder, ts: ^Term_Session) {
	txt := strings.builder_make(context.temp_allocator)
	for r in 0 ..< ts.alt.rows {
		for c in ts.alt.cells[r * ts.alt.cols:(r + 1) * ts.alt.cols] do if !c.wide_cont do term_write_cell_rune(&txt, ts, c.ch == 0 ? ' ' : c.ch)
		strings.write_byte(&txt, '\n')
	}
	strings.write_string(sb, `,"screen":`)
	json_write_str(sb, strings.to_string(txt))
}

// ── Foreground program ───────────────────────────────────────────────────────

@(private = "file")
dt_fg_check :: proc(t: ^Dterm) {
	t.fg_due_ms = 0
	if t.d1 != nil {
		d1h_fg_check(t) // its holder says which program has the terminal, then dt_fg_report
		return
	}
	if !t.running || t.ts.master_fd < 0 do return
	dt_fg_report(t, tn_tcgetpgrp(t.ts.master_fd))
}

// Tells the app which program runs in the foreground (process group `pgid`), and where.
dt_fg_report :: proc(t: ^Dterm, pgid: i32) {
	cwd_buf: [1024]u8
	args_buf := make([]u8, TERM_ARGS_MAX, context.temp_allocator)
	argv: [32]string
	target, exe, argc, cwd, ok := term_fg_raw_pgid(pgid, cwd_buf[:], args_buf, argv[:])
	if !ok do return
	if len(cwd) == 0 do cwd = term_pid_cwd(target, cwd_buf[:])
	fam_on_fg(t, target, exe, argv[:argc], cwd)
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"pid":%d,"exe":`, target)
	json_write_str(&sb, exe)
	strings.write_string(&sb, `,"argv":[`)
	for a, i in argv[:argc] {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, a)
	}
	strings.write_string(&sb, `],"cwd":`)
	json_write_str(&sb, cwd)
	strings.write_byte(&sb, '}')
	js := strings.to_string(sb)
	if len(cwd) > 0 && cwd != t.cwd {
		delete(t.cwd)
		t.cwd = strings.clone(cwd)
		g_dterm.index_dirty = true
	}
	if js == t.fg_sig do return
	delete(t.fg_sig)
	t.fg_sig = strings.clone(js)
	dt_send(t, .Fg, transmute([]u8)js)
}

// ── PTY output and exit ──────────────────────────────────────────────────────

@(private = "file")
dt_read_pty :: proc(t: ^Dterm, buf: []u8) {
	// While output streams (a macOS PTY hands over ~1 KiB per read and the writer sleeps until
	// that read), stay on this PTY instead of going around the whole loop (poll of every fd,
	// accept, wake pipe) per kilobyte, and once the writer has filled the queue on several reads
	// in a row, sleep in read() itself (diri_fd_read_stream: the writer wakes it directly, at most
	// DTERM_STREAM_WAIT_MS). Each read is parsed right away, while the writer refills the queue;
	// the app gets the bytes in Data frames of up to DTERM_SEND_BATCH. DTERM_READ_BUDGET bounds
	// the turn so other terminals and input stay responsive.
	ts := t.ts
	if ts.master_fd < 0 do return
	fd := ts.master_fd
	frame_at := -1 // the Data frame being filled at the end of t.tx
	got := 0
	full_reads := 0
	blocking := false
	ended := false
	rbuf := buf[:min(len(buf), DTERM_READ_CHUNK)]
	for got < DTERM_READ_BUDGET {
		n := blocking ? diri_fd_read_stream(fd, raw_data(rbuf), i32(len(rbuf)), DTERM_STREAM_WAIT_MS) : diri_fd_read_nonblock(fd, raw_data(rbuf), i32(len(rbuf)))
		if n > 0 {
			k := int(n)
			got += k
			full_reads = k >= DTERM_STREAM_READ ? full_reads + 1 : 0
			if t.conn >= 0 && !t.lagging {
				if frame_at < 0 {
					if len(t.tx) - t.tx_pos > DTERM_TX_MAX {
						dt_tx_cut(t) // the app fell behind: when it catches up it gets the screen as it is then
						t.lagging = true
					} else {
						frame_at = len(t.tx)
						append(&t.tx, u8(Dterm_Frame.Data), 0, 0, 0, 0)
					}
				}
				if frame_at >= 0 {
					append(&t.tx, ..rbuf[:k])
					if len(t.tx) - frame_at - DTERM_FRAME_HEADER >= DTERM_SEND_BATCH do dt_send_open_frame(t, &frame_at)
				}
			}
			term_feed(ts, rbuf[:k], 0)
			if blocking && full_reads == 0 { // a short read: the writer is slowing down or done
				diri_fd_set_blocking(fd, 0)
				blocking = false
			}
			if !blocking && full_reads >= DTERM_STREAM_ENTER {
				diri_fd_set_blocking(fd, 1)
				blocking = true
			}
			continue
		}
		if n < 0 {
			ended = true
			break
		}
		dt_send_open_frame(t, &frame_at) // nothing to read right now: hand the app what came in
		if blocking { // nothing within the wait: back to the loop's poll
			diri_fd_set_blocking(fd, 0)
			blocking = false
			break
		}
		if full_reads < 2 do break
		pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
		if posix.poll(&pfd, 1, DTERM_STREAM_WAIT_MS) <= 0 do break
	}
	if blocking && !ended do diri_fd_set_blocking(fd, 0)
	dt_send_open_frame(t, &frame_at)
	if got > 0 {
		dt_note_output(t)
		if t.fg_due_ms == 0 do t.fg_due_ms = dterm_now_ms() + DTERM_FG_DEBOUNCE_MS
	}
	if ended {
		diri_fd_close(ts.master_fd)
		ts.master_fd = -1
		dt_child_ended(t)
	}
}

// Closes the Data frame at the end of t.tx (dropping it if empty) and starts writing it out.
@(private = "file")
dt_send_open_frame :: proc(t: ^Dterm, frame_at: ^int) {
	at := frame_at^
	if at < 0 do return
	frame_at^ = -1
	n := len(t.tx) - at - DTERM_FRAME_HEADER
	if n <= 0 {
		resize(&t.tx, at)
		return
	}
	h := u32(n)
	t.tx[at + 1], t.tx[at + 2], t.tx[at + 3], t.tx[at + 4] = u8(h), u8(h >> 8), u8(h >> 16), u8(h >> 24)
	dt_flush(t)
}

// A login shell where the agent ran. False when none could start.
dt_agent_to_shell :: proc(t: ^Dterm, note := "") -> bool {
	if len(g_dterm_test_argv) > 0 do return false
	t.ts.headless = true
	if !term_fallback_to_shell(t.ts, note) do return false
	fam_new_process(t) // dterm_family.odin
	t.agent = .Shell
	t.runs_agent = false
	t.running = true
	t.exited = false
	delete(t.resume)
	t.resume = ""
	g_dterm.index_dirty = true
	dt_send_snapshot(t) // modes were reset here; the app takes the new state whole
	dt_send(t, .Info, transmute([]u8)string(`{"agent":"Shell","respawned":true}`)) // after it: a snapshot drops what is queued
	return true
}

@(private = "file")
dt_child_ended :: proc(t: ^Dterm) {
	ts := t.ts
	code: i32 = 0
	if ts.pid > 0 {
		for _ in 0 ..< 50 {
			if diri_proc_wait_nonblock(ts.pid, &code) != 0 do break
			diri_sleep_ms(2)
		}
		if diri_proc_wait_nonblock(ts.pid, &code) == 0 do dterm_reap_later(ts.pid)
	}
	ts.pid = -1
	ts.exited = true
	ts.exit_code = code
	// An agent that quits drops back to a login shell in the same tab (never a dead pane).
	if (t.runs_agent || (t.agent != .Shell && t.agent != .Generic)) && len(g_dterm_test_argv) == 0 {
		ts.headless = true
		if fam_retry_plain(t) { // term_inject.odin
			dt_send_snapshot(t)
			return
		}
		if dt_agent_to_shell(t, term_agent_quit_note(t.agent, code, term_end_now() - ts.end.spawn_s)) do return
	}
	t.running = false
	t.exited = true
	t.exit_code = code
	c := code
	dt_send(t, .Exit, ([^]u8)(&c)[:4])
	g_dterm.index_dirty = true
	phone_term_changed(t) // phone_term.odin
}

// ── Thread ────────────────────────────────────────────────────────────────────

Dterm_Pending_Conn :: struct {
	fd:  i32,
	buf: [dynamic]u8,
	at:  i64,
	eof: bool,
}

@(private = "file")
dt_loop :: proc(_: ^thread.Thread) {
	context = runtime.default_context()
	pending := make([dynamic]Dterm_Pending_Conn)
	buf := make([]u8, 16384)
	defer delete(buf)
	pfds := make([dynamic]posix.pollfd, 0, 256)
	defer delete(pfds)
	for !g_dterm.stop {
		if g_dterm.park {
			dterm_save_all()
			for &p in pending do diri_fd_close(p.fd)
			clear(&pending)
			sync.sema_post(&g_dterm.parked)
			sync.sema_wait(&g_dterm.unpark)
			continue
		}
		clear(&pfds)
		append(&pfds, posix.pollfd{fd = posix.FD(g_dterm.wake_r), events = {.IN}})
		if g_dterm.listen_fd >= 0 do append(&pfds, posix.pollfd{fd = posix.FD(g_dterm.listen_fd), events = {.IN}})
		for &p in pending do append(&pfds, posix.pollfd{fd = posix.FD(p.fd), events = {.IN}})
		for t in g_dterm.terms {
			if t.ts != nil && t.ts.master_fd >= 0 {
				ev: posix.Poll_Event = {.IN}
				if len(t.tin) > 0 do ev += {.OUT}
				append(&pfds, posix.pollfd{fd = posix.FD(t.ts.master_fd), events = ev})
			}
			if t.d1 != nil do d1h_poll_add(t, &pfds)
			if t.conn >= 0 {
				ev: posix.Poll_Event = {.IN}
				if len(t.tx) > t.tx_pos || t.lagging do ev += {.OUT}
				append(&pfds, posix.pollfd{fd = posix.FD(t.conn), events = ev})
			}
		}
		now := dterm_now_ms()
		timeout: i32 = -1
		if due := d1h_poll_closing(&pfds); due > 0 do timeout = i32(max(0, due - now))
		for t in g_dterm.terms {
			if t.d1 != nil {
				if due := d1h_due(t); due > 0 do timeout = timeout < 0 ? i32(max(0, due - now)) : min(timeout, i32(max(0, due - now)))
			}
			if t.fg_due_ms > 0 do timeout = timeout < 0 ? i32(max(0, t.fg_due_ms - now)) : min(timeout, i32(max(0, t.fg_due_ms - now)))
			if t.unsaved {
				due := dt_save_due(t) - now
				timeout = timeout < 0 ? i32(max(0, due)) : min(timeout, i32(max(0, due)))
			}
		}
		for t in g_dterm.terms {
			if due := fam_due(t); due > 0 do timeout = timeout < 0 ? i32(max(0, due - now)) : min(timeout, i32(max(0, due - now)))
		}
		if len(pending) > 0 do timeout = timeout < 0 ? 1000 : min(timeout, 1000)
		if len(g_dterm_reap) > 0 do timeout = timeout < 0 ? 1000 : min(timeout, 1000)
		if due := dterm_ending_due(); due > 0 do timeout = timeout < 0 ? i32(max(0, due - now)) : min(timeout, i32(max(0, due - now)))
		if due := dt_abandoned_due(now); due > 0 do timeout = timeout < 0 ? i32(max(0, due - now)) : min(timeout, i32(max(0, due - now)))
		timeout = phone_term_timeout(now, timeout) // phone_term.odin
		_ = posix.poll(raw_data(pfds), posix.nfds_t(len(pfds)), timeout)

		// wake pipe: drain
		wb: [64]u8
		for diri_fd_read_nonblock(g_dterm.wake_r, &wb[0], 64) > 0 {}

		// new connections
		if g_dterm.listen_fd >= 0 {
			for {
				cfd := diri_uds_accept(g_dterm.listen_fd)
				if cfd < 0 do break
				diri_fd_set_cloexec(cfd, 1)
				append(&pending, Dterm_Pending_Conn{fd = cfd, at = now})
			}
		}
		pi := 0
		for pi < len(pending) {
			p := &pending[pi]
			done := false
			for {
				n := diri_fd_read_nonblock(p.fd, &buf[0], i32(len(buf)))
				if n > 0 {
					append(&p.buf, ..buf[:n])
					if len(p.buf) > 64 * 1024 {
						diri_fd_close(p.fd)
						done = true
						break
					}
					continue
				}
				if n < 0 do p.eof = true // a hello sent just before hanging up still counts
				break
			}
			if !done {
				if nl := strings.index_byte(string(p.buf[:]), '\n'); nl >= 0 {
					line := string(p.buf[:nl])
					rest := p.buf[nl + 1:]
					done = true
					v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
					o, is_o := v.(json.Object)
					if err != .None || !is_o {
						diri_fd_close(p.fd)
					} else if json_obj_str(o, "op", "") == "term_attach" {
						if dt_attach(p.fd, o) {
							if t := dt_find(json_obj_str(o, "id", "")); t != nil do append(&t.rx, ..rest)
						} else {
							diri_fd_close(p.fd)
						}
					} else {
						reply := dt_request(o)
						bs := transmute([]u8)reply
						_ = diri_fd_write_all(p.fd, raw_data(bs), i32(len(bs)))
						nlb := u8('\n')
						_ = diri_fd_write_all(p.fd, &nlb, 1)
						diri_fd_close(p.fd)
					}
				} else if p.eof || now - p.at > 5000 {
					diri_fd_close(p.fd)
					done = true
				}
			}
			if done {
				delete(p.buf)
				ordered_remove(&pending, pi)
			} else {
				pi += 1
			}
		}

		// input first (latency), then output
		ti := 0
		for ti < len(g_dterm.terms) {
			t := g_dterm.terms[ti]
			if t.conn >= 0 {
				eof := false
				for {
					n := diri_fd_read_nonblock(t.conn, &buf[0], i32(len(buf)))
					if n > 0 {
						append(&t.rx, ..buf[:n])
						continue
					}
					eof = n < 0
					break
				}
				dt_handle_frames(t) // a Close sent just before the app hung up still counts
				if dt_find_index(t) < 0 do continue // ended: the list shifted
				if eof {
					dt_drop_conn(t)
					if t.closed { // closed in the app and the app is gone: no undo left
						dt_end(t)
						continue
					}
				}
			}
			dt_flush_input(t)
			ti += 1
		}
		for t in g_dterm.terms {
			if t.d1 != nil {
				d1h_service(t, buf)
			} else {
				dt_read_pty(t, buf)
			}
		}
		d1h_service_rest()
		now = dterm_now_ms()
		for t in g_dterm.terms {
			if t.fg_due_ms > 0 && now >= t.fg_due_ms do dt_fg_check(t)
			fam_tick(t, now)
			dt_flush(t)
			if t.unsaved && now >= dt_save_due(t) do dt_save_snapshot(t)
		}
		dt_end_abandoned(now)
		fam_pump() // requests from the daemon's main thread, and the list it publishes
		phone_term_tick(now) // phone_term.odin: requests from phones, and status for their list
		if g_dterm.index_dirty do dt_write_index()
		dterm_ending_tick(now)
		ri := 0
		for ri < len(g_dterm_reap) {
			code: i32
			if diri_proc_wait_nonblock(g_dterm_reap[ri], &code) != 0 {
				unordered_remove(&g_dterm_reap, ri)
			} else {
				ri += 1
			}
		}
		free_all(context.temp_allocator)
	}
	for &p in pending do diri_fd_close(p.fd)
	delete(pending)
}

@(private = "file")
dt_find_index :: proc(t: ^Dterm) -> int {
	for x, i in g_dterm.terms do if x == t do return i
	return -1
}

// For dterm_family.odin.
dterm_int_find :: proc(id: string) -> ^Dterm {return dt_find(id)}
dterm_int_spawn :: proc(t: ^Dterm, cwd: string) -> bool {return dt_spawn(t, cwd)}
dterm_int_flush_input :: proc(t: ^Dterm) {dt_flush_input(t)}
dterm_int_end :: proc(t: ^Dterm) {dt_end(t)}
dterm_int_wake :: proc() {dt_wake()}

// A terminal started without the app: it runs at once, and the app attaches when its tab is shown.
dterm_int_create :: proc(id: string, agent: Tui_Agent_Kind, cwd, meta: string, cols := 96, rows := 30, model_id := "", effort: Effort_Level = .Default, extra_args := "", resume := "") -> (t: ^Dterm, why: string) {
	if len(g_dterm.terms) >= DTERM_MAX do return nil, fmt.tprintf("%d terminals are already open", DTERM_MAX)
	t = new(Dterm)
	t.id = strings.clone(id)
	t.agent = agent
	t.launch_cwd = strings.clone(cwd)
	t.resume = strings.clone(resume)
	t.meta = strings.clone(meta)
	t.created = diri_now_unix()
	t.conn = -1
	t.ts = term_session_create(cols, rows)
	term_inject_set_launch_opts(t.ts, model_id, effort, extra_args)
	if !dt_spawn(t, cwd) {
		term_session_destroy(t.ts)
		t.ts = nil
		dt_destroy(t)
		return nil, "the terminal couldn't start"
	}
	sync.mutex_lock(&g_dterm.mu)
	append(&g_dterm.terms, t)
	sync.mutex_unlock(&g_dterm.mu)
	g_dterm.index_dirty = true
	t.fg_due_ms = dterm_now_ms() + DTERM_FG_DEBOUNCE_MS
	fam_created(t)
	return t, ""
}

dt_wake :: proc() {
	b := u8(1)
	if g_dterm.wake_w >= 0 do posix.write(posix.FD(g_dterm.wake_w), &b, 1)
}

// ── Daemon integration ───────────────────────────────────────────────────────

Dterm_Adopt :: struct {
	id:        string,
	master_fd: i32,
	pid:       i32,
	running:   bool,
	exited:    bool,
	exit_code: i32,
}

g_dterm_adopt: [dynamic]Dterm_Adopt // filled from a handoff file before dterm_service_start
g_dterm_adopt_listen: i32 = -1

// Starts the terminal thread. `state_path` decides where terminals are saved; empty = no disk.
dterm_service_start :: proc(sock_path, state_path: string) -> bool {
	context.allocator = runtime.heap_allocator() // the terminal thread frees what this allocates
	if g_dterm.started do return true
	g_dterm.sock_path = dterm_sock_path(sock_path)
	g_dterm.boot_time = dterm_boot_time()
	g_dterm.listen_fd = -1
	g_dterm.wake_r, g_dterm.wake_w = -1, -1
	if len(state_path) > 0 {
		dir := state_path
		if i := strings.last_index_byte(dir, '/'); i >= 0 do dir = dir[:i]
		g_dterm.dir = fmt.aprintf("%s/terms", dir)
		os.make_directory(g_dterm.dir)
		dt_load_index()
		dt_remove_stray_snapshots()
	}
	// Terminals handed over by the previous build keep running here.
	for &a in g_dterm_adopt {
		t := dt_find(a.id)
		if t == nil {
			t = new(Dterm)
			t.id = strings.clone(a.id)
			t.conn = -1
			t.ts = term_session_create(96, 30)
			t.ts.headless = true
			append(&g_dterm.terms, t)
		}
		delete(t.restore_note)
		t.restore_note = ""
		t.ts.master_fd = a.master_fd
		t.ts.pid = a.pid
		t.running = a.running
		t.exited = a.exited
		t.exit_code = a.exit_code
		t.ts.exited = a.exited
		t.ts.launch_agent = t.agent
		t.ts.agent_kind = t.agent
		if l, _, has := d1_launch_from_meta(t.meta); has && t.agent == .Generic do t.runs_agent = a.running && len(l.bin) > 0 // diri1_launch.odin
		t.ts.launch_cwd_len = copy(t.ts.launch_cwd_buf[:], t.launch_cwd)
		if t.running && a.master_fd < 0 do t.running = d1h_start(t, t.d1_sid) // runs in 1.0's holder: connect again
		delete(a.id)
	}
	clear(&g_dterm_adopt)
	if g_dterm_adopt_listen >= 0 {
		g_dterm.listen_fd = g_dterm_adopt_listen
		g_dterm_adopt_listen = -1
	} else {
		lfd := diri_uds_listen(strings.clone_to_cstring(g_dterm.sock_path, context.temp_allocator))
		if lfd < 0 do return false
		g_dterm.listen_fd = lfd
	}
	diri_fd_set_cloexec(g_dterm.listen_fd, 1)
	posix.listen(posix.FD(g_dterm.listen_fd), 128) // every pane of a restored window may connect at once
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return false
	g_dterm.wake_r, g_dterm.wake_w = i32(fds[0]), i32(fds[1])
	for f in fds {
		fl := posix.fcntl(f, .GETFL)
		posix.fcntl(f, .SETFL, fl | posix.O_NONBLOCK)
		diri_fd_set_cloexec(i32(f), 1)
	}
	g_dterm.index_dirty = true
	fam_service_start()
	g_dterm.th = thread.create(dt_loop)
	if g_dterm.th == nil do return false
	g_dterm.started = true
	thread.start(g_dterm.th)
	return true
}

// Daemon exit: save everything; with `kill`, end the processes too (forced stop). Without it the
// shells get SIGHUP when the masters close, and come back from disk next time.
dterm_service_stop :: proc(kill: bool) {
	context.allocator = runtime.heap_allocator() // the terminal thread frees what this allocates
	if !g_dterm.started do return
	g_dterm.stop = true
	dt_wake()
	thread.join(g_dterm.th)
	thread.destroy(g_dterm.th)
	dterm_ending_tick(0, all = true)
	for t in g_dterm.terms do dterm_conversation_update(t) // term_conversation.odin: while the agents still run
	dterm_save_all()
	for t in g_dterm.terms {
		if kill && t.ts != nil && t.ts.pid > 0 && !t.ts.exited do diri_proc_kill_group(t.ts.pid)
		if t.conn >= 0 do diri_fd_close(t.conn)
		t.conn = -1
	}
	if g_dterm.listen_fd >= 0 {
		diri_fd_close(g_dterm.listen_fd)
		diri_unlink_file(strings.clone_to_cstring(g_dterm.sock_path, context.temp_allocator))
	}
	if g_dterm.wake_r >= 0 do diri_fd_close(g_dterm.wake_r)
	if g_dterm.wake_w >= 0 do diri_fd_close(g_dterm.wake_w)
	for t in g_dterm.terms do dt_destroy(t)
	delete(g_dterm.terms)
	delete(g_dterm.dir)
	delete(g_dterm.sock_path)
	fam_service_stop()
	g_dterm = {}
}

// A Mac shutting down sends SIGTERM: the daemon then saves and exits like a stop, so the
// restart finds every screen as it was.
g_dterm_sigterm: i32

@(private = "file")
dt_on_sigterm :: proc "c" (sig: posix.Signal) {
	g_dterm_sigterm = 1
}

dterm_catch_sigterm :: proc() {
	posix.signal(.SIGTERM, dt_on_sigterm)
}

dterm_sigterm_seen :: proc() -> bool {
	return sync.atomic_load(&g_dterm_sigterm) != 0
}

// Live terminals (a process runs in them), for the stop refusal and status.
dterm_running_count :: proc() -> int {
	if !g_dterm.started do return 0
	sync.mutex_lock(&g_dterm.mu)
	defer sync.mutex_unlock(&g_dterm.mu)
	n := 0
	for t in g_dterm.terms do if t.running && t.d1 == nil do n += 1 // a Diri 1.0 session outlives this daemon
	return n
}

// A tab still open here whose program ended. Its text only survives an upgrade (dt_load_index), so
// the daemon doesn't quit by itself under it (daemon_rest.odin).
dterm_has_ended_tab :: proc() -> bool {
	if !g_dterm.started do return false
	sync.mutex_lock(&g_dterm.mu)
	defer sync.mutex_unlock(&g_dterm.mu)
	for t in g_dterm.terms do if dterm_ended_tab(t) do return true
	return false
}

dterm_ended_tab :: proc(t: ^Dterm) -> bool {return t.exited && !t.running && !t.closed}

// Handoff, old daemon: park the thread (it saves every snapshot first), then list what the new
// build must adopt. App connections are closed: the app reattaches and gets a snapshot.
g_dterm_handoff_fds: [dynamic]i32

dterm_handoff_park :: proc() {
	if !g_dterm.started || g_dterm.park do return
	g_dterm.park = true
	dt_wake()
	sync.sema_wait(&g_dterm.parked)
	dterm_ending_tick(0, all = true) // the next build doesn't know about them
}

// Writes the parked terminals into the handoff file (nothing unless dterm_handoff_park ran).
dterm_handoff_write :: proc(sb: ^strings.Builder, fds: ^[dynamic]i32) {
	clear(fds)
	if !g_dterm.started || !g_dterm.park do return
	strings.write_string(sb, `,"terms":{"listen_fd":`)
	fmt.sbprintf(sb, "%d", g_dterm.listen_fd)
	append(fds, g_dterm.listen_fd)
	strings.write_string(sb, `,"list":[`)
	n := 0
	for t in g_dterm.terms {
		if t.ts == nil do continue
		if n > 0 do strings.write_byte(sb, ',')
		n += 1
		strings.write_string(sb, `{"id":`)
		json_write_str(sb, t.id)
		fmt.sbprintf(sb, `,"master_fd":%d,"pid":%d,"running":%v,"exited":%v,"exit_code":%d}`,
			t.ts.master_fd, t.ts.pid, t.running, t.exited, t.exit_code)
		if t.ts.master_fd >= 0 do append(fds, t.ts.master_fd)
	}
	strings.write_string(sb, "]}")
}

// The exec failed: carry on.
dterm_handoff_unpark :: proc() {
	if !g_dterm.started || !g_dterm.park do return
	g_dterm.park = false
	sync.sema_post(&g_dterm.unpark)
}

// Handoff, about to exec: app connections are dropped (CLOEXEC), the app reattaches.
dterm_handoff_close_conns :: proc() {
	for t in g_dterm.terms do if t.conn >= 0 {
		diri_fd_close(t.conn)
		t.conn = -1
	}
}

// Handoff, new daemon: read the "terms" object before dterm_service_start.
dterm_handoff_adopt :: proc(root: json.Object, adopt_fd: proc(fd: int) -> i32) {
	context.allocator = runtime.heap_allocator() // the terminal thread frees what this allocates
	to, ok := root["terms"].(json.Object)
	if !ok do return
	g_dterm_adopt_listen = adopt_fd(json_obj_int(to, "listen_fd", -1))
	arr, _ := to["list"].(json.Array)
	for v in arr {
		o := v.(json.Object) or_continue
		id := json_obj_str(o, "id", "")
		if !dt_id_ok(id) do continue
		append(&g_dterm_adopt, Dterm_Adopt{
			id        = strings.clone(id),
			master_fd = adopt_fd(json_obj_int(o, "master_fd", -1)),
			pid       = i32(json_obj_int(o, "pid", -1)),
			running   = json_obj_bool(o, "running", false),
			exited    = json_obj_bool(o, "exited", false),
			exit_code = i32(json_obj_int(o, "exit_code", 0)),
		})
	}
}

// ── For phones (phone_term.odin) ─────────────────────────────────────────────
// Terminal thread only, except phone_dterm_wake.

phone_dterm_wake :: proc() {
	if g_dterm.started do dt_wake()
}

phone_dterm_find :: proc(id: string) -> ^Dterm {
	return dt_find(id)
}

phone_dterm_input :: proc(t: ^Dterm, bytes: []u8) {
	if t.d1 != nil && !t.d1.owns do d1h_focus(t, true)
	append(&t.tin, ..bytes)
	dt_flush_input(t)
	fam_on_input(t, bytes)
	if t.fg_due_ms == 0 do t.fg_due_ms = dterm_now_ms() + DTERM_FG_DEBOUNCE_MS
}

phone_dterm_resize :: proc(t: ^Dterm, cols, rows: int) {
	dt_resize(t, cols, rows)
	dt_flush(t)
}

// A session from Diri 1.0 that has no terminal yet: the attach the app sends, with nobody attached.
phone_dterm_attach :: proc(hello: string) -> bool {
	v, err := json.parse(transmute([]u8)hello, allocator = context.temp_allocator)
	o, ok := v.(json.Object)
	if err != .None || !ok do return false
	if t := dt_find(json_obj_str(o, "id", "")); t != nil do return !t.closed
	if !dt_attach(-1, o) do return false
	phone_term_changed(dt_find(json_obj_str(o, "id", "")))
	return true
}

// What attaching does for a terminal restored from disk: the note, then the shell or agent again.
phone_dterm_start :: proc(t: ^Dterm) -> bool {
	if t.running || t.exited do return false
	if d1h_start(t, t.d1_sid) {
		delete(t.restore_note)
		t.restore_note = ""
		g_dterm.index_dirty = true
		return true
	}
	if len(t.restore_note) > 0 do dt_mark_restored(t)
	cwd := len(t.cwd) > 0 && os.exists(t.cwd) ? t.cwd : t.launch_cwd
	if !dt_spawn(t, cwd) do return false
	g_dterm.index_dirty = true
	return true
}
