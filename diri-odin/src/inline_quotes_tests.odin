package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Quotes numbered together with attachments, in place (inline_images.odin, composer_quotes.odin).
// test_inline_quotes_render goes through the real app_frame (headless Metal);
// DIRI_INLINE_QUOTES_PNG=<dir> writes its stills.

@(private = "file")
iq_reset :: proc() {
	field_clear(&g_app.composer_field)
	composer_quotes_clear()
	composer_clear_attachments(&g_app)
}

@(private = "file")
iq_type :: proc(s: string) {
	_ = field_append_text(&g_app.composer_field, s, true)
}

@(private = "file")
iq_out :: proc() -> string {
	composer_inline_sync(&g_app)
	return composer_inline_export(&g_app, field_str(&g_app.composer_field))
}

@(private = "file")
iq_file :: proc(t: ^testing.T, name: string) -> string {
	p := fmt.tprintf("%s/diri-iq-%d-%s", TEST_TMP, os.get_pid(), name)
	testing.expect(t, os.write_entire_file(p, []u8{1, 2, 3}) == nil)
	return p
}

@(private = "file")
IQ_SENT :: "Make [Image 1] match\n\n> [2]\n> Rows are 8 px apart.\n\nbut see [File 3]\n\n> [4]\n> The panel uses 6 px.\n\nfix that"

@(test)
test_inline_quotes_compose :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	ii_clip_begin()
	defer ii_clip_end()
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator() // g_app's lists outlive the test
	img, doc := iq_file(t, "a.png"), iq_file(t, "notes.md")
	defer {os.remove(img); os.remove(doc)}
	iq_reset()
	defer iq_reset()
	f := &g_app.composer_field

	iq_type("Make ")
	testing.expect(t, composer_add_attachment(&g_app, img))
	iq_type(" match ")
	testing.expect(t, composer_quote_add("Rows are 8 px apart.", "Opus", true))
	iq_type(" but see ")
	testing.expect(t, composer_add_attachment(&g_app, doc))
	iq_type("\n")
	testing.expect(t, composer_quote_add("The panel uses 6 px.", "Opus", false))
	iq_type(" fix that")
	testing.expect_value(t, iq_out(), IQ_SENT)
	testing.expect_value(
		t,
		prompt_with_attachments(iq_out(), g_app.composer_attachments[:]),
		fmt.tprintf("%s\n\n[Attached files]\n1. %s\n3. %s", IQ_SENT, img, doc), // the numbers in the text
	)

	// Backspace after a quote takes it whole, and the words around it stay apart; undo brings it back, with who
	// said it.
	h := field_history_for(f, 0x4F4F)
	field_history_sync(h, 0)
	field_move_cursor(f, len("Make ") + 4 + len(" match ") + 4, false)
	_ = field_handle_event(f, Event{kind = .Key_Down, key = .Backspace})
	testing.expect_value(t, iq_out(), "Make [Image 1] match\nbut see [File 2]\n\n> [3]\n> The panel uses 6 px.\n\nfix that")
	testing.expect_value(t, f.cursor, len("Make ") + 4 + len(" match") + 1)
	testing.expect_value(t, g_cq.n, 1)
	field_history_sync(h, 10)
	testing.expect(t, field_history_undo(h, 20))
	testing.expect_value(t, iq_out(), IQ_SENT)
	testing.expect_value(t, g_cq.n, 2)
	testing.expect_value(t, g_cq.q[0].text, "Rows are 8 px apart.")
	testing.expect_value(t, g_cq.q[0].who, "Opus")

	// ✕ takes a quote too; undo brings it back.
	field_history_sync(h, 30)
	composer_quote_remove(1)
	testing.expect_value(t, iq_out(), "Make [Image 1] match\n\n> [2]\n> Rows are 8 px apart.\n\nbut see [File 3]\nfix that")
	field_history_sync(h, 40)
	testing.expect(t, field_history_undo(h, 50))
	testing.expect_value(t, iq_out(), IQ_SENT)

	// Cut the first quote and paste it at the end: the numbers follow the text. The clipboard
	// has its words.
	at := len("Make ") + 4 + len(" match ")
	field_move_cursor(f, at, false)
	field_move_cursor(f, at + 4, true)
	plain := composer_inline_copy(field_selected_text(f))
	testing.expect_value(t, plain, "> Rows are 8 px apart.")
	_ = field_delete_selection(f)
	composer_inline_sync(&g_app)
	field_move_cursor(f, f.len, false)
	iq_type(composer_inline_paste(plain))
	testing.expect_value(t, iq_out(), "Make [Image 1] match\nbut see [File 2]\n\n> [3]\n> The panel uses 6 px.\n\nfix that\n\n> [4]\n> Rows are 8 px apart.")
	testing.expect_value(t, g_cq.q[1].text, "Rows are 8 px apart.")

	// What names paths instead of numbers (a schedule, an answer) has the words without one.
	testing.expect(t, strings.contains(inline_runes_to_text(field_str(f)), "\n\n> The panel uses 6 px.\n\nfix that"))

	// Words selected in the box are not replaced by a quote.
	iq_reset()
	iq_type("keep this")
	field_select_all(f)
	_ = composer_quote_add("q", "", false)
	testing.expect_value(t, iq_out(), "keep this\n\n> [1]\n> q")

	// Not a chip: a blockquote someone typed stays as typed.
	iq_reset()
	iq_type("> typed\n\nand ")
	_ = composer_quote_add("q", "", false)
	testing.expect_value(t, iq_out(), "> typed\n\nand\n\n> [1]\n> q")
}

