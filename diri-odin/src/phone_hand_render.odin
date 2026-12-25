#+build darwin
package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

// `diri-odin --render-phone-hand OUT THREAD [frames=N] [light] [reduce] [before] [1x]`: something sent
// or answered on the phone arriving in the open chat (phone_hand.odin), headless, through the real
// app_frame and a daemon already running in HOME (scripts/phone_e2e.py's scene): OUT is outside HOME.
//   ready         written once THREAD is open and at rest; then it waits for OUT/go
//   f-0000.png …  every frame from there at 60 a second, however long each takes to write
//   knock.raw     the double knock: 48 kHz stereo float32
//   before        as it was: the message and the answer cut in

phone_hand_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if len(args) < 2 || !strings.has_prefix(out, "/") {
		fmt.eprintln("render-phone-hand: give an absolute OUT and a thread id")
		return 2
	}
	frames := 90
	for a in args[2:] do if strings.has_prefix(a, "frames=") do frames = strconv.parse_int(a[7:]) or_else frames
	wl_mkdir_all(out)
	if !diri_os_headless_init(slice.contains(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-phone-hand: Metal unavailable")
		return 1
	}
	cap, qc: i32
	bg: [4]f32
	quads := diri_os_headless_quad_buf(&cap)
	frame :: proc(quads: [^]Quad, cap: i32, qc: ^i32, bg: ^[4]f32) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, 1080, 720, 1.0 / 60, quads, cap, qc, bg, &dark, &ime)
	}
	g_welcome_headless = true
	g_phone_hand_off = slice.contains(args, "before")
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	dir := fmt.aprintf("%s/.diri-odin", os.get_env("HOME", context.temp_allocator))
	daemon_client_init(&g_app.client, fmt.tprintf("%s/d.sock", dir), fmt.tprintf("%s/state.json", dir), fmt.tprintf("%s/app.log", dir))
	g_app.client.on_screen = app_thread_on_screen
	if !daemon_client_try_connect_fast(&g_app.client, 2000) {
		fmt.eprintln("render-phone-hand: no daemon in", dir)
		return 1
	}
	daemon_client_send_hello(&g_app.client)
	for _ in 0 ..< 60 {
		frame(quads, cap, &qc, &bg)
		time.sleep(10 * time.Millisecond)
	}
	g_app.onboarding.active = false
	g_app.dark_mode = !slice.contains(args, "light")
	g_themes.builtin_auto = false
	if slice.contains(args, "reduce") do g_marks_still, g_marks_still_fixed = true, true
	idx := find_agent_idx_by_id(&g_app, args[1])
	if idx < 0 {
		fmt.eprintln("render-phone-hand: no session", args[1])
		return 1
	}
	select_agent(&g_app, idx)
	for _ in 0 ..< 90 {
		frame(quads, cap, &qc, &bg)
		time.sleep(5 * time.Millisecond)
	}
	pcm, _ := notify_synth_knock(.Diri_Glass, 0, context.allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/knock.raw", out), slice.to_bytes(pcm))
	_ = os.write_entire_file(fmt.tprintf("%s/ready", out), "")
	for !os.exists(fmt.tprintf("%s/go", out)) {
		frame(quads, cap, &qc, &bg)
		time.sleep(5 * time.Millisecond)
	}
	for i in 0 ..< frames {
		frame(quads, cap, &qc, &bg)
		path := strings.clone_to_cstring(fmt.tprintf("%s/f-%04d.png", out, i), context.temp_allocator)
		if !diri_os_headless_render_png(path, qc, 1080, 720, &bg[0]) do fmt.eprintln("render failed:", path)
	}
	return 0
}
