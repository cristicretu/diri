package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
v6_test_call :: proc(ctx: ^Mcp_Context, tool: string, raw_args: string) -> (payload: string, is_err: bool) {
	val, perr := json.parse(transmute([]u8)raw_args, allocator = context.temp_allocator)
	if perr != .None do return "bad test json", true
	return mcp_dispatch_tool(ctx, tool, val.(json.Object), context.temp_allocator)
}

@(private = "file")
v6_test_setup :: proc(tag: string, reg: ^Surface_Registry, sm: ^Session_Manager, eng: ^Skill_Engine) -> (ctx: Mcp_Context, root: string) {
	root = fmt.tprintf("%s/diri-cua-v6-test-%s-%d", cua_tmp_dir(), tag, os.get_pid())
	skills_rm_rf(root)
	registry_init(reg, mock_only = true)
	session_manager_init(sm, enable_overlay = false)
	skills_init(eng, root)
	ctx = Mcp_Context{reg = reg, sm = sm, skills = eng}
	return
}

@(test)
test_v6_ocr_confusable_matching :: proc(t: ^testing.T) {
	// Direct folding behavior: 1/l/I/| -> 1, 0/O/o -> 0, rn -> m, strip stray spaces/punctuation.
	testing.expect_value(t, ocr_fold_confusables("lee_uhhh13", context.temp_allocator), "1ee_uhhh13")
	testing.expect_value(t, ocr_fold_confusables("lee_uhhhl3", context.temp_allocator), "1ee_uhhh13")
	testing.expect_value(t, ocr_fold_confusables("lee_uhhhI3", context.temp_allocator), "1ee_uhhh13")
	testing.expect_value(t, ocr_fold_confusables("lee_uhhh|3", context.temp_allocator), "1ee_uhhh13")
	testing.expect_value(t, ocr_fold_confusables("lee _ uhhhl3 .", context.temp_allocator), "1ee_uhhh13")
	testing.expect_value(t, ocr_fold_confusables("keO_music", context.temp_allocator), "ke0_music")
	testing.expect_value(t, ocr_fold_confusables("ke0_rnusic", context.temp_allocator), "ke0_music")

	// Fast OCR misread handle on `.Ocr_Derived` node must match exact query cleanly at 0ms cost.
	snap: Ui_Snapshot
	nodes := [?]Ui_Node{
		{ref = 1, role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.1, 0.20, 0.4, 0.04}, label = "lee_uhhhl3"},
		{ref = 2, role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.1, 0.30, 0.4, 0.04}, label = "ke0_rnusic"},
		{ref = 3, role = .Button, flags = {.Enabled},               bounds = {0.1, 0.40, 0.4, 0.04}, label = "I00_ax_only"},
		{ref = 4, role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.1, 0.50, 0.4, 0.04}, label = "I00_ocr_node"},
	}
	snap.nodes = nodes[:]

	n1, ok1 := snapshot_find_semantic(&snap, "", "lee_uhhh13")
	testing.expect(t, ok1 && n1 != nil && n1.ref == 1, "OCR confusable 1/l must match lee_uhhhl3")

	n2, ok2 := snapshot_find_semantic(&snap, "", "keO_music")
	testing.expect(t, ok2 && n2 != nil && n2.ref == 2, "OCR confusable 0/O + rn/m must match ke0_rnusic")

	// OR alternatives with confusable fallback.
	n3, ok3 := snapshot_find_semantic(&snap, "", "missing_handle|lee_uhhh13")
	testing.expect(t, ok3 && n3 != nil && n3.ref == 1, "OR alternatives must apply OCR confusable pass")

	// Non-OCR AX node must NOT match via OCR confusable folding, while OCR node does.
	_, ok_ax := snapshot_find_semantic(&snap, "", "1OO_ax_only")
	testing.expect(t, !ok_ax, "non-OCR node must not match via OCR confusable pass")

	n_ocr, ok_ocr := snapshot_find_semantic(&snap, "", "1OO_ocr_node")
	testing.expect(t, ok_ocr && n_ocr != nil && n_ocr.ref == 4, "OCR node must match 1OO vs I00")

	// Helper used by wait(text) vs wait(not_text).
	alts := [?]string{"lee_uhhh13"}
	testing.expect(t, mirror_ui_nodes_match_any(nodes[:], alts[:], true), "wait(text) confusable match must hit")
	testing.expect(t, !mirror_ui_nodes_match_any(nodes[:], alts[:], false), "strict non-confusable match must not hit")

	// Live TikTok regression: ellipsis-stripped "Mensaje..." / "Mensaje…" MUST NOT match profile button "Mensajes",
	// and "Message..." MUST NOT match "Messages", while still matching "Mensaje…" / "Mensaje..." and "@lee_uhhhl3".
	profile_nodes := [?]Ui_Node{
		{ref = 10, role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.5, 0.30, 0.3, 0.04}, label = "Mensajes"},
		{ref = 11, role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.5, 0.36, 0.3, 0.04}, label = "Messages"},
		{ref = 12, role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.1, 0.42, 0.5, 0.03}, label = "119.7 mil seguidores"},
	}
	dm_wait_alts := [?]string{"Mensaje…", "Mensaje...", "Message...", "Composer"}
	testing.expect(t, !mirror_ui_nodes_match_any(profile_nodes[:], dm_wait_alts[:], true), "Mensaje.../Mensaje… must not false-match Mensajes on profile screen")
	seguir_alts := [?]string{"Seguir", "Follow"}
	testing.expect(t, !mirror_ui_nodes_match_any(profile_nodes[:], seguir_alts[:], true), "Seguir must not false-match seguidores")

	chat_nodes := [?]Ui_Node{
		{ref = 20, role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.1, 0.88, 0.5, 0.04}, label = "Mensaje…"},
		{ref = 21, role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.1, 0.14, 0.4, 0.03}, label = "@lee_uhhhl3"},
	}
	msg_dots := [?]string{"Mensaje..."}
	testing.expect(t, mirror_ui_nodes_match_any(chat_nodes[:], msg_dots[:], true), "Mensaje... must still confusable-match Mensaje…")
	testing.expect(t, mirror_ui_nodes_match_any(chat_nodes[:], alts[:], true), "lee_uhhh13 must confusable-match @lee_uhhhl3")
}

