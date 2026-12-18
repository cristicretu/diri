package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"

// A second click on a menu's own button closes it, through the real app_frame (headless Metal) on
// the made-up sessions of sidebar_close_tests.odin. DIRI_SIDEBAR_PNG=<dir> also writes the frames.

@(private = "file") PT_W :: f32(1100)
@(private = "file") PT_H :: f32(760)

@(private = "file")
pt_click :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(10)
}

// The home screen's pills and launcher chips, laid out the way app_frame does.
pt_launchpad :: proc(w: f32 = PT_W, h: f32 = PT_H) -> Launchpad_Geom {
	lay := compute_shell_layout(w, h, g_app.sidebar_side, g_app.sidebar_width, 1.0, -1.0)
	sheet := lay.sheet_r
	hdr_h := toolbar_row_height(toolbar_row_center_y())
	col_x, col_w, _ := chat_column_rect(chat_wrap_sheet(sheet, w, h), true)
	comp_h := composer_desired_height(&g_app.composer_field, col_w, true, len(g_app.composer_attachments))
	home_block_h: f32 = 32.0 + 22.0 + 112.0 + 18.0 + (32.0 * 2 + 8.0)
	home_top_y := max(sheet.y + hdr_h + 24.0, sheet.y + (sheet.h - home_block_h) * 0.44)
	return compute_launchpad_geom(&g_app, col_x, col_w, home_top_y, home_top_y + 54.0 + comp_h)
}

// Opens the menu `id` from `trig`, then: a second click on `trig` closes it and it stays closed,
// a click at (ox, oy) outside closes it, and Escape closes it.
@(private = "file")
pt_check :: proc(t: ^testing.T, name: string, id: Widget_Id, trig: Rect, ox, oy: f32, loc := #caller_location) {
	if !testing.expectf(t, trig.w > 0, "%s: its button is shown", name, loc = loc) do return
	x, y := trig.x + trig.w * 0.5, trig.y + trig.h * 0.5
	is_open := proc(id: Widget_Id) -> bool {return behavior_is_open(&g_app.beh, id)}

	pt_click(x, y)
	if !testing.expectf(t, is_open(id), "%s: a click on its button opens it", name, loc = loc) do return
	sc_shot(fmt.tprintf("trigger-%s-01-open", name))
	pt_click(x, y)
	testing.expectf(t, !is_open(id), "%s: a second click on its button closes it", name, loc = loc)
	sc_settle(10)
	testing.expectf(t, !is_open(id), "%s: and it stays closed", name, loc = loc)
	sc_shot(fmt.tprintf("trigger-%s-02-second-click", name))
	for is_open(id) do behavior_dismiss_top(&g_app.beh)

	pt_click(x, y)
	testing.expectf(t, is_open(id), "%s: a third click opens it again", name, loc = loc)
	pt_click(ox, oy)
	testing.expectf(t, !is_open(id), "%s: a click outside closes it", name, loc = loc)
	for is_open(id) do behavior_dismiss_top(&g_app.beh)

	pt_click(x, y)
	testing.expectf(t, is_open(id), "%s: opens again", name, loc = loc)
	sc_key(.Escape)
	testing.expectf(t, !is_open(id), "%s: Escape closes it", name, loc = loc)
	for is_open(id) do behavior_dismiss_top(&g_app.beh)
}

@(test)
test_menu_buttons_toggle_their_menus :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/popover-trigger-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	// The first project is a git checkout, so the home screen shows its checkout pill.
	_ = os.make_directory_all(fmt.tprintf("%s/parser/.git", home))
	_ = os.write_entire_file(fmt.tprintf("%s/parser/.git/HEAD", home), transmute([]u8)string("ref: refs/heads/main\n"))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return

	// Sidebar: the project filter, a row's snooze button, a project's icon tile and its "+".
	sg := sc_geom()
	pt_check(t, "scope", ID_SBG_MENU, sg.sbg.scope_r, 700, 300)
	sg = sc_geom()
	pt_check(t, "project-style", ID_PROJECT_STYLE, project_style_tile_hit(sg.group_hdr_r[0]), 700, 300)
	sg = sc_geom()
	sc_frame(Event{kind = .Mouse_Move, x = sg.group_plus_r[0].x + 12, y = sg.group_plus_r[0].y + 12})
	sc_settle(3)
	pt_check(t, "project-plus", ID_PROJECT_PICKER_MENU, sg.group_plus_r[0], 700, 300)
	bx, by := sc_at("s-b")
	sc_frame(Event{kind = .Mouse_Move, x = bx, y = by})
	sc_settle(3)
	sg = sc_geom()
	snooze: Rect
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind == .Agent && agent_id(&g_app.agents[sg.rows[ri].agent_idx]) == "s-b" do snooze = sg.sbg.act_r[ri][0]
	}
	pt_check(t, "snooze", ID_SBG_MENU, snooze, 700, 300)
	pt_check(t, "usage", ID_USAGE_POPOVER, sc_geom().usage_r, 700, 300)
	if has_png do pt_usage_shot()

	// A row's right-click menu opens at the pointer and has no button: right-clicking the row again
	// opens it there again, and a left click on the row beside the menu closes it.
	ctx_open :: proc() -> bool {return behavior_is_open(&g_app.beh, ID_CONTEXT_MENU)}
	right_click :: proc(x, y: f32) {
		sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
		sc_frame(Event{kind = .Right_Mouse_Down, x = x, y = y})
		sc_settle(10)
	}
	bx, by = sc_at("s-b")
	right_click(bx, by)
	testing.expect(t, ctx_open(), "a right click on a row opens its menu")
	right_click(bx, by)
	testing.expect(t, ctx_open(), "a second right click on the row opens it again")
	pt_click(bx - 50, by)
	testing.expect(t, !ctx_open(), "a click on the row beside the menu closes it")
	sc_settle(10)
	testing.expect(t, !ctx_open(), "and it stays closed")
	for ctx_open() do behavior_dismiss_top(&g_app.beh)

	// Home screen: the checkout pill and the "More" launcher.
	start_new_chat_home(&g_app, 0)
	sc_settle()
	lg := pt_launchpad()
	testing.expect(t, lg.has_checkout, "the home screen shows the checkout pill")
	pt_check(t, "checkout", ID_CHECKOUT_MENU, lg.checkout_pill_r, 1000, 120)
	lg = pt_launchpad()
	pt_check(t, "project-target", ID_PROJECT_TARGET_MENU, lg.project_pill_r, 1000, 120)
	lg = pt_launchpad()
	pt_check(t, "more-launchers", ID_MORE_LAUNCHERS_MENU, lg.more_btn_r, 1000, 120)
}

