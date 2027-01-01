package diri

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:strings"

// ── Subagents in GUI chats ───────────────────────────────────────────────────
//
// Claude's Agent (formerly Task) tool launches subagents. In `claude -p --output-format
// stream-json` every frame a subagent produces carries `parent_tool_use_id` = the launching
// Agent call's id; the main thread's frames carry null. Lifecycle comes as system frames
// (`task_started`, `task_progress`, `task_notification` with status + report) and the
// Agent call's `tool_result` (`tool_use_result.status`, `totalDurationMs`, the report).
// Background launches (`run_in_background`) answer `status: async_launched` at once and
// settle later through `task_notification`.
//
// Diri keeps each subagent as its own row directly under the turn, like the Claude Code TUI's agent list.
//
// Storage: the daemon records subagent facts as tagged entries in the message's existing
// `steps` list, so they reach the client through the existing `step` / `replace_step`
// events and persist in state.json with no protocol or schema change:
//
//   \x1eS\x1f id \x1f started_unix \x1f bg(0|1) \x1f type \x1f description   launch
//   \x1eC\x1f parent_id \x1f tool_id \x1f label                              subagent tool call
//   \x1eT\x1f parent_id \x1f text|thinking \x1f text                        what it wrote on its way
//   \x1eR\x1f id \x1f done|failed|stopped \x1f duration_ms \x1f report       result
//
// (`tool_id` is only set for a nested Agent call, so its own children can be attributed to
// the top-level row.) Plain steps are the parent's own and render in the steps list as before.

SUB_LEAD :: u8(0x1e)
SUB_SEP :: u8(0x1f)

subagent_record_kind :: proc(s: string) -> u8 {
	if len(s) < 3 || s[0] != SUB_LEAD || s[2] != SUB_SEP do return 0
	return s[1]
}

// Splits a record's fields (after the "\x1eK\x1f" head) into `out`; the last field takes the rest.
subagent_fields :: proc(s: string, out: []string) -> int {
	if len(s) < 3 || len(out) == 0 do return 0
	rest := s[3:]
	n := 0
	for n < len(out) - 1 {
		i := strings.index_byte(rest, SUB_SEP)
		if i < 0 do break
		out[n] = rest[:i]
		n += 1
		rest = rest[i + 1:]
	}
	out[n] = rest
	return n + 1
}

subagent_make_record :: proc(kind: u8, fields: []string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_byte(&sb, SUB_LEAD)
	strings.write_byte(&sb, kind)
	for f in fields {
		strings.write_byte(&sb, SUB_SEP)
		strings.write_string(&sb, f)
	}
	return strings.to_string(sb)
}

subagent_steps_have_records :: proc(steps: []string) -> bool {
	for s in steps do if subagent_record_kind(s) != 0 do return true
	return false
}

// ── Stream parsing (called from parse_provider_stream_line, Claude only) ─────

// Main-thread Agent/Task call -> launch record (started stays "0"; the daemon stamps it).
subagent_launch_label :: proc(name, id: string, input: json.Object, has_input: bool, plain: string, allocator := context.temp_allocator) -> string {
	if name != "Agent" && name != "Task" do return plain
	desc, typ := "", ""
	bg := false
	if has_input {
		desc = sub_one_line(json_obj_str(input, "description", ""))
		typ = json_obj_str(input, "subagent_type", "")
		bg = json_obj_bool(input, "run_in_background", false)
	}
	return subagent_make_record('S', {id, "0", bg ? "1" : "0", typ, desc}, allocator)
}

