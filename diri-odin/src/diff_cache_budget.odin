package diri

// Memory budget for cached diffs nobody is looking at.
//
// diff_prefetch_tick loads three diffs (uncommitted, turn, branch) for every thread that gets
// focus, so opening Changes paints at once, and up to DIFF_CACHE_MAX results stayed in memory for
// good. A repo with big generated changes makes each one tens of MB (patch text up to 16 MB, plus
// one 48-byte Diff_Line per line, syntax spans and file contents): on the owner's machine two of
// them held 125 MB, all of the live app's "Malloc Large" (leaks --referenceTree, g_diff_cache).
//
// Results the Changes view is not showing now share DIFF_CACHE_IDLE_BUDGET; the least recently
// used go first. The shown result is never evicted while its pane is open. A diff bigger than the budget is still loaded
// and shown when Changes opens; it just isn't kept once it's off screen.

import "core:mem"
import "core:testing"

DIFF_CACHE_IDLE_BUDGET :: 24 * mem.Megabyte

// Approximate heap bytes a result holds.
diff_result_bytes :: proc(r: ^Diff_Result) -> int {
	if r == nil do return 0
	p := &r.patch
	n := len(p.text) + len(r.cwd) + len(r.tid) + len(r.label) + len(r.err) + size_of(Diff_Result)
	if p.pictures != nil do n += size_of(Diff_Picture_Range) + len(p.pictures.disk) * size_of(Changes_Version)
	n += cap(p.files) * size_of(Diff_File)
	n += cap(p.hunks) * size_of(Diff_Hunk)
	n += cap(p.lines) * size_of(Diff_Line)
	n += cap(p.toks) * size_of(Syn_Span)
	n += cap(p.words) * size_of(Diff_Range)
	n += cap(p.ctx_lines) * size_of(Diff_Ctx_Line)
	n += cap(p.ctx_texts) * size_of(string)
	for t in p.ctx_texts do n += len(t)
	return n
}

// Which of `results` (nil = empty slot) to drop so the ones not shown fit the budget: the least
// recently used first. Pure, for tests; diff_cache_trim applies it.
diff_cache_pick_evictions :: proc(results: []^Diff_Result, shown: ^Diff_Result, budget: int, out: ^[dynamic]int) {
	total := 0
	for r in results do if r != nil && r != shown do total += r.bytes
	for total > budget {
		victim := -1
		for r, i in results {
			if r == nil || r == shown do continue
			already := false
			for j in out do if j == i do already = true
			if already do continue
			if victim < 0 || r.used < results[victim].used do victim = i
		}
		if victim < 0 do break
		append(out, victim)
		total -= results[victim].bytes
	}
}

@(test)
test_diff_cache_keeps_shown_and_drops_lru_over_budget :: proc(t: ^testing.T) {
	mk :: proc(bytes: int, used: u64) -> ^Diff_Result {
		r := new(Diff_Result, context.temp_allocator)
		r.bytes, r.used = bytes, used
		return r
	}
	defer free_all(context.temp_allocator)
	MB :: mem.Megabyte
	shown := mk(60 * MB, 1) // the oldest, but on screen
	a := mk(67 * MB, 2)
	b := mk(10 * MB, 5)
	c := mk(10 * MB, 4)
	d := mk(10 * MB, 3)
	slots := []^Diff_Result{shown, nil, a, b, c, d}
	out := make([dynamic]int, context.temp_allocator)
	diff_cache_pick_evictions(slots, shown, 24 * MB, &out)
	// Off screen: 97 MB. Drop a (LRU, 67) -> 30 MB, then d (next LRU) -> 20 MB.
	testing.expect_value(t, len(out), 2)
	testing.expect_value(t, out[0], 2)
	testing.expect_value(t, out[1], 5)

	clear(&out)
	diff_cache_pick_evictions([]^Diff_Result{mk(1 * MB, 1), mk(2 * MB, 2)}, nil, 24 * MB, &out)
	testing.expect_value(t, len(out), 0)
}

@(test)
test_diff_result_bytes_counts_patch_arrays :: proc(t: ^testing.T) {
	p := diff_parse_patch(DIFF_TEST_PATCH, context.allocator)
	defer diff_patch_destroy(&p)
	r := Diff_Result{patch = p}
	n := diff_result_bytes(&r)
	testing.expect(t, n >= len(DIFF_TEST_PATCH) + len(p.lines) * size_of(Diff_Line), "text and lines counted")
}
