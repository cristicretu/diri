package diri

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// ── Usage totals between runs of the app ─────────────────────────────────────
// Every launch read the whole 30 days of transcripts again: 8 to 10 s and 10 GB of disk on a real
// home. The incremental scan's state (usage_incremental.odin) is now kept in
// <home>/.diri-odin/cache/usage-scan.bin, and a launch reads what was written since.
//
// The file is only a cache. It holds for one build (a new one may count differently) and is dropped
// when anything about it is off: another home, a bad checksum, or a transcript in the window that is
// gone since, which a full scan would not count. It has transcript paths, model names, turn hashes and
// totals; no text from any chat.
//
// Little is lost when the app quits before a save: the next launch reads those bytes again. So it is
// written after a full scan, after midnight, and once per USAGE_CP_EVERY bytes of new transcripts.

USAGE_CP_EVERY :: i64(64 << 20) // about 50 ms of reading
USAGE_CP_MAGIC :: u64(0x3150435352494420)
USAGE_CP_MAX   :: 256 << 20

g_usage_cp_path: string // for benches: "" is the usual place

Usage_Cp_Head :: struct {
	magic:                                  u64,
	sum:                                    u64, // of everything after the head
	size:                                   i64, // of the whole file
	build:                                  u64,
	files, seen, prices, split:             i64,
	day_start, prices_mtime, max_ts:        i64,
	prices_count:                           i64,
	models_full:                            b64,
}

usage_cp_path :: proc(home: string) -> string {
	if len(g_usage_cp_path) > 0 do return g_usage_cp_path
	return len(home) == 0 ? "" : fmt.tprintf("%s/.diri-odin/cache/usage-scan.bin", strings.trim_right(home, "/"))
}

// The build, and the shape of what is stored as it lies in memory.
@(private = "file")
cp_build :: proc() -> u64 {
	return hash.fnv64a(transmute([]u8)fmt.tprintf("%s %s %d %d %d", DIRI_BUILD_TAG, ODIN_COMPILE_TIMESTAMP, size_of(Usage_Cp_Head), size_of(Usage_Today_Summary), size_of(Usage_Inc_File)))
}

@(private = "file")
cp_put :: proc(b: ^[dynamic]u8, v: ^$T) where intrinsics.type_is_simple_compare(T) || T == Usage_Today_Summary || T == Usage_Inc_File {
	append(b, ..mem.ptr_to_bytes(v))
}

@(private = "file")
cp_put_str :: proc(b: ^[dynamic]u8, s: string) {
	n := i64(len(s))
	cp_put(b, &n)
	append(b, s)
}

@(private = "file")
Cp_Reader :: struct {
	b:   []u8,
	bad: bool,
}

@(private = "file")
cp_get :: proc(r: ^Cp_Reader, v: ^$T) {
	if len(r.b) < size_of(T) {
		r.bad = true
		return
	}
	copy(mem.ptr_to_bytes(v), r.b)
	r.b = r.b[size_of(T):]
}

// Points into the file.
@(private = "file")
cp_get_str :: proc(r: ^Cp_Reader) -> string {
	n: i64
	cp_get(r, &n)
	if r.bad || n < 0 || n > i64(len(r.b)) {
		r.bad = true
		return ""
	}
	s := string(r.b[:n])
	r.b = r.b[n:]
	return s
}

usage_cp_save :: proc(inc: ^Usage_Inc_State, path: string) {
	if !inc.valid || len(path) == 0 || len(inc.home) == 0 do return
	b := make([dynamic]u8, 0, size_of(Usage_Cp_Head) + size_of(Usage_Today_Summary) + len(inc.files) * (size_of(Usage_Inc_File) + 200) + len(inc.seen) * 12 + 4096, bg_page_allocator())
	defer delete(b)
	head := Usage_Cp_Head {
		magic        = USAGE_CP_MAGIC,
		build        = cp_build(),
		files        = i64(len(inc.files)),
		seen         = i64(len(inc.seen)),
		prices       = i64(len(inc.prices_used)),
		day_start    = inc.day_start,
		prices_mtime = inc.prices_mtime,
		prices_count = i64(inc.prices_count),
		max_ts       = inc.max_ts,
		split        = i64(len(inc.split_days)),
		models_full  = b64(inc.models_full),
	}
	cp_put(&b, &head)
	cp_put_str(&b, inc.home)
	cp_put(&b, &inc.acc)
	for path, &f in inc.files {
		cp_put_str(&b, path)
		cp_put(&b, &f)
	}
	for id, day in inc.seen {
		id, day := id, day
		cp_put(&b, &id)
		cp_put(&b, &day)
	}
	for day in inc.split_days {
		day := day
		cp_put(&b, &day)
	}
	for model, h in inc.prices_used {
		h := h
		cp_put_str(&b, model)
		cp_put(&b, &h)
	}
	if len(b) > USAGE_CP_MAX do return
	head.size = i64(len(b))
	head.sum = hash.fnv64a(b[size_of(head):])
	copy(b[:], mem.ptr_to_bytes(&head))
	inc.unsaved = 0 // a disk that can't be written to is tried again after as many bytes, not every minute
	if i := strings.last_index_byte(path, '/'); i > 0 do _ = os.make_directory_all(path[:i])
	_ = diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(b), i32(len(b)))
}

