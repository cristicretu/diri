package diri

// Durable conversation journal: no conversation is lost to a crash, a kill or a daemon swap.
//
// state.json is a snapshot. The journal is the record it can be rebuilt from, written so
// a message is committed before any provider effect runs (event appended in the same
// transaction as its projection, then the provider start is dispatched from an outbox):
//
//   <state dir>/journal/threads.jsonl  conversation log: every prompt the moment Enter is pressed
//                                      (app) and again when the daemon takes it, titles, session
//                                      ids, turn ends, closes and reopens. Small: about the size
//                                      of everything the person ever typed.
//   <state dir>/journal/stream.jsonl   reply progress: text and step deltas per turn, appended at
//                                      most every JOURNAL_FLUSH_MS while a reply streams. Written
//                                      only by the daemon.
//
// Order of a send:
//   1. App, on Enter: `u` record written (one write(2), O_APPEND) before the socket write and
//      before the session shows. A write that returned survives any process death; fsync follows.
//   2. Daemon, on receipt: `u` record again (same id), fsync, then state.json, then the agent spawns.
//      state.json may come up to two minutes later when these files have all that is new (state_save.odin).
//   3. While streaming: `a` records (text from an offset, steps from an index) every ≤ 200 ms.
//   4. Turn end: last `a` flush, `e` record, fsync of both files.
//
// Records are one JSON object per line. A torn last line (crash mid-write) fails to parse and is
// skipped; the next writer starts on a fresh line, so the rest stays readable. Every message has
// a journal id (`jid`, kept in state.json too), so replay is idempotent: a record whose message is
// already in the snapshot is not applied twice.
//
// Daemon start replays both files into the snapshot. A thread missing from state.json comes back;
// a turn that never got its `e` record and has no running agent is marked interrupted with a plain
// "send a message to continue" (the provider session id is journaled, so the CLI resumes).
//
// A turn's `u` record also has the chat's own permissions, so a turn picked up again from here
// (turn_resume.odin) never runs with wider ones than the person chose.
//
// Messages cut from a chat (edit, retry, revert) write `w`, and replay leaves them out.
//
// Nothing is removed from the journal. Closing a session writes `x` and keeps it searchable in
// history (⌘⇧H), which reads threads.jsonl and can reopen any of them. A follow-up taken back out
// of the queue before it ran writes `d`, and replay leaves it out.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:hash/xxhash"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "../sysport/posix"
import "core:time"

JOURNAL_FLUSH_MS     :: 200
JOURNAL_THREADS_FILE :: "threads.jsonl"
JOURNAL_STREAM_FILE  :: "stream.jsonl"
JOURNAL_INTERRUPTED  :: "This reply was interrupted. Send a message to continue."
F_FULLFSYNC          :: 51 // <sys/fcntl.h>: flush the drive's cache too

Journal_Sync :: enum u8 {
	None, // write(2) only: survives a killed process
	Fsync,
	Full, // F_FULLFSYNC: survives power loss
}

Journal_Stats :: struct {
	records:   int,
	bytes:     int,
	fsyncs:    int,
	write_ns:  i64,
	fsync_ns:  i64,
	max_write: i64,
}

// ── Files ────────────────────────────────────────────────────────────────────

journal_dir_for_state :: proc(state_path: string, allocator := context.allocator) -> string {
	if len(state_path) == 0 do return ""
	slash := strings.last_index_byte(state_path, '/')
	base := slash > 0 ? state_path[:slash] : "."
	return fmt.aprintf("%s/journal", base, allocator = allocator)
}

// O_APPEND, so the app and the daemon can both write threads.jsonl: each record is one write(2).
journal_open :: proc(dir, name: string) -> i32 {
	if len(dir) == 0 do return -1
	diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	path := fmt.tprintf("%s/%s", dir, name)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {.WRONLY, .APPEND, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 do return -1
	// A record cut short by a crash has no newline: start the next one on a fresh line.
	rfd := posix.open(cpath, {.CLOEXEC})
	if rfd >= 0 {
		if posix.lseek(rfd, -1, .END) >= 0 {
			b: [1]u8
			if posix.read(rfd, &b[0], 1) == 1 && b[0] != '\n' {
				nl := [1]u8{'\n'}
				if posix.write(fd, &nl[0], 1) != 1 do diri_append_torn(i32(fd), 1)
			}
		}
		posix.close(rfd)
	}
	return i32(fd)
}

journal_close :: proc(fd: ^i32) {
	if fd^ > 0 do posix.close(posix.FD(fd^)) // 0 = a zero-valued struct, never ours
	fd^ = -1
}

journal_sync :: proc(fd: i32, mode: Journal_Sync, stats: ^Journal_Stats = nil) {
	if fd < 0 || mode == .None do return
	t0 := time.tick_now()
	if mode == .Full {
		if posix.fcntl(posix.FD(fd), posix.FCNTL_Cmd(F_FULLFSYNC)) != 0 do _ = posix.fsync(posix.FD(fd))
	} else {
		_ = posix.fsync(posix.FD(fd))
	}
	if stats != nil {
		stats.fsyncs += 1
		stats.fsync_ns += i64(time.tick_since(t0))
	}
}

// One record = one write(2) of `line` plus its newline. 0, -2 when the disk is full, -1 otherwise.
journal_append :: proc(fd: i32, line: string, mode: Journal_Sync = .None, stats: ^Journal_Stats = nil) -> i32 {
	if fd < 0 || len(line) == 0 do return -1
	t0 := time.tick_now()
	buf := make([]u8, len(line) + 1, context.temp_allocator)
	copy(buf, line)
	buf[len(line)] = '\n'
	if rc := diri_append_record(fd, raw_data(buf), i32(len(buf))); rc != 0 do return rc
	if stats != nil {
		ns := i64(time.tick_since(t0))
		stats.records += 1
		stats.bytes += len(buf)
		stats.write_ns += ns
		stats.max_write = max(stats.max_write, ns)
	}
	journal_sync(fd, mode, stats)
	return 0
}

// The daemon's records wait for a disk that is full (save_keep.odin).
@(private = "file")
jd_threads :: proc(j: ^Daemon_Journal, line: string, mode: Journal_Sync = .None) -> (written: bool) {
	return append_or_keep(&j.threads_fd, j.dir, JOURNAL_THREADS_FILE, line, mode, &j.stats)
}

// "m-<unix>-<hex>": unique per message, shared by the app and daemon records of one send.
journal_new_jid :: proc(allocator := context.allocator) -> string {
	@(static) seq: u32
	seq += 1
	return fmt.aprintf("m-%d-%x%04x%04x", diri_now_unix(), posix.getpid(), seq & 0xFFFF, u32(time.tick_now()._nsec) & 0xFFFF, allocator = allocator)
}

// ── Records ──────────────────────────────────────────────────────────────────

Journal_User_Rec :: struct {
	tid, jid:           string,
	text, model:        string,
	attachments:        []string,
	att_refs:           int, // Store_Message.att_refs
	group_path:         string,
	group_idx:          int,
	cwd, parent:        string,
	host, rcwd, origin: string,
	turn:               bool, // written by the daemon as it starts the turn (assistant jid = jid + ".a")
	ts:                 i64,
	from:               string, // not the person's: a reply from this session, posted in the chat (group_chat.odin)
	from_note:          bool, // Store_Message.from_note
	perm:               Perm_Mode, // the chat's own; a turn's record says it also when there is none
}

@(private = "file")
jw_kv :: proc(sb: ^strings.Builder, key, val: string, always := false) {
	if len(val) == 0 && !always do return
	strings.write_string(sb, ",\"")
	strings.write_string(sb, key)
	strings.write_string(sb, "\":")
	json_write_str(sb, val)
}

journal_user_line :: proc(r: Journal_User_Rec, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, 0, len(r.text) + 256, allocator)
	strings.write_string(&sb, "{\"r\":\"u\",\"th\":")
	json_write_str(&sb, r.tid)
	jw_kv(&sb, "j", r.jid, true)
	fmt.sbprintf(&sb, ",\"ts\":%d,\"gi\":%d", r.ts, r.group_idx)
	if r.turn do strings.write_string(&sb, ",\"turn\":true")
	if r.from_note do strings.write_string(&sb, ",\"note\":true")
	jw_kv(&sb, "m", r.model)
	jw_kv(&sb, "g", r.group_path)
	jw_kv(&sb, "cwd", r.cwd)
	jw_kv(&sb, "p", r.parent)
	jw_kv(&sb, "host", r.host)
	jw_kv(&sb, "rcwd", r.rcwd)
	jw_kv(&sb, "org", r.origin)
	jw_kv(&sb, "from", r.from)
	jw_kv(&sb, "pm", perm_mode_wire(r.perm), r.turn)
	if len(r.attachments) > 0 {
		strings.write_string(&sb, ",\"atts\":[")
		for a, i in r.attachments {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, a)
		}
		strings.write_byte(&sb, ']')
	}
	if r.att_refs > 0 do fmt.sbprintf(&sb, ",\"ar\":%d", r.att_refs)
	jw_kv(&sb, "text", r.text, true)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

journal_simple_line :: proc(kind, tid: string, extra := "", allocator := context.temp_allocator, at: i64 = 0) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "{{\"r\":\"%s\",\"th\":", kind)
	json_write_str(&sb, tid)
	fmt.sbprintf(&sb, ",\"ts\":%d%s}}", at > 0 ? at : diri_now_unix(), extra)
	return strings.to_string(sb)
}

journal_title_line :: proc(tid, title: string) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, ",\"title\":")
	json_write_str(&sb, title)
	return journal_simple_line("t", tid, strings.to_string(sb))
}

journal_sid_line :: proc(tid, provider, sid: string) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	jw_kv(&sb, "p", provider, true)
	jw_kv(&sb, "sid", sid, true)
	return journal_simple_line("s", tid, strings.to_string(sb))
}

