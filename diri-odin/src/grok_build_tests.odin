package diri

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"

// Comprehensive unit + visual render tests for native Grok Build integration (#1460):
//   - Unified `grok` vs legacy `cursor-agent` CLI detection
//   - Legacy `acp:cursor` / `acp:grok-build` thread & setting compatibility
//   - Zero-hardcoded model & reasoning effort discovery parsers
//   - Local ACP permissions ("Ask first", "Plan", "Full access"), Cursor extensions, and remote streaming
//   - Usage tracking (`updates.jsonl` + billed events), billed vs estimated cost split, and plan limits
//   - Grok Build account profiles, slot switching, and remote auth sync
//   - Headless Retina Metal PNG visual verification (DIRI_GROK_PNG=<dir>)

@(private = "file")
grok_test_make_exec :: proc(path: string) {
	_ = os.write_entire_file(path, "#!/bin/sh\nexit 0\n")
	when ODIN_OS != .Windows {
		_ = os.chmod(path, {.Read_User, .Write_User, .Execute_User, .Read_Group, .Execute_Group, .Read_Other, .Execute_Other})
	}
}

@(test)
test_grok_cli_detection_and_priority :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("%s/../build/test-homes/grok-cli-%d", #directory, os.get_pid())
	wl_remove_tree(dir)
	_ = os.make_directory_all(dir)
	defer wl_remove_tree(dir)

	grok_test_lock_dirs(dir)
	defer grok_test_unlock_dirs()

	// Empty directory -> not found.
	none := grok_find_cli()
	testing.expect_value(t, none.path, "")
	testing.expect_value(t, none.flavor, Grok_Cli_Flavor.None)

	// Legacy cursor-agent only -> detected as Cursor_Legacy.
	cursor_bin := fmt.tprintf("%s/cursor-agent", dir)
	grok_test_make_exec(cursor_bin)
	leg := grok_find_cli()
	testing.expect_value(t, leg.path, cursor_bin)
	testing.expect_value(t, leg.flavor, Grok_Cli_Flavor.Cursor_Legacy)

	// Unified `grok` present alongside `cursor-agent` -> `grok` wins.
	grok_bin := fmt.tprintf("%s/grok", dir)
	grok_test_make_exec(grok_bin)
	uni := grok_find_cli()
	testing.expect_value(t, uni.path, grok_bin)
	testing.expect_value(t, uni.flavor, Grok_Cli_Flavor.Unified)

	// Basename flavor classification (POSIX & Windows).
	testing.expect_value(t, grok_flavor_for_bin("/usr/local/bin/grok"), Grok_Cli_Flavor.Unified)
	testing.expect_value(t, grok_flavor_for_bin(`C:\Users\dev\.local\bin\grok.exe`), Grok_Cli_Flavor.Unified)
	testing.expect_value(t, grok_flavor_for_bin("/Users/dev/.local/bin/cursor-agent"), Grok_Cli_Flavor.Cursor_Legacy)
	testing.expect_value(t, grok_flavor_for_bin("/Users/dev/.cursor/bin/agent"), Grok_Cli_Flavor.Cursor_Legacy)
}

@(test)
test_grok_legacy_cursor_migration :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Legacy model IDs map cleanly to native Grok Build.
	testing.expect(t, grok_is_legacy_model_id("acp:cursor"))
	testing.expect(t, grok_is_legacy_model_id("acp:cursor/composer-2.5"))
	testing.expect(t, grok_is_legacy_model_id("acp:grok-build"))
	testing.expect(t, grok_is_legacy_model_id("acp:grok-build/grok-4.5"))
	testing.expect(t, !grok_is_legacy_model_id("acp:opencode"))

	testing.expect_value(t, grok_normalize_legacy_model_id("acp:cursor"), GROK_DEFAULT_MODEL_ID)
	testing.expect_value(t, grok_normalize_legacy_model_id("acp:grok-build"), GROK_DEFAULT_MODEL_ID)
	testing.expect_value(t, grok_normalize_legacy_model_id("acp:cursor/composer-2.5"), "composer-2.5")
	testing.expect_value(t, grok_normalize_legacy_model_id("acp:grok-build/grok-4.5"), "grok-4.5")

	spec_cur := model_spec_by_id("acp:cursor")
	testing.expect_value(t, spec_cur.provider, Agent_Provider.Grok)
	testing.expect_value(t, spec_cur.logo_id, Logo_Kind.Grok)

	spec_sub := model_spec_by_id("acp:cursor/composer-2.5")
	testing.expect_value(t, spec_sub.provider, Agent_Provider.Grok)
	testing.expect_value(t, spec_sub.id, "composer-2.5")

	// Existing legacy acp_sid carries forward for acp:cursor / acp:grok-build, NOT unrelated ACP agents.
	th := Store_Thread{acp_agent = "acp:cursor", acp_sid = "cur-sid-1"}
	testing.expect_value(t, thread_provider_sid(&th, .Grok), "cur-sid-1")

	th_other := Store_Thread{acp_agent = "acp:goose", acp_sid = "goose-sid-1"}
	testing.expect_value(t, thread_provider_sid(&th_other, .Grok), "")

	// Once grok_sid is recorded it takes precedence.
	th.grok_sid = "grok-sid-2"
	testing.expect_value(t, thread_provider_sid(&th, .Grok), "grok-sid-2")

	// Legacy disabled_acp ["acp:cursor"] disables Grok Build if no explicit "grok" block exists.
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()
	agent_defaults_decode_test(`{"disabled_acp":["acp:cursor"]}`)
	testing.expect(t, !agent_defaults_enabled(.Grok), "legacy disabled_acp acp:cursor disables Grok Build")

	// Explicit "grok":{"enabled":true} overrides legacy disabled_acp.
	agent_defaults_reset_test()
	agent_defaults_decode_test(`{"grok":{"enabled":true,"default_model":"acp:cursor/composer-2.5"},"disabled_acp":["acp:cursor"]}`)
	testing.expect(t, agent_defaults_enabled(.Grok))
	testing.expect_value(t, agent_defaults_model(.Grok), "composer-2.5")
}

