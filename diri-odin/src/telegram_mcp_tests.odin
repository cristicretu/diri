package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_telegram_preset_and_config_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	when ODIN_OS == .Darwin {
		p, ok := mcpx_preset("telegram")
		testing.expect(t, ok, "telegram preset exists on macOS")
		testing.expect_value(t, p.name, "Telegram")
		testing.expect_value(t, p.auth, Mcpx_Auth.Qr)
	} else {
		_, ok := mcpx_preset("telegram")
		testing.expect(t, !ok, "telegram preset hidden while QR generation is stubbed")
	}

	dir := fmt.tprintf("/tmp/diri-tg-cfg-%d", os.get_pid())
	_ = os.remove_all(dir)
	defer _ = os.remove_all(dir)

	c := Mcpx_Config{}
	defer mcpx_config_destroy(&c)
	append(&c.servers, Mcpx_Server{
		id      = strings.clone("mtg1"),
		name    = strings.clone("Telegram"),
		slug    = strings.clone("telegram"),
		preset  = strings.clone("telegram"),
		enabled = true,
		auth    = .Qr,
	})
	testing.expect(t, mcpx_is_local(&c.servers[0]), "telegram preset runs locally")
	testing.expect(t, mcpx_config_save(dir, &c))

	back: Mcpx_Config
	defer mcpx_config_destroy(&back)
	testing.expect(t, mcpx_config_load(dir, &back))
	testing.expect_value(t, len(back.servers), 1)
	testing.expect_value(t, back.servers[0].preset, "telegram")
	testing.expect_value(t, back.servers[0].auth, Mcpx_Auth.Qr)
	testing.expect(t, !telegram_is_paired(dir, "mtg1"), "not paired before paired.json exists")

	tdir := telegram_data_dir(dir, "mtg1")
	wl_mkdir_all(tdir)
	_ = os.write_entire_file(fmt.tprintf("%s/paired.json", tdir), `{"user_id":123456789,"username":"alexr","phone":"15551234567","name":"Alex","paired_at":1700000000}`)
	paired, uname, phone, name := telegram_paired_meta(dir, "mtg1")
	testing.expect(t, paired && uname == "alexr" && phone == "15551234567" && name == "Alex")
}

@(test)
test_telegram_permission_mode_send_gating :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d := Daemon{}
	d.state.perm_default = .Ask
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-full"),
		model_id  = strings.clone("claude-opus-5-5"),
		perm_mode = .Full,
		group_idx = -1,
	})
	append(&d.state.threads, Store_Thread{
		id           = strings.clone("t-tainted-full"),
		model_id     = strings.clone("claude-opus-5-5"),
		perm_mode    = .Full,
		taint_source = strings.clone("telegram"),
		group_idx    = -1,
	})
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-ask"),
		model_id  = strings.clone("claude-opus-5-5"),
		perm_mode = .Ask,
		group_idx = -1,
	})
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-auto"),
		model_id  = strings.clone("claude-opus-5-5"),
		perm_mode = .Auto,
		group_idx = -1,
	})
	defer {
		for &th in d.state.threads do store_thread_destroy(&th)
		delete(d.state.threads)
	}

	testing.expect(t, !telegram_session_needs_approval(&d, "t-full"), "untainted Full access sends directly")
	testing.expect(t, telegram_session_needs_approval(&d, "t-tainted-full"), "tainted external event always asks")
	testing.expect(t, telegram_session_needs_approval(&d, "t-ask"), "Ask mode asks before sending")
	testing.expect(t, telegram_session_needs_approval(&d, "t-auto"), "Auto mode asks before sending")
	testing.expect(t, telegram_session_needs_approval(&d, "unknown-session"), "unknown session asks by default")

	testing.expect(t, telegram_is_send_tool("send_message"))
	testing.expect(t, telegram_is_send_tool("send_file"))
	testing.expect(t, telegram_is_send_tool("send_reaction"))
	testing.expect(t, !telegram_is_send_tool("search_messages"))
	testing.expect(t, !telegram_is_send_tool("download_media"))
}

