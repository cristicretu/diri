package diri

import "core:fmt"
import "core:strings"

// A selection in a reply, copied as the Markdown it was written in.
//
// Every run remembers its block and marks (Words_Text_Run). Text taken from one place, all in one style
// (a word, a command, lines of code), is copied bare. Anything more is Markdown: paragraphs whole,
// however they were wrapped on screen, with their headings, lists, tables, bold and links.

@(private = "file")
Pick :: struct {
	run:   ^Words_Text_Run,
	text:  string,
	first: bool, // from the very start of the run
}

@(private = "file")
Mark :: enum u8 {
	Link,
	Bold,
	Italic,
	Strike,
}

words_markdown_runs :: proc(runs: []Words_Text_Run, sel: ^Words_Selection, allocator := context.temp_allocator) -> string {
	if sel == nil || !sel.active do return ""
	picks := make([dynamic]Pick, 0, 64, context.temp_allocator)
	for &r in runs {
		b0, b1, _, _, hit := words_run_sel_slice(&r, sel)
		if hit do append(&picks, Pick{&r, r.text[b0:b1], b0 == 0})
	}
	if len(picks) == 0 do return ""

	one, plain := true, true
	a := picks[0].run
	for p in picks[1:] {
		one &&= pick_same_block(a, p.run) && a.cell == p.run.cell
		plain &&= p.run.flags == a.flags && p.run.url == a.url
	}
	if one && (plain || a.code_line > 0) do return words_extract_runs(runs, sel, allocator)

	sb := strings.builder_make(allocator)
	if one {
		pick_inline(&sb, picks[:], "\n")
		return strings.to_string(sb)
	}

	lists: [16]struct {
		level, col: int, // where the text of the last item this deep begins
	}
	n_lists := 0
	prev: ^Words_Run_Block
	prev_item := false
	for i := 0; i < len(picks); {
		j := i + 1
		for j < len(picks) && pick_same_block(picks[i].run, picks[j].run) do j += 1
		g := picks[i:j]
		b := &g[0].run.block
		// From the middle of a heading or an item on, its mark is not part of what was selected.
		cut := i == 0 && !(g[0].first && g[0].run.start == .Open)
		item := b.kind == .List_Item && !cut
		i = j

		if prev != nil && prev.quote_depth != b.quote_depth && b.quote_bar_indent == 0 do n_lists = 0
		level := int(b.list_indent) + (b.kind == .List_Item ? int(b.level) : 0)
		for n_lists > 0 && lists[n_lists - 1].level >= level do n_lists -= 1
		indent := n_lists > 0 ? lists[n_lists - 1].col : 0

		quote := strings.repeat("> ", int(b.quote_depth), context.temp_allocator)
		pad := strings.repeat(" ", indent, context.temp_allocator)
		lead := strings.concatenate(b.quote_bar_indent > 0 ? {pad, quote} : {quote, pad}, context.temp_allocator)

		if prev != nil {
			strings.write_byte(&sb, '\n')
			between := b.quote_bar_indent == 0 ? strings.repeat("> ", int(min(prev.quote_depth, b.quote_depth)), context.temp_allocator) : ""
			between = strings.trim_right_space(between)
			same_list := item && prev_item && prev.quote_depth == b.quote_depth && (prev.ordered == b.ordered || prev.level != b.level)
			if !same_list do fmt.sbprintf(&sb, "%s\n", between)
			if b.rule do fmt.sbprintf(&sb, "%s---\n%s\n", len(between) > 0 ? quote : "", between)
		}
		prev, prev_item = b, item

		body := strings.builder_make(context.temp_allocator)
		mark := ""
		switch {
		case g[0].run.code_line > 0:
			code := pick_code(g)
			fence := pick_ticks(code, 3)
			fmt.sbprintf(&body, "%s%s\n%s\n%s", fence, b.lang, code, fence)
		case b.kind == .Table:
			pick_table(&body, g)
		case b.kind == .Math_Block:
			fmt.sbprintf(&body, "$$\n%s\n$$", g[0].text)
		case b.kind == .Heading:
			if !cut do fmt.sbprintf(&body, "%s ", strings.repeat("#", clamp(int(b.level), 1, 6), context.temp_allocator))
			pick_inline(&body, g, " ")
		case b.kind == .Footnote_Def:
			if !cut do fmt.sbprintf(&body, "[^%s]: ", b.lang)
			pick_inline(&body, g, " ")
		case:
			if item {
				mark = b.ordered ? fmt.tprintf("%d. ", b.num) : "- "
				if n_lists < len(lists) {
					lists[n_lists] = {level, indent + len(mark)}
					n_lists += 1
				}
				if b.task_state >= 0 do strings.write_string(&body, b.task_state == 1 ? "[x] " : "[ ] ")
				if b.item_heading > 0 do fmt.sbprintf(&body, "%s ", strings.repeat("#", int(b.item_heading), context.temp_allocator))
			}
			pick_inline(&body, g, "  \n")
		}

		rest := strings.to_string(body)
		for first := true; first || len(rest) > 0; first = false {
			nl := strings.index_byte(rest, '\n')
			line := nl < 0 ? rest : rest[:nl]
			rest = nl < 0 ? "" : rest[nl + 1:]
			if !first do strings.write_byte(&sb, '\n')
			strings.write_string(&sb, len(line) > 0 ? lead : strings.trim_right_space(lead))
			if first do strings.write_string(&sb, mark)
			else if len(line) > 0 do for _ in 0 ..< len(mark) do strings.write_byte(&sb, ' ')
			strings.write_string(&sb, line)
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
pick_same_block :: proc(a, b: ^Words_Text_Run) -> bool {
	return a.block.set == b.block.set && a.block.kind == b.block.kind && abs(a.block.y - b.block.y) < 0.5
}

@(private = "file")
pick_breaks :: proc(a, b: ^Words_Text_Run) -> bool {
	return b.start != .Wrap && !b.cont && abs(b.y_doc - a.y_doc) > 8.0
}

// A run of backticks longer than any in `s`, at least `least`.
@(private = "file")
pick_ticks :: proc(s: string, least: int) -> string {
	most, n := 0, 0
	for c in transmute([]u8)s {
		n = c == '`' ? n + 1 : 0
		most = max(most, n)
	}
	return strings.repeat("`", most >= least ? most + 1 : least, context.temp_allocator)
}

// Lines of code, with the blank ones between them: those have no run.
@(private = "file")
pick_code :: proc(g: []Pick) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for p, i in g {
		if i > 0 && !p.run.cont do for _ in g[i - 1].run.code_line ..< p.run.code_line do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, p.text)
	}
	return strings.to_string(sb)
}

@(private = "file")
pick_has :: proc(p: Pick, m: Mark) -> bool {
	switch m {
	case .Link:   return .Link in p.run.flags && len(p.run.url) > 0 && p.run.text != p.run.url // an address is its own link
	case .Bold:   return .Bold in p.run.flags
	case .Italic: return .Italic in p.run.flags
	case .Strike: return .Strike in p.run.flags
	}
	return false
}

// The text of one block with its marks. `brk`: what a line break in it becomes.
@(private = "file")
pick_inline :: proc(sb: ^strings.Builder, g: []Pick, brk: string) {
	MARKS :: [Mark]string{.Link = "[", .Bold = "**", .Italic = "*", .Strike = "~~"}
	marks := MARKS
	open: [len(Mark)]Mark
	n := 0
	url := ""
	space := "" // held back: a mark closes before it and opens after it

	close_to :: proc(sb: ^strings.Builder, open: []Mark, n: ^int, to: int, url: string, marks: ^[Mark]string) {
		for n^ > to {
			n^ -= 1
			m := open[n^]
			if m == .Link do fmt.sbprintf(sb, strings.index_any(url, " ()") >= 0 ? "](<%s>)" : "](%s)", url)
			else do strings.write_string(sb, marks[m])
		}
	}

	for i := 0; i < len(g); i += 1 {
		p := g[i]
		if i > 0 && pick_breaks(g[i - 1].run, p.run) {
			close_to(sb, open[:], &n, 0, url, &marks)
			strings.write_string(sb, brk)
			space = ""
		}
		keep := 0
		for keep < n && pick_has(p, open[keep]) && (open[keep] != .Link || p.run.url == url) do keep += 1
		close_to(sb, open[:], &n, keep, url, &marks)

		code := .Code in p.run.flags
		if !code && len(strings.trim_space(p.text)) == 0 {
			space = strings.concatenate({space, p.text}, context.temp_allocator)
			continue
		}
		strings.write_string(sb, space)
		space = ""

		// The mark that lasts longest opens first, so the others close inside it.
		for {
			best: Mark
			most := 0
			for m in Mark {
				if !pick_has(p, m) do continue
				is_open := false
				for o in open[:n] do is_open ||= o == m
				if is_open do continue
				k := i
				for k < len(g) && pick_has(g[k], m) && (m != .Link || g[k].run.url == p.run.url) do k += 1
				if k - i > most do best, most = m, k - i
			}
			if most == 0 do break
			strings.write_string(sb, marks[best])
			if best == .Link do url = p.run.url
			open[n] = best
			n += 1
		}

		switch {
		case code:
			text := p.text
			for i + 1 < len(g) && g[i + 1].run.cont && (.Code in g[i + 1].run.flags) { // one span over several rows
				i += 1
				text = strings.concatenate({text, g[i].text}, context.temp_allocator)
			}
			t := pick_ticks(text, 1)
			gap := len(text) > 0 && (text[0] == '`' || text[len(text) - 1] == '`') ? " " : ""
			fmt.sbprintf(sb, "%s%s%s%s%s", t, gap, text, gap, t)
		case .Kbd in p.run.flags:
			fmt.sbprintf(sb, "<kbd>%s</kbd>", p.text)
		case .Math in p.run.flags:
			fmt.sbprintf(sb, "$%s$", p.text)
		case:
			strings.write_string(sb, p.text)
		}
	}
	close_to(sb, open[:], &n, 0, url, &marks)
}

// The selected cells. Those of the first and last row that were left out stay empty.
@(private = "file")
pick_table :: proc(sb: ^strings.Builder, g: []Pick) {
	lo, hi := g[0].run.col, g[0].run.col
	rows := 1
	align: [64]Words_Align
	for p, i in g {
		if i > 0 && p.run.cell.y0 != g[i - 1].run.cell.y0 do rows += 1
		lo, hi = min(lo, p.run.col), max(hi, p.run.col)
		if p.run.col < len(align) do align[p.run.col] = p.run.align
	}
	if rows > 1 do lo, hi = 0, max(hi, g[0].run.block.cols - 1)
	k := 0
	for row in 0 ..< rows {
		y0 := g[k].run.cell.y0
		strings.write_string(sb, row > 0 ? "\n|" : "|")
		for col in lo ..= hi {
			e := k
			for e < len(g) && g[e].run.cell.y0 == y0 && g[e].run.col == col do e += 1
			cell := strings.builder_make(context.temp_allocator)
			if e > k do pick_inline(&cell, g[k:e], "<br>")
			text := strings.trim_space(strings.to_string(cell))
			strings.write_byte(sb, ' ')
			for c, i in transmute([]u8)text {
				if c == '|' && (i == 0 || text[i - 1] != '\\') do strings.write_byte(sb, '\\') // code shows the one it was written with
				strings.write_byte(sb, c)
			}
			strings.write_string(sb, len(text) > 0 ? " |" : "|")
			k = e
		}
		if row > 0 do continue
		strings.write_string(sb, "\n|")
		for col in lo ..= hi do switch col < len(align) ? align[col] : .Left {
		case .Left:   strings.write_string(sb, " --- |")
		case .Center: strings.write_string(sb, " :---: |")
		case .Right:  strings.write_string(sb, " ---: |")
		}
	}
}

// ── On the clipboard ─────────────────────────────────────────────────────────

// Markdown on the clipboard, and beside it the same as rich text, which Mail, Notes, Docs or Slack take:
// without it they would show the marks. `typed`: a line break in it is meant (a sent message, a selection).
clip_set_markdown :: proc(md: string, typed := false) {
	if len(md) == 0 do return
	html := words_html(md, typed)
	diri_os_clipboard_set_rich(raw_data(md), i32(len(md)), raw_data(html), i32(len(html)))
}

// "" when there is nothing in it but plain text.
words_html :: proc(md: string, typed := false, allocator := context.temp_allocator) -> string {
	doc := words_parse(md, false, context.temp_allocator, typed)
	rich := false
	for b in doc.blocks do rich ||= b.kind != .Paragraph
	for s in doc.spans do rich ||= s.flags != {}
	if !rich do return ""
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `<meta charset="utf-8">`)
	html_blocks(&sb, &doc, typed)
	return strings.to_string(sb)
}

