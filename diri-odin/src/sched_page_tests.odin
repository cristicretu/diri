package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The Scheduled page through the real app_frame (headless Metal), on made-up schedules in a scratch
// HOME. DIRI_SCHED_PNG=<dir> also writes the frames.

@(private = "file")
g_sp: struct {
	w, h:  f32,
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
	home:  string,
	anim:  bool,
}

@(private = "file")
sp_frame :: proc(events: ..Event) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	g_sp.anim = app_frame(raw_data(events), i32(len(events)), g_sp.w, g_sp.h, 1.0 / 60, g_sp.quads, g_sp.qcap, &g_sp.qc, &g_sp.bg, &dark, &ime)
}

@(private = "file")
sp_settle :: proc(n := 24) {for _ in 0 ..< n do sp_frame()}

@(private = "file")
sp_shot :: proc(name: string) {
	if len(g_sp.png) == 0 do return
	bg := g_sp.bg
	bg[3] = 1
	_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/%s.png", g_sp.png, name), context.temp_allocator), g_sp.qc, g_sp.w, g_sp.h, &bg[0])
}

@(private = "file")
sp_key :: proc(k: Key_Code, mods: u32 = 0) {
	sp_frame(Event{kind = .Key_Down, key = k, mods = mods})
	sp_settle(2)
}

@(private = "file")
sp_type :: proc(s: string) {
	for i in 0 ..< len(s) {
		ev := Event{kind = .Text, text_len = 1}
		ev.text[0] = s[i]
		sp_frame(ev)
	}
	sp_settle(2)
}

@(private = "file")
sp_click :: proc(x, y: f32, clicks := 1) {
	sp_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sp_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(clicks)})
	sp_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sp_settle(3)
}

@(private = "file")
sp_hit :: proc(act: Sched_Act, arg := 0) -> (Rect, bool) {
	u := &g_sched_ui
	for h in u.hits[:u.hit_n] do if h.act == act && h.arg == arg do return h.r, true
	return {}, false
}

@(private = "file")
sp_press :: proc(t: ^testing.T, act: Sched_Act, arg := 0, loc := #caller_location) {
	r, ok := sp_hit(act, arg)
	testing.expectf(t, ok, "%v %d is on the page", act, arg, loc = loc)
	if ok do sp_click(r.x + r.w * 0.5, r.y + r.h * 0.5)
}

@(private = "file")
sp_field :: proc(t: ^testing.T, f: Ed_Focus, loc := #caller_location) {sp_press(t, .Field, int(f), loc)}

@(private = "file")
sp_sidebar :: proc(id: string) -> Rect {
	lay := compute_shell_layout(g_sp.w, g_sp.h, g_app.sidebar_side, g_app.sidebar_width, 1.0, 0.0)
	sg := compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, g_sp.h, lay.sidebar_clip_r)
	r, _ := sidebar_find_agent_rect(&sg, find_agent_idx_by_id(&g_app, id))
	return r
}

@(private = "file")
sp_click_row :: proc(id: string) {
	r := sp_sidebar(id)
	sp_click(r.x + 70, r.y + r.h * 0.5)
}

@(private = "file")
sp_active :: proc() -> string {return g_app.active_agent < 0 ? "" : agent_id(&g_app.agents[g_app.active_agent])}

@(private = "file")
sp_sent :: proc() -> string {return string(g_sched_list.test_sent[:g_sched_list.test_sent_len])}

// Gives the page a list, as the daemon's state would.
@(private = "file")
sp_give :: proc(list: []Sched_C) {
	al := runtime.heap_allocator()
	out := make([]Sched_C, len(list), al) // small, and gone with the test process
	copy(out, list)
	g_sched_ui.list = out
	g_sched_ui.loaded = true
	g_sched_ui.version += 1
}

