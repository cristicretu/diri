package diri

// Grok Build usage tracking, actual billed charges, and plan limits.
//
// Sources:
//   1. Local transcripts: `$GROK_HOME/sessions/**/updates.jsonl` (`turn_completed` events with
//      `usage.inputTokens`, `outputTokens`, `cachedReadTokens`, `cacheCreationTokens`, `costUsdTicks`,
//      and per-model `modelUsage`). Exact charges (`costUsdTicks / 1e10`) are recorded as billed cost;
//      turns without `costUsdTicks` fall back to LiteLLM list-price estimates.
//      Since the unified CLI (2.0): `$GROK_HOME/agent-host/sessions/<id>/usage.json`, one entry per turn.
//   2. Cursor / Grok Build account billed usage: `GetFilteredUsageEvents` on `api2.cursor.sh`
//      (`tokenUsage.totalCents / 100.0`) when `CURSOR_AUTH_TOKEN`, `CURSOR_API_KEY`, or
//      `~/.cursor/sdk/auth.json` is available. Cached locally so scans remain fast and offline-safe.
//   3. Plan limits (`limits.odin`):
//      - Cursor / Grok Build: `POST /aiserver.v1.DashboardService/GetCurrentPeriodUsage`
//        (`totalPercentUsed`, `autoPercentUsed`, `apiPercentUsed`, `billingCycleEnd`).
//      - xAI Grok CLI: `GET https://cli-chat-proxy.grok.com/v1/billing?format=credits`
//        (`config.creditUsagePercent`, `config.currentPeriod.{type, start, end}`).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

GROK_COST_USD_TICKS_PER_DOLLAR :: f64(10_000_000_000.0)
GROK_CURSOR_API_ENDPOINT       :: "https://api2.cursor.sh"
GROK_BILLING_URL               :: "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
GROK_BILLED_CACHE_FILE         :: "grok-billed-usage.json"
GROK_BILLED_CACHE_TTL_SEC      :: i64(5 * 60)

@(private = "file")
GROK_CURL :: "curl.exe" when ODIN_OS == .Windows else "/usr/bin/curl"

// Resolves `$GROK_HOME` or `<home>/.grok`.
grok_home_dir :: proc(home: string, allocator := context.temp_allocator) -> string {
	if !ODIN_TEST {
		if gh, ok := os.lookup_env("GROK_HOME", context.temp_allocator); ok && len(strings.trim_space(gh)) > 0 {
			return strings.clone(strings.trim_right(strings.trim_space(gh), "/"), allocator)
		}
	}
	if len(home) == 0 do return ""
	return fmt.aprintf("%s/.grok", strings.trim_right(home, "/"), allocator = allocator)
}

// Reads an unexpired Cursor SDK API key from CURSOR_API_KEY or `~/.cursor/sdk/auth.json`.
// Never logs the key.
grok_cursor_api_key :: proc(home: string, allocator := context.temp_allocator) -> string {
	if !ODIN_TEST {
		if k := strings.trim_space(os.get_env("CURSOR_API_KEY", context.temp_allocator)); len(k) > 0 {
			return strings.clone(k, allocator)
		}
	}
	if len(home) == 0 do return ""
	path := fmt.tprintf("%s/.cursor/sdk/auth.json", strings.trim_right(home, "/"))
	data, ok := grok_read_regular_file(path, 256 * 1024)
	if !ok do return ""
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return ""
	root, is_o := val.(json.Object)
	if !is_o do return ""
	key := strings.trim_space(json_obj_str(root, "apiKey", ""))
	if len(key) == 0 do return ""
	if exp_ms := json_obj_i64(root, "apiKeyExpiresAtMs", 0); exp_ms > 0 {
		now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
		if now_ms >= exp_ms do return ""
	}
	return strings.clone(key, allocator)
}

