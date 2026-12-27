#+build darwin, linux
package diri

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"

// The composer's box in the chat and the messages waiting under it, through whole frames of the app.

@(private = "file")
CG_REPLY :: `Two sign-ins refresh the same token at once. The second one sends a token the server has already retired, so the person is signed out.\n\nThere are three ways to fix it.\n\n1. One refresh at a time. The others wait for it and share its answer.\n2. Let the server accept a retired token for ten seconds.\n3. Try again once when a refresh is refused.\n\nI would take the first. This is the change.\n\n` + "```ts" + `\nasync function token() {\n  pending ??= refresh(stored)\n  const t = await pending\n  pending = null\n  return t\n}\n` + "```" + `\n\nI have not touched signing out.`

@(private = "file")
CG_LONG :: "Once the token fix is in, look at every other place that reads the stored session directly instead of going through the helper, and make a list of them with the file and the line before you change any."

@(private = "file")
cg_push :: proc(peer: i32, home: string, queued: []string, running := true, reply := CG_REPLY, extra := "", ask := "") {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"ev":"state","state":{{"groups":[{{"name":"web","path":"%s/web"}}],"threads":[{{"id":"g-a","group_idx":0,"title":"Fix the login race","cwd":"%s/web","model_id":"claude-opus-5-5","last_provider":"claude","running":%v,"updated_at":%d,"messages":[{{"from_user":true,"text":"The login test fails about one run in ten. Can you find out why?"}},{{"text":"%s"}}%s`, home, home, running, diri_now_unix(), reply, extra)
	if running do strings.write_string(&b, `,{"from_user":true,"text":"Take the first one and run the test 200 times"},{"text":""}`)
	strings.write_string(&b, `],"queued":[`)
	for q, i in queued {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"q-%d","prompt":"%s","model_id":"claude-opus-5-5"}}`, i + 1, q)
	}
	strings.write_string(&b, `]`)
	if len(ask) > 0 do fmt.sbprintf(&b, `,"pending_ask":{{"id":"ask-1","provider":"claude","tool_use_id":"tu","msg_idx":1,"questions":[%s]}}`, ask)
	strings.write_string(&b, "}]}}\n")
	s := strings.to_string(b)
	for at := 0; at < len(s); {
		n := posix.write(posix.FD(peer), raw_data(s[at:]), uint(len(s[at:])))
		if n <= 0 do break
		at += int(n)
	}
	sc_settle(6)
}

@(private = "file")
cg_begin :: proc(t: ^testing.T, name: string, saved: ^string, home: ^string) -> (peer: i32) {
	saved^ = test_home_save()
	home^ = fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, name, os.get_pid())
	wl_remove_tree(home^)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home^))
	_ = os.make_directory_all(fmt.tprintf("%s/web", home^))
	png, has := os.lookup_env("DIRI_GO_PNG", context.allocator)
	g_sc.png = has ? png : ""
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home^)
	app_init()
	g_app.ui_view.path = ""
	g_app.onboarding.active = false
	g_app.client.has_state = true
	peer = ac_connect(&g_app.client)
	testing.expect(t, peer >= 0, "socketpair")
	return
}

@(private = "file")
cg_end :: proc(saved: ^string, home: string, peer: i32) {
	g_cgo_motion, g_queue_motion = false, false
	cgo_go(&g_app, {})
	field_clear(&g_app.composer_field)
	thread_drafts_destroy(&g_app)
	ac_disconnect(&g_app.client, peer)
	diri_os_wake_owner_only(false)
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.agent_count, g_app.active_agent = 0, -1
	_ = cgo_frame(&g_app, nil, false, 0, 0, 0)
	test_home_restore(saved^)
	wl_remove_tree(home)
	delete(home)
}

@(private = "file")
cg_open :: proc() {
	sync_app_from_daemon(&g_app)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "g-a"))
	sc_settle(8)
}

@(private = "file")
cg_unit :: proc(words: string) -> (u: Cgo_Unit, ok: bool) {
	for &v in cgo_all_units(&g_app) {
		p := cgo_unit_place(&g_app, &v)
		if strings.contains(cgo_src(&p), words) do return v, true
	}
	return
}

@(private = "file")
cg_click :: proc(x, y: f32, mods: u32 = 0) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y, mods = mods})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1), mods = mods})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y, mods = mods})
	sc_settle(4)
}

@(private = "file")
cg_click_unit :: proc(t: ^testing.T, words: string) -> bool {
	u, ok := cg_unit(words)
	testing.expectf(t, ok, "%q is on screen", words)
	if ok do cg_click(g_app.words_wi.runs[u.run0].r.x + 24, (u.y0 + min(u.y1, u.y0 + 18)) * 0.5)
	return ok
}

@(private = "file")
cg_live :: proc() -> ^Store_Thread {return app_active_store_thread(&g_app)}

