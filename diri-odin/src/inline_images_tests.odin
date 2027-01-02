package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "core:encoding/json"
import "../sysport/posix"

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

ii_clip_begin :: proc() {
	sync.mutex_lock(&g_clip_test_mu)
	diri_os_clipboard_use_private(true)
}

ii_clip_end :: proc() {
	inline_clip_clear()
	diri_os_clipboard_use_private(false)
	sync.mutex_unlock(&g_clip_test_mu)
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

	// Pointer on a strip thumbnail: its token lights up and its sibling dims.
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
		for theme in ([2]string{"dark", "light"}) {
			if theme == "light" do toggle_dark_mode(&g_app)
			ii_settle()
			testing.expect(t, g_cinline.hover_key >= INLINE_TOK_COMPOSER, "hovering a strip thumbnail links it")
			ii_shot(fmt.tprintf("composer-hover-strip-%s", theme))
		}
		toggle_dark_mode(&g_app) // back to dark
		g_ii.mx, g_ii.my = II_W * 0.5, 80
	}

	// Many attachments (>8): wraps cleanly across rows, scrolls past 3 rows, and renders cleanly.
	ii_reset_composer()
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	ii_type("Compare these screenshots and configs ")
	_ = composer_add_attachment(&g_app, img1)
	_ = composer_add_attachment(&g_app, img2)
	for fi in 0 ..< 16 {
		fp := fmt.tprintf("%s/att-file-%02d.txt", home, fi + 1)
		_ = os.write_entire_file(fp, transmute([]u8)string("x"))
		testing.expect(t, composer_add_attachment(&g_app, fp, false), "must attach >8 files cleanly")
	}
	testing.expect_value(t, len(g_app.composer_attachments), 18)
	g_app.composer_att_scroll_y = 0
	ii_settle()
	testing.expect(t, g_app.composer_att_hit.max_scroll_y > 0.5, "18 attachments must wrap past 3 rows and scroll")
	ii_shot("composer-many-att-dark")
	toggle_dark_mode(&g_app)
	ii_settle()
	ii_shot("composer-many-att-light")
	toggle_dark_mode(&g_app)
	// Scroll to bottom and verify remove hits track real attachment indices (>0).
	g_app.composer_att_scroll_y = g_app.composer_att_hit.max_scroll_y
	ii_settle()
	testing.expect(t, g_app.composer_att_hit.count > 0 && g_app.composer_att_hit.att_indices[g_app.composer_att_hit.count - 1] == 17, "bottom scrolled hit must map to last attachment")
	ii_shot("composer-many-att-scrolled-dark")

	// The sent message: numbered thumbnails above + quiet inline anchors in the bubble.
	ii_reset_composer()
	ii_settle()
	ii_shot("sent-dark")
	toggle_dark_mode(&g_app)
	ii_settle()
	ii_shot("sent-light")
	toggle_dark_mode(&g_app)

	// Bidirectional hover linking on the sent message: hovering anchor 2 highlights thumbnail 2
	// and dims thumbnail 1.
	testing.expect(t, g_sinline.prev_n >= 4, "sent thumbnails and inline anchors recorded for hover linking")
	if g_sinline.prev_n >= 4 {
		// Find the second inline anchor (drawn after the two thumbnails).
		anc := g_sinline.prev[g_sinline.prev_n - 1].r
		for theme in ([2]string{"dark", "light"}) {
			if theme == "light" do toggle_dark_mode(&g_app)
			g_ii.mx, g_ii.my = anc.x + anc.w * 0.5, anc.y + anc.h * 0.5
			ii_settle()
			testing.expect_value(t, g_sinline.hover_idx, 2)
			ii_shot(fmt.tprintf("sent-hover-%s", theme))
		}
		toggle_dark_mode(&g_app)
		g_ii.mx, g_ii.my = II_W * 0.5, 80
		ii_settle()
	}

	// The message's Copy button and a paste after switching conversations.
	ii_clip_begin()
	defer ii_clip_end()
	msg_actions_run(&g_app, .Copy, 0)
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-other" do select_agent(&g_app, ai)
	testing.expect_value(t, app_active_thread_id(&g_app), "t-other")
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	ii_frame([]Event{{kind = .Key_Down, key = .V, mods = MOD_CMD}})
	ii_settle()
	testing.expect_value(t, len(g_app.composer_attachments), 2)
	testing.expect_value(t, g_cinline.prev_n, 2)
	ii_shot("pasted-message")
	ii_reset_composer()

	// The same message in a split pane.
	g_ii.mx, g_ii.my = 10, 10 // keep pointer off the split thumbnails for a clean resting shot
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
	ii_clip_begin()
	defer ii_clip_end()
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
	testing.expect(t, composer_add_attachment(&g_app, notes, false)) // listed, no place in the text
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
	testing.expect_value(t, field_str(f)[:len("see and ")], "see and ") // one space stays where the image was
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

	testing.expect(t, composer_add_attachment(&g_app, notes, false))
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

// ── Removing an image, end to end ────────────────────────────────────────────
//
// For each way an image leaves a draft (× on its strip thumbnail, Backspace or Delete at its
// token, undo then redo of that) and for undoing a removal: the draft text, the attachment list
// and the drawn strip agree; then the real submit goes over a pipe into a real Daemon, whose fake
// `claude` records what the agent was given. Checked: the send line, the daemon's stored message,
// the GUI's echo of it, and the agent's prompt ("[Image N]" and the numbered list).

@(private = "file")
II_FAKE_CLAUDE :: `#!/bin/bash
{ printf 'ARGV'; printf ' %s' "$@"; echo; } >> "@D@/agent.txt"
read -r first
printf 'STDIN %s\n' "$first" >> "@D@/agent.txt"
echo '@@END@@' >> "@D@/agent.txt"
echo '{"type":"system","subtype":"init","session_id":"sess-ii"}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"sess-ii"}'
`

