#+build darwin, linux
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// ⌘C on a selection in the chat takes all of it: at the end of a long reply, taller than the view, and
// after it was scrolled away. Whole frames of the app, with a clipboard of their own.

@(private = "file")
CMD :: MOD_CMD

// The first run on screen with `word` in it.
@(private = "file")
cc_find :: proc(t: ^testing.T, word: string) -> Rect {
	wi := &g_app.words_wi
	for r in wi.runs[:wi.run_count] {
		if r.r.y > wi.clip_vp.y && r.r.y + r.r.h < wi.clip_vp.y + wi.clip_vp.h && strings.contains(r.text, word) do return r.r
	}
	testing.expectf(t, false, "%q is on screen", word)
	return {}
}

@(private = "file")
cc_copied :: proc(t: ^testing.T, what, starts, ends: string) -> string {
	OLD :: "what was copied before"
	old := OLD
	diri_os_clipboard_set(raw_data(old), i32(len(old)))
	sc_frame(Event{kind = .Key_Down, key = .C, mods = CMD})
	buf := make([]u8, 1 << 17, context.temp_allocator)
	n := int(diri_os_clipboard_get(raw_data(buf), i32(len(buf))))
	got := strings.trim_space(string(buf[:max(0, n)]))
	testing.expectf(t, strings.has_prefix(got, starts) && strings.has_suffix(got, ends), "%s: %d bytes copied, %q … %q", what, len(got), got[:min(60, len(got))], got[max(0, len(got) - 60):])
	return got
}

@(private = "file")
cc_scroll :: proc(to: f32) {
	sc := chat_active_scroll(&g_app)
	g_app.chat_follow.mode = Chat_Read{}
	sc.offset = clamp(to, 0, max(0, sc.content_h - g_app.words_wi.clip_vp.h))
	sc_settle(10)
}

@(private = "file")
cc_drag :: proc(x0, y0, x1, y1: f32, hold := 0) {
	sc_frame(Event{kind = .Mouse_Move, x = x0, y = y0})
	sc_frame(Event{kind = .Mouse_Down, x = x0, y = y0, key = Key_Code(1)})
	for i in 1 ..= 8 do sc_frame(Event{kind = .Mouse_Move, x = x0 + (x1 - x0) * f32(i) / 8, y = y0 + (y1 - y0) * f32(i) / 8})
	sc_settle(hold)
	sc_frame(Event{kind = .Mouse_Up, x = x1, y = y1})
	sc_settle(3)
}

@(private = "file")
cc_open :: proc(t: ^testing.T, home: string, words: int) -> bool {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"sidebar_width":260.0}},"groups":[{{"name":"p","path":"%s/p"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Long","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"text":"Explain it"}},{{"text":"Opening words.\\n\\n`, home, home, diri_now_unix())
	for i in 0 ..< words / 10 do fmt.sbprintf(&b, `s%d two three four five six seven eight nine ten.%s`, i, i % 5 == 4 ? `\n\n` : " ")
	strings.write_string(&b, `Final alpha beta gamma."}]}]}`)
	return sc_load(t, home, strings.to_string(b), "s-a")
}

@(private = "file")
cc_shift_click :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1), mods = MOD_SHIFT})
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y + 1, mods = MOD_SHIFT}) // a hand is never quite still
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y + 1, mods = MOD_SHIFT})
	sc_settle(3)
}

@(private = "file")
cc_click :: proc(x, y: f32, clicks := 1) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	for i in 1 ..= clicks {
		sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(i)})
		sc_frame(Event{kind = .Mouse_Up, x = x, y = y, key = Key_Code(i)})
	}
	sc_settle(3)
}

