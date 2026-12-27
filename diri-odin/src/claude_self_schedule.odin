package diri

// Self-scheduled Claude wakeups and in-process crons (ScheduleWakeup / CronCreate / CronDelete).
//
// Claude Code's native ScheduleWakeup and CronCreate timers live inside the running `claude`
// process. Closing stdin at the end of a turn ends the process and silently drops every pending
// timer. Observing the stream's tool_use / tool_result frames lets live_turns.odin keep the
// process open until the scheduled wakeup fires (plus a 60 s grace window) or all crons are
// deleted, while settling the chat's visible turn cleanly so the user can still message or steer
// at any time.
//
// Semantics mirror zeron's crates/engine/src/self_schedule.rs:
//   - ScheduleWakeup delaySeconds is clamped to [60s, 3600s] with a 60s grace window.
//   - ScheduleWakeup {stop: true} clears any pending wakeup.
//   - Missing/non-finite delaySeconds keeps the wakeup pending until the next autonomous wake.
//   - Failed or denied tool_result frames roll back the wakeup or ignore the cron change.
//   - CronDelete removes a cron by whole-word ID match (falling back to index 0) and ignores
//     duplicate deletes of the same ID.

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"

CLAUDE_WAKE_GRACE_MS    :: i64(60 * 1000) // grace past due time before reaping
CLAUDE_WAKE_EARLY_MS    :: i64(10 * 1000) // tolerance when a wake turn fires slightly early
CLAUDE_WAKE_MIN_DELAY_S :: f64(60.0)
CLAUDE_WAKE_MAX_DELAY_S :: f64(3600.0)

Claude_Self_Schedule_Kind :: enum u8 {
	None,
	Wakeup,
	Cron,
}

Claude_Wakeup :: struct {
	active:  bool,
	has_due: bool, // false when ScheduleWakeup omitted a finite delaySeconds
	due_ms:  i64,  // unix epoch ms when the wakeup is expected to fire
	delay_s: i64,  // clamped delay in seconds, 0 if unknown
}

Claude_Self_Schedule :: struct {
	wakeup:              Claude_Wakeup,
	has_wakeup_call:     bool,
	wakeup_call_id:      string,
	wakeup_before:       Claude_Wakeup,
	cron_calls:          [dynamic]string,
	delete_call_ids:     [dynamic]string,
	delete_call_targets: [dynamic]string,
	crons:               [dynamic]string,
	deleted:             [dynamic]string,
}

claude_self_schedule_destroy :: proc(s: ^Claude_Self_Schedule) {
	delete(s.wakeup_call_id)
	for id in s.cron_calls do delete(id)
	delete(s.cron_calls)
	for id in s.delete_call_ids do delete(id)
	delete(s.delete_call_ids)
	for id in s.delete_call_targets do delete(id)
	delete(s.delete_call_targets)
	for c in s.crons do delete(c)
	delete(s.crons)
	for id in s.deleted do delete(id)
	delete(s.deleted)
	s^ = {}
}

claude_self_schedule_clear :: proc(s: ^Claude_Self_Schedule) {
	claude_self_schedule_destroy(s)
}

claude_self_schedule_empty :: proc(s: ^Claude_Self_Schedule) -> bool {
	return !s.wakeup.active && !s.has_wakeup_call &&
		len(s.cron_calls) == 0 && len(s.delete_call_ids) == 0 &&
		len(s.crons) == 0 && len(s.deleted) == 0
}

// Extracts a finite f64 from JSON float or integer fields.
claude_ss_opt_f64 :: proc(obj: json.Object, key: string) -> (val: f64, ok: bool) {
	if obj == nil do return 0, false
	v, has := obj[key]
	if !has do return 0, false
	#partial switch x in v {
	case json.Float:
		if math.is_nan(x) || math.is_inf(x, 0) do return 0, false
		return x, true
	case json.Integer:
		return f64(x), true
	}
	return 0, false
}

// Whole-word match for a cron ID inside CronCreate's output string (matching zeron's `names`).
claude_ss_names_word :: proc(text, id: string) -> bool {
	if len(id) == 0 || len(id) > len(text) do return false
	is_word :: proc(b: u8) -> bool {
		return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') ||
			(b >= '0' && b <= '9') || b == '_' || b == '-'
	}
	off := 0
	for off + len(id) <= len(text) {
		rel := strings.index(text[off:], id)
		if rel < 0 do return false
		at := off + rel
		left_ok := at == 0 || !is_word(text[at - 1])
		right_ok := at + len(id) == len(text) || !is_word(text[at + len(id)])
		if left_ok && right_ok do return true
		off = at + 1
	}
	return false
}

