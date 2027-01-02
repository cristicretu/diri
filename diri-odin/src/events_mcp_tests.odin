package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The event-route MCP tools against a scratch daemon (in-process, no sockets, no ~/.diri-odin):
// each tool's round trip through tools/call, structured errors, routes reaching Settings › Events,
// and no token ever in a reply.

@(private = "file")
EVR_SECRETS :: [?]string{"xoxb-BOT-SECRET-111", "xapp-APP-SECRET-222", "whsec-GH-SECRET-333", "ghp_REPLY-SECRET-444"}

@(private = "file")
evr_scratch :: proc(name: string) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-evr-test-%s-%d", strings.trim_right(base, "/"), name, time.now()._nsec)
	os.make_directory_all(fmt.tprintf("%s/anara/.git", dir))
	os.make_directory_all(fmt.tprintf("%s/notes", dir))
	return dir
}

@(private = "file")
evr_test_daemon :: proc(dir: string) -> ^Daemon {
	d := new(Daemon)
	d.listen_fd = -1
	store_state_init(&d.state)
	events_engine_init(&d.events) // no config path: nothing is written anywhere
	d.events.disable_spawn_in_tests = true
	d.events.now_ms_override = diri_now_unix() * 1000
	append(&d.state.groups, Store_Group{name = strings.clone("anara"), path = fmt.aprintf("%s/anara", dir)})
	append(&d.state.groups, Store_Group{name = strings.clone("diri"), path = fmt.aprintf("%s/diri", dir)})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-caller"), cwd = fmt.aprintf("%s/diri", dir), model_id = strings.clone("gpt-5.5-codex"), group_idx = 1})
	sec := EVR_SECRETS
	append(&d.events.config.sources, Event_Source{id = strings.clone("src-slack"), name = strings.clone("slack"), kind = .Slack, enabled = true, bot_token = strings.clone(sec[0]), app_token = strings.clone(sec[1])})
	append(&d.events.config.sources, Event_Source{id = strings.clone("src-gh"), name = strings.clone("github"), kind = .GitHub, enabled = true, secret = strings.clone(sec[2]), api_token = strings.clone(sec[3])})
	return d
}

@(private = "file")
evr_test_daemon_free :: proc(d: ^Daemon) {
	events_engine_destroy(&d.events)
	for &j in d.jobs do daemon_job_destroy(&j)
	delete(d.jobs)
	delete(d.reap_pids); delete(d.reap_hard)
	store_state_destroy(&d.state)
	delete(d.clients)
	free(d)
}

// One tools/call; returns the tool's text and isError.
@(private = "file")
evr_call :: proc(t: ^testing.T, srv: ^Mcp_Server, tool, args: string) -> (text: string, is_err: bool) {
	req := fmt.tprintf(`{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"%s","arguments":%s}}}}`, tool, args)
	reply, has := mcp_handle_jsonrpc_line(srv, req, context.temp_allocator)
	testing.expectf(t, has, "%s replies", tool)
	for s in EVR_SECRETS do testing.expectf(t, !strings.contains(reply, s), "%s never returns a token", tool)
	testing.expectf(t, !strings.contains(reply, "••"), "%s doesn't even return masked tokens", tool)
	v, err := json.parse_string(reply, allocator = context.temp_allocator)
	if err != .None do return reply, true
	res := v.(json.Object)["result"].(json.Object)
	content := res["content"].(json.Array)
	text = json_obj_str(content[0].(json.Object), "text", "")
	is_err = json_obj_bool(res, "isError", false)
	return
}

@(private = "file")
evr_obj :: proc(text: string) -> json.Object {
	v, err := json.parse_string(text, allocator = context.temp_allocator)
	if err != .None do return nil
	o, _ := v.(json.Object)
	return o
}

