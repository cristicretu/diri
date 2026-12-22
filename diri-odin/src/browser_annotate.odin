package diri

// ── Marking up a page ────────────────────────────────────────────────────────
//
// The pen in the browser's toolbar holds the page still: its picture (browser_snapshot.odin) stands
// in for the live view, and what a person draws goes over that. A bar under the page has the tools:
// pick an element or drag out an area, pen, box, arrow, text. "Add to chat" puts the picture with the
// marks on it in a chat's box, with the elements picked and the words written as a quote. Nothing is
// sent until the person sends it.
//
// Marks are in points of the page as it was when the marking up began. The PNG is drawn by
// browser_bridge.m (annot_compose), which has to look like annot_marks_draw here.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"

ANNOT_INK  :: Color{0.851, 0.176, 0.125, 1}
ANNOT_BLUE :: Color{0.145, 0.388, 0.922, 1}

ANNOT_MARKS_MAX    :: 96
ANNOT_PTS_MAX      :: 8000
ANNOT_TEXT_MAX     :: 160 // bytes in one label
ANNOT_ELEMENTS_MAX :: 6
ANNOT_LABEL_H      :: f32(26)
ANNOT_LABEL_PT     :: f32(14)
ANNOT_BAR_H        :: f32(40)

Annot_Tool :: enum u8 {Select, Pen, Box, Arrow, Text}

Annot_Kind :: enum i32 {Pen, Box, Arrow, Text, Element}

// Mirrors DiriAnnotMark (browser_bridge.m).
Annot_Mark :: struct {
	kind:           Annot_Kind,
	num:            i32, // the badge on an element; 0 = none
	x0, y0, x1, y1: f32,
	at, n:          i32, // a pen's points in `pts`, a label's bytes in `text`
}
#assert(size_of(Annot_Mark) == 32)

Annot_State :: struct {
	bt:          ^Browser_Tab_State, // nil = off
	slot:        i32,
	tool:        Annot_Tool,
	marks:       [dynamic]Annot_Mark,
	pts:         [dynamic][2]f32,
	text:        [dynamic]u8,
	elements:    [ANNOT_ELEMENTS_MAX]Browser_Picker_Payload, // the one numbered i+1
	element_n:   int,
	has_area:    bool,
	area:        Rect, // the part of the page to attach
	// The press being drawn
	drag_on:     bool,
	p0, p1:      [2]f32,
	drag_pt:     int, // where a pen's line starts in `pts`
	// The label being written
	writing:     bool,
	field:       Text_Field,
	field_at:    [2]f32,
	// What is under the pointer
	asking:      bool,
	want_add:    bool, // a click: add what comes back
	asked_at:    [2]f32,
	hover:       Rect,
	hover_on:    bool,
	saving:      bool,
	// Layout, last drawn
	shown:       bool, // the page's picture is up
	base_w:      f32,
	base_h:      f32,
	page_r:      Rect,
	bar_r:       Rect,
	tool_r:      [Annot_Tool]Rect,
	clear_r:     Rect,
	add_r:       Rect,
	seen:        bool, // the tab is on screen this frame
	resume:      int,  // frames the live page shows again first, after the tab was away
}

g_annot: Annot_State

annot_is_on :: proc(bt: ^Browser_Tab_State) -> bool {
	return bt != nil && g_annot.bt == bt
}

// Does the picture stand in for the page this frame? Asked once for each page drawn. A page that was
// hidden (another session was open) has no picture any more: it shows live for a moment to get one.
annot_covers :: proc(bt: ^Browser_Tab_State) -> bool {
	if !annot_is_on(bt) do return false
	g_annot.seen = true
	return g_annot.resume == 0
}

annot_toggle :: proc(app: ^App_State, bt: ^Browser_Tab_State) {
	if bt == nil do return
	if annot_is_on(bt) {
		annot_stop(bt)
		return
	}
	if g_annot.bt != nil do annot_stop(g_annot.bt)
	if bt.native_slot < 0 || !browser_tab_shows_page(bt) do return
	when HAS_BROWSER {
		if !diri_os_browser_annot_begin(bt.native_slot) do return
	}
	annot_start(bt)
}

