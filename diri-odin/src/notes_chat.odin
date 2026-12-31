package diri

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strings"

// A to-do handed to an agent. The note is the preview: the lines that go along are lit where they stand
// and the rest is dimmed, with a message box under the to-do (notes_chat_ui.odin). Only the link to the
// chat lives in the note; what is being asked is here, apart from the home composer and its drafts.
NOTE_CHAT_MAX :: 24 * 1024

Note_Chat_Control :: enum u8 {Message, Agent, Project, Permission, Send} // in Tab order
Note_Chat_Form :: struct {
	open:         bool,
	note, block:  string,
	snapshot:     u64, // the note on disk the link is written into
	caption:      Note_Caption, // where the lit title went in the message
	lit:          map[u64]bool, // blocks that go along, by hashed id
	title_off:    bool, // the note's title doesn't
	prompt:       Text_Field, // what the person adds
	own:          Store_Thread, // only model_id and efforts
	cwd:          string, // "" = none chosen
	perm:         Perm_Mode,
	perm_picked:  bool,
	focus:        Note_Chat_Control,
	controls:     [Note_Chat_Control]Rect, // as last drawn
	text, clip:   Rect,
	drag:         bool, // along the text
	painting:     bool, // over the lines, all to `paint_on`
	paint_on:     bool,
	paint_at:     int,
	reveal:       bool, // bring the box into view
	shown_h:      f32,
}

g_note_chat: Note_Chat_Form
g_note_chat_seq: i64

note_chat_close :: proc() {
	f := &g_note_chat
	note_pick_drop()
	delete(f.note)
	delete(f.block)
	delete(f.cwd)
	delete(f.own.model_id)
	delete(f.own.efforts)
	delete(f.lit)
	if f.prompt.grow do delete(f.prompt.ext, runtime.heap_allocator())
	f^ = {}
}

// The to-do's own details: the list items under it. Stops at the next sibling, heading or prose. A
// nested to-do is another job, with everything under it.
note_chat_own :: proc(doc: ^Note_Doc, i: int) -> []int {
	out := make([dynamic]int, 0, 8, context.temp_allocator)
	b := &doc.blocks[i]
	skip := 5
	for &a, k in doc.blocks[i+1:] {
		if a.indent <= b.indent || !note_is_list_kind(a.kind) do break
		if a.indent > skip do continue
		skip = 5
		if a.kind == .Todo_Item {
			skip = a.indent
			continue
		}
		append(&out, i + 1 + k)
	}
	return out[:]
}

// The block the box and the answer stand under: the to-do, or the last of its details right below it.
note_chat_after :: proc(doc: ^Note_Doc, i: int) -> int {
	at := i
	for j := i + 1; j < len(doc.blocks); j += 1 {
		a := &doc.blocks[j]
		if a.indent <= doc.blocks[i].indent || !note_is_list_kind(a.kind) || a.kind == .Todo_Item do break
		at = j
	}
	return at
}

note_chat_heading :: proc(doc: ^Note_Doc, i: int) -> int {
	for j := i - 1; j >= 0; j -= 1 do if note_is_heading(doc.blocks[j].kind) do return j
	return -1
}

note_is_heading :: proc(k: Note_Block_Kind) -> bool {
	return k == .Heading_1 || k == .Heading_2 || k == .Heading_3
}

// What goes along unless the person says otherwise.
note_chat_light :: proc(f: ^Note_Chat_Form, doc: ^Note_Doc, i: int) {
	clear(&f.lit)
	f.lit[text_hash(doc.blocks[i].id)] = true
	for j in note_chat_own(doc, i) do f.lit[text_hash(doc.blocks[j].id)] = true
	if h := note_chat_heading(doc, i); h >= 0 do f.lit[text_hash(doc.blocks[h].id)] = true
}

note_chat_is_lit :: proc(f: ^Note_Chat_Form, b: ^Note_Block) -> bool {
	return f.lit[text_hash(b.id)]
}

