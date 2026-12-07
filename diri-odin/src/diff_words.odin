package diri

// Intra-line (word-level) change detection for paired deleted/added lines, run on the background
// queue. A line is split into words (identifier runs), whitespace runs and single punctuation
// bytes; an LCS over those tokens marks what changed on each side.

import "core:testing"

Diff_Range :: struct {
	start: u32,
	len:   u32,
}

DIFF_WORD_MAX_TOKENS :: 240

@(private = "file")
dw_class :: proc(c: u8) -> int {
	if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c >= 0x80 do return 1
	if c == ' ' || c == '\t' do return 2
	return 0
}

// Token boundaries: tok i spans [bounds[i], bounds[i+1]).
@(private = "file")
dw_split :: proc(s: string, bounds: ^[DIFF_WORD_MAX_TOKENS + 1]int) -> int {
	n := 0
	i := 0
	for i < len(s) && n < DIFF_WORD_MAX_TOKENS {
		bounds[n] = i
		k := dw_class(s[i])
		j := i + 1
		if k != 0 {
			for j < len(s) && dw_class(s[j]) == k do j += 1
		}
		i = j
		n += 1
	}
	if i < len(s) do return -1 // too many tokens
	bounds[n] = len(s)
	return n
}

@(private = "file")
dw_push :: proc(out: ^[dynamic]Diff_Range, start, end: int) {
	if end <= start do return
	if n := len(out); n > 0 {
		last := &out[n - 1]
		if int(last.start + last.len) == start {
			last.len += u32(end - start)
			return
		}
	}
	append(out, Diff_Range{u32(start), u32(end - start)})
}

// Appends the changed byte ranges of `a` to `out_a` and of `b` to `out_b`.
// Returns false (and appends nothing) when the lines share too little to make highlighting useful.
diff_word_ranges :: proc(a, b: string, out_a, out_b: ^[dynamic]Diff_Range) -> bool {
	if a == b do return false
	ba, bb: [DIFF_WORD_MAX_TOKENS + 1]int
	na := dw_split(a, &ba)
	nb := dw_split(b, &bb)
	if na < 0 || nb < 0 {
		// Very long lines: common prefix / suffix only.
		p := 0
		for p < len(a) && p < len(b) && a[p] == b[p] do p += 1
		s := 0
		for s < len(a) - p && s < len(b) - p && a[len(a) - 1 - s] == b[len(b) - 1 - s] do s += 1
		if p + s < (min(len(a), len(b)) / 4) do return false
		dw_push(out_a, p, len(a) - s)
		dw_push(out_b, p, len(b) - s)
		return true
	}
	// LCS table (na+1) x (nb+1) of u8 lengths would overflow; use u16.
	W := nb + 1
	dp := make([]u16, (na + 1) * W + na + nb) // heap: one call per line pair, freed here
	defer delete(dp)
	tok :: proc(s: string, bnd: ^[DIFF_WORD_MAX_TOKENS + 1]int, i: int) -> string {
		return s[bnd[i]:bnd[i + 1]]
	}
	for i := na - 1; i >= 0; i -= 1 {
		for j := nb - 1; j >= 0; j -= 1 {
			if tok(a, &ba, i) == tok(b, &bb, j) {
				dp[i * W + j] = dp[(i + 1) * W + j + 1] + 1
			} else {
				dp[i * W + j] = max(dp[(i + 1) * W + j], dp[i * W + j + 1])
			}
		}
	}
	// Walk: mark unmatched tokens; measure the shared non-whitespace bytes.
	keep_a := transmute([]bool)dp[(na + 1) * W:][:na]
	keep_b := transmute([]bool)dp[(na + 1) * W + na:][:nb]
	shared := 0
	i, j := 0, 0
	for i < na && j < nb {
		if tok(a, &ba, i) == tok(b, &bb, j) {
			keep_a[i], keep_b[j] = true, true
			t := tok(a, &ba, i)
			if dw_class(t[0]) != 2 do shared += len(t)
			i += 1
			j += 1
		} else if dp[(i + 1) * W + j] >= dp[i * W + j + 1] {
			i += 1
		} else {
			j += 1
		}
	}
	nonws :: proc(s: string) -> int {
		c := 0
		for k in 0 ..< len(s) do if s[k] != ' ' && s[k] != '\t' do c += 1
		return c
	}
	if shared * 4 < min(nonws(a), nonws(b)) do return false
	emit :: proc(s: string, bnd: ^[DIFF_WORD_MAX_TOKENS + 1]int, keep: []bool, out: ^[dynamic]Diff_Range) {
		n := len(keep)
		for k := 0; k < n; k += 1 {
			if keep[k] do continue
			// A whitespace token kept between two changed tokens joins them.
			start := bnd[k]
			e := k
			for e + 1 < n {
				if !keep[e + 1] {
					e += 1
				} else if e + 2 < n && !keep[e + 2] && dw_class(s[bnd[e + 1]]) == 2 {
					e += 2
				} else {
					break
				}
			}
			dw_push(out, start, bnd[e + 1])
			k = e
		}
	}
	emit(a, &ba, keep_a, out_a)
	emit(b, &bb, keep_b, out_b)
	return true
}

@(test)
test_diff_word_ranges :: proc(t: ^testing.T) {
	ra := make([dynamic]Diff_Range, context.temp_allocator)
	rb := make([dynamic]Diff_Range, context.temp_allocator)
	a := "	x := foo(bar, 1)"
	b := "	x := foo(baz, 1)"
	ok := diff_word_ranges(a, b, &ra, &rb)
	testing.expect(t, ok, "similar lines highlight")
	testing.expect_value(t, len(ra), 1)
	testing.expect_value(t, len(rb), 1)
	if len(ra) == 1 do testing.expect_value(t, a[ra[0].start:ra[0].start + ra[0].len], "bar")
	if len(rb) == 1 do testing.expect_value(t, b[rb[0].start:rb[0].start + rb[0].len], "baz")

	clear(&ra)
	clear(&rb)
	testing.expect(t, !diff_word_ranges("completely different", "nothing alike here at all", &ra, &rb), "rewrites are not highlighted")
	testing.expect_value(t, len(ra), 0)
}
