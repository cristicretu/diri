package diri

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"

// ═════════════════════════════════════════════════════════════════════════════
// SESSION HISTORY (⌘Y): every past session in one list.
//
// Rows come from three places:
//   - Diri chat threads (the daemon's state, archived ones included)        GUI
//   - Diri terminal sessions running an agent CLI (this run's sidebar)      TUI
//   - Claude Code / Codex sessions on disk that Diri never saw: the
//     `sessions` table of the search index (search_index.odin), which
//     already follows ~/.claude/projects, ~/.claude/history.jsonl,
//     ~/.codex/sessions and ~/.codex/history.jsonl incrementally.
// This file holds the data side: loading (background), merging, day buckets,
// ranking and resume planning. history_palette.odin draws it.
// ═════════════════════════════════════════════════════════════════════════════

Hist_Kind :: enum u8 {
	Diri_Chat,
	Diri_Terminal,
	Transcript, // on disk, not in Diri
}

Hist_Origin :: enum u8 {
	Unknown,
	Gui, // headless runs: Diri chat, T3 Code, `claude -p` (sdk-cli), `codex exec`, Codex Desktop
	Tui, // interactive CLI in a terminal
}

Hist_Bucket :: enum u8 {
	Today,
	Yesterday,
	This_Week,
	Older,
}

Hist_Section :: enum u8 {
	Today,
	Yesterday,
	This_Week,
	Older,
	Matches,     // typed query: title / first prompt / project
	In_Messages, // typed query: full-text hits only
}

Hist_Row :: struct {
	kind:      Hist_Kind,
	origin:    Hist_Origin,
	agent:     Tui_Agent_Kind, // provider identity for the logo (.Shell = unknown)
	source:    int,            // SRC_* (transcripts)
	archived:  bool,
	resumable: bool,           // transcript file still on disk
	ts:        i64,
	key:       string,         // Diri thread / agent id, or native session id
	sid:       string,         // native session id, when known
	title:     string,
	project:   string,         // folder shown in the subtitle (project root or cwd)
	cwd:       string,         // where the session ran
	prompt:    string,         // first prompt, clipped
	path:      string,         // transcript file
	journal:   bool,           // from the conversation journal: closed or lost, reopened on Enter
	closed:    bool,           // journal: closed on purpose (⌘W, ✕)
	working:   bool,           // journal: closed while its agent was still working
}

HIST_PROMPT_CLIP :: 200

// ── Day buckets ───────────────────────────────────────────────────────────────

// `today_start` is local midnight (diri_os_local_day_start_unix).
history_day_bucket :: proc(ts, today_start: i64) -> Hist_Bucket {
	if ts >= today_start do return .Today
	if ts >= today_start - 86400 do return .Yesterday
	if ts >= today_start - 6 * 86400 do return .This_Week
	return .Older
}

// ── Origin of an on-disk session (first lines of its transcript) ──────────────

// Claude Code stamps `"entrypoint":"cli"` on interactive sessions and `sdk-*` on `-p` runs. T3 Code
// puts its own name there.
// Codex stamps `"originator"` (codex-tui / codex_exec / Codex Desktop) and `"source"`.
history_origin_from_head :: proc(head: string, source: int) -> Hist_Origin {
	field :: proc(head, key: string) -> string {
		i := strings.index(head, key)
		if i < 0 do return ""
		rest := head[i + len(key):]
		e := strings.index_byte(rest, '"')
		return e < 0 ? "" : rest[:e]
	}
	switch source {
	case SRC_CLAUDE_HISTORY, SRC_CODEX_HISTORY:
		return .Tui // only interactive sessions write history.jsonl
	case SRC_CLAUDE:
		ep := field(head, `"entrypoint":"`)
		if ep == "cli" do return .Tui
		if strings.has_prefix(ep, "sdk") || ep == "t3-code" do return .Gui
		return .Unknown
	case SRC_CODEX:
		orig := field(head, `"originator":"`)
		if strings.contains(orig, "tui") || orig == "codex_cli_rs" do return .Tui
		if len(orig) > 0 do return .Gui
		switch field(head, `"source":"`) {
		case "cli":           return .Tui
		case "exec", "vscode": return .Gui
		}
	case SRC_OPENCODE:
		return .Gui // opens in a Diri OpenCode chat on Enter; ⌥Enter resumes in a terminal (`opencode -s`)
	}
	return .Unknown
}

