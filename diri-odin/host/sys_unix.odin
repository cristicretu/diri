#+build !windows
package main

// sys.odin on Linux and macOS (macOS builds are what the deterministic tests run, Linux builds are
// what gets bootstrapped onto a VPS).

import "core:c"
import "core:strings"
import "core:sys/posix"
import rp "../rproto"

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
	if r != .OK || posix.listen(fd, 16) != .OK {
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

uds_probe :: proc(path: string) -> bool {
	addr, ok := uds_addr(path)
	if !ok do return false
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return false
	ok = posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK
	posix.close(fd)
	return ok
}

uds_probe_in :: proc(sdir, sid: string) -> bool {
	addr: posix.sockaddr_un
	need := len(sdir) + 1 + len(sid) + 5
	if need + 1 > len(addr.sun_path) do return false
	addr.sun_family = .UNIX
	p := 0
	for i in 0 ..< len(sdir) { addr.sun_path[p] = c.char(sdir[i]); p += 1 }
	addr.sun_path[p] = '/'; p += 1
	for i in 0 ..< len(sid) { addr.sun_path[p] = c.char(sid[i]); p += 1 }
	for ch in transmute([]u8)string(".sock") { addr.sun_path[p] = c.char(ch); p += 1 }
	addr.sun_path[p] = 0
	when ODIN_OS == .Darwin do addr.sun_len = u8(size_of(addr))
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return false
	ok := posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK
	posix.close(fd)
	return ok
}

// Stack-buffer open+read for small files in `sdir/<sid>.meta` (avoids fstat + path allocs).
read_small_meta_raw :: proc(sdir, sid: string, dst: []u8) -> (n: int, overflow: bool, ok: bool) {
	pbuf: [1024]u8
	cpath: cstring
	need := len(sdir) + 1 + len(sid) + 5
	if need + 1 <= len(pbuf) {
		p := 0
		copy(pbuf[p:], sdir); p += len(sdir)
		pbuf[p] = '/'; p += 1
		copy(pbuf[p:], sid); p += len(sid)
		copy(pbuf[p:], ".meta"); p += 5
		pbuf[p] = 0
		cpath = cstring(&pbuf[0])
	} else {
		cpath = strings.clone_to_cstring(strings.concatenate({sdir, "/", sid, ".meta"}, context.temp_allocator), context.temp_allocator)
	}
	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 do return 0, false, false
	defer posix.close(fd)
	total := 0
	for total < len(dst) {
		r := posix.read(fd, &dst[total], c.size_t(int(len(dst)) - total))
		if r > 0 {
			total += int(r)
			continue
		}
		if r < 0 && posix.errno() == .EINTR do continue
		break
	}
	return total, total == len(dst), true
}

list_sids_in :: proc(sdir: string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	dp := posix.opendir(strings.clone_to_cstring(sdir, context.temp_allocator))
	if dp == nil do return out
	defer posix.closedir(dp)
	for {
		ent := posix.readdir(dp)
		if ent == nil do break
		name := string(cstring(&ent.d_name[0]))
		if !strings.has_suffix(name, ".meta") do continue
		sid := name[:len(name) - 5]
		if rp.valid_sid(sid) do append(&out, strings.clone(sid, context.temp_allocator))
	}
	return out
}

Git_Entry :: enum u8 {
	None,
	Dir,
	Other,
}

// Fast zero-alloc check for `<dir>/.git` using a stack path buffer.
probe_git_entry :: proc(dir: string) -> Git_Entry {
	buf: [1024]u8
	cpath: cstring
	if len(dir) + 6 <= len(buf) {
		copy(buf[:len(dir)], dir)
		copy(buf[len(dir):len(dir) + 5], "/.git")
		buf[len(dir) + 5] = 0
		cpath = cstring(&buf[0])
	} else {
		cpath = strings.clone_to_cstring(strings.concatenate({dir, "/.git"}, context.temp_allocator), context.temp_allocator)
	}
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK do return .None
	return posix.S_ISDIR(st.st_mode) ? .Dir : .Other
}

// Fast stack-buffer read of `<dir>/.git/config` to extract normalized origin key without fstat/alloc.
probe_git_dir_origin :: proc(dir: string) -> string {
	pbuf: [1024]u8
	cpath: cstring
	if len(dir) + 13 <= len(pbuf) {
		copy(pbuf[:len(dir)], dir)
		copy(pbuf[len(dir):len(dir) + 12], "/.git/config")
		pbuf[len(dir) + 12] = 0
		cpath = cstring(&pbuf[0])
	} else {
		cpath = strings.clone_to_cstring(strings.concatenate({dir, "/.git/config"}, context.temp_allocator), context.temp_allocator)
	}
	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 do return ""
	defer posix.close(fd)
	buf: [8192]u8
	total := 0
	for total < len(buf) {
		n := posix.read(fd, &buf[total], c.size_t(len(buf) - total))
		if n > 0 {
			total += int(n)
			continue
		}
		if n < 0 && posix.errno() == .EINTR do continue
		break
	}
	if total == len(buf) {
		// Config larger than 8 KiB: fall back to full file read.
		return rp.origin_from_git_dir(strings.concatenate({dir, "/.git"}, context.temp_allocator), context.temp_allocator)
	}
	return rp.origin_key(rp.config_origin_url(string(buf[:total])), context.temp_allocator)
}

// Fast POSIX directory scan for find_repo: uses d_type to avoid lstat on files/dotfiles/skipped dirs.
find_repo_enqueue_subdirs :: proc(dir: string, next_depth: int, queue: ^[dynamic]Repo_Dir, visited: ^int) {
	cdir: cstring
	dbuf: [1024]u8
	if len(dir) + 1 <= len(dbuf) {
		copy(dbuf[:len(dir)], dir)
		dbuf[len(dir)] = 0
		cdir = cstring(&dbuf[0])
	} else {
		cdir = strings.clone_to_cstring(dir, context.temp_allocator)
	}
	dp := posix.opendir(cdir)
	if dp == nil do return
	defer posix.closedir(dp)
	for {
		ent := posix.readdir(dp)
		if ent == nil do break
		name := string(cstring(&ent.d_name[0]))
		if len(name) == 0 do continue
		if name == "." || name == ".." do continue
		visited^ += 1
		if name[0] == '.' do continue
		switch name {
		case "node_modules", "target", "build", "dist", "go", "snap", "Library", "AppData":
			continue
		}
		is_dir := ent.d_type == .DIR
		if ent.d_type == .UNKNOWN {
			st: posix.stat_t
			cp := strings.clone_to_cstring(strings.concatenate({dir, "/", name}, context.temp_allocator), context.temp_allocator)
			is_dir = posix.lstat(cp, &st) == .OK && posix.S_ISDIR(st.st_mode)
		}
		if !is_dir do continue
		append(queue, Repo_Dir{strings.concatenate({dir, "/", name}, context.temp_allocator), next_depth})
	}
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

// Names of the folders in `dir`, links to folders among them, in no order.
folder_names :: proc(dir: string, out: ^[dynamic]string, limit: int) {
	dp := posix.opendir(strings.clone_to_cstring(dir, context.temp_allocator))
	if dp == nil do return
	defer posix.closedir(dp)
	for len(out) < limit {
		ent := posix.readdir(dp)
		if ent == nil do break
		name := string(cstring(&ent.d_name[0]))
		if len(name) == 0 || name == "." || name == ".." do continue
		#partial switch ent.d_type {
		case .DIR:
		case .LNK, .UNKNOWN:
			st: posix.stat_t
			cp := strings.clone_to_cstring(strings.concatenate({dir, "/", name}, context.temp_allocator), context.temp_allocator)
			if posix.stat(cp, &st) != .OK || !posix.S_ISDIR(st.st_mode) do continue
		case:
			continue
		}
		append(out, strings.clone(name, context.temp_allocator))
	}
}
