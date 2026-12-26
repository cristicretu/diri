package diri

// How a terminal tab ends. A tab never shows a raw exit code or a dead screen.
//
//   Local agent tab (claude, codex... as the tab's own process) ends:
//     the tab drops into a login shell in the same cwd, the agent's output stays above
//     (term_fallback_to_shell, the Diri 1.0 rule). Unchanged here.
//   Local login shell exits (`exit`, ^D):
//     clean exit after at least TERM_END_QUICK_S: the tab closes, like Terminal and Ghostty.
//     exit within TERM_END_QUICK_S, or with a non-zero code: the tab stays with one plain line and
//     Restart (Return) / Close. The code shows only in the line's tooltip and the row's hover card.
//   Remote session (holders return to a login shell when the agent exits, FLAG_RETURN_SHELL, so an
//   end is always the session's shell or holder):
//     clean exit after TERM_END_QUICK_S: the tab closes, as locally.
//     gone on the host, exited early or with an error, never started: "This session ended on
//     <host>" with Start again (same agent, same cwd, same host) / Close; scrollback stays.
//     host unreachable: "<host> is offline · Reconnecting…" over the pane while the link retries
//     with backoff (remote_conn.odin). Nothing is written into the terminal stream.
//   Sidebar: ended rows are dimmed; the hover card says why ("Ended on forge", "Exited with code 2").
//
// Launch reconcile (remote_launch_reconcile), once per host after its first successful list:
//   a record loaded from disk whose session the host no longer runs is removed if nobody ever
//   typed into it (`touched`, persisted), else kept in the ended state above. Live ones are
//   untouched; records created during this run are never removed by it.
//
// Cost: term_end_tick is a few compares per terminal per frame; drawing happens only for ended or
// offline panes; the remote drain takes a lock only on the frame after a session ended.

import "core:fmt"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:time"
import rp "../rproto"

TERM_END_QUICK_S :: 1.0     // exits sooner than this after start are kept (the shell never came up)
TERM_END_REAP_WAIT_S :: 2.0 // how long to wait for a closed PTY's process to report its code
TERM_END_BAND_H :: f32(48)
TERM_END_OFFLINE_H :: f32(30)

Term_End_Kind :: enum u8 {
	None,
	Quick,         // local shell closed right after it started
	Error,         // local shell exited with a non-zero code
	Remote_Ended,  // remote session gone, or its shell ended early / with an error
	Remote_Failed, // remote session never started
	No_Worktree,   // its worktree couldn't be made, so nothing started
}

Term_End_Req :: enum u8 {
	None,
	Restart,
	Close,
}

Remote_End_Cause :: enum u8 {
	Exited, // the session's process exited (code)
	Gone,   // the host has no such session (holder gone, host restarted)
	Failed, // the spawn was refused
}

Term_End_Action :: enum u8 {
	Fallback_Shell, // agent tab: login shell in the same tab
	Close_Tab,
	Keep,           // ended state with Restart / Start again
}

Term_End_State :: struct {
	spawn_s:     f64, // monotonic seconds when the current process started / attached
	exit_s:      f64, // when its exit was first seen (0 = not yet)
	kind:        Term_End_Kind,
	code:        i32,
	req:         Term_End_Req,
	blank:       bool, // nothing on screen: the message sits centred instead of in a bottom band
	btn:         [2]Rect, // primary action, Close (last draw)
	host_buf:    [64]u8,
	host_len:    int,
	detail_buf:  [160]u8,
	detail_len:  int,
	user_input:  bool, // someone typed, pasted or dropped into it
	input_noted: bool,
	wt_base_buf: [120]u8, // No_Worktree: what Restart makes the worktree from
	wt_base_len: int,
	wt_sandbox:  bool,
}

// ── The rule (pure) ──────────────────────────────────────────────────────────

term_end_decide :: proc(launch: Tui_Agent_Kind, remote: bool, cause: Remote_End_Cause, code: i32, lived_s: f64) -> (Term_End_Action, Term_End_Kind) {
	if remote {
		switch cause {
		case .Failed:
			return .Keep, .Remote_Failed
		case .Gone:
			return .Keep, .Remote_Ended
		case .Exited:
			if code == 0 && lived_s >= TERM_END_QUICK_S do return .Close_Tab, .None
			return .Keep, .Remote_Ended
		}
	}
	if launch != .Shell && launch != .Generic do return .Fallback_Shell, .None
	if lived_s < TERM_END_QUICK_S do return .Keep, .Quick
	if code != 0 do return .Keep, .Error
	return .Close_Tab, .None
}

