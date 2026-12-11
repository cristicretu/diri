package diri

// The person's browser for computer use (diri-cua's extension bridge, cua/src/ext_*.odin):
//
// - Daemon: diri-cua asks {"op":"cua_ask","thread_id","request_id","kind":"tab"|"setup",
//   "tab_title","tab_url"} over the daemon socket and keeps the connection open. The request
//   becomes an approval card in that chat (approvals.odin) whatever the permission mode: a
//   tab of the person's browser, or setting the browser up, is always their call. The
//   answer goes back on the same connection as {"ev":"cua_answer","request_id","allow"};
//   when diri-cua goes away first, the card is withdrawn.
// - App: the card's labels, the Set up action behind it, and the "Your browser" row on
//   Settings > General (status from `diri-cua browser-status`, setup from
//   `diri-cua browser-setup --open`, both off the main thread).

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

CUA_TAB_TOOL   :: "cua_tab"
CUA_SETUP_TOOL :: "cua_browser_setup"

cua_ask_is :: proc(tool: string) -> bool {
	return tool == CUA_TAB_TOOL || tool == CUA_SETUP_TOOL
}

// ── Daemon side ──────────────────────────────────────────────────────────────

Cua_Ask_Route :: struct {
	thread_id:  string,
	request_id: string,
	fd:         i32,
}

g_cua_ask_routes: [dynamic]Cua_Ask_Route

@(private = "file")
cua_ask_agent_name :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return "Claude"
	case .Codex:  return "Codex"
	case .Gemini: return "Gemini"
	case .Acp:    return "The agent"
	}
	return "The agent"
}

// Card text for a request. `agent` is "Claude", "Codex", ...
cua_ask_card_text :: proc(agent, kind, tab_title, tab_url: string, allocator := context.temp_allocator) -> (title, detail: string) {
	if kind == "setup" {
		return fmt.aprintf("Let %s use your browser?", agent, allocator = allocator),
			strings.clone("Your sign-ins would work there. Setup adds Diri's extension, which only uses tabs the agent opens and tabs you allow.", allocator)
	}
	name := strings.trim_space(tab_title)
	if len(name) == 0 do name = "Untitled"
	if len(name) > 60 do name = fmt.tprintf("%s…", name[:57])
	return fmt.aprintf("Let %s use the tab \"%s\"?", agent, name, allocator = allocator), strings.clone(approval_url_host(tab_url), allocator)
}

