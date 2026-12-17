package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_self_guard_blocks_diri_names_and_bundles :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	prev_allow, had_allow := os.lookup_env(SELF_GUARD_ALLOW_ENV, context.temp_allocator)
	defer {
		if had_allow { _ = os.set_env(SELF_GUARD_ALLOW_ENV, prev_allow) } else { _ = os.unset_env(SELF_GUARD_ALLOW_ENV) }
	}
	_ = os.unset_env(SELF_GUARD_ALLOW_ENV)

	// 1. Diri app names must be blocked.
	for name in ([?]string{"Diri", "diri", "diri-odin", "Diri.app", "DIRI", "dirijor", "diri-cua"}) {
		blocked, reason := self_guard_check_target("win:99999", 0, name, "", "Diri", context.temp_allocator)
		testing.expectf(t, blocked, "app name %q must be blocked", name)
		testing.expectf(t, strings.contains(reason, "self_target_blocked"), "reason for %q must contain self_target_blocked, got %q", name, reason)
	}

	// 2. Diri bundle IDs must be blocked even if app_name is generic or empty.
	for bid in ([?]string{"dev.dirijor.mac", "dev.dirijor.beta", "com.dirijor.diri", "com.cristicretu.diri", "com.cristicretu.diri.dev", "app.diri.desktop"}) {
		blocked, reason := self_guard_check_target("win:99998", 0, "Workspace", bid, "Chat", context.temp_allocator)
		testing.expectf(t, blocked, "bundle_id %q must be blocked", bid)
		testing.expectf(t, strings.contains(reason, "self_target_blocked"), "reason for %q must contain self_target_blocked, got %q", bid, reason)
	}

	// 3. Own PID must always be blocked.
	own_pid := self_guard_current_pid()
	own_blocked, own_reason := self_guard_check_target("win:99997", own_pid, "SomeHost", "com.example.host", "Window", context.temp_allocator)
	testing.expect(t, own_blocked, "own PID must be blocked")
	testing.expect(t, strings.contains(own_reason, "self_target_blocked"))

	// 4. Normal user apps and browser URLs must NOT be blocked.
	Normal_Case :: struct {
		sid:   string,
		app:   string,
		bid:   string,
		title: string,
	}
	normal_cases := [?]Normal_Case{
		{"win:1001", "Helium", "net.imput.helium", "New Tab"},
		{"win:1002", "Device Hub", "com.apple.DeviceHub", "iPhone"},
		{"win:1003", "Numbers", "com.apple.iWork.Numbers", "Budget.numbers"},
		{"win:1004", "Slack", "com.tinyspeck.slackmacgap", "Slack - engineering"},
		{"win:1005", "TextEdit", "com.apple.TextEdit", "Untitled"},
		{"win:1006", "Directory Utility", "com.apple.DirectoryUtility", "Directory Utility"},
		{"tab:A1B2", "https://github.com/cristicretu/diri", "", "cristicretu/diri"},
	}
	for nc in normal_cases {
		blocked, reason := self_guard_check_target(nc.sid, 0, nc.app, nc.bid, nc.title, context.temp_allocator)
		testing.expectf(t, !blocked, "normal app %q (%q) must NOT be blocked, got %q", nc.app, nc.bid, reason)
	}
}

@(test)
test_self_guard_host_pid_and_allow_override :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	prev_allow, had_allow := os.lookup_env(SELF_GUARD_ALLOW_ENV, context.temp_allocator)
	prev_host, had_host := os.lookup_env(SELF_GUARD_HOST_PID_ENV, context.temp_allocator)
	prev_prot, had_prot := os.lookup_env(SELF_GUARD_PROTECTED_PIDS_ENV, context.temp_allocator)
	defer {
		if had_allow { _ = os.set_env(SELF_GUARD_ALLOW_ENV, prev_allow) } else { _ = os.unset_env(SELF_GUARD_ALLOW_ENV) }
		if had_host  { _ = os.set_env(SELF_GUARD_HOST_PID_ENV, prev_host) } else { _ = os.unset_env(SELF_GUARD_HOST_PID_ENV) }
		if had_prot  { _ = os.set_env(SELF_GUARD_PROTECTED_PIDS_ENV, prev_prot) } else { _ = os.unset_env(SELF_GUARD_PROTECTED_PIDS_ENV) }
	}
	_ = os.unset_env(SELF_GUARD_ALLOW_ENV)
	_ = os.set_env(SELF_GUARD_HOST_PID_ENV, "424242")
	_ = os.set_env(SELF_GUARD_PROTECTED_PIDS_ENV, "515151, 616161")

	b1, r1 := self_guard_check_target("mock:host", 424242, "Ghostty", "com.mitchellh.ghostty", "shell", context.temp_allocator)
	testing.expect(t, b1, "DIRI_CUA_HOST_PID must block matching PID")
	testing.expect(t, strings.contains(r1, "self_target_blocked"))

	b2, r2 := self_guard_check_target("mock:prot", 616161, "Terminal", "com.apple.Terminal", "zsh", context.temp_allocator)
	testing.expect(t, b2, "DIRI_CUA_PROTECTED_PIDS must block matching PID")
	testing.expect(t, strings.contains(r2, "self_target_blocked"))

	b3, _ := self_guard_check_target("mock:other", 717171, "TextEdit", "com.apple.TextEdit", "Doc", context.temp_allocator)
	testing.expect(t, !b3, "unlisted PID must not be blocked")

	// Escape hatch strictly via environment variable.
	_ = os.set_env(SELF_GUARD_ALLOW_SELF_TARGET_TEST_KEY(), "1")
	b4, _ := self_guard_check_target("mock:diri", 424242, "Diri", "dev.dirijor.mac", "Diri", context.temp_allocator)
	testing.expect(t, !b4, "DIRI_CUA_ALLOW_SELF_TARGET=1 must allow target")
}