@(test)
test_checkout_menu_worktree_picks_default_branch :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/checkout-menu-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/parser/.git/refs/heads/polish", home))
	_ = os.make_directory_all(fmt.tprintf("%s/parser/.git/refs/remotes/origin", home))
	_ = os.write_entire_file(fmt.tprintf("%s/parser/.git/HEAD", home), transmute([]u8)string("ref: refs/heads/polish/conversation-history\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/parser/.git/refs/heads/polish/conversation-history", home), transmute([]u8)string("cafebabe\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/parser/.git/refs/remotes/origin/HEAD", home), transmute([]u8)string("ref: refs/remotes/origin/main\n"))
	packed := "# pack-refs\n"
	for i in 0 ..< 75 {
		packed = fmt.tprintf("%s1111111111111111111111111111111111111111 refs/heads/a-branch-%02d\n", packed, i)
	}
	packed = fmt.tprintf("%s2222222222222222222222222222222222222222 refs/heads/main\n", packed)
	_ = os.write_entire_file(fmt.tprintf("%s/parser/.git/packed-refs", home), transmute([]u8)packed)
	defer {wl_remove_tree(home); delete(home)}

	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return

	start_new_chat_home(&g_app, 0)
	sc_settle()
	lg := pt_launchpad()
	if !testing.expect(t, lg.has_checkout, "home shows checkout pill") do return

	// Open the menu, pick main, then reopen to inspect the rendered menu.
	pt_click(lg.checkout_pill_r.x + lg.checkout_pill_r.w * 0.5, lg.checkout_pill_r.y + lg.checkout_pill_r.h * 0.5)
	if !testing.expect(t, behavior_is_open(&g_app.beh, ID_CHECKOUT_MENU), "checkout menu opened") do return
	sc_shot("checkout-01-local")

	popup, ckm := ckm_popup_rect(&g_app, lg.checkout_pill_r, PT_W, PT_H)
	main_row := -1
	for i in ckm.fixed ..< ckm.count {
		if checkout_branch_at(&g_app.checkout, ckm_row(&ckm, i).idx - 1) == "main" do main_row = i
	}
	if !testing.expect(t, main_row >= 0, "main row present") do return
	ir := ckm_item_rect(popup, &ckm, main_row)
	pt_click(ir.x + ir.w * 0.5, ir.y + ir.h * 0.5)
	testing.expect_value(t, g_app.checkout.mode, Checkout_Mode.New_Worktree)
	testing.expect_value(t, checkout_selected_branch(&g_app.checkout), "main")

	lg = pt_launchpad()
	pt_click(lg.checkout_pill_r.x + lg.checkout_pill_r.w * 0.5, lg.checkout_pill_r.y + lg.checkout_pill_r.h * 0.5)
	if !testing.expect(t, behavior_is_open(&g_app.beh, ID_CHECKOUT_MENU), "checkout menu reopened") do return
	sc_shot("checkout-02-worktree-main")

	// Typing goes to the branch search, not the composer; Enter picks the first match.
	type_text :: proc(s: string) {
		ev := Event{kind = .Text, text_len = i32(len(s))}
		copy(ev.text[:], s)
		sc_frame(ev)
		sc_settle(3)
	}
	before, _ := ckm_popup_rect(&g_app, pt_launchpad().checkout_pill_r, PT_W, PT_H)
	type_text("branch 7")
	popup, ckm = ckm_popup_rect(&g_app, pt_launchpad().checkout_pill_r, PT_W, PT_H)
	testing.expect_value(t, ckm.count - ckm.fixed, 12) // 07 17 27 37 47 57 67 70 71 72 73 74
	testing.expect_value(t, popup.y, before.y)
	testing.expect_value(t, g_app.composer_field.len, 0)
	sc_shot("checkout-03-search")
	for _ in 0 ..< 9 do sc_frame(Event{kind = .Key_Down, key = .Down})
	sc_settle(3)
	sc_shot("checkout-04-search-scrolled")
	type_text("zz")
	sc_shot("checkout-05-no-results")
	sc_frame(Event{kind = .Key_Down, key = .Enter})
	testing.expect(t, behavior_is_open(&g_app.beh, ID_CHECKOUT_MENU), "Enter with no results picks nothing")
	for _ in 0 ..< 2 do sc_frame(Event{kind = .Key_Down, key = .Backspace})
	type_text("3")
	sc_frame(Event{kind = .Key_Down, key = .Enter})
	sc_settle()
	testing.expect(t, !behavior_is_open(&g_app.beh, ID_CHECKOUT_MENU), "Enter picks and closes")
	testing.expect_value(t, checkout_selected_branch(&g_app.checkout), "a-branch-73")
	testing.expect_value(t, g_app.beh.focused_id, ID_COMPOSER_INPUT)

	// A new session, after visiting another project, starts from the same branch.
	start_new_chat_home(&g_app, 1)
	sc_settle()
	start_new_chat_home(&g_app, 0)
	sc_settle()
	testing.expect_value(t, g_app.checkout.mode, Checkout_Mode.New_Worktree)
	testing.expect_value(t, checkout_selected_branch(&g_app.checkout), "a-branch-73")
	lg = pt_launchpad()
	pt_click(lg.checkout_pill_r.x + lg.checkout_pill_r.w * 0.5, lg.checkout_pill_r.y + lg.checkout_pill_r.h * 0.5)
	sc_shot("checkout-06-remembered")
	behavior_dismiss_top(&g_app.beh)

	// With a host added, the machine is its own pill; on the host the branch pill goes away.
	saved_remote := g_remote
	g_remote = {booted = true, no_persist = true}
	defer {
		delete(g_remote.list_seen)
		delete(g_remote.hosts)
		delete(g_remote.conns)
		g_remote = saved_remote
		g_ckm.menu = .Branch
	}
	append(&g_remote.hosts, Remote_Host_Entry{name = "forge"})
	append(&g_remote.conns, nil)
	append(&g_remote.list_seen, 0)
	sc_settle()
	sc_shot("checkout-07-pills-with-host")
	lg = pt_launchpad()
	pt_click(lg.machine_pill_r.x + 20, lg.machine_pill_r.y + 12)
	testing.expect(t, behavior_is_open(&g_app.beh, ID_CHECKOUT_MENU), "machine menu opened")
	sc_shot("checkout-08-machine-menu")
	sc_frame(Event{kind = .Key_Down, key = .Down})
	sc_frame(Event{kind = .Key_Down, key = .Enter})
	sc_settle()
	testing.expect_value(t, g_remote.machine, 1)
	testing.expect(t, !pt_launchpad().has_checkout, "no branch pill on a host")
	sc_shot("checkout-09-on-host")
}

