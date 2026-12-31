package diri

// Why a turn failed, under the last message: the agent's own words, wrapped, with what to do next.
//
//   ● Error text, up to three lines
//     ( Show more )              ( Dismiss ) ( Copy ) ( Check in Agents ) ( Retry )
//
// On the reply's page (chat_notice.odin). Dismiss and Copy show with the pointer on it.
// An error short enough to share a line with its actions stays one row. chat_error_layout decides
// every size, for measure_chat_content_height and for the drawing alike, so the two can't disagree.
//
//   Retry            the message's own Retry (thread_branch.odin), or the first prompt again for a
//                    session that never started (send_instant.odin)
//   Copy             the whole error, also when only three lines show
//   Check in Agents  Settings › General › Agents, only for a missing CLI or a lost sign-in
//   Dismiss          clears the error for good (op "dismiss_error"); the messages stay
//
// Cost: nothing without an error. With one, a hash of its text per frame; the cleaned text, its line
// breaks and what it is about are kept between frames.

import "base:runtime"
import "core:encoding/json"
import "core:strings"

CHAT_ERROR_LINES  :: 3         // shown before "Show more"
CHAT_ERROR_GAP    :: f32(10.0) // under it
CHAT_ERROR_COPIED :: 1.4  // seconds "Copied" stays

// The turn before it went fine: trying that one again would not bring the files back.
CHAT_ERROR_NOT_RESTORED :: "Files not restored: no checkpoint for that turn (not a git work tree, or the turn predates checkpoints)."

@(private = "file")
CEC_TEXT_X :: f32(14.0) // after the dot, which stands on the reply's edge

Chat_Error_Act :: enum u8 {
	None,
	Toggle, // Show more / Show less
	Copy,
	Agents,
	Verify,
	Retry,
	Dismiss,
}

Chat_Error_Btn :: struct {
	r:     Rect, // from the reply's edge and the notice's top
	act:   Chat_Error_Act,
	label: string,
	quiet: bool, // only with the pointer on the error
}

Chat_Error_Layout :: struct {
	h:      f32, // 0 = nothing to show
	open_h: f32, // with every line
	text_y: f32,
	line_h: f32,
	pt:     f32,
	text:   string,
	lines:  []Wrapped_Line, // the ones shown
	btns:   [6]Chat_Error_Btn,
	btn_n:  int,
	key:    u64,
}

@(private = "file")
Cec_Str :: enum u8 {More, Less, Copy, Copied, Agents, Verify, Retry, Dismiss}

@(private = "file")
CEC_STRINGS := [Locale][Cec_Str]string{
	.EN = {.More = "Show more", .Less = "Show less", .Copy = "Copy", .Copied = "Copied", .Agents = "Check in Agents", .Verify = "Verify account", .Retry = "Retry", .Dismiss = "Dismiss"},
	.ES = {.More = "Mostrar más", .Less = "Mostrar menos", .Copy = "Copiar", .Copied = "Copiado", .Agents = "Revisar en Agentes", .Verify = "Verificar cuenta", .Retry = "Reintentar", .Dismiss = "Descartar"},
	.ZH = {.More = "展开", .Less = "收起", .Copy = "复制", .Copied = "已复制", .Agents = "在智能体设置中检查", .Verify = "验证账号", .Retry = "重试", .Dismiss = "关闭"},
	.JA = {.More = "もっと見る", .Less = "折りたたむ", .Copy = "コピー", .Copied = "コピー済み", .Agents = "エージェント設定を確認", .Verify = "アカウントを確認", .Retry = "再試行", .Dismiss = "閉じる"},
	.KO = {.More = "더 보기", .Less = "접기", .Copy = "복사", .Copied = "복사됨", .Agents = "에이전트에서 확인", .Verify = "계정 확인", .Retry = "다시 시도", .Dismiss = "닫기"},
}

// ── What the error is about (pure) ──────────────────────────────────────────

// The agent's program is missing or its sign-in is gone: what Settings › Agents helps with. Read line
// by line, because a CLI's stderr also carries its MCP servers' and git's own sign-in trouble.
chat_error_needs_setup :: proc(text: string, p: Agent_Provider) -> bool {
	return chat_error_setup(text, p) != .None
}

