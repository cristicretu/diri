package diri

// Instant new sessions: Enter on the ⌘T view (or a ⌘D draft pane) shows the new session in that same
// frame, before the daemon has created it.
//
// The client picks the thread id ("t-<unix>-c<hex>") and sends it with the first prompt; a daemon
// that knows the form adopts it, so the provisional session and the real one share one id and nothing
// has to be re-pointed. Until the daemon's state lists that id, every state snapshot the client parses
// gets the provisional thread laid over it (user bubble, running, newest in its project), so an
// unrelated roster echo (another session finishing, a prefs save) cannot drop the row or move the
// selection. Older daemons that mint their own id are matched by project + first prompt instead.
//
// Before this, the send path selected "the newest thread" on the next roster change. Any echo that
// arrived first (constantly, with other sessions running; and always during the 2-4 s `git worktree
// add` of a new-worktree send) selected the previously newest thread, i.e. the last focused session.
//
// If the daemon never confirms (write failed, disconnected, 15 s without the thread) the session stays
// on screen with an inline error and Retry. The same when its worktree can't be made: the prompt never
// goes to the project folder instead, and Retry makes the worktree again.
//
// Cost: nothing per frame while no send is in flight; one list scan per parsed state snapshot.

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:testing"
import "core:time"

SEND_INSTANT_TIMEOUT_MS :: 15_000
SEND_INSTANT_DAEMON_WAIT_MS :: 60_000 // a daemon slow to start after a restart

Provisional_Phase :: enum u8 {
	Creating, // waiting for the worktree; nothing sent yet
	Sent,
	Failed,
	Resolved, // the daemon's state has it; dropped at the next roster sync
}

Provisional_Send :: struct {
	from_note:    bool, // linked before the first send; only its exact ID can confirm it
	not_sent: bool,
	id:           string,
	real_id:      string, // set only when an older daemon minted its own id
	group:        int,
	model_id:     string,
	prompt:       string,
	cwd:          string,
	attachments:  [dynamic]string,
	effort:       Effort_Level,
	efforts:      string, // as the chat's own (chat_effort.odin)
	phase:        Provisional_Phase,
	created_unix: i64,
	sent_at:      time.Tick,
	followups:    [dynamic]string, // typed into the session while its worktree was still being made
	remote:       Remote_Chat_Target, // runs on a host (remote_chat.odin); strings owned
	jid:          string,             // journal id, written at Enter (thread_journal.odin)
	followup_jids: [dynamic]string,
	perm:         Perm_Mode, // the ⌘T mode pick, sent as the chat's own (approvals_ui.odin)
	error_dismissed: bool,   // the failure was read and closed (chat_error_card.odin)
	code_mode:    bool,      // the picker's Code Mode pick, sent with the first prompt (code_mode.odin)
	claude_modes: Claude_Modes, // its Ultracode and Fast picks (claude_modes.odin)
	codex_persistent: bool,  // the picker's Persistent pick, likewise (codex_modes.odin)
	speed:        string,    // and its speed
	wt_failed:    bool,      // its worktree couldn't be made; the next try makes it first
	wt_base:      string,    // the branch that worktree starts from
	wt_why:       string,    // git's reason
	waits_daemon: bool,      // .Creating, ready to go, and no daemon to take it yet (send_instant_tick)
}

@(private = "file")
g_send_instant_seq: u32

// ── Ids ─────────────────────────────────────────────────────────────────────

send_instant_new_id :: proc(allocator := context.allocator) -> string {
	g_send_instant_seq += 1
	return fmt.aprintf("t-%d-c%x%04x", diri_now_unix(), g_send_instant_seq, rand.uint32() & 0xFFFF, allocator = allocator)
}

