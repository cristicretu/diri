package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
SETUP_TEST_SECRETS :: [?]string{
	"xoxb-SETUP-BOT-SECRET-991",
	"xapp-SETUP-APP-SECRET-992",
	"whsec-SETUP-GH-SECRET-993",
	"oauth-ACCESS-TOKEN-994",
	"Bearer ghp_HEADER-SECRET-995",
}

@(private = "file")
setup_test_scratch :: proc(name: string) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-setup-test-%s-%d-%d", strings.trim_right(base, "/"), name, os.get_pid(), time.now()._nsec)
	_ = os.make_directory_all(dir)
	return strings.clone(dir)
}

@(private = "file")
setup_test_daemon :: proc(dir: string) -> ^Daemon {
	context.allocator = runtime.heap_allocator()
	d := new(Daemon)
	d.listen_fd = -1
	store_state_init(&d.state)
	events_engine_init(&d.events)
	d.events.disable_spawn_in_tests = true
	d.events.now_ms_override = diri_now_unix() * 1000
	append(&d.state.groups, Store_Group{name = strings.clone("diri"), path = strings.clone(dir)})
	append(&d.state.threads, Store_Thread{
		id       = strings.clone("t-main"),
		cwd      = strings.clone(dir),
		model_id = strings.clone("claude-opus-5-5"),
		group_idx = 0,
	})
	append(&d.state.threads, Store_Thread{
		id       = strings.clone("t-tainted"),
		cwd      = strings.clone(dir),
		model_id = strings.clone("claude-opus-5-5"),
		group_idx = 0,
		tainted  = true,
	})
	return d
}

@(private = "file")
setup_test_daemon_free :: proc(d: ^Daemon) {
	context.allocator = runtime.heap_allocator()
	events_engine_destroy(&d.events)
	for &j in d.jobs do daemon_job_destroy(&j)
	delete(d.jobs)
	delete(d.reap_pids)
	store_state_destroy(&d.state)
	delete(d.clients)
	free(d)
}

@(private = "file")
setup_test_call :: proc(t: ^testing.T, srv: ^Mcp_Server, tool, args: string) -> (text: string, is_err: bool) {
	req := fmt.tprintf(`{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"%s","arguments":%s}}}}`, tool, args)
	reply, has := mcp_handle_jsonrpc_line(srv, req, context.temp_allocator)
	testing.expectf(t, has, "%s replies", tool)
	for sec in SETUP_TEST_SECRETS {
		testing.expectf(t, !strings.contains(reply, sec), "%s must never expose secret %s", tool, sec)
	}
	v, err := json.parse_string(reply, allocator = context.temp_allocator)
	if err != .None do return reply, true
	res := v.(json.Object)["result"].(json.Object)
	content := res["content"].(json.Array)
	text = json_obj_str(content[0].(json.Object), "text", "")
	is_err = json_obj_bool(res, "isError", false)
	return
}

@(private = "file")
setup_test_obj :: proc(text: string) -> json.Object {
	v, err := json.parse_string(text, allocator = context.temp_allocator)
	if err != .None do return nil
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
setup_test_add_mcp :: proc(id, name, slug, preset, url, cmd: string, enabled: bool, auth: Mcpx_Auth, access_token := "", header_val := "") {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_mcpx.mu)
	defer sync.mutex_unlock(&g_mcpx.mu)
	srv := Mcpx_Server{
		id      = strings.clone(id),
		name    = strings.clone(name),
		slug    = strings.clone(slug),
		preset  = strings.clone(preset),
		url     = strings.clone(url),
		command = strings.clone(cmd),
		enabled = enabled,
		auth    = auth,
	}
	if len(header_val) > 0 {
		append(&srv.secret_keys, strings.clone("Authorization"))
	}
	append(&g_mcpx.cfg.servers, srv)
	if len(access_token) > 0 || len(header_val) > 0 {
		sec := mcpx_secret_for(&g_mcpx.secrets, id, true)
		if len(access_token) > 0 do replace_str(&sec.token.access, access_token)
		if len(header_val) > 0 {
			append(&sec.headers, Mcpx_Pair{key = strings.clone("Authorization"), value = strings.clone(header_val)})
		}
	}
}

