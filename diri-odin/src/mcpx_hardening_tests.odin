package diri

// Hermetic unit tests for MCP gateway & ACP hardening:
//   1. Advertised MCP JSON Schema sanitizer (mcpx_schema.odin)
//   2. HTTP MCP over ACP stdio bridge & mcpCapabilities.http routing (mcpx_inject.odin, acp_driver.odin)
//   3. Tool exposure / tool_search gating, ranking, byte budget & session LRU (mcpx_exposure.odin)
//
// All tests use temp directories and tracking allocators to verify zero memory leaks.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

// ── 1. Schema sanitizer tests ────────────────────────────────────────────────

@(test)
test_mcpx_schema_sanitizer_t3_parity :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
	}
	ta := mem.tracking_allocator(&track)

	// (a) Missing / null / non-object top-level schema -> valid empty object schema.
	for bad_raw in ([?]string{`null`, `"string"`, `42`, `{"type":"string"}`, `{"type":["object","null"],"$schema":"https://json-schema.org/draft/2020-12/schema","required":[]}`}) {
		out := mcpx_sanitize_input_schema_json(bad_raw, ta)
		defer delete(out, ta)
		v, err := json.parse(transmute([]u8)out, parse_integers = true, allocator = context.temp_allocator)
		testing.expect_value(t, err, json.Error.None)
		o := v.(json.Object)
		testing.expect_value(t, json_obj_str(o, "type"), "object")
		_, has_props := o["properties"].(json.Object)
		testing.expect(t, has_props, "top-level properties must be an object")
		testing.expect(t, !("$schema" in o), "$schema stripped")
		testing.expect(t, !("required" in o), "empty required stripped")
	}

	// (b) T3 Code parity: drops JSON noise, strips optional null & json-string fallback,
	// keeps required null, strips non-string/empty enums, merges tagged union, prefers object map.
	complex_raw := `{
		"$schema": "http://json-schema.org/draft-07/schema#",
		"type": "object",
		"additionalProperties": true,
		"properties": {
			"threadId": {"anyOf": [{"type": "string"}, {"type": "null"}], "nullable": true},
			"beforeRunId": {"type": ["string", "null"]},
			"limit": {"type": "integer", "minimum": -9007199254740991, "maximum": 9007199254740991},
			"bounded": {"type": "integer", "minimum": 1, "maximum": 100},
			"badEnum": {"type": "integer", "enum": [1, 2, 3]},
			"emptyEnum": {"type": "string", "enum": []},
			"goodEnum": {"type": "string", "enum": ["a", "b"]},
			"every": {
				"anyOf": [
					{"type": "object", "properties": {"ms": {"type": "integer"}}, "required": ["ms"]},
					{"type": "string", "contentMediaType": "application/json"}
				]
			},
			"target": {
				"anyOf": [
					{"type": "null"},
					{"type": "object", "properties": {"kind": {"const": "url"}, "url": {"type": "string"}}, "required": ["kind", "url"]},
					{"type": "object", "properties": {"kind": {"const": "number"}, "number": {"type": "integer"}}, "required": ["kind", "number"]}
				]
			},
			"options": {
				"description": "Key-value overrides.",
				"oneOf": [
					{"type": "object", "additionalProperties": {"type": "string"}},
					{"type": "array", "items": {"type": "object", "properties": {"k": {"type": "string"}}}}
				]
			}
		},
		"required": ["beforeRunId", "every", "beforeRunId", 123]
	}`

	out := mcpx_sanitize_input_schema_json(complex_raw, ta)
	defer delete(out, ta)
	v, err := json.parse(transmute([]u8)out, parse_integers = true, allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	root := v.(json.Object)
	testing.expect_value(t, json_obj_str(root, "type"), "object")
	testing.expect(t, !("$schema" in root))
	testing.expect(t, !("additionalProperties" in root))

	// Required deduplicated and non-strings removed.
	req := root["required"].(json.Array)
	testing.expect_value(t, len(req), 2)

	props := root["properties"].(json.Object)

	// Optional nullable -> unwrapped to plain string, nullable stripped.
	tid := props["threadId"].(json.Object)
	testing.expect_value(t, json_obj_str(tid, "type"), "string")
	testing.expect(t, !("anyOf" in tid) && !("nullable" in tid))

	// Required array-type ["string","null"] -> normalized to anyOf [{type:string},{type:null}] (no array type).
	brid := props["beforeRunId"].(json.Object)
	testing.expect(t, !("type" in brid))
	brid_any := brid["anyOf"].(json.Array)
	testing.expect_value(t, len(brid_any), 2)

	// Safe integer bounds stripped; real bounds preserved.
	lim := props["limit"].(json.Object)
	testing.expect(t, !("minimum" in lim) && !("maximum" in lim))
	bnd := props["bounded"].(json.Object)
	testing.expect(t, ("minimum" in bnd) && ("maximum" in bnd))

	// Non-string and empty enums stripped; string enums kept.
	testing.expect(t, !("enum" in props["badEnum"].(json.Object)))
	testing.expect(t, !("enum" in props["emptyEnum"].(json.Object)))
	testing.expect_value(t, len(props["goodEnum"].(json.Object)["enum"].(json.Array)), 2)

	// application/json string fallback stripped -> unwrapped to object.
	every := props["every"].(json.Object)
	testing.expect_value(t, json_obj_str(every, "type"), "object")
	testing.expect(t, !("anyOf" in every))

	// Tagged union (const -> enum) merged into one flat object with kind enum ["url", "number"].
	tgt := props["target"].(json.Object)
	testing.expect_value(t, json_obj_str(tgt, "type"), "object")
	testing.expect(t, !("anyOf" in tgt))
	tgt_props := tgt["properties"].(json.Object)
	kind_enum := tgt_props["kind"].(json.Object)["enum"].(json.Array)
	testing.expect_value(t, len(kind_enum), 2)
	testing.expect(t, "url" in tgt_props && "number" in tgt_props)
	tgt_req := tgt["required"].(json.Array)
	testing.expect_value(t, len(tgt_req), 1)
	testing.expect_value(t, string(tgt_req[0].(json.String)), "kind")

	// Array-or-object union prefers object map and preserves parent description.
	opts := props["options"].(json.Object)
	testing.expect_value(t, json_obj_str(opts, "type"), "object")
	testing.expect_value(t, json_obj_str(opts, "description"), "Key-value overrides.")
	testing.expect(t, !("anyOf" in opts) && !("oneOf" in opts) && !("items" in opts))

	// (c) Top-level oneOf/allOf flattened cleanly (Claude/Gemini forbid top-level combinators).
	top_union := `{
		"allOf": [
			{"type": "object", "properties": {"a": {"type": "string"}}, "required": ["a"]},
			{"type": "object", "properties": {"b": {"type": "integer"}}, "required": ["b"]}
		]
	}`
	out_u := mcpx_sanitize_input_schema_json(top_union, ta)
	defer delete(out_u, ta)
	vu, erru := json.parse(transmute([]u8)out_u, parse_integers = true, allocator = context.temp_allocator)
	testing.expect_value(t, erru, json.Error.None)
	ou := vu.(json.Object)
	testing.expect_value(t, json_obj_str(ou, "type"), "object")
	testing.expect(t, !("allOf" in ou))
	up := ou["properties"].(json.Object)
	testing.expect(t, "a" in up && "b" in up)

	// An array that doesn't say what it holds gets an empty `items`, wherever it is.
	for raw in ([?]string{
		`{"type":"object","properties":{"a":{"type":"array"}}}`,
		`{"type":"object","properties":{"a":{"type":["array","null"]}}}`,
		`{"type":"object","properties":{"a":{"type":["array","string"]}}}`,
		`{"type":"object","properties":{"a":{"anyOf":[{"type":"array"},{"type":"string"}]}}}`,
		`{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"array"}}}}}`,
	}) {
		fixed := mcpx_sanitize_input_schema_json(raw, ta)
		defer delete(fixed, ta)
		testing.expect(t, strings.contains(fixed, `"items":{}`), fixed)
	}
	kept := mcpx_sanitize_input_schema_json(`{"type":"object","properties":{"a":{"type":"array","items":{"type":"string"}}}}`, ta)
	defer delete(kept, ta)
	testing.expect(t, strings.contains(kept, `"items":{"type":"string"}`), kept)

	// (d) mcpx_sanitize_tool_object injects default inputSchema if absent.
	tv, _ := json.parse_string(`{"name":"ping","description":"Ping server"}`, allocator = context.temp_allocator)
	san_tool := mcpx_sanitize_tool_object(tv.(json.Object), ta)
	defer json.destroy_value(san_tool, ta)
	san_schema := san_tool["inputSchema"].(json.Object)
	testing.expect_value(t, json_obj_str(san_schema, "type"), "object")
	_, ok_p := san_schema["properties"].(json.Object)
	testing.expect(t, ok_p)
}

