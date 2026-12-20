package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// IN-TRAVERSAL AX QUERY MATCH BUDGETING & CLOSED-MENU COLLAPSING TESTS
//
// Covers trycua/cua #9049 (in-traversal query budgeting past dense 400+ row tables)
// and #4892 (collapsed closed menus on default unfiltered window/app reads).
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_ax_query_mock_dense_420_rows_and_or_terms :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	nodes := make([dynamic]Ui_Node, 0, 425, context.temp_allocator)
	// 420 dense table rows BEFORE the footer controls (well past MAX_NODES = 256).
	for i in 1 ..= 420 {
		append(&nodes, Ui_Node{
			role          = .Row,
			flags         = {.Enabled},
			bounds        = {0.02, 0.05 + f32(i % 40) * 0.018, 0.96, 0.017},
			label         = fmt.tprintf("Ledger Row %03d — Pending Audit", i),
			automation_id = fmt.tprintf("dense_row_%03d", i),
			native_id     = u64(1000 + i),
		})
	}
	append(&nodes, Ui_Node{
		role          = .Button,
		flags         = {.Enabled, .Focusable},
		bounds        = {0.04, 0.92, 0.30, 0.05},
		label         = "Confirm Footer Action",
		automation_id = "footer_confirm_btn",
		native_id     = 9001,
	})
	append(&nodes, Ui_Node{
		role          = .Static_Text,
		flags         = {.Enabled},
		bounds        = {0.40, 0.93, 0.50, 0.04},
		label         = "Status: Ready for Dispatch",
		automation_id = "footer_status_bar",
		native_id     = 9002,
	})
	registry_add_mock(&reg, "mock:dense420", .Mock_Surface, "Dense Ledger", "DenseApp", nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm}

	// 1. Unfiltered read hits MAX_NODES (256) and truncates BEFORE the footer button.
	unfiltered, uerr := registry_observe(&reg, &sm, "mock:dense420", "a1", .Tree, MAX_NODES, context.temp_allocator)
	testing.expect_value(t, uerr, "")
	testing.expect(t, !strings.contains(unfiltered, "Confirm Footer Action"), "unfiltered 256-cap must truncate footer past 420 rows")

	// 2. cua_find with query finds the footer button past 420 rows in 1 call with tiny payload.
	f_resp, f_ok := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cua_find","arguments":{"surface":"mock:dense420","find":"Confirm Footer","agent_id":"a1"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, f_ok)
	testing.expect(t, strings.contains(f_resp, "Confirm Footer Action"), f_resp)
	testing.expect(t, !strings.contains(f_resp, "Ledger Row 001"), f_resp)
	testing.expect(t, len(f_resp) < len(unfiltered) / 10, "queried payload must be >10x smaller than unfiltered dump")

	// 3. Multi-term `|` OR-query via cua_observe(find: ...) finds BOTH footer button and status bar.
	o_resp, o_ok := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cua_observe","arguments":{"surface":"mock:dense420","mode":"tree","find":"Confirm Footer | Ready for Dispatch","agent_id":"a1"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, o_ok)
	testing.expect(t, strings.contains(o_resp, "Confirm Footer Action"), o_resp)
	testing.expect(t, strings.contains(o_resp, "Status: Ready for Dispatch"), o_resp)

	// 4. Query by automation_id works case-insensitively past 420 rows.
	id_resp, id_ok := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cua_find","arguments":{"surface":"mock:dense420","find":"FOOTER_CONFIRM_BTN","agent_id":"a1"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, id_ok)
	testing.expect(t, strings.contains(id_resp, "Confirm Footer Action"), id_resp)

	// 5. Combined role + find filter matches only the requested role.
	rf_resp, rf_ok := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"cua_find","arguments":{"surface":"mock:dense420","role":"button","find":"Confirm Footer|Ready for Dispatch","agent_id":"a1"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, rf_ok)
	testing.expect(t, strings.contains(rf_resp, "Confirm Footer Action"), rf_resp)
	testing.expect(t, !strings.contains(rf_resp, "Status: Ready for Dispatch"), rf_resp)
}

