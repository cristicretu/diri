package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

// Fixture-only tests for the agent browser bridge, timing trace and the
// surface routing fixes. No browser, network or desktop access.

FIXTURE_SNAPSHOT :: "Fixture Journal\nhttp://127.0.0.1:8766/index.html\n# Fixture Journal\n[Home](@e1) [Writing](@e2) [About](@e3)\n@e4 searchbox \"Search posts\"\n@e5 button \"Go\"\n## Recent posts\n- [Frame pacing at 120 Hz](@e6) November 2, 2026\n- [Shipping a terminal in Odin](@e8) March 14, 2025\n- [Why I stopped using tmux](@e9) September 30, 2024\n"

@(test)
test_ab_snapshot_find_filters_lines :: proc(t: ^testing.T) {
	snap := ab_split_snapshot(FIXTURE_SNAPSHOT)
	testing.expect_value(t, snap.title, "Fixture Journal")
	testing.expect_value(t, snap.url, "http://127.0.0.1:8766/index.html")

	found := ab_format_snapshot("tab:A1", snap, "2025", 0)
	defer delete(found)
	testing.expect(t, strings.has_prefix(found, "[tab:A1] Fixture Journal | http://127.0.0.1:8766/index.html\n"))
	testing.expect(t, strings.contains(found, "- [Shipping a terminal in Odin](@e8) March 14, 2025"))
	testing.expect(t, !strings.contains(found, "tmux"), "find keeps only matching lines")
	testing.expect(t, strings.contains(found, `(1 of 8 lines match "2025")`))

	alt := ab_format_snapshot("tab:A1", snap, "TMUX|pacing", 0)
	defer delete(alt)
	testing.expect(t, strings.contains(alt, "tmux") && strings.contains(alt, "Frame pacing"), "| separates case-insensitive terms")

	none := ab_format_snapshot("tab:A1", snap, "1999", 0)
	defer delete(none)
	testing.expect(t, strings.contains(none, `no line matches "1999"`))
	testing.expect(t, strings.contains(none, "@e4 searchbox"), "a miss falls back to the whole page")

	capped := ab_format_snapshot("tab:A1", snap, "", 120)
	defer delete(capped)
	testing.expect(t, strings.contains(capped, "more lines; pass find, or scroll"))
	testing.expect(t, len(capped) < 260)
}

@(test)
test_ab_diff_lines_and_render :: proc(t: ^testing.T) {
	prev := "# Title\n@e4 searchbox \"Search\"\n- row one\n"
	curr := "# Title\n@e4 searchbox \"Search\" val=\"odin\"\n- row one\n- row two\n"
	d, n := ab_diff_lines(prev, curr)
	defer delete(d)
	testing.expect_value(t, n, 3)
	testing.expect(t, strings.contains(d, "+ @e4 searchbox \"Search\" val=\"odin\"\n"))
	testing.expect(t, strings.contains(d, "+ - row two\n"))
	testing.expect(t, strings.contains(d, "- @e4 searchbox \"Search\"\n"))
	testing.expect(t, !strings.contains(d, "# Title"), "unchanged lines are not repeated")

	same, zero := ab_diff_lines(prev, prev)
	defer delete(same)
	testing.expect_value(t, zero, 0)

	tab: Ab_Tab
	tab.surface_id = "tab:X"
	defer delete(tab.last_snap)
	defer delete(tab.last_url)
	s1 := Ab_Snapshot{title = "T", url = "http://a/", lines = prev}
	first := ab_render_after(&tab, s1, "", 0, false)
	defer delete(first)
	testing.expect(t, strings.has_prefix(first, "[tab:X] T | http://a/\n"), "nothing to compare: full snapshot")
	again := ab_render_after(&tab, s1, "", 0, false)
	defer delete(again)
	testing.expect(t, strings.contains(again, "no changes"))
	s2 := Ab_Snapshot{title = "T", url = "http://a/", lines = curr}
	changed := ab_render_after(&tab, s2, "", 0, false)
	defer delete(changed)
	testing.expect(t, strings.contains(changed, "changed") && strings.contains(changed, "row two"))
	s3 := Ab_Snapshot{title = "Other", url = "http://a/next", lines = "# Next page\n"}
	nav := ab_render_after(&tab, s3, "", 0, false)
	defer delete(nav)
	testing.expect(t, strings.has_prefix(nav, "[tab:X] Other | http://a/next\n# Next page"), "a new URL gets the full page")
}

@(test)
test_ab_launch_is_headless_and_isolated :: proc(t: ^testing.T) {
	args := ab_launch_args("/Apps/Chrome", "/scratch/agent-browser")
	joined := strings.join(args, " ", context.temp_allocator)
	testing.expect(t, strings.contains(joined, "--headless=new"), "no window, no focus change")
	testing.expect(t, strings.contains(joined, "--user-data-dir=/scratch/agent-browser"), "never the user's profile")
	testing.expect(t, strings.contains(joined, "--remote-debugging-port=0"))
	testing.expect(t, strings.contains(joined, "--use-mock-keychain"), "no keychain prompt")
	testing.expect(t, strings.contains(joined, "--disable-background-timer-throttling"))

	testing.expect_value(t, ab_parse_devtools_port("53211\n/devtools/browser/abc\n"), 53211)
	testing.expect_value(t, ab_parse_devtools_port("garbage"), 0)
	testing.expect_value(t, ab_parse_devtools_port(""), 0)
}

@(test)
test_ab_keys_and_modifiers :: proc(t: ^testing.T) {
	enter := ab_key_info("Enter")
	testing.expect_value(t, enter.vk, 13)
	testing.expect_value(t, enter.text, "\r") // keyDown text is what submits a form
	testing.expect_value(t, ab_key_info("pagedown").key, "PageDown")
	testing.expect_value(t, ab_key_info("a").vk, int('A'))
	testing.expect_value(t, ab_key_info("v").code, "KeyV")
	testing.expect_value(t, ab_cdp_modifiers(1), 8) // shift
	testing.expect_value(t, ab_cdp_modifiers(8), 4) // cmd -> meta
	testing.expect_value(t, ab_cdp_modifiers(2 | 4), 2 | 1)
}