usage_cp_load :: proc(inc: ^Usage_Inc_State, path, home: string, day_start: i64) -> bool {
	if len(path) == 0 || len(home) == 0 do return false
	page := bg_page_allocator()
	raw, err := os.read_entire_file_from_path(path, page)
	if err != nil do return false
	defer delete(raw, page)
	if len(raw) > USAGE_CP_MAX do return false
	r := Cp_Reader{b = raw}
	head: Usage_Cp_Head
	cp_get(&r, &head)
	if r.bad || head.magic != USAGE_CP_MAGIC || head.build != cp_build() || head.size != i64(len(raw)) || head.sum != hash.fnv64a(r.b) do return false
	if cp_get_str(&r) != home || r.bad do return false
	left := i64(len(r.b))
	if head.files < 0 || head.seen < 0 || head.prices < 0 || head.split < 0 || head.split > left || head.files > left || head.seen > left || head.prices > left do return false

	heap := runtime.heap_allocator()
	usage_inc_reset(inc)
	inc.home = strings.clone(home, heap)
	inc.day_start = head.day_start
	inc.prices_mtime, inc.prices_count = head.prices_mtime, int(head.prices_count)
	inc.max_ts, inc.models_full = head.max_ts, bool(head.models_full)
	inc.files = make(map[string]Usage_Inc_File, int(head.files), heap)
	inc.seen = make(Usage_Seen, int(head.seen), heap)
	inc.prices_used = make(map[string]u64, int(head.prices), heap)
	inc.split_days = make(map[i32]struct{}, int(head.split), heap)
	cp_get(&r, &inc.acc)
	win_start := day_start - i64(USAGE_HISTORY_DAYS - 1) * 86400 // today's: Claude Code deletes chats as they get older than it
	for _ in 0 ..< head.files {
		p := cp_get_str(&r)
		f: Usage_Inc_File
		cp_get(&r, &f)
		if r.bad do break
		if f.mtime >= win_start && !os.exists(p) {
			r.bad = true
			break
		}
		inc.files[strings.clone(p, heap)] = f
	}
	for _ in 0 ..< head.seen {
		if r.bad do break
		id: u64
		day: i32
		cp_get(&r, &id)
		cp_get(&r, &day)
		if !r.bad do inc.seen[id] = day
	}
	for _ in 0 ..< head.split {
		if r.bad do break
		day: i32
		cp_get(&r, &day)
		if !r.bad do inc.split_days[day] = {}
	}
	for _ in 0 ..< head.prices {
		if r.bad do break
		m := cp_get_str(&r)
		h: u64
		cp_get(&r, &h)
		if !r.bad do inc.prices_used[strings.clone(m, heap)] = h
	}
	if r.bad || len(r.b) != 0 {
		usage_inc_reset(inc)
		return false
	}
	inc.valid = true
	return true
}