annot_start :: proc(bt: ^Browser_Tab_State) {
	bt.editing_url = false
	heap := runtime.heap_allocator()
	g_annot = {bt = bt, slot = bt.native_slot, seen = true}
	g_annot.marks = make([dynamic]Annot_Mark, heap)
	g_annot.pts = make([dynamic][2]f32, heap)
	g_annot.text = make([dynamic]u8, heap)
}

annot_stop :: proc(bt: ^Browser_Tab_State) {
	if !annot_is_on(bt) do return
	when HAS_BROWSER do diri_os_browser_annot_end(g_annot.slot)
	annot_clear()
	delete(g_annot.marks)
	delete(g_annot.pts)
	delete(g_annot.text)
	g_annot = {}
}

annot_clear :: proc() {
	g := &g_annot
	for &p in g.elements[:g.element_n] do annot_payload_free(&p)
	g.element_n = 0
	clear(&g.marks)
	clear(&g.pts)
	clear(&g.text)
	g.has_area = false
	g.writing = false
	g.drag_on = false
	g.want_add = false
}

annot_empty :: proc() -> bool {
	return len(g_annot.marks) == 0 && !g_annot.has_area && !g_annot.writing
}

@(private = "file")
annot_payload_free :: proc(p: ^Browser_Picker_Payload) {
	heap := runtime.heap_allocator()
	delete(p.kind, heap)
	delete(p.url, heap)
	delete(p.selector, heap)
	delete(p.tag, heap)
	delete(p.text, heap)
	delete(p.html, heap)
	delete(p.note, heap)
	delete(p.image_path, heap)
	p^ = {}
}

// ── Marks ────────────────────────────────────────────────────────────────────

// Takes an element of the page, or lets it go when it is already taken.
annot_element_toggle :: proc(json_s: string) {
	g := &g_annot
	p, ok := browser_parse_picker_payload(json_s, runtime.heap_allocator())
	if !ok || p.cancelled || p.w <= 0 || p.h <= 0 {
		annot_payload_free(&p)
		return
	}
	for i in 0 ..< g.element_n {
		e := &g.elements[i]
		if e.selector == p.selector && e.x == p.x && e.y == p.y && e.w == p.w && e.h == p.h {
			annot_payload_free(&p)
			annot_element_remove(i)
			return
		}
	}
	if g.element_n >= ANNOT_ELEMENTS_MAX || len(g.marks) >= ANNOT_MARKS_MAX {
		annot_payload_free(&p)
		return
	}
	g.elements[g.element_n] = p
	g.element_n += 1
	append(&g.marks, Annot_Mark{kind = .Element, num = i32(g.element_n), x0 = f32(p.x), y0 = f32(p.y), x1 = f32(p.x + p.w), y1 = f32(p.y + p.h)})
}

@(private = "file")
annot_element_remove :: proc(i: int) {
	g := &g_annot
	annot_payload_free(&g.elements[i])
	for k in i ..< g.element_n - 1 do g.elements[k] = g.elements[k + 1]
	g.element_n -= 1
	g.elements[g.element_n] = {}
	for k := len(g.marks) - 1; k >= 0; k -= 1 {
		m := &g.marks[k]
		if m.kind != .Element do continue
		if m.num == i32(i + 1) do ordered_remove(&g.marks, k)
		else if m.num > i32(i + 1) do m.num -= 1
	}
}

annot_undo :: proc() {
	g := &g_annot
	if g.writing {
		g.writing = false
		return
	}
	if len(g.marks) == 0 {
		g.has_area = false
		return
	}
	m := g.marks[len(g.marks) - 1]
	#partial switch m.kind {
	case .Element:
		annot_element_remove(int(m.num) - 1) // takes its mark too
		return
	case .Pen:  resize(&g.pts, int(m.at))
	case .Text: resize(&g.text, int(m.at))
	}
	pop(&g.marks)
}

annot_label_rect :: proc(at: [2]f32, s: string, base_w, base_h: f32) -> Rect {
	w := min(max(30, math.ceil(measure_text(s, ANNOT_LABEL_PT, .Medium)) + 16), max(30, base_w))
	x := clamp(at.x, 0, max(0, base_w - w))
	y := clamp(at.y - ANNOT_LABEL_H * 0.5, 0, max(0, base_h - ANNOT_LABEL_H))
	return Rect{x, y, w, ANNOT_LABEL_H}
}

