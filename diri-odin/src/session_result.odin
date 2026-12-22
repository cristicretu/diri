package diri

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"

// ── Typed results ────────────────────────────────────────────────────────────
// diri_open_session(result_schema) asks a chat for JSON of a given shape next to its prose. The chat
// hands it in with diri_submit_result; the daemon checks it against the schema and says what is
// wrong, so the agent can fix it in the same turn. Whoever asked gets it as `result` from
// diri_wait_for_session and diri_read_session, and in front of the relayed reply.
//
// A message from the parent is new work: the result of the last piece is dropped with it
// (group_task_from), so an old answer is never taken for a new one. The person's messages, and replies
// from the chat's own children, leave it.

RESULT_SCHEMA_MAX :: 16 * 1024
RESULT_MAX        :: 32 * 1024
RESULT_INLINE_MAX :: 6 * 1024 // relayed whole up to here, so GROUP_RELAY_MAX never cuts through JSON
RESULT_DEPTH_MAX  :: 24

RESULT_MISSING :: "It ended its turn without submitting a result."

// ── The part of JSON Schema that is checked ──────────────────────────────────

@(private = "file")
json_is_num :: proc(v: json.Value) -> (f64, bool) {
	#partial switch x in v {
	case json.Integer: return f64(x), true
	case json.Float:   return f64(x), true
	}
	return 0, false
}

@(private = "file")
json_type_name :: proc(v: json.Value) -> string {
	switch x in v {
	case json.Null:    return "null"
	case json.Boolean: return "boolean"
	case json.Integer: return "integer"
	case json.Float:   return f64(x) == math.trunc(f64(x)) ? "integer" : "number"
	case json.String:  return "string"
	case json.Array:   return "array"
	case json.Object:  return "object"
	}
	return "null"
}

@(private = "file")
json_type_fits :: proc(v: json.Value, want: string) -> bool {
	got := json_type_name(v)
	return got == want || (want == "number" && got == "integer")
}

@(private = "file")
json_same :: proc(a, b: json.Value) -> bool {
	if x, ok := json_is_num(a); ok {
		y, ok_b := json_is_num(b)
		return ok_b && x == y
	}
	return json_text(a) == json_text(b)
}

// Compact JSON with sorted keys: the same value always gives the same text.
@(private = "file")
json_text :: proc(v: json.Value, allocator := context.temp_allocator) -> string {
	b, err := json.marshal(v, {sort_maps_by_key = true}, allocator)
	return err == nil ? string(b) : ""
}

// Why `schema` can't be used, "" when it can. A keyword that isn't checked is refused: ignoring it
// would pass results the caller thinks were checked.
result_schema_problem :: proc(schema: json.Value, path := "result_schema", depth := 0) -> string {
	if depth > RESULT_DEPTH_MAX do return fmt.tprintf("%s is nested too deep", path)
	if _, is_bool := schema.(json.Boolean); is_bool && depth > 0 do return ""
	o, ok := schema.(json.Object)
	if !ok do return fmt.tprintf("%s must be a JSON Schema object", path)
	for k, v in o {
		at := fmt.tprintf("%s.%s", path, k)
		switch k {
		case "title", "description", "default", "examples", "$schema", "$id", "$comment", "format":
		case "const":
		case "type":
			names: [dynamic]json.Value
			names.allocator = context.temp_allocator
			if arr, is_arr := v.(json.Array); is_arr do append(&names, ..arr[:])
			else do append(&names, v)
			if len(names) == 0 do return fmt.tprintf("%s is empty", at)
			for n in names {
				s, is_s := n.(json.String)
				known := false
				if is_s do for t in ([]string{"object", "array", "string", "number", "integer", "boolean", "null"}) do if string(s) == t do known = true
				if !known do return fmt.tprintf("%s has an unknown type: %s", at, json_text(n))
			}
		case "enum":
			if arr, is_arr := v.(json.Array); !is_arr || len(arr) == 0 do return fmt.tprintf("%s must be a list with at least one value", at)
		case "required":
			arr, is_arr := v.(json.Array)
			if !is_arr do return fmt.tprintf("%s must be a list of names", at)
			for n in arr do if _, is_s := n.(json.String); !is_s do return fmt.tprintf("%s must be a list of names", at)
		case "properties":
			props, is_o := v.(json.Object)
			if !is_o do return fmt.tprintf("%s must be an object", at)
			for name, sub in props do if p := result_schema_problem(sub, fmt.tprintf("%s.%s", at, name), depth + 1); len(p) > 0 do return p
		case "items", "additionalProperties":
			if p := result_schema_problem(v, at, depth + 1); len(p) > 0 do return p
		case "anyOf":
			arr, is_arr := v.(json.Array)
			if !is_arr || len(arr) == 0 do return fmt.tprintf("%s must be a list of schemas", at)
			for sub, i in arr do if p := result_schema_problem(sub, fmt.tprintf("%s[%d]", at, i), depth + 1); len(p) > 0 do return p
		case "minItems", "maxItems", "minLength", "maxLength", "minimum", "maximum":
			if _, is_n := json_is_num(v); !is_n do return fmt.tprintf("%s must be a number", at)
		case:
			return fmt.tprintf("%s isn't supported. Use type, properties, required, additionalProperties, items, enum, const, anyOf, minItems, maxItems, minLength, maxLength, minimum and maximum", at)
		}
	}
	return ""
}

