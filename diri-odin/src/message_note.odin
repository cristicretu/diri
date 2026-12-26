package diri

import "core:fmt"
import "core:strings"

// A note from the text selected in a chat ("Note" in the selection bar, message_actions.odin).
//
// What is selected are the words as drawn, without their Markdown. They are looked up in the message they
// came from, so headings, lists, code and tables are blocks of the note too. Words that can't be found
// there (a card, redacted text) go in as they read.

NOTE_TITLE_FROM_TEXT :: 60 // bytes

// Text of a message as it can be selected: a span, a line of code or a span of a table cell. A block
// without any (a divider, a picture) has one empty piece, so it isn't lost between two others.
@(private = "file")
Piece :: struct {
	doc:  ^Words_Doc, // nil: a line of a message sent as plain text
	blk:  int,        // in `doc`; of plain text, the line
	sub:  int,        // the span
	cell: int,        // a table's cell
	text: string,
}

@(private = "file")
At :: struct {
	piece, byte: i32,
}

@(private = "file")
Source :: struct {
	pieces: [dynamic]Piece,
	solid:  [dynamic]u8, // the text without its white space, which wraps differently on screen
	at:     [dynamic]At, // where each byte of `solid` is
}

@(private = "file")
is_space :: proc(b: u8) -> bool {return b == ' ' || (b >= '\t' && b <= '\r')}

@(private = "file")
add :: proc(s: ^Source, p: Piece) {
	pi := i32(len(s.pieces))
	append(&s.pieces, p)
	for i in 0 ..< len(p.text) do if !is_space(p.text[i]) {
		append(&s.solid, p.text[i])
		append(&s.at, At{pi, i32(i)})
	}
}

@(private = "file")
add_markdown :: proc(s: ^Source, text: string) {
	doc := new_clone(words_parse(text, false, context.temp_allocator), context.temp_allocator)
	for &b, bi in doc.blocks {
		p := Piece{doc = doc, blk = bi}
		n := len(s.pieces)
		#partial switch b.kind {
		case .Paragraph, .Heading, .Blockquote, .List_Item, .Footnote_Def:
			for si in b.span_start ..< b.span_start + b.span_count {
				p.sub, p.text = si, doc.spans[si].text
				add(s, p)
			}
		case .Code_Fence:
			for l in doc.code_lines[b.line_start:b.line_start + b.line_count] {
				p.text = l
				add(s, p)
			}
		case .Table:
			for c in 0 ..< b.table_cols * b.table_rows {
				if b.cell_start + c >= len(doc.table_cell_spans) do break
				r := doc.table_cell_spans[b.cell_start + c]
				for si in r.start ..< r.start + r.count {
					p.cell, p.sub, p.text = c, si, doc.spans[si].text
					add(s, p)
				}
			}
		case .Math_Block:
			p.text = b.url
			add(s, p)
		case .Details:
			if len(b.lang) > 0 {
				p.text = b.lang
				add(s, p)
			}
			add_markdown(s, b.url)
		}
		if len(s.pieces) == n do add(s, Piece{doc = doc, blk = bi})
	}
}

@(private = "file")
add_message :: proc(s: ^Source, m: ^Store_Message) {
	if !m.from_user {
		add_markdown(s, reply_visible_text(m))
		return
	}
	body := text_lf(m.text)
	if user_text_is_markdown(body) {
		add_markdown(s, body)
		return
	}
	line := 0
	for l in strings.split_lines_iterator(&body) {
		add(s, Piece{blk = line, text = l})
		line += 1
	}
}

@(private = "file")
is_code :: proc(p: ^Piece) -> bool {return p.doc != nil && p.doc.blocks[p.blk].kind == .Code_Fence}

// Where `solid` is, as bytes of s.solid. The same words can be both in the text and in its code.
@(private = "file")
find :: proc(s: ^Source, solid: string, code: bool) -> int {
	first := -1
	for from := 0; from < len(s.solid); {
		i := strings.index(string(s.solid[from:]), solid)
		if i < 0 do break
		i += from
		if is_code(&s.pieces[s.at[i].piece]) == code do return i
		if first < 0 do first = i
		from = i + 1
	}
	return first
}

