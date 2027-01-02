package diri

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

// ── Sidebar row hover card ───────────────────────────────────────────────────
// One card for every sidebar row: chats, terminals, notes, browsers, remote sessions, drafts and
// split pills (one section per pane). It answers "what is this and where is it at" without opening
// the row: the full title, what runs it, status in words, where it works, and the last reply line.
// Every field hides when its value is unknown. Fields: title, project, environment, branch,
// worktree, model, handed-off-from, terminal processes, last error, PRs.
//
// Timing (Emil Kowalski): the first card waits RC_DELAY on a still pointer; once one is open, moving
// to another row swaps it at once with no animation. A press or a sidebar scroll hides it until the
// pointer leaves the row. When a row control under the pointer offers its own tooltip (snooze,
// settle, close, host badge) the card steps aside for it.
//
// Cost: a rect test per row per frame. The card's text is gathered and wrapped only for the hovered
// row, into fixed buffers, when that row changes, its status changes, or once a second while open.

RC_DELAY :: TIP_DELAY
RC_W :: f32(272)
RC_GAP :: f32(10)
RC_PAD_X :: f32(12)
RC_PAD_Y :: f32(10)
RC_TITLE_PT :: f32(12.5)
RC_TITLE_LH :: f32(17)
RC_META_PT :: f32(11.5)
RC_META_LH :: f32(16)
RC_TITLE_MAX :: 3
RC_PREVIEW_MAX :: 2
RC_SECTIONS :: MAX_SPLIT_PANES

Rc_Kind :: enum u8 {
	Chat,
	Terminal,
	Browser,
	Note,
	Diff,
	Phone,
	Plugin,
	Draft,
	Split_Draft,
}

Rc_Field :: enum u8 {
	Title,
	Status,
	Kind,    // model / program / URL, then the last activity
	Place,   // project › branch, or the terminal's folder
	Host,
	Parent,
	PR,
	Context,
	Preview,
}

Rc_Tone :: enum u8 {
	None,
	Working,
	Waiting,
	Failed,
	Done,
	Quiet,
}

// Everything the card may say about one row, gathered from app state (strings borrow it).
Rc_Facts :: struct {
	kind:          Rc_Kind,
	title:         string,
	status:        Sbg_Slot_Kind,
	snoozed:       bool,
	snoozed_until: i64,
	run_started:   i64,
	failure:       string,
	model:         string, // display label, "" when unknown
	program:       string, // terminal: agent CLI or foreground program
	url:           string,
	last_active:   i64,
	project:       string,
	branch:        string,
	new_worktree:  bool,
	cwd:           string, // already home-relative
	host:          string, // one line: "On forge" / "forge is offline: …"
	parent:        string,
	pr_number:     int,
	pr_state:      Pr_State,
	prs:           [Pr_State]int, // several: how many of each; empty = only the one above
	ctx_used:      i64,
	ctx_window:    i64,
	preview:       string,
}

Rc_Line :: struct {
	buf: [320]u8,
	n:   int,
}

Rc_Section :: struct {
	lines:   [Rc_Field]Rc_Line,
	tone:    Rc_Tone,
	// Wrapped layout (rc_layout)
	title_l: [RC_TITLE_MAX]Wrapped_Line,
	title_n: int,
	title_c: bool, // clipped: last line ends in "…"
	prev_l:  [RC_PREVIEW_MAX]Wrapped_Line,
	prev_n:  int,
	prev_c:  bool,
	stat_l:  [2]Wrapped_Line,
	stat_n:  int,
	h:       f32,
}

rc_text :: proc(s: ^Rc_Section, f: Rc_Field) -> string {return string(s.lines[f].buf[:s.lines[f].n])}

@(private = "file")
rc_set :: proc(s: ^Rc_Section, f: Rc_Field, text: string) {
	l := &s.lines[f]
	t := strings.trim_space(text)
	l.n = copy(l.buf[:], t)
	// Never end mid-rune.
	for l.n > 0 && l.n < len(t) && (t[l.n] & 0xC0) == 0x80 do l.n -= 1
}

// ── Copy ─────────────────────────────────────────────────────────────────────

Rc_Str :: enum {
	Working,
	Working_For, // %s = "2m"
	Setting_Up,
	Approval,
	Input,
	Failed,
	Failed_With, // %s = reason
	Woke,
	Done,
	Snoozed,
	Snoozed_For, // %s = "2h"
	Not_Sent,
	Ago,         // %s = "5m"
	Just_Now,
	Started_By,  // %s = parent title
	PR,          // %d = number, %s = state
	PR_Open,
	PR_Draft,
	PR_Merged,
	PR_Closed,
	PRs,         // %d = how many, %s = the counts below
	PRs_Merged,
	PRs_Open,
	PRs_Closed,
	Terminal,
	Note,
	Changes,
	New_Worktree,
}

