package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// TRANSACTIONAL SELF-UPDATES WITH TRIAL BOOT & AUTOMATIC ROLLBACK
//
// Atomic state machine backed by `~/.diri-odin/update-tx.json` (0600):
//
//   Idle -> Staged -> Trial -> Committed
//                         \-> Restoring -> Rolled_Back
//
// 1. Before replacing the active binary/bundle, preserve the known-good copy
//    beside it via atomic rename (`<dir>/.<name>.prev`).
// 2. Refuse concurrent update starts while a transaction is in `Trial` or
//    `Restoring` (unless this process is the trial itself).
// 3. Boot the newly installed binary in trial mode (`DIRI_UPDATE_TRIAL=1` and
//    `--update-trial`) against an isolated scratch socket/state, verify within
//    a bounded deadline that it starts cleanly, binds its IPC socket, answers
//    readiness probes (`greet`, `hello`, `daemon_status`, `ping`), and settles
//    without crashing.
// 4. On success: commit and remove the backup binary.
//    On failure (non-zero exit, crash, readiness timeout, or interrupted Trial
//    found on next launch): restore the known-good binary, record
//    `failure_reason`, mark `Rolled_Back`, and surface a single quiet notice.
// ═════════════════════════════════════════════════════════════════════════════

UPDATE_TX_FILE                :: "update-tx.json"
UPDATE_TX_VERSION             :: 1
UPDATE_TX_TRIAL_ENV           :: "DIRI_UPDATE_TRIAL"
UPDATE_TX_DEFAULT_DEADLINE_MS :: 10_000
UPDATE_TX_DEFAULT_SETTLE_MS   :: 1_500

Update_Tx_Phase :: enum u8 {
	Idle,
	Staged,
	Trial,
	Committed,
	Restoring,
	Rolled_Back,
}

Update_Tx :: struct {
	phase:             Update_Tx_Phase,
	previous_path:     string,
	backup_path:       string,
	candidate_path:    string,
	previous_version:  string,
	candidate_version: string,
	trial_started_at:  i64,
	trial_pid:         i32,
	deadline_secs:     i64,
	failure_reason:    string,
	finished_at:       i64,
	notice_shown:      bool,
}

Update_Trial_Opts :: struct {
	deadline_ms:      int,
	settle_ms:        int,
	no_settle:        bool,
	expected_version: string,
	extra_args:       []string,
}

Update_Tx_Boot_Result :: enum u8 {
	None,
	Still_In_Progress,
	Rolled_Back,
	Tidied,
}

g_update_trial_mode: bool

// ── Phase & version helpers ──────────────────────────────────────────────────

update_tx_phase_wire :: proc(p: Update_Tx_Phase) -> string {
	switch p {
	case .Idle:        return "idle"
	case .Staged:      return "staged"
	case .Trial:       return "trial"
	case .Committed:   return "committed"
	case .Restoring:   return "restoring"
	case .Rolled_Back: return "rolled_back"
	}
	return "idle"
}

update_tx_phase_parse :: proc(s: string) -> (Update_Tx_Phase, bool) {
	switch s {
	case "idle":        return .Idle, true
	case "staged":      return .Staged, true
	case "trial":       return .Trial, true
	case "committed":   return .Committed, true
	case "restoring":   return .Restoring, true
	case "rolled_back": return .Rolled_Back, true
	}
	return .Idle, false
}

update_tx_phase_is_busy :: proc(p: Update_Tx_Phase) -> bool {
	return p == .Trial || p == .Restoring
}

update_tx_in_trial :: proc() -> bool {
	if g_update_trial_mode do return true
	return os.get_env(UPDATE_TX_TRIAL_ENV, context.temp_allocator) == "1"
}

update_tx_fmt_ver :: proc(ver: string, buf: []u8) -> string {
	v := strings.trim_space(ver)
	if len(v) == 0 do return ""
	if v[0] == 'v' || v[0] == 'V' {
		n := copy(buf, v)
		return string(buf[:n])
	}
	return fmt.bprintf(buf, "v%s", v)
}

update_tx_format_rollback_notice :: proc(loc: Locale, candidate_ver, previous_ver: string, allocator := context.temp_allocator) -> string {
	cbuf: [64]u8
	pbuf: [64]u8
	cv := update_tx_fmt_ver(candidate_ver, cbuf[:])
	pv := update_tx_fmt_ver(previous_ver, pbuf[:])
	if len(cv) == 0 do cv = "the new version"
	if len(pv) == 0 do pv = "the previous version"
	return fmt.aprintf(tr(loc, .Update_Rolled_Back), cv, pv, allocator = allocator)
}

