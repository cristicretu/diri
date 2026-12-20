package diri

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"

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
	when ODIN_OS == .Darwin do _ = diri_os_headless_init(2.0, 1.0) // run alone, nothing else has made the atlas
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = clip}
	words_tables_frame_begin()
	if wi != nil do words_interact_reset(wi, 0, clip)
	_ = words_layout_or_draw_whole(&dl, md, false, 0, y, w, size_metrics(.Default), th, false, "Copy", "Copied", -1, -1, true, wi, sel)
	return dl
}

// Off macOS the tests run without a window, and text then draws no glyphs to look at.
@(private = "file")
draws_glyphs :: proc(quads: []Quad) -> bool {
	when ODIN_OS == .Darwin do if !diri_os_headless_init(2.0, 1.0) do return false // run alone, nothing else has made the atlas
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

// ── Wrap ─────────────────────────────────────────────────────────────────────

@(private = "file")
WRAP_LINES :: []string{
	"Dear Dana, thank you for the notes on the draft. I have folded them all in and moved the dates to the week after.",
	"",
	"\tIndented with a tab: café, déjà vu, naïve, 日本語のテキストも折り返します and some more words to wrap.",
	"+ a diff-like line that is long enough to need a second row in a narrow block, with spaces   between",
}

@(private = "file")
wrap_md :: proc(lines: []string, lang := "text") -> string {
	return strings.concatenate({"```", lang, "\n", strings.join(lines, "\n", context.temp_allocator), "\n```"}, context.temp_allocator)
}

@(private = "file")
draw_wrap :: proc(quads: []Quad, md: string, w: f32, th: ^Theme, wi: ^Words_Interact, sel: ^Words_Selection = nil, mx: f32 = -1, my: f32 = -1) -> (h: f32) {
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 2000, 4000}}
	words_tables_frame_begin()
	if wi != nil do words_interact_reset(wi, 0, dl.clip)
	return words_layout_or_draw_whole(&dl, md, false, 0, 0, w, size_metrics(.Default), th, false, "Copy", "Copied", mx, my, false, wi, sel)
}

@(test)
test_code_wrap_line_rows :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	if measure_text("a", 12, .Mono) <= 0 do return // no fonts off macOS without a window
	cw := measure_text("a", 12, .Mono)
	rows :: proc(s: string, w: f32) -> []u32 {
		out := make([dynamic]u32, context.temp_allocator)
		code_wrap_line(s, w, 12, &out)
		return out[:]
	}
	r := rows("aaa bbb ccc", cw * 8)
	testing.expectf(t, len(r) == 2 && r[1] == 8, "breaks after the space: %v", r) // "aaa bbb " | "ccc"
	r = rows("aaaaaaaaaaaaaaaaaaaa bbbbbbb", cw * 8)
	testing.expectf(t, len(r) == 4 && r[1] == 8 && r[2] == 16 && r[3] == 21, "a word wider than a row breaks inside: %v", r)
	r = rows("ab      cd", cw * 4)
	testing.expectf(t, len(r) == 2 && r[1] == 8, "spaces stay on their row: %v", r)
	r = rows("", cw * 4)
	testing.expect(t, len(r) == 1 && r[0] == 0, "an empty line is one row")
	r = rows("ééééé", cw * 2)
	for s in r do testing.expect(t, s % 2 == 0, "never inside a character")
}