@(test)
test_inline_quotes_drafts_and_edit :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	img, doc := iq_file(t, "c.png"), iq_file(t, "c.md")
	defer {os.remove(img); os.remove(doc)}
	iq_reset()
	defer iq_reset()

	// A home draft, or a queued message, back in the box.
	composer_load_prompt(&g_app, IQ_SENT, {img, doc})
	composer_quotes_absorb(&g_app)
	testing.expect_value(t, g_cq.n, 2)
	testing.expect_value(t, len(g_app.composer_attachments), 2)
	testing.expect_value(t, composer_inline_num(g_cq.q[1].key), 4)
	testing.expect_value(t, iq_out(), IQ_SENT)

	// A reply from before quotes had numbers.
	iq_reset()
	iq_type("> one\n\n> two\n\nthanks")
	composer_quotes_absorb(&g_app)
	testing.expect_value(t, g_cq.n, 2)
	testing.expect_value(t, iq_out(), "> [1]\n> one\n\n> [2]\n> two\n\nthanks")

	// A draft that joins another: its numbers come after the ones there.
	testing.expect_value(t, inline_refs_shift("[Image 1]\n\n> [2]\n> see [Image 1]\n\n[File 3]", {img, doc}, 3), "[Image 4]\n\n> [5]\n> see [Image 1]\n\n[File 6]")
	testing.expect_value(t, prompt_preview(IQ_SENT), "Make [Image 1] match\nbut see [File 3]\nfix that")
	testing.expect_value(t, prompt_preview("> [1]\n> only this"), "only this")
	testing.expect_value(t, clean_provisional_title(IQ_SENT), "Make [Image 1] match but see [File 3] fix that")

	// Editing a sent prompt: its own references keep naming its attachments when a quote goes.
	saved := g_app.client.state
	had, active, count := g_app.client.has_state, g_app.active_agent, g_app.agent_count
	agent := g_app.agents[0]
	tid := strings.clone(app_active_thread_id(&g_app), context.temp_allocator) // another test's, maybe
	defer {
		app_set_active_thread_id(&g_app, tid)
		g_app.client.state, g_app.client.has_state = saved, had
		g_app.active_agent, g_app.agent_count, g_app.agents[0] = active, count, agent
		g_msg_act.edit_mi = -1
	}
	g_app.client.state = {}
	g_app.client.has_state = true
	m := Store_Message{from_user = true, text = IQ_SENT, att_refs = ATT_REFS_V3}
	append(&m.attachments, img, doc)
	th := Store_Thread{id = "t-iq"}
	append(&th.messages, m)
	append(&g_app.client.state.threads, th)
	defer {delete(m.attachments); delete(th.messages); delete(g_app.client.state.threads)}
	g_app.agents[0] = {data = Chat_Data{}}
	g_app.agents[0].id_len = copy(g_app.agents[0].id_buf[:], "t-iq")
	g_app.agent_count, g_app.active_agent = 1, 0
	app_set_active_thread_id(&g_app, "t-iq")

	iq_reset()
	iq_type("half a draft ")
	_ = composer_quote_add("mine", "Opus", false)
	before := iq_out()
	msg_edit_begin(&g_app, "t-iq", 0, IQ_SENT, {img, doc})
	testing.expect_value(t, g_cq.n, 2)
	testing.expect_value(t, iq_out(), IQ_SENT)
	testing.expect_value(t, composer_inline_num(g_cq.q[0].key), 2)
	composer_quote_remove(0)
	testing.expect_value(t, iq_out(), "Make [Image 1] match\nbut see [File 2]\n\n> [3]\n> The panel uses 6 px.\n\nfix that")
	composer_quote_remove(0)
	testing.expect_value(t, iq_out(), "Make [Image 1] match\nbut see [File 2]\nfix that")
	msg_edit_cancel(&g_app)
	testing.expect_value(t, iq_out(), before)
	testing.expect_value(t, g_cq.q[0].who, "Opus")
}

@(test)
test_inline_quotes_sent_message :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	m := Store_Message{from_user = true, text = IQ_SENT}
	append(&m.attachments, "/x/a.png", "/x/notes.md")
	m.att_refs = att_refs_for(m.text, 2)
	testing.expect_value(t, m.att_refs, ATT_REFS_V3)
	testing.expect_value(t, user_msg_ref_mask(&m), u128(3))
	testing.expect_value(t, user_msg_quote_mask(&m), u32(1 << 2 | 1 << 4))
	disp := user_msg_display_text(&m)
	testing.expect_value(t, user_bubble_quotes(disp), u32(1 << 2 | 1 << 4))
	testing.expect_value(t, inline_runes_to_text(disp[:strings.index_byte(disp, '\n')]), "Make [Image 1] match")
	parts := uq_parts(disp)
	if testing.expect_value(t, len(parts), 5) {
		testing.expect_value(t, parts[1].n, 2)
		testing.expect_value(t, parts[1].text, "Rows are 8 px apart.")
		testing.expect_value(t, parts[3].n, 4)
		testing.expect_value(t, parts[4].text, "fix that")
	}
	testing.expect_value(t, find_plain_user(inline_quotes_to_runes("a\n\n> [1]\n> said\n\nb")), "a\nsaid\nb\n")

	// Open and closed differ in height only for a quote that is cut.
	tall := Store_Message{from_user = true, att_refs = ATT_REFS_V3}
	tall.text = strings.concatenate({"see\n\n> [1]\n> ", strings.repeat("word ", 400), "\n\nok"})
	_, shut := user_bubble_measure(user_msg_display_text(&tall), 400, 14, 20)
	tall.quotes_open = 1 << 1
	_, open := user_bubble_measure(user_msg_display_text(&tall), 400, 14, 20)
	testing.expectf(t, open > shut + 100, "open %v, shut %v", open, shut)

	// Quoted words that look like a reference are words, and typed or pasted ">" lines are no quote.
	q := Store_Message{from_user = true, att_refs = ATT_REFS_V3, text = "> [1]\n> see [Image 2]\n\nhere [Image 2]"}
	append(&q.attachments, "/x/a.png")
	testing.expect_value(t, strings.count(user_msg_display_text(&q), "[Image 2]"), 1)
	for s in ([]string{"run\n\n> app@1.0.0 build\n> tsc", "> quoted\n\nhi", "x > [1]\n> y", "> a\n> [1]\n> b", "> [0]\n> b", "> [1] b"}) {
		testing.expect_value(t, inline_quote_mask(s), u32(0))
		testing.expect_value(t, att_refs_for(s, 0), 0)
		testing.expect_value(t, att_refs_for(s, 1), ATT_REFS_V2)
	}
	// Older messages are drawn as they were, whatever they say.
	old := Store_Message{from_user = true, att_refs = ATT_REFS_V2, text = IQ_SENT}
	testing.expect_value(t, user_msg_display_text(&old), IQ_SENT)
	testing.expect_value(t, user_msg_quote_mask(&old), u32(0))

	// Numbers and list places, both ways.
	for i in 0 ..< 8 do testing.expect_value(t, inline_att_idx(inline_att_num(i, 1 << 1 | 1 << 4), 1 << 1 | 1 << 4), i)
	testing.expect_value(t, inline_att_idx(4, 1 << 4), -1)

	// The store keeps the version.
	sb := strings.builder_make()
	store_message_write_json(&sb, &m)
	v, err := json.parse(transmute([]u8)strings.to_string(sb))
	if testing.expect(t, err == .None) {
		back := store_message_from_json(v.(json.Object))
		testing.expect_value(t, back.att_refs, ATT_REFS_V3)
		testing.expect_value(t, back.text, IQ_SENT)
	}
}