@(test)
test_setup_integrations_search :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	dir := setup_test_scratch("search")
	defer {
		mcpx_shutdown()
		os.remove_all(dir)
		delete(dir)
	}
	mcpx_shutdown()
	mcpx_boot(dir)

	d := setup_test_daemon(dir)
	defer setup_test_daemon_free(d)

	// Populate diverse MCP servers and event sources with real-looking secrets (must never leak!).
	secs := SETUP_TEST_SECRETS
	// 1. Slack MCP: OAuth + token -> ready
	setup_test_add_mcp("m-slack", "Slack", "slack", "slack", "https://mcp.slack.com/mcp", "", true, .OAuth, secs[3])
	// 2. Sentry MCP: OAuth, no token -> needs_connect
	setup_test_add_mcp("m-sentry", "Sentry", "sentry", "sentry", "https://mcp.sentry.dev/mcp", "", true, .OAuth)
	// 3. Notion MCP: disabled
	setup_test_add_mcp("m-notion", "Notion", "notion", "notion", "https://mcp.notion.com/mcp", "", false, .OAuth)
	// 4. Custom local MCP server -> ready
	setup_test_add_mcp("m-pg", "Postgres Local", "postgres-local", "", "", "/usr/local/bin/pg-mcp", true, .None)
	// 5. GitHub event source with secret -> ready; Folder event source disabled -> disabled
	{
		context.allocator = runtime.heap_allocator()
		append(&d.events.config.sources, Event_Source{
			id = strings.clone("ev-gh"), name = strings.clone("github"), kind = .GitHub,
			enabled = true, secret = strings.clone(secs[2]), api_token = strings.clone(secs[4]),
		})
		append(&d.events.config.sources, Event_Source{
			id = strings.clone("ev-folder"), name = strings.clone("watch-src"), kind = .Folder,
			enabled = false,
		})
		append(&d.events.config.sources, Event_Source{
			id = strings.clone("ev-slack"), name = strings.clone("slack-alerts"), kind = .Slack,
			enabled = true, bot_token = strings.clone(secs[0]), app_token = strings.clone(secs[1]),
		})
	}

	srv := Mcp_Server{caller_session_id = "t-main", direct_daemon = d}

	// Both tools are advertised in tools/list and instructions.
	list, _ := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, context.temp_allocator)
	testing.expect(t, strings.contains(list, `"name":"diri_integrations_search"`), "tools/list has diri_integrations_search")
	testing.expect(t, strings.contains(list, `"name":"diri_request_setup"`), "tools/list has diri_request_setup")

	// Unfiltered search returns built-in presets, configured servers, and event sources.
	txt, is_err := setup_test_call(t, &srv, "diri_integrations_search", `{}`)
	testing.expectf(t, !is_err, "search succeeds: %s", txt)
	o := setup_test_obj(txt)
	arr := o["integrations"].(json.Array)
	testing.expect(t, len(arr) >= 12, "includes all builtins plus custom server")

	find_by_id :: proc(arr: json.Array, id: string) -> (json.Object, bool) {
		for item in arr {
			io := item.(json.Object)
			if json_obj_str(io, "id") == id do return io, true
		}
		return nil, false
	}

	// Linear: unconfigured preset -> needs_install, kind="both", oauth=true, tools=true, events=true
	lin, ok_lin := find_by_id(arr, "linear")
	testing.expect(t, ok_lin, "linear present")
	testing.expect_value(t, json_obj_str(lin, "kind"), "both")
	testing.expect_value(t, json_obj_str(lin, "status"), "needs_install")
	lin_caps := lin["capabilities"].(json.Object)
	testing.expect_value(t, json_obj_bool(lin_caps, "tools"), true)
	testing.expect_value(t, json_obj_bool(lin_caps, "events"), true)
	testing.expect_value(t, json_obj_bool(lin_caps, "oauth"), true)

	// Slack: configured OAuth + token -> ready
	slk, ok_slk := find_by_id(arr, "slack")
	testing.expect(t, ok_slk, "slack present")
	testing.expect_value(t, json_obj_str(slk, "status"), "ready")

	// Sentry: configured OAuth, no token -> needs_connect
	sen, ok_sen := find_by_id(arr, "sentry")
	testing.expect(t, ok_sen, "sentry present")
	testing.expect_value(t, json_obj_str(sen, "status"), "needs_connect")

	// Notion: disabled
	notn, ok_notn := find_by_id(arr, "notion")
	testing.expect(t, ok_notn, "notion present")
	testing.expect_value(t, json_obj_str(notn, "status"), "disabled")

	// Custom MCP server: postgres-local -> ready, kind="mcp"
	pg, ok_pg := find_by_id(arr, "postgres-local")
	testing.expect(t, ok_pg, "custom postgres-local present")
	testing.expect_value(t, json_obj_str(pg, "kind"), "mcp")
	testing.expect_value(t, json_obj_str(pg, "status"), "ready")

	// Folder event source: disabled
	fld, ok_fld := find_by_id(arr, "folder")
	testing.expect(t, ok_fld, "folder present")
	testing.expect_value(t, json_obj_str(fld, "kind"), "event")
	testing.expect_value(t, json_obj_str(fld, "status"), "disabled")

	// Query filtering matches case-insensitively across id, name, and description.
	qtxt, qerr := setup_test_call(t, &srv, "diri_integrations_search", `{"query":"postgres"}`)
	testing.expect(t, !qerr, "filtered search succeeds")
	qarr := setup_test_obj(qtxt)["integrations"].(json.Array)
	testing.expect_value(t, len(qarr), 1)
	testing.expect_value(t, json_obj_str(qarr[0].(json.Object), "id"), "postgres-local")

	// Secret-looking keys in search args are refused.
	stxt, serr := setup_test_call(t, &srv, "diri_integrations_search", `{"token":"should-reject"}`)
	testing.expect(t, serr, "secret key rejected in search")
	testing.expect_value(t, json_obj_str(setup_test_obj(stxt), "code"), "tokens_not_accepted")
}

