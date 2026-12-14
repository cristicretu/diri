package diri

import "core:fmt"
import "core:strings"

// ── Cross-project Thread Groups ──────────────────────────────────────────────
//
// Named groups in the sidebar that span multiple projects and remote machines.
// Stored in Store_State.thread_groups (state.json) and synced via daemon RPC.
// Pinned groups stay at the top of the sidebar. When collapsed, a group rolls up
// the most urgent status across its active (non-snoozed, non-settled) members:
//   Needs_Input (approval / input / plan / woke) > Failed > Working > Unread > Idle.

// Priority order for collapsed group status rollup (higher value = more urgent).
Tg_Rollup_Status :: enum u8 {
	Idle        = 0,
	Unread      = 1,
	Working     = 2,
	Failed      = 3,
	Needs_Input = 4,
}

tg_rollup_for_status :: proc(status: Thread_Status, woke: bool) -> Tg_Rollup_Status {
	switch status {
	case .Pending_Approval, .Awaiting_Input, .Plan_Ready:
		return .Needs_Input
	case .Failed:
		return .Failed
	case .Working, .Connecting:
		return .Working
	case .Completed:
		return .Unread
	case .Idle:
	}
	return woke ? .Needs_Input : .Idle
}

tg_rollup_tip :: proc(r: Tg_Rollup_Status) -> string {
	switch r {
	case .Needs_Input: return "Needs input"
	case .Failed:      return "Failed"
	case .Working:     return "Working"
	case .Unread:      return "Unread"
	case .Idle:        return ""
	}
	return ""
}

// ── Lookup & Ordering ────────────────────────────────────────────────────────

tg_count :: proc(app: ^App_State) -> int {
	return min(len(app.client.state.thread_groups), MAX_THREAD_GROUPS)
}

tg_for_agent :: proc(app: ^App_State, agent_idx: int) -> int {
	if agent_idx < 0 || agent_idx >= app.agent_count do return -1
	tid := agent_id(&app.agents[agent_idx])
	if len(tid) == 0 do return -1
	return store_thread_group_for_thread(&app.client.state, tid)
}

// Ordered thread group indices: pinned groups first, then unpinned, preserving relative order.
tg_ordered_indices :: proc(app: ^App_State, out: ^[MAX_THREAD_GROUPS]int) -> int {
	n := tg_count(app)
	k := 0
	for i in 0 ..< n {
		if app.client.state.thread_groups[i].pinned {
			out[k] = i
			k += 1
		}
	}
	for i in 0 ..< n {
		if !app.client.state.thread_groups[i].pinned {
			out[k] = i
			k += 1
		}
	}
	return k
}

// ── Mutations (optimistic local state + daemon RPC) ──────────────────────────

@(private = "file")
g_tg_local_seq: int

tg_next_id :: proc(buf: []u8) -> string {
	g_tg_local_seq += 1
	return fmt.bprintf(buf, "tg-%d-%d", diri_now_unix(), g_tg_local_seq)
}

tg_create :: proc(app: ^App_State, name: string, pinned := false, initial_thread_id := "") -> string {
	trimmed := strings.trim_space(name)
	if len(trimmed) == 0 || tg_count(app) >= MAX_THREAD_GROUPS do return ""
	id_buf: [64]u8
	gid := tg_next_id(id_buf[:])
	gi := store_thread_group_create(&app.client.state, gid, trimmed, pinned, initial_thread_id)
	if gi < 0 do return ""
	if app.client.connected {
		_ = daemon_client_create_thread_group(&app.client, app.client.state.thread_groups[gi].id, trimmed, pinned, initial_thread_id)
	}
	sbg_mark_dirty(app, true)
	return app.client.state.thread_groups[gi].id
}

tg_add_thread_id :: proc(app: ^App_State, group_id, thread_id: string) -> bool {
	if !store_thread_group_add_member(&app.client.state, group_id, thread_id) do return false
	if app.client.connected {
		_ = daemon_client_add_to_thread_group(&app.client, group_id, thread_id)
	}
	sbg_mark_dirty(app, true)
	return true
}

