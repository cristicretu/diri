package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Inline code wider than a line goes on over the next rows (words_code_piece, words_md.odin).

INLINE_CODE_LONG :: "when you delete something in most apps it just vanishes.  wanted you to actually see where it went"

@(private = "file")
draw_inline :: proc(quads: []Quad, md: string, w: f32, th: ^Theme, wi: ^Words_Interact, sel: ^Words_Selection = nil) -> (drawn, measured: f32) {
	when ODIN_OS == .Darwin do _ = diri_os_headless_init(2.0, 1.0)
	clip := Rect{0, 0, 2000, 2000}
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = clip}
	words_interact_reset(wi, 0, clip)
	drawn = words_layout_or_draw_whole(&dl, md, false, 0, 0, w, size_metrics(.Default), th, false, "Copy", "Copied", -1, -1, true, wi, sel)
	measured = words_layout_or_draw_whole(nil, md, false, 0, 0, w, size_metrics(.Default), th, false, "Copy", "Copied", -1, -1, true)
	return
}

@(test)
test_inline_code_wraps :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	quads := make([]Quad, 4096, context.temp_allocator)
	th := theme_build(.Neutral, true, false)
	wi := new(Words_Interact, context.temp_allocator)
	path := "src/a_very_long_folder_name/another_very_long_folder_name/and_a_file_with_a_long_name.odin"
	cases := []struct {md, code: string} {
		{"> `" + INLINE_CODE_LONG + "`", INLINE_CODE_LONG},
		{"Try `" + INLINE_CODE_LONG + "` first", INLINE_CODE_LONG},
		{"סדר `" + INLINE_CODE_LONG + "` כאן", INLINE_CODE_LONG}, // right to left
		{"`src/a_very_long_folder_name/another_very_long_folder_name/and_a_file_with_a_long_name.odin`", path},
		{"`削除したものがどこへ行ったのかを見せたかったので行を閉じるたびに動きをつけました`", "削除したものがどこへ行ったのかを見せたかったので行を閉じるたびに動きをつけました"},
	}
	for c in cases do for w in ([]f32{160, 237, 320}) {
		drawn, measured := draw_inline(quads, c.md, w, &th, wi)
		testing.expect_value(t, drawn, measured)
		sb := strings.builder_make(context.temp_allocator)
		rows := 0
		last: f32 = -1
		for r in wi.runs[:wi.run_count] do if r.style == .Mono {
			testing.expect(t, r.cont == (rows > 0), "every row but the first carries on")
			testing.expect(t, r.r.y > last, "one row under another")
			testing.expect(t, r.r.x + r.r.w <= w + 0.5, "inside the column")
			testing.expectf(t, measure_text(strings.trim_right(r.text, " "), r.size_pt, .Mono) <= r.r.w + 0.5, "cut: %q", r.text)
			strings.write_string(&sb, r.text)
			last = r.r.y
			rows += 1
		}
		testing.expect(t, rows > 1, "wrapped")
		testing.expect_value(t, strings.to_string(sb), c.code)
		// A copy is the code as written, without line breaks in it.
		sel := Words_Selection{active = true, ax = -10, ay = 0, fx = w + 10, fy = drawn}
		if strings.has_prefix(c.md, "ס") do sel.ax, sel.fx = sel.fx, sel.ax
		testing.expect(t, strings.contains(words_extract_selected_text(wi, &sel), c.code), "copied whole")
	}

	// A file link opens from every row.
	_, _ = draw_inline(quads, cases[3].md, 237, &th, wi)
	testing.expect(t, wi.link_count > 1, "a link on each row")
	for l in wi.links[:wi.link_count] do testing.expect_value(t, l.url, wi.links[0].url)

	// Code that fits on a line still moves down whole.
	_, _ = draw_inline(quads, "Some words before `short code here`", 170, &th, wi)
	n := 0
	for r in wi.runs[:wi.run_count] do if r.style == .Mono do n += 1
	testing.expect_value(t, n, 1)
}

// DIRI_INLINE_CODE_PNG=<dir> renders replies with long inline code.
@(test)
test_inline_code_png :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		dir := os.get_env("DIRI_INLINE_CODE_PNG", context.temp_allocator)
		if len(dir) == 0 do return
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		_ = os.make_directory(dir)
		HOOKS :: "**Best hooks for the clip**\n\n1. **The rewatch trap:**\n\n> `the counter holds back and only ticks up the moment the dust lands in it, so you watch it again`\n\n2. **The universal UI truth:**\n\n> `" + INLINE_CODE_LONG + "`\n\n3. **Ultra-short curiosity gap:**\n\n> `watch the counter at the bottom`\n"
		EDGES :: "A path: `diri-odin/src/a_very_long_folder_name/another_very_long_folder_name/file_with_a_long_name.odin:42` and then more words after it.\n\n- Run `git log --oneline --graph --decorate --since=yesterday --author=me -- diri-odin/src` in the repo\n\n| Step | Command |\n|---|---|\n| Build | `./build.sh --release --with-symbols --universal --sign-with-development-identity` |\n\nלהריץ `git log --oneline --graph --decorate --since=yesterday --author=me -- diri-odin/src` עכשיו\n"
		shots := []struct {name, md: string, dark, sel: bool, h: f32} {
			{"hooks-dark", HOOKS, true, false, 330}, {"hooks-light", HOOKS, false, false, 330},
			{"hooks-selected", HOOKS, true, true, 330}, {"edges-dark", EDGES, true, false, 360},
		}
		W :: f32(560)
		for s in shots {
			if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
			diri_os_headless_frame_tick()
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			clip := Rect{0, 0, W, s.h}
			dl := Draw_List{quads = quads, cap = qcap, clip = clip}
			th := theme_build(.Neutral, s.dark, false)
			draw_rect(&dl, clip, th.surfaces[0], 0)
			wi := new(Words_Interact, context.temp_allocator)
			words_interact_reset(wi, 0, clip)
			sel := Words_Selection{active = true, ax = 150, ay = 90, fx = 190, fy = 200}
			_ = words_layout_or_draw_whole(&dl, s.md, false, 24, 20, W - 48, size_metrics(.Default), &th, false, "Copy", "Copied", -1, -1, true, wi, s.sel ? &sel : nil)
			bg := th.surfaces[0]
			bg[3] = 1
			p := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", dir, s.name), context.temp_allocator)
			testing.expect(t, diri_os_headless_render_png(p, dl.count, W, s.h, &bg[0]), s.name)
		}
	}
}
