package diri

// Ctrl+Tab / Ctrl+Shift+Tab MRU session switcher:
// Tracks visited sessions in most-recently-used order, prunes closed sessions, and shows a
// compact centered switcher overlay while Ctrl is held. Tapping Tab / Shift+Tab (or Up / Down)
// steps through sessions; releasing Ctrl or pressing Return switches; Escape cancels.

import "core:math"
import "core:strings"

MRU_CAP      :: 64
MRU_MAX_VIS  :: 8
MRU_ROW_H    :: f32(38.0)
MRU_PAD      :: f32(6.0)

Mru_Id :: struct {
	buf: [64]u8,
	len: int,
}

Mru_Row :: struct {
	agent_idx:  int,
	id_buf:     [64]u8,
	id_len:     int,
	title_buf:  [128]u8,
	title_len:  int,
	sub_buf:    [64]u8,
	sub_len:    int,
	kind:       Session_Kind,
	logo_id:    Logo_Kind,
	term_agent: Tui_Agent_Kind,
	icon:       UI_Icon, // a plugin's own
	running:    bool,
	item_r:     Rect,
}

Mru_Switcher :: struct {
	stack:          [MRU_CAP]Mru_Id,
	stack_n:        int,
	open:           bool,
	rows:           [MRU_CAP]Mru_Row,
	row_n:          int,
	selected:       int,
	scroll_y:       f32,
	scroll_max:     f32,
	ensure_visible: bool,
	panel_r:        Rect,
	last_mx:        f32,
	last_my:        f32,
}

g_mru: Mru_Switcher

mru_id_str :: proc(e: ^Mru_Id) -> string {
	return string(e.buf[:e.len])
}

@(private = "file")
mru_id_set :: proc(e: ^Mru_Id, s: string) {
	e.len = copy(e.buf[:], s)
}

// Moves `id` to the top of the MRU stack (index 0), deduplicating any earlier occurrence.
mru_push :: proc(st: ^Mru_Switcher, id: string) {
	if len(id) == 0 do return
	found := -1
	for i in 0 ..< st.stack_n {
		if mru_id_str(&st.stack[i]) == id {
			found = i
			break
		}
	}
	if found == 0 do return
	if found > 0 {
		for i := found; i > 0; i -= 1 {
			st.stack[i] = st.stack[i - 1]
		}
		mru_id_set(&st.stack[0], id)
		return
	}
	limit := min(st.stack_n, MRU_CAP - 1)
	for i := limit; i > 0; i -= 1 {
		st.stack[i] = st.stack[i - 1]
	}
	mru_id_set(&st.stack[0], id)
	if st.stack_n < MRU_CAP do st.stack_n += 1
}

// Removes any session ID from the stack that is not in `live_ids`, preserving MRU order.
mru_prune :: proc(st: ^Mru_Switcher, live_ids: []string) {
	w := 0
	for i in 0 ..< st.stack_n {
		id := mru_id_str(&st.stack[i])
		alive := false
		for lid in live_ids {
			if lid == id {
				alive = true
				break
			}
		}
		if alive {
			if w != i do st.stack[w] = st.stack[i]
			w += 1
		}
	}
	for i in w ..< st.stack_n do st.stack[i] = {}
	st.stack_n = w
}

// Records a session visit in the global MRU stack.
mru_note_visit :: proc(id: string) {
	mru_push(&g_mru, id)
}

mru_is_open :: proc() -> bool {
	return g_mru.open
}

mru_cancel :: proc() {
	g_mru.open = false
	g_mru.row_n = 0
	g_mru.selected = 0
	g_mru.panel_r = {}
}

@(private = "file")
mru_row_eligible :: proc(a: ^Agent_Thread) -> bool {
	if a.archived || a.id_len <= 0 do return false
	if td := row_terminal(a); td != nil && td.dup_hidden do return false
	return true
}

@(private = "file")
mru_folder_basename :: proc(path: string) -> string {
	p := strings.trim_right(strings.trim_space(path), "/")
	if len(p) == 0 do return ""
	if sl := strings.last_index_byte(p, '/'); sl >= 0 && sl + 1 < len(p) {
		return p[sl + 1:]
	}
	return p
}

@(private = "file")
mru_session_subtitle :: proc(app: ^App_State, a: ^Agent_Thread, live: ^Store_Thread) -> string {
	if a.group >= 0 && a.group < app.group_count {
		g := &app.groups[a.group]
		if g.name_len > 0 do return string(g.name_buf[:g.name_len])
		if g.path_len > 0 do return mru_folder_basename(string(g.path_buf[:g.path_len]))
	}
	if live != nil && len(live.cwd) > 0 do return mru_folder_basename(live.cwd)
	if cwd := row_cwd(a); len(cwd) > 0 do return mru_folder_basename(cwd)
	if a.project_path_len > 0 do return mru_folder_basename(string(a.project_path_buf[:a.project_path_len]))
	return ""
}

