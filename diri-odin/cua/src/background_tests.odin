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

when ODIN_OS == .Darwin {
	@(test)
	test_focus_guard_tells_a_switch_from_typing :: proc(t: ^testing.T) {
		person :: cua_focus_switch_is_person
		DIRI, APP, DOCK :: i32(100), i32(200), i32(300)
		// Typing in Diri, or nothing at all, when the app comes up: not the person's doing.
		testing.expect(t, !person(0.5, 9, 0, DIRI, 9, false))
		// Clicking in Diri itself (Interact in the Computer pane clicks right before the app acts).
		testing.expect(t, !person(0.5, 0.1, DIRI, DIRI, 9, false))
		testing.expect(t, !person(0.05, 0.3, APP, DIRI, 9, false), "a click from before the action")
		// The app's own window, the Dock, Cmd-Tab, Return in a launcher.
		testing.expect(t, person(0.5, 0.1, APP, DIRI, 9, false))
		testing.expect(t, person(0.5, 0.1, DOCK, DIRI, 9, false))
		testing.expect(t, person(0.5, 9, 0, DIRI, 0.05, false))
		testing.expect(t, person(0.5, 9, 0, DIRI, 9, true))
	}

	// An app being launched has no pid yet: its watch used to be refused, so nothing guarded it.
	@(test)
	test_focus_watch_covers_a_launch :: proc(t: ^testing.T) {
		w := cua_hal_focus_watch_begin(999_991, 0)
		testing.expect(t, w != 0)
		cua_hal_focus_watch_target(w, 999_992, 100)
		taken, restored: bool
		cua_hal_focus_watch_end(w, 60, &taken, &restored)
		testing.expect(t, !taken && !restored)
		start := time.tick_now()
		cua_hal_focus_watch_settle(2_000)
		testing.expect(t, time.duration_milliseconds(time.tick_since(start)) < 1_000, "ends with the watch")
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

@(private = "file")
Fake_Desk :: struct {
	front:  u32,
	stuck:  bool, // the front window keeps the focus
	person: bool, // what person_chose says
}

@(private = "file")
g_desk: Fake_Desk

@(test)
test_open_watch_puts_back_the_very_window :: proc(t: ^testing.T) {
	win :: proc(id: u32, pid: i32, app, title: string) -> (w: Cua_Window_Info) {
		w.window_id, w.pid = id, pid
		copy(w.app_name[:], app)
		copy(w.title[:], title)
		return
	}
	// Two browser windows of one process, the person in the second, and a file manager.
	WEB_A, WEB_B, FILES, NEW_FILES, NEW_WEB, OTHER :: u32(1), u32(2), u32(3), u32(4), u32(5), u32(6)
	wins := []Cua_Window_Info{
		win(WEB_A, 10, "web", "News"), win(WEB_B, 10, "web", "Mail"), win(FILES, 20, "files", "Home"),
		win(NEW_FILES, 20, "files", "Photos"), win(NEW_WEB, 10, "web", "A link"), win(OTHER, 30, "viewer", ""),
	}
	before := make(map[u32]bool, context.temp_allocator)
	before[WEB_A], before[WEB_B], before[FILES] = true, true, true
	begin :: proc(before: map[u32]bool, prior: u32, app: i32, file := "") -> Open_Watch {
		g_desk = {front = prior}
		return Open_Watch{
			ops = {
				front = proc() -> u32 { return g_desk.front },
				focus = proc(wid: u32) -> bool {
					if !g_desk.stuck do g_desk.front = wid
					return true
				},
				owns = proc(w: ^Cua_Window_Info, started: i32) -> bool { return w.pid == started },
				person_chose = proc(wid: u32) -> bool { return g_desk.person },
			},
			before = before, prior = prior, started = app, file = file,
		}
	}
	step :: proc(w: ^Open_Watch, wins: []Cua_Window_Info, front: u32) {
		g_desk.front = front
		open_watch_step(w, wins)
		open_watch_step(w, wins)
	}

	// A folder opens while the person is in the second browser window.
	w := begin(before, WEB_B, 20)
	step(&w, wins, NEW_FILES)
	testing.expect_value(t, g_desk.front, WEB_B)
	rep := open_watch_report(&w, 10, "web")
	testing.expect(t, rep.taken && rep.restored)
	testing.expect_value(t, rep.note, "files came to the front during open; web was put back in front.")

	// The new window belongs to the app the person is in.
	w = begin(before, WEB_B, 10)
	step(&w, wins, NEW_WEB)
	testing.expect_value(t, g_desk.front, WEB_B)
	rep = open_watch_report(&w, 10, "web")
	testing.expect(t, rep.restored && strings.contains(rep.note, "the window the person was in"), rep.note)

	// The person goes to a window that was there, of the app that opens the link.
	w = begin(before, FILES, 10)
	g_desk.person = true
	g_desk.front = WEB_A
	open_watch_step(&w, wins)
	testing.expect_value(t, g_desk.front, WEB_A)
	rep = open_watch_report(&w, 20, "files")
	testing.expect(t, !rep.taken && strings.contains(rep.note, "was left there"), rep.note)
	// A new window that comes up after that gives the focus back there.
	step(&w, wins, NEW_WEB)
	testing.expect_value(t, g_desk.front, WEB_A)

	// The app raises it by itself.
	w = begin(before, FILES, 10)
	step(&w, wins, WEB_A)
	testing.expect_value(t, g_desk.front, FILES)

	// The person clicks the new window after it was sent behind.
	w = begin(before, WEB_B, 20)
	step(&w, wins, NEW_FILES)
	g_desk.person = true
	step(&w, wins, NEW_FILES)
	testing.expect_value(t, g_desk.front, NEW_FILES)

	// A new window nobody knows stays, and the reply says so. With the file's name it is known.
	w = begin(before, WEB_B, 99, "report.pdf")
	step(&w, wins, OTHER)
	testing.expect_value(t, g_desk.front, OTHER)
	rep = open_watch_report(&w, 10, "web")
	testing.expect(t, !rep.taken && strings.contains(rep.note, "viewer came to the front"), rep.note)
	copy(wins[5].title[:], "report.pdf")
	step(&w, wins, OTHER)
	testing.expect_value(t, g_desk.front, WEB_B)

	// One that won't give the focus back is said, and not fought for ever.
	w = begin(before, WEB_B, 20)
	g_desk.stuck = true
	for _ in 0 ..< 10 do step(&w, wins, NEW_FILES)
	testing.expect_value(t, w.tries, 3)
	rep = open_watch_report(&w, 10, "web")
	testing.expect(t, rep.taken && !rep.restored && strings.contains(rep.note, "could not be put back"), rep.note)

	// The person went elsewhere on their own: nothing to say.
	w = begin(before, WEB_B, 99)
	step(&w, wins, FILES)
	testing.expect_value(t, len(open_watch_report(&w, 10, "web").note), 0)
	g_desk = {}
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

@(test)
test_overlay_track_drag_hide_and_reattach :: proc(t: ^testing.T) {
	st: Cua_Track_State
	cua_hal_overlay_track_init(&st, 100, 100, 800, 600, true, 10.0)

	// Stationary: stays attached, no snap or fade.
	a0 := cua_hal_overlay_track_step(&st, 10.016, true, true, 100, 100, 800, 600, false, false)
	testing.expect_value(t, a0.mode, CUA_TRACK_ATTACHED)
	testing.expect_value(t, a0.fade, CUA_TRACK_FADE_NONE)
	testing.expect(t, !a0.snap_frame && !a0.suspend_rim, "stationary frame must not churn")

	// Isolated programmatic move (mouse up, 1 jump): snaps immediately with zero fade flicker.
	a1 := cua_hal_overlay_track_step(&st, 10.500, true, true, 140, 100, 800, 600, false, false)
	testing.expect_value(t, a1.mode, CUA_TRACK_ATTACHED)
	testing.expect_value(t, a1.fade, CUA_TRACK_FADE_NONE)
	testing.expect(t, a1.snap_frame && a1.reassert_z && a1.high_rate, "single programmatic move snaps cleanly")

	// Let consecutive window expire before starting an interactive mouse drag.
	_ = cua_hal_overlay_track_step(&st, 10.700, true, true, 140, 100, 800, 600, false, false)

	// Active user drag (>2pt delta with left mouse button down): fades out in 45ms and suspends rim.
	a2 := cua_hal_overlay_track_step(&st, 10.708, true, true, 152, 106, 800, 600, true, false)
	testing.expect_value(t, a2.mode, CUA_TRACK_DRAGGING)
	testing.expect_value(t, a2.fade, CUA_TRACK_FADE_OUT)
	testing.expect(t, a2.fade_dur_sec >= 0.04 && a2.fade_dur_sec <= 0.05, "drag fade-out must be ~45ms")
	testing.expect(t, !a2.snap_frame && a2.suspend_rim && a2.high_rate, "drag must hide without chasing")

	// Continuing drag frames stay hidden with zero frame churn.
	a3 := cua_hal_overlay_track_step(&st, 10.716, true, true, 180, 120, 800, 600, true, false)
	testing.expect_value(t, a3.mode, CUA_TRACK_DRAGGING)
	testing.expect_value(t, a3.fade, CUA_TRACK_FADE_NONE)
	testing.expect(t, !a3.snap_frame && a3.suspend_rim)

	// User pauses mid-drag while STILL holding mouse button down (200ms): must NOT flicker back in!
	a4 := cua_hal_overlay_track_step(&st, 10.920, true, true, 180, 120, 800, 600, true, false)
	testing.expect_value(t, a4.mode, CUA_TRACK_DRAGGING)
	testing.expect(t, !a4.snap_frame && a4.suspend_rim, "mid-drag pause while holding mouse must stay hidden")

	// User moves slightly more and then releases mouse at 10.950s.
	_ = cua_hal_overlay_track_step(&st, 10.940, true, true, 220, 140, 800, 600, true, false)
	// 30ms after last move (< 60ms settle window): still waiting to settle.
	a5 := cua_hal_overlay_track_step(&st, 10.970, true, true, 220, 140, 800, 600, false, false)
	testing.expect_value(t, a5.mode, CUA_TRACK_DRAGGING)
	testing.expect(t, a5.suspend_rim)

	// 65ms after last move (>= 60ms settle window) with mouse released: snaps & fades back in (80ms)!
	a6 := cua_hal_overlay_track_step(&st, 11.005, true, true, 220, 140, 800, 600, false, false)
	testing.expect_value(t, a6.mode, CUA_TRACK_ATTACHED)
	testing.expect_value(t, a6.fade, CUA_TRACK_FADE_IN)
	testing.expect(t, a6.fade_dur_sec >= 0.075 && a6.fade_dur_sec <= 0.085, "reattach fade-in must be ~80ms")
	testing.expect(t, a6.snap_frame && a6.reassert_z && !a6.suspend_rim, "settle must snap, reassert z, and resume rim")

	// Live resize with mouse down (dw/dh change) also hides during resize and snaps on settle.
	a7 := cua_hal_overlay_track_step(&st, 11.200, true, true, 220, 140, 840, 620, true, false)
	testing.expect_value(t, a7.mode, CUA_TRACK_DRAGGING)
	testing.expect_value(t, a7.fade, CUA_TRACK_FADE_OUT)
	a8 := cua_hal_overlay_track_step(&st, 11.270, true, true, 220, 140, 840, 620, false, false)
	testing.expect_value(t, a8.mode, CUA_TRACK_ATTACHED)
	testing.expect(t, a8.snap_frame && a8.fade == CUA_TRACK_FADE_IN)

	// Non-mouse consecutive animated slide (>= 2 moves within 140ms): second move enters drag-hide,
	// and Reduce Motion clamps fade durations to 10ms.
	_ = cua_hal_overlay_track_step(&st, 11.500, true, true, 220, 140, 840, 620, false, true)
	s1 := cua_hal_overlay_track_step(&st, 11.520, true, true, 240, 140, 840, 620, false, true)
	testing.expect_value(t, s1.mode, CUA_TRACK_ATTACHED)
	s2 := cua_hal_overlay_track_step(&st, 11.540, true, true, 260, 140, 840, 620, false, true)
	testing.expect_value(t, s2.mode, CUA_TRACK_DRAGGING)
	testing.expect_value(t, s2.fade, CUA_TRACK_FADE_OUT)
	testing.expect(t, s2.fade_dur_sec <= 0.015, "reduce motion must clamp fade-out duration")
	s3 := cua_hal_overlay_track_step(&st, 11.610, true, true, 260, 140, 840, 620, false, true)
	testing.expect_value(t, s3.mode, CUA_TRACK_ATTACHED)
	testing.expect_value(t, s3.fade, CUA_TRACK_FADE_IN)
	testing.expect(t, s3.fade_dur_sec <= 0.015, "reduce motion must clamp fade-in duration")
}

@(test)
test_overlay_track_offscreen_minimize_and_destroy :: proc(t: ^testing.T) {
	st: Cua_Track_State
	cua_hal_overlay_track_init(&st, 200, 120, 600, 400, true, 1.0)

	// Space switch / minimize / app hide: immediately hides panel & suspends rim.
	a1 := cua_hal_overlay_track_step(&st, 1.05, true, false, 200, 120, 600, 400, false, false)
	testing.expect_value(t, a1.mode, CUA_TRACK_OFFSCREEN)
	testing.expect(t, a1.hide_panel && a1.suspend_rim && !a1.high_rate, "offscreen must order out and drop cadence")

	// Staying offscreen is idempotent (no repeated orderOut churn).
	a2 := cua_hal_overlay_track_step(&st, 1.30, true, false, 200, 120, 600, 400, false, false)
	testing.expect_value(t, a2.mode, CUA_TRACK_OFFSCREEN)
	testing.expect(t, !a2.hide_panel && a2.suspend_rim)

	// Returning onscreen (Space switch back / unminimize) at a new frame: snaps, shows, reasserts z, fades in.
	a3 := cua_hal_overlay_track_step(&st, 2.00, true, true, 300, 160, 640, 420, false, false)
	testing.expect_value(t, a3.mode, CUA_TRACK_ATTACHED)
	testing.expect(t, a3.show_panel && a3.snap_frame && a3.reassert_z && !a3.suspend_rim, "return onscreen must snap & reattach")
	testing.expect_value(t, a3.fade, CUA_TRACK_FADE_IN)

	// Going offscreen mid-drag cleanly cancels drag state.
	_ = cua_hal_overlay_track_step(&st, 2.20, true, true, 320, 160, 640, 420, true, false)
	testing.expect_value(t, st.mode, CUA_TRACK_DRAGGING)
	a4 := cua_hal_overlay_track_step(&st, 2.22, true, false, 320, 160, 640, 420, true, false)
	testing.expect_value(t, a4.mode, CUA_TRACK_OFFSCREEN)
	testing.expect(t, a4.hide_panel && !st.saw_mouse_during_drag)

	// Window closed / destroyed: closes lane immediately.
	a5 := cua_hal_overlay_track_step(&st, 2.30, false, false, 0, 0, 0, 0, false, false)
	testing.expect_value(t, a5.mode, CUA_TRACK_CLOSED)
	testing.expect(t, a5.close_lane && a5.suspend_rim)
}

@(test)
test_overlay_live_window_tracking_zorder_and_sync :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	bin := cua_binary_path()
	if !testing.expect(t, len(bin) > 0, "run ./build.sh first: this test executes build/cua/diri-cua") do return
	st, stdout, _, err := os.process_exec(os.Process_Desc{command = {bin, "selftest-track"}}, context.temp_allocator)
	if !testing.expect(t, err == nil && st.exited && st.exit_code == 0, "selftest-track must run") do return
	out := strings.trim_space(string(stdout))
	if strings.contains(out, `"skipped"`) {
		testing.expect(t, true) // headless CI without WindowServer
		return
	}
	v, perr := json.parse(transmute([]u8)out, allocator = context.temp_allocator)
	if !testing.expectf(t, perr == .None, "selftest-track output must be JSON: %s", out) do return
	o := v.(json.Object)
	if _, has_err := o["error"]; has_err {
		testing.expectf(t, false, "selftest-track failed: %s", out)
		return
	}
	num :: proc(o: json.Object, k: string) -> i64 {
		#partial switch x in o[k] {
		case json.Integer: return x
		case json.Float:   return i64(x)
		}
		return -1
	}
	testing.expectf(t, o["init_ok"].(json.Boolean), "overlay must attach visibly: %s", out)
	testing.expectf(t, o["display_link"].(json.Boolean), "overlay must track via CADisplayLink: %s", out)
	testing.expect_value(t, num(o, "level"), 0) // NSNormalWindowLevel, never NSFloatingWindowLevel
	testing.expectf(t, o["init_frame_ok"].(json.Boolean), "initial frame must match target 1:1 without clamping: %s", out)
	testing.expectf(t, o["init_above_target"].(json.Boolean), "overlay must sit directly above target: %s", out)
	testing.expectf(t, o["init_below_front"].(json.Boolean), "overlay must stay strictly below unrelated foreground window: %s", out)

	testing.expectf(t, o["moved_frame_ok"].(json.Boolean), "vsync tracker must sync move+resize within 60ms: %s", out)
	testing.expectf(t, o["moved_above_target"].(json.Boolean), "moved overlay must stay above target: %s", out)
	testing.expectf(t, o["moved_below_front"].(json.Boolean), "moved overlay must stay strictly below foreground window: %s", out)

	testing.expectf(t, !o["hidden_visible"].(json.Boolean), "overlay must auto-hide when target orders out: %s", out)
	testing.expect_value(t, num(o, "hidden_mode"), i64(CUA_TRACK_OFFSCREEN))
	testing.expectf(t, !o["hidden_rim_animating"].(json.Boolean), "rim display link must pause while hidden: %s", out)

	testing.expectf(t, o["ret_visible"].(json.Boolean), "overlay must reappear when target returns onscreen: %s", out)
	testing.expect_value(t, num(o, "ret_mode"), i64(CUA_TRACK_ATTACHED))
	testing.expectf(t, o["ret_frame_ok"].(json.Boolean), "reattached overlay must snap to new frame: %s", out)
	testing.expectf(t, o["ret_above_target"].(json.Boolean), "reattached overlay must sit above target: %s", out)
	testing.expectf(t, o["ret_below_front"].(json.Boolean), "reattached overlay must stay below foreground window: %s", out)

	testing.expect_value(t, num(o, "closed_count"), 0)
	testing.expectf(t, !o["rim_gpu_after"].(json.Boolean), "closing target window must release Metal GPU state: %s", out)
	testing.expect_value(t, num(o, "front_after"), num(o, "front_before"))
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
