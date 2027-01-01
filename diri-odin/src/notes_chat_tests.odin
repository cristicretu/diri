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
	// What is lit is what is sent, word for word.
	f := Note_Chat_Form{lit = make(map[u64]bool, context.temp_allocator)}
	f.prompt.grow = true
	defer delete(f.prompt.ext, runtime.heap_allocator())
	note_chat_light(&f, &doc, i)
	testing.expect_value(t, note_chat_prompt(&doc, i, &f), "Check the mobile layout\n\nStorefront / Checkout\n\n> Only at 768px. Include steps to reproduce.")
	for j in ([]int{2, 5, 7}) do f.lit[text_hash(doc.blocks[j].id)] = true
	note_set_field_text(&f.prompt, " Safari only ")
	testing.expect_value(t, note_chat_prompt(&doc, i, &f), "Check the mobile layout\n\nStorefront / Checkout\n\n> Only at 375px\n> Only at 768px. Include steps to reproduce.\n> - [ ] Another job\n> - [x] Review copy\n\nSafari only")
	f.title_off = true
	f.lit = make(map[u64]bool, context.temp_allocator)
	testing.expect_value(t, note_chat_prompt(&doc, i, &f), "Check the mobile layout\n\nSafari only")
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

// The app off screen, with a private project and a socketpair in place of the daemon. DIRI_NOTE_CHAT_PNG
// also writes what it drew.
@(private = "file")
Nc_Env :: struct {
	home, png: string,
	saved:     string,
	data:      string,
	prev:      ^Model_Bank,
	peer:      int,
	ed:        ^Note_Editor_State,
	ready:     bool,
}

@(private = "file")
nc_begin :: proc(t: ^testing.T, e: ^Nc_Env, title, md: string) -> bool {
	e.peer = -1
	e.saved, e.data = test_home_save(), g_test_data_dir
	e.home = os.make_directory_temp("", "note-chat-*", context.allocator) or_else ""
	if !testing.expect(t, len(e.home) > 0) do return false
	g_test_data_dir = fmt.aprintf("%s/.diri-odin", e.home)
	_ = os.make_directory_all(g_test_data_dir)
	os.set_env("HOME", e.home)
	e.png = os.get_env("DIRI_NOTE_CHAT_PNG", context.allocator)
	g_sc.png = e.png
	diri_os_wake_owner_only(true)
	acp_test_pin_none()
	e.prev = models_bank_published()
	e.ready = true
	if !diri_os_headless_init(2, 1) do return false
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, e.home) do return false
	c := &g_app.client
	e.peer = int(ac_connect(c))
	if !testing.expect(t, e.peer >= 0) do return false
	per: [Agent_Provider][dynamic]Model_Entry
	per[.Claude] = make([dynamic]Model_Entry, 0, 2, context.temp_allocator)
	append(&per[.Claude], Model_Entry{id = "claude-opus-5-5", label = "Claude Opus 5.5", provider = .Claude, listed = true})
	append(&per[.Claude], Model_Entry{id = "claude-sonnet-5", label = "Claude Sonnet 5", provider = .Claude, listed = true})
	models_bank_publish(model_bank_build(&per, {.Claude = .Ok, .Codex = .Unavailable, .Gemini = .Unavailable, .Grok = .Unavailable, .Acp = .Unavailable}, 1, runtime.heap_allocator()))
	model_select_id(&g_app, "claude-opus-5-5")
	g_journal_test_gui_dir = fmt.aprintf("%s/journal", e.home)
	for &g in c.state.groups do _ = os.make_directory_all(g.path)
	c.state.groups[1].perm_mode = .Ask
	ni := create_note_session(&g_app, 0, "launch", title)
	e.ed = app_note_for_agent(&g_app, ni)
	if !testing.expect(t, e.ed != nil) do return false
	e.ed.active_block_idx = -1
	note_doc_from_markdown(&e.ed.doc, md)
	note_mark_dirty(e.ed, 0)
	sc_settle()
	return true
}

@(private = "file")
nc_end :: proc(e: ^Nc_Env) {
	note_chat_close()
	note_sources_free(&g_app.note_sources)
	g_note_fold = {}
	if e.ready {
		if e.peer >= 0 do ac_disconnect(&g_app.client, i32(e.peer))
		models_bank_publish(e.prev)
		if len(g_journal_test_gui_dir) > 0 {
			journal_close(&g_journal_gui.fd)
			delete(g_journal_gui.dir)
			g_journal_gui.dir = ""
			delete(g_journal_test_gui_dir)
			g_journal_test_gui_dir = ""
		}
		for used, i in g_app.note_used do if used do app_note_slot_release(&g_app, i)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		acp_test_unlock_dirs()
		diri_os_wake_owner_only(false)
		delete(g_test_data_dir)
	}
	g_sc.png = ""
	delete(e.png)
	test_home_restore(e.saved)
	g_test_data_dir = e.data
	os.remove_all(e.home)
	delete(e.home)
}

@(private = "file")
nc_move :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
}

@(private = "file")
nc_click :: proc(r: Rect, mods: u32 = 0) {
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	nc_move(x, y)
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1), mods = mods})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle()
}

@(private = "file")
nc_moves :: proc(ed: ^Note_Editor_State) -> bool {
	quads := make([]Quad, 8192, context.temp_allocator)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	th := theme_build(.Neutral, true, false)
	anim, _ := draw_note_editor(&dl, ed, g_note_pick.sheet, &th, size_metrics(.Default), -1, -1, false, true, 1.0 / 60, nil)
	return anim
}

// The words of block `i`, to click on.
@(private = "file")
nc_line :: proc(ed: ^Note_Editor_State, i: int) -> Rect {
	r := ed.geom[i].block
	return Rect{r.x + 30, r.y, 60, min(r.h, 20)}
}

