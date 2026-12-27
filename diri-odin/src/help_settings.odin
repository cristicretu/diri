package diri

import "core:math"
import "core:strings"

// ── Settings › Help ──────────────────────────────────────────────────────────
// Everything Diri does, on one page: a picture, a sentence and a button for the topic picked, and
// the topics under them in three short columns. Diri's ribbon is the picture (help_ribbon.odin);
// the button does the thing in the app itself, so there is nothing to imitate here. The words are
// in help_copy.odin.

HELP_PAD      :: f32(28)  // the pane's
HELP_TOP      :: f32(4)   // from the title to the picture
HELP_STAGE_H  :: f32(216) // at most
HELP_STAGE_MIN :: f32(140)
HELP_LINE_PT  :: f32(15)
HELP_LINE_H   :: f32(22)
HELP_ROW_H    :: f32(30)
HELP_ROW_PT   :: f32(13.5)
HELP_HEAD_H   :: f32(28)
HELP_COL_GAP  :: f32(24)
HELP_IN       :: f32(8)   // how far a row's pill reaches past its words
HELP_GAP      :: f32(24)  // between the picture's words, the topics and the links

Help_State :: struct {
	ribbon:   Help_Ribbon,
	pill:     Fluid_Hover, // the topic picked, gliding
	hover:    Fluid_Hover,
	words:    f32, // 0..1, the sentence coming in
	keyed:    bool, // moved by key: the button shows it takes ⏎
	reduce:   bool,

	// Hits, from the last frame
	vp:       Rect,
	pane:     Rect,
	stage:    Rect,
	stage_was: Rect,
	row_r:    [Help_Topic]Rect,
	act_r:    Rect,
	link_r:   [Help_Link]Rect,
}

g_help: Help_State
g_help_force_reduce: bool // tests and headless renders

help_reduce_motion :: proc() -> bool {
	when ODIN_TEST {
		return g_help_force_reduce
	} else {
		return g_help_force_reduce || diri_os_reduce_motion()
	}
}

// The page opens where it was left, and the ribbon is written in again.
help_settings_on_open :: proc() {
	g_help = {
		ribbon = {id = g_help.ribbon.id},
		words  = 1,
	}
}

help_pick :: proc(h: ^Help_State, id: Help_Topic) {
	if id != h.ribbon.id do h.words = 0
	help_ribbon_pick(&h.ribbon, id)
}

// The project folder whose changes there are to see, "" when there is none.
@(private = "file")
help_changes_cwd :: proc(app: ^App_State) -> string {
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return ""
	a := &app.agents[app.active_agent]
	k := row_kind(a)
	wi := &app.ws_inspect
	if (k != .Chat && k != .Terminal) || len(remote_agent_host(a)) > 0 || !wi.is_git_repo do return ""
	if wi.cwd_len > 0 && !wi.pr_only do return string(wi.cwd_buf[:wi.cwd_len])
	return active_session_cwd(app)
}

// Whether Split the window can open a split pane right now.
@(private = "file")
help_can_split :: proc(app: ^App_State) -> bool {
	if split_active_index(app) >= 0 do return !split_full(app)
	return app.active_agent >= 0 && app.active_agent < app.agent_count && split_free(app) >= 0
}

// The button's words, "" when there is nothing to do from here.
help_action_label :: proc(app: ^App_State, id: Help_Topic) -> string {
	if id == .Changes && len(help_changes_cwd(app)) == 0 do return ""
	if id == .Side_By_Side && !help_can_split(app) do return ""
	return help_topic_action(app.locale, id)
}

// ── The page ─────────────────────────────────────────────────────────────────

@(private = "file")
help_columns :: proc(w: f32) -> int {
	return w >= 560 ? 3 : w >= 380 ? 2 : 1
}

