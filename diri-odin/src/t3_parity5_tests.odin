package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// ── 1. MCP Elicitation: schema parsing, typed response roundtrip & upstream queue ─

@(test)
test_mcp_elicit_schema_parsing_and_typed_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	raw_schema := `{
		"type": "object",
		"properties": {
			"release_tag": {"type": "string", "title": "Release tag", "description": "Semantic version tag", "minLength": 1, "default": "v2.4.0"},
			"environment": {"type": "string", "title": "Environment", "oneOf": [
				{"const": "staging", "title": "Staging", "description": "Pre-production cluster"},
				{"const": "prod", "title": "Production", "description": "Live customer traffic"}
			]},
			"replicas": {"type": "integer", "title": "Replicas", "minimum": 1, "maximum": 16, "default": 3},
			"canary_ratio": {"type": "number", "minimum": 0.0, "maximum": 1.0},
			"notify_team": {"type": "boolean", "title": "Notify team", "default": true},
			"regions": {"type": "array", "title": "Regions", "minItems": 1, "maxItems": 2, "items": {"type": "string", "enum": ["us-east", "eu-west", "ap-south"]}}
		},
		"required": ["release_tag", "environment", "replicas", "notify_team", "regions"]
	}`

	schema := mcp_elicit_parse_schema_str(raw_schema)
	defer mcp_elicit_schema_destroy(&schema)
	testing.expect(t, schema.supported, "rich schema must be supported")
	testing.expect_value(t, len(schema.fields), 6)

	// Declaration order from raw JSON is preserved.
	testing.expect_value(t, schema.fields[0].id, "release_tag")
	testing.expect_value(t, schema.fields[0].kind, Mcp_Elicit_Field_Kind.Text)
	testing.expect(t, schema.fields[0].required && !schema.fields[0].allows_empty, "minLength=1 required text")
	testing.expect_value(t, schema.fields[0].default_str, "v2.4.0")

	testing.expect_value(t, schema.fields[1].id, "environment")
	testing.expect_value(t, schema.fields[1].kind, Mcp_Elicit_Field_Kind.Choice)
	testing.expect_value(t, len(schema.fields[1].options), 2)
	testing.expect_value(t, schema.fields[1].options[1].value, "prod")
	testing.expect_value(t, schema.fields[1].options[1].label, "Production")

	testing.expect_value(t, schema.fields[2].id, "replicas")
	testing.expect_value(t, schema.fields[2].kind, Mcp_Elicit_Field_Kind.Integer)
	testing.expect_value(t, schema.fields[2].default_str, "3")

	testing.expect_value(t, schema.fields[3].id, "canary_ratio")
	testing.expect_value(t, schema.fields[3].title, "Canary ratio") // humanized from snake_case
	testing.expect(t, !schema.fields[3].required, "canary_ratio is optional")

	testing.expect_value(t, schema.fields[4].kind, Mcp_Elicit_Field_Kind.Boolean)
	testing.expect(t, schema.fields[4].has_default && schema.fields[4].default_bool, "boolean default true")

	testing.expect_value(t, schema.fields[5].kind, Mcp_Elicit_Field_Kind.Multi_Choice)
	testing.expect_value(t, schema.fields[5].min_items, 1)
	testing.expect_value(t, schema.fields[5].max_items, 2)

	// Validation: missing required choice fails on field 1.
	bad_ans := [6]Mcp_Elicit_Answer{
		{has_value = true, text = "v2.4.0"},
		{choice = -1},
		{has_value = true, text = "4"},
		{},
		{has_value = true, bool_val = true},
		{has_value = true, multi = 0b001},
	}
	_, ef, emsg, ok := mcp_elicit_build_response(.Accept, &schema, bad_ans[:])
	testing.expect(t, !ok && ef == 1 && len(emsg) > 0, "missing required choice rejected")

	// Validation: non-integer for integer field rejected.
	bad_int := bad_ans
	bad_int[1] = {has_value = true, choice = 0}
	bad_int[2] = {has_value = true, text = "3.5"}
	_, ef, _, ok = mcp_elicit_build_response(.Accept, &schema, bad_int[:])
	testing.expect(t, !ok && ef == 2, "float rejected for integer field")

	// Validation: exceeding maxItems rejected.
	bad_multi := bad_ans
	bad_multi[1] = {has_value = true, choice = 1}
	bad_multi[5] = {has_value = true, multi = 0b111}
	_, ef, _, ok = mcp_elicit_build_response(.Accept, &schema, bad_multi[:])
	testing.expect(t, !ok && ef == 5, "maxItems violation rejected")

	// Valid accept produces exact typed JSON (optional canary_ratio omitted cleanly).
	good_ans := [6]Mcp_Elicit_Answer{
		{has_value = true, text = "v2.4.1"},
		{has_value = true, choice = 1},
		{has_value = true, text = "4"},
		{}, // optional canary_ratio left empty -> omitted
		{has_value = true, bool_val = false},
		{has_value = true, multi = 0b101}, // us-east, ap-south
	}
	res_json, ef2, _, ok2 := mcp_elicit_build_response(.Accept, &schema, good_ans[:])
	testing.expect(t, ok2 && ef2 == -1, "valid accept succeeds")
	v, perr := json.parse(transmute([]u8)res_json, parse_integers = true, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, "accept response is valid JSON")
	ro := v.(json.Object)
	testing.expect_value(t, json_obj_str(ro, "action"), "accept")
	content := ro["content"].(json.Object)
	testing.expect_value(t, json_obj_str(content, "release_tag"), "v2.4.1")
	testing.expect_value(t, json_obj_str(content, "environment"), "prod")
	testing.expect_value(t, content["replicas"].(json.Integer), json.Integer(4))
	_, has_canary := content["canary_ratio"]
	testing.expect(t, !has_canary, "omitted optional field absent from content")
	testing.expect_value(t, content["notify_team"].(json.Boolean), json.Boolean(false))
	regs := content["regions"].(json.Array)
	testing.expect_value(t, len(regs), 2)
	testing.expect_value(t, string(regs[0].(json.String)), "us-east")
	testing.expect_value(t, string(regs[1].(json.String)), "ap-south")

	// Decline and Cancel envelopes.
	dec_json, _, _, ok_d := mcp_elicit_build_response(.Decline, &schema, nil)
	testing.expect(t, ok_d && dec_json == `{"action":"decline"}`, dec_json)
	can_json, _, _, ok_c := mcp_elicit_build_response(.Cancel, &schema, nil)
	testing.expect(t, ok_c && can_json == `{"action":"cancel"}`, can_json)

	// Empty schema (confirm-only) is supported and emits empty content {}.
	empty_s := mcp_elicit_parse_schema_str(`{"type":"object","properties":{}}`)
	defer mcp_elicit_schema_destroy(&empty_s)
	testing.expect(t, empty_s.supported && len(empty_s.fields) == 0, "empty properties valid")
	empty_res, _, _, ok_e := mcp_elicit_build_response(.Accept, &empty_s, nil)
	testing.expect(t, ok_e && empty_res == `{"action":"accept","content":{}}`, empty_res)

	// Unsupported nested object property fails cleanly.
	unsup := mcp_elicit_parse_schema_str(`{"type":"object","properties":{"nested":{"type":"object"}}}`)
	defer mcp_elicit_schema_destroy(&unsup)
	testing.expect(t, !unsup.supported, "nested object unsupported")
}

