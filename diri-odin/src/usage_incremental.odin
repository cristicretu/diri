package diri

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// ── Incremental usage scan ───────────────────────────────────────────────────
// The sidebar's "Today $" line rescans every 60 s. Reading every in-window transcript each time
// cost 3.4-3.9 s of CPU per scan on a real home (661 Claude files, 3.8 GB in 30 days): about 6 % of
// a core forever, plus the disk traffic. JSONL transcripts are append-only, so the scan now keeps
// its totals and the dedup set between runs and reads only the bytes appended since the last one.
//
// A new day moves the 30 days along (usage_inc_roll) and a new price list only matters when it changes
// a price already used, so neither reads anything again. Between runs of the app the state is kept on
// disk (usage_checkpoint.odin).
// Reset to a full rescan when: a used price changed (costs are priced while parsing), the day moved by
// other than whole days, HOME changed, or any file was rewritten.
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
	mtime:           i64,
}

Usage_Inc_State :: struct {
	valid:        bool,
	needs_reset:  bool,
	home:         string,
	day_start:    i64,
	prices_count: int,
	prices_mtime: i64,
	prices_used:  map[string]u64, // model as the transcripts name it -> usage_inc_rate_hash of its price
	max_ts:       i64,  // latest turn counted: after the new midnight it can't be moved along
	models_full:  bool, // a model was left out of acc.models: which one depends on the whole window
	split_days:   map[i32]struct{}, // days with a turn that has a copy on a later day, as Usage_Seen counts them
	unsaved:      i64,  // bytes read since the checkpoint on disk (usage_checkpoint.odin)
	acc:          Usage_Today_Summary, // JSONL providers only
	seen:         Usage_Seen,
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
	for k in inc.prices_used do delete(k, runtime.heap_allocator())
	delete(inc.prices_used)
	delete(inc.split_days)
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
	e.mtime = time.to_unix_seconds(fi.modification_time)
	if size == e.offset do return USAGE_INC_UNCHANGED
	if e.offset > 0 {
		if _, err := os.seek(f, e.offset, .Start); err != nil do return USAGE_INC_UNCHANGED
	}
	return e
}

