#+build windows
package diri

// Terminals on Windows (daemon_win32.c): a console resized and closed while its program floods
// output, the next console after one closed mid-output, and the foreground program lookup.

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
FLOOD_CMD :: "(for /L %i in (1,1,40000) do @echo flood-line %i) & echo flood-end"

@(private = "file")
win_pty_spawn :: proc(args: []cstring, cols: i32 = 120, rows: i32 = 40) -> (pid, fd: i32, ok: bool) {
	argv := make([]cstring, len(args) + 1, context.temp_allocator)
	copy(argv, args)
	pid, fd = -1, -1
	ok = diri_pty_spawn(raw_data(argv), "", cols, rows, &pid, &fd) == 0
	return
}

// Reads `fd` into `acc` until `want` shows up, the console ends, or `ms` pass.
@(private = "file")
win_pty_read_until :: proc(fd: i32, acc: ^strings.Builder, want: string, ms: int) -> (found, ended: bool) {
	buf: [32768]u8
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(ms) {
		n := diri_fd_read_stream(fd, &buf[0], len(buf), 50)
		if n < 0 do return strings.contains(strings.to_string(acc^), want), true
		if n > 0 {
			strings.write_bytes(acc, buf[:n])
			if strings.contains(strings.to_string(acc^), want) do return true, false
		}
	}
	return false, false
}

@(private = "file")
Win_Resizer :: struct {
	fd:     i32,
	count:  int,
	done:   int, // atomic
	failed: int,
}

@(private = "file")
win_resizer_main :: proc(r: ^Win_Resizer) {
	for i in 0 ..< r.count {
		cols, rows: i32 = i % 2 == 0 ? 100 : 120, i % 2 == 0 ? 30 : 40
		if diri_pty_resize(r.fd, cols, rows) != 0 do r.failed += 1
	}
	sync.atomic_store(&r.done, 1)
}

// The daemon's loop resizes a console while nothing reads its output (the loop is the reader):
// the resize must not wait for the output to drain, or every terminal stops.
@(test)
test_dterm_win_resize_while_flooding :: proc(t: ^testing.T) {
	pid, fd, ok := win_pty_spawn({"cmd.exe", "/d", "/c", FLOOD_CMD})
	testing.expect(t, ok, "console starts")
	if !ok do return
	defer diri_fd_close(fd)
	defer diri_proc_kill_group(pid)
	time.sleep(400 * time.Millisecond) // nothing reads: the socket and the console's pipe fill up

	r := Win_Resizer{fd = fd, count = 3000}
	th := thread.create_and_start_with_poly_data(&r, win_resizer_main)
	start := time.tick_now()
	for sync.atomic_load(&r.done) == 0 && time.duration_milliseconds(time.tick_since(start)) < 15_000 do time.sleep(5 * time.Millisecond)
	undrained := sync.atomic_load(&r.done) == 1
	fmt.printf("win pty: %d resizes while not reading: %s in %.0f ms\n", r.count, undrained ? "done" : "STUCK", time.duration_milliseconds(time.tick_since(start)))
	testing.expect(t, undrained, "resizes finish while nobody reads the output")

	acc := strings.builder_make(context.temp_allocator)
	found, _ := win_pty_read_until(fd, &acc, "flood-end", 60_000)
	testing.expect(t, found, "all output arrives after the resizes")
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, r.failed, 0)
}

