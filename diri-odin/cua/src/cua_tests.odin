package cua

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// DIRI-CUA DETERMINISTIC UNIT TESTS (Zero-leak verified by Odin tracking alloc)
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_parse_motor_mode :: proc(t: ^testing.T) {
	testing.expect_value(t, parse_motor_mode("biometric"), Motor_Mode.Biometric)
	testing.expect_value(t, parse_motor_mode(" HUMAN "), Motor_Mode.Biometric)
	testing.expect_value(t, parse_motor_mode("organic"), Motor_Mode.Biometric)
	testing.expect_value(t, parse_motor_mode("max"), Motor_Mode.Max)
	testing.expect_value(t, parse_motor_mode(""), Motor_Mode.Max)
	testing.expect_value(t, parse_motor_mode("nonsense"), Motor_Mode.Max)
}

@(test)
test_motor_mode_native_roundtrip :: proc(t: ^testing.T) {
	prev := cua_hal_get_motor()
	defer cua_hal_set_motor(prev)
	cua_hal_set_motor(i32(Motor_Mode.Biometric))
	testing.expect_value(t, cua_hal_get_motor(), i32(Motor_Mode.Biometric))
	cua_hal_set_motor(99)
	testing.expect_value(t, cua_hal_get_motor(), i32(Motor_Mode.Biometric))
	cua_hal_set_motor(i32(Motor_Mode.Max))
	testing.expect_value(t, cua_hal_get_motor(), i32(Motor_Mode.Max))
}

@(test)
test_motor_profile_invariants :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		err_buf: [160]u8
		ok := cua_hal_motor_selftest(&err_buf[0], i32(len(err_buf)))
		testing.expect(t, ok, cstr_buf_to_string(err_buf[:]))
	}
}

@(test)
test_mcp_motor_dispatch_and_schema :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	// 1. Verify tools/list JSON-RPC response is valid JSON and exposes `motor` on `cua_act`.
	raw, has_list := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, context.temp_allocator)
	testing.expect(t, has_list, "tools/list must return a response")
	val, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	testing.expect_value(t, perr, json.Error.None)
	root, ok_root := val.(json.Object)
	testing.expect(t, ok_root, "tools/list must be JSON object")
	res, ok_res := root["result"].(json.Object)
	testing.expect(t, ok_res, "tools/list must contain result object")
	tools, ok_tools := res["tools"].(json.Array)
	testing.expect(t, ok_tools, "tools/list result must contain tools array")
	found_motor := false
	for tv in tools {
		tobj, ok_t := tv.(json.Object)
		if !ok_t || jstr(tobj, "name") != "cua_act" do continue
		schema, ok_s := tobj["inputSchema"].(json.Object)
		if !ok_s do continue
		props, ok_p := schema["properties"].(json.Object)
		if !ok_p do continue
		if _, has_m := props["motor"]; has_m do found_motor = true
	}
	testing.expect(t, found_motor, "cua_act schema must expose motor property")

	// 2. Verify mcp_dispatch_tool restores motor mode after call (including on error and whitespace).
	prev := cua_hal_get_motor()
	defer cua_hal_set_motor(prev)
	cua_hal_set_motor(i32(Motor_Mode.Max))

	v_bio, _ := json.parse(transmute([]u8)string(`{"motor":"biometric"}`), allocator = context.temp_allocator)
	_, _ = mcp_dispatch_tool(&ctx, "unknown_tool_for_motor_restore_test", v_bio.(json.Object), context.temp_allocator)
	testing.expect_value(t, cua_hal_get_motor(), i32(Motor_Mode.Max))

	// Blank/whitespace motor must NOT clobber an active process default of Biometric.
	cua_hal_set_motor(i32(Motor_Mode.Biometric))
	v_ws, _ := json.parse(transmute([]u8)string(`{"motor":"   "}`), allocator = context.temp_allocator)
	_, _ = mcp_dispatch_tool(&ctx, "unknown_tool_for_motor_restore_test", v_ws.(json.Object), context.temp_allocator)
	testing.expect_value(t, cua_hal_get_motor(), i32(Motor_Mode.Biometric))
}

