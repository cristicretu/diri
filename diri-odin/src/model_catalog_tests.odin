package diri

import "core:strings"
import "core:testing"

// Fixtures: trimmed copies of real output from each source (claude 2.1 initialize response,
// ~/.codex/models_cache.json, `agy models`). Tests use only these, never the machine's CLIs.

MODEL_FIXTURE_CLAUDE_INIT :: `{"type":"system","subtype":"hook_started","hook_name":"SessionStart:startup"}
{"type":"control_response","response":{"subtype":"success","request_id":"diri-models","response":{"models":[{"value":"default","resolvedModel":"claude-opus-5-5","displayName":"Default (recommended)","description":"Opus 5.5 · Best for everyday, complex tasks"},{"value":"opus","resolvedModel":"claude-opus-5-5","displayName":"Opus 5.5","description":"For complex work and everyday tasks"},{"value":"fable","resolvedModel":"claude-fable-5-2","displayName":"Fable 5.2","description":"For your toughest challenges"},{"value":"sonnet","resolvedModel":"claude-sonnet-5-5","displayName":"Sonnet 5.5","description":"Most efficient for simpler tasks"},{"value":"haiku","resolvedModel":"claude-haiku-5-5","displayName":"Haiku 5.5","description":"Fastest for quick answers"},{"value":"claude-fable-5-1","resolvedModel":"claude-fable-5-1","displayName":"Fable 5.1","description":"Most capable for your hardest and longest-running tasks","overflow":true},{"value":"claude-haiku-4-5-20251001","resolvedModel":"claude-haiku-4-5-20251001","displayName":"Haiku 4.5","description":"Fastest for quick answers","overflow":true},{"value":"claude-sonnet-5","resolvedModel":"claude-sonnet-5","displayName":"Sonnet 5","description":"Efficient for routine tasks","overflow":true}],"claude_code_version":"2.1.337"},"pending_permission_requests":[],"pending_user_dialog_requests":[]}}
`

MODEL_FIXTURE_CODEX_CACHE :: `{"fetched_at":"2026-12-07T20:16:59.698400Z","models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list","priority":1,"additional_speed_tiers":["fast","ultrafast"],"service_tiers":[{"id":"priority","name":"Fast","description":"2x speed, increased usage"},{"id":"ultrafast","name":"Ultrafast","description":"The fastest available responses for latency-sensitive work."}]},{"slug":"gpt-6.2-astra","display_name":"GPT-6.2-Astra","visibility":"list","priority":2,"additional_speed_tiers":["fast"],"service_tiers":[{"id":"priority","name":"Fast","description":"2x speed, increased usage"}]},{"slug":"gpt-6.1-terra","display_name":"GPT-6.1 Terra","visibility":"list","priority":3},{"slug":"gpt-reserve","display_name":"GPT-Reserve","visibility":"hide","priority":4},{"slug":"gpt-6.1-sol","display_name":"GPT-6.1-Sol","visibility":"list","priority":5},{"slug":"gpt-6-astra","display_name":"GPT-6-Astra","visibility":"list","priority":6},{"slug":"codex-auto-review","display_name":"Codex Auto Review","visibility":"hide","priority":12}]}`

MODEL_FIXTURE_AGY_MODELS :: "Fetching available models...\n" +
	"gemini-4-neon-high\tGemini 4 Neon (High)\n" +
	"gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)\n" +
	"gemini-4-neon-low\tGemini 4 Neon (Low)\n" +
	"gemini-4-carbon-medium\tGemini 4 Carbon (Medium)\n" +
	"gemini-4-carbon-high\tGemini 4 Carbon (High)\n" +
	"gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n" +
	"gemini-pro-orchestrator-neon\tOrchestrator (Neon)\n" +
	"gemini-pro-orchestrator\tOrchestrator (Carbon)\n" +
	"claude-opus-5-5-high\tClaude Opus 5.5 (High)\n"

