package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Closing, middle-clicking and dragging sidebar rows through the real app_frame (headless Metal), on
// made-up sessions in a scratch HOME. DIRI_SIDEBAR_PNG=<dir> also writes the frames.

@(private = "file") SC_W :: f32(1100)
@(private = "file") SC_H :: f32(760)

g_sc: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
}

sc_frame :: proc(events: ..Event) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), SC_W, SC_H, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
}

sc_settle :: proc(n := 30) {for _ in 0 ..< n do sc_frame()}

sc_shot :: proc(name: string) {
	if len(g_sc.png) == 0 do return
	bg := g_sc.bg
	bg[3] = 1
	cp := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", g_sc.png, name), context.temp_allocator)
	_ = diri_os_headless_render_png(cp, g_sc.qc, SC_W, SC_H, &bg[0])
}

sc_geom :: proc() -> Sidebar_Geom {
	lay := compute_shell_layout(SC_W, SC_H, g_app.sidebar_side, g_app.sidebar_width, 1.0, 0.0)
	return compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, SC_H, lay.sidebar_clip_r)
}

// Centre of the row of session `id`.
sc_at :: proc(id: string) -> (x, y: f32) {
	sg := sc_geom()
	r, _ := sidebar_find_agent_rect(&sg, find_agent_idx_by_id(&g_app, id))
	return r.x + 70, r.y + r.h * 0.5
}

// Session ids listed in the sidebar, top to bottom, without their "s-".
sc_rows :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	sg := sc_geom()
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind == .Agent do strings.write_string(&b, agent_id(&g_app.agents[sg.rows[ri].agent_idx])[2:])
	}
	return strings.to_string(b)
}

sc_open :: proc() -> string {
	if g_app.active_agent < 0 do return ""
	return agent_id(&g_app.agents[g_app.active_agent])[2:]
}

sc_click :: proc(id: string, mods: u32 = 0) {
	x, y := sc_at(id)
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1), mods = mods})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y, mods = mods})
	sc_settle(3)
}

sc_key :: proc(k: Key_Code, mods: u32 = 0) {
	sc_frame(Event{kind = .Key_Down, key = k, mods = mods})
	sc_settle(3)
}

sc_text :: proc(s: string) {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	sc_frame(ev)
	sc_settle(3)
}

// Session ids that are settled, in the order a..h.
sc_settled :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in 'a' ..= 'h' {
		i := find_agent_idx_by_id(&g_app, fmt.tprintf("s-%c", c))
		if i >= 0 && sbg_is_settled(&g_app, i) do strings.write_rune(&b, c)
	}
	return strings.to_string(b)
}

@(private = "file")
sc_drag :: proc(id: string, dy: f32, shot := "", out := false) {
	x, y := sc_at(id)
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	for k in 1 ..= 12 do sc_frame(Event{kind = .Mouse_Move, x = x, y = y + dy * f32(k) / 12})
	sc_settle(4)
	if len(shot) > 0 do sc_shot(shot)
	if out {
		sc_frame(Event{kind = .Mouse_Move, x = 700, y = -5})
		sc_frame(Event{kind = .Mouse_Up, x = 700, y = -5})
	} else {
		sc_frame(Event{kind = .Mouse_Up, x = x, y = y + dy})
	}
	sc_settle(40)
}

// Starts over with sessions a..f in one project (a newest) and g, h in a second one; a is open.
sc_reset :: proc(t: ^testing.T, home: string) -> bool {
	store_state_destroy(&g_app.client.state)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"s-a"}},"groups":[{{"name":"parser","path":"%s/parser"}},{{"name":"website","path":"%s/website"}}],"threads":[`, home, home)
	titles := [8]string{"Fix the login race", "Retry on 429", "Cache the font atlas", "Drop old migrations", "Profile cold start", "Trim the bundle", "Pricing page copy", "Broken footer links"}
	now := diri_now_unix()
	for ti, i in titles {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"s-%c","group_idx":%d,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[]}}`, rune('a' + i), i < 6 ? 0 : 1, ti, home, now - i64(i) * 3600)
	}
	strings.write_string(&b, "]}")
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return false
	for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(g_app.ui_view.entries)
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return false
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle()
	return true
}

