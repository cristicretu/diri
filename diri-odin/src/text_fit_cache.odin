package diri

import "core:sync"
import "core:testing"

// Remembers where draw_text_ellipsized cuts a line, so a steady frame does not measure it again.
// The platform keeps the widths of strings up to 128 bytes, so this is for longer ones: a 384-byte
// line cut at 900 pt takes 200 us to measure (text_fit_prefix) and 0.1 us to look up here. For a
// short label the two cost the same.
// Direct-mapped, 512 entries. Main thread only.

TEXT_FIT_CACHE_CAP :: 512

// Every field decides the cut, and all of them are compared.
Text_Fit_Key :: struct {
	text:     u64, // text_hash
	len:      int,
	size_pt:  f32,
	max_w:    f32,
	style:    Font_Style,
	font_gen: u32, // font_style_gen
}

Text_Fit_Entry :: struct {
	key: Text_Fit_Key,
	cut: int, // -1: fits whole; else bytes kept before "…"
}

@(private = "file")
g_text_fit: [TEXT_FIT_CACHE_CAP]Text_Fit_Entry

text_fit_key :: proc(text: string, size_pt, max_w: f32, style: Font_Style) -> Text_Fit_Key {
	return {text_hash(text), len(text), size_pt, max_w, style, font_style_gen(style)}
}

@(private = "file")
text_fit_slot :: proc(k: Text_Fit_Key) -> ^Text_Fit_Entry {
	h := k.text ~ (u64(transmute(u32)k.max_w) << 32 | u64(transmute(u32)k.size_pt)) ~ u64(k.style) << 24
	return &g_text_fit[(h * 0x9E3779B97F4A7C15) >> 55]
}

text_fit_lookup :: proc(key: Text_Fit_Key) -> (cut: int, ok: bool) {
	e := text_fit_slot(key)
	if e.key != key do return 0, false
	return e.cut, true
}

text_fit_store :: proc(key: Text_Fit_Key, cut: int) {
	text_fit_slot(key)^ = {key, cut}
}

#assert(TEXT_FIT_CACHE_CAP == 1 << (64 - 55))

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
