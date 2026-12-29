package diri

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// ── Model prices from LiteLLM ─────────────────────────────────────────────────
// Source: BerriAI/litellm `model_prices_and_context_window.json`, fetched in the
// background with /usr/bin/curl, cached at ~/.diri-odin/litellm-prices.json and
// refreshed at most once a day. The cache is used offline. The 5 MB document is
// scanned once into a compact name -> rate map; the JSON text is freed right
// after. A model with no listed price is never guessed: its tokens are counted
// as "unpriced" and the UI shows "—" for its cost.
//
// Threading: the active table is only touched by the usage background job
// (`usage_scan_today_with_prices`), which never runs concurrently with itself, and in the
// daemon by `phone_usage`, under its lock.

USAGE_PRICES_URL           :: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
USAGE_PRICES_FILE          :: "litellm-prices.json"
USAGE_PRICES_TTL_SEC       :: 24 * 60 * 60
USAGE_PRICES_RETRY_SEC     :: 60 * 60 // After a failed fetch, wait an hour before trying again.
USAGE_PRICES_MIN_MODELS    :: 50      // A fetched document with fewer priced models is rejected.
USAGE_PRICE_MAX_TIERS      :: 4

// Per-token USD rates for one request size.
Usage_Token_Rates :: struct {
	input:          f64,
	output:         f64,
	cache_read:     f64,
	cache_write:    f64, // 5-minute cache writes
	cache_write_1h: f64, // 1-hour cache writes (falls back to cache_write)
}

// A request whose prompt exceeds `threshold` tokens bills every token at `rates`.
Usage_Price_Tier :: struct {
	threshold: i64,
	rates:     Usage_Token_Rates,
}

Usage_Rate :: struct {
	base:       Usage_Token_Rates,
	tier_count: int,
	tiers:      [USAGE_PRICE_MAX_TIERS]Usage_Price_Tier, // descending threshold
}

Usage_Price_Table :: struct {
	arena:        virtual.Arena,
	rates:        map[string]Usage_Rate,
	count:        int,
	source_mtime: i64, // mtime of the cache file this table was parsed from
	ready:        bool,
}

usage_price_table_destroy :: proc(t: ^Usage_Price_Table) {
	if t == nil || !t.ready do return
	virtual.arena_destroy(&t.arena)
	t^ = {}
}

// The table the transcript parsers price against. Thread-local so parallel tests
// can each install their own fixture table.
@(thread_local) g_usage_price_active: ^Usage_Price_Table

// Owned by the usage background job.
g_usage_prices:              Usage_Price_Table
g_usage_prices_last_attempt: i64

// ── LiteLLM document scanner (no JSON tree) ──────────────────────────────────

@(private = "file")
price_skip_ws :: proc(s: string, i: int) -> int {
	j := i
	for j < len(s) && (s[j] == ' ' || s[j] == '\n' || s[j] == '\r' || s[j] == '\t' || s[j] == ',') do j += 1
	return j
}

// Returns the index just past the JSON value starting at `i`.
@(private = "file")
price_skip_value :: proc(s: string, i: int) -> int {
	if i >= len(s) do return len(s)
	if s[i] == '"' {
		j := i + 1
		for j < len(s) {
			if s[j] == '\\' {
				j += 2
				continue
			}
			if s[j] == '"' do return j + 1
			j += 1
		}
		return len(s)
	}
	if s[i] == '{' || s[i] == '[' {
		depth := 0
		in_str := false
		j := i
		for j < len(s) {
			c := s[j]
			if in_str {
				if c == '\\' {
					j += 2
					continue
				}
				if c == '"' do in_str = false
			} else if c == '"' {
				in_str = true
			} else if c == '{' || c == '[' {
				depth += 1
			} else if c == '}' || c == ']' {
				depth -= 1
				if depth == 0 do return j + 1
			}
			j += 1
		}
		return len(s)
	}
	j := i
	for j < len(s) && s[j] != ',' && s[j] != '}' && s[j] != ']' && s[j] != '\n' do j += 1
	return j
}