Remote_Launch_Verdict :: enum u8 {
	Live,   // the host still runs it
	Remove, // gone and never typed into
	Ended,  // gone, but someone used it: keep it, dimmed, with Start again
}

remote_launch_verdict :: proc(rec: Remote_Record, listed: []Remote_Listed) -> (v: Remote_Launch_Verdict, code: i32) {
	code = -1
	for l in listed {
		if l.sid != rec.sid do continue
		if l.alive do return .Live, 0
		code = l.code
	}
	return rec.touched ? .Ended : .Remove, code
}

// ── Copy ─────────────────────────────────────────────────────────────────────

Term_End_Str :: enum {
	Quick,        // pane line
	Error,
	Remote_Ended, // %s host
	Remote_Failed,
	Offline,      // %s host
	Restart,
	Start_Again,
	Close,
	Exit_Code,    // %d (tooltip, hover card)
	Card_Quick,
	Card_Ended,      // %s host
	Card_Ended_Code, // %s host, %d
	Card_Failed,     // %s host
	No_Worktree,     // pane line and card
	Try_Again,
}

@(rodata)
TERM_END_STRINGS := [Locale][Term_End_Str]string{
	.EN = {
		.Quick = "The shell closed as soon as it opened",
		.Error = "The shell exited with an error",
		.Remote_Ended = "This session ended on %s",
		.Remote_Failed = "Couldn't start on %s",
		.Offline = "%s is offline · Reconnecting…",
		.Restart = "Restart",
		.Start_Again = "Start again",
		.Close = "Close",
		.Exit_Code = "Exited with code %d",
		.Card_Quick = "Closed as soon as it opened",
		.Card_Ended = "Ended on %s",
		.Card_Ended_Code = "Ended on %s, exit code %d",
		.Card_Failed = "Couldn't start on %s",
		.No_Worktree = "Couldn't make the worktree",
		.Try_Again = "Try again",
	},
	.ES = {
		.Quick = "El shell se cerró nada más abrirse",
		.Error = "El shell terminó con un error",
		.Remote_Ended = "Esta sesión terminó en %s",
		.Remote_Failed = "No se pudo iniciar en %s",
		.Offline = "%s sin conexión · Reconectando…",
		.Restart = "Reiniciar",
		.Start_Again = "Empezar de nuevo",
		.Close = "Cerrar",
		.Exit_Code = "Terminó con el código %d",
		.Card_Quick = "Se cerró nada más abrirse",
		.Card_Ended = "Terminó en %s",
		.Card_Ended_Code = "Terminó en %s, código %d",
		.Card_Failed = "No se pudo iniciar en %s",
		.No_Worktree = "No se pudo crear el worktree",
		.Try_Again = "Reintentar",
	},
	.ZH = {
		.Quick = "Shell 刚打开就关闭了",
		.Error = "Shell 因错误退出",
		.Remote_Ended = "此会话已在 %s 上结束",
		.Remote_Failed = "无法在 %s 上启动",
		.Offline = "%s 离线 · 正在重新连接…",
		.Restart = "重新启动",
		.Start_Again = "重新开始",
		.Close = "关闭",
		.Exit_Code = "退出码 %d",
		.Card_Quick = "刚打开就关闭了",
		.Card_Ended = "已在 %s 上结束",
		.Card_Ended_Code = "已在 %s 上结束，退出码 %d",
		.Card_Failed = "无法在 %s 上启动",
		.No_Worktree = "无法创建 worktree",
		.Try_Again = "重试",
	},
	.JA = {
		.Quick = "シェルが開いた直後に終了しました",
		.Error = "シェルがエラーで終了しました",
		.Remote_Ended = "このセッションは %s 上で終了しました",
		.Remote_Failed = "%s で起動できませんでした",
		.Offline = "%s はオフラインです · 再接続中…",
		.Restart = "再起動",
		.Start_Again = "もう一度開始",
		.Close = "閉じる",
		.Exit_Code = "終了コード %d で終了",
		.Card_Quick = "開いた直後に終了",
		.Card_Ended = "%s 上で終了",
		.Card_Ended_Code = "%s 上で終了（終了コード %d）",
		.Card_Failed = "%s で起動できませんでした",
		.No_Worktree = "ワークツリーを作成できませんでした",
		.Try_Again = "再試行",
	},
	.KO = {
		.Quick = "셸이 열리자마자 닫혔습니다",
		.Error = "셸이 오류와 함께 종료되었습니다",
		.Remote_Ended = "이 세션이 %s에서 종료되었습니다",
		.Remote_Failed = "%s에서 시작할 수 없습니다",
		.Offline = "%s 오프라인 · 다시 연결 중…",
		.Restart = "다시 시작",
		.Start_Again = "다시 시작",
		.Close = "닫기",
		.Exit_Code = "종료 코드 %d로 종료됨",
		.Card_Quick = "열리자마자 닫힘",
		.Card_Ended = "%s에서 종료됨",
		.Card_Ended_Code = "%s에서 종료됨 (종료 코드 %d)",
		.Card_Failed = "%s에서 시작할 수 없음",
		.No_Worktree = "워크트리를 만들 수 없습니다",
		.Try_Again = "다시 시도",
	},
}

