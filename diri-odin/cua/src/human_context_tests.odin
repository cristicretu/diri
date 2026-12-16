package cua

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

@(test)
test_human_context_json_and_list_surfaces_include_context :: proc(t: ^testing.T) {
	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	sm: Session_Manager
	session_manager_init(&sm, enable_overlay = false)
	defer session_manager_destroy(&sm)

	mrus := []Human_Mru_Window{
		{surface_id = "win:101", window_id = 101, pid = 4200, app_name = "Pages", title = "Q4 Strategy.pages", bundle_id = "com.apple.iWork.Pages"},
		{surface_id = "win:102", window_id = 102, pid = 4300, app_name = "Slack", title = "#product-launch", bundle_id = "com.tinyspeck.slackmacgap"},
		{surface_id = "win:103", window_id = 103, pid = 4400, app_name = "Linear", title = "DIRI-882", bundle_id = "com.linear"},
	}
	g_cua_test_context_set = true
	g_cua_test_context = Human_Context{
		ok                  = true,
		frontmost_surface   = "win:101",
		frontmost_pid       = 4200,
		frontmost_window_id = 101,
		frontmost_app       = "Pages",
		frontmost_bundle_id = "com.apple.iWork.Pages",
		frontmost_title     = "Q4 Strategy.pages",
		focused_role        = "AXTextArea",
		focused_label       = "Document Body",
		selected_text       = "ARR target is $4.2M by December",
		caret_location      = 128,
		caret_length        = 31,
		mru_windows         = mrus,
		elapsed_ms          = 1.85,
	}
	defer {
		g_cua_test_context_set = false
		g_cua_test_context = {}
	}

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	// 1. Direct `cua_context` tool call
	c_out, c_err := mcp_dispatch_tool(&ctx, "cua_context", {}, context.temp_allocator)
	testing.expect(t, !c_err, c_out)
	c_val, cp_err := json.parse(transmute([]u8)c_out, allocator = context.temp_allocator)
	testing.expect(t, cp_err == .None, c_out)
	c_obj := c_val.(json.Object)
	testing.expect(t, jbool(c_obj, "ok", false))
	testing.expect_value(t, jstr(c_obj, "selected_text"), "ARR target is $4.2M by December")
	testing.expect_value(t, jstr(c_obj, "focused_role"), "AXTextArea")
	mru_arr := c_obj["mru_windows"].(json.Array)
	testing.expect_value(t, len(mru_arr), 3)

	// 2. `cua_list_surfaces(include_context: true)`
	ls_v, _ := json.parse(transmute([]u8)string(`{"include_context":true}`), allocator = context.temp_allocator)
	ls_out, ls_err := mcp_dispatch_tool(&ctx, "cua_list_surfaces", ls_v.(json.Object), context.temp_allocator)
	testing.expect(t, !ls_err, ls_out)
	ls_val, lsp_err := json.parse(transmute([]u8)ls_out, allocator = context.temp_allocator)
	testing.expect(t, lsp_err == .None, ls_out)
	ls_obj := ls_val.(json.Object)
	_, has_ctx := ls_obj["context"]
	testing.expect(t, has_ctx, "include_context:true must embed context object")

	// 3. `{"op": "context"}` inside `cua_act` (requires no active surface!)
	act_v, _ := json.parse(transmute([]u8)string(`{"actions":[{"op":"context","as":"human"}]}`), allocator = context.temp_allocator)
	act_out, act_err := mcp_dispatch_tool(&ctx, "cua_act", act_v.(json.Object), context.temp_allocator)
	testing.expect(t, !act_err, act_out)
	testing.expect(t, strings.contains(act_out, `"ARR target is $4.2M by December"`), act_out)
	testing.expect(t, strings.contains(act_out, `"Q4 Strategy.pages"`), act_out)
}

