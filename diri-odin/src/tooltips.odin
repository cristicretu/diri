package diri

import "core:fmt"
import "core:strings"
import "core:testing"

// ── Tooltips: one helper for every control ──────────────────────────────────
// A control offers its tooltip while it draws: `tip(rect, label, shortcut)` (or `tip_hov` when it already
// knows it is hovered). The last offer under the pointer wins (drawn last = on top). At the end of the
// frame `tip_frame_end` runs the timing state machine and `draw_tip` paints the one visible tooltip.
//
// Timing (Emil Kowalski): the first tooltip waits TIP_DELAY on a still pointer. Once one has shown,
// moving to another control within TIP_SKIP shows its tooltip at once, with no animation. Pressing a
// control hides its tooltip until the pointer leaves it. The wait schedules one redraw
// (diri_os_request_render_after); nothing polls.
//
// Cost per frame: a rect test per offered control, no allocation. Text is copied once when it changes.

TIP_DELAY :: 0.5
TIP_SKIP :: 0.3

Tip_Machine :: struct {
	hover_id:    u64,
	hover_since: f64,
	visible:     bool,
	instant:     bool, // shown without the delay: no entrance animation
	last_hidden: f64,  // when a visible tooltip last hid (skip-delay window; 0 = never)
	pressed_id:  u64,  // pressed while hovered: stays hidden until the pointer leaves it
}

// Advances the machine for this frame's hovered control (`cand` 0 = none). Returns the seconds until
// the pending tooltip is due (0 = nothing pending).
tip_machine_step :: proc(m: ^Tip_Machine, cand: u64, now: f64, pressed: bool) -> (wake_in: f64) {
	hide :: proc(m: ^Tip_Machine, now: f64) {
		if m.visible {
			m.visible = false
			m.last_hidden = now
		}
	}
	if cand == 0 {
		hide(m, now)
		m.hover_id = 0
		m.pressed_id = 0
		return 0
	}
	if pressed {
		m.visible = false
		m.last_hidden = -1000 // a press ends the warm window
		m.pressed_id = cand
		m.hover_id = cand
		return 0
	}
	if m.pressed_id != 0 {
		if cand == m.pressed_id do return 0
		m.pressed_id = 0
	}
	if cand != m.hover_id {
		warm := m.visible || (m.last_hidden != 0 && now - m.last_hidden <= TIP_SKIP)
		m.hover_id = cand
		m.hover_since = now
		if warm {
			m.visible = true
			m.instant = true
			return 0
		}
		m.visible = false
	}
	if m.visible do return 0
	if now - m.hover_since >= TIP_DELAY {
		m.visible = true
		m.instant = false
		return 0
	}
	return TIP_DELAY - (now - m.hover_since)
}

Tip_Frame :: struct {
	m:         Tip_Machine,
	mx, my:    f32,
	// This frame's offer
	cand_id:   u64,
	cand_r:    Rect,
	cand_lbl:  string,
	cand_sc:   string,
	cand_up:   bool,
	// What is shown (copied: it outlives the frame while fading out)
	text:      [160]u8,
	text_n:    int,
	sc:        [32]u8,
	sc_n:      int,
	anchor:    Rect,
	up:        bool, // above its control: a note that stays up, kept off what is below it
	vis:       Spring,
	// Web pages showing this frame. They are native views above everything drawn here.
	pages:     [4]Rect,
	page_n:    int,
}

g_tip: Tip_Frame

tip_frame_begin :: proc(mx, my: f32) {
	g_tip.mx, g_tip.my = mx, my
	g_tip.cand_id = 0
	g_tip.page_n = 0
}

// A live web page is on screen at `r` this frame: the tooltip must stay off it to be seen.
tip_page_shown :: proc(r: Rect) {
	if g_tip.page_n >= len(g_tip.pages) do return
	g_tip.pages[g_tip.page_n] = r
	g_tip.page_n += 1
}

@(private = "file")
tip_hash :: proc(s: string, key: int) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for i in 0 ..< len(s) do h = (h ~ u64(s[i])) * 0x100000001b3
	h = (h ~ u64(key + 1)) * 0x100000001b3
	return h | 1
}

