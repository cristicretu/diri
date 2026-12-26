package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Files on a session in the sidebar (drop_rows.odin) through the real app_frame (headless Metal), on
// made-up sessions in a scratch HOME. DIRI_SIDEBAR_PNG=<dir> also writes the frames.

@(private = "file")
dr_load :: proc(t: ^testing.T, home: string) -> bool {
	names := [?]string{"atlas-web", "mobile", "billing", "infra", "docs"}
	counts := [?]int{8, 5, 4, 7, 6}
	titles := [?]string{"Fix the login race on refresh", "Cache the font atlas", "Checkout total wraps on small screens", "Rate limit the public API", "Undo for bulk delete", "Tooltips on touch", "Invoice PDF fonts", "Dark mode icons", "Search misses short words", "Haptics on send", "Rotate the staging keys"}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"},"groups":[`)
	for n, i in names do fmt.sbprintf(&b, `%s{{"name":"%s","path":"%s/%s"}}`, i > 0 ? "," : "", n, home, n)
	strings.write_string(&b, `],"threads":[`)
	now := diri_now_unix()
	k := 0
	for c, g in counts do for j in 0 ..< c {
		fmt.sbprintf(&b, `%s{{"id":"t-%d-%d","group_idx":%d,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"text":"%s. Can you take a look?"}},{{"text":"I found the cause and have a fix. It is one line, and the tests pass.\n\nWant me to open a pull request?"}}]}}`,
			k > 0 ? "," : "", g, j, g, titles[(g * 3 + j) % len(titles)], home, now - i64(k) * 600, titles[(g * 3 + j) % len(titles)])
		k += 1
	}
	strings.write_string(&b, "]}")
	g_drop = {}
	for g_app.agent_count > 0 && len(g_app.composer_attachments) > 0 do composer_remove_attachment(&g_app, 0)
	thread_drafts_destroy(&g_app)
	g_app.sbg = {}
	g_app.sidebar_scroll = {}
	if !sc_load(t, home, strings.to_string(b), "t-0-0") do return false
	for &g in g_app.groups[:g_app.group_count] do g.collapsed = false
	sidebar_nav_reset(&g_app.nav_hist)
	sidebar_nav_sync(&g_app)
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 400})
	sc_settle(20)
	return true
}

@(private = "file")
dr_i :: proc(id: string) -> int {return find_agent_idx_by_id(&g_app, id)}

// The file at (x, y) for `n` frames.
@(private = "file")
dr_hold :: proc(x, y: f32, n := 1, film := "") {
	for k in 0 ..< n {
		g_drop.payload = {items = 1, images = 1}
		sc_frame(Event{kind = .Drag_Update, x = x, y = y})
		if len(film) > 0 do sc_shot(fmt.tprintf("%s-%02d", film, k))
	}
}

@(private = "file")
dr_leave :: proc() {
	sc_frame(Event{kind = .Drag_Leave})
	sc_settle(20)
}

@(private = "file")
dr_drop :: proc(x, y: f32, path: string) -> bool {
	ok := drop_deliver(&g_app, x, y, {path})
	sc_settle(20)
	return ok
}

@(private = "file") DR_OPENS :: int(DROP_ROW_OPEN_S * 60) + 4

@(private = "file")
dr_mid :: proc(r: Rect) -> (x, y: f32) {return r.x + r.w * 0.5, r.y + r.h * 0.5}