// The form send_instant_new_id makes; the daemon adopts only this (never a deleted thread's old id).
thread_id_is_client_proposed :: proc(id: string) -> bool {
	if len(id) < 6 || len(id) > 48 || !strings.has_prefix(id, "t-") do return false
	dash := strings.index(id[2:], "-c")
	if dash <= 0 do return false
	for b in transmute([]u8)id {
		ok := (b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '-'
		if !ok do return false
	}
	return true
}

// ── Client store overlay ────────────────────────────────────────────────────

send_instant_find :: proc(c: ^Daemon_Client, id: string) -> ^Provisional_Send {
	if len(id) == 0 do return nil
	for &p in c.provisional do if p.id == id do return &p
	return nil
}

@(private = "file")
si_destroy :: proc(p: ^Provisional_Send) {
	delete(p.id)
	delete(p.real_id)
	delete(p.model_id)
	delete(p.efforts)
	delete(p.speed)
	delete(p.prompt)
	delete(p.cwd)
	for a in p.attachments do delete(a)
	delete(p.attachments)
	for f in p.followups do delete(f)
	delete(p.followups)
	delete(p.jid)
	delete(p.wt_base)
	delete(p.wt_why)
	for f in p.followup_jids do delete(f)
	delete(p.followup_jids)
	delete(p.remote.host)
	delete(p.remote.remote_cwd)
	delete(p.remote.origin)
	p^ = {}
}

@(private = "file")
si_error :: proc(p: ^Provisional_Send) -> string {
	if p.from_note do return note_chat_words(p.not_sent ? .Not_Sent : .Unconfirmed)
	if !p.wt_failed do return tr(g_app.locale, .Send_Not_Started)
	if len(p.wt_why) == 0 do return tr(g_app.locale, .Send_No_Worktree)
	return fmt.tprintf("%s\n%s", tr(g_app.locale, .Send_No_Worktree), p.wt_why)
}

@(private = "file")
si_make_thread :: proc(p: ^Provisional_Send) -> Store_Thread {
	failed := p.phase == .Failed
	th := Store_Thread{
		id         = strings.clone(p.id),
		group_idx  = p.group,
		title      = clean_provisional_title(p.prompt, context.allocator),
		cwd        = strings.clone(p.cwd),
		model_id   = strings.clone(p.model_id),
		efforts    = strings.clone(p.efforts),
		running    = !failed,
		last_error = strings.clone(failed && !p.error_dismissed ? si_error(p) : ""),
		updated_at = p.created_unix,
		host       = strings.clone(p.remote.host),
		remote_cwd = strings.clone(p.remote.remote_cwd),
		origin     = strings.clone(p.remote.origin),
		perm_mode  = p.perm,
		code_mode  = p.code_mode,
		claude_modes = p.claude_modes,
		codex_persistent = p.codex_persistent,
		speed      = strings.clone(p.speed),
	}
	um := Store_Message{from_user = true, model_id = strings.clone(p.model_id), text = strings.clone(p.prompt), jid = strings.clone(p.jid)}
	for a in p.attachments do append(&um.attachments, strings.clone(a))
	um.att_refs = att_refs_for(um.text, len(um.attachments)) // inline_images.odin
	append(&th.messages, um)
	if !failed {
		append(&th.messages, Store_Message{model_id = strings.clone(p.model_id), text = strings.clone(""), started_at = p.created_unix})
	}
	for f in p.followups do append(&th.messages, Store_Message{from_user = true, model_id = strings.clone(p.model_id), text = strings.clone(f), att_refs = att_refs_for(f, 0)})
	return th
}

// An older daemon minted its own id: the new thread in this project whose first prompt is ours.
@(private = "file")
si_match_minted :: proc(c: ^Daemon_Client, p: ^Provisional_Send) -> int {
	for &th, ti in c.state.threads {
		if th.group_idx != p.group || th.updated_at < p.created_unix - 2 || len(th.messages) == 0 do continue
		if !th.messages[0].from_user || strings.trim_space(th.messages[0].text) != strings.trim_space(p.prompt) do continue
		claimed := false
		for &o in c.provisional do if &o != p && o.real_id == th.id do claimed = true
		if !claimed && send_instant_find(c, th.id) == nil do return ti
	}
	return -1
}

// After each parsed state snapshot: resolve what the daemon now has, lay the rest over the roster.
send_instant_overlay :: proc(c: ^Daemon_Client) {
	for &p in c.provisional {
		if p.phase == .Resolved do continue
		if store_find_thread(&c.state, p.id) >= 0 {
			p.phase = .Resolved
			continue
		}
		if p.phase == .Sent && !p.from_note {
			if ti := si_match_minted(c, &p); ti >= 0 {
				p.real_id = strings.clone(c.state.threads[ti].id)
				p.phase = .Resolved
				continue
			}
		}
		inject_at(&c.state.threads, 0, si_make_thread(&p))
	}
}

@(private = "file")
si_set_failed :: proc(c: ^Daemon_Client, p: ^Provisional_Send) {
	p.phase = .Failed
	p.error_dismissed = false
	usage_turn_not_sent(p.id) // analytics_usage.odin
	if ti := store_find_thread(&c.state, p.id); ti >= 0 {
		store_thread_destroy(&c.state.threads[ti])
		c.state.threads[ti] = si_make_thread(p)
	}
	c.dirty_version += 1
	c.roster_version += 1
}

// Explicit refusal, unlike a timeout, confirms this request never ran.
send_instant_note_refused :: proc(c: ^Daemon_Client, tid, jid: string) -> bool {
	p := send_instant_find(c, tid)
	if p == nil || !p.from_note || p.jid != jid || p.phase == .Resolved || p.not_sent do return false
	p.not_sent = true
	si_set_failed(c, p)
	return true
}

@(private = "file")
si_dispatch :: proc(c: ^Daemon_Client, p: ^Provisional_Send) {
	if p.wt_failed { // goes out from send_instant_ready
		p.wt_failed = false
		g_si_make_worktree(p)
		return
	}
	p.waits_daemon = c.expected && !daemon_client_connected(c)
	if p.waits_daemon { // the daemon is still coming up: goes out the moment it answers
		p.sent_at = time.tick_now()
		return
	}
	ok := daemon_client_connected(c) && daemon_client_send_prompt(c, p.id, p.group, p.model_id, p.prompt, p.cwd, p.attachments[:], nil, p.effort, p.remote, p.jid)
	if ok {
		for f, fi in p.followups do _ = daemon_client_send_prompt(c, p.id, p.group, p.model_id, f, p.cwd, effort = p.effort, msg_id = fi < len(p.followup_jids) ? p.followup_jids[fi] : "")
		for f in p.followups do delete(f)
		clear(&p.followups)
		for f in p.followup_jids do delete(f)
		clear(&p.followup_jids)
		p.phase = .Sent
		p.sent_at = time.tick_now()
	} else {
		si_set_failed(c, p)
	}
}

// Registers the send and puts its thread in the store. `defer_send` waits for send_instant_ready
// (new worktree); otherwise the prompt goes out now.
send_instant_begin :: proc(c: ^Daemon_Client, group: int, model_id, prompt, cwd: string, attachments: []string, effort: Effort_Level, defer_send: bool, remote: Remote_Chat_Target = {}, tid_override: string = "", note_perm: Perm_Mode = .Unset) -> string {
	p := Provisional_Send{
		remote       = {strings.clone(remote.host), strings.clone(remote.remote_cwd), strings.clone(remote.origin)},
		id           = thread_id_is_client_proposed(tid_override) ? strings.clone(tid_override) : send_instant_new_id(),
		group        = group,
		model_id     = strings.clone(model_id),
		prompt       = strings.clone(prompt),
		cwd          = strings.clone(cwd),
		effort       = effort,
		phase        = .Creating,
		created_unix = diri_now_unix(),
	}
	if note_perm != .Unset {
		p.from_note = true
		p.perm = note_perm
		if model_spec_by_id(model_id).provider == .Codex do p.speed = strings.clone(SPEED_UNSET)
	} else {
		p.perm = g_perm_ui.draft
		p.code_mode = g_code_mode_draft
		p.claude_modes = g_claude_modes_draft
		p.codex_persistent = g_codex_persistent_draft
		if model_spec_by_id(model_id).provider == .Codex do p.speed = strings.clone(chat_speed(nil))
		g_claude_modes_draft = {} // for that chat only
	}
	chat_effort_put(&p.efforts, model_spec_by_id(model_id).id, effort)
	for a in attachments do append(&p.attachments, strings.clone(a))
	// On disk at Enter, before the session shows or the daemon hears of it (thread_journal.odin).
	p.jid = journal_new_jid()
	if !journal_gui_record_send(c, p.jid, p.id, group, model_id, prompt, cwd, attachments, remote, p.from_note, p.perm) && p.from_note {
		p.not_sent = true
		p.phase = .Failed
	}
	append(&c.provisional, p)
	pp := &c.provisional[len(c.provisional) - 1]
	inject_at(&c.state.threads, 0, si_make_thread(pp))
	c.has_state = true
	c.dirty_version += 1
	c.roster_version += 1
	usage_turn_start(pp.id) // analytics_usage.odin
	analytics_record_chat(model_id) // here, not at the send: that one already has an id (analytics.odin)
	if pp.not_sent do usage_turn_not_sent(pp.id)
	else if !defer_send do si_dispatch(c, pp)
	return pp.id
}

// Starts on the worktree of a send whose first one failed. Tests put their own here.
g_si_make_worktree := proc(p: ^Provisional_Send) {
	dispatch_async_worktree_chat(&g_app, p.group, p.model_id, p.prompt, p.cwd, p.wt_base, p.id)
}

// The worktree for a deferred send couldn't be made: nothing was sent, and the session says why.
send_instant_worktree_failed :: proc(c: ^Daemon_Client, id, base, why: string) {
	p := send_instant_find(c, id)
	if p == nil || p.phase != .Creating do return
	delete(p.wt_base)
	delete(p.wt_why)
	p.wt_failed, p.wt_base, p.wt_why = true, strings.clone(base), strings.clone(why)
	si_set_failed(c, p)
}

// The worktree for a deferred send exists.
send_instant_ready :: proc(c: ^Daemon_Client, id, cwd: string) {
	p := send_instant_find(c, id)
	if p == nil || p.phase != .Creating do return
	if len(cwd) > 0 {
		delete(p.cwd)
		p.cwd = strings.clone(cwd)
		if ti := store_find_thread(&c.state, id); ti >= 0 {
			delete(c.state.threads[ti].cwd)
			c.state.threads[ti].cwd = strings.clone(cwd)
		}
	}
	si_dispatch(c, p)
}

// A follow-up typed before the first prompt went out is held and sent right after it (same order).
send_instant_hold_followup :: proc(c: ^Daemon_Client, tid, prompt: string) -> bool {
	p := send_instant_find(c, tid)
	if p == nil || (p.phase != .Creating && p.phase != .Failed) do return false
	if p.from_note do return true // never replay an unconfirmed first turn
	append(&p.followups, strings.clone(prompt))
	fjid := journal_new_jid()
	journal_gui_record_send(c, fjid, tid, p.group, p.model_id, prompt, p.cwd, nil, p.remote)
	append(&p.followup_jids, fjid)
	retry := p.phase == .Failed // typing again on a session that didn't start: send both prompts
	if retry {
		p.phase = .Creating
		usage_turn_start(tid)
	}
	if ti := store_find_thread(&c.state, tid); ti >= 0 {
		store_thread_destroy(&c.state.threads[ti])
		c.state.threads[ti] = si_make_thread(p)
	}
	if retry do si_dispatch(c, p)
	c.dirty_version += 1
	c.roster_version += 1
	return true
}

// While the worktree or daemon is still starting, no process has this message. Forget
// the provisional send so even a late worktree callback cannot dispatch it.
undo_send_before_dispatch :: proc(app: ^App_State, th: ^Store_Thread, u: ^Undo_Send) -> bool {
	c := &app.client
	p := send_instant_find(c, th.id)
	if p == nil || p.phase != .Creating || p.from_note do return false
	if n := len(p.followup_jids); n > 0 {
		if p.followup_jids[n-1] != u.jid do return false
		delete(pop(&p.followups))
		delete(pop(&p.followup_jids))
		store_thread_destroy(th)
		th^ = si_make_thread(p)
	} else {
		if !u.first || p.jid != u.jid do return false
		ti := store_find_thread(&c.state, u.tid)
		send_instant_forget(c, u.tid)
		store_thread_destroy(th)
		ordered_remove(&c.state.threads, ti)
	}
	journal_gui_take_back(c, u.tid, u.jid)
	c.dirty_version += 1
	c.roster_version += 1
	c.undo_pending, c.last_send = u, nil
	u.answered, u.accepted = true, true
	undo_send_tick(app)
	sync_app_from_daemon(app)
	return true
}

// The session was closed: stop laying it over the roster.
send_instant_forget :: proc(c: ^Daemon_Client, id: string) {
	for i in 0 ..< len(c.provisional) {
		if c.provisional[i].id != id do continue
		si_destroy(&c.provisional[i])
		ordered_remove(&c.provisional, i)
		return
	}
}

// Once per frame (free when nothing is in flight): unconfirmed sends fail visibly instead of hanging.
send_instant_tick :: proc(c: ^Daemon_Client) {
	for &p in c.provisional {
		if p.phase == .Creating && p.waits_daemon {
			if daemon_client_connected(c) {
				si_dispatch(c, &p)
			} else if time.duration_milliseconds(time.tick_since(p.sent_at)) > SEND_INSTANT_DAEMON_WAIT_MS {
				p.waits_daemon = false
				si_set_failed(c, &p)
			}
			continue
		}
		if p.phase != .Sent do continue
		if !daemon_client_connected(c) || time.duration_milliseconds(time.tick_since(p.sent_at)) > SEND_INSTANT_TIMEOUT_MS {
			si_set_failed(c, &p)
		}
	}
}

// Start of sync_app_from_daemon: resolved sends are dropped; a minted id takes over the selection.
send_instant_before_sync :: proc(app: ^App_State) {
	c := &app.client
	i := 0
	for i < len(c.provisional) {
		p := &c.provisional[i]
		if p.phase != .Resolved {
			i += 1
			continue
		}
		if len(p.real_id) > 0 do thread_draft_rename(app, td_key_make(p.id), td_key_make(p.real_id)) // thread_drafts.odin
		if len(p.real_id) > 0 && app_active_thread_id(app) == p.id do app_set_active_thread_id(app, p.real_id)
		si_destroy(p)
		ordered_remove(&c.provisional, i)
	}
}

// ── GUI entry (submit_prompt) ───────────────────────────────────────────────

// Creates the session and shows it now: the row where the draft was, the prompt, the thinking state.
send_instant_start :: proc(app: ^App_State, group: int, model_id, prompt, cwd: string, attachments: []string, effort: Effort_Level, open_in_split, defer_send: bool, remote: Remote_Chat_Target = {}, tid_override: string = "") -> string {
	anc_id := ""
	if open_in_split && app.prev_active_agent >= 0 && app.prev_active_agent < app.agent_count {
		anc_id = strings.clone(agent_id(&app.agents[app.prev_active_agent]), context.temp_allocator)
	}
	pending_newest_clear(app)
	app.pending_split_anc_len = 0
	tid := tid_override
	if k := space_draft_index(app.new_chat_group); k >= 0 && group == -1 && cwd == space_chat_path(space_chat_id(k)) && len(remote.host) == 0 {
		tid = fmt.tprintf("%s-s%s", send_instant_new_id(context.temp_allocator), space_chat_id(k))
	}
	id := send_instant_begin(&app.client, group, model_id, prompt, cwd, attachments, effort, defer_send, remote, tid)
	sync_app_from_daemon(app)
	app.daemon_sync_ver = app.client.roster_version
	app.daemon_stream_ver = app.client.dirty_version
	idx := find_agent_idx_by_id(app, id)
	if idx < 0 do return id
	space_chat_promote(app, idx)
	anc := len(anc_id) > 0 ? find_agent_idx_by_id(app, anc_id) : -1
	if split_draft_claim(app, idx) {
	} else if !split_put(app, idx, anc, .Right) {
		_ = app_set_active(app, idx)
	}
	expand_project_if_valid(app, group)
	return id
}

// ── Retry (chat_error_card.odin) ─────────────────────────────────────────────

// Sends a session that didn't start again, with whatever was typed on it since.
send_instant_retry :: proc(c: ^Daemon_Client, p: ^Provisional_Send) {
	if p.from_note do return
	if ti := store_find_thread(&c.state, p.id); ti >= 0 {
		store_thread_destroy(&c.state.threads[ti])
		ordered_remove(&c.state.threads, ti)
	}
	p.phase = .Creating
	p.error_dismissed = false
	usage_turn_start(p.id)
	inject_at(&c.state.threads, 0, si_make_thread(p))
	si_dispatch(c, p)
	c.dirty_version += 1
	c.roster_version += 1
}

// ── Tests ───────────────────────────────────────────────────────────────────

@(private = "file")
si_state_line :: proc(threads_json: string) -> string {
	return fmt.tprintf(`{{"ev":"state","state":{{"version":1,"prefs":{{}},"groups":[{{"name":"a","path":"/tmp/a"}}],"threads":[%s]}}}}`, threads_json)
}

@(private = "file")
si_thread_json :: proc(id, prompt: string, updated: i64, running := true) -> string {
	return fmt.tprintf(`{{"id":"%s","group_idx":0,"title":"x","model_id":"claude-haiku-4-5","running":%v,"updated_at":%d,"messages":[{{"from_user":true,"text":"%s","steps":[]}}]}}`, id, running, updated, prompt)
}

@(private = "file")
si_count :: proc(c: ^Daemon_Client, id: string) -> int {
	n := 0
	for &th in c.state.threads do if th.id == id do n += 1
	return n
}

@(test)
test_send_instant_id_form :: proc(t: ^testing.T) {
	id := send_instant_new_id()
	defer delete(id)
	testing.expect(t, thread_id_is_client_proposed(id), id)
	testing.expect(t, !thread_id_is_client_proposed("t-1796725353-2"), "daemon ids are not client-proposed")
	testing.expect(t, !thread_id_is_client_proposed("t-1-c/../x"))
	testing.expect(t, !thread_id_is_client_proposed(""))
}

@(test)
test_send_instant_same_id_reconcile :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	_ = daemon_client_apply_line(&c, si_state_line(si_thread_json("t-old", "older", 100, false)))

	id := strings.clone(send_instant_begin(&c, 0, "claude-haiku-4-5", "hello", "/tmp/a", nil, .Default, true))
	defer delete(id)
	testing.expect_value(t, c.state.threads[0].id, id)
	testing.expect(t, c.state.threads[0].running)
	testing.expect_value(t, c.state.threads[0].messages[0].text, "hello")

	// Out of order: an unrelated echo arrives before the daemon has the thread. It must stay, once, on top.
	_ = daemon_client_apply_line(&c, si_state_line(si_thread_json("t-old", "older", 101, false)))
	testing.expect_value(t, si_count(&c, id), 1)
	testing.expect_value(t, c.state.threads[0].id, id)

	// The real thread lands under the same id: no duplicate, provisional resolved.
	_ = daemon_client_apply_line(&c, si_state_line(fmt.tprintf("%s,%s", si_thread_json(id, "hello", 200), si_thread_json("t-old", "older", 101, false))))
	testing.expect_value(t, si_count(&c, id), 1)
	testing.expect_value(t, len(c.state.threads), 2)
	testing.expect(t, send_instant_find(&c, id).phase == .Resolved)
}