@(rodata)
RC_STRINGS := [Locale][Rc_Str]string {
	.EN = {
		.Working      = "Working",
		.Working_For  = "Working for %s",
		.Setting_Up   = "Setting up",
		.Approval     = "Needs your approval",
		.Input        = "Needs your input",
		.Failed       = "Failed",
		.Failed_With  = "Failed: %s",
		.Woke         = "Back from snooze",
		.Done         = "Finished, unread",
		.Snoozed      = "Snoozed",
		.Snoozed_For  = "Snoozed, wakes in %s",
		.Not_Sent     = "Not sent yet",
		.Ago          = "%s ago",
		.Just_Now     = "just now",
		.Started_By   = "Started by %s",
		.PR           = "PR #%d · %s",
		.PR_Open      = "Open",
		.PR_Draft     = "Draft",
		.PR_Merged    = "Merged",
		.PR_Closed    = "Closed",
		.PRs          = "%d PRs · %s",
		.PRs_Merged   = "%d merged",
		.PRs_Open     = "%d open",
		.PRs_Closed   = "%d closed",
		.Terminal     = "Terminal",
		.Note         = "Note",
		.Changes      = "Changes",
		.New_Worktree = "New worktree",
	},
	.ES = {
		.Working      = "Trabajando",
		.Working_For  = "Trabajando desde hace %s",
		.Setting_Up   = "Preparando",
		.Approval     = "Necesita tu aprobación",
		.Input        = "Necesita tu respuesta",
		.Failed       = "Falló",
		.Failed_With  = "Falló: %s",
		.Woke         = "Volvió de posponer",
		.Done         = "Terminado, sin leer",
		.Snoozed      = "Pospuesto",
		.Snoozed_For  = "Pospuesto, vuelve en %s",
		.Not_Sent     = "Sin enviar",
		.Ago          = "hace %s",
		.Just_Now     = "ahora",
		.Started_By   = "Iniciado por %s",
		.PR           = "PR #%d · %s",
		.PR_Open      = "Abierto",
		.PR_Draft     = "Borrador",
		.PR_Merged    = "Fusionado",
		.PR_Closed    = "Cerrado",
		.PRs          = "%d PR · %s",
		.PRs_Merged   = "%d fusionados",
		.PRs_Open     = "%d abiertos",
		.PRs_Closed   = "%d cerrados",
		.Terminal     = "Terminal",
		.Note         = "Nota",
		.Changes      = "Cambios",
		.New_Worktree = "Nuevo worktree",
	},
	.ZH = {
		.Working      = "工作中",
		.Working_For  = "已工作 %s",
		.Setting_Up   = "准备中",
		.Approval     = "需要你批准",
		.Input        = "需要你回复",
		.Failed       = "失败",
		.Failed_With  = "失败：%s",
		.Woke         = "已结束暂停",
		.Done         = "已完成，未读",
		.Snoozed      = "已暂停",
		.Snoozed_For  = "已暂停，%s 后恢复",
		.Not_Sent     = "尚未发送",
		.Ago          = "%s前",
		.Just_Now     = "刚刚",
		.Started_By   = "由 %s 启动",
		.PR           = "PR #%d · %s",
		.PR_Open      = "打开",
		.PR_Draft     = "草稿",
		.PR_Merged    = "已合并",
		.PR_Closed    = "已关闭",
		.PRs          = "%d 个 PR · %s",
		.PRs_Merged   = "%d 个已合并",
		.PRs_Open     = "%d 个打开",
		.PRs_Closed   = "%d 个已关闭",
		.Terminal     = "终端",
		.Note         = "笔记",
		.Changes      = "更改",
		.New_Worktree = "新工作树",
	},
	.JA = {
		.Working      = "作業中",
		.Working_For  = "%s 作業中",
		.Setting_Up   = "準備中",
		.Approval     = "承認が必要です",
		.Input        = "入力が必要です",
		.Failed       = "失敗",
		.Failed_With  = "失敗: %s",
		.Woke         = "スヌーズから復帰",
		.Done         = "完了・未読",
		.Snoozed      = "スヌーズ中",
		.Snoozed_For  = "スヌーズ中、%s後に再開",
		.Not_Sent     = "未送信",
		.Ago          = "%s前",
		.Just_Now     = "たった今",
		.Started_By   = "%s から開始",
		.PR           = "PR #%d · %s",
		.PR_Open      = "オープン",
		.PR_Draft     = "ドラフト",
		.PR_Merged    = "マージ済み",
		.PR_Closed    = "クローズ",
		.PRs          = "PR %d 件 · %s",
		.PRs_Merged   = "マージ済み %d",
		.PRs_Open     = "オープン %d",
		.PRs_Closed   = "クローズ %d",
		.Terminal     = "ターミナル",
		.Note         = "メモ",
		.Changes      = "変更",
		.New_Worktree = "新しいワークツリー",
	},
	.KO = {
		.Working      = "작업 중",
		.Working_For  = "%s째 작업 중",
		.Setting_Up   = "준비 중",
		.Approval     = "승인이 필요합니다",
		.Input        = "입력이 필요합니다",
		.Failed       = "실패",
		.Failed_With  = "실패: %s",
		.Woke         = "보류에서 복귀",
		.Done         = "완료됨, 읽지 않음",
		.Snoozed      = "보류 중",
		.Snoozed_For  = "보류 중, %s 후 재개",
		.Not_Sent     = "아직 전송 안 됨",
		.Ago          = "%s 전",
		.Just_Now     = "방금",
		.Started_By   = "%s에서 시작됨",
		.PR           = "PR #%d · %s",
		.PR_Open      = "열림",
		.PR_Draft     = "초안",
		.PR_Merged    = "병합됨",
		.PR_Closed    = "닫힘",
		.PRs          = "PR %d개 · %s",
		.PRs_Merged   = "병합 %d",
		.PRs_Open     = "열림 %d",
		.PRs_Closed   = "닫힘 %d",
		.Terminal     = "터미널",
		.Note         = "메모",
		.Changes      = "변경 사항",
		.New_Worktree = "새 워크트리",
	},
}

rctr :: proc(loc: Locale, id: Rc_Str) -> string {return RC_STRINGS[loc][id]}

// "2m", "1h 5m", "3d".
rc_span :: proc(buf: []u8, secs: i64) -> string {
	m := secs / 60
	if m < 60 do return fmt.bprintf(buf, "%dm", max(1, m))
	if m < 24 * 60 {
		if m % 60 == 0 do return fmt.bprintf(buf, "%dh", m / 60)
		return fmt.bprintf(buf, "%dh %dm", m / 60, m % 60)
	}
	return fmt.bprintf(buf, "%dd", m / (24 * 60))
}

rc_pr_state :: proc(state: Pr_State, loc: Locale) -> string {
	switch state {
	case .Open:
		return rctr(loc, .PR_Open)
	case .Draft:
		return rctr(loc, .PR_Draft)
	case .Merged:
		return rctr(loc, .PR_Merged)
	case .Closed:
		return rctr(loc, .PR_Closed)
	case .Unknown:
	}
	return ""
}

