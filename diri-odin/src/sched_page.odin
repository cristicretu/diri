package diri

import "core:fmt"
import "core:strings"

// Scheduled is a page in the main pane, like a session or a new chat. While it is up no session is
// open underneath: nothing in the sidebar is selected but its own button, nothing hidden takes
// typing, and showing anything else (a session, the one that was open, a draft, a note, New) simply
// leaves it. ⌘W, or Escape on the list, goes back to what was there before.
//
//   List    sched_list.odin
//   Detail  a schedule: its prompt, when it runs, where, and its recent runs
//   Edit    sched_editor.odin, for a new one and for changes

SCHED_PAGE_W :: f32(680)
SCHED_HEAD_H :: f32(60)

Sched_From :: enum u8 {
	Home,
	Draft,
	Session,
	Split_Draft,
}

Sched_Act :: enum u8 {
	None,
	New,
	Row,
	Template, // arg = index into SCHED_TEMPLATES
	Switch,
	Back,
	Edit,
	Delete,
	Delete_Yes,
	Delete_No,
	Run_Now,
	Show_All,
	Wake,
	Wake_Help,
	Run,
	// Editor
	Field, // arg = Ed_Focus
	Day,   // arg = weekday
	Save,
	Cancel,
	Discard,
	Keep,
}

Sched_Hit :: struct {
	r:    Rect,
	act:  Sched_Act,
	arg:  int,
	head: bool, // in the header, which the rest scrolls under
}

Sched_View :: struct {
	page:          Sched_Page,
	page_id:       [64]u8,
	page_id_len:   int,
	wait_until:    f64, // just made: the daemon's list may not have it yet
	from:          Sched_From,
	from_tid:      [64]u8,
	from_tid_len:  int,
	from_group:    int,
	from_draft:    u32,
	sa:            Scroll_Area,
	sheet_r:       Rect,
	view_r:        Rect, // the part that scrolls
	hits:          [256]Sched_Hit,
	hit_n:         int,
	in_head:       bool,
	drawn_version: u64, // the list the hits were laid out from
	hover:         Fluid_Hover,
	confirm_del:   bool,
	prompt_all:    bool,
	check:         Ff_Check,
}

sched_ui_page_id :: proc() -> string {return string(g_sched_ui.page_id[:g_sched_ui.page_id_len])}

sched_ui_find :: proc(id: string) -> int {
	for &s, i in g_sched_ui.list do if s.id == id do return i
	return -1
}

// ── Coming and going ────────────────────────────────────────────────────────

sched_page_open :: proc(app: ^App_State, page: Sched_Page, id: string) {
	feature_tips_mark_used(.Scheduled)
	u := &g_sched_ui
	id := strings.clone(id, context.temp_allocator)
	if !sched_page_active(app) do page_enter(app)
	to := page
	if page == .List && sched_ed_dirty() do to = .Edit // unsaved changes wait here
	u.page = to
	if to != .Edit do u.page_id_len = set_buf(u.page_id[:], id)
	u.wait_until = 0
	u.sa = {}
	u.hover = {}
	u.hit_n = 0
	u.confirm_del = false
	u.prompt_all = false
	u.check = {}
	g_sched_list.keys = false
	diri_os_request_render()
}

// Puts away whatever the main pane shows, so nothing is left running under the page.
@(private = "file")
page_enter :: proc(app: ^App_State) {
	u := &g_sched_ui
	u.from, u.from_tid_len, u.from_group, u.from_draft = .Home, 0, app.new_chat_group, 0
	if app.active_agent >= 0 && app.active_agent < app.agent_count {
		u.from = .Session
		u.from_tid_len = set_buf(u.from_tid[:], agent_id(&app.agents[app.active_agent]))
		u.from_group = app.agents[app.active_agent].group
		app.prev_active_agent = app.active_agent
	} else if app.split_home_draft != 0 {
		u.from = .Split_Draft
		u.from_draft = app.split_home_draft
	} else if hd_current(app) >= 0 {
		u.from = .Draft
	}
	save_current_scroll_positions(app)
	thread_draft_leave(app) // thread_drafts.odin
	home_draft_leave(app)
	_ = app_set_active(app, -1)
	app.split_home_draft = 0
	app.words_sel = {}
	app.mention_popup.open = false
	app.beh.focused_id = ID_NONE
	u.chip_r, u.chip_x_r = {}, {}
}

