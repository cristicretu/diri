package diri

// Terminals as sessions: a daemon terminal has a parent, a status, a last-activity time and an
// inbox, so Diri's tools work from and to it the way they do for chats.
//
// The terminal thread (dterm_daemon.odin) owns all of it. Others reach it in two ways:
// - one-line requests on the terminal socket (`--mcp` processes), or the same requests from the
//   daemon's main thread through fam_call;
// - the published list (fam_row, fam_published), rewritten only when something in it changed. The
//   daemon sends it to the app as a "terms" event.
//
// Cost: an idle terminal does nothing. While one prints, its status is read from the screen at most
// four times a second; while its agent works in silence, once a second. Nothing is written to disk
// for output: index.json is rewritten when the parent, the inbox, or (2 s later) the last activity
// changes.
//
// Messages are typed into the agent's prompt as one paste, then Return. That only happens while the
// prompt is on screen and empty: never over a question or permission prompt, never into a plain
// shell, never on top of something a person is typing. Until then they wait, across restarts.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

FAM_EVAL_MS      :: 250   // output: read the status at most this often
FAM_WORKING_MS   :: 1_000 // an agent working in silence
FAM_TYPING_MS    :: 3_000 // a person typed this recently: wait
FAM_SUBMIT_MS    :: 150   // between the paste and Return: agents drop a Return glued to a paste
FAM_VERIFY_MS    :: 1_000 // Return didn't take (the text is still in the prompt): press it once more
FAM_EXPECT_MS    :: 5_000 // after a message, the agent counts as busy until it starts or this passes
FAM_INDEX_MS     :: 2_000
FAM_INBOX_MAX    :: 32
FAM_MESSAGE_MAX  :: 12 * 1024
FAM_CLOSED_KEEP  :: 32

Dterm_Msg :: struct {
	text:   string,
	from:   string, // session id of the sender, "" when unknown
	auto:   bool,   // a child's last reply, sent by Diri: waits until the agent is idle
	pasted: bool,   // in the prompt, Return not pressed yet
}

Dterm_Fam :: struct {
	parent:    string,
	title:     string,
	active_at: i64, // last message or command sent, or last finished turn (unix seconds)
	opened:    bool, // opened through the tools, not from the app
	status:    Term_Status,
	blocked:   bool, // a question or permission prompt is open
	due_ms:    i64,  // next status read (0 = none)
	index_ms:  i64,  // next index write for active_at (0 = none)
	typed_ms:  i64,  // last key a person pressed here
	draft:     int,  // keys typed since the last Return (estimate)
	sent_ms:   i64,  // last message delivered; cleared once the agent is seen working
	verify_ms: i64,
	step_ms:   i64,  // when the pasted message gets its Return
	trust_ms:  i64,  // next key of the folder question's answer (term_trust.odin)
	trust_keys: int,
	keyed:     bool, // a person has typed here
	inbox:     [dynamic]Dterm_Msg,
}

Fam_Row :: struct {
	id, parent, agent, title, project, cwd: string,
	status:    Term_Status,
	active_at: i64,
}

@(private = "file")
Fam_Call :: struct {
	line:      string,
	reply:     string,
	done:      sync.Sema,
	abandoned: bool,
}

@(private = "file")
Fam_Service :: struct {
	mu:     sync.Mutex,
	rows:   [dynamic]Fam_Row,
	event:  string, // {"ev":"terms",...}
	gen:    u32,
	calls:  [dynamic]^Fam_Call,
	closed: [dynamic]string, // ended through the tools: the app drops their rows instead of reconnecting
	dirty:  bool,            // terminal thread only
	base:   i64,
	working: i32,            // agents working in a terminal, counted by the terminal thread (keep_awake.odin)
}

@(private = "file")
g_fam: Fam_Service

// ── Life cycle (called by dterm_daemon.odin) ─────────────────────────────────

fam_destroy :: proc(t: ^Dterm) {
	delete(t.fam.parent)
	delete(t.fam.title)
	for &m in t.fam.inbox do fam_msg_destroy(&m)
	delete(t.fam.inbox)
	t.fam = {}
	g_fam.dirty = true
}

@(private = "file")
fam_msg_destroy :: proc(m: ^Dterm_Msg) {
	delete(m.text)
	delete(m.from)
}

@(private = "file")
fam_set :: proc(dst: ^string, v: string) {
	if dst^ == v do return
	old := dst^ // `v` may point into it
	dst^ = strings.clone(v)
	delete(old)
}

fam_created :: proc(t: ^Dterm) {
	if t.fam.active_at == 0 do t.fam.active_at = t.created
	t.fam.due_ms = dterm_now_ms() + FAM_EVAL_MS
	g_fam.dirty = true
}

