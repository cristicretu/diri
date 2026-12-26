package diri

import "base:runtime"
import "core:strings"
import "core:testing"

// Copying from a reply gives back the Markdown it was written in, however it was wrapped on screen.

@(private = "file")
WC_REPLY :: `Looked at **the bakery**. What it does is worth a study, both for why the mornings sell out and for the *huge* gap hidden in the afternoon count.

## The numbers right now

- **Loaves:** 1,200 (300 orders, all from [the shop](https://example.com/a_b))
- Best sellers, all of them out of the oven before seven and gone by the time it is nine:
  - Dec 23, ` + "`rye with seeds`" + ` with 410 sold
  - Dec 26, ***plum cake* in small** tins
- [x] Read https://example.com/x too

1. Bake the second batch at noon, then put a sign outside that says when it will be ready
2. Post it

   ` + "```sh" + `
   npm i thing

     --indented
   ` + "```" + `

3. Rest

> People come back for bread that is ~~good~~ warm, says everyone who has ever sold any of it.
>
> - even this one

| Bread | Sold | Note |
| --- | ---: | :---: |
| sourdough, the one with the dark crust on top | 3,523 | ` + "`a \\| b`" + ` |
| rye | 2,491 | **bold** move |

---

### Last

Press <kbd>K</kbd> for $x^2$ now.`

@(private = "file")
wc_draw :: proc(wi: ^Words_Interact, src: string, w: f32, sel: ^Words_Selection, wide := Words_Wide{}, x: f32 = 100) {
	th := theme_dark()
	quads := make([]Quad, 40000, context.temp_allocator)
	vp := Rect{0, 0, x + w + 100, 6000}
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = vp}
	words_interact_reset(wi, 0, vp)
	_ = words_layout_or_draw_whole(&dl, src, false, x, 20, w, size_metrics(.Default), &th, false, "Copy", "Copied", -1, -1, true, wi, sel, true, nil, wide)
}

@(private = "file")
wc_all :: proc() -> Words_Selection {
	return {active = true, ax = -1e6, ay = -1e6, fx = 1e6, fy = 1e6}
}

@(private = "file")
wc_copy :: proc(wi: ^Words_Interact, src: string, w: f32, sel: ^Words_Selection) -> string {
	wc_draw(wi, src, w, sel)
	return words_markdown_runs(wi.runs[:wi.run_count], sel)
}

// From the first run with `a` in it to the end of the last with `b`.
@(private = "file")
wc_span :: proc(t: ^testing.T, wi: ^Words_Interact, src: string, w: f32, a, b: string) -> string {
	wc_draw(wi, src, w, nil)
	from, to: ^Words_Text_Run
	for &r in wi.runs[:wi.run_count] {
		if from == nil && strings.contains(r.text, a) do from = &r
		if from != nil && strings.contains(r.text, b) do to = &r
	}
	if !testing.expectf(t, from != nil && to != nil, "%q and %q are drawn", a, b) do return ""
	sel := Words_Selection{active = true, ax = from.r.x + 0.2, ay = from.y_doc + 9, fx = to.r.x + measure_text(to.text, to.size_pt, to.style) + 0.5, fy = to.y_doc + 9}
	return wc_copy(wi, src, w, &sel)
}

@(test)
test_words_copy_is_the_markdown :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	wi := new(Words_Interact)
	defer free(wi)
	defer runtime.arena_destroy(&wi.over)
	for w in ([]f32{260, 420, 900}) {
		sel := wc_all()
		testing.expectf(t, wc_copy(wi, WC_REPLY, w, &sel) == WC_REPLY, "at %.0f:\n%s", w, wc_copy(wi, WC_REPLY, w, &sel))
	}
	// Right to left goes through a layout of its own.
	rtl := "## כותרת\n\nשלום **עולם** זה משפט ארוך מספיק כדי להישבר על פני כמה שורות עם `code` בתוכו.\n\n- אחד\n- שתיים"
	sel := wc_all()
	testing.expect_value(t, wc_copy(wi, rtl, 200, &sel), rtl)
}