@(test)
test_file_on_a_sidebar_row :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/drop-rows-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	taps_were := g_haptic_sink
	g_haptic_sink = proc(h: Haptic) {}
	defer g_haptic_sink = taps_were
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		// Later tests start from no session: the one open here is not theirs.
		for len(g_app.composer_attachments) > 0 do composer_remove_attachment(&g_app, 0)
		app_set_active_thread_id(&g_app, "")
		g_app.active_agent, g_app.agent_count, g_app.group_count = -1, 0, 0
		thread_draft_bind(&g_app)
		thread_drafts_destroy(&g_app)
		g_drop = {}
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.sbg = {}
		g_app.sidebar_scroll = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	file := fmt.aprintf("%s/checkout.txt", home)
	defer delete(file)
	_ = os.write_entire_file(file, transmute([]u8)string("total"))

	// 1. Let go on a row: its session opens with the file, and the one left keeps none.
	if !dr_load(t, home) do return
	x, y := sc_at("t-0-2")
	dr_hold(x, y, 3)
	testing.expect(t, g_drop.accept && g_drop.target.row && g_drop.target.agent == dr_i("t-0-2"), "the row takes it")
	testing.expect_value(t, sc_open(), "0-0")
	sc_shot("drop-1-over")
	testing.expect(t, dr_drop(x, y, file), "landed")
	testing.expect_value(t, sc_open(), "0-2")
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	testing.expect_value(t, g_app.beh.focused_id, ID_COMPOSER_INPUT)
	sc_shot("drop-2-landed")
	select_agent(&g_app, dr_i("t-0-0"))
	sc_settle(5)
	testing.expect_value(t, len(g_app.composer_attachments), 0)
	testing.expect_value(t, thread_draft_attached(&g_app, dr_i("t-0-2")), 1)

	// 2. Passing over rows opens nothing. Holding still does, and nothing under the pointer moved.
	if !dr_load(t, home) do return
	for id in ([]string{"t-0-1", "t-0-2", "t-0-3", "t-0-4"}) {
		x, y = sc_at(id)
		dr_hold(x, y, 9)
	}
	testing.expect_value(t, sc_open(), "0-0")
	testing.expect(t, drop_hold_fill(&g_drop.rows) == 0, "nothing fills while passing")
	x, y = sc_at("t-0-2")
	dr_hold(x, y, DR_OPENS - 8, "drop-hold")
	testing.expect_value(t, sc_open(), "0-0")
	testing.expect(t, drop_hold_fill(&g_drop.rows) > 0.8, "nearly full")
	dr_hold(x, y, 10)
	testing.expect_value(t, sc_open(), "0-2")
	nx, ny := sc_at("t-0-2")
	testing.expect(t, nx == x && ny == y, "the row stays under the file")
	testing.expect(t, g_drop.accept, "still a place to drop")
	sc_shot("drop-3-opened")

	//    Carried on into the message: dropped there, it stays open and Back goes to the first one.
	dr_hold(700, 300, 12)
	testing.expect(t, !g_drop.target.row && g_drop.target.kind == .Chat, "the chat now on screen")
	sc_shot("drop-4-carried")
	testing.expect(t, dr_drop(700, 300, file))
	testing.expect_value(t, sc_open(), "0-2")
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	back, _, can := sidebar_nav_peek_back(&g_app)
	testing.expect(t, can && back == dr_i("t-0-0"), "Back")

	// 3. Gone without a drop: the first session is back, through two that opened, and neither was read.
	if !dr_load(t, home) do return
	now := diri_now_unix()
	a := &g_app.agents[dr_i("t-1-1")]
	a.unread, a.status_completed_at = .Reply, now
	sc_settle(3)
	x, y = sc_at("t-1-1")
	dr_hold(x, y, DR_OPENS)
	testing.expect_value(t, sc_open(), "1-1")
	x, y = sc_at("t-1-3")
	dr_hold(x, y, DR_OPENS)
	testing.expect_value(t, sc_open(), "1-3")
	testing.expect(t, g_app.agents[dr_i("t-1-1")].unread != .No, "only passed")
	dr_leave()
	testing.expect_value(t, sc_open(), "0-0")
	testing.expect(t, g_app.agents[dr_i("t-1-1")].unread != .No, "still unread")
	_, _, can = sidebar_nav_peek_back(&g_app)
	testing.expect(t, !can, "Back knows nothing of them")
	testing.expect(t, g_drop.rows == {}, "nothing kept")

	//    From the new-session page as well.
	start_new_chat_home(&g_app, 0)
	sc_settle(5)
	x, y = sc_at("t-0-3")
	dr_hold(x, y, DR_OPENS)
	testing.expect_value(t, sc_open(), "0-3")
	dr_leave()
	testing.expect_value(t, g_app.active_agent, -1)

	//    Another session opened by something else meanwhile stays.
	if !dr_load(t, home) do return
	x, y = sc_at("t-0-3")
	dr_hold(x, y, DR_OPENS)
	select_agent(&g_app, dr_i("t-1-0"))
	dr_leave()
	testing.expect_value(t, sc_open(), "1-0")

	// 4. A folded project opens, and folds again unless the file went into it.
	if !dr_load(t, home) do return
	toggle_project_collapsed(&g_app, 1)
	sc_settle(20)
	x, y = dr_mid(sc_geom().group_hdr_r[1])
	dr_hold(x, y, DR_OPENS)
	testing.expect(t, !g_app.groups[1].collapsed, "opened")
	dr_leave()
	testing.expect(t, g_app.groups[1].collapsed, "folded again")
	dr_hold(x, y, DR_OPENS)
	x, y = sc_at("t-1-2")
	dr_hold(x, y, 3)
	testing.expect(t, dr_drop(x, y, file))
	testing.expect_value(t, sc_open(), "1-2")
	testing.expect(t, !g_app.groups[1].collapsed, "it went in there")

	//    "Show 2 more" too.
	if !dr_load(t, home) do return
	testing.expect(t, sc_geom().sbg.more_n[0] > 0, "some are not listed")
	x, y = dr_mid(sc_geom().sbg.more_r[0])
	dr_hold(x, y, DR_OPENS)
	testing.expect(t, g_app.sbg.show_all[0], "all listed")
	dr_leave()
	testing.expect(t, !g_app.sbg.show_all[0], "as before")

	// 5. The list scrolls near its end, and stops with the file away from there.
	vp := sc_geom().list_vp_r
	dr_hold(x, vp.y + vp.h - 10, 40)
	off := g_app.sidebar_scroll.offset
	testing.expectf(t, off > 40, "scrolled %.0f", off)
	dr_hold(x, vp.y + vp.h * 0.5, 5)
	off = g_app.sidebar_scroll.offset
	dr_hold(x, vp.y + vp.h * 0.5, 5)
	testing.expect_value(t, g_app.sidebar_scroll.offset, off)
	dr_leave()

	// 6. A session with news does not move while a file is over the list.
	if !dr_load(t, home) do return
	x, y = sc_at("t-0-3")
	dr_hold(x, y, 3)
	sbo := strings.clone(sc_rows())
	defer delete(sbo)
	g_app.agents[dr_i("t-0-4")].sort_ts += 100_000
	for &th in g_app.client.state.threads do if th.id == "t-0-4" do th.updated_at += 100_000
	dr_hold(x, y, 8)
	testing.expect_value(t, sc_rows(), sbo)
	dr_leave()
	sc_settle(5)
	testing.expect(t, sc_rows() != sbo, "it goes up once the file is gone")

	// 7. A file nobody can read, a closed session, and what covers the list.
	if !dr_load(t, home) do return
	x, y = sc_at("t-0-3")
	for _ in 0 ..< DR_OPENS {
		g_drop.payload = {items = 1, unreadable = 1}
		sc_frame(Event{kind = .Drag_Update, x = x, y = y})
	}
	testing.expect(t, !g_drop.accept && sc_open() == "0-0", "refused, and opens nothing")
	dr_leave()
	x, y = dr_mid(sc_geom().footer_r)
	dr_hold(x, y, 5)
	testing.expect(t, !g_drop.accept && g_drop.target.kind == .None, "nothing under the footer")
	dr_leave()
	x, y = sc_at("t-0-3")
	g_app.beh.overlay_count = 1
	dr_hold(x, y, DR_OPENS)
	g_app.beh.overlay_count = 0
	testing.expect(t, sc_open() == "0-0", "a menu is open")
	dr_leave()

	// 8. The sidebar hidden: the file at the window's edge brings it, and it leaves with the file.
	if !dr_load(t, home) do return
	x, y = sc_at("t-0-2")
	g_app.sidebar_open, g_app.sidebar_open_sp = false, spring_init(0)
	sc_settle(5)
	dr_hold(4, y, 3)
	testing.expect(t, g_app.sidebar_peeking, "it comes out")
	dr_hold(120, y, DR_OPENS + 10)
	testing.expect(t, sc_open() != "0-0", "a session opened")
	testing.expect(t, g_app.sidebar_peeking && g_app.peek_sp.value > 0.9, "and the sidebar stays out")
	testing.expect(t, g_drop.rows.over, "over it, not over the chat behind")
	sc_shot("drop-5-floating")
	dr_leave()
	testing.expect(t, !g_app.sidebar_peeking && sc_open() == "0-0", "gone, and the first session is back")
	g_app.sidebar_open, g_app.sidebar_open_sp = true, spring_init(1)

	// The light theme.
	if !dr_load(t, home) do return
	g_app.dark_mode = false
	x, y = sc_at("t-0-2")
	dr_hold(x, y, 30)
	sc_shot("drop-6-light")
	dr_leave()
	g_app.dark_mode = true
}