@(test)
test_grok_model_and_effort_parsers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. ACP session/new output (configOptions model + thought_level).
	acp_out := `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}` + "\n" +
		`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1","configOptions":[` +
		`{"id":"model","category":"model","currentValue":"grok-4.5","options":[` +
		`{"value":"grok-4.5","name":"Grok 4.5"},{"value":"composer-2.5","name":"Composer 2.5"}]},` +
		`{"id":"thought_level","category":"thought_level","currentValue":"medium","options":[` +
		`{"value":"low","name":"Low"},{"value":"medium","name":"Medium"},{"value":"high","name":"High"},{"value":"xhigh","name":"Extra High"}]}]}}` + "\n"
	out := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	testing.expect(t, models_parse_grok_acp_output(acp_out, &out, context.temp_allocator))
	testing.expect_value(t, len(out), 2)
	if len(out) == 2 {
		testing.expect_value(t, out[0].id, "grok-4.5")
		testing.expect_value(t, out[0].provider, Agent_Provider.Grok)
		testing.expect(t, .Low in out[0].efforts && .Medium in out[0].efforts && .High in out[0].efforts && .XHigh in out[0].efforts)
		testing.expect_value(t, out[0].default_effort, Effort_Level.Medium)
		testing.expect_value(t, out[1].id, "composer-2.5")
	}

	// 2. CLI text output with effort variants collapsed into a single listed model.
	cli_txt := "Available models\n" +
		"grok-4.5 - Grok 4.5 (default)\n" +
		"grok-4.5[effort=low] - Grok 4.5 Low\n" +
		"grok-4.5[effort=high] - Grok 4.5 High\n" +
		"composer-2.5 - Composer 2.5\n" +
		"composer-2.5-high - Composer 2.5 High\n"
	clear(&out)
	testing.expect(t, models_parse_grok_models_text(cli_txt, &out, context.temp_allocator))
	listed := 0
	found_grok := false
	found_comp := false
	for e in out {
		if e.listed do listed += 1
		if e.id == "grok-4.5" && e.listed {
			found_grok = true
			testing.expect(t, .Low in e.efforts && .High in e.efforts, "grok-4.5 collapsed bracket efforts")
		}
		if e.id == "composer-2.5" && e.listed {
			found_comp = true
			testing.expect(t, .High in e.efforts, "composer-2.5 collapsed suffix efforts")
		}
	}
	testing.expect(t, found_grok && found_comp)
	testing.expect_value(t, listed, 2)

	// Effort variant ID resolution against a published bank.
	prev := models_bank_published()
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	for e in out do append(&per[.Grok], e)
	st := [Agent_Provider]Model_Provider_Status{.Claude = .Unavailable, .Codex = .Unavailable, .Gemini = .Unavailable, .Grok = .Ok, .Acp = .Unavailable}
	bank := model_bank_build(&per, st, 1, context.temp_allocator)
	models_bank_publish(bank)
	defer models_bank_publish(prev)

	gs := model_spec_by_id("grok-4.5")
	testing.expect_value(t, grok_effort_variant_id(gs, .High), "grok-4.5[effort=high]")
	cs := model_spec_by_id("composer-2.5")
	testing.expect_value(t, grok_effort_variant_id(cs, .High), "composer-2.5-high")

	// 3. Cursor /v1/models API JSON (`items[]` with effort parameters).
	api_json := `{"items":[{"id":"grok-4.5","displayName":"Grok 4.5","parameters":[{"id":"effort","values":[{"value":"low"},{"value":"medium"},{"value":"high"}]}]},{"id":"composer-2.5","displayName":"Composer 2.5"}]}`
	clear(&out)
	testing.expect(t, models_parse_cursor_api_models(api_json, &out, context.temp_allocator))
	testing.expect_value(t, len(out), 2)
	if len(out) == 2 {
		testing.expect_value(t, out[0].id, "grok-4.5")
		testing.expect(t, .High in out[0].efforts)
		testing.expect_value(t, out[1].id, "composer-2.5")
	}
}

