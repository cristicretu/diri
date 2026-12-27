package diri

// Durable idempotent command queue for multi-device and remote/phone reliability.
//
// Incoming remote, phone, and CLI commands (`send`, `steer`, `stop`, `answer`, `approval_decide`)
// carrying a client-generated `cmd_id` are tracked in a bounded, owner-only (`0600`) JSONL journal
// (`<state_dir>/cmd-queue.jsonl`, `~/.diri-odin/cmd-queue.jsonl` by default).
//
// Command-plane invariants:
//   1. Mark-processed BEFORE execute: once a command is ready to run, its `processed` marker is
//      appended and fsynced to disk before invoking the daemon handler. A crash mid-execution or a
//      duplicate retry from a flaky mobile/remote network never executes the command twice.
//   2. Ordered replay across restarts and unreachable sessions: commands persisted while the daemon
//      is mid-restart or while a target session is momentarily unreachable stay in FIFO order and
//      replay once when the session becomes reachable.
//   3. Interrupt superseding: older pending `stop` commands for the same session are superseded by
//      a newer pending `stop`; `send`, `steer`, `answer`, and `approval_decide` are never superseded
//      by newer commands of the same kind.
//   4. Bounded atomic compaction: when the journal grows past its line or history cap, it is
//      compacted and replaced atomically (`0600` + fsync + rename via `diri_atomic_write_file`).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "../sysport/posix"

CMD_QUEUE_FILE             :: "cmd-queue.jsonl"
CMD_QUEUE_VERSION          :: 1
CMD_QUEUE_DEFAULT_TTL_SECS :: i64(60 * 60) // 1 hour
CMD_QUEUE_MAX_PENDING      :: 256
CMD_QUEUE_MAX_PROCESSED    :: 512
CMD_QUEUE_COMPACT_LINES    :: 1024
CMD_QUEUE_MAX_ID_LEN       :: 128
CMD_QUEUE_TICK_INTERVAL    :: time.Second

Cmd_Op :: enum u8 {
	Unknown,
	Send,
	Steer,
	Stop,
	Answer,
	Approval_Decide,
}

Cmd_Queue_Status :: enum u8 {
	Pending,
	Processed,
	Expired,
	Superseded,
	Dropped,
}

Cmd_Disposition :: enum u8 {
	Execute,
	Skip,
	Expired,
	Superseded,
	Wait,
}

Cmd_Queue_Entry :: struct {
	cmd_id:           string,
	op:               Cmd_Op,
	thread_id:        string,
	item_id:          string, // queue_id, ask id, or approval id when applicable
	payload_json:     string, // compact JSON object string representing the UDS op payload
	enqueued_at:      i64,
	expires_at:       i64,
	require_existing: bool,
}

Cmd_Queue :: struct {
	path:              string,
	fd:                i32,
	loaded:            bool,
	journal_lines:     int,
	processed:         map[string]i64, // key memory owned by processed_order
	processed_order:   [dynamic]string,
	pending:           [dynamic]Cmd_Queue_Entry,
	last_tick:         time.Tick,
	stats_replayed:    int,
	stats_deduped:     int,
	stats_compactions: int,
}

// ── Naming and validation ────────────────────────────────────────────────────

cmd_op_str :: proc(op: Cmd_Op) -> string {
	switch op {
	case .Send:            return "send"
	case .Steer:           return "steer"
	case .Stop:            return "stop"
	case .Answer:          return "answer"
	case .Approval_Decide: return "approval_decide"
	case .Unknown:         return ""
	}
	return ""
}

cmd_op_parse :: proc(s: string) -> Cmd_Op {
	switch s {
	case "send":                               return .Send
	case "steer", "steer_queued":              return .Steer
	case "stop":                               return .Stop
	case "answer", "ask_answer", "ask_dismiss": return .Answer
	case "approval_decide", "approval":        return .Approval_Decide
	}
	return .Unknown
}

cmd_status_str :: proc(st: Cmd_Queue_Status) -> string {
	switch st {
	case .Pending:    return "pending"
	case .Processed:  return "processed"
	case .Expired:    return "expired"
	case .Superseded: return "superseded"
	case .Dropped:    return "dropped"
	}
	return "pending"
}

cmd_id_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > CMD_QUEUE_MAX_ID_LEN do return false
	for i in 0 ..< len(id) {
		c := id[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
			c == '-' || c == '_' || c == '.' || c == ':' || c == '/'
		if !ok do return false
	}
	return true
}

