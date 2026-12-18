package diri

// Local computer-use trace, daemon side: one line per agent turn with how its time split
// between the model, tools and CLI startup, read from the agent's stream timestamps.
// diri-cua (cua/src/trace.odin) appends one line per tool call to the same day file;
// `diri-odin --cua-report` (cua_report.odin) reads both.
//
//   ~/.diri-odin/traces/cua-YYYY-MM-DD.jsonl   dir 0700, files 0600, 14 days / 50 MB
//
// Only tool names (sanitised), ids of the thread/model, counts and milliseconds are written:
// never prompts, replies, tool inputs or results. Nothing leaves the Mac and none of it is
// analytics. Cost: a substring check per stream line, a JSON parse only for lines that start
// or end a tool, and one append when the turn ends. No thread, no timer.

import "core:hash"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/posix"
import "core:time"

CUA_TRACE_KEEP_DAYS :: 14
CUA_TRACE_MAX_BYTES :: 50 * 1024 * 1024
CUA_TURN_MAX_TOOLS  :: 48

CUA_TOOL_NAMES :: [?]string{"cua_open", "cua_act", "cua_observe", "cua_find", "cua_close", "cua_list_surfaces", "cua_lease", "cua_run_task", "cua_skills", "cua_record", "check_permissions"}

Cua_Turn_Tool :: struct {
	id:       [64]u8,
	id_len:   u8,
	name:     [40]u8,
	name_len: u8,
	cua:      bool,
	open:     bool,
	start:    time.Tick,
	at_ms:    f64, // from turn start
	ms:       f64,
	think_ms: f64, // model time right before this call (0 when another tool was running)
}

// Per running job (field at the end of Daemon_Job).
Cua_Turn :: struct {
	active:       bool,
	start:        time.Tick,
	start_ms:     i64, // unix ms
	effort:       Effort_Level,
	first:        time.Tick,
	has_first:    bool,
	idle_since:   time.Tick, // last moment no tool was running (model's turn)
	inflight:     int,
	busy_since:   time.Tick,
	cua_inflight: int,
	cua_since:    time.Tick,
	tool_ms:      f64,
	cua_ms:       f64,
	think_ms:     f64, // sum of the gaps before tool calls
	n_tools:      int,
	n_cua:        int,
	tools:        [CUA_TURN_MAX_TOOLS]Cua_Turn_Tool,
	n_kept:       int,
}

cua_trace_off :: proc() -> bool {
	v := os.get_env("DIRI_CUA_TRACE", context.temp_allocator)
	return v == "0" || v == "off" || v == "false"
}

cua_trace_dir :: proc(allocator := context.temp_allocator) -> string {
	if d := os.get_env("DIRI_CUA_TRACE_DIR", context.temp_allocator); len(d) > 0 do return strings.clone(d, allocator)
	return fmt.aprintf("%s/traces", diri_data_dir(context.temp_allocator), allocator = allocator)
}

// ── Turn lifecycle (daemon.odin call sites) ──────────────────────────────────

cua_turn_begin :: proc(job: ^Daemon_Job, effort: Effort_Level) {
	now := time.tick_now()
	job.cua_turn = {}
	job.cua_turn.active = true
	job.cua_turn.start = now
	job.cua_turn.idle_since = now
	job.cua_turn.start_ms = time.to_unix_nanoseconds(time.now()) / 1_000_000
	job.cua_turn.effort = effort
}

@(private = "file")
cua_turn_name_clean :: proc(dst: []u8, s: string) -> u8 {
	n := 0
	for i in 0 ..< len(s) {
		if n >= len(dst) do break
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.' {
			dst[n] = c
			n += 1
		}
	}
	return u8(n)
}

// A cua tool's short name, or "" when the tool is not computer use.
cua_trace_tool_of :: proc(name: string) -> string {
	for t in CUA_TOOL_NAMES {
		if name == t || strings.has_suffix(name, fmt.tprintf("__%s", t)) || strings.has_suffix(name, fmt.tprintf("/%s", t)) do return t
	}
	return ""
}