// Handles the frames that belong to subagents. Returns true when the line is fully handled
// (the caller must not treat it as main-thread text or steps).
subagent_route_claude :: proc(obj: json.Object, ev: ^Stream_Event, allocator: mem.Allocator) -> bool {
	typ := json_obj_str(obj, "type", "")
	if ptu := json_obj_str(obj, "parent_tool_use_id", ""); len(ptu) > 0 {
		ev.subagent_only = true
		if typ != "assistant" do return true
		carr := sub_message_content(obj)
		for item in carr {
			cobj, is_co := item.(json.Object)
			if !is_co do continue
			switch json_obj_str(cobj, "type", "") {
			case "tool_use":
			case "text", "thinking": // with --forward-subagent-text (claude_cli.odin)
				kind := json_obj_str(cobj, "type", "")
				said := strings.trim_space(json_obj_str(cobj, kind, "")) // Claude often leaves its thinking empty
				if len(said) == 0 || ev.tool_use_count >= len(ev.tool_uses) do continue
				ev.tool_uses[ev.tool_use_count] = Stream_Tool_Use{label = subagent_make_record('T', {ptu, kind, sub_clip(said, SUB_TEXT_MAX)}, allocator)}
				ev.tool_use_count += 1
				continue
			case:
				continue
			}
			name := json_obj_str(cobj, "name", "")
			if name == "SubagentHandback" do continue // its report arrives with the result
			if claude_tool_acts(name) do ev.tool_acts = true
			in_obj: json.Object
			has_in := false
			if iv, ok := cobj["input"]; ok {
				if io, is_io := iv.(json.Object); is_io {
					in_obj = io
					has_in = true
				}
			}
			lbl := format_claude_tool_step(name, in_obj, has_in, allocator)
			if len(lbl) == 0 || ev.tool_use_count >= len(ev.tool_uses) do continue
			nested := (name == "Agent" || name == "Task") ? json_obj_str(cobj, "id", "") : ""
			ev.tool_uses[ev.tool_use_count] = Stream_Tool_Use{
				label = subagent_make_record('C', {ptu, nested, lbl}, allocator),
				meta  = claude_tool_step_meta(name, in_obj, has_in),
			}
			ev.tool_use_count += 1
		}
		ev.has_tool_use = ev.tool_use_count > 0
		return true
	}

	switch typ {
	case "system":
		if json_obj_str(obj, "subtype", "") != "task_notification" do return false
		ev.subagent_only = true
		tid := json_obj_str(obj, "tool_use_id", "")
		if len(tid) == 0 do return true
		status := "done"
		switch json_obj_str(obj, "status", "") {
		case "failed": status = "failed"
		case "stopped", "killed", "cancelled": status = "stopped"
		}
		dur: i64 = 0
		if uv, ok := obj["usage"]; ok {
			if uo, is_uo := uv.(json.Object); is_uo do dur = json_obj_i64(uo, "duration_ms", 0)
		}
		report := ""
		if hv, ok := obj["handback_report"]; ok {
			if ho, is_ho := hv.(json.Object); is_ho do report = json_obj_str(ho, "text", "")
		}
		if len(report) == 0 do report = json_obj_str(obj, "summary", "")
		ev.subagent_result = subagent_make_record('R', {tid, status, fmt.tprintf("%d", dur), strings.trim_space(report)}, allocator)
		return true

	case "user":
		carr := sub_message_content(obj)
		res: json.Object
		found := false
		for item in carr {
			if cobj, is_co := item.(json.Object); is_co && json_obj_str(cobj, "type", "") == "tool_result" {
				res = cobj
				found = true
				break
			}
		}
		if !found do return false
		tid := json_obj_str(res, "tool_use_id", "")
		is_err := json_obj_bool(res, "is_error", false)
		if len(tid) == 0 do return false
		tur_v, has_tur := obj["tool_use_result"]
		tur, tur_is_obj := tur_v.(json.Object)
		if has_tur && tur_is_obj && len(json_obj_str(tur, "agentId", "")) > 0 {
			st := json_obj_str(tur, "status", "")
			if st == "async_launched" {
				ev.subagent_only = true
				return true // a background launch; its result comes with task_notification
			}
			report := ""
			if hv, ok := tur["handbackReport"]; ok {
				if ho, is_ho := hv.(json.Object); is_ho do report = json_obj_str(ho, "text", "")
			}
			if len(report) == 0 {
				if cv, ok := tur["content"]; ok do report = sub_json_text(cv, allocator)
			}
			if len(report) == 0 {
				if cv, ok := res["content"]; ok do report = sub_strip_agent_trailer(sub_json_text(cv, allocator))
			}
			status := (is_err || st == "failed") ? "failed" : "done"
			dur := json_obj_i64(tur, "totalDurationMs", 0)
			ev.subagent_only = true
			ev.subagent_result = subagent_make_record('R', {tid, status, fmt.tprintf("%d", dur), strings.trim_space(report)}, allocator)
			return true
		}
		if is_err {
			// A failed call. Only kept when it answers an Agent launch (the daemon checks).
			// Return false so `parse_provider_stream_line` also records the normal tool_result.
			txt := ""
			if cv, ok := res["content"]; ok do txt = sub_json_text(cv, allocator)
			ev.subagent_result = subagent_make_record('R', {tid, "failed", "0", strings.trim_space(txt)}, allocator)
			return false
		}
	}
	return false
}