// Offers a tooltip for a control drawn at `r` when the pointer is over it. `key` separates controls
// that share a label (row 3's Snooze vs row 4's); pass `blocked` when an overlay covers the control.
tip :: proc(r: Rect, label: string, shortcut := "", key := 0, blocked := false) {
	if blocked || r.w <= 0 || len(label) == 0 do return
	if !rect_contains(r, g_tip.mx, g_tip.my) do return
	g_tip.cand_id = tip_hash(label, key)
	g_tip.cand_r = r
	g_tip.cand_lbl = label
	g_tip.cand_sc = key_label(shortcut)
	g_tip.cand_up = false
}

// Same, for a control that already computed its own hover (with its own blocking rules).
tip_hov :: proc(hov: bool, r: Rect, label: string, shortcut := "", key := 0, up := false) {
	if !hov || len(label) == 0 do return
	g_tip.cand_id = tip_hash(label, key)
	g_tip.cand_r = r
	g_tip.cand_lbl = label
	g_tip.cand_sc = key_label(shortcut)
	g_tip.cand_up = up
}

// Runs the timing machine. `pressed` = the mouse button is down. Returns true while animating.
tip_frame_end :: proc(now: f64, dt: f32, pressed: bool) -> bool {
	t := &g_tip
	wake := tip_machine_step(&t.m, t.cand_id, now, pressed)
	if wake > 0 do diri_os_request_render_after(f64(wake) * 1000.0 + 4.0)
	if t.m.visible && t.cand_id != 0 {
		t.text_n = copy(t.text[:], t.cand_lbl)
		t.sc_n = copy(t.sc[:], t.cand_sc)
		t.anchor = t.cand_r
		t.up = t.cand_up
		t.vis.target = 1
		if t.m.instant do t.vis = spring_init(1)
	} else {
		t.vis.target = 0
		if pressed || t.m.hover_id != 0 do t.vis = spring_init(0) // pressed, or waiting on a new control: gone now
	}
	return spring_step(&t.vis, dt, 0.09)
}

TIP_PT :: f32(11.5)
TIP_H :: f32(24.0)
TIP_GAP :: f32(6.0)

// Places the tooltip below its control (above if `up`), above when that would leave the window or go
// behind a web page; never over it.
tip_place :: proc(anchor: Rect, w, h, vp_w, vp_h: f32, pages: []Rect = nil, up := false) -> Rect {
	behind_page :: proc(r: Rect, pages: []Rect) -> bool {
		for p in pages {
			if r.x < p.x + p.w && p.x < r.x + r.w && r.y < p.y + p.h && p.y < r.y + r.h do return true
		}
		return false
	}
	x := clamp(anchor.x + (anchor.w - w) * 0.5, 8.0, max(8.0, vp_w - w - 8.0))
	y := anchor.y + anchor.h + TIP_GAP
	above := anchor.y - h - TIP_GAP
	if up && above >= 8 {
		y = above
	} else if y + h > vp_h - 8.0 {
		y = above
	} else if behind_page({x, y, w, h}, pages) && above >= 0 && !behind_page({x, above, w, h}, pages) {
		y = above
	}
	return Rect{x, y, w, h}
}

draw_tip :: proc(dl: ^Draw_List, vp_w, vp_h: f32, th: ^Theme) {
	t := &g_tip
	a := t.vis.value
	if a <= 0.02 || t.text_n == 0 do return
	lbl := string(t.text[:t.text_n])
	sc := string(t.sc[:t.sc_n])
	lw := measure_text(lbl, TIP_PT, .Regular)
	sw: f32 = len(sc) > 0 ? measure_text(sc, TIP_PT, .Regular) + 8.0 : 0
	r := tip_place(t.anchor, lw + sw + 18.0, TIP_H, vp_w, vp_h, t.pages[:t.page_n], t.up)
	over := over_pages_begin(dl, r, 16) // over_pages.odin: where no side of the control is off the page
	defer over_pages_end(dl, over)
	if !t.m.instant do r = rect_scale_center(r, 0.96 + 0.04 * a)
	bg := th.tooltip_bg
	bg[3] *= a
	fg := th.tooltip_fg
	fg[3] *= a
	tip_r := skin_tooltip_radius(th, 7.0)
	if !skin_draw_tooltip(dl, r, th, a) {
		tip_bdr := theme_skin(th).id != .Default ? th.border_strong : th.border
		tip_bw: f32 = theme_skin(th).id != .Default ? 1.0 : 0.5
		if theme_skin(th).chrome_material != .Classic_Bevel {
			draw_shadow(dl, r, tip_r, 10.0, 3.0, Color{0, 0, 0, (th.dark ? 0.32 : 0.14) * a})
		}
		draw_rect(dl, r, bg, tip_r, tip_bdr, tip_bw)
	}
	draw_text_centered_y(dl, lbl, r.x + 9.0, r, TIP_PT, fg, .Regular)
	if len(sc) > 0 {
		sc_col := fg
		sc_col[3] *= 0.55
		draw_text_centered_y(dl, sc, r.x + 9.0 + lw + 8.0, r, TIP_PT, sc_col, .Regular)
	}
}

