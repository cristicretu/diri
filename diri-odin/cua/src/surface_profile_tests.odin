package cua

import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

@(test)
test_auto_shift_key_normalization :: proc(t: ^testing.T) {
	// Uppercase ASCII letters auto-apply Shift (bit 1) and lowercase the base key
	// so Zed/Vim `key:"G"` never silently sends lowercase `g`!
	cases := [][3]string{
		{`{"op":"key","key":"G"}`, "g", "1"},
		{`{"op":"key","key":":"}`, ";", "1"},
		{`{"op":"key","key":"!"}`, "1", "1"},
		{`{"op":"key","key":"?"}`, "/", "1"},
		{`{"op":"key","key":"Cmd+Z"}`, "z", "9"},
		{`{"op":"key","key":"a","mods":["cmd"]}`, "a", "8"},
		{`{"op":"key","key":"Escape"}`, "Escape", "0"},
		{`{"op":"key","key":"Enter"}`, "Enter", "0"},
	}
	for tc in cases {
		val, err := json.parse(transmute([]u8)tc[0], allocator = context.temp_allocator)
		testing.expect(t, err == .None, "case JSON should parse")
		arr := make(json.Array, 1, context.temp_allocator)
		arr[0] = val
		acts := mcp_parse_actions_array(arr, context.temp_allocator)
		testing.expect_value(t, len(acts), 1)
		ak, is_k := acts[0].(Act_Key)
		testing.expect(t, is_k, "parsed action must be Act_Key")
		testing.expect_value(t, ak.key, tc[1])
		want_m: u8 = 0
		if tc[2] == "1" do want_m = 1
		else if tc[2] == "8" do want_m = 8
		else if tc[2] == "9" do want_m = 9
		testing.expect_value(t, ak.mods, want_m)
	}
}

@(test)
test_surface_profile_builtins_and_learning_persistence :: proc(t: ^testing.T) {
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if len(tmp_dir) == 0 do tmp_dir = os.get_env("TEMP", context.temp_allocator)
	if len(tmp_dir) == 0 do tmp_dir = os.get_env("TMP", context.temp_allocator)
	if len(tmp_dir) == 0 do tmp_dir = "."
	tmp, _ := filepath.join({tmp_dir, "diri_cua_surface_profile_test.json"}, context.temp_allocator)
	os.remove(tmp)
	surface_profile_set_store_path_for_test(tmp)
	defer {
		surface_profile_set_store_path_for_test("")
		os.remove(tmp)
	}

	// 1. Canonical keys normalize www/ports/paths and desktop app casing
	testing.expect_value(t, surface_profile_key("https://www.excalidraw.com/#room=123", context.temp_allocator), "web:excalidraw.com")
	testing.expect_value(t, surface_profile_key("https://www.figma.com/slides/abc/Untitled", context.temp_allocator), "web:figma.com")
	testing.expect_value(t, surface_profile_key("Numbers", context.temp_allocator), "mac:numbers")

	// 2. Pre-warmed builtins work out of the box on Try #1
	ex_p, ex_ok := surface_profile_lookup("https://excalidraw.com/")
	testing.expect(t, ex_ok, "excalidraw builtin should exist")
	testing.expect(t, ex_p.trusted_canvas_drag, "excalidraw requires trusted canvas drag")
	testing.expect_value(t, ex_p.min_drag_ms, u16(180))

	kn_p, kn_ok := surface_profile_lookup("Keynote")
	testing.expect(t, kn_ok, "Keynote builtin should exist")
	testing.expect(t, kn_p.text_enter_double_click, "Keynote placeholders need double-click")

	num_p, num_ok := surface_profile_lookup("Numbers")
	testing.expect(t, num_ok, "Numbers builtin should exist")
	testing.expect(t, num_p.atomic_table_paste, "Numbers needs atomic table paste")

	// 3. Unseen app starts unknown, learns via escalation, and reloads cleanly from disk!
	_, unk_ok := surface_profile_lookup("https://brandnew-canvas-app.example.io/board/1")
	testing.expect(t, !unk_ok, "unseen app should not be pre-populated")

	learned := surface_profile_record_escalation("https://brandnew-canvas-app.example.io/board/1", Surface_Profile{
		trusted_canvas_drag = true,
		min_drag_ms         = 180,
		canvas_focus_click  = true,
	})
	testing.expect_value(t, learned.escalation_count, 1)
	testing.expect_value(t, learned.min_drag_ms, u16(180))

	// Simulate fresh process reload from the persisted JSON store
	surface_profile_set_store_path_for_test(tmp)
	reloaded, rel_ok := surface_profile_lookup("https://brandnew-canvas-app.example.io/board/99")
	testing.expect(t, rel_ok, "learned profile must persist across restarts")
	testing.expect(t, reloaded.trusted_canvas_drag, "trusted_canvas_drag must persist")
	testing.expect_value(t, reloaded.min_drag_ms, u16(180))
	testing.expect_value(t, reloaded.escalation_count, 1)
}