// Reads the active OAuth access token from `$GROK_HOME/auth.json` (never logs secrets).
grok_oauth_access_token :: proc(home: string, allocator := context.temp_allocator, path := "") -> string {
	path := path // an account's login file, "" = the live one
	if len(path) == 0 {
		gdir := grok_home_dir(home, context.temp_allocator)
		if len(gdir) == 0 do return ""
		path = fmt.tprintf("%s/auth.json", gdir)
	}
	data, ok := grok_read_regular_file(path, 256 * 1024)
	if !ok do return ""
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return ""
	root, is_o := val.(json.Object)
	if !is_o do return ""
	best_key := ""
	best_xai := false
	for map_k, entry_v in root {
		eo, is_eo := entry_v.(json.Object)
		if !is_eo do continue
		tok := strings.trim_space(json_obj_str(eo, "key", ""))
		if len(tok) == 0 do continue
		issuer := json_obj_str(eo, "oidc_issuer", map_k)
		is_xai := strings.has_prefix(issuer, "https://auth.x.ai")
		if len(best_key) == 0 || (is_xai && !best_xai) {
			best_key = tok
			best_xai = is_xai
		}
	}
	return len(best_key) > 0 ? strings.clone(best_key, allocator) : ""
}

@(private = "file")
grok_read_regular_file :: proc(path: string, max_bytes: int) -> ([]u8, bool) {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size <= 0 || fi.size > i64(max_bytes) do return nil, false
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil do return nil, false
	return data, true
}

// ── Local Grok transcript usage parser (`updates.jsonl`) ────────────────────

@(private = "file")
Grok_Raw_Totals :: struct {
	input_tokens:       i64,
	output_tokens:      i64,
	cached_read:        i64,
	cache_creation:     i64,
	reasoning_tokens:   i64,
	model_calls:        i64,
	has_cost_ticks:     bool,
	cost_ticks:         f64,
}

@(private = "file")
grok_read_raw_totals :: proc(o: json.Object) -> (t: Grok_Raw_Totals) {
	t.input_tokens = max(i64(0), json_obj_i64(o, "inputTokens", 0))
	t.output_tokens = max(i64(0), json_obj_i64(o, "outputTokens", 0))
	t.cached_read = max(i64(0), json_obj_i64(o, "cachedReadTokens", 0))
	t.cache_creation = max(i64(0), json_obj_i64(o, "cacheCreationTokens", 0))
	t.reasoning_tokens = max(i64(0), json_obj_i64(o, "reasoningTokens", 0))
	t.model_calls = max(i64(0), json_obj_i64(o, "modelCalls", 0))
	if tv, has := o["costUsdTicks"]; has {
		#partial switch v in tv {
		case json.Integer:
			if v >= 0 { t.has_cost_ticks = true; t.cost_ticks = f64(v) }
		case json.Float:
			if v == v && v >= 0 { t.has_cost_ticks = true; t.cost_ticks = f64(v) }
		}
	}
	return
}

@(private = "file")
grok_totals_to_bucket :: proc(t: Grok_Raw_Totals, model: string, has_cost: bool, cost_usd: f64) -> Usage_Bucket {
	// Grok reports `inputTokens` inclusive of cached tokens, matching Codex.
	uncached := max(i64(0), t.input_tokens - t.cached_read - t.cache_creation)
	turns := t.model_calls > 1 ? int(t.model_calls) : 1
	b := Usage_Bucket{
		input_tokens       = uncached,
		output_tokens      = t.output_tokens,
		cache_read_tokens  = t.cached_read,
		cache_write_tokens = t.cache_creation,
		turns              = turns,
	}
	if has_cost {
		b.billed_cost_usd = cost_usd
		b.cost_usd = cost_usd
	} else {
		usage_apply_price(&b, model, Usage_Turn_Tokens{
			uncached_input = uncached,
			cache_read     = t.cached_read,
			cache_write_5m = t.cache_creation,
			output         = t.output_tokens,
		})
	}
	return b
}

