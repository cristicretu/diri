package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// DETERMINISTIC ZERO-LEAK UNIT TESTS FOR `cua_watch` REACTIVE UI ENGINE
// ═════════════════════════════════════════════════════════════════════════════

@(private = "file")
watch_test_set_mock_nodes :: proc(reg: ^Surface_Registry, sid: string, nodes: []Ui_Node) {
	for &m in reg.mocks {
		if m.info.id != sid do continue
		for n in m.nodes {
			delete(n.label)
			delete(n.value)
		}
		clear(&m.nodes)
		for n in nodes {
			append(&m.nodes, Ui_Node{
				role      = n.role,
				flags     = n.flags,
				bounds    = n.bounds,
				label     = strings.clone(n.label),
				value     = strings.clone(n.value),
				native_id = n.native_id,
			})
		}
		return
	}
}

@(test)
test_watch_semantic_chat_noise_filtering :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	noise_samples := [?]string{
		"Alex is typing...",
		"typing...",
		"typing…",
		"•••",
		"...",
		"14:48",
		"9:05 AM",
		"2m ago",
		"1m",
		"45s ago",
		"Just now",
		"Arriving in 12 min",
		"Courier 4 min away",
		"Sending...",
		"Delivered",
		"Seen",
		"Delivered 14:48",
		"98%",
		"5G",
	}
	for s in noise_samples {
		testing.expect(t, watch_is_noise_line(s, true, nil), fmt.tprintf("expected chat noise to be ignored: %q", s))
	}

	real_samples := [?]string{
		"Alex: Refund approved: €24.50 (Ref #RF-84920)",
		"Hey! Can you check the invoice?",
		"Order #4812 arrived cold",
		"Yes, please issue a full refund",
		"Bug in checkout flow on Safari",
	}
	for s in real_samples {
		testing.expect(t, !watch_is_noise_line(s, true, nil), fmt.tprintf("real message must NOT be filtered: %q", s))
	}

	// Custom ignore patterns work even when chat preset is disabled
	custom := [?]string{"promo:", "sponsored"}
	testing.expect(t, watch_is_noise_line("Promo: 20% off tonight!", false, custom[:]))
	testing.expect(t, watch_is_noise_line("Sponsored ad", false, custom[:]))
	testing.expect(t, !watch_is_noise_line("Real alert", false, custom[:]))

	// End-to-end line filter + diff produces 0 added lines when only noise arrives
	base := [?]string{"Support: How can I help?"}
	noisy_frame := [?]string{
		"Support: How can I help?",
		"Alex is typing...",
		"•••",
		"14:48",
		"2m ago",
		"Arriving in 12 min",
		"Sending...",
	}
	clean, ignored := watch_filter_lines(noisy_frame[:], true, nil, context.temp_allocator)
	testing.expect_value(t, len(clean), 1)
	testing.expect_value(t, ignored, 6)
	added := watch_compute_added_lines(base[:], clean[:], false, context.temp_allocator)
	testing.expect_value(t, len(added), 0)
}

@(test)
test_watch_ocr_jitter_tolerance_and_exact_added_lines :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Classic OCR confusables & 1-char wobble on >=6 char strings -> tolerated (0 false wakeups)
	testing.expect(t, watch_ocr_fuzzy_equal("8usines$", "Business"), "8/B and $/S confusables must match")
	testing.expect(t, watch_ocr_fuzzy_equal("0rder conf1rmed", "Order confirmed"), "0/O and 1/i confusables must match")
	testing.expect(t, watch_ocr_fuzzy_equal("Speclalist Alex", "Specialist Alex"), "l/i confusable must match")
	testing.expect(t, watch_ocr_fuzzy_equal("Hello world!", "Hello warld!"), "1-char wobble on >=6 char string must match")

	// Distinct numeric/price/ID changes must NOT be swallowed as OCR jitter!
	testing.expect(t, !watch_ocr_fuzzy_equal("Refund: €24.50", "Refund: €25.50"), "distinct digit price change must trigger")
	testing.expect(t, !watch_ocr_fuzzy_equal("Ref #RF-84920", "Ref #RF-84921"), "distinct digit ref change must trigger")

	// Diff against baseline with OCR wobble yields 0 added lines; real new line yields exact added_lines
	base := [?]string{
		"Business support chat",
		"Order confirmed for 14:30",
	}
	wobbled := [?]string{
		"8usines$ support chat",
		"0rder conf1rmed for 14:30",
	}
	added_wobble := watch_compute_added_lines(base[:], wobbled[:], true, context.temp_allocator)
	testing.expect_value(t, len(added_wobble), 0)

	with_new := [?]string{
		"8usines$ support chat",
		"0rder conf1rmed for 14:30",
		"Alex: Refund approved: €24.50 (Ref #RF-84920)",
	}
	added_real := watch_compute_added_lines(base[:], with_new[:], true, context.temp_allocator)
	testing.expect_value(t, len(added_real), 1)
	testing.expect_value(t, added_real[0], "Alex: Refund approved: €24.50 (Ref #RF-84920)")
}

