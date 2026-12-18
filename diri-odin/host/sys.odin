package main

// Helpers shared by `serve` and `holder`. The calls are POSIX's; on Windows ../sysport/posix does them
// with the app's own Win32 code. What has no shared shape is in sys_unix.odin and sys_windows.odin.

import "core:c"
import "core:strings"
import "../sysport/posix"

set_nonblock :: proc(fd: posix.FD) {
	fl := posix.fcntl(fd, .GETFL)
	posix.fcntl(fd, .SETFL, fl | posix.O_NONBLOCK)
}

set_cloexec :: proc(fd: posix.FD) {
	posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
}

// Blocking write of the whole buffer (retries EINTR / EAGAIN with a short poll).
write_all :: proc(fd: posix.FD, data: []u8) -> bool {
	off := 0
	for off < len(data) {
		n := posix.write(fd, raw_data(data[off:]), c.size_t(len(data)) - c.size_t(off))
		if n > 0 {
			off += int(n)
			continue
		}
		e := posix.errno()
		if n < 0 && (e == .EINTR) do continue
		if n < 0 && (e == .EAGAIN || e == .EWOULDBLOCK) {
			pfd := posix.pollfd{fd = fd, events = {.OUT}}
			posix.poll(&pfd, 1, 1000)
			continue
		}
		return false
	}
	return true
}

// Non-blocking write: bytes written (0 when it would block), -1 on a dead peer.
write_some :: proc(fd: posix.FD, data: []u8) -> int {
	if len(data) == 0 do return 0
	for {
		n := posix.write(fd, raw_data(data), c.size_t(len(data)))
		if n >= 0 do return int(n)
		e := posix.errno()
		if e == .EINTR do continue
		if e == .EAGAIN || e == .EWOULDBLOCK do return 0
		return -1
	}
}

mkdir_0700 :: proc(path: string) {
	cp := strings.clone_to_cstring(path, context.temp_allocator)
	posix.mkdir(cp, posix.S_IRWXU)
	posix.chmod(cp, posix.S_IRWXU)
}

// ~/.diri-odin-host: bin/ (versioned helpers), s/ (one socket + meta per session), auth/ (synced logins).
root_dir :: proc() -> string {
	return strings.concatenate({home_dir(), "/.diri-odin-host"}, context.temp_allocator)
}

auth_dir :: proc() -> string {
	return strings.concatenate({root_dir(), "/auth"}, context.temp_allocator)
}

sock_dir :: proc() -> string {
	return strings.concatenate({root_dir(), "/s"}, context.temp_allocator)
}

sock_path :: proc(sid: string) -> string {
	return strings.concatenate({sock_dir(), "/", sid, ".sock"}, context.temp_allocator)
}

meta_path :: proc(sid: string) -> string {
	return strings.concatenate({sock_dir(), "/", sid, ".meta"}, context.temp_allocator)
}

// Reject symlinks on sensitive paths; returns true when `path` exists and is a symlink.
is_symlink :: proc(path: string) -> bool {
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK do return false
	return posix.S_ISLNK(st.st_mode)
}