@(private = "file")
html_text :: proc(sb: ^strings.Builder, s: string) {
	for c in transmute([]u8)s do switch c {
	case '&':  strings.write_string(sb, "&amp;")
	case '<':  strings.write_string(sb, "&lt;")
	case '>':  strings.write_string(sb, "&gt;")
	case '"':  strings.write_string(sb, "&quot;")
	case '\n': strings.write_string(sb, "<br>")
	case:      strings.write_byte(sb, c)
	}
}

@(private = "file")
html_is_web :: proc(url: string) -> bool { // a path on this Mac leads nowhere in another app
	return strings.has_prefix(url, "https://") || strings.has_prefix(url, "http://") || strings.has_prefix(url, "mailto:")
}

@(private = "file")
html_spans :: proc(sb: ^strings.Builder, spans: []Words_Span) {
	TAGS :: [?]struct {f: Words_Inline_Flag, tag: string}{{.Bold, "strong"}, {.Italic, "em"}, {.Strike, "s"}, {.Code, "code"}, {.Kbd, "kbd"}, {.Footnote, "sup"}}
	tags := TAGS
	for s in spans {
		link := .Link in s.flags && html_is_web(s.url)
		if link {
			strings.write_string(sb, `<a href="`)
			html_text(sb, s.url)
			strings.write_string(sb, `">`)
		}
		for t in tags do if t.f in s.flags do fmt.sbprintf(sb, "<%s>", t.tag)
		if .Math in s.flags do strings.write_byte(sb, '$')
		html_text(sb, s.text)
		if .Math in s.flags do strings.write_byte(sb, '$')
		#reverse for t in tags do if t.f in s.flags do fmt.sbprintf(sb, "</%s>", t.tag)
		if link do strings.write_string(sb, "</a>")
	}
}

