package cua

import "core:strings"
import "core:testing"

@(test)
test_script_optional_assert_read_and_action_alias :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [3]Ui_Node{
		{role = .Text_Field,  flags = {.Focusable, .Editable, .Enabled}, bounds = {0.10, 0.10, 0.30, 0.05}, label = "Search", native_id = 1},
		{role = .Button,      flags = {.Focusable, .Enabled},            bounds = {0.45, 0.10, 0.10, 0.05}, label = "Submit", native_id = 2},
		{role = .Static_Text, flags = {.Enabled},                        bounds = {0.10, 0.25, 0.30, 0.05}, label = "Status", value = "Ready", native_id = 3},
	}
	registry_add_mock(&reg, "mock:script", .Mock_Surface, "Script Demo", "DemoApp", nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	// Mix "action" alias for "op", optional missing popup click, normal batched fill+click, assert, and read!
	req := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:script","actions":[` +
		`{"action":"click","name":"Nonexistent Cookie Banner","optional":true},` +
		`{"op":"fill","role":"input","name":"Search","text":"odin script"},` +
		`{"action":"click","role":"button","name":"Submit"},` +
		`{"op":"assert","text":"odin script","absent":"ERROR_500","timeout_ms":400},` +
		`{"op":"read","as":"after_search","find":"odin script"}` +
		`]}}}`
	resp, has := mcp_handle_line(&ctx, req, context.temp_allocator)
	testing.expect(t, has)
	testing.expect(t, strings.contains(resp, `\"ok\":true`), resp)
	testing.expect(t, strings.contains(resp, `\"script\":true`), resp)
	testing.expect(t, strings.contains(resp, `\"skipped_optional\":1`), resp)
	testing.expect(t, strings.contains(resp, `\"executed\":4`), resp)
	testing.expect(t, strings.contains(resp, `\"after_search\"`), resp)
	testing.expect(t, strings.contains(resp, "odin script"), resp)
}

@(test)
test_script_fail_fast_returns_recovery_snapshot :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [2]Ui_Node{
		{role = .Button,     flags = {.Focusable, .Enabled},            bounds = {0.40, 0.50, 0.20, 0.05}, label = "Dismiss Update", native_id = 1},
		{role = .Text_Field, flags = {.Focusable, .Editable, .Enabled}, bounds = {0.10, 0.20, 0.30, 0.05}, label = "Name", native_id = 2},
	}
	registry_add_mock(&reg, "mock:fail", .Mock_Surface, "Unexpected Modal", "DemoApp", nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	// Step 1 fails (missing text); Step 2 must NOT run; response must include live snapshot with "Dismiss Update".
	req := `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:fail","actions":[` +
		`{"op":"assert","text":"Expected Dashboard","timeout_ms":100},` +
		`{"op":"fill","name":"Name","text":"SHOULD_NOT_RUN"}` +
		`]}}}`
	resp, has := mcp_handle_line(&ctx, req, context.temp_allocator)
	testing.expect(t, has)
	testing.expect(t, strings.contains(resp, `\"ok\":false`), resp)
	testing.expect(t, strings.contains(resp, `\"failed_step\":1`), resp)
	testing.expect(t, strings.contains(resp, "Dismiss Update"), resp)
	testing.expect(t, strings.contains(resp, `\"hint\"`), resp)
	testing.expect(t, !strings.contains(resp, "SHOULD_NOT_RUN"), resp)
}

@(test)
test_script_switch_surface_and_format_marks :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	n1 := [1]Ui_Node{
		{role = .Button, flags = {.Focusable, .Enabled}, bounds = {0.80, 0.10, 0.10, 0.05}, label = "Export", native_id = 1},
	}
	n2 := [2]Ui_Node{
		{role = .Text_Field, flags = {.Focusable, .Editable, .Enabled}, bounds = {0.20, 0.20, 0.50, 0.08}, label = "Save As:", value = "report.pdf", native_id = 2},
		{role = .Button,     flags = {.Focusable, .Enabled},            bounds = {0.70, 0.80, 0.20, 0.08}, label = "Save", native_id = 3},
	}
	registry_add_mock(&reg, "mock:doc", .Mock_Surface, "Report", "Numbers", n1[:])
	registry_add_mock(&reg, "mock:sheet", .Mock_Surface, "Save", "Numbers", n2[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)
	req := `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:doc","actions":[` +
		`{"op":"click","name":"Export"},` +
		`{"op":"switch","app":"Numbers","title":"Save","wait_ms":500},` +
		`{"op":"assert","text":"report.pdf","timeout_ms":200}` +
		`]}}}`
	resp, has := mcp_handle_line(&ctx, req, context.temp_allocator)
	testing.expect(t, has)
	testing.expect(t, strings.contains(resp, `\"ok\":true`), resp)
	testing.expect(t, strings.contains(resp, `\"surface\":\"mock:sheet\"`), resp)

	// Verify rich-text mark assertion matcher directly.
	ok_m, _ := script_check_assert("[tab:1] @e2 textbox | marks=bold(2),bullet_list(3),heading(1)\nHello", "Hello", "Error", "bold,list,heading")
	testing.expect(t, ok_m)
	bad_m, reason := script_check_assert("[tab:1] @e2 textbox | marks=bold(1)\nHello", "Hello", "", "bold,list")
	testing.expect(t, !bad_m && strings.contains(reason, "list"))
}
