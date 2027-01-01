package diri

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"

// The header's top-right button and its popover. It holds only what applies to the focused
// session, in this order, each section shown only when it has something:
//   1. remote host (remote sessions only: where the files live)
//   2. branch, PR, Create PR, Changes (chats and terminals in a local git checkout)
//   3. Open in <editor>, Open in Finder (local sessions with a folder)
//   4. read this chat aloud (chats, unless reading aloud is off in Settings)
//   5. links found in the session
// The button's glyph says what the popover holds: branch when it shows a branch, else folder
// (or server for a remote session). With nothing to show, the button is hidden.

WS_POP_W :: 296.0
WS_POP_ROW :: 30.0 // editor / Finder / host rows
WS_POP_LINK_ROW :: 28.0
WS_POP_ART_ROW :: 26.0
WS_POP_APPROVE_ROW :: 30.0
WS_POP_GAP :: 9.0 // between sections, divider centred in it

Ws_Pop_Plan :: struct {
	changes: bool,
	host:    bool,
	git:     bool,
	editor:  bool,
	finder:  bool,
	files:   bool, // browse and edit the folder's files in the Files pane
	links:   bool,
	memory:  bool, // Claude's notes on the project; only when it has some
	process: bool, // running local agent process tree usage (proc_resources.odin)
}

// Pure: which sections the popover shows. Tested for every session kind.
ws_pop_plan :: proc(kind: Session_Kind, remote_host, cwd: string, is_git, has_editor: bool, links: int) -> (p: Ws_Pop_Plan) {
	p.links = links > 0
	if len(remote_host) > 0 {
		// The folder is on another machine: this Mac's editor, Finder and git cannot reach it.
		p.host = true
		return
	}
	if len(cwd) == 0 || kind == .Diff || kind == .Plugin do return
	p.git = is_git && (kind == .Chat || kind == .Terminal) // notes and browsers have no branch of their own
	p.changes = p.git
	p.editor = has_editor
	p.finder = true
	p.files = kind == .Chat || kind == .Terminal // the pane follows a session
	return
}

ws_pop_plan_any :: proc(p: Ws_Pop_Plan) -> bool {
	return p.host || p.git || p.changes || p.editor || p.finder || p.links || p.process
}

Ws_Pop :: struct {
	plan:          Ws_Pop_Plan,
	has_linked_pr: bool, // Store_Thread.pr is linked even when local git repo isn't probed
	host:          string,
	cwd:           string, // folder the editor / Finder / Changes rows act on
	host_r:        Rect,
	git_y:         f32,
	pr_r:          Rect,
	watch_pr_r:    Rect, // opt-in "Watch PR" switch row; zero when no open/draft PR on chat
	approve_r:     Rect,
	approve_shown: bool,
	pr_arts_hdr_r: Rect,
	pr_arts_y:     f32,
	pr_arts_vis:   int,
	pr_arts_total: int,
	create_r:      Rect,
	changes_r:     Rect,
	ed_r:          Rect,
	fi_r:          Rect,
	files_r:       Rect,
	memory_r:      Rect,
	proc_r:        Rect, // live process tree RSS / CPU row (only while running locally)
	proc_stop_r:   Rect, // Stop process row (only when runaway)
	proc_res:      Proc_Res_Sample,
	speak_r:       Rect, // zero when the switch does not apply
	links_y:       f32, // first link row
	link_vis:      int,
	link_total:    int,
	div_y:         [4]f32,
	div_n:         int,
	h:             f32,
}

ws_pop_pr_art_rect :: proc(p: ^Ws_Pop, x: f32, i: int) -> Rect {
	return Rect{x + 16, p.pr_arts_y + f32(i) * WS_POP_ART_ROW, WS_POP_W - 24, 24.0}
}

@(private = "file")
ws_pop_approve_visible :: proc(wi: ^Workspace_Inspect_State) -> bool {
	if !wi.has_pr do return false
	if ws_pr_can_approve(wi) do return true
	url := string(wi.pr_url_buf[:wi.pr_url_len])
	if pr_approve_url(&g_pr_approve) == url && g_pr_approve.pr_number == wi.pr_number {
		return g_pr_approve.stage == .Submitting || g_pr_approve.stage == .Approved || g_pr_approve.stage == .Failed
	}
	return false
}

@(private = "file")
ws_pop_approve_label :: proc(stage: Pr_Approve_Stage) -> string {
	switch stage {
	case .Idle:       return "Approve"
	case .Armed:      return "Confirm approve?"
	case .Submitting: return "Approving…"
	case .Approved:   return "Approved"
	case .Failed:     return "Retry approve"
	}
	return "Approve"
}

