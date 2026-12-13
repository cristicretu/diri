package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// BACKGROUND-FIRST + AGENT CURSOR TESTS
//
// Nothing here appears on the person's displays or takes their focus:
// - the fixture app (tests/fixture_app.m) is an LSUIElement app whose only window sits at
//   (-20000, -20000), opened by the code under test with activates = NO, and killed after;
// - the cursor selftest runs the built `diri-cua selftest-cursor` (AppKit needs the main
//   thread, which the test runner owns) against an offscreen frame;
// - PNGs render the cursor layers into a bitmap, no window at all.
// Run `./build.sh` first: the selftest test executes ../build/cua/diri-cua.
// ═════════════════════════════════════════════════════════════════════════════

// ── Focus guard (pure logic, fake frontmost app) ─────────────────────────────

@(private = "file")
Fake_Front :: struct {
	seq:       []i32, // frontmost pid returned by successive frontmost() calls (last repeats)
	idx:       int,
	activated: i32,
}

@(private = "file")
g_fake: Fake_Front

@(private = "file")
fake_ops :: proc() -> Focus_Ops {
	return Focus_Ops{
		frontmost = proc() -> i32 {
			v := g_fake.seq[min(g_fake.idx, len(g_fake.seq) - 1)]
			g_fake.idx += 1
			if g_fake.activated != 0 do return g_fake.activated
			return v
		},
		activate = proc(pid: i32) -> bool {
			g_fake.activated = pid
			return true
		},
		app_name = proc(pid: i32, allocator := context.temp_allocator) -> string {
			return fmt.aprintf("app%d", pid, allocator = allocator)
		},
	}
}

@(test)
test_focus_guard_puts_the_person_back_only_when_the_target_took_focus :: proc(t: ^testing.T) {
	// The target (200) activates itself during a click: the person's app (100) goes back in front.
	seq1 := []i32{100, 200}
	g_fake = Fake_Front{seq = seq1}
	rep := focus_guard_with(fake_ops(), 100, 200, "click", 200, context.temp_allocator)
	testing.expect(t, rep.taken && rep.restored, "target took focus: must be reported and undone")
	testing.expect_value(t, g_fake.activated, i32(100))
	testing.expect(t, strings.contains(rep.note, "app200 came to the front during click"), rep.note)
	testing.expect(t, strings.contains(rep.note, "app100 was put back"), rep.note)

	// The person switched to another app (300) themselves: leave them alone.
	seq2 := []i32{300}
	g_fake = Fake_Front{seq = seq2}
	rep2 := focus_guard_with(fake_ops(), 100, 200, "click", 0, context.temp_allocator)
	testing.expect(t, !rep2.taken, "a switch the person made is not ours to undo")
	testing.expect_value(t, g_fake.activated, i32(0))

	// The target was already in front: nothing was taken.
	seq3 := []i32{200}
	g_fake = Fake_Front{seq = seq3}
	rep3 := focus_guard_with(fake_ops(), 200, 200, "click", 0, context.temp_allocator)
	testing.expect(t, !rep3.taken && len(rep3.note) == 0)
	g_fake = {}
}

@(test)
test_act_result_reports_foreground :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	nodes := [1]Ui_Node{{role = .Button, flags = {.Enabled}, bounds = {0.1, 0.1, 0.2, 0.1}, label = "Go", native_id = 1}}
	registry_add_mock(&reg, "mock:fg", .Mock_Surface, "Fg", "x", nodes[:])

	s, _ := session_acquire(&sm, "mock:fg", "")
	session_note_focus(s, "Safari came to the front during click; Notes was put back in front.")
	acts := [1]Action{Act_Click{ref = 1}}
	rep := session_act_batch(&reg, &sm, "mock:fg", "", acts[:], false)
	defer delete(rep.diff_text)
	defer delete(rep.error_msg)
	defer delete(rep.foreground)
	testing.expect(t, strings.contains(rep.foreground, "Safari came to the front"), "batch must carry the focus note")
	testing.expect_value(t, len(s.focus_note), 0)
}

// ── Model-facing copy ────────────────────────────────────────────────────────