// The catalog every test build starts with: the fixtures above, through the real parsers.
models_fixture_bank :: proc(allocator := context.allocator) -> ^Model_Bank {
	per: [Agent_Provider][dynamic]Model_Entry
	status: [Agent_Provider]Model_Provider_Status
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
	status[.Claude] = models_parse_claude_init(MODEL_FIXTURE_CLAUDE_INIT, &per[.Claude], context.temp_allocator) ? .Ok : .Empty
	status[.Codex] = models_parse_codex_cache(MODEL_FIXTURE_CODEX_CACHE, &per[.Codex], context.temp_allocator) ? .Ok : .Empty
	status[.Gemini] = models_parse_agy_list(MODEL_FIXTURE_AGY_MODELS, &per[.Gemini], context.temp_allocator) ? .Ok : .Empty
	return model_bank_build(&per, status, 1, allocator)
}

entry_find :: proc(es: []Model_Entry, id: string) -> (Model_Entry, bool) {
	for e in es do if e.id == id do return e, true
	return {}, false
}

@(test)
test_models_parse_claude_init :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	es := make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
	testing.expect(t, models_parse_claude_init(MODEL_FIXTURE_CLAUDE_INIT, &es, context.temp_allocator))
	_, has_default := entry_find(es[:], "default")
	testing.expect(t, !has_default, "the `default` pseudo-entry is not a model")
	opus, ok := entry_find(es[:], "claude-opus-5-5")
	testing.expect(t, ok && opus.listed && opus.label == "Claude Opus 5.5" && opus.short == "Opus 5.5")
	alias, ok_a := entry_find(es[:], "opus")
	testing.expect(t, ok_a && !alias.listed && alias.label == "Claude Opus 5.5", "short alias names its resolved model, unlisted")
	old, ok_o := entry_find(es[:], "claude-haiku-4-5-20251001")
	testing.expect(t, ok_o && old.listed && old.more, "overflow models are offered, apart from the others")
	listed, more := 0, 0
	for e in es {
		if e.listed && !e.more do listed += 1
		if e.more do more += 1
	}
	testing.expect_value(t, listed, 4) // opus, fable, sonnet, haiku
	testing.expect_value(t, more, 3)

	none := make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	testing.expect(t, !models_parse_claude_init(`{"type":"system"}`, &none, context.temp_allocator))
	testing.expect(t, !models_parse_claude_init("", &none, context.temp_allocator))
	testing.expect_value(t, len(none), 0)
}

// Claude Code lists one Opus and one Sonnet; Diri offers 5.6 and 5.5 of each, whichever it lists.
@(test)
test_models_claude_keeps_both_versions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	INIT :: `{"type":"control_response","response":{"response":{"models":[{"value":"default","resolvedModel":"claude-opus-VO","displayName":"Default (recommended)"},{"value":"opus","resolvedModel":"claude-opus-VO","displayName":"Opus","supportsEffort":true,"supportedEffortLevels":["low","max"]},{"value":"sonnet","resolvedModel":"claude-sonnet-VS","displayName":"Sonnet","supportsEffort":true,"supportedEffortLevels":["high"]},{"value":"haiku","resolvedModel":"claude-haiku-5-5","displayName":"Haiku"}],"account":{"subscriptionType":"PLAN","apiProvider":"API"}}}}`
	listed :: proc(opus, sonnet, plan, api: string) -> []Model_Entry {
		text := string(INIT)
		for r in ([4][2]string{{"VO", opus}, {"VS", sonnet}, {"PLAN", plan}, {`"API"`, strings.concatenate({`"`, api, `"`}, context.temp_allocator)}}) do text, _ = strings.replace_all(text, r[0], r[1], context.temp_allocator)
		all := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
		models_parse_claude_init(text, &all, context.temp_allocator)
		out := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
		for e in all do if e.listed do append(&out, e)
		return out[:]
	}
	WANT := [5][3]string{
		{"claude-opus-5-6", "Claude Opus 5.6", "Opus 5.6"}, {"claude-opus-5-5", "Claude Opus 5.5", "Opus 5.5"},
		{"claude-sonnet-5-6", "Claude Sonnet 5.6", "Sonnet 5.6"}, {"claude-sonnet-5-5", "Claude Sonnet 5.5", "Sonnet 5.5"},
		{"claude-haiku-5-5", "Claude Haiku", "Haiku"},
	}
	for v in ([4][2]string{{"5-5", "5-5"}, {"5-6", "5-6"}, {"5-6", "5-5"}, {"5-5", "5-6"}}) {
		es := listed(v[0], v[1], "Claude Max", "firstParty")
		testing.expect_value(t, len(es), len(WANT))
		if len(es) != len(WANT) do continue
		for w, i in WANT do testing.expectf(t, es[i].id == w[0] && es[i].label == w[1] && es[i].short == w[2], "%v: %d is %v", v, i, es[i])
		testing.expect(t, es[0].efforts == Effort_Set{.Low, .Max} && es[1].efforts == es[0].efforts)
		testing.expect(t, es[2].efforts == Effort_Set{.High} && es[3].efforts == es[2].efforts)
	}
	testing.expect_value(t, len(listed("5-5", "5-5", "Claude Enterprise", "firstParty")), 3) // 5.6 is the admin's to turn on
	testing.expect_value(t, len(listed("5-6", "5-6", "Claude Enterprise", "firstParty")), 5)
	testing.expect_value(t, len(listed("5-5", "5-5", "", "vertex")), 3)
	testing.expect_value(t, len(listed("5", "5", "Claude Max", "firstParty")), 3)
}

