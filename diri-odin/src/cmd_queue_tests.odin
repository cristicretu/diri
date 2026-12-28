package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "../sysport/posix"

@(private = "file")
cmdq_scratch_dir :: proc(tag: string) -> string {
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	dir := fmt.aprintf("%s/diri-cmdq-%s-%d", len(tmp) > 0 ? tmp : "/tmp", tag, diri_getpid())
	_ = os.remove_all(dir)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	return dir
}

@(test)
test_cmd_queue_idempotent_dedup_mark_before_execute :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := cmdq_scratch_dir("dedup")
	defer { _ = os.remove_all(dir); delete(dir) }
	path := fmt.tprintf("%s/%s", dir, CMD_QUEUE_FILE)

	// Validation checks.
	testing.expect(t, cmd_id_valid("phone-1798377999-1"))
	testing.expect(t, cmd_id_valid("dev:ios/msg_42.a"))
	testing.expect(t, !cmd_id_valid(""))
	testing.expect(t, !cmd_id_valid("bad space"))
	testing.expect(t, !cmd_id_valid("bad\nline"))

	q: Cmd_Queue
	cmd_queue_init(&q, path)
	defer cmd_queue_destroy(&q)
	testing.expect(t, cmd_queue_load(&q))

	// First claim succeeds and persists BEFORE execute.
	testing.expect(t, cmd_queue_try_claim(&q, "cmd-alpha-1", 1000))
	// Second claim in memory is deduplicated.
	testing.expect(t, !cmd_queue_try_claim(&q, "cmd-alpha-1", 1001))
	testing.expect_value(t, q.stats_deduped, 1)

	// Verify 0600 permissions on POSIX.
	when ODIN_OS != .Windows {
		st: posix.stat_t
		if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK {
			mode := posix.mode_number(st.st_mode) & 0o777
			testing.expect_value(t, mode, u32(0o600))
		} else {
			testing.fail_now(t, "cmd-queue.jsonl should exist on disk immediately after claim")
		}
	}

	// Simulate crash mid-execution and restart: reload from disk into a fresh Cmd_Queue.
	q2: Cmd_Queue
	cmd_queue_init(&q2, path)
	defer cmd_queue_destroy(&q2)
	testing.expect(t, cmd_queue_load(&q2))
	testing.expect(t, cmd_queue_is_processed(&q2, "cmd-alpha-1"), "processed mark survived restart")
	testing.expect(t, !cmd_queue_try_claim(&q2, "cmd-alpha-1", 1005), "retry after crash must not execute twice")
	testing.expect(t, cmd_queue_try_claim(&q2, "cmd-alpha-2", 1006), "new cmd_id executes once")
}