@(test)
test_sidebar_close_and_reorder_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/sidebar-close-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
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
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)

	// 1. A close goes back to the session viewed before, then to the nearest row, then to none.
	if !sc_reset(t, home) do return
	testing.expect_value(t, sc_rows(), "abcdefgh")
	sc_click("s-e")
	sc_click("s-c")
	testing.expect_value(t, sc_open(), "c")
	sc_key(.W, MOD_CMD)
	testing.expect_value(t, sc_rows(), "abdefgh")
	testing.expect_value(t, sc_open(), "e") // viewed before c
	sc_key(.W, MOD_CMD)
	testing.expect_value(t, sc_open(), "a") // and before that
	sc_key(.W, MOD_CMD)
	testing.expect_value(t, sc_open(), "b") // nothing else was viewed: a was on top, so the one below
	sc_click("s-g")
	g_app.sbc.hist_n = 1
	sc_key(.W, MOD_CMD)
	testing.expect_value(t, sc_open(), "f") // the one above, in the next project up
	for _ in 0 ..< 4 do sc_key(.W, MOD_CMD)
	testing.expect_value(t, sc_rows(), "")
	testing.expect_value(t, sc_open(), "")
	sc_key(.W, MOD_CMD) // nothing left to close
	sc_shot("01-none-left")

	// 2. Middle-click: one row, without moving off the open one; then a whole selection, undone as one.
	if !sc_reset(t, home) do return
	x, y := sc_at("s-d")
	sc_frame(Event{kind = .Middle_Click, x = x, y = y})
	sc_settle(3)
	testing.expect_value(t, sc_rows(), "abcefgh")
	testing.expect_value(t, sc_open(), "a")
	sc_click("s-b", MOD_CMD)
	sc_click("s-c", MOD_CMD)
	testing.expect_value(t, g_app.sbsel.units, 3) // a came along as the open one
	sc_shot("02-three-selected")
	x, y = sc_at("s-b")
	sc_frame(Event{kind = .Middle_Click, x = x, y = y})
	sc_settle(3)
	testing.expect_value(t, sc_rows(), "efgh")
	testing.expect_value(t, sc_open(), "e")
	sc_key(.Z, MOD_CMD)
	testing.expect_value(t, sc_rows(), "abcefgh")

	// 3. ⌘W on a selection, and the row menu on one.
	if !sc_reset(t, home) do return
	sc_click("s-b", MOD_CMD)
	sc_click("s-c", MOD_CMD)
	sc_key(.W, MOD_CMD)
	testing.expect_value(t, sc_rows(), "defgh")
	sc_click("s-e", MOD_CMD)
	x, y = sc_at("s-e")
	sc_frame(Event{kind = .Right_Mouse_Down, x = x, y = y})
	sc_settle(3)
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	n := build_ctx_menu_items(&g_app, &items)
	testing.expect_value(t, items[n - 1].label, "Close 2 sessions")
	row_y := y + 6 + f32(n - 1) * 30 + 14
	sc_frame(Event{kind = .Mouse_Move, x = x + 30, y = row_y})
	sc_shot("03-menu-on-two")
	sc_frame(Event{kind = .Mouse_Down, x = x + 30, y = row_y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x + 30, y = row_y})
	sc_settle(3)
	testing.expect_value(t, sc_rows(), "fgh")

	// 4. A draft: ⌘W and middle-click discard it and show the session from before; ⌘Z brings its text back.
	if !sc_reset(t, home) do return
	sc_click("s-c")
	sc_key(.T, MOD_CMD)
	testing.expect_value(t, home_draft_count(&g_app), 1)
	_ = field_append_text(&g_app.composer_field, "Look into the flaky upload test", true)
	sc_settle(3)
	sc_key(.W, MOD_CMD)
	testing.expect_value(t, home_draft_count(&g_app), 0)
	testing.expect_value(t, sc_open(), "c")
	sc_key(.Z, MOD_CMD)
	testing.expect_value(t, home_draft_count(&g_app), 1)
	testing.expect_value(t, field_str(&g_app.composer_field), "Look into the flaky upload test")
	sg := sc_geom()
	for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .Draft do x, y = sg.rows[ri].r.x + 50, sg.rows[ri].r.y + 10
	sc_frame(Event{kind = .Middle_Click, x = x, y = y})
	sc_settle(3)
	testing.expect_value(t, home_draft_count(&g_app), 0)
	testing.expect_value(t, sc_open(), "c")

	// 5. Asking first: Esc keeps everything, Return closes.
	if !sc_reset(t, home) do return
	g_app.sbc.confirm = true
	g_app.agents[find_agent_idx_by_id(&g_app, "s-a")].turn = .Working
	sc_key(.W, MOD_CMD)
	sc_settle()
	sc_shot("04-ask-one")
	testing.expect(t, sbc_confirm_on_top(&g_app))
	sc_key(.Escape)
	testing.expect_value(t, sc_rows(), "abcdefgh")
	sc_click("s-b", MOD_CMD)
	sc_click("s-c", MOD_CMD)
	sc_key(.W, MOD_CMD)
	sc_settle()
	sc_shot("05-ask-three")
	sc_key(.Enter)
	testing.expect_value(t, sc_rows(), "defgh")
	x, y = sc_at("s-f")
	sc_frame(Event{kind = .Middle_Click, x = x, y = y})
	sc_settle()
	ok := g_app.sbc.ok_r
	sc_frame(Event{kind = .Mouse_Down, x = ok.x + 5, y = ok.y + 5, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = ok.x + 5, y = ok.y + 5})
	sc_settle(3)
	testing.expect_value(t, sc_rows(), "degh")
	g_app.settings_tab = .General
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	sc_settle()
	sc_shot("06-settings")
	_, _ = behavior_dismiss_top(&g_app.beh)

	// 5b. With the setting off only a close that would stop a working chat asks.
	if !sc_reset(t, home) do return
	g_app.sbc.confirm = false
	work :: proc(ids: ..string) {for id in ids do g_app.agents[find_agent_idx_by_id(&g_app, id)].turn = .Working}
	asks :: proc(t: ^testing.T, rows: string, loc := #caller_location) { // and Esc leaves everything as it was
		testing.expect(t, sbc_confirm_on_top(&g_app), "asks", loc = loc)
		sc_key(.Escape)
		testing.expect(t, !sbc_confirm_on_top(&g_app), loc = loc)
		testing.expect_value(t, sc_rows(), rows, loc = loc)
	}
	work("s-a", "s-c")
	for dark in ([2]bool{true, false}) {
		g_app.dark_mode = dark
		sc_key(.W, MOD_CMD)
		sc_settle()
		sc_shot(dark ? "14-stop-one-dark" : "14-stop-one-light")
		asks(t, "abcdefgh")
		sc_click("s-b", MOD_CMD)
		sc_click("s-c", MOD_CMD)
		sc_key(.W, MOD_CMD)
		sc_settle()
		sc_shot(dark ? "15-stop-many-dark" : "15-stop-many-light")
		asks(t, "abcdefgh")
		sbsel_clear(&g_app)
	}
	g_app.dark_mode = true
	x, y = sc_at("s-c")
	sc_frame(Event{kind = .Middle_Click, x = x, y = y})
	asks(t, "abcdefgh")
	g_app.ctx_menu = Ctx_Menu_State{target_kind = .Agent, target_idx = find_agent_idx_by_id(&g_app, "s-c")}
	execute_ctx_action(&g_app, .Close_Session)
	asks(t, "abcdefgh")
	for act in ([]Ctx_Action{.Close_All_Sessions, .Remove_Project}) {
		g_app.ctx_menu = Ctx_Menu_State{target_kind = .Group, target_idx = 0}
		execute_ctx_action(&g_app, act)
		sc_settle()
		if act == .Remove_Project do sc_shot("16-stop-remove-project")
		asks(t, "abcdefgh")
	}
	one: [1]Sbsel_Id // ⌫ on a settled chat that still works
	sbsel_id_set(&one[0], "s-c")
	_ = sbsel_bulk_archive(&g_app, one[:])
	testing.expect(t, !sbc_confirm_on_top(&g_app), "settling never asks for one")
	testing.expect(t, !sbsel_bulk_delete(&g_app, one[:]))
	testing.expect(t, sbc_confirm_on_top(&g_app))
	sc_key(.Escape)
	testing.expect(t, find_agent_idx_by_id(&g_app, "s-c") >= 0)
	// Idle ones close at once; a working one after Return.
	sc_click("s-b")
	sc_key(.W, MOD_CMD)
	testing.expect(t, !sbc_confirm_on_top(&g_app) && find_agent_idx_by_id(&g_app, "s-b") < 0, "an idle chat closes without a question")
	sc_click("s-a")
	sc_key(.W, MOD_CMD)
	sc_key(.Enter)
	testing.expect(t, find_agent_idx_by_id(&g_app, "s-a") < 0, "stopped and closed")
	g_app.ctx_menu = Ctx_Menu_State{target_kind = .Group, target_idx = 0}
	execute_ctx_action(&g_app, .Remove_Project)
	sc_key(.Enter)
	testing.expect_value(t, g_app.group_count, 1)
	testing.expect_value(t, sc_rows(), "gh")

	// 6. Dragging rows inside a project.
	if !sc_reset(t, home) do return
	sg = sc_geom()
	step := sg.rows[0].r.h
	{
		_, y0 := sc_at("s-a")
		_, y1 := sc_at("s-b")
		step = y1 - y0
	}
	sc_drag("s-d", -2 * step, "07-dragging")
	testing.expect_value(t, sc_rows(), "adbcefgh")
	sc_shot("08-dropped")
	testing.expect_value(t, sc_open(), "a") // a drag opens nothing
	sc_drag("s-a", 20 * step) // far below: stays in its project, at the end
	testing.expect_value(t, sc_rows(), "dbcefagh")
	sc_drag("s-g", 1.3 * step)
	testing.expect_value(t, sc_rows(), "dbcefahg")
	// New activity does not move a placed row; a new session goes on top.
	g_app.agents[find_agent_idx_by_id(&g_app, "s-f")].sort_ts = diri_now_unix()
	for &th in g_app.client.state.threads do if th.id == "s-f" do th.updated_at = diri_now_unix()
	sbg_mark_dirty(&g_app, false)
	testing.expect_value(t, sc_rows(), "dbcefahg")
	// It is saved, and read back.
	b := strings.builder_make(context.temp_allocator)
	ui_view_serialize(&g_app, &b)
	back: Ui_View_Store
	ui_view_parse(&back, transmute([]u8)strings.to_string(b))
	vb, _ := ui_view_get(&back, "s-b")
	testing.expect_value(t, vb.ord, i64(2))
	for k in back.entries do delete(k, runtime.heap_allocator())
	delete(back.entries)
	// Out of the sidebar: nothing moves.
	sc_drag("s-d", 3 * step, "", true)
	testing.expect_value(t, sc_rows(), "dbcefahg")
	// A selection moves together.
	sc_click("s-d", 0)
	sc_click("s-c", MOD_CMD)
	testing.expect_value(t, g_app.sbsel.units, 2)
	sc_drag("s-c", 3.2 * step, "09-dragging-two")
	testing.expect_value(t, sc_rows(), "befadchg")
	// And back to sorting by itself.
	g_app.ctx_menu = Ctx_Menu_State{target_kind = .Group, target_idx = 0}
	n = build_ctx_menu_items(&g_app, &items)
	found := false
	for it in items[:n] do found |= it.action == .Sort_By_Latest
	testing.expect(t, found, "an ordered project offers to sort by itself")
	execute_ctx_action(&g_app, .Sort_By_Latest)
	testing.expect_value(t, sc_rows()[6:], "hg") // the other project keeps its order
	testing.expect(t, sc_rows()[:6] != "befadc")
	testing.expect(t, !sbo_group_is_ordered(&g_app, 0))

	// 7. Opening a session from the sidebar, then ⌘A and ⌫: edits its draft, settles nothing.
	if !sc_reset(t, home) do return
	DRAFT :: "Retry only the idempotent requests"
	sc_click("s-b")
	sc_text(DRAFT)
	sc_click("s-a")
	sc_click("s-b") // the draft is back, and the last press was on a sidebar row
	testing.expect_value(t, field_str(&g_app.composer_field), DRAFT)
	sc_shot("10-draft-open")
	sc_key(.A, MOD_CMD)
	sc_shot("11-draft-select-all")
	testing.expect_value(t, g_app.sbsel.count, 0)
	testing.expect_value(t, field_selected_text(&g_app.composer_field), DRAFT)
	sc_key(.Backspace)
	sc_settle()
	sc_shot("12-draft-deleted")
	testing.expect_value(t, field_str(&g_app.composer_field), "")
	testing.expect_value(t, sc_settled(), "")
	sc_key(.Backspace) // once more, in the box that is now empty
	testing.expect_value(t, sc_settled(), "")
	// The same with nothing typed.
	sc_click("s-c")
	sc_key(.A, MOD_CMD)
	sc_key(.Backspace)
	testing.expect_value(t, g_app.sbsel.count, 0)
	testing.expect_value(t, sc_settled(), "")
	// ⌫ held through a draft stops at the empty box.
	sc_click("s-b")
	sc_text("ok")
	sc_click("s-a")
	sc_click("s-b")
	for _ in 0 ..< 6 do sc_key(.Backspace)
	testing.expect_value(t, field_str(&g_app.composer_field), "")
	testing.expect_value(t, sc_settled(), "")
	// ⇧↑ in a draft selects text, not rows.
	sc_text("ok")
	sc_click("s-a")
	sc_click("s-b")
	sc_key(.Up, MOD_SHIFT)
	testing.expect_value(t, g_app.sbsel.count, 0)
	testing.expect_value(t, field_selected_text(&g_app.composer_field), "ok")

	// 8. Rows selected on purpose: ⌘A takes the rest, ⌫ settles them, one ⌘Z brings them back.
	if !sc_reset(t, home) do return
	sc_click("s-b", MOD_CMD)
	sc_key(.A, MOD_CMD)
	testing.expect_value(t, g_app.sbsel.units, 8)
	sc_key(.Backspace) // five or more: asks first
	sc_settle()
	sc_shot("13-ask-settle")
	testing.expect(t, sbc_confirm_on_top(&g_app))
	testing.expect_value(t, sc_settled(), "")
	sc_key(.Backspace) // still held: not an answer
	testing.expect(t, sbc_confirm_on_top(&g_app))
	sc_key(.Escape)
	testing.expect_value(t, sc_settled(), "")
	testing.expect_value(t, g_app.sbsel.units, 8) // as it was
	sc_key(.Backspace)
	sc_key(.Enter)
	testing.expect(t, !sbc_confirm_on_top(&g_app))
	testing.expect_value(t, sc_settled(), "abcdefgh")
	sc_key(.Z, MOD_CMD)
	testing.expect_value(t, sc_settled(), "")
	// The row menu asks too, from five on; four go at once.
	four := [4]string{"s-b", "s-c", "s-d", "s-e"}
	sbsel_clear(&g_app)
	sc_click("s-a")
	for id in four do sc_click(id, MOD_CMD)
	g_app.sbsel.ctx_n = copy(g_app.sbsel.ctx[:], g_app.sbsel.ids[:g_app.sbsel.count])
	g_app.sbsel.ctx_bulk = true
	testing.expect(t, sbsel_ctx_run(&g_app, .Settle_Session))
	testing.expect(t, sbc_confirm_on_top(&g_app))
	testing.expect_value(t, sc_settled(), "")
	sc_key(.Escape)
	sc_click("s-a", MOD_CMD)
	testing.expect_value(t, g_app.sbsel.units, 4)
	sc_key(.Backspace)
	testing.expect(t, !sbc_confirm_on_top(&g_app))
	testing.expect_value(t, sc_settled(), "bcde")
	sc_key(.Z, MOD_CMD)
	testing.expect_value(t, sc_settled(), "")
	// A lone ⌫ settles the row just clicked; held, it stops there.
	sc_click("s-c")
	sc_key(.Backspace)
	for _ in 0 ..< 5 do sc_frame(Event{kind = .Key_Down, key = .Backspace, phase = KEY_PHASE_HELD | KEY_PHASE_REPEAT})
	testing.expect_value(t, sc_settled(), "c")
	field_clear(&g_app.composer_field)
	g_app.beh.focused_id = 0 // leave nothing focused for the next test
}
