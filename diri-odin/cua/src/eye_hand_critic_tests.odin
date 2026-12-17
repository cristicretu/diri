package cua

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
test_eye_hand_critic_text_landing_evaluation :: proc(t: ^testing.T) {
	// 1. Clean exact match (ASCII + Spanish + Arabic + emoji)
	ev_ok := critic_evaluate_text_landing("¡Hola! مرحبا 🚀", "¡Hola! مرحبا 🚀", true)
	testing.expect(t, ev_ok.ok, "exact multilingual match should pass critic")
	testing.expect(t, !ev_ok.stray_prefix)
	testing.expect(t, !ev_ok.dropped_chars)

	// 2. Leftover prefix from failed Cmd+A in replace mode
	ev_prefix := critic_evaluate_text_landing("New Subject", "Old DraftNew Subject", true)
	testing.expect(t, !ev_prefix.ok, "leftover prefix must fail critic in replace mode")
	testing.expect(t, ev_prefix.stray_prefix, "stray_prefix flag must be set")

	// 3. Dropped Unicode / RTL / accented character
	ev_uni := critic_evaluate_text_landing("¡Colaboración! مرحبا", "Colaboracion ", true)
	testing.expect(t, !ev_uni.ok, "dropped Unicode accents/RTL must fail critic")
	testing.expect(t, ev_uni.dropped_chars, "dropped_chars flag must be set")

	// 4. Non-replace (insert / patch) mode allows surrounding text
	ev_ins := critic_evaluate_text_landing("€145k", "Summary: café revenue is €145k. Footnote intact.", false)
	testing.expect(t, ev_ins.ok, "insert/patch mode should accept landed substring inside surrounding document")
}

@(test)
test_eye_hand_critic_autofix_and_batch_json :: proc(t: ^testing.T) {
	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	sm: Session_Manager
	session_manager_init(&sm, enable_overlay = false)
	defer session_manager_destroy(&sm)

	nodes := []Ui_Node{
		{native_id = 42, role = .Text_Field, flags = {.Focusable, .Enabled, .Editable, .Focused}, bounds = {0.1, 0.2, 0.7, 0.08},
		 label = "Subject", value = "STRAY_PREFIX_DRAFT"},
	}
	registry_add_mock(&reg, "mock:composer", .Mock_Surface, "New Message", "Mail", nodes)
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	// Simulate a failed Cmd+A (existing value has stray prefix) and invoke critic_verify_text_action with auto_fix=true
	info, ok_i := registry_resolve_surface(&reg, &sm, "mock:composer", context.temp_allocator)
	testing.expect(t, ok_i)
	m := registry_find_mock(&reg, "mock:composer")
	delete(m.nodes[0].value)
	m.nodes[0].value = strings.clone("STRAY_PREFIX_Final Proposal")

	node_ref := m.nodes[0]
	crep := critic_verify_text_action(&reg, info, &node_ref, "Final Proposal", true, true, context.temp_allocator)
	testing.expect(t, crep.ran)
	testing.expect(t, crep.critic_ok, "auto_fix retry should verify cleanly")
	testing.expect(t, crep.auto_fixed, "auto_fixed must be true after retrying stray prefix")
	testing.expect_value(t, crep.observed_delta, "Final Proposal")
	testing.expect_value(t, m.nodes[0].value, "Final Proposal")

	// Also verify top-level `critic: true` on `cua_act` JSON response
	act_v, _ := json.parse(transmute([]u8)string(`{
		"surface": "mock:composer",
		"critic": true,
		"auto_fix": true,
		"actions": [{"op": "fill", "name": "Subject", "text": "Q4 Launch — España"}]
	}`), allocator = context.temp_allocator)
	payload, is_err := mcp_dispatch_tool(&ctx, "cua_act", act_v.(json.Object), context.temp_allocator)
	testing.expect(t, !is_err, payload)
	testing.expect(t, strings.contains(payload, `"critic_ok":true`), payload)
	testing.expect(t, strings.contains(payload, `"observed_delta":"Q4 Launch — España"`), payload)
}