@(test)
test_setup_request_outcomes_and_security :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	dir := setup_test_scratch("request")
	defer {
		mcpx_shutdown()
		os.remove_all(dir)
		delete(dir)
	}
	mcpx_shutdown()
	mcpx_boot(dir)

	d := setup_test_daemon(dir)
	defer setup_test_daemon_free(d)

	setup_test_add_mcp("m-slack", "Slack", "slack", "slack", "https://mcp.slack.com/mcp", "", true, .OAuth, SETUP_TEST_SECRETS[3])
	setup_test_add_mcp("m-sentry", "Sentry", "sentry", "sentry", "https://mcp.sentry.dev/mcp", "", true, .OAuth)
	setup_test_add_mcp("m-notion", "Notion", "notion", "notion", "https://mcp.notion.com/mcp", "", false, .OAuth)

	srv := Mcp_Server{caller_session_id = "t-main", direct_daemon = d}
	th := &d.state.threads[0]

	// 1. Already ready -> {"outcome":"ready"}, NO card created.
	r1, e1 := setup_test_call(t, &srv, "diri_request_setup", `{"integration":"slack","reason":"Post the deploy summary to #releases."}`)
	testing.expect(t, !e1, "ready succeeds")
	testing.expect_value(t, json_obj_str(setup_test_obj(r1), "outcome"), "ready")
	testing.expect_value(t, len(th.setup_cards), 0)

	// 2. Needs install -> {"outcome":"requested","needs":"install"} + card attached.
	r2, e2 := setup_test_call(t, &srv, "diri_request_setup", `{"integration":"linear","reason":"Read open P1 issues and create a follow-up ticket."}`)
	testing.expect(t, !e2, "install request succeeds")
	o2 := setup_test_obj(r2)
	testing.expect_value(t, json_obj_str(o2, "outcome"), "requested")
	testing.expect_value(t, json_obj_str(o2, "needs"), "install")
	card_id := json_obj_str(o2, "card_id")
	testing.expect(t, len(card_id) > 0, "returns card_id")
	testing.expect_value(t, len(th.setup_cards), 1)
	testing.expect_value(t, th.setup_cards[0].needs, Setup_Card_Needs.Install)
	testing.expect_value(t, th.setup_cards[0].oauth, true)
	testing.expect_value(t, th.setup_cards[0].state, Setup_Card_State.Pending)

	// 3. Deduplication per (session, integration): updates reason in place, same card_id.
	r2b, e2b := setup_test_call(t, &srv, "diri_request_setup", `{"integration":"Linear","reason":"Fetch issue ENG-412 details."}`)
	testing.expect(t, !e2b, "dedup request succeeds")
	o2b := setup_test_obj(r2b)
	testing.expect_value(t, json_obj_bool(o2b, "deduplicated"), true)
	testing.expect_value(t, json_obj_str(o2b, "card_id"), card_id)
	testing.expect_value(t, len(th.setup_cards), 1)
	testing.expect_value(t, th.setup_cards[0].reason, "Fetch issue ENG-412 details.")

	// 4. Needs connect (configured OAuth server missing token) -> {"outcome":"requested","needs":"connect"}.
	r3, e3 := setup_test_call(t, &srv, "diri_request_setup", `{"integration":"sentry","reason":"Inspect the stack trace for checkout 500s."}`)
	testing.expect(t, !e3, "connect request succeeds")
	o3 := setup_test_obj(r3)
	testing.expect_value(t, json_obj_str(o3, "outcome"), "requested")
	testing.expect_value(t, json_obj_str(o3, "needs"), "connect")
	testing.expect_value(t, len(th.setup_cards), 2)
	testing.expect_value(t, th.setup_cards[1].needs, Setup_Card_Needs.Connect)

	// 5. Disabled -> {"outcome":"disabled","hint":"Turn it on in Settings › Integrations or click Turn on."} + Enable card.
	r4, e4 := setup_test_call(t, &srv, "diri_request_setup", `{"integration":"notion","reason":"Read the Q4 launch checklist page."}`)
	testing.expect(t, !e4, "disabled request succeeds")
	o4 := setup_test_obj(r4)
	testing.expect_value(t, json_obj_str(o4, "outcome"), "disabled")
	testing.expect_value(t, json_obj_str(o4, "hint"), "Turn it on in Settings › Integrations or click Turn on.")
	testing.expect_value(t, len(th.setup_cards), 3)
	testing.expect_value(t, th.setup_cards[2].needs, Setup_Card_Needs.Enable)

	// 6. Tainted session is rejected with tainted_session and adds no card.
	tainted_srv := Mcp_Server{caller_session_id = "t-tainted", direct_daemon = d}
	rt, et := setup_test_call(t, &tainted_srv, "diri_request_setup", `{"integration":"linear","reason":"Read issues."}`)
	testing.expect(t, et, "tainted session rejected")
	testing.expect_value(t, json_obj_str(setup_test_obj(rt), "code"), "tainted_session")
	testing.expect_value(t, len(d.state.threads[1].setup_cards), 0)

	// 7. Secret-looking keys in args are rejected unread.
	for bad_args in ([]string{
		`{"integration":"linear","reason":"Read issues.","token":"x"}`,
		`{"integration":"linear","reason":"Read issues.","api_key":"x"}`,
		`{"integration":"linear","reason":"Read issues.","headers":{"Authorization":"Bearer x"}}`,
		`{"integration":"linear","reason":"Read issues.","client_secret":"x"}`,
	}) {
		rs, es := setup_test_call(t, &srv, "diri_request_setup", bad_args)
		testing.expect(t, es, "secret arg rejected")
		testing.expect_value(t, json_obj_str(setup_test_obj(rs), "code"), "tokens_not_accepted")
	}

	// 8. State store JSON round-trip preserves setup_cards cleanly.
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &d.state, true, false)
	parsed: Store_State
	store_state_init(&parsed)
	defer store_state_destroy(&parsed)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &parsed), "state round-trip parses")
	testing.expect_value(t, len(parsed.threads[0].setup_cards), 3)
	testing.expect_value(t, parsed.threads[0].setup_cards[0].integration_id, "linear")
	testing.expect_value(t, parsed.threads[0].setup_cards[0].needs, Setup_Card_Needs.Install)
	testing.expect_value(t, parsed.threads[0].setup_cards[1].needs, Setup_Card_Needs.Connect)
	testing.expect_value(t, parsed.threads[0].setup_cards[2].needs, Setup_Card_Needs.Enable)
}