@(private = "file")
sp_schedules :: proc() -> []Sched_C {
	now := diri_now_unix()
	z := SCHED_LOCAL_ZONE
	weekdays := Sched_Rule{kind = .Weekly, days = SCHED_WEEKDAYS, minute = 9 * 60}
	mwf := Sched_Rule{kind = .Weekly, days = 0b0101010, minute = 18 * 60 + 30}
	hours := Sched_Rule{kind = .Interval, every_min = 120}
	window := Sched_Rule{kind = .Interval, every_min = 60, hours = 0x3FE00}
	daily := Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 23 * 60}
	once := Sched_Rule{kind = .Once, at = sched_local_to_utc(z, sched_local(z, now).day + 12, 8 * 3600)}
	day := i64(86400)
	runs := make([]Sched_C_Run, 4, runtime.heap_allocator())
	runs[0] = {rid = "r4", tid = "s-b", state = .Failed, due = now - day, at = now - day, end = now - day + 70, err = "The folder ~/parser isn't there anymore"}
	runs[1] = {rid = "r3", tid = "s-c", state = .Done, seen = true, due = now - 2 * day, at = now - 2 * day, end = now - 2 * day + 260, result = "Two flaky tests fixed, CI is green"}
	runs[2] = {rid = "r2", state = .Skipped, due = now - 3 * day, at = now - 3 * day, end = now - 3 * day}
	runs[3] = {rid = "r1", tid = "s-d", state = .Done, why = .Asleep, seen = true, due = now - 6 * day, at = now - 6 * day, end = now - 6 * day + 500}
	prompt := "Look at the failing checks on main. Fix the flaky ones, and open a pull request with what you changed.\n\nLeave anything that looks like a real bug alone, and say which ones they were."
	list := make([]Sched_C, 6, runtime.heap_allocator())
	list[0] = {id = "s1", name = "Check CI and fix flakes", prompt = prompt, model_id = "claude-opus-5-5", group_idx = 0, rule = weekdays, runs = runs, wake_mac = true}
	list[1] = {id = "s2", name = "Dependency updates", prompt = "Update the dependencies.", model_id = "claude-opus-5-5", group_idx = 1, rule = mwf, runs = runs[1:2]}
	list[2] = {id = "s3", name = "Watch the error log", prompt = "Read the error log and group what is new.", model_id = "claude-opus-5-5", group_idx = 1, rule = hours}
	list[3] = {id = "s4", name = "Launch checklist", prompt = "Go through the launch checklist.", model_id = "claude-opus-5-5", group_idx = 1, rule = once}
	list[4] = {id = "s5", name = "Triage new issues", prompt = "Label the new issues.", model_id = "claude-opus-5-5", group_idx = 0, rule = window, paused = true, runs = runs[1:2]}
	list[5] = {id = "s6", name = "Nightly benchmark", prompt = "Run the benchmark.", model_id = "claude-opus-5-5", group_idx = 0, rule = daily, paused = true}
	for &s in list do if !s.paused do s.next_due = sched_next_after(s.rule, now, z)
	return list
}