// Fills the card's lines from facts. Pure: tested without a window.
rc_fill :: proc(f: ^Rc_Facts, now: i64, loc: Locale, s: ^Rc_Section) {
	for &l in s.lines do l.n = 0
	s.tone = .None
	b: [320]u8
	tb: [32]u8

	rc_set(s, .Title, f.title)

	// Status, in the dot's words.
	working := false
	switch {
	case f.kind == .Draft:
		rc_set(s, .Status, rctr(loc, .Not_Sent))
		s.tone = .Quiet
	case f.snoozed && f.status != .Working:
		if f.snoozed_until >= SBG_INDEFINITE || f.snoozed_until <= now {
			rc_set(s, .Status, rctr(loc, .Snoozed))
		} else {
			rc_set(s, .Status, fmt.bprintf(b[:], rctr(loc, .Snoozed_For), rc_span(tb[:], f.snoozed_until - now + 59)))
		}
		s.tone = .Quiet
	case:
		#partial switch f.status {
		case .Working:
			working = true
			if f.run_started > 0 && now - f.run_started >= 60 {
				rc_set(s, .Status, fmt.bprintf(b[:], rctr(loc, .Working_For), rc_span(tb[:], now - f.run_started)))
			} else {
				rc_set(s, .Status, rctr(loc, .Working))
			}
			s.tone = .Working
		case .Setting_Up:
			working = true
			rc_set(s, .Status, rctr(loc, .Setting_Up))
			s.tone = .Working
		case .Approval:
			rc_set(s, .Status, rctr(loc, .Approval))
			s.tone = .Waiting
		case .Input:
			rc_set(s, .Status, rctr(loc, .Input))
			s.tone = .Waiting
		case .Failed:
			reason := strings.trim_space(f.failure)
			if nl := strings.index_byte(reason, '\n'); nl >= 0 do reason = strings.trim_space(reason[:nl])
			rc_set(s, .Status, len(reason) > 0 ? fmt.bprintf(b[:], rctr(loc, .Failed_With), reason) : rctr(loc, .Failed))
			s.tone = .Failed
		case .Woke:
			rc_set(s, .Status, rctr(loc, .Woke))
			s.tone = .Waiting
		case .Done:
			rc_set(s, .Status, rctr(loc, .Done))
			s.tone = .Done
		}
	}

	// What runs it, then when it last moved.
	what := ""
	switch f.kind {
	case .Chat, .Draft:
		what = f.model
	case .Terminal:
		what = f.program
		if len(what) == 0 || what == strings.trim_space(f.title) do what = rctr(loc, .Terminal)
	case .Browser:
		what = f.url
	case .Phone:
		what = len(f.url) > 0 ? f.url : "Phone"
	case .Note:
		what = rctr(loc, .Note)
	case .Diff:
		what = len(f.url) > 0 ? f.url : rctr(loc, .Changes)
	case .Plugin:
		what = pltr(loc, .Plugin)
	case .Split_Draft:
	}
	age := ""
	ab: [48]u8
	if !working && f.kind != .Draft && f.kind != .Split_Draft && f.last_active > 0 {
		d := now - f.last_active
		age = d < 60 ? rctr(loc, .Just_Now) : fmt.bprintf(ab[:], rctr(loc, .Ago), sbg_age_label(tb[:], now, f.last_active, loc))
	}
	if len(what) > 0 && len(age) > 0 {
		rc_set(s, .Kind, fmt.bprintf(b[:], "%s · %s", what, age))
	} else {
		rc_set(s, .Kind, len(what) > 0 ? what : age)
	}

	// Where it works.
	branch := f.new_worktree && len(f.branch) == 0 ? rctr(loc, .New_Worktree) : f.branch
	if f.kind == .Terminal && len(f.cwd) > 0 {
		rc_set(s, .Place, f.cwd)
	} else if len(f.project) > 0 && len(branch) > 0 {
		rc_set(s, .Place, fmt.bprintf(b[:], "%s › %s", f.project, branch))
	} else if len(f.project) > 0 {
		rc_set(s, .Place, f.project)
	} else if len(branch) > 0 {
		rc_set(s, .Place, branch)
	} else {
		rc_set(s, .Place, f.cwd)
	}

	rc_set(s, .Host, f.host)
	if len(f.parent) > 0 do rc_set(s, .Parent, fmt.bprintf(b[:], rctr(loc, .Started_By), f.parent))
	if merged, open, closed := f.prs[.Merged], f.prs[.Open] + f.prs[.Draft], f.prs[.Closed]; merged + open + closed > 1 {
		lb: [96]u8
		l := strings.builder_from_bytes(lb[:])
		words := [3]Rc_Str{.PRs_Merged, .PRs_Open, .PRs_Closed}
		for n, i in ([3]int{merged, open, closed}) do if n > 0 {
			if strings.builder_len(l) > 0 do strings.write_string(&l, loc == .ZH ? "，" : loc == .JA ? "、" : ", ")
			fmt.sbprintf(&l, rctr(loc, words[i]), n)
		}
		rc_set(s, .PR, fmt.bprintf(b[:], rctr(loc, .PRs), merged + open + closed, strings.to_string(l)))
	} else if f.pr_number > 0 {
		if st := rc_pr_state(f.pr_state, loc); len(st) > 0 {
			rc_set(s, .PR, fmt.bprintf(b[:], rctr(loc, .PR), f.pr_number, st))
		}
	}
	if f.ctx_used > 0 do rc_set(s, .Context, limits_ctx_long(b[:], f.ctx_used, f.ctx_window))
	rc_set(s, .Preview, f.preview)
}

// Last non-empty line of a reply, without its Markdown markers (`**`, `` ` ``, leading `#`/`-`/`>`).
rc_preview_line :: proc(text: string, buf: []u8) -> string {
	line := rc_preview_raw(text)
	n := 0
	for i := 0; i < len(line) && n < len(buf); i += 1 {
		c := line[i]
		if c == '`' do continue
		if c == '*' && i + 1 < len(line) && line[i + 1] == '*' {
			i += 1
			continue
		}
		buf[n] = c
		n += 1
	}
	for n > 0 && !utf8.valid_string(string(buf[:n])) do n -= 1 // never end mid-rune
	return string(buf[:n])
}

@(private = "file")
rc_preview_raw :: proc(text: string) -> string {
	t := strings.trim_right_space(text)
	for len(t) > 0 {
		nl := strings.last_index_byte(t, '\n')
		line := strings.trim_space(t[nl + 1:])
		t = nl >= 0 ? strings.trim_right_space(t[:nl]) : ""
		for len(line) > 0 && (line[0] == '#' || line[0] == '>' || line[0] == '-' || line[0] == '*' || line[0] == '`') {
			line = strings.trim_left_space(line[1:])
		}
		line = strings.trim_right(line, "*`: ")
		if len(line) > 0 && line != "```" do return line
	}
	return ""
}