// A resize is applied by the console's own thread, a moment later: the program sees the size.
@(test)
test_dterm_win_resize_applies :: proc(t: ^testing.T) {
	pid, fd, ok := win_pty_spawn({"cmd.exe", "/d", "/q", "/k"})
	testing.expect(t, ok, "console starts")
	if !ok do return
	defer diri_fd_close(fd)
	defer diri_proc_kill_group(pid)
	testing.expect_value(t, diri_pty_resize(fd, 90, 30), 0)
	testing.expect_value(t, diri_pty_resize(fd, 77, 22), 0) // the newest wins
	time.sleep(300 * time.Millisecond)
	line := "mode con\r"
	testing.expect_value(t, diri_fd_write_all(fd, raw_data(line), i32(len(line))), 0)
	acc := strings.builder_make(context.temp_allocator)
	found, _ := win_pty_read_until(fd, &acc, "Code page", 10_000)
	testing.expect(t, found, "mode con answers")
	out := strings.to_string(acc)
	cols := strings.index(out, "Columns:")
	testing.expectf(t, cols >= 0 && strings.contains(out[cols:min(len(out), cols + 40)], "77"), "the program sees 77 columns: %q", out[max(cols, 0):min(len(out), max(cols, 0) + 40)])
}

// A console closed by the app while its program floods output ends cleanly, and the consoles
// started after it (whose sockets can get the closed one's handle numbers) keep working.
@(test)
test_dterm_win_close_while_flooding :: proc(t: ^testing.T) {
	for round in 0 ..< 8 {
		apid, afd, aok := win_pty_spawn({"cmd.exe", "/d", "/c", FLOOD_CMD})
		testing.expect(t, aok, "flooding console starts")
		if !aok do return
		acc := strings.builder_make(context.temp_allocator)
		_, _ = win_pty_read_until(afd, &acc, "flood-line 50", 10_000)
		diri_fd_close(afd) // the app's end goes mid-output; the program still runs

		bpid, bfd, bok := win_pty_spawn({"cmd.exe", "/d", "/q", "/k"})
		testing.expect(t, bok, "next console starts")
		if !bok {
			diri_proc_kill_group(apid)
			return
		}
		time.sleep(time.Duration(round * 20) * time.Millisecond) // vary where A's threads are when B's start
		line := "echo pong-^b\r"
		testing.expect_value(t, diri_fd_write_all(bfd, raw_data(line), i32(len(line))), 0)
		bacc := strings.builder_make(context.temp_allocator)
		found, ended := win_pty_read_until(bfd, &bacc, "pong-b", 15_000)
		testing.expectf(t, found && !ended, "round %d: the next console answers (found %v, ended %v)", round, found, ended)
		diri_proc_kill_group(apid)
		diri_proc_kill_group(bpid)
		diri_fd_close(bfd)
	}
}

// The foreground program is the newest one at the end of the chain the shell started; the
// lookup reads one shared process list, so many checks in a row stay cheap.
@(test)
test_dterm_win_fg_program :: proc(t: ^testing.T) {
	pid, fd, ok := win_pty_spawn({"cmd.exe", "/d", "/c", "ping -n 8 127.0.0.1"})
	testing.expect(t, ok, "console starts")
	if !ok do return
	defer diri_fd_close(fd)
	defer diri_proc_kill_group(pid)
	acc := strings.builder_make(context.temp_allocator)
	_, _ = win_pty_read_until(fd, &acc, "127.0.0.1", 10_000)

	name_buf: [256]u8
	n := diri_pty_fg_process_name(fd, &name_buf[0], len(name_buf))
	testing.expect_value(t, strings.to_lower(string(name_buf[:max(n, 0)]), context.temp_allocator), "ping")
	fg := tn_tcgetpgrp(fd)
	testing.expect(t, fg > 0 && fg != pid, "the foreground program is the shell's child")

	start := time.tick_now()
	for _ in 0 ..< 200 do testing.expect_value(t, tn_tcgetpgrp(fd), fg)
	ms := time.duration_milliseconds(time.tick_since(start))
	fmt.printf("win pty: 200 foreground checks in %.1f ms\n", ms)
	cold: f64 // each check after the shared list has gone stale, as in the daemon (one per output burst)
	for _ in 0 ..< 10 {
		time.sleep(60 * time.Millisecond)
		s := time.tick_now()
		testing.expect_value(t, tn_tcgetpgrp(fd), fg)
		cold += time.duration_milliseconds(time.tick_since(s))
	}
	fmt.printf("win pty: foreground check with a fresh process list: %.2f ms each\n", cold / 10)
}