@(test)
test_eye_hand_critic_canvas_inspect_low_zoom_and_collision :: proc(t: ^testing.T) {
	// 1. Parse normal canvas response
	ci_norm := reflex_parse_canvas_inspect_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"zoom_pct":100.0,"is_zoom_normal":true,"free_rect":[0.4,0.3,0.5,0.5],"occupied_ratio":0.24,"elapsed_ms":0.36}}`,
	)
	testing.expect(t, ci_norm.ok)
	testing.expect_value(t, ci_norm.zoom_pct, f32(100.0))
	testing.expect(t, ci_norm.is_zoom_normal)
	ev_ok := critic_evaluate_canvas_state({}, ci_norm, false, 0.2, 0.2, 0.5, 0.5)
	testing.expect(t, ev_ok.ok, "normal 100% zoom with 24% occupancy should pass")

	// 2. Detect tldraw-style 5% zoom anomaly!
	ci_tiny := reflex_parse_canvas_inspect_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"zoom_pct":5.0,"free_rect":[0.05,0.05,0.9,0.9],"occupied_ratio":0.02,"elapsed_ms":0.34}}`,
	)
	testing.expect(t, ci_tiny.ok)
	testing.expect(t, !ci_tiny.is_zoom_normal, "5% zoom must derive is_zoom_normal=false")
	ev_low := critic_evaluate_canvas_state(ci_norm, ci_tiny, true, 0.2, 0.2, 0.5, 0.5)
	testing.expect(t, !ev_low.ok)
	testing.expect(t, ev_low.low_zoom, "5% zoom must trigger low_zoom")
	testing.expect(t, strings.contains(ev_low.warning, "5.0%"), ev_low.warning)

	// 3. Detect shape collision / clipping
	ci_col := reflex_parse_canvas_inspect_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"zoom_pct":100.0,"is_zoom_normal":true,"free_rect":[0.0,0.0,0.1,0.1],"occupied_ratio":0.94,"collision":true,"clipped":true}}`,
	)
	testing.expect(t, ci_col.ok)
	ev_col := critic_evaluate_canvas_state(ci_norm, ci_col, true, 0.2, 0.2, 0.995, 0.5)
	testing.expect(t, !ev_col.ok)
	testing.expect(t, ev_col.collided, "collision/clipping must trigger collided=true")

	// 4. Verify critic JSON serialization includes full canvas telemetry
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"executed":1`)
	critic_write_json_fields(&sb, Critic_Report{
		ran            = true,
		critic_ok      = false,
		auto_fixed     = false,
		warning        = ev_low.warning,
		has_canvas     = true,
		zoom_pct       = ci_tiny.zoom_pct,
		is_zoom_normal = ci_tiny.is_zoom_normal,
		free_rect      = ci_tiny.free_rect,
		occupied_ratio = ci_tiny.occupied_ratio,
		collision      = false,
	})
	strings.write_byte(&sb, '}')
	js := strings.to_string(sb)
	parsed, perr := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, js)
	obj := parsed.(json.Object)
	testing.expect(t, !jbool(obj, "critic_ok", true))
	canvas_obj := obj["canvas"].(json.Object)
	testing.expect_value(t, jf32(canvas_obj, "zoom_pct", 0), f32(5.0))
	testing.expect(t, !jbool(canvas_obj, "is_zoom_normal", true))
}

@(private = "file")
g_test_ocr_calls: int
@(private = "file")
g_test_ocr_rx, g_test_ocr_ry, g_test_ocr_rw, g_test_ocr_rh: f32
@(private = "file")
g_test_ocr_return_text: string

@(private = "file")
test_mock_ocr_probe :: proc(
	info: Surface_Info,
	rx, ry, rw, rh: f32,
	allocator := context.temp_allocator,
) -> (string, bool) {
	_ = info
	g_test_ocr_calls += 1
	g_test_ocr_rx = rx
	g_test_ocr_ry = ry
	g_test_ocr_rw = rw
	g_test_ocr_rh = rh
	return strings.clone(g_test_ocr_return_text, allocator), true
}

