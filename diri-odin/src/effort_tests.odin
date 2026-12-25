package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

EFFORT_FIXTURE_CLAUDE_INIT :: `{"type":"control_response","response":{"subtype":"success","request_id":"diri-models","response":{"models":[{"value":"opus","resolvedModel":"claude-opus-5-5","displayName":"Opus 5.5","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},{"value":"claude-haiku-4-5-20251001","resolvedModel":"claude-haiku-4-5-20251001","displayName":"Haiku 4.5","overflow":true}]}}}`

EFFORT_FIXTURE_CODEX_CACHE :: `{"models":[{"slug":"gpt-6.3-astra","display_name":"GPT-6.3-Astra","visibility":"list","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"},{"effort":"max"},{"effort":"ultra"},{"effort":"persistent"}]},{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list","default_reasoning_level":"low","supported_reasoning_levels":[{"effort":"low","description":"x"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"},{"effort":"max"},{"effort":"ultra"},{"effort":"bogus"}]}]}`

@(test)
test_effort_parse_claude_levels :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	es := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	testing.expect(t, models_parse_claude_init(EFFORT_FIXTURE_CLAUDE_INIT, &es, context.temp_allocator))
	opus, ok := entry_find(es[:], "claude-opus-5-5")
	testing.expect(t, ok && opus.efforts == Effort_Set{.Low, .Medium, .High, .XHigh, .Max})
	haiku, ok2 := entry_find(es[:], "claude-haiku-4-5-20251001")
	testing.expect(t, ok2 && haiku.efforts == {}) // no supportsEffort: no levels, never assumed
}

@(test)
test_effort_parse_codex_levels :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	es := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	testing.expect(t, models_parse_codex_cache(EFFORT_FIXTURE_CODEX_CACHE, &es, context.temp_allocator))
	testing.expect_value(t, len(es), 2)
	astra, ok_a := entry_find(es[:], "gpt-6.3-astra")
	testing.expect(t, ok_a && astra.efforts == Effort_Set{.Low, .Medium, .High, .XHigh, .Max, .Ultra, .Persistent})
	sol, ok_s := entry_find(es[:], "gpt-6.2-sol")
	testing.expect(t, ok_s && sol.efforts == Effort_Set{.Low, .Medium, .High, .XHigh, .Max, .Ultra})
}

@(test)
test_effort_agy_variants :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	es := make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
	testing.expect(t, models_parse_agy_list(MODEL_FIXTURE_AGY_MODELS, &es, context.temp_allocator))
	neon, ok := entry_find(es[:], "gemini-4-neon-high")
	testing.expect(t, ok && neon.efforts == Effort_Set{.Low, .High, .XHigh} && neon.default_effort == .High)
	testing.expect_value(t, neon.label, "Gemini 4 Neon")
	hyd, ok2 := entry_find(es[:], "gemini-4-hydrogen-high")
	testing.expect(t, ok2 && hyd.efforts == {} && hyd.label == "Gemini 4 Hydrogen (High)") // one variant: nothing to choose
	spec := model_spec_by_id("gemini-4-neon-high")
	testing.expect_value(t, model_effort_variant_id(spec, .Low), "gemini-4-neon-low")
	testing.expect_value(t, model_effort_variant_id(spec, .Default), "gemini-4-neon-high")
	testing.expect_value(t, model_effort_variant_id(spec, .Max), "gemini-4-neon-high") // not offered
}

@(test)
test_effort_cache_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	per: [Agent_Provider][dynamic]Model_Entry
	status: [Agent_Provider]Model_Provider_Status
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
	models_parse_claude_init(EFFORT_FIXTURE_CLAUDE_INIT, &per[.Claude], context.temp_allocator)
	models_parse_agy_list(MODEL_FIXTURE_AGY_MODELS, &per[.Gemini], context.temp_allocator)
	b := model_bank_build(&per, status, 1234, context.temp_allocator)
	b2, ok := models_cache_decode(models_cache_encode(b, context.temp_allocator), context.temp_allocator)
	testing.expect(t, ok && b2.count == b.count && b2.fetched_at == 1234)
	if ok {
		for i in 0 ..< b.count {
			testing.expect(t, b2.specs[i].efforts == b.specs[i].efforts && b2.specs[i].default_effort == b.specs[i].default_effort)
		}
	}
	// A version 1 cache (no levels) still loads, but is due for a refresh.
	v1 := `{"version":1,"fetched_at":99,"providers":{"claude":{"status":"ok","models":[{"id":"claude-opus-5-5","label":"Claude Opus 5.5","short":"Opus 5.5","listed":true}]}}}`
	b3, ok3 := models_cache_decode(v1, context.temp_allocator)
	testing.expect(t, ok3 && b3.count == 1 && b3.fetched_at == 0)
}

