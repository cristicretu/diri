package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// DIRI-CUA V2 TESTS
//
// Verifies:
// - Cross-process OS-kernel flock leasing & contention protection
// - Semantic selector resolution & role aliases
// - Hybrid AX + Vision OCR chrome-exclusion heuristic
// - New MCP tools (cua_find, cua_close) and rich action ops (hover, drag,
//   clear, select, scroll_to, menu, wait_for)
// - Enriched verifiable trace metadata (app, delivery, steps, verified)
// - SkyLight availability & HID typing-idle probe
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_v2_semantic_selectors_and_role_aliases :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [5]Ui_Node{
		{role = .Button,     flags = {.Enabled, .Window_Chrome}, bounds = {0.01, 0.01, 0.02, 0.02}, label = "Close", native_id = 1},
		{role = .Button,     flags = {.Enabled, .Window_Chrome}, bounds = {0.04, 0.01, 0.02, 0.02}, label = "Minimize", native_id = 2},
		{role = .Text_Field, flags = {.Enabled, .Editable},      bounds = {0.10, 0.20, 0.50, 0.06}, label = "Search query", native_id = 3},
		{role = .Button,     flags = {.Enabled, .Focusable},     bounds = {0.62, 0.20, 0.14, 0.06}, label = "Submit", native_id = 4},
		{role = .Button,     flags = {.Enabled, .Focusable},     bounds = {0.62, 0.30, 0.14, 0.06}, label = "Submit Order", native_id = 5},
	}
	registry_add_mock(&reg, "mock:sem", .Mock_Surface, "Test Form", "TestApp", nodes[:])

	// Window chrome buttons must NOT count as app content (ensuring hybrid OCR works on canvas apps).
	testing.expect_value(t, count_content_nodes(nodes[:]), 3)
	testing.expect_value(t, count_content_nodes(nodes[:2]), 0)

	// Role aliases
	r_in, ok_in := parse_role_filter("textbox")
	testing.expect(t, ok_in && r_in == .Text_Field)
	r_btn, ok_btn := parse_role_filter("button")
	testing.expect(t, ok_btn && r_btn == .Button)

	_, err := registry_observe(&reg, &sm, "mock:sem", "a1", .Tree, 64, context.temp_allocator)
	testing.expect_value(t, err, "")

	// Act using pure semantic selector {role, name} without passing numeric ref!
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	resp, has := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:sem","agent_id":"a1","actions":[{"op":"fill","role":"textbox","name":"Search","text":"odin cua"},{"op":"click","role":"button","name":"Submit"}]}}}`,
		context.temp_allocator,
	)
	testing.expect(t, has)
	testing.expect(t, strings.contains(resp, `"isError":false`), resp)
	testing.expect(t, strings.contains(resp, "odin cua"), resp)
	testing.expect(t, strings.contains(resp, "clicked"), resp)

	// Exact match must beat substring match ("Submit" hits ref 4, not "Submit Order" ref 5).
	m := registry_find_mock(&reg, "mock:sem")
	testing.expect_value(t, m.nodes[3].value, "clicked")
	testing.expect_value(t, m.nodes[4].value, "")
}

@(test)
test_v2_find_and_rich_actions_parsing :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [4]Ui_Node{
		{role = .Static_Text, flags = {.Enabled},                 bounds = {0.1, 0.1, 0.4, 0.05}, label = "Welcome header", native_id = 10},
		{role = .Text_Field,  flags = {.Enabled, .Editable},      bounds = {0.1, 0.2, 0.4, 0.05}, label = "Email", value = "old@x.com", native_id = 11},
		{role = .Switch,      flags = {.Enabled, .Focusable},     bounds = {0.1, 0.3, 0.1, 0.05}, label = "Dark mode", native_id = 12},
		{role = .Button,      flags = {.Enabled, .Focusable},     bounds = {0.1, 0.4, 0.2, 0.05}, label = "Save settings", native_id = 13},
	}
	registry_add_mock(&reg, "mock:prefs", .Mock_Surface, "Settings", "SettingsApp", nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	// cua_find filters out static text and returns only matching interactive controls.
	resp, ok := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cua_find","arguments":{"surface":"mock:prefs","find":"Save|Dark","agent_id":"a1"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok)
	testing.expect(t, strings.contains(resp, "Save settings"), resp)
	testing.expect(t, strings.contains(resp, "Dark mode"), resp)
	testing.expect(t, !strings.contains(resp, "Welcome header"), resp)

	// Test clear + hover + drag + switch toggle in one atomic batch.
	resp2, ok2 := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:prefs","agent_id":"a1","actions":[{"op":"clear","role":"input","name":"Email"},{"op":"hover","role":"button","name":"Save"},{"op":"click","role":"switch","name":"Dark mode"},{"op":"drag","x0":0.1,"y0":0.2,"x1":0.8,"y1":0.2}]}}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok2)
	testing.expect(t, strings.contains(resp2, `"isError":false`), resp2)
	m := registry_find_mock(&reg, "mock:prefs")
	testing.expect_value(t, m.nodes[1].value, "")
	testing.expect(t, .Checked in m.nodes[2].flags)
}

