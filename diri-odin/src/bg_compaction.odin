package diri

// Non-blocking Claude background compaction.
//
// When a local Claude thread finishes a turn above a safe pre-compaction context threshold and is
// idle, Diri spawns a background worker on a forked copy (`claude -p --resume <sid> --fork-session`
// running `/compact` over stream-json stdin) without blocking or mutating the user's thread.
//
// Cut-point safety (inspired by T3 Code's `claudePreparedCompaction.ts`):
//   - Before spawning, Diri stream-parses and SHA-256-hashes the source Claude `.jsonl` transcript,
//     verifies active chain integrity and that no tool call is left open, and records the exact
//     cut-point (source session ID, thread message count, last message jid, cut entry UUID,
//     transcript byte size, and SHA-256 digest).
//   - If the user sends a new message while background compaction is still running, the background
//     child is cancelled immediately (non-blocking kill + async reap, zero delay) and the user's
//     turn runs normally on the original session.
//   - If the user's next turn starts after the prepared fork finished cleanly at the exact matching
//     cut-point (including re-verifying the source transcript's size + SHA-256 and validating the
//     fork transcript's `compact_boundary` + `isCompactSummary`), Diri swaps `th.claude_sid` to the
//     compacted fork seamlessly, records Diri's `"Compacted the conversation · Xk → Yk tokens"`
//     step, and drops the context meter immediately.
//   - Any format mismatch, external transcript edit, fork failure, or error silently discards the
//     prepared fork (cleaning up unused fork files) and falls back to normal blocking compaction.

import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

BG_COMPACT_THRESHOLD_PCT   :: i64(75)             // pre-compact at >= 75% of effective window
BG_COMPACT_AUTOCOMPACT_BUF :: i64(33_000)         // Claude Code auto-compacts 33k short of window
BG_COMPACT_HEADROOM        :: i64(7_000)          // start bg compact 7k before blocking auto-compact
BG_COMPACT_MIN_PCT         :: i64(55)             // floor for small windows (e.g. --autocompact 100k)
BG_COMPACT_TIMEOUT_MS      :: i64(20 * 60 * 1000) // 20 minutes; a stuck worker is discarded
BG_COMPACT_MAX_CONCURRENT  :: 2                   // bound parallel background compaction forks

Bg_Compact_Status :: enum u8 {
	Running,
	Ready,
}

Bg_Compact_Cut :: struct {
	source_sid:        string,
	msg_count:         int,
	last_msg_jid:      string,
	model_id:          string,
	transcript_path:   string,
	transcript_size:   i64,
	transcript_sha256: [32]u8,
	cut_uuid:          string,
}

Bg_Compact_Job :: struct {
	thread_id:    string,
	status:       Bg_Compact_Status,
	cut:          Bg_Compact_Cut,
	cwd:          string,
	pid:          i32,
	stdin_fd:     i32,
	stdout_fd:    i32,
	stderr_fd:    i32,
	out_buf:      [dynamic]u8,
	err_buf:      [dynamic]u8,
	exited:       bool,
	exit_code:    i32,
	started_ms:   i64,
	fork_sid:     string,
	saw_boundary: bool,
	saw_result:   bool,
	result_ok:    bool,
	notified:     bool,
	pre_tokens:   i64,
	post_tokens:  i64,
	refresh_lock: Claude_Refresh_Lock, // claude_refresh_lock.odin
}

// Remembers the last failed or rejected cut-point per thread so a failing transcript does not
// re-trigger background compaction on every tick or repeated inspection.
Bg_Compact_Attempt :: struct {
	thread_id:  string,
	source_sid: string,
	msg_count:  int,
}

@(thread_local)
g_bg_compact_test_bin: string // tests: stand-in CLI; without one ODIN_TEST never spawns real claude
@(thread_local)
g_bg_compact_claude_dir: string // tests: override ~/.claude directory

// ── Threshold ────────────────────────────────────────────────────────────────

// Effective context window Claude compacts against.
bg_compact_effective_window :: proc(th: ^Store_Thread, auto_compact: i64) -> i64 {
	if th == nil do return 0
	win := th.ctx_window_tokens
	ac := auto_compact_clean(auto_compact)
	if ac > 0 && (win <= 0 || ac < win) do win = ac
	return win
}

// Token count at which background compaction triggers for `window`.
// Stays safely ahead of Claude's own blocking auto-compact (`window - 33_000`) while triggering at
// 75% for standard 200k+ windows.
bg_compact_threshold :: proc(window: i64) -> i64 {
	if window <= 0 do return 0
	pct := (window * BG_COMPACT_THRESHOLD_PCT) / 100
	if window >= AUTO_COMPACT_MIN {
		headroom := window - BG_COMPACT_AUTOCOMPACT_BUF - BG_COMPACT_HEADROOM
		floor := (window * BG_COMPACT_MIN_PCT) / 100
		return min(pct, max(headroom, floor))
	}
	return pct
}

bg_compact_over_threshold :: proc(th: ^Store_Thread, auto_compact: i64) -> bool {
	if th == nil || th.ctx_used_tokens <= 0 do return false
	win := bg_compact_effective_window(th, auto_compact)
	thresh := bg_compact_threshold(win)
	return thresh > 0 && th.ctx_used_tokens >= thresh
}

// True when `prompt` is an explicit `/compact` command (with or without custom instructions).
bg_compact_is_compact_prompt :: proc(prompt: string) -> bool {
	tr := strings.trim_space(prompt)
	if len(tr) < len("/compact") || !strings.equal_fold(tr[:len("/compact")], "/compact") do return false
	return len(tr) == len("/compact") || tr[len("/compact")] == ' ' || tr[len("/compact")] == '\n'
}

// ── Transcript discovery & streaming validation ─────────────────────────────

@(private = "file")
bg_compact_claude_root :: proc(allocator := context.temp_allocator) -> string {
	when ODIN_TEST {
		if len(g_bg_compact_claude_dir) > 0 do return strings.clone(g_bg_compact_claude_dir, allocator)
	}
	return strings.clone(claude_config_dir(), allocator)
}

// Finds `<claude_config_dir>/projects/<proj>/<sid>.jsonl` for `sid`.
bg_compact_find_transcript :: proc(sid, cwd: string, allocator := context.temp_allocator) -> string {
	if !dup_id_ok(sid) do return ""
	root := fmt.tprintf("%s/projects", strings.trim_right(bg_compact_claude_root(), "/"))
	if len(cwd) > 0 {
		clean := strings.trim_right(cwd, "/")
		p := fmt.tprintf("%s/%s/%s.jsonl", root, dup_claude_project_dir(clean), sid)
		if os.exists(p) do return strings.clone(p, allocator)
		real := strings.trim_right(wtc_realpath(clean), "/")
		if len(real) > 0 && real != clean {
			p2 := fmt.tprintf("%s/%s/%s.jsonl", root, dup_claude_project_dir(real), sid)
			if os.exists(p2) do return strings.clone(p2, allocator)
		}
	}
	ents, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err != nil do return ""
	for e in ents {
		if e.type != .Directory do continue
		p := fmt.tprintf("%s/%s/%s.jsonl", root, e.name, sid)
		if os.exists(p) do return strings.clone(p, allocator)
	}
	return ""
}

