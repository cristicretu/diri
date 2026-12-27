package cua

import "core:fmt"
import "core:strings"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// DESKTOP AX REF STABILIZATION, STEALTH/VIEWPORT, & PERSISTENT JS REPL TESTS
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_desktop_ax_ref_stabilization_under_banner_insertion :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	// Simulate real macOS AX tokens carrying CUA_AX_EPHEMERAL_BIT (1 << 61).
	ephem :: u64(1 << 61)
	nodes := [5]Ui_Node{
		{role = .Static_Text, flags = {.Enabled},                 bounds = {0.1, 0.10, 0.4, 0.04}, label = "Settings", native_id = ephem | 1},
		{role = .Text_Field,  flags = {.Enabled, .Editable},      bounds = {0.1, 0.20, 0.4, 0.05}, label = "Email", value = "old@diri.sh", native_id = ephem | 2},
		{role = .Button,      flags = {.Enabled, .Focusable},     bounds = {0.1, 0.30, 0.2, 0.05}, label = "Save", native_id = ephem | 3},
		{role = .Button,      flags = {.Enabled, .Focusable},     bounds = {0.1, 0.40, 0.2, 0.05}, label = "Delete", native_id = ephem | 4},
		{role = .Button,      flags = {.Enabled, .Focusable},     bounds = {0.1, 0.50, 0.2, 0.05}, label = "Delete", native_id = ephem | 5},
	}
	registry_add_mock(&reg, "mock:stable", .Mock_Surface, "Account Settings", "SettingsApp", nodes[:])

	t1, err1 := registry_observe(&reg, &sm, "mock:stable", "a1", .Tree, 64, context.temp_allocator)
	testing.expect_value(t, err1, "")
	testing.expect(t, strings.contains(t1, `@1 text   "Settings"`), t1)
	testing.expect(t, strings.contains(t1, `@2 input  "Email"`), t1)
	testing.expect(t, strings.contains(t1, `@3 btn    "Save"`), t1)
	testing.expect(t, strings.contains(t1, `@4 btn    "Delete"`), t1)
	testing.expect(t, strings.contains(t1, `@5 btn    "Delete"`), t1)

	// Insert a new top banner, shift EVERY existing node down by +0.12 in Y,
	// and assign brand-new ephemeral AX tokens (simulating a fresh AX tree walk).
	m := registry_find_mock(&reg, "mock:stable")
	for &n in m.nodes {
		n.bounds.y += 0.12
		n.native_id += 100
	}
	banner := Ui_Node{
		role      = .Static_Text,
		flags     = {.Enabled},
		bounds    = {0.1, 0.02, 0.8, 0.04},
		label     = strings.clone("Warning: unsaved changes"),
		native_id = ephem | 999,
	}
	inject_at(&m.nodes, 0, banner)

	// Diff MUST preserve all existing @refs and emit ONLY `+ @6` with zero `~` churn!
	diff_txt, stats, err2 := registry_observe_with_stats(&reg, &sm, "mock:stable", "a1", .Diff, 64, context.temp_allocator)
	testing.expect_value(t, err2, "")
	testing.expect_value(t, stats.added, 1)
	testing.expect_value(t, stats.changed, 0)
	testing.expect_value(t, stats.removed, 0)
	testing.expect(t, strings.contains(diff_txt, `+ @6 text   "Warning: unsaved changes"`), diff_txt)
	testing.expect(t, !strings.contains(diff_txt, "~ @"), fmt.tprintf("expected zero cascading ref churn, got:\n%s", diff_txt))

	// Acting on the ORIGINAL `@2` ref still targets "Email" even after banner insertion!
	acts := [2]Action{
		Act_Fill{ref = 2, text = "stable@diri.sh"},
		Act_Click{ref = 3},
	}
	rep := session_act_batch(&reg, &sm, "mock:stable", "a1", acts[:], false, context.temp_allocator)
	testing.expect_value(t, rep.error_msg, "")
	testing.expect_value(t, rep.executed, 2)
	testing.expect(t, strings.contains(rep.diff_text, `~ @2 input  "Email" val="stable@diri.sh"`), rep.diff_text)
	testing.expect(t, strings.contains(rep.diff_text, `~ @3 btn    "Save" val="clicked"`), rep.diff_text)
}

@(test)
test_browser_launch_args_1440_viewport_and_stealth :: proc(t: ^testing.T) {
	args := ab_launch_args("/usr/bin/chromium", "/tmp/diri-test-profile", context.temp_allocator)
	has_vp := false
	has_stealth := false
	for a in args {
		if a == "--window-size=1440,900" do has_vp = true
		if a == "--disable-blink-features=AutomationControlled" do has_stealth = true
	}
	testing.expect(t, has_vp, "headless Chromium must launch at 1440x900")
	testing.expect(t, has_stealth, "headless Chromium must include AutomationControlled stealth flag")
	testing.expect(t, strings.contains(AB_STEALTH_JS, "webdriver"), "AB_STEALTH_JS must mask navigator.webdriver")
	testing.expect(t, strings.contains(AB_STEALTH_JS, "window.chrome"), "AB_STEALTH_JS must ensure window.chrome")
}

