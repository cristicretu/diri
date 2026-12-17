package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// NATIVE PHONE PANE UNIT TESTS + 2x RETINA HEADLESS METAL VISUAL REGRESSION
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_phone_simctl_and_window_discovery_merge :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Parse `xcrun simctl list devices --json` (filters non-iOS & unavailable, booted first).
	simctl_json := `{
		"devices": {
			"com.apple.CoreSimulator.SimRuntime.watchOS-11-0": [
				{"udid":"WATCH-1","name":"Apple Watch Series 10","state":"Booted","isAvailable":true}
			],
			"com.apple.CoreSimulator.SimRuntime.iOS-18-4": [
				{"udid":"SIM-SHUT-1","name":"iPhone 16e","state":"Shutdown","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation"},
				{"udid":"SIM-UNAVAIL","name":"iPhone Old","state":"Shutdown","isAvailable":false}
			],
			"com.apple.CoreSimulator.SimRuntime.iOS-27-0": [
				{"udid":"SIM-SHUT-2","name":"iPhone 17 Pro Max","state":"Shutdown","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max"},
				{"udid":"SIM-BOOT-1","name":"iPhone 17 Pro","state":"Booted","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"}
			]
		}
	}`
	sims: [MAX_PHONE_DEVICES]Phone_Pane_Device
	sn := phone_parse_simctl_json(simctl_json, sims[:])
	testing.expect_value(t, sn, 3)
	testing.expect(t, sims[0].booted, "booted simulator must sort first")
	testing.expect_value(t, phone_device_name(&sims[0]), "iPhone 17 Pro")
	testing.expect_value(t, phone_device_surface_id(&sims[0]), "sim:SIM-BOOT-1")
	testing.expect_value(t, phone_device_runtime(&sims[0]), "iOS 27.0")
	testing.expect_value(t, sims[0].point_w, 402)
	testing.expect_value(t, sims[0].point_h, 874)

	// Verify shutdown device points
	found_max, found_se := false, false
	for i in 1 ..< sn {
		if phone_device_udid(&sims[i]) == "SIM-SHUT-2" {
			found_max = true
			testing.expect_value(t, sims[i].point_w, 440)
			testing.expect_value(t, sims[i].point_h, 956)
		}
		if phone_device_udid(&sims[i]) == "SIM-SHUT-1" {
			found_se = true
			testing.expect_value(t, sims[i].point_w, 375)
			testing.expect_value(t, sims[i].point_h, 667)
		}
	}
	testing.expect(t, found_max && found_se, "shutdown simulators parsed with accurate point dimensions")

	// 2. Parse window discovery JSON (`iPhone Mirroring`, `Simulator`).
	wins_json := `[
		{"wid":412,"pid":9001,"kind":"mirror","owner":"iPhone Mirroring","title":"Cristi's iPhone","x":40,"y":60,"w":390,"h":844},
		{"wid":518,"pid":9002,"kind":"simulator","owner":"Simulator","title":"iPhone 17 Pro — iOS 27.0","x":500,"y":60,"w":410,"h":900}
	]`
	wins: [8]Phone_Window_Info
	wn := phone_parse_windows_json(wins_json, wins[:])
	testing.expect_value(t, wn, 2)
	testing.expect(t, wins[0].is_mirror, "mirror window flagged")
	testing.expect(t, !wins[1].is_mirror, "simulator window flagged")

	// 3. Merge devices: mirrored iPhone first, then booted sim paired to its Simulator window, then shutdown sims.
	merged: [MAX_PHONE_DEVICES]Phone_Pane_Device
	mn := phone_merge_devices(sims[:sn], wins[:wn], merged[:])
	testing.expect_value(t, mn, 4)
	testing.expect_value(t, merged[0].kind, Phone_Pane_Device_Kind.Mirror)
	testing.expect_value(t, phone_device_surface_id(&merged[0]), "mirror:412")
	testing.expect_value(t, phone_device_name(&merged[0]), "Cristi's iPhone")
	testing.expect_value(t, merged[1].kind, Phone_Pane_Device_Kind.Simulator)
	testing.expect_value(t, merged[1].window_id, u32(518))
	testing.expect_value(t, merged[1].pid, i32(9002))
	testing.expect(t, !merged[2].booted && !merged[3].booted, "shutdown simulators trail booted devices")

	// 4. Window crop stripping for Device Hub, iPhone Mirroring, and Simulator.app.
	cx1, cy1, cw1, ch1 := phone_window_crop_rect("Device Hub", 900, 800)
	testing.expect(t, cx1 > 0.20 && cw1 < 0.80 && cy1 > 0.05 && ch1 < 0.90, "Device Hub wide sidebar cropped")
	cx2, cy2, cw2, ch2 := phone_window_crop_rect("iPhone Mirroring", 390, 844)
	testing.expect(t, cx2 == 0 && cy2 > 0.02 && cw2 == 1.0 && ch2 < 0.98, "iPhone Mirroring titlebar cropped")
	_, cy3, _, ch3 := phone_window_crop_rect("Simulator", 410, 900)
	testing.expect(t, cy3 > 0.02 && cy3 < 0.06 && ch3 > 0.94 && ch3 < 0.98, "Simulator titlebar cropped")
}

