package diri

// App side of approvals.odin:
// - the approval card, docked above the composer under any open question (ask_ui.odin routes its
//   dock pad, drawing, clicks, keys, text and submit through here first). Uses the Fluid
//   Functionalism AskUserQuestions (`qa9aa`) card: 1–3 pick an option, Up/Down move the gliding
//   highlight, Enter confirms (defaulting to Allow once), Esc denies, and text sent from the
//   composer denies with that text as the note. Several requests queue with "Approval 1 of 3".
// - the permission mode control beside the model picker, with its menu.
// - the "Always allowed" view under Settings > General.

import "core:fmt"
import "core:math"
import "core:strings"

Perm_UI :: struct {
	// Approval card (qa9aa state + last frame's hit rects)
	card_hit:         FF_Ask_Hit,
	card_anim:        FF_Ask_Anim,
	preview_expanded: bool,
	bound_buf:        [96]u8, // id currently bound to card_anim
	bound_len:        int,
	sent_buf:         [96]u8, // id of the request already answered, hidden until the state catches up
	sent_len:         int,
	// Mode control + menu
	ctrl_r:      Rect,
	menu_open:   bool,
	menu_r:      Rect,
	rows:        [PERM_ROWS_MAX]Perm_Mode, // the names, the one in use first (it stays where the control is)
	row_n:       int,
	row_r:       [PERM_ROWS_MAX]Rect,
	proj_r:      Rect,
	hl:          int, // into rows, row_n = the project's line; -1 = the one in use
	open:        Spring,
	glow:        Spring, // the highlight, in rows: it passes over the names between
	fly:         Spring, // 1 → 0: the name just taken on its way to the composer, from row fly_k
	fly_k:       int,
	flying:      bool,
	at:          [2]f32, // pointer, last frame: a name is highlighted by moving onto it
	pressed:     [2]f32,
	carry:       bool, // the press that opened it is still down
	draft:       Perm_Mode, // home composer: mode for the next new chat
	// Settings list
	rule_x_r:    [64]Rect,
	rule_idx:    [64]int,
	rule_n:      int,
}

g_perm_ui: Perm_UI

// Bottom to top: each goes further on its own than the one under it.
@(rodata) PERM_MENU_MODES := [4]Perm_Mode{.Plan, .Ask, .Auto, .Full}
PERM_ROWS_MAX :: 5 // and an older chat's own (Auto-accept edits)

// ── Approval card ────────────────────────────────────────────────────────────

// The active chat's oldest waiting request, if the card should show.
approval_ui_pending :: proc(app: ^App_State) -> (^Store_Thread, ^Tool_Approval) {
	live := app_active_store_thread(app)
	a := approval_ui_next(live)
	return a != nil ? live : nil, a
}

// The approval chat `live` waits on: its oldest, less the one just answered.
approval_ui_next :: proc(live: ^Store_Thread) -> ^Tool_Approval {
	if live == nil || len(live.tool_approvals) == 0 do return nil
	a := &live.tool_approvals[0]
	if g_perm_ui.sent_len == 0 || a.id != string(g_perm_ui.sent_buf[:g_perm_ui.sent_len]) do return a
	return len(live.tool_approvals) < 2 ? nil : &live.tool_approvals[1]
}

@(private = "file")
approval_ui_bind :: proc(u: ^Perm_UI, a: ^Tool_Approval) {
	if a == nil do return
	if u.bound_len == len(a.id) && string(u.bound_buf[:u.bound_len]) == a.id do return
	ff_ask_anim_reset(&u.card_anim)
	u.preview_expanded = false
	u.bound_len = copy(u.bound_buf[:], a.id)
}

@(private = "file")
approval_ui_option_count :: proc(a: ^Tool_Approval) -> int {
	if a == nil do return 0
	return len(a.rule_label) > 0 ? 3 : 2
}

