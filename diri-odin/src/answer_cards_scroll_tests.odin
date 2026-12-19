package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Long answers on the question card (ask_ui.odin): rows as tall as their text, a card that leaves the
// chat in view, and the options scrolling inside it. DIRI_CARDS_PNG=<dir> also writes the frames.

@(private = "file")
LO_REPORTED :: `{"question":"How should the header load ui-sdk on every page type?","header":"Header","multiSelect":false,"options":[{"label":"Load on first use (Recommended)","description":"The header loads ui-sdk on the first hover, focus or tap of a menu. Pages stay around 11 KB until someone opens a menu. The header agent has to make sure that first click isn't lost, and the menu shows no empty flash."},{"label":"Load everywhere","description":"Simplest code, but about 80 KB more JS on every page, including the home page."},{"label":"Header keeps its own scripts","description":"Header menus, language picker and mobile sheet stay as they are. ui-sdk is used only in shop, forms, account and consent. Less unified, zero added weight on content pages."}]}`

@(private = "file")
lo_w, lo_h: f32

@(private = "file")
lo_frame :: proc(events: ..Event) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), lo_w, lo_h, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
}

@(private = "file")
lo_settle :: proc(n := 30) {for _ in 0 ..< n do lo_frame()}

@(private = "file")
lo_key :: proc(k: Key_Code) {
	lo_frame(Event{kind = .Key_Down, key = k})
	lo_settle(3)
}

@(private = "file")
lo_shot :: proc(name, theme: string) {
	if len(g_sc.png) == 0 do return
	lo_settle()
	bg := g_sc.bg
	bg[3] = 1
	cp := strings.clone_to_cstring(fmt.tprintf("%s/%s-%s.png", g_sc.png, name, theme), context.temp_allocator)
	_ = diri_os_headless_render_png(cp, g_sc.qc, lo_w, lo_h, &bg[0])
}

// `n` options, each with `words` words of description.
@(private = "file")
lo_question :: proc(n, words: int, multi := false) -> string {
	VOCAB := [?]string{"The", "header", "loads", "the", "menu", "on", "first", "hover", "and", "keeps", "every", "page", "small", "until", "someone", "opens", "it"}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"question":"Which loading plan should the header use?","header":"Header","multiSelect":%v,"options":[`, multi)
	for i in 0 ..< n {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"label":"Plan %d","description":"`, i + 1)
		for w in 0 ..< words {
			if w > 0 do strings.write_byte(&b, ' ')
			strings.write_string(&b, VOCAB[w % len(VOCAB)])
		}
		strings.write_string(&b, `."}`)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

@(private = "file")
lo_stills :: proc(peer: i32, home, theme: string) {
	lo_w, lo_h = 1100, 760
	ac_push(peer, home, fmt.tprintf("s1-%s", theme), LO_REPORTED, "")
	lo_shot("30-reported", theme)
	lo_key(.Down)
	lo_shot("31-reported-selected", theme)
	ac_push(peer, home, fmt.tprintf("s2-%s", theme), lo_question(8, 45), "")
	lo_shot("32-many-top", theme)
	for _ in 0 ..< 5 do lo_key(.Down)
	lo_shot("33-many-scrolled", theme)
	lo_w, lo_h = 560, 620
	ac_push(peer, home, fmt.tprintf("s3-%s", theme), LO_REPORTED, "")
	lo_shot("34-narrow", theme)
}

@(test)
test_answer_cards_long_options :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/answer-cards-long-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/mail", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_CARDS_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	peer: i32 = -1
	defer {
		ac_disconnect(&g_app.client, peer)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.dark_mode = true
		field_clear(&g_app.composer_field)
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	peer = ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0, "socketpair") do return
	lo_w, lo_h = 1100, 760
	ac_push(peer, home, "", "", "")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	lo_settle()
	if !testing.expect_value(t, app_active_thread_id(&g_app), "s-a") do return
	_ = ac_drain(peer)

	lo_stills(peer, home, "dark")
	g_app.dark_mode = false
	lo_stills(peer, home, "light")
	g_app.dark_mode = true
	lo_w, lo_h = 1100, 760
	lo_keys(t, peer, home)
	lo_pointer(t, peer, home)
	lo_one_long_option(t, peer, home)
	lo_pick_keeps_place(t, peer, home)
	lo_no_room(t, peer, home)
}