// Keeps the label being written, if it says anything.
annot_write_end :: proc() {
	g := &g_annot
	if !g.writing do return
	g.writing = false
	s := strings.trim_space(field_str(&g.field))
	if len(s) == 0 || len(g.marks) >= ANNOT_MARKS_MAX do return
	s = browser_truncate_utf8(s, ANNOT_TEXT_MAX)
	r := annot_label_rect(g.field_at, s, g.base_w, g.base_h)
	at := len(g.text)
	append(&g.text, s)
	append(&g.marks, Annot_Mark{kind = .Text, x0 = r.x, y0 = r.y, x1 = r.x + r.w, y1 = r.y + r.h, at = i32(at), n = i32(len(s))})
}

annot_press :: proc(p: [2]f32) {
	g := &g_annot
	was_writing := g.writing
	annot_write_end()
	if g.tool == .Text {
		if was_writing do return // the press that ends one label doesn't start another
		field_clear(&g.field)
		g.field_at = p
		g.writing = true
		return
	}
	if g.tool != .Select && len(g.marks) >= ANNOT_MARKS_MAX do return
	g.drag_on = true
	g.p0, g.p1 = p, p
	g.drag_pt = len(g.pts)
	if g.tool == .Pen do append(&g.pts, p)
}

annot_drag :: proc(p: [2]f32) {
	g := &g_annot
	if !g.drag_on do return
	g.p1 = p
	if g.tool != .Pen || len(g.pts) >= ANNOT_PTS_MAX do return
	last := g.pts[len(g.pts) - 1]
	if math.hypot(p.x - last.x, p.y - last.y) >= 1.5 do append(&g.pts, p)
}

// The press let go. True: it was a click with the Select tool, for the element there.
annot_release :: proc() -> (click: bool) {
	g := &g_annot
	if !g.drag_on do return false
	g.drag_on = false
	d := g.p1 - g.p0
	far := math.hypot(d.x, d.y) >= 5
	switch g.tool {
	case .Select:
		if !far do return true
		if abs(d.x) >= 8 && abs(d.y) >= 8 {
			g.area = Rect{min(g.p0.x, g.p1.x), min(g.p0.y, g.p1.y), abs(d.x), abs(d.y)}
			g.has_area = true
		}
	case .Pen:
		append(&g.marks, Annot_Mark{kind = .Pen, at = i32(g.drag_pt), n = i32(len(g.pts) - g.drag_pt)})
	case .Box, .Arrow:
		if far do append(&g.marks, Annot_Mark{kind = g.tool == .Box ? .Box : .Arrow, x0 = g.p0.x, y0 = g.p0.y, x1 = g.p1.x, y1 = g.p1.y})
	case .Text:
	}
	return false
}

// ── What goes to the chat ────────────────────────────────────────────────────

// The part of the page in the picture: the area dragged out, or around the one element picked when
// nothing else is marked, or all of it.
annot_crop :: proc() -> Rect {
	g := &g_annot
	full := Rect{0, 0, g.base_w, g.base_h}
	if g.has_area do return rect_intersect(g.area, full)
	if len(g.marks) == 1 && g.marks[0].kind == .Element {
		m := g.marks[0]
		c := rect_intersect(Rect{m.x0 - 20, m.y0 - 24, m.x1 - m.x0 + 40, m.y1 - m.y0 + 44}, full)
		if c.w >= 8 && c.h >= 8 do return c
	}
	return full
}

