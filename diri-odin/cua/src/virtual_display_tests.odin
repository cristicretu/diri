package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// VIRTUAL DISPLAY UNIT TESTS + LIVE macOS CGVirtualDisplay E2E VERIFICATION
// ═════════════════════════════════════════════════════════════════════════════

@(private = "file")
vdisp_test_call :: proc(ctx: ^Mcp_Context, tool: string, args_json: string) -> (string, bool) {
	val, perr := json.parse(transmute([]u8)args_json, allocator = context.temp_allocator)
	if perr != .None do return "bad test json", true
	obj, ok := val.(json.Object)
	if !ok do return "not object", true
	return mcp_dispatch_tool(ctx, tool, obj, context.temp_allocator)
}

@(private = "file")
Fake_Vdisp_State :: struct {
	available:        bool,
	next_id:          u32,
	displays:         [MAX_VIRTUAL_DISPLAYS]Virtual_Display_Info,
	active:           [MAX_VIRTUAL_DISPLAYS]bool,
	create_calls:     int,
	remove_calls:     int,
	remove_all_calls: int,
	move_calls:       int,
	last_moved_wid:   u32,
	last_moved_did:   u32,
	fail_move:        bool,
}

@(private = "file")
g_fake_vd: Fake_Vdisp_State

@(private = "file")
fake_vd_reset :: proc(available := true) {
	g_fake_vd = Fake_Vdisp_State{
		available = available,
		next_id   = 500,
	}
}

@(private = "file")
fake_vd_ops :: proc() -> Virtual_Display_Ops {
	return Virtual_Display_Ops{
		available = proc() -> bool { return g_fake_vd.available },
		create = proc(width, height: i32, name: string, allocator := context.temp_allocator) -> (Virtual_Display_Info, bool, string) {
			g_fake_vd.create_calls += 1
			if !g_fake_vd.available {
				return {}, false, strings.clone("CGVirtualDisplay private CoreGraphics classes are unavailable on this macOS build", allocator)
			}
			w := width == 0 ? i32(1280) : width
			h := height == 0 ? i32(800) : height
			if w < 320 || w > 7680 || h < 240 || h > 4320 {
				return {}, false, strings.clone("virtual display dimensions must be between 320x240 and 7680x4320", allocator)
			}
			slot := -1
			for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
				if !g_fake_vd.active[i] {
					slot = i
					break
				}
			}
			if slot < 0 {
				return {}, false, strings.clone("maximum concurrent virtual displays (8) already active", allocator)
			}
			id := g_fake_vd.next_id
			g_fake_vd.next_id += 1
			eff_name := len(name) > 0 ? name : "Diri Agent Display"
			info := Virtual_Display_Info{
				display_id = id,
				width      = w,
				height     = h,
				origin_x   = f32(2560 + slot * 1280),
				origin_y   = 0,
				hi_dpi     = false,
				name       = eff_name,
			}
			g_fake_vd.displays[slot] = info
			g_fake_vd.active[slot] = true
			out := info
			out.name = strings.clone(eff_name, allocator)
			return out, true, ""
		},
		list = proc(allocator := context.temp_allocator) -> []Virtual_Display_Info {
			cnt := 0
			for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
				if g_fake_vd.active[i] do cnt += 1
			}
			if cnt == 0 do return nil
			out := make([]Virtual_Display_Info, cnt, allocator)
			k := 0
			for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
				if !g_fake_vd.active[i] do continue
				d := g_fake_vd.displays[i]
				d.name = strings.clone(d.name, allocator)
				out[k] = d
				k += 1
			}
			return out
		},
		remove = proc(display_id: u32, allocator := context.temp_allocator) -> (bool, string) {
			g_fake_vd.remove_calls += 1
			for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
				if g_fake_vd.active[i] && g_fake_vd.displays[i].display_id == display_id {
					g_fake_vd.active[i] = false
					g_fake_vd.displays[i] = {}
					return true, ""
				}
			}
			return false, strings.clone("virtual display not found", allocator)
		},
		remove_all = proc() {
			g_fake_vd.remove_all_calls += 1
			for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
				g_fake_vd.active[i] = false
				g_fake_vd.displays[i] = {}
			}
		},
		move_window = proc(pid: i32, window_id, display_id: u32, allocator := context.temp_allocator) -> (bool, string) {
			g_fake_vd.move_calls += 1
			if g_fake_vd.fail_move {
				return false, strings.clone("simulated move failure", allocator)
			}
			found := false
			for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
				if g_fake_vd.active[i] && g_fake_vd.displays[i].display_id == display_id {
					found = true
					break
				}
			}
			if !found {
				return false, strings.clone("target display is not online", allocator)
			}
			g_fake_vd.last_moved_wid = window_id
			g_fake_vd.last_moved_did = display_id
			return true, ""
		},
	}
}