// Per frame, no I/O: reads cached inspect results and the session's known cwd.
ws_pop_build :: proc(app: ^App_State, x, y: f32, link_vis, link_total: int) -> (p: Ws_Pop) {
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return
	a := &app.agents[app.active_agent]
	wi := &app.ws_inspect
	p.host = remote_agent_host(a)
	p.cwd = active_session_cwd(app)
	if (row_kind(a) == .Chat || row_kind(a) == .Terminal) && wi.cwd_len > 0 && !wi.pr_only && len(p.host) == 0 {
		p.cwd = string(wi.cwd_buf[:wi.cwd_len]) // the thread's own worktree (pr_tracking.odin)
	}
	p.link_vis, p.link_total = link_vis, link_total
	p.plan = ws_pop_plan(row_kind(a), p.host, p.cwd, wi.is_git_repo, wi.editor_app_len > 0 || wi.editor_id_len > 0, link_vis)
	if p.plan.files && !p.plan.git && (wi.changes == .Parent || wi.changes == .Failed) && changes_source(app,app.active_agent,p.cwd) do p.plan.changes = true
	p.plan.memory = p.plan.files && wi.memory_len > 0
	if pr, has_pr := app_active_proc_res(app); has_pr {
		p.plan.process = true
		p.proc_res = pr
	}
	if !p.plan.changes && row_kind(a) == .Chat {
		if st := app_store_thread_for_agent(app, app.active_agent); st != nil && pr_link_has(&st.pr) {
			p.has_linked_pr = true
		}
	}

	cy := y + 6.0
	section :: proc(p: ^Ws_Pop, cy: ^f32, top: f32) {
		if cy^ > top + 6.0 && p.div_n < len(p.div_y) {
			p.div_y[p.div_n] = cy^ + WS_POP_GAP * 0.5 - 0.5
			p.div_n += 1
			cy^ += WS_POP_GAP
		}
	}
	row :: proc(x, y: f32) -> Rect {return Rect{x + 8, y, WS_POP_W - 16, 28}}
	if p.plan.host {
		section(&p, &cy, y)
		p.host_r = row(x, cy)
		cy += WS_POP_ROW
	}
	if p.has_linked_pr {
		section(&p, &cy, y)
		p.pr_r = Rect{x + 8, cy, WS_POP_W - 16, 46}
		cy += WS_PR_ROW_H
		if st := app_store_thread_for_agent(app, app.active_agent); st != nil && pr_link_is_active(&st.pr) {
			p.watch_pr_r = Rect{x + 8, cy, WS_POP_W - 16, 28}
			cy += WS_POP_ROW
		}
	}
	if p.plan.changes {
		section(&p, &cy, y)
		p.git_y = cy
		pr_h, cr_h, ry := f32(0), f32(0), cy
		if p.plan.git {
			pr_h, cr_h, _ = ws_git_rows(wi)
			ry += WS_ROW_H
		}
		if pr_h > 0 {
			pr_approve_sync_pr(&g_pr_approve, string(wi.pr_url_buf[:wi.pr_url_len]), wi.pr_number)
			p.pr_r = Rect{x + 8, ry, WS_POP_W - 16, 46}
			ry += pr_h
			if row_kind(a) == .Chat {
				if st := app_store_thread_for_agent(app, app.active_agent); st != nil && pr_link_has(&st.pr) && pr_link_is_active(&st.pr) {
					p.watch_pr_r = Rect{x + 8, ry, WS_POP_W - 16, 28}
					ry += WS_POP_ROW
				}
			}
			if ws_pop_approve_visible(wi) {
				p.approve_shown = true
				lbl := ws_pop_approve_label(g_pr_approve.stage)
				bw := measure_text(lbl, 11.5, .Medium) + (g_pr_approve.stage == .Submitting ? 18.0 : 30.0)
				bw = clamp(bw, 76.0, WS_POP_W - 48.0)
				p.approve_r = Rect{x + 36, ry + 1, bw, 24.0}
				ry += WS_POP_APPROVE_ROW
			}
			pr_arts := pr_artifacts_for_pr(wi)
			if len(pr_arts) > 0 {
				p.pr_arts_total = len(pr_arts)
				p.pr_arts_hdr_r = Rect{x + 8, ry, WS_POP_W - 16, 26.0}
				ry += 28.0
				if g_pr_art_expanded {
					p.pr_arts_y = ry
					p.pr_arts_vis = min(len(pr_arts), 5)
					ry += f32(p.pr_arts_vis) * WS_POP_ART_ROW + 2.0
				}
			}
		}
		if cr_h > 0 {
			p.create_r = Rect{x + 8, ry, WS_POP_W - 16, 28}
			ry += cr_h
		}
		p.changes_r = Rect{x + 8, ry, WS_POP_W - 16, 28}
		cy = ry + WS_ROW_H
	}
	if p.plan.editor || p.plan.finder {
		section(&p, &cy, y)
		if p.plan.editor {
			p.ed_r = row(x, cy)
			cy += WS_POP_ROW
		}
		if p.plan.finder {
			p.fi_r = row(x, cy)
			cy += WS_POP_ROW
		}
		if p.plan.files {
			p.files_r = row(x, cy)
			cy += WS_POP_ROW
		}
		if p.plan.memory {
			p.memory_r = row(x, cy)
			cy += WS_POP_ROW
		}
	}
	if p.plan.process {
		section(&p, &cy, y)
		p.proc_r = row(x, cy)
		cy += WS_POP_ROW
		if p.proc_res.runaway {
			p.proc_stop_r = row(x, cy)
			cy += WS_POP_ROW
		}
	}
	// Never opens the popover by itself: the header shows no button just for this.
	if HAS_VOICE && row_kind(a) == .Chat && a.id_len > 0 && app.voice.speak_mode != .Off && ws_pop_plan_any(p.plan) {
		section(&p, &cy, y)
		p.speak_r = row(x, cy)
		cy += WS_POP_ROW
	}
	if p.plan.links {
		section(&p, &cy, y)
		cy += 24.0 // "Links" label
		p.links_y = cy
		cy += f32(link_vis) * WS_POP_LINK_ROW
	}
	p.h = cy - y + 4.0
	return
}

ws_pop_link_rect :: proc(p: ^Ws_Pop, x: f32, i: int) -> Rect {
	return Rect{x + 8, p.links_y + f32(i) * WS_POP_LINK_ROW, WS_POP_W - 16, 26.0}
}

// Header button: hidden when the popover would be empty.
ws_pop_button_shown :: proc(app: ^App_State) -> bool {
	p := ws_pop_build(app, 0, 0, 0, 0)
	return ws_pop_plan_any(p.plan) || p.has_linked_pr
}

WS_POP_TIP_FOLDER := [Locale]string{
	.EN = "Open folder",
	.ES = "Abrir carpeta",
	.ZH = "打开文件夹",
	.JA = "フォルダを開く",
	.KO = "폴더 열기",
}