// ── 2. HTTP MCP over ACP stdio bridge & capability routing tests ─────────────

@(test)
test_mcpx_acp_http_vs_stdio_routing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	plan := Mcpx_Plan{
		port    = 48123,
		token   = "dmcp1.s1.abcd",
		servers = []Mcpx_Plan_Server{{slug = "linear", name = "Linear"}, {slug = "sentry", name = "Sentry"}},
	}

	// Stdio-only ACP agent (can_mcp_http == false): must bridge via --mcp-proxy, never send type:"http".
	stdio_entries := mcpx_acp_entries_for_caps(&plan, "/app/diri-odin", false)
	testing.expect(t, strings.contains(stdio_entries, `"--mcp-proxy","linear"`))
	testing.expect(t, strings.contains(stdio_entries, `"--mcp-proxy","sentry"`))
	testing.expect(t, !strings.contains(stdio_entries, `"type":"http"`))

	// HTTP-capable ACP agent (can_mcp_http == true): uses native Streamable HTTP entries.
	http_entries := mcpx_acp_entries_for_caps(&plan, "/app/diri-odin", true)
	testing.expect(t, strings.contains(http_entries, `"type":"http","name":"linear","url":"http://127.0.0.1:48123/mcp/linear"`))
	testing.expect(t, strings.contains(http_entries, `"Authorization","value":"Bearer dmcp1.s1.abcd"`))
	testing.expect(t, !strings.contains(http_entries, `"--mcp-proxy"`))

	// Acp_Run switches transport based on negotiated can_mcp_http.
	r := Acp_Run{
		mcp_exe         = "/app/diri-odin",
		mcp_sock        = "/tmp/d.sock",
		mcp_shared      = stdio_entries,
		mcp_shared_http = http_entries,
		can_mcp_http    = false,
	}
	s_stdio := acp_mcp_servers(&r, "t-1")
	testing.expect(t, strings.contains(s_stdio, `"--mcp-proxy","linear"`), "stdio-only ACP uses bridge")
	testing.expect(t, !strings.contains(s_stdio, `"type":"http"`), "stdio-only ACP omits HTTP entries")

	r.can_mcp_http = true
	s_http := acp_mcp_servers(&r, "t-1")
	testing.expect(t, strings.contains(s_http, `"type":"http","name":"linear"`), "HTTP-capable ACP uses native HTTP")
	testing.expect(t, !strings.contains(s_http, `"--mcp-proxy"`), "HTTP-capable ACP skips stdio bridge")

	// Direct arbitrary HTTP/SSE URL bridged over stdio.
	direct := mcpx_acp_http_bridge_entry("custom-http", "https://mcp.example.com/mcp", "tok-1", "/app/diri-odin")
	dv, derr := json.parse(transmute([]u8)direct, allocator = context.temp_allocator)
	testing.expect_value(t, derr, json.Error.None)
	dobj := dv.(json.Object)
	testing.expect_value(t, json_obj_str(dobj, "name"), "custom-http")
	testing.expect_value(t, json_obj_str(dobj, "command"), "/app/diri-odin")
	testing.expect(t, strings.contains(direct, `"DIRI_MCP_URL","value":"https://mcp.example.com/mcp"`))
	testing.expect(t, strings.contains(direct, `"DIRI_MCP_TOKEN","value":"tok-1"`))
}