cua_ask_answer_line :: proc(request_id: string, allow: bool, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"ev":"cua_answer","request_id":`)
	json_write_str(&sb, request_id)
	strings.write_string(&sb, allow ? `,"allow":true}` : `,"allow":false}`)
	return strings.to_string(sb)
}

cua_ask_daemon_op :: proc(d: ^Daemon, fd: i32, obj: json.Object) {
	tid := json_obj_str(obj, "thread_id", "")
	rid := json_obj_str(obj, "request_id", "")
	kind := json_obj_str(obj, "kind", "tab")
	if len(rid) == 0 do return
	tidx := store_find_thread(&d.state, tid)
	ji := daemon_find_job(d, tid)
	if tidx < 0 || ji < 0 || len(d.state.threads[tidx].tool_approvals) >= APPROVAL_MAX_QUEUE {
		_ = daemon_send_line(fd, cua_ask_answer_line(rid, false))
		return
	}
	th := &d.state.threads[tidx]
	title, detail := cua_ask_card_text(cua_ask_agent_name(d.jobs[ji].provider), kind, json_obj_str(obj, "tab_title", ""), json_obj_str(obj, "tab_url", ""))
	append(&th.tool_approvals, Tool_Approval{
		id         = strings.clone(rid),
		tool       = strings.clone(kind == "setup" ? CUA_SETUP_TOOL : CUA_TAB_TOOL),
		title      = strings.clone(title),
		detail     = strings.clone(detail),
		msg_idx    = d.jobs[ji].msg_idx,
		created_at = diri_now_unix(),
	})
	append(&g_cua_ask_routes, Cua_Ask_Route{thread_id = strings.clone(tid), request_id = strings.clone(rid), fd = fd})
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

@(private = "file")
cua_ask_route_drop :: proc(i: int) {
	delete(g_cua_ask_routes[i].thread_id)
	delete(g_cua_ask_routes[i].request_id)
	ordered_remove(&g_cua_ask_routes, i)
}

// approvals_settle's answer for a cua card.
cua_ask_answer :: proc(d: ^Daemon, thread_id, request_id: string, allow: bool) {
	for r, i in g_cua_ask_routes {
		if r.thread_id != thread_id || r.request_id != request_id do continue
		_ = daemon_send_line(r.fd, cua_ask_answer_line(request_id, allow))
		cua_ask_route_drop(i)
		return
	}
}

// The asking diri-cua closed its connection: its cards go away unanswered.
cua_ask_client_gone :: proc(d: ^Daemon, fd: i32) {
	changed := false
	i := 0
	for i < len(g_cua_ask_routes) {
		r := g_cua_ask_routes[i]
		if r.fd != fd {
			i += 1
			continue
		}
		tid := strings.clone(r.thread_id, context.temp_allocator)
		rid := strings.clone(r.request_id, context.temp_allocator)
		cua_ask_route_drop(i)
		if tidx := store_find_thread(&d.state, tid); tidx >= 0 {
			th := &d.state.threads[tidx]
			for &a, qi in th.tool_approvals {
				if a.id == rid && cua_ask_is(a.tool) {
					approvals_settle(d, th, qi, .Gone)
					changed = true
					break
				}
			}
		}
	}
	if changed {
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}
}

// ── Approval card ────────────────────────────────────────────────────────────

cua_ask_allow_label :: proc(a: ^Tool_Approval) -> string {
	switch a.tool {
	case CUA_SETUP_TOOL: return "Set up"
	case CUA_TAB_TOOL:   return "Allow"
	}
	return "Allow once"
}

cua_ask_deny_label :: proc(a: ^Tool_Approval) -> string {
	if a.tool == CUA_SETUP_TOOL do return "Not now"
	return "Deny"
}

// Called before the decision goes to the daemon: "Set up" also runs setup here, where the
// browser and Finder can be opened.
cua_ask_on_decide :: proc(a: ^Tool_Approval, decision: string) {
	if a != nil && a.tool == CUA_SETUP_TOOL && decision == "allow" do bext_trigger_setup()
}

// ── Settings > General: "Your browser" ──────────────────────────────────────

Bext_Status :: enum u8 {
	Unknown,
	Not_Set_Up,
	Waiting,   // set up; the extension has not connected yet
	Connected,
	Error,
}

Bext_State :: struct {
	status:      Bext_Status,
	browser_buf: [64]u8,
	browser_len: int,
	error_buf:   [160]u8,
	error_len:   int,
	in_flight:   bool,
	setting_up:  bool,
	next_check:  time.Tick,
	last_draw:   time.Tick,
	btn_r:       Rect,
}

g_bext: Bext_State

bext_browser :: proc() -> string { return string(g_bext.browser_buf[:g_bext.browser_len]) }

@(private = "file")
bext_set_str :: proc(buf: []u8, n: ^int, s: string) {
	n^ = copy(buf, s)
}

// Applies `diri-cua browser-status` output.
bext_apply_status :: proc(s: ^Bext_State, raw: string) {
	v, err := json.parse(transmute([]u8)strings.trim_space(raw), allocator = context.temp_allocator)
	if err != .None do return
	o, ok := v.(json.Object)
	if !ok do return
	connected := json_obj_bool(o, "connected", false)
	set_up := json_obj_bool(o, "set_up", false)
	if connected {
		s.status = .Connected
		b := json_obj_str(o, "browser", "")
		// A helper from beta 5 or older, still running until the browser restarts, names the browser
		// with a piece of a request.
		if strings.contains_any(b, `{"`) do b = ""
		bext_set_str(s.browser_buf[:], &s.browser_len, b)
	} else if set_up {
		s.status = .Waiting
	} else {
		s.status = .Not_Set_Up
	}
}