tetr :: proc(loc: Locale, id: Term_End_Str) -> string {
	return TERM_END_STRINGS[loc][id]
}

// ── State helpers ────────────────────────────────────────────────────────────

term_end_now :: proc() -> f64 {
	return f64(time.tick_now()._nsec) / 1e9
}

term_end_mark_spawn :: proc(ts: ^Term_Session) {
	if ts == nil do return
	ts.end.spawn_s = term_end_now()
	ts.end.exit_s = 0
}

term_end_host :: proc(ts: ^Term_Session) -> string {
	return string(ts.end.host_buf[:ts.end.host_len])
}

term_end_detail :: proc(ts: ^Term_Session) -> string {
	return string(ts.end.detail_buf[:ts.end.detail_len])
}

// Nothing on screen or in scrollback.
term_end_screen_blank :: proc(ts: ^Term_Session) -> bool {
	if len(ts.sb_lines) > 0 do return false
	for c in ts.primary.cells do if c.ch > ' ' do return false
	return true
}

term_end_set :: proc(ts: ^Term_Session, kind: Term_End_Kind, code: i32, detail := "") {
	if ts == nil do return
	ts.end.kind = kind
	ts.end.code = code
	ts.end.detail_len = copy(ts.end.detail_buf[:], detail)
	ts.end.blank = term_end_screen_blank(ts)
	ts.use_alt = false // a full-screen program that died leaves its last frame; show the shell's screen
	ts.scroll_offset = 0
	ts.dirty = true
	diri_os_request_render()
}

// remote_ensure_terminal hook: the pane knows its host; an ended record shows its state at once.
term_end_attach_remote :: proc(ts: ^Term_Session, rec: ^Remote_Record) {
	ts.end.host_len = copy(ts.end.host_buf[:], rec.host)
	term_end_mark_spawn(ts)
	if rec.end_kind != .None {
		term_end_set(ts, rec.end_kind, rec.end_code)
	}
}

// Sidebar: dim rows whose session is over.
term_end_row_ended :: proc(app: ^App_State, idx: int) -> bool {
	if idx < 0 || idx >= app.agent_count do return false
	a := &app.agents[idx]
	if row_kind(a) != .Terminal do return false
	if remote_agent_is(a) {
		ri := remote_record_index(remote_agent_sid(a))
		return ri >= 0 && g_remote.records[ri].end_kind != .None
	}
	ts := app_term_for_agent(app, idx)
	return ts != nil && ts.end.kind != .None
}

// Hover card line for an ended row ("" when live).
term_end_card_line :: proc(app: ^App_State, idx: int) -> string {
	if idx < 0 || idx >= app.agent_count do return ""
	a := &app.agents[idx]
	if row_kind(a) != .Terminal do return ""
	loc := app.locale
	if remote_agent_is(a) {
		ri := remote_record_index(remote_agent_sid(a))
		if ri < 0 do return ""
		r := &g_remote.records[ri]
		return term_end_card_text(loc, r.end_kind, r.end_code, r.host)
	}
	ts := app_term_for_agent(app, idx)
	if ts == nil do return ""
	return term_end_card_text(loc, ts.end.kind, ts.end.code, "")
}