// Observes a Claude `tool_use` block (typically from an `assistant` frame with full input).
claude_self_schedule_observe_tool_use :: proc(
	s: ^Claude_Self_Schedule,
	id: string,
	name: string,
	input: json.Object,
	has_input: bool,
	now_ms: i64,
) {
	switch name {
	case "ScheduleWakeup":
		next: Claude_Wakeup
		if has_input && json_obj_bool(input, "stop", false) {
			next = {}
		} else {
			next.active = true
			if delay, ok := claude_ss_opt_f64(input, "delaySeconds"); has_input && ok {
				clamped := clamp(delay, CLAUDE_WAKE_MIN_DELAY_S, CLAUDE_WAKE_MAX_DELAY_S)
				secs := i64(math.round(clamped))
				next.has_due = true
				next.delay_s = secs
				next.due_ms = now_ms + i64(math.round(clamped * 1000.0))
			}
		}
		before := s.wakeup
		if s.has_wakeup_call && s.wakeup_call_id == id {
			before = s.wakeup_before
		} else {
			delete(s.wakeup_call_id)
			s.wakeup_call_id = strings.clone(id)
			s.has_wakeup_call = true
			s.wakeup_before = before
		}
		s.wakeup = next

	case "CronCreate":
		if len(id) == 0 do return
		live_set_add(&s.cron_calls, id)

	case "CronDelete":
		if len(id) == 0 || !has_input do return
		cron := json_obj_str(input, "id", "")
		if len(cron) == 0 do return
		for existing, i in s.delete_call_ids {
			if existing == id {
				delete(s.delete_call_targets[i])
				s.delete_call_targets[i] = strings.clone(cron)
				return
			}
		}
		append(&s.delete_call_ids, strings.clone(id))
		append(&s.delete_call_targets, strings.clone(cron))
	}
}

// Observes a Claude `tool_result` block (from a `user` frame).
claude_self_schedule_observe_tool_result :: proc(
	s: ^Claude_Self_Schedule,
	id: string,
	is_error: bool,
	output: string,
) {
	if len(id) == 0 do return

	if s.has_wakeup_call && s.wakeup_call_id == id {
		if is_error {
			s.wakeup = s.wakeup_before
		}
		delete(s.wakeup_call_id)
		s.wakeup_call_id = ""
		s.has_wakeup_call = false
		s.wakeup_before = {}
	}

	// CronCreate result
	for cid, i in s.cron_calls {
		if cid != id do continue
		delete(cid)
		ordered_remove(&s.cron_calls, i)
		if !is_error {
			append(&s.crons, strings.clone(output))
		}
		break
	}

	// CronDelete result
	for did, i in s.delete_call_ids {
		if did != id do continue
		cron := s.delete_call_targets[i]
		delete(did)
		ordered_remove(&s.delete_call_ids, i)
		ordered_remove(&s.delete_call_targets, i)
		defer delete(cron)
		if is_error do break

		already_deleted := false
		for prev in s.deleted do if prev == cron {
			already_deleted = true
			break
		}
		if already_deleted do break
		append(&s.deleted, strings.clone(cron))

		at := -1
		for text, ci in s.crons {
			if claude_ss_names_word(text, cron) {
				at = ci
				break
			}
		}
		if at < 0 && len(s.crons) > 0 do at = 0
		if at >= 0 {
			delete(s.crons[at])
			ordered_remove(&s.crons, at)
		}
		break
	}
}

// Extracts plain text from a Claude `tool_result.content` field (string or array of text blocks).
@(private = "file")
claude_ss_result_text :: proc(v: json.Value, allocator := context.temp_allocator) -> string {
	#partial switch x in v {
	case json.String:
		return x
	case json.Array:
		sb := strings.builder_make(allocator)
		for it in x {
			o := it.(json.Object) or_continue
			if json_obj_str(o, "type", "") != "text" do continue
			if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
			strings.write_string(&sb, json_obj_str(o, "text", ""))
		}
		return strings.to_string(sb)
	}
	return ""
}

