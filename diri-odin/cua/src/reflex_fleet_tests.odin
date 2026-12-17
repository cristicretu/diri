package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

@(private = "file")
rf_test_call :: proc(ctx: ^Mcp_Context, tool: string, raw_args: string) -> (payload: string, is_err: bool) {
	val, perr := json.parse(transmute([]u8)raw_args, allocator = context.temp_allocator)
	if perr != .None do return "bad test json", true
	return mcp_dispatch_tool(ctx, tool, val.(json.Object), context.temp_allocator)
}

@(test)
test_reflex_ipc_state_and_verified_act_json_parsing :: proc(t: ^testing.T) {
	// 1. state_learn response parsing
	learned, cnt, lok := reflex_parse_state_learn_resp(`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"learned":true,"samples":4}}`)
	testing.expect(t, lok && learned && cnt == 4, "valid state_learn response must parse")

	_, _, lok_err := reflex_parse_state_learn_resp(`{"jsonrpc":"2.0","id":1,"result":{"ok":false,"error":"window closed"}}`)
	testing.expect(t, !lok_err, "ok:false state_learn response must fail cleanly")

	_, _, lok_bad := reflex_parse_state_learn_resp(`not json`)
	testing.expect(t, !lok_bad, "malformed JSON must fail cleanly")

	// 2. state_classify: normal matched state
	st1, sim1, stuck1, ood1, ok1 := reflex_parse_state_classify_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"state":"dm_thread","similarity":0.94,"is_stuck":false,"is_ood":false}}`,
		"dm_thread",
		context.temp_allocator,
	)
	testing.expect(t, ok1 && st1 == "dm_thread" && sim1 > 0.93 && !stuck1 && !ood1, "normal matched state_classify")

	// 3. state_classify: explicit is_stuck (cos > 0.98)
	st2, sim2, stuck2, ood2, ok2 := reflex_parse_state_classify_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"state":"profile_page","similarity":0.992,"is_stuck":true,"is_ood":false}}`,
		"dm_thread",
		context.temp_allocator,
	)
	testing.expect(t, ok2 && st2 == "profile_page" && sim2 > 0.98 && stuck2 && !ood2, "explicit is_stuck must be honored")

	// 4. state_classify: implicit is_stuck via prev_similarity > 0.98 when is_stuck omitted
	_, _, stuck3, ood3, ok3 := reflex_parse_state_classify_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"state":"profile_page","similarity":0.91,"prev_similarity":0.989}}`,
		"profile_page",
		context.temp_allocator,
	)
	testing.expect(t, ok3 && stuck3 && !ood3, "prev_similarity > 0.98 must infer is_stuck")

	// 5. state_classify: explicit is_ood (CAPTCHA / popup / DMs locked)
	st4, sim4, stuck4, ood4, ok4 := reflex_parse_state_classify_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"state":"captcha_gate","similarity":0.31,"is_stuck":false,"is_ood":true}}`,
		"dm_thread",
		context.temp_allocator,
	)
	testing.expect(t, ok4 && st4 == "captcha_gate" && sim4 < 0.4 && !stuck4 && ood4, "explicit is_ood must be honored")

	// 6. state_classify: implicit OOD when state is "ood" or mismatched low similarity
	_, _, _, ood5, ok5 := reflex_parse_state_classify_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"state":"dms_disabled_modal","similarity":0.42}}`,
		"dm_thread",
		context.temp_allocator,
	)
	testing.expect(t, ok5 && ood5, "mismatched low-sim state must infer is_ood")

	_, _, _, _, ok_bad := reflex_parse_state_classify_resp(`{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}`, "", context.temp_allocator)
	testing.expect(t, !ok_bad, "JSON-RPC error must return ok=false")

	// 7. state_diff response parsing (both `similarity` and Reflex 0.5 `cosine_similarity`)
	dsim, dok := reflex_parse_state_diff_resp(`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"similarity":0.994}}`)
	testing.expect(t, dok && dsim > 0.99, "state_diff similarity must parse")

	dsim2, dok2 := reflex_parse_state_diff_resp(`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"cosine_similarity":0.987,"is_stuck":true}}`)
	testing.expect(t, dok2 && dsim2 > 0.985, "state_diff cosine_similarity must parse")

	_, dok_err := reflex_parse_state_diff_resp(`{"jsonrpc":"2.0","id":1,"result":{"ok":false}}`)
	testing.expect(t, !dok_err, "state_diff ok:false must return false")

	// 8. verified_act response parsing (verified + OOD/rewound + Reflex 0.5 post_state/cosine_similarity)
	va1, va1_ok := reflex_parse_verified_act_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"executed":true,"verified":true,"retried":true,"rewound":false,"is_stuck":false,"is_ood":false,"post_state":"dm_sent","cosine_similarity":0.96}}`,
		context.temp_allocator,
	)
	testing.expect(t, va1_ok && va1.ok && va1.executed && va1.verified && va1.retried && !va1.is_ood && va1.state == "dm_sent" && va1.similarity > 0.95)

	va2, va2_ok := reflex_parse_verified_act_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":false,"executed":true,"verified":false,"rewound":true,"is_ood":true,"state":"popup_blocked","similarity":0.28,"error":"unexpected modal"}}`,
		context.temp_allocator,
	)
	testing.expect(t, va2_ok && !va2.ok && va2.is_ood && va2.rewound && va2.state == "popup_blocked" && va2.error_msg == "unexpected modal")

	// 9. Graceful no-op fallback when Reflex socket is absent
	old_sock := os.get_env("DIRI_REFLEX_SOCKET", context.temp_allocator)
	old_bin := os.get_env("DIRI_REFLEX_BIN", context.temp_allocator)
	os.set_env("DIRI_REFLEX_SOCKET", "/tmp/diri-reflex-nonexistent-fleet-test.sock")
	os.set_env("DIRI_REFLEX_BIN", "/tmp/diri-reflex-nonexistent-fleet-bin")
	defer {
		if len(old_sock) > 0 { os.set_env("DIRI_REFLEX_SOCKET", old_sock) } else { os.unset_env("DIRI_REFLEX_SOCKET") }
		if len(old_bin) > 0 { os.set_env("DIRI_REFLEX_BIN", old_bin) } else { os.unset_env("DIRI_REFLEX_BIN") }
	}

	testing.expect(t, !reflex_sidecar_state_learn(101, 202, "com.apple.dt.Devices", "profile_page", "search_list", "click"))
	_, _, _, _, cls_off := reflex_sidecar_state_classify(101, 202, "com.apple.dt.Devices", "dm_thread")
	testing.expect(t, !cls_off)
	_, diff_off := reflex_sidecar_state_diff(101, 202, "com.apple.dt.Devices", "step_0_click")
	testing.expect(t, !diff_off)
	_, va_off := reflex_sidecar_verified_act(101, 202, "com.apple.dt.Devices", `{"op":"click","name":"Message"}`, "dm_thread", true, "cp0")
	testing.expect(t, !va_off)
}

