package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

// A chat drawn as a terminal. The shipped phone app knows terminals only, so a chat is given a grid
// it can show, scroll and type into: the conversation, what the agent is doing, a pending approval or
// question with numbered answers, and an input line. Finished lines scroll into the history and stay
// as they were, like a terminal's.
//
// A connection thread copies what changed on the daemon loop, then wraps and colours it itself.

PHONE_CHAT_COLS  :: 52 // a phone's width until it says otherwise (/resize)
PHONE_CHAT_ROWS  :: 30
PHONE_CHAT_BYTES :: 300_000 // the newest part of a long conversation; older turns are on the Mac
PHONE_DRAFT_MAX  :: 64 * 1024
PHONE_GUARD_MS   :: 700 // a key this soon after a new question was meant for something else

PC_USER   :: PHONE_RGB | 0x29b8db
PC_CODE   :: PHONE_RGB | 0xe5c07b
PC_DIM    :: PHONE_RGB | 0x8b8f9a
PC_WARN   :: PHONE_RGB | 0xf5f543
PC_ERR    :: PHONE_RGB | 0xf14c4c
PC_ACTIVE :: PHONE_RGB | 0x23d18b

// Small, kept while the service runs: the size and what was typed but not sent.
Phone_Chat_State :: struct {
	id:         string,
	mu:         sync.Mutex,
	cols, rows: int,
	draft:      [dynamic]u8,
	esc:        [dynamic]u8, // an escape sequence cut off by the end of a batch
	pasting:    bool,
	sel:        int,         // highlighted answer, -1 = none
	ask_id:     string,      // question being answered, with the answers so far
	answers:    [dynamic]string,
	picked:     u32,
	// the drawn conversation: only while someone looks
	refs:       int,
	blocks:     [dynamic]Phone_Chat_Block,
	first:      int, // first message drawn
	hist:       int,
	gen:        u64,
	drawn_cols: int,
}

Phone_Chat_Block :: struct {
	hash:  u64,
	lines: [dynamic]Phone_Line,
}

Phone_Line :: []Phone_Cell // heap

@(private = "file")
g_chats: struct {
	mu:   sync.Mutex,
	list: [dynamic]^Phone_Chat_State,
}

phone_chats_reset :: proc() {
	sync.mutex_guard(&g_chats.mu)
	for st in g_chats.list {
		blocks_free(st)
		delete(st.id)
		delete(st.draft)
		delete(st.esc)
		delete(st.ask_id)
		for a in st.answers do delete(a)
		delete(st.answers)
		free(st)
	}
	delete(g_chats.list)
	g_chats.list = nil
}

phone_chat_state :: proc(id: string) -> ^Phone_Chat_State {
	sync.mutex_guard(&g_chats.mu)
	for st in g_chats.list do if st.id == id do return st
	st := new(Phone_Chat_State)
	st.id = strings.clone(id)
	st.cols, st.rows = PHONE_CHAT_COLS, PHONE_CHAT_ROWS
	st.sel = -1
	append(&g_chats.list, st)
	return st
}

@(private = "file")
block_free :: proc(b: ^Phone_Chat_Block) {
	for l in b.lines do delete(l)
	delete(b.lines)
	b^ = {}
}

@(private = "file")
blocks_free :: proc(st: ^Phone_Chat_State) {
	for &b in st.blocks do block_free(&b)
	delete(st.blocks)
	st.blocks = nil
	st.hist, st.drawn_cols = 0, 0
	st.gen += 1
}

phone_chat_retain :: proc(id: string) -> ^Phone_Chat_State {
	st := phone_chat_state(id)
	sync.mutex_guard(&st.mu)
	st.refs += 1
	return st
}

phone_chat_release :: proc(st: ^Phone_Chat_State) {
	sync.mutex_guard(&st.mu)
	st.refs -= 1
	if st.refs == 0 do blocks_free(st)
}

// ── Copying ──────────────────────────────────────────────────────────────────

Phone_Chat_Msg :: struct {
	user:     bool,
	live:     bool, // still being written
	text:     string,
	steps:    int,
	worked:   int,
	asked:    []Message_Ask_Answer,
	atts:     int,
	hash:     u64,
	same:     bool, // unchanged since `known`
}

Phone_Chat_Snap :: struct {
	id:        string,
	known:     []Phone_Chat_Block,
	first:     int,
	al:        mem.Allocator, // temp of the asking thread
	// out
	found:     bool,
	title, model, cwd, activity, err: string,
	busy:      bool,
	msgs:      []Phone_Chat_Msg,
	queued:    []string,
	approval:  Tool_Approval, // id "" = none
	approvals: int,
	ask:       Pending_Ask,
	todos:     []Agent_Todo,
	plan:      string,
	fresh:     bool, // the pending item only just came up
}

// Changes whenever the message does: lengths and addresses, not the whole text.
phone_msg_hash :: proc(m: ^Store_Message, live: bool) -> u64 {
	h := u64(14695981039346656037)
	mix :: proc(h: ^u64, v: u64) {
		h^ = (h^ ~ v) * 1099511628211
	}
	mix(&h, u64(uintptr(raw_data(m.text))))
	mix(&h, u64(len(m.text)))
	for b in transmute([]u8)m.text[max(0, len(m.text) - 48):] do mix(&h, u64(b))
	mix(&h, u64(len(m.steps)))
	if n := len(m.steps); n > 0 {
		mix(&h, u64(uintptr(raw_data(m.steps[n - 1]))))
		mix(&h, u64(len(m.steps[n - 1])))
	}
	mix(&h, u64(m.worked_secs))
	mix(&h, u64(len(m.asked)))
	mix(&h, u64(len(m.attachments)))
	mix(&h, live ? 2 : 1)
	return h
}