@(test)
test_v6_empty_composer_detection :: proc(t: ^testing.T) {
	// Placeholder classifier checks.
	testing.expect(t, mirror_is_composer_placeholder(""))
	testing.expect(t, mirror_is_composer_placeholder("Mensaje..."))
	testing.expect(t, mirror_is_composer_placeholder("Mensaje…"))
	testing.expect(t, mirror_is_composer_placeholder("Message..."))
	testing.expect(t, mirror_is_composer_placeholder("Message…"))
	testing.expect(t, mirror_is_composer_placeholder("Add comment"))
	testing.expect(t, mirror_is_composer_placeholder("Escribe un mensaje"))
	testing.expect(t, mirror_is_composer_placeholder("Write a message..."))
	testing.expect(t, !mirror_is_composer_placeholder("Hey loved your video!"))
	testing.expect(t, !mirror_is_composer_placeholder("Mensaje sobre colaboración"))

	// Case 1: Empty Composer pill with only placeholder OCR text inside -> fast path allowed.
	empty_snap: Ui_Snapshot
	empty_nodes := [?]Ui_Node{
		{ref = 1, role = .Button,     flags = {.Enabled, .Ocr_Derived},            bounds = {0.20, 0.875, 0.22, 0.020}, label = "Mensaje…"},
		{ref = 2, role = .Text_Field, flags = {.Enabled, .Editable, .Ocr_Derived}, bounds = {0.15, 0.860, 0.65, 0.050}, label = "Composer"},
		{ref = 3, role = .Button,     flags = {.Enabled, .Ocr_Derived},            bounds = {0.20, 0.300, 0.40, 0.025}, label = "Previous message above"},
	}
	empty_snap.nodes = empty_nodes[:]
	testing.expect(t, mirror_composer_is_empty(&empty_snap, &empty_nodes[1]), "Composer with only placeholder must use fast path")
	testing.expect(t, mirror_composer_is_empty(&empty_snap, &empty_nodes[0]), "Placeholder node inside empty Composer must use fast path")

	// Case 2: Composer pill containing an existing unsent draft -> MUST keep Cmd+A + Backspace!
	draft_snap: Ui_Snapshot
	draft_nodes := [?]Ui_Node{
		{ref = 1, role = .Button,     flags = {.Enabled, .Ocr_Derived},            bounds = {0.20, 0.872, 0.45, 0.024}, label = "Hey! Loved your skincare video"},
		{ref = 2, role = .Text_Field, flags = {.Enabled, .Editable, .Ocr_Derived}, bounds = {0.15, 0.860, 0.65, 0.055}, label = "Composer"},
	}
	draft_snap.nodes = draft_nodes[:]
	testing.expect(t, !mirror_composer_is_empty(&draft_snap, &draft_nodes[1]), "Composer with draft text must NOT skip Cmd+A + Backspace")
	testing.expect(t, !mirror_composer_is_empty(&draft_snap, &draft_nodes[0]), "Direct draft node must NOT skip Cmd+A + Backspace")

	// Case 3: Nil target node (raw coords) -> conservative false.
	testing.expect(t, !mirror_composer_is_empty(&empty_snap, nil), "nil target must conservatively keep clear sequence")
}