approval_ui_build_spec :: proc(live: ^Store_Thread, a: ^Tool_Approval, compact: bool, opts_buf: ^[3]FF_Ask_Option) -> FF_Ask_Spec {
	n := 0
	opts_buf[n] = FF_Ask_Option{title = cua_ask_allow_label(a)}
	n += 1
	if len(a.rule_label) > 0 {
		opts_buf[n] = FF_Ask_Option{title = a.rule_label}
		n += 1
	}
	opts_buf[n] = FF_Ask_Option{title = cua_ask_deny_label(a)}
	n += 1

	header := ""
	if live != nil && len(live.tool_approvals) > 1 {
		pos := 1
		if g_perm_ui.sent_len > 0 && live.tool_approvals[0].id == string(g_perm_ui.sent_buf[:g_perm_ui.sent_len]) do pos = 2
		header = fmt.tprintf("Approval %d of %d", pos, len(live.tool_approvals))
	}

	// Build rich syntax-highlighted preview when available.
	pkind := FF_Ask_Preview_Kind.None
	ptext := ""
	plang := Syn_Lang.None
	pprefix := ""
	detail := a.detail
	detail_mono := a.tool == "Bash"

	if approval_is_edit_tool(a.tool) && len(a.preview) > 0 {
		pkind = .Diff
		ptext = a.preview
		plang = syn_lang_for_path(a.preview_path)
		if live != nil && len(live.cwd) > 0 && strings.has_prefix(detail, live.cwd) {
			rest := detail[len(live.cwd):]
			if len(rest) > 0 && rest[0] == '/' do detail = rest[1:]
		}
		detail_mono = false
	} else if a.tool == "Bash" {
		cmd := len(a.preview) > 0 ? a.preview : a.detail
		if len(cmd) > 0 {
			pkind = .Code
			ptext = cmd
			plang = .Shell
			pprefix = "$ "
			detail = ""
			detail_mono = false
		}
	} else if len(a.preview) > 0 && (a.preview[0] == '{' || a.preview[0] == '[') {
		pkind = .Code
		ptext = a.preview
		plang = .Json
		detail = ""
		detail_mono = false
	}

	return FF_Ask_Spec{
		header           = header,
		title            = a.title,
		detail           = detail,
		detail_mono      = detail_mono,
		detail_max       = APPR_MAX_DETAIL_LINES,
		preview_kind     = pkind,
		preview_text     = ptext,
		preview_lang     = plang,
		preview_prefix   = pprefix,
		preview_expanded = g_perm_ui.preview_expanded,
		note             = a.reason,
		note_max         = APPR_MAX_REASON_LINES,
		options          = opts_buf[:n],
		compact          = compact,
	}
}

approval_ui_decide :: proc(app: ^App_State, decision: Approval_Decision, note := "") {
	live, a := approval_ui_pending(app)
	if a == nil do return
	// Hidden only once the answer is on its way: offline, the card stays to be answered again.
	if !daemon_client_connected(&app.client) || !daemon_client_approval_decide(&app.client, live.id, a.id, decision, note) do return
	cua_ask_on_decide(a, decision) // cua_ask.odin
	g_perm_ui.sent_len = copy(g_perm_ui.sent_buf[:], a.id)
	ff_ask_anim_reset(&g_perm_ui.card_anim)
}

@(private = "file")
approval_ui_pick :: proc(app: ^App_State, a: ^Tool_Approval, idx: int) -> bool {
	if a == nil do return false
	has_always := len(a.rule_label) > 0
	deny_idx := has_always ? 2 : 1
	switch {
	case idx == 0:
		approval_ui_decide(app, .Allow)
		return true
	case has_always && idx == 1:
		approval_ui_decide(app, .Always)
		return true
	case idx == deny_idx:
		note := strings.clone(strings.trim_space(field_str(&app.composer_field)), context.temp_allocator)
		approval_ui_decide(app, .Deny, note)
		if len(note) > 0 do field_clear(&app.composer_field)
		return true
	}
	return false
}

APPR_MAX_DETAIL_LINES :: 6
APPR_MAX_REASON_LINES :: 2

approval_card_height :: proc(a: ^Tool_Approval, w: f32, live: ^Store_Thread = nil, compact: bool = false) -> f32 {
	if a == nil do return 0
	opts: [3]FF_Ask_Option
	spec := approval_ui_build_spec(live, a, compact, &opts)
	return ff_ask_card_height(&spec, w)
}

approval_dock_pad :: proc(app: ^App_State, comp_w: f32) -> f32 {
	live, a := approval_ui_pending(app)
	if a == nil do return 0
	return approval_card_height(a, max(160.0, comp_w), live, app.size_tier == .Compact) + 8.0
}