// Extra fields of a terminal in index.json.
fam_write_index :: proc(sb: ^strings.Builder, t: ^Dterm) {
	f := &t.fam
	f.index_ms = 0
	strings.write_string(sb, `,"parent":`)
	json_write_str(sb, f.parent)
	strings.write_string(sb, `,"label":`)
	json_write_str(sb, f.title)
	fmt.sbprintf(sb, `,"active_at":%d,"opened":%v,"draft":%d,"inbox":[`, f.active_at, f.opened, f.draft)
	for m, i in f.inbox {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"text":`)
		json_write_str(sb, m.text)
		strings.write_string(sb, `,"from":`)
		json_write_str(sb, m.from)
		fmt.sbprintf(sb, `,"auto":%v,"pasted":%v}`, m.auto, m.pasted)
	}
	strings.write_byte(sb, ']')
}

fam_load :: proc(t: ^Dterm, o: json.Object, adopting: bool) {
	f := &t.fam
	f.parent = strings.clone(json_obj_str(o, "parent", ""))
	f.title = strings.clone(json_obj_str(o, "label", ""))
	f.active_at = json_obj_i64(o, "active_at", 0)
	f.opened = json_obj_bool(o, "opened", false)
	if adopting do f.draft = json_obj_int(o, "draft", 0)
	arr, _ := o["inbox"].(json.Array)
	for v in arr {
		m := v.(json.Object) or_continue
		append(&f.inbox, Dterm_Msg{
			text   = strings.clone(json_obj_str(m, "text", "")),
			from   = strings.clone(json_obj_str(m, "from", "")),
			auto   = json_obj_bool(m, "auto", false),
			pasted = adopting && json_obj_bool(m, "pasted", false), // a restarted agent has an empty prompt
		})
	}
	if f.active_at == 0 { // saved by a build that didn't track it: when the conversation was last written
		f.active_at = t.created
		if t.agent == .Claude && len(t.resume) > 0 do f.active_at = max(f.active_at, fam_claude_written_at(t.resume))
	}
	if adopting {
		f.due_ms = dterm_now_ms() + FAM_EVAL_MS
		if len(f.inbox) > 0 && f.inbox[0].pasted do f.step_ms = f.due_ms
	}
}

// Modification time of a Claude conversation file (its contents are not read). 0 = none.
@(private = "file")
fam_claude_written_at :: proc(id: string) -> i64 {
	root := fmt.tprintf("%s/.claude/projects", os.get_env("HOME", context.temp_allocator))
	ents, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err != nil do return 0
	for e in ents {
		if e.type != .Directory do continue
		if st, serr := os.stat(fmt.tprintf("%s/%s/%s.jsonl", root, e.name, id), context.temp_allocator); serr == nil {
			return time.to_unix_seconds(st.modification_time)
		}
	}
	return 0
}

// Terminals ended through the tools, for an app that wasn't running then.
fam_write_dropped :: proc(sb: ^strings.Builder) {
	strings.write_string(sb, `,"dropped":[`)
	for c, i in g_fam.closed {
		if i > 0 do strings.write_byte(sb, ',')
		json_write_str(sb, c)
	}
	strings.write_byte(sb, ']')
}

fam_load_dropped :: proc(root: json.Object) {
	arr, _ := root["dropped"].(json.Array)
	for v in arr do if s, ok := v.(json.String); ok && len(s) > 0 do append(&g_fam.closed, strings.clone(s))
}

// Ends a terminal for good. The app drops its row, now or at its next launch.
fam_close :: proc(t: ^Dterm) {
	if len(g_fam.closed) >= FAM_CLOSED_KEEP {
		delete(g_fam.closed[0])
		ordered_remove(&g_fam.closed, 0)
	}
	append(&g_fam.closed, strings.clone(t.id))
	g_fam.dirty = true
	g_dterm.index_dirty = true
	dterm_int_end(t)
}

fam_service_start :: proc() {
	_ = term_home_dir() // cached before the terminal thread reads it
	g_fam.base = dterm_now_ms()
	g_fam.dirty = true
}

// Terminal thread gone: nothing is published any more.
fam_service_stop :: proc() {
	sync.mutex_lock(&g_fam.mu)
	defer sync.mutex_unlock(&g_fam.mu)
	fam_rows_free()
	delete(g_fam.event)
	g_fam.event = ""
	g_fam.gen += 1
	for c in g_fam.closed do delete(c)
	delete(g_fam.closed)
	g_fam.closed = {}
	for c in g_fam.calls do sync.sema_post(&c.done)
	delete(g_fam.calls)
	g_fam.calls = {}
}

fam_was_closed :: proc(id: string) -> bool {
	for c in g_fam.closed do if c == id do return true
	return false
}

fam_closed_count :: proc() -> int {return len(g_fam.closed)}

fam_closed_copy :: proc(out: ^[dynamic]string) {
	for c in g_fam.closed do append(out, strings.clone(c))
}

// ── Events from the terminal ─────────────────────────────────────────────────

fam_on_output :: proc(t: ^Dterm) {
	if t.fam.due_ms == 0 do t.fam.due_ms = dterm_now_ms() + FAM_EVAL_MS
}

@(private = "file")
fam_touch :: proc(t: ^Dterm) {
	now := diri_now_unix()
	if t.fam.active_at == now do return
	t.fam.active_at = now
	if t.fam.index_ms == 0 do t.fam.index_ms = dterm_now_ms() + FAM_INDEX_MS
	g_fam.dirty = true
}

// Keys, pastes and clicks from the app.
fam_on_input :: proc(t: ^Dterm, payload: []u8) {
	s := string(payload)
	for p in ([]string{"\x1b[<", "\x1b[M", "\x1b[I", "\x1b[O"}) do if strings.has_prefix(s, p) do return // mouse, focus
	f := &t.fam
	now := dterm_now_ms()
	t.ts.inj.typed = true
	f.keyed = true
	f.typed_ms = now
	term_reducer_on_user_input(t.ts)
	if f.status == .Done do g_fam.dirty = true
	if fam_input_submits(s) {
		f.draft = 0
		f.typed_ms = 0
		fam_touch(t)
	} else {
		f.draft = fam_draft_after(f.draft, s)
	}
	if f.due_ms == 0 do f.due_ms = now + FAM_EVAL_MS
}

// Return outside a paste. A paste may hold line breaks of its own.
fam_input_submits :: proc(s: string) -> bool {
	if i := strings.last_index(s, "\x1b[201~"); i >= 0 do return strings.contains(s[i:], "\r")
	if strings.has_prefix(s, "\x1b[200~") do return false
	return strings.contains(s, "\r")
}

// Keys waiting in the prompt after `s`. ^C and ^U empty it, Up recalls an earlier message.
fam_draft_after :: proc(draft: int, s: string) -> int {
	if strings.has_prefix(s, "\x1b[200~") do return draft + 1
	switch s {
	case "\x03", "\x15": return 0
	case "\x7f", "\x08": return max(0, draft - 1)
	case "\x1b[A", "\x1bOA": return draft + 1
	}
	if len(s) > 0 && s[0] == 0x1b do return draft
	n := draft
	for r in s do if r >= ' ' && r != 0x7f do n += 1
	return n
}

// The foreground program, as the daemon just read it.
fam_on_fg :: proc(t: ^Dterm, pid: i32, exe: string, argv: []string, cwd: string) {
	if !remote_fg_apply(t.ts, pid, exe, argv, cwd, fam_sec(dterm_now_ms())) do return
	t.ts.fg_proc_len = copy(t.ts.fg_proc_buf[:], term_fg_program(t.ts))
	if t.fam.due_ms == 0 do t.fam.due_ms = dterm_now_ms()
}

// The agent failed right away with Diri's arguments (term_inject.odin): once more without.
fam_retry_plain :: proc(t: ^Dterm) -> bool {
	cwd := strings.clone(dterm_live_cwd(t), context.temp_allocator)
	if !term_inject_retry_prepare(t.ts) do return false
	fam_new_process(t)
	return dterm_int_spawn(t, cwd)
}

// Another program runs in the terminal now: text typed into the last one's prompt went with it, so
// a message that had no Return yet is still to be delivered.
fam_new_process :: proc(t: ^Dterm) {
	f := &t.fam
	for &m in f.inbox do m.pasted = false
	f.step_ms, f.verify_ms, f.draft = 0, 0, 0
	f.due_ms = dterm_now_ms() + FAM_EVAL_MS
}

// ── Status ───────────────────────────────────────────────────────────────────

fam_sec :: proc(ms: i64) -> f64 {
	return f64(ms - g_fam.base) / 1000.0 + 1
}

// The agent this terminal talks to: the one it was started with, or one started by hand in its
// shell. .Shell when a message would reach a shell prompt.
fam_agent :: proc(t: ^Dterm) -> Tui_Agent_Kind {
	if t.agent != .Shell && t.agent != .Generic do return t.agent
	if t.ts != nil && t.ts.tn.valid do return t.ts.tn.prog.agent
	return .Shell
}

fam_eval :: proc(t: ^Dterm, now: i64) {
	f := &t.fam
	ts := t.ts
	if ts == nil do return
	prev := f.status
	prev_blocked := f.blocked
	if !t.running {
		f.status, f.blocked = .Idle, false
	} else {
		sec := fam_sec(now)
		if t.out_ms > 0 do ts.last_output_sec = fam_sec(t.out_ms)
		ts.dirty = true
		notified := ts.has_unread_notify // a notification is not a question: the screen decides
		ts.has_unread_notify = false
		term_update_agent_and_status(ts, sec)
		ts.dirty = false
		ts.has_unread_notify = notified
		f.status = ts.status
		f.blocked = ts.status == .Needs_Attention
		if fam_answer_trust(t, now) {
			f.status, f.blocked = .Idle, false
		} else if a := fam_agent(t); !f.blocked && len(f.inbox) > 0 && !f.inbox[0].pasted && (a == .Claude || a == .Codex) && fam_prompt_state(ts, f.draft) == .Menu {
			f.status, f.blocked = .Needs_Attention, true // its message waits behind a question
		}
		if f.status == .Working {
			f.sent_ms = 0
			f.draft = prev == .Working ? f.draft : 0
		}
	}
	if prev == .Working && f.status != .Working {
		fam_touch(t)
		dterm_conversation_update(t) // term_conversation.odin
	}
	title := fam_label(t)
	if len(title) > 0 && title != f.title {
		fam_set(&f.title, title)
		g_fam.dirty = true
	}
	if f.status != prev || f.blocked != prev_blocked do g_fam.dirty = true
	if f.status != prev do phone_term_status(t) // phone_term.odin
	if f.sent_ms > 0 && now - f.sent_ms > FAM_EXPECT_MS {
		f.sent_ms = 0
		g_fam.dirty = true
	}
}

// What the app's row says for it.
@(private = "file")
fam_label :: proc(t: ^Dterm) -> string {
	osc := term_osc_title(t.ts)
	agent := fam_agent(t)
	if !t.ts.tn.valid && agent == .Shell do return ""
	p := t.ts.tn.prog
	if agent != .Shell {
		p.agent = agent
		p.at_shell = false
		if p.name_len == 0 || p.agent != t.ts.tn.prog.agent do p.name_len = copy(p.name_buf[:], string(term_manifest_binary(agent)))
	}
	lbl := term_label_compose(&p, osc, dterm_live_cwd(t), term_home_dir())
	n := min(len(lbl), 120)
	for n > 0 && !utf8.valid_string(lbl[:n]) do n -= 1
	return strings.clone(lbl[:n], context.temp_allocator)
}

fam_busy :: proc(t: ^Dterm) -> bool {
	return t.running && (t.fam.status == .Working || t.fam.sent_ms > 0 || len(t.fam.inbox) > 0)
}

// ── Messages ─────────────────────────────────────────────────────────────────

Fam_Prompt :: enum u8 {
	None,  // not on screen (starting, a full-screen viewer)
	Menu,  // a list to choose from
	Draft, // text in it
	Empty,
}

// Claude's and Codex's prompt: the last row starting with ❯ or ›. Their menus mark the chosen
// option with the same sign. Dim or gray text is the placeholder, not something typed.
fam_prompt_state :: proc(ts: ^Term_Session, draft: int) -> Fam_Prompt {
	sc := term_active_screen(ts)
	for y := sc.rows - 1; y >= 0; y -= 1 {
		row := sc.cells[y * sc.cols:(y + 1) * sc.cols]
		x := 0
		for x < len(row) && (row[x].ch == ' ' || row[x].ch == 0 || row[x].ch == '│' || row[x].ch == '┃') do x += 1
		if x >= len(row) || (row[x].ch != '❯' && row[x].ch != '›') do continue
		x += 1
		digits := 0
		seen, solid, gray := 0, 0, 0
		in_number := true
		for c in row[x:] {
			if c.ch == ' ' || c.ch == '\u00a0' || c.ch == 0 || c.ch == '│' || c.ch == '┃' || c.wide_cont do continue // Claude pads its empty prompt with U+00A0
			seen += 1
			if in_number {
				if c.ch >= '0' && c.ch <= '9' {
					digits += 1
				} else {
					if digits > 0 && (c.ch == '.' || c.ch == ')') do return .Menu
					in_number = false
				}
			}
			st := term_cell_attrs(ts, c)
			if st.flags & (TERM_FLAG_DIM | TERM_FLAG_INVERSE) != 0 do continue
			if fam_is_gray(st) {
				gray += 1
			} else {
				solid += 1
			}
		}
		if seen == 0 || (solid == 0 && gray == 0) do return .Empty
		if solid == 0 && draft == 0 do return .Empty
		return .Draft
	}
	return .None
}

@(private = "file")
fam_is_gray :: proc(st: Term_Style) -> bool {
	if st.flags & TERM_FLAG_FG_CUSTOM == 0 do return false
	r, g, b := int(st.fg >> 16 & 0xff), int(st.fg >> 8 & 0xff), int(st.fg & 0xff)
	hi, lo := max(r, g, b), min(r, g, b)
	return hi - lo <= 24 && hi >= 0x48 && hi <= 0xc0
}

// Whether the first message can go in now; `why` says what it waits for, `again_ms` when to look
// again if nothing changes on screen.
@(private = "file")
fam_ready :: proc(t: ^Dterm, m: ^Dterm_Msg, now: i64) -> (ok: bool, why: string, again_ms: i64) {
	f := &t.fam
	if !t.running do return false, "it isn't running; it starts again when its tab is shown", 0
	agent := fam_agent(t)
	if agent == .Shell || agent == .Generic do return false, "no agent is running in it", 0
	if f.blocked do return false, "a question or permission prompt is open", 0
	if f.typed_ms > 0 && now - f.typed_ms < FAM_TYPING_MS do return false, "someone is typing in it", f.typed_ms + FAM_TYPING_MS
	if agent == .Claude || agent == .Codex {
		switch fam_prompt_state(t.ts, f.draft) {
		case .None:  return false, "its prompt isn't on screen yet", 0
		case .Menu:  return false, "a question or permission prompt is open", 0
		case .Draft: return false, "there is unsent text in its prompt", 0
		case .Empty:
		}
		if m.auto && (f.status == .Working || f.sent_ms > 0) do return false, "it is working", f.sent_ms > 0 ? f.sent_ms + FAM_EXPECT_MS : 0
		return true, "", 0
	}
	if f.status == .Working || f.sent_ms > 0 do return false, "it is working", f.sent_ms > 0 ? f.sent_ms + FAM_EXPECT_MS : 0
	if f.draft > 0 do return false, "there is unsent text in its prompt", 0
	if t.out_ms == 0 || t.ts.content_seq == 0 do return false, "it is still starting", 0
	if now - t.out_ms < 1_000 do return false, "it is still starting", t.out_ms + 1_000
	return true, "", 0
}

fam_type :: proc(t: ^Dterm, s: string) {
	append(&t.tin, ..transmute([]u8)s)
	dterm_int_flush_input(t)
}

// Moves the first message along. Returns what it waits for ("" = it went in).
@(private = "file")
fam_step :: proc(t: ^Dterm, now: i64) -> (why: string) {
	f := &t.fam
	if f.verify_ms > 0 && now >= f.verify_ms {
		f.verify_ms = 0
		agent := fam_agent(t)
		if (agent == .Claude || agent == .Codex) && !f.blocked && f.status != .Working && f.typed_ms == 0 && fam_prompt_state(t.ts, 1) == .Draft do fam_type(t, "\r")
	}
	if len(f.inbox) == 0 do return ""
	m := &f.inbox[0]
	if !m.pasted {
		ok, reason, again := fam_ready(t, m, now)
		if !ok {
			if again > 0 do f.due_ms = f.due_ms == 0 ? again : min(f.due_ms, again)
			return reason
		}
		if t.ts.bracketed_paste {
			fam_type(t, fmt.tprintf("\x1b[200~%s\x1b[201~", m.text))
		} else { // without it every line break would be a Return
			one, _ := strings.replace_all(m.text, "\n", " ", context.temp_allocator)
			fam_type(t, one)
		}
		m.pasted = true
		f.step_ms = now + FAM_SUBMIT_MS
		g_dterm.index_dirty = true
		return ""
	}
	if now < f.step_ms do return ""
	if fam_agent(t) == .Shell && t.ts.tn.valid { // it quit in between: Return would go to the shell
		fam_new_process(t)
		return "no agent is running in it"
	}
	if !t.running || f.blocked do return "a question or permission prompt is open"
	if a := fam_agent(t); (a == .Claude || a == .Codex) && fam_prompt_state(t.ts, 1) == .Menu do return "a question or permission prompt is open"
	fam_type(t, "\r")
	fam_msg_destroy(m)
	ordered_remove(&f.inbox, 0)
	f.step_ms = 0
	f.draft = 0
	f.typed_ms = 0
	f.sent_ms = now
	f.verify_ms = now + FAM_VERIFY_MS
	f.due_ms = now + FAM_EVAL_MS
	t.ts.inj.typed = true
	fam_touch(t)
	g_dterm.index_dirty = true
	g_fam.dirty = true
	return ""
}

// diri_send_keys: names to the bytes a keyboard sends. Anything else is typed as it is, without
// control characters. `app_cursor`: the program asked for application cursor keys (DECCKM).
FAM_KEYS_MAX :: 64

fam_keys_bytes :: proc(keys: []string, app_cursor: bool) -> (out: string, err: string) {
	if len(keys) == 0 do return "", "no keys"
	if len(keys) > FAM_KEYS_MAX do return "", fmt.tprintf("at most %d keys at once", FAM_KEYS_MAX)
	sb := strings.builder_make(context.temp_allocator)
	arrow :: proc(sb: ^strings.Builder, app: bool, c: u8) {
		strings.write_string(sb, app ? "\x1bO" : "\x1b[")
		strings.write_byte(sb, c)
	}
	for raw in keys {
		k := strings.to_lower(strings.trim_space(raw), context.temp_allocator)
		switch k {
		case "enter", "return": strings.write_byte(&sb, '\r')
		case "esc", "escape":   strings.write_byte(&sb, 0x1b)
		case "tab":             strings.write_byte(&sb, '\t')
		case "shift-tab", "backtab": strings.write_string(&sb, "\x1b[Z")
		case "space":           strings.write_byte(&sb, ' ')
		case "backspace":       strings.write_byte(&sb, 0x7f)
		case "up":              arrow(&sb, app_cursor, 'A')
		case "down":            arrow(&sb, app_cursor, 'B')
		case "right":           arrow(&sb, app_cursor, 'C')
		case "left":            arrow(&sb, app_cursor, 'D')
		case "home":            arrow(&sb, app_cursor, 'H')
		case "end":             arrow(&sb, app_cursor, 'F')
		case "pageup":          strings.write_string(&sb, "\x1b[5~")
		case "pagedown":        strings.write_string(&sb, "\x1b[6~")
		case:
			if (strings.has_prefix(k, "ctrl-") || strings.has_prefix(k, "ctrl+")) && len(k) == 6 && k[5] >= 'a' && k[5] <= 'z' {
				strings.write_byte(&sb, k[5] - 'a' + 1)
				continue
			}
			if len(raw) == 0 do return "", "an empty key"
			if len(raw) > 4000 do return "", "text keys are at most 4000 bytes"
			for r in raw {
				if r < ' ' || (r >= 0x7f && r < 0xa0) do return "", fmt.tprintf("%q has a control character; name it instead (enter, esc, ctrl-c, ...)", raw)
			}
			strings.write_string(&sb, raw)
		}
	}
	return strings.to_string(sb), ""
}

// Plain text an agent's prompt can take: no control characters, a bounded length.
fam_clean_message :: proc(s: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for r in s {
		if strings.builder_len(sb) >= FAM_MESSAGE_MAX {
			strings.write_string(&sb, "\n… (cut here; read the rest with diri_read_session)")
			break
		}
		if r == '\r' do continue
		if (r < ' ' && r != '\n' && r != '\t') || (r >= 0x7f && r < 0xa0) do continue
		strings.write_rune(&sb, r)
	}
	return strings.trim_space(strings.to_string(sb))
}

// How a message from another session reads in the agent's prompt.
Fam_Message_Kind :: enum {
	Message,
	First,    // opens a session: says how to report back
	Finished, // a child's last reply
	Report,
	Reply,    // the parent's answer to what a child asked
}

fam_frame_message :: proc(kind: Fam_Message_Kind, title, id, text: string, status := "") -> string {
	if len(id) == 0 do return text
	name := len(title) > 0 ? title : "Untitled"
	switch kind {
	case .Message:  return fmt.tprintf("Message from \"%s\" (Diri session %s):\n\n%s", name, id, text)
	case .First:    return fmt.tprintf("Message from \"%s\" (Diri session %s):\n\n%s\n\nWhen you are done, send the result back with diri_report_to_parent.", name, id, text)
	case .Finished: return fmt.tprintf("\"%s\" (Diri session %s) finished:\n\n%s", name, id, text)
	case .Report:   return fmt.tprintf("Report from \"%s\" (Diri session %s), %s:\n\n%s", name, id, len(status) > 0 ? status : "update", text)
	case .Reply:    return fmt.tprintf("\"%s\" (Diri session %s) replied:\n\n%s", name, id, text)
	}
	return text
}

// ── Loop hooks ───────────────────────────────────────────────────────────────

// When this terminal next needs the loop, 0 = only when something happens.
fam_due :: proc(t: ^Dterm) -> i64 {
	f := &t.fam
	due: i64 = 0
	for d in ([]i64{f.due_ms, f.index_ms, f.step_ms, f.verify_ms}) do if d > 0 && (due == 0 || d < due) do due = d
	return due
}

fam_tick :: proc(t: ^Dterm, now: i64) {
	f := &t.fam
	if f.index_ms > 0 && now >= f.index_ms {
		f.index_ms = 0
		g_dterm.index_dirty = true
	}
	stepping := (f.step_ms > 0 && now >= f.step_ms) || (f.verify_ms > 0 && now >= f.verify_ms)
	if !stepping && !(f.due_ms > 0 && now >= f.due_ms) do return
	f.due_ms = 0
	fam_eval(t, now)
	_ = fam_step(t, now)
	if len(f.inbox) > 0 && f.inbox[0].pasted && now >= f.step_ms { // a question opened before Return
		f.step_ms = 0
		f.due_ms = now + FAM_WORKING_MS
	}
	if f.due_ms == 0 && t.running && (f.status == .Working || f.blocked || f.sent_ms > 0) && fam_settles(t) do f.due_ms = now + FAM_WORKING_MS
}

// A working agent is read again without output: its "done" needs a second look. A shell's program
// reports its end through output or the prompt coming back.
@(private = "file")
fam_settles :: proc(t: ^Dterm) -> bool {
	return fam_agent(t) != .Shell
}

// Requests from the daemon's main thread, then the published list. Once per loop turn.
fam_pump :: proc() {
	calls: [dynamic]^Fam_Call
	calls.allocator = context.temp_allocator
	sync.mutex_lock(&g_fam.mu)
	for c in g_fam.calls do append(&calls, c)
	clear(&g_fam.calls)
	sync.mutex_unlock(&g_fam.mu)
	for c in calls {
		reply := ""
		if v, err := json.parse(transmute([]u8)c.line, allocator = context.temp_allocator); err == .None {
			if o, ok := v.(json.Object); ok do reply = fam_request(o)
		}
		fam_publish() // the caller sees its own change
		sync.mutex_lock(&g_fam.mu)
		if c.abandoned {
			sync.mutex_unlock(&g_fam.mu)
			fam_call_free(c)
			continue
		}
		c.reply = strings.clone(reply)
		sync.sema_post(&c.done)
		sync.mutex_unlock(&g_fam.mu)
	}
	if g_dterm.index_dirty do g_fam.dirty = true
	fam_publish()
	working: i32
	for t in g_dterm.terms do if !t.closed && t.running && t.fam.status == .Working && fam_settles(t) do working += 1
	sync.atomic_store(&g_fam.working, working)
}

// Agents working in a terminal (not a shell's own program), from any thread.
fam_working_agents :: proc() -> int {
	return int(sync.atomic_load(&g_fam.working))
}

@(private = "file")
fam_call_free :: proc(c: ^Fam_Call) {
	delete(c.line)
	delete(c.reply)
	free(c)
}

@(private = "file")
fam_rows_free :: proc() {
	for r in g_fam.rows {
		for s in ([]string{r.id, r.parent, r.agent, r.title, r.project, r.cwd}) do delete(s)
	}
	delete(g_fam.rows)
	g_fam.rows = {}
}

fam_project :: proc(t: ^Dterm) -> string {
	v, err := json.parse(transmute([]u8)t.meta, allocator = context.temp_allocator)
	if err != .None do return ""
	o, _ := v.(json.Object)
	return json_obj_str(o, "project", "")
}

// The name the person gave the terminal (session_rename.odin), "" when there is none.
fam_named :: proc(t: ^Dterm) -> string {
	if !strings.contains(t.meta, `"named":true`) do return ""
	v, err := json.parse(transmute([]u8)t.meta, allocator = context.temp_allocator)
	if err != .None do return ""
	o, _ := v.(json.Object)
	return json_obj_bool(o, "named", false) ? json_obj_str(o, "title", "") : ""
}

fam_title :: proc(t: ^Dterm) -> string {
	if n := fam_named(t); len(n) > 0 do return n
	if len(t.fam.title) > 0 do return t.fam.title
	v, err := json.parse(transmute([]u8)t.meta, allocator = context.temp_allocator)
	if err == .None {
		o, _ := v.(json.Object)
		if s := json_obj_str(o, "title", ""); len(s) > 0 do return s
	}
	return tui_agent_display_name(t.agent)
}

fam_status_name :: proc(t: ^Dterm) -> string {
	if !t.running do return t.exited ? "ended" : "stopped"
	if t.fam.blocked do return "needs_input"
	#partial switch t.fam.status {
	case .Working: return "working"
	case .Done:    return "done"
	}
	return "idle"
}

// The session fields of a terminal in term_list and the "terms" event.
fam_write_fields :: proc(sb: ^strings.Builder, t: ^Dterm) {
	a := fam_agent(t)
	strings.write_string(sb, `,"parent":`)
	json_write_str(sb, t.fam.parent)
	strings.write_string(sb, `,"program":`)
	json_write_str(sb, fmt.tprint(a))
	strings.write_string(sb, `,"title":`)
	json_write_str(sb, fam_title(t))
	fmt.sbprintf(sb, `,"named":%v`, len(fam_named(t)) > 0)
	strings.write_string(sb, `,"project":`)
	json_write_str(sb, fam_project(t))
	strings.write_string(sb, `,"status":`)
	json_write_str(sb, fam_status_name(t))
	fmt.sbprintf(sb, `,"active_at":%d,"created":%d,"busy":%v,"queued":%d`, t.fam.active_at, t.created, fam_busy(t), len(t.fam.inbox))
}

@(private = "file")
fam_publish :: proc() {
	if !g_fam.dirty do return
	g_fam.dirty = false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"terms","terms":[`)
	n := 0
	for t in g_dterm.terms {
		if t.closed do continue
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, t.id)
		strings.write_string(&sb, `,"agent":`)
		json_write_str(&sb, fmt.tprint(t.agent))
		strings.write_string(&sb, `,"cwd":`)
		json_write_str(&sb, dterm_live_cwd(t))
		strings.write_string(&sb, `,"resume":`)
		json_write_str(&sb, t.resume)
		fam_write_fields(&sb, t)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `],"closed":[`)
	for c, i in g_fam.closed {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, c)
	}
	strings.write_string(&sb, "]}")
	ev := strings.to_string(sb)

	sync.mutex_lock(&g_fam.mu)
	defer sync.mutex_unlock(&g_fam.mu)
	if ev == g_fam.event do return
	delete(g_fam.event)
	g_fam.event = strings.clone(ev)
	g_fam.gen += 1
	fam_rows_free()
	for t in g_dterm.terms {
		if t.closed do continue
		append(&g_fam.rows, Fam_Row{
			id        = strings.clone(t.id),
			parent    = strings.clone(t.fam.parent),
			agent     = fmt.aprint(fam_agent(t)),
			title     = strings.clone(fam_title(t)),
			project   = strings.clone(fam_project(t)),
			cwd       = strings.clone(dterm_live_cwd(t)),
			status    = t.fam.status,
			active_at = t.fam.active_at,
		})
	}
}