@(test)
test_models_parse_codex_cache :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	es := make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
	testing.expect(t, models_parse_codex_cache(MODEL_FIXTURE_CODEX_CACHE, &es, context.temp_allocator))
	testing.expect_value(t, len(es), 7)
	sol, ok := entry_find(es[:], "gpt-6.2-sol")
	testing.expect(t, ok && sol.listed && sol.label == "GPT-6.2-Sol" && sol.provider == .Codex)
	hidden, ok_h := entry_find(es[:], "gpt-reserve")
	testing.expect(t, ok_h && !hidden.listed, "visibility=hide stays out of the picker")
	none := make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	testing.expect(t, !models_parse_codex_cache("not json", &none, context.temp_allocator))
	testing.expect(t, !models_parse_codex_cache(`{"models":[]}`, &none, context.temp_allocator))
}

@(test)
test_models_parse_agy_list :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	es := make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
	testing.expect(t, models_parse_agy_list(MODEL_FIXTURE_AGY_MODELS, &es, context.temp_allocator))
	testing.expect_value(t, len(es), 9) // the "Fetching..." banner is not a model
	listed := make([dynamic]string, 0, 8, context.temp_allocator)
	for e in es do if e.listed do append(&listed, e.id)
	// One entry per base model (the -high variant), in agy's order; agy-hosted Claude unlisted.
	// Orchestrator variants are distinct models, not effort levels.
	testing.expect_value(t, len(listed), 5)
	if len(listed) == 5 {
		testing.expect_value(t, listed[0], "gemini-4-neon-high")
		testing.expect_value(t, listed[1], "gemini-4-carbon-high")
		testing.expect_value(t, listed[2], "gemini-4-hydrogen-high")
		testing.expect_value(t, listed[3], "gemini-pro-orchestrator-neon")
		testing.expect_value(t, listed[4], "gemini-pro-orchestrator")
	}
	low, ok := entry_find(es[:], "gemini-4-neon-low")
	testing.expect(t, ok && !low.listed && low.label == "Gemini 4 Neon (Low)" && low.provider == .Gemini)
	none := make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	testing.expect(t, !models_parse_agy_list("Fetching available models...\nError: not signed in\n", &none, context.temp_allocator))
}

