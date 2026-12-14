package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
skills_test_dir :: proc(tag: string) -> string {
	return fmt.tprintf("%s/diri-cua-skills-test-%s-%d", cua_tmp_dir(), tag, os.get_pid())
}

@(private = "file")
skills_test_call :: proc(ctx: ^Mcp_Context, tool: string, raw_args: string) -> (payload: string, is_err: bool) {
	val, perr := json.parse(transmute([]u8)raw_args, allocator = context.temp_allocator)
	if perr != .None do return "bad test json", true
	obj := val.(json.Object)
	payload, is_err = mcp_dispatch_tool(ctx, tool, obj, context.temp_allocator)
	if hint := skills_observe_tool_call(ctx, tool, obj, payload, is_err); len(hint) > 0 && !is_err {
		payload = fmt.tprintf("%s\n%s", payload, hint)
	}
	return
}

@(private = "file")
skills_test_setup :: proc(tag: string, reg: ^Surface_Registry, sm: ^Session_Manager, eng: ^Skill_Engine) -> (ctx: Mcp_Context, root: string) {
	root = skills_test_dir(tag)
	skills_rm_rf(root)
	registry_init(reg, mock_only = true)
	session_manager_init(sm, enable_overlay = false)
	skills_init(eng, root)

	nodes := [4]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.1, 0.5, 0.08}, label = "Customer", native_id = 1},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.2, 0.5, 0.08}, label = "Amount", native_id = 2},
		{role = .Button,     flags = {.Enabled, .Focusable},            bounds = {0.1, 0.35, 0.25, 0.08}, label = "Save", native_id = 3},
		{role = .Static_Text, flags = {.Enabled},                       bounds = {0.1, 0.5, 0.5, 0.08}, label = "Ready", native_id = 4},
	}
	registry_add_mock(reg, "mock:inv", .Mock_Surface, "Invoices", "com.example.Invoices", nodes[:])
	ctx = Mcp_Context{reg = reg, sm = sm, skills = eng}
	return
}

@(test)
test_skills_validation_and_templates :: proc(t: ^testing.T) {
	testing.expect(t, skills_valid_bundle_id("com.apple.weather"))
	testing.expect(t, skills_valid_bundle_id("com.example.My_App-2"))
	testing.expect(t, !skills_valid_bundle_id(""))
	testing.expect(t, !skills_valid_bundle_id("../etc"))
	testing.expect(t, !skills_valid_bundle_id("com/evil"))

	testing.expect(t, skills_valid_name("create_invoice"))
	testing.expect(t, skills_valid_name("a1_b2"))
	testing.expect(t, !skills_valid_name("CreateInvoice"))
	testing.expect(t, !skills_valid_name("1abc"))
	testing.expect(t, !skills_valid_name("bad-name"))

	// Template substitution preserves number/boolean types when whole string is one placeholder.
	args_v, _ := json.parse(transmute([]u8)string(`{"customer":"Ada","amount":120}`), allocator = context.temp_allocator)
	args_o := args_v.(json.Object)

	s1 := skills_substitute_value(json.String("Hello {customer} ({{ok}})"), args_o, context.temp_allocator)
	testing.expect_value(t, s1.(json.String), "Hello Ada ({ok})")

	s2 := skills_substitute_value(json.String("{amount}"), args_o, context.temp_allocator)
	testing.expect_value(t, s2.(json.Float), json.Float(120))

	// Reject launch-bound keys & foreground requests.
	params := [1]Skill_Param{{name = "customer", kind = .String}}
	bad_v, _ := json.parse(transmute([]u8)string(`[{"op":"fill","ref":"1","text":"{customer}"}]`), allocator = context.temp_allocator)
	_, err := skills_compile_draft(params[:], bad_v.(json.Array), nil, nil, context.temp_allocator)
	testing.expect(t, strings.contains(err, "only lasts one launch"), "must reject ref in skill")

	fg_v, _ := json.parse(transmute([]u8)string(`[{"op":"click","role":"btn","name":"Save","foreground":true}]`), allocator = context.temp_allocator)
	_, err2 := skills_compile_draft(nil, fg_v.(json.Array), nil, nil, context.temp_allocator)
	testing.expect(t, strings.contains(err2, "foreground"), "must reject foreground in skill")

	px_v, _ := json.parse(transmute([]u8)string(`[{"op":"click","x":0.5,"y":0.5}]`), allocator = context.temp_allocator)
	_, err3 := skills_compile_draft(nil, px_v.(json.Array), nil, nil, context.temp_allocator)
	testing.expect(t, strings.contains(err3, "raw pixels"), "must reject unmarked pixel click")
}

