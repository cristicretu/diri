package cua

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_decide_locked_input_exhaustive_matrix :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ops := [?]Locked_Input_Op{.Type, .Fill, .Key, .Pointer, .Ax_Semantic}
	sibs := [?]int{-1, 0, 1, 3}
	checked := 0

	for locked in ([?]bool{false, true}) {
		for opt_in in ([?]bool{false, true}) {
			for op in ops {
				for has_elem in ([?]bool{false, true}) {
					for onscreen in ([?]bool{false, true}) {
						for sc in sibs {
							checked += 1
							d := decide_locked_input(locked, opt_in, op, has_elem, onscreen, sc)

							if !locked {
								testing.expectf(t, d.allow && !d.keys_only && d.reason_code == .None,
									"unlocked must always allow normal path: case (%v,%v,%v,%v,%v,%d) got %v",
									locked, opt_in, op, has_elem, onscreen, sc, d)
								continue
							}

							if !opt_in {
								testing.expectf(t, !d.allow && !d.keys_only && d.reason_code == .Screen_Locked && d.reason_code_str == "screen_locked",
									"locked without opt_in must refuse screen_locked: case (%v,%v,%v,%v,%v,%d) got %v",
									locked, opt_in, op, has_elem, onscreen, sc, d)
								continue
							}

							is_key_op := op == .Type || op == .Fill || op == .Key
							if !is_key_op || has_elem || !onscreen || sc < 0 {
								testing.expectf(t, !d.allow && !d.keys_only && d.reason_code == .Screen_Locked && d.reason_code_str == "screen_locked",
									"locked ineligible op/target/offscreen must refuse screen_locked: case (%v,%v,%v,%v,%v,%d) got %v",
									locked, opt_in, op, has_elem, onscreen, sc, d)
								continue
							}

							if sc > 0 {
								testing.expectf(t, !d.allow && !d.keys_only && d.reason_code == .Same_Pid_Keyboard_Ambiguity && d.reason_code_str == "same_pid_keyboard_ambiguity",
									"locked same-PID siblings must refuse same_pid_keyboard_ambiguity: case (%v,%v,%v,%v,%v,%d) got %v",
									locked, opt_in, op, has_elem, onscreen, sc, d)
								continue
							}

							// Sole allowed locked transition: locked && opt_in && key/type/fill && !has_elem && onscreen && sc == 0.
							testing.expectf(t, d.allow && d.keys_only && d.reason_code == .None && len(d.reason_code_str) == 0,
								"single-window unaddressed key/type/fill must allow keys_only: case (%v,%v,%v,%v,%v,%d) got %v",
								locked, opt_in, op, has_elem, onscreen, sc, d)
						}
					}
				}
			}
		}
	}
	testing.expect_value(t, checked, 320)
}

@(test)
test_decide_locked_input_continue_transitions :: proc(t: ^testing.T) {
	ok := decide_locked_input_continue({locked = true, target_onscreen = true, sibling_count = 0})
	testing.expect(t, ok.allow && ok.keys_only && ok.reason_code == .None)

	unlocked := decide_locked_input_continue({locked = false, target_onscreen = true, sibling_count = 0})
	testing.expect(t, !unlocked.allow && unlocked.reason_code == .Unlocked_Mid_Input && unlocked.reason_code_str == "screen_locked")

	offscreen := decide_locked_input_continue({locked = true, target_onscreen = false, sibling_count = 0})
	testing.expect(t, !offscreen.allow && offscreen.reason_code == .Screen_Locked && offscreen.reason_code_str == "screen_locked")

	unknown := decide_locked_input_continue({locked = true, target_onscreen = true, sibling_count = -1})
	testing.expect(t, !unknown.allow && unknown.reason_code == .Screen_Locked && unknown.reason_code_str == "screen_locked")

	sib := decide_locked_input_continue({locked = true, target_onscreen = true, sibling_count = 1})
	testing.expect(t, !sib.allow && sib.reason_code == .Same_Pid_Keyboard_Ambiguity && sib.reason_code_str == "same_pid_keyboard_ambiguity")
}

