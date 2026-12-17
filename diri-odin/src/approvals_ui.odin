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

@(private = "file")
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
	u.card_hit, anim = draw_ff_ask_card(dl, r, &spec, &u.card_anim, th, mx, my, blocked, dt, 70)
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

PERM_CTRL_ICON_W :: f32(28.0)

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
	if hov || u.menu_open do draw_rect(dl, r, th.hover_fill, 7.0)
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
	pm_glass := glass_enabled() && !glass_workspace_covered()
	pm_tok: Glass_Token
	if pm_glass {
		pm_tok = glass_surface_begin(dl, GLASS_ID_PERM_MENU, r, 12.0)
	} else {
		draw_surface(dl, r, 4, 12.0, th, 2)
	}
	defer if pm_glass do glass_surface_end(dl, pm_tok)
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

// A press inside the open menu (layers.odin).
perm_menu_press :: proc(app: ^App_State, mx, my: f32) {
	u := &g_perm_ui
	for i in 0 ..< 4 {
		if rect_contains(u.row_r[i], mx, my) {
			perm_ui_pick(app, PERM_MENU_MODES[i])
			return
		}
	}
	if u.proj_r.w > 0 && rect_contains(u.proj_r, mx, my) do perm_ui_make_project_default(app)
}

// The control, then the request card.
perm_ui_mouse_down :: proc(app: ^App_State, mx, my: f32, is_home: bool) -> bool {
	u := &g_perm_ui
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