// Reads a finite number for `"key":` among the entry's fields.
@(private = "file")
price_field :: proc(entry, key: string) -> (f64, bool) {
	pat_buf: [128]u8
	if len(key) + 3 > len(pat_buf) do return 0, false
	pat_buf[0] = '"'
	copy(pat_buf[1:], key)
	pat_buf[len(key) + 1] = '"'
	pat := string(pat_buf[:len(key) + 2])
	rest := entry
	for {
		idx := strings.index(rest, pat)
		if idx < 0 do return 0, false
		i := idx + len(pat)
		for i < len(rest) && (rest[i] == ' ' || rest[i] == '\t') do i += 1
		if i < len(rest) && rest[i] == ':' {
			i += 1
			for i < len(rest) && (rest[i] == ' ' || rest[i] == '\t') do i += 1
			start := i
			for i < len(rest) && ((rest[i] >= '0' && rest[i] <= '9') || rest[i] == '.' || rest[i] == '-' || rest[i] == '+' || rest[i] == 'e' || rest[i] == 'E') do i += 1
			if i <= start do return 0, false
			v, ok := strconv.parse_f64(rest[start:i])
			if !ok || v != v || v < 0 || v > 1.0 do return 0, false // per-token USD; anything above $1/token is not a token price
			return v, true
		}
		rest = rest[idx + len(pat):]
	}
}

@(private = "file")
price_read_entry :: proc(entry: string) -> (Usage_Rate, bool) {
	r: Usage_Rate
	inp, ok_i := price_field(entry, "input_cost_per_token")
	outp, ok_o := price_field(entry, "output_cost_per_token")
	if !ok_i || !ok_o do return {}, false // drop models missing input or output rates
	b := &r.base
	b.input = inp
	b.output = outp
	cr, ok_cr := price_field(entry, "cache_read_input_token_cost")
	b.cache_read = ok_cr ? cr : inp
	cw, ok_cw := price_field(entry, "cache_creation_input_token_cost")
	b.cache_write = ok_cw ? cw : inp
	cw1, ok_cw1 := price_field(entry, "cache_creation_input_token_cost_above_1hr")
	b.cache_write_1h = ok_cw1 ? cw1 : b.cache_write

	// Context tiers: `input_cost_per_token_above_<N>k_tokens` (no speed/batch suffix).
	TIER_PREFIX :: "\"input_cost_per_token_above_"
	rest := entry
	for r.tier_count < USAGE_PRICE_MAX_TIERS {
		idx := strings.index(rest, TIER_PREFIX)
		if idx < 0 do break
		rest = rest[idx + len(TIER_PREFIX):]
		n := 0
		for n < len(rest) && n < 7 && rest[n] >= '0' && rest[n] <= '9' do n += 1
		if n == 0 || !strings.has_prefix(rest[n:], "k_tokens\"") do continue
		kilo, _ := strconv.parse_i64(rest[:n])
		thr := kilo * 1000
		dup := false
		for ti in 0 ..< r.tier_count do if r.tiers[ti].threshold == thr do dup = true
		if dup do continue
		sfx := rest[:n]
		kb: [96]u8
		t_in, ok_tin := price_field(entry, fmt.bprintf(kb[:], "input_cost_per_token_above_%sk_tokens", sfx))
		if !ok_tin do continue
		tr: Usage_Token_Rates
		tr.input = t_in
		scale := b.input > 0 ? t_in / b.input : 1.0
		t_out, ok_tout := price_field(entry, fmt.bprintf(kb[:], "output_cost_per_token_above_%sk_tokens", sfx))
		tr.output = ok_tout ? t_out : b.output
		t_cr, ok_tcr := price_field(entry, fmt.bprintf(kb[:], "cache_read_input_token_cost_above_%sk_tokens", sfx))
		tr.cache_read = ok_tcr ? t_cr : b.cache_read * scale
		t_cw, ok_tcw := price_field(entry, fmt.bprintf(kb[:], "cache_creation_input_token_cost_above_%sk_tokens", sfx))
		tr.cache_write = ok_tcw ? t_cw : b.cache_write * scale
		tr.cache_write_1h = b.cache_write_1h * (b.cache_write > 0 ? tr.cache_write / b.cache_write : scale)
		r.tiers[r.tier_count] = Usage_Price_Tier{threshold = thr, rates = tr}
		r.tier_count += 1
	}
	// Sort tiers by descending threshold (tiny insertion sort).
	for i := 1; i < r.tier_count; i += 1 {
		k := r.tiers[i]
		j := i - 1
		for j >= 0 && r.tiers[j].threshold < k.threshold {
			r.tiers[j + 1] = r.tiers[j]
			j -= 1
		}
		r.tiers[j + 1] = k
	}
	return r, true
}

@(private = "file")
price_same_base :: proc(a, b: Usage_Rate) -> bool {
	return a.base == b.base
}

// LiteLLM prefixes for the model makers' own APIs; their price beats a cloud's
// or reseller's for a bare name.
@(private = "file")
price_first_party :: proc(prefix: string) -> bool {
	switch prefix {
	case "anthropic", "deepseek", "gemini", "meta", "mistral", "openai", "xai":
		return true
	}
	return false
}