@(test)
test_grok_acp_permissions_and_remote_stream :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Permissions: Ask first is supported for Grok Build.
	testing.expect(t, perm_mode_supported(.Grok, .Ask))
	testing.expect(t, perm_mode_supported(.Grok, .Plan))
	testing.expect(t, perm_mode_supported(.Grok, .Full))
	testing.expect_value(t, grok_acp_mode(.Plan), "plan")
	testing.expect_value(t, grok_acp_mode(.Ask), "")

	// Local ACP argv: unified `grok` vs legacy `cursor-agent`.
	has_arg :: proc(argv: []cstring, want: string) -> bool {
		for a in argv do if a != nil && string(a) == want do return true
		return false
	}
	uni_ask := grok_acp_argv(.Ask, nil, Grok_Cli_Info{path = "/opt/bin/grok", flavor = .Unified})
	testing.expect(t, has_arg(uni_ask[:], "--no-auto-update"))
	testing.expect(t, has_arg(uni_ask[:], "agent"))
	testing.expect(t, has_arg(uni_ask[:], "--no-leader"))
	testing.expect(t, has_arg(uni_ask[:], "stdio"))
	testing.expect(t, !has_arg(uni_ask[:], "--always-approve"), "Ask mode omits --always-approve")

	uni_full := grok_acp_argv(.Full, nil, Grok_Cli_Info{path = "/opt/bin/grok", flavor = .Unified})
	testing.expect(t, has_arg(uni_full[:], "--always-approve"), "Full mode passes --always-approve")

	uni_auto := grok_acp_argv(.Auto, nil, Grok_Cli_Info{path = "/opt/bin/grok", flavor = .Unified})
	testing.expect(t, !has_arg(uni_auto[:], "--always-approve"), "Auto mode falls back to Ask and omits --always-approve")
	uni_unset := grok_acp_argv(.Unset, nil, Grok_Cli_Info{path = "/opt/bin/grok", flavor = .Unified})
	testing.expect(t, has_arg(uni_unset[:], "--always-approve"), "Unset defaults to Full access and passes --always-approve")

	// ACP job setup sets yolo_mode for Full access and default (Unset), never Auto.
	job := Daemon_Job{acp = new(Acp_Run)}
	defer acp_run_free(&job)
	gs := Model_Spec{id = "grok-4.5", provider = .Grok}
	grok_acp_job_setup(&job, gs, .Auto)
	testing.expect(t, !job.acp.yolo_mode, "Auto must not enable yolo_mode")
	grok_acp_job_setup(&job, gs, .Unset)
	testing.expect(t, job.acp.yolo_mode, "Unset defaults to Full access and enables yolo_mode")
	grok_acp_job_setup(&job, gs, .Full)
	testing.expect(t, job.acp.yolo_mode, "Full enables yolo_mode")

	leg_acp := grok_acp_argv(.Ask, nil, Grok_Cli_Info{path = "/opt/bin/cursor-agent", flavor = .Cursor_Legacy})
	testing.expect(t, has_arg(leg_acp[:], "/opt/bin/cursor-agent"))
	testing.expect(t, has_arg(leg_acp[:], "acp"))

	// Remote headless argv for unified grok & legacy cursor-agent.
	spec := Model_Spec{id = "grok-4.5", provider = .Grok}
	rem_uni := grok_remote_argv(spec, "sid-99", "ship it", nil, .Full, .Unified)
	testing.expect(t, has_arg(rem_uni[:], "grok"))
	testing.expect(t, has_arg(rem_uni[:], "streaming-json"))
	testing.expect(t, has_arg(rem_uni[:], "--always-approve"))
	testing.expect(t, has_arg(rem_uni[:], "sid-99"))

	rem_auto := grok_remote_argv(spec, "", "check", nil, .Auto, .Unified)
	testing.expect(t, !has_arg(rem_auto[:], "--always-approve"), "remote Auto omits --always-approve")
	rem_leg_auto := grok_remote_argv(spec, "", "check", nil, .Auto, .Cursor_Legacy)
	testing.expect(t, !has_arg(rem_leg_auto[:], "-f"), "remote legacy Auto omits -f")

	rem_plan := grok_remote_argv(spec, "", "inspect", nil, .Plan, .Cursor_Legacy)
	testing.expect(t, has_arg(rem_plan[:], "cursor-agent"))
	testing.expect(t, has_arg(rem_plan[:], "stream-json"))
	testing.expect(t, has_arg(rem_plan[:], "plan"))
	testing.expect(t, !has_arg(rem_plan[:], "-f"))

	// Remote stream JSON parsing (init, thinking, assistant, tool calls, result, error).
	parse_one :: proc(line: string) -> (Stream_Event, bool) {
		v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if err != .None do return {}, false
		ev: Stream_Event
		ok := grok_parse_stream_obj(v.(json.Object), &ev, context.temp_allocator)
		return ev, ok
	}
	ev_init, ok_i := parse_one(`{"type":"system","subtype":"init","session_id":"g-sess-42"}`)
	testing.expect(t, ok_i && ev_init.session_id == "g-sess-42")

	ev_th, ok_th := parse_one(`{"type":"thinking","subtype":"delta","text":"Checking tests"}`)
	testing.expect(t, ok_th && ev_th.thinking_delta == "Checking tests")

	ev_txt, ok_t := parse_one(`{"type":"assistant","message":{"content":[{"type":"text","text":"All set."}]}}`)
	testing.expect(t, ok_t && ev_txt.text_delta == "All set.")

	ev_tool, ok_tl := parse_one(`{"type":"tool_call","subtype":"started","tool_call":{"readToolCall":{"args":{"path":"src/grok_build.odin"}}}}`)
	testing.expect(t, ok_tl && ev_tool.tool_use_count == 1 && strings.contains(ev_tool.tool_uses[0].label, "grok_build.odin"))

	ev_res, ok_r := parse_one(`{"type":"result","subtype":"success","session_id":"g-sess-42","result":"Done"}`)
	testing.expect(t, ok_r && ev_res.session_id == "g-sess-42" && ev_res.final_result_text == "Done")

	ev_err, ok_e := parse_one(`{"type":"result","is_error":true,"result":"rate limit exceeded"}`)
	testing.expect(t, ok_e && strings.contains(ev_err.error_text, "rate limit"))

	// Remote streaming live context usage extraction.
	used, win, mdl, uok := grok_stream_usage(`{"type":"result","model":"grok-4.5","usage":{"inputTokens":18000,"cacheReadTokens":4000,"outputTokens":900,"contextWindow":256000}}`)
	testing.expect(t, uok)
	testing.expect_value(t, used, i64(22000))
	testing.expect_value(t, win, i64(256000))
	testing.expect_value(t, mdl, "grok-4.5")
}