sched_page_close :: proc() {
	g_sched_ui.page = .None
	g_sched_ui.page_id_len = 0
	sched_ed_leave()
}

// The page is what the main pane shows. Anything else being shown has already closed it.
sched_page_active :: proc(app: ^App_State) -> bool {
	u := &g_sched_ui
	if u.page == .None do return false
	if app.active_agent >= 0 || app.split_home_draft != 0 || hd_current(app) >= 0 {
		sched_page_close()
		return false
	}
	return true
}

// Back to what the page was opened over.
sched_page_leave :: proc(app: ^App_State) {
	u := &g_sched_ui
	sched_page_close()
	switch u.from {
	case .Session:
		tid := string(u.from_tid[:u.from_tid_len])
		for i in 0 ..< app.agent_count do if agent_id(&app.agents[i]) == tid {
			select_agent(app, i)
			return
		}
		start_new_chat_home(app, u.from_group)
	case .Split_Draft:
		if si, pi := split_find_draft(app, u.from_draft); si >= 0 {
			app.splits[si].focused = pi
			app.split_home_draft = u.from_draft
			thread_draft_bind(app) // its words come back
			app.beh.focused_id = ID_COMPOSER_INPUT
		} else {
			start_new_chat_home(app, u.from_group)
		}
	case .Draft:
		start_new_chat_home(app, u.from_group)
	case .Home:
		app.beh.focused_id = ID_COMPOSER_INPUT
	}
}

// ── Drawing ─────────────────────────────────────────────────────────────────

sched_hit :: proc(act: Sched_Act, r: Rect, arg := 0) {
	u := &g_sched_ui
	if u.hit_n >= len(u.hits) do return
	u.hits[u.hit_n] = Sched_Hit{r, act, arg, u.in_head}
	u.hit_n += 1
}

// The topmost thing at a point, as last drawn. Scrolled content doesn't reach under the header.
sched_hit_at :: proc(x, y: f32) -> Sched_Hit {
	u := &g_sched_ui
	if !rect_contains(u.sheet_r, x, y) do return {}
	for i := u.hit_n - 1; i >= 0; i -= 1 {
		h := u.hits[i]
		if rect_contains(h.r, x, y) && (y < u.view_r.y) == h.head do return h
	}
	return {}
}

// The shared highlight of a page's rows, kept in the page's own space so scrolling doesn't drag it.
sched_hover_frame :: proc(r: Rect, on: bool, top, dt: f32, anim: ^bool) -> Fluid_Hover {
	u := &g_sched_ui
	fluid_hover_target(&u.hover, ff_card_row_highlight(r), on)
	anim^ |= ff_hover_step(&u.hover, dt)
	h := u.hover
	h.y.value += top
	return h
}

// A text button; returns its rect. `right` is the edge it ends at.
@(private = "file")
button :: proc(dl: ^Draw_List, act: Sched_Act, label: string, right, y: f32, v: Button_Variant, th: ^Theme, mx, my: f32, live: bool) -> Rect {
	w := measure_text(label, 12.5, .Regular) + (v == .Ghost ? 22 : 26)
	r := Rect{right - w, y, w, 30}
	sched_hit(act, r)
	hov := live && rect_contains(r, mx, my)
	if act == .Delete_Yes || act == .Discard {
		if hov do draw_rect(dl, r, th.hover_fill, r.h * 0.5)
		draw_text_center(dl, label, r, 12.5, sbg_failed_color(th), .Regular)
		return r
	}
	draw_ff_button(dl, r, label, v, th, .Compact, hov, false, false)
	return r
}