@(test)
test_composer_goes_to_a_line :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-go", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	cg_push(peer, home, nil, running = false)
	cg_open()
	CMD :: MOD_CMD when ODIN_OS == .Darwin else MOD_CTRL

	us := cgo_all_units(&g_app)
	for &u in us {
		p := cgo_unit_place(&g_app, &u)
		if len(g_sc.png) > 0 do fmt.eprintfln("unit %d.%d y %.1f-%.1f code=%v %q", u.mi, u.id, u.y0, u.y1, u.code, cgo_src(&p))
	}
	testing.expectf(t, len(us) == 8, "paragraphs, list items and the block of code are places of their own (%d)", len(us))

	// Opening: the clicked line stays, the text under it makes room, the box is there.
	ac_type("also bump the version")
	u, _ := cg_unit("There are three ways")
	next, _ := cg_unit("One refresh at a time")
	if !cg_click_unit(t, "There are three ways") do return
	testing.expect(t, cgo_away(&g_app), "the box left")
	u2, _ := cg_unit("There are three ways")
	next2, _ := cg_unit("One refresh at a time")
	testing.expectf(t, abs(u2.y0 - u.y0) < 0.6, "the clicked line doesn't move (%.1f -> %.1f)", u.y0, u2.y0)
	testing.expectf(t, next2.y0 > next.y0 + 45, "room opened (%.1f -> %.1f)", next.y0, next2.y0)
	b := cgo_box_r({})
	testing.expect(t, b.y >= u2.y1 && b.y + b.h <= next2.y0, "the box sits in it")
	testing.expect_value(t, ac_composer(), "")
	ac_type("which one is safest?")
	testing.expect_value(t, ac_composer(), "which one is safest?")
	sc_shot("go-open")

	// Somewhere else: the words stay behind as a note, and come back with the box.
	if !cg_click_unit(t, "const t = await pending") do return
	testing.expect(t, cgo_has_notes())
	testing.expect_value(t, ac_composer(), "")
	testing.expect(t, cgo_place().code)
	ac_type("what if this throws?")
	sc_shot("go-note")
	r := cgo_box_r({})
	u2, _ = cg_unit("There are three ways")
	cg_click(r.x + 60, u2.y1 + 30) // the note under it
	testing.expect_value(t, ac_composer(), "which one is safest?")

	// The empty space around the text puts it back home, with what was held there.
	r = cgo_box_r({})
	cg_click(r.x - 30, r.y)
	testing.expect(t, !cgo_away(&g_app), "home again")
	testing.expect_value(t, ac_composer(), "also bump the version")
	testing.expect(t, cgo_has_notes())
	sc_shot("go-home-notes")

	// One message with every part under the words it is about.
	_ = ac_drain(peer)
	sc_key(.Enter)
	w := ac_drain(peer)
	testing.expectf(t, strings.count(w, `"op":"send"`) == 1, "one send: %q", w)
	testing.expectf(t, strings.contains(w, `> There are three ways to fix it.\n\nwhich one is safest?\n\n> ` + "```" + `ts\n> async function token() {\n>   pending ??= refresh(stored)\n>   const t = await pending\n>   pending = null\n>   return t\n> }\n> ` + "```" + `\n\nwhat if this throws?\n\nalso bump the version`), "every part, in order: %q", w)
	testing.expect(t, !cgo_has_notes() && !cgo_away(&g_app))
	testing.expect_value(t, ac_composer(), "")
	sc_settle(4)

	// Keys: up walks it, down past the last goes home, Escape goes home.
	sc_key(.Up)
	testing.expect(t, cgo_away(&g_app), "up from the empty box")
	first := cgo_place()
	sc_key(.Up)
	second := cgo_place()
	testing.expect(t, second.unit != first.unit || second.mi != first.mi)
	sc_key(.Down)
	back := cgo_place()
	testing.expect(t, back.unit == first.unit && back.mi == first.mi)
	sc_key(.Escape)
	testing.expect(t, !cgo_away(&g_app))
	ac_type("x")
	sc_key(.Up)
	testing.expect(t, !cgo_away(&g_app), "words in the box: the arrows are the text's")
	field_clear(&g_app.composer_field)

	// A double click picks the word; a drag selects.
	u, _ = cg_unit("I would take the first")
	x, y := g_app.words_wi.runs[u.run0].r.x + 30, (u.y0 + u.y1) * 0.5
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(2)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(3)
	_, _, _, _, sel := words_selection_bounds(&g_app.words_sel)
	testing.expect(t, sel && !cgo_away(&g_app), "a double click is a selection")
	cg_click(x, y)
	testing.expect(t, !cgo_away(&g_app), "a click with words selected only lets go of them")
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Move, x = x + 80, y = y})
	sc_frame(Event{kind = .Mouse_Up, x = x + 80, y = y})
	sc_settle(3)
	testing.expect(t, !cgo_away(&g_app), "a drag is a selection")
	g_app.words_sel = {}

	// The empty box in the hand: the line it is held at opens; it lands there.
	d := g_composer_footer.text_r
	u, _ = cg_unit("Try again once")
	sc_frame(Event{kind = .Mouse_Down, x = d.x + 200, y = d.y + 10, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Move, x = d.x + 200, y = d.y - 60})
	sc_frame(Event{kind = .Mouse_Move, x = d.x + 200, y = u.y1 + 22})
	sc_settle(2)
	testing.expect(t, cgo_dragging() && cgo_away(&g_app))
	sc_shot("go-held")
	sc_frame(Event{kind = .Mouse_Up, x = d.x + 200, y = u.y1 + 22})
	sc_settle(3)
	here := cgo_place()
	testing.expectf(t, strings.contains(cgo_src(&here), "Try again once"), "landed under %q", cgo_src(&here))

	// A note survives leaving the chat.
	ac_type("no, this hides it")
	start_new_chat_home(&g_app)
	sc_settle(3)
	testing.expect(t, !cgo_away(&g_app))
	cg_open()
	testing.expect(t, cgo_has_notes(), "the note is still there")
	sc_shot("go-back")
}

// Notes with quotes and files of their own go out as one message with one numbering, also when it waits.
@(test)
test_notes_with_quotes_share_one_numbering :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-go-quotes", &saved, &home)
	defer cg_end(&saved, home, peer)
	defer composer_clear_attachments(&g_app)
	if peer < 0 do return
	cg_push(peer, home, nil, running = false)
	cg_open()
	img, doc := fmt.aprintf("%s/web/a.png", home), fmt.aprintf("%s/web/b.md", home) // frames free the temporary ones
	defer {delete(img); delete(doc)}
	for p in ([2]string{img, doc}) do testing.expect(t, os.write_entire_file(p, []u8{1, 2, 3}) == nil)

	// Home: a reply alone, which has no number of its own.
	testing.expect(t, composer_quote_add("Last point.", "Opus", true))
	ac_type("also this")
	if !cg_click_unit(t, "There are three ways") do return
	testing.expect_value(t, g_cq.n, 0)
	ac_type("see ")
	testing.expect(t, composer_add_attachment(&g_app, img))
	ac_type(" and ")
	testing.expect(t, composer_quote_add("First point.", "Opus", true))
	ac_type("which?")
	if !cg_click_unit(t, "const t = await pending") do return
	testing.expect(t, composer_quote_add("Ask @codex [Image 1].", "Opus", true))
	ac_type("or ")
	testing.expect(t, composer_add_attachment(&g_app, doc))
	b := cgo_box_r({})
	cg_click(b.x - 30, b.y)
	testing.expect(t, !cgo_away(&g_app))
	testing.expect_value(t, g_cq.n, 1)
	sc_shot("go-quotes")
	_ = ac_drain(peer)
	sc_key(.Enter)
	w := ac_drain(peer)
	SENT :: `> There are three ways to fix it.\n\nsee [Image 1] and\n\n> [2]\n> First point.\n\nwhich?\n\n> ` + "```" + `ts\n> async function token() {\n>   pending ??= refresh(stored)\n>   const t = await pending\n>   pending = null\n>   return t\n> }\n> ` + "```" + `\n\n> [3]\n> Ask @codex [Image 1].\n\nor [File 4]\n\n> Last point.\n\nalso this`
	testing.expectf(t, strings.count(w, `"op":"send"`) == 1 && strings.contains(w, SENT), "one numbering: %q", w)
	testing.expect_value(t, g_cq.n, 0)
	testing.expect(t, !cgo_has_notes())

	// The agent's list has the same numbers, and the bubble is as tall as what it draws.
	sent, _ := strings.replace_all(SENT, `\n`, "\n")
	defer delete(sent)
	testing.expect(t, strings.has_suffix(prompt_with_attachments(sent, {img, doc}), fmt.tprintf("[Attached files]\n1. %s\n4. %s", img, doc)))
	m := Store_Message{from_user = true, text = sent, att_refs = att_refs_for(sent, 2)}
	append(&m.attachments, img, doc)
	defer delete(m.attachments)
	disp := user_msg_display_text(&m)
	testing.expect_value(t, user_bubble_quotes(disp), u32(1 << 2 | 1 << 3))
	head, rest := uq_part(user_bubble_body(disp))
	testing.expect(t, strings.has_suffix(head, "which?") && strings.has_prefix(rest, "> ```ts"), "a numbered quote stays with the words it is in")
	plain := find_plain_user(disp)
	testing.expect(t, strings.contains(plain, "Ask @codex [Image 1].") && !strings.contains(plain, "> "), plain)
	testing.expect_value(t, strings.trim_space(uq_typed_lines(sent)), strings.trim_space(uq_typed_lines("see [Image 1] and\n\n\nwhich?\n\n\n\nor [File 4]\n\n\nalso this")))

	// In the chat, and waiting behind the agent.
	waiting := fmt.tprintf(`%s","attachments":["%s","%s"],"x":"`, SENT, img, doc)
	cg_push(peer, home, {waiting}, extra = fmt.tprintf(`,{{"from_user":true,"att_refs":3,"user_open":true,"attachments":["%s","%s"],"text":"%s"}}`, img, doc, SENT))
	for _ in 0 ..< 2 {
		sc_settle(20)
		sc_shot(g_app.dark_mode ? "quotes-joined-dark" : "quotes-joined-light")
		toggle_dark_mode(&g_app)
	}
	live := cg_live()
	if !testing.expect_value(t, len(live.queued), 1) do return
	testing.expect_value(t, live.queued[0].prompt, sent)

	// Opening the waiting one and leaving it as it was sends nothing.
	_ = ac_drain(peer)
	cgo_go(&g_app, cgo_queue_place("q-1"))
	testing.expect(t, g_cq.n > 0)
	cgo_go(&g_app, {})
	testing.expect(t, !strings.contains(ac_drain(peer), `"op":"edit_queued"`))
}