@(test)
test_grok_usage_billed_vs_estimated_and_limits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	now := i64(1_776_000_000)
	prices: Usage_Price_Table
	defer usage_price_table_destroy(&prices)
	usage_prices_parse(USAGE_PRICES_FIXTURE, &prices)
	g_usage_price_active = &prices
	defer g_usage_price_active = nil

	// 1. Grok updates.jsonl: billed costUsdTicks (10^10 ticks = $1) vs unticked estimate fallback + dedup.
	jsonl := `{"params":{"sessionId":"s1","_meta":{"agentTimestampMs":1776000000000},"update":{"sessionUpdate":"turn_completed","prompt_id":"p1","usage":{"inputTokens":20000,"cachedReadTokens":5000,"outputTokens":1000,"costUsdTicks":2500000000,"modelCalls":2,"modelUsage":{"grok-4.5":{"inputTokens":20000,"cachedReadTokens":5000,"outputTokens":1000,"costUsdTicks":2500000000}}}}}}` + "\n" +
		// Duplicate prompt_id/timestamp must be deduplicated.
		`{"params":{"sessionId":"s1","_meta":{"agentTimestampMs":1776000000000},"update":{"sessionUpdate":"turn_completed","prompt_id":"p1","usage":{"inputTokens":20000,"cachedReadTokens":5000,"outputTokens":1000,"costUsdTicks":2500000000,"modelCalls":2,"modelUsage":{"grok-4.5":{"inputTokens":20000,"cachedReadTokens":5000,"outputTokens":1000,"costUsdTicks":2500000000}}}}}}` + "\n" +
		// Turn without costUsdTicks -> estimated via LiteLLM list pricing.
		`{"params":{"sessionId":"s1","_meta":{"agentTimestampMs":1776000300000},"update":{"sessionUpdate":"turn_completed","prompt_id":"p2","usage":{"inputTokens":10000,"outputTokens":2000,"modelUsage":{"claude-sonnet-4-6":{"inputTokens":10000,"outputTokens":2000}}}}}}` + "\n"

	seen := make(Usage_Seen, 16, context.temp_allocator)
	b: Usage_Bucket
	usage_parse_grok_jsonl(jsonl, 0, &seen, &b, nil)
	testing.expect(t, math.abs(b.billed_cost_usd - 0.25) < 0.0001, fmt.tprintf("billed=%f", b.billed_cost_usd))
	testing.expect(t, b.estimated_cost_usd > 0.0, "unticked turn falls back to estimated_cost_usd")
	testing.expect(t, math.abs(b.cost_usd - (b.billed_cost_usd + b.estimated_cost_usd)) < 0.0001)
	testing.expect_value(t, b.input_tokens, i64(15000 + 10000)) // 20000 - 5000 cached + 10000
	testing.expect_value(t, b.cache_read_tokens, i64(5000))
	testing.expect_value(t, b.output_tokens, i64(3000))

	// 2. Cursor / Grok Build GetFilteredUsageEvents billed charges (totalCents / 100).
	ev_json := `{"usageEventsDisplay":[{"timestamp":1776000000000,"model":"composer-2.5","tokenUsage":{"inputTokens":8000,"outputTokens":1500,"cacheReadTokens":3000,"totalCents":42.5}}]}`
	b_ev: Usage_Bucket
	n_ev := usage_parse_cursor_billed_events(ev_json, 0, &seen, &b_ev, nil)
	testing.expect_value(t, n_ev, 1)
	testing.expect(t, math.abs(b_ev.billed_cost_usd - 0.425) < 0.0001)
	testing.expect(t, b_ev.estimated_cost_usd == 0.0)

	// 3. Plan limits: xAI Grok CLI billing proxy + Cursor GetCurrentPeriodUsage.
	pl_grok: Provider_Limits
	grok_billing := `{"config":{"creditUsagePercent":64.5,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_MONTHLY","start":"2026-04-01T00:00:00Z","end":"2026-05-01T00:00:00Z"}}}`
	testing.expect(t, limits_apply_grok_billing(&pl_grok, grok_billing, now))
	testing.expect_value(t, pl_grok.count, 1)
	testing.expect_value(t, string(pl_grok.windows[0].label_buf[:pl_grok.windows[0].label_len]), "Monthly")
	testing.expect(t, math.abs(pl_grok.windows[0].used_pct - 64.5) < 0.01)

	pl_cur: Provider_Limits
	cur_period := `{"billingCycleEnd":1777593600000,"planUsage":{"totalPercentUsed":48,"autoPercentUsed":32,"apiPercentUsed":12}}`
	testing.expect(t, limits_apply_cursor_period_usage(&pl_cur, cur_period, now))
	testing.expect_value(t, pl_cur.count, 3)
	testing.expect_value(t, string(pl_cur.windows[0].label_buf[:pl_cur.windows[0].label_len]), "Plan")
	testing.expect(t, math.abs(pl_cur.windows[0].used_pct - 48.0) < 0.01)

	// 4. Usage-limit error line detection for Grok Build.
	hit, _ := limit_scan_line(.Grok, `{"type":"result","is_error":true,"result":"Usage limit reached for your Grok Build plan."}`, now)
	testing.expect(t, hit.hit, "Grok usage limit detected")
}

