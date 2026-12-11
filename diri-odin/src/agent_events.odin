package diri

// Structured agent events beyond text and tool steps (T3 Code: ClaudeAdapterV2 canUseTool /
// TodoWrite / ExitPlanMode / AskUserQuestion, Codex todo_list items, ProposedPlanCard.tsx).
//
// Sources in the CLI modes Diri runs today:
//   Claude `-p --output-format stream-json`: assistant tool_use blocks named TodoWrite
//     ({todos:[{content,status,activeForm}]}), ExitPlanMode ({plan}) and AskUserQuestion
//     ({questions:[{question,header,options:[{label,description}],multiSelect}]}); the final
//     `result` line lists `permission_denials` [{tool_name,tool_use_id,tool_input}]. Print mode has
//     no interactive canUseTool callback, so a denial is the only permission signal it surfaces.
//   Codex `exec --json`: item.started/updated/completed with item.type == "todo_list"
//     ({items:[{text,completed}]}). Exec mode never asks for approval, and it emits no plan item.
//   Gemini (agy): nothing structured yet.
//
// The daemon parses each stream line (cheap substring prefilter first), keeps the latest state per
// thread in memory, and forwards matching lines to clients as {"ev":"agent_event"}; the GUI runs the
// same parser into its own per-thread store. Nothing is persisted.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

Agent_Todo_Status :: enum u8 {
	Pending,
	In_Progress,
	Completed,
}

Agent_Todo :: struct {
	text:        string,
	active_form: string,
	status:      Agent_Todo_Status,
}

Agent_Question_Option :: struct {
	label:       string,
	description: string,
}

Agent_Question :: struct {
	header:       string,
	question:     string,
	options:      [dynamic]Agent_Question_Option,
	multi_select: bool,
}

Agent_Permission_Request :: struct {
	tool_name:   string,
	tool_use_id: string,
	summary:     string, // command / file_path / url from the tool input, when present
}

Agent_Event_Kind :: enum u8 {
	Todos,
	Plan,
	Questions,
	Permission_Denials,
}

Agent_Event :: struct {
	kind:        Agent_Event_Kind,
	tool_use_id: string,
	todos:       [dynamic]Agent_Todo,
	plan:        string,
	questions:   [dynamic]Agent_Question,
	permissions: [dynamic]Agent_Permission_Request,
}

// Latest structured state of one thread. Owned by the heap store.
Agent_Thread_Events :: struct {
	todos:          [dynamic]Agent_Todo,
	plan:           string,
	plan_tool_id:   string,
	questions:      [dynamic]Agent_Question,
	question_tool:  string,
	permissions:    [dynamic]Agent_Permission_Request,
	version:        u64, // bumps on every change: renderers cache on it
}

AGENT_EVENTS_MAX_PERMISSIONS :: 16
AGENT_EVENTS_MAX_WIRE_BYTES  :: 256 * 1024

g_agent_events: map[string]^Agent_Thread_Events
// The app and the daemon each touch the store from one thread, but tests run daemons in parallel:
// an insert that grows the map under a concurrent lookup loses entries. Uncontended in the app.
g_agent_events_mu: sync.Mutex

@(private = "file")
ae_heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

// Cheap check before a second JSON parse of every streamed line.
agent_events_line_may_match :: proc(provider: Agent_Provider, line: string) -> bool {
	switch provider {
	case .Claude:
		return strings.contains(line, "\"TodoWrite\"") || strings.contains(line, "\"ExitPlanMode\"") ||
			strings.contains(line, "\"AskUserQuestion\"") || strings.contains(line, "\"permission_denials\":[{")
	case .Codex:
		return strings.contains(line, "\"todo_list\"")
	case .Gemini:
		return false
	case .Acp: // the session/update object itself (acp_driver.odin)
		return strings.contains(line, "\"plan\"")
	}
	return false
}

@(private = "file")
ae_obj :: proc(v: json.Value) -> (json.Object, bool) {
	o, ok := v.(json.Object)
	return o, ok
}

@(private = "file")
ae_arr :: proc(obj: json.Object, key: string) -> (json.Array, bool) {
	v, has := obj[key]
	if !has do return nil, false
	a, ok := v.(json.Array)
	return a, ok
}

@(private = "file")
ae_permission_summary :: proc(input: json.Object) -> string {
	for k in ([4]string{"command", "file_path", "url", "pattern"}) {
		if s := strings.trim_space(json_obj_str(input, k, "")); len(s) > 0 do return s
	}
	return ""
}

