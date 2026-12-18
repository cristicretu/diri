package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// Read-only usage & spend summary for the iPhone app (`GET /api/usage`).
// Scans today's and recent days' local transcripts using `usage_scan_today_from_home`.

phone_usage :: proc(res: ^Phone_Response) {
	when ODIN_OS == .Darwin {
		day_start := diri_os_local_day_start_unix()
	} else {
		now_unix := time.to_unix_seconds(time.now())
		day_start := (now_unix / 86400) * 86400
	}
	home := os.get_env("HOME", context.temp_allocator)
	s: Usage_Today_Summary
	usage_scan_today_from_home(&s, home, day_start)
	phone_ok(res, phone_usage_json(&s, context.temp_allocator))
}

phone_usage_json :: proc(s: ^Usage_Today_Summary, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 2048, allocator)
	today_idx := USAGE_HISTORY_DAYS - 1
	today_total: Usage_Bucket
	for p in Usage_Provider do usage_bucket_add(&today_total, s.days[today_idx].by_provider[p])

	fmt.sbprintf(
		&sb,
		`{{"today":{{"costUsd":%.4f,"inputTokens":%d,"outputTokens":%d,"cacheReadTokens":%d,"cacheWriteTokens":%d,"turns":%d,"cacheSavingsUsd":%.4f}},"providers":[`,
		today_total.cost_usd,
		today_total.input_tokens,
		today_total.output_tokens,
		today_total.cache_read_tokens,
		today_total.cache_write_tokens,
		today_total.turns,
		today_total.cache_read_savings_usd,
	)

	prov_ids := [Usage_Provider]string{
		.Claude   = "claude",
		.Codex    = "codex",
		.Gemini   = "gemini",
		.Pi       = "pi",
		.OpenCode = "opencode",
		.Grok     = "grok",
	}
	pn := 0
	for p in Usage_Provider {
		b := s.days[today_idx].by_provider[p]
		toks := usage_bucket_total_tokens(b)
		if b.turns == 0 && toks == 0 && b.cost_usd == 0 do continue
		if pn > 0 do strings.write_byte(&sb, ',')
		pn += 1
		strings.write_string(&sb, `{"id":`)
		phone_json_str(&sb, prov_ids[p])
		strings.write_string(&sb, `,"name":`)
		phone_json_str(&sb, usage_provider_name(p))
		fmt.sbprintf(&sb, `,"costUsd":%.4f,"tokens":%d,"turns":%d}`, b.cost_usd, toks, b.turns)
	}

	strings.write_string(&sb, `],"models":[`)
	mn := 0
	for i in 0 ..< min(s.model_count, USAGE_MAX_MODELS) {
		m := &s.models[i]
		cost := m.days_cost[today_idx]
		toks := m.days_toks[today_idx]
		turns := m.days_turns[today_idx]
		if turns == 0 && toks == 0 && cost == 0 do continue
		if mn > 0 do strings.write_byte(&sb, ',')
		mn += 1
		strings.write_string(&sb, `{"name":`)
		phone_json_str(&sb, string(m.name_buf[:m.name_len]))
		strings.write_string(&sb, `,"provider":`)
		phone_json_str(&sb, prov_ids[m.provider])
		fmt.sbprintf(&sb, `,"costUsd":%.4f,"tokens":%d,"turns":%d}`, cost, toks, turns)
	}

	strings.write_string(&sb, `],"days":[`)
	start_day := max(0, USAGE_HISTORY_DAYS - 7)
	for d in start_day ..< USAGE_HISTORY_DAYS {
		if d > start_day do strings.write_byte(&sb, ',')
		day_tot: Usage_Bucket
		for p in Usage_Provider do usage_bucket_add(&day_tot, s.days[d].by_provider[p])
		fmt.sbprintf(&sb, `{{"dayUnix":%d,"costUsd":%.4f,"tokens":%d,"turns":%d}}`, s.days[d].day_unix, day_tot.cost_usd, usage_bucket_total_tokens(day_tot), day_tot.turns)
	}
	strings.write_string(&sb, `]}`)
	return strings.to_string(sb)
}