journal_end_line :: proc(tid, ajid, err: string, worked: int, interrupted: bool) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	jw_kv(&sb, "j", ajid, true)
	jw_kv(&sb, "err", err)
	if worked > 0 do fmt.sbprintf(&sb, ",\"w\":%d", worked)
	if interrupted do strings.write_string(&sb, ",\"int\":true")
	return journal_simple_line("e", tid, strings.to_string(sb))
}

// ── App side: the prompt is on disk before anything else happens ─────────────

Journal_Gui :: struct {
	fd:    i32,
	dir:   string,
	stats: Journal_Stats,
}

g_journal_gui := Journal_Gui{fd = -1}
g_journal_test_gui_dir: string // tests: where the app journal goes (unset = none in tests)

journal_gui_fd :: proc(c: ^Daemon_Client) -> i32 {
	when ODIN_TEST {
		if len(g_journal_test_gui_dir) == 0 do return -1
		dir := g_journal_test_gui_dir
	} else {
		dir := journal_dir_for_state(c != nil && len(c.state_path) > 0 ? c.state_path : diri_default_state_path(context.temp_allocator), context.temp_allocator)
	}
	if g_journal_gui.fd >= 0 && g_journal_gui.dir == dir do return g_journal_gui.fd
	journal_close(&g_journal_gui.fd)
	delete(g_journal_gui.dir)
	g_journal_gui.dir = strings.clone(dir)
	g_journal_gui.fd = journal_open(dir, JOURNAL_THREADS_FILE)
	return g_journal_gui.fd
}

// Called by daemon_client_send_prompt and send_instant before the prompt leaves the app.
journal_gui_record_send :: proc(c: ^Daemon_Client, jid, thread_id: string, group_idx: int, model_id, prompt, cwd: string, attachments: []string, remote: Remote_Chat_Target, from_note := false, perm := Perm_Mode.Unset) -> bool {
	when ODIN_TEST do if len(g_journal_test_gui_dir) == 0 do return false
	_ = journal_gui_fd(c)
	if len(g_journal_gui.dir) == 0 || len(jid) == 0 do return false
	gpath := ""
	if c != nil && group_idx >= 0 && group_idx < len(c.state.groups) do gpath = c.state.groups[group_idx].path
	parent := ""
	if c != nil && len(thread_id) > 0 {
		if ti := store_find_thread(&c.state, thread_id); ti >= 0 do parent = c.state.threads[ti].parent_id
	}
	line := journal_user_line({
		tid = thread_id, jid = jid, text = prompt, model = model_id, attachments = attachments,
		att_refs = att_refs_for(prompt, len(attachments)), group_path = gpath, group_idx = group_idx, cwd = cwd, parent = parent,
		host = remote.host, rcwd = remote.remote_cwd, origin = remote.origin, ts = diri_now_unix(), from_note = from_note, perm = perm,
	})
	// write(2) now (survives any crash of either process); fsync off the main thread.
	if append_or_keep(&g_journal_gui.fd, g_journal_gui.dir, JOURNAL_THREADS_FILE, line, .None, &g_journal_gui.stats) {
		when ODIN_TEST {
			journal_sync(g_journal_gui.fd, .Fsync, &g_journal_gui.stats)
		} else {
			diri_os_dispatch_async_bg(journal_gui_fsync_work, nil, nil)
		}
		return true
	}
	return false
}

// A message taken back while the new chat still waited for its worktree or daemon.
journal_gui_take_back :: proc(c: ^Daemon_Client, tid, jid: string) {
	when ODIN_TEST do if len(g_journal_test_gui_dir) == 0 do return
	_ = journal_gui_fd(c)
	if len(g_journal_gui.dir) == 0 do return
	_ = append_or_keep(&g_journal_gui.fd, g_journal_gui.dir, JOURNAL_THREADS_FILE, journal_unqueued_line(tid, jid), .Fsync, &g_journal_gui.stats)
}

// A chat the daemon never had, closed: its message is in the journal, and would bring it back at the
// daemon's next start. History keeps it.
journal_gui_record_closed :: proc(c: ^Daemon_Client, tid: string) {
	when ODIN_TEST do if len(g_journal_test_gui_dir) == 0 do return
	_ = journal_gui_fd(c)
	if len(g_journal_gui.dir) == 0 || len(tid) == 0 do return
	_ = append_or_keep(&g_journal_gui.fd, g_journal_gui.dir, JOURNAL_THREADS_FILE, journal_simple_line("x", tid), .None, &g_journal_gui.stats)
}

@(private = "file")
journal_gui_fsync_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	if g_journal_gui.fd >= 0 do _ = posix.fsync(posix.FD(g_journal_gui.fd))
}

// History / search: bring a closed or lost conversation back from the journal, then select it.
journal_gui_reopen :: proc(app: ^App_State, tid: string, from_note := false) {
	if len(tid) == 0 do return
	g_search.pending_open_note = from_note
	g_search.pending_open_len = set_buf(g_search.pending_open_tid[:], tid)
	g_search.pending_open_slen = 0
	g_search.pending_open_until = app.elapsed_sec + 10.0
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"journal_reopen\",\"thread_id\":")
	json_write_str(&sb, tid)
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
}

// ── Daemon side ──────────────────────────────────────────────────────────────

Journal_Turn :: struct {
	ajid:        string,
	text_len:    int,
	text_hash:   u64,
	step_hashes: [dynamic]u64,
	sids:        [4]string, // claude, codex, gemini, grok as last journaled
}

Daemon_Journal :: struct {
	ready:       bool,
	synced:      int, // stats.bytes when journal_daemon_sync_all last ran
	listed:      bool, // the folder's own list of these files is on the disk too
	dir:         string,
	threads_fd:  i32,
	stream_fd:   i32,
	pending_jid: string, // jid of the send being handled; taken by the next launch
	turns:       map[string]Journal_Turn,
	last_flush:  time.Tick,
	stats:       Journal_Stats,
	replay_ms:   f64,
	closed_fd:   i32, // closed.jsonl, opened on the first close
	bg_count:    int, // threads closed while their agent works (closed_bg)
	bg_order:    [dynamic]string, // their ids in close order, for ⌘⇧T
}

@(private = "file")
jt_turn_destroy :: proc(t: ^Journal_Turn) {
	delete(t.ajid)
	delete(t.step_hashes)
	for s in t.sids do delete(s)
	t^ = {}
}

journal_daemon_close :: proc(d: ^Daemon) {
	j := &d.journal
	journal_close(&j.threads_fd)
	journal_close(&j.stream_fd)
	if j.closed_fd > 0 do journal_close(&j.closed_fd)
	for s in j.bg_order do delete(s)
	delete(j.bg_order)
	for k, &v in j.turns {
		delete(k)
		jt_turn_destroy(&v)
	}
	delete(j.turns)
	delete(j.pending_jid)
	delete(j.dir)
	j^ = {threads_fd = -1, stream_fd = -1, closed_fd = -1}
}

// Opens the journal next to state.json and replays it into the loaded snapshot.
// Call after state.json is loaded and handoff agents are adopted.
journal_daemon_boot :: proc(d: ^Daemon, dir := "") -> Journal_Apply_Result {
	j := &d.journal
	j.dir = len(dir) > 0 ? strings.clone(dir) : journal_dir_for_state(d.state_path)
	j.threads_fd = journal_open(j.dir, JOURNAL_THREADS_FILE)
	j.stream_fd = journal_open(j.dir, JOURNAL_STREAM_FILE)
	j.ready = len(j.dir) > 0 // a file that can't be opened now may open later: its records wait (save_keep.odin)
	j.last_flush = time.tick_now()
	if !j.ready do return {}

	t0 := time.tick_now()
	jr: Journal_Replay
	journal_load(&jr, j.dir, false, d.state.journal_at)
	d.state.journal_at = {}
	defer journal_replay_destroy(&jr)
	running := make(map[string]bool, len(d.jobs) + 1, context.temp_allocator)
	for &job in d.jobs do running[job.thread_id] = true
	res := journal_apply(&jr, &d.state, running)
	for &it in res.interrupted {
		_ = jd_threads(&d.journal, journal_end_line(it.tid, it.ajid, JOURNAL_INTERRUPTED, 0, true))
	}
	journal_daemon_taken_back(d, &res)
	if len(res.interrupted) > 0 do journal_sync(j.threads_fd, .Fsync, &j.stats)
	for &th in d.state.threads do if th.closed_bg do j.bg_count += 1
	journal_daemon_settle_bg(d) // closed while working, and the agent did not survive the restart
	j.replay_ms = time.duration_milliseconds(time.tick_since(t0))
	if res.changed {
		dlog("journal restored %d sessions and %d messages (%d interrupted, %d taken-back follow-ups removed) in %.1f ms", res.threads_added, res.msgs_added + res.msgs_updated, len(res.interrupted), len(res.taken_back), j.replay_ms)
		daemon_save_state(d)
	}
	return res
}

// daemon_handle_send: remember the app's message id for the launch it leads to.
journal_daemon_take_send :: proc(d: ^Daemon, obj: json.Object) {
	delete(d.journal.pending_jid)
	d.journal.pending_jid = strings.clone(json_obj_str(obj, "msg_id", ""))
}