@(test)
test_code_wrap_toggle_and_height :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	if measure_text("a", 12, .Mono) <= 0 do return
	th := theme_dark()
	quads := make([]Quad, 20000)
	defer delete(quads)
	wi := new(Words_Interact)
	defer free(wi)
	sm := size_metrics(.Default)
	md := wrap_md(WRAP_LINES)
	g_code_wrap_text = 0xA11CE
	defer g_code_wrap_text = 0
	key := code_wrap_key(0)

	// On by default, in a chat; Wrap shows only while the pointer is over a block with a long line.
	measure :: proc(md: string, w: f32, th: ^Theme) -> f32 {
		return words_layout_or_draw_whole(nil, md, false, 0, 0, w, size_metrics(.Default), th, false, "Copy", "Copied", -1, -1, true)
	}
	g_code_wrap_text = 0
	flat := draw_wrap(quads, md, 400, &th, wi, mx = 200, my = 60)
	testing.expect_value(t, wi.wrap_count, 0) // outside a chat
	g_code_wrap_text = 0xA11CE
	testing.expect(t, code_wrap_on(key), "on until it is turned off")
	_ = draw_wrap(quads, md, 400, &th, wi)
	testing.expect_value(t, wi.wrap_count, 0)

	// Where every line fits, nothing changes: no numbers, no button.
	short := wrap_md({"short", "\tlines", "", "only"})
	_ = draw_wrap(quads, short, 400, &th, wi, mx = 200, my = 60)
	testing.expect_value(t, wi.wrap_count, 0)
	for r in wi.runs[:wi.run_count] do if r.code_line > 0 do testing.expect(t, r.r.x == WORDS_CODE_PAD && !r.cont, "no room for numbers")
	// One line alone wraps with no number either.
	_ = draw_wrap(quads, wrap_md({WRAP_LINES[0]}), 400, &th, wi)
	testing.expect(t, wi.run_count > 1 && wi.runs[1].cont && wi.runs[0].r.x == WORDS_CODE_PAD, "a lone line wraps without a number")

	// Turned off, the block is as tall as outside a chat, and Wrap still shows.
	rev := code_wrap_rev()
	code_wrap_toggle(key)
	testing.expect(t, code_wrap_rev() != rev && !code_wrap_on(key), "the height caches learn of it")
	testing.expect_value(t, measure(md, 400, &th), flat)
	testing.expect_value(t, draw_wrap(quads, md, 400, &th, wi, mx = 200, my = 60), flat)
	testing.expect_value(t, wi.wrap_count, 1)
	code_wrap_toggle(key)

	measured := measure(md, 400, &th)
	drawn := draw_wrap(quads, md, 400, &th, wi, mx = 200, my = 60)
	testing.expect_value(t, drawn, measured)
	testing.expectf(t, drawn > flat + 4 * (sm.code_pt + 6) - 0.5, "wrapped rows add height: %v -> %v", flat, drawn)
	testing.expect_value(t, wi.wrap_count, 1)
	testing.expect_value(t, wi.wraps[0].key, key)
	rows := 0
	for r in wi.runs[:wi.run_count] do if r.code_line > 0 do rows += 1
	testing.expectf(t, rows > 5, "rows: %d", rows)
	for r in wi.runs[:wi.run_count] do if r.code_line > 0 do testing.expect(t, r.r.x + r.r.w <= 400 - WORDS_CODE_PAD + 0.5, "no sideways scroll")

	// The same block in another reply, or twice in one, unwraps on its own.
	code_wrap_toggle(key)
	two := strings.concatenate({md, "\n\n", md}, context.temp_allocator)
	both := measure(two, 400, &th)
	testing.expectf(t, abs(both - (drawn + flat)) < 0.5, "only the first: %v", both)
	g_code_wrap_text = 0xB0B
	testing.expect_value(t, measure(md, 400, &th), drawn)
	g_code_wrap_text = 0xA11CE
	code_wrap_toggle(key)

	// More blocks than rows are kept for: each still measures the same.
	for i in 0 ..< 200 {
		g_code_wrap_text = u64(0xF00 + i * 2 + 1)
		testing.expect_value(t, measure(md, 400, &th), drawn)
	}
	g_code_wrap_text = 0xA11CE
	testing.expect_value(t, measure(md, 400, &th), drawn)

	// Piece by piece (a long reply) the block keeps its key and its height.
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 60 do strings.write_string(&sb, "A paragraph of text that comes before the code, long enough to be cut in pieces.\n\n")
	at := strings.builder_len(sb)
	strings.write_string(&sb, md)
	long := strings.to_string(sb)
	key2 := code_wrap_key(at)
	whole := words_layout_or_draw_whole(nil, long, false, 0, 0, 400, sm, &th, false, "Copy", "Copied", -1, -1, true)
	pieces := words_layout_or_draw_metal(nil, long, false, 0, 0, 400, sm, &th, false, "Copy", "Copied", -1, -1, true)
	testing.expectf(t, abs(whole - pieces) < 0.05, "whole %v, in pieces %v", whole, pieces)
	streamed := words_layout_or_draw_metal(nil, long[:len(long) - 3], true, 0, 0, 400, sm, &th, false, "Copy", "Copied", -1, -1, true)
	testing.expectf(t, abs(streamed - pieces) < 0.05, "still streaming %v, closed %v", streamed, pieces)
	code_wrap_toggle(key2)
	defer code_wrap_toggle(key2)
	testing.expectf(t, abs(pieces - words_layout_or_draw_metal(nil, long, false, 0, 0, 400, sm, &th, false, "Copy", "Copied", -1, -1, true) - (drawn - flat)) < 0.5, "unwrapped by the same key")
}