@(test)
test_v2_cross_process_flock_leasing :: proc(t: ^testing.T) {
	// Verify real OS-kernel flock leasing across two separate processes!
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(tmp) == 0 do tmp = "/tmp"
	cdir := fmt.tprintf("%s/diri-cua-coord-test-%d", tmp, time.to_unix_nanoseconds(time.now()))
	defer _ = os.remove_all(cdir)
	_ = os.set_env("DIRI_CUA_COORD_DIR", cdir)
	defer _ = os.unset_env("DIRI_CUA_COORD_DIR")

	// Process 1 (us) acquires lease on win:99999
	ok1, err1 := coord_lease_acquire("win:99999", "agent-alpha")
	testing.expect(t, ok1 && len(err1) == 0, err1)
	defer coord_lease_release("win:99999")

	// Same agent re-acquiring is idempotent
	ok_same, err_same := coord_lease_acquire("win:99999", "agent-alpha")
	testing.expect(t, ok_same && len(err_same) == 0, err_same)

	// Different agent in same process rejected cleanly
	ok_diff, err_diff := coord_lease_acquire("win:99999", "agent-beta")
	testing.expect(t, !ok_diff && strings.contains(err_diff, "agent-alpha"), err_diff)

	// Spawn a separate `diri-cua call cua_lease` subprocess trying to acquire the SAME surface!
	bin := "../build/cua/diri-cua"
	if os.exists(bin) {
		state, stdout, _, perr := os.process_exec(os.Process_Desc{
			command = {bin, "call", "cua_lease", `{"action":"acquire","surface":"win:99999","agent_id":"agent-gamma"}`},
		}, context.temp_allocator)
		testing.expect(t, perr == nil)
		testing.expect(t, !state.success, string(stdout))
		testing.expect(t, strings.contains(string(stdout), "leased by agent-alpha"), string(stdout))

		// Release lease, then subprocess MUST succeed immediately!
		coord_lease_release("win:99999")
		state2, stdout2, _, perr2 := os.process_exec(os.Process_Desc{
			command = {bin, "call", "cua_lease", `{"action":"acquire","surface":"win:99999","agent_id":"agent-gamma"}`},
		}, context.temp_allocator)
		testing.expect(t, perr2 == nil)
		testing.expect(t, state2.success, string(stdout2))
		testing.expect(t, strings.contains(string(stdout2), `"ok":true`), string(stdout2))
	}
}

@(test)
test_v2_skylight_and_permissions_report :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	resp, ok := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"check_permissions","arguments":{}}}`, context.temp_allocator)
	testing.expect(t, ok)
	when ODIN_OS == .Linux {
		testing.expect(t, strings.contains(resp, `\"skylight\":`), resp)
	} else {
		testing.expect(t, strings.contains(resp, `\"skylight\":true`), resp)
	}
	testing.expect(t, strings.contains(resp, `\"hid_typing_idle_sec\":`), resp)
	testing.expect(t, strings.contains(resp, `\"rss_mb\":`), resp)
}

