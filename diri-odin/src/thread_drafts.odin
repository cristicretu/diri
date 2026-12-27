package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

// ── Per-chat composer drafts ─────────────────────────────────────────────────
//
// There is one composer (app.composer_field and its attachments, quotes, pasted text and context
// chips). What is in it belongs to the surface it was typed on: `bound` names that surface, and
// when another one is shown the composer is put away under the old name and filled from the new one.
//
//   "<thread id>"   a chat: everything in the composer
//   "pane:<serial>" a ⌘D draft pane (split_panes.odin): everything, in memory only
//   "home:<path>"   a project's new-session draft: only pasted text and context chips, because
//                   home_drafts.odin keeps the words, quotes and attachments
//   ""              none (a terminal, browser or note, the Scheduled page, a home with no draft); what
//                   is added there, like an element picked in a browser tab, joins the next chat shown
//
// thread_draft_leave / thread_draft_bind run where the surface changes. thread_draft_bind also runs
// every frame, for the places that set active_agent themselves; it returns at once when nothing changed.
//
// Kept in ~/.diri-odin/thread-drafts.json, by this app alone: the newest THREAD_DRAFT_CAP, written off
// the main thread at most once a second, and at once when a draft is sent or its chat is closed.

THREAD_DRAFT_CAP       :: 64
THREAD_DRAFT_SAVE_SEC  :: 1.0
THREAD_DRAFT_PASTE_MAX :: 1 << 20 // pasted text written to disk, all drafts together, newest first; the rest lasts until quit

@(private = "file") TD_PANE :: "pane:"
@(private = "file") TD_HOME :: "home:"

Td_Key :: struct {
	buf: [320]u8,
	len: int,
}

Thread_Draft :: struct {
	key:    string, // heap
	body:   Prompt_Stash_Entry, // everything in it (prompt_stash.odin)
	cursor: int, // in body.text
	anchor: int, // the selection's other end, or -1
	closed: bool, // its chat was closed: off disk, kept in case ⌘Z brings the chat back
}

Thread_Drafts :: struct {
	d:          [dynamic]Thread_Draft, // oldest first
	bound:      Td_Key, // whose words are in the composer
	hold:       bool, // submit_prompt is running: the composer stays as it is until it is done
	// thread-drafts.json
	path:       string, // "" = not kept (tests, headless renders)
	sig:        u64, // the composer when last looked at
	dirty:      bool,
	last_write: f64,
	writing:    bool,
	write_done: u32, // atomic: the worker is past the rename
	write_again: bool,
	saved_hash: u64,
}

// ── Keys ─────────────────────────────────────────────────────────────────────

@(private = "file")
td_alloc :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

td_key_make :: proc(a: string, b := "") -> (k: Td_Key) {
	k.len = copy(k.buf[:], a)
	k.len += copy(k.buf[k.len:], b)
	return
}

@(private = "file")
td_str :: proc(k: ^Td_Key) -> string {return string(k.buf[:k.len])}

td_key_pane :: proc(serial: u32) -> Td_Key {
	b: [32]u8
	return td_key_make(fmt.bprintf(b[:], TD_PANE + "%d", serial))
}

td_key_home :: proc(path: string) -> Td_Key {return td_key_make(TD_HOME, path)}

td_key_agent :: proc(app: ^App_State, idx: int) -> Td_Key {
	if idx < 0 || idx >= app.agent_count || row_kind(&app.agents[idx]) != .Chat do return {}
	return td_key_make(agent_id(&app.agents[idx]))
}

// The surface on screen.
td_key_shown :: proc(app: ^App_State) -> Td_Key {
	if app.active_agent >= 0 && app.active_agent < app.agent_count {
		k := td_key_agent(app, app.active_agent)
		cgo_key(app, &k) // composer_go.odin: the line of the chat the box is at
		return k
	}
	if app.split_home_draft != 0 do return td_key_pane(app.split_home_draft)
	if i := hd_current(app); i >= 0 {
		d := &app.home_drafts.d[i]
		return td_key_home(string(d.path_buf[:d.path_len]))
	}
	return {}
}

@(private = "file")
td_find :: proc(s: ^Thread_Drafts, key: string) -> int {
	for &e, i in s.d do if e.key == key do return i
	return -1
}