@(test)
test_phone_viewport_coord_mapping_pin_crop_and_parsers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	canvas := Rect{100, 40, 520, 720}
	// Portrait fitting
	pr := phone_compute_viewport_rect(canvas, 393, 852, false)
	testing.expect(t, pr.w > 200 && pr.h > 400, "portrait viewport fits comfortably")
	testing.expect(t, pr.w < pr.h, "portrait width < height")
	aspect_p := pr.w / pr.h
	testing.expect(t, abs(aspect_p - f32(393.0 / 852.0)) < 0.02, "portrait aspect ratio preserved")
	// Centered horizontally and vertically
	testing.expect(t, abs((pr.x + pr.w * 0.5) - (canvas.x + canvas.w * 0.5)) <= 1.5, "portrait centered X")
	testing.expect(t, abs((pr.y + pr.h * 0.5) - (canvas.y + canvas.h * 0.5)) <= 1.5, "portrait centered Y")

	// Landscape fitting
	lr := phone_compute_viewport_rect(canvas, 393, 852, true)
	testing.expect(t, lr.w > lr.h, "landscape width > height")
	aspect_l := lr.w / lr.h
	testing.expect(t, abs(aspect_l - f32(852.0 / 393.0)) < 0.02, "landscape aspect ratio preserved")

	// Coordinate mapping inside & outside
	nx, ny, inside := phone_screen_to_norm(pr, pr.x + pr.w * 0.25, pr.y + pr.h * 0.75)
	testing.expect(t, inside, "point inside screen")
	testing.expect(t, abs(nx - 0.25) < 0.005 && abs(ny - 0.75) < 0.005, "normalized coordinates accurate")
	_, _, out_inside := phone_screen_to_norm(pr, pr.x - 10, pr.y + 10)
	testing.expect(t, !out_inside, "outside click rejected")

	// Pin crop rect (point pin near corner stays within [0, 1])
	px0, py0, pw, ph := phone_pin_crop_rect(Phone_Pin{active = true, is_region = false, nx = 0.05, ny = 0.95})
	testing.expect(t, px0 >= 0 && py0 >= 0 && px0 + pw <= 1.001 && py0 + ph <= 1.001, "point crop stays in bounds")

	// Pin crop rect (explicit dragged region)
	rx0, ry0, rw, rh := phone_pin_crop_rect(Phone_Pin{active = true, is_region = true, nx = 0.12, ny = 0.30, nw = 0.60, nh = 0.25})
	testing.expect(t, abs(rx0 - 0.12) < 0.001 && abs(ry0 - 0.30) < 0.001 && abs(rw - 0.60) < 0.001 && abs(rh - 0.25) < 0.001, "region crop preserved")

	// Scroll -> swipe translation
	sx0, sy0, sx1, sy1 := phone_swipe_from_scroll(0, 120)
	testing.expect(t, sx0 == 0.5 && sx1 == 0.5 && sy0 > sy1, "scroll down drags finger upward")
	hx0, hy0, hx1, hy1 := phone_swipe_from_scroll(-100, 0)
	testing.expect(t, hy0 == 0.5 && hy1 == 0.5 && hx0 < hx1, "horizontal scroll maps to horizontal swipe")

	// CUA live action coordinate parser
	ax, ay, aok := phone_parse_action_coords(`Clicked "Checkout" at (0.50, 0.82)`)
	testing.expect(t, aok && abs(ax - 0.50) < 0.001 && abs(ay - 0.82) < 0.001, "extracts normalized coords from action text")
	_, _, nok := phone_parse_action_coords("Waiting for screen to settle")
	testing.expect(t, !nok, "no false positives when no decimals present")

	// Reflex fast frame JSON-RPC parser
	fp, b64, unsup, fok := phone_parse_reflex_frame_response(`{"jsonrpc":"2.0","id":1,"result":{"image_path":"/tmp/r.jpg"}}`)
	testing.expect(t, fok && !unsup && fp == "/tmp/r.jpg" && len(b64) == 0, "parses reflex.frame image_path")
	_, b64_2, unsup2, fok2 := phone_parse_reflex_frame_response(`{"jsonrpc":"2.0","id":1,"result":{"jpeg_b64":"AAAA"}}`)
	testing.expect(t, fok2 && !unsup2 && b64_2 == "AAAA", "parses reflex.frame jpeg_b64")
	_, _, unsup3, fok3 := phone_parse_reflex_frame_response(`{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}`)
	testing.expect(t, !fok3 && unsup3, "detects -32601 unsupported method")
}

