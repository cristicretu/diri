package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
RT_SCHEMA :: `{"type":"object","required":["cause","files","confidence"],"additionalProperties":false,"properties":{"cause":{"type":"string","minLength":1},"files":{"type":"array","items":{"type":"string"}},"confidence":{"type":"number","minimum":0,"maximum":1},"branch":{"type":["string","null"]},"kind":{"enum":["bug","design"]}}}`

@(private = "file")
rt_json :: proc(t: ^testing.T, s: string) -> json.Value {
	v, err := json.parse(transmute([]u8)s, allocator = context.temp_allocator)
	testing.expectf(t, err == .None, "fixture parses: %s", s)
	return v
}

@(test)
test_result_schema_checks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	schema := rt_json(t, RT_SCHEMA)
	testing.expect_value(t, result_schema_problem(schema), "")
	cases := [][2]string{
		{`{"cause":"stale cache","files":["a.odin"],"confidence":0.8,"branch":null,"kind":"bug"}`, ""},
		{`{"cause":"stale cache","files":[],"confidence":1}`, ""},
		{`{"cause":"x","files":[]}`, "result.confidence is missing"},
		{`{"cause":"x","files":["a",3],"confidence":1}`, `result.files[1] must be "string", got integer`},
		{`{"cause":"","files":[],"confidence":1}`, "result.cause must have at least 1 characters"},
		{`{"cause":"x","files":[],"confidence":1.5}`, "result.confidence must be at most 1"},
		{`{"cause":"x","files":[],"confidence":1,"extra":1}`, "result.extra isn't allowed"},
		{`{"cause":"x","files":[],"confidence":1,"kind":"other"}`, `result.kind must be one of ["bug","design"]`},
		{`[1]`, `result must be "object", got array`},
	}
	for c in cases do testing.expect_value(t, result_mismatch(schema, rt_json(t, c[0])), c[1])

	any_of := rt_json(t, `{"anyOf":[{"type":"integer"},{"const":"none"}]}`)
	testing.expect_value(t, result_mismatch(any_of, rt_json(t, `3`)), "")
	testing.expect_value(t, result_mismatch(any_of, rt_json(t, `"none"`)), "")
	testing.expect(t, len(result_mismatch(any_of, rt_json(t, `3.5`))) > 0)
}

// A keyword that isn't checked is an error when the session is opened, not a silent pass later.
@(test)
test_result_schema_refuses_what_it_cannot_check :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for s in ([]string{
		`{"type":"string","pattern":"^a"}`,
		`{"type":"object","properties":{"a":{"$ref":"#/x"}}}`,
		`{"type":"text"}`, `{"type":[]}`, `{"enum":[]}`, `{"required":"a"}`, `{"required":[1]}`,
		`{"items":3}`, `{"minItems":"2"}`, `"string"`, `true`,
	}) {
		testing.expectf(t, len(result_schema_problem(rt_json(t, s))) > 0, "refused: %s", s)
	}
	args := rt_json(t, `{"result_schema":"{\"type\":\"object\"}"}`).(json.Object)
	text, err := result_schema_arg(args)
	testing.expect(t, text == `{"type":"object"}` && len(err) == 0, "a schema sent as text is read")
	_, err = result_schema_arg(rt_json(t, `{"result_schema":"nope"}`).(json.Object))
	testing.expect(t, len(err) > 0)
	text, err = result_schema_arg(rt_json(t, `{"result_schema":null}`).(json.Object))
	testing.expect(t, len(text) == 0 && len(err) == 0)
}

@(test)
test_result_accept :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r, p := result_accept(RT_SCHEMA, rt_json(t, `{"files":["a"],"confidence":0.00000125,"cause":"x"}`))
	testing.expect_value(t, p, "")
	back := rt_json(t, r).(json.Object)
	testing.expect_value(t, f64(back["confidence"].(json.Float) or_else 0), 0.00000125) // digits survive
	// An object sent as a string is read once, but a string that is wanted stays one.
	r, p = result_accept(RT_SCHEMA, json.String(`{"files":[],"confidence":1,"cause":"x"}`))
	testing.expect(t, len(p) == 0 && strings.has_prefix(r, "{"), r)
	r, p = result_accept(`{"type":"string"}`, json.String(`{"a":1}`))
	testing.expect_value(t, r, `"{\"a\":1}"`)
	_, p = result_accept(`{"type":"string"}`, json.String(strings.repeat("x", RESULT_MAX + 1, context.temp_allocator)))
	testing.expect(t, strings.contains(p, "too long"), p)
}

