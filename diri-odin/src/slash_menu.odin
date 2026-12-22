package diri

// The composer's "/" menu: the commands and skills the chosen agent can run (agent_commands.odin),
// in the @ picker's popup (mention_picker.odin). It opens on a "/" at the start of the message or
// after a space or line break, so "fix this with /code-review" works too; a "/" inside a word
// ("src/main") is a path. Tab or Enter completes "/name ", Up/Down move, Escape closes
// (mention_popup_handle_key).

import "core:strings"

// The "/query" that ends at the cursor, and where its "/" is; not active when the word at the
// cursor is not one (a "/" inside a word is a path).
slash_query_at_cursor :: proc(text: string, cursor_byte: int) -> (query: string, start: int, active: bool) {
	pos := clamp(cursor_byte, 0, len(text))
	i := pos
	for i > 0 && cmd_name_byte(text[i - 1]) do i -= 1
	if i < 1 || text[i - 1] != '/' do return "", 0, false
	start = i - 1
	if start > 0 && text[start - 1] > ' ' && !quote_tok_at(text, start - 4) do return "", 0, false
	return text[i:pos], start, true
}

// The agent and folder the composer is writing to, or ok = false when its agent can't take
// commands from here (a chat on another machine).
slash_composer_source :: proc(app: ^App_State) -> (agent, cwd: string, ok: bool) {
	spec := model_current(app)
	agent = agent_commands_key(spec)
	if len(agent) == 0 do return "", "", false
	cwd = mention_project_root()
	if th := app_active_store_thread(app); th != nil {
		if len(th.host) > 0 do return "", "", false
		if len(th.cwd) > 0 do cwd = th.cwd
	} else if app.active_agent < 0 && ckm_host() >= 0 {
		return "", "", false // a new chat that starts on a host
	}
	return agent, cwd, true
}

// Ranks `items` against `query` into `out`: name matches first (the palettes' fuzzy match), then
// description matches. An empty query keeps the agent's order.
slash_build_candidates :: proc(items: []Agent_Command, query: string, out: []Mention_Candidate) -> int {
	Hit :: struct {
		idx, score: int,
	}
	hits := make([dynamic]Hit, 0, len(items), context.temp_allocator)
	for &it, i in items {
		sc := -1
		if s, ok := folder_fuzzy(query, it.name); ok {
			sc = 1000 + s
		} else if len(query) >= 2 {
			if s2, ok2 := folder_fuzzy(query, it.desc, nil, false); ok2 do sc = s2
		}
		if sc < 0 do continue
		append(&hits, Hit{i, len(query) == 0 ? 0 : sc})
	}
	// Stable: equal scores keep the agent's order.
	for i in 1 ..< len(hits) {
		key := hits[i]
		j := i - 1
		for j >= 0 && hits[j].score < key.score {
			hits[j + 1] = hits[j]
			j -= 1
		}
		hits[j + 1] = key
	}
	n := min(len(hits), len(out))
	for k in 0 ..< n {
		it := &items[hits[k].idx]
		c := &out[k]
		c^ = Mention_Candidate{payload = Mention_Command{}, score = hits[k].score}
		h := strings.concatenate({"/", it.name}, context.temp_allocator)
		c.handle_len = min(len(h), len(c.handle_buf))
		copy(c.handle_buf[:c.handle_len], h[:c.handle_len])
		c.subtitle_len = utf8_prefix_len(it.desc, len(c.subtitle_buf))
		copy(c.subtitle_buf[:c.subtitle_len], it.desc[:c.subtitle_len])
	}
	return n
}

// Opens, updates or closes the popup for a "/" query. False = not a "/" query (the @ picker
// decides).
slash_popup_sync :: proc(st: ^Mention_Popup_State, text: string, cursor_byte: int) -> bool {
	q, start, active := slash_query_at_cursor(text, cursor_byte)
	if !active do return false
	agent, cwd, ok := slash_composer_source(&g_app)
	agent_items: []Agent_Command
	if ok do agent_items = cmd_client_items(&g_app.client, agent, cwd)
	// Always offer Diri's built-in `/mcp` command so users can connect MCP servers in any chat.
	// And Claude's /ultrareview, which only runs in a terminal, so its own list may leave it out.
	own: [3]Agent_Command
	own_n := 0
	own[own_n] = {name = "mcp", desc = "Connect and manage MCP servers"}
	own_n += 1
	if ok && agent == "claude" {
		own[own_n] = {name = ULTRAREVIEW_NAME, desc = ULTRAREVIEW_DESC}
		own_n += 1
	}
	if start == 0 && g_app.active_agent >= 0 && side_chat_available(app_active_store_thread(&g_app)) { // side_chat.odin
		own[own_n] = {name = "btw", desc = "Ask a question without adding to this session"}
		own_n += 1
	}
	merged := make([dynamic]Agent_Command, 0, len(agent_items) + own_n, context.temp_allocator)
	for o in own[:own_n] {
		theirs := false
		for &it in agent_items do if it.name == o.name do theirs = true
		if !theirs do append(&merged, o)
	}
	append(&merged, ..agent_items)
	items := merged[:]
	cnt := slash_build_candidates(items, q, st.candidates[:])
	if cnt == 0 {
		mention_popup_close(st)
		return true
	}
	if !st.open || string(st.query_buf[:st.query_len]) != q || st.trigger_start != start {
		st.selected = 0
		st.scroll_y = 0
		st.ensure_visible = true
		st.key_nav = false
	}
	st.open = true
	st.trigger_start = start
	st.trigger_end = clamp(cursor_byte, 0, len(text))
	qn := min(len(q), len(st.query_buf))
	if qn > 0 do copy(st.query_buf[:qn], q[:qn])
	st.query_len = qn
	st.candidate_count = cnt
	st.selected = clamp(st.selected, 0, cnt - 1)
	st.open_sp = spring_init(1.0)
	return true
}

// Replaces "/query" with "/name " and puts the cursor after the space. Selecting `/mcp` on an
// otherwise empty composer opens the MCP quick-connect palette immediately.
slash_apply_completion :: proc(f: ^Text_Field, st: ^Mention_Popup_State, idx: int) -> bool {
	c := &st.candidates[idx]
	name := string(c.handle_buf[:c.handle_len])
	cur := field_str(f)
	s0 := clamp(st.trigger_start, 0, len(cur))
	s1 := clamp(st.trigger_end, s0, len(cur))
	// The rest of the word the cursor was in is part of what is being replaced.
	for s1 < len(cur) && cmd_name_byte(cur[s1]) do s1 += 1
	rest := cur[s1:]
	if name == "/mcp" && s0 == 0 && len(strings.trim_space(rest)) == 0 {
		field_clear(f)
		mention_popup_close(st)
		mcpx_palette_open(&g_app)
		return true
	}
	sep := (len(rest) > 0 && rest[0] <= ' ') ? "" : " "
	out := strings.concatenate({cur[:s0], name, sep, rest}, context.temp_allocator)
	n := min(len(out), len(f.buf))
	copy(f.buf[:n], out[:n])
	f.len = n
	f.cursor = min(n, s0 + len(name) + 1)
	f.cursor_active = true
	f.sel_anchor = -1
	f.marked_len = 0
	f.stick_bottom = true
	mention_popup_close(st)
	return true
}

// A list arrived: the open menu (or one waiting for it) shows it.
slash_on_commands :: proc() {
	f := &g_app.composer_field
	if _, _, active := slash_query_at_cursor(field_str(f), field_cursor(f)); !active do return
	mention_popup_sync(&g_app.mention_popup, field_str(f), field_cursor(f))
}