// Parses one or more lines of a Grok `updates.jsonl` transcript.
// Records actual provider-reported charges (`costUsdTicks`) as `billed_cost_usd`,
// and falls back to LiteLLM estimates (`estimated_cost_usd`) only when ticks are absent.
usage_parse_grok_jsonl :: proc(
	content: string,
	min_unix: i64,
	seen: ^Usage_Seen,
	out: ^Usage_Bucket,
	hist: ^Usage_Today_Summary = nil,
) {
	s := content
	for line in strings.split_lines_iterator(&s) {
		if len(line) < 32 || !usage_contains(line, "\"turn_completed\"", 6) do continue
		val, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if err != .None do continue
		root, is_o := val.(json.Object)
		if !is_o do continue
		params, has_p := root["params"].(json.Object)
		if !has_p do continue
		upd, has_u := params["update"].(json.Object)
		if !has_u || json_obj_str(upd, "sessionUpdate", "") != "turn_completed" do continue
		usage_o, has_uo := upd["usage"].(json.Object)
		if !has_uo do continue

		ts_ms: i64 = 0
		if meta, has_m := params["_meta"].(json.Object); has_m {
			ts_ms = json_obj_i64(meta, "agentTimestampMs", 0)
		}
		if ts_ms <= 0 {
			raw_ts := json_obj_i64(root, "timestamp", 0)
			if raw_ts > 0 do ts_ms = raw_ts > 1_000_000_000_000 ? raw_ts : raw_ts * 1000
		}
		if ts_ms <= 0 do continue
		ts_unix := ts_ms / 1000
		if ts_unix < min_unix do continue

		grok_record_usage(usage_o, json_obj_str(params, "sessionId", ""), json_obj_str(upd, "prompt_id", ""), ts_ms, seen, out, hist)
	}
}

// One turn's totals, each model's on its own.
@(private = "file")
grok_record_usage :: proc(usage_o: json.Object, sid, pid: string, ts_ms: i64, seen: ^Usage_Seen, out: ^Usage_Bucket, hist: ^Usage_Today_Summary) {
	ts_unix := ts_ms / 1000
	top := grok_read_raw_totals(usage_o)

	Model_Entry_Local :: struct { model: string, totals: Grok_Raw_Totals }
	entries := make([dynamic]Model_Entry_Local, 0, 4, context.temp_allocator)
	if mu, has_mu := usage_o["modelUsage"].(json.Object); has_mu {
		for mname, mv in mu {
			if len(mname) == 0 do continue
			mo, is_mo := mv.(json.Object)
			if !is_mo do continue
			mt := grok_read_raw_totals(mo)
			if mt.input_tokens + mt.output_tokens + mt.cached_read + mt.cache_creation == 0 do continue
			append(&entries, Model_Entry_Local{model = mname, totals = mt})
		}
	}

	record_one :: proc(
		seen: ^Usage_Seen,
		sid, pid: string,
		ts_ms, ts_unix: i64,
		model: string,
		b: Usage_Bucket,
		out: ^Usage_Bucket,
		hist: ^Usage_Today_Summary,
	) {
		if seen != nil && len(pid) > 0 {
			h := usage_fnv1a(fmt.tprintf("%s:%s:%d", sid, pid, ts_ms), model)
			if usage_seen_before(seen, h, ts_unix, hist) do return
		}
		if hist != nil {
			usage_record_history(hist, .Grok, model, ts_unix, b)
			if ts_unix >= hist.day_start_unix do usage_bucket_add(out, b)
		} else {
			usage_bucket_add(out, b)
		}
	}

	if len(entries) == 0 {
		if top.input_tokens + top.output_tokens + top.cached_read + top.cache_creation == 0 do return
		b := grok_totals_to_bucket(top, "grok", top.has_cost_ticks, top.cost_ticks / GROK_COST_USD_TICKS_PER_DOLLAR)
		record_one(seen, sid, pid, ts_ms, ts_unix, "grok", b, out, hist)
		return
	}

	// Allocate remaining top-level cost proportionally to any unticked models.
	top_cost := top.has_cost_ticks ? top.cost_ticks / GROK_COST_USD_TICKS_PER_DOLLAR : 0.0
	used_ticked := 0.0
	unticked_toks: i64 = 0
	for e in entries {
		if e.totals.has_cost_ticks {
			used_ticked += e.totals.cost_ticks / GROK_COST_USD_TICKS_PER_DOLLAR
		} else {
			unticked_toks += max(i64(0), e.totals.input_tokens - e.totals.cached_read - e.totals.cache_creation) +
				e.totals.cached_read + e.totals.cache_creation + e.totals.output_tokens
		}
	}
	rem_cost := max(0.0, top_cost - used_ticked)

	for e in entries {
		has_cost := e.totals.has_cost_ticks
		cost := has_cost ? e.totals.cost_ticks / GROK_COST_USD_TICKS_PER_DOLLAR : 0.0
		if !has_cost && top.has_cost_ticks && unticked_toks > 0 {
			toks := max(i64(0), e.totals.input_tokens - e.totals.cached_read - e.totals.cache_creation) +
				e.totals.cached_read + e.totals.cache_creation + e.totals.output_tokens
			has_cost = true
			cost = rem_cost * (f64(toks) / f64(unticked_toks))
		}
		mt := e.totals
		if mt.model_calls == 0 && len(entries) == 1 do mt.model_calls = top.model_calls
		b := grok_totals_to_bucket(mt, e.model, has_cost, cost)
		record_one(seen, sid, pid, ts_ms, ts_unix, e.model, b, out, hist)
	}
}

