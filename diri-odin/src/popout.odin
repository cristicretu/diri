package diri

import "base:runtime"
import "core:fmt"
import "core:strings"

// ── Pop-out Thread Windows ───────────────────────────────────────────────────
//
// Lets the user detach any chat, terminal, or note session into its own native
// secondary window (macOS NSWindow + CAMetalLayer sharing the Metal pipeline &
// Retina font atlas). On platforms where pop-out windows are unsupported
// (Linux/Windows stubs), diri_os_supports_popout() returns false and all menu /
// palette entry points stay hidden cleanly.
//
// Closing a pop-out window returns the session cleanly to the main window
// without stopping the agent or killing terminals.

MAX_POPOUTS :: 8

// Optional injectable platform ops so unit tests can exercise the entire pop-out
// registry state machine deterministically without creating Cocoa windows.
Popout_Ops :: struct {
	supported:           proc() -> bool,
	open:                proc(title: string, width, height: i32) -> i32,
	close:               proc(win_id: i32),
	focus:               proc(win_id: i32),
	set_title:           proc(win_id: i32, title: string),
	request_render:      proc(win_id: i32),
	begin_titlebar_drag: proc(win_id: i32),
}

Popout_Entry :: struct {
	active:          bool,
	win_id:          i32,
	thread_id_buf:   [64]u8,
	thread_id_len:   int,
	title_buf:       [128]u8,
	title_len:       int,
	scroll:          Scroll_Area,
	h_cache:         Chat_Height_Cache,
	composer:        Text_Field,
	follow_bottom:   bool,
	changes_open:    bool,
	changes_scroll:  Scroll_Area,
	mouse_x, mouse_y: f32,
	mouse_down:      bool,
	return_btn_r:    Rect,
	changes_btn_r:   Rect,
	header_r:        Rect,
	send_btn_r:      Rect,
	comp_r:          Rect,
	chat_vp:         Rect,
	term_vp:         Rect,
	changes_vp:      Rect,
	words_wi:        Words_Interact,
	words_sel:       Words_Selection,
	last_msg_count:  int,
}

Popout_Registry :: struct {
	entries:        [MAX_POPOUTS]Popout_Entry,
	ops:            Popout_Ops,
	callbacks_init: bool,
	// Hit rects for the minimal main-window placeholder when an already-selected thread is popped out
	main_bring_r:   Rect,
	main_focus_r:   Rect,
}

g_popout: Popout_Registry

popout_entry_tid :: proc(e: ^Popout_Entry) -> string {
	return string(e.thread_id_buf[:e.thread_id_len])
}

// ── Platform Ops Dispatch ────────────────────────────────────────────────────

popout_supported :: proc() -> bool {
	if g_popout.ops.supported != nil do return g_popout.ops.supported()
	return diri_os_supports_popout()
}

@(private = "file")
popout_plat_open :: proc(title: string, w, h: i32) -> i32 {
	if g_popout.ops.open != nil do return g_popout.ops.open(title, w, h)
	ct := strings.clone_to_cstring(title, context.temp_allocator)
	return diri_os_popout_open(ct, w, h)
}

@(private = "file")
popout_plat_close :: proc(win_id: i32) {
	if g_popout.ops.close != nil {
		g_popout.ops.close(win_id)
		return
	}
	diri_os_popout_close(win_id)
}

@(private = "file")
popout_plat_focus :: proc(win_id: i32) {
	if g_popout.ops.focus != nil {
		g_popout.ops.focus(win_id)
		return
	}
	diri_os_popout_focus(win_id)
}

@(private = "file")
popout_plat_set_title :: proc(win_id: i32, title: string) {
	if g_popout.ops.set_title != nil {
		g_popout.ops.set_title(win_id, title)
		return
	}
	ct := strings.clone_to_cstring(title, context.temp_allocator)
	diri_os_popout_set_title(win_id, ct)
}

@(private = "file")
popout_plat_begin_drag :: proc(win_id: i32) {
	if g_popout.ops.begin_titlebar_drag != nil {
		g_popout.ops.begin_titlebar_drag(win_id)
		return
	}
	diri_os_popout_begin_titlebar_drag(win_id)
}

popout_init_callbacks :: proc() {
	if g_popout.callbacks_init do return
	g_popout.callbacks_init = true
	diri_os_popout_set_callbacks(popout_frame_cb, popout_close_cb)
}

// ── Registry Queries ─────────────────────────────────────────────────────────

popout_count :: proc() -> int {
	n := 0
	for &e in g_popout.entries {
		if e.active do n += 1
	}
	return n
}

popout_find_by_thread :: proc(tid: string) -> int {
	if len(tid) == 0 do return -1
	for &e, i in g_popout.entries {
		if e.active && popout_entry_tid(&e) == tid do return i
	}
	return -1
}

popout_find_by_win :: proc(win_id: i32) -> int {
	if win_id <= 0 do return -1
	for &e, i in g_popout.entries {
		if e.active && e.win_id == win_id do return i
	}
	return -1
}

popout_is_open :: proc(tid: string) -> bool {
	return popout_find_by_thread(tid) >= 0
}

popout_is_agent_open :: proc(app: ^App_State, agent_idx: int) -> bool {
	if agent_idx < 0 || agent_idx >= app.agent_count do return false
	return popout_is_open(agent_id(&app.agents[agent_idx]))
}

// Whether this session kind can be popped out into a standalone window.
popout_can_pop_agent :: proc(app: ^App_State, agent_idx: int) -> bool {
	if !popout_supported() || agent_idx < 0 || agent_idx >= app.agent_count do return false
	a := &app.agents[agent_idx]
	if len(agent_id(a)) == 0 do return false
	return a.kind == .Chat || a.kind == .Terminal || a.kind == .Note
}