tg_add_session :: proc(app: ^App_State, group_id: string, agent_idx: int) -> bool {
	if agent_idx < 0 || agent_idx >= app.agent_count do return false
	tid := agent_id(&app.agents[agent_idx])
	if len(tid) == 0 do return false
	return tg_add_thread_id(app, group_id, tid)
}

tg_remove_thread_id :: proc(app: ^App_State, thread_id: string) -> bool {
	if !store_thread_group_remove_member(&app.client.state, thread_id) do return false
	if app.client.connected {
		_ = daemon_client_remove_from_thread_group(&app.client, thread_id)
	}
	sbg_mark_dirty(app, true)
	return true
}

tg_remove_session :: proc(app: ^App_State, agent_idx: int) -> bool {
	if agent_idx < 0 || agent_idx >= app.agent_count do return false
	return tg_remove_thread_id(app, agent_id(&app.agents[agent_idx]))
}

tg_rename :: proc(app: ^App_State, group_id, new_name: string) -> bool {
	trimmed := strings.trim_space(new_name)
	if !store_thread_group_rename(&app.client.state, group_id, trimmed) do return false
	if app.client.connected {
		_ = daemon_client_rename_thread_group(&app.client, group_id, trimmed)
	}
	sbg_mark_dirty(app, false)
	return true
}

tg_toggle_pin :: proc(app: ^App_State, group_id: string) -> bool {
	gi := store_find_thread_group(&app.client.state, group_id)
	if gi < 0 do return false
	tg := &app.client.state.thread_groups[gi]
	tg.pinned = !tg.pinned
	if app.client.connected {
		_ = daemon_client_set_thread_group_flags(&app.client, tg.id, tg.pinned, tg.collapsed)
	}
	sbg_mark_dirty(app, true)
	return true
}

tg_toggle_collapsed :: proc(app: ^App_State, group_id: string) -> bool {
	gi := store_find_thread_group(&app.client.state, group_id)
	if gi < 0 do return false
	tg := &app.client.state.thread_groups[gi]
	tg.collapsed = !tg.collapsed
	if app.client.connected {
		_ = daemon_client_set_thread_group_flags(&app.client, tg.id, tg.pinned, tg.collapsed)
	}
	sbg_mark_dirty(app, false)
	return true
}

tg_ungroup :: proc(app: ^App_State, group_id: string) -> bool {
	if app.client.connected {
		_ = daemon_client_delete_thread_group(&app.client, group_id)
	}
	if !store_thread_group_delete(&app.client.state, group_id) do return false
	sbg_mark_dirty(app, true)
	return true
}

// ── Collapsed Rollup & Cross-project Hints ───────────────────────────────────

// Computes the most urgent status across all active (non-snoozed, non-settled, non-archived)
// member sessions of thread group `group_idx`. Empty groups and groups with only snoozed/settled
// members return (.Idle, 0).
tg_compute_rollup :: proc(app: ^App_State, group_idx: int) -> (rollup: Tg_Rollup_Status, active_count: int) {
	if group_idx < 0 || group_idx >= tg_count(app) do return .Idle, 0
	tg := &app.client.state.thread_groups[group_idx]
	now := diri_now_unix()
	for tid in tg.thread_ids {
		ai := find_agent_idx_by_id(app, tid)
		if ai < 0 || ai >= app.agent_count do continue
		a := &app.agents[ai]
		if a.archived || a.dup_hidden do continue
		if sbg_settled_now(app, ai) do continue
		if v, ok := ui_view_get(&app.ui_view, tid); ok {
			if v.snoozed_until > now do continue
		}
		if app.sbg.valid && (app.sbg.section[ai] == .Snoozed || app.sbg.section[ai] == .Settled || app.sbg.section[ai] == .Archived) do continue
		active_count += 1
		woke := ai < MAX_AGENTS && app.sbg.valid && app.sbg.woke[ai]
		if !woke {
			if v, ok := ui_view_get(&app.ui_view, tid); ok do woke = sbg_view_is_woke(v)
		}
		r := tg_rollup_for_status(resolve_agent_status(a), woke)
		if r > rollup do rollup = r
	}
	return
}