@(test)
test_watch_preset_roi_geometry_and_scoping :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Verify exact preset ROI geometry for mirrored iPhone
	chat_roi, chat_ok := watch_preset_mirror_roi(.Chat)
	testing.expect(t, chat_ok)
	testing.expect_value(t, chat_roi, Rect{x = 0.02, y = 0.09, w = 0.96, h = 0.77})

	bolt_roi, bolt_ok := watch_preset_mirror_roi(.Bolt_Food)
	testing.expect(t, bolt_ok)
	testing.expect_value(t, bolt_roi, Rect{x = 0.02, y = 0.34, w = 0.96, h = 0.52})

	// Verify ROI excludes status bar (y=0.03), top map ETA (y=0.20), and bottom composer (y=0.92),
	// while keeping real chat messages inside [0.34..0.86]
	reg: Surface_Registry
	sm: Session_Manager
	wr: Watch_Registry
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	watch_registry_init(&wr)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	defer watch_registry_destroy(&wr)

	ctx := Mcp_Context{reg = &reg, sm = &sm, watches = &wr}

	init_nodes := [?]Ui_Node{
		{role = .Static_Text, bounds = {0.10, 0.02, 0.20, 0.03}, label = "14:48"},
		{role = .Static_Text, bounds = {0.10, 0.20, 0.80, 0.08}, label = "Map: Courier on Main St"},
		{role = .Static_Text, bounds = {0.10, 0.50, 0.80, 0.05}, label = "Bot: Welcome to Bolt Food"},
		{role = .Text_Field,  bounds = {0.10, 0.92, 0.80, 0.05}, label = "Message composer"},
	}
	registry_add_mock(&reg, "mock:bolt_phone", .Mock_Surface, "Bolt Food", "app://boltfood", init_nodes[:])

	// Create watch with explicit bolt_food ROI + preset
	spec := Watch_Spec{
		surface   = strings.clone("mock:bolt_phone"),
		label     = strings.clone("bolt_food_support"),
		region    = Watch_Region{roi = bolt_roi, has_roi = true, preset = .Bolt_Food},
		trigger   = .New_Message,
		settle_ms = 0,
		poll_ms   = 50,
		mode      = .Stream,
	}
	wid, summary, err := watch_create(&ctx, &wr, spec)
	defer delete(wid)
	defer delete(summary)
	defer delete(err)
	testing.expect(t, len(err) == 0, err)
	testing.expect(t, strings.contains(summary, `"baseline_lines":1`), summary)

	// Mutate ONLY status bar clock + live map ETA + bottom composer -> MUST produce 0 events!
	outside_noise := [?]Ui_Node{
		{role = .Static_Text, bounds = {0.10, 0.02, 0.20, 0.03}, label = "14:49"},
		{role = .Static_Text, bounds = {0.10, 0.20, 0.80, 0.08}, label = "Map: Courier 3 min away on 5th Ave"},
		{role = .Static_Text, bounds = {0.10, 0.50, 0.80, 0.05}, label = "Bot: Welcome to Bolt Food"},
		{role = .Text_Field,  bounds = {0.10, 0.92, 0.80, 0.05}, label = "Drafting reply..."},
	}
	watch_test_set_mock_nodes(&reg, "mock:bolt_phone", outside_noise[:])
	evs0, _ := watch_poll(&ctx, &wr, nil)
	defer {
		for &e in evs0 do watch_event_destroy(&e)
		delete(evs0)
	}
	testing.expect_value(t, len(evs0), 0)

	// Add real agent message inside chat ROI -> MUST fire with ONLY that line!
	with_reply := [?]Ui_Node{
		{role = .Static_Text, bounds = {0.10, 0.02, 0.20, 0.03}, label = "14:50"},
		{role = .Static_Text, bounds = {0.10, 0.20, 0.80, 0.08}, label = "Map: Courier 2 min away"},
		{role = .Static_Text, bounds = {0.10, 0.50, 0.80, 0.05}, label = "Bot: Welcome to Bolt Food"},
		{role = .Static_Text, bounds = {0.10, 0.62, 0.80, 0.05}, label = "Alex: Refund approved: €24.50"},
		{role = .Text_Field,  bounds = {0.10, 0.92, 0.80, 0.05}, label = "Message composer"},
	}
	watch_test_set_mock_nodes(&reg, "mock:bolt_phone", with_reply[:])
	evs1, _ := watch_poll(&ctx, &wr, nil)
	defer {
		for &e in evs1 do watch_event_destroy(&e)
		delete(evs1)
	}
	testing.expect_value(t, len(evs1), 1)
	testing.expect_value(t, evs1[0].text, "Alex: Refund approved: €24.50")
	testing.expect_value(t, evs1[0].sender, "Alex")
}

