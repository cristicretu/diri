package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:testing"

// ── Incremental usage scan ───────────────────────────────────────────────────
// The sidebar's "Today $" line rescans every 60 s. Reading every in-window transcript each time
// cost 3.4-3.9 s of CPU per scan on a real home (661 Claude files, 3.8 GB in 30 days): about 6 % of
// a core forever, plus the disk traffic. JSONL transcripts are append-only, so the scan now keeps
// its totals and the dedup set between runs and reads only the bytes appended since the last one.
//
// Reset to a full rescan when: the local day changes (the 30-day window moves), the price table
// changes (costs are priced while parsing), HOME changes, or any file got shorter (rewritten).
// Gemini/OpenCode whole-file JSON is small and not append-only: it is still read in full each scan.
// Only the background usage worker touches this state (one scan at a time: g_bg_usage_in_flight).

Usage_Inc_File :: struct {
	offset:          i64, // bytes consumed: just after the last complete line
	codex_model_buf: [96]u8,
	codex_model_len: int,
	has_prev_tot:    bool,
	prev_tot_i:      i64,
	prev_tot_c:      i64,
	prev_tot_o:      i64,
	inode:           u128, // identity: a replaced file (rename over, rotation) restarts the scan
	tail_hash:       u64,  // FNV-1a of the bytes just before `offset`: catches in-place rewrites
}

Usage_Inc_State :: struct {
	valid:        bool,
	needs_reset:  bool,
	home:         string,
	day_start:    i64,
	prices_count: int,
	prices_mtime: i64,
	acc:          Usage_Today_Summary, // JSONL providers only
	seen:         map[u64]struct{},
	files:        map[string]Usage_Inc_File,
}

g_usage_inc: Usage_Inc_State
// Non-nil only while usage_scan_today_incremental walks JSONL transcripts. Thread-local so tests
// can run their own Usage_Inc_State in parallel with the app's.
@(thread_local) g_usage_inc_active: ^Usage_Inc_State

USAGE_INC_UNCHANGED :: (^Usage_Inc_File)(uintptr(1))

usage_inc_reset :: proc(inc: ^Usage_Inc_State) {
	for k in inc.files do delete(k, runtime.heap_allocator())
	delete(inc.files)
	delete(inc.seen)
	delete(inc.home, runtime.heap_allocator())
	inc^ = {}
}

// Called by usage_stream_jsonl_file with the opened file. nil = no incremental scan running (read
// the whole file); USAGE_INC_UNCHANGED = nothing new (skip); otherwise the file's entry, with `f`
// positioned at its offset.
usage_inc_file_begin :: proc(path: string, f: ^os.File) -> ^Usage_Inc_File {
	inc := g_usage_inc_active
	if inc == nil do return nil
	fi, serr := os.fstat(f, context.temp_allocator)
	if serr != nil do return USAGE_INC_UNCHANGED
	size := fi.size
	e, ok := &inc.files[path]
	if !ok {
		inc.files[fmt.aprint(path, allocator = runtime.heap_allocator())] = Usage_Inc_File{inode = fi.inode}
		e = &inc.files[path]
	}
	// Rotation or rewrite: shorter, a different file under the same name, or different bytes
	// before the offset. Totals already include the old contents, so only a full rescan is right.
	if size < e.offset || (e.offset > 0 && (fi.inode != e.inode || usage_inc_tail_hash(f, e.offset) != e.tail_hash)) {
		inc.needs_reset = true
		return USAGE_INC_UNCHANGED
	}
	if size == e.offset do return USAGE_INC_UNCHANGED
	if e.offset > 0 {
		if _, err := os.seek(f, e.offset, .Start); err != nil do return USAGE_INC_UNCHANGED
	}
	return e
}

// Records where the scan stopped in `f`: the offset and the hash of the bytes before it.
usage_inc_file_end :: proc(e: ^Usage_Inc_File, f: ^os.File, offset: i64) {
	e.offset = offset
	e.tail_hash = usage_inc_tail_hash(f, offset)
}

USAGE_INC_TAIL_WINDOW :: 4096

