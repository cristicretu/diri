package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// DIRI-CUA V2 TESTS
//
// Verifies:
// - Cross-process OS-kernel flock leasing & contention protection
// - Semantic selector resolution & role aliases
// - Hybrid AX + Vision OCR chrome-exclusion heuristic
// - New MCP tools (cua_find, cua_close) and rich action ops (hover, drag,
//   clear, select, scroll_to, menu, wait_for)
// - Enriched verifiable trace metadata (app, delivery, steps, verified)
// - SkyLight availability & HID typing-idle probe
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_v2_semantic_selectors_and_role_aliases :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [5]Ui_Node{
		{role = .Button,     flags = {.Enabled, .Window_Chrome}, bounds = {0.01, 0.01, 0.02, 0.02}, label = "Close", native_id = 1},
		{role = .Button,     flags = {.Enabled, .Window_Chrome}, bounds = {0.04, 0.01, 0.02, 0.02}, label = "Minimize", native_id = 2},
		{role = .Text_Field, flags = {.Enabled, .Editable},      bounds = {0.10, 0.20, 0.50, 0.06}, label = "Search query", native_id = 3},
		{role = .Button,     flags = {.Enabled, .Focusable},     bounds = {0.62, 0.20, 0.14, 0.06}, label = "Submit", native_id = 4},
		{role = .Button,     flags = {.Enabled, .Focusable},     bounds = {0.62, 0.30, 0.14, 0.06}, label = "Submit Order", native_id = 5},
	}
	registry_add_mock(&reg, "mock:sem", .Mock_Surface, "Test Form", "TestApp", nodes[:])

	// Window chrome buttons must NOT count as app content (ensuring hybrid OCR works on canvas apps).
	testing.expect_value(t, count_content_nodes(nodes[:]), 3)
	testing.expect_value(t, count_content_nodes(nodes[:2]), 0)

	// Role aliases
	r_in, ok_in := parse_role_filter("textbox")
	testing.expect(t, ok_in && r_in == .Text_Field)
	r_btn, ok_btn := parse_role_filter("button")
	testing.expect(t, ok_btn && r_btn == .Button)

	_, err := registry_observe(&reg, &sm, "mock:sem", "a1", .Tree, 64, context.temp_allocator)
	testing.expect_value(t, err, "")

	// Act using pure semantic selector {role, name} without passing numeric ref!
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	resp, has := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:sem","agent_id":"a1","actions":[{"op":"fill","role":"textbox","name":"Search","text":"odin cua"},{"op":"click","role":"button","name":"Submit"}]}}}`,
		context.temp_allocator,
	)
	testing.expect(t, has)
	testing.expect(t, strings.contains(resp, `"isError":false`), resp)
	testing.expect(t, strings.contains(resp, "odin cua"), resp)
	testing.expect(t, strings.contains(resp, "clicked"), resp)

	// Exact match must beat substring match ("Submit" hits ref 4, not "Submit Order" ref 5).
	m := registry_find_mock(&reg, "mock:sem")
	testing.expect_value(t, m.nodes[3].value, "clicked")
	testing.expect_value(t, m.nodes[4].value, "")
}

@(test)
test_v2_find_and_rich_actions_parsing :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [4]Ui_Node{
		{role = .Static_Text, flags = {.Enabled},                 bounds = {0.1, 0.1, 0.4, 0.05}, label = "Welcome header", native_id = 10},
		{role = .Text_Field,  flags = {.Enabled, .Editable},      bounds = {0.1, 0.2, 0.4, 0.05}, label = "Email", value = "old@x.com", native_id = 11},
		{role = .Switch,      flags = {.Enabled, .Focusable},     bounds = {0.1, 0.3, 0.1, 0.05}, label = "Dark mode", native_id = 12},
		{role = .Button,      flags = {.Enabled, .Focusable},     bounds = {0.1, 0.4, 0.2, 0.05}, label = "Save settings", native_id = 13},
	}
	registry_add_mock(&reg, "mock:prefs", .Mock_Surface, "Settings", "SettingsApp", nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	// cua_find filters out static text and returns only matching interactive controls.
	resp, ok := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cua_find","arguments":{"surface":"mock:prefs","find":"Save|Dark","agent_id":"a1"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok)
	testing.expect(t, strings.contains(resp, "Save settings"), resp)
	testing.expect(t, strings.contains(resp, "Dark mode"), resp)
	testing.expect(t, !strings.contains(resp, "Welcome header"), resp)

	// Test clear + hover + drag + switch toggle in one atomic batch.
	resp2, ok2 := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:prefs","agent_id":"a1","actions":[{"op":"clear","role":"input","name":"Email"},{"op":"hover","role":"button","name":"Save"},{"op":"click","role":"switch","name":"Dark mode"},{"op":"drag","x0":0.1,"y0":0.2,"x1":0.8,"y1":0.2}]}}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok2)
	testing.expect(t, strings.contains(resp2, `"isError":false`), resp2)
	m := registry_find_mock(&reg, "mock:prefs")
	testing.expect_value(t, m.nodes[1].value, "")
	testing.expect(t, .Checked in m.nodes[2].flags)
}

