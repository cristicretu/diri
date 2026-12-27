package diri

// Per-message hover actions.
//
// User prompt, under the bubble:  [time] [Revert] [Edit] [Retry] [Fork] [Copy]
// Assistant reply, on its header: [Copy] [Retry] [Fork] [Reply] [Read aloud] [time]
// Rows fade in (150 ms) only on the hovered message and overlay existing whitespace, so nothing
// shifts. The same actions are in the message's right-click menu. A text selection inside the
// transcript gets a small Quote / Copy / Note / Read aloud bar.
//
// History-changing actions go to the daemon as `branch_thread` (thread_branch.odin). Edit happens
// in the composer: the prompt is loaded there with an "Editing" banner; sending rewinds the thread
// to before that prompt and runs the edited text. Revert also restores the work tree from the
// per-turn git checkpoint and is offered only when the thread's folder is a git work tree.

import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

MSG_ACT_REVEAL :: f32(0.15)
MSG_ACT_BTN    :: f32(24.0)
MSG_ACT_ICON   :: f32(13.0)

Msg_Action :: enum u8 {
	None,
	Copy,
	Edit,
	Retry,
	Fork,
	Revert,
	Reply,
	Side_Ask, // side_chat.odin
	Read_Aloud,
	Edit_Cancel,
	Sel_Quote,
	Sel_Copy,
	Sel_Note, // message_note.odin
	Sel_Read,
	Time, // timestamp: tooltip only
}

Msg_Act_Hit :: struct {
	r:   Rect,
	act: Msg_Action,
	mi:  int,
}

Msg_Row_Rect :: struct {
	r:         Rect,
	mi:        int,
	from_user: bool,
}

Msg_Actions :: struct {
	hits:         [32]Msg_Act_Hit,
	hit_count:    int,
	rows:         [64]Msg_Row_Rect, // on-screen message blocks this frame (right-click target)
	row_count:    int,
	hov_mi:       int,
	hov_seen:     bool, // some message was hovered during the last draw
	fresh:        bool, // hits/rows were rebuilt by the last frame's transcript draw
	alpha:        f32,
	copied_mi:    int,
	copied_t:     f32,
	confirm_mi:   int,  // Revert asks once: second click within 3 s confirms
	confirm_t:    f32,
	// Composer-based edit of a user prompt
	edit_mi:          int,
	edit_tid:         [64]u8,
	edit_tid_len:     int,
	edit_draft:       Thread_Draft, // what the composer held before Edit; it comes back after (thread_drafts.odin)
	edit_x_r:         Rect,
	// Fork: select the new thread once the daemon broadcasts it, then prefill the composer
	pend_tid:     [64]u8,
	pend_tid_len: int,
	pend_text:    string, // heap
	pend_atts:    [dynamic]string, // heap: the prompt's attachments
	pend_t:       f32,
	// Revert availability (git work tree), cached per thread
	git_tid:      [64]u8,
	git_tid_len:  int,
	git_ok:       bool,
	date_buf:     [192]u8, // the time's tooltip: full date, and the model for a reply
}

g_msg_act := Msg_Actions{hov_mi = -1, copied_mi = -1, confirm_mi = -1, edit_mi = -1}

// ── Time labels (pure) ───────────────────────────────────────────────────────

Msg_Local_Time :: struct {
	year, mon, mday, wday, yday, hour, minute: int,
}

msg_local_time :: proc(unix: i64) -> (Msg_Local_Time, bool) {
	tt := libc.time_t(unix)
	p := libc.localtime(&tt)
	if p == nil do return {}, false
	return {int(p.tm_year) + 1900, int(p.tm_mon), int(p.tm_mday), int(p.tm_wday), int(p.tm_yday), int(p.tm_hour), int(p.tm_min)}, true
}

