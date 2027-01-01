package diri

// What sits beside a session in its split: the agent in one pane knows what the other panes show.
//
// Pull (any agent with Diri's tools, GUI chats and terminal agents alike): diri_whoami asks the
// daemon {"op":"pane_context","session_id","request_id"} on its own connection; the daemon passes
// {"ev":"pane_context_req",…} to the app, which answers {"op":"pane_context_reply","request_id",
// "context":"<json>"} from its live layout; the daemon hands that back as {"ev":"pane_context",…}.
// Nothing is computed until a tool asks; with no app open the daemon says so at once. Its answer
// is whoami's "side_panes".
//
// Push (GUI chats): a prompt sent from a pane with neighbours carries a short <side-panes> block at
// its end, so "this function" resolves without a tool call. It goes only when it differs from the
// last one sent in that chat. The sent bubble shows the block's lines under the typed text, muted;
// the agent reads the same text. Terminal agents get nothing typed into them.
//
// Bounds: a Files selection rides along up to SIDE_SEL_PUSH bytes (SIDE_SEL_PULL when pulled), a
// terminal's screen up to SIDE_SCREEN_MAX, a chat's last SIDE_TURNS messages up to SIDE_TURN_MAX
// each. No environments, no credentials: only what the panes show.

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:strings"

SIDE_TAG_OPEN     :: "<side-panes>"
SIDE_TAG_CLOSE    :: "</side-panes>"
SIDE_SEL_PUSH     :: 1500
SIDE_SEL_PULL     :: 16000
SIDE_SCREEN_MAX   :: 4000
SIDE_TURNS        :: 4
SIDE_TURN_MAX     :: 700
SIDE_PULL_WAIT_MS :: 1500
SIDE_REPLY_MAX    :: 256 * 1024
SIDE_CAPTION_MAX  :: 4 // bubble lines

// ── Which panes ─────────────────────────────────────────────────────────────

// The split `self_ai` is in, and its pane there. self_ai < 0: the focused new-session pane.
side_split_of :: proc(app: ^App_State, self_ai: int) -> (si, self_pi: int) {
	if self_ai >= 0 do return find_split_for_agent(app, self_ai)
	si = split_active_index(app)
	if si < 0 do return -1, -1
	return si, app.splits[si].focused
}

// Panes of the split other than `self_pi`, new-session panes left out.
side_others :: proc(app: ^App_State, si, self_pi: int) -> (out: [MAX_SPLIT_PANES]int, n: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp := &app.splits[si]
	for pi in 0 ..< sp.pane_count {
		if pi == self_pi do continue
		ai := sp.panes[pi]
		if ai < 0 || ai >= app.agent_count do continue
		out[n] = pi
		n += 1
	}
	return
}

@(private = "file")
side_subtree_has :: proc(sp: ^Split_Tab, n, pane: int) -> bool {
	if n < 0 || n >= sp.node_count do return false
	nd := sp.nodes[n]
	if nd.dir == .Leaf do return int(nd.pane) == pane
	return side_subtree_has(sp, int(nd.a), pane) || side_subtree_has(sp, int(nd.b), pane)
}

// Where pane `other` is seen from pane `self`: "left", "right", "above" or "below".
side_relation :: proc(sp: ^Split_Tab, self_pi, other_pi: int) -> string {
	split_tree_ensure(sp)
	n := 0
	for _ in 0 ..< MAX_SPLIT_NODES {
		if n < 0 || n >= sp.node_count do break
		nd := sp.nodes[n]
		if nd.dir == .Leaf do break
		sa := side_subtree_has(sp, int(nd.a), self_pi)
		oa := side_subtree_has(sp, int(nd.a), other_pi)
		if sa == oa {
			n = sa ? int(nd.a) : int(nd.b)
			continue
		}
		if nd.dir == .Row do return sa ? "right" : "left"
		return sa ? "below" : "above"
	}
	return "beside"
}

// The id tools know a session by: a terminal's daemon id, else the row's id.
side_session_id :: proc(a: ^Agent_Thread) -> string {
	if row_kind(a) == .Terminal && len(row_dterm_id(a)) > 0 do return row_dterm_id(a)
	return agent_id(a)
}

side_find_caller :: proc(app: ^App_State, sid: string) -> int {
	if len(sid) == 0 do return -1
	if term_id_is_terminal(sid) {
		if i := dterm_agent_index(app, sid); i >= 0 do return i
	}
	return find_agent_idx_by_id(app, sid)
}

// ── Facts about one pane ────────────────────────────────────────────────────

Side_Files :: struct {
	doc:         ^File_Doc,
	root:        string,
	first, last: i32, // 1-based visible lines, 0 = not drawn yet
	has_sel:     bool,
	lo, hi:      Fd_Pos,
}

side_files_facts :: proc() -> (f: Side_Files) {
	f.root = g_dv.multi == nil && g_fv.idx != nil ? g_fv.idx.root : diff_view_cwd()
	d := g_fv.doc
	if d == nil do return
	f.doc = d
	if d.kind == .Text {
		n := fd_line_count(d)
		if g_fv.text_r.h > 0 && n > 0 {
			first := clamp(i32((g_fv.scroll.offset - FV_TEXT_PAD) / FV_LINE_H), 0, n - 1)
			last := clamp(first + i32(g_fv.text_r.h / FV_LINE_H), first, n - 1)
			f.first, f.last = first + 1, last + 1
		}
		f.lo, f.hi, f.has_sel = fd_sel(d)
		f.lo, f.hi = fd_clamp(d, f.lo), fd_clamp(d, f.hi)
		f.has_sel = f.has_sel && fd_pos_less(f.lo, f.hi)
	}
	return
}

