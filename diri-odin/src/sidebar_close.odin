package diri

import "core:fmt"
import "core:strings"

// ── Closing sessions ─────────────────────────────────────────────────────────
// One path for every close a person asks for: ⌘W, middle-click, the row menu and ⌫. It acts on the
// whole sidebar selection when there is one, asks first when Settings › General says so or when it would
// end what runs in a terminal, and then shows the session that was open before instead of the
// new-session view. A shell that ends by itself lands the same way (term_end.odin).
//
// Where it lands: another pane of the same split, else the session viewed last, else the nearest one in
// the sidebar (above, or below when it was the top one). Closed chats are put away, so they are never
// opened by a close; the new-session view shows only when nothing else is left. It never leaves the open
// space (spaces.odin): only the sessions listed there count.
//
// A chat that is closed goes to Closed, under the list (sidebar_g.odin): nothing in it ends, a click opens
// it again, and work it was doing carries on. Closing it there puts it in History, as every close did
// before. A terminal with a program or background jobs in it ends, for good (term_running.odin); an idle
// shell, a note and a browser leave the list and ⌘Z brings them back, and a session on another machine
// ends there.

SBC_HIST :: 32
ID_CLOSE_CONFIRM :: Widget_Id(189)
CLOSE_ASK_FROM :: 5 // ⌫ on this many rows asks first, whatever the setting, when some of them would end