phone_chat_copy :: proc(d: ^Daemon, q: ^Phone_Chat_Snap) {
	ti := store_find_thread(&d.state, q.id)
	if ti < 0 || d.state.threads[ti].closed_bg do return
	th := &d.state.threads[ti]
	al := q.al
	q.found = true
	q.title = strings.clone(th.title, al)
	q.model = strings.clone(model_spec_by_id(th.model_id).label, al)
	q.cwd = strings.clone(len(th.host) > 0 ? th.host : th.cwd, al)
	q.busy = thread_working(th) || len(th.queued) > 0
	if thread_working(th) do q.activity = strings.clone(phone_activity(th), al)
	if !q.busy do q.err = strings.clone(phone_clip(th.last_error, 1000), al)
	n := len(th.messages)
	if q.first < 0 { // a new drawing: as many turns as fit
		total := 0
		q.first = n
		for q.first > 0 {
			total += len(th.messages[q.first - 1].text) + 200
			if total > PHONE_CHAT_BYTES && q.first < n do break
			q.first -= 1
		}
	}
	q.first = min(q.first, n)
	q.msgs = make([]Phone_Chat_Msg, n - q.first, al)
	for i in q.first ..< n {
		m := &th.messages[i]
		o := &q.msgs[i - q.first]
		o.live = th.running && i == n - 1 && !m.from_user
		o.hash = phone_msg_hash(m, o.live)
		if k := i - q.first; k < len(q.known) && q.known[k].hash == o.hash {
			o.same = true
			continue
		}
		o.user, o.worked, o.atts = m.from_user, m.worked_secs, len(m.attachments)
		o.text = strings.clone(phone_clip(m.from_user ? prompt_strip_side(m.text) : m.text, PHONE_CHAT_BYTES), al)
		for s in m.steps do if k := subagent_record_kind(s); k == 0 || k == 'S' do o.steps += 1
		o.asked = make([]Message_Ask_Answer, len(m.asked), al)
		for a, j in m.asked do o.asked[j] = {question = strings.clone(a.question, al), answer = strings.clone(a.answer, al), denied = a.denied}
	}
	q.queued = make([]string, len(th.queued), al)
	for &m, i in th.queued do q.queued[i] = strings.clone(phone_clip(prompt_strip_side(m.prompt), 400), al)
	q.approvals = len(th.tool_approvals)
	front := ""
	if q.approvals > 0 {
		a := &th.tool_approvals[0]
		front = a.id
		q.approval = {id = strings.clone(a.id, al), title = strings.clone(a.title, al), detail = strings.clone(phone_clip(a.detail, 4000), al), reason = strings.clone(phone_clip(a.reason, 1000), al), rule_label = strings.clone(a.rule_label, al)}
	} else if pending_ask_active(&th.pending_ask) {
		p := &th.pending_ask
		front = p.id
		q.ask.id = strings.clone(p.id, al)
		q.ask.questions = make([dynamic]Agent_Question, 0, len(p.questions), al)
		for &x in p.questions {
			y := Agent_Question{header = strings.clone(x.header, al), question = strings.clone(x.question, al), multi_select = x.multi_select}
			y.options = make([dynamic]Agent_Question_Option, 0, len(x.options), al)
			for &op in x.options do append(&y.options, Agent_Question_Option{label = strings.clone(op.label, al), description = strings.clone(op.description, al)})
			append(&q.ask.questions, y)
		}
	}
	q.fresh = len(front) > 0 && phone_front_age(th.id) < PHONE_GUARD_MS
	if ev := agent_events_for_thread(th.id); ev != nil {
		if len(ev.todos) > 0 {
			q.todos = make([]Agent_Todo, len(ev.todos), al)
			for &td, ti_idx in ev.todos {
				q.todos[ti_idx] = Agent_Todo{
					text        = strings.clone(td.text, al),
					active_form = strings.clone(td.active_form, al),
					status      = td.status,
				}
			}
		}
		if len(ev.plan) > 0 {
			q.plan = strings.clone(phone_clip(ev.plan, 2000), al)
		}
	}
}

// ── When the pending item last changed (daemon loop) ─────────────────────────
// A digit carries no name. When the Mac answers one approval and the next one takes its place, a tap
// already on its way must not answer the new one.

@(private = "file")
Front :: struct {
	tid, id: string,
	since:   i64,
}
@(private = "file")
g_fronts: [dynamic]Front

phone_fronts_note :: proc(d: ^Daemon) {
	now := dterm_now_ms()
	for &th in d.state.threads {
		id := len(th.tool_approvals) > 0 ? th.tool_approvals[0].id : th.pending_ask.id
		at := -1
		for f, i in g_fronts do if f.tid == th.id do at = i
		if at < 0 {
			if len(id) > 0 do append(&g_fronts, Front{strings.clone(th.id), strings.clone(id), now})
			continue
		}
		f := &g_fronts[at]
		if f.id == id do continue
		delete(f.id)
		if len(id) == 0 {
			delete(f.tid)
			unordered_remove(&g_fronts, at)
			continue
		}
		f.id, f.since = strings.clone(id), now
	}
}

phone_front_age :: proc(tid: string) -> i64 {
	for f in g_fronts do if f.tid == tid do return dterm_now_ms() - f.since
	return 1 << 40
}

phone_fronts_reset :: proc() {
	for f in g_fronts {
		delete(f.tid)
		delete(f.id)
	}
	delete(g_fronts)
	g_fronts = nil
}

// ── Drawing ──────────────────────────────────────────────────────────────────

@(private = "file")
Pen :: struct {
	out:    ^[dynamic]Phone_Line,
	row:    [dynamic]Phone_Cell, // temp
	cols:   int,
	indent: int, // continuation lines start here
}

@(private = "file")
pen_make :: proc(out: ^[dynamic]Phone_Line, cols: int) -> Pen {
	return {out = out, cols = cols, row = make([dynamic]Phone_Cell, 0, cols, context.temp_allocator)}
}

@(private = "file")
pen_flush :: proc(p: ^Pen) {
	n := len(p.row)
	for n > 0 && p.row[n - 1].ch == 0 && !p.row[n - 1].cont && p.row[n - 1].bg == 0 do n -= 1
	line := make([]Phone_Cell, n)
	copy(line, p.row[:n])
	append(p.out, Phone_Line(line))
	clear(&p.row)
}

@(private = "file")
pen_pad :: proc(p: ^Pen, n: int) {
	for len(p.row) < n do append(&p.row, Phone_Cell{})
}

// Adds text, breaking at spaces when a word doesn't fit.
@(private = "file")
pen_text :: proc(p: ^Pen, s: string, fg: u32 = 0, a: u8 = 0) {
	i := 0
	for i < len(s) {
		if s[i] == ' ' || s[i] == '\t' {
			if len(p.row) < p.cols do append(&p.row, Phone_Cell{fg = fg, a = a & ~PHONE_UNDERLINE})
			i += 1
			continue
		}
		j, w := i, 0
		for j < len(s) && s[j] != ' ' && s[j] != '\t' {
			r, n := utf8.decode_rune_in_string(s[j:])
			w += term_rune_width(r)
			j += n
		}
		if len(p.row) + w > p.cols && len(p.row) > p.indent {
			if w <= p.cols - p.indent || len(p.row) > p.cols * 2 / 3 {
				pen_flush(p)
				pen_pad(p, p.indent)
			}
		}
		for r in s[i:j] {
			if r < 0x20 || r == 0x7f do continue
			rw := term_rune_width(r)
			if rw == 0 do continue // the grid has one character per cell
			if len(p.row) + rw > p.cols {
				pen_flush(p)
				pen_pad(p, min(p.indent, p.cols - 2))
			}
			append(&p.row, Phone_Cell{ch = r, fg = fg, a = a})
			if rw == 2 do append(&p.row, Phone_Cell{cont = true, fg = fg, a = a})
		}
		i = j
	}
}