@(test)
test_tools_tell_the_model_to_stay_in_the_background :: proc(t: ^testing.T) {
	ctx := Mcp_Context{}
	init_resp, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`, context.temp_allocator)
	v, perr := json.parse(transmute([]u8)init_resp, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, "initialize reply must be valid JSON")
	res := v.(json.Object)["result"].(json.Object)
	instr := res["instructions"].(json.String)
	testing.expect(t, strings.contains(instr, "cua_open"))
	testing.expect(t, strings.contains(instr, "never with a shell `open`"))

	list_resp, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`, context.temp_allocator)
	lv, lerr := json.parse(transmute([]u8)list_resp, allocator = context.temp_allocator)
	testing.expect(t, lerr == .None, "tools/list must be valid JSON")
	tools := lv.(json.Object)["result"].(json.Object)["tools"].(json.Array)
	found_open := false
	for tv in tools {
		to := tv.(json.Object)
		name := to["name"].(json.String)
		desc := strings.to_lower(to["description"].(json.String), context.temp_allocator)
		testing.expectf(t, !strings.contains(desc, "activate the") && !strings.contains(desc, "bring it to the front"), "%s must not suggest activating", name)
		if name == "cua_open" {
			found_open = true
			testing.expect(t, strings.contains(desc, "without taking the person's focus"))
		}
	}
	testing.expect(t, found_open, "cua_open must be offered")
}

// ── Agent cursor ─────────────────────────────────────────────────────────────

@(private = "file")
cua_binary_path :: proc() -> string {
	for p in ([2]string{"../build/cua/diri-cua", "build/cua/diri-cua"}) {
		if os.exists(p) do return p
	}
	return ""
}

@(test)
test_cursor_window_is_click_through_nonactivating_and_only_lives_during_actions :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	bin := cua_binary_path()
	if !testing.expect(t, len(bin) > 0, "run ./build.sh first: this test executes build/cua/diri-cua") do return
	st, stdout, _, err := os.process_exec(os.Process_Desc{command = {bin, "selftest-cursor"}}, context.temp_allocator)
	if !testing.expect(t, err == nil && st.exited && st.exit_code == 0, "selftest-cursor must run") do return
	out := strings.trim_space(string(stdout))
	if strings.contains(out, `"skipped"`) {
		testing.expect(t, true) // no window server (CI over SSH): nothing to draw
		return
	}
	v, perr := json.parse(transmute([]u8)out, allocator = context.temp_allocator)
	if !testing.expectf(t, perr == .None, "selftest output must be JSON: %s", out) do return
	o := v.(json.Object)
	num :: proc(o: json.Object, k: string) -> i64 {
		#partial switch x in o[k] {
		case json.Integer: return x
		case json.Float:   return i64(x)
		}
		return -1
	}
	testing.expect_value(t, num(o, "count_before"), 0) // idle: no window
	testing.expect_value(t, num(o, "count_during"), 1)
	testing.expect_value(t, num(o, "count_second"), 1) // one lane, one window
	testing.expect_value(t, num(o, "count_fading"), 1) // the cursor and edge light fade out first
	testing.expect_value(t, num(o, "count_after"), 0) // then the panel closes
	testing.expect(t, !o["rim_gpu_after"].(json.Boolean), "the edge light's GPU state must be dropped with the last lane")
	testing.expect_value(t, num(o, "front_during"), num(o, "front_before"))
	testing.expect_value(t, num(o, "front_after"), num(o, "front_before"))

	lane := o["lane"].(json.Object)
	want_true := []string{"exists", "visible", "nonactivating", "ignores_mouse", "sharing_none", "transient"}
	for k in want_true do testing.expectf(t, lane[k].(json.Boolean), "lane.%s must be true: %s", k, out)
	want_false := []string{"key", "can_key", "can_main", "in_cycle", "app_active"}
	for k in want_false do testing.expectf(t, !lane[k].(json.Boolean), "lane.%s must be false: %s", k, out)
	testing.expect_value(t, num(lane, "policy"), 1) // Accessory: no Dock icon, not in Cmd-Tab
	testing.expectf(t, lane["rim"].(json.Boolean), "a driven window gets the edge light: %s", out)
	testing.expect(t, !o["lane_after"].(json.Object)["exists"].(json.Boolean))
}

