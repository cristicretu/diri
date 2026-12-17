package diri

import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
class_of :: proc(spans: []Syn_Span, line, word: string) -> Syn_Class {
	for s in spans do if line[s.start:s.start + s.len] == word do return s.class
	return .Plain
}

@(test)
test_code_fence_names :: proc(t: ^testing.T) {
	Case :: struct {fence: string, lang: Syn_Lang}
	for c in ([?]Case{
		{"rust", .Rust}, {"rs", .Rust}, {"rust,ignore", .Rust}, {"ts", .JS}, {"TypeScript", .JS}, {"tsx", .JS}, {"odin", .Odin},
		{"golang", .Go}, {"py", .Python}, {"{.python}", .Python}, {"python3", .Python}, {"bash", .Shell}, {"console", .Shell}, {"dockerfile", .Shell},
		{"c++", .C}, {"c#", .C}, {"cpp", .C}, {"swift", .Swift}, {"zig", .Zig}, {"ruby", .Ruby}, {"lua", .Lua}, {"postgresql", .SQL},
		{"yaml", .Config}, {"toml", .Config}, {"jsonc", .Json}, {"css", .Css}, {"html", .Html}, {"markdown", .Markdown},
		{"src/app.ts", .JS}, {"ts:src/app.ts", .JS}, {"12:40:src/main.rs", .Rust}, {"src/main.rs:12", .Rust},
		{"", .None}, {"text", .None}, {"brainfuck", .None},
	}) {
		testing.expectf(t, syn_lang_from_fence(c.fence) == c.lang, "%q -> %v, want %v", c.fence, syn_lang_from_fence(c.fence), c.lang)
	}
	lang, is_diff := code_fence_lang("diff")
	testing.expect(t, lang == .None && is_diff)
	lang, is_diff = code_fence_lang("diff-ts")
	testing.expect(t, lang == .JS && is_diff)
	lang, is_diff = code_fence_lang("patch")
	testing.expect(t, is_diff)
	_, is_diff = code_fence_lang("different")
	testing.expect(t, !is_diff)
}

@(test)
test_code_comment_spans_lines :: proc(t: ^testing.T) {
	toks := make([dynamic]Syn_Span, context.temp_allocator)
	css := []string{"/* one", "#main is not a comment", "two */ a { color: red; }", "#main { margin: 0; }"}
	st := Code_State{lang = .Css}
	classes: [4]Syn_Class
	for ln, i in css {
		clear(&toks)
		_ = code_row_step(css, i, false, &st, &toks)
		if len(toks) > 0 && toks[0].start == 0 do classes[i] = toks[0].class
		if i < 2 do testing.expect(t, int(toks[0].len) == len(ln), "whole line is a comment")
	}
	testing.expect(t, classes[0] == .Comment && classes[1] == .Comment && classes[2] == .Comment, "comment carries over")
	testing.expect(t, classes[3] != .Comment, "# is a selector in CSS")
}

@(private = "file")
DIFF :: []string{
	"diff --git a/src/a.ts b/src/a.ts",
	"index 1234567..89abcde 100644",
	"--- a/src/a.ts",
	"+++ b/src/a.ts",
	"@@ -1,3 +1,3 @@",
	" const a = 1",
	"-const b = /* old",
	"+const b = 2",
	" return b",
}

@(test)
test_code_diff_rows :: proc(t: ^testing.T) {
	want := []Code_Row_Kind{.Meta, .Meta, .Meta, .Meta, .Hunk, .Plain, .Del, .Add, .Plain}
	toks := make([dynamic]Syn_Span, context.temp_allocator)
	lines := DIFF
	st: Code_State
	for ln, i in lines {
		clear(&toks)
		k := code_row_step(lines, i, true, &st, &toks)
		testing.expectf(t, k == want[i], "line %d: %v", i, k)
		if i == 7 || i == 5 do testing.expect(t, class_of(toks[:], ln, "const") == .Keyword, "TypeScript, from the file name; spans skip the sign")
		if i == 7 do testing.expect(t, class_of(toks[:], ln, "2") == .Number, "a comment opened on a removed line stays there")
	}
	clear(&toks)
	num := "2u64.pow(3) + 1.5"
	_ = syn_tokenize_line(.Rust, num, .None, &toks)
	testing.expect(t, class_of(toks[:], num, "2u64") == .Number && class_of(toks[:], num, "pow") == .Func && class_of(toks[:], num, "1.5") == .Number)
	// Without headers: a removed SQL comment is not a file name.
	sql := []string{"--- drop it", "+-- keep it", "index = 3"}
	testing.expect(t, code_diff_row_kind(sql, 0) == .Del && code_diff_row_kind(sql, 1) == .Add && code_diff_row_kind(sql, 2) == .Plain)
}