// Observes a parsed Claude `assistant` or `user` JSON frame's message.content array.
// Returns true if any self-schedule tool_use or tool_result was observed.
claude_self_schedule_observe_content :: proc(
	s: ^Claude_Self_Schedule,
	msg_type: string,
	content: json.Array,
	now_ms: i64,
) -> bool {
	if len(content) == 0 do return false
	touched := false
	switch msg_type {
	case "assistant":
		for v in content {
			c := v.(json.Object) or_continue
			if json_obj_str(c, "type", "") != "tool_use" do continue
			name := json_obj_str(c, "name", "")
			if name != "ScheduleWakeup" && name != "CronCreate" && name != "CronDelete" do continue
			id := json_obj_str(c, "id", "")
			in_obj: json.Object
			has_in := false
			if iv, has_i := c["input"]; has_i {
				if io, is_io := iv.(json.Object); is_io {
					in_obj = io
					has_in = true
				}
			}
			claude_self_schedule_observe_tool_use(s, id, name, in_obj, has_in, now_ms)
			touched = true
		}
	case "user":
		for v in content {
			c := v.(json.Object) or_continue
			if json_obj_str(c, "type", "") != "tool_result" do continue
			tid := json_obj_str(c, "tool_use_id", "")
			if len(tid) == 0 do continue
			is_err := json_obj_bool(c, "is_error", false)
			out := ""
			if rv, has_r := c["content"]; has_r do out = claude_ss_result_text(rv, context.temp_allocator)
			was_tracked := (s.has_wakeup_call && s.wakeup_call_id == tid)
			if !was_tracked {
				for cid in s.cron_calls do if cid == tid { was_tracked = true; break }
			}
			if !was_tracked {
				for did in s.delete_call_ids do if did == tid { was_tracked = true; break }
			}
			if was_tracked {
				claude_self_schedule_observe_tool_result(s, tid, is_err, out)
				touched = true
			}
		}
	}
	return touched
}

// Called when an idle Claude process resumes on its own (autonomous wake turn).
claude_self_schedule_woke :: proc(s: ^Claude_Self_Schedule, now_ms: i64) {
	if s.wakeup.active && (!s.wakeup.has_due || now_ms + CLAUDE_WAKE_EARLY_MS >= s.wakeup.due_ms) {
		s.wakeup = {}
	}
}

// Drops an active wakeup whose due time + grace has lapsed. Returns true when state changed.
claude_self_schedule_prune :: proc(s: ^Claude_Self_Schedule, now_ms: i64) -> bool {
	if s.wakeup.active && s.wakeup.has_due && now_ms >= s.wakeup.due_ms + CLAUDE_WAKE_GRACE_MS {
		s.wakeup = {}
		return true
	}
	return false
}

claude_self_schedule_pending :: proc(s: ^Claude_Self_Schedule, now_ms: i64) -> Claude_Self_Schedule_Kind {
	if s.wakeup.active && (!s.wakeup.has_due || now_ms < s.wakeup.due_ms + CLAUDE_WAKE_GRACE_MS) {
		return .Wakeup
	}
	if len(s.crons) > 0 {
		return .Cron
	}
	return .None
}

// Transient state for UI sync: wakeup_at (>0 unix s due time, -1 unknown due time, 0 none) and active cron count.
claude_self_schedule_status :: proc(s: ^Claude_Self_Schedule, now_ms: i64) -> (wakeup_at: i64, cron_count: int) {
	if s.wakeup.active {
		if !s.wakeup.has_due {
			wakeup_at = -1
		} else if now_ms < s.wakeup.due_ms + CLAUDE_WAKE_GRACE_MS {
			wakeup_at = max(i64(1), (s.wakeup.due_ms + 500) / 1000)
		}
	}
	cron_count = len(s.crons)
	return
}

// ── Human-readable step & waiting-line formatting ────────────────────────────

// Compact duration label ("1m", "5m", "1m 30s", "1h", "1h 15m").
claude_self_schedule_duration_label :: proc(secs: i64, allocator := context.temp_allocator) -> string {
	if secs <= 0 do return ""
	if secs < 60 do return fmt.aprintf("%ds", secs, allocator = allocator)
	if secs % 3600 == 0 do return fmt.aprintf("%dh", secs / 3600, allocator = allocator)
	if secs > 3600 {
		h := secs / 3600
		m := (secs % 3600) / 60
		if m > 0 do return fmt.aprintf("%dh %dm", h, m, allocator = allocator)
		return fmt.aprintf("%dh", h, allocator = allocator)
	}
	if secs % 60 == 0 do return fmt.aprintf("%dm", secs / 60, allocator = allocator)
	return fmt.aprintf("%dm %ds", secs / 60, secs % 60, allocator = allocator)
}

