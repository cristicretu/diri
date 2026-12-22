package diri

import "base:runtime"
import "core:strings"

// A Markdown file in the Files pane (file_view.odin), set the way the chat sets it: headings, tables,
// pictures and links work. It opens this way unless the link that opened it names a line; the
// toolbar's button and ⌘F show the source.

FR_COL_W :: f32(720) // the widest a line of text gets
FR_PAD   :: f32(24)

@(private = "file")
g_fr: struct {
	doc:  ^File_Doc, // what `text` was made from
	ver:  u64,
	text: string,    // heap
	wi:   ^Words_Interact, // heap: made with the first Markdown file, 300 KB
	sel:  Words_Selection,
	all:  bool, // ⌘A
	base: string, // heap: the file's folder, for its relative pictures
	col:  Rect, // the text column last frame, scrolled
	th:   Theme,
}

// The folder relative pictures are looked up in while a file is being drawn (words_md.odin).
g_words_image_base: string

fv_reading :: proc(d: ^File_Doc) -> bool {
	return d != nil && d.kind == .Text && d.reading
}

// The text can be typed in: a text file, not shown formatted.
fv_editing :: proc(d: ^File_Doc) -> bool {
	return d != nil && d.kind == .Text && !d.reading
}

fr_set :: proc(d: ^File_Doc, on: bool) {
	if d == nil || d.kind != .Text || d.reading == on do return
	d.reading = on
	g_fv.scroll.offset = 0
	g_fv.hscroll = 0
	g_fr.sel, g_fr.all = {}, false
	if on {
		if g_fv.find_open do fv_find_close()
		if g_fv.quote_open do fv_quote_cancel()
	}
	g_fv.focus = .Editor
}

// The doc is about to go.
fr_forget :: proc(d: ^File_Doc) {
	if g_fr.doc == d do g_fr.doc = nil
}

@(private = "file")
fr_sync :: proc(d: ^File_Doc) {
	if g_fr.doc == d && g_fr.ver == d.version do return
	h := runtime.heap_allocator()
	if g_fr.doc != d do g_fr.sel, g_fr.all = {}, false
	delete(g_fr.text, h)
	delete(g_fr.base, h)
	b := strings.builder_make(h)
	first := i32(0)
	n := fd_line_count(d)
	// Settings at the top (YAML between ---) are not the text's.
	if n > 2 && fd_line(d, 0) == "---" {
		for i in 1 ..< n do if s := strings.trim_right_space(fd_line(d, i)); s == "---" || s == "..." {
			strings.write_string(&b, "```yaml\n")
			for k in 1 ..< i {
				strings.write_string(&b, fd_line(d, k))
				strings.write_byte(&b, '\n')
			}
			strings.write_string(&b, "```\n\n")
			first = i + 1
			break
		}
	}
	for i in first ..< n {
		strings.write_string(&b, fd_line(d, i))
		strings.write_byte(&b, '\n')
	}
	g_fr.text = strings.to_string(b)
	sl := strings.last_index_byte(d.path, '/')
	g_fr.base = strings.clone(sl > 0 ? d.path[:sl] : "/", h)
	g_fr.doc, g_fr.ver = d, d.version
}

// A picture's address as the image loader takes it.
words_image_src :: proc(url: string) -> string {
	if len(g_words_image_base) == 0 || path_abs(url) || strings.contains(url, "://") || strings.has_prefix(url, "data:") do return url
	return strings.concatenate({g_words_image_base, "/", strings.trim_prefix(url, "./")}, context.temp_allocator)
}

@(private = "file")
fr_words :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, x, y, w, mx, my: f32, blocked: bool) -> f32 {
	g_words_image_base = g_fr.base
	defer g_words_image_base = ""
	return words_layout_or_draw_metal(dl, g_fr.text, false, x, y, w, size_metrics(.Default), th, false,
		tr(app.locale, .Copy_Code), tr(app.locale, .Copied_Code), mx, my, blocked, g_fr.wi, &g_fr.sel)
}