// Respects `"precomputeCompactionEnabled": false` in Claude's user or project settings.
bg_compact_disabled_in_settings :: proc(cwd: string) -> bool {
	check_file :: proc(path: string) -> (set, enabled: bool) {
		fi, serr := os.stat(path, context.temp_allocator)
		if serr != nil || fi.type != .Regular || fi.size > 1 << 20 do return false, true
		data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
		if rerr != nil do return false, true
		val, perr := json.parse(data, allocator = context.temp_allocator)
		if perr != .None do return false, true
		obj, ok := val.(json.Object)
		if !ok do return false, true
		if b, is_b := obj["precomputeCompactionEnabled"].(json.Boolean); is_b {
			return true, bool(b)
		}
		return false, true
	}
	// Project local overrides project settings, which overrides user settings.
	if len(cwd) > 0 {
		clean := strings.trim_right(cwd, "/")
		if set, en := check_file(fmt.tprintf("%s/.claude/settings.local.json", clean)); set do return !en
		if set, en := check_file(fmt.tprintf("%s/.claude/settings.json", clean)); set do return !en
	}
	root := strings.trim_right(bg_compact_claude_root(), "/")
	if set, en := check_file(fmt.tprintf("%s/settings.json", root)); set do return !en
	return false
}

@(private = "file")
Bg_Entry_Summary :: struct {
	uuid:               string,
	parent_uuid:        string,
	has_parent:         bool,
	parent_is_null:     bool,
	is_chain:           bool,
	is_sidechain:       bool,
	is_compaction:      bool,
	is_completed:       bool,
	is_user:            bool,
	is_assistant:       bool,
	is_synthetic_stop:  bool,
	is_compact_summary: bool,
	is_compact_cmd:     bool,
	is_forked:          bool,
	forked_from_uuid:   string,
	forked_from_sid:    string,
	msg_id:             string,
	tool_uses:          [dynamic]string,
	tool_results:       [dynamic]string,
}

@(private = "file")
bg_entry_destroy :: proc(e: ^Bg_Entry_Summary) {
	delete(e.uuid)
	delete(e.parent_uuid)
	delete(e.forked_from_uuid)
	delete(e.forked_from_sid)
	delete(e.msg_id)
	for s in e.tool_uses do delete(s)
	delete(e.tool_uses)
	for s in e.tool_results do delete(s)
	delete(e.tool_results)
}

Bg_Transcript_Snap :: struct {
	valid:        bool,
	size:         i64,
	sha256:       [32]u8,
	entry_count:  int,
	cut_uuid:     string,
	has_boundary: bool,
	has_summary:  bool,
}

@(private = "file")
bg_is_chain_type :: proc(t: string) -> bool {
	return t == "user" || t == "assistant" || t == "attachment" || t == "system"
}

@(private = "file")
bg_is_compact_content :: proc(s: string) -> bool {
	return strings.has_prefix(s, "<command-name>/compact</command-name>") ||
		strings.has_prefix(s, "<local-command-caveat>") ||
		strings.has_prefix(s, "<local-command-stdout>")
}

@(private = "file")
bg_parse_transcript_line :: proc(line: string, out: ^Bg_Entry_Summary) -> bool {
	val, err := json.parse(transmute([]u8)line)
	if err != .None do return false
	defer json.destroy_value(val)
	obj, is_o := val.(json.Object)
	if !is_o do return false

	typ := json_obj_str(obj, "type", "")
	sub := json_obj_str(obj, "subtype", "")
	uuid := json_obj_str(obj, "uuid", "")
	sidechain := json_obj_bool(obj, "isSidechain", false)
	compact_summary := json_obj_bool(obj, "isCompactSummary", false)

	out.uuid = strings.clone(uuid)
	out.is_sidechain = sidechain
	out.is_chain = len(uuid) > 0 && bg_is_chain_type(typ) && !sidechain
	out.is_compaction = (typ == "system" && sub == "compact_boundary") || compact_summary
	out.is_compact_summary = compact_summary
	out.is_user = typ == "user"
	out.is_assistant = typ == "assistant"

	if pv, has_p := obj["parentUuid"]; has_p {
		out.has_parent = true
		switch v in pv {
		case json.Null:
			out.parent_is_null = true
		case json.String:
			out.parent_uuid = strings.clone(string(v))
		case json.Integer, json.Float, json.Boolean, json.Array, json.Object:
		}
	}
	if ff, has_ff := obj["forkedFrom"].(json.Object); has_ff {
		out.is_forked = true
		out.forked_from_sid = strings.clone(json_obj_str(ff, "sessionId", ""))
		out.forked_from_uuid = strings.clone(json_obj_str(ff, "messageUuid", ""))
	}

	if msg, has_m := obj["message"].(json.Object); has_m {
		if typ == "assistant" {
			mid := json_obj_str(msg, "id", "")
			if len(mid) > 0 do out.msg_id = strings.clone(mid)
			sr := json_obj_str(msg, "stop_reason", "")
			if len(sr) > 0 && sr != "tool_use" do out.is_completed = true
			if json_obj_str(msg, "model", "") == "<synthetic>" && sr == "stop_sequence" {
				if arr, is_a := msg["content"].(json.Array); is_a && len(arr) == 1 {
					if blk, is_b := arr[0].(json.Object); is_b && json_obj_str(blk, "type", "") == "text" && json_obj_str(blk, "text", "") == "No response requested." {
						out.is_synthetic_stop = true
					}
				}
			}
		}
		if cv, has_c := msg["content"]; has_c {
			if s, is_s := cv.(json.String); is_s && typ == "user" {
				if bg_is_compact_content(string(s)) do out.is_compact_cmd = true
			} else if arr, is_a := cv.(json.Array); is_a {
				has_tool_res := false
				for item in arr {
					blk := item.(json.Object) or_continue
					bt := json_obj_str(blk, "type", "")
					if bt == "tool_use" {
						if tid := json_obj_str(blk, "id", ""); len(tid) > 0 {
							append(&out.tool_uses, strings.clone(tid))
						}
					} else if bt == "tool_result" {
						has_tool_res = true
						if tid := json_obj_str(blk, "tool_use_id", ""); len(tid) > 0 {
							append(&out.tool_results, strings.clone(tid))
						}
					}
				}
				if typ == "user" && has_tool_res do out.is_completed = true
			}
		}
	}
	return true
}