@(private = "file")
mru_fill_row :: proc(app: ^App_State, ai: int, dst: ^Mru_Row) {
	a := &app.agents[ai]
	live := app_store_thread_for_agent(app, ai)
	dst^ = Mru_Row{
		agent_idx  = ai,
		kind       = row_kind(a),
		term_agent = row_term_agent(a),
		running    = resolve_agent_status(a) == .Working || (live != nil && live.running),
	}
	id := agent_id(a)
	dst.id_len = copy(dst.id_buf[:], id)
	title := agent_title(a, app.locale)
	dst.title_len = copy(dst.title_buf[:], title)
	sub := mru_session_subtitle(app, a, live)
	dst.sub_len = copy(dst.sub_buf[:], sub)
	if dst.kind == .Chat {
		mid := live != nil && len(live.model_id) > 0 ? live.model_id : model_selected_id()
		dst.logo_id = model_spec_by_id(mid).logo_id
	}
	if dst.kind == .Plugin do dst.icon = plugin_ui_icon(row_plugin_id(a))
}

// Rebuilds the MRU switcher's candidate list from `app.agents`, pruning closed sessions and
// placing visited sessions first in MRU order followed by any remaining open sessions.
mru_build_rows :: proc(st: ^Mru_Switcher, app: ^App_State) -> int {
	live_ids := make([dynamic]string, 0, app.agent_count, context.temp_allocator)
	for ai in 0 ..< app.agent_count {
		if !mru_row_eligible(&app.agents[ai]) do continue
		append(&live_ids, agent_id(&app.agents[ai]))
	}
	mru_prune(st, live_ids[:])

	if app.active_agent >= 0 && app.active_agent < app.agent_count && mru_row_eligible(&app.agents[app.active_agent]) {
		mru_push(st, agent_id(&app.agents[app.active_agent]))
	}

	used := make([]bool, app.agent_count, context.temp_allocator)
	n := 0
	for i in 0 ..< st.stack_n {
		if n >= MRU_CAP do break
		ai := find_agent_idx_by_id(app, mru_id_str(&st.stack[i]))
		if ai < 0 || ai >= app.agent_count || used[ai] || !mru_row_eligible(&app.agents[ai]) do continue
		used[ai] = true
		mru_fill_row(app, ai, &st.rows[n])
		n += 1
	}
	// Append any open sessions not yet visited (newest first by sort_ts).
	rem := make([dynamic]int, 0, app.agent_count, context.temp_allocator)
	for ai in 0 ..< app.agent_count {
		if !used[ai] && mru_row_eligible(&app.agents[ai]) {
			append(&rem, ai)
		}
	}
	for i in 1 ..< len(rem) {
		k := rem[i]
		j := i - 1
		for j >= 0 && app.agents[rem[j]].sort_ts < app.agents[k].sort_ts {
			rem[j + 1] = rem[j]
			j -= 1
		}
		rem[j + 1] = k
	}
	for ai in rem {
		if n >= MRU_CAP do break
		mru_fill_row(app, ai, &st.rows[n])
		n += 1
	}
	st.row_n = n
	return n
}

mru_open :: proc(app: ^App_State, dir: int) -> bool {
	n := mru_build_rows(&g_mru, app)
	if n < 2 {
		mru_cancel()
		return false
	}
	g_mru.open = true
	g_mru.selected = dir >= 0 ? 1 : n - 1
	g_mru.scroll_y = 0
	g_mru.ensure_visible = true
	g_mru.last_mx = LAYER_AWAY
	g_mru.last_my = LAYER_AWAY
	return true
}

mru_step :: proc(dir: int) {
	if !g_mru.open || g_mru.row_n <= 0 do return
	step := dir >= 0 ? 1 : -1
	g_mru.selected = (g_mru.selected + step + g_mru.row_n) % g_mru.row_n
	g_mru.ensure_visible = true
}

mru_commit :: proc(app: ^App_State) -> bool {
	if !g_mru.open do return false
	sel := clamp(g_mru.selected, 0, max(0, g_mru.row_n - 1))
	id := ""
	if sel < g_mru.row_n {
		id = strings.clone(string(g_mru.rows[sel].id_buf[:g_mru.rows[sel].id_len]), context.temp_allocator)
	}
	mru_cancel()
	if len(id) == 0 do return false
	ai := find_agent_idx_by_id(app, id)
	if ai < 0 || ai >= app.agent_count do return false
	for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	if canvas_is_open() do canvas_close()
	select_agent(app, ai)
	return true
}

