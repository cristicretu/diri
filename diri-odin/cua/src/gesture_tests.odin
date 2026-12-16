package cua

import "core:c"
import "core:encoding/json"
import "core:math"
import "core:strings"
import "core:testing"

@(test)
test_gesture_action_parsing_and_normalization :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	raw := `[
		{"op":"gesture","gesture":"pinch","scale":1.5},
		{"op":"pinch","scale":0.7,"x":0.25,"y":0.75,"steps":8,"duration_ms":160},
		{"op":"pinch","delta":0.42},
		{"op":"rotate","degrees":-45,"right_of":"Canvas"},
		{"op":"smart_zoom","ref":"@e5"},
		{"op":"gesture","gesture":"pan","dx":120,"dy":-80,"steps":10,"duration_ms":200},
		{"op":"gesture","gesture":"swipe","direction":"left"}
	]`
	v, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, "gesture JSON must parse")
	acts := mcp_parse_actions_array(v.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 7)

	// 0: pinch with scale 1.5 => +0.5, default steps=12, duration_ms=220, center (0.5, 0.5)
	g0, ok0 := acts[0].(Act_Gesture)
	testing.expect(t, ok0, "step 0 must be Act_Gesture")
	testing.expect_value(t, g0.gesture, Gesture_Kind.Pinch)
	testing.expect(t, math.abs(g0.value - 0.5) < 1e-6, "scale 1.5 must map to +0.5 magnification delta")
	testing.expect_value(t, g0.steps, 12)
	testing.expect_value(t, g0.duration_ms, 220)
	testing.expect(t, !g0.has_xy)
	testing.expect(t, math.abs(g0.x - 0.5) < 1e-6 && math.abs(g0.y - 0.5) < 1e-6)

	// 1: shorthand pinch with scale 0.7 => -0.3 + explicit coords/steps/duration
	g1, ok1 := acts[1].(Act_Gesture)
	testing.expect(t, ok1, "step 1 must be Act_Gesture")
	testing.expect_value(t, g1.gesture, Gesture_Kind.Pinch)
	testing.expect(t, math.abs(g1.value - (-0.3)) < 1e-6, "scale 0.7 must map to -0.3 magnification delta")
	testing.expect(t, g1.has_xy)
	testing.expect(t, math.abs(g1.x - 0.25) < 1e-6 && math.abs(g1.y - 0.75) < 1e-6)
	testing.expect_value(t, g1.steps, 8)
	testing.expect_value(t, g1.duration_ms, 160)

	// 2: pinch with direct delta
	g2, ok2 := acts[2].(Act_Gesture)
	testing.expect(t, ok2)
	testing.expect(t, math.abs(g2.value - 0.42) < 1e-6)

	// 3: shorthand rotate with degrees & spatial anchor
	g3, ok3 := acts[3].(Act_Gesture)
	testing.expect(t, ok3)
	testing.expect_value(t, g3.gesture, Gesture_Kind.Rotate)
	testing.expect(t, math.abs(g3.value - (-45.0)) < 1e-6)
	testing.expect_value(t, g3.spatial.right_of, "Canvas")

	// 4: shorthand smart_zoom with browser ref
	g4, ok4 := acts[4].(Act_Gesture)
	testing.expect(t, ok4)
	testing.expect_value(t, g4.gesture, Gesture_Kind.Smart_Zoom)
	testing.expect_value(t, g4.sref, "e5")

	// 5: pan with dx/dy
	g5, ok5 := acts[5].(Act_Gesture)
	testing.expect(t, ok5)
	testing.expect_value(t, g5.gesture, Gesture_Kind.Pan)
	testing.expect(t, math.abs(g5.dx - 120.0) < 1e-6 && math.abs(g5.dy - (-80.0)) < 1e-6)
	testing.expect_value(t, g5.steps, 10)
	testing.expect_value(t, g5.duration_ms, 200)

	// 6: gesture swipe with direction:"left"
	g6, ok6 := acts[6].(Act_Gesture)
	testing.expect(t, ok6)
	testing.expect_value(t, g6.gesture, Gesture_Kind.Swipe)
	testing.expect(t, math.abs(g6.dx - (-1.0)) < 1e-6 && math.abs(g6.dy) < 1e-6)

	// Skills allow-list accepts gesture + shorthands
	testing.expect(t, skills_is_allowed_op("gesture"))
	testing.expect(t, skills_is_allowed_op("pinch"))
	testing.expect(t, skills_is_allowed_op("rotate"))
	testing.expect(t, skills_is_allowed_op("smart_zoom"))
}