@(test)
test_cmd_queue_crash_recovery_ordered_replay_and_torn_line :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := cmdq_scratch_dir("replay")
	defer { _ = os.remove_all(dir); delete(dir) }
	state_path := fmt.tprintf("%s/state.json", dir)
	qpath := cmd_queue_path_for_state(state_path, context.temp_allocator)

	now := diri_now_unix()
	// Simulate commands persisted while the daemon was down / mid-restart.
	testing.expect(t, cmd_queue_append_offline(state_path, Cmd_Queue_Entry{
		cmd_id       = "offline-stop-1",
		op           = .Stop,
		thread_id    = "t-target-1",
		payload_json = `{"op":"stop","thread_id":"t-target-1"}`,
		enqueued_at  = now,
		expires_at   = now + 3600,
	}, now))
	testing.expect(t, cmd_queue_append_offline(state_path, Cmd_Queue_Entry{
		cmd_id       = "offline-approval-1",
		op           = .Approval_Decide,
		thread_id    = "t-target-1",
		item_id      = "appr-1",
		payload_json = `{"op":"approval_decide","thread_id":"t-target-1","id":"appr-1","decision":"allow"}`,
		enqueued_at  = now + 1,
		expires_at   = now + 3601,
	}, now + 1))

	// Append a torn final line (simulating power loss mid-write).
	if data, err := os.read_entire_file_from_path(qpath, context.temp_allocator); err == nil {
		torn := strings.concatenate({string(data), `{"v":1,"ev":"enqueue","cmd_id":"torn`}, context.temp_allocator)
		_ = os.write_entire_file(qpath, transmute([]u8)torn)
	}

	// Boot a fresh daemon whose target session is not yet loaded: commands wait in pending.
	d: Daemon
	d.state_path = state_path
	store_state_init(&d.state)
	defer {
		cmd_queue_destroy(&d.cmd_queue)
		store_state_destroy(&d.state)
	}

	cmd_queue_boot(&d)
	testing.expect_value(t, len(d.cmd_queue.pending), 2)
	testing.expect_value(t, d.cmd_queue.pending[0].cmd_id, "offline-stop-1")
	testing.expect_value(t, d.cmd_queue.pending[1].cmd_id, "offline-approval-1")

	// Replaying while session is still unreachable keeps both pending.
	testing.expect_value(t, cmd_queue_replay(&d, now + 10), 0)
	testing.expect_value(t, len(d.cmd_queue.pending), 2)

	// Session appears with a pending approval card.
	th := Store_Thread{
		id    = strings.clone("t-target-1"),
		title = strings.clone("Target"),
	}
	append(&th.tool_approvals, Tool_Approval{
		id    = strings.clone("appr-1"),
		title = strings.clone("Run test"),
	})
	append(&d.state.threads, th)

	// Replay executes both in FIFO order and marks them processed on disk.
	executed := cmd_queue_replay(&d, now + 20)
	testing.expect_value(t, executed, 2)
	testing.expect_value(t, len(d.cmd_queue.pending), 0)
	testing.expect(t, cmd_queue_is_processed(&d.cmd_queue, "offline-stop-1"))
	testing.expect(t, cmd_queue_is_processed(&d.cmd_queue, "offline-approval-1"))

	// Reload from disk again: neither command replays a second time.
	q_after: Cmd_Queue
	cmd_queue_init(&q_after, qpath)
	defer cmd_queue_destroy(&q_after)
	testing.expect(t, cmd_queue_load(&q_after))
	testing.expect_value(t, len(q_after.pending), 0)
	testing.expect(t, cmd_queue_is_processed(&q_after, "offline-stop-1"))
	testing.expect(t, cmd_queue_is_processed(&q_after, "offline-approval-1"))
}

@(test)
test_cmd_queue_interrupt_superseding_and_expiry :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := cmdq_scratch_dir("eval")
	defer { _ = os.remove_all(dir); delete(dir) }
	path := fmt.tprintf("%s/%s", dir, CMD_QUEUE_FILE)

	q: Cmd_Queue
	cmd_queue_init(&q, path)
	defer cmd_queue_destroy(&q)

	// Two stops for the same thread: older is superseded by newer.
	ok1, dup1 := cmd_queue_enqueue(&q, Cmd_Queue_Entry{
		cmd_id = "stop-old", op = .Stop, thread_id = "th-1", enqueued_at = 100, expires_at = 500,
	}, 100)
	ok2, dup2 := cmd_queue_enqueue(&q, Cmd_Queue_Entry{
		cmd_id = "stop-new", op = .Stop, thread_id = "th-1", enqueued_at = 110, expires_at = 510,
	}, 110)
	// Duplicate enqueue of pending id is deduplicated.
	ok3, dup3 := cmd_queue_enqueue(&q, Cmd_Queue_Entry{
		cmd_id = "stop-new", op = .Stop, thread_id = "th-1", enqueued_at = 111, expires_at = 511,
	}, 111)
	testing.expect(t, ok1 && !dup1 && ok2 && !dup2 && !ok3 && dup3)

	// Two sends on the same thread: neither supersedes the other.
	_, _ = cmd_queue_enqueue(&q, Cmd_Queue_Entry{
		cmd_id = "send-1", op = .Send, thread_id = "th-1", enqueued_at = 120, expires_at = 520,
	}, 120)
	_, _ = cmd_queue_enqueue(&q, Cmd_Queue_Entry{
		cmd_id = "send-2", op = .Send, thread_id = "th-1", enqueued_at = 130, expires_at = 530,
	}, 130)

	// Expired steer.
	_, _ = cmd_queue_enqueue(&q, Cmd_Queue_Entry{
		cmd_id = "steer-exp", op = .Steer, thread_id = "th-1", enqueued_at = 50, expires_at = 150,
	}, 50)

	testing.expect_value(t, cmd_queue_evaluate(&q, 0, 200, true), Cmd_Disposition.Superseded)
	testing.expect_value(t, cmd_queue_evaluate(&q, 1, 200, true), Cmd_Disposition.Execute)
	testing.expect_value(t, cmd_queue_evaluate(&q, 2, 200, true), Cmd_Disposition.Execute)
	testing.expect_value(t, cmd_queue_evaluate(&q, 3, 200, true), Cmd_Disposition.Execute)
	testing.expect_value(t, cmd_queue_evaluate(&q, 4, 200, true), Cmd_Disposition.Expired)
	testing.expect_value(t, cmd_queue_evaluate(&q, 2, 200, false), Cmd_Disposition.Wait)
}