@(private = "file")
Wake_Rec :: struct {
	tidx:   int,
	prompt: [256]u8,
	plen:   int,
	queued: bool,
}

@(private = "file")
g_test_wakes: [8]Wake_Rec
@(private = "file")
g_test_wake_n: int

@(private = "file")
setup_test_record_wake :: proc(d: ^Daemon, tidx: int, prompt: string, queued: bool) {
	if g_test_wake_n < len(g_test_wakes) {
		r := &g_test_wakes[g_test_wake_n]
		r.tidx = tidx
		r.plen = copy(r.prompt[:], prompt)
		r.queued = queued
		g_test_wake_n += 1
	}
}

@(test)
test_setup_card_lifecycle_and_auto_resume :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	dir := setup_test_scratch("lifecycle")
	defer {
		g_setup_resume_test_hook = nil
		mcpx_shutdown()
		os.remove_all(dir)
		delete(dir)
	}
	mcpx_shutdown()
	mcpx_boot(dir)

	d := setup_test_daemon(dir)
	defer setup_test_daemon_free(d)

	g_test_wake_n = 0
	g_setup_resume_test_hook = setup_test_record_wake

	// Seed a disabled MCP server that already has a token (1-click Turn on),
	// and a Linear card that needs install + OAuth.
	setup_test_add_mcp("m-notion", "Notion", "notion", "notion", "https://mcp.notion.com/mcp", "", false, .OAuth, SETUP_TEST_SECRETS[3])

	srv := Mcp_Server{caller_session_id = "t-main", direct_daemon = d}

	// A. Request Linear (install + OAuth) -> Pending -> click Run -> installs preset + Connecting -> OAuth completes -> Connected + idle wake-up!
	r_lin, _ := setup_test_call(t, &srv, "diri_request_setup", `{"integration":"linear","reason":"Read open P1 issues."}`)
	lin_cid := json_obj_str(setup_test_obj(r_lin), "card_id")
	th := &d.state.threads[0]
	testing.expect_value(t, th.setup_cards[0].state, Setup_Card_State.Pending)

	// User clicks "Install and connect" on the inline card.
	act_run := setup_test_obj(fmt.tprintf(`{{"thread_id":"t-main","card_id":"%s","action":"run"}}`, lin_cid))
	setup_card_handle_app_action(d, act_run)
	testing.expect_value(t, th.setup_cards[0].state, Setup_Card_State.Connecting)
	testing.expect(t, len(th.setup_cards[0].server_id) > 0, "Linear preset installed with server_id")
	testing.expect_value(t, g_test_wake_n, 0)

	// Simulate OAuth completion arriving in g_mcpx.secrets + mcpx_daemon_tick reconciling.
	{
		context.allocator = runtime.heap_allocator()
		sync.mutex_lock(&g_mcpx.mu)
		sec := mcpx_secret_for(&g_mcpx.secrets, th.setup_cards[0].server_id, true)
		replace_str(&sec.token.access, SETUP_TEST_SECRETS[3])
		sync.mutex_unlock(&g_mcpx.mu)
		mcpx_changed()
	}
	mcpx_daemon_tick(d)
	testing.expect_value(t, th.setup_cards[0].state, Setup_Card_State.Connected)
	testing.expect_value(t, th.setup_cards[0].resumed, true)
	testing.expect_value(t, g_test_wake_n, 1)
	w0 := string(g_test_wakes[0].prompt[:g_test_wakes[0].plen])
	testing.expect(t, !g_test_wakes[0].queued, "idle thread wakes immediately")
	testing.expect(t, strings.contains(w0, "Linear is now connected"), "wake prompt mentions Linear")

	// Calling reconcile again does NOT double-wake!
	setup_cards_reconcile_mcp(d)
	testing.expect_value(t, g_test_wake_n, 1)

	// B. Disabled server: 1-click "Turn on" enables server via mcpx_upsert and immediately wakes agent.
	r_not, _ := setup_test_call(t, &srv, "diri_request_setup", `{"integration":"notion","reason":"Read release notes."}`)
	not_cid := json_obj_str(setup_test_obj(r_not), "card_id")
	act_en := setup_test_obj(fmt.tprintf(`{{"thread_id":"t-main","card_id":"%s","action":"run"}}`, not_cid))
	setup_card_handle_app_action(d, act_en)
	c_not := setup_card_find(th, not_cid)
	testing.expect(t, c_not != nil && c_not.state == .Connected, "Turn on enables and marks Connected")
	testing.expect_value(t, g_test_wake_n, 2)

	// C. Settings › Events completion while thread is BUSY queues follow-up instead of interrupting.
	r_ev, _ := setup_test_call(t, &srv, "diri_request_setup", `{"integration":"github","kind":"event","reason":"Watch pull request webhooks."}`)
	ev_cid := json_obj_str(setup_test_obj(r_ev), "card_id")
	th.running = true
	// User configures GitHub event source directly in Settings › Events (without clicking inline card).
	{
		context.allocator = runtime.heap_allocator()
		append(&d.events.config.sources, Event_Source{
			id = strings.clone("ev-gh-new"), name = strings.clone("github"), kind = .GitHub,
			enabled = true, secret = strings.clone(SETUP_TEST_SECRETS[2]),
		})
	}
	setup_cards_reconcile_events(d)
	c_ev := setup_card_find(th, ev_cid)
	testing.expect(t, c_ev != nil && c_ev.state == .Connected, "Settings › Events completion marks card Connected")
	testing.expect_value(t, g_test_wake_n, 3)
	testing.expect(t, g_test_wakes[2].queued, "busy thread queues follow-up")
	testing.expect_value(t, len(th.queued), 1)
	th.running = false

	// D. Cancel (Connecting -> Pending) and Dismiss (Pending -> Dismissed) never wake.
	r_s, _ := setup_test_call(t, &srv, "diri_request_setup", `{"integration":"sentry","reason":"Check recent crashes."}`)
	s_cid := json_obj_str(setup_test_obj(r_s), "card_id")
	setup_card_handle_app_action(d, setup_test_obj(fmt.tprintf(`{{"thread_id":"t-main","card_id":"%s","action":"connecting"}}`, s_cid)))
	testing.expect_value(t, setup_card_find(th, s_cid).state, Setup_Card_State.Connecting)
	setup_card_handle_app_action(d, setup_test_obj(fmt.tprintf(`{{"thread_id":"t-main","card_id":"%s","action":"cancel"}}`, s_cid)))
	testing.expect_value(t, setup_card_find(th, s_cid).state, Setup_Card_State.Pending)
	setup_card_handle_app_action(d, setup_test_obj(fmt.tprintf(`{{"thread_id":"t-main","card_id":"%s","action":"dismiss"}}`, s_cid)))
	testing.expect_value(t, setup_card_find(th, s_cid).state, Setup_Card_State.Dismissed)
	testing.expect_value(t, g_test_wake_n, 3)
}

