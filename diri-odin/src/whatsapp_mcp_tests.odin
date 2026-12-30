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
test_whatsapp_preset_and_config_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p, ok := mcpx_preset("whatsapp")
	testing.expect(t, ok, "whatsapp preset exists")
	testing.expect_value(t, p.name, "WhatsApp")
	testing.expect_value(t, p.auth, Mcpx_Auth.Qr)

	dir := fmt.tprintf("/tmp/diri-wa-cfg-%d", os.get_pid())
	_ = os.remove_all(dir)
	defer _ = os.remove_all(dir)

	c := Mcpx_Config{}
	defer mcpx_config_destroy(&c)
	append(&c.servers, Mcpx_Server{
		id      = strings.clone("mwa1"),
		name    = strings.clone("WhatsApp"),
		slug    = strings.clone("whatsapp"),
		preset  = strings.clone("whatsapp"),
		enabled = true,
		auth    = .Qr,
	})
	testing.expect(t, mcpx_is_local(&c.servers[0]), "whatsapp preset runs locally")
	testing.expect(t, mcpx_config_save(dir, &c))

	back: Mcpx_Config
	defer mcpx_config_destroy(&back)
	testing.expect(t, mcpx_config_load(dir, &back))
	testing.expect_value(t, len(back.servers), 1)
	testing.expect_value(t, back.servers[0].preset, "whatsapp")
	testing.expect_value(t, back.servers[0].auth, Mcpx_Auth.Qr)
	testing.expect(t, !whatsapp_is_paired(dir, "mwa1"), "not paired before paired.json exists")

	wdir := whatsapp_data_dir(dir, "mwa1")
	wl_mkdir_all(wdir)
	_ = os.write_entire_file(fmt.tprintf("%s/paired.json", wdir), `{"jid":"15551234567@s.whatsapp.net","phone":"15551234567","name":"Alex","paired_at":1700000000}`)
	paired, phone, name := whatsapp_paired_meta(dir, "mwa1")
	testing.expect(t, paired && phone == "15551234567" && name == "Alex")
}

@(test)
test_whatsapp_permission_mode_send_gating :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d := Daemon{}
	d.state.perm_default = .Ask
	append(&d.state.threads, Store_Thread{
		id       = strings.clone("t-full"),
		model_id = strings.clone("claude-opus-5-5"),
		perm_mode = .Full,
		group_idx = -1,
	})
	append(&d.state.threads, Store_Thread{
		id           = strings.clone("t-tainted-full"),
		model_id     = strings.clone("claude-opus-5-5"),
		perm_mode    = .Full,
		taint_source = strings.clone("whatsapp"),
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

	testing.expect(t, !whatsapp_session_needs_approval(&d, "t-full"), "untainted Full access sends directly")
	testing.expect(t, whatsapp_session_needs_approval(&d, "t-tainted-full"), "tainted external event always asks")
	testing.expect(t, whatsapp_session_needs_approval(&d, "t-ask"), "Ask mode asks before sending")
	testing.expect(t, whatsapp_session_needs_approval(&d, "t-auto"), "Claude Auto mode asks before sending")
	testing.expect(t, whatsapp_session_needs_approval(&d, "unknown-session"), "unknown session asks by default")

	testing.expect(t, whatsapp_is_send_tool("send_message"))
	testing.expect(t, whatsapp_is_send_tool("send_file"))
	testing.expect(t, whatsapp_is_send_tool("send_reaction"))
	testing.expect(t, !whatsapp_is_send_tool("search_messages"))
	testing.expect(t, !whatsapp_is_send_tool("download_media"))
}

@(test)
test_whatsapp_ask_dialog_and_settings_qr :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a := Mcpx_Ask_Item{kind = "whatsapp_send", name = "Alex Rivera", to = "message", target = "See you at 7"}
	testing.expect_value(t, mcpx_ask_title(.EN, &a), `Send WhatsApp message to "Alex Rivera"?`)
	a_file := Mcpx_Ask_Item{kind = "whatsapp_send", name = "Alex Rivera", to = "file", target = "build.zip"}
	testing.expect_value(t, mcpx_ask_title(.EN, &a_file), `Send WhatsApp file to "Alex Rivera"?`)
	nt, nb := mcpx_ask_notify_text(.EN, "Claude", &a)
	testing.expect_value(t, nt, "Claude wants to send on WhatsApp")
	testing.expect_value(t, nb, "Alex Rivera")

	s := Mcpx_Ui_Server{enabled = true, auth = "qr", preset = "whatsapp", status = "idle"}
	testing.expect(t, mcpx_ui_offers_sign_in(&s), "unpaired WhatsApp offers Sign in")
	s.signed_in = true
	testing.expect(t, !mcpx_ui_offers_sign_in(&s), "paired WhatsApp hides Sign in")

	ev := `{"ev":"mcpx","only_diri":false,"compact":false,"servers":[{"id":"m1","name":"WhatsApp","slug":"whatsapp","preset":"whatsapp","enabled":true,"auth":"qr","signed_in":false,"status":"idle","tools":0}],"qr":{"server":"m1","status":"qr","code":"2@test-qr-code"},"activity":[]}`
	v, err := json.parse(transmute([]u8)ev, allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	u: Mcpx_Ui
	mcpx_ui_parse(&u, v.(json.Object))
	testing.expect_value(t, u.qr_server, "m1")
	testing.expect_value(t, u.qr_status, "qr")
	testing.expect_value(t, u.qr_code, "2@test-qr-code")
}

@(test)
test_whatsapp_events_normalization :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	raw := `{"event_type":"message.dm","chat_jid":"15551234567@s.whatsapp.net","chat_name":"Alex Rivera","sender_jid":"15551234567@s.whatsapp.net","sender_name":"Alex Rivera","message_id":"WA-99","text":"Can you send the deck?"}`
	ev := events_normalize_payload(.WhatsApp, "whatsapp", "", raw, 1700000000000, context.temp_allocator)
	testing.expect_value(t, ev.event_type, "message.dm")
	testing.expect_value(t, ev.channel, "15551234567@s.whatsapp.net")
	testing.expect_value(t, ev.sender, "Alex Rivera")
	testing.expect_value(t, ev.title, "Alex Rivera")
	testing.expect_value(t, ev.text, "Can you send the deck?")
	testing.expect_value(t, ev.thread_key, "whatsapp:15551234567@s.whatsapp.net")
	testing.expect_value(t, ev.reply_target, "15551234567@s.whatsapp.net")
	testing.expect_value(t, ev.reply_ref, "WA-99")
	testing.expect_value(t, events_trigger_words(nil, "whatsapp", "message.dm"), "someone messages you directly on WhatsApp")
}

