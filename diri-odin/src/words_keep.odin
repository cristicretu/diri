package diri

import "base:runtime"

// What a selection in the chat holds, also where it is out of view.
//
// Only what is on screen is laid out, and a run is forgotten with the frame that drew it, so a selection
// taller than the view, or scrolled away, has no runs to copy. Its text was on screen while it was being
// selected: every frame's selected runs are kept here until the selection goes.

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
	append(&k.runs, run) // its text is pointed at the copy once that stops moving (words_keep_sync)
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
	at := 0
	for &r in n.runs {
		r.text = string(n.text[at:at + len(r.text)])
		at += len(r.text)
	}
	keep_free(k)
	k^ = n
}

// Text was added above the chat's selection, after the runs on screen were drawn.
words_keep_shift :: proc(app: ^App_State, dy: f32) {
	if !app.words_sel.active && !app.words_sel.dragging do return
	mine := g_keep.ax == app.words_sel.ax && g_keep.ay == app.words_sel.ay
	words_sel_shift(&app.words_sel, dy)
	if mine {
		g_keep.ay = app.words_sel.ay
		for &r in g_keep.runs {
			r.y_doc += dy
			if r.cell.y1 > r.cell.y0 { r.cell.y0 += dy; r.cell.y1 += dy }
		}
	}
	for &r in app.words_wi.runs[:app.words_wi.run_count] {
		r.y_doc += dy
		if r.cell.y1 > r.cell.y0 { r.cell.y0 += dy; r.cell.y1 += dy }
	}
}

// The text selected in the chat, all of it. "[Image N]" where a picture is (inline_images.odin).
chat_selected_text :: proc(app: ^App_State, allocator := context.temp_allocator) -> string {
	words_keep_sync(app)
	return inline_runes_to_text(words_extract_runs(g_keep.runs[:], &app.words_sel, allocator), allocator)
}

// Whether it begins in a code block. Of the text chat_selected_text gave last.
chat_selection_in_code :: proc() -> bool {
	return len(g_keep.runs) > 0 && g_keep.runs[0].code_line > 0
}
