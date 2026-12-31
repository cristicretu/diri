package diri

import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strings"

// Only the link lives in the note. Everything needed to approve a new chat
// belongs to this sheet, independently of the home composer and its drafts.
NOTE_CHAT_MAX :: 24 * 1024

Note_Chat_Control :: enum u8 {Message, Project, Agent, Permission, Cancel, Confirm}
Note_Chat_Form :: struct {
	open: bool,
	note, block: string,
	snapshot: u64,
	unlink: Note_Chat_Link,
	prompt: Text_Field,
	cwd, model: string,
	effort: Effort_Level,
	perm: Perm_Mode,
	perm_picked: bool,
	error: string,
	focus, menu: Note_Chat_Control, // Message = no menu
	controls: [Note_Chat_Control]Rect,
	popup, text: Rect,
	list: Ff_List,
	paths: [dynamic]string,
	scroll, max_scroll: f32,
	drag: bool,
	anchor: int,
	reveal: bool,
}

g_note_chat: Note_Chat_Form
g_note_chat_seq: i64

note_chat_close :: proc() {
	f := &g_note_chat
	delete(f.note)
	delete(f.block)
	delete(f.cwd)
	delete(f.model)
	for path in f.paths do delete(path)
	delete(f.paths)
	f^ = {}
}

// Stop at the next sibling, heading or unrelated prose. A nested task owns
// its own subtree, including any more deeply indented explanatory bullets.
note_chat_prompt :: proc(doc: ^Note_Doc, i: int) -> string {
	b := &doc.blocks[i]
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, strings.trim_space(b.text))
	strings.write_string(&sb, "\n\n")
	strings.write_string(&sb, doc.title)
	for j := i - 1; j >= 0; j -= 1 {
		h := &doc.blocks[j]
		if h.kind == .Heading_1 || h.kind == .Heading_2 || h.kind == .Heading_3 {
			if len(h.text) > 0 do fmt.sbprintf(&sb, " / %s", h.text)
			break
		}
	}
	skip := 5
	for &a in doc.blocks[i+1:] {
		if a.indent <= b.indent || !note_is_list_kind(a.kind) do break
		if a.indent > skip do continue
		skip = 5
		if a.kind == .Todo_Item {
			skip = a.indent
			continue
		}
		fmt.sbprintf(&sb, "\n> %s", a.text)
	}
	fmt.sbprintf(&sb, "\n\n%s", note_chat_words(.Instruction))
	return strings.to_string(sb)
}

note_chat_target :: proc(doc: ^Note_Doc, id: string, link: Note_Chat_Link) -> int {
	i := note_find_block(doc, id)
	if i < 0 || len(id) == 0 do return -1
	b := &doc.blocks[i]
	if b.kind != .Todo_Item || b.chat != link do return -1
	if link.n == 0 && (b.checked || len(strings.trim_space(b.text)) == 0) do return -1
	for &other, j in doc.blocks {
		if j != i && (other.id == id || (link.n > 0 && other.chat == link)) do return -1
	}
	return i
}

// Whether this to-do has a chat, or something to start one with.
note_chat_ready :: proc(doc: ^Note_Doc, i: int) -> bool {
	return i >= 0 && i < len(doc.blocks) && note_chat_target(doc, doc.blocks[i].id, doc.blocks[i].chat) == i
}

note_chat_group :: proc(app: ^App_State, path: string) -> int {
	if !path_abs(path) do return -1
	for &g, i in app.client.state.groups do if g.path == path do return i
	return -1
}

// Only preselect the note's own folder if it is already a local target.
// Never convert a remembered isolated checkout or host into a local launch.
note_chat_local_default :: proc(app: ^App_State, path: string) -> bool {
	if g_remote.machine != 0 || g_remote.cloud || app.checkout.mode != .Local do return false
	for &choice in app.checkout.choices do if choice.path == path && choice.worktree do return false
	return note_chat_group(app, path) >= 0
}

note_chat_model_available :: proc(id: string) -> bool {
	if model_row_by_id(id) < 0 && !model_is_cli_default(id) do return false
	provider := model_spec_by_id(id).provider
	if model_provider_status(provider) != .Ok do return false
	if provider != .Acp do return agent_defaults_enabled(provider)
	if !agent_defaults_acp_enabled(id) do return false
	_, sub := acp_model_split(id)
	if len(sub) == 0 do return true
	for m in acp_models_for(id) do if m.id == sub do return true
	return false
}

note_chat_default_perm :: proc(app: ^App_State) {
	f := &g_note_chat
	th := Store_Thread{group_idx = note_chat_group(app, f.cwd)}
	f.perm = perm_mode_effective(model_spec_by_id(f.model).provider, perm_mode_for_thread(&app.client.state, &th))
}

note_chat_notice :: proc(msg: Note_Chat_Str) {
	g_keys.notice, g_keys.notice_t = note_chat_words(msg), 4
}

