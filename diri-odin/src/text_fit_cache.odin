package diri

import "core:sync"
import "core:testing"

// Remembers where draw_text_ellipsized cuts a line, so a steady frame does not re-measure it.
// The platform shape cache only keeps strings up to 128 bytes; a longer line (a tool call in the
// expanded work log) paid one full CoreText shape for the fit test plus ~10 prefix shapes for the
// binary search on every frame: ~2 ms for an open work log while scrolling.
// Direct-mapped, 512 entries x 24 B. Keyed by the text bytes, size, style and available width.

TEXT_FIT_CACHE_CAP :: 512

Text_Fit_Entry :: struct {
	hash:   u64,
	key:    u64, // len | size_q | style | width_q
	cut:    i32, // -1: fits whole; else bytes kept before "…"
	_pad:   i32,
}

@(private = "file")
g_text_fit: [TEXT_FIT_CACHE_CAP]Text_Fit_Entry

text_fit_key :: proc(text: string, size_pt, max_w: f32, style: Font_Style) -> (hash: u64, key: u64) {
	h: u64 = 14695981039346656037
	for i in 0 ..< len(text) {
		h ~= u64(text[i])
		h *= 1099511628211
	}
	if h == 0 do h = 1
	size_q := u64(u32(size_pt * 8.0 + 0.5)) & 0xFFFF
	width_q := u64(u32(max(0, max_w) * 4.0 + 0.5)) & 0xFFFFF
	key = (u64(len(text)) & 0xFFFFF) | (size_q << 20) | (u64(u8(style)) << 36) | (width_q << 40)
	return h, key
}

text_fit_lookup :: proc(hash, key: u64) -> (cut: int, ok: bool) {
	e := &g_text_fit[(hash ~ (key * 0x9E3779B97F4A7C15)) & (TEXT_FIT_CACHE_CAP - 1)]
	if e.hash != hash || e.key != key do return 0, false
	return int(e.cut), true
}

text_fit_store :: proc(hash, key: u64, cut: int) {
	e := &g_text_fit[(hash ~ (key * 0x9E3779B97F4A7C15)) & (TEXT_FIT_CACHE_CAP - 1)]
	e^ = Text_Fit_Entry{hash = hash, key = key, cut = i32(cut)}
}

@(test)
text_fit_cache_hit_draws_same_quads :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // one quad buffer and one glyph atlas for every drawing test
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !diri_os_headless_init(2.0, 1.0) do return
	long := "Run cd /Users/someone/project/src && grep -rn \"ellipsis handling\" *.odin | head -40 && ./build.sh --release 2>&1 | tail -5 && echo done with a long trailing argument list"
	box := Rect{10, 10, 300, 23}
	a, b: [600]Quad
	dla := Draw_List{quads = raw_data(a[:]), cap = i32(len(a))}
	dlb := Draw_List{quads = raw_data(b[:]), cap = i32(len(b))}
	wa := draw_text_ellipsized(&dla, long, 10, box, 280, 12.0, Color{1, 1, 1, 1})
	wb := draw_text_ellipsized(&dlb, long, 10, box, 280, 12.0, Color{1, 1, 1, 1}) // cache hit
	testing.expect_value(t, wb, wa)
	testing.expect_value(t, dlb.count, dla.count)
	for i in 0 ..< int(dla.count) do testing.expect(t, a[i].x == b[i].x && a[i].u0 == b[i].u0, "same glyph run")
	testing.expect(t, wa <= 281.0, "cut fits the width")
	// A different width is a different entry.
	dlb.count = 0
	wn := draw_text_ellipsized(&dlb, long, 10, box, 120, 12.0, Color{1, 1, 1, 1})
	testing.expect(t, wn <= 121.0 && wn < wa, "narrower cut")
}