@(private = "file")
g_test_elicit_reply: string

@(private = "file")
test_elicit_capture_reply :: proc(up: ^Mcpx_Up, line: string) {
	_ = up
	delete(g_test_elicit_reply, runtime.heap_allocator())
	g_test_elicit_reply = strings.clone(line, runtime.heap_allocator())
}

@(test)
test_mcp_elicit_upstream_and_ui_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved_test_app := g_mcpx_elicit.test_app
	saved_sync := g_mcpx_elicit.sync_reply
	defer {
		g_mcpx_elicit.test_app = saved_test_app
		g_mcpx_elicit.sync_reply = saved_sync
		mcpx_elicit_shutdown()
		mcpx_elicit_ui_clear()
		delete(g_test_elicit_reply, runtime.heap_allocator())
		g_test_elicit_reply = ""
	}
	mcpx_elicit_shutdown()
	mcpx_elicit_ui_clear()
	g_mcpx_elicit.sync_reply = true

	up := new(Mcpx_Up)
	up.id = strings.clone("srv-linear")
	up.gen = 1
	defer {
		delete(up.id)
		delete(up.last_session)
		free(up)
	}

	req_line := `{"jsonrpc":"2.0","id":77,"method":"elicitation/create","params":{"message":"Confirm issue target","requestedSchema":{"type":"object","properties":{"team":{"type":"string","enum":["Core","Infra"]},"urgent":{"type":"boolean","default":false}},"required":["team"]}}}`

	// 1. No app connected -> immediately declines.
	g_mcpx_elicit.test_app = false
	_ = mcpx_up_incoming(up, req_line, -1, test_elicit_capture_reply)
	testing.expect(t, strings.contains(g_test_elicit_reply, `"action":"decline"`), g_test_elicit_reply)

	// 2. App connected -> queues for interactive UI, does NOT auto-decline.
	delete(g_test_elicit_reply, runtime.heap_allocator())
	g_test_elicit_reply = ""
	g_mcpx_elicit.test_app = true
	_ = mcpx_up_incoming(up, req_line, -1, test_elicit_capture_reply)
	testing.expect_value(t, g_test_elicit_reply, "")

	ev := mcpx_elicit_event()
	ev_v, ev_err := json.parse(transmute([]u8)ev, parse_integers = true, allocator = context.temp_allocator)
	testing.expect(t, ev_err == .None, "mcpx_elicit event is valid JSON")
	mcpx_elicit_client_apply(ev_v.(json.Object))

	item, pos, total := mcpx_elicit_pending(nil)
	testing.expect(t, item != nil && pos == 1 && total == 1, "client received pending elicitation")
	testing.expect_value(t, item.message, "Confirm issue target")
	testing.expect_value(t, len(item.schema.fields), 2)
	testing.expect(t, mcpx_elicit_card_height(item, 560, false, false) > 120, "card has non-zero height")

	// Answer via daemon op -> upstream receives JSON-RPC accept with typed content.
	ans_json := fmt.tprintf(`{{"op":"mcpx_elicit_answer","id":"%s","action":"accept","content":{{"team":"Core","urgent":true}}}}`, item.id)
	av, _ := json.parse(transmute([]u8)ans_json, parse_integers = true, allocator = context.temp_allocator)
	mcpx_elicit_answer_op(nil, -1, av.(json.Object))
	testing.expect(t, strings.contains(g_test_elicit_reply, `"id":77`), g_test_elicit_reply)
	testing.expect(t, strings.contains(g_test_elicit_reply, `"action":"accept"`), g_test_elicit_reply)
	testing.expect(t, strings.contains(g_test_elicit_reply, `"team":"Core"`), g_test_elicit_reply)
	testing.expect(t, strings.contains(g_test_elicit_reply, `"urgent":true`), g_test_elicit_reply)

	// 3. Upstream reset withdraws pending elicitation cleanly.
	_ = mcpx_up_incoming(up, req_line, -1, test_elicit_capture_reply)
	testing.expect(t, strings.contains(mcpx_elicit_event(), `"Confirm issue target"`), "re-queued")
	mcpx_elicit_withdraw_upstream(up)
	testing.expect(t, !strings.contains(mcpx_elicit_event(), `"Confirm issue target"`), "withdrawn on reset")
}