// Row `idx` has words that were not sent.
thread_draft_has :: proc(app: ^App_State, idx: int) -> bool {
	k := td_key_agent(app, idx)
	return k.len > 0 && td_find(&app.thread_drafts, td_str(&k)) >= 0
}

// Files waiting in the message box of row `idx`, which is not on screen.
thread_draft_attached :: proc(app: ^App_State, idx: int) -> int {
	k := td_key_agent(app, idx)
	if k.len == 0 do return 0
	i := td_find(&app.thread_drafts, td_str(&k))
	return i >= 0 ? len(app.thread_drafts.d[i].body.atts) : 0
}

@(private = "file")
td_free :: proc(e: ^Thread_Draft) {
	delete(e.key, td_alloc())
	stash_entry_free(&e.body)
	e^ = {}
}

@(private = "file")
td_remove :: proc(s: ^Thread_Drafts, i: int) {
	td_free(&s.d[i])
	ordered_remove(&s.d, i)
	s.dirty = true
}

thread_drafts_destroy :: proc(app: ^App_State) {
	s := &app.thread_drafts
	for &e in s.d do td_free(&e)
	delete(s.d)
	delete(s.path, td_alloc())
	s^ = {}
}

// ── Composer <-> draft ───────────────────────────────────────────────────────

// Quotes, pasted text and context chips are the app's, not an App_State's: a test's own app has none.
@(private = "file")
td_has_chips :: proc(app: ^App_State) -> bool {return app == &g_app}

// Where byte `off` of the composer's text lands once its images are written as "[Image N]".
@(private = "file")
td_offset_out :: proc(app: ^App_State, raw: string, off: int) -> int {
	if off < 0 do return -1
	return len(composer_inline_export(app, raw[:clamp(off, 0, len(raw))], .Mark))
}

// And back.
@(private = "file")
td_offset_in :: proc(app: ^App_State, raw: string, off: int) -> int {
	if off < 0 do return -1
	i, e := 0, 0
	for i < len(raw) && e < off {
		if _, ok := inline_tok_at(raw, i); ok {
			e += len(composer_inline_export(app, raw[i:i + 4], .Mark))
			i += 4
		} else {
			e += 1
			i += 1
		}
	}
	return i
}

// A copy of what the composer holds, less the pasted text when it is what s.d[old] has already.
@(private = "file")
td_capture :: proc(app: ^App_State, home: bool, old := -1) -> (e: Thread_Draft) {
	s := &app.thread_drafts
	f := &app.composer_field
	if !home && (inline_has_tok(field_str(f)) || len(app.composer_attachments) > 0) do composer_inline_sync(app)
	raw := field_str(f)

	e.anchor = -1
	if td_has_chips(app) {
		// Pasted text can run to megabytes: copied only when it changed.
		same := old >= 0 && len(s.d[old].body.pastes) == g_paste_chips.n
		if same do for p, i in s.d[old].body.pastes do if p != g_paste_chips.chips[i].text {
			same = false
			break
		}
		stash_parts_capture(&e.body, raw, quotes = !home, pastes = !same)
		if same do e.body.pastes, s.d[old].body.pastes = s.d[old].body.pastes, e.body.pastes
	}
	if !home {
		stash_text_capture(app, &e.body, raw)
		e.cursor = td_offset_out(app, raw, field_cursor(f))
		if f.cursor_active do e.anchor = td_offset_out(app, raw, f.sel_anchor)
	}
	return
}

@(private = "file")
td_empty :: proc(e: ^Thread_Draft) -> bool {
	return stash_entry_empty(&e.body)
}