// Formats ScheduleWakeup / CronCreate / CronDelete / CronList into plain, anti-slop step labels.
format_claude_self_schedule_step :: proc(
	name: string,
	input: json.Object,
	has_input: bool,
	allocator := context.temp_allocator,
) -> (label: string, handled: bool) {
	switch name {
	case "ScheduleWakeup":
		if has_input && json_obj_bool(input, "stop", false) {
			return strings.clone("Stopped scheduled wakeup", allocator), true
		}
		if has_input {
			if delay, ok := claude_ss_opt_f64(input, "delaySeconds"); ok {
				clamped := i64(math.round(clamp(delay, CLAUDE_WAKE_MIN_DELAY_S, CLAUDE_WAKE_MAX_DELAY_S)))
				dur := claude_self_schedule_duration_label(clamped, context.temp_allocator)
				if len(dur) > 0 do return fmt.aprintf("Scheduled wakeup in %s", dur, allocator = allocator), true
			}
		}
		return strings.clone("Scheduled wakeup", allocator), true

	case "CronCreate":
		if has_input {
			if expr := clip_step_text(json_obj_str(input, "cron", ""), 32); len(expr) > 0 {
				return fmt.aprintf("Scheduled cron (%s)", expr, allocator = allocator), true
			}
		}
		return strings.clone("Scheduled cron", allocator), true

	case "CronDelete":
		return strings.clone("Cancelled scheduled cron", allocator), true

	case "CronList":
		return strings.clone("Listed scheduled crons", allocator), true
	}
	return "", false
}

// True when a settled thread has an active in-process Claude wakeup or cron waiting.
claude_thread_has_self_schedule :: proc(th: ^Store_Thread) -> bool {
	return th != nil && !th.running && (th.wakeup_at != 0 || th.cron_count > 0)
}

// Cancels any pending Claude self-schedule on thread close or archive. When the process is settled
// and only kept alive by self-scheduled wakeups/crons (no active turn or background work), kills
// and reaps it immediately so closed/archived chats never linger as hidden background jobs.
claude_self_schedule_cancel_on_close :: proc(d: ^Daemon, th: ^Store_Thread) {
	if d == nil || th == nil do return
	ji := daemon_find_job(d, th.id)
	if ji < 0 do return
	job := &d.jobs[ji]
	if claude_self_schedule_empty(&job.live.self_sched) do return
	reap_now := job.live.idle && (live_only_scheduled(th, job) || (job.provider == .Claude && job.live.bg == 0 && !live_may_lose(th, job)))
	claude_self_schedule_clear(&job.live.self_sched)
	if reap_now {
		ask_job_close_stdin(job)
		_ = daemon_supersede_active_job(d, th.id)
	}
}

// Builds the quiet plain-text line over the composer while a settled Claude process waits on a wakeup/cron.
claude_self_schedule_waiting_segs :: proc(th: ^Store_Thread, loc: Locale) -> []Fam_Seg {
	if !claude_thread_has_self_schedule(th) do return nil
	out := make([dynamic]Fam_Seg, 0, 6, context.temp_allocator)
	if th.wakeup_at != 0 {
		now := diri_now_unix()
		rem := th.wakeup_at > 0 ? th.wakeup_at - now : 0
		if th.wakeup_at > 0 && rem > 0 {
			dur: string
			if rem < 60 {
				dur = "<1m"
				idle_label_changes_at(th.wakeup_at)
			} else {
				mins := (rem + 59) / 60
				dur = claude_self_schedule_duration_label(mins * 60, context.temp_allocator)
				next_change := th.wakeup_at - (mins - 1) * 60
				if next_change > now do idle_label_changes_at(next_change)
			}
			pat := tr(loc, .Fam_Scheduled_Wakeup_In)
			if i := strings.index(pat, "%s"); i >= 0 {
				if i > 0 do append(&out, Fam_Seg{text = pat[:i]})
				append(&out, Fam_Seg{text = dur, bright = true})
				if i + 2 < len(pat) do append(&out, Fam_Seg{text = pat[i + 2:]})
			} else {
				append(&out, Fam_Seg{text = pat})
			}
		} else {
			append(&out, Fam_Seg{text = tr(loc, .Fam_Scheduled_Wakeup)})
		}
		if th.cron_count > 0 {
			cron_s := th.cron_count == 1 ? tr(loc, .Fam_Scheduled_Cron_One) : fam_fmt_n(tr(loc, .Fam_Scheduled_Cron_Many), th.cron_count)
			append(&out, Fam_Seg{text = strings.concatenate({" · ", cron_s}, context.temp_allocator)})
		}
	} else if th.cron_count > 0 {
		cron_s := th.cron_count == 1 ? tr(loc, .Fam_Scheduled_Cron_One) : fam_fmt_n(tr(loc, .Fam_Scheduled_Cron_Many), th.cron_count)
		append(&out, Fam_Seg{text = cron_s})
	}
	return out[:]
}