// **bold**, `code` and links; anything else as written.
@(private = "file")
pen_inline :: proc(p: ^Pen, s: string, fg: u32 = 0, a: u8 = 0) {
	i, from := 0, 0
	for i < len(s) {
		if s[i] == '`' {
			if e := strings.index_byte(s[i + 1:], '`'); e > 0 {
				pen_text(p, s[from:i], fg, a)
				pen_text(p, s[i + 1:i + 1 + e], PC_CODE, a)
				i += e + 2
				from = i
				continue
			}
		} else if strings.has_prefix(s[i:], "**") {
			if e := strings.index(s[i + 2:], "**"); e > 0 {
				pen_text(p, s[from:i], fg, a)
				pen_inline(p, s[i + 2:i + 2 + e], fg, a | PHONE_BOLD)
				i += e + 4
				from = i
				continue
			}
		} else if s[i] == '[' {
			if e := strings.index(s[i:], "]("); e > 1 do if c := strings.index_byte(s[i + e:], ')'); c > 0 {
				pen_text(p, s[from:i], fg, a)
				pen_text(p, s[i + 1:i + e], fg, a | PHONE_UNDERLINE)
				i += e + c + 1
				from = i
				continue
			}
		}
		i += 1
	}
	pen_text(p, s[from:], fg, a)
}

@(private = "file")
pen_markdown :: proc(p: ^Pen, text: string) {
	code := false
	it := text
	for raw in strings.split_lines_iterator(&it) {
		line := strings.trim_right(raw, " \t")
		body := strings.trim_left(line, " ")
		lead := min(len(line) - len(body), 8)
		if strings.has_prefix(body, "```") {
			code = !code
			continue
		}
		p.indent = 0
		if code { // as it is, cut into rows
			pen_pad(p, 2)
			p.indent = 2
			w := len(p.row)
			for r in line {
				r := r
				if r == '\t' do r = ' '
				rw := term_rune_width(r)
				if rw == 0 || r < 0x20 do continue
				if w + rw > p.cols {
					pen_flush(p)
					pen_pad(p, 2)
					w = 2
				}
				append(&p.row, Phone_Cell{ch = r == ' ' ? 0 : r, fg = PC_CODE})
				if rw == 2 do append(&p.row, Phone_Cell{cont = true, fg = PC_CODE})
				w += rw
			}
			pen_flush(p)
			continue
		}
		if len(body) == 0 {
			pen_flush(p)
			continue
		}
		h := 0
		for h < len(body) && body[h] == '#' do h += 1
		if h > 0 && h <= 6 && h < len(body) && body[h] == ' ' {
			pen_inline(p, body[h + 1:], 0, PHONE_BOLD)
			pen_flush(p)
			continue
		}
		pen_pad(p, lead)
		if len(body) > 2 && (body[0] == '-' || body[0] == '*' || body[0] == '+') && body[1] == ' ' {
			pen_text(p, "• ", PC_DIM)
			body = body[2:]
		} else if strings.has_prefix(body, "> ") {
			pen_text(p, "│ ", PC_DIM)
			body = body[2:]
		} else {
			k := 0
			for k < len(body) && body[k] >= '0' && body[k] <= '9' do k += 1
			if k > 0 && k < 4 && k + 1 < len(body) && (body[k] == '.' || body[k] == ')') && body[k + 1] == ' ' {
				pen_text(p, body[:k + 2], PC_DIM)
				body = body[k + 2:]
			}
		}
		p.indent = min(len(p.row), p.cols / 2)
		pen_inline(p, body)
		pen_flush(p)
	}
	p.indent = 0
}

phone_duration :: proc(secs: int) -> string {
	if secs < 60 do return fmt.tprintf("%ds", secs)
	if secs < 3600 do return fmt.tprintf("%dm %ds", secs / 60, secs % 60)
	return fmt.tprintf("%dh %dm", secs / 3600, secs % 3600 / 60)
}

// One message as rows, a blank one first.
phone_chat_draw_msg :: proc(m: ^Phone_Chat_Msg, cols: int, out: ^[dynamic]Phone_Line, first: bool) {
	p := pen_make(out, cols)
	if m.user {
		if !first do pen_flush(&p)
		pen_text(&p, "› ", PC_USER, PHONE_BOLD)
		p.indent = 2
		it := strings.trim_space(m.text)
		i := 0
		for line in strings.split_lines_iterator(&it) {
			if i > 0 do pen_pad(&p, 2)
			i += 1
			pen_text(&p, line, PC_USER)
			pen_flush(&p)
		}
		if i == 0 do pen_flush(&p)
		if m.atts > 0 {
			pen_pad(&p, 2)
			pen_text(&p, m.atts == 1 ? "1 attachment" : fmt.tprintf("%d attachments", m.atts), PC_DIM)
			pen_flush(&p)
		}
		return
	}
	text := strings.trim_space(m.text)
	stopped := text == TURN_STOPPED_TEXT
	if len(text) > 0 && !stopped {
		pen_flush(&p)
		pen_markdown(&p, text)
	}
	for a in m.asked {
		p.indent = 2
		pen_text(&p, a.denied ? "Denied: " : "Asked: ", PC_DIM)
		pen_text(&p, a.question, PC_DIM)
		pen_flush(&p)
		if len(a.answer) > 0 {
			pen_pad(&p, 2)
			pen_text(&p, a.answer)
			pen_flush(&p)
		}
		p.indent = 0
	}
	if !m.live && (m.worked > 0 || m.steps > 0 || stopped) {
		s := m.worked > 0 ? fmt.tprintf(stopped ? "Stopped after %s" : "Worked %s", phone_duration(m.worked)) : stopped ? "Stopped" : "Done"
		if m.steps > 0 do s = fmt.tprintf("%s · %d step%s", s, m.steps, m.steps == 1 ? "" : "s")
		pen_text(&p, s, PC_DIM)
		pen_flush(&p)
	}
}

