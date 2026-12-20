package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "../sysport/posix"

// update.json carries "the window was in front" across the restart, and only a launch that says
// "Updated" reads it.
@(test)
update_wave_test_saved_once :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	path := fmt.tprintf("/tmp/diri-update-wave-%d.json", posix.getpid())
	defer os.remove(path)
	old := Update_Note{path = path}

	un_save(&old, "200", wave = true)
	n: Update_Note
	un_load(&n, path, "201", diri_now_unix())
	defer delete(n.path)
	testing.expect(t, n.back_due && n.back_wave, "in front at Restart: the wave")

	again: Update_Note
	un_load(&again, path, "201", diri_now_unix())
	defer delete(again.path)
	testing.expect(t, !again.back_due && !again.back_wave, "once")

	un_save(&old, "200") // asked for with the window hidden (the app menu, another Space)
	hidden: Update_Note
	un_load(&hidden, path, "201", diri_now_unix())
	defer delete(hidden.path)
	testing.expect(t, hidden.back_due && !hidden.back_wave)

	un_save(&old, "200", wave = true) // reopened on the same build: no "Updated", no wave
	same: Update_Note
	un_load(&same, path, "200", diri_now_unix())
	defer delete(same.path)
	testing.expect(t, !same.back_due)
}

@(test)
update_wave_test_look :: proc(t: ^testing.T) {
	s := wave_look_style(.Update, .Center)
	c := wave_style(.Center)
	testing.expect(t, s.gather_dots > 0 && s.anticipation > c.anticipation, "it gathers at the note first")
	testing.expect(t, wave_look_style(.Welcome, .Vertical) == wave_style(.Vertical), "the welcome's is untouched")
}

// The whole launch through app_frame: the empty window, then the wave from the note.
@(test)
update_wave_test_run :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	defer {
		g_wave_headless, g_uw_ready, g_uw_force_reduce = false, false, false
		g_uw = {}
		wave_finish()
		g_un = {}
	}
	home := wl_test_home("update-wave")
	defer {wl_remove_tree(home); delete(home)}
	wl_test_app(home)
	g_app.onboarding_completed = true
	g_app.sidebar_open = true
	testing.expect(t, diri_os_headless_init(1, 1), "Metal headless")
	g_wave_headless = true

	Run :: struct {quads: [^]Quad, cap: i32, w, h: f32, qc: i32}
	r := Run{w = 1280, h = 800}
	r.quads = diri_os_headless_quad_buf(&r.cap)
	frame :: proc(r: ^Run, evs: []Event = nil, dt: f32 = 1.0 / 60) {
		bg, ime: [4]f32
		dark: bool
		_ = app_frame(raw_data(evs), i32(len(evs)), r.w, r.h, dt, r.quads, r.cap, &r.qc, &bg, &dark, &ime)
		_ = diri_os_headless_frame_gpu_ms(r.qc, r.w, r.h, &bg)
	}
	relaunch :: proc(wave: bool) {
		g_uw_ready = false
		g_un = {}
		g_un.back_due, g_un.back_wave = true, wave
		g_un.face, g_un.prev = .Back, .Back
		g_un.grow, g_un.vis, g_un.mix, g_un.bar = spring_init(1), spring_init(1), spring_init(1), spring_init(1)
		update_wave_init()
	}

	// An ordinary launch: the app from the first frame.
	frame(&r)
	testing.expect(t, r.qc > 0 && !update_wave_waiting() && !wave_playing())

	// After Restart asked for with the window hidden: "Updated", no wave.
	relaunch(false)
	frame(&r)
	testing.expect(t, r.qc > 0 && !update_wave_waiting() && !wave_playing())

	// The window was in front: empty until the daemon answers, and nothing in it takes the pointer.
	relaunch(true)
	for _ in 0 ..< 5 do frame(&r, {Event{kind = .Mouse_Move, x = 500, y = 300}, Event{kind = .Mouse_Down, x = 500, y = 300, key = Key_Code(1)}, Event{kind = .Mouse_Up, x = 500, y = 300}})
	testing.expect(t, update_wave_waiting() && r.qc == 0 && !wave_playing(), "the empty window")
	testing.expect(t, g_app.mouse_x < 0 && wave_covers())
	g_uw_ready = true
	frame(&r)
	testing.expect(t, wave_playing() && g_wave.look == .Update && g_wave.type == .Center, "a ring from the note")
	testing.expect(t, r.qc == 0, "the frame it starts in is the empty window it leaves")
	note := g_un.back_r
	testing.expect(t, note.w > 0 && g_wave.src == note, "from where \"Updated\" is")
	frame(&r)
	testing.expect(t, r.qc > 0, "the app, from the next frame")
	for wave_covers() do frame(&r)
	testing.expect_value(t, g_app.mouse_x, 500)
	n := 0
	for wave_playing() && n < 600 {
		frame(&r)
		n += 1
	}
	testing.expect(t, n < 600 && !g_wave.prepared, "it ends")
	testing.expect_value(t, diri_os_wave_bytes(), 0)

	// The daemon never answers: it goes anyway.
	relaunch(true)
	for _ in 0 ..< 5 do frame(&r)
	testing.expect(t, update_wave_waiting())
	g_uw.since -= f64(UW_WAIT_MAX) // a second of its few-times-a-second wakes
	for _ in 0 ..< 2 do frame(&r)
	testing.expect(t, !update_wave_waiting() && wave_playing())
	wave_finish()

	// Reduce Motion: the empty window fades into the app.
	relaunch(true)
	g_uw_ready, g_uw_force_reduce = true, true
	frame(&r)
	frame(&r)
	testing.expect_value(t, g_wave.phase, Wave_Phase.Fade)
	for wave_playing() do frame(&r)
	testing.expect_value(t, diri_os_wave_bytes(), 0)
}