term_end_card_text :: proc(loc: Locale, kind: Term_End_Kind, code: i32, host: string) -> string {
	switch kind {
	case .None:
		return ""
	case .Quick:
		return tetr(loc, .Card_Quick)
	case .Error:
		return fmt.tprintf(tetr(loc, .Exit_Code), code)
	case .Remote_Ended:
		if code > 0 do return fmt.tprintf(tetr(loc, .Card_Ended_Code), host, code)
		return fmt.tprintf(tetr(loc, .Card_Ended), host)
	case .Remote_Failed:
		return fmt.tprintf(tetr(loc, .Card_Failed), host)
	case .No_Worktree:
		return tetr(loc, .No_Worktree)
	}
	return ""
}

// The pane's one line.
term_end_reason :: proc(loc: Locale, kind: Term_End_Kind, host: string) -> string {
	switch kind {
	case .None:
		return ""
	case .Quick:
		return tetr(loc, .Quick)
	case .Error:
		return tetr(loc, .Error)
	case .Remote_Ended:
		return fmt.tprintf(tetr(loc, .Remote_Ended), host)
	case .Remote_Failed:
		return fmt.tprintf(tetr(loc, .Remote_Failed), host)
	case .No_Worktree:
		return tetr(loc, .No_Worktree)
	}
	return ""
}

// What the reason line's tooltip adds: the exit code when non-zero, or the host's refusal.
term_end_tooltip :: proc(loc: Locale, ts: ^Term_Session) -> string {
	#partial switch ts.end.kind {
	case .Error, .Remote_Ended:
		if ts.end.code > 0 do return fmt.tprintf(tetr(loc, .Exit_Code), ts.end.code)
	case .Remote_Failed, .No_Worktree:
		return term_end_detail(ts)
	}
	return ""
}

// ── Input ────────────────────────────────────────────────────────────────────

term_end_handle_key :: proc(ts: ^Term_Session, ev: Event) -> bool {
	if ts == nil || ts.end.kind == .None do return false
	if ev.key == .Enter && (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) == 0 {
		ts.end.req = .Restart
		diri_os_request_render()
	}
	return true // nothing else goes to a process that is gone
}

term_end_handle_click :: proc(ts: ^Term_Session, x, y: f32) -> bool {
	if ts == nil || ts.end.kind == .None do return false
	if rect_contains(ts.end.btn[0], x, y) {
		ts.end.req = .Restart
	} else if rect_contains(ts.end.btn[1], x, y) {
		ts.end.req = .Close
	} else {
		return false
	}
	diri_os_request_render()
	return true
}

// ── Frame tick (after poll_all_terminals) ────────────────────────────────────

term_end_tick :: proc(app: ^App_State) {
	remote_end_drain(app)
	for ai := 0; ai < app.agent_count; ai += 1 {
		a := &app.agents[ai]
		if row_kind(a) != .Terminal do continue
		ts := app_term_for_agent(app, ai)
		if ts == nil do continue
		if ts.remote && ts.end.user_input && !ts.end.input_noted {
			ts.end.input_noted = true
			remote_mark_touched(a)
		}
		if ts.end.req != .None {
			req := ts.end.req
			ts.end.req = .None
			switch req {
			case .None:
			case .Restart:
				if ts.remote {
					_ = term_end_remote_restart(app, ai, ts)
				} else if ts.end.kind == .No_Worktree {
					term_end_worktree_retry(app, ai, ts)
				} else {
					term_end_local_restart(ts)
				}
			case .Close:
				term_end_close_row(app, ai)
				return // rows shifted; the rest is looked at next frame
			}
			continue
		}
		if !ts.exited || ts.end.kind != .None || g_term_end_hold do continue
		if ts.remote {
			// The host reports every ending before the pane reads EOF; this only covers a link that
			// closed without one.
			if move_owns_sid(remote_agent_sid(a)) do continue // machine_move.odin: the move ended it
			term_end_set(ts, .Remote_Ended, -1)
			if ri := remote_record_index(remote_agent_sid(a)); ri >= 0 do g_remote.records[ri].end_kind = .Remote_Ended
			sbg_mark_dirty(app, false)
			continue
		}
		// Output still unparsed (a `cat` of a big file outruns the parser): read what the PTY
		// holds and parse it all first; the poll asks for the next frame while bytes are pending.
		if ts.master_fd >= 0 {
			_ = diri_os_fd_watch_pump(ts.master_fd)
			if diri_os_fd_pending(ts.master_fd) > 0 {
				diri_os_request_render()
				continue
			}
		}
		now := term_end_now()
		if ts.end.exit_s == 0 do ts.end.exit_s = now
		if ts.pid > 0 {
			code: i32
			switch diri_proc_wait_nonblock(ts.pid, &code) {
			case 1:
				ts.exit_code = code
				ts.pid = -1
			case 0:
				if now - ts.end.exit_s < TERM_END_REAP_WAIT_S {
					diri_os_request_render() // the PTY closed first; its process reports in a moment
					continue
				}
			case:
				ts.pid = -1
			}
		}
		act, kind := term_end_decide(ts.launch_agent, false, .Exited, ts.exit_code, ts.end.exit_s - ts.end.spawn_s)
		switch act {
		case .Fallback_Shell:
		// term_session_poll already did it; only a failed fallback lands here next frame as a shell
		case .Close_Tab:
			term_end_close_row(app, ai)
			return
		case .Keep:
			term_end_set(ts, kind, ts.exit_code)
			sbg_mark_dirty(app, false)
		}
	}
}