help_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (anim: bool) {
	h := &g_help
	h.reduce = help_reduce_motion()
	h.pane = pane
	h.row_r, h.link_r, h.act_r = {}, {}, {}
	if !help_topic_here(h.ribbon.id) do h.ribbon.id = .Chat

	loc := app.locale
	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	h.vp = vp
	live := live && rect_contains(vp, mx, my)
	x := pane.x + HELP_PAD
	w := pane.w - HELP_PAD * 2
	y := vp.y + HELP_TOP - scroll_shown(sa)
	top := y

	old_clip := clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)

	// How tall the topics are decides what the picture can have.
	cols := help_columns(w)
	n_in: [HELP_GROUPS]int
	for id in Help_Topic do if help_topic_here(id) do n_in[help_group(id)] += 1
	row_top: [HELP_GROUPS]f32 // of each group, from the first
	col_h: [HELP_GROUPS]f32
	for g in 0 ..< HELP_GROUPS {
		c := g % cols
		if g >= cols do col_h[c] += HELP_GAP
		row_top[g] = col_h[c]
		col_h[c] += HELP_HEAD_H + f32(n_in[g]) * HELP_ROW_H
	}
	list_h := max(col_h[0], col_h[1], col_h[2])
	// Two lines are always kept for the sentence (three on a narrow page), expanding if a longer
	// translation wraps further so nothing collides. With fewer columns the button goes under.
	id := h.ribbon.id
	act := help_action_label(app, id)
	wide := cols == HELP_GROUPS
	bw := len(act) > 0 ? min(w, measure_text(act, 13, .Regular) + 28) : 0
	words_w := wide && bw > 0 ? max(120, w - bw - HELP_GAP) : w
	line := help_topic_line(loc, id)
	words_h := max(HELP_LINE_H * (w >= 460 ? 2 : 3), help_words_height(line, words_w))
	btn_under := !wide && bw > 0
	rest := HELP_TOP + 14 + words_h + (btn_under ? 42 : 0) + HELP_GAP + list_h + HELP_GAP + HELP_ROW_H + 18
	h.stage = Rect{x, y, w, math.floor(clamp(vp.h - rest, HELP_STAGE_MIN, HELP_STAGE_H))}

	// The picture.
	anim |= help_ribbon_draw(dl, &h.ribbon, h.stage, HELP_PAD, loc, th, h.reduce, dt)
	y += h.stage.h + 14

	// What it says, and doing it.
	if h.words < 1 {
		h.words = h.reduce ? 1 : min(1, h.words + clamp(dt, 0, 0.05) / 0.14)
		anim |= h.words < 1
	}
	if bw > 0 {
		h.act_r = wide ? Rect{x + w - bw, y + (words_h - 32) * 0.5, bw, 32} : Rect{x, y + words_h + 10, bw, 32}
		hov := live && rect_contains(h.act_r, mx, my)
		draw_ff_button(dl, h.act_r, act, .Primary, th, .Compact, hov, false, h.keyed, 1)
	}
	ink := th.text
	ink[3] *= h.words
	help_words_draw(dl, line, Rect{x, y, words_w, words_h}, wide, ink)
	y += words_h + (btn_under ? 42 : 0) + HELP_GAP

	// The topics.
	col_w := (w - HELP_COL_GAP * f32(cols - 1)) / f32(cols)
	seen: [HELP_GROUPS]int
	for g in 0 ..< HELP_GROUPS {
		gx, gy := x + f32(g % cols) * (col_w + HELP_COL_GAP), y + row_top[g]
		draw_text_ellipsized(dl, HELP_GROUP_NAMES[loc][g], gx, Rect{gx, gy, col_w, HELP_HEAD_H - 6}, col_w, 12.5, th.text_muted)
	}
	hovered := false
	for t in Help_Topic {
		if !help_topic_here(t) do continue
		g := help_group(t)
		gx, gy := x + f32(g % cols) * (col_w + HELP_COL_GAP), y + row_top[g] + HELP_HEAD_H
		r := Rect{gx - HELP_IN, gy + f32(seen[g]) * HELP_ROW_H, col_w + HELP_IN * 2, HELP_ROW_H}
		seen[g] += 1
		h.row_r[t] = r
		if t == id do fluid_hover_target(&h.pill, r, true)
		if live && rect_contains(r, mx, my) && t != id {
			fluid_hover_target(&h.hover, r, true)
			hovered = true
		}
	}
	if !hovered do fluid_hover_target(&h.hover, {}, false)
	// A pill glides between rows, but goes with them when the page scrolls or changes size.
	still := h.stage == h.stage_was && !h.reduce
	h.stage_was = h.stage
	for fh in ([2]^Fluid_Hover{&h.pill, &h.hover}) {
		if !still do for s in ([4]^Spring{&fh.x, &fh.y, &fh.w, &fh.h}) do s^ = spring_init(s.target)
		anim |= fluid_hover_step(fh, dt)
	}
	classic_sel := skin_has_classic_selection(th)
	if !classic_sel {
		draw_fluid_hover(dl, &h.hover, th.hover_fill)
		draw_fluid_hover(dl, &h.pill, th.active_fill)
	}
	for t in Help_Topic {
		r := h.row_r[t]
		if r.w <= 0 do continue
		sel := t == id
		hov := live && rect_contains(r, mx, my)
		if classic_sel {
			if sel {
				_ = skin_draw_selection_row(dl, r, r.h * 0.5, th)
			} else if hov {
				_ = skin_draw_hover_row(dl, r, r.h * 0.5, th)
			}
		}
		on := sel || hov
		key := help_topic_key(loc, t)
		kw := len(key) > 0 ? measure_text(key, 12.5) + 10 : 0
		row_fg := sel ? skin_selection_fg(th, true, th.text) : (on ? th.text : th.text_secondary)
		key_fg := sel ? skin_selection_sub_fg(th, true, th.text_muted) : th.text_muted
		draw_text_ellipsized(dl, help_topic_name(loc, t), r.x + HELP_IN, r, r.w - HELP_IN * 2 - kw, HELP_ROW_PT, row_fg)
		if kw > 0 do draw_text_right(dl, key, r, HELP_IN, 12.5, key_fg)
	}
	y += list_h + HELP_GAP

	// More, elsewhere.
	lx := x
	for l in Help_Link {
		lbl := HELP_LINKS[loc][l]
		lw := measure_text(lbl, 12.5)
		if lx > x && lx + lw > x + w {
			lx = x
			y += HELP_ROW_H
		}
		r := Rect{lx - HELP_IN, y, lw + HELP_IN * 2, HELP_ROW_H}
		h.link_r[l] = r
		draw_text_centered_y(dl, lbl, lx, r, 12.5, live && rect_contains(r, mx, my) ? th.text : th.text_muted)
		lx += lw + HELP_GAP
	}
	y += HELP_ROW_H + 18

	dl.fade = old_fade
	dl.clip = old_clip
	sa.content_h = y - top + HELP_TOP
	if over := max(0, sa.content_h - vp.h); sa.offset > over {
		sa.offset = over
		anim = true
	}
	return draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt) || anim
}