// Applies `diri-cua browser-setup` output.
bext_apply_setup :: proc(s: ^Bext_State, raw: string) {
	v, err := json.parse(transmute([]u8)strings.trim_space(raw), allocator = context.temp_allocator)
	o, ok := v.(json.Object)
	if err != .None || !ok {
		s.status = .Error
		bext_set_str(s.error_buf[:], &s.error_len, "Couldn't set up the browser")
		return
	}
	if !json_obj_bool(o, "ok", false) {
		s.status = .Error
		e := json_obj_str(o, "error", "")
		msg := "Couldn't set up the browser"
		if len(e) > 0 do msg = strings.concatenate({strings.to_upper(e[:1], context.temp_allocator), e[1:]}, context.temp_allocator)
		bext_set_str(s.error_buf[:], &s.error_len, msg)
		return
	}
	s.status = .Waiting
	bext_set_str(s.browser_buf[:], &s.browser_len, json_obj_str(o, "preferred", ""))
}

// What the row shows: status text (muted, or red for an error) and the button ("" = none).
bext_row_text :: proc(s: ^Bext_State) -> (status: string, button: string, is_error: bool) {
	switch s.status {
	case .Unknown:    return "", "", false
	case .Not_Set_Up: return "", s.setting_up ? "Setting up…" : "Set up", false
	case .Waiting:
		b := string(s.browser_buf[:s.browser_len])
		if len(b) == 0 do b = "your browser"
		return fmt.tprintf("Load the Diri extension in %s", b), "Open again", false
	case .Connected:
		b := string(s.browser_buf[:s.browser_len])
		return len(b) > 0 ? b : "Connected", "", false
	case .Error:      return string(s.error_buf[:s.error_len]), "Try again", true
	}
	return "", "", false
}

@(private = "file") g_bext_out: [4096]u8
@(private = "file") g_bext_out_len: int
@(private = "file") g_bext_job_setup: bool

@(private = "file")
bext_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_bext_out_len = 0
	bin, found := computer_use_discover_binary("", context.temp_allocator)
	if !found || !computer_use_is_native_binary(bin) do return
	cmd := g_bext_job_setup ? []string{bin, "browser-setup", "--open"} : []string{bin, "browser-status"}
	st, stdout, _, err := proc_exec(os.Process_Desc{command = cmd}, context.temp_allocator)
	if err != nil || !st.exited do return
	g_bext_out_len = copy(g_bext_out[:], stdout)
}

@(private = "file")
bext_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	out := string(g_bext_out[:g_bext_out_len])
	if g_bext_job_setup {
		g_bext.setting_up = false
		bext_apply_setup(&g_bext, out)
	} else if len(out) > 0 {
		bext_apply_status(&g_bext, out)
	}
	g_bext.in_flight = false
	// Waiting for the extension: look again in a second while Settings is open.
	g_bext.next_check = time.tick_now()
	diri_os_request_render()
}

bext_trigger_setup :: proc() {
	if g_bext.in_flight do return
	g_bext.in_flight = true
	g_bext.setting_up = true
	g_bext_job_setup = true
	diri_os_dispatch_async_bg(bext_work, bext_done, nil)
}

// Per frame while Settings > General is open: one status check on open, then once a
// second only while waiting for the extension. Returns true while a check is pending, so
// the caller keeps frames coming.
bext_poll :: proc() -> bool {
	if g_bext.in_flight do return true
	wait_ms := g_bext.status == .Unknown ? 0 : 1000
	if g_bext.status == .Connected || g_bext.status == .Not_Set_Up || g_bext.status == .Error {
		return false
	}
	if g_bext.next_check != {} && time.duration_milliseconds(time.tick_since(g_bext.next_check)) < f64(wait_ms) do return true
	g_bext.in_flight = true
	g_bext_job_setup = false
	diri_os_dispatch_async_bg(bext_work, bext_done, nil)
	return true
}


