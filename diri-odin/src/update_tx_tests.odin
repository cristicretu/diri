package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "../sysport/posix"

// ═════════════════════════════════════════════════════════════════════════════
// HERMETIC TESTS FOR TRANSACTIONAL SELF-UPDATES (update_tx.odin)
//
// All fixtures live in scratch directories under $TMPDIR and never touch
// ~/.diri-odin or any real installed binary. Verified leak-free with Odin's
// tracking allocator.
// ═════════════════════════════════════════════════════════════════════════════

@(private = "file")
g_utx_test_seq: int

@(private = "file")
utx_scratch_dir :: proc(label: string) -> string {
	g_utx_test_seq += 1
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/\\")
	if len(tmp) == 0 do tmp = "/tmp"
	dir := fmt.tprintf("%s/diri-utx-t-%d-%d-%s", tmp, diri_getpid(), g_utx_test_seq, label)
	_ = os.remove_all(dir)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	return dir
}

@(private = "file")
utx_write_exec :: proc(path, body: string) -> bool {
	if os.write_entire_file(path, transmute([]u8)body) != nil do return false
	when ODIN_OS != .Windows {
		_ = os.chmod(path, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	}
	return true
}

@(private = "file")
UTX_GOOD_CANDIDATE_PY :: `#!/usr/bin/env python3
import json, os, socket, sys

assert os.environ.get("DIRI_UPDATE_TRIAL") == "1", "missing DIRI_UPDATE_TRIAL=1"
assert "--update-trial" in sys.argv, "missing --update-trial"

sock_path = ""
for i, a in enumerate(sys.argv):
    if a == "--sock" and i + 1 < len(sys.argv):
        sock_path = sys.argv[i + 1]

if not sock_path:
    sys.exit(2)

try:
    os.unlink(sock_path)
except FileNotFoundError:
    pass

srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(8)

running = True
while running:
    conn, _ = srv.accept()
    with conn:
        buf = b""
        while True:
            chunk = conn.recv(4096)
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                if not line.strip():
                    continue
                msg = json.loads(line.decode("utf-8"))
                op = msg.get("op", "")
                if op == "daemon_status":
                    resp = {"ev": "daemon_status", "pid": os.getpid(), "handoff": 1, "version": "2.1.0", "build": "cand-210"}
                    conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
                elif op == "ping":
                    conn.sendall(b'{"ev":"pong"}\n')
                elif op == "shutdown":
                    conn.sendall(b'{"ev":"shutdown","ok":true}\n')
                    running = False
                    break
srv.close()
try:
    os.unlink(sock_path)
except FileNotFoundError:
    pass
`

@(private = "file")
UTX_SETTLE_CRASH_PY :: `#!/usr/bin/env python3
import json, os, socket, sys, time

sock_path = ""
for i, a in enumerate(sys.argv):
    if a == "--sock" and i + 1 < len(sys.argv):
        sock_path = sys.argv[i + 1]

try:
    os.unlink(sock_path)
except FileNotFoundError:
    pass

srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(8)
conn, _ = srv.accept()
with conn:
    buf = b""
    got_ping = False
    while not got_ping:
        chunk = conn.recv(4096)
        if not chunk:
            break
        buf += chunk
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            if not line.strip():
                continue
            msg = json.loads(line.decode("utf-8"))
            op = msg.get("op", "")
            if op == "daemon_status":
                conn.sendall(b'{"ev":"daemon_status","pid":1,"handoff":1,"version":"2.1.0","build":"bad"}\n')
            elif op == "ping":
                conn.sendall(b'{"ev":"pong"}\n')
                got_ping = True
    time.sleep(0.12)
sys.exit(139)
`

@(test)
test_update_tx_journal_atomic_0600_and_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := utx_scratch_dir("journal")
	defer os.remove_all(dir)

	orig := Update_Tx{
		phase             = .Trial,
		previous_path     = fmt.tprintf("%s/diri", dir),
		backup_path       = fmt.tprintf("%s/.diri.prev", dir),
		candidate_path    = fmt.tprintf("%s/diri.new", dir),
		previous_version  = "2.0.0",
		candidate_version = "2.1.0",
		trial_started_at  = 1_800_000_123,
		trial_pid         = 4242,
		deadline_secs     = 15,
		failure_reason    = "none yet",
		finished_at       = 0,
		notice_shown      = false,
	}
	testing.expect(t, update_tx_save(dir, &orig), "journal saved atomically")

	jpath := update_tx_journal_path(dir, context.temp_allocator)
	testing.expect(t, os.exists(jpath), "update-tx.json exists")

	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		st: posix.stat_t
		rc := posix.stat(strings.clone_to_cstring(jpath, context.temp_allocator), &st)
		testing.expect_value(t, rc, posix.result.OK)
		testing.expect_value(t, posix.mode_number(st.st_mode) & 0o777, u32(0o600))
	}

	loaded, ok := update_tx_load(dir)
	defer update_tx_destroy(&loaded)
	testing.expect(t, ok, "journal round-trips")
	testing.expect_value(t, loaded.phase, Update_Tx_Phase.Trial)
	testing.expect_value(t, loaded.previous_path, orig.previous_path)
	testing.expect_value(t, loaded.backup_path, orig.backup_path)
	testing.expect_value(t, loaded.candidate_path, orig.candidate_path)
	testing.expect_value(t, loaded.previous_version, "2.0.0")
	testing.expect_value(t, loaded.candidate_version, "2.1.0")
	testing.expect_value(t, loaded.trial_started_at, i64(1_800_000_123))
	testing.expect_value(t, loaded.trial_pid, i32(4242))
	testing.expect_value(t, loaded.deadline_secs, i64(15))
	testing.expect_value(t, loaded.failure_reason, "none yet")
	testing.expect_value(t, loaded.notice_shown, false)

	// Corrupt journal is quarantined as .unreadable instead of wedging boot.
	_ = os.write_entire_file(jpath, transmute([]u8)string("{not valid json"))
	bad, bok := update_tx_load(dir)
	defer update_tx_destroy(&bad)
	testing.expect(t, !bok, "corrupt journal rejected")
	testing.expect(t, os.exists(fmt.tprintf("%s.unreadable", jpath)), "corrupt journal set aside")
}

