package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"

Pending_Split_Req :: struct {
	at:                i64, // unix seconds
	side:              Split_Drop_Side,
	session_id:        string,
	target_session_id: string,
}

Browser_Tab_Req :: struct {
	url:   string,
	reuse: bool,   // an agent's page: goes in the tab its chat already has (browser_agent_tab.odin)
	tab:   string, // which one, when the chat keeps several; "" = the usual
}

Note_Tab_Req :: struct {
	note_id: string, // "" = a new note
}

Tool_Tab_Target :: union #no_nil {
	Browser_Tab_Req,
	Note_Tab_Req,
}

Pending_Tool_Tab_Req :: struct {
	target:            Tool_Tab_Target,
	title:             string,
	side:              Split_Drop_Side, // .None = a tab of its own
	target_session_id: string,
}

pending_split_destroy :: proc(r: ^Pending_Split_Req) {
	delete(r.session_id)
	delete(r.target_session_id)
}

pending_tool_tab_destroy :: proc(r: ^Pending_Tool_Tab_Req) {
	switch target in r.target {
	case Browser_Tab_Req:
		delete(target.url)
		delete(target.tab)
	case Note_Tab_Req:    delete(target.note_id)
	}
	delete(r.title)
	delete(r.target_session_id)
}

Daemon_Client :: struct {
	fd:                 Maybe(i32), // nil = no daemon; anything else is open (daemon_client_disconnect)
	expected:           bool, // this app runs on a daemon, connected yet or not; headless renders and tests don't
	sock_path:          string,
	state_path:         string,
	log_path:           string,
	rx_buf:             [dynamic]u8,
	state:              Store_State,
	events:             Events_Client_Snapshot,
	has_state:          bool,
	chat_project:       bool, // older daemons only change the sidebar group, leaving the agent behind
	dirty_version:      u64,
	events_version:     u64,
	roster_version:     u64, // Increments ONLY on state/done/split (NOT on streaming text deltas!)
	streamed_thread_id: string,
	delta_at:           int, // where the last token's thread was (store_find_thread_near)
	pending_splits:     [dynamic]Pending_Split_Req, // agents' panes, in the order asked (agent_panes_tick)
	pending_tool_tabs:  [dynamic]Pending_Tool_Tab_Req,
	provisional:        [dynamic]Provisional_Send, // new sessions shown before the daemon has them (send_instant.odin)
	echoes:             [dynamic]Send_Echo, // follow-ups shown before the daemon has them (send_echo.odin)
	last_send:          ^Undo_Send, // composer before sending (undo_send.odin)
	undo_pending:       ^Undo_Send, // waiting for the daemon to accept the cut
	undo_worktree:      Undo_Worktree, // of a new chat that was taken back
	sent_jid:           string, // journal id of the last prompt sent
	on_screen:          proc(tid: string) -> bool, // whose older messages to fetch first
	history_busy:       bool, // a page is on its way (state_tail.odin)
	history_stuck:      bool, // nothing more to ask before the next state
	loaded_version:     u64,  // a chat's last older messages arrived
	last_line_delta:    bool, // the last applied line only appended streamed text (client_pump.odin)
	terms_line:         string, // the daemon's last terminal list (term_family_app.odin)
	terms_version:      u32,
	phone_rows:         [dynamic]string, // what a phone did to rows this app owns (phone_app.odin)
	watchdog:           Daemon_Watchdog, // daemon_watchdog.odin
	rx_seen:            bool,            // bytes arrived since the watchdog last looked
}

daemon_client_init :: proc(c: ^Daemon_Client, sock_path, state_path, log_path: string) {
	c^ = Daemon_Client{
		sock_path  = strings.clone(sock_path),
		state_path = strings.clone(state_path),
		log_path   = strings.clone(log_path),
	}
	store_state_init(&c.state)
}

daemon_client_panes_destroy :: proc(c: ^Daemon_Client) {
	for &r in c.pending_splits do pending_split_destroy(&r)
	for &r in c.pending_tool_tabs do pending_tool_tab_destroy(&r)
	delete(c.pending_splits)
	delete(c.pending_tool_tabs)
}

daemon_client_destroy :: proc(c: ^Daemon_Client) {
	daemon_client_disconnect(c)
	delete(c.sock_path)
	delete(c.state_path)
	delete(c.log_path)
	delete(c.rx_buf)
	delete(c.streamed_thread_id)
	daemon_client_panes_destroy(c)
	store_state_destroy(&c.state)
	delete(c.terms_line)
	events_client_snapshot_destroy(&c.events)
	for len(c.provisional) > 0 do send_instant_forget(c, c.provisional[0].id)
	delete(c.provisional)
	send_echoes_destroy(c)
	delete(c.sent_jid)
	undo_send_clear(&c.last_send)
	undo_send_clear(&c.undo_pending)
	undo_worktree_clear(&c.undo_worktree)
	c^ = {}
}

daemon_client_connected :: proc "contextless" (c: ^Daemon_Client) -> bool {
	return c.fd != nil
}

// The only way out of a connection: a dead socket is closed here, never kept beside a flag.
daemon_client_disconnect :: proc(c: ^Daemon_Client) {
	if fd, open := c.fd.?; open do diri_fd_close(fd)
	c.fd = nil
	c.chat_project = false
}