// ── Ownership helpers ────────────────────────────────────────────────────────

update_tx_destroy :: proc(tx: ^Update_Tx) {
	if tx == nil do return
	delete(tx.previous_path)
	delete(tx.backup_path)
	delete(tx.candidate_path)
	delete(tx.previous_version)
	delete(tx.candidate_version)
	delete(tx.failure_reason)
	tx^ = {}
}

@(private = "file")
tx_replace_str :: proc(dst: ^string, src: string, allocator := context.allocator) {
	if len(dst^) > 0 do delete(dst^)
	dst^ = len(src) > 0 ? strings.clone(src, allocator) : ""
}

// ── Journal persistence (atomic 0600) ────────────────────────────────────────

update_tx_journal_path :: proc(data_dir: string, allocator := context.temp_allocator) -> string {
	d := strings.trim_right(data_dir, "/\\")
	return fmt.aprintf("%s/%s", d, UPDATE_TX_FILE, allocator = allocator)
}

update_tx_encode :: proc(tx: ^Update_Tx, sb: ^strings.Builder) {
	fmt.sbprintf(sb, `{{"version":%d,"phase":`, UPDATE_TX_VERSION)
	json_write_str(sb, update_tx_phase_wire(tx.phase))
	strings.write_string(sb, `,"previous_path":`)
	json_write_str(sb, tx.previous_path)
	strings.write_string(sb, `,"backup_path":`)
	json_write_str(sb, tx.backup_path)
	strings.write_string(sb, `,"candidate_path":`)
	json_write_str(sb, tx.candidate_path)
	strings.write_string(sb, `,"previous_version":`)
	json_write_str(sb, tx.previous_version)
	strings.write_string(sb, `,"candidate_version":`)
	json_write_str(sb, tx.candidate_version)
	fmt.sbprintf(sb, `,"trial_started_at":%d,"trial_pid":%d,"deadline_secs":%d,"failure_reason":`, tx.trial_started_at, tx.trial_pid, tx.deadline_secs)
	json_write_str(sb, tx.failure_reason)
	fmt.sbprintf(sb, `,"finished_at":%d,"notice_shown":%v}}`, tx.finished_at, tx.notice_shown)
}

update_tx_save :: proc(data_dir: string, tx: ^Update_Tx) -> bool {
	if len(data_dir) == 0 || tx == nil do return false
	d := strings.trim_right(data_dir, "/\\")
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(d, context.temp_allocator))
	path := update_tx_journal_path(d, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	update_tx_encode(tx, &sb)
	body := transmute([]u8)strings.to_string(sb)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	return diri_atomic_write_file(cpath, raw_data(body), i32(len(body))) == 0
}

update_tx_load :: proc(data_dir: string, allocator := context.allocator) -> (tx: Update_Tx, ok: bool) {
	if len(data_dir) == 0 do return {}, false
	path := update_tx_journal_path(data_dir, context.temp_allocator)
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil || len(data) == 0 do return {}, false

	val, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None {
		_ = os.rename(path, fmt.tprintf("%s.unreadable", path))
		return {}, false
	}
	root, is_obj := val.(json.Object)
	if !is_obj {
		_ = os.rename(path, fmt.tprintf("%s.unreadable", path))
		return {}, false
	}
	phase, pok := update_tx_phase_parse(json_obj_str(root, "phase", ""))
	if !pok {
		_ = os.rename(path, fmt.tprintf("%s.unreadable", path))
		return {}, false
	}
	tx.phase = phase
	tx.previous_path = strings.clone(json_obj_str(root, "previous_path", ""), allocator)
	tx.backup_path = strings.clone(json_obj_str(root, "backup_path", ""), allocator)
	tx.candidate_path = strings.clone(json_obj_str(root, "candidate_path", ""), allocator)
	tx.previous_version = strings.clone(json_obj_str(root, "previous_version", ""), allocator)
	tx.candidate_version = strings.clone(json_obj_str(root, "candidate_version", ""), allocator)
	tx.trial_started_at = json_obj_i64(root, "trial_started_at", 0)
	tx.trial_pid = i32(json_obj_int(root, "trial_pid", 0))
	tx.deadline_secs = json_obj_i64(root, "deadline_secs", 0)
	tx.failure_reason = strings.clone(json_obj_str(root, "failure_reason", ""), allocator)
	tx.finished_at = json_obj_i64(root, "finished_at", 0)
	tx.notice_shown = json_obj_bool(root, "notice_shown", false)
	return tx, true
}