@(test)
test_send_instant_minted_id_reconcile :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	_ = daemon_client_apply_line(&c, si_state_line(si_thread_json("t-old", "hello", 1, false)))
	id := strings.clone(send_instant_begin(&c, 0, "claude-haiku-4-5", "hello", "", nil, .Default, true))
	defer delete(id)
	send_instant_find(&c, id).phase = .Sent // an older daemon that mints its own ids
	now := diri_now_unix()
	_ = daemon_client_apply_line(&c, si_state_line(fmt.tprintf("%s,%s", si_thread_json("t-999-7", "hello", now), si_thread_json("t-old", "hello", 1, false))))
	p := send_instant_find(&c, id)
	testing.expect(t, p.phase == .Resolved)
	testing.expect_value(t, p.real_id, "t-999-7") // not t-old: same prompt, but older than the send
	testing.expect_value(t, si_count(&c, id), 0)
}

@(test)
test_send_instant_failure_and_retry :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	// Not connected: the write cannot happen, so the session fails visibly instead of vanishing.
	id := strings.clone(send_instant_begin(&c, 0, "claude-haiku-4-5", "hello", "", nil, .Default, false))
	defer delete(id)
	p := send_instant_find(&c, id)
	testing.expect(t, p.phase == .Failed)
	ti := store_find_thread(&c.state, id)
	testing.expect(t, ti >= 0)
	testing.expect(t, !c.state.threads[ti].running)
	testing.expect(t, len(c.state.threads[ti].last_error) > 0)
	testing.expect_value(t, c.state.threads[ti].messages[0].text, "hello")
	// Later snapshots keep showing it (with its error) until it is retried or closed.
	_ = daemon_client_apply_line(&c, si_state_line(si_thread_json("t-old", "older", 1, false)))
	ti = store_find_thread(&c.state, id)
	testing.expect(t, ti >= 0 && len(c.state.threads[ti].last_error) > 0)
	// Typing again on it retries with both prompts (still offline here, so it fails again, visibly).
	testing.expect(t, send_instant_hold_followup(&c, id, "again"))
	testing.expect(t, send_instant_find(&c, id).phase == .Failed)
	ti = store_find_thread(&c.state, id)
	testing.expect_value(t, len(c.state.threads[ti].messages), 2)
	testing.expect_value(t, c.state.threads[ti].messages[1].text, "again")
	send_instant_forget(&c, id)
	_ = daemon_client_apply_line(&c, si_state_line(si_thread_json("t-old", "older", 1, false)))
	testing.expect_value(t, store_find_thread(&c.state, id), -1)
}