// Picks a sensible main-window fallback session when the active thread pops out.
// Prefers another non-popped-out active session in the same project, then any
// active non-popped-out session, otherwise -1 (Home).
popout_fallback_agent :: proc(app: ^App_State, exclude_idx: int) -> int {
	want_group := (exclude_idx >= 0 && exclude_idx < app.agent_count) ? app.agents[exclude_idx].group : -1
	eligible :: proc(app: ^App_State, i, exclude_idx: int) -> bool {
		if i == exclude_idx || i < 0 || i >= app.agent_count do return false
		a := &app.agents[i]
		if a.archived || a.dup_hidden do return false
		if sbg_settled_now(app, i) do return false
		if app.sbg.valid && (app.sbg.section[i] == .Snoozed || app.sbg.section[i] == .Settled || app.sbg.section[i] == .Archived || app.sbg.section[i] == .Hidden) do return false
		if popout_is_open(agent_id(a)) do return false
		return true
	}
	best := -1
	best_ts: i64 = -1
	if want_group >= 0 {
		for i in 0 ..< app.agent_count {
			if !eligible(app, i, exclude_idx) || app.agents[i].group != want_group do continue
			if best < 0 || app.agents[i].sort_ts > best_ts {
				best = i
				best_ts = app.agents[i].sort_ts
			}
		}
		if best >= 0 do return best
	}
	for i in 0 ..< app.agent_count {
		if !eligible(app, i, exclude_idx) do continue
		if best < 0 || app.agents[i].sort_ts > best_ts {
			best = i
			best_ts = app.agents[i].sort_ts
		}
	}
	return best
}

// ── State Machine Transitions ────────────────────────────────────────────────

popout_open_agent :: proc(app: ^App_State, agent_idx: int) -> bool {
	if !popout_can_pop_agent(app, agent_idx) do return false
	a := &app.agents[agent_idx]
	tid := agent_id(a)

	// Already popped out: simply bring its existing window forward.
	if existing := popout_find_by_thread(tid); existing >= 0 {
		popout_plat_focus(g_popout.entries[existing].win_id)
		return true
	}

	free_slot := -1
	for i in 0 ..< MAX_POPOUTS {
		if !g_popout.entries[i].active {
			free_slot = i
			break
		}
	}
	if free_slot < 0 do return false

	popout_init_callbacks()

	// Ensure terminals are spawned so the pop-out window has a live PTY immediately.
	if a.kind == .Terminal {
		_ = ensure_terminal_spawned(app, agent_idx)
	} else if a.kind == .Note {
		_ = app_note_for_agent(app, agent_idx)
	}

	// If this session was part of a split tab in the main window, detach it from the split first.
	if si, pi := find_split_for_agent(app, agent_idx); si >= 0 {
		split_remove_pane(app, si, pi)
		agent_idx_new := find_agent_idx_by_id(app, tid)
		if agent_idx_new < 0 do return false
		a = &app.agents[agent_idx_new]
	}

	title := agent_title(a, app.locale)
	if len(title) == 0 do title = "Diri"
	win_id := popout_plat_open(title, 820, 680)
	if win_id <= 0 do return false

	e := &g_popout.entries[free_slot]
	e^ = Popout_Entry{
		active        = true,
		win_id        = win_id,
		follow_bottom = true,
	}
	e.thread_id_len = copy(e.thread_id_buf[:], tid)
	e.title_len = copy(e.title_buf[:], title)
	if a.has_saved_scroll {
		e.scroll.offset = a.saved_scroll_offset
		e.follow_bottom = a.saved_follow
	}
	mark_agent_seen(app, agent_idx)

	// If the popped-out thread was active in the main window, switch main window to a fallback.
	if app.active_agent == agent_idx {
		fb := popout_fallback_agent(app, agent_idx)
		if fb >= 0 {
			select_agent(app, fb)
		} else {
			app.active_agent = -1
			app_set_active_thread_id(app, "")
		}
	}
	return true
}

popout_focus_agent :: proc(app: ^App_State, agent_idx: int) -> bool {
	if agent_idx < 0 || agent_idx >= app.agent_count do return false
	slot := popout_find_by_thread(agent_id(&app.agents[agent_idx]))
	if slot < 0 do return false
	popout_plat_focus(g_popout.entries[slot].win_id)
	return true
}

popout_return_thread :: proc(app: ^App_State, tid: string, select_in_main := true) -> bool {
	slot := popout_find_by_thread(tid)
	if slot < 0 do return false
	e := &g_popout.entries[slot]
	wid := e.win_id
	saved_off := e.scroll.offset
	saved_fol := e.follow_bottom
	// Clear slot before closing native window so no re-entrant close callback doubles up.
	e^ = {}
	popout_plat_close(wid)
	if idx := find_agent_idx_by_id(app, tid); idx >= 0 {
		app.agents[idx].saved_scroll_offset = saved_off
		app.agents[idx].has_saved_scroll = true
		app.agents[idx].saved_follow = saved_fol
		if select_in_main {
			select_agent(app, idx)
		}
	}
	return true
}

popout_return_agent :: proc(app: ^App_State, agent_idx: int, select_in_main := true) -> bool {
	if agent_idx < 0 || agent_idx >= app.agent_count do return false
	return popout_return_thread(app, agent_id(&app.agents[agent_idx]), select_in_main)
}