// ── From other threads ───────────────────────────────────────────────────────

// What a terminal's row says changed outside this file: publish it again.
fam_touch :: proc() {
	g_fam.dirty = true
}

fam_gen :: proc() -> u32 {
	return sync.atomic_load(&g_fam.gen)
}

// The "terms" event, "" when no terminal service runs.
fam_published :: proc(allocator := context.temp_allocator) -> string {
	sync.mutex_lock(&g_fam.mu)
	defer sync.mutex_unlock(&g_fam.mu)
	return strings.clone(g_fam.event, allocator)
}

// A terminal as last published (strings in the temp allocator).
fam_row :: proc(id: string) -> (r: Fam_Row, ok: bool) {
	if len(id) == 0 do return
	sync.mutex_lock(&g_fam.mu)
	defer sync.mutex_unlock(&g_fam.mu)
	for x in g_fam.rows {
		if x.id != id do continue
		r = x
		for s in ([]^string{&r.id, &r.parent, &r.agent, &r.title, &r.project, &r.cwd}) do s^ = strings.clone(s^, context.temp_allocator)
		return r, true
	}
	return
}

// Runs a request on the terminal thread and returns its reply (temp allocator); "" when there is no
// terminal service or it didn't answer within 3 s.
fam_call :: proc(line: string) -> string {
	if !g_dterm.started || g_dterm.park do return ""
	heap := runtime.heap_allocator()
	c := new(Fam_Call, heap)
	c.line = strings.clone(line, heap)
	sync.mutex_lock(&g_fam.mu)
	{
		context.allocator = heap
		append(&g_fam.calls, c)
	}
	sync.mutex_unlock(&g_fam.mu)
	dterm_int_wake()
	got := sync.sema_wait_with_timeout(&c.done, 3 * time.Second)
	sync.mutex_lock(&g_fam.mu)
	if !got && len(c.reply) == 0 {
		for x, i in g_fam.calls do if x == c { // never picked up
			ordered_remove(&g_fam.calls, i)
			sync.mutex_unlock(&g_fam.mu)
			context.allocator = heap
			fam_call_free(c)
			return ""
		}
		c.abandoned = true
		sync.mutex_unlock(&g_fam.mu)
		return ""
	}
	sync.mutex_unlock(&g_fam.mu)
	out := strings.clone(c.reply, context.temp_allocator)
	context.allocator = heap
	fam_call_free(c)
	return out
}