// An agent's name in quoted words doesn't send joined notes to that agent; one that was typed does.
@(test)
test_notes_go_to_an_agent_only_when_typed :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-go-mention", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	testing.expect_value(t, len(mention_extract_targets("ask @codex about it", context.temp_allocator)), 1)
	cg_push(peer, home, nil, running = false, reply = "You could ask @codex about this.")
	cg_open()
	for typed in ([2]bool{false, true}) {
		// The name is in the line the note answers, and in a quote in the note.
		if !cg_click_unit(t, "You could ask @codex") do return
		testing.expect(t, composer_quote_add("Or let @codex review it.", "Opus", true))
		ac_type(typed ? " yes, @codex can do it" : " no, do it here")
		b := cgo_box_r({})
		cg_click(b.x - 30, b.y)
		testing.expect(t, cgo_has_notes() && !cgo_away(&g_app))
		_ = ac_drain(peer)
		sc_key(.Enter)
		w := ac_drain(peer)
		testing.expectf(t, strings.contains(w, `"op":"tag_agent"`) == typed, "typed=%v: %q", typed, w)
		testing.expectf(t, strings.contains(w, `"op":"send"`) == !typed, "typed=%v: %q", typed, w)
		testing.expectf(t, strings.contains(w, `> You could ask @codex about this.\n\n> [1]\n> Or let @codex review it.\n\n`), "with every quote: %q", w)
		sc_settle(4)
	}
}

@(test)
test_waiting_messages_in_the_chat :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-queue", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	qs := []string{"Then update the changelog", "Rename the settings page", CG_LONG}
	cg_push(peer, home, qs)
	cg_open()
	CMD :: MOD_CMD when ODIN_OS == .Darwin else MOD_CTRL
	fh := &g_app.composer_followup_hit
	live := cg_live()
	if !testing.expect_value(t, fh.row_count, 3) do return
	testing.expect(t, fh.rows[0].r.y < fh.rows[1].r.y && fh.rows[1].r.y < fh.rows[2].r.y)
	testing.expect(t, fh.steer_r.w > 0 && fh.steer_idx == 0, "one word, beside the first")
	sc_shot("queue-rest")

	// It goes to the one pointed at, and back.
	r := fh.rows[1].r
	sc_frame(Event{kind = .Mouse_Move, x = r.x + 30, y = r.y + 12})
	sc_settle(2)
	testing.expect_value(t, fh.steer_idx, 1)
	_ = ac_drain(peer)
	cg_click(fh.steer_r.x + 12, fh.steer_r.y + fh.steer_r.h * 0.5)
	w := ac_drain(peer)
	testing.expectf(t, strings.contains(w, `"op":"steer_queued","thread_id":"g-a","queue_id":"q-2"`) && strings.count(w, "steer_queued") == 1, "that one: %q", w)

	// With Shift, every one.
	sc_frame(Event{kind = .Mouse_Move, x = fh.steer_r.x + 12, y = fh.steer_r.y + 12, mods = MOD_SHIFT})
	sc_frame(Event{kind = .Mouse_Move, x = fh.steer_r.x + 13, y = fh.steer_r.y + 12, mods = MOD_SHIFT})
	sc_shot("queue-all")
	cg_click(fh.steer_r.x + 12, fh.steer_r.y + 12, MOD_SHIFT)
	w = ac_drain(peer)
	testing.expectf(t, strings.count(w, "steer_queued") == 3, "all three: %q", w)
	sc_key(.Enter, CMD | MOD_SHIFT)
	testing.expect_value(t, strings.count(ac_drain(peer), "steer_queued"), 3)
	sc_key(.Enter, CMD)
	w = ac_drain(peer)
	testing.expectf(t, strings.count(w, "steer_queued") == 1 && strings.contains(w, `"q-1"`), "the next one: %q", w)
	sc_key(.Enter)
	testing.expect(t, !strings.contains(ac_drain(peer), `"op"`), "Enter with nothing typed does nothing while it works")

	// Enter waits; ⌘Enter goes now.
	ac_type("one")
	sc_key(.Enter)
	w = ac_drain(peer)
	testing.expectf(t, strings.count(w, `"op":"send"`) == 1 && !strings.contains(w, `"mode":"steer"`), "%q", w)
	ac_type("two")
	sc_key(.Enter, CMD)
	testing.expect(t, strings.contains(ac_drain(peer), `"mode":"steer"`))
	sc_settle(4)

	// Dragging the last above the first changes the order.
	live = cg_live()
	r = fh.rows[2].r
	top := fh.rows[0].r
	sc_frame(Event{kind = .Mouse_Down, x = r.x + 40, y = r.y + 12, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Move, x = r.x + 40, y = r.y - 20})
	sc_frame(Event{kind = .Mouse_Move, x = r.x + 40, y = top.y + 8})
	sc_settle(2)
	testing.expect(t, qchat_dragging())
	sc_shot("queue-drag")
	sc_frame(Event{kind = .Mouse_Up, x = r.x + 40, y = top.y + 8})
	sc_settle(3)
	testing.expect_value(t, live.queued[0].id, "q-3")
	w = ac_drain(peer)
	testing.expectf(t, strings.count(w, `"op":"reorder_queued","thread_id":"g-a","queue_id":"q-3","delta":-1`) == 2, "two steps up: %q", w)

	// Above the working line it goes now; Escape puts it back.
	for drop in ([2]bool{false, true}) {
		r = fh.rows[1].r
		sc_frame(Event{kind = .Mouse_Down, x = r.x + 40, y = r.y + 12, key = Key_Code(1)})
		sc_frame(Event{kind = .Mouse_Move, x = r.x + 40, y = r.y - 20})
		sc_frame(Event{kind = .Mouse_Move, x = r.x + 40, y = fh.rows[0].r.y - 60})
		sc_frame(Event{kind = .Mouse_Move, x = r.x + 40, y = top.y - 60})
		sc_settle(2)
		if !drop {
			sc_shot("queue-drag-steer")
			sc_key(.Escape)
		}
		sc_frame(Event{kind = .Mouse_Up, x = r.x + 40, y = top.y - 60})
		sc_settle(3)
		w = ac_drain(peer)
		testing.expectf(t, strings.contains(w, `"op":"steer_queued","thread_id":"g-a","queue_id":"q-1"`) == drop && !strings.contains(w, `"op":"stop"`), "drop=%v: %q", drop, w)
	}

	// Opening one: the box takes its place with its words; a click outside keeps the change.
	live = cg_live()
	idx := qchat_find(live, "q-2")
	r = fh.rows[idx].r
	cg_click(r.x + 30, r.y + 12)
	testing.expect(t, cgo_away(&g_app))
	testing.expect_value(t, ac_composer(), "Rename the settings page")
	ac_type(" to Preferences")
	sc_shot("queue-edit")
	b := cgo_box_r({})
	cg_click(b.x - 30, b.y - 100)
	testing.expect(t, !cgo_away(&g_app))
	testing.expect_value(t, live.queued[qchat_find(live, "q-2")].prompt, "Rename the settings page to Preferences")
	w = ac_drain(peer)
	testing.expectf(t, strings.contains(w, `"op":"edit_queued","thread_id":"g-a","queue_id":"q-2","prompt":"Rename the settings page to Preferences"`), "%q", w)

	// Escape drops the change, an emptied one left alone comes back, Enter on an emptied one removes it.
	queue_chat_edit(&g_app, live, qchat_find(live, "q-1"))
	sc_settle(3)
	ac_type(" zzz")
	sc_key(.Escape)
	testing.expect_value(t, live.queued[qchat_find(live, "q-1")].prompt, "Then update the changelog")
	queue_chat_edit(&g_app, live, qchat_find(live, "q-1"))
	sc_settle(3)
	field_clear(&g_app.composer_field)
	b = cgo_box_r({})
	cg_click(b.x - 30, b.y - 100)
	testing.expect_value(t, live.queued[qchat_find(live, "q-1")].prompt, "Then update the changelog")
	testing.expect(t, !strings.contains(ac_drain(peer), "_queued"), "nothing sent")
	queue_chat_edit(&g_app, live, qchat_find(live, "q-1"))
	sc_settle(3)
	field_clear(&g_app.composer_field)
	sc_key(.Enter)
	testing.expect(t, strings.contains(ac_drain(peer), `"op":"remove_queued","thread_id":"g-a","queue_id":"q-1"`))
	testing.expect_value(t, qchat_find(live, "q-1"), -1)

	// ⌥↑ opens the newest; again moves it; Enter keeps it waiting.
	sc_key(.Up, MOD_ALT)
	here := cgo_place()
	testing.expect_value(t, cgo_src(&here), "q-2")
	sc_key(.Up, MOD_ALT)
	testing.expect_value(t, qchat_find(live, "q-2"), 0)
	sc_key(.Enter)
	testing.expect(t, !cgo_away(&g_app))
	testing.expect(t, !strings.contains(ac_drain(peer), "steer_queued"))

	// The agent takes the one being edited: changed words come home.
	queue_chat_edit(&g_app, live, 0)
	sc_settle(3)
	ac_type("!")
	cg_push(peer, home, {})
	testing.expect(t, !cgo_away(&g_app))
	testing.expect_value(t, ac_composer(), "Rename the settings page to Preferences!")
	field_clear(&g_app.composer_field)

	// Stopped: the word says Send, and Enter in the empty box sends the first. ("two" went to the agent
	// long ago; this stand-in daemon never said so.)
	send_echoes_lift(&g_app.client)
	send_echoes_destroy(&g_app.client)
	cg_push(peer, home, qs, running = false)
	sc_shot("queue-stopped")
	_ = ac_drain(peer)
	sc_key(.Enter)
	w = ac_drain(peer)
	testing.expectf(t, strings.contains(w, `"op":"steer_queued","thread_id":"g-a","queue_id":"q-1"`) && strings.count(w, "steer_queued") == 1, "%q", w)
}

