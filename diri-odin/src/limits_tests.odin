package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Lines below are trimmed copies of real CLI output (claude 2.1.337, codex-cli 0.172.0).

@(test)
test_limits_claude_get_usage_response :: proc(t: ^testing.T) {
	out := `{"type":"system","subtype":"hook_started","session_id":"e23a"}
{"type":"control_response","response":{"subtype":"success","request_id":"diri-usage","response":{"session":{"total_cost_usd":0},"subscription_type":"max","rate_limits_available":true,"rate_limits":{"five_hour":null,"seven_day":{"utilization":33,"utilization_precise":32.5,"resets_at":"2026-12-09T07:59:59.773667+00:00","limit_dollars":null},"seven_day_opus":null,"seven_day_sonnet":null,"extra_usage":{"is_enabled":false},"limits":[{"kind":"weekly_all","group":"weekly","percent":33,"resets_at":"2026-12-09T07:59:59.773667+00:00","scope":null,"percent_precise":32.5},{"kind":"weekly_scoped","group":"weekly","percent":5,"resets_at":"2026-12-09T07:59:59.773811+00:00","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null},"percent_precise":4.7}]}}}}
`
	pl: Provider_Limits
	now := i64(1796674000)
	testing.expect(t, limits_parse_claude_usage_output(out, CLAUDE_USAGE_REQUEST_ID, &pl, now), "get_usage parsed")
	testing.expect_value(t, pl.count, 2) // five_hour is null: not shown
	testing.expect_value(t, limit_window_label(&pl.windows[0]), "Weekly")
	testing.expect_value(t, pl.windows[0].used_pct, 32.5)
	testing.expect_value(t, pl.windows[0].resets_at, i64(1796803199))
	testing.expect_value(t, limit_window_label(&pl.windows[1]), "Weekly · Fable")
	testing.expect_value(t, pl.windows[1].used_pct, 4.7)
	testing.expect(t, !pl.windows[0].limited, "not limited")

	// Unavailable (API key sessions) means no windows at all.
	pl2: Provider_Limits
	pl2.count = 1
	out2 := `{"type":"control_response","response":{"subtype":"success","request_id":"diri-usage","response":{"rate_limits_available":false,"rate_limits":null}}}` + "\n"
	testing.expect(t, limits_parse_claude_usage_output(out2, CLAUDE_USAGE_REQUEST_ID, &pl2, now), "unavailable parsed")
	testing.expect_value(t, pl2.count, 0)

	// A different request id is ignored.
	pl3: Provider_Limits
	testing.expect(t, !limits_parse_claude_usage_output(out, "other", &pl3, now), "foreign id ignored")
}

@(test)
test_limits_claude_rate_limit_event :: proc(t: ^testing.T) {
	now := i64(1796674000)
	pl: Provider_Limits
	ok := limits_apply_claude_rate_limit_line(&pl, `{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1796803200,"rateLimitType":"seven_day","overageStatus":"rejected","overageDisabledReason":"out_of_credits","isUsingOverage":false,"unifiedWindows":{"seven_day":{"utilization":0.32,"resetsAt":1796803200,"status":"allowed"}}},"uuid":"bcc7","session_id":"75f4"}`, now)
	testing.expect(t, ok, "rate_limit_event applied")
	testing.expect_value(t, pl.count, 1)
	testing.expect_value(t, limit_window_label(&pl.windows[0]), "Weekly")
	testing.expect_value(t, int(pl.windows[0].used_pct + 0.5), 32)
	testing.expect_value(t, pl.windows[0].resets_at, i64(1796803200))
	testing.expect(t, !pl.windows[0].limited, "allowed")

	// Rejected five-hour window without a utilization: limited, percentage unknown.
	limits_apply_claude_rate_limit_line(&pl, `{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1796688000,"rateLimitType":"five_hour","overageStatus":"rejected","isUsingOverage":false}}`, now)
	testing.expect_value(t, pl.count, 2)
	w := &pl.windows[1]
	testing.expect_value(t, limit_window_label(w), "5-hour")
	testing.expect(t, w.limited, "five hour limited")
	testing.expect(t, w.used_pct < 0, "no invented percentage")
	testing.expect(t, limit_window_live(w, now), "limited window is shown")

	// Allowed again clears it.
	limits_apply_claude_rate_limit_line(&pl, `{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1796706000,"rateLimitType":"five_hour","unifiedWindows":{"five_hour":{"utilization":0.04,"resetsAt":1796706000,"status":"allowed"}}}}`, now)
	testing.expect(t, !pl.windows[1].limited, "cleared")
	testing.expect_value(t, int(pl.windows[1].used_pct + 0.5), 4)

	// Allowed event for a never-seen window with no utilization adds nothing.
	pl2: Provider_Limits
	limits_apply_claude_rate_limit_line(&pl2, `{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1796706000,"rateLimitType":"five_hour"}}`, now)
	testing.expect_value(t, pl2.count, 0)

	// Not a rate limit line.
	testing.expect(t, !limits_apply_claude_rate_limit_line(&pl2, `{"type":"assistant"}`, now), "ignored")
}