// From the to-do to the chat and back, over the wire.
@(test)
test_note_chat_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Nc_Env
	defer nc_end(&e)
	if !nc_begin(t, &e, "Storefront launch", CHAT_NOTE_MD) do return
	ed, c, peer := e.ed, &g_app.client, i32(e.peer)
	was_mode := g_app.checkout.mode
	g_app.checkout.mode = .New_Worktree
	testing.expect(t, !note_chat_local_default(&g_app, c.state.groups[0].path))
	g_app.checkout.mode = was_mode
	f := &g_note_chat

	// "Ask agent" comes with the pointer and moves nothing.
	was_y := ed.geom[4].block.y
	r := nc_line(ed, 3)
	nc_move(r.x, r.y + 5)
	sc_settle()
	sc_shot("01-note")
	if !testing.expect(t, ed.geom[3].action.w > 0 && ed.geom[4].block.y == was_y, "the hovered to-do's action") do return
	testing.expect(t, ed.geom[1].action.w == 0 && ed.geom[7].action.w == 0, "only there, and not on a ticked one")
	line := ed.geom[3].block
	nc_click(ed.geom[3].action)
	if !testing.expect(t, f.open, "a click asks") do return
	testing.expect(t, ed.geom[3].block == line, "the clicked line stays under the pointer")
	testing.expect(t, f.controls[.Message].y >= ed.geom[4].block.y + ed.geom[4].block.h, "the box is under its details")
	testing.expect(t, ed.geom[5].block.y > f.controls[.Permission].y + f.controls[.Permission].h, "and the note goes on below")
	lit := [10]bool{0 = true, 3 = true, 4 = true}
	for want, i in lit do testing.expect_value(t, ed.geom[i].lamp, want ? 1 : -1)
	sc_shot("02-ask")
	sc_key(.Escape)
	testing.expect(t, !f.open && ed.doc.blocks[3].chat.n == 0 && ed.active_block_idx == 3)
	sc_settle()
	testing.expect(t, ed.geom[5].block.y == ed.geom[4].block.y + ed.geom[4].block.h + (ed.geom[5].block.y - ed.geom[4].block.y - ed.geom[4].block.h) && ed.geom[3].lamp == 0)
	sc_key(.Enter, MOD_CMD)
	if !testing.expect(t, f.open, "so does ⌘↩") do return
	sc_settle()

	// What can't be sent is said, and what was written stays.
	sc_text("Task")
	path, _ := note_file_path("launch", "")
	fd := note_lock(path)
	if !testing.expect(t, fd >= 0) do return
	testing.expect(t, !note_chat_send(&g_app, ed))
	diri_lock_file_release(fd)
	testing.expect(t, f.open && !ed.dirty && ed.doc.blocks[3].chat.n == 0)
	note_replace_str(&f.cwd, "ssh://example.invalid/project")
	testing.expect(t, !note_chat_send(&g_app, ed) && f.open && note_pick_is_open(), "no project: they are offered")
	sc_settle()
	sc_shot("03-projects")
	sc_key(.Escape)
	testing.expect(t, f.open && !note_pick_is_open(), "Esc closes the names first")
	note_replace_str(&f.cwd, c.state.groups[0].path)
	note_replace_str(&f.own.model_id, "model-not-installed")
	testing.expect(t, !note_chat_send(&g_app, ed) && f.open && ed.doc.blocks[3].chat.n == 0)
	note_replace_str(&f.own.model_id, "claude-opus-5-5")
	testing.expect(t, field_str(&f.prompt) == "Task")
	sc_settle()

	nc_click(f.controls[.Project])
	testing.expect(t, note_pick_is_open() && layer_blocked(&g_app, .Sheet) && layer_blocked(&g_app, .Sidebar_Peek))
	sc_key(g_note_pick.down ? .Down : .Up)
	sc_key(.Enter)
	sc_settle()
	testing.expect(t, f.cwd == c.state.groups[1].path && f.perm == .Ask, "a project brings its permissions")

	// The model picker is the composer's, and leaves the composer's own choice alone.
	nc_click(f.controls[.Agent])
	testing.expect(t, behavior_is_open(&g_app.beh, ID_MODE_MENU) && g_mln.note)
	sc_shot("04-model")
	if g, ok := model_line_row("claude-sonnet-5"); testing.expect(t, ok) do nc_click(Rect{g.hit.x + 20, g.hit.y, 40, g.hit.h})
	testing.expect(t, note_chat_model() == "claude-sonnet-5" && model_selected_id() == "claude-opus-5-5")
	testing.expect(t, !behavior_is_open(&g_app.beh, ID_MODE_MENU))
	note_chat_model_take("claude-opus-5-5")
	testing.expect(t, !strings.contains(ac_drain(peer), "\"op\":\"send\""))

	was := g_perm_ui.draft
	defer g_perm_ui.draft = was
	g_perm_ui.draft = .Full
	was_code, was_persistent := g_code_mode_draft, g_codex_persistent_draft
	defer g_code_mode_draft, g_codex_persistent_draft = was_code, was_persistent
	g_code_mode_draft, g_codex_persistent_draft = true, true
	note_set_field_text(&g_app.composer_field, "unrelated draft")
	defer field_clear(&g_app.composer_field)
	r = f.controls[.Send]
	sc_frame(Event{kind = .Mouse_Down, x = r.x+5, y = r.y+5, key = Key_Code(2)})
	testing.expect(t, f.open && ed.doc.blocks[3].chat.n == 0, "a double-click elsewhere that ends here doesn't send")
	nc_click(r)
	sc_shot("05-sent")
	if !testing.expect(t, !f.open && ed.doc.blocks[3].chat.n > 0) do return
	testing.expect(t, g_perm_ui.draft == .Full && !ed.doc.blocks[3].checked && app_note_for_agent(&g_app, g_app.active_agent) == ed)
	link := ed.doc.blocks[3].chat
	tid := strings.clone(string(link.id[:link.n]))
	defer delete(tid)
	sent := ac_drain(peer)
	testing.expect(t, strings.count(sent, "\"op\":\"send\"") == 1)
	for part in ([]string{tid, "Task", "768px", "website", "claude-opus-5-5", "\"perm_mode\":\"ask\""}) do testing.expect(t, strings.contains(sent, part), part)
	testing.expect(t, field_str(&g_app.composer_field) == "unrelated draft" && g_code_mode_draft && g_codex_persistent_draft)
	field_clear(&g_app.composer_field)
	testing.expect(t, !strings.contains(sent, "unrelated draft") && !strings.contains(sent, "code_mode") && !strings.contains(sent, "codex_persistent"))
	testing.expect(t, !strings.contains(sent, "375px") && !strings.contains(sent, "Budget"))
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
	// Only a real roster echo of our exact ID can turn "Starting" into work.
	testing.expect(t, daemon_client_apply_line(c, strings.to_string(wire)))
	sc_settle()
	testing.expect(t, send_instant_find(c, tid) == nil)
	ai := find_agent_idx_by_id(&g_app, tid)
	if !testing.expect(t, ai >= 0) do return
	chk, action := ed.geom[3].check, ed.geom[3].action
	testing.expect(t, action.w > 0 && action.y < ed.geom[4].block.y, "its agent is level with the to-do")
	was_still := g_marks_still
	defer g_marks_still = was_still
	g_marks_still = false
	sc_frame()
	testing.expect(t, note_chat_row(&g_app, tid).state == .Working && ed.geom[3].line == 1 && !strings.contains(note_chat_row(&g_app, tid).label, tid[len(tid)-5:]))
	testing.expect_value(t, note_chat_row(&g_app, tid).name, "Opus 5.5")
	sc_shot("06-working")
	next := ed.geom[5].block.y
	nc_click(chk)
	testing.expect(t, ed.doc.blocks[3].checked && ed.geom[3].agent == {} && ed.geom[3].action.y == ed.geom[3].block.y, "ticked: the agent has gone")
	sc_shot("07-ticked")
	nc_click(chk)
	testing.expect(t, !ed.doc.blocks[3].checked && ed.geom[3].agent != {} && ed.geom[5].block.y == next)
	testing.expect(t, note_save_now(ed))
	live := app_store_thread_for_agent(&g_app, ai)
	if !testing.expect(t, live != nil) do return
	live.running = false
	g_app.agents[ai].turn = .Connecting
	sc_frame()
	testing.expect(t, note_chat_row(&g_app, tid).label == "Starting")
	g_app.agents[ai].turn = .Idle
	append(&live.messages, Store_Message{text = strings.clone("**The product grid overflowed.** I fixed it.\n\nMore below.")})
	nc_move(50, 50)
	sc_settle()
	testing.expect(t, ed.geom[3].line == 0 && !ed.doc.blocks[3].checked && chk == ed.geom[3].check)
	testing.expect_value(t, note_chat_row(&g_app, tid).label, "The product grid overflowed. I fixed it.")
	sc_shot("08-answered")
	live.pending_ask.id, live.running = strings.clone("q-1"), true
	append(&live.pending_ask.questions, Agent_Question{question = strings.clone("Should the grid scroll, or wrap?")})
	g_app.agents[ai].turn, g_app.agents[ai].needs_attention = .Working, true
	sc_settle()
	testing.expect(t, note_chat_row(&g_app, tid).label == "asks you" && note_chat_row(&g_app, tid).state == .Asks && ed.hit_n == 1)
	sc_shot("08-asks")
	pending_ask_destroy(&live.pending_ask)
	live.running = false
	g_app.agents[ai].turn, g_app.agents[ai].needs_attention = .Idle, false
	sc_settle()
	note_editor_open(ed, "launch")
	sc_settle()
	testing.expect(t, ed.doc.blocks[3].chat == link)
	note_mark_dirty(ed, g_app.elapsed_sec)
	busy := note_lock(note_file_path("launch", "") or_else "")
	if !testing.expect(t, busy >= 0) do return
	nc_click(ed.geom[3].action)
	testing.expect(t, ed.answer_open == link.id && app_note_for_agent(&g_app, g_app.active_agent) == ed, "a click reads its answer in the note")
	sc_shot("08-read")
	if !testing.expect(t, ed.hit_n == 1) do return
	nc_click(ed.hits[0].r)
	diri_lock_file_release(busy)
	testing.expect(t, app_active_thread_id(&g_app) == tid)
	ni := find_note_agent_by_id(&g_app, "launch")
	si, pi := find_split_for_agent(&g_app, ni)
	sj, pj := find_split_for_agent(&g_app, ai)
	testing.expect(t, si >= 0 && si == sj && pj == pi + 1, "the chat opens to the right of the note")
	sc_shot("09-beside")
	// Rebuild the index just as on launch. Dragging over the title selects;
	// clicking it returns to the original of the two identical to-dos.
	note_sources_free(&g_app.note_sources)
	_ = notes_list_summaries("", context.temp_allocator, &g_app.note_sources)
	sc_settle()
	hits := &g_app.note_hits[pj+1]
	if !testing.expect(t, hits.link == link && hits.r.w > 40) do return
	hit := hits.r
	sc_frame(Event{kind = .Mouse_Down, x = hit.x+2, y = hit.y+4, key = Key_Code(1)})
	nc_move(hit.x+hit.w-1, hit.y+4)
	sc_frame(Event{kind = .Mouse_Up, x = hit.x+hit.w-1, y = hit.y+4})
	testing.expect(t, app_active_thread_id(&g_app) == tid && g_app.words_sel.active)
	testing.expect_value(t, chat_selected_words(&g_app), "Storefront launch")
	sc_settle()
	nc_click(hits.r)
	testing.expect(t, g_app.active_agent == ni && ed.active_block_idx == 3 && split_active_index(&g_app) == si)
	sc_shot("10-return")
	select_agent(&g_app, ai)
	split_remove_pane(&g_app, si, pj)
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
	nc_click(ed.geom[3].action)
	reopen := ac_drain(peer)
	testing.expect(t, strings.contains(reopen, "journal_reopen") && strings.contains(reopen, tid) && !strings.contains(reopen, "\"op\":\"send\""))
	testing.expect(t, daemon_client_apply_line(c, strings.to_string(wire)))
	sc_settle()
	testing.expect(t, app_active_thread_id(&g_app) == tid)
	si, _ = find_split_for_agent(&g_app, find_note_agent_by_id(&g_app, "launch"))
	testing.expect(t, si >= 0, "beside the note again")
	g_search.pending_open_len, g_search.pending_open_note = 0, false
	select_agent(&g_app, find_note_agent_by_id(&g_app, "launch"))
	sc_settle()

	// ⌥-click forgets the chat, ⌘Z remembers it. The chat itself goes on.
	nc_click(ed.geom[3].action, MOD_ALT)
	testing.expect(t, !f.open && ed.doc.blocks[3].chat.n == 0 && store_find_thread(&c.state, tid) >= 0)
	testing.expect(t, note_source_link(&g_app, tid).n == 0 && !note_source_open(&g_app, link))
	testing.expect(t, note_editor_undo(ed, false, g_app.elapsed_sec) && ed.doc.blocks[3].chat == link)
	testing.expect(t, note_source_link(&g_app, tid) == link)
	note_chat_unlink(ed, 3, g_app.elapsed_sec)
	note_bsel_clear(ed)

	// Someone else links the to-do first: nothing is sent.
	note_chat_open(&g_app, ed, 3)
	if !testing.expect(t, f.open) do return
	other: Note_Doc
	defer note_doc_destroy(&other)
	testing.expect(t, note_doc_load("launch", &other))
	other.blocks[3].chat = note_chat_link("t-99-c6666")
	testing.expect(t, note_doc_save(&other))
	ed.disk_stamp = 0
	testing.expect(t, !note_chat_send(&g_app, ed) && !strings.contains(ac_drain(peer), "\"op\":\"send\""))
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

	// The daemon refused one, and the person closed it: the journal says so, or it would come back.
	refused := strings.clone(send_instant_begin(c, 0, "claude-opus-5-5", "refused", c.state.groups[0].path, nil, .Default, false, note_perm = .Ask), context.temp_allocator)
	pr := send_instant_find(c, refused)
	if !testing.expect(t, pr != nil && send_instant_note_refused(c, refused, pr.jid)) do return
	sync_app_from_daemon(&g_app)
	ri := find_agent_idx_by_id(&g_app, refused)
	if !testing.expect(t, ri >= 0) do return
	_ = ac_drain(peer)
	close_session_at(&g_app, ri)
	testing.expect(t, !strings.contains(ac_drain(peer), "delete_thread"))
	log, _ := os.read_entire_file_from_path(fmt.tprintf("%s/%s", g_journal_test_gui_dir, JOURNAL_THREADS_FILE), context.temp_allocator)
	testing.expect(t, strings.contains(string(log), fmt.tprintf(`{{"r":"x","th":"%s"`, refused)))
}