@(private = "file")
draw_md :: proc(quads: []Quad, md: string, w: f32, th: ^Theme, wi: ^Words_Interact = nil, sel: ^Words_Selection = nil, clip := Rect{0, 0, 2000, 2000}, y: f32 = 0) -> Draw_List {
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = clip}
	words_tables_frame_begin()
	if wi != nil do words_interact_reset(wi, 0, clip)
	_ = words_layout_or_draw_whole(&dl, md, false, 0, y, w, size_metrics(.Default), th, false, "Copy", "Copied", -1, -1, true, wi, sel)
	return dl
}

// Off macOS the tests run without a window, and text then draws no glyphs to look at.
@(private = "file")
draws_glyphs :: proc(quads: []Quad) -> bool {
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	_ = draw_text(&dl, "abc", 10, 20, 12, Color{1, 1, 1, 1}, .Mono)
	when ODIN_OS == .Darwin do assert(dl.count > 0)
	return dl.count > 0
}

@(test)
test_code_diff_tints :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	th := theme_dark()
	quads := make([]Quad, 8000)
	defer delete(quads)
	green, red := wl_counts_colors(&th)
	rows :: proc(dl: Draw_List, c: Color) -> (n: int) {
		for q in dl.quads[:dl.count] do if q.kind == 0 && q.w == 598 && q.a < 0.2 && q.r == c[0] && q.g == c[1] && q.b == c[2] do n += 1
		return
	}
	md := strings.concatenate({"```diff\n", strings.join(DIFF, "\n", context.temp_allocator), "\n```"}, context.temp_allocator)
	dl := draw_md(quads, md, 600, &th)
	testing.expect_value(t, rows(dl, green), 1)
	testing.expect_value(t, rows(dl, red), 1)
	dl = draw_md(quads, "```odin\n+a\n-b\n```", 600, &th)
	testing.expect_value(t, rows(dl, green) + rows(dl, red), 0)
}

@(test)
test_code_scrolls_sideways :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	th := theme_dark()
	quads := make([]Quad, 8000)
	defer delete(quads)
	wi := new(Words_Interact)
	defer free(wi)
	long := strings.concatenate({"let x = \"", strings.repeat("abcdefghi ", 60, context.temp_allocator), "\"; // end"}, context.temp_allocator)
	md := strings.concatenate({"```rust\nlet y = 1;\n", long, "\n```"}, context.temp_allocator)

	_ = draw_md(quads, "```rust\nlet y = 1;\n```", 400, &th, wi)
	testing.expect(t, !words_tables_wheel(Event{kind = .Scroll, x = 50, y = 60, dx = -50}), "a block that fits does not scroll")

	_ = draw_md(quads, md, 400, &th, wi)
	ev := Event{kind = .Scroll, x = 50, y = 60}
	ev.dy = -40
	testing.expect(t, !words_tables_wheel(ev), "a vertical wheel moves the chat")
	ev.dy = 0
	run0 := wi.runs[1].r.x
	testing.expect_value(t, run0, WORDS_CODE_PAD)
	ev.dx = 1e6
	testing.expect(t, words_tables_wheel(ev))
	_ = draw_md(quads, md, 400, &th, wi)
	testing.expect_value(t, wi.runs[1].r.x, WORDS_CODE_PAD) // clamped at the left edge

	// The selection stays on its words.
	sel := Words_Selection{active = true, ax = 100, ay = 70, fx = 200, fy = 70}
	_ = draw_md(quads, md, 400, &th, wi, &sel)
	ev.dx = -50
	testing.expect(t, words_tables_wheel(ev, &sel, 0))
	testing.expect(t, sel.ax == 50 && sel.fx == 150)

	ev.dx = -1e6
	_ = words_tables_wheel(ev)
	dl := draw_md(quads, md, 400, &th, wi)
	end := wi.runs[1].r.x + code_line_width(long, 12.0)
	testing.expectf(t, abs(end - (400 - WORDS_CODE_PAD)) < 0.1, "the last character stops at the right padding, got %v", end)
	if !draws_glyphs(quads[4000:]) do return
	// Everything of the line can be drawn, past the 256 glyphs one call shapes.
	far: f32
	for q in dl.quads[:dl.count] do if q.kind == 1 && q.y > 60 do far = max(far, q.x + q.w)
	testing.expectf(t, far > 400 - WORDS_CODE_PAD - 12 && far <= 400, "the end of the line shows, got %v", far)
}

@(test)
test_code_edge_fade :: proc(t: ^testing.T) {
	testing.expect_value(t, code_fade_alpha(399, 0, 400, 0, 0), f32(1)) // nothing hidden
	testing.expect_value(t, code_fade_alpha(1, 0, 400, 0, 300), f32(1)) // left edge, at rest
	testing.expect(t, code_fade_alpha(399, 0, 400, 0, 300) < 0.05, "more to the right")
	testing.expect_value(t, code_fade_alpha(200, 0, 400, 100, 300), f32(1)) // the middle never fades
	testing.expect(t, code_fade_alpha(1, 0, 400, 100, 300) < 0.05, "more to the left")
	testing.expect_value(t, code_fade_alpha(399, 0, 400, 300, 300), f32(1)) // at the end
}