// Pointing at a waiting message shows an × that removes it. ⌘⌫ in an emptied one does too.
@(test)
test_waiting_message_remove :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-queue-remove", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	qs := []string{"Then update the changelog", "Rename the settings page", "Run the tests on Linux too", "Open a pull request", CG_LONG}
	cg_push(peer, home, qs)
	cg_open()
	fh := &g_app.composer_followup_hit
	live := cg_live()
	if !testing.expect_value(t, fh.row_count, 5) do return
	testing.expect(t, fh.x_r.w == 0, "nothing at rest")
	sc_shot("x-rest")
	_ = ac_drain(peer)

	point :: proc(x, y: f32) {
		sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
		sc_settle(20)
	}
	row :: proc(idx: int) -> (x, y: f32) {
		r := g_app.composer_followup_hit.rows[idx].r
		return r.x + 30, r.y + 12
	}

	// It stays while the pointer crosses the word to it, and is clear of the word.
	point(row(1))
	testing.expect(t, fh.x_r.w > 0 && fh.x_idx == 1)
	testing.expect(t, fh.x_r.x + fh.x_r.w <= fh.steer_r.x)
	sc_shot("x-hover")
	point(fh.steer_r.x + 12, fh.steer_r.y + 12)
	testing.expect(t, fh.x_r.w > 0 && fh.x_idx == 1 && fh.steer_idx == 1)
	point(fh.x_r.x + 18, fh.x_r.y + 19)
	testing.expect(t, fh.x_r.w > 0 && fh.x_idx == 1)
	sc_shot("x-on")
	cg_click(fh.x_r.x + 18, fh.x_r.y + 19)
	w := ac_drain(peer)
	testing.expectf(t, strings.count(w, `"op"`) == 1 && strings.contains(w, `"op":"remove_queued","thread_id":"g-a","queue_id":"q-2"`), "%q", w)
	testing.expect_value(t, len(live.queued), 4)
	testing.expect(t, !cgo_away(&g_app))
	testing.expect(t, fh.x_r.w == 0, "a second click in the same place removes nothing")
	cg_click(g_app.mouse_x, g_app.mouse_y)
	testing.expect(t, !strings.contains(ac_drain(peer), `"op"`), "nor sends one")
	testing.expect(t, !cgo_away(&g_app))
	testing.expect_value(t, len(live.queued), 4)
	sc_shot("x-removed")

	// A long one leaves room for it.
	point(row(3))
	testing.expect_value(t, fh.x_idx, 3)
	testing.expect(t, fh.x_r.x >= cgo_box_r({}).x, "inside the column")
	sc_shot("x-long")

	// With Shift on the word there is no ×; away from them there is none either.
	sc_frame(Event{kind = .Mouse_Move, x = fh.steer_r.x + 12, y = fh.steer_r.y + 12, mods = MOD_SHIFT})
	sc_frame(Event{kind = .Mouse_Move, x = fh.steer_r.x + 13, y = fh.steer_r.y + 12, mods = MOD_SHIFT})
	testing.expect(t, fh.x_r.w == 0)
	point(fh.rows[0].r.x - 300, fh.rows[0].r.y - 60)
	testing.expect(t, fh.x_r.w == 0)

	// One that goes next already has no word, but can still be removed.
	live.queued[0].steer = true
	sc_settle(2)
	point(row(0))
	testing.expect(t, fh.x_r.w > 0 && fh.x_idx == 0 && fh.steer_idx == 1)
	sc_shot("x-next")
	cg_click(fh.x_r.x + 18, fh.x_r.y + 19)
	testing.expect(t, strings.contains(ac_drain(peer), `"op":"remove_queued","thread_id":"g-a","queue_id":"q-1"`))

	// ⌘⌫ clears the words of one being edited, and with none left removes it.
	queue_chat_edit(&g_app, live, qchat_find(live, "q-3"))
	sc_settle(3)
	testing.expect_value(t, ac_composer(), "Run the tests on Linux too")
	sc_key(.Backspace, MOD_CMD)
	testing.expect(t, cgo_away(&g_app) && len(ac_composer()) == 0)
	sc_key(.Backspace)
	testing.expect(t, !strings.contains(ac_drain(peer), "remove_queued"), "⌫ alone does not")
	sc_key(.Backspace, MOD_CMD)
	testing.expect(t, strings.contains(ac_drain(peer), `"op":"remove_queued","thread_id":"g-a","queue_id":"q-3"`))
	testing.expect(t, !cgo_away(&g_app))
}