daemon_client_write_line :: proc(c: ^Daemon_Client, line: string) -> bool {
	fd, open := c.fd.?
	if !open do return false
	bytes := transmute([]u8)line
	nl := u8('\n')
	if diri_fd_write_all(fd, raw_data(bytes), i32(len(bytes))) != 0 || diri_fd_write_all(fd, &nl, 1) != 0 {
		daemon_client_disconnect(c)
		return false
	}
	return true
}

// Fast non-blocking startup connect: connects in <0.2ms if daemon is already alive and polls up to
// `initial_wait_ms` (waking instantly via poll() in <0.5ms on reply). Never blocks spawning a daemon!
daemon_client_try_connect_fast :: proc(c: ^Daemon_Client, initial_wait_ms: i32 = 20) -> bool {
	diri_posix_ignore_sigpipe()
	daemon_client_disconnect(c)
	clear(&c.rx_buf)
	c.history_busy = false

	when ODIN_TEST {
		if dlife_refuse_owner_path(c.sock_path) do return false // daemon_life.odin
	}
	csock := strings.clone_to_cstring(c.sock_path, context.temp_allocator)
	fd := diri_uds_connect(csock)
	if fd < 0 do return false

	c.fd = fd
	daemon_client_write_line(c, STATE_GET_LINE)

	if initial_wait_ms > 0 {
		fds := [1]i32{fd}
		ready := [1]u8{0}
		if diri_fd_poll(raw_data(fds[:]), 1, initial_wait_ms, raw_data(ready[:])) > 0 && ready[0] != 0 {
			_ = daemon_client_poll(c)
		}
	}
	return true
}

// Connects to the detached Diri daemon, auto-spawning it if not already running.
daemon_client_connect_or_spawn :: proc(c: ^Daemon_Client) -> bool {
	diri_posix_ignore_sigpipe()
	daemon_client_disconnect(c)
	clear(&c.rx_buf)
	c.history_busy = false

	when ODIN_TEST {
		if dlife_refuse_owner_path(c.sock_path) do return false // daemon_life.odin
	}
	csock := strings.clone_to_cstring(c.sock_path, context.temp_allocator)
	fd := diri_uds_connect(csock)
	if fd < 0 {
		clog := strings.clone_to_cstring(c.log_path, context.temp_allocator)
		cstate := strings.clone_to_cstring(c.state_path, context.temp_allocator)
		if daemon_spawn(clog, csock, cstate, "client") == 0 {
			for _ in 0 ..< 60 {
				diri_sleep_ms(25)
				fd = diri_uds_connect(csock)
				if fd >= 0 do break
			}
		}
	}
	if fd < 0 do return false

	c.fd = fd
	daemon_client_write_line(c, STATE_GET_LINE)
	return true
}

// Fast zero-alloc parser for canonical daemon streaming deltas:
//   {"ev":"delta","thread_id":"<id>","msg_idx":<int>,"text":"<str>"}
// Returns ok=false on any unexpected shape or \uXXXX escape so the caller falls back to json.parse.
@(private = "file")
daemon_try_parse_fast_delta :: proc(s: string) -> (tid: string, midx: int, txt: string, ok: bool) {
	PREFIX :: `{"ev":"delta","thread_id":"`
	if !strings.has_prefix(s, PREFIX) do return "", -1, "", false
	i := len(PREFIX)
	tid_start := i
	for i < len(s) && s[i] != '"' {
		if s[i] == '\\' do return "", -1, "", false
		i += 1
	}
	if i >= len(s) do return "", -1, "", false
	tid = s[tid_start:i]
	i += 1 // closing '"'
	MIDX_KEY :: `,"msg_idx":`
	if !strings.has_prefix(s[i:], MIDX_KEY) do return "", -1, "", false
	i += len(MIDX_KEY)
	if i >= len(s) || s[i] < '0' || s[i] > '9' do return "", -1, "", false
	idx := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		idx = idx * 10 + int(s[i] - '0')
		if idx > 1_000_000 do return "", -1, "", false
		i += 1
	}
	TEXT_KEY :: `,"text":"`
	if !strings.has_prefix(s[i:], TEXT_KEY) do return "", -1, "", false
	i += len(TEXT_KEY)
	txt_start := i
	has_escape := false
	for i < len(s) {
		c := s[i]
		if c == '"' do break
		if c == '\\' {
			has_escape = true
			if i + 1 >= len(s) || s[i + 1] == 'u' do return "", -1, "", false
			i += 2
			continue
		}
		if c < 0x20 do return "", -1, "", false
		i += 1
	}
	if i + 2 != len(s) || s[i] != '"' || s[i + 1] != '}' do return "", -1, "", false
	raw_txt := s[txt_start:i]
	if !has_escape {
		return tid, idx, raw_txt, true
	}
	buf := make([]u8, len(raw_txt), context.temp_allocator)
	w := 0
	j := 0
	for j < len(raw_txt) {
		c := raw_txt[j]
		if c == '\\' && j + 1 < len(raw_txt) {
			j += 1
			switch raw_txt[j] {
			case '"':  buf[w] = '"';  w += 1
			case '\\': buf[w] = '\\'; w += 1
			case '/':  buf[w] = '/';  w += 1
			case 'n':  buf[w] = '\n'; w += 1
			case 'r':  buf[w] = '\r'; w += 1
			case 't':  buf[w] = '\t'; w += 1
			case 'b':  buf[w] = '\b'; w += 1
			case 'f':  buf[w] = '\f'; w += 1
			case:      return "", -1, "", false
			}
		} else {
			buf[w] = c
			w += 1
		}
		j += 1
	}
	return tid, idx, string(buf[:w]), true
}