// The usage popover with made-up spend and one weekly limit, its footer button hovered.
@(private = "file")
pt_usage_shot :: proc() {
	saved_today, saved_limits := new_clone(g_app.usage_today), g_limits
	defer {
		g_app.usage_today = saved_today^
		free(saved_today)
		g_limits = saved_limits
	}
	u := &g_app.usage_today
	for h in 0 ..< 13 {
		u.today_hours[h][.Claude].cost_usd = h == 0 ? 8 : 1
		if h == 0 || h == 11 do u.today_hours[h][.Gemini].cost_usd = h == 0 ? 9 : 24
	}
	u.by_provider[.Claude] = {input_tokens = 63_200_000, cost_usd = 34.46}
	u.by_provider[.Gemini] = {input_tokens = 206_500_000, cost_usd = 61.14}
	u.total = {input_tokens = 269_700_000, cost_usd = 95.60}
	u.label_len = copy(u.label_buf[:], "$95.60 · 269.7M")
	g_limits = {}
	g_limits.claude.count = 1
	w := &g_limits.claude.windows[0]
	w.label_len = copy(w.label_buf[:], "Weekly")
	w.used_pct = 15
	w.resets_at = diri_now_unix() + 3 * 86400

	r := sc_geom().usage_r
	pt_click(r.x + r.w * 0.5, r.y + r.h * 0.5)
	sc_settle(30)
	b := g_app.usage_view.open_full_r
	sc_frame(Event{kind = .Mouse_Move, x = b.x + b.w * 0.5, y = b.y + b.h * 0.5})
	sc_settle(5)
	sc_shot("usage-popover")
	for behavior_is_open(&g_app.beh, ID_USAGE_POPOVER) do behavior_dismiss_top(&g_app.beh)
}