@(test)
test_v6_scroll_to_direction_and_scroll_to_top :: proc(t: ^testing.T) {
	testing.expect_value(t, mirror_scroll_to_dy("down"), f32(420))
	testing.expect_value(t, mirror_scroll_to_dy(""), f32(420))
	testing.expect_value(t, mirror_scroll_to_dy("up"), f32(-420))
	testing.expect_value(t, mirror_scroll_to_dy("UP"), f32(-420))

	// Parse scroll_to (direction up/down) and scroll_to_top via mcp_parse_actions_array.
	v, err := json.parse_string(
		`[{"op":"scroll_to","name":"@alice","direction":"up","max_scrolls":8},{"op":"scroll_to","name":"@bob"},{"op":"scroll_to_top"}]`,
		allocator = context.temp_allocator,
	)
	testing.expect(t, err == .None)
	acts := mcp_parse_actions_array(v.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 3)

	st0, ok0 := acts[0].(Act_Scroll_To)
	testing.expect(t, ok0 && st0.name == "@alice" && st0.direction == "up" && st0.max_scrolls == 8)

	st1, ok1 := acts[1].(Act_Scroll_To)
	testing.expect(t, ok1 && st1.name == "@bob" && st1.direction == "down" && st1.max_scrolls == 5)

	_, ok2 := acts[2].(Act_Scroll_To_Top)
	testing.expect(t, ok2, "scroll_to_top must parse as Act_Scroll_To_Top")

	// Execute scroll then scroll_to_top on mock surface -> scroll_y resets to 0.
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, true)
	session_manager_init(&sm, false)
	defer {
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}
	nodes := [1]Ui_Node{{role = .Button, label = "Row 1", bounds = {0.1, 0.2, 0.3, 0.05}, flags = {.Enabled}, native_id = 1}}
	registry_add_mock(&reg, "mock:scrolltop", .Mock_Surface, "List", "app", nodes[:])

	s_acts := [2]Action{Act_Scroll{dy = 420}, Act_Scroll_To_Top{}}
	rep := session_act_batch(&reg, &sm, "mock:scrolltop", "agent-0", s_acts[:], false, context.temp_allocator)
	testing.expect_value(t, rep.error_msg, "")
	testing.expect_value(t, rep.executed, 2)
	m := registry_find_mock(&reg, "mock:scrolltop")
	testing.expect_value(t, m.scroll_y, f32(0))
}