// daemon_launch_thread_turn, after the user message and reply placeholder are appended and
// before state.json is written or the agent spawns.
// `open` = the reply starts now (journal_daemon_turn_open says when otherwise).
journal_daemon_turn_begin :: proc(d: ^Daemon, th: ^Store_Thread, user_idx, asst_idx: int, open := true) {
	j := &d.journal
	jid := j.pending_jid
	j.pending_jid = ""
	if len(jid) == 0 || !journal_jid_ok(jid) {
		delete(jid)
		jid = journal_new_jid()
	}
	if user_idx >= 0 && user_idx < len(th.messages) {
		existing := th.messages[user_idx].jid
		if len(existing) > 0 && existing != jid {
			// Re-answering an already-journaled user message (e.g. crash auto-resume):
			// keep the user message's original jid so replay never duplicates it, and give
			// the new reply its own fresh assistant jid.
			if asst_idx >= 0 && asst_idx < len(th.messages) {
				delete(th.messages[asst_idx].jid)
				th.messages[asst_idx].jid = fmt.aprintf("%s.a", jid)
			}
			delete(jid)
			if j.ready && open do journal_daemon_turn_open(d, th, asst_idx)
			return
		}
		delete(th.messages[user_idx].jid)
		th.messages[user_idx].jid = jid
	} else {
		delete(jid)
		return
	}
	if asst_idx >= 0 && asst_idx < len(th.messages) {
		delete(th.messages[asst_idx].jid)
		th.messages[asst_idx].jid = fmt.aprintf("%s.a", jid)
	}
	if !j.ready do return
	um := &th.messages[user_idx]
	gpath := ""
	if th.group_idx >= 0 && th.group_idx < len(d.state.groups) do gpath = d.state.groups[th.group_idx].path
	line := journal_user_line({
		tid = th.id, jid = jid, text = um.text, model = th.model_id, attachments = um.attachments[:],
		att_refs = um.att_refs, group_path = gpath, group_idx = th.group_idx, cwd = th.cwd, parent = th.parent_id,
		host = th.host, rcwd = th.remote_cwd, origin = th.origin, turn = true, ts = diri_now_unix(),
		from = um.from_user ? "" : um.mention.child_thread_id, from_note = um.from_note, perm = th.perm_mode,
	})
	if jd_threads(&d.journal, line, .Fsync) && asst_idx >= 0 && asst_idx < len(th.messages) {
		am := &th.messages[asst_idx]
		if um.from_user && !message_has_mention(um) && um.model_id == th.model_id && am.model_id == th.model_id && len(am.text) == 0 && len(am.steps) == 0 {
			for m in ([2]^Store_Message{um, am}) do m.journal_sum, m.journal_shell = journal_message_sum(m), journal_message_shell(m)
		}
	}
	// Title so far (provisional) for history, until the generated one arrives.
	if len(th.title) > 0 do _ = jd_threads(&d.journal, journal_title_line(th.id, th.title))

	if open do journal_daemon_turn_open(d, th, asst_idx)
}

// The reply at `idx` is the one being written from here on; an unfinished one before it ends.
journal_daemon_turn_open :: proc(d: ^Daemon, th: ^Store_Thread, idx: int) {
	j := &d.journal
	if !j.ready || idx < 0 || idx >= len(th.messages) || len(th.messages[idx].jid) == 0 do return
	ajid := strings.clone(th.messages[idx].jid)
	if old, ok := j.turns[th.id]; ok {
		// Steered: the reply it replaces ends here.
		o := old
		journal_daemon_flush_turn(d, th.id, &o)
		_ = jd_threads(&d.journal, journal_end_line(th.id, o.ajid, "", 0, false))
		jt_turn_destroy(&o)
		j.turns[th.id] = Journal_Turn{ajid = ajid}
	} else {
		j.turns[strings.clone(th.id)] = Journal_Turn{ajid = ajid}
	}
	tt := &j.turns[th.id]
	journal_daemon_sids(d, th, tt)
}

// A queued follow-up is journaled when it is queued, not only when it runs.
journal_daemon_queued :: proc(d: ^Daemon, th: ^Store_Thread, q: ^Queued_Message) {
	j := &d.journal
	jid := j.pending_jid
	j.pending_jid = ""
	if len(jid) == 0 || !journal_jid_ok(jid) {
		delete(jid)
		jid = journal_new_jid()
	}
	delete(q.jid)
	q.jid = jid
	if !j.ready do return
	gpath := ""
	if th.group_idx >= 0 && th.group_idx < len(d.state.groups) do gpath = d.state.groups[th.group_idx].path
	line := journal_user_line({
		tid = th.id, jid = jid, text = q.prompt, model = q.model_id, attachments = q.attachments[:],
		att_refs = att_refs_for(q.prompt, len(q.attachments)), group_path = gpath, group_idx = th.group_idx, cwd = len(q.cwd) > 0 ? q.cwd : th.cwd, parent = th.parent_id,
		host = th.host, rcwd = th.remote_cwd, origin = th.origin, ts = diri_now_unix(),
	})
	_ = jd_threads(&d.journal, line, .Fsync)
}

// A queued follow-up taken back before it ran: removed, cleared, or edited (the new text is queued
// under a new id). Replay leaves it out; a Diri without this record kind skips the line.
journal_daemon_unqueued :: proc(d: ^Daemon, tid: string, q: ^Queued_Message) {
	j := &d.journal
	if !j.ready || len(q.jid) == 0 do return
	_ = jd_threads(&d.journal, journal_unqueued_line(tid, q.jid), .Fsync)
}

journal_unqueued_line :: proc(tid, jid: string) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	jw_kv(&sb, "j", jid, true)
	return journal_simple_line("d", tid, strings.to_string(sb))
}

// Replay removed saved ghosts: their `d` records, so no replay brings them back.
journal_daemon_taken_back :: proc(d: ^Daemon, res: ^Journal_Apply_Result) {
	if !d.journal.ready do return
	for &g in res.taken_back do _ = jd_threads(&d.journal, journal_unqueued_line(g.tid, g.ajid))
	if len(res.taken_back) > 0 do journal_sync(d.journal.threads_fd, .Fsync, &d.journal.stats)
}

journal_jid_ok :: proc(jid: string) -> bool {
	if len(jid) < 3 || len(jid) > 64 do return false
	for b in transmute([]u8)jid {
		ok := (b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '-' || b == '.' || b == '_'
		if !ok do return false
	}
	return true
}

@(private = "file")
journal_daemon_sids :: proc(d: ^Daemon, th: ^Store_Thread, tt: ^Journal_Turn) {
	cur := [4]string{th.claude_sid, th.codex_sid, th.gemini_sid, th.grok_sid}
	// A bare sid recovered without its pinned resume point would revive a retracted prompt.
	if len(th.claude_drop_turn) > 0 do cur[0] = ""
	names := [4]string{"claude", "codex", "gemini", "grok"}
	for i in 0 ..< 4 {
		if len(cur[i]) == 0 || cur[i] == tt.sids[i] do continue
		_ = jd_threads(&d.journal, journal_sid_line(th.id, names[i], cur[i]))
		delete(tt.sids[i])
		tt.sids[i] = strings.clone(cur[i])
	}
}

journal_find_msg :: proc(th: ^Store_Thread, jid: string) -> int {
	if len(jid) == 0 do return -1
	#reverse for &m, i in th.messages do if m.jid == jid do return i
	return -1
}

// Writes what changed in the reply since the last flush: text from the first changed byte,
// steps from the first changed index. Cost is one hash pass over the reply; nothing when idle.
@(private = "file")
journal_daemon_flush_turn :: proc(d: ^Daemon, tid: string, tt: ^Journal_Turn) {
	ti := store_find_thread(&d.state, tid)
	if ti < 0 do return
	th := &d.state.threads[ti]
	journal_daemon_sids(d, th, tt)
	mi := journal_find_msg(th, tt.ajid)
	if mi < 0 do return
	m := &th.messages[mi]

	text_at := -1
	// The whole reply is checked on every flush (it may have been replaced, not only added to), so
	// the hash has to be fast: long replies made fnv the daemon's largest cost.
	same := len(m.text) >= tt.text_len && (tt.text_len == 0 || xxhash.XXH3_64(transmute([]u8)m.text[:tt.text_len]) == tt.text_hash)
	if !same do text_at = 0
	else if len(m.text) > tt.text_len do text_at = tt.text_len
	steps_at := -1
	for s, si in m.steps {
		h := journal_step_hash(m, si)
		if si >= len(tt.step_hashes) || tt.step_hashes[si] != h {
			steps_at = si
			break
		}
	}
	if steps_at < 0 && len(m.steps) < len(tt.step_hashes) do steps_at = len(m.steps)
	if text_at < 0 && steps_at < 0 do return

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"r\":\"a\",\"th\":")
	json_write_str(&sb, tid)
	strings.write_string(&sb, ",\"j\":")
	json_write_str(&sb, tt.ajid)
	if text_at >= 0 {
		fmt.sbprintf(&sb, ",\"ta\":%d,\"t\":", text_at)
		json_write_str(&sb, m.text[text_at:])
		tt.text_len = len(m.text)
		tt.text_hash = len(m.text) > 0 ? xxhash.XXH3_64(transmute([]u8)m.text) : 0 // it stops the program on an empty string
	}
	if steps_at >= 0 {
		fmt.sbprintf(&sb, ",\"sa\":%d,\"s\":[", steps_at)
		for s, i in m.steps[steps_at:] {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, s)
		}
		strings.write_byte(&sb, ']')
		// Their kinds from the same index ("k"); replay before kinds existed ignores the key.
		if steps_at < len(m.step_meta) do store_write_step_meta(&sb, m.step_meta[steps_at:], len(m.steps) - steps_at, "k")
		resize(&tt.step_hashes, len(m.steps))
		for _, si in m.steps do tt.step_hashes[si] = journal_step_hash(m, si)
	}
	strings.write_byte(&sb, '}')
	ok := append_or_keep(&d.journal.stream_fd, d.journal.dir, JOURNAL_STREAM_FILE, strings.to_string(sb), .None, &d.journal.stats)
	m.journal_sum = ok ? journal_message_sum(m, false) : 0
}

// ── What state.json need not say again (state_save.odin) ─────────────────────

Journal_At :: struct {
	threads, stream: i64, // bytes
}

// A message's text, steps and time. Never 0.
journal_message_sum :: proc(m: ^Store_Message, with_time := true) -> u64 {
	h: [4]u64
	h[0] = len(m.text) > 0 ? xxhash.XXH3_64(transmute([]u8)m.text) : 0 // it stops the program on an empty string
	h[1] = u64(len(m.steps))
	for _, si in m.steps do h[2] = h[2] * 0x9E3779B97F4A7C15 + journal_step_hash(m, si)
	h[3] = with_time ? u64(m.worked_secs) : 0
	return max(1, xxhash.XXH3_64(slice.to_bytes(h[:])))
}