ws_pop_draw_button :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, hov, open: bool, links: int, th: ^Theme) {
	p := ws_pop_build(app, 0, 0, links, links)
	if !ws_pop_plan_any(p.plan) do return
	br := rect_inset(r, 2.0)
	is_classic := theme_skin(th).chrome_material == .Classic_Bevel
	if is_classic do br = skin_classic_titlebar_btn_rect(r, align_right = true)
	if !skin_draw_button(dl, br, 6.0, th, .Toolbar_Icon, hov, open, -1.0) {
		if hov || open do draw_rect(dl, r, th.hover_fill, 7.0)
	}
	col := is_classic ? rgba_hex(0x000000) : ((hov || open || theme_skin(th).button_style != .Flat) ? skin_titlebar_fg(th, th.text) : skin_titlebar_fg(th, th.text_muted))
	icon := UI_Icon.Folder
	tip := WS_POP_TIP_FOLDER[app.locale]
	if p.plan.git {
		icon = .Git_Branch_02
		tip = tr(app.locale, .Tip_Workspace)
	} else if p.plan.host {
		icon = .Server
		tip = remote_host_tip(app, p.host)
	} else if p.plan.process {
		icon = p.proc_res.runaway ? .Alert_Circle : .Activity
		tip = "Session process"
	}
	tip_buf: [64]u8
	if p.plan.process && p.proc_res.runaway {
		cbuf: [32]u8
		cue := proc_res_format_runaway_cue(p.proc_res.rss_bytes, p.proc_res.cpu_pct, p.proc_res.runaway_kind, cbuf[:])
		tip = fmt.bprintf(tip_buf[:], "%s (%s)", proc_res_row_label(p.proc_res.runaway_kind), cue)
		if !is_classic {
			col = (p.proc_res.runaway_kind == .Rss || p.proc_res.runaway_kind == .Both) ? skin_danger() : rgba_hex(0xF59E0B)
		}
	}
	icx := is_classic ? (br.x + br.w * 0.5) : (r.x + r.w * 0.5)
	icy := is_classic ? (br.y + br.h * 0.5) : (r.y + r.h * 0.5)
	draw_ui_icon(dl, icon, icx, icy, is_classic ? 12.0 : 15.0, col)
	tip_hov(hov && !open, r, tip)
	wi := &app.ws_inspect
	if (p.plan.process && p.proc_res.runaway) || links > 0 || (p.plan.git && (wi.has_pr || wi.additions > 0 || wi.deletions > 0)) {
		dot_col := th.status_active
		if p.plan.process && p.proc_res.runaway {
			dot_col = (p.proc_res.runaway_kind == .Rss || p.proc_res.runaway_kind == .Both) ? skin_danger() : rgba_hex(0xF59E0B)
		} else if p.plan.git && wi.pr_checks_failed > 0 {
			dot_col = skin_danger()
		}
		draw_rect(dl, Rect{r.x + r.w - 7.5, r.y + 4.5, 4.5, 4.5}, dot_col, 2.25)
	}
}

