package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "../sysport/posix"

// What is drawn on top takes the click and the key (layers.odin), through the real app_frame
// (headless Metal) on made-up sessions in a scratch HOME. DIRI_LAYERS_PNG=<dir> also writes the
// frames.

@(private = "file")
ly_click :: proc(r: Rect) {
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(3)
}

// The "/" menu, as the agent answers it.
@(private = "file")
ly_slash_menu :: proc(t: ^testing.T, peer: i32) -> bool {
	ac_type("/")
	asked := ac_drain(peer)
	for line in strings.split_lines_iterator(&asked) {
		if !strings.contains(line, `"op":"commands_get"`) do continue
		out := strings.concatenate({`{"ev":"commands"`, line[len(`{"op":"commands_get"`):len(line) - 1], `,"items":[{"name":"compact","desc":"Summarise the conversation"},{"name":"review","desc":"Review a pull request"},{"name":"init","desc":"Write a CLAUDE.md"},{"name":"security-review","desc":"Review the pending changes"},{"name":"cost","desc":"Show what this session cost"}]}`, "\n"}, context.temp_allocator)
		posix.write(posix.FD(peer), raw_data(out), uint(len(out)))
	}
	sc_settle(20)
	return testing.expect(t, g_app.mention_popup.open && g_app.mention_popup.popup_rect.w > 0, "the / menu is open")
}

@(private = "file")
ly_drag_file :: proc(x, y: f32, n := 20) {
	for _ in 0 ..< n {
		sc_frame(Event{kind = .Drag_Update, x = x, y = y})
		g_drop.payload = Drop_Payload{items = 1, images = 1}
	}
}

@(private = "file")
ly_drag_end :: proc() {
	drop_on_drop(&g_drop)
	g_app.drag_hover_active = false
	sc_settle(20)
}

@(private = "file")
ly_top :: proc() -> Widget_Id {
	top, ok := behavior_top_overlay(&g_app.beh)
	return ok ? top.id : ID_NONE
}

@(private = "file")
Ly_Env :: struct {
	home:  string,
	saved: string,
	png:   string,
	wn:    Whats_New,
	data:  string,
	peer:  i32,
}

@(private = "file")
ly_begin :: proc(t: ^testing.T, e: ^Ly_Env, name: string) -> bool {
	e.saved = test_home_save()
	e.wn = g_wn
	e.home = fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, name, os.get_pid())
	e.peer = -1
	wl_remove_tree(e.home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", e.home))
	_ = os.make_directory_all(fmt.tprintf("%s/mail", e.home))
	png, has_png := os.lookup_env("DIRI_LAYERS_PNG", context.allocator)
	e.png = has_png ? png : ""
	g_sc.png = e.png
	e.data = g_test_data_dir
	g_test_data_dir = fmt.aprintf("%s/.diri-odin", e.home)
	prompt_stash_reset_for_tests()
	diri_os_wake_owner_only(true)
	os.set_env("HOME", e.home)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return false
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, e.home) do return false
	g_wn = {}
	g_wn_no_fetch = true
	notes := [?]Wn_Release{{version = "2.0.9", date = "2026-12-16", body = "- Sync your agent logins to remote hosts.\n- A note edited here and by an agent keeps both edits.\n- The sidebar menu stays with its session when the list moves."}, {version = "2.0.8", date = "2026-12-14", body = "- Open any file from the chat in a tab.\n- Faster first launch on Linux."}}
	_ = wn_cache_write(wn_dir(), diri_now_unix(), notes[:])
	g_zoom = {}
	g_drop = {}
	e.peer = ac_connect(&g_app.client)
	if !testing.expect(t, e.peer >= 0, "socketpair") do return false
	ac_push(e.peer, e.home, "", "", "", "", true)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle()
	_ = ac_drain(e.peer)
	return testing.expect_value(t, app_active_thread_id(&g_app), "s-a")
}