@(private = "file")
MONTHS := [12]string{"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"}
@(private = "file")
WEEKDAYS := [7]string{"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}

@(private = "file")
clock_12 :: proc(h, m: int, buf: []u8) -> string {
	hh := h % 12
	if hh == 0 do hh = 12
	return fmt.bprintf(buf, "%d:%02d %s", hh, m, h < 12 ? "AM" : "PM")
}

// "9:14 AM" today, "Dec 3, 9:14 AM" this year, "Dec 3, 2025" before.
msg_time_short :: proc(t, now: Msg_Local_Time, buf: []u8) -> string {
	cb: [16]u8
	c := clock_12(t.hour, t.minute, cb[:])
	if t.year == now.year && t.yday == now.yday do return fmt.bprintf(buf, "%s", c)
	mon := MONTHS[clamp(t.mon, 0, 11)][:3]
	if t.year == now.year do return fmt.bprintf(buf, "%s %d, %s", mon, t.mday, c)
	return fmt.bprintf(buf, "%s %d, %d", mon, t.mday, t.year)
}

// "Tuesday, December 3, 2026 at 9:14 AM"
msg_time_full :: proc(t: Msg_Local_Time, buf: []u8) -> string {
	cb: [16]u8
	return fmt.bprintf(buf, "%s, %s %d, %d at %s", WEEKDAYS[clamp(t.wday, 0, 6)], MONTHS[clamp(t.mon, 0, 11)], t.mday, t.year, clock_12(t.hour, t.minute, cb[:]))
}

// User prompts carry no timestamp of their own; the reply that follows starts the same second.
msg_timestamp :: proc(msgs: []Store_Message, mi: int) -> i64 {
	if mi < 0 || mi >= len(msgs) do return 0
	if !msgs[mi].from_user do return msgs[mi].started_at
	if mi + 1 < len(msgs) && !msgs[mi + 1].from_user do return msgs[mi + 1].started_at
	return 0
}

// Which actions a message offers right now.
msg_actions_for :: proc(m: ^Store_Message, mi, count: int, running, streaming_this, git_ok: bool, out: ^[8]Msg_Action, has_text_override := false, side_ok := false) -> int {
	n := 0
	add :: proc(out: ^[8]Msg_Action, n: ^int, a: Msg_Action) {
		out[n^] = a
		n^ += 1
	}
	has_text := m.from_user ? len(strings.trim_space(m.text)) > 0 : (has_text_override || len(reply_visible_text(m)) > 0)
	if m.from_user {
		if !running && git_ok do add(out, &n, .Revert)
		if !running do add(out, &n, .Edit)
		if !running do add(out, &n, .Retry)
		if !running do add(out, &n, .Fork)
		if !has_text {
			for path in m.attachments do if att_is_image_path(path) { has_text = true; break }
		}
		if has_text do add(out, &n, .Copy)
	} else {
		if has_text do add(out, &n, .Copy)
		if !running do add(out, &n, .Retry)
		if !running && !streaming_this do add(out, &n, .Fork)
		if has_text && !streaming_this do add(out, &n, .Reply)
		if has_text && !streaming_this && side_ok do add(out, &n, .Side_Ask)
		if has_text && !streaming_this do add(out, &n, .Read_Aloud)
	}
	return n
}

msg_action_label :: proc(a: Msg_Action, reading := false, confirming := false) -> string {
	switch a {
	case .None, .Time: return ""
	case .Copy: return "Copy"
	case .Edit: return "Edit"
	case .Retry: return "Retry"
	case .Fork: return "Fork from here"
	case .Revert: return confirming ? "Click again to revert files and conversation" : "Revert to before this message"
	case .Reply: return "Reply"
	case .Side_Ask: return "Ask in side chat"
	case .Read_Aloud: return reading ? "Stop reading" : "Read aloud"
	case .Edit_Cancel: return "Cancel edit (Esc)"
	case .Sel_Quote: return "Quote (Q)"
	case .Sel_Copy: return "Copy (C)"
	case .Sel_Note: return "Make a note"
	case .Sel_Read: return "Read aloud"
	}
	return ""
}

@(private = "file")
msg_action_icon :: proc(a: Msg_Action) -> UI_Icon {
	#partial switch a {
	case .Copy, .Sel_Copy: return .Copy_01
	case .Edit: return .Edit_03
	case .Retry: return .Refresh_Cw_01
	case .Fork: return .Git_Branch_02
	case .Revert: return .Undo_2
	case .Reply, .Sel_Quote: return .Text_Quote
	case .Side_Ask: return .Message_Chat_Circle
	case .Sel_Note: return .File_06
	case .Read_Aloud, .Sel_Read: return .Volume_Max
	}
	return .X_Close
}

// ── Frame lifecycle ──────────────────────────────────────────────────────────

msg_actions_begin :: proc() {
	g_msg_act.hit_count = 0
	g_msg_act.row_count = 0
	g_msg_act.hov_seen = false
	g_msg_act.fresh = true
}

// Nothing it drew can be clicked any more (drawn_hits.odin). What is hovered fades by itself.
msg_actions_forget :: proc() {
	g_msg_act.hit_count = 0
	g_msg_act.row_count = 0
	g_msg_act.edit_x_r = {}
}

msg_actions_tick :: proc(app: ^App_State, dt: f32) -> (animating: bool) {
	a := &g_msg_act
	if !a.fresh {
		// The transcript wasn't drawn last frame (terminal, note, home...): no stale targets.
		a.hit_count = 0
		a.row_count = 0
		a.hov_seen = false
	}
	a.fresh = false
	if !a.hov_seen {
		a.hov_mi = -1
		a.alpha = 0
	} else if a.alpha < 1 {
		a.alpha = min(1, a.alpha + dt / MSG_ACT_REVEAL)
		animating = true
	}
	if a.copied_t > 0 {
		a.copied_t = max(0, a.copied_t - dt)
		if a.copied_t == 0 do a.copied_mi = -1
		animating = true
	}
	if a.confirm_t > 0 {
		a.confirm_t = max(0, a.confirm_t - dt)
		if a.confirm_t == 0 do a.confirm_mi = -1
		animating = true
	}
	tid := app_active_thread_id(app)
	// Leaving the thread abandons an in-progress edit (draft comes back).
	if a.edit_mi >= 0 && tid != string(a.edit_tid[:a.edit_tid_len]) do msg_edit_cancel(app)
	// Fork: jump to the new thread as soon as it exists.
	if a.pend_tid_len > 0 {
		a.pend_t += dt
		want := string(a.pend_tid[:a.pend_tid_len])
		for ai in 0 ..< app.agent_count {
			if agent_id(&app.agents[ai]) == want {
				select_agent(app, ai)
				if len(a.pend_text) > 0 {
					composer_load_prompt(app, a.pend_text, a.pend_atts[:])
					composer_quotes_absorb(app)
				}
				app.beh.focused_id = ID_COMPOSER_INPUT
				a.pend_tid_len = 0
				break
			}
		}
		if a.pend_t > 5 do a.pend_tid_len = 0
		animating = true
	}
	// Revert needs a git work tree: checked once per thread (one stat), never per frame.
	if tid != string(a.git_tid[:a.git_tid_len]) {
		n := min(len(tid), len(a.git_tid))
		copy(a.git_tid[:n], tid[:n])
		a.git_tid_len = n
		a.git_ok = false
		if st := app_active_store_thread(app); st != nil {
			cwd := msg_thread_cwd(app, st)
			a.git_ok = len(cwd) > 0 && os.exists(fmt.tprintf("%s/.git", cwd))
		}
	}
	return
}