// ── Facts from app state (only for the hovered row) ──────────────────────────

@(private = "file")
rc_agent_by_id :: proc(app: ^App_State, id: string) -> int {
	if len(id) == 0 do return -1
	for i in 0 ..< app.agent_count do if agent_id(&app.agents[i]) == id do return i
	return -1
}

rc_facts_for_agent :: proc(app: ^App_State, idx: int, section: Sbg_Section, cwd_buf, prev_buf: []u8) -> (f: Rc_Facts) {
	a := &app.agents[idx]
	c := &app.sbg
	f.title = agent_title(a, app.locale)
	woke := idx < MAX_AGENTS && c.woke[idx]
	f.status = sbg_slot_kind(resolve_agent_status(a), woke)
	if section == .Settled || section == .Archived {
		f.status = f.status == .Working ? .Working : .None
	}
	if section == .Settled && idx < MAX_AGENTS && c.snoozed_until[idx] > diri_now_unix() { // put off on the phone
		f.snoozed = true
		f.snoozed_until = c.snoozed_until[idx]
	}
	f.last_active = a.sort_ts
	if a.group >= 0 && a.group < app.group_count do f.project = group_label(&app.groups[a.group], app.locale)
	if pi := rc_agent_by_id(app, string(a.parent_id_buf[:a.parent_id_len])); pi >= 0 && pi != idx {
		f.parent = agent_title(&app.agents[pi], app.locale)
	}
	switch row_kind(a) {
	case .Chat:
		f.kind = .Chat
		if dt := app_store_thread_for_agent(app, idx); dt != nil {
			if len(dt.model_id) > 0 do f.model = model_spec_by_id(dt.model_id).label
			if f.status == .Working do _, f.run_started = sbg_thread_send_times(dt)
			f.failure = dt.last_error
			f.ctx_used, f.ctx_window = dt.ctx_used_tokens, dt.ctx_window_tokens
			for k := len(dt.messages) - 1; k >= 0; k -= 1 {
				m := &dt.messages[k]
				if m.from_user do continue
				if p := rc_preview_line(reply_visible_text(m), prev_buf); len(p) > 0 {
					f.preview = p
					break
				}
			}
		} else {
			msgs := row_offline_msgs(a)
			for k := len(msgs) - 1; k >= 0; k -= 1 {
				m := &msgs[k]
				if m.from_user || m.has_key do continue
				if t := string(m.text_buf[:m.text_len]); t == STEERED_TEXT || t == TURN_STOPPED_TEXT do continue
				if p := rc_preview_line(string(m.text_buf[:m.text_len]), prev_buf); len(p) > 0 {
					f.preview = p
					break
				}
			}
		}
		if r := prt_find(agent_id(a)); r != nil {
			f.branch = prt_str(r.branch_buf[:], r.branch_len)
			if r.pr_count > 0 {
				f.pr_number = r.prs[0].number
				f.pr_state = r.prs[0].state
				if r.pr_count > 1 && r.pr_count < PRT_MAX_PRS do f.prs = prt_count_states(r) // a full record may be missing some
			}
		}
		if st := app_store_thread_for_agent(app, idx); st != nil && pr_link_has(&st.pr) {
			if len(f.branch) == 0 do f.branch = st.pr.branch
			if f.pr_number == 0 {
				f.pr_number = st.pr.number
				f.pr_state = st.pr.state != .Unknown ? st.pr.state : .Open
			}
		}
	case .Terminal:
		f.kind = .Terminal
		cwd := row_cwd(a)
		if row_term_agent(a) != .Shell do f.program = tui_agent_display_name(row_term_agent(a))
		if ts := app_term_for_agent(app, idx); ts != nil && ts.tn.valid {
			p := &ts.tn.prog
			if len(f.program) == 0 && !p.at_shell do f.program = term_prog_label(p)
			if ts.tn.cwd_len > 0 do cwd = string(ts.tn.cwd_buf[:ts.tn.cwd_len])
		}
		if len(cwd) > 0 do f.cwd = history_home_relative(cwd, term_home_dir(), cwd_buf)
		if host := remote_agent_host(a); len(host) > 0 do f.host = remote_host_tip(app, host)
		if ended := term_end_card_line(app, idx); len(ended) > 0 do f.host = ended // term_end.odin
	case .Browser:
		f.kind = .Browser
		if bt := app_browser_for_agent(app, idx); bt != nil do f.url = browser_tab_url(bt)
	case .Phone:
		f.kind = .Phone
		if pp := app_phone_for_agent(app, idx); pp != nil && pp.has_device {
			f.url = phone_device_surface_id(&pp.device)
		}
	case .Note:
		f.kind = .Note
	case .Diff:
		f.kind = .Diff
		if g_dv.mode == .Files do f.url = g_fv.doc != nil ? fv_rel(g_fv.doc) : tr(app.locale, .Launch_Files) // the folder too
	case .Plugin:
		f.kind = .Plugin
	}
	return
}

rc_facts_for_draft :: proc(app: ^App_State, i: int) -> (f: Rc_Facts) {
	f.kind = .Draft
	if i < 0 || i >= MAX_HOME_DRAFTS || !app.home_drafts.d[i].used do return
	d := &app.home_drafts.d[i]
	f.title = home_draft_label(app, i)
	if d.model_len > 0 do f.model = model_spec_by_id(string(d.model_buf[:d.model_len])).label
	if d.group >= 0 && d.group < app.group_count do f.project = group_label(&app.groups[d.group], app.locale)
	f.branch = string(d.branch_buf[:d.branch_len])
	f.new_worktree = d.worktree
	// The rest of the draft after the line used as its title.
	body := strings.trim_space(inline_runes_to_text(user_bubble_body(prompt_preview(hd_text(d)))))
	if nl := strings.index_byte(body, '\n'); nl >= 0 do f.preview = strings.trim_space(body[nl + 1:])
	return
}

// ── Open / switch timing ─────────────────────────────────────────────────────