@(test)
test_update_tx_stage_commit_and_cleanup :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir := utx_scratch_dir("commit")
	defer os.remove_all(dir)

	active := fmt.tprintf("%s/diri-bin", dir)
	cand := fmt.tprintf("%s/diri-bin.staged", dir)
	testing.expect(t, utx_write_exec(active, "#!/bin/sh\necho old-v2.0.0\n"))
	testing.expect(t, utx_write_exec(cand, UTX_GOOD_CANDIDATE_PY))

	committed, tx, reason := update_tx_apply_and_verify(
		dir, active, cand, "2.0.0", "2.1.0",
		Update_Trial_Opts{deadline_ms = 5_000, settle_ms = 120, expected_version = "2.1.0"},
	)
	defer update_tx_destroy(&tx)
	testing.expectf(t, committed, "expected commit, failed with: %s", reason)
	testing.expect_value(t, tx.phase, Update_Tx_Phase.Committed)
	testing.expect_value(t, tx.failure_reason, "")
	testing.expect(t, !os.exists(tx.backup_path), "backup cleaned up after commit")
	testing.expect(t, !os.exists(cand), "staged candidate moved into place")

	installed_bytes, rerr := os.read_entire_file_from_path(active, context.temp_allocator)
	testing.expect(t, rerr == nil && strings.contains(string(installed_bytes), "cand-210"), "new binary is now active")

	persisted, pok := update_tx_load(dir)
	defer update_tx_destroy(&persisted)
	testing.expect(t, pok && persisted.phase == .Committed && persisted.finished_at > 0)
}

