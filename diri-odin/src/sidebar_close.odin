package diri

import "core:fmt"
import "core:strings"

// ── Closing sessions ─────────────────────────────────────────────────────────
// One path for every close a person asks for: ⌘W, middle-click, the row menu and ⌫. It acts on the
// whole sidebar selection when there is one, asks first unless Settings › General says not to, and then shows
// the session that was open before instead of the new-session view. A shell that ends by itself lands
// the same way (term_end.odin).
//
// Where it lands: another pane of the same split, else the session viewed last, else the nearest one in
// the sidebar (above, or below when it was the top one). Closed chats are put away, so they are never
// opened by a close; the new-session view shows only when nothing else is left.
//
// A chat that is closed goes to Closed, under the list (sidebar_g.odin): nothing in it ends, a click opens
// it again, and work it was doing carries on. Closing it there puts it in History, as every close did
// before. Terminals, notes, browsers and sessions on another machine have nothing to come back to once
// closed, so they end; ⌘Z brings back either kind.

SBC_HIST :: 32
ID_CLOSE_CONFIRM :: Widget_Id(189)
CLOSE_ASK_FROM :: 5 // ⌫ on this many rows asks first, whatever the setting, when some of them would end

Sbc_Press :: enum u8 {None, Ok, No, Skip}

Sidebar_Close_State :: struct {
	hist:    [SBC_HIST]Sbsel_Id, // sessions in the order they were last open, newest first
	hist_n:  int,
	confirm: bool, // Settings › General › Ask before closing a session (on unless turned off)
	// What the open question is about.
	ids:     [MAX_AGENTS]Sbsel_Id,
	ids_n:   int,
	draft1:  int, // a draft instead, + 1
	group:   bool, // a whole project: its rows with no session behind them go too
	skip:    bool, // Don't ask again is ticked
	check:   Ff_Check,
	press:   Sbc_Press, // held down; it counts when let go there
	ok_r:    Rect,
	no_r:    Rect,
	skip_r:  Rect, // zero while the setting is off: nothing left to turn off
}

// Once per frame: one id compare when nothing changed.
sbc_track :: proc(app: ^App_State) {
	a := app.active_agent
	if a < 0 || a >= app.agent_count do return
	id := agent_id(&app.agents[a])
	st := &app.sbc
	if len(id) == 0 || (st.hist_n > 0 && sbsel_id_str(&st.hist[0]) == id) do return
	at := st.hist_n
	for i in 0 ..< st.hist_n {
		if sbsel_id_str(&st.hist[i]) == id {
			at = i
			break
		}
	}
	if at == st.hist_n {
		if st.hist_n < SBC_HIST do st.hist_n += 1
		at = st.hist_n - 1
	}
	for i := at; i > 0; i -= 1 do st.hist[i] = st.hist[i - 1]
	sbsel_id_set(&st.hist[0], id)
}

@(private = "file")
sbc_in :: proc(ids: []Sbsel_Id, id: string) -> bool {
	for &d in ids do if sbsel_id_str(&d) == id do return true
	return false
}