// Closes a row whose process is over, without an undo entry (like a shell's `exit` in Terminal).
g_term_end_hold: bool // benches keep an ended pane to read its final screen

term_end_close_row :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	a := &app.agents[idx]
	if row_kind(a) == .Terminal do row_release(app, a)
	one: [1]Sbsel_Id
	sbsel_id_set(&one[0], agent_id(a))
	sbc_keep_drafts(app, one[:])
	next := sbc_next(app, one[:])
	close_session_at(app, idx, false) // remote rows: remote_on_close ends it on the host and drops the record
	sbc_land(app, &next) // sidebar_close.odin
	sbg_mark_dirty(app, false)
}

term_end_local_restart :: proc(ts: ^Term_Session) {
	if ts.dterm {
		dterm_client_restart(ts) // dterm_client.odin: the daemon starts the shell
		return
	}
	if !term_fallback_to_shell(ts) {
		ts.exited = true
		term_end_set(ts, .Quick, 0)
	}
}

// ── No worktree ─────────────────────────────────────────────────────────────

// A tab opened in a new worktree that couldn't be made: a pane with no process, which says so.
term_end_worktree_failed :: proc(app: ^App_State, id, base, why: string, sandbox: bool) {
	idx := find_agent_idx_by_id(app, id)
	if idx < 0 do return // closed meanwhile
	a := &app.agents[idx]
	td := row_terminal(a)
	if td == nil || !td.wt_pending do return
	for &slot, i in app.terms {
		if slot != nil do continue
		cols, rows, _ := app_initial_term_size(app)
		ts := term_session_create(cols, rows, app.dark_mode)
		ts.launch_agent = .Shell // no agent ended here: nothing falls back to a shell
		ts.exited = true
		ts.end.wt_base_len = copy(ts.end.wt_base_buf[:], base)
		ts.end.wt_sandbox = sandbox
		slot = ts
		td.slot = i
		term_end_set(ts, .No_Worktree, 0, why[:utf8_prefix_len(why, len(ts.end.detail_buf))])
		break
	}
	td.wt_pending = td.slot == nil // no free slot: still not started, rather than in the project folder
	a.turn = .Idle
	sbg_mark_dirty(app, false)
}

@(private = "file")
term_end_worktree_retry :: proc(app: ^App_State, idx: int, ts: ^Term_Session) {
	base := strings.clone(string(ts.end.wt_base_buf[:ts.end.wt_base_len]), context.temp_allocator)
	sandbox := ts.end.wt_sandbox
	a := &app.agents[idx]
	row_release(app, a)
	td := row_terminal(a)
	td.wt_pending = true
	a.turn = .Working
	g_term_end_make_worktree(app, agent_id(a), row_cwd(a), base, td.agent, sandbox)
	sbg_mark_dirty(app, false)
}

// Tests put their own here.
g_term_end_make_worktree := proc(app: ^App_State, id, folder, base: string, agent: Tui_Agent_Kind, sandbox: bool) {
	dispatch_async_worktree_term(app, id, folder, base, agent, sandbox)
}

// ── Remote ───────────────────────────────────────────────────────────────────

