package diri

// Commits view for the Changes pane (Diff_Scope.Commits): fetches the last 50 local commits off
// the main thread and loads any selected commit's full diff through the same Diff_Patch /
// diff_view.odin pipeline (Unified/Split, syntax highlight, context expansion, folding, comments,
// and Find in diff all work identically).

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"

DIFF_COMMITS_MAX   :: 50
DIFF_COMMIT_ROW_H  :: f32(46)
DIFF_COMMIT_BAR_H  :: f32(34)

Diff_Commit :: struct {
	hash:       string,
	short_hash: string,
	subject:    string,
	author:     string,
	rel_date:   string,
	files_n:    int,
	additions:  int,
	deletions:  int,
}

Diff_Commits_Log :: struct {
	cwd:       string,
	raw:       string,
	commits:   [dynamic]Diff_Commit,
	err:       string,
	allocator: runtime.Allocator,
}

Diff_Commits_State :: struct {
	cwd:          [1024]u8,
	cwd_len:      int,
	log:          ^Diff_Commits_Log,
	selected:     int,
	sel_hash:     [64]u8,
	sel_hash_len: int,
	res:          ^Diff_Result, // diff of the selected commit (owned here)
	scroll:       Scroll_Area,
	list_r:       Rect,
	bar_prev_r:   Rect,
	bar_next_r:   Rect,
}

g_dc: Diff_Commits_State

@(private = "file") g_dc_log_busy:   bool
@(private = "file") g_dc_log_again:  bool
@(private = "file") g_dc_log_cwd:    string
@(private = "file") g_dc_log_also:   string // the wanted commit the running load looks for
@(private = "file") g_dc_want:       string // diff_commits_show: to be selected once a list has it
@(private = "file") g_dc_log_out:    ^Diff_Commits_Log

@(private = "file") g_dc_diff_busy:  bool
@(private = "file") g_dc_diff_again: bool
@(private = "file") g_dc_diff_cwd:   string
@(private = "file") g_dc_diff_hash:  string
@(private = "file") g_dc_diff_short: string
@(private = "file") g_dc_diff_subj:  string
@(private = "file") g_dc_diff_out:   ^Diff_Result

diff_commits_log_free :: proc(l: ^Diff_Commits_Log) {
	if l == nil do return
	a := l.allocator
	delete(l.cwd, a)
	delete(l.raw, a)
	delete(l.commits)
	delete(l.err, a)
	free(l, a)
}

// Parses `git log --shortstat --format=%x1e%H%x1f%h%x1f%s%x1f%an%x1f%ar` output.
// All strings in `commits` slice into `owned_raw`, which the caller owns.
diff_commits_parse :: proc(raw: string, allocator := context.allocator) -> (owned_raw: string, commits: [dynamic]Diff_Commit) {
	owned_raw = strings.clone(raw, allocator)
	commits = make([dynamic]Diff_Commit, 0, 16, allocator)
	rest := owned_raw
	for rec in strings.split_iterator(&rest, "\x1e") {
		if len(rec) == 0 do continue
		nl := strings.index_byte(rec, '\n')
		hdr := nl >= 0 ? rec[:nl] : rec
		hdr = strings.trim_right(hdr, "\r")
		if len(hdr) == 0 do continue

		fields: [5]string
		fi := 0
		hrest := hdr
		for part in strings.split_iterator(&hrest, "\x1f") {
			if fi < 5 do fields[fi] = part
			fi += 1
		}
		if fi < 5 || len(fields[0]) == 0 do continue
		c := Diff_Commit{
			hash       = fields[0],
			short_hash = fields[1],
			subject    = fields[2],
			author     = fields[3],
			rel_date   = fields[4],
		}
		if nl >= 0 && nl + 1 < len(rec) {
			tail := rec[nl + 1:]
			for line in strings.split_lines_iterator(&tail) {
				tr := strings.trim_space(line)
				if len(tr) == 0 do continue
				if strings.contains(tr, "file") {
					c.files_n, c.additions, c.deletions = workspace_parse_git_shortstat(tr)
					break
				}
			}
		}
		append(&commits, c)
	}
	return
}

