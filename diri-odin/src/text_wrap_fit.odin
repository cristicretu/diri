package diri

import "base:runtime"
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

// Wraps for the message box are asked for three times a frame, at two widths, whether or not the
// text changed. Keeps the last few, checked against the text itself. Main thread only.
COMPOSER_WRAP_KEPT :: 6

@(private = "file")
Composer_Wrap_Kept :: struct {
	text:  [dynamic]u8,
	lines: [dynamic]Composer_Wrapped_Line,
	max_w: f32,
	pt:    f32,
	used:  u64,
}

@(private = "file")
g_kept: [COMPOSER_WRAP_KEPT]Composer_Wrap_Kept
@(private = "file")
g_kept_clock: u64

composer_wrap_kept_get :: proc(txt: string, max_w, pt: f32, out: ^[dynamic]Composer_Wrapped_Line) -> bool {
	for &k in g_kept {
		if k.used == 0 || k.max_w != max_w || k.pt != pt || string(k.text[:]) != txt do continue
		g_kept_clock += 1
		k.used = g_kept_clock
		append(out, ..k.lines[:])
		return true
	}
	return false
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
	for &k in g_kept {
		if k.used == 0 || k.max_w != max_w || k.pt != pt do continue
		if r.old == nil || k.used > r.old.used do r.old = &k
	}
	if r.old == nil do return
	old := string(r.old.text[:])
	lim := min(len(old), len(txt))
	same := 0
	for same < lim && old[same] == txt[same] do same += 1
	tail := 0
	for tail < lim - same && old[len(old) - 1 - tail] == txt[len(txt) - 1 - tail] do tail += 1
	r.shift = len(txt) - len(old)
	r.tail_from = len(txt) - tail
	// A line's end depends on the text up to the first word that did not fit, which is in the line
	// after it: keep a line only when that whole next line is unchanged.
	lines := r.old.lines[:]
	n := 0
	for n + 1 < len(lines) && lines[n + 1].end < same do n += 1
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
	slot := &g_kept[0]
	for &k in g_kept do if k.used < slot.used do slot = &k
	if slot.text == nil {
		slot.text.allocator = runtime.heap_allocator()
		slot.lines.allocator = runtime.heap_allocator()
	}
	clear(&slot.text)
	clear(&slot.lines)
	append(&slot.text, txt)
	append(&slot.lines, ..lines)
	g_kept_clock += 1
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