Ii_Removal :: enum {
	None,          // nothing removed: the baseline
	Strip_X,       // × on the strip thumbnail (the click calls composer_remove_attachment)
	Backspace,     // caret after the token
	Delete,        // caret before the token; submitted with no frame in between
	Undo,          // Backspace, then ⌘Z: it comes back
	Undo_Redo,     // Backspace, ⌘Z, ⌘⇧Z: gone again
}

// What the agent was given for send `n` (argv and the first stdin line), JSON escapes undone.
@(private = "file")
ii_agent_input :: proc(path: string, n: int) -> string {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < 10_000 {
		data, err := os.read_entire_file_from_path(path, context.temp_allocator)
		if err == nil {
			runs := strings.split(string(data), "@@END@@\n", context.temp_allocator)
			if len(runs) > n + 1 || (len(runs) == n + 1 && strings.has_suffix(string(data), "@@END@@\n")) {
				r := runs[n]
				r, _ = strings.replace_all(r, `\n`, "\n", context.temp_allocator)
				r, _ = strings.replace_all(r, `\/`, "/", context.temp_allocator)
				return r
			}
		}
		time.sleep(5 * time.Millisecond)
	}
	return ""
}

@(private = "file")
ii_tokens :: proc(s: string) -> (keys: [dynamic]int) {
	keys = make([dynamic]int, 0, 4, context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		if k, ok := inline_tok_at(s, i); ok {
			append(&keys, k)
			i += 3
		}
	}
	return
}