@(test)
test_watch_multiplex_ring_buffer_debounce_and_jsonl_emission :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Configure temporary JSONL events file via env var
	tmp_events := fmt.tprintf("%s/diri-cua-watch-test-%d.jsonl", cua_tmp_dir(), time.time_to_unix_nano(time.now()))
	defer _ = os.remove(tmp_events)
	prev_env := os.get_env(WATCH_EVENTS_ENV, context.temp_allocator)
	_ = os.set_env(WATCH_EVENTS_ENV, tmp_events)
	defer {
		if len(prev_env) > 0 {
			_ = os.set_env(WATCH_EVENTS_ENV, prev_env)
		} else {
			_ = os.unset_env(WATCH_EVENTS_ENV)
		}
	}

	reg: Surface_Registry
	sm: Session_Manager
	wr: Watch_Registry
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	watch_registry_init(&wr)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	defer watch_registry_destroy(&wr)

	wr.now_ms_override = 1_700_000_000_000
	ctx := Mcp_Context{reg = &reg, sm = &sm, watches = &wr}

	n_a0 := [?]Ui_Node{{role = .Static_Text, bounds = {0.1, 0.2, 0.8, 0.05}, label = "Person A: Hey"}}
	n_b0 := [?]Ui_Node{{role = .Static_Text, bounds = {0.1, 0.2, 0.8, 0.05}, label = "#bugs: System nominal"}}
	registry_add_mock(&reg, "mock:person_a", .Mock_Surface, "Person A DM", "https://chat.local/a", n_a0[:])
	registry_add_mock(&reg, "mock:slack_bugs", .Mock_Surface, "Slack #bugs", "https://slack.local/bugs", n_b0[:])

	// Watch A with settle_ms=1000 & emit_event=true; Watch B with settle_ms=0 & emit_event=true
	wid_a, sum_a, err_a := watch_create(&ctx, &wr, Watch_Spec{
		surface    = strings.clone("mock:person_a"),
		label      = strings.clone("person_a_dm"),
		region     = Watch_Region{preset = .Chat},
		trigger    = .New_Message,
		settle_ms  = 1000,
		poll_ms    = 50,
		mode       = .Stream,
		emit_event = true,
	})
	defer delete(wid_a)
	defer delete(sum_a)
	defer delete(err_a)
	testing.expect(t, len(err_a) == 0, err_a)

	wid_b, sum_b, err_b := watch_create(&ctx, &wr, Watch_Spec{
		surface    = strings.clone("mock:slack_bugs"),
		label      = strings.clone("slack_bugs"),
		region     = Watch_Region{preset = .Slack},
		trigger    = .New_Message,
		settle_ms  = 0,
		poll_ms    = 50,
		mode       = .Stream,
		emit_event = true,
	})
	defer delete(wid_b)
	defer delete(sum_b)
	defer delete(err_b)
	testing.expect(t, len(err_b) == 0, err_b)

	// 1. Person A starts typing (noise only) -> 0 events!
	n_a_typing := [?]Ui_Node{
		{role = .Static_Text, bounds = {0.1, 0.2, 0.8, 0.05}, label = "Person A: Hey"},
		{role = .Static_Text, bounds = {0.1, 0.3, 0.8, 0.05}, label = "Person A is typing..."},
	}
	watch_test_set_mock_nodes(&reg, "mock:person_a", n_a_typing[:])
	evs_t, noise_t := watch_poll(&ctx, &wr, []string{wid_a})
	defer {
		for &e in evs_t do watch_event_destroy(&e)
		delete(evs_t)
	}
	testing.expect_value(t, len(evs_t), 0)
	testing.expect(t, noise_t >= 1, "typing noise must be counted")

	// 2. Real messages arrive on BOTH Watch A and Watch B simultaneously.
	//    Watch A requires 1000ms settle; Watch B fires immediately.
	n_a1 := [?]Ui_Node{
		{role = .Static_Text, bounds = {0.1, 0.2, 0.8, 0.05}, label = "Person A: Hey"},
		{role = .Static_Text, bounds = {0.1, 0.3, 0.8, 0.05}, label = "Person A: Can we move our call to 4pm?"},
	}
	n_b1 := [?]Ui_Node{
		{role = .Static_Text, bounds = {0.1, 0.2, 0.8, 0.05}, label = "#bugs: System nominal"},
		{role = .Static_Text, bounds = {0.1, 0.3, 0.8, 0.05}, label = "Maya: P0 checkout crash on Safari 18"},
	}
	watch_test_set_mock_nodes(&reg, "mock:person_a", n_a1[:])
	watch_test_set_mock_nodes(&reg, "mock:slack_bugs", n_b1[:])

	// First tick at t+100ms: Watch B fires immediately; Watch A starts settling (not fired yet).
	wr.now_ms_override = 1_700_000_000_100
	both_ids := [?]string{wid_a, wid_b}
	fired1, ev1, _, _, pending1, werr1 := watch_wait(&ctx, &wr, both_ids[:], 200)
	defer watch_event_destroy(&ev1)
	defer delete(werr1)
	testing.expect(t, len(werr1) == 0 && fired1, "multiplexed wait must wake on Watch B")
	testing.expect_value(t, ev1.watch_id, wid_b)
	testing.expect_value(t, ev1.label, "slack_bugs")
	testing.expect_value(t, pending1, 0)

	// Advance clock past Watch A's 1000ms settle window -> Watch A fires cleanly!
	wr.now_ms_override = 1_700_000_001_200
	// Also fire a SECOND message on Watch B at the same time to test ring preservation!
	n_b2 := [?]Ui_Node{
		{role = .Static_Text, bounds = {0.1, 0.2, 0.8, 0.05}, label = "#bugs: System nominal"},
		{role = .Static_Text, bounds = {0.1, 0.3, 0.8, 0.05}, label = "Maya: P0 checkout crash on Safari 18"},
		{role = .Static_Text, bounds = {0.1, 0.4, 0.8, 0.05}, label = "Ops: Rollback initiated"},
	}
	watch_test_set_mock_nodes(&reg, "mock:slack_bugs", n_b2[:])

	fired2, ev2, _, _, pending2, werr2 := watch_wait(&ctx, &wr, both_ids[:], 200)
	defer watch_event_destroy(&ev2)
	defer delete(werr2)
	testing.expect(t, len(werr2) == 0 && fired2, "Watch A must fire once settled")
	testing.expect_value(t, ev2.watch_id, wid_a)
	testing.expect_value(t, ev2.text, "Person A: Can we move our call to 4pm?")
	testing.expect_value(t, pending2, 1) // Watch B's second event is preserved in ring buffer!

	// Non-blocking poll drains Watch B's buffered event immediately (0 dropped events!)
	drained, _ := watch_poll(&ctx, &wr, both_ids[:])
	defer {
		for &e in drained do watch_event_destroy(&e)
		delete(drained)
	}
	testing.expect_value(t, len(drained), 1)
	testing.expect_value(t, drained[0].watch_id, wid_b)
	testing.expect_value(t, drained[0].text, "Ops: Rollback initiated")

	// Verify JSONL event file was atomically written with valid JSON lines & Diri route fields
	raw_bytes, rerr := os.read_entire_file_from_path(tmp_events, context.temp_allocator)
	testing.expect(t, rerr == nil && len(raw_bytes) > 0, "cua-events.jsonl must be written")
	lines := strings.split_lines(strings.trim_space(string(raw_bytes)), context.temp_allocator)
	testing.expect_value(t, len(lines), 3)
	for ln in lines {
		pv, perr := json.parse(transmute([]u8)ln, allocator = context.temp_allocator)
		testing.expect(t, perr == .None, "every JSONL line must be valid JSON")
		po := pv.(json.Object)
		testing.expect(t, len(jstr(po, "event")) > 0, "event field required")
		testing.expect(t, len(jstr(po, "text")) > 0, "text field required")
		testing.expect(t, len(jstr(po, "sender")) > 0, "sender field required")
		testing.expect(t, len(jstr(po, "channel")) > 0, "channel field required")
		testing.expect(t, len(jstr(po, "title")) > 0, "title field required")
		testing.expect(t, len(jstr(po, "url")) > 0, "url field required")
	}

	// Verify ring buffer overflow (push 70 events into cap 64 -> keeps newest 64, 0 memory leaks)
	w_ptr := wr.watches[0]
	for k := 0; k < 70; k += 1 {
		watch_ring_push(w_ptr, Watch_Event{
			event_type = strings.clone("new_message"),
			watch_id   = strings.clone(w_ptr.id),
			text       = fmt.aprintf("msg-%d", k),
		})
	}
	testing.expect_value(t, w_ptr.ring_count, WATCH_RING_CAP)
	oldest, ok_old := watch_ring_pop(w_ptr)
	defer watch_event_destroy(&oldest)
	testing.expect(t, ok_old)
	testing.expect_value(t, oldest.text, "msg-6")
}