@(private = "file")
sp_reset :: proc(t: ^testing.T, dark := true, w: f32 = 1100, h: f32 = 760) -> bool {
	g_sp.w, g_sp.h = w, h
	store_state_destroy(&g_app.client.state)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":%v,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"s-a"}},"groups":[{{"name":"parser","path":"%s/parser"}},{{"name":"website","path":"%s/website"}}],"threads":[`, dark, g_sp.home, g_sp.home)
	titles := [6]string{"Fix the login race", "Retry on 429", "Cache the font atlas", "Drop old migrations", "Pricing page copy", "Broken footer links"}
	now := diri_now_unix()
	for ti, i in titles {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"s-%c","group_idx":%d,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[]}}`, rune('a' + i), i < 4 ? 0 : 1, ti, g_sp.home, now - i64(i) * 3600)
	}
	strings.write_string(&b, "]}")
	path := fmt.tprintf("%s/.diri-odin/state.json", g_sp.home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return false
	for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(g_app.ui_view.entries)
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return false
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	g_app.locale = .EN
	g_sched_ui.page = .None
	g_sched_ed.open, g_sched_ed.pop = false, .None
	g_sched_list = {}
	g_sched_list.test_accept = true
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sp_give(sp_schedules())
	sp_settle()
	return true
}

@(private = "file")
Sp_Saved :: struct {
	home, test_home: string,
	list:            []Sched_C,
	loaded:          bool,
}

@(private = "file")
sp_begin :: proc(t: ^testing.T, name: string) -> (s: Sp_Saved, ok: bool) {
	s.list, s.loaded = g_sched_ui.list, g_sched_ui.loaded
	s.home = test_home_save()
	s.test_home = fmt.aprintf("%s/../build/test-homes/sched-%s-%d", #directory, name, os.get_pid())
	wl_remove_tree(s.test_home)
	for d in ([]string{"", "/.diri-odin", "/parser", "/website"}) do _ = os.make_directory_all(fmt.tprintf("%s%s", s.test_home, d))
	diri_os_wake_owner_only(true)
	_ = os.set_env("HOME", s.test_home)
	g_sp.home = s.test_home
	g_sp.png = os.get_env("DIRI_SCHED_PNG", runtime.heap_allocator())
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0)) do return s, false
	g_sp.quads = diri_os_headless_quad_buf(&g_sp.qcap)
	return s, true
}

@(private = "file")
sp_end :: proc(s: Sp_Saved) {
	g_sched_ed.open, g_sched_ed.pop, g_sched_ed.projects = false, .None, false
	sched_composer_disarm()
	sched_page_close()
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	daemon_client_disconnect(&g_app.client)
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	g_app.agent_count, g_app.group_count, g_app.active_agent = 0, 0, -1
	g_sched_ui.list, g_sched_ui.loaded = s.list, s.loaded
	g_sched_ui.version += 1
	g_sched_list = {}
	g_marks_still = false
	for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(g_app.ui_view.entries)
	g_app.ui_view = {}
	diri_os_wake_owner_only(false)
	test_home_restore(s.home)
	wl_remove_tree(s.test_home)
	delete(s.test_home)
}

@(private = "file")
sp_open :: proc() {
	sched_page_open(&g_app, .List, "")
	sp_settle()
}

// Scheduled is a page: anything else that is opened simply shows.
@(test)
test_sched_page_navigation :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s, ok := sp_begin(t, "nav")
	defer sp_end(s)
	if !ok || !sp_reset(t) do return

	// The session that was open when the page came up: one click on it, and it is there.
	sp_open()
	testing.expect(t, sched_page_active(&g_app))
	testing.expect_value(t, sp_active(), "") // no row looks selected
	sp_click_row("s-a")
	testing.expect_value(t, sp_active(), "s-a")
	testing.expect(t, !sched_page_active(&g_app), "its own row leaves the page")
	// Another one
	sp_open()
	sp_click_row("s-c")
	testing.expect_value(t, sp_active(), "s-c")
	testing.expect(t, !sched_page_active(&g_app))

	// Words waiting in a session's composer are still there, and typing on the page adds none.
	sched_composer_set(&g_app, "half a thought")
	sp_open()
	sp_type("xyz")
	sp_key(.Enter, MOD_CMD)
	testing.expect_value(t, g_app.composer_field.len, 0) // put away with its session (thread_drafts.odin)
	// ⌘W leaves the page and closes nothing.
	n := g_app.agent_count
	sp_key(.W, MOD_CMD)
	testing.expect(t, !sched_page_active(&g_app))
	testing.expect_value(t, sp_active(), "s-c")
	testing.expect_value(t, g_app.agent_count, n)
	testing.expect_value(t, field_str(&g_app.composer_field), "half a thought")
	// So does Escape on the list.
	sp_open()
	sp_key(.Escape)
	testing.expect_value(t, sp_active(), "s-c")
	field_clear(&g_app.composer_field)

	// ⌘1, ⌘N and ⌘K
	sp_open()
	sp_key(.Num_1, MOD_CMD)
	testing.expect(t, !sched_page_active(&g_app) && g_app.active_agent < 0 && g_app.new_chat_group == space_chat_draft(0), "⌘1 opens the space agent")
	sp_open()
	sp_key(.Num_2, MOD_CMD)
	testing.expect(t, len(sp_active()) > 0 && !sched_page_active(&g_app), "⌘2 opens the first ordinary session")
	sp_open()
	sp_key(.N, MOD_CMD)
	testing.expect(t, !sched_page_active(&g_app) && g_app.active_agent < 0, "⌘N is the new chat")
	testing.expect(t, hd_current(&g_app) >= 0)
	// From a draft and back: its words are kept.
	sp_type("draft words")
	sp_open()
	testing.expect_value(t, g_app.composer_field.len, 0)
	sp_type("lost?")
	sp_key(.W, MOD_CMD)
	testing.expect_value(t, field_str(&g_app.composer_field), "draft words")
	// The draft's own row, ⌘T and ⌘P
	sp_open()
	lay := compute_shell_layout(g_sp.w, g_sp.h, g_app.sidebar_side, g_app.sidebar_width, 1.0, 0.0)
	sg := compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, g_sp.h, lay.sidebar_clip_r)
	row: Rect
	for &r in sg.rows[:sg.row_count] do if r.kind == .Draft do row = r.r
	testing.expect(t, row.w > 0, "the draft has a row")
	sp_click(row.x + 70, row.y + row.h * 0.5)
	testing.expect(t, !sched_page_active(&g_app))
	testing.expect_value(t, field_str(&g_app.composer_field), "draft words")
	sp_open()
	sp_key(.T, MOD_CMD)
	testing.expect(t, !sched_page_active(&g_app), "⌘T")
	sp_open()
	sp_key(.P, MOD_CMD)
	testing.expect(t, g_app.beh.overlay_count > 0, "⌘P opens over the page")
	for _ in 0 ..< 4 do if g_app.beh.overlay_count > 0 do sp_key(.Escape) // out of the folder browser, then out of the menu
	testing.expect(t, sched_page_active(&g_app), "and closing it leaves the page")
	sp_open()
	sp_key(.K, MOD_CMD)
	testing.expect(t, behavior_is_open(&g_app.beh, ID_CMD_MENU), "⌘K opens over the page")
	sp_type("retry")
	sp_key(.Enter)
	testing.expect_value(t, sp_active(), "s-b")
	testing.expect(t, !sched_page_active(&g_app))

	// A run's row opens its session.
	sp_open()
	sp_press(t, .Row, 0)
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Detail)
	sp_press(t, .Run, 1)
	testing.expect_value(t, sp_active(), "s-c")
	testing.expect(t, !sched_page_active(&g_app))

	// The sidebar's button opens the list again, also from inside a schedule, and never toggles away.
	sched_page_open(&g_app, .Detail, "s1")
	sp_settle()
	for _ in 0 ..< 2 {
		_ = sched_button_click(&g_app, Rect{0, 0, 10, 10}, 5, 5)
		testing.expect_value(t, g_sched_ui.page, Sched_Page.List)
	}
}

// The bug that lost a prompt: after looking at, editing or leaving a schedule, an ordinary message
// is an ordinary message.
@(test)
test_sched_messages_never_change_a_schedule :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s, ok := sp_begin(t, "loss")
	defer sp_end(s)
	if !ok || !sp_reset(t) do return
	before := strings.clone(g_sched_ui.list[4].prompt)
	defer delete(before)

	for step in 0 ..< 4 {
		sched_page_open(&g_app, .Detail, "s5") // its hours can't be said in words: the old path took any text for it
		sp_settle(4)
		if step >= 1 do sp_press(t, .Edit)
		if step >= 2 {
			sp_field(t, .Prompt)
			sp_type("more ")
		}
		if step == 3 do sp_press(t, .Cancel)
		if step % 2 == 0 do sp_key(.N, MOD_CMD)
		else do sp_click_row("s-a")
		testing.expect(t, !sched_page_active(&g_app))
		g_sched_list.test_sent_count = 0
		sched_composer_set(&g_app, "please rename the config file")
		peer := ac_connect(&g_app.client) // answer_cards_tests.odin
		testing.expect(t, sched_composer_detect(&g_app) == nil, "not a schedule")
		testing.expect(t, !sched_intercept_submit(&g_app, "please rename the config file"), "sent as a message")
		ac_disconnect(&g_app.client, peer)
		testing.expect_value(t, g_sched_list.test_sent_count, 0)
		testing.expect_value(t, g_sched_ui.list[sched_ui_find("s5")].prompt, before)
		field_clear(&g_app.composer_field)
		g_sched_ed.open = false
	}

	// Saying a time is opt-in: Return sends normally until the user arms the chip.
	start_new_chat_home(&g_app, 0)
	sched_composer_set(&g_app, "every weekday at 9, check CI")
	peer := ac_connect(&g_app.client) // answer_cards_tests.odin
	testing.expect(t, !sched_intercept_submit(&g_app, "every weekday at 9, check CI"), "unarmed Return sends normally")
	testing.expect_value(t, g_sched_ui.page, Sched_Page.None)
	sched_composer_arm(&g_app)
	testing.expect(t, sched_intercept_submit(&g_app, "every weekday at 9, check CI"))
	ac_disconnect(&g_app.client, peer)
	testing.expect(t, strings.contains(sp_sent(), `"new_id":`) && !strings.contains(sp_sent(), `"id":"s`), sp_sent())
	testing.expect_value(t, g_app.composer_field.len, 0)
	testing.expect(t, !g_sched_ui.armed, "disarmed after scheduling")
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Detail)
	sp_settle(4)
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Detail) // before the daemon's list has it
}