// Draws the row at `cy` (same pitch as the rows above). Returns true to keep animating.
bext_settings_draw :: proc(dl: ^Draw_List, px, cy, pw: f32, th: ^Theme, mx, my: f32, live: bool) -> bool {
	g_bext.btn_r = {}
	// Settings just opened: look again (the extension may have connected or gone away).
	if g_bext.last_draw == {} || time.duration_milliseconds(time.tick_since(g_bext.last_draw)) > 500 {
		if !g_bext.in_flight && g_bext.status != .Waiting do g_bext.status = .Unknown
	}
	g_bext.last_draw = time.tick_now()
	draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
	label := "Your browser"
	l_r := Rect{px, cy + 7, measure_text(label, 13.5, .Regular) + 4, 20}
	draw_text_ellipsized(dl, label, px, l_r, max(60, pw - 160), 13.5, th.text, .Regular)
	tip(l_r, "Agents open background tabs in your browser, where you're signed in", "", 43, !live)
	status, button, is_error := bext_row_text(&g_bext)
	right := px + pw
	if len(button) > 0 {
		bw := measure_text(button, 12.5, .Regular) + 28.0
		g_bext.btn_r = Rect{right - bw, cy + 2, bw, 30}
		draw_ff_button(dl, g_bext.btn_r, button, .Outline, th, .Compact, live && !g_bext.setting_up && rect_contains(g_bext.btn_r, mx, my), false, false)
		right = g_bext.btn_r.x - 12
	}
	if len(status) > 0 {
		sx := px + 140
		sw := max(40, right - sx)
		col := is_error ? rgba_hex(0xEF4444) : th.text_muted
		tw := min(sw, measure_text(status, 12.5, .Regular) + 2)
		if tw < sw do draw_text_right(dl, status, Rect{sx, cy + 7, sw, 20}, 0, 12.5, col, .Regular)
		else do draw_text_ellipsized(dl, status, right - tw, Rect{right - tw, cy + 7, tw, 20}, tw, 12.5, col, .Regular)
	}
	return bext_poll()
}