// FNV-1a of up to 4 KiB ending at `offset` (one pread; 0 for an empty prefix or a read error).
usage_inc_tail_hash :: proc(f: ^os.File, offset: i64) -> u64 {
	if offset <= 0 do return 0
	buf: [USAGE_INC_TAIL_WINDOW]u8
	start := max(i64(0), offset - USAGE_INC_TAIL_WINDOW)
	want := int(offset - start)
	n, _ := os.read_at(f, buf[:want], start)
	if n != want do return 1 // unreadable prefix: never equals a real hash in practice, so it rescans
	h: u64 = 0xcbf29ce484222325
	for c in buf[:n] {
		h ~= u64(c)
		h *= 0x00000100000001b3
	}
	return h
}

// True when an incremental scan already consumed exactly `size` bytes of this same file: the
// directory listing settles it without opening the file (most transcripts in the window are idle).
usage_inc_size_unchanged :: proc(path: string, size: i64, inode: u128) -> bool {
	inc := g_usage_inc_active
	if inc == nil do return false
	e, ok := inc.files[path]
	return ok && e.offset == size && size > 0 && (inode == 0 || inode == e.inode)
}

@(private = "file")
usage_inc_init_summary :: proc(s: ^Usage_Today_Summary, day_start_unix: i64) {
	s^ = {}
	s.day_start_unix = day_start_unix
	win_start := day_start_unix - i64(USAGE_HISTORY_DAYS - 1) * 86400
	for d in 0 ..< USAGE_HISTORY_DAYS {
		s.days[d] = Usage_Day_Bucket{day_unix = win_start + i64(d) * 86400}
	}
}

// Same result as usage_scan_today_from_home, reading only what changed since the previous call.
usage_scan_today_incremental :: proc(s: ^Usage_Today_Summary, home: string, day_start_unix: i64) {
	usage_scan_incremental_with(&g_usage_inc, s, home, day_start_unix)
}

usage_scan_incremental_with :: proc(inc: ^Usage_Inc_State, s: ^Usage_Today_Summary, home: string, day_start_unix: i64) {
	prices_count, prices_mtime := 0, i64(0)
	if g_usage_price_active != nil {
		prices_count = g_usage_price_active.count
		prices_mtime = g_usage_price_active.source_mtime
	}
	for attempt in 0 ..< 2 {
		if !inc.valid || inc.needs_reset || inc.day_start != day_start_unix || inc.home != home ||
		   inc.prices_count != prices_count || inc.prices_mtime != prices_mtime {
			usage_inc_reset(inc)
			inc.valid = true
			inc.home = fmt.aprint(home, allocator = runtime.heap_allocator())
			inc.day_start = day_start_unix
			inc.prices_count = prices_count
			inc.prices_mtime = prices_mtime
			inc.seen = make(map[u64]struct{}, 1024, runtime.heap_allocator())
			inc.files = make(map[string]Usage_Inc_File, 256, runtime.heap_allocator())
			usage_inc_init_summary(&inc.acc, day_start_unix)
		}
		acc := &inc.acc
		acc.files_skipped = {}
		if len(home) == 0 do break
		win_start := day_start_unix - i64(USAGE_HISTORY_DAYS - 1) * 86400

		g_usage_inc_active = inc
		usage_scan_claude_codex(home, win_start, &inc.seen, acc)
		usage_scan_antigravity_transcripts(home, win_start, &acc.by_provider[.Gemini], acc)
		budget := 140
		usage_scan_tree(fmt.tprintf("%s/.pi/agent/sessions", home), ".jsonl", 0, win_start, .Pi, &inc.seen, &acc.by_provider[.Pi], acc, &budget, &acc.files_skipped[.Pi])
		if gdir := grok_home_dir(home, context.temp_allocator); len(gdir) > 0 {
			gbudget := 200
			usage_scan_tree(fmt.tprintf("%s/sessions", gdir), ".jsonl", 0, win_start, .Grok, &inc.seen, &acc.by_provider[.Grok], acc, &gbudget, &acc.files_skipped[.Grok])
		}
		g_usage_inc_active = nil

		if !inc.needs_reset || attempt == 1 do break
	}
	inc.needs_reset = false

	// Start from the kept JSONL totals, then add the whole-file JSON providers fresh.
	keep_scanned, keep_last := s.scanned, s.last_scan_sec
	s^ = inc.acc
	s.scanned, s.last_scan_sec = keep_scanned, keep_last
	s.scanned = true
	if len(home) > 0 {
		win_start := day_start_unix - i64(USAGE_HISTORY_DAYS - 1) * 86400
		seen := make(map[u64]struct{}, 16, context.temp_allocator)
		budget := 160
		usage_scan_tree(fmt.tprintf("%s/.gemini/tmp", home), ".json", 0, win_start, .Gemini, &seen, &s.by_provider[.Gemini], s, &budget, &s.files_skipped[.Gemini])
		budget = 200
		usage_scan_tree(fmt.tprintf("%s/.local/share/opencode/storage/message", home), ".json", 0, win_start, .OpenCode, &seen, &s.by_provider[.OpenCode], s, &budget, &s.files_skipped[.OpenCode])
		usage_scan_grok_billed_cache(home, win_start, &seen, &s.by_provider[.Grok], s)
	}
	s.total = {}
	for p in Usage_Provider do usage_bucket_add(&s.total, s.by_provider[p])
	usage_refresh_label(s)
}

