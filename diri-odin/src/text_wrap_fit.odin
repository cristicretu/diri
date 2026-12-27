package diri

import "base:intrinsics"
import "base:runtime"
import "core:c/libc"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"

// Finding where a line breaks without shaping the rest of the text.
//
// Wrapping used to measure everything left in the paragraph for every line (and about twelve
// prefixes of it in a binary search). Strings over 128 bytes are not in the platform's shape cache,
// so a 4,000-character draft in the message box cost 96 ms on every frame it was on screen. Here a
// guess starts at the length of a usual line and follows the widths it measures, so no string much
// longer than one line is ever shaped.

@(private = "file")
rune_floor :: proc(s: string, at: int) -> int {
	i := clamp(at, 0, len(s))
	for i > 0 && i < len(s) && (s[i] & 0xC0) == 0x80 do i -= 1
	return i
}

@(private = "file")
rune_after :: proc(s: string, at: int) -> int {
	if at >= len(s) do return len(s)
	_, n := utf8.decode_rune_in_string(s[at:])
	return min(len(s), at + max(1, n))
}

// Longest prefix of `s`, cut between runes, no wider than max_w. 0 when not even one rune fits.
// Deterministic for the same text: a frame that asks again only hits the shape cache.
text_fit_prefix :: proc(s: string, max_w, size_pt: f32, style: Font_Style) -> (end: int, width: f32) {
	if len(s) == 0 || max_w <= 0 do return 0, 0
	lo, hi := 0, len(s) + 1 // lo fits, hi does not (len + 1: nothing known to be too long yet)
	lo_w: f32 = 0
	per: f32 = size_pt * 0.5 // width of a byte, learnt below
	for step := 0; lo + 1 < hi; step += 1 {
		at: int
		if hi > len(s) {
			at = lo + max(8, int((max_w - lo_w) / per * 1.04) + 1)
		} else if step % 3 == 2 {
			at = (lo + hi) / 2 // the widths are uneven (tabs, wide runes): halve now and then
		} else {
			at = lo + int((max_w - lo_w) / per)
		}
		at = rune_floor(s, clamp(at, lo + 1, min(hi - 1, len(s))))
		if at <= lo {
			at = rune_after(s, lo)
			if at >= hi do break
		}
		w := measure_text(s[:at], size_pt, style)
		if w <= max_w {
			lo, lo_w = at, w
			if lo == len(s) do break
		} else {
			hi = at
		}
		per = max(0.5, w / f32(at))
	}
	return lo, lo_w
}

// ── The message box ──────────────────────────────────────────────────────────

// Single-pass / cached analysis of the active composer text so composer_desired_height,
// draw_ff_multiline_input, mention_tokens, goal_beam_frame and composer_inline_sync do NOT each
// re-scan or hash 60 KB on every frame. Uses libc memcmp (~1 us for 60 KB, ~40x faster than
// pure-Odin XXH3_64) and incremental pure-append detection so typing at the end of a 60 KB draft
// only scans the newly appended bytes.
Composer_Text_Analysis :: struct {
	text:           [dynamic]u8,
	text_gen:       u64, // monotonic: bumps only when the composer's bytes actually change
	hash:           u64, // lazy: computed only if a caller needs mention_tokens_cached
	len:            int,
	frame_gen:      u64,
	same_prefix:    int, // valid when text_gen == last_edit_gen: common prefix with previous text
	was_append:     bool,
	has_at_or_hash: bool,
	has_inline_tok: bool,
	has_goal:       bool,
	valid:          bool,
}

@(private = "file")
g_comp_txt: Composer_Text_Analysis
@(private = "file")
g_comp_frame_gen: u64 = 1
@(private = "file")
g_comp_in_frame: bool

composer_text_frame_begin :: proc() {
	g_comp_frame_gen += 1
	g_comp_in_frame = true
}

composer_text_frame_end :: proc() {
	g_comp_in_frame = false
}

