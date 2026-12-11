package diri

// App side of approvals.odin:
// - the approval card, docked above the composer under any open question (ask_ui.odin routes its
//   dock pad, drawing, clicks, keys and submit through here first). Enter allows once, Esc denies,
//   text sent from the composer denies with that text as the note. Several requests queue; the
//   card shows the oldest with "1 of 3".
// - the permission mode control beside the model picker, with its menu.
// - the "Always allowed" list on Settings > General.

import "core:fmt"
import "core:strings"

Perm_UI :: struct {
	// Approval card (last frame's rects)
	card_r:      Rect,
	allow_r:     Rect,
	always_r:    Rect,
	deny_r:      Rect,
	sent_buf:    [96]u8, // id of the request already answered, hidden until the state catches up
	sent_len:    int,
	// Mode control + menu
	ctrl_r:      Rect,
	menu_open:   bool,
	menu_r:      Rect,
	row_r:       [4]Rect,
	proj_r:      Rect,
	hl:          int,
	draft:       Perm_Mode, // home composer: mode for the next new chat
	// Settings list
	rule_x_r:    [64]Rect,
	rule_idx:    [64]int,
	rule_n:      int,
}

g_perm_ui: Perm_UI

@(rodata) PERM_MENU_MODES := [4]Perm_Mode{.Full, .Auto, .Ask, .Plan}

// ── Approval card ────────────────────────────────────────────────────────────

// The active chat's oldest waiting request, if the card should show.
approval_ui_pending :: proc(app: ^App_State) -> (^Store_Thread, ^Tool_Approval) {
	live := app_active_store_thread(app)
	if live == nil || len(live.tool_approvals) == 0 do return nil, nil
	a := &live.tool_approvals[0]
	if g_perm_ui.sent_len > 0 && a.id == string(g_perm_ui.sent_buf[:g_perm_ui.sent_len]) {
		if len(live.tool_approvals) < 2 do return nil, nil
		return live, &live.tool_approvals[1]
	}
	return live, a
}

approval_ui_decide :: proc(app: ^App_State, decision: string, note := "") {
	live, a := approval_ui_pending(app)
	if a == nil do return
	// Hidden only once the answer is on its way: offline, the card stays to be answered again.
	if !app.client.connected || !daemon_client_approval_decide(&app.client, live.id, a.id, decision, note) do return
	cua_ask_on_decide(a, decision) // cua_ask.odin
	g_perm_ui.sent_len = copy(g_perm_ui.sent_buf[:], a.id)
}

APPR_PAD     :: f32(14.0)
APPR_MONO_PT :: f32(12.5)
APPR_LINE_H  :: f32(18.0)
APPR_MAX_DETAIL_LINES :: 6
APPR_MAX_REASON_LINES :: 2

@(private = "file")
approval_detail_h :: proc(a: ^Tool_Approval, w: f32) -> f32 {
	if len(a.detail) == 0 do return 0
	style: Font_Style = a.tool == "Bash" ? .Mono : .Regular
	n, _ := measure_text_wrapped(a.detail, w, APPR_MONO_PT, APPR_LINE_H, style)
	return f32(min(n, APPR_MAX_DETAIL_LINES)) * APPR_LINE_H
}

@(private = "file")
approval_reason_h :: proc(a: ^Tool_Approval, w: f32) -> f32 {
	if len(a.reason) == 0 do return 0
	n, _ := measure_text_wrapped(a.reason, w, 12.5, 17.0)
	return f32(min(n, APPR_MAX_REASON_LINES)) * 17.0
}

approval_card_height :: proc(a: ^Tool_Approval, w: f32) -> f32 {
	if a == nil do return 0
	iw := max(40, w - APPR_PAD * 2)
	h: f32 = 12.0 + 18.0 + 6.0 + approval_detail_h(a, iw)
	if rh := approval_reason_h(a, iw); rh > 0 do h += 4.0 + rh
	return h + 12.0 + 28.0 + 12.0
}

approval_dock_pad :: proc(app: ^App_State, comp_w: f32) -> f32 {
	_, a := approval_ui_pending(app)
	if a == nil do return 0
	return approval_card_height(a, max(160.0, comp_w - 12.0)) + 6.0
}