msg_thread_cwd :: proc(app: ^App_State, st: ^Store_Thread) -> string {
	if len(st.cwd) > 0 do return st.cwd
	gs := &app.client.state.groups
	if st.group_idx >= 0 && st.group_idx < len(gs) do return gs[st.group_idx].path
	return ""
}

// ── Drawing ──────────────────────────────────────────────────────────────────

@(private = "file")
fade :: proc(c: Color, a: f32) -> Color {
	return Color{c[0], c[1], c[2], c[3] * a}
}

@(private = "file")
push_hit :: proc(r: Rect, act: Msg_Action, mi: int) {
	a := &g_msg_act
	if a.hit_count < len(a.hits) {
		a.hits[a.hit_count] = {r, act, mi}
		a.hit_count += 1
	}
}

@(private = "file")
draw_act_btn :: proc(dl: ^Draw_List, r: Rect, act: Msg_Action, mi: int, alpha: f32, th: ^Theme, mx, my: f32, blocked: bool, tid: string) {
	a := &g_msg_act
	hov := !blocked && rect_contains(r, mx, my)
	reading := act == .Read_Aloud && cvoice_reading(tid, mi)
	if reading {
		if !skin_draw_button(dl, r, 6.0, th, .Primary, hov, true, -1.0) {
			if !hov do draw_rect(dl, r, fade(th.hover_fill, alpha), 7.0)
			else do draw_rect(dl, r, fade(th.hover_fill, alpha), 7.0)
		}
	} else if hov {
		if skin_on_panel(th) || !skin_draw_button(dl, r, 6.0, th, .Toolbar_Icon, true, false, -1.0) { // a paler button would take the white icon's ground
			draw_rect(dl, r, fade(th.hover_fill, alpha), 7.0)
		}
	}
	col := fade(hov ? th.text : th.text_muted, alpha)
	cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
	switch {
	case act == .Copy && a.copied_mi == mi:
		draw_ui_icon(dl, .Check, cx, cy, MSG_ACT_ICON, fade(th.text, alpha))
	case reading:
		sq_col := theme_skin(th).button_style != .Flat ? skin_primary_btn_fg(th) : th.text
		draw_rect(dl, Rect{cx - 4, cy - 4, 8, 8}, fade(sq_col, alpha), theme_skin(th).button_style == .Classic_3D_Bevel ? 0 : 1.5)
	case act == .Revert && a.confirm_mi == mi:
		draw_ui_icon(dl, .Undo_2, cx, cy, MSG_ACT_ICON, fade(Color{0.93, 0.27, 0.27, 1}, alpha))
	case:
		draw_ui_icon(dl, msg_action_icon(act), cx, cy, MSG_ACT_ICON, col)
	}
	push_hit(r, act, mi)
}

// Whether the row should show: hovered, or holding feedback (✓ copied, speaking, confirm).
@(private = "file")
row_alpha :: proc(mi: int, block: Rect, row: Rect, tid: string, mx, my: f32, blocked: bool) -> f32 {
	a := &g_msg_act
	hovered := !blocked && (rect_contains(block, mx, my) || rect_contains(row, mx, my))
	if hovered {
		if a.hov_mi != mi {
			a.hov_mi = mi
			a.alpha = 0
		}
		a.hov_seen = true
	}
	sticky := a.copied_mi == mi || a.confirm_mi == mi || cvoice_reading(tid, mi)
	if sticky do return 1
	if hovered do return a.alpha
	return 0
}

@(private = "file")
draw_time :: proc(dl: ^Draw_List, ts: i64, right_x, y, h: f32, alpha: f32, th: ^Theme, mi: int) -> f32 {
	if ts <= 0 do return right_x
	t, ok := msg_local_time(ts)
	now, ok2 := msg_local_time(diri_now_unix())
	if !ok || !ok2 do return right_x
	b: [32]u8
	lbl := msg_time_short(t, now, b[:])
	w := measure_text(lbl, 11.0, .Regular)
	r := Rect{right_x - w, y, w, h}
	draw_text_centered_y(dl, lbl, r.x, r, 11.0, fade(th.text_muted, alpha), .Regular)
	push_hit(r, .Time, mi)
	return r.x
}

// Under a user bubble, right-aligned.
msg_actions_user_row :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, mi: int, bubble: Rect, th: ^Theme, mx, my: f32, blocked: bool) {
	a := &g_msg_act
	m := &live.messages[mi]
	if a.row_count < len(a.rows) {
		a.rows[a.row_count] = {Rect{bubble.x, bubble.y, bubble.w, bubble.h + 16}, mi, true}
		a.row_count += 1
	}
	if a.edit_mi == mi && string(a.edit_tid[:a.edit_tid_len]) == live.id {
		sp := theme_skin(th)
		edit_r := sp.id != .Default ? min(8.0, sp.card_radius) : f32(18.0)
		draw_rect(dl, rect_inset(bubble, -2.0), Color{0, 0, 0, 0}, edit_r, th.focus_ring, 1.5)
	}
	p_th := blades_panel_theme(th) // skin_blades.odin
	th := &p_th
	acts: [8]Msg_Action
	n := msg_actions_for(m, mi, len(live.messages), thread_working(live), false, a.git_ok, &acts)
	row := Rect{bubble.x + bubble.w - 260, bubble.y + bubble.h + 2, 260, MSG_ACT_BTN}
	alpha := row_alpha(mi, Rect{bubble.x, bubble.y, bubble.w, bubble.h + 16}, row, live.id, mx, my, blocked)
	if alpha <= 0.01 do return
	x := bubble.x + bubble.w
	for i := n - 1; i >= 0; i -= 1 {
		x -= MSG_ACT_BTN
		draw_act_btn(dl, Rect{x, row.y, MSG_ACT_BTN, MSG_ACT_BTN}, acts[i], mi, alpha, th, mx, my, blocked, live.id)
		x -= 2
	}
	_ = draw_time(dl, msg_timestamp(live.messages[:], mi), x - 6, row.y, MSG_ACT_BTN, alpha, th, mi)
}

