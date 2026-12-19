package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Long sent messages through the real app_frame (headless Metal), on an invented thread and a
// scratch HOME. DIRI_FOLD_PNG=<folder> also writes the frames as PNGs.

@(private = "file")
UF_W :: f32(1180)
@(private = "file")
UF_H :: f32(820)

@(private = "file")
g_uf: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
}

@(private = "file")
UF_LONG :: "Okay, so the export is the next thing I want to fix. When somebody exports a month of readings it takes almost a minute, and for that whole minute the window just sits there with no sign that anything is happening. I tried it with the orchard data from last spring and I honestly thought it had crashed. First find out where the time goes, because I have a feeling we read every file twice, once to count the rows and once to write them. If that is it, count while writing and put the total in at the end. Then show how far along it is, in rows, next to the button that started it, and let me stop it half way without leaving a broken file behind. The file should only appear in the folder once it is finished. After that, look at the names. Right now every export is called export.csv and the second one replaces the first, which already cost us a week of readings in March. Use the station and the month instead, and if that file is already there, add a number. Also check what happens with a station that has no readings at all, because I think we write an empty file and people open it and think they did something wrong. Say there is nothing to export and don't write anything. Test all of this with the large set, not the small one, and with a station name that has a slash in it, since two of ours do. When you are done, write down how long the same export took before and after, and mention the walnut station so I know you read this far."

@(private = "file")
uf_list :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 20 do fmt.sbprintf(&b, "%s%d", i > 0 ? "\n" : "", i + 1)
	return strings.to_string(b)
}

@(private = "file")
UF_LONG_MI :: 2

