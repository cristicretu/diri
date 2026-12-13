#+build !windows
package cua

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

cua_ignore_sigpipe :: proc() {
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
}

cua_is_root :: proc() -> bool {
	return posix.geteuid() == 0
}

cua_home_dir :: proc(allocator := context.temp_allocator) -> string {
	return strings.clone(os.get_env("HOME", context.temp_allocator), allocator)
}

cua_tmp_dir :: proc(allocator := context.temp_allocator) -> string {
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(tmp) > 0 do return strings.clone(tmp, allocator)
	return strings.clone("/tmp", allocator)
}

cua_devnull_path :: proc() -> string {
	return "/dev/null"
}

cua_chmod_owner_dir :: proc(path: string) {
	_ = posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
}

cua_chmod_owner_file :: proc(path: string) {
	_ = posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR})
}

cua_is_symlink :: proc(path: string) -> bool {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK do return false
	return posix.S_ISLNK(st.st_mode)
}

cua_rename_atomic :: proc(tmp, dst: string) -> bool {
	return posix.rename(
		strings.clone_to_cstring(tmp, context.temp_allocator),
		strings.clone_to_cstring(dst, context.temp_allocator),
	) == 0
}

cua_local_day :: proc(unix: i64) -> i32 {
	t := posix.time_t(unix)
	tm: posix.tm
	if posix.localtime_r(&t, &tm) == nil do return 0
	return (tm.tm_year + 1900) * 10000 + (tm.tm_mon + 1) * 100 + tm.tm_mday
}

cua_append_line_private :: proc(path, line: string) -> bool {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {.WRONLY, .CREAT, .APPEND}, {.IRUSR, .IWUSR})
	if fd < 0 do return false
	_ = posix.write(fd, raw_data(transmute([]u8)line), uint(len(line)))
	_ = posix.close(fd)
	return true
}

cua_write_private_file :: proc(path: string, data: []u8) -> bool {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {.WRONLY, .CREAT, .TRUNC}, {.IRUSR, .IWUSR})
	if fd < 0 do return false
	written := 0
	for written < len(data) {
		rem := len(data) - written
		n := posix.write(fd, raw_data(data[written:]), uint(rem))
		if n <= 0 {
			_ = posix.close(fd)
			_ = posix.unlink(cpath)
			return false
		}
		written += int(n)
	}
	_ = posix.close(fd)
	return true
}

cua_mkdir_owner_component :: proc(path: string) {
	_ = posix.mkdir(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
}

cua_is_dir :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK && posix.S_ISDIR(st.st_mode)
}

cua_lstat_exists :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK
}

cua_lstat_is_dir :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK && posix.S_ISDIR(st.st_mode)
}

cua_lstat_is_reg :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK && posix.S_ISREG(st.st_mode)
}

cua_unlink_file :: proc(path: string) {
	_ = posix.unlink(strings.clone_to_cstring(path, context.temp_allocator))
}

cua_rmdir_empty :: proc(path: string) {
	_ = posix.rmdir(strings.clone_to_cstring(path, context.temp_allocator))
}

cua_live_send_daemon_raw :: proc(sock_path, line: string) -> bool {
	if len(sock_path) == 0 || len(line) == 0 do return false
	fd, _ := ext_dial(sock_path)
	if !ext_fd_valid(fd) do return false
	defer ext_fd_close(fd)
	return ext_write_all(fd, transmute([]u8)line)
}