// ── Stills ───────────────────────────────────────────────────────────────────

@(private = "file")
IQ_W :: f32(1180)
@(private = "file")
IQ_H :: f32(860)

@(private = "file")
iq_frames :: proc(mx, my: f32, shot := "", click := false, clicks := 1) {
	qcap, qc: i32
	quads := diri_os_headless_quad_buf(&qcap)
	bg, ime: [4]f32
	dark: bool
	for i in 0 ..< 30 {
		ev := [3]Event{{kind = .Mouse_Move, x = mx, y = my}, {kind = .Mouse_Down, x = mx, y = my, key = Key_Code(clicks)}, {kind = .Mouse_Up, x = mx, y = my}}
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(ev[:]), click && i == 2 ? 3 : 1, IQ_W, IQ_H, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}
	dir := os.get_env("DIRI_INLINE_QUOTES_PNG", context.temp_allocator)
	if len(dir) == 0 || len(shot) == 0 do return
	_ = os.make_directory_all(dir)
	bg[3] = 1
	path := fmt.tprintf("%s/%s-%s.png", dir, shot, g_app.dark_mode ? "dark" : "light")
	_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), qc, IQ_W, IQ_H, &bg[0])
}

@(test)
test_inline_quotes_render :: proc(t: ^testing.T) {
	img := fmt.aprintf("%s/../../docs/images/status-diagnostics.png", #directory)
	defer delete(img)
	if !os.exists(img) do return
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	ii_clip_begin()
	defer ii_clip_end()
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/inline-quotes-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		iq_reset()
		app_set_active(&g_app, -1)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}

	LONG :: "The rules ask for these gaps:\\n> \\n> | Panel | Now | Rule |\\n> |---|---|---|\\n> | Status | 6 px | 8 px |\\n> | Accounts | 8 px | 8 px |\\n> | Hosts | 4 px | 8 px |\\n> | Alerts | 8 px | 8 px |"
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-iq"}},"groups":[{{"name":"site","path":"%s"}}],"threads":[{{"id":"t-iq","group_idx":0,"title":"Settings spacing","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, home, home, diri_now_unix())
	fmt.sbprintf(&b, `{{"from_user":true,"model_id":"claude-opus-5-5","text":"The gaps in [Image 1] are off.\n\n> [2]\n> %s\n\nStart with Hosts.\n\n> [3]\n> Alerts can wait.\n\nNo, do it in the same change.","att_refs":3,"attachments":["%s"],"steps":[]}},`, LONG, img)
	strings.write_string(&b, `{"from_user":false,"model_id":"claude-opus-5-5","text":"Hosts and Alerts now use 8 px. Status still has 6 px, so I'll change it next.","steps":[]}]}]}`)
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, strings.to_string(b)) == nil) do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-iq" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0)) do return

	REST :: [2]f32{IQ_W * 0.5, 80}
	f := &g_app.composer_field
	iq_reset()
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	_ = composer_add_attachment(&g_app, img)
	iq_type(" still shows the old gaps.")
	_ = composer_quote_add("Hosts and Alerts now use 8 px.", "Opus 5.5", true)
	iq_type("Alerts looks right, Hosts doesn't.")
	_ = composer_quote_add("Status still has 6 px, so I'll change it next.", "Opus 5.5", true)
	iq_type("Yes, go ahead.")
	ti := store_find_thread(&g_app.client.state, "t-iq")
	mid :: proc(r: Rect) -> (x, y: f32) {return r.x + r.w * 0.5, r.y + r.h * 0.5}
	for _ in 0 ..< 2 {
		iq_frames(REST.x, REST.y, "composer")
		testing.expect_value(t, g_cinline.prev_n, 3)
		testing.expect_value(t, g_cq.hit_n, 2)

		// Pointer on a quote: its number lights up, and its ✕ is there.
		key := g_cq.q[0].key
		x, y := mid(g_cinline.prev[1].r)
		iq_frames(x, y, "composer-hover-chip")
		testing.expect_value(t, g_cinline.hover_key, key)
		iq_frames(x + 120, y, "composer-hover")
		testing.expect(t, !composer_quotes_button_hovered(x + 120, y))
		testing.expect(t, composer_quotes_button_hovered(mid(g_cq.x_r[0])))

		// The sent message: opened, then each number under the pointer.
		g_app.client.state.threads[ti].messages[0].user_open = true
		iq_frames(REST.x, REST.y, "sent")
		quote: Rect
		for h in g_sinline.prev[:g_sinline.prev_n] do if h.idx == 2 do quote = h.r
		if testing.expect(t, quote.w > 0) {
			iq_frames(quote.x + quote.w * 0.5, quote.y + quote.h * 0.5, "sent-hover")
			testing.expect_value(t, g_sinline.hover_idx, 2)
		}
		// Its chevron shows the whole quote, and then the start of it again.
		for want in ([2]u32{1 << 2, 0}) {
			r, ok := user_quote_toggle_rect(0, 2)
			if !testing.expect(t, ok, "a cut quote has a chevron") do break
			iq_frames(r.x + r.w * 0.5, r.y + r.h * 0.5, want != 0 ? "sent-open" : "", click = true)
			testing.expect_value(t, g_app.client.state.threads[ti].messages[0].quotes_open, want)
		}
		toggle_dark_mode(&g_app)
	}

	// A click goes to the row it is on: each row's first and last byte, from where it was drawn.
	line1 := 4 + len(" still shows the old gaps.")
	line2 := line1 + 4 + len("Alerts looks right, Hosts doesn't.")
	iq_frames(REST.x, REST.y)
	tr := g_composer_footer.text_r
	q1, q2 := g_cinline.prev[1].r, g_cinline.prev[2].r
	for c in ([][3]f32{
		{tr.x + 1, q1.y - 16, 0}, {tr.x + tr.w - 8, q1.y - 16, f32(line1)}, // the words over the first quote
		{tr.x + 60, q1.y + 8, f32(line1)}, {tr.x + tr.w * 0.8, q1.y + 8, f32(line1 + 4)}, // beside it
		{tr.x + 1, q2.y - 16, f32(line1 + 4)}, {tr.x + tr.w - 8, q2.y - 16, f32(line2)}, // between the two
		{tr.x + tr.w - 8, tr.y + tr.h - 8, f32(f.len)},
	}) {
		iq_frames(c.x, c.y, click = true)
		testing.expectf(t, f.cursor == int(c.z), "click at %v: %d", c, f.cursor)
	}
	iq_frames(tr.x + 60, q1.y + 8, click = true, clicks = 2) // twice on a quote selects it
	lo, hi, _ := field_sel_range(f)
	testing.expect_value(t, [2]int{lo, hi}, [2]int{line1, line1 + 4})
	h0 := composer_desired_height(f, 700, false, 1)

	// A long one: two lines of it, all of it once opened, within the height the box may have.
	iq_reset()
	long := "The rules ask for these gaps:\n\n| Panel | Now | Rule |\n|---|---|---|\n| Status | 6 px | 8 px |\n| Accounts | 8 px | 8 px |\n| Hosts | 4 px | 8 px |\n| Alerts | 8 px | 8 px |"
	iq_type("Start here:")
	_ = composer_quote_add(long, "Opus 5.5", true)
	iq_type("Hosts first.")
	for _ in 0 ..< 2 {
		iq_frames(REST.x, REST.y, "composer-long")
		shut := composer_desired_height(f, 700, false)
		testing.expectf(t, shut < h0, "a closed quote is short: %v, %v", shut, h0)
		cur := f.cursor
		x, y := mid(g_cq.tog_r[0])
		iq_frames(x, y, click = true)
		iq_frames(REST.x, REST.y)
		testing.expect_value(t, g_cq.open, g_cq.q[0].key)
		testing.expect_value(t, f.cursor, cur)
		open := composer_desired_height(f, 700, false)
		testing.expect(t, open > shut + 40)
		testing.expect_value(t, open, composer_box_h(COMPOSER_MAX_TEXT_H, composer_btn_h(g_app.size_tier)) + COMPOSER_META_TOTAL)
		testing.expect(t, composer_max_scroll_y(f, g_composer_footer.text_r) > 20) // the rest scrolls
		testing.expect_value(t, f.scroll_y, 0) // it opened where it was: there is no room for the caret too
		testing.expect(t, !g_cq.caret_seen)
		x, y = mid(g_cq.tog_r[0]) // the box grew upwards
		iq_type(" Then Status.") // writing goes to the caret
		iq_frames(REST.x, REST.y, "composer-long-open")
		testing.expect(t, g_cq.caret_seen)
		testing.expect_value(t, f.scroll_y, composer_max_scroll_y(f, g_composer_footer.text_r))
		field_move_cursor(f, cur, false)
		field_delete_range(f, cur, f.len)
		f.scroll_y, f.stick_bottom = 0, false // and the wheel goes back to the chevron
		iq_frames(REST.x, REST.y)
		f.scroll_y, f.stick_bottom = 0, false
		iq_frames(REST.x, REST.y)
		testing.expect_value(t, f.scroll_y, 0)
		iq_frames(x, y, click = true)
		testing.expect_value(t, g_cq.open, 0)
		testing.expect_value(t, composer_desired_height(f, 700, false), shut)
		toggle_dark_mode(&g_app)
	}

	// Many: the box stops growing and scrolls to the caret. ✕ takes the one it is on.
	iq_reset()
	for i in 0 ..< 5 {
		_ = composer_quote_add(fmt.tprintf("Point %d of the plan.", i + 1), "Opus 5.5", true)
		iq_type(i == 1 ? "Not this one." : "Yes.")
	}
	for _ in 0 ..< 2 {
		iq_frames(REST.x, REST.y, "composer-five")
		testing.expect_value(t, f.scroll_y, composer_max_scroll_y(f, g_composer_footer.text_r))
		field_select_all(f)
		iq_frames(REST.x, REST.y, "composer-selected")
		field_move_cursor(f, f.len, false)
		toggle_dark_mode(&g_app)
	}
	field_move_cursor(f, 0, false) // left of the first block: the caret has no words to stand after
	iq_frames(REST.x, REST.y, "composer-start")
	testing.expect_value(t, f.scroll_y, 0)
	{
		x, y := mid(g_cq.x_r[0])
		iq_frames(x, y, click = true)
	}
	testing.expect_value(t, g_cq.n, 4)
	testing.expect(t, strings.has_prefix(iq_out(), "Yes.\n\n> [1]\n> Point 2 of the plan."))

	// Opening one keeps its chevron in place; a caret that was in view stays in view when both have room.
	WORDS :: "Hosts and Alerts use 8 px now. Status still has 6 px, and the rule says 8 px for every panel in settings. Accounts was right from the start, so it stays as it is. I would change Status next, and then look at the two panels under it, which have the same gap but come from another file."
	iq_reset()
	iq_type("1\n2\n3\n4")
	_ = composer_quote_add(WORDS, "Opus 5.5", true)
	iq_type("Yes, go ahead.")
	for _ in 0 ..< 2 {
		iq_frames(REST.x, REST.y, "composer-fits")
		testing.expect(t, g_cq.caret_seen)
		{
			x, y := mid(g_cq.tog_r[0])
			iq_frames(x, y, click = true)
		}
		iq_frames(REST.x, REST.y, "composer-fits-open")
		testing.expect_value(t, g_cq.open, g_cq.q[0].key)
		testing.expect(t, composer_max_scroll_y(f, g_composer_footer.text_r) > 10)
		testing.expect(t, g_cq.caret_seen)
		testing.expect(t, g_cq.tog_r[0].h > 19, "the whole chevron is in view")
		{
			x, y := mid(g_cq.tog_r[0])
			iq_frames(x, y, click = true)
		}
		testing.expect_value(t, g_cq.open, 0)
		testing.expect(t, g_cq.caret_seen)
		toggle_dark_mode(&g_app)
	}

	// Only one is open at a time: opening the second closes the first above it, and its chevron stays put.
	iq_reset()
	_ = composer_quote_add(WORDS, "Opus 5.5", true)
	iq_type("a")
	_ = composer_quote_add(WORDS, "Opus 5.5", true)
	iq_type("b\nc\nd\ne\nf\ng\nh\ni")
	g_cq.open = g_cq.q[0].key
	iq_frames(REST.x, REST.y)
	row := g_cq.q[1].key
	wheel :: proc(f: ^Text_Field, to: f32) {f.scroll_y, f.stick_bottom = to, false}
	tog_of :: proc(key: int) -> Rect {
		for k in 0 ..< g_cq.hit_n do if g_cq.hit_key[k] == key do return g_cq.tog_r[k]
		return {}
	}
	wheel(f, 100)
	iq_frames(REST.x, REST.y)
	testing.expect(t, !g_cq.caret_seen)
	was := tog_of(row)
	if testing.expect(t, was.h > 0) {
		x, y := mid(was)
		iq_frames(x, y, click = true)
		testing.expect_value(t, g_cq.open, row)
		testing.expectf(t, abs(tog_of(row).y - was.y) < 0.6, "%v, then %v", was, tog_of(row))
	}

	// Quoting, pasting, undo, redo and coming back to a draft all end at the caret, wherever the wheel was.
	seen :: proc(t: ^testing.T, what: string, loc := #caller_location) {
		iq_frames(REST.x, REST.y)
		testing.expectf(t, composer_max_scroll_y(&g_app.composer_field, g_composer_footer.text_r) > 10, "%s: the box scrolls", what, loc = loc)
		testing.expectf(t, g_cq.caret_seen, "%s: caret %d, scroll %v", what, g_app.composer_field.cursor, g_app.composer_field.scroll_y, loc = loc)
	}
	away :: proc(t: ^testing.T, to: f32, loc := #caller_location) {
		wheel(&g_app.composer_field, to)
		iq_frames(REST.x, REST.y)
		testing.expect(t, !g_cq.caret_seen, "the wheel goes away from the caret", loc = loc)
	}
	h := field_history_for(f, thread_draft_undo_key(&g_app))
	for at in ([2]int{f.len, 5}) { // at the end, and behind the first quote's "a"
		field_move_cursor(f, at, false)
		far: f32 = at == f.len ? 0 : 1e6
		seen(t, "moved")
		away(t, far)
		field_history_sync(h, g_app.elapsed_sec)
		_ = composer_quote_add("A third point.", "Opus 5.5", true)
		seen(t, "quoted")
		away(t, far)
		field_history_sync(h, g_app.elapsed_sec + 10)
		iq_type("x")
		seen(t, "typed")
		field_history_sync(h, g_app.elapsed_sec + 20)
		away(t, far)
		testing.expect(t, field_history_undo(h, g_app.elapsed_sec + 30))
		seen(t, "undone")
		away(t, far)
		testing.expect(t, field_history_redo(h, g_app.elapsed_sec + 40))
		seen(t, "redone")
		iq_key(.Backspace)
		// Cut the quote and paste it back.
		field_move_cursor(f, f.cursor - 4, true)
		clip := strings.clone(composer_inline_copy(field_selected_text(f)))
		defer delete(clip)
		_ = field_delete_selection(f)
		seen(t, "cut")
		away(t, far)
		iq_type(composer_inline_paste(clip))
		seen(t, "pasted")
		testing.expect_value(t, g_cq.n, 3)
		// Another page and back. The caret is on the byte it was on, so nothing moved but the page.
		away(t, far)
		cur := f.cursor
		start_new_chat_home(&g_app, 0)
		iq_frames(REST.x, REST.y)
		testing.expect_value(t, f.len, 0)
		for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-iq" do select_agent(&g_app, ai)
		seen(t, "restored")
		testing.expect_value(t, f.cursor, cur)
		testing.expect_value(t, g_cq.n, 3)
		composer_quote_remove(at == 5 ? 1 : 2)
		iq_frames(REST.x, REST.y)
	}
}