// The first message: the to-do, where it stands, the other lit lines in the note's order, then what the
// person added. Nothing else, so what is lit is what is sent.
note_chat_prompt :: proc(doc: ^Note_Doc, i: int, f: ^Note_Chat_Form) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, strings.trim_space(doc.blocks[i].text))
	f.caption = {}
	title := f.title_off || note_title_is_default(doc.title) ? "" : strings.trim_space(doc.title)
	head := note_chat_heading(doc, i)
	if head >= 0 && (!note_chat_is_lit(f, &doc.blocks[head]) || len(strings.trim_space(doc.blocks[head].text)) == 0) do head = -1
	if len(title) > 0 || head >= 0 {
		strings.write_string(&sb, "\n\n")
		if len(title) > 0 && strings.builder_len(sb) + len(title) <= NOTE_CHAT_MAX {
			f.caption.at, f.caption.n = u16(strings.builder_len(sb)), u16(len(title))
		}
		strings.write_string(&sb, title)
		if head >= 0 {
			if len(title) > 0 do strings.write_string(&sb, " / ")
			strings.write_string(&sb, strings.trim_space(doc.blocks[head].text))
		}
	}
	first := true
	for &b, j in doc.blocks {
		if j == i || j == head || !note_chat_is_lit(f, &b) do continue
		text := b.text
		#partial switch b.kind { // the others read as they are
		case .Toggle: if !b.collapsed do text = note_blocks_markdown(doc, j, j) // closed, only its title shows
		case .Todo_Item, .Code_Block, .Table, .Math_Equation: text = note_blocks_markdown(doc, j, j)
		}
		text = strings.trim_space(text)
		if len(text) == 0 do continue
		if first do strings.write_byte(&sb, '\n')
		first = false
		for line in strings.split_lines_iterator(&text) do fmt.sbprintf(&sb, "\n> %s", line)
	}
	if words := strings.trim_space(field_str(&f.prompt)); len(words) > 0 do fmt.sbprintf(&sb, "\n\n%s", words)
	msg := strings.to_string(sb)
	if f.caption.n > 0 do f.caption.message = u32(text_hash(msg))
	return msg
}

// What the open box would send as the note reads now, "" = none is open here.
note_ask_words :: proc(ed: ^Note_Editor_State) -> string {
	if !note_ask_on(ed) do return ""
	i := note_chat_target(&ed.doc, g_note_chat.block, {})
	return i >= 0 ? note_chat_prompt(&ed.doc, i, &g_note_chat) : ""
}

NOTE_CHAT_SEEN_S :: 0.5 // someone else's edit has to have stood on screen this long