@(private = "file")
MARKS := [?]struct {
	flag:        Words_Inline_Flag,
	open, close: string,
}{{.Bold, "**", "**"}, {.Italic, "*", "*"}, {.Strike, "~~", "~~"}, {.Code, "`", "`"}, {.Kbd, "<kbd>", "</kbd>"}, {.Math, "$", "$"}}

// Spans as Markdown again. White space stays outside of the marks, where they would not count.
@(private = "file")
write_spans :: proc(sb: ^strings.Builder, pieces: []Piece) {
	for i := 0; i < len(pieces); {
		if pieces[i].doc == nil {
			strings.write_string(sb, pieces[i].text)
			i += 1
			continue
		}
		sp := pieces[i].doc.spans[pieces[i].sub]
		run := strings.builder_make(context.temp_allocator)
		for ; i < len(pieces); i += 1 {
			o := pieces[i].doc.spans[pieces[i].sub]
			if o.flags != sp.flags || o.url != sp.url || o.item != sp.item do break
			strings.write_string(&run, pieces[i].text)
		}
		text := strings.to_string(run)
		if .Footnote in sp.flags do continue // its text isn't in the note
		body := strings.trim_space(text)
		if len(body) == 0 {
			strings.write_string(sb, text)
			continue
		}
		lead := strings.index(text, body)
		strings.write_string(sb, text[:lead])
		for m in MARKS do if m.flag in sp.flags do strings.write_string(sb, m.open)
		if .Link in sp.flags && len(sp.url) > 0 && sp.url != body do fmt.sbprintf(sb, "[%s](%s)", body, sp.url)
		else do strings.write_string(sb, body)
		#reverse for m in MARKS do if m.flag in sp.flags do strings.write_string(sb, m.close)
		strings.write_string(sb, text[lead + len(body):])
	}
}

// The rows of a table that are selected, under its header. One cell is just its text.
@(private = "file")
put_table :: proc(out: ^Note_Doc, b: ^Words_Block, all, cut: []Piece) {
	sb := strings.builder_make(context.temp_allocator)
	c0, c1 := cut[0].cell, cut[len(cut) - 1].cell
	if c0 == c1 {
		write_spans(&sb, cut)
		_ = note_insert_block(out, len(out.blocks), .Paragraph, strings.trim_space(strings.to_string(sb)))
		return
	}
	cols := min(b.table_cols, NOTE_TBL_MAX_COLS)
	for row in 0 ..< b.table_rows {
		if row > 0 && (row < c0 / b.table_cols || row > c1 / b.table_cols) do continue
		if row > 0 do strings.write_byte(&sb, '\n')
		for col in 0 ..< cols {
			if col > 0 do strings.write_string(&sb, " | ")
			cell := strings.builder_make(context.temp_allocator)
			c := row * b.table_cols + col
			for i := 0; i < len(all); i += 1 {
				if all[i].cell != c do continue
				if strings.builder_len(cell) > 0 && all[i].doc.spans[all[i].sub].item > 0 do strings.write_byte(&cell, ' ')
				write_spans(&cell, all[i:i + 1])
			}
			// Both are what parts a note's table.
			text, _ := strings.replace_all(strings.to_string(cell), "|", "/", context.temp_allocator)
			text, _ = strings.replace_all(text, "\n", " ", context.temp_allocator)
			strings.write_string(&sb, strings.trim_space(text))
		}
	}
	_ = note_insert_block(out, len(out.blocks), .Table, strings.to_string(sb))
}