@(private = "file")
Price_Alias :: struct {
	rate:        Usage_Rate,
	first_party: bool,
	conflict:    bool,
}

// Parses a LiteLLM price document into `t` (replacing its contents).
// Returns the number of priced model names.
usage_prices_parse :: proc(doc: string, t: ^Usage_Price_Table) -> int {
	usage_price_table_destroy(t)
	if virtual.arena_init_growing(&t.arena, 64 * 1024) != nil do return 0
	t.ready = true
	alloc := virtual.arena_allocator(&t.arena)
	t.rates = make(map[string]Usage_Rate, 1024, alloc)

	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch, 64 * 1024) != nil do return 0
	defer virtual.arena_destroy(&scratch)
	salloc := virtual.arena_allocator(&scratch)
	aliases := make(map[string]Price_Alias, 2048, salloc)

	i := price_skip_ws(doc, 0)
	if i >= len(doc) || doc[i] != '{' do return 0
	i += 1
	lbuf: [256]u8
	for {
		i = price_skip_ws(doc, i)
		if i >= len(doc) || doc[i] == '}' do break
		if doc[i] != '"' do break
		kend := price_skip_value(doc, i)
		raw_key := doc[i + 1 : max(i + 1, kend - 1)]
		i = price_skip_ws(doc, kend)
		if i >= len(doc) || doc[i] != ':' do break
		i = price_skip_ws(doc, i + 1)
		vend := price_skip_value(doc, i)
		val := doc[i:vend]
		i = vend
		if len(val) == 0 || val[0] != '{' || len(raw_key) == 0 || len(raw_key) > len(lbuf) do continue
		rate, ok := price_read_entry(val)
		if !ok do continue

		key := strings.trim_space(usage_price_lower(raw_key, lbuf[:]))
		if len(key) == 0 do continue
		slash := strings.last_index_byte(key, '/')
		if slash < 0 && !strings.has_prefix(key, "anthropic.") {
			if key not_in t.rates {
				t.rates[strings.clone(key, alloc)] = rate
			}
			continue
		}
		// Prefixed names only feed bare-name aliases (lookups strip prefixes).
		bare: string
		first_party := false
		if slash >= 0 {
			bare = key[slash + 1:]
			first := strings.index_byte(key, '/')
			first_party = price_first_party(key[:first])
		} else {
			bare = key[len("anthropic."):] // Bedrock base ID; regional IDs carry markups
		}
		if len(bare) == 0 do continue
		held, has := aliases[bare]
		if !has {
			aliases[strings.clone(bare, salloc)] = Price_Alias{rate = rate, first_party = first_party}
		} else if first_party && !held.first_party {
			aliases[bare] = Price_Alias{rate = rate, first_party = true}
		} else if first_party == held.first_party && !held.conflict {
			if !price_same_base(held.rate, rate) {
				held.conflict = true
			} else if held.rate.tier_count == 0 && rate.tier_count > 0 {
				held.rate = rate // resellers often omit tiers; keep the fuller entry
			}
			aliases[bare] = held
		}
	}
	for bare, a in aliases {
		if a.conflict || bare in t.rates do continue
		t.rates[strings.clone(bare, alloc)] = a.rate
	}
	t.count = len(t.rates)
	return t.count
}

usage_price_lower :: proc(s: string, buf: []u8) -> string {
	n := min(len(s), len(buf))
	for i in 0 ..< n {
		c := s[i]
		buf[i] = (c >= 'A' && c <= 'Z') ? (c + 32) : c
	}
	return string(buf[:n])
}

// ── Model-name normalization + lookup ────────────────────────────────────────

// Strips a trailing release date: `-20251101` or `-2025-11-01`.
usage_price_strip_date :: proc(s: string) -> string {
	is_digits :: proc(s: string) -> bool {
		for c in transmute([]u8)s do if c < '0' || c > '9' do return false
		return len(s) > 0
	}
	if len(s) > 9 && s[len(s) - 9] == '-' && is_digits(s[len(s) - 8:]) && strings.has_prefix(s[len(s) - 8:], "20") {
		return s[:len(s) - 9]
	}
	if len(s) > 11 && s[len(s) - 11] == '-' && s[len(s) - 6] == '-' && s[len(s) - 3] == '-' &&
	   is_digits(s[len(s) - 10:len(s) - 6]) && is_digits(s[len(s) - 5:len(s) - 3]) && is_digits(s[len(s) - 2:]) {
		return s[:len(s) - 11]
	}
	return s
}