@(test)
test_vdisp_mcp_schema_and_unavailable_error :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	fake_vd_reset(available = false)
	ops := fake_vd_ops()
	prev_ops := vdisp_set_ops_override(&ops)
	defer vdisp_set_ops_override(prev_ops)

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [1]Ui_Node{{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.1, 0.2, 0.1}, label = "OK", native_id = 1}}
	registry_add_mock(&reg, "mock:desk", .Mock_Surface, "Editor", "com.example.editor", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	// 1. tools/list JSON must parse cleanly and advertise virtual display actions & options.
	list_raw, has_list := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, context.temp_allocator)
	testing.expect(t, has_list, "tools/list must respond")
	lv, lerr := json.parse(transmute([]u8)list_raw, allocator = context.temp_allocator)
	testing.expect_value(t, lerr, json.Error.None)
	tools := lv.(json.Object)["result"].(json.Object)["tools"].(json.Array)

	found_open_vd := false
	found_lease_actions := 0
	for tv in tools {
		to := tv.(json.Object)
		name := jstr(to, "name")
		props := to["inputSchema"].(json.Object)["properties"].(json.Object)
		if name == "cua_open" {
			_, has_vd := props["virtual_display"]
			_, has_did := props["display_id"]
			found_open_vd = has_vd && has_did
		}
		if name == "cua_lease" {
			enum_arr := props["action"].(json.Object)["enum"].(json.Array)
			for ev in enum_arr {
				s, _ := ev.(json.String)
				if s == "create_display" || s == "list_displays" || s == "remove_display" || s == "move_to_display" {
					found_lease_actions += 1
				}
			}
			_, has_vd := props["virtual_display"]
			_, has_did := props["display_id"]
			_, has_w := props["width"]
			_, has_h := props["height"]
			testing.expect(t, has_vd && has_did && has_w && has_h, "cua_lease must expose virtual display properties")
		}
	}
	testing.expect(t, found_open_vd, "cua_open must expose virtual_display and display_id")
	testing.expect_value(t, found_lease_actions, 4)

	// 2. check_permissions reflects virtual_display:false when unavailable.
	p_res, p_err := vdisp_test_call(&ctx, "check_permissions", `{}`)
	testing.expect(t, !p_err, p_res)
	testing.expect(t, strings.contains(p_res, `"virtual_display":false`), p_res)

	// 3. list_displays returns clean empty list with available:false.
	ld_res, ld_err := vdisp_test_call(&ctx, "cua_lease", `{"action":"list_displays"}`)
	testing.expect(t, !ld_err, ld_res)
	testing.expect(t, strings.contains(ld_res, `"available":false`) && strings.contains(ld_res, `"count":0`), ld_res)

	// 4. create_display returns a structured error (never panics).
	cd_res, cd_err := vdisp_test_call(&ctx, "cua_lease", `{"action":"create_display","width":1280,"height":800}`)
	testing.expect(t, cd_err, "create_display must fail when unavailable")
	testing.expect(t, strings.contains(cd_res, "unavailable"), cd_res)

	// 5. acquire with virtual_display:true rolls back the lease cleanly on failure.
	ac_res, ac_err := vdisp_test_call(&ctx, "cua_lease", `{"action":"acquire","surface":"mock:desk","virtual_display":true,"agent_id":"a1"}`)
	testing.expect(t, ac_err, "acquire with virtual_display:true must fail when unavailable")
	testing.expect(t, strings.contains(ac_res, "unavailable"), ac_res)
	testing.expect_value(t, session_active_count(&sm), 0)
	testing.expect_value(t, vdisp_active_count(&sm), 0)
}