// Everything else about it that is saved, but when it began: replay has that to the second. Never 0.
journal_message_shell :: proc(m: ^Store_Message) -> u64 {
	c := m^
	c.text, c.steps, c.step_meta, c.worked_secs, c.started_at = "", nil, nil, 0, 0
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	store_message_write_json(&sb, &c)
	return max(1, xxhash.XXH3_64(sb.buf[:]))
}

journal_daemon_flush_all :: proc(d: ^Daemon) {
	for tid, &tt in d.journal.turns do journal_daemon_flush_turn(d, tid, &tt)
}

// The folder's list of its files, which a power cut can lose while it keeps what is in them.
@(private = "file")
journal_dir_sync :: proc(path: string) -> bool {
	when ODIN_OS == .Windows {
		return true // folders can't be synced there
	} else {
		fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CLOEXEC})
		if fd < 0 do return false
		defer posix.close(fd)
		return posix.fsync(fd) == .OK
	}
}

// Everything written so far is on the disk, as safe as a saved state.json.
journal_daemon_sync_all :: proc(d: ^Daemon) -> bool {
	j := &d.journal
	if j.threads_fd <= 0 || j.stream_fd <= 0 do return false
	if j.stats.bytes == j.synced do return true
	for fd in ([2]i32{j.stream_fd, j.threads_fd}) do if posix.fsync(posix.FD(fd)) != .OK do return false
	if !j.listed { // the files are only made once, and never replaced
		up := strings.last_index_byte(j.dir, '/')
		if !journal_dir_sync(j.dir) || (up > 0 && !journal_dir_sync(j.dir[:up])) do return false
		j.listed = true
	}
	j.synced = j.stats.bytes
	return true
}

// Zero when it can't be told, or when records that belong before this point are still to be written.
journal_daemon_at :: proc(d: ^Daemon) -> Journal_At {
	j := &d.journal
	if !j.ready || j.threads_fd <= 0 || j.stream_fd <= 0 || save_kept_any() do return {}
	a, b := posix.lseek(posix.FD(j.threads_fd), 0, .END), posix.lseek(posix.FD(j.stream_fd), 0, .END)
	return a > 0 && b >= 0 ? {i64(a), i64(b)} : {}
}

// A step's label and all that is kept about it: a kind or an outcome arriving after its label is a
// change to write. A new field of Step_Meta has to go in here too.
#assert(size_of(Step_Meta) == 24)
@(private = "file")
journal_step_hash :: proc(m: ^Store_Message, si: int) -> u64 {
	h := hash.fnv64a(transmute([]u8)m.steps[si])
	if si < len(m.step_meta) {
		k := m.step_meta[si]
		h ~= (u64(k.kind) << 56) ~ (u64(u32(k.add)) << 24) ~ u64(u32(k.del)) ~ 0x9E3779B97F4A7C15
		h = h * 0x100000001B3 ~ (u64(k.status) << 40) ~ (u64(k.has_exit) << 36) ~ u64(u32(k.exit_code))
	}
	return h
}

// daemon_poll_jobs: bounded flush interval for streamed replies.
journal_daemon_tick :: proc(d: ^Daemon) {
	j := &d.journal
	journal_daemon_settle_bg(d)
	if !j.ready || len(d.jobs) == 0 do return
	if time.duration_milliseconds(time.tick_since(j.last_flush)) < JOURNAL_FLUSH_MS do return
	j.last_flush = time.tick_now()
	for &job in d.jobs {
		tt, ok := &j.turns[job.thread_id]
		if !ok {
			if job.live.idle do continue // its turn ended; only background work runs (live_turns.odin)
			// Adopted from a handoff: pick up the turn from the message's id in the snapshot.
			ti := store_find_thread(&d.state, job.thread_id)
			if ti < 0 || job.msg_idx < 0 || job.msg_idx >= len(d.state.threads[ti].messages) do continue
			m := &d.state.threads[ti].messages[job.msg_idx]
			if len(m.jid) == 0 do m.jid = fmt.aprintf("%s.a", journal_new_jid(context.temp_allocator))
			j.turns[strings.clone(job.thread_id)] = Journal_Turn{ajid = strings.clone(m.jid)}
			tt = &j.turns[job.thread_id]
		}
		journal_daemon_flush_turn(d, job.thread_id, tt)
	}
}

// daemon_finish_job, before state.json is written: final flush, end record, fsync both files.
journal_daemon_turn_end :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job) {
	j := &d.journal
	if !j.ready do return
	tt, ok := &j.turns[th.id]
	if !ok do return
	journal_daemon_flush_turn(d, th.id, tt)
	worked := 0
	if mi := journal_find_msg(th, tt.ajid); mi >= 0 do worked = th.messages[mi].worked_secs
	journal_sync(j.stream_fd, .Fsync, &j.stats)
	ended := jd_threads(&d.journal, journal_end_line(th.id, tt.ajid, th.last_error, worked, false), .Full)
	if mi := journal_find_msg(th, tt.ajid); mi >= 0 {
		m := &th.messages[mi]
		// The record has its time; the rest is what was flushed, unless that failed or there was nothing to compare with.
		m.journal_sum = ended && m.journal_sum == journal_message_sum(m, false) ? journal_message_sum(m) : 0
	}
	key := th.id
	for k, &v in j.turns {
		if k == key {
			jt_turn_destroy(&v)
			delete_key(&j.turns, k)
			delete(k)
			break
		}
	}
}

journal_daemon_title :: proc(d: ^Daemon, tid, title: string) {
	if !d.journal.ready || len(title) == 0 do return
	_ = jd_threads(&d.journal, journal_title_line(tid, title))
}

journal_daemon_closed :: proc(d: ^Daemon, tid: string, closed: bool) {
	if !d.journal.ready || len(tid) == 0 do return
	_ = jd_threads(&d.journal, journal_simple_line(closed ? "x" : "o", tid), .Fsync)
}

// A cleared native id would otherwise be filled back in from the last turn at startup.
// Keep the new folder as well: History can reopen this chat before it has another turn.
journal_daemon_project :: proc(d: ^Daemon, th: ^Store_Thread) {
	if !d.journal.ready do return
	sb := strings.builder_make(context.temp_allocator)
	jw_kv(&sb, "cwd", th.cwd)
	if th.group_idx >= 0 && th.group_idx < len(d.state.groups) do jw_kv(&sb, "g", d.state.groups[th.group_idx].path)
	jw_kv(&sb, "repo", th.worktree_repo)
	jw_kv(&sb, "xs", th.codex_sid)
	_ = jd_threads(&d.journal, journal_simple_line("project", th.id, strings.to_string(sb)), .Fsync)
}

// Before messages[keep:] leave the chat: replay would put them back at its end. `new_session` = the
// agent's session goes too (store_thread_rewind); it still holds what was cut. A Diri without this
// record kind skips the line.
journal_daemon_cut :: proc(d: ^Daemon, th: ^Store_Thread, keep: int, new_session: bool) {
	journal_daemon_cut_range(d, th, keep, len(th.messages), new_session)
}

journal_daemon_cut_range :: proc(d: ^Daemon, th: ^Store_Thread, from, to: int, new_session := false) {
	j := &d.journal
	if !j.ready do return
	lo := clamp(from, 0, len(th.messages))
	hi := clamp(to, lo, len(th.messages))
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, ",\"j\":[")
	n := 0
	for i in lo ..< hi {
		if len(th.messages[i].jid) == 0 do continue
		if n > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, th.messages[i].jid)
		n += 1
	}
	strings.write_byte(&sb, ']')
	if n == 0 && !new_session do return
	if new_session do strings.write_string(&sb, ",\"new\":true")
	_ = jd_threads(&d.journal, journal_simple_line("w", th.id, strings.to_string(sb)), .Fsync)
}