// The question stays above the composer while the box is in the chat, and a message sent from there is
// not its answer.
@(test)
test_composer_away_leaves_a_question_alone :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-ask", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	cg_push(peer, home, nil, ask = `{"question":"Should the phone app get the same fix?","header":"Phone","multiSelect":false,"options":[{"label":"Yes, in this change"},{"label":"No"}]}`)
	cg_open()
	if !cg_click_unit(t, "I have not touched") do return
	sc_shot("ask-away")
	ac_type("1 is fine")
	testing.expect_value(t, ac_composer(), "1 is fine")
	about := cgo_place()
	u, seen := cg_unit("I have not touched")
	b := cgo_box_r({})
	testing.expectf(t, seen && strings.contains(cgo_src(&about), "I have not touched") && b.y >= u.y1 && b.y < u.y1 + 20, "in a scrolled chat too: %q, %.1f under %.1f", cgo_src(&about), b.y, u.y1)
	_ = ac_drain(peer)
	sc_key(.Enter)
	w := ac_drain(peer)
	testing.expectf(t, strings.contains(w, `"op":"send"`) && strings.contains(w, "1 is fine"), "a message: %q", w)
	testing.expect(t, pending_ask_active(&cg_live().pending_ask), "the question is still open")
}

// Pictures of it on its way, dark and light, wide and narrow: DIRI_GO_PNG=<dir>.
@(test)
test_composer_go_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-frames", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	cg_push(peer, home, {"Then update the changelog"}, running = false)
	cg_open()
	g_cgo_motion, g_queue_motion = true, true
	u, ok := cg_unit("There are three ways")
	if !testing.expect(t, ok) do return
	cg_x, cg_y := g_app.words_wi.runs[u.run0].r.x + 24, (u.y0 + u.y1) * 0.5
	sc_frame(Event{kind = .Mouse_Down, x = cg_x, y = cg_y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = cg_x, y = cg_y})
	last := cgo_box_r({}).y
	testing.expectf(t, last > u.y1 + 300, "it starts from the end of the chat (%.1f)", last)
	// On its way it never jumps, and the clicked line never moves.
	for i in 0 ..< 60 {
		sc_frame()
		y := cgo_box_r({}).y
		testing.expectf(t, abs(y - last) < 110, "frame %d: %.1f -> %.1f", i, last, y)
		last = y
		v, _ := cg_unit("There are three ways")
		testing.expectf(t, abs(v.y0 - u.y0) < 1, "the line holds still (%.2f -> %.2f)", u.y0, v.y0)
		if i == 3 || i == 7 do sc_shot(fmt.tprintf("fly-%d", i))
	}
	testing.expect(t, abs(last - cgo_box_r({}).y) < 0.01)
	sc_shot("fly-done")
}

// A note keeps its place when the window gets narrower, in a chat scrolled past the words it is about, and
// in light. Every gap holds its box.
@(test)
test_composer_note_follows_a_resize :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-resize", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	dark := g_app.dark_mode
	defer g_app.dark_mode = dark
	cg_push(peer, home, {"Then update the changelog", CG_LONG}, running = false)
	cg_open()
	g_app.chat_scroll.offset = 0
	g_app.chat_follow.mode = Chat_Read{}
	sc_settle(4)
	if !cg_click_unit(t, "Two sign-ins refresh") do return
	ac_type("is this only on the phone? Say which versions have it, because the answer decides whether we ship a fix today")
	if !cg_click_unit(t, "Try again once") do return
	ac_type("no, this hides it")
	frame :: proc(w, h: f32, i: int, top := "") {
		d: bool
		ime: [4]f32
		for _ in 0 ..< 6 {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, w, h, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &d, &ime)
		}
		if len(g_sc.png) == 0 do return
		bg := g_sc.bg
		bg[3] = 1
		cp := strings.clone_to_cstring(fmt.tprintf("%s/size-%d%s.png", g_sc.png, i, top), context.temp_allocator)
		_ = diri_os_headless_render_png(cp, g_sc.qc, w, h, &bg[0])
	}
	for size, i in ([4][2]f32{{1100, 760}, {760, 620}, {640, 480}, {1100, 760}}) {
		g_app.dark_mode = i % 2 == 1
		frame(size.x, size.y, i)
		u, ok := cg_unit("Try again once")
		b := cgo_box_r({})
		testing.expectf(t, ok && b.y >= u.y1 && b.y < u.y1 + 20, "%v: the box is under its words (%.1f, %.1f)", size, u.y1, b.y)
		g_app.chat_scroll.offset = 0
		frame(size.x, size.y, i, "-top")
		n, nok := cg_unit("Two sign-ins refresh")
		next, xok := cg_unit("There are three ways")
		testing.expectf(t, nok && xok && next.y0 - n.y1 > 55, "%v: and the note under its own (%.1f, %.1f)", size, n.y1, next.y0)
	}
}

