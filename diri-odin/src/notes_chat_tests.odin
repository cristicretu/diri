package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

CHAT_NOTE_MD :: "## Checkout\n- [ ] Check the mobile layout\n  - Only at 375px\n- [ ] Check the mobile layout\n  - Only at 768px. Include steps to reproduce.\n  - [ ] Another job\n    - Private details\n- [x] Review copy\n## Budget\nKeep this private."

@(test)
test_note_chat_identity :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	doc, old, disk: Note_Doc
	defer note_doc_destroy(&doc)
	defer note_doc_destroy(&old)
	defer note_doc_destroy(&disk)
	dir := os.make_directory_temp("", "note-link-*", context.allocator) or_else ""
	if !testing.expect(t, len(dir) > 0) do return
	defer {os.remove_all(dir); delete(dir)}
	note_doc_init(&doc, "launch", "Storefront", "")
	note_doc_from_markdown(&doc, CHAT_NOTE_MD)
	i := note_chat_target(&doc, "b-4", {})
	if !testing.expect(t, i == 3) do return
	msg := note_chat_prompt(&doc, i)
	testing.expect(t, strings.contains(msg, "Storefront / Checkout") && strings.contains(msg, "768px"))
	for excluded in ([]string{"375px", "Another job", "Private", "Review copy", "Budget"}) do testing.expect(t, !strings.contains(msg, excluded))
	testing.expect(t, note_doc_save(&doc, dir))
	testing.expect(t, note_doc_load("launch", &old, dir))
	link := note_chat_link("t-100-c12345")
	doc.blocks[i].chat = link
	testing.expect(t, note_doc_save(&doc, dir))
	testing.expect(t, !note_doc_save(&old, dir), "a stale writer cannot overwrite the link")
	testing.expect(t, note_doc_load("launch", &disk, dir))
	testing.expect_value(t, disk.blocks[i].chat.n, link.n)
	testing.expect(t, disk.blocks[i].chat == link && disk.blocks[1].chat.n == 0)
	public := strings.builder_make(context.temp_allocator)
	note_doc_to_json(&public, &disk, local = false)
	testing.expect(t, !strings.contains(strings.to_string(public), "handoff") && !strings.contains(note_doc_to_markdown(&disk), "t-100-"))
	e := note_group_duplicate(&doc, i, i)
	defer note_undo_entry_destroy(&e)
	testing.expect(t, doc.blocks[i+1].chat.n == 0)
	testing.expect(t, note_move_block(&doc, i, 0))
	doc.blocks[0].checked = true
	note_replace_str(&doc.blocks[0].text, "Edited")
	testing.expect(t, note_chat_target(&doc, "b-4", link) == 0)
	note_doc_from_markdown(&disk, CHAT_NOTE_MD)
	testing.expect(t, note_find_block(&disk, "b-4") < 0)
	rename := make(map[string]string, context.temp_allocator)
	note_doc_merge(&doc, &old, &disk, &rename)
	for &b in doc.blocks do testing.expect(t, b.chat.n == 0)

	// A repeated owner, unknown schema and malformed references never bind.
	raw := `{"id":"launch","blocks":[
		{"id":"a","kind":"todo_item","handoff":{"v":1,"thread_id":"t-1-cabc"}},
		{"id":"b","kind":"todo_item","handoff":{"v":1,"thread_id":"t-1-cabc"}},
		{"id":"c","kind":"todo_item","handoff":{"v":2,"thread_id":"t-1-cdef"}},
		{"id":"d","kind":"todo_item","handoff":{"v":"1","thread_id":"t-1-c123"}},
		{"id":"e","kind":"paragraph","handoff":{"v":1,"thread_id":"t-1-c456"}},
		{"id":"f","kind":"todo_item","handoff":{"v":1,"thread_id":"t-1-c/../"}},
		{"id":"g","kind":"todo_item","text":"same"},
		{"id":"g","kind":"todo_item","text":"same"}
	]}`
	testing.expect(t, note_doc_parse_json(transmute([]u8)raw, &disk))
	for &b in disk.blocks do testing.expect(t, b.chat.n == 0)
	testing.expect_value(t, note_chat_target(&disk, "g", {}), -1)
}