@(test)
test_cmd_queue_bounded_compaction_zero_leaks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := cmdq_scratch_dir("compact")
	defer { _ = os.remove_all(dir); delete(dir) }
	path := fmt.tprintf("%s/%s", dir, CMD_QUEUE_FILE)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		q: Cmd_Queue
		cmd_queue_init(&q, path)
		defer cmd_queue_destroy(&q)

		// Exceed CMD_QUEUE_COMPACT_LINES and CMD_QUEUE_MAX_PROCESSED to exercise bounded eviction + atomic compaction.
		total := CMD_QUEUE_COMPACT_LINES + 40
		for i in 0 ..< total {
			cid := fmt.tprintf("compact-cmd-%04d", i)
			testing.expect(t, cmd_queue_try_claim(&q, cid, i64(1000 + i)))
		}
		testing.expect(t, q.stats_compactions >= 1, "journal compacted automatically")
		testing.expect(t, len(q.processed_order) <= CMD_QUEUE_MAX_PROCESSED, "processed history stays bounded")
		testing.expect(t, cmd_queue_is_processed(&q, fmt.tprintf("compact-cmd-%04d", total - 1)), "newest key retained")
		testing.expect(t, !cmd_queue_is_processed(&q, "compact-cmd-0000"), "oldest key evicted cleanly")

		// Reload compacted file and verify state matches.
		q2: Cmd_Queue
		cmd_queue_init(&q2, path)
		defer cmd_queue_destroy(&q2)
		testing.expect(t, cmd_queue_load(&q2))
		testing.expect_value(t, len(q2.processed_order), len(q.processed_order))
		testing.expect(t, cmd_queue_is_processed(&q2, fmt.tprintf("compact-cmd-%04d", total - 1)))
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_cmd_queue_uds_and_phone_idempotency :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := cmdq_scratch_dir("uds")
	defer { _ = os.remove_all(dir); delete(dir) }

	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	store_state_init(&d.state)
	defer {
		cmd_queue_destroy(&d.cmd_queue)
		store_state_destroy(&d.state)
	}
	cmd_queue_boot(&d)

	// UDS stop with cmd_id for a not-yet-present thread queues durably instead of dropping.
	daemon_handle_client_line(&d, -1, `{"op":"stop","thread_id":"t-later","cmd_id":"uds-stop-1"}`)
	testing.expect_value(t, len(d.cmd_queue.pending), 1)
	// Retrying the same cmd_id while pending deduplicates cleanly.
	daemon_handle_client_line(&d, -1, `{"op":"stop","thread_id":"t-later","cmd_id":"uds-stop-1"}`)
	testing.expect_value(t, len(d.cmd_queue.pending), 1)

	// Add thread and replay: command runs once.
	append(&d.state.threads, Store_Thread{id = strings.clone("t-later"), title = strings.clone("Later")})
	testing.expect_value(t, cmd_queue_replay(&d), 1)
	testing.expect_value(t, len(d.cmd_queue.pending), 0)
	testing.expect(t, cmd_queue_is_processed(&d.cmd_queue, "uds-stop-1"))

	// Phone chat op with cmd_id deduplicates duplicate retries.
	q1 := Phone_Chat_Do{tid = "t-later", op = .Stop, cmd_id = "phone-stop-99"}
	phone_chat_do(&d, &q1)
	testing.expect(t, q1.found && q1.done && !q1.duplicate)

	q2 := Phone_Chat_Do{tid = "t-later", op = .Stop, cmd_id = "phone-stop-99"}
	phone_chat_do(&d, &q2)
	testing.expect(t, q2.found && q2.done && q2.duplicate)
}