@(private = "file")
iq_key :: proc(k: Key_Code, mods: u32 = 0) {
	_ = field_handle_event(&g_app.composer_field, Event{kind = .Key_Down, key = k, mods = mods})
}

// A quote in the box is one block with rows of its own; the text holds one character for it.
@(test)
test_inline_quotes_block_editing :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	ii_clip_begin()
	defer ii_clip_end()
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	iq_reset()
	defer iq_reset()
	f := &g_app.composer_field
	Q :: 4 // bytes of a quote in the text

	// Placed in the middle of a line: the words before and after it get their own rows.
	lines_are :: proc(t: ^testing.T, want: [][2]int, loc := #caller_location) {
		f := &g_app.composer_field
		scratch := make([dynamic]Composer_Wrapped_Line, 0, 16, context.temp_allocator)
		lines := composer_wrap_slice_for_field(f, field_str(f), 500, COMPOSER_FONT_PT, &scratch)
		if !testing.expect_value(t, len(lines), len(want), loc) do return
		for ln, i in lines do testing.expect_value(t, [2]int{ln.start, ln.end}, want[i], loc)
	}
	iq_type("one two")
	field_move_cursor(f, 3, false)
	testing.expect(t, composer_quote_add("said", "Opus", true))
	testing.expect_value(t, f.cursor, 4 + Q) // after the space, so the next row starts with "two"
	testing.expect_value(t, iq_out(), "one\n\n> [1]\n> said\n\ntwo")
	lines_are(t, {{0, 4}, {4, 8}, {8, 11}})

	// Typing on either side stays there.
	iq_type("now ")
	field_move_cursor(f, 4, false)
	iq_type("more")
	testing.expect_value(t, iq_out(), "one more\n\n> [1]\n> said\n\nnow two")

	// "ab" quote "cd": left and right step over it, up and down go past it and keep the column, Home and
	// End stay with the words of their row.
	ab :: proc() {
		iq_reset()
		iq_type("ab")
		_ = composer_quote_add("said", "Opus", true)
		iq_type("cd")
		composer_inline_sync(&g_app)
	}
	ab()
	at :: proc(t: ^testing.T, want: int, loc := #caller_location) {testing.expect_value(t, field_cursor(&g_app.composer_field), want, loc)}
	iq_key(.Home); at(t, 6)
	iq_key(.Left); at(t, 2)
	iq_key(.Right); at(t, 6)
	iq_key(.Right); at(t, 7)
	iq_key(.Up); at(t, 1)
	iq_key(.End); at(t, 2)
	iq_key(.Down); at(t, 8)
	iq_key(.Left, MOD_ALT); at(t, 6)
	iq_key(.Left, MOD_ALT); at(t, 2)
	iq_key(.Left, MOD_ALT); at(t, 0)
	iq_key(.Right, MOD_ALT); at(t, 2)
	iq_key(.Right, MOD_ALT); at(t, 6)
	iq_key(.Up, MOD_SHIFT)
	testing.expect_value(t, f.sel_anchor, 6)
	at(t, 0)
	for c in ([][3]int{{1, 0, 2}, {7, 6, 8}, {2, 0, 2}}) { // double and triple click stay in the row
		for clicks in 2 ..= 3 {
			lo, hi := text_unit_range(field_str(f), c.x, clicks)
			testing.expect_value(t, [2]int{lo, hi}, [2]int{c.y, c.z})
		}
	}

	// Backspace behind it and Delete in front take it whole. The rows stay rows, and the caret stays put.
	h := field_history_for(f, 0x4F50)
	for k in ([]Key_Code{.Backspace, .Delete}) {
		ab()
		field_history_sync(h, 100)
		field_move_cursor(f, k == .Delete ? 2 : 6, false)
		f.shown_caret = f.cursor // as drawn before the key
		iq_key(k)
		testing.expect_value(t, iq_out(), "ab\ncd")
		at(t, k == .Delete ? 2 : 3)
		field_history_sync(h, 110)
		testing.expect(t, field_history_undo(h, 120))
		testing.expect_value(t, iq_out(), "ab\n\n> [1]\n> said\n\ncd")
	}

	// A selection across it takes it along; what is left joins up, as in any text.
	ab()
	field_move_cursor(f, 1, false)
	field_move_cursor(f, 7, true)
	testing.expect_value(t, composer_inline_copy(field_selected_text(f)), "b\n\n> said\n\nc")
	iq_key(.Backspace)
	testing.expect_value(t, iq_out(), "ad")
	testing.expect_value(t, g_cq.n, 0)

	// Two in a row: the caret can stand between them, and writing there makes a row.
	iq_reset()
	_ = composer_quote_add("one", "", false)
	_ = composer_quote_add("two", "", false)
	lines_are(t, {{0, 4}, {4, 8}, {8, 8}})
	iq_key(.Up); at(t, 4)
	iq_key(.Up); at(t, 0)
	iq_key(.Down); at(t, 4)
	iq_type("x")
	testing.expect_value(t, iq_out(), "> [1]\n> one\n\nx\n\n> [2]\n> two")
	lines_are(t, {{0, 4}, {4, 5}, {5, 9}, {9, 9}})
	iq_key(.Backspace)
	iq_key(.Backspace) // the first one: nothing to keep apart
	testing.expect_value(t, iq_out(), "> two")
	at(t, 0)

	// Newlines someone typed around one: the one right before it ends that line, the others are rows.
	iq_reset()
	iq_type("a\n")
	_ = composer_quote_add("q", "", false)
	iq_type("\nb")
	lines_are(t, {{0, 1}, {2, 6}, {6, 6}, {7, 8}})
	iq_key(.Up); at(t, 6)
	iq_key(.Up); at(t, 0)
	iq_key(.Down); at(t, 6)

	// "@", "/" and "/goal" right after one start a word.
	iq_reset()
	iq_type("a")
	_ = composer_quote_add("q", "", false)
	iq_type("@ne")
	_, _, mention := mention_query_at_cursor(field_str(f), f.len)
	testing.expect(t, mention)
	iq_key(.Backspace, MOD_CMD)
	at(t, 5)
	iq_type("/co")
	_, _, slash := slash_query_at_cursor(field_str(f), f.len)
	testing.expect(t, slash)
	iq_key(.Backspace, MOD_CMD)
	iq_type("/goal")
	testing.expect_value(t, goal_beam_find(field_str(f)), 5)

	// Words still being composed sit in the row they go in, and mentions wrap beside a quote.
	ab()
	field_move_cursor(f, 1, false)
	f.marked_len = copy(f.marked[:], "zz")
	scratch := make([dynamic]Composer_Wrapped_Line, 0, 16, context.temp_allocator)
	full := composer_live_text(f)
	lines := composer_wrap_slice_for_field(f, full, 500, COMPOSER_FONT_PT, &scratch)
	if testing.expect_value(t, len(lines), 3) do testing.expect_value(t, full[lines[0].start:lines[0].end], "azzb")
	f.marked_len = 0
	ab()
	iq_type(" @src/main.odin")
	lines_are(t, {{0, 2}, {2, 6}, {6, f.len}})
	ab()
	field_move_cursor(f, 2, false)
	iq_type(" @src/main.odin")
	testing.expect_value(t, len(composer_mention_tokens(f)), 1)
	lines_are(t, {{0, 17}, {17, 21}, {21, 23}})

	// Heights: the rows add up, and each height finds its row.
	rows := composer_rows(f, field_str(f), composer_wrap_slice_for_field(f, field_str(f), 500, COMPOSER_FONT_PT, &scratch), 500)
	testing.expect_value(t, rows.n, 1)
	testing.expect_value(t, composer_rows_h(&rows), COMPOSER_LINE_H * 2 + rows.blocks[0].h)
	for li in 0 ..< 3 {
		testing.expect_value(t, composer_rows_at(&rows, composer_rows_top(&rows, li) + 1), li)
		testing.expect_value(t, composer_rows_at(&rows, composer_rows_top(&rows, li + 1) - 1), li)
	}
}