@(private = "file")
side_ext :: proc(path: string) -> string {
	slash := strings.last_index_byte(path, '/')
	dot := strings.last_index_byte(path, '.')
	if dot <= slash + 1 || dot == len(path) - 1 do return ""
	return path[dot + 1:]
}

// Cuts `s` to at most `n` bytes on a rune boundary.
side_clip :: proc(s: string, n: int) -> (string, bool) {
	if len(s) <= n do return s, false
	cut := n
	for cut > 0 && (s[cut] & 0xC0) == 0x80 do cut -= 1
	return s[:cut], true
}

@(private = "file")
side_scope_word :: proc(s: Diff_Scope) -> string {
	switch s {
	case .Turn:        return "last turn"
	case .Uncommitted:
		switch g_dv.filter {
		case .All:      return "uncommitted"
		case .Staged:   return "staged"
		case .Unstaged: return "unstaged"
		}
	case .Branch:      return "branch"
	case .Commits:     return "commits"
	}
	return ""
}

// The file the Changes view shows at its top (or its selection), with the selected new-side lines.
side_changes_in_view :: proc() -> (path: string, sel_lo, sel_hi: i32) {
	v := &g_dv
	if v.res == nil || len(v.rows) == 0 || len(v.res.patch.files) == 0 do return
	fi := v.sel.active ? int(v.sel.file) : diff_nav_file(v)
	if fi < 0 || fi >= len(v.res.patch.files) do return
	f := &v.res.patch.files[fi]
	path = len(f.new_path) > 0 && f.new_path != "/dev/null" ? f.new_path : f.old_path
	if v.sel.active do sel_lo, sel_hi = min(v.sel.anchor, v.sel.head), max(v.sel.anchor, v.sel.head)
	return
}

@(private = "file")
side_term_screen :: proc(app: ^App_State, ai: int) -> (text: string, cut: bool) {
	ts := app_term_for_agent(app, ai)
	if ts == nil do return "", false
	lines := term_extract_screen_lines(ts, ts.use_alt ? &ts.alt : &ts.primary)
	s := strings.trim_right_space(strings.join(lines, "\n", context.temp_allocator))
	if len(s) <= SIDE_SCREEN_MAX do return s, false
	c := len(s) - SIDE_SCREEN_MAX
	for c < len(s) && (s[c] & 0xC0) == 0x80 do c += 1
	return s[c:], true
}

@(private = "file")
side_term_cwd :: proc(app: ^App_State, ai: int) -> string {
	if ts := app_term_for_agent(app, ai); ts != nil {
		if c := term_osc_cwd(ts); len(c) > 0 do return c
	}
	a := &app.agents[ai]
	if len(row_cwd(a)) > 0 do return row_cwd(a)
	return string(a.project_path_buf[:a.project_path_len])
}

@(private = "file")
side_title :: proc(a: ^Agent_Thread) -> string {
	return string(a.title_buf[:a.title_len])
}

// ── Push: the block a GUI prompt carries ────────────────────────────────────

// One line for a pane, as the agent and the person both read it. "" = nothing worth saying.
side_pane_line :: proc(app: ^App_State, ai: int, rel: string, sb: ^strings.Builder) {
	a := &app.agents[ai]
	switch row_kind(a) {
	case .Diff:
		if g_dv.mode == .Files {
			f := side_files_facts()
			if f.doc == nil do return
			d := f.doc
			fmt.sbprintf(sb, "Files (%s): %s", rel, fv_rel(d))
			switch d.kind {
			case .Image:   strings.write_string(sb, ", an image")
			case .Bytes:   fmt.sbprintf(sb, ", binary (%d bytes)", d.size)
			case .Missing: strings.write_string(sb, ", deleted")
			case .Text:
				n := fd_line_count(d)
				if f.first > 0 do fmt.sbprintf(sb, ", lines %d–%d of %d", f.first, f.last, n)
				if f.has_sel {
					fmt.sbprintf(sb, ", selected %d:%d–%d:%d", f.lo.line + 1, f.lo.col + 1, f.hi.line + 1, f.hi.col + 1)
				} else {
					fmt.sbprintf(sb, ", cursor at %d:%d", d.cur.line + 1, d.cur.col + 1)
				}
				if fd_dirty(d) do strings.write_string(sb, ", unsaved edits")
			}
			return
		}
		fmt.sbprintf(sb, "Changes (%s)", rel)
		if g_dv.res == nil {
			if m := g_dv.multi; m != nil && !m.loading && !m.scanning do fmt.sbprintf(sb, ": %s",changes_message(m))
			else do strings.write_string(sb, ": loading")
			return
		}
		count := len(g_dv.res.patch.files)
		if m := g_dv.multi; m != nil do count = len(m.snap.files)
		fmt.sbprintf(sb, ": %s, %d files", side_scope_word(g_dv.scope), count)
		if path, lo, hi := side_changes_in_view(); len(path) > 0 {
			fmt.sbprintf(sb, ", showing %s", path)
			if lo > 0 {
				fmt.sbprintf(sb, ", selected lines %d–%d", lo, hi)
			} else if d := side_changes_diff(); len(d.header) > 0 {
				fmt.sbprintf(sb, ", hunk %s", d.header)
			}
		}
	case .Chat:
		fmt.sbprintf(sb, "Chat (%s): \"%s\"", rel, side_title(a))
		if st := app_store_thread_for_agent(app, ai); st != nil {
			fmt.sbprintf(sb, " with %s", model_spec_by_id(st.model_id).label)
			if thread_working(st) do strings.write_string(sb, ", working")
		}
		fmt.sbprintf(sb, ", session %s", agent_id(a))
	case .Terminal:
		who := tui_agent_display_name(row_term_agent(a))
		fmt.sbprintf(sb, "%s (%s)", row_term_agent(a) == .Shell ? "Terminal" : fmt.tprintf("%s in a terminal", who), rel)
		if cwd := side_term_cwd(app, ai); len(cwd) > 0 do fmt.sbprintf(sb, ": %s", cwd)
		fmt.sbprintf(sb, ", session %s", side_session_id(a))
	case .Browser:
		fmt.sbprintf(sb, "Browser (%s)", rel)
		if bt := app_browser_for_agent(app, ai); bt != nil {
			// "text selected" first: the bubble's caption is one line and cuts the end.
			if pg := side_page_for(app, ai); pg != nil && len(pg.selection) > 0 do strings.write_string(sb, ", text selected")
			t := browser_tab_title(bt)
			if len(t) > 0 do fmt.sbprintf(sb, ": \"%s\"", t)
			fmt.sbprintf(sb, len(t) > 0 ? " %s" : ": %s", browser_tab_url(bt))
		}
	case .Phone:
		phone_side_pane_line(app_phone_for_agent(app, ai), rel, sb)
	case .Note:
		fmt.sbprintf(sb, "Note (%s): \"%s\"", rel, side_title(a))
		if len(row_note_id(a)) > 0 do fmt.sbprintf(sb, ", note %s", row_note_id(a))
	case .Plugin:
		fmt.sbprintf(sb, "Plugin (%s): \"%s\"", rel, side_title(a))
		if pid := row_plugin_id(a); len(pid) > 0 do fmt.sbprintf(sb, ", plugin %s", pid)
	}
}

