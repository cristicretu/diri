package diri

import "core:bytes"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// ── Unified Today's Multi-Agent Usage Tracker (Claude, Codex, Gemini, Pi, OpenCode) ─
// Mirrors Diri 1.0 `diri-usage` local transcript accounting:
// - Strictly read-only, mtime-pruned to today's local calendar day (< 2ms scan!)
// - Exact Claude (id:requestId) & Codex (CodexTotal) deduplication
// - API-equivalent USD cost estimates + total token counts per agent

Usage_Provider :: enum {
	Claude,
	Codex,
	Gemini,
	Pi,
	OpenCode,
	Grok,
}

USAGE_HISTORY_DAYS :: 30
USAGE_MAX_MODELS   :: 12
// Claude Code and Codex transcripts are append-only JSONL read incrementally, so every in-window
// file is read, as Diri 1.0 did. A file budget here dropped most of a busy day: directory order is
// not newest-first, and 1,185 in-window Claude files against a 320 budget left today at $5 of $407.
USAGE_JSONL_NO_LIMIT :: max(int)

Usage_Bucket :: struct {
	input_tokens:           i64,
	output_tokens:          i64,
	cache_read_tokens:      i64,
	cache_write_tokens:     i64,
	cost_usd:               f64,
	billed_cost_usd:        f64, // actual charges reported by the provider
	estimated_cost_usd:     f64, // list-price API estimates (LiteLLM)
	cache_read_savings_usd: f64,
	turns:                  int,
	unpriced_tokens:        i64, // tokens of turns whose model has no LiteLLM price (cost not counted)
	unpriced_turns:         int,
}

Usage_Day_Bucket :: struct {
	day_unix:    i64,
	by_provider: [Usage_Provider]Usage_Bucket,
}

Usage_Model_Row :: struct {
	provider:       Usage_Provider,
	name_buf:       [64]u8,
	name_len:       int,
	days_cost:      [USAGE_HISTORY_DAYS]f64,
	days_billed:    [USAGE_HISTORY_DAYS]f64,
	days_estimated: [USAGE_HISTORY_DAYS]f64,
	days_toks:      [USAGE_HISTORY_DAYS]i64,
	days_turns:     [USAGE_HISTORY_DAYS]int,
	days_unpriced_toks: [USAGE_HISTORY_DAYS]i64,
}

Usage_Today_Summary :: struct {
	scanned:        bool,
	last_scan_sec:  f64,
	total:          Usage_Bucket,
	by_provider:    [Usage_Provider]Usage_Bucket,
	day_start_unix: i64,
	label_buf:      [48]u8,
	label_len:      int,
	// Multi-day & hourly analytics for Diri 1.0 style Usage Graphs
	days:           [USAGE_HISTORY_DAYS]Usage_Day_Bucket,
	today_hours:    [24][Usage_Provider]Usage_Bucket,
	models:         [USAGE_MAX_MODELS]Usage_Model_Row,
	model_count:    int,
	// LiteLLM price list the scan used (0 models = none cached yet, everything unpriced)
	prices_count:        int,
	prices_updated_unix: i64,
	// In-window transcript files not read because a provider's file budget ran out
	files_skipped:       [Usage_Provider]int,
}

usage_provider_name :: proc(p: Usage_Provider) -> string {
	switch p {
	case .Claude:   return "Claude Code"
	case .Codex:    return "Codex"
	case .Gemini:   return "Gemini"
	case .Pi:       return "Pi"
	case .OpenCode: return "OpenCode"
	case .Grok:     return "Grok Build"
	}
	return ""
}

usage_provider_logo_id :: proc(p: Usage_Provider) -> Logo_Kind {
	switch p {
	case .Claude:   return .Claude
	case .Codex:    return .Codex
	case .Gemini:   return .Gemini
	case .Pi:       return .Pi
	case .OpenCode: return .OpenCode
	case .Grok:     return .Grok
	}
	return .None
}

usage_bucket_total_tokens :: proc(b: Usage_Bucket) -> i64 {
	return b.input_tokens + b.output_tokens + b.cache_read_tokens + b.cache_write_tokens
}

usage_bucket_add :: proc(dst: ^Usage_Bucket, add: Usage_Bucket) {
	dst.input_tokens += add.input_tokens
	dst.output_tokens += add.output_tokens
	dst.cache_read_tokens += add.cache_read_tokens
	dst.cache_write_tokens += add.cache_write_tokens
	dst.cost_usd += add.cost_usd
	dst.billed_cost_usd += add.billed_cost_usd
	dst.estimated_cost_usd += add.estimated_cost_usd
	dst.cache_read_savings_usd += add.cache_read_savings_usd
	dst.turns += add.turns
	dst.unpriced_tokens += add.unpriced_tokens
	dst.unpriced_turns += add.unpriced_turns
}

usage_summary_files_skipped :: proc(s: ^Usage_Today_Summary) -> int {
	n := 0
	for p in Usage_Provider do n += s.files_skipped[p]
	return n
}

// Records a single parsed usage turn into Today, 30-day daily history, 24h today hours, and per-model breakdown!
usage_record_history :: proc(
	hist: ^Usage_Today_Summary,
	provider: Usage_Provider,
	model_in: string,
	ts_unix: i64,
	b: Usage_Bucket,
) {
	if hist == nil do return
	win_start := hist.day_start_unix - i64(USAGE_HISTORY_DAYS - 1) * 86400
	if ts_unix < win_start do return
	// A turn stamped after today (clock skew) still counts in the footer's today total, so it
	// lands in today here too: the usage page and the footer must show the same number.
	day_idx := min(int((ts_unix - win_start) / 86400), USAGE_HISTORY_DAYS - 1)
	if day_idx < 0 do return
	if g_usage_inc_active != nil do g_usage_inc_active.max_ts = max(g_usage_inc_active.max_ts, ts_unix)

	usage_bucket_add(&hist.days[day_idx].by_provider[provider], b)
	if day_idx == USAGE_HISTORY_DAYS - 1 {
		hr := clamp(int((ts_unix - hist.day_start_unix) / 3600), 0, 23)
		usage_bucket_add(&hist.today_hours[hr][provider], b)
	}

	// Accumulate into per-model table (up to USAGE_MAX_MODELS distinct models)
	mname := len(model_in) > 0 ? model_in : usage_provider_name(provider)
	// Strip date suffixes like "-20251001" for cleaner chart labels if long
	toks := usage_bucket_total_tokens(b)
	mi := -1
	for i in 0 ..< hist.model_count {
		if hist.models[i].provider == provider && string(hist.models[i].name_buf[:hist.models[i].name_len]) == mname {
			mi = i
			break
		}
	}
	if mi < 0 {
		if hist.model_count < USAGE_MAX_MODELS {
			mi = hist.model_count
			hist.model_count += 1
			hist.models[mi] = Usage_Model_Row{provider = provider}
			n := min(len(mname), len(hist.models[mi].name_buf))
			copy(hist.models[mi].name_buf[:n], mname[:n])
			hist.models[mi].name_len = n
		} else {
			// Replace lowest-cost slot if this turn's cost beats it
			if g_usage_inc_active != nil do g_usage_inc_active.models_full = true
			min_i := 0
			min_c := f64(1e30)
			for i in 0 ..< USAGE_MAX_MODELS {
				sc: f64 = 0
				for d in 0 ..< USAGE_HISTORY_DAYS do sc += hist.models[i].days_cost[d]
				if sc < min_c {
					min_c = sc
					min_i = i
				}
			}
			if b.cost_usd > min_c {
				mi = min_i
				hist.models[mi] = Usage_Model_Row{provider = provider}
				n := min(len(mname), len(hist.models[mi].name_buf))
				copy(hist.models[mi].name_buf[:n], mname[:n])
				hist.models[mi].name_len = n
			}
		}
	}
	if mi >= 0 {
		hist.models[mi].days_cost[day_idx] += b.cost_usd
		hist.models[mi].days_billed[day_idx] += b.billed_cost_usd
		hist.models[mi].days_estimated[day_idx] += b.estimated_cost_usd
		hist.models[mi].days_toks[day_idx] += toks
		hist.models[mi].days_turns[day_idx] += b.turns
		hist.models[mi].days_unpriced_toks[day_idx] += b.unpriced_tokens
	}
}