@(test)
test_inline_quotes_bind_appended_slice :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	iq_reset()
	defer iq_reset()

	// 1. Legacy quote (q.n == 0) in an appended draft prepends to the appended slice, not the existing draft.
	iq_type("existing draft\n\n")
	from := g_app.composer_field.len
	iq_type("extra words")
	legacy := Prompt_Stash_Entry{}
	append(&legacy.quotes, Stash_Quote{text = "legacy quote", who = "Opus", n = 0})
	defer delete(legacy.quotes)
	stash_parts_apply(&g_app, &legacy, from)
	testing.expect_value(t, iq_out(), "existing draft\n\n> [1]\n> legacy quote\n\nextra words")

	// 2. thread_draft_bind joining an unbound draft onto a chat draft containing literal "[Quote 1]":
	// the appended quote replaces "[Quote 1]" in the appended slice, leaving the existing draft untouched.
	saved_td := g_app.thread_drafts
	saved_active, saved_count := g_app.active_agent, g_app.agent_count
	saved_a0 := g_app.agents[0]
	saved_tid := strings.clone(app_active_thread_id(&g_app), context.temp_allocator)
	defer {
		thread_drafts_destroy(&g_app)
		g_app.thread_drafts = saved_td
		g_app.active_agent, g_app.agent_count = saved_active, saved_count
		g_app.agents[0] = saved_a0
		app_set_active_thread_id(&g_app, saved_tid)
	}
	g_app.thread_drafts = {}
	g_app.agents[0] = {data = Chat_Data{}}
	g_app.agents[0].id_len = copy(g_app.agents[0].id_buf[:], "t-bind")
	g_app.agent_count, g_app.active_agent = 1, 0
	app_set_active_thread_id(&g_app, "t-bind")
	iq_reset()
	thread_draft_bind(&g_app)
	iq_type("Keep [Quote 1] literal")
	// Leave the chat to an unbound surface (e.g. terminal/browser), add a quote + text, then return.
	g_app.active_agent = -1
	thread_draft_bind(&g_app)
	_ = composer_quote_add("from browser", "Opus", true)
	iq_type(" appended")
	g_app.active_agent = 0
	thread_draft_bind(&g_app)
	testing.expect_value(t, iq_out(), "Keep [Quote 1] literal\n\n> [1]\n> from browser\n\nappended")

	// 3. stash_parts_apply operates on the passed App_State, not hardcoded &g_app.
	iq_reset()
	iq_type("global stays untouched")
	local_app := new(App_State)
	defer free(local_app)
	_ = field_append_text(&local_app.composer_field, "local ", true)
	entry := Prompt_Stash_Entry{}
	append(&entry.quotes, Stash_Quote{text = "local quote", n = 0})
	defer delete(entry.quotes)
	stash_parts_apply(local_app, &entry, local_app.composer_field.len)
	testing.expect_value(t, field_str(&g_app.composer_field), "global stays untouched")
	testing.expect(t, inline_has_tok(field_str(&local_app.composer_field)), "quote applied to passed app")
}