// The <side-panes> block for a prompt sent from `self_ai` (-1: the focused new-session pane).
// "" when the pane has no neighbours. `hint`: the agent has diri_whoami.
side_panes_block :: proc(app: ^App_State, self_ai: int, hint := true, allocator := context.temp_allocator) -> string {
	si, self_pi := side_split_of(app, self_ai)
	others, n := side_others(app, si, self_pi)
	if n == 0 do return ""
	sp := &app.splits[si]
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, SIDE_TAG_OPEN)
	strings.write_string(&sb, hint ? "\nOpen beside this chat (diri_whoami reads more):" : "\nOpen beside this chat:")
	lines := 0
	for k in 0 ..< n {
		pi := others[k]
		line := strings.builder_make(context.temp_allocator)
		side_pane_line(app, sp.panes[pi], side_relation(sp, self_pi, pi), &line)
		if strings.builder_len(line) == 0 do continue
		strings.write_string(&sb, "\n- ")
		strings.write_string(&sb, strings.to_string(line))
		lines += 1
		// A Files selection goes along, so "this" is the selected code itself.
		if row_kind(&app.agents[sp.panes[pi]]) == .Diff && g_dv.mode == .Files {
			f := side_files_facts()
			if f.doc != nil && f.has_sel {
				txt := fd_text_range(f.doc, f.lo, f.hi)
				body, cut := side_clip(txt, SIDE_SEL_PUSH)
				fence := strings.contains(body, "```") ? "````" : "```"
				fmt.sbprintf(&sb, "\n%s%s\n%s\n%s", fence, side_ext(fv_rel(f.doc)), strings.trim_right(body, "\n"), fence)
				if cut do fmt.sbprintf(&sb, "\n(first %d of %d bytes)", len(body), len(txt))
			}
		}
		// The diff lines selected (or the hunk in view) in Changes.
		if row_kind(&app.agents[sp.panes[pi]]) == .Diff && g_dv.mode == .Changes {
			if d := side_changes_diff(); len(d.text) > 0 do side_write_fence(&sb, "diff", d.text, SIDE_SEL_PUSH)
		}
		// Text selected on a page.
		if row_kind(&app.agents[sp.panes[pi]]) == .Browser {
			if pg := side_page_for(app, sp.panes[pi]); pg != nil && len(pg.selection) > 0 do side_write_fence(&sb, "text", pg.selection, SIDE_SEL_PUSH)
		}
		// Sanitized untrusted context exported by a plugin pane.
		if row_kind(&app.agents[sp.panes[pi]]) == .Plugin {
			if pctx := plugin_tab_side_context(app, sp.panes[pi]); len(pctx) > 0 {
				strings.write_byte(&sb, '\n')
				strings.write_string(&sb, pctx)
			}
		}
	}
	if lines == 0 do return ""
	strings.write_byte(&sb, '\n')
	strings.write_string(&sb, SIDE_TAG_CLOSE)
	return strings.to_string(sb)
}

// Last block sent per chat, so an unchanged view goes once.
@(private = "file")
g_side_sent: map[string]u64