@(test)
test_update_tx_crashing_candidate_auto_rollback :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir := utx_scratch_dir("crash")
	defer os.remove_all(dir)

	active := fmt.tprintf("%s/diri-bin", dir)
	cand := fmt.tprintf("%s/diri-bin.staged", dir)
	good_payload := "#!/bin/sh\necho known-good-2.0.0\n"
	testing.expect(t, utx_write_exec(active, good_payload))
	testing.expect(t, utx_write_exec(cand, "#!/bin/sh\nexit 75\n"))

	committed, tx, reason := update_tx_apply_and_verify(
		dir, active, cand, "2.0.0", "2.1.0",
		Update_Trial_Opts{deadline_ms = 3_000, settle_ms = 100},
	)
	defer update_tx_destroy(&tx)
	testing.expect(t, !committed, "crashing candidate must not commit")
	testing.expect_value(t, tx.phase, Update_Tx_Phase.Rolled_Back)
	testing.expect(t, strings.contains(reason, "75"), reason)
	testing.expect(t, len(tx.failure_reason) > 0, "failure_reason recorded")
	testing.expect(t, !tx.notice_shown, "rollback notice queued to surface once")
	testing.expect(t, !os.exists(tx.backup_path), "backup moved back to active path")

	restored_bytes, rerr := os.read_entire_file_from_path(active, context.temp_allocator)
	testing.expect(t, rerr == nil && string(restored_bytes) == good_payload, "known-good binary restored byte-for-byte")
}

@(test)
test_update_tx_timeout_candidate_auto_rollback :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir := utx_scratch_dir("timeout")
	defer os.remove_all(dir)

	active := fmt.tprintf("%s/diri-bin", dir)
	cand := fmt.tprintf("%s/diri-bin.staged", dir)
	good_payload := "#!/bin/sh\necho known-good-2.0.0\n"
	testing.expect(t, utx_write_exec(active, good_payload))
	testing.expect(t, utx_write_exec(cand, "#!/bin/sh\nsleep 30\n"))

	committed, tx, reason := update_tx_apply_and_verify(
		dir, active, cand, "2.0.0", "2.1.0",
		Update_Trial_Opts{deadline_ms = 350, settle_ms = 100},
	)
	defer update_tx_destroy(&tx)
	testing.expect(t, !committed, "unresponsive candidate must time out and roll back")
	testing.expect_value(t, tx.phase, Update_Tx_Phase.Rolled_Back)
	testing.expect(t, strings.contains(reason, "deadline"), reason)
	testing.expect(t, !os.exists(tx.backup_path), "backup moved back to active path")

	restored_bytes, rerr := os.read_entire_file_from_path(active, context.temp_allocator)
	testing.expect(t, rerr == nil && string(restored_bytes) == good_payload, "known-good binary restored after timeout")
}

@(test)
test_update_tx_settle_crash_auto_rollback :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir := utx_scratch_dir("settle")
	defer os.remove_all(dir)

	active := fmt.tprintf("%s/diri-bin", dir)
	cand := fmt.tprintf("%s/diri-bin.staged", dir)
	good_payload := "#!/bin/sh\necho known-good-2.0.0\n"
	testing.expect(t, utx_write_exec(active, good_payload))
	testing.expect(t, utx_write_exec(cand, UTX_SETTLE_CRASH_PY))

	committed, tx, reason := update_tx_apply_and_verify(
		dir, active, cand, "2.0.0", "2.1.0",
		Update_Trial_Opts{deadline_ms = 4_000, settle_ms = 400},
	)
	defer update_tx_destroy(&tx)
	testing.expect(t, !committed, "candidate crashing during settle must roll back")
	testing.expect_value(t, tx.phase, Update_Tx_Phase.Rolled_Back)
	testing.expect(t, strings.contains(reason, "settling"), reason)

	restored_bytes, rerr := os.read_entire_file_from_path(active, context.temp_allocator)
	testing.expect(t, rerr == nil && string(restored_bytes) == good_payload, "known-good binary restored after settle crash")
}

