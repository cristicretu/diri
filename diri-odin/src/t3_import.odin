package diri

// Moving from T3 Code (t3_code.odin reads it): its chats become Diri chats.
//
//   open in T3 Code           a chat in the sidebar, in its project and its worktree
//   settled, archived, old    closed, as if it had been closed here: ⌘Y finds and reopens it
//
// Brought over on a first run (welcome_import.odin) and by Settings › General, then looked at again
// each time the app opens, for whoever still uses both. The app says where T3 Code is; the daemon
// reads it, a few chats per turn of its loop, so no agent's output waits for this.
//
// Until the person writes in a chat here, it follows T3 Code: what is added there shows here too.
// Their first message makes it Diri's (`from_at` = -1), and T3 Code's later turns stay in T3 Code.
//
// One session may be run by one agent at a time: two would write the same transcript. So while T3
// Code is in a turn on a chat, a message sent here waits (live_choose), the chat says why
// (t3_notice), and it goes when that turn ends (t3_tick).
//
// t3_chats.txt beside state.json remembers every chat that was brought over, so one that was closed
// here stays closed:
//
//   dir <folder>          where T3 Code is
//   g <folder>            a project this added
//   s|h|u <chat> <time>   in the sidebar | closed | written in here, with T3 Code's time for it

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

T3_LEDGER       :: "t3_chats.txt"
T3_MAX_OPEN     :: 100                // chats put in the sidebar; more are found with ⌘Y
T3_OPEN_DAYS    :: 14                 // T3 Code settles quiet chats by itself, on screen only
T3_WATCH_MS     :: 3_000
T3_WATCH_NONE_MS :: 30_000            // no chat here follows T3 Code
T3_STEP         :: 12 * time.Millisecond

T3_Mark :: struct {
	kind: u8, // 's', 'h' or 'u'
	at:   i64,
}

T3_Ledger :: struct {
	dir:    string,
	marks:  map[string]T3_Mark,
	groups: [dynamic]string,
}

T3_Job :: struct {
	arena:    virtual.Arena,
	db:       T3_Db,
	home:     string,
	rows:     [dynamic]T3_Row,
	sessions: T3_Sessions,
	known:    map[string]bool, // sessions Diri already has a chat for, closed ones too
	at:       int,
	open:     int, // T3 Code chats in the sidebar
	changed:  bool,
}

// In the Daemon.
T3_Daemon :: struct {
	job:     ^T3_Job,
	ledger:  T3_Ledger,
	loaded:  bool,
	next_ms: i64,
	stamp:   u64,
	open:    bool, // T3 Code was open at `stamp`
}

t3_tid :: proc(id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("t3-%016x", hash.fnv64a(transmute([]u8)id), allocator = allocator)
}

// ── What was brought over ────────────────────────────────────────────────────

t3_ledger_destroy :: proc(l: ^T3_Ledger) {
	delete(l.dir)
	for k in l.marks do delete(k)
	delete(l.marks)
	for g in l.groups do delete(g)
	delete(l.groups)
	l^ = {}
}

t3_ledger_read :: proc(path: string) -> (l: T3_Ledger) {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if len(line) < 3 do continue
		switch {
		case strings.has_prefix(line, "dir "):
			delete(l.dir)
			l.dir = strings.clone(line[4:])
		case strings.has_prefix(line, "g "):
			append(&l.groups, strings.clone(line[2:]))
		case line[1] == ' ' && (line[0] == 's' || line[0] == 'h' || line[0] == 'u'):
			sp := strings.last_index_byte(line, ' ')
			if sp <= 2 do continue
			at, _ := strconv.parse_i64(line[sp + 1:])
			t3_mark(&l, line[2:sp], line[0], at)
		}
	}
	return
}

t3_mark :: proc(l: ^T3_Ledger, tid: string, kind: u8, at: i64) {
	if tid in l.marks do l.marks[tid] = {kind, at}
	else do l.marks[strings.clone(tid)] = {kind, at}
}