ws_pop_draw :: proc(dl: ^Draw_List, app: ^App_State, p: ^Ws_Pop, pr: Rect, arts: []Captured_Artifact, th: ^Theme, mx, my: f32) {
	x := pr.x
	wi := &app.ws_inspect
	for i in 0 ..< p.div_n do draw_rect(dl, Rect{x + 12, p.div_y[i], pr.w - 24, 1.0}, th.border)

	if p.plan.host {
		r := p.host_r
		draw_ui_icon(dl, .Server, r.x + 14, r.y + 14, 13.0, th.text_muted)
		hw := min(measure_text(p.host, 12.5, .Regular), r.w * 0.5)
		draw_text_ellipsized(dl, p.host, r.x + 28, r, hw, 12.5, th.text, .Regular)
		if len(p.cwd) > 0 {
			cx := r.x + 28 + hw + 8
			draw_text_ellipsized(dl, p.cwd, cx, r, r.x + r.w - 8 - cx, 11.5, th.text_muted, .Regular)
		}
	}

	if p.has_linked_pr && p.pr_r.h > 0 {
		if st := app_store_thread_for_agent(app, app.active_agent); st != nil && pr_link_has(&st.pr) {
			l := &st.pr
			r := p.pr_r
			pr_hov := rect_contains(r, mx, my)
			if pr_hov {
				if !skin_draw_menu_row(dl, r, th, true, 8.0) do draw_rect(dl, r, th.hover_fill, 8.0)
			}
			draw_agent_logo(dl, .GitHub, r.x + 14, r.y + 14, 13.0, pr_hov ? skin_selection_fg(th, true, agent_logo_tint(.GitHub, th)) : agent_logo_tint(.GitHub, th))
			nbuf: [160]u8
			pr_ttl := len(l.title) > 0 ? fmt.bprintf(nbuf[:], "#%d  %s", l.number, l.title) : fmt.bprintf(nbuf[:], "Pull request #%d", l.number)
			draw_text_ellipsized(dl, pr_ttl, r.x + 28, Rect{r.x, r.y + 2, r.w, 22}, r.w - 36, 12.0, pr_hov ? skin_selection_fg(th, true, th.text) : th.text, .Regular)
			sub_r := Rect{r.x + 28, r.y + 22, r.w - 36, 20}
			st_eff := l.state != .Unknown ? l.state : .Open
			sl := ws_pr_state_label(st_eff)
			sub_inv := pr_hov && skin_selection_inverts(th)
			draw_text_ellipsized(dl, sl, sub_r.x, sub_r, 60, 11.0, sub_inv ? skin_selection_sub_fg(th, true, th.text) : ws_pr_state_color(st_eff, th), .Regular)
			cx := sub_r.x + measure_text(sl, 11.0, .Regular) + 10.0
			chk_w := max(0, sub_r.x + sub_r.w - cx)
			switch l.checks {
			case .Failing:
				fbuf: [32]u8
				lbl := l.checks_failed > 0 ? fmt.bprintf(fbuf[:], "%d checks failed", l.checks_failed) : "Checks failing"
				draw_text_ellipsized(dl, lbl, cx, sub_r, chk_w, 11.0, sub_inv ? skin_selection_sub_fg(th, true, skin_danger()) : skin_danger(), .Regular)
			case .Pending:
				pbuf: [32]u8
				lbl := l.checks_pending > 0 ? fmt.bprintf(pbuf[:], "%d checks running", l.checks_pending) : "Checks running"
				draw_text_ellipsized(dl, lbl, cx, sub_r, chk_w, 11.0, sub_inv ? skin_selection_sub_fg(th, true, rgba_hex(0xF59E0B)) : rgba_hex(0xF59E0B), .Regular)
			case .Passing:
				draw_text_ellipsized(dl, "Checks passed", cx, sub_r, chk_w, 11.0, sub_inv ? skin_selection_sub_fg(th, true, th.status_active) : th.status_active, .Regular)
			case .None:
			}
			if p.watch_pr_r.h > 0 {
				wr := p.watch_pr_r
				whov := rect_contains(wr, mx, my)
				if whov {
					if !skin_draw_menu_row(dl, wr, th, true, 8.0) do draw_rect(dl, wr, th.hover_fill, 8.0)
				}
				draw_ui_icon(dl, .Eye, wr.x + 14, wr.y + 14, 13.0, whov ? skin_selection_fg(th, true, th.text) : th.text_muted)
				sw := Rect{wr.x + wr.w - 36, wr.y + 6, 28, 16}
				draw_text_ellipsized(dl, "Watch PR", wr.x + 28, wr, sw.x - wr.x - 36, 12.5, whov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Regular)
				draw_settings_switch(dl, sw, l.watch, whov, th)
			}
		}
	}

	if p.plan.git {
		gy := p.git_y
		br_r := Rect{x + 8, gy, pr.w - 16, 28}
		br_lbl := wi.detached ? "Detached HEAD" : string(wi.branch_buf[:wi.branch_len])
		draw_ui_icon(dl, .Git_Branch_02, br_r.x + 14, br_r.y + 14, 13.0, th.text_muted)
		wt := strings.contains(p.cwd, "/worktrees/")
		wt_w: f32 = wt ? measure_text("Worktree", 11.0, .Regular) + 12.0 : 0
		draw_text_ellipsized(dl, br_lbl, br_r.x + 28, br_r, br_r.w - 36 - wt_w, 12.5, th.text, .Regular)
		if wt do draw_text_right(dl, "Worktree", br_r, 8.0, 11.0, th.text_muted, .Regular)

		if p.pr_r.h > 0 {
			r := p.pr_r
			pr_hov := rect_contains(r, mx, my)
			if pr_hov {
				if !skin_draw_menu_row(dl, r, th, true, 8.0) do draw_rect(dl, r, th.hover_fill, 8.0)
			}
			draw_agent_logo(dl, .GitHub, r.x + 14, r.y + 14, 13.0, pr_hov ? skin_selection_fg(th, true, agent_logo_tint(.GitHub, th)) : agent_logo_tint(.GitHub, th))
			nbuf: [160]u8
			pr_ttl := fmt.bprintf(nbuf[:], "#%d  %s", wi.pr_number, string(wi.pr_title_buf[:wi.pr_title_len]))
			draw_text_ellipsized(dl, pr_ttl, r.x + 28, Rect{r.x, r.y + 2, r.w, 22}, r.w - 36, 12.0, pr_hov ? skin_selection_fg(th, true, th.text) : th.text, .Regular)
			sub_r := Rect{r.x + 28, r.y + 22, r.w - 36, 20}
			sl := ws_pr_state_label(wi.pr_state)
			sub_inv := pr_hov && skin_selection_inverts(th)
			draw_text_ellipsized(dl, sl, sub_r.x, sub_r, 60, 11.0, sub_inv ? skin_selection_sub_fg(th, true, th.text) : ws_pr_state_color(wi.pr_state, th), .Regular)
			cx := sub_r.x + measure_text(sl, 11.0, .Regular) + 10.0
			xbuf: [64]u8
			x_lbl, x_col := prt_pr_extra(wi, th, xbuf[:]) // review decision + mergeable
			x_w := len(x_lbl) > 0 ? measure_text(x_lbl, 11.0, .Regular) + 8.0 : 0
			if x_w > 0 do draw_text_right(dl, x_lbl, sub_r, 0, 11.0, sub_inv ? skin_selection_sub_fg(th, true, x_col) : x_col, .Regular)
			chk_w := min(130, sub_r.x + sub_r.w - x_w - cx)
			if wi.pr_checks_failed > 0 {
				fbuf: [32]u8
				draw_text_ellipsized(dl, fmt.bprintf(fbuf[:], "%d checks failed", wi.pr_checks_failed), cx, sub_r, chk_w, 11.0, sub_inv ? skin_selection_sub_fg(th, true, skin_danger()) : skin_danger(), .Regular)
			} else if wi.pr_checks_pend > 0 {
				pbuf: [32]u8
				draw_text_ellipsized(dl, fmt.bprintf(pbuf[:], "%d checks running", wi.pr_checks_pend), cx, sub_r, chk_w, 11.0, sub_inv ? skin_selection_sub_fg(th, true, rgba_hex(0xF59E0B)) : rgba_hex(0xF59E0B), .Regular)
			} else if wi.pr_checks_passed > 0 {
				draw_text_ellipsized(dl, "Checks passed", cx, sub_r, chk_w, 11.0, sub_inv ? skin_selection_sub_fg(th, true, th.status_active) : th.status_active, .Regular)
			}
		}

		if p.watch_pr_r.h > 0 {
			wr := p.watch_pr_r
			whov := rect_contains(wr, mx, my)
			if whov {
				if !skin_draw_menu_row(dl, wr, th, true, 8.0) do draw_rect(dl, wr, th.hover_fill, 8.0)
			}
			draw_ui_icon(dl, .Eye, wr.x + 14, wr.y + 14, 13.0, whov ? skin_selection_fg(th, true, th.text) : th.text_muted)
			sw := Rect{wr.x + wr.w - 36, wr.y + 6, 28, 16}
			draw_text_ellipsized(dl, "Watch PR", wr.x + 28, wr, sw.x - wr.x - 36, 12.5, whov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Regular)
			watching := false
			if st := app_store_thread_for_agent(app, app.active_agent); st != nil do watching = st.pr.watch
			draw_settings_switch(dl, sw, watching, whov, th)
		}

		if p.approve_shown {
			ar := p.approve_r
			st := g_pr_approve.stage
			lbl := ws_pop_approve_label(st)
			hov := rect_contains(ar, mx, my)
			switch st {
			case .Idle, .Failed:
				if !skin_draw_button(dl, ar, ar.h * 0.5, th, .Secondary, hov, false, -1.0) {
					fill := hov ? th.hover_fill : th.surfaces[3]
					bd := hov ? th.border_strong : th.border
					draw_rect(dl, ar, fill, 6.0, bd, 1.0)
				}
				col := (hov || theme_skin(th).button_style != .Flat) ? th.text : th.text_secondary
				draw_ui_icon(dl, .Check, ar.x + 11, ar.y + ar.h * 0.5, 11.5, col)
				draw_text_centered_y(dl, lbl, ar.x + 21, ar, 11.5, col, .Medium)
				if st == .Failed && g_pr_approve.err_len > 0 {
					ex := ar.x + ar.w + 8
					ew := pr.x + pr.w - 12 - ex
					if ew > 24 {
						draw_text_ellipsized(dl, string(g_pr_approve.err_buf[:g_pr_approve.err_len]), ex, ar, ew, 11.0, skin_danger(), .Regular)
					}
				}
			case .Armed:
				ac := th.dark ? th.status_active : rgba_hex(0x15803D)
				fill := Color{th.status_active[0], th.status_active[1], th.status_active[2], th.dark ? (hov ? 0.24 : 0.16) : (hov ? 0.18 : 0.12)}
				bd := Color{ac[0], ac[1], ac[2], th.dark ? 0.55 : 0.45}
				draw_rect(dl, ar, fill, 6.0, bd, 1.0)
				draw_ui_icon(dl, .Check, ar.x + 11, ar.y + ar.h * 0.5, 11.5, ac)
				draw_text_centered_y(dl, lbl, ar.x + 21, ar, 11.5, ac, .Medium)
			case .Submitting:
				draw_text_centered_y(dl, lbl, ar.x + 2, ar, 11.5, th.text_muted, .Regular)
			case .Approved:
				ac := th.dark ? th.status_active : rgba_hex(0x15803D)
				draw_ui_icon(dl, .Check, ar.x + 7, ar.y + ar.h * 0.5, 11.5, ac)
				draw_text_centered_y(dl, lbl, ar.x + 17, ar, 11.5, ac, .Medium)
			}
		}

		if p.pr_arts_total > 0 {
			hr := p.pr_arts_hdr_r
			hhov := rect_contains(hr, mx, my)
			if hhov {
				if !skin_draw_menu_row(dl, hr, th, true, 7.0) do draw_rect(dl, hr, th.hover_fill, 7.0)
			}
			draw_ui_icon(dl, .Package, hr.x + 14, hr.y + hr.h * 0.5, 12.5, hhov ? skin_selection_fg(th, true, th.text) : th.text_muted)
			draw_text_ellipsized(dl, "Artifacts", hr.x + 28, hr, 140, 12.0, hhov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Medium)
			cbuf: [16]u8
			cstr := fmt.bprintf(cbuf[:], "%d", p.pr_arts_total)
			draw_text_right(dl, cstr, hr, 24.0, 11.0, hhov ? skin_selection_fg(th, true, th.text_muted) : th.text_muted, .Regular)
			chev := g_pr_art_expanded ? UI_Icon.Chevron_Down : UI_Icon.Chevron_Right
			draw_ui_icon(dl, chev, hr.x + hr.w - 12, hr.y + hr.h * 0.5, 11.0, hhov ? skin_selection_fg(th, true, th.text_muted) : th.text_muted)

			if g_pr_art_expanded {
				pr_arts := pr_artifacts_for_pr(wi)
				for ai in 0 ..< min(p.pr_arts_vis, len(pr_arts)) {
					art := &pr_arts[ai]
					ar := ws_pop_pr_art_rect(p, x, ai)
					ahov := rect_contains(ar, mx, my)
					if ahov {
						if !skin_draw_menu_row(dl, ar, th, true, 6.0) do draw_rect(dl, ar, th.hover_fill, 6.0)
					}
					aicon := UI_Icon.File_06
					if art.kind == .Html do aicon = .Code_Brackets
					else if art.kind == .Other do aicon = .Package
					draw_ui_icon(dl, aicon, ar.x + 12, ar.y + ar.h * 0.5, 11.5, ahov ? skin_selection_fg(th, true, th.text) : th.text_muted)
					sbuf: [24]u8
					sstr := pr_artifact_format_size(art.size_bytes, sbuf[:])
					sw := len(sstr) > 0 ? measure_text(sstr, 11.0, .Regular) + 10.0 : 0
					if sw > 0 do draw_text_right(dl, sstr, ar, 6.0, 11.0, ahov ? skin_selection_fg(th, true, th.text_muted) : th.text_muted, .Regular)
					draw_text_ellipsized(dl, pr_artifact_name(art), ar.x + 24, ar, ar.w - 30 - sw, 11.5, ahov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Regular)
				}
			}
		}

		if p.create_r.h > 0 {
			r := p.create_r
			chov := rect_contains(r, mx, my)
			if chov {
				if !skin_draw_menu_row(dl, r, th, true, 8.0) do draw_rect(dl, r, th.hover_fill, 8.0)
			}
			draw_ui_icon(dl, .Git_Branch_02, r.x + 14, r.y + 14, 13.0, chov ? skin_selection_fg(th, true, th.text) : th.text_muted)
			draw_text_ellipsized(dl, "Create PR", r.x + 28, r, 90, 12.5, chov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Regular)
			abuf: [40]u8
			draw_text_right(dl, fmt.bprintf(abuf[:], "%d ahead", wi.ahead), r, 8.0, 11.0, chov ? skin_selection_fg(th, true, th.text_muted) : th.text_muted, .Regular)
		}

	}
	if p.plan.changes {
		ch_r := p.changes_r
		ch_hov := !wi.pr_only && rect_contains(ch_r, mx, my)
		if ch_hov {
			if !skin_draw_menu_row(dl, ch_r, th, true, 8.0) do draw_rect(dl, ch_r, th.hover_fill, 8.0)
		}
		draw_ui_icon(dl, .File_06, ch_r.x + 14, ch_r.y + 14, 13.0, ch_hov ? skin_selection_fg(th, true, th.text) : th.text_muted)
		draw_text_ellipsized(dl, "Changes", ch_r.x + 28, ch_r, 70, 12.5, ch_hov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Regular)
	}
	if p.plan.git {
		ch_r := p.changes_r
		basis_buf: [120]u8
		basis := wi.changes_vs_base ? fmt.bprintf(basis_buf[:], "vs %s", string(wi.base_buf[:wi.base_len])) : "uncommitted"
		if wi.session_only do basis = "in this session"
		if wi.pr_only do basis = fmt.bprintf(basis_buf[:], "in PR · vs %s", string(wi.base_buf[:wi.base_len]))
		if wi.untracked > 0 {
			ub: [160]u8
			basis = fmt.bprintf(ub[:], "%s · %d untracked", basis, wi.untracked)
		}
		// Counts own the right edge; the basis gets what is left, so a long base name or
		// untracked count ellipsizes instead of running under "+5685".
		stats_w: f32
		if wi.loading && wi.additions + wi.deletions == 0 {
			draw_text_right(dl, "…", ch_r, 6.0, 11.5, th.text_muted, .Regular)
			stats_w = measure_text("…", 11.5, .Regular)
		} else if wi.additions + wi.deletions == 0 {
			draw_text_right(dl, "None", ch_r, 6.0, 11.5, th.text_muted, .Regular)
			stats_w = measure_text("None", 11.5, .Regular)
		} else {
			dbuf: [24]u8
			abuf: [24]u8
			dstr := fmt.bprintf(dbuf[:], "-%d", wi.deletions)
			astr := fmt.bprintf(abuf[:], "+%d", wi.additions)
			dw := measure_text(dstr, 11.5, .Mono)
			draw_text_right(dl, dstr, ch_r, 6.0, 11.5, skin_danger(), .Mono)
			draw_text_right(dl, astr, ch_r, dw + 14.0, 11.5, th.status_active, .Mono)
			stats_w = dw + 8.0 + measure_text(astr, 11.5, .Mono)
		}
		basis_x := ch_r.x + 28 + measure_text("Changes", 12.5, .Regular) + 8.0
		basis_max := ch_r.x + ch_r.w - 6.0 - stats_w - 10.0 - basis_x
		if basis_max > 0 do draw_text_ellipsized(dl, basis, basis_x, ch_r, basis_max, 11.0, th.text_muted, .Regular)
	}

	if p.plan.editor {
		r := p.ed_r
		hov := rect_contains(r, mx, my)
		if hov {
			if !skin_draw_menu_row(dl, r, th, true, 8.0) do draw_rect(dl, r, th.hover_fill, 8.0)
		}
		draw_ui_icon(dl, .Code_Brackets, r.x + 14, r.y + 14, 13.0, hov ? skin_selection_fg(th, true, th.text) : th.text_muted)
		draw_text_ellipsized(dl, string(wi.editor_label_buf[:wi.editor_label_len]), r.x + 28, r, r.w - 38, 12.5, hov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Regular)
	}
	if p.plan.finder {
		r := p.fi_r
		hov := rect_contains(r, mx, my)
		if hov {
			if !skin_draw_menu_row(dl, r, th, true, 8.0) do draw_rect(dl, r, th.hover_fill, 8.0)
		}
		draw_ui_icon(dl, .Folder, r.x + 14, r.y + 14, 13.0, hov ? skin_selection_fg(th, true, th.text) : th.text_muted)
		draw_text_ellipsized(dl, "Open in " + FILES_APP, r.x + 28, r, r.w - 38, 12.5, hov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Regular)
	}
	if p.plan.files {
		r := p.files_r
		hov := rect_contains(r, mx, my)
		if hov {
			if !skin_draw_menu_row(dl, r, th, true, 8.0) do draw_rect(dl, r, th.hover_fill, 8.0)
		}
		draw_ui_icon(dl, .File_06, r.x + 14, r.y + 14, 13.0, hov ? skin_selection_fg(th, true, th.text) : th.text_muted)
		draw_text_ellipsized(dl, "Browse files", r.x + 28, r, r.w - 38, 12.5, hov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Regular)
	}
	if p.plan.memory {
		r := p.memory_r
		hov := rect_contains(r, mx, my)
		if hov {
			if !skin_draw_menu_row(dl, r, th, true, 8.0) do draw_rect(dl, r, th.hover_fill, 8.0)
		}
		draw_ui_icon(dl, .Book_Open, r.x + 14, r.y + 14, 13.0, hov ? skin_selection_fg(th, true, th.text) : th.text_muted)
		draw_text_ellipsized(dl, "Claude's memory", r.x + 28, r, r.w - 38, 12.5, hov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Regular)
	}

	if p.plan.process {
		r := p.proc_r
		pr_s := p.proc_res
		warn_col := (pr_s.runaway_kind == .Rss || pr_s.runaway_kind == .Both) ? skin_danger() : rgba_hex(0xF59E0B)
		icon := pr_s.runaway ? UI_Icon.Alert_Circle : UI_Icon.Activity
		icon_col := pr_s.runaway ? warn_col : th.text_muted
		lbl_col := pr_s.runaway ? warn_col : th.text_secondary
		val_col := pr_s.runaway ? warn_col : th.text_muted

		draw_ui_icon(dl, icon, r.x + 14, r.y + 14, 13.0, icon_col)
		sbuf: [64]u8
		val := proc_res_format_summary(pr_s.rss_bytes, pr_s.cpu_pct, sbuf[:])
		vw := measure_text(val, 11.5, .Mono) + 12.0
		draw_text_right(dl, val, r, 6.0, 11.5, val_col, .Mono)
		draw_text_ellipsized(dl, proc_res_row_label(pr_s.runaway_kind), r.x + 28, r, max(24, r.w - 34 - vw), 12.5, lbl_col, pr_s.runaway ? .Medium : .Regular)
		if rect_contains(r, mx, my) {
			tbuf: [128]u8
			tip_hov(true, r, proc_res_format_tooltip(pr_s, tbuf[:]))
		}

		if pr_s.runaway && p.proc_stop_r.h > 0 {
			sr := p.proc_stop_r
			shov := rect_contains(sr, mx, my)
			if shov {
				if !skin_draw_menu_row(dl, sr, th, true, 8.0) do draw_rect(dl, sr, th.hover_fill, 8.0)
			}
			scol := shov ? skin_selection_fg(th, true, skin_danger()) : skin_danger()
			draw_ui_icon(dl, .X_Close, sr.x + 14, sr.y + 14, 12.5, scol)
			draw_text_ellipsized(dl, "Stop process", sr.x + 28, sr, sr.w - 38, 12.5, scol, .Medium)
		}
	}

	if p.speak_r.h > 0 {
		r := p.speak_r
		hov := rect_contains(r, mx, my)
		if hov {
			if !skin_draw_menu_row(dl, r, th, true, 8.0) do draw_rect(dl, r, th.hover_fill, 8.0)
		}
		draw_ui_icon(dl, .Volume_Max, r.x + 14, r.y + 14, 13.0, hov ? skin_selection_fg(th, true, th.text) : th.text_muted)
		sw := Rect{r.x + r.w - 36, r.y + 6, 28, 16}
		draw_text_ellipsized(dl, CVOICE_CHAT_LABEL[app.locale], r.x + 28, r, sw.x - r.x - 36, 12.5, hov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Regular)
		draw_settings_switch(dl, sw, voice_thread_reads_aloud(&app.voice, agent_id(&app.agents[app.active_agent])), hov, th)
	}

	if p.plan.links {
		lbl_r := Rect{x + 12, p.links_y - 24, pr.w - 24, 22}
		draw_text_ellipsized(dl, "Links", lbl_r.x, lbl_r, 170, 11.0, th.text_muted, .Medium)
		if p.link_total > p.link_vis {
			cbuf: [24]u8
			draw_text_right(dl, fmt.bprintf(cbuf[:], "%d of %d", p.link_vis, p.link_total), lbl_r, 0, 11.0, th.text_muted, .Regular)
		}
		for ai in 0 ..< min(p.link_vis, len(arts)) {
			art := &arts[ai]
			ar := ws_pop_link_rect(p, x, ai)
			ahov := rect_contains(ar, mx, my)
			if ahov {
				if !skin_draw_menu_row(dl, ar, th, true, 7.0) do draw_rect(dl, ar, th.hover_fill, 7.0)
			}
			lid := artifact_brand_logo_id(art)
			if lid != .None {
				draw_agent_logo(dl, lid, ar.x + 14, ar.y + 13, 13.0, ahov ? skin_selection_fg(th, true, agent_logo_tint(lid, th)) : agent_logo_tint(lid, th))
			} else if art.kind == .Preview {
				draw_browser_icon(dl, ar.x + 14, ar.y + 13, ahov ? skin_selection_fg(th, true, th.status_active) : th.status_active, 12.5)
			} else {
				draw_browser_icon(dl, ar.x + 14, ar.y + 13, ahov ? skin_selection_fg(th, true, th.text) : th.text_muted, 12.5)
			}
			lbl := artifact_label(art)
			state_w: f32 = 0
			if art.kind == .Pull_Request {
				if pm := pr_meta_find(artifact_url(art)); pm != nil && pm.ok {
					lb: [180]u8
					lbl = fmt.bprintf(lb[:], "#%d  %s", pm.number, pr_meta_title(pm))
					sl := ws_pr_state_label(pm.state)
					state_w = measure_text(sl, 11.0, .Regular) + 10.0
					draw_text_right(dl, sl, ar, 8.0, 11.0, ahov ? skin_selection_fg(th, true, ws_pr_state_color(pm.state, th)) : ws_pr_state_color(pm.state, th), .Regular)
				}
			}
			draw_text_ellipsized(dl, lbl, ar.x + 28, ar, ar.w - 36 - state_w, 12.0, ahov ? skin_selection_fg(th, true, th.text) : th.text_secondary, .Regular)
		}
	}
}