@(private = "file")
ae_claude_tool :: proc(name, id: string, input: json.Object, out: ^[dynamic]Agent_Event, allocator: runtime.Allocator) {
	switch name {
	case "TodoWrite":
		ev := Agent_Event{kind = .Todos, tool_use_id = strings.clone(id, allocator)}
		ev.todos = make([dynamic]Agent_Todo, 0, 8, allocator)
		if todos, ok := ae_arr(input, "todos"); ok {
			for tv in todos {
				to, is_o := ae_obj(tv)
				if !is_o do continue
				text := strings.trim_space(json_obj_str(to, "content", ""))
				if len(text) == 0 do continue
				st := Agent_Todo_Status.Pending
				switch json_obj_str(to, "status", "") {
				case "in_progress": st = .In_Progress
				case "completed":   st = .Completed
				}
				append(&ev.todos, Agent_Todo{
					text        = strings.clone(text, allocator),
					active_form = strings.clone(strings.trim_space(json_obj_str(to, "activeForm", "")), allocator),
					status      = st,
				})
			}
		}
		append(out, ev)
	case "ExitPlanMode":
		plan := strings.trim_space(json_obj_str(input, "plan", ""))
		if len(plan) == 0 do return
		append(out, Agent_Event{kind = .Plan, tool_use_id = strings.clone(id, allocator), plan = strings.clone(plan, allocator)})
	case "AskUserQuestion":
		ev := Agent_Event{kind = .Questions, tool_use_id = strings.clone(id, allocator)}
		ev.questions = make([dynamic]Agent_Question, 0, 4, allocator)
		if qs, ok := ae_arr(input, "questions"); ok {
			for qv, qi in qs {
				qo, is_o := ae_obj(qv)
				if !is_o do continue
				question := strings.trim_space(json_obj_str(qo, "question", ""))
				if len(question) == 0 do continue
				header := strings.trim_space(json_obj_str(qo, "header", ""))
				q := Agent_Question{
					question     = strings.clone(question, allocator),
					header       = len(header) > 0 ? strings.clone(header, allocator) : fmt.aprintf("Question %d", qi + 1, allocator = allocator),
					multi_select = json_obj_bool(qo, "multiSelect", false),
				}
				q.options = make([dynamic]Agent_Question_Option, 0, 4, allocator)
				if opts, has := ae_arr(qo, "options"); has {
					for ov in opts {
						oo, is_oo := ae_obj(ov)
						if !is_oo do continue
						label := strings.trim_space(json_obj_str(oo, "label", ""))
						if len(label) == 0 do continue
						desc := strings.trim_space(json_obj_str(oo, "description", ""))
						append(&q.options, Agent_Question_Option{
							label       = strings.clone(label, allocator),
							description = strings.clone(len(desc) > 0 ? desc : label, allocator),
						})
					}
				}
				append(&ev.questions, q)
			}
		}
		if len(ev.questions) > 0 do append(out, ev)
	}
}

