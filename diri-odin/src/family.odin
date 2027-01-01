package diri

import "core:fmt"
import "core:hash"
import "core:slice"
import "core:strconv"
import "core:strings"

// ── A chat's other agents ────────────────────────────────────────────────────
//
// A chat can have other agents at work: sessions its agent opened (Store_Thread.parent_id, terminals
// too) and the subagents its agent runs inside its own turn (subagents.odin). The person reads about
// both in the same places and the same way:
//
//   - the line over the composer says who is being waited for (family_line.odin), and opens into a line
//     for each agent;
//   - the chat says when they were sent and what came back, in one line each (here);
//   - a question one of them has is a card over the composer (family_ask.odin);
//   - a name is a door into that agent's chat, and zooming out comes back (family_zoom.odin).
//
// What agents write to each other stays in the chats it was written in.

Fam_State :: enum u8 {
	Asking,
	Working,
	Stopped,
	Failed,
	Done,
}

// A session (agent >= 0), a subagent (message `mi`, row `ri`) or a command left running.
Fam_Item :: struct {
	agent:  int,
	mi, ri: int,
	cmd:    bool, // there is nothing to open
	st:     Fam_State,
	name:   string, // frame-lifetime view
	since:  i64, // when the work it is on started, 0 = not known
	ended:  i64,
}

Fam_Counts :: struct {
	sessions, subagents: int, // being waited for
	commands:            int, // running
	asking, stopped:     int,
	since:               i64, // the first of them started then
}

// The person's last message got its answer started then: what ended before it is old news.
@(private = "file")
fam_turn_start :: proc(th: ^Store_Thread) -> i64 {
	#reverse for &m, i in th.messages do if m.from_user && !m.mention.direct do return msg_timestamp(th.messages[:], i)
	return len(th.messages) > 0 ? msg_timestamp(th.messages[:], 0) : 0
}

fam_is_child :: proc(a: ^Agent_Thread, parent: string) -> bool {
	return a.parent_id_len > 0 && string(a.parent_id_buf[:a.parent_id_len]) == parent
}

fam_asking :: proc(app: ^App_State, ai: int) -> bool {
	if th := app_store_thread_for_agent(app, ai); th != nil do return pending_ask_active(&th.pending_ask) || len(th.tool_approvals) > 0
	return app.agents[ai].needs_attention
}

// Working, or waiting for someone it sent.
@(private = "file")
fam_busy :: proc(app: ^App_State, ai: int, depth := 0) -> bool {
	a := &app.agents[ai]
	if row_working(a) do return true
	if th := app_store_thread_for_agent(app, ai); th != nil && (thread_working(th) || len(th.waits_on) > 0) do return true
	if depth >= 4 do return false
	id := agent_id(a)
	for k in 0 ..< app.agent_count do if fam_is_child(&app.agents[k], id) && !app.agents[k].archived && fam_busy(app, k, depth + 1) do return true
	return false
}

// A tagged agent typing its answer into the chat (group_chat.odin): it is seen there. One this chat's
// agent waits for is named all the same: that is what says the agent goes on by itself (group_wait.odin).
@(private = "file")
fam_types_here :: proc(th: ^Store_Thread, id: string) -> bool {
	if group_waits_has(th, id) do return false
	for i := len(th.messages) - 1; i >= 0; i -= 1 {
		m := &th.messages[i]
		if m.mention.pending && !m.mention.direct && m.mention.child_thread_id == id do return true
	}
	return false
}

