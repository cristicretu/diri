package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Images placed in the text: editing in the message box, what the agent reads, how a sent message
// draws, and measure == draw. test_inline_images_render goes through the real app_frame
// (headless Metal); DIRI_INLINE_PNG=<dir> writes its stills.

@(private = "file")
II_W :: f32(1180)
@(private = "file")
II_H :: f32(760)

@(private = "file")
g_ii: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
	mx:    f32,
	my:    f32,
}

@(private = "file")
ii_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), II_W, II_H, 1.0 / 60, g_ii.quads, g_ii.qcap, &g_ii.qc, &g_ii.bg, &dark, &ime)
}

@(private = "file")
ii_settle :: proc(n := 20) {
	ev := [1]Event{{kind = .Mouse_Move, x = g_ii.mx, y = g_ii.my}}
	for _ in 0 ..< n do ii_frame(ev[:])
}

@(private = "file")
ii_shot :: proc(name: string) {
	if len(g_ii.png) == 0 do return
	path := fmt.tprintf("%s/%s.png", g_ii.png, name)
	bg := g_ii.bg
	bg[3] = 1
	_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), g_ii.qc, II_W, II_H, &bg[0])
}

@(private = "file")
ii_type :: proc(s: string) {
	_ = field_append_text(&g_app.composer_field, s, true)
}

// Fresh composer: no text, no attachments, no placed images.
@(private = "file")
ii_reset_composer :: proc() {
	field_clear(&g_app.composer_field)
	composer_clear_attachments(&g_app)
}

@(private = "file")
ii_state_json :: proc(home, img1, img2: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-inline"}},"groups":[{{"name":"site","path":"%s"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"t-inline","group_idx":0,"title":"Settings layout","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, home, diri_now_unix())
	strings.write_string(&b, `{"from_user":true,"model_id":"claude-opus-5-5","text":"The status panel looks crowded here [Image 1] and the downloads list in [Image 2] has the same problem. Can both use the spacing of the sidebar?","att_refs":1,"attachments":[`)
	json_write_str(&b, img1)
	strings.write_byte(&b, ',')
	json_write_str(&b, img2)
	strings.write_string(&b, `],"steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":"Yes. Both panels set their own 6 px gap; the sidebar uses the 8 px row spacing token. I'll switch them to it.","steps":[]}]}`)
	fmt.sbprintf(&b, `,{{"id":"t-other","group_idx":0,"title":"Release notes","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"Draft the notes for this week.","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","text":"Done, they are in NOTES.md.","steps":[]}}]}}]}}`, home, diri_now_unix() - 60)
	return strings.to_string(b)
}