@(test)
test_inline_quotes_queue_trailing_quote_plus_n :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator

	// Numbered quote at the end of a queued prompt: "+1" must stay outside the quote block.
	q := Queued_Message{prompt = "Fix this\n\n> [1]\n> quoted line"}
	append(&q.attachments, "/x/a.png")
	disp := qc_text(&q)
	parts := uq_parts(disp)
	if testing.expect_value(t, len(parts), 3) {
		testing.expect_value(t, parts[0].n, 0)
		testing.expect_value(t, parts[0].text, "Fix this")
		testing.expect_value(t, parts[1].n, 1)
		testing.expect_value(t, parts[1].text, "quoted line")
		testing.expect_value(t, parts[2].n, 0)
		testing.expect_value(t, parts[2].text, "+1")
	}

	// Legacy unnumbered quote at the end of a queued prompt: "+2" stays outside the quote.
	q2 := Queued_Message{prompt = "> legacy line"}
	append(&q2.attachments, "/x/a.png", "/x/b.md")
	qs2, body2 := prompt_split_quotes(qc_text(&q2))
	if testing.expect_value(t, len(qs2), 1) {
		testing.expect_value(t, qs2[0], "legacy line")
	}
	testing.expect_value(t, strings.trim_space(body2), "+2")

	// Non-quote ending keeps inline "  +1" suffix.
	q3 := Queued_Message{prompt = "Fix [Image 1]"}
	append(&q3.attachments, "/x/a.png")
	testing.expect(t, strings.has_suffix(qc_text(&q3), "  +1"))
}