// ── Concurrency guard ────────────────────────────────────────────────────────

// True when a transaction is in Trial or Restoring (and this process is not the trial itself).
update_tx_is_busy :: proc(data_dir: string) -> bool {
	if update_tx_in_trial() do return false
	tx, ok := update_tx_load(data_dir, context.temp_allocator)
	if !ok do return false
	return update_tx_phase_is_busy(tx.phase)
}

// Matches Zeron's `refuse_mid_update`: refuse concurrent update/handoff actions while in Trial or Restoring.
update_tx_refuse_mid_update :: proc(data_dir: string) -> (reason: string, refused: bool) {
	if !update_tx_is_busy(data_dir) do return "", false
	return "Diri is finishing an update. Try again in a moment.", true
}

// ── Staging, backup, swap, restore & commit ──────────────────────────────────

// Sibling backup path on the same filesystem so rename is atomic.
update_tx_backup_path_for :: proc(active_path: string, allocator := context.allocator) -> string {
	trimmed := strings.trim_right(active_path, "/\\")
	slash := strings.last_index_any(trimmed, "/\\")
	if slash < 0 do return fmt.aprintf(".%s.prev", trimmed, allocator = allocator)
	dir := trimmed[:slash]
	base := trimmed[slash + 1:]
	return fmt.aprintf("%s/.%s.prev", dir, base, allocator = allocator)
}

@(private = "file")
tx_remove_path :: proc(path: string) {
	if len(path) == 0 || !os.exists(path) do return
	if os.is_dir(path) {
		_ = os.remove_all(path)
	} else {
		_ = os.remove(path)
	}
}

update_tx_stage :: proc(
	data_dir: string,
	previous_path, candidate_path: string,
	previous_version, candidate_version: string,
	deadline_secs: i64 = 10,
	allocator := context.allocator,
) -> (tx: Update_Tx, err: string, ok: bool) {
	if msg, refused := update_tx_refuse_mid_update(data_dir); refused {
		return {}, msg, false
	}
	if len(previous_path) == 0 || !os.exists(previous_path) {
		return {}, "Active binary path does not exist", false
	}
	if len(candidate_path) == 0 || !os.exists(candidate_path) {
		return {}, "Candidate binary path does not exist", false
	}
	tx = Update_Tx{
		phase             = .Staged,
		previous_path     = strings.clone(previous_path, allocator),
		backup_path       = update_tx_backup_path_for(previous_path, allocator),
		candidate_path    = strings.clone(candidate_path, allocator),
		previous_version  = strings.clone(previous_version, allocator),
		candidate_version = strings.clone(candidate_version, allocator),
		deadline_secs     = max(deadline_secs, 1),
	}
	if !update_tx_save(data_dir, &tx) {
		update_tx_destroy(&tx)
		return {}, "Couldn't write update transaction journal", false
	}
	return tx, "", true
}

// Preserves the known-good binary alongside `previous_path` via atomic rename, then moves
// `candidate_path` into `previous_path`. Rolls back immediately if the second rename fails.
update_tx_swap_in :: proc(data_dir: string, tx: ^Update_Tx) -> (err: string, ok: bool) {
	if tx == nil || tx.phase != .Staged do return "Update transaction is not staged", false
	if len(tx.backup_path) == 0 {
		tx.backup_path = update_tx_backup_path_for(tx.previous_path)
	}
	// Clear any stale backup from an older finished update.
	tx_remove_path(tx.backup_path)
	if rerr := os.rename(tx.previous_path, tx.backup_path); rerr != nil {
		tx_replace_str(&tx.failure_reason, "Couldn't back up current binary")
		tx.phase = .Rolled_Back
		tx.finished_at = diri_now_unix()
		tx.notice_shown = false
		_ = update_tx_save(data_dir, tx)
		return "Couldn't back up current binary", false
	}
	if rerr := os.rename(tx.candidate_path, tx.previous_path); rerr != nil {
		// Restore immediately so the active binary is never left missing.
		_ = os.rename(tx.backup_path, tx.previous_path)
		tx_replace_str(&tx.failure_reason, "Couldn't move new binary into place")
		tx.phase = .Rolled_Back
		tx.finished_at = diri_now_unix()
		tx.notice_shown = false
		_ = update_tx_save(data_dir, tx)
		return "Couldn't move new binary into place", false
	}
	return "", true
}