@(test)
test_ax_closed_menu_collapsing_summary_note :: proc(t: ^testing.T) {
	snap := Ui_Snapshot{
		seq        = 1,
		surface_id = "win:77",
		kind       = .Desktop_Window,
		title      = "Editor",
		url_or_app = "EditorApp",
		nodes      = []Ui_Node{
			{ref = 1, role = .Menu_Item, flags = {.Enabled, .Menu_Collapsed}, label = "File"},
			{ref = 2, role = .Menu_Item, flags = {.Enabled, .Menu_Collapsed}, label = "Edit"},
			{ref = 3, role = .Menu_Item, flags = {.Enabled, .Menu_Collapsed}, label = "Tools"},
			{ref = 4, role = .Button,    flags = {.Enabled, .Focusable},      label = "Save"},
		},
	}

	// Default unfiltered read emits top-level titles + compact summary note.
	unfiltered := format_snapshot_tree(&snap, context.temp_allocator)
	testing.expect(t, strings.contains(unfiltered, `@1 menu   "File"`), unfiltered)
	testing.expect(t, strings.contains(unfiltered, `@2 menu   "Edit"`), unfiltered)
	testing.expect(t, strings.contains(unfiltered, `@3 menu   "Tools"`), unfiltered)
	testing.expect(t, strings.contains(unfiltered, `note: 3 closed menus collapsed (File, Edit, Tools)`), unfiltered)

	// Queried read omits the collapsed-menus summary note and returns only matched lines.
	queried := format_snapshot_tree(&snap, context.temp_allocator, "Save")
	testing.expect(t, strings.contains(queried, `@4 btn    "Save"`), queried)
	testing.expect(t, !strings.contains(queried, "closed menus collapsed"), queried)

	// Window with no collapsed menus emits zero summary note.
	plain_snap := Ui_Snapshot{
		seq        = 2,
		surface_id = "win:78",
		kind       = .Desktop_Window,
		title      = "Plain",
		url_or_app = "PlainApp",
		nodes      = []Ui_Node{
			{ref = 1, role = .Button, flags = {.Enabled, .Focusable}, label = "OK"},
		},
	}
	plain_out := format_snapshot_tree(&plain_snap, context.temp_allocator)
	testing.expect(t, !strings.contains(plain_out, "closed menu"), plain_out)
}

@(private = "file")
dense_fixture_source :: proc() -> string {
	for p in ([2]string{"tests/dense_table_fixture.m", "cua/tests/dense_table_fixture.m"}) {
		if os.exists(p) do return p
	}
	return ""
}

@(private = "file")
dense_fixture_log :: proc(log_path: string) -> string {
	data, err := os.read_entire_file(log_path, context.temp_allocator)
	if err != nil do return ""
	return string(data)
}

@(private = "file")
dense_fixture_wait :: proc(log_path, needle: string, ms: int) -> bool {
	for i := 0; i < ms / 50; i += 1 {
		if strings.contains(dense_fixture_log(log_path), needle) do return true
		time.sleep(50 * time.Millisecond)
	}
	return strings.contains(dense_fixture_log(log_path), needle)
}