// A waiting message is outlined in dashes, the same all the way round; one that goes next is filled.
@(test)
test_waiting_messages_are_dashed :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	for r in ([?]Rect{{10, 10, 300, 38}, {10.5, 3.25, 131.4, 58}, {0, 0, 40, 28}}) {
		total := dashed_outline_len(r, 14, 1)
		last, _, _ := dashed_outline_at(r, 14, 1, 0)
		for i in 1 ..= 400 {
			p, d, _ := dashed_outline_at(r, 14, 1, total * f32(i) / 400)
			gone := math.hypot(p.x - last.x, p.y - last.y)
			testing.expectf(t, gone > total / 400 * 0.9 && gone < total / 400 * 1.01, "%v: an even step at %d (%.3f of %.3f)", r, i, gone, total / 400)
			testing.expect(t, abs(math.hypot(d.x, d.y) - 1) < 0.001)
			last = p
		}
	}
	quads: [128]Quad
	dl := Draw_List{quads = raw_data(quads[:]), cap = len(quads)}
	draw_dashed_outline(&dl, {10, 10, 211, 38}, 14, {1, 1, 1, 1})
	testing.expect(t, dl.count > 0)
	dl.count = 0
	_ = clip_push(&dl, {0, 0, 300, 0}) // no room to show anything: the corners stay in too
	empty := dl.clip
	draw_dashed_outline(&dl, {10, 10, 211, 38}, 14, {1, 1, 1, 1})
	testing.expect_value(t, dl.count, 0)
	testing.expect_value(t, dl.clip, empty)

	saved: string
	home: string
	peer := cg_begin(t, "waiting-dashed", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	dark := g_app.dark_mode
	defer g_app.dark_mode = dark
	solid :: proc(r: Rect) -> (n: int) { // borders drawn whole, right on the message
		for q in g_sc.quads[:g_sc.qc] do if q.kind == 0 && q.border_width > 0 && abs(q.x - r.x) + abs(q.y - r.y) + abs(q.w - r.w) + abs(q.h - r.h) < 0.1 do n += 1
		return
	}
	for look in ([2]string{"dark", "light"}) {
		g_app.dark_mode = look == "dark"
		cg_push(peer, home, {"Then update the changelog"})
		cg_open()
		sc_frame(Event{kind = .Mouse_Move, x = 4, y = 4})
		sc_settle(30)
		sc_shot(fmt.tprintf("waiting-one-%s", look))
		hit := &g_app.composer_followup_hit
		if !testing.expect_value(t, hit.row_count, 1) do return
		testing.expect_value(t, solid(hit.rows[0].r), 0)

		cg_push(peer, home, {"Then update the changelog", CG_LONG})
		cg_live().queued[0].steer = true
		sc_settle(30)
		sc_shot(fmt.tprintf("waiting-next-%s", look))
		if !testing.expect_value(t, hit.row_count, 2) do return
		testing.expect_value(t, solid(hit.rows[0].r), 1)
		testing.expect_value(t, solid(hit.rows[1].r), 0)

		cg_live().queued[0].steer = false
		r := hit.rows[1].r
		sc_frame(Event{kind = .Mouse_Move, x = r.x + r.w * 0.5, y = r.y + r.h * 0.5})
		sc_settle(30)
		testing.expect_value(t, hit.steer_idx, 1)
		sc_shot(fmt.tprintf("waiting-hover-%s", look))
	}
}

// A message flies to where it waits, and again into the chat when the agent takes it: alone, quoting,
// and several at once.
@(test)
test_waiting_messages_fly :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-fly", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	g_home_send_tested = true
	defer {
		home_send_end()
		g_hs = {}
		g_home_send_tested = false
	}
	QUOTE :: `> There are three ways to fix it.\n\nwhich one is safest?`
	cg_push(peer, home, {"Then update the changelog"})
	cg_open()
	SMEARS :: ODIN_OS == .Darwin // home_send.odin smears the words on their way only there
	fly :: proc(shot: string, at: int) -> (streaks, n: int) {
		for home_send_playing() && n < 70 {
			sc_frame()
			s := 0
			for q in g_sc.quads[:g_sc.qc] do if q.kind == 15 do s += 1
			streaks += s
			n += 1
			if n == at do sc_shot(shot)
		}
		return
	}
	ac_type("Rename the settings page")
	sc_key(.Enter)
	testing.expect(t, home_send_playing(), "on its way to the waiting ones")
	live := cg_live()
	append(&live.queued, Queued_Message{id = strings.clone("q-2"), prompt = strings.clone("Rename the settings page")})
	s, n := fly("hop-wait", 5)
	testing.expectf(t, (s > 0) == SMEARS && n < 40, "it flies there (%d, %d frames)", s, n)
	sc_shot("hop-waiting")

	// The agent takes both, and one that quotes, in the same moment.
	quote, _ := strings.replace_all(QUOTE, `\n`, "\n", context.temp_allocator)
	append(&live.queued, Queued_Message{id = strings.clone("q-3"), prompt = strings.clone(quote)})
	sc_settle(3)
	testing.expect(t, !home_send_playing())
	base := len(live.messages)
	for i in 0 ..< 3 {
		words := strings.clone(live.queued[0].prompt)
		queued_message_destroy(&live.queued[0])
		ordered_remove(&live.queued, 0)
		append(&live.messages, Store_Message{from_user = true, text = words})
		if i < 2 do append(&live.messages, Store_Message{text = strings.clone("Right.")})
	}
	testing.expect_value(t, len(live.messages), base + 5)
	sc_frame()
	going := 0
	if g_hs.on do going += 1
	for &m in g_hs_more do if m.on do going += 1
	testing.expect_value(t, going, 3)
	s, n = fly("hop-taken", 4)
	testing.expectf(t, (s > 0) == SMEARS && n < 40, "and into the chat (%d, %d frames)", s, n)
	sc_shot("hop-landed")
	last := 0
	for q in g_sc.quads[:g_sc.qc] do if q.kind == 15 do last += 1
	testing.expect_value(t, last, 0)
	testing.expect(t, !home_send_playing())

	// The words under a resting pointer light up; passing over them doesn't.
	g_cgo_motion = true
	g_app.chat_scroll.offset = 0
	g_app.chat_follow.mode = Chat_Read{}
	sc_settle(4)
	u, ok := cg_unit("Let the server accept")
	if !testing.expect(t, ok) do return
	x, y := g_app.words_wi.runs[u.run0].r.x + 40, (u.y0 + u.y1) * 0.5
	for i in 0 ..< 8 do sc_frame(Event{kind = .Mouse_Move, x = x + f32(i), y = y - 40 + f32(i) * 5})
	testing.expect(t, cgo_hover().opacity.value < 0.01, "passing over them lights nothing")
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_settle(30)
	h := cgo_hover()
	testing.expectf(t, h.opacity.value > 0.99 && abs(h.y.value - (u.y0 - 3)) < 0.6, "resting does (%.2f, %.1f for %.1f)", h.opacity.value, h.y.value, u.y0 - 3)
	sc_shot("hover-item")
	u, _ = cg_unit("Two sign-ins")
	sc_frame(Event{kind = .Mouse_Move, x = x, y = u.y0 + 6})
	sc_settle(30)
	sc_shot("hover-para")
}

@(private = "file")
CG_CARDS :: "The numbers first.\\n\\n| Page | Before | After |\\n|---|---|---|\\n| Home | 83 ms | 29 ms |\\n| Shop | 140 ms | 61 ms |\\n\\nThen the change.\\n\\n```ts\\nconst a = 1\\n\\nconst b = 2\\n```\\n\\nAnd where it is used.\\n\\n```ts\\nconst a = 1\\n\\nconst b = 2\\nexport { a, b }\\n```\\n\\nDone."