// Height needed for `text` inside `max_w`, matching help_words_draw.
@(private = "file")
help_words_height :: proc(text: string, max_w: f32) -> f32 {
	fits := true
	for part in strings.split_lines(text, context.temp_allocator) do fits &&= measure_text(part, HELP_LINE_PT) <= max_w
	if fits do return f32(strings.count(text, "\n") + 1) * HELP_LINE_H
	run, _ := strings.replace_all(text, "\n", " ", context.temp_allocator)
	_, h := measure_text_wrapped(run, max_w, HELP_LINE_PT, HELP_LINE_H)
	return h
}

// A sentence to a line where they fit, or one after the other; `mid` puts them level with the button.
@(private = "file")
help_words_draw :: proc(dl: ^Draw_List, text: string, r: Rect, mid: bool, c: Color) {
	text := text
	fits := true
	for part in strings.split_lines(text, context.temp_allocator) do fits &&= measure_text(part, HELP_LINE_PT) <= r.w
	if fits {
		n := f32(strings.count(text, "\n") + 1)
		y := r.y + (mid ? max(0, (r.h - n * HELP_LINE_H) * 0.5) : 0)
		for part in strings.split_lines_iterator(&text) {
			draw_text(dl, part, r.x, y + HELP_LINE_H * 0.5 + HELP_LINE_PT * 0.35, HELP_LINE_PT, c)
			y += HELP_LINE_H
		}
		return
	}
	run, _ := strings.replace_all(text, "\n", " ", context.temp_allocator)
	_, h := measure_text_wrapped(run, r.w, HELP_LINE_PT, HELP_LINE_H)
	draw_text_wrapped(dl, run, r.x, r.y + (mid ? max(0, (r.h - h) * 0.5) : 0), r.w, HELP_LINE_PT, HELP_LINE_H, c)
}

// ── Doing it ─────────────────────────────────────────────────────────────────

