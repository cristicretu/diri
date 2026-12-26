package diri

// Side-by-Side Live Computer Review Pane (`cua_computer_view.odin`).
//
// Anti-slop design:
// - Hidden completely on threads with no computer activity (zero noise).
// - "Computer" next to the branch opens a pane beside the active chat, laid out like a split's:
//   its title and controls are in the toolbar row, and the divider starts under that row.
//     1. Live view + 32-step time-travel scrubber ("Back to live" only when scrubbed).
//     2. Smart "Pin" mode (default): click any pixel on the app preview -> drops a marker,
//        attaches the screenshot + exact URL/step/coordinates into the chat composer.
//     3. "Interact" mode: click directly on the preview to click the live background
//        tab / macOS app / remote VPS surface without stealing window focus.
//     4. "Open live": 1-click opens the previewed URL in a native WKWebView browser tab.

import "core:fmt"
import "core:strings"

Cua_Computer_Mode :: enum u8 {
	Pin      = 0, // Click drops a review pin & attaches frame + coords to chat composer
	Interact = 1, // Click dispatches a real background click to the live surface
}

Cua_Computer_Pin :: struct {
	active:    bool,
	thread_id: string,
	step:      int,
	nx, ny:    f32,
}

Cua_Computer_View :: struct {
	open:         bool,
	thread_id:    string,
	scrub_idx:    int, // -1 = pinned to live head frame
	mode:         Cua_Computer_Mode,
	pin:          Cua_Computer_Pin,

	// Hit-test geometry updated each frame during draw
	hdr_btn_r:    Rect,
	hdr_btn_vis:  bool,
	head_r:       Rect, // the pane's part of the toolbar row
	pane_r:       Rect, // all of it, the title included
	img_r:        Rect,
	pin_btn_r:    Rect,
	act_btn_r:    Rect,
	open_btn_r:   Rect,
	mute_btn_r:   Rect,
	close_btn_r:  Rect,
	prev_btn_r:   Rect,
	next_btn_r:   Rect,
	live_btn_r:   Rect,
	scrubber_r:   Rect,
	cur_url:      string,
	cur_surface:  string,
	cur_img_path: string,
	cur_title:    string,
	cur_host:     string,
	cur_step:     int,
	cur_total:    int,
	cur_idx:      int,
}

g_cua_comp: Cua_Computer_View = {scrub_idx = -1, mode = .Pin}

cua_computer_is_open_for :: proc(tid: string) -> bool {
	if !g_cua_comp.open || len(tid) == 0 do return false
	if g_cua_comp.thread_id != tid do return false
	n, _ := cua_live_thread_frame_count(tid)
	return n > 0
}

cua_computer_toggle :: proc(tid: string) {
	if len(tid) == 0 do return
	if g_cua_comp.open && g_cua_comp.thread_id == tid {
		g_cua_comp.open = false
		return
	}
	delete(g_cua_comp.thread_id)
	g_cua_comp.thread_id = strings.clone(tid)
	g_cua_comp.open = true
	side_chat_close(&g_app, tid) // one pane beside a chat
	g_cua_comp.scrub_idx = -1
}

cua_computer_close :: proc() {
	g_cua_comp.open = false
	delete(g_cua_comp.thread_id)
	g_cua_comp.thread_id = ""
}

// Splits the chat sheet cleanly when Computer review pane is open on `tid`.
// Returns (chat_sheet, computer_pane, pane_visible).
cua_computer_split_sheet :: proc(sheet: Rect, tid: string) -> (chat_r, comp_r: Rect, visible: bool) {
	if !cua_computer_is_open_for(tid) || sheet.w < 720.0 {
		return sheet, {}, false
	}
	pane_w := clamp(sheet.w * 0.45, 340.0, 560.0)
	chat_w := max(360.0, sheet.w - pane_w - 1.0)
	pane_w = sheet.w - chat_w - 1.0
	return Rect{sheet.x, sheet.y, chat_w, sheet.h},
	       Rect{sheet.x + chat_w + 1.0, sheet.y, pane_w, sheet.h},
	       true
}

