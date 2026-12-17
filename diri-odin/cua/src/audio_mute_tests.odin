package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
audio_test_call :: proc(ctx: ^Mcp_Context, tool: string, args_json: string) -> (string, bool) {
	val, perr := json.parse(transmute([]u8)args_json, allocator = context.temp_allocator)
	if perr != .None do return "bad test json", true
	obj, ok := val.(json.Object)
	if !ok do return "not object", true
	return mcp_dispatch_tool(ctx, tool, obj, context.temp_allocator)
}

@(test)
test_cua_settings_roundtrip_and_additive_preserve :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	path := fmt.tprintf("%s/diri-cua-settings-test-%d.json", cua_tmp_dir(context.temp_allocator), os.get_pid())
	cua_unlink_file(path)
	defer cua_unlink_file(path)

	// Missing file defaults to unmuted.
	s0 := cua_settings_load(path)
	testing.expect(t, !s0.mute_device_hub_audio, "default mute_device_hub_audio must be false")

	// Seed an unknown future key and confirm saving preserves it.
	seed := `{"version":1,"mute_device_hub_audio":false,"future_flag":42}`
	testing.expect(t, cua_write_private_file(path, transmute([]u8)seed), "seed write")

	testing.expect(t, cua_settings_save(Cua_Settings{mute_device_hub_audio = true}, path), "save muted=true")
	s1 := cua_settings_load(path)
	testing.expect(t, s1.mute_device_hub_audio, "reloaded mute_device_hub_audio must be true")

	raw, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect(t, rerr == nil && strings.contains(string(raw), `"future_flag":42`), "unknown keys must be preserved")
	testing.expect(t, strings.contains(string(raw), `"version":1`), "version must be written")

	testing.expect(t, cua_settings_save(Cua_Settings{mute_device_hub_audio = false}, path), "save muted=false")
	s2 := cua_settings_load(path)
	testing.expect(t, !s2.mute_device_hub_audio, "reloaded mute_device_hub_audio must be false")
}

@(test)
test_cua_env_mute_mirror_override :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	path := fmt.tprintf("%s/diri-cua-env-test-%d.json", cua_tmp_dir(context.temp_allocator), os.get_pid())
	cua_unlink_file(path)
	defer cua_unlink_file(path)

	prev_env, had_env := os.lookup_env("DIRI_CUA_MUTE_MIRROR", context.temp_allocator)
	defer {
		if had_env {
			_ = os.set_env("DIRI_CUA_MUTE_MIRROR", prev_env)
		} else {
			_ = os.unset_env("DIRI_CUA_MUTE_MIRROR")
		}
	}

	_ = os.unset_env("DIRI_CUA_MUTE_MIRROR")
	testing.expect(t, cua_settings_save(Cua_Settings{mute_device_hub_audio = false}, path))
	testing.expect(t, !cua_mirror_audio_should_mute(path), "persisted false without env")

	_ = os.set_env("DIRI_CUA_MUTE_MIRROR", "1")
	testing.expect(t, cua_mirror_audio_should_mute(path), "DIRI_CUA_MUTE_MIRROR=1 must force mute on")

	testing.expect(t, cua_settings_save(Cua_Settings{mute_device_hub_audio = true}, path))
	_ = os.set_env("DIRI_CUA_MUTE_MIRROR", "0")
	testing.expect(t, !cua_mirror_audio_should_mute(path), "DIRI_CUA_MUTE_MIRROR=0 must force mute off")

	_ = os.unset_env("DIRI_CUA_MUTE_MIRROR")
	testing.expect(t, cua_mirror_audio_should_mute(path), "without env, falls back to persisted true")
}

