package diri

// ⌘T checkout menu with machines ("Run on"): a top section picks where the session
// runs (This Mac, each host, "Connect a host…"); the checkout section below applies to that
// machine. On this Mac: Local / New worktree / branches as before. On a host: its clone of the
// same repo (found by origin URL) and the branch it is on, or "Not on forge" when the host has no
// clone. Sessions then start in that clone. The trigger reads "forge · main".
//
// Layout: one list of selectable rows (keyboard roving uses the same indices) with a section
// label above the machines and dividers between groups.

import "core:fmt"
import "core:strings"

CKM_ROW_H :: f32(30)
CKM_NOTICE_H :: f32(40)
CKM_LABEL_H :: f32(24)
CKM_SEP_H :: f32(7)
CKM_PAD :: f32(6)

Ckm_Kind :: enum u8 {
	Machine, // idx 0 = this Mac, i+1 = hosts[i]
	Connect_Host,
	Checkout, // idx = execute_checkout_menu_choice index
	Sandbox_Mode,
	Sandbox_Profile,  // idx = profile index in g_sandbox.cfg.profiles
	Sandbox_Notice,   // non-interactive install hint when no runtime is installed
	Sandbox_Settings, // opens Settings › Sandboxes
	Remote_Clone,
}

Ckm_Row :: struct {
	kind: Ckm_Kind,
	idx:  int,
	y:    f32, // offset from the popup top
	h:    f32,
}

CKM_MAX :: 64

Ckm_Layout :: struct {
	rows:    [CKM_MAX]Ckm_Row,
	count:   int,
	height:  f32,
	label_y: f32,
	seps:    [6]f32,
	nseps:   int,
}

@(private = "file")
ckm_push :: proc(L: ^Ckm_Layout, kind: Ckm_Kind, idx: int, y: ^f32, h: f32 = CKM_ROW_H) {
	if L.count >= CKM_MAX do return
	L.rows[L.count] = Ckm_Row{kind, idx, y^, h}
	L.count += 1
	y^ += h
}

@(private = "file")
ckm_sep :: proc(L: ^Ckm_Layout, y: ^f32) {
	if L.nseps < len(L.seps) {
		L.seps[L.nseps] = y^ + CKM_SEP_H * 0.5 - 2
		L.nseps += 1
	}
	y^ += CKM_SEP_H
}

ckm_host :: proc() -> int {
	m := g_remote.machine
	return m > 0 && m <= len(g_remote.hosts) ? m - 1 : -1
}

ckm_layout :: proc(app: ^App_State) -> (L: Ckm_Layout) {
	y := CKM_PAD
	L.label_y = y
	y += CKM_LABEL_H
	ckm_push(&L, .Machine, 0, &y)
	for _, i in g_remote.hosts do ckm_push(&L, .Machine, i + 1, &y)
	ckm_push(&L, .Connect_Host, 0, &y)
	ckm_sep(&L, &y)
	if ckm_host() < 0 {
		ckm_push(&L, .Checkout, 0, &y)
		ckm_push(&L, .Checkout, 1, &y)
		if sandbox_platform_supported() {
			ckm_push(&L, .Sandbox_Mode, 0, &y)
		}
		if app.checkout.mode == .Sandbox && sandbox_platform_supported() {
			sandbox_ensure_loaded()
			ckm_sep(&L, &y)
			if sandbox_any_runtime_installed() {
				for _, pi in g_sandbox.cfg.profiles {
					ckm_push(&L, .Sandbox_Profile, pi, &y)
				}
			} else {
				ckm_push(&L, .Sandbox_Notice, 0, &y, CKM_NOTICE_H)
				ckm_push(&L, .Sandbox_Settings, 0, &y)
			}
		}
		if app.checkout.branch_count > 0 do ckm_sep(&L, &y)
		for b in 0 ..< app.checkout.branch_count do ckm_push(&L, .Checkout, 2 + b, &y)
	} else {
		ckm_push(&L, .Remote_Clone, 0, &y)
	}
	L.height = y + CKM_PAD
	return
}

ckm_item_rect :: proc(popup: Rect, L: ^Ckm_Layout, i: int) -> Rect {
	if i < 0 || i >= L.count do return {}
	rh := L.rows[i].h > 0 ? L.rows[i].h : CKM_ROW_H
	return Rect{popup.x + 6, popup.y + L.rows[i].y, popup.w - 12, rh - 2}
}