// Returns the remote host label for an agent (empty if local).
tg_agent_host :: proc(app: ^App_State, agent_idx: int) -> string {
	if agent_idx < 0 || agent_idx >= app.agent_count do return ""
	a := &app.agents[agent_idx]
	if h := remote_row_host(a); len(h) > 0 do return h
	if a.kind == .Chat {
		if dt := app_store_thread_for_agent(app, agent_idx); dt != nil && len(dt.host) > 0 {
			return dt.host
		}
	}
	return ""
}

// True when a thread group's active members span > 1 project or include a remote host.
tg_group_spans_multiple_projects :: proc(app: ^App_State, group_idx: int) -> bool {
	if group_idx < 0 || group_idx >= tg_count(app) do return false
	tg := &app.client.state.thread_groups[group_idx]
	first_grp := -2
	for tid in tg.thread_ids {
		ai := find_agent_idx_by_id(app, tid)
		if ai < 0 || ai >= app.agent_count do continue
		a := &app.agents[ai]
		if a.archived || a.dup_hidden do continue
		if len(tg_agent_host(app, ai)) > 0 do return true
		if first_grp == -2 {
			first_grp = a.group
		} else if a.group != first_grp {
			return true
		}
	}
	return false
}

// Quiet project/host hint for a member row when its group spans multiple projects or machines.
tg_member_hint :: proc(app: ^App_State, agent_idx: int, buf: []u8) -> string {
	if agent_idx < 0 || agent_idx >= app.agent_count do return ""
	a := &app.agents[agent_idx]
	host := tg_agent_host(app, agent_idx)
	proj := ""
	if a.group >= 0 && a.group < app.group_count {
		proj = group_label(&app.groups[a.group], app.locale)
	}
	if len(host) > 0 && len(proj) > 0 do return fmt.bprintf(buf, "%s · %s", host, proj)
	if len(host) > 0 do return host
	return proj
}

// ── Sidebar Geometry & Drawing ───────────────────────────────────────────────

// Draws one cross-project thread group header row. Returns true when animated (working rollup mark).
tg_draw_header :: proc(
	dl: ^Draw_List,
	sg: ^Sidebar_Geom,
	app: ^App_State,
	tgi: int,
	hr: Rect,
	th: ^Theme,
	sm: Size_Metrics,
	mx, my: f32,
	hov: bool,
) -> (anim: bool) {
	if tgi < 0 || tgi >= tg_count(app) do return false
	tg := &app.client.state.thread_groups[tgi]
	g := &sg.sbg
	if hov do draw_rect(dl, hr, th.hover_fill, 8.0)
	mid := hr.y + hr.h * 0.5

	// Quiet monochrome group mark: pin when pinned, subtle columns icon when unpinned.
	ic_col := tg.pinned ? th.text_secondary : th.text_muted
	draw_ui_icon(dl, tg.pinned ? .Pin_02 : .Columns_02, hr.x + 16, mid, tg.pinned ? 11.5 : 12.0, ic_col)

	collapsed := tg.collapsed
	rollup := collapsed ? g.tg_rollup[tgi] : Tg_Rollup_Status.Idle
	hidden := collapsed ? g.tg_hidden[tgi] : i32(0)

	right_w: f32 = 28
	if collapsed && hidden > 0 do right_w += 22
	if collapsed && rollup != .Idle do right_w += 18

	name_col := th.text
	name_col[3] *= 0.92
	nw := draw_text_ellipsized(dl, tg.name, hr.x + 32, hr, max(0, hr.w - 32 - right_w), sm.body_pt - 0.5, name_col, .Medium)

	x := hr.x + 32 + nw + 10
	if collapsed && rollup != .Idle {
		switch rollup {
		case .Idle:
		case .Working:
			anim |= draw_status_indicator(dl, .Working, x, mid, th, app.elapsed_sec, false, 0.86)
		case .Needs_Input:
			draw_rect(dl, Rect{x - 3.25, mid - 3.25, 6.5, 6.5}, th.status_waiting, 3.25)
		case .Failed:
			draw_rect(dl, Rect{x - 3.25, mid - 3.25, 6.5, 6.5}, sbg_failed_color(th), 3.25)
		case .Unread:
			draw_rect(dl, Rect{x - 3.25, mid - 3.25, 6.5, 6.5}, th.status_active, 3.25)
		}
		dr := Rect{x - 8, hr.y, 16, hr.h}
		tip_hov(hov && rect_contains(dr, mx, my), dr, tg_rollup_tip(rollup), "", 600 + tgi)
		x += 14
	}
	if collapsed && hidden > 0 {
		cbuf: [12]u8
		cs := fmt.bprintf(cbuf[:], "%d", hidden)
		draw_text_centered_y(dl, cs, x - 3, hr, sm.cap_pt - 0.5, th.text_muted, .Regular)
	}

	if hov {
		chev_r := Rect{hr.x + hr.w - 26, hr.y, 26, hr.h}
		tip_hov(rect_contains(chev_r, mx, my), chev_r, tr(app.locale, collapsed ? .Tip_Expand : .Tip_Collapse), "", 700 + tgi)
	}
	draw_ui_icon(dl, collapsed ? .Chevron_Right : .Chevron_Down, hr.x + hr.w - 15, mid, 11.0, th.text_muted)
	return
}

