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

TODO_DOCK_HEAD_H   :: f32(38.0)
TODO_DOCK_ROW_H    :: f32(26.0)
TODO_DOCK_GAP      :: f32(8.0)
TODO_DOCK_MAX_ROWS :: 7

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
	extra: f32 = len(ev.todos) > TODO_DOCK_MAX_ROWS ? TODO_DOCK_ROW_H : 0.0
	return TODO_DOCK_HEAD_H + f32(vis) * TODO_DOCK_ROW_H + extra + 10.0
}

todo_dock_pad :: proc(live: ^Store_Thread) -> f32 {
	h := todo_dock_height(live)
	return h > 0 ? h + TODO_DOCK_GAP : 0
}

// Fluid card like the composer and the question cards: the same surface, a 20pt text inset,
// and an inset hover pill on the header row. Expanded, the header becomes the quiet "Tasks" caption.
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

	ff_ask_draw_surface(dl, r, th)
	rin: f32 = 4.0
	hov := !blocked && rect_contains(head_r, mx, my)
	if hov {
		hr := Rect{head_r.x + rin, head_r.y + rin, head_r.w - rin * 2.0, head_r.h - rin * 2.0}
		draw_rect(dl, hr, th.hover_fill, hr.h * 0.5)
	}

	pt: f32 = 13.5
	cap_pt: f32 = 12.0
	done, _, total, active_lbl := todo_dock_counts(ev.todos[:])
	mid_y := head_r.y + head_r.h * 0.5
	green, _ := wl_counts_colors(th)
	px: f32 = 20.0
	expanded := g_ae_ui.todo_expanded

	// Right: count, then the chevron.
	chev_x := head_r.x + head_r.w - px - 4.0
	draw_ui_icon(dl, expanded ? .Chevron_Down : .Chevron_Up, chev_x, mid_y, 10.5, hov ? th.text : th.text_muted)
	cnt_str := fmt.tprintf("%d/%d", done, total)
	cnt_w := measure_text(cnt_str, cap_pt)
	cnt_x := chev_x - 14.0 - cnt_w
	draw_text(dl, cnt_str, cnt_x, mid_y + cap_pt * 0.35, cap_pt, th.text_muted)

	tx := head_r.x + px
	if expanded {
		draw_text(dl, "Tasks", tx, mid_y + cap_pt * 0.35, cap_pt, th.text_muted)
	} else {
		// Collapsed: the task being worked on, led by its status mark.
		if done == total {
			draw_ui_icon(dl, .Check, tx + 5.0, mid_y, 12.0, green)
		} else if len(active_lbl) > 0 {
			draw_status_circle(dl, tx + 5.0, mid_y, true, th.status_active)
		} else {
			draw_status_circle(dl, tx + 5.0, mid_y, false, th.text_muted)
		}
		tx += 20.0
		title := len(active_lbl) > 0 ? active_lbl : "Tasks"
		avail := max(40.0, cnt_x - tx - 12.0)
		draw_text_ellipsized(dl, title, tx, head_r, avail, pt, len(active_lbl) > 0 || hov ? th.text : th.text_secondary)
		return false
	}

	y := head_r.y + head_r.h - 4.0
	vis := min(len(ev.todos), TODO_DOCK_MAX_ROWS)
	lx := r.x + px + 20.0
	lw := max(40.0, r.w - px * 2.0 - 20.0)
	for i in 0 ..< vis {
		td := ev.todos[i]
		ry := y + f32(i) * TODO_DOCK_ROW_H
		rmid := ry + TODO_DOCK_ROW_H * 0.5
		ix := r.x + px + 5.0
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
		}
		draw_text_ellipsized(dl, label, lx, Rect{lx, ry, lw, TODO_DOCK_ROW_H}, lw, pt, lcol)
	}
	if len(ev.todos) > TODO_DOCK_MAX_ROWS {
		ry := y + f32(vis) * TODO_DOCK_ROW_H
		draw_text(dl, fmt.tprintf("%d more", len(ev.todos) - TODO_DOCK_MAX_ROWS), lx, ry + TODO_DOCK_ROW_H * 0.5 + cap_pt * 0.35, cap_pt, th.text_muted)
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
	plan_live := ev.plan_live
	if plan_live && mine do g_ae_ui.plan_expanded = true
	expanded := mine && g_ae_ui.plan_expanded

	// Fluid Functionalism, like the approval and question cards above the composer (ff_ask_card.odin):
	// the same surface, a quiet caption with round Copy and × buttons, the title, then the plan.
	px, rin: f32 = 20.0, 8.0
	body_w := max(120.0, w - px * 2)
	title, plan_body := plan_card_split(ev.plan)
	has_title := title != "Plan" // plan_card_split's stand-in: the caption already says it
	md_h := words_layout_or_draw_metal(nil, plan_body, false, 0, 0, body_w, sm, th, false, "", "", 0, 0, true)
	foldable := !plan_live && md_h > PLAN_CARD_MAX_FOLD + 24.0
	vis_body_h := (foldable && !expanded) ? PLAN_CARD_MAX_FOLD : md_h
	fold_h: f32 = foldable ? 34.0 : 0.0
	foot_h: f32 = plan_live ? 0.0 : 10.0 + 30.0
	total_h := 14.0 + 18.0 + 6.0 + (has_title ? 22.0 + 8.0 : 0.0) + vis_body_h + fold_h + foot_h + 14.0

	if dl == nil do return total_h + 12.0

	r := Rect{x, y, w, total_h}
	if focused do g_ae_ui.plan_card_r = rect_intersect(r, vp)
	ff_ask_draw_surface(dl, r, th)
	cap_pt: f32 = 12.0
	cx := r.x + px
	cy := r.y + 14.0

	// Header: "Plan" · Copy · ×
	dis_r := Rect{r.x + r.w - rin - 24.0, cy - 3.0, 24.0, 24.0}
	cp_r := Rect{dis_r.x - 26.0, dis_r.y, 24.0, 24.0}
	if focused do g_ae_ui.plan_dismiss_r, g_ae_ui.plan_copy_r = rect_intersect(dis_r, vp), rect_intersect(cp_r, vp)
	dis_hov := !blocked && rect_contains(dis_r, mx, my)
	if dis_hov do draw_rect(dl, dis_r, th.hover_fill, 12.0)
	draw_ui_icon(dl, .X_Close, dis_r.x + 12.0, dis_r.y + 12.0, 11.5, dis_hov ? th.text : th.text_muted)
	cp_hov := !blocked && rect_contains(cp_r, mx, my)
	copied := mine && now_s < g_ae_ui.plan_copied_s
	if cp_hov do draw_rect(dl, cp_r, th.hover_fill, 12.0)
	green, _ := wl_counts_colors(th)
	draw_ui_icon(dl, copied ? .Check : .Copy_01, cp_r.x + 12.0, cp_r.y + 12.0, 11.5, copied ? green : (cp_hov ? th.text : th.text_muted))
	if focused {
		tip(cp_r, copied ? "Copied" : "Copy", "", 0, blocked)
		tip(dis_r, "Dismiss", "", 1, blocked)
	}
	draw_text_ellipsized(dl, "Plan", cx, Rect{cx, cy, max(0, cp_r.x - 8.0 - cx), 18.0}, max(0, cp_r.x - 8.0 - cx), cap_pt, th.text_muted, .Regular)
	cy += 18.0 + 6.0

	if has_title {
		draw_text_ellipsized(dl, title, cx, Rect{cx, cy, body_w, 22.0}, body_w, 15.5, th.text, .Medium)
		cy += 22.0 + 8.0
	}

	// Body: rendered markdown, clipped cleanly when folded.
	body_r := Rect{cx, cy, body_w, vis_body_h}
	old_clip := clip_push(dl, body_r)
	_ = words_layout_or_draw_metal(dl, plan_body, false, body_r.x, body_r.y, body_w, sm, th, false, "Copy", "Copied", mx, my, blocked)
	dl.clip = old_clip
	cy += vis_body_h

	if foldable {
		tog_lbl := expanded ? "Show less" : "Show full plan"
		tw := measure_text(tog_lbl, 12.5, .Regular)
		tog_r := Rect{r.x + rin, cy + 6.0, tw + 40.0, 28.0}
		if focused do g_ae_ui.plan_toggle_r = rect_intersect(tog_r, vp)
		thov := !blocked && rect_contains(tog_r, mx, my)
		if thov do draw_rect(dl, tog_r, th.hover_fill, tog_r.h * 0.5)
		tcol := thov ? th.text : th.text_secondary
		draw_text_centered_y(dl, tog_lbl, tog_r.x + 12.0, tog_r, 12.5, tcol, .Regular)
		draw_ui_icon(dl, expanded ? .Chevron_Up : .Chevron_Down, tog_r.x + 12.0 + tw + 12.0, tog_r.y + tog_r.h * 0.5, 10.0, tcol)
		cy += fold_h
	}

	if plan_live do return total_h + 12.0

	// Footer: the one action, a pill where the question cards put Submit.
	appr_lbl := "Approve and implement"
	ap_w := max(82.0, measure_text(appr_lbl, 12.5, .Regular) + 28.0)
	ap_r := Rect{r.x + r.w - rin - ap_w, cy + 10.0, ap_w, 30.0}
	if focused do g_ae_ui.plan_approve_r = rect_intersect(ap_r, vp)
	ap_hov := !blocked && rect_contains(ap_r, mx, my)
	draw_ff_button(dl, ap_r, appr_lbl, .Primary, th, .Compact, ap_hov, false, false)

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