@(private = "file")
sub_message_content :: proc(obj: json.Object) -> json.Array {
	if mv, ok := obj["message"]; ok {
		if mo, is_mo := mv.(json.Object); is_mo {
			if cv, has := mo["content"]; has {
				if ca, is_ca := cv.(json.Array); is_ca do return ca
			}
		}
	}
	return nil
}

// Text of a tool_result `content`: a string, or an array of {type:"text", text}.
@(private = "file")
sub_json_text :: proc(v: json.Value, allocator: mem.Allocator) -> string {
	#partial switch x in v {
	case json.String:
		return x
	case json.Array:
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		for it in x {
			if o, is_o := it.(json.Object); is_o && json_obj_str(o, "type", "") == "text" {
				if strings.builder_len(sb) > 0 do strings.write_string(&sb, "\n\n")
				strings.write_string(&sb, json_obj_str(o, "text", ""))
			}
		}
		return strings.to_string(sb)
	}
	return ""
}

// The Agent tool_result text ends with "agentId: … <usage>…</usage>" bookkeeping for the model.
@(private = "file")
sub_strip_agent_trailer :: proc(s: string) -> string {
	if i := strings.index(s, "\nagentId: "); i >= 0 do return s[:i]
	if strings.has_prefix(s, "agentId: ") do return ""
	return s
}

SUB_TEXT_MAX :: 4000 // bytes kept of one message; a report is kept whole

// Cut between letters.
@(private = "file")
sub_clip :: proc(s: string, most: int) -> string {
	if len(s) <= most do return s
	n := most
	for n > 0 && s[n] & 0xC0 == 0x80 do n -= 1
	return s[:n]
}

@(private = "file")
sub_one_line :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if nl := strings.index_byte(t, '\n'); nl >= 0 do t = strings.trim_space(t[:nl])
	return t
}

// ── Daemon side ──────────────────────────────────────────────────────────────

// A launch record keeps its first start time when it is upgraded in place; a new one is
// stamped with `now`. Non-launch labels pass through.
subagent_keep_stamp :: proc(label, old: string, now: i64) -> string {
	if subagent_record_kind(label) != 'S' do return label
	f: [5]string
	if subagent_fields(label, f[:]) != 5 || f[1] != "0" do return label
	started := now
	if subagent_record_kind(old) == 'S' {
		of: [5]string
		if subagent_fields(old, of[:]) == 5 && of[1] != "0" {
			return subagent_make_record('S', {f[0], of[1], f[2], f[3], f[4]})
		}
	}
	return subagent_make_record('S', {f[0], fmt.tprintf("%d", started), f[2], f[3], f[4]})
}

// Where a result record goes: the index of the agent's earlier result (replace it), or -1
// to append. ok = false when no launch with that id exists in `steps` (not an agent call).
subagent_result_slot :: proc(steps: []string, rec: string) -> (idx: int, ok: bool) {
	rf: [4]string
	if subagent_record_kind(rec) != 'R' || subagent_fields(rec, rf[:]) < 1 do return -1, false
	id := rf[0]
	idx = -1
	for s, i in steps {
		k := subagent_record_kind(s)
		if k != 'S' && k != 'R' do continue
		f: [2]string
		if subagent_fields(s, f[:]) < 1 || f[0] != id do continue
		if k == 'S' do ok = true
		else do idx = i
	}
	return
}

