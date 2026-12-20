package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The question before a close, through the real app_frame (headless Metal) on the made-up sessions of
// sidebar_close_tests.odin. DIRI_CONFIRM_PNG=<dir> also writes the frames.

@(private = "file")
ask_up :: proc() -> bool {return sbc_confirm_on_top(&g_app)}

@(private = "file")
ask_press :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle()
}

@(private = "file")
ask_press_rect :: proc(r: Rect) {ask_press(r.x + r.w * 0.5, r.y + r.h * 0.5)}

// The row's own close button, which shows under the pointer.
@(private = "file")
ask_row_x :: proc(t: ^testing.T, id: string) {
	x, y := sc_at(id)
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_settle(3)
	sg := sc_geom()
	idx := find_agent_idx_by_id(&g_app, id)
	for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .Agent && sg.rows[ri].agent_idx == idx {
		if !testing.expect(t, sg.sbg.act_r[ri].w > 0, "the hovered row has its close button") do return
		ask_press_rect(sg.sbg.act_r[ri])
		return
	}
	testing.expect(t, false, "no such row")
}

@(private = "file")
ask_reset :: proc(t: ^testing.T, home: string) -> bool {
	if !sc_reset(t, home) do return false
	g_app.sbc.confirm = true
	return true
}

@(test)
test_close_asks_first_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/close-ask-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_CONFIRM_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer {
		g_sc.png = ""
		if has_png do delete(png)
	}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.locale = .EN
		g_app.beh = {}
		g_app.sbc.confirm = false
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	ALL :: "abcdefgh"

	// 1. The row's close button asks and closes nothing. Cancel, Esc and a click outside all keep it.
	if !ask_reset(t, home) do return
	ask_row_x(t, "s-c")
	sc_shot("confirm-01-one")
	testing.expect(t, ask_up(), "the close button asks")
	testing.expect_value(t, sc_rows(), ALL)
	ask_press_rect(g_app.sbc.no_r)
	testing.expect(t, !ask_up(), "Cancel puts the question away")
	testing.expect_value(t, sc_rows(), ALL)
	ask_row_x(t, "s-c")
	sc_key(.Escape)
	testing.expect(t, !ask_up(), "so does Esc")
	testing.expect_value(t, sc_rows(), ALL)
	ask_row_x(t, "s-c")
	ask_press(900, 700)
	testing.expect(t, !ask_up(), "and a click outside")
	testing.expect_value(t, sc_rows(), ALL)
	// Return and the Close button close it.
	ask_row_x(t, "s-c")
	sc_key(.Enter)
	testing.expect(t, !ask_up())
	testing.expect_value(t, sc_rows(), "abdefgh")
	// Close counts when it is let go: sliding off it takes the press back.
	ask_row_x(t, "s-d")
	ok := g_app.sbc.ok_r
	sc_frame(Event{kind = .Mouse_Down, x = ok.x + 9, y = ok.y + 9, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Move, x = ok.x + 9, y = ok.y - 20})
	sc_frame(Event{kind = .Mouse_Up, x = ok.x + 9, y = ok.y - 20})
	sc_settle(3)
	testing.expect(t, ask_up(), "let go off the button")
	testing.expect_value(t, sc_rows(), "abdefgh")
	ask_press_rect(g_app.sbc.ok_r)
	testing.expect_value(t, sc_rows(), "abefgh")
	sc_key(.Z, MOD_CMD)
	testing.expect_value(t, sc_rows(), "abdefgh")

	// 2. Every other way to close asks too: ⌘W, ⌫, middle-click, the row menu, a swipe.
	if !ask_reset(t, home) do return
	sc_key(.W, MOD_CMD)
	testing.expect(t, ask_up(), "cmd-W")
	sc_key(.W, MOD_CMD) // pressed twice, it does not answer itself
	testing.expect(t, ask_up(), "cmd-W again")
	sc_text("1 and more") // nor is anything typed behind it
	testing.expect_value(t, field_str(&g_app.composer_field), "")
	sc_key(.Escape)
	sc_text("ok") // and the composer has the keys back
	testing.expect_value(t, field_str(&g_app.composer_field), "ok")
	field_clear(&g_app.composer_field)
	sc_click("s-b")
	sc_key(.Backspace)
	testing.expect(t, ask_up(), "delete on a row")
	sc_key(.Escape)
	x, y := sc_at("s-d")
	sc_frame(Event{kind = .Middle_Click, x = x, y = y})
	sc_settle(3)
	testing.expect(t, ask_up(), "middle-click")
	sc_key(.Escape)
	g_app.ctx_menu = Ctx_Menu_State{target_kind = .Agent, target_idx = find_agent_idx_by_id(&g_app, "s-d")}
	execute_ctx_action(&g_app, .Close_Session)
	testing.expect(t, ask_up(), "the row menu")
	sc_key(.Escape)
	sb_swipe_run(&g_app, find_agent_idx_by_id(&g_app, "s-d"), .Close)
	testing.expect(t, ask_up(), "a swipe")
	sc_key(.Escape)
	g_app.ctx_menu = Ctx_Menu_State{target_kind = .Group, target_idx = 1}
	execute_ctx_action(&g_app, .Close_All_Sessions)
	testing.expect(t, ask_up(), "close all in a project")
	testing.expect_value(t, sc_rows(), ALL)
	sc_key(.Enter)
	testing.expect_value(t, sc_rows(), "abcdef")

	// 3. The button on a split pane.
	if !ask_reset(t, home) do return
	testing.expect(t, split_put(&g_app, find_agent_idx_by_id(&g_app, "s-b"), find_agent_idx_by_id(&g_app, "s-a"), .Right))
	sc_settle()
	vis := &g_app.split_vis
	pane_x := toolbar_pane_close(vis.pane_rects[1], vis.sheet, vis.corner_r)
	ask_press_rect(pane_x)
	sc_shot("confirm-02-split-pane")
	testing.expect(t, ask_up(), "a pane's close button")
	si, _ := find_split_for_agent(&g_app, find_agent_idx_by_id(&g_app, "s-b"))
	testing.expect(t, si >= 0, "the split is whole while it asks")
	sc_key(.Escape)
	ask_press_rect(pane_x)
	sc_key(.Enter)
	testing.expect(t, sbg_closed_now(&g_app, find_agent_idx_by_id(&g_app, "s-b")))
	testing.expect(t, !sbg_closed_now(&g_app, find_agent_idx_by_id(&g_app, "s-a")))

	// 4. What an agent or the phone closes goes without a question, and takes an open one about it along.
	if !ask_reset(t, home) do return
	ids: [1]Sbsel_Id
	sbsel_id_set(&ids[0], "s-h")
	_ = sbsel_bulk_close(&g_app, ids[:]) // phone_app.odin
	testing.expect(t, !ask_up())
	testing.expect_value(t, sc_rows(), "abcdefg")
	drop :: proc(id: string) { // the daemon's next state, after diri_close_session
		for &th, i in g_app.client.state.threads do if th.id == id {
			store_thread_destroy(&th)
			ordered_remove(&g_app.client.state.threads, i)
			break
		}
		sync_app_from_daemon(&g_app)
		sc_settle(3)
	}
	drop("s-g")
	testing.expect(t, !ask_up())
	testing.expect_value(t, sc_rows(), "abcdef")
	ask_row_x(t, "s-c")
	testing.expect(t, ask_up())
	drop("s-e")
	testing.expect(t, ask_up(), "another session going leaves the question")
	drop("s-c")
	testing.expect(t, !ask_up(), "its own session going ends it")
	testing.expect_value(t, sc_rows(), "abdf")

	// 5. Nothing to lose, nothing to ask: an empty draft, and a chat that is in Closed already.
	if !ask_reset(t, home) do return
	sc_key(.T, MOD_CMD)
	sc_key(.W, MOD_CMD)
	testing.expect(t, !ask_up(), "an empty draft")
	sc_key(.T, MOD_CMD)
	_ = field_append_text(&g_app.composer_field, "Look into the flaky upload test", true)
	sc_settle(3)
	sc_key(.W, MOD_CMD)
	sc_settle()
	sc_shot("confirm-03-draft")
	testing.expect(t, ask_up(), "a draft with words in it")
	sc_key(.Escape)
	testing.expect_value(t, home_draft_count(&g_app), 1)
	sbg_settle(&g_app, find_agent_idx_by_id(&g_app, "s-d"), false)
	sbc_close_one(&g_app, find_agent_idx_by_id(&g_app, "s-d"))
	testing.expect(t, !ask_up(), "from Closed to History")

	// 6. Don't ask again counts only with Close.
	if !ask_reset(t, home) do return
	ask_row_x(t, "s-c")
	ask_press_rect(g_app.sbc.skip_r)
	sc_shot("confirm-04-dont-ask")
	testing.expect(t, ask_up() && g_app.sbc.skip)
	sc_key(.Escape)
	testing.expect(t, g_app.sbc.confirm, "Cancel leaves the setting on")
	ask_row_x(t, "s-c")
	testing.expect(t, !g_app.sbc.skip, "and the box starts empty")
	ask_press_rect(g_app.sbc.skip_r)
	sc_key(.Enter)
	testing.expect(t, !g_app.sbc.confirm)
	testing.expect_value(t, sc_rows(), "abdefgh")
	ask_row_x(t, "s-d")
	testing.expect(t, !ask_up())
	testing.expect_value(t, sc_rows(), "abefgh")

	// 7. Looks: at work with a long name, several, light, Spanish, Chinese.
	if !ask_reset(t, home) do return
	a := &g_app.agents[find_agent_idx_by_id(&g_app, "s-a")]
	a.title_len = copy(a.title_buf[:], "Work out why the nightly import skips every third row when the file starts with a byte order mark")
	a.turn = .Working
	sc_key(.W, MOD_CMD)
	sc_settle()
	sc_shot("confirm-05-working-long-name")
	g_app.locale = .ES
	sc_settle()
	sc_shot("confirm-06-spanish")
	g_app.locale = .ZH
	sc_settle()
	sc_shot("confirm-07-chinese")
	g_app.locale = .EN
	g_app.dark_mode = false
	sc_settle(60)
	sc_shot("confirm-08-light")
	sc_key(.Escape)
	g_app.dark_mode = true
	sc_click("s-b", MOD_CMD)
	sc_click("s-c", MOD_CMD)
	sc_key(.W, MOD_CMD)
	sc_settle(60)
	sc_shot("confirm-09-three")
	sc_key(.Escape)
	testing.expect_value(t, sc_rows(), ALL)
	field_clear(&g_app.composer_field)
}

// On unless turned off: an older state.json says nothing about it, and off has to be read back as off.
@(test)
test_confirm_close_pref_default_and_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	load :: proc(t: ^testing.T, json: string) -> bool {
		st: Store_State
		store_state_init(&st)
		defer store_state_destroy(&st)
		testing.expect(t, store_state_parse_json(transmute([]u8)json, &st))
		return st.prefs.confirm_close
	}
	testing.expect(t, load(t, `{"version":1,"prefs":{"dark_mode":true},"groups":[],"threads":[]}`))
	for on in ([2]bool{true, false}) {
		st: Store_State
		store_state_init(&st)
		defer store_state_destroy(&st)
		st.prefs.confirm_close = on
		b := strings.builder_make(context.temp_allocator)
		store_state_write_json(&b, &st)
		testing.expect_value(t, load(t, strings.to_string(b)), on)
	}
}