@(test)
test_update_tx_interrupted_trial_boot_recovery :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := utx_scratch_dir("boot-recover")
	defer os.remove_all(dir)

	active := fmt.tprintf("%s/diri-bin", dir)
	backup := update_tx_backup_path_for(active, context.temp_allocator)
	good_payload := "known-good-2.0.0"
	broken_payload := "broken-2.1.0"
	_ = os.write_entire_file(active, transmute([]u8)broken_payload)
	_ = os.write_entire_file(backup, transmute([]u8)good_payload)

	// Simulate an interrupted mid-Trial crash (dead trial_pid = 999999).
	interrupted := Update_Tx{
		phase             = .Trial,
		previous_path     = active,
		backup_path       = backup,
		candidate_path    = fmt.tprintf("%s/staged", dir),
		previous_version  = "2.0.0",
		candidate_version = "2.1.0",
		trial_started_at  = diri_now_unix() - 60,
		trial_pid         = 999_999,
		deadline_secs     = 10,
	}
	testing.expect(t, update_tx_save(dir, &interrupted))

	res, tx := update_tx_boot_recover(dir)
	defer update_tx_destroy(&tx)
	testing.expect_value(t, res, Update_Tx_Boot_Result.Rolled_Back)
	testing.expect_value(t, tx.phase, Update_Tx_Phase.Rolled_Back)
	testing.expect(t, !tx.notice_shown)
	testing.expect(t, len(tx.failure_reason) > 0)
	testing.expect(t, !os.exists(backup), "backup moved back to active")
	restored, rerr := os.read_entire_file_from_path(active, context.temp_allocator)
	testing.expect(t, rerr == nil && string(restored) == good_payload, "previous binary restored on next boot")

	// Marking notice shown suppresses repeating it on subsequent boots.
	update_tx_mark_notice_shown(dir)
	res2, tx2 := update_tx_boot_recover(dir)
	defer update_tx_destroy(&tx2)
	testing.expect_value(t, res2, Update_Tx_Boot_Result.None)

	// Interrupted Restoring phase also finishes restoring cleanly.
	_ = os.write_entire_file(active, transmute([]u8)broken_payload)
	_ = os.write_entire_file(backup, transmute([]u8)good_payload)
	interrupted.phase = .Restoring
	interrupted.failure_reason = "Crash during previous restore"
	testing.expect(t, update_tx_save(dir, &interrupted))
	res3, tx3 := update_tx_boot_recover(dir)
	defer update_tx_destroy(&tx3)
	testing.expect_value(t, res3, Update_Tx_Boot_Result.Rolled_Back)
	restored3, _ := os.read_entire_file_from_path(active, context.temp_allocator)
	testing.expect_value(t, string(restored3), good_payload)

	// Leftover backup after Committed is tidied silently.
	_ = os.write_entire_file(backup, transmute([]u8)good_payload)
	interrupted.phase = .Committed
	testing.expect(t, update_tx_save(dir, &interrupted))
	res4, tx4 := update_tx_boot_recover(dir)
	defer update_tx_destroy(&tx4)
	testing.expect_value(t, res4, Update_Tx_Boot_Result.Tidied)
	testing.expect(t, !os.exists(backup), "leftover committed backup tidied")
}

@(test)
test_update_tx_concurrency_guard :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := utx_scratch_dir("concurrency")
	defer os.remove_all(dir)

	active := fmt.tprintf("%s/diri-bin", dir)
	cand := fmt.tprintf("%s/diri-cand", dir)
	_ = os.write_entire_file(active, transmute([]u8)string("v1"))
	_ = os.write_entire_file(cand, transmute([]u8)string("v2"))

	// No journal yet -> not busy.
	_, refused := update_tx_refuse_mid_update(dir)
	testing.expect(t, !refused)

	for p in Update_Tx_Phase {
		tx := Update_Tx{
			phase             = p,
			previous_path     = active,
			backup_path       = update_tx_backup_path_for(active, context.temp_allocator),
			candidate_path    = cand,
			previous_version  = "2.0.0",
			candidate_version = "2.1.0",
			deadline_secs     = 10,
		}
		testing.expect(t, update_tx_save(dir, &tx))
		want_busy := p == .Trial || p == .Restoring
		testing.expect_value(t, update_tx_is_busy(dir), want_busy)
		_, ref := update_tx_refuse_mid_update(dir)
		testing.expect_value(t, ref, want_busy)

		if want_busy {
			// Concurrent stage attempt must be refused.
			st, serr, sok := update_tx_stage(dir, active, cand, "2.0.0", "2.2.0")
			defer update_tx_destroy(&st)
			testing.expect(t, !sok && len(serr) > 0, "concurrent stage refused while Trial/Restoring")

			// Inside the trial process itself, the guard must not block itself.
			prev_trial := g_update_trial_mode
			g_update_trial_mode = true
			testing.expect(t, !update_tx_is_busy(dir), "trial process exempt from mid-update refusal")
			g_update_trial_mode = prev_trial
		}
	}
}