mru_frame_tick :: proc(app: ^App_State) {
	if !g_mru.open do return
	when !ODIN_TEST {
		if !diri_os_window_is_key() {
			mru_cancel()
			return
		}
	}
}

mru_event :: proc(app: ^App_State, ev: Event) -> bool {
	if !g_mru.open {
		if ev.kind != .Key_Down do return false
		kc := keys_resolve(&g_keys, ev, keys_app_ctx(app))
		if kc == .Session_Mru_Next do return mru_open(app, 1)
		if kc == .Session_Mru_Previous do return mru_open(app, -1)
		return false
	}

	#partial switch ev.kind {
	case .Key_Up:
		if (ev.phase & KEY_PHASE_MOD_RELEASE) != 0 && (ev.mods & MOD_CTRL) == 0 {
			_ = mru_commit(app)
			return true
		}
		return false
	case .Key_Down:
		kc := keys_resolve(&g_keys, ev, keys_app_ctx(app))
		if kc == .Session_Mru_Next {
			mru_step(1)
			return true
		}
		if kc == .Session_Mru_Previous {
			mru_step(-1)
			return true
		}
		#partial switch ev.key {
		case .Tab:
			mru_step((ev.mods & MOD_SHIFT) != 0 ? -1 : 1)
			return true
		case .Down:
			mru_step(1)
			return true
		case .Up:
			mru_step(-1)
			return true
		case .Enter:
			_ = mru_commit(app)
			return true
		case .Escape:
			mru_cancel()
			return true
		}
		return true
	case .Text, .IME_Marked:
		return true
	case .Mouse_Move:
		ptr_moved := (ev.x != g_mru.last_mx || ev.y != g_mru.last_my) && ev.x > -1e5
		g_mru.last_mx, g_mru.last_my = ev.x, ev.y
		if ptr_moved && rect_contains(g_mru.panel_r, ev.x, ev.y) {
			for i in 0 ..< g_mru.row_n {
				if g_mru.rows[i].item_r.w > 0 && rect_contains(g_mru.rows[i].item_r, ev.x, ev.y) {
					g_mru.selected = i
					break
				}
			}
		}
		return true
	case .Mouse_Down:
		if rect_contains(g_mru.panel_r, ev.x, ev.y) {
			for i in 0 ..< g_mru.row_n {
				if g_mru.rows[i].item_r.w > 0 && rect_contains(g_mru.rows[i].item_r, ev.x, ev.y) {
					g_mru.selected = i
					_ = mru_commit(app)
					return true
				}
			}
			return true
		}
		mru_cancel()
		return true
	case .Right_Mouse_Down, .Middle_Click:
		mru_cancel()
		return true
	case .Scroll:
		if g_mru.scroll_max > 0 {
			g_mru.scroll_y = clamp(g_mru.scroll_y - ev.dy, 0, g_mru.scroll_max)
		}
		return true
	case .Mouse_Up, .Magnify:
		return true
	}
	return false
}

// ── Rendering ────────────────────────────────────────────────────────────────