// Parses one already-decoded stream object. Results live in `allocator` (default temp).
agent_events_parse_obj :: proc(provider: Agent_Provider, obj: json.Object, allocator := context.temp_allocator) -> []Agent_Event {
	out := make([dynamic]Agent_Event, 0, 2, allocator)
	typ := json_obj_str(obj, "type", "")
	switch provider {
	case .Claude:
		switch typ {
		case "assistant":
			// Subagent (Task) tool calls carry parent_tool_use_id; their todos are not the thread's.
			if pv, has := obj["parent_tool_use_id"]; has {
				if _, is_null := pv.(json.Null); !is_null do break
			}
			mv, has_m := obj["message"]
			if !has_m do break
			mo, is_mo := ae_obj(mv)
			if !is_mo do break
			content, has_c := ae_arr(mo, "content")
			if !has_c do break
			for cv in content {
				co, is_co := ae_obj(cv)
				if !is_co || json_obj_str(co, "type", "") != "tool_use" do continue
				input: json.Object
				if iv, has_i := co["input"]; has_i {
					if io, is_io := iv.(json.Object); is_io do input = io
				}
				ae_claude_tool(json_obj_str(co, "name", ""), json_obj_str(co, "id", ""), input, &out, allocator)
			}
		case "result":
			dens, has := ae_arr(obj, "permission_denials")
			if !has || len(dens) == 0 do break
			ev := Agent_Event{kind = .Permission_Denials}
			ev.permissions = make([dynamic]Agent_Permission_Request, 0, len(dens), allocator)
			for dv in dens {
				do_, is_o := ae_obj(dv)
				if !is_o do continue
				input: json.Object
				if iv, has_i := do_["tool_input"]; has_i {
					if io, is_io := iv.(json.Object); is_io do input = io
				}
				append(&ev.permissions, Agent_Permission_Request{
					tool_name   = strings.clone(json_obj_str(do_, "tool_name", ""), allocator),
					tool_use_id = strings.clone(json_obj_str(do_, "tool_use_id", ""), allocator),
					summary     = strings.clone(ae_permission_summary(input), allocator),
				})
			}
			if len(ev.permissions) > 0 do append(&out, ev)
		}
	case .Codex:
		if typ != "item.started" && typ != "item.updated" && typ != "item.completed" do break
		iv, has := obj["item"]
		if !has do break
		io, is_io := ae_obj(iv)
		if !is_io || json_obj_str(io, "type", "") != "todo_list" do break
		ev := Agent_Event{kind = .Todos, tool_use_id = strings.clone(json_obj_str(io, "id", ""), allocator)}
		ev.todos = make([dynamic]Agent_Todo, 0, 8, allocator)
		if items, ok := ae_arr(io, "items"); ok {
			first_open := true
			for tv in items {
				to, is_o := ae_obj(tv)
				if !is_o do continue
				text := strings.trim_space(json_obj_str(to, "text", ""))
				if len(text) == 0 do continue
				st := Agent_Todo_Status.Pending
				if json_obj_bool(to, "completed", false) {
					st = .Completed
				} else if first_open && typ != "item.completed" {
					// Codex has no in-progress flag: the first open item is the one being worked on.
					st = .In_Progress
					first_open = false
				}
				append(&ev.todos, Agent_Todo{text = strings.clone(text, allocator), status = st})
			}
		}
		append(&out, ev)
	case .Gemini:
	case .Acp:
		// ACP session/update {sessionUpdate:"plan", entries:[{content, priority, status}]}; each plan
		// update is the whole list. `obj` is the JSON-RPC notification or the update itself.
		obj := obj
		if po, has_p := ae_obj(obj["params"] or_else nil); has_p {
			if uo, has_u := ae_obj(po["update"] or_else nil); has_u do obj = uo
		}
		if json_obj_str(obj, "sessionUpdate", "") != "plan" do break
		ev := Agent_Event{kind = .Todos}
		ev.todos = make([dynamic]Agent_Todo, 0, 8, allocator)
		if items, ok := ae_arr(obj, "entries"); ok {
			for tv in items {
				to, is_o := ae_obj(tv)
				if !is_o do continue
				text := strings.trim_space(json_obj_str(to, "content", ""))
				if len(text) == 0 do continue
				st := Agent_Todo_Status.Pending
				switch json_obj_str(to, "status", "") {
				case "in_progress": st = .In_Progress
				case "completed":   st = .Completed
				}
				append(&ev.todos, Agent_Todo{text = strings.clone(text, allocator), status = st})
			}
		}
		append(&out, ev)
	}
	return out[:]
}

agent_events_parse_line :: proc(provider: Agent_Provider, line: string, allocator := context.temp_allocator) -> []Agent_Event {
	if !agent_events_line_may_match(provider, line) do return nil
	val, err := json.parse(transmute([]u8)strings.trim_space(line), allocator = context.temp_allocator)
	if err != .None do return nil
	obj, ok := val.(json.Object)
	if !ok do return nil
	return agent_events_parse_obj(provider, obj, allocator)
}

// ── Per-thread store ─────────────────────────────────────────────────────────

agent_events_for_thread :: proc(thread_id: string) -> ^Agent_Thread_Events {
	sync.mutex_lock(&g_agent_events_mu)
	defer sync.mutex_unlock(&g_agent_events_mu)
	if g_agent_events == nil do return nil
	return g_agent_events[thread_id] or_else nil
}

@(private = "file")
ae_clear_todos :: proc(list: ^[dynamic]Agent_Todo) {
	for &t in list {
		delete(t.text, ae_heap())
		delete(t.active_form, ae_heap())
	}
	clear(list)
}

@(private = "file")
ae_clear_questions :: proc(list: ^[dynamic]Agent_Question) {
	for &q in list {
		delete(q.header, ae_heap())
		delete(q.question, ae_heap())
		for &o in q.options {
			delete(o.label, ae_heap())
			delete(o.description, ae_heap())
		}
		delete(q.options)
	}
	clear(list)
}