@(test)
test_v2_enriched_trace_metadata :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := [1]Ui_Node{{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.1, 0.2, 0.08}, label = "Go", native_id = 42}}
	registry_add_mock(&reg, "mock:tr", .Mock_Surface, "Demo", "MyCoolApp", nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	resp, ok := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"cua_act","arguments":{"surface":"mock:tr","actions":[{"op":"click","name":"Go"}]}}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok)
	testing.expect(t, strings.contains(resp, `"diri.cua/app":"MyCoolApp"`), resp)
	testing.expect(t, strings.contains(resp, `"diri.cua/backend":"desktop"`), resp)
	testing.expect(t, strings.contains(resp, `"diri.cua/ms":`), resp)
}

@(test)
test_v2_device_hub_canvas_crop_and_chrome :: proc(t: ^testing.T) {
	// Simulated Apple Device Hub AX tree with left Sidebar open + toolbar + bottom phone bar.
	ax := [?]Ui_Node{
		{role = .Button,   bounds = {0.180, 0.000, 0.041, 0.056}, label = "Hide Sidebar", native_id = 101},
		{role = .Generic,  bounds = {0.572, 0.000, 0.042, 0.056}, label = "Capture Keyboard", native_id = 102},
		{role = .Checkbox, bounds = {0.579, 0.013, 0.033, 0.030}, label = "Capture Keyboard", native_id = 103},
		{role = .Table,    bounds = {0.000, 0.105, 0.225, 0.895}, label = "Sidebar", native_id = 104},
		{role = .Cell,     bounds = {0.010, 0.160, 0.200, 0.050}, label = "Cristian's iPhone", native_id = 105},
		{role = .Button,   bounds = {0.561, 0.957, 0.030, 0.030}, label = "Home", native_id = 106},
		{role = .Button,   bounds = {0.598, 0.957, 0.030, 0.030}, label = "Screenshot", native_id = 107},
		{role = .Button,   bounds = {0.634, 0.953, 0.034, 0.039}, label = "Rotate Left", native_id = 108},
	}

	cx, cy, cw, ch, chrome := iphone_mirror_canvas_and_chrome("Device Hub", ax[:], context.temp_allocator)
	testing.expect(t, cx > 0.225 && cx < 0.25, "sidebar should be cropped out on left")
	testing.expect(t, cy >= 0.06 && cy < 0.08, "top toolbar should be cropped out")
	testing.expect(t, cy + ch <= 0.952 && cy + ch > 0.90, "bottom chrome bar should be cropped out")
	testing.expect(t, cx + cw > 0.99, "right side of phone canvas should remain full")
	testing.expect_value(t, len(chrome), 2)
	testing.expect_value(t, chrome[0].label, "Home")
	testing.expect_value(t, chrome[0].native_id, u64(106))
	testing.expect_value(t, chrome[1].label, "Rotate Left")

	// Device Hub with sidebar hidden keeps full width.
	ax_no_sb := [?]Ui_Node{
		{role = .Button, bounds = {0.080, 0.000, 0.041, 0.056}, label = "Show Sidebar", native_id = 201},
		{role = .Button, bounds = {0.460, 0.955, 0.030, 0.030}, label = "Home", native_id = 202},
	}
	cx2, _, cw2, _, chrome2 := iphone_mirror_canvas_and_chrome("Device Hub", ax_no_sb[:], context.temp_allocator)
	testing.expect(t, cx2 == 0.0 && cw2 == 1.0, "no sidebar means full width crop")
	testing.expect_value(t, len(chrome2), 1)

	// iPhone Mirroring (ScreenContinuity) has no sidebar crop.
	cx3, cy3, cw3, _, _ := iphone_mirror_canvas_and_chrome("iPhone Mirroring", nil, context.temp_allocator)
	testing.expect(t, cx3 == 0.0 && cw3 == 1.0 && cy3 < 0.05)
}

