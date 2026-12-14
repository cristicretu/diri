package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:strings"
import "core:testing"

// The model picker through the real app_frame (headless Metal): one list, search, the
// Intelligence slider (click, drag, arrows), and its entrance and exit.
// DIRI_PICKER_PNG=<dir> also writes the frames.
@(test)
test_model_picker_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/model-picker-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PICKER_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none() // acp_catalog.odin
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return

	open :: proc(settle := 30) {
		g_app.beh.overlay_count = 0
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(model_catalog_slice())), roving_index = i32(model_row_by_id(model_selected_id()))})
		model_picker_open_reset(&g_app)
		sc_settle(settle)
	}
	popup :: proc() -> Rect {
		top, _ := behavior_top_overlay(&g_app.beh)
		return top.bounds
	}
	move :: proc(x, y: f32, settle := 3) {
		sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
		sc_settle(settle)
	}
	typed :: proc(s: string) {
		ev := Event{kind = .Text, text_len = i32(len(s))}
		copy(ev.text[:], s)
		sc_frame(ev)
		sc_settle(3)
	}
	cat := model_catalog_slice()
	// Claude's levels, as `claude` reports them (the test catalog has none).
	saved_eff := make([]Effort_Set, len(cat), context.temp_allocator)
	for &m, i in cat {
		saved_eff[i] = m.efforts
		if m.provider == .Claude do m.efforts = {.Low, .Medium, .High, .XHigh, .Max}
	}
	defer for &m, i in model_catalog_slice() do if i < len(saved_eff) do m.efforts = saved_eff[i]
	spec := model_current(&g_app)
	if !testing.expect(t, spec.provider == .Claude, "a Claude model is chosen") do return
	effort_select(.Claude, .High)
	// Two other chats ran Sonnet and a GPT model more recently: they lead the list.
	sonnet, gpt := "", ""
	for m in cat {
		if m.provider == .Claude && contains_ci(m.label, "sonnet") do sonnet = m.id
		if m.provider == .Codex && len(gpt) == 0 do gpt = m.id
	}
	if !testing.expect(t, len(sonnet) > 0 && len(gpt) > 0, "catalog has Sonnet and a GPT") do return
	ths := g_app.client.state.threads[:]
	if !testing.expect(t, len(ths) >= 3) do return
	now := diri_now_unix()
	ths[1].model_id, ths[1].updated_at = strings.clone(sonnet), now + 20
	ths[2].model_id, ths[2].updated_at = strings.clone(gpt), now + 10

	// Entrance: 80 ms, fade and a 4 px slide out of the button; one shot per 60 Hz frame.
	open(0)
	for i in 0 ..< 7 {
		sc_shot(fmt.tprintf("00-opening-%d", i))
		sc_frame()
	}
	sc_settle()
	sc_shot("01-open")
	testing.expect(t, popup().w == PICKER_W, "one list")
	rec := picker_rows_test(cat)
	testing.expect(t, len(rec) >= 3 && cat[rec[0]].id == sonnet && cat[rec[1]].id == gpt && cat[rec[2]].provider == .Claude && cat[rec[2]].id != sonnet, "other recent models first, then Claude's group")

	tr := model_picker_slider_rect(popup(), cat)
	if !testing.expect(t, tr.w > 0, "Claude's levels make a slider") do return
	opts: [16]Effort_Level
	n := effort_options(spec, &opts)

	// Hover a row, then the track: the bubble previews the level under the pointer.
	p := popup()
	move(p.x + 80, p.y + PICKER_PAD + PICKER_SEARCH_H + PICKER_PAD + PICKER_ROW * 1.5)
	sc_shot("02-row-hover")
	gif := 0
	g :: proc(n: ^int) {sc_shot(fmt.tprintf("g-%03d", n^)); n^ += 1}
	for i in 0 ..= 12 { // the pointer walks right along the track
		sc_frame(Event{kind = .Mouse_Move, x = tr.x + tr.w * (0.1 + 0.07 * f32(i)), y = tr.y + tr.h * 0.5})
		for _ in 0 ..< 3 {sc_frame(); g(&gif)}
	}
	move(tr.x + tr.w * 0.75, tr.y + tr.h * 0.5, 20)
	sc_shot("03-slider-hover")

	// Click near the right end: that level, and the menu stays open.
	x := tr.x + tr.w - 6
	sc_frame(Event{kind = .Mouse_Down, x = x, y = tr.y + tr.h * 0.5, key = Key_Code(1)})
	for _ in 0 ..< 12 {sc_frame(); g(&gif)}
	testing.expect_value(t, effort_selected(.Claude), opts[n - 1])
	testing.expect(t, g_app.beh.overlay_count > 0, "the menu stays open")
	// Drag left while pressed: it follows the pointer and snaps to levels.
	for i in 1 ..= 16 {
		sc_frame(Event{kind = .Mouse_Move, x = x + (tr.x + tr.w * 0.36 - x) * f32(i) / 16, y = tr.y + tr.h * 0.5})
		g(&gif)
	}
	sc_shot("04-dragging")
	sc_frame(Event{kind = .Mouse_Up, x = tr.x + tr.w * 0.36, y = tr.y + tr.h * 0.5})
	for _ in 0 ..< 20 {sc_frame(); g(&gif)}
	want := opts[int(f32(n - 1) * (tr.w * 0.36 - PICKER_SL_INSET) / (tr.w - PICKER_SL_INSET * 2) + 0.5)]
	testing.expect_value(t, effort_selected(.Claude), want)
	move(p.x + 80, p.y + PICKER_PAD + 10)
	sc_shot("05-released")

	// Arrows step it.
	before := effort_selected(.Claude)
	sc_key(.Right)
	sc_settle()
	testing.expect(t, effort_selected(.Claude) > before, "→ raises it")
	sc_shot("06-arrow")

	// Search ranks across providers and forgives: "op55" is Opus 5.5.
	typed("op55")
	sc_shot("07-search-fuzzy")
	if hits := picker_rows_test(cat); testing.expect(t, len(hits) > 0, "op55 matches") do testing.expect(t, contains_ci(cat[hits[0]].label, "opus"), "Opus first")
	for _ in 0 ..< 4 do sc_key(.Backspace)
	// A level after the name: shown on the rows that have it, and set on Enter.
	typed("son")
	sc_shot("07-search")
	for r in picker_rows_test(cat) do testing.expect(t, contains_ci(cat[r].label, "son"), "no scattered-letter matches")
	typed(" hi") // half-typed: the list doesn't empty
	testing.expect(t, len(picker_rows_test(cat)) > 0, "half-typed level keeps the rows")
	typed("gh")
	sc_shot("07-search-level")
	sc_key(.Enter)
	testing.expect_value(t, model_selected_id(), sonnet)
	testing.expect_value(t, effort_selected(.Claude), Effort_Level.High)
	testing.expect_value(t, g_app.beh.overlay_count, 0)
	model_select_id(&g_app, "claude-opus-5-5")
	open()
	typed("zzz")
	sc_shot("08-no-match")
	sc_key(.Escape)
	testing.expect(t, g_picker.qn == 0 && g_app.beh.overlay_count > 0, "Escape clears the search first")

	// Exit: 60 ms fade after Escape closes it.
	sc_key(.Escape)
	testing.expect_value(t, g_app.beh.overlay_count, 0)
	g_app.dark_mode = false
	open()
	sc_shot("09-light")
	sc_frame(Event{kind = .Key_Down, key = .Escape})
	sc_shot("10-closing")
	sc_settle()
	testing.expect(t, !g_picker.shown, "gone after the fade")
}

