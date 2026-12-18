#+build !windows
package main

// sys.odin on Linux and macOS (macOS builds are what the deterministic tests run, Linux builds are
// what gets bootstrapped onto a VPS).

import "core:c"
import "core:strings"
import "core:sys/posix"

STDIN  :: posix.FD(0)
STDOUT :: posix.FD(1)

HOST_OS :: "linux" when ODIN_OS == .Linux else "darwin"

// Owner-only files, and a peer that went away is a failed write, not a signal.
proc_setup :: proc() {
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	private_files()
}

private_files :: proc() {
	posix.umask(posix.S_IRWXG + posix.S_IRWXO)
}

stdin_fd :: proc() -> posix.FD {return STDIN}
stdout_fd :: proc() -> posix.FD {return STDOUT}

EXE :: ""

env_same :: proc(a, b: string) -> bool {return a == b}
pid_alive :: proc(pid: i32) -> bool {return posix.kill(posix.pid_t(pid), .NONE) == .OK}
exit_now :: proc(code: i32) {posix._exit(code)}

// This program's own path, to start holders with.
self_path :: proc(argv0: string) -> string {return argv0}

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(link_name = "tcgetpgrp") fg_tcgetpgrp :: proc(fd: posix.FD) -> posix.pid_t ---
	ioctl :: proc(fd: c.int, req: c.ulong, #c_vararg args: ..any) -> c.int ---
}

when ODIN_OS == .Linux {
	TIOCSWINSZ :: c.ulong(0x5414)
	TIOCSCTTY :: c.ulong(0x540E)
} else {
	TIOCSWINSZ :: c.ulong(0x80087467)
	TIOCSCTTY :: c.ulong(0x20007461)
}

Winsize :: struct {
	row, col, xpixel, ypixel: u16,
}

set_winsize :: proc(fd: posix.FD, cols, rows: u16) {
	ws := Winsize{row = max(rows, 2), col = max(cols, 10)}
	ioctl(c.int(fd), TIOCSWINSZ, rawptr(&ws))
}

uds_addr :: proc(path: string) -> (addr: posix.sockaddr_un, ok: bool) {
	if len(path) + 1 > len(addr.sun_path) do return addr, false
	addr.sun_family = .UNIX
	for i in 0 ..< len(path) do addr.sun_path[i] = c.char(path[i])
	when ODIN_OS == .Darwin do addr.sun_len = u8(size_of(addr))
	return addr, true
}

uds_listen :: proc(path: string) -> posix.FD {
	addr, ok := uds_addr(path)
	if !ok do return -1
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return -1
	set_cloexec(fd)
	cp := strings.clone_to_cstring(path, context.temp_allocator)
	posix.unlink(cp)
	old := posix.umask(posix.S_IRWXG + posix.S_IRWXO) // socket file created 0600 / 0700
	r := posix.bind(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr)))
	posix.umask(old)
	if r != .OK || posix.listen(fd, 4) != .OK {
		posix.close(fd)
		return -1
	}
	posix.chmod(cp, {.IRUSR, .IWUSR})
	return fd
}

uds_connect :: proc(path: string) -> posix.FD {
	addr, ok := uds_addr(path)
	if !ok do return -1
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return -1
	set_cloexec(fd)
	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		posix.close(fd)
		return -1
	}
	return fd
}

// Owner-only atomic write (tmp + chmod 0600 + rename); refuses symlinks.
write_file_0600 :: proc(path: string, data: []u8) -> bool {
	if is_symlink(path) do return false
	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if is_symlink(tmp) do return false
	ct := strings.clone_to_cstring(tmp, context.temp_allocator)
	fd := posix.open(ct, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC, .NOFOLLOW}, posix.mode_t{.IRUSR, .IWUSR})
	if fd < 0 do return false
	posix.fchmod(fd, posix.mode_t{.IRUSR, .IWUSR})
	ok := write_all(fd, data)
	posix.close(fd)
	if !ok {
		posix.unlink(ct)
		return false
	}
	return posix.rename(ct, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

// "/usr/bin/claude" for "claude" using the given PATH; names with a slash pass through.
which :: proc(name, path_env: string) -> string {
	if strings.index_byte(name, '/') >= 0 do return name
	rest := path_env
	for dir in strings.split_iterator(&rest, ":") {
		if len(dir) == 0 do continue
		p := strings.concatenate({dir, "/", name}, context.temp_allocator)
		if posix.access(strings.clone_to_cstring(p, context.temp_allocator), {.X_OK}) == .OK do return p
	}
	return ""
}

getenv :: proc(k: string) -> string {
	v := posix.getenv(strings.clone_to_cstring(k, context.temp_allocator))
	return v == nil ? "" : string(v)
}

home_dir :: proc() -> string {
	h := getenv("HOME")
	return len(h) > 0 ? h : "/tmp"
}