// Returns true when the click landed on an action that should dismiss the popover.
ws_pop_click :: proc(app: ^App_State, p: ^Ws_Pop, pr: Rect, arts: []Captured_Artifact, x, y: f32, mods: u32, win_w: f32 = 1200, win_h: f32 = 800) -> bool {
	wi := &app.ws_inspect
	if p.plan.editor && rect_contains(p.ed_r, x, y) {
		workspace_open_in_editor(string(wi.editor_app_buf[:wi.editor_app_len]), string(wi.editor_id_buf[:wi.editor_id_len]), p.cwd)
		return true
	}
	if p.plan.finder && rect_contains(p.fi_r, x, y) {
		workspace_open_in_finder(p.cwd)
		return true
	}
	if p.plan.files && rect_contains(p.files_r, x, y) {
		diff_view_open(app, p.cwd, false)
		if diff_agent_idx(app) >= 0 do diff_view_set_mode(app, .Files)
		return true
	}
	if p.plan.memory && rect_contains(p.memory_r, x, y) {
		_ = claude_memory_open(app)
		return true
	}
	if p.plan.process && p.proc_res.runaway && p.proc_stop_r.h > 0 && rect_contains(p.proc_stop_r, x, y) {
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			_ = daemon_client_stop_thread(&app.client, agent_id(&app.agents[app.active_agent]))
		}
		return true
	}
	if p.speak_r.h > 0 && rect_contains(p.speak_r, x, y) {
		_ = cvoice_toggle_thread_speak(app, agent_id(&app.agents[app.active_agent]))
		return false // stays open so the switch is seen to move
	}
	if p.has_linked_pr {
		if p.pr_r.h > 0 && rect_contains(p.pr_r, x, y) {
			if st := app_store_thread_for_agent(app, app.active_agent); st != nil && len(st.pr.url) > 0 {
				open_clicked_link(st.pr.url, mods)
				return true
			}
		}
		if p.watch_pr_r.h > 0 && rect_contains(p.watch_pr_r, x, y) {
			_ = pr_watch_toggle_client(app, agent_id(&app.agents[app.active_agent]))
			return false
		}
	}
	if p.plan.git {
		if p.pr_r.h > 0 && rect_contains(p.pr_r, x, y) && wi.pr_url_len > 0 {
			open_clicked_link(string(wi.pr_url_buf[:wi.pr_url_len]), mods)
			return true
		}
		if p.watch_pr_r.h > 0 && rect_contains(p.watch_pr_r, x, y) {
			_ = pr_watch_toggle_client(app, agent_id(&app.agents[app.active_agent]))
			return false // stay open so the switch is seen to move
		}
		if p.approve_shown && rect_contains(p.approve_r, x, y) {
			url := string(wi.pr_url_buf[:wi.pr_url_len])
			if pr_approve_click(&g_pr_approve, url, wi.pr_number, app.elapsed_sec) {
				pr_approve_start_bg(url, wi.pr_number, p.cwd)
			} else if g_pr_approve.stage == .Armed {
				// Wake once after 3 s to auto-disarm cleanly without polling at 60 fps.
				diri_os_request_render_after(PR_APPROVE_ARM_SECS * 1000.0 + 50.0)
			}
			return false // keep popover open for confirmation and status
		}
		if p.pr_arts_total > 0 && rect_contains(p.pr_arts_hdr_r, x, y) {
			g_pr_art_expanded = !g_pr_art_expanded
			return false
		}
		if p.pr_arts_total > 0 && g_pr_art_expanded {
			pr_arts := pr_artifacts_for_pr(wi)
			for ai in 0 ..< min(p.pr_arts_vis, len(pr_arts)) {
				if rect_contains(ws_pop_pr_art_rect(p, pr.x, ai), x, y) {
					behavior_dismiss_top(&app.beh)
					pr_artifact_viewer_open(app, string(wi.pr_url_buf[:wi.pr_url_len]), &pr_arts[ai], win_w, win_h)
					return false // already dismissed popover before opening viewer modal
				}
			}
		}
		if p.create_r.h > 0 && rect_contains(p.create_r, x, y) {
			open_clicked_link(string(wi.compare_url_buf[:wi.compare_url_len]), mods)
			return true
		}
	}
	if p.plan.changes {
		if p.changes_r.h > 0 && rect_contains(p.changes_r, x, y) && !wi.pr_only {
			if !p.plan.git && !changes_source(app,app.active_agent,p.cwd) do return false
			diff_view_open(app, p.cwd, p.plan.git && wi.changes_vs_base)
			diff_view_set_mode(app,.Changes)
			return true
		}
	}
	for ai in 0 ..< min(p.link_vis, len(arts)) {
		if !rect_contains(ws_pop_link_rect(p, pr.x, ai), x, y) do continue
		u := artifact_url(&arts[ai])
		if len(u) == 0 do return true
		if arts[ai].kind == .Preview {
			// A local preview opens beside the session as a browser pane.
			anc_id := strings.clone(agent_id(&app.agents[app.active_agent]), context.temp_allocator)
			anc_grp := app.agents[app.active_agent].group
			bidx := create_browser_session(app, anc_grp, u)
			_ = split_put(app, bidx, find_agent_idx_by_id(app, anc_id), .Right)
		} else {
			open_clicked_link(u, mods)
		}
		return true
	}
	return false
}