history_agent_for_source :: proc(source: int) -> Tui_Agent_Kind {
	switch source {
	case SRC_CLAUDE, SRC_CLAUDE_HISTORY: return .Claude
	case SRC_CODEX, SRC_CODEX_HISTORY:   return .Codex
	case SRC_GEMINI_HISTORY:             return .Gemini
	case SRC_OPENCODE:                   return .OpenCode
	}
	return .Shell
}

// ── Background: transcript rows from the search index ────────────────────────

Hist_Load_Stats :: struct {
	rows:      int,
	by_source: [7]int, // indexed by SRC_*
	peeked:    int,    // transcripts whose origin was read this pass
}

// Reads every indexed on-disk session, newest first. Strings live in `allocator`.
// Origins not yet known are read from the transcript head and cached in `origins`
// through `writer` (optional; nil in read-only callers).
history_load_transcript_rows :: proc(db, writer: Sqlite3, mu: ^sync.Mutex, out: ^[dynamic]Hist_Row, allocator: mem.Allocator) -> (stats: Hist_Load_Stats) {
	if db == nil do return
	with_origin := true
	st := sq_prepare(db, `SELECT s.sid, s.source, s.cwd, s.title, s.path, s.ts, COALESCE(o.origin, -1),
		(SELECT substr(f.body, 1, 200) FROM docs d JOIN fts f ON f.rowid = d.id WHERE d.kind = 2 AND d.key = s.sid AND d.idx = 0)
		FROM sessions s LEFT JOIN origins o ON o.sid = s.sid ORDER BY s.ts DESC`)
	if st == nil {
		with_origin = false // an index created before the origins table
		st = sq_prepare(db, `SELECT s.sid, s.source, s.cwd, s.title, s.path, s.ts, -1,
			(SELECT substr(f.body, 1, 200) FROM docs d JOIN fts f ON f.rowid = d.id WHERE d.kind = 2 AND d.key = s.sid AND d.idx = 0)
			FROM sessions s ORDER BY s.ts DESC`)
	}
	if st == nil do return
	defer sqlite3_finalize(st)

	Learned :: struct {
		sid:    string,
		origin: Hist_Origin,
	}
	learned := make([dynamic]Learned, 0, 64, context.temp_allocator)
	head_buf := make([]u8, 64 * 1024, context.temp_allocator)
	for sqlite3_step(st) == SQLITE_ROW {
		r: Hist_Row
		r.kind = .Transcript
		r.source = int(sq_col_i64(st, 1))
		r.agent = history_agent_for_source(r.source)
		r.sid = strings.clone(sq_col_str(st, 0), allocator)
		r.key = r.sid
		r.cwd = strings.clone(sq_col_str(st, 2), allocator)
		r.project = r.cwd
		r.title = strings.clone(sq_col_str(st, 3), allocator)
		r.path = strings.clone(sq_col_str(st, 4), allocator)
		r.ts = sq_col_i64(st, 5)
		r.prompt = strings.clone(history_one_line(sq_col_str(st, 7), HIST_PROMPT_CLIP), allocator)
		r.resumable = (r.source == SRC_CLAUDE || r.source == SRC_CODEX || r.source == SRC_OPENCODE) && len(r.path) > 0 && os.exists(r.path)
		o := sq_col_i64(st, 6)
		if o >= 0 && o <= i64(max(Hist_Origin)) {
			r.origin = Hist_Origin(o)
		} else {
			head := ""
			if r.resumable && r.source != SRC_OPENCODE do head = read_file_head(r.path, head_buf)
			r.origin = history_origin_from_head(head, r.source)
			stats.peeked += 1
			if r.origin != .Unknown || r.resumable do append(&learned, Learned{strings.clone(r.sid, context.temp_allocator), r.origin})
		}
		append(out, r)
		stats.rows += 1
		if r.source >= 0 && r.source < len(stats.by_source) do stats.by_source[r.source] += 1
	}
	if writer != nil && with_origin && len(learned) > 0 {
		if mu != nil do sync.mutex_lock(mu)
		defer if mu != nil do sync.mutex_unlock(mu)
		_ = sq_exec(writer, "BEGIN")
		for l in learned do _ = sq_run(writer, "INSERT OR REPLACE INTO origins(sid, origin) VALUES(?,?)", l.sid, int(l.origin))
		_ = sq_exec(writer, "COMMIT")
	}
	return
}