cmd_queue_path_for_state :: proc(state_path: string, allocator := context.allocator) -> string {
	if len(state_path) > 0 {
		if slash := strings.last_index_byte(state_path, '/'); slash > 0 {
			return fmt.aprintf("%s/%s", state_path[:slash], CMD_QUEUE_FILE, allocator = allocator)
		}
	}
	return fmt.aprintf("%s/%s", diri_data_dir(context.temp_allocator), CMD_QUEUE_FILE, allocator = allocator)
}

// ── Entry lifecycle ──────────────────────────────────────────────────────────

cmd_queue_entry_clone :: proc(e: Cmd_Queue_Entry) -> Cmd_Queue_Entry {
	return Cmd_Queue_Entry{
		cmd_id           = strings.clone(e.cmd_id),
		op               = e.op,
		thread_id        = strings.clone(e.thread_id),
		item_id          = strings.clone(e.item_id),
		payload_json     = strings.clone(e.payload_json),
		enqueued_at      = e.enqueued_at,
		expires_at       = e.expires_at,
		require_existing = e.require_existing,
	}
}

cmd_queue_entry_destroy :: proc(e: ^Cmd_Queue_Entry) {
	delete(e.cmd_id)
	delete(e.thread_id)
	delete(e.item_id)
	delete(e.payload_json)
	e^ = {}
}

cmd_queue_init :: proc(q: ^Cmd_Queue, path: string) {
	q^ = {fd = -1}
	q.path = strings.clone(path)
	q.processed = make(map[string]i64)
}

cmd_queue_destroy :: proc(q: ^Cmd_Queue) {
	if q.fd >= 0 {
		_ = posix.close(posix.FD(q.fd))
		q.fd = -1
	}
	delete(q.processed)
	for k in q.processed_order do delete(k)
	delete(q.processed_order)
	for &e in q.pending do cmd_queue_entry_destroy(&e)
	delete(q.pending)
	delete(q.path)
	q^ = {fd = -1}
}

// ── Low-level journal I/O (0600 + fsync) ─────────────────────────────────────

@(private = "file")
cmd_queue_ensure_dir :: proc(path: string) {
	if slash := strings.last_index_byte(path, '/'); slash > 0 {
		_ = diri_posix_mkdir_0700(strings.clone_to_cstring(path[:slash], context.temp_allocator))
	}
}

@(private = "file")
cmd_queue_open_fd :: proc(path: string) -> i32 {
	if len(path) == 0 do return -1
	cmd_queue_ensure_dir(path)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {.WRONLY, .APPEND, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 do return -1
	// Guard against a torn final line left by a hard crash: ensure next append starts on a new line.
	rfd := posix.open(cpath, {.CLOEXEC})
	if rfd >= 0 {
		if posix.lseek(rfd, -1, .END) >= 0 {
			b: [1]u8
			if posix.read(rfd, &b[0], 1) == 1 && b[0] != '\n' {
				nl := [1]u8{'\n'}
				_ = posix.write(fd, &nl[0], 1)
			}
		}
		_ = posix.close(rfd)
	}
	return i32(fd)
}

@(private = "file")
cmd_queue_write_all_fsync :: proc(fd: i32, line: string) -> bool {
	if fd < 0 || len(line) == 0 do return false
	buf := make([]u8, len(line) + 1, context.temp_allocator)
	copy(buf, line)
	buf[len(line)] = '\n'
	written := 0
	for written < len(buf) {
		rem := len(buf) - written
		n := posix.write(posix.FD(fd), &buf[written], uint(rem))
		if n > 0 {
			written += int(n)
			continue
		}
		if n < 0 && posix.errno() == .EINTR do continue
		return false
	}
	_ = posix.fsync(posix.FD(fd))
	return true
}

@(private = "file")
cmd_queue_append_line :: proc(q: ^Cmd_Queue, line: string) -> bool {
	if len(q.path) == 0 do return false
	if q.fd < 0 do q.fd = cmd_queue_open_fd(q.path)
	if q.fd < 0 do return false
	if !cmd_queue_write_all_fsync(q.fd, line) do return false
	q.journal_lines += 1
	return true
}

@(private = "file")
cmd_queue_format_enqueue :: proc(e: Cmd_Queue_Entry, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, len(e.payload_json) + 192, allocator)
	fmt.sbprintf(&sb, `{{"v":%d,"ev":"enqueue","cmd_id":`, CMD_QUEUE_VERSION)
	json_write_str(&sb, e.cmd_id)
	strings.write_string(&sb, `,"op":`)
	json_write_str(&sb, cmd_op_str(e.op))
	if len(e.thread_id) > 0 {
		strings.write_string(&sb, `,"thread_id":`)
		json_write_str(&sb, e.thread_id)
	}
	if len(e.item_id) > 0 {
		strings.write_string(&sb, `,"item_id":`)
		json_write_str(&sb, e.item_id)
	}
	if e.require_existing do strings.write_string(&sb, `,"require_existing":true`)
	fmt.sbprintf(&sb, `,"enqueued_at":%d,"expires_at":%d,"payload":`, e.enqueued_at, e.expires_at)
	json_write_str(&sb, e.payload_json)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
cmd_queue_format_mark :: proc(cmd_id: string, st: Cmd_Queue_Status, at: i64, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 128, allocator)
	fmt.sbprintf(&sb, `{{"v":%d,"ev":"mark","cmd_id":`, CMD_QUEUE_VERSION)
	json_write_str(&sb, cmd_id)
	strings.write_string(&sb, `,"status":`)
	json_write_str(&sb, cmd_status_str(st))
	fmt.sbprintf(&sb, `,"at":%d}`, at)
	return strings.to_string(sb)
}