@(test)
test_note_chat_merge :: proc(t: ^testing.T) {
	mine, base, theirs: Note_Doc
	defer note_doc_destroy(&mine)
	defer note_doc_destroy(&base)
	defer note_doc_destroy(&theirs)
	for d in ([3]^Note_Doc{&mine, &base, &theirs}) do _ = note_insert_block(d, 0, .Todo_Item, "task")
	a, b := note_chat_link("t-1-caaaa"), note_chat_link("t-1-cbbbb")
	rename := make(map[string]string, context.temp_allocator)
	theirs.blocks[0].chat = a
	note_replace_str(&mine.blocks[0].text, "edited")
	note_doc_merge(&mine, &base, &theirs, &rename)
	testing.expect(t, mine.blocks[0].chat == a)
	theirs.blocks[0].chat = b
	note_doc_merge(&mine, &base, &theirs, &rename)
	testing.expect(t, mine.blocks[0].chat.n == 0)
	mine.blocks[0].chat = a
	note_replace_str(&theirs.blocks[0].text, "conflict")
	note_doc_merge(&mine, &base, &theirs, &rename)
	testing.expect(t, len(mine.blocks) == 2 && mine.blocks[0].chat.n == 0 && mine.blocks[1].chat.n == 0)

	// A link alone is not an edit that can bring a deleted task back.
	note_doc_destroy(&mine)
	note_doc_destroy(&theirs)
	_ = note_insert_block(&mine, 0, .Todo_Item, "task")
	mine.blocks[0].chat = a
	note_doc_merge(&mine, &base, &theirs, &rename)
	testing.expect(t, len(mine.blocks) == 1 && mine.blocks[0].kind == .Paragraph)
}

