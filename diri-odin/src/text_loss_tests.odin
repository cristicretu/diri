#+build darwin, linux
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Long text comes out as long as it went in: pasted, put back in the box to be edited, kept in a
// note, copied from a chat or a terminal. Each of these once cut it at a fixed size and said nothing.

@(private = "file")
tl_begin :: proc() -> string {
	sync.mutex_lock(&g_dterm_test_mu) // the clipboard and g_app are the process's
	diri_os_clipboard_use_private(true)
	tl_box_empty()
	return strings.repeat("0123456789abcde\n", 6400, runtime.default_allocator()) // 100 KB
}

@(private = "file")
tl_end :: proc(big: string) {
	delete(big, runtime.default_allocator())
	tl_box_empty()
	g_keys.notice, g_keys.notice_t = "", 0
	diri_os_clipboard_use_private(false)
	sync.mutex_unlock(&g_dterm_test_mu)
}

@(private = "file")
tl_box_empty :: proc() {
	field_clear(&g_app.composer_field)
	composer_paste_clear()
	composer_secrets_clear()
	composer_quotes_clear()
	composer_clear_attachments(&g_app)
}

@(private = "file")
tl_clip :: proc(s: string) {diri_os_clipboard_set(raw_data(s), i32(len(s)))}

// What the box would send.
@(private = "file")
tl_sent :: proc() -> string {
	return composer_paste_compose(composer_inline_export(&g_app, strings.clone(field_str(&g_app.composer_field), context.temp_allocator)))
}

@(test)
test_text_loss_editing_a_prompt :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	big := tl_begin()
	defer tl_end(big)
	app := &g_app
	// A big paste goes back to a chip, and out again as it was sent.
	field_append_text(&app.composer_field, "Why does this fail?", true)
	testing.expect(t, composer_paste_chip_add(big))
	testing.expect(t, composer_paste_chip_add("second"))
	sent := strings.clone(tl_sent(), context.temp_allocator)
	tl_box_empty()
	composer_load_prompt(app, sent, nil)
	testing.expect_value(t, field_str(&app.composer_field), "Why does this fail?")
	testing.expect_value(t, g_paste_chips.n, 2)
	testing.expect(t, tl_sent() == sent, "a waiting message is the same after Edit")
	// Typed words longer than the box (another app sent them).
	tl_box_empty()
	composer_load_prompt(app, big, nil)
	testing.expect(t, strings.contains(tl_sent(), big), "all of a long message is kept")

	// Editing a sent one puts the draft aside, pasted text too.
	tl_box_empty()
	field_append_text(&app.composer_field, "my draft", true)
	_ = composer_paste_chip_add("draft paste")
	msg_edit_begin(app, "t", 0, sent, nil)
	testing.expect(t, tl_sent() == sent, "a sent message is the same after Edit, without the draft's paste")
	msg_edit_cancel(app)
	testing.expect_value(t, field_str(&app.composer_field), "my draft")
	testing.expect(t, g_paste_chips.n == 1 && g_paste_chips.chips[0].text == "draft paste", "the draft's paste comes back")

	// A long quote at its start stays text: a card would cut it.
	tl_box_empty()
	long_quote := fmt.tprintf("> %s\n\nthoughts?", strings.repeat("word ", 1000, context.temp_allocator))
	composer_load_prompt(app, long_quote, nil)
	composer_quotes_absorb(app)
	testing.expect(t, tl_sent() == long_quote, "a long quote is kept")
}

@(test)
test_text_loss_sending_an_edit_keeps_the_draft :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	big := tl_begin()
	defer tl_end(big)
	app := &g_app
	was_agents, was_active := app.agent_count, app.active_agent
	was_state, was_has := app.client.state, app.client.has_state
	defer {
		app.agent_count, app.active_agent = was_agents, was_active
		app.client.state, app.client.has_state = was_state, was_has
	}
	app.client.state, app.client.has_state = {}, true
	th := Store_Thread{id = "t-edit"}
	append(&th.messages, Store_Message{from_user = true, text = "old"})
	append(&app.client.state.threads, th)
	app.agent_count, app.active_agent = 1, 0
	app.agents[0] = Agent_Thread{id_len = copy(app.agents[0].id_buf[:], "t-edit")}
	copy(app.agents[0].id_buf[:], "t-edit")
	field_append_text(&app.composer_field, "my draft", true)
	msg_edit_begin(app, "t-edit", 0, "old", nil)
	testing.expect(t, msg_edit_submit(app, "new"), "the edit is sent")
	testing.expect_value(t, field_str(&app.composer_field), "my draft")
}