// Composer scheduling is opt-in: typing "tonight" or a schedule phrase and pressing Return
// sends a normal message instead of jumping to the Scheduled page. Clicking the footer chip
// arms scheduling (and ⌘K "Schedule a task" pre-arms it).
@(test)
test_sched_composer_opt_in :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s, ok := sp_begin(t, "optin")
	defer sp_end(s)
	if !ok || !sp_reset(t) do return

	// 1. In a chat, saying "tomorrow at 9" offers a quiet opt-in chip; Return does NOT schedule or open Scheduled.
	sp_click_row("s-a")
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	sp_type("tomorrow at 9") // not "tonight": after 21:00 that time is over, and the test failed
	sp_settle(4)
	testing.expect(t, sched_composer_detect(&g_app) != nil, "tomorrow at 9 is detected as a time phrase")
	testing.expect(t, !sched_composer_is_armed(&g_app), "unarmed by default")
	testing.expect(t, g_sched_ui.chip_r.w > 0, "opt-in chip is drawn")
	testing.expect_value(t, g_sched_ui.chip_x_r.w, f32(0)) // no ✕ when unarmed
	g_sched_list.test_sent_count = 0
	peer := ac_connect(&g_app.client) // answer_cards_tests.odin
	testing.expect(t, !sched_intercept_submit(&g_app, "tomorrow at 9"), "Enter sends tomorrow at 9 as a normal message")
	ac_disconnect(&g_app.client, peer)
	testing.expect_value(t, g_sched_list.test_sent_count, 0)
	testing.expect_value(t, g_sched_ui.page, Sched_Page.None)

	// 2. Clicking the chip arms it (✕ appears, focus stays in composer); clicking ✕ or the chip disarms it.
	cr := g_sched_ui.chip_r
	sp_click(cr.x + cr.w * 0.5, cr.y + cr.h * 0.5)
	testing.expect(t, sched_composer_is_armed(&g_app), "clicking chip opts in")
	testing.expect(t, g_sched_ui.chip_x_r.w > 0, "armed chip shows ✕")
	testing.expect_value(t, g_app.beh.focused_id, ID_COMPOSER_INPUT)

	xr := g_sched_ui.chip_x_r
	sp_click(xr.x + xr.w * 0.5, xr.y + xr.h * 0.5)
	testing.expect(t, !sched_composer_is_armed(&g_app), "clicking ✕ disarms")
	testing.expect_value(t, g_sched_ui.chip_x_r.w, f32(0))
	testing.expect_value(t, g_app.beh.focused_id, ID_COMPOSER_INPUT)

	// Re-arm and click the chip body to disarm as well.
	cr = g_sched_ui.chip_r
	sp_click(cr.x + cr.w * 0.5, cr.y + cr.h * 0.5)
	testing.expect(t, sched_composer_is_armed(&g_app))
	cr = g_sched_ui.chip_r
	sp_click(cr.x + 20, cr.y + cr.h * 0.5)
	testing.expect(t, !sched_composer_is_armed(&g_app), "clicking armed chip body disarms")

	// 3. Switching chats or clearing the composer automatically disarms.
	cr = g_sched_ui.chip_r
	sp_click(cr.x + cr.w * 0.5, cr.y + cr.h * 0.5)
	testing.expect(t, sched_composer_is_armed(&g_app))
	sp_click_row("s-b")
	testing.expect(t, !sched_composer_is_armed(&g_app), "switching chats disarms")

	start_new_chat_home(&g_app, 0)
	sp_type("every weekday at 9, check CI")
	sp_settle(4)
	cr = g_sched_ui.chip_r
	sp_click(cr.x + cr.w * 0.5, cr.y + cr.h * 0.5)
	testing.expect(t, sched_composer_is_armed(&g_app))
	field_clear(&g_app.composer_field)
	sp_settle(2)
	testing.expect(t, !g_sched_ui.armed, "clearing composer disarms")

	// 4. ⌘K "Schedule a task" explicitly opts in: typing a task and submitting creates the schedule.
	g_sched_list.test_sent_count = 0
	sched_cmd_execute(&g_app, Cmd_Entry{kind = .Schedule, search_idx = 0})
	testing.expect(t, g_sched_ui.armed, "Schedule a task pre-arms scheduling")
	sp_type("check CI")
	sp_settle(4)
	testing.expect(t, sched_composer_is_armed(&g_app), "armed once task is typed")
	peer = ac_connect(&g_app.client)
	testing.expect(t, sched_intercept_submit(&g_app, field_str(&g_app.composer_field)), "armed Return creates schedule")
	ac_disconnect(&g_app.client, peer)
	testing.expect_value(t, g_sched_list.test_sent_count, 1)
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Detail)
	testing.expect(t, !g_sched_ui.armed, "disarmed after creating schedule")

	// 5. Visual frames (when DIRI_SCHED_PNG is set): dark & light, chat "tomorrow at 9" unarmed + Home unarmed/armed.
	if len(g_sp.png) > 0 {
		for dark in ([2]bool{true, false}) {
			tag := dark ? "dark" : "light"
			if !sp_reset(t, dark, 1100, 740) do return
			// Chat with "tomorrow at 9" (opt-in unarmed)
			sp_click_row("s-a")
			if live := app_active_store_thread(&g_app); live != nil {
				append(&live.messages, Store_Message{from_user = true, text = strings.clone("When should we cut the release?")})
				append(&live.messages, Store_Message{from_user = false, text = strings.clone("Tests are green. Whenever you're ready.")})
			}
			g_app.beh.focused_id = ID_COMPOSER_INPUT
			sp_type("tomorrow at 9")
			sp_frame(Event{kind = .Mouse_Move, x = 5, y = 5})
			sp_settle()
			sp_shot(fmt.tprintf("optin-chat-%s", tag))

			// Home composer with time phrase: unarmed vs armed
			start_new_chat_home(&g_app, 0)
			sp_type("every weekday at 9, check CI and fix flakes")
			sp_frame(Event{kind = .Mouse_Move, x = 5, y = 5})
			sp_settle()
			sp_shot(fmt.tprintf("optin-home-unarmed-%s", tag))

			cr := g_sched_ui.chip_r
			sp_click(cr.x + cr.w * 0.5, cr.y + cr.h * 0.5)
			sp_frame(Event{kind = .Mouse_Move, x = 5, y = 5})
			sp_settle()
			sp_shot(fmt.tprintf("optin-home-armed-%s", tag))
		}
	}
}