// What about `v` doesn't match `schema` (one result_schema_problem passed), "" when it matches.
result_mismatch :: proc(schema, v: json.Value, path := "result", depth := 0) -> string {
	if depth > RESULT_DEPTH_MAX do return fmt.tprintf("%s is nested too deep", path)
	if b, is_bool := schema.(json.Boolean); is_bool do return b ? "" : fmt.tprintf("%s isn't allowed", path)
	o, _ := schema.(json.Object)
	if t, has := o["type"]; has {
		fits := false
		if arr, is_arr := t.(json.Array); is_arr {
			for n in arr do if s, is_s := n.(json.String); is_s && json_type_fits(v, string(s)) do fits = true
		} else if s, is_s := t.(json.String); is_s {
			fits = json_type_fits(v, string(s))
		}
		if !fits do return fmt.tprintf("%s must be %s, got %s", path, json_text(t), json_type_name(v))
	}
	if c, has := o["const"]; has && !json_same(c, v) do return fmt.tprintf("%s must be %s", path, json_text(c))
	if e, has := o["enum"]; has {
		found := false
		for x in (e.(json.Array) or_else nil) do if json_same(x, v) do found = true
		if !found do return fmt.tprintf("%s must be one of %s", path, json_text(e))
	}
	if any_of, has := o["anyOf"].(json.Array); has {
		first := ""
		matched := false
		for sub in any_of {
			p := result_mismatch(sub, v, path, depth + 1)
			if len(p) == 0 { matched = true; break }
			if len(first) == 0 do first = p
		}
		if !matched do return fmt.tprintf("%s matches none of anyOf (the first: %s)", path, first)
	}
	limit :: proc(o: json.Object, key: string) -> (f64, bool) {
		v, has := o[key]
		if !has do return 0, false
		return json_is_num(v)
	}
	if n, is_n := json_is_num(v); is_n {
		if lo, has := limit(o, "minimum"); has && n < lo do return fmt.tprintf("%s must be at least %v", path, lo)
		if hi, has := limit(o, "maximum"); has && n > hi do return fmt.tprintf("%s must be at most %v", path, hi)
	}
	#partial switch x in v {
	case json.String:
		n := f64(strings.rune_count(string(x)))
		if lo, has := limit(o, "minLength"); has && n < lo do return fmt.tprintf("%s must have at least %v characters", path, lo)
		if hi, has := limit(o, "maxLength"); has && n > hi do return fmt.tprintf("%s must have at most %v characters", path, hi)
	case json.Array:
		n := f64(len(x))
		if lo, has := limit(o, "minItems"); has && n < lo do return fmt.tprintf("%s must have at least %v items", path, lo)
		if hi, has := limit(o, "maxItems"); has && n > hi do return fmt.tprintf("%s must have at most %v items", path, hi)
		if items, has := o["items"]; has {
			for e, i in x do if p := result_mismatch(items, e, fmt.tprintf("%s[%d]", path, i), depth + 1); len(p) > 0 do return p
		}
	case json.Object:
		if req, has := o["required"].(json.Array); has {
			for n in req {
				name := string(n.(json.String) or_else "")
				if _, there := x[name]; !there do return fmt.tprintf("%s.%s is missing", path, name)
			}
		}
		props, _ := o["properties"].(json.Object)
		extra, has_extra := o["additionalProperties"]
		for k, e in x {
			at := fmt.tprintf("%s.%s", path, k)
			if sub, known := props[k]; known {
				if p := result_mismatch(sub, e, at, depth + 1); len(p) > 0 do return p
			} else if has_extra {
				if p := result_mismatch(extra, e, at, depth + 1); len(p) > 0 do return p
			}
		}
	}
	return ""
}

// ── Asking for one ───────────────────────────────────────────────────────────

// diri_open_session's result_schema as stored text. "" and no error: none was given.
result_schema_arg :: proc(args: json.Object, allocator := context.temp_allocator) -> (schema, err: string) {
	v, has := args["result_schema"]
	if !has do return "", ""
	if _, is_null := v.(json.Null); is_null do return "", ""
	parsed := v
	if s, is_s := v.(json.String); is_s { // some agents send it as text
		p, perr := json.parse(transmute([]u8)string(s), allocator = context.temp_allocator)
		if perr != .None do return "", "result_schema isn't valid JSON"
		parsed = p
	}
	if p := result_schema_problem(parsed); len(p) > 0 do return "", p
	text := json_text(parsed, allocator)
	if len(text) > RESULT_SCHEMA_MAX do return "", fmt.tprintf("result_schema is too long (%d KB at most)", RESULT_SCHEMA_MAX / 1024)
	return text, ""
}