@(private = "file")
NC_LONG_MD :: "Everything we still owe the launch, in the order it has to happen.\n## Checkout\n- [ ] Check the mobile layout of the whole checkout, from the cart to the receipt, on every phone we support and in both orientations\n  - Only at 375px, where the product grid overflows and the total slides under the button\n  - Compare with https://example.com/a-very-long-address-without-any-break-in-it-at-all-that-has-to-wrap-somewhere\n- [ ] Ship\n```\nconst grid = 1\n```\n| a | b |\n| - | - |\n| 1 | 2 |\n## Budget\nKeep this private.\n- [x] Review copy\nOne\n\nTwo\n\nThree\n\nFour\n\nFive\n- [ ] The last one"

// Choosing lines, the keys, and the note staying where it is.
@(test)
test_note_ask_lines :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Nc_Env
	defer nc_end(&e)
	if !nc_begin(t, &e, "Storefront launch and everything that has to be true before we can call it done", NC_LONG_MD) do return
	ed := e.ed
	f := &g_note_chat
	find :: proc(ed: ^Note_Editor_State, text: string) -> int {
		for &b, i in ed.doc.blocks do if strings.has_prefix(b.text, text) do return i
		return -1
	}
	todo, ship, budget, private := find(ed, "Check the"), find(ed, "Ship"), find(ed, "Budget"), find(ed, "Keep this")
	if !testing.expect(t, todo > 0 && ship > todo && private == budget + 1) do return
	msg :: proc(ed: ^Note_Editor_State, i: int) -> string {return note_chat_prompt(&ed.doc, i, &g_note_chat)}

	note_chat_open(&g_app, ed, todo)
	sc_frame()
	sc_frame()
	sc_shot("20-opening")
	sc_settle()
	sc_shot("21-long")
	testing.expect(t, !nc_moves(ed), "at rest nothing asks for another frame")
	note_ask_cancel(ed)
	sc_settle(60)
	testing.expect(t, !nc_moves(ed))
	note_chat_open(&g_app, ed, todo)
	sc_settle()
	nc_click(nc_line(ed, private))
	testing.expect(t, strings.has_suffix(msg(ed, todo), "\n> Keep this private.") && ed.geom[private].lamp == 1 && f.open, "a click on a line sends it too")
	nc_click(nc_line(ed, private))
	testing.expect(t, !strings.contains(msg(ed, todo), "private"), "and another leaves it out")
	nc_click(nc_line(ed, todo + 1))
	testing.expect(t, !strings.contains(msg(ed, todo), "375px") && strings.contains(msg(ed, todo), "Compare with"))
	nc_click(nc_line(ed, todo))
	testing.expect(t, note_chat_is_lit(f, &ed.doc.blocks[todo]) && f.open, "the to-do itself always goes")
	nc_click(ed.title_r)
	nc_move(20, 740)
	sc_settle()
	testing.expect(t, f.title_off && ed.title_lamp == -1)
	nc_click(ed.title_r)
	testing.expect(t, strings.contains(msg(ed, todo), "call it done / Checkout"))

	// A drag takes every line it passes.
	a, b := nc_line(ed, ship), nc_line(ed, private)
	sc_frame(Event{kind = .Mouse_Down, x = a.x, y = a.y + 5, key = Key_Code(1)})
	nc_move(b.x, b.y + 5)
	sc_frame(Event{kind = .Mouse_Up, x = b.x, y = b.y + 5})
	nc_move(20, 740)
	sc_settle()
	for i in ship ..= private do testing.expect(t, note_chat_is_lit(f, &ed.doc.blocks[i]))
	testing.expect(t, strings.contains(msg(ed, todo), "const grid = 1") && strings.contains(msg(ed, todo), "| 1 | 2 |"))
	sc_shot("22-painted")

	// The keys are the message's, and never the note's.
	text := strings.clone(note_doc_to_markdown(&ed.doc))
	defer delete(text)
	sc_text("one")
	sc_key(.Enter, MOD_SHIFT)
	sc_text("two")
	testing.expect_value(t, field_str(&f.prompt), "one\ntwo")
	sc_key(.Z, MOD_CMD)
	testing.expect(t, field_str(&f.prompt) != "one\ntwo" && f.open)
	for _ in 0 ..< 6 do sc_key(.Z, MOD_CMD)
	testing.expect(t, note_doc_to_markdown(&ed.doc, context.temp_allocator) == text && f.open, "⌘Z stays in the message")
	for want in ([5]Note_Chat_Control{.Agent, .Project, .Permission, .Send, .Message}) {
		sc_key(.Tab)
		testing.expect_value(t, f.focus, want)
	}
	sc_key(.Tab, MOD_SHIFT)
	sc_key(.Tab, MOD_SHIFT)
	testing.expect(t, f.focus == .Permission)
	sc_key(.Enter)
	testing.expect(t, note_pick_is_open())
	sc_settle()
	sc_shot("23-permissions")
	before := f.perm
	sc_key(g_note_pick.down ? .Down : .Up)
	sc_key(.Enter)
	sc_settle()
	testing.expect(t, f.perm != before && f.perm_picked)
	for i in 0 ..< 12 do sc_text(i % 2 == 0 ? "a long message that goes on and on, " : "with\u00a0unbreakableunbreakableunbreakable words ")
	for _ in 0 ..< 4 do sc_key(.Enter, MOD_SHIFT)
	sc_settle()
	testing.expect(t, f.text.h > f.clip.h, "a long message scrolls in its box")
	sc_shot("24-long-message")

	// Beside the text: only an empty message is let go.
	away := Rect{ed.content_x + ed.content_w + 20, ed.geom[todo].block.y, 4, 4}
	nc_click(away)
	testing.expect(t, f.open)
	note_set_field_text(&f.prompt, "")
	nc_click(away)
	testing.expect(t, !f.open)

	// The last line of the note: the box is brought into view, the to-do stays in it.
	last := find(ed, "The last one")
	note_chat_open(&g_app, ed, last)
	sc_settle(80)
	vp_bottom := g_note_pick.sheet.y + g_note_pick.sheet.h
	testing.expectf(t, f.controls[.Permission].h > 0 && f.controls[.Permission].y + f.controls[.Permission].h <= vp_bottom && ed.geom[last].block.y > g_note_pick.sheet.y, "box at %v, sheet to %v", f.controls[.Permission], vp_bottom)
	sc_shot("25-last")
	ed.scroll.offset = 0
	sc_settle()
	testing.expect(t, f.controls == {}, "scrolled away: nothing of it to press")
	sc_text("a")
	sc_settle(60)
	testing.expect(t, f.controls[.Permission].h > 0, "typing brings it back")
	note_set_field_text(&f.prompt, "")
	was_dark := g_app.dark_mode
	g_app.dark_mode = !was_dark
	sc_settle()
	sc_shot("26-last-light")
	g_app.dark_mode = was_dark
	note_ask_cancel(ed)
	sc_settle()

	// In a narrow pane, with the longest names there are.
	note_replace_str(&g_app.client.state.groups[1].name, "a-project-with-a-name-nobody-would-choose")
	select_agent(&g_app, find_note_agent_by_id(&g_app, "launch"))
	testing.expect(t, split_put(&g_app, find_agent_idx_by_id(&g_app, "s-a"), g_app.active_agent, .Right))
	select_agent(&g_app, find_note_agent_by_id(&g_app, "launch"))
	sc_settle()
	r := nc_line(ed, todo)
	nc_move(r.x, r.y + 5)
	sc_settle()
	sc_shot("27-over-long-line")
	note_chat_open(&g_app, ed, todo)
	note_chat_project_take(&g_app, g_app.client.state.groups[1].path)
	sc_settle(60)
	box := f.controls[.Message]
	testing.expect(t, f.controls[.Permission].x + f.controls[.Permission].w <= box.x + box.w && f.controls[.Project].w > 40)
	sc_shot("28-narrow")
	nc_click(f.controls[.Project])
	sc_settle()
	sc_shot("29-narrow-projects")
	sc_key(.Escape)
	note_ask_cancel(ed)
	sc_settle()

	// Every skin.
	was_skin := g_app.skin
	note_chat_open(&g_app, ed, todo)
	for id in SKIN_BUILTIN_ORDER {
		g_app.skin = id
		sc_settle()
		testing.expect(t, f.controls[.Send].w > 0)
		sc_shot(fmt.tprintf("30-skin-%v", id))
	}
	g_app.skin = was_skin
	sc_settle()

	// Nothing left standing when the note goes.
	nc_click(f.controls[.Agent])
	testing.expect(t, g_mln.note)
	g_app.active_agent = -1
	sc_settle()
	testing.expect(t, !g_mln.note && !note_pick_is_open())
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