@(private = "file")
SELF_GUARD_ALLOW_SELF_TARGET_TEST_KEY :: proc() -> string {
	return SELF_GUARD_ALLOW_ENV
}

@(test)
test_self_guard_blocks_cua_act_and_interactive_stream :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	prev_allow, had_allow := os.lookup_env(SELF_GUARD_ALLOW_ENV, context.temp_allocator)
	defer {
		if had_allow { _ = os.set_env(SELF_GUARD_ALLOW_ENV, prev_allow) } else { _ = os.unset_env(SELF_GUARD_ALLOW_ENV) }
	}
	_ = os.unset_env(SELF_GUARD_ALLOW_ENV)

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [2]Ui_Node{
		{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.1, 0.2, 0.08}, label = "Approve", native_id = 101},
		{role = .Text_Field, flags = {.Enabled, .Editable}, bounds = {0.1, 0.3, 0.5, 0.08}, label = "Prompt", native_id = 102},
	}
	registry_add_mock(&reg, "mock:diri_app", .Mock_Surface, "Diri — Session", "Diri", nodes[:])
	registry_add_mock(&reg, "mock:numbers", .Mock_Surface, "Budget.numbers", "Numbers", nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm}

	// 1. Read-only cua_observe MUST succeed on protected Diri window.
	obs_resp, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cua_observe","arguments":{"surface":"mock:diri_app","mode":"tree"}}}`)
	defer delete(obs_resp)
	testing.expect(t, !strings.contains(obs_resp, "self_target_blocked"), "cua_observe must remain allowed on Diri")
	testing.expect(t, strings.contains(obs_resp, "Approve"), "cua_observe must still read nodes")

	// 2. Mutating cua_act (click) MUST fail with self_target_blocked and 0 executed actions.
	act_resp, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:diri_app","actions":[{"op":"click","name":"Approve"}]}}}`)
	defer delete(act_resp)
	testing.expectf(t, strings.contains(act_resp, "self_target_blocked"), "cua_act click on Diri must return self_target_blocked, got: %s", act_resp)
	if m := registry_find_mock(&reg, "mock:diri_app"); m != nil {
		testing.expect_value(t, m.action_cnt, 0)
	}

	// 3. Mutating cua_act (gesture) MUST also fail with self_target_blocked.
	gest_resp, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:diri_app","actions":[{"op":"pinch","scale":1.5}]}}}`)
	defer delete(gest_resp)
	testing.expect(t, strings.contains(gest_resp, "self_target_blocked"), "cua_act gesture on Diri must return self_target_blocked")

	// 4. Interactive cua_stream start on protected Diri window MUST be rejected.
	st_v, st_err := json.parse(transmute([]u8)string(`{"action":"start","surface":"mock:diri_app","interactive":true}`), allocator = context.temp_allocator)
	testing.expect(t, st_err == .None)
	st_pay, st_is_err := stream_dispatch_mcp(&ctx, st_v.(json.Object), context.temp_allocator)
	testing.expect(t, st_is_err, "interactive stream on Diri must error")
	testing.expectf(t, strings.contains(st_pay, "self_target_blocked"), "interactive stream error must mention self_target_blocked, got: %s", st_pay)

	// 5. Normal app (Numbers) MUST work cleanly.
	ok_resp, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:numbers","actions":[{"op":"click","name":"Approve"}]}}}`)
	defer delete(ok_resp)
	testing.expect(t, !strings.contains(ok_resp, "self_target_blocked"), "normal app must not be blocked")
	if m := registry_find_mock(&reg, "mock:numbers"); m != nil {
		testing.expect_value(t, m.action_cnt, 1)
	}
}