// Formats a local day_unix timestamp as short label "Nov 26" / "Dec 2" (inverse Howard Hinnant algorithm)
usage_format_day_label :: proc(day_unix: i64, buf: []u8) -> string {
	// Shift +12h so local-midnight Unix timestamps (even UTC+12/-12) land squarely on the right calendar day
	z := (day_unix + 43200) / 86400 + 719468
	era := (z >= 0 ? z : z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day := int(doy - (153 * mp + 2) / 5 + 1)
	mo := int(mp + (mp < 10 ? 3 : -9))
	months := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	mstr := (mo >= 1 && mo <= 12) ? months[mo - 1] : "Day"
	return fmt.bprintf(buf, "%s %d", mstr, day)
}

usage_format_tokens :: proc(buf: []u8, toks: i64) -> string {
	if toks >= 1_000_000_000 {
		return fmt.bprintf(buf, "%.1fB", f64(toks) / 1_000_000_000.0)
	}
	if toks >= 1_000_000 {
		return fmt.bprintf(buf, "%.1fM", f64(toks) / 1_000_000.0)
	}
	if toks >= 1_000 {
		return fmt.bprintf(buf, "%.1fK", f64(toks) / 1_000.0)
	}
	return fmt.bprintf(buf, "%d", toks)
}

usage_format_cost :: proc(buf: []u8, usd: f64) -> string {
	if usd >= 100.0 {
		return fmt.bprintf(buf, "$%.0f", usd)
	}
	if usd >= 10.0 {
		return fmt.bprintf(buf, "$%.2f", usd)
	}
	return fmt.bprintf(buf, "$%.2f", max(0.0, usd))
}

usage_summary_label :: proc(s: ^Usage_Today_Summary) -> string {
	if s.label_len <= 0 do return "$0.00"
	return string(s.label_buf[:s.label_len])
}

usage_refresh_label :: proc(s: ^Usage_Today_Summary) {
	cbuf: [24]u8
	tbuf: [24]u8
	cstr := usage_format_bucket_cost(cbuf[:], s.total)
	tot := usage_bucket_total_tokens(s.total)
	lbl: string
	if tot > 0 {
		tstr := usage_format_tokens(tbuf[:], tot)
		lbl = fmt.bprintf(s.label_buf[:], "%s · %s", cstr, tstr)
	} else {
		lbl = fmt.bprintf(s.label_buf[:], "%s", cstr)
	}
	s.label_len = len(lbl)
}

// Fast RFC3339 UTC timestamp parser ("YYYY-MM-DDTHH:MM:SS...") -> Unix seconds
usage_parse_rfc3339_unix :: proc(ts: string) -> (i64, bool) {
	if len(ts) < 19 || ts[4] != '-' || ts[7] != '-' || (ts[10] != 'T' && ts[10] != ' ') || ts[13] != ':' || ts[16] != ':' {
		return 0, false
	}
	yr, ok1 := strconv.parse_int(ts[0:4])
	mo, ok2 := strconv.parse_int(ts[5:7])
	dy, ok3 := strconv.parse_int(ts[8:10])
	hr, ok4 := strconv.parse_int(ts[11:13])
	mn, ok5 := strconv.parse_int(ts[14:16])
	sc, ok6 := strconv.parse_int(ts[17:19])
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || !ok6 do return 0, false
	if mo < 1 || mo > 12 || dy < 1 || dy > 31 || hr < 0 || hr > 23 || mn < 0 || mn > 59 || sc < 0 || sc > 60 do return 0, false

	// Howard Hinnant days-from-civil algorithm (exact Gregorian calendar -> Unix days)
	y := i64(yr) - (mo <= 2 ? 1 : 0)
	era := (y >= 0 ? y : y - 399) / 400
	yoe := y - era * 400
	mp := i64(mo) + (mo > 2 ? -3 : 9)
	doy := (153 * mp + 2) / 5 + i64(dy) - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	days := era * 146097 + doe - 719468
	secs := days * 86400 + i64(hr) * 3600 + i64(mn) * 60 + i64(sc)

	// Optional timezone offset (+HH:MM / -HH:MM) after fractional seconds
	rest := ts[19:]
	for len(rest) > 0 && (rest[0] == '.' || (rest[0] >= '0' && rest[0] <= '9')) {
		rest = rest[1:]
	}
	if len(rest) >= 6 && (rest[0] == '+' || rest[0] == '-') && rest[3] == ':' {
		oh, o1 := strconv.parse_int(rest[1:3])
		om, o2 := strconv.parse_int(rest[4:6])
		if o1 && o2 {
			off := i64(oh * 3600 + om * 60)
			if rest[0] == '+' do secs -= off
			else do secs += off
		}
	}
	return secs, true
}

// Turns already counted, and the day (since 1970, in local days) each was counted on.
Usage_Seen :: map[u64]i32

usage_seen_before :: proc(seen: ^Usage_Seen, id: u64, ts_unix: i64, hist: ^Usage_Today_Summary) -> bool {
	day: i32
	if hist != nil {
		win_start := hist.day_start_unix - i64(USAGE_HISTORY_DAYS - 1) * 86400
		day = i32(win_start / 86400 + min((ts_unix - win_start) / 86400, USAGE_HISTORY_DAYS - 1))
	}
	first, ok := seen[id]
	if !ok do seen[id] = day
	// The first copy leaves the window before this one: then this one counts (usage_inc_roll).
	else if first < day && g_usage_inc_active != nil do g_usage_inc_active.split_days[first] = {}
	return ok
}

usage_fnv1a :: proc(a, b: string) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for c in transmute([]u8)a {
		h ~= u64(c)
		h *= 0x00000100000001b3
	}
	h ~= ':'
	h *= 0x00000100000001b3
	for c in transmute([]u8)b {
		h ~= u64(c)
		h *= 0x00000100000001b3
	}
	return h
}

