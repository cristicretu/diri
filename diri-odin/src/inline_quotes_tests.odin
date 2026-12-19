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

	// Backspace after a chip takes its card; undo brings both back, with who said it.
	h := field_history_for(f, 0x4F4F)
	field_history_sync(h, 0)
	field_move_cursor(f, len("Make ") + 4 + len(" match ") + 4, false)
	_ = field_handle_event(f, Event{kind = .Key_Down, key = .Backspace})
	testing.expect_value(t, iq_out(), "Make [Image 1] match but see [File 2]\n\n> [3]\n> The panel uses 6 px.\n\nfix that")
	testing.expect_value(t, g_cq.n, 1)
	field_history_sync(h, 10)
	testing.expect(t, field_history_undo(h, 20))
	testing.expect_value(t, iq_out(), IQ_SENT)
	testing.expect_value(t, g_cq.n, 2)
	testing.expect_value(t, g_cq.q[0].text, "Rows are 8 px apart.")
	testing.expect_value(t, g_cq.q[0].who, "Opus")

	// ✕ on a card takes its chip; undo brings both back.
	field_history_sync(h, 30)
	composer_quote_remove(1)
	testing.expect_value(t, iq_out(), "Make [Image 1] match\n\n> [2]\n> Rows are 8 px apart.\n\nbut see [File 3]\nfix that")
	field_history_sync(h, 40)
	testing.expect(t, field_history_undo(h, 50))
	testing.expect_value(t, iq_out(), IQ_SENT)

	// Cut the first quote and paste it at the end: card order and numbers follow the text. The clipboard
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
	testing.expect_value(t, iq_out(), "Make [Image 1] match but see [File 2]\n\n> [3]\n> The panel uses 6 px.\n\nfix that\n\n> [4]\n> Rows are 8 px apart.")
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
	defer {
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

	iq_reset()
	iq_type("half a draft ")
	_ = composer_quote_add("mine", "Opus", false)
	before := iq_out()
	msg_edit_begin(&g_app, "t-iq", 0, IQ_SENT)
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
	testing.expect_value(t, user_msg_ref_mask(&m), u32(3))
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
iq_frames :: proc(mx, my: f32, shot := "", click := false) {
	qcap, qc: i32
	quads := diri_os_headless_quad_buf(&qcap)
	bg, ime: [4]f32
	dark: bool
	for i in 0 ..< 30 {
		ev := [3]Event{{kind = .Mouse_Move, x = mx, y = my}, {kind = .Mouse_Down, x = mx, y = my}, {kind = .Mouse_Up, x = mx, y = my}}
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
	iq_reset()
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	_ = composer_add_attachment(&g_app, img)
	iq_type(" still shows the old gaps.\n")
	_ = composer_quote_add("Hosts and Alerts now use 8 px.", "Opus 5.5", true)
	iq_type(" Alerts looks right, Hosts doesn't.\n")
	_ = composer_quote_add("Status still has 6 px, so I'll change it next.", "Opus 5.5", true)
	iq_type(" Yes, go ahead.")
	ti := store_find_thread(&g_app.client.state, "t-iq")
	for _ in 0 ..< 2 {
		iq_frames(REST.x, REST.y, "composer")
		testing.expect_value(t, g_cinline.prev_n, 3)
		testing.expect_value(t, g_cq.hit_n, 2)

		// Pointer on a quote's chip, then on its card: the same one lights up.
		key := g_cq.q[0].key
		chip := g_cinline.prev[1].r
		iq_frames(chip.x + chip.w * 0.5, chip.y + chip.h * 0.5, "composer-hover-chip")
		testing.expect_value(t, g_cinline.hover_key, key)
		card := g_cq.body_r[0]
		iq_frames(card.x + 40, card.y + 6, "composer-hover-card")
		testing.expect_value(t, g_cinline.hover_key, key)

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

	// More than fit: the first ones are one line each, and every one can be removed.
	iq_reset()
	for i in 0 ..< 5 {
		_ = composer_quote_add(fmt.tprintf("Point %d of the plan.", i + 1), "Opus 5.5", true)
		iq_type(" ok\n")
	}
	iq_frames(REST.x, REST.y, "composer-five")
	testing.expect_value(t, g_cq.hit_n, 5)
	x := g_cq.x_r[0]
	iq_frames(x.x + 9, x.y + 9, click = true)
	testing.expect_value(t, g_cq.n, 4)
	testing.expect(t, strings.has_prefix(iq_out(), "ok\n\n> [1]\n> Point 2 of the plan."))
}