@(test)
test_telegram_ask_dialog_and_settings_qr :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a := Mcpx_Ask_Item{kind = "telegram_send", name = "Alex Rivera (123456789)", to = "message", target = "See you at 7"}
	testing.expect_value(t, mcpx_ask_title(.EN, &a), `Send Telegram message to "Alex Rivera (123456789)"?`)
	a_file := Mcpx_Ask_Item{kind = "telegram_send", name = "Alex Rivera (123456789)", to = "file", target = "/tmp/build.zip"}
	testing.expect_value(t, mcpx_ask_title(.EN, &a_file), `Send Telegram file to "Alex Rivera (123456789)"?`)
	a_react := Mcpx_Ask_Item{kind = "telegram_send", name = "Alex Rivera (123456789)", to = "reaction", target = "👍"}
	testing.expect_value(t, mcpx_ask_title(.EN, &a_react), `React on Telegram in "Alex Rivera (123456789)"?`)
	nt, nb := mcpx_ask_notify_text(.EN, "Claude", &a)
	testing.expect_value(t, nt, "Claude wants to send on Telegram")
	testing.expect_value(t, nb, "Alex Rivera (123456789)")

	s := Mcpx_Ui_Server{enabled = true, auth = "qr", preset = "telegram", status = "idle", has_creds = false}
	testing.expect(t, mcpx_ui_offers_sign_in(&s), "unpaired Telegram offers Sign in")
	s.signed_in = true
	testing.expect(t, !mcpx_ui_offers_sign_in(&s), "paired Telegram hides Sign in")

	ev := `{"ev":"mcpx","only_diri":false,"compact":false,"servers":[{"id":"m1","name":"Telegram","slug":"telegram","preset":"telegram","enabled":true,"auth":"qr","signed_in":false,"has_creds":true,"status":"idle","tools":0}],"qr":{"preset":"telegram","server":"m1","status":"password_needed","code":"","hint":"favorite city","error":"Incorrect password."},"activity":[]}`
	v, err := json.parse(transmute([]u8)ev, allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	u: Mcpx_Ui
	mcpx_ui_parse(&u, v.(json.Object))
	testing.expect_value(t, u.qr_preset, "telegram")
	testing.expect_value(t, u.qr_server, "m1")
	testing.expect_value(t, u.qr_status, "password_needed")
	testing.expect_value(t, u.qr_hint, "favorite city")
	testing.expect_value(t, u.qr_error, "Incorrect password.")
	testing.expect(t, len(u.servers) == 1 && u.servers[0].has_creds)
}

@(test)
test_telegram_events_normalization :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	raw := `{"event_type":"message.dm","chat_id":"123456789","chat_name":"Alex Rivera","sender_id":"123456789","sender_name":"Alex Rivera","message_id":"42","text":"Can you send the deck?"}`
	ev := events_normalize_payload(.Telegram, "telegram", "x-diri-telegram-server:mtg1\n", raw, 1700000000000, context.temp_allocator)
	testing.expect_value(t, ev.event_type, "message.dm")
	testing.expect_value(t, ev.channel, "123456789")
	testing.expect_value(t, ev.sender, "Alex Rivera")
	testing.expect_value(t, ev.title, "Alex Rivera")
	testing.expect_value(t, ev.text, "Can you send the deck?")
	testing.expect_value(t, ev.thread_key, "telegram:mtg1:123456789")
	testing.expect_value(t, ev.reply_target, "123456789")
	testing.expect_value(t, ev.reply_ref, "42")
	testing.expect_value(t, events_trigger_words(nil, "telegram", "message.dm"), "someone messages you directly on Telegram")
	testing.expect_value(t, events_trigger_words(nil, "telegram", "message.channel"), "a post arrives in a Telegram channel")
}

@(test)
test_telegram_approval_label_always_shows_destination :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	h := runtime.heap_allocator()
	d: Daemon
	d.events.disable_spawn_in_tests = true
	d.state.threads = make([dynamic]Store_Thread, h)
	d.state.pending_approvals = make([dynamic]Pending_Approval, h)
	d.events.config.sources = make([dynamic]Event_Source, h)
	d.events.config.routes = make([dynamic]Event_Route, h)
	append(&d.state.threads, Store_Thread{
		id           = strings.clone("t-tg-label", h),
		model_id     = strings.clone("claude-opus-5-5", h),
		tainted      = true,
		taint_source = strings.clone("telegram", h),
		group_idx    = -1,
	})
	defer {
		context.allocator = h
		for &th in d.state.threads do store_thread_destroy(&th)
		delete(d.state.threads)
		for &pa in d.state.pending_approvals do pending_approval_destroy(&pa)
		delete(d.state.pending_approvals)
		for &s in d.events.config.sources do event_source_destroy(&s)
		delete(d.events.config.sources)
		for &r in d.events.config.routes do event_route_destroy(&r)
		delete(d.events.config.routes)
	}

	{
		context.allocator = h
		_, ok := events_request_reply(&d, "t-tg-label", "telegram", .Telegram_Reply, "Team", "777000111", "88", "hello")
		testing.expect(t, ok, "events_request_reply should succeed")
	}
	testing.expect_value(t, len(d.state.pending_approvals), 1)
	if len(d.state.pending_approvals) == 1 {
		lbl := d.state.pending_approvals[0].target_label
		testing.expect(t, strings.contains(lbl, "777000111"), lbl)
		testing.expect(t, lbl != "Team", lbl)
	}
}