// First line-ish of a prompt: whitespace runs collapsed, clipped on a UTF-8 boundary.
history_one_line :: proc(s: string, max_bytes: int, allocator := context.temp_allocator) -> string {
	t := strings.trim_space(s)
	if len(t) == 0 do return ""
	t = clip_utf8(t, max_bytes)
	b := make([]u8, len(t), allocator)
	n := 0
	space := false
	for i in 0 ..< len(t) {
		ch := t[i]
		if ch == '\n' || ch == '\r' || ch == '\t' || ch == ' ' {
			space = true
			continue
		}
		if space && n > 0 {
			b[n] = ' '
			n += 1
		}
		space = false
		b[n] = ch
		n += 1
	}
	return string(b[:n])
}

// ── Main thread: Diri rows ───────────────────────────────────────────────────

history_provider_agent :: proc(p: Agent_Provider) -> Tui_Agent_Kind {
	switch p {
	case .Claude: return .Claude
	case .Codex:  return .Codex
	case .Gemini: return .Gemini
	case .Grok:   return .Grok
	case .Acp:    return .Generic
	}
	return .Claude
}

history_acp_agent_kind :: proc(model_or_agent: string) -> (Tui_Agent_Kind, bool) {
	base, _ := acp_model_split(model_or_agent)
	if !strings.has_prefix(base, ACP_MODEL_PREFIX) do return .Generic, false
	return term_identify_agent_from_str(base[len(ACP_MODEL_PREFIX):])
}

history_thread_agent :: proc(th: ^Store_Thread) -> Tui_Agent_Kind {
	if len(th.acp_agent) > 0 {
		if ag, ok := history_acp_agent_kind(th.acp_agent); ok do return ag
	}
	if len(th.model_id) > 0 && strings.has_prefix(th.model_id, ACP_MODEL_PREFIX) {
		if ag, ok := history_acp_agent_kind(th.model_id); ok do return ag
		return .Generic
	}
	if p, answered := th.last_provider.?; answered {
		switch p {
		case .Claude: return .Claude
		case .Codex:  return .Codex
		case .Gemini: return .Gemini
		case .Grok:   return .Grok
		case .Acp: // which agent is in its model
		}
	}
	if len(th.model_id) > 0 do return history_provider_agent(model_spec_by_id(th.model_id).provider)
	return .Shell
}

// Diri chat threads (state) and agent terminals (sidebar). Strings are cloned into `allocator`.
history_collect_diri_rows :: proc(app: ^App_State, out: ^[dynamic]Hist_Row, allocator: mem.Allocator) {
	st := &app.client.state
	for &th in st.threads {
		if len(th.id) == 0 do continue
		r: Hist_Row
		r.kind = .Diri_Chat
		r.origin = .Gui
		r.agent = history_thread_agent(&th)
		r.archived = th.archived
		r.ts = th.updated_at
		r.key = strings.clone(th.id, allocator)
		sid := th.claude_sid
		if r.agent == .Codex && len(th.codex_sid) > 0 do sid = th.codex_sid
		if r.agent == .Gemini && len(th.gemini_sid) > 0 do sid = th.gemini_sid
		if (r.agent == .Grok || r.agent == .Cursor) && len(th.grok_sid) > 0 do sid = th.grok_sid
		if len(th.acp_sid) > 0 && (r.agent == .OpenCode || r.agent == .Generic || strings.has_prefix(th.model_id, ACP_MODEL_PREFIX)) do sid = th.acp_sid
		if len(sid) == 0 do sid = len(th.codex_sid) > 0 ? th.codex_sid : (len(th.gemini_sid) > 0 ? th.gemini_sid : (len(th.grok_sid) > 0 ? th.grok_sid : th.acp_sid))
		r.sid = strings.clone(sid, allocator)
		first := ""
		for &m in th.messages[min(th.blank, len(th.messages)):] {
			if m.from_user && len(strings.trim_space(m.text)) > 0 {
				first = m.text
				break
			}
		}
		r.prompt = strings.clone(history_one_line(first, HIST_PROMPT_CLIP), allocator)
		r.title = strings.clone(strings.trim_space(th.title), allocator)
		r.cwd = strings.clone(th.cwd, allocator)
		proj := th.cwd
		if th.group_idx >= 0 && th.group_idx < len(st.groups) && len(st.groups[th.group_idx].path) > 0 {
			proj = st.groups[th.group_idx].path
		}
		r.project = strings.clone(proj, allocator)
		append(out, r)
	}
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if row_kind(a) != .Terminal do continue
		if row_term_agent(a) == .Shell && len(row_resume_id(a)) == 0 do continue
		if row_dup_hidden(a) do continue // dup_resume.odin
		r: Hist_Row
		r.kind = .Diri_Terminal
		r.origin = .Tui
		r.agent = row_term_agent(a)
		r.archived = a.archived
		r.ts = a.sort_ts
		r.key = strings.clone(agent_id(a), allocator)
		r.sid = strings.clone(row_resume_id(a), allocator)
		r.title = strings.clone(agent_title(a, app.locale), allocator)
		r.cwd = strings.clone(row_cwd(a), allocator)
		r.project = a.project_path_len > 0 ? strings.clone(string(a.project_path_buf[:a.project_path_len]), allocator) : r.cwd
		append(out, r)
	}
}

