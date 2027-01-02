package diri

// The two menus under the ⌘T pills beside the project.
//
// Branch: one list, one choice. The first row works in this folder as it is; every branch below it
// starts a new worktree from that branch. The branches scroll, and with more of them than fit a
// search field sits above them and takes whatever is typed. The pill reads "main" or "New worktree
// from main".
//
// Machine: this Mac, a host, Claude's cloud, or a sandbox on this Mac; shown only once there is more
// than this Mac to pick. Hosts in the SSH config that aren't added yet are one click below the line:
// the click adds the host and picks it (ssh_config.odin). A session on a host starts in its clone of the same repo (found by origin URL), so the
// branch pill goes away and this one reads "forge · main". A sandbox always gets its own worktree,
// so the branch menu then lists only what to start it from.
//
// Both are one overlay (ID_CHECKOUT_MENU); g_ckm.menu says which pill it hangs from.

import "core:fmt"
import "core:math"
import "core:strings"

CKM_ROW_H :: f32(28)
CKM_LABEL_H :: f32(24)
CKM_SEP_H :: f32(7)
CKM_PAD :: f32(6)
CKM_FIELD_H :: f32(36)
CKM_LIST_ROWS :: 8
CKM_MIN_W :: f32(200)
CKM_MAX_W :: f32(360)

ID_CHECKOUT_FILTER :: Widget_Id(193)

Ckm_Menu :: enum u8 {
	Branch,
	Machine,
}

// Which menu is open (or was last), its search text and how far its branches are scrolled.
g_ckm: struct {
	menu:   Ckm_Menu,
	field:  Text_Field,
	scroll: f32,
	w:      f32, // set when it opens
}

Ckm_Kind :: enum u8 {
	Machine, // idx 0 = this Mac, i+1 = hosts[i]
	Cloud,
	Found, // idx = ssh_found_name's
	Connect_Host,
	Sandbox, // idx = profile in g_sandbox.cfg.profiles
	Checkout, // idx = execute_checkout_menu_choice index
}

Ckm_Row :: struct {
	kind: Ckm_Kind,
	idx:  int,
	y:    f32, // offset from the popup top
}

CKM_MAX :: 64

// Rows 0 ..< fixed stand still; the branches after them scroll in `list_y`, `list_h`.
Ckm_Layout :: struct {
	rows:    [CKM_MAX]Ckm_Row,
	fixed:   int,
	count:   int, // fixed + branches listed
	matches: []int, // branches listed, when searching (temp)
	query:   string,
	search:  bool,
	list_y:  f32,
	list_h:  f32,
	height:  f32,
	label_y: f32, // "New worktree from" or "Sandbox", 0 = not shown
	sep_y:   f32, // the one line across: under the search field, or over the hosts to connect
}

@(private = "file")
ckm_push :: proc(L: ^Ckm_Layout, kind: Ckm_Kind, idx: int, y: ^f32) {
	if L.fixed >= CKM_MAX do return
	L.rows[L.fixed] = Ckm_Row{kind, idx, y^}
	L.fixed += 1
	L.count = L.fixed
	y^ += CKM_ROW_H
}

ckm_host :: proc() -> int {
	m := g_remote.machine
	return m > 0 && m <= len(g_remote.hosts) ? m - 1 : -1
}

// Whether a session started here goes into a sandbox on this Mac. Without a folder there is nothing
// to put in one.
ckm_sandboxed :: proc(app: ^App_State) -> bool {
	return app.checkout.mode == .Sandbox && ckm_host() < 0 && sandbox_platform_supported() && ckm_has_folder(app)
}

@(private = "file")
ckm_has_folder :: proc(app: ^App_State) -> bool {
	g := app.new_chat_group
	return g >= 0 && g < app.group_count && app.groups[g].path_len > 0
}

// The machine pill is only there when it offers more than this Mac.
ckm_has_machines :: proc(app: ^App_State) -> bool {
	return len(g_remote.hosts) > 0 || len(ssh_found_shown()) > 0 || cloud_offered(app) || ckm_sandboxed(app) || (sandbox_any_runtime_installed() && ckm_has_folder(app))
}

// Every word typed has to be in the name: "prd sdk" finds cretu/prd-11145-public-sdk.
@(private = "file")
ckm_matches :: proc(branch, query: string) -> bool {
	q := query
	for word in strings.fields_iterator(&q) do if !contains_ci(branch, word) do return false
	return true
}