@(private = "file")
uf_state_json :: proc(home: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-fold"}},"groups":[{{"name":"weather","path":"%s"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"t-fold","group_idx":0,"title":"Faster exports","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, home, diri_now_unix())
	msgs := [?]string{
		"Where does the export code live?",
		"In `src/export.odin`. `export_month` collects the readings and `export_write` turns them into a file; the button in the toolbar calls the first one directly.",
		UF_LONG,
		"The files are read twice, as you guessed. I'll count the rows while writing them, then add the progress and the new names.\n\nThe file is written under a temporary name and renamed once it is complete, so stopping half way leaves nothing behind.",
	}
	for text, i in msgs {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"from_user":%v,"model_id":"claude-opus-5-5","text":`, i % 2 == 0)
		json_write_str(&b, text)
		strings.write_string(&b, `,"steps":[]}`)
	}
	strings.write_string(&b, "]}]}")
	return strings.to_string(b)
}

@(private = "file")
uf_frame :: proc(events: []Event = nil, dt: f32 = 1.0 / 60) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), UF_W, UF_H, dt, g_uf.quads, g_uf.qcap, &g_uf.qc, &g_uf.bg, &dark, &ime)
}

@(private = "file")
uf_settle :: proc(n := 20) {
	for _ in 0 ..< n do uf_frame()
}

@(private = "file")
uf_shot :: proc(name: string) {
	if len(g_uf.png) == 0 do return
	path := fmt.aprintf("%s/%s.png", g_uf.png, name)
	defer delete(path)
	uf_frame(nil, 0.0001)
	bg := g_uf.bg
	bg[3] = 1
	cp := strings.clone_to_cstring(path)
	defer delete(cp)
	_ = diri_os_headless_render_png(cp, g_uf.qc, UF_W, UF_H, &bg[0])
}

@(private = "file")
uf_move :: proc(x, y: f32) {
	ev := [1]Event{Event{kind = .Mouse_Move, x = x, y = y}}
	uf_frame(ev[:])
}

@(private = "file")
uf_click :: proc(r: Rect) {
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	uf_move(x, y)
	down := [1]Event{Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}}
	up := [1]Event{Event{kind = .Mouse_Up, x = x, y = y}}
	uf_frame(down[:])
	uf_frame(up[:])
	uf_settle(6)
}

@(private = "file")
uf_wheel :: proc(dy: f32, n: int) {
	for _ in 0 ..< n {
		ev := [1]Event{Event{kind = .Scroll, x = 700, y = 360, dy = dy}}
		uf_frame(ev[:])
	}
	uf_settle(3)
}

// The sent message's top on screen and its height, from the last frame.
@(private = "file")
uf_item :: proc(mi: int) -> (y, h: f32) {
	for &it in g_app.msg_scroller.items do if it.msg_idx == mi do return it.y_doc - g_app.chat_scroll.offset, it.h_doc
	return -1e6, 0
}

@(private = "file")
uf_row :: proc(t: ^testing.T, mi: int, loc := #caller_location) -> Rect {
	r, ok := user_fold_row(mi)
	testing.expect(t, ok, "the message has the row", loc = loc)
	return r
}

@(test)
test_long_sent_message_in_chat :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/user-fold-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	defer {
		chat_find_close(&g_app)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.splits = {}
		g_app.split_home_draft = 0
		for &c in g_split_h_cache {
			chat_height_cache_destroy(&c)
			c = {}
		}
	}
	png, has_png := os.lookup_env("DIRI_FOLD_PNG", context.allocator)
	g_uf.png = has_png ? png : ""
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)uf_state_json(home)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-fold" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_uf.quads = diri_os_headless_quad_buf(&g_uf.qcap)
	uf_settle(40)
	th := &g_app.client.state.threads[store_find_thread(&g_app.client.state, "t-fold")]
	m := &th.messages[UF_LONG_MI]

	// Closed: short, and only what shows can be selected or clicked.
	_, short_h := uf_item(UF_LONG_MI)
	testing.expect_value(t, short_h, 8 * 20.0 + 18.0 + USER_FOLD_ROW_H)
	_, has := user_fold_row(0)
	testing.expect(t, !has, "a short message has no row")
	row := uf_row(t, UF_LONG_MI)
	for r in g_app.words_wi.runs[:g_app.words_wi.run_count] {
		testing.expectf(t, !strings.contains(r.text, "walnut"), "hidden text is not selectable: %q", r.text)
	}
	uf_shot("closed")
	uf_move(row.x + 20, row.y + 12)
	uf_settle(14)
	uf_shot("closed-hover")

	// Opened: the message's start stays where it is and the rest grows below it.
	y0, _ := uf_item(UF_LONG_MI)
	uf_click(row)
	y1, full_h := uf_item(UF_LONG_MI)
	testing.expect(t, m.user_open && full_h > short_h + 150, "opened")
	testing.expectf(t, abs(y1 - y0) < 0.6, "its start stays put: %.1f -> %.1f", y0, y1)
	uf_shot("open")

	// Closed again with its start above the view: the row stays under the pointer.
	th.messages[3].text = strings.concatenate({th.messages[3].text, strings.repeat("\n\nAnother paragraph of the reply, long enough to scroll.", 30, context.temp_allocator)})
	uf_settle(3)
	uf_wheel(-30, 30) // to the end, then back until the row is in view
	for _ in 0 ..< 400 {
		if r, ok := user_fold_row(UF_LONG_MI); ok && r.y > 120 && r.y < 500 do break
		uf_wheel(20, 1)
	}
	row = uf_row(t, UF_LONG_MI)
	top, _ := uf_item(UF_LONG_MI)
	if testing.expectf(t, top < 40, "the message starts above the view (%.0f)", top) {
		uf_move(row.x + 20, row.y + 12)
		uf_settle(14)
		uf_shot("closing-1")
		uf_click(row)
		uf_shot("closing-2")
		now := uf_row(t, UF_LONG_MI)
		testing.expect(t, !m.user_open, "closed")
		testing.expectf(t, abs(now.y - row.y) < 0.6, "the row stays under the pointer: %.1f -> %.1f", row.y, now.y)
	}

	// Gliding: the cut travels all the way one way, its text goes through the lens, and both ends are
	// the plain frames. The row stays under the pointer on the way back up.
	{
		g_fold_motion = true
		defer g_fold_motion = false
		lens :: proc() -> (n: int) {
			for q in g_uf.quads[:g_uf.qc] do if q.kind == 26 do n += 1
			return
		}
		frames :: proc(t: ^testing.T, m: ^Store_Message, name: string, pinned: bool, row: Rect) {
			x, y := row.x + row.w * 0.5, row.y + row.h * 0.5
			uf_move(x, y)
			down := [1]Event{Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}}
			up := [1]Event{Event{kind = .Mouse_Up, x = x, y = y}}
			uf_frame(down[:])
			opening := m.user_open
			prev, seen, n := f32(0), 0, 0
			for ; m.fold.h > 0 && n < 60; n += 1 {
				if n > 0 do testing.expectf(t, opening ? m.fold.h >= prev : m.fold.h <= prev, "one way only: %.1f after %.1f", m.fold.h, prev)
				prev = m.fold.h
				seen = max(seen, lens())
				if pinned {
					now, _ := user_fold_row(UF_LONG_MI)
					testing.expectf(t, abs(now.y - row.y) < 0.6, "the row stays under the pointer: %.1f -> %.1f", row.y, now.y)
				}
				uf_shot(fmt.tprintf("%s-%02d", name, n))
				uf_frame(n == 0 ? up[:] : nil)
			}
			testing.expectf(t, n > 10 && n < 40, "%s takes a moment and ends (%d frames)", name, n)
			testing.expect(t, seen > 50, "its text went through the lens")
			uf_settle(2)
			testing.expect_value(t, lens(), 0)
		}
		_, short_now := uf_item(UF_LONG_MI)
		uf_wheel(60, 60)
		frames(t, m, "glide-open", false, uf_row(t, UF_LONG_MI))
		_, h := uf_item(UF_LONG_MI)
		testing.expect_value(t, h, full_h)
		for _ in 0 ..< 400 {
			if r, ok := user_fold_row(UF_LONG_MI); ok && r.y < 220 do break // room above to close into
			uf_wheel(-20, 1)
		}
		frames(t, m, "glide-close", true, uf_row(t, UF_LONG_MI))
		_, h = uf_item(UF_LONG_MI)
		testing.expect_value(t, h, short_now)

		// Pressed again half way: it turns round from where it is.
		uf_wheel(60, 60)
		row = uf_row(t, UF_LONG_MI)
		press := [2]Event{{kind = .Mouse_Down, x = row.x + 20, y = row.y + 12, key = Key_Code(1)}, {kind = .Mouse_Up, x = row.x + 20, y = row.y + 12}}
		uf_frame(press[:])
		uf_settle(4)
		mid := m.fold.h
		row = uf_row(t, UF_LONG_MI)
		press[0].x, press[0].y, press[1].x, press[1].y = row.x + 20, row.y + 12, row.x + 20, row.y + 12
		uf_frame(press[:])
		testing.expectf(t, !m.user_open && m.fold.h > 0 && m.fold.h <= mid + 0.6, "turned round from %.1f (%.1f)", mid, m.fold.h)
		uf_settle(40)
		testing.expect(t, m.fold.h == 0, "and came to rest")
		_, h = uf_item(UF_LONG_MI)
		testing.expect_value(t, h, short_now)
	}

	// Find: a match in the hidden part opens the message and shows it.
	find := [1]Event{Event{kind = .Key_Down, key = .F, mods = MOD_CMD}}
	uf_frame(find[:])
	for ch in transmute([]u8)string("walnut") {
		ev := Event{kind = .Text, text_len = 1}
		ev.text[0] = ch
		one := [1]Event{ev}
		uf_frame(one[:])
	}
	uf_settle(14)
	_, total := chat_find_count()
	testing.expect_value(t, total, 1)
	testing.expect(t, m.user_open, "find opened the message its match is in")
	seen := false
	for r in g_app.words_wi.runs[:g_app.words_wi.run_count] {
		if strings.contains(r.text, "walnut") && r.r.y > 60 && r.r.y < UF_H - 120 do seen = true
	}
	testing.expect(t, seen, "and the match is in view")
	uf_shot("find")
	chat_find_close(&g_app)

	// In a split: the same, on the pane's own scroll.
	m.user_open = false
	if testing.expect(t, split_open_draft(&g_app, .Row), "a pane beside the chat") {
		for pi in 0 ..< g_app.splits[0].pane_count {
			ai := g_app.splits[0].panes[pi]
			if ai >= 0 && ai < g_app.agent_count && agent_id(&g_app.agents[ai]) == "t-fold" do focus_split_pane(&g_app, 0, pi)
		}
		uf_settle(30)
		sc := &g_app.split_vis.pane_scrolls[g_app.splits[0].focused]
		sc.offset = 0
		chat_follow_pane_moved(&g_app, 0, g_app.splits[0].focused, 10)
		uf_settle(3)
		h0 := sc.content_h
		row = uf_row(t, UF_LONG_MI)
		uf_shot("split-closed")
		uf_click(row)
		testing.expect(t, m.user_open && sc.content_h > h0 + 150, "opened in a split")
		testing.expectf(t, sc.offset == 0, "without scrolling (%.1f)", sc.offset)
		testing.expect(t, uf_row(t, UF_LONG_MI).y > row.y + 150, "the row moved down with the text")
		uf_shot("split-open")
		g_app.splits = {}
		g_app.split_home_draft = 0
		for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-fold" do select_agent(&g_app, ai)
		uf_settle(10)
	}

	// Light, and the awkward one: many lines of one character.
	m.user_open = false
	delete(th.messages[0].text)
	th.messages[0].text = strings.clone(uf_list())
	toggle_dark_mode(&g_app)
	uf_settle(10)
	uf_wheel(60, 60)
	uf_shot("light-narrow")
	r0 := uf_row(t, 0)
	vis := false
	for r in g_app.words_wi.runs[:g_app.words_wi.run_count] do if r.text == "8" do vis = r.r.x < r0.x + r0.w
	testing.expect(t, vis, "the eighth line shows")
	toggle_dark_mode(&g_app)
}

@(test)
test_user_fold_heights :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !diri_os_headless_init(2.0, 1.0) do return
	lines :: proc(n: int) -> string {
		return strings.trim_right(strings.repeat("line\n", n, context.temp_allocator), "\n")
	}
	// A few lines over is shown whole; from there on it is cut to the same height.
	testing.expect(t, !user_fold(lines(USER_FOLD_LINES + USER_FOLD_SLACK), 400, 14, 20, false).on, "a little longer: whole")
	for n in ([2]int{USER_FOLD_LINES + USER_FOLD_SLACK + 1, 300}) {
		f := user_fold(lines(n), 400, 14, 20, false)
		testing.expect(t, f.on && !f.open, "long")
		testing.expect_value(t, f.full_h, f32(n) * 20)
		testing.expect_value(t, f.shown_h, f32(USER_FOLD_LINES) * 20)
		w, h, _ := user_fold_measure(lines(n), 400, 14, 20, false)
		testing.expect_value(t, h, f32(USER_FOLD_LINES) * 20 + USER_FOLD_ROW_H)
		testing.expect(t, w >= measure_text(tr(g_app.locale, .User_Show_More), USER_FOLD_PT), "wide enough for the row")
		_, h, _ = user_fold_measure(lines(n), 400, 14, 20, true)
		testing.expect_value(t, h, f32(n) * 20 + USER_FOLD_ROW_H)
	}
	// Short messages measure exactly as before.
	w0, h0 := user_bubble_measure("Can you also check the signup page?", 400, 14, 20)
	w1, h1, _ := user_fold_measure("Can you also check the signup page?", 400, 14, 20, true)
	testing.expect(t, w0 == w1 && h0 == h1, "a short message is unchanged")
}

// The bubble's fade joins the chat's: it never lifts the one above the composer or under the header.
@(test)
test_user_fold_fade :: proc(t: ^testing.T) {
	chat := Scroll_Fade{50, 700, 32, 255 * 256 + 255}
	mid := user_fold_fade(chat, 400)
	testing.expect(t, scroll_fade_alpha_at(400, mid) < 0.01 && scroll_fade_alpha_at(360, mid) > 0.99, "fades out at its end")
	testing.expect(t, scroll_fade_alpha_at(50, mid) < 0.01, "and still under the header")
	testing.expect(t, user_fold_fade(chat, 720) == chat, "past the composer's edge: the chat's own")
	none := user_fold_fade({}, 400)
	testing.expect(t, scroll_fade_alpha_at(400, none) < 0.01 && scroll_fade_alpha_at(100, none) > 0.99, "no chat fade")
	blur := user_fold_fade(Scroll_Fade{50, 700, 32, 255 * 256}, 400)
	testing.expect(t, scroll_fade_alpha_at(400, blur) < 0.01, "over the composer blur")
}

// The daemon sends the chat again many times while an agent works: an opened message stays open,
// and one whose text was edited starts short.
@(test)
test_user_fold_stays_open_across_states :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	c: Daemon_Client
	defer store_state_destroy(&c.state)
	send :: proc(c: ^Daemon_Client, first: string) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"version":1,"groups":[{"name":"w","path":"/w"}],"threads":[{"id":"t","group_idx":0,"title":"T","model_id":"claude-opus-5-5","messages":[{"from_user":true,"text":`)
		json_write_str(&b, first)
		strings.write_string(&b, `},{"from_user":true,"text":"second"}]}]}`)
		v, _ := json.parse(transmute([]u8)strings.to_string(b), allocator = context.temp_allocator)
		client_state_replace(c, v.(json.Object))
	}
	send(&c, "first")
	if !testing.expect(t, len(c.state.threads) == 1 && len(c.state.threads[0].messages) == 2, "state taken") do return
	c.state.threads[0].messages[0].user_open = true
	send(&c, "first")
	testing.expect(t, c.state.threads[0].messages[0].user_open && !c.state.threads[0].messages[1].user_open, "still open")
	send(&c, "first, edited")
	testing.expect(t, !c.state.threads[0].messages[0].user_open, "another text starts short")
}