@(test)
test_fill_modes_and_type_op :: proc(t: ^testing.T) {
	raw := `[{"op":"fill","ref":"e1","text":"A"},{"op":"fill","ref":"e1","text":"B","mode":"start"},{"op":"fill","ref":"e1","text":"C","mode":"end"},{"op":"fill","ref":"e1","text":"D","mode":"insert"},{"op":"type","ref":"e1","text":"E"},{"op":"type","ref":"e1","text":"F","mode":"start"},{"op":"type","ref":"e1","text":"G","mode":"replace"}]`
	v, err := json.parse(transmute([]u8)string(raw), allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	acts := mcp_parse_actions_array(v.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 7)
	testing.expect_value(t, acts[0].(Act_Fill).mode, Fill_Mode.Replace)
	testing.expect_value(t, acts[1].(Act_Fill).mode, Fill_Mode.Start)
	testing.expect_value(t, acts[2].(Act_Fill).mode, Fill_Mode.End)
	testing.expect_value(t, acts[3].(Act_Fill).mode, Fill_Mode.Insert)
	testing.expect_value(t, acts[4].(Act_Fill).mode, Fill_Mode.Insert)
	testing.expect_value(t, acts[5].(Act_Fill).mode, Fill_Mode.Start)
	testing.expect_value(t, acts[6].(Act_Fill).mode, Fill_Mode.Replace)

	// Verify mock surface preserves existing content in start/end/insert modes and replaces in replace mode.
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	nodes := [1]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable}, bounds = {0.1, 0.1, 0.8, 0.5}, label = "Body", value = "\n-- Alice", native_id = 42},
	}
	registry_add_mock(&reg, "mock:mail", .Mock_Surface, "Compose", "Mail", nodes[:])
	t0, _ := registry_observe(&reg, &sm, "mock:mail", "agent", .Tree, 50)
	delete(t0)
	m := registry_find_mock(&reg, "mock:mail")

	b1 := [1]Action{Act_Fill{ref = 1, text = "Hi Bob,", mode = .Start}}
	rep1 := session_act_batch(&reg, &sm, "mock:mail", "agent", b1[:], false, context.temp_allocator)
	testing.expect_value(t, rep1.executed, 1)
	testing.expect_value(t, m.nodes[0].value, "Hi Bob,\n-- Alice")

	b2 := [1]Action{Act_Fill{ref = 1, text = "\nP.S. see attached", mode = .End}}
	rep2 := session_act_batch(&reg, &sm, "mock:mail", "agent", b2[:], false, context.temp_allocator)
	testing.expect_value(t, rep2.executed, 1)
	testing.expect_value(t, m.nodes[0].value, "Hi Bob,\n-- Alice\nP.S. see attached")

	b3 := [1]Action{Act_Fill{ref = 1, text = "Fresh", mode = .Replace}}
	rep3 := session_act_batch(&reg, &sm, "mock:mail", "agent", b3[:], false, context.temp_allocator)
	testing.expect_value(t, rep3.executed, 1)
	testing.expect_value(t, m.nodes[0].value, "Fresh")
}

@(test)
test_mcp_upload_dialog_and_observe_ref :: proc(t: ^testing.T) {
	raw := `[{"op":"upload","ref":"@e9","paths":["/tmp/a.pdf","/tmp/b.png"]},{"op":"dialog","accept":false,"text":"confirm"}]`
	v, err := json.parse(transmute([]u8)string(raw), allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	acts := mcp_parse_actions_array(v.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 2)
	up := acts[0].(Act_Upload)
	testing.expect_value(t, up.sref, "e9")
	testing.expect_value(t, len(up.paths), 2)
	testing.expect_value(t, up.paths[0], "/tmp/a.pdf")
	dlg := acts[1].(Act_Dialog)
	testing.expect(t, !dlg.accept)
	testing.expect_value(t, dlg.text, "confirm")

	// Targeted cua_observe(ref) returns full untruncated value on desktop/mock surfaces.
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	long_val := "Line 1 of a very long draft email body that exceeds eighty characters easily and ends with -- Signature Alice"
	nodes := [1]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable}, bounds = {0.1, 0.1, 0.8, 0.5}, label = "Body", value = long_val, native_id = 77},
	}
	registry_add_mock(&reg, "mock:draft", .Mock_Surface, "Draft", "Mail", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	resp, ok := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cua_observe","arguments":{"surface":"mock:draft","ref":"@1"}}}`)
	defer delete(resp)
	testing.expect(t, ok)
	testing.expect(t, strings.contains(resp, "-- Signature Alice"), resp)
}

@(test)
test_snapshot_pagination_pdf_and_console :: proc(t: ^testing.T) {
	// 1. Long-page pagination via offset
	snap := Ab_Snapshot{
		title = "Long Table",
		url   = "https://example.com/table",
		lines = "Row 1 alpha\nRow 2 beta\nRow 3 gamma\nRow 4 delta\nRow 5 epsilon\nRow 6 zeta\n",
	}
	p1 := ab_format_snapshot("tab:b1", snap, "", 30, context.temp_allocator, "", 0)
	testing.expect(t, strings.contains(p1, "Row 1 alpha"), p1)
	testing.expect(t, strings.contains(p1, "offset:2"), p1)

	p2 := ab_format_snapshot("tab:b1", snap, "", 30, context.temp_allocator, "", 2)
	testing.expect(t, !strings.contains(p2, "Row 1 alpha"), p2)
	testing.expect(t, strings.contains(p2, "Row 3 gamma"), p2)
	testing.expect(t, strings.contains(p2, "lines 3-4 of 6"), p2)

	p_end := ab_format_snapshot("tab:b1", snap, "", 30, context.temp_allocator, "", 99)
	testing.expect(t, strings.contains(p_end, "past end"), p_end)

	// 2. PDF viewer marker auto-extracts text
	prev_pdf_set, prev_pdf_txt := g_cua_test_pdf_set, g_cua_test_pdf_text
	defer { g_cua_test_pdf_set = prev_pdf_set; g_cua_test_pdf_text = prev_pdf_txt }
	g_cua_test_pdf_set = true
	g_cua_test_pdf_text = "--- Page 1/1 ---\nInvoice #9042 Total $120.00\n"
	pdf_snap := Ab_Snapshot{title = "invoice.pdf", url = "https://example.com/invoice.pdf", lines = "__DIRI_PDF__"}
	pdf_out := ab_format_snapshot("tab:b2", pdf_snap, "", 0, context.temp_allocator)
	testing.expect(t, strings.contains(pdf_out, "Invoice #9042 Total $120.00"), pdf_out)

	// 3. Console + failed network log formatter
	clog := ab_format_console_logs("tab:b2", `[{"kind":"error","msg":"TypeError: x is null"},{"kind":"net","msg":"POST /api/save -> 500"}]`, "Work (Profile 1, Helium)", context.temp_allocator)
	testing.expect(t, strings.contains(clog, "console (2 events) | profile: Work (Profile 1, Helium)"), clog)
	testing.expect(t, strings.contains(clog, "[error] TypeError: x is null"), clog)
	testing.expect(t, strings.contains(clog, "[net] POST /api/save -> 500"), clog)
}