// Keeps what the composer holds under `key`; an empty composer leaves no draft.
@(private = "file")
td_store :: proc(app: ^App_State, key: string) {
	if cgo_key_is_queue(key) do return // composer_go.odin: a waiting message, kept in the queue
	s := &app.thread_drafts
	h := td_alloc()
	old := td_find(s, key)
	e := td_capture(app, strings.has_prefix(key, TD_HOME), old)
	if ask_ui_holds_composer(app, key) { // ask_ui.odin: a question's typed answer/attachments, not a draft
		delete(e.body.text, h)
		e.body.text, e.cursor, e.anchor = "", 0, -1
		for a in e.body.atts do delete(a, h)
		clear(&e.body.atts)
	}
	if old >= 0 do td_remove(s, old)
	if td_empty(&e) {
		td_free(&e)
		return
	}
	e.key = strings.clone(key, h)
	e.body.created_at = diri_now_unix()
	if s.d == nil do s.d = make([dynamic]Thread_Draft, 0, 8, h)
	append(&s.d, e)
	s.dirty = true
	for len(s.d) > THREAD_DRAFT_CAP {
		drop := 0
		for &o, i in s.d do if o.closed {
			drop = i
			break
		}
		td_remove(s, drop)
	}
}

@(private = "file")
td_clear_composer :: proc(app: ^App_State, home: bool) {
	if !home {
		field_clear(&app.composer_field)
		composer_clear_attachments(app)
	}
	if td_has_chips(app) {
		if !home do composer_quotes_clear()
		composer_paste_clear()
		composer_secrets_clear()
		composer_context_clear()
	}
	mention_popup_close(&app.mention_popup)
}

@(private = "file")
td_load :: proc(app: ^App_State, i: int) {
	e := &app.thread_drafts.d[i]
	e.closed = false
	if strings.has_prefix(e.key, TD_HOME) {
		if td_has_chips(app) do stash_parts_apply(app, &e.body)
		return
	}
	td_fill(app, e)
}

// An empty composer gets everything in `e`.
@(private = "file")
td_fill :: proc(app: ^App_State, e: ^Thread_Draft) {
	f := &app.composer_field
	stash_text_apply(app, &e.body)
	if strings.has_prefix(e.key, TD_PANE) && len(e.body.quotes) == 0 do composer_quotes_absorb(app) // it was a home draft: its quotes are in its text
	if td_has_chips(app) do stash_parts_apply(app, &e.body)
	raw := field_str(f)
	if len(raw) == 0 do return
	f.cursor = clamp(td_offset_in(app, raw, e.cursor), 0, f.len)
	f.sel_anchor = min(td_offset_in(app, raw, e.anchor), f.len)
	f.cursor_active = true
	f.stick_bottom = f.cursor == f.len
}

// What the composer holds, out of it for a while (message_actions.odin: a sent message is edited there).
thread_draft_take :: proc(app: ^App_State) -> Thread_Draft {
	e := td_capture(app, false)
	td_clear_composer(app, false)
	return e
}

// And back, in place of what is there now.
thread_draft_put :: proc(app: ^App_State, e: ^Thread_Draft) {
	td_clear_composer(app, false)
	td_fill(app, e)
	td_free(e)
}

// ── Switching ────────────────────────────────────────────────────────────────

// Before another surface is shown: the composer goes to the one being left. Nothing happens when
// `next` is the one already shown.
thread_draft_leave :: proc(app: ^App_State, next: Td_Key = {}) {
	s := &app.thread_drafts
	next := next
	if s.hold || s.bound.len == 0 || td_str(&s.bound) == td_str(&next) do return
	if app == &g_app {
		if dict_active(&g_cvoice.dict) do cvoice_done(app) // what was said stays in the chat it was said to
		g_cvoice.rim = {}
		msg_edit_cancel(app) // a sent message being edited: its chat's own draft comes back first
	}
	was := s.bound
	ask_ui_composer_leave(app, td_str(&was)) // ask_ui.odin: a question's typed answer is not a draft
	cgo_edit_leave(app, td_str(&was)) // composer_go.odin: an edited waiting message keeps its changes
	s.bound = {}
	td_store(app, td_str(&was))
	td_clear_composer(app, strings.has_prefix(td_str(&was), TD_HOME))
}