// ── In-memory state helpers ──────────────────────────────────────────────────

cmd_queue_is_processed :: proc(q: ^Cmd_Queue, cmd_id: string) -> bool {
	if len(cmd_id) == 0 do return false
	_, ok := q.processed[cmd_id]
	return ok
}

cmd_queue_find_pending :: proc(q: ^Cmd_Queue, cmd_id: string) -> int {
	for &e, i in q.pending do if e.cmd_id == cmd_id do return i
	return -1
}

@(private = "file")
cmd_queue_record_processed :: proc(q: ^Cmd_Queue, cmd_id: string, at: i64) {
	if len(cmd_id) == 0 do return
	if _, exists := q.processed[cmd_id]; exists do return
	k := strings.clone(cmd_id)
	append(&q.processed_order, k)
	q.processed[k] = at
	for len(q.processed_order) > CMD_QUEUE_MAX_PROCESSED {
		old := q.processed_order[0]
		ordered_remove(&q.processed_order, 0)
		delete_key(&q.processed, old)
		delete(old)
	}
}

// ── Load, compact, and offline append ────────────────────────────────────────

cmd_queue_load :: proc(q: ^Cmd_Queue) -> bool {
	q.loaded = true
	if len(q.path) == 0 do return true
	data, err := os.read_entire_file_from_path(q.path, context.allocator)
	if err != nil do return true // no journal yet
	defer delete(data)

	rest := string(data)
	lines := 0
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if len(line) == 0 do continue
		lines += 1
		v, perr := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if perr != .None do continue // skip torn or corrupt line safely
		obj, is_obj := v.(json.Object)
		if !is_obj do continue
		ev := json_obj_str(obj, "ev", "")
		cid := json_obj_str(obj, "cmd_id", "")
		if !cmd_id_valid(cid) do continue

		switch ev {
		case "enqueue":
			if cmd_queue_is_processed(q, cid) || cmd_queue_find_pending(q, cid) >= 0 do continue
			op := cmd_op_parse(json_obj_str(obj, "op", ""))
			if op == .Unknown do continue
			enq := json_obj_i64(obj, "enqueued_at", 0)
			exp := json_obj_i64(obj, "expires_at", enq > 0 ? enq + CMD_QUEUE_DEFAULT_TTL_SECS : 0)
			entry := Cmd_Queue_Entry{
				cmd_id           = strings.clone(cid),
				op               = op,
				thread_id        = strings.clone(json_obj_str(obj, "thread_id", "")),
				item_id          = strings.clone(json_obj_str(obj, "item_id", "")),
				payload_json     = strings.clone(json_obj_str(obj, "payload", "")),
				enqueued_at      = enq,
				expires_at       = exp,
				require_existing = json_obj_bool(obj, "require_existing", false),
			}
			append(&q.pending, entry)
			for len(q.pending) > CMD_QUEUE_MAX_PENDING {
				cmd_queue_entry_destroy(&q.pending[0])
				ordered_remove(&q.pending, 0)
			}
		case "mark":
			at := json_obj_i64(obj, "at", 0)
			cmd_queue_record_processed(q, cid, at)
			if idx := cmd_queue_find_pending(q, cid); idx >= 0 {
				cmd_queue_entry_destroy(&q.pending[idx])
				ordered_remove(&q.pending, idx)
			}
		}
	}
	q.journal_lines = lines
	if q.journal_lines >= CMD_QUEUE_COMPACT_LINES {
		_ = cmd_queue_compact(q)
	}
	return true
}