// A note's file taken away, or in a folder without file locks: what is typed is still saved.
@(test)
test_note_saves_without_file_or_lock :: proc(t: ^testing.T) {
	defer save_kept_forget()
	defer free_all(context.temp_allocator)
	dir := os.make_directory_temp("", "note-save-*", context.allocator) or_else ""
	if !testing.expect(t, len(dir) > 0) do return
	defer {os.remove_all(dir); delete(dir)}
	doc, back: Note_Doc
	defer note_doc_destroy(&doc)
	defer note_doc_destroy(&back)
	note_doc_init(&doc, "launch", "Launch", "")
	_ = note_insert_block(&doc, 0, .Todo_Item, "Layout")
	testing.expect(t, note_doc_save(&doc, dir))
	path, _ := note_file_path("launch", dir)
	_ = os.remove(path)
	note_replace_str(&doc.blocks[0].text, "Layout, edited")
	testing.expect(t, note_doc_write(&doc, dir, false) == .Saved, "written again")
	testing.expect(t, note_doc_load("launch", &back, dir) && back.blocks[0].text == "Layout, edited")

	// The same for one that waits after its editor closed.
	body, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	held := note_lock(path)
	testing.expect(t, held >= 0 && !save_note_or_keep(path, string(body), string(body), note_path_stamp(path), doc.disk_hash))
	_ = os.remove(path)
	testing.expect(t, !save_kept_retry(now = true) && save_kept_any(), "not while someone writes")
	diri_lock_file_release(held)
	testing.expect(t, save_kept_retry(now = true) && os.exists(path))

	// No locks here: a folder where the lock file goes.
	lock := fmt.tprintf("%s.lock", path)
	_ = os.remove(lock)
	_ = os.make_directory(lock)
	fd := note_lock(path)
	testing.expect(t, fd < 0 && fd != NOTE_LOCK_HELD)
	note_replace_str(&doc.blocks[0].text, "Once more")
	testing.expect(t, note_doc_write(&doc, dir, false) == .Saved)
	testing.expect(t, note_doc_write(&back, dir, false) == .Changed, "an old copy still can't replace it")
	testing.expect(t, note_doc_delete_file("launch", dir))
}

