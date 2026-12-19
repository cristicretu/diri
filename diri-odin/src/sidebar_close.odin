package diri

import "core:fmt"
import "core:strings"

// ── Closing sessions ─────────────────────────────────────────────────────────
// One path for every close a person asks for: ⌘W, middle-click, the row menu and ⌫. It acts on the
// whole sidebar selection when there is one, asks first when Settings › General says so or when it would
// stop a working chat, and then shows the session that was open before instead of the new-session view.
// A shell that ends by itself lands the same way (term_end.odin).
//
// Where it lands: another pane of the same split, else the session viewed last, else the nearest one in
// the sidebar (above, or below when it was the top one). Settled and snoozed sessions are put away, so
// they are never opened by a close; the new-session view shows only when nothing else is left.

SBC_HIST :: 32
ID_CLOSE_CONFIRM :: Widget_Id(189)
SETTLE_ASK_FROM :: 5 // settling this many at once asks first, whatever the setting

Sidebar_Close_State :: struct {
	hist:    [SBC_HIST]Sbsel_Id, // sessions in the order they were last open, newest first
	hist_n:  int,
	confirm: bool, // Settings › General › Ask before closing a session
	// What the open question is about.
	ids:     [MAX_AGENTS]Sbsel_Id,
	ids_n:   int,
	draft1:  int, // a draft instead, + 1
	settle:  bool, // settle `ids` instead of closing them
	remove:  bool, // remove the project of `ids`
	ok_r:    Rect,
	no_r:    Rect,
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
		if len(id) == 0 || sbc_in(ids, id) || row_dup_hidden(&app.agents[i]) || sbg_settled_now(app, i) do return false
		v, _ := ui_view_get(&app.ui_view, id)
		return v.snoozed_until <= diri_now_unix()
	}

	// The rest of its split stays on screen.
	if si, pi := find_split_for_agent(app, open); open >= 0 && si >= 0 {
		sp := &app.splits[si]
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

sbc_close :: proc(app: ^App_State, ids: []Sbsel_Id) {
	if len(ids) == 0 do return
	if sbc_stop_asks(app, ids) do return
	if app.sbc.confirm {
		sbc_ask_ids(app, ids)
		return
	}
	_ = sbsel_bulk_close(app, ids)
	sbsel_clear(app)
}

@(private = "file")
sbc_ask_ids :: proc(app: ^App_State, ids: []Sbsel_Id, settle := false, remove := false) {
	st := &app.sbc
	st.ids_n = copy(st.ids[:], ids)
	st.draft1, st.settle, st.remove = 0, settle, remove
	sbc_ask(app)
}

// Closing a chat stops its agent.
@(private = "file")
sbc_stops :: proc(app: ^App_State, i: int) -> bool {
	return row_kind(&app.agents[i]) == .Chat && row_working(&app.agents[i])
}

// Closing `ids`: true when a chat among them is working and the question is up instead, whatever the setting.
sbc_stop_asks :: proc(app: ^App_State, ids: []Sbsel_Id) -> bool {
	for &d in ids {
		if i := find_agent_idx_by_id(app, sbsel_id_str(&d)); i >= 0 && sbc_stops(app, i) {
			sbc_ask_ids(app, ids)
			return true
		}
	}
	return false
}

// Settling `ids`: true when it is many and the question is up instead. The caller then leaves them, and the
// selection, as they are. Sessions settled already do not count.
sbc_settle_asks :: proc(app: ^App_State, ids: []Sbsel_Id) -> bool {
	live: [MAX_AGENTS]Sbsel_Id
	n := 0
	for &d in ids {
		i := find_agent_idx_by_id(app, sbsel_id_str(&d))
		if i < 0 || sbg_settled_now(app, i) do continue
		live[n] = d
		n += 1
	}
	if n < SETTLE_ASK_FROM do return false
	sbc_ask_ids(app, live[:n], settle = true)
	return true
}

// The project menu's Close all sessions and Remove project: true when the question is up instead.
sbc_group_asks :: proc(app: ^App_State, g: int, remove := false) -> bool {
	ids: [MAX_AGENTS]Sbsel_Id
	n := 0
	stops := false
	for i in 0 ..< app.agent_count {
		if app.agents[i].group != g || (app.agents[i].archived && !remove) || len(agent_id(&app.agents[i])) == 0 do continue
		sbsel_id_set(&ids[n], agent_id(&app.agents[i]))
		n += 1
		stops |= sbc_stops(app, i)
	}
	if n == 0 || (!stops && (remove || !app.sbc.confirm)) do return false
	sbc_ask_ids(app, ids[:n], remove = remove)
	return true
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
		app.sbc.draft1, app.sbc.settle, app.sbc.remove = i + 1, false, false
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
	if !rect_contains(sg.list_vp_r, x, y) do return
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
				for pi in 0 ..< sp.pane_count {
					if !rect_contains(split_segment_rect(row.r, sp.pane_count, pi), x, y) do continue
					sbc_close_pane(app, row.split_idx, pi)
					break
				}
			}
		}
		return
	}
}