// ── Tests ───────────────────────────────────────────────────────────────────

@(test)
test_tip_delay_then_skip_delay :: proc(t: ^testing.T) {
	m: Tip_Machine
	m.last_hidden = -1000
	A, B, C :: u64(11), u64(22), u64(33)
	// First hover waits the full delay.
	w := tip_machine_step(&m, A, 0.0, false)
	testing.expect(t, !m.visible && w > 0.49 && w <= 0.5)
	_ = tip_machine_step(&m, A, 0.3, false)
	testing.expect(t, !m.visible)
	_ = tip_machine_step(&m, A, 0.51, false)
	testing.expect(t, m.visible && !m.instant)
	// Straight onto a neighbour: instant, no animation.
	_ = tip_machine_step(&m, B, 0.6, false)
	testing.expect(t, m.visible && m.instant)
	// Through a gap shorter than the skip window: still instant.
	_ = tip_machine_step(&m, 0, 0.7, false)
	testing.expect(t, !m.visible)
	_ = tip_machine_step(&m, C, 0.9, false)
	testing.expect(t, m.visible && m.instant)
	// A long gap goes cold again.
	_ = tip_machine_step(&m, 0, 1.0, false)
	w = tip_machine_step(&m, A, 1.5, false)
	testing.expect(t, !m.visible && w > 0.4)
	_ = tip_machine_step(&m, A, 2.01, false)
	testing.expect(t, m.visible && !m.instant)
}

@(test)
test_tip_press_hides_until_leave :: proc(t: ^testing.T) {
	m: Tip_Machine
	m.last_hidden = -1000
	A, B :: u64(5), u64(7)
	_ = tip_machine_step(&m, A, 0, false)
	_ = tip_machine_step(&m, A, 0.6, false)
	testing.expect(t, m.visible)
	_ = tip_machine_step(&m, A, 0.7, true)
	testing.expect(t, !m.visible)
	// Released but still over it, even long after: stays hidden.
	_ = tip_machine_step(&m, A, 2.0, false)
	testing.expect(t, !m.visible)
	// A press does not warm the neighbour: it waits the delay.
	w := tip_machine_step(&m, B, 2.1, false)
	testing.expect(t, !m.visible && w > 0.4)
	_ = tip_machine_step(&m, B, 2.7, false)
	testing.expect(t, m.visible)
}

@(test)
test_tip_place_never_covers_control :: proc(t: ^testing.T) {
	// Near the bottom edge it flips above; near the right edge it stays on screen.
	r := tip_place(Rect{900, 770, 24, 24}, 120, TIP_H, 1000, 800)
	testing.expect(t, r.y + r.h <= 770)
	testing.expect(t, r.x + r.w <= 992)
	r = tip_place(Rect{10, 10, 24, 24}, 80, TIP_H, 1000, 800)
	testing.expect(t, r.y >= 34)
}

// A web page is drawn above the app, so a tooltip over one cannot be seen.
@(test)
test_tip_place_stays_off_web_pages :: proc(t: ^testing.T) {
	W, H :: f32(1000), f32(800)
	hits :: proc(a, b: Rect) -> bool {
		return a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
	}
	for tier in ([2]Size_Tier{.Default, .Compact}) {
		// Two browsers, one above the other: the lower one's tooltips fit in its own header.
		up := compute_browser_toolbar_geom(Rect{260, 49, 732, 340}, tier, true)
		low := compute_browser_toolbar_geom(Rect{260, 430, 732, 360}, tier, true)
		pages := [2]Rect{up.webview_r, low.webview_r}
		for g in ([2]Browser_Toolbar_Geom{up, low}) {
			for b in ([8]Rect{g.back_r, g.fwd_r, g.reload_r, g.servers_r, g.annot_r, g.vp_r, g.rotate_r, g.ext_r}) {
				testing.expect(t, b.w > 0)
				r := tip_place(b, 190, TIP_H, W, H, pages[:])
				testing.expect(t, !hits(r, pages[0]) && !hits(r, pages[1]), "clear of both pages")
				testing.expect(t, !hits(r, b) && r.y >= 0 && r.x + r.w <= W - 8, "off the button, in the window")
				// No page showing (a new tab, or a menu is open): below, as everywhere else.
				testing.expect(t, tip_place(b, 190, TIP_H, W, H).y > b.y)
			}
		}
	}
}