@(test)
test_ws_pop_plan_per_session_kind :: proc(t: ^testing.T) {
	// Local chat in a git checkout, no links: branch first, editor + Finder, no Links section.
	p := ws_pop_plan(.Chat, "", "/repo", true, true, 0)
	testing.expect_value(t, p, Ws_Pop_Plan{git = true, changes = true, editor = true, finder = true, files = true})
	// Same chat with links.
	p = ws_pop_plan(.Chat, "", "/repo", true, true, 3)
	testing.expect(t, p.links && p.git)
	// Not a git folder: no branch section, so the button must not use the branch glyph.
	p = ws_pop_plan(.Terminal, "", "/tmp/x", false, true, 0)
	testing.expect_value(t, p, Ws_Pop_Plan{editor = true, finder = true, files = true})
	// No editor installed: no dead "No editor found" row.
	p = ws_pop_plan(.Chat, "", "/repo", false, false, 0)
	testing.expect_value(t, p, Ws_Pop_Plan{finder = true, files = true})
	// Notes and browsers in a project open the project folder but show no branch.
	p = ws_pop_plan(.Note, "", "/repo", true, true, 0)
	testing.expect_value(t, p, Ws_Pop_Plan{editor = true, finder = true})
	p = ws_pop_plan(.Browser, "", "/repo", true, true, 0)
	testing.expect_value(t, p, Ws_Pop_Plan{editor = true, finder = true})
	// Browser without a project: nothing applies, so the button hides.
	p = ws_pop_plan(.Browser, "", "", false, true, 0)
	testing.expect(t, !ws_pop_plan_any(p))
	// Remote session: the host name, never this Mac's editor / Finder / git.
	p = ws_pop_plan(.Terminal, "forge", "/home/c/app", true, true, 0)
	testing.expect_value(t, p, Ws_Pop_Plan{host = true})
	p = ws_pop_plan(.Terminal, "forge", "/home/c/app", false, true, 2)
	testing.expect_value(t, p, Ws_Pop_Plan{host = true, links = true})
}

