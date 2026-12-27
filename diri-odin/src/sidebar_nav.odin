package diri

import "core:math"

// ── Sidebar top bar: Back / Forward visit history + Canvas toggle ────────────
// Lives in the sidebar's top chrome strip beside the pinned sidebar toggle (window_chrome.odin).
//
// Layout inside the free band [band_l, band_r] that clears both the OS window buttons and the
// pinned sidebar toggle:
//   - >= 84 pt free (macOS Left/Right, Windows Left, Linux Left/Right): Back + Forward on the
//     left of the free band, Canvas on the right, leaving the middle open for window dragging.
//   - 52..83 pt free (Windows Right at default 244 pt): Back + Forward only.
//   - 28..51 pt free (narrow Windows Right): Canvas only.
//   - < 28 pt free (Windows Right near 192 pt min): nothing drawn — caption buttons + toggle
//     already fill the strip.
//
// Visit history stores stable session IDs (not array indices), deduplicates consecutive visits,
// truncates the forward tail on a fresh navigation, and skips closed or missing sessions.

NAV_HIST_CAP        :: 64
SIDEBAR_NAV_EDGE    :: f32(12.0) // matches compute_sidebar_geom_in_box pad_x so edges align with Search/New/Settings
SIDEBAR_NAV_TOG_GAP :: f32(4.0)
SIDEBAR_NAV_CHEV_W  :: f32(24.0)
SIDEBAR_NAV_CANV_W  :: f32(28.0)
SIDEBAR_NAV_H       :: f32(28.0)
SIDEBAR_NAV_HIST_W  :: SIDEBAR_NAV_CHEV_W * 2.0
SIDEBAR_NAV_ALL_W   :: SIDEBAR_NAV_HIST_W + 4.0 + SIDEBAR_NAV_CANV_W

Sidebar_Nav_Entry :: struct {
	id:  [64]u8,
	len: int,
}

Sidebar_Nav_Btn :: enum u8 {
	None,
	Back,
	Forward,
	Canvas,
}

Sidebar_Nav_History :: struct {
	entries:       [NAV_HIST_CAP]Sidebar_Nav_Entry,
	count:         int,
	cursor:        int,  // -1 when empty
	navigating:    bool, // true while jumping through history so select_agent does not push
	last_seen:     [64]u8,
	last_seen_len: int,
	pressed:       Sidebar_Nav_Btn,
}

Sidebar_Nav_Rects :: struct {
	back_r:   Rect,
	fwd_r:    Rect,
	canvas_r: Rect,
	clip_r:   Rect,
}

@(private = "file")
nav_entry_str :: proc(e: ^Sidebar_Nav_Entry) -> string {
	return e.len > 0 ? string(e.id[:e.len]) : ""
}

@(private = "file")
nav_set_entry :: proc(e: ^Sidebar_Nav_Entry, id: string) {
	n := min(len(id), len(e.id))
	if n > 0 do copy(e.id[:n], id[:n])
	e.len = n
}

sidebar_nav_reset :: proc(h: ^Sidebar_Nav_History) {
	h^ = {}
	h.cursor = -1
}

sidebar_nav_record :: proc(h: ^Sidebar_Nav_History, id: string) {
	if len(id) == 0 do return
	if h.count == 0 do h.cursor = -1
	if h.cursor >= 0 && h.cursor < h.count && nav_entry_str(&h.entries[h.cursor]) == id {
		return
	}
	// Truncate any forward tail when navigating to a new session from the middle of the stack.
	if h.cursor >= 0 && h.cursor + 1 < h.count {
		h.count = h.cursor + 1
	}
	if h.count >= NAV_HIST_CAP {
		for i in 1 ..< NAV_HIST_CAP {
			h.entries[i - 1] = h.entries[i]
		}
		h.count = NAV_HIST_CAP - 1
		if h.cursor > 0 do h.cursor -= 1
	}
	nav_set_entry(&h.entries[h.count], id)
	h.cursor = h.count
	h.count += 1
}