@(test)
test_v2_iphone_mirror_scroll_coords :: proc(t: ^testing.T) {
	snap: Ui_Snapshot
	ocr_nodes := [?]Ui_Node{
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.45, 0.20, 0.12, 0.03}, label = "General"},
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.65, 0.50, 0.12, 0.03}, label = "Idioma"},
	}
	snap.nodes = ocr_nodes[:]

	// Scroll down (dy > 0) drags finger UP (y0 > y1), centered on OCR span (0.45..0.77 -> 0.61).
	x0, y0, x1, y1 := iphone_mirror_scroll_coords(&snap, "Device Hub", nil, 0, 0, 0, 420)
	testing.expect(t, abs(x0 - 0.61) < 0.02 && abs(x1 - 0.61) < 0.02, "scroll should center on mirrored phone")
	testing.expect(t, y0 > y1 + 0.30, "scroll down must swipe upward")

	// Scroll up (dy < 0) drags finger DOWN (y0 < y1).
	_, uy0, _, uy1 := iphone_mirror_scroll_coords(&snap, "Device Hub", nil, 0, 0, 0, -420)
	testing.expect(t, uy1 > uy0 + 0.30, "scroll up must swipe downward")

	// Horizontal scroll right (dx > 0) drags finger LEFT (x0 > x1).
	hx0, hy0, hx1, hy1 := iphone_mirror_scroll_coords(&snap, "Device Hub", nil, 0, 0, 300, 0)
	testing.expect(t, hx0 > hx1 + 0.15 && hy0 == hy1, "horizontal scroll right must swipe left")
}

@(test)
test_v2_iphone_homescreen_icon_tap_lift :: proc(t: ^testing.T) {
	snap: Ui_Snapshot
	nodes := [?]Ui_Node{
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.48, 0.625, 0.04, 0.015}, label = "• diri"},
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.71, 0.720, 0.05, 0.016}, label = "Ajustes"},
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.70, 0.370, 0.05, 0.050}, label = "R"},
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.58, 0.765, 0.07, 0.018}, label = "Q Búsqueda"},
	}
	snap.nodes = nodes[:]

	// Compact Home Screen app captions lift upward onto the 60x60 icon square above them.
	y_diri := iphone_mirror_adjust_tap_y(&snap, "Device Hub", &nodes[0], 0.50, 0.632)
	testing.expect(t, y_diri < 0.60 && y_diri > 0.57, "diri caption should lift onto icon center")

	y_settings := iphone_mirror_adjust_tap_y(&snap, "Device Hub", &nodes[1], 0.735, 0.728)
	testing.expect(t, y_settings < 0.695 && y_settings > 0.67, "Ajustes caption should lift onto icon center")

	// Tall text rendered inside an icon (h >= 0.024) stays untouched.
	y_icon_glyph := iphone_mirror_adjust_tap_y(&snap, "Device Hub", &nodes[2], 0.725, 0.395)
	testing.expect_value(t, y_icon_glyph, f32(0.395))

	// Search pill itself (y >= 0.74) stays untouched.
	y_search := iphone_mirror_adjust_tap_y(&snap, "Device Hub", &nodes[3], 0.615, 0.774)
	testing.expect_value(t, y_search, f32(0.774))

	// Regression: TikTok profile with "Google"/"Gemini" video caption near y=0.75 must NOT
	// false-positive as Home Screen Search pill and lift "Mensajes" or "Aceptar".
	tiktok_profile: Ui_Snapshot
	tp_nodes := [?]Ui_Node{
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.62, 0.378, 0.055, 0.016}, label = "Mensajes"},
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.59, 0.596, 0.048, 0.016}, label = "Aceptar"},
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.60, 0.752, 0.045, 0.015}, label = "Google"},
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.60, 0.768, 0.045, 0.015}, label = "Gemini"},
	}
	tiktok_profile.nodes = tp_nodes[:]
	testing.expect_value(t, iphone_mirror_adjust_tap_y(&tiktok_profile, "Device Hub", &tp_nodes[0], 0.648, 0.386), f32(0.386))
	testing.expect_value(t, iphone_mirror_adjust_tap_y(&tiktok_profile, "Device Hub", &tp_nodes[1], 0.614, 0.604), f32(0.604))

	// Regression: TikTok DM composer "Mensaje..." at y=0.738 must never self-match or lift.
	tiktok_dm: Ui_Snapshot
	dm_nodes := [?]Ui_Node{
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.54, 0.270, 0.14, 0.018}, label = "Carina | UK UGC CREATOR"},
		{role = .Button, flags = {.Enabled, .Ocr_Derived}, bounds = {0.52, 0.738, 0.05, 0.015}, label = "Mensaje..."},
	}
	tiktok_dm.nodes = dm_nodes[:]
	testing.expect_value(t, iphone_mirror_adjust_tap_y(&tiktok_dm, "Device Hub", &dm_nodes[1], 0.545, 0.745), f32(0.745))

	// Positive: localized Home Screen Search pills are recognized accurately.
	testing.expect(t, iphone_is_homescreen_search_pill_label("Q Search"))
	testing.expect(t, iphone_is_homescreen_search_pill_label("Q Búsqueda"))
	testing.expect(t, iphone_is_homescreen_search_pill_label("Buscar"))
	testing.expect(t, iphone_is_homescreen_search_pill_label("Rechercher"))
	testing.expect(t, !iphone_is_homescreen_search_pill_label("Google"))
	testing.expect(t, !iphone_is_homescreen_search_pill_label("Mensaje..."))
	testing.expect(t, !iphone_is_homescreen_search_pill_label("916 seguidores"))

	// Semantic OR-alternatives (`Mensajes|Message|Say hi`) match cleanly across locales.
	n_msg, ok_msg := snapshot_find_semantic(&tiktok_profile, "", "Message|Mensajes|Say hi")
	testing.expect(t, ok_msg && n_msg != nil && n_msg.label == "Mensajes")
	n_dm, ok_dm := snapshot_find_semantic(&tiktok_dm, "", "Send a message|Mensaje")
	testing.expect(t, ok_dm && n_dm != nil && n_dm.label == "Mensaje...")
}

