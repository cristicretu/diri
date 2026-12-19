package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

// ── What the agent is typing right now ───────────────────────────────────────
//
// Claude streams a tool call's arguments as pieces of JSON (`input_json_delta`) and its reasoning as
// `thinking_delta`. The whole call only arrives once it is written, so without these a 200-line file
// looks like half a minute of nothing. The daemon reads the unfinished JSON and sends what is there as
// an ordinary `tool_detail`, at most ten times a second; the finished call then replaces it.

TURN_TYPING_MAX     :: 64 * 1024
TURN_TYPING_STEP_MS :: 100

Turn_Typing :: struct {
	kind:    Step_Kind, // .Edit or .Thinking; Unknown = nothing being typed
	write:   bool, // Write: one text, not old and new
	step:    int,
	buf:     [dynamic]u8,
	sent_ms: i64,
	sent_n:  int,
	named:   bool, // the step already says which file
}

// The value of `key` in unfinished JSON: what has arrived of it, unescaped, and whether it is complete.
// A quote inside a string is escaped, so `"key"` can only be the key itself.
json_partial_str :: proc(buf, key: string, allocator := context.temp_allocator) -> (val: string, done, found: bool) {
	pat := fmt.tprintf(`"%s"`, key)
	i := strings.index(buf, pat)
	if i < 0 do return
	i += len(pat)
	for i < len(buf) && (buf[i] == ' ' || buf[i] == ':' || buf[i] == '\n') do i += 1
	if i >= len(buf) || buf[i] != '"' do return
	i += 1
	end := i
	for end < len(buf) && buf[end] != '"' {
		if buf[end] == '\\' {
			need := end + 1 < len(buf) && buf[end + 1] == 'u' ? 6 : 2
			if end + need > len(buf) do break // half an escape
			end += need
			continue
		}
		end += 1
	}
	done = end < len(buf) && buf[end] == '"'
	raw := buf[i:end]
	if !done do for len(raw) > 0 && (raw[len(raw) - 1] & 0xC0) == 0x80 || len(raw) > 0 && raw[len(raw) - 1] >= 0xC0 do raw = raw[:len(raw) - 1] // a letter cut in two
	v, err := json.parse(transmute([]u8)fmt.tprintf(`["%s"]`, raw), allocator = allocator)
	if err != .None do return "", done, true
	arr, ok := v.(json.Array)
	if !ok || len(arr) == 0 do return "", done, true
	s, _ := arr[0].(json.String)
	return s, done, true
}

@(private = "file")
turn_typing_step_of :: proc(job: ^Daemon_Job, tool_id: string) -> int {
	for i in 0 ..< job.tool_step_count {
		ref := &job.tool_steps[i]
		if string(ref.id_buf[:ref.id_len]) == tool_id do return ref.step_idx
	}
	return -1
}

turn_typing_on_event :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, msg: ^Store_Message, ev: ^Stream_Event) {
	t := &job.typing
	if ev.block_start > 0 || ev.new_block || ev.is_done {
		t.kind = .Unknown
		clear(&t.buf)
		t.sent_ms, t.sent_n, t.named = 0, 0, false
		if ev.block_start > 0 && ev.tool_use_count > 0 {
			switch ev.input_tool {
			case "Edit", "Write":
				if si := turn_typing_step_of(job, ev.tool_uses[0].id); si >= 0 do t.kind, t.step, t.write = .Edit, si, ev.input_tool == "Write"
			}
		}
	}
	if len(ev.thinking_delta) > 0 {
		if t.kind != .Thinking {
			si := len(msg.steps)
			meta := Step_Meta{kind = .Thinking, status = .Running}
			if len(msg.text) > 0 || !msg_step_append(msg, "Thinking", meta) do return // words are showing: the thought comes whole later
			t.kind, t.step = .Thinking, si
			daemon_broadcast_step(d, th.id, job.msg_idx, "Thinking", meta)
		}
		if len(t.buf) < TURN_TYPING_MAX do append(&t.buf, ev.thinking_delta)
	} else if len(ev.input_delta) > 0 && t.kind == .Edit {
		if len(t.buf) < TURN_TYPING_MAX do append(&t.buf, ev.input_delta)
	} else {
		return
	}
	now := live_now_ms()
	if now - t.sent_ms < TURN_TYPING_STEP_MS || t.sent_n == len(t.buf) do return
	t.sent_ms, t.sent_n = now, len(t.buf)
	turn_typing_send(d, th, job, msg)
}