// ── Ask before closing, or settling many ──────────────────────────────────────────────────────

Sbc_Str :: enum u8 {
	Setting,
	Title_One,
	Title_Many,
	Title_Draft,
	Title_Settle,
	Title_Stop,
	Title_Remove,
	Busy_One,
	Busy_Some,
	Busy_Stop,
	Cancel,
	Close,
	Stop_Close,
	Stop_Remove,
	Discard,
	Settle,
}

SBC_STRINGS := [Locale][Sbc_Str]string{
	.EN = {
		.Setting     = "Ask before closing a session",
		.Title_One   = "Close this session?",
		.Title_Many  = "Close %d sessions?",
		.Title_Draft = "Discard this draft?",
		.Busy_One    = "It's still working.",
		.Busy_Some   = "%d still working.",
		.Cancel      = "Cancel",
		.Close       = "Close",
		.Discard     = "Discard",
		.Title_Settle = "Settle %d sessions?",
		.Settle      = "Settle",
		.Title_Stop  = "Still working. Stop it and close?",
		.Title_Remove = "Remove this project?",
		.Busy_Stop   = "%d still working and will stop.",
		.Stop_Close  = "Stop and close",
		.Stop_Remove = "Stop and remove",
	},
	.ES = {
		.Setting     = "Preguntar antes de cerrar una sesión",
		.Title_One   = "¿Cerrar esta sesión?",
		.Title_Many  = "¿Cerrar %d sesiones?",
		.Title_Draft = "¿Descartar este borrador?",
		.Busy_One    = "Todavía está trabajando.",
		.Busy_Some   = "%d todavía trabajando.",
		.Cancel      = "Cancelar",
		.Close       = "Cerrar",
		.Discard     = "Descartar",
		.Title_Settle = "¿Dar por resueltas %d sesiones?",
		.Settle      = "Dar por resueltas",
		.Title_Stop  = "Sigue trabajando. ¿Detener y cerrar?",
		.Title_Remove = "¿Quitar este proyecto?",
		.Busy_Stop   = "Se detendrá el trabajo en %d.",
		.Stop_Close  = "Detener y cerrar",
		.Stop_Remove = "Detener y quitar",
	},
	.ZH = {
		.Setting     = "关闭会话前询问",
		.Title_One   = "关闭此会话？",
		.Title_Many  = "关闭 %d 个会话？",
		.Title_Draft = "丢弃此草稿？",
		.Busy_One    = "它仍在工作。",
		.Busy_Some   = "%d 个仍在工作。",
		.Cancel      = "取消",
		.Close       = "关闭",
		.Discard     = "丢弃",
		.Title_Settle = "了结 %d 个会话？",
		.Settle      = "了结",
		.Title_Stop  = "仍在工作。停止并关闭？",
		.Title_Remove = "移除此项目？",
		.Busy_Stop   = "%d 个仍在工作，将被停止。",
		.Stop_Close  = "停止并关闭",
		.Stop_Remove = "停止并移除",
	},
}

sbc_tr :: proc(loc: Locale, s: Sbc_Str) -> string {return SBC_STRINGS[loc][s]}

// What the question says: its title, what it is about, what is still working, and the answer.
@(private = "file")
sbc_facts :: proc(app: ^App_State) -> (title, name, line, ok: string) {
	st := &app.sbc
	loc := app.locale
	if st.draft1 > 0 do return sbc_tr(loc, .Title_Draft), home_draft_label(app, st.draft1 - 1), "", sbc_tr(loc, .Discard)
	first, busy, stops := -1, 0, 0
	for k in 0 ..< st.ids_n {
		i := find_agent_idx_by_id(app, sbsel_id_str(&st.ids[k]))
		if i < 0 do continue
		if first < 0 do first = i
		if row_working(&app.agents[i]) || resolve_agent_status(&app.agents[i]) == .Working do busy += 1
		if !st.settle && sbc_stops(app, i) do stops += 1
	}
	ok = sbc_tr(loc, st.settle ? .Settle : stops > 0 ? .Stop_Close : .Close)
	if stops > 0 do line = fmt.tprintf(SBC_STRINGS[loc][.Busy_Stop], stops)
	else if busy > 0 do line = fmt.tprintf(SBC_STRINGS[loc][.Busy_Some], busy)
	if st.remove {
		if first >= 0 do name = group_label(&app.groups[app.agents[first].group], loc)
		return sbc_tr(loc, .Title_Remove), name, line, sbc_tr(loc, .Stop_Remove)
	}
	if st.ids_n > 1 do return fmt.tprintf(SBC_STRINGS[loc][st.settle ? .Title_Settle : .Title_Many], st.ids_n), "", line, ok
	if first >= 0 do name = agent_title(&app.agents[first], loc)
	if stops > 0 do return sbc_tr(loc, .Title_Stop), name, "", ok
	return sbc_tr(loc, .Title_One), name, busy > 0 ? sbc_tr(loc, .Busy_One) : "", ok
}