@(private = "file")
html_blocks :: proc(sb: ^strings.Builder, doc: ^Words_Doc, typed: bool) {
	List :: struct {
		level:   int,
		ordered: bool,
	}
	lists := make([dynamic]List, 0, 8, context.temp_allocator)
	quotes := 0
	close_lists :: proc(sb: ^strings.Builder, lists: ^[dynamic]List, level: int) {
		for len(lists) > 0 && lists[len(lists) - 1].level >= level {
			strings.write_string(sb, pop(lists).ordered ? "</li></ol>" : "</li></ul>")
		}
	}
	for &b in doc.blocks {
		spans := doc.spans[b.span_start:b.span_start + b.span_count]
		if int(b.quote_depth) != quotes {
			close_lists(sb, &lists, 0)
			for ; quotes < int(b.quote_depth); quotes += 1 do strings.write_string(sb, "<blockquote>")
			for ; quotes > int(b.quote_depth); quotes -= 1 do strings.write_string(sb, "</blockquote>")
		}
		if b.kind == .List_Item {
			level := int(b.list_indent) + int(b.level)
			close_lists(sb, &lists, level + 1)
			if n := len(lists); n > 0 && lists[n - 1].level == level && lists[n - 1].ordered == b.ordered {
				strings.write_string(sb, "</li>")
			} else {
				close_lists(sb, &lists, level)
				if b.ordered do fmt.sbprintf(sb, `<ol start="%d">`, b.order_num)
				else do strings.write_string(sb, "<ul>")
				append(&lists, List{level, b.ordered})
			}
			strings.write_string(sb, "<li>")
			if b.task_state >= 0 do strings.write_string(sb, b.task_state == 1 ? "☑ " : "☐ ")
			if b.item_heading > 0 do strings.write_string(sb, "<strong>")
			html_spans(sb, spans)
			if b.item_heading > 0 do strings.write_string(sb, "</strong>")
			continue
		}
		close_lists(sb, &lists, int(b.list_indent))
		switch b.kind {
		case .List_Item:
		case .Paragraph, .Blockquote:
			strings.write_string(sb, "<p>")
			html_spans(sb, spans)
			strings.write_string(sb, "</p>")
		case .Heading:
			fmt.sbprintf(sb, "<h%d>", b.level)
			html_spans(sb, spans)
			fmt.sbprintf(sb, "</h%d>", b.level)
		case .Footnote_Def:
			fmt.sbprintf(sb, "<p><sup>%s</sup> ", b.lang)
			html_spans(sb, spans)
			strings.write_string(sb, "</p>")
		case .Code_Fence, .Visual, .Mermaid:
			strings.write_string(sb, "<pre><code>")
			for l, i in doc.code_lines[b.line_start:b.line_start + b.line_count] {
				if i > 0 do strings.write_byte(sb, '\n')
				html_text(sb, l)
			}
			strings.write_string(sb, "</code></pre>")
		case .Math_Block:
			strings.write_string(sb, "<p>$$")
			html_text(sb, b.url)
			strings.write_string(sb, "$$</p>")
		case .Thematic_Break:
			strings.write_string(sb, "<hr>")
		case .Image:
			img := [1]Words_Span{{text = len(b.lang) > 0 ? b.lang : b.url, url = b.url, flags = {.Link}}}
			strings.write_string(sb, "<p>")
			html_spans(sb, img[:])
			strings.write_string(sb, "</p>")
		case .Details:
			strings.write_string(sb, "<p><strong>")
			html_text(sb, b.lang)
			strings.write_string(sb, "</strong></p>")
			body := words_parse(b.url, false, context.temp_allocator, typed)
			html_blocks(sb, &body, typed)
		case .Table:
			strings.write_string(sb, "<table>")
			for r in 0 ..< b.table_rows {
				strings.write_string(sb, "<tr>")
				for c in 0 ..< b.table_cols {
					sr := doc.table_cell_spans[b.cell_start + r * b.table_cols + c]
					strings.write_string(sb, r == 0 ? "<th>" : "<td>")
					html_spans(sb, doc.spans[sr.start:sr.start + sr.count])
					strings.write_string(sb, r == 0 ? "</th>" : "</td>")
				}
				strings.write_string(sb, "</tr>")
			}
			strings.write_string(sb, "</table>")
		}
	}
	close_lists(sb, &lists, 0)
	for _ in 0 ..< quotes do strings.write_string(sb, "</blockquote>")
}