@(private = "file")
turn_typing_send :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, msg: ^Store_Message) {
	t := &job.typing
	if t.step < 0 || t.step >= len(msg.steps) do return
	s := string(t.buf[:])
	det := Tool_Detail{msg_idx = job.msg_idx, step_idx = t.step, kind = t.kind, status = .Running}
	if t.kind == .Thinking {
		det.tool_name, det.output = "Thinking", s
	} else {
		det.tool_name = t.write ? "Write" : "Edit"
		fp, fp_done, _ := json_partial_str(s, "file_path")
		if !fp_done do return
		det.file_path = fp
		if !t.named {
			t.named = true
			lbl := fmt.tprintf("%s %s", t.write ? "Wrote" : "Edited", short_rel_path(fp))
			delete(msg.steps[t.step])
			msg.steps[t.step] = strings.clone(lbl)
			msg_step_meta_set(msg, t.step, {kind = .Edit, status = .Running})
			daemon_broadcast_replace_step(d, th.id, job.msg_idx, t.step, lbl, {kind = .Edit, status = .Running})
		}
		det.old_text, _, _ = json_partial_str(s, "old_string")
		det.new_text, _, _ = json_partial_str(s, t.write ? "content" : "new_string")
	}
	tool_detail_upsert(th.id, det, false)
	if merged, ok := tool_detail_get(th.id, job.msg_idx, t.step); ok do daemon_broadcast_tool_detail(d, th.id, merged)
}

// The whole thought arrived: the step that was streaming it becomes it. False: there is none.
turn_thinking_done :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, msg: ^Store_Message, text: string) -> bool {
	si := -1
	#reverse for s, i in msg.steps {
		if len(msg.steps) - i > 8 do break
		m := step_meta_at(msg.steps[:], msg.step_meta[:], i)
		if m.kind == .Thinking && m.status == .Running && s == "Thinking" {
			si = i
			break
		}
	}
	if si < 0 do return false
	first := clip_step_text(text, 88)
	if len(first) == 0 do first = "Thought"
	meta := Step_Meta{kind = .Thinking, status = .Done}
	delete(msg.steps[si])
	msg.steps[si] = strings.clone(first)
	msg_step_meta_set(msg, si, meta)
	daemon_broadcast_replace_step(d, th.id, job.msg_idx, si, first, meta)
	det := Tool_Detail{msg_idx = job.msg_idx, step_idx = si, tool_name = "Thinking", kind = .Thinking, status = .Done, output = text}
	tool_detail_upsert(th.id, det, false)
	if merged, ok := tool_detail_get(th.id, job.msg_idx, si); ok do daemon_broadcast_tool_detail(d, th.id, merged)
	if job.typing.kind == .Thinking do job.typing.kind = .Unknown
	return true
}

// ── The connection to the model ──────────────────────────────────────────────
// Claude Code says when it lost the connection and how long it waits. The chat says so until something
// arrives again.

daemon_broadcast_retry :: proc(d: ^Daemon, thread_id: string, in_ms: i64) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"api_retry","thread_id":`)
	json_write_str(&sb, thread_id)
	fmt.sbprintf(&sb, `,"until_ms":%d}}`, live_now_ms() + in_ms)
	daemon_broadcast_line(d, strings.to_string(sb))
}

@(private = "file")
g_turn_retry: struct {
	tid:      [64]u8,
	tid_len:  int,
	until_ms: i64,
	gen:      int,
}

turn_retry_ingest :: proc(tid: string, until_ms: i64) {
	g_turn_retry.tid_len = copy(g_turn_retry.tid[:], tid)
	g_turn_retry.until_ms = until_ms
	g_turn_retry.gen += 1
}

// When the next try is, for the chat whose agent lost the connection; 0 = it has one. `gen` tells one
// loss from the next.
turn_retry_at :: proc(tid: string) -> (until_ms: i64, gen: int) {
	if g_turn_retry.until_ms == 0 || string(g_turn_retry.tid[:g_turn_retry.tid_len]) != tid do return 0, 0
	return g_turn_retry.until_ms, g_turn_retry.gen
}

turn_retry_over :: proc() {g_turn_retry.until_ms = 0}

// The person pressed Stop on the last turn.
turn_stopped_by_person :: proc(th: ^Store_Thread) -> bool {
	if th == nil || th.running || len(th.messages) == 0 do return false
	m := &th.messages[len(th.messages) - 1]
	return !m.from_user && m.text == TURN_STOPPED_TEXT
}

TURN_STOPPED_TEXT :: "(Stopped)"

@(test)
test_json_partial_str :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	whole := `{"file_path": "src/a.ts", "old_string": "x = \"1\"", "new_string": "x = \"2\"\n// caf\u00e9 → b"}`
	for n in 0 ..= len(whole) {
		v, done, found := json_partial_str(whole[:n], "new_string")
		want := "x = \"2\"\n// café → b"
		testing.expectf(t, strings.has_prefix(want, v), "at %d: %q", n, v)
		if n == len(whole) do testing.expect(t, done && found && v == want, "complete")
	}
	v, done, _ := json_partial_str(`{"file_path":"a","old_string":"he said \"new_string\": \"no`, "new_string")
	testing.expect(t, v == "" && !done, "a key's name inside a value is not the key")
}