// Roving index that opens on the current choice (the checkout row, as before).
ckm_initial_index :: proc(app: ^App_State, L: ^Ckm_Layout) -> int {
	for r, i in L.rows[:L.count] {
		#partial switch r.kind {
		case .Checkout:
			if app.checkout.mode != .Sandbox && r.idx == (app.checkout.mode == .New_Worktree ? 1 : 0) do return i
		case .Sandbox_Mode:
			if app.checkout.mode == .Sandbox do return i
		case .Remote_Clone:
			return i
		}
	}
	return 0
}

@(private = "file")
ckm_project_origin :: proc(app: ^App_State) -> string {
	return remote_project_origin(string(app.checkout.loaded_path_buf[:app.checkout.loaded_path_len]))
}

// The selected host's clone of this project. Asks the host once (cached per link).
ckm_remote_clone :: proc(app: ^App_State) -> (state: Remote_Repo_State, path, branch: string) {
	hi := ckm_host()
	if hi < 0 do return .Missing, "", ""
	return remote_repo_lookup(g_remote.conns[hi], ckm_project_origin(app))
}

// Executes row i. Returns true when the menu should stay open (a machine was picked: the
// checkout section below now applies to it).
ckm_execute :: proc(app: ^App_State, L: ^Ckm_Layout, i: int) -> (keep_open: bool) {
	if i < 0 || i >= L.count do return false
	r := L.rows[i]
	switch r.kind {
	case .Machine:
		g_remote.machine = r.idx
		if r.idx > 0 do _, _, _ = ckm_remote_clone(app) // start the lookup now
		return true
	case .Connect_Host:
		remote_palette_enter(app)
	case .Checkout:
		execute_checkout_menu_choice(app, r.idx)
	case .Sandbox_Mode:
		checkout_select_sandbox(&app.checkout)
		sandbox_probe_async()
		return true
	case .Sandbox_Profile:
		sandbox_ensure_loaded()
		if r.idx >= 0 && r.idx < len(g_sandbox.cfg.profiles) {
			p := &g_sandbox.cfg.profiles[r.idx]
			if sandbox_runtime_installed(p.runtime) {
				_ = sandbox_select_profile(&g_sandbox.cfg, p.id)
				sandbox_save_global()
			} else {
				g_sandbox.pending_open_tab = true
			}
		}
	case .Sandbox_Notice:
		return true
	case .Sandbox_Settings:
		g_sandbox.pending_open_tab = true
	case .Remote_Clone:
	}
	return false
}

@(private = "file")
ckm_short_path :: proc(p: string) -> string {
	// /home/<user>/src/diri and /Users/<user>/src/diri read as ~/src/diri.
	for pre in ([]string{"/home/", "/Users/"}) {
		if strings.has_prefix(p, pre) {
			rest := p[len(pre):]
			if k := strings.index_byte(rest, '/'); k >= 0 do return strings.concatenate({"~", rest[k:]}, context.temp_allocator)
			return "~"
		}
	}
	if p == "/root" do return "~"
	if strings.has_prefix(p, "/root/") do return strings.concatenate({"~", p[5:]}, context.temp_allocator)
	return p
}