// The agents of `th`, the one nearest the composer first: sessions, then subagents, each with the
// ones that ask first and the ones that are done last.
fam_items :: proc(app: ^App_State, th: ^Store_Thread) -> []Fam_Item {
	if th == nil do return nil
	out := make([dynamic]Fam_Item, 0, 16, context.temp_allocator)
	start := fam_turn_start(th)
	for ai := app.agent_count - 1; ai >= 0; ai -= 1 { // read from the top they are in the sidebar's order
		a := &app.agents[ai]
		if a.archived || !fam_is_child(a, th.id) do continue
		kind := row_kind(a)
		if kind != .Chat && kind != .Terminal do continue
		ch := app_store_thread_for_agent(app, ai)
		it := Fam_Item{agent = ai, mi = -1, ri = -1, name = agent_title(a, app.locale)}
		if ch != nil do it.ended = ch.updated_at
		switch {
		case fam_asking(app, ai):
			it.st = .Asking
		case fam_busy(app, ai) || group_waits_has(th, agent_id(a)): // paused by a limit it does nothing, and is waited for
			if fam_types_here(th, agent_id(a)) do continue
			it.st = .Working
			if ch != nil && len(ch.messages) > 0 && !ch.messages[len(ch.messages) - 1].from_user do it.since = ch.messages[len(ch.messages) - 1].started_at
		case ch == nil || len(ch.messages) == 0 || start == 0 || ch.updated_at < start:
			continue
		case ch.stopped:
			it.st = .Stopped
		case len(ch.last_error) > 0:
			it.st = .Failed
		case:
			it.st = .Done
		}
		append(&out, it)
	}
	for id in group_waits_ids(th) { // not its own: the chat it was tagged in, or another agent tagged there
		ai := find_agent_idx_by_id(app, id)
		if ai < 0 || app.agents[ai].archived || fam_is_child(&app.agents[ai], th.id) do continue
		append(&out, Fam_Item{agent = ai, mi = -1, ri = -1, name = agent_title(&app.agents[ai], app.locale), st = fam_asking(app, ai) ? .Asking : .Working})
	}
	by_state :: proc(a, b: Fam_Item) -> bool {
		if a.st != b.st do return a.st < b.st
		return a.st == .Done && a.ended > b.ended
	}
	slice.stable_sort_by(out[:], by_state)
	ns := len(out)
	last_user := -1
	#reverse for &m, i in th.messages do if m.from_user {last_user = i; break}
	for &m, mi in th.messages {
		if m.from_user do continue
		sm := subagents_for(&m, th.id, mi)
		if sm == nil do continue
		live := thread_subagents_live(th, mi)
		for &r, ri in sm.rows {
			st := subagent_display_status(&r, live)
			if st != .Running && mi < last_user do continue
			it := Fam_Item{agent = -1, mi = mi, ri = ri, name = subagent_title(&r), since = r.started}
			switch st {
			case .Running: it.st = .Working
			case .Failed:  it.st = .Failed
			case .Stopped: it.st = .Stopped
			case .Done:    it.st = .Done
			}
			if r.started > 0 && r.duration_ms > 0 do it.ended = r.started + r.duration_ms / 1000
			append(&out, it)
		}
	}
	slice.stable_sort_by(out[ns:], by_state)
	if thread_working(th) {
		left := th.commands
		for c in live_command_next(&left) {
			append(&out, Fam_Item{agent = -1, mi = -1, ri = -1, cmd = true, st = .Working, since = c.since, name = len(c.name) > 0 ? c.name : fam_commands_label(app.locale, 1)})
		}
	}
	return out[:]
}

fam_count :: proc(items: []Fam_Item) -> (c: Fam_Counts) {
	for it in items {
		#partial switch it.st {
		case .Asking:  c.asking += 1
		case .Stopped: if it.agent >= 0 do c.stopped += 1 // a stopped subagent went with its agent's turn
		case .Working:
			if it.cmd do c.commands += 1
			else if it.agent >= 0 do c.sessions += 1
			else do c.subagents += 1
			if it.since > 0 && (c.since == 0 || it.since < c.since) do c.since = it.since
		}
	}
	return
}

fam_sub_row :: proc(th: ^Store_Thread, it: Fam_Item) -> ^Subagent_Row {
	if th == nil || it.mi < 0 || it.mi >= len(th.messages) do return nil
	sm := subagents_for(&th.messages[it.mi], th.id, it.mi)
	if sm == nil || it.ri < 0 || it.ri >= len(sm.rows) do return nil
	return &sm.rows[it.ri]
}