// The message a subagent's record belongs to: the one that started it. -1 = not a subagent's record,
// or its start is not in this chat.
subagent_home :: proc(th: ^Store_Thread, rec: string) -> int {
	kind := subagent_record_kind(rec)
	if kind != 'C' && kind != 'R' && kind != 'T' do return -1
	f: [2]string
	if subagent_fields(rec, f[:]) < 1 do return -1
	#reverse for &m, i in th.messages {
		for s in m.steps {
			k := subagent_record_kind(s)
			if k != 'S' && k != 'C' do continue
			sf: [3]string
			n := subagent_fields(s, sf[:])
			if (k == 'S' && n > 0 && sf[0] == f[0]) || (k == 'C' && n == 3 && sf[1] == f[0]) do return i // started by a subagent
		}
	}
	return -1
}

daemon_apply_subagent_result :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, rec: string) {
	at := subagent_home(th, rec)
	if at < 0 do return
	msg := &th.messages[at]
	ri, ok := subagent_result_slot(msg.steps[:], rec)
	if !ok do return
	if ri >= 0 {
		if msg.steps[ri] == rec do return
		delete(msg.steps[ri])
		msg.steps[ri] = strings.clone(rec)
		daemon_broadcast_replace_step(d, th.id, at, ri, rec)
		return
	}
	append(&msg.steps, strings.clone(rec))
	daemon_broadcast_step(d, th.id, at, rec)
}

// Plain text for views that print steps (TUI, MCP). "" = skip the entry.
subagent_step_plain :: proc(s: string, allocator := context.temp_allocator) -> string {
	switch subagent_record_kind(s) {
	case 0:
		return s
	case 'S':
		f: [5]string
		if subagent_fields(s, f[:]) != 5 do return ""
		return fmt.aprintf("Subagent: %s", len(f[4]) > 0 ? f[4] : (len(f[3]) > 0 ? f[3] : "task"), allocator = allocator)
	case 'R':
		f: [4]string
		if subagent_fields(s, f[:]) != 4 do return ""
		sbuf: [160]u8
		line := subagent_summary_line(f[3], sbuf[:])
		word := f[1] == "done" ? "Subagent finished" : (f[1] == "failed" ? "Subagent failed" : "Subagent stopped")
		if len(line) == 0 do return strings.clone(word, allocator)
		return fmt.aprintf("%s: %s", word, line, allocator = allocator)
	}
	return ""
}

// ── Reducer ──────────────────────────────────────────────────────────────────

Subagent_Status :: enum u8 {
	Running,
	Done,
	Failed,
	Stopped, // no result and the run is over (stopped by the user, or the CLI exited)
}

Subagent_Row :: struct {
	id, typ, desc: string, // slices into the message's steps
	started:       i64,
	bg:            bool,
	status:        Subagent_Status,
	duration_ms:   i64,
	report:        string, // slice
	summary:       [160]u8, // one-line result, markdown stripped
	summary_len:   int,
	children:      [dynamic]string, // tool-call labels (slices)
	notes:         [dynamic]Subagent_Note, // what it wrote between them
	expanded:      bool,
}

Subagent_Note :: struct {
	text:     string, // slice
	thinking: bool,
	at:       int, // before children[at]
}

Subagent_Alias :: struct {
	id:  string,
	row: int,
}

