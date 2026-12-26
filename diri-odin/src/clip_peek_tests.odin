#+build darwin
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The copied picture over the message box (clip_peek.odin), through the app's own frames with real keys
// and clicks, on a clipboard of its own.

@(private = "file")
CP_PNG :: #directory + "/../assets/icon.png"

// By the right edge of the test window (1100 wide, sidebar_close_tests.odin): nothing there but the chat.
@(private = "file")
CP_BARE_X :: f32(1040)

@(private = "file")
Cp_Env :: struct {
	home, saved, data: string,
	still, fixed:      bool,
}

@(private = "file")
cp_begin :: proc(t: ^testing.T, e: ^Cp_Env, name: string) -> bool {
	e.saved = test_home_save()
	e.home = fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, name, os.get_pid())
	wl_remove_tree(e.home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", e.home))
	e.data = g_test_data_dir
	g_test_data_dir = fmt.aprintf("%s/.diri-odin", e.home)
	os.set_env("HOME", e.home)
	e.still, e.fixed = g_marks_still, g_marks_still_fixed
	g_marks_still, g_marks_still_fixed = false, true
	diri_os_wake_owner_only(true)
	diri_os_clipboard_use_private(true)
	haptic_test_begin()
	prompt_stash_reset_for_tests()
	clip_peek_end()
	g_clip_peek = {}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return false
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, e.home) do return false
	g_frame_test_dt = 1.0 / 60
	diri_os_headless_live(false, false, true)
	sc_settle(60)
	return testing.expect(t, g_clip_peek.started && g_clip_peek.phase == .None)
}

@(private = "file")
cp_end :: proc(e: ^Cp_Env) {
	cp_reset()
	clip_peek_end()
	g_clip_peek = {}
	haptic_test_end()
	g_marks_still, g_marks_still_fixed = e.still, e.fixed
	g_frame_test_dt = 0
	diri_os_headless_live(false, false, true)
	diri_os_clipboard_use_private(false)
	diri_os_wake_owner_only(false)
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	g_app.agent_count, g_app.active_agent = 0, -1
	prompt_stash_reset_for_tests()
	delete(g_test_data_dir)
	g_test_data_dir = e.data
	test_home_restore(e.saved)
	wl_remove_tree(e.home)
	delete(e.home)
}

// An empty box, and nothing up.
@(private = "file")
cp_reset :: proc() {
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	mention_popup_close(&g_app.mention_popup)
	composer_empty(&g_app)
	if th := app_active_store_thread(&g_app); th != nil {
		delete(th.suggestion)
		th.suggestion = ""
	}
	sc_settle(30)
}

// As a screenshot is copied: the picture alone, no file.
@(private = "file")
cp_screenshot :: proc(t: ^testing.T) {
	testing.expect(t, diri_os_clipboard_set_picture("file://" + CP_PNG), "a picture on the clipboard")
}

// Another window takes the keys, and gives them back.
@(private = "file")
cp_leave_and_come_back :: proc() {
	diri_os_headless_live(false, false, false)
	sc_settle(2)
	diri_os_headless_live(false, false, true)
	sc_frame()
	// The picture is read on another thread; app time stands still meanwhile.
	a, b, c, d, f: f32
	for _ in 0 ..< 5000 {
		if g_clip_peek.phase != .Loading || diri_os_clipboard_peek_tex(&a, &b, &c, &d, &f) != 0 do break
		time.sleep(time.Millisecond)
	}
	sc_frame()
}

// A new screenshot, and its card up.
@(private = "file")
cp_up :: proc(t: ^testing.T, what: string) -> bool {
	cp_reset()
	cp_screenshot(t)
	cp_leave_and_come_back()
	sc_settle(20)
	return testing.expectf(t, g_clip_peek.phase == .Up && g_clip_peek.r.w > 0, "%s: a new picture comes up", what)
}

@(private = "file")
cp_gone :: proc(t: ^testing.T, what: string, attached := 0) {
	sc_settle(40)
	testing.expectf(t, g_clip_peek.phase == .None, "%s: nothing left of it", what)
	testing.expectf(t, len(g_app.composer_attachments) == attached, "%s: %d attached", what, len(g_app.composer_attachments))
	cp_leave_and_come_back()
	testing.expectf(t, g_clip_peek.phase == .None, "%s: the same picture doesn't come back", what)
}