@(test)
test_phone_adaptive_cadence_and_dirty_hash_skip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Hidden pane -> 0 ms (0 fps, zero capture work)
	testing.expect_value(t, phone_cadence_interval_ms(Phone_Cadence_Input{visible = false, has_window = true, cua_active = true, now_sec = 10}), i64(0))
	// Idle with window vs headless
	testing.expect_value(t, phone_cadence_interval_ms(Phone_Cadence_Input{visible = true, has_window = true, last_input_at = 0, now_sec = 10}), i64(500))
	testing.expect_value(t, phone_cadence_interval_ms(Phone_Cadence_Input{visible = true, has_window = false, last_input_at = 0, now_sec = 10}), i64(750))
	// Recent user interaction (<1.5s) -> fast cadence
	testing.expect_value(t, phone_cadence_interval_ms(Phone_Cadence_Input{visible = true, has_window = true, last_input_at = 9.2, now_sec = 10}), i64(50))
	testing.expect_value(t, phone_cadence_interval_ms(Phone_Cadence_Input{visible = true, has_window = false, last_input_at = 9.2, now_sec = 10}), i64(120))
	// Active CUA/Reflex driving -> 20 fps (50 ms)
	testing.expect_value(t, phone_cadence_interval_ms(Phone_Cadence_Input{visible = true, has_window = false, cua_active = true, last_input_at = 0, now_sec = 10}), i64(50))

	// Native dirty-hash skip proof on macOS (ImageIO save -> decode -> unchanged hash returns 2 -> mutated returns 1)
	when HAS_PHONE_PANE {
		w, h: i32 = 32, 32
		px := make([]u8, int(w) * int(h) * 4, context.temp_allocator)
		for i in 0 ..< int(w * h) {
			px[i * 4 + 0] = 40
			px[i * 4 + 1] = 120
			px[i * 4 + 2] = 220
			px[i * 4 + 3] = 255
		}
		tmp_png := fmt.tprintf("/tmp/diri-phone-hash-test-%d.png", os.get_pid())
		defer _ = os.remove(tmp_png)
		ok_save := diri_os_phone_save_crop_png(raw_data(px), w, h, 0, 0, 1, 1, strings.clone_to_cstring(tmp_png, context.temp_allocator))
		testing.expect(t, ok_save, "save synthetic PNG")
		raw, rerr := os.read_entire_file_from_path(tmp_png, context.temp_allocator)
		testing.expect(t, rerr == nil && len(raw) > 32, "read synthetic PNG bytes")

		out_rgba := make([]u8, 64 * 64 * 4, context.temp_allocator)
		dw, dh: i32
		h1, h2, h3: u64
		rc1 := diri_os_phone_decode_bytes(raw_data(raw), i32(len(raw)), raw_data(out_rgba), i32(len(out_rgba)), &dw, &dh, 0, &h1)
		testing.expect_value(t, rc1, i32(1))
		testing.expect(t, h1 != 0 && dw == 32 && dh == 32, "first decode produces non-zero hash and exact dims")

		rc2 := diri_os_phone_decode_bytes(raw_data(raw), i32(len(raw)), raw_data(out_rgba), i32(len(out_rgba)), &dw, &dh, h1, &h2)
		testing.expect_value(t, rc2, i32(2))
		testing.expect_value(t, h2, h1)

		// Mutate a pixel, re-save, verify rc == 1 and new hash differs.
		px[0] = 250
		px[1] = 20
		testing.expect(t, diri_os_phone_save_crop_png(raw_data(px), w, h, 0, 0, 1, 1, strings.clone_to_cstring(tmp_png, context.temp_allocator)))
		raw2, _ := os.read_entire_file_from_path(tmp_png, context.temp_allocator)
		rc3 := diri_os_phone_decode_bytes(raw_data(raw2), i32(len(raw2)), raw_data(out_rgba), i32(len(out_rgba)), &dw, &dh, h1, &h3)
		testing.expect_value(t, rc3, i32(1))
		testing.expect(t, h3 != h1, "mutated frame produces distinct FNV-1a hash")
	}
}

@(test)
test_phone_side_panes_context_and_pin_composer_chip :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	app_init()
	defer {
		destroy_all_phones(&g_app)
		composer_quotes_clear()
		composer_clear_attachments(&g_app)
		delete(g_app.composer_attachments)
		g_app.composer_attachments = nil
		cua_live_store_clear(&g_cua_live)
	}

	// Set up Chat on left (index 1) + Phone on right (index 0) inside split 0.
	g_app.agent_count = 1
	g_app.agents[0] = Agent_Thread{kind = .Chat, term_slot = -1, browser_slot = -1, phone_slot = -1, note_slot = -1, group = -1}
	g_app.agents[0].id_len = copy(g_app.agents[0].id_buf[:], "chat-1")
	g_app.agents[0].title_len = copy(g_app.agents[0].title_buf[:], "iOS checkout polish")
	g_app.active_agent = 0

	pi := create_phone_session(&g_app, -1, show = false)
	testing.expect(t, pi >= 0, "phone session created")
	chat_idx := find_agent_idx_by_id(&g_app, "chat-1")
	testing.expect(t, chat_idx >= 0, "chat agent intact")
	testing.expect(t, split_put(&g_app, pi, chat_idx, .Right), "phone split beside chat")

	// Empty Phone pane -> <side-panes> reports "no phone open"
	blk_empty := side_panes_block(&g_app, chat_idx)
	testing.expect(t, strings.contains(blk_empty, "Phone (right): no phone open"), "empty phone side-pane summary")

	// Attach booted Simulator + Reflex ready + active point Pin
	pp := app_phone_for_agent(&g_app, pi)
	testing.expect(t, pp != nil, "phone pane state resolved")
	dev := Phone_Pane_Device{kind = .Simulator, point_w = 402, point_h = 874, booted = true}
	dev.name_len = copy(dev.name_buf[:], "iPhone 17 Pro")
	dev.surface_id_len = copy(dev.surface_id_buf[:], "sim:A1B2-C3D4")
	dev.udid_len = copy(dev.udid_buf[:], "A1B2-C3D4")
	phone_pane_select_device(pp, dev)
	pp.reflex_status = .Ready
	pp.pin = Phone_Pin{active = true, is_region = false, nx = 0.50, ny = 0.78}

	blk_sim := side_panes_block(&g_app, chat_idx)
	testing.expect(t, strings.contains(blk_sim, "Phone (right): iPhone 17 Pro · sim:A1B2-C3D4 (402x874, portrait) · reflex ready · pinned (0.50, 0.78)"), blk_sim)

	js_sim := side_panes_json(&g_app, "chat-1")
	testing.expect(t, strings.contains(js_sim, `"kind":"phone"`), "JSON kind is phone")
	testing.expect(t, strings.contains(js_sim, `"surface_id":"sim:A1B2-C3D4"`), "JSON surface_id present")
	testing.expect(t, strings.contains(js_sim, `"reflex_ready":true`), "JSON reflex_ready present")

	// Mirrored iPhone in landscape with region pin
	mdev := Phone_Pane_Device{kind = .Mirror, window_id = 412, point_w = 393, point_h = 852, booted = true}
	mdev.name_len = copy(mdev.name_buf[:], "iPhone Mirroring")
	mdev.surface_id_len = copy(mdev.surface_id_buf[:], "mirror:412")
	phone_pane_select_device(pp, mdev)
	pp.landscape = true
	pp.pin = Phone_Pin{active = true, is_region = true, nx = 0.10, ny = 0.20, nw = 0.50, nh = 0.30}

	blk_mir := side_panes_block(&g_app, chat_idx)
	testing.expect(t, strings.contains(blk_mir, "Phone (right): iPhone Mirroring · mirror:412 (852x393, landscape)"), blk_mir)
	testing.expect(t, strings.contains(blk_mir, "pinned region (0.10, 0.20, 0.50×0.30)"), blk_mir)

	// Pin-to-composer drops quote chip & focuses sibling chat pane
	composer_quotes_clear()
	focus_split_pane(&g_app, 0, 1) // focus phone pane first
	ok_pin := phone_attach_pin_to_composer(&g_app, pp, Phone_Pin{active = true, is_region = false, nx = 0.42, ny = 0.65})
	testing.expect(t, ok_pin, "pin attaches to sibling chat composer")
	composed_pin := composer_quotes_compose("check alignment")
	testing.expect(t, strings.contains(composed_pin, "mirror:412") && strings.contains(composed_pin, "(0.42, 0.65)"), composed_pin)
	testing.expect_value(t, g_app.active_agent, chat_idx)
	testing.expect_value(t, g_app.beh.focused_id, ID_COMPOSER_INPUT)

	// CUA live surface pairing prefers active frame for the matching surface
	cua_live_store_clear(&g_cua_live)
	cua_live_store_push(&g_cua_live, Cua_Live_Frame{
		thread_id  = strings.clone("t-old"),
		surface    = strings.clone("mirror:412"),
		action     = strings.clone("Closed"),
		image_path = strings.clone("/tmp/old.jpg"),
		step       = 1,
		ts_ms      = 1000,
		closed     = true,
	})
	cua_live_store_push(&g_cua_live, Cua_Live_Frame{
		thread_id  = strings.clone("t-live"),
		surface    = strings.clone("mirror:412"),
		action     = strings.clone(`Tapped "Pay" (0.50, 0.84)`),
		image_path = strings.clone("/tmp/live.jpg"),
		step       = 3,
		ts_ms      = 2000,
		closed     = false,
	})
	lf, lactive, lok := cua_live_latest_for_surface("mirror:412")
	testing.expect(t, lok && lactive, "active CUA surface frame wins over closed frame")
	testing.expect_value(t, lf.image_path, "/tmp/live.jpg")
	testing.expect_value(t, lf.step, 3)
}