// The session to show once `ids` are closed; empty when the open one is not among them, or when no
// other is left. Asked before the close, while the sidebar order still holds.
sbc_next :: proc(app: ^App_State, ids: []Sbsel_Id) -> (next: Sbsel_Id) {
	open := app.active_agent
	if open < 0 || open >= app.agent_count do open = -1
	if open >= 0 && !sbc_in(ids, agent_id(&app.agents[open])) do return
	if open < 0 && len(ids) > 0 do return // a new session is on screen: a row closing elsewhere leaves it there

	can :: proc(app: ^App_State, ids: []Sbsel_Id, i: int) -> bool {
		if i < 0 || i >= app.agent_count || i == app.active_agent do return false
		id := agent_id(&app.agents[i])
		if len(id) == 0 || sbc_in(ids, id) || row_dup_hidden(&app.agents[i]) do return false
		return !sbg_closed_now(app, i)
	}

	// The rest of its split stays on screen.
	if si, pi := find_split_for_agent(app, open); open >= 0 && si >= 0 {
		sp := &app.splits[si]
		for r in app.split_vis.recent { // the one used before it
			k := split_pane_of_key(sp, r)
			if k < 0 || k == pi || sp.panes[k] < 0 || sbc_in(ids, agent_id(&app.agents[sp.panes[k]])) do continue
			sbsel_id_set(&next, agent_id(&app.agents[sp.panes[k]]))
			return
		}
		for step in 1 ..< sp.pane_count {
			for k in ([2]int{pi - step, pi + step}) {
				if k < 0 || k >= sp.pane_count do continue
				p := sp.panes[k]
				if p < 0 || p >= app.agent_count || sbc_in(ids, agent_id(&app.agents[p])) do continue
				sbsel_id_set(&next, agent_id(&app.agents[p]))
				return
			}
		}
	}
	st := &app.sbc
	for h in 0 ..< st.hist_n {
		if can(app, ids, find_agent_idx_by_id(app, sbsel_id_str(&st.hist[h]))) do return st.hist[h]
	}

	// Never looked at another one: the nearest row, preferring rows that show (not in a closed folder).
	c := &app.sbg
	at := -1
	for k in 0 ..< c.count {
		i := int(c.items[k].idx)
		if open >= 0 ? i == open : (i < app.agent_count && app.agents[i].group == app.new_chat_group) {
			at = k
			break
		}
	}
	for shown in ([2]bool{true, false}) {
		for k := at; k >= 0 && k < c.count; k -= 1 {
			i := int(c.items[k].idx)
			if can(app, ids, i) && (!shown || sbc_shown(app, i)) {
				sbsel_id_set(&next, agent_id(&app.agents[i]))
				return
			}
		}
		for k in max(at, 0) ..< c.count {
			i := int(c.items[k].idx)
			if can(app, ids, i) && (!shown || sbc_shown(app, i)) {
				sbsel_id_set(&next, agent_id(&app.agents[i]))
				return
			}
		}
	}
	return
}

@(private = "file")
sbc_prev_ok :: proc(app: ^App_State, i: int) -> bool {
	return i >= 0 && i != app.active_agent && !sbg_closed_now(app, i)
}

// The session that was open before this one, or -1.
sbc_previous :: proc(app: ^App_State) -> int {
	st := &app.sbc
	for h in 0 ..< min(st.hist_n, 3) do if i := find_agent_idx_by_id(app, sbsel_id_str(&st.hist[h])); sbc_prev_ok(app, i) do return i
	return -1
}

@(private = "file")
sbc_shown :: proc(app: ^App_State, i: int) -> bool {
	if si, _ := find_split_for_agent(app, i); si >= 0 do return true
	return app.sbg.pass > 0 && app.sbg.row_pass[i] == app.sbg.pass
}

sbc_land :: proc(app: ^App_State, next: ^Sbsel_Id) {
	if next.n == 0 do return
	i := find_agent_idx_by_id(app, sbsel_id_str(next))
	if i < 0 || i == app.active_agent do return
	peeking, peek := app.sidebar_peeking, app.peek_sp.target
	select_agent(app, i)
	app.sidebar_peeking, app.peek_sp.target = peeking, peek // a close from the floating sidebar keeps it open
}

// The open session is about to close and only ⌘D panes are left of its split: one of those is next, so
// the split stays on screen. Called before sbc_next, which then has nothing to add.
sbc_keep_drafts :: proc(app: ^App_State, ids: []Sbsel_Id) {
	open := app.active_agent
	if open < 0 || open >= app.agent_count || !sbc_in(ids, agent_id(&app.agents[open])) do return
	si, _ := find_split_for_agent(app, open)
	if si < 0 do return
	sp := &app.splits[si]
	draft := -1
	for pi in 0 ..< sp.pane_count {
		if split_is_draft(sp, pi) {
			if draft < 0 do draft = pi
		} else if p := sp.panes[pi]; p >= 0 && p < app.agent_count && !sbc_in(ids, agent_id(&app.agents[p])) {
			return // another session of the split takes over (sbc_next)
		}
	}
	if draft >= 0 do focus_split_pane(app, si, draft)
}