@(private = "file")
cp_key :: proc(key: Key_Code, mods: u32 = 0) {sc_frame(Event{kind = .Key_Down, key = key, mods = mods})}

@(private = "file")
cp_type :: proc(s: string) {
	ev := Event{kind = .Text}
	ev.text_len = i32(copy(ev.text[:], s))
	sc_frame(ev)
}

@(private = "file")
cp_press :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
}

@(test)
test_clip_peek_comes_once_per_copy :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_clip_test_mu)
	defer sync.mutex_unlock(&g_clip_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Cp_Env
	defer cp_end(&e)
	if !cp_begin(t, &e, "clip-peek-once") do return

	// Coming back to a clipboard that hasn't changed.
	cp_leave_and_come_back()
	testing.expect(t, g_clip_peek.phase == .None, "nothing new, nothing up")

	// Copied while Diri has the keys: not looked at until it gets them again.
	seen := g_clip_peek.seen
	cp_screenshot(t)
	sc_settle(60)
	testing.expect(t, g_clip_peek.phase == .None && g_clip_peek.seen == seen, "the clipboard is not watched")
	cp_leave_and_come_back()
	testing.expect_value(t, g_clip_peek.phase, Clip_Peek_Phase.Up)
	change := diri_os_clipboard_change()

	// Its time is up. Nothing on disk, and the clipboard as it was.
	from := g_app.elapsed_sec
	for _ in 0 ..< 600 {
		if g_clip_peek.phase == .None do break
		sc_frame()
	}
	took := g_app.elapsed_sec - from
	testing.expectf(t, took > 4 && took < 5, "away after %.2f s", took)
	testing.expect_value(t, diri_os_clipboard_change(), change)
	testing.expect(t, !os.exists(fmt.tprintf("%s/pasted-images", g_test_data_dir)), "not saved unless attached")
	cp_gone(t, "time")

	// Words, a file that isn't a picture, and a copy of Diri's own.
	diri_os_clipboard_set(raw_data(string("hello")), 5)
	cp_leave_and_come_back()
	testing.expect(t, g_clip_peek.phase == .None, "words")
	testing.expect(t, file_copy_picture(CP_PNG))
	cp_leave_and_come_back()
	testing.expect(t, g_clip_peek.phase == .None, "Diri's own copy")

	// One picture copied as a file: the file itself is attached.
	testing.expect(t, diri_os_clipboard_set_picture(CP_PNG))
	cp_leave_and_come_back()
	testing.expect_value(t, g_clip_peek.phase, Clip_Peek_Phase.Up)
	cp_key(.Tab)
	if testing.expect_value(t, len(g_app.composer_attachments), 1) do testing.expect(t, strings.has_suffix(g_app.composer_attachments[0], "/assets/icon.png"))
	sc_settle(60)

	// The screen is kept private, or there is no box on it to attach to: its moment passes.
	cp_reset()
	privacy_mode_set(true)
	cp_screenshot(t)
	cp_leave_and_come_back()
	testing.expect(t, g_clip_peek.phase == .None, "privacy mode")
	privacy_mode_set(false)
	cp_leave_and_come_back()
	testing.expect(t, g_clip_peek.phase == .None, "and not later either")
	if !cp_up(t, "privacy mode off") do return
	cp_reset()
	cp_key(.Escape)
	sc_settle(40)
	g_app.agents[g_app.active_agent].data = Note_Data{}
	cp_screenshot(t)
	cp_leave_and_come_back()
	testing.expect(t, g_clip_peek.phase == .None, "a note is in front")
}