// Observes the active session and records any new visit into app.nav_hist.
sidebar_nav_sync :: proc(app: ^App_State) {
	h := &app.nav_hist
	if h.count == 0 do h.cursor = -1
	if app.active_agent < 0 || app.active_agent >= app.agent_count {
		h.last_seen_len = 0
		return
	}
	id := agent_id(&app.agents[app.active_agent])
	if len(id) == 0 do return
	if h.last_seen_len == len(id) && string(h.last_seen[:h.last_seen_len]) == id && h.count > 0 {
		return
	}
	n := min(len(id), len(h.last_seen))
	copy(h.last_seen[:n], id[:n])
	h.last_seen_len = n
	if !h.navigating {
		sidebar_nav_record(h, id)
	}
}

sidebar_nav_peek_back :: proc(app: ^App_State) -> (agent_idx: int, hist_idx: int, ok: bool) {
	h := &app.nav_hist
	if h.count <= 0 || h.cursor <= 0 do return -1, -1, false
	cur_id := (app.active_agent >= 0 && app.active_agent < app.agent_count) ? agent_id(&app.agents[app.active_agent]) : ""
	for i := min(h.cursor - 1, h.count - 1); i >= 0; i -= 1 {
		id := nav_entry_str(&h.entries[i])
		if len(id) == 0 || id == cur_id do continue
		if ai := find_agent_idx_by_id(app, id); ai >= 0 {
			return ai, i, true
		}
	}
	return -1, -1, false
}

sidebar_nav_peek_forward :: proc(app: ^App_State) -> (agent_idx: int, hist_idx: int, ok: bool) {
	h := &app.nav_hist
	if h.count <= 0 || h.cursor < 0 || h.cursor + 1 >= h.count do return -1, -1, false
	cur_id := (app.active_agent >= 0 && app.active_agent < app.agent_count) ? agent_id(&app.agents[app.active_agent]) : ""
	for i := h.cursor + 1; i < h.count; i += 1 {
		id := nav_entry_str(&h.entries[i])
		if len(id) == 0 || id == cur_id do continue
		if ai := find_agent_idx_by_id(app, id); ai >= 0 {
			return ai, i, true
		}
	}
	return -1, -1, false
}

sidebar_nav_go_back :: proc(app: ^App_State) -> bool {
	ai, hi, ok := sidebar_nav_peek_back(app)
	if !ok do return false
	sched_page_close()
	app.nav_hist.cursor = hi
	app.nav_hist.navigating = true
	select_agent(app, ai)
	app.nav_hist.navigating = false
	sidebar_nav_sync(app)
	return true
}

sidebar_nav_go_forward :: proc(app: ^App_State) -> bool {
	ai, hi, ok := sidebar_nav_peek_forward(app)
	if !ok do return false
	sched_page_close()
	app.nav_hist.cursor = hi
	app.nav_hist.navigating = true
	select_agent(app, ai)
	app.nav_hist.navigating = false
	sidebar_nav_sync(app)
	return true
}

// ── Layout ───────────────────────────────────────────────────────────────────

sidebar_nav_layout :: proc(lay: Shell_Layout, sb_toggle_r: Rect, side: Sidebar_Side, hdr_cy: f32) -> Sidebar_Nav_Rects {
	if lay.sidebar_clip_r.w <= 1.0 do return {}
	clip := lay.sidebar_clip_r
	band_l, band_r: f32
	if side == .Left {
		band_l = max(clip.x + SIDEBAR_NAV_EDGE, sb_toggle_r.x + sb_toggle_r.w + SIDEBAR_NAV_TOG_GAP)
		band_r = clip.x + clip.w - SIDEBAR_NAV_EDGE
	} else {
		band_l = clip.x + SIDEBAR_NAV_EDGE
		band_r = min(clip.x + clip.w - SIDEBAR_NAV_EDGE, sb_toggle_r.x - SIDEBAR_NAV_TOG_GAP)
	}
	avail := max(f32(0), band_r - band_l)
	y := hdr_cy - SIDEBAR_NAV_H * 0.5
	top_y := shell_top_y()
	out := Sidebar_Nav_Rects{
		clip_r = Rect{band_l, top_y, avail, max(0, lay.sb_top_y - top_y)},
	}
	if avail >= SIDEBAR_NAV_ALL_W {
		out.back_r = Rect{band_l, y, SIDEBAR_NAV_CHEV_W, SIDEBAR_NAV_H}
		out.fwd_r = Rect{band_l + SIDEBAR_NAV_CHEV_W, y, SIDEBAR_NAV_CHEV_W, SIDEBAR_NAV_H}
		out.canvas_r = Rect{band_r - SIDEBAR_NAV_CANV_W, y, SIDEBAR_NAV_CANV_W, SIDEBAR_NAV_H}
	} else if avail >= SIDEBAR_NAV_HIST_W {
		out.back_r = Rect{band_l, y, SIDEBAR_NAV_CHEV_W, SIDEBAR_NAV_H}
		out.fwd_r = Rect{band_l + SIDEBAR_NAV_CHEV_W, y, SIDEBAR_NAV_CHEV_W, SIDEBAR_NAV_H}
	} else if avail >= SIDEBAR_NAV_CANV_W {
		out.canvas_r = Rect{band_r - SIDEBAR_NAV_CANV_W, y, SIDEBAR_NAV_CANV_W, SIDEBAR_NAV_H}
	}
	return out
}