// Register a right-click hit box without drawing a hover action row (used for continuation
// replies in a multi-message same-author run so right-clicking anywhere targets the run).
msg_actions_register_row :: proc(r: Rect, mi: int, from_user: bool) {
	a := &g_msg_act
	if a.row_count < len(a.rows) {
		a.rows[a.row_count] = {r, mi, from_user}
		a.row_count += 1
	}
}

// Under a settled reply, left-aligned in its reserved row: Copy and the time. The rest (Retry, Fork,
// Reply, Read aloud) is in the right-click menu, and the model is in the time's tooltip.
msg_actions_assistant_row :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, mi: int, block: Rect, row_y: f32, col_x, col_w: f32, vp: Rect, th: ^Theme, mx, my: f32, blocked: bool) {
	a := &g_msg_act
	m := &live.messages[mi]
	msg_actions_register_row(block, mi, false)
	grp_live := group_live_idx(live)
	streaming := (live.running && mi == grp_live) || m.mention.pending
	if streaming || mi == len(live.messages) - 1 && chat_notice_headed(live) do return // chat_notice.odin: a line stands there; the logo's tip has the time
	p_th := blades_panel_theme(th) // skin_blades.odin
	th := &p_th
	acts: [8]Msg_Action
	has_text := reply_run_has_text(live.messages[:], mi, live.id, live.model_id, grp_live)
	n := msg_actions_for(m, mi, len(live.messages), thread_working(live), streaming, a.git_ok, &acts, has_text)
	row := Rect{col_x - 6, row_y, col_w * 0.6, MSG_ACT_BTN}
	alpha := row_alpha(mi, block, row, live.id, mx, my, blocked)
	if alpha <= 0.01 do return
	x := col_x - (MSG_ACT_BTN - MSG_ACT_ICON) * 0.5 // the icon, not its button, lines up with the text
	for i in 0 ..< n {
		// While it is being read aloud, its stop button stays in the row.
		if acts[i] != .Copy && !(acts[i] == .Read_Aloud && cvoice_reading(live.id, mi)) do continue
		draw_act_btn(dl, Rect{x, row_y, MSG_ACT_BTN, MSG_ACT_BTN}, acts[i], mi, alpha, th, mx, my, blocked, live.id)
		x += MSG_ACT_BTN
	}
	x = max(x + 1, col_x)
	ts := msg_timestamp(live.messages[:], mi)
	if ts <= 0 do return
	t, ok := msg_local_time(ts)
	now, ok2 := msg_local_time(diri_now_unix())
	if !ok || !ok2 do return
	b: [32]u8
	tl := msg_time_short(t, now, b[:])
	tw := measure_text(tl, 11.0, .Regular)
	r := Rect{x, row_y, tw, MSG_ACT_BTN}
	draw_text_centered_y(dl, tl, x, r, 11.0, fade(th.text_muted, alpha), .Regular)
	push_hit(r, .Time, mi)
	_ = vp
}

@(private = "file")
msg_sel_btn_label :: proc(a: Msg_Action) -> string {
	#partial switch a {
	case .Sel_Quote: return "Quote"
	case .Sel_Copy:  return "Copy"
	case .Sel_Note:  return "Note"
	case .Sel_Read:  return "Read"
	}
	return ""
}