// Draws the card `below_h` above the composer. Returns its height including the gap (0 = none).
draw_approval_card :: proc(dl: ^Draw_List, app: ^App_State, comp_r: Rect, below_h: f32, th: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	u := &g_perm_ui
	u.card_r, u.allow_r, u.always_r, u.deny_r = {}, {}, {}, {}
	live, a := approval_ui_pending(app)
	if a == nil do return 0
	w := max(160.0, comp_r.w - 12.0)
	h := approval_card_height(a, w)
	r := Rect{comp_r.x + 6.0, comp_r.y - below_h - 6.0 - h, w, h}
	u.card_r = r
	s := th.surfaces[2]
	draw_rect(dl, r, Color{s[0], s[1], s[2], 0.99}, 12.0, th.border, 1.0)
	old := clip_push(dl, r)
	defer dl.clip = old

	x := r.x + APPR_PAD
	iw := r.w - APPR_PAD * 2
	hy := r.y + 12.0
	right := r.x + r.w - APPR_PAD
	waiting := len(live.tool_approvals)
	if waiting > 1 {
		pos := 1
		if g_perm_ui.sent_len > 0 && live.tool_approvals[0].id == string(g_perm_ui.sent_buf[:g_perm_ui.sent_len]) do pos = 2
		cnt := fmt.tprintf("%d of %d", pos, waiting)
		cw := measure_text(cnt, 11.5, .Regular)
		draw_text_ellipsized(dl, cnt, right - cw, Rect{right - cw, hy, cw + 2, 18.0}, cw + 2, 11.5, th.text_muted, .Regular)
		right -= cw + 10.0
	}
	draw_text_ellipsized(dl, a.title, x, Rect{x, hy, right - x, 18.0}, right - x, 12.0, th.text_secondary, .Medium)

	y := hy + 18.0 + 6.0
	if dh := approval_detail_h(a, iw); dh > 0 {
		style: Font_Style = a.tool == "Bash" ? .Mono : .Regular
		dold := clip_push(dl, Rect{x, y, iw, dh})
		_ = draw_text_wrapped(dl, a.detail, x, y, iw, APPR_MONO_PT, APPR_LINE_H, th.text, style)
		dl.clip = dold
		y += dh
	}
	if rh := approval_reason_h(a, iw); rh > 0 {
		y += 4.0
		rold := clip_push(dl, Rect{x, y, iw, rh})
		_ = draw_text_wrapped(dl, a.reason, x, y, iw, 12.5, 17.0, th.text_muted, .Regular)
		dl.clip = rold
		y += rh
	}

	// Buttons, right-aligned: Deny · Always · Allow
	by := r.y + r.h - 12.0 - 28.0
	bx := r.x + r.w - APPR_PAD
	allow_lbl := cua_ask_allow_label(a) // "Allow once", or the browser card's own words (cua_ask.odin)
	aw := max(72.0, measure_text(allow_lbl, 12.0, .Regular) + 28.0)
	u.allow_r = Rect{bx - aw, by, aw, 28}
	draw_ff_button(dl, u.allow_r, allow_lbl, .Primary, th, .Compact, !blocked && rect_contains(u.allow_r, mx, my), false, false)
	tip(u.allow_r, "Allow once", "Enter", 70, blocked)
	bx = u.allow_r.x - 6.0
	if len(a.rule_label) > 0 {
		lbl := a.rule_label
		max_w := max(80.0, (bx - x) * 0.7)
		lw := min(max_w, measure_text(lbl, 12.0, .Regular) + 28.0)
		u.always_r = Rect{bx - lw, by, lw, 28}
		hov := !blocked && rect_contains(u.always_r, mx, my)
		draw_rect(dl, u.always_r, hov ? th.hover_fill : Color{0, 0, 0, 0}, 14.0, th.border_strong, 1.0)
		draw_text_ellipsized(dl, lbl, u.always_r.x + 14, u.always_r, u.always_r.w - 28, 12.0, th.text, .Regular)
		tip(u.always_r, "Allow this from now on in this project", "", 71, blocked)
		bx = u.always_r.x - 6.0
	}
	deny_lbl := cua_ask_deny_label(a)
	dw := max(64.0, measure_text(deny_lbl, 12.0, .Regular) + 24.0)
	u.deny_r = Rect{bx - dw, by, dw, 28}
	draw_ff_button(dl, u.deny_r, deny_lbl, .Ghost, th, .Compact, !blocked && rect_contains(u.deny_r, mx, my), false, false)
	tip(u.deny_r, "Deny", "Esc", 72, blocked)
	return h + 6.0
}