// Substring test for the per-line filters. strings.contains is a byte-at-a-time Rabin-Karp, and
// these filters see every byte of every transcript (7.8 GB in a busy 30-day window); this jumps
// between occurrences of one less common needle byte (`anchor`) with the SIMD bytes.index_byte.
usage_contains :: proc(s, needle: string, anchor: int) -> bool {
	if len(needle) == 0 do return true
	if anchor < 0 || anchor >= len(needle) || len(s) < len(needle) do return strings.contains(s, needle)
	c := needle[anchor]
	b := transmute([]u8)s
	i := anchor
	last := len(s) - len(needle) + anchor // last index the anchor byte can sit at
	for i <= last {
		k := bytes.index_byte(b[i:last + 1], c)
		if k < 0 do return false
		i += k
		if s[i - anchor:i - anchor + len(needle)] == needle do return true
		i += 1
	}
	return false
}

// strings.index for needles in transcript lines, which run to 256 KB: jumps between occurrences of
// the needle's least common letter with the SIMD bytes.index_byte.
index_fast :: proc(s, needle: string) -> int {
	if len(needle) == 0 do return 0
	if len(s) < len(needle) do return -1
	RARE_FIRST :: "qzxjkvwybgpf_mhudlcrsniaote" // letters of JSON text, least common first
	anchor, best := 0, len(RARE_FIRST)
	for i in 0 ..< len(needle) {
		if r := strings.index_byte(RARE_FIRST, needle[i]); r >= 0 && r < best do anchor, best = i, r
	}
	b := transmute([]u8)s
	i := anchor
	last := len(s) - len(needle) + anchor
	for i <= last {
		k := bytes.index_byte(b[i:last + 1], needle[anchor])
		if k < 0 do return -1
		i += k
		if s[i - anchor:i - anchor + len(needle)] == needle do return i - anchor
		i += 1
	}
	return -1
}

// Where the value of `"key":` starts in `s`; -1 when the key isn't there.
@(private = "file")
usage_json_value_at :: proc(s, key: string) -> int {
	pat_buf: [96]u8
	pat := fmt.bprintf(pat_buf[:], "\"%s\":", key)
	idx := index_fast(s, pat)
	return idx < 0 ? -1 : idx + len(pat)
}

// Fast zero-alloc JSON integer extractor for flat key `"key":1234` inside a substring
usage_extract_json_i64 :: proc(s, key: string) -> (i64, bool) {
	i := usage_json_value_at(s, key)
	if i < 0 do return 0, false
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') do i += 1
	if i >= len(s) do return 0, false
	start := i
	if s[i] == '-' do i += 1
	for i < len(s) && s[i] >= '0' && s[i] <= '9' do i += 1
	if i <= start do return 0, false
	v, ok := strconv.parse_i64(s[start:i])
	return max(0, v), ok
}

usage_extract_json_f64 :: proc(s, key: string) -> (f64, bool) {
	i := usage_json_value_at(s, key)
	if i < 0 do return 0, false
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') do i += 1
	start := i
	for i < len(s) && ((s[i] >= '0' && s[i] <= '9') || s[i] == '.' || s[i] == '-' || s[i] == 'e' || s[i] == 'E' || s[i] == '+') do i += 1
	if i <= start do return 0, false
	v, ok := strconv.parse_f64(s[start:i])
	return max(0.0, v), ok
}

// Slice out balanced `{ ... }` object starting at key `"key":{`
usage_extract_json_obj :: proc(s, key: string) -> (string, bool) {
	i := usage_json_value_at(s, key)
	if i < 0 do return "", false
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') do i += 1
	if i >= len(s) || s[i] != '{' do return "", false
	depth := 0
	in_str := false
	esc := false
	start := i
	for i < len(s) {
		ch := s[i]
		if in_str {
			if esc { esc = false }
			else if ch == '\\' { esc = true }
			else if ch == '"' { in_str = false }
		} else {
			if ch == '"' { in_str = true }
			else if ch == '{' { depth += 1 }
			else if ch == '}' {
				depth -= 1
				if depth == 0 do return s[start : i + 1], true
			}
		}
		i += 1
	}
	return "", false
}

// ── Per-Agent Transcript Parsers (All Filtered to `ts >= day_start_unix`) ────

usage_parse_claude_jsonl :: proc(content: string, min_unix: i64, seen: ^Usage_Seen, out: ^Usage_Bucket, hist: ^Usage_Today_Summary = nil) {
	s := content
	for line in strings.split_lines_iterator(&s) {
		if len(line) < 32 || !usage_contains(line, "\"usage\"", 4) || !usage_contains(line, "\"assistant\"", 6) do continue
		ts_str, has_ts := extract_json_string_field(line, "timestamp")
		if !has_ts do continue
		ts_unix, ok_ts := usage_parse_rfc3339_unix(ts_str)
		if !ok_ts || ts_unix < min_unix do continue

		msg_obj, has_msg := usage_extract_json_obj(line, "message")
		if !has_msg do continue
		usage_obj, has_u := usage_extract_json_obj(msg_obj, "usage")
		if !has_u do continue

		model, _ := extract_json_string_field(msg_obj, "model")
		if model == "<synthetic>" do continue

		// Exact Diri 1.0 dedup: message.id + requestId
		mid, has_mid := extract_json_string_field(msg_obj, "id")
		rid, has_rid := extract_json_string_field(line, "requestId")
		if has_mid && has_rid {
			h := usage_fnv1a(mid, rid)
			if usage_seen_before(seen, h, ts_unix, hist) do continue
		}

		inp, _ := usage_extract_json_i64(usage_obj, "input_tokens")
		outp, _ := usage_extract_json_i64(usage_obj, "output_tokens")
		cr, _ := usage_extract_json_i64(usage_obj, "cache_read_input_tokens")
		cw, _ := usage_extract_json_i64(usage_obj, "cache_creation_input_tokens")
		w5m := cw
		w1h: i64 = 0
		if cc_obj, has_cc := usage_extract_json_obj(usage_obj, "cache_creation"); has_cc {
			w5m, _ = usage_extract_json_i64(cc_obj, "ephemeral_5m_input_tokens")
			w1h, _ = usage_extract_json_i64(cc_obj, "ephemeral_1h_input_tokens")
		}

		b := Usage_Bucket{
			input_tokens       = inp,
			output_tokens      = outp,
			cache_read_tokens  = cr,
			cache_write_tokens = cw,
			turns              = 1,
		}
		usage_apply_price(&b, model, Usage_Turn_Tokens{uncached_input = inp, cache_read = cr, cache_write_5m = max(i64(0), cw - w1h), cache_write_1h = w1h, output = outp})
		if hist != nil {
			usage_record_history(hist, .Claude, model, ts_unix, b)
			if ts_unix >= hist.day_start_unix do usage_bucket_add(out, b)
		} else {
			usage_bucket_add(out, b)
		}
	}
}