// Rewrites the journal atomically (0600 + fsync + rename) with only the bounded live state.
cmd_queue_compact :: proc(q: ^Cmd_Queue) -> bool {
	if len(q.path) == 0 do return false
	cmd_queue_ensure_dir(q.path)
	if q.fd >= 0 {
		_ = posix.close(posix.FD(q.fd))
		q.fd = -1
	}

	sb := strings.builder_make(0, 4096, context.temp_allocator)
	n := 0
	for k in q.processed_order {
		at := q.processed[k]
		strings.write_string(&sb, cmd_queue_format_mark(k, .Processed, at, context.temp_allocator))
		strings.write_byte(&sb, '\n')
		n += 1
	}
	for &e in q.pending {
		strings.write_string(&sb, cmd_queue_format_enqueue(e, context.temp_allocator))
		strings.write_byte(&sb, '\n')
		n += 1
	}
	body := strings.to_string(sb)
	cpath := strings.clone_to_cstring(q.path, context.temp_allocator)
	rc: i32
	if len(body) == 0 {
		empty: [1]u8
		rc = diri_atomic_write_file(cpath, &empty[0], 0)
	} else {
		rc = diri_atomic_write_file(cpath, raw_data(body), i32(len(body)))
	}
	if rc != 0 do return false
	q.journal_lines = n
	q.stats_compactions += 1
	return true
}

@(private = "file")
cmd_queue_maybe_compact :: proc(q: ^Cmd_Queue) {
	if q.journal_lines >= CMD_QUEUE_COMPACT_LINES {
		_ = cmd_queue_compact(q)
	}
}

// Appends a pending command directly to `<state_dir>/cmd-queue.jsonl` (0600 + fsync) when the
// daemon is down or mid-restart, so it replays once in order as soon as the daemon comes up.
cmd_queue_append_offline :: proc(state_path: string, entry_in: Cmd_Queue_Entry, now: i64 = 0) -> bool {
	if !cmd_id_valid(entry_in.cmd_id) || entry_in.op == .Unknown do return false
	path := cmd_queue_path_for_state(state_path, context.temp_allocator)
	fd := cmd_queue_open_fd(path)
	if fd < 0 do return false
	defer _ = posix.close(posix.FD(fd))

	ts := now > 0 ? now : diri_now_unix()
	e := entry_in
	if e.enqueued_at <= 0 do e.enqueued_at = ts
	if e.expires_at <= 0 do e.expires_at = e.enqueued_at + CMD_QUEUE_DEFAULT_TTL_SECS
	line := cmd_queue_format_enqueue(e, context.temp_allocator)
	return cmd_queue_write_all_fsync(fd, line)
}

// ── Core operations: claim (mark-before-execute), enqueue, evaluate ──────────

// Marks `cmd_id` as processed on disk BEFORE execution.
// Returns `false` if `cmd_id` was already processed (duplicate retry).
// Returns `true` if fresh (or if `cmd_id` is empty, i.e., legacy caller without idempotency).
cmd_queue_try_claim :: proc(q: ^Cmd_Queue, cmd_id: string, now: i64 = 0) -> (claimed: bool) {
	if len(cmd_id) == 0 do return true
	if !cmd_id_valid(cmd_id) do return true
	if cmd_queue_is_processed(q, cmd_id) {
		q.stats_deduped += 1
		return false
	}
	ts := now > 0 ? now : diri_now_unix()
	// Persist mark-processed BEFORE caller executes the command!
	_ = cmd_queue_append_line(q, cmd_queue_format_mark(cmd_id, .Processed, ts, context.temp_allocator))
	cmd_queue_record_processed(q, cmd_id, ts)
	if idx := cmd_queue_find_pending(q, cmd_id); idx >= 0 {
		cmd_queue_entry_destroy(&q.pending[idx])
		ordered_remove(&q.pending, idx)
	}
	cmd_queue_maybe_compact(q)
	return true
}