// Reads the app's own provider icon tint (agent_logo_tint in ../src/fluid_components.odin,
// `case N: return Color{r, g, b, a}`) so the PNGs use the colours Diri passes at runtime.
@(private = "file")
app_logo_tint :: proc(logo_id: int) -> u32 {
	for p in ([2]string{"../src/fluid_components.odin", "src/fluid_components.odin"}) {
		data, err := os.read_entire_file(p, context.temp_allocator)
		if err != nil do continue
		want := fmt.tprintf("case %d:", logo_id)
		for line in strings.split_lines(string(data), context.temp_allocator) {
			l := strings.trim_space(line)
			if !strings.has_prefix(l, want) do continue
			open := strings.index(l, "Color{")
			if open < 0 do return 0
			close := strings.index_byte(l[open:], '}')
			parts := strings.split(l[open + 6:open + close], ",", context.temp_allocator)
			if len(parts) < 3 do return 0
			v: u32 = 0
			for i in 0 ..< 3 {
				f, _ := strconv.parse_f32(strings.trim_space(parts[i]))
				v = v << 8 | u32(clamp(f, 0, 1) * 255 + 0.5)
			}
			return v << 8 | 0xFF
		}
	}
	return 0
}

@(test)
test_tint_env_parses :: proc(t: ^testing.T) {
	testing.expect_value(t, parse_tint_hex("D97857"), u32(0xD97857FF))
	testing.expect_value(t, parse_tint_hex("#4f8ffa"), u32(0x4F8FFAFF))
	testing.expect_value(t, parse_tint_hex(""), u32(0))
	testing.expect_value(t, parse_tint_hex("zz0000"), u32(0))
}

@(test)
test_cursor_png_renders :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	claude := app_logo_tint(0) // Claude coral, as the sidebar asterisk
	gemini := app_logo_tint(3) // Gemini blue, as the sidebar star
	if !testing.expect(t, claude != 0 && gemini != 0, "provider tints must be readable from ../src/fluid_components.odin") do return
	tints := [3]u32{claude, CURSOR_NEUTRAL_RGBA, gemini} // Codex's mark is monochrome
	labels := [3]cstring{"claude", "codex", "gemini"}

	dir := os.get_env("DIRI_CUA_PNG_DIR", context.temp_allocator)
	keep := len(dir) > 0
	if !keep do dir = fmt.tprintf("%s/diri-cua-png-%d", cua_tmp_dir(), os.get_pid())
	_ = os.make_directory_all(dir)
	defer if !keep do _ = os.remove_all(dir)
	cases := [4]struct{name: string, dark: bool, lanes: i32}{
		{"cursor-light.png", false, 1}, {"cursor-dark.png", true, 1},
		{"cursor-light-3-agents.png", false, 3}, {"cursor-dark-3-agents.png", true, 3},
	}
	for c in cases {
		p := fmt.tprintf("%s/%s", dir, c.name)
		ok := cua_hal_overlay_render_png(strings.clone_to_cstring(p, context.temp_allocator), c.dark, c.lanes, &tints[0], &labels[0])
		testing.expectf(t, ok, "render %s", p)
		fi, ferr := os.stat(p, context.temp_allocator)
		testing.expectf(t, ferr == nil && fi.size > 1000, "%s must be a real PNG", p)
	}
}

@(test)
test_rim_png_renders :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	dir := fmt.tprintf("%s/diri-cua-rim-%d", cua_tmp_dir(), os.get_pid())
	_ = os.make_directory_all(dir)
	defer _ = os.remove_all(dir)
	for c in ([4]struct{name: string, scene: i32, rim: bool}{{"a", 0, false}, {"b", 0, true}, {"c", 1, false}, {"d", 1, true}}) {
		p := fmt.tprintf("%s/%s.png", dir, c.name)
		ok := cua_hal_rim_render_png(strings.clone_to_cstring(p, context.temp_allocator), c.scene, true, c.rim, 2, 1, 1, 1)
		if !ok {
			testing.expect(t, !cua_hal_gui_session_available(), "rim render needs Metal") // CI without a GPU
			return
		}
		fi, ferr := os.stat(p, context.temp_allocator)
		testing.expectf(t, ferr == nil && fi.size > 1000, "%s must be a real PNG", p)
	}
	// The light is drawn: the PNG with it differs from the one without.
	a, _ := os.read_entire_file(fmt.tprintf("%s/a.png", dir), context.temp_allocator)
	b, _ := os.read_entire_file(fmt.tprintf("%s/b.png", dir), context.temp_allocator)
	testing.expect(t, len(a) > 0 && string(a) != string(b))
	testing.expect(t, !cua_hal_rim_gpu_alive(), "offscreen renders must not keep GPU state")
	ms := cua_hal_rim_gpu_ms(3456, 2234, 30)
	testing.expectf(t, ms >= 0 && ms < 2.0, "edge light GPU %.3f ms per full-screen Retina frame", ms)
}