// Restores the known-good binary from `backup_path` -> `previous_path`, marks Restoring -> Rolled_Back.
update_tx_restore_backup :: proc(data_dir: string, tx: ^Update_Tx, reason: string) -> bool {
	if tx == nil do return false
	tx.phase = .Restoring
	tx.trial_pid = 0
	if len(reason) > 0 do tx_replace_str(&tx.failure_reason, reason)
	_ = update_tx_save(data_dir, tx)

	restored := true
	if len(tx.backup_path) > 0 && os.exists(tx.backup_path) {
		// Remove failed candidate at previous_path before renaming backup back (needed for dirs & Windows).
		if os.exists(tx.previous_path) && tx.previous_path != tx.backup_path {
			tx_remove_path(tx.previous_path)
		}
		if os.rename(tx.backup_path, tx.previous_path) != nil {
			restored = false
		}
	}
	// Clean up any leftover un-swapped candidate binary.
	if len(tx.candidate_path) > 0 && tx.candidate_path != tx.previous_path && tx.candidate_path != tx.backup_path {
		tx_remove_path(tx.candidate_path)
	}
	tx.phase = .Rolled_Back
	tx.finished_at = diri_now_unix()
	tx.notice_shown = false
	_ = update_tx_save(data_dir, tx)
	return restored
}

// Commits a verified update transaction and removes the backup binary.
update_tx_commit :: proc(data_dir: string, tx: ^Update_Tx) -> bool {
	if tx == nil do return false
	tx.phase = .Committed
	tx.trial_pid = 0
	tx_replace_str(&tx.failure_reason, "")
	tx.finished_at = diri_now_unix()
	tx.notice_shown = true
	saved := update_tx_save(data_dir, tx)
	tx_remove_path(tx.backup_path)
	if len(tx.candidate_path) > 0 && tx.candidate_path != tx.previous_path {
		tx_remove_path(tx.candidate_path)
	}
	return saved
}

update_tx_mark_notice_shown :: proc(data_dir: string) {
	if len(data_dir) == 0 do return
	tx, ok := update_tx_load(data_dir, context.allocator)
	if !ok do return
	defer update_tx_destroy(&tx)
	if tx.notice_shown do return
	tx.notice_shown = true
	_ = update_tx_save(data_dir, &tx)
}

// ── Trial boot & IPC readiness verification ──────────────────────────────────

// Connects to the trial daemon's IPC socket and verifies `greet`, `hello`, `daemon_status`
// (including optional version match), and `ping` -> `pong` within `timeout_ms`.
update_tx_probe_ipc :: proc(sock_path: string, expected_version := "", timeout_ms := 2_000) -> (ok: bool, reason: string) {
	csock := strings.clone_to_cstring(sock_path, context.temp_allocator)
	fd := diri_uds_connect(csock)
	if fd < 0 do return false, "Trial daemon socket unavailable"
	defer diri_fd_close(fd)

	// Exercise daemon_greet, hello, daemon_status (version check), and ping readiness.
	if !daemon_send_line(fd, GREET_QUIET_LINE) do return false, "Trial daemon closed during greet"
	if !daemon_send_line(fd, `{"op":"hello","build":"update-trial-probe","exe":""}`) do return false, "Trial daemon closed during hello"
	if !daemon_send_line(fd, `{"op":"daemon_status"}`) do return false, "Trial daemon closed during status probe"
	if !daemon_send_line(fd, `{"op":"ping"}`) do return false, "Trial daemon closed during ping probe"

	buf := make([dynamic]u8, 0, 4096, context.temp_allocator)
	tmp: [4096]u8
	seen := 0
	got_status := false
	got_pong := false
	start := time.tick_now()

	for !(got_status && got_pong) {
		for {
			nl := rx_line_end(buf[:], &seen)
			if nl < 0 do break
			line := strings.clone(string(buf[:nl]), context.temp_allocator)
			remove_range(&buf, 0, nl + 1)
			v, perr := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
			if perr != .None do continue
			o, is_o := v.(json.Object)
			if !is_o do continue
			ev := json_obj_str(o, "ev", "")
			switch ev {
			case "daemon_status":
				if len(expected_version) > 0 {
					got_ver := json_obj_str(o, "version", "")
					if len(got_ver) > 0 && semver_compare(got_ver, expected_version) != 0 {
						return false, "Trial daemon reported unexpected version"
					}
				}
				got_status = true
			case "pong":
				got_pong = true
			}
		}
		if got_status && got_pong do return true, ""
		if int(time.duration_milliseconds(time.tick_since(start))) >= timeout_ms {
			return false, "Trial daemon did not answer readiness check in time"
		}
		fds := [1]i32{fd}
		ready := [1]u8{}
		_ = diri_fd_poll(raw_data(fds[:]), 1, 25, raw_data(ready[:]))
		for {
			n := diri_fd_read_nonblock(fd, raw_data(tmp[:]), i32(len(tmp)))
			if n > 0 {
				append(&buf, ..tmp[:n])
			} else {
				if n < 0 do return false, "Trial daemon disconnected before answering readiness check"
				break
			}
		}
	}
	return true, ""
}