@(private = "file")
daemon_client_apply_delta :: proc(c: ^Daemon_Client, tid: string, midx: int, txt: string) -> bool {
	if ti := store_find_thread_near(&c.state, tid, &c.delta_at); ti >= 0 {
		if len(txt) > 0 do usage_turn_word(tid) // analytics_usage.odin
		th := &c.state.threads[ti]
		if midx >= 0 && midx < len(th.messages) {
			m := &th.messages[midx]
			old_ptr := rawptr(raw_data(m.text))
			old_len := len(m.text)
			store_message_append_text(m, txt)
			words_seg_note_append(old_ptr, old_len, rawptr(raw_data(m.text)), len(m.text))
			if c.streamed_thread_id != tid {
				delete(c.streamed_thread_id)
				c.streamed_thread_id = strings.clone(tid)
			}
			c.dirty_version += 1
			c.last_line_delta = true
			return true
		}
	}
	return false
}

daemon_client_apply_line :: proc(c: ^Daemon_Client, line: string) -> bool {
	c.last_line_delta = false
	trimmed := strings.trim_space(line)
	if len(trimmed) < 2 do return false

	if tid, midx, txt, fast_ok := daemon_try_parse_fast_delta(trimmed); fast_ok {
		return daemon_client_apply_delta(c, tid, midx, txt)
	}

	val, err := json.parse(transmute([]u8)trimmed)
	if err != .None do return false
	defer json.destroy_value(val)

	obj, is_obj := val.(json.Object)
	if !is_obj do return false

	ev := json_obj_str(obj, "ev", "")
	switch ev {
	case "pong": // daemon_watchdog.odin
		daemon_watchdog_take_pong(c, i32(json_obj_int(obj, "pid", 0)), json_obj_i64(obj, "start_us", 0))
		return false
	case "terms":
		fam_client_take(c, trimmed)
		c.dirty_version += 1
		return true

	case "undo_send":
		return undo_send_answer(c, obj)

	case "note_refused":
		return send_instant_note_refused(c, json_obj_str(obj, "thread_id", ""), json_obj_str(obj, "msg_id", ""))
	case "chat_project":
		if c == &g_app.client do chat_project_notice(&g_app, json_obj_str(obj, "cwd"), json_obj_str(obj, "thread_id"))
		return true

	case "state":
		if sv, ok := obj["state"]; ok {
			if sobj, is_so := sv.(json.Object); is_so {
				send_echoes_lift(c) // send_echo.odin
				client_state_replace(c, sobj) // state_tail.odin
				store_problems_take(obj) // store_notice.odin
				send_instant_overlay(c)
				send_echoes_lay(c)
				chat_msg_text_epoch_bump()
				c.has_state = true
				c.chat_project = json_obj_bool(obj, "chat_project", false)
				c.dirty_version += 1
				c.roster_version += 1
				return true
			}
		}

	case "history": // state_tail.odin
		if client_history_apply(c, obj) {
			chat_msg_text_epoch_bump()
			return true
		}
		return false

	case "side_answer": // side_chat.odin
		return side_chat_take(obj)

	case "commands": // agent_commands.odin
		cmd_client_apply(obj)
		slash_on_commands()
		return true

	case "daemon_upgraded": // the new one doesn't know yet that newest messages are enough
		c.history_busy = false
		_ = daemon_client_write_line(c, STATE_GET_LINE)

	case "delta":
		tid := json_obj_str(obj, "thread_id", "")
		midx := json_obj_int(obj, "msg_idx", -1)
		txt := json_obj_str(obj, "text", "")
		if daemon_client_apply_delta(c, tid, midx, txt) do return true

	case "replace_text":
		tid := json_obj_str(obj, "thread_id", "")
		midx := json_obj_int(obj, "msg_idx", -1)
		txt := json_obj_str(obj, "text", "")
		if ti := store_find_thread(&c.state, tid); ti >= 0 {
			th := &c.state.threads[ti]
			if midx >= 0 && midx < len(th.messages) {
				m := &th.messages[midx]
				if len(txt) > 0 do usage_turn_word(tid)
				delete(m.text)
				m.text = strings.clone(txt)
				chat_msg_text_epoch_bump()
				if c.streamed_thread_id != tid {
					delete(c.streamed_thread_id)
					c.streamed_thread_id = strings.clone(tid)
				}
				c.dirty_version += 1
				return true
			}
		}

	case "step":
		tid := json_obj_str(obj, "thread_id", "")
		midx := json_obj_int(obj, "msg_idx", -1)
		step := json_obj_str(obj, "step", "")
		if ti := store_find_thread(&c.state, tid); ti >= 0 {
			th := &c.state.threads[ti]
			if midx >= 0 && midx < len(th.messages) && len(step) > 0 {
				m := &th.messages[midx]
				meta := step_meta_parse(json_obj_str(obj, "m", "")) // its kind; an older daemon sends none
				dup := len(m.steps) > 0 && m.steps[len(m.steps) - 1] == step
				if !dup {
					append(&m.steps, strings.clone(step))
					msg_step_meta_set(m, len(m.steps) - 1, meta)
					c.dirty_version += 1
					return true
				}
			}
		}

	case "replace_step":
		tid := json_obj_str(obj, "thread_id", "")
		midx := json_obj_int(obj, "msg_idx", -1)
		sidx := json_obj_int(obj, "step_idx", -1)
		step := json_obj_str(obj, "step", "")
		if ti := store_find_thread(&c.state, tid); ti >= 0 {
			th := &c.state.threads[ti]
			if midx >= 0 && midx < len(th.messages) && len(step) > 0 {
				m := &th.messages[midx]
				if sidx >= 0 && sidx < len(m.steps) {
					delete(m.steps[sidx])
					m.steps[sidx] = strings.clone(step)
					chat_msg_text_epoch_bump()
					msg_step_meta_set(m, sidx, step_meta_parse(json_obj_str(obj, "m", "")))
					c.dirty_version += 1
					return true
				}
			}
		}

	case "prompt_suggestion":
		return prompt_suggestion_receive(c, obj)

	case "done":
		tid := json_obj_str(obj, "thread_id", "")
		midx := json_obj_int(obj, "msg_idx", -1)
		if c == &g_app.client do changes_note_done(tid,midx)
		wsecs := json_obj_int(obj, "worked_secs", 0)
		if ti := store_find_thread(&c.state, tid); ti >= 0 {
			th := &c.state.threads[ti]
			th.running = false
			th.background = json_obj_bool(obj, "background", false)
			th.only_commands = json_obj_bool(obj, "only_commands", false)
			if midx >= 0 && midx < len(th.messages) && wsecs > 0 {
				th.messages[midx].worked_secs = wsecs
			}
			delete(th.last_error)
			th.last_error = strings.clone(json_obj_str(obj, "error", ""))
			if s := json_obj_str(obj, "claude_sid", ""); len(s) > 0 {
				delete(th.claude_sid); th.claude_sid = strings.clone(s)
			}
			if s := json_obj_str(obj, "codex_sid", ""); len(s) > 0 {
				delete(th.codex_sid); th.codex_sid = strings.clone(s)
			}
			if s := json_obj_str(obj, "gemini_sid", ""); len(s) > 0 {
				delete(th.gemini_sid); th.gemini_sid = strings.clone(s)
			}
			if s := json_obj_str(obj, "grok_sid", ""); len(s) > 0 {
				delete(th.grok_sid); th.grok_sid = strings.clone(s)
			}
			if p, ok := provider_from_name(json_obj_str(obj, "last_provider", "")); ok do th.last_provider = p
			limit_parse_thread_json(obj, th) // usage_limit.odin
			turn_resume_parse_thread_json(obj, th) // turn_resume.odin
			pr_link_parse_thread_json(obj, th) // pr_watch.odin
			ran := midx >= 0 && midx < len(th.messages) && len(th.messages[midx].model_id) > 0 ? th.messages[midx].model_id : th.model_id
			usage_turn_done(tid, th.last_error, limit_paused(&th.limit), model_spec_by_id(ran).provider) // analytics_usage.odin
			c.dirty_version += 1
			c.roster_version += 1
			return true
		}

	case "context":
		if ti := store_find_thread(&c.state, json_obj_str(obj, "thread_id", "")); ti >= 0 {
			th := &c.state.threads[ti]
			ctx_client_apply(th, obj) // context_usage.odin
			c.dirty_version += 1
			return true
		}

	case "rate_limit":
		if limits_apply_broadcast(json_obj_str(obj, "provider", ""), json_obj_str(obj, "line", ""), json_obj_str(obj, "account", "")) {
			c.dirty_version += 1
			return true
		}

	case "split_pane":
		side := split_side_parse(json_obj_str(obj, "direction", "right"))
		sid := json_obj_str(obj, "session_id", "")
		tsid := json_obj_str(obj, "target_session_id", "")
		if len(sid) > 0 {
			append(&c.pending_splits, Pending_Split_Req{
				at                = diri_now_unix(),
				side              = side == .None ? .Right : side, // this event always means a pane
				session_id        = strings.clone(sid),
				target_session_id = strings.clone(tsid),
			})
			c.dirty_version += 1
			c.roster_version += 1
			return true
		}

	case "mcpx_ask": // mcpx_ask.odin
		mcpx_ask_client_apply(obj)
		c.dirty_version += 1
		return true
	case "mcpx_elicit": // mcpx_elicit.odin
		mcpx_elicit_client_apply(obj)
		c.dirty_version += 1
		return true
	case "mcpx", "mcpx_imports", "mcpx_open": // mcpx_settings.odin
		if mcpx_client_apply(c, obj) {
			c.dirty_version += 1
			return true
		}
	case "proc_resources": // proc_resources.odin
		if changed, _ := proc_res_client_apply(c, obj); changed {
			c.dirty_version += 1
			return true
		}
		return false
	case "pane_context_req": // side_panes.odin: an agent asks what is beside it
		side_panes_app_answer(c, obj)
		return false

	case "phone_state", "phone_changed": // phone_settings.odin
		phone_settings_event(ev, obj)
		return true

	case "phone_used": // phone_settings.odin
		analytics_usage(.Feature_Phone)
		return false

	case "links_look": // remote_look.odin; here and not in a frame, which a covered window has none of
		remote_look_app()
		return false

	case "phone_row": // phone_app.odin
		phone_app_queue(c, trimmed)
		return true

	case "open_tool_tab":
		target: Tool_Tab_Target
		switch json_obj_str(obj, "kind", "") {
		case "browser": target = Browser_Tab_Req{url = strings.clone(json_obj_str(obj, "url", "")), reuse = json_obj_bool(obj, "reuse", false), tab = strings.clone(json_obj_str(obj, "tab", ""))}
		case "note":    target = Note_Tab_Req{note_id = strings.clone(json_obj_str(obj, "note_id", ""))}
		case:           return false
		}
		// As it arrives, not when the tab opens: a page written after this is newer.
		if b, is_page := target.(Browser_Tab_Req); is_page && b.reuse && len(b.tab) == 0 do written_superseded(json_obj_str(obj, "target_session_id", ""))
		append(&c.pending_tool_tabs, Pending_Tool_Tab_Req{
			target            = target,
			title             = strings.clone(json_obj_str(obj, "title", "")),
			side              = split_side_parse(json_obj_str(obj, "split", "right")),
			target_session_id = strings.clone(json_obj_str(obj, "target_session_id", "")),
		})
		c.dirty_version += 1
		c.roster_version += 1
		return true

	case "agent_event":
		if agent_events_ingest_wire(obj) {
			c.dirty_version += 1
			return true
		}

	case "api_retry": // turn_stream.odin
		turn_retry_ingest(json_obj_str(obj, "thread_id", ""), json_obj_i64(obj, "until_ms", 0))
		c.dirty_version += 1
		return true

	case "tool_detail":
		if tool_detail_ingest_wire(obj) {
			written_note(obj) // browser_written.odin
			c.dirty_version += 1
			return true
		}

	case "sched_state":
		return sched_client_apply(obj) // schedules_ui.odin
	case "wtc_state": // worktree_cleanup_ui.odin
		if wtc_client_apply(obj) {
			c.dirty_version += 1
			return true
		}
	case "accounts", "account_signin": // accounts.odin
		if accounts_client_apply(obj) {
			c.dirty_version += 1
			return true
		}

	case "cua_live": // cua_live.odin
		if cua_live_ingest_event(obj) {
			c.dirty_version += 1
			return true
		}

	case "events_state":
		if evv, ok := obj["events"]; ok {
			if eobj, is_eo := evv.(json.Object); is_eo {
				events_client_snapshot_parse_obj(eobj, &c.events)
				c.events_version += 1
				c.dirty_version += 1
				return true
			}
		}
	}
	return false
}