@(test)
test_skills_learn_trace_save_run_batch :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	ctx, root := skills_test_setup("e2e", &reg, &sm, &eng)
	defer {
		delete(ctx.last_surface)
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
		skills_rm_rf(root)
	}

	// 1. Start learning.
	p, is_err := skills_test_call(&ctx, "cua_skills", `{"action":"learn","app":"com.example.Invoices","goal":"Create an invoice"}`)
	testing.expect(t, !is_err, p)
	testing.expect(t, strings.contains(p, `"learning":true`))

	// 2. Observe + act with @refs (just like an agent does).
	_, is_err = skills_test_call(&ctx, "cua_observe", `{"surface":"mock:inv","mode":"tree"}`)
	testing.expect(t, !is_err)

	_, is_err = skills_test_call(&ctx, "cua_act", `{"surface":"mock:inv","actions":[{"op":"fill","ref":"1","text":"Ada Lovelace"},{"op":"fill","ref":"2","text":"120"},{"op":"click","ref":"3"}]}`)
	testing.expect(t, !is_err)

	// 3. Trace should turn @1/@2/@3 into durable role/name selectors + list candidate_params.
	tr, tr_err := skills_test_call(&ctx, "cua_skills", `{"action":"trace"}`)
	testing.expect(t, !tr_err, tr)
	testing.expect(t, strings.contains(tr, `"name":"Customer"`), tr)
	testing.expect(t, strings.contains(tr, `"name":"Amount"`), tr)
	testing.expect(t, strings.contains(tr, `"name":"Save"`), tr)
	testing.expect(t, strings.contains(tr, `"literal":"Ada Lovelace"`), tr)
	testing.expect(t, !strings.contains(tr, `"ref":`), "trace must drop ephemeral refs")

	// 4. Save with verification replay.
	save_req := `{
		"action": "save",
		"skill": {
			"name": "create_invoice",
			"goal": "Create an invoice for a customer and amount",
			"params": [
				{"name": "customer", "type": "string", "description": "Customer name"},
				{"name": "amount", "type": "number", "description": "Total"}
			],
			"steps": [
				{"op": "fill", "role": "input", "name": "Customer", "text": "{customer}", "intent": "Fill customer"},
				{"op": "fill", "role": "input", "name": "Amount", "text": "{amount}", "intent": "Fill amount"},
				{"op": "click", "role": "btn", "name": "Save", "intent": "Save invoice"}
			],
			"destructive": false
		},
		"example_args": {"customer": "Grace Hopper", "amount": 250}
	}`
	sp, serr := skills_test_call(&ctx, "cua_skills", save_req)
	testing.expect(t, !serr, sp)
	testing.expect(t, strings.contains(sp, `"saved":true`), sp)
	testing.expect(t, strings.contains(sp, `"status":"verified"`), sp)
	testing.expect(t, strings.contains(sp, `"version":1`), sp)
	testing.expect(t, !eng.learning.active, "save exits learn mode")
	testing.expect_value(t, reg.mocks[0].nodes[0].value, "Grace Hopper")
	testing.expect_value(t, reg.mocks[0].nodes[1].value, "250")

	// 5. List & summary reflect the saved skill.
	lp, lerr := skills_test_call(&ctx, "cua_skills", `{"action":"list","app":"Invoices"}`)
	testing.expect(t, !lerr, lp)
	testing.expect(t, strings.contains(lp, `"create_invoice"`), lp)

	// 6. Replay with zero model calls — single item.
	rp, rerr := skills_test_call(&ctx, "cua_skills", `{"action":"run","app":"Invoices","skill":"create_invoice","args":{"customer":"Alan Turing","amount":500}}`)
	testing.expect(t, !rerr, rp)
	testing.expect(t, strings.contains(rp, `"ok":true`), rp)
	testing.expect_value(t, reg.mocks[0].nodes[0].value, "Alan Turing")
	testing.expect_value(t, reg.mocks[0].nodes[1].value, "500")

	// 7. Batch args_list replay.
	bp, berr := skills_test_call(&ctx, "cua_skills", `{"action":"run","app":"com.example.Invoices","skill":"create_invoice","args_list":[{"customer":"Linus","amount":10},{"customer":"Ken","amount":20}]}`)
	testing.expect(t, !berr, bp)
	testing.expect(t, strings.contains(bp, `"ok":true`), bp)
	testing.expect_value(t, reg.mocks[0].nodes[0].value, "Ken")
	testing.expect_value(t, reg.mocks[0].nodes[1].value, "20")
}