// Quote / Copy / Note / Read bar above a transcript text selection.
msg_actions_selection_bar :: proc(dl: ^Draw_List, app: ^App_State, vp: Rect, th: ^Theme, mx, my: f32, blocked: bool) {
	sel := &app.words_sel
	if blocked || sel.dragging do return
	x0, y0, _, _, ok := words_selection_bounds(sel)
	if !ok do return
	sy := y0 - scroll_shown(chat_active_scroll(app))

	acts := [4]Msg_Action{.Sel_Quote, .Sel_Copy, .Sel_Note, .Sel_Read}
	pad_x: f32 = 3.0
	btn_h: f32 = 26.0
	bh: f32 = btn_h + pad_x * 2.0 // 32pt capsule
	rad: f32 = bh * 0.5
	btn_rad: f32 = btn_h * 0.5
	icon_sz: f32 = 13.0
	font_sz: f32 = 12.0
	gap: f32 = 2.0

	btn_ws: [len(acts)]f32
	bw: f32 = pad_x * 2.0
	for act, i in acts {
		lbl := msg_sel_btn_label(act)
		tw := measure_text(lbl, font_sz, .Medium)
		btn_ws[i] = 10.0 + icon_sz + 5.0 + tw + 11.0
		bw += btn_ws[i]
		if i + 1 < len(acts) do bw += gap
	}
	bx := clamp(x0 - 6, vp.x + 4, vp.x + vp.w - bw - 4)
	by := sy - bh - 14
	if by < vp.y + 4 do by = sy + 26 // no room above: below the first line
	if by > vp.y + vp.h - bh || by < vp.y do return
	bar := Rect{bx, by, bw, bh}

	sb_glass := glass_enabled() && !glass_workspace_covered()
	sb_tok: Glass_Token
	if sb_glass {
		// Calibrated smoked/frosted tint keeps Liquid Glass edge refraction while ensuring high
		// contrast over bold chat text and blue selection highlights underneath.
		tint := th.dark ? Color{0.07, 0.075, 0.09, 0.62} : Color{0.97, 0.975, 0.99, 0.72}
		sb_tok = glass_surface_begin(dl, GLASS_ID_SELECTION_BAR, bar, rad, tint = tint, interactive = true)
		// Subtle contrast veil + crisp hairline rim for legibility over dense text.
		scrim := th.dark ? Color{0.06, 0.065, 0.08, 0.36} : Color{1.0, 1.0, 1.0, 0.34}
		rim := th.dark ? Color{1.0, 1.0, 1.0, 0.14} : Color{0.0, 0.0, 0.0, 0.10}
		draw_rect(dl, bar, scrim, rad, rim, 1.0)
	} else {
		draw_surface(dl, bar, 4, rad, th, 2)
	}

	// Precompute hover index so adjacent dividers fade out cleanly around the active pill.
	hov_idx := -1
	bx_cur := bar.x + pad_x
	btn_rs: [len(acts)]Rect
	for i in 0 ..< len(acts) {
		btn_rs[i] = Rect{bx_cur, bar.y + pad_x, btn_ws[i], btn_h}
		if !blocked && rect_contains(btn_rs[i], mx, my) do hov_idx = i
		bx_cur += btn_ws[i] + gap
	}

	hov_fill := sb_glass ? (th.dark ? Color{1, 1, 1, 0.15} : Color{0, 0, 0, 0.08}) : th.hover_fill
	div_col := sb_glass ? (th.dark ? Color{1, 1, 1, 0.12} : Color{0, 0, 0, 0.10}) : fade(th.border_strong, 0.55)

	for act, i in acts {
		r := btn_rs[i]
		hov := (hov_idx == i)
		if hov {
			if !skin_draw_menu_row(dl, r, th, true, btn_rad) {
				draw_rect(dl, r, hov_fill, btn_rad)
			}
		}
		icon_col := hov ? skin_selection_fg(th, true, th.text) : fade(th.text, 0.80)
		text_col := hov ? skin_selection_fg(th, true, th.text) : fade(th.text, 0.92)
		icx := r.x + 10.0 + icon_sz * 0.5
		icy := r.y + r.h * 0.5
		draw_ui_icon(dl, msg_action_icon(act), icx, icy, icon_sz, icon_col)
		draw_text_centered_y(dl, msg_sel_btn_label(act), r.x + 10.0 + icon_sz + 5.0, r, font_sz, text_col, .Medium)
		push_hit(r, act, -1)

		if i + 1 < len(acts) && hov_idx != i && hov_idx != i + 1 {
			dx := r.x + r.w + gap * 0.5
			draw_rect(dl, Rect{dx, bar.y + 9.0, 1.0, bh - 18.0}, div_col, 0.5)
		}
	}

	if sb_glass do glass_surface_end(dl, sb_tok)
	push_hit(bar, .None, -1) // swallow clicks on the bar's padding
}

// Keys while the selection bar is up: Q quotes, C copies, Esc clears the selection. Any other
// typed text goes to the composer and drops the selection, so a later c or q is just text. Note has no
// key: an answer can begin with an n ("no", "now"), and it opens a pane.
msg_sel_bar_key :: proc(app: ^App_State, ev: Event) -> bool {
	sel := &app.words_sel
	if sel.dragging || app.beh.overlay_count > 0 do return false
	if _, _, _, _, ok := words_selection_bounds(sel); !ok do return false
	#partial switch ev.kind {
	case .Key_Down:
		if ev.key != .Escape || ev.mods != 0 do return false
		app.words_sel = {}
		return true
	case .Text:
		if (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) != 0 do return false
		if ev.text_len == 1 {
			switch ev.text[0] {
			case 'q', 'Q':
				msg_actions_run(app, .Sel_Quote, -1)
				return true
			case 'c', 'C':
				msg_actions_run(app, .Sel_Copy, -1)
				return true
			}
		}
		app.words_sel = {}
	}
	return false
}

// Room the notice below takes over the composer. It stands where the waiting line does, in its stead.
msg_edit_pad :: proc(live: ^Store_Thread) -> f32 {
	a := &g_msg_act
	if a.edit_mi < 0 || live == nil || live.id != string(a.edit_tid[:a.edit_tid_len]) do return 0
	return CHAT_NOTICE_H + CHAT_NOTICE_GAP
}

// "Editing · sending rewinds to this message" and Cancel, over the composer (chat_notice.odin).
// `bottom` is where the composer's stack starts.
msg_edit_draw_notice :: proc(dl: ^Draw_List, comp_r: Rect, bottom: f32, th: ^Theme, mx, my: f32, blocked: bool) {
	r := chat_notice_card_r(comp_r, bottom)
	ff_ask_draw_surface(dl, r, th)
	lbl := msg_edit_waits(&g_app) ? "Editing · you can send this when the reply finishes" : "Editing · sending rewinds to this message"
	bw := chat_notice_btn_w("Cancel")
	xr := Rect{r.x + r.w - CHAT_NOTICE_EDGE - bw, r.y + CHAT_NOTICE_EDGE, bw, CHAT_NOTICE_BTN_H}
	draw_text_ellipsized(dl, lbl, r.x + FAM_INSET, r, max(10, xr.x - CHAT_NOTICE_TEXT_GAP - r.x - FAM_INSET), chat_notice_pt(.Default), th.text, .Regular)
	chat_notice_btn(dl, xr, "Cancel", false, th, !blocked && rect_contains(xr, mx, my))
	g_msg_act.edit_x_r = xr
}

