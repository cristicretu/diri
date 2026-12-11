package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/posix"
import "core:testing"
import "core:time"

@(private = "file")
tk :: proc(ms: i64) -> time.Tick {
	return time.Tick{_nsec = 1_000_000_000 + ms * 1_000_000}
}

@(private = "file")
turn_fixture :: proc(effort: Effort_Level) -> Cua_Turn {
	ct: Cua_Turn
	ct.active = true
	ct.start = tk(0)
	ct.start_ms = 1_765_000_000_000
	ct.effort = effort
	ct.has_first = true
	ct.first = tk(500) // CLI up after 500 ms
	ct.idle_since = tk(500)
	return ct
}

@(test)
test_cua_turn_claude_stream_splits_model_and_tools :: proc(t: ^testing.T) {
	ct := turn_fixture(.High)
	lines := [?]struct { at: i64, line: string }{
		{600, `{"type":"assistant","message":{"content":[{"type":"text","text":"SECRET-REPLY let me look"}]},"session_id":"s"}`},
		{3500, `{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_1","name":"mcp__diri-computer-use__cua_open","input":{"url":"https://bank.example/SECRET-PATH"}}]}}`},
		{3500, `{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_1","name":"mcp__diri-computer-use__cua_open","input":{}}]}}`}, // repeated block
		{4100, `{"type":"user","message":{"content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"SECRET-PAGE-TEXT"}]}}`},
		{4200, `{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_sub","name":"Bash","input":{"command":"SECRET-CMD"}}]},"parent_tool_use_id":"toolu_x"}`}, // subagent: ignored
		{7100, `{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_2","name":"mcp__diri-computer-use__cua_act","input":{"actions":[{"op":"fill","text":"SECRET-TYPED"}]}},{"type":"tool_use","id":"toolu_3","name":"Bash","input":{"command":"ls"}}]}}`},
		{7300, `{"type":"user","message":{"content":[{"tool_use_id":"toolu_3","type":"tool_result","content":"x"}]}}`},
		{8100, `{"type":"user","message":{"content":[{"tool_use_id":"toolu_2","type":"tool_result","content":"SECRET-PAGE-TEXT"}]}}`},
		{10_000, `{"type":"result","result":"SECRET-REPLY done","duration_ms":10000}`},
	}
	for l in lines do cua_turn_line_at(&ct, .Claude, false, l.line, tk(l.at))
	out := cua_turn_json(&ct, "t-claude", "claude", "claude-opus-5-5", 7, "ok", tk(10_000))
	v, err := json.parse(transmute([]u8)strings.trim_space(out), allocator = context.temp_allocator)
	testing.expect(t, err == .None, out)
	o := v.(json.Object)
	f :: proc(o: json.Object, k: string) -> f64 {
		#partial switch x in o[k] {
		case json.Float:   return f64(x)
		case json.Integer: return f64(x)
		}
		return -1
	}
	testing.expect_value(t, f(o, "turn_ms"), 10_000)
	testing.expect_value(t, f(o, "startup_ms"), 500)
	// Tools ran 3500-4100 and 7100-8100: 1.6 s. Computer use alone the same span.
	testing.expect_value(t, f(o, "tool_ms"), 1600)
	testing.expect_value(t, f(o, "cua_ms"), 1600)
	testing.expect_value(t, f(o, "model_ms"), 10_000 - 500 - 1600)
	testing.expect_value(t, f(o, "tools"), 3)
	testing.expect_value(t, f(o, "cua_calls"), 2)
	testing.expect_value(t, json_obj_str(o, "effort", ""), "high")
	testing.expect_value(t, f(o, "turn"), 7)
	steps := o["steps"].(json.Array)
	testing.expect_value(t, len(steps), 3)
	s0 := steps[0].(json.Object)
	testing.expect_value(t, json_obj_str(s0, "tool", ""), "cua_open")
	testing.expect_value(t, f(s0, "think"), 3000) // CLI up at 500, tool call at 3500
	testing.expect_value(t, f(s0, "ms"), 600)
	s1 := steps[1].(json.Object)
	testing.expect_value(t, json_obj_str(s1, "tool", ""), "cua_act")
	testing.expect_value(t, f(s1, "think"), 3000)
	testing.expect_value(t, json_obj_str(steps[2].(json.Object), "tool", ""), "Bash")
	testing.expect_value(t, f(steps[2].(json.Object), "think"), 0) // started alongside cua_act
	for bad in ([?]string{"SECRET", "bank.example", `"ls"`}) {
		testing.expect(t, !strings.contains(out, bad), fmt.tprintf("turn line leaked %q", bad))
	}
}

