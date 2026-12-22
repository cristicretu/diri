package diri

// What a row of app.agents holds beyond the name, place and status every row has. A row is one kind
// of session at a time, so the kind is which of these it holds: there is no separate field to keep in
// step, and a note can't have a terminal's folder.

Session_Data :: union #no_nil {
	Chat_Data,
	Terminal_Data,
	Browser_Data,
	Phone_Data,
	Note_Data,
	Diff_Data, // the Changes pane: its state is g_dv (diff_view.odin)
	Plugin_Data,
}

Chat_Data :: struct {
	offline: ^Offline_Chat, // nil: none, which is every chat the service knows
}

// Messages typed while the service was away. Their own allocation: they are the bulk of a row, and
// almost no row has any. Rows are copied when they move, close and come back, and the copies share it,
// so it stays until Diri quits.
Offline_Chat :: struct {
	msgs:  [MAX_MESSAGES]Message,
	count: int,
}

// A row's copy of a folder is cut here; what needs the whole path keeps its own (d1_rows_cwd).
ROW_PATH_CAP :: 256

Terminal_Data :: struct {
	slot:             Maybe(int), // in app.terms; nil: not started, or its pane is closed
	agent:            Tui_Agent_Kind, // the agent running in it
	seen_done:        bool, // what it finished last was looked at
	wt_pending:       bool, // its worktree is being made (dispatch_async_worktree_term)
	icon:             u8, // Term_Prog_Icon of its last foreground program (terminal_names.odin)
	dup_hidden:       bool, // dup_resume.odin: another row shows this conversation
	dup_copies:       u8, // dup_resume.odin: running copies of this row's conversation (>1: offer to close extras)
	dup_ext_pid:      i32, // dup_resume.odin: the conversation runs in another app's process (read-only pane)
	title_from_diri1: bool, // diri1_import_rest.odin: shows Diri 1.0's title, kept over terminal titles
	d1_title_checked: bool, // diri1_import_rest.odin: looked up once
	cwd_buf:          [ROW_PATH_CAP]u8, // where it starts
	cwd_len:          int,
	resume_buf:       [256]u8, // the conversation to resume, as its agent names it
	resume_len:       int,
	dterm_id_buf:     [24]u8, // the daemon's terminal for this row (dterm_client.odin)
	dterm_id_len:     int,
	diri1_source_buf: [64]u8, // the Diri 1.0 session it was imported from
	diri1_source_len: int,
	d1_sid_buf:       [64]u8, // d1_holder.odin: the Diri 1.0 session this row is, while it runs there
	d1_sid_len:       int,
}

Browser_Data :: struct {
	slot: Maybe(int), // in app.browsers
}

Phone_Data :: struct {
	slot: Maybe(int), // in app.phones
}

Note_Data :: struct {
	slot:   Maybe(int), // in app.notes; nil: not opened yet
	id_buf: [64]u8, // ~/.diri-odin/notes/<id>.json
	id_len: int,
}

Diff_Data :: struct {}

Plugin_Data :: struct {
	slot:   Maybe(int), // in g_plugin_pool (plugin_page.odin); nil: not started
	id_buf: [PLUGIN_ID_CAP]u8, // the plugin it shows, as its manifest names it
	id_len: int,
}

row_kind :: proc(a: ^Agent_Thread) -> Session_Kind {
	switch _ in a.data {
	case Chat_Data:     return .Chat
	case Terminal_Data: return .Terminal
	case Browser_Data:  return .Browser
	case Phone_Data:    return .Phone
	case Note_Data:     return .Note
	case Diff_Data:     return .Diff
	case Plugin_Data:   return .Plugin
	}
	return .Chat
}

// The row's terminal side; nil for every other kind.
row_terminal :: proc(a: ^Agent_Thread) -> ^Terminal_Data {
	td, _ := &a.data.(Terminal_Data)
	return td
}

// ── Reading one fact off any row: "" / nil / zero when its kind has none ─────

row_cwd :: proc(a: ^Agent_Thread) -> string {
	td := row_terminal(a)
	return td != nil ? string(td.cwd_buf[:td.cwd_len]) : ""
}

row_resume_id :: proc(a: ^Agent_Thread) -> string {
	td := row_terminal(a)
	return td != nil ? string(td.resume_buf[:td.resume_len]) : ""
}

row_dterm_id :: proc(a: ^Agent_Thread) -> string {
	td := row_terminal(a)
	return td != nil ? string(td.dterm_id_buf[:td.dterm_id_len]) : ""
}

row_diri1_source :: proc(a: ^Agent_Thread) -> string {
	td := row_terminal(a)
	return td != nil ? string(td.diri1_source_buf[:td.diri1_source_len]) : ""
}

row_d1_sid :: proc(a: ^Agent_Thread) -> string {
	td := row_terminal(a)
	return td != nil ? string(td.d1_sid_buf[:td.d1_sid_len]) : ""
}

row_note_id :: proc(a: ^Agent_Thread) -> string {
	nd, ok := &a.data.(Note_Data)
	return ok ? string(nd.id_buf[:nd.id_len]) : ""
}

