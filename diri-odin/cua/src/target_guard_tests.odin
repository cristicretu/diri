package cua

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(private = "file")
tg_fill_checker_luma :: proc(buf: []u8, shift_x := 0, shift_y := 0, invert := false) {
	for y in 0 ..< 16 {
		for x in 0 ..< 16 {
			sx := x - shift_x
			sy := y - shift_y
			// Rich localized icon pattern (non-periodic so pure-shift has a sharp minimum).
			v: u8 = 28
			if sx >= 4 && sx <= 11 && sy >= 4 && sy <= 11 {
				v = 228
				if sx >= 6 && sx <= 9 && sy >= 6 && sy <= 9 {
					v = 64
				}
			} else if sx >= 2 && sx <= 13 && sy == 12 {
				v = 180
			}
			if invert do v = 255 - v
			buf[y * 16 + x] = v
		}
	}
}

@(private = "file")
tg_dispatch :: proc(ctx: ^Mcp_Context, tool: string, args_json: string) -> (string, bool) {
	v, perr := json.parse(transmute([]u8)args_json, allocator = context.temp_allocator)
	if perr != .None do return "json parse error", true
	return mcp_dispatch_tool(ctx, tool, v.(json.Object), context.temp_allocator)
}

@(test)
test_target_guard_ax_all_refusal_reasons_and_clean_pass :: proc(t: ^testing.T) {
	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	sm: Session_Manager
	session_manager_init(&sm, enable_overlay = false)
	defer session_manager_destroy(&sm)

	nodes := []Ui_Node{
		{native_id = 101, role = .Button, flags = {.Focusable, .Enabled}, bounds = {0.10, 0.20, 0.14, 0.06}, label = "Save"},
		{native_id = 102, role = .Text_Field, flags = {.Focusable, .Enabled, .Editable}, bounds = {0.10, 0.35, 0.30, 0.06}, label = "Title", value = "Draft"},
	}
	registry_add_mock(&reg, "mock:guard", .Mock_Surface, "Editor", "Notes", nodes)
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	// Observe once to populate read-time Target_Fingerprint table in the ping-pong arena.
	obs, oerr := tg_dispatch(&ctx, "cua_observe", `{"surface":"mock:guard","mode":"tree"}`)
	testing.expect(t, !oerr, obs)
	sess := session_find_by_surface(&sm, "mock:guard")
	testing.expect(t, sess != nil)
	snap := session_curr_snapshot(sess)
	testing.expect(t, snap != nil && len(snap.fingerprints) == 2, "snapshot must store per-@ref fingerprints")
	testing.expect_value(t, snap.fingerprints[0].label, "Save")
	testing.expect_value(t, snap.fingerprints[0].role, Node_Role.Button)

	m := registry_find_mock(&reg, "mock:guard")
	testing.expect(t, m != nil)

	// 1. Clean passing match in fast_path:"guard" executes action & skips redundant re-observe.
	p_ok, e_ok := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:guard","fast_path":"guard","actions":[{"op":"click","ref":"@1"}]}`)
	testing.expect(t, !e_ok, p_ok)
	testing.expect_value(t, m.action_cnt, 1)
	testing.expect(t, strings.contains(p_ok, `"fast_path":"guard"`), p_ok)
	testing.expect(t, strings.contains(p_ok, `"passed":true`), p_ok)
	testing.expect(t, strings.contains(p_ok, `"refused":false`), p_ok)
	testing.expect(t, !strings.contains(p_ok, `"target_changed":true`), p_ok)

	// 2. Relabelled ("Save" -> "Delete"): MUST refuse BEFORE injecting click!
	delete(m.nodes[0].label)
	m.nodes[0].label = strings.clone("Delete")
	p_rel, e_rel := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:guard","fast_path":"guard","actions":[{"op":"click","ref":"@1"}]}`)
	testing.expect(t, !e_rel, p_rel)
	testing.expect_value(t, m.action_cnt, 1) // Zero input injected!
	testing.expect(t, strings.contains(p_rel, `"target_changed":true`), p_rel)
	testing.expect(t, strings.contains(p_rel, `"reason":"relabelled"`), p_rel)
	testing.expect(t, strings.contains(p_rel, `"changed_region":[`), p_rel)
	testing.expect(t, strings.contains(p_rel, `"snapshot_hint":`), p_rel)

	// 3. Shadow mode on same drifted target: logs drift telemetry, MUST NOT block execution!
	// Re-observe clean "Save" first, then mutate to "Delete" so snapshot expects "Save".
	delete(m.nodes[0].label)
	m.nodes[0].label = strings.clone("Save")
	_, _ = tg_dispatch(&ctx, "cua_observe", `{"surface":"mock:guard","mode":"tree"}`)
	delete(m.nodes[0].label)
	m.nodes[0].label = strings.clone("Delete")
	p_sh, e_sh := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:guard","fast_path":"shadow","actions":[{"op":"click","ref":"@1"}]}`)
	testing.expect(t, !e_sh, p_sh)
	testing.expect_value(t, m.action_cnt, 2) // Action DID execute in shadow mode!
	testing.expect(t, strings.contains(p_sh, `"fast_path":"shadow"`), p_sh)
	testing.expect(t, strings.contains(p_sh, `"shadow_drifted":true`), p_sh)
	testing.expect(t, strings.contains(p_sh, `"refused":false`), p_sh)
	testing.expect(t, strings.contains(p_sh, `"reason":"relabelled"`), p_sh)

	// 4. Role changed (.Button -> .Text_Field)
	delete(m.nodes[0].label)
	m.nodes[0].label = strings.clone("Save")
	m.nodes[0].role = .Button
	_, _ = tg_dispatch(&ctx, "cua_observe", `{"surface":"mock:guard","mode":"tree"}`)
	m.nodes[0].role = .Text_Field
	p_role, _ := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:guard","fast_path":"guard","actions":[{"op":"click","ref":"@1"}]}`)
	testing.expect_value(t, m.action_cnt, 2)
	testing.expect(t, strings.contains(p_role, `"target_changed":true`), p_role)
	testing.expect(t, strings.contains(p_role, `"reason":"role_changed"`), p_role)

	// 5. Moved (center shifted > 0.04 viewport)
	m.nodes[0].role = .Button
	m.nodes[0].bounds = {0.10, 0.20, 0.14, 0.06}
	_, _ = tg_dispatch(&ctx, "cua_observe", `{"surface":"mock:guard","mode":"tree"}`)
	m.nodes[0].bounds.x = 0.28
	p_mov, _ := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:guard","fast_path":"guard","actions":[{"op":"click","ref":"@1"}]}`)
	testing.expect_value(t, m.action_cnt, 2)
	testing.expect(t, strings.contains(p_mov, `"target_changed":true`), p_mov)
	testing.expect(t, strings.contains(p_mov, `"reason":"moved"`), p_mov)

	// 6. Resized (> 35% size change & > 0.015 abs)
	m.nodes[0].bounds = {0.10, 0.20, 0.14, 0.06}
	_, _ = tg_dispatch(&ctx, "cua_observe", `{"surface":"mock:guard","mode":"tree"}`)
	// Keep center identical while doubling width: center = 0.17 -> x = 0.03, w = 0.28
	m.nodes[0].bounds = {0.03, 0.20, 0.28, 0.06}
	p_res, _ := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:guard","fast_path":"guard","actions":[{"op":"click","ref":"@1"}]}`)
	testing.expect_value(t, m.action_cnt, 2)
	testing.expect(t, strings.contains(p_res, `"target_changed":true`), p_res)
	testing.expect(t, strings.contains(p_res, `"reason":"resized"`), p_res)

	// 7. Gone (element removed since snapshot)
	m.nodes[0].bounds = {0.10, 0.20, 0.14, 0.06}
	_, _ = tg_dispatch(&ctx, "cua_observe", `{"surface":"mock:guard","mode":"tree"}`)
	m.nodes[0].native_id = 999 // Old native_id 101 is gone
	p_gone, _ := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:guard","fast_path":"guard","actions":[{"op":"click","ref":"@1"}]}`)
	testing.expect_value(t, m.action_cnt, 2)
	testing.expect(t, strings.contains(p_gone, `"target_changed":true`), p_gone)
	testing.expect(t, strings.contains(p_gone, `"reason":"gone"`), p_gone)

	// 8. Hit-test occlusion & window mismatch via AX probe override
	m.nodes[0].native_id = 101
	_, _ = tg_dispatch(&ctx, "cua_observe", `{"surface":"mock:guard","mode":"tree"}`)
	prev_ax := target_guard_set_ax_override(proc(pid: i32, wid: u32, nid: u64, fp: ^Target_Fingerprint, mt, rt: f32, out: ^Cua_Ax_Verify_Result) -> i32 {
		_ = pid; _ = wid; _ = nid; _ = fp; _ = mt; _ = rt
		out.status = CUA_GUARD_HIT_TEST_MISMATCH
		msg := "occluded by AXSheet modal"
		copy(out.detail[:len(msg)], msg)
		return out.status
	})
	p_hit, _ := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:guard","fast_path":"guard","actions":[{"op":"click","ref":"@1"}]}`)
	target_guard_set_ax_override(prev_ax)
	testing.expect_value(t, m.action_cnt, 2)
	testing.expect(t, strings.contains(p_hit, `"target_changed":true`), p_hit)
	testing.expect(t, strings.contains(p_hit, `"reason":"hit_test_mismatch"`), p_hit)
}