// Per message: the reduced view (rebuilt when its steps change) and UI state.
Subagent_Msg :: struct {
	fp:            u64,
	built:         bool,
	rev:           u32, // bumps on every height-changing UI toggle
	parent:        [dynamic]string,
	parent_src:    [dynamic]int, // each parent step's index in the message's steps
	rows:          [dynamic]Subagent_Row,
	alias:         [dynamic]Subagent_Alias,
	// Steps list follow (stick-to-bottom) state, see steps_list_follow.
	follow_init:   bool,
	stuck:         bool,
	written_y:     f32,
	prev_max:      f32,
	steps_sa:      Scroll_Area,
	// Work log (work_log.odin): open groups by first step, open tool drawers by step, and sweep.
	open_groups:   [dynamic]int,
	open_steps:    [dynamic]int,
	live_n:        int,
	live_t:        f64,
}

subagent_msg_destroy :: proc(sm: ^Subagent_Msg) {
	for &r in sm.rows {
		delete(r.children)
		delete(r.notes)
	}
	delete(sm.rows)
	delete(sm.parent)
	delete(sm.parent_src)
	delete(sm.alias)
	delete(sm.open_groups)
	delete(sm.open_steps)
}

subagent_find_row :: proc(sm: ^Subagent_Msg, id: string) -> int {
	for &r, i in sm.rows do if r.id == id do return i
	for a in sm.alias do if a.id == id do return a.row
	return -1
}

// Rebuilds rows + parent steps from `steps`. Keeps each row's expanded state by id.
subagent_reduce :: proc(sm: ^Subagent_Msg, steps: []string) {
	keep: [64]string
	keep_n := 0
	for &r in sm.rows {
		if r.expanded && keep_n < len(keep) {
			keep[keep_n] = r.id
			keep_n += 1
		}
		delete(r.children)
		delete(r.notes)
	}
	clear(&sm.rows)
	clear(&sm.parent)
	clear(&sm.parent_src)
	clear(&sm.alias)

	for s, si in steps {
		switch subagent_record_kind(s) {
		case 0:
			append(&sm.parent, s)
			append(&sm.parent_src, si)
		case 'S':
			f: [5]string
			if subagent_fields(s, f[:]) != 5 || subagent_find_row(sm, f[0]) >= 0 do continue
			row := Subagent_Row{id = f[0], bg = f[2] == "1", typ = f[3], desc = f[4]}
			row.started = sub_parse_i64(f[1])
			for k in 0 ..< keep_n do if keep[k] == row.id do row.expanded = true
			append(&sm.rows, row)
		case 'C':
			f: [3]string
			if subagent_fields(s, f[:]) != 3 do continue
			ri := subagent_find_row(sm, f[0])
			if ri < 0 do continue
			append(&sm.rows[ri].children, f[2])
			if len(f[1]) > 0 do append(&sm.alias, Subagent_Alias{f[1], ri})
		case 'T':
			f: [3]string
			if subagent_fields(s, f[:]) != 3 do continue
			ri := subagent_find_row(sm, f[0])
			if ri < 0 do continue
			r := &sm.rows[ri]
			append(&r.notes, Subagent_Note{f[2], f[1] == "thinking", len(r.children)})
		case 'R':
			f: [4]string
			if subagent_fields(s, f[:]) != 4 do continue
			ri := subagent_find_row(sm, f[0])
			if ri < 0 do continue
			r := &sm.rows[ri]
			// Only top-level results settle a row; a nested agent's result is one of its steps.
			if r.id != f[0] do continue
			switch f[1] {
			case "done":   r.status = .Done
			case "failed": r.status = .Failed
			case:          r.status = .Stopped
			}
			r.duration_ms = sub_parse_i64(f[2])
			r.report = f[3]
			r.summary_len = len(subagent_summary_line(r.report, r.summary[:]))
		}
	}
	for &r in sm.rows do subagent_drop_report_note(&r)
	sm.built = true
}

// The last thing it wrote is its report: that is shown once, as the report.
@(private = "file")
subagent_drop_report_note :: proc(r: ^Subagent_Row) {
	if len(r.report) == 0 do return
	#reverse for n, i in r.notes {
		if n.thinking do continue
		if n.text == r.report || (len(n.text) > SUB_TEXT_MAX - 4 && strings.has_prefix(r.report, n.text)) do ordered_remove(&r.notes, i)
		return
	}
}

