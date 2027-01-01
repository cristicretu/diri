package diri

import "core:fmt"
import "core:strings"

CHAT_PROJECT_LABEL := [Locale]string {
	.EN = "Move to project…", .ES = "Mover a un proyecto…", .ZH = "移到项目…",
	.JA = "プロジェクトに移動…", .KO = "프로젝트로 이동…",
}

CHAT_PROJECT_NEXT := [Locale]string {
	.EN = "The next message will run in %s",
	.ES = "El siguiente mensaje se ejecutará en %s",
	.ZH = "下一条消息将在 %s 中执行",
	.JA = "次のメッセージは %s で実行されます",
	.KO = "다음 메시지는 %s에서 실행됩니다",
}

CHAT_PROJECT_FAILED := [Locale]string {
	.EN = "Couldn’t move this chat", .ES = "No se pudo mover este chat", .ZH = "无法移动此聊天",
	.JA = "このチャットを移動できませんでした", .KO = "이 채팅을 이동할 수 없습니다",
}

// Reuse the machine move notice. The new folder is shown only on the daemon's reply.
chat_project_notice :: proc(app: ^App_State, dir: string, tid := "") {
	if move_busy() do return
	delete(g_move_notice.text)
	g_move_notice = {left = 5}
	if len(dir) > 0 {
		idx := find_agent_idx_by_id(app, tid)
		msg := fmt.tprintf(CHAT_PROJECT_NEXT[app.locale], ctx_short_path(dir))
		if idx >= 0 && idx != app.active_agent do msg = fmt.tprintf("%s · %s", agent_title(&app.agents[idx], app.locale), msg)
		g_move_notice.text = strings.clone(msg)
		sbsel_id_set(&g_move_notice.chat, tid)
		if idx >= 0 do sidebar_reveal(app, idx)
	} else {
		g_move_notice.text = strings.clone(CHAT_PROJECT_FAILED[app.locale])
	}
}

chat_project_source :: proc(app: ^App_State, idx: int) -> ^Store_Thread {
	if !app.client.chat_project || idx < 0 || idx >= app.agent_count || move_busy() do return nil
	a := &app.agents[idx]
	if a.archived || a.turn != .Idle || a.needs_attention || a.left_on do return nil
	th := move_chat_thread(app, a)
	if !chat_project_idle(th) || th.group_idx != a.group do return nil
	return th
}

// The sidebar can still be showing the previous order during a drag.
chat_project_matches :: proc(app: ^App_State, g: int) -> bool {
	if g < 0 || g >= app.group_count || g >= len(app.client.state.groups) do return false
	p := &app.groups[g]
	dir := app.client.state.groups[g].path
	return p.path_len == min(len(dir), len(p.path_buf)) && string(p.path_buf[:p.path_len]) == dir[:p.path_len]
}

// With no menu, stop as soon as there's a destination to offer.
chat_project_choices :: proc(app: ^App_State, idx: int, m: ^Sbg_Menu = nil) -> bool {
	th := chat_project_source(app, idx)
	if th == nil do return false
	st := &app.client.state
	repo, ok := chat_project_bound_repo(st, th)
	if !ok do return false
	for g in 0 ..< app.group_count {
		if !chat_project_matches(app, g) || !chat_project_target(st, th, g, repo) do continue
		if m == nil do return true
		m.grps[m.grp_n] = i16(g)
		m.paths[m.grp_n] = text_hash(st.groups[g].path)
		m.grp_n += 1
	}
	if m == nil || m.grp_n == 0 do return false
	sbsel_id_set(&m.chat, th.id)
	return true
}

// Context menus are built every frame. Check Git on open and on roster changes, never while drawing.
chat_project_offered :: proc(app: ^App_State, idx: int) -> bool {
	if chat_project_source(app, idx) == nil do return false
	m := &app.ctx_menu
	if !m.move_checked || m.move_roster != app.client.roster_version {
		m.move_checked, m.move_roster = true, app.client.roster_version
		m.can_move = chat_project_choices(app, idx)
	}
	return m.can_move
}

chat_project_can_move :: proc(app: ^App_State, idx, g: int) -> bool {
	th := chat_project_source(app, idx)
	if th == nil || !chat_project_matches(app, g) do return false
	st := &app.client.state
	repo, ok := chat_project_bound_repo(st, th)
	return ok && chat_project_target(st, th, g, repo)
}