// ── Merge ─────────────────────────────────────────────────────────────────────

// Diri rows first, then on-disk sessions Diri does not already show, newest first.
// A Diri row hides the transcript of the same session (by native id, or the `rs-<id>`
// thread a resume created). An agent terminal without a known session id claims the
// newest same-agent transcript that ran in its folder after the terminal opened.
history_merge :: proc(diri, tr: []Hist_Row, out: ^[dynamic]Hist_Row) {
	clear(out)
	in_diri := make(map[string]bool, len(diri) * 2 + 8, context.temp_allocator)
	for &r in diri {
		if len(r.sid) > 0 do in_diri[r.sid] = true
		if r.kind == .Diri_Chat && strings.has_prefix(r.key, "rs-") do in_diri[r.key[3:]] = true
	}
	claimed := make([]bool, len(tr), context.temp_allocator)
	// Journal rows (thread_journal.odin): only conversations the live state no longer has; they
	// hide their own transcripts like live rows do.
	live_keys := make(map[string]bool, len(diri) + 8, context.temp_allocator)
	for &r in diri do live_keys[r.key] = true
	for &r, i in tr {
		if !r.journal do continue
		if live_keys[r.key] {
			claimed[i] = true
		} else if len(r.sid) > 0 {
			in_diri[r.sid] = true
		}
	}
	for &r, i in tr {
		if r.journal do continue
		if in_diri[r.sid] || in_diri[search_safe_id(r.sid)] do claimed[i] = true
	}
	for d in diri {
		row := d
		if row.kind == .Diri_Terminal && len(row.sid) == 0 && (row.agent == .Claude || row.agent == .Codex || row.agent == .OpenCode) && len(row.cwd) > 0 {
			for &t, i in tr {
				if claimed[i] || t.agent != row.agent || t.ts < row.ts - 300 do continue
				if strings.trim_right(t.cwd, "/") != strings.trim_right(row.cwd, "/") do continue
				claimed[i] = true
				row.sid = t.sid
				if len(row.prompt) == 0 do row.prompt = t.prompt
				if t.ts > row.ts do row.ts = t.ts
				break
			}
		}
		append(out, row)
	}
	for &t, i in tr {
		if !claimed[i] do append(out, t)
	}
	slice.stable_sort_by(out[:], proc(a, b: Hist_Row) -> bool { return a.ts > b.ts })
}

// ── View: grouping, filtering and ranking ────────────────────────────────────

Hist_Item :: struct {
	row:      i32,
	section:  Hist_Section,
	hl_count: u8,
	hl:       [4][2]u16, // highlighted byte ranges in the title
	score:    f32,
}

Hist_View :: struct {
	items:     [dynamic]Hist_Item,
	item_y:    [dynamic]f32, // row top inside the list content
	hdr_y:     [dynamic]f32,
	hdr_sec:   [dynamic]Hist_Section,
	content_h: f32,
}

HIST_ROW_H        :: f32(34.0)
HIST_HDR_H        :: f32(26.0)
HIST_MAX_CONTENT  :: 200 // full-text-only rows listed for a query