sched_page_draw :: proc(dl: ^Draw_List, app: ^App_State, sheet: Rect, top: f32, th: ^Theme, mx, my: f32, blocked: bool, dt: f32, out_ime: ^[4]f32) -> (anim: bool) {
	g_login.wake_btn_r = {} // login_items.odin
	u := &g_sched_ui
	sched_button_note_active(app) // sched_button.odin: an opened run reads it
	if !sched_page_active(app) do return
	loc := app.locale
	now := diri_now_unix()
	u.sheet_r = sheet
	u.hit_n = 0
	u.drawn_version = u.version
	old := clip_push(dl, sheet)
	defer dl.clip = old

	live := !blocked && !sched_d1_asking() && !sched_ed_popup_open()
	pad: f32 = sheet.w < 560 ? 20 : 32
	w := min(SCHED_PAGE_W, sheet.w - pad * 2)
	x := sheet.x + (sheet.w - w) * 0.5
	pg := skin_page_rect(Rect{sheet.x, top, sheet.w, max(0, sheet.y + sheet.h - top)}) // skin_blades.odin
	skin_draw_page(dl, pg, th)
	page_th := skin_page_theme(th)
	th := &page_th
	hy := pg.y + 14
	u.view_r = Rect{pg.x, pg.y + SCHED_HEAD_H, pg.w, max(0, pg.h - SCHED_HEAD_H)}

	si := u.page == .Detail ? sched_ui_find(sched_ui_page_id()) : -1
	if u.page == .Detail && si < 0 && u.loaded && app.elapsed_sec >= u.wait_until do u.page = .List // deleted

	// Header: where you are on the left, what you can do on the right. It stays while the rest scrolls.
	rx := x + w
	u.in_head = true
	#partial switch u.page {
	case .List:
		r := button(dl, .New, sched_tr(loc, .New), rx, hy, .Outline, th, mx, my, live)
		draw_text_ellipsized(dl, sched_tr(loc, .Title), x, Rect{x, hy, w, 30}, r.x - x - 12, 20, th.text, .Semibold)
	case .Detail:
		label := sched_tr(loc, .Back)
		br := Rect{x - 8, hy, measure_text(label, 13, .Regular) + 30, 30}
		sched_hit(.Back, br)
		hov := live && rect_contains(br, mx, my)
		if hov do draw_rect(dl, br, th.hover_fill, 15)
		draw_ui_icon(dl, .Chevron_Left, br.x + 13, br.y + 15, 13, hov ? th.text : th.text_secondary)
		draw_text_centered_y(dl, label, br.x + 22, br, 13, hov ? th.text : th.text_secondary, .Regular)
		if si < 0 do break
		if u.confirm_del {
			rx = button(dl, .Delete_No, sched_tr(loc, .Cancel), rx, hy, .Ghost, th, mx, my, live).x - 2
			rx = button(dl, .Delete_Yes, sched_tr(loc, .Delete), rx, hy, .Ghost, th, mx, my, live).x - 6
			q := sched_tr(loc, .Delete_Ask)
			qw := measure_text(q, 12.5, .Regular)
			if rx - qw > br.x + br.w + 12 do draw_text_centered_y(dl, q, rx - qw, Rect{rx - qw, hy, qw, 30}, 12.5, th.text_secondary, .Regular)
		} else {
			rx = button(dl, .Delete, sched_tr(loc, .Delete), rx + 11, hy, .Ghost, th, mx, my, live).x - 2
			_ = button(dl, .Edit, sched_tr(loc, .Edit), rx, hy, .Ghost, th, mx, my, live)
		}
	case .Edit:
		if sched_ed_confirming() {
			rx = button(dl, .Keep, sched_tr(loc, .Keep_Editing), rx, hy, .Outline, th, mx, my, live).x - 4
			rx = button(dl, .Discard, sched_tr(loc, .Discard), rx, hy, .Ghost, th, mx, my, live).x - 6
			draw_text_ellipsized(dl, sched_tr(loc, .Discard_Ask), x, Rect{x, hy, w, 30}, rx - x, 13.5, th.text, .Medium)
		} else {
			r := button(dl, .Save, sched_tr(loc, .Save), rx, hy, .Primary, th, mx, my, live)
			tip(r, sched_tr(loc, .Save), "⌘↩", 0, !live)
			rx = button(dl, .Cancel, sched_tr(loc, .Cancel), r.x - 4, hy, .Ghost, th, mx, my, live).x - 6
			draw_text_ellipsized(dl, sched_ed_title(loc), x, Rect{x, hy, w, 30}, rx - x, 20, th.text, .Semibold)
		}
	}

	// Content
	u.in_head = false
	vp := u.view_r
	scroll_area_clamp(&u.sa, vp.h)
	moving := scroll_area_step(&u.sa, vp.h, dt)
	dl.clip = rect_intersect(old.w > 0 ? old : sheet, vp)
	fade := scroll_fade_push(dl, vp, u.sa.offset, u.sa.content_h)
	y := vp.y + 8 - scroll_shown(&u.sa)
	h: f32
	a: bool
	#partial switch u.page {
	case .List:   h, a = sched_list_draw(dl, app, x, y, w, vp, th, mx, my, live, now, dt)
	case .Detail: if si >= 0 do h, a = detail_draw(dl, app, si, x, y, w, vp, th, mx, my, live, now, dt)
	case .Edit:   h, a = sched_ed_draw(dl, app, x, y, w, vp, th, mx, my, live, now, dt, out_ime)
	}
	anim |= a
	u.sa.content_h = h + 48
	dl.fade = fade
	dl.clip = sheet
	anim |= moving
	anim |= draw_overlay_scrollbar(dl, vp, &u.sa, mx, my, th, dt)
	if u.page == .Edit do anim |= sched_ed_popup_draw(dl, app, sheet, th, mx, my, now, dt)
	sched_d1_prompt_draw(dl, sheet, loc, th, mx, my) // diri1_sched_ask.odin
	return
}