// Questions and replies with a list, a table and code between the first words and the last.
@(private = "file")
cc_open_mixed :: proc(t: ^testing.T, home: string) -> bool {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"sidebar_width":260.0}},"groups":[{{"name":"p","path":"%s/p"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Mixed","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"text":"Explain it"}},{{"text":"Opening words."}}`, home, home, diri_now_unix())
	for i in 0 ..< 12 do fmt.sbprintf(&b, `,{{"from_user":true,"text":"Question %d, and why is that?"}},{{"text":"Reply %d has a few plain words in it, enough of them to wrap onto a second line of the column at least once.\n\n- first %d\n- second\n\n| a | b |\n|---|---|\n| r%d | x |\n| s%d | y |\n\n` + "```" + `\nlet v = %d\n\nreturn v\n` + "```" + `\n\nEnd of %d."}}`, i, i, i, i, i, i, i)
	strings.write_string(&b, `,{"from_user":true,"text":"And last?"},{"text":"Final alpha beta gamma."}]}]}`)
	return sc_load(t, home, strings.to_string(b), "s-a")
}

@(test)
test_chat_shift_click_reaches :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/chat-shift-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	diri_os_wake_owner_only(true)
	diri_os_clipboard_use_private(true)
	defer {
		g_app.words_sel = {}
		words_keep_sync(&g_app)
		diri_os_clipboard_use_private(false)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.agent_count, g_app.active_agent = 0, -1
	}

	// On one line, whatever height each press is at.
	if !cc_open(t, home, 6000) do return
	cc_scroll(1e9)
	al, be, ga := cc_find(t, "alpha"), cc_find(t, "beta"), cc_find(t, "gamma")
	cc_drag(be.x + 0.5, be.y + 3, be.x + be.w, be.y + 3)
	cc_shift_click(ga.x + ga.w + 2, ga.y + ga.h - 3)
	_ = cc_copied(t, "on to the right", "beta gamma", "gamma.")
	cc_shift_click(be.x + be.w - 1, be.y + 12)
	_ = cc_copied(t, "and back in", "beta", "beta")
	cc_shift_click(al.x + 0.5, al.y + al.h - 3)
	_ = cc_copied(t, "past the other end the word stays", "alpha beta", "beta")

	// A word, then a click far away. What is between was never on screen in between.
	all_there :: proc(t: ^testing.T, what, got: string) {
		at := 0
		for i in 0 ..< 600 {
			w := fmt.tprintf("s%d ", i)
			k := strings.index(got[at:], w)
			if !testing.expectf(t, k >= 0 && strings.count(got, w) == 1, "%s: %q is in it once, in order", what, w) do break
			at += k
		}
		testing.expect_value(t, strings.count(got, "ten."), 600)
	}
	sc_key(.Escape)
	cc_scroll(0)
	op := cc_find(t, "Opening")
	cc_click(op.x + 10, op.y + 8, 2)
	_ = cc_copied(t, "a double-clicked word", "Opening", "Opening")
	cc_scroll(1e9)
	ga = cc_find(t, "gamma")
	cc_shift_click(ga.x + ga.w + 2, ga.y + 8)
	all_there(t, "down", cc_copied(t, "down to the end", "Opening words.", "gamma."))
	cc_scroll(4000)
	cc_scroll(0)
	all_there(t, "scrolled", cc_copied(t, "scrolled about since", "Opening words.", "gamma."))

	sc_key(.Escape)
	cc_scroll(1e9)
	ga = cc_find(t, "gamma")
	cc_click(ga.x + 10, ga.y + 8, 2)
	cc_scroll(0)
	op = cc_find(t, "Opening")
	cc_shift_click(op.x + 0.5, op.y + 8)
	all_there(t, "up", cc_copied(t, "up to the start", "Opening words.", "gamma"))

	// Over questions, lists, tables and code: the same words as when it is dragged over.
	if !cc_open_mixed(t, home) do return
	cc_scroll(0)
	op = cc_find(t, "Opening")
	vp := g_app.words_wi.clip_vp
	cc_drag(op.x + 0.5, op.y + 8, vp.x + vp.w - 60, vp.y + vp.h - 3, hold = 900)
	dragged := strings.clone(cc_copied(t, "dragged", "Opening words.", "gamma."))
	defer delete(dragged)
	testing.expect(t, strings.contains(dragged, "Question 7") && strings.contains(dragged, "return v"), "over all of it")
	sc_key(.Escape)
	cc_scroll(0)
	op = cc_find(t, "Opening")
	cc_click(op.x + 10, op.y + 8, 2)
	cc_scroll(1e9)
	ga = cc_find(t, "gamma")
	cc_shift_click(ga.x + ga.w + 20, ga.y + 8)
	testing.expect_value(t, cc_copied(t, "clicked", "Opening words.", "gamma."), dragged)

	// A plain click, which opens the chat there for the composer, is where a selection starts too.
	sc_key(.Escape)
	cc_scroll(0)
	op = cc_find(t, "Opening")
	cc_click(op.x + 0.5, op.y + 8)
	sc_settle(30)
	cc_scroll(1e9)
	ga = cc_find(t, "gamma")
	cc_shift_click(ga.x + ga.w + 20, ga.y + 8)
	testing.expect_value(t, cc_copied(t, "after a click", "Opening words.", "gamma."), dragged)

	// Without ⇧ it starts anew.
	al, be = cc_find(t, "alpha"), cc_find(t, "beta")
	cc_drag(al.x + 0.5, al.y + 8, be.x + be.w, be.y + 8)
	_ = cc_copied(t, "a new one", "alpha beta", "beta")
}

@(test)
test_chat_copy_takes_all_that_is_selected :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/chat-copy-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	diri_os_wake_owner_only(true)
	diri_os_clipboard_use_private(true)
	defer {
		g_app.words_sel = {}
		words_keep_sync(&g_app)
		diri_os_clipboard_use_private(false)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.agent_count, g_app.active_agent = 0, -1
	}

	for words in ([?]int{500, 2500, 6000}) {
		if !cc_open(t, home, words) do return
		cc_scroll(1e9)
		a, b := cc_find(t, "alpha"), cc_find(t, "gamma")
		cc_drag(a.x + 0.5, a.y + 8, b.x + b.w + 2, b.y + 8)
		_ = cc_copied(t, fmt.tprintf("the end of %d words", words), "alpha beta", "gamma.")
		cc_scroll(0)
		_ = cc_copied(t, fmt.tprintf("the end of %d words, scrolled away", words), "alpha beta", "gamma.")
	}

	// Held at the bottom edge, the chat scrolls on and the selection grows past the view.
	if !cc_open(t, home, 2500) do return
	cc_scroll(0)
	a := cc_find(t, "Opening")
	vp := g_app.words_wi.clip_vp
	cc_drag(a.x + 0.5, a.y + 8, vp.x + vp.w - 60, vp.y + vp.h - 3, hold = 900)
	testing.expect(t, chat_active_scroll(&g_app).offset > vp.h * 2, "far past the first view")
	got := cc_copied(t, "a tall selection", "Opening words.", "gamma.")
	at := 0
	for i in 0 ..< 250 {
		w := fmt.tprintf("s%d ", i)
		k := strings.index(got[at:], w)
		if !testing.expectf(t, k >= 0 && strings.count(got, w) == 1, "%q is in it once, in order", w) do break
		at += k
	}
	testing.expect_value(t, strings.count(got, "ten."), 250)

	// Letting go of it leaves nothing to copy.
	sc_key(.Escape)
	_ = cc_copied(t, "no selection", "what was copied before", "what was copied before")
}