// ── Context Menu Picker ("Add to group") ─────────────────────────────────────

tg_open_add_menu :: proc(app: ^App_State, agent_idx: int, anchor: Rect) {
	if agent_idx < 0 || agent_idx >= app.agent_count do return
	m := &app.sbg.menu
	m^ = Sbg_Menu{kind = .Thread_Group_Picker, target = agent_idx}
	id := agent_id(&app.agents[agent_idx])
	m.target_len = min(len(id), len(m.target_id))
	copy(m.target_id[:m.target_len], id[:m.target_len])
	order: [MAX_THREAD_GROUPS]int
	n_grp := tg_ordered_indices(app, &order)
	w: f32 = 212
	for k in 0 ..< n_grp {
		w = max(w, min(280, measure_text(app.client.state.thread_groups[order[k]].name, 12.5, .Regular) + 64))
	}
	// Existing groups + "New group…" at the bottom.
	sbg_open_menu(app, anchor, w, n_grp + 1, false, true)
}

tg_menu_confirm :: proc(app: ^App_State, i: int) {
	idx := sbg_menu_target(app)
	order: [MAX_THREAD_GROUPS]int
	n_grp := tg_ordered_indices(app, &order)
	if i == n_grp {
		// "New group…" — open the ⌘K create-group prompt targeting this session.
		tid := idx >= 0 ? agent_id(&app.agents[idx]) : ""
		tg_palette_open_for(app, .Create, "", tid)
		return
	}
	if i >= 0 && i < n_grp && idx >= 0 {
		gid := app.client.state.thread_groups[order[i]].id
		_ = tg_add_session(app, gid, idx)
	}
}

tg_menu_draw_item :: proc(dl: ^Draw_List, app: ^App_State, i: int, ir: Rect, rov: bool, th: ^Theme) {
	order: [MAX_THREAD_GROUPS]int
	n_grp := tg_ordered_indices(app, &order)
	tcol := rov ? th.text : th.text_secondary
	if i == n_grp {
		draw_plus_icon(dl, ir.x + 17, ir.y + ir.h * 0.5, rov ? th.text : th.text_muted, 4.0)
		draw_text_ellipsized(dl, "New group…", ir.x + 32, ir, max(0, ir.w - 42), 12.5, tcol, .Regular)
		return
	}
	if i < 0 || i >= n_grp do return
	gi := order[i]
	tg := &app.client.state.thread_groups[gi]
	target_idx := sbg_menu_target(app)
	cur_gi := target_idx >= 0 ? tg_for_agent(app, target_idx) : -1
	on := cur_gi == gi
	draw_ui_icon(dl, tg.pinned ? .Pin_02 : .Columns_02, ir.x + 17, ir.y + ir.h * 0.5, 12.0, on || rov ? th.text : th.text_muted)
	draw_text_ellipsized(dl, tg.name, ir.x + 32, ir, max(0, ir.w - 58), 12.5, on || rov ? th.text : th.text_secondary, .Regular)
	if on do draw_ui_icon(dl, .Check, ir.x + ir.w - 14, ir.y + ir.h * 0.5, 11.5, th.text_secondary)
}