composer_text_frame_invalidate :: proc() {
	g_comp_frame_gen += 1
}

bytes_equal_fast :: #force_inline proc(a, b: string) -> bool {
	if len(a) != len(b) do return false
	if len(a) == 0 || raw_data(a) == raw_data(b) do return true
	return libc.memcmp(raw_data(a), raw_data(b), uint(len(a))) == 0
}

composer_text_analysis_for_field :: proc(f: ^Text_Field, s: string) -> ^Composer_Text_Analysis {
	if f == nil || f != &g_app.composer_field || !wrap_on_main_thread() do return nil
	if len(s) != f.len do return nil
	if len(s) > 0 && raw_data(s) != raw_data(field_bytes(f)) do return nil
	return composer_text_analysis_update(&g_comp_txt, s)
}

@(private = "file")
composer_text_analysis_update :: proc(ca: ^Composer_Text_Analysis, s: string) -> ^Composer_Text_Analysis {
	if g_comp_in_frame && ca.valid && ca.frame_gen == g_comp_frame_gen && ca.len == len(s) {
		return ca
	}
	if ca.valid && bytes_equal_fast(string(ca.text[:]), s) {
		ca.frame_gen = g_comp_frame_gen
		return ca
	}
	if ca.text == nil {
		ca.text.allocator = runtime.heap_allocator()
	}
	old_len := len(ca.text)
	pure_append := ca.valid && len(s) > old_len && old_len > 0 && bytes_equal_fast(string(ca.text[:]), s[:old_len])
	ca.text_gen += 1
	ca.hash = 0
	ca.len = len(s)
	ca.frame_gen = g_comp_frame_gen
	if pure_append {
		added := s[old_len:]
		append(&ca.text, added)
		ca.same_prefix = old_len
		ca.was_append = true
		if !ca.has_at_or_hash {
			ca.has_at_or_hash = strings.index_byte(added, '@') >= 0 || strings.index_byte(added, '#') >= 0
		}
		if !ca.has_inline_tok {
			ca.has_inline_tok = inline_has_tok(s[max(0, old_len - 3):])
		}
		if ca.has_goal {
			// Appending a non-whitespace char directly after a trailing "/goal" can turn it into "/goals".
			if old_len >= len(GOAL_BEAM_WORD) && s[old_len - len(GOAL_BEAM_WORD):old_len] == GOAL_BEAM_WORD {
				ca.has_goal = goal_beam_has_goal(s)
			}
		} else {
			ca.has_goal = goal_beam_find(s, max(0, old_len - len(GOAL_BEAM_WORD))) >= 0
		}
	} else {
		clear(&ca.text)
		append(&ca.text, s)
		ca.same_prefix = 0
		ca.was_append = false
		has_at := strings.index_byte(s, '@') >= 0
		ca.has_at_or_hash = has_at || strings.index_byte(s, '#') >= 0
		ca.has_inline_tok = inline_has_tok(s)
		ca.has_goal = goal_beam_has_goal(s)
	}
	ca.valid = true
	return ca
}

// Fast u64-chunk common prefix / suffix length (8x faster than byte-by-byte on 60 KB drafts).
@(private = "file")
common_prefix_len :: proc(a, b: string) -> int {
	lim := min(len(a), len(b))
	i := 0
	pa := raw_data(a)
	pb := raw_data(b)
	for i + 8 <= lim {
		va := intrinsics.unaligned_load((^u64)(uintptr(pa) + uintptr(i)))
		vb := intrinsics.unaligned_load((^u64)(uintptr(pb) + uintptr(i)))
		if va != vb do break
		i += 8
	}
	for i < lim && a[i] == b[i] do i += 1
	return i
}

