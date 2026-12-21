package diri

// ── Live Todo Checklist & Proposed Plan Card UI (agent_events.odin) ──────────
//
// Renders the structured TodoWrite / Codex todo_list / ACP plan checklists and
// ExitPlanMode proposed plans already parsed and streamed by `agent_events.odin`.
//
// - Todo checklist: docks quietly above the composer (below the transcript).
//   Starts collapsed as a single-line summary ("2 of 5 · Writing diff view ▾");
//   click expands the checklist in place. Auto-hides once all items finish and
//   the turn ends, unless explicitly expanded.
// - Proposed plan card: renders inline at the bottom of the transcript with full
//   markdown rendering, preview folding for long plans, Copy, Dismiss, and
//   "Approve and implement".

import "core:fmt"
import "core:strings"

TODO_DOCK_HEAD_H   :: f32(30.0)
TODO_DOCK_ROW_H    :: f32(23.0)
TODO_DOCK_GAP      :: f32(6.0)
TODO_DOCK_MAX_ROWS :: 7

PLAN_CARD_HEAD_H   :: f32(34.0)
PLAN_CARD_FOOT_H   :: f32(40.0)
PLAN_CARD_MAX_FOLD :: f32(230.0)

Agent_Events_UI_State :: struct {
	// Per-thread UI toggles (keyed by thread id stored inline)
	tid_buf:         [64]u8,
	tid_len:         int,
	todo_expanded:   bool,
	todo_user_set:   bool,
	todo_dismiss_v:  u64, // ev.version at which user dismissed todos
	plan_expanded:   bool,
	plan_dismiss_v:  u64, // ev.version at which user dismissed plan
	plan_copied_s:   f64, // elapsed_sec until check mark clears
	// Last frame's hit rects
	todo_card_r:     Rect,
	todo_toggle_r:   Rect,
	plan_card_r:     Rect,
	plan_toggle_r:   Rect,
	plan_copy_r:     Rect,
	plan_dismiss_r:  Rect,
	plan_approve_r:  Rect,
}

g_ae_ui: Agent_Events_UI_State

@(private = "file")
ae_ui_bind :: proc(tid: string) {
	if g_ae_ui.tid_len == len(tid) && string(g_ae_ui.tid_buf[:g_ae_ui.tid_len]) == tid do return
	g_ae_ui = {}
	n := min(len(tid), len(g_ae_ui.tid_buf))
	copy(g_ae_ui.tid_buf[:n], tid[:n])
	g_ae_ui.tid_len = n
}

ae_ui_reset_hits :: proc() {
	g_ae_ui.todo_card_r = {}
	g_ae_ui.todo_toggle_r = {}
	g_ae_ui.plan_card_r = {}
	g_ae_ui.plan_toggle_r = {}
	g_ae_ui.plan_copy_r = {}
	g_ae_ui.plan_dismiss_r = {}
	g_ae_ui.plan_approve_r = {}
}

// ── Live Todo Checklist (docked above composer) ──────────────────────────────

todo_dock_counts :: proc(todos: []Agent_Todo) -> (done, in_prog, total: int, active_label: string) {
	total = len(todos)
	for &t in todos {
		switch t.status {
		case .Completed:
			done += 1
		case .In_Progress:
			in_prog += 1
			if len(active_label) == 0 {
				active_label = len(t.active_form) > 0 ? t.active_form : t.text
			}
		case .Pending:
		}
	}
	return
}

todo_dock_visible :: proc(live: ^Store_Thread) -> (ev: ^Agent_Thread_Events, ok: bool) {
	if fam_page_on(&g_app) do return // a subagent\'s page: the plan is the chat\'s (family_zoom.odin)
	if live == nil do return nil, false
	ae_ui_bind(live.id)
	ev = agent_events_for_thread(live.id)
	if ev == nil || len(ev.todos) == 0 do return nil, false
	if g_ae_ui.todo_dismiss_v == ev.version && ev.version != 0 do return nil, false
	done, _, total, _ := todo_dock_counts(ev.todos[:])
	// Once every task is done and the turn is over, stay quiet unless the user opened it.
	if !live.running && done == total && !g_ae_ui.todo_expanded do return nil, false
	return ev, true
}