@(test)
test_events_mcp_round_trips :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := evr_scratch("rt")
	defer os.remove_all(dir)
	d := evr_test_daemon(dir)
	defer evr_test_daemon_free(d)
	srv := Mcp_Server{caller_session_id = "t-caller", direct_daemon = d}

	// Listed, and the agent is told when to reach for them.
	list, _ := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, context.temp_allocator)
	for name in ([]string{
		"diri_list_event_sources",
		"diri_list_routes",
		"diri_create_route",
		"diri_update_route",
		"diri_delete_route",
		"diri_list_route_runs",
		"diri_connect_source",
		"diri_test_event_source",
		"diri_delete_event_source",
	}) {
		testing.expectf(t, strings.contains(list, fmt.tprintf(`"name":"%s"`, name)), "tools/list has %s", name)
	}
	init := mcp_build_initialize_result_json("", context.temp_allocator)
	testing.expect(t, strings.contains(init, "diri_create_route"), "instructions point at diri_create_route")
	testing.expect(t, strings.contains(init, "diri_connect_source"), "instructions point at diri_connect_source")
	testing.expect(t, strings.contains(init, "diri://events-setup"), "instructions point at diri://events-setup")

	// list_event_sources: kinds, webhook URLs and status, no tokens.
	src_txt, src_err := evr_call(t, &srv, "diri_list_event_sources", `{}`)
	testing.expectf(t, !src_err, "list sources: %s", src_txt)
	so := evr_obj(src_txt)
	testing.expect_value(t, json_obj_int(so, "webhook_port", 0), EVENTS_DEFAULT_WEBHOOK_PORT)
	testing.expect_value(t, json_obj_str(so, "setup_guide", ""), "diri://events-setup")
	arr := so["sources"].(json.Array)
	testing.expect_value(t, len(arr), 2)
	testing.expect_value(t, json_obj_str(arr[0].(json.Object), "kind", ""), "slack")
	testing.expect_value(t, json_obj_str(arr[0].(json.Object), "mode", ""), "socket_mode")
	testing.expect(t, len(json_obj_str(arr[0].(json.Object), "status", "")) > 0, "status code")
	testing.expect_value(t, json_obj_str(arr[1].(json.Object), "webhook_url", ""), "http://127.0.0.1:7463/hook/github")
	testing.expect(t, !strings.contains(src_txt, "token"), "no token fields at all")

	// create_route: the user's sentence, as an agent would pass it.
	c_txt, c_err := evr_call(t, &srv, "create_route", `{"source":"slack","event":"app_mention","project":"anara","agent":"claude","prompt":"Answer {{sender}} from the anara repo: {{text}}","filter":[{"field":"channel","op":"eq","value":"C0ENG"}]}`)
	testing.expectf(t, !c_err, "create: %s", c_txt)
	testing.expect_value(t, len(d.events.config.routes), 1)
	r := &d.events.config.routes[0]
	testing.expect_value(t, r.source_name, "slack")
	testing.expect_value(t, r.event_glob, "app_mention")
	testing.expect_value(t, r.group_idx, 0)
	testing.expect_value(t, model_spec_by_id(r.model_id).provider, Agent_Provider.Claude)
	testing.expect_value(t, len(r.when_conds), 1)
	testing.expect_value(t, r.when_conds[0].path, "channel")
	testing.expect_value(t, r.approval_policy, Event_Approval_Policy.Review_Before_Send)
	co := evr_obj(c_txt)
	rid := strings.clone(json_obj_str(co["route"].(json.Object), "route_id", ""), context.temp_allocator)
	summary := json_obj_str(co["route"].(json.Object), "summary", "")
	testing.expectf(t, strings.has_prefix(summary, "When someone @mentions the app in Slack → ") && strings.has_suffix(summary, " in anara"), "summary in words: %s", summary)
	testing.expect_value(t, json_obj_str(co["route"].(json.Object), "name", ""), "Someone @mentions the app in Slack")

	// Defaults come from the calling session.
	d_txt, d_err := evr_call(t, &srv, "diri_create_route", `{"source":"github","event":"pull_request.opened","name":"Review PRs","sessions":"one_session"}`)
	testing.expectf(t, !d_err, "create with defaults: %s", d_txt)
	r2 := &d.events.config.routes[1]
	testing.expect_value(t, r2.group_idx, 1)
	testing.expect_value(t, r2.model_id, "gpt-5.5-codex")
	testing.expect_value(t, r2.routing_mode, Event_Routing_Mode.Shared_Thread)

	// list_routes.
	l_txt, l_err := evr_call(t, &srv, "diri_list_routes", `{}`)
	testing.expect(t, !l_err, "list routes")
	testing.expect_value(t, len(evr_obj(l_txt)["routes"].(json.Array)), 2)
	testing.expect(t, strings.contains(l_txt, "Review PRs"), "listed by name")

	// update_route: off, a new prompt, the filter removed; the rest stays.
	u_txt, u_err := evr_call(t, &srv, "update_route", fmt.tprintf(`{{"route_id":"%s","on":false,"prompt":"Reply in the thread","filter":[]}}`, rid))
	testing.expectf(t, !u_err, "update: %s", u_txt)
	r = &d.events.config.routes[0]
	testing.expect(t, !r.enabled, "turned off")
	testing.expect_value(t, r.prompt_tpl, "Reply in the thread")
	testing.expect_value(t, len(r.when_conds), 0)
	testing.expect_value(t, r.event_glob, "app_mention")
	testing.expect_value(t, r.group_idx, 0)
	_, on_err := evr_call(t, &srv, "update_route", fmt.tprintf(`{{"route_id":"%s","on":true}}`, rid))
	testing.expect(t, !on_err && d.events.config.routes[0].enabled, "back on")

	// An event arrives; list_route_runs reports it with the session it started.
	disp, _ := events_emit_synthetic_test(d, "slack", "slack")
	testing.expect_value(t, disp, 1)
	runs_txt, runs_err := evr_call(t, &srv, "diri_list_route_runs", fmt.tprintf(`{{"route_id":"%s"}}`, rid))
	testing.expectf(t, !runs_err, "runs: %s", runs_txt)
	runs := evr_obj(runs_txt)["runs"].(json.Array)
	testing.expect_value(t, len(runs), 1)
	run := runs[0].(json.Object)
	testing.expect_value(t, json_obj_str(run, "outcome", ""), "started")
	sid := json_obj_str(run, "session_id", "")
	testing.expect(t, store_find_thread(&d.state, sid) >= 0, "session_id is the session it opened")
	testing.expect(t, !strings.contains(runs_txt, "raw_payload"), "no raw payloads")
	// All routes: the GitHub route has none.
	all_txt, _ := evr_call(t, &srv, "list_route_runs", `{}`)
	testing.expect_value(t, len(evr_obj(all_txt)["runs"].(json.Array)), 1)

	// connect_source: folders, git, and external providers all work via MCP.
	f_txt, f_err := evr_call(t, &srv, "diri_connect_source", fmt.tprintf(`{{"kind":"folder","path":"%s/notes","pattern":"*.md"}}`, dir))
	testing.expectf(t, !f_err, "connect folder: %s", f_txt)
	testing.expect_value(t, len(d.events.config.sources), 3)
	testing.expect_value(t, d.events.config.sources[2].glob, "*.md")
	g_txt, g_err := evr_call(t, &srv, "connect_source", fmt.tprintf(`{{"kind":"git","path":"%s/anara"}}`, dir))
	testing.expectf(t, !g_err, "connect git: %s", g_txt)
	s_txt, s_err := evr_call(t, &srv, "connect_source", `{"kind":"slack"}`)
	testing.expectf(t, !s_err, "slack can be reserved for self-setup: %s", s_txt)
	so2 := evr_obj(s_txt)
	testing.expect_value(t, json_obj_str(so2, "source", ""), "slack-2")
	testing.expect_value(t, json_obj_str(so2, "status", ""), "needs_setup")
	testing.expect_value(t, json_obj_str(so2, "webhook_url", ""), "http://127.0.0.1:7463/hook/slack-2")
	testing.expect_value(t, json_obj_str(so2, "setup_guide", ""), "diri://events-setup")

	// delete_route.
	_, del_err := evr_call(t, &srv, "diri_delete_route", fmt.tprintf(`{{"route_id":"%s"}}`, rid))
	testing.expect(t, !del_err, "deleted")
	testing.expect_value(t, len(d.events.config.routes), 1)

	// The older names still answer, through the new no-token list.
	old_txt, _ := evr_call(t, &srv, "diri_events_list_sources", `{}`)
	testing.expect(t, strings.contains(old_txt, `"sources"`), "old name answers")
}

