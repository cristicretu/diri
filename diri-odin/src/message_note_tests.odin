package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
REPLY :: "## What changed\n\nThe **retry** waits longer after `each` failure, see [the docs](https://x.dev/a).\n\n- Five attempts\n- [x] Random *wait*\n  1. nested one\n\n> quoted line\n\n```ts\nconst n = 5\n\nretry(n)\n```\n\n---\n\n| Job | Tries |\n|---|---|\n| sync | 5 |\n| mail | 3 |\n\nLast words. And more of them."

@(private = "file")
note_of :: proc(sel: string, mi := 1, code := false) -> (md: string, doc: Note_Doc) {
	msgs := []Store_Message{{from_user = true, text = "Make it retry\nand 2 * 3 stays"}, {text = REPLY}, {text = "Second reply with **bold end**"}}
	note_doc_init(&doc, "note-t", NOTE_UNTITLED, "")
	msg_note_blocks(&doc, msgs, mi, sel, code)
	sb := strings.builder_make(context.temp_allocator)
	for b in doc.blocks do fmt.sbprintf(&sb, "%v%s:%s\n", b.kind, b.checked ? "+" : "", b.text)
	return strings.to_string(sb), doc
}

@(private = "file")
gives :: proc(t: ^testing.T, sel, want: string, mi := 1, code := false, loc := #caller_location) {
	got, doc := note_of(sel, mi, code)
	defer note_doc_destroy(&doc)
	testing.expect_value(t, got, want, loc)
}

@(test)
test_msg_note_keeps_what_was_written :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Words out of a line, wrapped on screen where they weren't in the reply.
	gives(t, "retry waits\nlonger after each", "Paragraph:**retry** waits longer after `each`\n")
	gives(t, "try wai", "Paragraph:**try** wai\n")
	gives(t, "failure, see the docs.", "Paragraph:failure, see [the docs](https://x.dev/a).\n")
	gives(t, "changed", "Paragraph:changed\n")
	gives(t, "What changed", "Heading_2:What changed\n")
	// Across blocks. The screen has no bullets, fences or rules to copy.
	gives(t, "attempts\nRandom wait\nnested one\nquoted line", "Bulleted_List:attempts\nTodo_Item+:Random *wait*\nNumbered_List:nested one\nQuote:quoted line\n")
	gives(t, "const n = 5\n\nretry(n)\nJob\tTries\nsync\t5", "Code_Block:const n = 5\n\nretry(n)\nDivider:\nTable:Job | Tries\nsync | 5\n", code = true)
	gives(t, "mail\t3", "Table:Job | Tries\nmail | 3\n")
	gives(t, "mail", "Paragraph:mail\n")
	// The same word in the text and in the code.
	gives(t, "retry", "Paragraph:**retry**\n")
	gives(t, "retry", "Code_Block:retry\n", code = true)
	// Over two replies, from a message further off, and from a prompt as it was typed.
	gives(t, "of them.\nSecond reply with bold", "Paragraph:of them.\nParagraph:Second reply with **bold**\n")
	gives(t, "bold end", "Paragraph:**bold end**\n", mi = 0)
	gives(t, "it retry\nand 2 * 3", "Paragraph:it retry\nParagraph:and 2 * 3\n", mi = 0)
	// Not in any message: as it reads.
	gives(t, "words of a card", "Paragraph:words of a card\n")
}

@(test)
test_msg_note_title :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	named :: proc(t: ^testing.T, sel, want: string, left: int, code := false, loc := #caller_location) {
		_, doc := note_of(sel, code = code)
		defer note_doc_destroy(&doc)
		testing.expect_value(t, msg_note_title(&doc), want, loc)
		testing.expect_value(t, len(doc.blocks), left, loc)
	}
	named(t, "What changed\nThe retry", "What changed", 1)
	named(t, "The retry waits longer after each failure, see the docs.", "The retry waits longer after each failure, see the docs", 1)
	named(t, "Last words. And", "Last words. And", 1)
	named(t, "const n = 5", "", 1, code = true)
	_, doc := note_of("Something long enough that it has to end somewhere before the sentence does")
	defer note_doc_destroy(&doc)
	testing.expect_value(t, msg_note_title(&doc), "Something long enough that it has to end somewhere before")
}

// "Note" in the selection bar: a note beside the chat, on disk, with its title ready to be typed over.
@(test)
test_msg_note_opens_beside_the_chat :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	app.client.has_state = true
	append(&app.client.state.threads, Store_Thread{id = "t-note", model_id = "claude-opus-5-5"})
	st := &app.client.state.threads[0]
	append(&st.messages, Store_Message{from_user = true, text = "Why?"}, Store_Message{text = "It **waits** longer now."})
	defer {
		delete(st.messages)
		delete(app.client.state.threads)
	}
	app.agent_count = 1
	app.agents[0] = Agent_Thread{group = -1, data = Chat_Data{}}
	app.agents[0].id_len = copy(app.agents[0].id_buf[:], "t-note")
	app.prev_active_agent, app.new_chat_group, app.split_vis.resizing_div = -1, -1, -1
	app_set_active_thread_id(app, "t-note")

	words_record_run(&app.words_wi, Rect{0, 40, 200, 20}, "It waits longer now.", 14, .Regular)
	app.words_sel = Words_Selection{active = true, ax = -1, ay = 45, fx = 300, fy = 45}
	msg_actions_run(app, .Sel_Note, -1)

	testing.expect(t, !app.words_sel.active, "the selection is done with")
	testing.expect_value(t, app.agent_count, 2)
	at := app.active_agent
	testing.expect_value(t, row_kind(&app.agents[at]), Session_Kind.Note)
	si, _ := find_split_for_agent(app, at)
	testing.expect(t, si >= 0 && app.splits[si].pane_count == 2, "beside the chat")
	ed := app_note_for_agent(app, at)
	if !testing.expect(t, ed != nil) do return
	id := strings.clone(ed.doc.id, context.temp_allocator)
	defer note_doc_delete_file(id)
	defer app_note_slot_release(app, 0) // saves what was typed: before the file goes
	testing.expect_value(t, ed.doc.title, "It waits longer now")
	testing.expect_value(t, ed.doc.blocks[0].text, "It **waits** longer now.")
	path, _ := note_file_path(ed.doc.id)
	testing.expect(t, os.exists(path), "saved")
	_, _ = note_editor_handle_event(ed, Event{kind = .Text, text_len = 1, text = {0 = 'W'}}, Rect{0, 0, 600, 600}, 0)
	testing.expect_value(t, ed.doc.title, "W")
	testing.expect_value(t, ed.doc.blocks[0].text, "It **waits** longer now.")
}