@(test)
test_usage_checkpoint_carries_on_after_a_restart :: proc(t: ^testing.T) {
	prices: Usage_Price_Table
	defer usage_price_table_destroy(&prices)
	usage_prices_parse(USAGE_PRICES_FIXTURE, &prices)
	g_usage_price_active = &prices
	defer g_usage_price_active = nil
	home := fmt.tprintf(TEST_TMP + "/diri-usage-cp-%d", os.get_pid())
	defer os.remove_all(home)
	dir := fmt.tprintf("%s/.claude/projects/p", home)
	_ = os.make_directory_all(dir)
	day := cp_test_day()
	turn :: proc(id: string, at: i64, model := "claude-sonnet-4-6") -> string {
		y, mo, d := time.date(time.unix(at, 0))
		h, mi, s := time.clock(time.unix(at, 0))
		return fmt.tprintf(`{{"type":"assistant","timestamp":"%04d-%02d-%02dT%02d:%02d:%02dZ","requestId":"r-%s","message":{{"id":"m-%s","model":"%s","usage":{{"input_tokens":1000,"output_tokens":100}}}}}}` + "\n", y, int(mo), d, h, mi, s, id, id, model)
	}
	put :: proc(path, text: string, at: i64) {
		f, err := os.open(path, {.Write, .Append, .Create}, os.Permissions{.Read_User, .Write_User})
		if err != nil do return
		_, _ = os.write_string(f, text)
		os.close(f)
		_ = os.change_times(path, time.unix(at, 0), time.unix(at, 0))
	}
	// A launch: what is on disk and nothing else. Equal to reading everything.
	launch :: proc(t: ^testing.T, home: string, day: i64, loads: bool, loc := #caller_location) -> (s: Usage_Today_Summary) {
		inc: Usage_Inc_State
		defer usage_inc_reset(&inc)
		path := usage_cp_path(home)
		testing.expect_value(t, usage_cp_load(&inc, path, home, day), loads, loc)
		usage_scan_incremental_with(&inc, &s, home, day)
		usage_cp_save(&inc, path)
		full: Usage_Today_Summary
		usage_scan_today_from_home(&full, home, day)
		cp_test_same(t, &s, &full, loc)
		return
	}
	a, b, old := fmt.tprintf("%s/a.jsonl", dir), fmt.tprintf("%s/b.jsonl", dir), fmt.tprintf("%s/old.jsonl", dir)
	put(old, turn("o1", day - 29 * 86400 + 60, "claude-opus-4-5-20251101"), day - 29 * 86400 + 60)
	put(a, strings.concatenate({turn("a1", day - 86400), turn("a2", day + 3600)}, context.temp_allocator), day + 3600)
	put(b, turn("b1", day + 7200), day + 7200)

	// One reply written across a midnight: once its first day is out, the other half counts.
	put(old, strings.concatenate({turn("o2", day - 28 * 86400 - 1), turn("o2", day - 28 * 86400 + 1)}, context.temp_allocator), day - 28 * 86400 + 1)
	s := launch(t, home, day, false)
	testing.expect_value(t, s.total.turns, 2)
	testing.expect_value(t, s.model_count, 2)

	// Written while the app was closed: a new turn, and one already counted.
	put(a, strings.concatenate({turn("a3", day + 9000), turn("b1", day + 7200)}, context.temp_allocator), day + 9000)
	s = launch(t, home, day, true)
	testing.expect_value(t, s.total.turns, 3)

	// The next day: today starts from nothing, yesterday keeps its turns, the oldest day is out. Its
	// transcript may be deleted by then.
	day += 86400
	s = launch(t, home, day, true)
	testing.expect_value(t, s.days[0].by_provider[.Claude].turns, 1)
	day += 86400
	_ = os.remove(old)
	s = launch(t, home, day, true)
	testing.expect_value(t, s.total.turns, 0)
	testing.expect_value(t, s.days[USAGE_HISTORY_DAYS - 3].by_provider[.Claude].turns, 3)
	testing.expect_value(t, s.model_count, 1)
	put(b, turn("b2", day + 60), day + 60)
	s = launch(t, home, day, true)
	testing.expect_value(t, s.total.turns, 1)

	// A transcript of this month deleted: not counted any more, as before.
	_ = os.remove(a)
	s = launch(t, home, day, false)
	testing.expect_value(t, s.days[USAGE_HISTORY_DAYS - 3].by_provider[.Claude].turns, 1)

	// A damaged file is read as none.
	path := usage_cp_path(home)
	raw, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	inc: Usage_Inc_State
	defer usage_inc_reset(&inc)
	for cut in ([]int{0, 7, size_of(Usage_Cp_Head), len(raw) / 2, len(raw) - 1}) {
		_ = os.write_entire_file(path, raw[:cut])
		testing.expect(t, !usage_cp_load(&inc, path, home, day))
	}
	raw[len(raw) / 2] ~= 0x40
	_ = os.write_entire_file(path, raw)
	testing.expect(t, !usage_cp_load(&inc, path, home, day))
}