SCHED_PROMPT_LINES :: 6

@(private = "file")
detail_draw :: proc(dl: ^Draw_List, app: ^App_State, si: int, x, y0, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live_in: bool, now: i64, dt: f32) -> (h: f32, anim: bool) {
	u := &g_sched_ui
	s := &u.list[si]
	loc := app.locale
	live := live_in && rect_contains(vp, mx, my)
	y := y0

	// Name, Run now and the switch
	sw := Rect{x + w - skin_switch_w(), y + 5, skin_switch_w(), 20}
	sw_hov := live && rect_contains(sw, mx, my)
	draw_settings_switch(dl, sw, !s.paused, sw_hov, th)
	tip_hov(sw_hov, sw, sched_tr(loc, s.paused ? .Turn_On : .Turn_Off), "", 119)
	sched_hit(.Switch, rect_inset(sw, -7), si)
	rr := button(dl, .Run_Now, sched_tr(loc, .Run_Now), sw.x - 16, y, .Outline, th, mx, my, live)
	tw := rr.x - x - 16
	tl: [8]Wrapped_Line
	tn := wrap_text_lines(s.name, tw, 20, .Semibold, tl[:])
	if tn > 1 {
		draw_text(dl, s.name[tl[0].start:tl[0].end], x, y + 22, 20, th.text, .Semibold)
		draw_text_ellipsized(dl, s.name[tl[1].start:], x, Rect{x, y + 26, tw, 30}, tw, 20, th.text, .Semibold)
		if tn > 2 do tip(Rect{x, y, tw, 56}, s.name, "", 128, !live)
		y += 26
	} else {
		draw_text_ellipsized(dl, s.name, x, Rect{x, y, tw, 30}, tw, 20, th.text, .Semibold)
	}
	y += 42
	if s.paused && len(s.note) > 0 {
		draw_text_ellipsized(dl, sched_note_words(s, loc), x, Rect{x, y - 6, w, 20}, w, 13, th.text_secondary, .Regular)
		y += 22
	}

	// The prompt, as the agent gets it
	lines := make([dynamic]Composer_Wrapped_Line, 0, 64, context.temp_allocator)
	composer_wrap_lines(s.prompt, w, FF_AREA_PT, &lines)
	n := len(lines)
	if !u.prompt_all && n > SCHED_PROMPT_LINES + 2 do n = SCHED_PROMPT_LINES
	for ln, i in lines[:n] {
		ly := y + f32(i) * FF_AREA_LINE
		if ly > vp.y + vp.h || ly + FF_AREA_LINE < vp.y || ln.end <= ln.start do continue
		draw_text(dl, s.prompt[ln.start:ln.end], x, ly + FF_AREA_LINE * 0.5 + FF_AREA_PT * 0.35, FF_AREA_PT, th.text, .Regular)
	}
	y += f32(n) * FF_AREA_LINE
	if len(lines) > SCHED_PROMPT_LINES + 2 {
		label := sched_tr(loc, u.prompt_all ? .Show_Less : .Show_All)
		br := Rect{x - 10, y + 4, measure_text(label, 12.5, .Regular) + 20, 26}
		hov := live && rect_contains(br, mx, my)
		if hov do draw_rect(dl, br, th.hover_fill, 13)
		draw_text_centered_y(dl, label, x, br, 12.5, hov ? th.text : th.text_secondary, .Regular)
		sched_hit(.Show_All, br)
		y += 32
	}
	y += 22

	// When, where and who
	ROW :: f32(42)
	has_args := len(s.extra_args) > 0
	has_gate := len(s.gate_script) > 0
	keys: [6]Sched_Str = {.When, .Next_Run, .Project, .Agent, .Arguments, .Gate_Script}
	vals: [6]string = {
		sched_rule_words(s.rule, now, SCHED_LOCAL_ZONE, loc),
		s.next_due > 0 ? sched_cap(sched_when_words(s.next_due, now, SCHED_LOCAL_ZONE, loc)) : sched_tr(loc, .None),
		sched_project_words(app, s.group_idx, s.cwd, s.host),
		sched_agent_words(s.model_id, s.effort),
		s.extra_args,
		has_gate ? fmt.tprintf("%s · %d s", s.gate_script, sched_gate_timeout_clamp(s.gate_timeout_s)) : "",
	}
	msg, help := "", ""
	busy := false
	if HAS_WAKE && s.wake_mac && !s.paused && !(u.wake_helper && u.wake_ok) do msg, help, busy = login_wake_state(app, u) // login_items.odin
	help_w := len(help) > 0 ? measure_text(help, 12.5, .Regular) + 24 : 0
	wake_x := x + FF_CARD_PAD + 26
	msg_w := x + w - FF_CARD_PAD - wake_x - (help_w > 0 ? help_w + 12 : 0)
	msg_lines: [8]Wrapped_Line
	msg_n := len(msg) > 0 ? wrap_text_lines(msg, msg_w, 12.5, .Regular, msg_lines[:]) : 0
	wake_h := HAS_WAKE ? ROW + (msg_n > 0 ? f32(msg_n) * 18 + 10 : 0) : 0
	rows := (s.paused ? 3 : 4) + (has_args ? 1 : 0) + (has_gate ? 1 : 0)
	card := Rect{x, y, w, f32(rows) * ROW + wake_h}
	ff_card(dl, card, th)
	for k, i in keys {
		if k == .Next_Run && s.paused do continue
		if k == .Arguments && !has_args do continue
		if k == .Gate_Script && !has_gate do continue
		r := Rect{x, y, w, ROW}
		if i > 0 do ff_card_divider(dl, card, y, nil, th)
		kw := measure_text(sched_tr(loc, k), 13, .Regular)
		draw_text_centered_y(dl, sched_tr(loc, k), x + FF_CARD_PAD, r, 13, th.text_secondary, .Regular)
		avail := w - FF_CARD_PAD * 2 - kw - 20
		val_pt: f32 = k == .Gate_Script ? 12.5 : 13
		val_style: Font_Style = k == .Gate_Script ? .Mono : .Regular
		vw := measure_text(vals[i], val_pt, val_style)
		if vw > avail {
			draw_text_ellipsized(dl, vals[i], x + w - FF_CARD_PAD - avail, r, avail, val_pt, th.text, val_style)
			tip(r, vals[i], "", 130 + i, !live)
		} else {
			draw_text_centered_y(dl, vals[i], x + w - FF_CARD_PAD - vw, r, val_pt, th.text, val_style)
		}
		y += ROW
	}
	when HAS_WAKE {
		ff_card_divider(dl, card, y, nil, th)
		label := sched_tr(loc, .Wake)
		lr := Rect{x + FF_CARD_PAD - 6, y + 7, min(measure_text(label, 13, .Regular) + 38, w - FF_CARD_PAD), 28}
		anim |= ff_checkbox(dl, Rect{x + FF_CARD_PAD, y + (ROW - 16) * 0.5, 16, 16}, &u.check, s.wake_mac, live && rect_contains(lr, mx, my), false, th, dt)
		draw_text_ellipsized(dl, label, wake_x, Rect{wake_x, y, w, ROW}, x + w - FF_CARD_PAD - wake_x, 13, th.text, .Regular)
		sched_hit(.Wake, lr)
		if msg_n > 0 {
			my0 := y + ROW - 8
			for ln, i in msg_lines[:msg_n] do draw_text(dl, msg[ln.start:ln.end], wake_x, my0 + f32(i) * 18 + 13, 12.5, th.text_secondary, .Regular)
			if help_w > 0 {
				br := Rect{x + w - FF_CARD_PAD - help_w, my0 + f32(msg_n) * 9 - 14, help_w, 28}
				g_login.wake_btn_r = br
				sched_hit(.Wake_Help, br)
				draw_ff_button(dl, br, help, .Outline, th, .Compact, live && !busy && rect_contains(br, mx, my), false, false)
			}
		}
	}
	y += wake_h + SCHED_GAP

	// Recent runs. Each one that has a session opens it.
	draw_text_centered_y(dl, sched_tr(loc, .Runs), x + 2, Rect{x, y, w, 20}, 12.5, th.text_secondary, .Regular)
	y += SCHED_SECTION_H
	if len(s.runs) == 0 {
		draw_text_centered_y(dl, sched_tr(loc, .No_Runs), x + 2, Rect{x, y - 4, w, 20}, 13.5, th.text, .Regular)
		return y + 20 - y0, anim
	}
	card = Rect{x, y, w, f32(len(s.runs)) * ROW}
	ff_card(dl, card, th)
	hot := -1
	if live do for &r, k in s.runs do if len(r.tid) > 0 && rect_contains(Rect{x, y + f32(k) * ROW, w, ROW - 1}, mx, my) do hot = k
	fh := sched_hover_frame(Rect{x, y - y0 + f32(hot) * ROW, w, ROW}, hot >= 0, y0, dt, &anim)
	draw_fluid_hover(dl, &fh, th.hover_fill, FF_CARD_RADIUS - 4)
	tcol := min(f32(132), w * 0.36)
	for &r, k in s.runs {
		row := Rect{x, y, w, ROW}
		y += ROW
		if row.y > vp.y + vp.h || row.y + ROW < vp.y do continue
		if k > 0 do ff_card_divider(dl, card, row.y, &fh, th)
		opens := len(r.tid) > 0
		if opens do sched_hit(.Run, row, k)
		draw_text_ellipsized(dl, sched_cap(sched_when_words(sched_run_time(&r), now, SCHED_LOCAL_ZONE, loc)), x + FF_CARD_PAD, row, tcol - 10, 13, th.text, .Regular)
		tx := x + FF_CARD_PAD + tcol
		words, _ := strings.replace_all(sched_run_words(&r, loc), "\n", " ", context.temp_allocator)
		ww := max(0, x + w - FF_CARD_PAD - 18 - tx)
		if measure_text(words, 13, .Regular) > ww do tip(row, words, "", 140 + k, !live)
		draw_text_ellipsized(dl, words, tx, row, ww, 13, r.state == .Failed ? sbg_failed_color(th) : th.text_secondary, .Regular)
		if opens do draw_ui_icon(dl, .Chevron_Right, x + w - FF_CARD_PAD - 4, row.y + ROW * 0.5, 12, k == hot ? th.text : th.text_muted)
	}
	return y - y0, anim
}