@(test)
test_mcpx_bridge_session_sse_and_errors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
	}
	context.allocator = mem.tracking_allocator(&track)

	Mock_Call :: struct {
		method:      string,
		url:         string,
		has_auth:    bool,
		session_id:  string,
		proto_ver:   string,
		mcp_method:  string,
		mcp_name:    string,
		exposure:    string,
	}
	Mock_State :: struct {
		calls: [dynamic]Mock_Call,
		mode:  int, // 0=init json, 1=202 notif, 2=sse tools/list, 3=http 500 text, 4=reinit, 5=delete
	}
	ms: Mock_State
	defer {
		for c in ms.calls {
			delete(c.method); delete(c.url); delete(c.session_id); delete(c.proto_ver)
			delete(c.mcp_method); delete(c.mcp_name); delete(c.exposure)
		}
		delete(ms.calls)
	}

	mock_send :: proc(user: rawptr, method, url: string, headers: []string, body: string, timeout_s: int, on_sse: Mcpx_Sse_Fn, sse_user: rawptr) -> Mcpx_Http_Resp {
		st := (^Mock_State)(user)
		mc := Mock_Call{method = strings.clone(method), url = strings.clone(url)}
		for h in headers {
			if strings.has_prefix(h, "Authorization: Bearer ") do mc.has_auth = true
			if strings.has_prefix(h, "Mcp-Session-Id: ") do mc.session_id = strings.clone(h[len("Mcp-Session-Id: "):])
			if strings.has_prefix(h, "MCP-Protocol-Version: ") do mc.proto_ver = strings.clone(h[len("MCP-Protocol-Version: "):])
			if strings.has_prefix(h, "Mcp-Method: ") do mc.mcp_method = strings.clone(h[len("Mcp-Method: "):])
			if strings.has_prefix(h, "Mcp-Name: ") do mc.mcp_name = strings.clone(h[len("Mcp-Name: "):])
			if strings.has_prefix(h, "X-Diri-Tool-Exposure: ") do mc.exposure = strings.clone(h[len("X-Diri-Tool-Exposure: "):])
		}
		append(&st.calls, mc)
		_ = body; _ = timeout_s

		if method == "DELETE" {
			return Mcpx_Http_Resp{status = 200}
		}
		ha := runtime.heap_allocator()
		switch st.mode {
		case 0:
			return Mcpx_Http_Resp{
				status  = 200,
				headers = strings.clone("Mcp-Session-Id: sess-abc\r\nContent-Type: application/json\r\n", ha),
				body    = strings.clone(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{}}}`, ha),
			}
		case 1:
			return Mcpx_Http_Resp{status = 202}
		case 2:
			if on_sse != nil {
				_ = on_sse(sse_user, Mcpx_Sse_Event{event = "message", data = `{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"echo"}]}}`})
			}
			return Mcpx_Http_Resp{
				status  = 200,
				headers = strings.clone("Content-Type: text/event-stream\r\n", ha),
			}
		case 3:
			return Mcpx_Http_Resp{
				status = 500,
				body   = strings.clone("internal gateway error", ha),
			}
		case 4:
			return Mcpx_Http_Resp{
				status  = 200,
				headers = strings.clone("Mcp-Session-Id: sess-new\r\n", ha),
				body    = strings.clone(`{"jsonrpc":"2.0","id":9,"result":{"protocolVersion":"2025-06-18"}}`, ha),
			}
		}
		return Mcpx_Http_Resp{status = -1}
	}

	b := Mcpx_Bridge{
		endpoint       = strings.clone("http://127.0.0.1:49999/mcp/linear"),
		endpoint_fixed = true,
		token          = strings.clone("tok-secret"),
		tool_exposure  = strings.clone("deferred"),
		send_fn        = mock_send,
		send_user      = &ms,
	}
	defer mcpx_bridge_destroy(&b)

	// 1. Parse error on malformed JSON line.
	r_bad := make([dynamic]string, 0, 2, context.temp_allocator)
	mcpx_bridge_step(&b, `{not valid json`, &r_bad, context.temp_allocator)
	testing.expect_value(t, len(r_bad), 1)
	testing.expect(t, strings.contains(r_bad[0], "-32700"))

	// 2. initialize negotiates Mcp-Session-Id and MCP-Protocol-Version.
	ms.mode = 0
	r_init := make([dynamic]string, 0, 2, context.temp_allocator)
	mcpx_bridge_step(&b, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`, &r_init, context.temp_allocator)
	testing.expect_value(t, len(r_init), 1)
	testing.expect_value(t, b.session_id, "sess-abc")
	testing.expect_value(t, b.protocol_version, "2025-06-18")
	testing.expect(t, ms.calls[0].has_auth && ms.calls[0].session_id == "" && ms.calls[0].exposure == "deferred")

	// 3. Notification (no top-level id, even if params has "id") gets 202 and 0 stdout replies.
	ms.mode = 1
	r_notif := make([dynamic]string, 0, 2, context.temp_allocator)
	mcpx_bridge_step(&b, `{"jsonrpc":"2.0","method":"notifications/initialized","params":{"id":99}}`, &r_notif, context.temp_allocator)
	testing.expect_value(t, len(r_notif), 0)
	testing.expect_value(t, ms.calls[1].session_id, "sess-abc")
	testing.expect_value(t, ms.calls[1].proto_ver, "2025-06-18")

	// 4. SSE response to tools/call unpacks JSON-RPC event and forwards Mcp-Method/Mcp-Name headers.
	ms.mode = 2
	r_sse := make([dynamic]string, 0, 2, context.temp_allocator)
	mcpx_bridge_step(&b, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo"}}`, &r_sse, context.temp_allocator)
	testing.expect_value(t, len(r_sse), 1)
	testing.expect(t, strings.contains(r_sse[0], `"echo"`))
	testing.expect_value(t, ms.calls[2].mcp_method, "tools/call")
	testing.expect_value(t, ms.calls[2].mcp_name, "echo")

	// 5. Non-2xx plain-text HTTP 500 synthesizes clean -32603 JSON-RPC error.
	ms.mode = 3
	r_err := make([dynamic]string, 0, 2, context.temp_allocator)
	mcpx_bridge_step(&b, `{"jsonrpc":"2.0","id":3,"method":"tools/list"}`, &r_err, context.temp_allocator)
	testing.expect_value(t, len(r_err), 1)
	testing.expect(t, strings.contains(r_err[0], `"id":3`) && strings.contains(r_err[0], "HTTP 500"))

	// 6. Re-initialize clears previous Mcp-Session-Id before POSTing.
	ms.mode = 4
	r_re := make([dynamic]string, 0, 2, context.temp_allocator)
	mcpx_bridge_step(&b, `{"jsonrpc":"2.0","id":9,"method":"initialize","params":{}}`, &r_re, context.temp_allocator)
	testing.expect_value(t, ms.calls[4].session_id, "")
	testing.expect_value(t, b.session_id, "sess-new")

	// 7. Close sends DELETE with Mcp-Session-Id and clears session_id.
	mcpx_bridge_close(&b)
	testing.expect_value(t, ms.calls[5].method, "DELETE")
	testing.expect_value(t, ms.calls[5].session_id, "sess-new")
	testing.expect_value(t, b.session_id, "")
}