CLIENT_RX_FIRST :: 64 * 1024 - 64 // with bg_page_allocator's header, whole pages
CLIENT_RX_KEEP :: 1024 * 1024

// The snapshot sent on connect is one line of many MB; the buffer it grew is not needed after it.
client_rx_rest :: proc(c: ^Daemon_Client) {
	if len(c.rx_buf) > 0 || cap(c.rx_buf) <= CLIENT_RX_KEEP do return
	delete(c.rx_buf)
	c.rx_buf = {}
}

// Non-blocking drain of all pending daemon frames. Returns true if client state changed.
// Reads and applies every complete line the daemon sent. `visible_changed`, when given, is set
// when a line changed something on screen: anything but streamed text for a thread `is_visible`
// says is off screen (client_pump.odin).
daemon_client_poll :: proc(c: ^Daemon_Client, visible_changed: ^bool = nil, is_visible: proc(tid: string) -> bool = nil) -> bool {
	if !daemon_client_connected(c) do return false
	defer client_rx_rest(c)
	// Pages of its own: malloc keeps a large block it is given back, pages return to the system.
	if c.rx_buf.allocator.procedure == nil do c.rx_buf = make([dynamic]u8, 0, CLIENT_RX_FIRST, bg_page_allocator())
	tmp: [16384]u8
	changed := false
	for {
		fd := c.fd.? or_break // a line just applied may have written back and lost the daemon
		n := diri_fd_read_nonblock(fd, raw_data(tmp[:]), i32(len(tmp)))
		if n > 0 {
			c.rx_seen = true
			scan := len(c.rx_buf)
			append(&c.rx_buf, ..tmp[:n])
			start := 0
			for {
				nl := strings.index_byte(string(c.rx_buf[scan:]), '\n')
				if nl < 0 do break
				nl += scan
				line := string(c.rx_buf[start:nl])
				start = nl + 1
				scan = start
				if daemon_client_apply_line(c, line) {
					changed = true
					if visible_changed != nil && !visible_changed^ {
						if !c.last_line_delta || is_visible == nil || is_visible(c.streamed_thread_id) do visible_changed^ = true
					}
				}
			}
			if start > 0 do remove_range(&c.rx_buf, 0, start)
		} else if n < 0 {
			daemon_client_disconnect(c)
			if visible_changed != nil do visible_changed^ = true
			break
		} else {
			break
		}
	}
	client_history_request(c)
	return changed
}