// Closing or removing a whole project.
sbc_next_without_group :: proc(app: ^App_State, g: int, keep_drafts := false) -> Sbsel_Id {
	if app.active_agent < 0 do return {} // the new-session view stays
	ids: [MAX_AGENTS]Sbsel_Id
	n := 0
	for i in 0 ..< app.agent_count {
		if app.agents[i].group != g do continue
		sbsel_id_set(&ids[n], agent_id(&app.agents[i]))
		n += 1
	}
	if keep_drafts do sbc_keep_drafts(app, ids[:n])
	return sbc_next(app, ids[:n])
}

// ── Requests ────────────────────────────────────────────────────────────────

// Whether closing `ids` takes away anything worth a question. A blank note has nothing in it, and a chat
// that is in Closed already only moves on to History.
@(private = "file")
sbc_worth_asking :: proc(app: ^App_State, ids: []Sbsel_Id) -> bool {
	for &d in ids {
		i := find_agent_idx_by_id(app, sbsel_id_str(&d))
		if i < 0 || (sbg_closed_now(app, i) && sbc_shelves(app, i)) do continue
		if a := &app.agents[i]; row_kind(a) == .Note {
			if ed := row_note(app, a); ed != nil && ed.loaded {
				note_commit_active_field(ed)
				if note_doc_is_blank(&ed.doc) do continue
			}
		}
		return true
	}
	return false
}

sbc_close :: proc(app: ^App_State, ids: []Sbsel_Id) {
	if len(ids) == 0 do return
	if app.sbc.confirm && sbc_worth_asking(app, ids) {
		app.sbc.ids_n = copy(app.sbc.ids[:], ids)
		app.sbc.draft1 = 0
		sbc_ask(app)
		return
	}
	_ = sbsel_bulk_close(app, ids)
	sbsel_clear(app)
}

// Row `idx` is kept when it is closed: a chat, on this machine.
sbc_shelves :: proc(app: ^App_State, idx: int) -> bool {
	a := &app.agents[idx]
	return row_kind(a) == .Chat && len(agent_id(a)) > 0 && !remote_agent_is(a)
}

// Puts chat `idx` in Closed. What is on screen, its split and ⌘Z behave as when a session leaves the list
// (close_session_at), but its row, its run and the words typed in it stay.
sbc_shelve :: proc(app: ^App_State, idx: int, keep_redo := false) {
	a := &app.agents[idx]
	was, _ := ui_view_get(&app.ui_view, agent_id(a))
	undo_closed_push(app, Closed_Local_Entry{orig_idx = idx, agent = a^, split = split_undo_note(app, idx), tick = undo_tick_next(app), shelf = true, view = was}, keep_redo)
	shown := split_active_index(app)
	save_current_scroll_positions(app)
	if app.active_agent == idx {
		thread_draft_leave(app)
		_ = app_set_active(app, -1)
		app.words_sel = {}
	}
	if si, pi := find_split_for_agent(app, idx); si >= 0 {
		split_drop_pane(&app.splits[si], pi, si == shown ? &app.split_vis : nil)
		split_settle(app, si, si == shown)
	}
	sbg_settle(app, idx, true)
}

// The project menu's Close all.
sbc_close_group :: proc(app: ^App_State, g: int) {
	ids: [MAX_AGENTS]Sbsel_Id
	n := 0
	for i in 0 ..< app.agent_count {
		if app.agents[i].group != g || app.agents[i].archived || len(agent_id(&app.agents[i])) == 0 || sbg_closed_now(app, i) do continue
		sbsel_id_set(&ids[n], agent_id(&app.agents[i]))
		n += 1
	}
	if !app.sbc.confirm || !sbc_worth_asking(app, ids[:n]) {
		_ = close_all_sessions_in_project(app, g)
		return
	}
	sbc_close(app, ids[:n])
	app.sbc.group = true
}

