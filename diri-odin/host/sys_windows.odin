#+build windows
package main

// sys.odin on Windows. The app's own code does the work: src/plat/posix_win32.c and
// src/plat/term_win32.c are linked into the helper too (build.sh).

import "core:c"
import "core:os"
import "core:strings"
import "../sysport/posix"
import rp "../rproto"

HOST_OS :: "windows"
EXE :: ".exe"

foreign import term "../src/platform_windows.lib"

@(default_calling_convention = "c")
foreign term {
	diri_uds_listen        :: proc(path: cstring) -> posix.FD ---
	diri_uds_connect       :: proc(path: cstring) -> posix.FD ---
	diri_stdio_fd          :: proc(which: i32) -> posix.FD ---
	diri_fd_set_blocking   :: proc(fd: posix.FD, blocking: i32) ---
	diri_exe_path          :: proc(out: [^]u8, cap: i32) -> i32 ---
	diri_atomic_write_private :: proc(path: cstring, data: [^]u8, len: i32) -> i32 ---
	diri_pty_spawn_env     :: proc(argv, env: [^]cstring, cwd: cstring, cols, rows: i32, pid: ^posix.pid_t, fd: ^posix.FD) -> i32 ---
	diri_pty_resize        :: proc(fd: posix.FD, cols, rows: i32) -> i32 ---
	diri_pty_fg_pgid       :: proc(fd: posix.FD) -> i32 ---
	diri_proc_spawn_env    :: proc(argv, env: [^]cstring, cwd: cstring, pid: ^posix.pid_t, in_fd, out_fd: ^posix.FD) -> i32 ---
	diri_proc_notify_end   :: proc(pid: posix.pid_t, fd: posix.FD) -> i32 ---
	diri_proc_start_apart  :: proc(argv: [^]cstring, must_leave_job: i32) -> i32 ---
	diri_proc_args         :: proc(pid: i32, out: [^]u8, cap: i32) -> i32 ---
	proc_pidpath           :: proc(pid: i32, out: [^]u8, cap: u32) -> i32 ---
	proc_pidinfo           :: proc(pid, flavor: i32, arg: i64, buf: rawptr, size: i32) -> i32 ---
	diri_host_facts        :: proc(home: cstring, out: ^[6]u64) ---
}

// Files under the user's own folder are closed to other people already, and a write to a peer that
// went away fails without a signal.
proc_setup :: proc() {}
private_files :: proc() {}

// Waits for input like a file does; it can be polled too.
stdin_fd :: proc() -> posix.FD {
	fd := diri_stdio_fd(0)
	diri_fd_set_blocking(fd, 1)
	return fd
}
stdout_fd :: proc() -> posix.FD {return diri_stdio_fd(1)}

env_same :: proc(a, b: string) -> bool {return strings.equal_fold(a, b)}

pid_alive :: proc(pid: i32) -> bool {
	return posix.kill(posix.pid_t(pid), posix.Signal(0)) == .OK
}

exit_now :: proc(code: i32) {os.exit(int(code))}

self_path :: proc(argv0: string) -> string {
	buf := make([]u8, 4096)
	n := diri_exe_path(raw_data(buf), i32(len(buf)))
	return n > 0 ? string(buf[:n]) : argv0
}

slashes :: proc(p: string) -> string {
	out, _ := strings.replace_all(p, "\\", "/", context.temp_allocator)
	return out
}

getenv :: proc(k: string) -> string {
	return os.get_env(k, context.temp_allocator)
}

// "C:/Users/me"
home_dir :: proc() -> string {
	if h := strings.trim_right(slashes(getenv("USERPROFILE")), "/"); len(h) > 3 && h[1] == ':' do return h
	if pw := posix.getpwuid(posix.getuid()); pw != nil && len(string(pw.pw_dir)) > 0 do return string(pw.pw_dir)
	return "C:/"
}

uds_listen :: proc(path: string) -> posix.FD {
	return max(diri_uds_listen(strings.clone_to_cstring(path, context.temp_allocator)), -1)
}