// ── Fixture app: open in the background, act without activating ────────────

@(private = "file")
Fixture :: struct {
	root:   string,
	bundle: string,
	log:    string,
	pid:    i32,
}

@(private = "file")
fixture_source :: proc() -> string {
	for p in ([2]string{"tests/fixture_app.m", "cua/tests/fixture_app.m"}) {
		if os.exists(p) do return p
	}
	return ""
}

// Builds tests/fixture_app.m into /tmp/diri-cua-fx-<pid>-<tag>/CuaFixture.app.
@(private = "file")
fixture_build :: proc(t: ^testing.T, tag: string) -> (fx: Fixture, ok: bool) {
	src := fixture_source()
	if !testing.expect(t, len(src) > 0, "tests/fixture_app.m not found (run tests from cua/)") do return
	fx.root = fmt.aprintf("%s/diri-cua-fx-%d-%s", cua_tmp_dir(), os.get_pid(), tag, allocator = context.temp_allocator)
	fx.bundle = fmt.aprintf("%s/CuaFixture.app", fx.root, allocator = context.temp_allocator)
	fx.log = fmt.aprintf("%s.log", fx.bundle, allocator = context.temp_allocator)
	macos := fmt.tprintf("%s/Contents/MacOS", fx.bundle)
	_ = os.make_directory_all(macos)
	plist := fmt.tprintf(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.diri.cua-fixture.%s.%d</string>
<key>CFBundleExecutable</key><string>CuaFixture</string>
<key>CFBundleName</key><string>CuaFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>CFBundleDocumentTypes</key><array><dict>
<key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSItemContentTypes</key><array><string>public.data</string></array>
</dict></array>
</dict></plist>`, tag, os.get_pid())
	_ = os.write_entire_file(fmt.tprintf("%s/Contents/Info.plist", fx.bundle), transmute([]u8)plist)
	st, _, serr, err := os.process_exec(os.Process_Desc{command = {
		"/usr/bin/clang", "-fobjc-arc", "-mmacosx-version-min=14.0", "-framework", "Cocoa",
		src, "-o", fmt.tprintf("%s/CuaFixture", macos),
	}}, context.temp_allocator)
	if !testing.expectf(t, err == nil && st.exited && st.exit_code == 0, "fixture must compile: %s", string(serr)) do return
	return fx, true
}

@(private = "file")
fixture_log :: proc(fx: Fixture) -> string {
	data, err := os.read_entire_file(fx.log, context.temp_allocator)
	if err != nil do return ""
	return string(data)
}

@(private = "file")
fixture_wait_for :: proc(fx: Fixture, needle: string, ms: int) -> bool {
	for i := 0; i < ms / 50; i += 1 {
		if strings.contains(fixture_log(fx), needle) do return true
		time.sleep(50 * time.Millisecond)
	}
	return strings.contains(fixture_log(fx), needle)
}

@(private = "file")
fixture_cleanup :: proc(fx: Fixture) {
	if fx.pid > 0 do _ = cua_hal_close_window_or_app(fx.pid, 0, true, nil, 0)
	_, _, _, _ = os.process_exec(os.Process_Desc{command = {
		"/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
		"-u", fx.bundle,
	}}, context.temp_allocator)
	_ = os.remove_all(fx.root)
}

// Opens a file in the fixture through cua_open's path (background) and checks that the
// person's frontmost app never changed and the fixture was never activated.
@(private = "file")
fixture_open_background :: proc(t: ^testing.T, fx: ^Fixture) -> bool {
	doc := fmt.tprintf("%s/page.txt", fx.root)
	_ = os.write_entire_file(doc, transmute([]u8)string("fixture"))
	front_before := cua_hal_frontmost_pid()
	rep := open_target(nil, doc, fx.bundle, false, context.temp_allocator)
	if !testing.expectf(t, rep.ok, "open must succeed: %s", rep.error) do return false
	fx.pid = rep.pid
	testing.expect(t, rep.pid > 0, "open must report the app's pid")
	testing.expect(t, fixture_wait_for(fx^, "opened", 5000), "fixture must receive the file")
	testing.expect_value(t, cua_hal_frontmost_pid(), front_before)
	testing.expectf(t, len(rep.foreground) == 0, "nothing may come to the front: %s", rep.foreground)
	log := fixture_log(fx^)
	testing.expectf(t, strings.contains(log, "/page.txt active=0"), "fixture must not be active when the file arrives: %s", log)
	testing.expectf(t, !strings.contains(log, "ACTIVATED"), "fixture must never activate: %s", log)
	return true
}

@(test)
test_open_url_in_background :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	fx, ok := fixture_build(t, "open")
	if !ok do return
	defer fixture_cleanup(fx)
	_ = fixture_open_background(t, &fx)
}

@(test)
test_no_tool_activates_by_default :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	fx, ok := fixture_build(t, "act")
	if !ok do return
	defer fixture_cleanup(fx)
	if !fixture_open_background(t, &fx) do return
	if !testing.expect(t, fixture_wait_for(fx, "window", 3000), "fixture window must exist") do return

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = false)
	reg.cdp_port = 1 // never talk to a real browser from tests
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	wins: [64]Cua_Window_Info
	wn := cua_hal_list_windows(&wins[0], i32(len(wins)))
	sid := ""
	for i := 0; i < int(wn); i += 1 {
		if wins[i].pid == fx.pid do sid = fmt.tprintf("win:%d", wins[i].window_id)
	}
	if !testing.expect(t, len(sid) > 0, "fixture window must be listed") do return

	front_before := cua_hal_frontmost_pid()
	tree, oerr := registry_observe(&reg, &sm, sid, "fx", .Tree, 60, context.temp_allocator)
	testing.expectf(t, len(oerr) == 0, "observe: %s", oerr)
	testing.expect_value(t, cua_hal_frontmost_pid(), front_before)

	ax := cua_hal_check_permissions().accessibility
	press_ref := 0
	if ax {
		// "@N btn    \"Press me\"" in the compact tree
		for line in strings.split_lines(tree, context.temp_allocator) {
			if strings.contains(line, `"Press me"`) && strings.has_prefix(strings.trim_space(line), "@") {
				l := strings.trim_space(line)[1:]
				for c in l {
					if c < '0' || c > '9' do break
					press_ref = press_ref * 10 + int(c - '0')
				}
			}
		}
	}

	batches := [][]Action{
		{Act_Click{x = 0.2, y = 0.3}},                    // pixel click, posted to the pid
		{Act_Key{key = "a"}},                              // key, posted to the pid
		{Act_Scroll{dx = 0, dy = 120}},                    // scroll, posted to the pid
		{Act_Fill{text = "hi"}},                           // text, posted to the pid
		{Act_Click{ref = u16(press_ref), x = 0.2, y = 0.2}}, // AX press when trusted
	}
	for b in batches {
		rep := session_act_batch(&reg, &sm, sid, "fx", b, false, context.temp_allocator)
		testing.expectf(t, len(rep.foreground) == 0, "no action may bring an app forward: %s", rep.foreground)
		testing.expect_value(t, cua_hal_frontmost_pid(), front_before)
	}
	if ax {
		testing.expectf(t, press_ref > 0, "the fixture's button must be in the AX tree:\n%s", tree)
		testing.expect(t, fixture_wait_for(fx, "pressed", 2000), "AX press must reach the fixture")
	}
	log := fixture_log(fx)
	testing.expectf(t, !strings.contains(log, "ACTIVATED"), "fixture must never activate: %s", log)
	when ODIN_DEBUG { fmt.eprintln(log) }
}