@(test)
test_inline_removed_image_is_gone_end_to_end :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_cinline and the agent bin override are app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	dir, derr := os.make_directory_temp("", "diri-inline-e2e-*", context.allocator)
	if derr != nil do return
	defer {os.remove_all(dir); delete(dir)}
	img_a := fmt.aprintf("%s/a.png", dir)
	img_b := fmt.aprintf("%s/b.png", dir)
	img_c := fmt.aprintf("%s/c.png", dir)
	defer {delete(img_a); delete(img_b); delete(img_c)}
	for p in ([3]string{img_a, img_b, img_c}) do _ = os.write_entire_file(p, []u8{1, 2, 3})
	script := fmt.tprintf("%s/claude", dir)
	body, _ := strings.replace_all(II_FAKE_CLAUDE, "@D@", dir, context.temp_allocator)
	_ = os.write_entire_file(script, body)
	_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	g_ask_agent_bin_override[.Claude] = fmt.aprintf("%s", script)
	defer {delete(g_ask_agent_bin_override[.Claude]); g_ask_agent_bin_override[.Claude] = ""}
	headless := diri_os_headless_init(2.0, 1.0)
	qcap: i32
	quads := headless ? diri_os_headless_quad_buf(&qcap) : nil

	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.notes_hydrated = true
	app.active_agent = -1
	app.prev_active_agent = -1
	app.split_vis.resizing_div = -1
	defer daemon_client_destroy(&app.client)
	defer composer_clear_attachments(app)
	defer delete(app.composer_attachments)
	daemon_client_init(&app.client, "", "", "")
	fds: [2]posix.FD
	testing.expect(t, posix.pipe(&fds) == .OK)
	defer posix.close(fds[0])
	app.client.fd = i32(fds[1])
	_ = posix.fcntl(fds[0], .SETFL, posix.fcntl(fds[0], .GETFL) | posix.O_NONBLOCK)
	_ = daemon_client_apply_line(&app.client, fmt.tprintf(`{{"ev":"state","state":{{"version":1,"prefs":{{"onboarding_completed":true}},"groups":[{{"name":"proj","path":"%s"}}],"threads":[]}}}}`, dir))
	sync_app_from_daemon(app)

	d: Daemon
	d.listen_fd = -1
	d.state_path = fmt.aprintf("%s/state.json", dir)
	store_state_init(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("proj"), path = strings.clone(dir)})
	defer {
		for &j in d.jobs {
			if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
			daemon_job_destroy(&j)
		}
		delete(d.jobs)
		delete(d.reap_pids); delete(d.reap_hard)
		for &tj in d.title_jobs do daemon_title_job_destroy(&tj)
		delete(d.title_jobs)
		for &u in d.closed_undo do store_thread_destroy(&u.thread)
		delete(d.closed_undo)
		store_state_destroy(&d.state)
		delete(d.state_path)
	}

	read_send :: proc(fd: posix.FD) -> string {
		buf: [65536]u8
		acc := strings.builder_make(context.temp_allocator)
		for {
			n := posix.read(fd, raw_data(buf[:]), len(buf))
			if n <= 0 do break
			strings.write_bytes(&acc, buf[:n])
		}
		for ln in strings.split_lines(strings.to_string(acc), context.temp_allocator) do if strings.contains(ln, `"op":"send"`) do return ln
		return ""
	}
	pump :: proc(d: ^Daemon) {
		start := time.tick_now()
		for len(d.jobs) > 0 && time.duration_milliseconds(time.tick_since(start)) < 20_000 {
			ji := 0
			for ji < len(d.jobs) {
				daemon_drain_job_pipes(d, &d.jobs[ji])
				if !d.jobs[ji].exited {
					ec: i32 = 0
					if diri_proc_wait_nonblock(d.jobs[ji].pid, &ec) != 0 {
						d.jobs[ji].exited = true
						d.jobs[ji].exit_code = ec
						daemon_drain_job_pipes(d, &d.jobs[ji])
					}
				}
				if d.jobs[ji].exited && d.jobs[ji].stdout_fd < 0 {
					_ = daemon_finish_job(d, &d.jobs[ji])
					daemon_job_destroy(&d.jobs[ji])
					ordered_remove(&d.jobs, ji)
				} else {
					ji += 1
				}
			}
			time.sleep(5 * time.Millisecond)
		}
	}

	th := theme_dark()
	paths := [3]string{img_a, img_b, img_c}
	path_of :: proc(paths: [3]string, letter: u8) -> string { return paths[letter - 'A'] }
	STD :: "look {A} here, {B} there and {C} last"
	STD_SENT :: "look [Image 1] here, [Image 2] there and [Image 3] last"
	STD_GONE :: "look [Image 1] here, there and [Image 2] last" // one space where B was
	cases := [?]struct {
		draft:  string, // {A} {B} {C}: an image pasted at the caret there
		remove: u8,
		mode:   Ii_Removal,
		sent:   string, // the prompt that goes out
		keep:   string, // the images sent, in order
	}{
		{STD, 'B', .None, STD_SENT, "ABC"},
		{STD, 'B', .Strip_X, STD_GONE, "AC"},
		{STD, 'B', .Backspace, STD_GONE, "AC"},
		{STD, 'B', .Delete, STD_GONE, "AC"},
		{STD, 'B', .Undo, STD_SENT, "ABC"},
		{STD, 'B', .Undo_Redo, STD_GONE, "AC"},
		// Start of a line, end of a line (the newline stays), before a comma, and a double space
		// the person typed elsewhere that must stay.
		{"{A} look here, {B} there", 'A', .Backspace, "look here, [Image 1] there", "B"},
		{"look at {B}\nthen {A}", 'B', .Delete, "look at\nthen [Image 1]", "A"},
		{"look at {A}, then {B} there", 'A', .Strip_X, "look at, then [Image 1] there", "B"},
		{"keep  this {A} and  that {B}", 'A', .Backspace, "keep  this and  that [Image 1]", "B"},
	}
	for c, run in cases {
		mode := c.mode
		tag := fmt.tprintf("%v %q", mode, c.draft)
		f := &app.composer_field
		start_new_chat_home(app, 0)
		composer_clear_attachments(app)
		field_clear(f)
		h := field_history_for(f, 0x2E2E + i64(run))
		now := f64(run) * 100
		step :: proc(h: ^Field_History, now: ^f64) {now^ += 10; field_history_sync(h, now^)} // the app syncs before every event

		// Typed, with each image pasted at the caret.
		rest := c.draft
		for len(rest) > 0 {
			k := strings.index(rest, "{")
			if k < 0 || k + 2 >= len(rest) {
				_ = field_append_text(f, rest, true)
				break
			}
			if k > 0 do _ = field_append_text(f, rest[:k], true)
			step(h, &now)
			testing.expect(t, composer_add_attachment(app, path_of(paths, rest[k + 1])), tag)
			step(h, &now)
			rest = rest[k + 3:]
		}
		step(h, &now)
		composer_inline_sync(app)
		before := strings.clone(field_str(f), context.temp_allocator)
		gone := path_of(paths, c.remove)
		tok_at := -1
		for i := 0; i < len(before); i += 1 {
			if k, ok := inline_tok_at(before, i); ok && inline_tok_path(k) == gone do tok_at = i
		}
		testing.expect(t, tok_at >= 0, tag)

		caret_before := 0
		switch mode {
		case .None:
		case .Strip_X:
			for a, i in app.composer_attachments do if a == gone { composer_remove_attachment(app, i); break }
		case .Backspace, .Undo, .Undo_Redo:
			field_move_cursor(f, tok_at + 4, false)
			step(h, &now)
			caret_before = f.cursor
			_ = field_handle_event(f, Event{kind = .Key_Down, key = .Backspace})
			composer_inline_sync(app) // the next frame
			step(h, &now)
			if mode != .Backspace {
				testing.expect(t, field_history_undo(h, now + 1), tag)
				composer_inline_sync(app)
				testing.expectf(t, field_str(f) == before, "%s: undo gives back the exact text", tag)
				testing.expectf(t, f.cursor == caret_before, "%s: and the caret (%d, want %d)", tag, f.cursor, caret_before)
				step(h, &now)
			}
			if mode == .Undo_Redo {
				testing.expect(t, field_history_redo(h, now + 1), tag)
				composer_inline_sync(app)
				step(h, &now)
			}
		case .Delete:
			field_move_cursor(f, tok_at, false)
			_ = field_handle_event(f, Event{kind = .Key_Down, key = .Delete}) // then Enter in the same batch: no frame to sync
		}
		removed := mode != .None && mode != .Undo
		want := make([dynamic]string, 0, 3, context.temp_allocator)
		for i in 0 ..< len(c.keep) do append(&want, path_of(paths, c.keep[i]))

		// 1. The draft: tokens, the list and the drawn strip line up (token N = attachment N = strip N).
		if mode != .Delete {
			toks := ii_tokens(field_str(f))
			testing.expectf(t, len(toks) == len(want), "%s: %d tokens in the text", tag, len(toks))
			testing.expectf(t, len(app.composer_attachments) == len(want), "%s: %d attachments", tag, len(app.composer_attachments))
			for p, i in want {
				if i < len(app.composer_attachments) do testing.expectf(t, app.composer_attachments[i] == p, "%s: attachment %d is %s", tag, i + 1, app.composer_attachments[i])
				if i < len(toks) do testing.expectf(t, inline_tok_path(toks[i]) == p, "%s: token %d shows %s", tag, i + 1, inline_tok_path(toks[i]))
			}
			if removed do testing.expectf(t, composer_inline_key_for(gone) < 0, "%s: the removed image has no place left", tag)
			if headless {
				dl := Draw_List{quads = quads, cap = qcap}
				hit: Composer_Attachment_Hit
				ime: [4]f32
				g_cinline.hit_n = 0
				ctx := inline_ctx_set(inline_ctx_make(&th))
				_, _, _, _ = draw_ff_input_message(&dl, Rect{0, 0, 900, 160}, f, "", "Claude Opus 5.5", .Claude, false, true, false, 1, &th, .Default, -1, -1, false, &ime, app.composer_attachments[:], &hit)
				inline_ctx_restore(ctx)
				testing.expectf(t, hit.count == len(want), "%s: strip draws %d thumbnails", tag, hit.count)
				testing.expectf(t, g_cinline.hit_n == len(want), "%s: text draws %d images", tag, g_cinline.hit_n)
				g_cinline.hit_n = 0
			}
		}

		// 2. Submit for real: the send line the daemon gets.
		submit_prompt(app, field_str(f))
		testing.expectf(t, len(app.composer_attachments) == 0 && f.len == 0, "%s: the box empties", tag)
		line := read_send(fds[0])
		if !testing.expectf(t, len(line) > 0, "%s: a send went out", tag) do continue
		v, jerr := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if !testing.expect(t, jerr == nil, tag) do continue
		obj := v.(json.Object)
		prompt := json_obj_str(obj, "prompt", "")
		atts := daemon_extract_attachments(obj)
		want_prompt := c.sent
		testing.expectf(t, prompt == want_prompt, "%s: prompt %q", tag, prompt)
		testing.expectf(t, len(atts) == len(want), "%s: %d attachments sent", tag, len(atts))
		for p, i in want do if i < len(atts) do testing.expectf(t, atts[i] == p, "%s: sent attachment %d is %s", tag, i + 1, atts[i])
		for a in atts do if removed do testing.expectf(t, a != gone, "%s: the removed image is not sent", tag)

		// 3. The daemon's stored message, and the GUI's copy from its echo.
		daemon_handle_client_line(&d, -1, line)
		live := app_active_store_thread(app)
		tid := live != nil ? strings.clone(live.id, context.temp_allocator) : ""
		ti := store_find_thread(&d.state, tid)
		if !testing.expectf(t, ti >= 0, "%s: the daemon has the chat", tag) do continue
		um := &d.state.threads[ti].messages[0]
		testing.expectf(t, um.from_user && um.text == want_prompt && um.att_refs == ATT_REFS_V2, "%s: stored %q (%d)", tag, um.text, um.att_refs)
		testing.expectf(t, len(um.attachments) == len(want), "%s: %d stored attachments", tag, len(um.attachments))
		for p, i in want do if i < len(um.attachments) do testing.expectf(t, um.attachments[i] == p, "%s: stored attachment %d", tag, i + 1)
		_ = daemon_client_apply_line(&app.client, daemon_build_state_event(&d))
		sync_app_from_daemon(app)
		if ci := store_find_thread(&app.client.state, tid); testing.expectf(t, ci >= 0, "%s: echo", tag) {
			gm := &app.client.state.threads[ci].messages[0]
			disp := user_msg_display_text(gm)
			toks := ii_tokens(disp)
			testing.expectf(t, len(toks) == len(want), "%s: the bubble draws %d images", tag, len(toks))
			for k, i in toks do testing.expectf(t, k == i + 1 && i < len(gm.attachments) && gm.attachments[i] == want[i], "%s: bubble image %d is attachment %d", tag, i + 1, k)
		}

		// 4. What the agent was given.
		pump(&d)
		got := ii_agent_input(fmt.tprintf("%s/agent.txt", dir), run)
		want_full := prompt_with_attachments(want_prompt, want[:])
		testing.expectf(t, strings.contains(got, want_full), "%s: the agent reads %q", tag, got)
		testing.expectf(t, removed != strings.contains(got, gone), "%s: the removed image in the agent's input: %v", tag, strings.contains(got, gone))
		if removed {
			n := len(want) + 1
			testing.expectf(t, !strings.contains(got, fmt.tprintf("[Image %d]", n)) && !strings.contains(got, fmt.tprintf("\n%d. ", n)), "%s: nothing numbered %d", tag, n)
		}
	}
}