Chat_Error_Setup :: enum u8 {None, Sign_In, Missing}

chat_error_setup :: proc(text: string, p: Agent_Provider) -> Chat_Error_Setup {
	names: []string
	switch p {
	case .Claude: names = {"claude"}
	case .Codex:  names = {"codex"}
	case .Gemini: names = {"agy", "gemini", "antigravity"}
	case .Grok:   names = {"grok", "cursor-agent"}
	case .Acp:    return .None // Agents has nothing to set for these
	}
	low := strings.to_lower(text, context.temp_allocator)
	for line in strings.split_lines_iterator(&low) {
		if strings.contains(line, "mcp") || strings.contains(line, "fatal:") || strings.contains(line, "github") do continue
		if cec_auth(line) do return .Sign_In
		if cec_missing(line, names) do return .Missing
	}
	return .None
}

@(private = "file")
cec_auth :: proc(line: string) -> bool {
	PHRASES := [?]string{
		"not logged in", "not signed in", "not authenticated", "run /login", "please log in", "please sign in", "login required",
		"sign in to codex", "codex login", "claude login", "unauthorized",
		"invalid api key", "invalid_api_key", "incorrect api key", "api key not found", "missing api key",
		"authentication_error", "authentication failed", "authentication required", "failed to authenticate",
		"token has expired", "token expired", "session expired", "error: 401", "status 401", "http 401",
	}
	for p in PHRASES do if strings.contains(line, p) do return true
	return false
}

@(private = "file")
cec_missing :: proc(line: string, names: []string) -> bool {
	if strings.contains(line, "exited with code 127") || strings.contains(line, "env: node:") do return true
	if strings.has_prefix(line, "failed to launch ") && strings.has_suffix(line, " cli") do return true
	for n in names {
		if !strings.contains(line, n) do continue
		if strings.contains(line, "not installed") || strings.has_prefix(line, "install the ") do return true
		if strings.contains(line, "spawn ") && strings.contains(line, "enoent") do return true
		forms := [?][2]string{{n, ": command not found"}, {n, ": not found"}, {n, ": no such file or directory"}, {"command not found: ", n}, {"\"", strings.concatenate({n, "\": executable file not found"}, context.temp_allocator)}}
		for f in forms do if strings.contains(line, strings.concatenate({f[0], f[1]}, context.temp_allocator)) do return true
	}
	return false
}

// What an agent printed, as plain text: no colour codes, no carriage returns, tabs as spaces.
chat_error_clean :: proc(raw: string, allocator := context.temp_allocator) -> string {
	s := voice_strip_ansi(raw, context.temp_allocator)
	s, _ = strings.remove_all(s, "\r", context.temp_allocator)
	s, _ = strings.replace_all(s, "\t", "    ", context.temp_allocator)
	return strings.clone(strings.trim_space(s), allocator)
}

// Splits a verification URL off a Google account verification notice so the card shows a clean
// sentence plus a "Verify account" button instead of wrapping a raw URL across lines.
chat_error_verify_url :: proc(clean: string) -> (display: string, url: string) {
	if !strings.has_prefix(clean, "Verify your Google account") do return clean, ""
	nl := strings.index_byte(clean, '\n')
	if nl < 0 do return clean, ""
	cand := strings.trim_space(clean[nl + 1:])
	if strings.has_prefix(cand, "https://") || strings.has_prefix(cand, "http://") {
		if sp := strings.index_any(cand, " \t\n\r"); sp > 0 do cand = cand[:sp]
		return strings.trim_space(clean[:nl]), cand
	}
	return clean, ""
}

// ── State ────────────────────────────────────────────────────────────────────

@(private = "file")
Cec_Wrap :: struct {
	key:        u64,
	text:       string,
	verify_url: string,
	lines:      [dynamic]Wrapped_Line, // all of them
	setup:      bool,
}