// The unified CLI (2.0) keeps no `updates.jsonl`. Each session has a `usage.json` with its turns:
// `$GROK_HOME/agent-host/sessions/<id>/usage.json`, written again after every turn.
usage_parse_grok_session :: proc(text: string, min_unix: i64, seen: ^Usage_Seen, out: ^Usage_Bucket, hist: ^Usage_Today_Summary = nil) {
	val, err := json.parse_string(text, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	turns, _ := root["turns"].(json.Array)
	for tv in turns {
		turn := tv.(json.Object) or_continue
		at, ok := usage_parse_rfc3339_unix(json_obj_str(turn, "endedAt", ""))
		if !ok || at < min_unix do continue
		grok_record_usage(turn, json_obj_str(root, "sessionId", ""), json_obj_str(turn, "turnId", ""), at * 1000, seen, out, hist)
	}
}

GROK_SESSION_FILES_MAX :: 400

usage_scan_grok_sessions :: proc(home: string, min_unix: i64, seen: ^Usage_Seen, out: ^Usage_Bucket, hist: ^Usage_Today_Summary, skipped: ^int) {
	gdir := grok_home_dir(home, context.temp_allocator)
	if len(gdir) == 0 do return
	// The account's billed events, when Diri can read them, already have these turns.
	if os.exists(fmt.tprintf("%s/.diri-odin/%s", strings.trim_right(home, "/"), GROK_BILLED_CACHE_FILE)) do return
	dirs, err := os.read_all_directory_by_path(fmt.tprintf("%s/agent-host/sessions", gdir), context.temp_allocator)
	if err != nil do return
	left := GROK_SESSION_FILES_MAX
	for dir in dirs {
		if dir.type != .Directory do continue
		path := fmt.tprintf("%s/usage.json", dir.fullpath)
		fi, serr := os.lstat(path, context.temp_allocator)
		if serr != nil || fi.type != .Regular || time.to_unix_seconds(fi.modification_time) < min_unix do continue
		if left <= 0 {
			if skipped != nil do skipped^ += 1
			continue
		}
		left -= 1
		if data, ok := grok_read_regular_file(path, 4 << 20); ok do usage_parse_grok_session(string(data), min_unix, seen, out, hist)
	}
}

// ── Cursor / Grok Build Account Billed Usage (`GetFilteredUsageEvents`) ─────

// Parses a `GetFilteredUsageEvents` JSON payload into usage buckets.
// Actual charges (`tokenUsage.totalCents / 100.0`) are recorded in `billed_cost_usd`.
usage_parse_cursor_billed_events :: proc(
	body: string,
	min_unix: i64,
	seen: ^Usage_Seen,
	out: ^Usage_Bucket,
	hist: ^Usage_Today_Summary = nil,
) -> int {
	val, err := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	if err != .None do return 0
	root, is_o := val.(json.Object)
	if !is_o do return 0
	ev_arr, has_ev := root["usageEventsDisplay"].(json.Array)
	if !has_ev do return 0
	added := 0
	for item in ev_arr {
		eo, is_eo := item.(json.Object)
		if !is_eo do continue
		tu, has_tu := eo["tokenUsage"].(json.Object)
		if !has_tu do continue
		model := strings.trim_space(json_obj_str(eo, "model", ""))
		if len(model) == 0 do continue

		ts_ms: i64 = 0
		if tv, has_t := eo["timestamp"]; has_t {
			#partial switch x in tv {
			case json.Integer: ts_ms = i64(x)
			case json.Float:   ts_ms = i64(x)
			case json.String:
				if parsed, ok := strconv.parse_i64(strings.trim_space(string(x))); ok do ts_ms = parsed
			}
		}
		if ts_ms <= 0 do continue
		ts_unix := ts_ms > 1_000_000_000_000 ? ts_ms / 1000 : ts_ms
		if ts_unix < min_unix do continue

		inp := max(i64(0), json_obj_i64(tu, "inputTokens", 0))
		outp := max(i64(0), json_obj_i64(tu, "outputTokens", 0))
		cr := max(i64(0), json_obj_i64(tu, "cacheReadTokens", 0))
		cw := max(i64(0), json_obj_i64(tu, "cacheWriteTokens", 0))
		if inp + outp + cr + cw <= 0 do continue

		has_cents := false
		cents: f64 = 0
		if cv, has_c := tu["totalCents"]; has_c {
			#partial switch x in cv {
			case json.Integer:
				if x >= 0 { has_cents = true; cents = f64(x) }
			case json.Float:
				if x == x && x >= 0 { has_cents = true; cents = f64(x) }
			}
		}

		sid := json_obj_str(eo, "conversationId", "")
		if seen != nil {
			h := usage_fnv1a(fmt.tprintf("cursor-billed:%s:%d:%d:%d", sid, ts_ms, inp, outp), model)
			if h in seen^ do continue
			seen[h] = {}
		}

		b := Usage_Bucket{
			input_tokens       = inp,
			output_tokens      = outp,
			cache_read_tokens  = cr,
			cache_write_tokens = cw,
			turns              = 1,
		}
		if has_cents {
			usd := cents / 100.0
			b.billed_cost_usd = usd
			b.cost_usd = usd
		} else {
			usage_apply_price(&b, model, Usage_Turn_Tokens{
				uncached_input = inp,
				cache_read     = cr,
				cache_write_5m = cw,
				output         = outp,
			})
		}
		if hist != nil {
			usage_record_history(hist, .Grok, model, ts_unix, b)
			if ts_unix >= hist.day_start_unix do usage_bucket_add(out, b)
		} else {
			usage_bucket_add(out, b)
		}
		added += 1
	}
	return added
}