// Loads up to DIFF_COMMITS_MAX recent commits for `cwd`. Background only.
// `also`: a commit to have in the list even if it is older ("": none).
diff_commits_load_log :: proc(cwd: string, a: runtime.Allocator, also := "") -> ^Diff_Commits_Log {
	l := new(Diff_Commits_Log, a)
	l.allocator = a
	l.cwd = strings.clone(cwd, a)
	top, tok := cp_git(cwd, {"rev-parse", "--show-toplevel"})
	if !tok || len(top) == 0 {
		l.err = strings.clone("Not a git repository", a)
		return l
	}
	// Check if HEAD exists (empty repo has no commits yet).
	if _, hok := cp_resolve_commit(top, "HEAD"); !hok {
		return l
	}
	FORMAT :: "--format=%x1e%H%x1f%h%x1f%s%x1f%an%x1f%ar"
	out, ok := cp_git(top, {"log", "-n", "50", "--shortstat", FORMAT})
	if ok && len(also) > 0 && !strings.contains(out, also) {
		if one, found := cp_git(top, {"log", "-n", "1", "--shortstat", FORMAT, also, "--"}); found do out = strings.concatenate({out, "\n", one}, context.temp_allocator)
	}
	if !ok {
		l.err = strings.clone("Could not read commits", a)
		return l
	}
	l.raw, l.commits = diff_commits_parse(out, a)
	return l
}

// Loads and enriches the full diff of commit `hash` against its first parent (or empty tree for
// root commits). Background only.
diff_load_commit :: proc(cwd, hash, short_hash, subject: string, allocator: runtime.Allocator) -> (p: Diff_Patch, label: string, err: string) {
	label = len(subject) > 0 ? fmt.tprintf("%s · %s", short_hash, subject) : short_hash
	top, tok := cp_git(cwd, {"rev-parse", "--show-toplevel"})
	if !tok || len(top) == 0 do return {}, label, "Not a git repository"
	parent_ref := fmt.tprintf("%s^", hash)
	from := DIFF_EMPTY_TREE
	if _, pok := cp_git(top, {"rev-parse", "--verify", "--quiet", parent_ref}); pok {
		from = parent_ref
	}
	text, ok := diff_git_patch(top, from, hash)
	if !ok do return {}, label, "Could not load commit diff"
	truncated := false
	if len(text) > DIFF_MAX_PATCH_BYTES {
		cut := strings.last_index_byte(text[:DIFF_MAX_PATCH_BYTES], '\n')
		text = text[:max(0, cut)]
		truncated = true
	}
	p = diff_parse_patch(text, allocator)
	p.truncated = truncated
	contents := diff_load_contents(&p, top, hash)
	diff_enrich(&p, contents)
	diff_picture_range(&p, top, from, hash)
	diff_picture_stamp(&p)
	return p, label, ""
}

diff_commits_loading :: proc() -> bool {
	return g_dc_log_busy || g_dc_diff_busy
}

diff_commits_selected_hash :: proc() -> string {
	return string(g_dc.sel_hash[:g_dc.sel_hash_len])
}

// Requests a fresh commit log for `cwd` off-main-thread.
diff_commits_request :: proc(cwd: string) {
	if len(cwd) == 0 do return
	changed := string(g_dc.cwd[:g_dc.cwd_len]) != cwd
	ws_set(g_dc.cwd[:], &g_dc.cwd_len, cwd)
	if changed {
		g_dc.selected = -1
		g_dc.sel_hash_len = 0
		g_dc.scroll.offset = 0
		if g_dc.res != nil {
			if g_dv.res == g_dc.res do g_dv.res = nil
			diff_result_free(g_dc.res)
			g_dc.res = nil
		}
	}
	if g_dc_log_busy {
		g_dc_log_again = true
		return
	}
	h := runtime.heap_allocator()
	delete(g_dc_log_cwd, h)
	g_dc_log_cwd = strings.clone(cwd, h)
	delete(g_dc_log_also, h)
	g_dc_log_also = strings.clone(g_dc_want, h)
	g_dc_log_busy = true
	g_dc_log_again = false
	diri_os_dispatch_async_bg(dc_log_work, dc_log_done, nil)
}

@(private = "file")
dc_log_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_dc_log_out = diff_commits_load_log(g_dc_log_cwd, runtime.heap_allocator(), g_dc_log_also)
}

@(private = "file")
dc_log_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_dc_log_busy = false
	l := g_dc_log_out
	g_dc_log_out = nil
	want := string(g_dc.cwd[:g_dc.cwd_len])
	if l != nil && g_dc_log_cwd == want {
		diff_commits_install_log(l)
	} else {
		diff_commits_log_free(l)
	}
	if g_dc_log_again || g_dc_log_cwd != want do diff_commits_request(want)
	diri_os_request_render()
}