@(test)
test_mcp_parses_browser_refs_and_new_steps :: proc(t: ^testing.T) {
	raw := `[{"op":"click","ref":"@e12"},{"op":"fill","ref":"e4","text":"odin","submit":true},{"op":"click","ref":7},{"op":"click","ref":"9"},{"op":"goto","url":"example.com"},{"op":"wait","text":"Results"},{"op":"back"},{"op":"press","key":"Enter"}]`
	v, err := json.parse(transmute([]u8)string(raw), allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	acts := mcp_parse_actions_array(v.(json.Array), context.temp_allocator)
	testing.expect_value(t, len(acts), 8)
	testing.expect_value(t, acts[0].(Act_Click).sref, "e12")
	testing.expect_value(t, acts[1].(Act_Fill).sref, "e4")
	testing.expect(t, acts[1].(Act_Fill).submit)
	testing.expect_value(t, acts[2].(Act_Click).ref, u16(7))
	testing.expect_value(t, acts[3].(Act_Click).ref, u16(9))
	testing.expect_value(t, acts[4].(Act_Goto).url, "example.com")
	w := acts[5].(Act_Wait_Idle)
	testing.expect_value(t, w.text, "Results")
	testing.expect_value(t, w.timeout_ms, u16(5000))
	testing.expect_value(t, acts[6].(Act_Goto).url, "back")
	testing.expect_value(t, acts[7].(Act_Key).key, "Enter")
}

@(test)
test_ax_diff_ignores_per_read_tokens :: proc(t: ^testing.T) {
	// The same window read twice: macOS AX tokens differ every read (bit 61).
	EPH :: u64(1) << 61
	a := [2]Ui_Node{
		{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.1, 0.1, 0.05}, label = "New Tab", native_id = EPH | 1},
		{role = .Static_Text, flags = {.Enabled}, bounds = {0.1, 0.3, 0.5, 0.05}, label = "Hello", native_id = EPH | 2},
	}
	b := a
	b[0].native_id = EPH | 101
	b[1].native_id = EPH | 102
	testing.expect_value(t, node_identity_key(a[0]), node_identity_key(b[0]))

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	registry_add_mock(&reg, "mock:ax", .Mock_Surface, "Helium", "Helium", a[:])
	t1, _ := registry_observe(&reg, &sm, "mock:ax", "agent", .Tree, 50)
	delete(t1)
	m := registry_find_mock(&reg, "mock:ax")
	m.nodes[0].native_id = EPH | 101
	m.nodes[1].native_id = EPH | 102
	d, stats, _ := registry_observe_with_stats(&reg, &sm, "mock:ax", "agent", .Diff, 50)
	defer delete(d)
	testing.expect(t, stats.same || (stats.added == 0 && stats.removed == 0), "re-reading an unchanged window is not a full +/- diff")
}

@(test)
test_tool_list_is_prescriptive_and_calls_are_timed :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	ctx := Mcp_Context{reg = &reg, sm = &sm}

	list, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	defer delete(list)
	v, err := json.parse(transmute([]u8)list, allocator = context.temp_allocator)
	testing.expect(t, err == .None, "tools/list must be valid JSON")
	tools := v.(json.Object)["result"].(json.Object)["tools"].(json.Array)
	testing.expect_value(t, tools[0].(json.Object)["name"].(json.String), "cua_open")
	for tool in tools {
		desc := tool.(json.Object)["description"].(json.String)
		testing.expect(t, len(desc) <= 400, "descriptions stay short")
	}
	testing.expect(t, strings.contains(list, "batch the whole sequence"))

	nodes := [1]Ui_Node{{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.1, 0.2, 0.05}, label = "Go", native_id = 5}}
	registry_add_mock(&reg, "mock:t", .Mock_Surface, "T", "t", nodes[:])
	resp, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cua_observe","arguments":{"surface":"mock:t","mode":"tree"}}}`)
	defer delete(resp)
	rv, rerr := json.parse(transmute([]u8)resp, allocator = context.temp_allocator)
	testing.expect(t, rerr == .None, "tools/call reply must be valid JSON")
	meta := rv.(json.Object)["result"].(json.Object)["_meta"].(json.Object)
	_, has_ms := meta["diri.cua/ms"]
	testing.expect(t, has_ms, "every call reports its wall time")
	testing.expect(t, meta["diri.cua/bytes"].(json.Float) > 0)
}

@(test)
test_surface_prefix_and_http_completion :: proc(t: ^testing.T) {
	testing.expect_value(t, surface_id_prefix("tab:ABC"), "tab")
	testing.expect_value(t, surface_id_prefix("win:42"), "win")
	testing.expect_value(t, surface_id_prefix("plain"), "")

	partial := "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n12345"
	full := "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n1234567890"
	testing.expect(t, !http_response_complete(transmute([]u8)string(partial)))
	testing.expect(t, http_response_complete(transmute([]u8)string(full)), "stop reading at Content-Length, not at the timeout")
}

@(test)
test_ext_enrich_upload_steps_and_mime :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, ext_mime_for_path("/tmp/spec.PNG"), "image/png")
	testing.expect_value(t, ext_mime_for_path("/tmp/photo.jpeg"), "image/jpeg")
	testing.expect_value(t, ext_mime_for_path("/tmp/doc.pdf"), "application/pdf")
	testing.expect_value(t, ext_mime_for_path("/tmp/data.bin"), "application/octet-stream")
	testing.expect_value(t, ext_basename("/Users/test/launch-spec.png"), "launch-spec.png")
	testing.expect_value(t, ext_basename("plain.txt"), "plain.txt")

	// Non-upload steps pass through unchanged.
	plain := `[{"op":"click","ref":"@e1"}]`
	testing.expect_value(t, ext_enrich_upload_steps(plain, context.temp_allocator), plain)

	// Upload step with a real temp PNG gets enriched with file_data [{name, mime, b64}].
	tmp_path := fmt.tprintf("%s/diri-cua-test-upload-%d.png", cua_tmp_dir(), time.time_to_unix_nano(time.now()))
	payload := []u8{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a}
	werr := os.write_entire_file(tmp_path, payload)
	testing.expect(t, werr == nil, "write temp test png")
	defer _ = os.remove(tmp_path)

	in_json := fmt.tprintf(`[{{"op":"upload","paths":[%q]}}]`, tmp_path)
	out_json := ext_enrich_upload_steps(in_json, context.temp_allocator)
	testing.expect(t, strings.contains(out_json, `"file_data"`), "upload step should carry base64 file_data for paste/drop")
	testing.expect(t, strings.contains(out_json, `"image/png"`), "upload step should infer image/png mime")
	testing.expect(t, strings.contains(out_json, `"iVBORw0KGgo="`), "upload step should base64-encode PNG header")
}