@(test)
test_code_wrap_streams_like_whole :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu)
	if measure_text("a", 12, .Mono) <= 0 do return
	g_code_wrap_text = 0x57EA
	defer g_code_wrap_text = 0
	grow := code_wrap_key(1)
	src := strings.join(WRAP_LINES, "\n", context.temp_allocator)
	for n := 1; n <= len(src); n += 7 {
		lines := strings.split(src[:n], "\n", context.temp_allocator)
		want := code_block_rows(code_wrap_key(1 + n), lines, 12, 300) // laid out from nothing
		testing.expectf(t, code_block_rows(grow, lines, 12, 300) == want, "at %d bytes", n)
	}
	lines := strings.split(src, "\n", context.temp_allocator)
	testing.expect(t, code_block_rows(grow, lines, 12, 300) > code_block_rows(grow, lines, 12, 600), "narrower takes more rows")
	testing.expect_value(t, code_block_rows(0, lines, 12, 300), len(lines))
}

@(test)
test_code_wrap_copy_select_find :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	if measure_text("a", 12, .Mono) <= 0 do return
	th := theme_light()
	quads := make([]Quad, 20000)
	defer delete(quads)
	wi := new(Words_Interact)
	defer free(wi)
	digits := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 120 do strings.write_string(&digits, fmt.tprintf("%03d", i))
	lines := make([dynamic]string, context.temp_allocator)
	append(&lines, ..WRAP_LINES)
	append(&lines, strings.to_string(digits)) // one word, many rows
	append(&lines, strings.repeat("lorem ipsum dolor ", 250, context.temp_allocator)) // past WORDS_CODE_LINE_MAX
	append(&lines, "", "", "last")
	md := strings.concatenate({"Intro line.\n\n", wrap_md(lines[:])}, context.temp_allocator)
	g_code_wrap_text = 0xC0DE
	defer g_code_wrap_text = 0
	_ = draw_wrap(quads, md, 360, &th, wi)
	code0, code1 := -1, -1
	for r, i in wi.runs[:wi.run_count] do if r.code_line > 0 {
		if code0 < 0 do code0 = i
		code1 = i
	}
	testing.expect(t, code0 > 0 && code1 - code0 + 1 > len(lines), "rows wrap")
	a, z := wi.runs[code0], wi.runs[code1]

	// The whole block: the text exactly, blank lines too, no line numbers, no breaks where it wrapped.
	sel := Words_Selection{active = true, ax = a.r.x, ay = a.y_doc + 2, fx = z.r.x + z.r.w, fy = z.y_doc + z.r.h - 2}
	testing.expect_value(t, words_extract_selected_text(wi, &sel), strings.join(lines[:], "\n", context.temp_allocator))

	// From the paragraph above into the middle of the first line.
	p := wi.runs[0]
	sel = Words_Selection{active = true, ax = p.r.x, ay = p.y_doc + 2, fx = wi.runs[code0 + 1].r.x + 1, fy = wi.runs[code0 + 1].y_doc + wi.runs[code0 + 1].r.h * 0.5}
	_ = draw_wrap(quads, md, 360, &th, wi, &sel)
	testing.expect_value(t, words_extract_selected_text(wi, &sel), strings.concatenate({"Intro line.\n", wi.runs[code0].text}, context.temp_allocator))

	// Triple-click on a later row takes the whole line it belongs to.
	_ = draw_wrap(quads, md, 360, &th, wi)
	r1 := wi.runs[code0 + 1]
	testing.expect(t, r1.cont, "the second row carries on the first line")
	testing.expect(t, words_select_line_at(wi, &sel, r1.r.x + 5, r1.r.y + r1.r.h * 0.5))
	testing.expect_value(t, words_extract_selected_text(wi, &sel), lines[0])

	// Double-click inside the long word takes all of it, across its rows.
	clicked := false
	for r in wi.runs[code0:code1 + 1] {
		if !r.cont || int(r.code_line) != len(WRAP_LINES) + 1 do continue
		testing.expect(t, words_select_word_at(wi, &sel, r.r.x + 5, r.r.y + r.r.h * 0.5))
		testing.expect_value(t, words_extract_selected_text(wi, &sel), strings.to_string(digits))
		clicked = true
		break
	}
	testing.expect(t, clicked, "the long word wraps")

	// Find reads the rows as the line they are: a match across a wrap is found.
	n, _ := wrap_find_across(t, wi.runs[code0:code1 + 1], strings.join(lines[:], "\n", context.temp_allocator))
	testing.expectf(t, n > 4, "matches across wraps, at spaces and inside the long word: %d", n)

	// Where rows break depends on the font's widths: across a range of widths, some wrap falls
	// between two wide characters, and a match there is found too.
	wide := 0
	jp := wrap_md({WRAP_LINES[2]})
	for w := f32(120); w <= 420; w += 4 {
		_ = draw_wrap(quads, jp, w, &th, wi)
		_, nw := wrap_find_across(t, wi.runs[:wi.run_count], WRAP_LINES[2])
		wide += nw
	}
	testing.expect(t, wide > 0, "a wrap between two wide characters")
}

