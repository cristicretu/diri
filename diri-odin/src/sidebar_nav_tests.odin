package diri

import "core:fmt"
import "core:sync"
import "core:testing"

@(private = "file")
nav_test_app :: proc(n: int) -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.sidebar_open = true
	app.sidebar_side = .Right
	app.sidebar_width = 244.0
	app.sidebar_open_sp = spring_init(1.0)
	app.sidebar_side_sp = spring_init(1.0)
	app.active_agent = -1
	app.prev_active_agent = -1
	sidebar_nav_reset(&app.nav_hist)
	app.group_count = 1
	copy(app.groups[0].name_buf[:], "dirijor")
	app.groups[0].name_len = len("dirijor")
	for i in 0 ..< n {
		a := &app.agents[i]
		a.group = 0
		a.term_slot = -1
		a.browser_slot = -1
		a.note_slot = -1
		id := fmt.tprintf("sess-%d", i)
		copy(a.id_buf[:], id)
		a.id_len = len(id)
		title := fmt.tprintf("Session %d", i)
		copy(a.title_buf[:], title)
		a.title_len = len(title)
	}
	app.agent_count = n
	return app
}

@(test)
test_sidebar_nav_history_back_forward_and_truncate :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := nav_test_app(4)
	defer free(app)

	// Visit 0 -> 1 -> 2
	select_agent(app, 0)
	_, _, can_b := sidebar_nav_peek_back(app)
	_, _, can_f := sidebar_nav_peek_forward(app)
	testing.expect(t, !can_b && !can_f, "single visit has no back or forward")

	// Visiting the same session again does not duplicate
	select_agent(app, 0)
	testing.expect_value(t, app.nav_hist.count, 1)

	select_agent(app, 1)
	select_agent(app, 2)
	testing.expect_value(t, app.nav_hist.count, 3)
	testing.expect_value(t, app.nav_hist.cursor, 2)

	// Step back 2 -> 1 -> 0
	testing.expect(t, sidebar_nav_go_back(app))
	testing.expect_value(t, app.active_agent, 1)
	_, _, can_f = sidebar_nav_peek_forward(app)
	testing.expect(t, can_f, "forward is available after stepping back")

	testing.expect(t, sidebar_nav_go_back(app))
	testing.expect_value(t, app.active_agent, 0)
	testing.expect(t, !sidebar_nav_go_back(app), "cannot go back past start")

	// Step forward 0 -> 1
	testing.expect(t, sidebar_nav_go_forward(app))
	testing.expect_value(t, app.active_agent, 1)

	// Navigating to a fresh session (3) truncates the forward entry (2)
	select_agent(app, 3)
	testing.expect_value(t, app.nav_hist.count, 3)
	_, _, can_f = sidebar_nav_peek_forward(app)
	testing.expect(t, !can_f, "fresh visit truncates forward tail")
	testing.expect(t, sidebar_nav_go_back(app))
	testing.expect_value(t, app.active_agent, 1)
}

@(test)
test_sidebar_nav_skips_closed_sessions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := nav_test_app(3)
	defer free(app)

	select_agent(app, 0)
	select_agent(app, 1)
	select_agent(app, 2)

	// Remove middle session ("sess-1") from agents list
	app.agents[1] = app.agents[2]
	app.agent_count = 2
	app.active_agent = 1 // still "sess-2"

	// Back skips deleted "sess-1" and lands directly on "sess-0"
	testing.expect(t, sidebar_nav_go_back(app))
	testing.expect_value(t, agent_id(&app.agents[app.active_agent]), "sess-0")
	// Forward skips deleted "sess-1" and lands on "sess-2"
	testing.expect(t, sidebar_nav_go_forward(app))
	testing.expect_value(t, agent_id(&app.agents[app.active_agent]), "sess-2")
}

@(test)
test_sidebar_nav_history_cap_evicts_oldest :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	h: Sidebar_Nav_History
	sidebar_nav_reset(&h)
	for i in 0 ..< NAV_HIST_CAP + 10 {
		sidebar_nav_record(&h, fmt.tprintf("t-%d", i))
	}
	testing.expect_value(t, h.count, NAV_HIST_CAP)
	testing.expect_value(t, h.cursor, NAV_HIST_CAP - 1)
	testing.expect_value(t, string(h.entries[0].id[:h.entries[0].len]), "t-10")
	testing.expect_value(t, string(h.entries[h.count - 1].id[:h.entries[h.count - 1].len]), fmt.tprintf("t-%d", NAV_HIST_CAP + 9))
}

