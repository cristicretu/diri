package diri

import "base:runtime"
import "core:strings"

// What a selection in the chat holds, also where it is out of view.
//
// Only what is on screen is laid out, and a run is forgotten with the frame that drew it, so a selection
// taller than the view, or scrolled away, has no runs to copy. Its text was on screen while it was being
// selected: every frame's selected runs are kept here until the selection goes. A ⇧ click can reach over
// text that never was on screen since: that stretch is laid out once, without drawing (keep_reach).

Words_Keep :: struct {
	ax, ay:     f32, // the selection it belongs to, by where that began
	vp_x, vp_w: f32, // the column it was laid out in: another width wraps the text anew
	runs:       [dynamic]Words_Text_Run, // in reading order; their text lies in `text`
	text:       [dynamic]u8,
}

@(private = "file")
g_keep: Words_Keep // of g_app.words_sel

@(private = "file")
keep_free :: proc(k: ^Words_Keep) {
	delete(k.runs)
	delete(k.text)
	k^ = {}
}

@(private = "file")
keep_add :: proc(k: ^Words_Keep, run: Words_Text_Run) {
	append(&k.text, run.text)
	append(&k.text, run.url)
	append(&k.text, run.block.lang)
	append(&k.text, run.image_paths)
	append(&k.runs, run) // its text is pointed at the copy once that stops moving (keep_point)
}

@(private = "file")
keep_point :: proc(k: ^Words_Keep) {
	at := 0
	for &r in k.runs {
		for s in ([]^string{&r.text, &r.url, &r.block.lang, &r.image_paths}) {
			s^ = string(k.text[at:at + len(s^)])
			at += len(s^)
		}
	}
}

// Takes in the runs drawn last. They replace what was kept of the same stretch of the chat.
words_keep_sync :: proc(app: ^App_State) {
	context.allocator = runtime.heap_allocator()
	wi, sel, k := &app.words_wi, &app.words_sel, &g_keep
	if _, _, _, _, ok := words_selection_bounds(sel); !ok || k.ax != sel.ax || k.ay != sel.ay {
		if k.runs != nil do keep_free(k)
		if !ok do return
	}
	if wi.run_count == 0 do return // nothing of the chat is drawn
	if k.vp_x != wi.clip_vp.x || k.vp_w != wi.clip_vp.w do keep_free(k)
	runs := wi.runs[:wi.run_count]
	off := runs[0].y_doc - runs[0].r.y
	y0, y1 := wi.clip_vp.y + off, wi.clip_vp.y + wi.clip_vp.h + off
	n := Words_Keep{ax = sel.ax, ay = sel.ay, vp_x = wi.clip_vp.x, vp_w = wi.clip_vp.w}
	ki, seen := 0, 0
	// What was kept above `y`, but for what was drawn again: all in view, and some messages out of it.
	ROW :: 12 // the runs of a line differ by less
	above :: proc(n, k: ^Words_Keep, runs: []Words_Text_Run, ki, seen: ^int, y, y0, y1: f32) {
		next: for ; ki^ < len(k.runs) && k.runs[ki^].y_doc < y; ki^ += 1 {
			r := &k.runs[ki^]
			if r.y_doc >= y0 && r.y_doc <= y1 do continue
			for seen^ < len(runs) && runs[seen^].y_doc < r.y_doc - ROW do seen^ += 1
			for i := seen^; i < len(runs) && runs[i].y_doc <= r.y_doc + ROW; i += 1 {
				if abs(runs[i].y_doc - r.y_doc) < 0.5 && abs(runs[i].r.x - r.r.x) < 0.5 do continue next
			}
			keep_add(n, r^)
		}
	}
	for &r in runs {
		if _, _, _, _, hit := words_run_sel_slice(&r, sel); !hit do continue
		above(&n, k, runs, &ki, &seen, r.y_doc - ROW, y0, y1)
		keep_add(&n, r)
	}
	above(&n, k, runs, &ki, &seen, max(f32), y0, y1)
	keep_point(&n)
	keep_free(k)
	k^ = n
}