@(test)
test_usage_incremental_matches_full_scan :: proc(t: ^testing.T) {
	prices: Usage_Price_Table
	defer usage_price_table_destroy(&prices)
	usage_prices_parse(USAGE_PRICES_FIXTURE, &prices)
	g_usage_price_active = &prices
	defer g_usage_price_active = nil
	defer usage_inc_reset(&g_usage_inc)

	home := fmt.tprintf(TEST_TMP + "/diri-usage-inc-%d", os.get_pid())
	dir := fmt.tprintf("%s/.claude/projects/p", home)
	_ = os.make_directory_all(dir)
	defer os.remove_all(home)
	day_start, _ := usage_parse_rfc3339_unix("2026-12-02T00:00:00Z")
	path := fmt.tprintf("%s/s.jsonl", dir)
	line :: proc(id: string) -> string {
		return fmt.tprintf(`{{"type":"assistant","timestamp":"2026-12-02T10:15:00Z","requestId":"r-%s","message":{{"id":"m-%s","model":"claude-sonnet-4-6","usage":{{"input_tokens":1000,"output_tokens":100}}}}}}` + "\n", id, id)
	}
	_ = os.write_entire_file(path, transmute([]u8)(line("1")))

	full: Usage_Today_Summary
	inc: Usage_Today_Summary
	usage_scan_today_from_home(&full, home, day_start)
	usage_scan_today_incremental(&inc, home, day_start)
	testing.expect_value(t, inc.total.turns, full.total.turns)

	// Append a new turn, a duplicate of the first, and half of a line still being written.
	{
		f, err := os.open(path, {.Write, .Append})
		testing.expect(t, err == nil)
		extra := fmt.tprintf("%s%s%s", line("2"), line("1"), `{"type":"assistant","timestamp":"2026-12-02T10:16`)
		_, _ = os.write(f, transmute([]u8)extra)
		os.close(f)
	}
	usage_scan_today_incremental(&inc, home, day_start)
	testing.expect_value(t, inc.total.turns, 2) // dedup kept across scans; partial line not counted
	off := g_usage_inc.files[path].offset

	// Unchanged file: nothing read, same totals.
	usage_scan_today_incremental(&inc, home, day_start)
	testing.expect_value(t, inc.total.turns, 2)
	testing.expect_value(t, g_usage_inc.files[path].offset, off)

	// Rewritten (shorter) file: full rescan.
	_ = os.write_entire_file(path, transmute([]u8)(line("9")))
	usage_scan_today_incremental(&inc, home, day_start)
	testing.expect_value(t, inc.total.turns, 1)
	full2: Usage_Today_Summary
	usage_scan_today_from_home(&full2, home, day_start)
	testing.expect_value(t, inc.total.turns, full2.total.turns)
	testing.expect(t, abs(inc.total.cost_usd - full2.total.cost_usd) < 1e-9)
}