ckm_row :: proc(L: ^Ckm_Layout, i: int) -> Ckm_Row {
	if i < L.fixed do return L.rows[i]
	k := i - L.fixed
	b := len(L.query) > 0 ? L.matches[k] : k
	return Ckm_Row{.Checkout, 1 + b, L.list_y + f32(k) * CKM_ROW_H - g_ckm.scroll}
}

// The branch list gives up height first when the window is short.
ckm_layout :: proc(app: ^App_State, max_h := f32(1e9), unfiltered := false) -> (L: Ckm_Layout) {
	y := CKM_PAD
	if g_ckm.menu == .Machine {
		ckm_push(&L, .Machine, 0, &y)
		for _, i in g_remote.hosts do ckm_push(&L, .Machine, i + 1, &y)
		if cloud_offered(app) do ckm_push(&L, .Cloud, 0, &y)
		if sandbox_any_runtime_installed() && ckm_has_folder(app) {
			sandbox_ensure_loaded()
			for p, i in g_sandbox.cfg.profiles do if sandbox_runtime_installed(p.runtime) {
				if L.label_y == 0 {
					L.label_y = y
					y += CKM_LABEL_H
				}
				ckm_push(&L, .Sandbox, i, &y)
			}
		}
		L.sep_y = y + 3
		y += CKM_SEP_H
		for i in ssh_found_shown() do ckm_push(&L, .Found, i, &y)
		ckm_push(&L, .Connect_Host, 0, &y)
		L.height = y + CKM_PAD
		return
	}
	total := len(app.checkout.branches)
	L.search = total > CKM_LIST_ROWS
	if L.search {
		L.sep_y = CKM_FIELD_H - 1
		y += CKM_FIELD_H
		if !unfiltered && behavior_is_open(&app.beh, ID_CHECKOUT_MENU) do L.query = strings.trim_space(field_str(&g_ckm.field))
	}
	if total == 0 || (len(L.query) == 0 && !ckm_sandboxed(app)) do ckm_push(&L, .Checkout, 0, &y)
	L.height = y + CKM_PAD
	if total == 0 do return
	L.label_y = y
	y += CKM_LABEL_H
	n := total
	if len(L.query) > 0 {
		m := make([dynamic]int, context.temp_allocator)
		for b, i in app.checkout.branches do if ckm_matches(b, L.query) do append(&m, i)
		L.matches = m[:]
		n = len(m)
	}
	L.count = L.fixed + n
	L.list_y = y
	// More than fit: the list fades out at the menu's bottom edge, with no gap under it.
	want := n > CKM_LIST_ROWS ? CKM_LIST_ROWS * CKM_ROW_H : f32(max(n, 1)) * CKM_ROW_H + CKM_PAD
	L.list_h = min(want, max(CKM_ROW_H * 2, max_h - y))
	L.height = y + L.list_h
	return
}

ckm_item_rect :: proc(popup: Rect, L: ^Ckm_Layout, i: int) -> Rect {
	if i < 0 || i >= L.count do return {}
	return Rect{popup.x + 6, popup.y + ckm_row(L, i).y, popup.w - 12, CKM_ROW_H - 2}
}

ckm_field_rect :: proc(popup: Rect, L: ^Ckm_Layout) -> Rect {
	return Rect{popup.x + 14, popup.y, popup.w - 28, CKM_FIELD_H - 1}
}

@(private = "file")
ckm_list_rect :: proc(popup: Rect, L: ^Ckm_Layout) -> Rect {
	return Rect{popup.x, popup.y + L.list_y, popup.w, L.list_h}
}

ckm_row_at :: proc(popup: Rect, L: ^Ckm_Layout, x, y: f32) -> int {
	in_list := rect_contains(ckm_list_rect(popup, L), x, y)
	for i in (in_list ? L.fixed : 0) ..< (in_list ? L.count : L.fixed) {
		if rect_contains(ckm_item_rect(popup, L, i), x, y) do return i
	}
	return -1
}

@(private = "file")
ckm_content_h :: proc(L: ^Ckm_Layout) -> f32 {
	return f32(L.count - L.fixed) * CKM_ROW_H + CKM_PAD
}

ckm_wheel :: proc(app: ^App_State, popup: Rect, L: ^Ckm_Layout, x, y, dy: f32) {
	g_ckm.scroll = clamp(g_ckm.scroll - dy, 0, max(0, ckm_content_h(L) - L.list_h))
	if i := ckm_row_at(popup, L, x, y); i >= 0 do behavior_set_roving_index(&app.beh, ID_CHECKOUT_MENU, i32(i))
}