bext_settings_click :: proc(mx, my: f32) -> bool {
	if g_bext.btn_r.w <= 0 || !rect_contains(g_bext.btn_r, mx, my) do return false
	if !g_bext.setting_up do bext_trigger_setup()
	return true
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_cua_ask_card_text :: proc(t: ^testing.T) {
	title, detail := cua_ask_card_text("Claude", "tab", "Inbox (3) - me@example.com - Gmail", "https://mail.google.com/mail/u/0/#inbox")
	testing.expect_value(t, title, `Let Claude use the tab "Inbox (3) - me@example.com - Gmail"?`)
	testing.expect_value(t, detail, "mail.google.com")
	st, _ := cua_ask_card_text("Gemini", "setup", "", "")
	testing.expect_value(t, st, "Let Gemini use your browser?")
	testing.expect_value(t, cua_ask_answer_line("cua-1-2", true), `{"ev":"cua_answer","request_id":"cua-1-2","allow":true}`)
	a := Tool_Approval{tool = CUA_SETUP_TOOL}
	testing.expect_value(t, cua_ask_allow_label(&a), "Set up")
	testing.expect_value(t, cua_ask_deny_label(&a), "Not now")
	b := Tool_Approval{tool = "Bash"}
	testing.expect_value(t, cua_ask_allow_label(&b), "Allow once")
}

// Full access never answers for the person: a browser tab always asks.
@(test)
test_cua_ask_never_auto_allowed :: proc(t: ^testing.T) {
	s: Store_State
	testing.expect_value(t, approval_auto_decision(&s, "/p", .Full, CUA_TAB_TOOL, nil), Approval_Auto.Ask)
	testing.expect_value(t, approval_auto_decision(&s, "/p", .Plan, CUA_SETUP_TOOL, nil), Approval_Auto.Ask)
	testing.expect_value(t, approval_auto_decision(&s, "/p", .Full, "Bash", nil), Approval_Auto.Allow)
}

@(test)
test_bext_status_rows :: proc(t: ^testing.T) {
	s: Bext_State
	bext_apply_status(&s, `{"connected":false,"set_up":false,"browser":""}`)
	st, btn, _ := bext_row_text(&s)
	testing.expect_value(t, st, "")
	testing.expect_value(t, btn, "Set up")
	bext_apply_setup(&s, `{"ok":true,"browsers":["Helium"],"preferred":"Helium"}`)
	st, btn, _ = bext_row_text(&s)
	testing.expect_value(t, st, "Load the Diri extension in Helium")
	testing.expect_value(t, btn, "Open again")
	bext_apply_status(&s, `{"connected":true,"set_up":true,"browser":"Helium"}`)
	st, btn, _ = bext_row_text(&s)
	testing.expect_value(t, st, "Helium")
	testing.expect_value(t, btn, "")
	bext_apply_status(&s, `{"connected":true,"set_up":true,"browser":"{\"op\":"}`)
	st, _, _ = bext_row_text(&s)
	testing.expect_value(t, st, "Connected")
	bext_apply_setup(&s, `{"ok":false,"error":"no supported browser found"}`)
	is_err: bool
	st, btn, is_err = bext_row_text(&s)
	testing.expect_value(t, st, "No supported browser found")
	testing.expect(t, is_err && btn == "Try again")
}

@(private = "file")
cua_ask_test_read_line :: proc(fd: posix.FD) -> string {
	buf: [512]u8
	pfd := posix.pollfd{fd = fd, events = {.IN}}
	if posix.poll(&pfd, 1, 1000) <= 0 do return ""
	n := posix.read(fd, &buf[0], len(buf))
	if n <= 0 do return ""
	return strings.clone(strings.trim_space(string(buf[:n])), context.temp_allocator)
}

// diri-cua's question becomes a card in its chat; the person's answer goes back on the same
// connection; a second question whose asker disconnects is withdrawn and recorded.
@(test)
test_cua_ask_daemon_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		delete(g_cua_ask_routes)
		g_cua_ask_routes = nil
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		store_state_destroy(&d.state)
	}
	append(&d.state.threads, Store_Thread{id = strings.clone("t-c"), title = strings.clone("Mail"), model_id = strings.clone("claude-opus-5-5"), perm_mode = .Full})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("check my mail")})
	append(&th.messages, Store_Message{text = strings.clone("")})
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-c"), msg_idx = 1, provider = .Claude, pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})

	sv: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &sv) == .OK)
	defer posix.close(sv[0])
	defer posix.close(sv[1])
	daemon_handle_client_line(&d, i32(sv[0]), `{"op":"cua_ask","thread_id":"t-c","request_id":"cua-9-1","kind":"tab","tab_title":"Inbox - Gmail","tab_url":"https://mail.google.com/mail/u/0/"}`)
	th = &d.state.threads[0]
	testing.expect_value(t, len(th.tool_approvals), 1) // Full access still asks
	testing.expect_value(t, th.tool_approvals[0].title, `Let Claude use the tab "Inbox - Gmail"?`)
	testing.expect_value(t, th.tool_approvals[0].detail, "mail.google.com")
	testing.expect_value(t, th.tool_approvals[0].rule_label, "") // no "Always" button
	daemon_handle_client_line(&d, -1, `{"op":"approval_decide","thread_id":"t-c","id":"cua-9-1","decision":"allow"}`)
	testing.expect_value(t, cua_ask_test_read_line(sv[1]), `{"ev":"cua_answer","request_id":"cua-9-1","allow":true}`)
	th = &d.state.threads[0]
	testing.expect_value(t, len(th.tool_approvals), 0)
	testing.expect_value(t, th.messages[1].asked[0].answer, "Allowed")

	daemon_handle_client_line(&d, i32(sv[0]), `{"op":"cua_ask","thread_id":"t-c","request_id":"cua-9-2","kind":"setup"}`)
	testing.expect_value(t, d.state.threads[0].tool_approvals[0].tool, CUA_SETUP_TOOL)
	cua_ask_client_gone(&d, i32(sv[0]))
	testing.expect_value(t, len(d.state.threads[0].tool_approvals), 0)
	testing.expect_value(t, len(g_cua_ask_routes), 0)

	// No running agent in that chat: answered no at once, no card.
	daemon_handle_client_line(&d, i32(sv[0]), `{"op":"cua_ask","thread_id":"t-none","request_id":"cua-9-3","kind":"tab"}`)
	testing.expect_value(t, cua_ask_test_read_line(sv[1]), `{"ev":"cua_answer","request_id":"cua-9-3","allow":false}`)
}