@(private = "file")
t3_ledger_path :: proc(d: ^Daemon) -> string {
	i := strings.last_index_byte(d.state_path, '/')
	return i > 0 ? fmt.tprintf("%s/%s", d.state_path[:i], T3_LEDGER) : ""
}

@(private = "file")
t3_ledger :: proc(d: ^Daemon) -> ^T3_Ledger {
	if !d.t3.loaded {
		d.t3.loaded = true
		if p := t3_ledger_path(d); len(p) > 0 do d.t3.ledger = t3_ledger_read(p)
	}
	return &d.t3.ledger
}

@(private = "file")
t3_ledger_save :: proc(d: ^Daemon) {
	path := t3_ledger_path(d)
	if len(path) == 0 do return
	l := &d.t3.ledger
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "dir %s\n", l.dir)
	for g in l.groups do fmt.sbprintf(&sb, "g %s\n", g)
	for tid, m in l.marks do fmt.sbprintf(&sb, "%c %s %d\n", rune(m.kind), tid, m.at)
	_ = wn_write_atomic(path, strings.to_string(sb))
}

// ── {"op":"t3_import","on":true,"dir":"/Users/x/.t3","home":"/Users/x"} ──────

t3_daemon_op :: proc(d: ^Daemon, obj: json.Object) {
	if !json_obj_bool(obj, "on", false) {
		t3_import_off(d)
		return
	}
	t3_import_begin(d, json_obj_str(obj, "dir", ""), json_obj_str(obj, "home", ""))
}

t3_import_begin :: proc(d: ^Daemon, dir, home: string) -> bool {
	if d.t3.job != nil || !path_abs(dir) || !path_abs(home) do return false
	l := t3_ledger(d)
	scratch := ""
	if i := strings.last_index_byte(d.state_path, '/'); i > 0 do scratch = d.state_path[:i]
	db, ok := t3_open(dir, scratch)
	if !ok do return false
	if l.dir != dir {
		delete(l.dir)
		l.dir = strings.clone(dir)
	}
	job := new(T3_Job)
	_ = virtual.arena_init_growing(&job.arena)
	al := virtual.arena_allocator(&job.arena)
	job.db = db
	job.home = strings.clone(home, al)
	job.rows = t3_rows(&job.db, allocator = al)
	job.sessions = t3_sessions_read(home, al)
	job.known = make(map[string]bool, 256, al)
	for &th in d.state.threads {
		for s in ([]string{th.claude_sid, th.codex_sid, th.gemini_sid, th.grok_sid, th.acp_sid}) do if len(s) > 0 do job.known[strings.clone(s, al)] = true
		if len(th.from_id) > 0 && th.from_at >= 0 do job.open += 1
	}
	if d.journal.ready {
		jr: Journal_Replay
		journal_load(&jr, d.journal.dir, true)
		for jt in jr.threads do for s in jt.sids do if len(s) > 0 && !jt.dropped do job.known[strings.clone(s, al)] = true
		journal_replay_destroy(&jr)
	}
	d.t3.job = job
	return true
}

@(private = "file")
t3_job_end :: proc(d: ^Daemon) {
	job := d.t3.job
	if job == nil do return
	d.t3.job = nil
	t3_close(&job.db)
	changed := job.changed
	virtual.arena_destroy(&job.arena)
	free(job)
	journal_daemon_sync(d) // thread_journal.odin
	t3_ledger_save(d)
	d.t3.next_ms, d.t3.stamp = 0, 0
	if changed do daemon_save_state(d)
	daemon_broadcast_state(d)
}

@(private = "file")
t3_job_step :: proc(d: ^Daemon) {
	job := d.t3.job
	t0 := time.tick_now()
	for job.at < len(job.rows) {
		t3_bring(d, job, &job.rows[job.at])
		job.at += 1
		if time.tick_since(t0) > T3_STEP do return
	}
	t3_job_end(d)
}