@(private = "file")
ly_end :: proc(e: ^Ly_Env) {
	ac_disconnect(&g_app.client, e.peer)
	diri_os_wake_owner_only(false)
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	if history_is_open() do history_close()
	if whats_new_is_open() do whats_new_close()
	if canvas_is_open() do canvas_close()
	g_te.open = false
	g_themes.preview_on = false
	g_perm_ui = {}
	g_ctx_pop = {}
	g_drop = {}
	g_zoom = {}
	g_ring = {}
	mru_cancel()
	composer_secrets_clear()
	g_mcpx_pal.open = false
	g_wn = e.wn
	g_wn_no_fetch = false
	g_set_gen.sub = .None
	mention_popup_close(&g_app.mention_popup)
	field_clear(&g_app.composer_field)
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	g_app.settings_scroll.offset = 0
	for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(g_app.ui_view.entries)
	g_app.ui_view = {}
	test_home_restore(e.saved)
	wl_remove_tree(e.home)
	delete(e.home)
	if len(e.png) > 0 do delete(e.png)
	prompt_stash_reset_for_tests()
	delete(g_test_data_dir)
	g_test_data_dir = e.data
	g_sc.png = ""
}

@(test)
test_layers_take_input_where_they_are_drawn :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Ly_Env
	defer ly_end(&e)
	if !ly_begin(t, &e, "layers") do return

	// 1. The "/" menu over a permission request: the click picks the command. It used to answer
	// the request under it.
	ac_push(e.peer, e.home, "", "", ac_bash(1), "", true)
	if !ly_slash_menu(t, e.peer) do return
	row: Rect
	st := &g_app.mention_popup
	for i in 0 ..< st.candidate_count {
		c := st.item_rects[i]
		x, y := c.x + c.w * 0.5, c.y + c.h * 0.5
		for k in 0 ..< g_perm_ui.card_hit.opt_n do if c.w > 0 && rect_contains(g_perm_ui.card_hit.opt_r[k], x, y) && row.w <= 0 do row = c
	}
	if testing.expect(t, row.w > 0, "a row of the menu lies over one of the request's options") {
		sc_frame(Event{kind = .Mouse_Move, x = row.x + row.w * 0.5, y = row.y + row.h * 0.5})
		sc_settle(20)
		sc_shot("01-slash-menu-over-request")
		ly_click(row)
		sc_shot("02-after-the-click")
		testing.expect_value(t, ac_answers(e.peer), "")
		testing.expect(t, strings.has_prefix(ac_composer(), "/") && len(ac_composer()) > 2, "the command is in the composer")
	}
	field_clear(&g_app.composer_field)
	mention_popup_close(&g_app.mention_popup)
	ac_push(e.peer, e.home, "", "", "", "", true)
	sc_settle(20)

	// 2. The permission menu under ⌘K: arrows, Enter and Esc are the palette's.
	ly_click(g_perm_ui.ctrl_r)
	testing.expect(t, g_perm_ui.menu_open, "the permission menu opens")
	sc_settle(20)
	sc_shot("03-permission-menu")
	sc_key(.K, MOD_CMD)
	testing.expect_value(t, ly_top(), ID_CMD_MENU)
	sc_key(.Down)
	sc_key(.Down)
	sc_settle(20)
	sc_shot("04-palette-over-permission-menu")
	if top, ok := behavior_top_overlay(&g_app.beh); ok do testing.expect_value(t, top.roving_index, i32(2))
	testing.expect_value(t, g_perm_ui.hl, -1)
	sc_key(.Escape)
	testing.expect_value(t, ly_top(), ID_NONE)
	testing.expect(t, g_perm_ui.menu_open, "Esc closed the palette, not the menu under it")
	sc_key(.Escape)
	testing.expect(t, !g_perm_ui.menu_open)

	// 3. It goes with its composer: another kind of tab in front has the keys to itself.
	ly_click(g_perm_ui.ctrl_r)
	testing.expect(t, g_perm_ui.menu_open)
	g_app.agents[g_app.active_agent].data = Note_Data{}
	sc_settle(3)
	testing.expect(t, !g_perm_ui.menu_open, "closed with the composer it belongs to")
	g_app.agents[g_app.active_agent].data = Chat_Data{}
	sc_settle(3)

	// 4. ⌘K over a page inside Settings: Esc closes the palette and leaves the page where it is.
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	g_app.settings_tab = .General
	sc_settle(3)
	settings_open_sub(&g_app, .Agents)
	sc_settle(20)
	sc_key(.K, MOD_CMD)
	testing.expect_value(t, ly_top(), ID_CMD_MENU)
	sc_key(.Escape)
	sc_settle(20)
	sc_shot("05-esc-with-palette-over-settings-page")
	testing.expect_value(t, ly_top(), ID_SETTINGS_DIALOG)
	testing.expect_value(t, g_set_gen.sub, Settings_Sub.Agents)
	// A select menu, above the dialog, is closed before anything on the page is.
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_SELECT_MENU, kind = .Dropdown, roving_count = 1})
	sc_key(.Escape)
	testing.expect_value(t, ly_top(), ID_SETTINGS_DIALOG)
	testing.expect_value(t, g_set_gen.sub, Settings_Sub.Agents)
	g_app.settings_tab = .Notifications
	sc_settle(3)
	g_notify_settings.menu_open = 2
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_SELECT_MENU, kind = .Dropdown, roving_count = 1})
	sc_key(.Escape)
	testing.expect_value(t, ly_top(), ID_SETTINGS_DIALOG)
	testing.expect_value(t, g_notify_settings.menu_open, 2)
	sc_key(.Escape)
	testing.expect_value(t, g_notify_settings.menu_open, -1)
	testing.expect_value(t, ly_top(), ID_SETTINGS_DIALOG)
	sc_key(.Escape)
	testing.expect_value(t, ly_top(), ID_NONE)
	g_app.settings_tab = .Appearance

	// 5. The theme editor is above history, the ring and What's New: their shortcuts and keys wait.
	theme_editor_open(&g_app, -1)
	sc_settle(20)
	cmd_y := Event{kind = .Key_Down, mods = MOD_CMD, text_len = 1}
	cmd_y.text[0] = 'y'
	sc_frame(cmd_y)
	sc_settle(20)
	sc_shot("06-theme-editor-after-cmd-y")
	testing.expect(t, theme_editor_is_open() && !history_is_open(), "nothing opens under the editor")
	if history_is_open() do history_close()
	whats_new_open(&g_app)
	if !theme_editor_is_open() do theme_editor_open(&g_app, -1)
	sc_settle(20)
	sc_shot("07-theme-editor-over-whats-new")
	sc_key(.Escape)
	sc_settle(20)
	sc_shot("08-esc-theme-editor-over-whats-new")
	testing.expect(t, !theme_editor_is_open(), "Esc closes the editor, which is on top")
	testing.expect(t, whats_new_is_open(), "and leaves What's New under it")
	whats_new_close()
	g_te.open = false
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh) // the editor goes back to Settings
	sc_settle(20)

	// 6. A file dragged over the window: no drop target under a palette.
	ly_drag_file(700, 300)
	testing.expect_value(t, g_drop.shown.kind, Drop_Target_Kind.Chat)
	ly_drag_end()
	mcpx_palette_open(&g_app)
	sc_settle(20)
	ly_drag_file(700, 300)
	sc_shot("09-file-dragged-over-mcp-palette")
	testing.expect_value(t, g_drop.target.kind, Drop_Target_Kind.None)
	ly_drag_end()
	g_mcpx_pal.open = false
	sc_settle(10)

	// 7. The canvas: a dragged file has no session to land in, and a palette over it keeps clicks.
	sheet := Rect{300, 60, 760, 660}
	for nav in 0 ..< 1 {
		lay := compute_shell_layout(1100, 760, g_app.sidebar_side, g_app.sidebar_width, 1.0, 0.0)
		sheet = lay.sheet_r
	}
	cfr := canvas_frame_make(sheet, {}, 1100, 760, 40, sheet.y + 20, sheet.x + 60, {})
	canvas_toggle(&g_app, cfr)
	sc_settle(60)
	if testing.expect(t, canvas_is_open()) {
		ly_drag_file(700, 400)
		sc_shot("10-file-dragged-over-canvas")
		testing.expect_value(t, g_drop.target.kind, Drop_Target_Kind.None)
		ly_drag_end()
		mcpx_palette_open(&g_app)
		sc_settle(20)
		z := g_canvas.cam.z
		sc_frame(Event{kind = .Right_Mouse_Down, x = 700, y = 400})
		sc_frame(Event{kind = .Magnify, x = 700, y = 400, dx = 0.3})
		sc_settle(3)
		testing.expect_value(t, ly_top(), ID_NONE)
		testing.expect(t, abs(g_canvas.cam.z - z) < 0.001, "a pinch over the palette doesn't zoom the canvas")
		g_mcpx_pal.open = false
	}
}