// A block of code or a table is one thing to point at, to open and to send, also when it is longer than
// the window and only part of it is laid out.
@(test)
test_composer_answers_a_card :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-card", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	cg_push(peer, home, nil, running = false, reply = CG_CARDS)
	cg_open()
	us := cgo_all_units(&g_app)
	testing.expect_value(t, len(us), 7)
	if len(us) != 7 do return

	// Anywhere on the card lights all of it, its Copy button none of it.
	tbl, code := us[1], us[5]
	g_cgo_motion = true
	sc_frame(Event{kind = .Mouse_Move, x = code.x + 300, y = code.y1 - 8})
	sc_settle(30)
	h := cgo_hover()
	testing.expectf(t, h.opacity.value > 0.99 && abs(h.y.value - code.y0) < 0.6 && abs(h.h.value - (code.y1 - code.y0)) < 0.6 && abs(h.w.value - code.w) < 0.6, "the whole card (%v for %v)", h^, code)
	sc_shot("card-code")
	sc_frame(Event{kind = .Mouse_Move, x = tbl.x + 200, y = tbl.y1 - 12})
	sc_settle(30)
	testing.expectf(t, abs(h.y.value - tbl.y0) < 0.6 && abs(h.h.value - (tbl.y1 - tbl.y0)) < 0.6, "the whole table")
	sc_shot("card-table")
	c := g_app.words_wi.copies[g_app.words_wi.copy_count - 1].r
	sc_frame(Event{kind = .Mouse_Move, x = c.x + 10, y = c.y + 10})
	sc_settle(30)
	testing.expect(t, cgo_hover().opacity.value < 0.01, "Copy is Copy")
	g_cgo_motion = false

	// Open under the second block, which starts like the first; then the table.
	cg_click(code.x + 200, code.y1 - 10)
	b := cgo_box_r({})
	u := cgo_all_units(&g_app)[5]
	testing.expectf(t, cgo_place().code && b.y >= u.y1 && b.y < u.y1 + 30, "the box is under the card (%.1f, %.1f)", b.y, u.y1)
	ac_type("export only a")
	sc_shot("card-open")
	tbl = cgo_all_units(&g_app)[1]
	cg_click(tbl.x + 60, tbl.y1 - 10)
	ac_type("is this the phone?")
	sc_shot("card-notes")
	_ = ac_drain(peer)
	sc_key(.Enter)
	w := ac_drain(peer)
	testing.expectf(t, strings.contains(w, `> | Page | Before | After |\n> |---|---|---|\n> | Home | 83 ms | 29 ms |\n> | Shop | 140 ms | 61 ms |\n\nis this the phone?\n\n> ` + "```" + `ts\n> const a = 1\n>\n> const b = 2\n> export { a, b }\n> ` + "```" + `\n\nexport only a`), "both whole: %q", w)
	at := strings.index(w, `"prompt":"`) + len(`"prompt":"`)
	end := strings.index(w[at:], `export only a"`)
	if !testing.expect(t, at > 10 && end > 0) do return
	cg_push(peer, home, nil, running = false, reply = "Two things to look at.", extra = fmt.tprintf(`,{{"from_user":true,"text":"%s"}},{{"text":"Yes, and done."}}`, w[at:at + end + len("export only a")]))
	sc_settle(10)
	sc_shot("card-sent")
}

@(test)
test_composer_answers_a_long_card :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-long", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "Here it is.\\n\\n```ts\\n")
	for i in 0 ..< 120 do fmt.sbprintf(&sb, "const value_%d = load(%d)\\n", i, i)
	strings.write_string(&sb, "```\\n\\nThat is all.")
	cg_push(peer, home, nil, running = false, reply = strings.to_string(sb))
	cg_open()
	g_app.chat_follow.mode = Chat_Read{}
	u, ok := cg_unit("const value_0")
	if !testing.expect(t, ok) do return
	testing.expect(t, u.y1 - u.y0 > 1500)
	g_app.chat_scroll.offset -= 600 // the middle of it: neither end is in view
	sc_settle(4)
	u, ok = cg_unit("const value_0")
	if !testing.expect(t, ok) do return
	cg_click(u.x + 200, 300)
	sc_settle(6)
	b := cgo_box_r({})
	u, _ = cg_unit("const value_0")
	testing.expectf(t, cgo_away(&g_app) && cgo_in_view(b) && b.y >= u.y1, "the box came into view under it (%v, %.1f)", b, u.y1)
	ac_type("why so many?")
	sc_shot("card-long")
	g_app.chat_scroll.offset = 0
	sc_settle(6)
	testing.expect(t, cgo_away(&g_app))
	_ = ac_drain(peer)
	sc_key(.Enter)
	w := ac_drain(peer)
	testing.expectf(t, strings.contains(w, `> const value_40 = load(40)\n`) && strings.contains(w, `…\n> ` + "```" + `\n\nwhy so many?`), "as much of it as fits: %q", w)
	sc_settle(10)
	sc_shot("card-long-sent")
}

// How many boxes to write in are on screen, in the composer's column.
@(private = "file")
cg_boxes :: proc(b: Rect) -> (n: int) {
	for q in g_sc.quads[:g_sc.qc] do if q.kind == 0 && abs(q.w - b.w) < 1 && abs(q.x - b.x) < 1 && q.h > 40 && q.h < 60 && q.border_a > 0.02 do n += 1
	return
}

// There is one box. It goes to a line and back, and leaves nothing behind that looks like another.
@(test)
test_composer_is_one_box :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-one", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	cg_push(peer, home, nil, running = false)
	cg_open()
	u, ok := cg_unit("There are three ways")
	if !testing.expect(t, ok) do return
	x, y := g_app.words_wi.runs[u.run0].r.x + 24, (u.y0 + u.y1) * 0.5
	g_cgo_motion = true
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	one :: proc(t: ^testing.T, way: string, b: Rect) {
		for i in 0 ..< 40 {
			sc_frame()
			n := cg_boxes(b)
			testing.expectf(t, n == 1, "%s, frame %d: %d boxes", way, i, n)
			if i == 5 do sc_shot(fmt.tprintf("one-%s", way))
		}
	}
	b := cgo_box_r({})
	one(t, "there", b)
	there := cgo_box_r({}).y
	sc_frame(Event{kind = .Key_Down, key = .Escape})
	testing.expect(t, !cgo_away(&g_app) && cgo_loose(), "on its way back")
	one(t, "back", b)
	testing.expect(t, !cgo_loose())

	// Words left at the end of the chat are a second box, and stay one: it takes over without a flight.
	ac_type("also bump the version")
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(40)
	testing.expect(t, abs(cgo_box_r({}).y - there) < 1)
	testing.expect_value(t, cg_boxes(b), 2)
	sc_frame(Event{kind = .Key_Down, key = .Escape})
	testing.expect(t, !cgo_loose(), "already there")
	testing.expect_value(t, ac_composer(), "also bump the version")
	testing.expect_value(t, cg_boxes(b), 1)
}