// "Computer" in the chat's toolbar row, ending at `right_edge`: only when `tid` has captured frames,
// and not while its pane is open, which has its own title and ✕. Returns the breadcrumb's new right end.
cua_computer_draw_header_btn :: proc(
	dl: ^Draw_List,
	th: ^Theme,
	tid: string,
	right_edge, hdr_y, hdr_h, mx, my: f32,
	blocked, pane_open: bool,
) -> f32 {
	g_cua_comp.hdr_btn_vis = false
	g_cua_comp.hdr_btn_r = {}
	n, _ := cua_live_thread_frame_count(tid)
	if n == 0 || pane_open do return right_edge

	// The same control as the branch beside it (toolbar_draw_branch).
	lbl := "Computer"
	bw := measure_text(lbl, TOOLBAR_GIT_PT, .Regular) + 37.0
	r := Rect{right_edge - bw, hdr_y + (hdr_h - 26.0) * 0.5, bw, 26.0}
	g_cua_comp.hdr_btn_r = r
	g_cua_comp.hdr_btn_vis = true
	cy := r.y + r.h * 0.5
	if !blocked && rect_contains(r, mx, my) do draw_rect(dl, r, th.hover_fill, 7.0)
	draw_ui_icon(dl, .Globe_02, r.x + 16.0, cy, 13.0, th.text_muted)
	draw_text_centered_y(dl, lbl, r.x + 27.0, r, TOOLBAR_GIT_PT, th.text_secondary, .Regular)
	return r.x - 8.0
}

// Formats a clean, high-signal pin context string for the chat composer (zero context leakage).
cua_computer_format_pin_context :: proc(url, title, host: string, step: int, nx, ny: f32, allocator := context.temp_allocator) -> string {
	target := url
	if len(target) == 0 do target = title
	if len(target) == 0 do target = "current view"
	if strings.has_prefix(target, "https://") do target = target[8:]
	else if strings.has_prefix(target, "http://") do target = target[7:]
	px := int(clamp(nx * 100.0 + 0.5, 0.0, 100.0))
	py := int(clamp(ny * 100.0 + 0.5, 0.0, 100.0))
	if len(host) > 0 {
		return fmt.aprintf("[%s · %s · step %d · %d%%, %d%%] ", host, target, step, px, py, allocator = allocator)
	}
	return fmt.aprintf("[%s · step %d · %d%%, %d%%] ", target, step, px, py, allocator = allocator)
}