// Draws the card `below_h` above the composer. Returns its height including the gap (0 = none)
// and whether any Fluid_Hover / arrow spring needs another frame.
draw_approval_card :: proc(dl: ^Draw_List, app: ^App_State, comp_r: Rect, below_h: f32, th: ^Theme, mx, my: f32, blocked: bool, dt: f32 = 0.016) -> (used_h: f32, anim: bool) {
	u := &g_perm_ui
	u.card_hit = {}
	live, a := approval_ui_pending(app)
	if a == nil do return 0, false
	approval_ui_bind(u, a)

	compact := app.size_tier == .Compact
	opts: [3]FF_Ask_Option
	spec := approval_ui_build_spec(live, a, compact, &opts)
	spec.hide_keys = ask_keys_owner(app) != .Approval // ask_ui.odin
	w := max(160.0, comp_r.w)
	h := ff_ask_card_height(&spec, w)
	r := Rect{comp_r.x, comp_r.y - below_h - 8.0 - h, w, h}
	q0 := dl.count
	u.card_hit, anim = draw_ff_ask_card(dl, r, &spec, &u.card_anim, th, mx, my, blocked, dt, 70)
	phone_hand_card_rec(dl, .Approval, live.id, a.id, q0) // phone_hand.odin
	return h + 8.0, anim
}

approval_ui_click :: proc(app: ^App_State, mx, my: f32) -> bool {
	u := &g_perm_ui
	if u.card_hit.card_r.w <= 0 || !rect_contains(u.card_hit.card_r, mx, my) do return false
	_, a := approval_ui_pending(app)
	if a == nil do return true
	if u.card_hit.preview_toggle_r.w > 0 && rect_contains(u.card_hit.preview_toggle_r, mx, my) {
		u.preview_expanded = !u.preview_expanded
		return true
	}
	for i in 0 ..< u.card_hit.opt_n {
		if rect_contains(u.card_hit.opt_r[i], mx, my) {
			_ = approval_ui_pick(app, a, i)
			return true
		}
	}
	return true
}

// Up/Down move highlight, Enter confirms (defaulting to Allow once), Esc denies.
approval_ui_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	if app.beh.overlay_count > 0 || (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) != 0 do return false
	_, a := approval_ui_pending(app)
	if a == nil do return false
	u := &g_perm_ui
	approval_ui_bind(u, a)
	empty := app.composer_field.len == 0
	n := approval_ui_option_count(a)
	#partial switch ev.key {
	case .Escape:
		note := strings.clone(strings.trim_space(field_str(&app.composer_field)), context.temp_allocator)
		approval_ui_decide(app, .Deny, note)
		if len(note) > 0 do field_clear(&app.composer_field)
		return true
	case .Up, .Down:
		if !empty || n == 0 do return false
		ff_ask_move_highlight(&u.card_anim, n, ev.key == .Down)
		return true
	case .Enter:
		if !empty || (ev.mods & MOD_SHIFT) != 0 do return false
		idx := (u.card_anim.highlight >= 0 && u.card_anim.highlight < n) ? u.card_anim.highlight : 0
		return approval_ui_pick(app, a, idx)
	}
	return false
}

// A digit typed while this card owns the keys (ask_ui_handle_text decides): picks that option.
approval_ui_handle_text :: proc(app: ^App_State, ev: Event) -> bool {
	if app.beh.overlay_count > 0 || app.composer_field.len > 0 do return false
	_, a := approval_ui_pending(app)
	if a == nil do return false
	oi, ok := ff_ask_digit_from_text(ev)
	if !ok || oi >= approval_ui_option_count(a) do return false
	return approval_ui_pick(app, a, oi)
}

// Composer submit while a request waits: the text is a note, and the request is denied.
approval_ui_intercept_submit :: proc(app: ^App_State, text: string) -> bool {
	_, a := approval_ui_pending(app)
	if a == nil do return false
	note := strings.trim_space(text)
	if len(note) == 0 do return true
	approval_ui_decide(app, .Deny, note)
	field_clear(&app.composer_field)
	return true
}

approval_ui_placeholder :: proc(app: ^App_State) -> (string, bool) {
	_, a := approval_ui_pending(app)
	if a == nil do return "", false
	return APPR_PLACEHOLDER, true
}

APPR_PLACEHOLDER :: "Reply to deny with a note"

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

// The word is the control, like the model's name beside it (model_line.odin). Pressing it blurs the page
// and the other modes rise above, each with what it means, while the one in use stays where it is.
PERM_CTRL_ICON_W :: f32(34.0) // where the footer is short of room: the mode in one short word
PERM_LABEL_X     :: f32(5.0)

perm_ui_control_w :: proc(lbl: string) -> f32 {return PERM_LABEL_X + measure_text(lbl, MLN_PT, .Regular) + 5.0}

@(private = "file")
perm_short_label :: proc(m: Perm_Mode) -> string {
	#partial switch m {
	case .Ask:       return "Ask"
	case .Auto_Edit: return "Edit"
	case .Full:      return "Full"
	}
	return perm_mode_label(m)
}