// Right-click menu items on a thread group header.
tg_ctx_header_items :: proc(app: ^App_State, tgi: int, out: ^[CTX_MENU_MAX]Ctx_Menu_Item) -> int {
	if tgi < 0 || tgi >= tg_count(app) do return 0
	tg := &app.client.state.thread_groups[tgi]
	n := 0
	out[n] = Ctx_Menu_Item{.Tg_Pin_Group, tg.pinned ? "Unpin group" : "Pin group", false, tgi}
	n += 1
	out[n] = Ctx_Menu_Item{.Tg_Rename_Group, "Rename group", false, tgi}
	n += 1
	out[n] = Ctx_Menu_Item{.Tg_Ungroup, "Ungroup", false, tgi}
	n += 1
	return n
}

tg_ctx_header_run :: proc(app: ^App_State, act: Ctx_Action, tgi: int) {
	if tgi < 0 || tgi >= tg_count(app) do return
	gid := strings.clone(app.client.state.thread_groups[tgi].id, context.temp_allocator)
	#partial switch act {
	case .Tg_Pin_Group:
		_ = tg_toggle_pin(app, gid)
	case .Tg_Rename_Group:
		tg_palette_open_for(app, .Rename_Input, gid, "")
	case .Tg_Ungroup:
		_ = tg_ungroup(app, gid)
	}
}

// ── ⌘K Palette Sub-Pages ─────────────────────────────────────────────────────

Tg_Palette_Mode :: enum u8 {
	None,
	Create,       // type a new group name (optionally adding target_tid)
	Add_Session,  // pick a group for target_tid, or type a new name
	Pick_Pin,     // pick a group to pin/unpin
	Pick_Rename,  // pick a group to rename
	Rename_Input, // type new name for target_gid
	Pick_Ungroup, // pick a group to ungroup
}

Tg_Palette_State :: struct {
	mode:           Tg_Palette_Mode,
	target_gid_buf: [64]u8,
	target_gid_len: int,
	target_tid_buf: [64]u8,
	target_tid_len: int,
}

g_tg_pal: Tg_Palette_State

@(private = "file")
TG_PAL_CREATE_NEW :: -100

tg_palette_active :: proc(app: ^App_State) -> bool {
	if g_tg_pal.mode != .None && !behavior_is_open(&app.beh, ID_CMD_MENU) {
		g_tg_pal.mode = .None
	}
	return g_tg_pal.mode != .None
}

tg_palette_target_gid :: proc() -> string {
	return string(g_tg_pal.target_gid_buf[:g_tg_pal.target_gid_len])
}

tg_palette_target_tid :: proc() -> string {
	return string(g_tg_pal.target_tid_buf[:g_tg_pal.target_tid_len])
}