@(private = "file")
sbc_ask :: proc(app: ^App_State) {
	if behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_CLOSE_CONFIRM, kind = .Modal, initial_focus_id = ID_CLOSE_CONFIRM}) {
		trigger_overlay_entrance(app)
	}
}

// Once per frame, so the dialog follows the window.
sbc_confirm_layout :: proc(app: ^App_State, width, height: f32) {
	if !behavior_is_open(&app.beh, ID_CLOSE_CONFIRM) do return
	_, name, line, _ := sbc_facts(app)
	w := min(width - 48, 340)
	h: f32 = 20 + 22 + 18 + 30 + 18
	if len(name) > 0 do h += 22
	if len(line) > 0 do h += 20
	behavior_set_overlay_bounds(&app.beh, ID_CLOSE_CONFIRM, Rect{(width - w) * 0.5, (height - h) * 0.42, w, h})
}

sbc_confirm_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, r: Rect, width, height, sc, mx, my: f32, top: bool) {
	st := &app.sbc
	title, name, line, ok := sbc_facts(app)
	draw_rect(dl, Rect{0, 0, width, height}, th.backdrop)
	dr := rect_scale_center(r, sc)
	draw_surface(dl, dr, 5, 16.0, th, 3)
	old := clip_push(dl, dr)
	defer dl.clip = old
	x, tw := r.x + 20, r.w - 40
	y := r.y + 18
	draw_text_ellipsized(dl, title, x, Rect{x, y, tw, 22}, tw, 15.0, th.text, .Medium)
	y += 24
	if len(name) > 0 {
		draw_text_ellipsized(dl, name, x, Rect{x, y, tw, 20}, tw, 13.0, th.text_secondary, .Regular)
		y += 22
	}
	if len(line) > 0 {
		draw_text_ellipsized(dl, line, x, Rect{x, y, tw, 20}, tw, 13.0, th.text_secondary, .Regular)
	}
	no := sbc_tr(app.locale, .Cancel)
	ok_w := max(72, measure_text(ok, 12.5, .Regular) + 30)
	no_w := max(72, measure_text(no, 12.5, .Regular) + 30)
	by := r.y + r.h - 18 - 30
	st.ok_r = Rect{r.x + r.w - 18 - ok_w, by, ok_w, 30}
	st.no_r = Rect{st.ok_r.x - 8 - no_w, by, no_w, 30}
	draw_ff_button(dl, st.no_r, no, .Outline, th, .Compact, top && rect_contains(st.no_r, mx, my), false, false)
	draw_ff_button(dl, st.ok_r, ok, .Primary, th, .Compact, top && rect_contains(st.ok_r, mx, my), false, false)
}

@(private = "file")
sbc_confirm_yes :: proc(app: ^App_State) {
	st := &app.sbc
	_, _ = behavior_dismiss_top(&app.beh)
	if st.draft1 > 0 {
		home_draft_discard(app, st.draft1 - 1)
		st.draft1 = 0
		return
	}
	if st.remove {
		for &d in st.ids[:st.ids_n] {
			if i := find_agent_idx_by_id(app, sbsel_id_str(&d)); i >= 0 {
				remove_project_group(app, app.agents[i].group)
				break
			}
		}
	} else if st.settle do _ = sbsel_bulk_archive(app, st.ids[:st.ids_n]) // one ⌘Z brings them back
	else do _ = sbsel_bulk_close(app, st.ids[:st.ids_n])
	st.ids_n = 0
	sbsel_clear(app)
}

sbc_confirm_on_top :: proc(app: ^App_State) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	return ok && top.id == ID_CLOSE_CONFIRM
}

sbc_confirm_click :: proc(app: ^App_State, x, y: f32) {
	if rect_contains(app.sbc.ok_r, x, y) {
		sbc_confirm_yes(app)
	} else if rect_contains(app.sbc.no_r, x, y) {
		_, _ = behavior_dismiss_top(&app.beh)
	}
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