// ── 3. Tool exposure / tool_search gating, ranking & budget tests ────────────

@(test)
test_mcpx_tool_exposure_gating_and_search :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
	}
	ta := mem.tracking_allocator(&track)

	// (a) Threshold gating logic (> 24 tools auto-activates compact mode; manual choice overrides).
	cfg := Mcpx_Config{}
	c1, a1 := mcpx_exposure_effective(&cfg, 24)
	testing.expect(t, !c1 && !a1, "24 tools stays direct")
	c2, a2 := mcpx_exposure_effective(&cfg, 25)
	testing.expect(t, c2 && a2, "25 tools auto-gates to compact")
	cfg.compact_manual = true
	cfg.compact = false
	c3, a3 := mcpx_exposure_effective(&cfg, 80)
	testing.expect(t, !c3 && !a3, "manual opt-out overrides auto-gating")
	cfg.compact = true
	c4, a4 := mcpx_exposure_effective(&cfg, 3)
	testing.expect(t, c4 && !a4, "manual opt-in forces compact")

	// (b) Ranked search scoring + MAX_RESULTS cap + omission notice.
	tools := make([dynamic]Mcpx_Searchable_Tool, 0, 16, context.temp_allocator)
	append(&tools, Mcpx_Searchable_Tool{
		server = "linear", server_name = "Linear", name = "list_issues",
		description = "Read issues in a team.", input_schema_json = `{"type":"object","properties":{"team":{"type":"string"}}}`,
	})
	append(&tools, Mcpx_Searchable_Tool{
		server = "linear", server_name = "Linear", name = "issue_create",
		description = "Create a new Linear issue.", input_schema_json = `{"type":"object","properties":{"title":{"type":"string"}}}`,
	})
	append(&tools, Mcpx_Searchable_Tool{
		server = "slack", server_name = "Slack", name = "issue",
		description = "Exact tool name match.", input_schema_json = `{"type":"object","properties":{}}`,
	})
	for i in 0 ..< 12 {
		append(&tools, Mcpx_Searchable_Tool{
			server = "github", server_name = "GitHub",
			name = fmt.tprintf("gh_issue_extra_%d", i),
			description = "GitHub issue helper.",
			input_schema_json = `{"type":"object","properties":{}}`,
		})
	}

	res_json, matched := mcpx_exposure_search_json(tools[:], "issue", allocator = ta)
	defer {
		delete(res_json, ta)
		for k in matched do delete(k, ta)
		delete(matched, ta)
	}
	rv, rerr := json.parse(transmute([]u8)res_json, parse_integers = true, allocator = context.temp_allocator)
	testing.expect_value(t, rerr, json.Error.None)
	ro := rv.(json.Object)
	rtools := ro["tools"].(json.Array)
	testing.expect_value(t, len(rtools), MCPX_TOOL_SEARCH_MAX_RESULTS)
	// Exact name "issue" (+100) ranks #1; prefix "issue_create" (+3, prefixed) ranks #2.
	testing.expect_value(t, json_obj_str(rtools[0].(json.Object), "name"), "issue")
	testing.expect_value(t, json_obj_str(rtools[1].(json.Object), "name"), "issue_create")
	testing.expect_value(t, json_obj_int(ro, "omitted"), 5)
	testing.expect(t, strings.contains(json_obj_str(ro, "notice"), "5 omitted"))

	// (c) 8 KB byte budget gracefully drops huge schema without truncating JSON.
	huge_pad := strings.repeat("x", 9_000, context.temp_allocator)
	huge_schema := fmt.tprintf(`{{"type":"object","properties":{{"p":{{"type":"string","description":"%s"}}}}}}`, huge_pad)
	big_tools := []Mcpx_Searchable_Tool{
		{server = "big", server_name = "Big", name = "big_op", description = "Big operation", input_schema_json = huge_schema},
	}
	big_res, big_keys := mcpx_exposure_search_json(big_tools, "big_op", allocator = ta)
	defer {
		delete(big_res, ta)
		for k in big_keys do delete(k, ta)
		delete(big_keys, ta)
	}
	testing.expect(t, len(big_res) <= MCPX_TOOL_SEARCH_MAX_BYTES, "response respects 8 KB byte budget")
	bv, berr := json.parse(transmute([]u8)big_res, allocator = context.temp_allocator)
	testing.expect_value(t, berr, json.Error.None)
	b0 := bv.(json.Object)["tools"].(json.Array)[0].(json.Object)
	testing.expect(t, !("inputSchema" in b0), "oversized schema dropped to fit budget")

	// (d) Per-session exposure store LRU eviction + zero leaks.
	store: Mcpx_Exposure_Store
	defer mcpx_exposure_store_destroy(&store, ta)
	mcpx_exposure_store_record(&store, "s1", {"linear/list_issues"}, max_sessions = 3, allocator = ta)
	mcpx_exposure_store_record(&store, "s2", {"slack/post"}, max_sessions = 3, allocator = ta)
	mcpx_exposure_store_record(&store, "s3", {"github/pr"}, max_sessions = 3, allocator = ta)
	// Refresh s1 so s2 becomes the oldest.
	mcpx_exposure_store_record(&store, "s1", {"linear/create"}, max_sessions = 3, allocator = ta)
	mcpx_exposure_store_record(&store, "s4", {"sentry/events"}, max_sessions = 3, allocator = ta)
	testing.expect_value(t, mcpx_exposure_store_count(&store), 3)
	testing.expect(t, mcpx_exposure_store_is_listed(&store, "s1", "linear/list_issues"))
	testing.expect(t, mcpx_exposure_store_is_listed(&store, "s1", "linear/create"))
	testing.expect(t, !mcpx_exposure_store_is_listed(&store, "s2", "slack/post"), "oldest session s2 evicted")
	testing.expect(t, mcpx_exposure_store_is_listed(&store, "s4", "sentry/events"))
}