// No worktree: nothing goes out, not to the project folder either. Retry and typing again both make
// the worktree from the same branch first, and then everything typed goes there.
@(test)
test_send_instant_worktree_failed :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator() // app-wide maps outlive this test
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	@(static) asked: int
	@(static) base_ok: bool
	asked, base_ok = 0, false
	was := g_si_make_worktree
	defer g_si_make_worktree = was
	g_si_make_worktree = proc(p: ^Provisional_Send) {
		asked += 1
		base_ok = p.wt_base == "release" && p.cwd == "/tmp/a"
	}
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	peer := ac_connect(&c)
	if !testing.expect(t, peer >= 0, "socketpair") do return
	defer ac_disconnect(&c, peer)
	at :: proc(c: ^Daemon_Client, id: string) -> ^Store_Thread {return &c.state.threads[store_find_thread(&c.state, id)]}

	id := strings.clone(send_instant_begin(&c, 0, "claude-haiku-4-5", "hello", "/tmp/a", nil, .Default, true), context.temp_allocator)
	send_instant_worktree_failed(&c, id, "release", "ambiguous object name: 'release'")
	testing.expect(t, send_instant_find(&c, id).phase == .Failed && !at(&c, id).running)
	testing.expect(t, strings.contains(at(&c, id).last_error, "ambiguous object name: 'release'"), at(&c, id).last_error)
	testing.expect(t, !strings.contains(ac_drain(peer), "hello"), "nothing was sent")

	send_instant_retry(&c, send_instant_find(&c, id))
	testing.expect(t, asked == 1 && base_ok)
	testing.expect(t, send_instant_find(&c, id).phase == .Creating && at(&c, id).running)
	testing.expect_value(t, at(&c, id).last_error, "")
	send_instant_worktree_failed(&c, id, "release", "")
	testing.expect(t, send_instant_hold_followup(&c, id, "and this"))
	testing.expect_value(t, asked, 2)
	testing.expect(t, !strings.contains(ac_drain(peer), "hello"), "still nothing")

	send_instant_ready(&c, id, "/tmp/wt")
	sent := ac_drain(peer)
	testing.expect(t, send_instant_find(&c, id).phase == .Sent)
	testing.expect(t, strings.contains(sent, "hello") && strings.contains(sent, "and this") && strings.contains(sent, "/tmp/wt") && !strings.contains(sent, `"/tmp/a"`), sent)
}