// Draws the control in the slot the composer footer gave it (composer_footer.odin).
perm_ui_draw_control :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, short: bool, live: ^Store_Thread, prov: Agent_Provider, th: ^Theme, mx, my: f32, blocked: bool) {
	u := &g_perm_ui
	u.ctrl_r = {}
	if r.w <= 0 do return
	eff, lbl := perm_ui_label(app, live, prov)
	u.ctrl_r = r
	hov := !blocked && rect_contains(r, mx, my)
	if !u.flying {
		_ = skin_draw_button(dl, Rect{r.x, r.y + 1, r.w, r.h - 2}, (r.h - 2) * 0.5, th, .Secondary, hov, u.menu_open, -1.0)
		draw_text_ellipsized(dl, short ? perm_short_label(eff) : lbl, r.x + PERM_LABEL_X, r, r.w - PERM_LABEL_X, MLN_PT, (hov || u.menu_open || theme_skin(th).button_style != .Flat) ? th.text : th.text_secondary, .Regular)
	}
	if !u.menu_open do tip(r, short ? fmt.tprintf("Permissions: %s", lbl) : "Permissions", "", 73, blocked)
}

@(private = "file")
perm_menu_project :: proc(app: ^App_State, live: ^Store_Thread) -> int {
	if live == nil do return -1
	if live.group_idx < 0 || live.group_idx >= len(app.client.state.groups) do return -1
	return live.group_idx
}

// The names for this agent. A mode it doesn't have isn't offered: it would run as one of the others.
@(private = "file")
perm_menu_rows :: proc(u: ^Perm_UI, cur: Perm_Mode, prov: Agent_Provider) {
	u.rows[0], u.row_n = cur, 1
	for m in PERM_MENU_MODES do if m != cur && perm_mode_supported(prov, m) {
		u.rows[u.row_n] = m
		u.row_n += 1
	}
}