@(private = "file")
lines_equal :: proc(a, b: Phone_Line) -> bool {
	if len(a) != len(b) do return false
	for c, i in a do if c != b[i] do return false
	return true
}

// Brings the drawing up to date with `q`. Rows already in the history only change with a new `gen`.
@(private = "file")
blocks_update :: proc(st: ^Phone_Chat_State, q: ^Phone_Chat_Snap) {
	at := 0
	broke := false
	for &m, i in q.msgs {
		if m.same {
			at += len(st.blocks[i].lines)
			continue
		}
		fresh := make([dynamic]Phone_Line)
		phone_chat_draw_msg(&m, st.cols, &fresh, i == 0)
		if i < len(st.blocks) {
			old := &st.blocks[i]
			k := 0
			for k < len(old.lines) && k < len(fresh) && lines_equal(old.lines[k], fresh[k]) do k += 1
			if at + k < st.hist do broke = true
			block_free(old)
			old.hash, old.lines = m.hash, fresh
		} else do append(&st.blocks, Phone_Chat_Block{m.hash, fresh})
		at += len(fresh)
	}
	for len(st.blocks) > len(q.msgs) {
		b := pop(&st.blocks)
		block_free(&b)
	}
	if at < st.hist do broke = true
	if broke {
		st.gen += 1
		st.hist = 0
	}
}

@(private = "file")
option_row :: proc(p: ^Pen, n: int, label, desc: string, sel, on, multi: bool) {
	p.indent = 4
	pen_text(p, sel ? "› " : "  ", PC_USER, PHONE_BOLD)
	pen_text(p, fmt.tprintf("%d ", n), PC_USER, PHONE_BOLD)
	if multi do pen_text(p, on ? "✓ " : "  ", PC_ACTIVE)
	pen_text(p, label, 0, sel ? PHONE_BOLD : 0)
	if len(desc) > 0 {
		pen_text(p, "  ")
		pen_text(p, phone_preview(desc, 90), PC_DIM)
	}
	pen_flush(p)
	p.indent = 0
}

// What stays at the bottom: activity, the pending question, the input line.
@(private = "file")
tail_draw :: proc(st: ^Phone_Chat_State, q: ^Phone_Chat_Snap, out: ^[dynamic]Phone_Line) -> (cx, cy: int) {
	p := pen_make(out, st.cols)
	if len(q.msgs) == 0 {
		pen_text(&p, q.model, 0, PHONE_BOLD)
		pen_flush(&p)
		pen_text(&p, q.cwd, PC_DIM)
		pen_flush(&p)
	}
	pen_flush(&p)
	if len(q.activity) > 0 && q.approvals == 0 && len(q.ask.id) == 0 {
		pen_text(&p, "● ", PC_ACTIVE)
		p.indent = 2
		pen_text(&p, phone_clip_runes(q.activity, st.cols - 4), PC_DIM)
		pen_flush(&p)
		p.indent = 0
	}
	if len(q.todos) > 0 {
		done, _, total, active := todo_dock_counts(q.todos)
		if done < total || q.busy {
			line := len(active) > 0 ? fmt.tprintf("Tasks %d/%d · %s", done, total, active) : fmt.tprintf("Tasks %d/%d", done, total)
			pen_text(&p, phone_clip_runes(line, st.cols), PC_DIM)
			pen_flush(&p)
		}
	}
	if len(q.plan) > 0 && q.approvals == 0 && len(q.ask.id) == 0 {
		pen_text(&p, phone_clip_runes(fmt.tprintf("Plan: %s", plan_card_title(q.plan)), st.cols), PC_CODE, PHONE_BOLD)
		pen_flush(&p)
	}
	if len(q.err) > 0 {
		pen_text(&p, phone_preview(q.err, st.cols * 3), PC_ERR)
		pen_flush(&p)
	}
	for m, i in q.queued {
		if i == 3 {
			pen_text(&p, fmt.tprintf("%d more queued", len(q.queued) - 3), PC_DIM)
			pen_flush(&p)
			break
		}
		pen_text(&p, phone_clip_runes(fmt.tprintf("Queued: %s", phone_preview(m, st.cols)), st.cols), PC_DIM)
		pen_flush(&p)
	}
	hint := "Message"
	if q.approvals > 0 {
		pen_text(&p, q.approval.title, PC_WARN, PHONE_BOLD)
		if q.approvals > 1 do pen_text(&p, fmt.tprintf(" (1 of %d)", q.approvals), PC_DIM)
		pen_flush(&p)
		n := 0
		it := q.approval.detail
		for line in strings.split_lines_iterator(&it) {
			if n == 6 {
				pen_text(&p, "  …", PC_DIM)
				pen_flush(&p)
				break
			}
			n += 1
			pen_pad(&p, 2)
			p.indent = 2
			pen_text(&p, phone_clip_runes(line, st.cols * 3), PC_CODE)
			pen_flush(&p)
		}
		p.indent = 0
		if len(q.approval.reason) > 0 {
			pen_text(&p, phone_preview(q.approval.reason, st.cols * 2), PC_DIM)
			pen_flush(&p)
		}
		for o, i in phone_approval_options(&q.approval) do option_row(&p, i + 1, o, "", st.sel == i, false, false)
		hint = "Or say why not"
	} else if len(q.ask.id) > 0 {
		qi := clamp(len(st.answers), 0, len(q.ask.questions) - 1)
		x := &q.ask.questions[qi]
		if len(q.ask.questions) > 1 {
			pen_text(&p, fmt.tprintf("Question %d of %d", qi + 1, len(q.ask.questions)), PC_DIM)
			pen_flush(&p)
		}
		pen_text(&p, x.question, PC_WARN, PHONE_BOLD)
		pen_flush(&p)
		for &o, i in x.options do option_row(&p, i + 1, o.label, o.description, st.sel == i, st.picked & (1 << u32(i)) != 0, x.multi_select)
		hint = x.multi_select ? "Pick, then Return. Or type an answer" : len(x.options) > 0 ? "Or type an answer" : "Type an answer"
	}
	start := len(out)
	pen_text(&p, "› ", PC_USER, PHONE_BOLD)
	if len(st.draft) == 0 {
		cx, cy = 2, start
		pen_text(&p, hint, PC_DIM)
		pen_flush(&p)
		return
	}
	p.indent = 2
	it := string(st.draft[:])
	i := 0
	for line in strings.split_by_byte_iterator(&it, '\n') {
		if i > 0 {
			pen_flush(&p)
			pen_pad(&p, 2)
		}
		i += 1
		pen_text(&p, line)
	}
	if st.draft[len(st.draft) - 1] == '\n' {
		pen_flush(&p)
		pen_pad(&p, 2)
	}
	cx = min(len(p.row), st.cols - 1)
	pen_flush(&p)
	cy = len(out) - 1
	return
}