@(test)
test_vdisp_lifecycle_ownership_and_auto_cleanup :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	fake_vd_reset(available = true)
	ops := fake_vd_ops()
	prev_ops := vdisp_set_ops_override(&ops)
	defer vdisp_set_ops_override(prev_ops)

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [1]Ui_Node{{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.1, 0.2, 0.1}, label = "Run", native_id = 1}}
	registry_add_mock(&reg, "mock:app1", .Mock_Surface, "App One", "com.example.app1", nodes[:])
	registry_add_mock(&reg, "mock:app2", .Mock_Surface, "App Two", "com.example.app2", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	// 1. Create display owned by agent-a.
	r1, e1 := vdisp_test_call(&ctx, "cua_lease", `{"action":"create_display","width":1440,"height":900,"name":"Agent A","agent_id":"agent-a"}`)
	testing.expect(t, !e1, r1)
	v1, p1 := json.parse(transmute([]u8)r1, allocator = context.temp_allocator)
	testing.expect_value(t, p1, json.Error.None)
	d1 := v1.(json.Object)["display"].(json.Object)
	did1 := u32(jint(d1, "display_id", 0))
	testing.expect(t, did1 > 0, "must return non-zero display_id")
	testing.expect_value(t, jint(d1, "width", 0), 1440)
	testing.expect_value(t, jint(d1, "height", 0), 900)
	testing.expect_value(t, jstr(d1, "owner_agent"), "agent-a")

	// 2. agent-b cannot remove or steal agent-a's virtual display.
	r_steal, e_steal := vdisp_test_call(&ctx, "cua_lease", fmt.tprintf(`{{"action":"remove_display","display_id":%d,"agent_id":"agent-b"}}`, did1))
	testing.expect(t, e_steal, "other agent must not remove another agent's display")
	testing.expect(t, strings.contains(r_steal, "owned by agent-a"), r_steal)
	testing.expect_value(t, vdisp_active_count(&sm), 1)

	// 3. agent-a acquires mock:app1 on the existing virtual display -> binds surface ownership.
	r_acq, e_acq := vdisp_test_call(&ctx, "cua_lease", fmt.tprintf(`{{"action":"acquire","surface":"mock:app1","display_id":%d,"agent_id":"agent-a"}}`, did1))
	testing.expect(t, !e_acq, r_acq)
	testing.expect(t, strings.contains(r_acq, fmt.tprintf(`"display_id":%d`, did1)), r_acq)
	testing.expect_value(t, g_fake_vd.last_moved_did, did1)

	// 4. list_displays reports bound surface & owner.
	r_list, e_list := vdisp_test_call(&ctx, "cua_lease", `{"action":"list_displays"}`)
	testing.expect(t, !e_list, r_list)
	testing.expect(t, strings.contains(r_list, `"surface":"mock:app1"`), r_list)
	testing.expect(t, strings.contains(r_list, `"count":1`), r_list)

	// 5. Releasing the session automatically tears down its bound virtual display!
	r_rel, e_rel := vdisp_test_call(&ctx, "cua_lease", `{"action":"release","surface":"mock:app1","agent_id":"agent-a"}`)
	testing.expect(t, !e_rel, r_rel)
	testing.expect_value(t, vdisp_active_count(&sm), 0)
	testing.expect_value(t, g_fake_vd.remove_calls, 1)

	// 6. acquire(virtual_display:true) creates + binds, and move failure rolls back display cleanly.
	g_fake_vd.fail_move = true
	r_fail, e_fail := vdisp_test_call(&ctx, "cua_lease", `{"action":"acquire","surface":"mock:app2","virtual_display":true,"agent_id":"agent-b"}`)
	testing.expect(t, e_fail, "move failure must fail acquire")
	testing.expect(t, strings.contains(r_fail, "simulated move failure"), r_fail)
	testing.expect_value(t, session_active_count(&sm), 0)
	testing.expect_value(t, vdisp_active_count(&sm), 0)
	g_fake_vd.fail_move = false

	// 7. Standalone virtual display + bound display are both reaped on session_release_idle.
	r_s1, e_s1 := vdisp_test_call(&ctx, "cua_lease", `{"action":"create_display","agent_id":"agent-c"}`)
	testing.expect(t, !e_s1, r_s1)
	r_s2, e_s2 := vdisp_test_call(&ctx, "cua_lease", `{"action":"acquire","surface":"mock:app2","virtual_display":true,"agent_id":"agent-b"}`)
	testing.expect(t, !e_s2, r_s2)
	testing.expect_value(t, vdisp_active_count(&sm), 2)

	// Reap with a tiny idle threshold after 5ms -> both displays and the session must be cleaned up.
	time.sleep(5 * time.Millisecond)
	reaped := session_release_idle(&sm, 1 * time.Millisecond)
	testing.expect(t, reaped >= 2, "idle reap must clean up both idle session and standalone display")
	testing.expect_value(t, session_active_count(&sm), 0)
	testing.expect_value(t, vdisp_active_count(&sm), 0)

	// 8. Capacity bound (MAX_VIRTUAL_DISPLAYS = 8) + destroy cleans up all remaining displays.
	for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
		rc, ec := vdisp_test_call(&ctx, "cua_lease", fmt.tprintf(`{{"action":"create_display","name":"D%d"}}`, i))
		testing.expectf(t, !ec, "create %d must succeed: %s", i, rc)
	}
	_, ec_over := vdisp_test_call(&ctx, "cua_lease", `{"action":"create_display","name":"Overflow"}`)
	testing.expect(t, ec_over, "9th virtual display must fail cleanly")
	testing.expect_value(t, vdisp_active_count(&sm), MAX_VIRTUAL_DISPLAYS)

	session_manager_destroy(&sm)
	testing.expect_value(t, vdisp_active_count(&sm), 0)
	testing.expect(t, g_fake_vd.remove_all_calls >= 1, "session_manager_destroy must call remove_all")
}