// What a row shows: a row still running after its run ended has stopped.
subagent_display_status :: proc(r: ^Subagent_Row, live: bool) -> Subagent_Status {
	if r.status == .Running && !live do return .Stopped
	return r.status
}

// First meaningful line of a report, without markdown markers. Written into `buf`.
subagent_summary_line :: proc(report: string, buf: []u8) -> string {
	// Prefer the first prose line; a heading only when the report has nothing else.
	rest := report
	line, heading := "", ""
	for l in strings.split_lines_iterator(&rest) {
		t := strings.trim_space(l)
		is_heading := strings.has_prefix(t, "#")
		t = strings.trim_left(t, "#>*-+ ")
		if len(t) == 0 || strings.has_prefix(t, "```") || t == "---" do continue
		if is_heading {
			if len(heading) == 0 do heading = t
			continue
		}
		line = t
		break
	}
	if len(line) == 0 do line = heading
	n := 0
	for i := 0; i < len(line) && n < len(buf); i += 1 {
		c := line[i]
		if c == '`' || c == '*' do continue
		buf[n] = c
		n += 1
	}
	for n > 0 && n < len(line) && (buf[n - 1] & 0xC0) == 0x80 && n == len(buf) do n -= 1 // never split a rune
	return string(buf[:n])
}

@(private = "file")
sub_parse_i64 :: proc(s: string) -> i64 {
	v: i64 = 0
	for c in transmute([]u8)s {
		if c < '0' || c > '9' do return v
		v = v * 10 + i64(c - '0')
	}
	return v
}

// Present-tense activity of the parent while its newest step is a subagent record.
subagent_activity :: proc(steps: []string, loc: Locale, buf: []u8) -> (Activity_Kind, string) {
	running := 0
	last_desc := ""
	for s, i in steps {
		if subagent_record_kind(s) != 'S' do continue
		f: [5]string
		if subagent_fields(s, f[:]) != 5 do continue
		settled := false
		for t in steps[i:] {
			if subagent_record_kind(t) != 'R' do continue
			rf: [2]string
			if subagent_fields(t, rf[:]) >= 1 && rf[0] == f[0] {
				settled = true
				break
			}
		}
		if settled do continue
		running += 1
		last_desc = len(f[4]) > 0 ? f[4] : f[3]
	}
	if running == 1 && len(last_desc) > 0 do return .Tool, fmt.bprintf(buf, "%s", last_desc)
	if running > 1 do return .Tool, fmt.bprintf(buf, "Running %d subagents", running)
	return .Thinking, tr(loc, .Activity_Thinking)
}

// ── Cache ────────────────────────────────────────────────────────────────────

Subagent_Hit :: struct {
	r:   Rect,
	key: u64,
	row: int,
}

Subagents_UI :: struct {
	msgs:         map[u64]^Subagent_Msg,
	hits:         [64]Subagent_Hit,
	hit_count:    int,
	last_elapsed: f64,
	dt:           f32,
}

g_subagents: Subagents_UI

subagent_msg_key :: proc(thread_id: string, mi: int) -> u64 {
	return hash.fnv64a(transmute([]u8)thread_id) ~ (u64(mi + 1) * 0x9E3779B97F4A7C15)
}

// One reply's reduced view and UI state; nil when absent and `create` is false.
sub_slot :: proc(key: u64, create: bool) -> ^Subagent_Msg {
	if sm, ok := g_subagents.msgs[key]; ok do return sm
	if !create do return nil
	if g_subagents.msgs == nil do g_subagents.msgs = make(map[u64]^Subagent_Msg)
	sm := new(Subagent_Msg)
	g_subagents.msgs[key] = sm
	return sm
}

// Identity of the steps list: any append or in-place replace (a fresh clone) changes it.
@(private = "file")
sub_steps_fp :: proc(steps: []string) -> (fp: u64, has: bool) {
	h: u64 = 0xcbf29ce484222325
	for s in steps {
		h = (h ~ u64(uintptr(raw_data(s)))) * 0x100000001b3
		h = (h ~ u64(len(s))) * 0x100000001b3
		if !has && subagent_record_kind(s) != 0 do has = true
	}
	return h ~ u64(len(steps)), has
}