todo_dock_height :: proc(live: ^Store_Thread) -> f32 {
	ev, ok := todo_dock_visible(live)
	if !ok do return 0
	if !g_ae_ui.todo_expanded do return TODO_DOCK_HEAD_H
	vis := min(len(ev.todos), TODO_DOCK_MAX_ROWS)
	extra: f32 = len(ev.todos) > TODO_DOCK_MAX_ROWS ? 18.0 : 0.0
	return TODO_DOCK_HEAD_H + 1.0 + 6.0 + f32(vis) * TODO_DOCK_ROW_H + extra + 6.0
}

todo_dock_pad :: proc(live: ^Store_Thread) -> f32 {
	h := todo_dock_height(live)
	return h > 0 ? h + TODO_DOCK_GAP : 0
}

todo_dock_draw :: proc(dl: ^Draw_List, live: ^Store_Thread, comp_r: Rect, below_h: f32, th: ^Theme, tier: Size_Tier, mx, my: f32, blocked: bool) -> bool {
	g_ae_ui.todo_card_r = {}
	g_ae_ui.todo_toggle_r = {}
	ev, ok := todo_dock_visible(live)
	if !ok do return false

	h := todo_dock_height(live)
	r := Rect{comp_r.x, comp_r.y - below_h - TODO_DOCK_GAP - h, comp_r.w, h}
	g_ae_ui.todo_card_r = r
	head_r := Rect{r.x, r.y, r.w, TODO_DOCK_HEAD_H}
	g_ae_ui.todo_toggle_r = head_r

	draw_rect(dl, r, th.surfaces[1], 9.0, th.border, 1.0)
	hov := !blocked && rect_contains(head_r, mx, my)
	if hov {
		draw_rect(dl, Rect{head_r.x + 1, head_r.y + 1, head_r.w - 2, head_r.h - 2}, th.hover_fill, 8.0)
	}

	sm := size_metrics(tier)
	pt := sm.cap_pt
	done, _, total, active_lbl := todo_dock_counts(ev.todos[:])
	bl := head_r.y + head_r.h * 0.5 + pt * 0.35
	mid_y := head_r.y + head_r.h * 0.5
	green, _ := wl_counts_colors(th)

	// Left status cue: check when all done, subtle active dot while in progress, else open ring.
	tx := head_r.x + 12.0
	if done == total {
		draw_ui_icon(dl, .Check, tx + 5.0, mid_y, 12.0, green)
	} else if len(active_lbl) > 0 {
		draw_status_circle(dl, tx + 5.0, mid_y, true, th.status_active)
	} else {
		draw_status_circle(dl, tx + 5.0, mid_y, false, th.text_muted)
	}
	tx += 18.0

	// Right count + chevron.
	cnt_str := fmt.tprintf("%d/%d", done, total)
	cnt_w := measure_text(cnt_str, pt - 0.5, .Mono)
	chev_x := head_r.x + head_r.w - 16.0
	cnt_x := chev_x - 14.0 - cnt_w
	draw_text(dl, cnt_str, cnt_x, bl, pt - 0.5, th.text_muted, .Mono)
	draw_ui_icon(dl, g_ae_ui.todo_expanded ? .Chevron_Down : .Chevron_Up, chev_x, mid_y, 10.5, hov ? th.text : th.text_muted)

	// Header label: active task when collapsed, or "Tasks" when expanded/idle.
	title := (!g_ae_ui.todo_expanded && len(active_lbl) > 0) ? active_lbl : "Tasks"
	avail := max(40.0, cnt_x - tx - 10.0)
	draw_text_ellipsized(dl, title, tx, head_r, avail, pt, hov || len(active_lbl) > 0 ? th.text : th.text_secondary)

	if !g_ae_ui.todo_expanded do return false

	// Expanded flat checklist rows.
	y := head_r.y + head_r.h
	draw_rect(dl, Rect{r.x + 1, y, r.w - 2, 1}, th.border)
	y += 7.0
	vis := min(len(ev.todos), TODO_DOCK_MAX_ROWS)
	for i in 0 ..< vis {
		td := ev.todos[i]
		ry := y + f32(i) * TODO_DOCK_ROW_H
		rmid := ry + TODO_DOCK_ROW_H * 0.5
		rbl := rmid + pt * 0.35
		ix := r.x + 17.0
		label := td.status == .In_Progress && len(td.active_form) > 0 ? td.active_form : td.text
		lcol := th.text_secondary
		switch td.status {
		case .Completed:
			draw_ui_icon(dl, .Check, ix, rmid, 11.5, green)
			lcol = th.text_muted
		case .In_Progress:
			draw_status_circle(dl, ix, rmid, true, th.status_active)
			lcol = th.text
		case .Pending:
			draw_status_circle(dl, ix, rmid, false, th.text_muted)
			lcol = th.text_secondary
		}
		draw_text_ellipsized(dl, label, r.x + 30.0, Rect{r.x + 30.0, ry, max(40.0, r.w - 42.0), TODO_DOCK_ROW_H}, max(40.0, r.w - 42.0), pt, lcol)
	}
	if len(ev.todos) > TODO_DOCK_MAX_ROWS {
		my_y := y + f32(vis) * TODO_DOCK_ROW_H + 10.0
		draw_text(dl, fmt.tprintf("%d more tasks", len(ev.todos) - TODO_DOCK_MAX_ROWS), r.x + 30.0, my_y, pt - 0.5, th.text_muted)
	}
	return false
}