// Drawn last, above the chat; also while it fades out after closing.
perm_ui_draw_menu :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, prov: Agent_Provider, sheet, drawn: Rect, th: ^Theme, mx, my, dt: f32) -> (anim: bool) {
	u := &g_perm_ui
	if u.ctrl_r.w <= 0 do u.menu_open, u.flying, u.open = false, false, {}
	if u.menu_open do u.flying = false
	if !u.menu_open && u.open.value < 0.01 && !u.flying {
		u.open, u.carry = {}, false
		return false
	}
	still: bool
	when !ODIN_TEST do still = diri_os_reduce_motion()
	fresh := u.open.value == 0
	u.open.target = u.menu_open ? 1 : 0
	anim = spring_step(&u.open, dt, u.menu_open ? MLN_OPEN_S : MLN_CLOSE_S)
	o := clamp(u.open.value, 0, 1)

	cur, _ := perm_ui_label(app, live, prov)
	if u.menu_open || u.row_n == 0 do perm_menu_rows(u, cur, prov) // while it closes the names stay as they were
	t := u.ctrl_r
	cy := t.y + t.h * 0.5
	x, right := t.x + PERM_LABEL_X, sheet.x + sheet.w - 16
	// What each means stands in a column of its own, so the four can be read against each other.
	wide: f32 = 0
	for m in u.rows[:u.row_n] do wide = max(wide, measure_text(perm_mode_label(m), MLN_PT, .Regular))
	note_x := x + wide + 22
	notes := right - note_x >= 120
	end := note_x
	if notes do for m in u.rows[:u.row_n] do end = max(end, note_x + measure_text(perm_mode_description(m), MLN_PT, .Regular))
	row_w := min(end + 10, right) - t.x
	for k in 0 ..< u.row_n do u.row_r[k] = Rect{t.x, cy - (f32(k) + 0.5) * MLN_ROW, row_w, MLN_ROW}
	u.proj_r = {}
	top := u.row_r[u.row_n - 1].y
	gi := perm_menu_project(app, live)
	raw := perm_ui_current(app, live)
	if gi >= 0 {
		g := &app.client.state.groups[gi]
		if (g.perm_mode != .Unset ? g.perm_mode : perm_mode_resolved(app.client.state.perm_default)) != raw {
			u.proj_r = Rect{t.x, top - 10 - MLN_ROW, row_w, MLN_ROW}
			top = u.proj_r.y
		}
	}
	u.menu_r = Rect{t.x, top, row_w, t.y + t.h - top}

	if u.menu_open && (mx != u.at.x || my != u.at.y) && !fresh {
		for k in 0 ..< u.row_n do if rect_contains(u.row_r[k], mx, my) do u.hl = k == 0 ? -1 : k
		if u.proj_r.w > 0 && rect_contains(u.proj_r, mx, my) do u.hl = u.row_n
	}
	u.at = {mx, my}
	hot := clamp(u.hl, 0, u.row_n) // the project's line is about the mode in use

	// What the composer's row says goes first: the names stand on the same spot.
	composer_row_cover(dl, Rect{t.x, t.y, max(0, right + 4 - t.x), t.h}, min(1, o * 4), th)
	composer_blur_veil(dl, drawn, o, th)
	u.glow.target = f32(hot)
	if fresh || still do u.glow.value, u.glow.vel = u.glow.target, 0
	anim |= spring_step(&u.glow, dt, MLN_GLOW_S)

	if u.flying {
		u.flying = spring_step(&u.fly, dt, MLN_FLY_S, 0, 0.004) && !still
		anim = true
	}
	rise := still || u.fly_k > 0 ? 0 : 1 - o // after one is taken the others fade where they are
	foot_th := skin_footer_theme(th, t) // skin_blades.odin
	p_th := blades_panel_theme(th)
	th := &p_th
	for m, k in u.rows[:u.row_n] {
		th := k == 0 ? &foot_th : th
		lit := mln_lit(u.glow.value, k)
		r := u.row_r[k]
		if !u.menu_open && k == u.fly_k && u.fly_k > 0 {
			// The one that was taken goes down to where the composer says it.
			r.y = t.y + (t.h - MLN_ROW) * 0.5 - f32(k) * MLN_ROW * u.fly.value
			draw_text_centered_y(dl, perm_mode_label(m), x, r, MLN_PT, mln_mix(th.text_secondary, th.text, u.fly.value), .Regular)
		} else {
			start := dl.count
			r.y += k == 0 ? 0 : rise * 6
			draw_text_centered_y(dl, perm_mode_label(m), x, r, MLN_PT, mln_mix(th.text_secondary, th.text, lit), .Regular)
			mln_fade(dl, start, k == 0 && u.menu_open ? 1 : o, 0)
		}
		if !notes do continue
		r.y = u.row_r[k].y + (k == 0 ? 0 : rise * 6)
		start := dl.count
		draw_text_ellipsized(dl, perm_mode_description(m), note_x, r, right - note_x, MLN_PT, mln_mix(th.text_muted, th.text_secondary, lit), .Regular)
		mln_fade(dl, start, o, 0)
	}
	if u.proj_r.w > 0 {
		g := &app.client.state.groups[gi]
		start := dl.count
		r := u.proj_r
		r.y += rise * 6
		draw_text_ellipsized(dl, fmt.tprintf("Use %s for new chats in %s", perm_mode_label(cur), len(g.name) > 0 ? g.name : g.path), x, r, right - x, MLN_PT, u.hl == u.row_n ? th.text : th.text_muted, .Regular)
		mln_fade(dl, start, o, 0)
	}
	return
}