@(test)
test_words_copy_parts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	wi := new(Words_Interact)
	defer free(wi)
	defer runtime.arena_destroy(&wi.over)
	SRC :: "One **bold words** and `npm run dev` in a sentence that is long enough to wrap a few times here.\n\n# Title of that\n\n- first item\n- second item\n\n```sh\nls\n\npwd\n```\n\n| A | B |\n| --- | --- |\n| one | two |\n| three | four |\n"
	// One style, one place: bare.
	testing.expect_value(t, wc_span(t, wi, SRC, 260, "bold", "words"), "bold words")
	testing.expect_value(t, wc_span(t, wi, SRC, 260, "npm run dev", "npm run dev"), "npm run dev")
	testing.expect_value(t, wc_span(t, wi, SRC, 260, "Title", "that"), "Title of that")
	testing.expect_value(t, wc_span(t, wi, SRC, 260, "ls", "pwd"), "ls\n\npwd")
	testing.expect_value(t, wc_span(t, wi, SRC, 260, "sentence", "here."), "sentence that is long enough to wrap a few times here.")
	// More than that: Markdown.
	testing.expect_value(t, wc_span(t, wi, SRC, 260, "words", "npm run dev"), "**words** and `npm run dev`")
	testing.expect_value(t, wc_span(t, wi, SRC, 260, "here.", "Title"), "here.\n\n# Title")
	testing.expect_value(t, wc_span(t, wi, SRC, 260, "Title", "second"), "# Title of that\n\n- first item\n- second")
	testing.expect_value(t, wc_span(t, wi, SRC, 260, "item", "second"), "item\n\n- second") // from the middle of an item
	testing.expect_value(t, wc_span(t, wi, SRC, 260, "two", "four"), "| | two |\n| --- | --- |\n| three | four |")
}

@(test)
test_words_copy_wide_table_is_whole :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	wi := new(Words_Interact)
	defer free(wi)
	defer runtime.arena_destroy(&wi.over)
	SRC :: "| One column here | Two column here | Three column here | Four column here |\n| --- | --- | --- | --- |\n| some words that take room | more words that take room | even more words in it | the last words |"
	wc_draw(wi, SRC, 300, nil)
	for r in wi.runs[:wi.run_count] do testing.expect(t, !r.hidden, "nothing selected: only what shows is recorded")
	sel := wc_all()
	testing.expect_value(t, wc_copy(wi, SRC, 300, &sel), SRC)
}

@(test)
test_words_copy_sent_message :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	wi := new(Words_Interact)
	defer free(wi)
	defer runtime.arena_destroy(&wi.over)
	th := theme_dark()
	quads := make([]Quad, 4000, context.temp_allocator)
	vp := Rect{0, 0, 600, 600}
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = vp}
	MSG :: "a typed line that is long enough to wrap in its bubble\nand a second line"
	words_interact_reset(wi, 0, vp)
	_, _ = user_text_layout(&dl, MSG, 20, 20, 180, 14, 20, th.text, &th, wi)
	sel := wc_all()
	testing.expect_value(t, words_markdown_runs(wi.runs[:wi.run_count], &sel), MSG)
}

@(test)
test_words_copy_html :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, words_html("Just words.\n\nAnd more."), "")
	META :: `<meta charset="utf-8">`
	testing.expect_value(t, words_html("## A & B\n\n**b** [x](https://a.b/?c=1&d) [f](src/a.odin)"), META + `<h2>A &amp; B</h2><p><strong>b</strong> <a href="https://a.b/?c=1&amp;d">x</a> f</p>`)
	testing.expect_value(t, words_html("- a\n  - b\n- c\n\n3. d\n\n> q"), META + `<ul><li>a<ul><li>b</li></ul></li><li>c</li></ul><ol start="3"><li>d</li></ol><blockquote><p>q</p></blockquote>`)
	testing.expect_value(t, words_html("```\na <b>\nc\n```"), META + "<pre><code>a &lt;b&gt;\nc</code></pre>")
	testing.expect_value(t, words_html("| A |\n|---|\n| `x` |"), META + "<table><tr><th>A</th></tr><tr><td><code>x</code></td></tr></table>")
}