@(test)
test_tree_compaction_and_incremental_diff :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [4]Ui_Node{
		// Empty generic container should be pruned!
		{role = .Generic, bounds = {0, 0, 1, 1}, label = "", native_id = 1},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.2, 0.3, 0.05}, label = "Routing number", value = "", native_id = 2},
		{role = .Button, flags = {.Enabled, .Focusable}, bounds = {0.1, 0.3, 0.2, 0.05}, label = "Continue", native_id = 3},
		{role = .Static_Text, bounds = {0.1, 0.05, 0.5, 0.05}, label = "Wire transfer", native_id = 4},
	}
	registry_add_mock(&reg, "mock:bank", .Mock_Surface, "Wire Transfer", "https://bank.local/wire", nodes[:])

	tree, err1 := registry_observe(&reg, &sm, "mock:bank", "agent-a", .Tree, 50)
	defer delete(tree)
	testing.expect(t, len(err1) == 0, "initial observe must succeed")
	testing.expect(t, strings.contains(tree, "@1 text   \"Wire transfer\""), "reading order puts top heading at @1")
	testing.expect(t, strings.contains(tree, "@2 input  \"Routing number\""), "input must be @2")
	testing.expect(t, strings.contains(tree, "@3 btn    \"Continue\""), "button must be @3")

	// Second observe with zero changes emits ultra-compact no-changes diff
	diff_same, stats_same, err2 := registry_observe_with_stats(&reg, &sm, "mock:bank", "agent-a", .Diff, 50)
	defer delete(diff_same)
	testing.expect(t, len(err2) == 0)
	testing.expect(t, stats_same.same, "unchanged snapshot must report same=true")
	testing.expect(t, strings.contains(diff_same, "no changes"))

	// Mutate @2 via Act_Fill and verify incremental diff shows only `~ @2`
	acts := [1]Action{Act_Fill{ref = 2, text = "021000021"}}
	rep := session_act_batch(&reg, &sm, "mock:bank", "agent-a", acts[:], false)
	defer delete(rep.diff_text)
	defer delete(rep.error_msg)
	testing.expect_value(t, rep.executed, 1)
	testing.expect_value(t, rep.diff_stats.changed, 1)
	testing.expect(t, strings.contains(rep.diff_text, `~ @2 input  "Routing number" val="021000021"`), "diff must highlight only mutated input")
}

@(test)
test_ten_parallel_agents_and_lease_exclusivity :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	sample := [2]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable}, bounds = {0.1, 0.1, 0.4, 0.05}, label = "Search", native_id = 10},
		{role = .Button, flags = {.Enabled}, bounds = {0.5, 0.1, 0.1, 0.05}, label = "Go", native_id = 11},
	}
	for i := 0; i < 10; i += 1 {
		sid := fmt.tprintf("mock:tab-%d", i)
		registry_add_mock(&reg, sid, .Mock_Surface, fmt.tprintf("Tab %d", i), "https://app.local", sample[:])
	}

	// Lease all 10 surfaces concurrently to 10 distinct agents
	for i := 0; i < 10; i += 1 {
		sid := fmt.tprintf("mock:tab-%d", i)
		aid := fmt.tprintf("agent-%d", i)
		s, err := session_acquire(&sm, sid, aid)
		testing.expect(t, s != nil && len(err) == 0, "parallel lease must succeed")

		// Observe twice to verify ping-pong arena flip stays zero-leak
		t1, _ := registry_observe(&reg, &sm, sid, aid, .Tree, 50)
		delete(t1)
		t2, _ := registry_observe(&reg, &sm, sid, aid, .Diff, 50)
		delete(t2)
	}
	testing.expect_value(t, session_active_count(&sm), 10)

	// Another agent trying to hijack mock:tab-0 must fail closed!
	stolen, serr := session_acquire(&sm, "mock:tab-0", "intruder-agent")
	testing.expect(t, stolen == nil && len(serr) > 0, "conflicting lease must be rejected")

	// Releasing lets the next agent take it cleanly
	testing.expect(t, session_release(&sm, "mock:tab-0", "agent-0"))
	reacq, rerr := session_acquire(&sm, "mock:tab-0", "intruder-agent")
	testing.expect(t, reacq != nil && len(rerr) == 0, "released surface must be re-acquirable")
}