// ── 2. Window screenshot accessibility compaction, budgeting & sidecar flow ─

@(test)
test_window_ax_compaction_and_budgeting :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	raw_ax := `{
		"appName": "Safari",
		"windowTitle": "Deploy Dashboard",
		"accessibility": {
			"format": "element-tree",
			"coordinateSpace": "captured-image",
			"imageSize": {"width": 1280, "height": 800},
			"root": {
				"role": "window",
				"name": "Deploy Dashboard",
				"bounds": {"x": 0, "y": 0, "width": 1280, "height": 800},
				"children": [
					{
						"role": "button",
						"name": "Close",
						"description": "Close   the window",
						"bounds": {"x": 14, "y": 14, "width": 12, "height": 12},
						"actions": ["press", "show_menu"]
					},
					{
						"role": "group",
						"children": [
							{
								"role": "button",
								"name": "Deploy now",
								"bounds": {"x": 960, "y": 720, "width": 140, "height": 36},
								"actions": ["press"],
								"children": [
									{"role": "static_text", "name": "Deploy now"}
								]
							},
							{"role": "separator"},
							{"role": "tab_group"}
						]
					}
				]
			}
		}
	}`

	cap, ok := window_ax_parse_capture_json(raw_ax)
	defer window_ax_capture_destroy(&cap)
	testing.expect(t, ok && cap.has_ax, "capture JSON parsed")

	comp := window_ax_compact_for_prompt(&cap.ax)
	defer window_ax_tree_destroy(&comp)

	// Root full-image bounds dropped.
	testing.expect(t, !comp.root.has_bounds, "full-image root bounds omitted")
	// Metadata-less group flattened; empty separator & tab_group dropped -> 2 direct children.
	testing.expect_value(t, len(comp.root.children), 2)

	// Child 0: Close button dropped redundant description and "press", kept "show_menu".
	c0 := &comp.root.children[0]
	testing.expect_value(t, c0.role, "button")
	testing.expect_value(t, c0.name, "Close")
	testing.expect_value(t, c0.description, "")
	testing.expect_value(t, len(c0.actions), 1)
	testing.expect_value(t, c0.actions[0], "show_menu")
	testing.expect(t, c0.has_bounds && c0.bounds.x == 14 && c0.bounds.width == 12, "pixel bounds kept")

	// Child 1: Hoisted Deploy button dropped redundant child static_text & "press".
	c1 := &comp.root.children[1]
	testing.expect_value(t, c1.name, "Deploy now")
	testing.expect_value(t, len(c1.actions), 0)
	testing.expect_value(t, len(c1.children), 0)

	// Untrusted data prompt block carries bounds note and coordinateSpace.
	block := window_ax_format_prompt_block(&cap, 4096)
	testing.expect(t, strings.has_prefix(block, "Untrusted captured-window data follows as JSON."), block)
	testing.expect(t, strings.contains(block, `"coordinateSpace":"captured-image"`), block)
	testing.expect(t, strings.contains(block, `"imageSize":{"width":1280,"height":800}`), block)
	testing.expect(t, strings.contains(block, "Element bounds are pixels in the attached image"), block)
	testing.expect(t, strings.has_suffix(block, "End untrusted captured-window data."), block)

	// Tree with NO bounds omits coordinateSpace, imageSize, and pixel bounds note.
	no_bounds_raw := `{"appName":"Notes","windowTitle":"Scratch","accessibility":{"format":"element-tree","coordinateSpace":"captured-image","imageSize":{"width":800,"height":600},"root":{"role":"window","name":"Scratch","children":[{"role":"static_text","name":"Hello"}]}}}`
	cap_nb, ok_nb := window_ax_parse_capture_json(no_bounds_raw)
	defer window_ax_capture_destroy(&cap_nb)
	testing.expect(t, ok_nb, "no-bounds parsed")
	block_nb := window_ax_format_prompt_block(&cap_nb, 4096)
	testing.expect(t, !strings.contains(block_nb, "coordinateSpace"), block_nb)
	testing.expect(t, !strings.contains(block_nb, "Element bounds are pixels"), block_nb)

	// Large tree strictly respects tight budget and sets truncated:true.
	big_sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&big_sb, `{"appName":"Xcode","windowTitle":"Workspace","accessibility":{"format":"element-tree","coordinateSpace":"captured-image","imageSize":{"width":1920,"height":1080},"root":{"role":"window","name":"Workspace","children":[`)
	for i in 0 ..< 120 {
		if i > 0 do strings.write_byte(&big_sb, ',')
		fmt.sbprintf(&big_sb, `{{"role":"button","name":"Action button number %d","bounds":{{"x":%d,"y":40,"width":80,"height":24}}}}`, i, i * 10)
	}
	strings.write_string(&big_sb, `]}}}`)
	big_cap, ok_big := window_ax_parse_capture_json(strings.to_string(big_sb))
	defer window_ax_capture_destroy(&big_cap)
	testing.expect(t, ok_big, "big tree parsed")
	budget := 1200
	tight := window_ax_format_prompt_block(&big_cap, budget)
	testing.expect(t, len(tight) > 0 && len(tight) <= budget, fmt.tprintf("len=%d > budget=%d", len(tight), budget))
	testing.expect(t, strings.contains(tight, `"truncated":true`), tight)

	// Sidecar save + prompt_with_attachments integration preserves [Attached files] and adds AX context.
	dir := fmt.tprintf("%s/../build/test-homes/window-ax-%d", #directory, os.get_pid())
	_ = os.make_directory_all(dir)
	defer { _ = os.remove_all(dir) }
	png_path := fmt.tprintf("%s/shot.png", dir)
	_ = os.write_entire_file(png_path, transmute([]u8)string("PNG"))
	testing.expect(t, window_ax_save_sidecar(png_path, raw_ax), "sidecar saved")
	prompt := prompt_with_attachments("What button deploys?", {png_path})
	testing.expect(t, strings.contains(prompt, "[Attached files]"), prompt)
	testing.expect(t, strings.contains(prompt, png_path), prompt)
	testing.expect(t, strings.contains(prompt, `"Deploy now"`), prompt)
	testing.expect(t, strings.contains(prompt, "Untrusted captured-window data follows as JSON."), prompt)
}