@(test)
test_sched_editor_saves_only_changes :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s, ok := sp_begin(t, "edit")
	defer sp_end(s)
	if !ok || !sp_reset(t) do return
	edit :: proc(id: string) {
		g_sched_ed.open = false
		g_sched_list.test_sent_len = 0
		g_sched_list.test_sent_count = 0
		sched_page_open(&g_app, .Detail, id)
		sched_ed_begin(&g_app, &g_sched_ui.list[sched_ui_find(id)])
		sp_settle(4)
	}
	has :: proc(keys: ..string) -> bool {
		for k in ([]string{"name", "prompt", "rule", "model_id", "cwd", "group_idx", "host"}) {
			want := false
			for w in keys do want ||= w == k
			if strings.contains(sp_sent(), fmt.tprintf(`"%s":`, k)) != want do return false
		}
		return true
	}

	// Nothing changed: nothing sent, back to the schedule.
	edit("s1")
	sp_key(.Enter, MOD_CMD)
	testing.expect_value(t, g_sched_list.test_sent_count, 0)
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Detail)

	// The name alone
	edit("s1")
	sp_field(t, .Name)
	sp_key(.A, MOD_CMD)
	sp_type("CI")
	sp_press(t, .Save)
	testing.expect(t, has("name") && strings.contains(sp_sent(), `"id":"s1"`), sp_sent())
	testing.expect_value(t, g_sched_ui.list[sched_ui_find("s1")].name, "CI")

	// The time, typed
	edit("s1")
	sp_field(t, .Time)
	testing.expect_value(t, g_sched_ed.pop, Ed_Pop.Time)
	sp_type("7:10am")
	sp_key(.Enter)
	testing.expect_value(t, g_sched_ed.pop, Ed_Pop.None)
	sp_key(.Enter, MOD_CMD)
	testing.expect(t, has("rule") && strings.contains(sp_sent(), `"minute":430`), sp_sent())

	// An hour window can't be shown as fields: it is kept, offered by name, and comes back when
	// chosen again.
	edit("s5")
	testing.expect_value(t, g_sched_ed.tm.repeat, Ed_Repeat.Keep)
	sp_field(t, .Prompt)
	sp_key(.End, MOD_CMD)
	sp_type(" Twice.")
	sp_key(.Enter, MOD_CMD)
	testing.expect(t, has("prompt") && strings.contains(sp_sent(), "Label the new issues. Twice."), sp_sent())
	edit("s5")
	sp_field(t, .Repeat)
	sp_key(.End)
	sp_key(.Enter)
	testing.expect_value(t, g_sched_ed.tm.repeat, Ed_Repeat.Chosen)
	testing.expect(t, sched_ed_dirty())
	sp_field(t, .Repeat)
	sp_key(.Home)
	sp_key(.Enter)
	testing.expect(t, !sched_ed_dirty(), "back to the rule it had")

	// Project: its folder goes with it. The new-chat project isn't touched.
	edit("s1")
	group := g_app.new_chat_group
	sp_field(t, .Project)
	testing.expect(t, pp_is_open(&g_app))
	sp_type("website")
	sp_key(.Enter)
	testing.expect_value(t, g_sched_ed.group, 1)
	testing.expect_value(t, g_app.new_chat_group, group)
	sp_key(.Enter, MOD_CMD)
	testing.expect(t, has("group_idx", "cwd") && strings.contains(sp_sent(), "/website"), sp_sent())

	// Agent: the schedule's own, not the composer's.
	mine := strings.clone(model_current(&g_app).id)
	defer delete(mine)
	g_sched_ui.list[sched_ui_find("s2")].model_id = "claude-haiku-4-5-20251001"
	edit("s2")
	testing.expect_value(t, string(g_sched_ed.model[:g_sched_ed.model_len]), "claude-haiku-4-5-20251001")
	sp_field(t, .Agent)
	testing.expect_value(t, g_sched_ed.pop, Ed_Pop.Model)
	sp_key(.Up)
	sp_key(.Enter)
	testing.expect(t, string(g_sched_ed.model[:g_sched_ed.model_len]) != "claude-haiku-4-5-20251001")
	testing.expect_value(t, model_current(&g_app).id, mine)
	sp_key(.Enter, MOD_CMD)
	testing.expect(t, has("model_id"), sp_sent())

	// Escape asks before dropping changes; leaving keeps them for next time.
	edit("s3")
	sp_field(t, .Prompt)
	sp_type("Also: ")
	sp_key(.Escape)
	testing.expect(t, sched_ed_confirming() && g_sched_ui.page == .Edit)
	sp_press(t, .Keep)
	g_sched_list.test_sent_count = 0
	sp_click_row("s-a")
	testing.expect_value(t, sp_active(), "s-a")
	sp_open()
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Edit)
	testing.expect(t, strings.contains(field_str(&g_sched_ed.prompt), "Also: "))
	testing.expect_value(t, g_sched_list.test_sent_count, 0)
	sp_press(t, .Cancel)
	sp_press(t, .Discard)
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Detail)
	testing.expect_value(t, g_sched_list.test_sent_count, 0)

	// Nobody listening: the form stays, and says so.
	edit("s3")
	sp_field(t, .Name)
	sp_type("Z")
	g_sched_list.test_accept = false
	sp_key(.Enter, MOD_CMD)
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Edit)
	testing.expect(t, g_sched_ed.has_err && g_sched_ed.err == .Offline)
	g_sched_list.test_accept = true

	// A prompt longer than the composer's 4096 bytes survives whole.
	long := strings.repeat("word ", 2000)
	defer delete(long)
	g_sched_ui.list[sched_ui_find("s3")].prompt = long
	edit("s3")
	sp_field(t, .Prompt)
	sp_key(.End, MOD_CMD)
	sp_type("end")
	sp_key(.Enter, MOD_CMD)
	testing.expect(t, strings.contains(sp_sent(), "word word end") && len(sp_sent()) > 10000)
}