history_view_destroy :: proc(v: ^Hist_View) {
	delete(v.items)
	delete(v.item_y)
	delete(v.hdr_y)
	delete(v.hdr_sec)
	v^ = {}
}

history_row_title :: proc(r: ^Hist_Row) -> string {
	if len(r.title) > 0 do return r.title
	return r.prompt
}

Hist_Tokens :: struct {
	tok:   [8]string,
	count: int,
	whole: string,
}

history_tokenize :: proc(query: string) -> Hist_Tokens {
	t: Hist_Tokens
	t.whole = strings.trim_space(query)
	q := t.whole
	for t.count < len(t.tok) {
		q = strings.trim_left_space(q)
		if len(q) == 0 do break
		e := 0
		for e < len(q) && q[e] != ' ' && q[e] != '\t' do e += 1
		t.tok[t.count] = q[:e]
		t.count += 1
		q = q[e:]
	}
	return t
}

// Where `tok` best matches `field`: 2 = at a word start, 1 = inside a word, 0 = absent.
history_match_quality :: proc(field, tok: string) -> (q: int, at: int) {
	at = -1
	from := 0
	for from <= len(field) - len(tok) {
		i := index_fold(field[from:], tok)
		if i < 0 do break
		i += from
		if at < 0 do at = i
		if i == 0 || !is_word_byte(field[i - 1]) do return 2, i
		from = i + 1
	}
	if at >= 0 do return 1, at
	return 0, -1
}

// Score of a row for a query (0 = no match), with field weights: the title counts
// fully, the first prompt less, the project folder least. Fills title highlight ranges.
history_score_row :: proc(r: ^Hist_Row, toks: ^Hist_Tokens, now: i64, item: ^Hist_Item) -> f32 {
	if toks.count == 0 do return 0
	title := history_row_title(r)
	proj := r.project
	if sl := strings.last_index_byte(strings.trim_right(proj, "/"), '/'); sl >= 0 do proj = strings.trim_right(proj, "/")[sl + 1:]
	total: f32 = 0
	item.hl_count = 0
	for ti in 0 ..< toks.count {
		tok := toks.tok[ti]
		best: f32 = 0
		if q, at := history_match_quality(title, tok); q > 0 {
			best = at == 0 ? 1.1 : (q == 2 ? 1.0 : 0.7) // title prefix > word start > inside a word
			if item.hl_count < 4 && at + len(tok) <= 65535 {
				item.hl[item.hl_count] = {u16(at), u16(at + len(tok))}
				item.hl_count += 1
			}
		}
		if best < 0.6 {
			if q, _ := history_match_quality(r.prompt, tok); q > 0 do best = max(best, q == 2 ? 0.6 : 0.45)
		}
		if best < 0.3 {
			if q, _ := history_match_quality(proj, tok); q > 0 do best = max(best, q == 2 ? 0.3 : 0.2)
		}
		if best == 0 do return 0
		total += best
	}
	score := total / f32(toks.count)
	if toks.count > 1 && index_fold(title, toks.whole) >= 0 do score += 0.5 // the whole phrase, in order
	// Recency breaks near-ties: a week-old match keeps half of the boost.
	age_days := f32(max(0, now - r.ts)) / 86400.0
	score += 0.05 / (1.0 + age_days / 7.0)
	// Highlights sorted by start for the line renderer.
	if item.hl_count > 1 {
		slice.sort_by(item.hl[:item.hl_count], proc(a, b: [2]u16) -> bool { return a[0] < b[0] })
	}
	return score
}

// Builds the list: empty query -> every row by day; a query -> ranked field matches,
// then sessions found only in their message text (`content_keys`, newest first).
history_build_view :: proc(rows: []Hist_Row, query: string, content_keys: []string, today_start, now: i64, v: ^Hist_View) {
	clear(&v.items)
	toks := history_tokenize(query)
	if toks.count == 0 {
		for i in 0 ..< len(rows) {
			b := history_day_bucket(rows[i].ts, today_start)
			append(&v.items, Hist_Item{row = i32(i), section = Hist_Section(b)})
		}
	} else {
		listed := make([]bool, len(rows), context.temp_allocator)
		for i in 0 ..< len(rows) {
			it := Hist_Item{row = i32(i), section = .Matches}
			s := history_score_row(&rows[i], &toks, now, &it)
			if s <= 0 do continue
			it.score = s
			listed[i] = true
			append(&v.items, it)
		}
		slice.stable_sort_by(v.items[:], proc(a, b: Hist_Item) -> bool { return a.score > b.score })
		if len(content_keys) > 0 {
			by_key := make(map[string]int, len(rows) * 2, context.temp_allocator)
			for i := len(rows) - 1; i >= 0; i -= 1 {
				by_key[rows[i].key] = i
				if len(rows[i].sid) > 0 do by_key[rows[i].sid] = i
			}
			added := 0
			for k in content_keys {
				i, ok := by_key[k]
				if !ok || listed[i] do continue
				listed[i] = true
				append(&v.items, Hist_Item{row = i32(i), section = .In_Messages})
				added += 1
				if added >= HIST_MAX_CONTENT do break
			}
		}
	}
	history_view_layout(v)
}