todo_dock_mouse_down :: proc(live: ^Store_Thread, x, y: f32) -> bool {
	if g_ae_ui.todo_card_r.w <= 0 || !rect_contains(g_ae_ui.todo_card_r, x, y) do return false
	if rect_contains(g_ae_ui.todo_toggle_r, x, y) {
		g_ae_ui.todo_expanded = !g_ae_ui.todo_expanded
		g_ae_ui.todo_user_set = true
	}
	return true
}

// ── Proposed Plan Card (inline at bottom of transcript) ──────────────────────

// Extracts a clean title from the first markdown heading (e.g. "# Auth refactor") or returns "Plan",
// along with the body stripped of that duplicate leading heading (anti-slop: never repeat a label).
plan_card_title :: proc(plan: string) -> string {
	t, _ := plan_card_split(plan)
	return t
}

plan_card_split :: proc(plan: string) -> (title, body: string) {
	rest := plan
	off := 0
	for off < len(rest) {
		nl := strings.index_byte(rest[off:], '\n')
		end := nl >= 0 ? off + nl : len(rest)
		t := strings.trim_space(rest[off:end])
		next := nl >= 0 ? end + 1 : len(rest)
		if len(t) == 0 {
			off = next
			continue
		}
		if strings.has_prefix(t, "#") {
			h := strings.trim_space(strings.trim_left(t, "#"))
			if len(h) > 0 {
				b := strings.trim_left_space(rest[next:])
				return h, len(b) > 0 ? b : rest
			}
		}
		break
	}
	return "Plan", plan
}

plan_card_visible :: proc(live: ^Store_Thread) -> (ev: ^Agent_Thread_Events, ok: bool) {
	if live == nil do return nil, false
	ae_ui_bind(live.id)
	ev = agent_events_for_thread(live.id)
	if ev == nil || len(ev.plan) == 0 do return nil, false
	if g_ae_ui.plan_dismiss_v == ev.version && ev.version != 0 do return nil, false
	return ev, true
}