help_run :: proc(app: ^App_State, id: Help_Topic) {
	h := &g_help
	if len(help_action_label(app, id)) == 0 do return
	// The dialog is in the middle of the window (settings_dialog_rect).
	win_w := h.pane.x - SETTINGS_RAIL_W + h.pane.x + h.pane.w
	win_h := h.pane.y * 2 + h.pane.h

	// These are pages of Settings.
	tab := Settings_Tab.Help
	#partial switch id {
	case .Permission: tab = .General
	case .Events:     tab = .Events
	case .Computer:   tab = .Hosts
	case .Tools:      tab = .Mcp
	case .Phone:      tab = .Phone
	}
	if tab != .Help {
		app.settings_tab = tab
		app.settings_scroll.offset = 0
		if tab == .Events && daemon_client_connected(&app.client) do _ = daemon_client_events_fetch(&app.client)
		return
	}

	// The rest happen in the window behind.
	cwd := help_changes_cwd(app)
	for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	in_chat := app.active_agent < 0 || (app.active_agent < app.agent_count && row_kind(&app.agents[app.active_agent]) == .Chat)
	switch id {
	case .Chat:
		start_new_chat_home(app)
	case .Ask_Another, .Split_Job:
		if !in_chat do start_new_chat_home(app) // a terminal or a note has no message box
		ft_run_action(app, id == .Ask_Another ? .Tag_Agent : .Many_Agents, win_w, win_h)
	case .Changes:
		diff_view_open(app, cwd, false)
	case .Canvas:
		ft_run_action(app, .Pinch_Canvas, win_w, win_h)
	case .Side_By_Side:
		_ = split_open_draft(app, .Row)
	case .Ring:
		ft_run_action(app, .Launch_Ring, win_w, win_h)
	case .Terminal:
		_ = terminal_open_here(app, !split_full(app))
	case .Notes:
		execute_launcher_item(app, Launcher_Item{kind = .Notes, id = "tool:notes"}, -2, false)
	case .Mark_Up:
		execute_launcher_item(app, Launcher_Item{kind = .Browser, id = "tool:browser"}, -2, false)
	case .Schedule:
		ft_run_action(app, .Scheduled, win_w, win_h)
	case .Use_Apps:
		ft_run_action(app, .Computer_Use, win_w, win_h)
	case .Undo, .Permission, .Events, .Computer, .Tools, .Phone:
	}
}

help_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	h := &g_help
	if !rect_contains(h.vp, x, y) do return false
	hit :: proc(r: Rect, x, y: f32) -> bool {return r.w > 0 && rect_contains(r, x, y)}
	h.keyed = false
	if hit(h.act_r, x, y) {
		help_run(app, h.ribbon.id)
		return true
	}
	for id in Help_Topic {
		if hit(h.row_r[id], x, y) {
			help_pick(h, id)
			help_show_stage(app)
			return true
		}
	}
	if hit(h.stage, x, y) { // once more
		help_pick(h, h.ribbon.id)
		return true
	}
	for l in Help_Link {
		if !hit(h.link_r[l], x, y) do continue
		switch l {
		case .Keys:
			app.settings_tab = .Keyboard
			app.settings_scroll.offset = 0
		case .Whats_New:
			whats_new_open(app, keep_overlays = true)
		case .Guides:
			diri_os_open_url("https://diri.sh/docs")
		}
		return true
	}
	return false
}

// In a short window the topics scroll: a pick goes back up to its picture.
@(private = "file")
help_show_stage :: proc(app: ^App_State) {
	if g_help.stage.y < g_help.vp.y do app.settings_scroll.offset = 0
}

// Arrows go between topics as they are laid out, ⏎ does the one shown.
help_settings_key :: proc(app: ^App_State, ev: Event) -> bool {
	if ev.kind != .Key_Down || ev.mods != 0 do return false
	h := &g_help
	dx, dy: f32
	#partial switch ev.key {
	case .Down:  dy = 1
	case .Up:    dy = -1
	case .Right: dx = 1
	case .Left:  dx = -1
	case .Enter:
		if h.act_r.w <= 0 do return false
		help_run(app, h.ribbon.id)
		return true
	case:
		return false
	}
	if next, ok := help_beside(h, dx, dy); ok {
		help_pick(h, next)
		h.keyed = true
		help_show_stage(app)
	}
	return true
}

// The nearest topic that way: down and up stay in the column, across keeps the height.
help_beside :: proc(h: ^Help_State, dx, dy: f32) -> (Help_Topic, bool) {
	at := h.row_r[h.ribbon.id]
	best := max(f32)
	found: Help_Topic
	ok := false
	for id in Help_Topic {
		r := h.row_r[id]
		if r.w <= 0 || id == h.ribbon.id do continue
		ox, oy := r.x - at.x, r.y - at.y
		far: f32
		if dy != 0 {
			if abs(ox) > 1 || oy * dy <= 0 do continue
			far = abs(oy)
		} else {
			if ox * dx <= 1 do continue
			far = abs(ox) * 100 + abs(oy)
		}
		if far < best do best, found, ok = far, id, true
	}
	return found, ok
}