// Scrolls the branch the arrow keys moved to into view, clear of the faded edge.
ckm_follow :: proc(L: ^Ckm_Layout, i: int) {
	if i < L.fixed || i >= L.count do return
	y := f32(i - L.fixed) * CKM_ROW_H
	g_ckm.scroll = clamp(g_ckm.scroll, y + CKM_ROW_H * 2 - L.list_h, y - CKM_ROW_H)
	g_ckm.scroll = clamp(g_ckm.scroll, 0, max(0, ckm_content_h(L) - L.list_h))
}

// Typing with the menu open searches the branches. `L` is the layout before the event.
ckm_field_event :: proc(app: ^App_State, L: ^Ckm_Layout, ev: Event) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_CHECKOUT_MENU || !L.search do return false
	before := strings.clone(L.query, context.temp_allocator)
	_ = field_handle_event(&g_ckm.field, ev)
	now := ckm_layout(app)
	if now.query == before do return true
	g_ckm.scroll = 0
	top.roving_count = i32(now.count)
	// Enter takes the first match; with none, or nothing typed, the row the menu opened on or nothing.
	switch {
	case len(now.query) == 0: top.roving_index = i32(ckm_initial_index(app, &now))
	case now.count > now.fixed: top.roving_index = i32(now.fixed)
	case: top.roving_index = -1
	}
	return true
}

// The row of the current choice, which the menu opens on.
ckm_initial_index :: proc(app: ^App_State, L: ^Ckm_Layout) -> int {
	for i in 0 ..< L.count do if ckm_row_on(app, ckm_row(L, i)) do return i
	return 0
}

@(private = "file")
ckm_row_on :: proc(app: ^App_State, r: Ckm_Row) -> bool {
	switch r.kind {
	case .Machine:
		return r.idx == ckm_host() + 1 && !ckm_sandboxed(app) && !cloud_chosen(app)
	case .Cloud:
		return cloud_chosen(app)
	case .Sandbox:
		return ckm_sandboxed(app) && g_sandbox.cfg.profiles[r.idx].id == g_sandbox.cfg.selected_profile
	case .Found, .Connect_Host:
		return false
	case .Checkout:
		if app.checkout.mode == .Local do return r.idx == 0
		return r.idx > 0 && checkout_branch_at(&app.checkout, r.idx - 1) == checkout_selected_branch(&app.checkout)
	}
	return false
}

@(private = "file")
ckm_project_origin :: proc(app: ^App_State) -> string {
	if f := remote_folder_now(app); f != nil do return f.origin
	return remote_project_origin(string(app.checkout.loaded_path_buf[:app.checkout.loaded_path_len]))
}

// The folder picked on the selected host, else its clone of this project. Asks the host once (cached
// per link).
ckm_remote_clone :: proc(app: ^App_State) -> (state: Remote_Repo_State, path, branch: string) {
	hi := ckm_host()
	if hi < 0 do return .Missing, "", ""
	if f := remote_folder_now(app); f != nil do return .Found, f.path, f.branch
	return remote_repo_lookup(g_remote.conns[hi], ckm_project_origin(app))
}

@(private = "file")
ckm_pick_machine :: proc(app: ^App_State, m: int) {
	if m > 0 && app.new_chat_group < -2 do app.new_chat_group = -1
	g_remote.machine, g_remote.cloud = m, false
	checkout_leave_sandbox(&app.checkout)
	if m <= 0 do return
	_, _, _ = ckm_remote_clone(app) // start the lookups now
	remote_folders_look(g_remote.conns[m - 1])
}

ckm_execute :: proc(app: ^App_State, L: ^Ckm_Layout, i: int) {
	if i < 0 || i >= L.count do return
	r := ckm_row(L, i)
	switch r.kind {
	case .Machine:
		ckm_pick_machine(app, r.idx)
	case .Cloud:
		ckm_pick_machine(app, 0)
		if app.new_chat_group < -2 do app.new_chat_group = -1
		g_remote.cloud = true
	case .Found:
		if hi := remote_add_host(ssh_found_name(r.idx)); hi >= 0 do ckm_pick_machine(app, hi + 1)
	case .Connect_Host:
		remote_palette_enter(app)
	case .Sandbox:
		g_remote.machine, g_remote.cloud = 0, false
		_ = sandbox_select_profile(&g_sandbox.cfg, g_sandbox.cfg.profiles[r.idx].id)
		sandbox_save_global()
		checkout_select_sandbox(&app.checkout)
	case .Checkout:
		execute_checkout_menu_choice(app, r.idx)
	}
}

