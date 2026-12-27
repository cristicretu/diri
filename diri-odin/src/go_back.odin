package diri

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

// Settings › About, under the update row: back to Diri 1.0, in the build that replaced it. The work
// is done by scripts/go-back-to-diri-1.sh, the same file a person runs when Diri won't open. It
// first gets a Diri 1.0 ready while this app stays open, then says "ready" in
// ~/.diri-odin/go-back/status; this app quits, and the script swaps the two.

GO_BACK_LINE :: f32(18)

Go_Back_Phase :: enum u8 {
	Idle,
	Ask,
	Getting,  // the script runs; the app is still here
	Quitting,
	Offline,  // it couldn't be downloaded
	Failed,
}

Go_Back :: struct {
	checked, on: bool,
	hook_read:   bool,
	phase:       Go_Back_Phase, // atomic while the script runs: its thread sets it
	bundle:      string, // heap
	dir:         string, // heap: where the script keeps its status
	pid:         i32,
	main_r, cancel_r: Rect,
}

g_go_back: Go_Back
g_go_back_no_quit: bool // tests

go_back_available :: proc() -> bool {
	g := &g_go_back
	if g.checked do return g.on
	g.checked = true
	buf: [4096]u8
	n := diri_os_main_bundle(raw_data(buf[:]), i32(len(buf)))
	if n <= 0 do return false
	app := string(buf[:n])
	if bundle_string(app, "CFBundleIdentifier") != CUTOVER_BUNDLE_ID || !os.exists(go_back_script(app)) do return false
	go_back_init(app, fmt.tprintf("%s/go-back", diri_data_dir(context.temp_allocator)))
	return true
}

go_back_init :: proc(app, dir: string) {
	delete(g_go_back.bundle)
	delete(g_go_back.dir)
	g_go_back = {checked = true, on = true, hook_read = true, bundle = strings.clone(app), dir = strings.clone(dir)}
}

@(private = "file")
go_back_script :: proc(app: string) -> string {return fmt.tprintf("%s/Contents/Resources/go-back-to-diri-1.sh", app)}

// Agents that stop: the ones working here. One that still runs since Diri 1.0 goes on there.
go_back_working :: proc(app: ^App_State) -> (n: int) {
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if (row_working(a) || a.needs_attention) && !remote_agent_is(a) && !d1h_row_attaches(a) do n += 1
	}
	return
}

go_back_start :: proc(g: ^Go_Back) {
	status := fmt.tprintf("%s/status", g.dir)
	_ = os.remove(status)
	_ = os.make_directory_all(g.dir)
	script := strings.clone_to_cstring(go_back_script(g.bundle), context.temp_allocator)
	argv := []cstring{"/bin/sh", "-c", `exec /bin/sh "$0" --app "$1" --for "$2" >"$3" 2>&1`, script, strings.clone_to_cstring(g.bundle, context.temp_allocator), fmt.ctprintf("%d", os.get_pid()), fmt.ctprintf("%s/log", g.dir), nil}
	out_fd, err_fd: i32 = -1, -1
	g.pid = -1
	g.phase = .Getting
	if diri_proc_spawn_argv(raw_data(argv), "", &g.pid, &out_fd, &err_fd) != 0 do g.phase = .Failed
	if out_fd >= 0 do diri_fd_close(out_fd)
	if err_fd >= 0 do diri_fd_close(err_fd)
	// A thread, not the frames: macOS stops those while the window is covered, and the script is
	// waiting for this app to quit.
	if g.phase == .Getting do thread.run(proc() {
		for go_back_step(&g_go_back) {
			free_all(context.temp_allocator)
			time.sleep(200 * time.Millisecond)
		}
		diri_os_request_render()
	})
}

// Looks at how far the script is. False once there is nothing left to wait for.
go_back_step :: proc(g: ^Go_Back) -> bool {
	phase := intrinsics.atomic_load(&g.phase)
	if phase != .Getting && phase != .Quitting do return false
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/status", g.dir), context.temp_allocator)
	s := err == nil ? strings.trim_space(string(data)) : ""
	ec: i32
	ended := diri_proc_wait_nonblock(g.pid, &ec) != 0
	switch {
	case s == "failed offline":
		intrinsics.atomic_store(&g.phase, .Offline)
		return false
	case s == "ready" && phase == .Getting:
		// Before `ended`: a poll that wakes late (a busy Mac) can find the script already gone
		// after it said "ready". It got there; the next poll reports an ending that follows.
		intrinsics.atomic_store(&g.phase, .Quitting)
		diri_os_request_render()
		if !g_go_back_no_quit do diri_os_quit()
	case strings.has_prefix(s, "failed") || ended:
		intrinsics.atomic_store(&g.phase, .Failed)
		return false
	}
	return true
}

// The first frame. scripts/go_back_e2e.py goes back without a click, in an app nobody sees.
go_back_tick :: proc() {
	g := &g_go_back
	if g.hook_read do return
	g.hook_read = true
	on := os.get_env("DIRI_OFFSCREEN", context.temp_allocator) == "1" && os.get_env("DIRI_GO_BACK", context.temp_allocator) == "1"
	if on && go_back_available() do go_back_start(g)
}