// A session started before the daemon is up shows its own prompt and goes out once it answers.
@(test)
test_send_instant_waits_for_a_daemon_still_starting :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	c.expected = true
	defer daemon_client_destroy(&c)
	_ = daemon_client_apply_line(&c, si_state_line(si_thread_json("t-old", "older", 1, false)))
	id := strings.clone(send_instant_begin(&c, 0, "claude-haiku-4-5", "hello", "", nil, .Default, false))
	defer delete(id)
	send_instant_tick(&c)
	testing.expect(t, send_instant_find(&c, id).phase == .Creating, "held, not failed")
	ti := store_find_thread(&c.state, id)
	testing.expect(t, ti >= 0 && c.state.threads[ti].messages[0].text == "hello")
	testing.expect(t, send_instant_hold_followup(&c, id, "and this"))

	fds: [2]posix.FD
	testing.expect(t, posix.pipe(&fds) == .OK)
	defer posix.close(fds[0])
	c.fd = i32(fds[1])
	send_instant_tick(&c)
	testing.expect(t, send_instant_find(&c, id).phase == .Sent)
	buf: [8192]u8
	n := posix.read(fds[0], raw_data(buf[:]), len(buf))
	got := string(buf[:max(n, 0)])
	testing.expect(t, strings.contains(got, id) && strings.contains(got, "hello") && strings.contains(got, "and this"), got)
	send_instant_tick(&c)
	testing.expect(t, send_instant_find(&c, id).phase == .Sent, "sent once")
}