// The highlighted row, whole, inside the options' window.
@(private = "file")
lo_highlight_in_view :: proc() -> bool {
	h := &g_ask_ui.hit
	r := h.opt_r[g_ask_ui.anim.highlight]
	return r.y >= h.list_r.y - 0.5 && r.y + r.h <= h.list_r.y + h.list_r.h + 0.5
}

@(private = "file")
lo_wheel :: proc(dy: f32) -> Event {
	l := g_ask_ui.hit.list_r
	return Event{kind = .Scroll, x = l.x + 60, y = l.y + l.h * 0.5, dy = dy}
}

@(private = "file")
lo_click :: proc(x, y: f32) {
	lo_frame(Event{kind = .Mouse_Move, x = x, y = y})
	lo_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	lo_frame(Event{kind = .Mouse_Up, x = x, y = y})
	lo_settle(3)
}

@(private = "file")
lo_keys :: proc(t: ^testing.T, peer: i32, home: string) {
	u := &g_ask_ui
	// Everything fits: nothing scrolls, and the wheel is the chat's.
	ac_push(peer, home, "k-0", LO_REPORTED, "")
	testing.expect_value(t, u.hit.list_r.h, u.anim.scroll.content_h)
	testing.expect(t, !ask_ui_wheel(u.hit.list_r.x + 60, u.hit.list_r.y + 10, -50, 0))

	// Too many: the card stops at its share, and Down keeps the highlighted row in view, round to the top.
	ac_push(peer, home, "k-1", lo_question(8, 45), "")
	testing.expect(t, u.room > 0 && u.hit.card_r.h <= u.room * ASK_UI_MAX_SHARE + 0.5)
	testing.expect(t, u.anim.scroll.content_h > u.hit.list_r.h + 100)
	lo_frame(Event{kind = .Mouse_Move, x = u.hit.list_r.x + 60, y = u.hit.list_r.y + 100}) // a resting pointer changes nothing
	for i in 0 ..< 9 {
		lo_key(.Down)
		testing.expect_value(t, u.anim.highlight, i % 8)
		testing.expect(t, lo_highlight_in_view(), fmt.tprintf("Down %d", i))
	}
	for i in 0 ..< 3 {
		lo_key(.Up)
		testing.expect_value(t, u.anim.highlight, 7 - i)
		testing.expect(t, lo_highlight_in_view(), fmt.tprintf("Up %d", i))
	}
	testing.expect_value(t, ac_answers(peer), "")
	lo_key(.Enter)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"k-1","answers":["Plan 6"]}`)

	// A digit ticks an option that is out of view, and brings it in.
	ac_push(peer, home, "k-2", lo_question(8, 45, multi = true), "")
	testing.expect_value(t, u.anim.scroll.offset, 0)
	testing.expect(t, u.hit.submit_r.y >= u.hit.list_r.y + u.hit.list_r.h)
	ac_type("8")
	testing.expect_value(t, u.selected[0], u32(1 << 7))
	testing.expect(t, lo_highlight_in_view())
	lo_key(.Escape)
	_ = ac_answers(peer)
}

@(private = "file")
lo_pointer :: proc(t: ^testing.T, peer: i32, home: string) {
	u := &g_ask_ui
	ac_push(peer, home, "p-1", lo_question(8, 45, multi = true), "")
	lo_key(.Down)
	lo_frame(lo_wheel(-200))
	lo_settle(3)
	testing.expect_value(t, u.anim.scroll.offset, 200)
	testing.expect_value(t, u.anim.highlight, -1) // Enter cannot pick a row that was scrolled away
	// A click picks the row drawn there, not the one that was there before.
	l := u.hit.list_r
	r := u.hit.opt_r[3]
	testing.expect(t, r.y > l.y && r.y < l.y + l.h)
	lo_click(r.x + 60, r.y + 12)
	testing.expect_value(t, u.selected[0], u32(1 << 3))
	testing.expect_value(t, u.anim.scroll.offset, 200) // a click never moves the rows
	// Scrolled and clicked within one frame.
	lo_frame(lo_wheel(-100), Event{kind = .Mouse_Down, x = r.x + 60, y = r.y + 12, key = Key_Code(1)}, Event{kind = .Mouse_Up, x = r.x + 60, y = r.y + 12})
	lo_settle(3)
	testing.expect_value(t, u.selected[0], u32(1 << 3 | 1 << 4))
	// Rows scrolled out from under the list cannot be clicked: the title above it, the gap below it.
	was := u.selected[0]
	lo_click(l.x + 60, l.y - 6)
	lo_click(l.x + 60, l.y + l.h + 4)
	testing.expect_value(t, u.selected[0], was)
	// To the end: the last row is whole.
	lo_frame(lo_wheel(-5000))
	lo_settle(3)
	last := u.hit.opt_r[7]
	testing.expect(t, abs(last.y + last.h - l.y - l.h) < 0.5)
	lo_key(.Escape)
	_ = ac_answers(peer)
}

// A single option taller than the list: Down reads through it to its last line, then starts over.
@(private = "file")
lo_one_long_option :: proc(t: ^testing.T, peer: i32, home: string) {
	u := &g_ask_ui
	bottom :: proc() -> f32 { // of the option, below the bottom of the list
		h := &g_ask_ui.hit
		return h.opt_r[0].y + h.opt_r[0].h - h.list_r.y - h.list_r.h
	}
	ac_push(peer, home, "l-1", lo_question(1, 900), "")
	if !testing.expect(t, u.hit.opt_r[0].h > 38 + 32 * 16, "more lines than draw_text_wrapped's 32") do return
	lo_key(.Down)
	testing.expect_value(t, u.anim.scroll.offset, 0)
	presses := 0
	for bottom() > 1 && presses < 20 {
		was := u.anim.scroll.offset
		lo_key(.Down)
		presses += 1
		testing.expect(t, u.anim.scroll.offset > was && u.anim.scroll.offset - was < u.hit.list_r.h, "no line is skipped")
	}
	testing.expect(t, presses > 1 && presses < 20)
	lo_key(.Down)
	testing.expect_value(t, u.anim.scroll.offset, 0)
	lo_key(.Up) // into it from below: its end
	testing.expect(t, abs(bottom()) < 1)
	lo_key(.Enter)
	testing.expect_value(t, ac_answers(peer), `{"op":"ask_answer","thread_id":"s-a","id":"l-1","answers":["Plan 1"]}`)
}

// Space or its digit ticks the option being read without going back to its first line.
@(private = "file")
lo_pick_keeps_place :: proc(t: ^testing.T, peer: i32, home: string) {
	u := &g_ask_ui
	for key, i in ([]string{" ", "1"}) {
		ac_push(peer, home, fmt.tprintf("r-%d", i), lo_question(2, 550, multi = true), "")
		if !testing.expect(t, u.hit.opt_r[0].h > u.hit.list_r.h, "taller than the list") do return
		for _ in 0 ..< 3 do lo_key(.Down)
		was := u.anim.scroll.offset
		testing.expect(t, was > 0)
		ac_type(key)
		testing.expect_value(t, u.selected[0], u32(1))
		testing.expect_value(t, u.anim.scroll.offset, was)
		lo_key(.Escape)
		_ = ac_answers(peer)
	}
}

// No room at all above the composer is still a limit: the card keeps to its smallest list.
@(private = "file")
lo_no_room :: proc(t: ^testing.T, peer: i32, home: string) {
	u := &g_ask_ui
	lo_w, lo_h = 1100, 140
	ac_push(peer, home, "n-1", lo_question(8, 45), "")
	lo_settle(3)
	testing.expect(t, u.hit.card_r.h > 0)
	testing.expect(t, abs(u.hit.list_r.h - FF_ASK_LIST_MIN_H) < 0.5)
	lo_key(.Escape)
	_ = ac_answers(peer)
}