note_chat_open :: proc(app: ^App_State, ed: ^Note_Editor_State, i: int, unlink: bool) {
	f := &g_note_chat
	if f.open || ed.drag_active || ed.blk.sel_active || ed.slash.open || i < 0 || i >= len(ed.doc.blocks) do return
	note_commit_active_field(ed)
	b := &ed.doc.blocks[i]
	if note_chat_target(&ed.doc, b.id, b.chat) != i do return
	id, link := strings.clone(b.id, context.temp_allocator), b.chat
	if link.n > 0 && !unlink {
		tid := string(link.id[:link.n])
		if ai := find_agent_idx_by_id(app, tid); ai >= 0 {
			if row_kind(&app.agents[ai]) == .Chat do select_agent(app, ai)
		} else if daemon_client_connected(&app.client) && g_search.pending_open_len == 0 {
			journal_gui_reopen(app, tid, from_note = true)
		} else {
			note_chat_notice(.Unavailable)
		}
		return
	}
	// A merge can renumber a fresh block or replace the entire document.
	before := ed.doc.disk_hash
	if note_take_disk(ed) && ed.doc.disk_hash != before {
		note_chat_notice(.Changed)
		return
	}
	if ed.dirty && !note_save_now(ed, merge = false) {
		note_chat_notice(.Changed)
		return
	}
	disk: Note_Doc
	defer note_doc_destroy(&disk)
	if !note_doc_load(ed.doc.id, &disk, disk = true) || disk.disk_hash != ed.doc.disk_hash ||
	   note_chat_target(&disk, id, link) != i || note_chat_target(&ed.doc, id, link) != i ||
	   note_chat_prompt(&disk, i) != note_chat_prompt(&ed.doc, i) {
		ed.disk_stamp = 0 // re-read even if a same-size edit kept its timestamp
		note_chat_notice(.Changed)
		return
	}
	g_note_chat_seq += 1
	f.open = true
	f.note, f.block = strings.clone(disk.id), strings.clone(id)
	f.snapshot, f.unlink = disk.disk_hash, link
	if link.n > 0 {
		f.focus = .Cancel
		return
	}
	prompt := note_chat_prompt(&disk, i)
	if len(prompt) > NOTE_CHAT_MAX {
		note_chat_close()
		note_chat_notice(.Too_Long)
		return
	}
	note_set_field_text(&f.prompt, prompt, false)
	f.model = strings.clone(model_current(app).id)
	f.effort = model_spec_by_id(f.model).default_effort
	if note_chat_local_default(app, disk.project_path) do f.cwd = strings.clone(disk.project_path)
	note_chat_default_perm(app)
}

// Save a separate candidate first. No failed write can leave a provisional
// link in the editor for its next autosave to publish.
note_chat_bind :: proc(ed: ^Note_Editor_State, f: ^Note_Chat_Form, tid: string) -> bool {
	if ed == nil || !ed.loaded || ed.dirty || ed.doc.id != f.note || ed.doc.disk_hash != f.snapshot do return false
	i := note_chat_target(&ed.doc, f.block, f.unlink)
	if i < 0 do return false
	disk: Note_Doc
	defer note_doc_destroy(&disk)
	if !note_doc_load(f.note, &disk, disk = true) || disk.disk_hash != f.snapshot do return false
	if note_chat_target(&disk, f.block, f.unlink) != i do return false
	link := note_chat_link(tid)
	if (link.n == 0) == (f.unlink.n == 0) do return false
	if link.n > 0 do for &b in disk.blocks do if b.chat == link do return false
	disk.blocks[i].chat = link
	note_replace_str(&disk.last_editor, "user")
	if !note_doc_save(&disk) do return false
	note_replace_str(&ed.doc.last_editor, "user")
	ed.doc.blocks[i].chat = link
	ed.doc.disk_hash, ed.doc.version, ed.doc.updated_at = disk.disk_hash, disk.version, disk.updated_at
	for stack in ([2]^[dynamic]Note_Undo_Entry{&ed.blk.undo, &ed.blk.redo}) do for &e in stack {
		for list in ([2][]Note_Block_At{e.before[:], e.after[:]}) do for &a in list {
			if a.blk.id == f.block && a.blk.kind == .Todo_Item do a.blk.chat = link
		}
	}
	note_base_set(ed)
	return true
}

note_chat_confirm :: proc(app: ^App_State) {
	f := &g_note_chat
	if !f.open || f.menu != .Message || f.prompt.marked_len != 0 do return
	ed: ^Note_Editor_State
	for e in app.notes do if e != nil && e.loaded && e.doc.id == f.note do ed = e
	tid := ""
	group := note_chat_group(app, f.cwd)
	prompt := strings.trim_space(field_str(&f.prompt))
	if f.unlink.n == 0 {
		switch {
		case len(prompt) == 0 || len(prompt) > NOTE_CHAT_MAX: f.error = note_chat_words(.Bad_Message)
		case group < 0 || !os.is_dir(f.cwd): f.error = note_chat_words(.Choose)
		case !note_chat_model_available(f.model): f.error = note_chat_words(.Bad_Agent)
		case !daemon_client_connected(&app.client) || app.agent_count >= MAX_AGENTS: f.error = note_chat_words(.Unavailable)
		case: f.error = ""
		}
		if len(f.error) > 0 do return
		// Different GUI processes can have the same second and local sequence.
		tid = fmt.tprintf("%s%016x", send_instant_new_id(context.temp_allocator), rand.uint64())
		if store_find_thread(&app.client.state, tid) >= 0 || send_instant_find(&app.client, tid) != nil do return
	}
	if !note_chat_bind(ed, f, tid) {
		if ed != nil do ed.disk_stamp = 0
		f.error = note_chat_words(.Changed)
		return
	}
	if len(tid) > 0 {
		// Let the usual roster sync add the row. The focused note and its
		// scroll anchor stay put, including inside a split.
		_ = send_instant_begin(&app.client, group, f.model, prompt, f.cwd, nil, f.effort, false, tid_override = tid, note_perm = f.perm)
	}
	note_chat_close()
}