ckm_draw :: proc(dl: ^Draw_List, app: ^App_State, popup: Rect, L: ^Ckm_Layout, roving: int, th: ^Theme, mx, my: f32) {
	loc := app.locale
	lr := Rect{popup.x + 14, popup.y + L.label_y, popup.w - 28, CKM_LABEL_H}
	draw_text_ellipsized(dl, rtr(loc, .Run_On), lr.x, lr, lr.w, 11.0, th.text_muted, .Medium)
	for k in 0 ..< L.nseps {
		draw_rect(dl, Rect{popup.x + 10, popup.y + L.seps[k], popup.w - 20, 1}, th.border)
	}
	cur_br := checkout_selected_branch(&app.checkout)
	hi := ckm_host()
	for row, i in L.rows[:L.count] {
		ir := ckm_item_rect(popup, L, i)
		rov := roving == i && row.kind != .Sandbox_Notice
		if rov do draw_rect(dl, ir, th.hover_fill, 8.0)
		cy := ir.y + ir.h * 0.5
		lbl := ""
		detail := ""
		detail_right := false
		dcol := th.text_muted
		sel := false
		dim := false
		switch row.kind {
		case .Machine:
			if row.idx == 0 {
				lbl = rtr(loc, .This_Mac)
				sel = g_remote.machine == 0
				draw_ui_icon(dl, .Laptop, ir.x + 15, cy, 12.5, (sel || rov) ? th.text : th.text_muted)
			} else {
				name := g_remote.hosts[row.idx - 1].name
				lbl = name
				sel = g_remote.machine == row.idx
				st := remote_host_state(name)
				icol := (sel || rov) ? th.text : th.text_muted
				draw_ui_icon(dl, .Server, ir.x + 15, cy, 12.5, icol)
				if !remote_state_quiet(st) {
					// The link state as a dot, like session status; the words are in the tooltip.
					dx := ir.x + ir.w - (sel ? 32 : 14)
					draw_rect(dl, Rect{dx - 3, cy - 3, 6, 6}, remote_state_color(st, th), 3)
					tip_hov(rect_contains(ir, mx, my), ir, remote_host_tip(app, name), "", 700 + row.idx)
				}
			}
		case .Connect_Host:
			lbl = rtr(loc, .Connect_Host)
			draw_plus_icon(dl, ir.x + 15, cy, rov ? th.text : th.text_muted, 3.8)
		case .Checkout:
			if row.idx == 0 {
				lbl = tr(loc, .Checkout_Local)
				sel = app.checkout.mode == .Local
				draw_files_icon(dl, ir.x + 15, cy, (sel || rov) ? th.text : th.text_muted, 12.5)
			} else if row.idx == 1 {
				lbl = tr(loc, .Checkout_New_Worktree)
				sel = app.checkout.mode == .New_Worktree
				draw_ui_icon(dl, .Git_Branch_02, ir.x + 15, cy, 12.5, sel ? th.status_active : ((sel || rov) ? th.text : th.text_muted))
			} else {
				lbl = checkout_branch_at(&app.checkout, row.idx - 2)
				sel = lbl == cur_br
				if lbl == checkout_current_branch(&app.checkout) {
					detail = tr(loc, .Checkout_Branch_Current)
					detail_right = true
				} else if lbl == checkout_default_branch(&app.checkout) {
					detail = tr(loc, .Checkout_Branch_Default)
					detail_right = true
				}
				draw_ui_icon(dl, .Git_Branch_02, ir.x + 15, cy, 12.5, (sel || rov) ? th.text : th.text_muted)
			}
		case .Sandbox_Mode:
			lbl = sbtr(loc, .Mode_Sandbox)
			sel = app.checkout.mode == .Sandbox
			draw_ui_icon(dl, .Package, ir.x + 15, cy, 12.5, sel ? th.status_active : ((sel || rov) ? th.text : th.text_muted))
		case .Sandbox_Profile:
			sandbox_ensure_loaded()
			if row.idx >= 0 && row.idx < len(g_sandbox.cfg.profiles) {
				p := &g_sandbox.cfg.profiles[row.idx]
				rt_ok := sandbox_runtime_installed(p.runtime)
				lbl = fmt.tprintf("%s · %s", sandbox_runtime_name(p.runtime), p.image)
				sel = rt_ok && g_sandbox.cfg.selected_profile == p.id
				dim = !rt_ok
				if !rt_ok {
					detail = sbtr(loc, .Not_Installed)
					detail_right = true
				} else if !p.allow_network {
					detail = sbtr(loc, .Offline)
					detail_right = true
				}
				ic := p.runtime == .Apple_Container ? UI_Icon.Package : UI_Icon.Laptop
				draw_ui_icon(dl, ic, ir.x + 15, cy, 12.0, dim ? th.text_muted : ((sel || rov) ? th.text : th.text_muted))
			}
		case .Sandbox_Notice:
			msg := sbtr(loc, .Install_Hint)
			pad_x := ir.x + 8
			max_w := max(40.0, ir.w - 16)
			// Draw cleanly across 2 wrapped lines so nothing clips or truncates.
			line1, line2 := ckm_wrap_two_lines(msg, max_w, 11.5)
			if len(line2) > 0 {
				draw_text_ellipsized(dl, line1, pad_x, Rect{pad_x, ir.y + 3, max_w, 16}, max_w, 11.5, th.text_muted, .Regular)
				draw_text_ellipsized(dl, line2, pad_x, Rect{pad_x, ir.y + 19, max_w, 16}, max_w, 11.5, th.text_muted, .Regular)
			} else {
				draw_text_ellipsized(dl, line1, pad_x, ir, max_w, 11.5, th.text_muted, .Regular)
			}
			continue
		case .Sandbox_Settings:
			lbl = sbtr(loc, .Settings_Link)
			draw_ui_icon(dl, .Settings_01, ir.x + 15, cy, 12.0, rov ? th.text : th.text_muted)
			draw_ui_icon(dl, .Chevron_Right, ir.x + ir.w - 14, cy, 11.0, rov ? th.text : th.text_muted)
		case .Remote_Clone:
			host := hi >= 0 ? g_remote.hosts[hi].name : ""
			st, path, branch := ckm_remote_clone(app)
			switch st {
			case .Found:
				lbl = ckm_short_path(path)
				detail = branch
				sel = true
			case .Pending:
				lbl = fmt.tprintf(rtr(loc, .Looking_On), host)
				dim = true
			case .Missing:
				lbl = fmt.tprintf(rtr(loc, .Not_On), host)
				dim = true
			}
			draw_files_icon(dl, ir.x + 15, cy, dim ? th.text_muted : th.text, 12.5)
		}
		tcol := dim ? th.text_muted : ((sel || rov) ? th.text : th.text_secondary)
		right := ir.x + ir.w - ((sel || detail_right) ? 30 : 10)
		lw := measure_text(lbl, 12.5, .Regular)
		dtw := len(detail) > 0 ? measure_text(detail, 11.0, .Regular) : 0
		dw := dtw > 0 ? dtw + 10 : 0
		maxw := max(16.0, right - (ir.x + 28) - dw)
		draw_text_ellipsized(dl, lbl, ir.x + 28, ir, maxw, 12.5, tcol, .Regular)
		if dtw > 0 {
			dx := detail_right ? max(ir.x + 28 + maxw + 8, right - dtw) : (ir.x + 28 + min(lw, maxw) + 10)
			draw_text_ellipsized(dl, detail, dx, ir, max(0, right - dx), 11.0, dcol, .Regular)
		}
		if sel do draw_check_icon(dl, ir.x + ir.w - 14, cy, th.text_secondary)
	}
}