@(test)
test_v6_wait_guards_and_click_expect_change :: proc(t: ^testing.T) {
	v, err := json.parse_string(
		`[{"op":"wait","text":"Usuarios","not_text":"Mensaje|Cargando","after_change":true},{"op":"wait","not_text":"Loading"},{"op":"click","name":"Seguir","expect_change":true}]`,
		allocator = context.temp_allocator,
	)
	testing.expect(t, err == .None)
	acts := mcp_parse_actions_array(v.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 3)

	w0, ok0 := acts[0].(Act_Wait_Idle)
	testing.expect(t, ok0 && w0.text == "Usuarios" && w0.not_text == "Mensaje|Cargando" && w0.after_change && w0.timeout_ms == 5000)

	w1, ok1 := acts[1].(Act_Wait_Idle)
	testing.expect(t, ok1 && w1.text == "" && w1.not_text == "Loading" && !w1.after_change && w1.timeout_ms == 5000)

	c2, ok2 := acts[2].(Act_Click)
	testing.expect(t, ok2 && c2.name == "Seguir" && c2.expect_change)

	// Runtime check on mock surface: wait(not_text) passes immediately when absent, fails cleanly when present.
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, true)
	session_manager_init(&sm, false)
	defer {
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}
	nodes := [2]Ui_Node{
		{role = .Static_Text, label = "Usuarios", bounds = {0.1, 0.1, 0.3, 0.04}, flags = {.Enabled}, native_id = 1},
		{role = .Static_Text, label = "SpinnerActive", bounds = {0.1, 0.2, 0.3, 0.04}, flags = {.Enabled}, native_id = 2},
	}
	registry_add_mock(&reg, "mock:waitguard", .Mock_Surface, "Search", "app", nodes[:])

	ok_acts := [1]Action{Act_Wait_Idle{timeout_ms = 200, text = "Usuarios", not_text = "Mensaje|Cargando"}}
	rep_ok := session_act_batch(&reg, &sm, "mock:waitguard", "agent-0", ok_acts[:], false, context.temp_allocator)
	testing.expect_value(t, rep_ok.error_msg, "")
	testing.expect_value(t, rep_ok.executed, 1)

	fail_acts := [1]Action{Act_Wait_Idle{timeout_ms = 100, not_text = "SpinnerActive"}}
	rep_fail := session_act_batch(&reg, &sm, "mock:waitguard", "agent-0", fail_acts[:], false, context.temp_allocator)
	testing.expect(t, strings.contains(rep_fail.error_msg, "remained visible"), rep_fail.error_msg)
}