// Stream-reads a Claude `.jsonl` transcript file, computing exact byte size + SHA-256 digest and
// extracting compact entry metadata without holding tool payloads in memory.
@(private = "file")
bg_read_transcript_summaries :: proc(path: string, entries: ^[dynamic]Bg_Entry_Summary) -> (size: i64, digest: [32]u8, ok: bool) {
	f, err := os.open(path)
	if err != nil do return 0, {}, false
	defer os.close(f)

	hctx: hash.Context
	hash.init(&hctx, .SHA256)

	chunk: [32 * 1024]u8
	line_buf := make([dynamic]u8, 0, 4096)
	defer delete(line_buf)

	first_line := true
	parse_one :: proc(raw: []u8, first_line: ^bool, entries: ^[dynamic]Bg_Entry_Summary) -> bool {
		s := string(raw)
		if first_line^ {
			first_line^ = false
			if len(s) >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF do s = s[3:]
		}
		tr := strings.trim_space(s)
		if len(tr) == 0 do return true
		e: Bg_Entry_Summary
		if !bg_parse_transcript_line(tr, &e) {
			bg_entry_destroy(&e)
			return false
		}
		append(entries, e)
		return true
	}

	for {
		n, rerr := os.read(f, chunk[:])
		if n > 0 {
			data := chunk[:n]
			size += i64(n)
			hash.update(&hctx, data)
			start := 0
			for i := 0; i < len(data); i += 1 {
				if data[i] != '\n' do continue
				if len(line_buf) == 0 {
					if !parse_one(data[start:i], &first_line, entries) do return size, {}, false
				} else {
					append(&line_buf, ..data[start:i])
					if !parse_one(line_buf[:], &first_line, entries) do return size, {}, false
					clear(&line_buf)
				}
				start = i + 1
			}
			if start < len(data) do append(&line_buf, ..data[start:])
		}
		if rerr != nil {
			if rerr == .EOF do break
			return size, {}, false
		}
		if n == 0 do break
	}
	if len(line_buf) > 0 {
		if !parse_one(line_buf[:], &first_line, entries) do return size, {}, false
	}
	hash.final(&hctx, digest[:])
	return size, digest, true
}

// Inspects a source Claude transcript file: validates JSONL syntax, walks the active `parentUuid`
// chain, checks that every tool call before the cut has its result, and returns the newest valid
// completed cut-point UUID plus the file's size and SHA-256 digest.
bg_compact_inspect_transcript :: proc(path: string, allocator := context.temp_allocator) -> (snap: Bg_Transcript_Snap) {
	entries := make([dynamic]Bg_Entry_Summary, 0, 64)
	defer {
		for &e in entries do bg_entry_destroy(&e)
		delete(entries)
	}
	size, digest, ok := bg_read_transcript_summaries(path, &entries)
	if !ok || len(entries) == 0 do return
	snap.size = size
	snap.sha256 = digest
	snap.entry_count = len(entries)

	// Build uuid -> entry index map and find active head (last non-sidechain chain entry).
	by_uuid := make(map[string]int, len(entries))
	defer delete(by_uuid)
	head := -1
	for &e, i in entries {
		if e.is_sidechain || len(e.uuid) == 0 do continue
		by_uuid[e.uuid] = i
		if e.is_chain do head = i
	}
	if head < 0 do return

	// Walk back along parentUuid to root (parentUuid == null), rejecting cycles or broken links.
	chain := make([dynamic]int, 0, len(entries))
	defer delete(chain)
	cur := head
	steps := 0
	for cur >= 0 {
		e := &entries[cur]
		if e.is_chain do append(&chain, cur)
		steps += 1
		if steps > len(by_uuid) do return // cycle
		if !e.has_parent || e.parent_is_null do break
		if len(e.parent_uuid) == 0 do return
		next, found := by_uuid[e.parent_uuid]
		if !found do return // broken parent chain
		cur = next
	}
	// Reverse chain to chronological order.
	for l, r := 0, len(chain) - 1; l < r; l, r = l + 1, r - 1 {
		chain[l], chain[r] = chain[r], chain[l]
	}

	// Track which assistant message IDs belong to the active chain and identify parallel calls.
	chain_msgs := make(map[string]bool)
	defer delete(chain_msgs)
	for idx in chain {
		if len(entries[idx].msg_id) > 0 do chain_msgs[entries[idx].msg_id] = true
	}
	calls_per_msg := make(map[string]int)
	defer delete(calls_per_msg)
	for &e in entries {
		if e.is_sidechain || len(e.msg_id) == 0 do continue
		calls_per_msg[e.msg_id] += len(e.tool_uses)
	}
	parallel_calls := make(map[string]bool)
	defer delete(parallel_calls)
	for &e in entries {
		if e.is_sidechain || len(e.msg_id) == 0 do continue
		if calls_per_msg[e.msg_id] > 1 {
			for id in e.tool_uses do parallel_calls[id] = true
		}
	}

	answered := make(map[string]bool)
	defer delete(answered)
	open := make(map[string]bool)
	defer delete(open)

	read_pos := 0
	cut_entry := -1
	for idx in chain {
		for read_pos <= idx {
			seen := &entries[read_pos]
			read_pos += 1
			if seen.is_sidechain do continue
			for id in seen.tool_results do answered[id] = true
			if len(seen.msg_id) > 0 && chain_msgs[seen.msg_id] {
				for id in seen.tool_uses do open[id] = true
			}
		}
		e := &entries[idx]
		for id in e.tool_uses do open[id] = true
		for id in answered do delete_key(&open, id)
		is_parallel_res := false
		for id in e.tool_results {
			if parallel_calls[id] {
				is_parallel_res = true
				break
			}
		}
		if len(open) == 0 && e.is_completed && !is_parallel_res {
			cut_entry = idx
		}
	}
	if cut_entry < 0 || len(open) > 0 do return
	// Reject if a compaction entry already exists after the cut.
	for i := cut_entry + 1; i < len(entries); i += 1 {
		if entries[i].is_compaction do return
	}
	snap.cut_uuid = strings.clone(entries[cut_entry].uuid, allocator)
	snap.valid = true
	return
}

// Fast O(1)-size + streaming SHA-256 check verifying the source transcript has not changed since
// background compaction started.
bg_compact_digest_matches :: proc(path: string, want_size: i64, want_sha256: [32]u8) -> bool {
	fi, serr := os.stat(path, context.temp_allocator)
	if serr != nil || fi.type != .Regular || fi.size != want_size do return false
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	hctx: hash.Context
	hash.init(&hctx, .SHA256)
	chunk: [32 * 1024]u8
	got_size: i64 = 0
	for {
		n, rerr := os.read(f, chunk[:])
		if n > 0 {
			got_size += i64(n)
			hash.update(&hctx, chunk[:n])
		}
		if rerr != nil {
			if rerr == .EOF do break
			return false
		}
		if n == 0 do break
	}
	if got_size != want_size do return false
	got: [32]u8
	hash.final(&hctx, got[:])
	return got == want_sha256
}