// The prompt with the side-panes block appended when the sending pane has neighbours and the
// block differs from the last one this chat got.
side_panes_attach :: proc(app: ^App_State, prompt: string) -> string {
	if len(prompt) == 0 do return prompt
	self_ai := app.active_agent >= 0 && app.active_agent < app.agent_count ? app.active_agent : -1
	if self_ai >= 0 && row_kind(&app.agents[self_ai]) != .Chat do return prompt
	tid := self_ai >= 0 ? agent_id(&app.agents[self_ai]) : ""
	remote := false
	if st := app_store_thread_for_agent(app, self_ai); st != nil do remote = len(st.host) > 0
	block := side_panes_block(app, self_ai, hint = !remote)
	if len(block) == 0 do return prompt
	h := hash.fnv64a(transmute([]u8)block)
	if len(tid) > 0 {
		if old, ok := g_side_sent[tid]; ok && old == h do return prompt
		if len(g_side_sent) >= 256 {
			for k in g_side_sent do delete(k)
			clear(&g_side_sent)
		}
		if _, ok := g_side_sent[tid]; ok {
			g_side_sent[tid] = h
		} else {
			g_side_sent[strings.clone(tid)] = h
		}
	}
	return strings.concatenate({strings.trim_right(prompt, " \t\r\n"), "\n\n", block})
}

// ── The block inside a sent prompt ──────────────────────────────────────────

// Splits a trailing <side-panes> block off a prompt. `block` is "" when there is none.
prompt_split_side :: proc(text: string) -> (body, block: string) {
	t := strings.trim_right(text, " \t\r\n")
	if !strings.has_suffix(t, SIDE_TAG_CLOSE) do return text, ""
	i := strings.last_index(t, "\n" + SIDE_TAG_OPEN)
	if i < 0 {
		if strings.has_prefix(t, SIDE_TAG_OPEN) do return "", t
		return text, ""
	}
	return strings.trim_right(t[:i], " \t\r\n"), t[i + 1:]
}

prompt_strip_side :: proc(text: string) -> string {
	body, _ := prompt_split_side(text)
	return body
}

// The block's pane lines, as the bubble shows them (no header, no selected code).
side_caption_lines :: proc(block: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 4, allocator)
	rest := block
	in_fence := false
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_right(line, "\r")
		if strings.has_prefix(l, "```") {
			in_fence = !in_fence
			continue
		}
		if in_fence || !strings.has_prefix(l, "- ") do continue
		if len(out) >= SIDE_CAPTION_MAX do break
		shown := l[2:]
		// Ids are for the agent; the person knows the pane by its name.
		for cut in ([]string{", session ", ", note "}) {
			if i := strings.index(shown, cut); i > 0 do shown = shown[:i]
		}
		append(&out, shown)
	}
	return out[:]
}

SIDE_CAPTION_GAP :: f32(6)
SIDE_CAPTION_LH  :: f32(18)

side_caption_pt :: proc(body_pt: f32) -> f32 {return max(10, body_pt - 2)}

@(private = "file")
side_all_caption_lines :: proc(text: string, allocator := context.temp_allocator) -> []string {
	no_side, side := prompt_split_side(text)
	no_sec, secrets := prompt_split_secrets(no_side, context.temp_allocator)
	_, pasted := prompt_split_pasted(no_sec, context.temp_allocator)
	if len(side) == 0 && len(pasted) == 0 && len(secrets) == 0 do return nil
	out := make([dynamic]string, 0, len(pasted) + len(secrets) + SIDE_CAPTION_MAX, allocator)
	for lbl in pasted do append(&out, lbl)
	for lbl in secrets do append(&out, lbl)
	if len(side) > 0 {
		for l in side_caption_lines(side, context.temp_allocator) do append(&out, l)
	}
	return out[:]
}

// Height and width the caption adds to a bubble (0 without a block). Under no words it needs no gap.
side_caption_measure :: proc(text: string, max_w, body_pt: f32) -> (w, h: f32) {
	lines := side_all_caption_lines(text)
	if len(lines) == 0 do return 0, 0
	pt := side_caption_pt(body_pt)
	for l in lines do w = max(w, min(max_w, measure_text(l, pt)))
	words := prompt_strip_context(prompt_strip_pasted(prompt_strip_secrets(prompt_strip_side(text))))
	return w, (len(words) > 0 ? SIDE_CAPTION_GAP : 0) + f32(len(lines)) * SIDE_CAPTION_LH
}

// Draws the caption lines at (x, y), muted, one line each.
side_caption_draw :: proc(dl: ^Draw_List, text: string, x, y, w, body_pt: f32, th: ^Theme) {
	lines := side_all_caption_lines(text)
	if len(lines) == 0 do return
	pt := side_caption_pt(body_pt)
	cy := y + SIDE_CAPTION_GAP
	for l in lines {
		draw_text_ellipsized(dl, l, x, Rect{x, cy, w, SIDE_CAPTION_LH}, w, pt, th.text_muted)
		cy += SIDE_CAPTION_LH
	}
}

// ── Pull: the app's answer ──────────────────────────────────────────────────

@(private = "file")
side_kv :: proc(sb: ^strings.Builder, k, v: string) {
	fmt.sbprintf(sb, `,"%s":`, k)
	json_write_str(sb, v)
}

@(private = "file")
side_pos :: proc(sb: ^strings.Builder, k: string, p: Fd_Pos) {
	fmt.sbprintf(sb, `,"%s":{{"line":%d,"col":%d}}`, k, p.line + 1, p.col + 1)
}