// Waits up to `timeout_ms` for initial state snapshot after connect.
daemon_client_wait_initial_state :: proc(c: ^Daemon_Client, timeout_ms: int = 800) -> bool {
	elapsed := 0
	for elapsed < timeout_ms && !c.has_state && daemon_client_connected(c) {
		if daemon_client_poll(c) && c.has_state do return true
		diri_sleep_ms(10)
		elapsed += 10
	}
	return c.has_state
}

daemon_client_prewarm :: proc(c: ^Daemon_Client, thread_id: string, group_idx: int, model_id, cwd: string, effort: Effort_Level, perm: Perm_Mode) -> bool {
	if !daemon_client_connected(c) || len(thread_id) == 0 do return false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"prewarm","thread_id":`)
	json_write_str(&sb, thread_id)
	fmt.sbprintf(&sb, `,"group_idx":%d,"model_id":`, group_idx)
	json_write_str(&sb, model_id)
	strings.write_string(&sb, `,"cwd":`)
	json_write_str(&sb, cwd)
	if effort != .Default {
		strings.write_string(&sb, `,"effort":`)
		json_write_str(&sb, effort_wire(effort))
	}
	if perm != .Unset {
		strings.write_string(&sb, `,"perm_mode":`)
		json_write_str(&sb, perm_mode_wire(perm))
	}
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_prewarm_cancel :: proc(c: ^Daemon_Client) -> bool {
	if !daemon_client_connected(c) do return false
	return daemon_client_write_line(c, `{"op":"prewarm_cancel"}`)
}

daemon_client_send_prompt :: proc(c: ^Daemon_Client, thread_id: string, group_idx: int, model_id, prompt, cwd: string, attachments: []string = nil, mode: Maybe(Followup_Mode) = nil, effort: Maybe(Effort_Level) = nil, remote: Remote_Chat_Target = {}, msg_id: string = "", queue_before: string = "", approved_plan: string = "") -> bool {
	if len(thread_id) == 0 do analytics_record_chat(model_id) // a new chat session (analytics.odin)
	// The prompt is on disk before it leaves the app (thread_journal.odin). A caller passing
	// `msg_id` journaled it already, at Enter.
	jid := msg_id
	if len(jid) == 0 {
		jid = journal_new_jid(context.temp_allocator)
		journal_gui_record_send(c, jid, thread_id, group_idx, model_id, prompt, cwd, attachments, remote)
	}
	if jid != c.sent_jid {
		delete(c.sent_jid)
		c.sent_jid = strings.clone(jid)
	}
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"send\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, ",\"msg_id\":")
	json_write_str(&sb, jid)
	fmt.sbprintf(&sb, ",\"group_idx\":%d,\"model_id\":", group_idx)
	json_write_str(&sb, model_id)
	strings.write_string(&sb, ",\"prompt\":")
	json_write_str(&sb, prompt)
	strings.write_string(&sb, ",\"cwd\":")
	json_write_str(&sb, cwd)
	if m, asked := mode.?; asked {
		strings.write_string(&sb, ",\"mode\":")
		json_write_str(&sb, send_mode_wire(m))
	}
	level, named := effort.?
	if !named { // the chat's own (chat_effort.odin)
		ti := store_find_thread(&c.state, thread_id)
		level = chat_effort(ti >= 0 ? &c.state.threads[ti] : nil, model_spec_by_id(model_id))
	}
	strings.write_string(&sb, ",\"effort\":")
	json_write_str(&sb, effort_key(level))
	if len(queue_before) > 0 { // an edited queued message goes back to its place (followup_queue.odin)
		strings.write_string(&sb, ",\"queue_before\":")
		json_write_str(&sb, queue_before)
	}
	remote_chat_target_write(&sb, remote)
	if p := send_instant_find(c, thread_id); p != nil && p.from_note do strings.write_string(&sb, ",\"new_local_only\":true")
	perm_ui_write_send(&sb, c, thread_id) // approvals_ui.odin: mode picked on the home composer
	code_mode_write_send(&sb, c, thread_id) // code_mode.odin
	claude_modes_write_send(&sb, c, thread_id) // claude_modes.odin
	if len(approved_plan) > 0 { // the plan card's approval (codex_server_approve_plan)
		strings.write_string(&sb, ",\"approved_plan\":")
		json_write_str(&sb, approved_plan)
	}
	codex_modes_write_send(&sb, c, thread_id, model_id) // codex_modes.odin
	if len(attachments) > 0 {
		strings.write_string(&sb, ",\"attachments\":[")
		for att, ai in attachments {
			if ai > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, att)
		}
		strings.write_byte(&sb, ']')
	}
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_steer_queued :: proc(c: ^Daemon_Client, thread_id: string, queue_id: string = "") -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"steer_queued\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	if len(queue_id) > 0 {
		strings.write_string(&sb, ",\"queue_id\":")
		json_write_str(&sb, queue_id)
	}
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_remove_queued :: proc(c: ^Daemon_Client, thread_id, queue_id: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"remove_queued\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, ",\"queue_id\":")
	json_write_str(&sb, queue_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_edit_queued :: proc(c: ^Daemon_Client, thread_id, queue_id, prompt: string, attachments: []string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"edit_queued\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, ",\"queue_id\":")
	json_write_str(&sb, queue_id)
	strings.write_string(&sb, ",\"prompt\":")
	json_write_str(&sb, prompt)
	strings.write_string(&sb, ",\"attachments\":[")
	for att, ai in attachments {
		if ai > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, att)
	}
	strings.write_string(&sb, "]}")
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_reorder_queued :: proc(c: ^Daemon_Client, thread_id, queue_id: string, delta: int) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"reorder_queued\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, ",\"queue_id\":")
	json_write_str(&sb, queue_id)
	fmt.sbprintf(&sb, ",\"delta\":%d}}", delta)
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_clear_queued :: proc(c: ^Daemon_Client, thread_id: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"clear_queued\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_stop_thread :: proc(c: ^Daemon_Client, thread_id: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"stop\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_set_thread_model :: proc(c: ^Daemon_Client, thread_id, model_id: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"set_thread_model\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, ",\"model_id\":")
	json_write_str(&sb, model_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_save_prefs :: proc(c: ^Daemon_Client, prefs: ^Store_Prefs) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"save_prefs\",\"prefs\":")
	json_write_prefs(&sb, prefs)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_import_onboarding :: proc(
	c: ^Daemon_Client,
	groups: []Store_Group,
	threads: []struct { group_idx: int, title: string },
	prefs: ^Store_Prefs,
) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"import_onboarding\",\"prefs\":")
	json_write_prefs(&sb, prefs)
	strings.write_string(&sb, ",\"groups\":[")
	for g, gi in groups {
		if gi > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, "{\"name\":")
		json_write_str(&sb, g.name)
		strings.write_string(&sb, ",\"path\":")
		json_write_str(&sb, g.path)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "],\"threads\":[")
	for th, ti in threads {
		if ti > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, "{\"group_idx\":")
		fmt.sbprintf(&sb, "%d,\"title\":", th.group_idx)
		json_write_str(&sb, th.title)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_delete_thread :: proc(c: ^Daemon_Client, thread_id: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"delete_thread\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_reorder_thread :: proc(c: ^Daemon_Client, thread_id, target_thread_id: string, after: bool) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"reorder_thread\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, ",\"target_thread_id\":")
	json_write_str(&sb, target_thread_id)
	strings.write_string(&sb, ",\"after\":")
	strings.write_string(&sb, after ? "true" : "false")
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_set_thread_group :: proc(c: ^Daemon_Client, thread_id: string, group_idx: int) -> bool {
	if !c.chat_project || group_idx < 0 || group_idx >= len(c.state.groups) do return false
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"set_thread_group\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	fmt.sbprintf(&sb, ",\"group_idx\":%d", group_idx)
	strings.write_string(&sb, ",\"group_path\":")
	json_write_str(&sb, c.state.groups[group_idx].path)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

// Any folder; the daemon finds the project it is listed under.
daemon_client_set_thread_folder :: proc(c: ^Daemon_Client, thread_id, dir: string) -> bool {
	if !c.chat_project do return false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"set_thread_group","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"cwd":`)
	json_write_str(&sb, dir)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_set_thread_flags :: proc(c: ^Daemon_Client, thread_id: string, pinned, archived: bool) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"set_thread_flags\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, ",\"pinned\":")
	strings.write_string(&sb, pinned ? "true" : "false")
	strings.write_string(&sb, ",\"archived\":")
	strings.write_string(&sb, archived ? "true" : "false")
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