// Strips a trailing reasoning-effort label (e.g. Antigravity's `gemini-4-neon-high`).
// Effort changes how many tokens are produced, not the per-token price.
usage_price_strip_effort :: proc(s: string) -> string {
	EFFORTS :: [?]string{"-minimal", "-low", "-medium", "-high", "-xhigh", "-max", "-ultra", "-persistent"}
	for e in EFFORTS {
		if len(s) > len(e) && strings.has_suffix(s, e) do return s[:len(s) - len(e)]
	}
	return s
}

// Synthetic messages are unbilled; bare family names are generation-ambiguous.
@(private = "file")
price_unpriceable :: proc(bare: string) -> bool {
	switch bare {
	case "<synthetic>", "synthetic", "opus", "sonnet", "haiku", "fable", "codex", "":
		return true
	}
	return false
}

// Normalizes a transcript model ID to the bare LiteLLM name: lowercase, no
// `[1m]`-style variant, no provider prefix (`anthropic/`, `openai/`, ...), no `@version`.
usage_price_normalize :: proc(model: string, buf: []u8) -> string {
	key := strings.trim_space(usage_price_lower(strings.trim_space(model), buf))
	if b := strings.index_byte(key, '['); b >= 0 do key = key[:b]
	if sl := strings.last_index_byte(key, '/'); sl >= 0 do key = key[sl + 1:]
	if at := strings.index_byte(key, '@'); at >= 0 do key = key[:at]
	return key
}

usage_price_lookup :: proc(t: ^Usage_Price_Table, model: string) -> (Usage_Rate, bool) {
	if t == nil || !t.ready || t.count == 0 do return {}, false
	buf: [160]u8
	key := usage_price_normalize(model, buf[:])
	if price_unpriceable(key) do return {}, false
	if r, ok := t.rates[key]; ok do return r, true
	undated := usage_price_strip_date(key)
	if undated != key {
		if r, ok := t.rates[undated]; ok do return r, true
	}
	plain := usage_price_strip_effort(undated)
	if plain != undated {
		if r, ok := t.rates[plain]; ok do return r, true
		if r, ok := t.rates[usage_price_strip_date(plain)]; ok do return r, true
	}
	return {}, false
}

// ── Pricing one turn ─────────────────────────────────────────────────────────

Usage_Turn_Tokens :: struct {
	uncached_input: i64,
	cache_read:     i64,
	cache_write_5m: i64,
	cache_write_1h: i64,
	output:         i64, // includes reasoning/thought tokens
}

usage_turn_total :: proc(tk: Usage_Turn_Tokens) -> i64 {
	return tk.uncached_input + tk.cache_read + tk.cache_write_5m + tk.cache_write_1h + tk.output
}

usage_rate_at :: proc(r: Usage_Rate, tk: Usage_Turn_Tokens) -> Usage_Token_Rates {
	prompt := tk.uncached_input + tk.cache_read + tk.cache_write_5m + tk.cache_write_1h
	for ti in 0 ..< r.tier_count {
		if prompt > r.tiers[ti].threshold do return r.tiers[ti].rates
	}
	return r.base
}

// Prices a turn against the active LiteLLM table. `priced` is false when the
// model has no listed price; cost and savings are then 0 and must be shown as unpriced.
usage_price_turn :: proc(model: string, tk: Usage_Turn_Tokens) -> (cost, savings: f64, priced: bool) {
	rate, ok := usage_price_lookup(g_usage_price_active, model)
	usage_inc_note_price(model, rate, ok) // usage_incremental.odin
	if !ok do return 0, 0, false
	r := usage_rate_at(rate, tk)
	cost = f64(tk.uncached_input) * r.input +
	       f64(tk.cache_read) * r.cache_read +
	       f64(tk.cache_write_5m) * r.cache_write +
	       f64(tk.cache_write_1h) * r.cache_write_1h +
	       f64(tk.output) * r.output
	savings = f64(tk.cache_read) * max(0.0, r.input - r.cache_read)
	return cost, savings, true
}

// Fills cost fields of `b`, or marks the turn unpriced.
usage_apply_price :: proc(b: ^Usage_Bucket, model: string, tk: Usage_Turn_Tokens) {
	cost, savings, priced := usage_price_turn(model, tk)
	if priced {
		b.cost_usd = cost
		b.estimated_cost_usd = cost
		b.billed_cost_usd = 0
		b.cache_read_savings_usd = savings
	} else {
		b.cost_usd = 0
		b.estimated_cost_usd = 0
		b.billed_cost_usd = 0
		b.cache_read_savings_usd = 0
		b.unpriced_tokens = usage_turn_total(tk)
		b.unpriced_turns = b.turns
	}
}