// What it is doing, or how it went.
fam_note :: proc(app: ^App_State, th: ^Store_Thread, it: Fam_Item) -> string {
	ago :: proc(app: ^App_State, t: i64) -> string {
		now := diri_now_unix()
		if t <= 0 || now - t < 60 do return tr(app.locale, .Fam_Finished)
		buf: [32]u8
		idle_label_changes_at(sbg_age_next_change(now, t))
		return fam_fmt(tr(app.locale, .Fam_Finished_Ago), strings.clone(sbg_age_label(buf[:], now, t, app.locale), context.temp_allocator))
	}
	switch it.st {
	case .Asking:
		return tr(app.locale, .Activity_Needs_Input)
	case .Stopped:
		return tr(app.locale, .Fam_Stopped)
	case .Done:
		return ago(app, it.ended)
	case .Failed:
		if it.agent >= 0 {
			if ch := app_store_thread_for_agent(app, it.agent); ch != nil do return fam_first_sentence(ch.last_error)
		}
		return tr(app.locale, .Sub_Failed)
	case .Working:
	}
	if it.cmd {
		now := diri_now_unix()
		if it.since <= 0 || now - it.since < 60 do return ""
		buf: [32]u8
		idle_label_changes_at(sbg_age_next_change(now, it.since))
		return strings.clone(sbg_age_label(buf[:], now, it.since, app.locale), context.temp_allocator)
	}
	if it.agent < 0 {
		r := fam_sub_row(th, it)
		if r == nil do return ""
		buf: [ACTIVITY_LABEL_CAP]u8
		return strings.clone(subagent_detail(r, .Running, buf[:]), context.temp_allocator)
	}
	if ch := app_store_thread_for_agent(app, it.agent); ch != nil && !thread_working(ch) {
		if c := fam_count(fam_items(app, ch)); c.sessions + c.subagents > 0 do return fam_text(fam_waiting(app, ch, nil))
	}
	if act := agent_activity(app, it.agent); len(act.label) > 0 do return act.label
	return tr(app.locale, .Activity_Working)
}

// ── Sentences with names in them ────────────────────────────────────────────

Fam_Seg :: struct {
	text:   string,
	bright: bool,
	door:   bool, // a name that opens its agent
	br:     bool, // starts a line
	agent:  int,
	mi, ri: int,
}

// `s` with `v` in place of its %s or %d.
fam_fmt :: proc(s, v: string) -> string {
	i := strings.index(s, "%")
	if i < 0 || i + 2 > len(s) do return s
	return strings.concatenate({s[:i], v, s[i + 2:]}, context.temp_allocator)
}

fam_fmt_n :: proc(s: string, n: int) -> string {
	b: [24]u8
	return fam_fmt(s, strconv.write_int(b[:], i64(n), 10))
}

fam_text :: proc(segs: []Fam_Seg) -> string {
	b := strings.builder_make(context.temp_allocator)
	for s in segs do strings.write_string(&b, s.text)
	return strings.to_string(b)
}

// Adds the words of `pattern` round its %s, and returns what comes after it.
@(private = "file")
fam_lead :: proc(out: ^[dynamic]Fam_Seg, pattern: string) -> (after: string) {
	i := strings.index(pattern, "%s")
	if i < 0 do return ""
	if i > 0 do append(out, Fam_Seg{text = pattern[:i]})
	return pattern[i + 2:]
}

@(private = "file")
fam_names :: proc(out: ^[dynamic]Fam_Seg, names: []Fam_Seg, loc: Locale) {
	for n, i in names {
		if i > 0 do append(out, Fam_Seg{text = tr(loc, i == len(names) - 1 ? .Wl_And : .Wl_Comma)})
		append(out, n)
	}
}

fam_sessions_label :: proc(loc: Locale, n: int) -> string {
	return n == 1 ? tr(loc, .Fam_Session_One) : fam_fmt_n(tr(loc, .Fam_Session_Many), n)
}

fam_subagents_label :: proc(loc: Locale, n: int) -> string {
	return n == 1 ? tr(loc, .Sub_Dock_One) : fam_fmt_n(tr(loc, .Sub_Dock_Many), n)
}