// ── Daemon upgrade handoff (daemon_handoff.odin) ─────────────────────────────

@(private = "file")
claude_ss_write_wakeup :: proc(sb: ^strings.Builder, w: Claude_Wakeup) {
	fmt.sbprintf(sb, `{{"active":%v,"has_due":%v,"due_ms":%d,"delay_s":%d}}`, w.active, w.has_due, w.due_ms, w.delay_s)
}

@(private = "file")
claude_ss_read_wakeup :: proc(o: json.Object) -> Claude_Wakeup {
	return Claude_Wakeup{
		active  = json_obj_bool(o, "active", false),
		has_due = json_obj_bool(o, "has_due", false),
		due_ms  = json_obj_i64(o, "due_ms", 0),
		delay_s = json_obj_i64(o, "delay_s", 0),
	}
}

claude_self_schedule_handoff_write :: proc(sb: ^strings.Builder, s: ^Claude_Self_Schedule, woke: bool) {
	if claude_self_schedule_empty(s) && !woke do return
	strings.write_string(sb, `,"self_sched":{"wakeup":`)
	claude_ss_write_wakeup(sb, s.wakeup)
	if woke do strings.write_string(sb, `,"woke":true`)
	if s.has_wakeup_call {
		strings.write_string(sb, `,"wakeup_call":{"id":`)
		json_write_str(sb, s.wakeup_call_id)
		strings.write_string(sb, `,"before":`)
		claude_ss_write_wakeup(sb, s.wakeup_before)
		strings.write_byte(sb, '}')
	}
	write_str_arr :: proc(sb: ^strings.Builder, key: string, arr: []string) {
		if len(arr) == 0 do return
		fmt.sbprintf(sb, `,"%s":[`, key)
		for it, i in arr {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, it)
		}
		strings.write_byte(sb, ']')
	}
	write_str_arr(sb, "cron_calls", s.cron_calls[:])
	if len(s.delete_call_ids) > 0 {
		strings.write_string(sb, `,"delete_calls":[`)
		for did, i in s.delete_call_ids {
			if i > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, `{"id":`)
			json_write_str(sb, did)
			strings.write_string(sb, `,"cron":`)
			json_write_str(sb, i < len(s.delete_call_targets) ? s.delete_call_targets[i] : "")
			strings.write_byte(sb, '}')
		}
		strings.write_byte(sb, ']')
	}
	write_str_arr(sb, "crons", s.crons[:])
	write_str_arr(sb, "deleted", s.deleted[:])
	strings.write_byte(sb, '}')
}

claude_self_schedule_handoff_read :: proc(live_obj: json.Object, s: ^Claude_Self_Schedule) -> (woke: bool) {
	so, ok := live_obj["self_sched"].(json.Object)
	if !ok do return false
	woke = json_obj_bool(so, "woke", false)
	if wo, wok := so["wakeup"].(json.Object); wok {
		s.wakeup = claude_ss_read_wakeup(wo)
	}
	if wco, wcok := so["wakeup_call"].(json.Object); wcok {
		s.has_wakeup_call = true
		s.wakeup_call_id = strings.clone(json_obj_str(wco, "id", ""))
		if bo, bok := wco["before"].(json.Object); bok {
			s.wakeup_before = claude_ss_read_wakeup(bo)
		}
	}
	read_str_arr :: proc(so: json.Object, key: string, dst: ^[dynamic]string) {
		if arr, aok := so[key].(json.Array); aok {
			for v in arr do if str, sok := v.(json.String); sok do append(dst, strings.clone(str))
		}
	}
	read_str_arr(so, "cron_calls", &s.cron_calls)
	if darr, dok := so["delete_calls"].(json.Array); dok {
		for v in darr {
			do_obj := v.(json.Object) or_continue
			id := json_obj_str(do_obj, "id", "")
			cron := json_obj_str(do_obj, "cron", "")
			if len(id) > 0 && len(cron) > 0 {
				append(&s.delete_call_ids, strings.clone(id))
				append(&s.delete_call_targets, strings.clone(cron))
			}
		}
	}
	read_str_arr(so, "crons", &s.crons)
	read_str_arr(so, "deleted", &s.deleted)
	return woke
}