@(private = "file")
rt_daemon :: proc(d: ^Daemon) {
	d.listen_fd = -1
	store_state_init(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("P"), title = strings.clone("Lead"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
	append(&d.state.threads, Store_Thread{id = strings.clone("C"), title = strings.clone("Kid"), parent_id = strings.clone("P"), turn_by = strings.clone("P"), task_by = strings.clone("P"), result_schema = strings.clone(RT_SCHEMA), model_id = strings.clone("gpt-6.2-astra"), group_idx = -1})
	c := &d.state.threads[1]
	append(&c.messages, Store_Message{from_user = true, text = strings.clone("find it")})
	append(&c.messages, Store_Message{text = strings.clone("It was the cache.")})
}

// The parent gets the result in front of the reply, or is told there is none, even for a silent turn.
@(test)
test_result_reaches_the_parent :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	rt_daemon(&d)
	defer store_state_destroy(&d.state)
	last :: proc(d: ^Daemon) -> string {
		p := &d.state.threads[store_find_thread(&d.state, "P")]
		return len(p.messages) > 0 ? p.messages[len(p.messages) - 1].text : ""
	}
	child :: proc(d: ^Daemon) -> ^Store_Thread { return &d.state.threads[store_find_thread(&d.state, "C")] }
	job := Daemon_Job{thread_id = "C", msg_idx = 1}

	_ = daemon_deliver_to_parent(&d, &job)
	testing.expect_value(t, last(&d), "No result: it ended its turn without submitting one.\n\nIt was the cache.")

	c := child(&d)
	c.result = strings.clone(`{"cause":"cache","confidence":1,"files":[]}`)
	_ = daemon_deliver_to_parent(&d, &job)
	testing.expect_value(t, last(&d), "Result:\n{\"cause\":\"cache\",\"confidence\":1,\"files\":[]}\n\nIt was the cache.")

	// The person's message and its own child's keep the result; new work from the parent drops it.
	c = child(&d)
	group_task_from(c, "")
	group_task_from(c, "G")
	testing.expect(t, len(c.result) > 0, "kept")
	group_task_from(c, "P")
	testing.expect_value(t, c.result, "")
	c.result = strings.clone("{}")
	group_task_from(c, "P") // the same owner again
	testing.expect_value(t, c.result, "")

	delete(c.messages[1].text)
	c.messages[1].text = strings.clone("")
	_ = daemon_deliver_to_parent(&d, &job)
	testing.expect_value(t, last(&d), "No result: it ended its turn without submitting one.")

	big := Store_Thread{result_schema = "{}", result = strings.repeat("x", RESULT_INLINE_MAX + 1, context.temp_allocator)}
	testing.expect(t, strings.contains(result_with_reply(&big, "done"), "diri_read_session"), "JSON is never cut short")
	plain := Store_Thread{}
	testing.expect_value(t, result_with_reply(&plain, " as is "), " as is ")
}

// A schema on the daemon's op is kept with the new chat; a wrong one opens nothing.
@(test)
test_open_session_result_schema :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","title":"Bad","result_schema":{"type":"text"}}`)
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","title":"Far","host":"forge","result_schema":{"type":"object"}}`)
	testing.expect_value(t, len(d.state.threads), 0)
	daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"open_session","kind":"chat","title":"Good","result_schema":%s}}`, RT_SCHEMA))
	if !testing.expect_value(t, len(d.state.threads), 1) do return
	id := strings.clone(d.state.threads[0].id, context.temp_allocator)
	testing.expect(t, len(d.state.threads[0].result_schema) > 0)

	err := daemon_submit_result(&d, id, rt_json(t, `{"cause":"x"}`))
	testing.expect(t, strings.has_prefix(err, "Not accepted: result.") && strings.contains(err, "is missing"), err)
	testing.expect_value(t, d.state.threads[0].result, "")
	testing.expect_value(t, daemon_submit_result(&d, id, rt_json(t, `{"cause":"x","files":[],"confidence":1}`)), "")
	testing.expect(t, len(d.state.threads[0].result) > 0)
	testing.expect(t, len(daemon_submit_result(&d, id, rt_json(t, `3`))) > 0)
	testing.expect(t, len(d.state.threads[0].result) > 0, "a refused value leaves the accepted one")
	testing.expect(t, len(daemon_submit_result(&d, "nobody", rt_json(t, `3`))) > 0)
}