// Durably queues a command that cannot run right now (e.g., session momentarily unreachable).
// Returns `(queued, duplicate)`: if the same `cmd_id` is already processed or pending, returns `(false, true)`.
cmd_queue_enqueue :: proc(q: ^Cmd_Queue, entry_in: Cmd_Queue_Entry, now: i64 = 0) -> (queued: bool, duplicate: bool) {
	if !cmd_id_valid(entry_in.cmd_id) || entry_in.op == .Unknown do return false, false
	if cmd_queue_is_processed(q, entry_in.cmd_id) || cmd_queue_find_pending(q, entry_in.cmd_id) >= 0 {
		q.stats_deduped += 1
		return false, true
	}
	ts := now > 0 ? now : diri_now_unix()
	e := cmd_queue_entry_clone(entry_in)
	if e.enqueued_at <= 0 do e.enqueued_at = ts
	if e.expires_at <= 0 do e.expires_at = e.enqueued_at + CMD_QUEUE_DEFAULT_TTL_SECS
	_ = cmd_queue_append_line(q, cmd_queue_format_enqueue(e, context.temp_allocator))
	append(&q.pending, e)

	evicted := false
	for len(q.pending) > CMD_QUEUE_MAX_PENDING {
		old_id := strings.clone(q.pending[0].cmd_id, context.temp_allocator)
		cmd_queue_entry_destroy(&q.pending[0])
		ordered_remove(&q.pending, 0)
		cmd_queue_record_processed(q, old_id, ts)
		evicted = true
	}
	if evicted {
		_ = cmd_queue_compact(q)
	} else {
		cmd_queue_maybe_compact(q)
	}
	return true, false
}

// Evaluates a pending entry at `idx` using Zeron's command-plane disposition rules.
cmd_queue_evaluate :: proc(q: ^Cmd_Queue, idx: int, now: i64, session_ready: bool) -> Cmd_Disposition {
	if idx < 0 || idx >= len(q.pending) do return .Skip
	e := &q.pending[idx]
	if cmd_queue_is_processed(q, e.cmd_id) do return .Skip
	if e.expires_at > 0 && now >= e.expires_at do return .Expired
	// Only `stop` (interrupt) can be superseded by a newer pending `stop` for the same thread.
	// `send`, `steer`, `answer`, and `approval_decide` always execute once in FIFO order.
	if e.op == .Stop {
		for &other, j in q.pending {
			if j == idx || other.op != .Stop || other.thread_id != e.thread_id do continue
			if cmd_queue_is_processed(q, other.cmd_id) do continue
			if other.expires_at > 0 && now >= other.expires_at do continue
			if other.enqueued_at > e.enqueued_at || (other.enqueued_at == e.enqueued_at && j > idx) {
				return .Superseded
			}
		}
	}
	if !session_ready do return .Wait
	return .Execute
}

// ── Daemon integration ───────────────────────────────────────────────────────

cmd_queue_boot :: proc(d: ^Daemon) {
	path := cmd_queue_path_for_state(d.state_path, context.temp_allocator)
	cmd_queue_init(&d.cmd_queue, path)
	_ = cmd_queue_load(&d.cmd_queue)
	_ = cmd_queue_replay(d)
}

cmd_queue_tick :: proc(d: ^Daemon) {
	if !d.cmd_queue.loaded || len(d.cmd_queue.pending) == 0 do return
	now := time.tick_now()
	if time.tick_diff(d.cmd_queue.last_tick, now) < CMD_QUEUE_TICK_INTERVAL do return
	d.cmd_queue.last_tick = now
	_ = cmd_queue_replay(d)
}