annot_quote :: proc(url: string) -> (quote_md, who: string) {
	g := &g_annot
	notes := strings.builder_make(context.temp_allocator)
	for m in g.marks {
		if m.kind != .Text do continue
		if strings.builder_len(notes) > 0 do strings.write_string(&notes, "; ")
		strings.write_string(&notes, string(g.text[m.at:][:m.n]))
	}
	note := strings.to_string(notes)
	if g.element_n == 1 {
		p := g.elements[0]
		p.note = note
		return browser_format_picker_quote(p)
	}
	crop := annot_crop()
	p := Browser_Picker_Payload{kind = g.has_area ? "region" : "page", url = url, note = note}
	if g.has_area do p.x, p.y, p.w, p.h = int(crop.x), int(crop.y), int(crop.w), int(crop.h)
	if g.element_n == 0 do return browser_format_picker_quote(p)
	quote_md, who = browser_format_picker_quote(p)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, quote_md)
	strings.write_byte(&sb, '\n')
	for e, i in g.elements[:g.element_n] {
		what := len(e.selector) > 0 ? browser_sanitize_inline(e.selector, BROWSER_PICK_SEL_MAX) : browser_sanitize_inline(e.tag, 32)
		fmt.sbprintf(&sb, "\n%d. `%s`", i + 1, what)
		if txt := browser_sanitize_inline(e.text, 80); len(txt) > 0 do fmt.sbprintf(&sb, " \"%s\"", txt)
	}
	return strings.to_string(sb), who
}

annot_add_to_chat :: proc() {
	g := &g_annot
	if g.bt == nil || g.saving || !g.shown || g.base_w <= 0 do return
	annot_write_end()
	when HAS_BROWSER {
		c := annot_crop()
		crop := [4]f32{c.x, c.y, c.w, c.h}
		dir := fmt.ctprintf("%s/pasted-images", diri_data_dir(context.temp_allocator))
		g.saving = diri_os_browser_annot_save(g.slot, g.base_w, g.base_h, &crop, raw_data(g.marks), i32(len(g.marks)), raw_data(g.pts), i32(len(g.pts)), raw_data(g.text), i32(len(g.text)), dir)
	}
	if !g.saving do bw_notice(.Mark_Failed)
}

// ── Every frame ──────────────────────────────────────────────────────────────

annot_tick :: proc(app: ^App_State) {
	g := &g_annot
	when HAS_BROWSER {
		if g.bt == nil {
			_ = diri_os_browser_annot_save_poll(nil, 0) // one that was given up on
			return
		}
		if browser_slot_index(app, g.bt) < 0 || !app.browser_used[browser_slot_index(app, g.bt)] || g.bt.native_slot != g.slot {
			annot_stop(g.bt) // its tab was closed
			return
		}
		if !g.seen {
			g.resume = 2
			g.shown = false
		} else if g.resume > 0 {
			g.resume -= 1
			remote_request_render()
		}
		g.seen = false

		buf: [8192]u8
		if n := diri_os_browser_annot_hit_poll(g.slot, raw_data(buf[:]), i32(len(buf))); g.asking && n >= 0 {
			g.asking = false
			g.hover_on = false
			s := string(buf[:n])
			if g.want_add {
				g.want_add = false
				annot_element_toggle(s)
			} else if p, ok := browser_parse_picker_payload(s); ok && p.w > 0 && p.h > 0 {
				g.hover = Rect{f32(p.x), f32(p.y), f32(p.w), f32(p.h)}
				g.hover_on = true
			}
		}
		if g.saving {
			path: [1024]u8
			n := diri_os_browser_annot_save_poll(raw_data(path[:]), i32(len(path)))
			if n < 0 do return
			g.saving = false
			if n == 0 {
				bw_notice(.Mark_Failed)
				return
			}
			bt := g.bt
			quote, who := annot_quote(browser_tab_url(bt))
			annot_stop(bt)
			_ = browser_attach_to_chat(app, bt, quote, who, string(path[:n]))
		}
	}
}

@(private = "file")
annot_ask :: proc(p: [2]f32, add: bool) {
	g := &g_annot
	when HAS_BROWSER {
		if !diri_os_browser_annot_hit(g.slot, p.x, p.y) do return
		g.asking = true
		g.want_add = add
		g.asked_at = p
	}
}

// ── Input ────────────────────────────────────────────────────────────────────

@(private = "file")
annot_to_page :: proc(x, y: f32) -> [2]f32 {
	g := &g_annot
	r := g.page_r
	return {clamp((x - r.x) / max(1, r.w), 0, 1) * g.base_w, clamp((y - r.y) / max(1, r.h), 0, 1) * g.base_h}
}

