package diri

import "core:strings"
import "core:testing"

EFFORT_FIXTURE_CLAUDE_INIT :: `{"type":"control_response","response":{"subtype":"success","request_id":"diri-models","response":{"models":[{"value":"opus","resolvedModel":"claude-opus-5-5","displayName":"Opus 5.5","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},{"value":"claude-haiku-4-5-20251001","resolvedModel":"claude-haiku-4-5-20251001","displayName":"Haiku 4.5","overflow":true}]}}}`

EFFORT_FIXTURE_CODEX_CACHE :: `{"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list","default_reasoning_level":"low","supported_reasoning_levels":[{"effort":"low","description":"x"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"},{"effort":"max"},{"effort":"ultra"},{"effort":"bogus"}]}]}`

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
	testing.expect_value(t, len(es), 1)
	if len(es) == 1 do testing.expect(t, es[0].efforts == Effort_Set{.Low, .Medium, .High, .XHigh, .Max, .Ultra})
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
	testing.expect_value(t, model_trigger_label(Model_Spec{label = "GPT"}), "GPT")
	_ = strings.contains
}