approval_ui_click :: proc(app: ^App_State, mx, my: f32) -> bool {
	u := &g_perm_ui
	if u.card_r.w <= 0 || !rect_contains(u.card_r, mx, my) do return false
	switch {
	case u.allow_r.w > 0 && rect_contains(u.allow_r, mx, my):
		approval_ui_decide(app, "allow")
	case u.always_r.w > 0 && rect_contains(u.always_r, mx, my):
		approval_ui_decide(app, "always")
	case u.deny_r.w > 0 && rect_contains(u.deny_r, mx, my):
		note := strings.clone(strings.trim_space(field_str(&app.composer_field)), context.temp_allocator)
		approval_ui_decide(app, "deny", note)
		if len(note) > 0 do field_clear(&app.composer_field)
	}
	return true
}

// Enter (empty composer) allows once; Esc denies, with the composer text as the note.
approval_ui_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	if perm_menu_handle_key(app, ev) do return true
	if app.beh.overlay_count > 0 || (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) != 0 do return false
	_, a := approval_ui_pending(app)
	if a == nil do return false
	#partial switch ev.key {
	case .Escape:
		note := strings.clone(strings.trim_space(field_str(&app.composer_field)), context.temp_allocator)
		approval_ui_decide(app, "deny", note)
		if len(note) > 0 do field_clear(&app.composer_field)
		return true
	case .Enter:
		if app.composer_field.len > 0 || (ev.mods & MOD_SHIFT) != 0 do return false
		approval_ui_decide(app, "allow")
		return true
	}
	return false
}

// Composer submit while a request waits: the text is a note, and the request is denied.
approval_ui_intercept_submit :: proc(app: ^App_State, text: string) -> bool {
	_, a := approval_ui_pending(app)
	if a == nil do return false
	note := strings.trim_space(text)
	if len(note) == 0 do return true
	approval_ui_decide(app, "deny", note)
	field_clear(&app.composer_field)
	return true
}

approval_ui_placeholder :: proc(app: ^App_State) -> (string, bool) {
	_, a := approval_ui_pending(app)
	if a == nil do return "", false
	return "Reply to deny with a note", true
}

// ── Mode control ─────────────────────────────────────────────────────────────

// The mode the composer shows: the chat's own, else its project's default, else the global one.
// A chat still being created (send_instant.odin) shows the mode its draft carried.
perm_ui_current :: proc(app: ^App_State, live: ^Store_Thread) -> Perm_Mode {
	if live != nil do return perm_mode_resolved(perm_mode_for_thread(&app.client.state, live))
	if g_perm_ui.draft != .Unset do return g_perm_ui.draft
	if gi := app.new_chat_group; gi >= 0 && gi < len(app.client.state.groups) && app.client.state.groups[gi].perm_mode != .Unset do return app.client.state.groups[gi].perm_mode
	return perm_mode_resolved(app.client.state.perm_default)
}

// The label the control shows for this chat (its effective mode).
perm_ui_label :: proc(app: ^App_State, live: ^Store_Thread, prov: Agent_Provider) -> (Perm_Mode, string) {
	eff := perm_mode_effective(prov, perm_ui_current(app, live))
	return eff, perm_mode_label(eff)
}

PERM_CTRL_ICON_W :: f32(32.0)

perm_ui_control_w :: proc(lbl: string) -> f32 {return measure_text(lbl, 12.5, .Regular) + 34.0}

// The icon a mode shrinks to when the composer footer is short of room.
perm_mode_icon :: proc(m: Perm_Mode) -> UI_Icon {
	switch m {
	case .Unset, .Auto_Edit: return .Edit_03
	case .Auto:              return .Check
	case .Ask:               return .Message_Chat_Circle
	case .Full:              return .Alert_Circle
	case .Plan:              return .Book_Open
	}
	return .Edit_03
}