sidebar_nav_hit :: proc(nr: Sidebar_Nav_Rects, x, y: f32) -> Sidebar_Nav_Btn {
	if nr.back_r.w > 0 && rect_contains(nr.back_r, x, y) do return .Back
	if nr.fwd_r.w > 0 && rect_contains(nr.fwd_r, x, y) do return .Forward
	if nr.canvas_r.w > 0 && rect_contains(nr.canvas_r, x, y) do return .Canvas
	return .None
}

sidebar_nav_btn_enabled :: proc(app: ^App_State, btn: Sidebar_Nav_Btn) -> bool {
	switch btn {
	case .None:    return false
	case .Back:    _, _, ok := sidebar_nav_peek_back(app); return ok
	case .Forward: _, _, ok := sidebar_nav_peek_forward(app); return ok
	case .Canvas:  return canvas_is_open() || canvas_can_open(app)
	}
	return false
}

sidebar_nav_hovered_enabled :: proc(app: ^App_State, nr: Sidebar_Nav_Rects, mx, my: f32, blocked: bool) -> bool {
	if blocked || !app.sidebar_open || app.resizing_sidebar || sb_drag_active(&app.sb_drag) do return false
	btn := sidebar_nav_hit(nr, mx, my)
	return sidebar_nav_btn_enabled(app, btn)
}

// Mouse down on Back / Forward / Canvas. Returns true if the button consumed the click (including
// disabled Back/Forward so clicking a greyed chevron doesn't unexpectedly start a window drag).
sidebar_nav_mouse_down :: proc(app: ^App_State, nr: Sidebar_Nav_Rects, cfr: Canvas_Frame, x, y: f32) -> bool {
	if !app.sidebar_open do return false
	btn := sidebar_nav_hit(nr, x, y)
	if btn == .None do return false
	if !sidebar_nav_btn_enabled(app, btn) do return true
	app.nav_hist.pressed = btn
	switch btn {
	case .Back:    _ = sidebar_nav_go_back(app)
	case .Forward: _ = sidebar_nav_go_forward(app)
	case .Canvas:  canvas_toggle(app, cfr)
	case .None:
	}
	return true
}

sidebar_nav_mouse_up :: proc(app: ^App_State) {
	app.nav_hist.pressed = .None
}

// ── Rendering & tooltips ─────────────────────────────────────────────────────

sidebar_nav_offer_tips :: proc(app: ^App_State, nr: Sidebar_Nav_Rects, blocked: bool) {
	off := blocked || !app.sidebar_open || app.resizing_sidebar || sb_drag_active(&app.sb_drag) || app.sidebar_peeking
	if nr.back_r.w > 0 && sidebar_nav_btn_enabled(app, .Back) {
		tip(nr.back_r, tr(app.locale, .Tip_Nav_Back), "", 0, off)
	}
	if nr.fwd_r.w > 0 && sidebar_nav_btn_enabled(app, .Forward) {
		tip(nr.fwd_r, tr(app.locale, .Tip_Nav_Forward), "", 0, off)
	}
	if nr.canvas_r.w > 0 && sidebar_nav_btn_enabled(app, .Canvas) {
		tip(nr.canvas_r, tr(app.locale, .Tip_Canvas), keys_symbols(.Canvas_Out), 0, off)
	}
}