@(test)
test_effort_argv :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	has :: proc(argv: [dynamic]cstring, a, b: string) -> bool {
		for i in 0 ..< len(argv) - 2 {
			if string(argv[i]) == a && string(argv[i + 1]) == b do return true
		}
		return false
	}
	spec := Model_Spec{id = "claude-opus-5-5", provider = .Claude, efforts = {.Low, .High}, effort = .High}
	testing.expect(t, has(build_provider_argv(spec, "", "hi"), "--effort", "high"))
	spec.effort = .Default
	for a in build_provider_argv(spec, "", "hi") do if a != nil do testing.expect(t, string(a) != "--effort")
	cx := Model_Spec{id = "gpt-6.2-sol", provider = .Codex, efforts = {.Low, .XHigh}, effort = .XHigh}
	testing.expect(t, has(build_provider_argv(cx, "", "hi"), "-c", `model_reasoning_effort="xhigh"`))
	testing.expect(t, has(build_provider_argv(cx, "sid-1", "hi"), "-c", `model_reasoning_effort="xhigh"`))
	// The daemon never forwards a level the model does not offer.
	testing.expect_value(t, effort_clamp(cx, .Max), Effort_Level.Default)
	testing.expect_value(t, model_trigger_label(Model_Spec{label = "GPT"}, nil), "GPT")
	_ = strings.contains
}