plan_card_draw :: proc(
	dl: ^Draw_List,
	live: ^Store_Thread,
	x, y, w: f32,
	sm: Size_Metrics,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	now_s: f64,
	vp: Rect, // what shows of the chat: nothing outside it takes a click
	focused := true, // a split's other chats show their plan, but the clicks and what is open are the focused one's
) -> f32 {
	ev: ^Agent_Thread_Events
	mine := focused
	if focused {
		g_ae_ui.plan_card_r = {}
		g_ae_ui.plan_toggle_r = {}
		g_ae_ui.plan_copy_r = {}
		g_ae_ui.plan_dismiss_r = {}
		g_ae_ui.plan_approve_r = {}
		ok: bool
		if ev, ok = plan_card_visible(live); !ok do return 0
	} else {
		if live == nil do return 0
		ev = agent_events_for_thread(live.id)
		if ev == nil || len(ev.plan) == 0 do return 0
		mine = string(g_ae_ui.tid_buf[:g_ae_ui.tid_len]) == live.id // it had the focus last: it stays as it was
		if mine && g_ae_ui.plan_dismiss_v == ev.version && ev.version != 0 do return 0
	}
	// A plan being written grows in full and stays open once it is done, so it never jumps shut;
	// it has nothing to approve until then.
	live := ev.plan_live
	if live && mine do g_ae_ui.plan_expanded = true
	expanded := mine && g_ae_ui.plan_expanded

	pad_x: f32 = 14.0
	body_w := max(120.0, w - pad_x * 2)
	title, plan_body := plan_card_split(ev.plan)
	md_h := words_layout_or_draw_metal(nil, plan_body, false, 0, 0, body_w, sm, th, false, "", "", 0, 0, true)
	foldable := !live && md_h > PLAN_CARD_MAX_FOLD + 24.0
	vis_body_h := (foldable && !expanded) ? PLAN_CARD_MAX_FOLD : md_h
	fold_row_h: f32 = foldable ? 26.0 : 0.0
	foot_h: f32 = live ? 0.0 : 1.0 + PLAN_CARD_FOOT_H
	total_h := PLAN_CARD_HEAD_H + 1.0 + 10.0 + vis_body_h + 8.0 + fold_row_h + foot_h

	if dl == nil do return total_h + 12.0

	r := Rect{x, y, w, total_h}
	if focused do g_ae_ui.plan_card_r = rect_intersect(r, vp)
	draw_rect(dl, r, th.surfaces[1], 10.0, th.border, 1.0)

	// Header: icon + title + Copy + Dismiss
	cap_pt := sm.cap_pt
	hmid := r.y + PLAN_CARD_HEAD_H * 0.5
	hbl := hmid + cap_pt * 0.35
	draw_ui_icon(dl, .Book_Open, r.x + pad_x + 5.0, hmid, 12.5, th.text_secondary)

	// Right-side header icon buttons (Dismiss, Copy)
	dis_r := Rect{r.x + r.w - 30.0, r.y + (PLAN_CARD_HEAD_H - 22.0) * 0.5, 22.0, 22.0}
	cp_r := Rect{dis_r.x - 26.0, dis_r.y, 22.0, 22.0}
	if focused do g_ae_ui.plan_dismiss_r, g_ae_ui.plan_copy_r = rect_intersect(dis_r, vp), rect_intersect(cp_r, vp)

	dis_hov := !blocked && rect_contains(dis_r, mx, my)
	if dis_hov do draw_rect(dl, dis_r, th.hover_fill, 5.0)
	draw_ui_icon(dl, .X_Close, dis_r.x + dis_r.w * 0.5, dis_r.y + dis_r.h * 0.5, 11.0, dis_hov ? th.text : th.text_muted)

	cp_hov := !blocked && rect_contains(cp_r, mx, my)
	copied := mine && now_s < g_ae_ui.plan_copied_s
	if cp_hov do draw_rect(dl, cp_r, th.hover_fill, 5.0)
	green, _ := wl_counts_colors(th)
	draw_ui_icon(dl, copied ? .Check : .Copy_01, cp_r.x + cp_r.w * 0.5, cp_r.y + cp_r.h * 0.5, 11.5, copied ? green : (cp_hov ? th.text : th.text_muted))

	tx := r.x + pad_x + 20.0
	draw_text_ellipsized(dl, title, tx, Rect{tx, r.y, max(40.0, cp_r.x - tx - 8.0), PLAN_CARD_HEAD_H}, max(40.0, cp_r.x - tx - 8.0), cap_pt + 0.5, th.text, .Medium)

	// Body: rendered markdown, clipped cleanly when folded.
	cy := r.y + PLAN_CARD_HEAD_H
	draw_rect(dl, Rect{r.x + 1, cy, r.w - 2, 1}, th.border)
	cy += 11.0
	body_r := Rect{r.x + pad_x, cy, body_w, vis_body_h}
	old_clip := clip_push(dl, body_r)
	_ = words_layout_or_draw_metal(dl, plan_body, false, body_r.x, body_r.y, body_w, sm, th, false, "Copy", "Copied", mx, my, blocked)
	dl.clip = old_clip
	cy += vis_body_h + 8.0

	if foldable {
		tog_lbl := expanded ? "Show less" : "Show full plan"
		tw := measure_text(tog_lbl, cap_pt)
		tog_r := Rect{r.x + pad_x - 4.0, cy, tw + 24.0, 22.0}
		if focused do g_ae_ui.plan_toggle_r = rect_intersect(tog_r, vp)
		thov := !blocked && rect_contains(tog_r, mx, my)
		if thov do draw_rect(dl, tog_r, th.hover_fill, 5.0)
		tcol := thov ? th.text : th.text_muted
		draw_text(dl, tog_lbl, tog_r.x + 4.0, tog_r.y + tog_r.h * 0.5 + cap_pt * 0.35, cap_pt, tcol)
		draw_ui_icon(dl, expanded ? .Chevron_Up : .Chevron_Down, tog_r.x + tw + 13.0, tog_r.y + tog_r.h * 0.5, 10.0, tcol)
		cy += fold_row_h
	}

	if live do return total_h + 12.0

	// Footer: primary "Approve and implement" pill button.
	draw_rect(dl, Rect{r.x + 1, cy, r.w - 2, 1}, th.border)
	cy += 1.0
	appr_lbl := "Approve and implement"
	ap_pt := cap_pt
	ap_w := measure_text(appr_lbl, ap_pt, .Medium) + 22.0
	ap_r := Rect{r.x + pad_x, cy + (PLAN_CARD_FOOT_H - 26.0) * 0.5, ap_w, 26.0}
	if focused do g_ae_ui.plan_approve_r = rect_intersect(ap_r, vp)
	ap_hov := !blocked && rect_contains(ap_r, mx, my)
	ap_bg := th.primary_bg
	if ap_hov do ap_bg[3] = min(1.0, ap_bg[3] * 0.88)
	draw_rect(dl, ap_r, ap_bg, 7.0)
	draw_text(dl, appr_lbl, ap_r.x + 11.0, ap_r.y + ap_r.h * 0.5 + ap_pt * 0.35, ap_pt, th.primary_fg, .Medium)

	return total_h + 12.0
}