// Draws the control in the slot the composer footer gave it (composer_footer.odin): the label
// with a chevron, or only the mode's icon when the footer is short of room.
perm_ui_draw_control :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, icon_only: bool, live: ^Store_Thread, prov: Agent_Provider, th: ^Theme, mx, my: f32, blocked: bool) {
	u := &g_perm_ui
	u.ctrl_r = {}
	if r.w <= 0 do return
	eff, lbl := perm_ui_label(app, live, prov)
	u.ctrl_r = r
	hov := !blocked && rect_contains(r, mx, my)
	if hov || u.menu_open do draw_rect(dl, r, th.hover_fill, r.h * 0.5)
	col := (hov || u.menu_open) ? th.text : th.text_secondary
	if icon_only {
		draw_ui_icon(dl, perm_mode_icon(eff), r.x + r.w * 0.5, r.y + r.h * 0.5, 13.0, col)
		if !u.menu_open do tip(r, fmt.tprintf("Permissions: %s", lbl), "", 73, blocked)
		return
	}
	draw_text_ellipsized(dl, lbl, r.x + 12.0, r, r.w - 24.0, 12.5, col, .Regular)
	draw_ui_icon(dl, .Chevron_Down, r.x + r.w - 13.0, r.y + r.h * 0.5, 10.0, th.text_muted)
	if !u.menu_open do tip(r, "Permissions", "", 73, blocked)
}

PERM_MENU_W     :: f32(300.0)
PERM_MENU_ROW_H :: f32(46.0)
PERM_MENU_PROJ_H :: f32(34.0)

@(private = "file")
perm_menu_project :: proc(app: ^App_State, live: ^Store_Thread) -> int {
	if live == nil do return -1
	if live.group_idx < 0 || live.group_idx >= len(app.client.state.groups) do return -1
	return live.group_idx
}

// The open menu, drawn last (above the chat). Anchored above the control.
perm_ui_draw_menu :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, prov: Agent_Provider, th: ^Theme, mx, my: f32) {
	u := &g_perm_ui
	if !u.menu_open || u.ctrl_r.w <= 0 {
		u.menu_open = false
		return
	}
	gi := perm_menu_project(app, live)
	h := 6.0 + 4 * PERM_MENU_ROW_H + 6.0
	if gi >= 0 do h += 7.0 + PERM_MENU_PROJ_H
	r := Rect{u.ctrl_r.x, u.ctrl_r.y - 6.0 - h, PERM_MENU_W, h}
	u.menu_r = r
	draw_surface(dl, r, 4, 12.0, th, 2)
	old := clip_push(dl, r)
	defer dl.clip = old
	cur := perm_ui_current(app, live)
	for m, i in PERM_MENU_MODES {
		row := Rect{r.x + 6, r.y + 6 + f32(i) * PERM_MENU_ROW_H, r.w - 12, PERM_MENU_ROW_H - 2}
		u.row_r[i] = row
		hov := rect_contains(row, mx, my) || u.hl == i
		if hov do draw_rect(dl, row, th.hover_fill, 9.0)
		supported := perm_mode_supported(prov, m)
		draw_text_ellipsized(dl, perm_mode_label(m), row.x + 12, Rect{row.x, row.y + 5, row.w, 18}, row.w - 44, 13.0, supported ? th.text : th.text_muted, .Regular)
		desc := perm_mode_menu_note(prov, m)
		draw_text_ellipsized(dl, desc, row.x + 12, Rect{row.x, row.y + 22, row.w, 16}, row.w - 44, 11.5, th.text_muted, .Regular)
		if m == cur do draw_ui_icon(dl, .Check, row.x + row.w - 16, row.y + 14, 11.0, th.text_secondary)
	}
	u.proj_r = {}
	if gi >= 0 {
		sy := r.y + 6 + 4 * PERM_MENU_ROW_H + 3
		draw_rect(dl, Rect{r.x + 12, sy, r.w - 24, 1}, th.border)
		row := Rect{r.x + 6, sy + 4, r.w - 12, PERM_MENU_PROJ_H - 2}
		u.proj_r = row
		g := &app.client.state.groups[gi]
		is_default := (g.perm_mode != .Unset ? g.perm_mode : perm_mode_resolved(app.client.state.perm_default)) == cur
		name := len(g.name) > 0 ? g.name : g.path
		lbl := is_default ? fmt.tprintf("Default for new chats in %s", name) : fmt.tprintf("Use for new chats in %s", name)
		hov := !is_default && (rect_contains(row, mx, my) || u.hl == 4)
		if hov do draw_rect(dl, row, th.hover_fill, 9.0)
		draw_text_ellipsized(dl, lbl, row.x + 12, row, row.w - 24, 12.5, is_default ? th.text_muted : th.text_secondary, .Regular)
	}
}