usage_parse_codex_jsonl :: proc(content: string, day_start_unix: i64, out: ^Usage_Bucket) {
	model := ""
	has_prev_tot := false
	prev_tot_i, prev_tot_c, prev_tot_o: i64

	s := content
	for line in strings.split_lines_iterator(&s) {
		if len(line) < 20 do continue
		if usage_contains(line, "\"turn_context\"", 5) {
			if p, ok_p := usage_extract_json_obj(line, "payload"); ok_p {
				if m, ok_m := extract_json_string_field(p, "model"); ok_m {
					model = m
				}
			}
			continue
		}
		if !usage_contains(line, "\"token_count\"", 6) do continue
		ts_str, has_ts := extract_json_string_field(line, "timestamp")
		if !has_ts do continue
		ts_unix, ok_ts := usage_parse_rfc3339_unix(ts_str)
		if !ok_ts do continue
		// Diri 1.0 order: an event without per-request usage leaves the cumulative total alone.
		last_obj, has_last := usage_extract_json_obj(line, "last_token_usage")
		if !has_last do continue

		// Exact Diri 1.0 CodexTotal dedup across cumulative re-emissions
		if tot_obj, has_tot := usage_extract_json_obj(line, "total_token_usage"); has_tot {
			ti, _ := usage_extract_json_i64(tot_obj, "input_tokens")
			tc, _ := usage_extract_json_i64(tot_obj, "cached_input_tokens")
			to, _ := usage_extract_json_i64(tot_obj, "output_tokens")
			if has_prev_tot && ti == prev_tot_i && tc == prev_tot_c && to == prev_tot_o do continue
			has_prev_tot = true
			prev_tot_i, prev_tot_c, prev_tot_o = ti, tc, to
		} else {
			has_prev_tot = false
		}

		if ts_unix < day_start_unix do continue

		inp, _ := usage_extract_json_i64(last_obj, "input_tokens")
		cached, _ := usage_extract_json_i64(last_obj, "cached_input_tokens")
		if cached > inp do cached = inp
		outp, _ := usage_extract_json_i64(last_obj, "output_tokens")
		if inp + outp <= 0 do continue

		uncached := inp - cached
		b := Usage_Bucket{
			input_tokens      = uncached,
			output_tokens     = outp,
			cache_read_tokens = cached,
			turns             = 1,
		}
		usage_apply_price(&b, model, Usage_Turn_Tokens{uncached_input = uncached, cache_read = cached, output = outp})
		usage_bucket_add(out, b)
	}
}

usage_parse_pi_jsonl :: proc(content: string, min_unix: i64, out: ^Usage_Bucket, hist: ^Usage_Today_Summary = nil) {
	s := content
	for line in strings.split_lines_iterator(&s) {
		if len(line) < 24 || !usage_contains(line, "\"usage\"", 4) do continue
		ts_unix: i64 = (hist != nil) ? hist.day_start_unix : min_unix
		ts_str, has_ts := extract_json_string_field(line, "timestamp")
		if has_ts {
			if parsed, ok := usage_parse_rfc3339_unix(ts_str); ok {
				if parsed < min_unix do continue
				ts_unix = parsed
			}
		}
		usage_obj, has_u := usage_extract_json_obj(line, "usage")
		if !has_u do continue
		inp, _ := usage_extract_json_i64(usage_obj, "input")
		outp, _ := usage_extract_json_i64(usage_obj, "output")
		cr, _ := usage_extract_json_i64(usage_obj, "cacheRead")
		cw, _ := usage_extract_json_i64(usage_obj, "cacheWrite")
		if inp + outp + cr + cw <= 0 do continue

		model, _ := extract_json_string_field(line, "model")
		reported: f64 = 0
		has_reported := false
		if cost_obj, has_c := usage_extract_json_obj(usage_obj, "cost"); has_c {
			reported, has_reported = usage_extract_json_f64(cost_obj, "total")
		}
		b := Usage_Bucket{
			input_tokens       = inp,
			output_tokens      = outp,
			cache_read_tokens  = cr,
			cache_write_tokens = cw,
			turns              = 1,
		}
		usage_apply_price(&b, model, Usage_Turn_Tokens{uncached_input = inp, cache_read = cr, cache_write_5m = cw, output = outp})
		// Pi records the provider's own cost; it beats a list-price estimate.
		if has_reported && (reported > 0 || b.unpriced_tokens > 0) {
			b.cost_usd = reported
			b.billed_cost_usd = reported
			b.estimated_cost_usd = 0
			b.unpriced_tokens = 0
			b.unpriced_turns = 0
		}
		if hist != nil {
			usage_record_history(hist, .Pi, model, ts_unix, b)
			if ts_unix >= hist.day_start_unix do usage_bucket_add(out, b)
		} else {
			usage_bucket_add(out, b)
		}
	}
}

usage_parse_gemini_json :: proc(content: string, min_unix: i64, out: ^Usage_Bucket, hist: ^Usage_Today_Summary = nil) {
	// Gemini CLI session JSON contains `"messages":[ ... {"timestamp":"...","tokens":{"input":...,"output":...,"cached":...},"model":"..."} ]`
	rest := content
	for {
		idx := strings.index(rest, "\"tokens\"")
		if idx < 0 do break
		win_start := max(0, idx - 260)
		win_end := min(len(rest), idx + 360)
		chunk := rest[win_start:win_end]
		rest = rest[idx + 8:]

		ts_unix: i64 = (hist != nil) ? hist.day_start_unix : min_unix
		if ts_str, has_ts := extract_json_string_field(chunk, "timestamp"); has_ts {
			if parsed, ok := usage_parse_rfc3339_unix(ts_str); ok {
				if parsed < min_unix do continue
				ts_unix = parsed
			}
		}
		tok_obj, has_tok := usage_extract_json_obj(chunk, "tokens")
		if !has_tok do continue
		inp, _ := usage_extract_json_i64(tok_obj, "input")
		outp, _ := usage_extract_json_i64(tok_obj, "output")
		thoughts, _ := usage_extract_json_i64(tok_obj, "thoughts")
		cached, _ := usage_extract_json_i64(tok_obj, "cached")
		if inp + outp + thoughts + cached <= 0 do continue

		model, _ := extract_json_string_field(chunk, "model")
		uncached := max(i64(0), inp - cached)
		b := Usage_Bucket{
			input_tokens      = uncached,
			output_tokens     = outp + thoughts,
			cache_read_tokens = cached,
			turns             = 1,
		}
		usage_apply_price(&b, model, Usage_Turn_Tokens{uncached_input = uncached, cache_read = cached, output = outp + thoughts})
		if hist != nil {
			usage_record_history(hist, .Gemini, model, ts_unix, b)
			if ts_unix >= hist.day_start_unix do usage_bucket_add(out, b)
		} else {
			usage_bucket_add(out, b)
		}
	}
}