// The screen as it is now. Returns false when the chat is gone.
phone_chat_capture :: proc(st: ^Phone_Chat_State, g: ^Phone_Grid, h: ^Phone_History = nil) -> bool {
	sync.mutex_guard(&st.mu)
	if st.drawn_cols != st.cols {
		blocks_free(st)
		st.drawn_cols = st.cols
		st.first = -1
	}
	q := Phone_Chat_Snap{id = st.id, known = st.blocks[:], first = st.first, al = context.temp_allocator}
	if !phone_on_main(&q, phone_chat_copy) || !q.found do return false
	st.first = q.first
	blocks_update(st, &q)
	answers_sync(st, &q)
	total := 0
	for &b in st.blocks do total += len(b.lines)
	tail := make([dynamic]Phone_Line, context.temp_allocator)
	defer for l in tail do delete(l)
	cx, cy := tail_draw(st, &q, &tail)
	cut := max(0, len(tail) - st.rows)
	st.hist = min(max(st.hist, total + len(tail) - cut - st.rows), total)
	if h != nil {
		h.size = st.hist
		hi := clamp(h.before, 0, h.size)
		lo := max(0, hi - h.limit)
		h.start = lo
		at := 0
		for &b in st.blocks do for l in b.lines {
			if at >= lo && at < hi {
				append(&h.cells, ..l)
				append(&h.ends, len(h.cells))
			}
			at += 1
		}
	}
	if g == nil do return true
	g.cols, g.rows = st.cols, st.rows
	resize(&g.cells, g.cols * g.rows)
	mem.zero_slice(g.cells[:])
	row, at := 0, 0
	for &b in st.blocks do for l in b.lines {
		if at >= st.hist && row < g.rows {
			copy(g.cells[row * g.cols:(row + 1) * g.cols], l)
			row += 1
		}
		at += 1
	}
	g.cy = clamp(row + cy - cut, 0, g.rows - 1)
	for l in tail[cut:] {
		if row >= g.rows do break
		copy(g.cells[row * g.cols:(row + 1) * g.cols], l)
		row += 1
	}
	g.cx, g.cvis, g.cshape = cx, true, .Bar
	g.history, g.gen = st.hist, st.gen
	g.paste = true
	return true
}

// Answers belong to one question card; a new card starts over.
@(private = "file")
answers_sync :: proc(st: ^Phone_Chat_State, q: ^Phone_Chat_Snap) {
	id := q.approvals > 0 ? q.approval.id : q.ask.id
	if st.ask_id == id do return
	delete(st.ask_id)
	st.ask_id = strings.clone(id)
	answers_clear(st)
}

@(private = "file")
answers_clear :: proc(st: ^Phone_Chat_State) {
	for a in st.answers do delete(a)
	clear(&st.answers)
	st.picked, st.sel = 0, -1
}

// ── Doing things to a chat (daemon loop) ─────────────────────────────────────

Phone_Chat_Op :: enum u8 {
	Send,
	Stop,
	Approve,
	Answer,
	Dismiss,
	Unqueue,
	Steer_Queued,
	Edit_Queued,
	Close,
	Model, // text: the model id
	Pin, // decision: "1" | "0"
	Rename, // text: new title
	Permission, // text: perm_mode wire string
	Plan_Approve,
	Plan_Dismiss,
}

Phone_Chat_Do :: struct {
	tid:      string,
	op:       Phone_Chat_Op,
	text:     string,
	msg_id:   string, // Send: the phone's id for it; the same id twice is one message
	mode:     string,
	force:    bool,   // Steer_Queued: stop the running turn first and send now
	atts:     []string,
	item:     string, // approval, question or queued message id
	decision: string,
	effort:   string, // Model: optional reasoning effort level
	speed:    string, // Model: optional Codex service tier
	answers:  []string,
	keys:     []string, // ledger entries written with it
	// out
	found, done: bool, // done = false with found: it was settled meanwhile
	out_id:   string, // heap
}

phone_chat_line :: proc(d: ^Daemon, line: string) {
	daemon_handle_client_line(d, -1, line)
}

