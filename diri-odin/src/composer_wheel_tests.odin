package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// A draft taller than its box scrolls with the wheel and stays where it was put; the box only
// brings the caret back when the caret moves or the text changes. It used to pull the caret back
// into view on every frame, so a wheel up with the caret at the end snapped straight back.

@(private = "file")
cw_frames :: proc(n: int, evs: []Event = nil) {
	qcap, qc: i32
	quads := diri_os_headless_quad_buf(&qcap)
	bg, ime: [4]f32
	dark: bool
	for i in 0 ..< n {
		diri_os_headless_frame_tick()
		e := i == 0 ? evs : nil
		_ = app_frame(raw_data(e), i32(len(e)), 1300, 800, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}
}

@(private = "file")
cw_text :: proc(s: string) -> Event {
	ev := Event{kind = .Text, text_len = i32(len(s))}
	copy(ev.text[:], s)
	return ev
}

// Caret at the end of a 20-line draft: wheel up, the view stays up; typing, an arrow key or a
// click on the caret's line bring the caret back into view.
@(private = "file")
cw_check :: proc(t: ^testing.T, where_: string) {
	f := &g_app.composer_field
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	field_clear(f)
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 20 do fmt.sbprintf(&b, "%sline %d of a long draft", i > 0 ? "\n" : "", i + 1)
	_ = field_append_text(f, strings.to_string(b), true)
	cw_frames(20)
	r := g_edit.hit_r
	if !testing.expectf(t, g_edit.hit_field == f && r.h > 0, "%s: the composer is drawn", where_) do return
	bottom := f.scroll_y
	if !testing.expectf(t, bottom > COMPOSER_LINE_H * 4, "%s: the draft scrolls (%.1f)", where_, bottom) do return

	wheel := Event{kind = .Scroll, x = r.x + r.w * 0.5, y = r.y + r.h * 0.5, dy = COMPOSER_LINE_H * 3}
	cw_frames(1, {wheel})
	up := f.scroll_y
	testing.expectf(t, up < bottom - COMPOSER_LINE_H * 2, "%s: the wheel moves the view (%.1f -> %.1f)", where_, bottom, up)
	cw_frames(10)
	testing.expectf(t, abs(f.scroll_y - up) < 0.5, "%s: the view stays where the wheel put it (%.1f, then %.1f)", where_, up, f.scroll_y)

	// Typing brings the caret (at the end) back.
	cw_frames(3, {cw_text("!")})
	testing.expectf(t, f.scroll_y >= bottom - 0.5, "%s: typing shows the caret (%.1f)", where_, f.scroll_y)

	// An arrow key brings it back too.
	cw_frames(1, {wheel})
	cw_frames(5)
	testing.expectf(t, f.scroll_y < bottom - COMPOSER_LINE_H * 2, "%s: scrolled up again (%.1f)", where_, f.scroll_y)
	cw_frames(3, {Event{kind = .Key_Down, key = .Left}})
	testing.expectf(t, f.scroll_y >= bottom - 0.5, "%s: an arrow key shows the caret (%.1f)", where_, f.scroll_y)

	// With the caret near the top, wheeling down leaves it off screen until it moves.
	ups: [24]Event
	for &e in ups do e = Event{kind = .Key_Down, key = .Up}
	cw_frames(3, ups[:])
	testing.expectf(t, f.scroll_y < 0.5, "%s: ↑ to the first line scrolls to the top (%.1f)", where_, f.scroll_y)
	cw_frames(1, {Event{kind = .Scroll, x = wheel.x, y = wheel.y, dy = -COMPOSER_LINE_H * 3}})
	down := f.scroll_y
	cw_frames(10)
	testing.expectf(t, down > COMPOSER_LINE_H * 2 && abs(f.scroll_y - down) < 0.5, "%s: the view stays down (%.1f, then %.1f)", where_, down, f.scroll_y)
	cw_frames(3, {cw_text("x")})
	testing.expectf(t, f.scroll_y < COMPOSER_LINE_H + 0.5, "%s: typing at the top shows the caret (%.1f)", where_, f.scroll_y)
	field_clear(f)
	cw_frames(3)
}

@(test)
test_composer_wheel_scroll_stays :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/composer-wheel-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		field_clear(&g_app.composer_field)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.splits = {}
		for &c in g_split_h_cache {
			chat_height_cache_destroy(&c)
			c = {}
		}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	state := fmt.tprintf(`{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"parser","path":"%s"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Parser","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":1,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"Why does the parser drop the last row?","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","text":"It stops at the last newline.","steps":[]}}]}}]}}`, home, home)
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)state) == nil) do return
	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""

	// The session's composer.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	cw_frames(5)
	cw_check(t, "session")

	// A new session beside it (⌘D): the split pane's draft.
	if testing.expect(t, split_open_draft(&g_app, .Row), "draft pane") {
		cw_frames(5)
		cw_check(t, "split draft")
		g_app.splits = {}
	}

	// The home composer.
	start_new_chat_home(&g_app)
	cw_frames(5)
	cw_check(t, "home")
}