// "$1.23", "$1.23+" when some usage in the bucket is unpriced, "—" when all of it is.
usage_format_bucket_cost :: proc(buf: []u8, b: Usage_Bucket) -> string {
	if b.unpriced_tokens > 0 && b.cost_usd <= 0 do return "—"
	if b.unpriced_tokens > 0 {
		cb: [24]u8
		return fmt.bprintf(buf, "%s+", usage_format_cost(cb[:], b.cost_usd))
	}
	return usage_format_cost(buf, b.cost_usd)
}

// ── Cache + background refresh ───────────────────────────────────────────────

usage_prices_cache_path :: proc(home: string) -> string {
	return fmt.tprintf("%s/.diri-odin/%s", home, USAGE_PRICES_FILE)
}

// Loads the on-disk cache into `t` when it changed. Returns the cache mtime (0 if none).
usage_prices_load_cache :: proc(t: ^Usage_Price_Table, path: string) -> i64 {
	st, serr := os.stat(path, context.temp_allocator)
	if serr != nil || st.type != .Regular do return 0
	mtime := time.to_unix_seconds(st.modification_time)
	if t.ready && t.count > 0 && t.source_mtime == mtime do return mtime
	// Read the ~5.6 MB price JSON via page-backed mmap so munmap returns all pages to the OS
	// immediately instead of stranding a 5.5 MB Malloc Large (empty) region on macOS.
	page_alloc := bg_page_allocator()
	raw, rerr := os.read_entire_file_from_path(path, page_alloc)
	if rerr != nil do return mtime
	defer delete(raw, page_alloc)
	fresh: Usage_Price_Table
	if usage_prices_parse(string(raw), &fresh) > 0 {
		usage_price_table_destroy(t)
		t^ = fresh
		t.source_mtime = mtime
	} else {
		usage_price_table_destroy(&fresh)
	}
	return mtime
}

@(private = "file")
USAGE_CURL :: "curl.exe" when ODIN_OS == .Windows else "/usr/bin/curl"
@(private = "file")
USAGE_CURL_ZIP :: "-s" when ODIN_OS == .Windows else "--compressed" // Windows' curl can't unpack

// Downloads the LiteLLM document to a nonce temp file, validates it, and
// atomically replaces the cache. Background thread only.
usage_prices_fetch :: proc(home: string) -> bool {
	dir := fmt.tprintf("%s/.diri-odin", home)
	if !os.exists(dir) do _ = os.make_directory(dir, os.Permissions{.Read_User, .Write_User, .Execute_User})
	final_path := usage_prices_cache_path(home)
	tmp_path := fmt.tprintf("%s/.%s.%d.%x.tmp", dir, USAGE_PRICES_FILE, os.get_pid(), u64(time.to_unix_nanoseconds(time.now())))
	defer if os.exists(tmp_path) do _ = os.remove(tmp_path)

	st, _, _, err := proc_exec(
		os.Process_Desc{
			command = {USAGE_CURL, "-fsSL", USAGE_CURL_ZIP, "--max-time", "90", "-o", tmp_path, USAGE_PRICES_URL},
		},
		context.temp_allocator,
	)
	if err != nil || !st.exited || st.exit_code != 0 do return false

	page_alloc := bg_page_allocator()
	raw, rerr := os.read_entire_file_from_path(tmp_path, page_alloc)
	if rerr != nil do return false
	probe: Usage_Price_Table
	n := usage_prices_parse(string(raw), &probe)
	usage_price_table_destroy(&probe)
	delete(raw, page_alloc)
	if n < USAGE_PRICES_MIN_MODELS do return false
	return os.rename(tmp_path, final_path) == nil
}

// Downloads the price list to disk, at most once per USAGE_PRICES_RETRY_SEC. Doesn't touch the
// loaded table, so a scan may run meanwhile. One caller at a time in each process.
usage_prices_download :: proc(home: string, now_unix: i64, fetch := usage_prices_fetch) -> bool {
	if g_usage_prices_last_attempt > 0 && now_unix - g_usage_prices_last_attempt < USAGE_PRICES_RETRY_SEC do return false
	g_usage_prices_last_attempt = now_unix
	return fetch(home)
}

@(private = "file")
usage_prices_try_fetch :: proc(home: string, now_unix: i64) -> bool {
	if !usage_prices_download(home, now_unix) do return false
	usage_prices_load_cache(&g_usage_prices, usage_prices_cache_path(home))
	return true
}