cua_turn_tool_start :: proc(ct: ^Cua_Turn, id: string, name: string, at: time.Tick) {
	if !ct.active do return
	for i in 0 ..< ct.n_kept {
		tk := &ct.tools[i]
		if tk.open && string(tk.id[:tk.id_len]) == id do return // seen already (partial + full message)
	}
	cua := cua_trace_tool_of(name)
	if ct.inflight == 0 {
		gap := time.duration_milliseconds(time.tick_diff(ct.idle_since, at))
		ct.think_ms += max(0, gap)
		ct.busy_since = at
	}
	think := ct.inflight == 0 ? max(0, time.duration_milliseconds(time.tick_diff(ct.idle_since, at))) : 0
	ct.inflight += 1
	ct.n_tools += 1
	if len(cua) > 0 {
		if ct.cua_inflight == 0 do ct.cua_since = at
		ct.cua_inflight += 1
		ct.n_cua += 1
	}
	if ct.n_kept >= CUA_TURN_MAX_TOOLS {
		// Keep counting time; drop the oldest closed entry to make room.
		drop := -1
		for i in 0 ..< ct.n_kept do if !ct.tools[i].open { drop = i; break }
		if drop < 0 do return
		copy(ct.tools[drop:ct.n_kept - 1], ct.tools[drop + 1:ct.n_kept])
		ct.n_kept -= 1
	}
	tk := &ct.tools[ct.n_kept]
	ct.n_kept += 1
	tk^ = {}
	tk.id_len = cua_turn_name_clean(tk.id[:], id)
	tk.name_len = cua_turn_name_clean(tk.name[:], len(cua) > 0 ? cua : name)
	tk.cua = len(cua) > 0
	tk.open = true
	tk.start = at
	tk.at_ms = time.duration_milliseconds(time.tick_diff(ct.start, at))
	tk.think_ms = think
}

cua_turn_tool_end :: proc(ct: ^Cua_Turn, id: string, at: time.Tick) {
	if !ct.active do return
	clean: [64]u8
	n := cua_turn_name_clean(clean[:], id)
	for i in 0 ..< ct.n_kept {
		tk := &ct.tools[i]
		if !tk.open || string(tk.id[:tk.id_len]) != string(clean[:n]) do continue
		tk.open = false
		tk.ms = time.duration_milliseconds(time.tick_diff(tk.start, at))
		cua_turn_close_one(ct, tk.cua, at)
		return
	}
}

@(private = "file")
cua_turn_close_one :: proc(ct: ^Cua_Turn, cua: bool, at: time.Tick) {
	if ct.inflight > 0 {
		ct.inflight -= 1
		if ct.inflight == 0 {
			ct.tool_ms += time.duration_milliseconds(time.tick_diff(ct.busy_since, at))
			ct.idle_since = at
		}
	}
	if cua && ct.cua_inflight > 0 {
		ct.cua_inflight -= 1
		if ct.cua_inflight == 0 do ct.cua_ms += time.duration_milliseconds(time.tick_diff(ct.cua_since, at))
	}
}

// One stream line of the running turn. Cheap substring checks first; a JSON parse only when
// the line starts or finishes a tool.
cua_turn_line :: proc(job: ^Daemon_Job, line: string) {
	ct := &job.cua_turn
	if !ct.active || len(job.remote_host) > 0 do return
	now := time.tick_now()
	if !ct.has_first {
		ct.has_first = true
		ct.first = now
		ct.idle_since = now // the model's time starts when the CLI is up
	}
	acp := job.acp != nil
	cua_turn_line_at(ct, job.provider, acp, line, now)
}