// The reduced view of a message, or nil when it has no subagent records. Rebuilds on change.
subagents_for :: proc(m: ^Store_Message, thread_id: string, mi: int) -> ^Subagent_Msg {
	if m == nil || m.from_user || len(m.steps) == 0 do return nil
	fp, has := sub_steps_fp(m.steps[:])
	if !has do return nil
	sm := sub_slot(subagent_msg_key(thread_id, mi), true)
	if !sm.built || sm.fp != fp {
		subagent_reduce(sm, m.steps[:])
		sm.fp = fp
	}
	return sm
}

// The parent's own steps (subagent records removed).
subagents_parent_steps :: proc(m: ^Store_Message, thread_id: string, mi: int) -> []string {
	sm := subagents_for(m, thread_id, mi)
	if sm == nil do return m.steps[:]
	return sm.parent[:]
}

// The parent's own steps with their kinds lined up (work_log.odin).
subagents_parent_steps_meta :: proc(m: ^Store_Message, thread_id: string, mi: int) -> (steps: []string, metas: []Step_Meta) {
	sm := subagents_for(m, thread_id, mi)
	if sm == nil do return m.steps[:], m.step_meta[:]
	if len(m.step_meta) == 0 do return sm.parent[:], nil
	out := make([]Step_Meta, len(sm.parent), context.temp_allocator)
	for src, i in sm.parent_src do if src < len(m.step_meta) do out[i] = m.step_meta[src]
	return sm.parent[:], out
}

// Mixes the message's UI revision (expanded rows) into a chat height cache key.
subagents_height_key :: proc(key: u64, thread_id: string, mi: int) -> u64 {
	sm := sub_slot(subagent_msg_key(thread_id, mi), false)
	if sm == nil do return key
	return ((key ~ u64(sm.rev)) * 0x100000001b3) | 1
}

subagents_frame_begin :: proc() {
	g_subagents.hit_count = 0
	g_work_log_hit_count = 0 // work_log.odin
	tool_drawer_reset_hits() // tool_inspector.odin
	now := g_app.elapsed_sec
	g_subagents.dt = f32(clamp(now - g_subagents.last_elapsed, 0, 0.05))
	g_subagents.last_elapsed = now
}

subagents_handle_click :: proc(x, y: f32) -> bool {
	for i in 0 ..< g_subagents.hit_count {
		h := g_subagents.hits[i]
		if !rect_contains(h.r, x, y) do continue
		sm := sub_slot(h.key, false)
		if sm == nil || h.row < 0 || h.row >= len(sm.rows) do return false
		sm.rows[h.row].expanded = !sm.rows[h.row].expanded
		sm.rev += 1
		return true
	}
	return false
}

// ── Steps list follow ────────────────────────────────────────────────────────

// Keeps an expanded steps list pinned to its newest row while it sits at the bottom: a live
// list starts pinned, scrolling up unpins it, scrolling back to the bottom pins it again.
// Returns the list's scroll area for the shared overlay scrollbar.
steps_list_follow :: proc(m: ^Store_Message, thread_id: string, mi: int, content_h: f32, live: bool) -> ^Scroll_Area {
	sm := sub_slot(subagent_msg_key(thread_id, mi), true)
	vis_h := min(content_h, WL_MAX_LIST_H)
	max_s := max(0, content_h - vis_h)
	steps_follow_update(sm, &m.steps_scroll_y, max_s, live)
	sm.steps_sa.content_h = content_h
	if abs(sm.steps_sa.offset - m.steps_scroll_y) > 0.1 {
		if sm.stuck do sm.steps_sa.last_offset = m.steps_scroll_y // following is not a user scroll
		sm.steps_sa.offset = m.steps_scroll_y
	}
	return &sm.steps_sa
}