@(test)
test_skills_destructive_repair_history_rollback_forget :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	ctx, root := skills_test_setup("lifecycle", &reg, &sm, &eng)
	defer {
		delete(ctx.last_surface)
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
		skills_rm_rf(root)
	}

	// Old Diri {tool, args} schema compatibility + destructive until_last verification.
	save_v1 := `{
		"action": "save",
		"app": "com.example.Invoices",
		"skill": {
			"name": "send_invoice",
			"goal": "Fill customer and submit",
			"params": [{"name": "customer", "type": "string"}],
			"steps": [
				{"tool": "set_value", "args": {"role": "textfield", "name": "Customer", "value": "{customer}"}, "intent": "Fill customer"},
				{"tool": "click", "args": {"role": "button", "name": "Save"}, "intent": "Submit invoice"}
			],
			"destructive": true
		},
		"example_args": {"customer": "Margaret"}
	}`
	sp1, err1 := skills_test_call(&ctx, "cua_skills", save_v1)
	testing.expect(t, !err1, sp1)
	testing.expect(t, strings.contains(sp1, `"saved":true`), sp1)
	testing.expect(t, strings.contains(sp1, `"note":"Verified up to, not including, the final step`), sp1)

	// Multi-item destructive batch without confirm: true must fail closed.
	refused, r_err := skills_test_call(&ctx, "cua_skills", `{"action":"run","app":"com.example.Invoices","skill":"send_invoice","args_list":[{"customer":"A"},{"customer":"B"}]}`)
	testing.expect(t, r_err, "destructive batch without confirm must be refused")
	testing.expect(t, strings.contains(refused, "computer_skill_confirm"), refused)

	// With confirm: true it succeeds.
	ok_b, b_err := skills_test_call(&ctx, "cua_skills", `{"action":"run","app":"com.example.Invoices","skill":"send_invoice","confirm":true,"args_list":[{"customer":"A"},{"customer":"B"}]}`)
	testing.expect(t, !b_err, ok_b)
	testing.expect(t, strings.contains(ok_b, `"ok":true`), ok_b)

	// Save v2 (unverified with a broken button name), run 3 times -> marked broken with repair payload.
	save_v2 := `{
		"action": "save",
		"app": "com.example.Invoices",
		"verify": "none",
		"skill": {
			"name": "send_invoice",
			"goal": "Fill customer and submit",
			"params": [{"name": "customer", "type": "string"}],
			"steps": [
				{"op": "fill", "role": "input", "name": "Customer", "text": "{customer}", "intent": "Fill customer"},
				{"op": "click", "role": "btn", "name": "Nonexistent", "intent": "Click missing button"}
			],
			"destructive": false
		},
		"example_args": {"customer": "X"}
	}`
	sp2, err2 := skills_test_call(&ctx, "cua_skills", save_v2)
	testing.expect(t, !err2, sp2)
	testing.expect(t, strings.contains(sp2, `"version":2`), sp2)

	fail_rep := ""
	for _ in 0 ..< 3 {
		fr, fe := skills_test_call(&ctx, "cua_skills", `{"action":"run","app":"com.example.Invoices","skill":"send_invoice","args":{"customer":"X"}}`)
		testing.expect(t, !fe)
		fail_rep = fr
	}
	testing.expect(t, strings.contains(fail_rep, `"ok":false`), fail_rep)
	testing.expect(t, strings.contains(fail_rep, `"status":"broken"`), fail_rep)
	testing.expect(t, strings.contains(fail_rep, `"intent":"Click missing button"`), fail_rep)
	testing.expect(t, strings.contains(fail_rep, `"saved_skill":`), fail_rep)

	// History shows v1 (archived) + v2 (current) + runs.
	hp, herr := skills_test_call(&ctx, "cua_skills", `{"action":"history","app":"com.example.Invoices","skill":"send_invoice"}`)
	testing.expect(t, !herr, hp)
	testing.expect(t, strings.contains(hp, `"version":1`), hp)
	testing.expect(t, strings.contains(hp, `"version":2`), hp)

	// Rollback to v1 creates v3 unverified, which now succeeds cleanly -> becomes verified!
	rbp, rberr := skills_test_call(&ctx, "cua_skills", `{"action":"rollback","app":"com.example.Invoices","skill":"send_invoice","version":1}`)
	testing.expect(t, !rberr, rbp)
	testing.expect(t, strings.contains(rbp, `"restored":1,"version":3`), rbp)

	run_v3, rv3_err := skills_test_call(&ctx, "cua_skills", `{"action":"run","app":"com.example.Invoices","skill":"send_invoice","args":{"customer":"Recovered"}}`)
	testing.expect(t, !rv3_err, run_v3)
	testing.expect(t, strings.contains(run_v3, `"ok":true`), run_v3)
	testing.expect(t, strings.contains(run_v3, `"status":"verified"`), run_v3)

	// Forget removes the skill and empties the app list.
	fp, ferr := skills_test_call(&ctx, "cua_skills", `{"action":"forget","app":"com.example.Invoices","skill":"send_invoice"}`)
	testing.expect(t, !ferr, fp)
	testing.expect(t, strings.contains(fp, `"forgotten":"send_invoice"`), fp)

	lp, _ := skills_test_call(&ctx, "cua_skills", `{"action":"list"}`)
	testing.expect(t, strings.contains(lp, `"apps":[]`), lp)
}