side_pane_json :: proc(app: ^App_State, sb: ^strings.Builder, ai: int, rel: string, focused: bool) {
	a := &app.agents[ai]
	kind := "chat"
	switch row_kind(a) {
	case .Chat:     kind = "chat"
	case .Terminal: kind = "terminal"
	case .Browser:  kind = "browser"
	case .Phone:    kind = "phone"
	case .Note:     kind = "note"
	case .Diff:     kind = g_dv.mode == .Files ? "files" : "changes"
	case .Plugin:   kind = "plugin"
	}
	strings.write_string(sb, `{"kind":`)
	json_write_str(sb, kind)
	side_kv(sb, "position", rel)
	fmt.sbprintf(sb, `,"focused":%v`, focused)
	switch row_kind(a) {
	case .Diff:
		if g_dv.mode == .Files {
			f := side_files_facts()
			side_kv(sb, "root", f.root)
			if f.doc == nil {
				strings.write_string(sb, `,"path":null}`)
				return
			}
			d := f.doc
			side_kv(sb, "path", fv_rel(d))
			switch d.kind {
			case .Image:   side_kv(sb, "content", "image")
			case .Bytes:   side_kv(sb, "content", "binary")
			case .Missing: side_kv(sb, "content", "deleted")
			case .Text:    side_kv(sb, "content", "text")
			}
			fmt.sbprintf(sb, `,"size_bytes":%d`, d.size)
			if d.kind == .Text {
				fmt.sbprintf(sb, `,"line_count":%d`, fd_line_count(d))
				if f.first > 0 do fmt.sbprintf(sb, `,"visible_lines":[%d,%d]`, f.first, f.last)
				side_pos(sb, "cursor", d.cur)
				if f.has_sel {
					txt := fd_text_range(d, f.lo, f.hi)
					body, cut := side_clip(txt, SIDE_SEL_PULL)
					strings.write_string(sb, `,"selection":{"from":`)
					fmt.sbprintf(sb, `{{"line":%d,"col":%d}},"to":{{"line":%d,"col":%d}},"text":`, f.lo.line + 1, f.lo.col + 1, f.hi.line + 1, f.hi.col + 1)
					json_write_str(sb, body)
					fmt.sbprintf(sb, `,"truncated":%v,"bytes":%d}}`, cut, len(txt))
				}
				fmt.sbprintf(sb, `,"unsaved_edits":%v`, fd_dirty(d))
			}
			strings.write_byte(sb, '}')
			return
		}
		side_kv(sb, "root", diff_view_cwd())
		if g_dv.res == nil {
			if m := g_dv.multi; m != nil && !m.loading && !m.scanning {
				side_kv(sb,"status",changes_message(m))
				strings.write_byte(sb,'}')
			} else do strings.write_string(sb, `,"loading":true}`)
			return
		}
		side_kv(sb, "scope", side_scope_word(g_dv.scope))
		adds, dels := 0, 0
		for f in g_dv.res.patch.files {
			adds += f.additions
			dels += f.deletions
		}
		if m := g_dv.multi; m != nil do fmt.sbprintf(sb,`,"files":%d,"partial":%v`,len(m.snap.files),len(m.snap.issues)>0)
		else do fmt.sbprintf(sb, `,"files":%d,"additions":%d,"deletions":%d`, len(g_dv.res.patch.files), adds, dels)
		if path, lo, hi := side_changes_in_view(); len(path) > 0 {
			side_kv(sb, "showing", path)
			if lo > 0 do fmt.sbprintf(sb, `,"selected_lines":[%d,%d]`, lo, hi)
		}
		if d := side_changes_diff(); len(d.text) > 0 {
			body, cut := side_clip(d.text, SIDE_SEL_PULL)
			fmt.sbprintf(sb, `,"diff":{{"of":"%s"`, d.selection ? "selection" : "hunk_in_view")
			if len(d.header) > 0 do side_kv(sb, "hunk", d.header)
			side_kv(sb, "text", body)
			fmt.sbprintf(sb, `,"truncated":%v,"bytes":%d}}`, cut, len(d.text))
		}
	case .Chat:
		side_kv(sb, "session_id", agent_id(a))
		side_kv(sb, "title", side_title(a))
		st := app_store_thread_for_agent(app, ai)
		if st == nil do break
		side_kv(sb, "model", model_spec_by_id(st.model_id).label)
		fmt.sbprintf(sb, `,"working":%v,"message_count":%d,"recent_messages":[`, thread_working(st), len(st.messages))
		from := max(0, len(st.messages) - SIDE_TURNS)
		for mi in from ..< len(st.messages) {
			m := &st.messages[mi]
			if mi > from do strings.write_byte(sb, ',')
			txt := m.from_user ? prompt_strip_side(m.text) : m.text
			body, cut := side_clip(txt, SIDE_TURN_MAX)
			fmt.sbprintf(sb, `{{"index":%d,"role":"%s","text":`, mi, m.from_user ? "user" : "assistant")
			json_write_str(sb, cut ? strings.concatenate({body, "…"}, context.temp_allocator) : body)
			strings.write_byte(sb, '}')
		}
		strings.write_byte(sb, ']')
	case .Terminal:
		side_kv(sb, "session_id", side_session_id(a))
		side_kv(sb, "title", side_title(a))
		side_kv(sb, "program", row_term_agent(a) == .Shell ? "shell" : tui_agent_display_name(row_term_agent(a)))
		side_kv(sb, "cwd", side_term_cwd(app, ai))
		screen, cut := side_term_screen(app, ai)
		side_kv(sb, "screen", screen)
		if cut do strings.write_string(sb, `,"screen_truncated":true`)
	case .Browser:
		if bt := app_browser_for_agent(app, ai); bt != nil {
			side_kv(sb, "url", browser_tab_url(bt))
			side_kv(sb, "title", browser_tab_title(bt))
			pg := side_page_for(app, ai)
			fmt.sbprintf(sb, `,"loading":%v,"page_read":%v`, pg != nil ? pg.loading : bt.is_loading, pg != nil)
			if pg != nil {
				if len(pg.selection) > 0 {
					body, cut := side_clip(pg.selection, SIDE_SEL_PULL)
					strings.write_string(sb, `,"selection":{"text":`)
					json_write_str(sb, body)
					fmt.sbprintf(sb, `,"truncated":%v,"bytes":%d}}`, cut, len(pg.selection))
				}
				vis, vcut := side_clip(pg.text, SIDE_SCREEN_MAX)
				side_kv(sb, "visible_text", vis)
				if vcut do strings.write_string(sb, `,"visible_text_truncated":true`)
			}
		}
	case .Phone:
		phone_side_pane_json_fields(app_phone_for_agent(app, ai), sb)
	case .Note:
		side_kv(sb, "title", side_title(a))
		if len(row_note_id(a)) > 0 do side_kv(sb, "note_id", row_note_id(a))
	case .Plugin:
		side_kv(sb, "title", side_title(a))
		if pid := row_plugin_id(a); len(pid) > 0 do side_kv(sb, "plugin_id", pid)
		strings.write_string(sb, `,"untrusted":true`)
		if pctx := plugin_tab_side_context(app, ai); len(pctx) > 0 do side_kv(sb, "context", pctx)
	}
	strings.write_byte(sb, '}')
}