annot_event :: proc(app: ^App_State, ev: Event) -> bool {
	g := &g_annot
	if g.bt == nil || !g.shown do return false
	#partial switch ev.kind {
	case .Mouse_Move:
		if g.drag_on {
			app.mouse_x, app.mouse_y = ev.x, ev.y
			annot_drag(annot_to_page(ev.x, ev.y))
			return true
		}
		if g.tool == .Select && !g.asking && !g.saving && rect_contains(g.page_r, ev.x, ev.y) && !rect_contains(g.bar_r, ev.x, ev.y) && layer_at(app, ev.x, ev.y) == .Sheet {
			if p := annot_to_page(ev.x, ev.y); p != g.asked_at do annot_ask(p, false)
		}
		return false
	case .Mouse_Up:
		if !g.drag_on do return false
		app.mouse_down = false
		annot_drag(annot_to_page(ev.x, ev.y))
		if annot_release() do annot_ask(g.p0, true)
		return true
	case .Mouse_Down:
		if !rect_contains(g.page_r, ev.x, ev.y) || layer_at(app, ev.x, ev.y) != .Sheet do return false
		if ai := browser_agent_index_for_tab(app, g.bt); ai >= 0 && ai != app.active_agent {
			if si, pi := find_split_for_agent(app, ai); si >= 0 do focus_split_pane(app, si, pi)
		}
		app.mouse_x, app.mouse_y = ev.x, ev.y
		if g.saving do return true
		if rect_contains(g.bar_r, ev.x, ev.y) {
			annot_bar_press(ev.x, ev.y)
			return true
		}
		annot_press(annot_to_page(ev.x, ev.y))
		return true
	case .Scroll:
		return rect_contains(g.page_r, ev.x, ev.y) && layer_at(app, ev.x, ev.y) == .Sheet // held still
	case .Key_Down, .Text, .IME_Marked:
		if layer_blocked(app, .Sheet) do return false
		if ai := browser_agent_index_for_tab(app, g.bt); ai < 0 || ai != app.active_agent do return false
		return annot_key(ev)
	}
	return false
}

@(private = "file")
annot_bar_press :: proc(x, y: f32) {
	g := &g_annot
	for r, t in g.tool_r do if rect_contains(r, x, y) {
		annot_write_end()
		g.tool = t
		g.hover_on = false
		return
	}
	switch {
	case rect_contains(g.clear_r, x, y): annot_clear()
	case rect_contains(g.add_r, x, y):   annot_add_to_chat()
	}
}

annot_key :: proc(ev: Event) -> bool {
	g := &g_annot
	cmd := (ev.mods & MOD_CMD) != 0
	if ev.kind == .Key_Down {
		#partial switch ev.key {
		case .Escape:
			if g.drag_on {
				if g.tool == .Pen do resize(&g.pts, g.drag_pt)
				g.drag_on = false
			} else if g.writing {
				g.writing = false
			} else {
				annot_stop(g.bt)
			}
			return true
		case .Enter:
			if g.writing do annot_write_end()
			else if !g.drag_on do annot_add_to_chat()
			return true
		case .Z:
			if !cmd do return !g.writing
			if !g.drag_on do annot_undo()
			return true
		case .Backspace, .Delete:
			if !g.writing {
				if !g.drag_on do annot_undo()
				return true
			}
		}
	}
	if !g.writing do return ev.kind != .Key_Down // letters go nowhere; other shortcuts still work
	if ev.kind == .Key_Down {
		if ecmd := edit_cmd_from_key(ev.key, ev.mods); ecmd != .None {
			if ecmd == .Paste || ecmd == .Paste_Inline {
				buf: [ANNOT_TEXT_MAX]u8
				n := diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf)))
				if n > 0 && g.field.len < ANNOT_TEXT_MAX do _ = field_append_text(&g.field, browser_sanitize_inline(string(buf[:n]), ANNOT_TEXT_MAX), false)
			} else if ecmd != .Undo && ecmd != .Redo {
				_, _ = edit_field_apply(&g.field, ecmd, false, nil, 0)
			}
			return true
		}
		if cmd {
			#partial switch ev.key {
			case .Left, .Right, .Backspace, .Delete, .Home, .End:
			case:
				return false
			}
		}
	}
	if ev.kind == .Text && g.field.len + int(ev.text_len) > ANNOT_TEXT_MAX do return true
	_ = field_handle_event(&g.field, ev)
	return true
}

