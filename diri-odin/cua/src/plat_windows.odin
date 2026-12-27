#+build windows
package cua

import "core:os"
import "core:strings"
import win32 "core:sys/windows"
import "core:time"

cua_ignore_sigpipe :: proc() {}
cua_is_root :: proc() -> bool { return false }

cua_home_dir :: proc(allocator := context.temp_allocator) -> string {
	if h := os.get_env("USERPROFILE", context.temp_allocator); len(h) > 0 {
		return strings.clone(strings.trim_right(h, "\\/"), allocator)
	}
	if h := os.get_env("HOME", context.temp_allocator); len(h) > 0 {
		return strings.clone(strings.trim_right(h, "\\/"), allocator)
	}
	return strings.clone("", allocator)
}

cua_local_appdata_dir :: proc(allocator := context.temp_allocator) -> string {
	if d := os.get_env("LOCALAPPDATA", context.temp_allocator); len(d) > 0 {
		return strings.clone(strings.trim_right(d, "\\/"), allocator)
	}
	home := cua_home_dir(context.temp_allocator)
	if len(home) > 0 {
		return strings.concatenate({home, "/AppData/Local"}, allocator)
	}
	return cua_tmp_dir(allocator)
}

cua_tmp_dir :: proc(allocator := context.temp_allocator) -> string {
	for k in ([3]string{"TEMP", "TMP", "TMPDIR"}) {
		if t := strings.trim_right(os.get_env(k, context.temp_allocator), "\\/"); len(t) > 0 {
			return strings.clone(t, allocator)
		}
	}
	return strings.clone("C:/Windows/Temp", allocator)
}

cua_devnull_path :: proc() -> string {
	return "NUL"
}

cua_win_close_process_handle :: proc(h: uintptr) {
	if h != 0 do win32.CloseHandle(win32.HANDLE(h))
}

cua_chmod_owner_dir :: proc(path: string) {}
cua_chmod_owner_file :: proc(path: string) {}

cua_is_symlink :: proc(path: string) -> bool {
	if len(path) == 0 do return false
	w := win32.utf8_to_wstring(path, context.temp_allocator)
	attr := win32.GetFileAttributesW(w)
	if attr == win32.INVALID_FILE_ATTRIBUTES do return false
	return (attr & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0
}

cua_rename_atomic :: proc(tmp, dst: string) -> bool {
	wtmp := win32.utf8_to_wstring(tmp, context.temp_allocator)
	wdst := win32.utf8_to_wstring(dst, context.temp_allocator)
	return bool(win32.MoveFileExW(wtmp, wdst, win32.MOVEFILE_REPLACE_EXISTING))
}

cua_local_day :: proc(unix: i64) -> i32 {
	t := time.unix(unix, 0)
	y, m, d := time.date(t)
	return i32(y) * 10000 + i32(m) * 100 + i32(d)
}

cua_append_line_private :: proc(path, line: string) -> bool {
	f, err := os.open(path, {.Write, .Create, .Append})
	if err != nil do return false
	defer os.close(f)
	_, werr := os.write(f, transmute([]u8)line)
	return werr == nil
}

cua_write_private_file :: proc(path: string, data: []u8) -> bool {
	return os.write_entire_file(path, data) == nil
}

cua_mkdir_owner_component :: proc(path: string) {
	_ = os.make_directory(path)
}

cua_is_dir :: proc(path: string) -> bool {
	if len(path) == 0 do return false
	w := win32.utf8_to_wstring(path, context.temp_allocator)
	attr := win32.GetFileAttributesW(w)
	return attr != win32.INVALID_FILE_ATTRIBUTES && (attr & win32.FILE_ATTRIBUTE_DIRECTORY) != 0
}

cua_lstat_exists :: proc(path: string) -> bool {
	return os.exists(path)
}

cua_lstat_is_dir :: proc(path: string) -> bool {
	return !cua_is_symlink(path) && cua_is_dir(path)
}

cua_lstat_is_reg :: proc(path: string) -> bool {
	if len(path) == 0 || cua_is_symlink(path) do return false
	w := win32.utf8_to_wstring(path, context.temp_allocator)
	attr := win32.GetFileAttributesW(w)
	return attr != win32.INVALID_FILE_ATTRIBUTES && (attr & win32.FILE_ATTRIBUTE_DIRECTORY) == 0
}

cua_unlink_file :: proc(path: string) {
	_ = os.remove(path)
}

cua_rmdir_empty :: proc(path: string) {
	_ = os.remove(path)
}

cua_live_send_daemon_raw :: proc(sock_path, line: string) -> bool {
	return false
}
