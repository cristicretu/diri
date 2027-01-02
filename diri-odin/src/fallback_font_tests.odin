#+build darwin
package diri

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"

// Text in a script the app's font doesn't have (#1863). CoreText makes a new font object for it every
// time a line is shaped, so its letters went into the atlas again on every frame until it was full.

foreign import fallback_font_test_lib { PLATFORM_LIB }
@(private = "file", default_calling_convention = "c")
foreign fallback_font_test_lib {
	diri_os_headless_atlas_reset :: proc() ---
	diri_os_line_kept            :: proc(utf8: rawptr, len: i32, size_pt: f32, style: i32) -> bool ---
}

@(private = "file")
ff_shape :: proc(text: string, style: Font_Style, out: []Shaped_Glyph) -> []Shaped_Glyph {
	w: f32
	return out[:diri_os_shape_text(raw_data(text), i32(len(text)), 14, i32(style), 0, raw_data(out), i32(len(out)), &w)]
}

@(private = "file")
ff_same :: proc(a, b: []Shaped_Glyph) -> bool {
	if len(a) != len(b) do return false
	for g, i in a do if g != b[i] do return false
	return true
}

@(test)
test_fallback_font_letters_are_drawn_once :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // the atlas is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	diri_os_headless_atlas_reset()

	// Longer than any line that is kept whole, so each call shapes it again.
	for line in ([]string{"如果你需要，我可以帮你整理好。", "필요하시면 제가 정리해 드릴게요. ", "إذا أردت يمكنني ترتيب ذلك لك. ", "整理しておきましょうか😀"}) {
		long := strings.repeat(line, 12, context.temp_allocator)
		a, b, bold: [256]Shaped_Glyph
		first := ff_shape(long, .Regular, a[:])
		gen := diri_os_atlas_gen()
		testing.expectf(t, len(first) > 100, "%s: %d letters", line, len(first))
		for _ in 0 ..< 5 do testing.expectf(t, ff_same(first, ff_shape(long, .Regular, b[:])), "%s: the letters have the places they had", line)
		testing.expect_value(t, diri_os_atlas_gen(), gen)
		heavy := ff_shape(long, .Semibold, bold[:])
		testing.expectf(t, len(heavy) > 0 && heavy[0].u0 != first[0].u0 || heavy[0].v0 != first[0].v0, "%s: another weight is another font", line)
		testing.expectf(t, ff_same(first, ff_shape(long, .Regular, b[:])), "%s: and leaves these where they are", line)
	}
}

// The line of the report: 45 characters, one wrapped line of a chat, 135 bytes.
@(test)
test_wrapped_chinese_line_is_shaped_once :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	kept :: proc(s: string) -> bool {
		buf: [256]Shaped_Glyph
		_ = ff_shape(s, .Regular, buf[:])
		return diri_os_line_kept(raw_data(s), i32(len(s)), 14, i32(Font_Style.Regular))
	}
	testing.expect(t, kept("如果你需要，我可以帮你直接把其中某个扩展或者脚本下载整理好，或者按你的习惯定制一个轻量版本。"))
	testing.expect(t, kept(strings.repeat("好", 128, context.temp_allocator)), "as many letters as a kept line holds")
	testing.expect(t, !kept(strings.repeat("好", 129, context.temp_allocator)), "one more")
	testing.expect(t, !kept(strings.repeat("a", 129, context.temp_allocator)), "nor in Latin letters")
}

@(private = "file")
g_ff_draws: int
@(private = "file")
g_ff_events: i32
@(private = "file")
g_ff_dt: f32
@(private = "file")
g_ff_resets: int // how many of the next draws fill the atlas

@(private = "file")
ff_frame :: proc "c" (events: [^]Event, n: i32, dt: f32) -> bool {
	context = runtime.default_context()
	g_ff_draws += 1
	if g_ff_draws == 1 do g_ff_events = n
	else do g_ff_dt += dt
	if g_ff_draws <= g_ff_resets do diri_os_headless_atlas_reset()
	return false
}

// The atlas fills up while a frame is drawn: what was drawn before that points at wiped letters, so
// the frame is drawn again before anyone sees it. Once, in case one screen alone overfills it.
@(test)
test_frame_that_fills_the_atlas_is_drawn_again :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	if !testing.expect(t, diri_os_test_view_open(400, 300)) do return
	defer diri_os_test_view_close()
	for want, resets in ([]int{1, 2, 2}) {
		g_ff_draws, g_ff_events, g_ff_dt, g_ff_resets = 0, 0, 0, resets == 2 ? 99 : resets
		diri_os_test_view_push(i32(Event_Kind.Mouse_Down))
		left := diri_os_test_view_frame(ff_frame)
		testing.expect_value(t, g_ff_draws, want)
		testing.expect_value(t, g_ff_events, 1)
		testing.expect_value(t, g_ff_dt, 0) // no time passes for the second
		if want == 2 do testing.expect_value(t, left, 0) // and the click isn't handled twice
	}
}