// Every way an image leaves the text keeps one space where it was, and undo gives back the exact
// text (spaces included) with the caret where it was.
@(test)
test_inline_removal_keeps_single_spaces :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	ii_clip_begin()
	defer ii_clip_end()
	context.allocator = runtime.default_allocator()
	dir, derr := os.make_directory_temp("", "diri-inline-*", context.temp_allocator)
	if derr != nil do return
	defer os.remove_all(dir)
	paths := [3]string{fmt.tprintf("%s/a.png", dir), fmt.tprintf("%s/b.png", dir), fmt.tprintf("%s/c.png", dir)}
	for p in paths do _ = os.write_entire_file(p, []u8{1, 2, 3})
	ii_reset_composer()
	defer ii_reset_composer()
	f := &g_app.composer_field

	How :: enum {Backspace, Delete, Strip_X, Select_Delete, Word_Back, Cut}
	drafts := [?]struct {
		draft:  string,
		remove: u8,
		after:  string, // as it would be sent
		caret:  string, // the caret sits right before this ("" = the end)
	}{
		{"look {A} here, {B} there and {C} last", 'B', "look [Image 1] here, there and [Image 2] last", "there and"},
		{"{A} look here, {B} there", 'A', "look here, [Image 1] there", "look here"},
		{"look at {B}\nthen {A}", 'B', "look at\nthen [Image 1]", "\nthen"},
		{"look at {A}, then {B} there", 'A', "look at, then [Image 1] there", ", then"},
		{"keep  this {A} and  that {B}", 'A', "keep  this and  that [Image 1]", "and  that"},
		{"two  spaces {A}  kept", 'A', "two  spaces  kept", " kept"}, // only one of the spaces at the image goes
	}
	for d, di in drafts {
		for how in How {
			tag := fmt.tprintf("%v %q", how, d.draft)
			ii_reset_composer()
			h := field_history_for(f, 0x7171 + i64(di) * 10 + i64(how))
			now := f64(0)
			rest := d.draft
			for len(rest) > 0 {
				k := strings.index(rest, "{")
				if k < 0 { ii_type(rest); break }
				if k > 0 do ii_type(rest[:k])
				_ = composer_add_attachment(&g_app, paths[rest[k + 1] - 'A'])
				rest = rest[k + 3:]
			}
			composer_inline_sync(&g_app)
			gone := paths[d.remove - 'A']
			at := -1
			s := field_str(f)
			for i := 0; i < len(s); i += 1 do if k, ok := inline_tok_at(s, i); ok && inline_tok_path(k) == gone do at = i
			before := strings.clone(s, context.temp_allocator)
			field_move_cursor(f, how == .Delete ? at : at + 4, false)
			if how == .Select_Delete || how == .Cut do field_move_cursor(f, at, true) // the image alone, selected
			caret := f.cursor
			now += 10
			field_history_sync(h, now)
			switch how {
			case .Backspace, .Select_Delete:
				_ = field_handle_event(f, Event{kind = .Key_Down, key = .Backspace})
			case .Delete:
				_ = field_handle_event(f, Event{kind = .Key_Down, key = .Delete})
			case .Word_Back:
				_ = field_handle_event(f, Event{kind = .Key_Down, key = .Backspace, mods = MOD_ALT})
			case .Cut:
				_ = composer_inline_copy(field_selected_text(f))
				_ = field_delete_selection(f)
			case .Strip_X:
				for a, i in g_app.composer_attachments do if a == gone { composer_remove_attachment(&g_app, i); break }
			}
			composer_inline_sync(&g_app)
			now += 10
			field_history_sync(h, now)
			got := composer_inline_export(&g_app, field_str(f))
			testing.expectf(t, got == d.after, "%s: %q", tag, got)
			if how != .Strip_X { // × leaves the caret where it was typing
				want_caret := len(d.caret) > 0 ? strings.index(field_str(f), d.caret) : f.len
				testing.expectf(t, f.cursor == want_caret, "%s: caret %d, want %d", tag, f.cursor, want_caret)
			}
			testing.expect(t, field_history_undo(h, now + 1), tag)
			composer_inline_sync(&g_app)
			testing.expectf(t, field_str(f) == before, "%s: undo gives back %q", tag, composer_inline_export(&g_app, field_str(f)))
			if how != .Strip_X do testing.expectf(t, f.cursor == caret, "%s: undo caret %d, want %d", tag, f.cursor, caret)
			testing.expectf(t, composer_inline_key_for(gone) >= 0, "%s: undo puts the image back", tag)
			testing.expect(t, field_history_redo(h, now + 2), tag)
			composer_inline_sync(&g_app)
			testing.expectf(t, composer_inline_export(&g_app, field_str(f)) == d.after, "%s: redo", tag)
		}
	}
}