// {"op":"journal_reopen"} and ⌘⇧T after a restart: a conversation the sidebar no longer has.
journal_daemon_reopen :: proc(d: ^Daemon, tid: string) {
	if len(tid) == 0 do return
	if ti := store_find_thread(&d.state, tid); ti >= 0 {
		if d.state.threads[ti].closed_bg {
			d.state.threads[ti].closed_bg = false
			d.journal.bg_count = max(0, d.journal.bg_count - 1)
			journal_daemon_closed(d, tid, false)
			limit_daemon_reopened(d, tid) // usage_limit.odin
			daemon_save_state(d)
		}
		daemon_broadcast_state(d)
		return
	}
	// Still on the ⌘Z stack: put that copy back.
	for i := len(d.closed_undo) - 1; i >= 0; i -= 1 {
		if d.closed_undo[i].thread.id != tid do continue
		th := d.closed_undo[i].thread
		ordered_remove(&d.closed_undo, i)
		inject_at(&d.state.threads, 0, th)
		journal_daemon_closed(d, tid, false)
		limit_daemon_reopened(d, tid)
		daemon_save_state(d)
		daemon_broadcast_state(d)
		return
	}
	if !d.journal.ready do return
	journal_daemon_closed(d, tid, false)
	// The snapshot taken at close holds everything, older messages included; the journal adds
	// anything after it (or is the only record).
	if snap, ok := journal_closed_snapshot(d.journal.dir, tid); ok {
		snap.group_idx = snap.group_idx < len(d.state.groups) ? snap.group_idx : -1
		snap.running = false
		inject_at(&d.state.threads, 0, snap)
	}
	jr: Journal_Replay
	journal_load(&jr, d.journal.dir, false)
	running := make(map[string]bool, len(d.jobs) + 1, context.temp_allocator)
	for &job in d.jobs do running[job.thread_id] = true
	res := journal_apply(&jr, &d.state, running)
	journal_replay_destroy(&jr)
	for &it in res.interrupted {
		_ = jd_threads(&d.journal, journal_end_line(it.tid, it.ajid, JOURNAL_INTERRUPTED, 0, true))
	}
	journal_daemon_taken_back(d, &res)
	if ti := store_find_thread(&d.state, tid); ti > 0 {
		th := d.state.threads[ti]
		ordered_remove(&d.state.threads, ti)
		inject_at(&d.state.threads, 0, th)
	}
	limit_daemon_reopened(d, tid)
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

// ── Replay ───────────────────────────────────────────────────────────────────

Jr_Msg :: struct {
	jid:         string,
	from_user:   bool,
	from:        string, // a reply posted by this session that started a turn (Journal_User_Rec.from)
	text:        [dynamic]u8,
	steps:       [dynamic]string,
	metas:       [dynamic]Step_Meta, // the steps' kinds, may be shorter
	atts:        []string,
	att_refs:    int,
	from_note:   bool,
	model:       string,
	ts:          i64,
	queued_recs: int, // `u` records without a turn: the app's at Enter, the daemon's when it queued it
	queued_ts:   i64, // the last of them
	ended:       bool,
	cut:         bool, // taken out of the chat (`w`): left out once the journal is read
	worked:      int,
	err:         string,
	newer:       bool, // recorded after the snapshot was saved (journal_at): this is how the reply ends
}

Jr_Thread :: struct {
	id:                 string,
	group_path, cwd:    string,
	worktree_repo:      string,
	moved, move_newer:  bool,
	model, title:       string,
	parent:             string,
	host, rcwd, origin: string,
	group_idx:          int,
	perm:               Perm_Mode, // as of the last turn, or of the app's record before any
	perm_turn:          bool,      // from a turn's record; older ones don't say
	created, updated:   i64,
	sids:               [4]string,
	sids_newer:         [4]bool, // recorded after the snapshot was saved
	closed:             bool,
	imported:           bool, // closed in the app it came from, not here
	dropped:            bool, // its only messages turned out to belong to another thread id
	msgs:               [dynamic]^Jr_Msg,
	order:              int,
	closed_at:          i64,
	working:            bool,   // closed while its agent was still running
	x_prompt:           string, // first prompt as recorded at close (sessions older than the journal)
}

Journal_Replay :: struct {
	arena:    virtual.Arena,
	alloc:    mem.Allocator,
	threads:  [dynamic]^Jr_Thread,
	by_id:    map[string]^Jr_Thread,
	by_jid:   map[string]^Jr_Msg,
	owner:    map[string]^Jr_Thread, // jid -> thread that holds it
	unqueued: map[string]bool, // jids with a `d` record that never ran
	lines:    int,
	bad:      int,
	bytes:    int,
}

journal_replay_destroy :: proc(jr: ^Journal_Replay) {
	virtual.arena_destroy(&jr.arena)
	jr^ = {}
}

@(private = "file")
jr_str :: proc(jr: ^Journal_Replay, obj: json.Object, key: string) -> string {
	return strings.clone(json_obj_str(obj, key, ""), jr.alloc)
}

@(private = "file")
jr_thread :: proc(jr: ^Journal_Replay, tid: string) -> ^Jr_Thread {
	if t, ok := jr.by_id[tid]; ok do return t
	t := new(Jr_Thread, jr.alloc)
	t.id = strings.clone(tid, jr.alloc)
	t.group_idx = -1
	t.msgs = make([dynamic]^Jr_Msg, jr.alloc)
	t.order = len(jr.threads)
	append(&jr.threads, t)
	jr.by_id[t.id] = t
	return t
}

@(private = "file")
jr_remove_msg :: proc(t: ^Jr_Thread, m: ^Jr_Msg) {
	for x, i in t.msgs {
		if x == m {
			ordered_remove(&t.msgs, i)
			break
		}
	}
	if len(t.msgs) == 0 do t.dropped = true
}

@(private = "file")
jr_new_msg :: proc(jr: ^Journal_Replay, t: ^Jr_Thread, jid: string, from_user: bool, after: ^Jr_Msg = nil) -> ^Jr_Msg {
	m := new(Jr_Msg, jr.alloc)
	m.jid = strings.clone(jid, jr.alloc)
	m.from_user = from_user
	m.text = make([dynamic]u8, jr.alloc)
	m.steps = make([dynamic]string, jr.alloc)
	m.metas = make([dynamic]Step_Meta, jr.alloc)
	pos := len(t.msgs)
	if after != nil {
		for x, i in t.msgs do if x == after do pos = i + 1
	}
	inject_at(&t.msgs, pos, m)
	jr.by_jid[m.jid] = m
	jr.owner[m.jid] = t
	t.dropped = false
	return m
}

@(private = "file")
jr_apply_record :: proc(jr: ^Journal_Replay, obj: json.Object, newer := false) {
	kind := json_obj_str(obj, "r", "")
	tid := json_obj_str(obj, "th", "")
	ts := json_obj_i64(obj, "ts", 0)
	switch kind {
	case "u":
		jid := json_obj_str(obj, "j", "")
		if len(jid) == 0 do return
		turn := json_obj_bool(obj, "turn", false)
		// The app's own record can come after the daemon's: each writes what a full disk held back
		// when it can (save_keep.odin). It brings back neither a message taken out nor a closed chat.
		if !turn && jr.unqueued[jid] do return
		// The app may not know the id yet (older send path): key the thread by the message.
		if len(tid) == 0 do tid = fmt.tprintf("t-%s", jid[2:] if len(jid) > 2 else jid)
		t := jr_thread(jr, tid)
		if prev, ok := jr.owner[jid]; ok && prev != t {
			// Same message under another id (daemon minted its own): the daemon's record wins.
			if !turn do return
			jr_remove_msg(prev, jr.by_jid[jid])
			delete_key(&jr.by_jid, jid)
			delete_key(&jr.owner, jid)
		}
		if t.created == 0 do t.created = ts
		t.updated = max(t.updated, ts)
		if turn || ts > t.closed_at do t.closed = false
		if v := json_obj_str(obj, "g", ""); len(v) > 0 do t.group_path = strings.clone(v, jr.alloc)
		if v := json_obj_str(obj, "cwd", ""); len(v) > 0 do t.cwd = strings.clone(v, jr.alloc)
		if v := json_obj_str(obj, "m", ""); len(v) > 0 do t.model = strings.clone(v, jr.alloc)
		if v := json_obj_str(obj, "p", ""); len(v) > 0 do t.parent = strings.clone(v, jr.alloc)
		if v := json_obj_str(obj, "host", ""); len(v) > 0 do t.host = strings.clone(v, jr.alloc)
		if v := json_obj_str(obj, "rcwd", ""); len(v) > 0 do t.rcwd = strings.clone(v, jr.alloc)
		if v := json_obj_str(obj, "org", ""); len(v) > 0 do t.origin = strings.clone(v, jr.alloc)
		t.group_idx = json_obj_int(obj, "gi", t.group_idx)
		if v, has := obj["pm"]; has && (turn || !t.perm_turn) {
			t.perm, t.perm_turn = perm_mode_parse(json_val_str(v)), turn
		}
		m, have := jr.by_jid[jid]
		if !have {
			from := jr_str(jr, obj, "from")
			m = jr_new_msg(jr, t, jid, len(from) == 0)
			m.from = from
			strings_append(&m.text, json_obj_str(obj, "text", ""))
			m.model = jr_str(jr, obj, "m")
			m.ts = ts
			if av, aok := obj["atts"].(json.Array); aok {
				atts := make([]string, len(av), jr.alloc)
				for a, i in av do atts[i] = strings.clone(json_val_str(a), jr.alloc)
				m.atts = atts
			}
			m.att_refs = json_obj_int(obj, "ar", 0)
		}
		if turn && have && m.from_user { // the app's record came first: the chat has it as the daemon took it
			clear(&m.text)
			strings_append(&m.text, json_obj_str(obj, "text", ""))
			m.model = jr_str(jr, obj, "m")
			m.att_refs = json_obj_int(obj, "ar", 0)
			av, _ := obj["atts"].(json.Array)
			m.atts = make([]string, len(av), jr.alloc)
			for a, i in av do m.atts[i] = strings.clone(json_val_str(a), jr.alloc)
		}
		if json_obj_bool(obj, "note", false) do m.from_note = true
		if !turn {
			m.queued_recs += 1
			m.queued_ts = max(m.queued_ts, ts)
		}
		if turn {
			m.cut = false // answered again (turn_resume_dispatch)
			ajid := fmt.tprintf("%s.a", jid)
			if prev, ok := jr.by_jid[ajid]; ok {
				prev.cut = false
			} else {
				a := jr_new_msg(jr, t, ajid, false, m)
				a.model = m.model
				a.ts = ts
			}
		}
	case "a":
		jid := json_obj_str(obj, "j", "")
		m, ok := jr.by_jid[jid]
		if !ok {
			t := jr_thread(jr, tid)
			after: ^Jr_Msg
			if strings.has_suffix(jid, ".a") do after = jr.by_jid[jid[:len(jid) - 2]]
			m = jr_new_msg(jr, t, jid, false, after)
			m.ts = ts
		}
		if _, has := obj["t"]; has {
			ta := clamp(json_obj_int(obj, "ta", 0), 0, len(m.text))
			resize(&m.text, ta)
			strings_append(&m.text, json_obj_str(obj, "t", ""))
		}
		if sv, has := obj["s"].(json.Array); has {
			sa := clamp(json_obj_int(obj, "sa", 0), 0, len(m.steps))
			resize(&m.steps, sa)
			for s in sv do append(&m.steps, strings.clone(json_val_str(s), jr.alloc))
			if len(m.metas) > sa do resize(&m.metas, sa)
			if kv, has_k := obj["k"].(json.Array); has_k {
				for len(m.metas) < sa do append(&m.metas, Step_Meta{})
				for k in kv do if len(m.metas) < len(m.steps) do append(&m.metas, step_meta_parse(json_val_str(k)))
			}
		}
	case "d":
		jid := json_obj_str(obj, "j", "")
		m, ok := jr.by_jid[jid]
		if !ok || !m.from_user do return
		if _, ran := jr.by_jid[fmt.tprintf("%s.a", jid)]; ran do return // it went after all: keep it
		if t, has := jr.owner[jid]; has do jr_remove_msg(t, m)
		delete_key(&jr.by_jid, jid)
		delete_key(&jr.owner, jid)
		jr.unqueued[m.jid] = true
	case "e":
		if m, ok := jr.by_jid[json_obj_str(obj, "j", "")]; ok {
			m.ended = true
			m.worked = json_obj_int(obj, "w", 0)
			m.err = jr_str(jr, obj, "err")
		}
		if t, ok := jr.by_id[tid]; ok do t.updated = max(t.updated, ts)
	case "t":
		if t, ok := jr.by_id[tid]; ok {
			if v := json_obj_str(obj, "title", ""); len(v) > 0 do t.title = strings.clone(v, jr.alloc)
		}
	case "project":
		dir := jr_str(jr, obj, "cwd")
		if !path_abs(dir) do return
		t := jr_thread(jr, tid)
		t.group_path, t.cwd = jr_str(jr, obj, "g"), dir // its folder can be one inside the project's
		if len(t.group_path) == 0 do t.group_path = dir
		t.worktree_repo = jr_str(jr, obj, "repo")
		t.moved, t.move_newer = true, newer
		t.sids, t.sids_newer = {}, {}
		t.sids[1] = jr_str(jr, obj, "xs")
	case "s":
		if t, ok := jr.by_id[tid]; ok {
			i := -1
			switch json_obj_str(obj, "p", "") {
			case "claude": i = 0
			case "codex":  i = 1
			case "gemini": i = 2
			case "grok":   i = 3
			}
			if i >= 0 do t.sids[i], t.sids_newer[i] = jr_str(jr, obj, "sid"), newer
		}
	case "x":
		t := jr_thread(jr, tid)
		t.closed = true
		t.closed_at = ts
		t.updated = max(t.updated, ts)
		t.working = json_obj_bool(obj, "bg", false)
		t.imported = json_obj_bool(obj, "imp", false)
		if t.imported do t.dropped = false // brought over again
		if v := json_obj_str(obj, "title", ""); len(v) > 0 do t.title = strings.clone(v, jr.alloc)
		if v := json_obj_str(obj, "prompt", ""); len(v) > 0 do t.x_prompt = strings.clone(v, jr.alloc)
		if v := json_obj_str(obj, "m", ""); len(v) > 0 && len(t.model) == 0 do t.model = strings.clone(v, jr.alloc)
		if v := json_obj_str(obj, "g", ""); len(v) > 0 && len(t.group_path) == 0 do t.group_path = strings.clone(v, jr.alloc)
		if v := json_obj_str(obj, "cwd", ""); len(v) > 0 && len(t.cwd) == 0 do t.cwd = strings.clone(v, jr.alloc)
		keys := [4]string{"cs", "xs", "gs", "ks"}
		for k, i in keys do if v := json_obj_str(obj, k, ""); len(v) > 0 do t.sids[i] = strings.clone(v, jr.alloc)
	case "o":
		if t, ok := jr.by_id[tid]; ok {
			t.closed = false
			t.working = false
		}
	case "f":
		if t, ok := jr.by_id[tid]; ok do t.dropped = true
	case "w":
		if av, aok := obj["j"].(json.Array); aok {
			for a in av do if m, ok := jr.by_jid[json_val_str(a)]; ok do m.cut = true
		}
		if t, ok := jr.by_id[tid]; ok && json_obj_bool(obj, "new", false) do t.sids = {}
	}
}

@(private = "file")
strings_append :: proc(buf: ^[dynamic]u8, s: string) {
	append(buf, ..transmute([]u8)s)
}

// Reads threads.jsonl (and stream.jsonl unless `threads_only`). Lines that do not parse (a
// torn last record) are skipped; everything else is applied in order.
// `saved_at`: how long the files were when the snapshot to replay into was saved.
journal_load :: proc(jr: ^Journal_Replay, dir: string, threads_only: bool, saved_at: Journal_At = {}) {
	_ = virtual.arena_init_growing(&jr.arena)
	jr.alloc = virtual.arena_allocator(&jr.arena)
	jr.threads = make([dynamic]^Jr_Thread, jr.alloc)
	jr.by_id = make(map[string]^Jr_Thread, 64, jr.alloc)
	jr.by_jid = make(map[string]^Jr_Msg, 256, jr.alloc)
	jr.owner = make(map[string]^Jr_Thread, 256, jr.alloc)
	jr.unqueued = make(map[string]bool, 16, jr.alloc)
	if len(dir) == 0 do return
	line_arena: virtual.Arena
	_ = virtual.arena_init_growing(&line_arena)
	defer virtual.arena_destroy(&line_arena)
	la := virtual.arena_allocator(&line_arena)
	names := threads_only ? []string{JOURNAL_THREADS_FILE} : []string{JOURNAL_THREADS_FILE, JOURNAL_STREAM_FILE}
	for name, ni in names {
		data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s", dir, name), context.allocator)
		if err != nil do continue
		defer delete(data)
		jr.bytes += len(data)
		rest := string(data)
		// Shorter than it was: another journal than the snapshot's.
		from := ni == 0 ? int(saved_at.threads) : int(saved_at.stream)
		knows := saved_at.threads > 0 && from <= len(data)
		for len(rest) > 0 {
			newer := knows && len(data) - len(rest) >= from
			nl := strings.index_byte(rest, '\n')
			line := nl < 0 ? rest : rest[:nl]
			rest = nl < 0 ? "" : rest[nl + 1:]
			if len(line) < 2 do continue
			jr.lines += 1
			val, perr := json.parse(transmute([]u8)line, allocator = la)
			obj, is_obj := val.(json.Object)
			if perr != .None {
				// A record cut short by a full disk, and the next one on its line: that one is whole.
				// (Inside a string the quotes would be escaped.)
				if at := strings.last_index(line, `{"r":"`); at > 0 {
					val, perr = json.parse(transmute([]u8)line[at:], allocator = la)
					obj, is_obj = val.(json.Object)
				}
			}
			if perr != .None || !is_obj {
				jr.bad += 1
				free_all(la)
				continue
			}
			{
				context.temp_allocator = la
				jr_apply_record(jr, obj, newer)
				if newer do switch json_obj_str(obj, "r", "") {
				case "a", "e": if m, ok := jr.by_jid[json_obj_str(obj, "j", "")]; ok do m.newer = true
				}
			}
			free_all(la)
		}
	}
	// Last: stream.jsonl still has the text of replies that were cut. by_jid keeps them (they did run).
	for t in jr.threads {
		n := 0
		for m in t.msgs do if !m.cut {
			t.msgs[n] = m
			n += 1
		}
		resize(&t.msgs, n)
	}
}

Journal_Interrupted :: struct {
	tid, ajid: string,
}

Journal_Apply_Result :: struct {
	changed:       bool,
	threads_added: int,
	msgs_added:    int,
	msgs_updated:  int,
	interrupted:   [dynamic]Journal_Interrupted, // temp allocator
	taken_back:    [dynamic]Journal_Interrupted, // saved ghosts removed (jr_drop_saved_ghosts), temp allocator
}

journal_group_for :: proc(st: ^Store_State, jt: ^Jr_Thread) -> int {
	gp := strings.trim_right(jt.group_path, "/")
	if len(gp) > 0 {
		for &g, gi in st.groups do if strings.trim_right(g.path, "/") == gp do return gi
		return -1
	}
	return jt.group_idx >= 0 && jt.group_idx < len(st.groups) ? jt.group_idx : -1
}

@(private = "file")
jr_store_msg :: proc(m: ^Jr_Msg) -> Store_Message {
	sm := Store_Message{
		from_user   = m.from_user,
		model_id    = strings.clone(m.model),
		text        = strings.clone(string(m.text[:])),
		started_at  = m.from_user ? 0 : m.ts,
		worked_secs = m.worked,
		jid         = strings.clone(m.jid),
	}
	for s in m.steps do append(&sm.steps, strings.clone(s))
	for x in m.metas do append(&sm.step_meta, x)
	for a in m.atts do append(&sm.attachments, strings.clone(a))
	sm.att_refs = m.att_refs
	sm.from_note = m.from_note
	if len(m.from) > 0 {
		sm.mention = Message_Mention_Info{is_cross_agent = true, child_thread_id = strings.clone(m.from)}
	}
	return sm
}

journal_build_thread :: proc(jt: ^Jr_Thread, st: ^Store_State) -> Store_Thread {
	first := ""
	for m in jt.msgs {
		if m.from_user {
			first = string(m.text[:])
			break
		}
	}
	title := len(jt.title) > 0 ? strings.clone(jt.title) : clean_provisional_title(first, context.allocator)
	th := Store_Thread{
		id         = strings.clone(jt.id),
		parent_id  = strings.clone(jt.parent),
		group_idx  = journal_group_for(st, jt),
		title      = title,
		cwd        = strings.clone(jt.cwd),
		cwd_fixed  = jt.moved,
		worktree_repo = strings.clone(jt.worktree_repo),
		model_id   = strings.clone(jt.model),
		claude_sid = strings.clone(jt.sids[0]),
		codex_sid  = strings.clone(jt.sids[1]),
		gemini_sid = strings.clone(jt.sids[2]),
		grok_sid   = strings.clone(jt.sids[3]),
		updated_at = max(jt.updated, jt.created),
		host       = strings.clone(jt.host),
		remote_cwd = strings.clone(jt.rcwd),
		origin     = strings.clone(jt.origin),
		perm_mode  = jt.perm,
	}
	if len(jt.model) > 0 do th.last_provider = model_spec_by_id(jt.model).provider
	for m in jt.msgs do append(&th.messages, jr_store_msg(m))
	return th
}

// Taken back out of the queue before the `d` record existed. The daemon queued it (two records: the
// app's and its own), it never ran, it is not waiting, and the snapshot has a turn that started after
// it. state.json is saved with the queue at every change, so a snapshot that far along would still
// list it unless it was removed. Anything less certain stays the person's words and comes back.
// Relies on: a message taken off the queue to be sent (daemon_pop_and_launch_queued) is in
// th.messages under its jid (daemon_append_turn) or back in th.queued (daemon_enqueue_message)
// before the next daemon_save_state, even when its own journal record fails to write.
@(private = "file")
jr_taken_back :: proc(jr: ^Journal_Replay, before: []Store_Message, m: ^Jr_Msg) -> bool {
	if !m.from_user || len(m.from) > 0 || m.queued_recs < 2 do return false
	if _, ran := jr.by_jid[fmt.tprintf("%s.a", m.jid)]; ran do return false
	for &sm in before {
		if sm.from_user || !strings.has_suffix(sm.jid, ".a") do continue
		if a, ok := jr.by_jid[sm.jid]; ok && a.ts > m.queued_ts do return true
	}
	return false
}

// Taken-back follow-ups an older replay already saved at the end of a chat. Only a run of them
// with nothing else after it goes: then no other message moves, and tool details, checkpoints,
// approvals and questions are keyed by position. Ghosts with later messages after them stay.
// Leaves updated_at alone, so the chat does not turn unread.
@(private = "file")
jr_drop_saved_ghosts :: proc(jr: ^Journal_Replay, st: ^Store_State, tid: string, res: ^Journal_Apply_Result) {
	ti := store_find_thread(st, tid)
	if ti < 0 do return
	th := &st.threads[ti]
	cut := len(th.messages)
	for cut > 0 {
		sm := &th.messages[cut - 1]
		if !sm.from_user || len(sm.jid) == 0 do break
		queued := false
		for &q in th.queued do if q.jid == sm.jid do queued = true
		if queued do break
		if m, ok := jr.by_jid[sm.jid]; ok {
			if !jr_taken_back(jr, th.messages[:cut - 1], m) do break
		} else if sm.jid not_in jr.unqueued || fmt.tprintf("%s.a", sm.jid) in jr.by_jid {
			break // only a `d` record proves it without the journal's copy (an older Diri put it back)
		}
		cut -= 1
	}
	if cut == len(th.messages) do return
	if len(th.pending_ask.id) > 0 && th.pending_ask.msg_idx >= cut do return
	for &a in th.tool_approvals do if a.msg_idx >= cut do return
	for i in cut ..< len(th.messages) {
		append(&res.taken_back, Journal_Interrupted{strings.clone(th.id, context.temp_allocator), strings.clone(th.messages[i].jid, context.temp_allocator)})
		store_message_destroy(&th.messages[i])
	}
	resize(&th.messages, cut)
	for &c in st.threads do if c.parent_id == th.id do c.parent_synced_msg_count = min(c.parent_synced_msg_count, cut)
}

// The saved reply is older than its last records: it becomes what they say, also when that is shorter
// (text that turned out to belong to a step). False when it already was.
@(private = "file")
jr_finish_msg :: proc(sm: ^Store_Message, m: ^Jr_Msg) -> (changed: bool) {
	if sm.text != string(m.text[:]) {
		delete(sm.text)
		sm.text = strings.clone(string(m.text[:]))
		changed = true
	}
	same := len(sm.steps) == len(m.steps) && len(sm.step_meta) == len(m.metas)
	if same do for s, i in m.steps do if sm.steps[i] != s do same = false
	if same do for x, i in m.metas do if sm.step_meta[i] != x do same = false
	if !same {
		for s in sm.steps do delete(s)
		clear(&sm.steps)
		for s in m.steps do append(&sm.steps, strings.clone(s))
		clear(&sm.step_meta)
		for x in m.metas do append(&sm.step_meta, x)
		changed = true
	}
	if m.ended && m.worked > 0 && sm.worked_secs != m.worked {
		sm.worked_secs = m.worked
		changed = true
	}
	return
}

// Merges the journal into a loaded snapshot. Idempotent: messages already present (by jid) are
// only extended when the journal holds more of them. `running` = threads with a live agent.
journal_apply :: proc(jr: ^Journal_Replay, st: ^Store_State, running: map[string]bool) -> (res: Journal_Apply_Result) {
	res.interrupted = make([dynamic]Journal_Interrupted, context.temp_allocator)
	res.taken_back = make([dynamic]Journal_Interrupted, context.temp_allocator)
	added := make([dynamic]Store_Thread, 0, 4, context.temp_allocator)
	// Before the merge: only what state.json itself holds proves a removal, not turns replayed below.
	for jt in jr.threads do if !running[jt.id] do jr_drop_saved_ghosts(jr, st, jt.id, &res)
	for jt in jr.threads {
		if jt.dropped || len(jt.msgs) == 0 do continue
		ti := store_find_thread(st, jt.id)
		if ti < 0 {
			if jt.closed do continue // closed on purpose: history keeps it, the sidebar does not
			append(&added, journal_build_thread(jt, st))
			res.threads_added += 1
			res.msgs_added += len(jt.msgs)
			res.changed = true
		} else {
			th := &st.threads[ti]
			if jt.move_newer && !running[th.id] {
				chat_project_set_folder(th, journal_group_for(st, jt), jt.cwd, jt.worktree_repo)
				res.changed = true
			}
			saved := len(th.messages)
			for m in jt.msgs {
				mi := journal_find_msg(th, m.jid)
				if mi >= 0 {
					sm := &th.messages[mi]
					if !m.from_user && running[th.id] do continue
					if m.newer && !m.from_user && jr_finish_msg(sm, m) {
						th.updated_at = max(th.updated_at, jt.updated)
						res.msgs_updated += 1
						res.changed = true
					}
					if len(m.text) > len(sm.text) {
						delete(sm.text)
						sm.text = strings.clone(string(m.text[:]))
						res.msgs_updated += 1
						res.changed = true
					}
					if len(m.steps) > len(sm.steps) {
						for s in sm.steps do delete(s)
						clear(&sm.steps)
						for s in m.steps do append(&sm.steps, strings.clone(s))
						clear(&sm.step_meta)
						for x in m.metas do append(&sm.step_meta, x)
						res.msgs_updated += 1
						res.changed = true
					}
					continue
				}
				queued := false
				for &q in th.queued do if q.jid == m.jid do queued = true
				if queued || jr_taken_back(jr, th.messages[:saved], m) do continue
				// A user message whose reply never started is still the person's words: keep it.
				append(&th.messages, jr_store_msg(m))
				res.msgs_added += 1
				res.changed = true
				// The snapshot is older than this turn, so it is older than the permissions it ran with.
				if m.from_user && jt.perm_turn && fmt.tprintf("%s.a", m.jid) in jr.by_jid do th.perm_mode = jt.perm
			}
			sids := [4]^string{&th.claude_sid, &th.codex_sid, &th.gemini_sid, &th.grok_sid}
			for sp, i in sids {
				if len(jt.sids[i]) > 0 && (len(sp^) == 0 || jt.sids_newer[i] && sp^ != jt.sids[i]) {
					delete(sp^)
					sp^ = strings.clone(jt.sids[i])
					res.changed = true
				}
			}
			if res.changed do th.updated_at = max(th.updated_at, jt.updated)
		}
	}
	if len(res.taken_back) > 0 do res.changed = true // after the merge: it would bump updated_at
	// Oldest first, so the newest recovered session ends up on top.
	slice.sort_by(added[:], proc(a, b: Store_Thread) -> bool { return a.updated_at < b.updated_at })
	for th in added do inject_at(&st.threads, 0, th)

	// Unfinished turns with no agent behind them.
	for jt in jr.threads {
		if jt.dropped || len(jt.msgs) == 0 do continue
		ti := store_find_thread(st, jt.id)
		if ti < 0 || running[jt.id] do continue
		th := &st.threads[ti]
		// A prompt the agent never got (the app wrote it, the daemon never took it).
		if lm := jt.msgs[len(jt.msgs) - 1]; lm.from_user && len(th.messages) > 0 && th.messages[len(th.messages) - 1].jid == lm.jid {
			if len(th.last_error) == 0 {
				th.last_error = strings.clone(JOURNAL_INTERRUPTED)
				res.changed = true
			}
			th.running = false
		}
		for m in jt.msgs {
			if m.from_user || m.ended || len(m.from) > 0 do continue // replies, and what started a turn
			mi := journal_find_msg(th, m.jid)
			if mi >= 0 && th.messages[mi].worked_secs > 0 do continue // the snapshot saw it finish
			append(&res.interrupted, Journal_Interrupted{strings.clone(th.id, context.temp_allocator), strings.clone(m.jid, context.temp_allocator)})
			th.running = false
			if m == jt.msgs[len(jt.msgs) - 1] && len(th.last_error) == 0 do th.last_error = strings.clone(JOURNAL_INTERRUPTED)
			res.changed = true
		}
	}
	return res
}

// ── History rows (app, background) ───────────────────────────────────────────

// Every conversation the journal knows, as history rows (closed and lost ones included).
// Rows the live state also has are dropped by history_merge.
journal_history_rows :: proc(dir: string, out: ^[dynamic]Hist_Row, allocator: mem.Allocator) -> int {
	if len(dir) == 0 do return 0
	jr: Journal_Replay
	journal_load(&jr, dir, true)
	defer journal_replay_destroy(&jr)
	n := 0
	for jt in jr.threads {
		if jt.dropped || (len(jt.msgs) == 0 && !jt.closed) do continue
		first := ""
		for m in jt.msgs {
			if m.from_user && len(m.text) > 0 {
				first = string(m.text[:])
				break
			}
		}
		if len(first) == 0 do first = jt.x_prompt
		if len(strings.trim_space(first)) == 0 do continue
		r: Hist_Row
		r.kind = .Diri_Chat
		r.origin = .Gui
		r.journal = true
		r.closed = jt.closed
		r.working = jt.closed && jt.working
		r.agent = len(jt.model) > 0 ? history_provider_agent(model_spec_by_id(jt.model).provider) : .Shell
		r.ts = max(jt.updated, jt.created)
		r.key = strings.clone(jt.id, allocator)
		sid := jt.sids[0]
		if r.agent == .Codex do sid = jt.sids[1]
		if r.agent == .Gemini do sid = jt.sids[2]
		if r.agent == .Grok || r.agent == .Cursor do sid = jt.sids[3]
		r.sid = strings.clone(sid, allocator)
		title := len(jt.title) > 0 ? jt.title : clean_provisional_title(first, context.temp_allocator)
		r.title = strings.clone(strings.trim_space(title), allocator)
		r.prompt = strings.clone(history_one_line(first, HIST_PROMPT_CLIP), allocator)
		r.cwd = strings.clone(jt.cwd, allocator)
		r.project = strings.clone(len(jt.group_path) > 0 ? jt.group_path : jt.cwd, allocator)
		append(out, r)
		n += 1
	}
	return n
}

journal_default_dir :: proc(allocator := context.temp_allocator) -> string {
	when ODIN_TEST {
		return strings.clone(g_journal_test_gui_dir, allocator)
	} else {
		return journal_dir_for_state(diri_default_state_path(context.temp_allocator), allocator)
	}
}

// ── Closing never deletes ────────────────────────────────────────────────────
//
// ⌘W, ✕ and bulk close write the whole thread to closed.jsonl and an `x` record (title, first
// prompt, ids) to threads.jsonl before it leaves the sidebar. History and search keep it, ⌘⇧T
// reopens it after any restart (the in-memory ⌘Z stack is only the fast path).
//
// A session closed while its agent works is not stopped: it is hidden from the apps
// (`closed_bg`), keeps streaming into the journal, and moves to closed when the turn ends.
// Only Stop kills an agent.

JOURNAL_CLOSED_FILE :: "closed.jsonl"

@(private = "file")
journal_thread_state_json :: proc(th: ^Store_Thread) -> string {
	tmp: Store_State
	tmp.threads = make([dynamic]Store_Thread, 0, 1, context.temp_allocator)
	append(&tmp.threads, th^) // shallow: written, never destroyed
	tmp.threads[0].closed_bg = false
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	store_state_write_json(&sb, &tmp, false)
	return strings.to_string(sb)
}

// Snapshot + `x` record. `working` = its agent is still running.
// `imported`: it was closed in another app, at `at` (t3_import.odin). ⌘⇧T is for what was closed
// here, and hundreds of them come at once: the caller syncs (journal_daemon_sync).
journal_daemon_close_record :: proc(d: ^Daemon, th: ^Store_Thread, working: bool, at: i64 = 0, imported := false) {
	j := &d.journal
	if !j.ready do return
	mode: Journal_Sync = imported ? .None : .Fsync
	ts := at > 0 ? at : diri_now_unix()
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"r\":\"c\",\"th\":")
	json_write_str(&sb, th.id)
	fmt.sbprintf(&sb, ",\"ts\":%d,\"state\":", ts)
	strings.write_string(&sb, journal_thread_state_json(th))
	strings.write_byte(&sb, '}')
	_ = append_or_keep(&j.closed_fd, j.dir, JOURNAL_CLOSED_FILE, strings.to_string(sb), mode, &j.stats)

	first := ""
	for &m in th.messages {
		if m.from_user && len(strings.trim_space(m.text)) > 0 {
			first = m.text
			break
		}
	}
	gpath := ""
	if th.group_idx >= 0 && th.group_idx < len(d.state.groups) do gpath = d.state.groups[th.group_idx].path
	meta: strings.Builder
	strings.builder_init(&meta, context.temp_allocator)
	jw_kv(&meta, "title", th.title)
	jw_kv(&meta, "prompt", history_one_line(first, HIST_PROMPT_CLIP))
	jw_kv(&meta, "m", th.model_id)
	jw_kv(&meta, "g", gpath)
	jw_kv(&meta, "cwd", th.cwd)
	jw_kv(&meta, "cs", th.claude_sid)
	jw_kv(&meta, "xs", th.codex_sid)
	jw_kv(&meta, "gs", th.gemini_sid)
	jw_kv(&meta, "ks", th.grok_sid)
	if working do strings.write_string(&meta, ",\"bg\":true")
	if imported do strings.write_string(&meta, ",\"imp\":true")
	_ = jd_threads(&d.journal, journal_simple_line("x", th.id, strings.to_string(meta), at = ts), mode)
}