@(private = "file")
tx_ping_once :: proc(sock_path: string, timeout_ms := 1_000) -> bool {
	fd := diri_uds_connect(strings.clone_to_cstring(sock_path, context.temp_allocator))
	if fd < 0 do return false
	defer diri_fd_close(fd)
	if !daemon_send_line(fd, GREET_QUIET_LINE) do return false
	if !daemon_send_line(fd, `{"op":"ping"}`) do return false
	buf := make([dynamic]u8, 0, 512, context.temp_allocator)
	tmp: [512]u8
	seen := 0
	start := time.tick_now()
	for {
		for {
			nl := rx_line_end(buf[:], &seen)
			if nl < 0 do break
			line := string(buf[:nl])
			if strings.contains(line, `"ev":"pong"`) do return true
			remove_range(&buf, 0, nl + 1)
		}
		if int(time.duration_milliseconds(time.tick_since(start))) >= timeout_ms do return false
		fds := [1]i32{fd}
		ready := [1]u8{}
		_ = diri_fd_poll(raw_data(fds[:]), 1, 25, raw_data(ready[:]))
		for {
			n := diri_fd_read_nonblock(fd, raw_data(tmp[:]), i32(len(tmp)))
			if n > 0 {
				append(&buf, ..tmp[:n])
			} else {
				if n < 0 do return false
				break
			}
		}
	}
}

@(private = "file")
tx_shutdown_trial :: proc(sock_path: string, pid: i32, proc_h: os.Process) {
	if fd := diri_uds_connect(strings.clone_to_cstring(sock_path, context.temp_allocator)); fd >= 0 {
		_ = daemon_send_line(fd, GREET_QUIET_LINE)
		_ = daemon_send_line(fd, `{"op":"shutdown","force":true}`)
		diri_fd_close(fd)
	}
	if pid <= 0 do return
	ec: i32 = 0
	for _ in 0 ..< 20 {
		if diri_proc_wait_nonblock(pid, &ec) != 0 do return
		diri_sleep_ms(25)
	}
	diri_proc_kill_group(pid)
	for _ in 0 ..< 16 {
		if diri_proc_wait_nonblock(pid, &ec) != 0 do return
		diri_sleep_ms(25)
	}
	diri_proc_kill_group_hard(pid)
	_ = os.process_kill(proc_h)
	for _ in 0 ..< 20 {
		if diri_proc_wait_nonblock(pid, &ec) != 0 do return
		diri_sleep_ms(25)
	}
}

@(private = "file")
tx_build_trial_env :: proc(allocator := context.temp_allocator) -> []string {
	env, _ := os.environ(allocator)
	out := make([dynamic]string, 0, len(env) + 2, allocator)
	prefix := UPDATE_TX_TRIAL_ENV + "="
	for e in env {
		if strings.has_prefix(e, prefix) do continue
		append(&out, e)
	}
	append(&out, UPDATE_TX_TRIAL_ENV + "=1")
	return out[:]
}