history_view_layout :: proc(v: ^Hist_View) {
	clear(&v.item_y)
	clear(&v.hdr_y)
	clear(&v.hdr_sec)
	y: f32 = 0
	for it, i in v.items {
		if i == 0 || it.section != v.items[i - 1].section {
			if i > 0 do y += 6
			append(&v.hdr_y, y)
			append(&v.hdr_sec, it.section)
			y += HIST_HDR_H
		}
		append(&v.item_y, y)
		y += HIST_ROW_H
	}
	v.content_h = y
}

// ── Opening a row ─────────────────────────────────────────────────────────────

Hist_Action :: enum u8 {
	None,
	Select,          // live Diri row
	Unarchive,       // archived Diri row: unarchive, then select
	Resume_Terminal, // on-disk session -> agent terminal running the CLI's resume
	Resume_Chat,     // on-disk session -> Diri chat thread (daemon resume_session)
	Reopen,          // journal-only Diri chat -> back in the sidebar (thread_journal.odin)
}

// Enter opens a session the way it was used: terminal sessions in a terminal, headless ones
// as a chat. `alt` (⌥Enter) picks the other way when it exists. A session whose transcript is
// gone cannot be resumed by its CLI, so it comes back as a chat seeded with its prompts.
history_action_for :: proc(r: ^Hist_Row, alt: bool) -> Hist_Action {
	switch r.kind {
	case .Diri_Chat, .Diri_Terminal:
		if r.journal do return .Reopen
		return r.archived ? .Unarchive : .Select
	case .Transcript:
		if !r.resumable do return .Resume_Chat
		tui := r.origin != .Gui
		if alt do tui = !tui
		return tui ? .Resume_Terminal : .Resume_Chat
	}
	return .None
}

// The exact argv a terminal resume runs (never a shell string): `claude --resume <id>` /
// `codex resume <id>`. Empty when the agent or id cannot be resumed safely.
history_resume_argv :: proc(r: ^Hist_Row, allocator := context.temp_allocator) -> []string {
	argv: [6]cstring
	n := agent_resume_argv(r.agent, r.sid, &argv, allocator)
	if n < 3 do return nil // no id: that would start a new session, not resume this one
	out := make([]string, n, allocator)
	for i in 0 ..< n do out[i] = string(argv[i])
	return out
}

history_hit_for_row :: proc(r: ^Hist_Row) -> Search_Hit {
	h: Search_Hit
	h.kind = DOC_TITLE
	h.source = r.source
	h.ts = r.ts
	h.resumable = r.resumable
	h.key_len = set_buf(h.key_buf[:], r.sid)
	h.title_len = set_buf(h.title_buf[:], history_row_title(r))
	h.cwd_len = set_buf(h.cwd_buf[:], r.cwd)
	h.path_len = set_buf(h.path_buf[:], r.path)
	return h
}

// "~/fun/diri" for paths under $HOME; elsewhere the last two folders ("…/scratchpad/work").
history_home_relative :: proc(path, home: string, buf: []u8) -> string {
	p := strings.trim_right(path, "/")
	if len(home) > 1 && strings.has_prefix(p, home) && (len(p) == len(home) || p[len(home)] == '/') {
		return fmt.bprintf(buf, "~%s", p[len(home):])
	}
	if a := strings.last_index_byte(p, '/'); a > 0 {
		if b := strings.last_index_byte(p[:a], '/'); b > 0 do return fmt.bprintf(buf, "…%s", p[b:])
	}
	return p
}