@(test)
test_mcp_last_surface_fallback :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	ctx, root := skills_test_setup("lastsurf", &reg, &sm, &eng)
	defer {
		delete(ctx.last_surface)
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
		skills_rm_rf(root)
	}
	mcp_set_last_surface(&ctx, "mock:inv")
	// Omitting `surface` falls back to last_surface instead of failing with no_surface.
	p, err := skills_test_call(&ctx, "cua_act", `{"actions":[{"op":"fill","role":"input","name":"Customer","text":"AutoSurface"}]}`)
	testing.expect(t, !err, p)
	testing.expect_value(t, reg.mocks[0].nodes[0].value, "AutoSurface")
}

@(test)
test_web_origin_key_normalization :: proc(t: ^testing.T) {
	bid1, disp1, ok1 := skills_web_origin_key("http://127.0.0.1:54321/issues?tab=open", context.temp_allocator)
	testing.expect(t, ok1, "localhost with port should normalize")
	testing.expect_value(t, bid1, "web.127.0.0.1")
	testing.expect_value(t, disp1, "127.0.0.1")

	bid2, disp2, ok2 := skills_web_origin_key("https://Linear.App/team/ops#top", context.temp_allocator)
	testing.expect(t, ok2, "https url should normalize")
	testing.expect_value(t, bid2, "web.linear.app")
	testing.expect_value(t, disp2, "linear.app")

	_, _, ok3 := skills_web_origin_key("not-a-url", context.temp_allocator)
	testing.expect(t, !ok3, "non-url should fail")
}