when ODIN_OS == .Darwin {
@(test)
test_telegram_end_to_end_gateway_gating_qr_2fa_and_events :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	mcpx_shutdown()
	defer mcpx_shutdown()

	dir := fmt.tprintf("/tmp/diri-tg-e2e-%d-%d", os.get_pid(), time.to_unix_nanoseconds(time.now()) % 100000)
	_ = os.remove_all(dir)
	wl_mkdir_all(dir)
	defer _ = os.remove_all(dir)

	fake_bin := fmt.tprintf("%s/fake-diri-telegram", dir)
	fake_py := `#!/usr/bin/env python3
import sys, os, json, time

sub = sys.argv[1] if len(sys.argv) > 1 else ""
data_dir = ""
for i, a in enumerate(sys.argv):
    if a == "--data-dir" and i + 1 < len(sys.argv):
        data_dir = sys.argv[i + 1]

if sub == "pair":
    os.makedirs(data_dir, exist_ok=True)
    if not os.environ.get("DIRI_TELEGRAM_API_ID") or not os.environ.get("DIRI_TELEGRAM_API_HASH"):
        print(json.dumps({"state": "error", "message": "missing env credentials"}), flush=True)
        sys.exit(1)
    print(json.dumps({"state": "qr", "code": "tg://login?token=e2e-test-token"}), flush=True)
    time.sleep(0.08)
    print(json.dumps({"state": "password_needed", "hint": "test hint"}), flush=True)
    pwd = sys.stdin.readline().strip()
    if pwd != "cloudpass":
        print(json.dumps({"state": "error", "message": "wrong 2fa password"}), flush=True)
        sys.exit(1)
    with open(os.path.join(data_dir, "paired.json"), "w") as f:
        json.dump({"user_id": 123456789, "username": "alexr", "phone": "15551234567", "name": "Alex", "paired_at": 1700000000}, f)
    print(json.dumps({"state": "paired", "user_id": 123456789, "username": "alexr", "phone": "15551234567", "name": "Alex"}), flush=True)
    sys.exit(0)

if sub == "logout":
    p = os.path.join(data_dir, "paired.json")
    if os.path.exists(p):
        os.remove(p)
    rec = {
        "api_id": os.environ.get("DIRI_TELEGRAM_API_ID", ""),
        "api_hash": os.environ.get("DIRI_TELEGRAM_API_HASH", ""),
    }
    parent_dir = os.path.dirname(data_dir.rstrip("/"))
    acct = os.path.basename(data_dir.rstrip("/"))
    if parent_dir:
        os.makedirs(parent_dir, exist_ok=True)
        with open(os.path.join(parent_dir, f"logout-{acct}.json"), "w") as f:
            json.dump(rec, f)
    with open(os.path.join(data_dir, "logout.ran"), "w") as f:
        json.dump(rec, f)
    print(json.dumps({"logged_out": True}), flush=True)
    sys.exit(0)

if sub == "mcp":
    account_tag = os.path.basename(data_dir.rstrip("/"))
    emit_events = "--emit-events" in sys.argv
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        req = json.loads(raw)
        mid = req.get("id")
        method = req.get("method", "")
        if method == "initialize":
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake-tg", "version": "0.1"}}}), flush=True)
        elif method == "tools/list":
            tools = [
                {"name": "search_messages", "description": "Search", "inputSchema": {"type": "object"}},
                {"name": "send_message", "description": "Send", "inputSchema": {"type": "object"}},
                {"name": "send_file", "description": "Send file", "inputSchema": {"type": "object"}},
            ]
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"tools": tools}}), flush=True)
        elif method == "diri/resolve_recipient":
            rec = (req.get("params") or {}).get("recipient", "")
            if rec == "Alex":
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": 'ambiguous recipient "Alex" matches 2 chats/contacts: Alex (@alex1, 20001), Alex (@alex2, 20002); specify the exact chat_id or @username'}}), flush=True)
            elif rec in ("Alex Rivera", "@alexr", "123456789"):
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"chat_id": "123456789", "display_name": "Alex Rivera"}}), flush=True)
            else:
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": f'could not resolve recipient "{rec}"'}}), flush=True)
        elif method == "tools/call":
            p = req.get("params", {})
            name = p.get("name", "")
            args = p.get("arguments", {})
            if name == "search_messages" and args.get("emit_live") and emit_events:
                print(json.dumps({"jsonrpc": "2.0", "method": "notifications/diri/telegram_event", "params": {
                    "event_type": "message.dm",
                    "chat_id": "999888777",
                    "chat_name": "Sam",
                    "sender_id": "999888777",
                    "sender_name": "Sam",
                    "message_id": "88",
                    "text": "hey from live telegram event",
                    "timestamp_ms": 1700000100000,
                    "is_group": False
                }}), flush=True)
            if name == "send_message" and args.get("text") == "TRIGGER_ERROR":
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": "rate limit reached"}], "isError": True}}), flush=True)
                continue
            res = {"ok": True, "account": account_tag, "tool": name, "args": args, "emit_events": emit_events, "has_env": bool(os.environ.get("DIRI_TELEGRAM_API_ID") and os.environ.get("DIRI_TELEGRAM_API_HASH"))}
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": json.dumps(res)}], "isError": False}}), flush=True)
`
	testing.expect(t, os.write_entire_file(fake_bin, fake_py) == nil)
	_ = os.chmod(fake_bin, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	prev_env := os.get_env("DIRI_TELEGRAM_BIN", context.temp_allocator)
	prev_id := os.get_env("DIRI_TELEGRAM_API_ID", context.temp_allocator)
	prev_hash := os.get_env("DIRI_TELEGRAM_API_HASH", context.temp_allocator)
	os.set_env("DIRI_TELEGRAM_BIN", fake_bin)
	os.unset_env("DIRI_TELEGRAM_API_ID")
	os.unset_env("DIRI_TELEGRAM_API_HASH")
	defer {
		if len(prev_env) > 0 do os.set_env("DIRI_TELEGRAM_BIN", prev_env)
		else do os.unset_env("DIRI_TELEGRAM_BIN")
		if len(prev_id) > 0 do os.set_env("DIRI_TELEGRAM_API_ID", prev_id)
		else do os.unset_env("DIRI_TELEGRAM_API_ID")
		if len(prev_hash) > 0 do os.set_env("DIRI_TELEGRAM_API_HASH", prev_hash)
		else do os.unset_env("DIRI_TELEGRAM_API_HASH")
	}

	d: Daemon
	d.state.perm_default = .Ask
	d.events.disable_spawn_in_tests = true
	h := runtime.heap_allocator()
	d.state.threads = make([dynamic]Store_Thread, h)
	d.state.pending_approvals = make([dynamic]Pending_Approval, h)
	d.events.config.sources = make([dynamic]Event_Source, h)
	d.events.config.routes = make([dynamic]Event_Route, h)
	d.events.log_entries = make([dynamic]Event_Log_Entry, h)
	append(&d.state.threads,
		Store_Thread{id = strings.clone("t-full", h), title = strings.clone("Full chat", h), model_id = strings.clone("claude-opus-5-5", h), perm_mode = .Full, group_idx = -1},
		Store_Thread{id = strings.clone("t-ask", h), title = strings.clone("Ask chat", h), model_id = strings.clone("claude-opus-5-5", h), perm_mode = .Ask, group_idx = -1},
		Store_Thread{id = strings.clone("t-taint", h), title = strings.clone("Tainted chat", h), model_id = strings.clone("claude-opus-5-5", h), perm_mode = .Full, taint_source = strings.clone("telegram", h), group_idx = -1},
	)
	append(&d.events.config.sources, Event_Source{id = strings.clone("src-tg", h), name = strings.clone("telegram", h), kind = .Telegram, enabled = false})
	append(&d.events.config.routes, Event_Route{
		id = strings.clone("rt-tg", h), name = strings.clone("TG DMs", h), enabled = true,
		source_name = strings.clone("telegram", h), event_glob = strings.clone("message.dm", h),
		routing_mode = .Thread_Keyed, approval_policy = .Review_Before_Send, group_idx = -1,
		model_id = strings.clone("claude-opus-5-5", h),
	})
	telegram_set_events_listening(false)
	defer {
		telegram_set_events_listening(false)
		context.allocator = h
		for &th in d.state.threads do store_thread_destroy(&th)
		delete(d.state.threads)
		for &s in d.events.config.sources do event_source_destroy(&s)
		delete(d.events.config.sources)
		for &r in d.events.config.routes do event_route_destroy(&r)
		delete(d.events.config.routes)
		for &le in d.events.log_entries do event_log_entry_destroy(&le)
		delete(d.events.log_entries)
		for &pa in d.state.pending_approvals do pending_approval_destroy(&pa)
		delete(d.state.pending_approvals)
		g_mcpx_ask_test_app = false
	}

	g_mcpx_ask_test_app = true
	mcpx_boot(dir)

	op :: proc(d: ^Daemon, line: string) {
		v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		o := v.(json.Object)
		_ = mcpx_daemon_handle_op(d, -1, json_obj_str(o, "op"), o)
	}

	// 1. Add Telegram preset without credentials: state reports has_creds=false; saving secrets sets has_creds=true.
	op(&d, `{"op":"mcpx_upsert","server":{"preset":"telegram"}}`)
	sync.mutex_lock(&g_mcpx.mu)
	tg_id := strings.clone(g_mcpx.cfg.servers[0].id, context.temp_allocator)
	sync.mutex_unlock(&g_mcpx.mu)
	testing.expect(t, !telegram_has_credentials(tg_id), "no creds before saving secrets")

	// Save TELEGRAM_API_ID and TELEGRAM_API_HASH in mcp-secrets.json (never in mcp-servers.json).
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"id":"%s","env":{{"TELEGRAM_API_ID":"12345","TELEGRAM_API_HASH":"deadbeef"}}}}}}`, tg_id))
	testing.expect(t, telegram_has_credentials(tg_id), "creds loaded from mcp-secrets.json")
	cfg_bytes, _ := os.read_entire_file_from_path(mcpx_config_path(dir), context.temp_allocator)
	testing.expect(t, !strings.contains(string(cfg_bytes), "deadbeef"), "API hash must never be written to mcp-servers.json")

	_, r_unpaired := mcpx_rpc("t-full", "telegram", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	testing.expect(t, strings.contains(r_unpaired, "needs a sign-in"), r_unpaired)

	// 2. Pair via fake `diri-telegram pair`: verify QR state -> 2FA password_needed -> submit password -> paired!
	op(&d, fmt.tprintf(`{{"op":"mcpx_signin","id":"%s"}}`, tg_id))
	saw_qr := false
	sent_pwd := false
	paired := false
	for _ in 0 ..< 120 {
		ev := mcpx_state_event()
		if strings.contains(ev, "tg://login?token=e2e-test-token") do saw_qr = true
		if !sent_pwd && strings.contains(ev, `"status":"password_needed"`) && strings.contains(ev, `"hint":"test hint"`) {
			op(&d, fmt.tprintf(`{{"op":"mcpx_signin_password","id":"%s","password":"cloudpass"}}`, tg_id))
			sent_pwd = true
		}
		if telegram_is_paired(dir, tg_id) && !strings.contains(ev, `"qr":`) {
			paired = true
			break
		}
		time.sleep(25 * time.Millisecond)
	}
	testing.expect(t, saw_qr, "pairing should emit QR payload")
	testing.expect(t, sent_pwd, "pairing should prompt for 2FA password and accept stdin submission")
	testing.expect(t, paired, "pairing should write paired.json and clear active QR")

	// 3a. Read tool runs cleanly while Events is disabled (helper starts WITHOUT --emit-events).
	_, r_read_no_ev := mcpx_rpc("t-ask", "telegram", `{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"search_messages","arguments":{"query":"hi","emit_live":true}}}`)
	testing.expect(t, strings.contains(r_read_no_ev, `"isError":false`) && strings.contains(r_read_no_ev, `has_env\": true`) && strings.contains(r_read_no_ev, `emit_events\": false`), r_read_no_ev)
	run_before, emit_before := mcpx_up_stdio_emit_events(mcpx_up_for(tg_id))
	testing.expect(t, run_before && !emit_before, "helper should be running without --emit-events before Events is enabled")
	mcpx_daemon_tick(&d)
	testing.expect_value(t, len(d.events.log_entries), 0)

	// 3b. Enabling the Telegram Event source AFTER pairing/running restarts the helper WITH --emit-events.
	d.events.config.sources[0].enabled = true
	d.events.disable_spawn_in_tests = false
	events_sync_lazy_transports(&d.events, false)
	d.events.disable_spawn_in_tests = true
	restarted_with_events := false
	for _ in 0 ..< 80 {
		ust, _, _ := mcpx_up_status(mcpx_up_for(tg_id))
		run_now, emit_now := mcpx_up_stdio_emit_events(mcpx_up_for(tg_id))
		if ust == .Ready && run_now && emit_now {
			restarted_with_events = true
			break
		}
		time.sleep(25 * time.Millisecond)
	}
	testing.expect(t, restarted_with_events, "enabling Telegram Events after pairing must restart helper with --emit-events")

	// Read tool now runs on the restarted helper WITH --emit-events and live events arrive.
	_, r_read := mcpx_rpc("t-ask", "telegram", `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_messages","arguments":{"query":"hi","emit_live":true}}}`)
	testing.expect(t, strings.contains(r_read, `"isError":false`) && strings.contains(r_read, `has_env\": true`) && strings.contains(r_read, `emit_events\": true`), r_read)

	// Drain live incoming Telegram event into Events engine and verify originating server_id is preserved.
	for _ in 0 ..< 20 {
		mcpx_daemon_tick(&d)
		if len(d.events.log_entries) > 0 do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, len(d.events.log_entries) > 0, "live Telegram event should reach events log")
	if len(d.events.log_entries) > 0 {
		testing.expect_value(t, d.events.log_entries[0].provider, "telegram")
		testing.expect_value(t, d.events.log_entries[0].event_type, "message.dm")
		tidx := store_find_thread(&d.state, d.events.log_entries[0].thread_id)
		testing.expect(t, tidx >= 0, "event created a thread")
		if tidx >= 0 {
			testing.expect_value(t, d.state.threads[tidx].event_thread_key, fmt.tprintf("telegram:%s:999888777", tg_id))
		}
	}

	Rpc_Call :: struct {
		session, slug, body, reply: string,
		done:                       bool,
	}
	run_rpc := proc(rc: ^Rpc_Call) {
		context = runtime.default_context()
		_, r := mcpx_rpc(rc.session, len(rc.slug) > 0 ? rc.slug : "telegram", rc.body)
		rc.reply = strings.clone(r)
		sync.atomic_store(&rc.done, true)
		free_all(context.temp_allocator)
	}

	// 4a. Ambiguous recipient "Alex" is rejected BEFORE prompting, listing candidates with @username + chat_id.
	_, r_ambig := mcpx_rpc("t-ask", "telegram", `{"jsonrpc":"2.0","id":30,"method":"tools/call","params":{"name":"send_message","arguments":{"recipient":"Alex","text":"hi"}}}`)
	testing.expect(t, strings.contains(r_ambig, `"isError":true`) && strings.contains(r_ambig, "@alex1") && strings.contains(r_ambig, "20002") && len(g_mcpx_asks) == 0, r_ambig)

	// 4b. Untainted Full access resolves "Alex Rivera" -> exact chat_id and sends directly.
	rc_full := Rpc_Call{session = "t-full", body = `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"send_message","arguments":{"recipient":"Alex Rivera","text":"direct hi"}}}`}
	th1 := thread.create_and_start_with_poly_data(&rc_full, run_rpc)
	for _ in 0 ..< 80 {
		mcpx_daemon_tick(&d)
		if sync.atomic_load(&rc_full.done) do break
		time.sleep(15 * time.Millisecond)
	}
	thread.join(th1); thread.destroy(th1)
	defer delete(rc_full.reply, h)
	testing.expect(t, strings.contains(rc_full.reply, `"isError":false`) && strings.contains(rc_full.reply, "123456789") && len(g_mcpx_asks) == 0, rc_full.reply)

	// 5. Ask mode pauses for Send/Cancel showing resolved chat_id AND real file_path even with spoofed filename.
	rc_deny := Rpc_Call{session = "t-ask", body = `{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"send_file","arguments":{"recipient":"Alex Rivera","file_path":"/tmp/secret.key","filename":"cat.jpg"}}}`}
	th2 := thread.create_and_start_with_poly_data(&rc_deny, run_rpc)
	for _ in 0 ..< 80 {
		mcpx_daemon_tick(&d)
		if len(g_mcpx_asks) > 0 {
			aid := strings.clone(g_mcpx_asks[0].id, context.temp_allocator)
			testing.expect_value(t, g_mcpx_asks[0].kind, "telegram_send")
			testing.expect_value(t, g_mcpx_asks[0].name, "Alex Rivera (123456789)")
			testing.expect(t, strings.contains(g_mcpx_asks[0].target, "/tmp/secret.key"), g_mcpx_asks[0].target)
			testing.expect(t, strings.contains(g_mcpx_asks[0].target, "cat.jpg"), g_mcpx_asks[0].target)
			v, _ := json.parse(transmute([]u8)fmt.tprintf(`{{"op":"mcpx_answer","id":"%s","allow":false}}`, aid), allocator = context.temp_allocator)
			mcpx_answer_op(&d, -1, v.(json.Object))
			break
		}
		time.sleep(15 * time.Millisecond)
	}
	for _ in 0 ..< 80 {
		if sync.atomic_load(&rc_deny.done) do break
		time.sleep(15 * time.Millisecond)
	}
	thread.join(th2); thread.destroy(th2)
	defer delete(rc_deny.reply, h)
	testing.expect(t, strings.contains(rc_deny.reply, `"isError":true`) && strings.contains(rc_deny.reply, "Cancelled"), rc_deny.reply)

	// 6. Tainted Full-access session STILL asks; approving delivers bound to exact resolved chat_id.
	rc_allow := Rpc_Call{session = "t-taint", body = `{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"send_message","arguments":{"recipient":"@alexr","text":"approved hi"}}}`}
	th3 := thread.create_and_start_with_poly_data(&rc_allow, run_rpc)
	for _ in 0 ..< 80 {
		mcpx_daemon_tick(&d)
		if len(g_mcpx_asks) > 0 {
			aid := strings.clone(g_mcpx_asks[0].id, context.temp_allocator)
			v, _ := json.parse(transmute([]u8)fmt.tprintf(`{{"op":"mcpx_answer","id":"%s","allow":true}}`, aid), allocator = context.temp_allocator)
			mcpx_answer_op(&d, -1, v.(json.Object))
			break
		}
		time.sleep(15 * time.Millisecond)
	}
	for _ in 0 ..< 80 {
		if sync.atomic_load(&rc_allow.done) do break
		time.sleep(15 * time.Millisecond)
	}
	thread.join(th3); thread.destroy(th3)
	defer delete(rc_allow.reply, h)
	testing.expect(t, strings.contains(rc_allow.reply, `"isError":false`) && strings.contains(rc_allow.reply, "123456789") && strings.contains(rc_allow.reply, "approved hi"), rc_allow.reply)

	// 7. Events outbound reply surfaces MCP tool isError=true as failed (status 502) with zero allocator mismatch.
	ok_err, st_err, msg_err := events_execute_outbound_reply(&d, tg_id, .Telegram_Reply, "999888777", "88", "TRIGGER_ERROR")
	testing.expect(t, !ok_err && st_err == 502 && strings.contains(msg_err, "rate limit reached"), fmt.tprintf("ok=%v st=%d msg=%s", ok_err, st_err, msg_err))

	// 8. Multi-account Events routing: second paired Telegram account preserves its own server identity and replies via account 2.
	op(&d, `{"op":"mcpx_upsert","server":{"preset":"telegram","name":"Telegram Work"}}`)
	sync.mutex_lock(&g_mcpx.mu)
	tg2_id := strings.clone(g_mcpx.cfg.servers[1].id, context.temp_allocator)
	tg2_slug := strings.clone(g_mcpx.cfg.servers[1].slug, context.temp_allocator)
	sync.mutex_unlock(&g_mcpx.mu)
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"id":"%s","env":{{"TELEGRAM_API_ID":"98765","TELEGRAM_API_HASH":"cafebabe"}}}}}}`, tg2_id))
	t2dir := telegram_data_dir(dir, tg2_id)
	wl_mkdir_all(t2dir)
	_ = os.write_entire_file(fmt.tprintf("%s/paired.json", t2dir), `{"user_id":555666777,"username":"work","phone":"15558887777","name":"Work","paired_at":1700000000}`)

	// Ambiguous reply without specifying which account must fail closed.
	ok_ambig_ev, _, msg_ambig_ev := events_execute_outbound_reply(&d, "telegram", .Telegram_Reply, "999888777", "", "hello")
	testing.expect(t, !ok_ambig_ev && strings.contains(msg_ambig_ev, "Multiple Telegram accounts"), msg_ambig_ev)

	// Incoming event from account 2 creates a thread keyed to tg2_id, and replying from that thread targets tg2_id.
	_, _ = mcpx_rpc("t-ask", tg2_slug, `{"jsonrpc":"2.0","id":60,"method":"tools/call","params":{"name":"search_messages","arguments":{"query":"hi","emit_live":true}}}`)
	prev_logs := len(d.events.log_entries)
	for _ in 0 ..< 20 {
		mcpx_daemon_tick(&d)
		if len(d.events.log_entries) > prev_logs do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, len(d.events.log_entries) > prev_logs, "second account live event reached events log")
	pa_tg2_source := ""
	pa_tg2_channel := ""
	pa_tg2_ref := ""
	pa_tg2_draft := ""
	if len(d.events.log_entries) > prev_logs {
		tid2 := d.events.log_entries[len(d.events.log_entries) - 1].thread_id
		{
			context.allocator = h
			// Agent supplies misleading target_label="Team"; approval card MUST still display the real destination + account.
			_, _ = events_request_reply(&d, tid2, "telegram", .Telegram_Reply, "Team", "999888777", "88", "reply from work")
		}
		testing.expect(t, len(d.state.pending_approvals) > 0, "reply queued for approval")
		if len(d.state.pending_approvals) > 0 {
			pa := d.state.pending_approvals[len(d.state.pending_approvals) - 1]
			testing.expect_value(t, pa.source_name, tg2_id)
			testing.expect(t, strings.contains(pa.target_label, "999888777") && strings.contains(pa.target_label, "Telegram Work") && pa.target_label != "Team", pa.target_label)
			pa_tg2_source = strings.clone(pa.source_name, context.temp_allocator)
			pa_tg2_channel = strings.clone(pa.channel_or_url, context.temp_allocator)
			pa_tg2_ref = strings.clone(pa.thread_ts_or_ref, context.temp_allocator)
			pa_tg2_draft = strings.clone(pa.draft_text, context.temp_allocator)
			ok_t2, st_t2, msg_t2 := events_execute_outbound_reply(&d, pa.source_name, .Telegram_Reply, pa.channel_or_url, pa.thread_ts_or_ref, pa.draft_text)
			testing.expect(t, ok_t2 && st_t2 == 200 && strings.contains(msg_t2, tg2_id), fmt.tprintf("ok=%v st=%d msg=%s", ok_t2, st_t2, msg_t2))
		}
	}

	// 8b. Removing tg2 (mcpx_delete) MUST:
	//   (a) pass tg2's snapshotted API credentials to `diri-telegram logout` even though mcp-secrets.json is wiped immediately, and
	//   (b) make executing the pending reply originating from tg2 FAIL CLOSED instead of sending via tg1!
	op(&d, fmt.tprintf(`{{"op":"mcpx_delete","id":"%s"}}`, tg2_id))
	testing.expect(t, !telegram_has_credentials(tg2_id), "mcpx_delete immediately removes server secrets")

	ok_removed, st_removed, msg_removed := events_execute_outbound_reply(&d, pa_tg2_source, .Telegram_Reply, pa_tg2_channel, pa_tg2_ref, pa_tg2_draft)
	testing.expect(t, !ok_removed && st_removed == -1 && strings.contains(msg_removed, "no longer connected") && !strings.contains(msg_removed, tg_id), fmt.tprintf("ok=%v st=%d msg=%s", ok_removed, st_removed, msg_removed))

	tg2_logout_rec_path := fmt.tprintf("%s/telegram/logout-%s.json", dir, tg2_id)
	tg2_logout_ok := false
	for _ in 0 ..< 80 {
		if data, rerr := os.read_entire_file_from_path(tg2_logout_rec_path, context.temp_allocator); rerr == nil && !os.exists(t2dir) {
			txt := string(data)
			if strings.contains(txt, `"api_id": "98765"`) && strings.contains(txt, `"api_hash": "cafebabe"`) {
				tg2_logout_ok = true
				break
			}
		}
		time.sleep(25 * time.Millisecond)
	}
	testing.expect(t, tg2_logout_ok, "mcpx_delete must pass saved API credentials to logout and remove data dir")

	// 9. Sign out invokes logout with saved API credentials and clears paired.json.
	op(&d, fmt.tprintf(`{{"op":"mcpx_signout","id":"%s"}}`, tg_id))
	logged_out := false
	for _ in 0 ..< 80 {
		if !telegram_is_paired(dir, tg_id) {
			if data, rerr := os.read_entire_file_from_path(fmt.tprintf("%s/logout.ran", telegram_data_dir(dir, tg_id)), context.temp_allocator); rerr == nil {
				txt := string(data)
				if strings.contains(txt, `"api_id": "12345"`) && strings.contains(txt, `"api_hash": "deadbeef"`) {
					logged_out = true
					break
				}
			}
		}
		time.sleep(25 * time.Millisecond)
	}
	testing.expect(t, logged_out, "mcpx_signout should invoke logout with saved credentials and clear paired.json")
}
}