// ── Review bug-fix regressions & Variant C sent hover linking ────────────────

@(test)
test_inline_home_draft_round_trip :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	dir, derr := os.make_directory_temp("", "diri-inline-hd-*", context.temp_allocator)
	if derr != nil do return
	defer os.remove_all(dir)
	a, b, notes := ii_files(t, dir)

	app := new(App_State)
	defer {
		composer_clear_attachments(app)
		delete(app.composer_attachments)
		free(app)
	}
	app.locale = .EN
	app.group_count = 2
	for g in 0 ..< 2 {
		app.groups[g] = Sidebar_Group{name_len = 1, path_len = 2}
		app.groups[g].name_buf[0] = u8('A' + g)
		copy(app.groups[g].path_buf[:], g == 0 ? "/a" : "/b")
	}
	app.agent_count = 2
	for i in 0 ..< 2 {
		app.agents[i] = Agent_Thread{group = i, id_len = 2, title_len = 2, sort_ts = 100 - i64(i)}
		app.agents[i].id_buf[0] = 't'
		app.agents[i].id_buf[1] = u8('0' + i)
		app.agents[i].title_buf[0] = 's'
		app.agents[i].title_buf[1] = u8('0' + i)
	}
	app.notes_hydrated = true
	app.active_agent = 0
	app.prev_active_agent = -1
	app.split_vis.resizing_div = -1
	ws_set(app.launchers.mru_ids[0][:], &app.launchers.mru_lens[0], "gui:chat")
	app.launchers.mru_count = 1

	// Start Home draft on project A with two inline images + a plain file attachment.
	start_new_chat_home(app, 0)
	_ = field_append_text(&app.composer_field, "compare ", true)
	testing.expect(t, composer_add_attachment(app, a))
	_ = field_append_text(&app.composer_field, " with ", true)
	testing.expect(t, composer_add_attachment(app, b))
	testing.expect(t, composer_add_attachment(app, notes, false))
	_ = field_append_text(&app.composer_field, "\nsecond line with ", true)
	home_draft_frame_sync(app)

	di := home_draft_find(app, 0)
	testing.expect(t, di >= 0)
	lbl := home_draft_label(app, di)
	testing.expect(t, !inline_has_tok(lbl), "home_draft_label must never leak raw PUA tokens")
	testing.expect_value(t, lbl, "compare [Image 1] with [Image 2]")

	facts := rc_facts_for_draft(app, di)
	testing.expect(t, !inline_has_tok(facts.title), "row_card draft title must never leak PUA tokens")
	testing.expect(t, !inline_has_tok(facts.preview), "row_card draft preview must never leak PUA tokens")
	testing.expect_value(t, facts.title, "compare [Image 1] with [Image 2]")
	testing.expect_value(t, facts.preview, "second line with")

	// Switch away to a session: composer text and attachments leave the session composer.
	select_agent(app, 1)
	testing.expect_value(t, app.composer_field.len, 0)
	testing.expect_value(t, len(app.composer_attachments), 0)

	// Switch to project B's brand-new draft: must NOT inherit project A's images.
	start_new_chat_home(app, 1)
	testing.expect_value(t, app.composer_field.len, 0)
	testing.expect_value(t, len(app.composer_attachments), 0)

	// Switch back to project A's draft: inline tokens and all attachments round-trip cleanly.
	start_new_chat_home(app, 0)
	composer_inline_sync(app)
	testing.expect_value(t, len(app.composer_attachments), 3)
	testing.expect_value(t, app.composer_attachments[0], a)
	testing.expect_value(t, app.composer_attachments[1], b)
	testing.expect_value(t, app.composer_attachments[2], notes)
	testing.expect(t, inline_has_tok(field_str(&app.composer_field)), "inline anchors restored as tokens")
	testing.expect_value(t, composer_inline_export(app, field_str(&app.composer_field)), "compare [Image 1] with [Image 2]\nsecond line with ")

	// JSON persistence round-trip preserves attachments and exported text (no PUA bytes).
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '{')
	strings.write_string(&sb, `"version":1`)
	home_draft_write_json(app, &sb)
	strings.write_byte(&sb, '}')
	raw_json := strings.to_string(sb)
	testing.expect(t, !inline_has_tok(raw_json), "layout.json draft must never write raw PUA tokens")
	parsed, perr := json.parse(transmute([]u8)raw_json, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	if root, ok := parsed.(json.Object); ok {
		app.home_drafts = {}
		home_draft_read_json(app, root)
		di2 := home_draft_find(app, 0)
		testing.expect(t, di2 >= 0)
		testing.expect_value(t, app.home_drafts.d[di2].att_count, 3)
		testing.expect_value(t, home_draft_label(app, di2), "compare [Image 1] with [Image 2]")
	}
}