// The composer now belongs to the surface on screen and holds its draft.
thread_draft_bind :: proc(app: ^App_State) {
	s := &app.thread_drafts
	if s.hold do return
	key := td_key_shown(app)
	if td_str(&key) == td_str(&s.bound) do return
	from_home := strings.has_prefix(td_str(&s.bound), TD_HOME)
	to_home := strings.has_prefix(td_str(&key), TD_HOME)
	thread_draft_leave(app, key)
	// home_drafts.odin has the words; a surface shown without leaving the home first doesn't get them.
	if from_home && !to_home do td_clear_composer(app, false)
	s.bound = key
	i := td_find(s, td_str(&key))
	if i < 0 do return // what was added where no chat was shown stays
	if to_home {
		td_load(app, i)
		return
	}
	extra := td_capture(app, false)
	defer td_free(&extra)
	td_clear_composer(app, false)
	td_load(app, i)
	if td_empty(&extra) do return
	f := &app.composer_field // and follows the chat's own draft when it has one
	for a in extra.body.atts do _ = composer_add_attachment(app, a, false)
	from := f.len
	if txt := strings.trim_space(extra.body.text); len(txt) > 0 {
		f.cursor, f.sel_anchor = f.len, -1
		if f.len > 0 do _ = field_append_text(f, "\n\n", true)
		from = f.len
		_ = field_append_text(f, txt, true)
	} else if len(extra.body.quotes) > 0 && f.len > 0 {
		f.cursor, f.sel_anchor = f.len, -1
		_ = field_append_text(f, "\n\n", true)
		from = f.len
	}
	if td_has_chips(app) do stash_parts_apply(app, &extra.body, from)
}

// submit_prompt, start and end. The send reads the composer while it creates and shows sessions, so
// nothing is swapped until it is over; by then the composer is empty and the draft is gone with it.
thread_draft_send_begin :: proc(app: ^App_State) {app.thread_drafts.hold = true}

thread_draft_send_end :: proc(app: ^App_State) {
	s := &app.thread_drafts
	s.hold = false
	key := td_key_shown(app)
	if s.bound.len > 0 && td_str(&s.bound) == td_str(&key) {
		if !td_editing(app) do td_store(app, td_str(&s.bound))
	} else {
		thread_draft_bind(app)
	}
	if s.dirty do thread_drafts_save(app)
}

// The chat (or the project's new-session draft) `key` was closed. `undo`: ⌘Z can bring it back, and
// its words with it.
thread_draft_closed :: proc(app: ^App_State, key: Td_Key, undo: bool) {
	s := &app.thread_drafts
	key := key
	k := td_str(&key)
	if len(k) == 0 do return
	if td_str(&s.bound) == k || cgo_key_of_thread(td_str(&s.bound), k) do thread_draft_leave(app)
	if !undo do thread_draft_drop_places(app, k)
	i := td_find(s, k)
	if i < 0 do return
	if undo {
		s.d[i].closed = true
		s.dirty = true
	} else {
		td_remove(s, i)
	}
	if !s.hold do thread_drafts_save(app)
}

// The notes written along chat `tid` (composer_go.odin): sent, or closed with it.
thread_draft_drop_places :: proc(app: ^App_State, tid: string) {
	s := &app.thread_drafts
	#reverse for &e, i in s.d do if cgo_key_of_thread(e.key, tid) do td_remove(s, i)
}

// The same surface under a new name: a new chat got its real id, or a home draft moved to another project.
thread_draft_rename :: proc(app: ^App_State, from, to: Td_Key) {
	s := &app.thread_drafts
	from, to := from, to
	if from.len == 0 || to.len == 0 || td_str(&from) == td_str(&to) do return
	if td_str(&s.bound) == td_str(&from) do s.bound = to
	i := td_find(s, td_str(&from))
	if i < 0 do return
	if j := td_find(s, td_str(&to)); j >= 0 {
		td_remove(s, j)
		i = td_find(s, td_str(&from))
	}
	delete(s.d[i].key, td_alloc())
	s.d[i].key = strings.clone(td_str(&to), td_alloc())
	s.dirty = true
}

// A project's draft goes on as a pane: home_drafts.odin kept its words, this its pasted text and chips.
thread_draft_from_home :: proc(app: ^App_State, from, to: Td_Key, text: string, atts: []string) {
	s := &app.thread_drafts
	from, to := from, to
	h := td_alloc()
	if td_find(s, td_str(&from)) >= 0 do thread_draft_rename(app, from, to)
	else if len(text) == 0 && len(atts) == 0 do return
	else {
		if s.d == nil do s.d = make([dynamic]Thread_Draft, 0, 8, h)
		append(&s.d, Thread_Draft{key = strings.clone(td_str(&to), h)})
	}
	i := td_find(s, td_str(&to))
	if i < 0 do return
	e := &s.d[i]
	delete(e.body.text, h)
	e.body.text = strings.clone(text, h)
	e.body.created_at = diri_now_unix()
	for a in e.body.atts do delete(a, h)
	delete(e.body.atts)
	e.body.atts = make([dynamic]string, 0, len(atts), h)
	for a in atts do append(&e.body.atts, strings.clone(a, h))
	e.cursor, e.anchor, e.closed = len(text), -1, false
	s.dirty = true
}

