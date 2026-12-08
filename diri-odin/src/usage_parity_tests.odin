package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Fixture-home tests for the usage scan's Diri 1.0 parity: which files are read, dedup, prices,
// local day boundaries, and the incremental scan's append / rotation handling. Each test owns a
// scratch HOME and its own incremental state; nothing touches the real home.

@(private = "file")
parity_home :: proc(tag: string) -> string {
	return fmt.tprintf("/private/tmp/diri-usage-parity-%s-%d-%x", tag, os.get_pid(), u64(time.to_unix_nanoseconds(time.now())))
}

@(private = "file")
parity_write :: proc(path, content: string) {
	dir := path[:strings.last_index_byte(path, '/')]
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file(path, transmute([]u8)content)
}

@(private = "file")
parity_append :: proc(path, content: string) {
	f, err := os.open(path, {.Write, .Append})
	if err != nil do return
	_, _ = os.write(f, transmute([]u8)content)
	os.close(f)
}

// A Claude Code assistant turn priced at claude-sonnet-4-6 in USAGE_PRICES_FIXTURE.
@(private = "file")
parity_claude :: proc(id, ts: string, input: int, model := "claude-sonnet-4-6") -> string {
	return fmt.tprintf(`{{"type":"assistant","timestamp":"%s","requestId":"r-%s","message":{{"id":"m-%s","model":"%s","usage":{{"input_tokens":%d,"output_tokens":0}}}}}}` + "\n", ts, id, id, model, input)
}

@(private = "file")
parity_full :: proc(home: string, day_start: i64) -> Usage_Today_Summary {
	s: Usage_Today_Summary
	usage_scan_today_from_home(&s, home, day_start)
	return s
}

@(test)
test_usage_parity_reads_every_claude_file :: proc(t: ^testing.T) {
	prices: Usage_Price_Table
	defer usage_price_table_destroy(&prices)
	usage_prices_parse(USAGE_PRICES_FIXTURE, &prices)
	g_usage_price_active = &prices
	defer g_usage_price_active = nil
	home := parity_home("files")
	defer os.remove_all(home)
	day_start, _ := usage_parse_rfc3339_unix("2026-12-02T00:00:00Z")

	// 400 sessions (the old 320-file budget dropped the rest), a workflow subagent five levels
	// down, and the ~/.config/claude root newer installs use. 1M input tokens each at $3/M.
	for i in 0 ..< 400 {
		parity_write(fmt.tprintf("%s/.claude/projects/p/s%d.jsonl", home, i), parity_claude(fmt.tprintf("s%d", i), "2026-12-02T10:00:00Z", 1_000_000))
	}
	parity_write(fmt.tprintf("%s/.claude/projects/p/sess/subagents/workflows/wf_1/agent-a.jsonl", home), parity_claude("deep", "2026-12-02T10:00:00Z", 1_000_000))
	parity_write(fmt.tprintf("%s/.config/claude/projects/q/s.jsonl", home), parity_claude("cfg", "2026-12-02T10:00:00Z", 1_000_000))

	s := parity_full(home, day_start)
	testing.expect_value(t, s.by_provider[.Claude].turns, 402)
	testing.expect_value(t, s.files_skipped[.Claude], 0)
	testing.expect(t, abs(s.by_provider[.Claude].cost_usd - 402 * 3.0) < 1e-6)

	inc: Usage_Inc_State
	defer usage_inc_reset(&inc)
	si: Usage_Today_Summary
	usage_scan_incremental_with(&inc, &si, home, day_start)
	testing.expect_value(t, si.by_provider[.Claude].turns, 402)
}