// What diri_whoami returns as "side_panes" for the session `sid`.
side_panes_json :: proc(app: ^App_State, sid: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"session_id":`)
	json_write_str(&sb, sid)
	ai := side_find_caller(app, sid)
	si, self_pi := -1, -1
	if ai >= 0 do si, self_pi = find_split_for_agent(app, ai)
	others, n := side_others(app, si, self_pi)
	if n == 0 {
		note := ai < 0 ? "This session isn't open in Diri's window." : "This session has no panes beside it."
		strings.write_string(&sb, `,"in_split":false,"panes":[],"note":`)
		json_write_str(&sb, note)
		strings.write_byte(&sb, '}')
		return strings.to_string(sb)
	}
	sp := &app.splits[si]
	fmt.sbprintf(&sb, `,"in_split":true,"on_screen":%v,"panes":[`, split_active_index(app) == si)
	for k in 0 ..< n {
		if k > 0 do strings.write_byte(&sb, ',')
		pi := others[k]
		side_pane_json(app, &sb, sp.panes[pi], side_relation(sp, self_pi, pi), sp.focused == pi)
	}
	strings.write_string(&sb, `],"note":"Chats and terminals: diri_read_session reads more. Notes: diri_notes_read."}`)
	return strings.to_string(sb)
}

// {"ev":"pane_context_req"} from the daemon: answer from the live layout (main thread). A browser
// beside the caller is read first (side_panes_tick answers once it has, or after SIDE_PAGE_WAIT_S).
side_panes_app_answer :: proc(c: ^Daemon_Client, obj: json.Object) {
	if c != &g_app.client do return // a terminal UI client has no panes
	rid := json_obj_str(obj, "request_id", "")
	if len(rid) == 0 do return
	sid := json_obj_str(obj, "session_id", "")
	app := &g_app
	if ai := side_find_caller(app, sid); ai >= 0 && len(g_side_pending) < 16 {
		si, self_pi := find_split_for_agent(app, ai)
		others, n := side_others(app, si, self_pi)
		reading := false
		for k in 0 ..< n {
			bi := app.splits[si].panes[others[k]]
			if row_kind(&app.agents[bi]) == .Browser && side_page_start(app, bi) do reading = true
		}
		if reading {
			append(&g_side_pending, Side_Pending{rid = strings.clone(rid), sid = strings.clone(sid), at = app.elapsed_sec})
			diri_os_request_render_after(f64(SIDE_PAGE_WAIT_S) * 1000 + 5)
			return
		}
	}
	side_panes_reply(c, rid, sid)
}

side_panes_reply :: proc(c: ^Daemon_Client, rid, sid: string) {
	ctx := side_panes_json(&g_app, sid)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"pane_context_reply","request_id":`)
	json_write_str(&sb, rid)
	strings.write_string(&sb, `,"context":`)
	json_write_str(&sb, ctx)
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(c, strings.to_string(sb))
}

// ── Browser pages ────────────────────────────────────────────────────────────

SIDE_PAGE_WAIT_S :: 0.4 // longest an answer waits for a page to say what it shows
SIDE_PAGE_MAX    :: 256 * 1024 // the script cuts the selection at 40,000 and the text at 12,000 UTF-16 units

// What a page showed when last read: its selection and the text in its viewport.
Side_Page :: struct {
	url:       string, // heap; the page this was read from
	selection: string, // heap
	text:      string, // heap
	loading:   bool,
	have:      bool,
	reading:   bool,
}

g_side_pages: [MAX_BROWSER_SESSIONS]Side_Page

// Tests: stands in for the web view. ready=false while "reading".
g_side_page_hook: proc(bt: ^Browser_Tab_State) -> (page_json: string, ready: bool)

Side_Pending :: struct {
	rid, sid: string, // heap
	at:       f64,
}

g_side_pending: [dynamic]Side_Pending