@(test)
test_vdisp_hal_validation_errors :: proc(t: ^testing.T) {
	info: Cua_Virtual_Display_Info
	ebuf: [160]u8

	// Out-of-range dimensions must fail cleanly with structured error.
	ok_small := cua_hal_virtual_display_create(100, 100, nil, &info, &ebuf[0], i32(len(ebuf)))
	testing.expect(t, !ok_small, "too-small dimensions must be rejected")
	testing.expect(t, len(cstr_buf_to_string(ebuf[:])) > 0, "error buffer must be populated")

	// Removing invalid/unknown display IDs must fail cleanly.
	ebuf = {}
	testing.expect(t, !cua_hal_virtual_display_remove(0, &ebuf[0], i32(len(ebuf))))
	testing.expect(t, len(cstr_buf_to_string(ebuf[:])) > 0)

	ebuf = {}
	testing.expect(t, !cua_hal_virtual_display_remove(999999, &ebuf[0], i32(len(ebuf))))
	testing.expect(t, len(cstr_buf_to_string(ebuf[:])) > 0)

	// Moving invalid window / display must fail cleanly.
	ebuf = {}
	testing.expect(t, !cua_hal_move_window_to_display(0, 0, 0, &ebuf[0], i32(len(ebuf))))
	testing.expect(t, len(cstr_buf_to_string(ebuf[:])) > 0)
}

// ── Live macOS E2E verification on real CGVirtualDisplay + offscreen AppKit fixture ──

@(private = "file")
vdisp_fixture_source :: proc() -> string {
	for p in ([2]string{"tests/fixture_app.m", "cua/tests/fixture_app.m"}) {
		if os.exists(p) do return p
	}
	return ""
}