@(test)
test_passive_repetition_auto_detect_and_save :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	ctx, root := skills_test_setup("autodetect", &reg, &sm, &eng)
	defer {
		delete(ctx.last_surface)
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
		skills_rm_rf(root)
	}

	// Run the same 3-step workflow twice with different inputs (outside `learn` mode).
	p1, e1 := skills_test_call(&ctx, "cua_act", `{"surface":"mock:inv","actions":[{"op":"fill","role":"input","name":"Customer","text":"Acme"},{"op":"fill","role":"input","name":"Amount","text":"100"},{"op":"click","role":"button","name":"Save"}]}`)
	testing.expect(t, !e1, p1)

	p2, e2 := skills_test_call(&ctx, "cua_act", `{"surface":"mock:inv","actions":[{"op":"fill","role":"input","name":"Customer","text":"Globex"},{"op":"fill","role":"input","name":"Amount","text":"250"},{"op":"click","role":"button","name":"Save"}]}`)
	testing.expect(t, !e2, p2)
	testing.expect(t, strings.contains(p2, "skill_detected"), p2)

	det, derr := skills_test_call(&ctx, "cua_skills", `{"action":"detected"}`)
	testing.expect(t, !derr, det)
	testing.expect(t, strings.contains(det, `"detected":true`), det)
	testing.expect(t, strings.contains(det, `"name":"customer"`), det)
	testing.expect(t, strings.contains(det, `"name":"amount"`), det)

	sv, serr := skills_test_call(&ctx, "cua_skills", `{"action":"save_detected","name":"quick_invoice","verify":"none"}`)
	testing.expect(t, !serr, sv)
	testing.expect(t, strings.contains(sv, `"saved":true`), sv)

	// Saving clears the active draft so it does not leak across apps.
	det2, _ := skills_test_call(&ctx, "cua_skills", `{"action":"detected"}`)
	testing.expect(t, strings.contains(det2, `"detected":false`), det2)

	// Replay 2 brand-new items via the auto-learned skill!
	run_p, rerr := skills_test_call(&ctx, "cua_skills", `{"action":"run","app":"com.example.Invoices","skill":"quick_invoice","args_list":[{"customer":"Initech","amount":"420"},{"customer":"Umbrella","amount":"999"}]}`)
	testing.expect(t, !rerr, run_p)
	testing.expect(t, strings.contains(run_p, `"ok":true`), run_p)
	testing.expect_value(t, reg.mocks[0].nodes[0].value, "Umbrella")
	testing.expect_value(t, reg.mocks[0].nodes[1].value, "999")
}

@(test)
test_skills_auto_detect_varying_click_target_outreach :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	ctx, root := skills_test_setup("outreach", &reg, &sm, &eng)
	defer {
		delete(ctx.last_surface)
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
		skills_rm_rf(root)
	}

	// Add two creator buttons alongside the existing message/Save controls so varying
	// click targets (creator handles) + varying DM text are auto-detected together.
	tt_nodes := [5]Ui_Node{
		{role = .Button,     label = "creator_alice", bounds = {0.1, 0.1, 0.3, 0.05}, flags = {.Enabled}, native_id = 1},
		{role = .Button,     label = "creator_bob",   bounds = {0.1, 0.2, 0.3, 0.05}, flags = {.Enabled}, native_id = 2},
		{role = .Button,     label = "creator_carol", bounds = {0.1, 0.3, 0.3, 0.05}, flags = {.Enabled}, native_id = 3},
		{role = .Button,     label = "Mensajes",      bounds = {0.5, 0.3, 0.2, 0.05}, flags = {.Enabled}, native_id = 4},
		{role = .Text_Field, label = "Mensaje",       bounds = {0.1, 0.8, 0.7, 0.05}, flags = {.Enabled, .Editable}, native_id = 5},
	}
	registry_add_mock(&reg, "mock:tiktok", .Mock_Surface, "Device Hub", "com.apple.dt.Devices", tt_nodes[:])

	// Run 2 outreach drafts with different creator click targets and different messages.
	p1, e1 := skills_test_call(&ctx, "cua_act", `{"surface":"mock:tiktok","actions":[{"op":"click","name":"creator_alice"},{"op":"click","name":"Mensajes"},{"op":"type","name":"Mensaje","text":"Hey Alice!"}]}`)
	testing.expect(t, !e1, p1)
	p2, e2 := skills_test_call(&ctx, "cua_act", `{"surface":"mock:tiktok","actions":[{"op":"click","name":"creator_bob"},{"op":"click","name":"Mensajes"},{"op":"type","name":"Mensaje","text":"Hey Bob!"}]}`)
	testing.expect(t, !e2, p2)
	testing.expect(t, strings.contains(p2, "skill_detected"), p2)

	det, derr := skills_test_call(&ctx, "cua_skills", `{"action":"detected"}`)
	testing.expect(t, !derr, det)
	testing.expect(t, strings.contains(det, `"name":"target"`), det)
	testing.expect(t, strings.contains(det, `"name":"mensaje"`), det)

	sv, serr := skills_test_call(&ctx, "cua_skills", `{"action":"save_detected","name":"tiktok_outreach","verify":"none"}`)
	testing.expect(t, !serr, sv)
	testing.expect(t, strings.contains(sv, `"saved":true`), sv)

	// Zero-LLM replay on creator_carol!
	rp, rerr := skills_test_call(&ctx, "cua_skills", `{"action":"run","app":"com.apple.dt.Devices","skill":"tiktok_outreach","args":{"target":"creator_carol","mensaje":"Hey Carol!"}}`)
	testing.expect(t, !rerr, rp)
	testing.expect(t, strings.contains(rp, `"ok":true`), rp)
}