@(test)
test_ws_frame_roundtrip_and_cdp_ax_parser :: proc(t: ^testing.T) {
	// 1. Small payload (<126 bytes) masked roundtrip
	small_in := "hello cdp"
	enc1 := ws_encode_frame(.Text, transmute([]u8)small_in, true, [4]u8{0x12, 0x34, 0x56, 0x78})
	defer delete(enc1)
	dec1, cons1, ok1 := ws_decode_frame(enc1)
	defer delete(dec1.payload)
	testing.expect(t, ok1 && cons1 == len(enc1), "small WS frame must decode")
	testing.expect_value(t, dec1.opcode, Ws_Opcode.Text)
	testing.expect_value(t, string(dec1.payload), small_in)

	// 2. Extended 16-bit payload (300 bytes) roundtrip
	big := make([]u8, 300)
	defer delete(big)
	for i := 0; i < len(big); i += 1 do big[i] = u8('A' + (i % 26))
	enc2 := ws_encode_frame(.Binary, big, true, [4]u8{0xAB, 0xCD, 0xEF, 0x01})
	defer delete(enc2)
	dec2, cons2, ok2 := ws_decode_frame(enc2)
	defer delete(dec2.payload)
	testing.expect(t, ok2 && cons2 == len(enc2), "16-bit extended WS frame must decode")
	testing.expect_value(t, len(dec2.payload), 300)
	testing.expect_value(t, dec2.payload[299], big[299])

	// 3. CDP URL parser
	host, port, path, pok := cdp_parse_ws_url("ws://127.0.0.1:9222/devtools/page/ABC123")
	testing.expect(t, pok)
	testing.expect_value(t, host, "127.0.0.1")
	testing.expect_value(t, port, 9222)
	testing.expect_value(t, path, "/devtools/page/ABC123")

	// 4. CDP Accessibility.getFullAXTree JSON parser
	cdp_json := `{"id":1,"result":{"nodes":[` +
		`{"ignored":true,"role":{"value":"none"}},` +
		`{"ignored":false,"backendDOMNodeId":42,"role":{"value":"textbox"},"name":{"value":"Email"},"value":{"value":"a@b.com"},"properties":[{"name":"focused","value":{"value":true}}]},` +
		`{"ignored":false,"backendDOMNodeId":43,"role":{"value":"button"},"name":{"value":"Sign in"},"properties":[{"name":"disabled","value":{"value":true}}]}` +
	`]}}`
	nodes := cdp_parse_ax_tree_json(cdp_json, context.allocator)
	defer {
		for n in nodes {
			delete(n.label)
			delete(n.value)
		}
		delete(nodes)
	}
	testing.expect_value(t, len(nodes), 2)
	testing.expect_value(t, nodes[0].role, Node_Role.Text_Field)
	testing.expect_value(t, nodes[0].label, "Email")
	testing.expect_value(t, nodes[0].value, "a@b.com")
	testing.expect_value(t, nodes[0].native_id, u64(42))
	testing.expect(t, .Focused in nodes[0].flags)
	testing.expect_value(t, nodes[1].role, Node_Role.Button)
	testing.expect(t, !(.Enabled in nodes[1].flags), "disabled button must clear Enabled flag")
}

@(test)
test_system0_bank_form_batch_and_system1_gbnf_parser :: proc(t: ^testing.T) {
	// Verify System-1 GBNF parser + confidence escalation gate
	entries := [2]Data_Entry{
		{"routing", "021000021"},
		{"account", "987654321"},
	}

	d_click := brain_parse_s1_output("C 14", entries[:], 0.94)
	testing.expect_value(t, d_click.kind, Brain_Decision_Kind.Act)
	testing.expect_value(t, d_click.action.(Act_Click).ref, u16(14))

	d_fill := brain_parse_s1_output("F 2 1", entries[:], 0.91)
	testing.expect_value(t, d_fill.kind, Brain_Decision_Kind.Act)
	testing.expect_value(t, d_fill.action.(Act_Fill).ref, u16(2))
	testing.expect_value(t, d_fill.action.(Act_Fill).text, "987654321")

	// Low confidence (< 0.80) MUST escalate to System 2!
	d_low := brain_parse_s1_output("C 14", entries[:], 0.62)
	testing.expect_value(t, d_low.kind, Brain_Decision_Kind.Escalate)

	d_done := brain_parse_s1_output("DONE", entries[:], 0.97)
	testing.expect_value(t, d_done.kind, Brain_Decision_Kind.Done)

	// Full System-0 atomic batch fill of a bank form in ONE step
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	form := [3]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable}, bounds = {0.1, 0.1, 0.4, 0.05}, label = "Routing number", native_id = 1},
		{role = .Text_Field, flags = {.Enabled, .Editable}, bounds = {0.1, 0.2, 0.4, 0.05}, label = "Account number", native_id = 2},
		{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.4, 0.2, 0.05}, label = "Submit Wire", native_id = 3},
	}
	registry_add_mock(&reg, "mock:wire", .Mock_Surface, "Wire Form", "https://bank.local", form[:])

	rep := brain_run_task(&reg, &sm, "mock:wire", "agent-bank", "Fill wire details and stop before confirmation", entries[:], 6)
	defer delete(rep.reason)
	defer delete(rep.final_state)
	testing.expect(t, rep.completed, "bank form batch fill must complete")
	testing.expect_value(t, rep.steps, 1)
	testing.expect_value(t, rep.batch_fills, 2)
	testing.expect(t, strings.contains(rep.final_state, `val="021000021"`))
	testing.expect(t, strings.contains(rep.final_state, `val="987654321"`))
}