tg_palette_enter :: proc(app: ^App_State, mode: Tg_Palette_Mode, gid := "", tid := "") {
	g_tg_pal.mode = mode
	g_tg_pal.target_gid_len = copy(g_tg_pal.target_gid_buf[:], gid)
	g_tg_pal.target_tid_len = copy(g_tg_pal.target_tid_buf[:], tid)
	field_clear(&app.cmd_field)
	if mode == .Rename_Input {
		if gi := store_find_thread_group(&app.client.state, gid); gi >= 0 {
			_ = field_append_text(&app.cmd_field, app.client.state.thread_groups[gi].name)
			_, _ = edit_field_apply(&app.cmd_field, .Select_All, false, nil, 0)
		}
	}
	g_cmd_layout.scroll = 0
	if !behavior_is_open(&app.beh, ID_CMD_MENU) {
		_ = behavior_open_overlay(&app.beh, Overlay_Layer{
			id               = ID_CMD_MENU,
			kind             = .Modal,
			initial_focus_id = ID_CMD_INPUT,
			trap_focus       = true,
			roving_count     = 1,
			roving_index     = 0,
		})
	}
	app.beh.focused_id = ID_CMD_INPUT
	behavior_set_roving_index(&app.beh, ID_CMD_MENU, 0)
}

// Opens ⌘K directly into a thread-group page (e.g. from right-click menu).
tg_palette_open_for :: proc(app: ^App_State, mode: Tg_Palette_Mode, gid := "", tid := "") {
	for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id               = ID_CMD_MENU,
		kind             = .Modal,
		initial_focus_id = ID_CMD_INPUT,
		trap_focus       = true,
		roving_count     = 1,
		roving_index     = 0,
	}) {
		trigger_overlay_entrance(app)
	}
	tg_palette_enter(app, mode, gid, tid)
}

tg_palette_chip :: proc() -> string {
	switch g_tg_pal.mode {
	case .None:         return ""
	case .Create:       return "New group"
	case .Add_Session:  return "Add to group"
	case .Pick_Pin:     return "Pin group"
	case .Pick_Rename, .Rename_Input: return "Rename group"
	case .Pick_Ungroup: return "Ungroup"
	}
	return ""
}

tg_palette_placeholder :: proc() -> string {
	switch g_tg_pal.mode {
	case .None:         return ""
	case .Create:       return "Group name"
	case .Add_Session:  return "Pick or type a group name"
	case .Pick_Pin:     return "Choose a group"
	case .Pick_Rename:  return "Choose a group to rename"
	case .Rename_Input: return "New group name"
	case .Pick_Ungroup: return "Choose a group to ungroup"
	}
	return ""
}

tg_palette_empty_text :: proc() -> string {
	switch g_tg_pal.mode {
	case .Create, .Rename_Input: return ""
	case .None, .Add_Session, .Pick_Pin, .Pick_Rename, .Pick_Ungroup:
		return "No groups"
	}
	return ""
}

tg_palette_key :: proc(app: ^App_State, ev: Event) -> bool {
	if !tg_palette_active(app) do return false
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_CMD_MENU || (ev.mods & (MOD_CMD | MOD_ALT | MOD_CTRL | MOD_SHIFT)) != 0 do return false
	if ev.key == .Escape || (ev.key == .Backspace && app.cmd_field.len == 0 && app.cmd_field.marked_len == 0) {
		g_tg_pal.mode = .None
		field_clear(&app.cmd_field)
		g_cmd_layout.scroll = 0
		behavior_set_roving_index(&app.beh, ID_CMD_MENU, 0)
		return true
	}
	return false
}

// Root ⌘K actions for thread groups.
tg_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n_in: int) -> int {
	n := n_in
	add_cmd :: proc(out: ^[48]Cmd_Entry, n: ^int, query, label: string, kind: Cmd_Item_Kind, arg := 0) {
		if n^ >= len(out) || !contains_ci(label, query) do return
		out[n^] = Cmd_Entry{kind = kind, agent_idx = -1, label = label, search_idx = arg}
		n^ += 1
	}

	add_cmd(out, &n, query, "New thread group…", .Tg_New_Group)

	has_active := app.active_agent >= 0 && app.active_agent < app.agent_count && len(agent_id(&app.agents[app.active_agent])) > 0
	active_gi := has_active ? tg_for_agent(app, app.active_agent) : -1
	if has_active {
		add_cmd(out, &n, query, "Add session to group…", .Tg_Add_Session)
		if active_gi >= 0 {
			add_cmd(out, &n, query, "Remove session from group", .Tg_Remove_Session)
		}
	}

	if tg_count(app) > 0 {
		if active_gi >= 0 {
			pinned := app.client.state.thread_groups[active_gi].pinned
			add_cmd(out, &n, query, pinned ? "Unpin group" : "Pin group", .Tg_Pin_Group, active_gi)
			add_cmd(out, &n, query, "Rename group…", .Tg_Rename_Group, active_gi)
			add_cmd(out, &n, query, "Ungroup", .Tg_Ungroup, active_gi)
		} else {
			add_cmd(out, &n, query, "Pin / Unpin group…", .Tg_Pin_Group, -1)
			add_cmd(out, &n, query, "Rename group…", .Tg_Rename_Group, -1)
			add_cmd(out, &n, query, "Ungroup…", .Tg_Ungroup, -1)
		}
	}
	return n
}