// The phone or an agent sends the whole text again: what didn't change is still the same block.
@(test)
test_note_replaced_text_keeps_its_blocks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	build :: proc(doc: ^Note_Doc) {
		note_doc_destroy(doc)
		note_doc_from_markdown(doc, CHAT_NOTE_MD)
		doc.blocks[3].chat = note_chat_link("t-1-caaaa")
	}
	id :: proc(doc: ^Note_Doc, text: string, nth := 0) -> string {
		n := nth
		for &b in doc.blocks do if b.text == text {
			if n == 0 do return b.id
			n -= 1
		}
		return ""
	}
	owner :: proc(doc: ^Note_Doc) -> (text: string) {
		for &b, i in doc.blocks do if b.chat.n > 0 do text = fmt.tprintf("%s%d %s", text, i, b.text)
		return
	}
	swap :: proc(from, to: string) -> string {
		out, _ := strings.replace(CHAT_NOTE_MD, from, to, 1, context.temp_allocator)
		return out
	}
	doc: Note_Doc
	defer note_doc_destroy(&doc)

	build(&doc)
	note_doc_replace_markdown(&doc, CHAT_NOTE_MD)
	for &b, i in doc.blocks do testing.expect_value(t, b.id, fmt.tprintf("b-%d", i + 1))
	testing.expect_value(t, owner(&doc), "3 Check the mobile layout")

	// One line edited, one added, one gone.
	build(&doc)
	note_doc_replace_markdown(&doc, swap("## Checkout", "## Checkout page\n- [ ] New first"))
	testing.expect(t, id(&doc, "Budget") == "b-9" && id(&doc, "Only at 375px") == "b-3")
	testing.expect(t, len(id(&doc, "New first")) > 0 && note_find_block(&doc, "b-2") == note_find_block(&doc, "b-3") - 1)
	testing.expect_value(t, owner(&doc), "4 Check the mobile layout")
	build(&doc)
	note_doc_replace_markdown(&doc, swap("- [x] Review copy\n", ""))
	testing.expect(t, id(&doc, "Budget") == "b-9" && note_find_block(&doc, "b-8") < 0)

	// The linked line itself: edited keeps its chat, other words on the line don't take it.
	build(&doc)
	note_doc_replace_markdown(&doc, swap("layout\n  - Only at 768px", "layout on iPad\n  - Only at 768px"))
	testing.expect_value(t, owner(&doc), "3 Check the mobile layout on iPad")
	build(&doc)
	note_doc_replace_markdown(&doc, swap("- [ ] Check the mobile layout\n  - Only at 768px", "- [ ] Write the changelog\n  - Only at 768px"))
	testing.expect(t, owner(&doc) == "" && id(&doc, "Write the changelog") == "b-4")
	// One of two twins is gone: no telling which.
	build(&doc)
	note_doc_replace_markdown(&doc, swap("- [ ] Check the mobile layout\n  - Only at 375px\n", ""))
	testing.expect_value(t, owner(&doc), "")
	// Moved.
	build(&doc)
	note_doc_replace_markdown(&doc, strings.concatenate({"Keep this private.\n", swap("\nKeep this private.", "")}, context.temp_allocator))
	testing.expect(t, doc.blocks[0].id == "b-10")
	seen := make(map[string]bool, context.temp_allocator)
	for &b in doc.blocks {
		testing.expect(t, !seen[b.id])
		seen[b.id] = true
	}

	// And in the note open on the Mac, with a line being written: nothing twice, the caret stays.
	base, theirs, mine: Note_Doc
	defer for d in ([3]^Note_Doc{&base, &theirs, &mine}) do note_doc_destroy(d)
	for d in ([3]^Note_Doc{&base, &theirs, &mine}) do build(d)
	note_replace_str(&mine.blocks[9].text, "Keep this very private.")
	note_doc_replace_markdown(&theirs, swap("## Checkout", "## Checkout page"))
	renamed := make(map[string]string, context.temp_allocator)
	note_doc_merge(&mine, &base, &theirs, &renamed)
	testing.expect_value(t, len(mine.blocks), 10)
	testing.expect(t, mine.blocks[0].text == "Checkout page" && mine.blocks[9].text == "Keep this very private." && mine.blocks[9].id == "b-10")
	testing.expect_value(t, owner(&mine), "3 Check the mobile layout")
}

@(test)
test_note_chat_link_stays_with_its_words :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	vp := Rect{0, 0, 900, 700}
	link := note_chat_link("t-1-caaaa")
	open :: proc(ed: ^Note_Editor_State, link: Note_Chat_Link, cursor: int) {
		nt_free(ed)
		nt_editor(ed, []Note_Block_Kind{.Todo_Item, .Todo_Item}, []string{"Fix the header", "Next"})
		ed.doc.blocks[0].chat = link
		note_focus_block(ed, 0, false, cursor)
	}
	ed: Note_Editor_State
	defer nt_free(&ed)

	// Return before the words makes room above them.
	open(&ed, link, 0)
	was := strings.clone(ed.doc.blocks[0].id, context.temp_allocator)
	_, _ = note_editor_handle_event(&ed, nt_key(.Enter), vp, 1)
	testing.expect(t, len(ed.doc.blocks) == 3 && ed.doc.blocks[0].text == "" && ed.doc.blocks[0].kind == .Todo_Item && ed.doc.blocks[0].chat.n == 0)
	testing.expect(t, ed.doc.blocks[1].text == "Fix the header" && ed.doc.blocks[1].id == was && ed.doc.blocks[1].chat == link)
	testing.expect(t, ed.active_block_idx == 1 && ed.active_field.cursor == 0 && field_str(&ed.active_field) == "Fix the header")
	// In the middle, the first half keeps it as before.
	open(&ed, link, 3)
	_, _ = note_editor_handle_event(&ed, nt_key(.Enter), vp, 1)
	testing.expect(t, ed.doc.blocks[0].text == "Fix" && ed.doc.blocks[0].chat == link && ed.doc.blocks[1].chat.n == 0 && ed.active_block_idx == 1)

	// Several lines pasted at the end, in the middle and before the words.
	for at in ([3]int{14, 3, 0}) {
		open(&ed, link, at)
		testing.expect(t, note_paste_multiline_into_block(&ed, "- [ ] one\n- [ ] two", 1))
		n, i := 0, -1
		for &b, k in ed.doc.blocks do if b.chat.n > 0 {
			n += 1
			i = k
		}
		if !testing.expectf(t, n == 1 && ed.doc.blocks[i].id == was, "cursor %d: %d linked", at, n) do continue
		testing.expect(t, strings.contains(ed.doc.blocks[i].text, at == 0 ? "Fix the header" : "Fix"))
		testing.expect(t, note_editor_undo(&ed, false, 2) && len(ed.doc.blocks) == 2 && ed.doc.blocks[0].chat == link && ed.doc.blocks[0].id == was)
		testing.expect(t, note_editor_undo(&ed, true, 3) && ed.doc.blocks[i].chat == link)
	}

	// ⌘⏎ with nothing to ask leaves the list.
	for checked in ([2]bool{false, true}) {
		open(&ed, {}, 0)
		if checked do ed.doc.blocks[0].checked = true
		else do note_set_field_text(&ed.active_field, "", true)
		_, _ = note_editor_handle_event(&ed, nt_key(.Enter, MOD_CMD), vp, 1)
		testing.expect(t, !g_note_chat.open && len(ed.doc.blocks) == 3 && ed.doc.blocks[1].kind == .Paragraph && ed.active_block_idx == 1)
	}
}

// Deleted here, then someone else writes to the note: ⌘Z still brings the to-do back with its chat.
@(test)
test_note_chat_undo_after_other_writer :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ed: Note_Editor_State
	defer nt_free(&ed)
	link := note_chat_link("t-1-caaaa")
	for taken in ([2]bool{false, true}) {
		nt_free(&ed)
		nt_editor(&ed, []Note_Block_Kind{.Todo_Item, .Todo_Item, .Paragraph}, []string{"Fix the header", "Next", "x"})
		note_replace_str(&ed.doc.id, taken ? "undo-link-b" : "undo-link-a")
		defer _ = note_doc_delete_file(taken ? "undo-link-b" : "undo-link-a")
		_ = note_doc_delete_file(ed.doc.id)
		ed.doc.disk_hash = 0
		ed.doc.blocks[0].chat = link
		if !testing.expect(t, note_doc_save(&ed.doc)) do return
		note_base_set(&ed)
		note_bsel_set(&ed, 0, 0)
		testing.expect(t, note_bsel_delete(&ed, 1) && len(ed.doc.blocks) == 2)
		other: Note_Doc
		defer note_doc_destroy(&other)
		if !testing.expect(t, note_doc_load(ed.doc.id, &other)) do return
		note_replace_str(&other.blocks[2].text, "x, from an agent")
		if taken {
			other.blocks[0].chat = {}
			other.blocks[1].chat = link
		}
		testing.expect(t, note_doc_save(&other))
		ed.disk_stamp = 1 // whatever the clock says, the file is newer
		testing.expect(t, note_take_disk(&ed) && len(ed.doc.blocks) == 2 && ed.doc.blocks[1].text == "x, from an agent")
		testing.expect(t, note_editor_undo(&ed, false, 2) && ed.doc.blocks[0].text == "Fix the header")
		testing.expect(t, ed.doc.blocks[0].chat == (taken ? Note_Chat_Link{} : link))
	}
}