// What is kept under `key`: its text, with images as "[Image N]" and quotes in place, and their files.
thread_draft_words :: proc(app: ^App_State, key: Td_Key) -> (text: string, atts: []string, ok: bool) {
	key := key
	i := key.len > 0 ? td_find(&app.thread_drafts, td_str(&key)) : -1
	if i < 0 do return
	e := &app.thread_drafts.d[i]
	text = e.body.text
	#reverse for &q in e.body.quotes do if q.n <= 0 { // from before they had a place: first, in order
		words := len(q.prefix) > 0 ? strings.concatenate({q.prefix, "\n", q.text}, context.temp_allocator) : q.text
		text = inline_quote_put(text, 0, 0, words, 0)
	}
	for &q in e.body.quotes {
		mark := inline_ref_text(.Quote, q.n)
		at := strings.index(text, mark)
		if q.n <= 0 || at < 0 do continue
		words := len(q.prefix) > 0 ? strings.concatenate({q.prefix, "\n", q.text}, context.temp_allocator) : q.text
		text = inline_quote_put(text, at, at + len(mark), words, q.n)
	}
	return text, e.body.atts[:], true
}

thread_draft_quotes_drop :: proc(app: ^App_State, key: Td_Key) {
	key := key
	i := key.len > 0 ? td_find(&app.thread_drafts, td_str(&key)) : -1
	if i < 0 do return
	e := &app.thread_drafts.d[i]
	for &q in e.body.quotes {
		delete(q.text, td_alloc())
		delete(q.who, td_alloc())
		delete(q.prefix, td_alloc())
	}
	clear(&e.body.quotes)
	app.thread_drafts.dirty = true
}

// The first line of an unsent draft, for a split pane that isn't focused. "" = none.
thread_draft_preview :: proc(app: ^App_State, key: Td_Key) -> string {
	key := key
	i := key.len > 0 ? td_find(&app.thread_drafts, td_str(&key)) : -1
	if i < 0 do return ""
	e := &app.thread_drafts.d[i]
	s := strings.trim_space(inline_drop_quote_marks(e.body.text, e.body.quotes[:]))
	if len(s) == 0 && len(e.body.quotes) > 0 do s = strings.trim_space(e.body.quotes[0].text)
	if len(s) == 0 && len(e.body.pastes) > 0 do s = paste_format_label(len(e.body.pastes[0]), paste_count_lines(e.body.pastes[0]))
	if len(s) == 0 && len(e.body.atts) > 0 do s = att_base_name(e.body.atts[0])
	if nl := strings.index_byte(s, '\n'); nl >= 0 do s = strings.trim_space(s[:nl])
	return s
}

// An unsent draft for a split pane that isn't focused, with its attachments and where its caret was.
// Quotes and pasted text aren't in the words: with nothing else in it, the draft is named by them.
thread_draft_rest :: proc(app: ^App_State, key: Td_Key) -> (text: string, atts: []string, cursor: int) {
	key := key
	i := key.len > 0 ? td_find(&app.thread_drafts, td_str(&key)) : -1
	if i < 0 do return
	e := &app.thread_drafts.d[i]
	text, atts, cursor = e.body.text, e.body.atts[:], e.cursor
	if len(e.body.quotes) > 0 {
		text = strings.trim_space(inline_drop_quote_marks(text, e.body.quotes[:]))
		cursor = len(text)
	}
	if len(text) == 0 && len(atts) == 0 {
		text = thread_draft_preview(app, key)
		cursor = len(text)
	}
	return
}