// Invoked when the user closes a pop-out window (OS close button or ⌘W).
// Returns the session cleanly to the main window without stopping agents or terminals.
popout_on_window_closed :: proc(app: ^App_State, win_id: i32) {
	slot := popout_find_by_win(win_id)
	if slot < 0 do return
	e := &g_popout.entries[slot]
	tid_buf: [64]u8
	tid_len := copy(tid_buf[:], popout_entry_tid(e))
	tid := string(tid_buf[:tid_len])
	saved_off := e.scroll.offset
	saved_fol := e.follow_bottom
	e^ = {}
	if idx := find_agent_idx_by_id(app, tid); idx >= 0 {
		app.agents[idx].saved_scroll_offset = saved_off
		app.agents[idx].has_saved_scroll = true
		app.agents[idx].saved_follow = saved_fol
		// If main window was on Home (no thread open), bring the returned thread right into view.
		if app.active_agent < 0 {
			select_agent(app, idx)
		}
	}
}

// Clicking a popped-out session in the sidebar brings its window forward.
// Returns true when the click was consumed (so main window stays on its current session).
popout_handle_sidebar_click :: proc(app: ^App_State, agent_idx: int) -> bool {
	if !popout_is_agent_open(app, agent_idx) do return false
	_ = popout_focus_agent(app, agent_idx)
	// Keep main window undisturbed (or if it was already selected, leave the placeholder visible).
	return true
}

// If a thread is deleted/closed permanently, close its pop-out window too.
popout_on_agent_deleted :: proc(tid: string) {
	slot := popout_find_by_thread(tid)
	if slot < 0 do return
	wid := g_popout.entries[slot].win_id
	g_popout.entries[slot] = {}
	popout_plat_close(wid)
}

// ── ⌘K Palette Commands ──────────────────────────────────────────────────────

popout_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n_in: int) -> int {
	if !popout_supported() do return n_in
	n := n_in
	if app.active_agent >= 0 && app.active_agent < app.agent_count && popout_can_pop_agent(app, app.active_agent) {
		if popout_is_agent_open(app, app.active_agent) {
			if contains_ci("Return to main window", query) && n < len(out) {
				out[n] = Cmd_Entry{kind = .Popout_Return, agent_idx = app.active_agent, label = "Return to main window"}
				n += 1
			}
		} else {
			if contains_ci("Pop out into window", query) && n < len(out) {
				out[n] = Cmd_Entry{kind = .Popout_Open, agent_idx = app.active_agent, label = "Pop out into window"}
				n += 1
			}
		}
	} else if popout_count() > 0 {
		if contains_ci("Return to main window", query) && n < len(out) {
			out[n] = Cmd_Entry{kind = .Popout_Return, agent_idx = -1, label = "Return to main window"}
			n += 1
		}
	}
	return n
}

popout_cmd_execute :: proc(app: ^App_State, entry: Cmd_Entry) {
	#partial switch entry.kind {
	case .Popout_Open:
		_ = popout_open_agent(app, entry.agent_idx >= 0 ? entry.agent_idx : app.active_agent)
	case .Popout_Return:
		if entry.agent_idx >= 0 && popout_is_agent_open(app, entry.agent_idx) {
			_ = popout_return_agent(app, entry.agent_idx, true)
			return
		}
		// Return the first open pop-out window.
		for &e in g_popout.entries {
			if e.active {
				tid := strings.clone(popout_entry_tid(&e), context.temp_allocator)
				_ = popout_return_thread(app, tid, true)
				return
			}
		}
	}
}

// ── Main Window Minimal Placeholder (when active_agent is popped out) ────────

popout_draw_main_placeholder :: proc(dl: ^Draw_List, app: ^App_State, vp: Rect, agent_idx: int, th: ^Theme, sm: Size_Metrics, mx, my: f32, blocked: bool) {
	g_popout.main_bring_r = {}
	g_popout.main_focus_r = {}
	if agent_idx < 0 || agent_idx >= app.agent_count do return
	title := agent_title(&app.agents[agent_idx], app.locale)
	cx := vp.x + vp.w * 0.5
	cy := vp.y + vp.h * 0.44

	draw_ui_icon(dl, .Link_External_01, cx, cy - 30, 18.0, th.text_muted)
	draw_text_center(dl, title, Rect{vp.x + 32, cy - 12, max(0, vp.w - 64), 24}, sm.body_pt + 1.0, th.text, .Medium)
	draw_text_center(dl, "Open in another window", Rect{vp.x + 32, cy + 14, max(0, vp.w - 64), 20}, sm.cap_pt + 0.5, th.text_muted, .Regular)

	bring_lbl := "Bring back here"
	focus_lbl := "Focus window"
	bw := measure_text(bring_lbl, 12.5, .Medium) + 28
	fw := measure_text(focus_lbl, 12.5, .Regular) + 24
	gap: f32 = 10
	total := bw + gap + fw
	bx := cx - total * 0.5
	by := cy + 48

	br := Rect{bx, by, bw, 32}
	fr := Rect{bx + bw + gap, by, fw, 32}
	g_popout.main_bring_r = br
	g_popout.main_focus_r = fr

	bh := !blocked && rect_contains(br, mx, my)
	fh := !blocked && rect_contains(fr, mx, my)
	draw_rect(dl, br, bh ? th.active_fill : th.hover_fill, 8.0, bh ? th.border_strong : th.border, 1.0)
	draw_text_center(dl, bring_lbl, br, 12.5, th.text, .Medium)
	draw_rect(dl, fr, fh ? th.hover_fill : Color{0, 0, 0, 0}, 8.0, fh ? th.border_strong : th.border, 1.0)
	draw_text_center(dl, focus_lbl, fr, 12.5, fh ? th.text : th.text_secondary, .Regular)
}