@(private = "file")
Cec_Hit :: struct {
	r:       Rect, // on screen
	act:     Chat_Error_Act,
	key:     u64,
	fits:    bool, // the whole error, opened, in the viewport
	tid:     [64]u8,
	tid_len: int,
}

@(private = "file")
g_cec: struct {
	wraps:        [MAX_SPLIT_PANES + 2]Cec_Wrap,
	wrap_next:    int,
	open:         [8]u64, // errors shown in full
	open_next:    int,
	copied:       u64,
	copied_until: f64, // app.elapsed_sec
	hits:         [MAX_SPLIT_PANES * 6]Cec_Hit,
	hit_n:        int,
}

// The same error in the same session.
@(private = "file")
cec_key :: proc(live: ^Store_Thread) -> u64 {
	return (text_hash(live.id) * 1099511628211) ~ text_hash(live.last_error) | 1
}

chat_error_is_open :: proc(live: ^Store_Thread) -> bool {
	return cec_is_open(cec_key(live))
}

@(private = "file")
cec_is_open :: proc(key: u64) -> bool {
	for k in g_cec.open do if k == key do return true
	return false
}

@(private = "file")
cec_toggle :: proc(key: u64) {
	for &k in g_cec.open do if k == key {
		k = 0
		return
	}
	g_cec.open[g_cec.open_next] = key
	g_cec.open_next = (g_cec.open_next + 1) % len(g_cec.open)
}

@(private = "file")
cec_wrap :: proc(raw: string, p: Agent_Provider, w, pt: f32) -> ^Cec_Wrap {
	key := (text_hash(raw) ~ u64(transmute(u32)w)) * 1099511628211
	key = (key ~ u64(transmute(u32)pt) << 8 ~ u64(p)) * 1099511628211
	key = (key ~ u64(font_style_gen(.Regular))) * 1099511628211 | 1
	for &e in g_cec.wraps do if e.key == key do return &e
	e := &g_cec.wraps[g_cec.wrap_next]
	g_cec.wrap_next = (g_cec.wrap_next + 1) % len(g_cec.wraps)
	heap := runtime.heap_allocator() // outlives the frame, and any one test
	if e.lines == nil do e.lines = make([dynamic]Wrapped_Line, heap)
	delete(e.text, heap)
	delete(e.verify_url, heap)
	clear(&e.lines)
	e.key = key
	full_clean := chat_error_clean(raw, context.temp_allocator)
	disp, vurl := chat_error_verify_url(full_clean)
	e.text = strings.clone(disp, heap)
	e.verify_url = strings.clone(vurl, heap)
	e.setup = chat_error_needs_setup(full_clean, p)
	buf := make([]Wrapped_Line, len(e.text) + 1, context.temp_allocator)
	rest, at := e.text, 0
	for line in strings.split_lines_iterator(&rest) { // one at a time: a stack trace keeps its indent
		n := wrap_text_lines_uncached(line, w, pt, .Regular, buf)
		if n == 0 do append(&e.lines, Wrapped_Line{at, at, 0})
		for ln in buf[:n] do append(&e.lines, Wrapped_Line{at + ln.start, at + ln.end, ln.width})
		at += len(line) + 1
	}
	return e
}

// ── Layout ───────────────────────────────────────────────────────────────────

chat_error_shown :: proc(live: ^Store_Thread) -> bool {
	return live != nil && len(live.last_error) > 0 && !gemini_failed_404(live) && !limit_paused(&live.limit)
}

// The agent that failed, not the one picked since.
@(private = "file")
cec_provider :: proc(live: ^Store_Thread) -> Agent_Provider {
	mid := live.model_id
	if n := len(live.messages); n > 0 && !live.messages[n - 1].from_user && len(live.messages[n - 1].model_id) > 0 do mid = live.messages[n - 1].model_id
	return model_spec_by_id(mid).provider
}

// The prompt Retry sends again, or -1 when there is none.
chat_error_retry_index :: proc(live: ^Store_Thread) -> int {
	if thread_working(live) || live.last_error == CHAT_ERROR_NOT_RESTORED do return -1
	pi := branch_prompt_index(live.messages[:], len(live.messages) - 1)
	return pi >= 0 && len(strings.trim_space(live.messages[pi].text)) > 0 ? pi : -1
}