// Records where the scan stopped in `f`: the offset and the hash of the bytes before it.
usage_inc_file_end :: proc(e: ^Usage_Inc_File, f: ^os.File, offset: i64) {
	if g_usage_inc_active != nil do g_usage_inc_active.unsaved += offset - e.offset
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
usage_inc_size_unchanged :: proc(path: string, size: i64, inode: u128, mtime: i64) -> bool {
	inc := g_usage_inc_active
	if inc == nil do return false
	e, ok := inc.files[path]
	return ok && e.offset == size && size > 0 && (inode == 0 || inode == e.inode) && mtime == e.mtime
}

USAGE_INC_UNPRICED :: u64(1)

usage_inc_rate_hash :: proc(r: Usage_Rate, priced: bool) -> u64 {
	r := r
	return priced ? hash.fnv64a(mem.ptr_to_bytes(&r)) : USAGE_INC_UNPRICED
}

// Every price a kept total was made with.
usage_inc_note_price :: proc(model: string, r: Usage_Rate, priced: bool) {
	inc := g_usage_inc_active
	if inc == nil || model in inc.prices_used do return
	inc.prices_used[strings.clone(model, runtime.heap_allocator())] = usage_inc_rate_hash(r, priced)
}

// Whether the active price list gives every model counted so far the price it was counted at.
usage_inc_prices_hold :: proc(inc: ^Usage_Inc_State) -> bool {
	for model, h in inc.prices_used {
		if usage_inc_rate_hash(usage_price_lookup(g_usage_price_active, model)) != h do return false
	}
	return true
}

// Moves the kept totals along to a later day, as a full scan of that day's window would count them.
// False when they can't be: the caller scans everything again.
usage_inc_roll :: proc(inc: ^Usage_Inc_State, day_start: i64) -> bool {
	moved := day_start - inc.day_start
	n := int(moved / 86400)
	if moved <= 0 || moved % 86400 != 0 || n >= USAGE_HISTORY_DAYS do return false // a clock change moves midnight too
	if inc.models_full || inc.max_ts >= day_start do return false
	win_start := day_start - i64(USAGE_HISTORY_DAYS - 1) * 86400
	first_day := i32(win_start / 86400)
	for d in inc.split_days do if d < first_day do return false // a later copy counts now
	shift :: proc(a: ^[USAGE_HISTORY_DAYS]$T, n: int) {
		copy(a[:], a[n:])
		mem.zero_slice(a[USAGE_HISTORY_DAYS - n:])
	}
	acc := &inc.acc
	shift(&acc.days, n)
	for &d, i in acc.days do d.day_unix = win_start + i64(i) * 86400
	kept := 0
	for i in 0 ..< acc.model_count {
		m := &acc.models[i]
		shift(&m.days_cost, n)
		shift(&m.days_billed, n)
		shift(&m.days_estimated, n)
		shift(&m.days_toks, n)
		shift(&m.days_turns, n)
		shift(&m.days_unpriced_toks, n)
		used := false
		for t in m.days_turns do if t != 0 do used = true
		if !used do continue // last used before the window
		if kept != i do acc.models[kept] = m^
		kept += 1
	}
	for i in kept ..< acc.model_count do acc.models[i] = {}
	acc.model_count = kept
	acc.by_provider, acc.today_hours, acc.total = {}, {}, {}
	acc.day_start_unix = day_start
	inc.day_start = day_start
	inc.unsaved = max(inc.unsaved, USAGE_CP_EVERY) // so a restart doesn't move it along again
	gone := make([dynamic]u64, context.temp_allocator)
	for id, d in inc.seen do if d < first_day do append(&gone, id)
	for id in gone do delete_key(&inc.seen, id)
	old := make([dynamic]string, context.temp_allocator)
	for path, e in inc.files do if e.mtime < win_start do append(&old, path)
	for path in old {
		key, _ := delete_key(&inc.files, path)
		delete(key, runtime.heap_allocator())
	}
	return true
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
	inc := &g_usage_inc
	path := usage_cp_path(home)
	if !inc.valid do _ = usage_cp_load(inc, path, home, day_start_unix)
	usage_scan_incremental_with(inc, s, home, day_start_unix)
	if inc.unsaved >= USAGE_CP_EVERY do usage_cp_save(inc, path)
}

usage_scan_incremental_with :: proc(inc: ^Usage_Inc_State, s: ^Usage_Today_Summary, home: string, day_start_unix: i64) {
	prices_count, prices_mtime := 0, i64(0)
	if g_usage_price_active != nil {
		prices_count = g_usage_price_active.count
		prices_mtime = g_usage_price_active.source_mtime
	}
	for attempt in 0 ..< 2 {
		keep := inc.valid && !inc.needs_reset && inc.home == home
		if keep && (inc.prices_count != prices_count || inc.prices_mtime != prices_mtime) {
			keep = usage_inc_prices_hold(inc)
			inc.prices_count, inc.prices_mtime = prices_count, prices_mtime
		}
		if keep && inc.day_start != day_start_unix do keep = usage_inc_roll(inc, day_start_unix)
		if !keep {
			usage_inc_reset(inc)
			inc.valid = true
			inc.home = fmt.aprint(home, allocator = runtime.heap_allocator())
			inc.day_start = day_start_unix
			inc.prices_count = prices_count
			inc.prices_mtime = prices_mtime
			inc.seen = make(Usage_Seen, 1024, runtime.heap_allocator())
			inc.files = make(map[string]Usage_Inc_File, 256, runtime.heap_allocator())
			inc.prices_used = make(map[string]u64, 16, runtime.heap_allocator())
			inc.split_days = make(map[i32]struct{}, 16, runtime.heap_allocator())
			inc.unsaved = USAGE_CP_EVERY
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
		seen := make(Usage_Seen, 16, context.temp_allocator)
		budget := 160
		usage_scan_tree(fmt.tprintf("%s/.gemini/tmp", home), ".json", 0, win_start, .Gemini, &seen, &s.by_provider[.Gemini], s, &budget, &s.files_skipped[.Gemini])
		budget = 200
		usage_scan_tree(fmt.tprintf("%s/.local/share/opencode/storage/message", home), ".json", 0, win_start, .OpenCode, &seen, &s.by_provider[.OpenCode], s, &budget, &s.files_skipped[.OpenCode])
		usage_scan_grok_sessions(home, win_start, &seen, &s.by_provider[.Grok], s, &s.files_skipped[.Grok])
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