@(test)
test_events_mcp_structured_errors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := evr_scratch("err")
	defer os.remove_all(dir)
	d := evr_test_daemon(dir)
	defer evr_test_daemon_free(d)
	srv := Mcp_Server{caller_session_id = "t-caller", direct_daemon = d}

	Case :: struct {tool, args, code, field: string}
	cases := [?]Case{
		{"diri_create_route", `{"event":"app_mention"}`, "missing_argument", "source"},
		{"diri_create_route", `{"source":"slack"}`, "missing_argument", "event"},
		{"diri_create_route", `{"source":"jira","event":"x"}`, "source_not_found", "source"},
		{"diri_create_route", `{"source":"linear","event":"issue.*"}`, "source_not_connected", "source"},
		{"diri_create_route", `{"source":"slack","event":"app mention"}`, "invalid_event", "event"},
		{"diri_create_route", `{"source":"slack","event":"app_mention","filter":[{"field":"text","op":"like","value":"x"}]}`, "invalid_filter", "filter"},
		{"diri_create_route", `{"source":"slack","event":"app_mention","filter":"text has x"}`, "invalid_filter", "filter"},
		{"diri_create_route", `{"source":"slack","event":"app_mention","filter":[{"field":"text","op":"eq"}]}`, "invalid_filter", "filter"},
		{"diri_create_route", `{"source":"slack","event":"app_mention","project":"nowhere"}`, "project_not_found", "project"},
		{"diri_create_route", `{"source":"slack","event":"app_mention","agent":"hal-9000"}`, "unknown_agent", "agent"},
		{"diri_create_route", `{"source":"slack","event":"app_mention","sessions":"sometimes"}`, "invalid_argument", "sessions"},
		{"diri_create_route", `{"source":"slack","event":"app_mention","on":"yes"}`, "invalid_argument", "on"},
		{"diri_create_route", `{"source":"slack","event":"app_mention","route_id":"rt-1"}`, "invalid_argument", "route_id"},
		{"diri_update_route", `{"on":false}`, "missing_argument", "route_id"},
		{"diri_update_route", `{"route_id":"rt-missing","on":false}`, "route_not_found", "route_id"},
		{"diri_delete_route", `{}`, "missing_argument", "route_id"},
		{"diri_delete_route", `{"route_id":"rt-missing"}`, "route_not_found", "route_id"},
		{"diri_list_route_runs", `{"route_id":"rt-missing"}`, "route_not_found", "route_id"},
		{"diri_connect_source", `{"kind":"ftp"}`, "invalid_argument", "kind"},
		{"diri_connect_source", `{"kind":"folder","path":"/definitely/not/here"}`, "path_not_found", "path"},
		{"diri_connect_source", `{"kind":"folder"}`, "missing_argument", "path"},
		{"diri_connect_source", `{"kind":"command"}`, "missing_argument", "command"},
		{"diri_connect_source", `{"kind":"slack","app_token":"xoxb-wrong"}`, "invalid_argument", "app_token"},
		{"diri_connect_source", `{"kind":"slack","bot_token":"xapp-wrong"}`, "invalid_argument", "bot_token"},
		{"diri_connect_source", `{"kind":"slack","name":"slack"}`, "name_taken", "name"},
		{"diri_connect_source", `{"kind":"webhook","name":"bad/name"}`, "invalid_argument", "name"},
		{"diri_connect_source", `{"kind":"slack","password":"nope"}`, "invalid_argument", "password"},
		{"diri_connect_source", `{"source":"slack","rotate_secret":true}`, "invalid_argument", "rotate_secret"},
		{"diri_update_event_source", `{}`, "missing_argument", "source"},
		{"diri_delete_event_source", `{"source":"missing"}`, "source_not_found", "source"},
		{"diri_test_event_source", `{"source":"missing"}`, "source_not_found", "source"},
	}
	for c in cases {
		text, is_err := evr_call(t, &srv, c.tool, c.args)
		testing.expectf(t, is_err, "%s %s is an error", c.tool, c.args)
		o := evr_obj(text)
		testing.expectf(t, o != nil, "%s error is JSON: %s", c.tool, text)
		testing.expectf(t, json_obj_str(o, "code", "") == c.code, "%s %s: code %s, got %s", c.tool, c.args, c.code, text)
		testing.expectf(t, json_obj_str(o, "field", "") == c.field, "%s %s: field %s, got %s", c.tool, c.args, c.field, text)
		testing.expectf(t, len(json_obj_str(o, "message", "")) > 0, "%s has a message", c.tool)
	}
	testing.expect_value(t, len(d.events.config.routes), 0)

	// Two Linear sources: the kind alone is ambiguous.
	append(&d.events.config.sources, Event_Source{id = strings.clone("src-l1"), name = strings.clone("lin-a"), kind = .Linear, enabled = true})
	append(&d.events.config.sources, Event_Source{id = strings.clone("src-l2"), name = strings.clone("lin-b"), kind = .Linear, enabled = true})
	amb, _ := evr_call(t, &srv, "diri_create_route", `{"source":"linear","event":"issue.*"}`)
	testing.expect_value(t, json_obj_str(evr_obj(amb), "code", ""), "ambiguous_source")

	// Route tools still refuse tokens unread and never echo them.
	rt_txt, rt_err := evr_call(t, &srv, "diri_create_route", `{"source":"slack","event":"app_mention","bot_token":"xoxb-BOT-SECRET-111","app_token":"xapp-APP-SECRET-222"}`)
	testing.expect(t, rt_err, "route token refused")
	testing.expectf(t, json_obj_str(evr_obj(rt_txt), "code", "") == "tokens_not_accepted", "diri_create_route: %s", rt_txt)
	testing.expect_value(t, len(d.events.config.routes), 0)
}