// ── 3. Antigravity / Gemini quota & reset countdown parsing ──────────────────

@(test)
test_antigravity_quota_parsing_and_countdowns :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	now := i64(1798390000) // 2026-12-27T16:46:40Z

	// Realistic `agy usage --json` output (Gemini 5h + weekly, Claude & GPT 5h, untouched epoch bucket).
	agy_out := `{
		"status": "SUCCESS",
		"command": {
			"name": "usage",
			"data": {
				"groups": [
					{
						"name": "Claude and GPT Models",
						"buckets": [
							{"id": "3p-5h", "window": "5h", "remaining_fraction": 0.45, "reset_time": "2026-12-27T19:00:40Z"}
						]
					},
					{
						"name": "Gemini Models",
						"buckets": [
							{"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.81, "reset_time": "1970-01-01T00:00:00Z"},
							{"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.62, "reset_time": "2026-12-27T19:00:40Z"}
						]
					}
				]
			}
		}
	}`

	pl: Provider_Limits
	ok, managed := limits_parse_antigravity_usage_output(agy_out, &pl, now)
	testing.expect(t, ok && !managed, "agy usage parsed")
	testing.expect_value(t, pl.count, 3)

	// Deterministic order: Gemini 5-hour -> Weekly -> Claude & GPT 5-hour.
	testing.expect_value(t, limit_window_label(&pl.windows[0]), "5-hour")
	testing.expect_value(t, int(pl.windows[0].used_pct + 0.5), 38)
	testing.expect(t, pl.windows[0].resets_at == now + 2 * 3600 + 14 * 60, "5h reset parsed")
	testing.expect(t, !pl.windows[0].limited, "not limited")

	testing.expect_value(t, limit_window_label(&pl.windows[1]), "Weekly")
	testing.expect_value(t, int(pl.windows[1].used_pct + 0.5), 19)
	testing.expect_value(t, pl.windows[1].resets_at, i64(0)) // Unix epoch -> untouched window

	testing.expect_value(t, limit_window_label(&pl.windows[2]), "Claude & GPT · 5h")
	testing.expect_value(t, int(pl.windows[2].used_pct + 0.5), 55)

	// Depleted bucket -> limited=true, 100%.
	depleted := `{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.0,"reset_time":"2026-12-27T17:31:40Z"}]}]}}}`
	pl_dep: Provider_Limits
	ok_d, _ := limits_parse_antigravity_usage_output(depleted, &pl_dep, now)
	testing.expect(t, ok_d && pl_dep.count == 1 && pl_dep.windows[0].limited, "0 remaining marks limited")
	cb: [48]u8
	testing.expect_value(t, limits_window_countdown_detail(cb[:], &pl_dep.windows[0], now), "Limited · 45m")

	// Enterprise/managed admin account returns ok=true, managed=true, count=0.
	managed_json := `{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini","description":"Please contact your administrator for usage details.","buckets":[]}]}}}`
	pl_m: Provider_Limits
	ok_m, is_m := limits_parse_antigravity_usage_output(managed_json, &pl_m, now)
	testing.expect(t, ok_m && is_m && pl_m.count == 0, "managed admin account detected")

	// Failed/malformed probe returns ok=false.
	pl_bad: Provider_Limits
	ok_b, _ := limits_parse_antigravity_usage_output(`{"status":"ERROR"}`, &pl_bad, now)
	testing.expect(t, !ok_b, "ERROR status rejected")

	// Reset countdown formatting.
	fbuf: [24]u8
	testing.expect_value(t, limits_format_countdown(fbuf[:], now + 30, now), "<1m")
	testing.expect_value(t, limits_format_countdown(fbuf[:], now + 45 * 60, now), "45m")
	testing.expect_value(t, limits_format_countdown(fbuf[:], now + 2 * 3600 + 14 * 60, now), "2h 14m")
	testing.expect_value(t, limits_format_countdown(fbuf[:], now + 3 * 3600, now), "3h")
	testing.expect_value(t, limits_format_countdown(fbuf[:], now + 3 * 86400 + 4 * 3600, now), "3d 4h")
	testing.expect_value(t, limits_format_countdown(fbuf[:], now + 4 * 86400, now), "4d")
	testing.expect_value(t, limits_format_countdown(fbuf[:], now - 5, now), "")

	// RFC3339 reset time parsing in usage_limit.odin.
	hit := limit_text_detect("You have exhausted your daily quota. Resets at 2026-12-27T19:00:40Z.", now)
	testing.expect(t, hit.hit && hit.known && hit.resets_at == now + 2 * 3600 + 14 * 60, "RFC3339 reset parsed")

	// Broadcast updates g_limits.gemini and popover height accounts for it.
	saved_lim := g_limits
	defer g_limits = saved_lim
	g_limits = {}
	testing.expect(t, limits_apply_broadcast("gemini", fmt.tprintf(`{{"limited":true,"resets_at":%d}}`, diri_now_unix() + 1800)), "gemini broadcast applied")
	testing.expect_value(t, g_limits.gemini.count, 1)
	testing.expect(t, limits_popover_height() > 0, "popover height includes gemini limits")
}