tg_cmd_execute_root :: proc(app: ^App_State, entry: Cmd_Entry) -> (keep_palette: bool) {
	#partial switch entry.kind {
	case .Tg_New_Group:
		tid := ""
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			tid = agent_id(&app.agents[app.active_agent])
		}
		tg_palette_enter(app, .Create, "", tid)
		return true
	case .Tg_Add_Session:
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			tg_palette_enter(app, .Add_Session, "", agent_id(&app.agents[app.active_agent]))
			return true
		}
	case .Tg_Remove_Session:
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			_ = tg_remove_session(app, app.active_agent)
		}
	case .Tg_Pin_Group:
		if entry.search_idx >= 0 && entry.search_idx < tg_count(app) {
			gid := strings.clone(app.client.state.thread_groups[entry.search_idx].id, context.temp_allocator)
			_ = tg_toggle_pin(app, gid)
		} else {
			tg_palette_enter(app, .Pick_Pin)
			return true
		}
	case .Tg_Rename_Group:
		if entry.search_idx >= 0 && entry.search_idx < tg_count(app) {
			gid := strings.clone(app.client.state.thread_groups[entry.search_idx].id, context.temp_allocator)
			tg_palette_enter(app, .Rename_Input, gid)
			return true
		}
		tg_palette_enter(app, .Pick_Rename)
		return true
	case .Tg_Ungroup:
		if entry.search_idx >= 0 && entry.search_idx < tg_count(app) {
			gid := strings.clone(app.client.state.thread_groups[entry.search_idx].id, context.temp_allocator)
			_ = tg_ungroup(app, gid)
		} else {
			tg_palette_enter(app, .Pick_Ungroup)
			return true
		}
	}
	return false
}

tg_palette_entries :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry) -> int {
	q := strings.trim_space(query)
	n := 0
	switch g_tg_pal.mode {
	case .None:
	case .Create:
		if len(q) > 0 {
			out[n] = Cmd_Entry{kind = .Tg_Palette_Item, agent_idx = -1, label = fmt.tprintf("Create \"%s\"", q), search_idx = TG_PAL_CREATE_NEW}
			n += 1
		}
	case .Rename_Input:
		if len(q) > 0 {
			out[n] = Cmd_Entry{kind = .Tg_Palette_Item, agent_idx = -1, label = fmt.tprintf("Rename to \"%s\"", q), search_idx = TG_PAL_CREATE_NEW}
			n += 1
		}
	case .Add_Session, .Pick_Pin, .Pick_Rename, .Pick_Ungroup:
		order: [MAX_THREAD_GROUPS]int
		n_grp := tg_ordered_indices(app, &order)
		exact := false
		for k in 0 ..< n_grp {
			gi := order[k]
			tg := &app.client.state.thread_groups[gi]
			if strings.equal_fold(tg.name, q) do exact = true
			if !contains_ci(tg.name, q) do continue
			if n >= len(out) do break
			sc := ""
			if g_tg_pal.mode == .Pick_Pin {
				sc = tg.pinned ? "Pinned" : ""
			} else if g_tg_pal.mode == .Add_Session && len(tg_palette_target_tid()) > 0 {
				if store_thread_group_for_thread(&app.client.state, tg_palette_target_tid()) == gi do sc = "Current"
			}
			out[n] = Cmd_Entry{kind = .Tg_Palette_Item, agent_idx = -1, label = tg.name, shortcut = sc, search_idx = gi}
			n += 1
		}
		if g_tg_pal.mode == .Add_Session && len(q) > 0 && !exact && n < len(out) {
			out[n] = Cmd_Entry{kind = .Tg_Palette_Item, agent_idx = -1, label = fmt.tprintf("New group \"%s\"", q), search_idx = TG_PAL_CREATE_NEW}
			n += 1
		}
	}
	cmd_layout_build(out[:n])
	return n
}