// 2.0.11: Enter before the daemon was up made a row with no id, which drew another session's chat and
// lost the prompt.
@(test)
test_submit_before_the_daemon_is_up_shows_its_own_prompt :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.notes_hydrated = true
	app.active_agent, app.prev_active_agent = -1, -1
	app.split_vis.resizing_div = -1
	daemon_client_init(&app.client, "", "", "")
	defer daemon_client_destroy(&app.client)
	app.client.expected = true
	_ = daemon_client_apply_line(&app.client, `{"ev":"state","state":{"version":1,"prefs":{"onboarding_completed":true},"groups":[{"name":"A","path":""}],"threads":[{"id":"t-old","group_idx":0,"title":"old","updated_at":9,"messages":[{"from_user":true,"text":"another chat"}]}]}}`)
	sync_app_from_daemon(app)
	_ = app_set_active(app, -1)

	submit_prompt(app, "testing")
	live := app_active_store_thread(app)
	testing.expect(t, live != nil && live.id != "t-old" && len(live.messages) > 0 && live.messages[0].text == "testing", "the new session shows its own prompt")
	testing.expect_value(t, len(app.client.provisional), 1)

	// An existing chat can't take it yet: the words stay in the box.
	select_agent(app, find_agent_idx_by_id(app, "t-old"))
	_ = field_append_text(&app.composer_field, "keep me")
	submit_prompt(app, field_str(&app.composer_field))
	testing.expect_value(t, field_str(&app.composer_field), "keep me")
}

