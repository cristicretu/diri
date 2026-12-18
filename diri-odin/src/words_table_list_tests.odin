package diri

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

// Lists and line breaks written as inline HTML inside table cells (words_parse_cell_into,
// words_layout_or_draw_cell).

@(private = "file")
TL_SAMPLE :: "| Area | Rules |\n|---|---|\n| Sync | Before: <UL> <li>A change fires no `x/update`, so a sweep is **needed**.</li>  \t<li>One change fires several.</li></ul> after |\n"

// A cell as a copy reads: a line per item with "- " or "N. " for its marker, `code` in backticks.
@(private = "file")
tl_cell :: proc(md: string, ci: int, streaming := false) -> string {
	doc := words_parse(md, streaming, context.temp_allocator)
	if ci >= len(doc.table_cell_spans) do return "<no cell>"
	sr := doc.table_cell_spans[ci]
	sb := strings.builder_make(context.temp_allocator)
	for sp in doc.spans[sr.start:sr.start + sr.count] {
		if sp.item > 0 {
			strings.write_byte(&sb, '\n')
			for _ in 1 ..< int(sp.item) - 1 do strings.write_string(&sb, "  ")
			if sp.mark < 0 do strings.write_string(&sb, "- ")
			else if sp.mark > 0 do fmt.sbprintf(&sb, "%d. ", sp.mark)
			continue
		}
		if .Code in sp.flags do strings.write_byte(&sb, '`')
		strings.write_string(&sb, sp.text)
		if .Code in sp.flags do strings.write_byte(&sb, '`')
	}
	return strings.to_string(sb)
}

@(private = "file")
tl_row :: proc(cell: string) -> string {
	return strings.concatenate({"| A | B |\n|---|---|\n| x | ", cell, " |\n"}, context.temp_allocator)
}