@(test)
test_passive_diff_inline_ref_resolution :: proc(t: ^testing.T) {
	eng: Skill_Engine
	defer skills_auto_destroy(&eng)

	// Full snapshot
	skills_passive_ingest_rows(&eng, "@e1 button \"New Issue\"\n@e2 textbox \"Title\"\n", false)
	r1, l1, n1, ok1 := skills_passive_resolve_ref(&eng, "e1")
	testing.expect(t, ok1 && r1 == "button" && l1 == "New Issue" && n1 == 0, "e1 should resolve")

	// Diff removes @e2 and adds @e7 + inline [Cancel](@e13) [Create Issue](@e14)
	skills_passive_ingest_rows(&eng, "+ @e7 textbox \"Title\"\n+ [Cancel](@e13) [Create Issue](@e14)\n- @e2 textbox \"Title\"\n", true)
	r7, l7, n7, ok7 := skills_passive_resolve_ref(&eng, "e7")
	testing.expect(t, ok7 && r7 == "textbox" && l7 == "Title" && n7 == 0, "e7 should have nth=0 after e2 removed")

	_, l14, n14, ok14 := skills_passive_resolve_ref(&eng, "e14")
	testing.expect(t, ok14 && l14 == "Create Issue" && n14 == 0, "inline [Create Issue](@e14) should resolve")
}

@(test)
test_self_healing_semantic_match :: proc(t: ^testing.T) {
	nodes := [3]Ui_Node{
		{ref = 1, role = .Text_Field, label = "Target Date"},
		{ref = 2, role = .Button, label = "Submit Issue"},
		{ref = 3, role = .Button, label = "Cancel"},
	}
	snap := Ui_Snapshot{nodes = nodes[:]}

	n1, ok1 := snapshot_find_semantic(&snap, "input", "Due Date", 0)
	testing.expect(t, ok1 && n1 != nil && n1.ref == 1, "Due Date should self-heal to Target Date")

	n2, ok2 := snapshot_find_semantic(&snap, "button", "Create Issue", 0)
	testing.expect(t, ok2 && n2 != nil && n2.ref == 2, "Create Issue should self-heal to Submit Issue")
}