Row_Card :: struct {
	m:         Tip_Machine,
	last_off:  f32,       // sidebar scroll offset last frame
	anchor:    Rect,
	vis:       Spring,
	// Built content
	key:       u64,
	fp:        u64,
	built_at:  f64,
	locale:    Locale,
	count:     int,
	sec:       [RC_SECTIONS]Rc_Section,
	h:         f32,
}

g_rc: Row_Card

rc_row_key :: proc(kind: Sidebar_Item_Kind, idx, split: int) -> u64 {
	return (u64(kind) + 1) << 48 | u64(u32(split + 1)) << 24 | u64(u32(idx + 1))
}

// One step of the open/switch machine. `cand` 0 = no row; `pressed` = a click or scroll on it;
// `yield` = a control in the row shows its own tooltip. Returns seconds until a pending open.
rc_machine_step :: proc(m: ^Tip_Machine, cand: u64, now: f64, pressed, yield: bool) -> f64 {
	if yield && cand != 0 && cand == m.hover_id && m.pressed_id != cand {
		// Step aside but stay warm, so leaving the control brings the card straight back.
		if m.visible {
			m.visible = false
			m.last_hidden = now
		}
		m.hover_id = 0
		return 0
	}
	if yield do return tip_machine_step(m, 0, now, false)
	return tip_machine_step(m, cand, now, pressed)
}

@(private = "file")
rc_fingerprint :: proc(app: ^App_State, kind: Sidebar_Item_Kind, idx, split: int) -> u64 {
	h: u64 = 0xcbf29ce484222325
	mix :: proc(h: ^u64, v: u64) {h^ = (h^ ~ v) * 0x100000001b3}
	one :: proc(h: ^u64, app: ^App_State, i: int) {
		if i < 0 || i >= app.agent_count do return
		a := &app.agents[i]
		mix(h, u64(resolve_agent_status(a)))
		mix(h, u64(a.title_len))
		mix(h, u64(len(row_offline_msgs(a))))
		mix(h, u64(a.sort_ts))
		if td := row_terminal(a); td != nil do mix(h, u64(td.icon))
	}
	switch kind {
	case .Split:
		if split >= 0 && split < MAX_SPLITS {
			sp := &app.splits[split]
			mix(&h, u64(sp.pane_count))
			for pi in 0 ..< sp.pane_count do one(&h, app, sp.panes[pi])
		}
	case .Agent:
		one(&h, app, idx)
		mix(&h, u64(g_prt_gen)) // its pull requests
	case .Draft:
		if idx >= 0 && idx < MAX_HOME_DRAFTS {
			mix(&h, u64(app.home_drafts.d[idx].text_len))
			mix(&h, u64(app.home_drafts.d[idx].att_count))
		}
	case .Search, .New_Chat, .Space_Chat:
	}
	mix(&h, u64(app.locale))
	return h
}

@(private = "file")
rc_layout :: proc(s: ^Rc_Section) {
	inner := RC_W - RC_PAD_X * 2
	big: [8]Wrapped_Line
	t := rc_text(s, .Title)
	n := wrap_text_lines(t, inner, RC_TITLE_PT, .Medium, big[:RC_TITLE_MAX + 1])
	s.title_n = min(n, RC_TITLE_MAX)
	s.title_c = n > RC_TITLE_MAX
	for i in 0 ..< s.title_n do s.title_l[i] = big[i]
	p := rc_text(s, .Preview)
	n = wrap_text_lines(p, inner, RC_META_PT, .Regular, big[:RC_PREVIEW_MAX + 1])
	s.prev_n = min(n, RC_PREVIEW_MAX)
	s.prev_c = n > RC_PREVIEW_MAX
	for i in 0 ..< s.prev_n do s.prev_l[i] = big[i]
	// Status wraps to two lines so a failure reason stays readable; longer ones end in "…".
	st := rc_text(s, .Status)
	n = wrap_text_lines(st, inner - 13, RC_META_PT, .Regular, big[:2])
	s.stat_n = n
	for i in 0 ..< n do s.stat_l[i] = big[i]
	h := f32(max(1, s.title_n)) * RC_TITLE_LH
	for f in Rc_Field.Status ..= Rc_Field.Context do if s.lines[f].n > 0 do h += RC_META_LH
	if s.stat_n > 1 do h += RC_META_LH
	if s.prev_n > 0 do h += 4 + f32(s.prev_n) * RC_META_LH
	s.h = h
}

@(private = "file")
rc_build :: proc(app: ^App_State, sg: ^Sidebar_Geom, ri: int) {
	row := sg.rows[ri]
	now := diri_now_unix()
	cwd_bufs: [RC_SECTIONS][256]u8
	prev_bufs: [RC_SECTIONS][320]u8
	g_rc.count = 0
	add :: proc(f: ^Rc_Facts, now: i64, loc: Locale) {
		if g_rc.count >= RC_SECTIONS do return
		rc_fill(f, now, loc, &g_rc.sec[g_rc.count])
		rc_layout(&g_rc.sec[g_rc.count])
		g_rc.count += 1
	}
	#partial switch row.kind {
	case .Agent:
		if row.agent_idx >= 0 && row.agent_idx < app.agent_count {
			f := rc_facts_for_agent(app, row.agent_idx, sg.sbg.meta[ri].section, cwd_bufs[0][:], prev_bufs[0][:])
			add(&f, now, app.locale)
		}
	case .Draft:
		f := rc_facts_for_draft(app, row.agent_idx)
		add(&f, now, app.locale)
	case .Split:
		si := row.split_idx
		if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do break
		sp := &app.splits[si]
		pi := -1 - row.agent_idx
		if !split_is_draft(sp, pi) do break
		f := Rc_Facts{kind = .Split_Draft, title = tr(app.locale, .Split_New_Session)}
		if g := sp.draft_group[pi]; g >= 0 && g < app.group_count do f.project = group_label(&app.groups[g], app.locale)
		add(&f, now, app.locale)
	}
	h := RC_PAD_Y * 2
	for i in 0 ..< g_rc.count {
		h += g_rc.sec[i].h
		if i > 0 do h += 17 // hairline between panes
	}
	g_rc.h = h
	g_rc.locale = app.locale
}