// What ⌘Z in the composer belongs to: the chat itself, not its place in the sidebar.
thread_draft_undo_key :: proc(app: ^App_State) -> i64 {
	key := td_key_shown(app)
	return key.len > 0 ? i64(td_hash(key.buf[:key.len], 0)) : i64(app.active_agent)
}

// ── thread-drafts.json ───────────────────────────────────────────────────────

@(private = "file")
td_hash :: proc(b: []u8, h: u64) -> u64 {
	if len(b) == 0 do return h * 0x9E3779B97F4A7C15 + 1
	return xxhash.XXH3_64_with_seed(b, h ~ u64(len(b)) * 0x9E3779B97F4A7C15)
}

// Everything in the composer that a draft keeps, as a number: equal means nothing to save.
@(private = "file")
td_composer_sig :: proc(app: ^App_State) -> u64 {
	h := td_hash(app.thread_drafts.bound.buf[:app.thread_drafts.bound.len], 0)
	txt := field_str(&app.composer_field)
	if ca := composer_text_analysis_for_field(&app.composer_field, txt); ca != nil {
		g := ca.text_gen
		h = td_hash(([^]u8)(&g)[:size_of(g)], h)
	} else {
		h = td_hash(transmute([]u8)txt, h)
	}
	for a in app.composer_attachments do h = td_hash(transmute([]u8)a, h)
	if td_has_chips(app) {
		n := [?]u64{u64(g_cq.n), u64(g_paste_chips.n), u64(g_secret_chips.n), g_ctx_chips.gen}
		h = td_hash(([^]u8)(&n)[:size_of(n)], h)
		for i in 0 ..< g_paste_chips.n do h = h * 31 + u64(uintptr(raw_data(g_paste_chips.chips[i].text)))
	}
	return h
}

// The composer holds something other than the chat's draft right now.
@(private = "file")
td_editing :: proc(app: ^App_State) -> bool {return app == &g_app && g_msg_act.edit_mi >= 0}

// A closed ⌘D pane's words go with it.
@(private = "file")
td_prune_panes :: proc(app: ^App_State) {
	s := &app.thread_drafts
	#reverse for &e, i in s.d {
		if !strings.has_prefix(e.key, TD_PANE) do continue
		serial, _ := strconv.parse_u64(e.key[len(TD_PANE):])
		if si, _ := split_find_draft(app, u32(serial)); si < 0 do td_remove(s, i)
	}
}

// Once per frame, after events. Returns true while a save still waits for a later frame.
thread_drafts_tick :: proc(app: ^App_State) -> (keep_alive: bool) {
	s := &app.thread_drafts
	if len(s.path) == 0 do return false
	if sig := td_composer_sig(app); sig != s.sig {
		s.sig = sig
		s.dirty = true
	}
	if !s.dirty do return false
	if app.elapsed_sec - s.last_write < THREAD_DRAFT_SAVE_SEC && app.elapsed_sec >= s.last_write do return true
	s.last_write = app.elapsed_sec
	if s.bound.len > 0 && !td_editing(app) do td_store(app, td_str(&s.bound))
	s.sig = td_composer_sig(app)
	td_prune_panes(app)
	thread_drafts_save(app)
	return false
}

thread_drafts_serialize :: proc(s: ^Thread_Drafts, allocator := context.temp_allocator) -> []u8 {
	sb := strings.builder_make(0, 1024, allocator)
	strings.write_string(&sb, `{"version":1,"drafts":[`)
	n := 0
	room := THREAD_DRAFT_PASTE_MAX
	#reverse for &e in s.d { // newest first
		if e.closed || strings.has_prefix(e.key, TD_PANE) || !stash_entry_on_disk(&e.body) do continue
		pasted := 0
		for p in e.body.pastes do pasted += len(p)
		pastes := pasted <= room
		if pastes do room -= pasted
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		strings.write_string(&sb, "\n" + `{"thread":`)
		json_write_str(&sb, e.key)
		fmt.sbprintf(&sb, `,"updated_at":%d,"cursor":%d,"text":`, e.body.created_at, e.cursor)
		json_write_str(&sb, e.body.text)
		stash_parts_write(&sb, &e.body, pastes)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}\n")
	return sb.buf[:]
}