@(test)
test_clip_peek_attaches :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_clip_test_mu)
	defer sync.mutex_unlock(&g_clip_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Cp_Env
	defer cp_end(&e)
	if !cp_begin(t, &e, "clip-peek-attach") do return

	// Tab: attached as ⌘V would, from the keyboard so without a tap. The picture lands on its tile.
	if !cp_up(t, "Tab") do return
	cp_key(.Tab)
	testing.expect_value(t, g_clip_peek.phase, Clip_Peek_Phase.Landing)
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	testing.expect(t, strings.contains(g_app.composer_attachments[0], "/pasted-images/clip-"))
	testing.expect(t, inline_has_tok(field_str(&g_app.composer_field)), "and has its place in the text")
	sc_settle(4)
	testing.expect(t, g_clip_peek.tile_r.w > 0, "it knows where it is going")
	testing.expect_value(t, len(g_haptic_taps), 0)
	sc_settle(120) // the tile's own picture is waited for, but not for ever
	cp_gone(t, "Tab", 1)

	// A click: the same, with one tap.
	if !cp_up(t, "click") do return
	r := g_clip_peek.r
	cp_press(r.x + r.w - 8, r.y + r.h * 0.5)
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	if testing.expect_value(t, len(g_haptic_taps), 1) do testing.expect_value(t, g_haptic_taps[0].h, Haptic.Alignment)
	sc_settle(120)
	cp_gone(t, "click", 1)

	// Reduce Motion: it fades where it is, the picture doesn't travel, and there is no tap.
	g_marks_still = true
	cp_reset()
	cp_screenshot(t)
	cp_leave_and_come_back()
	y, first := g_clip_peek.r.y, g_clip_peek.ink
	sc_settle(20)
	testing.expect(t, first < 0.9 && g_clip_peek.ink > 0.98, "it fades in")
	testing.expect_value(t, g_clip_peek.r.y, y)
	r = g_clip_peek.r
	cp_press(r.x + 8, r.y + 8)
	testing.expect(t, g_clip_peek.phase == .Leaving && len(g_app.composer_attachments) == 1)
	sc_settle(3)
	testing.expect(t, g_clip_peek.phase == .Leaving && g_clip_peek.ink < 0.9, "it fades out")
	testing.expect_value(t, g_clip_peek.r.y, y) // though the box grew under it
	testing.expect_value(t, len(g_haptic_taps), 1)
	cp_gone(t, "Reduce Motion", 1)
	g_marks_still = false

	// A suggested reply has Tab first, and the card says so. Its words taken, Tab is the card's.
	cp_reset()
	th := app_active_store_thread(&g_app)
	th.suggestion = strings.clone("Try it on a phone", runtime.heap_allocator())
	cp_screenshot(t)
	cp_leave_and_come_back()
	testing.expect(t, g_clip_peek.phase == .Up && !g_clip_peek.tab_free, "it says Attach")
	cp_key(.Tab)
	testing.expect_value(t, field_str(&g_app.composer_field), "Try it on a phone")
	testing.expect(t, len(g_app.composer_attachments) == 0 && g_clip_peek.phase == .Up)
	sc_frame()
	testing.expect(t, g_clip_peek.tab_free, "it says Tab to attach")
	cp_key(.Tab)
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	testing.expect(t, strings.has_prefix(field_str(&g_app.composer_field), "Try it on a phone"))
	sc_settle(120)

	// An open menu has Tab.
	if !cp_up(t, "menu") do return
	g_app.mention_popup.open = true
	testing.expect(t, !clip_peek_tab_free(&g_app, false))
	cp_key(.Tab)
	testing.expect_value(t, len(g_app.composer_attachments), 0)
	mention_popup_close(&g_app.mention_popup)
	testing.expect(t, clip_peek_tab_free(&g_app, false))
	// Shift+Tab isn't Tab.
	cp_key(.Tab, MOD_SHIFT)
	cp_gone(t, "Shift+Tab")

	// Another picture copied while it was up: never that one unseen.
	if !cp_up(t, "changed") do return
	testing.expect(t, diri_os_clipboard_set_picture(CP_PNG))
	cp_key(.Tab)
	testing.expect_value(t, field_str(&g_app.composer_field), "")
	testing.expect_value(t, len(g_app.composer_attachments), 0)
	sc_settle(40)
	testing.expect_value(t, g_clip_peek.phase, Clip_Peek_Phase.None)
}