// Boots the swapped-in candidate binary in trial mode (`DIRI_UPDATE_TRIAL=1 --update-trial`),
// verifies IPC readiness + settle stability, and commits or automatically rolls back.
update_tx_run_trial :: proc(data_dir: string, tx: ^Update_Tx, opts: Update_Trial_Opts = {}) -> (committed: bool, reason: string) {
	if tx == nil do return false, "Missing update transaction"
	deadline_ms := opts.deadline_ms > 0 ? opts.deadline_ms : UPDATE_TX_DEFAULT_DEADLINE_MS
	settle_ms := opts.settle_ms > 0 ? opts.settle_ms : (opts.no_settle ? 0 : UPDATE_TX_DEFAULT_SETTLE_MS)

	tx.phase = .Trial
	tx.trial_started_at = diri_now_unix()
	tx.deadline_secs = max(i64((deadline_ms + 999) / 1000), 1)
	tx.trial_pid = 0
	if !update_tx_save(data_dir, tx) {
		_ = update_tx_restore_backup(data_dir, tx, "Couldn't save trial state")
		return false, "Couldn't save trial state"
	}

	// Isolated scratch dir for the trial daemon (never touches the user's real daemon/state).
	// Keep the socket path short for Unix domain socket sun_path limits (~104 bytes on macOS).
	tmp_base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/\\")
	if len(tmp_base) == 0 do tmp_base = strings.trim_right(os.get_env("TEMP", context.temp_allocator), "/\\")
	if len(tmp_base) == 0 do tmp_base = strings.trim_right(os.get_env("TMP", context.temp_allocator), "/\\")
	if len(tmp_base) == 0 do tmp_base = "/tmp"
	trial_dir := fmt.tprintf("%s/diri-utx-%d-%d", tmp_base, diri_getpid(), time.tick_now()._nsec & 0xfffff)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(trial_dir, context.temp_allocator))
	defer os.remove_all(trial_dir)

	trial_sock := fmt.tprintf("%s/t.sock", trial_dir)
	trial_state := fmt.tprintf("%s/state.json", trial_dir)

	cmd := make([dynamic]string, 0, 8 + len(opts.extra_args), context.temp_allocator)
	append(&cmd, tx.previous_path, "--daemon", "--update-trial", "--sock", trial_sock, "--state", trial_state)
	for a in opts.extra_args do append(&cmd, a)

	env := tx_build_trial_env(context.temp_allocator)
	proc_h, serr := proc_start(os.Process_Desc{command = cmd[:], env = env}, own_group = true)
	if serr != nil {
		msg := "Candidate binary failed to start"
		_ = update_tx_restore_backup(data_dir, tx, msg)
		return false, msg
	}
	pid := i32(proc_h.pid)
	tx.trial_pid = pid
	_ = update_tx_save(data_dir, tx)

	start := time.tick_now()
	exited := false
	exit_code: i32 = 0
	ready := false
	fail_msg := ""

	for {
		if diri_proc_wait_nonblock(pid, &exit_code) != 0 {
			exited = true
			if exit_code != 0 {
				fail_msg = fmt.tprintf("Candidate exited with status %d", exit_code)
			} else {
				fail_msg = "Candidate exited before becoming ready"
			}
			break
		}
		elapsed_ms := int(time.duration_milliseconds(time.tick_since(start)))
		if elapsed_ms >= deadline_ms {
			fail_msg = "Candidate did not become ready within deadline"
			break
		}
		left := max(200, deadline_ms - elapsed_ms)
		probe_ok, probe_err := update_tx_probe_ipc(trial_sock, opts.expected_version, min(left, 1_500))
		if probe_ok {
			ready = true
			break
		}
		if diri_proc_wait_nonblock(pid, &exit_code) != 0 {
			exited = true
			fail_msg = fmt.tprintf("Candidate exited during readiness check (status %d)", exit_code)
			break
		}
		if probe_err != "Trial daemon socket unavailable" {
			fail_msg = probe_err
		}
		diri_sleep_ms(25)
	}

	if ready && settle_ms > 0 {
		settle_start := time.tick_now()
		for int(time.duration_milliseconds(time.tick_since(settle_start))) < settle_ms {
			if diri_proc_wait_nonblock(pid, &exit_code) != 0 {
				exited = true
				ready = false
				fail_msg = fmt.tprintf("Candidate crashed while settling (status %d)", exit_code)
				break
			}
			diri_sleep_ms(25)
		}
		if ready && !tx_ping_once(trial_sock, 1_000) {
			ready = false
			fail_msg = "Candidate stopped responding while settling"
		}
	}

	if !exited {
		tx_shutdown_trial(trial_sock, pid, proc_h)
	}

	if ready {
		_ = update_tx_commit(data_dir, tx)
		return true, ""
	}
	if len(fail_msg) == 0 do fail_msg = "Candidate failed trial verification"
	_ = update_tx_restore_backup(data_dir, tx, fail_msg)
	return false, fail_msg
}