// The reply from the report: out of the chat, into a note.
@(test)
test_words_copy_into_a_note :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	wi := new(Words_Interact)
	defer free(wi)
	defer runtime.arena_destroy(&wi.over)
	sel := wc_all()
	md := wc_copy(wi, WC_REPLY, 300, &sel)
	ed := Note_Editor_State{active_block_idx = -1, hovered_block_idx = -1, drag_src_idx = -1, drag_drop_idx = -1, copied_code_idx = -1, loaded = true}
	note_doc_init(&ed.doc, "wc-note", "Bakery", "")
	defer note_editor_free_ui(&ed)
	defer note_doc_destroy(&ed.doc)
	testing.expect(t, note_paste_unfocused(&ed, md, false, 1))
	K :: Note_Block_Kind
	want := [?]K{.Paragraph, .Heading_2, .Bulleted_List, .Bulleted_List, .Bulleted_List, .Bulleted_List, .Todo_Item, .Numbered_List, .Numbered_List, .Code_Block, .Numbered_List, .Quote, .Table, .Divider, .Heading_3, .Paragraph}
	if testing.expect_value(t, len(ed.doc.blocks), len(want)) do for k, i in want do testing.expectf(t, ed.doc.blocks[i].kind == k, "block %d is %v, not %v", i, ed.doc.blocks[i].kind, k)
	testing.expect_value(t, ed.doc.blocks[4].indent, 1)
	testing.expect_value(t, ed.doc.blocks[9].text, "npm i thing\n\n  --indented")

	// Plain lines stay lines.
	testing.expect(t, note_paste_unfocused(&ed, "one line\nanother\n\nthird", false, 2))
	n := len(ed.doc.blocks)
	testing.expect_value(t, n, len(want) + 3)
	testing.expect_value(t, ed.doc.blocks[n - 2].text, "another")
}

@(test)
test_terminal_copy_joins_wrapped_rows :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	defer free_all(context.temp_allocator)
	for whole in ([]bool{true, false}) { // the fast writers, and a byte at a time
		ts := term_session_create(20, 5)
		defer term_session_destroy(ts)
		feed :: proc(ts: ^Term_Session, s: string, whole: bool) {
			b := transmute([]u8)s
			if whole do term_feed(ts, b)
			else do for i in 0 ..< len(b) do term_feed(ts, b[i:i + 1])
		}
		all :: proc(ts: ^Term_Session) -> string {
			term_select_all(ts)
			return term_extract_selected_text(ts)
		}
		LONG :: "one sentence that is wrapped by the terminal over a few rows, not broken by it"
		feed(ts, LONG + "\r\nnext\r\n", whole)
		testing.expect_value(t, strings.trim_right_space(all(ts)), LONG + "\nnext") // half of it is history by now
		feed(ts, "\x1b[2J\x1b[3J\x1b[H12345678901234567890\r\nfull row above", whole)
		testing.expect_value(t, all(ts), "12345678901234567890\nfull row above")
		feed(ts, "\x1b[2J\x1b[Hexactly nineteen ch. and on", whole) // the space lies on the edge
		testing.expect_value(t, all(ts), "exactly nineteen ch. and on")
		feed(ts, "\x1b[2J\x1b[H1234567890123456789漢字 é", whole) // a wide one that did not fit
		testing.expect_value(t, all(ts), "1234567890123456789漢字 é")

		// As another app window is shown it.
		b := term_session_create(20, 5)
		defer term_session_destroy(b)
		snap: [dynamic]u8
		defer delete(snap)
		dterm_snapshot_encode(ts, &snap, TERM_MAX_HYPERLINKS, true)
		testing.expect(t, dterm_snapshot_apply(b, snap[:]))
		testing.expect_value(t, all(b), "1234567890123456789漢字 é")

		// Printed over, the row ends where it says.
		feed(ts, "\x1b[H\x1b[2Kshort", whole)
		testing.expect(t, strings.has_prefix(all(ts), "short\n"))
	}
}