popout_main_placeholder_click :: proc(app: ^App_State, x, y: f32) -> bool {
	if app.active_agent < 0 || !popout_is_agent_open(app, app.active_agent) do return false
	if g_popout.main_bring_r.w > 0 && rect_contains(g_popout.main_bring_r, x, y) {
		return popout_return_agent(app, app.active_agent, true)
	}
	if g_popout.main_focus_r.w > 0 && rect_contains(g_popout.main_focus_r, x, y) {
		return popout_focus_agent(app, app.active_agent)
	}
	return false
}

// ── Pop-out Chat Submission ──────────────────────────────────────────────────

@(private = "file")
popout_submit_chat :: proc(app: ^App_State, e: ^Popout_Entry, agent_idx: int) {
	prompt := strings.trim_space(field_str(&e.composer))
	if len(prompt) == 0 || agent_idx < 0 || agent_idx >= app.agent_count do return
	a := &app.agents[agent_idx]
	tid := agent_id(a)
	gidx := a.group
	cwd := ""
	if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 {
		cwd = string(app.groups[gidx].path_buf[:app.groups[gidx].path_len])
	}
	if app.client.connected {
		dt := app_store_thread_for_agent(app, agent_idx)
		mid := (dt != nil && len(dt.model_id) > 0) ? dt.model_id : model_current(app).id
		if dt != nil && len(dt.cwd) > 0 do cwd = dt.cwd
		a.is_thinking = true
		a.has_reply = false
		_ = daemon_client_send_prompt(&app.client, tid, gidx, mid, prompt, cwd, nil, "auto", effort_for_spec(model_spec_by_id(mid)))
	} else {
		agent_push_custom_msg(a, true, prompt)
	}
	field_clear(&e.composer)
	e.follow_bottom = true
	diri_os_request_render()
}

// ── Pop-out Window C Callbacks & Rendering ───────────────────────────────────

popout_close_cb :: proc "c" (win_id: i32) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	popout_on_window_closed(&g_app, win_id)
}

@(private = "file")
popout_session_cwd :: proc(app: ^App_State, agent_idx: int) -> string {
	if agent_idx < 0 || agent_idx >= app.agent_count do return ""
	a := &app.agents[agent_idx]
	if a.kind == .Chat {
		if dt := app_store_thread_for_agent(app, agent_idx); dt != nil && len(dt.cwd) > 0 {
			return dt.cwd
		}
	}
	if a.kind == .Terminal && a.term_cwd_len > 0 {
		return string(a.term_cwd_buf[:a.term_cwd_len])
	}
	if a.group >= 0 && a.group < app.group_count && app.groups[a.group].path_len > 0 {
		return string(app.groups[a.group].path_buf[:app.groups[a.group].path_len])
	}
	return ""
}

@(private = "file")
popout_draw_changes_pane :: proc(dl: ^Draw_List, e: ^Popout_Entry, vp: Rect, cwd, tid: string, th: ^Theme, sm: Size_Metrics, dt: f32) -> (anim: bool) {
	// Separator rule on the left edge
	draw_rect(dl, Rect{vp.x, vp.y, 1, vp.h}, th.border)
	inner := Rect{vp.x + 1, vp.y, max(0, vp.w - 1), vp.h}
	old := clip_push(dl, inner)
	defer dl.clip = old

	res := diff_cache_get(cwd, tid, .Uncommitted)
	if res == nil && !diff_is_loading(cwd, tid, .Uncommitted) {
		diff_request(cwd, tid, .Uncommitted, false)
	}

	// Header label
	hdr := Rect{inner.x + 12, inner.y + 8, max(0, inner.w - 24), 24}
	draw_text_ellipsized(dl, "Changes", hdr.x, hdr, hdr.w, sm.body_pt - 0.5, th.text, .Medium)

	list_vp := Rect{inner.x, inner.y + 36, inner.w, max(0, inner.h - 36)}
	if res == nil {
		if diff_is_loading(cwd, tid, .Uncommitted) {
			draw_text_ellipsized(dl, "Loading changes…", list_vp.x + 12, Rect{list_vp.x + 12, list_vp.y + 8, max(0, list_vp.w - 24), 22}, max(0, list_vp.w - 24), sm.cap_pt + 0.5, th.text_muted, .Regular)
			return true
		}
		draw_text_ellipsized(dl, "No uncommitted changes", list_vp.x + 12, Rect{list_vp.x + 12, list_vp.y + 8, max(0, list_vp.w - 24), 22}, max(0, list_vp.w - 24), sm.cap_pt + 0.5, th.text_muted, .Regular)
		return false
	}
	if len(res.err) > 0 {
		draw_text_ellipsized(dl, res.err, list_vp.x + 12, Rect{list_vp.x + 12, list_vp.y + 8, max(0, list_vp.w - 24), 22}, max(0, list_vp.w - 24), sm.cap_pt + 0.5, th.text_muted, .Regular)
		return false
	}
	if len(res.patch.files) == 0 {
		draw_text_ellipsized(dl, "No uncommitted changes", list_vp.x + 12, Rect{list_vp.x + 12, list_vp.y + 8, max(0, list_vp.w - 24), 22}, max(0, list_vp.w - 24), sm.cap_pt + 0.5, th.text_muted, .Regular)
		return false
	}

	lclip := clip_push(dl, list_vp)
	defer dl.clip = lclip
	y := list_vp.y + 4 - e.changes_scroll.offset
	add_col := th.dark ? rgba_hex(0x4ADE80) : rgba_hex(0x16A34A)
	del_col := sbg_failed_color(th)

	for &f in res.patch.files {
		path := len(f.new_path) > 0 ? f.new_path : f.old_path
		row_r := Rect{list_vp.x + 8, y, max(0, list_vp.w - 16), 28}
		if row_r.y + row_r.h >= list_vp.y && row_r.y <= list_vp.y + list_vp.h {
			cbuf: [32]u8
			stat := ""
			if f.additions > 0 && f.deletions > 0 {
				stat = fmt.bprintf(cbuf[:], "+%d -%d", f.additions, f.deletions)
			} else if f.additions > 0 {
				stat = fmt.bprintf(cbuf[:], "+%d", f.additions)
			} else if f.deletions > 0 {
				stat = fmt.bprintf(cbuf[:], "-%d", f.deletions)
			}
			sw := len(stat) > 0 ? measure_text(stat, 11.0, .Mono) + 12 : 0
			draw_text_ellipsized(dl, path, row_r.x + 6, row_r, max(0, row_r.w - 12 - sw), 12.0, th.text_secondary, .Regular)
			if len(stat) > 0 {
				scol := f.additions >= f.deletions ? add_col : del_col
				draw_text_right(dl, stat, row_r, 6, 11.0, scol, .Mono)
			}
		}
		y += 28
		// Show up to 6 diff lines per file as a compact inline preview
		if !f.binary && f.hunk_count > 0 && f.first_hunk >= 0 && f.first_hunk < len(res.patch.hunks) {
			hk := &res.patch.hunks[f.first_hunk]
			shown := 0
			for li in hk.first_line ..< min(len(res.patch.lines), hk.first_line + hk.line_count) {
				if shown >= 6 do break
				ln := &res.patch.lines[li]
				if ln.kind == .Context do continue
				lr := Rect{list_vp.x + 12, y, max(0, list_vp.w - 24), 17}
				if lr.y + lr.h >= list_vp.y && lr.y <= list_vp.y + list_vp.h {
					bg := ln.kind == .Add ? add_col : del_col
					bg[3] = th.dark ? 0.12 : 0.10
					draw_rect(dl, lr, bg, 3.0)
					lcol := ln.kind == .Add ? add_col : del_col
					prefix := ln.kind == .Add ? "+" : "-"
					draw_text_ellipsized(dl, fmt.tprintf("%s%s", prefix, ln.text), lr.x + 4, lr, max(0, lr.w - 8), 10.5, lcol, .Mono)
				}
				y += 17
				shown += 1
			}
			if shown > 0 do y += 6
		}
	}

	e.changes_scroll.content_h = (y + e.changes_scroll.offset) - list_vp.y + 12
	e.changes_scroll.offset = clamp(e.changes_scroll.offset, 0, max(0, e.changes_scroll.content_h - list_vp.h))
	anim |= draw_overlay_scrollbar(dl, list_vp, &e.changes_scroll, e.mouse_x, e.mouse_y, th, dt)
	return
}