sidebar_nav_draw :: proc(dl: ^Draw_List, app: ^App_State, nr: Sidebar_Nav_Rects, th: ^Theme, mx, my: f32, blocked: bool) {
	if nr.clip_r.w <= 1.0 do return
	old := clip_push(dl, skin_is_hardware(th) ? rect_inset(nr.clip_r, -6) : nr.clip_r) // room for the caps' shadows
	defer dl.clip = old

	interactive := !blocked && app.sidebar_open && !app.resizing_sidebar && !sb_drag_active(&app.sb_drag)
	disabled_ink := th.text_muted
	disabled_ink[3] *= 0.36

	draw_btn :: proc(
		dl: ^Draw_List,
		r: Rect,
		icon: UI_Icon,
		base_pt: f32,
		enabled, active, hov, pressed: bool,
		th: ^Theme,
		disabled_ink: Color,
		align_right: bool = false,
	) {
		if r.w <= 0 do return
		br := rect_inset(r, 2.0)
		is_classic := theme_skin(th).chrome_material == .Classic_Bevel
		if is_classic do br = skin_classic_titlebar_btn_rect(r, align_right)
		if skin_draw_button(dl, br, 6.0, th, active ? .Primary : .Toolbar_Icon, hov && enabled, pressed && enabled, -1.0) {
			sz := (pressed && enabled) ? base_pt * 0.93 : base_pt
			if is_classic {
				sz = f32(12.0)
				icx := br.x + br.w * 0.5
				icy := br.y + br.h * 0.5
				if !enabled {
					// Authentic Win95 disabled emboss: 1px white highlight + #808080 shadow
					draw_ui_icon(dl, icon, icx + 1.0, icy + 1.0, sz, Color{1, 1, 1, 0.92})
					draw_ui_icon(dl, icon, icx, icy, sz, rgba_hex(0x808080))
				} else {
					ink := active ? skin_primary_btn_fg(th) : rgba_hex(0x000000)
					draw_ui_icon(dl, icon, icx, icy, sz, ink)
				}
				return
			}
			ink := active ? skin_primary_btn_fg(th) : (!enabled ? disabled_ink : rgba_hex(0x181818))
			draw_ui_icon(dl, icon, r.x + r.w * 0.5, r.y + r.h * 0.5, sz, ink)
			return
		}
		if pressed && enabled {
			draw_rect(dl, r, th.pressed_fill, 7.0)
		} else if active {
			draw_rect(dl, r, th.active_fill, 7.0)
		} else if hov && enabled {
			draw_rect(dl, r, th.hover_fill, 7.0)
		}
		ink := !enabled ? disabled_ink : ((hov || active || pressed) ? th.text : th.text_muted)
		// Subtle tactile press shrink (Emil Kowalski press feedback: ~0.94 scale while held).
		sz := (pressed && enabled) ? base_pt * 0.93 : base_pt
		draw_ui_icon(dl, icon, r.x + r.w * 0.5, r.y + r.h * 0.5, sz, ink)
	}

	if nr.back_r.w > 0 {
		en := sidebar_nav_btn_enabled(app, .Back)
		hov := interactive && rect_contains(nr.back_r, mx, my)
		if !skin_draw_nav_orb(dl, nr.back_r, .Chevron_Left, en, hov, app.nav_hist.pressed == .Back, th) {
			draw_btn(dl, nr.back_r, .Chevron_Left, 15.0, en, false, hov, app.nav_hist.pressed == .Back, th, disabled_ink)
		}
	}
	if nr.fwd_r.w > 0 {
		en := sidebar_nav_btn_enabled(app, .Forward)
		hov := interactive && rect_contains(nr.fwd_r, mx, my)
		if !skin_draw_nav_orb(dl, nr.fwd_r, .Chevron_Right, en, hov, app.nav_hist.pressed == .Forward, th) {
			draw_btn(dl, nr.fwd_r, .Chevron_Right, 15.0, en, false, hov, app.nav_hist.pressed == .Forward, th, disabled_ink)
		}
	}
	if nr.canvas_r.w > 0 {
		open := canvas_is_open()
		// Active highlight only once zoomed out (z < 1) so the first pinch frame and last
		// fly-in frame remain pixel-identical to the session frame (canvas_tests.odin).
		active := canvas_live_is_small()
		en := open || canvas_can_open(app)
		hov := interactive && rect_contains(nr.canvas_r, mx, my)
		draw_btn(dl, nr.canvas_r, .Grid_01, 15.0, en, active, hov, app.nav_hist.pressed == .Canvas, th, disabled_ink, align_right = true)
	}
}