@(test)
test_events_mcp_self_setup_slack_and_webhooks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := evr_scratch("self")
	defer os.remove_all(dir)
	d := new(Daemon)
	defer evr_test_daemon_free(d)
	d.listen_fd = -1
	store_state_init(&d.state)
	events_engine_init(&d.events)
	d.events.disable_spawn_in_tests = true
	d.events.now_ms_override = diri_now_unix() * 1000
	append(&d.state.groups, Store_Group{name = strings.clone("anara"), path = fmt.aprintf("%s/anara", dir)})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-owner"), cwd = fmt.aprintf("%s/anara", dir), model_id = strings.clone("claude-opus-5-5"), group_idx = 0})
	srv := Mcp_Server{caller_session_id = "t-owner", direct_daemon = d}

	// 1. MCP resource diri://events-setup exposes the Slack manifest & tunnel guide.
	res_list, has_rl := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":1,"method":"resources/list"}`, context.temp_allocator)
	testing.expect(t, has_rl && strings.contains(res_list, "diri://events-setup"), "resources/list has diri://events-setup")
	res_read, has_rr := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":2,"method":"resources/read","params":{"uri":"diri://events-setup"}}`, context.temp_allocator)
	testing.expect(t, has_rr && strings.contains(res_read, "socket_mode_enabled") && strings.contains(res_read, "tailscale funnel"), "events-setup guide has manifest and tunnel docs")

	// 2. Slack Socket Mode 1-step connect: tokens stored, never echoed, never listed.
	sl_txt, sl_err := evr_call(t, &srv, "diri_connect_source", `{"kind":"slack","app_token":"xapp-APP-SECRET-222","bot_token":"xoxb-BOT-SECRET-111"}`)
	testing.expectf(t, !sl_err, "connect slack socket mode: %s", sl_txt)
	sl_o := evr_obj(sl_txt)
	testing.expect_value(t, json_obj_str(sl_o, "source", ""), "slack")
	testing.expect_value(t, json_obj_str(sl_o, "mode", ""), "socket_mode")
	testing.expect_value(t, json_obj_str(sl_o, "status", ""), "unused")
	testing.expect_value(t, d.events.config.sources[0].app_token, "xapp-APP-SECRET-222")
	testing.expect_value(t, d.events.config.sources[0].bot_token, "xoxb-BOT-SECRET-111")

	// 3. Slack Events API 2-step webhook connect + signed url_verification challenge.
	sw_txt, sw_err := evr_call(t, &srv, "diri_connect_source", `{"kind":"slack","name":"slack-hook"}`)
	testing.expectf(t, !sw_err, "reserve slack webhook: %s", sw_txt)
	testing.expect_value(t, json_obj_str(evr_obj(sw_txt), "status", ""), "needs_setup")
	testing.expect_value(t, json_obj_str(evr_obj(sw_txt), "webhook_url", ""), "http://127.0.0.1:7463/hook/slack-hook")

	sw_up, sw_uerr := evr_call(t, &srv, "diri_connect_source", `{"source":"slack-hook","secret":"whsec-GH-SECRET-333","bot_token":"xoxb-BOT-SECRET-111"}`)
	testing.expectf(t, !sw_uerr, "save slack signing secret: %s", sw_up)
	testing.expect_value(t, json_obj_str(evr_obj(sw_up), "mode", ""), "webhook")
	testing.expect_value(t, json_obj_str(evr_obj(sw_up), "status", ""), "unused")
	testing.expect(t, event_source_uses_webhook_url(&d.events.config.sources[1]), "slack webhook mode uses webhook URL")

	// Verify signed Slack Events API url_verification works even before a route is created.
	ch_body := `{"type":"url_verification","challenge":"chal-signed-999"}`
	ts := "1712345678"
	sig := events_hmac_sha256_hex("whsec-GH-SECRET-333", fmt.tprintf("v0:%s:%s", ts, ch_body), context.temp_allocator)
	hdrs := fmt.tprintf("x-slack-request-timestamp: %s\nx-slack-signature: v0=%s\n", ts, sig)
	resp: Webhook_Response
	events_handle_http_webhook(d, "/hook/slack-hook", hdrs, ch_body, &resp)
	testing.expect_value(t, resp.status_code, i32(200))
	testing.expect(t, strings.contains(string(resp.body[:resp.body_len]), "chal-signed-999"), "signed Slack challenge succeeds")

	// 4. GitHub auto-generated secret returned once, never in list_event_sources, rotatable.
	gh_txt, gh_err := evr_call(t, &srv, "diri_connect_source", `{"kind":"github"}`)
	testing.expectf(t, !gh_err, "connect github: %s", gh_txt)
	gh_o := evr_obj(gh_txt)
	gen1 := strings.clone(json_obj_str(gh_o, "generated_secret", ""), context.temp_allocator)
	testing.expect_value(t, len(gen1), 32)
	testing.expect_value(t, json_obj_str(gh_o, "webhook_url", ""), "http://127.0.0.1:7463/hook/github")
	ls_txt, _ := evr_call(t, &srv, "diri_list_event_sources", `{}`)
	testing.expect(t, !strings.contains(ls_txt, gen1), "list_event_sources never leaks generated secret")

	rot_txt, rot_err := evr_call(t, &srv, "diri_connect_source", `{"source":"github","rotate_secret":true}`)
	testing.expectf(t, !rot_err, "rotate github secret: %s", rot_txt)
	gen2 := strings.clone(json_obj_str(evr_obj(rot_txt), "generated_secret", ""), context.temp_allocator)
	testing.expect(t, len(gen2) == 32 && gen2 != gen1, "rotated secret is fresh")

	// 5. Linear 2-step setup (provider issues secret).
	lin1, lin1_err := evr_call(t, &srv, "diri_connect_source", `{"kind":"linear"}`)
	testing.expectf(t, !lin1_err, "connect linear step 1: %s", lin1)
	testing.expect_value(t, json_obj_str(evr_obj(lin1), "status", ""), "needs_setup")
	testing.expect_value(t, json_obj_str(evr_obj(lin1), "webhook_url", ""), "http://127.0.0.1:7463/hook/linear")
	lin2, lin2_err := evr_call(t, &srv, "diri_connect_source", `{"source":"linear","secret":"whsec-GH-SECRET-333","api_token":"ghp_REPLY-SECRET-444"}`)
	testing.expectf(t, !lin2_err, "connect linear step 2: %s", lin2)
	testing.expect_value(t, json_obj_str(evr_obj(lin2), "status", ""), "unused")

	// 6. Generic open webhook & Command source.
	wh_txt, wh_err := evr_call(t, &srv, "diri_connect_source", `{"kind":"webhook","name":"local-hook","open":true}`)
	testing.expectf(t, !wh_err, "connect open webhook: %s", wh_txt)
	testing.expect(t, json_obj_str(evr_obj(wh_txt), "generated_secret", "") == "", "open webhook has no generated_secret")
	cmd_txt, cmd_err := evr_call(t, &srv, "diri_connect_source", `{"kind":"command","name":"health","command":"echo ok","interval_secs":30}`)
	testing.expectf(t, !cmd_err, "connect command: %s", cmd_txt)

	// 7. Create a route, test the source synthetically, then delete the source.
	_, r_err := evr_call(t, &srv, "diri_create_route", `{"source":"github","event":"pull_request.opened","project":"anara"}`)
	testing.expect(t, !r_err, "create github route")
	t_txt, t_err := evr_call(t, &srv, "diri_test_event_source", `{"source":"github"}`)
	testing.expectf(t, !t_err, "test github source: %s", t_txt)
	testing.expect_value(t, json_obj_int(evr_obj(t_txt), "dispatched", 0), 1)
	del_txt, del_err := evr_call(t, &srv, "diri_delete_event_source", `{"source":"github"}`)
	testing.expectf(t, !del_err, "delete github source: %s", del_txt)
	testing.expect_value(t, json_obj_int(evr_obj(del_txt), "remaining_routes", 0), 1)

	// 8. Tainted session cannot connect, update, delete, or test sources.
	owner_idx := store_find_thread(&d.state, "t-owner")
	testing.expect(t, owner_idx >= 0, "owner thread exists")
	d.state.threads[owner_idx].tainted = true
	for tc in ([?]struct {tool, args: string}{
		{"diri_connect_source", `{"kind":"webhook","open":true}`},
		{"diri_connect_source", `{"source":"linear","on":false}`},
		{"diri_delete_event_source", `{"source":"linear"}`},
		{"diri_test_event_source", `{"source":"linear"}`},
	}) {
		txt, is_err := evr_call(t, &srv, tc.tool, tc.args)
		testing.expectf(t, is_err, "tainted %s refused", tc.tool)
		testing.expectf(t, json_obj_str(evr_obj(txt), "code", "") == "tainted_session", "tainted %s code: %s", tc.tool, txt)
	}
}