@(test)
test_words_table_cell_html_lists_parse :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// The sample: case, whitespace between tags, text before and after, inline markdown in items.
	testing.expect_value(t, tl_cell(TL_SAMPLE, 3), "Before:\n- A change fires no `x/update`, so a sweep is needed.\n- One change fires several.\nafter")
	doc := words_parse(TL_SAMPLE, false, context.temp_allocator)
	sr := doc.table_cell_spans[3]
	bold := false
	for sp in doc.spans[sr.start:sr.start + sr.count] do if .Bold in sp.flags && sp.text == "needed" do bold = true
	testing.expect(t, bold, "bold inside an item")

	cases := [][2]string{
		{"<ul><li>a</li><li>b</li></ul>", "\n- a\n- b"},
		{"<ol><li>one</li><li>two</li></ol>", "\n1. one\n2. two"},
		{"<OL START=\"3\"><li>c</li><li>d</li></OL>", "\n3. c\n4. d"},
		{"<ol start=7><li>g</li></ol>", "\n7. g"},
		{"<ol start=\"x\"><li>a</li></ol>", "\n1. a"},
		{"<ul><li>a<ul><li>b</li></ul>c</li><li>d</li></ul>", "\n- a\n  - b\nc\n- d"},
		{"<ul><li>1<ul><li>2<ul><li>3<ul><li>4</li></ul></li></ul></li></ul></li></ul>", "\n- 1\n  - 2\n    - 3\n    - 4"},
		{"<li>stray</li>", "\n- stray"},
		{"<ul><li>open item", "\n- open item"},
		{"</ul>text", "text"},
		{"<ul><li>a</li></ul><ul><li>b</li></ul>", "\n- a\n- b"},
		{"<li><kbd>⌘</kbd> and [docs](https://x.example) *it*</li>", "\n- ⌘ and docs it"},
		{"a<br>b<BR/>c<br />d</br>e", "a\nb\nc\nd\ne"},
		{"a <br> b<br>", "a\nb"},
		{"<ul><li>a</li></ul><br>after", "\n- a\n\nafter"},
		// A break before a list tag ends its line and adds no empty one; a second break does.
		{"x<br><ul><li>y<br></li><li>z</li></ul>", "x\n- y\n- z"},
		{"x<br><br><ul><li>y</li></ul>", "x\n\n- y"},
		{"<ul><li>a</li></ul><br><ul><li>b</li></ul>", "\n- a\n\n- b"},
		// Each line is its own text: links, prices and globs do not run into the next.
		{"https://a.example<br>https://b.example", "https://a.example\nhttps://b.example"},
		{"$5<br>$6", "$5\n$6"},
		{"* a<br>* b", "* a\n* b"},
		{"<ul><li>src/*.ts</li><li>lib/*.js</li></ul>", "\n- src/*.ts\n- lib/*.js"},
		{"**a `<br>` b<br>c**", "a `<br>` b\nc"},
		// Left alone: code, escapes, other tags and angle brackets.
		{"`<ul><li>x</li></ul>` and ``a <br> b``", "`<ul><li>x</li></ul>` and `a <br> b`"},
		{"\\<br> stays", "<br> stays"},
		{"Vec<T> and a < b, <div>x</div>, <li", "Vec<T> and a < b, <div>x</div>, <li"},
		{"<ul class=\"x\"><li data-a=\"1\">a</li></ul>", "\n- a"},
		{"<br/ >, <ul/>, </li x>", "\n, <ul/>, </li x>"},
	}
	for c in cases {
		testing.expectf(t, tl_cell(tl_row(c[0]), 3) == c[1], "%q -> %q, want %q", c[0], tl_cell(tl_row(c[0]), 3), c[1])
	}

	// Formatting runs across a break.
	Run :: struct {
		cell, want: string,
		flags:      Words_Inline_Flags,
		url:        string,
	}
	for c in ([]Run{
		{"**Title<br>Sub**", "Title\nSub", {.Bold}, ""},
		{"**Title<br>**", "Title", {.Bold}, ""},
		{"~~a<br/>b~~", "a\nb", {.Strike}, ""},
		{"[a<br>b](https://x.example)", "a\nb", {.Link}, "https://x.example"},
		{"<ul><li>*a<br>b*</li></ul>", "\n- a\nb", {.Italic}, ""},
	}) {
		testing.expect_value(t, tl_cell(tl_row(c.cell), 3), c.want)
		rdoc := words_parse(tl_row(c.cell), false, context.temp_allocator)
		rsr := rdoc.table_cell_spans[3]
		for sp in rdoc.spans[rsr.start:rsr.start + rsr.count] do if sp.text != "\n" {
			testing.expectf(t, sp.flags == c.flags && sp.url == c.url, "%q: %q has %v %q", c.cell, sp.text, sp.flags, sp.url)
		}
	}

	// Outside a table nothing changes: a paragraph keeps its tags as text.
	pdoc := words_parse("a<br>b <ul><li>c</li></ul>", false, context.temp_allocator)
	joined := strings.builder_make(context.temp_allocator)
	for sp in pdoc.spans do strings.write_string(&joined, sp.text)
	testing.expect_value(t, strings.to_string(joined), "a<br>b <ul><li>c</li></ul>")
	for sp in pdoc.spans do testing.expect_value(t, sp.item, u8(0))
}