agent_events_apply :: proc(thread_id: string, events: []Agent_Event) {
	if len(thread_id) == 0 || len(events) == 0 do return
	h := ae_heap()
	sync.mutex_lock(&g_agent_events_mu)
	defer sync.mutex_unlock(&g_agent_events_mu)
	if g_agent_events == nil do g_agent_events = make(map[string]^Agent_Thread_Events, 16, h)
	st := g_agent_events[thread_id] or_else nil
	if st == nil {
		st = new(Agent_Thread_Events, h)
		st.todos = make([dynamic]Agent_Todo, 0, 8, h)
		st.questions = make([dynamic]Agent_Question, 0, 2, h)
		st.permissions = make([dynamic]Agent_Permission_Request, 0, 4, h)
		g_agent_events[strings.clone(thread_id, h)] = st
	}
	for &ev in events {
		switch ev.kind {
		case .Todos:
			ae_clear_todos(&st.todos)
			for t in ev.todos {
				append(&st.todos, Agent_Todo{text = strings.clone(t.text, h), active_form = strings.clone(t.active_form, h), status = t.status})
			}
		case .Plan:
			delete(st.plan, h)
			delete(st.plan_tool_id, h)
			st.plan = strings.clone(ev.plan, h)
			st.plan_tool_id = strings.clone(ev.tool_use_id, h)
		case .Questions:
			ae_clear_questions(&st.questions)
			delete(st.question_tool, h)
			st.question_tool = strings.clone(ev.tool_use_id, h)
			for q in ev.questions {
				nq := Agent_Question{header = strings.clone(q.header, h), question = strings.clone(q.question, h), multi_select = q.multi_select}
				nq.options = make([dynamic]Agent_Question_Option, 0, len(q.options), h)
				for o in q.options {
					append(&nq.options, Agent_Question_Option{label = strings.clone(o.label, h), description = strings.clone(o.description, h)})
				}
				append(&st.questions, nq)
			}
		case .Permission_Denials:
			for p in ev.permissions {
				if len(st.permissions) >= AGENT_EVENTS_MAX_PERMISSIONS {
					old := st.permissions[0]
					delete(old.tool_name, h)
					delete(old.tool_use_id, h)
					delete(old.summary, h)
					ordered_remove(&st.permissions, 0)
				}
				append(&st.permissions, Agent_Permission_Request{
					tool_name = strings.clone(p.tool_name, h), tool_use_id = strings.clone(p.tool_use_id, h), summary = strings.clone(p.summary, h),
				})
			}
		}
	}
	st.version += 1
}

// Daemon hook: called for every provider stream line of a running job.
agent_events_ingest_daemon :: proc(d: ^Daemon, thread_id: string, provider: Agent_Provider, line: string) {
	if !agent_events_line_may_match(provider, line) do return
	evs := agent_events_parse_line(provider, line)
	if len(evs) == 0 do return
	agent_events_apply(thread_id, evs)
	trimmed := strings.trim_space(line)
	if len(trimmed) > AGENT_EVENTS_MAX_WIRE_BYTES do return
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"agent_event\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, ",\"provider\":")
	json_write_str(&sb, provider_name(provider))
	strings.write_string(&sb, ",\"raw\":")
	strings.write_string(&sb, trimmed) // already valid JSON: it parsed above
	strings.write_byte(&sb, '}')
	daemon_broadcast_line(d, strings.to_string(sb))
}