// An imported chat that was taken back: history no longer lists it.
journal_daemon_forget :: proc(d: ^Daemon, tid: string) {
	if d.journal.ready do _ = jd_threads(&d.journal, journal_simple_line("f", tid))
}

journal_daemon_sync :: proc(d: ^Daemon) {
	if !d.journal.ready do return
	journal_sync(d.journal.closed_fd, .Fsync, &d.journal.stats)
	journal_sync(d.journal.threads_fd, .Fsync, &d.journal.stats)
}

@(private = "file")
journal_push_undo :: proc(d: ^Daemon, orig_idx: int, th: Store_Thread) {
	tool_details_rest(th.id) // its tool output is on disk, and comes back with it
	if len(d.closed_undo) >= 16 { // the full thread is on disk: dropping the memory copy loses nothing
		store_thread_destroy(&d.closed_undo[0].thread)
		ordered_remove(&d.closed_undo, 0)
	}
	append(&d.closed_undo, Closed_Thread_Entry{orig_idx = orig_idx, thread = th})
}

// Closes threads[i]. Returns true when it stays in d.state.threads (agent still working).
journal_daemon_close_at :: proc(d: ^Daemon, i: int) -> (kept: bool) {
	th := &d.state.threads[i]
	if th.closed_bg do return true
	bg_compact_cancel(d, th.id) // bg_compaction.odin
	_ = auto_resume_let_go(th)
	group_waits_clear(th) // group_wait.odin: reopened later, it doesn't set to work by itself
	working := daemon_find_job(d, th.id) >= 0
	journal_daemon_close_record(d, th, working)
	if working {
		th.closed_bg = true
		th.updated_at = diri_now_unix()
		d.journal.bg_count += 1
		append(&d.journal.bg_order, strings.clone(th.id))
		return true
	}
	if th.limit.resume_at > 0 do limit_daemon_tell_parent(d, i) // it won't resume while closed
	moved := th^
	moved.running = false
	ordered_remove(&d.state.threads, i)
	journal_push_undo(d, i, moved)
	return false
}