// Every prefix of a streaming row parses and lays out, never shows a tag's text, and once the
// cell has become a list it stays one.
@(test)
test_words_table_cell_html_lists_streaming :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	th := theme_dark()
	md := TL_SAMPLE + "| Two | a<br/>b <ol start=\"2\"><li>x</li><li>y</li></ol> |\n"
	prev_items := 0
	for n in 1 ..= len(md) {
		if n < len(md) && (md[n] & 0xC0) == 0x80 do continue // mid character
		doc := words_parse(md[:n], true, context.temp_allocator)
		items := 0
		for &blk in doc.blocks do if blk.kind == .Table {
			for ci in blk.cell_start ..< blk.cell_start + blk.table_cols * blk.table_rows {
				sr := doc.table_cell_spans[ci]
				for sp in doc.spans[sr.start:sr.start + sr.count] {
					if sp.item > 0 && sp.mark != 0 do items += 1
					if .Code in sp.flags do continue
					testing.expectf(t, strings.index_byte(sp.text, '<') < 0, "prefix %d shows %q", n, sp.text)
				}
			}
		}
		testing.expectf(t, items >= prev_items, "prefix %d: %d list items after %d", n, items, prev_items)
		prev_items = items
		_ = words_layout_or_draw_whole(nil, md[:n], true, 0, 0, 360, size_metrics(.Default), &th, false, "Copy", "Copied", -1, -1, true)
		free_all(context.temp_allocator)
	}
	testing.expect_value(t, tl_cell(md, 5), "a\nb\n2. x\n3. y")
	// Done streaming, a cell that ends in what looks like a tag keeps it.
	testing.expect_value(t, tl_cell(tl_row("a <li"), 3, false), "a <li")
	testing.expect_value(t, tl_cell(tl_row("a <li"), 3, true), "a")
	testing.expect_value(t, tl_cell("| A |\n|---|\n| a <l", 1, true), "a")
	testing.expect_value(t, tl_cell("| A |\n|---|\n| a < b", 1, true), "a < b")
}

@(private = "file")
tl_draw :: proc(quads: []Quad, md: string, w: f32, th: ^Theme, wi: ^Words_Interact, sel: ^Words_Selection = nil) -> f32 {
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 3000, 3000}}
	words_tables_frame_begin()
	if wi != nil do words_interact_reset(wi, 0, dl.clip)
	return words_layout_or_draw_whole(&dl, md, false, 0, 0, w, size_metrics(.Default), th, false, "Copy", "Copied", -1, -1, true, wi, sel)
}

@(private = "file")
tl_run :: proc(wi: ^Words_Interact, text: string) -> (Words_Text_Run, bool) {
	for r in wi.runs[:wi.run_count] do if r.text == text do return r, true
	return {}, false
}