tg_palette_execute :: proc(app: ^App_State, entry: Cmd_Entry) -> (keep_palette: bool) {
	q := strings.trim_space(field_str(&app.cmd_field))
	switch g_tg_pal.mode {
	case .None:
	case .Create:
		if len(q) > 0 {
			_ = tg_create(app, q, false, tg_palette_target_tid())
		}
		g_tg_pal.mode = .None
	case .Rename_Input:
		if len(q) > 0 {
			_ = tg_rename(app, tg_palette_target_gid(), q)
		}
		g_tg_pal.mode = .None
	case .Add_Session:
		tid := strings.clone(tg_palette_target_tid(), context.temp_allocator)
		if entry.search_idx == TG_PAL_CREATE_NEW {
			if len(q) > 0 do _ = tg_create(app, q, false, tid)
		} else if entry.search_idx >= 0 && entry.search_idx < tg_count(app) {
			gid := strings.clone(app.client.state.thread_groups[entry.search_idx].id, context.temp_allocator)
			_ = tg_add_thread_id(app, gid, tid)
		}
		g_tg_pal.mode = .None
	case .Pick_Pin:
		if entry.search_idx >= 0 && entry.search_idx < tg_count(app) {
			gid := strings.clone(app.client.state.thread_groups[entry.search_idx].id, context.temp_allocator)
			_ = tg_toggle_pin(app, gid)
		}
		g_tg_pal.mode = .None
	case .Pick_Rename:
		if entry.search_idx >= 0 && entry.search_idx < tg_count(app) {
			gid := strings.clone(app.client.state.thread_groups[entry.search_idx].id, context.temp_allocator)
			tg_palette_enter(app, .Rename_Input, gid)
			return true
		}
		g_tg_pal.mode = .None
	case .Pick_Ungroup:
		if entry.search_idx >= 0 && entry.search_idx < tg_count(app) {
			gid := strings.clone(app.client.state.thread_groups[entry.search_idx].id, context.temp_allocator)
			_ = tg_ungroup(app, gid)
		}
		g_tg_pal.mode = .None
	}
	return false
}

tg_palette_draw_row :: proc(dl: ^Draw_List, app: ^App_State, e: Cmd_Entry, ir: Rect, sel: bool, th: ^Theme) {
	is_create := e.search_idx == TG_PAL_CREATE_NEW
	icon: UI_Icon = .Columns_02
	if is_create {
		icon = g_tg_pal.mode == .Rename_Input ? .Edit_03 : .Plus
	} else if e.search_idx >= 0 && e.search_idx < tg_count(app) && app.client.state.thread_groups[e.search_idx].pinned {
		icon = .Pin_02
	}
	draw_ui_icon(dl, icon, ir.x + 16, ir.y + ir.h * 0.5, 13.0, sel ? th.text : th.text_muted)
	sc_w := len(e.shortcut) > 0 ? (measure_text(e.shortcut, 11.5, .Regular) + 16) : 0
	draw_text_ellipsized(dl, e.label, ir.x + 32, ir, max(0, ir.w - 44 - sc_w), 13.0, sel ? th.text : th.text_secondary, .Regular)
	if len(e.shortcut) > 0 {
		draw_text_right(dl, e.shortcut, ir, 12, 11.5, th.text_muted, .Regular)
	}
}