fam_commands_label :: proc(loc: Locale, n: int) -> string {
	return n == 1 ? tr(loc, .Fam_Command_One) : fam_fmt_n(tr(loc, .Fam_Command_Many), n)
}

FAM_NAMED_MAX :: 3 // more sessions than this are counted, not named

// "Waiting for Pantry and Settings · 39m", "Waiting for 7 sessions and 2 subagents · 13m",
// "Still running: Build the Mac app · 12m", "You stopped 7 sessions". Empty: there is nobody to wait for.
fam_waiting :: proc(app: ^App_State, th: ^Store_Thread, items_in: []Fam_Item) -> []Fam_Seg {
	items := items_in
	if items == nil do items = fam_items(app, th)
	c := fam_count(items)
	loc := app.locale
	out := make([dynamic]Fam_Seg, 0, 12, context.temp_allocator)
	parts := make([dynamic]Fam_Seg, 0, 4, context.temp_allocator)
	n := c.sessions + c.subagents + c.commands
	if n == 0 {
		if c.stopped == 0 do return nil
		after := fam_lead(&out, tr(loc, .Fam_You_Stopped))
		append(&out, Fam_Seg{text = fam_sessions_label(loc, c.stopped), bright = true})
		if len(after) > 0 do append(&out, Fam_Seg{text = after})
		return out[:]
	}
	only_commands := c.commands == n
	if only_commands && n <= FAM_NAMED_MAX {
		for it in items do if it.cmd do append(&parts, Fam_Seg{text = it.name, bright = true})
	} else if c.subagents == 0 && c.sessions <= FAM_NAMED_MAX {
		#reverse for it in items do if it.st == .Working && !it.cmd do append(&parts, Fam_Seg{text = it.name, bright = true})
	} else {
		if c.sessions > 0 do append(&parts, Fam_Seg{text = fam_sessions_label(loc, c.sessions), bright = true})
		if c.subagents > 0 do append(&parts, Fam_Seg{text = fam_subagents_label(loc, c.subagents), bright = true})
	}
	if c.commands > 0 && !(only_commands && n <= FAM_NAMED_MAX) do append(&parts, Fam_Seg{text = fam_commands_label(loc, c.commands), bright = true})
	after := fam_lead(&out, tr(loc, only_commands ? .Fam_Still_Running : .Fam_Waiting_For))
	fam_names(&out, parts[:], loc)
	if len(after) > 0 do append(&out, Fam_Seg{text = after})
	if now := diri_now_unix(); c.since > 0 && now - c.since >= 60 {
		b: [32]u8
		append(&out, Fam_Seg{text = strings.concatenate({" · ", sbg_age_label(b[:], now, c.since, loc)}, context.temp_allocator)})
		idle_label_changes_at(sbg_age_next_change(now, c.since))
	}
	return out[:]
}

// Lays the sentence out in `w`, names unbroken and what follows a name (its comma) on the name's line,
// and draws it unless dl is nil. Returns its height.
fam_sentence :: proc(dl: ^Draw_List, segs: []Fam_Seg, x0, y0, w, pt, lh: f32, th: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	x, y := x0, y0
	for s, i in segs {
		sw := measure_text(s.text, pt, .Regular)
		text := s.text
		tail: f32
		if s.door do for j in i + 1 ..< len(segs) {
			if segs[j].door || segs[j].br do break
			last := j + 1 == len(segs) || segs[j + 1].door || segs[j + 1].br
			tail += measure_text(last ? strings.trim_right_space(segs[j].text) : segs[j].text, pt, .Regular)
		}
		held := i > 0 && !s.door && x > x0 && !s.br // its room was kept by the name before it
		if x > x0 && (s.br || (!held && x + sw + tail > x0 + w + 0.5)) {
			x, y = x0, y + lh
			text = strings.trim_left_space(text)
			sw = measure_text(text, pt, .Regular)
		}
		sw = min(sw, max(0, w - tail))
		if dl != nil {
			r := Rect{x, y, sw + 2, lh}
			col := s.bright ? th.text : th.text_muted
			if s.door {
				hov := !blocked && rect_contains(r, mx, my)
				fam_door_add(s, r, pt)
				if !hov do col = mln_mix(th.text_secondary, th.text, 0.6)
			}
			draw_text_ellipsized(dl, text, x, r, sw + 2, pt, col, .Regular)
		}
		x += sw
	}
	return y - y0 + lh
}

