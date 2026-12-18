package diri

// Intra-line (word-level) change detection for paired deleted/added lines, run on the background
// queue. A line is split into words (identifier runs), whitespace runs and single punctuation
// bytes; an LCS over those tokens marks what changed on each side.

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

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

@(private = "file", thread_local)
g_dw_dp: [(DIFF_WORD_MAX_TOKENS + 1) * (DIFF_WORD_MAX_TOKENS + 1)]u16

@(private = "file")
dw_tok_eq :: #force_inline proc(x, y: string) -> bool {
	if len(x) != len(y) || x[0] != y[0] do return false
	return len(x) == 1 || x == y
}

// Appends the changed byte ranges of `a` to `out_a` and of `b` to `out_b`.
// Returns false (and appends nothing) when the lines share too little to make highlighting useful.
diff_word_ranges :: proc(a, b: string, out_a, out_b: ^[dynamic]Diff_Range) -> bool {
	if a == b do return false
	ba: [DIFF_WORD_MAX_TOKENS + 1]int = ---
	bb: [DIFF_WORD_MAX_TOKENS + 1]int = ---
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
	tok_a: [DIFF_WORD_MAX_TOKENS]string = ---
	tok_b: [DIFF_WORD_MAX_TOKENS]string = ---
	for i in 0 ..< na do tok_a[i] = a[ba[i]:ba[i + 1]]
	for j in 0 ..< nb do tok_b[j] = b[bb[j]:bb[j + 1]]

	// Trim common leading and trailing tokens before running LCS.
	min_n := min(na, nb)
	pre := 0
	for pre < min_n && dw_tok_eq(tok_a[pre], tok_b[pre]) do pre += 1
	suf := 0
	for pre + suf < min_n && dw_tok_eq(tok_a[na - 1 - suf], tok_b[nb - 1 - suf]) do suf += 1

	keep_a, keep_b: [DIFF_WORD_MAX_TOKENS]bool
	shared := 0
	for i in 0 ..< pre {
		keep_a[i], keep_b[i] = true, true
		t := tok_a[i]
		if dw_class(t[0]) != 2 do shared += len(t)
	}
	for k in 0 ..< suf {
		ia, ib := na - 1 - k, nb - 1 - k
		keep_a[ia], keep_b[ib] = true, true
		t := tok_a[ia]
		if dw_class(t[0]) != 2 do shared += len(t)
	}

	ma, mb := na - pre - suf, nb - pre - suf
	if ma > 0 && mb > 0 {
		W := mb + 1
		dp := g_dw_dp[:]
		// Zero only the boundary row (and boundary column inside the loop).
		for j in 0 ..= mb do dp[ma * W + j] = 0
		ta_slice := tok_a[pre:pre + ma]
		tb_slice := tok_b[pre:pre + mb]
		for i := ma - 1; i >= 0; i -= 1 {
			ta := ta_slice[i]
			ta_len := len(ta)
			ta_0 := ta[0]
			row := dp[i * W:]
			next_row := dp[(i + 1) * W:]
			row[mb] = 0
			for j := mb - 1; j >= 0; j -= 1 {
				tb := tb_slice[j]
				if len(tb) == ta_len && tb[0] == ta_0 && (ta_len == 1 || ta == tb) {
					row[j] = next_row[j + 1] + 1
				} else {
					down, right := next_row[j], row[j + 1]
					row[j] = down >= right ? down : right
				}
			}
		}
		i, j := 0, 0
		for i < ma && j < mb {
			ta := ta_slice[i]
			if dw_tok_eq(ta, tb_slice[j]) {
				keep_a[pre + i], keep_b[pre + j] = true, true
				if dw_class(ta[0]) != 2 do shared += len(ta)
				i += 1
				j += 1
			} else if dp[(i + 1) * W + j] >= dp[i * W + j + 1] {
				i += 1
			} else {
				j += 1
			}
		}
	}

	nonws :: proc(s: string) -> int {
		c := 0
		for k in 0 ..< len(s) do if s[k] != ' ' && s[k] != '\t' do c += 1
		return c
	}
	if shared * 4 < min(len(a), len(b)) && shared * 4 < min(nonws(a), nonws(b)) do return false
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
	emit(a, &ba, keep_a[:na], out_a)
	emit(b, &bb, keep_b[:nb], out_b)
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

	// Pure insertion & deletion in the middle (skip DP cleanly).
	clear(&ra); clear(&rb)
	a2 := "return compute_total(items, tax)"
	b2 := "return compute_total(items, discount, tax)"
	testing.expect(t, diff_word_ranges(a2, b2, &ra, &rb), "mid insertion")
	testing.expect_value(t, len(ra), 0)
	testing.expect_value(t, len(rb), 1)
	if len(rb) == 1 do testing.expect_value(t, b2[rb[0].start:rb[0].start + rb[0].len], "discount, ")

	// Multiple edits on one line with shared prefix & suffix.
	clear(&ra); clear(&rb)
	a3 := "\tdraw_rect(dl, Rect{x0, y0, w0, h0}, color_a, 4)"
	b3 := "\tdraw_rect(dl, Rect{x1, y0, w1, h0}, color_b, 4)"
	testing.expect(t, diff_word_ranges(a3, b3, &ra, &rb), "multi edits")
	testing.expect_value(t, len(ra), 3)
	testing.expect_value(t, len(rb), 3)
	if len(ra) == 3 {
		testing.expect_value(t, a3[ra[0].start:ra[0].start + ra[0].len], "x0")
		testing.expect_value(t, a3[ra[1].start:ra[1].start + ra[1].len], "w0")
		testing.expect_value(t, a3[ra[2].start:ra[2].start + ra[2].len], "color_a")
	}
	if len(rb) == 3 {
		testing.expect_value(t, b3[rb[0].start:rb[0].start + rb[0].len], "x1")
		testing.expect_value(t, b3[rb[1].start:rb[1].start + rb[1].len], "w1")
		testing.expect_value(t, b3[rb[2].start:rb[2].start + rb[2].len], "color_b")
	}

	// Identical lines return false.
	clear(&ra); clear(&rb)
	testing.expect(t, !diff_word_ranges(a3, a3, &ra, &rb))

	// Parity against reference full-table LCS across varied paired lines.
	ref_diff :: proc(a, b: string, out_a, out_b: ^[dynamic]Diff_Range) -> bool {
		if a == b do return false
		ba, bb: [DIFF_WORD_MAX_TOKENS + 1]int
		na := dw_split(a, &ba)
		nb := dw_split(b, &bb)
		if na < 0 || nb < 0 do return false
		W := nb + 1
		dp := make([]u16, (na + 1) * W + na + nb)
		defer delete(dp)
		for i := na - 1; i >= 0; i -= 1 {
			for j := nb - 1; j >= 0; j -= 1 {
				if a[ba[i]:ba[i + 1]] == b[bb[j]:bb[j + 1]] {
					dp[i * W + j] = dp[(i + 1) * W + j + 1] + 1
				} else {
					dp[i * W + j] = max(dp[(i + 1) * W + j], dp[i * W + j + 1])
				}
			}
		}
		keep_a := transmute([]bool)dp[(na + 1) * W:][:na]
		keep_b := transmute([]bool)dp[(na + 1) * W + na:][:nb]
		shared := 0
		i, j := 0, 0
		for i < na && j < nb {
			ta := a[ba[i]:ba[i + 1]]
			if ta == b[bb[j]:bb[j + 1]] {
				keep_a[i], keep_b[j] = true, true
				if dw_class(ta[0]) != 2 do shared += len(ta)
				i += 1; j += 1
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
				start := bnd[k]
				e := k
				for e + 1 < n {
					if !keep[e + 1] { e += 1 } else if e + 2 < n && !keep[e + 2] && dw_class(s[bnd[e + 1]]) == 2 { e += 2 } else { break }
				}
				dw_push(out, start, bnd[e + 1])
				k = e
			}
		}
		emit(a, &ba, keep_a, out_a)
		emit(b, &bb, keep_b, out_b)
		return true
	}

	pairs := [?][2]string{
		{"\tx := foo(bar, 1)", "\tx := foo(baz, 1)"},
		{"\tdraw_rect(dl, Rect{x0, y0, w0, h0}, color_a, 4)", "\tdraw_rect(dl, Rect{x1, y0, w1, h0}, color_b, 4)"},
		{"\tif !ok || len(items) == 0 || items[0].weight <= 0.5 do return false", "\tif !ok || len(entries) == 0 || entries[0].weight <= 0.75 do return false"},
		{"\tcanvas_draw_tile_body(dl, app, th, sm, i, fr, 1)", "\tcanvas_draw_tile_body(dl, app, th, sm, i, fr, 1, tfp, ta, keep)"},
		{"func handleRequest(ctx context.Context, req *http.Request, w http.ResponseWriter, cfg *ServerConfig) error {", "func handleRequest(ctx context.Context, req *http.Request, w http.ResponseWriter, cfg *RuntimeConfig, log *Logger) error {"},
	}
	ra_ref := make([dynamic]Diff_Range, context.temp_allocator)
	rb_ref := make([dynamic]Diff_Range, context.temp_allocator)
	for p in pairs {
		clear(&ra); clear(&rb); clear(&ra_ref); clear(&rb_ref)
		ok_opt := diff_word_ranges(p[0], p[1], &ra, &rb)
		ok_ref := ref_diff(p[0], p[1], &ra_ref, &rb_ref)
		testing.expect_value(t, ok_opt, ok_ref)
		testing.expect_value(t, len(ra), len(ra_ref))
		testing.expect_value(t, len(rb), len(rb_ref))
		for k in 0 ..< min(len(ra), len(ra_ref)) do testing.expect_value(t, ra[k], ra_ref[k])
		for k in 0 ..< min(len(rb), len(rb_ref)) do testing.expect_value(t, rb[k], rb_ref[k])
	}

	if _, bench := os.lookup_env("DIRI_MICROBENCH", context.temp_allocator); bench {
		ITERS :: 2000
		t0 := time.tick_now()
		for _ in 0 ..< ITERS {
			for p in pairs {
				clear(&ra_ref); clear(&rb_ref)
				_ = ref_diff(p[0], p[1], &ra_ref, &rb_ref)
			}
		}
		ref_ms := time.duration_milliseconds(time.tick_since(t0))
		t1 := time.tick_now()
		for _ in 0 ..< ITERS {
			for p in pairs {
				clear(&ra); clear(&rb)
				_ = diff_word_ranges(p[0], p[1], &ra, &rb)
			}
		}
		opt_ms := time.duration_milliseconds(time.tick_since(t1))
		fmt.eprintfln("MICROBENCH diff_word_ranges (%d pairs): baseline=%.2f ms, optimized=%.2f ms (%.1fx speedup)", ITERS * len(pairs), ref_ms, opt_ms, ref_ms / max(opt_ms, 0.001))
	}
}