@(test)
test_locked_input_chunking_utf8_and_crlf :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	src := "Hello 世界 🚀 line1\r\nline2 café — résumé 1234567890abcdef"
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	chunks := 0
	rest := src
	for len(rest) > 0 {
		ch: string
		ch, rest = locked_input_next_chunk(rest, 16)
		testing.expect(t, len(ch) > 0, "chunk must make progress")
		// Never end a chunk with a dangling '\r' when next byte is '\n'.
		if ch[len(ch) - 1] == '\r' && len(rest) > 0 {
			testing.expect(t, rest[0] != '\n', "CRLF must never be split across chunks")
		}
		strings.write_string(&sb, ch)
		chunks += 1
	}
	testing.expect(t, chunks >= 3, "long input must split into multiple chunks")
	testing.expect_value(t, strings.to_string(sb), src)
}

@(private = "file")
Locked_Test_Harness :: struct {
	states:       []Locked_Input_Window_State,
	probe_idx:    int,
	sent_chunks:  [dynamic]string,
	sent_keys:    [dynamic]string,
	sent_mods:    [dynamic]u8,
	force_key_rc: i32,
	force_txt_rc: i32,
}

@(private = "file")
locked_harness_probe :: proc(pid: i32, window_id: u32, ud: rawptr) -> Locked_Input_Window_State {
	_ = pid
	_ = window_id
	h := (^Locked_Test_Harness)(ud)
	if len(h.states) == 0 do return {}
	idx := h.probe_idx
	if idx >= len(h.states) do idx = len(h.states) - 1
	h.probe_idx += 1
	return h.states[idx]
}

@(private = "file")
locked_harness_send_key :: proc(pid: i32, window_id: u32, key: string, mods: u8, phys_keys: bool, ud: rawptr) -> (i32, string) {
	_ = pid
	_ = window_id
	_ = phys_keys
	h := (^Locked_Test_Harness)(ud)
	if h.force_key_rc != CUA_LOCKED_DELIVER_OK do return h.force_key_rc, ""
	append(&h.sent_keys, strings.clone(key, context.temp_allocator))
	append(&h.sent_mods, mods)
	return CUA_LOCKED_DELIVER_OK, "test_locked_key"
}

@(private = "file")
locked_harness_send_text :: proc(pid: i32, window_id: u32, chunk: string, phys_keys: bool, ud: rawptr) -> (i32, string) {
	_ = pid
	_ = window_id
	_ = phys_keys
	h := (^Locked_Test_Harness)(ud)
	if h.force_txt_rc != CUA_LOCKED_DELIVER_OK do return h.force_txt_rc, ""
	append(&h.sent_chunks, strings.clone(chunk, context.temp_allocator))
	return CUA_LOCKED_DELIVER_OK, "test_locked_text"
}