@(test)
test_ext_version_and_web_preserve_constants :: proc(t: ^testing.T) {
	testing.expect_value(t, EXT_EXPECTED_VERSION, "1.8.1")
	// The script, the manifest and Diri must agree, or every start asks for a reload.
	testing.expect(t, strings.contains(#load("../chrome-ext/background.js", string), `const VERSION = "` + EXT_EXPECTED_VERSION + `";`))
	testing.expect(t, strings.contains(#load("../chrome-ext/manifest.json", string), `"version": "` + EXT_EXPECTED_VERSION + `"`))
	testing.expect_value(t, CUA_ACT_WEB_EDITOR_PRESERVE, i32(6))
}

@(test)
test_select_text_action_parsing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	raw := `[{"op":"fill","ref":"@e5","select_text":"Q2 budget","text":"Q3 budget"},{"op":"type","select_text":"ship date"}]`
	v, err := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	testing.expect(t, err == .None, "actions json must parse")
	arr := v.(json.Array)
	acts := mcp_parse_actions_array(arr)
	testing.expect_value(t, len(acts), 2)
	f0 := acts[0].(Act_Fill)
	testing.expect_value(t, f0.sref, "e5")
	testing.expect_value(t, f0.select_text, "Q2 budget")
	testing.expect_value(t, f0.text, "Q3 budget")
	f1 := acts[1].(Act_Fill)
	testing.expect_value(t, f1.select_text, "ship date")
	testing.expect_value(t, f1.text, "")

	kraw := `[{"op":"key","key":"b","mods":8},{"op":"key","key":"b","mods":["cmd","shift"]},{"op":"key","key":"Cmd+Shift+z"}]`
	kv, kerr := json.parse(transmute([]u8)kraw, allocator = context.temp_allocator)
	testing.expect(t, kerr == .None, "key actions json must parse")
	kacts := mcp_parse_actions_array(kv.(json.Array))
	testing.expect_value(t, len(kacts), 3)
	testing.expect_value(t, kacts[0].(Act_Key).mods, u8(8))
	testing.expect_value(t, kacts[1].(Act_Key).mods, u8(9))
	testing.expect_value(t, kacts[2].(Act_Key).key, "z")
	testing.expect_value(t, kacts[2].(Act_Key).mods, u8(9))
}

@(test)
test_drag_edge_delta_and_mods_parsing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	raw := `[{"op":"drag","from_name":"Design Review","from_edge":"bottom","dy":60},{"op":"drag","from_name":"Standup","to_name":"Thu 14:00","mods":["alt"]}]`
	v, err := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	testing.expect(t, err == .None, "drag actions json must parse")
	acts := mcp_parse_actions_array(v.(json.Array))
	testing.expect_value(t, len(acts), 2)
	d0 := acts[0].(Act_Drag)
	testing.expect_value(t, d0.from_name, "Design Review")
	testing.expect_value(t, d0.from_edge, "bottom")
	testing.expect_value(t, d0.dy, f32(60))
	testing.expect(t, d0.has_delta, "dy sets has_delta")
	d1 := acts[1].(Act_Drag)
	testing.expect_value(t, d1.from_name, "Standup")
	testing.expect_value(t, d1.to_name, "Thu 14:00")
	testing.expect_value(t, d1.mods, u8(4))

	sraw := `[{"op":"select_text","ref":"@e18","find":"typing in here","replace":"DIRI CUA"},{"op":"select_text","ref":"@e18","text":"examples"},{"op":"select_text","ref":"@e18","select_text":"examples","text":"examples"}]`
	sv, serr := json.parse(transmute([]u8)sraw, allocator = context.temp_allocator)
	testing.expect(t, serr == .None, "select_text op alias must parse")
	sacts := mcp_parse_actions_array(sv.(json.Array))
	testing.expect_value(t, len(sacts), 3)
	sf0 := sacts[0].(Act_Fill)
	testing.expect_value(t, sf0.select_text, "typing in here")
	testing.expect_value(t, sf0.text, "DIRI CUA")
	sf1 := sacts[1].(Act_Fill)
	testing.expect_value(t, sf1.select_text, "examples")
	testing.expect_value(t, sf1.text, "")
	sf2 := sacts[2].(Act_Fill)
	testing.expect_value(t, sf2.select_text, "examples")
	testing.expect_value(t, sf2.text, "")
}

@(test)
test_utf8_rune_safe_truncation_multilingual :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	samples := [?]string{
		"منصة مداد للتقنية المالية — الرياض، المملكة العربية السعودية — الإيرادات السنوية ٤.٨ مليون ريال سعودي والنمو الشهري ١٨٪ عبر جميع العملاء",
		"Launch 🚀🔥🎉✨🚀🔥🎉✨🚀🔥🎉✨🚀🔥🎉✨🚀🔥🎉✨🚀🔥🎉✨🚀🔥🎉✨🚀🔥🎉✨🚀🔥🎉✨🚀🔥🎉✨🚀🔥🎉✨🚀🔥🎉✨🚀🔥🎉✨",
		"București — performanță îmbunătățită, fără întreruperi și latență scăzută (ă â î ș ț Ă Â Î Ș Ț) — raport trimestrial complet pentru echipă",
		"Sofía Martínez — Diseñadora de Producto Sénior en Madrid, España (á é í ó ú ñ ¡ ¿) — liderazgo en sistemas de diseño y accesibilidad WCAG",
	}
	for s in samples {
		for lim in 1 ..= 128 {
			tr := utf8_truncate_bytes(s, lim)
			testing.expect(t, len(tr) <= lim, "truncated length must not exceed max_bytes")
			testing.expect(t, utf8.valid_string(tr), "utf8_truncate_bytes must never emit invalid UTF-8")
		}
	}

	// Verify compact_nodes_into_snapshot emits 100% valid UTF-8 on Arabic, emoji & Romanian values > 120 bytes.
	raw := make([]Ui_Node, len(samples), context.temp_allocator)
	for s, i in samples {
		raw[i] = Ui_Node{
			role   = .Text_Field,
			label  = s,
			value  = s,
			bounds = Rect{0.1, f32(i) * 0.2, 0.8, 0.15},
		}
	}
	snap: Ui_Snapshot
	compact_nodes_into_snapshot(raw, &snap, 32, context.temp_allocator)
	testing.expect_value(t, len(snap.nodes), len(samples))
	for n in snap.nodes {
		testing.expect(t, len(n.label) <= 120 && utf8.valid_string(n.label), "snapshot label must be valid UTF-8 <= 120 bytes")
		testing.expect(t, len(n.value) <= 120 && utf8.valid_string(n.value), "snapshot value must be valid UTF-8 <= 120 bytes")
	}
}

@(test)
test_file_web_url_routing_and_browser_close_guard :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// file:// web documents route through browser path (isolated tab:), never desktop browser win:
	testing.expect(t, ab_is_web_target("file:///tmp/gauntlet_shots/03_cfo_sheet.html"))
	testing.expect(t, ab_is_web_target("FILE:///Users/test/index.HTM?tab=1#top"))
	testing.expect(t, ab_is_web_target("file:///tmp/chart.svg"))
	testing.expect(t, ab_is_web_target("file:///tmp/invoice.pdf"))
	testing.expect(t, ab_is_file_web_url("file:///tmp/sheet.xhtml"))
	testing.expect(t, !ab_is_web_target("file:///tmp/notes.txt"))
	testing.expect(t, !ab_is_web_target("file:///tmp/sofia_cv.rtf"))
	testing.expect(t, !ab_is_file_web_url("https://example.com/page.html"))

	// cua_close must refuse closing pre-existing user browser windows and quitting browser apps,
	// AND refuse closing any pre-existing non-agent-owned desktop window unless force_user_window:true.
	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	browsers := [?]string{"Helium", "Google Chrome", "Chrome", "Safari", "Arc", "Firefox", "Brave", "Dia", "Edge", "Zen"}
	for b in browsers {
		testing.expect(t, cua_is_browser_app_name(b), b)
		info := Surface_Info{id = "win:128697", kind = .Desktop_Window, app_or_url = b, window_id = 128697}
		ok_w, err_w := cua_desktop_close_allowed(&reg, info, false, false, context.temp_allocator)
		testing.expect(t, !ok_w && strings.contains(err_w, "pre-existing browser window"), b)
		ok_a, err_a := cua_desktop_close_allowed(&reg, info, true, false, context.temp_allocator)
		testing.expect(t, !ok_a && strings.contains(err_a, "refused to quit browser"), b)
		// Explicit force_user_window:true override permits closing the window.
		ok_wf, _ := cua_desktop_close_allowed(&reg, info, false, true, context.temp_allocator)
		testing.expect(t, ok_wf, b)
	}

	// An agent-opened browser window can close its own window (close_app=false), still cannot quit app.
	reg.agent_opened_windows[7777] = true
	owned_win := Surface_Info{id = "win:7777", kind = .Desktop_Window, app_or_url = "Helium", window_id = 7777}
	ok_owned, _ := cua_desktop_close_allowed(&reg, owned_win, false, false, context.temp_allocator)
	testing.expect(t, ok_owned, "agent-opened browser window may be closed individually")
	ok_quit_owned, _ := cua_desktop_close_allowed(&reg, owned_win, true, false, context.temp_allocator)
	testing.expect(t, !ok_quit_owned, "must still refuse quitting browser app even if one window is agent-owned")

	// Zero-Trust Guard on non-browser pre-existing desktop windows: refused unless owned or force_user_window:true.
	te_info := Surface_Info{id = "win:9001", kind = .Desktop_Window, app_or_url = "TextEdit", window_id = 9001}
	testing.expect(t, !registry_is_owned_surface(&reg, te_info))
	ok_te_pre, err_te_pre := cua_desktop_close_allowed(&reg, te_info, false, false, context.temp_allocator)
	testing.expect(t, !ok_te_pre && strings.contains(err_te_pre, "pre-existing user window"), err_te_pre)
	ok_te_force, _ := cua_desktop_close_allowed(&reg, te_info, true, true, context.temp_allocator)
	testing.expect(t, ok_te_force, "force_user_window:true allows closing pre-existing desktop window")

	// Once marked agent-owned, TextEdit window can be closed without force_user_window.
	reg.agent_opened_windows[9001] = true
	testing.expect(t, registry_is_owned_surface(&reg, te_info))
	ok_te_owned, _ := cua_desktop_close_allowed(&reg, te_info, true, false, context.temp_allocator)
	testing.expect(t, ok_te_owned, "agent-opened non-browser desktop app close is allowed")

	// Destructive Cmd+W / Cmd+Q and Close/Quit menus are blocked on human-owned windows.
	human_win := Surface_Info{id = "win:4444", kind = .Desktop_Window, app_or_url = "Pages", window_id = 4444}
	ok_kw, err_kw := cua_desktop_destructive_key_allowed(&reg, human_win, "w", 8, false, context.temp_allocator)
	testing.expect(t, !ok_kw && strings.contains(err_kw, "Cmd+W"), err_kw)
	ok_kq, err_kq := cua_desktop_destructive_key_allowed(&reg, human_win, "q", 8, false, context.temp_allocator)
	testing.expect(t, !ok_kq && strings.contains(err_kq, "Cmd+Q"), err_kq)
	when ODIN_OS == .Linux {
		for key in ([]string{"w", "Q"}) {
			ok, reason := cua_desktop_destructive_key_allowed(&reg, human_win, key, 2)
			testing.expect(t, !ok && strings.contains(reason, "Ctrl+"), reason)
			forced, _ := cua_desktop_destructive_key_allowed(&reg, human_win, key, 2, true)
			testing.expect(t, forced)
		}
		save, _ := cua_desktop_destructive_key_allowed(&reg, human_win, "s", 2)
		testing.expect(t, save)
	}
	ok_ks, _ := cua_desktop_destructive_key_allowed(&reg, human_win, "s", 8, false, context.temp_allocator)
	testing.expect(t, ok_ks, "non-destructive Cmd+S remains allowed")
	ok_kw_force, _ := cua_desktop_destructive_key_allowed(&reg, human_win, "w", 8, true, context.temp_allocator)
	testing.expect(t, ok_kw_force, "force_user_window:true overrides Cmd+W guard")

	ok_mw, err_mw := cua_desktop_destructive_menu_allowed(&reg, human_win, "File > Close Window", false, context.temp_allocator)
	testing.expect(t, !ok_mw && strings.contains(err_mw, "File > Close Window"), err_mw)
	ok_mq, _ := cua_desktop_destructive_menu_allowed(&reg, human_win, "Pages > Quit Pages", false, context.temp_allocator)
	testing.expect(t, !ok_mq, "Quit menu blocked on human-owned window")
	ok_ms, _ := cua_desktop_destructive_menu_allowed(&reg, human_win, "File > Save", false, context.temp_allocator)
	testing.expect(t, ok_ms, "File > Save menu allowed")
	ok_mw_owned, _ := cua_desktop_destructive_menu_allowed(&reg, te_info, "File > Close", false, context.temp_allocator)
	testing.expect(t, ok_mw_owned, "File > Close allowed on agent-owned non-browser window")

	// Tab ownership ledger
	tab_info := Surface_Info{id = "tab:h99", kind = .Browser_Tab, app_or_url = "file:///tmp/sheet.html"}
	testing.expect(t, !registry_is_owned_surface(&reg, tab_info))
	registry_mark_owned_tab(&reg, "tab:h99")
	testing.expect(t, registry_is_owned_surface(&reg, tab_info))
	registry_unmark_owned_tab(&reg, "tab:h99")
	testing.expect(t, !registry_is_owned_surface(&reg, tab_info))
}