// Scans with the prices and billing already on disk; never goes online. The daemon's half of
// usage_scan_today_with_prices (phone_usage.odin downloads on its own thread).
usage_scan_today_cached :: proc(s: ^Usage_Today_Summary, home: string) {
	g_usage_price_active = &g_usage_prices
	defer g_usage_price_active = nil
	if len(home) > 0 do usage_prices_load_cache(&g_usage_prices, usage_prices_cache_path(home))
	usage_scan_today(s, 0)
	s.prices_count = g_usage_prices.count
	s.prices_updated_unix = g_usage_prices.source_mtime
}

// Background-job entry point: loads cached prices, scans transcripts, and refreshes
// the price list when it is missing or older than a day (re-pricing after a refresh).
usage_scan_today_with_prices :: proc(s: ^Usage_Today_Summary, now_sec: f64) {
	home := os.get_env("HOME", context.temp_allocator)
	now_unix := time.to_unix_seconds(time.now())
	g_usage_price_active = &g_usage_prices
	defer g_usage_price_active = nil

	cache_mtime: i64 = 0
	if len(home) > 0 do cache_mtime = usage_prices_load_cache(&g_usage_prices, usage_prices_cache_path(home))
	stale := cache_mtime == 0 || now_unix - cache_mtime > USAGE_PRICES_TTL_SEC
	have := g_usage_prices.ready && g_usage_prices.count > 0

	// Nothing to price with yet: fetch first so the first scan is useful.
	if len(home) > 0 && stale && !have {
		if usage_prices_try_fetch(home, now_unix) do stale = false
	}
	if len(home) > 0 do usage_refresh_grok_billed_cache(home, now_unix)
	usage_scan_today(s, now_sec)
	if len(home) > 0 && stale && have {
		if usage_prices_try_fetch(home, now_unix) do usage_scan_today(s, now_sec)
	}
	s.prices_count = g_usage_prices.count
	s.prices_updated_unix = g_usage_prices.source_mtime
}

// ── Tests ────────────────────────────────────────────────────────────────────

// Excerpt in LiteLLM's real format (values copied from the 2026-12-07 document).
USAGE_PRICES_FIXTURE :: `{
    "sample_spec": {
        "input_cost_per_token": 0.0,
        "output_cost_per_token": 0.0,
        "litellm_provider": "one of https://docs.litellm.ai/docs/providers"
    },
    "claude-opus-5-5": {
        "cache_creation_input_token_cost": 5e-06,
        "cache_read_input_token_cost": 2e-07,
        "input_cost_per_token": 4e-06,
        "output_cost_per_token": 2e-05,
        "search_context_cost_per_query": {"search_context_size_high": 0.01},
        "litellm_provider": "anthropic"
    },
    "claude-sonnet-4-6": {
        "cache_creation_input_token_cost": 3.75e-06,
        "cache_creation_input_token_cost_above_1hr": 6e-06,
        "cache_read_input_token_cost": 3e-07,
        "input_cost_per_token": 3e-06,
        "input_cost_per_token_batches": 1.5e-06,
        "output_cost_per_token": 1.5e-05
    },
    "claude-fable-latest": {
        "litellm_provider": "anthropic",
        "mode": "chat"
    },
    "gpt-5.4": {
        "cache_read_input_token_cost": 2.5e-07,
        "cache_read_input_token_cost_above_272k_tokens": 5e-07,
        "cache_read_input_token_cost_priority": 5e-07,
        "input_cost_per_token": 2.5e-06,
        "input_cost_per_token_above_272k_tokens": 5e-06,
        "input_cost_per_token_above_272k_tokens_batches": 2.5e-06,
        "input_cost_per_token_priority": 5e-06,
        "output_cost_per_token": 1.5e-05,
        "output_cost_per_token_above_272k_tokens": 2.25e-05
    },
    "azure/gpt-6.2-sol": {
        "input_cost_per_token": 2.2e-06,
        "output_cost_per_token": 1.1e-05
    },
    "openai/gpt-6.2-sol": {
        "cache_creation_input_token_cost": 2.5e-06,
        "cache_read_input_token_cost": 1e-07,
        "input_cost_per_token": 2e-06,
        "output_cost_per_token": 1e-05
    },
    "gemini/gemini-4-neon": {
        "cache_read_input_token_cost": 1.5e-07,
        "input_cost_per_token": 3e-06,
        "output_cost_per_token": 1.5e-05
    },
    "vertex_ai/gemini-4-neon": {
        "cache_read_input_token_cost": 1.5e-07,
        "input_cost_per_token": 3e-06,
        "output_cost_per_token": 1.5e-05
    },
    "gemini-2.5-pro": {
        "cache_read_input_token_cost": 1.25e-07,
        "input_cost_per_token": 1.25e-06,
        "output_cost_per_token": 1e-05
    },
    "reseller-a/glm-x": {"input_cost_per_token": 1e-06, "output_cost_per_token": 2e-06},
    "reseller-b/glm-x": {"input_cost_per_token": 3e-06, "output_cost_per_token": 4e-06}
}`