@(test)
test_v6_harvest_list_dedup_and_skills :: proc(t: ^testing.T) {
	// 1. Parsing and max_pages clamping (default 5, clamped 1..15).
	v, err := json.parse_string(
		`[{"op":"harvest_list"},{"op":"harvest_list","max_pages":99,"direction":"up","stop_text":"Fin|End"},{"op":"harvest_list","max_pages":1}]`,
		allocator = context.temp_allocator,
	)
	testing.expect(t, err == .None)
	acts := mcp_parse_actions_array(v.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 3)

	h0, ok0 := acts[0].(Act_Harvest_List)
	testing.expect(t, ok0 && h0.max_pages == 5 && h0.direction == "down" && h0.stop_text == "")

	h1, ok1 := acts[1].(Act_Harvest_List)
	testing.expect(t, ok1 && h1.max_pages == 15 && h1.direction == "up" && h1.stop_text == "Fin|End")

	h2, ok2 := acts[2].(Act_Harvest_List)
	testing.expect(t, ok2 && h2.max_pages == 1)

	// 2. Row grouping, synthetic control stripping, and cross-page deduplication preserving order.
	page1 := [?]Ui_Node{
		{role = .Button,     flags = {.Enabled, .Ocr_Derived}, bounds = {0.10, 0.03, 0.12, 0.02}, label = "9:41"},
		{role = .Button,     flags = {.Enabled, .Ocr_Derived}, bounds = {0.08, 0.11, 0.08, 0.04}, label = "top-left icon"},
		{role = .Button,     flags = {.Enabled, .Ocr_Derived}, bounds = {0.15, 0.22, 0.30, 0.03}, label = "@alice_ugc"},
		{role = .Button,     flags = {.Enabled, .Ocr_Derived}, bounds = {0.75, 0.22, 0.15, 0.03}, label = "Seguir"},
		{role = .Button,     flags = {.Enabled, .Ocr_Derived}, bounds = {0.15, 0.34, 0.30, 0.03}, label = "@bob_tech"},
		{role = .Button,     flags = {.Enabled, .Ocr_Derived}, bounds = {0.75, 0.34, 0.15, 0.03}, label = "Seguir"},
		{role = .Text_Field, flags = {.Enabled, .Ocr_Derived}, bounds = {0.10, 0.88, 0.68, 0.05}, label = "Composer"},
		{role = .Button,     flags = {.Enabled, .Ocr_Derived}, bounds = {0.82, 0.88, 0.09, 0.05}, label = "Send"},
		{role = .Button,     flags = {.Enabled, .Ocr_Derived}, bounds = {0.45, 0.92, 0.09, 0.05}, label = "tab-bar icon 3"},
	}
	page2 := [?]Ui_Node{
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.15, 0.22, 0.30, 0.03}, label = "@bob_tech"},
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.75, 0.22, 0.15, 0.03}, label = "Seguir"},
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.15, 0.34, 0.30, 0.03}, label = "@carol_beauty"},
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.75, 0.34, 0.15, 0.03}, label = "Seguir"},
	}

	out := make([dynamic]string, 0, 8, context.temp_allocator)
	seen := make(map[string]bool, 16, context.temp_allocator)
	mirror_harvest_dedup_append(&out, &seen, mirror_harvest_extract_rows(page1[:], true, context.temp_allocator))
	mirror_harvest_dedup_append(&out, &seen, mirror_harvest_extract_rows(page2[:], true, context.temp_allocator))

	testing.expect_value(t, len(out), 3)
	testing.expect_value(t, out[0], "@alice_ugc | Seguir")
	testing.expect_value(t, out[1], "@bob_tech | Seguir")
	testing.expect_value(t, out[2], "@carol_beauty | Seguir")

	// 3. End-to-end cua_act (fast + scripted) + cua_skills with harvest_list & scroll_to_top.
	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	ctx, root := v6_test_setup("harvest_v6", &reg, &sm, &eng)
	defer {
		delete(ctx.last_surface)
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
		skills_rm_rf(root)
	}
	mock_nodes := [3]Ui_Node{
		{role = .Button, label = "@creator_one", bounds = {0.1, 0.20, 0.3, 0.03}, flags = {.Enabled}, native_id = 1},
		{role = .Button, label = "Seguir",       bounds = {0.7, 0.20, 0.2, 0.03}, flags = {.Enabled}, native_id = 2},
		{role = .Button, label = "@creator_two", bounds = {0.1, 0.32, 0.3, 0.03}, flags = {.Enabled}, native_id = 3},
	}
	registry_add_mock(&reg, "mock:tt_harvest", .Mock_Surface, "Device Hub", "com.apple.dt.Devices", mock_nodes[:])

	// Direct cua_act returns harvested JSON array.
	act_resp, act_err := v6_test_call(&ctx, "cua_act", `{"surface":"mock:tt_harvest","actions":[{"op":"harvest_list","max_pages":3}]}`)
	testing.expect(t, !act_err, act_resp)
	testing.expect(t, strings.contains(act_resp, `"harvested":["@creator_one | Seguir","@creator_two"]`), act_resp)

	// Scripted cua_act (with optional step) also returns harvested JSON array.
	scr_resp, scr_err := v6_test_call(&ctx, "cua_act", `{"surface":"mock:tt_harvest","actions":[{"op":"click","name":"missing_popup","optional":true},{"op":"harvest_list","max_pages":2}]}`)
	testing.expect(t, !scr_err, scr_resp)
	testing.expect(t, strings.contains(scr_resp, `"harvested":["@creator_one | Seguir","@creator_two"]`), scr_resp)

	// Skill save + run with harvest_list + scroll_to_top + wait(not_text, after_change) + click(expect_change).
	save_req := `{"action":"save","verify":"none","skill":{` +
		`"name":"scrape_creators_v6",` +
		`"goal":"Harvest visible creators and return to top",` +
		`"app":{"bundle_id":"com.apple.dt.Devices","name":"Device Hub"},` +
		`"steps":[` +
			`{"op":"harvest_list","max_pages":4,"direction":"down"},` +
			`{"op":"scroll_to_top"},` +
			`{"op":"wait","not_text":"SpinnerMissing","after_change":false},` +
			`{"op":"click","name":"@creator_one","expect_change":true}` +
		`]` +
	`}}`
	sp, serr := v6_test_call(&ctx, "cua_skills", save_req)
	testing.expect(t, !serr, sp)
	testing.expect(t, strings.contains(sp, `"saved":true`), sp)

	rp, rerr := v6_test_call(&ctx, "cua_skills", `{"action":"run","app":"com.apple.dt.Devices","skill":"scrape_creators_v6"}`)
	testing.expect(t, !rerr, rp)
	testing.expect(t, strings.contains(rp, `"ok":true`), rp)
	testing.expect(t, strings.contains(rp, `"harvested":["@creator_one | Seguir","@creator_two"]`), rp)
}