// Out of the list, kept and searchable.
daemon_client_set_thread_archived :: proc(c: ^Daemon_Client, thread_id: string) {
	if i := store_find_thread(&c.state, thread_id); i >= 0 && !c.state.threads[i].archived do _ = daemon_client_set_thread_flags(c, thread_id, c.state.threads[i].pinned, true)
}

daemon_client_close_group_threads :: proc(c: ^Daemon_Client, group_idx: int) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	fmt.sbprintf(&sb, "{{\"op\":\"close_group_threads\",\"group_idx\":%d}}", group_idx)
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_reorder_group :: proc(c: ^Daemon_Client, from_idx, to_idx: int) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"reorder_group\",\"from_idx\":")
	fmt.sbprintf(&sb, "%d,\"to_idx\":%d", from_idx, to_idx)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_add_group :: proc(c: ^Daemon_Client, name, path: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"add_group\",\"name\":")
	json_write_str(&sb, name)
	strings.write_string(&sb, ",\"path\":")
	json_write_str(&sb, path)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_delete_group :: proc(c: ^Daemon_Client, group_idx: int) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"delete_group\",\"group_idx\":")
	fmt.sbprintf(&sb, "%d", group_idx)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_restore_closed :: proc(c: ^Daemon_Client) -> bool {
	return daemon_client_write_line(c, `{"op":"restore_closed"}`)
}