@(test)
test_text_loss_pasting_in_the_box :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	big := tl_begin()
	defer tl_end(big)
	app := &g_app
	was_agents, was_active := app.agent_count, app.active_agent
	defer app.agent_count, app.active_agent = was_agents, was_active
	app.agent_count, app.active_agent = 0, -1
	app.beh.overlay_count = 0

	tl_clip(big)
	_ = edit_dispatch(app, .Paste_Inline, {})
	testing.expect(t, g_paste_chips.n == 1 && g_paste_chips.chips[0].text == big, "as plain text, longer than the box: a chip")
	tl_box_empty()
	tl_clip("short")
	_ = edit_dispatch(app, .Paste_Inline, {})
	testing.expect_value(t, field_str(&app.composer_field), "short")

	tl_box_empty()
	for i in 0 ..< 12 do _ = composer_paste_chip_add(fmt.tprintf("paste %d.", i))
	out := tl_sent()
	for i in 0 ..< 12 do testing.expectf(t, strings.contains(out, fmt.tprintf("paste %d.", i)), "paste %d of 12 is sent", i)

	tl_box_empty()
	huge := strings.repeat(big, 170)
	defer delete(huge)
	tl_clip(huge)
	_ = edit_dispatch(app, .Paste, {})
	testing.expect(t, app.composer_field.len == 0 && g_paste_chips.n == 0, "17 MB: none of it")
	testing.expect_value(t, g_keys.notice, tr(app.locale, .Paste_Too_Long))

	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 40 do fmt.sbprintf(&sb, "ghp_%02dabcdefghijklmnopqrstuvwxyzABCDEFGH\n", i)
	testing.expect(t, composer_secrets_intercept_paste(app, strings.to_string(sb)))
	testing.expect_value(t, g_secret_chips.n, 40)
	for i in 0 ..< 40 do for j in 0 ..< i {
		testing.expect(t, secret_chip_label(&g_secret_chips.chips[i]) != secret_chip_label(&g_secret_chips.chips[j]), "each secret has a name of its own")
	}
}

@(test)
test_text_loss_ninth_file_says_so :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	big := tl_begin()
	defer tl_end(big)
	dir := fmt.tprintf("%s/text-loss-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), diri_getpid())
	os.make_directory(dir)
	defer os.remove_all(dir)
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< COMPOSER_MAX_ATTACHMENTS + 1 {
		p := fmt.tprintf("%s/%d.txt", dir, i)
		_ = os.write_entire_file(p, "x")
		fmt.sbprintf(&sb, "%s%s", i > 0 ? "\n" : "", p)
	}
	g_keys.notice = ""
	testing.expect(t, composer_attach_paths(&g_app, strings.to_string(sb)))
	testing.expect_value(t, len(g_app.composer_attachments), COMPOSER_MAX_ATTACHMENTS)
	testing.expect_value(t, g_keys.notice, tr(g_app.locale, .Attach_Full))
}

@(test)
test_text_loss_notes :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	big := tl_begin()
	defer tl_end(big)
	ed := new(Note_Editor_State)
	defer free(ed)
	ed.loaded, ed.active_block_idx = true, -1
	_ = note_insert_block(&ed.doc, 0, .Code_Block, big)
	note_focus_block(ed, 0)
	note_commit_active_field(ed)
	testing.expect(t, ed.doc.blocks[0].text == big, "a click into a long block leaves it as it was")
	_ = field_append_text(&ed.active_field, big, true)
	note_commit_active_field(ed)
	testing.expect_value(t, len(ed.doc.blocks[0].text), 2 * len(big))
	th := theme_build(.Neutral, false, false)
	h := draw_note_editable_field(nil, &ed.active_field, 0, 0, 600, 12, 16, .Mono, th.text, "", &th, false, nil)
	testing.expect(t, h >= 16 * 12800, "every line of the block being edited is laid out")
	note_editor_destroy(ed)

	tl_clip(big)
	testing.expect(t, note_clipboard_text() == big)

	wide := "a|b|c|d|e|f|g|h|i|j\n1|2|3|4|5|6|7|8|9|10"
	testing.expect_value(t, note_table_col_count(wide), 10)
	testing.expect_value(t, note_table_move_col_text(wide, 0, 1), "b | a | c | d | e | f | g | h | i | j\n2 | 1 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10")
	testing.expect_value(t, note_table_move_col_text("a|b\n1|2|note", 0, 1), "b | a\n2 | 1 |note")
}