// Before the chat importer stopped using search previews, a multi-byte
// character at the 16 KiB boundary could leave up to three bytes unused.
// Repair only a still-following, otherwise identical copy. A matching time
// alone isn't evidence that it is safe to overwrite the person's changes.
@(private = "file")
t3_repair_preview :: proc(db: ^T3_Db, th: ^Store_Thread, r: ^T3_Row) -> bool {
	if t3_stays(th) || th.elsewhere || th.from_id != r.id || th.from_at != r.updated do return false
	old_limit :: 16 * 1024
	possible := false
	for &m in th.messages do possible ||= len(m.text) >= old_limit - 3 && len(m.text) <= old_limit
	if !possible || t3_chat_busy(db, r.id) do return false

	legacy := make([dynamic]string, context.temp_allocator)
	msgs := t3_messages(db, r.id, context.temp_allocator, &legacy)
	// An omitted message or a different number of rows makes repair unsafe.
	if len(msgs) != len(th.messages) || len(legacy) != len(msgs) do return false
	changed := false
	for &m, i in th.messages {
		if m.from_user != msgs[i].from_user do return false
		if m.text == msgs[i].text do continue
		source := legacy[len(legacy) - 1 - i] // read newest first
		if m.text != clip_utf8(source, old_limit) do return false
		changed ||= len(source) > old_limit
	}
	if !changed do return false
	for &m, i in th.messages {
		if m.text == msgs[i].text do continue
		delete(m.text)
		m.text = strings.clone(msgs[i].text)
	}
	return true
}

@(private = "file")
t3_bring :: proc(d: ^Daemon, job: ^T3_Job, r: ^T3_Row) {
	l := &d.t3.ledger
	tid := t3_tid(r.id)
	if ti := store_find_thread(&d.state, tid); ti >= 0 {
		if t3_repair_preview(&job.db, &d.state.threads[ti], r) do job.changed = true
		return // t3_tick follows new turns
	}
	mark, had := l.marks[tid]
	fresh := r.pinned || diri_now_unix() - r.updated < T3_OPEN_DAYS * 24 * 60 * 60
	open := r.open && fresh && job.open < T3_MAX_OPEN && len(r.project) > 0
	if had {
		// Closed here, or a closed one nothing happened to: it stays as it is.
		if mark.kind != 'h' || !open || r.updated <= mark.at do return
	} else if len(r.sid) > 0 && r.sid in job.known {
		return // the same conversation, opened from ⌘Y or in a terminal before
	}
	msgs := t3_messages(&job.db, r.id, context.temp_allocator)
	typed := false
	for m in msgs do typed ||= m.from_user
	if !typed do return

	cwd, sid := t3_place(r, &job.sessions, job.home)
	th := t3_thread(&d.state, l, r, tid, cwd, sid, msgs[:])
	job.changed = true
	if open {
		if had do journal_daemon_closed(d, tid, false)
		append(&d.state.threads, th) // never first: the first one is what the person just made
		job.open += 1
		t3_mark(l, tid, 's', r.updated)
		return
	}
	journal_daemon_close_record(d, &th, false, r.updated, imported = true)
	store_thread_destroy(&th)
	t3_mark(l, tid, 'h', r.updated)
}

@(private = "file")
t3_thread :: proc(st: ^Store_State, l: ^T3_Ledger, r: ^T3_Row, tid, cwd, sid: string, msgs: []Imported_Msg) -> Store_Thread {
	n := len(st.groups)
	gidx := resume_group_for(st, r.project, r.project_name) // search_palette.odin
	if len(st.groups) > n do append(&l.groups, strings.clone(st.groups[gidx].path))
	provider := len(r.provider) > 0 ? r.provider : "claude"
	prov := resume_provider(provider)
	model := resume_model_for(st, provider, prov, r.model)
	th := Store_Thread{
		id         = strings.clone(tid),
		kind       = .Chat,
		group_idx  = gidx,
		title      = strings.clone(len(r.title) > 0 ? r.title : clean_provisional_title(msgs[0].text)),
		cwd        = strings.clone(cwd),
		model_id   = strings.clone(model),
		updated_at = r.updated,
		pinned     = r.pinned,
		perm_mode  = r.asks ? .Ask : .Unset, // never more than it was allowed there
		from_id    = strings.clone(r.id),
		from_at    = r.updated,
	}
	t3_set_session(&th, prov, sid)
	t3_set_messages(&th, msgs)
	return th
}