// New, in each kind of repeat.
@(test)
test_sched_editor_creates :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s, ok := sp_begin(t, "new")
	defer sp_end(s)
	if !ok || !sp_reset(t) do return
	begin :: proc(t: ^testing.T, r: Ed_Repeat) {
		g_sched_ed.open = false
		sched_page_open(&g_app, .List, "")
		sp_settle(3)
		sp_press(t, .New)
		sp_type("Do it.")
		if r == .Daily do return
		sp_field(t, .Repeat)
		sp_key(.Home)
		for _ in 0 ..< int(r) do sp_key(.Down)
		sp_key(.Enter)
		testing.expect_value(t, g_sched_ed.tm.repeat, r)
	}
	z := SCHED_LOCAL_ZONE
	today := sched_local(z, diri_now_unix()).day
	made :: proc() -> Sched_Rule {return g_sched_ui.list[len(g_sched_ui.list) - 1].rule}

	// An empty prompt can't be saved.
	sp_open()
	sp_press(t, .New)
	sp_key(.Enter, MOD_CMD)
	testing.expect(t, g_sched_ed.has_err && g_sched_ui.page == .Edit)

	begin(t, .Daily)
	n := len(g_sched_ui.list)
	sp_key(.Enter, MOD_CMD)
	testing.expect_value(t, len(g_sched_ui.list), n + 1)
	testing.expect_value(t, made(), Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 540})
	testing.expect(t, strings.contains(sp_sent(), `"new_id":"`) && strings.contains(sp_sent(), `"prompt":"Do it."`) && strings.contains(sp_sent(), `"group_idx":0`), sp_sent())
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Detail)
	testing.expect_value(t, g_sched_ui.list[sched_ui_find(sched_ui_page_id())].name, "Do it.")

	begin(t, .Weekdays)
	sp_key(.Enter, MOD_CMD)
	testing.expect_value(t, made().days, SCHED_WEEKDAYS)

	// Chosen days: today's weekday leads; pick others, with the mouse and with the keyboard.
	begin(t, .Chosen)
	for d in 0 ..< 7 do if g_sched_ed.tm.days & (1 << uint(d)) != 0 do sp_press(t, .Day, d)
	testing.expect_value(t, g_sched_ed.tm.days, u8(0))
	sp_key(.Enter, MOD_CMD)
	testing.expect(t, g_sched_ed.has_err && g_sched_ed.err == .Need_Day)
	sp_press(t, .Day, 2)
	sp_key(.Right)
	sp_key(.Space)
	sp_key(.Enter, MOD_CMD)
	testing.expect_value(t, made().days, u8(0b0001100))

	// Every 45 minutes
	begin(t, .Interval)
	sp_field(t, .Every)
	sp_type("45x")
	sp_field(t, .Unit)
	sp_key(.Up)
	sp_key(.Enter)
	sp_key(.Enter, MOD_CMD)
	testing.expect_value(t, made(), Sched_Rule{kind = .Interval, every_min = 45})
	begin(t, .Interval)
	sp_field(t, .Every)
	sp_type("500")
	sp_key(.Enter, MOD_CMD)
	testing.expect(t, g_sched_ed.has_err && g_sched_ed.err == .Need_Every)

	// Once: the date from the calendar with the arrow keys, the time from the list.
	begin(t, .Once)
	testing.expect_value(t, g_sched_ed.tm.day, today + 1)
	sp_field(t, .Date)
	testing.expect_value(t, g_sched_ed.pop, Ed_Pop.Date)
	sp_key(.Down) // into the grid
	sp_key(.Down) // a week on
	sp_key(.Right)
	sp_key(.Page_Down)
	want := ff_add_months(today + 9, 1)
	testing.expect_value(t, g_sched_ed.cal.cursor, want)
	sp_key(.Enter)
	testing.expect_value(t, g_sched_ed.tm.day, want)
	sp_key(.Tab)
	testing.expect_value(t, g_sched_ed.focus, Ed_Focus.Time)
	sp_key(.Down) // opens the list on 9:00
	sp_key(.Down)
	sp_key(.Down)
	sp_key(.Enter)
	testing.expect_value(t, g_sched_ed.tm.minute, 570)
	sp_key(.Enter, MOD_CMD)
	testing.expect_value(t, made(), Sched_Rule{kind = .Once, at = sched_local_to_utc(z, want, 570 * 60)})

	// Typed, and one that has passed
	begin(t, .Once)
	sp_field(t, .Date)
	sp_type("today")
	sp_key(.Enter)
	testing.expect_value(t, g_sched_ed.tm.day, today)
	sp_field(t, .Time)
	sp_type("0:00")
	sp_key(.Enter)
	sp_key(.Enter, MOD_CMD)
	testing.expect(t, g_sched_ed.has_err && g_sched_ed.err == .Past && g_sched_ui.page == .Edit)
	// Nonsense blocks saving; moving on puts the last good one back.
	sp_field(t, .Date)
	sp_type("soonish")
	sp_key(.Enter, MOD_CMD)
	testing.expect(t, g_sched_ed.has_err && g_sched_ed.err == .Bad_Date)
	sp_key(.Tab)
	testing.expect_value(t, field_str(&g_sched_ed.date_f), ff_date_text(today, today, .EN))
}