@(private = "file")
cec_unsent :: proc(app: ^App_State, tid: string) -> ^Provisional_Send {
	p := send_instant_find(&app.client, tid)
	return p != nil && p.phase == .Failed ? p : nil
}

chat_error_layout :: proc(app: ^App_State, live: ^Store_Thread, w, body_pt: f32) -> (l: Chat_Error_Layout) {
	if !chat_error_shown(live) do return
	words := CEC_STRINGS[app.locale]
	l.pt = body_pt - 1.0
	l.line_h = f32(int(l.pt * 1.5 + 0.5))
	l.key = cec_key(live)
	e := cec_wrap(live.last_error, cec_provider(live), max(40.0, w - CEC_TEXT_X), l.pt)
	if len(e.lines) == 0 do return {}
	l.text = e.text
	total := len(e.lines)
	open := cec_is_open(l.key)
	copied := g_cec.copied == l.key && app.elapsed_sec < g_cec.copied_until

	// Left to right, Retry last (or Verify account before Retry when Google verification is required).
	acts: [5]Chat_Error_Btn
	n := 0
	acts[0] = {act = .Dismiss, label = words[.Dismiss], quiet = true}
	acts[1] = {act = .Copy, label = words[copied ? .Copied : .Copy], quiet = !copied}
	n = 2
	if len(e.verify_url) > 0 {
		acts[n] = {act = .Verify, label = words[.Verify]}
		n += 1
	}
	if e.setup && len(live.host) == 0 { // on a host, its CLI is there, not here
		acts[n] = {act = .Agents, label = words[.Agents]}
		n += 1
	}
	if p := cec_unsent(app, live.id); (p != nil && !p.from_note) || (p == nil && chat_error_retry_index(live) >= 0) {
		acts[n] = {act = .Retry, label = words[.Retry]}
		n += 1
	}
	acts_w := -CHAT_NOTICE_BTN_GAP
	for &b in acts[:n] {
		b.r = {0, 0, chat_notice_btn_w(b.label), CHAT_NOTICE_BTN_H}
		if b.act == .Copy do b.r.w = max(chat_notice_btn_w(words[.Copy]), chat_notice_btn_w(words[.Copied])) // so nothing moves when it says so
		acts_w += b.r.w + CHAT_NOTICE_BTN_GAP
	}
	push :: proc(l: ^Chat_Error_Layout, b: Chat_Error_Btn, x, y: f32) {
		l.btns[l.btn_n] = b
		l.btns[l.btn_n].r.x, l.btns[l.btn_n].r.y = x, y
		l.btn_n += 1
	}
	right := chat_notice_right(w)

	if total == 1 && CEC_TEXT_X + e.lines[0].width + CHAT_NOTICE_TEXT_GAP + acts_w <= right { // one row
		l.lines = e.lines[:]
		l.h, l.open_h = CHAT_NOTICE_H, CHAT_NOTICE_H
		l.text_y = (CHAT_NOTICE_H - l.line_h) * 0.5
		x := right - acts_w
		for b in acts[:n] {
			push(&l, b, x, CHAT_NOTICE_EDGE)
			x += b.r.w + CHAT_NOTICE_BTN_GAP
		}
		return
	}

	l.lines = e.lines[:open ? total : min(total, CHAT_ERROR_LINES)]
	l.text_y = 12.0
	y := l.text_y + f32(len(l.lines)) * l.line_h + 10.0
	ROW :: CHAT_NOTICE_BTN_H + CHAT_NOTICE_BTN_GAP
	left := CHAT_NOTICE_EDGE - TP_OUT
	if total > CHAT_ERROR_LINES {
		b := Chat_Error_Btn{act = .Toggle, label = words[open ? .Less : .More]}
		b.r = {0, 0, chat_notice_btn_w(b.label), CHAT_NOTICE_BTN_H}
		push(&l, b, left, y)
		if left + b.r.w + CHAT_NOTICE_TEXT_GAP + acts_w > right do y += ROW // too narrow for both: the others go under it
	}
	for i := 0; i < n; { // and wrap among themselves if they must
		j, row_w := i, -CHAT_NOTICE_BTN_GAP
		for j < n && (j == i || row_w + CHAT_NOTICE_BTN_GAP + acts[j].r.w <= right - left) {
			row_w += acts[j].r.w + CHAT_NOTICE_BTN_GAP
			j += 1
		}
		x := right - row_w
		for b in acts[i:j] {
			push(&l, b, x, y)
			x += b.r.w + CHAT_NOTICE_BTN_GAP
		}
		y += ROW
		i = j
	}
	l.h = y - CHAT_NOTICE_BTN_GAP + CHAT_NOTICE_EDGE
	l.open_h = l.h + f32(total - len(l.lines)) * l.line_h
	return
}