@(test)
test_target_guard_micro_crop_pixel_changed_pure_shift_and_settle_retry :: proc(t: ^testing.T) {
	// Pure evaluator tests: clean match, pure shift, and pixel mutation.
	ref_luma: [256]u8
	tg_fill_checker_luma(ref_luma[:], 0, 0, false)
	ref_dh := target_guard_micro_crop_dhash(ref_luma[:])

	// 1. Clean match
	same_luma := ref_luma
	chk_ok := target_guard_eval_micro_crop(ref_luma[:], ref_dh, same_luma[:], ref_dh, 0.5, 0.5, 0.05, 0.05)
	testing.expect(t, chk_ok.passed, "identical micro-crop must pass")
	testing.expect_value(t, chk_ok.reason, Target_Guard_Reason.None)

	// 2. Pure shift (+2, 0 cells) -> must classify as .Moved with shift [2, 0]
	shifted_luma: [256]u8
	tg_fill_checker_luma(shifted_luma[:], 2, 0, false)
	shifted_dh := target_guard_micro_crop_dhash(shifted_luma[:])
	chk_shift := target_guard_eval_micro_crop(ref_luma[:], ref_dh, shifted_luma[:], shifted_dh, 0.5, 0.5, 0.05, 0.05)
	testing.expect(t, !chk_shift.passed, "shifted micro-crop must fail")
	testing.expect_value(t, chk_shift.reason, Target_Guard_Reason.Moved)
	testing.expect(t, chk_shift.has_shift, "pure-shift flag must be set")
	testing.expect_value(t, chk_shift.shift_dx, 2)
	testing.expect_value(t, chk_shift.shift_dy, 0)

	// 3. Pixel content changed (inverted / different widget) -> .Pixel_Changed
	mut_luma: [256]u8
	tg_fill_checker_luma(mut_luma[:], 0, 0, true)
	mut_dh := target_guard_micro_crop_dhash(mut_luma[:])
	chk_mut := target_guard_eval_micro_crop(ref_luma[:], ref_dh, mut_luma[:], mut_dh, 0.5, 0.5, 0.05, 0.05)
	testing.expect(t, !chk_mut.passed, "mutated pixels must fail")
	testing.expect_value(t, chk_mut.reason, Target_Guard_Reason.Pixel_Changed)

	// 4. End-to-end OCR / Canvas target with animation-settle retry AND refusal on sustained mutation.
	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	sm: Session_Manager
	session_manager_init(&sm, enable_overlay = false)
	defer session_manager_destroy(&sm)

	ocr_nodes := []Ui_Node{
		{native_id = 0, role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.40, 0.50, 0.12, 0.06}, label = "Follow"},
	}
	registry_add_mock(&reg, "mock:ocr_canvas", .Mock_Surface, "Mirror", "iPhone", ocr_nodes)
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	@(static) g_crop_phase: int = 0
	g_crop_phase = 0
	prev_delay := target_guard_set_settle_delay_ms(0)
	defer target_guard_set_settle_delay_ms(prev_delay)

	prev_crop := target_guard_set_crop_override(proc(wid: u32, nx, ny: f32, crop_px: i32, out: ^Cua_Micro_Crop) -> bool {
		_ = wid; _ = crop_px
		out^ = {}
		out.valid = true
		out.norm_x = nx
		out.norm_y = ny
		out.crop_w_norm = 0.05
		out.crop_h_norm = 0.05
		switch g_crop_phase {
		case 0: // Read-time snapshot capture
			tg_fill_checker_luma(out.luma[:], 0, 0, false)
		case 1: // Act-time attempt 1: transient animation frame (inverted), attempt 2 settles back!
			tg_fill_checker_luma(out.luma[:], 0, 0, true)
			g_crop_phase = 2
		case 2: // Settled frame matches read-time crop
			tg_fill_checker_luma(out.luma[:], 0, 0, false)
		case 3: // Sustained pixel mutation across both initial and settle retry
			tg_fill_checker_luma(out.luma[:], 0, 0, true)
		}
		out.dhash = target_guard_micro_crop_dhash(out.luma[:])
		return true
	})
	defer target_guard_set_crop_override(prev_crop)

	// Observe seeds read-time micro-crop (phase 0)
	_, oerr := tg_dispatch(&ctx, "cua_observe", `{"surface":"mock:ocr_canvas","mode":"tree"}`)
	testing.expect(t, !oerr)
	m := registry_find_mock(&reg, "mock:ocr_canvas")

	// Phase 1 -> 2: animation-settle retry recovers cleanly and executes click!
	g_crop_phase = 1
	p_settle, e_settle := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:ocr_canvas","fast_path":"guard","actions":[{"op":"click","ref":"@1"}]}`)
	testing.expect(t, !e_settle, p_settle)
	testing.expect_value(t, m.action_cnt, 1)
	testing.expect(t, strings.contains(p_settle, `"passed":true`), p_settle)
	testing.expect(t, strings.contains(p_settle, `"settled_retry":true`), p_settle)

	// Phase 3: sustained pixel change refuses cleanly BEFORE click!
	g_crop_phase = 3
	p_pix, e_pix := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:ocr_canvas","fast_path":"guard","actions":[{"op":"click","ref":"@1"}]}`)
	testing.expect(t, !e_pix, p_pix)
	testing.expect_value(t, m.action_cnt, 1) // Click blocked!
	testing.expect(t, strings.contains(p_pix, `"target_changed":true`), p_pix)
	testing.expect(t, strings.contains(p_pix, `"reason":"pixel_changed"`), p_pix)
	testing.expect(t, strings.contains(p_pix, `"method":"micro_crop"`), p_pix)
}