@(test)
test_code_copied_is_one_block :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	th := theme_dark()
	quads := make([]Quad, 8000)
	defer delete(quads)
	wi := new(Words_Interact)
	defer free(wi)
	// The first two hold the same text.
	_ = draw_md(quads, "```rust\nlet a = 1;\n```\n\n```rust\nlet a = 1;\n```\n\n```ts\nlet b = 2\n```", 500, &th, wi)
	testing.expect_value(t, wi.copy_count, 3)
	testing.expect_value(t, wi.copies[0].text, "let a = 1;")
	for pressed in 0 ..< 3 {
		c := Copied_Block{wi.copies[pressed].key, wi.copies[pressed].y_doc, 10 + COPIED_SEC}
		for other in 0 ..< 3 {
			b := wi.copies[other]
			testing.expectf(t, copied_block_is(&c, b.key, b.y_doc, 11) == (other == pressed), "pressed %d, block %d", pressed, other)
		}
		testing.expect(t, !copied_block_is(&c, c.key, c.y_doc, 10 + COPIED_SEC), "goes back by itself")
	}
	// Text arriving above moves the block; the label goes with it.
	c := Copied_Block{7, 100, 5}
	for y := f32(100); y < 400; y += 20 do testing.expect(t, copied_block_is(&c, 7, y, 1))
}

@(test)
test_code_rows_start_mid_block :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	// Scrolled into a long block: an open comment from far above still colours the rows on screen.
	th := theme_dark()
	quads := make([]Quad, 8000)
	defer delete(quads)
	if !draws_glyphs(quads) do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "```c\n/* start\n")
	for _ in 0 ..< 3000 do strings.write_string(&sb, "int\n")
	strings.write_string(&sb, "*/\n```")
	for top in ([?]f32{-900, -30000, -50000}) { // the last one is past the checkpoints
		dl := draw_md(quads, strings.to_string(sb), 500, &th, clip = Rect{0, 0, 500, 300}, y = top)
		n := 0
		for q in dl.quads[:dl.count] {
			if q.kind != 1 do continue
			n += 1
			testing.expect_value(t, Color{q.r, q.g, q.b, q.a}, th.text_muted)
		}
		testing.expect(t, n > 30 && n < 90, "only what shows is drawn")
	}
}

@(test)
test_code_streams_like_whole :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	// Grown line by line, then changed above the rows on screen: always as if read afresh.
	th := theme_dark()
	quads := make([]Quad, 8000)
	defer delete(quads)
	if !draws_glyphs(quads) do return
	color :: proc(dl: Draw_List) -> (c: Color) {
		for q in dl.quads[:dl.count] do if q.kind == 1 && q.y > 44 do c = {q.r, q.g, q.b, q.a}
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "```c\nint a;\nint b;\nint c;\n")
	for i in 0 ..< 60 {
		strings.write_string(&sb, i == 20 ? "/* open\n" : i == 50 ? "*/\n" : "int\n")
		dl := draw_md(quads, strings.to_string(sb), 500, &th, clip = Rect{0, 0, 500, 2000})
		want := i >= 20 && i <= 50 ? th.text_muted : theme_tok(&th, .Kw)
		testing.expectf(t, color(dl) == want, "line %d", i)
	}
	closed, _ := strings.replace(strings.to_string(sb), "/* open", "/* shut */ int", 1, context.temp_allocator)
	dl := draw_md(quads, closed[:strings.index(closed, "*/\n")], 500, &th, clip = Rect{0, 0, 500, 2000})
	testing.expect(t, color(dl) == theme_tok(&th, .Kw), "the comment above was closed")
}

// xxhash stops the program on a nil string, and a fence with no language has one.
@(test)
test_code_block_without_language_or_text :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	th := theme_dark()
	quads := make([]Quad, 8000)
	defer delete(quads)
	for md in ([?]string{
		"```\nplain\n```", "```   \nplain\n```", "~~~\nplain\n~~~", "```\nplain", "```\n\n```", "```\n```", "```", "```\n\n\na\n\n\nb\n\n```",
		"```\r\na\r\n\r\nb\r\n```", "- item\n\n  ```\n  a\n\n  b\n  ```", "```diff\n\n+a\n\n```",
	}) {
		dl := draw_md(quads, md, 600, &th)
		testing.expectf(t, dl.count > 0, "%q draws", md)
	}
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 2000, 2000}}
	words_code_rows(&dl, Rect{0, 0, 600, 80}, "", []string{"", "a", "", ""}, 12, 20, &th, -1, -1, true, nil, nil, 1)
}