@(test)
test_update_tx_rollback_notice_ui_and_copy :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Exact plain-language copy, normalized with single 'v' prefix.
	testing.expect_value(t, update_tx_format_rollback_notice(.EN, "2.1.0", "2.0.0"), "Update to v2.1.0 didn't start cleanly — restored v2.0.0.")
	testing.expect_value(t, update_tx_format_rollback_notice(.EN, "v2.1.0", "v2.0.0"), "Update to v2.1.0 didn't start cleanly — restored v2.0.0.")

	// State machine transitions: show -> visible -> hover pauses -> click dismisses -> auto-dismisses.
	n: Update_Note
	update_note_show_rollback(&n, "2.1.0", "2.0.0")
	testing.expect(t, n.rollback_due && n.face == .Rolled_Back)

	in_ := Un_In{now = 10, key = true, clear = true, settled = true}
	wake, install := un_step(&n, in_)
	testing.expect_value(t, n.phase, Un_Phase.Rolled_Back)
	testing.expect(t, wake > 0 && !install)

	// Hovering holds the notice open.
	hov := in_
	hov.hover = true
	hov.now = 100
	_, _ = un_step(&n, hov)
	testing.expect_value(t, n.phase, Un_Phase.Rolled_Back)

	// Auto-dismisses after UN_ROLLBACK_FOR when window is key and not hovered.
	in_.now = 100 + UN_ROLLBACK_FOR + 0.2
	_, _ = un_step(&n, in_)
	testing.expect_value(t, n.phase, Un_Phase.None)

	// Click dismisses immediately.
	update_note_show_rollback(&n, "2.1.0", "2.0.0")
	_, _ = un_step(&n, Un_In{now = 1, key = true, clear = true, settled = true})
	testing.expect_value(t, n.phase, Un_Phase.Rolled_Back)
	un_act(&n, .Dismiss, 2)
	testing.expect_value(t, n.phase, Un_Phase.None)
}

@(test)
test_update_tx_real_daemon_protocol_compat :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir := utx_scratch_dir("real-daemon")
	defer os.remove_all(dir)

	Args :: struct {
		sock:  string,
		state: string,
	}
	args := Args{
		sock  = fmt.tprintf("%s/t.sock", dir),
		state = fmt.tprintf("%s/state.json", dir),
	}
	th := thread.create_and_start_with_poly_data(&args, proc(a: ^Args) {
		_ = daemon_run(a.sock, a.state)
	})
	defer {
		if fd := diri_uds_connect(strings.clone_to_cstring(args.sock, context.temp_allocator)); fd >= 0 {
			_ = daemon_send_line(fd, GREET_QUIET_LINE)
			_ = daemon_send_line(fd, `{"op":"shutdown","force":true}`)
			diri_fd_close(fd)
		}
		thread.join(th)
		thread.destroy(th)
	}

	probed := false
	last_err := ""
	for _ in 0 ..< 120 {
		ok, err := update_tx_probe_ipc(args.sock, "", 1_000)
		if ok {
			probed = true
			break
		}
		last_err = err
		diri_sleep_ms(25)
	}
	testing.expectf(t, probed, "real daemon answered trial IPC readiness probe (last_err=%s)", last_err)
}