@(test)
test_effort_codex_astra_persistent :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	prev_sel := effort_selected(.Codex)
	defer effort_select(.Codex, prev_sel)

	// Wire/parse/label round-trip for Persistent.
	lv, ok_p := effort_parse("persistent")
	testing.expect(t, ok_p && lv == .Persistent)
	lv2, ok_p2 := effort_parse("  PERSISTENT ")
	testing.expect(t, ok_p2 && lv2 == .Persistent)
	testing.expect_value(t, effort_wire(.Persistent), "persistent")
	testing.expect_value(t, effort_label(.Persistent), "Persistent")

	// Model catalog cache round-trip preserves gpt-6.3-astra + Persistent.
	per: [Agent_Provider][dynamic]Model_Entry
	status: [Agent_Provider]Model_Provider_Status
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
	testing.expect(t, models_parse_codex_cache(EFFORT_FIXTURE_CODEX_CACHE, &per[.Codex], context.temp_allocator))
	status[.Codex] = .Ok
	b := model_bank_build(&per, status, 4242, context.temp_allocator)
	b2, ok_dec := models_cache_decode(models_cache_encode(b, context.temp_allocator), context.temp_allocator)
	testing.expect(t, ok_dec && b2 != nil && b2.count == 2)
	if ok_dec && b2 != nil && b2.count >= 2 {
		astra := b2.specs[0]
		sol := b2.specs[1]
		testing.expect_value(t, astra.id, "gpt-6.3-astra")
		testing.expect_value(t, astra.label, "GPT-6.3-Astra")
		testing.expect(t, .Persistent in astra.efforts)
		testing.expect(t, .Persistent not_in sol.efforts)

		// Clamping: Persistent allowed on gpt-6.3-astra, clamped to Default on gpt-6.2-sol.
		testing.expect_value(t, effort_clamp(astra, .Persistent), Effort_Level.Persistent)
		testing.expect_value(t, effort_clamp(sol, .Persistent), Effort_Level.Default)

		// Option order puts Persistent at the top after Ultra.
		opts: [16]Effort_Level
		n := effort_options(astra, &opts)
		testing.expect_value(t, n, 8) // Default + 7 levels
		testing.expect_value(t, opts[n - 2], Effort_Level.Ultra)
		testing.expect_value(t, opts[n - 1], Effort_Level.Persistent)

		// Stepping up from Ultra lands on Persistent and stops; stepping down returns to Ultra.
		effort_select(.Codex, .Ultra)
		next, ch := effort_step(&g_app, astra, 1)
		testing.expect(t, ch && next == .Persistent)
		testing.expect_value(t, model_trigger_label(astra, nil), "GPT-6.3-Astra · Persistent")
		_, ch_top := effort_step(&g_app, astra, 1)
		testing.expect(t, !ch_top)
		back, ch_dn := effort_step(&g_app, astra, -1)
		testing.expect(t, ch_dn && back == .Ultra)

		// Codex CLI argv + app-server job forwarding for gpt-6.3-astra at Persistent.
		astra.effort = .Persistent
		has_flag :: proc(argv: [dynamic]cstring, a, b: string) -> bool {
			for i in 0 ..< len(argv) - 2 {
				if string(argv[i]) == a && string(argv[i + 1]) == b do return true
			}
			return false
		}
		testing.expect(t, has_flag(build_provider_argv(astra, "", "hi"), "-c", `model_reasoning_effort="persistent"`))
		testing.expect(t, has_flag(build_provider_argv(astra, "sid-9", "hi"), "-c", `model_reasoning_effort="persistent"`))

		d: Daemon
		job: Daemon_Job
		codex_server_job_begin(&d, &job, astra, "hi", "hi", "/tmp", nil, .Ask)
		testing.expect(t, job.codex != nil)
		if job.codex != nil {
			testing.expect_value(t, job.codex.model, "gpt-6.3-astra")
			testing.expect_value(t, job.codex.effort, "persistent")
			delete(job.codex.cwd)
			delete(job.codex.prompt)
			delete(job.codex.fresh_prompt)
			delete(job.codex.model)
			delete(job.codex.effort)
			delete(job.codex.images)
			delete(job.codex.load_sid)
			free(job.codex)
		}
	}

	// Picker search query parses "persistent" and "persist".
	n1, lv1, has1 := picker_parse_query("astra persistent")
	testing.expect(t, has1 && n1 == "astra" && lv1 == .Persistent)
	n2, lv2_q, has2 := picker_parse_query("gpt-6.3-astra persist")
	testing.expect(t, has2 && n2 == "gpt-6.3-astra" && lv2_q == .Persistent)

	// Pi fallback & pricing effort suffix strip.
	testing.expect_value(t, pi_effort_wire(.Persistent), "xhigh")
	testing.expect_value(t, usage_price_strip_effort("gpt-6.3-astra-persistent"), "gpt-6.3-astra")
	testing.expect_value(t, usage_price_strip_effort("gpt-6.3-astra-ultra"), "gpt-6.3-astra")

	// models_codex_cache_newer detects when ~/.codex/models_cache.json is newer than fetched_at.
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	tmp_home := fmt.aprintf("%s/../build/test-homes/codex-cache-newer-%d", #directory, os.get_pid())
	wl_remove_tree(tmp_home)
	_ = os.make_directory_all(fmt.tprintf("%s/.codex", tmp_home))
	defer {wl_remove_tree(tmp_home); delete(tmp_home)}
	os.set_env("HOME", tmp_home)
	testing.expect(t, !models_codex_cache_newer(100), "missing cache is not newer")
	_ = os.write_entire_file(fmt.tprintf("%s/.codex/models_cache.json", tmp_home), string(EFFORT_FIXTURE_CODEX_CACHE))
	now_s := time.to_unix_seconds(time.now())
	testing.expect(t, models_codex_cache_newer(now_s - 600), "fresh codex cache beats older fetched_at")
	testing.expect(t, !models_codex_cache_newer(now_s + 600), "older codex cache does not beat newer fetched_at")
}

ASTRA_PERSISTENT_PNG_OUT :: #config(ASTRA_PERSISTENT_PNG_OUT, "")