@(test)
test_usage_prices_parse_litellm_fixture :: proc(t: ^testing.T) {
	tbl: Usage_Price_Table
	defer usage_price_table_destroy(&tbl)
	n := usage_prices_parse(USAGE_PRICES_FIXTURE, &tbl)
	// sample_spec(0/0 still parses), opus-5-5, sonnet-4-6, gpt-5.4, gemini-2.5-pro, gpt-6.2-sol + gemini-4-neon aliases.
	testing.expect_value(t, n, 7)
	testing.expect(t, "claude-fable-latest" not_in tbl.rates, "entries without input/output rates are dropped")
	testing.expect(t, "glm-x" not_in tbl.rates, "conflicting reseller prices do not make an alias")

	opus, ok := usage_price_lookup(&tbl, "claude-opus-5-5")
	testing.expect(t, ok, "opus 5.5 priced")
	testing.expect_value(t, opus.base.input, 4e-06)
	testing.expect_value(t, opus.base.cache_read, 2e-07)
	testing.expect_value(t, opus.base.cache_write, 5e-06)
	testing.expect_value(t, opus.base.cache_write_1h, 5e-06) // falls back to the 5-minute rate

	son, _ := usage_price_lookup(&tbl, "claude-sonnet-4-6")
	testing.expect_value(t, son.base.cache_write_1h, 6e-06)

	g54, _ := usage_price_lookup(&tbl, "gpt-5.4")
	testing.expect_value(t, g54.tier_count, 1)
	testing.expect_value(t, g54.tiers[0].threshold, i64(272_000))
	testing.expect_value(t, g54.tiers[0].rates.input, 5e-06)
	testing.expect_value(t, g54.tiers[0].rates.output, 2.25e-05)
	testing.expect_value(t, g54.tiers[0].rates.cache_read, 5e-07)

	// First-party (openai/) beats a cloud reseller (azure/) for the bare name.
	sol, ok_sol := usage_price_lookup(&tbl, "gpt-6.2-sol")
	testing.expect(t, ok_sol, "gpt-6.2-sol priced via openai/ alias")
	testing.expect_value(t, sol.base.input, 2e-06)
	testing.expect_value(t, sol.base.cache_read, 1e-07)

	// Tier applies once the prompt exceeds 272k tokens.
	big := Usage_Turn_Tokens{uncached_input = 300_000}
	testing.expect_value(t, usage_rate_at(g54, big).input, 5e-06)
	testing.expect_value(t, usage_rate_at(g54, Usage_Turn_Tokens{uncached_input = 1000}).input, 2.5e-06)
}

@(test)
test_usage_prices_name_normalization :: proc(t: ^testing.T) {
	tbl: Usage_Price_Table
	defer usage_price_table_destroy(&tbl)
	usage_prices_parse(USAGE_PRICES_FIXTURE, &tbl)

	testing.expect_value(t, usage_price_strip_date("claude-opus-5-5-20261101"), "claude-opus-5-5")
	testing.expect_value(t, usage_price_strip_date("gpt-5.5-2026-04-23"), "gpt-5.5")
	testing.expect_value(t, usage_price_strip_date("gpt-6.2-sol"), "gpt-6.2-sol")
	testing.expect_value(t, usage_price_strip_effort("gemini-4-neon-high"), "gemini-4-neon")

	nb: [96]u8
	testing.expect_value(t, usage_price_normalize("Anthropic/Claude-Opus-5-5[1m]", nb[:]), "claude-opus-5-5")
	testing.expect_value(t, usage_price_normalize("vertex_ai/claude-opus-5-5@default", nb[:]), "claude-opus-5-5")

	found :: proc(tbl: ^Usage_Price_Table, m: string) -> bool {
		_, ok := usage_price_lookup(tbl, m)
		return ok
	}
	testing.expect(t, found(&tbl, "claude-opus-5-5-20261101"), "dated Claude ID")
	testing.expect(t, found(&tbl, "anthropic/claude-opus-5-5"), "provider-prefixed ID")
	testing.expect(t, found(&tbl, "claude-opus-5-5[1m]"), "context variant")
	testing.expect(t, found(&tbl, "gpt-6.2-sol"), "gpt-6.2-sol")
	testing.expect(t, found(&tbl, "openai/gpt-6.2-sol"), "openai/gpt-6.2-sol")
	testing.expect(t, found(&tbl, "gemini-4-neon"), "gemini-4-neon via gemini/ alias")
	testing.expect(t, found(&tbl, "gemini-4-neon-high"), "Antigravity effort suffix")
	testing.expect(t, !found(&tbl, "gemini-4-hydrogen-tiered-xhigh"), "unlisted Gemini 4 model stays unpriced")
	testing.expect(t, !found(&tbl, "gpt-6.3-luna"), "unlisted GPT-6 model stays unpriced")
	testing.expect(t, !found(&tbl, "opus"), "bare family names are ambiguous")
	testing.expect(t, !found(&tbl, "<synthetic>"), "synthetic messages are unbilled")
	testing.expect(t, !found(&tbl, "codex"), "no model ID is not a price")
}