// ── What the chat says about them ───────────────────────────────────────────

FAM_ROW_PT :: f32(13.5)
FAM_ROW_LH :: f32(22)
FAM_SENT_MAX :: 12 // names in one sentence; the rest is a number
FAM_REPORT_H :: f32(30)

// What was worked out about one chat's messages: which reply opened which sessions, and which of the
// results posted for its agent are shown.
Fam_Opened :: struct {
	agent, mi: int, // the session, and the reply that opened it
}

@(private = "file")
Fam_Chat :: struct {
	key:     u64,
	version: u64,
	agents:  int,
	msgs:    int,
	first:   rawptr,
	opened:  [dynamic]Fam_Opened,
	results: [dynamic]i32, // per message: -1 not shown, else the message whose text it says
}

@(private = "file")
g_fam_chats: [4]Fam_Chat
@(private = "file")
g_fam_chat_next: int

// When a session was made: its id says so ("t-1797619576-3").
fam_created_at :: proc(id: string) -> (at, seq: i64) {
	if !strings.has_prefix(id, "t-") do return
	rest := id[2:]
	if i := strings.index_byte(rest, '-'); i > 0 {
		seq, _ = strconv.parse_i64(rest[i + 1:], 10)
		rest = rest[:i]
	}
	if v, ok := strconv.parse_i64(rest, 10); ok do at = v
	return
}

@(private = "file")
fam_chat :: proc(thread_id: string) -> ^Fam_Chat {
	app := &g_app
	if !app.client.has_state do return nil
	key := hash.fnv64a(transmute([]u8)thread_id)
	slot: ^Fam_Chat
	for &c in g_fam_chats do if c.key == key do slot = &c
	if slot != nil && slot.version == app.client.dirty_version && slot.agents == app.agent_count {
		// Looked up per message and frame: the thread is only found again when something changed.
		return slot
	}
	ti := store_find_thread(&app.client.state, thread_id)
	if ti < 0 do return nil
	th := &app.client.state.threads[ti]
	if slot == nil {
		slot = &g_fam_chats[g_fam_chat_next]
		g_fam_chat_next = (g_fam_chat_next + 1) % len(g_fam_chats)
	}
	slot.key, slot.version, slot.agents, slot.msgs = key, app.client.dirty_version, app.agent_count, len(th.messages)
	clear(&slot.opened)
	for ai in 0 ..< app.agent_count {
		a := &app.agents[ai]
		if !fam_is_child(a, thread_id) || (row_kind(a) != .Chat && row_kind(a) != .Terminal) do continue
		made, _ := fam_created_at(agent_id(a))
		if made == 0 do continue
		at, tagged := -1, false
		for &m, mi in th.messages {
			if m.from_user do continue
			if group_is_block(&m) {
				if !m.mention.agent_only && !m.mention.direct && m.mention.child_thread_id == agent_id(a) do tagged = true
				continue
			}
			if m.started_at > 0 && m.started_at <= made do at = mi
		}
		if at >= 0 && !tagged do append(&slot.opened, Fam_Opened{ai, at})
	}
	slice.stable_sort_by(slot.opened[:], proc(a, b: Fam_Opened) -> bool { // as they were opened
		ta, na := fam_created_at(agent_id(&g_app.agents[a.agent]))
		tb, nb := fam_created_at(agent_id(&g_app.agents[b.agent]))
		return ta != tb ? ta < tb : na < nb
	})
	// A session's result is shown once: its last word before the person speaks again.
	resize(&slot.results, len(th.messages))
	slice.fill(slot.results[:], -1)
	for i := len(th.messages) - 1; i >= 0; i -= 1 {
		m := &th.messages[i]
		if !fam_is_result(m) do continue
		last, said := true, i
		for j := i + 1; j < len(th.messages) && last; j += 1 {
			n := &th.messages[j]
			if n.from_user do break
			if fam_is_result(n) && n.mention.child_thread_id == m.mention.child_thread_id do last = false
		}
		if !last do continue
		// What it reported says more than how its turn ended ("Reported to the parent.").
		for j := i - 1; j >= 0 && !th.messages[j].from_user; j -= 1 {
			n := &th.messages[j]
			if n.mention.child_thread_id != m.mention.child_thread_id || !group_agent_only(n) do continue
			if n.mention.reply_to_sender == GROUP_FROM_REPORT do said = j
			break
		}
		slot.results[i] = i32(said)
	}
	return slot
}