msg_actions_tooltip :: proc(app: ^App_State, mx, my: f32, blocked: bool) {
	a := &g_msg_act
	if blocked do return
	if a.edit_x_r.w > 0 && rect_contains(a.edit_x_r, mx, my) {
		tip_hov(true, a.edit_x_r, msg_action_label(.Edit_Cancel))
		return
	}
	tid := app_active_thread_id(app)
	for i in 0 ..< a.hit_count {
		h := a.hits[i]
		if h.act == .None || !rect_contains(h.r, mx, my) do continue
		// Selection bar buttons already show explicit text labels ("Quote", "Copy", "Note", "Read"),
		// so skip floating a tooltip over the selected text right below the bar.
		if h.act == .Sel_Quote || h.act == .Sel_Copy || h.act == .Sel_Note || h.act == .Sel_Read do return
		lbl := msg_action_label(h.act, cvoice_reading(tid, h.mi), a.confirm_mi == h.mi)
		if h.act == .Time {
			st := app_active_store_thread(app)
			if st == nil do return
			t, ok := msg_local_time(msg_timestamp(st.messages[:], h.mi))
			if !ok do return
			lbl = msg_time_full(t, a.date_buf[:])
			if m := &st.messages[h.mi]; !m.from_user {
				model := model_spec_by_id(len(m.model_id) > 0 ? m.model_id : st.model_id).label
				db: [96]u8
				lbl = fmt.bprintf(a.date_buf[:], "%s · %s", model, msg_time_full(t, db[:]))
			}
		}
		tip_hov(true, h.r, lbl)
		return
	}
}

// ── Actions ──────────────────────────────────────────────────────────────────

// The sent prompt goes in the box as it was written, its attachments and quotes in place.
msg_edit_begin :: proc(app: ^App_State, tid: string, mi: int, text: string, atts: []string) {
	a := &g_msg_act
	if a.edit_mi < 0 do a.edit_draft = thread_draft_take(app)
	a.edit_mi = mi
	a.edit_tid_len = copy(a.edit_tid[:], tid)
	composer_paste_clear()
	composer_secrets_clear()
	composer_load_prompt(app, text, atts)
	composer_quotes_absorb(app)
	app.beh.focused_id = ID_COMPOSER_INPUT
}

msg_edit_cancel :: proc(app: ^App_State) {
	a := &g_msg_act
	if a.edit_mi < 0 do return
	a.edit_mi = -1
	thread_draft_put(app, &a.edit_draft)
}

msg_edit_escape :: proc(app: ^App_State) -> bool {
	if g_msg_act.edit_mi < 0 do return false
	msg_edit_cancel(app)
	return true
}

// The session started working after the edit began (a schedule, the phone, another agent): it can't
// rewind until that turn ends, so Send does nothing and the edit stays in the composer.
msg_edit_waits :: proc(app: ^App_State) -> bool {
	a := &g_msg_act
	if a.edit_mi < 0 do return false
	st := app_active_store_thread(app)
	return st != nil && st.id == string(a.edit_tid[:a.edit_tid_len]) && (thread_working(st) || st.elsewhere)
}

// submit_prompt hook: while editing, Send rewinds to before the prompt and runs the new text.
msg_edit_submit :: proc(app: ^App_State, prompt: string) -> bool {
	a := &g_msg_act
	if a.edit_mi < 0 do return false
	st := app_active_store_thread(app)
	if st == nil || st.id != string(a.edit_tid[:a.edit_tid_len]) || thread_working(st) {
		msg_edit_cancel(app)
		return false
	}
	_ = daemon_client_branch_thread(&app.client, st.id, .Rewind, a.edit_mi, prompt, "", model_current(app).id, app.composer_attachments[:])
	a.edit_mi = -1
	thread_draft_put(app, &a.edit_draft)
	return true
}