sched_page_cursor :: proc(app: ^App_State, x, y: f32) -> Cursor_Kind {
	if sched_d1_asking() do return .Arrow
	if sched_ed_popup_open() do return .Arrow
	h := sched_hit_at(x, y)
	if h.act == .None do return .Arrow
	if h.act == .Field && sched_ed_is_text(Ed_Focus(h.arg)) do return .IBeam
	return .Pointer
}

// ── Events ──────────────────────────────────────────────────────────────────

// ⌘ shortcuts that go somewhere else or concern the whole window. The rest have nothing to act on
// here: the session they would change isn't showing.
@(private = "file")
global_key :: proc(ev: Event) -> bool {
	#partial switch ev.key {
	case .K, .P, .N, .T, .J, .B, .L, .Slash, .Backslash, .Comma, .LBracket, .RBracket, .Equal, .Minus, .Num_0, .Num_1 ..= .Num_9:
		return true
	case .Up, .Down: // previous / next session, unless a field is being edited
		return (ev.mods == MOD_CMD || ev.mods == MOD_CMD | MOD_ALT) && !sched_ed_takes_text(&g_app)
	}
	return false
}

// Events for the page and the composer chip. Returns true when consumed.
sched_event :: proc(app: ^App_State, ev: Event) -> bool {
	u := &g_sched_ui
	if ev.kind == .Mouse_Down && app.beh.overlay_count == 0 {
		// Composer schedule chip: opt-in toggle. Clicking unarmed arms scheduling on Return;
		// clicking ✕ or the armed chip disarms it so Return sends normally again.
		if u.chip_x_r.w > 0 && rect_contains(u.chip_x_r, ev.x, ev.y) {
			sched_composer_disarm()
			app.beh.focused_id = ID_COMPOSER_INPUT
			diri_os_request_render()
			return true
		}
		if u.chip_r.w > 0 && rect_contains(u.chip_r, ev.x, ev.y) {
			if u.armed do sched_composer_disarm()
			else do sched_composer_arm(app)
			app.beh.focused_id = ID_COMPOSER_INPUT
			diri_os_request_render()
			return true
		}
	}
	if !sched_page_active(app) do return false
	if app.beh.overlay_count > 0 {
		sched_ed_popup_close()
		return false
	}
	if sched_d1_event(app, ev) do return true // diri1_sched_ask.odin
	inside := rect_contains(u.sheet_r, ev.x, ev.y)

	#partial switch ev.kind {
	case .Key_Down:
		cmd := ev.mods & MOD_CMD != 0
		if cmd && ev.key == .W {
			sched_page_leave(app)
			return true
		}
		if u.page == .Edit && sched_ed_key(app, ev) do return true
		if cmd {
			ec := edit_cmd_from_key(ev.key, ev.mods) // edit_commands.odin; without a field ⌘Z still reopens a closed session
			model_pop := u.page == .Edit && g_sched_ed.open && g_sched_ed.pop == .Model
			if ec != .None do return !(sched_ed_takes_text(app) || model_pop) && ec != .Undo && ec != .Redo
			return !global_key(ev)
		}
		#partial switch u.page {
		case .List:
			if ev.key == .Escape do sched_page_leave(app)
			else do _ = sched_list_key(app, ev.key)
		case .Detail:
			if ev.key != .Escape do break
			if u.confirm_del do u.confirm_del = false
			else do sched_page_open(app, .List, "")
		}
		return true

	case .Text, .IME_Marked:
		if u.page == .Edit do sched_ed_text(app, ev)
		if u.page == .List && ev.kind == .Text && ev.text_len == 1 && ev.text[0] == ' ' do _ = sched_list_key(app, .Space)
		return true

	case .Scroll:
		if !inside do return false
		if u.page == .Edit && sched_ed_wheel(ev) do return true
		scroll_area_wheel(&u.sa, ev.dy, u.view_r.h, ev.phase)
		g_sched_list.keys = false
		return true

	case .Mouse_Move:
		if ev.x != app.mouse_x || ev.y != app.mouse_y do g_sched_list.keys = false
		if scroll_area_pointer_move(&u.sa, u.view_r, ev.y) do return false
		if u.page == .Edit do sched_ed_move(app, ev)
		return false // the app keeps the pointer

	case .Mouse_Up:
		scroll_area_pointer_up(&u.sa)
		sched_ed_up()
		return false

	case .Right_Mouse_Down:
		if !inside do return false
		if u.page == .Edit do sched_ed_press(app, ev) // select what the menu acts on
		return !sched_ed_takes_text(app)

	case .Drag_Update, .Drop_Files:
		return inside

	case .Mouse_Down:
		if !inside {
			sched_ed_popup_close()
			return false
		}
		if u.page == .Edit && sched_ed_press(app, ev) do return true
		if ev.y < u.view_r.y - SCHED_HEAD_H do return false // the title bar strip: sidebar button, dragging the window
		app.mouse_x, app.mouse_y, app.mouse_down = ev.x, ev.y, true
		sbsel_clear(app)
		if rect_contains(u.view_r, ev.x, ev.y) && scroll_area_pointer_down(&u.sa, u.view_r, ev.x, ev.y) do return true
		h := sched_hit_at(ev.x, ev.y)
		if u.drawn_version == u.version || u.page == .Edit do act(app, h)
		diri_os_request_render()
		return true
	}
	return false
}