@(test)
test_ext_bridge_unified_scene_graph_resolution :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Mirrors Task 13: 8-row invoice table + 3-column Kanban board on tab:b42
	dom_json := `[` +
		`{"ref":"","role":"cell","label":"Invoice #401","value":"","x":0.02,"y":0.10,"w":0.14,"h":0.03,"i":false},` +
		`{"ref":"e1","role":"button","label":"Pay","value":"","x":0.40,"y":0.10,"w":0.06,"h":0.03,"i":true},` +
		`{"ref":"e2","role":"button","label":"Archive","value":"","x":0.50,"y":0.10,"w":0.08,"h":0.03,"i":true},` +
		`{"ref":"","role":"cell","label":"Invoice #404","value":"","x":0.02,"y":0.22,"w":0.14,"h":0.03,"i":false},` +
		`{"ref":"e7","role":"button","label":"Pay","value":"","x":0.40,"y":0.22,"w":0.06,"h":0.03,"i":true},` +
		`{"ref":"e8","role":"button","label":"Archive","value":"","x":0.50,"y":0.22,"w":0.08,"h":0.03,"i":true},` +
		`{"ref":"","role":"cell","label":"Invoice #407","value":"","x":0.02,"y":0.34,"w":0.14,"h":0.03,"i":false},` +
		`{"ref":"e13","role":"button","label":"Pay","value":"","x":0.40,"y":0.34,"w":0.06,"h":0.03,"i":true},` +
		`{"ref":"e14","role":"button","label":"Archive","value":"","x":0.50,"y":0.34,"w":0.08,"h":0.03,"i":true},` +
		`{"ref":"","role":"region","label":"Backlog","value":"","x":0.02,"y":0.48,"w":0.18,"h":0.22,"i":false},` +
		`{"ref":"","role":"text","label":"Backlog","value":"","x":0.03,"y":0.49,"w":0.05,"h":0.02,"i":false},` +
		`{"ref":"e20","role":"button","label":"Card A: Scene Graph","value":"","x":0.03,"y":0.54,"w":0.16,"h":0.05,"i":true},` +
		`{"ref":"","role":"region","label":"In Progress","value":"","x":0.22,"y":0.48,"w":0.18,"h":0.22,"i":false}` +
	`]`
	g, gok := scene_graph_from_dom_nodes_json("tab:b42", dom_json, context.temp_allocator)
	testing.expect(t, gok, "dom json must build scene graph")

	// Verify below query finds Card A below Backlog
	m_below, ok_below := scene_graph_query(&g, Scene_Query{name = "Card A", spatial = Spatial_Anchor{below = "Backlog"}})
	testing.expect(t, ok_below && m_below.node.sref == "e20", "below:Backlog must resolve Card A (@e20)")

	// Verify ext_rewrite_spatial_actions_with_graph rewrites same_row_as, right_of, and drag to_right_of accurately!
	actions := `[` +
		`{"op":"click","name":"Pay","same_row_as":"Invoice #404"},` +
		`{"op":"click","name":"Archive","right_of":"Invoice #407"},` +
		`{"op":"drag","from_name":"Card A: Scene Graph","to_right_of":"Backlog"}` +
	`]`
	resolved, fail_idx, rerr := ext_rewrite_spatial_actions_with_graph(&g, actions, context.temp_allocator)
	testing.expect_value(t, rerr, "")
	testing.expect_value(t, fail_idx, -1)

	v, perr := json.parse(transmute([]u8)resolved, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	arr := v.(json.Array)
	testing.expect_value(t, len(arr), 3)

	s0 := arr[0].(json.Object)
	testing.expect_value(t, ext_obj_str(s0, "ref"), "@e7") // Invoice #404 Pay, NOT #401 @e1!
	s1 := arr[1].(json.Object)
	testing.expect_value(t, ext_obj_str(s1, "ref"), "@e14") // Invoice #407 Archive, NOT #401 @e2!
	s2 := arr[2].(json.Object)
	testing.expect_value(t, ext_obj_str(s2, "from_ref"), "@e20")
	x1 := ext_obj_f64(s2, "x1")
	testing.expect(t, x1 >= 0.22 && x1 <= 0.40, fmt.tprintf("drag to_right_of Backlog must land inside In Progress [0.22..0.40], got %.3f", x1))
}