// Antigravity CLI (`agy`) per-turn Gemini transcript JSONL:
// `~/.gemini/antigravity-cli/brain/<cid>/.system_generated/logs/transcript.jsonl`
// Each line has: `{"created_at":"...","model":"gemini-4-neon-high","input_tokens":N,"cache_read_tokens":N,"output_tokens":N}`
usage_parse_antigravity_jsonl :: proc(content: string, min_unix: i64, out: ^Usage_Bucket, hist: ^Usage_Today_Summary = nil) {
	rest := content
	for line in strings.split_lines_iterator(&rest) {
		if !strings.contains(line, "\"input_tokens\"") && !strings.contains(line, "\"output_tokens\"") do continue
		ts_unix: i64 = (hist != nil) ? hist.day_start_unix : min_unix
		if ts_str, has_ts := extract_json_string_field(line, "created_at"); has_ts {
			if parsed, ok := usage_parse_rfc3339_unix(ts_str); ok {
				if parsed < min_unix do continue
				ts_unix = parsed
			}
		}
		inp, _ := usage_extract_json_i64(line, "input_tokens")
		outp, _ := usage_extract_json_i64(line, "output_tokens")
		cr, _ := usage_extract_json_i64(line, "cache_read_tokens")
		if inp + outp + cr <= 0 do continue

		model, _ := extract_json_string_field(line, "model")
		b := Usage_Bucket{
			input_tokens      = inp,
			output_tokens     = outp,
			cache_read_tokens = cr,
			turns             = 1,
		}
		usage_apply_price(&b, model, Usage_Turn_Tokens{uncached_input = inp, cache_read = cr, output = outp})
		if hist != nil {
			usage_record_history(hist, .Gemini, model, ts_unix, b)
			if ts_unix >= hist.day_start_unix do usage_bucket_add(out, b)
		} else {
			usage_bucket_add(out, b)
		}
	}
}

// Constant-memory streaming JSONL reader (64 KiB read buffer -> 0 multi-hundred-MB spikes!).
// Skips ultra-long base64 image lines (> 256 KiB) without buffering them in RAM.
@(private = "file")
usage_stream_jsonl_file :: proc(
	path: string,
	min_unix: i64,
	provider: Usage_Provider,
	is_agy: bool,
	seen: ^Usage_Seen,
	out: ^Usage_Bucket,
	hist: ^Usage_Today_Summary,
) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)

	chunk: [65536]u8
	line_buf := make([dynamic]u8, 0, 8192, context.allocator)
	defer delete(line_buf)
	MAX_LINE_BYTES :: 262144
	skipping_long := false

	// Persistent per-file Codex state across streamed lines
	codex_model_buf: [96]u8
	codex_model_len := 0
	has_prev_tot := false
	prev_tot_i, prev_tot_c, prev_tot_o: i64

	// Incremental scan (usage_incremental.odin): resume after the last complete line read before.
	inc_file := usage_inc_file_begin(path, f)
	if inc_file == USAGE_INC_UNCHANGED do return
	read_pos, last_line_end: i64
	if inc_file != nil {
		read_pos = inc_file.offset
		last_line_end = inc_file.offset
		codex_model_buf = inc_file.codex_model_buf
		codex_model_len = inc_file.codex_model_len
		has_prev_tot = inc_file.has_prev_tot
		prev_tot_i, prev_tot_c, prev_tot_o = inc_file.prev_tot_i, inc_file.prev_tot_c, inc_file.prev_tot_o
	}

	dispatch_line :: proc(
		line: string,
		min_unix: i64,
		provider: Usage_Provider,
		is_agy: bool,
		seen: ^Usage_Seen,
		out: ^Usage_Bucket,
		hist: ^Usage_Today_Summary,
		codex_model_buf: ^[96]u8,
		codex_model_len: ^int,
		has_prev_tot: ^bool,
		prev_tot_i, prev_tot_c, prev_tot_o: ^i64,
	) {
		if len(line) < 20 do return
		if is_agy {
			usage_parse_antigravity_jsonl(line, min_unix, out, hist)
			return
		}
		#partial switch provider {
		case .Claude:
			usage_parse_claude_jsonl(line, min_unix, seen, out, hist)
		case .Pi:
			usage_parse_pi_jsonl(line, min_unix, out, hist)
		case .Grok:
			usage_parse_grok_jsonl(line, min_unix, seen, out, hist)
		case .Codex:
			if usage_contains(line, "\"turn_context\"", 5) {
				if p, ok_p := usage_extract_json_obj(line, "payload"); ok_p {
					if m, ok_m := extract_json_string_field(p, "model"); ok_m {
						n := min(len(m), len(codex_model_buf^))
						copy(codex_model_buf[:n], m[:n])
						codex_model_len^ = n
					}
				}
				return
			}
			if !usage_contains(line, "\"token_count\"", 6) do return
			ts_str, has_ts := extract_json_string_field(line, "timestamp")
			if !has_ts do return
			ts_unix, ok_ts := usage_parse_rfc3339_unix(ts_str)
			if !ok_ts do return
			last_obj, has_last := usage_extract_json_obj(line, "last_token_usage")
			if !has_last do return
			if tot_obj, has_tot := usage_extract_json_obj(line, "total_token_usage"); has_tot {
				ti, _ := usage_extract_json_i64(tot_obj, "input_tokens")
				tc, _ := usage_extract_json_i64(tot_obj, "cached_input_tokens")
				to, _ := usage_extract_json_i64(tot_obj, "output_tokens")
				if has_prev_tot^ && ti == prev_tot_i^ && tc == prev_tot_c^ && to == prev_tot_o^ do return
				has_prev_tot^ = true
				prev_tot_i^, prev_tot_c^, prev_tot_o^ = ti, tc, to
			} else {
				has_prev_tot^ = false
			}
			if ts_unix < min_unix do return
			inp, _ := usage_extract_json_i64(last_obj, "input_tokens")
			cached, _ := usage_extract_json_i64(last_obj, "cached_input_tokens")
			if cached > inp do cached = inp
			outp, _ := usage_extract_json_i64(last_obj, "output_tokens")
			if inp + outp <= 0 do return
			uncached := inp - cached
			eff_model := (codex_model_len^ > 0) ? string(codex_model_buf[:codex_model_len^]) : "codex"
			b := Usage_Bucket{
				input_tokens      = uncached,
				output_tokens     = outp,
				cache_read_tokens = cached,
				turns             = 1,
			}
			usage_apply_price(&b, eff_model, Usage_Turn_Tokens{uncached_input = uncached, cache_read = cached, output = outp})
			if hist != nil {
				usage_record_history(hist, .Codex, eff_model, ts_unix, b)
				if ts_unix >= hist.day_start_unix do usage_bucket_add(out, b)
			} else {
				usage_bucket_add(out, b)
			}
		}
	}

	for {
		n, rerr := os.read(f, chunk[:])
		if n > 0 {
			data := chunk[:n]
			start := 0
			for start < len(data) {
				nl := bytes.index_byte(data[start:], '\n') // SIMD: most bytes are in long tool-output lines
				if nl < 0 do break
				i := start + nl
				{
					last_line_end = read_pos + i64(i) + 1
					if !skipping_long {
						seg := data[start:i]
						if len(line_buf) == 0 {
							dispatch_line(string(seg), min_unix, provider, is_agy, seen, out, hist, &codex_model_buf, &codex_model_len, &has_prev_tot, &prev_tot_i, &prev_tot_c, &prev_tot_o)
						} else if len(line_buf) + len(seg) <= MAX_LINE_BYTES {
							append(&line_buf, ..seg)
							dispatch_line(string(line_buf[:]), min_unix, provider, is_agy, seen, out, hist, &codex_model_buf, &codex_model_len, &has_prev_tot, &prev_tot_i, &prev_tot_c, &prev_tot_o)
						}
					}
					clear(&line_buf)
					skipping_long = false
					start = i + 1
				}
			}
			if start < len(data) && !skipping_long {
				rem := data[start:]
				if len(line_buf) + len(rem) <= MAX_LINE_BYTES {
					append(&line_buf, ..rem)
				} else {
					clear(&line_buf)
					skipping_long = true
				}
			}
		}
		read_pos += i64(max(n, 0))
		if rerr != nil || n == 0 do break
	}
	if inc_file != nil {
		// A trailing line without its newline is still being written: read it next scan.
		usage_inc_file_end(inc_file, f, last_line_end)
		inc_file.codex_model_buf = codex_model_buf
		inc_file.codex_model_len = codex_model_len
		inc_file.has_prev_tot = has_prev_tot
		inc_file.prev_tot_i, inc_file.prev_tot_c, inc_file.prev_tot_o = prev_tot_i, prev_tot_c, prev_tot_o
		return
	}
	if !skipping_long && len(line_buf) >= 20 {
		dispatch_line(string(line_buf[:]), min_unix, provider, is_agy, seen, out, hist, &codex_model_buf, &codex_model_len, &has_prev_tot, &prev_tot_i, &prev_tot_c, &prev_tot_o)
	}
}