// Session endings the host links reported (sess_end in remote_conn.odin).
remote_end_drain :: proc(app: ^App_State) {
	for cn, hi in g_remote.conns {
		if cn == nil do continue
		sync.mutex_lock(&cn.mu)
		if len(cn.exits) == 0 {
			sync.mutex_unlock(&cn.mu)
			continue
		}
		ends := cn.exits
		cn.exits = {}
		sync.mutex_unlock(&cn.mu)
		host := g_remote.hosts[hi].name
		for e in ends {
			remote_end_apply(app, host, e)
			delete(e.sid)
			delete(e.msg)
		}
		delete(ends)
	}
}

remote_end_apply :: proc(app: ^App_State, host: string, e: Remote_Exit) {
	ri := remote_record_index(e.sid)
	if ri < 0 || move_owns_sid(e.sid) do return // machine_move.odin: the move ended it
	idx := find_agent_idx_by_id(app, strings.concatenate({REMOTE_ID_PREFIX, e.sid}, context.temp_allocator))
	ts := app_term_for_agent(app, idx)
	lived := ts != nil ? term_end_now() - ts.end.spawn_s : 0
	act, kind := term_end_decide(g_remote.records[ri].agent, true, e.cause, e.code, lived)
	if act == .Close_Tab && idx >= 0 {
		term_end_close_row(app, idx)
		return
	}
	r := &g_remote.records[ri]
	r.end_kind = kind
	r.end_code = e.code
	if ts != nil do term_end_set(ts, kind, e.code, e.cause == .Failed ? e.msg : "")
	sbg_mark_dirty(app, false)
}

remote_mark_touched :: proc(a: ^Agent_Thread) {
	ri := remote_record_index(remote_agent_sid(a))
	if ri < 0 || g_remote.records[ri].touched do return
	g_remote.records[ri].touched = true
	remote_save_sessions()
}

// Once per host, on its first list after launch (remote_reconcile).
remote_launch_reconcile :: proc(app: ^App_State, hi: int) {
	if hi < 0 || hi >= len(g_remote.conns) || g_remote.conns[hi] == nil do return
	host := g_remote.hosts[hi].name
	cn := g_remote.conns[hi]
	remove := make([dynamic]string, context.temp_allocator)
	ended := 0
	sync.mutex_lock(&cn.mu)
	for &r in g_remote.records {
		if !r.from_disk || r.host != host do continue
		r.from_disk = false
		if len(r.d1) > 0 do continue // diri1_remote.odin: not started yet, or started again when opened
		v, code := remote_launch_verdict(r, cn.listed[:])
		switch v {
		case .Live:
		case .Ended:
			r.end_kind = .Remote_Ended
			r.end_code = code
			ended += 1
		case .Remove:
			append(&remove, strings.clone(r.sid, context.temp_allocator))
		}
	}
	sync.mutex_unlock(&cn.mu)
	for sid in remove {
		idx := find_agent_idx_by_id(app, strings.concatenate({REMOTE_ID_PREFIX, sid}, context.temp_allocator))
		if idx >= 0 {
			term_end_close_row(app, idx)
		} else if ri := remote_record_index(sid); ri >= 0 {
			append(&g_remote.closed, strings.clone(sid))
			ordered_remove(&g_remote.records, ri)
			remote_save_sessions()
		}
	}
	if ended > 0 {
		for ai in 0 ..< app.agent_count {
			a := &app.agents[ai]
			if !remote_agent_is(a) do continue
			ts := app_term_for_agent(app, ai)
			ri := remote_record_index(remote_agent_sid(a))
			if ts != nil && ri >= 0 && g_remote.records[ri].end_kind != .None && ts.end.kind == .None {
				term_end_set(ts, g_remote.records[ri].end_kind, g_remote.records[ri].end_code)
			}
		}
	}
	if len(remove) > 0 || ended > 0 do sbg_mark_dirty(app, true)
}