@(test)
test_cua_turn_codex_and_acp_streams :: proc(t: ^testing.T) {
	ct := turn_fixture(.Default)
	cua_turn_line_at(&ct, .Codex, false, `{"type":"item.started","item":{"id":"item_1","type":"mcp_tool_call","server":"diri-computer-use","tool":"cua_observe","arguments":{"surface":"tab:1"}}}`, tk(1500))
	cua_turn_line_at(&ct, .Codex, false, `{"type":"item.completed","item":{"id":"item_1","type":"mcp_tool_call","server":"diri-computer-use","tool":"cua_observe","result":"SECRET"}}`, tk(1900))
	cua_turn_line_at(&ct, .Codex, false, `{"type":"item.completed","item":{"id":"item_2","type":"agent_message","text":"SECRET"}}`, tk(2500))
	out := cua_turn_json(&ct, "t-codex", "codex", "gpt-5.5", 1, "ok", tk(3000))
	testing.expect(t, strings.contains(out, `"cua_ms":400.0`) && strings.contains(out, `"tool":"cua_observe"`) && strings.contains(out, `"effort":"default"`), out)
	testing.expect(t, !strings.contains(out, "SECRET"))

	ac := turn_fixture(.Medium)
	cua_turn_line_at(&ac, .Gemini, true, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"c1","title":"cua_open (diri-computer-use MCP Server) https://SECRET","kind":"fetch","status":"in_progress"}}}`, tk(1000))
	cua_turn_line_at(&ac, .Gemini, true, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"c2","title":"rm -rf SECRET","kind":"execute","status":"in_progress"}}}`, tk(1100))
	cua_turn_line_at(&ac, .Gemini, true, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call_update","toolCallId":"c1","status":"completed"}}}`, tk(1300))
	cua_turn_line_at(&ac, .Gemini, true, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call_update","toolCallId":"c2","status":"failed"}}}`, tk(1600))
	aout := cua_turn_json(&ac, "t-acp", "gemini", "gemini-3-pro", 3, "ok", tk(2000))
	testing.expect(t, strings.contains(aout, `"tool_ms":600.0`) && strings.contains(aout, `"cua_ms":300.0`) && strings.contains(aout, `"tool":"execute"`), aout)
	testing.expect(t, !strings.contains(aout, "SECRET") && !strings.contains(aout, "rm"))
}

@(private = "file")
REPORT_FIXTURE :: `{"v":1,"k":"call","ts":1765000001000,"thread":"t-a","step":1,"tool":"cua_open","backend":"headless","origin":"https://example.com","ms":400,"ph":{"launch":300,"load":80,"script":20},"resp_b":2000,"tok":500,"ok":true,"ovh_us":8}
{"v":1,"k":"call","ts":1765000005000,"thread":"t-a","step":2,"tool":"cua_act","backend":"headless","ms":100,"ph":{"load":60,"script":30,"other":10},"resp_b":400,"tok":100,"ok":true,"ovh_us":6}
{"v":1,"k":"call","ts":1765000008000,"thread":"t-a","step":3,"tool":"cua_act","backend":"headless","ms":200,"ph":{"load":200},"resp_b":0,"tok":0,"ok":false,"err":"timeout"}
{"v":1,"k":"call","ts":1765000009000,"thread":"t-a","step":4,"tool":"cua_open","backend":"headless","ms":50,"ph":{"load":40,"script":10},"resp_b":1000,"tok":250,"ok":true}
{"v":1,"k":"turn","ts":1765000010000,"start":1765000000000,"thread":"t-a","provider":"claude","model":"claude-opus-5-5","effort":"high","turn":3,"outcome":"ok","turn_ms":10000,"startup_ms":1000,"model_ms":8000,"tool_ms":1000,"cua_ms":750,"tools":5,"cua_calls":4,"steps":[]}
{"v":1,"k":"turn","ts":1765000020000,"start":1765000012000,"thread":"t-b","provider":"codex","model":"gpt-5.5","effort":"low","turn":1,"outcome":"ok","turn_ms":8000,"startup_ms":500,"model_ms":7500,"tool_ms":0,"cua_ms":0,"tools":0,"cua_calls":0,"steps":[]}
not json
{"v":1,"k":"call","ts":1700000000000,"thread":"t-old","tool":"cua_open","backend":"extension","ms":9999,"ok":true}
`

@(test)
test_cua_report_math_on_fixture :: proc(t: ^testing.T) {
	calls := make([dynamic]Cua_Rep_Call, context.temp_allocator)
	turns := make([dynamic]Cua_Rep_Turn, context.temp_allocator)
	cua_report_parse(REPORT_FIXTURE, 1_764_999_000_000, "", &calls, &turns)
	testing.expect_value(t, len(calls), 4) // the old line is outside the window
	testing.expect_value(t, len(turns), 2)
	rep := cua_report_compute(calls[:], turns[:], "1d")

	testing.expect_value(t, rep.calls, 4)
	testing.expect_value(t, rep.turns, 1) // the Codex turn used no computer use
	testing.expect_value(t, rep.threads, 1)
	testing.expect_value(t, len(rep.tools), 2)
	act := rep.tools[0].tool == "cua_act" ? rep.tools[0] : rep.tools[1]
	open := rep.tools[0].tool == "cua_open" ? rep.tools[0] : rep.tools[1]
	testing.expect_value(t, act.calls, 2)
	testing.expect_value(t, act.p50_ms, 100)
	testing.expect_value(t, act.p90_ms, 200)
	testing.expect_value(t, act.errors, 1)
	testing.expect_value(t, open.p50_ms, 50)
	testing.expect_value(t, open.p90_ms, 400)

	testing.expect_value(t, rep.phase_ms["load"], 380)
	testing.expect_value(t, rep.phase_ms["launch"], 300)
	testing.expect_value(t, rep.model_ms, 8000)
	testing.expect_value(t, rep.cua_ms, 750)
	testing.expect_value(t, rep.other_tool_ms, 250)
	testing.expect_value(t, rep.startup_ms, 1000)
	testing.expect_value(t, rep.think_gap_ms, 2000) // 8 s of model time over 4 calls
	testing.expect_value(t, rep.effort, "high")
	testing.expect_value(t, rep.verdict, "80% of time is model thinking at High effort (claude-opus-5-5).")

	testing.expect_value(t, len(rep.slowest), 4)
	testing.expect_value(t, rep.slowest[0].ms, 400)
	testing.expect_value(t, rep.slowest[0].top_phase, "launch")
	testing.expect_value(t, rep.slowest[0].turn, 3)
	testing.expect_value(t, rep.slowest[0].step, 1)
	testing.expect_value(t, rep.slowest[1].err, "timeout")
	testing.expect_value(t, rep.slowest[1].step, 3)

	testing.expect_value(t, len(rep.failures), 1)
	testing.expect_value(t, rep.failures[0].key, "timeout")
	testing.expect_value(t, rep.sizes[0].tool, "cua_open")
	testing.expect_value(t, rep.sizes[0].p50_bytes, 1000)
	testing.expect_value(t, rep.sizes[0].p90_bytes, 2000)
	testing.expect_value(t, rep.overhead_us, 6)

	text := cua_report_text(&rep)
	testing.expect(t, strings.contains(text, "model 80%, computer use 8%, other tools 3%, startup 10%"), text)
	testing.expect(t, strings.contains(text, "timeout 1"))
	testing.expect(t, strings.count(text, "\n") < 30, "report should fit a terminal")

	// Without turns the verdict falls back to tool time.
	calls2 := make([dynamic]Cua_Rep_Call, context.temp_allocator)
	turns2 := make([dynamic]Cua_Rep_Turn, context.temp_allocator)
	cua_report_parse(REPORT_FIXTURE, 1_764_999_000_000, "t-a", &calls2, &turns2)
	rep2 := cua_report_compute(calls2[:], nil, "1d")
	testing.expect_value(t, rep2.verdict, "No agent turns in this window, so no model time. Of tool time, 51% is waiting for load.")

	ms, ok := cua_report_parse_since("12h")
	testing.expect(t, ok && ms == 12 * 3_600_000)
	_, bad := cua_report_parse_since("soon")
	testing.expect(t, !bad)
}

@(test)
test_cua_trace_append_rotates_and_is_owner_only :: proc(t: ^testing.T) {
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	dir := fmt.tprintf("%s/dct-daemon-%d/traces", len(tmp) > 0 ? tmp : "/tmp", posix.getpid())
	defer os.remove_all(dir)
	now := time.to_unix_seconds(time.now())
	today := cua_trace_local_day(now)
	_ = os.make_directory_all(dir)
	old := fmt.tprintf("%s/%s", dir, cua_trace_day_name(cua_trace_local_day(now - 15 * 86400)))
	_ = os.write_entire_file(old, transmute([]u8)string("{}\n"))
	testing.expect(t, cua_trace_append(dir, "{\"k\":\"turn\"}\n", now))
	path := fmt.tprintf("%s/%s", dir, cua_trace_day_name(today))
	testing.expect(t, os.exists(path))
	testing.expect(t, !os.exists(old))
	st: posix.stat_t
	_ = posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st)
	testing.expect_value(t, posix.mode_number(st.st_mode) & 0o777, u32(0o600))
	_ = posix.stat(strings.clone_to_cstring(dir, context.temp_allocator), &st)
	testing.expect_value(t, posix.mode_number(st.st_mode) & 0o777, u32(0o700))
	testing.expect_value(t, cua_trace_prune(dir, today, CUA_TRACE_KEEP_DAYS, 4, now), i64(0)) // today's file alone is over a 4-byte cap: kept, no room left
	testing.expect(t, os.exists(path))
}