// ── 4. Headless Metal 2x Retina Visual Screenshots (Dark + Light) ───────────
// Run with `DIRI_T3_PARITY5_PNG=/tmp/t3-parity5-shots` to render screenshots for inspection.

@(test)
test_t3_parity5_visual_screenshots :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin {
		return
	}
	defer free_all(context.temp_allocator)
	png, has_png := os.lookup_env("DIRI_T3_PARITY5_PNG", context.allocator)
	defer if has_png do delete(png)
	if !has_png || len(png) == 0 do return
	_ = os.make_directory_all(png)

	home := fmt.aprintf("%s/../build/test-homes/t3p5-vis-%d", #directory, os.get_pid())
	defer delete(home)
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer wl_remove_tree(home)

	old_home, had_home := os.lookup_env("HOME", context.allocator)
	defer {
		if had_home { os.set_env("HOME", old_home); delete(old_home) }
	}
	os.set_env("HOME", home)

	diri_os_wake_owner_only(true)
	saved_limits := g_limits
	saved_bank := models_bank_published()
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.dark_mode = true
		mcpx_elicit_ui_clear()
		store_state_destroy(&g_app.client.state)
		g_limits = saved_limits
		models_bank_publish(saved_bank)
	}

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F, n := 30) { for _ in 0 ..< n do _ = frame(f) }
	shot :: proc(f: ^F, dir, name: string) {
		bg := f.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", dir, name), f.qc, f.w, f.h, &bg[0])
	}

	f := F{w = 1120, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true

	// Seed a realistic active chat session so the MCP Elicitation card docks cleanly above the composer.
	st := &g_app.client.state
	store_state_destroy(st)
	store_state_init(st)
	append(&st.groups, Store_Group{name = strings.clone("diri"), path = strings.clone("/Users/dev/diri")})
	th := Store_Thread{
		id        = strings.clone("t-elicit-demo"),
		group_idx = 0,
		title     = strings.clone("Deploy staging release"),
		cwd       = strings.clone("/Users/dev/diri"),
		model_id  = strings.clone("claude-opus-4-6"),
		running   = true,
	}
	append(&th.messages, Store_Message{
		from_user = true,
		text      = strings.clone("Deploy v2.4.1 to staging via the Release MCP server and notify #releases."),
	})
	append(&th.messages, Store_Message{
		from_user = false,
		model_id  = strings.clone("claude-opus-4-6"),
		text      = strings.clone("Starting the release workflow. The Release server requested deployment details before proceeding."),
	})
	append(&st.threads, th)
	g_app.client.has_state = true
	g_app.client.dirty_version += 1
	g_app.client.roster_version += 1
	sync_app_from_daemon(&g_app)
	g_app.layout_store.restored = true
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = spring_init(1)
	if g_app.agent_count > 0 do select_agent(&g_app, 0)
	settle(&f, 6)

	// 1 & 2. MCP Elicitation form card above the composer (Dark & Light).
	elicit_ev := `{
		"ev": "mcpx_elicit",
		"items": [{
			"id": "elicit-demo-1",
			"server": "Release manager",
			"session": "t-elicit-demo",
			"message": "Confirm deployment parameters for this release.",
			"schema": {
				"type": "object",
				"properties": {
					"release_tag": {"type": "string", "title": "Release tag", "minLength": 1, "default": "v2.4.1"},
					"environment": {"type": "string", "title": "Target environment", "oneOf": [
						{"const": "staging", "title": "Staging", "description": "Pre-production verification cluster"},
						{"const": "prod", "title": "Production", "description": "Live customer traffic"}
					], "default": "staging"},
					"notify_channel": {"type": "boolean", "title": "Post summary to #releases", "default": true}
				},
				"required": ["release_tag", "environment", "notify_channel"]
			},
			"field_order": ["release_tag", "environment", "notify_channel"]
		}]
	}`
	ev_v, _ := json.parse(transmute([]u8)elicit_ev, parse_integers = true, allocator = context.temp_allocator)
	mcpx_elicit_client_apply(ev_v.(json.Object))
	settle(&f)
	shot(&f, png, "01-mcp-elicit-dark")

	g_app.dark_mode = false
	settle(&f)
	shot(&f, png, "02-mcp-elicit-light")
	g_app.dark_mode = true
	mcpx_elicit_ui_clear()

	// Seed realistic usage + live Claude, Codex, and Gemini (Antigravity) quota limits.
	now := diri_now_unix()
	u := &g_app.usage_today
	u^ = {}
	u.scanned = true
	u.day_start_unix = (now / 86400) * 86400
	today_idx := USAGE_HISTORY_DAYS - 1
	for i in 0 ..< USAGE_HISTORY_DAYS {
		u.days[i].day_unix = u.day_start_unix - i64(today_idx - i) * 86400
	}
	add_u :: proc(u: ^Usage_Today_Summary, d: int, p: Usage_Provider, model: string, in_t, out_t, cr_t: i64, cost: f64) {
		b := Usage_Bucket{
			input_tokens       = in_t,
			output_tokens      = out_t,
			cache_read_tokens  = cr_t,
			cost_usd           = cost,
			estimated_cost_usd = cost,
			turns              = 5,
		}
		usage_bucket_add(&u.days[d].by_provider[p], b)
		if d == USAGE_HISTORY_DAYS - 1 {
			usage_bucket_add(&u.by_provider[p], b)
			usage_bucket_add(&u.total, b)
		}
		mi := -1
		for i in 0 ..< u.model_count {
			if u.models[i].provider == p && string(u.models[i].name_buf[:u.models[i].name_len]) == model {
				mi = i
				break
			}
		}
		if mi < 0 && u.model_count < USAGE_MAX_MODELS {
			mi = u.model_count
			u.model_count += 1
			u.models[mi].provider = p
			n := min(len(model), len(u.models[mi].name_buf))
			copy(u.models[mi].name_buf[:n], model[:n])
			u.models[mi].name_len = n
		}
		if mi >= 0 {
			u.models[mi].days_cost[d] += cost
			u.models[mi].days_estimated[d] += cost
			u.models[mi].days_toks[d] += in_t + out_t + cr_t
		}
	}
	for d in 0 ..< 7 {
		idx := today_idx - d
		sc := 1.0 - f64(d) * 0.08
		add_u(u, idx, .Claude, "claude-opus-4-6", i64(290_000 * sc), i64(36_000 * sc), i64(380_000 * sc), 4.20 * sc)
		add_u(u, idx, .Codex, "gpt-5.4", i64(180_000 * sc), i64(24_000 * sc), i64(110_000 * sc), 2.10 * sc)
		add_u(u, idx, .Gemini, "gemini-3.5-pro", i64(220_000 * sc), i64(31_000 * sc), i64(140_000 * sc), 1.85 * sc)
	}
	u.today_hours[10][.Claude] = Usage_Bucket{input_tokens = 140_000, output_tokens = 18_000, cost_usd = 2.10, estimated_cost_usd = 2.10}
	u.today_hours[12][.Gemini] = Usage_Bucket{input_tokens = 120_000, output_tokens = 16_000, cost_usd = 1.15, estimated_cost_usd = 1.15}
	u.today_hours[14][.Codex] = Usage_Bucket{input_tokens = 110_000, output_tokens = 14_000, cost_usd = 1.35, estimated_cost_usd = 1.35}
	u.today_hours[16][.Gemini] = Usage_Bucket{input_tokens = 100_000, output_tokens = 15_000, cost_usd = 0.70, estimated_cost_usd = 0.70}
	u.prices_count = 120
	u.prices_updated_unix = now
	usage_refresh_label(u)

	g_limits = {}
	g_limits.claude.checked_at = now
	limits_set_window(&g_limits.claude, "5h", "5-hour", 38, now + 2 * 3600 + 45 * 60, false)
	limits_set_window(&g_limits.claude, "7d", "Weekly", 54, now + 4 * 86400 + 6 * 3600, false)
	g_limits.codex.checked_at = now
	limits_set_window(&g_limits.codex, "primary", "5-hour", 22, now + 3 * 3600 + 20 * 60, false)
	limits_set_window(&g_limits.codex, "secondary", "Weekly", 41, now + 5 * 86400 + 12 * 3600, false)
	g_limits.gemini.checked_at = now
	limits_set_window(&g_limits.gemini, "gemini-5h", "5-hour", 62, now + 2 * 3600 + 14 * 60, false)
	limits_set_window(&g_limits.gemini, "gemini-weekly", "Weekly", 28, now + 5 * 86400 + 18 * 3600, false)
	limits_set_window(&g_limits.gemini, "3p-5h", "Claude & GPT · 5h", 45, now + 1 * 3600 + 35 * 60, false)

	// 3 & 4. Settings > Usage with Plan limits (Claude Code, Codex, Gemini/Antigravity) — Dark & Light.
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	g_app.settings_tab = .Usage
	g_app.usage_view.range_mode = 1
	settle(&f)
	shot(&f, png, "03-usage-antigravity-dark")

	g_app.dark_mode = false
	settle(&f)
	shot(&f, png, "04-usage-antigravity-light")
	g_app.dark_mode = true
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)

	// 5 & 6. Sidebar Usage Popover with Gemini/Antigravity limits alongside Claude & Codex — Dark & Light.
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_USAGE_POPOVER, kind = .Dropdown})
	settle(&f)
	shot(&f, png, "05-usage-popover-dark")

	g_app.dark_mode = false
	settle(&f)
	shot(&f, png, "06-usage-popover-light")
}