@(test)
test_phone_launcher_toolbar_and_split_lifecycle :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	app_init()
	defer destroy_all_phones(&g_app)

	// 1. Launcher registration in project picker and Home Launchpad row2.
	reg: Launcher_Registry
	reg.scanned = true
	picker: [MAX_PICKER_ITEMS]Launcher_Item
	pc := launchers_build_project_picker(&reg, .EN, &picker)
	has_phone_picker := false
	for i in 0 ..< pc {
		if picker[i].kind == .Phone do has_phone_picker = true
	}
	testing.expect_value(t, has_phone_picker, HAS_PHONE_PANE)

	lg := compute_launchpad_geom(&g_app, 100, 720, 120, 280)
	has_phone_row2 := false
	for i in 0 ..< lg.row2_count {
		if lg.row2[i].item.kind == .Phone do has_phone_row2 = true
	}
	testing.expect_value(t, has_phone_row2, HAS_PHONE_PANE)

	// 2. Toolbar geometry & hit-testing (idle vs reflex active).
	pp: Phone_Pane_State
	phone_pane_init(&pp, 0)
	defer phone_pane_destroy(&pp)
	dev := Phone_Pane_Device{kind = .Simulator, booted = true, point_w = 393, point_h = 852}
	dev.name_len = copy(dev.name_buf[:], "iPhone 17 Pro")
	dev.surface_id_len = copy(dev.surface_id_buf[:], "sim:TEST-1")
	phone_pane_select_device(&pp, dev)

	vp := Rect{0, 0, 520, 720}
	g_idle := compute_phone_toolbar_geom(vp, .Default, false, false)
	testing.expect(t, g_idle.reflex_r.w == 0, "no reflex pill when idle/disconnected")
	testing.expect(t, g_idle.device_r.w > 80 && g_idle.interact_r.w > 40 && g_idle.pin_r.w > 24, "core toolbar controls present")
	testing.expect(t, g_idle.back_r.w > 0 && g_idle.home_r.w > 0 && g_idle.rotate_r.w > 0, "device action buttons present")

	g_drv := compute_phone_toolbar_geom(vp, .Default, true, true)
	pp.geom = g_drv
	testing.expect(t, g_drv.reflex_r.w > 40, "reflex pill shown when driving")
	testing.expect_value(t, phone_toolbar_hit_test(&pp, g_drv.device_r.x + 10, g_drv.device_r.y + 10), Phone_Toolbar_Action.Open_Device_Menu)
	testing.expect_value(t, phone_toolbar_hit_test(&pp, g_drv.reflex_r.x + 10, g_drv.reflex_r.y + 10), Phone_Toolbar_Action.Reflex_Click)
	testing.expect_value(t, phone_toolbar_hit_test(&pp, g_drv.interact_r.x + 8, g_drv.interact_r.y + 8), Phone_Toolbar_Action.Mode_Interact)
	testing.expect_value(t, phone_toolbar_hit_test(&pp, g_drv.pin_r.x + 8, g_drv.pin_r.y + 8), Phone_Toolbar_Action.Mode_Pin)
	testing.expect_value(t, phone_toolbar_hit_test(&pp, g_drv.back_r.x + 8, g_drv.back_r.y + 8), Phone_Toolbar_Action.Back)
	testing.expect_value(t, phone_toolbar_hit_test(&pp, g_drv.home_r.x + 8, g_drv.home_r.y + 8), Phone_Toolbar_Action.Home)
	testing.expect_value(t, phone_toolbar_hit_test(&pp, g_drv.rotate_r.x + 8, g_drv.rotate_r.y + 8), Phone_Toolbar_Action.Rotate)

	// 3. Create + serialize layout + permanent close releases slot cleanly.
	idx := create_phone_session(&g_app, -1, show = true)
	testing.expect(t, idx >= 0, "phone session created")
	slot := g_app.agents[idx].phone_slot
	testing.expect(t, slot >= 0 && g_app.phone_used[slot], "phone slot marked used")

	sb := strings.builder_make(context.temp_allocator)
	layout_serialize(&g_app, &sb)
	testing.expect(t, strings.contains(strings.to_string(sb), `"k":"phone"`), "layout persistence serializes phone pane")

	close_session_at(&g_app, idx, record_undo = false)
	testing.expect(t, !g_app.phone_used[slot], "permanent close releases phone slot")
}