@(test)
test_grok_accounts_and_remote_auth :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("%s/../build/test-homes/grok-acc-%d", #directory, os.get_pid())
	wl_remove_tree(dir)
	home := fmt.tprintf("%s/home", dir)
	diri := fmt.tprintf("%s/diri", dir)
	_ = os.make_directory_all(fmt.tprintf("%s/.grok", home))
	defer wl_remove_tree(dir)

	// Build two realistic fake OAuth auth.json payloads with JWT claims.
	make_grok_auth :: proc(email, sub, tok: string) -> string {
		hdr := base64.encode(transmute([]u8)string(`{"alg":"none"}`), base64.ENC_URL_TABLE, context.temp_allocator)
		pay := base64.encode(transmute([]u8)fmt.tprintf(`{{"email":"%s","sub":"%s"}}`, email, sub), base64.ENC_URL_TABLE, context.temp_allocator)
		jwt := fmt.tprintf("%s.%s.sig", strings.trim_right(hdr, "="), strings.trim_right(pay, "="))
		return fmt.tprintf(`{{"https://auth.x.ai::grok-cli":{{"oidc_issuer":"https://auth.x.ai","key":"%s","id_token":"%s"}}}}`, tok, jwt)
	}

	auth_work := make_grok_auth("work@acme.dev", "sub-work", "tok-work-1")
	auth_pers := make_grok_auth("me@personal.dev", "sub-pers", "tok-pers-2")

	id_w, em_w := accounts_grok_identity(transmute([]u8)auth_work)
	testing.expect_value(t, em_w, "work@acme.dev")
	testing.expect(t, len(id_w) > 0)

	// Also verify Cursor SDK auth.json fallback identity extraction.
	id_sdk, em_sdk := accounts_grok_identity(transmute([]u8)string(`{"apiKey":"key_test_1234567890","email":"sdk@cursor.dev"}`))
	testing.expect_value(t, em_sdk, "sdk@cursor.dev")
	testing.expect(t, len(id_sdk) > 0)

	// Write work account into active ~/.grok/auth.json, load Accounts_Store, add second slot & switch!
	active_path := fmt.tprintf("%s/.grok/auth.json", home)
	_ = os.write_entire_file(active_path, auth_work)

	s: Accounts_Store
	s.home = strings.clone(home)
	accounts_load(&s, diri)
	defer {
		accounts_clear(&s)
		delete(s.accounts)
		delete(s.dir)
		delete(s.home)
	}

	// Sign-in command uses GROK_HOME isolation (POSIX & PowerShell).
	cmd_posix := accounts_signin_text(.Grok, "/tmp/slot1", .Posix)
	testing.expect(t, strings.contains(cmd_posix, "GROK_HOME="), cmd_posix)
	cmd_ps := accounts_signin_text(.Grok, `C:\slot1`, .PowerShell)
	testing.expect(t, strings.contains(cmd_ps, "$env:GROK_HOME"), cmd_ps)

	// Add a second Grok account slot and populate its auth.json, then activate it.
	slot_id, _, ok_add := accounts_add(&s, .Grok)
	testing.expect(t, ok_add && len(slot_id) > 0)
	slot_dir := fmt.tprintf("%s/logins/grok/%s", diri, slot_id)
	_ = os.make_directory_all(slot_dir)
	_ = os.write_entire_file(fmt.tprintf("%s/auth.json", slot_dir), auth_pers)
	accounts_refresh(&s)

	// Activate the second account and verify ~/.grok/auth.json switched cleanly.
	a2 := accounts_find(&s, slot_id)
	testing.expect(t, a2 != nil)
	if a2 != nil {
		testing.expect(t, accounts_activate(&s, a2))
		raw, rerr := os.read_entire_file(active_path, context.temp_allocator)
		testing.expect(t, rerr == nil && strings.contains(string(raw), "tok-pers-2"))
	}

	// Remote auth resolution returns the Grok auth payload for SSH Sync_Auth.
	pay := remote_auth_resolve(&s, "gpu-box", .Grok)
	testing.expect(t, pay.mode == .Synced && len(pay.data) > 0 && strings.contains(string(pay.data), "tok-pers-2"))
}