// {"op":"delete_thread"} / redo: close one session. False when there is no such session.
journal_daemon_close_thread :: proc(d: ^Daemon, tid: string) -> bool {
	ti := store_find_thread(&d.state, tid)
	if ti < 0 do return false
	_ = journal_daemon_close_at(d, ti)
	agent_events_forget_closed(d.state.threads[:])
	return true
}

// A session closed while working whose agent is done: now it is an ordinary closed session.
journal_daemon_settle_bg :: proc(d: ^Daemon) {
	if d.journal.bg_count <= 0 do return
	n := 0
	i := 0
	changed := false
	for i < len(d.state.threads) {
		th := &d.state.threads[i]
		if !th.closed_bg {
			i += 1
			continue
		}
		if daemon_find_job(d, th.id) >= 0 {
			n += 1
			i += 1
			continue
		}
		th.closed_bg = false
		th.running = false
		journal_daemon_close_record(d, th, false) // final snapshot, with the whole reply
		moved := th^
		ordered_remove(&d.state.threads, i)
		journal_push_undo(d, i, moved)
		changed = true
	}
	d.journal.bg_count = n
	if changed do daemon_save_state(d)
}

// ⌘⇧T. A session still working in the background comes back first; then the ⌘Z stack
// (returns false so the caller pops it); with an empty stack, the newest closed session on disk.
journal_daemon_restore_closed :: proc(d: ^Daemon) -> bool {
	best := -1
	for len(d.journal.bg_order) > 0 && best < 0 {
		id := pop(&d.journal.bg_order)
		if ti := store_find_thread(&d.state, id); ti >= 0 && d.state.threads[ti].closed_bg do best = ti
		delete(id)
	}
	if best < 0 { // after a restart: newest first
		for &th, i in d.state.threads {
			if th.closed_bg && (best < 0 || th.updated_at > d.state.threads[best].updated_at) do best = i
		}
	}
	if best >= 0 {
		th := &d.state.threads[best]
		th.closed_bg = false
		d.journal.bg_count = max(0, d.journal.bg_count - 1)
		journal_daemon_closed(d, th.id, false)
		daemon_save_state(d)
		daemon_broadcast_state(d)
		return true
	}
	if len(d.closed_undo) > 0 || !d.journal.ready do return false
	jr: Journal_Replay
	journal_load(&jr, d.journal.dir, true)
	newest: ^Jr_Thread
	for jt in jr.threads {
		if !jt.closed || jt.imported || jt.dropped || store_find_thread(&d.state, jt.id) >= 0 do continue
		if newest == nil || jt.closed_at >= newest.closed_at do newest = jt
	}
	tid := newest != nil ? strings.clone(newest.id, context.temp_allocator) : ""
	journal_replay_destroy(&jr)
	if len(tid) == 0 do return false
	journal_daemon_reopen(d, tid)
	return true
}