@(test)
test_codex_astra_persistent_png :: proc(t: ^testing.T) {
	if len(ASTRA_PERSISTENT_PNG_OUT) == 0 do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	home := fmt.aprintf("%s/../build/test-homes/astra-persistent-png-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()

	saved_bank := models_bank_published()
	saved_model := strings.clone(model_selected_id())
	saved_eff := effort_selected(.Codex)
	saved_png := g_sc.png
	g_sc.png = ASTRA_PERSISTENT_PNG_OUT
	defer {
		g_sc.png = saved_png
		models_bank_publish(saved_bank)
		model_select_id(&g_app, saved_model)
		delete(saved_model)
		effort_select(.Codex, saved_eff)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		g_app.dark_mode = true
	}

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return

	// Publish a bank with real Claude + Codex (GPT-6.3-Astra w/ Persistent) + Gemini fixtures.
	per: [Agent_Provider][dynamic]Model_Entry
	status: [Agent_Provider]Model_Provider_Status
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
	status[.Claude] = models_parse_claude_init(EFFORT_FIXTURE_CLAUDE_INIT, &per[.Claude], context.temp_allocator) ? .Ok : .Empty
	status[.Codex] = models_parse_codex_cache(EFFORT_FIXTURE_CODEX_CACHE, &per[.Codex], context.temp_allocator) ? .Ok : .Empty
	status[.Gemini] = models_parse_agy_list(MODEL_FIXTURE_AGY_MODELS, &per[.Gemini], context.temp_allocator) ? .Ok : .Empty
	bank := model_bank_build(&per, status, 1, runtime.heap_allocator())
	models_bank_publish(bank)
	defer free(bank, runtime.heap_allocator())

	open_picker :: proc() {
		g_app.beh.overlay_count = 0
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(model_catalog_slice())), roving_index = i32(model_row_by_id(model_selected_id()))})
		model_line_open(0, 0)
		sc_settle(30)
	}
	typed :: proc(s: string) {
		ev := Event{kind = .Text, text_len = i32(len(s))}
		copy(ev.text[:], s)
		sc_frame(ev)
		sc_settle(5)
	}

	for dark in ([2]bool{true, false}) {
		g_app.dark_mode = dark
		mode := dark ? "dark" : "light"

		// 1. Model picker open with GPT-6.3-Astra selected at Persistent.
		model_select_id(&g_app, "gpt-6.3-astra")
		effort_select(.Codex, .Persistent)
		open_picker()
		sc_shot(fmt.tprintf("astra-persistent-levels-%s", mode))

		// 2. Search "astra persistent" showing GPT-6.3-Astra with inline Persistent tag.
		open_picker()
		typed("astra persistent")
		sc_shot(fmt.tprintf("astra-persistent-search-%s", mode))
	}
}

// A level belongs to the model it was picked for: the provider's other models keep theirs, and
// setting the provider's (Settings › Agents) moves them all. The file keeps both, and one written
// before models had their own still reads.
@(test)
test_effort_per_model :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lv := Effort_Set{.Low, .Medium, .High, .Max}
	opus := Model_Spec{id = "claude-opus-5-5", provider = .Claude, efforts = lv}
	haiku := Model_Spec{id = "claude-haiku-4-5", provider = .Claude, efforts = lv}
	gpt := Model_Spec{id = "gpt-6.2-sol", provider = .Codex, efforts = lv}
	effort_clear()
	effort_decode(`{"claude":"medium"}`)
	testing.expect_value(t, effort_for_spec(opus), Effort_Level.Medium)
	effort_choose(opus, .Max)
	effort_choose(haiku, .Default)
	effort_choose(gpt, .High)
	testing.expect_value(t, effort_for_spec(opus), Effort_Level.Max)
	testing.expect_value(t, effort_for_spec(haiku), Effort_Level.Default)
	testing.expect_value(t, effort_selected(.Claude), Effort_Level.Medium)
	text := effort_encode()
	effort_clear()
	testing.expect_value(t, effort_for_spec(opus), Effort_Level.Default)
	effort_decode(text)
	testing.expect_value(t, effort_for_spec(opus), Effort_Level.Max)
	testing.expect_value(t, effort_for_spec(haiku), Effort_Level.Default) // Default, chosen, beats the provider's Medium
	effort_select(.Claude, .Low)
	testing.expect_value(t, effort_for_spec(opus), Effort_Level.Low)
	testing.expect_value(t, effort_for_spec(haiku), Effort_Level.Low)
	testing.expect_value(t, effort_for_spec(gpt), Effort_Level.High)
	// Full: the oldest choice makes room.
	for i in 0 ..< EFFORT_MODELS_CAP do effort_choose({id = fmt.tprintf("acp:x/%d", i), provider = .Acp, efforts = lv}, .High)
	testing.expect_value(t, effort_for_spec(gpt), Effort_Level.Default)
	effort_clear()
}