@(test)
test_verify_state_auto_rewind_parsing_and_skill_validation :: proc(t: ^testing.T) {
	// 1. Action parsing via mcp_parse_actions_array
	raw := `[` +
		`{"op":"click","name":"Message","verify_state":"dm_thread","auto_rewind":true,"state_name":"dm_open"},` +
		`{"op":"fill","name":"Composer","text":"Hey!","verify_state":"draft_ready"},` +
		`{"op":"click","name":"Send","state_name":"dm_sent"},` +
		`{"op":"wait","text":"Delivered","verify_state":"dm_delivered","auto_rewind":false}` +
	`]`
	v, perr := json.parse_string(raw, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	acts := mcp_parse_actions_array(v.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 4)

	v0 := action_verify_opts(acts[0])
	testing.expect_value(t, v0.verify_state, "dm_thread")
	testing.expect_value(t, v0.auto_rewind, true)
	testing.expect_value(t, v0.state_name, "dm_open")

	v1 := action_verify_opts(acts[1])
	testing.expect_value(t, v1.verify_state, "draft_ready")
	testing.expect_value(t, v1.auto_rewind, false)
	testing.expect_value(t, v1.state_name, "")

	v2 := action_verify_opts(acts[2])
	testing.expect_value(t, v2.verify_state, "")
	testing.expect_value(t, v2.state_name, "dm_sent")

	v3 := action_verify_opts(acts[3])
	testing.expect_value(t, v3.verify_state, "dm_delivered")
	testing.expect_value(t, v3.auto_rewind, false)

	// 2. Skill validation: valid verify_state / auto_rewind / state_name pass compilation
	ok_steps_v, _ := json.parse_string(
		`[{"op":"click","name":"Message","verify_state":"dm_thread","auto_rewind":true,"state_name":"dm_open"},{"op":"fill","name":"Composer","text":"{msg}","state_name":"dm_draft"}]`,
		allocator = context.temp_allocator,
	)
	params := [1]Skill_Param{{name = "msg", kind = .String, description = "DM text"}}
	_, cerr_ok := skills_compile_draft(params[:], ok_steps_v.(json.Array), nil, nil, context.temp_allocator)
	testing.expect_value(t, cerr_ok, "")

	// 3. Skill validation: invalid types rejected with actionable errors
	bad_vs_v, _ := json.parse_string(`[{"op":"click","name":"Send","verify_state":""}]`, allocator = context.temp_allocator)
	_, cerr_vs := skills_compile_draft(nil, bad_vs_v.(json.Array), nil, nil, context.temp_allocator)
	testing.expect(t, strings.contains(cerr_vs, "verify_state"), cerr_vs)

	bad_ar_v, _ := json.parse_string(`[{"op":"click","name":"Send","auto_rewind":"yes"}]`, allocator = context.temp_allocator)
	_, cerr_ar := skills_compile_draft(nil, bad_ar_v.(json.Array), nil, nil, context.temp_allocator)
	testing.expect(t, strings.contains(cerr_ar, "auto_rewind"), cerr_ar)

	bad_sn_v, _ := json.parse_string(`[{"op":"click","name":"Send","state_name":123}]`, allocator = context.temp_allocator)
	_, cerr_sn := skills_compile_draft(nil, bad_sn_v.(json.Array), nil, nil, context.temp_allocator)
	testing.expect(t, strings.contains(cerr_sn, "state_name"), cerr_sn)

	// 4. End-to-end save + run with verify_state / auto_rewind / state_name on mock surface
	root := fmt.tprintf("%s/diri-cua-rf-skill-test-%d", cua_tmp_dir(), os.get_pid())
	skills_rm_rf(root)
	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	skills_init(&eng, root)
	ctx := Mcp_Context{reg = &reg, sm = &sm, skills = &eng}
	defer {
		delete(ctx.last_surface)
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
		skills_rm_rf(root)
	}

	nodes := [2]Ui_Node{
		{role = .Button, label = "Message", bounds = {0.2, 0.3, 0.3, 0.05}, flags = {.Enabled}, native_id = 1},
		{role = .Text_Field, label = "Composer", bounds = {0.1, 0.85, 0.7, 0.05}, flags = {.Enabled, .Editable}, native_id = 2},
	}
	registry_add_mock(&reg, "mock:dm_verify", .Mock_Surface, "Device Hub", "com.apple.dt.Devices", nodes[:])

	save_req := `{"action":"save","verify":"full","example_args":{"msg":"Hello"},"skill":{` +
		`"name":"verified_dm_flow",` +
		`"goal":"Open DM and draft message with state verification",` +
		`"app":{"bundle_id":"com.apple.dt.Devices","name":"Device Hub"},` +
		`"params":[{"name":"msg","type":"string","description":"Message text"}],` +
		`"steps":[` +
			`{"op":"click","name":"Message","verify_state":"dm_thread","auto_rewind":true,"state_name":"dm_open"},` +
			`{"op":"fill","name":"Composer","text":"{msg}","state_name":"dm_draft"}` +
		`]` +
	`}}`
	sp, serr := rf_test_call(&ctx, "cua_skills", save_req)
	testing.expect(t, !serr, sp)
	testing.expect(t, strings.contains(sp, `"saved":true`), sp)
	testing.expect(t, strings.contains(sp, `"status":"verified"`), sp)

	rp, rerr := rf_test_call(&ctx, "cua_skills", `{"action":"run","app":"com.apple.dt.Devices","skill":"verified_dm_flow","args":{"msg":"Hi there"}}`)
	testing.expect(t, !rerr, rp)
	testing.expect(t, strings.contains(rp, `"ok":true`), rp)

	// Scripted cua_act with verify_state + auto_rewind also runs cleanly when Reflex is off.
	ap, aerr := rf_test_call(&ctx, "cua_act", `{"surface":"mock:dm_verify","actions":[{"op":"click","name":"missing_modal","optional":true},{"op":"click","name":"Message","verify_state":"dm_thread","auto_rewind":true}]}`)
	testing.expect(t, !aerr, ap)
	testing.expect(t, strings.contains(ap, `"ok":true`), ap)
}

@(private = "file")
Fleet_Cache_Worker :: struct {
	slot:        int,
	wid:         u32,
	vw, vh:      f32,
	cx, cy:      f32,
	cw, ch:      f32,
	chrome_lbl:  string,
	mismatches:  int,
	barrier:     ^sync.Barrier,
}

@(test)
test_concurrent_multi_window_mirror_layout_cache_isolation :: proc(t: ^testing.T) {
	testing.expect(t, MIRROR_LAYOUT_CACHE_CAP >= 8, "layout cache must support at least 8 concurrent mirror windows")
	mirror_layout_cache_clear()
	defer mirror_layout_cache_clear()

	NUM_MIRRORS :: 8
	bar: sync.Barrier
	sync.barrier_init(&bar, NUM_MIRRORS)

	workers: [NUM_MIRRORS]Fleet_Cache_Worker
	threads: [NUM_MIRRORS]^thread.Thread
	for i in 0 ..< NUM_MIRRORS {
		workers[i] = Fleet_Cache_Worker{
			slot       = i,
			wid        = u32(2001 + i),
			vw         = f32(800 + i * 25),
			vh         = f32(900 + i * 15),
			cx         = f32(0.10 + f32(i) * 0.03),
			cy         = f32(0.05 + f32(i) * 0.01),
			cw         = f32(0.72 - f32(i) * 0.02),
			ch         = f32(0.86 - f32(i) * 0.01),
			chrome_lbl = fmt.aprintf("Home-%d", i),
			barrier    = &bar,
		}
	}
	defer {
		for i in 0 ..< NUM_MIRRORS {
			delete(workers[i].chrome_lbl)
		}
	}

	worker_fn :: proc(w: ^Fleet_Cache_Worker) {
		sync.barrier_wait(w.barrier)
		chrome := [1]Ui_Node{{
			role      = .Button,
			label     = w.chrome_lbl,
			bounds    = {0.01, 0.95, 0.08, 0.04},
			native_id = u64(w.wid),
		}}
		for iter in 0 ..< 80 {
			mirror_layout_cache_put(w.wid, w.vw, w.vh, w.cx, w.cy, w.cw, w.ch, chrome[:])
			gx, gy, gw, gh, gch, ok := mirror_layout_cache_get(w.wid, w.vw, w.vh, true, context.temp_allocator)
			if !ok ||
			   abs(gx - w.cx) > 0.0001 || abs(gy - w.cy) > 0.0001 ||
			   abs(gw - w.cw) > 0.0001 || abs(gh - w.ch) > 0.0001 ||
			   len(gch) != 1 || gch[0].label != w.chrome_lbl || gch[0].native_id != u64(w.wid) {
				w.mismatches += 1
			}
			// Size-mismatch lookup must cleanly miss rather than return another window's layout.
			if _, _, _, _, _, bad_ok := mirror_layout_cache_get(w.wid, w.vw + 50, w.vh, false, context.temp_allocator); bad_ok {
				w.mismatches += 1
			}
			if iter % 10 == 9 {
				free_all(context.temp_allocator)
			}
		}
		free_all(context.temp_allocator)
	}

	for i in 0 ..< NUM_MIRRORS {
		threads[i] = thread.create_and_start_with_poly_data(&workers[i], worker_fn, context)
	}
	for i in 0 ..< NUM_MIRRORS {
		thread.join(threads[i])
		thread.destroy(threads[i])
		testing.expect_value(t, workers[i].mismatches, 0)
	}

	// Verify all 8 windows remain independently resident after parallel stress, and invalidating
	// one window_id leaves the other 7 untouched.
	mirror_layout_cache_invalidate(workers[3].wid)
	_, _, _, _, _, inv_ok := mirror_layout_cache_get(workers[3].wid, workers[3].vw, workers[3].vh, false, context.temp_allocator)
	testing.expect(t, !inv_ok, "invalidated window must miss cache")

	for i in 0 ..< NUM_MIRRORS {
		if i == 3 do continue
		gx, gy, gw, gh, gch, ok := mirror_layout_cache_get(workers[i].wid, workers[i].vw, workers[i].vh, true, context.temp_allocator)
		testing.expect(t, ok && abs(gx - workers[i].cx) < 0.0001 && abs(gy - workers[i].cy) < 0.0001 && abs(gw - workers[i].cw) < 0.0001 && abs(gh - workers[i].ch) < 0.0001)
		testing.expect(t, len(gch) == 1 && gch[0].label == workers[i].chrome_lbl)
	}
}

@(test)
test_reflex_graph_dump_and_canvas_inspect_parsers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. reflex_parse_graph_dump_nodes extracts both OCR text and Metal Sobel UI controls
	gd_resp := `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"nodes":[` +
		`{"kind":"text","label":"Bucharest 9°","x":0.08,"y":0.12,"w":0.22,"h":0.06},` +
		`{"kind":"text","label":"Partly Cloudy","x":0.08,"y":0.20,"w":0.24,"h":0.04},` +
		`{"kind":"control","subtype":"input","label":"Search","x":0.04,"y":0.03,"w":0.20,"h":0.04},` +
		`{"kind":"control","subtype":"button","label":"","x":0.90,"y":0.03,"w":0.05,"h":0.04}` +
	`]}}`
	nodes, gok := reflex_parse_graph_dump_nodes(gd_resp, 16, context.temp_allocator)
	testing.expect(t, gok, "graph_dump parser must succeed")
	testing.expect_value(t, len(nodes), 4)
	testing.expect_value(t, nodes[0].label, "Bucharest 9°")
	testing.expect(t, .Ocr_Derived in nodes[0].flags)
	testing.expect_value(t, nodes[2].role, Node_Role.Text_Field)
	testing.expect_value(t, nodes[2].label, "Search")
	testing.expect_value(t, nodes[3].role, Node_Role.Button)
	testing.expect_value(t, nodes[3].label, "button")

	// 2. reflex_parse_canvas_inspect_resp supports both array and object free_rect formats
	ci_arr := `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"free_rect":[0.15,0.20,0.65,0.55],"zoom_pct":100.0,"occupied_count":3}}`
	r1 := reflex_parse_canvas_inspect_resp(ci_arr)
	testing.expect(t, r1.ok)
	testing.expect(t, abs(r1.free_rect.x - 0.15) < 0.001 && abs(r1.free_rect.w - 0.65) < 0.001)
	testing.expect(t, abs(r1.zoom_pct - 100.0) < 0.01)
	testing.expect_value(t, r1.occupied_count, 3)

	ci_obj := `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"free_rect":{"x":0.25,"y":0.30,"w":0.50,"h":0.40},"zoom_pct":125.5,"occupied_count":7}}`
	r2 := reflex_parse_canvas_inspect_resp(ci_obj)
	testing.expect(t, r2.ok)
	testing.expect(t, abs(r2.free_rect.y - 0.30) < 0.001 && abs(r2.free_rect.h - 0.40) < 0.001)
	testing.expect(t, abs(r2.zoom_pct - 125.5) < 0.01)
	testing.expect_value(t, r2.occupied_count, 7)

	ci_err := `{"jsonrpc":"2.0","id":1,"result":{"ok":false,"error":"window not found"}}`
	r3 := reflex_parse_canvas_inspect_resp(ci_err)
	testing.expect(t, !r3.ok)

	// 3. When Reflex socket is unreachable, canvas_inspect returns {ok=false} gracefully
	old_sock := os.get_env("DIRI_REFLEX_SOCKET", context.temp_allocator)
	os.set_env("DIRI_REFLEX_SOCKET", "/tmp/diri-cua-no-reflex-canvas-test.sock")
	defer {
		if len(old_sock) > 0 { os.set_env("DIRI_REFLEX_SOCKET", old_sock) } else { os.unset_env("DIRI_REFLEX_SOCKET") }
	}
	r_off := reflex_sidecar_canvas_inspect(999, 888)
	testing.expect(t, !r_off.ok)
}