// The newest snapshot of `tid` in closed.jsonl, parsed. ok=false when there is none.
journal_closed_snapshot :: proc(dir, tid: string) -> (th: Store_Thread, ok: bool) {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s", dir, JOURNAL_CLOSED_FILE), context.allocator)
	if err != nil do return
	defer delete(data)
	needle := fmt.tprintf("{{\"r\":\"c\",\"th\":\"%s\"", tid)
	text := string(data)
	last := ""
	for len(text) > 0 {
		nl := strings.index_byte(text, '\n')
		line := nl < 0 ? text : text[:nl]
		text = nl < 0 ? "" : text[nl + 1:]
		if strings.has_prefix(line, needle) do last = line
	}
	if len(last) == 0 do return
	val, perr := json.parse(transmute([]u8)last, allocator = context.temp_allocator)
	if perr != .None do return
	obj, is_obj := val.(json.Object)
	if !is_obj do return
	so, is_so := obj["state"].(json.Object)
	if !is_so do return
	tmp: Store_State
	store_state_init(&tmp)
	defer store_state_destroy(&tmp)
	if !store_state_parse_obj(so, &tmp) || len(tmp.threads) == 0 do return
	th = tmp.threads[0]
	ordered_remove(&tmp.threads, 0) // moved out
	return th, true
}