daemon_client_redo_close :: proc(c: ^Daemon_Client) -> bool {
	return daemon_client_write_line(c, `{"op":"redo_close"}`)
}

daemon_client_tag_agent :: proc(
	c: ^Daemon_Client,
	parent_thread_id: string,
	group_idx: int,
	target_model_id: string,
	sender_model_id: string,
	prompt: string,
	cwd: string,
	attachments: []string = nil,
	all_model_ids: []string = nil, // every tagged agent, in mention order (group_chat.odin)
	effort: Effort_Level = .Default,
) -> bool {
	if len(parent_thread_id) == 0 do analytics_record_chat(target_model_id) // a new chat that opens with an @mention
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"tag_agent\",\"parent_session_id\":")
	json_write_str(&sb, parent_thread_id)
	fmt.sbprintf(&sb, ",\"group_idx\":%d,\"model_id\":", group_idx)
	json_write_str(&sb, target_model_id)
	strings.write_string(&sb, ",\"sender_model_id\":")
	json_write_str(&sb, sender_model_id)
	strings.write_string(&sb, ",\"prompt\":")
	json_write_str(&sb, prompt)
	strings.write_string(&sb, ",\"cwd\":")
	json_write_str(&sb, cwd)
	if effort != .Default {
		strings.write_string(&sb, ",\"effort\":")
		json_write_str(&sb, effort_wire(effort))
	}
	perm_ui_write_send(&sb, c, parent_thread_id) // approvals_ui.odin: mode picked on the home composer
	if len(all_model_ids) > 1 {
		strings.write_string(&sb, ",\"agents\":[")
		for id, i in all_model_ids {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, id)
		}
		strings.write_byte(&sb, ']')
	}
	if len(attachments) > 0 {
		strings.write_string(&sb, ",\"attachments\":[")
		for att, ai in attachments {
			if ai > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, att)
		}
		strings.write_byte(&sb, ']')
	}
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_shutdown :: proc(c: ^Daemon_Client) -> bool {
	return daemon_client_write_line(c, `{"op":"shutdown"}`)
}