@(test)
test_models_cache_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	b := models_fixture_bank()
	defer free(b)
	b.status[.Gemini] = .Unavailable
	text := models_cache_encode(b, context.temp_allocator)
	b2, ok := models_cache_decode(text, context.temp_allocator)
	testing.expect(t, ok)
	if !ok do return
	testing.expect_value(t, b2.count, b.count)
	testing.expect_value(t, b2.listed, b.listed)
	testing.expect_value(t, b2.status[.Gemini], Model_Provider_Status.Unavailable)
	testing.expect_value(t, b2.status[.Claude], Model_Provider_Status.Ok)
	for i in 0 ..< b.count {
		testing.expect_value(t, b2.specs[i].id, b.specs[i].id)
		testing.expect_value(t, b2.specs[i].label, b.specs[i].label)
		testing.expect_value(t, b2.specs[i].provider, b.specs[i].provider)
	}
	_, bad := models_cache_decode(`{"version":2}`, context.temp_allocator)
	testing.expect(t, !bad)
}

@(test)
test_models_empty_provider_is_honest :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	per: [Agent_Provider][dynamic]Model_Entry
	status := [Agent_Provider]Model_Provider_Status{.Claude = .Ok, .Codex = .Unavailable, .Gemini = .Empty, .Grok = .Unavailable, .Acp = .Unavailable}
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
	models_parse_claude_init(MODEL_FIXTURE_CLAUDE_INIT, &per[.Claude], context.temp_allocator)
	b := model_bank_build(&per, status, 1, context.temp_allocator)
	for i in 0 ..< b.listed {
		testing.expect_value(t, b.specs[i].provider, Agent_Provider.Claude)
	}
	testing.expect_value(t, b.listed, 7)
	for i in 0 ..< b.listed do testing.expect_value(t, b.specs[i].more, i >= 4) // the ones kept apart come last
}

@(test)
test_models_unknown_id_displays_raw :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Known IDs keep their reported names.
	opus := model_spec_by_id("claude-opus-5-5")
	testing.expect_value(t, opus.label, "Claude Opus 5.5")
	testing.expect(t, model_index_by_id("claude-opus-5-5") >= 0)
	neon_low := model_spec_by_id("gemini-4-neon-low")
	testing.expect_value(t, neon_low.label, "Gemini 4 Neon (Low)")
	testing.expect_value(t, model_index_by_id("gemini-4-neon-low"), -1) // known, not in the picker

	// Unknown IDs show their raw ID, never another model's name, and still route by prefix.
	u := model_spec_by_id("claude-nonexistent-9")
	testing.expect_value(t, u.label, "claude-nonexistent-9")
	testing.expect_value(t, u.short, "claude-nonexistent-9")
	testing.expect_value(t, u.id, "claude-nonexistent-9")
	testing.expect_value(t, u.provider, Agent_Provider.Claude)
	testing.expect_value(t, model_index_by_id("claude-nonexistent-9"), -1)
	g := model_spec_by_id("gemini-9-imaginary")
	testing.expect_value(t, g.label, "gemini-9-imaginary")
	testing.expect_value(t, g.provider, Agent_Provider.Gemini)
	x := model_spec_by_id("gpt-9-unlisted")
	testing.expect_value(t, x.label, "gpt-9-unlisted")
	testing.expect_value(t, x.provider, Agent_Provider.Codex)
	testing.expect_value(t, x.logo_id, Logo_Kind.Codex)
	legacy := model_spec_by_id("codex")
	testing.expect_value(t, legacy.label, "codex")
	testing.expect_value(t, legacy.provider, Agent_Provider.Codex)

	// The ID survives the caller's buffer (interned), since specs outlive the lookup.
	buf := strings.clone("claude-temp-id-1", context.temp_allocator)
	s := model_spec_by_id(buf)
	(transmute([]u8)buf)[0] = 'X'
	testing.expect_value(t, s.label, "claude-temp-id-1")

	// API alias without the date suffix names the dated model but keeps the asked-for ID.
	h := model_spec_by_id("claude-haiku-4-5")
	testing.expect_value(t, h.label, "Claude Haiku 4.5")
	testing.expect_value(t, h.id, "claude-haiku-4-5")
	testing.expect_value(t, model_spec_by_id("claude-haiku-4").label, "claude-haiku-4")

	// Empty means the live catalog default model (never a stale hardcoded model like Haiku 4.5).
	testing.expect_value(t, model_spec_by_id("").id, model_default_id())
	testing.expect_value(t, model_default_id(), "claude-opus-5-5")
	testing.expect_value(t, DEFAULT_MODEL_ID, CLAUDE_DEFAULT_MODEL_ID)
}