@(test)
test_text_loss_dictation :: proc(t: ^testing.T) {
	d := new(Dictation)
	f := new(Text_Field)
	defer free(d)
	defer free(f)
	said := strings.repeat("one two three four. ", 500, context.temp_allocator) // 10 KB, some ten minutes
	dict_apply_transcript(d, f, said)
	testing.expect_value(t, field_str(f), said)
	// Fixing a word while talking: only what is said after it is added.
	_ = field_append_text(f, "(fixed) ")
	dict_apply_transcript(d, f, said)
	dict_apply_transcript(d, f, strings.concatenate({said, "and five."}, context.temp_allocator))
	testing.expect_value(t, field_str(f), strings.concatenate({said, "(fixed) and five."}, context.temp_allocator))
}

@(test)
test_text_loss_code_copy :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	big := tl_begin()
	defer tl_end(big)
	wi := new(Words_Interact)
	defer free(wi)
	for _ in 0 ..< 3 { // a frame each
		words_interact_reset(wi, 0, Rect{0, 0, 800, 800})
		words_record_copy(wi, Rect{0, 0, 50, 20}, big, 1)
		words_record_run(wi, Rect{0, 40, 50, 20}, "after", 14, .Regular)
		words_record_copy(wi, Rect{0, 60, 50, 20}, big, 2)
		words_record_run(wi, Rect{0, 80, 50, 20}, "last", 14, .Regular)
	}
	testing.expect(t, wi.copies[0].text == big && wi.copies[1].text == big, "Copy takes the whole block")
	testing.expect(t, wi.runs[0].text == "after" && wi.runs[1].text == "last", "text under it can be selected")
	runtime.arena_destroy(&wi.over)
}

@(test)
test_text_loss_terminal_selection_after_trim :: proc(t: ^testing.T) {
	ts := term_session_create(20, 5)
	defer term_session_destroy(ts)
	feed :: proc(ts: ^Term_Session, s: string) {term_feed(ts, transmute([]u8)s)}
	for i in 0 ..< TERM_SCROLLBACK_MAX + TERM_SCROLLBACK_TRIM - 5 do feed(ts, fmt.tprintf("line %d\r\n", i))
	ts.selection = Term_Selection{active = true, anchor = {row = 2000, col = 0}, head = {row = 2001, col = 10}}
	was := strings.clone(term_extract_selected_text(ts), context.temp_allocator)
	gen := ts.sb_gen
	for i in 0 ..< 60 do feed(ts, fmt.tprintf("later %d\r\n", i))
	testing.expect(t, ts.sb_gen != gen, "old lines went")
	testing.expect_value(t, term_extract_selected_text(ts), was)
	feed(ts, "\x1b[3J") // the history it was in is erased
	testing.expect(t, !ts.selection.active, "nothing is left selected")
}

// Through the terminal service to a real program, which counts what it was given.
@(test)
test_text_loss_terminal_paste :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	big := tl_begin()
	defer tl_end(big)
	dir := fmt.tprintf("%s/text-loss-term-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), diri_getpid())
	os.make_directory(dir)
	defer os.remove_all(dir)
	sock := fmt.aprintf("%s/d.sock", dir)
	defer delete(sock)
	script := fmt.ctprintf("stty raw -echo; echo ready; sleep 1; n=$(head -c %d | cksum | cut -d' ' -f2); echo got-$n-bytes; sleep 60", len(big))
	g_dterm_test_argv = []cstring{"/bin/sh", "-c", script, nil}
	defer g_dterm_test_argv = nil
	g_dterm_client_watch, g_dterm_quitting = false, false
	defer g_dterm_client_watch = true
	if !testing.expect(t, dterm_service_start(sock, fmt.tprintf("%s/state.json", dir)), "service starts") do return
	defer dterm_service_stop(true)
	ts := term_session_create(80, 24)
	defer term_session_destroy(ts)
	if !testing.expect(t, dterm_client_attach(ts, dterm_sock_path(sock, context.temp_allocator), "tlpaste", .Shell, "", "", `{"project":"/p","ts":7}`)) do return
	until :: proc(ts: ^Term_Session, want: string) -> bool {
		for _ in 0 ..< 5000 {
			_ = dterm_client_poll(ts, 0)
			if strings.contains(dterm_plain_text(ts, context.temp_allocator), want) do return true
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	testing.expect(t, until(ts, "ready"))
	tl_clip(big)
	testing.expect(t, term_paste_clipboard(ts)) // while the program isn't reading yet
	testing.expect(t, until(ts, fmt.tprintf("got-%d-bytes", len(big))), "the program gets all of it")
}
