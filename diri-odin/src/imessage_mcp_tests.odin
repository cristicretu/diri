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
test_imessage_preset_and_config_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	when ODIN_OS == .Darwin {
		p, ok := mcpx_preset("imessage")
		testing.expect(t, ok, "imessage preset exists on macOS")
		testing.expect_value(t, p.name, "iMessage")
		testing.expect_value(t, p.auth, Mcpx_Auth.None)
	} else {
		_, ok := mcpx_preset("imessage")
		testing.expect(t, !ok, "imessage preset hidden on non-macOS")
	}

	dir := fmt.tprintf("/tmp/diri-im-cfg-%d", os.get_pid())
	_ = os.remove_all(dir)
	defer _ = os.remove_all(dir)

	c := Mcpx_Config{}
	defer mcpx_config_destroy(&c)
	append(&c.servers, Mcpx_Server{
		id      = strings.clone("mim1"),
		name    = strings.clone("iMessage"),
		slug    = strings.clone("imessage"),
		preset  = strings.clone("imessage"),
		enabled = true,
		auth    = .None,
	})
	testing.expect(t, mcpx_is_local(&c.servers[0]), "imessage preset runs locally")
	testing.expect(t, mcpx_config_save(dir, &c))

	back: Mcpx_Config
	defer mcpx_config_destroy(&back)
	testing.expect(t, mcpx_config_load(dir, &back))
	testing.expect_value(t, len(back.servers), 1)
	testing.expect_value(t, back.servers[0].preset, "imessage")
	testing.expect_value(t, back.servers[0].auth, Mcpx_Auth.None)
}

@(test)
test_imessage_permission_mode_send_gating :: proc(t: ^testing.T) {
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
		taint_source = strings.clone("imessage"),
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

	testing.expect(t, !imessage_session_needs_approval(&d, "t-full"), "untainted Full access sends directly")
	testing.expect(t, imessage_session_needs_approval(&d, "t-tainted-full"), "tainted external event always asks")
	testing.expect(t, imessage_session_needs_approval(&d, "t-ask"), "Ask mode asks before sending")
	testing.expect(t, imessage_session_needs_approval(&d, "t-auto"), "Claude Auto mode asks before sending")
	testing.expect(t, imessage_session_needs_approval(&d, "unknown-session"), "unknown session asks by default")

	testing.expect(t, imessage_is_send_tool("send_message"))
	testing.expect(t, imessage_is_send_tool("send_file"))
	testing.expect(t, !imessage_is_send_tool("search_messages"))
	testing.expect(t, !imessage_is_send_tool("list_messages"))
	testing.expect(t, !imessage_is_send_tool("get_attachment"))
}

@(test)
test_imessage_ask_dialog_all_locales :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a_msg := Mcpx_Ask_Item{kind = "imessage_send", name = "Alex Rivera", to = "message", target = "See you at 7"}
	a_file := Mcpx_Ask_Item{kind = "imessage_send", name = "Alex Rivera", to = "file", target = "/tmp/roadmap.pdf"}

	testing.expect_value(t, mcpx_ask_title(.EN, &a_msg), `Send iMessage to "Alex Rivera"?`)
	testing.expect_value(t, mcpx_ask_title(.EN, &a_file), `Send file via iMessage to "Alex Rivera"?`)

	for loc in Locale {
		m := mcpx_ask_title(loc, &a_msg)
		f := mcpx_ask_title(loc, &a_file)
		testing.expect(t, strings.contains(m, "Alex Rivera") && strings.contains(m, "iMessage"), m)
		testing.expect(t, strings.contains(f, "Alex Rivera") && strings.contains(f, "iMessage"), f)
		nt, nb := mcpx_ask_notify_text(loc, "Claude", &a_msg)
		testing.expect(t, strings.contains(nt, "Claude") && strings.contains(nt, "iMessage"), nt)
		testing.expect_value(t, nb, "Alex Rivera")
	}
	nt_en, nb_en := mcpx_ask_notify_text(.EN, "Claude", &a_msg)
	testing.expect_value(t, nt_en, "Claude wants to send an iMessage")
	testing.expect_value(t, nb_en, "Alex Rivera")
}