// What the error adds to the chat's height.
chat_error_h :: proc(app: ^App_State, live: ^Store_Thread, w, body_pt: f32) -> f32 {
	l := chat_error_layout(app, live, w, body_pt)
	return l.h > 0 ? l.h + CHAT_ERROR_GAP : 0
}

// ── Drawing ──────────────────────────────────────────────────────────────────

// Every frame before the sheet is drawn: a card that isn't on screen takes no clicks.
chat_error_frame_begin :: proc() {
	g_cec.hit_n = 0
}

// `vp` is the chat's viewport: what scrolled out of it can't be clicked.
chat_error_draw :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, x, y, w, body_pt: f32, vp: Rect, th: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	l := chat_error_layout(app, live, w, body_pt)
	if l.h == 0 do return 0
	if y > vp.y + vp.h || y + l.h < vp.y do return l.h + CHAT_ERROR_GAP
	chat_notice_page(dl, x, y, w, l.h, th)
	draw_status_circle(dl, x + 3.0, y + l.text_y + l.line_h * 0.5, true, th.dark ? Color{0.80, 0.40, 0.42, 1} : Color{0.72, 0.25, 0.29, 1})
	for ln, i in l.lines {
		ly := y + l.text_y + f32(i) * l.line_h
		if ly > vp.y + vp.h || ly + l.line_h < vp.y do continue
		draw_text(dl, l.text[ln.start:ln.end], x + CEC_TEXT_X, ly + l.line_h * 0.5 + l.pt * 0.35, l.pt, th.text, .Regular)
	}
	on := !blocked && rect_contains(Rect{x - TP_OUT, y, w + 2 * TP_OUT, l.h}, mx, my) && rect_contains(vp, mx, my)
	has_verify := false
	for b in l.btns[:l.btn_n] do if b.act == .Verify do has_verify = true
	for b in l.btns[:l.btn_n] {
		r := Rect{x + b.r.x, y + b.r.y, b.r.w, b.r.h}
		is_main := has_verify ? b.act == .Verify : b.act == .Retry
		if on || !b.quiet do chat_notice_btn(dl, r, b.label, is_main, th, on && rect_contains(r, mx, my))
		hr := rect_intersect(r, vp)
		if hr.w <= 0 || hr.h <= 0 || g_cec.hit_n >= len(g_cec.hits) do continue
		h := &g_cec.hits[g_cec.hit_n]
		h.r, h.act, h.key, h.fits = hr, b.act, l.key, l.open_h + CHAT_ERROR_GAP <= vp.h
		h.tid_len = copy(h.tid[:], live.id)
		g_cec.hit_n += 1
	}
	if g_cec.copied == l.key && app.elapsed_sec < g_cec.copied_until { // back to "Copy" then, with no frames in between
		diri_os_request_render_after(f64(g_cec.copied_until - app.elapsed_sec) * 1000.0 + 4.0)
	}
	return l.h + CHAT_ERROR_GAP
}

// Where an action is on screen, for tests and screenshots.
chat_error_hit :: proc(act: Chat_Error_Act) -> (Rect, bool) {
	for h in g_cec.hits[:g_cec.hit_n] do if h.act == act do return h.r, true
	return {}, false
}

// ── Actions ──────────────────────────────────────────────────────────────────