// ═════════════════════════════════════════════════════════════════════════════
// 2x RETINA HEADLESS METAL SCREENSHOT SUITE
// Run with: -define:PHONE_PANE_PNG_OUT=/tmp/phone-pane-shots
// ═════════════════════════════════════════════════════════════════════════════

PHONE_PANE_PNG_OUT :: #config(PHONE_PANE_PNG_OUT, "")

@(test)
test_phone_pane_render_pngs :: proc(t: ^testing.T) {
	when len(PHONE_PANE_PNG_OUT) == 0 || ODIN_OS != .Darwin {
		return
	} else {
		test_app_wide_lock()
		defer test_app_wide_unlock()
		defer free_all(context.temp_allocator)

		if !diri_os_headless_init(2.0, 1.0) {
			return
		}
		_ = os.make_directory_all(PHONE_PANE_PNG_OUT, os.perm_number(0o755))

		app_init()
		defer {
			destroy_all_phones(&g_app)
			composer_quotes_clear()
			composer_context_clear()
			composer_paste_clear()
			composer_clear_attachments(&g_app)
			delete(g_app.composer_attachments)
			g_app.composer_attachments = nil
			field_clear(&g_app.composer_field)
			g_app.beh = {}
		}

		// Helper: render a crisp, realistic iOS app screen into a scratch PNG via headless Metal,
		// then decode it through the REAL `diri_os_phone_decode_bytes` -> `pp.rgba_buf` pipeline!
		make_ios_screen_frame :: proc(t: ^testing.T, dark_ios: bool, scratch_path: string) -> (rgba: []u8, w, h: i32, hash: u64) {
			sw, sh: f32 = 393, 852
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl := Draw_List{quads = quads, cap = qcap}

			// Clean native iOS palette (Apple HIG dark or light)
			bg       := dark_ios ? rgba_hex(0x0B0B0F) : rgba_hex(0xF5F5F7)
			card_bg  := dark_ios ? rgba_hex(0x16161C) : rgba_hex(0xFFFFFF)
			card_bdr := dark_ios ? Color{1, 1, 1, 0.08} : Color{0, 0, 0, 0.08}
			txt      := dark_ios ? rgba_hex(0xF5F5F7) : rgba_hex(0x111114)
			txt2     := dark_ios ? rgba_hex(0x9898A3) : rgba_hex(0x63636B)
			muted    := dark_ios ? rgba_hex(0x6E6E78) : rgba_hex(0x8E8E96)
			accent   := dark_ios ? rgba_hex(0x0A84FF) : rgba_hex(0x007AFF)
			green    := dark_ios ? rgba_hex(0x30D158) : rgba_hex(0x28A745)
			divider  := dark_ios ? Color{1, 1, 1, 0.07} : Color{0, 0, 0, 0.07}

			draw_rect(&dl, Rect{0, 0, sw, sh}, bg, 0)

			// Status bar + Dynamic Island
			draw_text(&dl, "9:41", 28, 34, 15.0, txt, .Semibold)
			draw_rect(&dl, Rect{(sw - 116) * 0.5, 13, 116, 32}, rgba_hex(0x000000), 16.0)
			// Signal bars + battery on right
			for bi in 0 ..< 4 {
				bh := f32(4 + bi * 2)
				draw_rect(&dl, Rect{sw - 84 + f32(bi) * 4.5, 32 - bh, 3, bh}, txt, 1.0)
			}
			draw_rect(&dl, Rect{sw - 58, 22, 24, 12}, Color{0, 0, 0, 0}, 3.5, txt2, 1.2)
			draw_rect(&dl, Rect{sw - 56, 24, 18, 8}, txt, 2.0)

			// Navigation header
			draw_text(&dl, "Diri", 20, 92, 30.0, txt, .Bold)
			draw_text(&dl, "Sessions", 20, 118, 14.0, txt2, .Regular)

			// Search field
			draw_rect(&dl, Rect{20, 136, sw - 40, 38}, dark_ios ? rgba_hex(0x1C1C23) : rgba_hex(0xE9E9EE), 11.0)
			draw_ui_icon(&dl, .Search_Md, 38, 155, 14.0, muted)
			draw_text(&dl, "Search sessions", 52, 160, 14.5, muted, .Regular)

			// Active session card
			draw_rect(&dl, Rect{20, 192, sw - 40, 142}, card_bg, 16.0, card_bdr, 1.0)
			draw_rect(&dl, Rect{36, 212, 8, 8}, green, 4.0)
			draw_text(&dl, "Checkout flow audit", 52, 221, 16.0, txt, .Semibold)
			draw_text(&dl, "2m ago", sw - 82, 221, 12.5, muted, .Regular)
			draw_text_wrapped(&dl, "Updated card validation and fixed Apple Pay sheet spacing on iPhone 17 Pro.", 36, 238, sw - 72, 13.5, 19.0, txt2, .Regular)
			draw_rect(&dl, Rect{36, 294, 122, 26}, dark_ios ? Color{1, 1, 1, 0.06} : Color{0, 0, 0, 0.05}, 8.0)
			draw_text_center(&dl, "feat/checkout", Rect{36, 294, 122, 26}, 12.0, txt2, .Mono)

			// Recent list group
			draw_text(&dl, "Recent", 24, 364, 13.0, txt2, .Medium)
			draw_rect(&dl, Rect{20, 376, sw - 40, 212}, card_bg, 16.0, card_bdr, 1.0)
			rows := [3]struct { title, sub, ago: string }{
				{"Metal atlas packing", "diri-odin · 4 files changed", "18m"},
				{"Simulator touch swipe", "cua/drivers.odin · passed", "1h"},
				{"Offline sync queue", "ios/DiriApp · ready", "3h"},
			}
			for r, i in rows {
				ry := f32(376 + i * 70)
				if i > 0 do draw_rect(&dl, Rect{36, ry, sw - 72, 1.0}, divider)
				draw_text(&dl, r.title, 36, ry + 30, 15.0, txt, .Medium)
				draw_text(&dl, r.sub, 36, ry + 51, 12.5, txt2, .Regular)
				draw_text(&dl, r.ago, sw - 64, ry + 30, 12.5, muted, .Regular)
			}

			// Primary CTA button (target for Pin & Reflex tap reticle!)
			cta_r := Rect{20, 622, sw - 40, 50}
			draw_rect(&dl, cta_r, accent, 14.0)
			draw_text_center(&dl, "Continue to Checkout", cta_r, 15.5, rgba_hex(0xFFFFFF), .Semibold)

			// Secondary row
			sec_r := Rect{20, 686, sw - 40, 44}
			draw_rect(&dl, sec_r, card_bg, 12.0, card_bdr, 1.0)
			draw_text_center(&dl, "Preview Receipt", sec_r, 14.5, txt, .Medium)

			// Bottom tab bar + Home indicator
			draw_rect(&dl, Rect{0, sh - 84, sw, 84}, card_bg, 0)
			draw_rect(&dl, Rect{0, sh - 84, sw, 1.0}, divider)
			tabs := [3]string{"Projects", "Sessions", "Settings"}
			tab_icons := [3]UI_Icon{.Folder, .Message_Chat_Circle, .Settings_01}
			for tb, ti in tabs {
				tx := f32(ti) * (sw / 3.0)
				tc := ti == 1 ? accent : muted
				draw_ui_icon(&dl, tab_icons[ti], tx + sw / 6.0, sh - 58, 18.0, tc)
				draw_text_center(&dl, tb, Rect{tx, sh - 44, sw / 3.0, 16}, 10.5, tc, .Medium)
			}
			draw_rect(&dl, Rect{(sw - 134) * 0.5, sh - 13, 134, 5}, dark_ios ? Color{1, 1, 1, 0.35} : Color{0, 0, 0, 0.25}, 2.5)

			bg_c := bg
			bg_c[3] = 1
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(scratch_path, context.temp_allocator), dl.count, sw, sh, &bg_c[0]), "render iOS screen texture")
			raw, rerr := os.read_entire_file_from_path(scratch_path, context.temp_allocator)
			testing.expect(t, rerr == nil && len(raw) > 100, "read rendered iOS screen PNG")

			buf := make([]u8, PHONE_FRAME_MAX_BYTES)
			dw, dh: i32
			dh_hash: u64
			rc := diri_os_phone_decode_bytes(raw_data(raw), i32(len(raw)), raw_data(buf), i32(len(buf)), &dw, &dh, 0, &dh_hash)
			testing.expect_value(t, rc, i32(1))
			return buf, dw, dh, dh_hash
		}

		// Build dark & light iOS screen buffers once via headless Metal -> ImageIO decode.
		ios_dark_png := fmt.tprintf("%s/.ios-screen-dark.png", PHONE_PANE_PNG_OUT)
		ios_light_png := fmt.tprintf("%s/.ios-screen-light.png", PHONE_PANE_PNG_OUT)
		defer _ = os.remove(ios_dark_png)
		defer _ = os.remove(ios_light_png)

		dark_rgba, dark_w, dark_h, dark_hash := make_ios_screen_frame(t, true, ios_dark_png)
		defer delete(dark_rgba)
		light_rgba, light_w, light_h, light_hash := make_ios_screen_frame(t, false, ios_light_png)
		defer delete(light_rgba)

		// Helper: render a full split workspace (Chat on left + Phone pane on right) at 1200x760 (2x Retina = 2400x1520).
		render_split_shot :: proc(
			t: ^testing.T,
			dark: bool,
			pp: ^Phone_Pane_State,
			show_device_menu: bool,
			user_msg: string,
			assistant_msg: string,
			draft_text: string,
			out_path: string,
		) {
			w, h: f32 = 1200, 760
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl := Draw_List{quads = quads, cap = qcap}
			th := theme_build(.Neutral, dark, false)
			sm := size_metrics(.Default)

			// Outer window chrome & inset floating sheet
			draw_rect(&dl, Rect{0, 0, w, h}, surface_color(&th, 0), 0)
			sheet := Rect{12, 12, w - 24, h - 24}
			draw_surface(&dl, sheet, 1, 14.0, &th, 1)

			hdr_h: f32 = 42.0
			split_x := math.round(sheet.x + sheet.w * 0.56)
			left_r := Rect{sheet.x, sheet.y, split_x - sheet.x, sheet.h}
			right_r := Rect{split_x + 1.0, sheet.y, (sheet.x + sheet.w) - (split_x + 1.0), sheet.h}

			// Split pane headers
			draw_rect(&dl, Rect{split_x, sheet.y, 1.0, sheet.h}, th.border)
			// Left header: Chat title
			spec := model_spec_by_id("claude-opus-5-5")
			draw_agent_logo(&dl, spec.logo_id, left_r.x + 22, left_r.y + hdr_h * 0.5, 13.0, agent_logo_tint(spec.logo_id, &th))
			draw_text_ellipsized(&dl, "iOS checkout polish", left_r.x + 36, Rect{left_r.x + 36, left_r.y, left_r.w - 60, hdr_h}, left_r.w - 60, 13.0, th.text, .Medium)
			// Right header: Phone pane title
			tbuf: [96]u8
			ptitle := phone_pane_display_title(pp, tbuf[:])
			draw_phone_pane_icon(&dl, right_r.x + 22, right_r.y + hdr_h * 0.5, th.text_secondary, 13.0)
			draw_text_ellipsized(&dl, ptitle, right_r.x + 36, Rect{right_r.x + 36, right_r.y, right_r.w - 60, hdr_h}, right_r.w - 60, 13.0, th.text, .Medium)
			draw_rect(&dl, Rect{sheet.x, sheet.y + hdr_h, sheet.w, 1.0}, th.border)

			// ── Left Pane: Chat stream + Composer ────────────────────────────
			col_x := left_r.x + 28.0
			col_w := left_r.w - 56.0
			cy := left_r.y + hdr_h + 24.0

			// User bubble (with `<side-panes>` caption underneath)
			body := prompt_strip_side(user_msg)
			cap_w, cap_h := side_caption_measure(user_msg, col_w * 0.86, sm.body_pt)
			bw := min(col_w * 0.88, max(220.0, max(measure_text(body, sm.body_pt, .Regular) + 28.0, cap_w + 28.0)))
			_, bh := measure_text_wrapped(body, bw - 28.0, sm.body_pt, 20.0, .Regular)
			total_bh := bh + 18.0 + cap_h
			br := Rect{col_x + col_w - bw, cy, bw, total_bh}
			draw_surface(&dl, br, 2, 14.0, &th, 0)
			draw_text_wrapped(&dl, body, br.x + 14.0, br.y + 9.0, br.w - 28.0, sm.body_pt, 20.0, th.text, .Regular)
			if cap_h > 0 {
				side_caption_draw(&dl, user_msg, br.x + 14.0, br.y + 9.0 + bh, br.w - 28.0, sm.body_pt, &th)
			}
			cy += total_bh + 22.0

			// Assistant response
			draw_agent_logo(&dl, spec.logo_id, col_x + 7.0, cy + 8.0, 13.0, agent_logo_tint(spec.logo_id, &th))
			draw_text(&dl, spec.label, col_x + 22.0, cy + 12.0, 12.0, th.text_muted, .Regular)
			cy += 24.0
			_, ah := measure_text_wrapped(assistant_msg, col_w, sm.body_pt, 21.0, .Regular)
			draw_text_wrapped(&dl, assistant_msg, col_x, cy, col_w, sm.body_pt, 21.0, th.text, .Regular)
			_ = ah

			// Composer at bottom of left pane
			field_clear(&g_app.composer_field)
			if len(draft_text) > 0 {
				_ = field_append_text(&g_app.composer_field, draft_text, true)
			}
			ch := composer_desired_height(&g_app.composer_field, col_w, false, len(g_app.composer_attachments))
			comp_r := Rect{col_x, left_r.y + left_r.h - ch - 18.0, col_w, ch}
			ime: [4]f32
			_, _, _, _ = draw_ff_input_message(
				&dl, comp_r, &g_app.composer_field, "Ask anything", spec.label, spec.logo_id,
				false, true, false, 1.0, &th, .Default, -100, -100, false, &ime,
				g_app.composer_attachments[:], &g_app.composer_att_hit,
				&g_app.voice, &g_app.composer_voice_hit, .Queue, 0, &g_app.composer_followup_hit, false,
			)

			// ── Right Pane: Native Phone Pane ────────────────────────────────
			phone_vp := Rect{right_r.x, right_r.y + hdr_h + 1.0, right_r.w, right_r.h - hdr_h - 1.0}
			_ = draw_phone_pane(&dl, phone_vp, pp, true, &th, .Default, -100, -100, show_device_menu, 12.0)

			// Optional Device Picker Popover (Screenshot #3)
			if show_device_menu {
				d1 := pp.device
				d2 := Phone_Pane_Device{kind = .Mirror, window_id = 412, point_w = 393, point_h = 852, booted = true}
				d2.name_len = copy(d2.name_buf[:], "Cristi's iPhone")
				d2.surface_id_len = copy(d2.surface_id_buf[:], "mirror:412")
				d3 := Phone_Pane_Device{kind = .Simulator, point_w = 375, point_h = 667, booted = false}
				d3.name_len = copy(d3.name_buf[:], "iPhone 16e")
				d3.runtime_len = copy(d3.runtime_buf[:], "iOS 18.4")
				d3.surface_id_len = copy(d3.surface_id_buf[:], "sim:E16-SHUT")

				g_phone_dev_menu = Phone_Pane_Device_Menu_State{
					anchor_r       = pp.geom.device_r,
					popup_r        = anchor_popup(pp.geom.device_r, PHONE_DEV_MENU_W, 3 * PHONE_DEV_ROW_H + 12.0 + 34.0, w, h),
					slot           = pp.slot_id,
					count          = 3,
					has_reflex_row = true,
				}
				g_phone_dev_menu.devices[0] = d2
				g_phone_dev_menu.devices[1] = d1
				g_phone_dev_menu.devices[2] = d3
				phone_device_menu_draw(&dl, &g_app, 1, 1.0, &th)
			}

			bg := surface_color(&th, 0)
			bg[3] = 1
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(out_path, context.temp_allocator), dl.count, w, h, &bg[0]), out_path)
		}

		// Initialize Phone pane slot 0 in g_app so device menu & pin helpers resolve it.
		pp := &g_app.phones[0]
		phone_pane_init(pp, 0)
		g_app.phone_used[0] = true

		dev := Phone_Pane_Device{kind = .Simulator, window_id = 518, pid = 9002, point_w = 402, point_h = 874, booted = true}
		dev.name_len = copy(dev.name_buf[:], "iPhone 17 Pro")
		dev.runtime_len = copy(dev.runtime_buf[:], "iOS 27.0")
		dev.surface_id_len = copy(dev.surface_id_buf[:], "sim:A1B2-C3D4")
		dev.udid_len = copy(dev.udid_buf[:], "A1B2-C3D4")
		phone_pane_select_device(pp, dev)

		load_frame :: proc(pp: ^Phone_Pane_State, rgba: []u8, w, h: i32, hash: u64) {
			need := int(w) * int(h) * 4
			if len(pp.rgba_buf) < need {
				delete(pp.rgba_buf)
				pp.rgba_buf = make([]u8, need)
			}
			copy(pp.rgba_buf[:need], rgba[:need])
			pp.frame_w = w
			pp.frame_h = h
			pp.frame_hash = hash
			pp.uploaded_hash = 0
			pp.frame_dirty = true
			pp.has_frame = true
		}

		// ── 01: Chat + Phone split (Dark) ────────────────────────────────────
		composer_quotes_clear()
		composer_clear_attachments(&g_app)
		pp.mode = .Interact
		pp.pin = {}
		pp.cua_driving = false
		pp.cua_rim_alpha = 0
		pp.cua_action_len = 0
		pp.has_cua_tap = false
		pp.reflex_status = .Ready
		pp.reflex_connected = false // idle: no fake toolbar badge!
		load_frame(pp, dark_rgba, dark_w, dark_h, dark_hash)

		msg1 := "Check the checkout button contrast and bottom tab bar alignment on this simulator.\n\n<side-panes>\nOpen beside this chat:\n- Phone (right): iPhone 17 Pro · sim:A1B2-C3D4 (402x874, portrait) · reflex ready\n</side-panes>"
		rep1 := "The primary Continue to Checkout button passes WCAG AA (6.4:1 contrast) and aligns cleanly with the 20pt horizontal margin. The tab bar sits flush above the home indicator with balanced spacing across all three items."
		render_split_shot(t, true, pp, false, msg1, rep1, "", fmt.tprintf("%s/01-phone-pane-split-dark.png", PHONE_PANE_PNG_OUT))

		// ── 02: Pin Mode + Dropped Pin + Composer Context Chip (Dark) ────────
		composer_quotes_clear()
		composer_clear_attachments(&g_app)
		pp.mode = .Pin
		pp.cua_driving = false
		pp.cua_rim_alpha = 0
		pp.reflex_status = .Ready
		pp.reflex_connected = false
		pin_pt := Phone_Pin{active = true, is_region = false, nx = 0.74, ny = 0.76}
		pp.pin = pin_pt
		q_md, q_who := phone_format_pin_quote(&pp.device, pin_pt, true, context.temp_allocator)
		_ = composer_quote_add(q_md, q_who, true)

		// Save a real cropped PNG from the live RGBA buffer and attach it to the composer!
		pin_crop_png := fmt.tprintf("%s/.pin-crop.png", PHONE_PANE_PNG_OUT)
		defer _ = os.remove(pin_crop_png)
		cx, cy, cw, ch := phone_pin_crop_rect(pin_pt)
		if diri_os_phone_save_crop_png(raw_data(pp.rgba_buf), pp.frame_w, pp.frame_h, cx, cy, cw, ch, strings.clone_to_cstring(pin_crop_png, context.temp_allocator)) {
			_ = composer_add_attachment(&g_app, pin_crop_png)
		}
		render_split_shot(t, true, pp, false, msg1, rep1, "Tighten the vertical padding inside this CTA button by 4pt.", fmt.tprintf("%s/02-phone-pane-pin-mode-dark.png", PHONE_PANE_PNG_OUT))

		// ── 03: Live CUA + Reflex Driving + Reticle + Device Picker Open ─────
		composer_quotes_clear()
		composer_clear_attachments(&g_app)
		pp.mode = .Interact
		pp.pin = {}
		pp.cua_driving = true
		pp.cua_rim_alpha = 1.0
		pp.reflex_status = .Driving
		pp.reflex_connected = true
		pp.cua_action_len = copy(pp.cua_action_buf[:], `Tapped "Continue to Checkout" (0.50, 0.76)`)
		pp.cua_tap_nx = 0.50
		pp.cua_tap_ny = 0.76
		pp.has_cua_tap = true
		msg3 := "Tap Continue to Checkout and verify the confirmation sheet opens.\n\n<side-panes>\nOpen beside this chat:\n- Phone (right): iPhone 17 Pro · sim:A1B2-C3D4 (402x874, portrait) · reflex ready\n</side-panes>"
		rep3 := "Driving sim:A1B2-C3D4 via Reflex. Tapping Continue to Checkout at (0.50, 0.76) and waiting for the payment sheet transition to settle."
		render_split_shot(t, true, pp, true, msg3, rep3, "", fmt.tprintf("%s/03-phone-pane-reflex-active-dark.png", PHONE_PANE_PNG_OUT))

		// ── 04: Chat + Phone split (Light) ───────────────────────────────────
		composer_quotes_clear()
		composer_clear_attachments(&g_app)
		pp.mode = .Interact
		pp.pin = {}
		pp.cua_driving = false
		pp.cua_rim_alpha = 0
		pp.cua_action_len = 0
		pp.has_cua_tap = false
		pp.reflex_status = .Ready
		pp.reflex_connected = false
		load_frame(pp, light_rgba, light_w, light_h, light_hash)
		render_split_shot(t, false, pp, false, msg1, rep1, "", fmt.tprintf("%s/04-phone-pane-split-light.png", PHONE_PANE_PNG_OUT))
	}
}