// Fast mtime-pruned scan of `~/.gemini/antigravity-cli/brain/<cid>/.system_generated/logs/transcript.jsonl`
usage_scan_antigravity_transcripts :: proc(home: string, min_unix: i64, out: ^Usage_Bucket, hist: ^Usage_Today_Summary = nil) {
	brain_dir := fmt.tprintf("%s/.gemini/antigravity-cli/brain", home)
	if !os.exists(brain_dir) do return
	fis, err := os.read_all_directory_by_path(brain_dir, context.temp_allocator)
	if err != nil do return
	budget := 180
	for fi in fis {
		if fi.type != .Directory do continue
		tf := fmt.tprintf("%s/.system_generated/logs/transcript.jsonl", fi.fullpath)
		st, serr := os.stat(tf, context.temp_allocator)
		if serr != nil || st.type != .Regular do continue
		if time.to_unix_seconds(st.modification_time) < min_unix do continue
		if budget <= 0 {
			if hist != nil do hist.files_skipped[.Gemini] += 1
			continue
		}
		budget -= 1
		usage_stream_jsonl_file(tf, min_unix, .Gemini, true, nil, out, hist)
	}
}

usage_parse_opencode_json :: proc(content: string, min_unix: i64, out: ^Usage_Bucket, hist: ^Usage_Today_Summary = nil) {
	if !strings.contains(content, "\"tokens\"") do return
	// OpenCode message JSON stores time.created in ms
	ts_unix: i64 = (hist != nil) ? hist.day_start_unix : min_unix
	if time_obj, has_t := usage_extract_json_obj(content, "time"); has_t {
		if created_ms, ok := usage_extract_json_i64(time_obj, "created"); ok && created_ms > 0 {
			if created_ms / 1000 < min_unix do return
			ts_unix = created_ms / 1000
		}
	}
	tok_obj, has_tok := usage_extract_json_obj(content, "tokens")
	if !has_tok do return
	inp, _ := usage_extract_json_i64(tok_obj, "input")
	outp, _ := usage_extract_json_i64(tok_obj, "output")
	cr, cw: i64
	if c_obj, has_c := usage_extract_json_obj(tok_obj, "cache"); has_c {
		cr, _ = usage_extract_json_i64(c_obj, "read")
		cw, _ = usage_extract_json_i64(c_obj, "write")
	}
	if inp + outp + cr + cw <= 0 do return
	reported, has_reported := usage_extract_json_f64(content, "cost")
	model, _ := extract_json_string_field(content, "modelID")
	b := Usage_Bucket{
		input_tokens       = inp,
		output_tokens      = outp,
		cache_read_tokens  = cr,
		cache_write_tokens = cw,
		turns              = 1,
	}
	// OpenCode records the provider's own cost; fall back to list prices only when it is absent.
	if has_reported {
		b.cost_usd = reported
		b.billed_cost_usd = reported
		b.estimated_cost_usd = 0
	} else {
		usage_apply_price(&b, model, Usage_Turn_Tokens{uncached_input = inp, cache_read = cr, cache_write_5m = cw, output = outp})
	}
	if hist != nil {
		usage_record_history(hist, .OpenCode, model, ts_unix, b)
		if ts_unix >= hist.day_start_unix do usage_bucket_add(out, b)
	} else {
		usage_bucket_add(out, b)
	}
}