@(test)
test_note_backlink :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	note_doc_init(&doc, "launch", "Test", "")
	note_doc_from_markdown(&doc, "## Test\n- [ ] Hello\n- [ ] Hello")
	f := Note_Chat_Form{lit = make(map[u64]bool, context.temp_allocator)}
	note_chat_light(&f, &doc, 2)
	note_set_field_text(&f.prompt, "Test")
	msg := note_chat_prompt(&doc, 2, &f)
	testing.expect_value(t, msg, "Hello\n\nTest / Test\n\nTest")
	title := note_caption(msg, f.caption)
	testing.expect_value(t, title, "Test")
	testing.expect_value(t, note_caption("Hello\n\nTest / Test", f.caption), "")
	testing.expect_value(t, note_caption(msg, {}), "")
	f.title_off = true
	no_title := note_chat_prompt(&doc, 2, &f)
	testing.expect_value(t, no_title, "Hello\n\nTest\n\nTest")
	testing.expect_value(t, note_caption(no_title, f.caption), "")
	index: Note_Sources
	defer note_sources_free(&index)
	link := note_chat_link("t-1-c456")
	note_source_add(&index, link, "one", "b-2")
	note_source_add(&index, link, "two", "b-2")
	testing.expect(t, len(index[link.id].note) == 0)
}

@(test)
test_note_backlink_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	was_dt := g_frame_test_dt
	g_frame_test_dt = 1.0 / 60
	defer g_frame_test_dt = was_dt
	for title, i in ([3]string{"Test", "Storefront launch and everything that has to be true before we can call it done", "Test"}) {
		e: Nc_Env
		defer nc_end(&e)
		off := i == 2
		if !nc_begin(t, &e, title, off ? "## Test\n- [ ] Give me a hi\n- [ ] Give me a hi" : "- [ ] Give me a hi\n- [ ] Give me a hi") do return
		ed, ni := e.ed, g_app.active_agent
		idx := len(ed.doc.blocks) - 1
		g_app.client.state.groups[0].perm_mode = .Ask
		note_chat_open(&g_app, ed, idx)
		sc_settle()
		if off do nc_click(ed.title_r)
		if !testing.expect(t, g_note_chat.title_off == off && note_chat_send(&g_app, ed)) do return
		link := ed.doc.blocks[idx].chat
		tid := strings.clone(string(link.id[:link.n]))
		defer delete(tid)
		defer send_instant_forget(&g_app.client, tid)
		sc_settle()
		ai := find_agent_idx_by_id(&g_app, tid)
		if !testing.expect(t, ai >= 0) do return
		ni = find_note_agent_by_id(&g_app, "launch") // the newest is listed first, and the chat may be a second newer
		select_agent(&g_app, ai)
		nc_move(30, 50)
		sc_settle()
		hit := &g_app.note_hits[0]
		if !testing.expect(t, hit.link == link && (off ? hit.r.w == 24 : hit.r.w > 40)) do return
		if i == 0 {
			sc_shot("main")
			nc_move(hit.r.x + 10, hit.r.y + 6)
			sc_settle(45)
			sc_shot("hover")
		}
		if off do sc_shot("icon")
		nc_click(hit.r)
		testing.expect(t, g_app.active_agent == ni && ed.active_block_idx == idx)
		note_chat_beside(&g_app, ai)
		sc_settle()
		si, pi := find_split_for_agent(&g_app, ai)
		if !testing.expect(t, si >= 0 && pi > 0) do return
		hit = &g_app.note_hits[pi+1]
		r := hit.r
		select_agent(&g_app, ni)
		note_focus_block(ed, 0)
		nc_move(30, 50)
		sc_settle()
		if !testing.expect(t, g_app.active_agent == ni && hit.r == r && hit.link == link && (off ? r.w == 24 : r.w > 40)) do return
		sc_shot(off ? "split-icon" : i == 0 ? "split" : "long")
		nc_move(r.x + 10, r.y + 6)
		sc_settle(45)
		testing.expect(t, g_app.active_agent == ni && hit.hover.value > 0.9)
		if i == 0 do sc_shot("split-hover")
		nc_click(r)
		testing.expect(t, g_app.active_agent == ni && ed.active_block_idx == idx && split_active_index(&g_app) == si)
		if !off do continue
		// The heading is named like the omitted title. Only the icon is live.
		other: Note_Doc
		defer note_doc_destroy(&other)
		if !testing.expect(t, note_doc_load("launch", &other)) do return
		note_replace_str(&other.title, "Renamed")
		for _ in 0 ..< 35 do _ = note_insert_block(&other, len(other.blocks), .Paragraph, "Earlier entry")
		testing.expect(t, note_move_block(&other, 2, len(other.blocks)-1) && note_doc_save(&other))
		nc_click(hit.r)
		if !testing.expect(t, app_note_for_agent(&g_app, g_app.active_agent) == ed && ed.active_block_idx > 30 && ed.doc.blocks[ed.active_block_idx].chat == link && ed.scroll.offset > 0) do return
		sc_shot("13-reordered")
		testing.expect(t, note_doc_delete_file("launch") && !note_source_open(&g_app, link) && note_doc_stamp("launch") == 0)
	}
}

@(private = "file")
NC_AGENTS_MD :: "## Checkout\n- [ ] Fix the order total on tablets\n  - Only at 768px. Include steps to reproduce.\n- [ ] Send the receipt from our own address\n- [ ] Shorten long product names\n- [ ] Check https://staging.storefront.example/checkout?coupon=NEWYEAR2027&items=14&ref=a-very-long-reference-nobody-can-break when the coupon is applied last, on every phone\n## Support\nMost refund questions are about the total changing after the coupon is applied.\n- [ ] Find why refunds take two tries\n- [ ] お支払い合計を一行に収める\n- [ ] Write to Mara"