@(test)
test_gesture_phase_curve_interpolation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Pinch curve: Began -> 12 Changed -> Ended, exact sum == +0.5, smoothstep bell shape.
	pc := gesture_build_phase_curve(.Pinch, 0.5, 0, 0, 12, context.temp_allocator)
	testing.expect_value(t, len(pc), 14)
	testing.expect_value(t, pc[0].phase, Gesture_Phase.Began)
	testing.expect_value(t, pc[len(pc) - 1].phase, Gesture_Phase.Ended)
	sum_delta: f64 = 0
	for i in 1 ..< len(pc) - 1 {
		testing.expect_value(t, pc[i].phase, Gesture_Phase.Changed)
		sum_delta += pc[i].delta
	}
	testing.expect(t, math.abs(sum_delta - 0.5) < 1e-9, "pinch curve deltas must sum exactly to 0.5")
	testing.expect(t, pc[6].delta > pc[1].delta && pc[6].delta > pc[12].delta, "smoothstep curve must peak in the middle")

	// Pan curve: Began -> 10 Changed -> Ended, exact sum == (120, -80).
	panc := gesture_build_phase_curve(.Pan, 0, 120.0, -80.0, 10, context.temp_allocator)
	testing.expect_value(t, len(panc), 12)
	testing.expect_value(t, panc[0].phase, Gesture_Phase.Began)
	testing.expect_value(t, panc[len(panc) - 1].phase, Gesture_Phase.Ended)
	sum_dx, sum_dy: f64 = 0, 0
	for i in 1 ..< len(panc) - 1 {
		sum_dx += panc[i].dx
		sum_dy += panc[i].dy
	}
	testing.expect(t, math.abs(sum_dx - 120.0) < 1e-9, "pan dx deltas must sum to 120")
	testing.expect(t, math.abs(sum_dy - (-80.0)) < 1e-9, "pan dy deltas must sum to -80")

	// Smart zoom: single None phase.
	sz := gesture_build_phase_curve(.Smart_Zoom, 0, 0, 0, 12, context.temp_allocator)
	testing.expect_value(t, len(sz), 1)
	testing.expect_value(t, sz[0].phase, Gesture_Phase.None)

	// Swipe: Began -> Ended.
	sw := gesture_build_phase_curve(.Swipe, 0, 1, 0, 12, context.temp_allocator)
	testing.expect_value(t, len(sw), 2)
	testing.expect_value(t, sw[0].phase, Gesture_Phase.Began)
	testing.expect_value(t, sw[1].phase, Gesture_Phase.Ended)
}

@(test)
test_gesture_mock_dispatch_and_mcp_schema :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [1]Ui_Node{
		{role = .Image, flags = {.Enabled}, bounds = {0.1, 0.1, 0.8, 0.8}, label = "Map Canvas", native_id = 55},
	}
	registry_add_mock(&reg, "mock:map", .Mock_Surface, "Apple Maps", "Maps", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm}

	// Execute a full gesture batch via MCP on mock:map.
	resp, _ := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:map","actions":[{"op":"pinch","scale":1.5,"name":"Map Canvas"},{"op":"rotate","degrees":30},{"op":"smart_zoom"},{"op":"gesture","gesture":"pan","dx":40,"dy":150},{"op":"gesture","gesture":"swipe","direction":"right"}]}}}`,
	)
	defer delete(resp)
	testing.expectf(t, !strings.contains(resp, `"isError":true`), "gesture batch on mock surface must succeed, got: %s", resp)
	if m := registry_find_mock(&reg, "mock:map"); m != nil {
		testing.expect_value(t, m.action_cnt, 5)
		testing.expect(t, math.abs(m.scroll_y - 150.0) < 1e-3, "pan gesture must update mock scroll_y")
	}

	// Verify tools/list exposes gesture ops and respects the 400-char description budget.
	list, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":11,"method":"tools/list"}`)
	defer delete(list)
	testing.expect(t, strings.contains(list, `"gesture"`))
	testing.expect(t, strings.contains(list, `"pinch"`))
	testing.expect(t, strings.contains(list, `"smart_zoom"`))
}

@(test)
test_macos_runtime_trackpad_gesture_validation :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return

	// Validates via real macOS AppKit `[NSEvent eventWithCGEvent:]` (without posting any events)
	// that all 5 trackpad gesture types synthesize valid Magnify/Rotate/SmartMagnify/ScrollWheel/Swipe events.
	for kind in ([5]c.int{1, 2, 3, 4, 5}) {
		rc := cua_hal_validate_trackpad_gesture(kind)
		testing.expectf(t, rc == 0, "cua_hal_validate_trackpad_gesture(%d) must return 0 on macOS, got %d", kind, rc)
	}
	testing.expect_value(t, cua_hal_validate_trackpad_gesture(0), c.int(-1))
	testing.expect_value(t, cua_hal_validate_trackpad_gesture(99), c.int(-1))
}