@(test)
test_inline_selection_toolbar_exports_refs :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	ii_clip_begin()
	defer ii_clip_end()
	defer edit_history_reset_all()
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	app := new(App_State)
	defer free(app)
	composer_quotes_clear()
	defer composer_quotes_clear()

	th := theme_dark()
	m := Store_Message{from_user = true, att_refs = ATT_REFS_V1, text = "check [Image 1] please"}
	dir, err := os.make_directory_temp("", "diri-selection-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	a, b, _ := ii_files(t, dir)
	append(&m.attachments, a, b)
	defer delete(m.attachments)
	disp := user_msg_display_text(&m)
	testing.expect(t, inline_has_tok(disp))

	quads := make([]Quad, 256, context.temp_allocator)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	ictx := inline_ctx_set(inline_ctx_make(&th, m.attachments[:], ZOOM_KEY_CHAT | u64(1) << 8))
	_, _ = user_text_layout(&dl, disp, 10, 10, 400, 14, 20, th.text, &th, &app.words_wi, &app.words_sel)
	inline_ctx_restore(ictx)
	testing.expect(t, app.words_wi.run_count > 0)

	// Select across the entire line containing the inline anchor token.
	app.words_sel = Words_Selection{active = true, ax = 0, ay = 10, fx = 500, fy = 28}
	raw_sel := words_extract_selected_text(&app.words_wi, &app.words_sel, context.temp_allocator)
	testing.expect(t, inline_has_tok(raw_sel), "selection spans the PUA token")

	// Floating selection toolbar Quote must convert PUA runes to "[Image 1]".
	msg_actions_run(app, .Sel_Quote, -1)
	quoted := composer_inline_export(app, field_str(&app.composer_field))
	testing.expect(t, !inline_has_tok(quoted), "Sel_Quote must never leak raw PUA runes")
	testing.expect(t, strings.contains(quoted, "[Image 1]"), "Sel_Quote exports [Image 1]")

	// Floating selection toolbar Copy must also convert PUA runes to "[Image 1]".
	app.words_sel = Words_Selection{active = true, ax = 0, ay = 10, fx = 500, fy = 28}
	msg_actions_run(app, .Sel_Copy, -1)
	cbuf: [256]u8
	cn := int(diri_os_clipboard_get(raw_data(cbuf[:]), i32(len(cbuf))))
	if cn > 0 {
		copied := string(cbuf[:cn])
		testing.expect(t, !inline_has_tok(copied), "Sel_Copy must never leak raw PUA runes")
		testing.expect(t, strings.contains(copied, "[Image 1]"), "Sel_Copy exports [Image 1]")
	}
	ii_reset_composer()
	defer ii_reset_composer()
	ii_type(composer_inline_paste(string(cbuf[:cn])))
	composer_inline_sync(&g_app)
	if testing.expect_value(t, len(g_app.composer_attachments), 1) {
		testing.expect_value(t, g_app.composer_attachments[0], a)
	}

	// Both bubbles number their first image 1. A keyboard copy across the two
	// must keep the paths distinct and renumber in selection order.
	ii_reset_composer()
	ictx = inline_ctx_set(inline_ctx_make(&th, m.attachments[1:], ZOOM_KEY_CHAT | u64(2) << 8))
	_, _ = user_text_layout(&dl, disp, 10, 40, 400, 14, 20, th.text, &th, &app.words_wi, &app.words_sel)
	inline_ctx_restore(ictx)
	app.words_sel = Words_Selection{active = true, ax = 0, ay = 10, fx = 500, fy = 58}
	testing.expect(t, edit_dispatch(app, .Copy, {}).handled)
	cn = int(diri_os_clipboard_get(raw_data(cbuf[:]), i32(len(cbuf))))
	ii_type(composer_inline_paste(string(cbuf[:cn])))
	composer_inline_sync(&g_app)
	if testing.expect_value(t, len(g_app.composer_attachments), 2) {
		testing.expect_value(t, g_app.composer_attachments[0], a)
		testing.expect_value(t, g_app.composer_attachments[1], b)
	}
}

