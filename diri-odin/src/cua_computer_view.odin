package diri

// Side-by-Side Live Computer Review Pane (`cua_computer_view.odin`).
//
// Anti-slop design:
// - Hidden completely on threads with no computer activity (zero noise).
// - Quiet header pill ("Computer") next to Workspace opens a crisp Metal split pane
//   beside the active chat:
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
	pane_r:       Rect,
	canvas_r:     Rect,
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

// Draws the quiet header trigger pill ("Computer") to the left of `right_edge` ONLY when `tid`
// has captured computer frames. Returns the new left edge for the breadcrumb.
cua_computer_draw_header_btn :: proc(
	dl: ^Draw_List,
	th: ^Theme,
	tid: string,
	right_edge, hdr_y, hdr_h, mx, my: f32,
	blocked: bool,
) -> f32 {
	g_cua_comp.hdr_btn_vis = false
	g_cua_comp.hdr_btn_r = {}
	n, _ := cua_live_thread_frame_count(tid)
	if n == 0 do return right_edge

	lbl := "Computer"
	tw := measure_text(lbl, 12.0, .Medium)
	bw := tw + 32.0
	bh: f32 = 26.0
	r := Rect{right_edge - bw, hdr_y + (hdr_h - bh) * 0.5, bw, bh}
	g_cua_comp.hdr_btn_r = r
	g_cua_comp.hdr_btn_vis = true

	open := cua_computer_is_open_for(tid)
	hov := !blocked && rect_contains(r, mx, my)
	bg := open ? (th.dark ? th.surfaces[3] : th.surfaces[1]) : (hov ? th.hover_fill : Color{0, 0, 0, 0})
	border := (open || hov) ? th.border_strong : th.border
	draw_rect(dl, r, bg, 7.0, border, 1.0)
	draw_ui_icon(dl, .Globe_02, r.x + 12.0, r.y + r.h * 0.5, 12.5, (open || hov) ? th.text : th.text_secondary)
	draw_text_center(dl, lbl, Rect{r.x + 18.0, r.y, r.w - 22.0, r.h}, 12.0, (open || hov) ? th.text : th.text_secondary, .Medium)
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

cua_computer_draw_pane :: proc(
	dl: ^Draw_List,
	th: ^Theme,
	tid: string,
	pane: Rect,
	mx, my: f32,
	blocked: bool,
) -> bool {
	u := &g_cua_comp
	u.pane_r = pane
	u.canvas_r = {}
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

	if pane.w < 120 || pane.h < 120 do return false

	// Vertical separator hairline on the left edge
	draw_rect(dl, Rect{pane.x - 1.0, pane.y, 1.0, pane.h}, th.border)
	old_clip := clip_push(dl, pane)
	defer dl.clip = old_clip

	frame, idx, total, ok := cua_live_get_frame(tid, u.scrub_idx, context.temp_allocator)
	if !ok do return false

	delete(u.cur_url);      u.cur_url      = strings.clone(frame.url)
	delete(u.cur_surface);  u.cur_surface  = strings.clone(frame.surface)
	delete(u.cur_img_path); u.cur_img_path = strings.clone(frame.image_path)
	delete(u.cur_title);    u.cur_title    = strings.clone(frame.title)
	delete(u.cur_host);     u.cur_host     = strings.clone(frame.host)
	u.cur_step  = frame.step
	u.cur_total = total
	u.cur_idx   = idx

	// ── Top Toolbar (40 px) ──────────────────────────────────────────────────
	tb_h: f32 = 40.0
	tb := Rect{pane.x, pane.y, pane.w, tb_h}
	draw_rect(dl, Rect{tb.x, tb.y + tb.h - 1.0, tb.w, 1.0}, th.border)

	rx := tb.x + tb.w - 10.0
	bh: f32 = 24.0
	by := tb.y + (tb.h - bh) * 0.5

	// Close button
	u.close_btn_r = Rect{rx - 24.0, by, 24.0, bh}
	chov := !blocked && rect_contains(u.close_btn_r, mx, my)
	if chov do draw_rect(dl, u.close_btn_r, th.hover_fill, 6.0)
	draw_ui_icon(dl, .X_Close, u.close_btn_r.x + 12.0, u.close_btn_r.y + 12.0, 11.5, chov ? th.text : th.text_muted)
	rx = u.close_btn_r.x - 6.0

	// "Open live" button (only for http/https URLs)
	has_web_url := strings.has_prefix(frame.url, "http://") || strings.has_prefix(frame.url, "https://")
	if has_web_url {
		olbl := "Open live"
		ow := measure_text(olbl, 11.5, .Medium) + 16.0
		u.open_btn_r = Rect{rx - ow, by, ow, bh}
		ohov := !blocked && rect_contains(u.open_btn_r, mx, my)
		draw_rect(dl, u.open_btn_r, ohov ? th.hover_fill : Color{0, 0, 0, 0}, 6.0, ohov ? th.border_strong : th.border, 1.0)
		draw_text_center(dl, olbl, u.open_btn_r, 11.5, ohov ? th.text : th.text_secondary, .Medium)
		rx = u.open_btn_r.x - 6.0
	}

	// Mode segmented toggle: Pin | Interact
	pin_w := measure_text("Pin", 11.5, .Medium) + 14.0
	act_w := measure_text("Interact", 11.5, .Medium) + 14.0
	seg_w := pin_w + act_w + 4.0
	seg_r := Rect{rx - seg_w, by, seg_w, bh}
	draw_rect(dl, seg_r, th.hover_fill, 6.0, th.border, 1.0)
	u.pin_btn_r = Rect{seg_r.x + 2.0, seg_r.y + 2.0, pin_w, bh - 4.0}
	u.act_btn_r = Rect{u.pin_btn_r.x + pin_w, seg_r.y + 2.0, act_w, bh - 4.0}
	sel_fill := th.dark ? th.surfaces[3] : th.surfaces[1]
	if u.mode == .Pin {
		draw_rect(dl, u.pin_btn_r, sel_fill, 4.5, th.border, 0.5)
	} else {
		draw_rect(dl, u.act_btn_r, sel_fill, 4.5, th.border, 0.5)
	}
	draw_text_center(dl, "Pin", u.pin_btn_r, 11.5, u.mode == .Pin ? th.text : th.text_secondary, .Medium)
	draw_text_center(dl, "Interact", u.act_btn_r, 11.5, u.mode == .Interact ? th.text : th.text_secondary, .Medium)
	rx = seg_r.x - 10.0

	// Inline Device Hub audio mute toggle — shown ONLY when previewing a mirrored iPhone surface.
	when HAS_COMPUTER_USE {
		if strings.has_prefix(frame.surface, "mirror:") {
			cua_device_hub_mute_sync_disk(false)
			u.mute_btn_r = Rect{rx - 24.0, by, 24.0, bh}
			muted := cua_device_hub_is_muted()
			mhov := !blocked && rect_contains(u.mute_btn_r, mx, my)
			if muted {
				draw_rect(dl, u.mute_btn_r, mhov ? th.active_fill : th.hover_fill, 6.0, th.border, 1.0)
			} else if mhov {
				draw_rect(dl, u.mute_btn_r, th.hover_fill, 6.0)
			}
			icol := (muted || mhov) ? th.text : th.text_muted
			draw_ui_icon(dl, .Volume_Max, u.mute_btn_r.x + 12.0, u.mute_btn_r.y + 12.0, 12.5, icol)
			if muted {
				for k in 0 ..< 5 {
					f := f32(k) / 4.0
					sx := u.mute_btn_r.x + 6.5 + f * 11.0
					sy := u.mute_btn_r.y + 6.5 + f * 11.0
					draw_rect(dl, Rect{sx - 1.0, sy - 1.0, 2.0, 2.0}, icol, 1.0)
				}
			}
			tip(u.mute_btn_r, muted ? "Unmute Device Hub" : "Mute Device Hub", "", 48, blocked)
			rx = u.mute_btn_r.x - 8.0
		}
	}

	// Left title: host + url/title (plain, concise, no eyebrows)
	hdr_lbl := frame.url
	if strings.has_prefix(hdr_lbl, "https://") do hdr_lbl = hdr_lbl[8:]
	else if strings.has_prefix(hdr_lbl, "http://") do hdr_lbl = hdr_lbl[7:]
	if len(hdr_lbl) == 0 do hdr_lbl = frame.title
	if len(hdr_lbl) == 0 do hdr_lbl = "Computer"
	if len(frame.host) > 0 {
		hdr_lbl = fmt.tprintf("%s · %s", frame.host, hdr_lbl)
	}
	lbl_max := max(40.0, rx - (tb.x + 14.0))
	draw_text_ellipsized(dl, hdr_lbl, tb.x + 14.0, tb, lbl_max, 12.0, th.text, .Medium)

	// ── Bottom Step Scrubber Bar (54 px) ─────────────────────────────────────
	foot_h: f32 = 54.0
	foot := Rect{pane.x, pane.y + pane.h - foot_h, pane.w, foot_h}
	draw_rect(dl, Rect{foot.x, foot.y, foot.w, 1.0}, th.border)

	// ── Center Canvas ────────────────────────────────────────────────────────
	pad: f32 = 14.0
	vp := Rect{
		pane.x + pad,
		tb.y + tb.h + pad,
		max(60.0, pane.w - pad * 2.0),
		max(80.0, foot.y - (tb.y + tb.h) - pad * 2.0),
	}
	u.canvas_r = vp
	draw_rect(dl, vp, th.dark ? Color{0.07, 0.07, 0.08, 1.0} : Color{0.94, 0.94, 0.95, 1.0}, 8.0, th.border, 1.0)

	if len(frame.image_path) > 0 {
		nw, nh, u0, v0, u1, v1: f32
		if diri_os_image_slot(strings.clone_to_cstring(frame.image_path, context.temp_allocator), &nw, &nh, &u0, &v0, &u1, &v1) == 1 && nw > 0 && nh > 0 {
			aspect := nw / nh
			dw := vp.w - 2.0
			dh := dw / aspect
			if dh > vp.h - 2.0 {
				dh = vp.h - 2.0
				dw = dh * aspect
			}
			ir := Rect{vp.x + (vp.w - dw) * 0.5, vp.y + (vp.h - dh) * 0.5, dw, dh}
			u.img_r = ir
			draw_image_rect(dl, ir, u0, v0, u1, v1, 6.0)

			// Draw review pin marker if placed on this thread & step
			if u.pin.active && u.pin.thread_id == tid && u.pin.step == frame.step {
				px := ir.x + u.pin.nx * ir.w
				py := ir.y + u.pin.ny * ir.h
				pin_r := Rect{px - 9.0, py - 9.0, 18.0, 18.0}
				draw_rect(dl, pin_r, rgba_hex(0x059669), 9.0, Color{1, 1, 1, 0.95}, 2.0)
			}
		}
	}

	// ── Footer Row 1: Action caption + Step counter + Back to live ───────────
	row1 := Rect{foot.x + 12.0, foot.y + 6.0, foot.w - 24.0, 20.0}
	frx := row1.x + row1.w
	if u.scrub_idx >= 0 && u.scrub_idx < total - 1 {
		llbl := "Back to live"
		lw := measure_text(llbl, 11.0, .Medium) + 14.0
		u.live_btn_r = Rect{frx - lw, row1.y, lw, 20.0}
		lhov := !blocked && rect_contains(u.live_btn_r, mx, my)
		draw_rect(dl, u.live_btn_r, lhov ? th.hover_fill : Color{0, 0, 0, 0}, 5.0, th.border_strong, 1.0)
		draw_text_center(dl, llbl, u.live_btn_r, 11.0, th.text, .Medium)
		frx = u.live_btn_r.x - 8.0
	}
	step_str := fmt.tprintf("%d / %d", idx + 1, total)
	sw := measure_text(step_str, 11.0, .Regular)
	draw_text_center(dl, step_str, Rect{frx - sw, row1.y, sw, 20.0}, 11.0, th.text_muted, .Regular)
	frx -= sw + 10.0

	cap := len(frame.action) > 0 ? frame.action : (u.mode == .Pin ? "Click screen to pin feedback" : "Click screen to interact")
	draw_text_ellipsized(dl, cap, row1.x, row1, max(40.0, frx - row1.x), 11.5, th.text_secondary, .Regular)

	// ── Footer Row 2: Prev / Scrubber track / Next ───────────────────────────
	row2_y := foot.y + 30.0
	u.prev_btn_r = Rect{foot.x + 12.0, row2_y, 20.0, 18.0}
	u.next_btn_r = Rect{foot.x + foot.w - 32.0, row2_y, 20.0, 18.0}
	phov := !blocked && rect_contains(u.prev_btn_r, mx, my) && idx > 0
	nhov := !blocked && rect_contains(u.next_btn_r, mx, my) && idx < total - 1
	if phov do draw_rect(dl, u.prev_btn_r, th.hover_fill, 4.0)
	if nhov do draw_rect(dl, u.next_btn_r, th.hover_fill, 4.0)
	draw_ui_icon(dl, .Chevron_Left, u.prev_btn_r.x + 10.0, u.prev_btn_r.y + 9.0, 11.0, idx > 0 ? th.text_secondary : th.text_muted)
	draw_ui_icon(dl, .Chevron_Right, u.next_btn_r.x + 10.0, u.next_btn_r.y + 9.0, 11.0, idx < total - 1 ? th.text_secondary : th.text_muted)

	scrub_x := u.prev_btn_r.x + u.prev_btn_r.w + 8.0
	scrub_w := max(24.0, u.next_btn_r.x - 8.0 - scrub_x)
	u.scrubber_r = Rect{scrub_x, row2_y, scrub_w, 18.0}
	track_r := Rect{scrub_x, row2_y + 7.0, scrub_w, 4.0}
	draw_rect(dl, track_r, th.border, 2.0)
	frac := total > 1 ? f32(idx) / f32(total - 1) : 1.0
	fill_w := max(4.0, scrub_w * frac)
	draw_rect(dl, Rect{track_r.x, track_r.y, fill_w, 4.0}, th.text_secondary, 2.0)
	knob_x := clamp(track_r.x + scrub_w * frac - 5.0, track_r.x, track_r.x + scrub_w - 10.0)
	draw_rect(dl, Rect{knob_x, row2_y + 4.0, 10.0, 10.0}, th.text, 5.0)
	return false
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
		_ = create_browser_session(app, -2, u.cur_url)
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
	return true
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