// ── Reactive Event Engine Client Wrappers ────────────────────────────────────

daemon_client_events_fetch :: proc(c: ^Daemon_Client) -> bool {
	return daemon_client_write_line(c, `{"op":"events_state"}`)
}

daemon_client_events_upsert_source :: proc(c: ^Daemon_Client, src: ^Event_Source) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_upsert_source\",\"source\":")
	event_source_write_json(&sb, src, false)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_events_delete_source :: proc(c: ^Daemon_Client, id_or_name: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_delete_source\",\"id\":")
	json_write_str(&sb, id_or_name)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_events_upsert_route :: proc(c: ^Daemon_Client, route: ^Event_Route) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_upsert_route\",\"route\":")
	event_route_write_json(&sb, route)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_events_delete_route :: proc(c: ^Daemon_Client, route_id: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_delete_route\",\"id\":")
	json_write_str(&sb, route_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_events_toggle_route :: proc(c: ^Daemon_Client, route_id: string, enabled: bool) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_toggle_route\",\"id\":")
	json_write_str(&sb, route_id)
	strings.write_string(&sb, ",\"enabled\":")
	strings.write_string(&sb, enabled ? "true" : "false")
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_events_replay :: proc(c: ^Daemon_Client, log_id: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_replay\",\"log_id\":")
	json_write_str(&sb, log_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_events_emit_test :: proc(c: ^Daemon_Client, provider: string, source_name: string = "") -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_emit_test\",\"provider\":")
	json_write_str(&sb, provider)
	if len(source_name) > 0 {
		strings.write_string(&sb, ",\"source_name\":")
		json_write_str(&sb, source_name)
	}
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_events_approve_action :: proc(c: ^Daemon_Client, approval_id: string, edited_draft: string = "", has_edit: bool = false) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_approve_action\",\"approval_id\":")
	json_write_str(&sb, approval_id)
	if has_edit {
		strings.write_string(&sb, ",\"draft_text\":")
		json_write_str(&sb, edited_draft)
	}
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_events_dismiss_action :: proc(c: ^Daemon_Client, approval_id: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_dismiss_action\",\"approval_id\":")
	json_write_str(&sb, approval_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_events_reset_taint :: proc(c: ^Daemon_Client, thread_id: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"events_reset_taint\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_thread_link_add :: proc(c: ^Daemon_Client, thread_id: string, link: Thread_Link) -> bool {
	if len(thread_id) == 0 || link.kind == .Unknown || len(link.key) == 0 do return false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"thread_link_add","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"link":`)
	l := link
	thread_link_write_obj(&sb, &l)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_thread_link_remove :: proc(c: ^Daemon_Client, thread_id: string, kind: Forge_Link_Kind, host, scope, key: string) -> bool {
	if len(thread_id) == 0 || kind == .Unknown || len(key) == 0 do return false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"thread_link_remove","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"kind":`)
	json_write_str(&sb, forge_link_kind_wire(kind))
	strings.write_string(&sb, `,"host":`)
	json_write_str(&sb, host)
	strings.write_string(&sb, `,"scope":`)
	json_write_str(&sb, scope)
	strings.write_string(&sb, `,"key":`)
	json_write_str(&sb, key)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}