@(test)
test_iwork_modal_window_discovery_and_sparse_ax_ocr_dedup :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// 1. iWork cold launch with only a layer-8 NSOpenPanel / Template Chooser sheet
	modal := Cua_Window_Info{window_id = 5001, pid = 900, w = 820, h = 560, layer = 8, is_onscreen = true}
	copy(modal.title[:], "Open")
	wins_modal := [1]Cua_Window_Info{modal}
	wid, _, _ := select_best_app_window_ex(wins_modal[:], 900)
	testing.expect_value(t, wid, u32(5001))

	// 2. When both a normal layer-0 document window and layer-8 modal exist, layer-0 document wins
	doc := Cua_Window_Info{window_id = 5002, pid = 900, w = 820, h = 560, layer = 0, is_onscreen = true}
	copy(doc.title[:], "Untitled.pages")
	wins_both := [2]Cua_Window_Info{modal, doc}
	wid2, _, _ := select_best_app_window_ex(wins_both[:], 900)
	testing.expect_value(t, wid2, u32(5002))

	// 3. Sparse-AX + Reflex OCR merge deduplicates overlapping boxes (IoU >= 0.55) while keeping new OCR nodes
	ax := [2]Ui_Node{
		{role = .Text_Field, label = "Search", bounds = Rect{0.05, 0.04, 0.20, 0.04}},
		{role = .Static_Text, label = "València 12°", bounds = Rect{0.40, 0.12, 0.22, 0.08}},
	}
	ocr := [3]Ui_Node{
		{role = .Static_Text, label = "Search", bounds = Rect{0.05, 0.04, 0.20, 0.04}, flags = {.Ocr_Derived}},       // duplicate -> drop
		{role = .Static_Text, label = "Bucharest 8°", bounds = Rect{0.05, 0.22, 0.20, 0.05}, flags = {.Ocr_Derived}}, // distinct -> keep
		{role = .Static_Text, label = "10-Day Forecast", bounds = Rect{0.40, 0.45, 0.30, 0.06}, flags = {.Ocr_Derived}}, // distinct -> keep
	}
	merged := merge_ax_and_ocr_nodes_dedup(ax[:], ocr[:], 32, context.temp_allocator)
	testing.expect_value(t, len(merged), 4)
	testing.expect_value(t, merged[2].label, "Bucharest 8°")
	testing.expect_value(t, merged[3].label, "10-Day Forecast")
}

@(test)
test_multi_locale_numeric_normalization_and_assert :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Romanian / European dot-thousands, US comma-thousands, French narrow-NBSP, Eastern Arabic, Persian
	testing.expect_value(t, normalize_numeric_locale("79.520", context.temp_allocator), "79520")
	testing.expect_value(t, normalize_numeric_locale("79,520", context.temp_allocator), "79520")
	testing.expect_value(t, normalize_numeric_locale("79\u202f520", context.temp_allocator), "79520")
	testing.expect_value(t, normalize_numeric_locale("٧٩٥٢٠", context.temp_allocator), "79520")
	testing.expect_value(t, normalize_numeric_locale("٧٩٬٥٢٠", context.temp_allocator), "79520")
	testing.expect_value(t, normalize_numeric_locale("۷۹۵۲۰", context.temp_allocator), "79520")
	testing.expect_value(t, normalize_numeric_locale("1.704.000", context.temp_allocator), "1704000")
	testing.expect_value(t, normalize_numeric_locale("$1,704,000.50", context.temp_allocator), "$1704000.50")
	testing.expect_value(t, normalize_numeric_locale("0,84", context.temp_allocator), "0.84")
	testing.expect_value(t, normalize_numeric_locale("٤٫٨", context.temp_allocator), "4.8")
	// Real decimals must stay intact
	testing.expect_value(t, normalize_numeric_locale("12.50", context.temp_allocator), "12.50")
	testing.expect_value(t, normalize_numeric_locale("2.1%", context.temp_allocator), "2.1%")

	// script_check_assert matches across locales (e.g. ro-RO Calculator "79.520" vs "79520" or "79,520" or "٧٩٥٢٠")
	ok1, err1 := script_check_assert("Calculator display: 79.520", "79520", "", "")
	testing.expect(t, ok1, err1)
	ok2, err2 := script_check_assert("Calculator display: 79.520", "79,520", "", "")
	testing.expect(t, ok2, err2)
	ok3, err3 := script_check_assert("الإجمالي ٧٩٬٥٢٠ درهم", "79520", "", "")
	testing.expect(t, ok3, err3)
	ok4, err4 := script_check_assert("Rata: 0,84%", "0.84", "", "")
	testing.expect(t, ok4, err4)
	ok5, _ := script_check_assert("Calculator display: 79.520", "80520", "", "")
	testing.expect(t, !ok5, "unrelated numbers must not match")
	// Absent check also catches locale-equivalent numbers
	ok_abs, _ := script_check_assert("Total: 79.520", "", "79520", "")
	testing.expect(t, !ok_abs, "absent assertion must detect locale-equivalent forbidden number")
}

