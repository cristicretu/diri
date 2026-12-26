package diri

import "core:testing"

session_data_empty :: proc(kind: Session_Kind) -> Session_Data {
	switch kind {
	case .Chat:     return Chat_Data{}
	case .Terminal: return Terminal_Data{}
	case .Browser:  return Browser_Data{}
	case .Phone:    return Phone_Data{}
	case .Note:     return Note_Data{}
	case .Diff:     return Diff_Data{}
	case .Plugin:   return Plugin_Data{}
	}
	return Chat_Data{}
}

@(test)
test_a_row_is_one_kind :: proc(t: ^testing.T) {
	for kind in Session_Kind {
		a := Agent_Thread{data = session_data_empty(kind)}
		testing.expect_value(t, row_kind(&a), kind)
		testing.expect_value(t, row_terminal(&a) != nil, kind == .Terminal)
	}
	blank: Agent_Thread
	testing.expect_value(t, row_kind(&blank), Session_Kind.Chat)
}

@(test)
test_row_facts_are_empty_for_other_kinds :: proc(t: ^testing.T) {
	td := Terminal_Data{slot = 3, agent = .Codex, dup_hidden = true, dup_copies = 2, dup_ext_pid = 77}
	td.cwd_len = copy(td.cwd_buf[:], "/w/app")
	td.resume_len = copy(td.resume_buf[:], "conv-1")
	td.dterm_id_len = copy(td.dterm_id_buf[:], "dt1")
	a := Agent_Thread{data = td}
	testing.expect_value(t, row_cwd(&a), "/w/app")
	testing.expect_value(t, row_resume_id(&a), "conv-1")
	testing.expect_value(t, row_dterm_id(&a), "dt1")
	testing.expect_value(t, row_term_agent(&a), Tui_Agent_Kind.Codex)
	slot, open := row_term_slot(&a)
	testing.expect(t, open && slot == 3)

	// Becoming a note takes all of it away: nothing of the terminal is left to read.
	nd: Note_Data
	nd.id_len = copy(nd.id_buf[:], "note-1")
	a.data = nd
	testing.expect_value(t, row_note_id(&a), "note-1")
	testing.expect_value(t, row_cwd(&a), "")
	testing.expect_value(t, row_resume_id(&a), "")
	testing.expect_value(t, row_dterm_id(&a), "")
	testing.expect_value(t, row_term_agent(&a), Tui_Agent_Kind.Shell)
	testing.expect(t, !row_dup_hidden(&a) && row_dup_copies(&a) == 0 && row_dup_pid(&a) == 0)
	_, open = row_term_slot(&a)
	testing.expect(t, !open)
	_, open = row_note_slot(&a)
	testing.expect(t, !open, "a note nobody opened has no editor")
}

@(test)
test_row_release_frees_the_slot_it_held :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.browser_used[2] = true
	app.browsers[2].native_slot = -1
	app.notes[1] = new(Note_Editor_State)
	app.note_used[1] = true
	page := Agent_Thread{data = Browser_Data{slot = 2}}
	note := Agent_Thread{data = Note_Data{slot = 1}}
	testing.expect(t, row_browser(app, &page) == &app.browsers[2] && row_note(app, &note) == app.notes[1])
	row_release(app, &page)
	row_release(app, &note)
	testing.expect(t, !app.browser_used[2] && !app.note_used[1] && app.notes[1] == nil)
	testing.expect(t, row_browser(app, &page) == nil && row_note(app, &note) == nil)
	row_release(app, &page) // nothing left to end
	chat: Agent_Thread
	row_release(app, &chat)
}

// A row is what MAX_AGENTS of are kept, moved and copied: the messages typed offline stay out of it.
@(test)
test_offline_messages_are_not_in_the_row :: proc(t: ^testing.T) {
	testing.expect(t, size_of(Agent_Thread) < 2048)
	a, b: Agent_Thread
	testing.expect_value(t, len(row_offline_msgs(&a)), 0)
	offline_chat_add(&a, "first")
	defer free(a.data.(Chat_Data).offline)
	offline_chat_add(&a, "second")
	b = a // a row moving in the list
	msgs := row_offline_msgs(&b)
	testing.expect_value(t, len(msgs), 4)
	testing.expect(t, msgs[2].from_user && msg_text(&msgs[2], .EN) == "second")
	testing.expect_value(t, msg_text(&msgs[3], .EN), tr(.EN, .New_Reply_Offline))
	for _ in 0 ..< MAX_MESSAGES do offline_chat_add(&a, "more")
	testing.expect_value(t, len(row_offline_msgs(&a)), MAX_MESSAGES)
	note := Agent_Thread{data = Note_Data{}}
	offline_chat_add(&note, "ignored")
	testing.expect_value(t, len(row_offline_msgs(&note)), 0)
}