@(test)
test_mirror_harvest_swipe_coords_viewport_anchored :: proc(t: ^testing.T) {
	// Device Hub phone viewport occupying right 60% of window: x=0.35..0.95, y=0.05..0.95
	x0, y0, x1, y1 := mirror_harvest_swipe_coords(nil, "Device Hub", 0.35, 0.05, 0.60, 0.90, "down", 420)
	testing.expect(t, abs(x0 - 0.65) < 0.01 && abs(x1 - 0.65) < 0.01, "down swipe stays centered on phone viewport")
	testing.expect(t, y0 > 0.72 && y1 < 0.28, "down swipe spans ~60% of phone viewport height")

	ux0, uy0, ux1, uy1 := mirror_harvest_swipe_coords(nil, "Device Hub", 0.35, 0.05, 0.60, 0.90, "up", -420)
	testing.expect(t, abs(ux0 - 0.65) < 0.01 && abs(ux1 - 0.65) < 0.01, "up swipe stays centered")
	testing.expect(t, uy0 < 0.28 && uy1 > 0.72, "up swipe drags downward")

	rx0, ry0, rx1, ry1 := mirror_harvest_swipe_coords(nil, "Device Hub", 0.35, 0.05, 0.60, 0.90, "right", 420)
	testing.expect(t, rx0 > rx1 && abs(ry0 - ry1) < 0.001, "right swipe drags leftward horizontally")
}

@(test)
test_write_json_string_sanitizes_invalid_utf8 :: proc(t: ^testing.T) {
	bad_bytes := [?]u8{'A', 't', 'e', 'n', 'c', 'i', 0xC3, 0xB3, 'n', ' ', 0xFF, ' ', 0xE2, 0x80, 'x'}
	sb := strings.builder_make(0, 64, context.temp_allocator)
	write_json_string(&sb, string(bad_bytes[:]))
	out := strings.to_string(sb)
	testing.expect(t, strings.contains(out, "Atención"), "valid UTF-8 accents must be preserved")
	testing.expect(t, strings.contains(out, `\ufffd`), "invalid UTF-8 bytes must be escaped as \\ufffd")
	for i := 0; i < len(out); i += 1 {
		testing.expect(t, out[i] != 0xFF, "raw 0xFF must never leak into JSON output")
	}
}

@(test)
test_surface_profile_format_and_append_hints :: proc(t: ^testing.T) {
	// Canvas web app gets trusted drag + focus_click hint
	h_ex := surface_profile_format_hint(.Browser_Tab, "https://excalidraw.com/", "", context.temp_allocator)
	testing.expect(t, strings.contains(h_ex, "canvas=auto_trusted_drag(min_drag_ms=180,focus_click=auto)"), h_ex)

	// Spreadsheet app gets atomic TSV paste hint
	h_num := surface_profile_format_hint(.Desktop_Window, "Numbers", "", context.temp_allocator)
	testing.expect(t, strings.contains(h_num, "table=auto_tsv_paste"), h_num)

	// Presentation app gets slide placeholder double-click hint
	h_kn := surface_profile_format_hint(.Desktop_Window, "Keynote", "", context.temp_allocator)
	testing.expect(t, strings.contains(h_kn, "slides=auto_double_click_placeholder"), h_kn)

	// Zed with Vim NORMAL status bar gets both vim=NORMAL and paste:true hint
	h_zed := surface_profile_format_hint(.Desktop_Window, "Zed", "@28 btn \"-- NORMAL -- HTML\"", context.temp_allocator)
	testing.expect(t, strings.contains(h_zed, "vim=NORMAL"), h_zed)
	testing.expect(t, strings.contains(h_zed, "paste:true"), h_zed)

	// Mirrored iPhone gets Device Hub / cua_repl hint
	h_ios := surface_profile_format_hint(.Iphone_Mirror, "Device Hub", "", context.temp_allocator)
	testing.expect(t, strings.contains(h_ios, "iphone_mirror("), h_ios)
	testing.expect(t, strings.contains(h_ios, "cua_repl"), h_ios)

	// Plain unknown website gets zero token tax ("")
	h_plain := surface_profile_format_hint(.Browser_Tab, "https://example.org/docs", "Hello world", context.temp_allocator)
	testing.expect_value(t, h_plain, "")

	// Idempotent append (never doubles [surface_hint:])
	once := surface_profile_append_hint("[win:1] Sheet\n@1 btn \"A1\"\n", .Desktop_Window, "Numbers", context.temp_allocator)
	twice := surface_profile_append_hint(once, .Desktop_Window, "Numbers", context.temp_allocator)
	testing.expect_value(t, strings.count(twice, "[surface_hint:"), 1)
}