@(test)
test_sched_page_renders :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	s, ok := sp_begin(t, "render")
	defer sp_end(s)
	if !ok do return

	for dark in ([2]bool{true, false}) {
		if !sp_reset(t, dark) do return
		tag := dark ? "dark" : "light"
		shot :: proc(name, tag: string) {sp_shot(fmt.tprintf("%s-%s", name, tag))}
		sp_open()
		r, _ := sp_hit(.Row, 1)
		sp_frame(Event{kind = .Mouse_Move, x = r.x + 200, y = r.y + 30})
		sp_settle()
		shot("list", tag)

		// Idle: nothing keeps it drawing.
		testing.expect(t, !g_sp.anim, "an idle list doesn't animate")

		sp_press(t, .Row, 0)
		sp_frame(Event{kind = .Mouse_Move, x = 5, y = 5})
		sp_settle()
		shot("schedule", tag)
		testing.expect(t, !g_sp.anim, "an idle schedule doesn't animate")
		sp_press(t, .Edit)
		sp_settle()
		shot("editor", tag)
		testing.expect(t, !g_sp.anim, "an idle editor doesn't animate")
		sp_field(t, .Time)
		sp_settle()
		shot("time-open", tag)
		testing.expect(t, !g_sp.anim, "an idle list of times doesn't animate")
		sp_key(.Escape)
		sp_field(t, .Agent)
		sp_settle()
		shot("agent-open", tag)
		sp_key(.Escape)
		sp_field(t, .Repeat)
		sp_settle()
		shot("repeat-open", tag)
		sp_key(.Home)
		sp_key(.Enter)
		sp_field(t, .Date)
		sp_key(.Down)
		sp_key(.Down)
		sp_settle()
		shot("calendar-open", tag)
		testing.expect(t, !g_sp.anim, "an idle calendar doesn't animate")
		sp_key(.Escape)
		sp_key(.Escape)
		sp_settle()
		shot("discard", tag)
		g_sched_ed.open = false
		sched_page_open(&g_app, .List, "")
		sp_give({})
		sp_settle()
		shot("empty", tag)
	}

	// Narrow, long names, 40 schedules, sidebar on the right
	if !sp_reset(t, true, 660, 720) do return
	g_sched_ui.list[0].name = "Check every failing job on the main branch, then fix whatever turns out to be flaky"
	sp_open()
	sp_shot("narrow-list")
	sp_press(t, .Row, 0)
	sp_settle()
	sp_shot("narrow-schedule")
	sp_press(t, .Edit)
	sp_settle()
	sp_shot("narrow-editor")
	g_sched_ed.open = false
	many := make([]Sched_C, 40, runtime.heap_allocator())
	for &m, i in many {
		m = g_sched_ui.list[i % 6]
		m.id = fmt.aprintf("m%d", i, allocator = runtime.heap_allocator())
	}
	g_sp.w = 1100
	toggle_sidebar_side(&g_app)
	sched_page_open(&g_app, .List, "")
	sp_give(many)
	sp_settle()
	sp_frame(Event{kind = .Scroll, x = 300, y = 400, dy = -900})
	sp_settle()
	sp_shot("many-right")
	// The last one can be reached.
	for _ in 0 ..< 10 do sp_frame(Event{kind = .Scroll, x = 300, y = 400, dy = -900})
	order, _ := sched_list_order()
	lr, found := sp_hit(.Row, order[39])
	testing.expect(t, found && lr.y + lr.h <= g_sp.h, "the last of 40 rows is in view")
	g_app.sidebar_side = .Left
	g_app.sidebar_side_sp = spring_init(0)
}

// diri1_schedules_tests.odin: what saving sends after changing only the prompt of `c`.
sched_test_edit_prompt :: proc(c: Sched_C, prompt: string) -> string {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	list, loaded := g_sched_ui.list, g_sched_ui.loaded
	one := [1]Sched_C{c}
	g_sched_ui.list, g_sched_ui.loaded = one[:], true
	defer {
		g_sched_ed.open = false
		sched_page_close()
		g_sched_ui.list, g_sched_ui.loaded = list, loaded
	}
	g_sched_ed.open = false
	sched_ed_begin(&g_app, &one[0])
	field_clear(&g_sched_ed.prompt)
	_ = field_append_text(&g_sched_ed.prompt, prompt, true)
	rule, _, _ := sched_ed_rule(diri_now_unix(), SCHED_LOCAL_ZONE)
	return sched_ed_line(&g_app, rule, c.id, false)
}