cua_turn_line_at :: proc(ct: ^Cua_Turn, provider: Agent_Provider, acp: bool, line: string, now: time.Tick) {
	if acp {
		if !strings.contains(line, `"tool_call`) do return
	} else {
		switch provider {
		case .Claude:
			if !strings.contains(line, `"tool_use"`) && !strings.contains(line, `"tool_result"`) do return
		case .Codex:
			if !strings.contains(line, `"item.started"`) && !strings.contains(line, `"item.completed"`) do return
		case .Gemini, .Grok, .Acp:
			return
		}
	}
	v, err := json.parse(transmute([]u8)strings.trim_space(line), allocator = context.temp_allocator)
	if err != .None do return
	obj, ok := v.(json.Object)
	if !ok do return

	if acp {
		params, _ := obj["params"].(json.Object)
		upd, _ := params["update"].(json.Object)
		kind := json_obj_str(upd, "sessionUpdate", "")
		id := json_obj_str(upd, "toolCallId", "")
		if len(id) == 0 do return
		status := json_obj_str(upd, "status", "")
		if kind == "tool_call" {
			// ACP titles can quote commands: only a cua tool name or the ACP kind is kept.
			title := json_obj_str(upd, "title", "")
			name := ""
			for t in CUA_TOOL_NAMES do if strings.contains(title, t) { name = t; break }
			if len(name) == 0 do name = json_obj_str(upd, "kind", "tool")
			cua_turn_tool_start(ct, id, name, now)
		}
		if status == "completed" || status == "failed" do cua_turn_tool_end(ct, id, now)
		return
	}

	switch provider {
	case .Claude:
		if _, sub := obj["parent_tool_use_id"].(json.String); sub do return // a subagent's own tools
		typ := json_obj_str(obj, "type", "")
		msg, _ := obj["message"].(json.Object)
		content, _ := msg["content"].(json.Array)
		for item in content {
			c := item.(json.Object) or_continue
			ctyp := json_obj_str(c, "type", "")
			if typ == "assistant" && ctyp == "tool_use" {
				cua_turn_tool_start(ct, json_obj_str(c, "id", ""), json_obj_str(c, "name", "tool"), now)
			} else if typ == "user" && ctyp == "tool_result" {
				cua_turn_tool_end(ct, json_obj_str(c, "tool_use_id", ""), now)
			}
		}
	case .Codex:
		typ := json_obj_str(obj, "type", "")
		item, _ := obj["item"].(json.Object)
		id := json_obj_str(item, "id", "")
		if len(id) == 0 do return
		it := json_obj_str(item, "type", "")
		if typ == "item.started" {
			name := it
			if it == "mcp_tool_call" do name = json_obj_str(item, "tool", "mcp")
			if it == "command_execution" do name = "shell"
			if it == "agent_message" || it == "reasoning" do return
			cua_turn_tool_start(ct, id, name, now)
		} else {
			cua_turn_tool_end(ct, id, now)
		}
	case .Gemini, .Grok, .Acp:
	}
}

// The turn ended: one line, then the tracker is cleared.
cua_turn_end :: proc(job: ^Daemon_Job, model_id: string, outcome: string) {
	ct := &job.cua_turn
	if !ct.active do return
	defer ct.active = false
	if cua_trace_off() do return
	line := cua_turn_json(ct, job.thread_id, provider_name(job.provider), model_id, job.msg_idx, outcome, time.tick_now(), context.temp_allocator)
	_ = cua_trace_append(cua_trace_dir(), line, time.to_unix_seconds(time.now()))
}

cua_turn_json :: proc(ct: ^Cua_Turn, thread_id, provider, model_id: string, turn: int, outcome: string, now: time.Tick, allocator := context.temp_allocator) -> string {
	turn_ms := time.duration_milliseconds(time.tick_diff(ct.start, now))
	startup := ct.has_first ? time.duration_milliseconds(time.tick_diff(ct.start, ct.first)) : turn_ms
	tool_ms := ct.tool_ms
	if ct.inflight > 0 do tool_ms += time.duration_milliseconds(time.tick_diff(ct.busy_since, now))
	cua_ms := ct.cua_ms
	if ct.cua_inflight > 0 do cua_ms += time.duration_milliseconds(time.tick_diff(ct.cua_since, now))
	model_ms := max(0, turn_ms - startup - tool_ms)
	clean :: proc(s: string, n: int) -> string {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		for i in 0 ..< len(s) {
			if strings.builder_len(sb) >= n do break
			c := s[i]
			if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.' || c == ':' || c == '/' do strings.write_byte(&sb, c)
		}
		return strings.to_string(sb)
	}
	effort := effort_wire(ct.effort)
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, `{{"v":1,"k":"turn","ts":%d,"start":%d,"thread":"%s","provider":"%s","model":"%s","effort":"%s","turn":%d,"outcome":"%s"`,
		ct.start_ms + i64(turn_ms), ct.start_ms, clean(thread_id, 64), provider, clean(model_id, 64), len(effort) > 0 ? effort : "default", turn, clean(outcome, 16))
	fmt.sbprintf(&sb, `,"turn_ms":%.1f,"startup_ms":%.1f,"model_ms":%.1f,"tool_ms":%.1f,"cua_ms":%.1f,"tools":%d,"cua_calls":%d,"steps":[`,
		turn_ms, startup, model_ms, tool_ms, cua_ms, ct.n_tools, ct.n_cua)
	for i in 0 ..< ct.n_kept {
		tk := &ct.tools[i]
		ms := tk.open ? time.duration_milliseconds(time.tick_diff(tk.start, now)) : tk.ms
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `{{"tool":"%s","cua":%s,"at":%.1f,"ms":%.1f,"think":%.1f}}`,
			string(tk.name[:tk.name_len]), tk.cua ? "true" : "false", tk.at_ms, ms, tk.think_ms)
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb)
}