// Agents in every state, beside the text and in the margin, down to the narrowest pane.
@(test)
test_note_agents :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Nc_Env
	defer nc_end(&e)
	if !nc_begin(t, &e, "Storefront launch", NC_AGENTS_MD) do return
	ed, c, peer := e.ed, &g_app.client, i32(e.peer)
	was_dt := g_frame_test_dt
	was_still, was_open, was_sp := g_marks_still, g_app.sidebar_open, g_app.sidebar_open_sp
	defer g_marks_still, g_app.sidebar_open, g_app.sidebar_open_sp = was_still, was_open, was_sp
	g_marks_still = false
	TOTAL, RECEIPT, NAMES, LONG, REFUND, JA, MARA :: 1, 3, 4, 5, 8, 9, 10
	Case :: struct {id: string, block: int}
	cases := [6]Case{{"t-1-caaaa", TOTAL}, {"t-1-cbbbb", RECEIPT}, {"t-1-ccccc", NAMES}, {"t-1-cdddd", LONG}, {"t-1-ceeee", REFUND}, {"t-1-cffff", JA}}
	for k, n in cases {
		note_replace_str(&c.state.threads[n + 1].id, k.id)
		ed.doc.blocks[k.block].chat = note_chat_link(k.id)
	}
	c.roster_version += 1
	sync_app_from_daemon(&g_app)
	for k, n in cases {
		ai := find_agent_idx_by_id(&g_app, k.id)
		live := app_store_thread_for_agent(&g_app, ai)
		if !testing.expect(t, live != nil) do return
		a := &g_app.agents[ai]
		switch n {
		case 0: a.turn, live.running = .Working, true
		case 1:
			a.turn, a.needs_attention, live.running = .Working, true, true
			live.pending_ask.id, live.pending_ask.provider = strings.clone("q-7"), strings.clone("claude")
			q := Agent_Question{question = strings.clone("Which address should receipts come from?")}
			append(&q.options, Agent_Question_Option{label = strings.clone("receipts@storefront.example"), description = strings.clone("Already set up for sending")})
			append(&q.options, Agent_Question_Option{label = strings.clone("hello@storefront.example")})
			append(&live.pending_ask.questions, q)
		case 2:
			live.updated_at = diri_now_unix()
			append(&live.messages, Store_Message{from_user = true, text = strings.clone("Shorten long product names")})
			append(&live.messages, Store_Message{text = strings.clone("Names longer than two lines now end in “…”.\n\n## What changed\n- `ProductRow.tsx` clamps the name\n- The full name is in the title\n\n```\ncode\n```")})
		case 3: a.turn, live.running = .Working, true
		case 4: live.last_error = strings.clone("boom")
		case 5: append(&live.messages, Store_Message{text = strings.clone("合計は一行に収まりました。")})
		}
	}
	keep :: proc(cases: []Case) { // the roster sync settles these from the store
		for k, n in cases {
			a := &g_app.agents[find_agent_idx_by_id(&g_app, k.id)]
			if n == 0 || n == 3 do a.turn = .Working
			if n == 1 do a.turn, a.needs_attention = .Working, true
		}
	}
	rest :: proc(cases: []Case, n := 40) {
		for _ in 0 ..< n {
			keep(cases)
			sc_frame()
		}
	}
	want := [6]Note_Agent_State{.Working, .Asks, .Done, .Working, .Failed, .Read}
	states :: proc(t: ^testing.T, cases: []Case, want: []Note_Agent_State, loc := #caller_location) {
		for k, n in cases do testing.expect_value(t, note_chat_row(&g_app, k.id).state, want[n], loc = loc)
	}

	// Beside the text.
	g_app.sidebar_open, g_app.sidebar_open_sp = false, spring_init(0)
	nc_move(500, 740)
	rest(cases[:])
	states(t, cases[:], want[:])
	if !testing.expectf(t, ed.side, "a pane %v wide has room", ed.view_w) do return
	testing.expect(t, ed.content_w == NOTE_COL_W && ed.content_x >= 54, "the text moves over and wraps as it did")
	for k, n in cases {
		g := &ed.geom[k.block]
		testing.expect(t, g.action.x >= ed.content_x + ed.content_w && g.action.y == g.block.y && g.badge.w == 0)
		testing.expect_value(t, g.line, want[n] == .Working || want[n] == .Asks ? 1 : 0)
	}
	testing.expect(t, ed.hit_n == 3, "two answers and the way to the chat")
	testing.expect(t, !nc_moves(ed), "at rest nothing asks for another frame")
	sc_shot("40-side")
	ed.geom[cases[0].block].line = 0
	rest(cases[:], 4)
	half := ed.geom[cases[0].block].line
	testing.expect(t, half > 0 && half < 1 && nc_moves(ed), "the line grows")
	rest(cases[:], 1)
	sc_shot("46-growing")
	tip := ed.geom[NAMES].action
	nc_move(tip.x + 30, tip.y + tip.h * 0.5)
	g_frame_test_dt = 1.0 / 60
	rest(cases[:], 90)
	g_frame_test_dt = was_dt
	testing.expect(t, g_tip.vis.value > 0.9, "its tooltip shows")
	sc_shot("47-hover")
	nc_move(500, 740)
	g_app.dark_mode = false
	rest(cases[:])
	sc_shot("41-side-light")
	g_app.dark_mode = true

	// In the margin, down to the narrowest a split goes.
	other := find_agent_idx_by_id(&g_app, "s-a")
	ni := find_note_agent_by_id(&g_app, "launch")
	select_agent(&g_app, ni)
	testing.expect(t, split_put(&g_app, other, ni, .Right))
	select_agent(&g_app, ni)
	si, _ := find_split_for_agent(&g_app, ni)
	for w in ([4]f32{620, 420, 300, 210}) {
		g_app.splits[si].nodes[0].ratio = w / 1075
		for _ in 0 ..< 2 {
			rest(cases[:])
			g_app.splits[si].nodes[0].ratio *= w / ed.view_w
		}
		rest(cases[:])
		states(t, cases[:], want[:])
		pane := g_app.split_vis.pane_rects[0]
		testing.expectf(t, !ed.side && abs(ed.view_w - w) < 3, "%v wide", ed.view_w)
		testing.expectf(t, ed.content_x - NOTE_BADGE_LEFT >= pane.x && ed.content_x + ed.content_w <= pane.x + pane.w - 8, "%v: the text is inside its pane", w)
		for k in cases {
			g := &ed.geom[k.block]
			testing.expectf(t, g.name.w > 0 && g.name.x + g.name.w <= pane.x + pane.w && g.name.y + g.name.h <= g.block.y + g.block.h + 1, "%v: a name stays whole and in its to-do", w)
			if g.block.y + g.block.h < pane.y + pane.h do testing.expect(t, g.badge.w == NOTE_BADGE && g.badge == g.handle && g.badge.x + g.badge.w < g.check.x)
			testing.expect(t, w > 300 || g.name.w == measure_text(note_chat_row(&g_app, k.id).name, note_typeset(ed.last_compact).caption_pt, .Semibold) || k.block == REFUND)
		}
		for h in ed.hits[:ed.hit_n] do testing.expect(t, h.r.x + h.r.w <= pane.x + pane.w)
		testing.expect(t, !nc_moves(ed))
		sc_shot(fmt.tprintf("42-margin-%v", w))
	}
	g_app.dark_mode = false
	rest(cases[:])
	sc_shot("43-margin-light")
	g_app.dark_mode = true
	was_skin := g_app.skin
	for id in SKIN_BUILTIN_ORDER {
		g_app.skin = id
		rest(cases[:])
		edge := g_app.split_vis.pane_rects[0]
		testing.expectf(t, ed.content_x + ed.content_w <= edge.x + edge.w - skin_scrollbar_gutter() - 4, "%v: the text stays clear of the scrollbar", id)
		sc_shot(fmt.tprintf("44-skin-%v", id))
	}
	g_app.skin, g_app.dark_mode = was_skin, true
	g_app.splits[si].nodes[0].ratio = 0.3
	rest(cases[:])

	click :: proc(cases: []Case, r: Rect, to_y: f32 = 0, mods: u32 = 0) {
		x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
		nc_move(x, y)
		keep(cases)
		sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1), mods = mods})
		if to_y > 0 do nc_move(x, to_y)
		sc_frame(Event{kind = .Mouse_Up, x = x, y = to_y > 0 ? to_y : y})
		rest(cases)
	}

	// Answered in the note, once.
	_ = ac_drain(peer)
	below := ed.geom[NAMES].block.y
	opt := ed.hits[1]
	testing.expect_value(t, opt.option, 1)
	x, y := opt.r.x + 20, opt.r.y + 6
	nc_move(x, y)
	keep(cases[:])
	for n in 1 ..= 2 { // a double-click's second press doesn't land on what moves up
		sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(n)})
		sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	}
	testing.expect(t, ed.active_block_idx < 0)
	sent := ac_drain(peer)
	testing.expect(t, strings.count(sent, "ask_answer") == 1)
	testing.expect(t, strings.contains(sent, `"op":"ask_answer","thread_id":"t-1-cbbbb","id":"q-7","answers":["hello@storefront.example"]`), sent)
	rest(cases[:])
	testing.expect(t, note_chat_row(&g_app, cases[1].id).state == .Working && ed.hit_n == 0 && ed.geom[NAMES].block.y < below, "the question closes")
	testing.expect(t, !strings.contains(ac_drain(peer), "ask_answer") && g_app.active_agent == ni)

	// A finished one opens its answer here, and has been read.
	click(cases[:], ed.geom[NAMES].badge)
	testing.expect(t, ed.answer_open == ed.doc.blocks[NAMES].chat.id && note_chat_row(&g_app, cases[2].id).state == .Read && g_app.active_agent == ni)
	nc_move(500, 740)
	rest(cases[:])
	sc_shot("45-answer")
	click(cases[:], ed.geom[NAMES].name)
	testing.expect(t, ed.answer_open == {} && ed.hit_n == 0)

	// The badge is the grip too.
	last := ed.geom[MARA].block
	click(cases[:], ed.geom[NAMES].badge, last.y + last.h + 6)
	testing.expect(t, ed.doc.blocks[MARA].text == "Shorten long product names" && ed.doc.blocks[MARA].chat == note_chat_link(cases[2].id) && ed.answer_open == {}, "dragged, not opened")
	testing.expect(t, ed.geom[MARA].line == 0 && ed.geom[NAMES].line == 1, "its line doesn't start over")
	click(cases[:], ed.geom[MARA].badge, mods = MOD_ALT)
	testing.expect(t, ed.doc.blocks[MARA].chat.n == 0)
}