@(test)
test_models_composer_selection_keeps_unknown_id :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	model_select_id(app, "gpt-6.2-astra")
	testing.expect(t, model_index_by_id(model_selected_id()) >= 0)
	testing.expect_value(t, model_current(app).label, "GPT-6.2-Astra")
	model_select_id(app, "claude-retired-model")
	testing.expect_value(t, model_index_by_id(model_selected_id()), -1)
	cur := model_current(app)
	testing.expect_value(t, cur.label, "claude-retired-model")
	testing.expect_value(t, cur.id, "claude-retired-model")
}

// model/list from `codex app-server` (codex-cli 0.172), trimmed from a live answer: four of its
// models with every field it sends, plus two edge cases (a default outside the model's levels,
// an empty display name).
MODEL_FIXTURE_CODEX_MODEL_LIST :: `{"id":1,"result":{"userAgent":"diri/0.172.0","codexHome":"/tmp/fake","platformFamily":"unix","platformOs":"macos"}}
{"method":"remoteControl/status/changed","params":{"status":"disabled"}}
{"id":3,"result":{"data":[` +
	`{"id":"gpt-6.3-astra","model":"gpt-6.3-astra","upgrade":null,"upgradeInfo":null,"availabilityNux":null,"displayName":"GPT-6.3-Astra","description":"Our most capable and intuitive model.","modelSpecialty":null,"hidden":false,"supportedReasoningEfforts":[{"reasoningEffort":"low","description":"Fast responses with lighter reasoning"},{"reasoningEffort":"medium","description":"Balances speed and reasoning depth for everyday tasks"},{"reasoningEffort":"high","description":"Greater reasoning depth for complex problems"},{"reasoningEffort":"xhigh","description":"Extra high reasoning depth for complex problems"},{"reasoningEffort":"max","description":"Maximum reasoning depth for the hardest problems"},{"reasoningEffort":"ultra","description":"Maximum reasoning with automatic task delegation"}],"defaultReasoningEffort":"medium","inputModalities":["text","image"],"supportsPersonality":false,"multiAgentVersion":"v2","additionalSpeedTiers":["fast"],"serviceTiers":[{"id":"priority","name":"Fast","description":"2x speed, increased usage"}],"defaultServiceTier":null,"availableAccessPrograms":{"cyber":["standard"],"daybreakAvailability":"unavailableForModel"},"isDefault":true},` +
	`{"id":"gpt-6.2-sol","model":"gpt-6.2-sol","upgrade":null,"displayName":"GPT-6.2-Sol","description":"","hidden":false,"supportedReasoningEfforts":[{"reasoningEffort":"low","description":""},{"reasoningEffort":"medium","description":""},{"reasoningEffort":"high","description":""}],"defaultReasoningEffort":"low","serviceTiers":[{"id":"priority","name":"Fast","description":""},{"id":"ultrafast","name":"Ultrafast","description":""}],"isDefault":false},` +
	`{"id":"gpt-5.6-sol","model":"gpt-5.6-sol","upgrade":"gpt-6.2-sol","upgradeInfo":{"model":"gpt-6.2-sol"},"displayName":"GPT-5.6-Sol","description":"","hidden":true,"supportedReasoningEfforts":[{"reasoningEffort":"low","description":""}],"defaultReasoningEffort":"low","isDefault":false},` +
	`{"id":"codex-auto-review","model":"codex-auto-review","displayName":"Codex Auto Review","description":"","hidden":true,"supportedReasoningEfforts":[{"reasoningEffort":"low","description":""},{"reasoningEffort":"medium","description":""}],"defaultReasoningEffort":"medium","isDefault":false},` +
	`{"id":"gpt-odd","model":"gpt-odd","displayName":"GPT-Odd","description":"","hidden":false,"supportedReasoningEfforts":[{"reasoningEffort":"low","description":""}],"defaultReasoningEffort":"high","isDefault":false},` +
	`{"id":"gpt-bare","model":"gpt-bare","displayName":"","description":"","hidden":false,"supportedReasoningEfforts":[],"defaultReasoningEffort":"none","isDefault":false}` +
	`],"nextCursor":null}}
{"method":"account/updated","params":{"authMode":"chatgpt"}}
{"id":2,"result":{"account":{"type":"chatgpt","planType":"pro"},"requiresOpenaiAuth":true}}
`