@(test)
test_inline_zoom_guard_skips_zero_key :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	th := theme_dark()
	atts := make([]string, 1, context.temp_allocator)
	atts[0] = "/tmp/example.png"
	tok_text := fmt.tprintf("look %s here", ii_tok(1))
	quads := make([]Quad, 256, context.temp_allocator)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}

	// zoom_key == 0 (canvas mini-cards, flying home-send bubble): never register zoom hitboxes or sent hover hits.
	g_zoom.cur_n = 0
	g_sinline.cur_n = 0
	ctx0 := inline_ctx_set(inline_ctx_make(&th, atts[:], 0))
	_ = draw_text(&dl, tok_text, 20, 40, 14.5, th.text, .Regular)
	inline_ctx_restore(ctx0)
	testing.expect_value(t, g_zoom.cur_n, 0)
	testing.expect_value(t, g_sinline.cur_n, 0)

	// Non-zero zoom_key (real chat / split pane): registers both zoom hitbox and sent hover target.
	msg_key := ZOOM_KEY_CHAT | u64(3) << 8
	ctx1 := inline_ctx_set(inline_ctx_make(&th, atts[:], msg_key))
	_ = draw_text(&dl, tok_text, 20, 40, 14.5, th.text, .Regular)
	inline_ctx_restore(ctx1)
	testing.expect_value(t, g_zoom.cur_n, 1)
	testing.expect_value(t, g_sinline.cur_n, 1)
	testing.expect_value(t, g_zoom.cur[0].key, msg_key | u64(0x41))
	g_zoom.cur_n = 0
	g_sinline.cur_n = 0
}

@(test)
test_inline_sent_hover_linking_and_ref_mask :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)

	atts := [3]string{"/a.png", "/b.jpg", "/notes.md"}
	// Only placed images set bits; files and unreferenced images stay 0.
	testing.expect_value(t, inline_ref_mask("plain text", atts[:]), u128(0))
	testing.expect_value(t, inline_ref_mask("see [Image 1] and [Image 3]", atts[:]), u128(1))
	testing.expect_value(t, inline_ref_mask("see [Image 2] then [Image 1]", atts[:]), u128(3))
	// Indices beyond 32 also set bits cleanly.
	many: [40]string
	for i in 0 ..< 40 do many[i] = "/img.png"
	testing.expect_value(t, inline_ref_mask("check [Image 35]", many[:]), u128(1) << 34)

	// Bidirectional hover state across two messages: hovering msg A's anchor 2 links A:2, dims A:1, leaves B alone.
	g_sinline = {}
	dl := Draw_List{}
	msg_a := ZOOM_KEY_CHAT | u64(1) << 8
	msg_b := ZOOM_KEY_CHAT | u64(2) << 8
	sent_inline_record(&dl, Rect{10, 10, 64, 64}, msg_a, 1)
	sent_inline_record(&dl, Rect{82, 10, 64, 64}, msg_a, 2)
	sent_inline_record(&dl, Rect{10, 120, 20, 18}, msg_a, 2)
	sent_inline_record(&dl, Rect{10, 200, 64, 64}, msg_b, 1)

	sent_inline_frame(20, 129, false) // over msg A's inline anchor 2
	testing.expect(t, sent_inline_is_linked(msg_a, 2))
	testing.expect(t, !sent_inline_is_linked(msg_a, 1))
	testing.expect(t, sent_inline_is_dimmed(msg_a, 1, 2))
	testing.expect(t, !sent_inline_is_dimmed(msg_a, 2, 2))
	testing.expect(t, !sent_inline_is_linked(msg_b, 1))
	testing.expect(t, !sent_inline_is_dimmed(msg_b, 1, 2))

	// Blocked overlays clear hover linking.
	sent_inline_record(&dl, Rect{10, 120, 20, 18}, msg_a, 2)
	sent_inline_frame(20, 129, true)
	testing.expect(t, !sent_inline_is_linked(msg_a, 2))
	g_sinline = {}
}