fr_draw :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, d: ^File_Doc, r: Rect, mx, my: f32, blocked: bool, dt: f32) -> (anim: bool) {
	v := &g_fv
	v.text_r = r
	fr_sync(d)
	if g_fr.wi == nil do g_fr.wi = new(Words_Interact, runtime.heap_allocator())
	scroll_area_clamp(&v.scroll, r.h)
	anim |= scroll_area_step(&v.scroll, r.h, dt)
	off := scroll_shown(&v.scroll)
	w := min(FR_COL_W, max(80, r.w - FR_PAD * 2))
	x := r.x + (r.w - w) * 0.5
	g_fr.col = Rect{x, r.y + FR_PAD - off, w, 0}
	g_fr.th = th^
	old := clip_push(dl, r)
	words_interact_reset(g_fr.wi, off, r)
	waits := g_words_img_waits
	h := fr_words(dl, th, app, x, g_fr.col.y, w, mx, my, blocked)
	anim |= g_words_img_waits != waits
	dl.clip = old
	v.scroll.content_h = h + FR_PAD * 2
	scroll_area_clamp(&v.scroll, r.h)
	anim |= draw_overlay_scrollbar(dl, r, &v.scroll, mx, my, th, dt)
	return
}

@(private = "file")
fr_link_at :: proc(x, y: f32) -> (lk: Words_Link_Hit, ok: bool) {
	if g_fr.wi == nil do return
	for l in g_fr.wi.links[:g_fr.wi.link_count] do if rect_contains(l.r, x, y) do return l, true
	return
}

// A press in the text: a link, a code block's buttons, or the start of a selection.
fr_press :: proc(app: ^App_State, ev: Event) {
	wi := g_fr.wi
	if wi == nil do return
	g_fr.all = false
	if lk, ok := fr_link_at(ev.x, ev.y); ok {
		outside := ev.mods & MOD_CMD != 0
		url := strings.clone(lk.url, context.temp_allocator)
		if lk.image.w > 0 do url = strings.clone(words_image_src_in(url, g_fr.base), context.temp_allocator)
		if strings.has_prefix(url, "#") do return // a heading of this file: nowhere to go yet
		if !file_link_is_local(url) {
			page_link_open(app, url, ev.mods, outside)
			return
		}
		// "other.md#part": the file.
		if i := strings.index_byte(url, '#'); i > 0 do url = url[:i]
		if lk.image.w > 0 && !outside do zoom_open_file(url, lk.image, false)
		else do _ = file_link_open(app, url, g_fr.base, .None, act = outside ? .Default_App : .Open, from = Rect{})
		return
	}
	for wh in wi.wraps[:wi.wrap_count] do if rect_contains(wh.r, ev.x, ev.y) {
		code_wrap_toggle(wh.key)
		g_fr.sel = {}
		return
	}
	for cp in wi.copies[:wi.copy_count] do if rect_contains(cp.r, ev.x, ev.y) {
		if len(cp.text) > 0 do diri_os_clipboard_set(raw_data(cp.text), i32(len(cp.text)))
		words_mark_copied(cp.key, cp.y_doc)
		return
	}
	g_fv.focus = .Editor
	switch clicks := int(ev.key); {
	case clicks == 2: _ = words_select_word_at(wi, &g_fr.sel, ev.x, ev.y)
	case clicks >= 3: _ = words_select_line_at(wi, &g_fr.sel, ev.x, ev.y)
	case:             words_sel_begin(&g_fr.sel, ev.x, ev.y, scroll_shown(&g_fv.scroll))
	}
}

words_image_src_in :: proc(url, base: string) -> string {
	g_words_image_base = base
	defer g_words_image_base = ""
	return words_image_src(url)
}

fr_drag :: proc(x, y: f32) -> bool {
	if !g_fr.sel.dragging do return false
	v := &g_fv
	if y < v.text_r.y do v.scroll.offset -= 20
	if y > v.text_r.y + v.text_r.h do v.scroll.offset += 20
	scroll_area_clamp(&v.scroll, v.text_r.h)
	g_fr.sel.fx, g_fr.sel.fy = x, clamp(y, v.text_r.y, v.text_r.y + v.text_r.h) + scroll_shown(&v.scroll)
	return true
}