@(private = "file")
perm_ui_pick :: proc(app: ^App_State, m: Perm_Mode) {
	live := app_active_store_thread(app)
	if live != nil {
		if p := send_instant_find(&app.client, live.id); p != nil do p.perm = m // not created yet: goes with its first prompt
		if app.client.connected do _ = daemon_client_set_perm_mode(&app.client, live.id, m)
		live.perm_mode = m // optimistic; the state broadcast confirms
	} else {
		g_perm_ui.draft = m
	}
	g_perm_ui.menu_open = false
}

@(private = "file")
perm_ui_make_project_default :: proc(app: ^App_State) {
	live := app_active_store_thread(app)
	gi := perm_menu_project(app, live)
	if gi < 0 do return
	m := perm_ui_current(app, live)
	if app.client.connected do _ = daemon_client_set_project_perm_mode(&app.client, gi, m)
	app.client.state.groups[gi].perm_mode = m
	g_perm_ui.menu_open = false
}

// First look at every press (main.odin, before other handlers): the menu, the control, the card.
perm_ui_mouse_down :: proc(app: ^App_State, mx, my: f32, is_home: bool) -> bool {
	u := &g_perm_ui
	if u.menu_open {
		if rect_contains(u.menu_r, mx, my) {
			for i in 0 ..< 4 {
				if rect_contains(u.row_r[i], mx, my) {
					perm_ui_pick(app, PERM_MENU_MODES[i])
					return true
				}
			}
			if u.proj_r.w > 0 && rect_contains(u.proj_r, mx, my) do perm_ui_make_project_default(app)
			return true
		}
		u.menu_open = false
		return true
	}
	if u.ctrl_r.w > 0 && rect_contains(u.ctrl_r, mx, my) {
		u.menu_open = true
		u.hl = -1
		return true
	}
	return !is_home && approval_ui_click(app, mx, my)
}

perm_menu_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	u := &g_perm_ui
	if !u.menu_open do return false
	n := u.proj_r.w > 0 ? 5 : 4
	#partial switch ev.key {
	case .Escape:
		u.menu_open = false
	case .Up:
		u.hl = u.hl <= 0 ? n - 1 : u.hl - 1
	case .Down:
		u.hl = (u.hl + 1) % n
	case .Enter:
		if u.hl >= 0 && u.hl < 4 do perm_ui_pick(app, PERM_MENU_MODES[u.hl])
		else if u.hl == 4 do perm_ui_make_project_default(app)
	case:
		return false
	}
	return true
}

// daemon_client_send_prompt: a new chat from the home composer carries the mode it showed, as the
// chat's own (explicit) mode. An instant send (send_instant.odin) puts its provisional thread in the
// store before the prompt goes out, so that thread is still "new" here: it carries the mode captured
// at Enter. (Checking the store alone dropped every ⌘T pick: the chat started on the default.)
perm_ui_write_send :: proc(sb: ^strings.Builder, c: ^Daemon_Client, thread_id: string) {
	m := g_perm_ui.draft
	if p := send_instant_find(c, thread_id); p != nil {
		m = p.perm
	} else if len(thread_id) > 0 && store_find_thread(&c.state, thread_id) >= 0 {
		return
	}
	if m == .Unset do return
	strings.write_string(sb, `,"perm_mode":`)
	json_write_str(sb, perm_mode_wire(m))
}