@(test)
test_usage_parity_dedup_unknown_models_and_cache_prices :: proc(t: ^testing.T) {
	prices: Usage_Price_Table
	defer usage_price_table_destroy(&prices)
	usage_prices_parse(USAGE_PRICES_FIXTURE, &prices)
	g_usage_price_active = &prices
	defer g_usage_price_active = nil
	home := parity_home("prices")
	defer os.remove_all(home)
	day_start, _ := usage_parse_rfc3339_unix("2026-12-02T00:00:00Z")

	// The same message+request in two files (a resumed session copies history) counts once.
	dup := parity_claude("dup", "2026-12-02T09:00:00Z", 1_000_000)
	parity_write(fmt.tprintf("%s/.claude/projects/p/a.jsonl", home), dup)
	parity_write(fmt.tprintf("%s/.claude/projects/p/b.jsonl", home), strings.concatenate({dup, dup}, context.temp_allocator))
	// Cache pricing: 100k reads at $0.30/M, 10k 5-minute writes at $3.75/M, 20k 1-hour writes at $6/M,
	// 1k input at $3/M, 1k output at $15/M = $0.2055.
	parity_write(fmt.tprintf("%s/.claude/projects/p/c.jsonl", home), `{"type":"assistant","timestamp":"2026-12-02T09:30:00Z","requestId":"r-c","message":{"id":"m-c","model":"claude-sonnet-4-6","usage":{"input_tokens":1000,"output_tokens":1000,"cache_read_input_tokens":100000,"cache_creation_input_tokens":30000,"cache_creation":{"ephemeral_5m_input_tokens":10000,"ephemeral_1h_input_tokens":20000}}}}` + "\n")
	// Without the breakdown every write is a 5-minute write: 40k at $3.75/M = $0.15.
	parity_write(fmt.tprintf("%s/.claude/projects/p/d.jsonl", home), `{"type":"assistant","timestamp":"2026-12-02T09:40:00Z","requestId":"r-d","message":{"id":"m-d","model":"claude-sonnet-4-6-20260101","usage":{"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":40000}}}` + "\n")
	// A model with no listed price is counted but never priced; synthetic turns are skipped.
	parity_write(fmt.tprintf("%s/.claude/projects/p/e.jsonl", home), strings.concatenate({parity_claude("unk", "2026-12-02T09:50:00Z", 5000, "claude-zeta-9"), parity_claude("syn", "2026-12-02T09:51:00Z", 5000, "<synthetic>")}, context.temp_allocator))
	// Codex: a re-emitted cumulative total is one request; an event without last_token_usage does
	// not reset the total, so the re-emission after it is still dropped.
	codex := `{"type":"turn_context","payload":{"model":"gpt-5.4"}}
{"type":"event_msg","timestamp":"2026-12-02T11:00:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":100},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":100}}}}
{"type":"event_msg","timestamp":"2026-12-02T11:00:01Z","payload":{"type":"token_count","info":null}}
{"type":"event_msg","timestamp":"2026-12-02T11:00:02Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":100},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":100}}}}
`
	parity_write(fmt.tprintf("%s/.codex/sessions/2026/12/02/rollout.jsonl", home), codex)

	s := parity_full(home, day_start)
	cl := s.by_provider[.Claude]
	testing.expect_value(t, cl.turns, 4) // dup once, c, d, unknown
	testing.expect_value(t, cl.unpriced_turns, 1)
	testing.expect_value(t, cl.unpriced_tokens, i64(5000))
	testing.expect(t, abs(cl.cost_usd - (3.0 + 0.2055 + 0.15)) < 1e-9, fmt.tprintf("claude cost %.6f", cl.cost_usd))
	testing.expect_value(t, s.by_provider[.Codex].turns, 1)
	// gpt-5.4: 1000 * $2.50/M + 100 * $15/M = $0.004
	testing.expect(t, abs(s.by_provider[.Codex].cost_usd - 0.004) < 1e-9, fmt.tprintf("codex cost %.6f", s.by_provider[.Codex].cost_usd))
	testing.expect_value(t, usage_summary_label(&s), "$3.36+ · 1.2M") // "+": some usage has no price

	inc: Usage_Inc_State
	defer usage_inc_reset(&inc)
	si: Usage_Today_Summary
	usage_scan_incremental_with(&inc, &si, home, day_start)
	testing.expect(t, abs(si.total.cost_usd - s.total.cost_usd) < 1e-9)
	testing.expect_value(t, si.total.turns, s.total.turns)
}

@(test)
test_usage_parity_local_day_boundary_and_page_matches_footer :: proc(t: ^testing.T) {
	prices: Usage_Price_Table
	defer usage_price_table_destroy(&prices)
	usage_prices_parse(USAGE_PRICES_FIXTURE, &prices)
	g_usage_price_active = &prices
	defer g_usage_price_active = nil
	home := parity_home("day")
	defer os.remove_all(home)
	// Local midnight in UTC+2 is 22:00 UTC the evening before.
	day_start, _ := usage_parse_rfc3339_unix("2026-12-02T00:00:00+02:00")
	lines := strings.concatenate({
		parity_claude("y", "2026-12-01T21:59:59.999Z", 1_000_000),      // 23:59:59 local yesterday
		parity_claude("t0", "2026-12-01T22:00:00.000Z", 1_000_000),     // 00:00 local today
		parity_claude("t1", "2026-12-02T23:30:00+02:00", 1_000_000),    // 23:30 local today
		parity_claude("old", "2026-10-01T12:00:00Z", 1_000_000),        // outside the 30-day window
	}, context.temp_allocator)
	parity_write(fmt.tprintf("%s/.claude/projects/p/s.jsonl", home), lines)

	s := parity_full(home, day_start)
	testing.expect_value(t, s.total.turns, 2)
	testing.expect_value(t, s.days[USAGE_HISTORY_DAYS - 2].by_provider[.Claude].turns, 1)
	testing.expect_value(t, s.today_hours[0][.Claude].turns, 1)
	testing.expect_value(t, s.today_hours[23][.Claude].turns, 1)

	// The usage page's Today view and the footer show the same totals.
	v := usage_build_agg_view(&s, 0)
	testing.expect_value(t, v.total.turns, s.total.turns)
	testing.expect(t, abs(v.total.cost_usd - s.total.cost_usd) < 1e-9)
	testing.expect(t, abs(s.days[USAGE_HISTORY_DAYS - 1].by_provider[.Claude].cost_usd - s.total.cost_usd) < 1e-9)
}