@(private = "file")
act :: proc(app: ^App_State, h: Sched_Hit) {
	u := &g_sched_ui
	if h.act != .Delete do u.confirm_del = false
	id := sched_ui_page_id()
	si := u.page == .Detail ? sched_ui_find(id) : -1
	switch h.act {
	case .None:
	case .New:
		sched_ed_begin(app, nil)
	case .Row:
		if h.arg < len(u.list) do sched_page_open(app, .Detail, u.list[h.arg].id)
	case .Template:
		sched_ed_begin_template(app, h.arg)
	case .Switch:
		sched_list_toggle(app, h.arg)
	case .Back:
		sched_page_open(app, .List, "")
	case .Edit:
		if si >= 0 do sched_ed_begin(app, &u.list[si])
	case .Delete:
		u.confirm_del = true
	case .Delete_No:
	case .Delete_Yes:
		sched_send_simple(app, "sched_delete", id)
		if si >= 0 && daemon_client_connected(&app.client) { // gone at once; the next sched_state confirms
			copy(u.list[si:], u.list[si + 1:])
			u.list = u.list[:len(u.list) - 1]
			u.version += 1
		}
		sched_page_open(app, .List, "")
	case .Run_Now:
		sched_send_simple(app, "sched_run_now", id)
	case .Show_All:
		u.prompt_all = !u.prompt_all
	case .Wake:
		if si < 0 do return
		s := &u.list[si]
		sched_send_simple(app, "sched_set", id, s.wake_mac ? `,"wake_mac":false` : `,"wake_mac":true`)
		s.wake_mac = !s.wake_mac
	case .Wake_Help:
		_ = login_wake_click(h.r.x + 1, h.r.y + 1) // login_items.odin
	case .Run:
		sched_open_run(app, si, h.arg)
	case .Field, .Day, .Save, .Cancel, .Discard, .Keep:
		sched_ed_act(app, h)
	}
}

_ :: fmt