@(test)
test_usage_prices_unpriced_handling :: proc(t: ^testing.T) {
	tbl: Usage_Price_Table
	defer usage_price_table_destroy(&tbl)
	usage_prices_parse(USAGE_PRICES_FIXTURE, &tbl)
	g_usage_price_active = &tbl
	defer g_usage_price_active = nil

	day_start, _ := usage_parse_rfc3339_unix("2026-12-02T00:00:00Z")
	seen := make(Usage_Seen, 16, context.temp_allocator)
	cb: Usage_Bucket
	usage_parse_claude_jsonl(
		`{"type":"assistant","timestamp":"2026-12-02T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5-5-20261101","usage":{"input_tokens":1000000,"output_tokens":100000}}}` + "\n" +
		`{"type":"assistant","timestamp":"2026-12-02T10:01:00Z","requestId":"r2","message":{"id":"m2","model":"claude-mystery-9","usage":{"input_tokens":500000,"output_tokens":0}}}` + "\n",
		day_start, &seen, &cb,
	)
	testing.expect_value(t, cb.turns, 2)
	// Opus 5.5 at LiteLLM rates: 1M*$4 + 0.1M*$20 = $6.00; the unknown model adds nothing.
	testing.expect(t, abs(cb.cost_usd - 6.0) < 1e-9, "only the priced turn has a cost")
	testing.expect_value(t, cb.unpriced_tokens, i64(500_000))
	testing.expect_value(t, cb.unpriced_turns, 1)

	buf: [32]u8
	testing.expect_value(t, usage_format_bucket_cost(buf[:], cb), "$6.00+")
	only_unpriced := Usage_Bucket{input_tokens = 10, unpriced_tokens = 10, unpriced_turns = 1, turns = 1}
	testing.expect_value(t, usage_format_bucket_cost(buf[:], only_unpriced), "—")

	sum: Usage_Today_Summary
	usage_bucket_add(&sum.total, cb)
	usage_refresh_label(&sum)
	testing.expect_value(t, usage_summary_label(&sum), "$6.00+ · 1.6M")
	sum2: Usage_Today_Summary
	usage_bucket_add(&sum2.total, only_unpriced)
	usage_refresh_label(&sum2)
	testing.expect_value(t, usage_summary_label(&sum2), "— · 10")

	// No price list at all (offline first run): nothing is guessed.
	g_usage_price_active = nil
	ox: Usage_Bucket
	usage_parse_codex_jsonl(
		`{"type":"turn_context","payload":{"model":"gpt-5.4"}}` + "\n" +
		`{"type":"event_msg","timestamp":"2026-12-02T11:00:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":10}}}}` + "\n",
		day_start, &ox,
	)
	testing.expect_value(t, ox.cost_usd, 0.0)
	testing.expect_value(t, ox.unpriced_tokens, i64(1010))
}

@(test)
test_usage_scan_limit_is_reported :: proc(t: ^testing.T) {
	home := fmt.tprintf(TEST_TMP + "/diri-usage-scanlimit-%d-%x", os.get_pid(), u64(time.to_unix_nanoseconds(time.now())))
	dir := fmt.tprintf("%s/.pi/agent/sessions/p", home)
	_ = os.make_directory_all(dir)
	defer os.remove_all(home)
	for i in 0 ..< 145 {
		_ = os.write_entire_file(fmt.tprintf("%s/s%d.jsonl", dir, i), transmute([]u8)string("{}\n"))
	}
	s: Usage_Today_Summary
	usage_scan_today_from_home(&s, home, time.to_unix_seconds(time.now()) - 3600)
	testing.expect_value(t, s.files_skipped[.Pi], 5) // Pi budget is 140 files
	testing.expect_value(t, usage_summary_files_skipped(&s), 5)
}