@(private = "file")
op_open :: proc(op, tid: string) -> strings.Builder {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"op":"%s","thread_id":`, op)
	phone_json_str(&sb, tid)
	return sb
}

@(private = "file")
op_str :: proc(sb: ^strings.Builder, key, val: string) {
	fmt.sbprintf(sb, `,"%s":`, key)
	phone_json_str(sb, val)
}

@(private = "file")
op_run :: proc(d: ^Daemon, sb: ^strings.Builder) {
	strings.write_byte(sb, '}')
	phone_chat_line(d, strings.to_string(sb^))
}

phone_chat_do :: proc(d: ^Daemon, q: ^Phone_Chat_Do) {
	ti := store_find_thread(&d.state, q.tid)
	if ti < 0 || d.state.threads[ti].closed_bg do return
	th := &d.state.threads[ti]
	q.found = true
	switch q.op {
	case .Send:
		if len(q.msg_id) > 0 {
			for &m in th.messages do if m.jid == q.msg_id do q.done = true
			for &m in th.queued do if m.jid == q.msg_id do q.done = true
			if q.done {
				q.out_id = strings.clone(q.msg_id)
				return
			}
		}
		if q.mode == "force_steer" && thread_working(th) {
			sb_stop := op_open("stop", q.tid)
			op_run(d, &sb_stop)
			ti = store_find_thread(&d.state, q.tid)
			if ti < 0 do return
			th = &d.state.threads[ti]
		}
		spec := model_spec_by_id(th.model_id)
		sb := op_open("send", q.tid)
		fmt.sbprintf(&sb, `,"group_idx":%d`, th.group_idx)
		op_str(&sb, "model_id", th.model_id)
		op_str(&sb, "effort", effort_key(phone_effort(th, spec)))
		op_str(&sb, "cwd", th.cwd)
		op_str(&sb, "prompt", q.text)
		wire_mode := q.mode == "force_steer" ? "steer" : (len(q.mode) > 0 ? q.mode : "auto")
		op_str(&sb, "mode", wire_mode)
		mid := journal_jid_ok(q.msg_id) ? q.msg_id : journal_new_jid(context.temp_allocator)
		op_str(&sb, "msg_id", mid)
		strings.write_string(&sb, `,"attachments":[`)
		for a, i in q.atts {
			if i > 0 do strings.write_byte(&sb, ',')
			phone_json_str(&sb, a)
		}
		strings.write_byte(&sb, ']')
		op_run(d, &sb)
		q.out_id = strings.clone(mid)
		q.done = true
	case .Stop:
		sb := op_open("stop", q.tid)
		op_run(d, &sb)
		q.done = true
	case .Approve:
		if approval_find(th, q.item) < 0 do return
		sb := op_open("approval_decide", q.tid)
		op_str(&sb, "id", q.item)
		op_str(&sb, "decision", q.decision)
		if len(q.text) > 0 do op_str(&sb, "note", q.text)
		op_run(d, &sb)
		q.done = true
	case .Answer, .Dismiss:
		if !pending_ask_active(&th.pending_ask) || th.pending_ask.id != q.item do return
		sb := op_open(q.op == .Answer ? "ask_answer" : "ask_dismiss", q.tid)
		op_str(&sb, "id", q.item)
		if q.op == .Answer {
			strings.write_string(&sb, `,"answers":[`)
			for a, i in q.answers {
				if i > 0 do strings.write_byte(&sb, ',')
				phone_json_str(&sb, a)
			}
			strings.write_byte(&sb, ']')
		}
		op_run(d, &sb)
		q.done = true
	case .Unqueue:
		for &m in th.queued do if m.id == q.item || m.jid == q.item {
			sb := op_open("remove_queued", q.tid)
			op_str(&sb, "queue_id", m.id)
			op_run(d, &sb)
			q.done = true
			break
		}
	case .Steer_Queued:
		qidx := -1
		for &m, i in th.queued {
			if len(q.item) > 0 ? (m.id == q.item || m.jid == q.item) : !m.steer {
				qidx = i
				break
			}
		}
		if qidx < 0 do return
		if q.force {
			prompt_tmp := strings.clone(th.queued[qidx].prompt, context.temp_allocator)
			model_tmp := strings.clone(len(th.queued[qidx].model_id) > 0 ? th.queued[qidx].model_id : th.model_id, context.temp_allocator)
			cwd_tmp := strings.clone(len(th.queued[qidx].cwd) > 0 ? th.queued[qidx].cwd : th.cwd, context.temp_allocator)
			jid_tmp := strings.clone(len(th.queued[qidx].jid) > 0 ? th.queued[qidx].jid : journal_new_jid(context.temp_allocator), context.temp_allocator)
			atts_tmp := make([]string, len(th.queued[qidx].attachments), context.temp_allocator)
			for a, ai in th.queued[qidx].attachments do atts_tmp[ai] = strings.clone(a, context.temp_allocator)
			qid_tmp := strings.clone(th.queued[qidx].id, context.temp_allocator)
			eff_tmp := th.queued[qidx].effort
			sb_rm := op_open("remove_queued", q.tid)
			op_str(&sb_rm, "queue_id", qid_tmp)
			op_run(d, &sb_rm)
			if ti_now := store_find_thread(&d.state, q.tid); ti_now >= 0 && thread_working(&d.state.threads[ti_now]) {
				sb_stop := op_open("stop", q.tid)
				op_run(d, &sb_stop)
			}
			ti_now := store_find_thread(&d.state, q.tid)
			if ti_now < 0 do return
			th = &d.state.threads[ti_now]
			spec := model_spec_by_id(model_tmp)
			sb := op_open("send", q.tid)
			fmt.sbprintf(&sb, `,"group_idx":%d`, th.group_idx)
			op_str(&sb, "model_id", model_tmp)
			op_str(&sb, "effort", effort_key(eff_tmp != .Default ? effort_clamp(spec, eff_tmp) : phone_effort(th, spec)))
			op_str(&sb, "cwd", cwd_tmp)
			op_str(&sb, "prompt", prompt_tmp)
			op_str(&sb, "mode", "steer")
			op_str(&sb, "msg_id", jid_tmp)
			strings.write_string(&sb, `,"attachments":[`)
			for a, i in atts_tmp {
				if i > 0 do strings.write_byte(&sb, ',')
				phone_json_str(&sb, a)
			}
			strings.write_byte(&sb, ']')
			op_run(d, &sb)
		} else {
			qid_tmp := strings.clone(th.queued[qidx].id, context.temp_allocator)
			sb := op_open("steer_queued", q.tid)
			op_str(&sb, "queue_id", qid_tmp)
			op_run(d, &sb)
		}
		phone_notify(.Chat, q.tid)
		phone_notify(.Events)
		q.done = true
	case .Edit_Queued:
		for &m in th.queued do if m.id == q.item || m.jid == q.item {
			_, side := prompt_split_side(m.prompt)
			updated := len(side) > 0 ? fmt.tprintf("%s\n\n%s", q.text, side) : q.text
			qid_tmp := strings.clone(m.id, context.temp_allocator)
			atts_tmp := make([]string, len(m.attachments), context.temp_allocator)
			for a, ai in m.attachments do atts_tmp[ai] = strings.clone(a, context.temp_allocator)
			sb := op_open("edit_queued", q.tid)
			op_str(&sb, "queue_id", qid_tmp)
			op_str(&sb, "prompt", updated)
			strings.write_string(&sb, `,"attachments":[`)
			for a, i in atts_tmp {
				if i > 0 do strings.write_byte(&sb, ',')
				phone_json_str(&sb, a)
			}
			strings.write_byte(&sb, ']')
			op_run(d, &sb)
			phone_notify(.Chat, q.tid)
			q.done = true
			break
		}
	case .Close:
		if thread_working(th) {
			sb := op_open("stop", q.tid)
			op_run(d, &sb)
		}
		sb := op_open("delete_thread", q.tid)
		op_run(d, &sb)
		q.done = true
	case .Model:
		// One the Mac lists with its agent there, as its own picker offers, or the chat's own.
		target := len(q.text) > 0 ? q.text : th.model_id
		ok := len(target) > 0 && target == th.model_id
		for &m in model_catalog_slice() do if m.id == target && model_provider_status(m.provider) != .Unavailable do ok = true
		if !ok do return
		if len(q.text) > 0 && q.text != th.model_id {
			sb := op_open("set_thread_model", q.tid)
			op_str(&sb, "model_id", q.text)
			op_run(d, &sb)
		}
		if len(q.effort) > 0 {
			spec := model_spec_by_id(target)
			e, ok_e := effort_parse(q.effort)
			if !ok_e && q.effort != "default" do return
			sb := op_open("set_thread_effort", q.tid) // chat_effort.odin
			op_str(&sb, "model_id", spec.id)
			op_str(&sb, "level", effort_key(effort_clamp(spec, e)))
			op_run(d, &sb)
			phone_notify(.Chat, q.tid)
			phone_notify(.Events)
		}
		if len(q.speed) > 0 {
			if len(q.speed) > CODEX_TIER_ID_MAX do return
			sb := op_open("set_thread_speed", q.tid) // codex_modes.odin
			op_str(&sb, "speed", q.speed)
			op_run(d, &sb)
			phone_notify(.Chat, q.tid)
			phone_notify(.Events)
		}
		q.done = true
	case .Plan_Approve, .Plan_Dismiss:
		ev := agent_events_for_thread(th.id)
		if ev == nil || len(ev.plan) == 0 do return
		if q.op == .Plan_Approve && ev.plan_live do return // nothing to approve until it is written
		plan := strings.clone(ev.plan, context.temp_allocator)
		agent_events_clear_plan(th.id)
		if q.op == .Plan_Approve {
			spec := model_spec_by_id(th.model_id)
			sb := op_open("send", q.tid)
			fmt.sbprintf(&sb, `,"group_idx":%d`, th.group_idx)
			op_str(&sb, "model_id", th.model_id)
			op_str(&sb, "effort", effort_key(phone_effort(th, spec)))
			op_str(&sb, "cwd", th.cwd)
			prompt, approved := plan_card_approval(th.model_id, plan)
			op_str(&sb, "prompt", prompt)
			if len(approved) > 0 do op_str(&sb, "approved_plan", approved)
			op_str(&sb, "mode", "auto")
			op_str(&sb, "msg_id", journal_new_jid(context.temp_allocator))
			strings.write_string(&sb, `,"attachments":[]`)
			op_run(d, &sb)
		}
		phone_notify(.Chat, q.tid)
		q.done = true
	case .Pin:
		sb := op_open("set_thread_flags", q.tid)
		fmt.sbprintf(&sb, `,"pinned":%v`, q.decision == "1")
		op_run(d, &sb)
		q.done = true
	case .Rename:
		sb := op_open("set_thread_flags", q.tid)
		op_str(&sb, "title", q.text)
		strings.write_string(&sb, `,"named":true`)
		op_run(d, &sb)
		q.done = true
	case .Permission:
		sb := op_open("set_perm_mode", q.tid)
		op_str(&sb, "mode", q.text)
		op_run(d, &sb)
		q.done = true
	}
	for k in q.keys do phone_ledger_add(k)
}

// The chat's effort, or a new chat's: that one is in a file the app may have written since.
phone_effort :: proc(th: ^Store_Thread, spec: Model_Spec) -> Effort_Level {
	if th == nil do effort_reload()
	return chat_effort(th, spec) // chat_effort.odin
}

// ── Typing into it ───────────────────────────────────────────────────────────

// What one submitted text means: an answer when something is asked, else a message.
@(private = "file")
submit :: proc(st: ^Phone_Chat_State, q: ^Phone_Chat_Snap, text_in, msg_id, mode: string, atts: []string, keys: []string) -> Phone_Chat_Do {
	do_ := Phone_Chat_Do{tid = st.id, op = .Send, text = strings.clone(text_in, context.temp_allocator), msg_id = msg_id, mode = mode, atts = atts, keys = keys}
	text := strings.trim_space(do_.text)
	if q.fresh || len(atts) > 0 {
		_ = phone_on_main(&do_, phone_chat_do)
		return do_
	}
	if q.approvals > 0 {
		if pick(st, q, text, &do_) do return do_
		do_.op, do_.item, do_.decision = .Approve, q.approval.id, "deny"
		_ = phone_on_main(&do_, phone_chat_do)
		return do_
	}
	if len(q.ask.id) > 0 {
		if pick(st, q, text, &do_) do return do_
		answer(st, q, text, &do_)
		return do_
	}
	_ = phone_on_main(&do_, phone_chat_do)
	return do_
}

// Records one answer; the last one sends them all.
@(private = "file")
answer :: proc(st: ^Phone_Chat_State, q: ^Phone_Chat_Snap, text: string, do_: ^Phone_Chat_Do) {
	append(&st.answers, strings.clone(text))
	st.picked, st.sel = 0, -1
	do_.op, do_.item = .Answer, q.ask.id
	do_.found, do_.done = true, true
	if len(st.answers) < len(q.ask.questions) do return
	do_.answers = st.answers[:]
	do_.found, do_.done = false, false
	_ = phone_on_main(do_, phone_chat_do)
	answers_clear(st)
}

// "1", "yes", "n": a choice. False when the text isn't one.
@(private = "file")
pick :: proc(st: ^Phone_Chat_State, q: ^Phone_Chat_Snap, text: string, do_: ^Phone_Chat_Do) -> bool {
	n := -1
	if len(text) == 1 && text[0] >= '1' && text[0] <= '9' do n = int(text[0] - '1')
	if q.approvals > 0 {
		opts := phone_approval_options(&q.approval)
		switch strings.to_lower(text, context.temp_allocator) {
		case "y", "yes", "ok", "allow": n = 0
		case "n", "no", "deny": n = len(opts) - 1
		}
		if n < 0 || n >= len(opts) do return false
		do_.op, do_.item, do_.text = .Approve, q.approval.id, ""
		do_.decision = n == 0 ? "allow" : n == len(opts) - 1 ? "deny" : "always"
		_ = phone_on_main(do_, phone_chat_do)
		return true
	}
	if len(q.ask.id) == 0 do return false
	x := &q.ask.questions[clamp(len(st.answers), 0, len(q.ask.questions) - 1)]
	if n < 0 || n >= len(x.options) do return false
	if x.multi_select {
		st.picked ~= 1 << u32(n)
		st.sel = n
		do_.found, do_.done = true, true
		return true
	}
	answer(st, q, x.options[n].label, do_)
	return true
}

@(private = "file")
picked_text :: proc(x: ^Agent_Question, mask: u32) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for &o, i in x.options do if mask & (1 << u32(i)) != 0 {
		if strings.builder_len(sb) > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, o.label)
	}
	return strings.to_string(sb)
}

@(private = "file")
peek :: proc(st: ^Phone_Chat_State, q: ^Phone_Chat_Snap) -> bool {
	q^ = {id = st.id, al = context.temp_allocator, first = max(int)} // the pending item only, no messages
	if !phone_on_main(q, phone_chat_copy) || !q.found do return false
	answers_sync(st, q)
	return true
}

// A whole message from the phone's composer (/send).
phone_chat_submit :: proc(id, text, msg_id, mode: string, atts: []string) -> (do_: Phone_Chat_Do) {
	st := phone_chat_state(id)
	sync.mutex_guard(&st.mu)
	q: Phone_Chat_Snap
	if !peek(st, &q) do return
	do_ = submit(st, &q, text, msg_id, mode, atts, nil)
	phone_notify(.Chat, id)
	return
}

// Keys, as a terminal would send them. `key` is the batch's ledger entry.
phone_chat_input :: proc(id: string, bytes: []u8, key: string) -> (found: bool) {
	st := phone_chat_state(id)
	sync.mutex_guard(&st.mu)
	q: Phone_Chat_Snap
	if !peek(st, &q) do return false
	defer phone_notify(.Chat, id)
	all := make([dynamic]u8, 0, len(st.esc) + len(bytes), context.temp_allocator)
	append(&all, ..st.esc[:])
	append(&all, ..bytes)
	clear(&st.esc)
	keys := [1]string{key}
	b := all[:]
	i := 0
	for i < len(b) {
		c := b[i]
		asking := q.approvals > 0 || len(q.ask.id) > 0
		switch {
		case c == 0x1b:
			n, name := escape(b[i:])
			i += n
			switch name {
			case "paste": st.pasting = true
			case "paste-end": st.pasting = false
			case "newline": draft_add(st, {'\n'})
			case "up", "down":
				if !asking do break
				cnt := q.approvals > 0 ? len(phone_approval_options(&q.approval)) : len(q.ask.questions[clamp(len(st.answers), 0, len(q.ask.questions) - 1)].options)
				if cnt > 0 do st.sel = name == "down" ? (st.sel + 1) % cnt : (st.sel <= 0 ? cnt - 1 : st.sel - 1)
			case "escape":
				if q.fresh do break
				do_ := Phone_Chat_Do{tid = st.id, op = .Stop, keys = keys[:]}
				if q.approvals > 0 do do_.op, do_.item, do_.decision = .Approve, q.approval.id, "deny"
				else if len(q.ask.id) > 0 do do_.op, do_.item = .Dismiss, q.ask.id
				else if !q.busy do break
				_ = phone_on_main(&do_, phone_chat_do)
				_ = peek(st, &q)
			}
			continue
		case c == '\r' && !st.pasting:
			if len(strings.trim_space(string(st.draft[:]))) > 0 {
				do_ := submit(st, &q, string(st.draft[:]), "", "", nil, keys[:])
				delete(do_.out_id)
				clear(&st.draft)
				_ = peek(st, &q)
			} else if asking && !q.fresh {
				do_ := Phone_Chat_Do{tid = st.id, keys = keys[:]}
				if len(q.ask.id) > 0 && q.approvals == 0 && q.ask.questions[clamp(len(st.answers), 0, len(q.ask.questions) - 1)].multi_select {
					if st.picked != 0 do answer(st, &q, picked_text(&q.ask.questions[len(st.answers)], st.picked), &do_)
				} else if st.sel >= 0 do _ = pick(st, &q, fmt.tprintf("%d", st.sel + 1), &do_)
				_ = peek(st, &q)
			}
		case c == '\r' || c == '\n': draft_add(st, {'\n'})
		case c == 0x7f || c == 0x08:
			n := len(st.draft)
			if n > 0 {
				n -= 1
				for n > 0 && st.draft[n] & 0xC0 == 0x80 do n -= 1
				resize(&st.draft, n)
			}
		case c == 0x15: clear(&st.draft)
		case c == 0x17:
			s := strings.trim_right(string(st.draft[:]), " ")
			k := strings.last_index_byte(s, ' ') + 1
			resize(&st.draft, k)
		case c == 0x03:
			if len(st.draft) > 0 do clear(&st.draft)
			else if q.busy {
				do_ := Phone_Chat_Do{tid = st.id, op = .Stop, keys = keys[:]}
				_ = phone_on_main(&do_, phone_chat_do)
				_ = peek(st, &q)
			}
		case c == '\t': draft_add(st, {' ', ' '})
		case c < 0x20:
		case:
			digit := c >= '1' && c <= '9' || (q.approvals > 0 && (c == 'y' || c == 'n'))
			if asking && digit && len(st.draft) == 0 && !st.pasting && len(b) == 1 {
				if !q.fresh {
					do_ := Phone_Chat_Do{tid = st.id, keys = keys[:]}
					if pick(st, &q, string(b[i:i + 1]), &do_) {
						_ = peek(st, &q)
						break
					}
				} else do break
			}
			j := i + 1
			for j < len(b) && b[j] >= 0x20 && b[j] != 0x7f do j += 1
			draft_add(st, b[i:j])
			i = j
			continue
		}
		i += 1
	}
	phone_ledger_add(key)
	return true
}

@(private = "file")
draft_add :: proc(st: ^Phone_Chat_State, b: []u8) {
	if len(st.draft) + len(b) <= PHONE_DRAFT_MAX do append(&st.draft, ..b)
}

@(private = "file")
escape :: proc(b: []u8) -> (n: int, name: string) {
	if len(b) == 1 do return 1, "escape"
	if b[1] == '\r' || b[1] == '\n' do return 2, "newline"
	if b[1] != '[' && b[1] != 'O' do return 1, "escape"
	i := 2
	for i < len(b) && !(b[i] >= 0x40 && b[i] <= 0x7e) do i += 1
	if i >= len(b) do return len(b), ""
	switch string(b[2:i + 1]) {
	case "A": name = "up"
	case "B": name = "down"
	case "200~": name = "paste"
	case "201~": name = "paste-end"
	}
	return i + 1, name
}

phone_chat_resize :: proc(id: string, cols, rows: int) {
	st := phone_chat_state(id)
	sync.mutex_lock(&st.mu)
	st.cols, st.rows = clamp(cols, 20, 240), clamp(rows, 8, 120)
	sync.mutex_unlock(&st.mu)
	phone_notify(.Chat, id)
}

_ :: json.Null