@(test)
test_v2_session_idle_lease_release :: proc(t: ^testing.T) {
	sm: Session_Manager
	session_manager_init(&sm, false)
	defer session_manager_destroy(&sm)

	s1, err1 := session_acquire(&sm, "mock:idle-phone", "agent-0")
	testing.expect_value(t, err1, "")
	s2, err2 := session_acquire(&sm, "mock:rec-phone", "agent-0")
	testing.expect_value(t, err2, "")
	testing.expect_value(t, session_active_count(&sm), 2)

	// Force both to look stale (2 minutes idle), but protect s2 via skip_surface.
	s1.last_used_at = time.time_add(time.now(), -120 * time.Second)
	s2.last_used_at = time.time_add(time.now(), -120 * time.Second)

	n := session_release_idle(&sm, 90 * time.Second, "mock:rec-phone")
	testing.expect_value(t, n, 1)
	testing.expect_value(t, session_active_count(&sm), 1)
	testing.expect(t, session_find_by_surface(&sm, "mock:idle-phone") == nil)
	testing.expect(t, session_find_by_surface(&sm, "mock:rec-phone") != nil)
}

@(test)
test_v2_select_best_app_window_skips_accessory_views :: proc(t: ^testing.T) {
	make_win :: proc(wid: u32, pid: i32, w, h: f32, onscreen, mirror: bool, title: string) -> Cua_Window_Info {
		wi := Cua_Window_Info{window_id = wid, pid = pid, w = w, h = h, is_onscreen = onscreen, is_iphone_mirror = mirror}
		n := min(len(title), len(wi.title) - 1)
		copy(wi.title[:n], title[:n])
		return wi
	}

	// TextEdit: auxiliary Save Panel Accessory View listed first must lose to Open/Untitled.
	wins := [?]Cua_Window_Info{
		make_win(101, 500, 420, 120, false, false, "Save Panel Accessory View"),
		make_win(102, 500, 720, 540, true, false, "Open"),
		make_win(103, 500, 760, 600, true, false, "Untitled"),
	}
	wid, mirror := select_best_app_window(wins[:], 500)
	testing.expect_value(t, wid, u32(103))
	testing.expect_value(t, mirror, false)

	// Device Hub: preserves mirror flag for mirror:<wid> surface prefix.
	dh := [?]Cua_Window_Info{
		make_win(201, 600, 1065, 930, true, true, "Cristian's iPhone"),
	}
	wid2, mirror2 := select_best_app_window(dh[:], 600)
	testing.expect_value(t, wid2, u32(201))
	testing.expect_value(t, mirror2, true)
}