// ── The table itself ─────────────────────────────────────────────────────────

@(test)
test_layers_paint_and_input_walk_one_order :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Ly_Env
	defer ly_end(&e)
	if !ly_begin(t, &e, "layers-order") do return

	// Everything that can be open at once, opened out of order.
	ask := `{"ev":"mcpx_ask","asks":[{"id":"a1","kind":"add","name":"Docs","to":"","target":"https://docs.example.com/mcp","local":false,"from":"Triage"}]}`
	v, _ := json.parse(transmute([]u8)ask, allocator = context.temp_allocator)
	g_zoom.open = true
	g_note_pick.what = .Project
	defer note_chat_close()
	mcpx_ask_client_apply(v.(json.Object))
	theme_editor_open(&g_app, -1)
	g_wn.open = true
	g_hist.open = true
	_ = mru_open(&g_app, 1)
	if !g_mru.open {
		g_mru.open = true
		g_mru.row_n = 1
	}
	ring_open(&g_ring, 400, 400, []Launcher_Item{{id = "a", label = "A"}, {id = "b", label = "B"}}, -1, 400, 400, 0)
	mcpx_palette_open(&g_app)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CMD_MENU, kind = .Modal, roving_count = 1})
	g_perm_ui.menu_open, g_perm_ui.hl = true, -1
	g_app.sidebar_open, g_app.sidebar_peeking = false, true
	g_app.sidebar_open_sp, g_app.peek_sp = spring_init(0), spring_init(1)
	for _ in 0 ..< 3 {
		g_app.sidebar_peeking = true
		sc_frame()
	}

	// Painted bottom to top, in the enum's order.
	painted := g_layers.painted[:g_layers.painted_n]
	testing.expect_value(t, len(painted), len(Layer) - 10) // the sheet, a side chat, the copied picture, the bar of a file that plays, and the five composer popups the menu covers, and the lines of a chat that waits for nobody
	for i in 1 ..< len(painted) do testing.expect(t, painted[i] > painted[i - 1], fmt.tprintf("%v is painted over %v", painted[i], painted[i - 1]))

	// Input: whatever was painted last has the pointer and the keys, until it closes.
	whole := Rect{0, 0, 1100, 760}
	testing.expect(t, layers_hide_page(&g_app, whole))
	for i := len(painted) - 1; i >= 0; i -= 1 {
		l := painted[i]
		x, y := f32(600), f32(300)
		if l == .Sidebar_Peek do x, y = g_layers.peek_r.x + 20, g_layers.peek_r.y + 20
		testing.expect_value(t, layer_at(&g_app, x, y), l)
		for under in Layer do if under < l && layer_grab(l) == .Window do testing.expect(t, layer_blocked(&g_app, under), fmt.tprintf("%v blocks %v", l, under))
		testing.expect(t, !layer_blocked(&g_app, l), fmt.tprintf("%v is on top", l))
		mx, _ := layer_mouse(&g_app, l, x, y)
		testing.expect_value(t, mx, x)
		if l > .Mention {
			ux, _ := layer_mouse(&g_app, Layer(int(l) - 1), x, y)
			testing.expect_value(t, ux, LAYER_AWAY)
		}
		#partial switch l {
		case .Sidebar_Peek:
			g_app.sidebar_peeking = false
		case:
			_ = layers_event(&g_app, Event{kind = .Key_Down, key = .Escape}, 1100, 760, 0) || layers_popup_key(&g_app, Event{kind = .Key_Down, key = .Escape})
			for l == .Overlays && g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh) // main.odin: behavior_key_down
		}
		testing.expect(t, !layer_is_open(&g_app, l), fmt.tprintf("Esc closed %v", l))
		for k in 0 ..< i do testing.expect(t, layer_is_open(&g_app, painted[k]), fmt.tprintf("and left %v open", painted[k]))
	}
	testing.expect_value(t, layer_at(&g_app, 600, 300), Layer.Sheet)
	testing.expect(t, !layers_hide_page(&g_app, whole))
	g_app.sidebar_open = true
	g_app.sidebar_open_sp, g_app.peek_sp = spring_init(1), spring_init(0)
	sc_settle()

	// Stashed prompts: a press outside closes the popover and still does what it was for.
	for text in ([?]string{"Check the retry budget", "Draft the release notes"}) {
		ac_type(text)
		_ = prompt_stash_save(&g_app)
	}
	g_stash.open = true
	sc_settle()
	sr := g_stash.popover_r
	testing.expect_value(t, layer_at(&g_app, sr.x + 10, sr.y + 10), Layer.Stash)
	testing.expect(t, layers_hide_page(&g_app, whole))
	sc_key(.K, MOD_CMD)
	sc_key(.Escape)
	testing.expect(t, g_stash.open && ly_top() == ID_NONE, "Esc closed the palette over it")
	ly_click(g_perm_ui.ctrl_r)
	testing.expect(t, !g_stash.open && g_perm_ui.menu_open)
	sc_key(.Escape)
	testing.expect(t, !g_perm_ui.menu_open)

	// A row pressed before a sheet opens over it is let go when the button is.
	px, py := sc_at("s-b")
	sc_frame(Event{kind = .Mouse_Down, x = px, y = py, key = Key_Code(1)})
	testing.expect(t, g_app.mouse_down && g_app.sb_drag.phase != nil)
	mcpx_palette_open(&g_app)
	sc_frame(Event{kind = .Mouse_Up, x = px, y = py})
	testing.expect(t, !g_app.mouse_down && g_app.sb_drag.phase == nil, "the press ended")
	testing.expect(t, mcpx_palette_is_open())
	g_mcpx_pal.open = false
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle()

	// The composer's popups take the pointer only where they are drawn, and hide only a web page that is there.
	if !ly_slash_menu(t, e.peer) do return
	r := g_app.mention_popup.popup_rect
	testing.expect_value(t, layer_at(&g_app, r.x + 10, r.y + 10), Layer.Mention)
	testing.expect_value(t, layer_at(&g_app, r.x + r.w + 10, r.y + 10), Layer.Sheet)
	testing.expect(t, !layer_blocked(&g_app, .Sheet))
	beside := Rect{r.x + r.w, 0, 300, 760}
	testing.expect(t, layers_hide_page(&g_app, whole))
	testing.expect(t, !layers_hide_page(&g_app, beside), "a page beside the menu stays")
	g_perm_ui.menu_open = true
	testing.expect(t, layer_blocked(&g_app, .Sheet), "the permission menu blocks the sheet like any menu")
	testing.expect(t, layers_hide_page(&g_app, beside), "a menu that takes the whole window hides every page")
	g_perm_ui.menu_open = false
	field_clear(&g_app.composer_field)
	mention_popup_close(&g_app.mention_popup)
}