@(test)
test_new_document_window_selection :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app_p, ok_p := new_document_applescript_app("Pages")
	testing.expect(t, ok_p && app_p == "Pages")
	app_k, ok_k := new_document_applescript_app("com.apple.iWork.Keynote")
	testing.expect(t, ok_k && app_k == "Keynote")
	app_n, ok_n := new_document_applescript_app("numbers")
	testing.expect(t, ok_n && app_n == "Numbers")
	app_t, ok_t := new_document_applescript_app("TextEdit")
	testing.expect(t, ok_t && app_t == "TextEdit")
	_, ok_x := new_document_applescript_app("Calculator")
	testing.expect(t, !ok_x)

	before := make(map[u32]bool, 4, context.temp_allocator)
	before[6001] = true
	before[6002] = true

	modal := Cua_Window_Info{window_id = 6001, pid = 901, w = 800, h = 520, layer = 8, is_onscreen = true}
	copy(modal.title[:], "Open")
	existing := Cua_Window_Info{window_id = 6002, pid = 901, w = 900, h = 700, layer = 0, is_onscreen = true}
	copy(existing.title[:], "UserReport.pages")
	fresh := Cua_Window_Info{window_id = 6003, pid = 901, w = 900, h = 700, layer = 0, is_onscreen = true}
	copy(fresh.title[:], "Untitled")

	// Only chooser present -> returns 0 so open_target waits for the created document
	only_modal := [1]Cua_Window_Info{modal}
	w0, n0 := select_best_new_document_window(only_modal[:], 901, before)
	testing.expect_value(t, w0, u32(0))
	testing.expect(t, !n0)

	// Fresh blank document wins over both chooser and pre-existing user document
	all := [3]Cua_Window_Info{modal, existing, fresh}
	w1, n1 := select_best_new_document_window(all[:], 901, before)
	testing.expect_value(t, w1, u32(6003))
	testing.expect(t, n1)
}

@(test)
test_new_document_cold_launch_reuses_auto_blank_window :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	before_empty := make(map[u32]bool, 4, context.temp_allocator)

	// 1. Cold launch of TextEdit: no windows yet at 100ms -> Wait (do NOT fire premature Cmd+N).
	d0, w0, _ := decide_new_document_action(nil, 950, before_empty, true, 100.0, 0)
	testing.expect_value(t, d0, New_Doc_Wait_Decision.Wait)
	testing.expect_value(t, w0, u32(0))

	// 2. At 200ms, TextEdit auto-spawns "Untitled 2" -> Reuse_Window immediately (zero double blank windows!).
	auto_blank := Cua_Window_Info{window_id = 7001, pid = 950, w = 720, h = 540, layer = 0, is_onscreen = true}
	copy(auto_blank.title[:], "Untitled 2")
	wins_blank := [1]Cua_Window_Info{auto_blank}
	d1, w1, new1 := decide_new_document_action(wins_blank[:], 950, before_empty, true, 200.0, 0)
	testing.expect_value(t, d1, New_Doc_Wait_Decision.Reuse_Window)
	testing.expect_value(t, w1, u32(7001))
	testing.expect(t, new1)

	// 3. Cold launch that opened an "Open" file chooser instead of a blank doc -> Create_New right after 120ms.
	chooser := Cua_Window_Info{window_id = 7002, pid = 950, w = 800, h = 520, layer = 8, is_onscreen = true}
	copy(chooser.title[:], "Open")
	wins_chooser := [1]Cua_Window_Info{chooser}
	d2, _, _ := decide_new_document_action(wins_chooser[:], 950, before_empty, true, 150.0, 0)
	testing.expect_value(t, d2, New_Doc_Wait_Decision.Create_New)

	// 4. Cold launch that only restored a named user document ("Taxes2025.rtf") -> must NOT reuse user doc;
	// waits during grace period, then requests Create_New once grace expires.
	restored := Cua_Window_Info{window_id = 7003, pid = 950, w = 800, h = 600, layer = 0, is_onscreen = true}
	copy(restored.title[:], "Taxes2025.rtf")
	wins_restored := [1]Cua_Window_Info{restored}
	d3, _, _ := decide_new_document_action(wins_restored[:], 950, before_empty, true, 200.0, 0)
	testing.expect_value(t, d3, New_Doc_Wait_Decision.Wait)
	d4, _, _ := decide_new_document_action(wins_restored[:], 950, before_empty, true, 600.0, 0)
	testing.expect_value(t, d4, New_Doc_Wait_Decision.Create_New)

	// 5. Warm app (already had windows before open) -> requests Create_New promptly without waiting 550ms.
	before_warm := make(map[u32]bool, 4, context.temp_allocator)
	before_warm[7003] = true
	d5, _, _ := decide_new_document_action(wins_restored[:], 950, before_warm, false, 100.0, 0)
	testing.expect_value(t, d5, New_Doc_Wait_Decision.Create_New)
}

@(private = "file")
Mock_Close_Harness :: struct {
	window_alive:     bool,
	show_save_sheet:  bool,
	close_called:     int,
	pressed_ids:      [dynamic]u64,
	close_on_discard: bool,
	sheet_nodes:      []Ui_Node,
}

@(private = "file")
g_mock_close_harness: ^Mock_Close_Harness

@(private = "file")
mock_close_issue :: proc(pid: i32, window_id: u32, close_app: bool, allocator := context.temp_allocator) -> (bool, string) {
	_, _, _, _ = pid, window_id, close_app, allocator
	g_mock_close_harness.close_called += 1
	if !g_mock_close_harness.show_save_sheet {
		g_mock_close_harness.window_alive = false
	}
	return true, ""
}

@(private = "file")
mock_close_exists :: proc(window_id: u32) -> bool {
	_ = window_id
	return g_mock_close_harness.window_alive
}

@(private = "file")
mock_close_read_nodes :: proc(pid: i32, window_id: u32, allocator := context.temp_allocator) -> []Ui_Node {
	_, _, _ = pid, window_id, allocator
	if g_mock_close_harness.show_save_sheet {
		return g_mock_close_harness.sheet_nodes
	}
	return nil
}

@(private = "file")
mock_close_press_node :: proc(pid: i32, window_id: u32, native_id: u64) -> bool {
	_, _ = pid, window_id
	append(&g_mock_close_harness.pressed_ids, native_id)
	if g_mock_close_harness.close_on_discard && native_id == 9001 {
		g_mock_close_harness.show_save_sheet = false
		g_mock_close_harness.window_alive = false
	}
	return true
}

@(private = "file")
mock_close_has_save_win :: proc(pid: i32, window_id: u32) -> bool {
	_, _ = pid, window_id
	return g_mock_close_harness.show_save_sheet
}

@(private = "file")
mock_close_noop_sleep :: proc(ms: int) {
	_ = ms
}