annot_cursor :: proc(bt: ^Browser_Tab_State, mx, my: f32) -> Cursor_Kind {
	g := &g_annot
	if !annot_is_on(bt) || !g.shown || !rect_contains(g.page_r, mx, my) do return .Arrow
	if g.drag_on do return .Arrow
	if rect_contains(g.bar_r, mx, my) {
		for r in g.tool_r do if rect_contains(r, mx, my) do return .Pointer
		if rect_contains(g.add_r, mx, my) || (!annot_empty() && rect_contains(g.clear_r, mx, my)) do return .Pointer
		return .Arrow
	}
	if g.tool == .Text do return .IBeam
	return g.tool == .Select && g.hover_on ? .Pointer : .Arrow
}

// ── Drawing ──────────────────────────────────────────────────────────────────

// Over the page's picture. `shown` is what browser_present_obscured put there.
annot_draw :: proc(dl: ^Draw_List, bt: ^Browser_Tab_State, page_r: Rect, shown: i32, th: ^Theme, mx, my: f32, blocked: bool, out_ime: ^[4]f32) -> bool {
	g := &g_annot
	if !annot_is_on(bt) do return false
	if shown < 0 {
		annot_stop(bt) // WebKit had no picture to give
		return false
	}
	if shown == 0 {
		g.shown = false
		return true
	}
	g.shown = true
	if g.base_w <= 0 do g.base_w, g.base_h = page_r.w, page_r.h
	g.page_r = page_r
	old := clip_push(dl, page_r)
	defer dl.clip = old

	sx, sy := page_r.w / g.base_w, page_r.h / g.base_h
	at :: proc(r: Rect, sx, sy, x, y: f32) -> [2]f32 {return {r.x + x * sx, r.y + y * sy}}

	area, has_area := g.area, g.has_area
	if g.drag_on && g.tool == .Select {
		area, has_area = Rect{min(g.p0.x, g.p1.x), min(g.p0.y, g.p1.y), abs(g.p1.x - g.p0.x), abs(g.p1.y - g.p0.y)}, true
	}
	if has_area {
		a := at(page_r, sx, sy, area.x, area.y)
		b := at(page_r, sx, sy, area.x + area.w, area.y + area.h)
		dim := Color{0, 0, 0, 0.38}
		draw_rect(dl, Rect{page_r.x, page_r.y, page_r.w, a.y - page_r.y}, dim)
		draw_rect(dl, Rect{page_r.x, b.y, page_r.w, page_r.y + page_r.h - b.y}, dim)
		draw_rect(dl, Rect{page_r.x, a.y, a.x - page_r.x, b.y - a.y}, dim)
		draw_rect(dl, Rect{b.x, a.y, page_r.x + page_r.w - b.x, b.y - a.y}, dim)
		draw_rect(dl, Rect{a.x - 1, a.y - 1, b.x - a.x + 2, b.y - a.y + 2}, {}, 0, Color{1, 1, 1, 0.9}, 1)
	}
	if g.tool == .Select && g.hover_on && !g.drag_on && !blocked && rect_contains(page_r, mx, my) && !rect_contains(g.bar_r, mx, my) {
		a := at(page_r, sx, sy, g.hover.x, g.hover.y)
		draw_rect(dl, Rect{a.x, a.y, g.hover.w * sx, g.hover.h * sy}, ff_alpha(ANNOT_BLUE, 0.12), 0, ANNOT_BLUE, 1)
	}
	annot_marks_draw(dl, page_r, sx, sy)
	if g.writing {
		s := field_str(&g.field)
		full := strings.concatenate({s, field_marked(&g.field)}, context.temp_allocator)
		r := annot_label_rect(g.field_at, full, g.base_w, g.base_h)
		p := at(page_r, sx, sy, r.x, r.y)
		draw_rect(dl, Rect{p.x, p.y, r.w + 2, r.h}, ANNOT_INK, 6)
		white := th^
		white.text = {1, 1, 1, 1}
		_ = ff_line_draw(dl, Rect{p.x + 8, p.y, r.w - 12, r.h}, &g.field, "", !blocked, &white, out_ime, ANNOT_LABEL_PT, .Medium)
	}
	if !g.drag_on do annot_bar_draw(dl, page_r, th, mx, my, blocked)
	return g.saving
}