@(test)
test_clip_peek_goes_away :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_clip_test_mu)
	defer sync.mutex_unlock(&g_clip_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Cp_Env
	defer cp_end(&e)
	if !cp_begin(t, &e, "clip-peek-away") do return

	if !cp_up(t, "typing") do return
	cp_type("h")
	testing.expect_value(t, field_str(&g_app.composer_field), "h")
	testing.expect_value(t, g_clip_peek.phase, Clip_Peek_Phase.Leaving)
	cp_gone(t, "typing")

	// Esc is the card's alone: what it does in the box waits for the next one.
	cp_reset()
	field_append_text(&g_app.composer_field, "hello", true)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	cp_screenshot(t)
	cp_leave_and_come_back()
	sc_settle(20)
	g_app.composer_field.sel_anchor = 0
	cp_key(.Escape)
	testing.expect(t, g_clip_peek.phase == .Leaving && g_app.composer_field.sel_anchor == 0, "Esc put the card away, and only that")
	cp_key(.Escape)
	testing.expect_value(t, g_app.composer_field.sel_anchor, -1)
	cp_gone(t, "Esc")

	if !cp_up(t, "⌘V") do return
	cp_key(.V, MOD_CMD)
	cp_gone(t, "⌘V", 1)

	// ⌘V before the card had a chance: pasted, so not news.
	cp_reset()
	cp_screenshot(t)
	cp_key(.V, MOD_CMD)
	testing.expect_value(t, len(g_app.composer_attachments), 1)
	cp_gone(t, "pasted first", 1)

	// A press elsewhere, but not the click that brought the window forward.
	cp_reset()
	cp_screenshot(t)
	cp_leave_and_come_back()
	cp_press(CP_BARE_X, 200)
	testing.expect_value(t, g_clip_peek.phase, Clip_Peek_Phase.Up)
	sc_settle(20)
	cp_press(CP_BARE_X, 200)
	testing.expect(t, g_clip_peek.phase != .Up)
	cp_gone(t, "press")

	if !cp_up(t, "away again") do return
	diri_os_headless_live(false, false, false)
	sc_settle(30)
	testing.expect_value(t, g_clip_peek.phase, Clip_Peek_Phase.None)
	diri_os_headless_live(false, false, true)
	cp_gone(t, "away again")

	// Under the pointer it waits longer, not for ever.
	if !cp_up(t, "pointer") do return
	r := g_clip_peek.r
	sc_frame(Event{kind = .Mouse_Move, x = r.x + 20, y = r.y + 20})
	sc_settle(6 * 60)
	testing.expect_value(t, g_clip_peek.phase, Clip_Peek_Phase.Up)
	testing.expect_value(t, g_cursor_now, Cursor_Kind.Pointer)
	sc_settle(6 * 60)
	cp_gone(t, "pointer")
}

@(test)
test_clip_peek_rests :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_clip_test_mu)
	defer sync.mutex_unlock(&g_clip_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Cp_Env
	defer cp_end(&e)
	if !cp_begin(t, &e, "clip-peek-rests") do return

	// What it asks of the display: whether it moves, and when it next wants a frame.
	asks :: proc() -> (moving: bool, wake: f64) {
		buf: [16]Quad
		dl := Draw_List{quads = raw_data(buf[:]), cap = len(buf), clip = {0, 0, 2000, 2000}}
		th := theme_current(&g_app)
		held := g_frame_wake_s
		defer g_frame_wake_s = held
		g_frame_wake_s = 0
		moving = clip_peek_draw(&dl, &g_app, {300, 600, 600, 60}, 600, true, &th, LAYER_AWAY, LAYER_AWAY, 1.0 / 60)
		return moving, g_frame_wake_s
	}
	moving, wake := asks()
	testing.expect(t, !moving && wake == 0, "nothing up: no frames")

	cp_screenshot(t)
	cp_leave_and_come_back()
	moving, _ = asks()
	testing.expect(t, moving, "coming up")
	sc_settle(60)
	moving, wake = asks()
	left := g_clip_peek.until - g_app.elapsed_sec
	testing.expect(t, !moving && left > 2 && abs(wake - left) < 0.001, "up: one frame, when its time is over")

	cp_key(.Escape)
	sc_settle(40)
	moving, wake = asks()
	testing.expect(t, !moving && wake == 0, "gone: no frames")
}