@(test)
test_locked_input_mid_chunk_abort_and_no_secret_leak :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "TOP-SECRET-TOKEN-99182-ABCDEFGHIJKLMNOPQRSTUVWXYZ"

	// 1. Unlock mid-chunk: chunk 1 succeeds, chunk 2 sees unlocked -> aborts BEFORE chunk 2 & before submit Enter.
	{
		states := [?]Locked_Input_Window_State{
			{locked = true, target_onscreen = true, sibling_count = 0},
			{locked = false, target_onscreen = true, sibling_count = 0},
		}
		h := Locked_Test_Harness{
			states      = states[:],
			sent_chunks = make([dynamic]string, 0, 4, context.temp_allocator),
			sent_keys   = make([dynamic]string, 0, 4, context.temp_allocator),
			sent_mods   = make([dynamic]u8, 0, 4, context.temp_allocator),
		}
		hooks := Locked_Input_Hooks{
			active    = true,
			userdata  = &h,
			probe     = locked_harness_probe,
			send_key  = locked_harness_send_key,
			send_text = locked_harness_send_text,
		}
		res := locked_input_deliver_fill(4242, 9001, Act_Fill{text = secret, mode = .Insert, submit = true, locked_input = true}, false, &hooks)
		testing.expect(t, !res.ok && res.aborted, "unlock mid-chunk must abort")
		testing.expect_value(t, res.reason_code, Locked_Input_Reason.Unlocked_Mid_Input)
		testing.expect_value(t, res.chunks_sent, 1)
		testing.expect_value(t, len(h.sent_chunks), 1)
		testing.expect_value(t, len(h.sent_keys), 0)
		testing.expect(t, strings.contains(res.err, "screen_locked"), "abort error must carry screen_locked")
		testing.expect(t, !strings.contains(res.err, "TOP-SECRET"), "abort error must never leak typed text")
	}

	// 2. Sibling window appears mid-chunk -> aborts cleanly with same_pid_keyboard_ambiguity.
	{
		states := [?]Locked_Input_Window_State{
			{locked = true, target_onscreen = true, sibling_count = 0},
			{locked = true, target_onscreen = true, sibling_count = 1},
		}
		h := Locked_Test_Harness{
			states      = states[:],
			sent_chunks = make([dynamic]string, 0, 4, context.temp_allocator),
			sent_keys   = make([dynamic]string, 0, 4, context.temp_allocator),
			sent_mods   = make([dynamic]u8, 0, 4, context.temp_allocator),
		}
		hooks := Locked_Input_Hooks{
			active    = true,
			userdata  = &h,
			probe     = locked_harness_probe,
			send_key  = locked_harness_send_key,
			send_text = locked_harness_send_text,
		}
		res := locked_input_deliver_fill(4242, 9001, Act_Fill{text = secret, mode = .Insert, submit = true, locked_input = true}, false, &hooks)
		testing.expect(t, !res.ok && res.aborted, "sibling appearance mid-chunk must abort")
		testing.expect_value(t, res.reason_code, Locked_Input_Reason.Same_Pid_Keyboard_Ambiguity)
		testing.expect_value(t, res.chunks_sent, 1)
		testing.expect_value(t, len(h.sent_keys), 0)
		testing.expect(t, strings.contains(res.err, "same_pid_keyboard_ambiguity"))
		testing.expect(t, !strings.contains(res.err, "TOP-SECRET"), "sibling abort must never leak typed text")
	}

	// 3. Target leaves on-screen mid-chunk -> aborts cleanly with screen_locked.
	{
		states := [?]Locked_Input_Window_State{
			{locked = true, target_onscreen = true, sibling_count = 0},
			{locked = true, target_onscreen = false, sibling_count = 0},
		}
		h := Locked_Test_Harness{
			states      = states[:],
			sent_chunks = make([dynamic]string, 0, 4, context.temp_allocator),
			sent_keys   = make([dynamic]string, 0, 4, context.temp_allocator),
			sent_mods   = make([dynamic]u8, 0, 4, context.temp_allocator),
		}
		hooks := Locked_Input_Hooks{
			active    = true,
			userdata  = &h,
			probe     = locked_harness_probe,
			send_key  = locked_harness_send_key,
			send_text = locked_harness_send_text,
		}
		res := locked_input_deliver_fill(4242, 9001, Act_Fill{text = secret, mode = .Insert, submit = false, locked_input = true}, false, &hooks)
		testing.expect(t, !res.ok && res.aborted)
		testing.expect_value(t, res.reason_code, Locked_Input_Reason.Screen_Locked)
		testing.expect_value(t, res.chunks_sent, 1)
	}

	// 4. Single on-screen window stays locked: fill (.Replace) delivers Cmd+A, Backspace, all chunks, and submit Enter.
	{
		states := [?]Locked_Input_Window_State{
			{locked = true, target_onscreen = true, sibling_count = 0},
		}
		h := Locked_Test_Harness{
			states      = states[:],
			sent_chunks = make([dynamic]string, 0, 8, context.temp_allocator),
			sent_keys   = make([dynamic]string, 0, 4, context.temp_allocator),
			sent_mods   = make([dynamic]u8, 0, 4, context.temp_allocator),
		}
		hooks := Locked_Input_Hooks{
			active    = true,
			userdata  = &h,
			probe     = locked_harness_probe,
			send_key  = locked_harness_send_key,
			send_text = locked_harness_send_text,
		}
		res := locked_input_deliver_fill(4242, 9001, Act_Fill{text = secret, mode = .Replace, submit = true, locked_input = true}, false, &hooks)
		testing.expect(t, res.ok && !res.aborted)
		testing.expect(t, res.chunks_sent >= 3, "all chunks must be sent")
		testing.expect_value(t, len(h.sent_keys), 3) // Cmd+A, Backspace, Enter
		testing.expect_value(t, h.sent_keys[0], "a")
		testing.expect_value(t, h.sent_mods[0], u8(8))
		testing.expect_value(t, h.sent_keys[1], "Backspace")
		testing.expect_value(t, h.sent_keys[2], "Enter")
		rebuilt := strings.join(h.sent_chunks[:], "", context.temp_allocator)
		testing.expect_value(t, rebuilt, secret)
	}

	// 5. C shim abort return codes map cleanly to structured Odin decisions.
	d_u := locked_input_rc_to_decision(CUA_LOCKED_DELIVER_UNLOCKED_ABORT)
	testing.expect(t, !d_u.allow && d_u.reason_code == .Unlocked_Mid_Input && d_u.reason_code_str == "screen_locked")
	d_s := locked_input_rc_to_decision(CUA_LOCKED_DELIVER_SIBLING_ABORT)
	testing.expect(t, !d_s.allow && d_s.reason_code == .Same_Pid_Keyboard_Ambiguity && d_s.reason_code_str == "same_pid_keyboard_ambiguity")
	d_o := locked_input_rc_to_decision(CUA_LOCKED_DELIVER_OFFSCREEN_ABORT)
	testing.expect(t, !d_o.allow && d_o.reason_code == .Screen_Locked && d_o.reason_code_str == "screen_locked")
}

