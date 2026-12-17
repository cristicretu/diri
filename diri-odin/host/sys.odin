package main

// Thin POSIX helpers shared by `serve` and `holder` (Linux and macOS; macOS builds are what the
// deterministic tests run, Linux builds are what gets bootstrapped onto a VPS).

import "core:c"
import "core:strings"
import "core:sys/posix"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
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

mkdir_0700 :: proc(path: string) {
	cp := strings.clone_to_cstring(path, context.temp_allocator)
	posix.mkdir(cp, posix.S_IRWXU)
	posix.chmod(cp, posix.S_IRWXU)
}

getenv :: proc(k: string) -> string {
	v := posix.getenv(strings.clone_to_cstring(k, context.temp_allocator))
	return v == nil ? "" : string(v)
}

home_dir :: proc() -> string {
	h := getenv("HOME")
	return len(h) > 0 ? h : "/tmp"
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