@(test)
test_cua_close_save_sheet_detection_and_ownership_guard :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Pure Save-sheet AX detector checks
	plain_nodes := []Ui_Node{
		{native_id = 1, role = .Text_Field, label = "Document Body", value = "Hello"},
	}
	has0, btn0 := cua_detect_save_sheet(plain_nodes)
	testing.expect(t, !has0 && btn0 == nil, "clean window must not trigger save_sheet")

	textedit_sheet := []Ui_Node{
		{parent = 0, native_id = 9000, role = .Dialog, label = "Save"},
		{parent = 1, native_id = 9001, role = .Button, label = "Delete"},
		{parent = 1, native_id = 9002, role = .Button, label = "Cancel"},
		{parent = 1, native_id = 9003, role = .Button, label = "Save"},
	}
	has1, btn1 := cua_detect_save_sheet(textedit_sheet)
	testing.expect(t, has1 && btn1 != nil && btn1.native_id == 9001, "TextEdit Delete sheet button must be detected")

	curly_sheet := []Ui_Node{
		{parent = 0, native_id = 9100, role = .Dialog, label = "Do you want to save the changes?"},
		{parent = 1, native_id = 9101, role = .Button, label = "Don’t Save"},
		{parent = 1, native_id = 9102, role = .Button, label = "Cancel"},
		{parent = 1, native_id = 9103, role = .Button, label = "Save"},
	}
	has2, btn2 := cua_detect_save_sheet(curly_sheet)
	testing.expect(t, has2 && btn2 != nil && btn2.native_id == 9101, "curly-apostrophe Don't Save button must be detected")

	ops := Desktop_Close_Ops{
		issue_close     = mock_close_issue,
		window_exists   = mock_close_exists,
		read_nodes      = mock_close_read_nodes,
		press_node      = mock_close_press_node,
		has_save_window = mock_close_has_save_win,
		sleep_ms        = mock_close_noop_sleep,
	}

	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	info := Surface_Info{
		id         = "win:4401",
		kind       = .Desktop_Window,
		title      = "Untitled 2",
		app_or_url = "TextEdit",
		pid        = 440,
		window_id  = 4401,
	}

	// 2. Non-agent-owned dirty window (with force_user_window:true, discard_changes:false):
	// MUST NOT click Delete and MUST report closed=false, save_sheet=true!
	h := Mock_Close_Harness{
		window_alive     = true,
		show_save_sheet  = true,
		close_on_discard = true,
		sheet_nodes      = textedit_sheet,
		pressed_ids      = make([dynamic]u64, 0, 4, context.temp_allocator),
	}
	g_mock_close_harness = &h
	defer { g_mock_close_harness = nil }

	r_user := cua_close_desktop_window_with(ops, &reg, info, false, true, false, context.temp_allocator)
	testing.expect(t, len(r_user.error_msg) == 0, r_user.error_msg)
	testing.expect(t, !r_user.closed, "dirty user window with Save sheet must NOT falsely report closed=true")
	testing.expect(t, r_user.save_sheet, "save_sheet must be true when Save sheet appears")
	testing.expect(t, !r_user.discarded, "must NOT discard unsaved user data")
	testing.expect_value(t, len(h.pressed_ids), 0)
	testing.expect(t, h.window_alive, "user window must remain open")

	// 3. Agent-owned dirty scratch window (in agent_opened_windows):
	// Dismisses the Save sheet cleanly via Delete button and verifies the window actually closed!
	reg.agent_opened_windows[4401] = true
	clear(&h.pressed_ids)
	h.window_alive = true
	h.show_save_sheet = true

	r_owned := cua_close_desktop_window_with(ops, &reg, info, false, false, false, context.temp_allocator)
	testing.expect(t, len(r_owned.error_msg) == 0, r_owned.error_msg)
	testing.expect(t, r_owned.closed, "agent-owned scratch window must close after dismissing Save sheet")
	testing.expect(t, r_owned.save_sheet)
	testing.expect(t, r_owned.discarded)
	testing.expect_value(t, len(h.pressed_ids), 1)
	testing.expect_value(t, h.pressed_ids[0], u64(9001))
	testing.expect(t, !h.window_alive)

	// 4. Non-agent-owned dirty window WITH explicit discard_changes:true + force_user_window:true:
	// Allowed to dismiss Save sheet cleanly and verify close.
	delete_key(&reg.agent_opened_windows, u32(4401))
	clear(&h.pressed_ids)
	h.window_alive = true
	h.show_save_sheet = true

	r_disc := cua_close_desktop_window_with(ops, &reg, info, false, true, true, context.temp_allocator)
	testing.expect(t, len(r_disc.error_msg) == 0, r_disc.error_msg)
	testing.expect(t, r_disc.closed && r_disc.discarded, "explicit discard_changes:true should dismiss Save sheet")
	testing.expect_value(t, len(h.pressed_ids), 1)

	// 5. Clean agent-owned window (no Save sheet): closes immediately without pressing any sheet button.
	reg.agent_opened_windows[4401] = true
	clear(&h.pressed_ids)
	h.window_alive = true
	h.show_save_sheet = false

	r_clean := cua_close_desktop_window_with(ops, &reg, info, false, false, false, context.temp_allocator)
	testing.expect(t, r_clean.closed && !r_clean.save_sheet && !r_clean.discarded)
	testing.expect_value(t, len(h.pressed_ids), 0)

	// 6. End-to-end MCP `cua_close` JSON response check (non-agent-owned dirty window -> closed:false, save_sheet:true).
	sm: Session_Manager
	session_manager_init(&sm, enable_overlay = false)
	defer session_manager_destroy(&sm)
	registry_add_mock(&reg, "win:4401", .Desktop_Window, "Untitled 2", "TextEdit", plain_nodes)
	if m := registry_find_mock(&reg, "win:4401"); m != nil {
		m.info.pid = 440
		m.info.window_id = 4401
	}
	delete_key(&reg.agent_opened_windows, u32(4401))
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	prev_ops := cua_set_desktop_close_ops_override(&ops)
	defer cua_set_desktop_close_ops_override(prev_ops)

	clear(&h.pressed_ids)
	h.window_alive = true
	h.show_save_sheet = true
	close_v, _ := json.parse(transmute([]u8)string(`{"surface":"win:4401","force_user_window":true}`), allocator = context.temp_allocator)
	cp1, cerr1 := mcp_dispatch_tool(&ctx, "cua_close", close_v.(json.Object), context.temp_allocator)
	testing.expect(t, !cerr1, cp1)
	testing.expect(t, strings.contains(cp1, `"closed":false`), cp1)
	testing.expect(t, strings.contains(cp1, `"save_sheet":true`), cp1)
	testing.expect_value(t, len(h.pressed_ids), 0)

	// With agent ownership: MCP `cua_close` discards sheet cleanly and returns closed:true, discarded:true.
	reg.agent_opened_windows[4401] = true
	close_v2, _ := json.parse(transmute([]u8)string(`{"surface":"win:4401"}`), allocator = context.temp_allocator)
	cp2, cerr2 := mcp_dispatch_tool(&ctx, "cua_close", close_v2.(json.Object), context.temp_allocator)
	testing.expect(t, !cerr2, cp2)
	testing.expect(t, strings.contains(cp2, `"closed":true`), cp2)
	testing.expect(t, strings.contains(cp2, `"discarded":true`), cp2)
	testing.expect_value(t, len(h.pressed_ids), 1)
}