Sidebar_Close_State :: struct {
	hist:    [SBC_HIST]Sbsel_Id, // sessions in the order they were last open, newest first
	hist_n:  int,
	confirm: bool, // Settings › General › Ask before closing a session
	// What the open question is about.
	ids:          [MAX_AGENTS]Sbsel_Id,
	ids_n:        int,
	draft1:       int, // a draft instead, + 1
	remove:       bool, // remove the project of `ids`
	remove_group: int, // project index to remove (kept in case all rows exit while the question is open)
	run_n:        int, // terminals among `ids` with a program or background jobs running, as of the question
	run_buf:      [32]u8, // the first one's program
	run_len:      int,
	run_jobs:     int, // or the first one's background jobs, when no program is in front
	ok_r:         Rect,
	no_r:         Rect,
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
// other is left. Asked before the close, while the sidebar order still holds. `leave`: the open space is
// going away, so any will do.
sbc_next :: proc(app: ^App_State, ids: []Sbsel_Id, leave := false) -> (next: Sbsel_Id) {
	open := app.active_agent
	if open < 0 || open >= app.agent_count do open = -1
	if open >= 0 && !sbc_in(ids, agent_id(&app.agents[open])) do return
	if open < 0 && len(ids) > 0 do return // a new session is on screen: a row closing elsewhere leaves it there

	can :: proc(app: ^App_State, ids: []Sbsel_Id, i: int, leave: bool) -> bool {
		if i < 0 || i >= app.agent_count || i == app.active_agent do return false
		id := agent_id(&app.agents[i])
		if len(id) == 0 || sbc_in(ids, id) || row_dup_hidden(&app.agents[i]) do return false
		return (leave || spaces_here(app, i)) && !sbg_closed_now(app, i)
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
		if can(app, ids, find_agent_idx_by_id(app, sbsel_id_str(&st.hist[h])), leave) do return st.hist[h]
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
			if can(app, ids, i, leave) && (!shown || sbc_shown(app, i)) {
				sbsel_id_set(&next, agent_id(&app.agents[i]))
				return
			}
		}
		for k in max(at, 0) ..< c.count {
			i := int(c.items[k].idx)
			if can(app, ids, i, leave) && (!shown || sbc_shown(app, i)) {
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
	return sbc_next(app, ids[:n], leave = !keep_drafts && spaces_ends_without(app, g))
}

// ── Requests ────────────────────────────────────────────────────────────────

sbc_close :: proc(app: ^App_State, ids: []Sbsel_Id) {
	if len(ids) == 0 do return
	runs := term_rows_running(app, ids)
	if sbc_note_runs(app, runs) || app.sbc.confirm {
		sbc_ask_ids(app, ids)
		return
	}
	_ = sbsel_bulk_close(app, ids, runs)
	sbsel_clear(app)
}

sbc_ask_ids :: proc(app: ^App_State, ids: []Sbsel_Id, remove := false, remove_group := -1) {
	st := &app.sbc
	st.ids_n = copy(st.ids[:], ids)
	st.draft1, st.remove, st.remove_group = 0, remove, remove_group
	sbc_ask(app)
}

// Records the first running terminal from `runs`, for the question. True when something runs.
sbc_note_runs :: proc(app: ^App_State, runs: []Term_Run) -> bool {
	st := &app.sbc
	st.run_n, st.run_len, st.run_jobs = 0, 0, 0
	for r in runs {
		if !term_runs(r) do continue
		if st.run_n == 0 do st.run_len, st.run_jobs = copy(st.run_buf[:], clip_utf8(r.name, len(st.run_buf))), r.jobs
		st.run_n += 1
	}
	return st.run_n > 0
}

// Looks up what runs in the terminals among `ids`, for the question. True when something does.
sbc_note_running :: proc(app: ^App_State, ids: []Sbsel_Id) -> bool {
	return sbc_note_runs(app, term_rows_running(app, ids))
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

// The project menu's Close all and Remove project: true when the question is up instead. Removing asks
// only about what runs in a terminal.
sbc_group_asks :: proc(app: ^App_State, g: int, remove := false) -> bool {
	ids: [MAX_AGENTS]Sbsel_Id
	n := 0
	for i in 0 ..< app.agent_count {
		if app.agents[i].group != g || len(agent_id(&app.agents[i])) == 0 do continue
		if !remove && (app.agents[i].archived || sbg_closed_now(app, i)) do continue
		sbsel_id_set(&ids[n], agent_id(&app.agents[i]))
		n += 1
	}
	runs := sbc_note_running(app, ids[:n])
	if n == 0 || (!runs && (remove || !app.sbc.confirm)) do return false
	sbc_ask_ids(app, ids[:n], remove, remove ? g : -1)
	return true
}

// ⌫: one key with nothing held, so it asks before it ends many terminals at once.
sbc_close_bare :: proc(app: ^App_State, ids: []Sbsel_Id) {
	ends := false
	for &d in ids do if i := find_agent_idx_by_id(app, sbsel_id_str(&d)); i >= 0 && !sbc_shelves(app, i) do ends = true
	if !ends || len(ids) < CLOSE_ASK_FROM || app.sbc.confirm {
		sbc_close(app, ids)
		return
	}
	_ = sbc_note_running(app, ids)
	sbc_ask_ids(app, ids)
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
		app.sbc.draft1, app.sbc.remove, app.sbc.remove_group, app.sbc.run_n = i + 1, false, -1, 0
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
	Title_Remove,
	Title_End,
	Title_Job,
	Title_Jobs,
	Busy_One,
	Busy_Some,
	Busy_End,
	Cancel,
	Close,
	End_Close,
	End_Remove,
	Discard,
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
		.Title_Remove = "Remove this project?",
		.Title_End   = "Still running %s. End it and close?",
		.Title_Job   = "Still running 1 background job. End it and close?",
		.Title_Jobs  = "Still running %d background jobs. End them and close?",
		.Busy_End    = "%d still running and will end.",
		.End_Close   = "End and close",
		.End_Remove  = "End and remove",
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
		.Title_Remove = "¿Quitar este proyecto?",
		.Title_End   = "%s sigue en marcha. ¿Terminarlo y cerrar?",
		.Title_Job   = "Sigue en marcha 1 tarea en segundo plano. ¿Terminarla y cerrar?",
		.Title_Jobs  = "Siguen en marcha %d tareas en segundo plano. ¿Terminarlas y cerrar?",
		.Busy_End    = "Se terminará lo que sigue en marcha en %d.",
		.End_Close   = "Terminar y cerrar",
		.End_Remove  = "Terminar y quitar",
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
		.Title_Remove = "移除此项目？",
		.Title_End   = "%s 仍在运行。结束并关闭？",
		.Title_Job   = "1 个后台任务仍在运行。结束并关闭？",
		.Title_Jobs  = "%d 个后台任务仍在运行。结束并关闭？",
		.Busy_End    = "%d 个仍在运行，将被结束。",
		.End_Close   = "结束并关闭",
		.End_Remove  = "结束并移除",
	},
	.JA = {
		.Setting      = "セッションを閉じる前に確認する",
		.Title_One    = "このセッションを閉じますか？",
		.Title_Many   = "%d 件のセッションを閉じますか？",
		.Title_Draft  = "この下書きを破棄しますか？",
		.Busy_One     = "まだ作業中です。",
		.Busy_Some    = "%d 件が作業中です。",
		.Cancel       = "キャンセル",
		.Close        = "閉じる",
		.Discard      = "破棄",
		.Title_Remove = "このプロジェクトを削除しますか？",
		.Title_End    = "%s が実行中です。終了して閉じますか？",
		.Title_Job    = "バックグラウンドジョブが 1 件実行中です。終了して閉じますか？",
		.Title_Jobs   = "バックグラウンドジョブが %d 件実行中です。終了して閉じますか？",
		.Busy_End     = "%d 件が実行中で、終了されます。",
		.End_Close    = "終了して閉じる",
		.End_Remove   = "終了して削除",
	},
	.KO = {
		.Setting      = "세션을 닫기 전에 확인",
		.Title_One    = "이 세션을 닫을까요?",
		.Title_Many   = "세션 %d개를 닫을까요?",
		.Title_Draft  = "이 초안을 버릴까요?",
		.Busy_One     = "아직 작업 중입니다.",
		.Busy_Some    = "%d개가 아직 작업 중입니다.",
		.Cancel       = "취소",
		.Close        = "닫기",
		.Discard      = "버리기",
		.Title_Remove = "이 프로젝트를 제거할까요?",
		.Title_End    = "%s 실행 중입니다. 종료하고 닫을까요?",
		.Title_Job    = "백그라운드 작업 1개가 아직 실행 중입니다. 종료하고 닫을까요?",
		.Title_Jobs   = "백그라운드 작업 %d개가 아직 실행 중입니다. 종료하고 닫을까요?",
		.Busy_End     = "%d개가 실행 중이며 종료됩니다.",
		.End_Close    = "종료하고 닫기",
		.End_Remove   = "종료하고 제거",
	},
}

sbc_tr :: proc(loc: Locale, s: Sbc_Str) -> string {return SBC_STRINGS[loc][s]}

// What the question says: its title, what it is about, what is still working, and the answer.
sbc_facts :: proc(app: ^App_State) -> (title, name, line, ok: string) {
	st := &app.sbc
	loc := app.locale
	if st.draft1 > 0 do return sbc_tr(loc, .Title_Draft), home_draft_label(app, st.draft1 - 1), "", sbc_tr(loc, .Discard)
	first, busy := -1, 0
	for k in 0 ..< st.ids_n {
		i := find_agent_idx_by_id(app, sbsel_id_str(&st.ids[k]))
		if i < 0 do continue
		if first < 0 do first = i
		if row_working(&app.agents[i]) || resolve_agent_status(&app.agents[i]) == .Working || app.agents[i].left_on do busy += 1
	}
	ok = sbc_tr(loc, st.remove ? .End_Remove : st.run_n > 0 ? .End_Close : .Close)
	if st.run_n > 0 do line = fmt.tprintf(SBC_STRINGS[loc][.Busy_End], st.run_n)
	else if busy > 0 do line = fmt.tprintf(SBC_STRINGS[loc][.Busy_Some], busy)
	if st.remove {
		g := first >= 0 ? app.agents[first].group : st.remove_group
		if g >= 0 && g < app.group_count do name = group_label(&app.groups[g], loc)
		return sbc_tr(loc, .Title_Remove), name, line, ok
	}
	if st.ids_n > 1 do return fmt.tprintf(SBC_STRINGS[loc][.Title_Many], st.ids_n), "", line, ok
	if first >= 0 do name = agent_title(&app.agents[first], loc)
	switch {
	case st.run_n == 0: return sbc_tr(loc, .Title_One), name, busy > 0 ? sbc_tr(loc, .Busy_One) : "", ok
	case st.run_jobs == 1: return sbc_tr(loc, .Title_Job), name, "", ok
	case st.run_jobs > 1: return fmt.tprintf(SBC_STRINGS[loc][.Title_Jobs], st.run_jobs), name, "", ok
	}
	prog := string(st.run_buf[:st.run_len])
	return fmt.tprintf(SBC_STRINGS[loc][.Title_End], prog), name == prog ? "" : name, "", ok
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
	title, name, line, _ := sbc_facts(app)
	w := min(width - 48, max(340, measure_text(title, 15.0, .Medium) + 42)) // the question is never cut for a long program name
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
	th := skin_draw_alert(dl, dr, th)
	old := clip_push(dl, dr)
	defer dl.clip = old
	x, tw := r.x + 20, r.w - 40
	y := r.y + 18
	skin_draw_alert_line(dl, title, Rect{x, y, tw, 22}, 15.0, skin_task_title_color(th), .Medium, th)
	y += 24
	if len(name) > 0 {
		skin_draw_alert_line(dl, name, Rect{x, y, tw, 20}, 13.0, th.text_secondary, .Regular, th)
		y += 22
	}
	if len(line) > 0 {
		skin_draw_alert_line(dl, line, Rect{x, y, tw, 20}, 13.0, th.text_secondary, .Regular, th)
	}
	no := sbc_tr(app.locale, .Cancel)
	st.no_r, st.ok_r = skin_alert_buttons(r, no, ok, th)
	skin_draw_dialog_footer(dl, dr, st.ok_r.y - 11, th)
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
		g := st.remove_group
		for &d in st.ids[:st.ids_n] {
			if i := find_agent_idx_by_id(app, sbsel_id_str(&d)); i >= 0 {
				g = app.agents[i].group
				break
			}
		}
		if g >= 0 && g < app.group_count do remove_project_group(app, g)
	} else do _ = sbsel_bulk_close(app, st.ids[:st.ids_n])
	st.ids_n, st.remove, st.remove_group = 0, false, -1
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