@(test)
test_cua_mcp_mute_schema_and_dispatch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	path := fmt.tprintf("%s/diri-cua-mcp-mute-test-%d.json", cua_tmp_dir(context.temp_allocator), os.get_pid())
	cua_unlink_file(path)
	defer cua_unlink_file(path)

	prev_path, had_path := os.lookup_env("DIRI_CUA_SETTINGS_PATH", context.temp_allocator)
	_ = os.set_env("DIRI_CUA_SETTINGS_PATH", path)
	defer {
		if had_path do _ = os.set_env("DIRI_CUA_SETTINGS_PATH", prev_path)
		else do _ = os.unset_env("DIRI_CUA_SETTINGS_PATH")
		cua_mock_audio_reset()
	}

	reg: Surface_Registry
	sm: Session_Manager
	skills: Skill_Engine
	rec: Recorder_State
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	skills_init(&skills)
	recorder_init(&rec)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	defer skills_destroy(&skills)
	defer recorder_destroy(&rec)

	nodes := [1]Ui_Node{
		{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.1, 0.2, 0.1}, label = "Play", native_id = 1},
	}
	registry_add_mock(&reg, "mock:dh", .Mock_Surface, "Device Hub", "com.apple.dt.Devices", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm, skills = &skills, rec = &rec}
	defer delete(ctx.last_surface)

	// 1. tools/list advertises mute in cua_act and mute/unmute/mute_audio in cua_lease.
	list_resp, has_list := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, context.temp_allocator)
	testing.expect(t, has_list, "tools/list response")
	testing.expect(t, strings.contains(list_resp, `"mute_audio"`), "cua_lease schema must include mute_audio")
	testing.expect(t, strings.contains(list_resp, `"unmute"`), "cua_lease schema must include unmute action")
	testing.expect(t, strings.contains(list_resp, `"check","mute"`), "cua_act schema must include mute op")

	// 2. Action array parser handles mute op.
	val, perr := json.parse(transmute([]u8)string(`[{"op":"mute","muted":true},{"op":"mute","muted":false,"persist":false}]`), allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	acts := mcp_parse_actions_array(val.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 2)
	m0, ok0 := acts[0].(Act_Mute)
	m1, ok1 := acts[1].(Act_Mute)
	testing.expect(t, ok0 && m0.muted && !m0.has_persist)
	testing.expect(t, ok1 && !m1.muted && m1.has_persist && !m1.persist)

	// 3. cua_lease acquire with mute_audio:true.
	r1, e1 := audio_test_call(&ctx, "cua_lease", `{"action":"acquire","surface":"mock:dh","mute_audio":true}`)
	testing.expect(t, !e1, "cua_lease acquire with mute_audio:true")
	testing.expect(t, strings.contains(r1, `"audio_muted":true`), "acquire response must report audio_muted:true")
	testing.expect(t, cua_mock_audio_is_muted(), "mock audio should be muted")

	// 4. cua_lease action:unmute persists false.
	r2, e2 := audio_test_call(&ctx, "cua_lease", `{"action":"unmute","surface":"mock:dh"}`)
	testing.expect(t, !e2 && strings.contains(r2, `"muted":false`), "cua_lease unmute")
	testing.expect(t, !cua_mock_audio_is_muted())
	testing.expect(t, !cua_settings_load(path).mute_device_hub_audio)

	// 5. cua_lease action:mute persists true.
	r3, e3 := audio_test_call(&ctx, "cua_lease", `{"action":"mute","surface":"mock:dh"}`)
	testing.expect(t, !e3 && strings.contains(r3, `"muted":true`), "cua_lease mute")
	testing.expect(t, cua_mock_audio_is_muted())
	testing.expect(t, cua_settings_load(path).mute_device_hub_audio)

	// 6. cua_act mute op both with explicit surface and without surface.
	_, e4 := audio_test_call(&ctx, "cua_act", `{"surface":"mock:dh","actions":[{"op":"mute","muted":false}]}`)
	testing.expect(t, !e4, "cua_act mute:false with surface")
	testing.expect(t, !cua_mock_audio_is_muted())
	testing.expect(t, !cua_settings_load(path).mute_device_hub_audio)

	_, e5 := audio_test_call(&ctx, "cua_act", `{"actions":[{"op":"mute","muted":true}]}`)
	testing.expect(t, !e5, "cua_act mute:true without surface")
	testing.expect(t, cua_mock_audio_is_muted())
	testing.expect(t, cua_settings_load(path).mute_device_hub_audio)
}

@(test)
test_cua_hal_pid_audio_mute_invalid_pid :: proc(t: ^testing.T) {
	ebuf: [128]u8
	ok := cua_hal_set_pid_audio_muted(0, true, &ebuf[0], i32(len(ebuf)))
	testing.expect(t, !ok, "pid 0 must be rejected")
	testing.expect(t, !cua_hal_is_pid_audio_muted(0))

	ok2 := cua_hal_set_pid_audio_muted(-42, true, &ebuf[0], i32(len(ebuf)))
	testing.expect(t, !ok2, "negative pid must be rejected")
	testing.expect(t, !cua_hal_is_pid_audio_muted(-42))
}