@(test)
test_target_guard_default_off_mode_is_backwards_compatible :: proc(t: ^testing.T) {
	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	sm: Session_Manager
	session_manager_init(&sm, enable_overlay = false)
	defer session_manager_destroy(&sm)

	nodes := []Ui_Node{
		{native_id = 55, role = .Button, flags = {.Focusable, .Enabled}, bounds = {0.2, 0.2, 0.1, 0.05}, label = "Submit"},
	}
	registry_add_mock(&reg, "mock:off", .Mock_Surface, "Form", "App", nodes)
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	_, _ = tg_dispatch(&ctx, "cua_observe", `{"surface":"mock:off","mode":"tree"}`)
	m := registry_find_mock(&reg, "mock:off")
	delete(m.nodes[0].label)
	m.nodes[0].label = strings.clone("Cancel")

	// Default fast_path ("off") must NOT emit guard fields or refuse.
	p, is_err := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:off","actions":[{"op":"click","ref":"@1"}]}`)
	testing.expect(t, !is_err, p)
	testing.expect_value(t, m.action_cnt, 1)
	testing.expect(t, !strings.contains(p, `"fast_path"`), p)
	testing.expect(t, !strings.contains(p, `"target_changed"`), p)
}

@(test)
test_target_guard_coord_crop_window_mismatch_and_fill_select_refusal :: proc(t: ^testing.T) {
	// 1. Verify MCP tools/list exposes fast_path enum on cua_act
	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	sm: Session_Manager
	session_manager_init(&sm, enable_overlay = false)
	defer session_manager_destroy(&sm)

	nodes := []Ui_Node{
		{native_id = 201, role = .Text_Field, flags = {.Focusable, .Enabled, .Editable}, bounds = {0.10, 0.25, 0.35, 0.06}, label = "Amount", value = "100"},
		{native_id = 202, role = .Select, flags = {.Focusable, .Enabled}, bounds = {0.10, 0.40, 0.25, 0.06}, label = "Currency", value = "USD"},
	}
	registry_add_mock(&reg, "mock:form", .Mock_Surface, "Transfer", "Bank", nodes)
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	schema, has_resp := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, context.temp_allocator)
	testing.expect(t, has_resp)
	_, jerr := json.parse(transmute([]u8)schema, allocator = context.temp_allocator)
	testing.expect(t, jerr == .None, "tools/list must be valid JSON")
	testing.expect(t, strings.contains(schema, `"fast_path":{"type":"string","enum":["off","shadow","guard"]`), "cua_act schema must expose fast_path")

	_, oerr := tg_dispatch(&ctx, "cua_observe", `{"surface":"mock:form","mode":"tree"}`)
	testing.expect(t, !oerr)
	m := registry_find_mock(&reg, "mock:form")

	// 2. Fill refusal on relabelled input ("Amount" -> "Recipient"): value MUST stay "100"!
	delete(m.nodes[0].label)
	m.nodes[0].label = strings.clone("Recipient")
	p_fill, _ := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:form","fast_path":"guard","actions":[{"op":"fill","ref":"@1","text":"99999"}]}`)
	testing.expect_value(t, m.nodes[0].value, "100")
	testing.expect_value(t, m.action_cnt, 0)
	testing.expect(t, strings.contains(p_fill, `"target_changed":true`), p_fill)
	testing.expect(t, strings.contains(p_fill, `"reason":"relabelled"`), p_fill)

	// 3. Select refusal on window_mismatch
	prev_ax := target_guard_set_ax_override(proc(pid: i32, wid: u32, nid: u64, fp: ^Target_Fingerprint, mt, rt: f32, out: ^Cua_Ax_Verify_Result) -> i32 {
		_ = pid; _ = wid; _ = nid; _ = fp; _ = mt; _ = rt
		out.status = CUA_GUARD_WINDOW_MISMATCH
		msg := "element belongs to window 99 (expected 42)"
		copy(out.detail[:len(msg)], msg)
		return out.status
	})
	p_sel, _ := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:form","fast_path":"guard","actions":[{"op":"select","ref":"@2","text":"EUR"}]}`)
	target_guard_set_ax_override(prev_ax)
	testing.expect_value(t, m.action_cnt, 0)
	testing.expect(t, strings.contains(p_sel, `"target_changed":true`), p_sel)
	testing.expect(t, strings.contains(p_sel, `"reason":"window_mismatch"`), p_sel)

	// 4. Raw coordinate target micro-crop seeding + drift refusal
	@(static) g_raw_mut: bool = false
	g_raw_mut = false
	prev_delay := target_guard_set_settle_delay_ms(0)
	defer target_guard_set_settle_delay_ms(prev_delay)
	prev_crop := target_guard_set_crop_override(proc(wid: u32, nx, ny: f32, crop_px: i32, out: ^Cua_Micro_Crop) -> bool {
		_ = wid; _ = crop_px
		out^ = {}
		out.valid = true
		out.norm_x = nx
		out.norm_y = ny
		out.crop_w_norm = 0.05
		out.crop_h_norm = 0.05
		tg_fill_checker_luma(out.luma[:], 0, 0, g_raw_mut)
		out.dhash = target_guard_micro_crop_dhash(out.luma[:])
		return true
	})
	defer target_guard_set_crop_override(prev_crop)

	// First raw coordinate click seeds coord-crop cache and executes
	p_c1, e_c1 := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:form","fast_path":"guard","actions":[{"op":"click","x":0.75,"y":0.75}]}`)
	testing.expect(t, !e_c1, p_c1)
	testing.expect_value(t, m.action_cnt, 1)

	// Second raw coordinate click after pixels changed -> refused BEFORE clicking!
	g_raw_mut = true
	p_c2, e_c2 := tg_dispatch(&ctx, "cua_act", `{"surface":"mock:form","fast_path":"guard","actions":[{"op":"click","x":0.75,"y":0.75}]}`)
	testing.expect(t, !e_c2, p_c2)
	testing.expect_value(t, m.action_cnt, 1)
	testing.expect(t, strings.contains(p_c2, `"target_changed":true`), p_c2)
	testing.expect(t, strings.contains(p_c2, `"reason":"pixel_changed"`), p_c2)
}