// Beside the row on the side away from the sidebar, top-aligned with it; the other side when that
// leaves the window, else below (or above) it. Never over the row.
rc_place :: proc(anchor: Rect, w, h, vp_w, vp_h: f32, prefer_right: bool) -> Rect {
	right_x := anchor.x + anchor.w + RC_GAP
	left_x := anchor.x - RC_GAP - w
	fits_r := right_x + w <= vp_w - 8
	fits_l := left_x >= 8
	y := clamp(anchor.y - 6, 8, max(8, vp_h - h - 8))
	if prefer_right && fits_r do return Rect{right_x, y, w, h}
	if !prefer_right && fits_l do return Rect{left_x, y, w, h}
	if fits_r do return Rect{right_x, y, w, h}
	if fits_l do return Rect{left_x, y, w, h}
	x := clamp(anchor.x, 8, max(8, vp_w - w - 8))
	below := anchor.y + anchor.h + 6
	if below + h <= vp_h - 8 do return Rect{x, below, w, h}
	return Rect{x, max(8, anchor.y - 6 - h), w, h}
}

// Runs the card for this frame: finds the hovered row, steps the timing, builds and draws.
row_card_frame :: proc(dl: ^Draw_List, app: ^App_State, sg: ^Sidebar_Geom, th: ^Theme, mx, my: f32, blocked: bool, vp_w, vp_h, dt: f32) -> (anim: bool) {
	now := app.elapsed_sec
	sb_visible := (app.sidebar_open && app.sidebar_open_sp.value > 0.85) || (!app.sidebar_open && app.peek_sp.value > 0.7)
	cand: u64
	cand_ri := -1
	if !blocked && sb_visible && !sb_drag_floating(&app.sb_drag) && !sbu_moving(app) && !spaces_moving() && app.sb_swipe.mode != .Swiping && !app.sbg.up.press && sbg_list_hit(sg, mx, my) {
		for ri in 0 ..< sg.row_count {
			row := sg.rows[ri]
			if row.kind != .Agent && row.kind != .Split && row.kind != .Draft do continue
			if rect_contains(row.r, mx, my) {
				cand = rc_row_key(row.kind, row.agent_idx, row.split_idx)
				cand_ri = ri
				break
			}
		}
	}
	cand = sbsel_card_filter(app, cand) // sidebar_select.odin: out of the way while selecting
	if cand == 0 do cand_ri = -1
	scrolled := app.sidebar_scroll.offset != g_rc.last_off
	g_rc.last_off = app.sidebar_scroll.offset
	yield := cand != 0 && g_tip.cand_id != 0 && rect_contains(sg.rows[cand_ri].r, g_tip.mx, g_tip.my) &&
		rect_contains(sg.rows[cand_ri].r, g_tip.cand_r.x + g_tip.cand_r.w * 0.5, g_tip.cand_r.y + g_tip.cand_r.h * 0.5)
	wake := rc_machine_step(&g_rc.m, cand, now, app.mouse_down || scrolled, yield)
	if wake > 0 do diri_os_request_render_after(f64(wake) * 1000.0 + 4.0)

	if g_rc.m.visible && cand != 0 {
		row := sg.rows[cand_ri]
		fp := rc_fingerprint(app, row.kind, row.agent_idx, row.split_idx)
		if cand != g_rc.key || fp != g_rc.fp || now - g_rc.built_at >= 1.0 || g_rc.locale != app.locale {
			rc_build(app, sg, cand_ri)
			g_rc.key, g_rc.fp, g_rc.built_at = cand, fp, now
		}
		g_rc.anchor = row.r
		g_rc.vis.target = 1
		if g_rc.m.instant do g_rc.vis = spring_init(1)
	} else {
		g_rc.vis.target = 0
		if blocked || app.mouse_down || scrolled || g_rc.m.hover_id != 0 || yield do g_rc.vis = spring_init(0)
	}
	anim = spring_step(&g_rc.vis, dt, 0.09)
	if g_rc.vis.value > 0.02 && g_rc.count > 0 do rc_draw(dl, app, th, vp_w, vp_h)
	return
}

@(private = "file")
rc_tone_color :: proc(t: Rc_Tone, th: ^Theme) -> Color {
	switch t {
	case .Working, .Quiet, .None:
		return th.text_muted
	case .Waiting:
		return th.status_waiting
	case .Failed:
		return sbg_failed_color(th)
	case .Done:
		return th.status_active
	}
	return th.text_muted
}