// Claude Code nests workflow subagents five levels down
// (`<project>/<session>/subagents/workflows/<wf>/agent-*.jsonl`); Diri 1.0 walked every level.
// Symlinks are not followed (they list as .Symlink), so the cap only guards pathological trees.
USAGE_SCAN_MAX_DEPTH :: 16

// Fast mtime-pruned recursive scanner (30-day streaming window!)
usage_scan_tree :: proc(
	dir: string,
	ext: string,
	depth: int,
	min_unix: i64,
	provider: Usage_Provider,
	seen: ^Usage_Seen,
	out: ^Usage_Bucket,
	hist: ^Usage_Today_Summary,
	files_left: ^int,
	skipped: ^int = nil, // counts in-window files left unread once the budget is spent
) {
	if depth > USAGE_SCAN_MAX_DEPTH || (files_left^ <= 0 && skipped == nil) || !os.exists(dir) do return
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return

	for fi in fis {
		if files_left^ <= 0 && skipped == nil do break
		if fi.type == .Directory {
			if len(fi.name) > 0 && fi.name[0] == '.' && fi.name != ".claude" do continue
			usage_scan_tree(fi.fullpath, ext, depth + 1, min_unix, provider, seen, out, hist, files_left, skipped)
		} else if fi.type == .Regular && strings.has_suffix(fi.name, ext) {
			mtime_unix := time.to_unix_seconds(fi.modification_time)
			if mtime_unix < min_unix do continue
			if files_left^ <= 0 {
				// Listing only (no file reads): makes the scan limit visible instead of silent.
				if skipped != nil do skipped^ += 1
				continue
			}
			files_left^ -= 1
			if usage_inc_size_unchanged(fi.fullpath, fi.size, fi.inode, mtime_unix) do continue
			switch provider {
			case .Claude, .Codex, .Pi, .Grok:
				usage_stream_jsonl_file(fi.fullpath, min_unix, provider, false, seen, out, hist)
			case .Gemini, .OpenCode:
				if fi.size > 16 * 1024 * 1024 do continue
				raw, rerr := os.read_entire_file_from_path(fi.fullpath, context.allocator)
				if rerr != nil || len(raw) == 0 {
					delete(raw)
					continue
				}
				if provider == .Gemini {
					usage_parse_gemini_json(string(raw), min_unix, out, hist)
				} else {
					usage_parse_opencode_json(string(raw), min_unix, out, hist)
				}
				delete(raw)
			}
		}
	}
}

// Claude Code (`~/.claude/projects`, and `~/.config/claude/projects` where newer installs keep it)
// and Codex (`~/.codex/sessions`): the roots Diri 1.0 scanned, with no file budget.
usage_scan_claude_codex :: proc(home: string, win_start: i64, seen: ^Usage_Seen, s: ^Usage_Today_Summary) {
	CLAUDE_ROOTS :: [?]string{"%s/.claude/projects", "%s/.config/claude/projects"}
	for root in CLAUDE_ROOTS {
		budget := USAGE_JSONL_NO_LIMIT
		usage_scan_tree(fmt.tprintf(root, home), ".jsonl", 0, win_start, .Claude, seen, &s.by_provider[.Claude], s, &budget, &s.files_skipped[.Claude])
	}
	budget := USAGE_JSONL_NO_LIMIT
	usage_scan_tree(fmt.tprintf("%s/.codex/sessions", home), ".jsonl", 0, win_start, .Codex, seen, &s.by_provider[.Codex], s, &budget, &s.files_skipped[.Codex])
}

usage_scan_today_from_home :: proc(s: ^Usage_Today_Summary, home: string, day_start_unix: i64) {
	s.total = {}
	s.by_provider = {}
	s.today_hours = {}
	s.model_count = 0
	s.files_skipped = {}
	s.day_start_unix = day_start_unix
	win_start := day_start_unix - i64(USAGE_HISTORY_DAYS - 1) * 86400
	for d in 0 ..< USAGE_HISTORY_DAYS {
		s.days[d] = Usage_Day_Bucket{day_unix = win_start + i64(d) * 86400}
	}
	s.scanned = true
	if len(home) == 0 {
		usage_refresh_label(s)
		return
	}

	seen := make(Usage_Seen, 512, context.temp_allocator)

	// 1-2. Claude Code + Codex: every in-window transcript, same roots as Diri 1.0.
	usage_scan_claude_codex(home, win_start, &seen, s)

	// 3. Gemini CLI (~/.gemini/tmp/**/*.json) + Antigravity CLI Gemini transcripts
	budget := 160
	usage_scan_tree(fmt.tprintf("%s/.gemini/tmp", home), ".json", 0, win_start, .Gemini, &seen, &s.by_provider[.Gemini], s, &budget, &s.files_skipped[.Gemini])
	usage_scan_antigravity_transcripts(home, win_start, &s.by_provider[.Gemini], s)

	// 4. Pi (~/.pi/agent/sessions/**/*.jsonl)
	budget = 140
	usage_scan_tree(fmt.tprintf("%s/.pi/agent/sessions", home), ".jsonl", 0, win_start, .Pi, &seen, &s.by_provider[.Pi], s, &budget, &s.files_skipped[.Pi])

	// 5. OpenCode (~/.local/share/opencode/storage/message/**/*.json)
	budget = 200
	usage_scan_tree(fmt.tprintf("%s/.local/share/opencode/storage/message", home), ".json", 0, win_start, .OpenCode, &seen, &s.by_provider[.OpenCode], s, &budget, &s.files_skipped[.OpenCode])

	// 6. Grok Build ($GROK_HOME/sessions/**/updates.jsonl + cached Cursor/Grok billed events)
	if gdir := grok_home_dir(home, context.temp_allocator); len(gdir) > 0 {
		budget = 200
		usage_scan_tree(fmt.tprintf("%s/sessions", gdir), ".jsonl", 0, win_start, .Grok, &seen, &s.by_provider[.Grok], s, &budget, &s.files_skipped[.Grok])
	}
	usage_scan_grok_sessions(home, win_start, &seen, &s.by_provider[.Grok], s, &s.files_skipped[.Grok])
	usage_scan_grok_billed_cache(home, win_start, &seen, &s.by_provider[.Grok], s)

	for p in Usage_Provider {
		usage_bucket_add(&s.total, s.by_provider[p])
	}
	usage_refresh_label(s)
}

usage_scan_today :: proc(s: ^Usage_Today_Summary, now_sec: f64) {
	s.last_scan_sec = now_sec
	when ODIN_OS == .Darwin {
		day_start := diri_os_local_day_start_unix()
	} else {
		now_unix := time.to_unix_seconds(time.now())
		day_start := (now_unix / 86400) * 86400
	}
	home := os.get_env("HOME", context.temp_allocator)
	usage_scan_today_incremental(s, home, day_start) // usage_incremental.odin
}