// ── Files (same layout and rotation as diri-cua's writer) ───────────────────

cua_trace_local_day :: proc(unix: i64) -> i32 {
	t := posix.time_t(unix)
	tm: posix.tm
	if posix.localtime_r(&t, &tm) == nil do return 0
	return i32(tm.tm_year + 1900) * 10000 + i32(tm.tm_mon + 1) * 100 + i32(tm.tm_mday)
}

cua_trace_day_name :: proc(day: i32, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("cua-%04d-%02d-%02d.jsonl", day / 10000, (day / 100) % 100, day % 100, allocator = allocator)
}

// Deletes day files past `keep_days`, then the oldest until the folder fits `max_bytes`.
// Returns how much today's file may still grow.
cua_trace_prune :: proc(dir: string, today: i32, keep_days: int, max_bytes: i64, now_unix: i64) -> i64 {
	cutoff := cua_trace_day_name(cua_trace_local_day(now_unix - i64(keep_days - 1) * 86400))
	today_name := cua_trace_day_name(today)
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return max_bytes
	Day_File :: struct {
		name, path: string,
		size:       i64,
	}
	files := make([dynamic]Day_File, 0, len(entries), context.temp_allocator)
	for fi in entries {
		if !strings.has_prefix(fi.name, "cua-") || !strings.has_suffix(fi.name, ".jsonl") do continue
		if fi.name < cutoff {
			_ = os.remove(fi.fullpath)
			continue
		}
		append(&files, Day_File{name = fi.name, path = fi.fullpath, size = fi.size})
	}
	for i in 1 ..< len(files) {
		for j := i; j > 0 && files[j].name < files[j - 1].name; j -= 1 do files[j], files[j - 1] = files[j - 1], files[j]
	}
	total: i64
	for f in files do total += f.size
	for f in files {
		if total <= max_bytes do break
		if f.name == today_name do continue
		if os.remove(f.path) == nil do total -= f.size
	}
	return max(0, max_bytes - total)
}

// Prune once per day per folder; keyed on the folder too, so tests (or a second
// traces folder) in one process never skip each other's prune.
@(private = "file") g_cua_trace_pruned_day: i32
@(private = "file") g_cua_trace_pruned_dir: u32

// One line, appended with O_APPEND (diri-cua processes write the same file).
cua_trace_append :: proc(dir: string, line: string, now_unix: i64) -> bool {
	if len(dir) == 0 do return false
	if !os.exists(dir) do _ = os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User})
	_ = posix.chmod(strings.clone_to_cstring(dir, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	day := cua_trace_local_day(now_unix)
	budget: i64 = CUA_TRACE_MAX_BYTES
	dir_key := hash.fnv32a(transmute([]u8)dir)
	if g_cua_trace_pruned_day != day || g_cua_trace_pruned_dir != dir_key {
		g_cua_trace_pruned_day = day
		g_cua_trace_pruned_dir = dir_key
		budget = cua_trace_prune(dir, day, CUA_TRACE_KEEP_DAYS, CUA_TRACE_MAX_BYTES, now_unix)
	}
	path := fmt.tprintf("%s/%s", dir, cua_trace_day_name(day))
	if fi, serr := os.stat(path, context.temp_allocator); serr == nil && fi.size + i64(len(line)) > min(budget, CUA_TRACE_MAX_BYTES) do return false
	f, err := os.open(path, {.Write, .Create, .Append}, {.Read_User, .Write_User})
	if err != nil do return false
	defer os.close(f)
	_, werr := os.write(f, transmute([]u8)line)
	return werr == nil
}