// A route made through MCP shows on Settings › Events: the GUI's snapshot of the daemon carries it,
// the page draws it as a row in words, and its runs list the session it opened.
@(test)
test_events_mcp_route_reaches_page :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := evr_scratch("page")
	defer os.remove_all(dir)
	d := evr_test_daemon(dir)
	defer evr_test_daemon_free(d)
	srv := Mcp_Server{caller_session_id = "t-caller", direct_daemon = d}
	_, err := evr_call(t, &srv, "diri_create_route", `{"source":"slack","event":"app_mention","project":"anara","agent":"claude","name":"Slack mentions"}`)
	testing.expect(t, !err, "created")
	_, _ = events_emit_synthetic_test(d, "slack", "slack")

	// The wire the app reads.
	sb := strings.builder_make(context.temp_allocator)
	events_build_state_payload_json(&d.events, &sb)
	for s in EVR_SECRETS do testing.expect(t, !strings.contains(strings.to_string(sb), s), "GUI snapshot never carries tokens")
	v, perr := json.parse_string(strings.to_string(sb), allocator = context.temp_allocator)
	testing.expect_value(t, perr, json.Error.None)
	snap: Events_Client_Snapshot
	defer events_client_snapshot_destroy(&snap)
	testing.expect(t, events_client_snapshot_parse_obj(v.(json.Object), &snap), "snapshot parses")
	testing.expect_value(t, len(snap.routes), 1)
	r := &snap.routes[0]
	sentence := events_route_sentence(r, snap.sources[:], d.state.groups[:], "")
	testing.expectf(t, strings.has_prefix(sentence, "When someone @mentions the app in Slack → Claude") && strings.has_suffix(sentence, " in anara"), "row sentence: %s", sentence)
	n := 0
	for &e in snap.log do if events_log_is_route(&e, r) && len(e.thread_id) > 0 do n += 1
	testing.expect_value(t, n, 1)
	last, tone := events_route_last_words(&snap, r, diri_now_unix())
	testing.expectf(t, strings.has_prefix(last, "Started an agent today"), "last words: %s", last)
	testing.expect_value(t, tone, Events_Status_Tone.Quiet)
}