@(test)
test_usage_parity_incremental_append_and_rotation :: proc(t: ^testing.T) {
	prices: Usage_Price_Table
	defer usage_price_table_destroy(&prices)
	usage_prices_parse(USAGE_PRICES_FIXTURE, &prices)
	g_usage_price_active = &prices
	defer g_usage_price_active = nil
	home := parity_home("rotate")
	defer os.remove_all(home)
	day_start, _ := usage_parse_rfc3339_unix("2026-12-02T00:00:00Z")
	path := fmt.tprintf("%s/.claude/projects/p/s.jsonl", home)
	parity_write(path, parity_claude("1", "2026-12-02T10:00:00Z", 1000))

	inc: Usage_Inc_State
	defer usage_inc_reset(&inc)
	s: Usage_Today_Summary
	check :: proc(t: ^testing.T, inc: ^Usage_Inc_State, s: ^Usage_Today_Summary, home: string, day_start: i64, want_turns: int, loc := #caller_location) {
		usage_scan_incremental_with(inc, s, home, day_start)
		full := parity_full(home, day_start)
		testing.expect_value(t, s.total.turns, want_turns, loc = loc)
		testing.expect_value(t, full.total.turns, want_turns, loc = loc)
		testing.expect(t, abs(s.total.cost_usd - full.total.cost_usd) < 1e-12, loc = loc)
	}
	check(t, &inc, &s, home, day_start, 1)

	// Append: a new turn, a duplicate, and half a line still being written.
	parity_append(path, strings.concatenate({parity_claude("2", "2026-12-02T10:01:00Z", 1000), parity_claude("1", "2026-12-02T10:00:00Z", 1000), `{"type":"assistant","timestamp":"2026-12-02T10:0`}, context.temp_allocator))
	usage_scan_incremental_with(&inc, &s, home, day_start)
	testing.expect_value(t, s.total.turns, 2)
	// The writer finishes the line.
	parity_append(path, `2:00Z","requestId":"r-3","message":{"id":"m-3","model":"claude-sonnet-4-6","usage":{"input_tokens":1000,"output_tokens":0}}}` + "\n")
	check(t, &inc, &s, home, day_start, 3)

	// Rotation: a different, longer file renamed over the same path.
	tmp := fmt.tprintf("%s.new", path)
	parity_write(tmp, strings.concatenate({parity_claude("a", "2026-12-02T11:00:00Z", 1000), parity_claude("b", "2026-12-02T11:00:00Z", 1000), parity_claude("c", "2026-12-02T11:00:00Z", 1000), parity_claude("d", "2026-12-02T11:00:00Z", 1000)}, context.temp_allocator))
	_ = os.rename(tmp, path)
	check(t, &inc, &s, home, day_start, 4)

	// In-place rewrite (same file, longer, different bytes before the old offset).
	parity_write(path, strings.concatenate({parity_claude("x", "2026-12-02T12:00:00Z", 1000), parity_claude("y", "2026-12-02T12:00:00Z", 1000), parity_claude("z", "2026-12-02T12:00:00Z", 1000), parity_claude("w", "2026-12-02T12:00:00Z", 1000), parity_claude("v", "2026-12-02T12:00:00Z", 1000)}, context.temp_allocator))
	check(t, &inc, &s, home, day_start, 5)

	// Truncated to one turn.
	parity_write(path, parity_claude("q", "2026-12-02T13:00:00Z", 1000))
	check(t, &inc, &s, home, day_start, 1)

	// Unchanged: nothing re-read.
	off := inc.files[path].offset
	check(t, &inc, &s, home, day_start, 1)
	testing.expect_value(t, inc.files[path].offset, off)
}