// Start again: a new session on the same host with the same agent in the same folder, in the same
// tab, below the old output. The old one is ended on the host.
term_end_remote_restart :: proc(app: ^App_State, idx: int, ts: ^Term_Session) -> bool {
	a := &app.agents[idx]
	old_sid := strings.clone(remote_agent_sid(a), context.temp_allocator)
	ri := remote_record_index(old_sid)
	if ri < 0 do return false
	rec := &g_remote.records[ri]
	hi := remote_host_index(rec.host)
	if hi < 0 || g_remote.conns[hi] == nil do return false
	cn := g_remote.conns[hi]

	cwd := term_osc_cwd(ts)
	if len(cwd) == 0 && ts.tn.cwd_len > 0 do cwd = string(ts.tn.cwd_buf[:ts.tn.cwd_len])
	if len(cwd) == 0 do cwd = rec.cwd
	cwd = strings.clone(cwd, context.temp_allocator)

	remote_conn_push(cn, Remote_Cmd{kind = .Kill, sid = strings.clone(old_sid)})
	append(&g_remote.closed, strings.clone(old_sid))
	for l, i in g_remote.links do if l.sid == old_sid {
		unordered_remove(&g_remote.links, i)
		break
	}

	sid := remote_new_sid()
	argv := len(rec.d1) > 0 ? d1_remote_argv(rec.d1, rec.agent, rec.cwd) : remote_argv_for(rec.agent)
	frame := make([dynamic]u8)
	env := make([dynamic]string, 0, 4, context.temp_allocator)
	append(&env, "TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=Diri")
	remote_auth_prepare_tui(cn, rec.host, rec.agent, &env)
	rp.write_spawn(&frame, rp.Spawn_Req{
		sid = sid, agent = fmt.tprint(rec.agent), title = rec.title, argv = argv, cwd = cwd,
		env = env[:],
		cols = u16(ts.primary.cols), rows = u16(ts.primary.rows),
		flags = len(argv) > 0 ? rp.FLAG_RETURN_SHELL : 0,
		origin = len(cwd) == 0 ? remote_project_origin(rec.project) : "",
	})
	remote_conn_push(cn, Remote_Cmd{kind = .Spawn, sid = strings.clone(sid), frame = frame[:]})

	delete(rec.sid)
	rec.sid = sid
	rec.ts = diri_now_unix()
	rec.touched = true
	rec.from_disk = false
	rec.end_kind = .None
	rec.end_code = 0
	remote_save_sessions()

	old_id := strings.concatenate({REMOTE_ID_PREFIX, old_sid}, context.temp_allocator)
	new_id := strings.concatenate({REMOTE_ID_PREFIX, sid}, context.temp_allocator)
	a.id_len = copy(a.id_buf[:], new_id)
	if app_active_thread_id(app) == old_id do app_set_active_thread_id(app, new_id)

	if ts.master_fd >= 0 {
		diri_os_unwatch_extra_fd(ts.master_fd)
		diri_fd_close(ts.master_fd)
		ts.master_fd = -1
	}
	host_n := ts.end.host_len
	host_b := ts.end.host_buf
	term_reset_for_new_process(ts)
	ts.end.host_buf = host_b
	ts.end.host_len = host_n
	ts.end.input_noted = true
	if ts.primary.cur_x > 0 do term_feed(ts, transmute([]u8)string("\r\n"), 0)
	ts.exited = false
	ts.exit_code = 0
	term_end_mark_spawn(ts)
	ok := term_end_link_remote(ts, rec, cn)
	sbg_mark_dirty(app, false)
	return ok
}

// Points a remote pane at a fresh socketpair the host link multiplexes (as remote_ensure_terminal).
term_end_link_remote :: proc(ts: ^Term_Session, rec: ^Remote_Record, cn: ^Remote_Conn) -> bool {
	sv: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &sv) != .OK {
		ts.exited = true
		term_end_set(ts, .Remote_Failed, -1)
		return false
	}
	remote_fd_flags(sv[0], true)
	remote_fd_flags(sv[1], true)
	big: i32 = 1 << 20
	setsockopt(i32(sv[0]), 0xffff, 0x1002, &big, 4) // SOL_SOCKET, SO_RCVBUF
	setsockopt(i32(sv[1]), 0xffff, 0x1001, &big, 4) // SOL_SOCKET, SO_SNDBUF
	ts.master_fd = i32(sv[0])
	ts.pid = -1
	diri_os_watch_extra_fd(ts.master_fd)
	for l, i in g_remote.links do if l.app_fd == ts.master_fd {
		unordered_remove(&g_remote.links, i)
		break
	}
	append(&g_remote.links, Remote_Term_Link{app_fd = ts.master_fd, host = rec.host, sid = rec.sid})
	remote_conn_push(cn, Remote_Cmd{
		kind = .Attach, sid = strings.clone(rec.sid), mux_fd = sv[1],
		cols = u16(ts.primary.cols), rows = u16(ts.primary.rows),
	})
	remote_conn_kick(cn) // user action: connect now
	return true
}