// Client hook: {"ev":"agent_event"} from the daemon.
agent_events_ingest_wire :: proc(obj: json.Object) -> bool {
	tid := json_obj_str(obj, "thread_id", "")
	rv, has := obj["raw"]
	if len(tid) == 0 || !has do return false
	raw, ok := rv.(json.Object)
	if !ok do return false
	provider := Agent_Provider.Claude
	switch json_obj_str(obj, "provider", "") {
	case "codex":  provider = .Codex
	case "gemini": provider = .Gemini
	case "acp":    provider = .Acp
	}
	evs := agent_events_parse_obj(provider, raw)
	if len(evs) == 0 do return false
	agent_events_apply(tid, evs)
	return true
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_agent_events_parse :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	todo_line := `{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"tool_use","id":"tu-1","name":"TodoWrite","input":{"todos":[{"content":"Read code","status":"completed","activeForm":"Reading code"},{"content":"Write fix","status":"in_progress","activeForm":"Writing fix"},{"content":"Test","status":"pending","activeForm":"Testing"}]}}]}}`
	evs := agent_events_parse_line(.Claude, todo_line)
	testing.expect_value(t, len(evs), 1)
	if len(evs) == 1 {
		testing.expect_value(t, evs[0].kind, Agent_Event_Kind.Todos)
		testing.expect_value(t, len(evs[0].todos), 3)
		testing.expect_value(t, evs[0].todos[1].status, Agent_Todo_Status.In_Progress)
		testing.expect_value(t, evs[0].todos[1].active_form, "Writing fix")
	}

	sub_line := `{"type":"assistant","parent_tool_use_id":"tu-task","message":{"content":[{"type":"tool_use","id":"x","name":"TodoWrite","input":{"todos":[{"content":"sub","status":"pending"}]}}]}}`
	testing.expect_value(t, len(agent_events_parse_line(.Claude, sub_line)), 0)

	plan_line := `{"type":"assistant","message":{"content":[{"type":"text","text":"ok"},{"type":"tool_use","id":"tu-2","name":"ExitPlanMode","input":{"plan":"# Plan\n\n1. Do it"}}]}}`
	pe := agent_events_parse_line(.Claude, plan_line)
	testing.expect_value(t, len(pe), 1)
	if len(pe) == 1 do testing.expect_value(t, pe[0].plan, "# Plan\n\n1. Do it")

	q_line := `{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu-3","name":"AskUserQuestion","input":{"questions":[{"question":"Which DB?","header":"Storage","multiSelect":false,"options":[{"label":"SQLite","description":"Local file"},{"label":"Postgres"}]},{"question":"Ship?","options":[]}]}}]}}`
	qe := agent_events_parse_line(.Claude, q_line)
	testing.expect_value(t, len(qe), 1)
	if len(qe) == 1 {
		testing.expect_value(t, len(qe[0].questions), 2)
		testing.expect_value(t, qe[0].questions[0].header, "Storage")
		testing.expect_value(t, len(qe[0].questions[0].options), 2)
		testing.expect_value(t, qe[0].questions[0].options[1].description, "Postgres")
		testing.expect_value(t, qe[0].questions[1].header, "Question 2")
	}

	res_line := `{"type":"result","subtype":"success","is_error":false,"result":"done","permission_denials":[{"tool_name":"Bash","tool_use_id":"tu-9","tool_input":{"command":"rm -rf build"}}]}`
	re := agent_events_parse_line(.Claude, res_line)
	testing.expect_value(t, len(re), 1)
	if len(re) == 1 {
		testing.expect_value(t, re[0].permissions[0].tool_name, "Bash")
		testing.expect_value(t, re[0].permissions[0].summary, "rm -rf build")
	}
	testing.expect_value(t, len(agent_events_parse_line(.Claude, `{"type":"result","permission_denials":[]}`)), 0)
	testing.expect_value(t, len(agent_events_parse_line(.Claude, `{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"hi"}}}`)), 0)

	cx_line := `{"type":"item.updated","item":{"id":"item_4","type":"todo_list","items":[{"text":"Plan","completed":true},{"text":"Edit","completed":false},{"text":"Verify","completed":false}]}}`
	ce := agent_events_parse_line(.Codex, cx_line)
	testing.expect_value(t, len(ce), 1)
	if len(ce) == 1 {
		testing.expect_value(t, ce[0].todos[0].status, Agent_Todo_Status.Completed)
		testing.expect_value(t, ce[0].todos[1].status, Agent_Todo_Status.In_Progress)
		testing.expect_value(t, ce[0].todos[2].status, Agent_Todo_Status.Pending)
	}

	// Store: latest todos replace, plan sticks, denials accumulate; the wire form round-trips.
	tid := "t-ae-test"
	agent_events_apply(tid, evs)
	agent_events_apply(tid, pe)
	agent_events_apply(tid, ce)
	st := agent_events_for_thread(tid)
	testing.expect(t, st != nil, "store entry")
	if st != nil {
		testing.expect_value(t, len(st.todos), 3)
		testing.expect_value(t, st.todos[0].text, "Plan")
		testing.expect_value(t, st.plan, "# Plan\n\n1. Do it")
		testing.expect_value(t, st.version, 3)
	}
	wire := strings.concatenate({`{"ev":"agent_event","thread_id":"t-ae-wire","provider":"claude","raw":`, res_line, "}"}, context.temp_allocator)
	wv, _ := json.parse(transmute([]u8)wire, allocator = context.temp_allocator)
	testing.expect(t, agent_events_ingest_wire(wv.(json.Object)), "wire ingest")
	ws := agent_events_for_thread("t-ae-wire")
	testing.expect(t, ws != nil && len(ws.permissions) == 1, "wire permission stored")
}