@(test)
test_note_chat_keeps_waiting_edits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer save_kept_forget()
	ed: Note_Editor_State
	defer note_editor_destroy(&ed)
	id := fmt.tprintf("note-kept-%d", os.get_pid())
	defer _ = note_doc_delete_file(id)
	note_editor_open(&ed, id, "Test")
	ed.active_block_idx = -1
	note_doc_from_markdown(&ed.doc, "- [ ] Old task\nOld line")
	if !testing.expect(t, note_save_now(&ed)) do return
	note_replace_str(&ed.doc.blocks[0].text, "Changed task")
	note_replace_str(&ed.doc.blocks[1].text, "Changed line")
	ed.dirty = true
	path, _ := note_file_path(id)
	held := note_lock(path)
	if !testing.expect(t, held >= 0) do return
	note_editor_destroy(&ed)
	diri_lock_file_release(held)
	note_editor_open(&ed, id)
	if !testing.expect(t, ed.doc.blocks[1].text == "Changed line" && save_kept_any()) do return
	f := Note_Chat_Form{note = id, block = ed.doc.blocks[0].id, snapshot = ed.doc.disk_hash}
	testing.expect(t, ed.dirty, "still an edit")
	testing.expect(t, !note_chat_bind(&ed, &f, "t-1-caaaa"), "saved first")
	// An agent adds a line before they reach the disk.
	theirs: Note_Doc
	defer note_doc_destroy(&theirs)
	if !testing.expect(t, note_doc_load(id, &theirs, disk = true)) do return
	testing.expect_value(t, theirs.blocks[1].text, "Old line")
	_ = note_insert_block(&theirs, 2, .Paragraph, "From the agent")
	diri_sleep_ms(20)
	sb := strings.builder_make(context.temp_allocator)
	note_doc_to_json(&sb, &theirs)
	testing.expect(t, os.write_entire_file(path, strings.to_string(sb)) == nil)
	testing.expect(t, note_save_now(&ed) && !save_kept_any())
	f.snapshot = ed.doc.disk_hash
	testing.expect(t, note_chat_bind(&ed, &f, "t-1-caaaa"))
	note_editor_destroy(&ed)
	note_editor_open(&ed, id)
	testing.expect_value(t, ed.doc.blocks[0].text, "Changed task")
	testing.expect_value(t, ed.doc.blocks[1].text, "Changed line")
	testing.expect(t, len(ed.doc.blocks) == 3 && ed.doc.blocks[2].text == "From the agent" && ed.doc.blocks[0].chat.n > 0)
}

@(test)
test_note_chat_sends_only_what_shows :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Nc_Env
	defer nc_end(&e)
	if !nc_begin(t, &e, "Test", "- [ ] Review layout\nOther") do return
	ed := e.ed
	ed.doc.blocks[1].kind = .Toggle
	ed.doc.blocks[1].collapsed = true
	note_replace_str(&ed.doc.blocks[1].detail, "Hidden detail")
	note_mark_dirty(ed, 0)
	note_chat_open(&g_app, ed, 0)
	note_chat_project_take(&g_app, g_app.client.state.groups[1].path)
	sc_settle()
	nc_click(nc_line(ed, 1))
	testing.expect(t, ed.doc.blocks[1].collapsed && note_chat_is_lit(&g_note_chat, &ed.doc.blocks[1]))
	testing.expect(t, !strings.contains(note_chat_prompt(&ed.doc, 0, &g_note_chat), "Hidden detail"), "collapsed body in preview payload")
	disk: Note_Doc
	defer note_doc_destroy(&disk)
	if !testing.expect(t, note_doc_load("launch", &disk)) do return
	note_replace_str(&disk.blocks[0].text, "Unseen edit")
	diri_sleep_ms(20)
	if !testing.expect(t, note_doc_save(&disk)) do return
	ed.last_disk_check_sec = -2

	_ = ac_drain(i32(e.peer))
	sc_key(.Enter)
	wire := ac_drain(i32(e.peer))
	testing.expect(t, len(wire) == 0 || !strings.contains(wire, "Unseen edit"), "sent unseen edit")
	testing.expect(t, note_ask_on(ed) && ed.doc.blocks[0].text == "Unseen edit" && ed.doc.blocks[0].chat.n == 0, "the box stays, over the new words")

	sc_key(.Enter)
	testing.expect(t, note_ask_on(ed), "too soon to have been read")
	ed.theirs_sec -= NOTE_CHAT_SEEN_S // they have been on screen for a moment
	_ = ac_drain(i32(e.peer))
	sc_key(.Enter)
	wire = ac_drain(i32(e.peer))
	testing.expect(t, !note_ask_on(ed) && ed.doc.blocks[0].chat.n > 0)
	testing.expect(t, strings.contains(wire, "Unseen edit") && strings.contains(wire, "> Other"))
	testing.expect(t, !strings.contains(wire, "Hidden detail"), "sent collapsed body")
}

@(test)
test_note_ask_words_fit_a_narrow_pane :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Nc_Env
	defer nc_end(&e)
	if !nc_begin(t, &e, "Test", "- [ ] Look into this issue\n- [ ] Another") do return
	ed := e.ed
	ni := find_note_agent_by_id(&g_app, "launch")
	select_agent(&g_app, ni)
	testing.expect(t, split_put(&g_app, find_agent_idx_by_id(&g_app, "s-a"), ni, .Right))
	select_agent(&g_app, ni)
	si, _ := find_split_for_agent(&g_app, ni)
	note_chat_open(&g_app, ed, 0)
	fits :: proc(t: ^testing.T, ed: ^Note_Editor_State, name: string, loc := #caller_location) {
		name := strings.clone(name) // a frame clears temp
		defer delete(name)
		sc_settle()
		sc_shot(name)
		c := &g_note_chat.controls
		box := c[.Message]
		low := f32(0)
		for k in ([3]Note_Chat_Control{.Agent, .Project, .Permission}) {
			testing.expectf(t, c[k].w > 30 && c[k].x >= box.x && c[k].x + c[k].w <= box.x + box.w + 0.5 && c[k].y >= box.y + box.h, "%s: %v %v in %v", name, k, c[k], box, loc = loc)
			low = max(low, c[k].y + c[k].h)
		}
		// The chip hugs its text. Both parts of the name must fit in the current font.
		label := mln_name(note_chat_chip().spec)
		testing.expect_value(t, label, Model_Name{"Opus", "5.5"})
		model_w, ver_w := measure_text(label.name, MLN_PT), measure_text(label.ver, MLN_PT)
		need := COMPOSER_CHIP_LABEL_X + COMPOSER_CHIP_CHEV_W + (model_w + (MLN_VER_GAP + ver_w))
		testing.expectf(t, model_w > 0 && ver_w > 0 && c[.Agent].w >= need, "%s: the model can be read (%v of %v)", name, c[.Agent].w, need, loc = loc)
		testing.expectf(t, c[.Project].x + c[.Project].w <= c[.Permission].x, "%s: side by side", name, loc = loc)
		testing.expectf(t, low <= ed.geom[1].block.y, "%s: over the next to-do", name, loc = loc)
	}
	home := g_app.client.state.groups[1].path
	for w in ([4]f32{210, 260, 300, 420}) {
		g_app.splits[si].nodes[0].ratio = w / 1075
		for _ in 0 ..< 3 {
			sc_settle()
			g_app.splits[si].nodes[0].ratio *= w / ed.view_w
		}
		note_chat_project_take(&g_app, "")
		fits(t, ed, fmt.tprintf("ask-%v", w))
		split := g_note_chat.controls[.Project].y > g_note_chat.controls[.Agent].y
		testing.expectf(t, w > 210 || split, "%v: the model has its own row", w)
		testing.expectf(t, w < 420 || !split, "%v: one row is enough", w)
		note_chat_project_take(&g_app, home)
		fits(t, ed, fmt.tprintf("ask-%v-project", w))
		if w > 210 do continue
		g_app.dark_mode = false
		fits(t, ed, "ask-210-light")
		g_app.dark_mode = true
		was := g_app.skin
		for id in SKIN_BUILTIN_ORDER {
			g_app.skin = id
			fits(t, ed, fmt.tprintf("ask-210-skin-%v", id))
		}
		g_app.skin = was
	}
}