// Bytes [from, to) of s.solid as blocks. False when something in there has no block in a note.
@(private = "file")
put_blocks :: proc(out: ^Note_Doc, s: ^Source, from, to: int) -> bool {
	a, z := s.at[from], s.at[to - 1]
	one := s.pieces[a.piece].doc == s.pieces[z.piece].doc && s.pieces[a.piece].blk == s.pieces[z.piece].blk
	quoted: ^Words_Doc // the last block is a quote from here
	for i := int(a.piece); i <= int(z.piece); {
		p := s.pieces[i]
		lo, hi := i, i + 1
		for lo > 0 && s.pieces[lo - 1].doc == p.doc && s.pieces[lo - 1].blk == p.blk do lo -= 1
		for hi < len(s.pieces) && s.pieces[hi].doc == p.doc && s.pieces[hi].blk == p.blk do hi += 1
		all := s.pieces[lo:hi]
		end := min(hi, int(z.piece) + 1)
		cut := make([]Piece, end - i, context.temp_allocator)
		copy(cut, s.pieces[i:end])
		if end - 1 == int(z.piece) do cut[len(cut) - 1].text = cut[len(cut) - 1].text[:z.byte + 1]
		if i == int(a.piece) do cut[0].text = cut[0].text[a.byte:]
		i = hi

		sb := strings.builder_make(context.temp_allocator)
		if p.doc == nil {
			write_spans(&sb, cut)
			if t := strings.trim_space(strings.to_string(sb)); len(t) > 0 do _ = note_insert_block(out, len(out.blocks), .Paragraph, t)
			quoted = nil
			continue
		}
		b := &p.doc.blocks[p.blk]
		was := quoted
		quoted = nil
		kind := Note_Block_Kind.Paragraph
		lang := ""
		checked := false
		indent := 0
		switch b.kind {
		case .Visual:
			return false
		case .Table:
			put_table(out, b, all, cut)
			continue
		case .Thematic_Break:
			_ = note_insert_block(out, len(out.blocks), .Divider)
			continue
		case .Code_Fence:
			for l, n in cut {
				if n > 0 do strings.write_byte(&sb, '\n')
				strings.write_string(&sb, l.text)
			}
			kind, lang = .Code_Block, b.lang
		case .Mermaid:
			for l, n in p.doc.code_lines[b.line_start:b.line_start + b.line_count] {
				if n > 0 do strings.write_byte(&sb, '\n')
				strings.write_string(&sb, l)
			}
			kind, lang = .Code_Block, "mermaid"
		case .Math_Block:
			strings.write_string(&sb, b.url)
			kind = .Math_Equation
		case .Image:
			fmt.sbprintf(&sb, "[%s](%s)", len(b.lang) > 0 ? b.lang : b.url, b.url)
		case .Details:
			for d in cut do strings.write_string(&sb, d.text)
		case .Paragraph, .Heading, .Blockquote, .List_Item, .Footnote_Def:
			write_spans(&sb, cut)
			// A few words out of a heading or a list item are just words.
			whole := len(cut) == len(all) && len(strings.trim_space(cut[0].text)) == len(strings.trim_space(all[0].text)) && len(strings.trim_space(cut[len(cut) - 1].text)) == len(strings.trim_space(all[len(all) - 1].text))
			if one && !whole do break
			#partial switch b.kind {
			case .Heading:
				kind = b.level <= 1 ? .Heading_1 : b.level == 2 ? .Heading_2 : .Heading_3
			case .List_Item:
				kind = b.task_state >= 0 ? .Todo_Item : b.ordered ? .Numbered_List : .Bulleted_List
				checked, indent = b.task_state == 1, int(b.level)
			case .Paragraph, .Blockquote:
				if b.quote_depth > 0 || b.kind == .Blockquote do kind = .Quote
			}
		}
		text := strings.to_string(sb)
		if kind != .Code_Block do text = strings.trim_space(text)
		if len(text) == 0 do continue
		if kind == .Quote {
			quoted = p.doc
			if was == p.doc {
				q := &out.blocks[len(out.blocks) - 1]
				note_replace_str(&q.text, fmt.tprintf("%s\n%s", q.text, text))
				continue
			}
		}
		_ = note_insert_block(out, len(out.blocks), kind, text, lang, checked = checked, indent = indent)
	}
	return len(out.blocks) > 0
}

@(private = "file")
NEAR :: 8 // messages

// The blocks for `txt`, selected in `msgs` from message `mi` on.
msg_note_blocks :: proc(out: ^Note_Doc, msgs: []Store_Message, mi: int, txt: string, code: bool) {
	want := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(txt) do if !is_space(txt[i]) do strings.write_byte(&want, txt[i])
	solid := strings.to_string(want)
	if len(solid) == 0 do return
	mi := mi < 0 || mi >= len(msgs) ? len(msgs) - 1 : mi
	for step in 0 ..= NEAR * 2 {
		start := step % 2 == 0 ? mi - step / 2 : mi + (step + 1) / 2
		if start < 0 || start >= len(msgs) do continue
		s: Source
		s.pieces.allocator, s.solid.allocator, s.at.allocator = context.temp_allocator, context.temp_allocator, context.temp_allocator
		need := 0
		for &m, n in msgs[start:] {
			if n > 0 && len(s.solid) >= need do break
			add_message(&s, &m)
			if n == 0 do need = len(s.solid) + len(solid)
		}
		i := find(&s, solid, code)
		if i < 0 do continue
		if put_blocks(out, &s, i, i + len(solid)) do return
		break
	}
	note_doc_from_markdown(out, txt)
}