// Validates a compacted fork transcript before swapping `th.claude_sid` to it:
//   - every line is valid JSON
//   - contains a `compact_boundary` followed by an `isCompactSummary: true` chain entry
//   - contains no non-synthetic assistant work after the boundary (unused compaction only)
//   - if `forkedFrom` metadata is present and `cut_uuid` is known, the cut entry precedes the boundary
bg_compact_validate_fork_transcript :: proc(path, source_sid, cut_uuid: string) -> bool {
	entries := make([dynamic]Bg_Entry_Summary, 0, 64)
	defer {
		for &e in entries do bg_entry_destroy(&e)
		delete(entries)
	}
	_, _, ok := bg_read_transcript_summaries(path, &entries)
	if !ok || len(entries) == 0 do return false

	boundary_idx := -1
	has_any_forked := false
	copied_cut_idx := -1
	for &e, i in entries {
		if e.is_forked {
			has_any_forked = true
			if len(cut_uuid) > 0 && e.forked_from_uuid == cut_uuid && (len(e.forked_from_sid) == 0 || e.forked_from_sid == source_sid) {
				copied_cut_idx = i
			}
		}
		if e.is_compaction && !e.is_compact_summary {
			boundary_idx = i
		}
	}
	if boundary_idx < 0 do return false
	if has_any_forked && len(cut_uuid) > 0 && (copied_cut_idx < 0 || boundary_idx <= copied_cut_idx) do return false

	has_summary := false
	for i := boundary_idx + 1; i < len(entries); i += 1 {
		e := &entries[i]
		if e.is_sidechain do continue
		if e.is_chain && e.is_compact_summary do has_summary = true
		// Never adopt a fork that has real assistant or non-compact user turns after compaction.
		if e.is_assistant && !e.is_synthetic_stop do return false
		if e.is_user && !e.is_compact_summary && !e.is_compact_cmd do return false
	}
	return has_summary
}

// True when a discarded fork transcript has no real user/assistant turns of its own, so unlinking
// it can never delete someone else's work.
@(private = "file")
bg_compact_is_unused_fork :: proc(path: string) -> bool {
	entries := make([dynamic]Bg_Entry_Summary, 0, 64)
	defer {
		for &e in entries do bg_entry_destroy(&e)
		delete(entries)
	}
	_, _, ok := bg_read_transcript_summaries(path, &entries)
	if !ok do return false
	for &e in entries {
		if e.is_forked || e.is_sidechain do continue
		if e.is_assistant && !e.is_synthetic_stop do return false
		if e.is_user && !e.is_compact_summary && !e.is_compact_cmd do return false
	}
	return true
}

// Best-effort cleanup of an unused discarded fork transcript file. Never touches `source_sid`.
@(private = "file")
bg_compact_remove_fork_file :: proc(source_sid, fork_sid, cwd: string) {
	if len(fork_sid) == 0 || fork_sid == source_sid do return
	p := bg_compact_find_transcript(fork_sid, cwd)
	if len(p) == 0 do return
	if !bg_compact_is_unused_fork(p) do return
	diri_unlink_file(strings.clone_to_cstring(p, context.temp_allocator))
	if strings.has_suffix(p, ".jsonl") {
		sub := p[:len(p) - len(".jsonl")]
		if os.is_dir(sub) do _ = os.remove(sub)
	}
}

// ── Bookkeeping helpers ──────────────────────────────────────────────────────

@(private = "file")
bg_compact_last_jid :: proc(th: ^Store_Thread) -> string {
	if th == nil || len(th.messages) == 0 do return ""
	return th.messages[len(th.messages) - 1].jid
}

@(private = "file")
bg_compact_find :: proc(d: ^Daemon, thread_id: string) -> int {
	for &j, i in d.bg_compacts {
		if j.thread_id == thread_id do return i
	}
	return -1
}

bg_compact_running_count :: proc(d: ^Daemon) -> int {
	n := claude_refresh_gate_pending_bg_compact_count(d)
	for &j in d.bg_compacts {
		if j.status == .Running do n += 1
	}
	return n
}

bg_compact_has_ready :: proc(d: ^Daemon, thread_id: string) -> bool {
	i := bg_compact_find(d, thread_id)
	return i >= 0 && d.bg_compacts[i].status == .Ready
}

@(private = "file")
bg_compact_attempt_seen :: proc(d: ^Daemon, tid, sid: string, msg_count: int) -> bool {
	for &a in d.bg_compact_attempts {
		if a.thread_id == tid && a.source_sid == sid && a.msg_count == msg_count do return true
	}
	return false
}

bg_compact_attempt_record :: proc(d: ^Daemon, tid, sid: string, msg_count: int) {
	for &a in d.bg_compact_attempts {
		if a.thread_id != tid do continue
		delete(a.source_sid)
		a.source_sid = strings.clone(sid)
		a.msg_count = msg_count
		return
	}
	append(&d.bg_compact_attempts, Bg_Compact_Attempt{
		thread_id  = strings.clone(tid),
		source_sid = strings.clone(sid),
		msg_count  = msg_count,
	})
}

@(private = "file")
bg_compact_attempt_clear :: proc(d: ^Daemon, tid: string) {
	#reverse for &a, i in d.bg_compact_attempts {
		if a.thread_id != tid do continue
		delete(a.thread_id)
		delete(a.source_sid)
		ordered_remove(&d.bg_compact_attempts, i)
	}
}

@(private = "file")
bg_compact_cut_destroy :: proc(c: ^Bg_Compact_Cut) {
	delete(c.source_sid)
	delete(c.last_msg_jid)
	delete(c.model_id)
	delete(c.transcript_path)
	delete(c.cut_uuid)
	c^ = {}
}

@(private = "file")
bg_compact_job_destroy :: proc(d: ^Daemon, j: ^Bg_Compact_Job, keep_fork_file := false) {
	if j.pid > 0 && !j.exited {
		if !claude_refresh_defer_kill(d, j.pid, j.refresh_lock.config_dir) {
			diri_proc_kill_group(j.pid)
			ec: i32 = 0
			if diri_proc_wait_nonblock(j.pid, &ec) == 0 {
				append(&d.reap_pids, j.pid)
			}
		}
	}
	claude_refresh_lock_release(&j.refresh_lock)
	if j.stdin_fd > 0 do daemon_job_drop_stdin(j.stdin_fd)
	if j.stdout_fd >= 0 do diri_fd_close(j.stdout_fd)
	if j.stderr_fd >= 0 do diri_fd_close(j.stderr_fd)
	if !keep_fork_file {
		bg_compact_remove_fork_file(j.cut.source_sid, j.fork_sid, j.cwd)
	}
	delete(j.thread_id)
	bg_compact_cut_destroy(&j.cut)
	delete(j.cwd)
	delete(j.out_buf)
	delete(j.err_buf)
	delete(j.fork_sid)
	j^ = {pid = -1, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1}
}

// Cancels and discards any running or ready background compaction for `thread_id` ("" = all).
bg_compact_cancel :: proc(d: ^Daemon, thread_id := "") {
	claude_refresh_gate_cancel_pending_bg_compact(d, thread_id)
	#reverse for &j, i in d.bg_compacts {
		if len(thread_id) > 0 && j.thread_id != thread_id do continue
		bg_compact_job_destroy(d, &j, keep_fork_file = false)
		ordered_remove(&d.bg_compacts, i)
	}
	if len(thread_id) > 0 {
		bg_compact_attempt_clear(d, thread_id)
	}
}