@(test)
test_browser_buttons_say_what_they_do :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	saved_tip, saved_loc := g_tip, g_app.locale
	defer {g_tip = saved_tip; g_app.locale = saved_loc; g_tip_browser = {}}
	offered :: proc(g: Browser_Toolbar_Geom, r: Rect, loading := false) -> string {
		tip_frame_begin(r.x + r.w * 0.5, r.y + r.h * 0.5)
		tips_browser(g, loading, false)
		return g_tip.cand_id != 0 ? g_tip.cand_lbl : ""
	}
	g := compute_browser_toolbar_geom(Rect{0, 0, 900, 600}, .Default, true)
	g_app.locale = .EN
	tip_browser_name_set("")
	testing.expect_value(t, offered(g, g.back_r), "Back")
	testing.expect_value(t, offered(g, g.fwd_r), "Forward")
	testing.expect_value(t, offered(g, g.reload_r), "Reload")
	testing.expect_value(t, offered(g, g.reload_r, true), "Stop loading")
	testing.expect_value(t, offered(g, g.servers_r), "Dev servers")
	testing.expect_value(t, offered(g, g.annot_r), "Mark up the page for the chat")
	testing.expect_value(t, offered(g, g.vp_r), "Screen size")
	testing.expect_value(t, offered(g, g.rotate_r), "Rotate")
	testing.expect_value(t, offered(g, g.ext_r), "Open in default browser")
	tip_browser_name_set("Helium")
	testing.expect_value(t, offered(g, g.ext_r), "Open in Helium")
	// Formatted label must survive a temp_allocator reset before tip_frame_end copies it.
	free_all(context.temp_allocator)
	testing.expect_value(t, g_tip.cand_lbl, "Open in Helium")
	g_app.locale = .ES
	testing.expect_value(t, offered(g, g.ext_r), "Abrir en Helium")
	g_app.locale = .ZH
	testing.expect_value(t, offered(g, g.ext_r), "在 Helium 中打开")
	for loc in ([]Locale{.JA, .KO}) {
		g_app.locale = loc
		lbl := offered(g, g.ext_r)
		testing.expectf(t, len(lbl) > len("Helium") && strings.contains(lbl, "Helium") && !strings.contains(lbl, "%"), "%v: %q", loc, lbl)
	}
	// Unset, it asks the system; whatever that says, there is a label.
	g_app.locale = .EN
	g_tip_browser = {}
	testing.expect(t, len(offered(g, g.back_r)) > 0 && !g_tip_browser.asked, "not asked before the hover")
	testing.expect(t, len(offered(g, g.ext_r)) > len("Open in ") && g_tip_browser.asked)
}

// ── Per-area offers (rects from this frame's draw) ──────────────────────────

// Composer controls. Call right after draw_ff_input_message with its returned rects.
tips_composer :: proc(app: ^App_State, attach_r, mode_r, send_r: Rect, comp: Composer_Send, blocked: bool) {
	if blocked do return
	loc := app.locale
	if !dict_active(&g_cvoice.dict) do tip(attach_r, tr(loc, .Tip_Attach))
	if !behavior_is_open(&app.beh, ID_MODE_MENU) && chip_need_for(app, model_current(app).provider) == .None { // else it says what it does (chip_need.odin)
		name_r := mode_r
		if b := acct_live(app); b.on { // the logo is the account's (account_badge.odin), and its list is its tooltip
			mark := acct_mark_rect(mode_r)
			if len(b.host) > 0 do tip(mark, acct_tip(loc, b))
			name_r.x, name_r.w = name_r.x + mark.w, name_r.w - mark.w
		}
		tip(name_r, tr(loc, .Tip_Model))
	}
	has_draft := app.composer_field.len > 0 || app.composer_field.marked_len > 0 || len(app.composer_attachments) > 0
	if comp.stop && !has_draft {
		tip(send_r, tr(loc, .Tip_Stop), "Esc")
	} else if has_draft && sched_composer_is_armed(app) {
		sched_tip := [Locale]string{.EN = "Schedule", .ES = "Programar", .ZH = "定时运行", .JA = "スケジュール", .KO = "예약"}
		tip(send_r, sched_tip[loc], "↵")
	} else if comp.busy && has_draft {
		tip(send_r, tr(loc, .Tip_Queue), "↵")
	} else {
		tip(send_r, tr(loc, .Tip_Send), "↵")
	}
	ah := &app.composer_att_hit
	for i in 0 ..< ah.count do tip(ah.remove_rects[i], tr(loc, .Tip_Remove), "", 100 + ah.att_indices[i])
	vh := &app.composer_voice_hit
	tip(vh.mic_r, tr(loc, .Tip_Dictate))
	tip(vh.cancel_r, tr(loc, .Tip_Dict_Cancel), "Esc")
	tip(vh.done_r, tr(loc, .Tip_Dict_Insert))
}