@(private = "file")
rc_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, vp_w, vp_h: f32) {
	a := g_rc.vis.value
	r := rc_place(g_rc.anchor, RC_W, g_rc.h, vp_w, vp_h, app.sidebar_side == .Left)
	over := over_pages_begin(dl, r, 36) // over_pages.odin
	defer over_pages_end(dl, over)
	if !g_rc.m.instant && a < 0.999 {
		// Grow out of the row's side, not the card's centre.
		s := 0.97 + 0.03 * a
		ox := r.x < g_rc.anchor.x ? r.x + r.w : r.x
		oy := clamp(g_rc.anchor.y + g_rc.anchor.h * 0.5, r.y, r.y + r.h)
		r = Rect{ox + (r.x - ox) * s, oy + (r.y - oy) * s, r.w * s, r.h * s}
	}
	rc_glass := glass_enabled() && !glass_workspace_covered() && !over.on // glass has only the window to show through it, not the page
	rc_tok: Glass_Token
	if rc_glass {
		rc_tok = glass_surface_begin(dl, GLASS_ID_ROW_CARD, r, 12.0, alpha = a)
	} else {
		draw_shadow(dl, r, 12.0, 20.0, 8.0, Color{0, 0, 0, (th.dark ? f32(0.45) : f32(0.14)) * a})
		bg := surface_color(th, 4)
		if over.on do bg[3] = 1
		draw_rect(dl, r, rc_fade(bg, a), 12.0, rc_fade(th.border, a), 1.0)
	}
	defer if rc_glass do glass_surface_end(dl, rc_tok)
	old := clip_push(dl, r)
	defer dl.clip = old

	x := r.x + RC_PAD_X
	inner := RC_W - RC_PAD_X * 2
	y := r.y + RC_PAD_Y
	for si in 0 ..< g_rc.count {
		s := &g_rc.sec[si]
		if si > 0 {
			y += 8
			draw_rect(dl, Rect{x, y, inner, 1}, rc_fade(th.border, a), 0)
			y += 9
		}
		// Title, wrapped, up to three lines.
		t := rc_text(s, .Title)
		for i in 0 ..< max(1, s.title_n) {
			box := Rect{x, y, inner, RC_TITLE_LH}
			if s.title_n == 0 {
				// Nothing to wrap (empty title): keep the line.
			} else if i == s.title_n - 1 && s.title_c {
				draw_text_ellipsized(dl, t[s.title_l[i].start:], x, box, inner, RC_TITLE_PT, rc_fade(th.text, a), .Medium)
			} else {
				ln := s.title_l[i]
				draw_text_centered_y(dl, t[ln.start:ln.end], x, box, RC_TITLE_PT, rc_fade(th.text, a), .Medium)
			}
			y += RC_TITLE_LH
		}
		for f in Rc_Field.Status ..= Rc_Field.Context {
			txt := rc_text(s, f)
			if len(txt) == 0 do continue
			box := Rect{x, y, inner, RC_META_LH}
			tx := x
			col := th.text_secondary
			if f == .Status {
				if s.tone != .Quiet && s.tone != .None {
					d: f32 = 6
					draw_rect(dl, Rect{x + 1, y + (RC_META_LH - d) * 0.5, d, d}, rc_fade(rc_tone_color(s.tone, th), a), d * 0.5)
					tx = x + 13
				}
				col = s.tone == .Failed ? sbg_failed_color(th) : th.text
			}
			if f == .Status && s.stat_n > 1 {
				l0 := s.stat_l[0]
				draw_text_centered_y(dl, txt[l0.start:l0.end], tx, box, RC_META_PT, rc_fade(col, a), .Regular)
				y += RC_META_LH
				box.y = y
				draw_text_ellipsized(dl, strings.trim_left_space(txt[l0.end:]), tx, box, x + inner - tx, RC_META_PT, rc_fade(col, a), .Regular)
			} else {
				draw_text_ellipsized(dl, txt, tx, box, x + inner - tx, RC_META_PT, rc_fade(col, a), .Regular)
			}
			y += RC_META_LH
		}
		if s.prev_n > 0 {
			y += 4
			p := rc_text(s, .Preview)
			for i in 0 ..< s.prev_n {
				box := Rect{x, y, inner, RC_META_LH}
				if i == s.prev_n - 1 && s.prev_c {
					draw_text_ellipsized(dl, p[s.prev_l[i].start:], x, box, inner, RC_META_PT, rc_fade(th.text_muted, a), .Regular)
				} else {
					ln := s.prev_l[i]
					draw_text_centered_y(dl, p[ln.start:ln.end], x, box, RC_META_PT, rc_fade(th.text_muted, a), .Regular)
				}
				y += RC_META_LH
			}
		}
	}
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
rc_shown :: proc(s: ^Rc_Section) -> (set: bit_set[Rc_Field]) {
	for f in Rc_Field do if s.lines[f].n > 0 do set += {f}
	return
}

@(test)
test_rc_fields_chat :: proc(t: ^testing.T) {
	now := i64(1_000_000)
	s: Rc_Section
	// Bare chat: only the title survives; no invented model, status or time.
	f := Rc_Facts{kind = .Chat, title = "Fix login"}
	rc_fill(&f, now, .EN, &s)
	testing.expect_value(t, rc_shown(&s), bit_set[Rc_Field]{.Title})
	// Working with a known start: duration, no age beside the model.
	f = Rc_Facts{kind = .Chat, title = "Fix login", status = .Working, run_started = now - 125, model = "Claude Opus 4.5", last_active = now - 30, project = "diri", branch = "fix/login", ctx_used = 84_000, ctx_window = 200_000, preview = "Running the tests."}
	rc_fill(&f, now, .EN, &s)
	testing.expect_value(t, rc_text(&s, .Status), "Working for 2m")
	testing.expect_value(t, rc_text(&s, .Kind), "Claude Opus 4.5")
	testing.expect_value(t, rc_text(&s, .Place), "diri › fix/login")
	testing.expect_value(t, rc_text(&s, .Context), "84k of 200k tokens in context")
	testing.expect_value(t, rc_text(&s, .Preview), "Running the tests.")
	testing.expect_value(t, s.tone, Rc_Tone.Working)
	// Needs input, idle for 3h, a child with an open PR.
	f = Rc_Facts{kind = .Chat, title = "Ask", status = .Input, model = "GPT-5", last_active = now - 3 * 3600, parent = "Plan release", pr_number = 412, pr_state = .Open}
	rc_fill(&f, now, .EN, &s)
	testing.expect_value(t, rc_text(&s, .Status), "Needs your input")
	testing.expect_value(t, rc_text(&s, .Kind), "GPT-5 · 3h ago")
	testing.expect_value(t, rc_text(&s, .Parent), "Started by Plan release")
	testing.expect_value(t, rc_text(&s, .PR), "PR #412 · Open")
	testing.expect(t, .Place not_in rc_shown(&s))
	// Failed: the first line of the reason.
	f = Rc_Facts{kind = .Chat, title = "x", status = .Failed, failure = "Rate limited\nretry later"}
	rc_fill(&f, now, .EN, &s)
	testing.expect_value(t, rc_text(&s, .Status), "Failed: Rate limited")
	testing.expect_value(t, s.tone, Rc_Tone.Failed)
	// Several pull requests: how many of each.
	f = Rc_Facts{kind = .Chat, title = "x", pr_number = 412, pr_state = .Open, prs = #partial {.Merged = 2, .Draft = 1}}
	rc_fill(&f, now, .EN, &s)
	testing.expect_value(t, rc_text(&s, .PR), "3 PRs · 2 merged, 1 open")
	// Unknown PR state: no line.
	f = Rc_Facts{kind = .Chat, title = "x", pr_number = 3}
	rc_fill(&f, now, .EN, &s)
	testing.expect(t, .PR not_in rc_shown(&s))
}

@(test)
test_rc_fields_other_kinds :: proc(t: ^testing.T) {
	now := i64(1_000_000)
	s: Rc_Section
	// Terminal: program and folder; a program equal to the title falls back to "Terminal".
	f := Rc_Facts{kind = .Terminal, title = "npm run dev", program = "npm run dev", cwd = "~/fun/diri", project = "diri", last_active = now - 10}
	rc_fill(&f, now, .EN, &s)
	testing.expect_value(t, rc_text(&s, .Kind), "Terminal · just now")
	testing.expect_value(t, rc_text(&s, .Place), "~/fun/diri")
	testing.expect_value(t, rc_shown(&s), bit_set[Rc_Field]{.Title, .Kind, .Place})
	// Remote agent terminal.
	f = Rc_Facts{kind = .Terminal, title = "refactor", program = "Claude Code", host = "On forge", status = .Done}
	rc_fill(&f, now, .EN, &s)
	testing.expect_value(t, rc_text(&s, .Kind), "Claude Code")
	testing.expect_value(t, rc_text(&s, .Host), "On forge")
	testing.expect_value(t, rc_text(&s, .Status), "Finished, unread")
	// Note: kind word and age only.
	f = Rc_Facts{kind = .Note, title = "Ideas", last_active = now - 2 * 86400}
	rc_fill(&f, now, .EN, &s)
	testing.expect_value(t, rc_shown(&s), bit_set[Rc_Field]{.Title, .Kind})
	testing.expect_value(t, rc_text(&s, .Kind), "Note · 2d ago")
	// Draft: not sent, model, project › new worktree, no age.
	f = Rc_Facts{kind = .Draft, title = "Add search", model = "Claude Sonnet 4.5", project = "diri", new_worktree = true, last_active = now - 99}
	rc_fill(&f, now, .EN, &s)
	testing.expect_value(t, rc_text(&s, .Status), "Not sent yet")
	testing.expect_value(t, rc_text(&s, .Kind), "Claude Sonnet 4.5")
	testing.expect_value(t, rc_text(&s, .Place), "diri › New worktree")
	// Snoozed: when it wakes, unless it is working.
	f = Rc_Facts{kind = .Chat, title = "x", snoozed = true, snoozed_until = now + 2 * 3600}
	rc_fill(&f, now, .EN, &s)
	testing.expect_value(t, rc_text(&s, .Status), "Snoozed, wakes in 2h")
	f.snoozed_until = SBG_INDEFINITE
	rc_fill(&f, now, .EN, &s)
	testing.expect_value(t, rc_text(&s, .Status), "Snoozed")
}

@(test)
test_rc_preview_line :: proc(t: ^testing.T) {
	b: [64]u8
	testing.expect_value(t, rc_preview_line("Done.\n\n## Summary\n- **Tests pass**\n\n", b[:]), "Tests pass")
	testing.expect_value(t, rc_preview_line("```\ncode\n```", b[:]), "code")
	testing.expect_value(t, rc_preview_line("Should I use **SQLite** with `FTS5`?", b[:]), "Should I use SQLite with FTS5?")
	testing.expect_value(t, rc_preview_line("  \n", b[:]), "")
}

@(test)
test_rc_open_switch_timing :: proc(t: ^testing.T) {
	m: Tip_Machine
	m.last_hidden = -1000
	A, B :: u64(101), u64(202)
	// First row waits the delay.
	w := rc_machine_step(&m, A, 0.0, false, false)
	testing.expect(t, !m.visible && w > 0.49 && w <= 0.5)
	_ = rc_machine_step(&m, A, 0.3, false, false)
	testing.expect(t, !m.visible)
	_ = rc_machine_step(&m, A, 0.51, false, false)
	testing.expect(t, m.visible && !m.instant)
	// Onto the next row: instant, also across the gap between rows.
	_ = rc_machine_step(&m, B, 0.6, false, false)
	testing.expect(t, m.visible && m.instant)
	_ = rc_machine_step(&m, 0, 0.62, false, false)
	_ = rc_machine_step(&m, A, 0.7, false, false)
	testing.expect(t, m.visible && m.instant)
	// A row control's tooltip takes over; leaving the control brings the card back at once.
	_ = rc_machine_step(&m, A, 0.8, false, true)
	testing.expect(t, !m.visible)
	_ = rc_machine_step(&m, A, 0.9, false, false)
	testing.expect(t, m.visible && m.instant)
	// Click (or scroll) hides it until the pointer leaves the row, and goes cold.
	_ = rc_machine_step(&m, A, 1.0, true, false)
	testing.expect(t, !m.visible)
	_ = rc_machine_step(&m, A, 3.0, false, false)
	testing.expect(t, !m.visible)
	w = rc_machine_step(&m, B, 3.1, false, false)
	testing.expect(t, !m.visible && w > 0.4)
	_ = rc_machine_step(&m, B, 3.61, false, false)
	testing.expect(t, m.visible)
	// Leaving for long goes cold again.
	_ = rc_machine_step(&m, 0, 4.0, false, false)
	_ = rc_machine_step(&m, A, 5.0, false, false)
	testing.expect(t, !m.visible)
}

@(test)
test_rc_place_never_covers_row :: proc(t: ^testing.T) {
	row := Rect{8, 300, 228, 30}
	// Left sidebar: to the right, top-aligned.
	r := rc_place(row, RC_W, 120, 1200, 800, true)
	testing.expect(t, r.x >= row.x + row.w && r.y == row.y - 6)
	// Near the bottom: lifted to stay on screen, still beside the row.
	r = rc_place(Rect{8, 760, 228, 30}, RC_W, 200, 1200, 800, true)
	testing.expect(t, r.y + r.h <= 792 && r.x >= 236)
	// Right sidebar: to the left of the row.
	rr := Rect{960, 300, 228, 30}
	r = rc_place(rr, RC_W, 120, 1200, 800, false)
	testing.expect(t, r.x + r.w <= rr.x)
	// Too narrow for either side: below the row, not over it.
	r = rc_place(Rect{8, 100, 280, 30}, RC_W, 120, 300, 800, true)
	testing.expect(t, r.y >= 130)
	// Near the bottom of a narrow window: above it.
	r = rc_place(Rect{8, 700, 280, 30}, RC_W, 120, 300, 800, true)
	testing.expect(t, r.y + r.h <= 700)
}

@(private = "file")
rc_fade :: proc(c: Color, a: f32) -> Color {
	return Color{c[0], c[1], c[2], c[3] * a}
}