@(test)
test_mcpx_inject_auto_compact_above_threshold :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("/tmp/diri-mcpx-auto-compact-%d", diri_getpid())
	_ = os.remove_all(dir)
	_ = os.make_directory(dir)
	defer _ = os.remove_all(dir)

	key: [32]u8
	testing.expect(t, mcpx_key_load(dir, &key, true))
	testing.expect(t, mcpx_write_private(mcpx_gateway_file(dir), `{"version":1,"port":45679}` + "\n"))

	c: Mcpx_Config
	defer mcpx_config_destroy(&c)
	append(&c.servers,
		Mcpx_Server{id = strings.clone("m1"), name = strings.clone("Slack"), slug = strings.clone("slack"), url = strings.clone("https://mcp.slack.com/mcp"), enabled = true, cached_tools = 14},
		Mcpx_Server{id = strings.clone("m2"), name = strings.clone("Linear"), slug = strings.clone("linear"), url = strings.clone("https://mcp.linear.app/mcp"), enabled = true, cached_tools = 16},
	)
	testing.expect(t, mcpx_config_save(dir, &c))

	prev_probe := g_mcpx_inject_no_probe
	g_mcpx_inject_no_probe = true
	defer g_mcpx_inject_no_probe = prev_probe

	// 14 + 16 = 30 > 24 -> auto-compact activates, collapsing shared pool to "diri-tools".
	plan, ok := mcpx_inject_plan("s-auto", dir)
	testing.expect(t, ok)
	testing.expect(t, plan.compact && plan.auto_compact, "30 tools auto-enables compact mode")
	testing.expect_value(t, plan.total_tools, 30)
	testing.expect_value(t, len(plan.servers), 1)
	testing.expect_value(t, plan.servers[0].slug, "diri-tools")

	// Core Diri MCP config stays eager alongside diri-tools when spliced.
	base_claude := mcp_build_claude_config_json("/app/diri-odin", "/tmp/d.sock", "s-auto", context.temp_allocator)
	spliced := mcpx_splice(base_claude, mcpx_claude_entries(&plan))
	sv, serr := json.parse(transmute([]u8)spliced, allocator = context.temp_allocator)
	testing.expect_value(t, serr, json.Error.None)
	m := sv.(json.Object)["mcpServers"].(json.Object)
	testing.expect(t, "diri" in m && "diri-tools" in m && !("slack" in m) && !("linear" in m))

	// Explicit user override (compact_manual = true, compact = false) restores per-server listing.
	c.compact_manual = true
	c.compact = false
	testing.expect(t, mcpx_config_save(dir, &c))
	plan2, ok2 := mcpx_inject_plan("s-auto", dir)
	testing.expect(t, ok2)
	testing.expect(t, !plan2.compact && !plan2.auto_compact, "manual opt-out disables auto-compact")
	testing.expect_value(t, len(plan2.servers), 2)
}