@(test)
test_cua_report_tracks_apps_delivery_and_focus_steals :: proc(t: ^testing.T) {
	testing.expect_value(t, cua_trace_tool_of("mcp__diri-computer-use__cua_find"), "cua_find")
	testing.expect_value(t, cua_trace_tool_of("cua_close"), "cua_close")

	fixture := `{"v":1,"k":"call","ts":1765000001000,"thread":"t-1","step":1,"tool":"cua_observe","backend":"ax","app":"Finder","delivery":"ax_tree","ms":4,"resp_b":400,"tok":100,"ok":true}
{"v":1,"k":"call","ts":1765000002000,"thread":"t-1","step":2,"tool":"cua_act","backend":"ax","app":"Finder","delivery":"ax_press","verified":true,"ms":12,"resp_b":150,"tok":38,"ok":true}
{"v":1,"k":"call","ts":1765000003000,"thread":"t-1","step":3,"tool":"cua_act","backend":"ax","app":"Notes","delivery":"skylight_pid","focus":"restored","ms":18,"resp_b":160,"tok":40,"ok":true}
`
	calls := make([dynamic]Cua_Rep_Call, context.temp_allocator)
	turns := make([dynamic]Cua_Rep_Turn, context.temp_allocator)
	cua_report_parse(fixture, 1_764_999_000_000, "", &calls, &turns)
	testing.expect_value(t, len(calls), 3)
	rep := cua_report_compute(calls[:], turns[:], "1d")
	testing.expect_value(t, rep.focus_steals, 1)
	testing.expect_value(t, rep.verified, 1)
	testing.expect_value(t, len(rep.apps), 2)
	testing.expect_value(t, rep.apps[0].key, "Finder")
	testing.expect_value(t, rep.apps[0].count, 2)
	text := cua_report_text(&rep)
	testing.expect(t, strings.contains(text, "Apps          Finder 2, Notes 1"), text)
	testing.expect(t, strings.contains(text, "Delivery      "), text)
	testing.expect(t, strings.contains(text, "Focus steals  1"), text)
}