@(test)
test_limits_codex_app_server_and_session_lines :: proc(t: ^testing.T) {
	now := i64(1796674000)
	out := `{"id":1,"result":{"userAgent":"probe/0.172.0","codexHome":"/Users/x/.codex"}}
{"method":"remoteControl/status/changed","params":{"status":"disabled"}}
{"id":2,"result":{"ordinaryUsageAllowed":true,"rateLimits":{"limitId":"codex","primary":{"usedPercent":0,"windowDurationMins":10080,"resetsAt":1796929985},"secondary":null,"planType":"pro","rateLimitReachedType":null},"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":1796690000},"secondary":{"usedPercent":41,"windowDurationMins":10080,"resetsAt":1796929985},"planType":"pro","rateLimitReachedType":null}}}}
`
	pl: Provider_Limits
	testing.expect(t, limits_parse_codex_appserver_output(out, &pl, now), "app-server parsed")
	testing.expect_value(t, pl.count, 2)
	testing.expect_value(t, limit_window_label(&pl.windows[0]), "5-hour")
	testing.expect_value(t, pl.windows[0].used_pct, 12.0)
	testing.expect_value(t, limit_window_label(&pl.windows[1]), "Weekly")
	testing.expect_value(t, pl.windows[1].resets_at, i64(1796929985))

	line := `{"timestamp":"2026-12-03T20:34:09.237Z","ordinal":106,"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":663028,"cached_input_tokens":624896,"output_tokens":3281,"total_tokens":666309},"last_token_usage":{"input_tokens":54921,"cached_input_tokens":54272,"output_tokens":624,"reasoning_output_tokens":0,"total_tokens":55545},"model_context_window":258400},"rate_limits":{"limit_id":"codex","limit_name":null,"primary":{"used_percent":100.0,"window_minutes":10080,"resets_at":1796929984},"secondary":null,"plan_type":"pro","rate_limit_reached_type":"rate_limit_reached"}}}`
	pl2: Provider_Limits
	tc, ok := limits_parse_codex_token_count_line(line, &pl2, now)
	testing.expect(t, ok, "token_count parsed")
	testing.expect(t, tc.has_ctx, "has ctx")
	testing.expect_value(t, tc.ctx_used, i64(55545))
	testing.expect_value(t, tc.ctx_window, i64(258400))
	testing.expect(t, tc.has_limits, "has limits")
	testing.expect_value(t, pl2.count, 1)
	testing.expect(t, pl2.windows[0].limited, "limited at 100%")
	dbuf: [64]u8
	testing.expect(t, strings.has_prefix(limits_window_detail(dbuf[:], &pl2.windows[0], now), "Limited · resets "), "limited detail")

	// Rollout tail: newest token_count wins; info:null lines do not erase context.
	tail := `{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":1000},"model_context_window":258400},"rate_limits":{"limit_id":"codex","primary":{"used_percent":3.0,"window_minutes":300,"resets_at":1796690000},"secondary":null}}}
{"type":"response_item","payload":{"type":"message"}}
{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":2000},"model_context_window":258400},"rate_limits":null}}
{"type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex","primary":{"used_percent":7.0,"window_minutes":300,"resets_at":1796690000},"secondary":null}}}
`
	pl3: Provider_Limits
	c := limits_scan_codex_rollout_tail(tail, &pl3, now)
	testing.expect_value(t, c.ctx_used, i64(2000))
	testing.expect(t, c.has_limits, "limits found")
	testing.expect_value(t, pl3.windows[0].used_pct, 7.0)

	// Client broadcast path for codex.
	g_limits = {}
	testing.expect(t, limits_apply_broadcast("codex", line), "broadcast applied")
	testing.expect_value(t, g_limits.codex.count, 1)
	g_limits = {}
}