@(test)
test_v6_filmstrip_param_clamping :: proc(t: ^testing.T) {
	f1, i1 := clamp_filmstrip_params(1, 600)
	testing.expect_value(t, f1, 1)
	testing.expect_value(t, i1, 600)

	f0, i0 := clamp_filmstrip_params(0, 100)
	testing.expect_value(t, f0, 1)
	testing.expect_value(t, i0, 600)

	f2, i2 := clamp_filmstrip_params(2, 50)
	testing.expect_value(t, f2, 2)
	testing.expect_value(t, i2, 150)

	f3, i3 := clamp_filmstrip_params(3, 600)
	testing.expect_value(t, f3, 3)
	testing.expect_value(t, i3, 600)

	f4, i4 := clamp_filmstrip_params(9, 5000)
	testing.expect_value(t, f4, 4)
	testing.expect_value(t, i4, 2000)

	f5, i5 := clamp_filmstrip_params(4, 0)
	testing.expect_value(t, f5, 4)
	testing.expect_value(t, i5, 600)
}

@(test)
test_v6_mirror_spotlight_cold_open_wait :: proc(t: ^testing.T) {
	Mock_Spotlight :: struct {
		change_at_poll: int,
		poll_count:     int,
		settle_calls:   int,
		slept_ms:       int,
	}
	sample_fn :: proc(ud: rawptr) -> u64 {
		m := (^Mock_Spotlight)(ud)
		m.poll_count += 1
		if m.change_at_poll > 0 && m.poll_count >= m.change_at_poll {
			return 0xBEEF_2222
		}
		return 0xAAAA_1111
	}
	settle_fn :: proc(ud: rawptr) -> bool {
		m := (^Mock_Spotlight)(ud)
		m.settle_calls += 1
		return true
	}
	sleep_fn :: proc(ms: int, ud: rawptr) {
		m := (^Mock_Spotlight)(ud)
		m.slept_ms += ms
	}

	// 1. pre_hash == 0 falls back cleanly to 450ms sleep without polling.
	m0 := Mock_Spotlight{}
	r0, w0, p0 := mirror_wait_spotlight_ready_with(
		0,
		MIRROR_SPOTLIGHT_POLL_MS,
		MIRROR_SPOTLIGHT_APPEAR_CAP_MS,
		MIRROR_SPOTLIGHT_FOCUS_SETTLE_MS,
		MIRROR_SPOTLIGHT_FALLBACK_MS,
		&m0,
		sample_fn,
		settle_fn,
		sleep_fn,
	)
	testing.expect_value(t, r0, Mirror_Spotlight_Wait_Result.Fallback_No_Hash)
	testing.expect_value(t, w0, MIRROR_SPOTLIGHT_FALLBACK_MS)
	testing.expect_value(t, p0, 0)
	testing.expect_value(t, m0.slept_ms, MIRROR_SPOTLIGHT_FALLBACK_MS)
	testing.expect_value(t, m0.settle_calls, 0)

	// 2. Warm Spotlight appears on poll 2 (30ms) -> settles + 120ms focus settle = 150ms.
	m1 := Mock_Spotlight{change_at_poll = 2}
	r1, w1, p1 := mirror_wait_spotlight_ready_with(
		0xAAAA_1111,
		MIRROR_SPOTLIGHT_POLL_MS,
		MIRROR_SPOTLIGHT_APPEAR_CAP_MS,
		MIRROR_SPOTLIGHT_FOCUS_SETTLE_MS,
		MIRROR_SPOTLIGHT_FALLBACK_MS,
		&m1,
		sample_fn,
		settle_fn,
		sleep_fn,
	)
	testing.expect_value(t, r1, Mirror_Spotlight_Wait_Result.Appeared_And_Settled)
	testing.expect_value(t, p1, 2)
	testing.expect_value(t, w1, 2 * MIRROR_SPOTLIGHT_POLL_MS + MIRROR_SPOTLIGHT_FOCUS_SETTLE_MS)
	testing.expect_value(t, m1.slept_ms, w1)
	testing.expect_value(t, m1.settle_calls, 1)

	// 3. Cold Home Screen Spotlight appears at 390ms (poll 26, past old 280ms sleep) -> waits full appear + settle + 120ms focus settle.
	m2 := Mock_Spotlight{change_at_poll = 26}
	r2, w2, p2 := mirror_wait_spotlight_ready_with(
		0xAAAA_1111,
		MIRROR_SPOTLIGHT_POLL_MS,
		MIRROR_SPOTLIGHT_APPEAR_CAP_MS,
		MIRROR_SPOTLIGHT_FOCUS_SETTLE_MS,
		MIRROR_SPOTLIGHT_FALLBACK_MS,
		&m2,
		sample_fn,
		settle_fn,
		sleep_fn,
	)
	testing.expect_value(t, r2, Mirror_Spotlight_Wait_Result.Appeared_And_Settled)
	testing.expect_value(t, p2, 26)
	testing.expect_value(t, w2, 26 * MIRROR_SPOTLIGHT_POLL_MS + MIRROR_SPOTLIGHT_FOCUS_SETTLE_MS)
	testing.expect_value(t, m2.settle_calls, 1)

	// 4. Unchanged frame hits the 550ms cap and returns .Timed_Out without blocking forever.
	m3 := Mock_Spotlight{change_at_poll = 0}
	r3, w3, p3 := mirror_wait_spotlight_ready_with(
		0xAAAA_1111,
		MIRROR_SPOTLIGHT_POLL_MS,
		MIRROR_SPOTLIGHT_APPEAR_CAP_MS,
		MIRROR_SPOTLIGHT_FOCUS_SETTLE_MS,
		MIRROR_SPOTLIGHT_FALLBACK_MS,
		&m3,
		sample_fn,
		settle_fn,
		sleep_fn,
	)
	testing.expect_value(t, r3, Mirror_Spotlight_Wait_Result.Timed_Out)
	testing.expect(t, w3 >= MIRROR_SPOTLIGHT_APPEAR_CAP_MS)
	testing.expect(t, p3 > 0)
	testing.expect_value(t, m3.settle_calls, 0)
}