// `pane` is the whole pane from the top of the sheet; its first `hdr_h` are the toolbar row, where
// the ✕ is at `close_r`.
cua_computer_draw_pane :: proc(
	dl: ^Draw_List,
	th: ^Theme,
	tid: string,
	pane: Rect,
	hdr_h: f32,
	close_r: Rect,
	mx, my: f32,
	blocked: bool,
) {
	u := &g_cua_comp
	u.pane_r = pane
	u.head_r = Rect{pane.x, pane.y, pane.w, hdr_h}
	u.img_r = {}
	u.pin_btn_r = {}
	u.act_btn_r = {}
	u.open_btn_r = {}
	u.mute_btn_r = {}
	u.close_btn_r = {}
	u.prev_btn_r = {}
	u.next_btn_r = {}
	u.live_btn_r = {}
	u.scrubber_r = {}

	if pane.w < 120 || pane.h < 120 + hdr_h do return

	// Under the toolbar row, as a split's divider: the row runs unbroken across both.
	draw_rect(dl, Rect{pane.x - 1.0, pane.y + hdr_h, 1.0, pane.h - hdr_h}, th.border)
	old_clip := clip_push(dl, pane)
	defer dl.clip = old_clip

	frame, idx, total, ok := cua_live_get_frame(tid, u.scrub_idx, context.temp_allocator)
	if !ok do return

	delete(u.cur_url);      u.cur_url      = strings.clone(frame.url)
	delete(u.cur_surface);  u.cur_surface  = strings.clone(frame.surface)
	delete(u.cur_img_path); u.cur_img_path = strings.clone(frame.image_path)
	delete(u.cur_title);    u.cur_title    = strings.clone(frame.title)
	delete(u.cur_host);     u.cur_host     = strings.clone(frame.host)
	u.cur_step  = frame.step
	u.cur_total = total
	u.cur_idx   = idx

	// ── Title, in the toolbar row ────────────────────────────────────────────
	cy := close_r.y + close_r.h * 0.5
	icon_btn :: proc(dl: ^Draw_List, r: Rect, mx, my: f32, blocked: bool, label: string, th: ^Theme) -> Color {
		hov := !blocked && rect_contains(r, mx, my)
		if hov do draw_rect(dl, r, th.hover_fill, 7.0)
		tip_hov(hov, r, label)
		return hov ? th.text : th.text_muted
	}

	u.close_btn_r = close_r
	draw_close_icon(dl, close_r.x + close_r.w * 0.5, cy, icon_btn(dl, close_r, mx, my, blocked, "Close", th))
	rx := close_r.x - 2.0

	if strings.has_prefix(frame.url, "http://") || strings.has_prefix(frame.url, "https://") {
		u.open_btn_r = Rect{rx - TOOLBAR_BTN, close_r.y, TOOLBAR_BTN, TOOLBAR_BTN}
		open_tip := "Open in a browser tab" when HAS_BROWSER else "Open in browser"
		col := icon_btn(dl, u.open_btn_r, mx, my, blocked, open_tip, th)
		draw_ui_icon(dl, .Link_External_01, u.open_btn_r.x + TOOLBAR_BTN * 0.5, cy, 13.0, col)
		rx = u.open_btn_r.x - 2.0
	}

	// Sound of the mirrored iPhone: only while one is on screen.
	when HAS_DEVICE_HUB_MUTE {
		if strings.has_prefix(frame.surface, "mirror:") {
			cua_device_hub_mute_sync_disk(false)
			u.mute_btn_r = Rect{rx - TOOLBAR_BTN, close_r.y, TOOLBAR_BTN, TOOLBAR_BTN}
			muted := cua_device_hub_is_muted()
			col := icon_btn(dl, u.mute_btn_r, mx, my, blocked, muted ? "Unmute Device Hub" : "Mute Device Hub", th)
			bx := u.mute_btn_r.x + TOOLBAR_BTN * 0.5
			draw_ui_icon(dl, .Volume_Max, bx, cy, 13.0, col)
			if muted {
				for k in 0 ..< 5 {
					d := -5.5 + f32(k) * 2.75
					draw_rect(dl, Rect{bx + d - 1.0, cy + d - 1.0, 2.0, 2.0}, col, 1.0)
				}
			}
			rx = u.mute_btn_r.x - 2.0
		}
	}

	// Pin | Interact, the same switch as the Changes pane's (diff_view_draw_header).
	pin_w := measure_text("Pin", 12.0, .Regular) + 16.0
	act_w := measure_text("Interact", 12.0, .Regular) + 16.0
	seg_r := Rect{rx - 6.0 - (pin_w + act_w + 6.0), cy - 13.0, pin_w + act_w + 6.0, 26.0}
	draw_rect(dl, seg_r, th.hover_fill, 13.0, th.border, 1.0)
	u.pin_btn_r = Rect{seg_r.x + 3.0, seg_r.y + 3.0, pin_w, 20.0}
	u.act_btn_r = Rect{u.pin_btn_r.x + pin_w, seg_r.y + 3.0, act_w, 20.0}
	for m in Cua_Computer_Mode {
		r := m == .Pin ? u.pin_btn_r : u.act_btn_r
		sel := u.mode == m
		hov := !blocked && rect_contains(r, mx, my)
		if sel do draw_rect(dl, r, th.dark ? th.surfaces[3] : th.surfaces[1], 10.0, th.border, 0.5)
		else if hov do draw_rect(dl, r, th.hover_fill, 10.0)
		draw_text_center(dl, m == .Pin ? "Pin" : "Interact", r, 12.0, sel ? th.text : th.text_secondary, .Regular)
		tip_hov(hov, r, m == .Pin ? "Click the picture to add that spot to your message" : "Click the picture to click in the app")
	}

	title := frame.url
	if strings.has_prefix(title, "https://") do title = title[8:]
	else if strings.has_prefix(title, "http://") do title = title[7:]
	if len(title) == 0 do title = frame.title
	if len(title) == 0 do title = "Computer"
	if len(frame.host) > 0 do title = fmt.tprintf("%s · %s", frame.host, title)
	tx := pane.x + 14.0
	draw_ui_icon(dl, .Globe_02, tx + 7.0, cy, 13.0, th.text_muted)
	tx += TOOLBAR_MARK_W + 6.0
	draw_text_ellipsized(dl, title, tx, Rect{tx, cy - 10.0, 0, 20.0}, seg_r.x - 10.0 - tx, 12.5, th.text, .Regular)

	// ── What was done, and the steps ─────────────────────────────────────────
	pad: f32 = 14.0
	foot_h: f32 = total > 1 ? 60.0 : 38.0
	foot := Rect{pane.x + pad, pane.y + pane.h - foot_h, pane.w - pad * 2.0, foot_h}
	row1 := Rect{foot.x, foot.y + 4.0, foot.w, 22.0}
	frx := row1.x + row1.w
	if total > 1 {
		if idx < total - 1 {
			lbl := "Back to live"
			lw := measure_text(lbl, 12.0, .Regular) + 16.0
			u.live_btn_r = Rect{frx - lw, row1.y, lw, row1.h}
			hov := !blocked && rect_contains(u.live_btn_r, mx, my)
			draw_rect(dl, u.live_btn_r, hov ? th.hover_fill : Color{}, 7.0, th.border, 1.0)
			draw_text_center(dl, lbl, u.live_btn_r, 12.0, hov ? th.text : th.text_secondary, .Regular)
			frx = u.live_btn_r.x - 8.0
		}
		step := fmt.tprintf("%d / %d", idx + 1, total)
		sw := measure_text(step, 11.5, .Tabular)
		draw_text_centered_y(dl, step, frx - sw, row1, 11.5, th.text_muted, .Tabular)
		frx -= sw + 10.0
	}
	draw_text_ellipsized(dl, frame.action, row1.x, row1, frx - row1.x, 12.0, th.text_secondary, .Regular)

	if total > 1 {
		ry := row1.y + row1.h + 4.0
		u.prev_btn_r = Rect{foot.x - 5.0, ry, 22.0, 22.0} // the chevrons, not their boxes, line up with the text
		u.next_btn_r = Rect{foot.x + foot.w - 17.0, ry, 22.0, 22.0}
		for r, k in ([2]Rect{u.prev_btn_r, u.next_btn_r}) {
			on := k == 0 ? idx > 0 : idx < total - 1
			hov := on && !blocked && rect_contains(r, mx, my)
			if hov do draw_rect(dl, r, th.hover_fill, 7.0)
			col := hov ? th.text : th.text_secondary
			if !on {
				col = th.text_muted
				col[3] *= 0.36
			}
			draw_ui_icon(dl, k == 0 ? .Chevron_Left : .Chevron_Right, r.x + 11.0, r.y + 11.0, 11.0, col)
		}
		sx := u.prev_btn_r.x + u.prev_btn_r.w + 6.0
		sw := max(24.0, u.next_btn_r.x - 6.0 - sx)
		u.scrubber_r = Rect{sx, ry, sw, 22.0}
		// The knob's centre runs from end to end of the track, less its own half.
		kx := sx + 5.0 + (sw - 10.0) * f32(idx) / f32(total - 1)
		draw_rect(dl, Rect{sx, ry + 9.5, sw, 3.0}, th.border, 1.5)
		draw_rect(dl, Rect{sx, ry + 9.5, kx - sx, 3.0}, th.text_muted, 1.5)
		draw_rect(dl, Rect{kx - 5.0, ry + 6.0, 10.0, 10.0}, th.text, 5.0)
	}

	// ── The picture, on the pane itself ──────────────────────────────────────
	stage := Rect{pane.x + pad, pane.y + hdr_h + 6.0, pane.w - pad * 2.0, foot.y - pane.y - hdr_h - 14.0}
	if len(frame.image_path) == 0 || stage.w < 20 || stage.h < 20 do return
	nw, nh, u0, v0, u1, v1: f32
	if diri_os_image_slot(strings.clone_to_cstring(frame.image_path, context.temp_allocator), &nw, &nh, &u0, &v0, &u1, &v1) != 1 || nw <= 0 || nh <= 0 do return
	k := min(stage.w / nw, stage.h / nh)
	ir := Rect{stage.x + (stage.w - nw * k) * 0.5, stage.y + (stage.h - nh * k) * 0.5, nw * k, nh * k}
	u.img_r = ir
	draw_rect(dl, Rect{ir.x - 1.0, ir.y - 1.0, ir.w + 2.0, ir.h + 2.0}, th.border_strong, 9.0)
	draw_image_rect(dl, ir, u0, v0, u1, v1, 8.0)

	if u.pin.active && u.pin.thread_id == tid && u.pin.step == frame.step {
		px, py := ir.x + u.pin.nx * ir.w, ir.y + u.pin.ny * ir.h
		draw_rect(dl, Rect{px - 8.0, py - 8.0, 16.0, 16.0}, th.status_active, 8.0, Color{1, 1, 1, 0.96}, 2.0)
	}
}