ckm_draw :: proc(dl: ^Draw_List, app: ^App_State, popup: Rect, L: ^Ckm_Layout, roving: int, th: ^Theme, mx, my: f32, out_ime_rect: ^[4]f32) {
	loc := app.locale
	if L.sep_y > 0 do draw_rect(dl, Rect{popup.x, popup.y + L.sep_y, popup.w, 1}, th.border)
	if L.label_y > 0 {
		lr := Rect{popup.x + 14, popup.y + L.label_y, popup.w - 28, CKM_LABEL_H}
		label := g_ckm.menu == .Machine ? sbtr(loc, .Mode_Sandbox) : tr(loc, .Checkout_From)
		draw_text_ellipsized(dl, label, lr.x, lr, lr.w, 11.0, th.text_muted, .Medium)
	}
	if L.search {
		fr := ckm_field_rect(popup, L)
		draw_ff_text_input(dl, fr, &g_ckm.field, tr(loc, .Search_Branches), app.beh.focused_id == ID_CHECKOUT_FILTER, th, out_ime_rect, 0, true, false, 12.5)
		if L.count == L.fixed {
			er := ckm_list_rect(popup, L)
			er.h = CKM_ROW_H - 2
			draw_text_ellipsized(dl, tr(loc, .No_Matches), er.x + 14, er, er.w - 28, 12.5, th.text_muted, .Regular)
		}
	}
	list_r := ckm_list_rect(popup, L)
	old_clip, old_fade := dl.clip, dl.fade
	defer dl.clip, dl.fade = old_clip, old_fade
	last := min(L.count, L.fixed + int(math.ceil((g_ckm.scroll + L.list_h) / CKM_ROW_H)))
	for i := 0; i < last; i += 1 {
		if i == L.fixed {
			_ = clip_push(dl, list_r)
			_ = scroll_fade_push(dl, list_r, g_ckm.scroll, ckm_content_h(L))
			i += int(g_ckm.scroll / CKM_ROW_H)
		}
		row := ckm_row(L, i)
		ir := ckm_item_rect(popup, L, i)
		rov := roving == i
		if rov {
			if !skin_draw_menu_row(dl, ir, th, true, 8.0) do draw_rect(dl, ir, th.hover_fill, 8.0)
		}
		cy := ir.y + ir.h * 0.5
		sel := ckm_row_on(app, row)
		icol := rov ? skin_selection_fg(th, true, th.text) : (sel ? th.text : th.text_muted)
		lbl, detail := ckm_row_text(app, row)
		tx := ir.x + ckm_text_x()
		dot := Color{}
		switch row.kind {
		case .Machine:
			draw_ui_icon(dl, row.idx == 0 ? .Laptop : .Server, ir.x + 15, cy, 12.5, icol)
			if row.idx == 0 do break
			if st := remote_host_state(lbl); !remote_state_quiet(st) {
				// The link state as a dot, like session status; the words are in the tooltip.
				dot = remote_state_color(st, th)
				tip_hov(rect_contains(ir, mx, my), ir, remote_host_tip(app, lbl), "", 700 + row.idx)
			}
		case .Cloud:
			draw_ui_icon(dl, .Cloud, ir.x + 15, cy, 12.5, icol)
		case .Found, .Connect_Host:
			draw_plus_icon(dl, ir.x + 15, cy, icol, 3.8)
		case .Sandbox:
			draw_ui_icon(dl, .Package, ir.x + 15, cy, 12.5, icol)
		case .Checkout: // names only, on the same left edge as the search text and the label
		}
		avail := max(16.0, ir.x + ir.w - (sel ? f32(28) : f32(8)) - tx)
		lw := min(measure_text(lbl, 12.5, .Regular) + 1, len(detail) > 0 ? avail * 0.62 : avail)
		tcol := rov ? skin_selection_fg(th, true, th.text) : (sel ? th.text : th.text_secondary)
		dcol := rov ? skin_selection_sub_fg(th, true, th.text_muted) : th.text_muted
		draw_text_ellipsized(dl, lbl, tx, ir, lw, 12.5, tcol, .Regular)
		if dw := avail - lw - 10; len(detail) > 0 && dw > 24 do draw_text_ellipsized(dl, detail, tx + lw + 10, ir, dw, 11.0, dcol, .Regular)
		if dot.a > 0 do draw_rect(dl, Rect{tx + lw + 8, cy - 3, 6, 6}, dot, 3)
		if sel do draw_check_icon(dl, ir.x + ir.w - 14, cy, rov ? skin_selection_fg(th, true, th.text_secondary) : th.text_secondary)
	}
}

// Machines have an icon each; branches are all the same kind of thing and have none.
@(private = "file")
ckm_text_x :: proc() -> f32 {
	return g_ckm.menu == .Machine ? 28 : 8
}

