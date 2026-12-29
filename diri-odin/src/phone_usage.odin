package diri

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

// Read-only usage & spend summary for the iPhone app (`GET /api/usage`).
// Loads cached LiteLLM model prices and scans local transcripts incrementally, matching the Mac Usage view.

@(private = "file")
g_phone_usage_mu: sync.Mutex

phone_usage :: proc(res: ^Phone_Response) {
	sync.mutex_guard(&g_phone_usage_mu)
	s: Usage_Today_Summary
	usage_scan_today_with_prices(&s, 0)
	phone_ok(res, phone_usage_json(&s, context.temp_allocator))
}

phone_usage_json :: proc(s: ^Usage_Today_Summary, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 2048, allocator)
	today_idx := USAGE_HISTORY_DAYS - 1
	today_total: Usage_Bucket
	for p in Usage_Provider do usage_bucket_add(&today_total, s.days[today_idx].by_provider[p])

	fmt.sbprintf(
		&sb,
		`{{"today":{{"costUsd":%.4f,"inputTokens":%d,"outputTokens":%d,"cacheReadTokens":%d,"cacheWriteTokens":%d,"turns":%d,"cacheSavingsUsd":%.4f,"unpricedTokens":%d}},"providers":[`,
		today_total.cost_usd,
		today_total.input_tokens,
		today_total.output_tokens,
		today_total.cache_read_tokens,
		today_total.cache_write_tokens,
		today_total.turns,
		today_total.cache_read_savings_usd,
		today_total.unpriced_tokens,
	)

	prov_ids := [Usage_Provider]string{
		.Claude   = "claude",
		.Codex    = "codex",
		.Gemini   = "gemini",
		.Pi       = "pi",
		.OpenCode = "opencode",
		.Grok     = "grok",
	}

	Prov_Entry :: struct {
		p:      Usage_Provider,
		bucket: Usage_Bucket,
		toks:   i64,
	}
	provs := make([dynamic]Prov_Entry, 0, len(Usage_Provider), context.temp_allocator)
	for p in Usage_Provider {
		b := s.days[today_idx].by_provider[p]
		toks := usage_bucket_total_tokens(b)
		if b.turns == 0 && toks == 0 && b.cost_usd == 0 do continue
		append(&provs, Prov_Entry{p = p, bucket = b, toks = toks})
	}
	slice.stable_sort_by(provs[:], proc(a, b: Prov_Entry) -> bool {
		if a.bucket.cost_usd != b.bucket.cost_usd do return a.bucket.cost_usd > b.bucket.cost_usd
		return a.toks > b.toks
	})
	for pe, pn in provs {
		if pn > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"id":`)
		phone_json_str(&sb, prov_ids[pe.p])
		strings.write_string(&sb, `,"name":`)
		phone_json_str(&sb, usage_provider_name(pe.p))
		fmt.sbprintf(&sb, `,"costUsd":%.4f,"tokens":%d,"turns":%d,"unpricedTokens":%d}`, pe.bucket.cost_usd, pe.toks, pe.bucket.turns, pe.bucket.unpriced_tokens)
	}

	strings.write_string(&sb, `],"models":[`)
	Model_Entry :: struct {
		idx:      int,
		cost:     f64,
		toks:     i64,
		turns:    int,
		unpriced: i64,
	}
	models := make([dynamic]Model_Entry, 0, min(s.model_count, USAGE_MAX_MODELS), context.temp_allocator)
	for i in 0 ..< min(s.model_count, USAGE_MAX_MODELS) {
		m := &s.models[i]
		cost := m.days_cost[today_idx]
		toks := m.days_toks[today_idx]
		turns := m.days_turns[today_idx]
		if turns == 0 && toks == 0 && cost == 0 do continue
		append(&models, Model_Entry{idx = i, cost = cost, toks = toks, turns = turns, unpriced = m.days_unpriced_toks[today_idx]})
	}
	slice.stable_sort_by(models[:], proc(a, b: Model_Entry) -> bool {
		if a.cost != b.cost do return a.cost > b.cost
		return a.toks > b.toks
	})
	for me, mn in models {
		m := &s.models[me.idx]
		if mn > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"name":`)
		phone_json_str(&sb, string(m.name_buf[:m.name_len]))
		strings.write_string(&sb, `,"provider":`)
		phone_json_str(&sb, prov_ids[m.provider])
		fmt.sbprintf(&sb, `,"costUsd":%.4f,"tokens":%d,"turns":%d,"unpricedTokens":%d}`, me.cost, me.toks, me.turns, me.unpriced)
	}

	strings.write_string(&sb, `],"days":[`)
	start_day := max(0, USAGE_HISTORY_DAYS - 7)
	for d in start_day ..< USAGE_HISTORY_DAYS {
		if d > start_day do strings.write_byte(&sb, ',')
		day_tot: Usage_Bucket
		for p in Usage_Provider do usage_bucket_add(&day_tot, s.days[d].by_provider[p])
		fmt.sbprintf(&sb, `{{"dayUnix":%d,"costUsd":%.4f,"tokens":%d,"turns":%d,"unpricedTokens":%d}}`, s.days[d].day_unix, day_tot.cost_usd, usage_bucket_total_tokens(day_tot), day_tot.turns, day_tot.unpriced_tokens)
	}
	strings.write_string(&sb, `]}`)
	return strings.to_string(sb)
}