uds_connect :: proc(path: string) -> posix.FD {
	fd := diri_uds_connect(strings.clone_to_cstring(path, context.temp_allocator))
	if fd >= 0 do diri_fd_set_blocking(fd, 1)
	return fd
}

uds_probe :: proc(path: string) -> bool {
	fd := diri_uds_connect(strings.clone_to_cstring(path, context.temp_allocator))
	if fd < 0 do return false
	posix.close(fd)
	return true
}

uds_probe_in :: proc(sdir, sid: string) -> bool {
	return uds_probe(strings.concatenate({sdir, "/", sid, ".sock"}, context.temp_allocator))
}

list_sids_in :: proc(sdir: string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	fis, err := os.read_directory_by_path(sdir, -1, context.temp_allocator)
	if err != nil do return out
	for fi in fis {
		if !strings.has_suffix(fi.name, ".meta") do continue
		sid := fi.name[:len(fi.name) - 5]
		if rp.valid_sid(sid) do append(&out, sid)
	}
	return out
}

Git_Entry :: enum u8 {
	None,
	Dir,
	Other,
}

probe_git_entry :: proc(dir: string) -> Git_Entry {
	gp := strings.concatenate({dir, "/.git"}, context.temp_allocator)
	fi, err := os.lstat(gp, context.temp_allocator)
	if err != nil do return .None
	return fi.type == .Directory ? .Dir : .Other
}

probe_git_dir_origin :: proc(dir: string) -> string {
	return rp.origin_from_git_dir(strings.concatenate({dir, "/.git"}, context.temp_allocator), context.temp_allocator)
}

find_repo_enqueue_subdirs :: proc(dir: string, next_depth: int, queue: ^[dynamic]Repo_Dir, visited: ^int) {
	fis, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if err != nil do return
	for fi in fis {
		visited^ += 1
		if fi.type != .Directory || len(fi.name) == 0 || fi.name[0] == '.' do continue
		switch fi.name {
		case "node_modules", "target", "build", "dist", "go", "snap", "Library", "AppData":
			continue
		}
		append(queue, Repo_Dir{strings.concatenate({dir, "/", fi.name}, context.temp_allocator), next_depth})
	}
}

write_file_0600 :: proc(path: string, data: []u8) -> bool {
	if is_symlink(path) do return false
	return diri_atomic_write_private(strings.clone_to_cstring(path, context.temp_allocator), raw_data(data), i32(len(data))) == 0
}

// "C:/…/claude.cmd" for "claude" using the given PATH; names with a folder pass through.
which :: proc(name, path_env: string) -> string {
	if strings.index_any(name, "/\\") >= 0 do return name
	rest := path_env
	for dir in strings.split_iterator(&rest, ";") {
		d := strings.trim(dir, "\" ")
		if len(d) == 0 do continue
		for ext in ([]string{".exe", ".cmd", ".bat"}) {
			p := strings.concatenate({strings.trim_right(slashes(d), "/"), "/", name, strings.has_suffix(strings.to_lower(name, context.temp_allocator), ext) ? "" : ext}, context.temp_allocator)
			if os.exists(p) && !os.is_dir(p) do return p
		}
	}
	return ""
}

cstrings :: proc(list: []string, allocator := context.temp_allocator) -> [^]cstring {
	out := make([]cstring, len(list) + 1, allocator)
	for s, i in list do out[i] = strings.clone_to_cstring(s, allocator)
	return raw_data(out)
}

// Waits until `fd` has something to read (or has ended).
wait_readable :: proc(fd: posix.FD, ms: int) -> bool {
	pfd := posix.pollfd{fd = fd, events = {.IN}}
	return posix.poll(&pfd, 1, c.int(ms)) > 0
}

// Names of the folders in `dir`, links to folders among them, in no order.
folder_names :: proc(dir: string, out: ^[dynamic]string, limit: int) {
	fis, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if err != nil do return
	for fi in fis {
		if len(out) >= limit do break
		if len(fi.name) == 0 do continue
		if fi.type != .Directory && (fi.type != .Symlink || !os.is_dir(strings.concatenate({dir, "/", fi.name}, context.temp_allocator))) do continue
		append(out, fi.name)
	}
}