// Daemon shutdown: kills every running worker, closes every fd, and frees all memory.
bg_compact_drop :: proc(d: ^Daemon) {
	claude_refresh_gate_cancel_pending_bg_compact(d)
	for &j in d.bg_compacts {
		bg_compact_job_destroy(d, &j, keep_fork_file = false)
	}
	delete(d.bg_compacts)
	d.bg_compacts = nil
	for &a in d.bg_compact_attempts {
		delete(a.thread_id)
		delete(a.source_sid)
	}
	delete(d.bg_compact_attempts)
	d.bg_compact_attempts = nil
}

// ── Scheduling & spawning ────────────────────────────────────────────────────

// Checks whether `th` qualifies for non-blocking background compaction and spawns the worker on a
// forked copy (`--resume <sid> --fork-session`) if so. `finishing` is the exiting `Daemon_Job`
// (if called from `daemon_finish_job` before it is removed from `d.jobs`).
bg_compact_maybe_start :: proc(d: ^Daemon, tidx: int, finishing: ^Daemon_Job = nil) -> bool {
	when ODIN_TEST {
		if len(g_bg_compact_test_bin) == 0 do return false
	}
	if d == nil || tidx < 0 || tidx >= len(d.state.threads) do return false
	th := &d.state.threads[tidx]
	if len(th.host) > 0 || len(th.claude_sid) == 0 || len(th.fork_from_sid) > 0 || len(th.claude_drop_turn) > 0 do return false
	if th.running || th.background || th.closed_bg || th.archived do return false
	if len(th.queued) > 0 || th.limit.resume_at > 0 || th.auto.at > 0 || pending_ask_active(&th.pending_ask) do return false
	if p, ok := th.last_provider.?; ok && p != .Claude do return false
	spec := model_spec_by_id(len(th.model_id) > 0 ? th.model_id : model_default_id())
	if spec.provider != .Claude do return false
	if len(th.messages) == 0 || compaction_was_asked(th, len(th.messages) - 1) do return false

	// Must not run while an active non-standby job is still alive on this thread.
	if ji := daemon_find_job(d, th.id); ji >= 0 {
		other := &d.jobs[ji]
		if other != finishing && !other.exited {
			if !(other.live.warm && other.live.idle && !live_may_lose(th, other)) do return false
		}
	}

	auto_compact := agent_defaults_auto_compact(.Claude)
	if !bg_compact_over_threshold(th, auto_compact) do return false

	msg_count := len(th.messages)
	if bg_compact_attempt_seen(d, th.id, th.claude_sid, msg_count) do return false

	// If an identical job is already running or ready for this cut-point, keep it; if stale, replace.
	if existing := bg_compact_find(d, th.id); existing >= 0 {
		ej := &d.bg_compacts[existing]
		if ej.cut.source_sid == th.claude_sid && ej.cut.msg_count == msg_count && ej.cut.last_msg_jid == bg_compact_last_jid(th) {
			return false
		}
		bg_compact_job_destroy(d, ej, keep_fork_file = false)
		ordered_remove(&d.bg_compacts, existing)
	}

	if claude_refresh_gate_has_pending_bg_compact(d, th.id) do return false
	if bg_compact_running_count(d) >= BG_COMPACT_MAX_CONCURRENT do return false

	cwd := daemon_thread_cwd(d, th, "")
	if bg_compact_disabled_in_settings(cwd) do return false

	tpath := bg_compact_find_transcript(th.claude_sid, cwd)
	if len(tpath) == 0 do return false
	snap := bg_compact_inspect_transcript(tpath)
	if !snap.valid || len(snap.cut_uuid) == 0 {
		bg_compact_attempt_record(d, th.id, th.claude_sid, msg_count)
		return false
	}

	// Launch forked Claude worker with matching model/settings/tools so Anthropic's prompt cache hits.
	spec.effort = chat_effort(th, spec)
	launch_spec := claude_modes_spec(model_resolve_for_launch(spec), th)
	agent_defaults_reload()
	_, extra := daemon_turn_tool_args(d, th, launch_spec)
	agent_extra_args_append(&extra, .Claude, th.extra_args, context.temp_allocator)
	perm := perm_mode_resolved(perm_mode_for_thread(&d.state, th))
	cl := claude_launch_for(th.claude_style, th.claude_sandbox, true, cwd)
	cl.auto_compact = auto_compact
	cl.no_bg_compact = true
	argv := build_provider_argv(launch_spec, th.claude_sid, "", context.temp_allocator, nil, extra[:], true, perm, th.code_mode, cl, fork = true)
	when ODIN_TEST {
		argv[0] = strings.clone_to_cstring(g_bg_compact_test_bin, context.temp_allocator)
	} else {
		ask_apply_bin_override(.Claude, argv)
		_ = accounts_apply_argv(&g_accounts, .Claude, &argv, daemon_thread_space(d, th))
		if len(g_ask_agent_bin_override[.Claude]) == 0 && !agent_defaults_apply_argv(.Claude, &argv, context.temp_allocator) {
			_ = cli_resolve_local_argv(&argv, "claude", context.temp_allocator)
		}
		claude_mcp_wait_argv(&argv, launch_spec.id, claude_config_dir(), cwd)
	}

	cut := Bg_Compact_Cut{
		source_sid        = th.claude_sid,
		msg_count         = msg_count,
		last_msg_jid      = bg_compact_last_jid(th),
		model_id          = launch_spec.id,
		transcript_path   = tpath,
		transcript_size   = snap.size,
		transcript_sha256 = snap.sha256,
		cut_uuid          = snap.cut_uuid,
	}
	rlock, cfg_dir, is_def, acc_key, wait := claude_refresh_gate_try_start(d, argv[:])
	if wait {
		claude_refresh_gate_enqueue_bg_compact(d, acc_key, cfg_dir, is_def, th.id, cut, cwd, th.ctx_used_tokens, msg_count, argv[:])
		return true
	}

	ccwd := len(cwd) > 0 ? strings.clone_to_cstring(cwd, context.temp_allocator) : cstring("")
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	if diri_proc_spawn_argv_stdin(raw_data(argv), ccwd, &pid, &in_fd, &out_fd, &err_fd) != 0 {
		claude_refresh_lock_release(&rlock)
		bg_compact_attempt_record(d, th.id, th.claude_sid, msg_count)
		return false
	}
	if !daemon_job_send_line(in_fd, ask_claude_user_message("/compact")) {
		claude_refresh_lock_release(&rlock)
		daemon_job_drop_stdin(in_fd)
		if out_fd >= 0 do diri_fd_close(out_fd)
		if err_fd >= 0 do diri_fd_close(err_fd)
		diri_proc_kill_group(pid)
		ec: i32 = 0
		if diri_proc_wait_nonblock(pid, &ec) == 0 do append(&d.reap_pids, pid)
		bg_compact_attempt_record(d, th.id, th.claude_sid, msg_count)
		return false
	}

	append(&d.bg_compacts, Bg_Compact_Job{
		thread_id  = strings.clone(th.id),
		status     = .Running,
		cut        = Bg_Compact_Cut{
			source_sid        = strings.clone(th.claude_sid),
			msg_count         = msg_count,
			last_msg_jid      = strings.clone(bg_compact_last_jid(th)),
			model_id          = strings.clone(launch_spec.id),
			transcript_path   = strings.clone(tpath),
			transcript_size   = snap.size,
			transcript_sha256 = snap.sha256,
			cut_uuid          = strings.clone(snap.cut_uuid),
		},
		cwd          = strings.clone(cwd),
		pid          = pid,
		stdin_fd     = in_fd,
		stdout_fd    = out_fd,
		stderr_fd    = err_fd,
		started_ms   = live_now_ms(),
		pre_tokens   = th.ctx_used_tokens,
		refresh_lock = rlock,
	})
	return true
}