cmd_queue_session_ready :: proc(d: ^Daemon, e: ^Cmd_Queue_Entry) -> bool {
	switch e.op {
	case .Send:
		if len(e.thread_id) == 0 do return true
		if !e.require_existing && thread_id_is_client_proposed(e.thread_id) do return true
		if !e.require_existing && len(e.thread_id) == 0 do return true
		return store_find_thread(&d.state, e.thread_id) >= 0
	case .Steer:
		ti := store_find_thread(&d.state, e.thread_id)
		if ti < 0 do return false
		if len(e.item_id) > 0 {
			for &m in d.state.threads[ti].queued {
				if m.id == e.item_id || m.jid == e.item_id do return true
			}
			return false
		}
		return true
	case .Stop:
		return store_find_thread(&d.state, e.thread_id) >= 0
	case .Answer:
		ti := store_find_thread(&d.state, e.thread_id)
		if ti < 0 do return false
		p := &d.state.threads[ti].pending_ask
		if !pending_ask_active(p) do return false
		return len(e.item_id) == 0 || p.id == e.item_id
	case .Approval_Decide:
		ti := store_find_thread(&d.state, e.thread_id)
		if ti < 0 do return false
		return len(e.item_id) > 0 && approval_find(&d.state.threads[ti], e.item_id) >= 0
	case .Unknown:
		return false
	}
	return false
}

// Replays all ready pending commands in FIFO order.
// Marks each command processed on disk BEFORE executing it.
cmd_queue_replay :: proc(d: ^Daemon, now_in: i64 = 0) -> (executed: int) {
	q := &d.cmd_queue
	if len(q.pending) == 0 do return 0
	ts := now_in > 0 ? now_in : diri_now_unix()
	i := 0
	for i < len(q.pending) {
		ready := cmd_queue_session_ready(d, &q.pending[i])
		disp := cmd_queue_evaluate(q, i, ts, ready)
		switch disp {
		case .Wait:
			i += 1
		case .Skip:
			cmd_queue_entry_destroy(&q.pending[i])
			ordered_remove(&q.pending, i)
		case .Expired:
			cid := strings.clone(q.pending[i].cmd_id, context.temp_allocator)
			_ = cmd_queue_append_line(q, cmd_queue_format_mark(cid, .Expired, ts, context.temp_allocator))
			cmd_queue_record_processed(q, cid, ts)
			cmd_queue_entry_destroy(&q.pending[i])
			ordered_remove(&q.pending, i)
		case .Superseded:
			cid := strings.clone(q.pending[i].cmd_id, context.temp_allocator)
			_ = cmd_queue_append_line(q, cmd_queue_format_mark(cid, .Superseded, ts, context.temp_allocator))
			cmd_queue_record_processed(q, cid, ts)
			cmd_queue_entry_destroy(&q.pending[i])
			ordered_remove(&q.pending, i)
		case .Execute:
			// Take entry out of pending, mark processed on disk FIRST, then execute.
			entry := q.pending[i]
			ordered_remove(&q.pending, i)
			defer cmd_queue_entry_destroy(&entry)
			_ = cmd_queue_append_line(q, cmd_queue_format_mark(entry.cmd_id, .Processed, ts, context.temp_allocator))
			cmd_queue_record_processed(q, entry.cmd_id, ts)
			cmd_queue_dispatch_entry(d, &entry)
			q.stats_replayed += 1
			executed += 1
		}
	}
	cmd_queue_maybe_compact(q)
	return executed
}

@(private = "file")
cmd_queue_dispatch_entry :: proc(d: ^Daemon, e: ^Cmd_Queue_Entry) {
	if len(e.payload_json) == 0 {
		if e.op == .Stop && len(e.thread_id) > 0 {
			daemon_stop_thread(d, e.thread_id)
		}
		return
	}
	val, err := json.parse(transmute([]u8)e.payload_json)
	if err != .None do return
	defer json.destroy_value(val)
	obj, is_obj := val.(json.Object)
	if !is_obj do return

	switch e.op {
	case .Send:
		daemon_handle_send(d, obj, -1)
	case .Steer:
		daemon_handle_steer_inner(d, obj, -1)
	case .Stop:
		tid := json_obj_str(obj, "thread_id", e.thread_id)
		daemon_stop_thread(d, tid)
	case .Answer:
		op_name := json_obj_str(obj, "op", "ask_answer")
		if op_name != "ask_dismiss" do op_name = "ask_answer"
		_ = ask_daemon_handle_op(d, op_name, obj)
	case .Approval_Decide:
		_ = approvals_daemon_handle_op(d, "approval_decide", obj)
	case .Unknown:
	}
}