popout_frame_cb :: proc "c" (
	win_id: i32,
	events: [^]Event,
	event_count: i32,
	width, height, dt: f32,
	out_quads: [^]Quad,
	max_quads: i32,
	out_quad_count: ^i32,
	out_bg_rgba: ^[4]f32,
	out_dark_chrome: ^bool,
	out_ime_rect: ^[4]f32,
) -> bool {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	slot := popout_find_by_win(win_id)
	if slot < 0 {
		out_quad_count^ = 0
		return false
	}
	e := &g_popout.entries[slot]
	tid := popout_entry_tid(e)
	ai := find_agent_idx_by_id(&g_app, tid)
	if ai < 0 || ai >= g_app.agent_count {
		// Session vanished: close pop-out gracefully.
		e^ = {}
		popout_plat_close(win_id)
		out_quad_count^ = 0
		return false
	}
	a := &g_app.agents[ai]

	// Keep native window title in sync with live thread title.
	live_title := agent_title(a, g_app.locale)
	if len(live_title) > 0 && live_title != string(e.title_buf[:e.title_len]) {
		e.title_len = copy(e.title_buf[:], live_title)
		popout_plat_set_title(win_id, live_title)
	}

	th := theme_current(&g_app)
	sm := size_metrics(g_app.size_tier)
	out_dark_chrome^ = g_app.dark_mode
	out_bg_rgba^ = th.surfaces[0]

	inset := shell_inset()
	sheet := Rect{inset, inset, max(0, width - inset * 2), max(0, height - inset * 2)}
	hdr_cy := toolbar_row_center_y()
	hdr_h := toolbar_row_height(hdr_cy)
	e.header_r = Rect{sheet.x, sheet.y, sheet.w, hdr_h}

	// Header buttons (right aligned)
	ret_lbl := "Return to main window"
	ret_w := measure_text(ret_lbl, 12.0, .Regular) + 20
	e.return_btn_r = Rect{sheet.x + sheet.w - ret_w - 10, sheet.y + (hdr_h - 26) * 0.5, ret_w, 26}

	cwd := popout_session_cwd(&g_app, ai)
	has_cwd := len(cwd) > 0
	if has_cwd {
		ch_lbl := "Changes"
		ch_w := measure_text(ch_lbl, 12.0, .Regular) + 18
		e.changes_btn_r = Rect{e.return_btn_r.x - ch_w - 6, sheet.y + (hdr_h - 26) * 0.5, ch_w, 26}
	} else {
		e.changes_btn_r = {}
		e.changes_open = false
	}

	body_y := sheet.y + hdr_h + 1
	body_h := max(0, sheet.h - hdr_h - 1)
	show_changes := e.changes_open && has_cwd && sheet.w >= 560
	changes_w: f32 = show_changes ? clamp(sheet.w * 0.34, 240, 340) : 0
	main_w := max(0, sheet.w - changes_w)
	main_vp := Rect{sheet.x, body_y, main_w, body_h}
	e.changes_vp = show_changes ? Rect{sheet.x + main_w, body_y, changes_w, body_h} : Rect{}

	// Composer geometry for Chat sessions
	comp_h: f32 = 0
	col_x := main_vp.x + 20
	col_w := max(120, main_vp.w - 40)
	if col_w > 760 {
		col_x = main_vp.x + (main_vp.w - 760) * 0.5
		col_w = 760
	}
	if a.kind == .Chat {
		comp_h = composer_desired_height(&e.composer, col_w, false, 0)
		e.comp_r = Rect{col_x, sheet.y + sheet.h - comp_h - 14, col_w, comp_h}
		e.chat_vp = Rect{main_vp.x, main_vp.y, main_vp.w, max(0, e.comp_r.y - main_vp.y - 10)}
		e.send_btn_r = Rect{e.comp_r.x + e.comp_r.w - 38, e.comp_r.y + e.comp_r.h - 38, 28, 28}
		e.term_vp = {}
	} else {
		e.comp_r = {}
		e.chat_vp = {}
		e.send_btn_r = {}
		e.term_vp = main_vp
	}

	// ── Process Pop-out Events ───────────────────────────────────────────────
	anim := false
	for ei in 0 ..< int(event_count) {
		ev := events[ei]
		#partial switch ev.kind {
		case .Mouse_Move:
			e.mouse_x, e.mouse_y = ev.x, ev.y
			if a.kind == .Terminal {
				if ts := app_term_for_agent(&g_app, ai); ts != nil {
					_ = term_handle_mouse_move(ts, e.term_vp, ev)
				}
			} else if a.kind == .Chat {
				if e.scroll.dragging {
					scroll_area_pointer_move(&e.scroll, e.chat_vp, ev.y)
				} else if e.words_sel.dragging {
					e.words_sel.fx = ev.x
					e.words_sel.fy = ev.y + e.scroll.offset
				}
			}

		case .Mouse_Down:
			e.mouse_x, e.mouse_y = ev.x, ev.y
			e.mouse_down = true
			if rect_contains(e.return_btn_r, ev.x, ev.y) {
				tid_copy := strings.clone(tid, context.temp_allocator)
				_ = popout_return_thread(&g_app, tid_copy, true)
				diri_os_request_render()
				out_quad_count^ = 0
				return false
			}
			if e.changes_btn_r.w > 0 && rect_contains(e.changes_btn_r, ev.x, ev.y) {
				e.changes_open = !e.changes_open
				if e.changes_open do diff_request(cwd, tid, .Uncommitted, true)
				continue
			}
			if rect_contains(e.header_r, ev.x, ev.y) {
				popout_plat_begin_drag(win_id)
				continue
			}
			if a.kind == .Terminal {
				if ts := app_term_for_agent(&g_app, ai); ts != nil && rect_contains(e.term_vp, ev.x, ev.y) {
					_ = term_handle_mouse_down(ts, e.term_vp, ev, max(1, int(ev.key)))
				}
			} else if a.kind == .Chat {
				if rect_contains(e.send_btn_r, ev.x, ev.y) {
					if a.is_thinking && len(strings.trim_space(field_str(&e.composer))) == 0 {
						stop_session_at(&g_app, ai)
					} else {
						popout_submit_chat(&g_app, e, ai)
					}
				} else if rect_contains(e.chat_vp, ev.x, ev.y) {
					if !scroll_area_pointer_down(&e.scroll, e.chat_vp, ev.x, ev.y) {
						clicks := max(1, int(ev.key))
						if clicks == 2 {
							_ = words_select_word_at(&e.words_wi, &e.words_sel, ev.x, ev.y)
						} else if clicks >= 3 {
							_ = words_select_line_at(&e.words_wi, &e.words_sel, ev.x, ev.y)
						} else {
							e.words_sel = Words_Selection{
								active   = true,
								dragging = true,
								ax       = ev.x,
								ay       = ev.y + e.scroll.offset,
								fx       = ev.x,
								fy       = ev.y + e.scroll.offset,
							}
						}
					}
				}
			}

		case .Mouse_Up:
			e.mouse_x, e.mouse_y = ev.x, ev.y
			e.mouse_down = false
			if a.kind == .Terminal {
				if ts := app_term_for_agent(&g_app, ai); ts != nil {
					_ = term_handle_mouse_up(ts, e.term_vp, ev)
				}
			} else if a.kind == .Chat {
				scroll_area_pointer_up(&e.scroll)
				e.words_sel.dragging = false
			}

		case .Scroll:
			e.mouse_x, e.mouse_y = ev.x, ev.y
			if show_changes && rect_contains(e.changes_vp, ev.x, ev.y) {
				e.changes_scroll.offset = clamp(e.changes_scroll.offset - ev.dy, 0, max(0, e.changes_scroll.content_h - max(0, e.changes_vp.h - 36)))
			} else if a.kind == .Terminal {
				if ts := app_term_for_agent(&g_app, ai); ts != nil {
					_ = term_handle_scroll(ts, e.term_vp, ev)
				}
			} else if a.kind == .Chat {
				max_off := max(0.0, e.scroll.content_h - e.chat_vp.h)
				e.scroll.offset = clamp(e.scroll.offset - ev.dy, 0, max_off)
				e.follow_bottom = (max_off - e.scroll.offset) <= 24.0
			}

		case .Key_Down:
			if a.kind == .Terminal {
				if ts := app_term_for_agent(&g_app, ai); ts != nil {
					_ = term_handle_key_event(ts, ev)
				}
			} else if a.kind == .Chat {
				if (ev.mods & MOD_CMD) != 0 && ev.key == .C && e.words_sel.active {
					txt := words_extract_selected_text(&e.words_wi, &e.words_sel, context.temp_allocator)
					if len(txt) > 0 {
						diri_os_clipboard_set(raw_data(txt), i32(len(txt)))
					} else if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
						_, _ = edit_field_apply(&e.composer, cmd, true, nil, g_app.elapsed_sec)
					}
				} else if ev.key == .Enter && (ev.mods & MOD_SHIFT) == 0 && e.composer.marked_len == 0 {
					popout_submit_chat(&g_app, e, ai)
				} else if ev.key == .Enter && (ev.mods & MOD_SHIFT) != 0 {
					_ = field_append_text(&e.composer, "\n")
				} else if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
					_, _ = edit_field_apply(&e.composer, cmd, true, nil, g_app.elapsed_sec)
				} else {
					_ = field_handle_event(&e.composer, ev)
				}
			}

		case .Text, .IME_Marked:
			if a.kind == .Terminal {
				if ev.kind == .Text {
					if ts := app_term_for_agent(&g_app, ai); ts != nil {
						_ = term_handle_text_event(ts, ev)
					}
				}
			} else if a.kind == .Chat {
				_ = field_handle_event(&e.composer, ev)
			}
		}
	}

	// ── Draw Pop-out Frame ───────────────────────────────────────────────────
	dl := Draw_List{quads = out_quads, cap = max_quads}
	draw_surface(&dl, sheet, 1, chrome_mac() ? 12.0 : 0.0, &th, 1)

	// Header
	{
		hdr_x := max(sheet.x + 14.0, traffic_lights_inset())
		hdr_right := (e.changes_btn_r.w > 0 ? e.changes_btn_r.x : e.return_btn_r.x) - 12.0
		hdr_mid := e.header_r.y + e.header_r.h * 0.5
		// Session icon matching main-window pane header
		if a.kind == .Chat {
			live_hdr := app_store_thread_for_agent(&g_app, ai)
			lid := live_hdr != nil && len(live_hdr.model_id) > 0 ? model_spec_by_id(live_hdr.model_id).logo_id : i32(-1)
			if lid >= 0 {
				draw_agent_logo(&dl, lid, hdr_x + 6.0, hdr_mid, 12.5, agent_logo_tint(lid, &th))
			} else {
				draw_ui_icon(&dl, .Message_Chat_Circle, hdr_x + 6.0, hdr_mid, 13.0, th.text_muted)
			}
			hdr_x += 20.0
		} else if a.kind == .Terminal {
			draw_terminal_icon(&dl, hdr_x + 6.0, hdr_mid, th.text_muted, 13.0)
			hdr_x += 20.0
		} else if a.kind == .Note {
			draw_notes_icon(&dl, hdr_x + 6.0, hdr_mid, th.text_muted, 13.0)
			hdr_x += 20.0
		}
		proj := (a.group >= 0 && a.group < g_app.group_count) ? group_label(&g_app.groups[a.group], g_app.locale) : ""
		title_max := max(40.0, hdr_right - hdr_x)
		tw := draw_text_ellipsized(&dl, live_title, hdr_x, e.header_r, title_max, sm.body_pt - 0.5, th.text, .Medium)
		if len(proj) > 0 && hdr_x + tw + 16 < hdr_right {
			px := hdr_x + tw + 10
			draw_text_ellipsized(&dl, proj, px, e.header_r, max(0, hdr_right - px), sm.cap_pt, th.text_muted, .Regular)
		}

		// Changes toggle button
		if e.changes_btn_r.w > 0 {
			ch_hov := rect_contains(e.changes_btn_r, e.mouse_x, e.mouse_y)
			if e.changes_open || ch_hov {
				draw_rect(&dl, e.changes_btn_r, e.changes_open ? th.active_fill : th.hover_fill, 6.0)
			}
			draw_text_center(&dl, "Changes", e.changes_btn_r, 12.0, (e.changes_open || ch_hov) ? th.text : th.text_secondary, .Regular)
		}

		// Return to main window button
		rh := rect_contains(e.return_btn_r, e.mouse_x, e.mouse_y)
		draw_rect(&dl, e.return_btn_r, rh ? th.hover_fill : Color{0, 0, 0, 0}, 6.0, rh ? th.border_strong : th.border, 1.0)
		draw_text_center(&dl, ret_lbl, e.return_btn_r, 12.0, rh ? th.text : th.text_secondary, .Regular)

		draw_rect(&dl, Rect{sheet.x, sheet.y + hdr_h, sheet.w, 1}, th.border)
	}

	// Body: Terminal, Note, or Chat
	if a.kind == .Terminal {
		ts := app_term_for_agent(&g_app, ai)
		anim |= draw_terminal_pane(&dl, ts, e.term_vp, true, &th, g_app.elapsed_sec)
	} else if a.kind == .Note {
		if ed := app_note_for_agent(&g_app, ai); ed != nil {
			n_anim, _ := draw_note_editor(&dl, ed, e.term_vp, &th, sm, e.mouse_x, e.mouse_y, false, true, dt, out_ime_rect)
			anim |= n_anim
		}
	} else {
		// Chat transcript
		live := app_store_thread_for_agent(&g_app, ai)
		old_clip := clip_push(&dl, e.chat_vp)
		cy := e.chat_vp.y + 16.0 - e.scroll.offset
		if live != nil {
			words_interact_reset(&e.words_wi, e.scroll.offset, e.chat_vp)
			chat_height_cache_bind(&e.h_cache, live.id, len(live.messages))
			for &m, mi in live.messages {
				m_live := live.running && mi == len(live.messages) - 1
				if reply_steered_away(&m, m_live, live.id, mi) do continue
				m_key := chat_msg_height_key(&m, col_w, sm.body_pt, m_live, false)
				m_y := cy
				if ce, ok := chat_height_cache_get(&e.h_cache, mi, m_key); ok && chat_block_offscreen(cy, ce.total_h, e.chat_vp) {
					cy += ce.total_h
					continue
				}
				defer chat_height_cache_put(&e.h_cache, mi, m_key, cy - m_y, cy - m_y)
				if m.from_user {
					bw, bh, wrap_w, text_dx := split_user_bubble_size(m.text, col_w, sm.body_pt)
					br := Rect{col_x + col_w - bw, cy, bw, bh}
					draw_surface(&dl, br, 2, SPLIT_BUBBLE_R, &th, 0)
					tx, ty := br.x + text_dx, br.y + SPLIT_BUBBLE_PAD_Y
					u_clip := clip_push(&dl, br)
					_, _ = user_text_layout(&dl, user_bubble_body(m.text), tx, ty, wrap_w, sm.body_pt, SPLIT_BUBBLE_LH, th.text, &th, &e.words_wi, &e.words_sel)
					dl.clip = u_clip
					cy += bh + 14.0
				} else {
					mspec := model_spec_by_id(len(m.model_id) > 0 ? m.model_id : live.model_id)
					draw_agent_logo(&dl, mspec.logo_id, col_x + 7.0, cy + 8.0, 12.5, agent_logo_tint(mspec.logo_id, &th))
					draw_text_ellipsized(&dl, mspec.label, col_x + 20.0, Rect{col_x + 20.0, cy, max(20, col_w - 20.0), 16.0}, max(20, col_w - 20.0), 11.5, th.text_muted, .Regular)
					cy += 20.0
					if len(m.text) > 0 && m.text != STEERED_TEXT {
						cy += words_layout_or_draw_metal(&dl, m.text, m_live, col_x, cy, col_w, sm, &th, false, tr(g_app.locale, .Copy_Code), tr(g_app.locale, .Copied_Code), e.mouse_x, e.mouse_y, false, &e.words_wi, &e.words_sel, chat_table_room(e.chat_vp)) + 8.0
					}
					cy += ask_answered_rows(&dl, &m, col_x, cy, col_w, &th, g_app.locale)
				}
			}
			if live.running {
				draw_agent_activity_row(&dl, col_x, cy, col_w, &g_app, ai, &th)
				cy += 34.0
				anim = true
			}
		} else {
			for mi in 0 ..< a.msg_count {
				m := &a.msgs[mi]
				txt := msg_text(m, g_app.locale)
				if m.from_user {
					max_bw := min(col_w * 0.80, 420.0)
					tw := min(measure_text(txt, sm.body_pt, .Regular), max(60.0, max_bw - 24.0))
					_, th_h := measure_text_wrapped(txt, tw + 1, sm.body_pt, 20.0, .Regular)
					bw := min(max_bw, tw + 24.0)
					bh := th_h + 16.0
					br := Rect{col_x + col_w - bw, cy, bw, bh}
					draw_surface(&dl, br, 2, 14.0, &th, 0)
					draw_text_wrapped(&dl, txt, br.x + 12, br.y + 8, max(40, br.w - 24), sm.body_pt, 20.0, th.text, .Regular)
					cy += bh + 14.0
				} else {
					_, th_h := measure_text_wrapped(txt, col_w, sm.body_pt, 21.0, .Regular)
					draw_text_wrapped(&dl, txt, col_x, cy, col_w, sm.body_pt, 21.0, th.text, .Regular)
					cy += th_h + 14.0
				}
			}
		}
		e.scroll.content_h = (cy + e.scroll.offset) - e.chat_vp.y + 16.0
		max_off := max(0.0, e.scroll.content_h - e.chat_vp.h)
		if e.follow_bottom && !e.scroll.dragging {
			e.scroll.offset = max_off
		} else {
			e.scroll.offset = clamp(e.scroll.offset, 0, max_off)
		}
		dl.clip = old_clip
		anim |= draw_overlay_scrollbar(&dl, e.chat_vp, &e.scroll, e.mouse_x, e.mouse_y, &th, dt)

		// Clean composer box at bottom of pop-out window
		draw_surface(&dl, e.comp_r, 2, 16.0, &th, 1)
		input_r := Rect{e.comp_r.x + 14, e.comp_r.y + 10, max(40, e.comp_r.w - 64), max(24, e.comp_r.h - 20)}
		draw_ff_text_input(&dl, input_r, &e.composer, tr(g_app.locale, .Reply_Placeholder), true, &th, out_ime_rect, 0, true)

		has_text := len(strings.trim_space(field_str(&e.composer))) > 0
		s_hov := rect_contains(e.send_btn_r, e.mouse_x, e.mouse_y)
		if a.is_thinking && !has_text {
			draw_rect(&dl, e.send_btn_r, s_hov ? th.active_fill : th.hover_fill, 14.0)
			draw_rect(&dl, Rect{e.send_btn_r.x + 10, e.send_btn_r.y + 10, 8, 8}, th.text, 2.0)
		} else {
			sbg := has_text ? th.text : th.hover_fill
			sfg := has_text ? th.surfaces[0] : th.text_muted
			draw_rect(&dl, e.send_btn_r, sbg, 14.0)
			draw_ui_icon(&dl, .Arrow_Up, e.send_btn_r.x + 14, e.send_btn_r.y + 14, 13.0, sfg)
		}
	}

	// Optional right-hand Changes side pane
	if show_changes {
		anim |= popout_draw_changes_pane(&dl, e, e.changes_vp, cwd, tid, &th, sm, dt)
	}

	out_quad_count^ = dl.count
	return anim
}