@(test)
test_limits_claude_stream_context :: proc(t: ^testing.T) {
	asst := `{"type":"assistant","message":{"model":"claude-haiku-4-5-20251001","id":"msg_1","type":"message","role":"assistant","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":10,"cache_creation_input_tokens":12473,"cache_read_input_tokens":21965,"output_tokens":7,"service_tier":"standard"}},"parent_tool_use_id":null,"session_id":"75f4"}`
	info := claude_stream_usage(asst, "")
	testing.expect(t, info.has_ctx_used, "assistant usage")
	testing.expect_value(t, info.ctx_used, i64(10 + 12473 + 21965 + 7))
	testing.expect_value(t, info.model, "claude-haiku-4-5-20251001")

	sub := `{"type":"assistant","message":{"model":"claude-haiku-4-5-20251001","usage":{"input_tokens":99,"output_tokens":1}},"parent_tool_use_id":"toolu_1"}`
	testing.expect(t, !claude_stream_usage(sub, "").has_ctx_used, "subagent usage ignored")

	res := `{"type":"result","subtype":"success","usage":{"input_tokens":10},"modelUsage":{"claude-haiku-4-5":{"inputTokens":10,"outputTokens":35,"contextWindow":200000,"maxOutputTokens":32000},"claude-opus-4-5":{"inputTokens":3,"outputTokens":3,"contextWindow":1000000}}}`
	r := claude_stream_usage(res, "claude-haiku-4-5-20251001")
	testing.expect(t, r.window_by_model, "window matched")
	testing.expect_value(t, r.ctx_window, i64(200000))
	// Two models and no matching assistant model: unknown, not guessed.
	testing.expect(t, !claude_stream_usage(res, "").window_by_model, "ambiguous window unknown")

	rl := claude_stream_usage(`{"type":"rate_limit_event","rate_limit_info":{"status":"allowed"}}`, "")
	testing.expect(t, rl.is_rate_limit, "rate limit flagged")

	b1: [24]u8
	b2: [64]u8
	testing.expect_value(t, limits_ctx_short(b1[:], 34455, 200000), "17%")
	testing.expect_value(t, limits_ctx_short(b1[:], 84200, 0), "84k")
	testing.expect_value(t, limits_ctx_long(b2[:], 84200, 200000), "84k of 200k tokens in context")
	testing.expect_value(t, limits_ctx_short(b1[:], 0, 200000), "")
}

@(test)
test_limits_reset_format_and_staleness :: proc(t: ^testing.T) {
	buf: [32]u8
	// 2026-12-07 12:00 UTC (a Monday), zero offset.
	now := i64(1796644800)
	testing.expect_value(t, limits_format_reset_with_offset(buf[:], now + 3 * 3600 + 40 * 60, now, 0, 0), "3:40 PM")
	testing.expect_value(t, limits_format_reset_with_offset(buf[:], now + 2 * 86400 - 2 * 3600, now, 0, 0), "Wed 10:00 AM")
	testing.expect_value(t, limits_format_reset_with_offset(buf[:], now + 20 * 86400, now, 0, 0), "Dec 27")
	// +2h local offset moves 23:30 UTC into the next local day.
	testing.expect_value(t, limits_format_reset_with_offset(buf[:], now + 11 * 3600 + 30 * 60, now, 7200, 7200), "Tue 1:30 AM")

	pl: Provider_Limits
	limits_set_window(&pl, "seven_day", "Weekly", 40, now - 10, false)
	limits_set_window(&pl, "five_hour", "5-hour", 10, now + 100, false)
	testing.expect_value(t, limits_live_count(&pl, now), 1) // passed reset = stale, hidden
}

@(test)
test_limits_thread_ctx_roundtrip :: proc(t: ^testing.T) {
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	append(&s.threads, Store_Thread{
		id = strings.clone("t1"), ctx_used_tokens = 84200, ctx_window_tokens = 200000, ctx_model = strings.clone("claude-haiku-4-5-20251001"),
	})
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	store_state_write_json(&sb, &s)
	out: Store_State
	store_state_init(&out)
	defer store_state_destroy(&out)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &out), "parsed")
	testing.expect_value(t, out.threads[0].ctx_used_tokens, i64(84200))
	testing.expect_value(t, out.threads[0].ctx_window_tokens, i64(200000))
	testing.expect_value(t, out.threads[0].ctx_model, "claude-haiku-4-5-20251001")
}

@(test)
test_limits_gemini_probe_empty_bin :: proc(t: ^testing.T) {
	pl_empty: Provider_Limits
	testing.expect(t, !limits_probe_gemini_bin("", nil, &pl_empty, i64(1798556000)), "empty bin returns false")
	testing.expect_value(t, pl_empty.count, 0)
}