// Looks for two whole characters from each side of every wrap in `runs`; each must be found as
// often as in `src`. Returns how many wraps were checked, and how many of them fell between two
// wide characters.
@(private = "file")
wrap_find_across :: proc(t: ^testing.T, runs: []Words_Text_Run, src: string) -> (checked, wide: int) {
	for k in 0 ..< max(0, len(runs) - 1) {
		r, n := runs[k], runs[k + 1]
		if !n.cont do continue
		a := len(r.text)
		for _ in 0 ..< 2 {
			if a == 0 do break
			_, sz := utf8.decode_last_rune_in_string(r.text[:a])
			a -= sz
		}
		b := 0
		for _ in 0 ..< 2 {
			if b >= len(n.text) do break
			_, sz := utf8.decode_rune_in_string(n.text[b:])
			b += sz
		}
		if utf8.rune_count_in_string(r.text[a:]) < 2 || utf8.rune_count_in_string(n.text[:b]) < 2 do continue
		q := strings.concatenate({r.text[a:], n.text[:b]}, context.temp_allocator)
		pieces := make([dynamic]Find_Piece, context.temp_allocator)
		hits := find_pieces(runs, utf8.string_to_runes(q, context.temp_allocator), 0, &pieces)
		testing.expectf(t, hits > 0 && hits == strings.count(src, q), "%q found %d times", q, hits)
		checked += 1
		last, _ := utf8.decode_last_rune_in_string(r.text)
		next, _ := utf8.decode_rune_in_string(n.text)
		if last >= 0x2E80 && next >= 0x2E80 do wide += 1
	}
	return
}