@(test)
test_human_parallel_gather_concurrency_pipe_and_zero_leak :: proc(t: ^testing.T) {
	defer human_pipe_clear_all()

	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	sm: Session_Manager
	session_manager_init(&sm, enable_overlay = false)
	defer session_manager_destroy(&sm)

	// Register 4 analyst windows simulating dual-monitor parallel triangulation
	registry_add_mock(&reg, "mock:win_slack", .Mock_Surface, "#finance — Slack", "Slack", []Ui_Node{
		{native_id = 1, role = .Static_Text, bounds = {0.1, 0.2, 0.8, 0.05}, label = "Revenue update: Q4 closed at $4.5M"},
		{native_id = 2, role = .Static_Text, bounds = {0.1, 0.3, 0.8, 0.05}, label = "Lunch poll: sushi or ramen"},
	})
	registry_add_mock(&reg, "mock:win_linear", .Mock_Surface, "Q4 Roadmap — Linear", "Linear", []Ui_Node{
		{native_id = 3, role = .Row, bounds = {0.1, 0.2, 0.8, 0.05}, label = "DIRI-901 Revenue dashboard ship"},
	})
	registry_add_mock(&reg, "mock:win_github", .Mock_Surface, "PR #1375 — Safari", "Safari", []Ui_Node{
		{native_id = 4, role = .Link, bounds = {0.1, 0.2, 0.8, 0.05}, label = "Revenue attribution query fix"},
	})
	registry_add_mock(&reg, "mock:win_pages", .Mock_Surface, "Board Deck — Pages", "Pages", []Ui_Node{
		{native_id = 5, role = .Text_Field, bounds = {0.1, 0.2, 0.8, 0.05}, label = "Slide 3", value = "Revenue YoY +142%"},
	})

	// Track allocations specifically across parallel gather + destroy to prove zero leaks!
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	talloc := mem.tracking_allocator(&track)

	{
		surfs := []string{"mock:win_slack", "mock:win_linear", "mock:win_github", "mock:win_pages"}
		rep := human_gather_surfaces(&reg, &sm, surfs, "Revenue", "@pipe:research", 4000, talloc)
		defer gather_report_destroy(&rep, talloc)

		testing.expect_value(t, len(rep.results), 4)
		testing.expect_value(t, rep.pipe, "@pipe:research")
		for r in rep.results {
			testing.expect(t, r.ok, r.error_msg)
			testing.expect(t, strings.contains(r.snapshot, "Revenue"), r.snapshot)
		}
		// Noise line on Slack should be filtered out by `find: "Revenue"`
		testing.expect(t, !strings.contains(rep.results[0].snapshot, "Lunch poll"), rep.results[0].snapshot)
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)

	// Verify @pipe:research holds valid structured JSON with all 4 surfaces
	piped, pok := human_pipe_read("@pipe:research", context.temp_allocator)
	testing.expect(t, pok, "@pipe:research should be readable")
	pval, perr := json.parse(transmute([]u8)piped, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, piped)
	pobj := pval.(json.Object)
	testing.expect_value(t, jint(pobj, "count", 0), 4)

	// Verify `op: "gather"` through `cua_act` MCP orchestration
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	g_v, _ := json.parse(transmute([]u8)string(`{
		"actions": [{
			"op": "gather",
			"surfaces": ["mock:win_slack", "mock:win_linear", "mock:win_github", "mock:win_pages"],
			"find": "Revenue",
			"into": "@pipe:analyst_brief"
		}]
	}`), allocator = context.temp_allocator)
	g_out, g_err := mcp_dispatch_tool(&ctx, "cua_act", g_v.(json.Object), context.temp_allocator)
	testing.expect(t, !g_err, g_out)
	testing.expect(t, strings.contains(g_out, `"pipe":"@pipe:analyst_brief"`), g_out)
	testing.expect(t, strings.contains(g_out, `"count":4`), g_out)
	testing.expect(t, strings.contains(g_out, `DIRI-901 Revenue dashboard ship`), g_out)
}