// A newer Codex is out: one row under Codex's models offers it; Enter starts the update and the
// menu stays open to show it; a failed update offers to try again; a finished one removes the row.
// DIRI_PICKER_PNG=<dir> also writes the frames.
@(test)
test_model_picker_codex_update_row :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/model-picker-codex-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PICKER_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	saved_upd := g_codex_update
	defer {
		g_codex_update = saved_upd
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none() // acp_catalog.odin
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	cat := model_catalog_slice()

	update_row :: proc(cat: []Model_Spec) -> int {
		for r, k in picker_kinds_test(cat) do if r.kind == .Update do return k
		return -1
	}
	g_codex_update = {}
	codex_update_apply(false, false, "0.173.0", "0.177.4")
	g_app.beh.overlay_count = 0
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(cat)), roving_index = i32(model_row_by_id(model_selected_id()))})
	model_picker_open_reset(&g_app)
	sc_settle(30)
	k := update_row(cat)
	if !testing.expect(t, k > 0, "the update row is listed") do return
	rows := picker_kinds_test(cat)
	testing.expect(t, rows[k - 1].kind == .Model && cat[rows[k - 1].mi].provider == .Codex, "right under Codex's models")
	g_picker.at, g_picker.reveal = k, true
	sc_settle(20)
	sc_shot("codex-1-available")

	sc_key(.Enter)
	sc_settle(10)
	testing.expect_value(t, g_codex_update.state, Codex_Update_State.Running)
	testing.expect(t, g_app.beh.overlay_count > 0, "the menu stays open")
	sc_shot("codex-2-updating")

	codex_update_apply(true, false, "0.173.0", "0.177.4")
	sc_settle(10)
	sc_shot("codex-3-failed")

	codex_update_apply(true, true, "0.177.4", "0.177.4")
	sc_settle(10)
	testing.expect_value(t, update_row(cat), -1)
	sc_shot("codex-4-updated")
}