@(test)
test_skills_optional_step_and_phone_coords :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	ctx, root := skills_test_setup("optional_phone", &reg, &sm, &eng)
	defer {
		delete(ctx.last_surface)
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
		skills_rm_rf(root)
	}

	nodes := [3]Ui_Node{
		{role = .Button,     label = "creator_es", bounds = {0.1, 0.2, 0.3, 0.05}, flags = {.Enabled}, native_id = 1},
		{role = .Button,     label = "Mensajes",   bounds = {0.5, 0.3, 0.2, 0.05}, flags = {.Enabled}, native_id = 2},
		{role = .Text_Field, label = "Mensaje",    bounds = {0.1, 0.8, 0.7, 0.05}, flags = {.Enabled, .Editable}, native_id = 3},
	}
	registry_add_mock(&reg, "mock:tt_opt", .Mock_Surface, "Device Hub", "com.apple.dt.Devices", nodes[:])

	// Save a skill using phone-relative px/py, scroll_to(name), and an optional popup dismissal.
	save_req := `{"action":"save","verify":"none","skill":{` +
		`"name":"dm_creator_es",` +
		`"goal":"Draft Spanish DM with optional popup dismiss",` +
		`"app":{"bundle_id":"com.apple.dt.Devices","name":"Device Hub"},` +
		`"params":[{"name":"creator","type":"string"},{"name":"message","type":"string"}],` +
		`"steps":[` +
			`{"op":"click","name":"Dismiss Upsell","optional":true},` +
			`{"op":"click","name":"{creator}"},` +
			`{"op":"click","px":0.55,"py":0.32},` +
			`{"op":"type","name":"Mensaje","text":"{message}"}` +
		`]` +
	`}}`
	sp, serr := skills_test_call(&ctx, "cua_skills", save_req)
	testing.expect(t, !serr, sp)
	testing.expect(t, strings.contains(sp, `"saved":true`), sp)

	// Replaying must silently skip the absent optional popup and succeed!
	rp, rerr := skills_test_call(&ctx, "cua_skills", `{"action":"run","app":"com.apple.dt.Devices","skill":"dm_creator_es","args":{"creator":"creator_es","message":"¡Hola! ¿Te interesa una colaboración?"}}`)
	testing.expect(t, !rerr, rp)
	testing.expect(t, strings.contains(rp, `"ok":true`), rp)
}

@(test)
test_skills_collect_fallback_and_recover :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	ctx, root := skills_test_setup("collect_fb_rec", &reg, &sm, &eng)
	defer {
		delete(ctx.last_surface)
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
		skills_rm_rf(root)
	}

	nodes := [4]Ui_Node{
		{role = .Button,     label = "creator_one",  bounds = {0.1, 0.2, 0.3, 0.05}, flags = {.Enabled}, native_id = 1},
		{role = .Button,     label = "creator_two",  bounds = {0.1, 0.3, 0.3, 0.05}, flags = {.Enabled}, native_id = 2},
		{role = .Button,     label = "Bio: Beauty & Tech UGC", bounds = {0.1, 0.4, 0.7, 0.05}, flags = {.Enabled}, native_id = 3},
		{role = .Text_Field, label = "DraftComposer", bounds = {0.1, 0.8, 0.7, 0.05}, flags = {.Enabled, .Editable}, native_id = 4},
	}
	registry_add_mock(&reg, "mock:tt_cfr", .Mock_Surface, "Device Hub", "com.apple.dt.Devices", nodes[:])

	// 1. Collect + fallback + recover in one skill definition.
	save_req := `{"action":"save","verify":"none","skill":{` +
		`"name":"harvest_and_draft",` +
		`"goal":"Collect bio and draft DM with pre-filled composer fallback",` +
		`"app":{"bundle_id":"com.apple.dt.Devices","name":"Device Hub"},` +
		`"params":[{"name":"creator","type":"string"},{"name":"message","type":"string"}],` +
		`"steps":[` +
			`{"op":"click","name":"{creator}"},` +
			`{"op":"collect","max_chars":200},` +
			`{"op":"click","name":"Mensaje...","fallback":[{"op":"click","name":"DraftComposer"},{"op":"type","name":"DraftComposer","text":"{message}"}]}` +
		`],` +
		`"recover":[{"op":"click","name":"creator_one","until":"creator_one"}]` +
	`}}`
	sp, serr := skills_test_call(&ctx, "cua_skills", save_req)
	testing.expect(t, !serr, sp)
	testing.expect(t, strings.contains(sp, `"saved":true`), sp)

	// 2. Batch run with one missing creator (triggers recover) + one valid creator (triggers fallback + collect).
	rp, rerr := skills_test_call(&ctx, "cua_skills", `{"action":"run","app":"com.apple.dt.Devices","skill":"harvest_and_draft","continue_on_error":true,"args_list":[{"creator":"missing_creator","message":"Skip"},{"creator":"creator_two","message":"Hey Two!"}]}`)
	testing.expect(t, !rerr, rp)
	testing.expect(t, strings.contains(rp, `"item":0,"ok":false`), rp)
	testing.expect(t, strings.contains(rp, `"item":1,"ok":true`), rp)
	testing.expect(t, strings.contains(rp, `Bio: Beauty & Tech UGC`), rp)
	testing.expect_value(t, reg.mocks[len(reg.mocks) - 1].nodes[3].value, "Hey Two!")
}