@(test)
test_ax_live_dense_400_rows_in_traversal_query_and_closed_menus :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	if !cua_hal_check_permissions().accessibility do return

	src := dense_fixture_source()
	if !testing.expect(t, len(src) > 0, "tests/dense_table_fixture.m not found (run tests from cua/)") do return

	root := fmt.tprintf("%s/diri-cua-dense-%d", cua_tmp_dir(), os.get_pid())
	bundle := fmt.tprintf("%s/DenseFixture.app", root)
	log_path := fmt.tprintf("%s.log", bundle)
	macos_dir := fmt.tprintf("%s/Contents/MacOS", bundle)
	_ = os.make_directory_all(macos_dir)
	defer {
		_, _, _, _ = os.process_exec(os.Process_Desc{command = {
			"/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
			"-u", bundle,
		}}, context.temp_allocator)
		_ = os.remove_all(root)
	}

	plist := fmt.tprintf(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.diri.cua-dense-fixture.%d</string>
<key>CFBundleExecutable</key><string>DenseFixture</string>
<key>CFBundleName</key><string>DenseFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>CFBundleDocumentTypes</key><array><dict>
<key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSItemContentTypes</key><array><string>public.data</string></array>
</dict></array>
</dict></plist>`, os.get_pid())
	_ = os.write_entire_file(fmt.tprintf("%s/Contents/Info.plist", bundle), transmute([]u8)plist)

	st, _, serr, cerr := os.process_exec(os.Process_Desc{command = {
		"/usr/bin/clang", "-fobjc-arc", "-mmacosx-version-min=14.0", "-framework", "Cocoa",
		src, "-o", fmt.tprintf("%s/DenseFixture", macos_dir),
	}}, context.temp_allocator)
	if !testing.expectf(t, cerr == nil && st.exited && st.exit_code == 0, "dense fixture must compile: %s", string(serr)) do return

	doc := fmt.tprintf("%s/trigger.txt", root)
	_ = os.write_entire_file(doc, transmute([]u8)string("dense"))

	front_before := cua_hal_frontmost_pid()
	rep := open_target(nil, doc, bundle, false, context.temp_allocator)
	if !testing.expectf(t, rep.ok && rep.pid > 0, "dense fixture open failed: %s", rep.error) do return
	pid := rep.pid
	defer _ = cua_hal_close_window_or_app(pid, 0, true, nil, 0)

	if !testing.expect(t, dense_fixture_wait(log_path, "window wid=", 5000), "dense fixture window must launch") do return
	testing.expect_value(t, cua_hal_frontmost_pid(), front_before)

	// Resolve live window_id via HAL window list.
	wid: u32 = 0
	for _ in 0 ..< 20 {
		wins: [128]Cua_Window_Info
		wn := cua_hal_list_windows(&wins[0], i32(len(wins)))
		for i in 0 ..< int(wn) {
			if wins[i].pid == pid {
				wid = wins[i].window_id
				break
			}
		}
		if wid != 0 do break
		time.sleep(50 * time.Millisecond)
	}
	if !testing.expect(t, wid != 0, "dense fixture window must appear in cua_hal_list_windows") do return

	// 1. BEFORE FIX (unfiltered 256-cap): footer button past 420 rows MUST be truncated/missed!
	raw_unfiltered: [MAX_NODES]Cua_Raw_Node
	un_cnt := cua_hal_read_ax_tree(pid, wid, &raw_unfiltered[0], MAX_NODES, 24, 1500)
	testing.expectf(t, un_cnt == MAX_NODES, "unfiltered walk should saturate 256-node cap on 420+ rows, got %d", un_cnt)
	unfiltered_has_footer := false
	unfiltered_has_hidden_popup_opt := false
	unfiltered_has_collapsed_flag := false
	for i in 0 ..< int(un_cnt) {
		lbl := cstr_buf_to_string(raw_unfiltered[i].label[:])
		if strings.contains(lbl, "Confirm Footer Action") do unfiltered_has_footer = true
		if strings.contains(lbl, "Scope Option 05") || strings.contains(lbl, "Scope Hidden Target") {
			unfiltered_has_hidden_popup_opt = true
		}
		if (transmute(Node_Flags)raw_unfiltered[i].flags & {.Menu_Collapsed}) != {} {
			unfiltered_has_collapsed_flag = true
		}
	}
	testing.expect(t, !unfiltered_has_footer, "unfiltered 256-cap must truncate Confirm Footer Action past 420 rows")
	testing.expect(t, !unfiltered_has_hidden_popup_opt, "closed NSPopUpButton must not expand hidden menu items on default read")

	// 2. AFTER FIX: in-traversal query finds "Confirm Footer Action" past 420 rows at zero cost for skipped rows!
	raw_q: [MAX_NODES]Cua_Raw_Node
	q_cnt := cua_hal_read_ax_tree_ex(pid, wid, &raw_q[0], MAX_NODES, 24, 1500, "Confirm Footer")
	testing.expectf(t, q_cnt == 1, "query 'Confirm Footer' should return exactly 1 match, got %d", q_cnt)
	if q_cnt >= 1 {
		testing.expect_value(t, cstr_buf_to_string(raw_q[0].label[:]), "Confirm Footer Action")
		testing.expect_value(t, cstr_buf_to_string(raw_q[0].automation_id[:]), "footer_confirm_btn")
	}

	// 3. Multi-term `|` OR-query finds BOTH footer button and status bar past 420 rows!
	raw_or: [MAX_NODES]Cua_Raw_Node
	or_cnt := cua_hal_read_ax_tree_ex(pid, wid, &raw_or[0], MAX_NODES, 24, 1500, "footer_confirm_btn | Ready for Dispatch")
	testing.expectf(t, or_cnt == 2, "multi-term OR query should return 2 matches, got %d", or_cnt)

	// 4. Timeout bound check: tiny 1ms timeout returns promptly without hanging.
	t0 := time.now()
	raw_to: [MAX_NODES]Cua_Raw_Node
	_ = cua_hal_read_ax_tree_ex(pid, wid, &raw_to[0], MAX_NODES, 24, 1, "NonExistentControlXYZ")
	to_ms := time.duration_milliseconds(time.diff(t0, time.now()))
	testing.expectf(t, to_ms < 250.0, "1ms timeout walk must exit promptly, took %.2f ms", to_ms)

	// 5. Full MCP end-to-end: cua_find + cua_observe(find: ...) + live AX click on @1!
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = false)
	reg.cdp_port = 1
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	sid := fmt.tprintf("win:%d", wid)
	ctx := Mcp_Context{reg = &reg, sm = &sm}

	// Unfiltered MCP observe (baseline payload size & missing footer)
	un_tree, un_err := registry_observe(&reg, &sm, sid, "dense-test", .Tree, MAX_NODES, context.temp_allocator)
	testing.expect_value(t, un_err, "")
	testing.expect(t, !strings.contains(un_tree, "Confirm Footer Action"), "baseline unfiltered observe must miss footer")
	if unfiltered_has_collapsed_flag {
		testing.expect(t, strings.contains(un_tree, "closed menu"), "collapsed popup menu should emit summary note")
	}

	// Queried cua_observe(find: "Confirm Footer") finds it in 1 call with tiny payload!
	obs_resp, obs_ok := mcp_handle_line(
		&ctx,
		fmt.tprintf(`{{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{{"name":"cua_observe","arguments":{{"surface":%q,"mode":"tree","find":"Confirm Footer","agent_id":"dense-test"}}}}}}`, sid),
		context.temp_allocator,
	)
	testing.expect(t, obs_ok)
	testing.expect(t, strings.contains(obs_resp, "Confirm Footer Action"), obs_resp)
	testing.expect(t, len(obs_resp) < len(un_tree) / 10, "cua_observe(find) payload must be >10x smaller")

	// Queried cua_find finds @1 and cua_act clicks it end-to-end on the live AppKit button!
	find_resp, find_ok := mcp_handle_line(
		&ctx,
		fmt.tprintf(`{{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{{"name":"cua_find","arguments":{{"surface":%q,"find":"Confirm Footer","agent_id":"dense-test"}}}}}}`, sid),
		context.temp_allocator,
	)
	testing.expect(t, find_ok)
	testing.expect(t, strings.contains(find_resp, `@1 btn`), find_resp)
	testing.expect(t, strings.contains(find_resp, "Confirm Footer Action"), find_resp)

	act_resp, act_ok := mcp_handle_line(
		&ctx,
		fmt.tprintf(`{{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{{"name":"cua_act","arguments":{{"surface":%q,"agent_id":"dense-test","actions":[{{"op":"click","ref":1}}]}}}}}}`, sid),
		context.temp_allocator,
	)
	testing.expect(t, act_ok)
	testing.expect(t, strings.contains(act_resp, `"isError":false`), act_resp)
	testing.expect(t, dense_fixture_wait(log_path, "footer_pressed", 2000), "AX click on @1 must press Confirm Footer Action")

	// 6. Closed AXMenuBar collapsing on app-level read (window_id = 0):
	//    Unfiltered read emits top-level menu bar titles (File/Edit/Tools) with Menu_Collapsed
	//    and ZERO of the 80 closed submenu items; queried read expands on demand!
	raw_app: [MAX_NODES]Cua_Raw_Node
	app_cnt := cua_hal_read_ax_tree_ex(pid, 0, &raw_app[0], MAX_NODES, 8, 1000, nil)
	saw_menu_bar_title := false
	saw_collapsed_menu := false
	saw_closed_submenu_item := false
	for i in 0 ..< int(app_cnt) {
		lbl := cstr_buf_to_string(raw_app[i].label[:])
		fl := transmute(Node_Flags)raw_app[i].flags
		if raw_app[i].role == u8(Node_Role.Menu_Item) && (lbl == "File" || lbl == "Edit" || lbl == "Tools") {
			saw_menu_bar_title = true
			if .Menu_Collapsed in fl do saw_collapsed_menu = true
		}
		if strings.contains(lbl, "File Action ") || strings.contains(lbl, "Edit Action ") ||
		   strings.contains(lbl, "Tool Action ") || strings.contains(lbl, "Export Deep Submenu") {
			saw_closed_submenu_item = true
		}
	}
	testing.expect(t, !saw_closed_submenu_item, "default unfiltered app read must NEVER expand closed AXMenuBar submenus")
	testing.expect(t, saw_menu_bar_title, "app-level unfiltered read must emit top-level AXMenuBar titles (File/Edit/Tools)")
	testing.expect(t, saw_collapsed_menu, "closed AXMenuBarItem must carry CUA_FLAG_MENU_COLLAPSED")

	// Verify format_snapshot_tree reports the compact collapsed-menu summary note for real AXMenuBar output.
	app_snap: Ui_Snapshot
	app_snap.seq = 1
	app_snap.surface_id = "app:dense"
	app_snap.title = "DenseFixture"
	app_snap.url_or_app = "DenseFixture"
	compact_nodes_into_snapshot(raw_nodes_to_ui(raw_app[:app_cnt], context.temp_allocator), &app_snap, MAX_NODES, context.temp_allocator)
	app_tree := format_snapshot_tree(&app_snap, context.temp_allocator)
	testing.expect(t, strings.contains(app_tree, "closed menus collapsed"), app_tree)

	// Queried read expands closed submenu on demand to find "Export Deep Submenu".
	raw_mq: [MAX_NODES]Cua_Raw_Node
	mq_cnt := cua_hal_read_ax_tree_ex(pid, 0, &raw_mq[0], MAX_NODES, 12, 1000, "Export Deep Submenu")
	found_deep_menu := false
	for i in 0 ..< int(mq_cnt) {
		if strings.contains(cstr_buf_to_string(raw_mq[i].label[:]), "Export Deep Submenu") {
			found_deep_menu = true
			break
		}
	}
	testing.expect(t, found_deep_menu, "queried read must expand closed submenu to find Export Deep Submenu")

	testing.expect(t, !strings.contains(dense_fixture_log(log_path), "ACTIVATED"), "dense fixture must never activate")
}