// Tooltip text in the app's locale, for code where `tr` is shadowed by a local.
tip_tr :: proc(id: Str_Id) -> string {return tr(g_app.locale, id)}

DIFF_SCOPE_TIPS := [4]Str_Id{.Tip_Diff_Turn, .Tip_Diff_Uncommitted, .Tip_Diff_Branch, .Tip_Diff_Commits}

// Browser tab toolbar.
tips_browser :: proc(geom: Browser_Toolbar_Geom, loading, blocked: bool) {
	tip(geom.back_r, tip_tr(.Tip_Back), "", 0, blocked)
	tip(geom.fwd_r, tip_tr(.Tip_Forward), "", 0, blocked)
	tip(geom.reload_r, tip_tr(loading ? .Tip_Stop_Loading : .Tip_Reload), "", 0, blocked)
	if geom.servers_r.w > 0 do tip(geom.servers_r, tip_tr(.Tip_Browser_Servers), "", 410, blocked)
	if geom.annot_r.w > 0 do tip(geom.annot_r, tip_tr(.Tip_Browser_Annotate), "", 411, blocked)
	if geom.vp_r.w > 0 do tip(geom.vp_r, tip_tr(.Tip_Browser_Size), "", 412, blocked)
	if geom.rotate_r.w > 0 do tip(geom.rotate_r, tip_tr(.Tip_Browser_Rotate), "", 413, blocked)
	if !blocked && rect_contains(geom.ext_r, g_tip.mx, g_tip.my) do tip(geom.ext_r, tip_open_external())
}

@(private = "file")
g_tip_browser: struct {
	name:  [64]u8,
	n:     int,
	asked: bool,
	label: [128]u8,
}

// "Open in Helium". The system is asked for the name once, the first time the button is hovered.
@(private = "file")
tip_open_external :: proc() -> string {
	b := &g_tip_browser
	if !b.asked {
		b.asked = true
		b.n = clamp(int(diri_os_default_browser_name(raw_data(b.name[:]), i32(len(b.name)))), 0, len(b.name))
	}
	if b.n <= 0 do return tip_tr(.Tip_Open_External)
	return fmt.bprintf(b.label[:], tip_tr(.Tip_Open_External_In), string(b.name[:b.n]))
}

// Tests name the browser themselves; "" = not known.
tip_browser_name_set :: proc(name: string) {
	g_tip_browser.asked = true
	g_tip_browser.n = copy(g_tip_browser.name[:], name)
}

@(test)
test_scrollbar_overlay_visibility :: proc(t: ^testing.T) {
	// "Always": always shown, nothing scheduled.
	show, wake := scrollbar_visibility(false, 10, 0, false, false)
	testing.expect(t, show && wake == 0)
	// Overlay at rest: hidden.
	show, wake = scrollbar_visibility(true, 10, 0, false, false)
	testing.expect(t, !show && wake == 0)
	// Overlay just scrolled: shown, one redraw due when the linger ends.
	show, wake = scrollbar_visibility(true, 10.2, 10, false, false)
	testing.expect(t, show && abs(wake - 0.8) < 0.001)
	// Linger over: hidden.
	show, wake = scrollbar_visibility(true, 11.01, 10, false, false)
	testing.expect(t, !show && wake == 0)
	// Pointer on the track edge, or dragging the knob: shown however long ago it scrolled.
	show, _ = scrollbar_visibility(true, 50, 10, true, false)
	testing.expect(t, show)
	show, _ = scrollbar_visibility(true, 50, 10, false, true)
	testing.expect(t, show)
}