// ── Requests (terminal thread) ───────────────────────────────────────────────

@(private = "file")
fam_err :: proc(msg: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ok":false,"error":`)
	json_write_str(&sb, msg)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
fam_queue :: proc(t: ^Dterm, text, from: string, auto: bool) -> bool {
	if len(t.fam.inbox) >= FAM_INBOX_MAX do return false
	append(&t.fam.inbox, Dterm_Msg{text = strings.clone(fam_clean_message(text)), from = strings.clone(from), auto = auto})
	g_dterm.index_dirty = true
	g_fam.dirty = true
	return true
}

fam_request :: proc(o: json.Object) -> string {
	id := json_obj_str(o, "id", "")
	switch json_obj_str(o, "op", "") {
	case "term_open":
		agent := dterm_agent_from_name(json_obj_str(o, "agent", "Shell"))
		prompt := json_obj_str(o, "prompt", "")
		if len(prompt) > 0 && agent == .Shell do return fam_err("a plain terminal can't take a prompt; open an agent instead")
		buf: [24]u8
		nid := dterm_new_id(buf[:])
		t_model := json_obj_str(o, "model_id", "")
		t_eff, _ := effort_parse(json_obj_str(o, "effort", ""))
		t_extra := json_obj_str(o, "extra_args", "")
		t, why := dterm_int_create(nid, agent, json_obj_str(o, "cwd", ""), json_obj_str(o, "meta", ""), model_id = t_model, effort = t_eff, extra_args = t_extra)
		if t == nil do return fam_err(why)
		t.fam.opened = true
		t.fam.parent = strings.clone(json_obj_str(o, "parent", ""))
		if len(prompt) > 0 do _ = fam_queue(t, prompt, t.fam.parent, false)
		return fmt.tprintf(`{{"ok":true,"id":"%s"}}`, t.id)

	case "term_send":
		t := dterm_int_find(id)
		if t == nil || t.closed do return fam_err("no such terminal")
		now := dterm_now_ms()
		fam_eval(t, now)
		if a := fam_agent(t); t.running && (a == .Shell || a == .Generic) do return fam_err("no agent is running in this terminal, so there is nobody to read the message")
		if len(strings.trim_space(json_obj_str(o, "text", ""))) == 0 do return fam_err("the message is empty")
		first := len(t.fam.inbox) == 0
		if !fam_queue(t, json_obj_str(o, "text", ""), json_obj_str(o, "from", ""), json_obj_bool(o, "auto", false)) do return fam_err("too many messages are already waiting for this terminal")
		why := first ? fam_step(t, now) : "earlier messages are waiting"
		if t.fam.due_ms == 0 && t.running do t.fam.due_ms = now + FAM_EVAL_MS
		if len(why) == 0 do return `{"ok":true,"delivery":"sent"}`
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ok":true,"delivery":"queued","waiting_for":`)
		json_write_str(&sb, why)
		strings.write_byte(&sb, '}')
		return strings.to_string(sb)

	case "term_keys": // diri_send_keys: a keyboard, for prompts a message can't answer
		t := dterm_int_find(id)
		if t == nil || t.closed do return fam_err("no such terminal")
		if !t.running do return fam_err("nothing is running in this terminal")
		keys := make([dynamic]string, 0, 8, context.temp_allocator)
		if ka, is_a := o["keys"].(json.Array); is_a {
			for k in ka do if ks, is_s := k.(json.String); is_s do append(&keys, string(ks))
		}
		bytes, err := fam_keys_bytes(keys[:], t.ts.app_cursor_keys)
		if len(err) > 0 do return fam_err(err)
		fam_type(t, bytes)
		now := dterm_now_ms()
		t.fam.due_ms = now + FAM_EVAL_MS // a closed prompt lets waiting messages go
		g_dterm.index_dirty = true
		return fmt.tprintf(`{{"ok":true,"pressed":%d}`, len(keys))

	case "term_unqueue": // diri_unqueue: a sender takes back what hasn't been typed yet
		t := dterm_int_find(id)
		if t == nil do return fam_err("no such terminal")
		from := json_obj_str(o, "from", "")
		removed, typed := 0, 0
		for i := len(t.fam.inbox) - 1; i >= 0; i -= 1 {
			m := &t.fam.inbox[i]
			if m.from != from do continue
			if m.pasted { // in the prompt already: Return is all that's left
				typed += 1
				continue
			}
			fam_msg_destroy(m)
			ordered_remove(&t.fam.inbox, i)
			removed += 1
		}
		if removed > 0 do g_dterm.index_dirty = true
		return fmt.tprintf(`{{"ok":true,"removed":%d,"typed":%d}`, removed, typed)

	case "term_drop": // the parent already has the child's reply (it waited for it, or read it)
		t := dterm_int_find(id)
		if t == nil do return `{"ok":true}`
		from := json_obj_str(o, "from", "")
		for i := len(t.fam.inbox) - 1; i >= 0; i -= 1 {
			m := &t.fam.inbox[i]
			if !m.auto || m.pasted || m.from != from do continue
			fam_msg_destroy(m)
			ordered_remove(&t.fam.inbox, i)
			g_dterm.index_dirty = true
		}
		return `{"ok":true}`

	case "term_set_parent": // the daemon checked for cycles (term_family.odin)
		t := dterm_int_find(id)
		if t == nil || t.closed do return fam_err("no such terminal")
		fam_set(&t.fam.parent, json_obj_str(o, "parent", ""))
		g_dterm.index_dirty = true
		g_fam.dirty = true
		return `{"ok":true}`

	case "term_meta": // session_rename.odin / dterm_client.odin: a terminal the app isn't attached to
		t := dterm_int_find(id)
		if t == nil do return fam_err("no such terminal")
		if _, has := o["closed"]; has {
			was := t.closed
			t.closed = json_obj_bool(o, "closed", false)
			t.closed_by = t.closed ? i32(json_obj_int(o, "pid", 0)) : 0 // dt_end_abandoned
			if t.closed != was {
				g_dterm.index_dirty = true
				g_fam.dirty = true
				phone_term_changed(t)
			}
			return `{"ok":true}`
		}
		if t.closed do return fam_err("no such terminal")
		if m := json_obj_str(o, "meta", ""); len(m) > 0 do fam_set(&t.meta, m)
		g_dterm.index_dirty = true
		g_fam.dirty = true
		return `{"ok":true}`

	case "term_close":
		t := dterm_int_find(id)
		if t == nil do return fam_err("no such terminal")
		fam_close(t)
		return `{"ok":true}`

	case "term_read":
		t := dterm_int_find(id)
		if t == nil || t.closed do return fam_err("no such terminal")
		fam_eval(t, dterm_now_ms())
		text := fam_tail(t, clamp(json_obj_int(o, "max_chars", 16_000), 256, 131_072))
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ok":true,"id":`)
		json_write_str(&sb, t.id)
		strings.write_string(&sb, `,"cwd":`)
		json_write_str(&sb, dterm_live_cwd(t))
		fam_write_fields(&sb, t)
		if len(t.fam.inbox) > 0 && !t.fam.inbox[0].pasted {
			_, why, _ := fam_ready(t, &t.fam.inbox[0], dterm_now_ms())
			strings.write_string(&sb, `,"waiting_for":`)
			json_write_str(&sb, why)
		}
		strings.write_string(&sb, `,"text":`)
		json_write_str(&sb, text)
		strings.write_byte(&sb, '}')
		return strings.to_string(sb)
	}
	return `{"ev":"error"}`
}

// The end of what the terminal shows: its scrollback and screen, or the full-screen program's screen.
@(private = "file")
fam_tail :: proc(t: ^Dterm, max_chars: int) -> string {
	txt: string
	if t.ts.use_alt {
		txt = strings.join(term_extract_screen_lines(t.ts, &t.ts.alt), "\n", context.temp_allocator)
	} else {
		txt = dterm_plain_text(t.ts, context.temp_allocator)
	}
	txt = strings.trim_right_space(txt)
	if len(txt) <= max_chars do return txt
	cut := len(txt) - max_chars
	for cut < len(txt) && !utf8.rune_start(txt[cut]) do cut += 1
	if nl := strings.index_byte(txt[cut:], '\n'); nl >= 0 && nl < 400 do cut += nl + 1
	return txt[cut:]
}

@(test)
test_fam_keys_bytes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	b, err := fam_keys_bytes({"1", "enter", "esc", "down", "ctrl-c", "shift-tab", "Yes please"}, false)
	testing.expect_value(t, err, "")
	testing.expect_value(t, b, "1\r\x1b\x1b[B\x03\x1b[ZYes please")
	b, _ = fam_keys_bytes({"up", "Home"}, true) // application cursor keys
	testing.expect_value(t, b, "\x1bOA\x1bOH")
	_, err = fam_keys_bytes({"\x1b[A"}, false)
	testing.expect(t, len(err) > 0, "raw control characters must be named")
	_, err = fam_keys_bytes({}, false)
	testing.expect(t, len(err) > 0)
	_, err = fam_keys_bytes({"ctrl-1"}, false)
	testing.expect_value(t, err, "") // not a control name: typed as text
}