@(test)
test_daemon_slow_to_start_is_looked_for_again :: proc(t: ^testing.T) {
	// The first look failed and nothing was ever connected: still due.
	testing.expect(t, daemon_reconnect_due(true, false, false, 10_000, 0))
	testing.expect(t, !daemon_reconnect_due(true, false, false, 10_000, 9_000), "every 2 s")
	testing.expect(t, !daemon_reconnect_due(true, false, true, 10_000, 0), "one look at a time")
	testing.expect(t, !daemon_reconnect_due(true, true, false, 10_000, 0))
	testing.expect(t, !daemon_reconnect_due(false, false, false, 10_000, 0), "headless renders never do")
	// One that was just started gets time to come up before another is.
	testing.expect(t, !daemon_spawn_due(30_000, 20_000))
	testing.expect(t, daemon_spawn_due(40_000, 20_000))
	testing.expect(t, daemon_spawn_due(30_000, 0))
}

@(test)
test_send_instant_followup_held_until_sent :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	id := strings.clone(send_instant_begin(&c, 0, "m", "first", "", nil, .Default, true))
	defer delete(id)
	testing.expect(t, send_instant_hold_followup(&c, id, "second"))
	ti := store_find_thread(&c.state, id)
	testing.expect_value(t, len(c.state.threads[ti].messages), 3) // first, reply placeholder, second
	testing.expect(t, !send_instant_hold_followup(&c, "t-other", "x"))
}

