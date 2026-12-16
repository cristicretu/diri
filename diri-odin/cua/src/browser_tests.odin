package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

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
	testing.expect_value(t, EXT_EXPECTED_VERSION, "1.5.0")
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