@(test)
test_mcpx_deferred_rpc_mode :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Deferred exposure header advertises tool_search + tool_call; default advertises find_tools + call_tool.
	_, rep_def := mcpx_rpc("s-def", "", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, "deferred")
	testing.expect(t, strings.contains(rep_def, `"tool_search"`) && strings.contains(rep_def, `"tool_call"`), rep_def)

	_, rep_cmp := mcpx_rpc("s-cmp", "", `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`)
	testing.expect(t, strings.contains(rep_cmp, `"find_tools"`) && strings.contains(rep_cmp, `"call_tool"`), rep_cmp)
}

@(test)
test_mcpx_acp_init_parses_mcp_capabilities :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Verify snake_case and camelCase mcpCapabilities parsing + end-to-end session/new mcpServers selection.
	d := Daemon{listen_fd = -1}
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)

	run_init :: proc(d: ^Daemon, init_resp: string, mcp_shared, mcp_shared_http: string) -> (can_http: bool, can_sse: bool, sent: string) {
		job := new(Daemon_Job)
		defer {
			acp_run_free(job)
			delete(job.thread_id)
			free(job)
		}
		job.thread_id = strings.clone("t-cap")
		job.stdin_fd = -1
		r := new(Acp_Run)
		r.phase = Acp_Init{id = 1}
		r.mcp_exe = strings.clone("/app/diri-odin")
		r.mcp_sock = strings.clone("/tmp/diri.sock")
		r.mcp_shared = strings.clone(mcp_shared)
		r.mcp_shared_http = strings.clone(mcp_shared_http)
		job.acp = r
		acp_job_line(d, job, init_resp)
		return r.can_mcp_http, r.can_mcp_sse, strings.clone(acp_mcp_servers(r, "t-cap"), context.temp_allocator)
	}

	plan := Mcpx_Plan{port = 49123, token = "dmcp1.t-cap.sig", servers = []Mcpx_Plan_Server{{slug = "linear", name = "Linear"}}}
	stdio_s := mcpx_acp_entries(&plan, "/app/diri-odin")
	http_s := mcpx_acp_http_entries(&plan)

	// 1. Agent without mcpCapabilities.http -> stdio bridge only.
	h1, s1, m1 := run_init(&d, `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}`, stdio_s, http_s)
	testing.expect(t, !h1 && !s1)
	testing.expect(t, strings.contains(m1, `"--mcp-proxy","linear"`) && !strings.contains(m1, `"type":"http"`))

	// 2. Agent advertising mcpCapabilities.http: true -> native HTTP MCP entries.
	h2, s2, m2 := run_init(&d, `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"mcpCapabilities":{"http":true,"sse":true}}}}`, stdio_s, http_s)
	testing.expect(t, h2 && s2)
	testing.expect(t, strings.contains(m2, `"type":"http","name":"linear"`) && !strings.contains(m2, `"--mcp-proxy"`))

	// 3. Snake-case mcp_capabilities.http: true also supported.
	h3, s3, _ := run_init(&d, `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"mcp_capabilities":{"http":true,"sse":false}}}}`, stdio_s, http_s)
	testing.expect(t, h3 && !s3)
}

@(test)
test_mcpx_builtin_diri_schemas_clean :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	raw := mcp_build_tools_list_json(context.temp_allocator)
	v, err := json.parse(transmute([]u8)raw, parse_integers = true, allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	tools := v.(json.Object)["tools"].(json.Array)
	testing.expect(t, len(tools) > 20)
	for item in tools {
		to := item.(json.Object)
		san := mcpx_sanitize_tool_object(to, context.temp_allocator)
		so := san["inputSchema"].(json.Object)
		testing.expect_value(t, json_obj_str(so, "type"), "object")
		_, has_p := so["properties"].(json.Object)
		testing.expect(t, has_p, json_obj_str(to, "name"))
	}
}