@(test)
test_code_wrap_details_own_key :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	if measure_text("a", 12, .Mono) <= 0 do return
	th := theme_dark()
	quads := make([]Quad, 20000)
	defer delete(quads)
	wi := new(Words_Interact)
	defer free(wi)
	code := wrap_md({WRAP_LINES[0]})
	det := strings.concatenate({"<details open>\n<summary>More</summary>\n", code, "\n</details>"}, context.temp_allocator)
	short := strings.concatenate({code, "\n\n", det, "\n\n", det}, context.temp_allocator)
	pre := strings.builder_make(context.temp_allocator) // and in a reply long enough to be cut in pieces
	for _ in 0 ..< 60 do strings.write_string(&pre, "A paragraph of text that comes before the code, long enough to be cut in pieces.\n\n")
	measure :: proc(md: string, th: ^Theme) -> f32 {
		return words_layout_or_draw_metal(nil, md, false, 0, 0, 400, size_metrics(.Default), th, false, "Copy", "Copied", -1, -1, true)
	}
	g_code_wrap_text = 0xDE7A
	defer g_code_wrap_text = 0
	one := measure(code, &th)
	code_wrap_toggle(code_wrap_key(0))
	shrink := one - measure(code, &th)
	code_wrap_toggle(code_wrap_key(0))
	testing.expect(t, shrink > 1, "the block wraps")
	for md in ([]string{short, strings.concatenate({strings.to_string(pre), short}, context.temp_allocator)}) {
		// Each block, the two in details too, has its own Wrap.
		keys: [3]u64
		_ = draw_wrap(quads, md, 400, &th, wi)
		testing.expect_value(t, wi.copy_count, 3)
		copies := wi.copies
		for c, i in copies[:3] {
			_ = draw_wrap(quads, md, 400, &th, wi, mx = c.r.x - 100, my = c.r.y + 30)
			if wi.wrap_count == 1 do keys[i] = wi.wraps[0].key
		}
		testing.expectf(t, keys[0] != 0 && keys[0] != keys[1] && keys[1] != keys[2] && keys[0] != keys[2], "keys %v", keys)
		// Unwrapping one shrinks that one only, measured as drawn.
		all := measure(md, &th)
		code_wrap_toggle(keys[0])
		testing.expectf(t, abs(all - measure(md, &th) - shrink) < 0.5, "only the top block shrinks: %v", all - measure(md, &th))
		code_wrap_toggle(keys[0])
		code_wrap_toggle(keys[2])
		testing.expectf(t, abs(all - measure(md, &th) - shrink) < 0.5, "only the last block shrinks: %v", all - measure(md, &th))
		testing.expect_value(t, draw_wrap(quads, md, 400, &th, wi), measure(md, &th))
		code_wrap_toggle(keys[2])
	}
}

// The same untagged and empty blocks, wrapped, in a message with no journal id.
@(test)
test_code_wrap_without_language_or_text :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	th := theme_dark()
	quads := make([]Quad, 20000)
	defer delete(quads)
	wi := new(Words_Interact)
	defer free(wi)
	m := Store_Message{}
	g_code_wrap_text = code_wrap_text_key("", &m)
	defer g_code_wrap_text = 0
	long := strings.repeat("word ", 200, context.temp_allocator)
	for md in ([?]string{
		"```\nplain\n```", "```   \nplain\n```", "~~~\nplain\n~~~", "```\nplain", "```\n\n```", "```\n```", "```", "```\n\n\na\n\n\nb\n\n```",
		"```\r\na\r\n\r\nb\r\n```", "- item\n\n  ```\n  a\n\n  b\n  ```", "```diff\n\n+a\n\n```",
		strings.concatenate({"```\n\n", long, "\n\n```"}, context.temp_allocator),
	}) {
		h := draw_wrap(quads, md, 400, &th, wi, mx = 200, my = 60)
		testing.expectf(t, h == words_layout_or_draw_whole(nil, md, false, 0, 0, 400, size_metrics(.Default), &th, false, "Copy", "Copied", -1, -1, true), "%q: measured as drawn", md)
	}
	key := code_wrap_key(0)
	testing.expect_value(t, code_block_rows(key, []string{"", "", ""}, 12, 400), 3)
	testing.expect_value(t, code_block_rows(key, []string{}, 12, 400), 0)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 2000, 2000}}
	words_code_rows(&dl, Rect{0, 0, 600, 80}, "", []string{"", "a", "", ""}, 12, 20, &th, -1, -1, true, wi, nil, 1, key)
}