// Real note and sheet frames, a private project and a socketpair in place of
// the daemon. DIRI_NOTE_CHAT_PNG also captures the rendered interaction.
@(test)
test_note_chat_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved, data := test_home_save(), g_test_data_dir
	defer {test_home_restore(saved); g_test_data_dir = data}
	home := os.make_directory_temp("", "note-chat-*", context.allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer {os.remove_all(home); delete(home)}
	g_test_data_dir = fmt.aprintf("%s/.diri-odin", home)
	defer delete(g_test_data_dir)
	_ = os.make_directory_all(g_test_data_dir)
	os.set_env("HOME", home)
	png := os.get_env("DIRI_NOTE_CHAT_PNG", context.allocator)
	g_sc.png = png
	defer {g_sc.png = ""; delete(png)}
	diri_os_wake_owner_only(true)
	defer {
		note_chat_close()
		diri_os_wake_owner_only(false)
		for used, i in g_app.note_used do if used do app_note_slot_release(&g_app, i)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !diri_os_headless_init(2, 1) do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	c := &g_app.client
	peer := ac_connect(c)
	if !testing.expect(t, peer >= 0) do return
	defer ac_disconnect(c, peer)
	prev := models_bank_published()
	defer models_bank_publish(prev)
	per: [Agent_Provider][dynamic]Model_Entry
	per[.Claude] = make([dynamic]Model_Entry, 0, 1, context.temp_allocator)
	append(&per[.Claude], Model_Entry{id = "claude-opus-5-5", label = "Claude Opus 5.5", provider = .Claude, listed = true})
	models_bank_publish(model_bank_build(&per, {.Claude = .Ok, .Codex = .Unavailable, .Gemini = .Unavailable, .Grok = .Unavailable, .Acp = .Unavailable}, 1, runtime.heap_allocator()))
	model_select_id(&g_app, "claude-opus-5-5")
	g_journal_test_gui_dir = fmt.aprintf("%s/journal", home)
	defer {
		journal_close(&g_journal_gui.fd)
		delete(g_journal_gui.dir)
		g_journal_gui.dir = ""
		delete(g_journal_test_gui_dir)
		g_journal_test_gui_dir = ""
	}
	for &g in c.state.groups do _ = os.make_directory_all(g.path)
	c.state.groups[1].perm_mode = .Ask
	was_mode := g_app.checkout.mode
	g_app.checkout.mode = .New_Worktree
	testing.expect(t, !note_chat_local_default(&g_app, c.state.groups[0].path))
	g_app.checkout.mode = was_mode
	ni := create_note_session(&g_app, 0, "launch", "Storefront launch")
	ed := app_note_for_agent(&g_app, ni)
	if !testing.expect(t, ed != nil) do return
	ed.active_block_idx = -1
	note_doc_from_markdown(&ed.doc, CHAT_NOTE_MD)
	note_focus_block(ed, 3)
	note_mark_dirty(ed, 0)
	sc_settle()
	click :: proc(r: Rect) {
		x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
		sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
		sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
		sc_settle(3)
	}
	f := &g_note_chat
	sc_shot("01-note")
	if !testing.expect(t, len(ed.geom) > 3 && ed.geom[3].action.w > 0, "selected to-do action") do return
	click(ed.geom[3].action)
	if !testing.expect(t, f.open, "mouse opens preview") do return
	for kind in ([?]Event_Kind{.Resize, .Notify_Open, .Drag_Update, .Drag_Leave, .Drop_Files, .Key_Up}) {
		testing.expect(t, !layers_event(&g_app, Event{kind = kind}, 1100, 760))
	}
	g_app.drag_hover_active = true
	sc_frame(Event{kind = .Drag_Leave})
	testing.expect(t, !g_app.drag_hover_active && f.open && layers_hide_pages(&g_app))
	side_x, _ := layer_mouse(&g_app, .Sidebar_Peek, 40, 100)
	testing.expect(t, side_x == LAYER_AWAY && layer_blocked(&g_app, .Sheet) && layer_blocked(&g_app, .Sidebar_Peek))
	sc_frame(Event{kind = .Mouse_Down, x = f.text.x+6, y = f.text.y+8, key = Key_Code(2)})
	testing.expect(t, field_selected_text(&f.prompt) == "Check")
	sc_frame(Event{kind = .Mouse_Down, x = f.text.x+6, y = f.text.y+8, key = Key_Code(3)})
	testing.expect(t, strings.trim_space(field_selected_text(&f.prompt)) == "Check the mobile layout")
	sc_frame(Event{kind = .Mouse_Up})
	sc_key(.Escape)
	testing.expect(t, !f.open && ed.doc.blocks[3].chat.n == 0)
	sc_key(.Enter, MOD_CMD)
	if !testing.expect(t, f.open, "keyboard opens preview") do return
	// A lock held by another writer and an invalid target both leave the
	// form intact and the active note clean.
	path, _ := note_file_path("launch", "")
	fd := note_lock(path)
	if !testing.expect(t, fd >= 0) do return
	note_chat_confirm(&g_app)
	diri_lock_file_release(fd)
	testing.expect(t, f.open && !ed.dirty && ed.doc.blocks[3].chat.n == 0)
	note_replace_str(&f.cwd, "ssh://example.invalid/project")
	note_chat_confirm(&g_app)
	testing.expect(t, f.open && ed.doc.blocks[3].chat.n == 0)
	note_replace_str(&f.cwd, c.state.groups[0].path)
	original := strings.clone(field_str(&f.prompt))
	defer delete(original)
	note_set_field_text(&f.prompt, "   ")
	note_chat_confirm(&g_app)
	testing.expect(t, f.open && ed.doc.blocks[3].chat.n == 0)
	note_set_field_text(&f.prompt, original, false)
	note_replace_str(&f.model, "model-not-installed")
	note_chat_confirm(&g_app)
	testing.expect(t, f.open && ed.doc.blocks[3].chat.n == 0)
	note_replace_str(&f.model, "claude-opus-5-5")
	sc_text("Task — ")
	click(f.controls[.Project])
	sc_key(.Down)
	sc_key(.Enter)
	testing.expect(t, f.cwd == c.state.groups[1].path && f.perm == .Ask)
	click(f.controls[.Agent])
	testing.expect(t, note_chat_cursor(f.popup.x+15, f.popup.y+58) == .Pointer)
	sc_shot("02-model")
	sc_key(.Enter)
	if !testing.expect(t, f.menu == .Message) do return
	sc_shot("03-preview")
	was_dark := g_app.dark_mode
	g_app.dark_mode = false
	sc_settle()
	sc_shot("03-preview-light")
	g_app.dark_mode = was_dark
	sc_settle()
	testing.expect(t, !strings.contains(ac_drain(peer), "\"op\":\"send\""))
	was := g_perm_ui.draft
	defer g_perm_ui.draft = was
	g_perm_ui.draft = .Full
	was_code, was_persistent := g_code_mode_draft, g_codex_persistent_draft
	defer g_code_mode_draft, g_codex_persistent_draft = was_code, was_persistent
	g_code_mode_draft, g_codex_persistent_draft = true, true
	note_set_field_text(&g_app.composer_field, "unrelated draft")
	defer field_clear(&g_app.composer_field)
	r := f.controls[.Confirm]
	sc_frame(Event{kind = .Mouse_Down, x = r.x+5, y = r.y+5, key = Key_Code(2)})
	testing.expect(t, f.open && ed.doc.blocks[3].chat.n == 0)
	click(r)
	sc_settle()
	sc_shot("04-linked")
	has_mark :: proc(ed: ^Note_Editor_State) -> bool {
		key := ca_mark_key_for(fmt.tprintf("note:%s:%s", ed.doc.id, ed.doc.blocks[3].id))
		for &m in g_ca_marks[:g_ca_mark_count] do if m.key == key do return true
		return false
	}
	testing.expect(t, !has_mark(ed), "a provisional row is not a running turn")
	if !testing.expect(t, !f.open && ed.doc.blocks[3].chat.n > 0, f.error) do return
	testing.expect(t, g_perm_ui.draft == .Full && !ed.doc.blocks[3].checked && app_note_for_agent(&g_app, g_app.active_agent) == ed)
	link := ed.doc.blocks[3].chat
	tid := string(link.id[:link.n])
	sent := ac_drain(peer)
	testing.expect(t, strings.count(sent, "\"op\":\"send\"") == 1)
	for part in ([]string{tid, "Task ", "768px", "website", "claude-opus-5-5", "\"perm_mode\":\"ask\""}) do testing.expect(t, strings.contains(sent, part), part)
	testing.expect(t, field_str(&g_app.composer_field) == "unrelated draft" && g_code_mode_draft && g_codex_persistent_draft)
	field_clear(&g_app.composer_field)
	testing.expect(t, !strings.contains(sent, "unrelated draft") && !strings.contains(sent, "code_mode") && !strings.contains(sent, "codex_persistent"))
	testing.expect(t, !strings.contains(sent, "375px") && !strings.contains(sent, "Budget"))
	note_chat_confirm(&g_app)
	p := send_instant_find(c, tid)
	if !testing.expect(t, p != nil && p.phase == .Sent) do return
	wire := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&wire)
	strings.write_string(&wire, `{"ev":"state","state":`)
	store_state_write_json(&wire, &c.state)
	strings.write_byte(&wire, '}')
	// Simulate disconnection after the write. A subsequent Retry cannot send
	// anything until the original request's fate is known.
	socket := c.fd
	c.fd = nil
	send_instant_tick(c)
	c.fd = socket
	testing.expect(t, p.phase == .Failed)
	send_instant_retry(c, p)
	testing.expect(t, !strings.contains(ac_drain(peer), "\"op\":\"send\""))
	// Only a real roster echo of our exact ID can turn "Sending" into "Working".
	testing.expect(t, daemon_client_apply_line(c, strings.to_string(wire)))
	sc_settle()
	testing.expect(t, send_instant_find(c, tid) == nil)
	ai := find_agent_idx_by_id(&g_app, tid)
	if !testing.expect(t, ai >= 0) do return
	chk, action := ed.geom[3].check, ed.geom[3].action
	was_still := g_marks_still
	defer g_marks_still = was_still
	g_marks_still = false
	sc_frame()
	testing.expect(t, has_mark(ed) && !strings.contains(note_chat_row(&g_app, tid).label, tid[len(tid)-5:]))
	sc_shot("05-working")
	g_marks_still = true
	sc_frame()
	testing.expect(t, !has_mark(ed), "Reduce Motion does not register a loader")
	sc_shot("05-working-still")
	g_marks_still = false
	click(chk)
	testing.expect(t, ed.doc.blocks[3].checked && !has_mark(ed))
	sc_shot("05-working-checked")
	click(chk)
	testing.expect(t, !ed.doc.blocks[3].checked && has_mark(ed))
	testing.expect(t, note_save_now(ed))
	live := app_store_thread_for_agent(&g_app, ai)
	if !testing.expect(t, live != nil) do return
	live.running = false
	g_app.agents[ai].turn = .Connecting
	sc_frame()
	testing.expect(t, !has_mark(ed))
	g_app.agents[ai].turn = .Idle
	sc_frame(Event{kind = .Mouse_Move, x = 50, y = 50})
	testing.expect(t, !has_mark(ed) && !ed.doc.blocks[3].checked && chk == ed.geom[3].check && action == ed.geom[3].action)
	sc_shot("05-idle")
	note_editor_open(ed, "launch")
	sc_settle()
	testing.expect(t, ed.doc.blocks[3].chat == link)
	note_mark_dirty(ed, g_app.elapsed_sec)
	busy := note_lock(note_file_path("launch", "") or_else "")
	if !testing.expect(t, busy >= 0) do return
	click(ed.geom[3].action)
	diri_lock_file_release(busy)
	testing.expect(t, app_active_thread_id(&g_app) == tid)
	sc_shot("06-chat")
	// Drop the closed thread from the next roster. Clicking must request a
	// reopen, keeping the note selected until the exact row returns.
	select_agent(&g_app, find_note_agent_by_id(&g_app, "launch"))
	ti := store_find_thread(&c.state, tid)
	if !testing.expect(t, ti >= 0) do return
	store_thread_destroy(&c.state.threads[ti])
	ordered_remove(&c.state.threads, ti)
	c.roster_version += 1
	sc_settle()
	_ = ac_drain(peer)
	click(ed.geom[3].action)
	reopen := ac_drain(peer)
	testing.expect(t, strings.contains(reopen, "journal_reopen") && strings.contains(reopen, tid) && !strings.contains(reopen, "\"op\":\"send\""))
	testing.expect(t, daemon_client_apply_line(c, strings.to_string(wire)))
	sc_settle()
	testing.expect(t, app_active_thread_id(&g_app) == tid)
	g_search.pending_open_len, g_search.pending_open_note = 0, false
	select_agent(&g_app, find_note_agent_by_id(&g_app, "launch"))
	note_chat_open(&g_app, ed, 3, true)
	testing.expect(t, f.open && f.unlink == link)
	note_chat_confirm(&g_app)
	testing.expect(t, !f.open && ed.doc.blocks[3].chat.n == 0 && store_find_thread(&c.state, tid) >= 0)
	note_chat_open(&g_app, ed, 3, false)
	if !testing.expect(t, f.open) do return
	other: Note_Doc
	defer note_doc_destroy(&other)
	testing.expect(t, note_doc_load("launch", &other))
	other.blocks[3].chat = note_chat_link("t-99-c6666")
	testing.expect(t, note_doc_save(&other))
	note_chat_confirm(&g_app)
	testing.expect(t, f.open && len(f.error) > 0 && !strings.contains(ac_drain(peer), "\"op\":\"send\""))
	note_chat_close()
	_ = note_take_disk(ed)
	testing.expect(t, ed.doc.blocks[3].chat == other.blocks[3].chat)

	// Without a journal the first message must never reach the socket.
	jdir := g_journal_test_gui_dir
	g_journal_test_gui_dir = ""
	failed := send_instant_begin(c, 0, "claude-opus-5-5", "unsaved", c.state.groups[0].path, nil, .Default, false, note_perm = .Ask)
	g_journal_test_gui_dir = jdir
	if pending := send_instant_find(c, failed); pending != nil {
		testing.expect(t, pending.phase == .Failed && pending.not_sent)
		send_instant_retry(c, pending)
	} else {
		testing.expect(t, false, "the failed chat stays visible")
	}
	testing.expect(t, !strings.contains(ac_drain(peer), "\"op\":\"send\""))
	send_instant_forget(c, failed)
}