@(private = "file")
common_suffix_len :: proc(a, b: string, max_tail: int) -> int {
	t := 0
	la, lb := len(a), len(b)
	pa := raw_data(a)
	pb := raw_data(b)
	for t + 8 <= max_tail {
		va := intrinsics.unaligned_load((^u64)(uintptr(pa) + uintptr(la - t - 8)))
		vb := intrinsics.unaligned_load((^u64)(uintptr(pb) + uintptr(lb - t - 8)))
		if va != vb do break
		t += 8
	}
	for t < max_tail && a[la - 1 - t] == b[lb - 1 - t] do t += 1
	return t
}

// Binary search for the count `n` of leading lines whose following line ends strictly before `same`.
@(private = "file")
reuse_prefix_lines :: proc(lines: []Composer_Wrapped_Line, same: int) -> int {
	if len(lines) <= 1 do return 0
	lo, hi := 0, len(lines) - 1
	for lo < hi {
		mid := (lo + hi) / 2
		if lines[mid + 1].end < same {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// Wraps for the message box are asked for three times a frame, at two widths, whether or not the
// text changed. Keeps the last few, checked by O(1) text_gen for the active composer or libc
// memcmp for other fields. Main thread only.
COMPOSER_WRAP_KEPT :: 6

@(private = "file")
Composer_Wrap_Kept :: struct {
	text:     [dynamic]u8,
	lines:    [dynamic]Composer_Wrapped_Line,
	text_gen: u64, // matches g_comp_txt.text_gen when built from the active composer
	max_w:    f32,
	pt:       f32,
	used:     u64,
}

@(private = "file")
g_kept: [COMPOSER_WRAP_KEPT]Composer_Wrap_Kept
@(private = "file")
g_kept_clock: u64
@(private = "file")
g_kept_font: u32

// Lines broken for another font are no use, not even as a start.
@(private = "file")
composer_wrap_kept_fresh :: proc() {
	gen := font_style_gen(.Regular)
	if g_kept_font == gen do return
	g_kept_font = gen
	for &k in g_kept do k.used = 0
}

composer_wrap_kept_slice :: proc(txt: string, max_w, pt: f32, known_gen: u64 = 0) -> ([]Composer_Wrapped_Line, bool) {
	composer_wrap_kept_fresh()
	if known_gen != 0 {
		for &k in g_kept {
			if k.used == 0 || k.max_w != max_w || k.pt != pt || k.text_gen != known_gen || len(k.text) != len(txt) do continue
			g_kept_clock += 1
			k.used = g_kept_clock
			return k.lines[:], true
		}
	}
	for &k in g_kept {
		if k.used == 0 || k.max_w != max_w || k.pt != pt || !bytes_equal_fast(string(k.text[:]), txt) do continue
		g_kept_clock += 1
		k.used = g_kept_clock
		if known_gen != 0 do k.text_gen = known_gen
		return k.lines[:], true
	}
	return nil, false
}

composer_wrap_kept_get :: proc(txt: string, max_w, pt: f32, out: ^[dynamic]Composer_Wrapped_Line) -> bool {
	if sl, ok := composer_wrap_kept_slice(txt, max_w, pt); ok {
		append(out, ..sl)
		return true
	}
	return false
}

// Borrowed-slice wrap with in-place append reuse: typing at the end of a 60 KB draft appends 1
// byte to the cached text, truncates only the last 1-2 lines, and returns a borrowed slice with
// zero 60 KB copies and zero 1,000-line copies.
composer_wrap_lines_slice :: proc(txt: string, max_w, pt: f32, scratch: ^[dynamic]Composer_Wrapped_Line, known_gen: u64 = 0, append_hint: int = -1) -> []Composer_Wrapped_Line {
	if len(txt) == 0 {
		clear(scratch)
		append(scratch, Composer_Wrapped_Line{0, 0})
		return scratch[:]
	}
	avail := max(40.0, max_w)
	if !wrap_on_main_thread() {
		clear(scratch)
		composer_wrap_fresh(txt, avail, pt, scratch, nil)
		return scratch[:]
	}
	return composer_wrap_lines_slice_cached(txt, avail, pt, scratch, known_gen, append_hint)
}

@(private = "file")
composer_wrap_lines_slice_cached :: proc(txt: string, avail, pt: f32, scratch: ^[dynamic]Composer_Wrapped_Line, known_gen: u64 = 0, append_hint: int = -1) -> []Composer_Wrapped_Line {
	if sl, ok := composer_wrap_kept_slice(txt, avail, pt, known_gen); ok {
		return sl
	}
	old_slot: ^Composer_Wrap_Kept
	for &k in g_kept {
		if k.used == 0 || k.max_w != avail || k.pt != pt do continue
		if old_slot == nil || k.used > old_slot.used do old_slot = &k
	}
	if old_slot != nil {
		old := string(old_slot.text[:])
		same: int
		if append_hint > 0 && append_hint == len(old) && known_gen != 0 && old_slot.text_gen + 1 == known_gen {
			same = append_hint
		} else {
			same = common_prefix_len(old, txt)
		}
		// Fast path: pure append at end of cached text — update slot strictly in place!
		if same == len(old) && len(txt) > len(old) {
			n := reuse_prefix_lines(old_slot.lines[:], same)
			from := n > 0 ? old_slot.lines[n].start : 0
			resize(&old_slot.lines, n)
			append(&old_slot.text, txt[same:])
			r := Composer_Wrap_Reuse{from = from, tail_from = len(txt) + 1}
			composer_wrap_fresh(txt, avail, pt, &old_slot.lines, &r)
			g_kept_clock += 1
			old_slot.text_gen = known_gen
			old_slot.used = g_kept_clock
			return old_slot.lines[:]
		}
		// General edit: reuse prefix + suffix lines into scratch, then update old_slot in place
		// (only copying the changed text suffix after `same`).
		lim := min(len(old), len(txt))
		tail := common_suffix_len(old, txt, lim - same)
		n := reuse_prefix_lines(old_slot.lines[:], same)
		clear(scratch)
		append(scratch, ..old_slot.lines[:n])
		r := Composer_Wrap_Reuse{
			old       = old_slot,
			from      = n > 0 ? old_slot.lines[n].start : 0,
			tail_from = len(txt) - tail,
			shift     = len(txt) - len(old),
			at        = n,
		}
		composer_wrap_fresh(txt, avail, pt, scratch, &r)
		resize(&old_slot.text, same)
		append(&old_slot.text, txt[same:])
		clear(&old_slot.lines)
		append(&old_slot.lines, ..scratch[:])
		g_kept_clock += 1
		old_slot.text_gen = known_gen
		old_slot.used = g_kept_clock
		return old_slot.lines[:]
	}
	// First wrap at this (avail, pt): fill LRU slot directly.
	slot := &g_kept[0]
	for &k in g_kept do if k.used < slot.used do slot = &k
	if slot.text == nil {
		slot.text.allocator = runtime.heap_allocator()
		slot.lines.allocator = runtime.heap_allocator()
	}
	clear(&slot.text)
	clear(&slot.lines)
	append(&slot.text, txt)
	composer_wrap_fresh(txt, avail, pt, &slot.lines, nil)
	g_kept_clock += 1
	slot.text_gen = known_gen
	slot.max_w, slot.pt, slot.used = avail, pt, g_kept_clock
	return slot.lines[:]
}

// The lines of the last wrap at this width that a change left alone: typing in a long draft then
// wraps one or two lines, not all of them. `head` lines are added to out; the caller goes on at
// `from`, and once a line starts at or after `tail_from` where the old text had a line start too
// (old offset = new offset - shift), the old lines are good to the end.
Composer_Wrap_Reuse :: struct {
	old:       ^Composer_Wrap_Kept,
	from:      int,
	tail_from: int,
	shift:     int,
	at:        int, // search cursor in old.lines
}

composer_wrap_reuse_begin :: proc(txt: string, max_w, pt: f32, out: ^[dynamic]Composer_Wrapped_Line) -> (r: Composer_Wrap_Reuse) {
	r.tail_from = len(txt) + 1
	composer_wrap_kept_fresh()
	for &k in g_kept {
		if k.used == 0 || k.max_w != max_w || k.pt != pt do continue
		if r.old == nil || k.used > r.old.used do r.old = &k
	}
	if r.old == nil do return
	old := string(r.old.text[:])
	lim := min(len(old), len(txt))
	same := common_prefix_len(old, txt)
	tail := common_suffix_len(old, txt, lim - same)
	r.shift = len(txt) - len(old)
	r.tail_from = len(txt) - tail
	// A line's end depends on the text up to the first word that did not fit, which is in the line
	// after it: keep a line only when that whole next line is unchanged.
	lines := r.old.lines[:]
	n := reuse_prefix_lines(lines, same)
	append(out, ..lines[:n])
	if n > 0 do r.from = lines[n].start
	r.at = n
	return
}

// The old lines from `pos` on, if the old text broke there too. True: the wrap is complete.
composer_wrap_reuse_tail :: proc(r: ^Composer_Wrap_Reuse, pos: int, out: ^[dynamic]Composer_Wrapped_Line) -> bool {
	if r.old == nil || pos < r.tail_from do return false
	lines := r.old.lines[:]
	for r.at < len(lines) && lines[r.at].start + r.shift < pos do r.at += 1
	if r.at >= len(lines) || lines[r.at].start + r.shift != pos do return false
	for l in lines[r.at:] do append(out, Composer_Wrapped_Line{l.start + r.shift, l.end + r.shift})
	return true
}

composer_wrap_kept_put :: proc(txt: string, max_w, pt: f32, lines: []Composer_Wrapped_Line) {
	composer_wrap_kept_fresh()
	slot: ^Composer_Wrap_Kept
	for &k in g_kept {
		if k.used != 0 && k.max_w == max_w && k.pt == pt {
			slot = &k
			break
		}
	}
	if slot == nil {
		slot = &g_kept[0]
		for &k in g_kept do if k.used < slot.used do slot = &k
	}
	if slot.text == nil {
		slot.text.allocator = runtime.heap_allocator()
		slot.lines.allocator = runtime.heap_allocator()
	}
	clear(&slot.text)
	clear(&slot.lines)
	append(&slot.text, txt)
	append(&slot.lines, ..lines)
	g_kept_clock += 1
	slot.text_gen = 0
	slot.max_w, slot.pt, slot.used = max_w, pt, g_kept_clock
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
SAMPLES := [?]string {
	"please look at the failing invoice tests, find out why the ledger total is off by one cent and fix it without touching the public api; then write down what you changed and why",
	"https://example.com/a/very/long/path/without/any/space/that/has/to/be/cut/somewhere/in/the/middle?query=value&other=12345678901234567890#fragment",
	"short",
	"日本語のテキストはスペースがないので文字ごとに折り返す必要があります。長い段落でも正しく動作することを確認します。",
	"iiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiii WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW iiiiiiiiiii",
	"emoji 👩‍👩‍👧‍👦 family 🇷🇴 flag and ünïcödé létters mixed in with plain words so the cut can land inside a cluster",
}

@(test)
test_text_fit_prefix_is_the_longest_that_fits :: proc(t: ^testing.T) {
	for s in SAMPLES {
		for w in ([]f32{12, 60, 220, 331.5, 700}) {
			end, width := text_fit_prefix(s, w, 15, .Regular)
			testing.expect(t, end == len(s) || (s[end] & 0xC0) != 0x80, "cut between runes")
			testing.expect(t, width <= w, "fits")
			if end < len(s) {
				next := rune_after(s, end)
				testing.expectf(t, measure_text(s[:next], 15, .Regular) > w, "one more rune of %q would fit in %v after %d", s, w, end)
			}
		}
	}
}

@(test)
test_composer_wrap_kept_follows_the_text :: proc(t: ^testing.T) {
	a, b, c: [dynamic]Composer_Wrapped_Line
	defer { delete(a); delete(b); delete(c) }
	composer_wrap_lines(SAMPLES[0], 220, 15, &a)
	composer_wrap_lines(SAMPLES[0], 220, 15, &b)
	testing.expect(t, len(a) > 3 && len(a) == len(b), "same wrap twice")
	for l, i in a do testing.expect_value(t, b[i], l)
	// Nothing is lost between lines but the space a line broke at.
	for i in 1 ..< len(a) do testing.expect(t, a[i].start - a[i - 1].end <= 1 && a[i].start >= a[i - 1].end, "lines follow each other")
	composer_wrap_lines(SAMPLES[0], 500, 15, &c)
	testing.expect(t, len(c) < len(a), "wider box, fewer lines")
}

// Every edit gives the lines a fresh wrap gives. Calls the reuse directly: the cache itself only
// works on the main thread.
@(test)
test_composer_wrap_after_an_edit_matches_a_fresh_wrap :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_kept is shared
	defer sync.mutex_unlock(&g_dterm_test_mu)
	base: strings.Builder
	defer strings.builder_destroy(&base)
	for i in 0 ..< 3 do for s in SAMPLES {
		strings.write_string(&base, s)
		strings.write_string(&base, i == 1 ? "\n\n" : " ")
	}
	old := strings.to_string(base)
	fresh, reused: [dynamic]Composer_Wrapped_Line
	defer { delete(fresh); delete(reused) }
	edits := [?]string{"x", "", " ", "\n", "a longer insertion with words ", "日本"}
	seed: u32 = 7
	for round in 0 ..< 150 {
		seed = seed * 1103515245 + 12345
		at := rune_floor(old, int(seed >> 8) % (len(old) + 1))
		seed = seed * 1103515245 + 12345
		cut := rune_floor(old, min(len(old), at + int(seed >> 8) % 9))
		if cut < at do cut = at
		txt := strings.concatenate({old[:at], edits[round % len(edits)], old[cut:]}, context.temp_allocator)
		clear(&fresh)
		clear(&reused)
		composer_wrap_fresh(old, 260, 15, &fresh, nil)
		composer_wrap_kept_put(old, 260, 15, fresh[:])
		clear(&fresh)
		composer_wrap_fresh(txt, 260, 15, &fresh, nil)
		r := composer_wrap_reuse_begin(txt, 260, 15, &reused)
		composer_wrap_fresh(txt, 260, 15, &reused, &r)
		if !testing.expectf(t, len(fresh) == len(reused), "round %d at %d: %d lines, want %d", round, at, len(reused), len(fresh)) do return
		for l, i in fresh do if !testing.expectf(t, reused[i] == l, "round %d line %d: %v want %v", round, i, reused[i], l) do return
	}
	for &k in g_kept { delete(k.text); delete(k.lines); k = {} }
}

@(test)
test_composer_wrap_cache_and_analysis_invalidation :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	for &k in g_kept { delete(k.text); delete(k.lines); k = {} }
	defer for &k in g_kept { delete(k.text); delete(k.lines); k = {} }

	// 1. Fast u64 common_prefix_len & common_suffix_len across aligned/unaligned boundaries.
	testing.expect_value(t, common_prefix_len("abcdefgh12345678XYZ", "abcdefgh12345678abc"), 16)
	testing.expect_value(t, common_prefix_len("abcdef", "abcXef"), 3)
	testing.expect_value(t, common_suffix_len("111abcdefgh12345678", "222abcdefgh12345678", 16), 16)
	testing.expect_value(t, common_suffix_len("abcXYZ", "defXYZ", 6), 3)

	// 2. Composer_Text_Analysis pure append, /goal -> /goals edge case, @/#, inline token, and middle edit.
	ca: Composer_Text_Analysis
	defer delete(ca.text)

	r0 := composer_text_analysis_update(&ca, "draft without markers")
	g0 := r0.text_gen
	testing.expect(t, !r0.has_at_or_hash && !r0.has_inline_tok && !r0.has_goal, "clean initial draft")

	// Unchanged text keeps text_gen identical.
	r_same := composer_text_analysis_update(&ca, "draft without markers")
	testing.expect_value(t, r_same.text_gen, g0)

	// Pure append adding standalone "/goal".
	r1 := composer_text_analysis_update(&ca, "draft without markers /goal")
	testing.expect(t, r1.was_append && r1.text_gen == g0 + 1, "pure append bumps gen")
	testing.expect(t, r1.has_goal && !r1.has_at_or_hash, "appending /goal sets has_goal")

	// Appending "s" turns trailing "/goal" into "/goals" -> must clear has_goal!
	r2 := composer_text_analysis_update(&ca, "draft without markers /goals")
	testing.expect(t, r2.was_append, "still a pure append")
	testing.expect(t, !r2.has_goal, "turning trailing /goal into /goals clears has_goal")

	// Appending "@agent" sets has_at_or_hash incrementally.
	r3 := composer_text_analysis_update(&ca, "draft without markers /goals @agent")
	testing.expect(t, r3.was_append && r3.has_at_or_hash, "appending @ sets has_at_or_hash")

	// Non-append edit removing "@agent" resets has_at_or_hash cleanly.
	r4 := composer_text_analysis_update(&ca, "draft without markers")
	testing.expect(t, !r4.was_append && !r4.has_at_or_hash && !r4.has_goal, "deletion clears markers")

	// 3. Cached borrowed-slice wrap matches composer_wrap_fresh across appends, middle edits, deletions, and width changes.
	scratch, fresh: [dynamic]Composer_Wrapped_Line
	defer { delete(scratch); delete(fresh) }

	check_wrap :: proc(t: ^testing.T, ca: ^Composer_Text_Analysis, txt: string, w: f32, scratch, fresh: ^[dynamic]Composer_Wrapped_Line, label: string) {
		a := composer_text_analysis_update(ca, txt)
		got := composer_wrap_lines_slice_cached(txt, w, 15, scratch, a.text_gen, a.was_append ? a.same_prefix : -1)
		clear(fresh)
		composer_wrap_fresh(txt, w, 15, fresh, nil)
		if !testing.expectf(t, len(got) == len(fresh), "%s: got %d lines, want %d", label, len(got), len(fresh)) do return
		for l, i in fresh {
			if !testing.expectf(t, got[i] == l, "%s line %d: got %v want %v", label, i, got[i], l) do return
		}
	}

	base := strings.concatenate({SAMPLES[0], " ", SAMPLES[0]}, context.temp_allocator)
	check_wrap(t, &ca, base, 240, &scratch, &fresh, "initial")
	// Repeat exact same text/width -> O(1) known_gen hit
	check_wrap(t, &ca, base, 240, &scratch, &fresh, "gen hit")
	// Pure appends (char by char and multi-word, crossing line wraps and newlines)
	cur := base
	for suffix in ([]string{" a", "nd", " more words to wrap onto a brand new line", "\nsecond paragraph", " with extra text"}) {
		cur = strings.concatenate({cur, suffix}, context.temp_allocator)
		check_wrap(t, &ca, cur, 240, &scratch, &fresh, "append")
	}
	// Width change must not return stale line breaks for previous width
	check_wrap(t, &ca, cur, 420, &scratch, &fresh, "wider")
	check_wrap(t, &ca, cur, 240, &scratch, &fresh, "back to 240")
	// Middle insertion and deletion
	mid := len(cur) / 2
	mid_ins := strings.concatenate({cur[:mid], " INSERTED MIDDLE WORDS ", cur[mid:]}, context.temp_allocator)
	check_wrap(t, &ca, mid_ins, 240, &scratch, &fresh, "middle insert")
	mid_del := strings.concatenate({cur[:mid - 15], cur[mid + 20:]}, context.temp_allocator)
	check_wrap(t, &ca, mid_del, 240, &scratch, &fresh, "middle delete")
}