ckm_row_text :: proc(app: ^App_State, row: Ckm_Row) -> (label, detail: string) {
	switch row.kind {
	case .Machine:
		return row.idx == 0 ? rtr(app.locale, .This_Mac) : g_remote.hosts[row.idx - 1].name, ""
	case .Cloud:
		return rtr(app.locale, .Cloud), "Claude"
	case .Found:
		return strings.concatenate({rtr(app.locale, .Connect_To), " ", ssh_found_name(row.idx)}, context.temp_allocator), ""
	case .Connect_Host:
		return rtr(app.locale, .Connect_Host), ""
	case .Sandbox:
		p := &g_sandbox.cfg.profiles[row.idx]
		detail = sandbox_runtime_name(p.runtime)
		if !p.allow_network do detail = fmt.tprintf("%s · %s", detail, sbtr(app.locale, .Offline))
		return p.name, detail
	case .Checkout:
		if row.idx == 0 do return tr(app.locale, .Checkout_This_Folder), checkout_current_branch(&app.checkout)
		return checkout_branch_at(&app.checkout, row.idx - 1), ""
	}
	return
}

// As wide as its longest row with a checkmark, so short names don't sit in an empty box. Measuring
// a name for the first time is slow, so this runs once per opening and only on the four branches
// with the most letters; a wider one among the rest gets an ellipsis.
@(private = "file")
ckm_width :: proc(app: ^App_State, L: ^Ckm_Layout) -> f32 {
	w: f32
	for row in L.rows[:L.fixed] {
		lbl, detail := ckm_row_text(app, row)
		rw := measure_text(lbl, 12.5, .Regular) + 1
		if len(detail) > 0 do rw = max(rw + measure_text(detail, 11.0, .Regular) + 11, rw / 0.62) // the name gives way past that share
		w = max(w, rw)
	}
	if L.count > L.fixed {
		longest: [4]string
		for b in app.checkout.branches {
			for &l, i in longest do if len(b) > len(l) {
				copy(longest[i + 1:], longest[i:3])
				l = b
				break
			}
		}
		for l in longest do if len(l) > 0 do w = max(w, measure_text(l, 12.5, .Regular) + 1)
	}
	return clamp(w + ckm_text_x() + 28 + 12, CKM_MIN_W, CKM_MAX_W)
}

// The pill the menu hangs from.
ckm_pill :: proc(lg: ^Launchpad_Geom) -> Rect {
	return g_ckm.menu == .Machine ? lg.machine_pill_r : lg.checkout_pill_r
}

ckm_popup_rect :: proc(app: ^App_State, pill: Rect, width, height: f32) -> (Rect, Ckm_Layout) {
	L := ckm_layout(app, height - 64.0)
	all := len(L.query) > 0 ? ckm_layout(app, height - 64.0, true) : L
	// Searching shortens the list but leaves the menu, and the field being typed in, where they are.
	r := anchor_popup(pill, g_ckm.w, min(height - 64.0, all.height), width, height)
	r.h = min(r.h, L.height)
	return r, L
}

ckm_open :: proc(app: ^App_State, menu: Ckm_Menu, pill: Rect, width, height: f32) {
	g_ckm.menu = menu
	if menu == .Branch && app.checkout.loaded_path_len > 0 {
		path := strings.clone(string(app.checkout.loaded_path_buf[:app.checkout.loaded_path_len]), context.temp_allocator)
		checkout_sync_for_path(&app.checkout, path, true)
	}
	if menu == .Machine do sandbox_probe_async()
	field_clear(&g_ckm.field)
	g_ckm.scroll = 0
	fresh := ckm_layout(app)
	g_ckm.w = ckm_width(app, &fresh)
	pr, L := ckm_popup_rect(app, pill, width, height)
	cur := ckm_initial_index(app, &L)
	ckm_follow(&L, cur)
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id = ID_CHECKOUT_MENU, kind = .Dropdown,
		bounds = pr, trigger_bounds = pill,
		initial_focus_id = L.search ? ID_CHECKOUT_FILTER : ID_NONE,
		roving_count = i32(L.count), roving_index = i32(cur),
	}) {
		trigger_overlay_entrance(app)
	}
}

// The new chat's host and its checkout there, when the machine pill names a host.
remote_chat_target_new :: proc(app: ^App_State) -> Remote_Chat_Target {
	hi := ckm_host()
	if hi < 0 do return {}
	st, path, _ := ckm_remote_clone(app)
	return Remote_Chat_Target{
		host       = g_remote.hosts[hi].name,
		remote_cwd = st == .Found ? path : "",
		origin     = ckm_project_origin(app),
	}
}