@(test)
test_note_chat_competing_writers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := os.make_directory_temp("", "note-lock-*", context.allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer {os.remove_all(home); delete(home)}
	was := g_phone_data_dir
	g_phone_data_dir = home
	defer g_phone_data_dir = was
	dir := phone_notes_dir()
	doc, old: Note_Doc
	defer note_doc_destroy(&doc)
	defer note_doc_destroy(&old)
	note_doc_init(&doc, "launch", "Launch", "")
	_ = note_insert_block(&doc, 0, .Todo_Item, "Layout")
	if !testing.expect(t, note_doc_save(&doc, dir) && note_doc_load(doc.id, &old, dir)) do return
	version := phone_note_version(phone_note_markdown(&doc))
	body := fmt.tprintf("{{\"version\":\"%s\",\"markdown\":\"new text\"}}", version)
	req := Phone_Request{body = transmute([]u8)body}
	res: Phone_Response
	path, _ := note_file_path(doc.id, dir)
	fd := note_lock(path)
	if !testing.expect(t, fd >= 0) do return
	testing.expect(t, note_doc_write(&doc, dir, false) == .Busy)
	testing.expect(t, !note_doc_delete_file(doc.id, dir) && !note_move_to_trash(doc.id, dir))
	phone_note_write(&req, &res, doc.id)
	testing.expect_value(t, res.status, 503)
	diri_lock_file_release(fd)

	doc.blocks[0].chat = note_chat_link("t-1-c2345")
	note_replace_str(&doc.blocks[0].text, "Desktop edit")
	testing.expect(t, note_doc_save(&doc, dir))
	testing.expect(t, note_doc_write(&old, dir, true) == .Changed)
	phone_note_write(&req, &res, doc.id)
	testing.expect(t, res.status == 409 && strings.contains(string(res.body[:]), "Desktop edit"))
	testing.expect(t, note_doc_load(doc.id, &old, dir) && old.blocks[0].chat == doc.blocks[0].chat)
}

@(test)
test_note_chat_spawn_cwd :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	dir := os.make_directory_temp("", "note-spawn-*", context.allocator) or_else ""
	if !testing.expect(t, len(dir) > 0) do return
	defer {os.remove_all(dir); delete(dir)}
	missing := strings.clone_to_cstring(fmt.tprintf("%s/missing", dir), context.temp_allocator)
	argv := [2]cstring{"/usr/bin/true", nil}
	for strict in ([2]bool{true, false}) {
		pid, input, output, err: i32 = -1, -1, -1, -1
		rc := daemon_spawn_turn_child(raw_data(argv[:]), missing, &pid, &input, &output, &err, strict)
		if strict do testing.expect(t, rc != 0 && pid < 0 && input < 0 && output < 0 && err < 0, "missing project fails before publishing a job")
		else do testing.expect(t, rc == 0, "ordinary callers retain their old fallback")
		if pid > 0 {
			code: i32
			for diri_proc_wait_nonblock(pid, &code) == 0 do diri_sleep_ms(1)
			for fd in ([3]i32{input, output, err}) do if fd >= 0 do diri_fd_close(fd)
			if !strict do testing.expect_value(t, code, 0)
		}
	}
}