// Text was added above the chat's selection, after the runs on screen were drawn.
words_keep_shift :: proc(app: ^App_State, dy: f32) {
	if !app.words_sel.active && !app.words_sel.dragging do return
	mine := g_keep.ax == app.words_sel.ax && g_keep.ay == app.words_sel.ay
	words_sel_shift(&app.words_sel, dy)
	g_lay.top += dy
	if mine {
		g_keep.ay = app.words_sel.ay
		for &r in g_keep.runs {
			r.y_doc += dy
			r.block.y += dy
			if r.cell.y1 > r.cell.y0 { r.cell.y0 += dy; r.cell.y1 += dy }
		}
	}
	for &r in app.words_wi.runs[:app.words_wi.run_count] {
		r.y_doc += dy
		r.block.y += dy
		if r.cell.y1 > r.cell.y0 { r.cell.y0 += dy; r.cell.y1 += dy }
	}
}

// How the focused chat was laid out last (chat_stream.odin). Its messages' places are in its height cache.
@(private = "file")
Words_Lay :: struct {
	tid:   [64]u8,
	tid_n: int,
	cache: ^Chat_Height_Cache,
	top:   f32, // where the first message starts, in the chat
	col_x: f32,
	col_w: f32,
	inset: f32,
	vp:    Rect,
	zoom:  u64,
	sm:    Size_Metrics,
}

@(private = "file")
g_lay: Words_Lay

words_keep_lay :: proc(v: ^Chat_Stream, top: f32) {
	g_lay = {cache = v.cache, top = top, col_x = v.col_x, col_w = v.col_w, inset = v.inset, vp = v.vp, zoom = v.zoom, sm = v.sm}
	g_lay.tid_n = copy(g_lay.tid[:], v.live.id)
}

// ⇧ press on the chat's text. False when there is nothing to extend: it is a press like any other.
chat_sel_extend :: proc(app: ^App_State, x, y, scroll_off: f32) -> bool {
	sel := &app.words_sel
	if !sel.active {
		// The click before this one may have taken the composer's box to those words, and the selection with it.
		if tx, ty, ok := cgo_tapped(); ok do words_sel_begin(sel, tx, ty, 0)
	}
	if !words_sel_extend(sel, &app.words_wi, x, y, scroll_off) do return false
	keep_reach(app)
	return true
}

// Keeps the selected text that is out of view, seen or not.
@(private = "file")
keep_reach :: proc(app: ^App_State) {
	context.allocator = runtime.heap_allocator()
	l, wi, sel := &g_lay, &app.words_wi, &app.words_sel
	_, y0, _, y1, ok := words_selection_bounds(sel)
	live := app_active_store_thread(app)
	if !ok || live == nil || l.cache == nil || wi.run_count == 0 || live.id != string(l.tid[:l.tid_n]) do return
	v0 := wi.clip_vp.y + wi.scroll_off
	v1 := v0 + wi.clip_vp.h
	k := Words_Keep{ax = sel.ax, ay = sel.ay, vp_x = wi.clip_vp.x, vp_w = wi.clip_vp.w}
	if y0 < v0 || y1 > v1 {
		th := theme_current(app)
		media := g_media
		defer g_media = media
		g_media = media_chat(live, l.vp, l.zoom) // media_paths.odin
		hits := words_tables_hit_count()
		defer words_tables_truncate_hits(hits)
		tmp := new(Words_Interact)
		defer {
			runtime.arena_destroy(&tmp.over)
			free(tmp)
		}
		ROW :: 30 // a line that is partly selected starts this much higher at most
		for mi in chat_from(live) ..< min(len(live.messages), len(l.cache.entries)) {
			e := &l.cache.entries[mi]
			top := l.top + e.y_off
			end := top + e.total_h + cgo_room(live.id, mi, mi + 1)
			keep_lay(&k, tmp, app, live, mi, top, max(top, y0 - ROW), min(end, y1, v0), &th)
			keep_lay(&k, tmp, app, live, mi, top, max(top, y0 - ROW, v1), min(end, y1), &th)
		}
		keep_point(&k)
	}
	keep_free(&g_keep)
	g_keep = k
}