// Loads cached Cursor / Grok Build billed events from `<home>/.diri-odin/grok-billed-usage.json`.
usage_scan_grok_billed_cache :: proc(
	home: string,
	min_unix: i64,
	seen: ^Usage_Seen,
	out: ^Usage_Bucket,
	hist: ^Usage_Today_Summary = nil,
) {
	if len(home) == 0 do return
	path := fmt.tprintf("%s/.diri-odin/%s", strings.trim_right(home, "/"), GROK_BILLED_CACHE_FILE)
	data, ok := grok_read_regular_file(path, 8 << 20)
	if !ok do return
	_ = usage_parse_cursor_billed_events(string(data), min_unix, seen, out, hist)
}

@(private = "file") g_grok_billed_last_fetch: i64

// Refreshes `<home>/.diri-odin/grok-billed-usage.json` in the background usage worker when
// Cursor / Grok Build credentials are present and the cache is older than GROK_BILLED_CACHE_TTL_SEC.
usage_refresh_grok_billed_cache :: proc(home: string, now_unix: i64) {
	when ODIN_TEST do return
	if len(home) == 0 do return
	if g_grok_billed_last_fetch > 0 && now_unix - g_grok_billed_last_fetch < GROK_BILLED_CACHE_TTL_SEC do return
	token := grok_cursor_access_token(home, context.temp_allocator)
	if len(token) == 0 do return
	g_grok_billed_last_fetch = now_unix

	since_ms := (now_unix - i64(USAGE_HISTORY_DAYS) * 86400) * 1000
	end_ms := (now_unix + 3600) * 1000
	req_body := fmt.tprintf(`{{"page":1,"pageSize":1000,"startDate":"%d","endDate":"%d"}}`, since_ms, end_ms)
	url := fmt.tprintf("%s/aiserver.v1.DashboardService/GetFilteredUsageEvents", grok_cursor_endpoint())
	auth_hdr := fmt.tprintf("Authorization: Bearer %s", token)
	text, code, ok := run_capture_timed(
		{GROK_CURL, "-fsSL", "--max-time", "10", "-X", "POST",
		 "-H", auth_hdr, "-H", "Content-Type: application/json",
		 "-H", "connect-protocol-version: 1", "-d", req_body, url},
		"", diri_ensure_data_dir(), nil, 12 * time.Second,
	)
	if !ok || code != 0 || !strings.contains(text, `"usageEventsDisplay"`) do return
	dir := fmt.tprintf("%s/.diri-odin", strings.trim_right(home, "/"))
	_ = os.make_directory(dir)
	path := fmt.tprintf("%s/%s", dir, GROK_BILLED_CACHE_FILE)
	tmp := fmt.tprintf("%s.%d.tmp", path, os.get_pid())
	if os.write_entire_file(tmp, transmute([]u8)text) == nil {
		_ = os.rename(tmp, path)
	}
}