// What "Approve and implement" sends. A Codex chat hands the plan over with the message: the daemon
// takes the chat out of Plan mode and runs it on a fresh thread (codex_server_approve_plan).
plan_card_approval :: proc(model_id, plan: string) -> (prompt, approved_plan: string) {
	if model_spec_by_id(model_id).provider == .Codex do return "Implement the plan.", plan
	return "Approved. Proceed with the plan.", ""
}

plan_card_mouse_down :: proc(app: ^App_State, x, y: f32) -> bool {
	if g_ae_ui.plan_card_r.w <= 0 || !rect_contains(g_ae_ui.plan_card_r, x, y) do return false
	live := app_active_store_thread(app)
	ev, ok := plan_card_visible(live)
	if !ok do return true
	if g_ae_ui.plan_toggle_r.w > 0 && rect_contains(g_ae_ui.plan_toggle_r, x, y) {
		g_ae_ui.plan_expanded = !g_ae_ui.plan_expanded
		return true
	}
	if rect_contains(g_ae_ui.plan_copy_r, x, y) {
		diri_os_clipboard_set(raw_data(ev.plan), i32(len(ev.plan)))
		g_ae_ui.plan_copied_s = app.elapsed_sec + 1.2
		return true
	}
	if rect_contains(g_ae_ui.plan_dismiss_r, x, y) {
		g_ae_ui.plan_dismiss_v = ev.version
		if live != nil do agent_events_clear_plan(live.id)
		return true
	}
	if g_ae_ui.plan_approve_r.w > 0 && rect_contains(g_ae_ui.plan_approve_r, x, y) {
		g_ae_ui.plan_dismiss_v = ev.version
		plan := strings.clone(ev.plan, context.temp_allocator)
		if live != nil do agent_events_clear_plan(live.id)
		if daemon_client_connected(&app.client) && live != nil {
			prompt, approved := plan_card_approval(live.model_id, plan)
			_ = daemon_client_send_prompt(&app.client, live.id, live.group_idx, live.model_id, prompt, live.cwd, approved_plan = approved)
		}
		return true
	}
	return true
}