@(test)
test_models_parse_codex_model_list :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	es := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	listed, signed_out := models_parse_codex_appserver(MODEL_FIXTURE_CODEX_MODEL_LIST, &es, context.temp_allocator)
	testing.expect(t, listed && !signed_out)
	testing.expect_value(t, len(es), 6)
	if len(es) != 6 do return
	// In Codex's order (its default first), with its names and its levels.
	astra := es[0]
	testing.expect_value(t, astra.id, "gpt-6.3-astra")
	testing.expect_value(t, astra.label, "GPT-6.3-Astra")
	testing.expect_value(t, astra.provider, Agent_Provider.Codex)
	testing.expect(t, astra.listed)
	testing.expect_value(t, astra.efforts, Effort_Set{.Low, .Medium, .High, .XHigh, .Max, .Ultra})
	testing.expect_value(t, astra.cli_effort, Effort_Level.Medium)
	testing.expect_value(t, astra.default_effort, Effort_Level.Default) // "Default" stays a choice: config.toml may pick another level
	testing.expect_value(t, es[1].cli_effort, Effort_Level.Low)
	testing.expect_value(t, es[1].efforts, Effort_Set{.Low, .Medium, .High})
	// Hidden models only name known IDs.
	testing.expect(t, !es[2].listed && es[2].label == "GPT-5.6-Sol")
	testing.expect(t, !es[3].listed && es[3].id == "codex-auto-review")
	// A default the model doesn't list is not believed; an empty name falls back to the ID.
	testing.expect_value(t, es[4].cli_effort, Effort_Level.Default)
	testing.expect_value(t, es[5].label, "gpt-bare")
	testing.expect_value(t, es[5].efforts, Effort_Set{})
	testing.expect_value(t, es[5].cli_effort, Effort_Level.Off) // no levels listed: "none" is taken as is

	// Through the bank: the picker lists four, the spec carries the default, and the effort
	// choices still start with "Default".
	per: [Agent_Provider][dynamic]Model_Entry
	status: [Agent_Provider]Model_Provider_Status
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	append(&per[.Codex], ..es[:])
	status[.Codex] = .Ok
	b := model_bank_build(&per, status, 1, context.temp_allocator)
	testing.expect_value(t, b.listed, 4)
	testing.expect_value(t, b.specs[0].cli_effort, Effort_Level.Medium)
	opts: [16]Effort_Level
	n := effort_options(b.specs[0], &opts)
	testing.expect_value(t, n, 7)
	testing.expect_value(t, opts[0], Effort_Level.Default)
	back := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	model_bank_entries(b, .Codex, &back)
	testing.expect(t, len(back) == 6 && back[0].cli_effort == .Medium, "kept when a later probe fails")
}