// ── Per-chat computer-use config ─────────────────────────────────────────────

// Adds the chat's identity to the diri-computer-use entry's env, so the browser extension
// groups this chat's tabs under its title and approval cards land in this chat.
cua_mcp_config_for_thread :: proc(cfg, thread_id, sock, title: string, allocator := context.temp_allocator, agent_name := "Claude", fast_worker := false) -> string {
	key :: `"env":{`
	i := strings.index(cfg, key)
	if i < 0 do return cfg
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, cfg[:i + len(key)])
	label := strings.trim_space(title)
	if len(label) > 40 do label = fmt.tprintf("%s…", label[:39])
	pairs := [5][2]string{
		{"DIRI_SESSION_ID", thread_id},
		{"DIRI_SOCKET", sock},
		{"DIRI_CUA_LABEL", label},
		{"DIRI_CUA_AGENT", agent_name},
		{"DIRI_CUA_FAST_WORKER", fast_worker ? "1" : ""},
	}
	for p in pairs {
		if len(p[1]) == 0 do continue
		json_write_str(&sb, p[0])
		strings.write_byte(&sb, ':')
		json_write_str(&sb, p[1])
		strings.write_byte(&sb, ',')
	}
	strings.write_string(&sb, cfg[i + len(key):])
	return strings.to_string(sb)
}

cua_mcp_config_name :: proc(thread_id: string) -> string {
	b := make([]u8, min(len(thread_id), 48), context.temp_allocator)
	for &c, i in b {
		x := thread_id[i]
		ok := (x >= 'a' && x <= 'z') || (x >= 'A' && x <= 'Z') || (x >= '0' && x <= '9') || x == '-' || x == '_'
		c = ok ? x : '_'
	}
	return fmt.tprintf("cua-mcp-%s.json", string(b))
}

@(test)
test_cua_mcp_config_for_thread :: proc(t: ^testing.T) {
	cfg, _ := computer_use_mcp_config_json("/x/diri-cua", .Claude, "", "", context.temp_allocator)
	out := cua_mcp_config_for_thread(cfg, "t-1", "/s/d.sock", "Check \"mail\"")
	v, err := json.parse(transmute([]u8)out, allocator = context.temp_allocator)
	testing.expect(t, err == .None, out)
	env := v.(json.Object)["mcpServers"].(json.Object)[CUA_MCP_SERVER_NAME].(json.Object)["env"].(json.Object)
	testing.expect_value(t, json_obj_str(env, "DIRI_SESSION_ID", ""), "t-1")
	testing.expect_value(t, json_obj_str(env, "DIRI_CUA_LABEL", ""), `Check "mail"`)
	testing.expect_value(t, json_obj_str(env, "CUA_DRIVER_EMBEDDED", ""), "1")
	testing.expect_value(t, json_obj_str(env, "DIRI_CUA_FAST_WORKER", ""), "")
	testing.expect_value(t, cua_mcp_config_name("../t 1"), "cua-mcp-___t_1.json")

	out_fast := cua_mcp_config_for_thread(cfg, "t-2", "/s/d.sock", "Fast UI", fast_worker = true)
	vf, errf := json.parse(transmute([]u8)out_fast, allocator = context.temp_allocator)
	testing.expect(t, errf == .None, out_fast)
	envf := vf.(json.Object)["mcpServers"].(json.Object)[CUA_MCP_SERVER_NAME].(json.Object)["env"].(json.Object)
	testing.expect_value(t, json_obj_str(envf, "DIRI_CUA_FAST_WORKER", ""), "1")

	testing.expect(t, model_is_fast_executor("claude-haiku-5-5"))
	testing.expect(t, model_is_fast_executor("gemini-2.5-flash"))
	testing.expect(t, model_is_fast_executor("claude-opus-5-5", .Low))
	testing.expect(t, !model_is_fast_executor("gemini-4-neon-high", .High))
	testing.expect(t, !model_is_fast_executor("claude-opus-5-5", .Default))
}