diff_commits_install_log :: proc(l: ^Diff_Commits_Log) {
	old := g_dc.log
	g_dc.log = l
	diff_commits_log_free(old)
	if l == nil || len(l.commits) == 0 {
		g_dc.selected = -1
		g_dc.sel_hash_len = 0
		if g_dc.res != nil {
			if g_dv.res == g_dc.res do g_dv.res = nil
			diff_result_free(g_dc.res)
			g_dc.res = nil
		}
		if g_dv.scope == .Commits do g_dv.dirty = true
		return
	}
	if diff_commits_take_wanted() do return
	// Preserve selection by hash if still present, else select the newest commit (0).
	keep := -1
	if g_dc.sel_hash_len > 0 {
		cur_h := diff_commits_selected_hash()
		for c, i in l.commits {
			if c.hash == cur_h {
				keep = i
				break
			}
		}
	}
	if keep < 0 {
		diff_commits_select(0)
	} else {
		g_dc.selected = keep
		if g_dc.res == nil do diff_commits_request_diff()
	}
}

diff_commits_select :: proc(idx: int) {
	if g_dc.log == nil || idx < 0 || idx >= len(g_dc.log.commits) do return
	c := g_dc.log.commits[idx]
	same := g_dc.selected == idx && diff_commits_selected_hash() == c.hash && g_dc.res != nil
	g_dc.selected = idx
	ws_set(g_dc.sel_hash[:], &g_dc.sel_hash_len, c.hash)
	if !same {
		g_dv.scroll.offset = 0
		g_dv.anchor = {}
		g_dv.hscroll = 0
		g_dv.sel = {}
		g_dv.editing = false
		diff_find_invalidate(&g_df)
		diff_commits_request_diff()
	}
}

// Shows commit `hash` in the open Changes pane, once a list that has it is there.
diff_commits_show :: proc(cwd, hash: string) {
	replace_str(&g_dc_want, hash)
	if string(g_dc.cwd[:g_dc.cwd_len]) == cwd do diff_commits_take_wanted()
	diff_view_set_scope(.Commits)
	if len(g_dc_want) > 0 do diff_commits_request(cwd)
}

@(private = "file")
diff_commits_take_wanted :: proc() -> bool {
	if len(g_dc_want) == 0 || g_dc.log == nil do return false
	for c, i in g_dc.log.commits do if c.hash == g_dc_want {
		replace_str(&g_dc_want, "")
		diff_commits_select(i)
		return true
	}
	return false
}

@(private = "file")
diff_commits_request_diff :: proc() {
	if g_dc.log == nil || g_dc.selected < 0 || g_dc.selected >= len(g_dc.log.commits) do return
	if g_dc_diff_busy {
		g_dc_diff_again = true
		return
	}
	c := g_dc.log.commits[g_dc.selected]
	h := runtime.heap_allocator()
	delete(g_dc_diff_cwd, h)
	delete(g_dc_diff_hash, h)
	delete(g_dc_diff_short, h)
	delete(g_dc_diff_subj, h)
	g_dc_diff_cwd = strings.clone(string(g_dc.cwd[:g_dc.cwd_len]), h)
	g_dc_diff_hash = strings.clone(c.hash, h)
	g_dc_diff_short = strings.clone(c.short_hash, h)
	g_dc_diff_subj = strings.clone(c.subject, h)
	g_dc_diff_busy = true
	g_dc_diff_again = false
	diri_os_dispatch_async_bg(dc_diff_work, dc_diff_done, nil)
}

@(private = "file")
dc_diff_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	h := runtime.heap_allocator()
	t0 := time.tick_now()
	p, label, err := diff_load_commit(g_dc_diff_cwd, g_dc_diff_hash, g_dc_diff_short, g_dc_diff_subj, h)
	r := new(Diff_Result, h)
	r.cwd = strings.clone(g_dc_diff_cwd, h)
	r.tid = strings.clone(g_dc_diff_hash, h)
	r.scope = .Commits
	r.patch = p
	r.label = strings.clone(label, h)
	r.err = strings.clone(err, h)
	r.loaded_at = diri_now_unix()
	r.load_ms = time.duration_milliseconds(time.tick_since(t0))
	r.bytes = diff_result_bytes(r)
	g_dc_diff_out = r
}

@(private = "file")
dc_diff_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_dc_diff_busy = false
	r := g_dc_diff_out
	g_dc_diff_out = nil
	if r != nil && r.cwd == string(g_dc.cwd[:g_dc.cwd_len]) && r.tid == diff_commits_selected_hash() {
		diff_commits_install_diff(r)
	} else {
		diff_result_free(r)
	}
	if g_dc_diff_again || (g_dc.selected >= 0 && (g_dc.res == nil || g_dc.res.tid != diff_commits_selected_hash())) {
		diff_commits_request_diff()
	}
	diri_os_request_render()
}