note_chat_target :: proc(doc: ^Note_Doc, id: string, link: Note_Chat_Link) -> int {
	i := note_find_block(doc, id)
	if i < 0 || len(id) == 0 do return -1
	b := &doc.blocks[i]
	if b.kind != .Todo_Item || b.chat != link do return -1
	if link.n == 0 && (b.checked || len(strings.trim_space(b.text)) == 0) do return -1
	for &other, j in doc.blocks {
		if j != i && (other.id == id || (link.n > 0 && other.chat.id == link.id)) do return -1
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

note_chat_model :: proc() -> string {
	return g_note_chat.own.model_id
}

note_chat_default_perm :: proc(app: ^App_State) {
	f := &g_note_chat
	th := Store_Thread{group_idx = note_chat_group(app, f.cwd)}
	f.perm = perm_mode_effective(model_spec_by_id(f.own.model_id).provider, perm_mode_for_thread(&app.client.state, &th))
}

// From the model picker (model_line.odin).
note_chat_model_take :: proc(id: string) {
	f := &g_note_chat
	if !f.open || len(id) == 0 || id == f.own.model_id do return
	note_replace_str(&f.own.model_id, id)
	if f.perm_picked do f.perm = perm_mode_effective(model_spec_by_id(id).provider, f.perm)
	else do note_chat_default_perm(&g_app)
}

note_chat_project_take :: proc(app: ^App_State, path: string) {
	f := &g_note_chat
	note_replace_str(&f.cwd, path)
	if !f.perm_picked do note_chat_default_perm(app)
}

note_chat_notice :: proc(msg: Note_Chat_Str) {
	g_keys.notice, g_keys.notice_t = note_chat_words(msg), 4
}

// Asks about to-do `i`, or opens the chat it has.
note_chat_open :: proc(app: ^App_State, ed: ^Note_Editor_State, i: int) {
	if ed.drag_active || ed.blk.sel_active || ed.slash.open || i < 0 || i >= len(ed.doc.blocks) do return
	note_commit_active_field(ed)
	b := &ed.doc.blocks[i]
	if note_chat_target(&ed.doc, b.id, b.chat) != i do return
	if b.chat.n > 0 {
		note_chat_show(app, b.chat)
		return
	}
	// The to-do has to be on disk, as it reads here, for the link to go to it later.
	id := strings.clone(b.id, context.temp_allocator)
	before := ed.doc.disk_hash
	if (note_take_disk(ed) && ed.doc.disk_hash != before) || (ed.dirty && !note_save_now(ed, merge = false)) {
		note_chat_notice(.Changed)
		return
	}
	if note_chat_target(&ed.doc, id, {}) != i do return
	if g_note_chat.open do note_ask_cancel(ed)
	f := &g_note_chat
	note_fold_from(ed, i, 0)
	g_note_chat_seq += 1
	f.open, f.reveal = true, true
	f.note, f.block = strings.clone(ed.doc.id), strings.clone(id)
	f.lit = make(map[u64]bool)
	note_chat_light(f, &ed.doc, i)
	f.prompt.grow = true
	note_set_field_text(&f.prompt, "")
	f.own.model_id = strings.clone(model_current(app).id)
	if note_chat_local_default(app, ed.doc.project_path) do f.cwd = strings.clone(ed.doc.project_path)
	note_chat_default_perm(app)
	note_bsel_clear(ed)
	ed.active_block_idx, ed.editing_detail, ed.editing_title = -1, false, false
}

// Its chat, beside the note. One that was closed is brought back first (search_pending_tick shows it).
note_chat_show :: proc(app: ^App_State, link: Note_Chat_Link) {
	link := link
	tid := string(link.id[:link.n])
	if ai := find_agent_idx_by_id(app, tid); ai >= 0 {
		if row_kind(&app.agents[ai]) == .Chat do note_chat_beside(app, ai)
	} else if daemon_client_connected(&app.client) && g_search.pending_open_len == 0 {
		journal_gui_reopen(app, tid, from_note = true)
	} else do note_chat_notice(.Unavailable)
}

NOTE_BESIDE_MIN :: f32(720) // a note narrower than this has no room for a chat too

// Shows chat `ai` to the right of the note in front. The chat of another to-do in the same note gives it its
// place. Without room, or when it already stands in a split of its own, it is just shown.
note_chat_beside :: proc(app: ^App_State, ai: int) {
	ni := app.active_agent
	ed := app_note_for_agent(app, ni)
	at, _ := find_split_for_agent(app, ai)
	if ed == nil || at >= 0 {
		select_agent(app, ai)
		return
	}
	other, n := -1, 0
	si, _ := find_split_for_agent(app, ni)
	if si >= 0 {
		sp := &app.splits[si]
		for pi in 0 ..< sp.pane_count {
			p := sp.panes[pi]
			if p < 0 || p >= app.agent_count || row_kind(&app.agents[p]) != .Chat do continue
			link := note_chat_link(agent_id(&app.agents[p]))
			for &b in ed.doc.blocks do if link.n > 0 && b.chat.id == link.id {
				other, n = pi, n + 1
				break
			}
		}
	}
	if n == 1 do split_remove_pane(app, si, other)
	else if ed.view_w < NOTE_BESIDE_MIN {
		select_agent(app, ai)
		return
	}
	if !split_put(app, ai, ni, .Right) do select_agent(app, ai)
}

// The to-do forgets its chat, which goes on. ⌘Z brings the link back.
note_chat_unlink :: proc(ed: ^Note_Editor_State, i: int, elapsed_sec: f64) {
	if i < 0 || i >= len(ed.doc.blocks) || ed.doc.blocks[i].chat.n == 0 do return
	note_commit_active_field(ed)
	note_fold_from(ed, i, note_under_h(ed, i, note_typeset(ed.last_compact)))
	was := note_block_clone(&ed.doc.blocks[i])
	ed.doc.blocks[i].chat = {}
	note_undo_push(&ed.blk, note_block_edit_entry(&ed.doc, i, was))
	note_mark_dirty(ed, elapsed_sec)
}

// Save a separate candidate first. No failed write can leave a provisional
// link in the editor for its next autosave to publish.
note_chat_bind :: proc(ed: ^Note_Editor_State, f: ^Note_Chat_Form, tid: string) -> bool {
	if ed == nil || !ed.loaded || ed.dirty || ed.doc.id != f.note || ed.doc.disk_hash != f.snapshot do return false
	i := note_chat_target(&ed.doc, f.block, {})
	if i < 0 do return false
	disk: Note_Doc
	defer note_doc_destroy(&disk)
	if !note_doc_load(f.note, &disk, disk = true) || disk.disk_hash != f.snapshot do return false
	if note_chat_target(&disk, f.block, {}) != i do return false
	link := note_chat_link(tid)
	if link.n == 0 do return false
	for &b in disk.blocks do if b.chat.id == link.id do return false
	link.caption = f.caption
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

// Starts the chat. Anything that keeps it from starting is said, and what was written stays.
note_chat_send :: proc(app: ^App_State, ed: ^Note_Editor_State) -> bool {
	f := &g_note_chat
	if !note_ask_on(ed) || f.prompt.marked_len != 0 do return false
	group := note_chat_group(app, f.cwd)
	if group < 0 || !os.is_dir(f.cwd) {
		note_pick_open(app, .Project)
		return false
	}
	// What is on screen is what goes: if someone just wrote to the note, the person sees that first.
	before := ed.doc.disk_hash
	taken := note_take_disk(ed) && ed.doc.disk_hash != before
	unseen := ed.theirs_sec > 0 && app.elapsed_sec - ed.theirs_sec < NOTE_CHAT_SEEN_S
	if taken || unseen || (ed.dirty && !note_save_now(ed, merge = false)) {
		note_chat_notice(.Changed)
		return false
	}
	i := note_chat_target(&ed.doc, f.block, {})
	if i < 0 {
		note_chat_notice(.Changed)
		return false
	}
	prompt := note_chat_prompt(&ed.doc, i, f)
	if len(prompt) > NOTE_CHAT_MAX {
		note_chat_notice(.Too_Long)
		return false
	}
	if !note_chat_model_available(f.own.model_id) {
		note_chat_notice(.Bad_Agent)
		return false
	}
	if !daemon_client_connected(&app.client) || app.agent_count >= MAX_AGENTS {
		note_chat_notice(.Unavailable)
		return false
	}
	// Different GUI processes can have the same second and local sequence.
	tid := fmt.tprintf("%s%016x", send_instant_new_id(context.temp_allocator), rand.uint64())
	if store_find_thread(&app.client.state, tid) >= 0 || send_instant_find(&app.client, tid) != nil do return false
	f.snapshot = ed.doc.disk_hash
	h := note_under_h(ed, i, note_typeset(ed.last_compact))
	if !note_chat_bind(ed, f, tid) {
		ed.disk_stamp = 0
		note_chat_notice(.Changed)
		return false
	}
	note_source_add(&app.note_sources, ed.doc.blocks[i].chat, f.note, f.block)
	// Let the usual roster sync add the row. The note stays in front, where it was.
	effort := chat_effort(&f.own, model_spec_by_id(f.own.model_id))
	_ = send_instant_begin(&app.client, group, f.own.model_id, prompt, f.cwd, nil, effort, false, tid_override = tid, note_perm = f.perm)
	note_chat_close()
	note_fold_from(ed, i, h)
	note_focus_block(ed, i)
	return true
}
