package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"

// MCP tools for schedules: an agent can schedule, list and delete runs the same way the
// composer does (schedules_daemon.odin owns them). Arguments pass through to the daemon's
// sched_* ops; the calling session supplies the project, model and host it leaves out.

SCHED_MCP_TOOLS_JSON :: `{"name":"diri_schedule_agent","description":"Run an agent at a set time or on repeat. Diri owns the schedule: it outlives this session and fires with the app closed. The first run opens a session in cwd, later runs continue it; a new one opens only if it was closed or the agent, host or cwd changed. Runs can't see this conversation, so the prompt must stand alone: goal, repo, what to produce, where the result goes. Give one of when, cron, in_minutes or at_ms. A run missed by sleep or with Diri closed fires once within 12 hours; a run due while the last one still works is skipped. Pass schedule_id to edit: only the fields you pass change. Confirm with the returned label and next time.","inputSchema":{"type":"object","properties":{"prompt":{"type":"string"},"when":{"type":"string","description":"In words, local time: every weekday at 9:00, every 2 hours, tomorrow at 8:00, in 30 minutes."},"cron":{"type":"string","description":"M H * * DOW or */N * * * *, local time."},"in_minutes":{"type":"number"},"at_ms":{"type":"number","description":"Epoch ms."},"name":{"type":"string","description":"Shown in the sidebar."},"cwd":{"type":"string","description":"Default: this session's."},"model_id":{"type":"string","description":"Model ID or @alias (default: this session's)."},"host":{"type":"string","description":"From diri_list_hosts (default: this session's)."},"wake_mac":{"type":"boolean","description":"Wake a sleeping Mac 2 minutes early."},"paused":{"type":"boolean"},"schedule_id":{"type":"string","description":"Edit this one."}}}},` +
	`{"name":"diri_list_schedules","description":"List schedules: time in words, next run, paused, wakes the Mac (wake_ok), and recent runs with state, result and session_id.","inputSchema":{"type":"object","properties":{}}},` +
	`{"name":"diri_delete_schedule","description":"Delete a schedule. Sessions it opened stay.","inputSchema":{"type":"object","properties":{"schedule_id":{"type":"string","description":"From diri_list_schedules."}},"required":["schedule_id"]}}`

// One sched_* op to the daemon (or the in-process one in tests); returns the reply line.
sched_mcp_call :: proc(srv: ^Mcp_Server, op_json: string, allocator: mem.Allocator) -> (string, bool) {
	if srv.direct_daemon != nil {
		v, err := json.parse_string(op_json, allocator = context.temp_allocator)
		if err != .None do return strings.clone("Invalid op", allocator), true
		o, _ := v.(json.Object)
		reply := sched_handle_op(srv.direct_daemon, json_obj_str(o, "op", ""), o)
		return strings.clone(reply, allocator), false
	}
	fd := diri_uds_connect(strings.clone_to_cstring(srv.sock_path, context.temp_allocator))
	if fd < 0 do return fmt.aprintf("Cannot connect to Diri at %s", srv.sock_path, allocator = allocator), true
	defer diri_fd_close(fd)
	if !daemon_send_line(fd, op_json) do return strings.clone("Couldn't reach Diri", allocator), true
	// The daemon greets a new connection with its state frames; the answer is the mcp_result line.
	rx := make([dynamic]u8, 0, 64 * 1024, context.temp_allocator)
	tmp: [16384]u8
	for _ in 0 ..< 60 { // up to 3 s
		fds := [1]i32{fd}
		ready := [1]u8{0}
		if diri_fd_poll(raw_data(fds[:]), 1, 50, raw_data(ready[:])) > 0 {
			k := diri_fd_read_nonblock(fd, raw_data(tmp[:]), i32(len(tmp)))
			if k < 0 do break
			append(&rx, ..tmp[:k])
		}
		for {
			nl := -1
			for b, bi in rx do if b == '\n' {nl = bi; break}
			if nl < 0 do break
			line := string(rx[:nl])
			if strings.contains(line[:min(len(line), 40)], `"ev":"mcp_result"`) do return strings.clone(line, allocator), false
			remove_range(&rx, 0, nl + 1)
		}
	}
	return strings.clone("Diri didn't answer", allocator), true
}

// The reply's error, as the tool's error text.
@(private = "file")
sched_mcp_result :: proc(reply: string, failed: bool, allocator: mem.Allocator) -> (string, bool) {
	if failed do return reply, true
	v, err := json.parse_string(reply, allocator = context.temp_allocator)
	if err == .None {
		if o, is_o := v.(json.Object); is_o && !json_obj_bool(o, "ok", true) {
			delete(reply, allocator)
			return strings.clone(json_obj_str(o, "error", "Failed"), allocator), true
		}
	}
	return reply, false
}

mcp_tool_schedule_agent :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"sched_upsert","caller_session_id":`)
	json_write_str(&sb, srv.caller_session_id)
	for k, v in args {
		key := k == "schedule_id" ? "id" : k
		switch key {
		case "prompt", "when", "cron", "name", "cwd", "model_id", "host", "id":
			if s, ok := v.(json.String); ok {
				fmt.sbprintf(&sb, `,"%s":`, key)
				json_write_str(&sb, s)
			}
		case "in_minutes", "at_ms":
			#partial switch n in v {
			case json.Integer: fmt.sbprintf(&sb, `,"%s":%d`, key, n)
			case json.Float:   fmt.sbprintf(&sb, `,"%s":%d`, key, i64(n))
			}
		case "wake_mac", "paused":
			if b, ok := v.(json.Boolean); ok do fmt.sbprintf(&sb, `,"%s":%v`, key, b)
		}
	}
	strings.write_byte(&sb, '}')
	reply, failed := sched_mcp_call(srv, strings.to_string(sb), allocator)
	return sched_mcp_result(reply, failed, allocator)
}

mcp_tool_list_schedules :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	reply, failed := sched_mcp_call(srv, `{"op":"sched_state","mcp":true,"runs":5}`, allocator)
	return sched_mcp_result(reply, failed, allocator)
}

mcp_tool_delete_schedule :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	id := strings.trim_space(json_obj_str(args, "schedule_id", json_obj_str(args, "id", "")))
	if len(id) == 0 do return strings.clone("Missing required argument: schedule_id", allocator), true
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"sched_delete","id":`)
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	reply, failed := sched_mcp_call(srv, strings.to_string(sb), allocator)
	return sched_mcp_result(reply, failed, allocator)
}