// Words for routes and sources, including a route whose source is gone (the owner's case).
@(test)
test_events_words :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	no_src: []Event_Source
	testing.expect_value(t, events_trigger_words(no_src, "slack", "app_mention"), "someone @mentions the app in Slack")
	testing.expect_value(t, events_trigger_words(no_src, "github", "pull_request.opened"), "a pull request is opened on GitHub")
	testing.expect_value(t, events_trigger_words(no_src, "vercel", "deployment.error"), "a Vercel deployment fails")
	testing.expect_value(t, events_trigger_words(no_src, "*", "*"), "anything arrives from any source")
	testing.expect_value(t, events_trigger_words(no_src, "hooky", "ping"), "“hooky” sends “ping”")
	srcs := []Event_Source{{name = "notes", kind = .Folder, path = "/Users/x/notes", glob = "*.md"}}
	testing.expect_value(t, events_trigger_words(srcs, "notes", "*"), "a file changes in notes (*.md)")
	conds := []Event_When_Cond{{path = "payload.user.id", op = .Eq, value = "U1"}, {path = "text", op = .Contains, value = "deploy"}}
	testing.expect_value(t, events_filter_words(conds), "only if user.id is “U1” and text contains “deploy”")

	snap: Events_Client_Snapshot
	defer delete(snap.routes)
	append(&snap.routes, Event_Route{id = "rt-1", name = "Slack Mentions", source_name = "slack", event_glob = "app_mention", enabled = true})
	w, tone := events_route_last_words(&snap, &snap.routes[0], 0)
	testing.expect_value(t, w, "Slack isn't connected")
	testing.expect_value(t, tone, Events_Status_Tone.Warn)

	s := Event_Source{name = "slack", kind = .Slack, enabled = true, app_token = "xapp-1", bot_token = "xoxb-1", status = "live"}
	sw, code, _ := events_source_status(snap.routes[:], &s, .EN)
	testing.expect_value(t, sw, "Connected")
	testing.expect_value(t, code, "connected")
	s.status = "error"
	s.last_error = "invalid_auth"
	_, code, _ = events_source_status(snap.routes[:], &s, .EN)
	testing.expect_value(t, code, "needs_setup") // a rejected token is something to fix in Settings
	s.enabled = false
	_, code, _ = events_source_status(snap.routes[:], &s, .EN)
	testing.expect_value(t, code, "paused")
}