// ── Drawing (draw_terminal_pane) ─────────────────────────────────────────────

// The grid's rect: an ended pane with output gives its bottom band to the message.
term_end_grid_rect :: proc(ts: ^Term_Session, vp: Rect) -> Rect {
	if ts == nil || ts.end.kind == .None || ts.end.blank do return vp
	return Rect{vp.x, vp.y, vp.w, max(30, vp.h - TERM_END_BAND_H)}
}

term_end_draw :: proc(dl: ^Draw_List, ts: ^Term_Session, vp: Rect, th: ^Theme) {
	ts.end.btn = {}
	loc := g_app.locale
	if ts.end.kind == .None {
		term_end_draw_offline(dl, ts, vp, th, loc)
		return
	}
	reason := term_end_reason(loc, ts.end.kind, term_end_host(ts))
	primary := tetr(loc, ts.end.kind == .No_Worktree ? .Try_Again : ts.remote ? .Start_Again : .Restart)
	close := tetr(loc, .Close)
	pt: f32 = 12.5
	bh: f32 = 28
	gap: f32 = 8
	w1 := measure_text(primary, pt, .Regular) + 28
	w2 := measure_text(close, pt, .Regular) + 24
	mx, my := g_tip.mx, g_tip.my
	r1, r2, text_r: Rect
	if ts.end.blank {
		cy := vp.y + vp.h * 0.5
		tw := measure_text(reason, pt, .Regular)
		text_r = Rect{vp.x + (vp.w - tw) * 0.5, cy - 30, tw, 20}
		draw_text_center(dl, reason, Rect{vp.x, text_r.y, vp.w, text_r.h}, pt, th.text_secondary, .Regular)
		bx := vp.x + (vp.w - (w1 + gap + w2)) * 0.5
		r1 = Rect{bx, cy + 2, w1, bh}
		r2 = Rect{bx + w1 + gap, cy + 2, w2, bh}
	} else {
		band := Rect{vp.x, vp.y + vp.h - TERM_END_BAND_H, vp.w, TERM_END_BAND_H} // below the grid: no fill needed
		draw_rect(dl, Rect{band.x, band.y, band.w, 1}, th.border)
		by := band.y + (band.h - bh) * 0.5
		r2 = Rect{band.x + band.w - 12 - w2, by, w2, bh}
		r1 = Rect{r2.x - gap - w1, by, w1, bh}
		tx := band.x + 16
		max_w := max(0, r1.x - 16 - tx)
		tw := min(max_w, measure_text(reason, pt, .Regular))
		text_r = Rect{tx, band.y, tw, band.h}
		draw_text_ellipsized(dl, reason, tx, band, max_w, pt, th.text_secondary, .Regular)
	}
	draw_ff_button(dl, r1, primary, .Outline, th, .Compact, rect_contains(r1, mx, my), false, false)
	draw_ff_button(dl, r2, close, .Ghost, th, .Compact, rect_contains(r2, mx, my), false, false)
	tip(r1, primary, "↩", ts.id)
	tip(text_r, term_end_tooltip(loc, ts), "", ts.id)
	ts.end.btn = {r1, r2}
}

// A live remote pane whose host is unreachable: one quiet line over the bottom of the pane while
// the link retries. The terminal is not resized (the host would get a resize per flap).
term_end_draw_offline :: proc(dl: ^Draw_List, ts: ^Term_Session, vp: Rect, th: ^Theme, loc: Locale) {
	if !ts.remote || ts.end.host_len == 0 || ts.exited do return
	host := term_end_host(ts)
	st := remote_host_state(host)
	if st != .Offline && st != .Reconnecting do return
	band := Rect{vp.x, vp.y + vp.h - TERM_END_OFFLINE_H, vp.w, TERM_END_OFFLINE_H}
	draw_rect(dl, band, surface_color(th, 1))
	draw_rect(dl, Rect{band.x, band.y, band.w, 1}, th.border)
	draw_text_ellipsized(dl, fmt.tprintf(tetr(loc, .Offline), host), band.x + 16, band, max(0, band.w - 32), 12.0, th.text_muted, .Regular)
}