msg_actions_run :: proc(app: ^App_State, act: Msg_Action, mi: int) {
	a := &g_msg_act
	st := app_active_store_thread(app)
	if act == .Sel_Quote || act == .Sel_Copy || act == .Sel_Note || act == .Sel_Read {
		txt := chat_selected_words(app) // words_keep.odin
		if len(txt) == 0 do return
		switch act {
		case .Sel_Quote:
			who := ""
			if st != nil do who = model_spec_by_id(st.model_id).label
			_ = composer_quote_add(txt, who, true, app = app) // composer_quotes.odin
			app.beh.focused_id = ID_COMPOSER_INPUT
		case .Sel_Copy:
			_ = chat_copy_selection(app) // copy_sheen.odin
		case .Sel_Note:
			if !msg_note_create(app) {
				app_notice(.Note_Not_Saved)
				return // still selected, to try again
			}
		case .Sel_Read:
			spoken := voice_strip_markdown_for_tts(txt, context.temp_allocator)
			voice_speak(&app.voice, spoken)
		case .None, .Copy, .Edit, .Retry, .Fork, .Revert, .Reply, .Side_Ask, .Read_Aloud, .Edit_Cancel, .Time:
		}
		app.words_sel = {}
		return
	}
	if act == .Edit_Cancel {
		msg_edit_cancel(app)
		return
	}
	if st == nil || mi < 0 || mi >= len(st.messages) do return
	m := &st.messages[mi]
	switch act {
	case .None, .Time, .Edit_Cancel, .Sel_Quote, .Sel_Copy, .Sel_Note, .Sel_Read:
	case .Copy:
		if m.from_user {
			inline_copy_message(m)
		} else {
			clip_set_markdown(reply_run_text(st.messages[:], mi, st.id, st.model_id, group_live_idx(st)))
		}
		a.copied_mi = mi
		a.copied_t = 1.4
	case .Edit:
		if !thread_working(st) do msg_edit_begin(app, st.id, mi, prompt_strip_side(m.text), m.attachments[:])
	case .Retry:
		if thread_working(st) do return
		pi := branch_prompt_index(st.messages[:], mi)
		if pi < 0 do return
		p := &st.messages[pi]
		_ = daemon_client_branch_thread(&app.client, st.id, .Rewind, pi, p.text, "", model_current(app).id, p.attachments[:])
	case .Fork:
		if thread_working(st) do return
		// A prompt forks to just before itself (the prompt waits in the composer);
		// a reply forks with everything up to and including it.
		keep := m.from_user ? mi : mi + 1
		new_id := fmt.tprintf("t-%d-f%d", diri_now_unix(), mi)
		_ = daemon_client_branch_thread(&app.client, st.id, .Fork, keep, "", new_id)
		n := min(len(new_id), len(a.pend_tid))
		copy(a.pend_tid[:n], new_id[:n])
		a.pend_tid_len = n
		a.pend_t = 0
		delete(a.pend_text)
		a.pend_text = m.from_user ? strings.clone(prompt_strip_side(m.text)) : ""
		for p in a.pend_atts do delete(p)
		clear(&a.pend_atts)
		if m.from_user do for p in m.attachments do append(&a.pend_atts, strings.clone(p))
	case .Revert:
		if thread_working(st) || !a.git_ok do return
		if a.confirm_mi != mi {
			a.confirm_mi = mi
			a.confirm_t = 3.0
			return
		}
		a.confirm_mi = -1
		a.confirm_t = 0
		if !daemon_client_branch_thread(&app.client, st.id, .Rewind, mi, restore_files = true) do return
		// The message goes back in the box, to be sent again another way. A draft there is stashed.
		msg_edit_cancel(app)
		if cgo_away(app) do cgo_go(app, {}) // composer_go.odin
		_ = prompt_stash_save(app)
		composer_load_prompt(app, prompt_strip_side(m.text), m.attachments[:])
		composer_quotes_absorb(app)
		app.beh.focused_id = ID_COMPOSER_INPUT
	case .Reply:
		txt := reply_run_text(st.messages[:], mi, st.id, st.model_id, group_live_idx(st))
		reply_mid := len(m.model_id) > 0 ? m.model_id : st.model_id
		reply_spec := model_spec_by_id(reply_mid)
		_ = composer_quote_add(txt, reply_spec.label, false, app = app) // composer_quotes.odin
		// In a group chat, replying to a tagged agent auto-addresses that agent so Enter reaches them
		// directly (like iMessage reply), unless the composer already tags them.
		if group_is_block(m) && reply_mid != st.model_id {
			cur := field_str(&app.composer_field)
			existing := mention_extract_targets(cur, context.temp_allocator)
			already := false
			for e in existing do if e.id == reply_spec.id { already = true; break }
			if !already {
				handle := mention_canonical_handle(reply_spec, context.temp_allocator)
				prefixed := len(cur) > 0 ? fmt.tprintf("%s %s", handle, cur) : fmt.tprintf("%s ", handle)
				field_clear(&app.composer_field)
				_ = field_append_text(&app.composer_field, prefixed, true)
			}
		}
		app.beh.focused_id = ID_COMPOSER_INPUT
	case .Side_Ask:
		txt := reply_run_text(st.messages[:], mi, st.id, st.model_id, group_live_idx(st))
		_ = side_chat_open(app, st.id, txt)
	case .Read_Aloud:
		txt := reply_run_text(st.messages[:], mi, st.id, st.model_id, group_live_idx(st))
		cvoice_toggle_read_aloud(app, st.id, mi, txt)
	}
}

// Mouse_Down hook (before the transcript's selection handling). True when consumed.
msg_actions_mouse_down :: proc(app: ^App_State, x, y: f32) -> bool {
	a := &g_msg_act
	if app.beh.overlay_count > 0 do return false
	if a.edit_x_r.w > 0 && rect_contains(a.edit_x_r, x, y) {
		msg_edit_cancel(app)
		return true
	}
	for i in 0 ..< a.hit_count {
		h := a.hits[i]
		if h.act == .Time || !rect_contains(h.r, x, y) do continue
		if h.act != .None do msg_actions_run(app, h.act, h.mi)
		return true
	}
	return false
}

// Right-click: message under the pointer (-1 if none, or if a text selection should get the
// native Copy menu instead).
msg_actions_row_at :: proc(app: ^App_State, x, y: f32) -> int {
	if _, _, _, _, has_sel := words_selection_bounds(&app.words_sel); has_sel do return -1
	a := &g_msg_act
	for i in 0 ..< a.row_count {
		if rect_contains(a.rows[i].r, x, y) do return a.rows[i].mi
	}
	return -1
}