@(test)
test_v6_back_expect_change_parse_and_retry_guard :: proc(t: ^testing.T) {
	// 1. Parse `back` (default false and expect_change: true) and `goto` url:"back" with expect_change: true.
	v, err := json.parse_string(
		`[{"op":"back"},{"op":"back","expect_change":true},{"op":"goto","url":"back","expect_change":true}]`,
		allocator = context.temp_allocator,
	)
	testing.expect(t, err == .None)
	acts := mcp_parse_actions_array(v.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 3)

	b0, ok0 := acts[0].(Act_Goto)
	testing.expect(t, ok0 && b0.url == "back" && !b0.expect_change)

	b1, ok1 := acts[1].(Act_Goto)
	testing.expect(t, ok1 && b1.url == "back" && b1.expect_change)

	b2, ok2 := acts[2].(Act_Goto)
	testing.expect(t, ok2 && b2.url == "back" && b2.expect_change)

	// Also verify skill step parsing preserves `expect_change: true` on `back`.
	sv, serr := json.parse_string(`{"op":"back","expect_change":true}`, allocator = context.temp_allocator)
	testing.expect(t, serr == .None)
	sact, shas, serrmsg := skills_step_to_action(sv.(json.Object), context.temp_allocator)
	testing.expect(t, shas && len(serrmsg) == 0, serrmsg)
	sb, sok := sact.(Act_Goto)
	testing.expect(t, sok && sb.url == "back" && sb.expect_change)

	// 2. Exercise retry guard state transitions.
	Mock_Back :: struct {
		change_on_wait_call: int, // 1 = changes after 1st tap, 2 = changes after retry tap, 0 = never
		change_during_sleep: bool,
		send_calls:          int,
		wait_calls:          int,
		slept_ms:            int,
		fail_attempt:        int,
	}
	send_fn :: proc(ud: rawptr) -> bool {
		m := (^Mock_Back)(ud)
		m.send_calls += 1
		if m.fail_attempt > 0 && m.send_calls == m.fail_attempt do return false
		return true
	}
	wait_fn :: proc(pre_hash: u64, ud: rawptr) -> bool {
		m := (^Mock_Back)(ud)
		m.wait_calls += 1
		return m.change_on_wait_call > 0 && m.wait_calls == m.change_on_wait_call
	}
	hash_fn :: proc(ud: rawptr) -> u64 {
		m := (^Mock_Back)(ud)
		return m.change_during_sleep ? 0xCAFE_9999 : 0xDEAD_1111
	}
	sleep_fn :: proc(ms: int, ud: rawptr) {
		m := (^Mock_Back)(ud)
		m.slept_ms += ms
	}

	// 2a. expect_change: false -> single tap, no wait, no retry.
	m_off := Mock_Back{}
	r_off := mirror_exec_back_with_expect_change(false, 0xDEAD_1111, MIRROR_BACK_RETRY_DELAY_MS, &m_off, send_fn, wait_fn, hash_fn, sleep_fn)
	testing.expect(t, r_off.ok && !r_off.retried && !r_off.changed && r_off.attempts == 1 && m_off.wait_calls == 0 && m_off.slept_ms == 0)

	// 2b. expect_change: true with pre_hash == 0 -> single tap, no retry.
	m_zero := Mock_Back{}
	r_zero := mirror_exec_back_with_expect_change(true, 0, MIRROR_BACK_RETRY_DELAY_MS, &m_zero, send_fn, wait_fn, hash_fn, sleep_fn)
	testing.expect(t, r_zero.ok && !r_zero.retried && r_zero.attempts == 1 && m_zero.wait_calls == 0)

	// 2c. expect_change: true, first tap changes frame -> no retry, 0ms extra sleep.
	m_fast := Mock_Back{change_on_wait_call = 1}
	r_fast := mirror_exec_back_with_expect_change(true, 0xDEAD_1111, MIRROR_BACK_RETRY_DELAY_MS, &m_fast, send_fn, wait_fn, hash_fn, sleep_fn)
	testing.expect(t, r_fast.ok && r_fast.changed && !r_fast.retried && r_fast.attempts == 1 && m_fast.slept_ms == 0)

	// 2d. Pop-lock swallows first tap -> waits 120ms, retries once, re-check sees change!
	m_retry := Mock_Back{change_on_wait_call = 2}
	r_retry := mirror_exec_back_with_expect_change(true, 0xDEAD_1111, MIRROR_BACK_RETRY_DELAY_MS, &m_retry, send_fn, wait_fn, hash_fn, sleep_fn)
	testing.expect(t, r_retry.ok && r_retry.changed && r_retry.retried && r_retry.attempts == 2)
	testing.expect_value(t, r_retry.waited_ms, MIRROR_BACK_RETRY_DELAY_MS)
	testing.expect_value(t, m_retry.slept_ms, MIRROR_BACK_RETRY_DELAY_MS)
	testing.expect_value(t, m_retry.wait_calls, 2)

	// 2e. Late transition lands during 120ms wait -> detects change and avoids double-pop!
	m_late := Mock_Back{change_during_sleep = true}
	r_late := mirror_exec_back_with_expect_change(true, 0xDEAD_1111, MIRROR_BACK_RETRY_DELAY_MS, &m_late, send_fn, wait_fn, hash_fn, sleep_fn)
	testing.expect(t, r_late.ok && r_late.changed && !r_late.retried && r_late.attempts == 1)
	testing.expect_value(t, r_late.waited_ms, MIRROR_BACK_RETRY_DELAY_MS)

	// 2f. Unchanged even after retry -> caps at 2 attempts (never loops) and returns ok=true, changed=false.
	m_stuck := Mock_Back{change_on_wait_call = 0}
	r_stuck := mirror_exec_back_with_expect_change(true, 0xDEAD_1111, MIRROR_BACK_RETRY_DELAY_MS, &m_stuck, send_fn, wait_fn, hash_fn, sleep_fn)
	testing.expect(t, r_stuck.ok && !r_stuck.changed && r_stuck.retried && r_stuck.attempts == 2)
	testing.expect_value(t, m_stuck.wait_calls, 2)
}