thread_drafts_parse :: proc(s: ^Thread_Drafts, raw: []u8) {
	val, err := json.parse(raw, allocator = context.temp_allocator)
	if err != .None do return
	root, is_obj := val.(json.Object)
	if !is_obj do return
	arr, has := root["drafts"].(json.Array)
	if !has do return
	h := td_alloc()
	if s.d == nil do s.d = make([dynamic]Thread_Draft, 0, 8, h)
	#reverse for v in arr[:min(len(arr), THREAD_DRAFT_CAP)] { // oldest first in memory
		o, ok := v.(json.Object)
		if !ok do continue
		key := json_obj_str(o, "thread", "")
		if len(key) == 0 || len(key) > len(Td_Key{}.buf) || td_find(s, key) >= 0 do continue
		e := Thread_Draft{anchor = -1, key = strings.clone(key, h)}
		e.body.text = strings.clone(json_obj_str(o, "text", ""), h)
		e.body.created_at = i64(json_obj_int(o, "updated_at", 0))
		e.cursor = json_obj_int(o, "cursor", len(e.body.text))
		stash_parts_read(o, &e.body)
		append(&s.d, e)
	}
}

// At launch, before anything is shown.
thread_drafts_init :: proc(app: ^App_State, path: string) {
	s := &app.thread_drafts
	delete(s.path, td_alloc())
	s.path = strings.clone(path, td_alloc())
	if raw, err := os.read_entire_file_from_path(path, context.temp_allocator); err == nil do thread_drafts_parse(s, raw)
	s.saved_hash = td_hash(thread_drafts_serialize(s), 0)
	s.sig = td_composer_sig(app)
	s.dirty = false
}

thread_drafts_default_path :: proc(allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/thread-drafts.json", diri_data_dir(context.temp_allocator), allocator = allocator)
}

@(private = "file")
td_write_file :: proc(path: string, bytes: []u8) {
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, bytes, {.Read_User, .Write_User}) == nil do _ = os.rename(tmp, path)
}

@(private = "file")
Td_Write_Job :: struct {
	path:  string,
	bytes: []u8,
}

@(private = "file")
td_write_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	job := (^Td_Write_Job)(p)
	td_write_file(job.path, job.bytes)
	sync.atomic_store(&g_app.thread_drafts.write_done, 1)
}

@(private = "file")
td_write_finished :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	job := (^Td_Write_Job)(p)
	delete(job.path, td_alloc())
	delete(job.bytes, td_alloc())
	free(job, td_alloc())
	s := &g_app.thread_drafts
	s.writing = false
	if s.write_again {
		s.write_again = false
		thread_drafts_save(&g_app)
	}
}

// Off the main thread, one write at a time. A test's own app writes in place.
thread_drafts_save :: proc(app: ^App_State) {
	s := &app.thread_drafts
	if len(s.path) == 0 do return
	if s.writing {
		s.write_again = true
		return
	}
	s.dirty = false
	bytes := thread_drafts_serialize(s)
	h := td_hash(bytes, 0)
	if h == s.saved_hash do return
	s.saved_hash = h
	if app != &g_app || ODIN_TEST {
		td_write_file(s.path, bytes)
		return
	}
	job := new(Td_Write_Job, td_alloc())
	job.path = strings.clone(s.path, td_alloc())
	job.bytes = make([]u8, len(bytes), td_alloc())
	copy(job.bytes, bytes)
	s.writing = true
	sync.atomic_store(&s.write_done, 0)
	diri_os_dispatch_async_bg(td_write_work, td_write_finished, job)
}

// Quitting: what was typed in the last second too. Waits for a write under way, so the older one can't land last.
thread_drafts_flush :: proc(app: ^App_State) {
	s := &app.thread_drafts
	if len(s.path) == 0 do return
	if app == &g_app do msg_edit_cancel(app)
	if s.bound.len > 0 do td_store(app, td_str(&s.bound))
	td_prune_panes(app)
	for _ in 0 ..< 100 {
		if !s.writing || sync.atomic_load(&s.write_done) == 1 do break
		time.sleep(5 * time.Millisecond)
	}
	bytes := thread_drafts_serialize(s)
	if h := td_hash(bytes, 0); h != s.saved_hash {
		s.saved_hash = h
		td_write_file(s.path, bytes)
	}
}