// The runs of message `mi`, which starts at `top`, that start in [y0, y1).
@(private = "file")
keep_lay :: proc(k: ^Words_Keep, wi: ^Words_Interact, app: ^App_State, live: ^Store_Thread, mi: int, top, y0, y1: f32, th: ^Theme) {
	if y1 <= y0 do return
	l, m := &g_lay, &live.messages[mi]
	if reply_steered_away(m, mi == group_live_idx(live), live.id, mi) do return
	room := cgo_room(live.id, mi, mi + 1)
	words_interact_reset(wi, 0, Rect{l.vp.x, y0 - 40 - room, l.vp.w, y1 - y0 + 80 + room})
	dl := Draw_List{clip = wi.clip_vp}
	none: Words_Selection
	sel := app.words_sel // with it, a table's cells that are scrolled out count too
	if m.from_user { // as in chat_draw_stream
		note_bubble_begin(app, live, mi)
		defer g_note_run = {}
		att_h, bh, lh, used_w := chat_user_block_h(m, l.col_w, l.sm.body_pt)
		if bh <= 0 do return
		max_bw := user_bubble_max_w(l.col_w)
		bw, dx := user_bubble_fit(used_w, 14.0, USER_BUBBLE_R, max_bw)
		br := Rect{l.col_x + l.col_w - bw, top + att_h, bw, bh}
		wrap := max(60.0, max_bw - 28.0)
		disp := user_msg_display_text(m)
		fold := user_fold(disp, wrap, l.sm.body_pt, lh, m.user_open, m.fold)
		user_bubble_draw_content(&dl, br, m.text, disp, m.attachments[:], ZOOM_KEY_CHAT | l.zoom << 40 | u64(mi) << 8, br.x + dx, br.y + 9, wrap, l.sm.body_pt, lh, fold, th, wi, &none)
	} else {
		text, streams := m.text, mi == group_live_idx(live)
		if m.mention.pending {
			text, _ = group_block_live_text(group_block_child(app, m)) // group_chat_view.odin
			streams = true
		} else if turn_pages_on(live, mi) || text == STEERED_TEXT || text == TURN_STOPPED_TEXT do return
		y := top + l.cache.entries[mi].text_y
		was := g_code_wrap_text
		g_code_wrap_text = m.mention.pending ? 0 : code_wrap_text_key(live.id, m) // words_code.odin
		_ = words_layout_or_draw_metal(&dl, text, streams, l.col_x + l.inset, y, l.col_w - l.inset, l.sm, th, false, "", "", -1e6, -1e6, true, wi, &sel, chat_table_room(l.vp))
		g_code_wrap_text = was
		cgo_runs_down(wi.runs[:wi.run_count], mi, y)
	}
	if wi.run_count >= WORDS_MAX_RUNS && y1 - y0 > 60 { // more than one go holds
		mid := (y0 + y1) * 0.5
		keep_lay(k, wi, app, live, mi, top, y0, mid, th)
		keep_lay(k, wi, app, live, mi, top, mid, y1, th)
		return
	}
	for r in wi.runs[:wi.run_count] do if r.y_doc >= y0 && r.y_doc < y1 do keep_add(k, r)
}

// What is selected in the chat, all of it, as Markdown (words_copy.odin). "[Image N]" where a picture is
// (inline_images.odin).
chat_selected_text :: proc(app: ^App_State, allocator := context.temp_allocator) -> string {
	words_keep_sync(app)
	return inline_runes_to_text(words_markdown_runs(g_keep.runs[:], &app.words_sel, allocator), allocator)
}

// Markdown adds formatting around the selected runs. Locate the anchors in that
// result in reading order, since two bubbles can both contain an image numbered 1.
chat_copy_words :: proc(app: ^App_State) -> bool {
	words_keep_sync(app)
	rich := words_markdown_runs(g_keep.runs[:], &app.words_sel)
	if len(rich) == 0 do return false
	images: Copied_Images
	next := 0
	for &r in g_keep.runs {
		if len(r.image_paths) == 0 do continue
		lo, hi, _, _, hit := words_run_sel_slice(&r, &app.words_sel)
		if !hit do continue
		paths := r.image_paths
		for _, at in r.text {
			key, ok := inline_tok_at(r.text, at)
			if !ok || key <= 0 || key >= INLINE_TOK_COMPOSER do continue
			path, _ := strings.split_iterator(&paths, "\x00")
			if at < lo || at >= hi do continue
			offset := strings.index(rich[next:], r.text[at:at + 4])
			if offset < 0 do continue
			next += offset
			if len(path) > 0 && len(images) < cap(images) do append(&images, Copied_Image{next, path})
			next += 4
		}
	}
	inline_clip_write(inline_runes_to_text(rich), rich, images[:])
	return true
}

// The same as bare words, to be read out, quoted or looked up.
chat_selected_words :: proc(app: ^App_State, allocator := context.temp_allocator) -> string {
	words_keep_sync(app)
	return inline_runes_to_text(words_extract_runs(g_keep.runs[:], &app.words_sel, allocator), allocator)
}

// Whether it begins in a code block. Of the text chat_selected_text or chat_selected_words gave last.
chat_selection_in_code :: proc() -> bool {
	return len(g_keep.runs) > 0 && g_keep.runs[0].code_line > 0
}