@(test)
test_send_instant_enter_never_shows_previous :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.notes_hydrated = true
	app.active_agent = -1
	app.prev_active_agent = -1
	app.split_vis.resizing_div = -1
	defer daemon_client_destroy(&app.client)
	daemon_client_init(&app.client, "", "", "")
	fds: [2]posix.FD
	testing.expect(t, posix.pipe(&fds) == .OK)
	defer posix.close(fds[0])
	app.client.fd = i32(fds[1]) // the daemon end of the socket: writes succeed, nothing answers yet
	prefs := `"prefs":{"onboarding_completed":true}`
	groups := `"groups":[{"name":"A","path":"/a"},{"name":"B","path":"/b"}]`
	echo := proc(prefs, groups, threads: string) -> string {
		return fmt.tprintf(`{{"ev":"state","state":{{"version":1,%s,%s,"threads":[%s]}}}}`, prefs, groups, threads)
	}
	old := fmt.tprintf("%s,%s", si_thread_json("t0", "older", 100, false), `{"id":"t1","group_idx":1,"title":"s1","updated_at":99,"messages":[]}`)
	_ = daemon_client_apply_line(&app.client, echo(prefs, groups, old))
	sync_app_from_daemon(app)
	select_agent(app, find_agent_idx_by_id(app, "t0"))
	prev := "t0"

	start_new_chat_home(app, 0)
	_ = field_append_text(&app.composer_field, "write the release notes", true)
	submit_prompt(app, field_str(&app.composer_field))

	shown :: proc(app: ^App_State) -> string {
		if app.active_agent < 0 || app.active_agent >= app.agent_count do return ""
		return agent_id(&app.agents[app.active_agent])
	}
	// Same frame as Enter: the new session, top of project A, user bubble, thinking; draft gone.
	id := strings.clone(shown(app), context.temp_allocator)
	testing.expect(t, thread_id_is_client_proposed(id), id)
	testing.expect_value(t, app_active_thread_id(app), id)
	testing.expect_value(t, agent_id(&app.agents[0]), id)
	testing.expect(t, row_working(&app.agents[0]))
	live := app_active_store_thread(app)
	testing.expect(t, live != nil && live.messages[0].text == "write the release notes")
	home_draft_frame_sync(app)
	testing.expect_value(t, home_draft_count(app), 0)

	// Another session's echo lands first (the old bug selected "the newest thread" = t0 here).
	_ = daemon_client_apply_line(&app.client, echo(prefs, groups, old))
	sync_app_from_daemon(app)
	testing.expect(t, shown(app) != prev)
	testing.expect_value(t, shown(app), id)

	// The daemon's thread arrives under the same id: one row, still selected, provisional dropped.
	with_new := fmt.tprintf("%s,%s", si_thread_json(id, "write the release notes", diri_now_unix()), old)
	_ = daemon_client_apply_line(&app.client, echo(prefs, groups, with_new))
	sync_app_from_daemon(app)
	testing.expect_value(t, shown(app), id)
	testing.expect_value(t, len(app.client.provisional), 0)
	n := 0
	for ai in 0 ..< app.agent_count do if agent_id(&app.agents[ai]) == id do n += 1
	testing.expect_value(t, n, 1)
	testing.expect_value(t, home_draft_count(app), 0)
}