@(test)
test_v2_compact_snapshot_sorts_before_truncation :: proc(t: ^testing.T) {
	raw := make([dynamic]Ui_Node, 0, 60, context.temp_allocator)
	// 50 sidebar rows emitted BEFORE the top toolbar Search field (like macOS System Settings).
	for i in 0 ..< 50 {
		append(&raw, Ui_Node{
			role = .Row,
			flags = {.Enabled},
			bounds = {0.02, 0.12 + f32(i) * 0.015, 0.25, 0.014},
			label = fmt.tprintf("Sidebar Item %d", i),
			native_id = u64(100 + i),
		})
	}
	// Top Search input emitted LAST in AX traversal order at y=0.02.
	append(&raw, Ui_Node{
		role = .Text_Field,
		flags = {.Enabled, .Editable, .Focusable},
		bounds = {0.04, 0.02, 0.20, 0.03},
		label = "Search",
		native_id = 999,
	})

	snap: Ui_Snapshot
	compact_nodes_into_snapshot(raw[:], &snap, 20, context.temp_allocator)
	testing.expect_value(t, len(snap.nodes), 20)
	found_search := false
	for n in snap.nodes {
		if n.label == "Search" && n.role == .Text_Field {
			found_search = true
			break
		}
	}
	testing.expect(t, found_search, "top toolbar Search input must survive max_nodes truncation")
}

@(test)
test_v2_semantic_numeric_guard_and_iframe_border_offset :: proc(t: ^testing.T) {
	// Semantic JS must require numeric tokens to match (e.g. "Approve #420" must not fuzzy-click "Approve #0").
	js := ab_semantic_js("button", "Approve #420", 0)
	testing.expect(t, strings.contains(js, `nums.every(nm => ln.includes(nm))`), "numeric token guard missing in ab_semantic_js")

	// URL origin helper extracts scheme://host[:port] cleanly for OOPIF frame headers.
	testing.expect_value(t, ab_url_origin("http://localhost:55854/card-frame?x=1"), "http://localhost:55854")
	testing.expect_value(t, ab_url_origin("https://js.stripe.com/v3/elements-inner-card.html"), "https://js.stripe.com")
}

@(test)
test_v2_select_best_app_window_prefers_opened_file_title :: proc(t: ^testing.T) {
	make_win :: proc(wid: u32, pid: i32, w, h: f32, onscreen: bool, title: string) -> Cua_Window_Info {
		wi := Cua_Window_Info{window_id = wid, pid = pid, w = w, h = h, is_onscreen = onscreen}
		n := min(len(title), len(wi.title) - 1)
		copy(wi.title[:n], title[:n])
		return wi
	}

	testing.expect_value(t, open_file_prefer_title("/tmp/dir/vendor-invoice.pdf"), "vendor-invoice.pdf")
	testing.expect_value(t, open_file_prefer_title("file:///Users/test/audit.txt"), "audit.txt")
	testing.expect_value(t, open_file_prefer_title("https://example.com/a.pdf"), "")

	// Preview has a larger pre-existing window ("cmp-dark.png") plus the newly opened PDF ("vendor-invoice.pdf").
	wins := [?]Cua_Window_Info{
		make_win(301, 700, 1400, 900, true, "cmp-dark.png"),
		make_win(302, 700, 680, 780, true, "vendor-invoice.pdf (1 page)"),
	}
	wid, _, matched := select_best_app_window_ex(wins[:], 700, "vendor-invoice.pdf")
	testing.expect_value(t, wid, u32(302))
	testing.expect_value(t, matched, true)

	// Hidden file extension in window title ("audit-report" for "audit-report.txt") still matches.
	wins2 := [?]Cua_Window_Info{
		make_win(401, 701, 900, 700, true, "old-note.txt"),
		make_win(402, 701, 600, 400, true, "audit-report"),
	}
	wid2, _, matched2 := select_best_app_window_ex(wins2[:], 701, "audit-report.txt")
	testing.expect_value(t, wid2, u32(402))
	testing.expect_value(t, matched2, true)
}