// A session's turn ended and its words were posted for the agent that opened it.
@(private = "file")
fam_is_result :: proc(m: ^Store_Message) -> bool {
	if m.from_user || !m.mention.agent_only || len(m.mention.child_thread_id) == 0 do return false
	return m.mention.reply_to_sender != GROUP_FROM_REPORT && m.mention.reply_to_sender != GROUP_FROM_MESSAGE
}

// The message a result row at `mi` says, -1: nothing is shown there.
fam_result_at :: proc(thread_id: string, mi: int) -> int {
	c := fam_chat(thread_id)
	if c == nil || mi < 0 || mi >= len(c.results) do return -1
	return int(c.results[mi])
}

// "Opened A, B and C" for the sessions the reply at `mi` opened, "Sent 2 subagents: A, B" for its
// subagents. Drawn unless dl is nil; returns the height.
fam_sent_rows :: proc(dl: ^Draw_List, m: ^Store_Message, thread_id: string, mi: int, x, y0, w: f32, live: bool, th: ^Theme, mx, my: f32, blocked: bool) -> (h: f32) {
	p_th := blades_panel_theme(th) // skin_blades.odin: it stands on the panel itself
	th := &p_th
	loc := g_app.locale
	y := y0
	more :: proc(names: ^[dynamic]Fam_Seg, n: int, loc: Locale) {
		if n > 0 do append(names, Fam_Seg{text = fam_fmt_n(tr(loc, .Fam_More), n)})
	}
	if c := fam_chat(thread_id); c != nil && len(c.opened) > 0 {
		names := make([dynamic]Fam_Seg, 0, 8, context.temp_allocator)
		n := 0
		for o in c.opened do if o.mi == mi {
			n += 1
			if n <= FAM_SENT_MAX do append(&names, Fam_Seg{text = agent_title(&g_app.agents[o.agent], loc), door = true, agent = o.agent, mi = -1, ri = -1})
		}
		if n > 0 {
			more(&names, n - FAM_SENT_MAX, loc)
			segs := make([dynamic]Fam_Seg, 0, 20, context.temp_allocator)
			after := fam_lead(&segs, tr(loc, .Fam_Opened))
			fam_names(&segs, names[:], loc)
			if len(after) > 0 do append(&segs, Fam_Seg{text = after})
			y += fam_sentence(dl, segs[:], x, y, w, FAM_ROW_PT, FAM_ROW_LH, th, mx, my, blocked) + 8
		}
	}
	if sm := subagents_for(m, thread_id, mi); sm != nil && len(sm.rows) > 0 {
		segs := make([dynamic]Fam_Seg, 0, 20, context.temp_allocator)
		names := make([dynamic]Fam_Seg, 0, 8, context.temp_allocator)
		failed := 0
		for &r, ri in sm.rows {
			if subagent_display_status(&r, live) == .Failed do failed += 1
			if ri < FAM_SENT_MAX do append(&names, Fam_Seg{text = subagent_title(&r), door = true, agent = -1, mi = mi, ri = ri})
		}
		more(&names, len(sm.rows) - FAM_SENT_MAX, loc)
		n := len(sm.rows)
		after := fam_lead(&segs, n == 1 ? tr(loc, .Fam_Sent_One) : fam_fmt_first_n(tr(loc, .Fam_Sent_Many), n))
		rows := false // long names are a list, a line each
		if len(names) > 1 do for s in names do if s.door && measure_text(s.text, FAM_ROW_PT, .Regular) > w * 0.5 do rows = true
		for s, i in names {
			if i > 0 && !rows do append(&segs, Fam_Seg{text = tr(loc, .Wl_Comma)}) // titles are phrases: an "and" would read as part of one
			append(&segs, s)
			segs[len(segs) - 1].br = rows
		}
		if len(after) > 0 do append(&segs, Fam_Seg{text = after})
		if failed > 0 do append(&segs, Fam_Seg{text = " · "}, Fam_Seg{text = fam_fmt_n(tr(loc, .Sub_Dock_Failed), failed), bright = true})
		y += fam_sentence(dl, segs[:], x, y, w, FAM_ROW_PT, FAM_ROW_LH, th, mx, my, blocked) + 8
	}
	return y - y0
}