// End-to-end transactional update: stage -> atomic backup & swap -> trial boot -> commit or rollback.
update_tx_apply_and_verify :: proc(
	data_dir: string,
	previous_path, candidate_path: string,
	previous_version, candidate_version: string,
	opts: Update_Trial_Opts = {},
	allocator := context.allocator,
) -> (committed: bool, tx: Update_Tx, reason: string) {
	deadline_ms := opts.deadline_ms > 0 ? opts.deadline_ms : UPDATE_TX_DEFAULT_DEADLINE_MS
	deadline_secs := max(i64((deadline_ms + 999) / 1000), 1)

	staged_tx, serr, sok := update_tx_stage(data_dir, previous_path, candidate_path, previous_version, candidate_version, deadline_secs, allocator)
	if !sok do return false, {}, serr

	swap_err, swap_ok := update_tx_swap_in(data_dir, &staged_tx)
	if !swap_ok do return false, staged_tx, swap_err

	ok, fail_reason := update_tx_run_trial(data_dir, &staged_tx, opts)
	return ok, staged_tx, fail_reason
}

// ── Boot-time recovery of interrupted transactions ───────────────────────────

// Called on app & daemon launch. Recovers any interrupted Trial/Restoring (or mid-swap Staged)
// transaction automatically, tidies leftover Committed backups, and reports unseen rollbacks.
update_tx_boot_recover :: proc(data_dir: string, allocator := context.allocator) -> (res: Update_Tx_Boot_Result, tx: Update_Tx) {
	if len(data_dir) == 0 || update_tx_in_trial() do return .None, {}
	loaded, ok := update_tx_load(data_dir, allocator)
	if !ok do return .None, {}

	switch loaded.phase {
	case .Idle:
		update_tx_destroy(&loaded)
		return .None, {}
	case .Committed:
		if len(loaded.backup_path) > 0 && os.exists(loaded.backup_path) {
			tx_remove_path(loaded.backup_path)
			update_tx_destroy(&loaded)
			return .Tidied, {}
		}
		update_tx_destroy(&loaded)
		return .None, {}
	case .Staged:
		// Crash right between rename(active -> backup) and rename(candidate -> active).
		if len(loaded.previous_path) > 0 && !os.exists(loaded.previous_path) && len(loaded.backup_path) > 0 && os.exists(loaded.backup_path) {
			_ = update_tx_restore_backup(data_dir, &loaded, "Update was interrupted before finishing swap")
			return .Rolled_Back, loaded
		}
		update_tx_destroy(&loaded)
		return .None, {}
	case .Trial:
		// If the trial process is still alive and within its deadline, leave it alone.
		if loaded.trial_pid > 0 && loaded.trial_pid != diri_getpid() && diri_pid_alive(loaded.trial_pid) == 1 {
			elapsed := diri_now_unix() - loaded.trial_started_at
			limit := max(loaded.deadline_secs, 1)
			if elapsed >= 0 && elapsed < limit {
				update_tx_destroy(&loaded)
				return .Still_In_Progress, {}
			}
			// Stalled past deadline: terminate it before restoring.
			diri_proc_kill_group(loaded.trial_pid)
		}
		reason := len(loaded.failure_reason) > 0 ? loaded.failure_reason : "Update trial was interrupted before completion"
		_ = update_tx_restore_backup(data_dir, &loaded, reason)
		return .Rolled_Back, loaded
	case .Restoring:
		reason := len(loaded.failure_reason) > 0 ? loaded.failure_reason : "Update restore was interrupted"
		_ = update_tx_restore_backup(data_dir, &loaded, reason)
		return .Rolled_Back, loaded
	case .Rolled_Back:
		if !loaded.notice_shown {
			return .Rolled_Back, loaded
		}
		update_tx_destroy(&loaded)
		return .None, {}
	}
	update_tx_destroy(&loaded)
	return .None, {}
}