// Headless PNGs of Settings › Events from fixture data only:
// odin test ... -define:EVR_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_events_page_png
EVR_PNG_OUT :: #config(EVR_PNG_OUT, "")

@(test)
test_events_page_png :: proc(t: ^testing.T) {
	when EVR_PNG_OUT == "" do return
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(EVR_PNG_OUT)
	W, H :: f32(760), f32(720)
	now := diri_now_unix()

	opus, _ := mention_resolve_model("opus")
	opus_id := opus.id
	codex, _ := mention_resolve_model("codex")
	snap := &g_app.client.events
	events_client_snapshot_destroy(snap)
	snap.loaded = true
	append(&g_app.client.state.groups, Store_Group{name = strings.clone("anara"), path = strings.clone("/Users/me/src/anaralabs/anara")})
	append(&snap.sources, Event_Source{id = strings.clone("s1"), name = strings.clone("slack"), kind = .Slack, enabled = true, app_token = strings.clone("x"), bot_token = strings.clone("x"), status = strings.clone("live")})
	append(&snap.sources, Event_Source{id = strings.clone("s2"), name = strings.clone("github"), kind = .GitHub, enabled = true, status = strings.clone("idle")})
	append(&snap.routes, Event_Route{id = strings.clone("rt-1"), name = strings.clone("Slack mentions"), enabled = true, source_name = strings.clone("slack"), event_glob = strings.clone("app_mention"), group_idx = 0, model_id = strings.clone(opus_id), prompt_tpl = strings.clone("Answer {{sender}}'s question from the anara repo. Read the code before answering, keep it short, and propose the reply with diri_events_reply so I can check it before it posts.")})
	append(&snap.routes, Event_Route{id = strings.clone("rt-2"), name = strings.clone("Review new PRs"), enabled = false, source_name = strings.clone("github"), event_glob = strings.clone("pull_request.opened"), group_idx = 0, model_id = strings.clone(codex.id)})
	append(&snap.routes[1].when_conds, Event_When_Cond{path = strings.clone("payload.pull_request.draft"), op = .Neq, value = strings.clone("true")})
	Ev :: struct {ago: i64, outcome, summary, tid: string}
	evs := [?]Ev{
		{40 * 60, "dispatched", "can you check why the staging deploy failed?", "t-run-2"},
		{26 * 3600, "dispatched", "what does the pdf worker retry on?", "t-run-1"},
		{27 * 3600, "filtered_when", "lunch?", ""},
	}
	for e in evs {
		append(&snap.log, Event_Log_Entry{id = strings.clone("ev"), timestamp_ms = (now - e.ago) * 1000, source = strings.clone("slack"), event_type = strings.clone("app_mention"), outcome = strings.clone(e.outcome), route_name = strings.clone("Slack mentions"), thread_id = strings.clone(e.tid), summary = strings.clone(e.summary), route_id = strings.clone("rt-1")})
	}

	th := theme_build(.Neutral, true, false)
	ev_ui := &g_app.events_view
	shots := [?]struct {name: string, open: string, add_menu: bool}{{"events-collapsed", "", false}, {"events-route-expanded", "rt-1", false}, {"events-add-source", "", true}, {"events-source-missing", "rt-1", false}}
	for sh in shots {
		if sh.name == "events-source-missing" {
			// The owner's case: a Slack route, Slack not connected.
			for &src in snap.sources do event_source_destroy(&src)
			clear(&snap.sources)
			for &l in snap.log do event_log_entry_destroy(&l)
			clear(&snap.log)
		}
		g_evr.exp_n = copy(g_evr.exp_id[:], sh.open)
		ev_ui.menu = {}
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap, count = 0}
		pane := Rect{0, 0, W, H}
		draw_rect(&dl, pane, th.surfaces[0], 0)
		draw_text(&dl, "Events", 28, 18 + 12 + 17 * 0.35, 17, th.text, .Medium)
		_, _ = draw_events_settings_page(&dl, pane, snap, ev_ui, &th, -1, -1, true, 0)
		if sh.add_menu {
			dl.count = 0
			draw_rect(&dl, pane, th.surfaces[0], 0)
			draw_text(&dl, "Events", 28, 18 + 12 + 17 * 0.35, 17, th.text, .Medium)
			_ = events_view_handle_click(ev_ui, &g_app.client, ev_ui.add_src_r.x + 4, ev_ui.add_src_r.y + 4)
			_, _ = draw_events_settings_page(&dl, pane, snap, ev_ui, &th, -1, -1, true, 0)
		}
		testing.expect(t, sh.open == "" || g_evr.row_n == 2, "both routes drawn")
		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/%s.png", EVR_PNG_OUT, sh.name)
		testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), "render %s", path)
	}
	ev_ui.menu = {}
	g_evr = {}
}