@(test)
test_mcp_jsonrpc_end_to_end_and_cursor_telemetry :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [2]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable}, bounds = {0.1, 0.1, 0.4, 0.05}, label = "Comment", native_id = 7},
		{role = .Button, flags = {.Enabled}, bounds = {0.6, 0.1, 0.15, 0.05}, label = "Post", native_id = 8},
	}
	registry_add_mock(&reg, "mock:tiktok", .Mock_Surface, "TikTok", "com.zhiliaoapp.musically", nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm}

	// 1. initialize
	r_init, has_init := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`)
	defer delete(r_init)
	testing.expect(t, has_init && strings.contains(r_init, `"name":"diri-cua"`))

	// 2. tools/list
	r_list, has_list := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`)
	defer delete(r_list)
	testing.expect(t, has_list && strings.contains(r_list, "cua_run_task") && strings.contains(r_list, "check_permissions"))

	// 3. cua_act atomic batch (fill + click) -> emits 2 cursor telemetry events!
	r_act, has_act := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:tiktok","agent_id":"claude-1","actions":[{"op":"fill","ref":1,"text":"nice edit"},{"op":"click","ref":2}]}}}`,
	)
	defer delete(r_act)
	testing.expect(t, has_act && strings.contains(r_act, `\"executed\":2`))
	testing.expect_value(t, len(sm.motion_log), 2)

	// 4. Verify cursor motion telemetry JSON formatting
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	motion_event_to_json(&sm.motion_log[1], &sb)
	ev_json := strings.to_string(sb)
	parsed, perr := json.parse(transmute([]u8)ev_json)
	testing.expect(t, perr == .None, "cursor telemetry must be valid JSON")
	defer json.destroy_value(parsed)
	testing.expect(t, strings.contains(ev_json, `"ev":"cursor"`))
	testing.expect(t, strings.contains(ev_json, `"kind":"click"`))
}

@(test)
test_reflex_frontier_parsing_callout_and_irreversible_guard :: proc(t: ^testing.T) {
	// 1. Parse confirm + callout on click and prompt + on_change on wait
	raw := `[{"op":"click","name":"Send","confirm":true,"callout":"Send email"},{"op":"wait","prompt":"a green checkmark","on_change":true,"ms":1200}]`
	parsed, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	acts := mcp_parse_actions_array(parsed.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 2)

	c0 := acts[0].(Act_Click)
	testing.expect(t, c0.confirm, "click confirm flag must parse")
	testing.expect_value(t, c0.callout, "Send email")

	w1 := acts[1].(Act_Wait_Idle)
	testing.expect_value(t, w1.prompt, "a green checkmark")
	testing.expect(t, w1.on_change, "wait on_change must parse")
	testing.expect_value(t, w1.timeout_ms, u16(1200))

	// 2. Irreversible label detector
	testing.expect(t, is_irreversible_action_label("Send"))
	testing.expect(t, is_irreversible_action_label("  Delete  "))
	testing.expect(t, is_irreversible_action_label("Pay Now"))
	testing.expect(t, !is_irreversible_action_label("Save draft"))
	testing.expect(t, !is_irreversible_action_label("Bold"))

	// 3. Overlay event carries action_callout only when target rect is non-empty
	info := Surface_Info{window_id = 42, viewport_w = 800, viewport_h = 600}
	ev := Motion_Event{
		agent_slot = 1,
		kind       = .Click,
		to_x       = 0.5,
		to_y       = 0.5,
		target     = Rect{x = 0.4, y = 0.45, w = 0.2, h = 0.1},
		rgba       = 0x2563EBFF,
		agent_name = "Claude",
		label      = "Send email",
	}
	oe := cursor_overlay_event(info, ev)
	testing.expect_value(t, cstr_buf_to_string(oe.action_callout[:]), "Send email")
	testing.expect_value(t, cstr_buf_to_string(oe.agent_label[:]), "Claude")
}