@(test)
test_inline_quotes_edit_cancel_no_leak :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	img, doc := iq_file(t, "ec.png"), iq_file(t, "ec.md")
	defer {os.remove(img); os.remove(doc)}
	iq_reset()
	defer iq_reset()

	saved := g_app.client.state
	had, active, count := g_app.client.has_state, g_app.active_agent, g_app.agent_count
	agent := g_app.agents[0]
	tid := strings.clone(app_active_thread_id(&g_app), context.temp_allocator)
	defer {
		app_set_active_thread_id(&g_app, tid)
		g_app.client.state, g_app.client.has_state = saved, had
		g_app.active_agent, g_app.agent_count, g_app.agents[0] = active, count, agent
		g_msg_act.edit_mi = -1
	}
	g_app.client.state = {}
	g_app.client.has_state = true
	m := Store_Message{from_user = true, text = IQ_SENT, att_refs = ATT_REFS_V3}
	append(&m.attachments, img, doc)
	th := Store_Thread{id = "t-ec"}
	append(&th.messages, m)
	append(&g_app.client.state.threads, th)
	defer {delete(m.attachments); delete(th.messages); delete(g_app.client.state.threads)}
	g_app.agents[0] = {data = Chat_Data{}}
	g_app.agents[0].id_len = copy(g_app.agents[0].id_buf[:], "t-ec")
	g_app.agent_count, g_app.active_agent = 1, 0
	app_set_active_thread_id(&g_app, "t-ec")

	// Repeated Edit -> (delete an edit quote) -> Cancel with a draft quote never accumulates parked entries.
	iq_type("draft ")
	_ = composer_quote_add("mine", "Opus", false)
	before := strings.clone(iq_out(), context.temp_allocator)
	testing.expect_value(t, len(g_cinline.entries), 1)
	for _ in 0 ..< 20 {
		msg_edit_begin(&g_app, "t-ec", 0, IQ_SENT, {img, doc})
		testing.expect_value(t, g_cq.n, 2)
		composer_quote_remove(0) // park one edit quote mid-edit
		msg_edit_cancel(&g_app)
		testing.expect_value(t, iq_out(), before)
		testing.expect_value(t, g_cq.n, 1)
		testing.expect_value(t, len(g_cinline.entries), 1)
	}

	// Same with an empty draft: zero entries remain after every cancel.
	iq_reset()
	for _ in 0 ..< 20 {
		msg_edit_begin(&g_app, "t-ec", 0, IQ_SENT, {img, doc})
		msg_edit_cancel(&g_app)
		testing.expect_value(t, g_cq.n, 0)
		testing.expect_value(t, len(g_cinline.entries), 0)
	}
}

@(test)
test_inline_quotes_two_digit_badge_width :: proc(t: ^testing.T) {
	testing.expect_value(t, att_num_w(0), f32(0))
	testing.expect_value(t, att_num_w(9), ATT_NUM_W)
	testing.expect_value(t, att_num_w(10), ATT_NUM_W_2)
	testing.expect_value(t, att_num_w(16), ATT_NUM_W_2)
	testing.expect(t, ATT_NUM_W_2 > ATT_NUM_W, "two-digit badges get extra horizontal room")

	w1 := composer_att_tile_w("/x/notes.md", 2)
	w2 := composer_att_tile_w("/x/notes.md", 12)
	testing.expect_value(t, w2 - w1, ATT_NUM_W_2 - ATT_NUM_W)

	// 9 quotes before a file push its sent-message tile number to 10.
	q9 := u32(0x3FE) // bits 1..9
	testing.expect_value(t, inline_att_num(0, q9), 10)
	l1 := user_att_layout([]string{"/x/notes.md"}, 600, 1, 0)
	l10 := user_att_layout([]string{"/x/notes.md"}, 600, 1, q9)
	testing.expect_value(t, l10.items[0].r.w - l1.items[0].r.w, ATT_NUM_W_2 - ATT_NUM_W)
}