@(test)
test_setup_card_ui_layout_and_hit_testing :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	saved_has := g_app.client.has_state
	saved_conn := g_app.client.connected
	saved_threads := g_app.client.state.threads
	saved_ov := g_app.beh.overlay_count
	defer {
		g_app.client.has_state = saved_has
		g_app.client.connected = saved_conn
		g_app.client.state.threads = saved_threads
		g_app.beh.overlay_count = saved_ov
		setup_card_frame_begin()
	}

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init for text metrics")

	// Primary button labels across all states.
	c_inst_oauth := Setup_Card{id = "c1", integration_id = "linear", name = "Linear", kind = "mcp", needs = .Install, oauth = true, state = .Pending, reason = "Read open bugs."}
	c_inst_plain := Setup_Card{id = "c2", integration_id = "github", name = "GitHub", kind = "mcp", needs = .Install, oauth = false, state = .Pending, reason = "Read PR comments."}
	c_conn       := Setup_Card{id = "c3", integration_id = "slack",  name = "Slack",  kind = "mcp", needs = .Connect, oauth = true, state = .Pending, reason = "Check #incidents."}
	c_enable     := Setup_Card{id = "c4", integration_id = "notion", name = "Notion", kind = "mcp", needs = .Enable,  oauth = true, state = .Pending, reason = "Read docs."}
	c_failed     := Setup_Card{id = "c5", integration_id = "sentry", name = "Sentry", kind = "mcp", needs = .Connect, oauth = true, state = .Failed,  error_msg = "Sign-in was cancelled."}
	testing.expect_value(t, setup_card_primary_label(&c_inst_oauth), "Install and connect")
	testing.expect_value(t, setup_card_primary_label(&c_inst_plain), "Install")
	testing.expect_value(t, setup_card_primary_label(&c_conn), "Connect")
	testing.expect_value(t, setup_card_primary_label(&c_enable), "Turn on")
	testing.expect_value(t, setup_card_primary_label(&c_failed), "Try again")

	// Set up a live client thread with 3 cards and draw them into a real Draw_List.
	th_list := make([dynamic]Store_Thread, 0, 1, context.temp_allocator)
	cards := make([dynamic]Setup_Card, 0, 3, context.temp_allocator)
	append(&cards,
		Setup_Card{id = "c-lin", integration_id = "linear", name = "Linear", kind = "mcp", needs = .Install, oauth = true, state = .Pending, reason = "Read open P1 bugs.", after_msg = 0},
		Setup_Card{id = "c-sen", integration_id = "sentry", name = "Sentry", kind = "mcp", needs = .Connect, oauth = true, state = .Connecting, reason = "Inspect recent errors.", after_msg = 0},
		Setup_Card{id = "c-done", integration_id = "slack", name = "Slack", kind = "mcp", needs = .Connect, oauth = true, state = .Connected, reason = "Read #incidents.", after_msg = 0},
	)
	msgs := make([dynamic]Store_Message, 0, 1, context.temp_allocator)
	append(&msgs, Store_Message{text = "I need Linear to read those bugs."})
	append(&th_list, Store_Thread{id = "t-ui", messages = msgs, setup_cards = cards})

	g_app.client.has_state = true
	g_app.client.connected = false // local UI state mutation only, no socket write
	g_app.client.state.threads = th_list
	g_app.beh.overlay_count = 0

	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	dl := Draw_List{quads = quads, cap = qcap}
	theme := theme_build(.Neutral, true, false)
	vp := Rect{0, 0, 720, 480}

	live := &g_app.client.state.threads[0]
	k_before := setup_cards_height_key(12345, live, 0)

	setup_card_frame_begin()
	h_drawn := setup_cards_draw_after_msg(&dl, live, 0, 40, 60, 600, vp, &theme, -100, -100, false)
	h_meas := setup_cards_height_after_msg(live, 0, 600)
	testing.expect(t, h_drawn > 100 && abs(h_drawn - h_meas) < 0.01, "drawn height matches measured height")

	// Hit boxes exist for Linear Primary & Dismiss, Sentry Cancel, and NOT for Connected Slack.
	r_prim, ok_prim := setup_card_hit_find("c-lin", .Primary)
	r_dism, ok_dism := setup_card_hit_find("c-lin", .Dismiss)
	r_canc, ok_canc := setup_card_hit_find("c-sen", .Cancel)
	_, ok_done := setup_card_hit_find("c-done", .Primary)
	testing.expect(t, ok_prim && r_prim.w > 60 && r_prim.h > 20, "Linear primary button hit recorded")
	testing.expect(t, ok_dism && r_dism.w >= 18, "Linear dismiss hit recorded")
	testing.expect(t, ok_canc && r_canc.w >= 40, "Sentry cancel hit recorded")
	testing.expect(t, !ok_done, "Connected card has no interactive hit box")

	testing.expect(t, setup_card_hover_pointer(r_prim.x + 4, r_prim.y + 4), "pointer cursor over primary button")
	testing.expect(t, !setup_card_hover_pointer(10, 10), "arrow cursor outside card actions")

	// Clicking Primary on Linear transitions Pending -> Connecting and changes height key.
	testing.expect(t, setup_card_mouse_down(&g_app, r_prim.x + 4, r_prim.y + 4, {}, {}), "click Primary consumed")
	testing.expect_value(t, live.setup_cards[0].state, Setup_Card_State.Connecting)
	testing.expect(t, setup_cards_height_key(12345, live, 0) != k_before, "height key invalidates on state change")

	// Clicking Cancel on Sentry transitions Connecting -> Pending.
	testing.expect(t, setup_card_mouse_down(&g_app, r_canc.x + 4, r_canc.y + 4, {}, {}), "click Cancel consumed")
	testing.expect_value(t, live.setup_cards[1].state, Setup_Card_State.Pending)

	// Clicking Dismiss on Linear transitions Connecting -> Dismissed.
	testing.expect(t, setup_card_mouse_down(&g_app, r_dism.x + 4, r_dism.y + 4, {}, {}), "click Dismiss consumed")
	testing.expect_value(t, live.setup_cards[0].state, Setup_Card_State.Dismissed)
}