@(private = "file")
annot_line :: proc(dl: ^Draw_List, pts: [][2]f32) {
	for pass in 0 ..< 2 {
		w: f32 = pass == 0 ? 5 : 3
		col := pass == 0 ? Color{1, 1, 1, 1} : ANNOT_INK
		for p, i in pts {
			if i > 0 do draw_line_piece(dl, pts[i - 1], p, w, w, 0, 0, 0, col)
			// Pieces end square: a dot rounds the ends, and the corners sharp enough to show a notch.
			if i > 0 && i < len(pts) - 1 {
				a, b := p - pts[i - 1], pts[i + 1] - p
				if a.x * b.x + a.y * b.y > 0.9 * math.hypot(a.x, a.y) * math.hypot(b.x, b.y) do continue
			}
			draw_rect(dl, Rect{p.x - w * 0.5, p.y - w * 0.5, w, w}, col, w * 0.5)
		}
	}
}

annot_marks_draw :: proc(dl: ^Draw_List, page_r: Rect, sx, sy: f32) {
	g := &g_annot
	at :: proc(r: Rect, sx, sy, x, y: f32) -> [2]f32 {return {r.x + x * sx, r.y + y * sy}}
	line :: proc(dl: ^Draw_List, page_r: Rect, sx, sy: f32, pts: [][2]f32) {
		if len(pts) == 0 do return
		out := make([][2]f32, len(pts), context.temp_allocator)
		for p, i in pts do out[i] = at(page_r, sx, sy, p.x, p.y)
		annot_line(dl, out)
	}
	one :: proc(dl: ^Draw_List, page_r: Rect, sx, sy: f32, m: Annot_Mark) {
		g := &g_annot
		a, b := at(page_r, sx, sy, m.x0, m.y0), at(page_r, sx, sy, m.x1, m.y1)
		r := Rect{min(a.x, b.x), min(a.y, b.y), abs(b.x - a.x), abs(b.y - a.y)}
		switch m.kind {
		case .Pen:
			line(dl, page_r, sx, sy, g.pts[m.at:][:m.n])
		case .Box:
			draw_rect(dl, rect_inset(r, -2.5), {}, 6.5, Color{1, 1, 1, 1}, 5)
			draw_rect(dl, rect_inset(r, -1.5), {}, 5.5, ANNOT_INK, 3)
		case .Arrow:
			d := b - a
			l := math.hypot(d.x, d.y)
			if l < 1 do return
			ang, head := math.atan2(d.y, d.x), min(f32(14), l * 0.5)
			h0 := [2]f32{b.x - head * math.cos(ang - 0.5), b.y - head * math.sin(ang - 0.5)}
			h1 := [2]f32{b.x - head * math.cos(ang + 0.5), b.y - head * math.sin(ang + 0.5)}
			for pass in 0 ..< 2 {
				w: f32 = pass == 0 ? 5 : 3
				col := pass == 0 ? Color{1, 1, 1, 1} : ANNOT_INK
				for p in ([3][2]f32{a, h0, h1}) {
					draw_line_piece(dl, p, b, w, w, 0, 0, 0, col)
					draw_rect(dl, Rect{p.x - w * 0.5, p.y - w * 0.5, w, w}, col, w * 0.5)
				}
				draw_rect(dl, Rect{b.x - w * 0.5, b.y - w * 0.5, w, w}, col, w * 0.5)
			}
		case .Text:
			lr := Rect{a.x, a.y, m.x1 - m.x0, m.y1 - m.y0}
			draw_rect(dl, lr, ANNOT_INK, 6)
			draw_text_centered_y(dl, string(g.text[m.at:][:m.n]), lr.x + 8, lr, ANNOT_LABEL_PT, {1, 1, 1, 1}, .Medium)
		case .Element:
			draw_rect(dl, rect_inset(r, -1), {}, 0, ANNOT_BLUE, 2)
			if m.num <= 0 do return
			br := Rect{r.x - 1, m.y0 >= 20 ? r.y - 19 : r.y + 1, m.num > 9 ? 24 : 18, 18}
			draw_rect(dl, br, ANNOT_BLUE, 6)
			nb: [8]u8
			num := fmt.bprintf(nb[:], "%d", m.num)
			draw_text_centered_y(dl, num, br.x + (br.w - measure_text(num, 11, .Medium)) * 0.5, br, 11, {1, 1, 1, 1}, .Medium)
		}
	}
	for m in g.marks do one(dl, page_r, sx, sy, m)
	if !g.drag_on do return
	#partial switch g.tool {
	case .Pen:         line(dl, page_r, sx, sy, g.pts[g.drag_pt:])
	case .Box, .Arrow: one(dl, page_r, sx, sy, Annot_Mark{kind = g.tool == .Box ? .Box : .Arrow, x0 = g.p0.x, y0 = g.p0.y, x1 = g.p1.x, y1 = g.p1.y})
	}
}