// ⌫: one key with nothing held, so it asks before it ends many terminals at once.
sbc_close_bare :: proc(app: ^App_State, ids: []Sbsel_Id) {
	ends := false
	for &d in ids do if i := find_agent_idx_by_id(app, sbsel_id_str(&d)); i >= 0 && !sbc_shelves(app, i) do ends = true
	if !ends || len(ids) < CLOSE_ASK_FROM || app.sbc.confirm {
		sbc_close(app, ids)
		return
	}
	app.sbc.ids_n = copy(app.sbc.ids[:], ids)
	app.sbc.draft1 = 0
	sbc_ask(app)
}

sbc_close_one :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	one: [1]Sbsel_Id
	sbsel_id_set(&one[0], agent_id(&app.agents[idx]))
	if one[0].n == 0 {
		close_session_at(app, idx)
		return
	}
	sbc_close(app, one[:])
}

sbc_close_draft :: proc(app: ^App_State, i: int) {
	if i < 0 || i >= MAX_HOME_DRAFTS || !app.home_drafts.d[i].used do return
	if app.sbc.confirm && len(strings.trim_space(hd_text(&app.home_drafts.d[i]))) > 0 {
		app.sbc.ids_n = 0
		app.sbc.draft1 = i + 1
		sbc_ask(app)
		return
	}
	home_draft_discard(app, i)
}

// ⌘W, ✕ and middle-click on a pane: its session closes, as it would outside a split, and the pane with it.
// Remove from split (the menus) is how a session leaves without closing.
sbc_close_pane :: proc(app: ^App_State, si, pi: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active || pi < 0 || pi >= app.splits[si].pane_count do return
	if split_is_draft(&app.splits[si], pi) do split_pane_close(app, si, pi)
	else do sbc_close_one(app, app.splits[si].panes[pi])
}

// ⌘W with no menu open.
sbc_close_key :: proc(app: ^App_State, sg: ^Sidebar_Geom) {
	units: [192]Sbsel_Unit
	nu := sbsel_units(sg, units[:])
	if sbsel_count_units(app, units[:nu]) >= 2 {
		ids: [MAX_AGENTS]Sbsel_Id
		n := sbsel_targets(app, units[:nu], ids[:])
		sbc_close(app, ids[:n])
	} else if si := split_active_index(app); si >= 0 {
		sbc_close_pane(app, si, app.splits[si].focused)
	} else if app.active_agent >= 0 && app.active_agent < app.agent_count {
		sbc_close_one(app, app.active_agent)
	} else if i := hd_current(app); i >= 0 {
		home_draft_frame_sync(app) // what was typed since the last frame counts
		sbc_close_draft(app, i)
	} else {
		next := sbc_next(app, nil)
		sbc_land(app, &next)
	}
}

// Middle-click in the sidebar list: closes the row under the pointer, or the selection it is part of. On a
// split that is the pane under the pointer.
sbc_middle_click :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) {
	if !sbg_list_hit(sg, x, y) do return
	units: [192]Sbsel_Unit
	nu := sbsel_units(sg, units[:])
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		if !rect_contains(row.r, x, y) do continue
		#partial switch row.kind {
		case .Draft:
			sbc_close_draft(app, row.agent_idx)
		case .Agent, .Split:
			ids: [MAX_AGENTS]Sbsel_Id
			n, bulk := sbsel_targets_for(app, units[:nu], sbsel_unit_at_row(sg, units[:nu], ri), ids[:])
			if bulk {
				sbc_close(app, ids[:n])
			} else if row.kind == .Agent {
				sbc_close_one(app, row.agent_idx)
			} else {
				sp := &app.splits[row.split_idx]
				if pi := -1 - row.agent_idx; split_is_draft(sp, pi) do sbc_close_pane(app, row.split_idx, pi) // a pane with no session yet
			}
		}
		return
	}
}