// model/list failing (an error answer, or no answer) lists nothing, so the probe falls back to
// Codex's own file.
@(test)
test_models_parse_codex_model_list_errors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	es := make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	errored := `{"id":1,"result":{}}` + "\n" + `{"id":3,"error":{"code":-32603,"message":"failed to load models"}}` + "\n" + `{"id":2,"result":{"account":{"type":"chatgpt"},"requiresOpenaiAuth":true}}` + "\n"
	listed, signed_out := models_parse_codex_appserver(errored, &es, context.temp_allocator)
	testing.expect(t, !listed && !signed_out)
	listed, _ = models_parse_codex_appserver(`{"id":3,"result":{"data":[],"nextCursor":null}}` + "\n", &es, context.temp_allocator)
	testing.expect(t, !listed)
	listed, _ = models_parse_codex_appserver(`{"id":3,"result":{"data":[{"displayName":"no id"},7,null],"nextCursor":null}}` + "\n", &es, context.temp_allocator)
	testing.expect(t, !listed)
	listed, _ = models_parse_codex_appserver(`{"id":3,"result":{"data":[{"id":"gpt-x","model":"gpt-x"` + "\n", &es, context.temp_allocator) // cut off by the timeout
	testing.expect(t, !listed)
	listed, _ = models_parse_codex_appserver("", &es, context.temp_allocator)
	testing.expect(t, !listed)
	testing.expect_value(t, len(es), 0)
	// Only the id that asked for models counts: another answer's `data` is not a model list.
	listed, _ = models_parse_codex_appserver(`{"id":7,"result":{"data":[{"id":"gpt-x","model":"gpt-x","displayName":"X","hidden":false}]}}` + "\n", &es, context.temp_allocator)
	testing.expect(t, !listed)
}

// The per-model default from Codex's own file, and through Diri's cache: written only when known,
// read back, and absent (Default) in a cache an older Diri wrote.
@(test)
test_models_codex_default_effort_cached :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	es := make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	testing.expect(t, models_parse_codex_cache(EFFORT_FIXTURE_CODEX_CACHE, &es, context.temp_allocator))
	astra, _ := entry_find(es[:], "gpt-6.3-astra")
	sol, _ := entry_find(es[:], "gpt-6.2-sol")
	testing.expect_value(t, astra.cli_effort, Effort_Level.Medium)
	testing.expect_value(t, sol.cli_effort, Effort_Level.Low)
	old_file := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	_ = models_parse_codex_cache(MODEL_FIXTURE_CODEX_CACHE, &old_file, context.temp_allocator)
	testing.expect_value(t, old_file[0].cli_effort, Effort_Level.Default)

	per: [Agent_Provider][dynamic]Model_Entry
	status: [Agent_Provider]Model_Provider_Status
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
	_, _ = models_parse_codex_appserver(MODEL_FIXTURE_CODEX_MODEL_LIST, &per[.Codex], context.temp_allocator)
	status[.Codex] = .Ok
	b := model_bank_build(&per, status, 1, context.temp_allocator)
	text := models_cache_encode(b, context.temp_allocator)
	testing.expect(t, strings.contains(text, `"cli_effort":"medium"`), text)
	testing.expect_value(t, strings.count(text, `"cli_effort"`), 5) // all but the one whose default was dropped
	b2, ok := models_cache_decode(text, context.temp_allocator)
	testing.expect(t, ok)
	if !ok do return
	testing.expect_value(t, b2.count, b.count)
	for i in 0 ..< b.count {
		testing.expect_value(t, b2.specs[i].cli_effort, b.specs[i].cli_effort)
		testing.expect_value(t, b2.specs[i].efforts, b.specs[i].efforts)
		testing.expect_value(t, b2.specs[i].default_effort, b.specs[i].default_effort)
	}
	older, ok2 := models_cache_decode(`{"version":2,"fetched_at":5,"providers":{"codex":{"status":"ok","models":[{"id":"gpt-6.3-astra","label":"GPT-6.3-Astra","listed":true,"efforts":["low","medium"]}]}}}`, context.temp_allocator)
	testing.expect(t, ok2)
	if ok2 {
		testing.expect_value(t, older.specs[0].cli_effort, Effort_Level.Default)
		testing.expect_value(t, older.specs[0].efforts, Effort_Set{.Low, .Medium})
	}
}