// An image sent to one model, then a plain message to another: the new agent is told the image's
// path under the message it came with, and may open its folder.
@(test)
test_model_switch_keeps_images_end_to_end :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // the agent bin override is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	dir, derr := os.make_directory_temp("", "diri-switch-e2e-*", context.allocator)
	if derr != nil do return
	defer {os.remove_all(dir); delete(dir)}
	script := fmt.tprintf("%s/claude", dir)
	body, _ := strings.replace_all(II_FAKE_CLAUDE, "@D@", dir, context.temp_allocator)
	_ = os.write_entire_file(script, body)
	_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	g_ask_agent_bin_override[.Claude] = strings.clone(script)
	defer {delete(g_ask_agent_bin_override[.Claude]); g_ask_agent_bin_override[.Claude] = ""}

	d: Daemon
	d.listen_fd = -1
	d.state_path = fmt.aprintf("%s/state.json", dir)
	store_state_init(&d.state)
	defer {
		for &j in d.jobs {
			if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
			daemon_job_destroy(&j)
		}
		delete(d.jobs)
		delete(d.reap_pids); delete(d.reap_hard)
		for &tj in d.title_jobs do daemon_title_job_destroy(&tj)
		delete(d.title_jobs)
		store_state_destroy(&d.state)
		delete(d.state_path)
	}
	append(&d.state.threads, Store_Thread{
		id = strings.clone("t-switch"), title = strings.clone("Switch"), model_id = strings.clone("gemini-4-neon-high"),
		last_provider = .Gemini, gemini_sid = strings.clone("gm"), cwd = strings.clone(dir), group_idx = -1,
	})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("gemini-4-neon-high"), text = strings.clone("why did this happen [Image 1]")})
	append(&th.messages[0].attachments, strings.clone("/pasted images/clip.png"))
	append(&th.messages, Store_Message{model_id = strings.clone("gemini-4-neon-high")})

	daemon_launch_thread_turn(&d, 0, model_spec_by_id("claude-opus-5-5"), "what", dir, nil, false)
	got := ii_agent_input(fmt.tprintf("%s/agent.txt", dir), 0)
	testing.expect(t, strings.contains(got, "why did this happen [Image 1]\n\n[Attached files]\n1. /pasted images/clip.png\n"), got)
	testing.expect(t, strings.contains(got, "--add-dir /pasted images "), got)
	th = &d.state.threads[0]
	testing.expect_value(t, len(th.messages), 4)
	testing.expect_value(t, th.messages[2].text, "what") // the chat keeps what the person typed
	testing.expect_value(t, len(th.messages[2].attachments), 0)
}

@(test)
test_copy_message_images_between_chats :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	context.allocator = runtime.default_allocator()
	ii_clip_begin()
	defer ii_clip_end()
	defer edit_history_reset_all()
	dir, err := os.make_directory_temp("", "diri-copy-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	a, b, notes := ii_files(t, dir)
	src := new(App_State)
	defer free(src)
	src.client.has_state = true
	app_set_active_thread_id(src, "source")
	append(&src.client.state.threads, Store_Thread{id = "source"})
	defer delete(src.client.state.threads)
	msgs := &src.client.state.threads[0].messages
	append(msgs, Store_Message{from_user = true, text = "compare [Image 1] and [Image 3]", att_refs = ATT_REFS_V1})
	defer delete(msgs^)
	m := &msgs^[0]
	append(&m.attachments, a, notes, b)
	defer delete(m.attachments)
	msg_actions_run(src, .Copy, 0)

	ii_reset_composer()
	defer ii_reset_composer()
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	ii_type("please ")
	testing.expect(t, edit_dispatch(&g_app, .Paste, {}).handled)
	composer_inline_sync(&g_app)
	if testing.expect_value(t, len(g_app.composer_attachments), 2) {
		testing.expect_value(t, g_app.composer_attachments[0], a)
		testing.expect_value(t, g_app.composer_attachments[1], b)
	}
	testing.expect_value(t, composer_inline_export(&g_app, field_str(&g_app.composer_field)), "please compare [Image 1] and [Image 2]")

	// A later copy of identical text has no images.
	ii_reset_composer()
	diri_os_clipboard_set(raw_data(m.text), i32(len(m.text)))
	_ = edit_dispatch(&g_app, .Paste, {})
	composer_inline_sync(&g_app)
	testing.expect_value(t, len(g_app.composer_attachments), 0)
	testing.expect_value(t, field_str(&g_app.composer_field), m.text)

	// A draft can also be copied across a reset, when the old keys no longer exist.
	ii_reset_composer()
	ii_type("draft ")
	_ = composer_add_attachment(&g_app, b)
	_ = edit_dispatch(&g_app, .Select_All, {})
	_ = edit_dispatch(&g_app, .Copy, {})
	ii_reset_composer()
	_ = edit_dispatch(&g_app, .Paste, {})
	composer_inline_sync(&g_app)
	testing.expect_value(t, composer_inline_export(&g_app, field_str(&g_app.composer_field)), "draft [Image 1]")
	if testing.expect_value(t, len(g_app.composer_attachments), 1) {
		testing.expect_value(t, g_app.composer_attachments[0], b)
	}

	// The first number belongs to a quote. Only the reference outside it is live.
	ii_reset_composer()
	m.text = "> [1]\n> see [Image 2]\n\nhere [Image 2]"
	m.att_refs = ATT_REFS_V3
	msg_actions_run(src, .Copy, 0)
	_ = edit_dispatch(&g_app, .Paste, {})
	composer_inline_sync(&g_app)
	pasted := field_str(&g_app.composer_field)
	testing.expect(t, strings.has_prefix(pasted, "> [1]\n> see [Image 2]\n\nhere "))
	testing.expect_value(t, composer_inline_key_for(a) >= INLINE_TOK_COMPOSER, true)
	testing.expect_value(t, composer_inline_export(&g_app, pasted), m.text)
	testing.expect_value(t, len(g_app.composer_attachments), 2)

	// Large pastes go directly to a text chip, bypassing normal field insertion.
	ii_reset_composer()
	composer_paste_clear()
	defer composer_paste_clear()
	m.text = strings.repeat("a", PASTE_CHIP_THRESHOLD, context.temp_allocator)
	msg_actions_run(src, .Copy, 0)
	_ = edit_dispatch(&g_app, .Paste, {})
	testing.expect_value(t, g_paste_chips.n, 1)
	testing.expect_value(t, len(g_app.composer_attachments), 2)
	composer_paste_clear()

	// Older messages can have thumbnails with no inline references or even no text.
	for text in ([]string{"old [Image 1]", ""}) {
		ii_reset_composer()
		m.text = text
		m.att_refs = 0
		msg_actions_run(src, .Copy, 0)
		_ = edit_dispatch(&g_app, .Paste, {})
		composer_inline_sync(&g_app)
		testing.expect_value(t, len(g_app.composer_attachments), 2)
		testing.expect_value(t, field_str(&g_app.composer_field), text)
	}
}