mru_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, win_w, win_h, mx, my: f32) -> bool {
	st := &g_mru
	if !st.open || st.row_n <= 0 {
		st.panel_r = {}
		return false
	}

	// Subtle scrim so the centered switcher separates cleanly from dense chat text.
	draw_rect(dl, Rect{0, 0, win_w, win_h}, Color{0, 0, 0, th.dark ? 0.24 : 0.08}, 0)

	panel_w := clamp(win_w * 0.48, 380.0, 480.0)
	vis_n := min(st.row_n, MRU_MAX_VIS)
	total_h := f32(st.row_n) * MRU_ROW_H
	vp_h := f32(vis_n) * MRU_ROW_H
	panel_h := vp_h + MRU_PAD * 2.0
	px := math.round((win_w - panel_w) * 0.5)
	py := math.round(clamp(win_h * 0.24, 48.0, max(48.0, (win_h - panel_h) * 0.5)))
	pr := Rect{px, py, panel_w, panel_h}
	st.panel_r = pr

	st.selected = clamp(st.selected, 0, st.row_n - 1)
	st.scroll_max = max(0.0, total_h - vp_h)
	if st.ensure_visible {
		sel_top := f32(st.selected) * MRU_ROW_H
		sel_bot := sel_top + MRU_ROW_H
		if sel_top < st.scroll_y {
			st.scroll_y = sel_top
		} else if sel_bot > st.scroll_y + vp_h {
			st.scroll_y = sel_bot - vp_h
		}
		st.ensure_visible = false
	}
	st.scroll_y = clamp(st.scroll_y, 0.0, st.scroll_max)

	use_glass := glass_enabled() && !glass_workspace_covered()
	g_tok: Glass_Token
	if use_glass {
		g_tok = glass_surface_begin(dl, GLASS_ID_MRU_SWITCHER, pr, 14.0, interactive = true)
	} else {
		draw_elevated_surface(dl, pr, surface_color(th, 4), 14.0, th.dark, true)
	}
	defer if use_glass do glass_surface_end(dl, g_tok)

	vp := Rect{pr.x, pr.y + MRU_PAD, pr.w, vp_h}
	old_clip := clip_push(dl, vp)
	defer dl.clip = old_clip

	old_fade := dl.fade
	if st.scroll_max > 1.0 {
		top_k := u8(clamp(st.scroll_y / 14.0, 0.0, 1.0) * 255.0)
		bot_k := u8(clamp((st.scroll_max - st.scroll_y) / 14.0, 0.0, 1.0) * 255.0)
		dl.fade = Scroll_Fade{vp.y, vp.y + vp.h, 16.0, f32(u16(top_k) * 256 + u16(bot_k))}
	}
	defer dl.fade = old_fade

	row_w := pr.w - MRU_PAD * 2.0 - (st.scroll_max > 1.0 ? 5.0 : 0.0)
	for i in 0 ..< st.row_n {
		r := &st.rows[i]
		r.item_r = {}
		ry := vp.y + f32(i) * MRU_ROW_H - st.scroll_y
		if ry + MRU_ROW_H <= vp.y || ry >= vp.y + vp.h do continue
		ir := Rect{pr.x + MRU_PAD, ry, row_w, MRU_ROW_H}
		r.item_r = rect_intersect(ir, vp)
		sel := i == st.selected
		hov := !sel && rect_contains(r.item_r, mx, my)
		if sel {
			draw_rect(dl, ir, th.active_fill, 8.0)
		} else if hov {
			draw_rect(dl, ir, th.hover_fill, 8.0)
		}

		cx := ir.x + 18.0
		cy := ir.y + ir.h * 0.5
		ico_col := sel ? th.text : th.text_secondary
		switch r.kind {
		case .Chat:
			draw_agent_logo(dl, r.logo_id, cx, cy, 14.0, agent_logo_tint(r.logo_id, th))
		case .Terminal:
			tui_agent_icon_draw(dl, r.term_agent, cx, cy, ico_col, th)
		case .Note:
			draw_notes_icon(dl, cx, cy, ico_col, 13.5)
		case .Browser:
			draw_ui_icon(dl, .Globe_02, cx, cy, 13.5, ico_col)
		case .Diff:
			draw_ui_icon(dl, diff_pane_icon(), cx, cy, 13.5, ico_col)
		case .Phone:
			draw_phone_pane_icon(dl, cx, cy, ico_col, 13.5)
		case .Plugin:
			draw_ui_icon(dl, r.icon, cx, cy, 13.5, ico_col)
		}

		sub := string(r.sub_buf[:r.sub_len])
		right_edge := ir.x + ir.w - 12.0
		sub_w: f32 = 0
		if len(sub) > 0 {
			sub_w = min(measure_text(sub, 11.5, .Regular), ir.w * 0.34)
			draw_text_ellipsized(dl, sub, right_edge - sub_w, ir, sub_w + 1.0, 11.5, th.text_muted, .Regular)
			right_edge -= sub_w + 10.0
		}
		if r.running {
			dot_d: f32 = 5.5
			draw_rect(dl, Rect{right_edge - dot_d, cy - dot_d * 0.5, dot_d, dot_d}, th.status_active, dot_d * 0.5)
			right_edge -= dot_d + 8.0
		}

		title := string(r.title_buf[:r.title_len])
		tx := ir.x + 36.0
		tmax := max(24.0, right_edge - tx)
		draw_text_ellipsized(dl, title, tx, ir, tmax, 13.0, sel ? th.text : th.text_secondary, sel ? .Medium : .Regular)
	}

	if st.scroll_max > 1.0 && total_h > 1.0 {
		dl.fade = {}
		frac := clamp(vp.h / total_h, 0.16, 1.0)
		th_h := max(22.0, vp.h * frac)
		ty := vp.y + (st.scroll_y / st.scroll_max) * (vp.h - th_h)
		sb_col := th.dark ? Color{1, 1, 1, 0.22} : Color{0, 0, 0, 0.18}
		draw_rect(dl, Rect{pr.x + pr.w - 5.0, ty, 2.5, th_h}, sb_col, 1.25)
	}
	return false
}