@(private = "file")
annot_bar_draw :: proc(dl: ^Draw_List, page_r: Rect, th: ^Theme, mx, my: f32, blocked: bool) {
	g := &g_annot
	icons := [Annot_Tool]UI_Icon{.Select = .Pick_Element, .Pen = .Pen, .Box = .Shape_Box, .Arrow = .Shape_Arrow, .Text = .Text_Tool}
	names := [Annot_Tool]Bw_Str{.Select = .Tool_Select, .Pen = .Tool_Pen, .Box = .Tool_Box, .Arrow = .Tool_Arrow, .Text = .Tool_Text}
	BTN :: f32(28)
	add_s := bw_tr(.Add_To_Chat)
	add_w := math.ceil(measure_text(add_s, 12.5, .Medium)) + 24
	w := 6 + 5 * (BTN + 2) + 9 + BTN + 8 + add_w + 6
	r := Rect{math.round(page_r.x + (page_r.w - w) * 0.5), math.round(page_r.y + page_r.h - ANNOT_BAR_H - 14), w, ANNOT_BAR_H}
	r.x = max(r.x, page_r.x + 4)
	g.bar_r = r
	draw_surface(dl, r, 4, 12, th, 2)
	draw_rect(dl, r, {}, 12, th.border, 1)
	x, y := r.x + 6, r.y + (r.h - BTN) * 0.5
	button :: proc(dl: ^Draw_List, b: Rect, icon: UI_Icon, on, enabled: bool, th: ^Theme, mx, my: f32, blocked: bool) {
		hov := !blocked && enabled && rect_contains(b, mx, my)
		if on do draw_rect(dl, b, th.active_fill, 8)
		else if hov do draw_rect(dl, b, th.hover_fill, 8)
		draw_ui_icon(dl, icon, b.x + b.w * 0.5, b.y + b.h * 0.5, icon == .Shape_Arrow ? 17 : 14, !enabled ? ff_alpha(th.text_muted, 0.45) : on || hov ? th.text : th.text_secondary)
	}
	for t in Annot_Tool {
		g.tool_r[t] = Rect{x, y, BTN, BTN}
		button(dl, g.tool_r[t], icons[t], g.tool == t, true, th, mx, my, blocked)
		tip(g.tool_r[t], bw_tr(names[t]), "", 420, blocked)
		x += BTN + 2
	}
	draw_rect(dl, Rect{x + 3, r.y + 11, 1, r.h - 22}, th.border)
	x += 9
	g.clear_r = Rect{x, y, BTN, BTN}
	button(dl, g.clear_r, .Trash, false, !annot_empty(), th, mx, my, blocked)
	tip(g.clear_r, bw_tr(.Clear), "", 421, blocked || annot_empty())
	x += BTN + 8
	g.add_r = Rect{x, y, add_w, BTN}
	draw_ff_button(dl, g.add_r, add_s, .Primary, th, .Compact, !blocked && !g.saving && rect_contains(g.add_r, mx, my), false, false)
}