@(test)
test_v2_snapshot_walker_and_dropzone_fallback :: proc(t: ^testing.T) {
	// Snapshot walker must use O(N) leaf fast-path, skip MathJax assistive MathML, and cover >1500-line pages.
	testing.expect(t, strings.contains(AB_SNAPSHOT_JS, "out.length > 6000"), "snapshot cap must support long pages like Wikipedia")
	testing.expect(t, strings.contains(AB_SNAPSHOT_JS, "MJX-ASSISTIVE-MML"), "snapshot walker must skip duplicate MathJax assistive DOM")
	testing.expect(t, strings.contains(AB_SNAPSHOT_JS, "childElementCount === 0"), "snapshot walker must short-circuit leaf elements")

	// Session vision_mode flag starts false and resets cleanly on release.
	sm: Session_Manager
	session_manager_init(&sm, false)
	defer session_manager_destroy(&sm)
	s, err := session_acquire(&sm, "mock:vision-sticky", "a1")
	testing.expect_value(t, err, "")
	testing.expect_value(t, s.vision_mode, false)
	s.vision_mode = true
	testing.expect_value(t, s.vision_mode, true)
	session_release(&sm, "mock:vision-sticky", "a1")
	s2, err2 := session_acquire(&sm, "mock:vision-sticky", "a1")
	testing.expect_value(t, err2, "")
	testing.expect_value(t, s2.vision_mode, false)
}

@(test)
test_reflex_moonshot_oss_seams :: proc(t: ^testing.T) {
	// 1. Parse wait_stable, spatial graph click, checkpoint, and rewind ops via MCP action parser.
	raw := `[
		{"op":"wait_stable","quiet_ms":65,"timeout_ms":1500,"wait_motion_first":true},
		{"op":"click","anchor":"Invoice #402","relation":"right_of","target_kind":"icon"},
		{"op":"checkpoint","name":"before_edit"},
		{"op":"rewind","steps":2,"to_checkpoint":"before_edit","verify_visual":true}
	]`
	parsed, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	testing.expect_value(t, perr, json.Error.None)
	arr := parsed.(json.Array)
	acts := mcp_parse_actions_array(arr, context.temp_allocator)
	testing.expect_value(t, len(acts), 4)

	ws, is_ws := acts[0].(Act_Wait_Idle)
	testing.expect(t, is_ws, "wait_stable must parse as Act_Wait_Idle")
	testing.expect_value(t, ws.stable, true)
	testing.expect_value(t, ws.quiet_ms, u16(65))
	testing.expect_value(t, ws.timeout_ms, u16(1500))
	testing.expect_value(t, ws.wait_motion_first, true)

	cl, is_cl := acts[1].(Act_Click)
	testing.expect(t, is_cl, "spatial click must parse as Act_Click")
	testing.expect_value(t, cl.anchor, "Invoice #402")
	testing.expect_value(t, cl.relation, "right_of")
	testing.expect_value(t, cl.target_kind, "icon")

	ck, is_ck := acts[2].(Act_Rewind)
	testing.expect(t, is_ck, "checkpoint must parse as Act_Rewind")
	testing.expect_value(t, ck.save_checkpoint, "before_edit")

	rw, is_rw := acts[3].(Act_Rewind)
	testing.expect(t, is_rw, "rewind must parse as Act_Rewind")
	testing.expect_value(t, rw.steps, 2)
	testing.expect_value(t, rw.to_checkpoint, "before_edit")
	testing.expect_value(t, rw.verify_visual, true)

	// 2. Sidecar IPC helpers degrade cleanly to no-op/false when no socket is present.
	old_sock := os.get_env("DIRI_REFLEX_SOCKET", context.temp_allocator)
	old_bin  := os.get_env("DIRI_REFLEX_BIN", context.temp_allocator)
	os.set_env("DIRI_REFLEX_SOCKET", "/tmp/diri-reflex-nonexistent-moonshot-test.sock")
	os.set_env("DIRI_REFLEX_BIN", "/tmp/diri-reflex-nonexistent-bin")
	defer {
		if len(old_sock) > 0 { os.set_env("DIRI_REFLEX_SOCKET", old_sock) } else { os.unset_env("DIRI_REFLEX_SOCKET") }
		if len(old_bin) > 0  { os.set_env("DIRI_REFLEX_BIN", old_bin) }   else { os.unset_env("DIRI_REFLEX_BIN") }
	}

	_, _, sup := reflex_sidecar_wait_stable(123, 456)
	testing.expect_value(t, sup, false)
	_, _, _, gok := reflex_sidecar_graph_query(123, 456, "Subject", "below", "input")
	testing.expect_value(t, gok, false)
	_, _, dok := reflex_sidecar_decide("Classify", "Accept cookies", []string{"cookie", "login"})
	testing.expect_value(t, dok, false)
	_, _, rok := reflex_sidecar_rewind(123, 1)
	testing.expect_value(t, rok, false)
}