@(test)
test_cua_repl_persistent_state_computer_api_and_recovery :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		reg: Surface_Registry
		sm: Session_Manager
		repl: Repl_State
		registry_init(&reg, mock_only = true)
		session_manager_init(&sm, enable_overlay = false)
		repl_init(&repl)
		defer registry_destroy(&reg)
		defer session_manager_destroy(&sm)
		defer repl_destroy(&repl)

		nodes := [3]Ui_Node{
			{role = .Static_Text, flags = {.Enabled},             bounds = {0.1, 0.1, 0.4, 0.05}, label = "Invoice Editor", native_id = 1},
			{role = .Text_Field,  flags = {.Enabled, .Editable},  bounds = {0.1, 0.2, 0.4, 0.05}, label = "Amount", value = "0", native_id = 2},
			{role = .Button,      flags = {.Enabled, .Focusable}, bounds = {0.1, 0.3, 0.2, 0.05}, label = "Send", native_id = 3},
		}
		registry_add_mock(&reg, "mock:inv", .Mock_Surface, "Invoice #42", "InvoicesApp", nodes[:])

		ctx := Mcp_Context{reg = &reg, sm = &sm, repl = &repl}
		defer delete(ctx.last_surface)

		// Verify cua_repl appears in tools/list.
		r_list, ok_l := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, context.temp_allocator)
		testing.expect(t, ok_l && strings.contains(r_list, `"name":"cua_repl"`), r_list)

		// Turn 1: list surfaces, capture console.log, and persist a variable across turns.
		r1, ok1 := mcp_handle_line(
			&ctx,
			`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cua_repl","arguments":{"surface":"mock:inv","code":"const items = computer.surfaces(); console.log('count=' + items.length); items[0].title"}}}`,
			context.temp_allocator,
		)
		testing.expect(t, ok1 && strings.contains(r1, `"isError":false`), r1)
		testing.expect(t, strings.contains(r1, "count=1"), r1)
		testing.expect(t, strings.contains(r1, "Invoice #42"), r1)

		// Turn 2: top-level await + persistent `items` from Turn 1 + computer.fill & click.
		r2, ok2 := mcp_handle_line(
			&ctx,
			`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cua_repl","arguments":{"code":"const total = await computer.fill('@2', '1250.00'); await computer.click('@3'); const snap = computer.snapshot(); ({ title: items[0].title, ok: snap.includes('1250.00') && snap.includes('clicked'), executed: total.executed })"}}}`,
			context.temp_allocator,
		)
		testing.expect(t, ok2 && strings.contains(r2, `"isError":false`), r2)
		testing.expect(t, strings.contains(r2, `\"ok\": true`), r2)
		testing.expect(t, strings.contains(r2, `\"title\": \"Invoice #42\"`), r2)

		// Turn 3: thrown error returns stack + preserves prior REPL state!
		r3, ok3 := mcp_handle_line(
			&ctx,
			`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"cua_repl","arguments":{"code":"throw new Error('transient ui blip')"}}}`,
			context.temp_allocator,
		)
		testing.expect(t, ok3 && strings.contains(r3, `"isError":true`), r3)
		testing.expect(t, strings.contains(r3, "transient ui blip"), r3)
		testing.expect(t, strings.contains(r3, "state preserved"), r3)

		// Turn 4: variable from Turn 1 & Turn 2 still alive after Turn 3's error!
		r4, ok4 := mcp_handle_line(
			&ctx,
			`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"cua_repl","arguments":{"code":"items.length + ':' + total.executed"}}}`,
			context.temp_allocator,
		)
		testing.expect(t, ok4 && strings.contains(r4, `"isError":false`), r4)
		testing.expect(t, strings.contains(r4, "1:1"), r4)

		// Turn 5: reset clears previous globals cleanly.
		r5, ok5 := mcp_handle_line(
			&ctx,
			`{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"cua_repl","arguments":{"reset":true,"code":"typeof items"}}}`,
			context.temp_allocator,
		)
		testing.expect(t, ok5 && strings.contains(r5, `"isError":false`), r5)
		testing.expect(t, strings.contains(r5, "undefined"), r5)

		// Turn 6: Try-#1 REPL helpers — observe("tree"), nodes(), batch({surface, actions}), harvest(2).
		r6, ok6 := mcp_handle_line(
			&ctx,
			`{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"cua_repl","arguments":{"surface":"mock:inv","code":"const tree = computer.observe('tree'); const ns = computer.nodes(tree); const b = computer.batch({ surface: 'mock:inv', actions: [{ op: 'click', ref: ns[2].ref }] }); const h = computer.harvest(2); ({ nodeCount: ns.length, btnText: ns[2].text, batchExec: b.executed, harvestCount: h.count })"}}}`,
			context.temp_allocator,
		)
		testing.expect(t, ok6 && strings.contains(r6, `"isError":false`), r6)
		testing.expect(t, strings.contains(r6, `\"nodeCount\": 3`), r6)
		testing.expect(t, strings.contains(r6, `\"btnText\": \"Send\"`), r6)
		testing.expect(t, strings.contains(r6, `\"batchExec\": 1`), r6)
		testing.expect(t, strings.contains(r6, `\"harvestCount\": 3`), r6)
	}
}