@(test)
test_cua_act_mute_skips_visual_diff_and_returns_structured_fields :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	path := fmt.tprintf("%s/diri-cua-act-mute-test-%d.json", cua_tmp_dir(context.temp_allocator), os.get_pid())
	cua_unlink_file(path)
	defer cua_unlink_file(path)

	prev_path, had_path := os.lookup_env("DIRI_CUA_SETTINGS_PATH", context.temp_allocator)
	_ = os.set_env("DIRI_CUA_SETTINGS_PATH", path)
	defer {
		if had_path do _ = os.set_env("DIRI_CUA_SETTINGS_PATH", prev_path)
		else do _ = os.unset_env("DIRI_CUA_SETTINGS_PATH")
		cua_mock_audio_reset()
	}

	// Pure classifier checks
	only_mute := [1]Action{Act_Mute{muted = true}}
	mixed := [2]Action{Act_Mute{muted = true}, Act_Click{name = "Play"}}
	testing.expect(t, batch_is_audio_control_only(only_mute[:]), "mute-only batch must skip visual diff")
	testing.expect(t, !batch_is_audio_control_only(mixed[:]), "mixed batch must still run visual diff")
	testing.expect(t, !batch_is_audio_control_only(nil), "empty batch is not audio-control-only")

	reg: Surface_Registry
	sm: Session_Manager
	skills: Skill_Engine
	rec: Recorder_State
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	skills_init(&skills)
	recorder_init(&rec)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	defer skills_destroy(&skills)
	defer recorder_destroy(&rec)

	nodes := [1]Ui_Node{
		{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.1, 0.2, 0.1}, label = "Play", native_id = 1},
	}
	registry_add_mock(&reg, "mock:phone_mute", .Mock_Surface, "Device Hub", "com.apple.dt.Devices", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm, skills = &skills, rec = &rec}
	defer delete(ctx.last_surface)

	// 1. Fast batch path: `cua_act(surface: "mock:phone_mute", actions: [{"op":"mute","muted":true}])`
	// Must skip BOTH pre-observe and post-observe (s.seq stays 0, no "diff") and emit {muted, persisted, pid, surface}.
	r1, e1 := audio_test_call(&ctx, "cua_act", `{"surface":"mock:phone_mute","actions":[{"op":"mute","muted":true,"persist":true}]}`)
	testing.expect(t, !e1, r1)
	v1, p1 := json.parse(transmute([]u8)r1, allocator = context.temp_allocator)
	testing.expect(t, p1 == .None, r1)
	obj1 := v1.(json.Object)
	testing.expect_value(t, jbool(obj1, "muted", false), true)
	testing.expect_value(t, jbool(obj1, "persisted", false), true)
	testing.expect_value(t, jint(obj1, "pid", -1), 0)
	testing.expect_value(t, jstr(obj1, "surface"), "mock:phone_mute")
	_, has_diff := obj1["diff"]
	testing.expect(t, !has_diff, "pure mute cua_act must skip visual diffing")

	sess := session_find_by_surface(&sm, "mock:phone_mute")
	testing.expect(t, sess != nil)
	testing.expect_value(t, sess.seq, u64(0)) // zero observe calls happened!

	// 2. Script path (no surface passed): `cua_act(actions: [{"op":"mute","muted":false,"persist":false}])`
	r2, e2 := audio_test_call(&ctx, "cua_act", `{"actions":[{"op":"mute","muted":false,"persist":false}]}`)
	testing.expect(t, !e2, r2)
	v2, p2 := json.parse(transmute([]u8)r2, allocator = context.temp_allocator)
	testing.expect(t, p2 == .None, r2)
	obj2 := v2.(json.Object)
	testing.expect_value(t, jbool(obj2, "muted", true), false)
	testing.expect_value(t, jbool(obj2, "persisted", true), false)
	testing.expect_value(t, jint(obj2, "pid", -1), 0)
	_, has_diff2 := obj2["diff"]
	testing.expect(t, !has_diff2, "script-path mute must not emit visual diff")
}