@(test)
test_ws_pop_layout_hides_empty_sections :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.agent_count = 1
	app.agents[0] = Agent_Thread{group = 0, id_len = 2}
	copy(app.agents[0].id_buf[:], "t0")
	app.group_count = 1
	app.groups[0] = Sidebar_Group{path_len = 5}
	copy(app.groups[0].path_buf[:], "/repo")
	app.active_agent = 0
	app.ws_inspect.editor_label_len = copy(app.ws_inspect.editor_label_buf[:], "Open in Zed")
	app.ws_inspect.editor_id_len = copy(app.ws_inspect.editor_id_buf[:], "zed")

	app.voice.speak_mode = .Off
	p := ws_pop_build(app, 0, 0, 0, 0)
	testing.expect_value(t, p.ed_r.y, f32(6))
	testing.expect_value(t, p.fi_r.y, f32(6) + WS_POP_ROW)
	testing.expect_value(t, p.files_r.y, f32(6) + 2 * WS_POP_ROW)
	testing.expect_value(t, p.div_n, 0)
	testing.expect_value(t, p.h, f32(6) + 3 * WS_POP_ROW + 4)

	// Links add one section below a divider; clicks map to the same rects that are drawn.
	q := ws_pop_build(app, 0, 0, 2, 2)
	testing.expect_value(t, q.div_n, 1)
	testing.expect(t, ws_pop_link_rect(&q, 0, 0).y > q.files_r.y + q.files_r.h)

	// Git puts the branch first, above the open actions.
	app.ws_inspect.is_git_repo = true
	g := ws_pop_build(app, 0, 0, 0, 0)
	testing.expect_value(t, g.git_y, f32(6))
	testing.expect(t, g.ed_r.y > g.git_y)
	testing.expect_value(t, g.speak_r, Rect{}) // off in Settings: no switch

	when HAS_VOICE {
		// The read-aloud switch sits between the open actions and the links; a click flips it in place.
		app.voice.speak_mode = .Per_Chat
		s := ws_pop_build(app, 0, 0, 2, 2)
		testing.expect(t, s.speak_r.y > s.files_r.y && s.links_y > s.speak_r.y + s.speak_r.h)
		testing.expect_value(t, s.div_n, 3)
		pr := Rect{0, 0, WS_POP_W, s.h}
		testing.expect(t, !ws_pop_click(app, &s, pr, nil, s.speak_r.x + 20, s.speak_r.y + 10, 0), "the popover stays open")
		testing.expect(t, voice_thread_reads_aloud(&app.voice, "t0"))
		testing.expect(t, !ws_pop_click(app, &s, pr, nil, s.speak_r.x + 20, s.speak_r.y + 10, 0))
		testing.expect(t, !voice_thread_reads_aloud(&app.voice, "t0"))
		// Notes have nothing to read aloud.
		app.agents[0].data = Note_Data{}
		testing.expect_value(t, ws_pop_build(app, 0, 0, 0, 0).speak_r, Rect{})
	}
}