@(test)
test_locked_input_mcp_cua_act_end_to_end :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	prev_hooks := g_locked_input_test_hooks
	defer { g_locked_input_test_hooks = prev_hooks }

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [2]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focused}, bounds = {0.1, 0.2, 0.8, 0.5}, label = "Editor", value = "initial", native_id = 501},
		{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.8, 0.2, 0.08}, label = "Send", native_id = 502},
	}
	registry_add_mock(&reg, "mock:notes", .Mock_Surface, "Untitled", "TextEdit", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm}

	// 1. tools/list advertises locked_input on cua_act (top-level & per-action).
	list_resp, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}`)
	defer delete(list_resp)
	testing.expect(t, strings.contains(list_resp, `"locked_input"`), "tools/list must expose locked_input")

	// Helper to arm probe state.
	h := Locked_Test_Harness{
		sent_chunks = make([dynamic]string, 0, 8, context.temp_allocator),
		sent_keys   = make([dynamic]string, 0, 8, context.temp_allocator),
		sent_mods   = make([dynamic]u8, 0, 8, context.temp_allocator),
	}
	arm :: proc(h: ^Locked_Test_Harness, states: []Locked_Input_Window_State) {
		h.states = states
		h.probe_idx = 0
		clear(&h.sent_chunks)
		clear(&h.sent_keys)
		clear(&h.sent_mods)
		g_locked_input_test_hooks = Locked_Input_Hooks{
			active    = true,
			userdata  = h,
			probe     = locked_harness_probe,
			send_key  = locked_harness_send_key,
			send_text = locked_harness_send_text,
		}
	}

	single_locked := [?]Locked_Input_Window_State{{locked = true, target_onscreen = true, sibling_count = 0}}
	sib_locked    := [?]Locked_Input_Window_State{{locked = true, target_onscreen = true, sibling_count = 2}}
	off_locked    := [?]Locked_Input_Window_State{{locked = true, target_onscreen = false, sibling_count = 0}}

	// 2. Locked without opt-in -> refused with screen_locked; 0 keys/chunks sent; 0 mock mutations.
	arm(&h, single_locked[:])
	r_no_opt, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","actions":[{"op":"type","text":"SECRET-NO-OPT"}]}}}`)
	defer delete(r_no_opt)
	testing.expectf(t, strings.contains(r_no_opt, "screen_locked"), "expected screen_locked, got: %s", r_no_opt)
	testing.expect(t, !strings.contains(r_no_opt, "SECRET-NO-OPT"), "error must not leak typed text")
	testing.expect_value(t, len(h.sent_chunks), 0)
	if m := registry_find_mock(&reg, "mock:notes"); m != nil {
		testing.expect_value(t, m.action_cnt, 0)
	}

	// 3. Locked + top-level locked_input:true + unaddressed type & key -> keys-only allow; AX readback skipped; no secret leak.
	arm(&h, single_locked[:])
	r_allow, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"type","text":"SECRET-LOCKED-MSG"},{"op":"key","key":"Enter"}]}}}`)
	defer delete(r_allow)
	testing.expectf(t, !strings.contains(r_allow, `"isError":true`), "expected allow on single locked window, got: %s", r_allow)
	testing.expect(t, strings.contains(r_allow, "AX readback skipped"), "locked delivery must skip AX readback")
	testing.expect(t, !strings.contains(r_allow, "SECRET-LOCKED-MSG"), "response must never echo typed secret")
	testing.expect_value(t, strings.join(h.sent_chunks[:], "", context.temp_allocator), "SECRET-LOCKED-MSG")
	testing.expect_value(t, len(h.sent_keys), 1)
	testing.expect_value(t, h.sent_keys[0], "Enter")
	if m := registry_find_mock(&reg, "mock:notes"); m != nil {
		testing.expect_value(t, m.action_cnt, 0) // Strict keys-only bypassed mock AX value mutation!
	}

	// 4. Per-action locked_input:true works without top-level; explicit per-action locked_input:false overrides top-level true.
	arm(&h, single_locked[:])
	r_per, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","actions":[{"op":"key","key":"Tab","locked_input":true}]}}}`)
	defer delete(r_per)
	testing.expect(t, !strings.contains(r_per, `"isError":true`), "per-action locked_input:true must succeed")
	testing.expect_value(t, len(h.sent_keys), 1)
	testing.expect_value(t, h.sent_keys[0], "Tab")

	arm(&h, single_locked[:])
	r_override, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"type","text":"nope","locked_input":false}]}}}`)
	defer delete(r_override)
	testing.expect(t, strings.contains(r_override, "screen_locked"), "explicit per-action locked_input:false must refuse")
	testing.expect_value(t, len(h.sent_chunks), 0)

	// 5. Addressed elements (ref, name, role, spatial, select_text) MUST refuse with screen_locked even with locked_input:true.
	addressed_payloads := [?]string{
		`{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"fill","ref":1,"text":"x"}]}}}`,
		`{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"type","name":"Editor","text":"x"}]}}}`,
		`{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"type","role":"input","text":"x"}]}}}`,
		`{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"type","same_row_as":"Editor","text":"x"}]}}}`,
		`{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"select_text","text":"initial","replace":"x"}]}}}`,
	}
	for req in addressed_payloads {
		arm(&h, single_locked[:])
		resp, _ := mcp_handle_line(&ctx, req)
		defer delete(resp)
		testing.expectf(t, strings.contains(resp, "screen_locked"), "addressed action must refuse screen_locked, got: %s", resp)
		testing.expect_value(t, len(h.sent_chunks), 0)
	}

	// 6. Pointer & AX semantic actions MUST refuse with screen_locked even with locked_input:true.
	disallowed_payloads := [?]string{
		`{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"click","x":0.5,"y":0.5}]}}}`,
		`{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"hover","x":0.5,"y":0.5}]}}}`,
		`{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"scroll","dy":120}]}}}`,
		`{"jsonrpc":"2.0","id":23,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"drag","x0":0.1,"y0":0.1,"x1":0.5,"y1":0.5}]}}}`,
		`{"jsonrpc":"2.0","id":24,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"pinch","scale":1.5}]}}}`,
		`{"jsonrpc":"2.0","id":25,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"menu","path":"File > Save"}]}}}`,
		`{"jsonrpc":"2.0","id":26,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"clear","ref":1}]}}}`,
		`{"jsonrpc":"2.0","id":27,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"select","ref":1,"text":"A"}]}}}`,
		`{"jsonrpc":"2.0","id":28,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"patch_text","find_text":"initial","replace_text":"x"}]}}}`,
	}
	for req in disallowed_payloads {
		arm(&h, single_locked[:])
		resp, _ := mcp_handle_line(&ctx, req)
		defer delete(resp)
		testing.expectf(t, strings.contains(resp, "screen_locked"), "pointer/AX action must refuse screen_locked, got: %s", resp)
		testing.expect_value(t, len(h.sent_chunks), 0)
		testing.expect_value(t, len(h.sent_keys), 0)
	}

	// 7. Sibling on-screen windows for same PID -> refused with same_pid_keyboard_ambiguity.
	arm(&h, sib_locked[:])
	r_sib, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":30,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"type","text":"blocked"}]}}}`)
	defer delete(r_sib)
	testing.expectf(t, strings.contains(r_sib, "same_pid_keyboard_ambiguity"), "siblings must refuse same_pid_keyboard_ambiguity, got: %s", r_sib)
	testing.expect_value(t, len(h.sent_chunks), 0)

	// 8. Off-screen target -> refused with screen_locked.
	arm(&h, off_locked[:])
	r_off, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":31,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"key","key":"Enter"}]}}}`)
	defer delete(r_off)
	testing.expectf(t, strings.contains(r_off, "screen_locked"), "off-screen target must refuse screen_locked, got: %s", r_off)
	testing.expect_value(t, len(h.sent_keys), 0)

	// 9. Mid-batch unlock between step 1 (type) and step 2 (key) -> aborts cleanly before step 2!
	// Probes called in session_act_batch + registry_exec_action + deliver_fill:
	//   [0] initial_locked, [1] step1 registry_exec_action, [2] step1 chunk1, [3] step2 mid-batch check (unlocked!).
	unlock_mid_batch := [?]Locked_Input_Window_State{
		{locked = true, target_onscreen = true, sibling_count = 0},
		{locked = true, target_onscreen = true, sibling_count = 0},
		{locked = true, target_onscreen = true, sibling_count = 0},
		{locked = false, target_onscreen = true, sibling_count = 0},
	}
	arm(&h, unlock_mid_batch[:])
	r_mid, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":32,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"type","text":"chunk1"},{"op":"key","key":"Enter"}]}}}`)
	defer delete(r_mid)
	testing.expectf(t, strings.contains(r_mid, "screen_locked"), "mid-batch unlock must report screen_locked abort, got: %s", r_mid)
	testing.expectf(t, strings.contains(r_mid, `\"stopped_early\":true`) || strings.contains(r_mid, `"stopped_early":true`), "mid-batch unlock must set stopped_early:true, got: %s", r_mid)
	testing.expect_value(t, len(h.sent_chunks), 1)
	testing.expect_value(t, len(h.sent_keys), 0)

	// 10. Scripted cua_act path (optional step + locked_input:true) plumbs locked_input cleanly.
	arm(&h, single_locked[:])
	r_script, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":33,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:notes","locked_input":true,"actions":[{"op":"click","x":0.5,"y":0.5,"optional":true},{"op":"type","text":"script-ok"}]}}}`)
	defer delete(r_script)
	testing.expectf(t, !strings.contains(r_script, `"isError":true`), "scripted locked_input with optional click skipped must succeed, got: %s", r_script)
	testing.expect_value(t, strings.join(h.sent_chunks[:], "", context.temp_allocator), "script-ok")

	// 11. Trace error code classification.
	testing.expect_value(t, trace_error_code("screen_locked: macOS session is locked"), "screen_locked")
	testing.expect_value(t, trace_error_code("same_pid_keyboard_ambiguity: target app has other on-screen windows"), "same_pid_keyboard_ambiguity")

	// Unused import guard for json.
	_ = json.Error.None
	_ = os.get_pid
}

@(test)
test_locked_input_live_hal_sanity :: proc(t: ^testing.T) {
	// Verify real macOS/platform HAL symbols link and handle invalid arguments safely.
	_ = cua_hal_is_screen_locked()
	onscreen := true
	sibs := cua_hal_locked_on_screen_siblings(0, 0, &onscreen)
	testing.expect_value(t, sibs, i32(-1))
	testing.expect(t, !onscreen, "invalid pid/window_id must report onscreen=false")

	// On macOS, if any real on-screen desktop window exists on this host, confirm sibling count succeeds
	// (>= 0, onscreen=true). On non-macOS platforms, the HAL stub intentionally reports (-1, false).
	wins: [16]Cua_Window_Info
	wn := cua_hal_list_windows(&wins[0], i32(len(wins)))
	for i in 0 ..< int(wn) {
		if wins[i].is_onscreen && wins[i].pid > 0 && wins[i].window_id != 0 {
			live_on := ODIN_OS != .Darwin
			live_sibs := cua_hal_locked_on_screen_siblings(wins[i].pid, wins[i].window_id, &live_on)
			when ODIN_OS == .Darwin {
				testing.expect(t, live_sibs >= 0, "live on-screen window query must return >= 0 siblings")
				testing.expect(t, live_on, "live on-screen window must report target_onscreen=true")
			} else {
				testing.expect_value(t, live_sibs, i32(-1))
				testing.expect(t, !live_on, "non-Darwin sibling stub must report target_onscreen=false")
			}
			break
		}
	}

	mbuf: [64]u8
	rc_k := cua_hal_post_key_locked_only(0, 0, "Enter", 0, false, &mbuf[0], i32(len(mbuf)))
	testing.expect(t, rc_k != CUA_LOCKED_DELIVER_OK, "invalid pid/window_id must never deliver locked key")
	rc_t := cua_hal_post_text_locked_only(0, 0, "test", false, &mbuf[0], i32(len(mbuf)))
	testing.expect(t, rc_t != CUA_LOCKED_DELIVER_OK, "invalid pid/window_id must never deliver locked text")
}