@(test)
test_watch_mcp_schema_dispatch_and_reflex_parser :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	reg: Surface_Registry
	sm: Session_Manager
	wr: Watch_Registry
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	watch_registry_init(&wr)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	defer watch_registry_destroy(&wr)

	nodes := [?]Ui_Node{{role = .Static_Text, bounds = {0.1, 0.2, 0.8, 0.05}, label = "Welcome"}}
	registry_add_mock(&reg, "mock:chat", .Mock_Surface, "Support Chat", "https://support.local", nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm, watches = &wr}
	defer delete(ctx.last_surface)

	// 1. tools/list exposes cua_watch with valid JSON schema and short description (<= 400 chars)
	raw_list, has_list := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, context.temp_allocator)
	testing.expect(t, has_list)
	lv, lerr := json.parse(transmute([]u8)raw_list, allocator = context.temp_allocator)
	testing.expect(t, lerr == .None, "tools/list must be valid JSON")
	tools := lv.(json.Object)["result"].(json.Object)["tools"].(json.Array)
	found_watch := false
	for tv in tools {
		to := tv.(json.Object)
		if jstr(to, "name") == "cua_watch" {
			found_watch = true
			testing.expect(t, len(jstr(to, "description")) <= 400, "cua_watch description <= 400 chars")
		}
	}
	testing.expect(t, found_watch, "cua_watch must appear in tools/list")

	// 2. MCP create -> list -> poll -> remove -> clear roundtrip
	r_create, _ := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cua_watch","arguments":{"action":"create","surface":"mock:chat","label":"support","preset":"chat","settle_ms":0}}}`,
		context.temp_allocator,
	)
	testing.expect(t, strings.contains(r_create, `\"status\":\"watching\"`), r_create)
	testing.expect(t, strings.contains(r_create, `\"watch_id\":\"w_1\"`), r_create)

	r_list, _ := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cua_watch","arguments":{"action":"list"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, strings.contains(r_list, `\"count\":1`), r_list)

	// Trigger a message and test MCP poll
	nodes2 := [?]Ui_Node{
		{role = .Static_Text, bounds = {0.1, 0.2, 0.8, 0.05}, label = "Welcome"},
		{role = .Static_Text, bounds = {0.1, 0.3, 0.8, 0.05}, label = "Agent: Ticket resolved"},
	}
	watch_test_set_mock_nodes(&reg, "mock:chat", nodes2[:])
	r_poll, _ := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"cua_watch","arguments":{"action":"poll","watch_id":"w_1"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, strings.contains(r_poll, `\"count\":1`), r_poll)
	testing.expect(t, strings.contains(r_poll, `Ticket resolved`), r_poll)

	// Test cua_act op:"watch" parsing and script execution
	r_act_w, _ := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:chat","actions":[{"op":"watch","action":"list","as":"active_watches"}]}}}`,
		context.temp_allocator,
	)
	testing.expect(t, strings.contains(r_act_w, `\"executed\":1`), r_act_w)

	r_rem, _ := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"cua_watch","arguments":{"action":"remove","watch_id":"w_1"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, strings.contains(r_rem, `\"removed\":true`), r_rem)

	// 3. Reflex watch_roi response parser
	rjson := `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"changed":true,"hash":123456789,"elapsed_ms":0.35,"nodes":[{"label":"Alex: Refund issued","x":0.1,"y":0.5,"w":0.7,"h":0.05}]}}`
	rparsed := reflex_parse_watch_roi_resp(rjson, context.temp_allocator)
	testing.expect(t, rparsed.ok && rparsed.changed && rparsed.has_nodes)
	testing.expect_value(t, rparsed.hash, u64(123456789))
	testing.expect_value(t, len(rparsed.nodes), 1)
	testing.expect_value(t, rparsed.nodes[0].label, "Alex: Refund issued")
}