when ODIN_OS != .Windows {
@(test)
test_whatsapp_end_to_end_gateway_gating_qr_and_events :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	// Serialize with other mcpx daemon tests that share g_mcpx.
	mcpx_shutdown()
	defer mcpx_shutdown()

	dir := fmt.tprintf("/tmp/diri-wa-e2e-%d-%d", os.get_pid(), time.to_unix_nanoseconds(time.now()) % 100000)
	_ = os.remove_all(dir)
	wl_mkdir_all(dir)
	defer _ = os.remove_all(dir)

	fake_bin := fmt.tprintf("%s/fake-diri-whatsapp", dir)
	fake_py := `#!/usr/bin/env python3
import sys, os, json, time

sub = sys.argv[1] if len(sys.argv) > 1 else ""
data_dir = ""
for i, a in enumerate(sys.argv):
    if a == "--data-dir" and i + 1 < len(sys.argv):
        data_dir = sys.argv[i + 1]

if sub == "pair":
    os.makedirs(data_dir, exist_ok=True)
    print(json.dumps({"state": "qr", "code": "2@e2e-test-qr-code"}), flush=True)
    time.sleep(0.15)
    with open(os.path.join(data_dir, "paired.json"), "w") as f:
        json.dump({"jid": "15551234567@s.whatsapp.net", "phone": "15551234567", "name": "Alex", "paired_at": 1700000000}, f)
    print(json.dumps({"state": "paired", "jid": "15551234567@s.whatsapp.net", "phone": "15551234567", "name": "Alex"}), flush=True)
    sys.exit(0)

if sub == "logout":
    p = os.path.join(data_dir, "paired.json")
    if os.path.exists(p):
        os.remove(p)
    with open(os.path.join(data_dir, "logout.ran"), "w") as f:
        f.write("ok")
    print(json.dumps({"logged_out": True}), flush=True)
    sys.exit(0)

if sub == "mcp":
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        req = json.loads(raw)
        mid = req.get("id")
        method = req.get("method", "")
        if method == "initialize":
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake-wa", "version": "0.1"}}}), flush=True)
        elif method == "tools/list":
            tools = [
                {"name": "search_messages", "description": "Search", "inputSchema": {"type": "object"}},
                {"name": "send_message", "description": "Send", "inputSchema": {"type": "object"}},
            ]
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"tools": tools}}), flush=True)
        elif method == "tools/call":
            p = req.get("params", {})
            name = p.get("name", "")
            args = p.get("arguments", {})
            if name == "search_messages" and args.get("emit_live"):
                print(json.dumps({"jsonrpc": "2.0", "method": "notifications/diri/whatsapp_event", "params": {
                    "event_type": "message.dm",
                    "chat_jid": "15559990000@s.whatsapp.net",
                    "chat_name": "Sam",
                    "sender_jid": "15559990000@s.whatsapp.net",
                    "sender_name": "Sam",
                    "message_id": "WA-LIVE-1",
                    "text": "hey from live event"
                }}), flush=True)
            res = {"ok": True, "tool": name, "args": args}
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": json.dumps(res)}], "isError": False}}), flush=True)
`
	testing.expect(t, os.write_entire_file(fake_bin, fake_py) == nil)
	_ = os.chmod(fake_bin, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	prev_env := os.get_env("DIRI_WHATSAPP_BIN", context.temp_allocator)
	os.set_env("DIRI_WHATSAPP_BIN", fake_bin)
	defer {
		if len(prev_env) > 0 do os.set_env("DIRI_WHATSAPP_BIN", prev_env)
		else do os.unset_env("DIRI_WHATSAPP_BIN")
	}

	d: Daemon
	d.state.perm_default = .Ask
	d.events.disable_spawn_in_tests = true
	h := runtime.heap_allocator()
	d.state.threads = make([dynamic]Store_Thread, h)
	d.events.config.sources = make([dynamic]Event_Source, h)
	d.events.config.routes = make([dynamic]Event_Route, h)
	d.events.log_entries = make([dynamic]Event_Log_Entry, h)
	append(&d.state.threads,
		Store_Thread{id = strings.clone("t-full", h), title = strings.clone("Full chat", h), model_id = strings.clone("claude-opus-5-5", h), perm_mode = .Full, group_idx = -1},
		Store_Thread{id = strings.clone("t-ask", h), title = strings.clone("Ask chat", h), model_id = strings.clone("claude-opus-5-5", h), perm_mode = .Ask, group_idx = -1},
		Store_Thread{id = strings.clone("t-taint", h), title = strings.clone("Tainted chat", h), model_id = strings.clone("claude-opus-5-5", h), perm_mode = .Full, taint_source = strings.clone("whatsapp", h), group_idx = -1},
	)
	append(&d.events.config.sources, Event_Source{id = strings.clone("src-wa", h), name = strings.clone("whatsapp", h), kind = .WhatsApp, enabled = true})
	append(&d.events.config.routes, Event_Route{
		id = strings.clone("rt-wa", h), name = strings.clone("WA DMs", h), enabled = true,
		source_name = strings.clone("whatsapp", h), event_glob = strings.clone("message.dm", h),
		routing_mode = .Thread_Keyed, approval_policy = .Review_Before_Send, group_idx = -1,
		model_id = strings.clone("claude-opus-5-5", h),
	})
	defer {
		context.allocator = h
		for &th in d.state.threads do store_thread_destroy(&th)
		delete(d.state.threads)
		for &s in d.events.config.sources do event_source_destroy(&s)
		delete(d.events.config.sources)
		for &r in d.events.config.routes do event_route_destroy(&r)
		delete(d.events.config.routes)
		for &le in d.events.log_entries do event_log_entry_destroy(&le)
		delete(d.events.log_entries)
		g_mcpx_ask_test_app = false
	}

	g_mcpx_ask_test_app = true
	mcpx_boot(dir)

	op :: proc(d: ^Daemon, line: string) {
		v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		o := v.(json.Object)
		_ = mcpx_daemon_handle_op(d, -1, json_obj_str(o, "op"), o)
	}

	// 1. Add WhatsApp preset; before pairing, tools/list must report sign-in needed.
	op(&d, `{"op":"mcpx_upsert","server":{"preset":"whatsapp"}}`)
	sync.mutex_lock(&g_mcpx.mu)
	wa_id := strings.clone(g_mcpx.cfg.servers[0].id, context.temp_allocator)
	sync.mutex_unlock(&g_mcpx.mu)

	_, r_unpaired := mcpx_rpc("t-full", "whatsapp", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	testing.expect(t, strings.contains(r_unpaired, "needs a sign-in"), r_unpaired)

	// 2. Pair via fake `diri-whatsapp pair`: verify QR state appears and finishes paired.
	op(&d, fmt.tprintf(`{{"op":"mcpx_signin","id":"%s"}}`, wa_id))
	saw_qr := false
	paired := false
	for _ in 0 ..< 80 {
		ev := mcpx_state_event()
		if strings.contains(ev, "2@e2e-test-qr-code") do saw_qr = true
		if whatsapp_is_paired(dir, wa_id) && !strings.contains(ev, `"qr":`) {
			paired = true
			break
		}
		time.sleep(25 * time.Millisecond)
	}
	testing.expect(t, saw_qr, "pairing should emit QR payload into mcpx state event")
	testing.expect(t, paired, "pairing should write paired.json and clear active QR")

	// 3. Read tool runs cleanly without prompting even in Ask mode.
	_, r_read := mcpx_rpc("t-ask", "whatsapp", `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_messages","arguments":{"query":"hi","emit_live":true}}}`)
	testing.expect(t, strings.contains(r_read, `"isError":false`), r_read)

	// Drain live incoming WhatsApp event into Events engine.
	for _ in 0 ..< 20 {
		mcpx_daemon_tick(&d)
		if len(d.events.log_entries) > 0 do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, len(d.events.log_entries) > 0, "live WhatsApp event should reach events log")
	if len(d.events.log_entries) > 0 {
		testing.expect_value(t, d.events.log_entries[0].provider, "whatsapp")
		testing.expect_value(t, d.events.log_entries[0].event_type, "message.dm")
	}

	// Helper to run mcpx_rpc on a worker thread while the test drives mcpx_daemon_tick.
	Rpc_Call :: struct {
		session, body, reply: string,
		done:                 bool,
	}
	run_rpc := proc(rc: ^Rpc_Call) {
		context = runtime.default_context()
		_, r := mcpx_rpc(rc.session, "whatsapp", rc.body)
		rc.reply = strings.clone(r)
		sync.atomic_store(&rc.done, true)
		free_all(context.temp_allocator)
	}

	// 4. Untainted Full access sends directly without any ask dialog.
	rc_full := Rpc_Call{session = "t-full", body = `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"send_message","arguments":{"recipient":"Alex","text":"direct hi"}}}`}
	th1 := thread.create_and_start_with_poly_data(&rc_full, run_rpc)
	for _ in 0 ..< 80 {
		mcpx_daemon_tick(&d)
		if sync.atomic_load(&rc_full.done) do break
		time.sleep(15 * time.Millisecond)
	}
	thread.join(th1); thread.destroy(th1)
	defer delete(rc_full.reply, h)
	testing.expect(t, strings.contains(rc_full.reply, `"isError":false`) && len(g_mcpx_asks) == 0, rc_full.reply)

	// 5. Ask mode pauses for Send/Cancel; denying blocks the send.
	rc_deny := Rpc_Call{session = "t-ask", body = `{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"send_message","arguments":{"recipient":"Alex","text":"blocked hi"}}}`}
	th2 := thread.create_and_start_with_poly_data(&rc_deny, run_rpc)
	for _ in 0 ..< 80 {
		mcpx_daemon_tick(&d)
		if len(g_mcpx_asks) > 0 {
			aid := strings.clone(g_mcpx_asks[0].id, context.temp_allocator)
			testing.expect_value(t, g_mcpx_asks[0].kind, "whatsapp_send")
			testing.expect_value(t, g_mcpx_asks[0].name, "Alex")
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

	// 6. Tainted Full-access session STILL asks; approving delivers the message.
	rc_allow := Rpc_Call{session = "t-taint", body = `{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"send_message","arguments":{"recipient":"Alex","text":"approved hi"}}}`}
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
	testing.expect(t, strings.contains(rc_allow.reply, `"isError":false`) && strings.contains(rc_allow.reply, "approved hi"), rc_allow.reply)

	// 7. Sign out invokes logout and clears paired.json.
	op(&d, fmt.tprintf(`{{"op":"mcpx_signout","id":"%s"}}`, wa_id))
	logged_out := false
	for _ in 0 ..< 80 {
		if !whatsapp_is_paired(dir, wa_id) && os.exists(fmt.tprintf("%s/logout.ran", whatsapp_data_dir(dir, wa_id))) {
			logged_out = true
			break
		}
		time.sleep(25 * time.Millisecond)
	}
	testing.expect(t, logged_out, "mcpx_signout should invoke logout and clear paired.json")
}
}