// Starts reading a browser pane's page. False when there is no page to read (no web view: Linux,
// Windows, an empty tab).
side_page_start :: proc(app: ^App_State, ai: int) -> bool {
	bt := app_browser_for_agent(app, ai)
	if bt == nil do return false
	slot := row_browser_slot(&app.agents[ai]) or_else 0 // it has a page
	started := false
	if g_side_page_hook != nil {
		started = true
	} else if bt.native_slot >= 0 {
		started = diri_os_browser_read_page(bt.native_slot)
	}
	if started do g_side_pages[slot].reading = true
	return started
}

// Takes a finished read into g_side_pages. True when nothing is still reading.
side_page_poll :: proc(app: ^App_State, ai: int) -> bool {
	bt := app_browser_for_agent(app, ai)
	if bt == nil do return true
	slot := row_browser_slot(&app.agents[ai]) or_else 0 // it has a page
	pg := &g_side_pages[slot]
	if !pg.reading do return true
	raw: string
	if g_side_page_hook != nil {
		j, ready := g_side_page_hook(bt)
		if !ready do return false
		raw = j
	} else {
		buf := make([]u8, SIDE_PAGE_MAX, context.temp_allocator)
		n := bt.native_slot >= 0 ? diri_os_browser_page_poll(bt.native_slot, raw_data(buf), i32(len(buf))) : 0
		if n < 0 do return false
		raw = string(buf[:n])
	}
	pg.reading = false
	delete(pg.url)
	delete(pg.selection)
	delete(pg.text)
	pg^ = {url = strings.clone(browser_tab_url(bt))}
	v, err := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if err != .None do return true
	o, ok := v.(json.Object)
	if !ok do return true
	pg.selection = strings.clone(strings.trim_space(json_obj_str(o, "selection", "")))
	pg.text = strings.clone(strings.trim_space(json_obj_str(o, "text", "")))
	pg.loading = json_obj_bool(o, "loading", false)
	pg.have = true
	return true
}

// The last read of a browser pane's page, if it is of the page showing now.
side_page_for :: proc(app: ^App_State, ai: int) -> ^Side_Page {
	if row_kind(&app.agents[ai]) != .Browser do return nil
	bt := app_browser_for_agent(app, ai)
	if bt == nil do return nil
	_ = side_page_poll(app, ai)
	pg := &g_side_pages[row_browser_slot(&app.agents[ai]) or_else 0]
	if !pg.have || pg.url != browser_tab_url(bt) do return nil
	return pg
}

// Focus leaves a browser pane for another pane of its split: read the page now, so a prompt sent
// next knows what was selected on it without waiting for the page.
side_panes_focus_leaving :: proc(app: ^App_State, sp: ^Split_Tab, to_pi: int) {
	from := sp.focused
	if from == to_pi || from < 0 || from >= sp.pane_count do return
	ai := sp.panes[from]
	if ai < 0 || ai >= app.agent_count || row_kind(&app.agents[ai]) != .Browser do return
	_ = side_page_start(app, ai)
}

// Answers waiting on a page read: sent once every page beside the caller has answered, or after
// SIDE_PAGE_WAIT_S with what is known (title and address).
side_panes_tick :: proc(app: ^App_State) {
	i := 0
	for i < len(g_side_pending) {
		p := g_side_pending[i]
		done := app.elapsed_sec - p.at >= SIDE_PAGE_WAIT_S || app.elapsed_sec < p.at
		if !done {
			done = true
			if ai := side_find_caller(app, p.sid); ai >= 0 {
				si, self_pi := find_split_for_agent(app, ai)
				others, n := side_others(app, si, self_pi)
				for k in 0 ..< n {
					bi := app.splits[si].panes[others[k]]
					if row_kind(&app.agents[bi]) == .Browser && !side_page_poll(app, bi) do done = false
				}
			}
		}
		if !done {
			i += 1
			continue
		}
		side_panes_reply(&app.client, p.rid, p.sid)
		delete(p.rid)
		delete(p.sid)
		ordered_remove(&g_side_pending, i)
	}
	// One timed wake is kept, the earliest: if another one took its place, this asks again.
	if len(g_side_pending) > 0 {
		left := f64(SIDE_PAGE_WAIT_S) - (app.elapsed_sec - g_side_pending[0].at)
		diri_os_request_render_after(max(left, 0) * 1000 + 5)
	}
}

// ── Changes: the diff lines in question ──────────────────────────────────────

Side_Diff :: struct {
	text:      string, // lines prefixed with +, - or a space
	header:    string, // "@@ -a,b +c,d @@ …" of the hunk in view ("" for a selection)
	selection: bool,
}

// The selected diff lines, else the hunk at the top of the Changes view.
side_changes_diff :: proc() -> (d: Side_Diff) {
	v := &g_dv
	if v.res == nil || len(v.rows) == 0 do return
	if v.sel.active {
		d.text = strings.trim_right(diff_view_selection_text(v, true), "\n")
		d.selection = true
		return
	}
	p := &v.res.patch
	ri := diff_first_visible_row(v.row_y[:], v.scroll.offset)
	li := -1
	for r in ri ..< min(len(v.rows), ri + 8) { // the first patch line at or just below the top
		row := v.rows[r]
		if row.kind == .Line do li = int(row.a)
		if row.kind == .Split do li = int(row.b >= 0 ? row.b : row.a)
		if li >= 0 do break
	}
	if li < 0 do return
	for h in p.hunks {
		if li < h.first_line || li >= h.first_line + h.line_count do continue
		sb := strings.builder_make(context.temp_allocator)
		for k in h.first_line ..< h.first_line + h.line_count {
			ln := &p.lines[k]
			switch ln.kind {
			case .Add:        strings.write_byte(&sb, '+')
			case .Del:        strings.write_byte(&sb, '-')
			case .Context:    strings.write_byte(&sb, ' ')
			case .No_Newline: strings.write_string(&sb, "\\ ")
			}
			strings.write_string(&sb, ln.text)
			if k + 1 < h.first_line + h.line_count do strings.write_byte(&sb, '\n')
		}
		d.text = strings.to_string(sb)
		d.header = strings.trim_space(h.header)
		return
	}
	return
}