// The same in a split beside a browser: the focused chat's lines can be answered where they are, the box
// stays inside its pane, and the browser pane has none of it.
@(test)
test_composer_goes_to_a_line_beside_a_browser :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "composer-go-split", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	cg_push(peer, home, nil, running = false)
	cg_open()
	chat := g_app.active_agent
	bi := create_browser_session(&g_app, 0, "") // no URL: no web view is made
	if !testing.expect(t, bi >= 0, "browser row") do return
	bslot := row_browser_slot(&g_app.agents[bi]) or_else -1
	defer {
		if bslot >= 0 do g_app.browser_used[bslot] = false
		g_app.splits = {}
	}
	chat = find_agent_idx_by_id(&g_app, "g-a")
	select_agent(&g_app, chat)
	sc_settle(3)
	if !testing.expect(t, split_put(&g_app, bi, chat, .Right, true), "the browser joins the chat") do return
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "g-a"))
	sc_settle(10)
	si := split_active_index(&g_app)
	if !testing.expect(t, si >= 0, "split") do return
	sp := &g_app.splits[si]
	cpi := -1
	for pi in 0 ..< sp.pane_count do if sp.panes[pi] == find_agent_idx_by_id(&g_app, "g-a") do cpi = pi
	if !testing.expect(t, cpi >= 0 && sp.focused == cpi, "the chat's pane has the focus") do return
	pane := g_app.split_vis.pane_rects[cpi]

	// Its reply is laid out in places that can be answered, all inside the chat's pane.
	us := cgo_all_units(&g_app)
	testing.expectf(t, len(us) == 8, "the same places as the single chat (%d)", len(us))
	for &u in us {
		r := g_app.words_wi.runs[u.run0].r
		testing.expectf(t, r.x >= pane.x && r.x + r.w <= pane.x + pane.w + 0.5, "unit %d.%d inside the pane (%v in %v)", u.mi, u.id, r, pane)
	}
	testing.expect(t, g_msg_act.row_count > 0, "its messages have their actions")

	// A click on a line opens the chat there; the box sits in the pane, under the line.
	ac_type("also bump the version")
	next, _ := cg_unit("One refresh at a time")
	if !cg_click_unit(t, "There are three ways") do return
	testing.expect(t, cgo_away(&g_app), "the box left")
	u2, _ := cg_unit("There are three ways")
	next2, _ := cg_unit("One refresh at a time")
	testing.expectf(t, next2.y0 > next.y0 + 45, "room opened (%.1f -> %.1f)", next.y0, next2.y0)
	b := cgo_box_r({})
	testing.expectf(t, b.y >= u2.y1 && b.y + b.h <= next2.y0, "the box sits in the room (%v, %.1f-%.1f)", b, u2.y1, next2.y0)
	testing.expectf(t, b.x >= pane.x && b.x + b.w <= pane.x + pane.w + 0.5, "the box stays in the pane (%v in %v)", b, pane)
	testing.expect_value(t, ac_composer(), "")
	ac_type("which one is safest?")
	sc_shot("go-split-open")

	// Enter sends one message with the words it is about, then what was held at the end.
	_ = ac_drain(peer)
	sc_key(.Enter)
	w := ac_drain(peer)
	testing.expectf(t, strings.count(w, `"op":"send"`) == 1, "one send: %q", w)
	testing.expectf(t, strings.contains(w, `> There are three ways to fix it.\n\nwhich one is safest?\n\nalso bump the version`), "the line, the answer, then the rest: %q", w)
	testing.expect(t, !cgo_away(&g_app) && !cgo_has_notes())
	sc_settle(4)

	// The browser pane focused: nothing in it can be answered, and the chat beside it doesn't take the box.
	focus_split_pane(&g_app, si, 1 - cpi)
	sc_settle(4)
	testing.expect_value(t, len(cgo_all_units(&g_app)), 0)
	sc_key(.Up)
	testing.expect(t, !cgo_away(&g_app), "keys in the browser pane leave the chat alone")
}

// A file named in a reply, in a chat split with a browser: a click opens it in Files, as one more pane of
// the same split, at its line.
@(test)
test_file_link_in_a_split_opens_beside_it :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved: string
	home: string
	peer := cg_begin(t, "file-link-split", &saved, &home)
	defer cg_end(&saved, home, peer)
	if peer < 0 do return
	repo := fmt.aprintf("%s/web", home) // the frames below free what is temporary
	defer delete(repo)
	g_fl_inline = true // file_links.odin: found on this thread, so the frame after the click has it
	defer {
		g_fl_inline = false
		// Files resolves paths against the index's root: leave none for this repository, which goes away.
		files_index_free(g_fv.idx)
		g_fv.idx, g_fv.idx_cwd_len, g_fv.doc = nil, 0, nil
		g_dv.mode = .Changes
	}
	_ = os.make_directory_all(fmt.tprintf("%s/src", repo))
	werr := os.write_entire_file(fmt.tprintf("%s/src/session.ts", repo), transmute([]u8)string("export let pending = null\nexport async function token() {\n  return pending\n}\n"))
	testing.expect(t, werr == nil, "the file is written")
	_, git_ok := cp_git(repo, {"init", "-q"})
	if !testing.expect(t, git_ok, "git init") do return
	cg_push(peer, home, nil, running = false, reply = "The race is in src/session.ts:2, where two refreshes start at once.")
	cg_open()
	fv_index_load_now(repo)
	sc_settle(4)
	bi := create_browser_session(&g_app, 0, "") // no URL: no web view is made
	if !testing.expect(t, bi >= 0, "browser row") do return
	bslot := row_browser_slot(&g_app.agents[bi]) or_else -1
	defer {
		if bslot >= 0 do g_app.browser_used[bslot] = false
		g_app.splits = {}
	}
	chat := find_agent_idx_by_id(&g_app, "g-a")
	if !testing.expect(t, split_put(&g_app, bi, chat, .Right, true), "the browser joins the chat") do return
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "g-a"))
	fv_index_load_now(repo) // file_view.odin: another test may have left another repository's index
	sc_settle(10)
	si := split_active_index(&g_app)
	if !testing.expect(t, si >= 0 && g_app.splits[si].pane_count == 2, "chat and browser") do return

	link: Rect
	for l in g_app.words_wi.links[:g_app.words_wi.link_count] do if strings.contains(l.url, "src/session.ts") do link = l.r
	if !testing.expectf(t, link.w > 0, "the file's name is a link in the pane (%d links)", g_app.words_wi.link_count) do return
	cg_click(link.x + link.w * 0.5, link.y + link.h * 0.5)
	opened := false
	for _ in 0 ..< 60 {
		sc_settle(1)
		if g_fv.doc != nil && g_fv.doc.rel == "src/session.ts" {
			opened = true
			break
		}
	}
	testing.expectf(t, opened, "src/session.ts is open in Files (doc %v)", g_fv.doc != nil)
	si = split_active_index(&g_app)
	if !testing.expect(t, si >= 0, "still a split") do return
	sp := &g_app.splits[si]
	kinds: bit_set[Session_Kind]
	for pi in 0 ..< sp.pane_count do if sp.panes[pi] >= 0 do kinds += {row_kind(&g_app.agents[sp.panes[pi]])}
	testing.expectf(t, sp.pane_count == 3 && kinds == {.Chat, .Browser, .Diff}, "Files is a third pane of the same split (%d panes, %v)", sp.pane_count, kinds)
	sc_shot("file-link-split")
}