@(private = "file")
grok_cursor_endpoint :: proc() -> string {
	if !ODIN_TEST {
		if ep := strings.trim_right(strings.trim_space(os.get_env("CURSOR_API_ENDPOINT", context.temp_allocator)), "/"); len(ep) > 0 {
			return ep
		}
	}
	return GROK_CURSOR_API_ENDPOINT
}

// Resolves a bearer access token for Cursor / Grok Build DashboardService RPCs:
// uses `CURSOR_AUTH_TOKEN` directly or exchanges `CURSOR_API_KEY` / `~/.cursor/sdk/auth.json`.
@(private = "file")
grok_cursor_access_token :: proc(home: string, allocator := context.temp_allocator) -> string {
	when ODIN_TEST do return ""
	if tok := strings.trim_space(os.get_env("CURSOR_AUTH_TOKEN", context.temp_allocator)); len(tok) > 0 {
		return strings.clone(tok, allocator)
	}
	api_key := grok_cursor_api_key(home, context.temp_allocator)
	if len(api_key) == 0 do return ""
	if grok_cursor_endpoint() != GROK_CURSOR_API_ENDPOINT do return ""
	url := fmt.tprintf("%s/auth/exchange_user_api_key", GROK_CURSOR_API_ENDPOINT)
	auth_hdr := fmt.tprintf("Authorization: Bearer %s", api_key)
	text, code, ok := run_capture_timed(
		{GROK_CURL, "-fsSL", "--max-time", "10", "-X", "POST",
		 "-H", auth_hdr, "-H", "Content-Type: application/json", "-d", "{}", url},
		"", diri_ensure_data_dir(), nil, 12 * time.Second,
	)
	if !ok || code != 0 || len(text) == 0 do return ""
	val, err := json.parse(transmute([]u8)text, allocator = context.temp_allocator)
	if err != .None do return ""
	root, is_o := val.(json.Object)
	if !is_o do return ""
	access := strings.trim_space(json_obj_str(root, "accessToken", ""))
	return len(access) > 0 ? strings.clone(access, allocator) : ""
}

// ── Plan Limits parsers & probe (`limits.odin`) ─────────────────────────────

// Parses Cursor / Grok Build `GetCurrentPeriodUsage` JSON into `Provider_Limits`.
limits_apply_cursor_period_usage :: proc(pl: ^Provider_Limits, body: string, now: i64) -> bool {
	val, err := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	if err != .None do return false
	root, is_o := val.(json.Object)
	if !is_o do return false
	pu, has_pu := root["planUsage"].(json.Object)
	if !has_pu do return false

	reset: i64 = 0
	if ev, has_e := root["billingCycleEnd"]; has_e {
		raw_end: i64 = 0
		#partial switch x in ev {
		case json.Integer: raw_end = i64(x)
		case json.Float:   raw_end = i64(x)
		case json.String:
			if parsed, ok := strconv.parse_i64(strings.trim_space(string(x))); ok do raw_end = parsed
		}
		if raw_end > 0 do reset = raw_end > 1_000_000_000_000 ? raw_end / 1000 : raw_end
	}

	next := Provider_Limits{checked_at = now}
	fields := [3]struct{ key, label: string }{
		{"totalPercentUsed", "Plan"},
		{"autoPercentUsed", "Grok / Auto"},
		{"apiPercentUsed", "API models"},
	}
	for f in fields {
		v, has := pu[f.key]
		if !has do continue
		pct: f64 = -1
		#partial switch n in v {
		case json.Float:   pct = f64(n)
		case json.Integer: pct = f64(n)
		}
		if pct < 0 || pct != pct do continue
		limits_set_window(&next, f.key, f.label, pct, reset, pct >= 100)
	}
	if next.count == 0 do return false
	pl^ = next
	return true
}