// Helper for UDS ops: emits an additive `cmd_ack` when a client supplied `cmd_id`.
cmd_queue_send_ack :: proc(client_fd: i32, cmd_id, op, status: string) {
	if client_fd < 0 || len(cmd_id) == 0 do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"cmd_ack","cmd_id":`)
	json_write_str(&sb, cmd_id)
	strings.write_string(&sb, `,"op":`)
	json_write_str(&sb, op)
	strings.write_string(&sb, `,"status":`)
	json_write_str(&sb, status)
	strings.write_byte(&sb, '}')
	daemon_send_line(client_fd, strings.to_string(sb))
}

// Shared UDS steer implementation (supports both queue_id steer and prompt steer).
daemon_handle_steer_inner :: proc(d: ^Daemon, obj: json.Object, client_fd: i32) {
	tid := json_obj_str(obj, "thread_id", "")
	qid := strings.trim_space(json_obj_str(obj, "queue_id", ""))
	if len(qid) > 0 {
		if tidx := store_find_thread(&d.state, tid); tidx >= 0 {
			daemon_queue_steer(d, tidx, qid)
		}
		return
	}
	prompt := strings.trim_space(json_obj_str(obj, "prompt", ""))
	if len(prompt) > 0 {
		// Forward prompt steer through daemon_handle_send with mode="steer".
		obj_copy := make(json.Object, len(obj) + 1, context.temp_allocator)
		for k, v in obj do obj_copy[k] = v
		obj_copy["mode"] = json.String("steer")
		daemon_handle_send(d, obj_copy, client_fd)
	}
}

// Strips `cmd_id` from a raw JSON payload or returns the trimmed line for durable queueing.
cmd_queue_extract_id :: proc(obj: json.Object) -> string {
	if s := strings.trim_space(json_obj_str(obj, "cmd_id", "")); len(s) > 0 do return s
	if s := strings.trim_space(json_obj_str(obj, "cmdId", "")); len(s) > 0 do return s
	return ""
}

// Handles idempotency and optional durable deferral for daemon UDS ops.
// Returns `true` if the caller should proceed to execute immediately, `false` if already
// deduplicated or durably queued for later replay.
cmd_queue_uds_gate :: proc(d: ^Daemon, client_fd: i32, op_str: string, raw_line: string, obj: json.Object) -> (proceed: bool) {
	cid := cmd_queue_extract_id(obj)
	if len(cid) == 0 do return true
	if !cmd_id_valid(cid) {
		cmd_queue_send_ack(client_fd, cid, op_str, "invalid")
		return false
	}
	if cmd_queue_is_processed(&d.cmd_queue, cid) {
		d.cmd_queue.stats_deduped += 1
		cmd_queue_send_ack(client_fd, cid, op_str, "duplicate")
		return false
	}
	if cmd_queue_find_pending(&d.cmd_queue, cid) >= 0 {
		d.cmd_queue.stats_deduped += 1
		cmd_queue_send_ack(client_fd, cid, op_str, "duplicate")
		return false
	}

	op := cmd_op_parse(op_str)
	tid := json_obj_str(obj, "thread_id", "")
	item := ""
	switch op {
	case .Steer:           item = strings.trim_space(json_obj_str(obj, "queue_id", ""))
	case .Answer:          item = strings.trim_space(json_obj_str(obj, "id", ""))
	case .Approval_Decide: item = strings.trim_space(json_obj_str(obj, "id", json_obj_str(obj, "approval_id", "")))
	case .Send, .Stop, .Unknown:
	}
	req_existing := json_obj_bool(obj, "require_session", false)
	probe := Cmd_Queue_Entry{
		cmd_id           = cid,
		op               = op,
		thread_id        = tid,
		item_id          = item,
		payload_json     = raw_line,
		require_existing = req_existing,
	}

	// If target session isn't ready yet, durably queue for ordered replay on reconnect.
	if !cmd_queue_session_ready(d, &probe) {
		queued, dup := cmd_queue_enqueue(&d.cmd_queue, probe)
		cmd_queue_send_ack(client_fd, cid, op_str, dup ? "duplicate" : (queued ? "queued" : "error"))
		return false
	}

	// Mark-processed BEFORE execute (Zeron command-plane invariant).
	if !cmd_queue_try_claim(&d.cmd_queue, cid) {
		cmd_queue_send_ack(client_fd, cid, op_str, "duplicate")
		return false
	}
	cmd_queue_send_ack(client_fd, cid, op_str, "accepted")
	return true
}