@(test)
test_words_table_cell_html_lists_layout_copy_find :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu) // drawing shares the glyph atlas with the tests that compare pixels
	defer free_all(context.temp_allocator)
	if measure_text("a", 12, .Regular) <= 0 do return // no fonts off macOS without a window
	th := theme_dark()
	quads := make([]Quad, 8192, context.temp_allocator)
	wi := new(Words_Interact, context.temp_allocator)
	sm := size_metrics(.Default)

	for w in ([]f32{300, 420, 900}) {
		h := tl_draw(quads, TL_SAMPLE, w, &th, wi)
		testing.expectf(t, h == words_layout_or_draw_whole(nil, TL_SAMPLE, false, 0, 0, w, sm, &th, false, "Copy", "Copied", -1, -1, true), "w %.0f: measured as drawn", w)
	}

	// Narrow: items wrap under their own text, right of the marker, on lines of their own.
	_ = tl_draw(quads, TL_SAMPLE, 300, &th, wi)
	before, ok0 := tl_run(wi, "Before:")
	a, ok1 := tl_run(wi, "A")
	one, ok2 := tl_run(wi, "One")
	after, ok3 := tl_run(wi, "after")
	testing.expect(t, ok0 && ok1 && ok2 && ok3, "cell text recorded")
	testing.expectf(t, abs(a.r.x - (before.r.x + WORDS_CELL_GUTTER)) < 0.5, "item text sits a gutter in (%.1f vs %.1f)", a.r.x, before.r.x)
	testing.expectf(t, abs(one.r.x - a.r.x) < 0.5 && abs(after.r.x - before.r.x) < 0.5, "items line up; text after the list goes back")
	testing.expect(t, before.y_doc < a.y_doc && a.y_doc < one.y_doc && one.y_doc < after.y_doc, "a line each")
	wrapped := false
	for r in wi.runs[:wi.run_count] {
		if r.y_doc > a.y_doc + 1 && r.y_doc < one.y_doc - 1 {
			wrapped = true
			testing.expectf(t, r.r.x >= a.r.x - 0.5, "wrapped item line %q hangs under its text (%.1f < %.1f)", r.text, r.r.x, a.r.x)
		}
	}
	testing.expect(t, wrapped, "the first item wraps at 300")
	for r in wi.runs[:wi.run_count] do testing.expectf(t, strings.index_byte(r.text, '<') < 0, "run shows %q", r.text)

	// Copy: the cell's text with a line per item, no tags and no markers (as a list in a reply).
	_ = tl_draw(quads, TL_SAMPLE, 900, &th, wi)
	before, _ = tl_run(wi, "Before:")
	after, _ = tl_run(wi, "after")
	sel := Words_Selection{active = true, ax = before.r.x - 1, ay = before.y_doc + 2, fx = after.r.x + after.r.w, fy = after.y_doc + after.r.h - 2}
	_ = tl_draw(quads, TL_SAMPLE, 900, &th, wi, &sel)
	testing.expect_value(t, words_extract_selected_text(wi, &sel), "Before:\nA change fires no x/update, so a sweep is needed.\nOne change fires several.\nafter")

	// Find: what the chat counts equals what it can highlight in the drawn runs.
	plain := find_plain_md(TL_SAMPLE)
	testing.expect(t, strings.index_byte(plain, '<') < 0, "find text has no tags")
	for q in ([]string{"change", "fires", "Before", "several. after", "<li>"}) {
		qr := make([dynamic]rune, context.temp_allocator)
		find_fold_query(q, &qr)
		pieces := make([dynamic]Find_Piece, context.temp_allocator)
		testing.expectf(t, find_count(plain, qr[:]) == find_pieces(wi.runs[:wi.run_count], qr[:], 0, &pieces), "%q: counted as highlighted", q)
	}

	// Right to left: the marker sits on the right and the text ends left of it.
	rtl_md := "| כלל |\n|---|\n| <ul><li>שלום עולם</li><li>עוד שורה</li></ul> |\n"
	tw := tl_draw(quads, rtl_md, 400, &th, wi)
	testing.expect(t, tw == words_layout_or_draw_whole(nil, rtl_md, false, 0, 0, 400, sm, &th, false, "Copy", "Copied", -1, -1, true), "rtl measured as drawn")
	for r in wi.runs[:wi.run_count] {
		if r.text == "עולם" || r.text == "שורה" || r.text == "שלום" || r.text == "עוד" {
			testing.expectf(t, r.r.x + r.r.w <= 400 - 12 - WORDS_CELL_GUTTER + 1.0, "%q ends left of the marker (%.1f)", r.text, r.r.x + r.r.w)
		}
	}

	// A long number widens the gutter instead of being cut.
	long_md := "| A |\n|---|\n| <ol start=\"100\"><li>item</li></ol> |\n"
	lh := tl_draw(quads, long_md, 400, &th, wi)
	testing.expect(t, lh == words_layout_or_draw_whole(nil, long_md, false, 0, 0, 400, sm, &th, false, "Copy", "Copied", -1, -1, true), "long number measured as drawn")
	item, ok4 := tl_run(wi, "item")
	testing.expectf(t, ok4 && item.r.x >= 12 + measure_text("100.", sm.body_pt - 1.5, .Regular), "room for 100. (%.1f)", item.r.x)

	// A wide table with a list cell still reaches past the column and measures as drawn.
	wide_md := "| A | B | C | D | E |\n|---|---|---|---|---|\n| one two three four | <ol><li>first item text here</li><li>second item text</li></ol> | five six seven | eight nine ten eleven | <ul><li>x</li></ul>a<br>b |\n"
	wh := tl_draw(quads, wide_md, 320, &th, wi)
	testing.expect(t, wh == words_layout_or_draw_whole(nil, wide_md, false, 0, 0, 320, sm, &th, false, "Copy", "Copied", -1, -1, true), "wide measured as drawn")
}