// ── Ask before closing ──────────────────────────────────────────────────────

Sbc_Str :: enum u8 {
	Setting,
	Title_One,
	Title_Many,
	Title_Draft,
	Note_Closed_One,  // where it goes, or how to get it back
	Note_Closed_Some,
	Note_Busy_One,
	Note_Busy_Some,
	Note_Keys_One,
	Note_Keys_Some,
	Note_Host_One,
	Note_Host_Some,
	Cancel,
	Close,
	Discard,
	Skip,
}

SBC_STRINGS := [Locale][Sbc_Str]string{
	.EN = {
		.Setting          = "Ask before closing a session",
		.Title_One        = "Close “%s”?",
		.Title_Many       = "Close %d sessions?",
		.Title_Draft      = "Discard this draft?",
		.Note_Closed_One  = "You can reopen it from Closed.",
		.Note_Closed_Some = "You can reopen them from Closed.",
		.Note_Busy_One    = "It will keep working in Closed.",
		.Note_Busy_Some   = "Unfinished work carries on in Closed.",
		.Note_Keys_One    = "You can reopen it with %s.",
		.Note_Keys_Some   = "You can reopen them with %s.",
		.Note_Host_One    = "It ends on %s and can’t be reopened.",
		.Note_Host_Some   = "Those on other machines can’t be reopened.",
		.Cancel           = "Cancel",
		.Close            = "Close",
		.Discard          = "Discard",
		.Skip             = "Don’t ask again",
	},
	.ES = {
		.Setting          = "Preguntar antes de cerrar una sesión",
		.Title_One        = "¿Cerrar «%s»?",
		.Title_Many       = "¿Cerrar %d sesiones?",
		.Title_Draft      = "¿Descartar este borrador?",
		.Note_Closed_One  = "Puedes reabrirla desde Cerrados.",
		.Note_Closed_Some = "Puedes reabrirlas desde Cerrados.",
		.Note_Busy_One    = "Seguirá trabajando en Cerrados.",
		.Note_Busy_Some   = "El trabajo pendiente sigue en Cerrados.",
		.Note_Keys_One    = "Puedes reabrirla con %s.",
		.Note_Keys_Some   = "Puedes reabrirlas con %s.",
		.Note_Host_One    = "Termina en %s y no se puede reabrir.",
		.Note_Host_Some   = "Las de otras máquinas no se pueden reabrir.",
		.Cancel           = "Cancelar",
		.Close            = "Cerrar",
		.Discard          = "Descartar",
		.Skip             = "No volver a preguntar",
	},
	.ZH = {
		.Setting          = "关闭会话前询问",
		.Title_One        = "关闭“%s”？",
		.Title_Many       = "关闭 %d 个会话？",
		.Title_Draft      = "丢弃此草稿？",
		.Note_Closed_One  = "可以从“已关闭”中重新打开。",
		.Note_Closed_Some = "可以从“已关闭”中重新打开。",
		.Note_Busy_One    = "它会在“已关闭”中继续工作。",
		.Note_Busy_Some   = "未完成的工作会在“已关闭”中继续。",
		.Note_Keys_One    = "可以用 %s 重新打开。",
		.Note_Keys_Some   = "可以用 %s 重新打开。",
		.Note_Host_One    = "它会在 %s 上结束，无法重新打开。",
		.Note_Host_Some   = "其他机器上的会话无法重新打开。",
		.Cancel           = "取消",
		.Close            = "关闭",
		.Discard          = "丢弃",
		.Skip             = "不再询问",
	},
}

sbc_tr :: proc(loc: Locale, s: Sbc_Str) -> string {return SBC_STRINGS[loc][s]}