// Context-menu entries for message `mi` (labels + the Msg_Action they run).
// Destructive Revert goes last, so the menu's default (first) item is always harmless.
msg_actions_ctx_entries :: proc(app: ^App_State, mi: int, out: ^[8]Msg_Action) -> int {
	st := app_active_store_thread(app)
	if st == nil || mi < 0 || mi >= len(st.messages) do return 0
	grp_live := group_live_idx(st)
	m := &st.messages[mi]
	streaming := (st.running && mi == grp_live) || m.mention.pending
	has_text := !m.from_user && reply_run_has_text(st.messages[:], mi, st.id, st.model_id, grp_live)
	n := msg_actions_for(m, mi, len(st.messages), thread_working(st), streaming, g_msg_act.git_ok, out, has_text, side_chat_available(st))
	if n > 1 && out[0] == .Revert {
		copy(out[0:n - 1], out[1:n])
		out[n - 1] = .Revert
	}
	return n
}

msg_actions_ctx_items :: proc(app: ^App_State, out: ^[CTX_MENU_MAX]Ctx_Menu_Item) -> int {
	acts: [8]Msg_Action
	mi := app.ctx_menu.target_idx
	n := min(msg_actions_ctx_entries(app, mi, &acts), 6)
	tid := app_active_thread_id(app)
	for i in 0 ..< n {
		lbl := msg_action_label(acts[i], cvoice_reading(tid, mi))
		if acts[i] == .Revert do lbl = "Revert to here"
		out[i] = Ctx_Menu_Item{Ctx_Action(int(Ctx_Action.Msg_Action_0) + i), lbl, acts[i] == .Revert, 0}
	}
	return n
}

msg_actions_ctx_run :: proc(app: ^App_State, act: Ctx_Action) {
	acts: [8]Msg_Action
	mi := app.ctx_menu.target_idx
	n := msg_actions_ctx_entries(app, mi, &acts)
	i := int(act) - int(Ctx_Action.Msg_Action_0)
	if i < 0 || i >= n do return
	if acts[i] == .Revert do g_msg_act.confirm_mi = mi // the menu item is the confirmation
	msg_actions_run(app, acts[i], mi)
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_msg_time_labels :: proc(t: ^testing.T) {
	b: [64]u8
	now := Msg_Local_Time{year = 2026, mon = 11, mday = 8, wday = 2, yday = 341, hour = 15, minute = 4}
	today := Msg_Local_Time{year = 2026, mon = 11, mday = 8, wday = 2, yday = 341, hour = 9, minute = 5}
	testing.expect_value(t, msg_time_short(today, now, b[:]), "9:05 AM")
	noon := today
	noon.hour = 12
	testing.expect_value(t, msg_time_short(noon, now, b[:]), "12:05 PM")
	earlier := Msg_Local_Time{year = 2026, mon = 11, mday = 3, wday = 4, yday = 336, hour = 0, minute = 30}
	testing.expect_value(t, msg_time_short(earlier, now, b[:]), "Dec 3, 12:30 AM")
	last_year := Msg_Local_Time{year = 2025, mon = 0, mday = 2, wday = 5, yday = 1, hour = 8, minute = 0}
	testing.expect_value(t, msg_time_short(last_year, now, b[:]), "Jan 2, 2025")
	testing.expect_value(t, msg_time_full(earlier, b[:]), "Thursday, December 3, 2026 at 12:30 AM")
}

@(test)
test_msg_actions_availability :: proc(t: ^testing.T) {
	u := Store_Message{from_user = true, text = "fix it"}
	r := Store_Message{from_user = false, text = "Done."}
	out: [8]Msg_Action
	n := msg_actions_for(&u, 0, 2, false, false, true, &out)
	testing.expect_value(t, n, 5)
	testing.expect_value(t, out[0], Msg_Action.Revert)
	testing.expect_value(t, out[4], Msg_Action.Copy)
	// No git work tree: no Revert; running thread: history stays untouchable.
	testing.expect_value(t, msg_actions_for(&u, 0, 2, false, false, false, &out), 4)
	testing.expect_value(t, msg_actions_for(&u, 0, 2, true, false, true, &out), 1)
	n = msg_actions_for(&r, 1, 2, false, false, true, &out)
	testing.expect_value(t, n, 5)
	testing.expect_value(t, out[4], Msg_Action.Read_Aloud)
	// A Claude session also takes questions on the side, about a finished reply and while it works.
	testing.expect_value(t, msg_actions_for(&r, 1, 2, false, false, true, &out, false, true), 6) // all the menu has room for
	testing.expect_value(t, out[4], Msg_Action.Side_Ask)
	testing.expect_value(t, msg_actions_for(&r, 1, 4, true, false, true, &out, false, true), 4)
	testing.expect_value(t, msg_actions_for(&r, 1, 2, true, true, true, &out, false, true), 1)
	// Streaming reply: only Copy (text so far).
	n = msg_actions_for(&r, 1, 2, true, true, true, &out)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, out[0], Msg_Action.Copy)
	// Internal (Steered) marker is not copyable prose, unless an earlier reply in the run has text.
	st := Store_Message{from_user = false, text = STEERED_TEXT}
	testing.expect_value(t, msg_actions_for(&st, 1, 2, false, false, true, &out), 2) // Retry + Fork only
	testing.expect_value(t, msg_actions_for(&st, 1, 2, false, false, true, &out, true), 5)
}

@(test)
test_msg_quote_and_timestamp :: proc(t: ^testing.T) {
	msgs := []Store_Message{{from_user = true, text = "p"}, {from_user = false, text = "r", started_at = 1700}, {from_user = true, text = "p2"}}
	testing.expect_value(t, msg_timestamp(msgs, 0), i64(1700)) // prompt borrows its reply's start
	testing.expect_value(t, msg_timestamp(msgs, 1), i64(1700))
	testing.expect_value(t, msg_timestamp(msgs, 2), i64(0)) // unanswered prompt: unknown, not invented
}