// Exhaustive geometry check across macOS, Windows, Linux (right & left window buttons),
// Left & Right sidebar, widths 192..320, and UI zooms 0.85..1.25:
//   - No nav button ever overlaps OS caption buttons or the pinned sidebar toggle.
//   - Every shown nav button stays strictly inside lay.sidebar_clip_r and above lay.sb_top_y.
//   - Back and Forward never overlap each other or Canvas.
@(test)
test_sidebar_nav_layout_all_platforms_and_sides :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_chrome, saved_zoom := g_chrome, g_app.ui_zoom
	defer g_chrome, g_app.ui_zoom = saved_chrome, saved_zoom

	hits :: proc(a, b: Rect) -> bool {
		return a.w > 0 && b.w > 0 && a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
	}
	W, H :: f32(1200), f32(760)
	Case :: struct {
		kind: Chrome_Style,
		left: bool,
	}

	for cs in ([?]Case{{.Mac, true}, {.Windows, false}, {.Linux, false}, {.Linux, true}}) {
		for z in ([3]f32{0.85, 1.0, 1.25}) {
			g_app.ui_zoom = z
			g_chrome = chrome_default(cs.kind)
			g_chrome.left = cs.left
			cap_rects, cap_n := chrome_button_rects(W)
			cy := toolbar_row_center_y()

			for side in Sidebar_Side {
				for sb_w in ([5]f32{192, 220, 244, 280, 320}) {
					lay := compute_shell_layout(W, H, side, sb_w, 1.0, side == .Right ? 1.0 : 0.0)
					tog := Rect{lay.sheet_r.x + lay.sheet_hdr_x, cy - 14.0, 28, 28}
					nr := sidebar_nav_layout(lay, tog, side, cy)
					btns := [3]Rect{nr.back_r, nr.fwd_r, nr.canvas_r}

					for b in btns {
						if b.w <= 0 do continue
						testing.expectf(t, !hits(b, tog), "%v z=%v %v w=%v: nav btn %v overlaps toggle %v", cs, z, side, sb_w, b, tog)
						for cb in cap_rects[:cap_n] {
							testing.expectf(t, !hits(b, cb), "%v z=%v %v w=%v: nav btn %v overlaps caption %v", cs, z, side, sb_w, b, cb)
						}
						if cs.kind == .Mac && side == .Left {
							testing.expectf(t, b.x >= chrome_left_clear(), "%v z=%v: nav btn %v overlaps traffic lights", cs, z, b)
						}
						testing.expectf(t, b.x >= lay.sidebar_clip_r.x - 0.01 && b.x + b.w <= lay.sidebar_clip_r.x + lay.sidebar_clip_r.w + 0.01, "%v z=%v %v w=%v: nav btn %v outside sidebar %v", cs, z, side, sb_w, b, lay.sidebar_clip_r)
						testing.expectf(t, b.y >= 0 && b.y + b.h <= lay.sb_top_y + 0.01, "%v z=%v %v w=%v: nav btn %v clears Search row y=%v", cs, z, side, sb_w, b, lay.sb_top_y)
					}
					testing.expect(t, !hits(nr.back_r, nr.fwd_r), "back and forward never overlap")
					testing.expect(t, !hits(nr.back_r, nr.canvas_r), "back and canvas never overlap")
					testing.expect(t, !hits(nr.fwd_r, nr.canvas_r), "forward and canvas never overlap")
				}

				// Verify default 244px @ 1.0x expectations per platform
				if z == 1.0 {
					lay := compute_shell_layout(W, H, side, 244, 1.0, side == .Right ? 1.0 : 0.0)
					tog := Rect{lay.sheet_r.x + lay.sheet_hdr_x, cy - 14.0, 28, 28}
					nr := sidebar_nav_layout(lay, tog, side, cy)
					testing.expectf(t, nr.back_r.w > 0 && nr.fwd_r.w > 0, "%v %v @244px: Back and Forward both fit", cs, side)
					if !(cs.kind == .Windows && side == .Right) {
						testing.expectf(t, nr.canvas_r.w > 0, "%v %v @244px: Canvas also fits", cs, side)
					}
				}
			}

			// Collapsed sidebar draws no nav buttons
			closed := compute_shell_layout(W, H, .Right, 244, 0.0, 1.0)
			tog := Rect{closed.sheet_r.x + closed.sheet_hdr_x, cy - 14.0, 28, 28}
			nr_closed := sidebar_nav_layout(closed, tog, .Right, cy)
			testing.expect(t, nr_closed.back_r.w == 0 && nr_closed.fwd_r.w == 0 && nr_closed.canvas_r.w == 0, "collapsed sidebar hides nav controls")
		}
	}
}