@(private = "file")
side_write_fence :: proc(sb: ^strings.Builder, lang, txt: string, cap: int) {
	body, cut := side_clip(txt, cap)
	fence := strings.contains(body, "```") ? "````" : "```"
	fmt.sbprintf(sb, "\n%s%s\n%s\n%s", fence, lang, strings.trim_right(body, "\n"), fence)
	if cut do fmt.sbprintf(sb, "\n(first %d of %d bytes)", len(body), len(txt))
}

// ── Daemon: passing questions to the app and answers back ───────────────────

Side_Route :: struct {
	request_id: string,
	fd:         i32,
}

g_side_routes: [dynamic]Side_Route

side_panes_daemon_op :: proc(d: ^Daemon, fd: i32, op: string, obj: json.Object) {
	rid := json_obj_str(obj, "request_id", "")
	if len(rid) == 0 || len(rid) > 64 do return
	switch op {
	case "pane_context":
		apps := 0
		for &c in d.clients do if c.is_app && c.fd != fd do apps += 1
		if apps == 0 || len(g_side_routes) >= 64 { // no window to ask: say so at once
			_ = daemon_send_line(fd, side_reply_line(rid, ""))
			return
		}
		append(&g_side_routes, Side_Route{request_id = strings.clone(rid), fd = fd})
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"pane_context_req","request_id":`)
		json_write_str(&sb, rid)
		strings.write_string(&sb, `,"session_id":`)
		json_write_str(&sb, json_obj_str(obj, "session_id", ""))
		strings.write_byte(&sb, '}')
		line := strings.to_string(sb)
		for &c in d.clients do if c.is_app && c.fd != fd do _ = daemon_send_line(c.fd, line)
	case "pane_context_reply":
		ctx := json_obj_str(obj, "context", "")
		for r, i in g_side_routes {
			if r.request_id != rid do continue
			_ = daemon_send_line(r.fd, side_reply_line(rid, len(ctx) <= SIDE_REPLY_MAX ? ctx : ""))
			delete(r.request_id)
			ordered_remove(&g_side_routes, i)
			return
		}
	}
}

// The answer to an asker; an empty context means no window answered.
side_reply_line :: proc(rid, ctx: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"pane_context","request_id":`)
	json_write_str(&sb, rid)
	strings.write_string(&sb, `,"context":`)
	json_write_str(&sb, ctx)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

side_panes_client_gone :: proc(fd: i32) {
	i := 0
	for i < len(g_side_routes) {
		if g_side_routes[i].fd == fd {
			delete(g_side_routes[i].request_id)
			ordered_remove(&g_side_routes, i)
		} else {
			i += 1
		}
	}
}

// ── MCP: diri_whoami's side_panes ───────────────────────────────────────────

// Reads the app's answer for `rid` off a daemon connection. "" on timeout, disconnect, or when no
// window is open.
side_panes_await :: proc(fd: i32, rid: string, wait_ms: i32, allocator: mem.Allocator) -> string {
	rx: [dynamic]u8
	defer delete(rx)
	left := wait_ms
	for left > 0 {
		step := min(left, 100)
		line, got := mcp_uds_read_line(fd, &rx, step, context.temp_allocator)
		if !got {
			left -= step
			continue
		}
		if !strings.contains(line, `"ev":"pane_context"`) do continue // state frames and other news
		v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if err != .None do continue
		o := v.(json.Object) or_continue
		if json_obj_str(o, "ev", "") != "pane_context" || json_obj_str(o, "request_id", "") != rid do continue
		return strings.clone(json_obj_str(o, "context", ""), allocator)
	}
	return ""
}

SIDE_NO_WINDOW :: `{"in_split":false,"panes":[],"note":"Diri's window isn't open."}`

// What the app says is beside the calling session, as a JSON object (diri_whoami's "side_panes").
side_panes_fetch :: proc(srv: ^Mcp_Server, allocator: mem.Allocator) -> string {
	fd := diri_uds_connect(strings.clone_to_cstring(srv.sock_path, context.temp_allocator))
	if fd < 0 do return strings.clone(SIDE_NO_WINDOW, allocator)
	defer diri_fd_close(fd)
	rid := fmt.tprintf("sp-%d-%d", diri_now_unix(), u32(hash.fnv32a(transmute([]u8)srv.caller_session_id)))
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"pane_context","request_id":`)
	json_write_str(&sb, rid)
	strings.write_string(&sb, `,"session_id":`)
	json_write_str(&sb, srv.caller_session_id)
	strings.write_byte(&sb, '}')
	_ = daemon_send_line(fd, GREET_QUIET_LINE) // daemon_greet.odin
	if !daemon_send_line(fd, strings.to_string(sb)) do return strings.clone(SIDE_NO_WINDOW, allocator)
	ctx := side_panes_await(fd, rid, SIDE_PULL_WAIT_MS, allocator)
	if len(ctx) == 0 || ctx[0] != '{' do return strings.clone(SIDE_NO_WINDOW, allocator)
	return ctx
}