// True when the press was on one. `dlg_r` and `from` place Settings (update_row.odin).
chat_error_mouse_down :: proc(app: ^App_State, x, y: f32, dlg_r, from: Rect) -> bool {
	if app.beh.overlay_count > 0 do return false
	for i in 0 ..< g_cec.hit_n {
		h := g_cec.hits[i]
		if !rect_contains(h.r, x, y) do continue
		ti := store_find_thread(&app.client.state, string(h.tid[:h.tid_len]))
		if ti < 0 do return false
		live := &app.client.state.threads[ti]
		if cec_key(live) != h.key do return true // it changed under the pointer
		if h.act == .Toggle && !(h.fits && !cec_is_open(h.key)) do cec_hold(app, live.id)
		chat_error_run(app, live, h.act, dlg_r, from)
		return true
	}
	return false
}

// Reading starts at the error's first line: it stays where it is, and the rest grows below it. One that
// fits on screen is left to follow the end instead, so all of it shows at once (chat_follow.odin).
@(private = "file")
cec_hold :: proc(app: ^App_State, tid: string) {
	if split_active_index(app) < 0 {
		chat_follow_hold(app)
	} else if ai := find_agent_idx_by_id(app, tid); ai >= 0 {
		app.agents[ai].saved_follow = false // back on once its end is scrolled to
	}
}

chat_error_run :: proc(app: ^App_State, live: ^Store_Thread, act: Chat_Error_Act, dlg_r: Rect = {}, from: Rect = {}) {
	switch act {
	case .None:
	case .Toggle:
		cec_toggle(cec_key(live))
	case .Copy:
		txt := chat_error_clean(live.last_error)
		if len(txt) == 0 do return
		diri_os_clipboard_set(raw_data(txt), i32(len(txt)))
		g_cec.copied = cec_key(live)
		g_cec.copied_until = app.elapsed_sec + CHAT_ERROR_COPIED
	case .Agents:
		app.sidebar_peeking = false
		app.peek_sp.target = 0
		settings_open_tab(app, .General, dlg_r, from)
		settings_open_sub(app, .Agents)
	case .Verify:
		if _, vurl := chat_error_verify_url(chat_error_clean(live.last_error)); len(vurl) > 0 {
			diri_os_open_url(strings.clone_to_cstring(vurl, context.temp_allocator))
		}
	case .Retry:
		if p := cec_unsent(app, live.id); p != nil {
			send_instant_retry(&app.client, p)
			return
		}
		pi := chat_error_retry_index(live)
		if pi < 0 do return
		m := &live.messages[pi]
		mine := app_active_thread_id(app) == live.id
		mid := mine ? model_current(app).id : live.model_id // another model may have been picked to get past it
		if daemon_client_branch_thread(&app.client, live.id, .Rewind, pi, m.text, "", mid, m.attachments[:]) && mine do chat_follow_on_send(app, live.id, pi)
	case .Dismiss:
		if p := cec_unsent(app, live.id); p != nil {
			p.error_dismissed = true // laid over every snapshot until it is sent (send_instant.odin)
		} else {
			_ = daemon_client_dismiss_error(&app.client, live.id, live.last_error)
		}
		delete(live.last_error)
		live.last_error = ""
		app.client.dirty_version += 1
		app.client.roster_version += 1 // the sidebar's failed mark goes with it
	}
}

// op "dismiss_error": {thread_id, error}. `error` is the one being dismissed: a newer one stays.
daemon_client_dismiss_error :: proc(c: ^Daemon_Client, thread_id, error: string) -> bool {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"dismiss_error\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, ",\"error\":")
	json_write_str(&sb, error)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_handle_dismiss_error :: proc(d: ^Daemon, obj: json.Object) {
	ti := store_find_thread(&d.state, json_obj_str(obj, "thread_id", ""))
	if ti < 0 do return
	th := &d.state.threads[ti]
	if len(th.last_error) == 0 || th.last_error != json_obj_str(obj, "error", "") do return
	delete(th.last_error)
	th.last_error = ""
	_ = auto_resume_let_go(th)
	daemon_save_state(d)
	daemon_broadcast_state(d)
}