@(test)
test_spatial_annotate_and_yield_threshold :: proc(t: ^testing.T) {
	// 1. Parse all spatial annotation ops (`box`, `arrow`, `ring`, `callout`, `clear_annotations`)
	raw := `[
		{"op":"annotate","kind":"box","x":0.2,"y":0.3,"w":0.4,"h":0.1,"step":1,"label":"Enable Reflex","detail":"Runs locally","color":"#2563EB","duration_ms":5000},
		{"op":"annotate","kind":"arrow","from_x":0.4,"from_y":0.7,"x":0.6,"y":0.4,"step":2,"label":"Pick model"},
		{"op":"annotate","kind":"ring","role":"button","name":"Apply","step":3,"label":"Save"},
		{"op":"clear_annotations"}
	]`
	parsed, perr := json.parse_string(raw, .JSON, false, context.temp_allocator)
	testing.expect(t, perr == .None, "annotate JSON must parse")
	acts := mcp_parse_actions_array(parsed.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 4)

	a0, ok0 := acts[0].(Act_Annotate)
	testing.expect(t, ok0, "first action must be Act_Annotate")
	testing.expect_value(t, a0.kind, "box")
	testing.expect_value(t, a0.step, 1)
	testing.expect_value(t, a0.label, "Enable Reflex")
	testing.expect_value(t, a0.detail, "Runs locally")
	testing.expect_value(t, a0.color, "#2563EB")
	testing.expect_value(t, a0.duration_ms, 5000)

	a1, ok1 := acts[1].(Act_Annotate)
	testing.expect(t, ok1, "second action must be Act_Annotate arrow")
	testing.expect_value(t, a1.kind, "arrow")
	testing.expect_value(t, a1.has_from, true)
	testing.expect_value(t, a1.step, 2)

	a2, ok2 := acts[2].(Act_Annotate)
	testing.expect(t, ok2, "third action must be Act_Annotate ring")
	testing.expect_value(t, a2.kind, "ring")
	testing.expect_value(t, a2.role, "button")
	testing.expect_value(t, a2.name, "Apply")

	a3, ok3 := acts[3].(Act_Annotate)
	testing.expect(t, ok3, "fourth action must be Act_Annotate clear")
	testing.expect_value(t, a3.clear, true)

	// 2. Physical human-takeover displacement threshold:
	// - Desk jitter (<14 pt net within 250 ms) must NOT trigger yield
	// - Drift spread across >250 ms rolling window resets and does NOT trigger yield
	// - Deliberate pointer movement (>=14 pt within 250 ms) MUST trigger yield
	acc_dx: f32 = 0
	acc_dy: f32 = 0
	win_start: f64 = 0
	testing.expect_value(t, cua_hal_yield_eval_motion(3.0, 2.0, &acc_dx, &acc_dy, &win_start, 10.00), false)
	testing.expect_value(t, cua_hal_yield_eval_motion(-2.5, -1.5, &acc_dx, &acc_dy, &win_start, 10.08), false)
	testing.expect_value(t, cua_hal_yield_eval_motion(8.0, 0.0, &acc_dx, &acc_dy, &win_start, 10.15), false)
	// Window expired (>250ms later): accumulator resets, so 10pt alone shouldn't trigger
	testing.expect_value(t, cua_hal_yield_eval_motion(10.0, 0.0, &acc_dx, &acc_dy, &win_start, 10.50), false)
	// Deliberate swipe (+6pt more within 50ms -> 16pt >= 14pt): triggers yield!
	testing.expect_value(t, cua_hal_yield_eval_motion(6.0, 0.0, &acc_dx, &acc_dy, &win_start, 10.55), true)
}
