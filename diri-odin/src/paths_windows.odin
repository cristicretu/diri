package diri

import "core:fmt"
import "core:os"
import "core:strings"
import win32 "core:sys/windows"

// Whether `dir` holds a file called `name` with any extension. One question to the disk: looking for
// an agent asks this of every folder on PATH, and for most of them the answer is no.
win_dir_has_named :: proc(dir, name: string) -> bool {
	found: win32.WIN32_FIND_DATAW
	h := win32.FindFirstFileW(win32.utf8_to_wstring(fmt.tprintf("%s/%s.*", dir, name)), &found)
	if h == win32.INVALID_HANDLE_VALUE do return false
	win32.FindClose(h)
	return true
}

// The person's PATH as it is now, in the temp allocator. Diri's own is from when it was opened, so a
// program installed since is only in this one.
win_user_path :: proc() -> string {
	size: win32.DWORD
	if win32.RegGetValueW(win32.HKEY_CURRENT_USER, win32.L("Environment"), win32.L("Path"), win32.RRF_RT_REG_SZ, nil, nil, &size) != 0 do return ""
	buf := make([]u16, size / 2 + 1, context.temp_allocator)
	if win32.RegGetValueW(win32.HKEY_CURRENT_USER, win32.L("Environment"), win32.L("Path"), win32.RRF_RT_REG_SZ, nil, raw_data(buf), &size) != 0 do return ""
	path, _ := win32.wstring_to_utf8(cstring16(raw_data(buf)), -1, context.temp_allocator)
	return path
}

// A folder's path the way git for Windows writes it: whole (a drive, no `..`, no 8.3 short names) and
// with forward slashes. Diri builds `C:\Users\me/.diri-odin/...` and git keeps `C:/Users/me/.diri-odin/...`,
// so the two only compare once both are written this way. The temp allocator.
win_path_long :: proc(p: string) -> string {
	if len(p) == 0 do return p
	src := win32.utf8_to_wstring(p, context.temp_allocator)
	n := win32.GetFullPathNameW(src, 0, nil, nil)
	if n == 0 do return p
	full := make([]u16, n + 1, context.temp_allocator)
	if win32.GetFullPathNameW(src, n + 1, cstring16(raw_data(full)), nil) == 0 do return p
	out := cstring16(raw_data(full))
	if m := win32.GetLongPathNameW(out, nil, 0); m > 0 { // only when it exists
		long := make([]u16, m + 1, context.temp_allocator)
		if win32.GetLongPathNameW(out, cstring16(raw_data(long)), m + 1) > 0 do out = cstring16(raw_data(long))
	}
	s, err := win32.wstring_to_utf8(out, -1, context.temp_allocator)
	if err != nil do return p
	s, _ = strings.replace_all(s, "\\", "/", context.temp_allocator)
	return strings.trim_right(s, "/")
}

// The same folder on Windows, whichever way each path is written (letter case too: the disk ignores it).
win_path_same :: proc(a, b: string) -> bool {
	return len(a) > 0 && len(b) > 0 && strings.equal_fold(win_path_long(a), win_path_long(b))
}

foreign import changes_kernel "system:Kernel32.lib"
foreign changes_kernel {
	GetDriveTypeW :: proc "system" (root: cstring16) -> u32 ---
}

changes_local_drive :: proc(p: string) -> bool {
	kind := GetDriveTypeW(win32.utf8_to_wstring(p[:3]))
	return kind == 2 || kind == 3 || kind == 6 // removable, fixed or RAM disk
}

// lstat's fast path lacks the volume and file number on Windows.
changes_windows_info :: proc(p: string, info: os.File_Info) -> (os.File_Info, os.Error) {
	w := win32.utf8_to_wstring(p, context.temp_allocator)
	h := win32.CreateFileW(w, 0, win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE, nil,
		win32.OPEN_EXISTING, win32.FILE_FLAG_BACKUP_SEMANTICS | win32.FILE_FLAG_OPEN_REPARSE_POINT, nil)
	if h == win32.INVALID_HANDLE_VALUE do return {}, .Invalid_Path
	defer win32.CloseHandle(h)
	d: win32.BY_HANDLE_FILE_INFORMATION
	if !win32.GetFileInformationByHandle(h, &d) || d.dwFileAttributes & win32.FILE_ATTRIBUTE_REPARSE_POINT != 0 do return {}, .Invalid_Path
	fi := info
	fi.device = u64(d.dwVolumeSerialNumber)
	fi.inode = u128(d.nFileIndexHigh) << 32 | u128(d.nFileIndexLow)
	return fi, nil
}

changes_windows_hidden :: proc(p: string) -> bool {
	a := win32.GetFileAttributesW(win32.utf8_to_wstring(p, context.temp_allocator))
	return a & (win32.FILE_ATTRIBUTE_HIDDEN | win32.FILE_ATTRIBUTE_SYSTEM | win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0
}