// Puts `n` in place of the %d of a pattern that also has a %s.
@(private = "file")
fam_fmt_first_n :: proc(s: string, n: int) -> string {
	out, _ := strings.replace(s, "%d", fmt.tprintf("%d", n), 1, context.temp_allocator)
	return out
}

// Salt for a message's cached height: the names in its sentences.
fam_height_key :: proc(key: u64, thread_id: string, mi: int) -> u64 {
	c := fam_chat(thread_id)
	if c == nil do return key
	k := key
	for o in c.opened do if o.mi == mi do k = (k ~ hash.fnv64a(transmute([]u8)agent_title(&g_app.agents[o.agent], g_app.locale))) * 0x100000001b3
	return k | 1
}

// "Recipes  Search moved into the list. recipes.html": one line for what a session brought back.
fam_result_draw :: proc(dl: ^Draw_List, live: ^Store_Thread, mi: int, x, y, w: f32, th: ^Theme, mx, my: f32, blocked: bool) {
	p_th := blades_panel_theme(th) // skin_blades.odin
	th := &p_th
	said := fam_result_at(live.id, mi)
	if said < 0 || said >= len(live.messages) do return
	m := &live.messages[mi]
	ai := find_agent_idx_by_id(&g_app, m.mention.child_thread_id)
	name := ai >= 0 ? agent_title(&g_app.agents[ai], g_app.locale) : model_spec_by_id(m.model_id).label
	r := Rect{x, y, w, FAM_REPORT_H - 8}
	nw := min(measure_text(name, FAM_ROW_PT, .Regular), w * 0.4)
	hit := Rect{x, r.y, nw + 2, r.h}
	hov := ai >= 0 && !blocked && rect_contains(hit, mx, my)
	draw_text_ellipsized(dl, name, x, hit, nw + 2, FAM_ROW_PT, hov ? th.text : mln_mix(th.text_secondary, th.text, 0.6), .Regular)
	if ai >= 0 do fam_door_add(Fam_Seg{text = name, agent = ai, mi = -1, ri = -1}, hit, FAM_ROW_PT)
	text := fam_first_sentence(live.messages[said].text)
	if m.mention.failed do text = tr(g_app.locale, .Group_Reply_Failed)
	tx := x + nw + 9
	draw_text_ellipsized(dl, text, tx, r, max(0, x + w - tx), FAM_ROW_PT, th.text_muted, .Regular)
}

// The first sentence of an agent's words as plain text: no heading, list or emphasis marks.
fam_first_sentence :: proc(text: string) -> string {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		s := strings.trim_space(line)
		for strings.has_prefix(s, "(done) ") || strings.has_prefix(s, "(blocked) ") || strings.has_prefix(s, "(failed) ") do s = s[strings.index_byte(s, ')') + 2:]
		s = strings.trim_left(s, "#>-* ")
		if len(s) == 0 || strings.has_prefix(s, "```") || strings.has_prefix(s, "|") do continue
		b := strings.builder_make(context.temp_allocator)
		for i := 0; i < len(s); i += 1 {
			c := s[i]
			if c == '`' || c == '*' do continue
			strings.write_byte(&b, c)
			if (c == '.' || c == '!' || c == '?') && i + 1 < len(s) && s[i + 1] == ' ' && i > 12 do break
		}
		return strings.to_string(b)
	}
	return ""
}