@(private = "file")
t3_set_session :: proc(th: ^Store_Thread, prov: Agent_Provider, sid: string) {
	delete(th.claude_sid)
	delete(th.codex_sid)
	th.claude_sid, th.codex_sid = "", ""
	codex_revert_clear(th)
	codex_fork_forget(th)
	th.last_provider = nil
	if len(sid) == 0 do return
	th.last_provider = prov
	#partial switch prov {
	case .Claude: th.claude_sid = strings.clone(sid)
	case .Codex:  th.codex_sid = strings.clone(sid)
	}
}

@(private = "file")
t3_set_messages :: proc(th: ^Store_Thread, msgs: []Imported_Msg) {
	for &m in th.messages do store_message_destroy(&m)
	clear(&th.messages)
	for m in msgs {
		sm := Store_Message{from_user = m.from_user, text = strings.clone(m.text)}
		if !m.from_user do sm.model_id = strings.clone(th.model_id)
		append(&th.messages, sm)
	}
}

@(private = "file")
t3_stays :: proc(th: ^Store_Thread) -> bool {
	return len(th.from_id) == 0 || th.from_at < 0 || th.running || len(th.queued) > 0
}

// Taken back: what was brought over leaves again, but not a chat that was written in here.
t3_import_off :: proc(d: ^Daemon) {
	t3_job_end(d)
	l := t3_ledger(d)
	for i := 0; i < len(d.state.threads); {
		th := &d.state.threads[i]
		if t3_stays(th) {
			i += 1
			continue
		}
		store_thread_destroy(th)
		ordered_remove(&d.state.threads, i)
	}
	used := make([dynamic]string, context.temp_allocator)
	for tid, m in l.marks {
		if m.kind == 'u' do append(&used, strings.clone(tid, context.temp_allocator))
		else if store_find_thread(&d.state, tid) < 0 do journal_daemon_forget(d, tid) // thread_journal.odin
	}
	t3_ledger_destroy(l)
	for tid in used do t3_mark(l, tid, 'u', 0)
	journal_daemon_sync(d)
	t3_ledger_save(d)
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

// ── Following T3 Code ────────────────────────────────────────────────────────

// daemon_launch_thread_turn: from now on it goes on here.
t3_turn_starts :: proc(d: ^Daemon, th: ^Store_Thread) {
	if len(th.from_id) == 0 || th.from_at < 0 do return
	th.from_at = -1
	t3_mark(t3_ledger(d), th.id, 'u', 0)
	t3_ledger_save(d)
}

// live_choose: is T3 Code's agent on this chat right now? Asked each time something would start one here.
t3_has_it :: proc(d: ^Daemon, th: ^Store_Thread) -> bool {
	if len(th.from_id) == 0 do return false
	was := th.elsewhere
	th.elsewhere = false
	l := t3_ledger(d)
	if len(l.dir) > 0 && t3_is_open(l.dir) {
		if db, ok := t3_open(l.dir, ""); ok {
			th.elsewhere = t3_chat_busy(&db, th.from_id)
			t3_close(&db)
		}
	}
	// t3_tick sees the turn end, and brings over what it said, before anything goes.
	if was && !th.elsewhere && th.from_at >= 0 {
		th.elsewhere = true
		d.t3.next_ms, d.t3.stamp = 0, 0
	} else if th.elsewhere && !was {
		d.t3.stamp = 0
		d.t3.next_ms = min(d.t3.next_ms, live_now_ms() + T3_WATCH_MS)
	}
	return th.elsewhere
}

// The daemon's loop.
t3_tick :: proc(d: ^Daemon) {
	if d.t3.job != nil {
		t3_job_step(d)
		return
	}
	now := live_now_ms()
	if now < d.t3.next_ms do return
	d.t3.next_ms = now + T3_WATCH_MS
	follows := false
	for &th in d.state.threads do if len(th.from_id) > 0 && (th.from_at >= 0 || th.elsewhere) {
		follows = true
		break
	}
	if !follows {
		d.t3.next_ms = now + T3_WATCH_NONE_MS
		return
	}
	dir := t3_ledger(d).dir
	open := len(dir) > 0 && t3_is_open(dir)
	stamp := t3_stamp(dir)
	if stamp != 0 && stamp == d.t3.stamp && open == d.t3.open do return
	d.t3.stamp, d.t3.open = stamp, open

	db, ok := t3_open(dir, "")
	defer if ok do t3_close(&db)
	changed := false
	freed := make([dynamic]string, context.temp_allocator)
	sessions: T3_Sessions
	for &th in d.state.threads {
		if len(th.from_id) == 0 || (th.from_at < 0 && !th.elsewhere) || th.running do continue
		busy := ok && open && t3_chat_busy(&db, th.from_id)
		if busy != th.elsewhere {
			th.elsewhere = busy
			changed = true
			if !busy do append(&freed, strings.clone(th.id, context.temp_allocator))
		}
		if ji := daemon_find_job(d, th.id); busy && ji >= 0 && d.jobs[ji].live.warm && d.jobs[ji].live.idle && !live_may_lose(&th, &d.jobs[ji]) {
			_ = daemon_supersede_active_job(d, th.id) // kept ready here (live_turns.odin): it won't know this turn
		}
		if busy || !ok || th.from_at < 0 do continue
		if t3_updated(&db, th.from_id) <= th.from_at do continue
		rows := t3_rows(&db, th.from_id, context.temp_allocator)
		if len(rows) == 0 do continue
		if sessions.claude == nil do sessions = t3_sessions_read(diri_home(), context.temp_allocator)
		if !t3_follow(&db, &th, &rows[0], &sessions) do continue
		t3_mark(&d.t3.ledger, th.id, 's', th.from_at)
		changed = true
	}
	if !changed do return
	daemon_save_state(d)
	daemon_broadcast_state(d)
	for tid in freed do _ = daemon_maybe_drain_next_queued(d, tid)
}

@(private = "file")
diri_home :: proc() -> string {
	return strings.trim_right(os.get_env("HOME", context.temp_allocator), "/\\")
}

@(private = "file")
t3_follow :: proc(db: ^T3_Db, th: ^Store_Thread, r: ^T3_Row, sessions: ^T3_Sessions) -> bool {
	msgs := t3_messages(db, r.id, context.temp_allocator)
	// Keep the last good revision until we have the transcript. A repaired
	// projection need not advance the thread's updated_at timestamp.
	if len(msgs) == 0 do return false
	th.from_at = r.updated
	th.updated_at = r.updated
	if !th.named && len(r.title) > 0 && r.title != th.title {
		delete(th.title)
		th.title = strings.clone(r.title)
	}
	cwd, sid := t3_place(r, sessions, diri_home())
	if cwd != th.cwd {
		delete(th.cwd)
		th.cwd = strings.clone(cwd)
	}
	t3_set_session(th, resume_provider(len(r.provider) > 0 ? r.provider : "claude"), sid)
	t3_set_messages(th, msgs[:])
	return true
}

// ── The app ──────────────────────────────────────────────────────────────────

T3_App :: struct {
	looked: bool,
	here:   bool, // there are T3 Code chats on this machine
	on:     bool, // they are brought over
	ask:    bool, // tell the daemon once it is connected
}

g_t3: T3_App

@(private = "file")
t3_on_path :: proc() -> string {
	return fmt.tprintf("%s/t3_import_on", diri_data_dir(context.temp_allocator))
}

t3_app_look :: proc() {
	if g_t3.looked do return
	g_t3.looked = true
	path, _ := t3_db_path(t3_dir(diri_home()))
	g_t3.here = len(path) > 0
	g_t3.on = os.exists(t3_on_path())
}

// Settings › General shows the switch only where it can do something.
t3_setting_shown :: proc() -> bool {
	t3_app_look()
	return g_t3.here || g_t3.on
}

// At launch, and when the switch or the first line turns it on.
t3_app_launch :: proc() {
	t3_app_look()
	if g_t3.on do g_t3.ask = true
}

t3_app_set :: proc(app: ^App_State, on: bool) {
	t3_app_look()
	if on == g_t3.on do return
	g_t3.on = on
	wl_marker_set(t3_on_path(), on)
	if on {
		g_t3.ask = true
		return
	}
	g_t3.ask = false
	added := t3_ledger_read(fmt.tprintf("%s/%s", diri_data_dir(context.temp_allocator), T3_LEDGER))
	defer t3_ledger_destroy(&added)
	_ = daemon_client_write_line(&app.client, `{"op":"t3_import","on":false}`)
	// The projects it made go too, unless something else is in them by now.
	next: for g := app.group_count - 1; g >= 0; g -= 1 {
		mine := false
		for p in added.groups do mine ||= path_same(p, strings.trim_right(sidebar_group_path(&app.groups[g]), "/"))
		if !mine do continue
		for i in 0 ..< app.agent_count {
			if app.agents[i].group != g do continue
			ti := store_find_thread(&app.client.state, agent_id(&app.agents[i]))
			if ti < 0 || t3_stays(&app.client.state.threads[ti]) do continue next
		}
		remove_project_group(app, g)
	}
}

// Every frame, one bool.
t3_app_tick :: proc(app: ^App_State) {
	if !g_t3.ask || !app.prefs_synced_once || !daemon_client_connected(&app.client) do return
	g_t3.ask = false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"t3_import","on":true,"dir":`)
	json_write_str(&sb, t3_dir(diri_home()))
	strings.write_string(&sb, `,"home":`)
	json_write_str(&sb, diri_home())
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
}

T3_SETTING := [Locale][2]string{
	.EN = {"Chats from T3 Code", "New ones come over each time Diri opens"},
	.ES = {"Chats de T3 Code", "Los nuevos se traen cada vez que se abre Diri"},
	.ZH = {"T3 Code 的对话", "每次打开 Diri 时导入新的对话"},
	.JA = {"T3 Code のチャット", "Diri を開くたびに新しいチャットを取り込みます"},
	.KO = {"T3 Code 채팅", "Diri를 열 때마다 새 채팅을 가져옵니다"},
}

// Over the composer (gemini_banner.odin), while T3 Code's agent is in a turn on this chat.
t3_notice :: proc(th: ^Store_Thread, comp: Rect, below: f32, loc: Locale) -> (b: Gemini_Banner) {
	words := [Locale][2]string{
		.EN = {"Working in T3 Code.", " Your message goes when it finishes."},
		.ES = {"Trabajando en T3 Code.", " Tu mensaje se enviará cuando termine."},
		.ZH = {"正在 T3 Code 中运行。", "结束后会发送你的消息。"},
		.JA = {"T3 Code で作業中です。", "完了後にメッセージが送信されます。"},
		.KO = {"T3 Code에서 작업 중입니다.", " 완료되면 메시지가 전송됩니다."},
	}
	b.title = words[loc][0]
	b.pad = CHAT_NOTICE_H + CHAT_NOTICE_GAP
	b.card = chat_notice_card_r(comp, comp.y - below)
	room := max(0, b.card.w - FAM_INSET * 2)
	pt := chat_notice_pt(.Default)
	b.title_w = min(measure_text(b.title, pt, .Regular), room)
	if len(th.queued) > 0 {
		b.detail = words[loc][1]
		if dw := measure_text(b.detail, pt, .Regular); b.title_w + dw <= room do b.detail_w = dw
	}
	return
}