@(test)
test_limits_gemini_probe_without_token_file :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	now := i64(1798556000) // 2026-12-29T14:53:20Z

	// Scratch HOME intentionally has NO ~/.gemini/antigravity-cli/antigravity-oauth-token{,-unified}
	// file, modeling agy logins stored in the OS keychain or ADC.
	root := fmt.tprintf("%s/../build/test-homes/limits-gemini-%d", #directory, os.get_pid())
	wl_remove_tree(root)
	_ = os.make_directory_all(root)
	defer wl_remove_tree(root)
	testing.expect(t, !os.exists(gemini_token_path(root)), "scratch HOME has no token file")

	env := []string{
		fmt.tprintf("HOME=%s", root),
		"PATH=/usr/bin:/bin",
	}

	// 1. Compact single-line agy 1.6.4 output (including integer remaining_fraction=1).
	fake_ok := fmt.tprintf("%s/agy-ok", root)
	_ = os.write_entire_file(fake_ok,
`#!/bin/sh
if [ "$1" = "usage" ] && [ "$2" = "--json" ]; then
  printf '%s\n' '{"conversation_id":"","status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.70,"reset_time":"2027-01-05T10:00:28Z"},{"id":"gemini-5h","window":"5h","remaining_fraction":0.49,"reset_time":"2026-12-29T18:04:18Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":1},{"id":"3p-5h","window":"5h","remaining_fraction":1}]}]}}}'
  exit 0
fi
exit 2
`)
	_ = os.chmod(fake_ok, {.Read_User, .Write_User, .Execute_User})

	pl: Provider_Limits
	testing.expect(t, limits_probe_gemini_bin(fake_ok, env, &pl, now), "probe succeeds without token file on disk")
	testing.expect_value(t, pl.count, 4)
	testing.expect_value(t, limit_window_label(&pl.windows[0]), "5-hour")
	testing.expect_value(t, int(pl.windows[0].used_pct + 0.5), 51)
	testing.expect_value(t, limit_window_label(&pl.windows[1]), "Weekly")
	testing.expect_value(t, int(pl.windows[1].used_pct + 0.5), 30)
	testing.expect_value(t, limit_window_label(&pl.windows[2]), "Claude & GPT · 5h")
	testing.expect_value(t, int(pl.windows[2].used_pct + 0.5), 0)
	testing.expect_value(t, limit_window_label(&pl.windows[3]), "Claude & GPT · 7d")
	testing.expect_value(t, int(pl.windows[3].used_pct + 0.5), 0)

	// 2. Multi-line pretty-printed JSON emitted in chunks where "usage" precedes "groups".
	fake_pretty := fmt.tprintf("%s/agy-pretty", root)
	_ = os.write_entire_file(fake_pretty,
`#!/bin/sh
printf '{\n  "status": "SUCCESS",\n  "command": {\n    "name": "usage",\n'
sleep 0.05
printf '    "data": {\n      "groups": [\n        {"name": "Gemini Models", "buckets": [{"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.25, "reset_time": "2026-12-29T18:04:18Z"}]}\n      ]\n    }\n  }\n}'
`)
	_ = os.chmod(fake_pretty, {.Read_User, .Write_User, .Execute_User})

	pl_pretty: Provider_Limits
	testing.expect(t, limits_probe_gemini_bin(fake_pretty, env, &pl_pretty, now), "pretty-printed multi-line JSON read to EOF")
	testing.expect_value(t, pl_pretty.count, 1)
	testing.expect_value(t, int(pl_pretty.windows[0].used_pct + 0.5), 75)

	// 3. Signed-out agy exits 1 with stderr message and empty stdout.
	fake_out := fmt.tprintf("%s/agy-signed-out", root)
	_ = os.write_entire_file(fake_out,
`#!/bin/sh
printf '%s\n' 'Error: Please sign in to view account usage.' >&2
exit 1
`)
	_ = os.chmod(fake_out, {.Read_User, .Write_User, .Execute_User})

	pl_out: Provider_Limits
	testing.expect(t, !limits_probe_gemini_bin(fake_out, env, &pl_out, now), "signed-out agy returns false")
	testing.expect_value(t, pl_out.count, 0)
}

@(test)
test_limits_probe_lands_alone :: proc(t: ^testing.T) {
	saved := g_limits
	defer g_limits = saved
	g_limits = {fetches = 2}
	limits_set_window(&g_limits.gemini, "gemini-5h", "5-hour", 40, 0, false)

	// Codex answers while agy is still running: its numbers show, Gemini keeps its last ones.
	codex := Limits_Probe{to = &g_limits.codex, ok = true}
	limits_set_window(&codex.got, "primary", "5-hour", 12, 0, false)
	limits_probe_land(&codex)
	testing.expect_value(t, g_limits.codex.count, 1)
	testing.expect_value(t, g_limits.gemini.count, 1)
	testing.expect_value(t, g_limits.version, u64(1))
	testing.expect_value(t, g_limits.fetches, 1)

	// agy fails: the last numbers stay, and the next refresh may start.
	gemini := Limits_Probe{to = &g_limits.gemini}
	limits_probe_land(&gemini)
	testing.expect_value(t, g_limits.gemini.count, 1)
	testing.expect_value(t, g_limits.fetches, 0)
}