@(private = "file") g_dc_diff_serial: u64 = 1_000_000

diff_commits_install_diff :: proc(r: ^Diff_Result) {
	g_dc_diff_serial += 1
	r.serial = g_dc_diff_serial
	old := g_dc.res
	g_dc.res = r
	if g_dv.scope == .Commits {
		g_dv.res = r
		g_dv.dirty = true
		diff_find_invalidate(&g_df)
	} else if g_dv.res == old {
		g_dv.res = nil
	}
	if old != nil do diff_result_free(old)
}

// Synchronous helpers for deterministic tests (the live app uses diff_commits_request / select).
diff_commits_load_now :: proc(cwd: string) {
	ws_set(g_dc.cwd[:], &g_dc.cwd_len, cwd)
	l := diff_commits_load_log(cwd, runtime.heap_allocator())
	old := g_dc.log
	g_dc.log = l
	diff_commits_log_free(old)
	if l != nil && len(l.commits) > 0 {
		diff_commits_select_now(0)
	}
}

diff_commits_select_now :: proc(idx: int) {
	if g_dc.log == nil || idx < 0 || idx >= len(g_dc.log.commits) do return
	c := g_dc.log.commits[idx]
	g_dc.selected = idx
	ws_set(g_dc.sel_hash[:], &g_dc.sel_hash_len, c.hash)
	h := runtime.heap_allocator()
	p, label, err := diff_load_commit(string(g_dc.cwd[:g_dc.cwd_len]), c.hash, c.short_hash, c.subject, h)
	r := new(Diff_Result, h)
	r.cwd = strings.clone(string(g_dc.cwd[:g_dc.cwd_len]), h)
	r.tid = strings.clone(c.hash, h)
	r.scope = .Commits
	r.patch = p
	r.label = strings.clone(label, h)
	r.err = strings.clone(err, h)
	r.loaded_at = diri_now_unix()
	r.bytes = diff_result_bytes(r)
	diff_commits_install_diff(r)
}

// Draws the commit list in the Changes left sidebar when scope == .Commits.
diff_commits_draw_list :: proc(dl: ^Draw_List, th: ^Theme, lr: Rect, mx, my: f32, blocked: bool, dt: f32) -> (anim: bool) {
	g_dc.list_r = lr
	l := g_dc.log
	if l == nil {
		msg := g_dc_log_busy ? "Loading…" : ""
		draw_text_center(dl, msg, lr, 12.0, th.text_muted)
		return g_dc_log_busy
	}
	if len(l.err) > 0 || len(l.commits) == 0 {
		draw_text_center(dl, len(l.err) > 0 ? l.err : "No commits yet", Rect{lr.x, lr.y, lr.w, 60}, 12.0, th.text_muted)
		return false
	}
	g_dc.scroll.content_h = f32(len(l.commits)) * DIFF_COMMIT_ROW_H + 8
	scroll_area_clamp(&g_dc.scroll, lr.h)
	moving := scroll_area_step(&g_dc.scroll, lr.h, dt)
	hov_list := !blocked && rect_contains(lr, mx, my)
	old := clip_push(dl, lr)
	first := max(0, int(scroll_shown(&g_dc.scroll) / DIFF_COMMIT_ROW_H) - 1)
	last := min(len(l.commits), first + int(lr.h / DIFF_COMMIT_ROW_H) + 3)
	for i in first ..< last {
		c := l.commits[i]
		r := Rect{lr.x, lr.y + 4 + f32(i) * DIFF_COMMIT_ROW_H - scroll_shown(&g_dc.scroll), lr.w, DIFF_COMMIT_ROW_H}
		rr := Rect{r.x + 6, r.y + 2, r.w - 12, r.h - 4}
		sel := i == g_dc.selected
		hov := hov_list && rect_contains(rr, mx, my)
		if sel {
			if !skin_draw_selection_row(dl, rr, 6, th) do draw_rect(dl, rr, th.active_fill, 6)
		} else if hov {
			if !skin_draw_hover_row(dl, rr, 6, th) do draw_rect(dl, rr, th.hover_fill, 6)
		}
		sel_gloss := sel && skin_has_classic_selection(th)
		tx := rr.x + 10
		avail := max(0, rr.w - 20)
		top_r := Rect{tx, rr.y + 4, avail, 18}
		draw_text_ellipsized(dl, c.subject, tx, top_r, avail, 12.5, sel_gloss ? skin_selection_fg(th, true, th.text) : (sel ? th.text : th.text_secondary), .Regular)

		bot_r := Rect{tx, rr.y + 22, avail, 16}
		right_x := rr.x + rr.w - 10
		sub_col := sel_gloss ? skin_selection_sub_fg(th, true, th.text_muted) : th.text_muted
		if c.files_n > 0 {
			fb: [24]u8
			fstr := fmt.bprintf(fb[:], "%d %s", c.files_n, c.files_n == 1 ? "file" : "files")
			fw := measure_text(fstr, 11.0, .Regular)
			draw_text_right(dl, fstr, Rect{tx, bot_r.y, avail, bot_r.h}, 0, 11.0, sub_col, .Regular)
			right_x -= fw + 8
		}
		meta_x := tx
		hw := draw_text_ellipsized(dl, c.short_hash, meta_x, bot_r, min(max(0, right_x - meta_x), 64), 11.0, sub_col, .Mono)
		meta_x += hw + 6
		mb: [160]u8
		meta := fmt.bprintf(mb[:], "%s · %s", c.author, c.rel_date)
		rem := max(0, right_x - meta_x)
		if rem > 16 {
			draw_text_ellipsized(dl, meta, meta_x, bot_r, rem, 11.0, sub_col, .Regular)
		}
	}
	dl.clip = old
	anim |= moving
	anim |= draw_overlay_scrollbar(dl, lr, &g_dc.scroll, mx, my, th, dt)
	return
}