// An alert: what it is about in bold, one line on what happens to it, the box that turns the question off,
// and two buttons that share the width. Close sits on the right and answers Return, as the main button of
// every dialog here does; it is not red, because what it closes can be opened again.
SBC_W :: f32(280)
SBC_PAD :: f32(16)
SBC_TITLE_PT :: f32(14)
SBC_TITLE_LH :: f32(19)
SBC_TITLE_LINES :: 2
SBC_NOTE_PT :: f32(12.5)
SBC_NOTE_LH :: f32(17)
SBC_BTN_H :: f32(32)

// The session's name in the question, cut short where the whole would not fit, so it still ends in its quote.
@(private = "file")
sbc_title_one :: proc(loc: Locale, name: string, tw: f32) -> string {
	lines: [SBC_TITLE_LINES + 1]Wrapped_Line
	fits :: proc(s: string, tw: f32, lines: []Wrapped_Line) -> bool {
		return wrap_text_lines(s, tw, SBC_TITLE_PT, .Semibold, lines) <= SBC_TITLE_LINES
	}
	full := fmt.tprintf(SBC_STRINGS[loc][.Title_One], name)
	if fits(full, tw, lines[:]) do return full
	short :: proc(loc: Locale, name: string) -> string {
		return fmt.tprintf(SBC_STRINGS[loc][.Title_One], fmt.tprintf("%s…", strings.trim_right_space(name)))
	}
	lo, hi := 0, len(name) // lo bytes fit, hi don't
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		cut := mid
		for cut > lo && name[cut] & 0xC0 == 0x80 do cut -= 1 // not inside a letter
		if cut == lo {
			lo = mid
			continue
		}
		if fits(short(loc, name[:cut]), tw, lines[:]) do lo = mid
		else do hi = mid
	}
	for lo > 0 && name[lo] & 0xC0 == 0x80 do lo -= 1
	if sp := strings.last_index_byte(name[:lo], ' '); name[lo] != ' ' && sp > lo / 2 do lo = sp // at a word, when one ends near
	return short(loc, name[:lo])
}

@(private = "file")
sbc_words :: proc(app: ^App_State, tw: f32) -> (title, note: string) {
	st, loc := &app.sbc, app.locale
	if st.draft1 > 0 do return sbc_tr(loc, .Title_Draft), home_draft_label(app, st.draft1 - 1)
	first, busy, ends, remote := -1, 0, 0, 0
	for &d in st.ids[:st.ids_n] {
		i := find_agent_idx_by_id(app, sbsel_id_str(&d))
		if i < 0 do continue
		a := &app.agents[i]
		if first < 0 do first = i
		if row_working(a) || resolve_agent_status(a) == .Working do busy += 1
		if remote_agent_is(a) do remote += 1
		else if !sbc_shelves(app, i) do ends += 1
	}
	if first < 0 do return
	one := st.ids_n == 1
	if one do title = sbc_title_one(loc, agent_title(&app.agents[first], loc), tw)
	else do title = fmt.tprintf(SBC_STRINGS[loc][.Title_Many], st.ids_n)
	switch {
	case remote > 0:
		note = one ? fmt.tprintf(SBC_STRINGS[loc][.Note_Host_One], remote_agent_host(&app.agents[first])) : sbc_tr(loc, .Note_Host_Some)
	case ends > 0:
		if keys := keys_label(.Session_Reopen); len(keys) > 0 && ends <= MAX_UNDO_CLOSED {
			note = fmt.tprintf(SBC_STRINGS[loc][one ? .Note_Keys_One : .Note_Keys_Some], keys)
		}
	case busy > 0:
		note = sbc_tr(loc, one ? .Note_Busy_One : .Note_Busy_Some)
	case:
		note = sbc_tr(loc, one ? .Note_Closed_One : .Note_Closed_Some)
	}
	return
}