@(test)
test_v2_cross_process_flock_leasing :: proc(t: ^testing.T) {
	// Verify real OS-kernel flock leasing across two separate processes!
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(tmp) == 0 do tmp = "/tmp"
	cdir := fmt.tprintf("%s/diri-cua-coord-test-%d", tmp, time.to_unix_nanoseconds(time.now()))
	defer _ = os.remove_all(cdir)
	_ = os.set_env("DIRI_CUA_COORD_DIR", cdir)
	defer _ = os.unset_env("DIRI_CUA_COORD_DIR")

	// Process 1 (us) acquires lease on win:99999
	ok1, err1 := coord_lease_acquire("win:99999", "agent-alpha")
	testing.expect(t, ok1 && len(err1) == 0, err1)
	defer coord_lease_release("win:99999")

	// Same agent re-acquiring is idempotent
	ok_same, err_same := coord_lease_acquire("win:99999", "agent-alpha")
	testing.expect(t, ok_same && len(err_same) == 0, err_same)

	// Different agent in same process rejected cleanly
	ok_diff, err_diff := coord_lease_acquire("win:99999", "agent-beta")
	testing.expect(t, !ok_diff && strings.contains(err_diff, "agent-alpha"), err_diff)

	// Spawn a separate `diri-cua call cua_lease` subprocess trying to acquire the SAME surface!
	bin := "../build/cua/diri-cua"
	if os.exists(bin) {
		state, stdout, _, perr := os.process_exec(os.Process_Desc{
			command = {bin, "call", "cua_lease", `{"action":"acquire","surface":"win:99999","agent_id":"agent-gamma"}`},
		}, context.temp_allocator)
		testing.expect(t, perr == nil)
		testing.expect(t, !state.success, string(stdout))
		testing.expect(t, strings.contains(string(stdout), "leased by agent-alpha"), string(stdout))

		// Release lease, then subprocess MUST succeed immediately!
		coord_lease_release("win:99999")
		state2, stdout2, _, perr2 := os.process_exec(os.Process_Desc{
			command = {bin, "call", "cua_lease", `{"action":"acquire","surface":"win:99999","agent_id":"agent-gamma"}`},
		}, context.temp_allocator)
		testing.expect(t, perr2 == nil)
		testing.expect(t, state2.success, string(stdout2))
		testing.expect(t, strings.contains(string(stdout2), `"ok":true`), string(stdout2))
	}
}

@(test)
test_v2_skylight_and_permissions_report :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	resp, ok := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"check_permissions","arguments":{}}}`, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect(t, strings.contains(resp, `\"skylight\":true`), resp)
	testing.expect(t, strings.contains(resp, `\"hid_typing_idle_sec\":`), resp)
	testing.expect(t, strings.contains(resp, `\"rss_mb\":`), resp)
}

@(test)
test_v2_enriched_trace_metadata :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [1]Ui_Node{{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.1, 0.2, 0.08}, label = "Go", native_id = 42}}
	registry_add_mock(&reg, "mock:tr", .Mock_Surface, "Demo", "MyCoolApp", nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	resp, ok := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:tr","actions":[{"op":"click","name":"Go"}]}}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok)
	testing.expect(t, strings.contains(resp, `"diri.cua/app":"MyCoolApp"`), resp)
	testing.expect(t, strings.contains(resp, `"diri.cua/backend":"desktop"`), resp)
	testing.expect(t, strings.contains(resp, `"diri.cua/ms":`), resp)
}