@(test)
test_usage_new_prices_only_matter_for_used_models :: proc(t: ^testing.T) {
	prices: Usage_Price_Table
	defer usage_price_table_destroy(&prices)
	usage_prices_parse(USAGE_PRICES_FIXTURE, &prices)
	prices.source_mtime = 1
	g_usage_price_active = &prices
	defer g_usage_price_active = nil
	home := fmt.tprintf(TEST_TMP + "/diri-usage-price-%d", os.get_pid())
	defer os.remove_all(home)
	dir := fmt.tprintf("%s/.claude/projects/p", home)
	_ = os.make_directory_all(dir)
	day := cp_test_day()
	y, mo, d := time.date(time.unix(day, 0))
	line := fmt.tprintf(`{{"type":"assistant","timestamp":"%04d-%02d-%02dT10:00:00Z","requestId":"r","message":{{"id":"m","model":"claude-sonnet-4-6","usage":{{"input_tokens":1000,"output_tokens":100}}}}}}` + "\n", y, int(mo), d)
	_ = os.write_entire_file(fmt.tprintf("%s/s.jsonl", dir), transmute([]u8)line)
	inc: Usage_Inc_State
	defer usage_inc_reset(&inc)
	s, full: Usage_Today_Summary
	usage_scan_incremental_with(&inc, &s, home, day)
	cost := s.total.cost_usd
	testing.expect(t, cost > 0)
	inc.unsaved = 0

	prices.source_mtime = 2 // a new list, the same price: nothing is read again
	usage_scan_incremental_with(&inc, &s, home, day)
	testing.expect_value(t, inc.unsaved, 0)
	testing.expect_value(t, s.total.cost_usd, cost)

	prices.source_mtime = 3
	r := prices.rates["claude-sonnet-4-6"]
	r.base.input *= 2
	prices.rates["claude-sonnet-4-6"] = r
	usage_scan_incremental_with(&inc, &s, home, day)
	usage_scan_today_from_home(&full, home, day)
	testing.expect(t, s.total.cost_usd > cost)
	cp_test_same(t, &s, &full)
}

@(private = "file")
cp_test_day :: proc() -> i64 {
	day, _ := usage_parse_rfc3339_unix("2026-12-02T00:00:00Z")
	return day
}

// The same usage in every part of two summaries. Models may be in another order.
usage_summary_same :: proc(a, b: ^Usage_Today_Summary) -> bool {
	near :: proc(x, y: f64) -> bool {return abs(x - y) <= 1e-6 * max(1, abs(x), abs(y))}
	bucket :: proc(x, y: Usage_Bucket) -> bool {
		return x.turns == y.turns && x.input_tokens == y.input_tokens && x.output_tokens == y.output_tokens && x.cache_read_tokens == y.cache_read_tokens &&
			x.cache_write_tokens == y.cache_write_tokens && x.unpriced_tokens == y.unpriced_tokens && x.unpriced_turns == y.unpriced_turns && near(x.cost_usd, y.cost_usd) &&
			near(x.billed_cost_usd, y.billed_cost_usd) && near(x.estimated_cost_usd, y.estimated_cost_usd) && near(x.cache_read_savings_usd, y.cache_read_savings_usd)
	}
	if !bucket(a.total, b.total) || a.model_count != b.model_count || a.files_skipped != b.files_skipped do return false
	for p in Usage_Provider {
		if !bucket(a.by_provider[p], b.by_provider[p]) do return false
		for i in 0 ..< USAGE_HISTORY_DAYS do if a.days[i].day_unix != b.days[i].day_unix || !bucket(a.days[i].by_provider[p], b.days[i].by_provider[p]) do return false
		for i in 0 ..< 24 do if !bucket(a.today_hours[i][p], b.today_hours[i][p]) do return false
	}
	for &m in a.models[:a.model_count] {
		found := false
		for &n in b.models[:b.model_count] {
			if m.provider != n.provider || string(m.name_buf[:m.name_len]) != string(n.name_buf[:n.name_len]) do continue
			found = true
			for i in 0 ..< USAGE_HISTORY_DAYS {
				if m.days_turns[i] != n.days_turns[i] || m.days_toks[i] != n.days_toks[i] || m.days_unpriced_toks[i] != n.days_unpriced_toks[i] do return false
				if !near(m.days_cost[i], n.days_cost[i]) || !near(m.days_billed[i], n.days_billed[i]) || !near(m.days_estimated[i], n.days_estimated[i]) do return false
			}
		}
		if !found do return false
	}
	return true
}

@(private = "file")
cp_test_same :: proc(t: ^testing.T, a, b: ^Usage_Today_Summary, loc := #caller_location) {
	testing.expect(t, usage_summary_same(a, b), "not what a full scan counts", loc = loc)
}