// What the agent is told after its prompt.
result_prompt :: proc(prompt, schema: string) -> string {
	if len(schema) == 0 do return prompt
	return fmt.tprintf("%s\n\nWhen you are done, hand in the result with diri_submit_result, then end your turn. Without it this work counts as failed. `result` must match this JSON Schema:\n%s", prompt, schema)
}

// ── Handing it in ────────────────────────────────────────────────────────────

// `v` as the text to store, or what to fix.
result_accept :: proc(schema_text: string, v: json.Value, allocator := context.temp_allocator) -> (result, problem: string) {
	schema, perr := json.parse(transmute([]u8)schema_text, allocator = context.temp_allocator)
	if perr != .None do return "", "The schema this session was given can't be read."
	value := v
	problem = result_mismatch(schema, value)
	if len(problem) > 0 {
		// An object sent as a JSON string, when only that fits.
		s, is_s := v.(json.String)
		if !is_s do return "", problem
		inner, ierr := json.parse(transmute([]u8)string(s), allocator = context.temp_allocator)
		if ierr != .None || len(result_mismatch(schema, inner)) > 0 do return "", problem
		value, problem = inner, ""
	}
	result = json_text(value, allocator)
	if len(result) > RESULT_MAX do return "", fmt.tprintf("result is too long (%d KB, %d KB at most). Put the detail in a file and name it here.", len(result) / 1024, RESULT_MAX / 1024)
	return result, ""
}

// Daemon op "submit_result".
daemon_submit_result_op :: proc(d: ^Daemon, client_fd: i32, obj: json.Object) {
	err := daemon_submit_result(d, json_obj_str(obj, "session_id", ""), obj["result"])
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"ev":"mcp_result","ok":%v`, len(err) == 0)
	if len(err) > 0 {
		strings.write_string(&sb, `,"error":`)
		json_write_str(&sb, err)
	}
	strings.write_byte(&sb, '}')
	daemon_send_line(client_fd, strings.to_string(sb))
}

daemon_submit_result :: proc(d: ^Daemon, session_id: string, v: json.Value) -> (err: string) {
	ti := store_find_thread(&d.state, session_id)
	if ti < 0 || len(d.state.threads[ti].result_schema) == 0 do return "This session wasn't asked for a result. Put the answer in your reply."
	th := &d.state.threads[ti]
	result, problem := result_accept(th.result_schema, v)
	if len(problem) > 0 do return fmt.tprintf("Not accepted: %s. Fix it and call diri_submit_result again.", strings.trim_suffix(problem, "."))
	delete(th.result)
	th.result = strings.clone(result)
	fam_turn_report_clear(th) // a newly submitted result must reach the parent at turn end
	daemon_save_state(d)
	return ""
}

mcp_tool_submit_result :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	if len(srv.caller_session_id) == 0 do return strings.clone("diri_submit_result works inside a Diri session.", allocator), true
	v, has := args["result"]
	if !has do return strings.clone("Missing required argument: result", allocator), true
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"submit_result","session_id":`)
	json_write_str(&sb, srv.caller_session_id)
	strings.write_string(&sb, `,"result":`)
	strings.write_string(&sb, json_text(v))
	strings.write_byte(&sb, '}')
	connected, res, after, _, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(sb), 3_500, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after)
	if !connected do return strings.clone(err_msg, allocator), true
	if len(res) == 0 do return strings.clone("Diri didn't confirm the result. Call diri_submit_result again.", allocator), true
	if _, err := fam_reply_ok(res); len(err) > 0 do return strings.clone(err, allocator), true
	return strings.clone(`{"ok":true}`, allocator), false
}

// ── Giving it to whoever asked ───────────────────────────────────────────────

// `,"result":…` or `,"result_error":…` for a session that was asked for one.
result_write_fields :: proc(sb: ^strings.Builder, th: ^Store_Thread, settled: bool) {
	if len(th.result_schema) == 0 do return
	if len(th.result) > 0 {
		strings.write_string(sb, `,"result":`)
		strings.write_string(sb, th.result)
	} else if settled {
		strings.write_string(sb, `,"result_error":`)
		json_write_str(sb, RESULT_MISSING)
	}
}

// A finished turn's `text` with the result in front of it. `text` itself when none was asked for.
result_with_reply :: proc(th: ^Store_Thread, text: string) -> string {
	if len(th.result_schema) == 0 do return text
	head: string
	if len(th.result) == 0 do head = "No result: it ended its turn without submitting one."
	else if len(th.result) > RESULT_INLINE_MAX do head = fmt.tprintf("Result: %d KB of JSON. diri_read_session returns it.", (len(th.result) + 1023) / 1024)
	else do head = fmt.tprintf("Result:\n%s", th.result)
	t := strings.trim_space(text)
	return len(t) > 0 ? fmt.tprintf("%s\n\n%s", head, t) : head
}