// Draws the row and returns its height.
go_back_draw :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, th: ^Theme, mx, my: f32, live: bool) -> f32 {
	g := &g_go_back
	g.main_r, g.cancel_r = {}, {}
	loc := app.locale
	btn :: proc(dl: ^Draw_List, right, y: f32, label: string, v: Button_Variant, th: ^Theme, mx, my: f32, live: bool) -> Rect {
		w := measure_text(label, size_metrics(.Compact).body_pt - 0.5)
		b := Rect{right - w - 24, y + 2, w + 24, 28}
		draw_ff_button(dl, b, label, v, th, .Compact, live && rect_contains(b, mx, my), false, false)
		return b
	}
	right := r.x + r.w + (skin_has_ruled_lists(th) ? 0 : 12) // a ghost button's label lines up with the rows below
	text := ""
	switch g.phase {
	case .Idle:
		g.main_r = btn(dl, right, r.y, tr(loc, .Back_Button), .Ghost, th, mx, my, live)
		return r.h
	case .Getting, .Quitting:
		label := tr(loc, g.phase == .Getting ? .Back_Getting : .Back_Closing)
		pt := size_metrics(.Compact).body_pt - 0.5
		draw_text_right(dl, label, r, 0, pt, th.text_muted)
		return r.h
	case .Offline, .Failed:
		text = tr(loc, g.phase == .Offline ? .Back_Offline : .Back_Failed)
		g.main_r = btn(dl, right, r.y, tr(loc, .Cu_Try_Again), .Ghost, th, mx, my, live)
	case .Ask:
		n := go_back_working(app)
		text = n == 0 ? tr(loc, .Back_Ask) : n == 1 ? tr(loc, .Back_Ask_One) : fmt.tprintf(tr(loc, .Back_Ask_Many), n)
		text = fmt.tprintf(loc == .ZH || loc == .JA ? "%s%s" : "%s %s", text, tr(loc, .Back_Stays))
		g.main_r = btn(dl, r.x + r.w, r.y, tr(loc, .Back_Go), .Secondary, th, mx, my, live)
		g.cancel_r = btn(dl, g.main_r.x - 4, r.y, tr(loc, .Ev_Cancel), .Ghost, th, mx, my, live)
	}
	left := g.cancel_r.w > 0 ? g.cancel_r : g.main_r
	w := max(120, left.x - r.x - 16)
	lines, h := measure_text_wrapped(text, w, 13, GO_BACK_LINE)
	_ = draw_text_wrapped(dl, text, r.x, r.y + (lines == 1 ? 7 : 2), w, 13, GO_BACK_LINE, th.text_secondary)
	return max(r.h, h + 4)
}

go_back_click :: proc(x, y: f32) -> bool {
	g := &g_go_back
	if !g.on do return false
	if g.cancel_r.w > 0 && rect_contains(g.cancel_r, x, y) {
		g.phase = .Idle
		return true
	}
	if g.main_r.w <= 0 || !rect_contains(g.main_r, x, y) do return false
	#partial switch g.phase {
	case .Idle:
		g.phase = .Ask
	case .Ask, .Offline, .Failed:
		go_back_start(g)
	}
	return true
}

@(test)
test_going_back_waits_for_the_script :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved, quit := g_go_back, g_go_back_no_quit
	g_go_back = {}
	g_go_back_no_quit = true
	dir := fmt.tprintf("%s/gbt-%d", ODIN_OS == .Darwin ? "/private/tmp" : "/tmp", os.get_pid())
	defer {
		delete(g_go_back.bundle)
		delete(g_go_back.dir)
		g_go_back, g_go_back_no_quit = saved, quit
		_ = os.remove_all(dir)
	}
	app := fmt.tprintf("%s/diri.app", dir)
	_ = os.make_directory_all(fmt.tprintf("%s/Contents/Resources", app))
	run :: proc(app, dir, body: string) -> Go_Back_Phase {
		_ = os.write_entire_file(go_back_script(app), transmute([]u8)body)
		go_back_init(app, fmt.tprintf("%s/work", dir))
		go_back_start(&g_go_back)
		for _ in 0 ..< 500 {
			if intrinsics.atomic_load(&g_go_back.phase) != .Getting do break
			time.sleep(10 * time.Millisecond)
		}
		phase := intrinsics.atomic_load(&g_go_back.phase)
		time.sleep(600 * time.Millisecond) // the script ends, and its thread
		return phase
	}
	// Told which app and which process, then "ready".
	testing.expect_value(t, run(app, dir, fmt.tprintf(`[ "$1 $3 $4" = "--app --for %d" ] && echo ready >"%s/work/status"; sleep 0.3`, os.get_pid(), dir)), Go_Back_Phase.Quitting)
	// Said "ready" and was gone before the next look (a poll that wakes late on a busy Mac): it
	// still got there.
	testing.expect_value(t, run(app, dir, fmt.tprintf(`echo ready >"%s/work/status"`, dir)), Go_Back_Phase.Quitting)
	testing.expect_value(t, run(app, dir, fmt.tprintf(`echo "failed offline" >"%s/work/status"`, dir)), Go_Back_Phase.Offline)
	testing.expect_value(t, run(app, dir, "exit 1"), Go_Back_Phase.Failed)
}