// 2x Retina headless Metal screenshots for PR visual verification:
//   odin test src -o:minimal -minimum-os-version:14.0 -define:SETUP_CARD_PNG_OUT=/tmp/diri-setup-shots \
//     -define:ODIN_TEST_NAMES=diri.test_setup_card_screenshots_png \
//     "-extra-linker-flags:-framework Cocoa -framework CoreAudio -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework ImageIO -lsqlite3"
SETUP_CARD_PNG_OUT :: #config(SETUP_CARD_PNG_OUT, "")

@(test)
test_setup_card_screenshots_png :: proc(t: ^testing.T) {
	when SETUP_CARD_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	old_home := test_home_save()
	tmp_home, derr := os.make_directory_temp("", "diri-setup-shots-*", context.temp_allocator)
	if derr != nil {
		test_home_restore(old_home)
		return
	}
	os.set_env("HOME", tmp_home)
	prev_data_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp_home)

	saved_tier := g_app.size_tier
	saved_active := g_app.active_agent
	defer {
		g_app.size_tier = saved_tier
		g_app.active_agent = saved_active
		field_clear(&g_app.composer_field)
		setup_card_frame_begin()
		g_test_data_dir = prev_data_dir
		test_home_restore(old_home)
		os.remove_all(tmp_home)
	}

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory(SETUP_CARD_PNG_OUT)
	g_marks_still = true
	g_app.size_tier = .Default
	g_app.active_agent = -1
	field_clear(&g_app.composer_field)
	g_composer_footer = {}

	render_chat_shot :: proc(t: ^testing.T, w, h: f32, dark: bool, live: ^Store_Thread, hover_card: string, hover_act: Setup_Card_Hit_Act, path: string) {
		spec := model_spec_by_id("claude-opus-5-5")
		sm := size_metrics(.Default)
		col_x := f32(44.0)
		col_w := w - col_x * 2.0
		ch := composer_desired_height(&g_app.composer_field, col_w, false)
		comp_r := Rect{col_x, h - 22.0 - ch, col_w, ch}
		vp := Rect{0, 0, w, comp_r.y - 12.0}

		draw_pass :: proc(w, h: f32, dark: bool, live: ^Store_Thread, spec: Model_Spec, sm: Size_Metrics, col_x, col_w: f32, comp_r, vp: Rect, mx, my: f32) -> (dl: Draw_List, bg: Color) {
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl = Draw_List{quads = quads, cap = qcap}
			th := theme_build(.Neutral, dark, false)
			bg = th.surfaces[1]
			bg[3] = 1
			draw_rect(&dl, Rect{0, 0, w, h}, bg, 0)
			setup_card_frame_begin()

			cy := f32(28.0)
			for &m, mi in live.messages {
				if m.from_user {
					max_bw := user_bubble_max_w(col_w)
					_, bh, lh, used_w := chat_user_block_h(&m, col_w, sm.body_pt)
					bw, text_dx := user_bubble_fit(used_w, 14.0, USER_BUBBLE_R, max_bw)
					br := Rect{col_x + col_w - bw, cy, bw, bh}
					draw_surface(&dl, br, 2, USER_BUBBLE_R, &th, 0)
					u_wrap := max(60.0, max_bw - 28.0)
					u_fold := user_fold(m.text, u_wrap, sm.body_pt, lh, false, m.fold)
					user_bubble_draw_content(&dl, br, m.text, m.text, nil, 0, br.x + text_dx, br.y + 9.0, u_wrap, sm.body_pt, lh, u_fold, &th, nil, nil, -1, -1e6, -1e6)
					cy += bh + USER_TURN_GAP
				} else {
					if mi == 0 || live.messages[mi - 1].from_user {
						cy = draw_reply_head(&dl, .Named, cy, col_x, col_w, spec.label, .EN, &th)
					}
					if len(m.text) > 0 {
						cy += words_layout_or_draw_metal(&dl, m.text, false, col_x, cy, col_w, sm, &th, false, "Copy", "Copied", -1e6, -1e6, true) + 8.0
					}
					cy += setup_cards_draw_after_msg(&dl, live, mi, col_x, cy, col_w, vp, &th, mx, my, false)
					cy += 10.0
				}
			}
			cy += setup_cards_draw_trailing(&dl, live, col_x, cy, col_w, vp, &th, mx, my, false)

			// Composer at bottom for realistic chat framing.
			ime: [4]f32
			_, _, mode_r, _ := draw_ff_input_message(
				&dl, comp_r, &g_app.composer_field, "Ask anything", spec.label, spec.logo_id,
				false, false, false, 1.0, &th, .Default, -1e6, -1e6, false, &ime,
				nil, nil, &g_app.voice, &g_app.composer_voice_hit, .Queue, 0, &g_app.composer_followup_hit, false,
			)
			composer_footer_draw(&dl, &g_app, mode_r, comp_r, live, false, spec.provider, &th, -1e6, -1e6, false)
			return dl, bg
		}

		mx, my := f32(-1e6), f32(-1e6)
		if len(hover_card) > 0 {
			_, _ = draw_pass(w, h, dark, live, spec, sm, col_x, col_w, comp_r, vp, mx, my)
			if hr, ok := setup_card_hit_find(hover_card, hover_act); ok {
				mx = hr.x + hr.w * 0.5
				my = hr.y + hr.h * 0.5
			}
		}
		dl, bg := draw_pass(w, h, dark, live, spec, sm, col_x, col_w, comp_r, vp, mx, my)
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}

	// 1. 01-setup-card-install-dark.png: Linear "Install and connect" card in dark theme.
	{
		live := Store_Thread{id = "t-shot-1", model_id = "claude-opus-5-5"}
		live.messages = make([dynamic]Store_Message, 0, 2, context.temp_allocator)
		live.setup_cards = make([dynamic]Setup_Card, 0, 1, context.temp_allocator)
		append(&live.messages,
			Store_Message{from_user = true, text = "Triage our open P1 bugs in Linear and group them by owner."},
			Store_Message{text = "Linear isn't connected yet. Install it below and I'll pick this right back up once sign-in finishes."},
		)
		append(&live.setup_cards, Setup_Card{
			id             = "sc-lin",
			integration_id = "linear",
			name           = "Linear",
			kind           = "mcp",
			needs          = .Install,
			oauth          = true,
			reason         = "Read open P1 issues and assignees from your workspace.",
			state          = .Pending,
			after_msg      = 1,
		})
		render_chat_shot(t, 760, 420, true, &live, "", .None, fmt.tprintf("%s/01-setup-card-install-dark.png", SETUP_CARD_PNG_OUT))
	}

	// 2. 02-setup-card-connect-dark.png: Slack "Connect" card + Sentry "Connecting…" state in dark theme.
	{
		live := Store_Thread{id = "t-shot-2", model_id = "claude-opus-5-5"}
		live.messages = make([dynamic]Store_Message, 0, 2, context.temp_allocator)
		live.setup_cards = make([dynamic]Setup_Card, 0, 2, context.temp_allocator)
		append(&live.messages,
			Store_Message{from_user = true, text = "Cross-check the latest checkout errors in Sentry with what the team posted in #incidents."},
			Store_Message{text = "Both Sentry and Slack need sign-in before I can pull those threads and stack traces. I'll continue as soon as they finish connecting."},
		)
		append(&live.setup_cards,
			Setup_Card{
				id             = "sc-slk",
				integration_id = "slack",
				name           = "Slack",
				kind           = "mcp",
				needs          = .Connect,
				oauth          = true,
				reason         = "Read recent messages from #incidents.",
				state          = .Pending,
				after_msg      = 1,
			},
			Setup_Card{
				id             = "sc-sen",
				integration_id = "sentry",
				name           = "Sentry",
				kind           = "mcp",
				needs          = .Connect,
				oauth          = true,
				reason         = "Inspect checkout 500 stack traces from the last 24 hours.",
				state          = .Connecting,
				after_msg      = 1,
			},
		)
		render_chat_shot(t, 760, 470, true, &live, "", .None, fmt.tprintf("%s/02-setup-card-connect-dark.png", SETUP_CARD_PNG_OUT))
	}

	// 3. 03-setup-card-connected-dark.png: Resolved "Connected · Linear" + agent auto-resumed turn in dark theme.
	{
		live := Store_Thread{id = "t-shot-3", model_id = "claude-opus-5-5"}
		live.messages = make([dynamic]Store_Message, 0, 3, context.temp_allocator)
		live.setup_cards = make([dynamic]Setup_Card, 0, 1, context.temp_allocator)
		append(&live.messages,
			Store_Message{from_user = true, text = "Triage our open P1 bugs in Linear and group them by owner."},
			Store_Message{text = "Linear isn't connected yet. Install it below and I'll pick this right back up once sign-in finishes."},
			Store_Message{text = "Found 3 open P1 issues in Linear:\n\n- **ENG-412** (Maya) — OAuth token refresh drops concurrent requests\n- **ENG-418** (Alex) — Webhook signature check fails on chunked bodies\n- **ENG-421** (Unassigned) — Memory spike during large session replay"},
		)
		append(&live.setup_cards, Setup_Card{
			id             = "sc-lin-done",
			integration_id = "linear",
			name           = "Linear",
			kind           = "mcp",
			needs          = .Install,
			oauth          = true,
			reason         = "Read open P1 issues and assignees from your workspace.",
			state          = .Connected,
			after_msg      = 1,
			resumed        = true,
		})
		render_chat_shot(t, 760, 510, true, &live, "", .None, fmt.tprintf("%s/03-setup-card-connected-dark.png", SETUP_CARD_PNG_OUT))
	}

	// 4. 04-setup-card-light.png: Light theme showing Install and connect, Turn on, and quiet Connected confirmation.
	{
		live := Store_Thread{id = "t-shot-4", model_id = "claude-opus-5-5"}
		live.messages = make([dynamic]Store_Message, 0, 2, context.temp_allocator)
		live.setup_cards = make([dynamic]Setup_Card, 0, 3, context.temp_allocator)
		append(&live.messages,
			Store_Message{from_user = true, text = "Pull our release checklist from Notion and link any open Linear blockers."},
			Store_Message{text = "I have Slack ready, but I still need Linear and Notion before I can assemble the release summary."},
		)
		append(&live.setup_cards,
			Setup_Card{
				id             = "sc-slk-l",
				integration_id = "slack",
				name           = "Slack",
				kind           = "mcp",
				needs          = .Connect,
				oauth          = true,
				reason         = "Read release notes from #shipping.",
				state          = .Connected,
				after_msg      = 1,
			},
			Setup_Card{
				id             = "sc-lin-l",
				integration_id = "linear",
				name           = "Linear",
				kind           = "mcp",
				needs          = .Install,
				oauth          = true,
				reason         = "Check open release blockers for v2.4.",
				state          = .Pending,
				after_msg      = 1,
			},
			Setup_Card{
				id             = "sc-not-l",
				integration_id = "notion",
				name           = "Notion",
				kind           = "mcp",
				needs          = .Enable,
				oauth          = true,
				reason         = "Read the v2.4 launch checklist page.",
				state          = .Pending,
				after_msg      = 1,
			},
		)
		render_chat_shot(t, 760, 500, false, &live, "", .None, fmt.tprintf("%s/04-setup-card-light.png", SETUP_CARD_PNG_OUT))
	}
}
