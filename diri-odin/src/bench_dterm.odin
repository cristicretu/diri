package diri

// `--bench dterm --dir <dir>`: `cat` of <dir>/cat.bin parsed by the app, frame after frame at the
// app's parse budget, once from a local PTY and once through the daemon's terminal socket (the
// daemon parses it too, on its own thread). Reports MB/s of each and what the hop costs.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

@(private = "file")
bd_frames :: proc(ts: ^Term_Session) -> (secs: f64, frames: int, ok: bool) {
	start := time.tick_now()
	for {
		if frames % 8 == 0 && strings.contains(dterm_plain_text(ts, context.temp_allocator), "BENCH-END") {
			ok = true
			break
		}
		if ts.exited && !ts.dterm && frames > 0 && !strings.contains(dterm_plain_text(ts, context.temp_allocator), "BENCH-END") && ts.master_fd < 0 do break
		term_parse_frame_begin()
		_ = term_session_poll(ts, f32(time.duration_seconds(time.tick_since(start))))
		frames += 1
		free_all(context.temp_allocator)
		if time.duration_seconds(time.tick_since(start)) > 120 do break
	}
	return time.duration_seconds(time.tick_since(start)), frames, ok
}

bench_dterm :: proc(dir: string) -> int {
	path := fmt.tprintf("%s/cat.bin", dir)
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil {
		fmt.printf(`{{"case":"dterm","error":"missing %s"}}` + "\n", path)
		return 1
	}
	mb := f64(fi.size) / (1 << 20)
	g_dterm_client_watch = false
	argv := []cstring{"/bin/sh", "-c", strings.clone_to_cstring(fmt.aprintf("cat '%s'; echo BENCH-END; sleep 600", path)), nil}

	// Local PTY, as before terminals moved to the daemon.
	local := term_session_create(120, 40)
	local.headless = true // no platform watch in a bench process: direct reads
	pid, mfd: i32 = -1, -1
	if diri_pty_spawn(raw_data(argv), "", 120, 40, &pid, &mfd) != 0 do return 1
	local.pid, local.master_fd = pid, mfd
	local.launch_agent = .Shell
	l_s, l_f, l_ok := bd_frames(local)
	term_session_destroy(local)

	// Through the daemon.
	sock := fmt.aprintf("%s/bench-%d.sock", dir, diri_getpid())
	g_dterm_test_argv = argv
	if !dterm_service_start(sock, "") do return 1
	remote := term_session_create(120, 40)
	if !dterm_client_attach(remote, dterm_sock_path(sock), "dtbench", .Shell, "", "", "") do return 1
	d_s, d_f, d_ok := bd_frames(remote)
	if !d_ok do fmt.eprintfln("daemon path: dterm=%v fd=%d exited=%v fails=%d snap=%v frames=%d secs=%.2f text=%q", remote.dterm, remote.master_fd, remote.exited, remote.dterm_fails, remote.dterm_got_snap, d_f, d_s, dterm_plain_text(remote, context.temp_allocator))
	term_session_destroy(remote)
	dterm_service_stop(true)

	if !l_ok || !d_ok {
		fmt.printf(`{{"case":"dterm","error":"end not shown","local":%v,"daemon":%v}}` + "\n", l_ok, d_ok)
		return 1
	}
	fmt.printf(`{{"case":"dterm","mb":%.0f,"local_mb_s":%.0f,"local_frames":%d,"daemon_mb_s":%.0f,"daemon_frames":%d,"hop_cost_pct":%.1f}}` + "\n",
		mb, mb / l_s, l_f, mb / d_s, d_f, (d_s / l_s - 1) * 100)
	return 0
}