fr_release :: proc() -> bool {
	was := g_fr.sel.dragging
	g_fr.sel.dragging = false
	return was
}

fr_wheel :: proc(ev: Event) -> bool {
	return words_tables_wheel(ev, &g_fr.sel, scroll_shown(&g_fv.scroll))
}

fr_has_selection :: proc() -> bool {
	_, _, _, _, ok := words_selection_bounds(&g_fr.sel)
	return ok
}

// What is selected, also the part that is scrolled away: the stretch is laid out once more, without
// drawing. All of it (⌘A) is the file's own text.
fr_selected_text :: proc(app: ^App_State) -> string {
	if g_fr.all do return fd_contents(g_fr.doc)
	_, y0, _, y1, ok := words_selection_bounds(&g_fr.sel)
	if !ok || g_fr.wi == nil || g_fr.doc == nil do return ""
	off := scroll_shown(&g_fv.scroll)
	dl := Draw_List{clip = Rect{g_fr.col.x - 2000, y0 - off - 40, g_fr.col.w + 4000, y1 - y0 + 80}}
	words_interact_reset(g_fr.wi, off, dl.clip)
	_ = fr_words(&dl, &g_fr.th, app, g_fr.col.x, g_fr.col.y, g_fr.col.w, -1e6, -1e6, true)
	return words_extract_selected_text(g_fr.wi, &g_fr.sel)
}

fr_copy :: proc(app: ^App_State) {
	if s := fr_selected_text(app); len(s) > 0 do diri_os_clipboard_set(raw_data(s), i32(len(s)))
}

fr_select_all :: proc() {
	g_fr.sel = Words_Selection{active = true, ax = -1e6, ay = -1e6, fx = 1e6, fy = 1e6}
	g_fr.all = true
}

fr_key :: proc(ev: Event) -> bool {
	v := &g_fv
	page := max(40, v.text_r.h - 40)
	#partial switch ev.key {
	case .Up:        v.scroll.offset -= 40
	case .Down:      v.scroll.offset += 40
	case .Page_Up:   v.scroll.offset -= page
	case .Page_Down: v.scroll.offset += page
	case .Space:     v.scroll.offset += ev.mods & MOD_SHIFT != 0 ? -page : page
	case .Home:      v.scroll.offset = 0
	case .End:       v.scroll.offset = 1e9
	case .Escape:    g_fr.sel, g_fr.all = {}, false
	case:            return false
	}
	scroll_area_clamp(&v.scroll, v.text_r.h)
	return true
}

// A right click on a link: its file's menu (file_open.odin).
fr_ctx_file :: proc(x, y: f32) -> bool {
	lk, ok := fr_link_at(x, y)
	if !ok || !file_link_is_local(lk.url) || strings.has_prefix(lk.url, "#") do return false
	ctx_file_set(lk.url, g_fr.base)
	return g_ctx_file.valid
}

fr_pointer_at :: proc(x, y: f32) -> bool {
	if !fv_reading(g_fv.doc) || g_fr.wi == nil || !rect_contains(g_fv.text_r, x, y) do return false
	if _, ok := fr_link_at(x, y); ok do return true
	for c in g_fr.wi.copies[:g_fr.wi.copy_count] do if rect_contains(c.r, x, y) do return true
	for c in g_fr.wi.wraps[:g_fr.wi.wrap_count] do if rect_contains(c.r, x, y) do return true
	return false
}

fr_text_at :: proc(x, y: f32) -> bool {
	if !fv_reading(g_fv.doc) || g_fr.wi == nil || !rect_contains(g_fv.text_r, x, y) do return false
	if g_fr.sel.dragging do return true
	for r in g_fr.wi.runs[:g_fr.wi.run_count] do if rect_contains(r.r, x, y) do return true
	return false
}