// A chat with a web page next to it: the page runs on while the chat's "/" menu is open, unless the
// menu reaches over it. g_tip.pages has the pages that are live in a frame.
@(test)
test_a_menu_beside_a_web_page_leaves_it_live :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Ly_Env
	defer ly_end(&e)
	if !ly_begin(t, &e, "layers-page") do return

	b := create_browser_session(&g_app, 0, "")
	if !testing.expect(t, b >= 0) do return
	bt := app_browser_for_agent(&g_app, b)
	bt.editing_url = false
	bt.native_slot = 7 // no view behind it
	defer if bt.native_slot == 7 do bt.native_slot = -1
	u := "https://example.com"
	copy(bt.url_buf[:], u)
	bt.url_len = len(u)
	chat := find_agent_idx_by_id(&g_app, "s-a")
	select_agent(&g_app, chat)
	if !testing.expect(t, split_put(&g_app, b, chat, .Right, true)) do return
	si, pi := find_split_for_agent(&g_app, chat)
	focus_split_pane(&g_app, si, pi)
	sc_settle()
	if !testing.expect_value(t, g_tip.page_n, 1) do return
	page := g_tip.pages[0]

	if !ly_slash_menu(t, e.peer) do return
	r := g_app.mention_popup.popup_rect
	testing.expect(t, r.x + r.w <= page.x, "the menu is beside the page")
	testing.expect_value(t, g_tip.page_n, 1)
	sc_shot("menu-beside-page")
	g_perm_ui.menu_open = true
	sc_frame()
	testing.expect_value(t, g_tip.page_n, 0) // that one takes the whole window
	g_perm_ui.menu_open = false
	sc_settle()
	testing.expect_value(t, g_tip.page_n, 1)

	// The menu's place is known once it is drawn, so a change asks for one more frame, and only one.
	testing.expect(t, !layers_popups_moved(&g_app))
	g_app.mention_popup.popup_rect.w = page.x - r.x + 20
	testing.expect(t, layers_popups_moved(&g_app))
	testing.expect(t, !layers_popups_moved(&g_app))
	testing.expect(t, layers_hide_page(&g_app, page), "over the page's edge: it has to go")
	field_clear(&g_app.composer_field)
	mention_popup_close(&g_app.mention_popup)
	testing.expect(t, layers_popups_moved(&g_app), "closed")
	testing.expect(t, !layers_hide_page(&g_app, page))
}