@(test)
test_patch_text_critic_autofix_never_wipes_multiline_doc_on_ocr_mismatch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	sm: Session_Manager
	session_manager_init(&sm, enable_overlay = false)
	defer session_manager_destroy(&sm)

	// Simulate TextEdit layout: toolbar/ruler across the top (y=0..0.12) and
	// focused AXTextArea below it (y=0.14..0.98) containing a multi-line document.
	nodes := []Ui_Node{
		{native_id = 101, role = .Static_Text, flags = {.Enabled, .Window_Chrome}, bounds = {0.0, 0.0, 1.0, 0.12},
		 label = "Untitled 2 Edited Helvetica Regular 12 10 12 14 16"},
		{native_id = 202, role = .Text_Field, flags = {.Focusable, .Enabled, .Editable, .Focused}, bounds = {0.02, 0.14, 0.96, 0.84},
		 label = "Document Body",
		 value = "Line 1: Outreach Notes\nLine 2: Code 8usines$ pending\nLine 3: Follow-up scheduled for Thursday"},
	}
	registry_add_mock(&reg, "mock:textedit_doc", .Mock_Surface, "Untitled 2", "TextEdit", nodes)

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	g_test_ocr_calls = 0
	g_test_ocr_rx, g_test_ocr_ry, g_test_ocr_rw, g_test_ocr_rh = 0, 0, 0, 0
	// Simulate the exact live Vision OCR misread: `[VERIFIED]` read as `tVERIFIEDJ`.
	g_test_ocr_return_text = "Line 1: Outreach Notes Line 2: Code 8usines$ tVERIFIEDJ pending Line 3: Follow-up scheduled for Thursday"
	prev_hook := critic_set_ocr_override(test_mock_ocr_probe)
	defer critic_set_ocr_override(prev_hook)

	// 1. patch_text with critic:true + auto_fix:true + verify_ocr:true and simulated OCR mismatch.
	// Must strictly crop ROI to AXTextArea, return critic_ok:false, and NEVER wipe surrounding lines!
	act_v, perr := json.parse(transmute([]u8)string(`{
		"surface": "mock:textedit_doc",
		"critic": true,
		"auto_fix": true,
		"actions": [{
			"op": "patch_text",
			"find_text": "8usines$",
			"replace_text": "8usines$ [VERIFIED]",
			"verify_ocr": true
		}]
	}`), allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	payload, is_err := mcp_dispatch_tool(&ctx, "cua_act", act_v.(json.Object), context.temp_allocator)
	testing.expect(t, !is_err, payload)
	testing.expect(t, strings.contains(payload, `"critic_ok":false`), payload)
	testing.expect(t, strings.contains(payload, `"auto_fixed":false`), payload)
	testing.expect(t, strings.contains(payload, `full-field overwrite refused`), payload)

	// OCR ROI must strictly match the AXTextArea bounds (never bleeding into the top toolbar/ruler).
	testing.expect_value(t, g_test_ocr_calls, 1)
	testing.expect_value(t, g_test_ocr_rx, f32(0.02))
	testing.expect_value(t, g_test_ocr_ry, f32(0.14))
	testing.expect_value(t, g_test_ocr_rw, f32(0.96))
	testing.expect_value(t, g_test_ocr_rh, f32(0.84))

	// All surrounding lines MUST remain completely intact!
	m := registry_find_mock(&reg, "mock:textedit_doc")
	testing.expect(t, m != nil)
	expected_doc := "Line 1: Outreach Notes\nLine 2: Code 8usines$ [VERIFIED] pending\nLine 3: Follow-up scheduled for Thursday"
	testing.expect_value(t, m.nodes[1].value, expected_doc)

	// 2. patch_text WITHOUT verify_ocr on an AX surface must verify via AXValue alone (0 OCR calls!).
	g_test_ocr_calls = 0
	act_v2, perr2 := json.parse(transmute([]u8)string(`{
		"surface": "mock:textedit_doc",
		"critic": true,
		"auto_fix": true,
		"actions": [{
			"op": "patch_text",
			"find_text": "Thursday",
			"replace_text": "Friday"
		}]
	}`), allocator = context.temp_allocator)
	testing.expect(t, perr2 == .None)
	payload2, is_err2 := mcp_dispatch_tool(&ctx, "cua_act", act_v2.(json.Object), context.temp_allocator)
	testing.expect(t, !is_err2, payload2)
	testing.expect(t, strings.contains(payload2, `"critic_ok":true`), payload2)
	testing.expect_value(t, g_test_ocr_calls, 0)
	testing.expect(t, strings.contains(m.nodes[1].value, "Line 1: Outreach Notes"), m.nodes[1].value)
	testing.expect(t, strings.contains(m.nodes[1].value, "Line 2: Code 8usines$ [VERIFIED] pending"), m.nodes[1].value)
	testing.expect(t, strings.contains(m.nodes[1].value, "Line 3: Follow-up scheduled for Friday"), m.nodes[1].value)

	// 3. critic_verify_text_action in non-replace mode (insert/patch) must NEVER wipe the field even with auto_fix=true.
	info, ok_i := registry_resolve_surface(&reg, &sm, "mock:textedit_doc", context.temp_allocator)
	testing.expect(t, ok_i)
	doc_node := m.nodes[1]
	before_insert_critic := strings.clone(m.nodes[1].value, context.temp_allocator)
	crep_non_replace := critic_verify_text_action(&reg, info, &doc_node, "MISSING_FRAGMENT", false, true, context.temp_allocator)
	testing.expect(t, !crep_non_replace.critic_ok, "missing fragment should report critic_ok=false")
	testing.expect(t, !crep_non_replace.auto_fixed, "non-replace mode must never run full-field auto_fix")
	testing.expect_value(t, m.nodes[1].value, before_insert_critic)
}