// Centred lines; the last one ends in … when there is more. Draws nothing without `dl`.
@(private = "file")
sbc_lines :: proc(dl: ^Draw_List, text: string, x, y, w, pt, lh: f32, most: int, col: Color, style: Font_Style) -> f32 {
	lines: [SBC_TITLE_LINES + 1]Wrapped_Line
	n := wrap_text_lines(text, w, pt, style, lines[:min(most + 1, len(lines))])
	show := min(n, most)
	if dl != nil do for ln, i in lines[:show] {
		box := Rect{x - 4, y + f32(i) * lh, w + 8, lh} // draw_text_center keeps 4 on each side
		draw_text_center(dl, i == most - 1 && n > most ? text[ln.start:] : text[ln.start:ln.end], box, pt, col, style)
	}
	return f32(show) * lh
}

@(private = "file")
sbc_ask :: proc(app: ^App_State) {
	app.sbc.group, app.sbc.skip, app.sbc.check, app.sbc.press = false, false, {}, .None
	app.sbc.ok_r, app.sbc.no_r, app.sbc.skip_r = {}, {}, {}
	if behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_CLOSE_CONFIRM, kind = .Modal, initial_focus_id = ID_CLOSE_CONFIRM}) {
		trigger_overlay_entrance(app)
	}
}

// Whether what the question is about is still there: an agent or another window can close it meanwhile.
@(private = "file")
sbc_still_there :: proc(app: ^App_State) -> bool {
	st := &app.sbc
	if st.draft1 > 0 do return app.home_drafts.d[st.draft1 - 1].used
	for &d in st.ids[:st.ids_n] do if find_agent_idx_by_id(app, sbsel_id_str(&d)) >= 0 do return true
	return false
}

// Once per frame, so the dialog follows the window.
sbc_confirm_layout :: proc(app: ^App_State, width, height: f32) {
	if !behavior_is_open(&app.beh, ID_CLOSE_CONFIRM) do return
	if sbc_confirm_on_top(app) && !sbc_still_there(app) {
		_, _ = behavior_dismiss_top(&app.beh)
		return
	}
	w := min(width - 48, SBC_W)
	h := sbc_paint(nil, app, nil, Rect{0, 0, w, 0}, 0, 0, 0)
	behavior_set_overlay_bounds(&app.beh, ID_CLOSE_CONFIRM, Rect{(width - w) * 0.5, (height - h) * 0.42, w, h})
}

// Lays the dialog out from the top of `r` and draws it when there is a `dl`. Returns its height.
@(private = "file")
sbc_paint :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, r: Rect, mx, my, dt: f32, anim: ^bool = nil) -> f32 {
	st := &app.sbc
	x, tw := r.x + 20, r.w - 40
	title, note := sbc_words(app, tw)
	y := r.y + 20
	text, second: Color
	if th != nil do text, second = th.text, th.text_secondary
	y += sbc_lines(dl, title, x, y, tw, SBC_TITLE_PT, SBC_TITLE_LH, SBC_TITLE_LINES, text, .Semibold)
	if len(note) > 0 {
		y += 4
		y += sbc_lines(dl, note, x, y, tw, SBC_NOTE_PT, SBC_NOTE_LH, 2, second, .Regular)
	}
	y += 15
	skip_r: Rect
	if st.confirm {
		label := sbc_tr(app.locale, .Skip)
		lw := min(measure_text(label, SBC_NOTE_PT, .Regular), tw - 23)
		bx := r.x + (r.w - 23 - lw) * 0.5
		skip_r = Rect{bx - 6, y - 5, 23 + lw + 12, 26}
		if dl != nil {
			anim^ |= ff_checkbox(dl, Rect{bx, y, 16, 16}, &st.check, st.skip, rect_contains(skip_r, mx, my), false, th, dt)
			draw_text_ellipsized(dl, label, bx + 23, Rect{bx + 23, y - 1, lw + 1, 18}, lw + 1, SBC_NOTE_PT, text, .Regular)
		}
		y += 16 + 18
	}
	if dl != nil {
		bw := (r.w - SBC_PAD * 2 - 8) * 0.5
		st.skip_r = skip_r
		st.no_r = Rect{r.x + SBC_PAD, y, bw, SBC_BTN_H}
		st.ok_r = Rect{st.no_r.x + bw + 8, y, bw, SBC_BTN_H}
		no_on, ok_on := rect_contains(st.no_r, mx, my), rect_contains(st.ok_r, mx, my)
		draw_ff_button(dl, st.no_r, sbc_tr(app.locale, .Cancel), .Secondary, th, .Compact, no_on, no_on && st.press == .No, false)
		draw_ff_button(dl, st.ok_r, sbc_tr(app.locale, st.draft1 > 0 ? .Discard : .Close), .Primary, th, .Compact, ok_on, ok_on && st.press == .Ok, false)
	}
	return y + SBC_BTN_H + SBC_PAD - r.y
}