@(private = "file")
perm_ui_pick :: proc(app: ^App_State, m: Perm_Mode) {
	live := app_active_store_thread(app)
	if live != nil {
		if p := send_instant_find(&app.client, live.id); p != nil do p.perm = m // not created yet: goes with its first prompt
		if daemon_client_connected(&app.client) do _ = daemon_client_set_perm_mode(&app.client, live.id, m)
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
	if daemon_client_connected(&app.client) do _ = daemon_client_set_project_perm_mode(&app.client, gi, m)
	app.client.state.groups[gi].perm_mode = m
	g_perm_ui.menu_open = false
}

// Takes row `k`: the mode, or the project's line. The one in use just closes it.
@(private = "file")
perm_menu_take :: proc(app: ^App_State, k: int) {
	u := &g_perm_ui
	u.fly_k = 0
	if k > 0 && k < u.row_n do u.fly_k, u.fly, u.flying = k, {value = 1}, true
	if k == u.row_n && u.proj_r.w > 0 do perm_ui_make_project_default(app)
	else if k > 0 && k < u.row_n do perm_ui_pick(app, u.rows[k])
	else do u.menu_open = false
}

@(private = "file")
perm_menu_at :: proc(mx, my: f32) -> int {
	u := &g_perm_ui
	for k in 0 ..< u.row_n do if rect_contains(u.row_r[k], mx, my) do return k
	return u.proj_r.w > 0 && rect_contains(u.proj_r, mx, my) ? u.row_n : -1
}

// A press inside the open menu (layers.odin).
perm_menu_press :: proc(app: ^App_State, mx, my: f32) {perm_menu_take(app, max(0, perm_menu_at(mx, my)))}

// The button let go: a press on the control that was carried to a name takes it.
perm_menu_release :: proc(app: ^App_State, mx, my: f32) {
	u := &g_perm_ui
	carry := u.carry && math.hypot(mx - u.pressed.x, my - u.pressed.y) >= MLN_SEED
	u.carry = false
	if k := perm_menu_at(mx, my); carry && k > 0 do perm_menu_take(app, k)
}

// The control, then the request card.
perm_ui_mouse_down :: proc(app: ^App_State, mx, my: f32, is_home: bool) -> bool {
	u := &g_perm_ui
	if u.ctrl_r.w > 0 && rect_contains(u.ctrl_r, mx, my) {
		u.menu_open, u.carry, u.fly_k, u.flying = true, true, 0, false
		u.hl = -1
		u.at, u.pressed = {mx, my}, {mx, my}
		return true
	}
	return !is_home && approval_ui_click(app, mx, my)
}

perm_menu_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	u := &g_perm_ui
	if !u.menu_open do return false
	n := u.row_n + (u.proj_r.w > 0 ? 1 : 0)
	#partial switch ev.key {
	case .Escape:
		u.menu_open, u.fly_k = false, 0
	case .Up, .Down:
		k := clamp(max(u.hl, 0) + (ev.key == .Up ? 1 : -1), 0, max(0, n - 1))
		u.hl = k == 0 ? -1 : k
		u.glow = spring_init(f32(k)) // a key's step is there at once
	case .Enter:
		perm_menu_take(app, max(u.hl, 0))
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

perm_default_options :: proc(app: ^App_State, out: ^[SETTINGS_SELECT_MAX]string) -> (count: int, cur_idx: int) {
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
	if !daemon_client_connected(&app.client) do return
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
// Rule indices grouped by project, each project once, in the order projects first appear.
perm_rules_by_project :: proc(rules: []Approval_Rule, allocator := context.temp_allocator) -> []int {
	order := make([]int, len(rules), allocator)
	group := make([]int, len(rules), context.temp_allocator) // rule -> its project, numbered as met
	at := make([]int, len(rules) + 1, context.temp_allocator) // project -> where its next rule goes
	nums := make(map[string]int, 16, context.temp_allocator)
	for r, i in rules {
		g, met := nums[r.project]
		if !met {
			g = len(nums)
			nums[r.project] = g
		}
		group[i] = g
		at[g + 1] += 1
	}
	for g in 1 ..= len(nums) do at[g] += at[g - 1]
	for g, i in group {
		order[at[g]] = i
		at[g] += 1
	}
	return order
}

// Settings › General › Always allowed (its own view), from `y`. Returns where it ends.
perm_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y, pw: f32, th: ^Theme, mx, my: f32, live: bool) -> (end: f32) {
	u := &g_perm_ui
	u.rule_n = 0
	rules := app.client.state.approval_rules[:]
	if len(rules) == 0 do return y
	cy := y
	last_project := ""
	for i, n in perm_rules_by_project(rules) {
		r := &rules[i]
		if u.rule_n >= len(u.rule_x_r) {
			draw_text_ellipsized(dl, fmt.tprintf("%d more", len(rules) - n), px, Rect{px, cy, pw, 24}, pw, 12.0, th.text_muted, .Regular)
			cy += 24
			break
		}
		if n == 0 || r.project != last_project {
			last_project = r.project
			draw_text_ellipsized(dl, perm_project_name(&app.client.state, r.project), px, Rect{px, cy + (n == 0 ? 0 : 10), pw, 18}, pw, 12.0, th.text_muted, .Regular)
			cy += n == 0 ? 24 : 34
		}
		row := Rect{px - 8, cy, pw + 16, 28}
		hov := live && rect_contains(row, mx, my)
		if hov do draw_rect(dl, row, th.hover_fill, 8.0)
		draw_text_ellipsized(dl, approval_rule_words(r^), px, row, pw - 40, 13.0, th.text_secondary, .Regular)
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
		if i < len(app.client.state.approval_rules) && daemon_client_connected(&app.client) {
			_ = daemon_client_approval_rule_remove(&app.client, &app.client.state.approval_rules[i])
		}
		return true
	}
	return false
}