@(test)
test_context_meter_offers_the_shared_tooltip :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_tip is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer {g_tip.cand_id = 0; g_ctx_meter = {}}
	offer :: proc(blocked: bool) -> u64 {
		g_ctx_meter.r = Rect{100, 100, 40, 20}
		g_ctx_meter.text_len = copy(g_ctx_meter.text_buf[:], "42,000 of 200,000 tokens")
		tip_frame_begin(110, 110)
		limits_ctx_meter_tooltip(110, 110, blocked)
		return g_tip.cand_id
	}
	testing.expect(t, offer(false) != 0)
	testing.expect_value(t, g_tip.cand_lbl, "42,000 of 200,000 tokens")
	testing.expect_value(t, offer(true), u64(0))
}

// The meter's popover in the real app: a press opens it, the list picks a threshold, a press elsewhere
// closes it and still does what it was for.
@(test)
test_context_popover_in_the_app :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Ly_Env
	defer ly_end(&e)
	if !ly_begin(t, &e, "ctx-popover") do return
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()

	th := app_active_store_thread(&g_app)
	v, _ := json.parse_string(CTX_TEST_ANSWER, allocator = context.temp_allocator)
	b, _ := ctx_breakdown_from_response(v.(json.Object), 0)
	parts := strings.clone(ctx_breakdown_write(&b)) // before a frame frees what it was read from
	th.ctx_used_tokens, th.ctx_window_tokens = b.used, b.window
	u := &g_ctx_pop

	for loc in Locale {
		for id in ([?]Str_Id{.Ctx_Compact_Note, .Ctx_After_Reply, .Ctx_After_Background, .Ctx_Next_Message}) {
			testing.expect(t, measure_text(tr(loc, id), 11) <= CTXP_W - 2 * CTXP_PAD, tr(loc, id))
		}
		for id in Str_Id.Ctx_Messages ..= Str_Id.Ctx_Mcp_Waiting_N do testing.expect(t, measure_text(tr(loc, id), 12) <= CTXP_W - 2 * CTXP_PAD - (id < .Ctx_System_Waiting ? 17 : 0) - 50, tr(loc, id))
		testing.expect(t, measure_text(tr(loc, .Ctx_Compact_At), 12.5) <= CTXP_W - 2 * CTXP_PAD - 80, tr(loc, .Ctx_Compact_At))
	}

	// Before Claude's first answer: the total and the threshold, and no rows.
	sc_settle()
	ly_click(g_ctx_meter.r)
	sc_settle(20)
	testing.expect(t, u.open && u.part_n == 0)
	sc_shot("20-context-no-breakdown")
	sc_key(.Escape)
	testing.expect(t, !u.open)
	sc_settle(20)

	delete(th.ctx_parts)
	th.ctx_parts = parts
	kept, _ := ctx_breakdown_read(parts)
	testing.expect_value(t, kept.parts[0].name, "System prompt")
	ly_click(g_ctx_meter.r)
	sc_settle(20)
	testing.expect_value(t, u.part_n, 10)
	testing.expect_value(t, layer_at(&g_app, u.card.x + 10, u.card.y + 10), Layer.Context)
	sc_shot("21-context")
	row := u.part_r[2]
	sc_frame(Event{kind = .Mouse_Move, x = row.x + 40, y = row.y + row.h * 0.5})
	sc_settle(3)
	sc_shot("22-context-row")
	for l in g_ctx_pop.part_r[:u.part_n] do testing.expect(t, l.y >= u.card.y && l.y + l.h <= u.card.y + u.card.h, "every row is on the card")

	_ = ac_drain(e.peer)
	ly_click(u.sel_r)
	testing.expect(t, u.sel_open && u.opt_n == len(AUTO_COMPACT_CHOICES) && u.hl == 0)
	sc_shot("23-context-list")
	sc_key(.Escape)
	testing.expect(t, u.open && !u.sel_open, "Esc closes the list first")
	ly_click(u.sel_r)
	ly_click(u.opt_r[3])
	testing.expect(t, u.open && !u.sel_open)
	testing.expect_value(t, agent_defaults_auto_compact(.Claude), i64(200_000))
	testing.expect(t, strings.contains(ac_drain(e.peer), `{"op":"agent_defaults_set","agent":"claude","auto_compact":200000}`))
	sc_settle(3)
	sc_shot("24-context-picked")

	// By keys, with a threshold that isn't one of the choices in its place among them.
	agent_defaults_set_auto_compact(.Claude, 250_000)
	sc_key(.Down)
	testing.expect_value(t, u.opts[u.hl], i64(250_000))
	testing.expect_value(t, u.opt_n, len(AUTO_COMPACT_CHOICES) + 1)
	sc_key(.Up)
	sc_key(.Up)
	sc_key(.Enter)
	testing.expect_value(t, agent_defaults_auto_compact(.Claude), i64(150_000))

	// While Claude works it is asked again, at most once a second.
	_ = ac_drain(e.peer)
	th.running = true
	th.ctx_used_tokens += 500
	u.asked_ms = 0
	sc_settle(5)
	testing.expect_value(t, strings.count(ac_drain(e.peer), `"op":"context_ask"`), 1)
	th.running = false

	ly_click(g_perm_ui.ctrl_r)
	testing.expect(t, !u.open && g_perm_ui.menu_open)
	sc_key(.Escape)
	sc_settle(20)

	// The light theme, and a chat of an agent that doesn't tell.
	was := g_app.dark_mode
	g_app.dark_mode = !was
	ly_click(g_ctx_meter.r)
	sc_settle(20)
	sc_shot("25-context-other-theme")
	g_app.dark_mode = was
	delete(th.model_id)
	th.model_id = strings.clone("gpt-6.2-sol")
	sc_settle(20)
	testing.expect(t, !u.open)
	ly_click(g_ctx_meter.r)
	testing.expect(t, !u.open, "Codex has no breakdown to open")
}

@(test)
test_settings_tabs_cover_the_rail :: proc(t: ^testing.T) {
	seen: [len(Settings_Tab)]bool
	for tab in Settings_Tab {
		pos := settings_nav_order(tab)
		if testing.expect(t, pos >= 0 && pos < len(seen)) {
			testing.expect(t, !seen[pos], fmt.tprintf("%v has a place of its own", tab))
			seen[pos] = true
		}
		for loc in Locale do testing.expect(t, len(settings_tab_title(loc, tab)) > 0, fmt.tprintf("%v has a title in %v", tab, loc))
	}
	free_all(context.temp_allocator)
}