@(test)
test_imessage_events_normalization :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	raw := `{"event_type":"message.dm","chat_id":"iMessage;-;+15550001111","chat_name":"Alex Rivera","sender_id":"+15550001111","sender_name":"Alex Rivera","message_id":"IM-99","text":"Can you send the deck?"}`
	ev := events_normalize_payload(.iMessage, "imessage", "", raw, 1700000000000, context.temp_allocator)
	testing.expect_value(t, ev.event_type, "message.dm")
	testing.expect_value(t, ev.channel, "iMessage;-;+15550001111")
	testing.expect_value(t, ev.sender, "Alex Rivera")
	testing.expect_value(t, ev.title, "Alex Rivera")
	testing.expect_value(t, ev.text, "Can you send the deck?")
	testing.expect_value(t, ev.thread_key, "imessage:iMessage;-;+15550001111")
	testing.expect_value(t, ev.reply_target, "iMessage;-;+15550001111")
	testing.expect_value(t, ev.reply_ref, "IM-99")
	testing.expect_value(t, events_trigger_words(nil, "imessage", "message.dm"), "someone messages you directly on iMessage")
	testing.expect_value(t, events_trigger_words(nil, "imessage", "message.group"), "a message arrives in an iMessage group")
}

when ODIN_OS == .Darwin {
@(test)
test_imessage_end_to_end_gateway_gating_and_events :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	mcpx_shutdown()
	defer {
		imessage_set_events_listening(false)
		mcpx_shutdown()
	}

	dir := fmt.tprintf("/tmp/diri-im-e2e-%d-%d", os.get_pid(), time.to_unix_nanoseconds(time.now()) % 100000)
	_ = os.remove_all(dir)
	wl_mkdir_all(dir)
	defer _ = os.remove_all(dir)

	fake_bin := fmt.tprintf("%s/fake-diri-imessage", dir)
	fake_py := `#!/usr/bin/env python3
import sys, os, json

sub = sys.argv[1] if len(sys.argv) > 1 else ""
has_emit_events = "--emit-events" in sys.argv

if sub == "status":
    print(json.dumps({"accessible": True, "error": ""}), flush=True)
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
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake-imessage", "version": "0.1"}}}), flush=True)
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
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": 'ambiguous recipient "Alex" matches 2 chats/contacts: Alex Rivera (iMessage;-;+15550001111), Alex Chen (iMessage;-;+15550002222); specify the exact chat_id'}}), flush=True)
            elif rec == "Alex Rivera" or rec == "iMessage;-;+15550001111":
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"id": "iMessage;-;+15550001111", "display_name": "Alex Rivera", "is_group": False}}), flush=True)
            elif ";" in rec or rec.startswith("+"):
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"id": rec, "display_name": rec, "is_group": ";+;" in rec}}), flush=True)
            else:
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": f'could not resolve iMessage recipient "{rec}"'}}), flush=True)
        elif method == "tools/call":
            p = req.get("params", {})
            name = p.get("name", "")
            args = p.get("arguments", {})
            if name == "search_messages" and args.get("emit_live"):
                print(json.dumps({"jsonrpc": "2.0", "method": "notifications/diri/imessage_event", "params": {
                    "event_type": "message.dm",
                    "chat_id": "iMessage;-;+15559990000",
                    "chat_name": "Sam Patel",
                    "sender_id": "+15559990000",
                    "sender_name": "Sam Patel",
                    "message_id": "IM-LIVE-1",
                    "text": "hey from live iMessage event"
                }}), flush=True)
            if name == "send_message" and args.get("text") == "TRIGGER_ERROR":
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": "Messages.app send failed: rate limit reached"}], "isError": True}}), flush=True)
                continue
            res = {"ok": True, "emit_events": has_emit_events, "tool": name, "args": args}
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": json.dumps(res)}], "isError": False}}), flush=True)
`
	testing.expect(t, os.write_entire_file(fake_bin, fake_py) == nil)
	_ = os.chmod(fake_bin, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	prev_env := os.get_env("DIRI_IMESSAGE_BIN", context.temp_allocator)
	os.set_env("DIRI_IMESSAGE_BIN", fake_bin)
	defer {
		if len(prev_env) > 0 do os.set_env("DIRI_IMESSAGE_BIN", prev_env)
		else do os.unset_env("DIRI_IMESSAGE_BIN")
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
		Store_Thread{id = strings.clone("t-taint", h), title = strings.clone("Tainted chat", h), model_id = strings.clone("claude-opus-5-5", h), perm_mode = .Full, taint_source = strings.clone("imessage", h), group_idx = -1},
	)
	append(&d.events.config.sources, Event_Source{id = strings.clone("src-im", h), name = strings.clone("imessage", h), kind = .iMessage, enabled = true})
	append(&d.events.config.routes, Event_Route{
		id = strings.clone("rt-im", h), name = strings.clone("iMessage DMs", h), enabled = true,
		source_name = strings.clone("imessage", h), event_glob = strings.clone("message.dm", h),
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
		for &pa in d.state.pending_approvals do pending_approval_destroy(&pa)
		delete(d.state.pending_approvals)
		g_mcpx_ask_test_app = false
	}

	g_mcpx_ask_test_app = true
	imessage_set_events_listening(true)
	mcpx_boot(dir)

	op :: proc(d: ^Daemon, line: string) {
		v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		o := v.(json.Object)
		_ = mcpx_daemon_handle_op(d, -1, json_obj_str(o, "op"), o)
	}

	// 1. Add iMessage preset; read tool works immediately without prompting & spawns with --emit-events.
	op(&d, `{"op":"mcpx_upsert","server":{"preset":"imessage"}}`)
	sync.mutex_lock(&g_mcpx.mu)
	im_id := strings.clone(g_mcpx.cfg.servers[0].id, context.temp_allocator)
	sync.mutex_unlock(&g_mcpx.mu)

	_, r_read := mcpx_rpc("t-ask", "imessage", `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_messages","arguments":{"query":"hi","emit_live":true}}}`)
	testing.expect(t, strings.contains(r_read, `"isError":false`) && strings.contains(r_read, `\"emit_events\": true`), r_read)

	// 2. Drain live incoming iMessage event and verify originating server_id is preserved in thread_key.
	for _ in 0 ..< 20 {
		mcpx_daemon_tick(&d)
		if len(d.events.log_entries) > 0 do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, len(d.events.log_entries) > 0, "live iMessage event should reach events log")
	if len(d.events.log_entries) > 0 {
		testing.expect_value(t, d.events.log_entries[0].provider, "imessage")
		testing.expect_value(t, d.events.log_entries[0].event_type, "message.dm")
		tidx := store_find_thread(&d.state, d.events.log_entries[0].thread_id)
		testing.expect(t, tidx >= 0, "event created a thread")
		if tidx >= 0 {
			testing.expect_value(t, d.state.threads[tidx].event_thread_key, fmt.tprintf("imessage:%s:iMessage;-;+15559990000", im_id))
		}
	}

	Rpc_Call :: struct {
		session, slug, body, reply: string,
		done:                       bool,
	}
	run_rpc := proc(rc: ^Rpc_Call) {
		context = runtime.default_context()
		_, r := mcpx_rpc(rc.session, len(rc.slug) > 0 ? rc.slug : "imessage", rc.body)
		rc.reply = strings.clone(r)
		sync.atomic_store(&rc.done, true)
		free_all(context.temp_allocator)
	}

	// 3a. Ambiguous recipient "Alex" is rejected BEFORE prompting, listing candidate IDs (direct RPC).
	_, r_ambig := mcpx_rpc("t-ask", "imessage", `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"send_message","arguments":{"recipient":"Alex","text":"hi"}}}`)
	testing.expect(t, strings.contains(r_ambig, `"isError":true`) && strings.contains(r_ambig, "iMessage;-;+15550001111") && strings.contains(r_ambig, "iMessage;-;+15550002222") && len(g_mcpx_asks) == 0, r_ambig)

	// 3b. Compact gateway `call_tool` (empty slug) ALSO enforces gating & rejects ambiguous recipients before prompting.
	_, r_compact := mcpx_rpc("t-ask", "", `{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"call_tool","arguments":{"server":"imessage","name":"send_message","arguments":{"recipient":"Alex","text":"hi"}}}}`)
	testing.expect(t, strings.contains(r_compact, `"isError":true`) && strings.contains(r_compact, "iMessage;-;+15550001111") && len(g_mcpx_asks) == 0, r_compact)

	// 4. Untainted Full access resolves "Alex Rivera" -> exact GUID and sends directly.
	rc_full := Rpc_Call{session = "t-full", body = `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"send_message","arguments":{"recipient":"Alex Rivera","text":"direct hi"}}}`}
	th1 := thread.create_and_start_with_poly_data(&rc_full, run_rpc)
	for _ in 0 ..< 80 {
		mcpx_daemon_tick(&d)
		if sync.atomic_load(&rc_full.done) do break
		time.sleep(15 * time.Millisecond)
	}
	thread.join(th1); thread.destroy(th1)
	defer delete(rc_full.reply, h)
	testing.expect(t, strings.contains(rc_full.reply, `"isError":false`) && strings.contains(rc_full.reply, "iMessage;-;+15550001111") && len(g_mcpx_asks) == 0, rc_full.reply)

	// 5. Ask mode on send_file pauses for Send/Cancel showing resolved Name (id) AND real file_path.
	rc_deny := Rpc_Call{session = "t-ask", body = `{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"send_file","arguments":{"recipient":"Alex Rivera","file_path":"/tmp/secret.key","caption":"check this"}}}`}
	th2 := thread.create_and_start_with_poly_data(&rc_deny, run_rpc)
	for _ in 0 ..< 80 {
		mcpx_daemon_tick(&d)
		if len(g_mcpx_asks) > 0 {
			aid := strings.clone(g_mcpx_asks[0].id, context.temp_allocator)
			testing.expect_value(t, g_mcpx_asks[0].kind, "imessage_send")
			testing.expect_value(t, g_mcpx_asks[0].to, "file")
			testing.expect_value(t, g_mcpx_asks[0].name, "Alex Rivera (iMessage;-;+15550001111)")
			testing.expect(t, strings.contains(g_mcpx_asks[0].target, "/tmp/secret.key"), g_mcpx_asks[0].target)
			testing.expect(t, strings.contains(g_mcpx_asks[0].target, "check this"), g_mcpx_asks[0].target)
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

	// 6. Tainted Full-access session STILL asks; approving delivers bound to exact resolved GUID.
	rc_allow := Rpc_Call{session = "t-taint", body = `{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"send_message","arguments":{"recipient":"Alex Rivera","text":"approved hi"}}}`}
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
	testing.expect(t, strings.contains(rc_allow.reply, `"isError":false`) && strings.contains(rc_allow.reply, "iMessage;-;+15550001111") && strings.contains(rc_allow.reply, "approved hi"), rc_allow.reply)

	// 7. Events outbound reply surfaces MCP tool isError=true as failed (status 502) with zero allocator mismatch.
	ok_err, st_err, msg_err := events_execute_outbound_reply(&d, im_id, .Imessage_Reply, "iMessage;-;+15559990000", "", "TRIGGER_ERROR")
	testing.expect(t, !ok_err && st_err == 502 && strings.contains(msg_err, "rate limit reached"), fmt.tprintf("ok=%v st=%d msg=%s", ok_err, st_err, msg_err))

	// 8. Multi-server Events routing: adding a second iMessage server fails closed when unspecified,
	//    and preserves originating server_id when replying from a thread created by server 2.
	op(&d, `{"op":"mcpx_upsert","server":{"preset":"imessage","name":"iMessage Work"}}`)
	sync.mutex_lock(&g_mcpx.mu)
	im2_id := strings.clone(g_mcpx.cfg.servers[1].id, context.temp_allocator)
	im2_slug := strings.clone(g_mcpx.cfg.servers[1].slug, context.temp_allocator)
	sync.mutex_unlock(&g_mcpx.mu)

	ok_ambig_ev, _, msg_ambig_ev := events_execute_outbound_reply(&d, "imessage", .Imessage_Reply, "iMessage;-;+15559990000", "", "hello")
	testing.expect(t, !ok_ambig_ev && strings.contains(msg_ambig_ev, "Multiple iMessage servers"), msg_ambig_ev)

	_, _ = mcpx_rpc("t-ask", im2_slug, `{"jsonrpc":"2.0","id":60,"method":"tools/call","params":{"name":"search_messages","arguments":{"query":"hi","emit_live":true}}}`)
	prev_logs := len(d.events.log_entries)
	for _ in 0 ..< 20 {
		mcpx_daemon_tick(&d)
		if len(d.events.log_entries) > prev_logs do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, len(d.events.log_entries) > prev_logs, "second iMessage server live event reached events log")
	if len(d.events.log_entries) > prev_logs {
		tid2 := d.events.log_entries[len(d.events.log_entries) - 1].thread_id
		{
			context.allocator = h
			_, _ = events_request_reply(&d, tid2, "imessage", .Imessage_Reply, "", "iMessage;-;+15559990000", "IM-LIVE-1", "reply from work")
		}
		testing.expect(t, len(d.state.pending_approvals) > 0, "reply queued for approval")
		if len(d.state.pending_approvals) > 0 {
			pa := d.state.pending_approvals[len(d.state.pending_approvals) - 1]
			testing.expect_value(t, pa.source_name, im2_id)
			ok_i2, st_i2, msg_i2 := events_execute_outbound_reply(&d, pa.source_name, .Imessage_Reply, pa.channel_or_url, pa.thread_ts_or_ref, pa.draft_text)
			testing.expect(t, ok_i2 && st_i2 == 200 && strings.contains(msg_i2, "reply from work"), fmt.tprintf("ok=%v st=%d msg=%s", ok_i2, st_i2, msg_i2))
		}
	}

	// 9. Removed server fail-closed: deleting im2 MUST fail closed instead of falling back to im1!
	op(&d, fmt.tprintf(`{{"op":"mcpx_delete","id":"%s"}}`, im2_id))
	ok_rem, _, msg_rem := events_execute_outbound_reply(&d, im2_id, .Imessage_Reply, "iMessage;-;+15559990000", "", "should not fall back to im1")
	testing.expect(t, !ok_rem && strings.contains(msg_rem, "removed or not found"), fmt.tprintf("ok=%v msg=%s", ok_rem, msg_rem))
}

@(test)
test_imessage_events_approval_card_shows_real_destination :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	h := runtime.heap_allocator()
	d: Daemon
	d.events.disable_spawn_in_tests = true
	d.state.threads = make([dynamic]Store_Thread, h)
	d.state.pending_approvals = make([dynamic]Pending_Approval, h)
	d.events.config.sources = make([dynamic]Event_Source, h)
	d.events.config.routes = make([dynamic]Event_Route, h)
	append(&d.state.threads, Store_Thread{
		id           = strings.clone("t-im-apr", h),
		title        = strings.clone("iMessage event thread", h),
		model_id     = strings.clone("claude-opus-5-5", h),
		tainted      = true,
		taint_source = strings.clone("imessage", h),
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
		_, _ = events_request_reply(&d, "t-im-apr", "imessage", .Imessage_Reply, "Team", "+15559990000", "", "Secret update")
	}
	testing.expect_value(t, len(d.state.pending_approvals), 1)
	if len(d.state.pending_approvals) == 1 {
		lbl := d.state.pending_approvals[0].target_label
		testing.expect(t, strings.contains(lbl, "+15559990000"), fmt.tprintf("approval target_label must include real destination, got %q", lbl))
		testing.expect(t, lbl != "Team", fmt.tprintf("approval target_label must not allow hiding recipient behind agent label, got %q", lbl))
	}
}

@(test)
test_imessage_missing_fda_marks_server_failed :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	mcpx_shutdown()
	defer mcpx_shutdown()

	dir := fmt.tprintf("/tmp/diri-im-fda-%d-%d", os.get_pid(), time.to_unix_nanoseconds(time.now()) % 100000)
	_ = os.remove_all(dir)
	wl_mkdir_all(dir)
	defer _ = os.remove_all(dir)

	// Subcase A: initialize fails with -32001 Full Disk Access error (mirrors diri-imessage mcp without FDA).
	fake_bin := fmt.tprintf("%s/fake-diri-imessage-fda", dir)
	fake_py := `#!/usr/bin/env python3
import sys, os, json

mode = os.environ.get("FAKE_FDA_MODE", "init")
fda_msg = "Grant Full Disk Access to Diri in System Settings → Privacy & Security → Full Disk Access, then restart Diri."

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    req = json.loads(raw)
    mid = req.get("id")
    method = req.get("method", "")
    if method == "initialize":
        if mode == "init":
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32001, "message": fda_msg}}), flush=True)
        else:
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake-imessage", "version": "0.1"}}}), flush=True)
    elif method == "tools/list":
        print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32001, "message": fda_msg}}), flush=True)
`
	testing.expect(t, os.write_entire_file(fake_bin, fake_py) == nil)
	_ = os.chmod(fake_bin, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	prev_env := os.get_env("DIRI_IMESSAGE_BIN", context.temp_allocator)
	prev_mode := os.get_env("FAKE_FDA_MODE", context.temp_allocator)
	os.set_env("DIRI_IMESSAGE_BIN", fake_bin)
	defer {
		if len(prev_env) > 0 do os.set_env("DIRI_IMESSAGE_BIN", prev_env)
		else do os.unset_env("DIRI_IMESSAGE_BIN")
		if len(prev_mode) > 0 do os.set_env("FAKE_FDA_MODE", prev_mode)
		else do os.unset_env("FAKE_FDA_MODE")
	}

	d: Daemon
	mcpx_boot(dir)
	v, _ := json.parse(transmute([]u8)string(`{"op":"mcpx_upsert","server":{"preset":"imessage"}}`), allocator = context.temp_allocator)
	_ = mcpx_daemon_handle_op(&d, -1, "mcpx_upsert", v.(json.Object))
	sync.mutex_lock(&g_mcpx.mu)
	im_id := strings.clone(g_mcpx.cfg.servers[0].id, context.temp_allocator)
	sync.mutex_unlock(&g_mcpx.mu)

	for mode in ([2]string{"init", "tools"}) {
		os.set_env("FAKE_FDA_MODE", mode)
		up := mcpx_up_for(im_id)
		mcpx_up_reset(up)
		_, err, detail := mcpx_up_tools(up)
		testing.expect(t, err != .None, fmt.tprintf("mode=%s expected error without FDA", mode))
		testing.expect(t, strings.contains(detail, "Full Disk Access"), fmt.tprintf("mode=%s detail=%q", mode, detail))
		st, err_str, tool_cnt := mcpx_up_status(up)
		testing.expect_value(t, st, Mcpx_Status.Failed)
		testing.expect_value(t, tool_cnt, 0)
		testing.expect(t, strings.contains(err_str, "Full Disk Access"), fmt.tprintf("mode=%s status err=%q", mode, err_str))
	}
}

@(test)
test_imessage_events_reload_spawns_with_emit_events :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	mcpx_shutdown()
	defer {
		imessage_set_events_listening(false)
		mcpx_shutdown()
	}

	dir := fmt.tprintf("/tmp/diri-im-reload-%d-%d", os.get_pid(), time.to_unix_nanoseconds(time.now()) % 100000)
	_ = os.remove_all(dir)
	wl_mkdir_all(dir)
	defer _ = os.remove_all(dir)

	fake_bin := fmt.tprintf("%s/fake-diri-imessage-reload", dir)
	// Strictly requires "--emit-events" in sys.argv to emit live events!
	fake_py := `#!/usr/bin/env python3
import sys, json

has_emit_events = "--emit-events" in sys.argv

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    req = json.loads(raw)
    mid = req.get("id")
    method = req.get("method", "")
    if method == "initialize":
        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake-imessage", "version": "0.1"}}}), flush=True)
    elif method == "tools/list":
        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"tools": [{"name": "search_messages", "description": "Search", "inputSchema": {"type": "object"}}]}}), flush=True)
    elif method == "tools/call":
        args = (req.get("params") or {}).get("arguments") or {}
        if has_emit_events and args.get("emit_live"):
            print(json.dumps({"jsonrpc": "2.0", "method": "notifications/diri/imessage_event", "params": {
                "event_type": "message.dm",
                "chat_id": "iMessage;-;+15551234567",
                "chat_name": "Reload Test",
                "sender_id": "+15551234567",
                "sender_name": "Reload Test",
                "message_id": "IM-RELOAD-1",
                "text": "arrived after reload"
            }}), flush=True)
        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": json.dumps({"emit_events": has_emit_events})}], "isError": False}}), flush=True)
`
	testing.expect(t, os.write_entire_file(fake_bin, fake_py) == nil)
	_ = os.chmod(fake_bin, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	prev_env := os.get_env("DIRI_IMESSAGE_BIN", context.temp_allocator)
	os.set_env("DIRI_IMESSAGE_BIN", fake_bin)
	defer {
		if len(prev_env) > 0 do os.set_env("DIRI_IMESSAGE_BIN", prev_env)
		else do os.unset_env("DIRI_IMESSAGE_BIN")
	}

	h := runtime.heap_allocator()
	d: Daemon
	d.events.disable_spawn_in_tests = false
	d.state.threads = make([dynamic]Store_Thread, h)
	d.events.config.sources = make([dynamic]Event_Source, h)
	d.events.config.routes = make([dynamic]Event_Route, h)
	d.events.log_entries = make([dynamic]Event_Log_Entry, h)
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
	}

	imessage_set_events_listening(false)
	mcpx_boot(dir)
	v, _ := json.parse(transmute([]u8)string(`{"op":"mcpx_upsert","server":{"preset":"imessage"}}`), allocator = context.temp_allocator)
	_ = mcpx_daemon_handle_op(&d, -1, "mcpx_upsert", v.(json.Object))
	sync.mutex_lock(&g_mcpx.mu)
	im_id := strings.clone(g_mcpx.cfg.servers[0].id, context.temp_allocator)
	sync.mutex_unlock(&g_mcpx.mu)

	// 1. Server starts WITHOUT --emit-events and reaches .Ready.
	_, r1 := mcpx_rpc("t-1", "imessage", `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_messages","arguments":{"emit_live":true}}}`)
	testing.expect(t, strings.contains(r1, `\"emit_events\": false`), r1)
	up := mcpx_up_for(im_id)
	st1, _, _ := mcpx_up_status(up)
	testing.expect_value(t, st1, Mcpx_Status.Ready)
	testing.expect(t, !mcpx_up_imessage_emit_events(up), "should not have --emit-events before Events is enabled")

	// 2. Enable iMessage Events source + route AFTER the server is already .Ready, then sync transports.
	append(&d.events.config.sources, Event_Source{id = strings.clone("src-im", h), name = strings.clone("imessage", h), kind = .iMessage, enabled = true})
	append(&d.events.config.routes, Event_Route{
		id = strings.clone("rt-im", h), name = strings.clone("iMessage DMs", h), enabled = true,
		source_name = strings.clone("imessage", h), event_glob = strings.clone("message.dm", h),
		routing_mode = .Thread_Keyed, approval_policy = .Review_Before_Send, group_idx = -1,
		model_id = strings.clone("claude-opus-5-5", h),
	})
	events_sync_lazy_transports(&d.events)

	// 3. Wait for async respawn to reach .Ready WITH --emit-events.
	reloaded := false
	for _ in 0 ..< 80 {
		st2, _, _ := mcpx_up_status(up)
		if st2 == .Ready && mcpx_up_imessage_emit_events(up) {
			reloaded = true
			break
		}
		time.sleep(25 * time.Millisecond)
	}
	testing.expect(t, reloaded, "iMessage helper should reset and respawn with --emit-events when Events is enabled")

	// 4. Live event now emits ONLY because the respawned helper received --emit-events!
	d.events.disable_spawn_in_tests = true
	_, r2 := mcpx_rpc("t-1", "imessage", `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_messages","arguments":{"emit_live":true}}}`)
	testing.expect(t, strings.contains(r2, `\"emit_events\": true`), r2)
	for _ in 0 ..< 30 {
		mcpx_daemon_tick(&d)
		if len(d.events.log_entries) > 0 do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, len(d.events.log_entries) > 0, "live event emitted after --emit-events reload should reach events log")
}
}