@(test)
test_swipe_no_inertia_parsing :: proc(t: ^testing.T) {
	v, err := json.parse_string(`[{"op":"swipe","px0":0.5,"py0":0.75,"px1":0.5,"py1":0.25,"inertia":false},{"op":"home"}]`, allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	acts := mcp_parse_actions_array(v.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 2)
	sw, is_sw := acts[0].(Act_Swipe)
	testing.expect(t, is_sw && sw.phone_coords && sw.no_inertia && sw.duration_ms == 260)
	gt, is_gt := acts[1].(Act_Goto)
	testing.expect(t, is_gt && gt.url == "home")
}

@(test)
test_mirror_soft_keyboard_filter :: proc(t: ^testing.T) {
	nodes := [?]Ui_Node{
		{role = .Button,     label = "Search",   bounds = {0.1, 0.10, 0.3, 0.04}, flags = {.Enabled, .Ocr_Derived}},
		{role = .Text_Field, label = "Composer", bounds = {0.1, 0.56, 0.7, 0.05}, flags = {.Enabled, .Editable, .Ocr_Derived}},
		{role = .Button,     label = "q",        bounds = {0.02, 0.68, 0.08, 0.04}, flags = {.Enabled, .Ocr_Derived}},
		{role = .Button,     label = "w",        bounds = {0.12, 0.68, 0.08, 0.04}, flags = {.Enabled, .Ocr_Derived}},
		{role = .Button,     label = "e",        bounds = {0.22, 0.68, 0.08, 0.04}, flags = {.Enabled, .Ocr_Derived}},
		{role = .Button,     label = "r",        bounds = {0.32, 0.68, 0.08, 0.04}, flags = {.Enabled, .Ocr_Derived}},
		{role = .Button,     label = "t",        bounds = {0.42, 0.68, 0.08, 0.04}, flags = {.Enabled, .Ocr_Derived}},
		{role = .Button,     label = "y",        bounds = {0.52, 0.68, 0.08, 0.04}, flags = {.Enabled, .Ocr_Derived}},
		{role = .Button,     label = "u",        bounds = {0.62, 0.68, 0.08, 0.04}, flags = {.Enabled, .Ocr_Derived}},
		{role = .Button,     label = "i",        bounds = {0.72, 0.68, 0.08, 0.04}, flags = {.Enabled, .Ocr_Derived}},
		{role = .Button,     label = "o",        bounds = {0.82, 0.68, 0.08, 0.04}, flags = {.Enabled, .Ocr_Derived}},
		{role = .Button,     label = "p",        bounds = {0.92, 0.68, 0.08, 0.04}, flags = {.Enabled, .Ocr_Derived}},
		{role = .Button,     label = "espacio",  bounds = {0.30, 0.90, 0.40, 0.04}, flags = {.Enabled, .Ocr_Derived}},
	}
	filtered := mirror_filter_soft_keyboard(nodes[:], context.temp_allocator)
	testing.expect_value(t, len(filtered), 2)
	testing.expect_value(t, filtered[0].label, "Search")
	testing.expect_value(t, filtered[1].label, "Composer")
}