// ── Automated Multi-Agent Usage Accounting Proofs ────────────────────────────

@(test)
test_index_fast_matches_strings_index :: proc(t: ^testing.T) {
	hay := [?]string{"", "a", `"usage":`, `x"usage": 1`, `"usag"usage":`, `{"message":{"id":"m","usage":{"input_tokens":1}},"timestamp":"t"}`, "gggg", "é\"id\""}
	needles := [?]string{"", "a", `"usage":`, `"id"`, `"timestamp"`, `"input_tokens":`, "gg", "ggggg", `":"`, "é"}
	for h in hay do for n in needles do testing.expect_value(t, index_fast(h, n), strings.index(h, n))
}

@(test)
test_usage_contains_matches_strings_contains :: proc(t: ^testing.T) {
	cases := [?]string{"", "\"usage\"", "x\"usage\"", "\"usage\"x", "\"usag\"", "\"usagee\"\"usage\"", "gggg\"usage", `{"a":1,"usage":{}}`}
	for c in cases {
		for a in 0 ..< 7 {
			testing.expect_value(t, usage_contains(c, "\"usage\"", a), strings.contains(c, "\"usage\""))
		}
	}
}

@(test)
test_usage_today_multi_agent_aggregation_and_dedup :: proc(t: ^testing.T) {
	day_start, ok := usage_parse_rfc3339_unix("2026-12-02T00:00:00Z")
	testing.expect(t, ok, "RFC3339 parser must parse midnight UTC")
	prices: Usage_Price_Table
	defer usage_price_table_destroy(&prices)
	usage_prices_parse(USAGE_PRICES_FIXTURE, &prices)
	g_usage_price_active = &prices
	defer g_usage_price_active = nil

	// 1. Claude Code: 2 identical (id, requestId) lines -> deduped to 1, plus 1 yesterday line -> skipped!
	claude_jsonl := `{"type":"assistant","timestamp":"2026-12-01T23:55:00Z","requestId":"r0","message":{"id":"m0","model":"claude-sonnet-4-6","usage":{"input_tokens":1000000,"output_tokens":0}}}
{"type":"assistant","timestamp":"2026-12-02T10:15:00Z","requestId":"r1","message":{"id":"m1","model":"claude-sonnet-4-6","usage":{"input_tokens":1000000,"output_tokens":100000,"cache_read_input_tokens":1000000,"cache_creation_input_tokens":0}}}
{"type":"assistant","timestamp":"2026-12-02T10:15:01Z","requestId":"r1","message":{"id":"m1","model":"claude-sonnet-4-6","usage":{"input_tokens":1000000,"output_tokens":100000,"cache_read_input_tokens":1000000,"cache_creation_input_tokens":0}}}
`
	seen := make(Usage_Seen, 16, context.temp_allocator)
	cb: Usage_Bucket
	usage_parse_claude_jsonl(claude_jsonl, day_start, &seen, &cb)
	testing.expect_value(t, cb.turns, 1)
	testing.expect_value(t, cb.input_tokens, i64(1_000_000))
	// Sonnet: 1M*$3 + 0.1M*$15 + 1M*$0.30 = $4.80
	testing.expect(t, abs(cb.cost_usd - 4.80) < 0.001, "Claude Sonnet cost must equal $4.80")

	// 2. Codex: duplicate total_token_usage re-emission ignored!
	codex_jsonl := `{"type":"turn_context","payload":{"model":"gpt-5.4"}}
{"type":"event_msg","timestamp":"2026-12-02T11:00:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":100000},"last_token_usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":100000}}}}
{"type":"event_msg","timestamp":"2026-12-02T11:00:02Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":100000},"last_token_usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":100000}}}}
`
	ox: Usage_Bucket
	usage_parse_codex_jsonl(codex_jsonl, day_start, &ox)
	testing.expect_value(t, ox.turns, 1)
	// gpt-5.4 prompt > 272k tokens bills at LiteLLM's long-context tier: 1M*$5 + 0.1M*$22.50 = $7.25
	testing.expect(t, abs(ox.cost_usd - 7.25) < 0.001, "Codex gpt-5.4 long-context cost must equal $7.25")

	// 3. Gemini CLI + Antigravity CLI Gemini + Pi + OpenCode
	gb: Usage_Bucket
	usage_parse_gemini_json(`{"messages":[{"timestamp":"2026-12-02T12:00:00Z","model":"gemini-2.5-pro","tokens":{"input":1000000,"output":100000,"cached":0,"thoughts":0}}]}`, day_start, &gb)
	testing.expect(t, abs(gb.cost_usd - 2.25) < 0.001, "Gemini 2.5 Pro cost must equal $2.25")
	// Antigravity transcript.jsonl: 1 yesterday line skipped + 1 today line priced as gemini-4-neon ($3.00 + $0.15 + $1.50 = $4.65)
	usage_parse_antigravity_jsonl(
		`{"created_at":"2026-12-01T23:00:00Z","model":"gemini-4-neon-high","input_tokens":1000000,"cache_read_tokens":0,"output_tokens":0}` + "\n" +
		`{"created_at":"2026-12-02T16:56:51Z","model":"gemini-4-neon-high","input_tokens":1000000,"cache_read_tokens":1000000,"output_tokens":100000}` + "\n",
		day_start, &gb,
	)
	testing.expect_value(t, gb.turns, 2)
	testing.expect(t, abs(gb.cost_usd - 6.90) < 0.001, "Combined Gemini + Antigravity cost must equal $6.90")

	pb: Usage_Bucket
	usage_parse_pi_jsonl(`{"timestamp":"2026-12-02T13:00:00Z","usage":{"input":50000,"output":10000,"cacheRead":0,"cacheWrite":0,"cost":{"total":1.50}}}`, day_start, &pb)
	testing.expect(t, abs(pb.cost_usd - 1.50) < 0.001, "Pi direct cost must equal $1.50")

	ob: Usage_Bucket
	usage_parse_opencode_json(`{"time":{"created":1796212800000},"tokens":{"input":10000,"output":5000,"cache":{"read":0,"write":0}},"cost":0.75}`, day_start, &ob)
	testing.expect(t, abs(ob.cost_usd - 0.75) < 0.001, "OpenCode direct cost must equal $0.75")

	// Combined summary label
	sum: Usage_Today_Summary
	usage_bucket_add(&sum.total, cb)
	usage_bucket_add(&sum.total, ox)
	usage_bucket_add(&sum.total, gb)
	usage_bucket_add(&sum.total, pb)
	usage_bucket_add(&sum.total, ob)
	usage_refresh_label(&sum)
	testing.expect_value(t, usage_summary_label(&sum), "$21.20 · 6.5M")
}