// ── Doors ───────────────────────────────────────────────────────────────────

Fam_Door :: struct {
	r:      Rect,
	pt:     f32,
	agent:  int,
	mi, ri: int,
}

// The names drawn in the chat this frame.
g_fam_doors: [64]Fam_Door
g_fam_door_n: int

@(private = "file")
fam_door_add :: proc(s: Fam_Seg, r: Rect, pt: f32) {
	if g_fam_door_n >= len(g_fam_doors) do return
	g_fam_doors[g_fam_door_n] = {r, pt, s.agent, s.mi, s.ri}
	g_fam_door_n += 1
}

fam_doors_begin :: proc() {g_fam_door_n = 0}

fam_door_click :: proc(app: ^App_State, x, y: f32) -> bool {
	for d in g_fam_doors[:g_fam_door_n] {
		if !rect_contains(d.r, x, y) do continue
		fam_go(app, d.agent, d.mi, d.ri, d.r, d.pt)
		return true
	}
	return false
}

// Into the agent whose name is at `r`.
fam_go :: proc(app: ^App_State, agent, mi, ri: int, r: Rect, pt: f32) {
	if agent >= 0 do fam_zoom_to(app, agent, 1, r, pt)
	else do fam_page_open(app, mi, ri, r, pt)
}

// Room the line for a result takes, 0: the message isn't shown.
fam_result_h :: proc(live: ^Store_Thread, mi: int) -> f32 {
	if !group_agent_only(&live.messages[mi]) || fam_result_at(live.id, mi) < 0 do return 0
	return FAM_REPORT_H
}

// Who a block in the chat is from: an agent the person wrote to goes by its session's name.
fam_block_name :: proc(app: ^App_State, m: ^Store_Message, label: string) -> string {
	if !m.mention.direct do return label
	ai := find_agent_idx_by_id(app, m.mention.child_thread_id)
	return ai >= 0 ? agent_title(&app.agents[ai], app.locale) : label
}

// Beside a bubble, on its first line: "To Settings", or in an agent's own chat the name of the one that
// sent it here.
fam_bubble_name :: proc(dl: ^Draw_List, app: ^App_State, m: ^Store_Message, br: Rect, col_x: f32, th: ^Theme, mx, my: f32, blocked: bool, opens := true) {
	p_th := blades_panel_theme(th) // skin_blades.odin
	th := &p_th
	up := fam_is_from_parent(m)
	ai := find_agent_idx_by_id(app, up ? m.mention.parent_thread_id : m.mention.child_thread_id)
	if ai < 0 do return
	name := agent_title(&app.agents[ai], app.locale)
	lead, tail := "", ""
	if !up {
		pat := tr(app.locale, .Fam_To)
		if i := strings.index(pat, "%s"); i >= 0 do lead, tail = pat[:i], pat[i + 2:]
	}
	room := br.x - 10 - col_x
	lw, tw := measure_text(lead, 13, .Regular), measure_text(tail, 13, .Regular)
	nw := min(measure_text(name, 13, .Regular), room - lw - tw)
	if nw < 24 do return
	x := br.x - 10 - tw - nw - lw
	box := Rect{x, br.y, room, min(br.h, 38)}
	draw_text_centered_y(dl, lead, x, box, 13, th.text_muted, .Regular)
	hit := Rect{x + lw, box.y, nw + 2, box.h}
	hov := !blocked && rect_contains(hit, mx, my)
	draw_text_ellipsized(dl, name, x + lw, hit, nw + 2, 13, hov ? th.text : th.text_secondary, .Regular)
	if tw > 0 do draw_text_centered_y(dl, tail, x + lw + nw, box, 13, th.text_muted, .Regular)
	if opens do fam_door_add(Fam_Seg{text = name, agent = ai, mi = -1, ri = -1}, hit, 13)
}