sbc_confirm_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, r: Rect, width, height, sc, mx, my: f32, dt: f32) -> (anim: bool) {
	draw_rect(dl, Rect{0, 0, width, height}, th.backdrop)
	dr := rect_scale_center(r, sc)
	if glass_enabled() do glass_surface_end(dl, glass_surface_begin(dl, GLASS_ID_DIALOG, dr, 16.0))
	else do draw_surface(dl, dr, 5, 16.0, th, 3)
	old := clip_push(dl, dr)
	defer dl.clip = old
	_ = sbc_paint(dl, app, th, r, mx, my, dt, &anim)
	return
}

@(private = "file")
sbc_confirm_yes :: proc(app: ^App_State) {
	st := &app.sbc
	_, _ = behavior_dismiss_top(&app.beh)
	if st.skip {
		st.skip = false
		st.confirm = false // Settings › General turns it on again
		persist_prefs_to_daemon(app)
	}
	if st.draft1 > 0 {
		home_draft_discard(app, st.draft1 - 1)
		st.draft1 = 0
		return
	}
	g := -1
	if st.group do for &d in st.ids[:st.ids_n] do if i := find_agent_idx_by_id(app, sbsel_id_str(&d)); i >= 0 {
		g = app.agents[i].group // by a session in it: the projects may have moved since
		break
	}
	_ = sbsel_bulk_close(app, st.ids[:st.ids_n])
	if g >= 0 do close_empty_rows_in_project(app, g)
	st.ids_n, st.group = 0, false
	sbsel_clear(app)
}

sbc_confirm_on_top :: proc(app: ^App_State) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	return ok && top.id == ID_CLOSE_CONFIRM
}

@(private = "file")
sbc_confirm_at :: proc(app: ^App_State, x, y: f32) -> Sbc_Press {
	st := &app.sbc
	if rect_contains(st.ok_r, x, y) do return .Ok
	if rect_contains(st.no_r, x, y) do return .No
	if rect_contains(st.skip_r, x, y) do return .Skip
	return .None
}

sbc_confirm_press :: proc(app: ^App_State, x, y: f32) {app.sbc.press = sbc_confirm_at(app, x, y)}

// A button counts when it is let go, so sliding off one takes the press back. True when it did something.
sbc_confirm_release :: proc(app: ^App_State, x, y: f32) -> bool {
	p := app.sbc.press
	app.sbc.press = .None
	if p == .None || !sbc_confirm_on_top(app) || sbc_confirm_at(app, x, y) != p do return false
	#partial switch p {
	case .Ok:   sbc_confirm_yes(app)
	case .No:   _, _ = behavior_dismiss_top(&app.beh)
	case .Skip: app.sbc.skip = !app.sbc.skip
	}
	return true
}

// While the question is up it takes every key: Return answers it, Esc leaves things as they are.
sbc_confirm_key :: proc(app: ^App_State, ev: Event) -> bool {
	if !sbc_confirm_on_top(app) do return false
	if ev.key == .Enter {
		sbc_confirm_yes(app)
	} else if ev.key == .Escape {
		_, _ = behavior_dismiss_top(&app.beh)
	}
	return true
}