// What to call it: the heading it starts with, which then isn't in the text as well, or its first words.
// Empty for code, a table or an equation.
msg_note_title :: proc(doc: ^Note_Doc) -> (title: string) {
	if len(doc.blocks) == 0 do return
	b := &doc.blocks[0]
	#partial switch b.kind {
	case .Code_Block, .Table, .Math_Equation, .Divider:
		return
	}
	heading := b.kind == .Heading_1 || b.kind == .Heading_2 || b.kind == .Heading_3
	line := b.text
	if nl := strings.index_byte(line, '\n'); nl >= 0 do line = line[:nl]
	wd: Words_Doc
	wd.spans = make([dynamic]Words_Span, 0, 8, context.temp_allocator)
	words_parse_inline_into(&wd, line, {})
	sb := strings.builder_make(context.temp_allocator)
	for sp in wd.spans do strings.write_string(&sb, sp.text)
	title = strings.trim_space(strings.to_string(sb))
	if heading {
		title = strings.clone(title, context.temp_allocator)
		_ = note_delete_block(doc, b.id)
		return
	}
	for end in ([]string{". ", "? ", "! "}) do if i := strings.index(title, end); i > 15 do title = title[:i + 1] // not "e.g. "
	if len(title) > NOTE_TITLE_FROM_TEXT {
		title = phone_clip(title, NOTE_TITLE_FROM_TEXT)
		if sp := strings.last_index_byte(title, ' '); sp > 0 do title = title[:sp]
	}
	title = strings.trim_right(title, " .,;:")
	return
}

// Makes the note and opens it beside the chat, in its title. False: it couldn't be saved.
msg_note_create :: proc(app: ^App_State) -> bool {
	st := app_active_store_thread(app)
	txt := chat_selected_words(app) // words_keep.odin
	if len(strings.trim_space(txt)) == 0 do return true
	anchor := strings.clone(app_active_thread_id(app), context.temp_allocator)

	doc: Note_Doc
	defer note_doc_destroy(&doc)
	app.next_note_seq += 1
	id := fmt.tprintf("note-%d-%d", diri_now_unix(), app.next_note_seq)
	project := ""
	group := app.active_agent >= 0 && app.active_agent < app.agent_count ? app.agents[app.active_agent].group : -1
	if group >= 0 && group < app.group_count do project = string(app.groups[group].path_buf[:app.groups[group].path_len])
	note_doc_init(&doc, id, NOTE_UNTITLED, project)
	if st != nil do msg_note_blocks(&doc, st.messages[:], msg_note_at(app), txt, chat_selection_in_code())
	else do note_doc_from_markdown(&doc, txt)
	title := msg_note_title(&doc)
	if len(title) > 0 do note_replace_str(&doc.title, title)
	if len(doc.blocks) == 0 do _ = note_insert_block(&doc, 0, .Paragraph, "")
	if !note_doc_save(&doc) do return false

	idx := create_note_session(app, group, id, doc.title, show = false)
	if idx < 0 do return true // it is on disk, and in ⌘K
	if ed := app_note_for_agent(app, idx); ed != nil {
		note_focus_block(ed, -1)
		ed.editing_title = true
		ed.title_field.sel_anchor = len(title) > 0 ? 0 : -1 // typing replaces it
	}
	if !split_put(app, idx, find_agent_idx_by_id(app, anchor), .Right) do select_agent(app, idx) // no room beside it
	return true
}

// The message the selection starts in, -1 when it isn't on screen.
@(private = "file")
msg_note_at :: proc(app: ^App_State) -> int {
	_, y, _, _, ok := words_selection_bounds(&app.words_sel)
	if !ok do return -1
	y -= scroll_shown(chat_active_scroll(app))
	for r in g_msg_act.rows[:g_msg_act.row_count] do if y >= r.r.y && y < r.r.y + r.r.h do return r.mi
	return -1
}
