#+build windows
package main

// fg.odin on Windows, which has no foreground process group: diri_pty_fg_pgid already gives the newest
// program at the end of the chain the shell started. Names lose their ".exe", so they read the same as
// another host's.

import "core:strings"
import "../sysport/posix"

fg_tcgetpgrp :: proc(fd: posix.FD) -> posix.pid_t {return posix.pid_t(diri_pty_fg_pgid(fd))}

@(private = "file")
no_exe :: proc(p: string) -> string {
	return len(p) > 4 && strings.equal_fold(p[len(p) - 4:], EXE) ? p[:len(p) - 4] : p
}

fg_pid_exe :: proc(pid: i32) -> string {
	buf := make([]u8, 4096, context.temp_allocator)
	n := proc_pidpath(pid, raw_data(buf), u32(len(buf)))
	return n > 0 ? no_exe(string(buf[:n])) : ""
}

fg_pid_cwd :: proc(pid: i32) -> string {
	buf := make([]u8, 4096, context.temp_allocator)
	if proc_pidinfo(pid, 9, 0, raw_data(buf), i32(len(buf))) <= 0 do return ""
	return string(cstring(raw_data(buf)))
}

fg_pid_argv :: proc(pid: i32) -> (exe: string, argv: []string) {
	buf := make([]u8, 16 * 1024, context.temp_allocator)
	n := diri_proc_args(pid, raw_data(buf), i32(len(buf)))
	if n <= 1 do return
	parts := strings.split(string(buf[:n - 1]), "\x00", context.temp_allocator)
	if len(parts) > 32 do parts = parts[:32]
	parts[0] = no_exe(parts[0])
	return fg_pid_exe(pid), parts
}

fg_child_in_group :: proc(pgid: i32) -> i32 {return 0}