// Trigger label: "Local · main" on this Mac, "forge · main" on a host.
ckm_pill_label :: proc(app: ^App_State, buf: []u8) -> string {
	hi := ckm_host()
	if hi < 0 do return checkout_pill_label(&app.checkout, app.locale, buf)
	name := g_remote.hosts[hi].name
	st, _, branch := ckm_remote_clone(app)
	if st == .Found && len(branch) > 0 do return fmt.bprintf(buf, "%s · %s", name, branch)
	return fmt.bprintf(buf, "%s", name)
}

ckm_pill_icon :: proc(app: ^App_State = nil) -> UI_Icon {
	if ckm_host() >= 0 do return .Server
	if app != nil && app.checkout.mode == .Sandbox do return .Package
	return .Git_Branch_02
}

@(private = "file")
ckm_wrap_two_lines :: proc(s: string, max_w, pt: f32) -> (string, string) {
	if measure_text(s, pt, .Regular) <= max_w do return s, ""
	best := -1
	for i in 0 ..< len(s) {
		if s[i] == ' ' {
			if measure_text(s[:i], pt, .Regular) <= max_w do best = i
			else do break
		}
	}
	if best <= 0 || best + 1 >= len(s) do return s, ""
	return s[:best], strings.trim_left_space(s[best + 1:])
}

ckm_popup_rect :: proc(app: ^App_State, pill: Rect, width, height: f32) -> (Rect, Ckm_Layout) {
	L := ckm_layout(app)
	min_w: f32 = (app.checkout.mode == .Sandbox && ckm_host() < 0) ? 316.0 : 256.0
	return anchor_popup(pill, max(min_w, pill.w + 32.0), min(height - 64.0, L.height), width, height), L
}

// Opens (or reopens, after a machine pick) the checkout menu under its pill.
ckm_open :: proc(app: ^App_State, pill: Rect, width, height: f32, animate := true) {
	if ckm_host() < 0 && app.checkout.loaded_path_len > 0 {
		path := strings.clone(string(app.checkout.loaded_path_buf[:app.checkout.loaded_path_len]), context.temp_allocator)
		checkout_sync_for_path(&app.checkout, path, true)
	}
	if ckm_host() < 0 && sandbox_platform_supported() {
		sandbox_probe_async()
	}
	pr, L := ckm_popup_rect(app, pill, width, height)
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id = ID_CHECKOUT_MENU, kind = .Dropdown,
		bounds = pr, trigger_bounds = pill,
		roving_count = i32(L.count), roving_index = i32(ckm_initial_index(app, &L)),
	}) && animate {
		trigger_overlay_entrance(app)
	}
}

// The new chat's host and its checkout there, when "Run on" names a host.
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