@(test)
test_vdisp_macos_live_e2e_zero_disturbance :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	defer free_all(context.temp_allocator)

	if !cua_hal_gui_session_available() || !cua_hal_virtual_display_available() {
		return
	}
	src := vdisp_fixture_source()
	if !testing.expect(t, len(src) > 0, "tests/fixture_app.m must exist") do return

	// 1. Build isolated LSUIElement AppKit fixture app (never activates, starts at -20000,-20000).
	root := fmt.tprintf("%s/diri-cua-vdisp-fx-%d", cua_tmp_dir(), os.get_pid())
	bundle := fmt.tprintf("%s/CuaVdispFixture.app", root)
	log_path := fmt.tprintf("%s.log", bundle)
	macos_dir := fmt.tprintf("%s/Contents/MacOS", bundle)
	_ = os.make_directory_all(macos_dir)
	plist := fmt.tprintf(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.diri.cua-vdisp-fixture.%d</string>
<key>CFBundleExecutable</key><string>CuaFixture</string>
<key>CFBundleName</key><string>CuaFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>`, os.get_pid())
	_ = os.write_entire_file(fmt.tprintf("%s/Contents/Info.plist", bundle), transmute([]u8)plist)
	st, _, serr, err := os.process_exec(os.Process_Desc{command = {
		"/usr/bin/clang", "-fobjc-arc", "-mmacosx-version-min=14.0", "-framework", "Cocoa",
		src, "-o", fmt.tprintf("%s/CuaFixture", macos_dir),
	}}, context.temp_allocator)
	if !testing.expectf(t, err == nil && st.exited && st.exit_code == 0, "fixture compile: %s", string(serr)) do return

	fx_pid: i32 = 0
	defer {
		if fx_pid > 0 do _ = cua_hal_close_window_or_app(fx_pid, 0, true, nil, 0)
		_, _, _, _ = os.process_exec(os.Process_Desc{command = {
			"/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
			"-u", bundle,
		}}, context.temp_allocator)
		_ = os.remove_all(root)
	}

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = false)
	reg.cdp_port = 1 // never touch real Chrome
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	// 2. Open fixture in the background and verify zero focus steal.
	front_before := cua_hal_frontmost_pid()
	open_rep := open_target(&reg, "", bundle, false, context.temp_allocator)
	if !testing.expectf(t, open_rep.ok, "open fixture failed: %s", open_rep.error) do return
	fx_pid = open_rep.pid
	testing.expect(t, fx_pid > 0, "fixture pid must be positive")
	testing.expect_value(t, cua_hal_frontmost_pid(), front_before)

	// Wait for fixture window to appear.
	fx_wid: u32 = 0
	for _ in 0 ..< 60 {
		wins: [128]Cua_Window_Info
		wn := cua_hal_list_windows(&wins[0], i32(len(wins)))
		for i in 0 ..< int(wn) {
			if wins[i].pid == fx_pid {
				fx_wid = wins[i].window_id
				break
			}
		}
		if fx_wid > 0 do break
		time.sleep(50 * time.Millisecond)
	}
	if !testing.expect(t, fx_wid > 0, "fixture window must be discovered") do return
	sid := fmt.tprintf("win:%d", fx_wid)

	// 3. Create real 1280x800 macOS CGVirtualDisplay via cua_lease.
	r_create, e_create := vdisp_test_call(&ctx, "cua_lease", `{"action":"create_display","width":1280,"height":800,"name":"Diri E2E Display","agent_id":"e2e"}`)
	if !testing.expectf(t, !e_create, "create_display failed: %s", r_create) do return
	vc, pc := json.parse(transmute([]u8)r_create, allocator = context.temp_allocator)
	testing.expect_value(t, pc, json.Error.None)
	dobj := vc.(json.Object)["display"].(json.Object)
	did := u32(jint(dobj, "display_id", 0))
	dx := jf32(dobj, "origin_x", 0)
	dy := jf32(dobj, "origin_y", 0)
	dw := jint(dobj, "width", 0)
	dh := jint(dobj, "height", 0)
	testing.expect(t, did > 0, "virtual display must have non-zero CGDirectDisplayID")
	testing.expect_value(t, dw, 1280)
	testing.expect_value(t, dh, 800)
	testing.expect_value(t, cua_hal_frontmost_pid(), front_before)

	// 4. Acquire lease on fixture window + move it onto the virtual display.
	r_acq, e_acq := vdisp_test_call(&ctx, "cua_lease", fmt.tprintf(`{{"action":"acquire","surface":%q,"display_id":%d,"agent_id":"e2e"}}`, sid, did))
	if !testing.expectf(t, !e_acq, "acquire+move failed: %s", r_acq) do return
	testing.expect_value(t, cua_hal_frontmost_pid(), front_before)

	// Verify window bounds are now inside the virtual display bounds.
	wi: Cua_Window_Info
	testing.expect(t, cua_hal_get_window_info(fx_wid, &wi), "window info must resolve on virtual display")
	cx := wi.x + wi.w * 0.5
	cy := wi.y + wi.h * 0.5
	testing.expectf(t, cx >= dx && cx < dx + f32(dw) && cy >= dy && cy < dy + f32(dh),
		"window center (%.0f,%.0f) must lie inside virtual display (%.0f,%.0f %dx%d)", cx, cy, dx, dy, dw, dh)

	// Verify cua_list_surfaces sees the window annotated with display_id.
	r_surf, e_surf := vdisp_test_call(&ctx, "cua_list_surfaces", `{"filter":"cua fixture"}`)
	testing.expect(t, !e_surf, r_surf)
	testing.expectf(t, strings.contains(r_surf, fmt.tprintf(`"display_id":%d`, did)), "cua_list_surfaces must annotate display_id: %s", r_surf)

	// 5. Observe + act on the window hosted on the virtual display with 0 focus steals.
	tree, oerr := registry_observe(&reg, &sm, sid, "e2e", .Tree, 60, context.temp_allocator)
	testing.expectf(t, len(oerr) == 0, "observe on virtual display failed: %s", oerr)
	testing.expect_value(t, cua_hal_frontmost_pid(), front_before)

	ax_ok := cua_hal_check_permissions().accessibility
	if ax_ok {
		testing.expectf(t, strings.contains(tree, `"Press me"`), "AX tree on virtual display must contain Press me:\n%s", tree)
		r_act, e_act := vdisp_test_call(&ctx, "cua_act", fmt.tprintf(
			`{{"surface":%q,"agent_id":"e2e","actions":[{{"op":"click","name":"Press me"}}]}}`, sid,
		))
		testing.expectf(t, !e_act, "cua_act click on virtual display failed: %s", r_act)
		testing.expect_value(t, cua_hal_frontmost_pid(), front_before)

		// Verify fixture logged "pressed" and NEVER "ACTIVATED".
		saw_pressed := false
		for _ in 0 ..< 40 {
			if raw, rerr := os.read_entire_file(log_path, context.temp_allocator); rerr == nil {
				if strings.contains(string(raw), "pressed") {
					saw_pressed = true
					break
				}
			}
			time.sleep(50 * time.Millisecond)
		}
		testing.expect(t, saw_pressed, "click on virtual display must press fixture button")
	}

	if raw, rerr := os.read_entire_file(log_path, context.temp_allocator); rerr == nil {
		testing.expectf(t, !strings.contains(string(raw), "ACTIVATED"), "fixture must NEVER activate on virtual display: %s", string(raw))
	}

	// 6. Release session -> virtual display must be torn down automatically!
	r_rel, e_rel := vdisp_test_call(&ctx, "cua_lease", fmt.tprintf(`{{"action":"release","surface":%q,"agent_id":"e2e"}}`, sid))
	testing.expectf(t, !e_rel, "release failed: %s", r_rel)
	r_after, _ := vdisp_test_call(&ctx, "cua_lease", `{"action":"list_displays"}`)
	testing.expectf(t, strings.contains(r_after, `"count":0`), "virtual display must be torn down on session release: %s", r_after)
	testing.expect_value(t, cua_hal_frontmost_pid(), front_before)
}