// ── Stream parsing & polling ─────────────────────────────────────────────────

@(private = "file")
bg_compact_parse_line :: proc(j: ^Bg_Compact_Job, line: string) {
	tr := strings.trim_space(line)
	if len(tr) == 0 || tr[0] != '{' do return
	val, err := json.parse(transmute([]u8)tr, allocator = context.temp_allocator)
	if err != .None do return
	obj, is_o := val.(json.Object)
	if !is_o do return

	// Track the forked session's new ID as soon as Claude emits it.
	if sid := json_obj_str(obj, "session_id", ""); len(sid) > 0 && sid != j.cut.source_sid && j.fork_sid != sid {
		delete(j.fork_sid)
		j.fork_sid = strings.clone(sid)
	}

	typ := json_obj_str(obj, "type", "")
	switch typ {
	case "control_request":
		// A background compaction must never execute tools or prompt the user.
		rid := json_obj_str(obj, "request_id", "")
		if len(rid) > 0 && j.stdin_fd > 0 {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"type":"control_response","response":{"subtype":"error","request_id":`)
			json_write_str(&sb, rid)
			strings.write_string(&sb, `,"error":"Background compaction cannot run interactive requests"}}`)
			_ = daemon_job_send_line(j.stdin_fd, strings.to_string(sb))
		}
		j.saw_result = true
		j.result_ok = false
		if j.stdin_fd > 0 {
			daemon_job_close_stdin(j.stdin_fd)
			j.stdin_fd = -1
		}
	case "system":
		// Ignore subagent compaction frames.
		if pv, has := obj["parent_tool_use_id"]; has {
			if _, is_null := pv.(json.Null); !is_null do return
		}
		switch json_obj_str(obj, "subtype", "") {
		case "task_notification":
			j.notified = true
		case "status":
			switch json_obj_str(obj, "compact_result", "") {
			case "failed", "error":
				j.saw_result = true
				j.result_ok = false
				if j.stdin_fd > 0 {
					daemon_job_close_stdin(j.stdin_fd)
					j.stdin_fd = -1
				}
			}
		case "compact_boundary":
			j.saw_boundary = true
			if meta, ok := obj["compact_metadata"].(json.Object); ok {
				if pre := json_obj_i64(meta, "pre_tokens", 0); pre > 0 do j.pre_tokens = pre
				if post := json_obj_i64(meta, "post_tokens", 0); post > 0 do j.post_tokens = post
			}
		}
	case "result":
		claude_refresh_lock_on_progress(&j.refresh_lock)
		ok := json_obj_str(obj, "subtype", "") == "success" && !json_obj_bool(obj, "is_error", false)
		// An inherited background task notification runs as its own turn before `/compact`.
		if j.notified && !j.saw_boundary && ok {
			j.notified = false
			return
		}
		j.saw_result = true
		j.result_ok = ok
		if j.stdin_fd > 0 {
			daemon_job_close_stdin(j.stdin_fd)
			j.stdin_fd = -1
		}
	}
}

@(private = "file")
bg_compact_cut_still_matches :: proc(th: ^Store_Thread, cut: ^Bg_Compact_Cut) -> bool {
	if th == nil || th.closed_bg || th.archived do return false
	if len(th.host) > 0 || len(th.fork_from_sid) > 0 do return false
	if th.claude_sid != cut.source_sid do return false
	if len(th.messages) != cut.msg_count do return false
	if bg_compact_last_jid(th) != cut.last_msg_jid do return false
	return true
}

@(private = "file")
bg_compact_read_fd :: proc(fd: ^i32, buf: ^[dynamic]u8, cap_bytes: int) {
	tmp: [4096]u8
	for fd^ >= 0 {
		n := diri_fd_read_nonblock(fd^, raw_data(tmp[:]), i32(len(tmp)))
		if n == 0 do break
		if n < 0 {
			diri_fd_close(fd^)
			fd^ = -1
			break
		}
		if cap_bytes <= 0 || len(buf^) < cap_bytes {
			take := cap_bytes > 0 ? min(int(n), cap_bytes - len(buf^)) : int(n)
			append(buf, ..tmp[:take])
		}
	}
}

@(private = "file")
bg_compact_finalize :: proc(d: ^Daemon, j: ^Bg_Compact_Job) -> bool {
	ti := store_find_thread(&d.state, j.thread_id)
	if ti < 0 do return false
	th := &d.state.threads[ti]
	if th.running || !bg_compact_cut_still_matches(th, &j.cut) do return false
	if j.exit_code != 0 || !j.saw_result || !j.result_ok || !j.saw_boundary do return false
	if len(j.fork_sid) == 0 || j.fork_sid == j.cut.source_sid do return false
	if j.post_tokens <= 0 || (j.pre_tokens > 0 && j.post_tokens >= j.pre_tokens) do return false
	if !bg_compact_digest_matches(j.cut.transcript_path, j.cut.transcript_size, j.cut.transcript_sha256) do return false
	fork_path := bg_compact_find_transcript(j.fork_sid, j.cwd)
	if len(fork_path) == 0 || !bg_compact_validate_fork_transcript(fork_path, j.cut.source_sid, j.cut.cut_uuid) do return false
	return true
}

// Daemon loop tick: drains running compaction workers, validates finished forks, and sweeps stale
// or timed-out jobs.
bg_compact_tick :: proc(d: ^Daemon) {
	now := live_now_ms()
	for i := 0; i < len(d.bg_compacts); {
		j := &d.bg_compacts[i]
		ti := store_find_thread(&d.state, j.thread_id)
		th := ti >= 0 ? &d.state.threads[ti] : nil

		if j.status == .Ready {
			if th == nil || !bg_compact_cut_still_matches(th, &j.cut) {
				bg_compact_job_destroy(d, j, keep_fork_file = false)
				ordered_remove(&d.bg_compacts, i)
				continue
			}
			i += 1
			continue
		}

		// Running worker: drain pipes first.
		bg_compact_read_fd(&j.stderr_fd, &j.err_buf, 4096)
		bg_compact_read_fd(&j.stdout_fd, &j.out_buf, 0)
		start := 0
		for {
			nl := strings.index_byte(string(j.out_buf[start:]), '\n')
			if nl < 0 do break
			bg_compact_parse_line(j, string(j.out_buf[start:start + nl]))
			start += nl + 1
		}
		if start > 0 do remove_range(&j.out_buf, 0, start)
		if j.stdout_fd < 0 && len(j.out_buf) > 0 {
			bg_compact_parse_line(j, string(j.out_buf[:]))
			clear(&j.out_buf)
		}

		// Stale cut-point, thread gone/archived/running, or timed out: cancel silently.
		stale := th == nil || th.running || !bg_compact_cut_still_matches(th, &j.cut)
		timed_out := now - j.started_ms > BG_COMPACT_TIMEOUT_MS
		if stale || timed_out {
			if timed_out do bg_compact_attempt_record(d, j.thread_id, j.cut.source_sid, j.cut.msg_count)
			bg_compact_job_destroy(d, j, keep_fork_file = false)
			ordered_remove(&d.bg_compacts, i)
			continue
		}

		if !j.exited && j.pid > 0 {
			ec: i32 = 0
			if diri_proc_wait_nonblock(j.pid, &ec) != 0 {
				j.exited = true
				j.exit_code = ec
				j.pid = -1
				// Final pipe drain after child exit.
				bg_compact_read_fd(&j.stdout_fd, &j.out_buf, 0)
				if len(j.out_buf) > 0 {
					rest := string(j.out_buf[:])
					for line in strings.split_lines_iterator(&rest) do bg_compact_parse_line(j, line)
					clear(&j.out_buf)
				}
			}
		}

		if !j.exited || j.stdout_fd >= 0 {
			i += 1
			continue
		}

		// Exited and stdout EOF: validate and either promote to .Ready or discard cleanly.
		if j.stdin_fd > 0 {
			daemon_job_drop_stdin(j.stdin_fd)
			j.stdin_fd = -1
		}
		if j.stderr_fd >= 0 {
			diri_fd_close(j.stderr_fd)
			j.stderr_fd = -1
		}
		clear(&j.out_buf)
		clear(&j.err_buf)

		if bg_compact_finalize(d, j) {
			j.status = .Ready
			dlog("bg compaction ready for %s: %s -> %s (%d -> %d tokens)", j.thread_id, j.cut.source_sid, j.fork_sid, j.pre_tokens, j.post_tokens)
			i += 1
			continue
		}
		bg_compact_attempt_record(d, j.thread_id, j.cut.source_sid, j.cut.msg_count)
		bg_compact_job_destroy(d, j, keep_fork_file = false)
		ordered_remove(&d.bg_compacts, i)
	}
}

// ── Consuming / swapping on next turn ────────────────────────────────────────

// Checks if `th` has a valid, ready background compaction for a Claude turn about to start.
bg_compact_ready_valid :: proc(d: ^Daemon, th: ^Store_Thread, spec: Model_Spec, prompt: string) -> bool {
	if d == nil || th == nil || spec.provider != .Claude || bg_compact_is_compact_prompt(prompt) do return false
	i := bg_compact_find(d, th.id)
	if i < 0 do return false
	j := &d.bg_compacts[i]
	if j.status != .Ready do return false
	if !bg_compact_cut_still_matches(th, &j.cut) do return false
	if p, ok := th.last_provider.?; ok && p != .Claude do return false
	if !bg_compact_digest_matches(j.cut.transcript_path, j.cut.transcript_size, j.cut.transcript_sha256) do return false
	fork_path := bg_compact_find_transcript(j.fork_sid, j.cwd)
	if len(fork_path) == 0 || !bg_compact_validate_fork_transcript(fork_path, j.cut.source_sid, j.cut.cut_uuid) do return false
	return true
}

// Called at the start of `daemon_launch_thread_turn` BEFORE appending the new turn's messages.
// - If a prepared fork is Ready and passes full cut-point + digest + fork validation, swaps
//   `th.claude_sid` to `fork_sid`, clears stale context breakdown, and returns `swapped = true`
//   with `pre_tokens` and `post_tokens` so the caller records the compaction step on the new turn.
// - If a compaction is still Running (user sent mid-compaction) or stale/invalid, cancels and
//   discards it immediately with zero delay so the user's turn proceeds on the original session.
bg_compact_consume_for_turn :: proc(d: ^Daemon, th: ^Store_Thread, spec: Model_Spec, prompt: string) -> (swapped: bool, pre_tokens, post_tokens: i64) {
	if d == nil || th == nil do return
	i := bg_compact_find(d, th.id)
	if i < 0 do return
	j := &d.bg_compacts[i]
	if j.status != .Ready || !bg_compact_ready_valid(d, th, spec, prompt) {
		bg_compact_job_destroy(d, j, keep_fork_file = false)
		ordered_remove(&d.bg_compacts, i)
		return
	}
	fork_sid := strings.clone(j.fork_sid, context.temp_allocator)
	pre_tokens = j.pre_tokens > 0 ? j.pre_tokens : th.ctx_used_tokens
	post_tokens = j.post_tokens

	bg_compact_job_destroy(d, j, keep_fork_file = true) // keep the fork transcript: it is now live
	ordered_remove(&d.bg_compacts, i)
	bg_compact_attempt_clear(d, th.id)

	thread_set_provider_sid(th, .Claude, fork_sid)
	ctx_parts_drop(d, th)
	th.ctx_used_tokens = post_tokens
	thread_record_provider_ctx(th, .Claude, post_tokens, th.ctx_window_tokens)
	daemon_broadcast_context(d, th)
	return true, pre_tokens, post_tokens
}

// ── Daemon upgrade handoff (daemon_handoff.odin) ─────────────────────────────

@(private = "file")
bg_hex_encode :: proc(b: []u8, out: ^[64]u8) -> string {
	H := "0123456789abcdef"
	n := min(len(b), 32)
	for i in 0 ..< n {
		out[i * 2] = H[b[i] >> 4]
		out[i * 2 + 1] = H[b[i] & 15]
	}
	return string(out[:n * 2])
}

@(private = "file")
bg_hex_decode :: proc(s: string) -> (out: [32]u8, ok: bool) {
	if len(s) != 64 do return {}, false
	nib :: proc(c: u8) -> (u8, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		case 'A' ..= 'F': return c - 'A' + 10, true
		}
		return 0, false
	}
	for i in 0 ..< 32 {
		hi, ok1 := nib(s[i * 2])
		lo, ok2 := nib(s[i * 2 + 1])
		if !ok1 || !ok2 do return {}, false
		out[i] = (hi << 4) | lo
	}
	return out, true
}

@(private = "file")
bg_hx_write :: proc(sb: ^strings.Builder, b: []u8) {
	H := "0123456789abcdef"
	strings.write_byte(sb, '"')
	for c in b {
		strings.write_byte(sb, H[c >> 4])
		strings.write_byte(sb, H[c & 15])
	}
	strings.write_byte(sb, '"')
}

@(private = "file")
bg_hx_read :: proc(s: string, out: ^[dynamic]u8) {
	nib :: proc(c: u8) -> (u8, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		case 'A' ..= 'F': return c - 'A' + 10, true
		}
		return 0, false
	}
	for i := 0; i + 1 < len(s); i += 2 {
		hi, ok1 := nib(s[i])
		lo, ok2 := nib(s[i + 1])
		if !ok1 || !ok2 do return
		append(out, (hi << 4) | lo)
	}
}

bg_compact_handoff_fds :: proc(d: ^Daemon, out: ^[dynamic]i32) {
	for &j in d.bg_compacts {
		if j.status != .Running do continue
		if j.stdout_fd >= 0 do append(out, j.stdout_fd)
		if j.stderr_fd >= 0 do append(out, j.stderr_fd)
		if j.stdin_fd > 0 do append(out, j.stdin_fd)
	}
}

bg_compact_handoff_write :: proc(d: ^Daemon, sb: ^strings.Builder) {
	if len(d.bg_compacts) == 0 do return
	strings.write_string(sb, `,"bg_compacts":[`)
	for &j, i in d.bg_compacts {
		if i > 0 do strings.write_byte(sb, ',')
		sha_buf: [64]u8
		sha := bg_hex_encode(j.cut.transcript_sha256[:], &sha_buf)
		fmt.sbprintf(sb, `{{"status":%d,"pid":%d,"stdin_fd":%d,"stdout_fd":%d,"stderr_fd":%d,"exited":%v,"exit_code":%d,"started_ms":%d`,
			int(j.status), j.pid, j.stdin_fd, j.stdout_fd, j.stderr_fd, j.exited, j.exit_code, j.started_ms)
		strings.write_string(sb, `,"thread_id":`)
		json_write_str(sb, j.thread_id)
		strings.write_string(sb, `,"cwd":`)
		json_write_str(sb, j.cwd)
		strings.write_string(sb, `,"source_sid":`)
		json_write_str(sb, j.cut.source_sid)
		fmt.sbprintf(sb, `,"msg_count":%d,"last_msg_jid":`, j.cut.msg_count)
		json_write_str(sb, j.cut.last_msg_jid)
		strings.write_string(sb, `,"model_id":`)
		json_write_str(sb, j.cut.model_id)
		strings.write_string(sb, `,"transcript_path":`)
		json_write_str(sb, j.cut.transcript_path)
		fmt.sbprintf(sb, `,"transcript_size":%d,"transcript_sha256":`, j.cut.transcript_size)
		json_write_str(sb, sha)
		strings.write_string(sb, `,"cut_uuid":`)
		json_write_str(sb, j.cut.cut_uuid)
		strings.write_string(sb, `,"fork_sid":`)
		json_write_str(sb, j.fork_sid)
		fmt.sbprintf(sb, `,"saw_boundary":%v,"saw_result":%v,"result_ok":%v,"notified":%v,"pre_tokens":%d,"post_tokens":%d,"out":`,
			j.saw_boundary, j.saw_result, j.result_ok, j.notified, j.pre_tokens, j.post_tokens)
		bg_hx_write(sb, j.out_buf[:])
		strings.write_string(sb, `,"err":`)
		bg_hx_write(sb, j.err_buf[:])
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

bg_compact_handoff_adopt :: proc(d: ^Daemon, root: json.Object, known: bool, adopt_fd: proc(fd: int) -> i32) {
	arr, ok := root["bg_compacts"].(json.Array)
	if !ok do return
	for v in arr {
		o := v.(json.Object) or_continue
		pid := i32(json_obj_int(o, "pid", -1))
		if !known {
			// Unknown newer layout: never leak zombies; close fds and reap pid cleanly.
			if fd := adopt_fd(json_obj_int(o, "stdin_fd", -1)); fd > 0 do diri_fd_close(fd)
			if fd := adopt_fd(json_obj_int(o, "stdout_fd", -1)); fd >= 0 do diri_fd_close(fd)
			if fd := adopt_fd(json_obj_int(o, "stderr_fd", -1)); fd >= 0 do diri_fd_close(fd)
			if pid > 0 {
				diri_proc_kill_group(pid)
				append(&d.reap_pids, pid)
			}
			continue
		}
		st_int := json_obj_int(o, "status", 0)
		if st_int < 0 || st_int > int(max(Bg_Compact_Status)) do continue
		sha, sha_ok := bg_hex_decode(json_obj_str(o, "transcript_sha256", ""))
		if !sha_ok do continue
		j := Bg_Compact_Job{
			thread_id  = strings.clone(json_obj_str(o, "thread_id", "")),
			status     = Bg_Compact_Status(st_int),
			cut        = Bg_Compact_Cut{
				source_sid        = strings.clone(json_obj_str(o, "source_sid", "")),
				msg_count         = json_obj_int(o, "msg_count", 0),
				last_msg_jid      = strings.clone(json_obj_str(o, "last_msg_jid", "")),
				model_id          = strings.clone(json_obj_str(o, "model_id", "")),
				transcript_path   = strings.clone(json_obj_str(o, "transcript_path", "")),
				transcript_size   = json_obj_i64(o, "transcript_size", 0),
				transcript_sha256 = sha,
				cut_uuid          = strings.clone(json_obj_str(o, "cut_uuid", "")),
			},
			cwd          = strings.clone(json_obj_str(o, "cwd", "")),
			pid          = pid,
			stdin_fd     = -1,
			stdout_fd    = -1,
			stderr_fd    = -1,
			exited       = json_obj_bool(o, "exited", false),
			exit_code    = i32(json_obj_int(o, "exit_code", 0)),
			started_ms   = json_obj_i64(o, "started_ms", 0),
			fork_sid     = strings.clone(json_obj_str(o, "fork_sid", "")),
			saw_boundary = json_obj_bool(o, "saw_boundary", false),
			saw_result   = json_obj_bool(o, "saw_result", false),
			result_ok    = json_obj_bool(o, "result_ok", false),
			notified     = json_obj_bool(o, "notified", false),
			pre_tokens   = json_obj_i64(o, "pre_tokens", 0),
			post_tokens  = json_obj_i64(o, "post_tokens", 0),
		}
		if j.status == .Running {
			j.stdin_fd = adopt_fd(json_obj_int(o, "stdin_fd", -1))
			if j.stdin_fd == 0 do j.stdin_fd = -1
			j.stdout_fd = adopt_fd(json_obj_int(o, "stdout_fd", -1))
			j.stderr_fd = adopt_fd(json_obj_int(o, "stderr_fd", -1))
			bg_hx_read(json_obj_str(o, "out", ""), &j.out_buf)
			bg_hx_read(json_obj_str(o, "err", ""), &j.err_buf)
		}
		if len(j.thread_id) == 0 || len(j.cut.source_sid) == 0 {
			bg_compact_job_destroy(d, &j, keep_fork_file = false)
			continue
		}
		append(&d.bg_compacts, j)
	}
}