// ── Settings > General: "New chats start in" ────────────────────────────────

@(rodata) PERM_DEFAULT_CHOICES := [3]Perm_Mode{.Full, .Auto, .Ask}

perm_default_options :: proc(app: ^App_State, out: ^[6]string) -> (count: int, cur_idx: int) {
	cur := perm_mode_resolved(app.client.state.perm_default)
	cur_idx = -1
	for m, i in PERM_DEFAULT_CHOICES {
		out[i] = perm_mode_label(m)
		if m == cur do cur_idx = i
	}
	return len(PERM_DEFAULT_CHOICES), cur_idx
}

perm_default_apply :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= len(PERM_DEFAULT_CHOICES) do return
	m := PERM_DEFAULT_CHOICES[idx]
	app.client.state.perm_default = m // optimistic; the state broadcast confirms
	if !app.client.connected do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"set_default_perm_mode","mode":`)
	json_write_str(&sb, perm_mode_wire(m))
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
}

// ── Settings > General: "Always allowed" ─────────────────────────────────────

@(private = "file")
perm_project_name :: proc(s: ^Store_State, path: string) -> string {
	for &g in s.groups do if g.path == path && len(g.name) > 0 do return g.name
	return approval_base_project(path)
}

@(private = "file")
approval_base_project :: proc(path: string) -> string {
	p := strings.trim_right(path, "/")
	if i := strings.last_index_byte(p, '/'); i >= 0 do return p[i + 1:]
	return p
}

// Lists saved rules by project, each removable on hover. Draws nothing when there are none.
// Returns where the page ends.
perm_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y, pw: f32, th: ^Theme, mx, my: f32, live: bool) -> (end: f32) {
	u := &g_perm_ui
	u.rule_n = 0
	rules := app.client.state.approval_rules[:]
	if len(rules) == 0 do return y - 20
	draw_rect(dl, Rect{px, y - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
	draw_text_ellipsized(dl, "Always allowed", px, Rect{px, y + 7, pw, 20}, pw, 13.5, th.text, .Regular)
	cy := y + 36
	last_project := ""
	for &r, i in rules {
		if u.rule_n >= len(u.rule_x_r) {
			draw_text_ellipsized(dl, fmt.tprintf("%d more", len(rules) - i), px, Rect{px, cy, pw, 24}, pw, 12.0, th.text_muted, .Regular)
			cy += 24
			break
		}
		if r.project != last_project {
			last_project = r.project
			draw_text_ellipsized(dl, perm_project_name(&app.client.state, r.project), px, Rect{px, cy + 4, pw, 18}, pw, 12.0, th.text_muted, .Regular)
			cy += 24
		}
		row := Rect{px - 8, cy, pw + 16, 28}
		hov := live && rect_contains(row, mx, my)
		if hov do draw_rect(dl, row, th.hover_fill, 8.0)
		draw_text_ellipsized(dl, approval_rule_words(r), px, row, pw - 40, 13.0, th.text_secondary, .Regular)
		xr := Rect{row.x + row.w - 30, row.y + 3, 22, 22}
		if hov {
			xh := rect_contains(xr, mx, my)
			if xh do draw_rect(dl, xr, th.active_fill, 6.0)
			draw_ui_icon(dl, .X_Close, xr.x + 11, xr.y + 11, 11.0, xh ? th.text : th.text_muted)
			tip(xr, "Remove", "", 80 + i, !live)
		}
		u.rule_x_r[u.rule_n] = xr
		u.rule_idx[u.rule_n] = i
		u.rule_n += 1
		cy += 28
	}
	return cy
}

perm_settings_click :: proc(app: ^App_State, mx, my: f32) -> bool {
	u := &g_perm_ui
	for k in 0 ..< u.rule_n {
		if !rect_contains(u.rule_x_r[k], mx, my) do continue
		i := u.rule_idx[k]
		if i < len(app.client.state.approval_rules) && app.client.connected {
			_ = daemon_client_approval_rule_remove(&app.client, &app.client.state.approval_rules[i])
		}
		return true
	}
	return false
}