// Compact commit pager bar shown above the diff body in narrow panes (when list_w == 0).
diff_commits_draw_narrow_bar :: proc(dl: ^Draw_List, th: ^Theme, r: Rect, mx, my: f32, blocked: bool) {
	g_dc.bar_prev_r, g_dc.bar_next_r = {}, {}
	l := g_dc.log
	if l == nil || len(l.commits) == 0 || g_dc.selected < 0 || g_dc.selected >= len(l.commits) do return
	draw_rect(dl, Rect{r.x, r.y + r.h - 1, r.w, 1}, th.border)
	bs := f32(24)
	cy := r.y + r.h * 0.5
	g_dc.bar_next_r = Rect{r.x + r.w - 10 - bs, cy - bs * 0.5, bs, bs}
	g_dc.bar_prev_r = Rect{g_dc.bar_next_r.x - 2 - bs, g_dc.bar_next_r.y, bs, bs}
	can_prev := g_dc.selected > 0
	can_next := g_dc.selected + 1 < len(l.commits)
	if can_prev {
		ph := !blocked && rect_contains(g_dc.bar_prev_r, mx, my)
		if ph do draw_rect(dl, g_dc.bar_prev_r, th.hover_fill, 6)
		draw_ui_icon(dl, .Chevron_Up, g_dc.bar_prev_r.x + bs * 0.5, cy, 12.5, ph ? th.text : th.text_secondary)
	}
	if can_next {
		nh := !blocked && rect_contains(g_dc.bar_next_r, mx, my)
		if nh do draw_rect(dl, g_dc.bar_next_r, th.hover_fill, 6)
		draw_ui_icon(dl, .Chevron_Down, g_dc.bar_next_r.x + bs * 0.5, cy, 12.5, nh ? th.text : th.text_secondary)
	}
	c := l.commits[g_dc.selected]
	x := r.x + 14
	limit := g_dc.bar_prev_r.x - 10
	hw := draw_text_ellipsized(dl, c.short_hash, x, r, max(0, limit - x), 11.5, th.text_muted, .Mono)
	x += hw + 8
	draw_text_ellipsized(dl, c.subject, x, r, max(0, limit - x), 12.0, th.text, .Regular)
}

diff_commits_click_list :: proc(x, y: f32) -> bool {
	if g_dc.list_r.w <= 0 || !rect_contains(g_dc.list_r, x, y) do return false
	if g_dc.log == nil || len(g_dc.log.commits) == 0 do return true
	i := int((y - g_dc.list_r.y - 4 + scroll_shown(&g_dc.scroll)) / DIFF_COMMIT_ROW_H)
	if i >= 0 && i < len(g_dc.log.commits) do diff_commits_select(i)
	return true
}

diff_commits_click_narrow_bar :: proc(x, y: f32) -> bool {
	if g_dc.log == nil || len(g_dc.log.commits) == 0 do return false
	if g_dc.bar_prev_r.w > 0 && rect_contains(g_dc.bar_prev_r, x, y) && g_dc.selected > 0 {
		diff_commits_select(g_dc.selected - 1)
		return true
	}
	if g_dc.bar_next_r.w > 0 && rect_contains(g_dc.bar_next_r, x, y) && g_dc.selected + 1 < len(g_dc.log.commits) {
		diff_commits_select(g_dc.selected + 1)
		return true
	}
	return false
}