row_plugin_id :: proc(a: ^Agent_Thread) -> string {
	pd, ok := &a.data.(Plugin_Data)
	return ok ? string(pd.id_buf[:pd.id_len]) : ""
}

row_term_agent :: proc(a: ^Agent_Thread) -> Tui_Agent_Kind {
	td := row_terminal(a)
	return td != nil ? td.agent : .Shell
}

row_dup_hidden :: proc(a: ^Agent_Thread) -> bool {
	td := row_terminal(a)
	return td != nil && td.dup_hidden
}

row_dup_copies :: proc(a: ^Agent_Thread) -> int {
	td := row_terminal(a)
	return td != nil ? int(td.dup_copies) : 0
}

row_dup_pid :: proc(a: ^Agent_Thread) -> i32 {
	td := row_terminal(a)
	return td != nil ? td.dup_ext_pid : 0
}

row_offline_msgs :: proc(a: ^Agent_Thread) -> []Message {
	cd, ok := &a.data.(Chat_Data)
	if !ok || cd.offline == nil do return nil
	return cd.offline.msgs[:cd.offline.count]
}

offline_chat_add :: proc(a: ^Agent_Thread, prompt: string) {
	cd, ok := &a.data.(Chat_Data)
	if !ok do return
	if cd.offline == nil do cd.offline = new(Offline_Chat)
	o := cd.offline
	if o.count + 2 > MAX_MESSAGES do return
	typed := &o.msgs[o.count]
	typed^ = Message{from_user = true}
	typed.text_len = copy(typed.text_buf[:], prompt)
	o.msgs[o.count + 1] = Message{i18n_key = .New_Reply_Offline, has_key = true}
	o.count += 2
}

// ── What a row has open ──────────────────────────────────────────────────────

row_term_slot :: proc(a: ^Agent_Thread) -> (slot: int, ok: bool) {
	td := row_terminal(a)
	if td == nil do return
	return td.slot.?
}

row_browser_slot :: proc(a: ^Agent_Thread) -> (slot: int, ok: bool) {
	bd := (&a.data.(Browser_Data)) or_return
	return bd.slot.?
}

row_phone_slot :: proc(a: ^Agent_Thread) -> (slot: int, ok: bool) {
	pd := (&a.data.(Phone_Data)) or_return
	return pd.slot.?
}

row_note_slot :: proc(a: ^Agent_Thread) -> (slot: int, ok: bool) {
	nd := (&a.data.(Note_Data)) or_return
	return nd.slot.?
}

row_plugin_slot :: proc(a: ^Agent_Thread) -> (slot: int, ok: bool) {
	pd := (&a.data.(Plugin_Data)) or_return
	return pd.slot.?
}

// The row's own terminal. app_term_for_agent also gives the read-only one of a conversation another
// app runs.
row_term :: proc(app: ^App_State, a: ^Agent_Thread) -> ^Term_Session {
	slot := row_term_slot(a) or_else -1
	return slot >= 0 ? app.terms[slot] : nil
}

row_browser :: proc(app: ^App_State, a: ^Agent_Thread) -> ^Browser_Tab_State {
	slot := row_browser_slot(a) or_else -1
	return slot >= 0 && app.browser_used[slot] ? &app.browsers[slot] : nil
}

row_phone :: proc(app: ^App_State, a: ^Agent_Thread) -> ^Phone_Pane_State {
	slot := row_phone_slot(a) or_else -1
	return slot >= 0 && app.phone_used[slot] ? &app.phones[slot] : nil
}

row_note :: proc(app: ^App_State, a: ^Agent_Thread) -> ^Note_Editor_State {
	slot := row_note_slot(a) or_else -1
	return slot >= 0 && app.note_used[slot] ? app.notes[slot] : nil
}

row_plugin :: proc(a: ^Agent_Thread) -> ^Plugin_Instance {
	slot := row_plugin_slot(a) or_else -1
	return slot >= 0 && g_plugin_pool.used[slot] ? &g_plugin_pool.instances[slot] : nil
}

// Ends what the row has open: the terminal, the page, the note's editor or the plugin.
row_release :: proc(app: ^App_State, a: ^Agent_Thread) {
	switch &d in a.data {
	case Terminal_Data:
		if ts := row_term(app, a); ts != nil {
			term_session_destroy(ts)
			app.terms[d.slot.?] = nil
		}
		d.slot = nil
	case Browser_Data:
		if bt := row_browser(app, a); bt != nil {
			if bt.native_slot >= 0 do diri_os_browser_destroy(bt.native_slot)
			bt^ = {}
			app.browser_used[d.slot.?] = false
		}
		d.slot = nil
	case Phone_Data:
		if pp := row_phone(app, a); pp != nil {
			phone_pane_destroy(pp)
			app.phone_used[d.slot.?] = false
		}
		d.slot = nil
	case Note_Data:
		if row_note(app, a) != nil do app_note_slot_release(app, d.slot.?)
		d.slot = nil
	case Plugin_Data:
		if row_plugin(a) != nil do plugin_pool_release(d.slot.?)
		d.slot = nil
	case Chat_Data, Diff_Data:
	}
}