chat_project_request :: proc(app: ^App_State, idx, g: int) -> bool {
	if !chat_project_can_move(app, idx, g) do return false
	if daemon_client_set_thread_group(&app.client, agent_id(&app.agents[idx]), g) do return true
	chat_project_notice(app, "")
	return false
}

// A folder header (including a folded one), or a project listed without open sessions. Never a
// sibling row: it retains its reorder, split and close gestures. Dragging a closed chat reopens it,
// wherever in the list it lands.
chat_project_hit :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> (int, Rect) {
	d := &app.sb_drag
	if d.kind != .Agent || !sb_drag_lifted(d) || d.from_title || app.sbsel.drag_multi || !sbg_list_hit(sg, x, y) do return -1, {}
	if d.src_idx < 0 || d.src_idx >= app.agent_count || sbg_settled_now(app, d.src_idx) do return -1, {}
	for g in 0 ..< min(app.group_count, sg.group_count) {
		if g == d.orig_group do continue
		r := sg.sbg.quiet_r[g]
		if sg.sbg.folder_vis[g] {
			r = sg.group_hdr_r[g]
			r.y += app.groups[g].y_off_sp.value
		}
		if r.w > 0 && rect_contains(r, x, y) do return g, r
	}
	return -1, {}
}

chat_project_hover :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	d := &app.sb_drag
	if d.kind != .Agent do return false
	g, r := chat_project_hit(app, sg, x, y)
	prev := d.src_group
	d.src_group = d.orig_group
	if g < 0 do return false
	allowed := g == prev ? chat_project_source(app, d.src_idx) != nil && chat_project_matches(app, g) : chat_project_can_move(app, d.src_idx, g)
	if allowed {
		d.src_group = g
		// Keep the project name visible under the pointer.
		d.cur_y = r.y - d.block_h - 3
		if d.cur_y < sg.list_vp_r.y do d.cur_y = r.y + r.h + 3
	}
	return true
}

// Recheck on release. Even a refused drop on a different project must not commit an earlier
// sibling reorder or detach a pane. The daemon's normal state echo places the row by stable id.
chat_project_drop :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	d := &app.sb_drag
	g, _ := chat_project_hit(app, sg, x, y)
	if g < 0 do return false
	app.sbd.preview_unsettle = false
	app.sbg.order.n = 0
	sbg_mark_dirty(app, true)
	if chat_project_request(app, d.src_idx, g) {
		split_drag_end(app)
	} else {
		split_drag_settle(app, sg)
	}
	return true
}

chat_project_draw_item :: proc(dl: ^Draw_List, app: ^App_State, m: ^Sbg_Menu, i: int, r: Rect, selected: bool, th: ^Theme) {
	g := int(m.grps[i])
	if !chat_project_matches(app, g) || m.paths[i] != text_hash(app.client.state.groups[g].path) do return
	sbg_draw_tile(dl, app, g, r.x + 17, r.y + r.h * 0.5, th, 1)
	name := group_label(&app.groups[g], app.locale)
	w := min(measure_text(name, 12.5), r.w * 0.45)
	col := skin_selection_fg(th, selected, th.text)
	draw_text_ellipsized(dl, name, r.x + 32, r, w + 1, 12.5, col, .Regular)
	dir := ctx_short_path(app.client.state.groups[g].path)
	draw_text_ellipsized(dl, dir, r.x + 42 + w, r, max(0, r.w - w - 52), 11.5, skin_selection_fg(th, selected, th.text_muted), .Regular)
}

chat_project_draw_target :: proc(dl: ^Draw_List, app: ^App_State, g: int, r: Rect, th: ^Theme, sm: Size_Metrics) -> bool {
	d := &app.sb_drag
	if !sb_drag_lifted(d) || d.kind != .Agent || d.src_group != g || g == d.orig_group do return false
	if !skin_draw_selection_row(dl, r, r.h * 0.5, th) do draw_rect(dl, r, th.active_fill, skin_row_radius(th, r.h * 0.5), th.border_strong, 1)
	col := skin_selection_fg(th, true, th.text)
	mid := r.y + r.h * 0.5
	sbg_draw_tile(dl, app, g, r.x + 16, mid, th, 1)
	draw_text_ellipsized(dl, group_label(&app.groups[g], app.locale), r.x + 32, r, max(0, r.w - 62), sm.body_pt - 0.5, col, .Medium)
	draw_ui_icon(dl, .Arrow_Right, r.x + r.w - 16, mid, 13, col)
	return true
}