// Visual headless Metal PNG capture for PR screenshots (DIRI_GROK_PNG=<dir>).
// Always runs frame layout checks in CI; only writes PNG files when DIRI_GROK_PNG is set.
@(test)
test_grok_build_visual_png :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin {
		return
	}
	defer free_all(context.temp_allocator)

	png, has_png := os.lookup_env("DIRI_GROK_PNG", context.allocator)
	defer if has_png do delete(png)
	if !has_png do return // opt-in headless render suite (fast CI, full Metal PNGs on demand)
	_ = os.make_directory_all(png)

	home := fmt.tprintf("%s/../build/test-homes/grok-vis-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer wl_remove_tree(home)

	old_home, had_home := os.lookup_env("HOME", context.allocator)
	defer {
		if had_home { os.set_env("HOME", old_home); delete(old_home) }
	}
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_set_gen.sub = .None
		g_app.settings_tab = .General
		g_app.dark_mode = true
		agent_defaults_reset_test()
	}

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init") do return

	saved_bank := models_bank_published()
	defer models_bank_publish(saved_bank)
	saved_limits := g_limits
	defer g_limits = saved_limits

	// Publish a realistic model catalog with Claude, Codex, Gemini, and Grok Build.
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	append(&per[.Claude], Model_Entry{id = "claude-opus-4-6", label = "Claude Opus 4.6", short = "Opus 4.6", provider = .Claude, listed = true, efforts = {.Low, .Medium, .High, .Max}, default_effort = .High})
	append(&per[.Claude], Model_Entry{id = "claude-sonnet-4-6", label = "Claude Sonnet 4.6", short = "Sonnet 4.6", provider = .Claude, listed = true, efforts = {.Low, .Medium, .High}})
	append(&per[.Codex], Model_Entry{id = "gpt-5.4", label = "GPT-5.4", short = "GPT-5.4", provider = .Codex, listed = true, efforts = {.Low, .Medium, .High, .XHigh}, default_effort = .Medium})
	append(&per[.Gemini], Model_Entry{id = "gemini-3.5-pro", label = "Gemini 3.5 Pro", short = "Gemini 3.5", provider = .Gemini, listed = true})
	append(&per[.Grok], Model_Entry{id = "grok-4.5", label = "Grok 4.5", short = "Grok 4.5", provider = .Grok, listed = true, efforts = {.Low, .Medium, .High, .XHigh}, default_effort = .High})
	append(&per[.Grok], Model_Entry{id = "composer-2.5", label = "Composer 2.5", short = "Composer 2.5", provider = .Grok, listed = true, efforts = {.Medium, .High}, default_effort = .Medium})
	st := [Agent_Provider]Model_Provider_Status{.Claude = .Ok, .Codex = .Ok, .Gemini = .Ok, .Grok = .Ok, .Acp = .Unavailable}
	vis_bank := model_bank_build(&per, st, diri_now_unix(), runtime.heap_allocator())
	models_bank_publish(vis_bank)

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

	// Populate realistic usage data: Grok Build (actual billed) + Claude/Codex (estimated).
	now := diri_now_unix()
	u := &g_app.usage_today
	u^ = {}
	u.scanned = true
	u.day_start_unix = (now / 86400) * 86400
	today_idx := USAGE_HISTORY_DAYS - 1
	for i in 0 ..< USAGE_HISTORY_DAYS {
		u.days[i].day_unix = u.day_start_unix - i64(today_idx - i) * 86400
	}

	add_sample :: proc(u: ^Usage_Today_Summary, day_idx: int, p: Usage_Provider, model: string, in_t, out_t, cr_t: i64, billed, est: f64) {
		b := Usage_Bucket{
			input_tokens       = in_t,
			output_tokens      = out_t,
			cache_read_tokens  = cr_t,
			cost_usd           = billed + est,
			billed_cost_usd    = billed,
			estimated_cost_usd = est,
			turns              = 6,
		}
		usage_bucket_add(&u.days[day_idx].by_provider[p], b)
		if day_idx == USAGE_HISTORY_DAYS - 1 {
			usage_bucket_add(&u.by_provider[p], b)
			usage_bucket_add(&u.total, b)
		}
		if len(model) > 0 {
			m_idx := -1
			for i in 0 ..< u.model_count {
				if u.models[i].provider == p && string(u.models[i].name_buf[:u.models[i].name_len]) == model {
					m_idx = i
					break
				}
			}
			if m_idx < 0 && u.model_count < USAGE_MAX_MODELS {
				m_idx = u.model_count
				u.model_count += 1
				u.models[m_idx].provider = p
				n := min(len(model), len(u.models[m_idx].name_buf))
				copy(u.models[m_idx].name_buf[:n], model[:n])
				u.models[m_idx].name_len = n
			}
			if m_idx >= 0 {
				u.models[m_idx].days_cost[day_idx] += billed + est
				u.models[m_idx].days_billed[day_idx] += billed
				u.models[m_idx].days_estimated[day_idx] += est
				u.models[m_idx].days_toks[day_idx] += in_t + out_t + cr_t
			}
		}
	}

	// 7-day trend with Grok Build actual billed charges + Claude/Codex token estimates.
	for d in 0 ..< 7 {
		idx := today_idx - d
		scale := 1.0 - f64(d) * 0.08
		add_sample(u, idx, .Grok, "grok-4.5", i64(280_000 * scale), i64(42_000 * scale), i64(190_000 * scale), 3.40 * scale, 0.0)
		add_sample(u, idx, .Grok, "composer-2.5", i64(140_000 * scale), i64(19_000 * scale), i64(85_000 * scale), 1.45 * scale, 0.0)
		add_sample(u, idx, .Claude, "claude-opus-4-6", i64(310_000 * scale), i64(38_000 * scale), i64(420_000 * scale), 0.0, 4.85 * scale)
		add_sample(u, idx, .Codex, "gpt-5.4", i64(180_000 * scale), i64(24_000 * scale), i64(90_000 * scale), 0.0, 1.90 * scale)
	}
	u.today_hours[9][.Grok] = Usage_Bucket{input_tokens = 120_000, output_tokens = 18_000, cost_usd = 1.60, billed_cost_usd = 1.60}
	u.today_hours[11][.Claude] = Usage_Bucket{input_tokens = 160_000, output_tokens = 22_000, cost_usd = 2.45, estimated_cost_usd = 2.45}
	u.today_hours[13][.Grok] = Usage_Bucket{input_tokens = 190_000, output_tokens = 28_000, cost_usd = 2.15, billed_cost_usd = 2.15}
	u.today_hours[14][.Codex] = Usage_Bucket{input_tokens = 110_000, output_tokens = 16_000, cost_usd = 1.35, estimated_cost_usd = 1.35}
	u.today_hours[16][.Grok] = Usage_Bucket{input_tokens = 110_000, output_tokens = 15_000, cost_usd = 1.10, billed_cost_usd = 1.10}
	usage_refresh_label(u)

	// Populate live plan limits for Claude, Codex, and Grok Build.
	g_limits = {}
	g_limits.claude.checked_at = now
	limits_set_window(&g_limits.claude, "5h", "5-hour", 38, now + 3 * 3600, false)
	limits_set_window(&g_limits.claude, "7d", "Weekly", 54, now + 4 * 86400, false)
	g_limits.codex.checked_at = now
	limits_set_window(&g_limits.codex, "primary", "5-hour", 22, now + 4 * 3600, false)
	g_limits.grok.checked_at = now
	limits_set_window(&g_limits.grok, "totalPercentUsed", "Plan", 62, now + 12 * 86400, false)
	limits_set_window(&g_limits.grok, "autoPercentUsed", "Grok / Auto", 41, now + 12 * 86400, false)

	// 1 & 2. Model Picker showing Grok Build + Grok logo + reasoning effort (dark & light).
	model_select_id(&g_app, "grok-4.5")
	effort_select(.Grok, .High)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{
		id           = ID_MODE_MENU,
		kind         = .Dropdown,
		roving_count = i32(len(model_catalog_slice())),
		roving_index = i32(model_row_by_id("grok-4.5")),
	})
	model_line_open(0, 0)
	settle(&f)
	shot(&f, png, "01-model-picker-dark")

	g_app.dark_mode = false
	settle(&f)
	shot(&f, png, "02-model-picker-light")
	g_app.dark_mode = true
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)

	// 3. Usage popover showing Grok Build row (actual billed) + Claude/Codex (~est.) + Grok Build plan limits.
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_USAGE_POPOVER, kind = .Dropdown})
	settle(&f)
	shot(&f, png, "03-usage-popover-dark")
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)

	// 4 & 5. Settings > Usage showing Grok Build + actual billed vs estimated split (dark & light).
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	g_app.settings_tab = .Usage
	g_app.usage_view.range_mode = 1
	settle(&f)
	shot(&f, png, "04-settings-usage-dark")

	g_app.dark_mode = false
	settle(&f)
	shot(&f, png, "05-settings-usage-light")
	g_app.dark_mode = true

	// 6. Settings > General > Agents scrolled to Grok Build unified CLI diagnostics.
	agent_defaults_set_model(.Grok, "grok-4.5")
	effort_select(.Grok, .High)
	agent_diag_set_test(.Claude, Agent_Diag{state = .Ready, path = "/Users/dev/.local/bin/claude", version = "2.1.48"})
	agent_diag_set_test(.Codex, Agent_Diag{state = .Ready, path = "/opt/homebrew/bin/codex", version = "0.42.0"})
	agent_diag_set_test(.Gemini, Agent_Diag{state = .Ready, path = "/Users/dev/.local/bin/agy", version = "1.8.0"})
	agent_diag_set_test(.Grok, Agent_Diag{state = .Ready, path = "/Users/dev/.local/bin/grok", version = "grok 1.4.2"})
	g_app.settings_tab = .General
	settings_open_sub(&g_app, .Agents)
	settle(&f, 5)
	g_app.settings_scroll.offset = 760
	settle(&f)
	shot(&f, png, "06-settings-agents-dark")
	g_app.settings_scroll.offset = 0

	// 7. Settings > Accounts showing Grok Build account profiles + live plan bar.
	saved_acc := g_accounts_view.store
	g_accounts_view.store = {}
	defer {
		accounts_clear(&g_accounts_view.store)
		delete(g_accounts_view.store.accounts)
		g_accounts_view.store = saved_acc
	}
	append(&g_accounts_view.store.accounts, Account{
		id = strings.clone("cl-1"), provider = .Claude, name = strings.clone("dev@example.com"),
		has_login = true,
	})
	append(&g_accounts_view.store.accounts, Account{
		id = strings.clone("cx-1"), provider = .Codex, name = strings.clone("dev@acme.io"),
		has_login = true,
	})
	append(&g_accounts_view.store.accounts, Account{
		id = strings.clone("gk-1"), provider = .Grok, name = strings.clone("dev@acme.io"),
		has_login = true,
	})
	append(&g_accounts_view.store.accounts, Account{
		id = strings.clone("gk-2"), provider = .Grok, name = strings.clone("dev@x.ai"),
		has_login = true,
	})
	g_accounts_view.store.active[.Claude] = strings.clone("cl-1")
	g_accounts_view.store.active[.Codex] = strings.clone("cx-1")
	g_accounts_view.store.active[.Grok] = strings.clone("gk-1")
	g_set_gen.sub = .None
	g_app.settings_tab = .Accounts
	settle(&f)
	shot(&f, png, "07-settings-accounts-dark")

	// 8. Composer with Grok 4.5 + Permissions menu open showing interactive "Ask first" enabled.
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	model_select_id(&g_app, "grok-4.5")
	g_app.client.state.perm_default = .Ask
	settle(&f, 5)
	g_perm_ui.menu_open = true
	settle(&f)
	shot(&f, png, "08-composer-permissions-dark")
	g_perm_ui.menu_open = false
}