@(test)
test_inline_images_render :: proc(t: ^testing.T) {
	img1 := fmt.aprintf("%s/../../docs/images/status-diagnostics.png", #directory)
	img2 := fmt.aprintf("%s/../../docs/images/website-release-downloads.png", #directory)
	defer {delete(img1); delete(img2)}
	if !os.exists(img1) || !os.exists(img2) do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/inline-images-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer {wl_remove_tree(home); delete(home)}
	defer {
		ii_reset_composer()
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	png, has_png := os.lookup_env("DIRI_INLINE_PNG", context.allocator)
	g_ii.png = has_png ? png : ""
	defer if has_png do delete(png)
	if has_png do _ = os.make_directory_all(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)ii_state_json(home, img1, img2)) == nil) do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-inline" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0)) do return
	g_ii.quads = diri_os_headless_quad_buf(&g_ii.qcap)
	g_ii.mx, g_ii.my = II_W * 0.5, 80

	// Two images mid-sentence, written the way a person would: text, ⌘V, more text, ⌘V.
	ii_reset_composer()
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	ii_type("For example the header here ")
	testing.expect(t, composer_add_attachment(&g_app, img1))
	ii_type(" and then the footer here: ")
	testing.expect(t, composer_add_attachment(&g_app, img2))
	ii_type(" are both too tight")
	ii_settle(30)
	testing.expect_value(t, len(g_app.composer_attachments), 2)
	testing.expect_value(t, g_cinline.prev_n, 2)
	for theme in ([2]string{"dark", "light"}) {
		if theme == "light" do toggle_dark_mode(&g_app)
		ii_settle()
		ii_shot(fmt.tprintf("composer-%s", theme))

		// Pointer on the second token: it and its strip thumbnail light up.
		tok := g_cinline.prev[1].r
		g_ii.mx, g_ii.my = tok.x + tok.w * 0.5, tok.y + tok.h * 0.5
		ii_settle()
		testing.expect(t, g_cinline.hover_key >= INLINE_TOK_COMPOSER, "hovering a token links it")
		ii_shot(fmt.tprintf("composer-hover-token-%s", theme))
		g_ii.mx, g_ii.my = II_W * 0.5, 80
		ii_settle()
	}
	toggle_dark_mode(&g_app) // back to dark

	// A token at the wrap boundary: add words before it until it starts the second line. The
	// state just before (last on the first line) is kept too.
	words := [?]string{"so", "it", "has", "to", "move", "down", "as", "one", "piece,", "the", "way", "a", "word", "does", "when", "it", "no", "longer", "fits", "on", "the", "line"}
	ii_wrap_text :: proc(words: []string, n: int, img: string) {
		ii_reset_composer()
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		ii_type("This one lands right where the line wraps,")
		for w in words[:n] do ii_type(fmt.tprintf(" %s", w))
		ii_type(" ")
		_ = composer_add_attachment(&g_app, img)
		ii_type(" and the sentence goes on after it.")
		ii_settle(4)
	}
	found := -1
	for n in 0 ..< len(words) {
		ii_wrap_text(words[:], n, img1)
		if g_cinline.prev_n == 1 && g_cinline.prev[0].r.x < g_edit.hit_r.x + 6 {
			found = n
			break
		}
	}
	testing.expect(t, found > 0, "a token wraps to the next line as a whole")
	if found > 0 {
		for theme in ([2]string{"dark", "light"}) {
			if theme == "light" do toggle_dark_mode(&g_app)
			ii_wrap_text(words[:], found - 1, img1)
			ii_settle()
			ii_shot(fmt.tprintf("composer-wrap-before-%s", theme))
			ii_wrap_text(words[:], found, img1)
			ii_settle()
			ii_shot(fmt.tprintf("composer-wrap-%s", theme))
		}
		toggle_dark_mode(&g_app)
	}

	// Pointer on a strip thumbnail: its token lights up.
	ii_reset_composer()
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	ii_type("For example the header here ")
	_ = composer_add_attachment(&g_app, img1)
	ii_type(" and then the footer here: ")
	_ = composer_add_attachment(&g_app, img2)
	ii_type(" are both too tight")
	ii_settle()
	if g_app.composer_att_hit.count == 2 {
		rr := g_app.composer_att_hit.remove_rects[0]
		g_ii.mx, g_ii.my = rr.x - 14, rr.y + 24 // the first thumbnail, clear of its ×
		ii_settle()
		testing.expect(t, g_cinline.hover_key >= INLINE_TOK_COMPOSER, "hovering a strip thumbnail links it")
		ii_shot("composer-hover-strip-dark")
		g_ii.mx, g_ii.my = II_W * 0.5, 80
	}

	// The sent message: images where they were, in the chat.
	ii_reset_composer()
	ii_settle()
	ii_shot("sent-dark")
	toggle_dark_mode(&g_app)
	ii_settle()
	ii_shot("sent-light")
	toggle_dark_mode(&g_app)

	// The same message in a split pane.
	layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"splits":[{"focused":1,"panes":[{"k":"chat","id":"t-inline"},{"k":"chat","id":"t-other"}],"tree":{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}}}]}`))
	defer g_app.splits = {}
	ii_settle(30)
	ii_shot("split-dark")
	toggle_dark_mode(&g_app)
	ii_settle()
	ii_shot("split-light")
	toggle_dark_mode(&g_app)
}

// ── Editing ──────────────────────────────────────────────────────────────────

@(private = "file")
ii_tok :: proc(key: int) -> string {
	b := inline_tok_bytes(key)
	return strings.clone(string(b[:]), context.temp_allocator)
}

@(private = "file")
ii_files :: proc(t: ^testing.T, dir: string) -> (a, b, c: string) {
	a = fmt.tprintf("%s/a.png", dir)
	b = fmt.tprintf("%s/b.jpg", dir)
	c = fmt.tprintf("%s/notes.md", dir)
	for p in ([3]string{a, b, c}) do testing.expect(t, os.write_entire_file(p, []u8{1, 2, 3}) == nil)
	return
}

@(private = "file")
ii_key :: proc(k: Key_Code, mods: u32 = 0) {
	_ = field_handle_event(&g_app.composer_field, Event{kind = .Key_Down, key = k, mods = mods})
	composer_inline_sync(&g_app)
}

@(test)
test_inline_token_codec :: proc(t: ^testing.T) {
	for k in ([?]int{0, 1, 8, 0x7F, 0x80, 0xC3, 0xFF}) {
		b := inline_tok_bytes(k)
		key, ok := inline_tok_at(string(b[:]), 0)
		testing.expect(t, ok && key == k, "round trip")
	}
	// Plane-16 runes outside the range, and plain text, are not tokens.
	testing.expect(t, !inline_has_tok("plain text"))
	testing.expect(t, !inline_has_tok("\U0010FFFD and \U000F0001"))
	testing.expect(t, inline_has_tok(fmt.tprintf("a%sb", ii_tok(3))))
}

@(test)
test_inline_tokens_edit_like_one_character :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	context.allocator = runtime.default_allocator() // g_app's lists outlive the test
	dir, derr := os.make_directory_temp("", "diri-inline-*", context.temp_allocator)
	if derr != nil do return
	defer os.remove_all(dir)
	a, b, notes := ii_files(t, dir)
	ii_reset_composer()
	defer ii_reset_composer()
	f := &g_app.composer_field

	ii_type("see ")
	testing.expect(t, composer_add_attachment(&g_app, a))
	ii_type(" and ")
	testing.expect(t, composer_add_attachment(&g_app, b))
	testing.expect(t, composer_add_attachment(&g_app, notes)) // a file: listed, no place in the text
	composer_inline_sync(&g_app)
	testing.expect_value(t, len(g_app.composer_attachments), 3)
	testing.expect_value(t, strings.count(field_str(f), "\xf4\x8f"), 2)

	// The caret steps over a token in one move.
	field_move_cursor(f, len("see "), false)
	ii_key(.Right)
	testing.expect_value(t, f.cursor, len("see ") + 4)
	ii_key(.Left)
	testing.expect_value(t, f.cursor, len("see "))

	// Backspace after it takes the token and its attachment; undo brings both back.
	h := field_history_for(f, 0x1A1A)
	field_history_sync(h, 0)
	field_move_cursor(f, len("see ") + 4, false)
	ii_key(.Backspace)
	field_history_sync(h, 10)
	testing.expect_value(t, field_str(f)[:len("see  and ")], "see  and ")
	testing.expect_value(t, len(g_app.composer_attachments), 2)
	testing.expect(t, g_app.composer_attachments[0] == b, "the other image leads now")
	testing.expect(t, field_history_undo(h, 20))
	composer_inline_sync(&g_app)
	testing.expect_value(t, len(g_app.composer_attachments), 3)
	testing.expect(t, g_app.composer_attachments[0] == a && g_app.composer_attachments[1] == b, "back in text order")
	testing.expect(t, field_history_redo(h, 30))
	composer_inline_sync(&g_app)
	testing.expect_value(t, len(g_app.composer_attachments), 2)
	testing.expect(t, field_history_undo(h, 40))
	composer_inline_sync(&g_app)

	// Forward delete before it does the same.
	field_move_cursor(f, len("see "), false)
	ii_key(.Delete)
	testing.expect_value(t, len(g_app.composer_attachments), 2)
	testing.expect(t, field_history_undo(h, 50))
	composer_inline_sync(&g_app)
	testing.expect_value(t, len(g_app.composer_attachments), 3)

	// Cut a selection holding a token, paste it at the end: the image moves with its character,
	// and the list follows the new order.
	lo := len("see ")
	field_move_cursor(f, lo, false)
	field_move_cursor(f, lo + 4 + len(" and"), true)
	sel := field_selected_text(f)
	plain := composer_inline_copy(sel)
	testing.expect(t, strings.contains(plain, a) && !inline_has_tok(plain), "the clipboard gets the path")
	_ = field_delete_selection(f)
	composer_inline_sync(&g_app)
	testing.expect_value(t, len(g_app.composer_attachments), 2)
	field_move_cursor(f, f.len, false)
	ii_type(composer_inline_paste(plain))
	composer_inline_sync(&g_app)
	testing.expect_value(t, len(g_app.composer_attachments), 3)
	testing.expect(t, g_app.composer_attachments[0] == b && g_app.composer_attachments[1] == a, "list follows the text")

	// Copying a token that is still in the text pastes its path, not a second image.
	field_move_cursor(f, 0, false)
	field_move_cursor(f, f.len, true)
	again := composer_inline_paste(composer_inline_copy(field_selected_text(f)))
	testing.expect(t, !inline_has_tok(again) && strings.contains(again, a))

	// Removing it from the strip (×) takes its place in the text too.
	before := strings.count(field_str(f), "\xf4\x8f")
	composer_remove_attachment(&g_app, 0)
	testing.expect_value(t, strings.count(field_str(f), "\xf4\x8f"), before - 1)
	testing.expect_value(t, len(g_app.composer_attachments), 2)
}

@(test)
test_inline_plain_paste_never_makes_a_token :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	context.allocator = runtime.default_allocator()
	ii_reset_composer()
	defer ii_reset_composer()
	// Text that happens to hold the private runes (another app, a crafted clipboard).
	hostile := fmt.tprintf("x%sy%sz", ii_tok(0x80), ii_tok(2))
	got := composer_inline_paste(hostile)
	testing.expect_value(t, got, "xyz")
	ii_type(hostile) // even if it got in some other way, the box drops what has no image
	composer_inline_sync(&g_app)
	testing.expect_value(t, field_str(&g_app.composer_field), "xyz")
	testing.expect_value(t, len(g_app.composer_attachments), 0)
}

// ── What the agent reads ─────────────────────────────────────────────────────

@(test)
test_inline_prompt_serialization :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	context.allocator = runtime.default_allocator() // g_app's lists outlive the test
	dir, derr := os.make_directory_temp("", "diri-inline-*", context.temp_allocator)
	if derr != nil do return
	defer os.remove_all(dir)
	a, b, notes := ii_files(t, dir)
	ii_reset_composer()
	defer ii_reset_composer()

	testing.expect(t, composer_add_attachment(&g_app, notes))
	ii_type("first ")
	testing.expect(t, composer_add_attachment(&g_app, b))
	ii_type(" then ")
	testing.expect(t, composer_add_attachment(&g_app, a))
	composer_inline_sync(&g_app)
	sent := composer_inline_export(&g_app, field_str(&g_app.composer_field))
	testing.expect_value(t, sent, "first [Image 1] then [Image 2]")
	atts := g_app.composer_attachments[:]
	testing.expect(t, atts[0] == b && atts[1] == a && atts[2] == notes, "placed images first, in text order")
	full := prompt_with_attachments(sent, atts)
	testing.expect_value(t, full, fmt.tprintf("first [Image 1] then [Image 2]\n\n[Attached files]\n1. %s\n2. %s\n3. %s", b, a, notes))

	// A queued prompt back in the box gets its images back in place.
	saved := make([]string, len(atts), context.temp_allocator)
	for p, i in atts do saved[i] = strings.clone(p, context.temp_allocator)
	composer_load_prompt(&g_app, sent, saved)
	composer_inline_sync(&g_app)
	testing.expect_value(t, composer_inline_export(&g_app, field_str(&g_app.composer_field)), sent)
	testing.expect_value(t, len(g_app.composer_attachments), 3)
}

// ── Sent messages ────────────────────────────────────────────────────────────

@(test)
test_inline_sent_message_text :: proc(t: ^testing.T) {
	atts := []string{"/x/a.png", "/x/notes.md", "/x/b.jpg"}
	m := Store_Message{from_user = true, text = "see [Image 1], [Image 2] and [Image 3] or [Image 9] [Image 01]", attachments = {}}
	defer delete(m.attachments)
	for a in atts do append(&m.attachments, a)

	// Older messages (no att_refs) draw their text exactly as typed.
	testing.expect_value(t, user_msg_display_text(&m), m.text)

	m.att_refs = ATT_REFS_V1
	got := user_msg_display_text(&m)
	want := fmt.tprintf("see %s, [Image 2] and %s or [Image 9] [Image 01]", ii_tok(1), ii_tok(3))
	testing.expect_value(t, got, want) // a file, an out-of-range number and "01" stay text
	testing.expect_value(t, inline_runes_to_text(got), m.text) // a copy from the chat reads as sent

	// Store round trip keeps the version; a message without it stays without.
	sb := strings.builder_make(context.temp_allocator)
	store_message_write_json(&sb, &m)
	testing.expect(t, strings.contains(strings.to_string(sb), `"att_refs":1`))
	m.att_refs = 0
	strings.builder_reset(&sb)
	store_message_write_json(&sb, &m)
	testing.expect(t, !strings.contains(strings.to_string(sb), "att_refs"), "additive: absent unless set")
}

// measure == draw: a token's advance counts in widths, wraps and bubble heights, so text with
// images never draws past what was measured.
@(test)
test_inline_measure_equals_draw :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !diri_os_headless_init(2.0, 1.0) do return
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	pt := f32(15)
	s := fmt.tprintf("look %s here %s ok", ii_tok(1), ii_tok(2))
	plain := measure_text("look  here  ok", pt, .Regular)
	w := measure_text(s, pt, .Regular)
	testing.expect(t, abs(w - (plain + 2 * inline_tok_adv(pt))) < 0.01, "each token adds its advance")
	dl := Draw_List{quads = quads, cap = qcap}
	drawn := draw_text(&dl, s, 10, 40, pt, Color{1, 1, 1, 1}, .Regular)
	testing.expect(t, abs(drawn - w) < 0.01, "draw returns the measured width")

	// Message box: the wrap counts the tokens, so a line of them breaks where the box does.
	row := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 30 {
		strings.write_string(&row, "ab ")
		strings.write_string(&row, ii_tok(INLINE_TOK_COMPOSER + i % 8))
		strings.write_byte(&row, ' ')
	}
	txt := strings.to_string(row)
	lines := make([dynamic]Composer_Wrapped_Line, 0, 8, context.temp_allocator)
	max_w := f32(300)
	composer_wrap_lines(txt, max_w, pt, &lines)
	testing.expect(t, len(lines) > 1)
	for ln in lines {
		seg := strings.trim_right(txt[ln.start:ln.end], " ")
		testing.expectf(t, measure_text(seg, pt, .Regular) <= max(40.0, max_w) + 0.01, "line fits: %v", measure_text(seg, pt, .Regular))
	}

	// Sent bubble: measured height == drawn height, with the attachments' images in place.
	th := theme_dark()
	m := Store_Message{from_user = true, att_refs = ATT_REFS_V1, text = "The header [Image 1] is cut off and the footer in [Image 2] too, and this sentence runs long enough to wrap twice in a narrow bubble."}
	append(&m.attachments, "/x/a.png", "/x/b.png")
	defer delete(m.attachments)
	disp := user_msg_display_text(&m)
	for wrap_w in ([?]f32{120, 180, 260, 400}) {
		_, mh := user_text_measure(disp, wrap_w, 14, 20)
		dl2 := Draw_List{quads = quads, cap = qcap}
		ctx := inline_ctx_set(inline_ctx_make(&th, m.attachments[:]))
		_, dh := user_text_layout(&dl2, disp, 0, 0, wrap_w, 14, 20, th.text, &th)
		inline_ctx_restore(ctx)
		testing.expectf(t, mh == dh, "bubble at %v: measured %v, drawn %v", wrap_w, mh, dh)
		for q in dl2.quads[:dl2.count] {
			if q.kind == 0 && q.w > 0 do testing.expectf(t, q.x + q.w <= wrap_w + 0.5, "nothing past the wrap width at %v (%v)", wrap_w, q.x + q.w)
		}
	}
}