// Parses xAI Grok CLI `/v1/billing?format=credits` JSON into `Provider_Limits`.
limits_apply_grok_billing :: proc(pl: ^Provider_Limits, body: string, now: i64) -> bool {
	val, err := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	if err != .None do return false
	root, is_o := val.(json.Object)
	if !is_o do return false
	cfg, has_c := root["config"].(json.Object)
	if !has_c do return false

	label := "Subscription"
	reset: i64 = 0
	has_period := false
	if per, has_p := cfg["currentPeriod"].(json.Object); has_p {
		pt := strings.trim_prefix(json_obj_str(per, "type", ""), "USAGE_PERIOD_TYPE_")
		switch pt {
		case "WEEKLY":  label = "Weekly"
		case "MONTHLY": label = "Monthly"
		}
		if r, ok := usage_parse_rfc3339_unix(json_obj_str(per, "end", "")); ok && r > 0 {
			reset = r
			has_period = true
		}
	}
	pct: f64 = -1
	if uv, has_u := cfg["creditUsagePercent"]; has_u {
		#partial switch n in uv {
		case json.Float:   pct = f64(n)
		case json.Integer: pct = f64(n)
		}
	} else if has_period && (label == "Weekly" || label == "Monthly") {
		// Grok omits a zero percentage while retaining the complete subscription period.
		pct = 0
	}
	if pct < 0 || pct != pct do return false
	next := Provider_Limits{checked_at = now}
	limits_set_window(&next, "subscription", label, pct, reset, pct >= 100)
	pl^ = next
	return true
}

// Probes Grok Build plan limits (Cursor DashboardService first, then xAI Grok billing endpoint).
limits_probe_grok :: proc(pl: ^Provider_Limits, now: i64, id: string) -> bool {
	when ODIN_TEST do return false
	home := os.get_env("HOME", context.temp_allocator)
	// 1. Cursor / Grok Build DashboardService plan usage.
	// That key is the computer's, whichever account is asked about.
	if token := len(id) > 0 ? "" : grok_cursor_access_token(home, context.temp_allocator); len(token) > 0 {
		url := fmt.tprintf("%s/aiserver.v1.DashboardService/GetCurrentPeriodUsage", grok_cursor_endpoint())
		auth_hdr := fmt.tprintf("Authorization: Bearer %s", token)
		text, code, ok := run_capture_timed(
			{GROK_CURL, "-fsSL", "--max-time", "10", "-X", "POST",
			 "-H", auth_hdr, "-H", "Content-Type: application/json",
			 "-H", "connect-protocol-version: 1", "-H", "x-cursor-client-type: cli",
			 "-d", "{}", url},
			"", diri_ensure_data_dir(), nil, 12 * time.Second,
		)
		if ok && code == 0 && limits_apply_cursor_period_usage(pl, text, now) do return true
	}
	// 2. xAI Grok CLI credits billing endpoint (from ~/.grok/auth.json).
	path := len(id) > 0 ? login_path_for(.Grok, id) : ""
	if token := grok_oauth_access_token(home, context.temp_allocator, path); len(token) > 0 {
		auth_hdr := fmt.tprintf("Authorization: Bearer %s", token)
		text, code, ok := run_capture_timed(
			{GROK_CURL, "-fsSL", "--max-time", "10",
			 "-H", auth_hdr, GROK_BILLING_URL},
			"", diri_ensure_data_dir(), nil, 12 * time.Second,
		)
		if ok && code == 0 && limits_apply_grok_billing(pl, text, now) do return true
	}
	return false
}