steps_follow_update :: proc(sm: ^Subagent_Msg, scroll_y: ^f32, max_s: f32, live: bool) {
	if !sm.follow_init {
		sm.follow_init = true
		sm.stuck = live
		sm.written_y = scroll_y^
		sm.prev_max = max_s
	}
	if abs(scroll_y^ - sm.written_y) > 0.1 {
		// The wheel moved it: pinned again only once it is back at the bottom.
		sm.stuck = scroll_y^ >= sm.prev_max - 1.0
	}
	if sm.stuck do scroll_y^ = max_s
	scroll_y^ = clamp(scroll_y^, 0, max_s)
	sm.written_y = scroll_y^
	sm.prev_max = max_s
}

// ── Layout + draw ────────────────────────────────────────────────────────────


// Draws (dl != nil) or measures (dl == nil) the sentences a reply keeps for the sessions it opened
// and the subagents it sent (family.odin). Returns their height, 0 when there are none.
subagents_draw :: proc(
	dl: ^Draw_List,
	m: ^Store_Message,
	thread_id: string,
	mi: int,
	x, y, w: f32,
	live: bool,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	provider: Agent_Provider = .Claude,
) -> (h: f32, animating: bool) {
	return fam_sent_rows(dl, m, thread_id, mi, x, y, w, live, th, mx, my, blocked), false
}

sub_error_color :: proc(th: ^Theme) -> Color {
	return th.dark ? rgba_hex(0xF87171) : skin_panel_tone(th, rgba_hex(0xDC2626)) // skin_blades.odin
}

SUB_TITLE_MAX :: 60 // a longer description is the start of a prompt

// Gemini and Codex give no short description, so theirs is the prompt. A role of several words
// ("Large Feature PR Reviewer") was written for this task and names it better.
subagent_title :: proc(r: ^Subagent_Row) -> string {
	if len(r.desc) > SUB_TITLE_MAX && strings.contains(strings.trim_space(r.typ), " ") do return r.typ
	if len(r.desc) > 0 do return r.desc
	if len(r.typ) > 0 do return r.typ
	return tr(g_app.locale, .Sub_Untitled)
}

// The muted line beside the title: what it is doing now, or how it ended.
subagent_detail :: proc(r: ^Subagent_Row, st: Subagent_Status, buf: []u8) -> string {
	switch st {
	case .Running:
		if len(r.notes) > 0 && r.notes[len(r.notes) - 1].at == len(r.children) { // the newest thing is what it wrote
			if n := r.notes[len(r.notes) - 1]; !n.thinking do return subagent_summary_line(n.text, buf)
			return tr(g_app.locale, .Activity_Thinking)
		}
		if len(r.children) == 0 do return tr(g_app.locale, .Activity_Thinking)
		_, lbl := activity_from_steps(.Claude, r.children[:], g_app.locale, buf)
		return lbl
	case .Done, .Failed:
		if r.summary_len > 0 do return string(r.summary[:r.summary_len])
		return st == .Failed ? tr(g_app.locale, .Sub_Failed) : ""
	case .Stopped:
		if r.summary_len > 0 do return string(r.summary[:r.summary_len])
		return tr(g_app.locale, .Sub_No_Result)
	}
	return ""
}

// "42s", "1m 12s", "1h 4m".
subagent_format_secs :: proc(secs: i64, buf: []u8) -> string {
	if secs < 60 do return fmt.bprintf(buf, "%ds", secs)
	m := secs / 60
	s := secs % 60
	if m < 60 {
		if s == 0 do return fmt.bprintf(buf, "%dm", m)
		return fmt.bprintf(buf, "%dm %ds", m, s)
	}
	return fmt.bprintf(buf, "%dh %dm", m / 60, m % 60)
}

// Measure-only height of a message's subagent rows (0 when it launched none).
subagents_height :: proc(m: ^Store_Message, thread_id: string, mi: int, x, y, w: f32, live: bool, th: ^Theme) -> f32 {
	h, _ := subagents_draw(nil, m, thread_id, mi, x, y, w, live, th, 0, 0, true)
	return h
}