// Handles clicks on the header button or inside the open Computer pane. Returns true if consumed.
cua_computer_click :: proc(app: ^App_State, tid: string, mx, my: f32) -> bool {
	u := &g_cua_comp
	if u.hdr_btn_vis && rect_contains(u.hdr_btn_r, mx, my) {
		cua_computer_toggle(tid)
		return true
	}
	if !cua_computer_is_open_for(tid) || !rect_contains(u.pane_r, mx, my) do return false

	if rect_contains(u.close_btn_r, mx, my) {
		cua_computer_close()
		return true
	}
	if rect_contains(u.pin_btn_r, mx, my) {
		u.mode = .Pin
		return true
	}
	if rect_contains(u.act_btn_r, mx, my) {
		u.mode = .Interact
		return true
	}
	if u.open_btn_r.w > 0 && rect_contains(u.open_btn_r, mx, my) && len(u.cur_url) > 0 {
		when HAS_BROWSER {
			_ = create_browser_session(app, -2, u.cur_url)
		} else {
			open_clicked_link(u.cur_url, 0)
		}
		return true
	}
	if u.mute_btn_r.w > 0 && rect_contains(u.mute_btn_r, mx, my) {
		_ = cua_device_hub_mute_toggle()
		return true
	}
	if u.live_btn_r.w > 0 && rect_contains(u.live_btn_r, mx, my) {
		u.scrub_idx = -1
		return true
	}
	if rect_contains(u.prev_btn_r, mx, my) && u.cur_idx > 0 {
		u.scrub_idx = u.cur_idx - 1
		return true
	}
	if rect_contains(u.next_btn_r, mx, my) && u.cur_idx < u.cur_total - 1 {
		next := u.cur_idx + 1
		u.scrub_idx = (next >= u.cur_total - 1) ? -1 : next
		return true
	}
	if u.scrubber_r.w > 0 && rect_contains(u.scrubber_r, mx, my) && u.cur_total > 1 {
		t := clamp((mx - u.scrubber_r.x) / u.scrubber_r.w, 0.0, 1.0)
		target := int(t * f32(u.cur_total - 1) + 0.5)
		u.scrub_idx = (target >= u.cur_total - 1) ? -1 : target
		return true
	}

	// Click on the preview canvas itself!
	if u.img_r.w > 0 && rect_contains(u.img_r, mx, my) {
		nx := clamp((mx - u.img_r.x) / u.img_r.w, 0.0, 1.0)
		ny := clamp((my - u.img_r.y) / u.img_r.h, 0.0, 1.0)
		if u.mode == .Pin {
			delete(u.pin.thread_id)
			u.pin = Cua_Computer_Pin{
				active    = true,
				thread_id = strings.clone(tid),
				step      = u.cur_step,
				nx        = nx,
				ny        = ny,
			}
			if len(u.cur_img_path) > 0 {
				_ = composer_add_attachment(app, u.cur_img_path)
			}
			ctx_str := cua_computer_format_pin_context(u.cur_url, u.cur_title, u.cur_host, u.cur_step, nx, ny, context.temp_allocator)
			_ = field_append_text(&app.composer_field, ctx_str, true)
			app.beh.focused_id = ID_COMPOSER_INPUT
			return true
		}
		if u.mode == .Interact && len(u.cur_surface) > 0 {
			_ = cua_live_click_surface_async(u.cur_surface, tid, app.client.sock_path, nx, ny)
			return true
		}
	}
	return !rect_contains(u.head_r, mx, my) // the title moves the window, as the rest of the row does
}

cua_computer_key :: proc(tid: string, key: Key_Code) -> bool {
	u := &g_cua_comp
	if !cua_computer_is_open_for(tid) do return false
	#partial switch key {
	case .Escape:
		cua_computer_close()
		return true
	}
	return false
}
